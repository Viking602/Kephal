package app

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func TestAppRemoveProjectPreservesDiskAndCleansState(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	rt := steerCaptureRuntime{
		started: make(chan string, 4),
		steered: make(chan string, 4),
		release: make(chan struct{}),
	}
	a, err := New(ctx, root, db, map[string]agent.Adapter{"codex": rt}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	released := false
	releaseOnce := func() {
		if !released {
			released = true
			close(rt.release)
		}
	}
	defer func() {
		releaseOnce()
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) error {
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(raw, out); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	}

	dirA := filepath.Join(root, "project-alpha")
	dirB := filepath.Join(root, "project-beta")
	if err := os.MkdirAll(filepath.Join(dirA, "src"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dirB, 0755); err != nil {
		t.Fatal(err)
	}
	sentinelFile := filepath.Join(dirA, "src", "keep.txt")
	sentinelBody := "important user code — must never be touched\n"
	if err := os.WriteFile(sentinelFile, []byte(sentinelBody), 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dirB, "readme.md"), []byte("# Beta\n"), 0644); err != nil {
		t.Fatal(err)
	}

	var projA, projB domain.Project
	if err := call("project.import", "imp-rm-001", ProjectParams{Path: dirA}, &projA); err != nil {
		t.Fatalf("import dirA: %v", err)
	}
	if err := call("project.import", "imp-rm-002", ProjectParams{Path: dirB}, &projB); err != nil {
		t.Fatalf("import dirB: %v", err)
	}

	var thrA, thrB domain.Thread
	if err := call("thread.create", "thr-rm-001", CreateParams{ProjectID: projA.ID, Title: "Alpha session", Runtime: "codex"}, &thrA); err != nil {
		t.Fatalf("create thread A: %v", err)
	}
	if err := call("thread.create", "thr-rm-002", CreateParams{ProjectID: projB.ID, Title: "Beta session", Runtime: "codex"}, &thrB); err != nil {
		t.Fatalf("create thread B: %v", err)
	}

	// Start a run on thrA and verify removal is rejected while active.
	var runA domain.Run
	if err := call("run.send", "msg-rm-001", TextParams{ThreadID: thrA.ID, Text: "working"}, &runA); err != nil {
		t.Fatalf("send message: %v", err)
	}
	select {
	case <-rt.started:
	case <-ctx.Done():
		t.Fatal("timed out waiting for runA to start")
	}

	if err := call("project.remove", "rm-busy-001", ProjectRemoveParams{ProjectID: projA.ID}, nil); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("expected ErrConflict when removing project with active run, got %v", err)
	}

	// Let runA finish, then wait until snapshot shows it completed.
	releaseOnce()
	deadline := time.Now().Add(5 * time.Second)
	for {
		var snap domain.Snapshot
		if err := call("snapshot", "", ThreadParams{ThreadID: thrA.ID}, &snap); err != nil {
			t.Fatal(err)
		}
		done := false
		for _, r := range snap.Runs {
			if r.ID == runA.ID && r.State == domain.Completed {
				done = true
				break
			}
		}
		if done {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for runA to complete")
		}
		time.Sleep(25 * time.Millisecond)
	}

	// Now remove projA from Akivili.
	var removed bool
	if err := call("project.remove", "rm-ok-001", ProjectRemoveParams{ProjectID: projA.ID}, &removed); err != nil || !removed {
		t.Fatalf("remove projA failed: removed=%v err=%v", removed, err)
	}

	// Verify projA & thrA are gone from app state while projB & thrB remain intact.
	var snap domain.Snapshot
	if err := call("snapshot", "", ThreadParams{ThreadID: thrB.ID}, &snap); err != nil {
		t.Fatal(err)
	}
	if len(snap.Projects) != 1 || snap.Projects[0].ID != projB.ID {
		t.Fatalf("expected only projB to remain, got %+v", snap.Projects)
	}
	if len(snap.Threads) != 1 || snap.Threads[0].ID != thrB.ID {
		t.Fatalf("expected only thrB to remain, got %+v", snap.Threads)
	}

	// Verify the user's folder and files on disk are 100% untouched!
	gotBytes, err := os.ReadFile(sentinelFile)
	if err != nil {
		t.Fatalf("expected disk file to remain untouched after project.remove: %v", err)
	}
	if string(gotBytes) != sentinelBody {
		t.Fatalf("disk file contents changed: got %q want %q", string(gotBytes), sentinelBody)
	}

	// Removing again returns ErrNotFound.
	if err := call("project.remove", "rm-again-001", ProjectRemoveParams{ProjectID: projA.ID}, nil); !errors.Is(err, domain.ErrNotFound) {
		t.Fatalf("expected ErrNotFound on second removal, got %v", err)
	}

	// Re-importing the exact same folder works cleanly.
	var reimported domain.Project
	if err := call("project.import", "imp-re-001", ProjectParams{Path: dirA}, &reimported); err != nil {
		t.Fatalf("re-import dirA failed: %v", err)
	}
	if reimported.Name != "project-alpha" {
		t.Fatalf("unexpected re-imported project: %+v", reimported)
	}
}

