package app

import (
	"context"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

type slowCountingProbeAdapter struct {
	delay time.Duration
	calls atomic.Int32
	info  agent.Info
}

func (a *slowCountingProbeAdapter) Probe(ctx context.Context) agent.Info {
	a.calls.Add(1)
	if a.delay > 0 {
		select {
		case <-time.After(a.delay):
		case <-ctx.Done():
			return agent.Info{}
		}
	}
	return a.info
}

func (a *slowCountingProbeAdapter) Execute(context.Context, agent.Spec, agent.Sink, <-chan agent.Control) agent.Outcome {
	return agent.Result(domain.Completed, "")
}

type blockedProbeAdapter struct {
	*slowCountingProbeAdapter
	started chan struct{}
	release chan struct{}
}

func (a blockedProbeAdapter) Probe(ctx context.Context) agent.Info {
	close(a.started)
	select {
	case <-a.release:
		return a.slowCountingProbeAdapter.Probe(ctx)
	case <-ctx.Done():
		return agent.Info{}
	}
}

func TestProbeCachePersistsAcrossColdStartsAndDeduplicatesSingleflight(t *testing.T) {
	dir := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	db1, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	ad1 := &slowCountingProbeAdapter{
		delay: 120 * time.Millisecond,
		info: agent.Info{
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "pilot@example.test"},
			Models:    []domain.ModelInfo{{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortHigh}}},
			Quota: &agent.QuotaInfo{
				UpdatedAt: time.Now().Unix(),
				Buckets: []agent.QuotaBucket{{
					ID: "gemini-5h", Group: "Gemini Models", Label: "5h",
					UsedPercent: 18, WindowMinutes: 300, ResetsAt: time.Now().Add(2 * time.Hour).Unix(),
				}},
			},
		},
	}
	app1, err := New(ctx, dir, db1, map[string]agent.Adapter{"agy": ad1}, cancel)
	if err != nil {
		t.Fatal(err)
	}

	// 1. Singleflight: 5 concurrent callers on a cold cache must invoke the CLI probe ONCE.
	var wg sync.WaitGroup
	results := make([]map[string]agent.Info, 5)
	for i := range 5 {
		idx := i
		wg.Go(func() {
			results[idx] = app1.probeRuntimes(ctx, ProbeParams{Runtime: "agy"})
		})
	}
	wg.Wait()
	if got := ad1.calls.Load(); got != 1 {
		t.Fatalf("expected singleflight to invoke CLI probe exactly once, got %d", got)
	}
	for i, res := range results {
		if len(res["agy"].Models) != 1 || res["agy"].Models[0].Name != "Gemini 4 Neon" {
			t.Fatalf("caller %d got unexpected probe result: %+v", i, res)
		}
	}
	_ = db1.Close()

	// 2. Cold restart in a fresh App instance: GUI preload + daemon probe return instantly from probe_cache.json.
	preloaded := LoadProbeCache(dir, domain.DefaultRuntimeSettings())
	if len(preloaded["agy"].Models) != 1 || preloaded["agy"].Models[0].Name != "Gemini 4 Neon" {
		t.Fatalf("expected GUI LoadProbeCache to hydrate models at 0ms, got %+v", preloaded)
	}

	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	db2, err := store.Open(ctx2, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db2.Close() }()
	ad2 := &slowCountingProbeAdapter{
		delay: 120 * time.Millisecond,
		info: agent.Info{
			Available: true,
			Models:    []domain.ModelInfo{{ID: "gemini-4-neon", Name: "Gemini 4 Neon v2", IsDefault: true}},
		},
	}
	app2, err := New(ctx2, dir, db2, map[string]agent.Adapter{"agy": ad2}, cancel2)
	if err != nil {
		t.Fatal(err)
	}

	cachedOnly := app2.probeRuntimes(ctx2, ProbeParams{CachedOnly: true})
	if len(cachedOnly["agy"].Models) != 1 || cachedOnly["agy"].Models[0].Name != "Gemini 4 Neon" {
		t.Fatalf("expected CachedOnly RPC to return persisted models immediately, got %+v", cachedOnly)
	}
	t0 := time.Now()
	warm := app2.probeRuntimes(ctx2, ProbeParams{Runtime: "agy"})
	if elapsed := time.Since(t0); elapsed > 50*time.Millisecond {
		t.Fatalf("expected fresh disk cache hit to return immediately, took %v", elapsed)
	}
	if ad2.calls.Load() != 0 || len(warm["agy"].Models) != 1 {
		t.Fatalf("expected 0 live probe calls on fresh disk cache, got calls=%d res=%+v", ad2.calls.Load(), warm)
	}

	// 3. Changing executable path invalidates the cached configHash.
	changedSettings := domain.DefaultRuntimeSettings()
	changedSettings.Runtimes["agy"] = domain.RuntimeConfig{Executable: "/custom/bin/agy"}
	if stale := LoadProbeCache(dir, changedSettings); len(stale) != 0 {
		t.Fatalf("expected changed Executable to invalidate disk probe cache, got %+v", stale)
	}

	// 4. Force: true bypasses fresh cache and refreshes both memory & disk.
	forced := app2.probeRuntimes(ctx2, ProbeParams{Runtime: "agy", Force: true})
	if ad2.calls.Load() != 1 || len(forced["agy"].Models) != 1 || forced["agy"].Models[0].Name != "Gemini 4 Neon v2" {
		t.Fatalf("expected Force probe to refresh models, got calls=%d res=%+v", ad2.calls.Load(), forced)
	}
	reloaded := LoadProbeCache(dir, domain.DefaultRuntimeSettings())
	if len(reloaded["agy"].Models) != 1 || reloaded["agy"].Models[0].Name != "Gemini 4 Neon v2" {
		t.Fatalf("expected Force probe to persist refreshed catalog to disk, got %+v", reloaded)
	}
}

