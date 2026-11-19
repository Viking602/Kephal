package app

import (
	"context"
	"encoding/json"
	"os/exec"
	goruntime "runtime"
	"strings"
	"testing"
	"time"

	"akivli/internal/ipc"
	agent "akivli/internal/runtime"
	"akivli/internal/store"
)

func TestInAppInstallerLifecycle(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": scriptedRuntime{}, "claude": scriptedRuntime{}, "agy": scriptedRuntime{},
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	// Inject fast deterministic command fixture
	a.installer.buildCmd = func(c context.Context, rt, method string) (*exec.Cmd, string, error) {
		if method == "" {
			method = "official"
		}
		if method == "fail" {
			if goruntime.GOOS == "windows" {
				return exec.CommandContext(c, "cmd.exe", "/c", "echo download error & exit /b 1"), method, nil
			}
			return exec.CommandContext(c, "sh", "-c", "echo download error; exit 1"), method, nil
		}
		if goruntime.GOOS == "windows" {
			return exec.CommandContext(c, "cmd.exe", "/c", "echo installing "+rt+" ok"), method, nil
		}
		return exec.CommandContext(c, "sh", "-c", "echo installing "+rt+" ok"), method, nil
	}

	call := func(method, cmdID string, in, out any) error {
		var b []byte
		if in != nil {
			b, _ = json.Marshal(in)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, _ := json.Marshal(res)
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	var status InstallStatusResponse
	if err := call("runtime.install.status", "", nil, &status); err != nil {
		t.Fatalf("runtime.install.status: %v", err)
	}
	if len(status.Options["codex"]) == 0 || len(status.Options["claude"]) == 0 || len(status.Options["agy"]) == 0 {
		t.Fatalf("missing install options: %+v", status.Options)
	}

	// Start successful install for agy
	var job InstallJob
	if err := call("runtime.install", "inst-agy-1", InstallParams{Runtime: "agy"}, &job); err != nil {
		t.Fatalf("runtime.install: %v", err)
	}
	if job.State != InstallRunning || job.Method != "official" {
		t.Fatalf("unexpected initial job: %+v", job)
	}

	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		if err := call("runtime.install.status", "", nil, &status); err != nil {
			t.Fatal(err)
		}
		if status.Jobs["agy"].State == InstallSucceeded {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	got := status.Jobs["agy"]
	if got.State != InstallSucceeded || !strings.Contains(got.Output, "installing agy ok") {
		t.Fatalf("install did not succeed with output: %+v", got)
	}

	// Failed install captures error and output cleanly
	if err := call("runtime.install", "inst-codex-fail", InstallParams{Runtime: "codex", Method: "fail"}, &job); err != nil {
		t.Fatalf("runtime.install fail fixture: %v", err)
	}
	deadline = time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		_ = call("runtime.install.status", "", nil, &status)
		if status.Jobs["codex"].State == InstallFailed {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if status.Jobs["codex"].State != InstallFailed || !strings.Contains(status.Jobs["codex"].Output, "download error") {
		t.Fatalf("failed install was not captured: %+v", status.Jobs["codex"])
	}
}
