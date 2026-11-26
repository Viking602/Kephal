package app

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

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
			Models:    []domain.ModelInfo{{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortHigh}}},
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

func TestRetainAGYQuotaAndRetryIncomplete(t *testing.T) {
	now := time.Now().Truncate(time.Second)
	account := agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Plan: "Google AI Pro", Email: "agy@example.test"}
	quota := agent.QuotaInfo{
		UpdatedAt: now.Add(-probeFreshTTL - time.Second).Unix(),
		Buckets:   []agent.QuotaBucket{{ID: "gemini-5h", Group: "Gemini", Label: "5h", UsedPercent: 25, WindowMinutes: 300, ResetsAt: now.Add(2 * time.Hour).Unix()}},
	}
	previous := agent.Info{Available: true, Account: &account, Quota: &quota}
	failed := &agent.QuotaInfo{Note: "Quota request timed out"}
	info := agent.Info{Available: true, Account: &account, Quota: failed}

	retainRuntimeQuota("agy", &info, previous, now)
	if len(info.Quota.Buckets) != 1 || info.Quota.Note != failed.Note || info.Quota.UpdatedAt != quota.UpdatedAt {
		t.Fatalf("expected retained AGY quota with failure note, got %+v", info.Quota)
	}
	if !runtimeQuotaIncomplete("agy", info) {
		t.Fatal("retained AGY quota with failure note should trigger early refresh")
	}

	// Reject retention when signed out, different email, expired snapshot, or past reset time.
	signedOut := account
	signedOut.LoggedIn = false
	info.Account = &signedOut
	info.Quota = failed
	retainRuntimeQuota("agy", &info, previous, now)
	if info.Quota != failed {
		t.Fatal("retained AGY quota for signed-out account")
	}

	other := account
	other.Email = "other@example.test"
	info.Account = &other
	info.Quota = failed
	retainRuntimeQuota("agy", &info, previous, now)
	if info.Quota != failed {
		t.Fatal("retained AGY quota from different account")
	}

	other.Email = ""
	retainRuntimeQuota("agy", &info, previous, now)
	if info.Quota != failed {
		t.Fatal("retained AGY quota without a confirmed account")
	}
	info.Account = nil
	retainRuntimeQuota("agy", &info, previous, now)
	if info.Account != nil || info.Quota != failed {
		t.Fatal("reused cached AGY identity without a confirmed account")
	}

	info.Account = &account
	info.Quota = failed
	retainRuntimeQuota("agy", &info, previous, now.Add(codexQuotaStaleTTL))
	if info.Quota != failed {
		t.Fatal("retained expired AGY quota snapshot")
	}

	// Verify probeOne retries incomplete AGY quota instead of pinning it for probeFreshTTL,
	// and preserves the last valid AGY quota across a transient failure.
	a := &App{dataDir: t.TempDir()}
	settings := domain.DefaultRuntimeSettings()
	ad := &slowCountingProbeAdapter{info: agent.Info{
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "agy@example.test"},
		Models:    []domain.ModelInfo{{ID: "gemini-4-neon"}},
		Quota:     &agent.QuotaInfo{Note: "Quota request timed out"},
	}}
	probe := func(force bool) agent.Info {
		return a.probeOne(t.Context(), "agy", ad, settings.ConfigFor("agy"), force)
	}

	if got := probe(false); got.Quota == nil || got.Quota.Note != "Quota request timed out" {
		t.Fatalf("expected initial error note, got %+v", got.Quota)
	}
	ad.info.Quota = &agent.QuotaInfo{
		UpdatedAt: time.Now().Unix(),
		Buckets:   []agent.QuotaBucket{{ID: "gemini-5h", Group: "Gemini", Label: "5h", UsedPercent: 12, WindowMinutes: 300, ResetsAt: time.Now().Add(time.Hour).Unix()}},
	}
	if got := probe(false); ad.calls.Load() != 2 || !hasQuotaData(got.Quota) || got.Quota.Note != "" {
		t.Fatalf("expected immediate retry on incomplete AGY quota, calls=%d quota=%+v", ad.calls.Load(), got.Quota)
	}
	if got := probe(false); ad.calls.Load() != 2 || !hasQuotaData(got.Quota) {
		t.Fatalf("expected fresh cache hit once valid AGY quota is cached, calls=%d quota=%+v", ad.calls.Load(), got.Quota)
	}
	lastGood := ad.info.Quota
	ad.info.Quota = &agent.QuotaInfo{Note: "Quota request timed out"}
	if got := probe(true); ad.calls.Load() != 3 || !hasQuotaData(got.Quota) || got.Quota.Note != "Quota request timed out" || got.Quota.UpdatedAt != lastGood.UpdatedAt {
		t.Fatalf("expected failed force refresh to retain last valid AGY quota, calls=%d quota=%+v", ad.calls.Load(), got.Quota)
	}
	ad.info.Quota = lastGood
	if got := probe(false); ad.calls.Load() != 4 || !hasQuotaData(got.Quota) || got.Quota.Note != "" {
		t.Fatalf("expected next non-forced probe after retained stale AGY quota to retry live, calls=%d quota=%+v", ad.calls.Load(), got.Quota)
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