func TestRetainCodexQuotaAfterFailedRefresh(t *testing.T) {
	now := time.Now().Truncate(time.Second)
	account := agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro", Email: "account@example.test"}
	quota := agent.QuotaInfo{
		UpdatedAt: now.Add(-probeFreshTTL - time.Second).Unix(),
		Buckets:   []agent.QuotaBucket{{WindowMinutes: 10080, ResetsAt: now.Add(time.Hour).Unix()}},
	}
	previous := agent.Info{Available: true, Account: &account, Quota: &quota}
	failed := &agent.QuotaInfo{Note: "Quota request timed out"}
	info := agent.Info{Available: true, Account: &account, Quota: failed}

	retainCodexQuota(&info, previous, now)
	if len(info.Quota.Buckets) != 1 || info.Quota.Note != failed.Note || info.Quota.UpdatedAt != quota.UpdatedAt || quota.Note != "" {
		t.Fatalf("expected last-known quota with the refresh failure and original timestamp, got %+v", info.Quota)
	}
	if !codexQuotaIncomplete(info) {
		t.Fatal("retained quota should still be eligible for an early refresh")
	}

	info.Quota = &agent.QuotaInfo{Credits: "0", UpdatedAt: now.Unix()}
	retainCodexQuota(&info, previous, now)
	if len(info.Quota.Buckets) != 1 || info.Quota.Credits != "0" || info.Quota.Note == "" ||
		info.Quota.UpdatedAt != quota.UpdatedAt {
		t.Fatalf("expected current credits alongside the previous window, got %+v", info.Quota)
	}

	info.Quota = failed
	retainCodexQuota(&info, previous, now.Add(codexQuotaStaleTTL))
	if info.Quota != failed {
		t.Fatal("retained an expired snapshot")
	}

	quota.Buckets[0].ResetsAt = now.Unix()
	retainCodexQuota(&info, previous, now)
	if info.Quota != failed {
		t.Fatal("retained a quota window that had already reset")
	}
	quota.Buckets[0].ResetsAt = now.Add(time.Hour).Unix()

	otherAccount := account
	otherAccount.Email = "other@example.test"
	info.Account = &otherAccount
	retainCodexQuota(&info, previous, now)
	if info.Quota != failed {
		t.Fatal("retained quota from a different account")
	}

	// If account/read timed out (Account == nil) while previous probe knew the logged-in account,
	// retain both the account identity and the last-known quota, and keep it eligible for refresh.
	noAcc := agent.Info{Available: true, Quota: &agent.QuotaInfo{
		UpdatedAt: now.Unix(),
		Buckets:   []agent.QuotaBucket{{WindowMinutes: 10080, UsedPercent: 6, ResetsAt: now.Add(time.Hour).Unix()}},
	}}
	if !codexQuotaIncomplete(noAcc) {
		t.Fatal("codex probe with nil Account must be considered incomplete so it does not cache missing account info")
	}
	retainCodexQuota(&noAcc, previous, now)
	if noAcc.Account == nil || noAcc.Account.Email != account.Email || noAcc.Account.Plan != account.Plan {
		t.Fatalf("expected retainCodexQuota to preserve last-known logged-in account when live Account is nil, got %+v", noAcc.Account)
	}
}