func TestAppUpdateProjectAndWorkspaceMode(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	rt := steerCaptureRuntime{
		started: make(chan string, 2),
		steered: make(chan string, 2),
		release: make(chan struct{}),
	}
	close(rt.release)
	a, err := New(ctx, root, db, map[string]agent.Adapter{"codex": rt}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) error {
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(raw, out); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	}

	// Create a real Git repo so we can verify worktree vs local checkout mode.
	var proj domain.Project
	if err := call("project.create", "prj-crt-001", ProjectCreateParams{ParentDir: root, Name: "AkiviliDemo"}, &proj); err != nil {
		t.Fatalf("project.create: %v", err)
	}
	if !proj.HasGitBaseline() {
		t.Fatalf("expected created repo to have git baseline: %+v", proj)
	}
	if proj.EffectiveWorkspaceMode() != domain.WorkspaceLocal {
		t.Fatalf("expected default workspace mode to be WorkspaceLocal, got %q", proj.EffectiveWorkspaceMode())
	}

	// By default (without explicitly enabling worktree), thread.create runs directly in proj.Path.
	var defaultThr domain.Thread
	if err := call("thread.create", "thr-def-001", CreateParams{ProjectID: proj.ID, Title: "Default local session", Runtime: "codex"}, &defaultThr); err != nil {
		t.Fatalf("thread.create default: %v", err)
	}
	if defaultThr.Worktree != proj.Path || defaultThr.Branch != proj.Branch || defaultThr.WorkspaceMode != "" {
		t.Fatalf("expected default session to bind directly to %q (%q), got %q (%q) ws=%q", proj.Path, proj.Branch, defaultThr.Worktree, defaultThr.Branch, defaultThr.WorkspaceMode)
	}

	// Per-session opt-in: explicitly requesting WorkspaceWorktree on a default-local project creates an isolated worktree.
	var optInThr domain.Thread
	if err := call("thread.create", "thr-per-wt-001", CreateParams{
		ProjectID:     proj.ID,
		Title:         "Per-session opt-in worktree",
		Runtime:       "codex",
		WorkspaceMode: domain.WorkspaceWorktree,
	}, &optInThr); err != nil {
		t.Fatalf("thread.create per-session worktree: %v", err)
	}
	if optInThr.Worktree == proj.Path || optInThr.Branch != "kephal/"+optInThr.ID || optInThr.WorkspaceMode != domain.WorkspaceWorktree {
		t.Fatalf("expected per-session worktree opt-in, got worktree=%q branch=%q ws=%q", optInThr.Worktree, optInThr.Branch, optInThr.WorkspaceMode)
	}

	// Invalid WorkspaceMode is rejected cleanly.
	if err := call("thread.create", "thr-bad-ws-001", CreateParams{
		ProjectID:     proj.ID,
		Title:         "Invalid workspace mode",
		Runtime:       "codex",
		WorkspaceMode: domain.WorkspaceMode("invalid"),
	}, nil); err == nil {
		t.Fatal("expected error for invalid WorkspaceMode")
	}

	newName := "Kephal Custom"
	pinned := true
	archived := true
	defRT := "codex"
	defModel := "gpt-6.2-sol"
	defEff := domain.EffortHigh
	defSpeed := domain.TierFast
	wsWorktree := domain.WorkspaceWorktree
	icon := &domain.ProjectIcon{Kind: "lucide", Name: "rocket", Color: "rose"}

	var updated domain.Project
	if err := call("project.update", "prj-upd-001", ProjectUpdateParams{
		ProjectID:          proj.ID,
		Name:               &newName,
		Icon:               icon,
		Pinned:             &pinned,
		Archived:           &archived,
		DefaultRuntime:     &defRT,
		DefaultModel:       &defModel,
		DefaultEffort:      &defEff,
		DefaultServiceTier: &defSpeed,
		WorkspaceMode:      &wsWorktree,
	}, &updated); err != nil {
		t.Fatalf("project.update: %v", err)
	}
	if updated.Name != newName || !updated.Pinned || !updated.Archived ||
		updated.Icon == nil || updated.Icon.Name != "rocket" || updated.Icon.Color != "rose" ||
		updated.DefaultRuntime != "codex" || updated.DefaultModel != "gpt-6.2-sol" ||
		updated.DefaultEffort != domain.EffortHigh || updated.DefaultServiceTier != domain.TierFast ||
		updated.WorkspaceMode != domain.WorkspaceWorktree {
		t.Fatalf("unexpected updated project: %+v", updated)
	}

	// Re-importing the same directory preserves all project settings!
	var reimported domain.Project
	if err := call("project.import", "prj-reimp-001", ProjectParams{Path: proj.Path}, &reimported); err != nil {
		t.Fatalf("re-import: %v", err)
	}
	if reimported.Name != newName || !reimported.Pinned || !reimported.Archived || reimported.WorkspaceMode != domain.WorkspaceWorktree {
		t.Fatalf("re-import clobbered project settings: %+v", reimported)
	}

	// Explicitly opting into WorkspaceWorktree creates an isolated worktree and inherits project defaults.
	var thr domain.Thread
	if err := call("thread.create", "thr-wt-001", CreateParams{ProjectID: proj.ID, Title: "Opt-in worktree session", Runtime: "codex"}, &thr); err != nil {
		t.Fatalf("thread.create: %v", err)
	}
	if thr.Worktree == proj.Path || thr.Branch != "kephal/"+thr.ID || thr.WorkspaceMode != domain.WorkspaceWorktree {
		t.Fatalf("expected WorkspaceWorktree thread to create isolated worktree, got worktree=%q branch=%q ws=%q", thr.Worktree, thr.Branch, thr.WorkspaceMode)
	}
	if thr.Model != "gpt-6.2-sol" || thr.Effort != domain.EffortHigh || thr.ServiceTier != domain.TierFast {
		t.Fatalf("expected thread to inherit project defaults, got model=%q effort=%q tier=%q", thr.Model, thr.Effort, thr.ServiceTier)
	}

	// Even when the project opted into worktree, a single session can explicitly opt back into WorkspaceLocal.
	var localOverrideThr domain.Thread
	if err := call("thread.create", "thr-loc-ovr-001", CreateParams{
		ProjectID:     proj.ID,
		Title:         "Per-session local override",
		Runtime:       "codex",
		WorkspaceMode: domain.WorkspaceLocal,
	}, &localOverrideThr); err != nil {
		t.Fatalf("thread.create local override: %v", err)
	}
	if localOverrideThr.Worktree != proj.Path || localOverrideThr.Branch != proj.Branch || localOverrideThr.WorkspaceMode != "" {
		t.Fatalf("expected local override to bind directly to %q (%q), got %q (%q) ws=%q", proj.Path, proj.Branch, localOverrideThr.Worktree, localOverrideThr.Branch, localOverrideThr.WorkspaceMode)
	}

	// Resetting icon and model defaults clears them cleanly.
	unarchive := false
	var reset domain.Project
	if err := call("project.update", "prj-upd-002", ProjectUpdateParams{
		ProjectID:          proj.ID,
		ResetIcon:          true,
		ResetModelDefaults: true,
		Archived:           &unarchive,
	}, &reset); err != nil {
		t.Fatalf("project.update reset: %v", err)
	}
	if reset.Icon != nil || reset.DefaultModel != "" || reset.DefaultRuntime != "" || reset.Archived {
		t.Fatalf("expected reset icon/model/unarchive, got %+v", reset)
	}
	stored, err := db.Project(proj.ID)
	if err != nil {
		t.Fatalf("db.Project: %v", err)
	}
	if stored.Icon != nil || stored.DefaultModel != "" || stored.DefaultRuntime != "" || stored.Archived {
		t.Fatalf("expected persisted reset icon/model/unarchive, got %+v", stored)
	}
}
