package domain

import (
	"slices"
	"strings"
)

// PermissionMode controls how a runtime handles tool and command approvals.
type PermissionMode string

const (
	ModeApprovalRequired PermissionMode = "approval-required"
	ModeAutoAcceptEdits  PermissionMode = "auto-accept-edits"
	ModeAuto             PermissionMode = "auto"
	ModeFullAccess       PermissionMode = "full-access"

	// DefaultPermissionMode is the default mode for new sessions.
	DefaultPermissionMode PermissionMode = ModeFullAccess

	// Legacy aliases kept for compatibility with callers and tests.
	ModeDefault PermissionMode = ModeApprovalRequired
	ModeBypass  PermissionMode = ModeFullAccess
)

// KnownRuntimes lists the supported agent runtime IDs in display order.
// Derived from the runtime registry and kept as a compatibility slice; prefer RegisteredRuntimes().
var KnownRuntimes = RegisteredRuntimeIDs()

// SupportedPermissionModes returns all canonical permission modes from most restrictive to most open.
func SupportedPermissionModes() []PermissionMode {
	return []PermissionMode{
		ModeApprovalRequired,
		ModeAutoAcceptEdits,
		ModeAuto,
		ModeFullAccess,
	}
}

// NormalizePermissionMode canonicalizes a permission mode string (accepting legacy aliases).
// Unknown or empty values normalize to DefaultPermissionMode (ModeFullAccess).
func NormalizePermissionMode(mode PermissionMode) PermissionMode {
	switch strings.ToLower(strings.TrimSpace(string(mode))) {
	case string(ModeFullAccess), "bypass", "bypasspermissions", "yolo":
		return ModeFullAccess
	case string(ModeAuto), "auto-review":
		return ModeAuto
	case string(ModeAutoAcceptEdits), "acceptedits", "accept-edits", "auto_edit":
		return ModeAutoAcceptEdits
	case string(ModeApprovalRequired), "default", "ask", "supervised", "plan":
		return ModeApprovalRequired
	default:
		return DefaultPermissionMode
	}
}

// ValidPermissionMode reports whether mode is empty or a recognized permission mode (or legacy alias).
func ValidPermissionMode(mode PermissionMode) bool {
	switch strings.ToLower(strings.TrimSpace(string(mode))) {
	case "",
		string(ModeApprovalRequired), "default", "ask", "supervised", "plan",
		string(ModeAutoAcceptEdits), "acceptedits", "accept-edits", "auto_edit",
		string(ModeAuto), "auto-review",
		string(ModeFullAccess), "bypass", "bypasspermissions", "yolo":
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
	EffortUltra   EffortLevel = "ultra"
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
	case string(EffortUltra):
		return EffortUltra
	default:
		return EffortDefault
	}
}