func TestCodexQuotaCacheRetriesEmptyResults(t *testing.T) {
	a := &App{dataDir: t.TempDir()}
	settings := domain.DefaultRuntimeSettings()
	const handshake = "The app-server handshake passed."
	const timeout = "Quota request timed out"
	ad := &slowCountingProbeAdapter{info: agent.Info{
		Available:  true,
		Diagnostic: handshake,
		Account:    &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "account@example.test"},
		Models:     []domain.ModelInfo{{ID: "test-model"}},
	}}
	probe := func(force bool) agent.Info {
		return a.probeOne(t.Context(), "codex", ad, settings.ConfigFor("codex"), force)
	}

	if got := probe(false); got.Quota != nil {
		t.Fatalf("expected an empty first response, got %+v", got.Quota)
	}
	ad.info.Quota = &agent.QuotaInfo{Note: timeout}
	ad.info.Diagnostic = handshake + " " + timeout + "."
	if got := probe(false); ad.calls.Load() != 2 || got.Quota == nil || got.Quota.Note != timeout {
		t.Fatalf("expected an immediate retry with the live error, got %+v", got)
	}

	cacheBytes, err := os.ReadFile(filepath.Join(a.dataDir, probeCacheFileName))
	if err != nil {
		t.Fatal(err)
	}
	var disk persistedProbeCache
	if err := json.Unmarshal(cacheBytes, &disk); err != nil {
		t.Fatal(err)
	}
	for name, cached := range map[string]agent.Info{
		"memory": a.cachedRuntimes(settings, "codex")["codex"],
		"disk":   disk.Entries["codex"].Info,
	} {
		if cached.Quota != nil || cached.Diagnostic != handshake || len(cached.Models) != 1 {
			t.Fatalf("%s cache should keep models without the empty quota response, got %+v", name, cached)
		}
	}

	ad.info.Diagnostic = handshake
	ad.info.Quota = &agent.QuotaInfo{
		UpdatedAt: time.Now().Unix(),
		Buckets:   []agent.QuotaBucket{{WindowMinutes: 10080}},
	}
	if got := probe(false); ad.calls.Load() != 3 || !hasQuotaData(got.Quota) {
		t.Fatalf("expected the next query to fetch a valid quota, got %+v", got.Quota)
	}
	if got := probe(false); ad.calls.Load() != 3 || !hasQuotaData(got.Quota) {
		t.Fatalf("expected a cache hit for the valid quota, got %+v", got.Quota)
	}

	lastGoodQuota := ad.info.Quota
	ad.info.Quota = nil
	if got := probe(true); ad.calls.Load() != 4 || !hasQuotaData(got.Quota) || got.Quota.Note == "" ||
		got.Quota.UpdatedAt != lastGoodQuota.UpdatedAt {
		t.Fatalf("expected an empty refresh to keep the last successful quota marked stale, got %+v", got.Quota)
	}
	ad.info.Quota = lastGoodQuota
	if got := probe(false); ad.calls.Load() != 5 || !hasQuotaData(got.Quota) || got.Quota.Note != "" {
		t.Fatalf("expected a live query after showing the last successful quota, got %+v", got.Quota)
	}
}

