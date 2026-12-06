package workspace

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestGitLogInspectAndCommitDiff(t *testing.T) {
	ctx := context.Background()
	root := t.TempDir()
	remoteDir := filepath.Join(root, "remote.git")
	repoDir := filepath.Join(root, "repo")
	plainDir := filepath.Join(root, "plain")
	if err := os.MkdirAll(repoDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(remoteDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(plainDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// Non-Git directory must return IsGit=false cleanly with nil error.
	plainRes, err := ListLog(ctx, plainDir, GitLogOptions{})
	if err != nil || plainRes.IsGit {
		t.Fatalf("expected non-git clean result, got res=%+v err=%v", plainRes, err)
	}

	runGit := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	runGit(remoteDir, "init", "--bare")
	runGit(repoDir, "init", "-b", "main")
	runGit(repoDir, "config", "user.email", "alice@example.com")
	runGit(repoDir, "config", "user.name", "Alice Dev")

	// Empty repo before first commit should return IsGit=true with 0 commits.
	emptyRes, err := ListLog(ctx, repoDir, GitLogOptions{})
	if err != nil || !emptyRes.IsGit || len(emptyRes.Commits) != 0 {
		t.Fatalf("expected empty unborn git repo result, got res=%+v err=%v", emptyRes, err)
	}

	writeFile := func(rel, content string) {
		t.Helper()
		full := filepath.Join(repoDir, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// 1. Root commit on main
	writeFile("README.md", "hello world\n")
	writeFile("old.txt", "line1\nline2\n")
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "chore: initial scaffold\n\nDetailed commit body line.")
	runGit(repoDir, "tag", "v0.1.0")
	rootSHA := runGit(repoDir, "rev-parse", "HEAD")

	// 2. Feature branch diverging from root
	runGit(repoDir, "checkout", "-b", "feat/graph")
	writeFile("pkg/graph.go", "package pkg\n\nfunc Graph() int { return 42 }\n")
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "feat: add commit graph painter")
	featSHA := runGit(repoDir, "rev-parse", "HEAD")

	// 3. Another commit on main + merge commit with 2 parents
	runGit(repoDir, "checkout", "main")
	runGit(repoDir, "mv", "old.txt", "renamed.txt")
	writeFile("README.md", "hello world\nupdated readme\n")
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "docs: update readme and rename file")
	docsSHA := runGit(repoDir, "rev-parse", "HEAD")

	runGit(repoDir, "merge", "--no-ff", "feat/graph", "-m", "merge: integrate feat/graph")
	mergeSHA := runGit(repoDir, "rev-parse", "HEAD")

	runGit(repoDir, "remote", "add", "origin", remoteDir)
	runGit(repoDir, "push", "-u", "origin", "main")

	// Full all-branches log
	logRes, err := ListLog(ctx, repoDir, GitLogOptions{Limit: 50})
	if err != nil {
		t.Fatalf("ListLog all: %v", err)
	}
	if !logRes.IsGit || logRes.CurrentBranch != "main" || logRes.HeadHash != mergeSHA {
		t.Fatalf("unexpected repo metadata: %+v", logRes)
	}
	if len(logRes.Commits) != 4 {
		t.Fatalf("expected 4 commits, got %d: %+v", len(logRes.Commits), logRes.Commits)
	}

	// Head commit should be merge commit with 2 parents and HEAD + remote origin/main refs.
	top := logRes.Commits[0]
	if top.Hash != mergeSHA || !top.IsHead || len(top.Parents) != 2 {
		t.Fatalf("expected merge HEAD commit with 2 parents, got %+v", top)
	}
	hasHeadRef, hasRemoteRef := false, false
	for _, r := range top.Refs {
		if r.Kind == GitRefHead && r.Name == "main" && r.Current {
			hasHeadRef = true
		}
		if r.Kind == GitRefRemote && r.Name == "origin/main" {
			hasRemoteRef = true
		}
	}
	if !hasHeadRef || !hasRemoteRef {
		t.Fatalf("expected HEAD(main) and origin/main refs on merge commit, got %+v", top.Refs)
	}

	// Verify tag ref on root commit.
	var sawTag bool
	for _, cm := range logRes.Commits {
		if cm.Hash == rootSHA {
			for _, r := range cm.Refs {
				if r.Kind == GitRefTag && r.Name == "v0.1.0" {
					sawTag = true
				}
			}
		}
	}
	if !sawTag {
		t.Fatalf("expected tag v0.1.0 on root commit %s", rootSHA)
	}

	// Filter to specific branch feat/graph -> only 2 commits (featSHA + rootSHA).
	branchRes, err := ListLog(ctx, repoDir, GitLogOptions{Branch: "feat/graph"})
	if err != nil {
		t.Fatalf("ListLog branch: %v", err)
	}
	if len(branchRes.Commits) != 2 || branchRes.Commits[0].Hash != featSHA {
		t.Fatalf("expected 2 commits on feat/graph starting with %s, got %+v", featSHA, branchRes.Commits)
	}

	// First-parent filter on main -> excludes side-branch featSHA.
	fpRes, err := ListLog(ctx, repoDir, GitLogOptions{Branch: "HEAD", FirstParent: true})
	if err != nil {
		t.Fatalf("ListLog first-parent: %v", err)
	}
	if len(fpRes.Commits) != 3 {
		t.Fatalf("expected 3 first-parent commits on main, got %d", len(fpRes.Commits))
	}
	for _, cm := range fpRes.Commits {
		if cm.Hash == featSHA {
			t.Fatalf("first-parent log must exclude merged side-branch commit %s", featSHA)
		}
	}

	// Query search matches subject, hash prefix, and tag name.
	qRes, err := ListLog(ctx, repoDir, GitLogOptions{Query: "painter"})
	if err != nil || len(qRes.Commits) != 1 || qRes.Commits[0].Hash != featSHA {
		t.Fatalf("expected query 'painter' to match featSHA, got res=%+v err=%v", qRes, err)
	}
	qHashRes, err := ListLog(ctx, repoDir, GitLogOptions{Query: rootSHA[:7]})
	if err != nil || len(qHashRes.Commits) != 1 || qHashRes.Commits[0].Hash != rootSHA {
		t.Fatalf("expected hash query to match rootSHA, got res=%+v err=%v", qHashRes, err)
	}

	// Pagination works accurately.
	p1, err := ListLog(ctx, repoDir, GitLogOptions{Limit: 2, Skip: 0})
	if err != nil || len(p1.Commits) != 2 || !p1.HasMore {
		t.Fatalf("expected page 1 len=2 hasMore=true, got %+v err=%v", p1, err)
	}
	p2, err := ListLog(ctx, repoDir, GitLogOptions{Limit: 2, Skip: 2})
	if err != nil || len(p2.Commits) != 2 || p2.HasMore {
		t.Fatalf("expected page 2 len=2 hasMore=false, got %+v err=%v", p2, err)
	}

	// Inspect docsSHA: renamed file + modified README.md with accurate numstat.
	detail, err := InspectCommit(ctx, repoDir, docsSHA)
	if err != nil {
		t.Fatalf("InspectCommit docsSHA: %v", err)
	}
	if detail.Subject != "docs: update readme and rename file" || len(detail.Files) != 2 {
		t.Fatalf("unexpected commit detail: %+v", detail)
	}
	var sawReadme, sawRename bool
	for _, f := range detail.Files {
		if f.Path == "README.md" && f.Status == "M" && f.Added == 1 {
			sawReadme = true
		}
		if f.Path == "renamed.txt" && f.OldPath == "old.txt" && f.Status == "R" {
			sawRename = true
		}
	}
	if !sawReadme || !sawRename {
		t.Fatalf("expected README.md (M +1) and old.txt -> renamed.txt (R), got %+v", detail.Files)
	}

	// Inspect merge commit shows merged changes cleanly against first parent.
	mergeDetail, err := InspectCommit(ctx, repoDir, mergeSHA)
	if err != nil {
		t.Fatalf("InspectCommit mergeSHA: %v", err)
	}
	if len(mergeDetail.Files) != 1 || mergeDetail.Files[0].Path != "pkg/graph.go" {
		t.Fatalf("expected merge commit diff to contain pkg/graph.go, got %+v", mergeDetail.Files)
	}

	// CommitFileDiff returns before/after content for modified, added, and root commits.
	diffMod, err := CommitFileDiff(ctx, repoDir, docsSHA, "README.md", "")
	if err != nil || diffMod.Status != "M" || diffMod.Before != "hello world\n" || diffMod.After != "hello world\nupdated readme\n" {
		t.Fatalf("unexpected modified file diff: %+v err=%v", diffMod, err)
	}
	diffAdd, err := CommitFileDiff(ctx, repoDir, featSHA, "pkg/graph.go", "")
	if err != nil || diffAdd.Status != "A" || diffAdd.Before != "" || !strings.Contains(diffAdd.After, "Graph()") {
		t.Fatalf("unexpected added file diff: %+v err=%v", diffAdd, err)
	}
	diffRoot, err := CommitFileDiff(ctx, repoDir, rootSHA, "README.md", "")
	if err != nil || diffRoot.Status != "A" || diffRoot.Before != "" || diffRoot.After != "hello world\n" {
		t.Fatalf("unexpected root commit file diff: %+v err=%v", diffRoot, err)
	}

	// CheckoutBranchAt creates a branch starting at an earlier commit.
	br, sha, err := CheckoutBranchAt(ctx, repoDir, "fix/from-root", rootSHA, true, false)
	if err != nil || br != "fix/from-root" || sha != rootSHA {
		t.Fatalf("CheckoutBranchAt failed: br=%q sha=%q want=%q err=%v", br, sha, rootSHA, err)
	}
}

func TestGitActionsFullJetBrainsWorkflow(t *testing.T) {
	ctx := context.Background()
	root := t.TempDir()
	remoteDir := filepath.Join(root, "remote.git")
	repoDir := filepath.Join(root, "repo")
	if err := os.MkdirAll(repoDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(remoteDir, 0o755); err != nil {
		t.Fatal(err)
	}
	runGit := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	writeFile := func(rel, content string) {
		t.Helper()
		full := filepath.Join(repoDir, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	runGit(remoteDir, "init", "--bare")
	runGit(repoDir, "init", "-b", "main")
	runGit(repoDir, "config", "user.email", "dev@example.com")
	runGit(repoDir, "config", "user.name", "Dev")
	runGit(repoDir, "config", "core.autocrlf", "false")
	writeFile("app.txt", "v1\n")
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "initial commit")
	baseSHA := runGit(repoDir, "rev-parse", "HEAD")
	runGit(repoDir, "remote", "add", "origin", remoteDir)
	runGit(repoDir, "push", "-u", "origin", "main")

	// Create a feature branch with a commit to cherry-pick & merge & rename & delete.
	runGit(repoDir, "checkout", "-b", "feat/work")
	writeFile("feature.txt", "feat-1\n")
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "feat: add feature file")
	featSHA := runGit(repoDir, "rev-parse", "HEAD")

	// Switch back to main, verify bundled IncludeBranches + Ahead/Behind.
	runGit(repoDir, "checkout", "main")
	writeFile("app.txt", "v2\n")
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "chore: bump v2")
	v2SHA := runGit(repoDir, "rev-parse", "HEAD")

	bundled, err := ListLog(ctx, repoDir, GitLogOptions{IncludeBranches: true, Limit: 20})
	if err != nil {
		t.Fatalf("ListLog bundled: %v", err)
	}
	if !bundled.IsGit || bundled.CurrentBranch != "main" || bundled.Ahead != 1 || bundled.Behind != 0 || len(bundled.Branches) < 2 {
		t.Fatalf("expected ahead=1 behind=0 branches>=2, got %+v", bundled)
	}

	// 1. Push & Fetch
	if _, err := GitPush(ctx, repoDir); err != nil {
		t.Fatalf("GitPush: %v", err)
	}
	if _, err := GitFetch(ctx, repoDir); err != nil {
		t.Fatalf("GitFetch: %v", err)
	}
	afterPush, err := ListLog(ctx, repoDir, GitLogOptions{IncludeBranches: true, Limit: 20})
	if err != nil || afterPush.Ahead != 0 {
		t.Fatalf("expected ahead=0 after push, got ahead=%d err=%v", afterPush.Ahead, err)
	}

	// 2. Cherry-pick featSHA onto main
	cpOut, err := GitCherryPick(ctx, repoDir, featSHA)
	if err != nil || cpOut.Branch != "main" {
		t.Fatalf("GitCherryPick: out=%+v err=%v", cpOut, err)
	}
	if _, err := os.Stat(filepath.Join(repoDir, "feature.txt")); err != nil {
		t.Fatalf("expected feature.txt present after cherry-pick: %v", err)
	}

	// 3. Amend HEAD commit message
	amendOut, err := GitAmendMessage(ctx, repoDir, "feat: cherry-picked feature (amended)")
	if err != nil || amendOut.Commit == cpOut.Commit {
		t.Fatalf("GitAmendMessage: out=%+v err=%v", amendOut, err)
	}
	headSubj := runGit(repoDir, "log", "-1", "--format=%s")
	if headSubj != "feat: cherry-picked feature (amended)" {
		t.Fatalf("unexpected amended subject: %q", headSubj)
	}

	// 4. Create & Delete Tag
	if _, err := GitCreateTag(ctx, repoDir, "v1.0.0", amendOut.Commit); err != nil {
		t.Fatalf("GitCreateTag: %v", err)
	}
	if _, err := GitDeleteTag(ctx, repoDir, "v1.0.0"); err != nil {
		t.Fatalf("GitDeleteTag: %v", err)
	}

	// 5. Revert commit
	revOut, err := GitRevertCommit(ctx, repoDir, amendOut.Commit)
	if err != nil || revOut.Commit == amendOut.Commit {
		t.Fatalf("GitRevertCommit: out=%+v err=%v", revOut, err)
	}
	if _, err := os.Stat(filepath.Join(repoDir, "feature.txt")); !os.IsNotExist(err) {
		t.Fatalf("expected feature.txt removed after revert")
	}

	// 6. Restore file from earlier commit (baseSHA has app.txt="v1\n")
	if _, err := GitRestoreFileFromCommit(ctx, repoDir, baseSHA, "app.txt"); err != nil {
		t.Fatalf("GitRestoreFileFromCommit: %v", err)
	}
	rawApp, err := os.ReadFile(filepath.Join(repoDir, "app.txt"))
	if err != nil || string(rawApp) != "v1\n" {
		t.Fatalf("expected app.txt restored to v1, got %q err=%v", string(rawApp), err)
	}

	// 7. Reset hard back to v2SHA + soft reset (Undo Commit)
	resetHard, err := GitReset(ctx, repoDir, v2SHA, "hard")
	if err != nil || resetHard.Commit != v2SHA {
		t.Fatalf("GitReset hard: out=%+v err=%v", resetHard, err)
	}
	resetSoft, err := GitReset(ctx, repoDir, "HEAD~1", "soft")
	if err != nil || resetSoft.Commit != baseSHA {
		t.Fatalf("GitReset soft: out=%+v err=%v", resetSoft, err)
	}
	// Pull fast-forward back up to origin/main (which is at v2SHA)
	if _, err := GitReset(ctx, repoDir, baseSHA, "hard"); err != nil {
		t.Fatalf("reset clean before pull: %v", err)
	}
	pullOut, err := GitPull(ctx, repoDir)
	if err != nil || pullOut.Commit != v2SHA {
		t.Fatalf("GitPull: out=%+v err=%v", pullOut, err)
	}

	// 8. Rename branch, merge into main, then delete branch
	if _, err := GitRenameBranch(ctx, repoDir, "feat/work", "feat/renamed"); err != nil {
		t.Fatalf("GitRenameBranch: %v", err)
	}
	if _, err := GitMerge(ctx, repoDir, "feat/renamed"); err != nil {
		t.Fatalf("GitMerge: %v", err)
	}
	if _, err := GitDeleteBranch(ctx, repoDir, "feat/renamed", false); err != nil {
		t.Fatalf("GitDeleteBranch: %v", err)
	}

	// 9. Rebase side branch onto main
	runGit(repoDir, "checkout", "-b", "feat/rebaseme", baseSHA)
	writeFile("extra.txt", "extra\n")
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "feat: extra")
	if _, err := GitRebase(ctx, repoDir, "main"); err != nil {
		t.Fatalf("GitRebase: %v", err)
	}

	// 10. Detached checkout commit
	detOut, err := GitCheckoutCommit(ctx, repoDir, baseSHA)
	if err != nil || !detOut.Detached || detOut.Commit != baseSHA {
		t.Fatalf("GitCheckoutCommit: out=%+v err=%v", detOut, err)
	}
}
