package app

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

type quotaProberTestAdapter struct {
	fullCalls       atomic.Int32
	quotaOnlyCalls  atomic.Int32
	quotaAllowedCnt atomic.Int32
	delay           time.Duration

	mu        sync.Mutex
	fullFn    func(ctx context.Context) agent.Info
	quotaFn   func(ctx context.Context) (*agent.AccountInfo, *agent.QuotaInfo)
	executeFn func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome
}

func (a *quotaProberTestAdapter) Probe(ctx context.Context) agent.Info {
	a.fullCalls.Add(1)
	if agent.AllowQuotaProbe(ctx) {
		a.quotaAllowedCnt.Add(1)
	}
	if a.delay > 0 {
		select {
		case <-time.After(a.delay):
		case <-ctx.Done():
			return agent.Info{}
		}
	}
	a.mu.Lock()
	fn := a.fullFn
	a.mu.Unlock()
	if fn != nil {
		return fn(ctx)
	}
	return agent.Info{}
}

func (a *quotaProberTestAdapter) ProbeQuota(ctx context.Context, _ domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	a.quotaOnlyCalls.Add(1)
	if agent.AllowQuotaProbe(ctx) {
		a.quotaAllowedCnt.Add(1)
	}
	if a.delay > 0 {
		select {
		case <-time.After(a.delay):
		case <-ctx.Done():
			return nil, nil
		}
	}
	a.mu.Lock()
	fn := a.quotaFn
	a.mu.Unlock()
	if fn != nil {
		return fn(ctx)
	}
	return nil, nil
}

func (a *quotaProberTestAdapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	a.mu.Lock()
	fn := a.executeFn
	a.mu.Unlock()
	if fn != nil {
		return fn(ctx, spec, sink)
	}
	return agent.Result(domain.Completed, "done")
}