func TestSupersededProbeKeepsNewerCodexQuota(t *testing.T) {
	a := &App{dataDir: t.TempDir()}
	settings := domain.DefaultRuntimeSettings()
	cfg := settings.ConfigFor("codex")
	probeResult := func(email string, used float64) *slowCountingProbeAdapter {
		return &slowCountingProbeAdapter{info: agent.Info{
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: email},
			Models:    []domain.ModelInfo{{ID: "test-model"}},
			Quota: &agent.QuotaInfo{
				UpdatedAt: time.Now().Unix(),
				Buckets:   []agent.QuotaBucket{{WindowMinutes: 10080, UsedPercent: used}},
			},
		}}
	}
	older := blockedProbeAdapter{
		slowCountingProbeAdapter: probeResult("old@example.test", 72),
		started:                  make(chan struct{}),
		release:                  make(chan struct{}),
	}
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		a.probeOne(t.Context(), "codex", older, cfg, false)
	}()
	<-older.started
	newer := probeResult("new@example.test", 8)
	a.probeOne(t.Context(), "codex", newer, cfg, true)
	close(older.release)
	<-finished

	for name, info := range map[string]agent.Info{
		"memory": a.cachedRuntimes(settings, "codex")["codex"],
		"disk":   LoadProbeCache(a.dataDir, settings)["codex"],
	} {
		if info.Account == nil || info.Account.Email != newer.info.Account.Email ||
			info.Quota == nil || len(info.Quota.Buckets) != 1 || info.Quota.Buckets[0].UsedPercent != 8 {
			t.Fatalf("%s cache lost the newer account and quota: %+v", name, info)
		}
	}
}

type contextRecordingProbeAdapter struct {
	calls       atomic.Int32
	manualCalls atomic.Int32
	mu          sync.Mutex
	fn          func(ctx context.Context) agent.Info
}

func (a *contextRecordingProbeAdapter) Probe(ctx context.Context) agent.Info {
	a.calls.Add(1)
	if agent.AllowManualQuota(ctx) {
		a.manualCalls.Add(1)
	}
	a.mu.Lock()
	fn := a.fn
	a.mu.Unlock()
	if fn != nil {
		return fn(ctx)
	}
	return agent.Info{}
}

func (a *contextRecordingProbeAdapter) Execute(context.Context, agent.Spec, agent.Sink, <-chan agent.Control) agent.Outcome {
	return agent.Result(domain.Completed, "")
}

