package app

import (
	"context"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

type scriptedRetryCall struct {
	ProviderID string
	Input      string
}

type scriptedRetryRuntime struct {
	mu        sync.Mutex
	calls     []scriptedRetryCall
	evictions []string
	handler   func(attempt int, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome
}

func (*scriptedRetryRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r *scriptedRetryRuntime) EvictThread(threadID string) {
	r.mu.Lock()
	r.evictions = append(r.evictions, threadID)
	r.mu.Unlock()
}

func (*scriptedRetryRuntime) Close() error { return nil }

func (r *scriptedRetryRuntime) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	r.mu.Lock()
	idx := len(r.calls)
	r.calls = append(r.calls, scriptedRetryCall{
		ProviderID: spec.Thread.ProviderID,
		Input:      spec.Run.Input,
	})
	h := r.handler
	r.mu.Unlock()
	return h(idx, spec, sink, controls)
}

func setupRetryTestApp(t *testing.T, rt *scriptedRetryRuntime, backoffs []time.Duration) (*App, *store.Store, domain.Thread, func(string, string, any, any), func(string, domain.State) domain.Run) {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("Git is required")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	t.Cleanup(cancel)

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })

	a, err := New(ctx, root, db, map[string]agent.Adapter{"agy": rt}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	a.retryBackoffs = backoffs
	t.Cleanup(func() {
		cancel()
		a.Wait()
	})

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
	waitRun := func(runID string, want domain.State) domain.Run {
		t.Helper()
		deadline := time.Now().Add(6 * time.Second)
		for time.Now().Before(deadline) {
			r, err := db.Run(runID)
			if err == nil && r.State == want {
				return r
			}
			time.Sleep(15 * time.Millisecond)
		}
		r, _ := db.Run(runID)
		t.Fatalf("run %s did not reach %s (got %s: %q)", runID, want, r.State, r.Detail)
		return domain.Run{}
	}

	repo := createGitProject(t, root, "retry-repo")
	var proj domain.Project
	call("project.import", "imp-retry", ProjectParams{Path: repo}, &proj)
	var thr domain.Thread
	call("thread.create", "thr-retry", CreateParams{
		ProjectID: proj.ID,
		Title:     "Retry Test",
		Runtime:   "agy",
		Model:     "gemini-4-neon",
	}, &thr)
	return a, db, thr, call, waitRun
}

