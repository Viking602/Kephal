package domain

import "strings"

// PermissionMode controls how a runtime handles tool and command approvals.
type PermissionMode string

const (
	ModeDefault PermissionMode = "default"
	ModeAuto    PermissionMode = "auto"
	ModeBypass  PermissionMode = "bypass"
)

// KnownRuntimes lists the supported agent runtime IDs in display order.
var KnownRuntimes = []string{"codex", "claude", "agy"}

// NormalizePermissionMode canonicalizes a permission mode string.
// Unknown or empty values normalize to ModeDefault.
func NormalizePermissionMode(mode PermissionMode) PermissionMode {
	switch strings.ToLower(strings.TrimSpace(string(mode))) {
	case string(ModeBypass):
		return ModeBypass
	case string(ModeAuto):
		return ModeAuto
	default:
		return ModeDefault
	}
}

// ValidPermissionMode reports whether mode is empty or a recognized permission mode.
func ValidPermissionMode(mode PermissionMode) bool {
	switch strings.ToLower(strings.TrimSpace(string(mode))) {
	case "", string(ModeDefault), string(ModeAuto), string(ModeBypass):
		return true
	default:
		return false
	}
}

// EffectiveMode resolves the effective permission mode for a session,
// preferring an explicit thread mode and falling back to the runtime default.
func EffectiveMode(threadMode, runtimeDefault PermissionMode) PermissionMode {
	if strings.TrimSpace(string(threadMode)) != "" {
		return NormalizePermissionMode(threadMode)
	}
	return NormalizePermissionMode(runtimeDefault)
}

// EffortLevel controls the thinking / reasoning budget for a runtime turn.
type EffortLevel string

const (
	EffortDefault EffortLevel = ""
	EffortLow     EffortLevel = "low"
	EffortMedium  EffortLevel = "medium"
	EffortHigh    EffortLevel = "high"
	EffortXHigh   EffortLevel = "xhigh"
	EffortMax     EffortLevel = "max"
)

// NormalizeEffortLevel canonicalizes a thinking effort value.
func NormalizeEffortLevel(e EffortLevel) EffortLevel {
	switch strings.ToLower(strings.TrimSpace(string(e))) {
	case string(EffortLow):
		return EffortLow
	case string(EffortMedium):
		return EffortMedium
	case string(EffortHigh):
		return EffortHigh
	case string(EffortXHigh):
		return EffortXHigh
	case string(EffortMax):
		return EffortMax
	default:
		return EffortDefault
	}
}

// ValidEffortLevel reports whether e is empty or a recognized effort level.
func ValidEffortLevel(e EffortLevel) bool {
	switch strings.ToLower(strings.TrimSpace(string(e))) {
	case "", string(EffortLow), string(EffortMedium), string(EffortHigh), string(EffortXHigh), string(EffortMax):
		return true
	default:
		return false
	}
}

// EffectiveEffort resolves the effective thinking effort for a session,
// preferring an explicit thread effort and falling back to the runtime default.
func EffectiveEffort(threadEffort, runtimeDefault EffortLevel) EffortLevel {
	if strings.TrimSpace(string(threadEffort)) != "" {
		return NormalizeEffortLevel(threadEffort)
	}
	return NormalizeEffortLevel(runtimeDefault)
}

// ServiceTier controls Codex inference speed tier (Standard / Fast / Ultrafast).
type ServiceTier string

const (
	TierDefault   ServiceTier = ""          // Inherit runtime default (or Standard when unset)
	TierStandard  ServiceTier = "default"   // Explicit Standard speed
	TierFast      ServiceTier = "fast"      // Fast priority speed
	TierUltrafast ServiceTier = "ultrafast" // Ultrafast speed
)

// NormalizeServiceTier canonicalizes a service tier string.
func NormalizeServiceTier(tier ServiceTier) ServiceTier {
	switch strings.ToLower(strings.TrimSpace(string(tier))) {
	case string(TierFast), "priority":
		return TierFast
	case string(TierUltrafast):
		return TierUltrafast
	case string(TierStandard), "standard":
		return TierStandard
	default:
		return TierDefault
	}
}

// ValidServiceTier reports whether tier is empty or a recognized service tier.
func ValidServiceTier(tier ServiceTier) bool {
	switch strings.ToLower(strings.TrimSpace(string(tier))) {
	case "", string(TierStandard), "standard", string(TierFast), "priority", string(TierUltrafast):
		return true
	default:
		return false
	}
}