// ValidEffortLevel reports whether e is empty or a recognized effort level.
func ValidEffortLevel(e EffortLevel) bool {
	switch strings.ToLower(strings.TrimSpace(string(e))) {
	case "", string(EffortLow), string(EffortMedium), string(EffortHigh), string(EffortXHigh), string(EffortMax), string(EffortUltra):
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

// CodexWireServiceTier maps a normalized Kephal ServiceTier to the exact wire
// `service_tier` value expected by OpenAI/ChatGPT Codex Responses APIs:
// Fast -> "priority", Ultrafast -> "ultrafast", Standard/Default -> "".
func CodexWireServiceTier(tier ServiceTier) string {
	switch NormalizeServiceTier(tier) {
	case TierFast:
		return "priority"
	case TierUltrafast:
		return "ultrafast"
	default:
		return ""
	}
}

// SupportedServiceTiers returns the ordered speed tiers for a runtime (when supported by its capabilities).
func SupportedServiceTiers(runtimeID string) []ServiceTier {
	if RuntimeSupportsSpeed(runtimeID) {
		return []ServiceTier{TierStandard, TierFast, TierUltrafast}
	}
	return nil
}

// SupportedEfforts returns the fallback thinking effort ladder for a runtime
// when a live model entry does not specify its own supported effort levels.
func SupportedEfforts(runtimeID string) []EffortLevel {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex":
		return []EffortLevel{EffortDefault, EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax, EffortUltra}
	default:
		return []EffortLevel{EffortDefault, EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax}
	}
}

// ServiceTierOption describes an inference speed tier advertised by a live model.
type ServiceTierOption struct {
	Tier        ServiceTier `json:"tier"`
	Name        string      `json:"name"`
	Description string      `json:"description,omitempty"`
}

// ModelInfo describes a live model advertised by a locally installed agent CLI.
type ModelInfo struct {
	ID                 string                   `json:"id"`
	Name               string                   `json:"name"`
	CustomProviderID   string                   `json:"custom_provider_id,omitempty"`
	ResolvedID         string                   `json:"resolved_id,omitempty"`
	Aliases            []string                 `json:"aliases,omitempty"`
	Description        string                   `json:"description,omitempty"`
	IsDefault          bool                     `json:"is_default,omitempty"`
	Efforts            []EffortLevel            `json:"efforts,omitempty"`
	DefaultEffort      EffortLevel              `json:"default_effort,omitempty"`
	ServiceTiers       []ServiceTierOption      `json:"service_tiers,omitempty"`
	DefaultServiceTier ServiceTier              `json:"default_service_tier,omitempty"`
	ContextWindow      *ContextWindowInfo       `json:"context_window,omitempty"`
	MaxTokens          int64                    `json:"max_tokens,omitempty"`
	Reasoning          *bool                    `json:"reasoning,omitempty"`
	InputImages        *bool                    `json:"input_images,omitempty"`
	ToolCalling        *bool                    `json:"tool_calling,omitempty"`
	Orchestrator       *OrchestratorRoleOptions `json:"orchestrator,omitempty"`
}

// OrchestratorRoleOptions advertises the eligible Planner and Executor base model IDs
// and defaults for an Orchestrator entry (such as AGY's Orchestrator mode).
type OrchestratorRoleOptions struct {
	Planners        []string `json:"planners,omitempty"`
	Executors       []string `json:"executors,omitempty"`
	DefaultPlanner  string   `json:"default_planner,omitempty"`
	DefaultExecutor string   `json:"default_executor,omitempty"`
}

// OrchestratorConfig selects per-role models and thinking efforts for AGY's Orchestrator mode
// (serialized to `agy --settings '{"orchestrator":{"planner":"...","executor":"..."}}'`).
type OrchestratorConfig struct {
	PlannerModel   string      `json:"planner_model,omitempty"`
	PlannerEffort  EffortLevel `json:"planner_effort,omitempty"`
	ExecutorModel  string      `json:"executor_model,omitempty"`
	ExecutorEffort EffortLevel `json:"executor_effort,omitempty"`
}

// IsOrchestratorModel reports whether modelID identifies an Orchestrator multi-role model.
func IsOrchestratorModel(modelID string) bool {
	return strings.Contains(strings.ToLower(strings.TrimSpace(modelID)), "orchestrator")
}

// NormalizeOrchestratorConfig trims model IDs and canonicalizes efforts.
// Returns nil when all fields are empty.
func NormalizeOrchestratorConfig(cfg *OrchestratorConfig) *OrchestratorConfig {
	if cfg == nil {
		return nil
	}
	clean := OrchestratorConfig{
		PlannerModel:   strings.TrimSpace(cfg.PlannerModel),
		PlannerEffort:  NormalizeEffortLevel(cfg.PlannerEffort),
		ExecutorModel:  strings.TrimSpace(cfg.ExecutorModel),
		ExecutorEffort: NormalizeEffortLevel(cfg.ExecutorEffort),
	}
	if clean.PlannerModel == "" && clean.PlannerEffort == EffortDefault &&
		clean.ExecutorModel == "" && clean.ExecutorEffort == EffortDefault {
		return nil
	}
	return &clean
}

// EffectiveOrchestratorConfig merges a session override on top of runtime defaults.
func EffectiveOrchestratorConfig(threadCfg, runtimeCfg *OrchestratorConfig) *OrchestratorConfig {
	t := NormalizeOrchestratorConfig(threadCfg)
	r := NormalizeOrchestratorConfig(runtimeCfg)
	if t == nil && r == nil {
		return nil
	}
	var out OrchestratorConfig
	if r != nil {
		out = *r
	}
	if t != nil {
		if t.PlannerModel != "" {
			out.PlannerModel = t.PlannerModel
		}
		if t.PlannerEffort != EffortDefault {
			out.PlannerEffort = t.PlannerEffort
		}
		if t.ExecutorModel != "" {
			out.ExecutorModel = t.ExecutorModel
		}
		if t.ExecutorEffort != EffortDefault {
			out.ExecutorEffort = t.ExecutorEffort
		}
	}
	return NormalizeOrchestratorConfig(&out)
}

var orchestratorEffortSuffixes = []struct {
	suffix string
	effort EffortLevel
}{
	{"-xhigh", EffortXHigh},
	{"-medium", EffortMedium},
	{"-high", EffortHigh},
	{"-low", EffortLow},
	{"-max", EffortMax},
}

// SplitOrchestratorVariantID splits an AGY variant slug such as "gemini-4-neon-high"
// into its base model ID ("gemini-4-neon") and thinking effort (EffortHigh).
func SplitOrchestratorVariantID(variant string) (string, EffortLevel) {
	v := strings.TrimSpace(variant)
	low := strings.ToLower(v)
	for _, sfx := range orchestratorEffortSuffixes {
		if strings.HasSuffix(low, sfx.suffix) && len(v) > len(sfx.suffix) {
			return strings.TrimSpace(v[:len(v)-len(sfx.suffix)]), sfx.effort
		}
	}
	return v, EffortDefault
}

// OrchestratorVariantID builds an AGY CLI variant slug (e.g. "gemini-4-neon-high")
// from a base model ID and effort level.
func OrchestratorVariantID(baseModel string, effort EffortLevel) string {
	base, embedded := SplitOrchestratorVariantID(baseModel)
	if base == "" {
		return ""
	}
	eff := NormalizeEffortLevel(effort)
	if eff == EffortDefault {
		eff = embedded
	}
	if eff == EffortDefault {
		return base
	}
	return base + "-" + string(eff)
}

// ContextWindowInfo contains the model's nominal capacity and its reserved headroom.
type ContextWindowInfo struct {
	Default          int64 `json:"default"`
	Max              int64 `json:"max,omitempty"`
	EffectivePercent int64 `json:"effective_percent,omitempty"`
}

// Choices returns the nominal window sizes this model can use.
func (w ContextWindowInfo) Choices() []int64 {
	if w.Default <= 0 || w.Max < w.Default {
		return nil
	}
	windows := []int64{w.Default}
	for _, size := range []int64{272_000, 500_000, 1_000_000} {
		if size <= w.Max {
			windows = append(windows, size)
		}
	}
	if w.Max < 1_000_000 {
		windows = append(windows, w.Max)
	}
	slices.Sort(windows)
	windows = slices.Compact(windows)
	if len(windows) < 2 {
		return nil
	}
	return windows
}

// Usable estimates the available context before the runtime reports the exact value.
func (w ContextWindowInfo) Usable(tokens int64) int64 {
	if tokens <= 0 {
		tokens = w.Default
	}
	if w.Max > 0 {
		tokens = min(tokens, w.Max)
	}
	if w.EffectivePercent > 0 && w.EffectivePercent < 100 {
		tokens = tokens/100*w.EffectivePercent + tokens%100*w.EffectivePercent/100
	}
	return tokens
}

// ContextWindowSelection binds a session setting to the model displayed when it was chosen.
type ContextWindowSelection struct {
	Model  string
	Tokens int64 // Zero follows the configured model default.
}

// DefaultModel returns the catalog's default, or its first model if none is marked.
func DefaultModel(models []ModelInfo) (ModelInfo, bool) {
	for _, model := range models {
		if model.IsDefault {
			return model, true
		}
	}
	if len(models) > 0 {
		return models[0], true
	}
	return ModelInfo{}, false
}

// SupportsEffort reports whether the model explicitly advertises effort e.
func (m ModelInfo) SupportsEffort(e EffortLevel) bool {
	norm := NormalizeEffortLevel(e)
	if norm == EffortDefault {
		return false
	}
	for _, lvl := range m.Efforts {
		if NormalizeEffortLevel(lvl) == norm {
			return true
		}
	}
	return false
}

// SupportsServiceTier reports whether the model explicitly advertises speed tier t.
func (m ModelInfo) SupportsServiceTier(t ServiceTier) bool {
	norm := NormalizeServiceTier(t)
	if norm == TierDefault {
		return false
	}
	for _, opt := range m.ServiceTiers {
		if NormalizeServiceTier(opt.Tier) == norm {
			return true
		}
	}
	return false
}

// ResolveModelServiceTier applies the selected model's advertised tiers and default.
// Without a matching catalog entry, keep the preference for the runtime to resolve.
func ResolveModelServiceTier(models []ModelInfo, modelID string, preferred ServiceTier) ServiceTier {
	preferred = NormalizeServiceTier(preferred)
	if preferred == TierStandard {
		return TierStandard
	}
	if strings.TrimSpace(modelID) == "" {
		model, ok := DefaultModel(models)
		if !ok {
			return preferred
		}
		modelID = model.ID
	}
	for _, model := range models {
		if !model.MatchesID(modelID) {
			continue
		}
		if model.SupportsServiceTier(preferred) {
			return preferred
		}
		if model.SupportsServiceTier(model.DefaultServiceTier) {
			return NormalizeServiceTier(model.DefaultServiceTier)
		}
		return TierStandard
	}
	return preferred
}

// MatchesID reports whether raw matches this model's ID, ResolvedID, or Name (case-insensitive).
func (m ModelInfo) MatchesID(raw string) bool {
	q := strings.TrimSpace(raw)
	if q == "" {
		return false
	}
	if strings.EqualFold(m.ID, q) {
		return true
	}
	if m.ResolvedID != "" && strings.EqualFold(m.ResolvedID, q) {
		return true
	}
	for _, alias := range m.Aliases {
		if strings.EqualFold(strings.TrimSpace(alias), q) {
			return true
		}
	}
	return m.Name != "" && strings.EqualFold(m.Name, q)
}

// EnvVar represents a user-configured environment variable override.
type EnvVar struct {
	Key   string `json:"key"`
	Value string `json:"value"`
}

// RuntimeConfig holds launch configuration for a single agent CLI runtime.
type RuntimeConfig struct {
	Executable   string              `json:"executable,omitempty"`
	Mode         PermissionMode      `json:"mode,omitempty"`
	Model        string              `json:"model,omitempty"`
	Effort       EffortLevel         `json:"effort,omitempty"`
	ServiceTier  ServiceTier         `json:"service_tier,omitempty"`
	Orchestrator *OrchestratorConfig `json:"orchestrator,omitempty"`
	ExtraArgs    string              `json:"extra_args,omitempty"`
	Env          []EnvVar            `json:"env,omitempty"`
}

// TitleGeneratorConfig configures optional AI-powered concise session title generation.
type TitleGeneratorConfig struct {
	Disabled bool   `json:"disabled,omitempty"`
	Runtime  string `json:"runtime,omitempty"`
	Model    string `json:"model,omitempty"`
}

// IsEnabled reports whether automatic AI session title generation is active.
func (c TitleGeneratorConfig) IsEnabled() bool {
	return !c.Disabled
}

// NormalizeTitleGeneratorConfig trims and normalizes title generator settings.
func NormalizeTitleGeneratorConfig(c TitleGeneratorConfig) TitleGeneratorConfig {
	c.Runtime = strings.ToLower(strings.TrimSpace(c.Runtime))
	c.Model = strings.TrimSpace(c.Model)
	if c.Runtime != "" && !IsKnownRuntime(c.Runtime) {
		c.Runtime = ""
		c.Model = ""
	}
	return c
}

// StorageConfig controls tiered session compression, automatic archival, and
// bounded per-runtime native session cache eviction.
type StorageConfig struct {
	AutoArchiveDays        int    `json:"auto_archive_days,omitempty"`         // Days of inactivity before auto-archiving (default: 14)
	ArchiveMode            string `json:"archive_mode,omitempty"`              // "lossless" (default) or "compacted"
	NativeCacheMaxMB       int    `json:"native_cache_max_mb,omitempty"`       // Soft cap per runtime profile in MiB (default: 200)
	NativeCacheMaxSessions int    `json:"native_cache_max_sessions,omitempty"` // Max warm native sessions per runtime (default: 10)
	DisableAutoArchive     bool   `json:"disable_auto_archive,omitempty"`
	DisableNativeCacheGC   bool   `json:"disable_native_cache_gc,omitempty"`
}

const (
	DefaultAutoArchiveDays        = 14
	DefaultNativeCacheMaxMB       = 200
	DefaultNativeCacheMaxSessions = 10
)

// DefaultStorageConfig returns recommended bounded-storage defaults.
func DefaultStorageConfig() StorageConfig {
	return StorageConfig{
		AutoArchiveDays:        DefaultAutoArchiveDays,
		ArchiveMode:            ArchiveModeLossless,
		NativeCacheMaxMB:       DefaultNativeCacheMaxMB,
		NativeCacheMaxSessions: DefaultNativeCacheMaxSessions,
	}
}

// NormalizeStorageConfig clamps and fills defaults for storage policy settings.
func NormalizeStorageConfig(c StorageConfig) StorageConfig {
	if c.AutoArchiveDays <= 0 {
		c.AutoArchiveDays = DefaultAutoArchiveDays
	} else if c.AutoArchiveDays > 3650 {
		c.AutoArchiveDays = 3650
	}
	c.ArchiveMode = NormalizeArchiveMode(c.ArchiveMode)
	if c.NativeCacheMaxMB <= 0 {
		c.NativeCacheMaxMB = DefaultNativeCacheMaxMB
	} else if c.NativeCacheMaxMB < 32 {
		c.NativeCacheMaxMB = 32
	} else if c.NativeCacheMaxMB > 10240 {
		c.NativeCacheMaxMB = 10240
	}
	if c.NativeCacheMaxSessions <= 0 {
		c.NativeCacheMaxSessions = DefaultNativeCacheMaxSessions
	} else if c.NativeCacheMaxSessions > 500 {
		c.NativeCacheMaxSessions = 500
	}
	return c
}

// NotificationConfig controls native desktop notifications for Agent task states.
// Zero value enables all notification categories and sound by default.
type NotificationConfig struct {
	DisableAll          bool `json:"disable_all,omitempty"`
	DisableCompleted    bool `json:"disable_completed,omitempty"`
	DisableWaitingInput bool `json:"disable_waiting_input,omitempty"`
	DisableError        bool `json:"disable_error,omitempty"`
	MuteSound           bool `json:"mute_sound,omitempty"`
}

// IsEnabled reports whether desktop notifications are enabled overall.
func (c NotificationConfig) IsEnabled() bool {
	return !c.DisableAll
}

// AllowsCompleted reports whether completed run/task notifications are enabled.
func (c NotificationConfig) AllowsCompleted() bool {
	return !c.DisableAll && !c.DisableCompleted
}

// AllowsWaitingInput reports whether approval and user-input notifications are enabled.
func (c NotificationConfig) AllowsWaitingInput() bool {
	return !c.DisableAll && !c.DisableWaitingInput
}

// AllowsError reports whether failed/blocked error notifications are enabled.
func (c NotificationConfig) AllowsError() bool {
	return !c.DisableAll && !c.DisableError
}

// IsSoundEnabled reports whether desktop notifications may play the system sound.
func (c NotificationConfig) IsSoundEnabled() bool {
	return !c.MuteSound
}

// NormalizeNotificationConfig returns a clean copy of NotificationConfig.
func NormalizeNotificationConfig(c NotificationConfig) NotificationConfig {
	return c
}

// RuntimeSettings persists user-configured launch settings across runtimes.
type RuntimeSettings struct {
	Runtimes            map[string]RuntimeConfig `json:"runtimes"`
	ModelProviders      []CustomModelProvider    `json:"model_providers,omitempty"`
	BridgeCodexToPi     *bool                    `json:"bridge_codex_to_pi,omitempty"`     // Defaults to true: sync Codex auth + models to Pi
	AutoSyncLocalMagpie *bool                    `json:"auto_sync_local_magpie,omitempty"` // Defaults to true: auto-connect running local Magpie gateway
	TitleGenerator      TitleGeneratorConfig     `json:"title_generator,omitempty"`
	ComputerUse         ComputerUseConfig        `json:"computer_use,omitempty"`
	Relay               RelayConfig              `json:"relay,omitempty"`
	CLITerminal         CLITerminalConfig        `json:"cli_terminal,omitempty"`
	Storage             StorageConfig            `json:"storage,omitempty"`
	Sandbox             SandboxConfig            `json:"sandbox,omitempty"`
	Updater             UpdaterConfig            `json:"updater,omitempty"`
	Notifications       NotificationConfig       `json:"notifications,omitempty"`
}

// IsCodexPiBridgeEnabled reports whether Codex credentials and models should be bridged into Pi.
func (s RuntimeSettings) IsCodexPiBridgeEnabled() bool {
	if s.BridgeCodexToPi == nil {
		return true
	}
	return *s.BridgeCodexToPi
}

// IsAutoSyncLocalMagpieEnabled reports whether a running local Magpie gateway should be
// automatically discovered and synced into compatible agent model catalogs.
func (s RuntimeSettings) IsAutoSyncLocalMagpieEnabled() bool {
	if s.AutoSyncLocalMagpie == nil {
		return true
	}
	return *s.AutoSyncLocalMagpie
}

// DefaultRuntimeSettings returns a clean default configuration map for all registered runtimes.
func DefaultRuntimeSettings() RuntimeSettings {
	rts := RegisteredRuntimes()
	bridgeOn := true
	autoMagpie := true
	out := RuntimeSettings{
		Runtimes:            make(map[string]RuntimeConfig, len(rts)),
		BridgeCodexToPi:     &bridgeOn,
		AutoSyncLocalMagpie: &autoMagpie,
		CLITerminal:         DefaultCLITerminalConfig(),
		Storage:             DefaultStorageConfig(),
	}
	for _, rt := range rts {
		out.Runtimes[rt.ID] = RuntimeConfig{Mode: DefaultPermissionMode}
	}
	return out
}

// Clone returns a deep copy of RuntimeSettings.
func (s RuntimeSettings) Clone() RuntimeSettings {
	rts := RegisteredRuntimes()
	bridgeOn := s.IsCodexPiBridgeEnabled()
	autoMagpie := s.IsAutoSyncLocalMagpieEnabled()
	out := RuntimeSettings{
		Runtimes:            make(map[string]RuntimeConfig, max(len(s.Runtimes), len(rts))),
		BridgeCodexToPi:     &bridgeOn,
		AutoSyncLocalMagpie: &autoMagpie,
		TitleGenerator:      NormalizeTitleGeneratorConfig(s.TitleGenerator),
		ComputerUse:         NormalizeComputerUseConfig(s.ComputerUse),
		Relay:               NormalizeRelayConfig(s.Relay),
		CLITerminal:         NormalizeCLITerminalConfig(s.CLITerminal),
		Storage:             NormalizeStorageConfig(s.Storage),
		Sandbox:             NormalizeSandboxConfig(s.Sandbox),
		Updater:             NormalizeUpdaterConfig(s.Updater),
		Notifications:       NormalizeNotificationConfig(s.Notifications),
	}
	if len(s.ModelProviders) > 0 {
		out.ModelProviders = make([]CustomModelProvider, 0, len(s.ModelProviders))
		seenProv := make(map[string]bool, len(s.ModelProviders))
		for _, prov := range s.ModelProviders {
			cp := prov.Clone()
			if cp.ID == "" {
				continue
			}
			key := strings.ToLower(cp.ID)
			if seenProv[key] {
				continue
			}
			seenProv[key] = true
			out.ModelProviders = append(out.ModelProviders, cp)
		}
	}
	for _, rt := range rts {
		out.Runtimes[rt.ID] = RuntimeConfig{Mode: DefaultPermissionMode}
	}
	for k, v := range s.Runtimes {
		c := v
		c.Mode = NormalizePermissionMode(c.Mode)
		c.Effort = NormalizeEffortLevel(c.Effort)
		c.ServiceTier = NormalizeServiceTier(c.ServiceTier)
		c.Orchestrator = NormalizeOrchestratorConfig(c.Orchestrator)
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
	cfg.Orchestrator = NormalizeOrchestratorConfig(cfg.Orchestrator)
	if len(cfg.Env) > 0 {
		cfg.Env = append([]EnvVar(nil), cfg.Env...)
	}
	return cfg
}
