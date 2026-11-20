package app

import (
	"context"
	"encoding/json"
	"os/exec"
	"testing"
	"time"

	"akivli/internal/domain"
	"akivli/internal/ipc"
	agent "akivli/internal/runtime"
	"akivli/internal/store"
)

type blockingShutdownRuntime struct {
	started      chan string
	ignoreCancel bool
}

func (blockingShutdownRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r blockingShutdownRuntime) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	if err := sink.Bound("codex-"+spec.Thread.ID, "gpt-5.3-codex"); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	if err := sink.Started("turn-" + spec.Run.ID); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	select {
	case r.started <- spec.Run.ID:
	default:
	}
	for {
		select {
		case <-ctx.Done():
			return agent.Result(domain.Interrupted, "Stopped when the application closed.")
		case c := <-controls:
			if c.Kind == "cancel" && !r.ignoreCancel {
				return agent.Result(domain.Interrupted, "Codex confirmed interruption.")
			}
		}
	}
}

func TestShutdownTerminatesActiveRunCleanlyAsInterrupted(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("Git is required")
	}
	for _, tc := range []struct {
		name         string
		ignoreCancel bool
	}{
		{name: "cooperative_cancel", ignoreCancel: false},
		{name: "force_cancel_on_ctx", ignoreCancel: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()

			root := t.TempDir()
			db, err := store.Open(ctx, root)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()

			rt := blockingShutdownRuntime{
				started:      make(chan string, 2),
				ignoreCancel: tc.ignoreCancel,
			}
			a, err := New(ctx, root, db, map[string]agent.Adapter{"codex": rt}, cancel)
			if err != nil {
				t.Fatal(err)
			}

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

			repo := createGitProject(t, root, "shutdown-demo")
			var proj domain.Project
			call("project.import", "imp-shut-01", ProjectParams{Path: repo}, &proj)
			var thr domain.Thread
			call("thread.create", "thr-shut-01", CreateParams{ProjectID: proj.ID, Runtime: "codex"}, &thr)

			var run domain.Run
			call("run.send", "send-shut-01", TextParams{ThreadID: thr.ID, Text: "long task"}, &run)
			select {
			case id := <-rt.started:
				if id != run.ID {
					t.Fatalf("started run %s, want %s", id, run.ID)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("timed out waiting for run to start")
			}

			shutStart := time.Now()
			a.RequestShutdown()
			a.Wait()
			if elapsed := time.Since(shutStart); elapsed > 4*time.Second {
				t.Fatalf("shutdown took too long: %v", elapsed)
			}

			got, err := db.Run(run.ID)
			if err != nil {
				t.Fatal(err)
			}
			if got.State != domain.Interrupted {
				t.Fatalf("run state after shutdown = %s (%q), want interrupted", got.State, got.Detail)
			}
			if got.Detail != "Stopped when the application closed." {
				t.Fatalf("unexpected shutdown detail = %q", got.Detail)
			}
			leased, err := db.IsLeased(thr.Worktree)
			if err != nil {
				t.Fatal(err)
			}
			if leased {
				t.Fatal("expected worktree lease to be released on shutdown")
			}
		})
	}
}
