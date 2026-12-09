package domain

import (
	"slices"
	"strings"
	"sync"
)

// ProviderConfigMode describes how a coding agent runtime consumes custom
// third-party model providers configured in Kephal.
type ProviderConfigMode string

const (
	ProviderConfigNone         ProviderConfigMode = ""
	ProviderConfigModelsJSON   ProviderConfigMode = "models_json"
	ProviderConfigTOMLProvider ProviderConfigMode = "toml_provider"
	ProviderConfigRPCSession   ProviderConfigMode = "rpc_session"
	ProviderConfigEnvOverride  ProviderConfigMode = "env_override"
)

// CustomProviderCapability declares custom third-party provider support,
// compatible wire protocols, and execution mechanism for an agent runtime.
type CustomProviderCapability struct {
	SupportedAPIs     []ProviderAPI      `json:"supported_apis,omitempty"`
	BridgedAPIs       []ProviderAPI      `json:"bridged_apis,omitempty"`
	ConfigMode        ProviderConfigMode `json:"config_mode,omitempty"`
	SupportsCodexSync bool               `json:"supports_codex_sync,omitempty"`
}

// QuotaSyncMode describes how an agent runtime obtains first-party subscription quota state.
type QuotaSyncMode string

const (
	QuotaSyncNone    QuotaSyncMode = ""
	QuotaSyncActive  QuotaSyncMode = "active"
	QuotaSyncPassive QuotaSyncMode = "passive"
)

// SubscriptionQuotaCapability declares whether an agent runtime supports first-party
// subscription plans and quota reporting, and how quota refreshes behave.
type SubscriptionQuotaCapability struct {
	SyncMode        QuotaSyncMode `json:"sync_mode,omitempty"`
	PeriodicPoll    bool          `json:"periodic_poll,omitempty"`
	ManualRefresh   bool          `json:"manual_refresh,omitempty"`
	RequirePlanMeta bool          `json:"require_plan_meta,omitempty"`
}

// RuntimeCapabilities declares optional features supported by an agent runtime.
type RuntimeCapabilities struct {
	SpeedTiers        bool                         `json:"speed_tiers,omitempty"`
	MidTurnSteer      bool                         `json:"mid_turn_steer,omitempty"`
	CustomProviders   *CustomProviderCapability    `json:"custom_providers,omitempty"`
	SubscriptionQuota *SubscriptionQuotaCapability `json:"subscription_quota,omitempty"`
}

// RuntimeDescriptor describes a registered coding agent runtime in display order.
// Additional agents can be registered at startup without modifying core UI or store loops.
type RuntimeDescriptor struct {
	ID           string              `json:"id"`
	Name         string              `json:"name"`
	Short        string              `json:"short"`
	BrandHue     *int                `json:"brand_hue,omitempty"`
	LogoSlug     string              `json:"logo_slug,omitempty"`
	Capabilities RuntimeCapabilities `json:"capabilities,omitempty"`
}

func huePtr(h int) *int {
	v := ((h % 360) + 360) % 360
	return &v
}

func cloneCustomProviderCap(cap *CustomProviderCapability) *CustomProviderCapability {
	if cap == nil {
		return nil
	}
	return &CustomProviderCapability{
		SupportedAPIs:     slices.Clone(cap.SupportedAPIs),
		BridgedAPIs:       slices.Clone(cap.BridgedAPIs),
		ConfigMode:        cap.ConfigMode,
		SupportsCodexSync: cap.SupportsCodexSync,
	}
}

func cloneSubscriptionQuotaCap(cap *SubscriptionQuotaCapability) *SubscriptionQuotaCapability {
	if cap == nil {
		return nil
	}
	cp := *cap
	return &cp
}

func cloneRuntimeDescriptor(d RuntimeDescriptor) RuntimeDescriptor {
	if d.BrandHue != nil {
		h := *d.BrandHue
		d.BrandHue = &h
	}
	d.Capabilities.CustomProviders = cloneCustomProviderCap(d.Capabilities.CustomProviders)
	d.Capabilities.SubscriptionQuota = cloneSubscriptionQuotaCap(d.Capabilities.SubscriptionQuota)
	return d
}

