package app

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"akivli/internal/domain"
	"akivli/internal/ipc"
	agent "akivli/internal/runtime"
	"akivli/internal/store"
	"akivli/internal/workspace"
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
