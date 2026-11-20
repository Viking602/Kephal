package app

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
	"akivli/internal/store"
)

type slowCountingProbeAdapter struct {
	delay  time.Duration
	calls  atomic.Int32
	models []domain.ModelInfo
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
	return agent.Info{
		Name:      "AGY",
		Available: true,
		Version:   "2.0.0",
		Models:    append([]domain.ModelInfo(nil), a.models...),
	}
}

func (a *slowCountingProbeAdapter) Execute(context.Context, agent.Spec, agent.Sink, <-chan agent.Control) agent.Outcome {
	return agent.Result(domain.Completed, "")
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
		models: []domain.ModelInfo{
			{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortHigh}},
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
		models: []domain.ModelInfo{
			{ID: "gemini-4-neon", Name: "Gemini 4 Neon v2", IsDefault: true},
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