var (
	runtimeRegistryMu sync.RWMutex
	runtimeRegistry   = []RuntimeDescriptor{
		{
			ID:       "codex",
			Name:     "Codex",
			Short:    "Codex",
			BrandHue: huePtr(160),
			LogoSlug: "openai",
			Capabilities: RuntimeCapabilities{
				SpeedTiers:   true,
				MidTurnSteer: true,
				CustomProviders: &CustomProviderCapability{
					SupportedAPIs: []ProviderAPI{ProviderAPIOpenAIResponses, ProviderAPIOpenAICompletions},
					BridgedAPIs:   []ProviderAPI{ProviderAPIOpenAICompletions},
					ConfigMode:    ProviderConfigTOMLProvider,
				},
				SubscriptionQuota: &SubscriptionQuotaCapability{
					SyncMode:     QuotaSyncActive,
					PeriodicPoll: true,
				},
			},
		},
		{
			ID:       "claude",
			Name:     "Claude Code",
			Short:    "Claude",
			BrandHue: huePtr(18),
			LogoSlug: "claude",
			Capabilities: RuntimeCapabilities{
				CustomProviders: &CustomProviderCapability{
					SupportedAPIs: []ProviderAPI{ProviderAPIAnthropic},
					ConfigMode:    ProviderConfigEnvOverride,
				},
				SubscriptionQuota: &SubscriptionQuotaCapability{
					SyncMode:        QuotaSyncPassive,
					RequirePlanMeta: true,
				},
			},
		},
		{
			ID:       "agy",
			Name:     "AGY",
			Short:    "AGY",
			BrandHue: huePtr(228),
			LogoSlug: "antigravity",
			Capabilities: RuntimeCapabilities{
				MidTurnSteer: true,
				SubscriptionQuota: &SubscriptionQuotaCapability{
					SyncMode:     QuotaSyncActive,
					PeriodicPoll: true,
				},
			},
		},
		{
			ID:       "pi",
			Name:     "Pi",
			Short:    "Pi",
			BrandHue: huePtr(288),
			LogoSlug: "pi",
			Capabilities: RuntimeCapabilities{
				SpeedTiers:   true,
				MidTurnSteer: true,
				CustomProviders: &CustomProviderCapability{
					SupportedAPIs:     []ProviderAPI{ProviderAPIOpenAIResponses, ProviderAPIOpenAICompletions, ProviderAPIAnthropic, ProviderAPIGoogle},
					ConfigMode:        ProviderConfigModelsJSON,
					SupportsCodexSync: true,
				},
			},
		},
		{
			ID:       "dim",
			Name:     "DimAgent",
			Short:    "Dim",
			BrandHue: huePtr(138),
			LogoSlug: "dim",
			Capabilities: RuntimeCapabilities{
				SpeedTiers:   true,
				MidTurnSteer: true,
				CustomProviders: &CustomProviderCapability{
					SupportedAPIs:     []ProviderAPI{ProviderAPIOpenAIResponses, ProviderAPIOpenAICompletions, ProviderAPIGoogle, ProviderAPIAnthropic},
					ConfigMode:        ProviderConfigRPCSession,
					SupportsCodexSync: true,
				},
				SubscriptionQuota: &SubscriptionQuotaCapability{
					SyncMode:      QuotaSyncActive,
					ManualRefresh: true,
				},
			},
		},
	}
)

// RegisteredRuntimes returns a snapshot of all registered agent runtimes in display order.
func RegisteredRuntimes() []RuntimeDescriptor {
	runtimeRegistryMu.RLock()
	defer runtimeRegistryMu.RUnlock()
	out := make([]RuntimeDescriptor, len(runtimeRegistry))
	for i, d := range runtimeRegistry {
		out[i] = cloneRuntimeDescriptor(d)
	}
	return out
}

// RegisteredRuntimeIDs returns the ordered runtime IDs from the registry.
func RegisteredRuntimeIDs() []string {
	runtimeRegistryMu.RLock()
	defer runtimeRegistryMu.RUnlock()
	ids := make([]string, len(runtimeRegistry))
	for i, d := range runtimeRegistry {
		ids[i] = d.ID
	}
	return ids
}

// RuntimeByID looks up a registered runtime descriptor by ID (case-insensitive).
func RuntimeByID(id string) (RuntimeDescriptor, bool) {
	norm := strings.ToLower(strings.TrimSpace(id))
	if norm == "" {
		return RuntimeDescriptor{}, false
	}
	runtimeRegistryMu.RLock()
	defer runtimeRegistryMu.RUnlock()
	for _, d := range runtimeRegistry {
		if d.ID == norm {
			return cloneRuntimeDescriptor(d), true
		}
	}
	return RuntimeDescriptor{}, false
}

// IsKnownRuntime reports whether id is registered in the runtime registry.
func IsKnownRuntime(id string) bool {
	_, ok := RuntimeByID(id)
	return ok
}

// RuntimeSupportsSpeed reports whether the given runtime supports speed tier selection.
func RuntimeSupportsSpeed(id string) bool {
	if desc, ok := RuntimeByID(id); ok {
		return desc.Capabilities.SpeedTiers
	}
	return false
}

