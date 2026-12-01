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
	if len(ids) < 5 || !slices.Equal(ids[:5], []string{"codex", "claude", "agy", "pi", "dim"}) {
		t.Fatalf("unexpected official order: %v", ids)
	}
	if !slices.Equal(KnownRuntimes, ids) {
		t.Fatalf("KnownRuntimes (%v) out of sync with registry (%v)", KnownRuntimes, ids)
	}
	if !RuntimeSupportsSpeed("codex") || RuntimeSupportsSpeed("claude") || RuntimeSupportsSpeed("agy") || !RuntimeSupportsSpeed("pi") || !RuntimeSupportsSpeed("dim") {
		t.Fatalf("unexpected speed tier capabilities")
	}
	if !RuntimeSupportsSteer("codex") || RuntimeSupportsSteer("claude") || !RuntimeSupportsSteer("agy") || !RuntimeSupportsSteer("pi") || !RuntimeSupportsSteer("dim") {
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
	piDesc, ok := RuntimeByID("PI")
	if !ok || piDesc.Name != "Pi" || piDesc.LogoSlug != "pi" || piDesc.BrandHue == nil || *piDesc.BrandHue != 288 {
		t.Fatalf("unexpected pi descriptor: %+v ok=%v", piDesc, ok)
	}
	dimDesc, ok := RuntimeByID("DIM")
	if !ok || dimDesc.Name != "DimAgent" || dimDesc.Short != "Dim" || dimDesc.LogoSlug != "dim" || dimDesc.BrandHue == nil || *dimDesc.BrandHue != 138 {
		t.Fatalf("unexpected dim descriptor: %+v ok=%v", dimDesc, ok)
	}

	// Dynamic registration and unregistration keeps KnownRuntimes and CustomProviderRuntimes in sync.
	RegisterRuntime(RuntimeDescriptor{
		ID:    "test-custom",
		Name:  "Test Custom",
		Short: "TC",
		Capabilities: RuntimeCapabilities{
			CustomProviders: &CustomProviderCapability{
				SupportedAPIs: []ProviderAPI{ProviderAPIAnthropic, ProviderAPIOpenAICompletions},
				ConfigMode:    ProviderConfigEnvOverride,
			},
		},
	})
	defer UnregisterRuntime("test-custom")
	if !IsKnownRuntime("test-custom") || !slices.Contains(KnownRuntimes, "test-custom") {
		t.Fatalf("custom runtime was not registered into registry + KnownRuntimes")
	}
	if !IsCustomProviderEligibleRuntime("test-custom") || !slices.Contains(CustomProviderRuntimeIDs(), "test-custom") {
		t.Fatalf("custom runtime with CustomProviders should appear dynamically in CustomProviderRuntimeIDs: %v", CustomProviderRuntimeIDs())
	}
	if !ProviderAPISupportsRuntime(ProviderAPIAnthropic, "test-custom") {
		t.Fatalf("expected dynamically registered runtime to support anthropic-messages")
	}
	if !slices.Contains(NormalizeCustomProviderAgents(ProviderAPIAnthropic, nil), "test-custom") {
		t.Fatalf("expected NormalizeCustomProviderAgents fallback to include dynamically registered runtime")
	}

	// Verify built-in custom provider capabilities across official runtimes.
	for _, rt := range []string{"codex", "claude", "pi", "dim"} {
		if !IsCustomProviderEligibleRuntime(rt) {
			t.Fatalf("expected %q to support custom providers", rt)
		}
	}
	if IsCustomProviderEligibleRuntime("agy") {
		t.Fatalf("expected agy to remain ineligible for custom providers")
	}
	if !RuntimeNeedsProviderBridge("codex", ProviderAPIOpenAICompletions) || RuntimeNeedsProviderBridge("codex", ProviderAPIOpenAIResponses) || RuntimeNeedsProviderBridge("codex", ProviderAPIMagpie) {
		t.Fatalf("unexpected codex bridge capabilities")
	}
	if RuntimeProviderConfigMode("dim") != ProviderConfigRPCSession || RuntimeProviderConfigMode("claude") != ProviderConfigEnvOverride {
		t.Fatalf("unexpected provider config modes: dim=%q claude=%q", RuntimeProviderConfigMode("dim"), RuntimeProviderConfigMode("claude"))
	}

	// Verify SubscriptionQuota capabilities across built-in runtimes and dynamically registered runtimes.
	for _, rt := range []string{"codex", "claude", "agy", "dim"} {
		if !RuntimeSupportsSubscriptionQuota(rt) {
			t.Fatalf("expected %q to support subscription/quota", rt)
		}
	}
	if RuntimeSupportsSubscriptionQuota("pi") || RuntimeSupportsActiveQuotaSync("pi") || RuntimeSupportsPeriodicQuotaPoll("pi") || RuntimeSupportsManualQuotaRefresh("pi") {
		t.Fatalf("expected pi to declare NO subscription/quota support")
	}
	for _, rt := range []string{"codex", "agy", "dim"} {
		if !RuntimeSupportsActiveQuotaSync(rt) {
			t.Fatalf("expected %q to support active quota sync", rt)
		}
	}
	for _, rt := range []string{"codex", "agy"} {
		if !RuntimeSupportsPeriodicQuotaPoll(rt) {
			t.Fatalf("expected %q to support periodic quota polling", rt)
		}
	}
	for _, rt := range []string{"claude", "dim", "pi"} {
		if RuntimeSupportsPeriodicQuotaPoll(rt) {
			t.Fatalf("did not expect %q to support periodic quota polling", rt)
		}
	}
	if RuntimeSupportsActiveQuotaSync("claude") {
		t.Fatalf("expected claude to use passive (non-active) quota sync")
	}
	if !RuntimeSupportsManualQuotaRefresh("dim") {
		t.Fatalf("expected dim to support manual quota refresh")
	}
	if RuntimeSupportsManualQuotaRefresh("codex") || RuntimeSupportsManualQuotaRefresh("agy") || RuntimeSupportsManualQuotaRefresh("claude") {
		t.Fatalf("did not expect manual-only quota refresh for codex/agy/claude")
	}
	claudeSubCap, ok := RuntimeSubscriptionQuotaCap("claude")
	if !ok || claudeSubCap.SyncMode != QuotaSyncPassive || !claudeSubCap.RequirePlanMeta {
		t.Fatalf("unexpected claude SubscriptionQuota capability: %+v ok=%v", claudeSubCap, ok)
	}

	RegisterRuntime(RuntimeDescriptor{
		ID:    "test-sub",
		Name:  "Test Sub",
		Short: "TS",
		Capabilities: RuntimeCapabilities{
			SubscriptionQuota: &SubscriptionQuotaCapability{
				SyncMode:      QuotaSyncActive,
				ManualRefresh: true,
			},
		},
	})
	defer UnregisterRuntime("test-sub")
	if !RuntimeSupportsSubscriptionQuota("test-sub") || !RuntimeSupportsActiveQuotaSync("test-sub") || !RuntimeSupportsManualQuotaRefresh("test-sub") {
		t.Fatalf("expected dynamically registered test-sub to expose SubscriptionQuota capabilities")
	}
	if k := ModelEffortKey(" Codex ", " GPT-5.5-Codex "); k != "codex/gpt-5.5-codex" {
		t.Fatalf("unexpected ModelEffortKey: %q", k)
	}
	if k := ModelEffortKey("codex", " "); k != "" {
		t.Fatalf("expected empty key for blank model, got %q", k)
	}
}