func TestAutoRetryContinuesMidTurnProgressWithoutRepeatingWork(t *testing.T) {
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			if err := sink.Bound("agy-sess-1", spec.Thread.Model); err != nil {
				return agent.Result(domain.Failed, err.Error())
			}
			if err := sink.Started("turn-" + spec.Run.ID); err != nil {
				return agent.Result(domain.Failed, err.Error())
			}
			if attempt == 0 {
				_ = sink.Update(agent.Update{ID: "think-1", Kind: "reasoning", Title: "Thinking", Text: "First step reasoning", Status: "completed"})
				_ = sink.Update(agent.Update{ID: "call-1", Kind: "tool", Title: "edit_file", Text: "edited app.go", Status: "completed"})
				out := agent.Result(domain.Failed, "There was a network issue connecting to the server, please try again.")
				out.Retryable = true
				return out
			}
			// Reuse colliding ID "think-1" to verify streamSink prefixes retry attempt IDs.
			_ = sink.Update(agent.Update{ID: "think-1", Kind: "reasoning", Title: "Thinking", Text: "Resumed reasoning", Status: "completed"})
			_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "All done after retry.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	_, db, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond, 15 * time.Millisecond})

	var r1 domain.Run
	call("run.send", "send-retry-1", TextParams{ThreadID: thr.ID, Text: "refactor CLI isolation"}, &r1)
	waitRun(r1.ID, domain.Completed)

	rt.mu.Lock()
	calls := append([]scriptedRetryCall(nil), rt.calls...)
	rt.mu.Unlock()
	if len(calls) != 2 {
		t.Fatalf("expected 2 attempts (initial + 1 auto-retry), got %d: %+v", len(calls), calls)
	}
	if calls[1].ProviderID != "agy-sess-1" {
		t.Fatalf("expected retry attempt to resume bound session agy-sess-1, got %q", calls[1].ProviderID)
	}
	if calls[1].Input != autoRetryContinuePrompt {
		t.Fatalf("expected mid-turn retry to send continuation prompt, got %q", calls[1].Input)
	}

	snap, err := db.Snapshot(context.Background(), thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	var sawFirstThink, sawResumedThink, sawRetryRecovered, sawReply bool
	for _, e := range snap.Timeline {
		if e.RunID != r1.ID {
			continue
		}
		if e.Kind == "reasoning" && strings.Contains(e.Text, "First step reasoning") {
			sawFirstThink = true
		}
		if e.Kind == "reasoning" && strings.Contains(e.Text, "Resumed reasoning") {
			sawResumedThink = true
		}
		if e.Kind == "diagnostic" && e.Title == "retry" && e.Status == "completed" {
			sawRetryRecovered = true
		}
		if e.Kind == "assistant" && strings.Contains(e.Text, "All done after retry.") {
			sawReply = true
		}
	}
	if !sawFirstThink || !sawResumedThink || !sawRetryRecovered || !sawReply {
		t.Fatalf("missing expected timeline records after retry recovery: firstThink=%v resumedThink=%v retryRecovered=%v reply=%v",
			sawFirstThink, sawResumedThink, sawRetryRecovered, sawReply)
	}
}

func TestAutoRetryResendsOriginalPromptWhenFailedBeforeProgress(t *testing.T) {
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			if attempt == 0 {
				return agent.Result(domain.Failed, `Post "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse": EOF`)
			}
			_ = sink.Bound("agy-sess-2", spec.Thread.Model)
			_ = sink.Started("turn-" + spec.Run.ID)
			_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "Recovered on fresh attempt.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	_, _, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})

	var r1 domain.Run
	call("run.send", "send-retry-2", TextParams{ThreadID: thr.ID, Text: "build release notes"}, &r1)
	waitRun(r1.ID, domain.Completed)

	rt.mu.Lock()
	calls := append([]scriptedRetryCall(nil), rt.calls...)
	rt.mu.Unlock()
	if len(calls) != 2 {
		t.Fatalf("expected 2 attempts, got %d", len(calls))
	}
	if !strings.Contains(calls[1].Input, "build release notes") {
		t.Fatalf("expected pre-progress retry to resend original prompt, got %q", calls[1].Input)
	}
}

func TestAutoRetryStopsImmediatelyOnCancelAndSkipsPermanentErrors(t *testing.T) {
	// 1. User cancel interrupts retry countdown immediately without waiting full backoff.
	entered := make(chan struct{}, 1)
	rtCancel := &scriptedRetryRuntime{
		handler: func(attempt int, _ agent.Spec, _ agent.Sink, _ <-chan agent.Control) agent.Outcome {
			if attempt == 0 {
				select {
				case entered <- struct{}{}:
				default:
				}
			}
			out := agent.Result(domain.Failed, "There was a network issue connecting to the server, please try again.")
			out.Retryable = true
			return out
		},
	}
	_, _, thr, call, waitRun := setupRetryTestApp(t, rtCancel, []time.Duration{5 * time.Second})

	start := time.Now()
	var r1 domain.Run
	call("run.send", "send-cancel-1", TextParams{ThreadID: thr.ID, Text: "long task"}, &r1)
	<-entered
	time.Sleep(40 * time.Millisecond)
	call("run.cancel", "cancel-retry-1", RunParams{RunID: r1.ID}, nil)
	got := waitRun(r1.ID, domain.Interrupted)
	if time.Since(start) > 2*time.Second {
		t.Fatalf("cancel during retry backoff took too long: %s", time.Since(start))
	}
	if !strings.Contains(got.Detail, "automatic retry") {
		t.Fatalf("expected cancel-during-retry detail, got %q", got.Detail)
	}

	// 2. Permanent auth / verification errors must NEVER auto-retry.
	for _, permErr := range []string{
		"Authentication required: not signed in",
		"Verification Required",
		"Verify your account to continue. Please try again.",
	} {
		rtPerm := &scriptedRetryRuntime{
			handler: func(_ int, _ agent.Spec, _ agent.Sink, _ <-chan agent.Control) agent.Outcome {
				return agent.Result(domain.Failed, permErr)
			},
		}
		_, _, thr2, call2, waitRun2 := setupRetryTestApp(t, rtPerm, []time.Duration{10 * time.Millisecond, 10 * time.Millisecond})
		var r2 domain.Run
		call2("run.send", "send-perm-"+domain.ID()[:6], TextParams{ThreadID: thr2.ID, Text: "hello"}, &r2)
		waitRun2(r2.ID, domain.Failed)
		rtPerm.mu.Lock()
		nCalls := len(rtPerm.calls)
		rtPerm.mu.Unlock()
		if nCalls != 1 {
			t.Fatalf("permanent auth/verification failure %q must not auto-retry, got %d attempts", permErr, nCalls)
		}
	}
}

func TestAutoRetryRecoversFromAGYExecutorModelNotFoundError(t *testing.T) {
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			if attempt == 0 {
				return agent.Result(domain.Failed, "failed to construct executor: unknown model key MODEL_PLACEHOLDER_M535: model not found")
			}
			_ = sink.Bound("agy-sess-3", spec.Thread.Model)
			_ = sink.Started("turn-" + spec.Run.ID)
			_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "Recovered after model catalog reload.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	_, _, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})

	var r1 domain.Run
	call("run.send", "send-retry-exec", TextParams{ThreadID: thr.ID, Text: "fix issue"}, &r1)
	waitRun(r1.ID, domain.Completed)

	rt.mu.Lock()
	calls := append([]scriptedRetryCall(nil), rt.calls...)
	rt.mu.Unlock()
	if len(calls) != 2 {
		t.Fatalf("expected 2 attempts for AGY executor model error, got %d", len(calls))
	}
	if !strings.Contains(calls[1].Input, "fix issue") {
		t.Fatalf("expected retry to resend original prompt, got %q", calls[1].Input)
	}
}

func TestAutoRetryMidTurnWithoutSessionDoesNotRepeatRawPrompt(t *testing.T) {
	var seenSpecs []agent.Spec
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			seenSpecs = append(seenSpecs, spec)
			if attempt == 0 {
				// Simulate partial tool execution WITHOUT calling sink.Bound(...) before transient error.
				_ = sink.Started("turn-" + spec.Run.ID)
				_ = sink.Update(agent.Update{ID: "call-edit-1", Kind: "tool", Title: "edit_file", Text: "updated internal/app/foo.go", Status: "completed"})
				out := agent.Result(domain.Failed, "There was a network issue connecting to the server, please try again.")
				out.Retryable = true
				return out
			}
			_ = sink.Bound("agy-sess-recovered", spec.Thread.Model)
			_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "Continued cleanly without repeating edits.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	_, _, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})

	var r1 domain.Run
	call("run.send", "send-mid-nosess", TextParams{
		ThreadID: thr.ID,
		Text:     "deploy database migration",
		Skills:   []domain.SkillInvocation{{Name: "migrate"}},
	}, &r1)
	waitRun(r1.ID, domain.Completed)

	if len(seenSpecs) != 2 {
		t.Fatalf("expected 2 attempts, got %d", len(seenSpecs))
	}
	retrySpec := seenSpecs[1]
	if len(retrySpec.Run.Skills) != 0 || len(retrySpec.Run.Attachments) != 0 {
		t.Fatalf("mid-turn retry without session must clear Skills/Attachments, got skills=%v att=%v", retrySpec.Run.Skills, retrySpec.Run.Attachments)
	}
	if !strings.Contains(retrySpec.Run.Input, "do NOT repeat already-completed edits or commands") || !strings.Contains(retrySpec.Run.Input, "edit_file") {
		t.Fatalf("expected mid-turn retry prompt to carry completed step summary and no-repeat instruction, got:\n%s", retrySpec.Run.Input)
	}
}

func TestAutoRetryResendsOriginalPromptOnReasoningOnlyWithoutSession(t *testing.T) {
	var seenSpecs []agent.Spec
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			seenSpecs = append(seenSpecs, spec)
			if attempt == 0 {
				// Empty-text assistant status event + reasoning arrived before network drop, with NO bound session and NO side effects.
				_ = sink.Started("turn-" + spec.Run.ID)
				_ = sink.Update(agent.Update{ID: "asst-status-0", Kind: "assistant", Title: "AGY", Text: "", Status: "inProgress"})
				_ = sink.Update(agent.Update{ID: "think-0", Kind: "reasoning", Title: "Thinking", Text: "Planning approach...", Status: "completed"})
				out := agent.Result(domain.Failed, "There was a network issue connecting to the server, please try again.")
				out.Retryable = true
				return out
			}
			_ = sink.Bound("agy-sess-after-think", spec.Thread.Model)
			_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "Completed cleanly after reasoning-only blip.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	_, _, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})

	var r1 domain.Run
	call("run.send", "send-reason-only", TextParams{
		ThreadID: thr.ID,
		Text:     "summarize architecture",
		Skills:   []domain.SkillInvocation{{Name: "arch"}},
	}, &r1)
	waitRun(r1.ID, domain.Completed)

	if len(seenSpecs) != 2 {
		t.Fatalf("expected 2 attempts (initial + resend after reasoning-only blip), got %d", len(seenSpecs))
	}
	if !strings.Contains(seenSpecs[1].Run.Input, "summarize architecture") || len(seenSpecs[1].Run.Skills) != 1 {
		t.Fatalf("expected reasoning/status-only retry without session to resend original prompt & skills, got input=%q skills=%v", seenSpecs[1].Run.Input, seenSpecs[1].Run.Skills)
	}
}

func TestSilentRetryMidTurnVerificationRecoversWithoutDiagnostics(t *testing.T) {
	const verifDetail = "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser."
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			if err := sink.Bound("agy-sess-verif", spec.Thread.Model); err != nil {
				return agent.Result(domain.Failed, err.Error())
			}
			if err := sink.Started("turn-" + spec.Run.ID); err != nil {
				return agent.Result(domain.Failed, err.Error())
			}
			if attempt == 0 {
				_ = sink.Update(agent.Update{ID: "think-1", Kind: "reasoning", Title: "Thinking", Text: "Step 80 reasoning", Status: "completed"})
				_ = sink.Update(agent.Update{ID: "call-80", Kind: "tool", Title: "edit_file", Text: "edited handler.go", Status: "completed"})
				out := agent.Result(domain.Failed, verifDetail)
				out.SilentRetry = true
				return out
			}
			// Colliding IDs must be prefixed so prior timeline entries stay intact.
			_ = sink.Update(agent.Update{ID: "think-1", Kind: "reasoning", Title: "Thinking", Text: "Continued after silent retry", Status: "completed"})
			_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "Finished cleanly.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	a, db, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})
	a.silentRetryDelays = []time.Duration{10 * time.Millisecond, 10 * time.Millisecond}

	var r1 domain.Run
	call("run.send", "send-silent-1", TextParams{ThreadID: thr.ID, Text: "implement pagination"}, &r1)
	waitRun(r1.ID, domain.Completed)

	rt.mu.Lock()
	calls := append([]scriptedRetryCall(nil), rt.calls...)
	evictions := append([]string(nil), rt.evictions...)
	rt.mu.Unlock()
	if len(calls) != 2 {
		t.Fatalf("expected 2 attempts (initial + 1 silent retry), got %d: %+v", len(calls), calls)
	}
	if len(evictions) != 1 || evictions[0] != thr.ID {
		t.Fatalf("expected silent retry to evict thread %q on first retry, got %v", thr.ID, evictions)
	}
	if calls[1].ProviderID != "agy-sess-verif" || calls[1].Input != autoRetryContinuePrompt {
		t.Fatalf("expected mid-turn silent retry to resume agy-sess-verif with continue prompt, got %+v", calls[1])
	}

	snap, err := db.Snapshot(context.Background(), thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	var sawFirstThink, sawResumedThink, sawReply bool
	for _, e := range snap.Timeline {
		if e.RunID != r1.ID {
			continue
		}
		if e.Kind == "diagnostic" && e.Title == "retry" {
			t.Fatalf("silent retry must not emit retry diagnostic entries, got %+v", e)
		}
		if e.Kind == "reasoning" && strings.Contains(e.Text, "Step 80 reasoning") {
			sawFirstThink = true
		}
		if e.Kind == "reasoning" && strings.Contains(e.Text, "Continued after silent retry") {
			sawResumedThink = true
		}
		if e.Kind == "assistant" && strings.Contains(e.Text, "Finished cleanly.") {
			sawReply = true
		}
	}
	if !sawFirstThink || !sawResumedThink || !sawReply {
		t.Fatalf("missing timeline entries after silent retry recovery: firstThink=%v resumedThink=%v reply=%v",
			sawFirstThink, sawResumedThink, sawReply)
	}
}

func TestSilentRetryPreProgressResendsOriginalPrompt(t *testing.T) {
	var seenSpecs []agent.Spec
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			seenSpecs = append(seenSpecs, spec)
			if attempt == 0 {
				out := agent.Result(domain.Failed, "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser.")
				out.SilentRetry = true
				return out
			}
			_ = sink.Bound("agy-sess-fresh", spec.Thread.Model)
			_ = sink.Started("turn-" + spec.Run.ID)
			_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "Recovered cleanly.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	a, db, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})
	a.silentRetryDelays = []time.Duration{10 * time.Millisecond}

	var r1 domain.Run
	call("run.send", "send-silent-pre", TextParams{
		ThreadID: thr.ID,
		Text:     "audit API handlers",
		Skills:   []domain.SkillInvocation{{Name: "audit"}},
	}, &r1)
	waitRun(r1.ID, domain.Completed)

	if len(seenSpecs) != 2 {
		t.Fatalf("expected 2 attempts, got %d", len(seenSpecs))
	}
	if !strings.Contains(seenSpecs[1].Run.Input, "audit API handlers") || len(seenSpecs[1].Run.Skills) != 1 {
		t.Fatalf("expected pre-progress silent retry to resend original prompt & skills, got input=%q skills=%v", seenSpecs[1].Run.Input, seenSpecs[1].Run.Skills)
	}
	snap, err := db.Snapshot(context.Background(), thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range snap.Timeline {
		if e.RunID == r1.ID && e.Kind == "diagnostic" && e.Title == "retry" {
			t.Fatalf("silent retry must not emit retry diagnostics, got %+v", e)
		}
	}
}

func TestSilentRetryExhaustsQuietlyAndRecordsAuthFailure(t *testing.T) {
	const verifDetail = "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser."
	rt := &scriptedRetryRuntime{
		handler: func(_ int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			_ = sink.Bound("agy-sess-locked", spec.Thread.Model)
			_ = sink.Started("turn-" + spec.Run.ID)
			out := agent.Result(domain.Failed, verifDetail)
			out.SilentRetry = true
			return out
		},
	}

	a, db, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})
	a.silentRetryDelays = []time.Duration{10 * time.Millisecond, 10 * time.Millisecond}
	fakeNow := time.Now().Add(10 * time.Minute)
	a.quotaSync.mu.Lock()
	a.quotaSync.now = func() time.Time { return fakeNow }
	a.quotaSync.randIntn = func(int) int { return 0 }
	a.quotaSync.mu.Unlock()

	var r1 domain.Run
	call("run.send", "send-silent-exhaust", TextParams{ThreadID: thr.ID, Text: "hello"}, &r1)
	got := waitRun(r1.ID, domain.Failed)
	if got.Detail != verifDetail {
		t.Fatalf("detail = %q, want %q", got.Detail, verifDetail)
	}

	rt.mu.Lock()
	nCalls := len(rt.calls)
	rt.mu.Unlock()
	if nCalls != 3 {
		t.Fatalf("expected 3 total attempts (initial + 2 silent retries), got %d", nCalls)
	}

	snap, err := db.Snapshot(context.Background(), thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range snap.Timeline {
		if e.RunID == r1.ID && e.Kind == "diagnostic" && e.Title == "retry" {
			t.Fatalf("exhausted silent retry must not emit retry diagnostics, got %+v", e)
		}
	}

	// Verify quota sync auth failure backoff was recorded once retries exhausted.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		a.quotaSync.mu.Lock()
		st := a.quotaSync.byRT["agy"]
		ok := st != nil && st.backoffUntil.After(fakeNow)
		a.quotaSync.mu.Unlock()
		if ok {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatal("expected exhausted silent verification failure to record quota auth failure backoff")
}

func TestSilentRetryResetsConsecutiveBudgetAfterNewProgressWithinTotalCap(t *testing.T) {
	const verifDetail = "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser."

	t.Run("recovers-across-multiple-progress-segments", func(t *testing.T) {
		rt := &scriptedRetryRuntime{
			handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
				_ = sink.Bound("agy-sess-long", spec.Thread.Model)
				_ = sink.Started("turn-" + spec.Run.ID)
				_ = sink.Update(agent.Update{ID: "call-step", Kind: "tool", Title: "read_file", Text: "progress step", Status: "completed"})
				if attempt < 3 {
					out := agent.Result(domain.Failed, verifDetail)
					out.SilentRetry = true
					return out
				}
				_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "Long run completed.", Status: "completed"})
				return agent.Result(domain.Completed, "")
			},
		}
		a, _, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{10 * time.Millisecond})
		a.silentRetryDelays = []time.Duration{5 * time.Millisecond, 5 * time.Millisecond}

		var r1 domain.Run
		call("run.send", "send-silent-long", TextParams{ThreadID: thr.ID, Text: "long multi-phase task"}, &r1)
		waitRun(r1.ID, domain.Completed)

		rt.mu.Lock()
		nCalls := len(rt.calls)
		rt.mu.Unlock()
		if nCalls != 4 {
			t.Fatalf("expected 4 attempts (initial + 3 silent retries with progress), got %d", nCalls)
		}
	})

	t.Run("stops-at-total-cap-even-with-progress", func(t *testing.T) {
		rt := &scriptedRetryRuntime{
			handler: func(_ int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
				_ = sink.Bound("agy-sess-cap", spec.Thread.Model)
				_ = sink.Started("turn-" + spec.Run.ID)
				_ = sink.Update(agent.Update{ID: "call-step", Kind: "tool", Title: "read_file", Text: "progress step", Status: "completed"})
				out := agent.Result(domain.Failed, verifDetail)
				out.SilentRetry = true
				return out
			},
		}
		a, _, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{10 * time.Millisecond})
		a.silentRetryDelays = []time.Duration{5 * time.Millisecond, 5 * time.Millisecond}

		var r1 domain.Run
		call("run.send", "send-silent-cap", TextParams{ThreadID: thr.ID, Text: "endless blip"}, &r1)
		waitRun(r1.ID, domain.Failed)

		rt.mu.Lock()
		nCalls := len(rt.calls)
		rt.mu.Unlock()
		// 2 silent delays -> maxTotalSilent = 4 -> 1 initial + 4 silent retries = 5 total attempts.
		if nCalls != 5 {
			t.Fatalf("expected total silent retry cap of 5 attempts (1 initial + 4 retries), got %d", nCalls)
		}
	})
}