func TestColdStartQuotaSyncRunsOnceAndDeduplicatesWarmProbesAndUI(t *testing.T) {
	dir := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db.Close() }()

	future := time.Now().Add(3 * time.Hour).Unix()
	ad := &quotaProberTestAdapter{
		delay: 60 * time.Millisecond,
		fullFn: func(ctx context.Context) agent.Info {
			info := agent.Info{
				Name:      "AGY",
				Version:   "1.5.13",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "dev@example.test"},
				Models:    []domain.ModelInfo{{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true}},
			}
			if agent.AllowQuotaProbe(ctx) {
				info.Quota = &agent.QuotaInfo{
					UpdatedAt: time.Now().Unix(),
					Buckets: []agent.QuotaBucket{{
						ID: "gemini-5h", Group: "Gemini Models", Label: "5h",
						UsedPercent: 22, WindowMinutes: 300, ResetsAt: future,
					}},
				}
			}
			return info
		},
		quotaFn: func(ctx context.Context) (*agent.AccountInfo, *agent.QuotaInfo) {
			if !agent.AllowQuotaProbe(ctx) {
				t.Error("ProbeQuota must receive AllowQuotaProbe context")
			}
			return &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "dev@example.test"},
				&agent.QuotaInfo{
					UpdatedAt: time.Now().Unix(),
					Buckets: []agent.QuotaBucket{{
						ID: "gemini-5h", Group: "Gemini Models", Label: "5h",
						UsedPercent: 37, WindowMinutes: 300, ResetsAt: future,
					}},
				}
		},
	}

	a, err := New(ctx, dir, db, map[string]agent.Adapter{"agy": ad}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	stopApp1 := sync.OnceFunc(func() {
		cancel()
		a.Wait()
		_ = db.Close()
	})
	defer stopApp1()

	// 1. Concurrent daemon WarmProbes + UI ColdStart RPC must share a single probe
	// and fetch live AGY quota exactly once.
	var wg sync.WaitGroup
	var uiRes map[string]agent.Info
	wg.Go(func() {
		a.WarmProbes(ctx)
	})
	time.Sleep(15 * time.Millisecond)
	wg.Go(func() {
		uiRes = a.probeRuntimes(ctx, ProbeParams{Runtime: "agy", ColdStart: true})
	})
	wg.Wait()

	if got := ad.fullCalls.Load(); got != 1 {
		t.Fatalf("expected concurrent WarmProbes + UI ColdStart to invoke 1 full probe, got %d", got)
	}
	if ad.quotaAllowedCnt.Load() != 1 {
		t.Fatalf("expected cold-start probe to authorize quota fetch once, got %d", ad.quotaAllowedCnt.Load())
	}
	if q := uiRes["agy"].Quota; q == nil || len(q.Buckets) != 1 || q.Buckets[0].UsedPercent != 22 {
		t.Fatalf("expected UI ColdStart to receive live AGY quota, got %+v", q)
	}

	// Immediate follow-up ColdStart within dedup window must hit cache with zero extra calls.
	dedupRes := a.probeRuntimes(ctx, ProbeParams{Runtime: "agy", ColdStart: true})
	if ad.fullCalls.Load() != 1 || ad.quotaOnlyCalls.Load() != 0 {
		t.Fatalf("expected ColdStart dedup within boot window, full=%d quotaOnly=%d", ad.fullCalls.Load(), ad.quotaOnlyCalls.Load())
	}
	if dedupRes["agy"].Quota == nil || dedupRes["agy"].Quota.Buckets[0].UsedPercent != 22 {
		t.Fatalf("unexpected dedup ColdStart result: %+v", dedupRes["agy"])
	}

	// Verify QuotaUpdated event was emitted to the store so UI followers stay synced.
	events, err := db.Events(ctx, 0)
	if err != nil {
		t.Fatal(err)
	}
	sawQuotaEvent := false
	for _, ev := range events {
		if ev.Kind == "QuotaUpdated" && ev.Source == "agy" {
			sawQuotaEvent = true
			break
		}
	}
	if !sawQuotaEvent {
		t.Fatalf("expected QuotaUpdated event in store, got %+v", events)
	}

	// 2. Simulate cold restart (new App instance loading warm probe_cache.json from disk):
	// WarmProbes must STILL automatically pull live quota once on cold start, using the
	// lightweight ProbeQuota fast path while preserving cached models & version.
	stopApp1()
	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	db2, err := store.Open(ctx2, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db2.Close() }()
	ad.fullCalls.Store(0)
	ad.quotaOnlyCalls.Store(0)
	ad.quotaAllowedCnt.Store(0)

	a2, err := New(ctx2, dir, db2, map[string]agent.Adapter{"agy": ad}, cancel2)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel2()
		a2.Wait()
	}()
	a2.WarmProbes(ctx2)

	if ad.fullCalls.Load() != 0 {
		t.Fatalf("expected cold restart with warm model cache to skip full Probe, got fullCalls=%d", ad.fullCalls.Load())
	}
	if ad.quotaOnlyCalls.Load() != 1 {
		t.Fatalf("expected cold restart WarmProbes to run ProbeQuota once, got %d", ad.quotaOnlyCalls.Load())
	}
	cached := a2.cachedRuntimes(domain.DefaultRuntimeSettings(), "agy")["agy"]
	if len(cached.Models) != 1 || cached.Models[0].ID != "gemini-4-neon" || cached.Version != "1.5.13" {
		t.Fatalf("expected ProbeQuota fast path to preserve cached models & version, got %+v", cached)
	}
	if cached.Quota == nil || len(cached.Quota.Buckets) != 1 || cached.Quota.Buckets[0].UsedPercent != 37 {
		t.Fatalf("expected cold restart to refresh AGY quota to 37%%, got %+v", cached.Quota)
	}
}