func TestAGYQuotaPollingRetentionAndIncompleteRetry(t *testing.T) {
	now := time.Now().Truncate(time.Second)
	account := agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Plan: "Google AI Pro", Email: "agy@example.test"}
	future5h := now.Add(2 * time.Hour).Unix()
	expired5h := now.Add(-time.Minute).Unix()
	quota := agent.QuotaInfo{
		UpdatedAt: now.Add(-time.Hour).Unix(),
		Buckets: []agent.QuotaBucket{
			{ID: "gemini-5h", Group: "Gemini", Label: "5h", UsedPercent: 25, WindowMinutes: 300, ResetsAt: future5h},
			{ID: "expired-5h", Group: "Gemini", Label: "5h", UsedPercent: 90, WindowMinutes: 300, ResetsAt: expired5h},
		},
	}
	previous := agent.Info{Available: true, Account: &account, Quota: &quota}

	// 1. Background/non-manual retention keeps logged-in account and unexpired buckets cleanly with no error note.
	normal := agent.Info{Available: true}
	retainManualAGYQuota(&normal, previous, now, false)
	if normal.Account == nil || !normal.Account.LoggedIn || normal.Account.Email != account.Email {
		t.Fatalf("expected non-manual probe to retain logged-in AGY account, got %+v", normal.Account)
	}
	if normal.Quota == nil || len(normal.Quota.Buckets) != 1 || normal.Quota.Buckets[0].ID != "gemini-5h" || normal.Quota.Note != "" {
		t.Fatalf("expected non-manual probe to retain only unexpired AGY bucket cleanly, got %+v", normal.Quota)
	}
	if !runtimeQuotaIncomplete("agy", agent.Info{Available: true, Account: &account}) {
		t.Fatal("signed-in AGY without quota must be marked incomplete so probes retry `/usage`")
	}
	if runtimeQuotaIncomplete("agy", agent.Info{Available: true, Account: &agent.AccountInfo{LoggedIn: false, AuthMethod: "google"}, Quota: &agent.QuotaInfo{Note: "AGY is not signed in"}}) {
		t.Fatal("signed-out AGY must not be marked incomplete for automated retries")
	}

	// 2. Transient foreground failure preserves unexpired buckets alongside the error note and stays eligible for retry.
	failed := &agent.QuotaInfo{Note: "Quota request timed out"}
	manualFail := agent.Info{Available: true, Account: &account, Quota: failed}
	retainManualAGYQuota(&manualFail, previous, now, true)
	if manualFail.Quota == nil || len(manualFail.Quota.Buckets) != 1 || manualFail.Quota.Note != failed.Note {
		t.Fatalf("expected failed foreground refresh to retain unexpired bucket with note, got %+v", manualFail.Quota)
	}
	if !runtimeQuotaIncomplete("agy", manualFail) {
		t.Fatal("AGY quota with transient error note must remain eligible for retry")
	}

	// 3. Explicit sign-out or different account clears cached AGY quota.
	signedOut := account
	signedOut.LoggedIn = false
	outInfo := agent.Info{Available: true, Account: &signedOut, Quota: failed}
	retainManualAGYQuota(&outInfo, previous, now, true)
	if outInfo.Quota != failed {
		t.Fatalf("expected signed-out AGY probe to drop cached quota, got %+v", outInfo.Quota)
	}

	other := account
	other.Email = "other@example.test"
	otherInfo := agent.Info{Available: true, Account: &other, Quota: failed}
	retainManualAGYQuota(&otherInfo, previous, now, true)
	if otherInfo.Quota != failed {
		t.Fatalf("expected different AGY email to drop cached quota, got %+v", otherInfo.Quota)
	}

	// 4. End-to-end App probe flow: normal AGY probes retry empty/error quota, cache valid quota,
	// retain unexpired quota on transient failures, and persist cleanly to disk.
	a := &App{dataDir: t.TempDir()}
	settings := domain.DefaultRuntimeSettings()
	var step atomic.Int32
	ad := &contextRecordingProbeAdapter{
		fn: func(ctx context.Context) agent.Info {
			switch step.Add(1) {
			case 1:
				// Transient error on initial probe: caller receives note, cache keeps models cleanly and retries.
				return agent.Info{
					Available: true,
					Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "agy@example.test"},
					Models:    []domain.ModelInfo{{ID: "gemini-4-neon"}},
					Quota:     &agent.QuotaInfo{Note: "Quota request timed out"},
				}
			case 2:
				// Follow-up normal probe succeeds without requiring ManualQuota.
				return agent.Info{
					Available: true,
					Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "agy@example.test"},
					Models:    []domain.ModelInfo{{ID: "gemini-4-neon"}},
					Quota: &agent.QuotaInfo{
						UpdatedAt: time.Now().Unix(),
						Buckets: []agent.QuotaBucket{{
							ID: "gemini-5h", Group: "Gemini Models", Label: "5h",
							UsedPercent: 12, WindowMinutes: 300, ResetsAt: time.Now().Add(2 * time.Hour).Unix(),
						}},
					},
				}
			default:
				// Transient failure on a later forced probe retains unexpired cached buckets alongside the error note.
				return agent.Info{
					Available: true,
					Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "agy@example.test"},
					Models:    []domain.ModelInfo{{ID: "gemini-4-neon"}},
					Quota:     &agent.QuotaInfo{Note: "Quota request timed out"},
				}
			}
		},
	}
	a.adapters = map[string]agent.Adapter{"agy": ad}

	first := a.probeRuntimes(t.Context(), ProbeParams{Runtime: "agy"})["agy"]
	if first.Quota == nil || first.Quota.Note != "Quota request timed out" {
		t.Fatalf("expected initial transient error note, got %+v", first.Quota)
	}
	if cachedErr := a.cachedRuntimes(settings, "agy")["agy"]; cachedErr.Quota != nil {
		t.Fatalf("error-only AGY quota must not be persisted into cache, got %+v", cachedErr.Quota)
	}

	// Because initial AGY quota was incomplete, the next normal probe retries immediately without ManualQuota.
	got := a.probeRuntimes(t.Context(), ProbeParams{Runtime: "agy"})["agy"]
	if ad.calls.Load() != 2 || got.Quota == nil || len(got.Quota.Buckets) != 1 || got.Quota.Buckets[0].UsedPercent != 12 {
		t.Fatalf("normal AGY probe should retry incomplete quota and fetch live buckets, calls=%d quota=%+v", ad.calls.Load(), got.Quota)
	}
	// Cache hit: repeated normal probe within probeFreshTTL must reuse valid AGY quota.
	cachedHit := a.probeRuntimes(t.Context(), ProbeParams{Runtime: "agy"})["agy"]
	if ad.calls.Load() != 2 || cachedHit.Quota == nil || len(cachedHit.Quota.Buckets) != 1 {
		t.Fatalf("expected cache hit for complete AGY quota within TTL, calls=%d quota=%+v", ad.calls.Load(), cachedHit.Quota)
	}
	// Disk reload preserves unexpired AGY quota cleanly without error notes.
	disk := LoadProbeCache(a.dataDir, settings)["agy"]
	if disk.Quota == nil || len(disk.Quota.Buckets) != 1 || disk.Quota.Buckets[0].UsedPercent != 12 || disk.Quota.Note != "" {
		t.Fatalf("expected persisted AGY quota on disk, got %+v", disk.Quota)
	}
	// Forced probe that transiently fails keeps unexpired AGY buckets with the error note.
	retained := a.probeRuntimes(t.Context(), ProbeParams{Runtime: "agy", Force: true})["agy"]
	if ad.calls.Load() != 3 || retained.Quota == nil || len(retained.Quota.Buckets) != 1 || retained.Quota.Note != "Quota request timed out" {
		t.Fatalf("failed Force probe must retain unexpired AGY quota alongside note, calls=%d quota=%+v", ad.calls.Load(), retained.Quota)
	}
}