func TestSilentRetryStopsImmediatelyOnCancelWithoutDiagnostics(t *testing.T) {
	entered := make(chan struct{}, 1)
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, _ agent.Spec, _ agent.Sink, _ <-chan agent.Control) agent.Outcome {
			if attempt == 0 {
				select {
				case entered <- struct{}{}:
				default:
				}
			}
			out := agent.Result(domain.Failed, "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser.")
			out.SilentRetry = true
			return out
		},
	}

	a, db, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{15 * time.Millisecond})
	a.silentRetryDelays = []time.Duration{5 * time.Second}

	start := time.Now()
	var r1 domain.Run
	call("run.send", "send-silent-cancel", TextParams{ThreadID: thr.ID, Text: "cancel me"}, &r1)
	<-entered
	time.Sleep(40 * time.Millisecond)
	call("run.cancel", "cancel-silent-1", RunParams{RunID: r1.ID}, nil)
	waitRun(r1.ID, domain.Interrupted)
	if time.Since(start) > 2*time.Second {
		t.Fatalf("cancel during silent retry backoff took too long: %s", time.Since(start))
	}
	snap, err := db.Snapshot(context.Background(), thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range snap.Timeline {
		if e.RunID == r1.ID && e.Kind == "diagnostic" && e.Title == "retry" {
			t.Fatalf("cancel during silent retry must not emit retry diagnostics, got %+v", e)
		}
	}
}

