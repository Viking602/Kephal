package domain

import (
	"slices"
	"testing"
)

func TestRuntimeRegistryAndCompatibility(t *testing.T) {
	rts := RegisteredRuntimes()
	if len(rts) < 3 {
		t.Fatalf("expected at least 3 official runtimes, got %d", len(rts))
	}
	ids := RegisteredRuntimeIDs()
	if !slices.Equal(ids[:3], []string{"codex", "claude", "agy"}) {
		t.Fatalf("unexpected official order: %v", ids)
	}
	if !slices.Equal(KnownRuntimes, ids) {
		t.Fatalf("KnownRuntimes (%v) out of sync with registry (%v)", KnownRuntimes, ids)
	}
	if !RuntimeSupportsSpeed("codex") || RuntimeSupportsSpeed("claude") || RuntimeSupportsSpeed("agy") {
		t.Fatalf("unexpected speed tier capabilities")
	}
	if !RuntimeSupportsSteer("codex") || RuntimeSupportsSteer("claude") || !RuntimeSupportsSteer("agy") {
		t.Fatalf("unexpected mid-turn steer capabilities")
	}

	codex, ok := RuntimeByID("CODEX")
	if !ok || codex.Name != "Codex" || codex.LogoSlug != "openai" || codex.BrandHue == nil || *codex.BrandHue != 160 {
		t.Fatalf("unexpected codex descriptor: %+v ok=%v", codex, ok)
	}
	claude, ok := RuntimeByID("claude")
	if !ok || claude.Name != "Claude Code" || claude.BrandHue == nil || *claude.BrandHue != 18 {
		t.Fatalf("unexpected claude descriptor: %+v ok=%v", claude, ok)
	}
	agy, ok := RuntimeByID("agy")
	if !ok || agy.Name != "AGY" || agy.BrandHue == nil || *agy.BrandHue != 228 {
		t.Fatalf("unexpected agy descriptor: %+v ok=%v", agy, ok)
	}

	// Dynamic registration and unregistration keeps KnownRuntimes in sync.
	RegisterRuntime(RuntimeDescriptor{ID: "test-custom", Name: "Test Custom", Short: "TC"})
	defer UnregisterRuntime("test-custom")
	if !IsKnownRuntime("test-custom") || !slices.Contains(KnownRuntimes, "test-custom") {
		t.Fatalf("custom runtime was not registered into registry + KnownRuntimes")
	}
	if k := ModelEffortKey(" Codex ", " GPT-5.5-Codex "); k != "codex/gpt-5.5-codex" {
		t.Fatalf("unexpected ModelEffortKey: %q", k)
	}
	if k := ModelEffortKey("codex", " "); k != "" {
		t.Fatalf("expected empty key for blank model, got %q", k)
	}
}