func TestClaudeLiveQuotaMergeRetainAcrossProbesAndDisk(t *testing.T) {
	a := &App{dataDir: t.TempDir()}
	settings := domain.DefaultRuntimeSettings()
	cfg := settings.ConfigFor("claude")
	ad := &slowCountingProbeAdapter{info: agent.Info{
		Name:      "claude",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth_token", Email: "claude@example.test", Plan: "Max 5x"},
		Models:    []domain.ModelInfo{{ID: "claude-sonnet-4-6"}},
		Quota:     nil, // ProbeStatus no longer calls private OAuth usage API directly.
	}}

	// 1. Initial probe succeeds with account & models, no quota yet.
	got := a.probeOne(t.Context(), "claude", ad, cfg, false)
	if got.Quota != nil {
		t.Fatalf("expected nil initial Claude quota before any stream event, got %+v", got.Quota)
	}

	// 2. Official stream-json rate_limit_event updates arrive during turns (7d then 5h).
	future5h := time.Now().Add(4 * time.Hour).Unix()
	future7d := time.Now().Add(5 * 24 * time.Hour).Unix()
	a.recordLiveQuota("claude", agent.QuotaInfo{
		Buckets: []agent.QuotaBucket{{ID: "seven_day", Group: "Claude", Label: "7d", UsedPercent: 18, WindowMinutes: 10080, ResetsAt: future7d}},
	})
	a.recordLiveQuota("claude", agent.QuotaInfo{
		Buckets: []agent.QuotaBucket{{ID: "five_hour", Group: "Claude", Label: "5h", UsedPercent: 31, WindowMinutes: 300, ResetsAt: future5h}},
	})

	cached := a.cachedRuntimes(settings, "claude")["claude"]
	if cached.Quota == nil || len(cached.Quota.Buckets) != 2 {
		t.Fatalf("expected 2 merged Claude buckets in memory cache, got %+v", cached.Quota)
	}
	if cached.Quota.Buckets[0].ID != "five_hour" || cached.Quota.Buckets[1].ID != "seven_day" {
		t.Fatalf("expected 5h sorted ahead of 7d, got %+v", cached.Quota.Buckets)
	}

	// 3. Reloading probe_cache.json from disk preserves both live-captured buckets.
	disk := LoadProbeCache(a.dataDir, settings)["claude"]
	if disk.Quota == nil || len(disk.Quota.Buckets) != 2 || disk.Quota.Buckets[0].UsedPercent != 31 {
		t.Fatalf("expected persisted Claude live quota on disk, got %+v", disk.Quota)
	}

	// 4. Subsequent forced probe (returning Quota: nil) preserves live-captured buckets with no error note.
	refreshed := a.probeOne(t.Context(), "claude", ad, cfg, true)
	if refreshed.Quota == nil || len(refreshed.Quota.Buckets) != 2 || refreshed.Quota.Note != "" {
		t.Fatalf("expected forced Claude probe to retain active live quota cleanly, got %+v", refreshed.Quota)
	}

	// 5. Signing out clears old account's cached quota.
	ad.info.Account = &agent.AccountInfo{LoggedIn: false}
	loggedOut := a.probeOne(t.Context(), "claude", ad, cfg, true)
	if loggedOut.Quota != nil {
		t.Fatalf("expected signed-out Claude probe to drop cached quota, got %+v", loggedOut.Quota)
	}
}