// EffectiveServiceTier resolves the effective speed tier for a session,
// preferring an explicit thread tier and falling back to the runtime default.
// Returns TierStandard, TierFast, or TierUltrafast.
func EffectiveServiceTier(threadTier, runtimeDefault ServiceTier) ServiceTier {
	if strings.TrimSpace(string(threadTier)) != "" {
		n := NormalizeServiceTier(threadTier)
		if n == TierDefault {
			return TierStandard
		}
		return n
	}
	n := NormalizeServiceTier(runtimeDefault)
	if n == TierDefault {
		return TierStandard
	}
	return n
}

// SupportedServiceTiers returns the ordered speed tiers for a runtime (Codex only).
func SupportedServiceTiers(runtimeID string) []ServiceTier {
	if strings.EqualFold(strings.TrimSpace(runtimeID), "codex") {
		return []ServiceTier{TierStandard, TierFast, TierUltrafast}
	}
	return nil
}

// SupportedEfforts returns the ordered thinking effort ladder for a runtime.
func SupportedEfforts(runtimeID string) []EffortLevel {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex":
		return []EffortLevel{EffortDefault, EffortLow, EffortMedium, EffortHigh, EffortXHigh}
	default:
		return []EffortLevel{EffortDefault, EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax}
	}
}

// KnownModels returns curated model names for a runtime.
func KnownModels(runtimeID string) []string {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex":
		return []string{"gpt-5.4", "gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.1-codex-mini", "o3"}
	case "claude":
		return []string{"claude-sonnet-4-6", "claude-opus-4-6", "claude-haiku-4-5", "sonnet", "opus"}
	case "agy":
		return []string{"gemini-3-pro", "gemini-3-flash", "gemini-2.5-pro", "claude-sonnet-4-6", "claude-opus-4-6"}
	default:
		return nil
	}
}

// EnvVar represents a user-configured environment variable override.
type EnvVar struct {
	Key   string `json:"key"`
	Value string `json:"value"`
}

// RuntimeConfig holds launch configuration for a single agent CLI runtime.
type RuntimeConfig struct {
	Executable  string         `json:"executable,omitempty"`
	Mode        PermissionMode `json:"mode,omitempty"`
	Model       string         `json:"model,omitempty"`
	Effort      EffortLevel    `json:"effort,omitempty"`
	ServiceTier ServiceTier    `json:"service_tier,omitempty"`
	ExtraArgs   string         `json:"extra_args,omitempty"`
	Env         []EnvVar       `json:"env,omitempty"`
}

// RuntimeSettings persists user-configured launch settings across runtimes.
type RuntimeSettings struct {
	Runtimes map[string]RuntimeConfig `json:"runtimes"`
}

// DefaultRuntimeSettings returns a clean default configuration map for all known runtimes.
func DefaultRuntimeSettings() RuntimeSettings {
	out := RuntimeSettings{Runtimes: make(map[string]RuntimeConfig, len(KnownRuntimes))}
	for _, rt := range KnownRuntimes {
		out.Runtimes[rt] = RuntimeConfig{Mode: ModeDefault}
	}
	return out
}

// Clone returns a deep copy of RuntimeSettings.
func (s RuntimeSettings) Clone() RuntimeSettings {
	out := RuntimeSettings{Runtimes: make(map[string]RuntimeConfig, max(len(s.Runtimes), len(KnownRuntimes)))}
	for _, rt := range KnownRuntimes {
		out.Runtimes[rt] = RuntimeConfig{Mode: ModeDefault}
	}
	for k, v := range s.Runtimes {
		c := v
		c.Mode = NormalizePermissionMode(c.Mode)
		c.Effort = NormalizeEffortLevel(c.Effort)
		c.ServiceTier = NormalizeServiceTier(c.ServiceTier)
		if len(v.Env) > 0 {
			c.Env = append([]EnvVar(nil), v.Env...)
		}
		out.Runtimes[k] = c
	}
	return out
}

// ConfigFor returns the normalized RuntimeConfig for a runtime ID.
func (s RuntimeSettings) ConfigFor(runtimeID string) RuntimeConfig {
	cfg := s.Runtimes[runtimeID]
	cfg.Mode = NormalizePermissionMode(cfg.Mode)
	cfg.Effort = NormalizeEffortLevel(cfg.Effort)
	cfg.ServiceTier = NormalizeServiceTier(cfg.ServiceTier)
	if len(cfg.Env) > 0 {
		cfg.Env = append([]EnvVar(nil), cfg.Env...)
	}
	return cfg
}