// RuntimeSupportsSteer reports whether the given runtime supports non-interrupting
// mid-turn steering (injecting user guidance into an active turn without cancelling it).
func RuntimeSupportsSteer(id string) bool {
	if desc, ok := RuntimeByID(id); ok {
		return desc.Capabilities.MidTurnSteer
	}
	return false
}

// CustomProviderRuntimes returns all registered runtimes that support at least
// one custom third-party model provider wire protocol, preserving registry order.
func CustomProviderRuntimes() []RuntimeDescriptor {
	runtimeRegistryMu.RLock()
	defer runtimeRegistryMu.RUnlock()
	var out []RuntimeDescriptor
	for _, d := range runtimeRegistry {
		if d.Capabilities.CustomProviders != nil && len(d.Capabilities.CustomProviders.SupportedAPIs) > 0 {
			out = append(out, cloneRuntimeDescriptor(d))
		}
	}
	return out
}

// CustomProviderRuntimeIDs returns the ordered IDs of runtimes supporting custom providers.
func CustomProviderRuntimeIDs() []string {
	rts := CustomProviderRuntimes()
	out := make([]string, len(rts))
	for i, d := range rts {
		out[i] = d.ID
	}
	return out
}

// RuntimesSupportingProviderAPI returns all registered runtimes capable of
// executing custom providers using wire protocol api, preserving registry order.
func RuntimesSupportingProviderAPI(api ProviderAPI) []RuntimeDescriptor {
	norm := NormalizeProviderAPI(api)
	runtimeRegistryMu.RLock()
	defer runtimeRegistryMu.RUnlock()
	var out []RuntimeDescriptor
	for _, d := range runtimeRegistry {
		if _, ok := ResolveProviderAPIForCap(norm, d.Capabilities.CustomProviders); ok {
			out = append(out, cloneRuntimeDescriptor(d))
		}
	}
	return out
}

// RuntimeIDsSupportingProviderAPI returns the ordered IDs of runtimes capable of
// executing custom providers using wire protocol api.
func RuntimeIDsSupportingProviderAPI(api ProviderAPI) []string {
	rts := RuntimesSupportingProviderAPI(api)
	out := make([]string, len(rts))
	for i, d := range rts {
		out[i] = d.ID
	}
	return out
}

// RuntimeSupportsCodexSync reports whether runtime id (other than "codex" itself)
// can execute bridged OpenAI (Codex) models because it declares SupportsCodexSync
// or natively supports the OpenAI Responses wire protocol (ProviderAPIOpenAIResponses).
func RuntimeSupportsCodexSync(id string) bool {
	norm := strings.ToLower(strings.TrimSpace(id))
	if norm == "" || norm == "codex" {
		return false
	}
	cap, ok := RuntimeCustomProviderCap(norm)
	if !ok {
		return false
	}
	if cap.SupportsCodexSync {
		return true
	}
	return slices.Contains(cap.SupportedAPIs, ProviderAPIOpenAIResponses)
}

// CodexSyncRuntimeIDs returns all non-Codex registered runtimes that can receive
// synced OpenAI (Codex) models (any runtime supporting OpenAI Responses API,
// e.g. Pi, DimAgent, and future OpenAI Responses agents).
func CodexSyncRuntimeIDs() []string {
	runtimeRegistryMu.RLock()
	defer runtimeRegistryMu.RUnlock()
	var out []string
	for _, d := range runtimeRegistry {
		if d.ID == "codex" {
			continue
		}
		cap := d.Capabilities.CustomProviders
		if cap == nil {
			continue
		}
		if cap.SupportsCodexSync || slices.Contains(cap.SupportedAPIs, ProviderAPIOpenAIResponses) {
			out = append(out, d.ID)
		}
	}
	return out
}

// RuntimeCustomProviderCap returns a deep-cloned custom provider capability
// descriptor for runtime id if registered and eligible.
func RuntimeCustomProviderCap(id string) (*CustomProviderCapability, bool) {
	desc, ok := RuntimeByID(id)
	if !ok || desc.Capabilities.CustomProviders == nil || len(desc.Capabilities.CustomProviders.SupportedAPIs) == 0 {
		return nil, false
	}
	return cloneCustomProviderCap(desc.Capabilities.CustomProviders), true
}

// RuntimeNeedsProviderBridge reports whether runtime id requires Kephal's local
// loopback proxy translation to execute custom provider wire protocol api.
func RuntimeNeedsProviderBridge(id string, api ProviderAPI) bool {
	cap, ok := RuntimeCustomProviderCap(id)
	if !ok {
		return false
	}
	effAPI, resolved := ResolveProviderAPIForCap(api, cap)
	if !resolved {
		return false
	}
	return slices.Contains(cap.BridgedAPIs, effAPI)
}

