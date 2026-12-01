package app

import (
	"context"
	"errors"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

type steerCaptureRuntime struct {
	started chan string
	steered chan string
	release chan struct{}
}

func (steerCaptureRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r steerCaptureRuntime) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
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
			return agent.Result(domain.Interrupted, "cancelled")
		case <-r.release:
			_ = sink.Update(agent.Update{ID: "reply", Kind: "assistant", Text: "done"})
			return agent.Result(domain.Completed, "")
		case c := <-controls:
			if c.Kind == "steer" {
				_ = sink.Update(agent.Update{ID: c.ID, Kind: "steer", Status: "acknowledged"})
				select {
				case r.steered <- c.Text:
				default:
				}
			} else if c.Kind == "cancel" {
				return agent.Result(domain.Interrupted, "interrupted")
			}
		}
	}
}

func TestAppQueueEditAndPromoteToSteer(t *testing.T) {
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

	rt := steerCaptureRuntime{
		started: make(chan string, 4),
		steered: make(chan string, 4),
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

	repo := createGitProject(t, root, "queue-demo")
	var proj domain.Project
	call("project.import", "imp-q-001", ProjectParams{Path: repo}, &proj)
	var thr domain.Thread
	call("thread.create", "thr-q-001", CreateParams{ProjectID: proj.ID, Runtime: "codex"}, &thr)

	var first domain.Run
	call("run.send", "send-q-001", TextParams{ThreadID: thr.ID, Text: "initial turn"}, &first)
	select {
	case id := <-rt.started:
		if id != first.ID {
			t.Fatalf("unexpected started run %s", id)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for initial run to start")
	}

	// Queue a follow-up message, edit it, then promote it straight into live Codex steer.
	var queued domain.Run
	call("run.send", "send-q-002", TextParams{ThreadID: thr.ID, Text: "draft follow-up", Attachments: []domain.Attachment{{Path: "screen.png"}}}, &queued)
	call("run.edit", "edit-q-002", EditRunParams{RunID: queued.ID, Text: "edited urgent steer"}, &queued)
	if queued.Input != "edited urgent steer" {
		t.Fatalf("run.edit did not update queued input: %+v", queued)
	}

	stale, err := json.Marshal(PromoteRunParams{RunID: queued.ID, Mode: PromoteSteer, ActiveRunID: "previous-turn"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.Handle(ctx, ipc.Request{Method: "run.promote", CommandID: "prom-q-stale", Params: stale}); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("steer targeting a previous turn: %v", err)
	}
	var promo store.PromoteResult
	call("run.promote", "prom-q-front", PromoteRunParams{RunID: queued.ID, Mode: PromoteFront}, &promo)
	if promo.Mode != PromoteFront || promo.InterruptedRunID != "" {
		t.Fatalf("queue reordering unexpectedly touched the running turn: %+v", promo)
	}
	call("run.promote", "prom-q-002", PromoteRunParams{RunID: queued.ID}, &promo)
	if promo.Mode != "steer" || promo.Text != "edited urgent steer" {
		t.Fatalf("expected live steer promotion, got %+v", promo)
	}

	select {
	case got := <-rt.steered:
		if got != "edited urgent steer" {
			t.Fatalf("runtime received wrong steer text: %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for Codex runtime to receive promoted steer control")
	}
	var live domain.Run
	readOnly := true
	call("run.steer", "steer-delegation", SteerParams{RunID: first.ID, Delegations: []domain.AgentMention{{Agent: "claude", ReadOnly: &readOnly}}}, &live)
	if live.ID != first.ID || live.State != domain.Running || len(live.Delegations) != 1 {
		t.Fatalf("unexpected steered run: %+v", live)
	}
	select {
	case body := <-rt.steered:
		if !strings.Contains(body, `agent="claude"`) || !strings.Contains(body, "read_only=true") {
			t.Fatalf("missing delegation in steer: %s", body)
		}
	case <-ctx.Done():
		t.Fatal("delegated steer did not arrive")
	}

}

func TestAppAGYQueuePromoteToSteerWithoutInterrupt(t *testing.T) {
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

	rt := steerCaptureRuntime{
		started: make(chan string, 4),
		steered: make(chan string, 4),
		release: make(chan struct{}),
	}
	a, err := New(ctx, root, db, map[string]agent.Adapter{"agy": rt}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		close(rt.release)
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

	repo := createGitProject(t, root, "agy-queue-demo")
	var proj domain.Project
	call("project.import", "imp-agy-q-001", ProjectParams{Path: repo}, &proj)
	var thr domain.Thread
	call("thread.create", "thr-agy-q-001", CreateParams{ProjectID: proj.ID, Runtime: "agy"}, &thr)

	var first domain.Run
	call("run.send", "send-agy-q-001", TextParams{ThreadID: thr.ID, Text: "initial agy turn"}, &first)
	select {
	case id := <-rt.started:
		if id != first.ID {
			t.Fatalf("unexpected started run %s", id)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for initial AGY run to start")
	}

	var queued domain.Run
	call("run.send", "send-agy-q-002", TextParams{ThreadID: thr.ID, Text: "background disconnect fix"}, &queued)

	var promo store.PromoteResult
	call("run.promote", "prom-agy-q-002", RunParams{RunID: queued.ID}, &promo)
	if promo.Mode != "steer" || promo.InterruptedRunID != "" || promo.Text != "background disconnect fix" {
		t.Fatalf("expected AGY live steer promotion without interrupt, got %+v", promo)
	}

	select {
	case got := <-rt.steered:
		if got != "background disconnect fix" {
			t.Fatalf("AGY runtime received wrong steer text: %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for AGY runtime to receive promoted steer control")
	}

	// Direct run.steer must also work on AGY without interrupting the active turn.
	var steered domain.Run
	call("run.steer", "direct-agy-steer-001", SteerParams{RunID: first.ID, Text: "direct agy guidance"}, &steered)
	select {
	case got := <-rt.steered:
		if got != "direct agy guidance" {
			t.Fatalf("AGY runtime received wrong direct steer text: %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for AGY runtime to receive direct steer control")
	}
}