func TestDimQuotaRetentionAndSignOutClear(t *testing.T) {
	if !runtimeSupportsActiveQuotaSync("dim") {
		t.Fatal("expected dim to support active quota sync via capability registry")
	}
	a := &App{dataDir: t.TempDir()}
	settings := domain.DefaultRuntimeSettings()
	future5h := time.Now().Add(3 * time.Hour).Unix()
	var signedIn bool = true
	ad := &contextRecordingProbeAdapter{
		fn: func(ctx context.Context) agent.Info {
			if !signedIn {
				return agent.Info{
					Name:      "DimAgent",
					Available: true,
					Account:   &agent.AccountInfo{LoggedIn: false},
				}
			}
			info := agent.Info{
				Name:      "DimAgent",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Email: "dim@example.test"},
				Models:    []domain.ModelInfo{{ID: "dim/auto"}},
			}
			if agent.AllowManualQuota(ctx) || agent.AllowQuotaProbe(ctx) {
				info.Account.Plan = "Pro"
				info.Quota = &agent.QuotaInfo{
					UpdatedAt: time.Now().Unix(),
					Buckets: []agent.QuotaBucket{{
						ID: "dim:window:5h", Group: "Dim Cloud", Label: "5h",
						UsedPercent: 15, WindowMinutes: 300, ResetsAt: future5h,
					}},
				}
			}
			return info
		},
	}
	a.adapters = map[string]agent.Adapter{"dim": ad}

	// 1. Manual quota probe fetches Pro plan and 5h bucket.
	got := a.probeRuntimes(t.Context(), ProbeParams{Runtime: "dim", Force: true, ManualQuota: true})["dim"]
	if got.Account == nil || got.Account.Plan != "Pro" || got.Quota == nil || len(got.Quota.Buckets) != 1 {
		t.Fatalf("expected manual Dim probe to fetch Pro + 1 bucket, got acc=%+v quota=%+v", got.Account, got.Quota)
	}

	// 2. Subsequent Force-only (non-quota) probe preserves Plan="Pro" and unexpired bucket cleanly.
	retained := a.probeRuntimes(t.Context(), ProbeParams{Runtime: "dim", Force: true})["dim"]
	if retained.Account == nil || retained.Account.Plan != "Pro" || retained.Quota == nil || len(retained.Quota.Buckets) != 1 {
		t.Fatalf("expected non-quota Dim probe to retain Pro + unexpired bucket, got acc=%+v quota=%+v", retained.Account, retained.Quota)
	}
	disk := LoadProbeCache(a.dataDir, settings)["dim"]
	if disk.Quota == nil || len(disk.Quota.Buckets) != 1 || disk.Account == nil || disk.Account.Plan != "Pro" {
		t.Fatalf("expected persisted Dim quota + Pro plan on disk, got acc=%+v quota=%+v", disk.Account, disk.Quota)
	}

	// 3. Explicit sign-out clears cached Dim quota cleanly.
	signedIn = false
	loggedOut := a.probeRuntimes(t.Context(), ProbeParams{Runtime: "dim", Force: true})["dim"]
	if loggedOut.Account == nil || loggedOut.Account.LoggedIn || loggedOut.Quota != nil {
		t.Fatalf("expected signed-out Dim probe to clear cached quota, got acc=%+v quota=%+v", loggedOut.Account, loggedOut.Quota)
	}
}