func TestMultiAttemptHostAutoRetrySettlesAllEarlierRetryDiagnostics(t *testing.T) {
	rt := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			_ = sink.Bound("sess-multi-retry", spec.Thread.Model)
			_ = sink.Started("turn-multi")
			if attempt < 2 {
				out := agent.Result(domain.Failed, "HTTP 503 temporary upstream timeout")
				out.Retryable = true
				return out
			}
			_ = sink.Update(agent.Update{ID: "msg-ok", Kind: "assistant", Title: "AGY", Text: "Recovered on second retry.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	a, db, thr, call, waitRun := setupRetryTestApp(t, rt, []time.Duration{5 * time.Millisecond, 5 * time.Millisecond})
	_ = a
	var r1 domain.Run
	call("run.send", "send-multi-retry", TextParams{ThreadID: thr.ID, Text: "recover twice"}, &r1)
	waitRun(r1.ID, domain.Completed)

	snap, err := db.Snapshot(context.Background(), thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	var sawCompleted, sawFailed int
	for _, e := range snap.Timeline {
		if e.RunID != r1.ID || e.Kind != "diagnostic" || e.Title != "retry" {
			continue
		}
		switch e.Status {
		case "completed":
			sawCompleted++
		case "failed":
			sawFailed++
		default:
			t.Fatalf("retry diagnostic %q remained unsettled with status %q (%s)", e.ID, e.Status, e.Text)
		}
	}
	if sawCompleted != 1 || sawFailed != 1 {
		t.Fatalf("expected 1 failed earlier attempt + 1 completed recovered attempt, got failed=%d completed=%d", sawFailed, sawCompleted)
	}
}
