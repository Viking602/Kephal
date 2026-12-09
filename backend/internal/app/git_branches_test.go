package app

import (
	"context"
	"os/exec"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

func TestAppGitBranchesAndCheckoutSyncsProjectAndThread(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("Git is required")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": scriptedRuntime{},
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	call := func(method, cmdID string, in, out any) error {
		var b []byte
		if in != nil {
			var err error
			b, err = json.Marshal(in)
			if err != nil {
				t.Fatal(err)
			}
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				return err
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	repo := createGitProject(t, root, "demo-branch")
	var proj domain.Project
	if err := call("project.import", "imp-branch-1", ProjectParams{Path: repo}, &proj); err != nil {
		t.Fatal(err)
	}
	var thr domain.Thread
	if err := call("thread.create", "thr-branch-1", CreateParams{ProjectID: proj.ID, Runtime: "codex"}, &thr); err != nil {
		t.Fatal(err)
	}

	// List initial branches.
	var listRes workspace.GitBranchesResult
	if err := call("git.branches", "", GitBranchesParams{ThreadID: thr.ID, ProjectID: proj.ID}, &listRes); err != nil {
		t.Fatalf("git.branches: %v", err)
	}
	if listRes.Current == "" || len(listRes.Branches) == 0 {
		t.Fatalf("expected non-empty current branch and inventory, got %+v", listRes)
	}
	initialBranch := listRes.Current

	// Create and switch to a new branch via git.checkout RPC.
	var checkoutRes GitCheckoutResult
	if err := call("git.checkout", "git-co-create-1", GitCheckoutParams{
		ThreadID:  thr.ID,
		ProjectID: proj.ID,
		Branch:    "feat/topbar-switch",
		Create:    true,
	}, &checkoutRes); err != nil {
		t.Fatalf("git.checkout create: %v", err)
	}
	if checkoutRes.Branch != "feat/topbar-switch" || checkoutRes.Commit == "" {
		t.Fatalf("unexpected checkout result: %+v", checkoutRes)
	}

	// Verify both Project and Thread records in SQLite updated immediately.
	updatedProj, err := db.Project(proj.ID)
	if err != nil {
		t.Fatal(err)
	}
	updatedThread, err := db.Thread(thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	if updatedProj.Branch != "feat/topbar-switch" || updatedThread.Branch != "feat/topbar-switch" {
		t.Fatalf("expected project & thread synced to feat/topbar-switch, got proj=%q thread=%q", updatedProj.Branch, updatedThread.Branch)
	}

	// Switch back to initialBranch and confirm branch list reflects both branches.
	if err := call("git.checkout", "git-co-back-1", GitCheckoutParams{
		ProjectID: proj.ID,
		Branch:    initialBranch,
	}, &checkoutRes); err != nil {
		t.Fatalf("git.checkout back: %v", err)
	}
	if err := call("git.branches", "", GitBranchesParams{ProjectID: proj.ID}, &listRes); err != nil {
		t.Fatalf("git.branches after switch: %v", err)
	}
	if listRes.Current != initialBranch || len(listRes.Branches) < 2 {
		t.Fatalf("expected current=%q and >=2 branches, got %+v", initialBranch, listRes)
	}

	// Verify git.log (bundled IncludeBranches), git.commit.detail, git.commit.diff, and git.action RPCs.
	var logRes workspace.GitLogResult
	if err := call("git.log", "", GitLogParams{ThreadID: thr.ID, ProjectID: proj.ID, IncludeBranches: true, Limit: 20}, &logRes); err != nil {
		t.Fatalf("git.log: %v", err)
	}
	if !logRes.IsGit || len(logRes.Commits) == 0 || logRes.HeadHash == "" || len(logRes.Branches) < 2 {
		t.Fatalf("expected non-empty bundled git.log result, got %+v", logRes)
	}
	var detailRes workspace.GitCommitDetail
	if err := call("git.commit.detail", "", GitCommitDetailParams{
		ThreadID:  thr.ID,
		ProjectID: proj.ID,
		Hash:      logRes.Commits[0].Hash,
	}, &detailRes); err != nil {
		t.Fatalf("git.commit.detail: %v", err)
	}
	if detailRes.Hash != logRes.Commits[0].Hash || len(detailRes.Files) == 0 {
		t.Fatalf("expected commit detail with changed files, got %+v", detailRes)
	}
	var diffRes workspace.FileDiff
	if err := call("git.commit.diff", "", GitCommitDiffParams{
		ThreadID:  thr.ID,
		ProjectID: proj.ID,
		Hash:      detailRes.Hash,
		Path:      detailRes.Files[0].Path,
		OldPath:   detailRes.Files[0].OldPath,
	}, &diffRes); err != nil {
		t.Fatalf("git.commit.diff: %v", err)
	}
	if diffRes.Path != detailRes.Files[0].Path || diffRes.Status == "" {
		t.Fatalf("unexpected git.commit.diff result: %+v", diffRes)
	}

	// Create tag + rename side branch + delete side branch through git.action RPC.
	var actRes GitActionResult
	if err := call("git.action", "git-act-tag-1", GitActionParams{
		ThreadID:  thr.ID,
		ProjectID: proj.ID,
		Action:    "create_tag",
		Target:    logRes.Commits[0].Hash,
		NewName:   "v0.0.1-test",
	}, &actRes); err != nil {
		t.Fatalf("git.action create_tag: %v", err)
	}
	if err := call("git.action", "git-act-ren-1", GitActionParams{
		ThreadID:  thr.ID,
		ProjectID: proj.ID,
		Action:    "rename_branch",
		Target:    "feat/topbar-switch",
		NewName:   "feat/topbar-renamed",
	}, &actRes); err != nil {
		t.Fatalf("git.action rename_branch: %v", err)
	}
	if err := call("git.action", "git-act-del-1", GitActionParams{
		ThreadID:  thr.ID,
		ProjectID: proj.ID,
		Action:    "delete_branch",
		Target:    "feat/topbar-renamed",
	}, &actRes); err != nil {
		t.Fatalf("git.action delete_branch: %v", err)
	}
}