func TestQuotaSyncTaskProgressRandomizedScheduling(t *testing.T) {
	now := time.Date(2026, 11, 26, 12, 0, 0, 0, time.UTC)
	qs := &quotaSyncState{
		now:      func() time.Time { return now },
		randIntn: func(n int) int { return 0 }, // deterministic lower-bound rolls: target=4, minInt=75s, maxInt=180s, postRun=30s
		byRT:     make(map[string]*rtQuotaSync),
	}

	// Simulate cold-start sync at t=0.
	qs.recordSync("agy", now)

	// 1. Progress before min interval must NOT trigger even after reaching progress target.
	now = now.Add(30 * time.Second)
	for range 6 {
		if ok, _ := qs.onProgress("agy", 1); ok {
			t.Fatal("must not trigger mid-run sync before randomized min interval")
		}
	}

	// 2. Once min interval passes (t=75s) and progress target is reached, trigger with jitter in [1s, 7s].
	now = now.Add(45 * time.Second)
	ok, jitter := qs.onProgress("agy", 1)
	if !ok {
		t.Fatal("expected mid-run sync trigger once both progress target and min interval elapsed")
	}
	if jitter < quotaMidRunJitterMin || jitter > quotaMidRunJitterMax {
		t.Fatalf("mid-run jitter %v out of range [%v, %v]", jitter, quotaMidRunJitterMin, quotaMidRunJitterMax)
	}

	// While pending, additional progress must NOT double-trigger.
	if ok2, _ := qs.onProgress("agy", 10); ok2 {
		t.Fatal("must not double-trigger while sync is pending")
	}
	qs.clearPending("agy")
	qs.recordSync("agy", now)

	// 3. Slow task (only 1 progress unit after max interval >= 180s) triggers sync cleanly.
	now = now.Add(quotaSlowRunMinInterval)
	ok, _ = qs.onProgress("agy", 1)
	if !ok {
		t.Fatal("expected slow-task progress fallback trigger after max interval")
	}
	qs.clearPending("agy")
	qs.recordSync("agy", now)

	// 4. Post-run sync respects randomized post-run cooldown (skips at 10s, triggers at 35s).
	now = now.Add(10 * time.Second)
	if ok, _ := qs.onRunFinished("agy", domain.Completed); ok {
		t.Fatal("must not trigger post-run sync before post-run cooldown")
	}
	now = now.Add(25 * time.Second)
	ok, postJitter := qs.onRunFinished("agy", domain.Completed)
	if !ok || postJitter < quotaPostRunJitterMin || postJitter > quotaPostRunJitterMax {
		t.Fatalf("expected post-run sync after cooldown, ok=%v jitter=%v", ok, postJitter)
	}
	qs.clearPending("agy")

	// Interrupted runs (shutdown) must not schedule new syncs.
	if ok, _ := qs.onRunFinished("agy", domain.Interrupted); ok {
		t.Fatal("interrupted run must not schedule post-run sync")
	}

	// 5. Passive runtime (Claude) never triggers active polling.
	if ok, _ := qs.onProgress("claude", 20); ok {
		t.Fatal("claude should rely on passive stream quota, not active polling")
	}
	if ok, _ := qs.onRunFinished("claude", domain.Completed); ok {
		t.Fatal("claude should not trigger active post-run polling")
	}

	// 6. Failure backoff suppresses immediate retries until backoff expires.
	qs.recordFailure("agy", false, now)
	now = now.Add(30 * time.Second)
	if ok, _ := qs.onRunFinished("agy", domain.Completed); ok {
		t.Fatal("must honor failure backoff before retrying")
	}
	now = now.Add(quotaErrorBackoffMax)
	if ok, _ := qs.onRunFinished("agy", domain.Completed); !ok {
		t.Fatal("expected retry once failure backoff elapsed")
	}
}

func TestRunProgressTrackerDeduplicatesToolsPlansAndAssistantPhases(t *testing.T) {
	tr := newRunProgressTracker()

	// Running tool chunks must not count until terminal status; repeated completed updates deduplicate.
	if d := tr.observe(agent.Update{ID: "t1", Kind: "tool", Status: "inProgress", Text: "running"}); d != 0 {
		t.Fatalf("inProgress tool should add 0, got %d", d)
	}
	if d := tr.observe(agent.Update{ID: "t1", Kind: "tool", Status: "completed", Text: "ok"}); d != 1 {
		t.Fatalf("completed tool should add 1, got %d", d)
	}
	if d := tr.observe(agent.Update{ID: "t1", Kind: "tool", Status: "completed", Text: "ok2"}); d != 0 {
		t.Fatalf("duplicate completed tool should add 0, got %d", d)
	}

	// Plan creation adds +1; completing 2 steps adds +4.
	if d := tr.observe(agent.Update{ID: "plan", Kind: "plan", Text: `{"steps":[{"step":"A","status":"in_progress"},{"step":"B","status":"pending"}]}`}); d != 1 {
		t.Fatalf("initial plan should add 1, got %d", d)
	}
	if d := tr.observe(agent.Update{ID: "plan", Kind: "plan", Text: `{"steps":[{"step":"A","status":"completed"},{"step":"B","status":"completed"}]}`}); d != 4 {
		t.Fatalf("2 newly completed plan steps should add 4, got %d", d)
	}
	if d := tr.observe(agent.Update{ID: "plan", Kind: "plan", Text: `{"steps":[{"step":"A","status":"completed"},{"step":"B","status":"completed"}]}`}); d != 0 {
		t.Fatalf("unchanged plan should add 0, got %d", d)
	}

	// Streaming assistant deltas on the same entry ID count once; next phase counts once.
	if d := tr.observe(agent.Update{ID: "p0/msg", Kind: "assistant", Text: "hello ", Append: true}); d != 1 {
		t.Fatalf("first assistant phase should add 1, got %d", d)
	}
	if d := tr.observe(agent.Update{ID: "p0/msg", Kind: "assistant", Text: "world", Append: true}); d != 0 {
		t.Fatalf("same assistant phase delta should add 0, got %d", d)
	}
	if d := tr.observe(agent.Update{ID: "p1/msg", Kind: "assistant", Text: "done"}); d != 1 {
		t.Fatalf("next assistant phase should add 1, got %d", d)
	}
}