// RuntimeProviderConfigMode returns the custom provider configuration delivery
// mechanism declared by runtime id.
func RuntimeProviderConfigMode(id string) ProviderConfigMode {
	cap, ok := RuntimeCustomProviderCap(id)
	if !ok {
		return ProviderConfigNone
	}
	return cap.ConfigMode
}

// RuntimeSubscriptionQuotaCap returns a cloned subscription/quota capability descriptor
// when runtime id declares support for first-party account subscriptions.
func RuntimeSubscriptionQuotaCap(id string) (*SubscriptionQuotaCapability, bool) {
	desc, ok := RuntimeByID(id)
	if !ok || desc.Capabilities.SubscriptionQuota == nil || desc.Capabilities.SubscriptionQuota.SyncMode == QuotaSyncNone {
		return nil, false
	}
	return cloneSubscriptionQuotaCap(desc.Capabilities.SubscriptionQuota), true
}

// RuntimeSupportsSubscriptionQuota reports whether runtime id supports first-party
// subscription plans and quota visibility.
func RuntimeSupportsSubscriptionQuota(id string) bool {
	_, ok := RuntimeSubscriptionQuotaCap(id)
	return ok
}

// RuntimeSupportsActiveQuotaSync reports whether runtime id actively refreshes
// quota via runtime probes or daemon background triggers.
func RuntimeSupportsActiveQuotaSync(id string) bool {
	cap, ok := RuntimeSubscriptionQuotaCap(id)
	return ok && cap.SyncMode == QuotaSyncActive
}

// RuntimeSupportsPeriodicQuotaPoll reports whether runtime id participates in
// background periodic quota polling (e.g. Codex `account/rateLimits/read` and
// AGY `agy -p /usage`).
func RuntimeSupportsPeriodicQuotaPoll(id string) bool {
	cap, ok := RuntimeSubscriptionQuotaCap(id)
	return ok && cap.SyncMode == QuotaSyncActive && cap.PeriodicPoll
}

// RuntimeSupportsManualQuotaRefresh reports whether runtime id supports user-triggered
// on-demand quota refresh alongside automatic cache retention across non-quota probes.
func RuntimeSupportsManualQuotaRefresh(id string) bool {
	cap, ok := RuntimeSubscriptionQuotaCap(id)
	return ok && cap.ManualRefresh
}

// RegisterRuntime adds or updates a runtime descriptor in the registry and keeps
// the compatibility KnownRuntimes slice synchronized.
func RegisterRuntime(desc RuntimeDescriptor) {
	desc.ID = strings.ToLower(strings.TrimSpace(desc.ID))
	if desc.ID == "" {
		return
	}
	if strings.TrimSpace(desc.Name) == "" {
		desc.Name = desc.ID
	}
	if strings.TrimSpace(desc.Short) == "" {
		desc.Short = desc.Name
	}
	desc = cloneRuntimeDescriptor(desc)
	if desc.Capabilities.CustomProviders != nil {
		var apis []ProviderAPI
		for _, a := range desc.Capabilities.CustomProviders.SupportedAPIs {
			na := NormalizeProviderAPI(a)
			if !slices.Contains(apis, na) {
				apis = append(apis, na)
			}
		}
		desc.Capabilities.CustomProviders.SupportedAPIs = apis
		var bridged []ProviderAPI
		for _, a := range desc.Capabilities.CustomProviders.BridgedAPIs {
			na := NormalizeProviderAPI(a)
			if !slices.Contains(bridged, na) {
				bridged = append(bridged, na)
			}
		}
		desc.Capabilities.CustomProviders.BridgedAPIs = bridged
	}
	runtimeRegistryMu.Lock()
	replaced := false
	for i := range runtimeRegistry {
		if runtimeRegistry[i].ID == desc.ID {
			runtimeRegistry[i] = desc
			replaced = true
			break
		}
	}
	if !replaced {
		runtimeRegistry = append(runtimeRegistry, desc)
	}
	ids := make([]string, len(runtimeRegistry))
	for i, d := range runtimeRegistry {
		ids[i] = d.ID
	}
	KnownRuntimes = slices.Clone(ids)
	runtimeRegistryMu.Unlock()
}

// UnregisterRuntime removes a runtime descriptor from the registry (used primarily in tests).
func UnregisterRuntime(id string) {
	norm := strings.ToLower(strings.TrimSpace(id))
	if norm == "" {
		return
	}
	runtimeRegistryMu.Lock()
	runtimeRegistry = slices.DeleteFunc(runtimeRegistry, func(d RuntimeDescriptor) bool {
		return d.ID == norm
	})
	ids := make([]string, len(runtimeRegistry))
	for i, d := range runtimeRegistry {
		ids[i] = d.ID
	}
	KnownRuntimes = slices.Clone(ids)
	runtimeRegistryMu.Unlock()
}
