package app

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

func TestAppPlainDirectoryProjectAndMultipleThreads(t *testing.T) {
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
	a, err := New(ctx, root, db, map[string]agent.Adapter{"codex": rt}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		close(rt.release)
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

	plainDir := filepath.Join(root, "plain-workspace")
	if err := os.MkdirAll(plainDir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(plainDir, "notes.txt"), []byte("hello plain dir\n"), 0644); err != nil {
		t.Fatal(err)
	}

	var proj domain.Project
	if err := call("project.import", "imp-plain-001", ProjectParams{Path: plainDir}, &proj); err != nil {
		t.Fatalf("import plain dir: %v", err)
	}
	if proj.Name != "plain-workspace" || proj.HasGitBaseline() {
		t.Fatalf("unexpected plain project: %+v", proj)
	}

	// Multiple threads should succeed against the same plain directory.
	var thr1, thr2 domain.Thread
	if err := call("thread.create", "thr-plain-001", CreateParams{ProjectID: proj.ID, Runtime: "codex", Title: "Session 1"}, &thr1); err != nil {
		t.Fatalf("create first plain thread: %v", err)
	}
	if err := call("thread.create", "thr-plain-002", CreateParams{ProjectID: proj.ID, Runtime: "codex", Title: "Session 2"}, &thr2); err != nil {
		t.Fatalf("create second plain thread: %v", err)
	}
	if thr1.Worktree != proj.Path || thr2.Worktree != proj.Path || thr1.HasGitBaseline() {
		t.Fatalf("unexpected plain thread worktrees: %+v / %+v", thr1, thr2)
	}

	// File listing, file reading, and changes should work cleanly without Git errors.
	var nodes []workspace.FileNode
	if err := call("files", "", FileParams{ThreadID: thr1.ID, Path: "."}, &nodes); err != nil {
		t.Fatalf("list files in plain dir: %v", err)
	}
	if len(nodes) != 1 || nodes[0].Name != "notes.txt" {
		t.Fatalf("unexpected files: %+v", nodes)
	}

	var file workspace.File
	if err := call("file", "", FileParams{ThreadID: thr1.ID, Path: "notes.txt"}, &file); err != nil {
		t.Fatalf("read file in plain dir: %v", err)
	}
	if file.Text != "hello plain dir\n" {
		t.Fatalf("unexpected file text: %q", file.Text)
	}

	var changes []workspace.Change
	if err := call("changes", "", FileParams{ThreadID: thr1.ID}, &changes); err != nil {
		t.Fatalf("changes on plain dir should not error: %v", err)
	}
	if len(changes) != 0 {
		t.Fatalf("expected 0 changes for plain dir, got %+v", changes)
	}

	// Empty git repo (git init with no commits) should also import cleanly without error.
	if gitExe, err := exec.LookPath("git"); err == nil {
		emptyRepo := filepath.Join(root, "empty-git")
		if err := os.MkdirAll(emptyRepo, 0755); err != nil {
			t.Fatal(err)
		}
		if out, err := exec.CommandContext(ctx, gitExe, "init", emptyRepo).CombinedOutput(); err != nil {
			t.Fatalf("git init: %v: %s", err, out)
		}
		var emptyProj domain.Project
		if err := call("project.import", "imp-empty-git-001", ProjectParams{Path: emptyRepo}, &emptyProj); err != nil {
			t.Fatalf("import empty git repo: %v", err)
		}
		if emptyProj.Name != "empty-git" || emptyProj.HasGitBaseline() {
			t.Fatalf("unexpected empty git project: %+v", emptyProj)
		}
	}
}

func TestAppConcurrentSessionsSameProjectDirectory(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	rtCodex := steerCaptureRuntime{
		started: make(chan string, 4),
		steered: make(chan string, 4),
		release: make(chan struct{}),
	}
	rtAgy := steerCaptureRuntime{
		started: make(chan string, 4),
		steered: make(chan string, 4),
		release: make(chan struct{}),
	}
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": rtCodex,
		"agy":   rtAgy,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		close(rtCodex.release)
		close(rtAgy.release)
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) {
		t.Helper()
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			t.Fatalf("%s: %v", method, err)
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
	}

	sharedDir := filepath.Join(root, "shared-repo")
	if err := os.MkdirAll(sharedDir, 0755); err != nil {
		t.Fatal(err)
	}
	var proj domain.Project
	call("project.import", "imp-conc-001", ProjectParams{Path: sharedDir}, &proj)

	var thr1, thr2, thr3 domain.Thread
	call("thread.create", "thr-conc-001", CreateParams{ProjectID: proj.ID, Runtime: "codex", Title: "Session 1"}, &thr1)
	call("thread.create", "thr-conc-002", CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "Session 2"}, &thr2)
	call("thread.create", "thr-conc-003", CreateParams{ProjectID: proj.ID, Runtime: "codex", Title: "Session 3"}, &thr3)
	if thr1.Worktree != proj.Path || thr2.Worktree != proj.Path || thr3.Worktree != proj.Path {
		t.Fatalf("expected all 3 sessions to share %q, got %q / %q / %q", proj.Path, thr1.Worktree, thr2.Worktree, thr3.Worktree)
	}

	// Send simultaneously to 3 separate sessions in the SAME project directory + a 2nd queued turn on Session 1.
	var r1, r1Queued, r2, r3 domain.Run
	call("run.send", "send-conc-1", TextParams{ThreadID: thr1.ID, Text: "task 1"}, &r1)
	call("run.send", "send-conc-1b", TextParams{ThreadID: thr1.ID, Text: "task 1 follow-up"}, &r1Queued)
	call("run.send", "send-conc-2", TextParams{ThreadID: thr2.ID, Text: "task 2"}, &r2)
	call("run.send", "send-conc-3", TextParams{ThreadID: thr3.ID, Text: "task 3"}, &r3)

	// All 3 sessions MUST start concurrently without waiting for each other!
	gotStarted := make(map[string]bool, 3)
	deadline := time.After(5 * time.Second)
	for len(gotStarted) < 3 {
		select {
		case id := <-rtCodex.started:
			gotStarted[id] = true
		case id := <-rtAgy.started:
			gotStarted[id] = true
		case <-deadline:
			t.Fatalf("timed out waiting for all 3 concurrent sessions to start; started=%+v", gotStarted)
		}
	}
	if !gotStarted[r1.ID] || !gotStarted[r2.ID] || !gotStarted[r3.ID] {
		t.Fatalf("expected r1, r2, r3 to all run concurrently, got %+v", gotStarted)
	}
	// Follow-up message on Session 1 MUST still stay queued while Session 1 is active.
	savedQueued, err := db.Run(r1Queued.ID)
	if err != nil {
		t.Fatal(err)
	}
	if savedQueued.State != domain.Queued {
		t.Fatalf("expected follow-up on busy session 1 to stay queued, got %s", savedQueued.State)
	}
}