func TestExecuteTriggersTaskProgressQuotaSyncAndPreservesCacheOnTransientError(t *testing.T) {
	dir := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db.Close() }()

	future := time.Now().Add(4 * time.Hour).Unix()
	var syncStep atomic.Int32
	syncedCh := make(chan struct{}, 4)

	ad := &quotaProberTestAdapter{
		fullFn: func(ctx context.Context) agent.Info {
			return agent.Info{
				Name:      "AGY",
				Version:   "1.5.13",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "dev@example.test"},
				Models:    []domain.ModelInfo{{ID: "gemini-4-neon", IsDefault: true}},
				Quota: &agent.QuotaInfo{
					UpdatedAt: time.Now().Unix(),
					Buckets: []agent.QuotaBucket{{
						ID: "gemini-5h", Group: "Gemini Models", Label: "5h",
						UsedPercent: 10, WindowMinutes: 300, ResetsAt: future,
					}},
				},
			}
		},
		quotaFn: func(ctx context.Context) (*agent.AccountInfo, *agent.QuotaInfo) {
			step := syncStep.Add(1)
			defer func() {
				select {
				case syncedCh <- struct{}{}:
				default:
				}
			}()
			if step == 1 {
				// Live mid-run quota update: 10% -> 45%
				return &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "dev@example.test"},
					&agent.QuotaInfo{
						UpdatedAt: time.Now().Unix(),
						Buckets: []agent.QuotaBucket{{
							ID: "gemini-5h", Group: "Gemini Models", Label: "5h",
							UsedPercent: 45, WindowMinutes: 300, ResetsAt: future,
						}},
					}
			}
			// Simulate transient failure on next auto-sync: must NOT clobber cached 45% with a warning note.
			return &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "dev@example.test"},
				&agent.QuotaInfo{Note: "Quota request timed out"}
		},
		executeFn: func(ctx context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
			_ = sink.Started("turn-1")
			// Emit enough progress (plan completion + tools) to cross mid-run budget.
			_ = sink.Update(agent.Update{ID: "plan", Kind: "plan", Text: `{"steps":[{"step":"1","status":"completed"},{"step":"2","status":"completed"}]}`})
			_ = sink.Update(agent.Update{ID: "t1", Kind: "tool", Status: "completed", Text: "read"})
			_ = sink.Update(agent.Update{ID: "t2", Kind: "tool", Status: "completed", Text: "edit"})
			return agent.Result(domain.Completed, "done")
		},
	}

	a, err := New(ctx, dir, db, map[string]agent.Adapter{"agy": ad}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	stopApp1 := sync.OnceFunc(func() {
		cancel()
		a.Wait()
		_ = db.Close()
	})
	defer stopApp1()
	// Seed cache via cold start, then advance simulated clock past randomized intervals
	// so task progress immediately qualifies for randomized background sync.
	a.WarmProbes(ctx)
	fakeNow := time.Now().Add(5 * time.Minute)
	a.quotaSync.mu.Lock()
	a.quotaSync.now = func() time.Time { return fakeNow }
	a.quotaSync.randIntn = func(int) int { return 0 }
	a.quotaSync.mu.Unlock()

	// Trigger a real agent turn via store + scheduler so App.execute observes
	// plan/tool progress and schedules the randomized background quota sync.
	proj := domain.Project{
		ID:         "proj-quota-1",
		Name:       "test-proj",
		Path:       dir,
		Branch:     "main",
		BaseCommit: "HEAD",
	}
	if _, err := db.Command(ctx, "cmd-proj-1", "fp-p1", func(c *store.Command) (any, error) {
		return c.Import(proj, dir)
	}); err != nil {
		t.Fatal(err)
	}

	if _, err := db.Command(ctx, "cmd-thr-1", "fp-t1", func(c *store.Command) (any, error) {
		return c.CreateThread(domain.Thread{
			ID:        "thr-quota-1",
			ProjectID: proj.ID,
			Title:     "Quota sync run",
			Runtime:   "agy",
			Worktree:  dir,
		})
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Command(ctx, "cmd-run-1", "fp-r1", func(c *store.Command) (any, error) {
		return c.Enqueue("thr-quota-1", "do work", "agent", false)
	}); err != nil {
		t.Fatal(err)
	}

	// Wait for execute() -> task-progress randomized sync (jitter = 1s when randIntn returns 0).
	select {
	case <-syncedCh:
	case <-time.After(4 * time.Second):
		t.Fatal("timed out waiting for task-progress randomized quota sync during execute")
	}

	// Wait briefly for cache publish after ProbeQuota returns.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if c := a.cachedRuntimes(domain.DefaultRuntimeSettings(), "agy")["agy"]; c.Quota != nil && len(c.Quota.Buckets) == 1 && c.Quota.Buckets[0].UsedPercent == 45 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	cached := a.cachedRuntimes(domain.DefaultRuntimeSettings(), "agy")["agy"]
	if cached.Quota == nil || len(cached.Quota.Buckets) != 1 || cached.Quota.Buckets[0].UsedPercent != 45 || cached.Quota.Note != "" {
		t.Fatalf("expected live mid-run AGY quota updated to 45%% cleanly, got %+v", cached.Quota)
	}

	// Trigger a second background auto-sync that transiently fails: cached 45% must remain clean with no Note.
	a.runBackgroundQuotaSync(ctx, "agy")
	afterFail := a.cachedRuntimes(domain.DefaultRuntimeSettings(), "agy")["agy"]
	if afterFail.Quota == nil || len(afterFail.Quota.Buckets) != 1 || afterFail.Quota.Buckets[0].UsedPercent != 45 || afterFail.Quota.Note != "" {
		t.Fatalf("transient auto-sync failure must preserve cached quota cleanly without note, got %+v", afterFail.Quota)
	}
}

func TestExecuteAuthOrVerificationFailureSkipsPostRunQuotaSyncAndSetsBackoff(t *testing.T) {
	dir := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db.Close() }()

	ad := &quotaProberTestAdapter{
		fullFn: func(context.Context) agent.Info {
			return agent.Info{
				Name:      "AGY",
				Version:   "1.5.18",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google"},
				Models:    []domain.ModelInfo{{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true}},
			}
		},
		executeFn: func(_ context.Context, spec agent.Spec, sink agent.Sink) agent.Outcome {
			_ = sink.Bound("sess-verif", "gemini-4-neon")
			_ = sink.Started(spec.Run.ID)
			return agent.Result(domain.Failed, "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser.")
		},
	}

	a, err := New(ctx, dir, db, map[string]agent.Adapter{"agy": ad}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	a.WarmProbes(ctx)
	fakeNow := time.Now().Add(10 * time.Minute)
	a.quotaSync.mu.Lock()
	a.quotaSync.now = func() time.Time { return fakeNow }
	a.quotaSync.randIntn = func(int) int { return 0 }
	a.quotaSync.mu.Unlock()

	proj := domain.Project{ID: "proj-verif", Name: "verif-proj", Path: dir, Branch: "main", BaseCommit: "HEAD"}
	if _, err := db.Command(ctx, "cmd-proj-v", "fp-pv", func(c *store.Command) (any, error) {
		return c.Import(proj, dir)
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Command(ctx, "cmd-thr-v", "fp-tv", func(c *store.Command) (any, error) {
		return c.CreateThread(domain.Thread{ID: "thr-verif", ProjectID: proj.ID, Title: "Verif run", Runtime: "agy", Worktree: dir})
	}); err != nil {
		t.Fatal(err)
	}
	res, err := db.Command(ctx, "cmd-run-v", "fp-rv", func(c *store.Command) (any, error) {
		return c.Enqueue("thr-verif", "check", "agent", false)
	})
	if err != nil {
		t.Fatal(err)
	}
	var run domain.Run
	if err := json.Unmarshal(res, &run); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		got, gerr := db.Run(run.ID)
		if gerr == nil && got.State == domain.Failed {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	got, err := db.Run(run.ID)
	if err != nil || got.State != domain.Failed {
		t.Fatalf("expected failed run, got %+v err=%v", got, err)
	}

	// Verify failure backoff was set and no post-run quota sync was scheduled.
	a.quotaSync.mu.Lock()
	st := a.quotaSync.byRT["agy"]
	backoffSet := st != nil && st.backoffUntil.After(fakeNow)
	pending := st != nil && st.pending
	a.quotaSync.mu.Unlock()
	if !backoffSet {
		t.Fatalf("expected auth/verification failure to record quota backoff after %v, got %+v", fakeNow, st)
	}
	if pending || ad.quotaOnlyCalls.Load() != 0 {
		t.Fatalf("auth/verification failure must not schedule immediate post-run quota probe (pending=%v calls=%d)", pending, ad.quotaOnlyCalls.Load())
	}
}

func TestPeriodicQuotaPollingStateEvery3MinAndScope(t *testing.T) {
	now := time.Date(2026, 11, 30, 12, 0, 0, 0, time.UTC)
	qs := &quotaSyncState{
		now:      func() time.Time { return now },
		randIntn: func(int) int { return 0 }, // deterministic 3m00s periodic interval
		byRT:     make(map[string]*rtQuotaSync),
	}

	// Only AGY and Codex participate in periodic polling; Claude, Dim, and Pi never trigger.
	for _, excluded := range []string{"claude", "dim", "pi"} {
		if qs.onPeriodicTick(excluded) {
			t.Fatalf("did not expect periodic polling to trigger for %q", excluded)
		}
	}

	// Record initial cold-start sync at t=0 for both AGY and Codex.
	qs.recordSync("agy", now)
	qs.recordSync("codex", now)

	// Before 3 minutes, neither AGY nor Codex triggers.
	now = now.Add(2*time.Minute + 59*time.Second)
	if qs.onPeriodicTick("agy") || qs.onPeriodicTick("codex") {
		t.Fatal("periodic polling must not trigger before 3-minute interval")
	}

	// At t=3m, both AGY and Codex become due, and pending suppresses duplicate triggers.
	now = now.Add(1 * time.Second)
	if !qs.onPeriodicTick("agy") {
		t.Fatal("expected AGY periodic poll trigger at 3m")
	}
	if qs.onPeriodicTick("agy") {
		t.Fatal("must not double-trigger AGY while poll is pending")
	}
	if !qs.onPeriodicTick("codex") {
		t.Fatal("expected Codex periodic poll trigger at 3m")
	}
	qs.clearPending("agy")
	qs.recordSync("agy", now)
	qs.clearPending("codex")
	qs.recordSync("codex", now)

	// Failure backoff suppresses periodic retries until backoff expires.
	qs.recordFailure("agy", false, now)
	now = now.Add(89 * time.Second)
	if qs.onPeriodicTick("agy") {
		t.Fatal("must honor error backoff on AGY periodic polling")
	}
	now = now.Add(quotaPeriodicPollInterval)
	if !qs.onPeriodicTick("agy") {
		t.Fatal("expected AGY periodic poll retry once backoff and interval elapsed")
	}
	qs.clearPending("agy")

	// Auth-blocked / signed-out failure sets 10-minute backoff.
	qs.recordFailure("agy", true, now)
	now = now.Add(5 * time.Minute)
	if qs.onPeriodicTick("agy") {
		t.Fatal("must honor 10m auth-blocked backoff for AGY")
	}
	now = now.Add(5 * time.Minute)
	if !qs.onPeriodicTick("agy") {
		t.Fatal("expected AGY periodic poll retry after 10m backoff expired")
	}
}

func TestRunQuotaPollingPollsAGYAndCodexAndSkipsNonEligible(t *testing.T) {
	dir := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db.Close() }()

	future := time.Now().Add(4 * time.Hour).Unix()
	agyPolled := make(chan struct{}, 4)
	codexPolled := make(chan struct{}, 4)
	var agyStep atomic.Int32

	agyAd := &quotaProberTestAdapter{
		fullFn: func(context.Context) agent.Info {
			return agent.Info{
				Name:      "AGY",
				Version:   "1.5.20",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "pilot@example.test"},
				Models:    []domain.ModelInfo{{ID: "gemini-4-neon", IsDefault: true}},
				Quota: &agent.QuotaInfo{
					UpdatedAt: time.Now().Unix(),
					Buckets:   []agent.QuotaBucket{{ID: "gemini-5h", Group: "Gemini Models", Label: "5h", UsedPercent: 10, WindowMinutes: 300, ResetsAt: future}},
				},
			}
		},
		quotaFn: func(context.Context) (*agent.AccountInfo, *agent.QuotaInfo) {
			step := agyStep.Add(1)
			defer func() {
				select {
				case agyPolled <- struct{}{}:
				default:
				}
			}()
			if step == 1 {
				return &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "pilot@example.test"},
					&agent.QuotaInfo{
						UpdatedAt: time.Now().Unix(),
						Buckets:   []agent.QuotaBucket{{ID: "gemini-5h", Group: "Gemini Models", Label: "5h", UsedPercent: 28, WindowMinutes: 300, ResetsAt: future}},
					}
			}
			// Simulate HTTP 403 account verification required on second poll: must keep cached 28% clean and apply 10m backoff.
			return &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "pilot@example.test"},
				&agent.QuotaInfo{Note: "AGY requires account verification (HTTP 403). Run `agy` in a terminal to complete verification in your browser."}
		},
	}

	codexAd := &quotaProberTestAdapter{
		fullFn: func(context.Context) agent.Info {
			return agent.Info{
				Name:      "Codex",
				Version:   "0.171.0",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "codex@example.test", Plan: "Pro"},
				Models:    []domain.ModelInfo{{ID: "gpt-5.4", IsDefault: true}},
				Quota: &agent.QuotaInfo{
					UpdatedAt: time.Now().Unix(),
					Buckets:   []agent.QuotaBucket{{ID: "codex:primary", Group: "Codex", Label: "5h", UsedPercent: 15, WindowMinutes: 300, ResetsAt: future}},
				},
			}
		},
		quotaFn: func(context.Context) (*agent.AccountInfo, *agent.QuotaInfo) {
			defer func() {
				select {
				case codexPolled <- struct{}{}:
				default:
				}
			}()
			return &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "codex@example.test", Plan: "Pro"},
				&agent.QuotaInfo{
					UpdatedAt: time.Now().Unix(),
					Buckets:   []agent.QuotaBucket{{ID: "codex:primary", Group: "Codex", Label: "5h", UsedPercent: 33, WindowMinutes: 300, ResetsAt: future}},
				}
		},
	}

	claudeAd := &quotaProberTestAdapter{
		fullFn: func(context.Context) agent.Info {
			return agent.Info{
				Name:      "Claude Code",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth_token", Plan: "Max 5x"},
				Models:    []domain.ModelInfo{{ID: "claude-sonnet-4-6"}},
			}
		},
	}

	dimAd := &quotaProberTestAdapter{
		fullFn: func(context.Context) agent.Info {
			return agent.Info{
				Name:      "DimAgent",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Pro"},
				Models:    []domain.ModelInfo{{ID: "dim/auto"}},
			}
		},
	}

	a, err := New(ctx, dir, db, map[string]agent.Adapter{
		"agy":    agyAd,
		"codex":  codexAd,
		"claude": claudeAd,
		"dim":    dimAd,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	a.WarmProbes(ctx)
	if agyAd.quotaOnlyCalls.Load() != 0 || codexAd.quotaOnlyCalls.Load() != 0 {
		t.Fatalf("expected cold start to use full probe, got agy=%d codex=%d", agyAd.quotaOnlyCalls.Load(), codexAd.quotaOnlyCalls.Load())
	}

	// Advance clock by 3m+ and start periodic polling loop with a fast test tick.
	baseNow := time.Now().Add(quotaPeriodicPollInterval + quotaPeriodicPollJitterMax + time.Second)
	var curNowMu sync.Mutex
	curNow := baseNow
	a.quotaSync.mu.Lock()
	a.quotaSync.now = func() time.Time {
		curNowMu.Lock()
		defer curNowMu.Unlock()
		return curNow
	}
	a.quotaSync.randIntn = func(int) int { return 0 }
	a.quotaSync.mu.Unlock()

	pollCtx, cancelPoll := context.WithCancel(ctx)
	pollDone := make(chan struct{})
	go func() {
		defer close(pollDone)
		a.runQuotaPollingWithInterval(pollCtx, 15*time.Millisecond)
	}()

	select {
	case <-agyPolled:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for periodic AGY `/usage` poll")
	}
	select {
	case <-codexPolled:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for periodic Codex RPC poll")
	}
	cancelPoll()
	<-pollDone

	// Wait briefly for cache publish after ProbeQuota returns.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		c := a.cachedRuntimes(domain.DefaultRuntimeSettings(), "")
		if c["agy"].Quota != nil && len(c["agy"].Quota.Buckets) == 1 && c["agy"].Quota.Buckets[0].UsedPercent == 28 &&
			c["codex"].Quota != nil && len(c["codex"].Quota.Buckets) == 1 && c["codex"].Quota.Buckets[0].UsedPercent == 33 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	cached := a.cachedRuntimes(domain.DefaultRuntimeSettings(), "")
	if cached["agy"].Quota == nil || cached["agy"].Quota.Buckets[0].UsedPercent != 28 {
		t.Fatalf("expected AGY quota updated to 28%% by periodic poll, got %+v", cached["agy"].Quota)
	}
	if cached["codex"].Quota == nil || cached["codex"].Quota.Buckets[0].UsedPercent != 33 {
		t.Fatalf("expected Codex quota updated to 33%% by periodic poll, got %+v", cached["codex"].Quota)
	}
	if claudeAd.quotaOnlyCalls.Load() != 0 || dimAd.quotaOnlyCalls.Load() != 0 {
		t.Fatalf("periodic polling must NOT poll Claude or Dim, got claude=%d dim=%d", claudeAd.quotaOnlyCalls.Load(), dimAd.quotaOnlyCalls.Load())
	}

	// Second AGY poll returns HTTP 403 verification required -> cached 28% remains clean and 10m backoff is applied.
	curNowMu.Lock()
	curNow = curNow.Add(quotaPeriodicPollInterval + time.Second)
	checkAt := curNow
	curNowMu.Unlock()
	a.runBackgroundQuotaSync(ctx, "agy")
	after403 := a.cachedRuntimes(domain.DefaultRuntimeSettings(), "agy")["agy"]
	if after403.Quota == nil || len(after403.Quota.Buckets) != 1 || after403.Quota.Buckets[0].UsedPercent != 28 || after403.Quota.Note != "" {
		t.Fatalf("background 403 error must preserve cached AGY quota cleanly without warning note, got %+v", after403.Quota)
	}
	a.quotaSync.mu.Lock()
	backoff := a.quotaSync.byRT["agy"].backoffUntil
	a.quotaSync.mu.Unlock()
	if backoff.Sub(checkAt) < quotaSignedOutBackoff-time.Second {
		t.Fatalf("expected 403 verification error to trigger 10m backoff, got %v", backoff.Sub(checkAt))
	}

	// Signed-out AGY and API-key Codex must be skipped cleanly by periodic polling.
	a.probeMu.Lock()
	agyEntry := a.probeCache["agy"]
	agyEntry.info.Account = &agent.AccountInfo{LoggedIn: false, AuthMethod: "google"}
	a.probeCache["agy"] = agyEntry
	codexEntry := a.probeCache["codex"]
	codexEntry.info.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"}
	a.probeCache["codex"] = codexEntry
	a.probeMu.Unlock()

	if !a.shouldSkipPeriodicQuotaPoll("agy") {
		t.Fatal("expected signed-out AGY to be skipped by periodic quota polling")
	}
	if !a.shouldSkipPeriodicQuotaPoll("codex") {
		t.Fatal("expected non-ChatGPT (api_key) Codex to be skipped by periodic quota polling")
	}
}
