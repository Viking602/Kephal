package app

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	"vortex/internal/extensions"
	agent "vortex/internal/runtime"
	"vortex/internal/runtime/agy"
	"vortex/internal/runtime/claude"
	"vortex/internal/runtime/codex"
)

const settingsFileName = "settings.json"

// SettingsState is returned by settings.get and settings.save IPC methods.
type SettingsState struct {
	Settings domain.RuntimeSettings         `json:"settings"`
	Previews map[string]agent.LaunchPreview `json:"previews"`
	DataDir  string                         `json:"data_dir"`
}

// ThreadModeParams updates an existing session's permission mode.
type ThreadModeParams struct {
	ThreadID       string                `json:"ThreadID"`
	PermissionMode domain.PermissionMode `json:"PermissionMode"`
}

// ThreadConfigParams updates an existing session's runtime agent, model, thinking effort,
// permission mode, and/or speed tier. Switching runtime mid-session preserves per-agent
// native session bindings and prepares seamless context conversion for the target agent.
type ThreadConfigParams struct {
	ThreadID       string                         `json:"ThreadID"`
	Runtime        *string                        `json:"Runtime,omitempty"`
	Model          *string                        `json:"Model,omitempty"`
	Effort         *domain.EffortLevel            `json:"Effort,omitempty"`
	PermissionMode *domain.PermissionMode         `json:"PermissionMode,omitempty"`
	ServiceTier    *domain.ServiceTier            `json:"ServiceTier,omitempty"`
	Orchestrator   *domain.OrchestratorConfig     `json:"Orchestrator,omitempty"`
	ContextWindow  *domain.ContextWindowSelection `json:"ContextWindow,omitempty"`
}

// validateContextWindow uses the same Codex model catalog sent to the desktop.
func (a *App) validateContextWindow(choice domain.ContextWindowSelection) (string, error) {
	models := a.cachedRuntimes(a.settings, "codex")["codex"].Models
	defaultModel := strings.TrimSpace(a.settings.ConfigFor("codex").Model)
	if defaultModel == "" {
		if m, ok := domain.DefaultModel(models); ok {
			defaultModel = m.ID
		}
	}
	if choice.Tokens == 0 {
		return defaultModel, nil
	}
	for _, model := range models {
		if strings.EqualFold(choice.Model, model.ID) && model.ContextWindow != nil &&
			slices.Contains(model.ContextWindow.Choices(), choice.Tokens) {
			return defaultModel, nil
		}
	}
	return "", fmt.Errorf("%w: context window %d is unavailable for model %q", domain.ErrInvalid, choice.Tokens, choice.Model)
}

// LoadRuntimeSettings reads persisted runtime settings from dataDir/settings.json,
// falling back to clean defaults when the file does not exist.
func LoadRuntimeSettings(dataDir string) (domain.RuntimeSettings, error) {
	base := domain.DefaultRuntimeSettings()
	if strings.TrimSpace(dataDir) == "" {
		return base, nil
	}
	b, err := os.ReadFile(filepath.Join(dataDir, settingsFileName))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return base, nil
		}
		return base, err
	}
	var loaded domain.RuntimeSettings
	if err := json.Unmarshal(b, &loaded); err != nil {
		return base, err
	}
	return loaded.Clone(), nil
}

// SaveRuntimeSettings atomically writes runtime settings to dataDir/settings.json.
func SaveRuntimeSettings(dataDir string, settings domain.RuntimeSettings) error {
	if err := os.MkdirAll(dataDir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dataDir, ".settings-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	err = enc.Encode(settings.Clone())
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	return os.Rename(f.Name(), filepath.Join(dataDir, settingsFileName))
}

// ValidateRuntimeSettings checks all configured runtime entries before persisting.
func ValidateRuntimeSettings(settings domain.RuntimeSettings) (domain.RuntimeSettings, error) {
	clean := domain.DefaultRuntimeSettings()
	for id, cfg := range settings.Runtimes {
		id = strings.ToLower(strings.TrimSpace(id))
		if !domain.IsKnownRuntime(id) {
			return clean, fmt.Errorf("%w: unknown runtime %q", domain.ErrInvalid, id)
		}
		cfg.Executable = strings.TrimSpace(cfg.Executable)
		cfg.Model = strings.TrimSpace(cfg.Model)
		cfg.ExtraArgs = strings.TrimSpace(cfg.ExtraArgs)
		if err := agent.ValidateConfig(cfg); err != nil {
			return clean, fmt.Errorf("%s: %w", id, err)
		}
		cfg.Mode = domain.NormalizePermissionMode(cfg.Mode)
		cfg.Effort = domain.NormalizeEffortLevel(cfg.Effort)
		cfg.ServiceTier = domain.NormalizeServiceTier(cfg.ServiceTier)
		cfg.Orchestrator = domain.NormalizeOrchestratorConfig(cfg.Orchestrator)
		clean.Runtimes[id] = cfg
	}
	tg := settings.TitleGenerator
	tg.Runtime = strings.ToLower(strings.TrimSpace(tg.Runtime))
	tg.Model = strings.TrimSpace(tg.Model)
	if tg.Runtime != "" && !domain.IsKnownRuntime(tg.Runtime) {
		return clean, fmt.Errorf("%w: unknown title generator runtime %q", domain.ErrInvalid, tg.Runtime)
	}
	if len(tg.Model) > 128 {
		return clean, fmt.Errorf("%w: title generator model exceeds 128 characters", domain.ErrInvalid)
	}
	clean.TitleGenerator = domain.NormalizeTitleGeneratorConfig(tg)
	clean.ComputerUse = domain.NormalizeComputerUseConfig(settings.ComputerUse)
	clean.Relay = domain.NormalizeRelayConfig(settings.Relay)
	clean.CLITerminal = domain.NormalizeCLITerminalConfig(settings.CLITerminal)
	return clean, nil
}

// PreviewRuntime builds a launch command preview for a runtime ID and config.
// Both the daemon and the desktop UI use this exact function so previews never
// drift from actual execution behavior.
func PreviewRuntime(runtimeID string, thread domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex":
		return (codex.Adapter{Executable: os.Getenv("VORTEX_CODEX")}).Preview(thread, cfg)
	case "claude":
		return claude.Adapter(os.Getenv("VORTEX_CLAUDE")).Preview(thread, cfg)
	case "agy":
		return agy.Adapter(os.Getenv("VORTEX_AGY")).Preview(thread, cfg)
	default:
		return agent.LaunchPreview{
			Executable: runtimeID,
			Mode:       domain.EffectiveMode(thread.PermissionMode, cfg.Mode),
		}
	}
}

func (a *App) runtimeSettings() domain.RuntimeSettings {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.settings.Clone()
}

func (a *App) runtimeConfig(id string) domain.RuntimeConfig {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.settings.ConfigFor(id)
}

func (a *App) settingsState(settings domain.RuntimeSettings) SettingsState {
	rts := domain.RegisteredRuntimes()
	previews := make(map[string]agent.LaunchPreview, len(rts))
	for _, desc := range rts {
		id := desc.ID
		cfg := settings.ConfigFor(id)
		t := domain.Thread{Runtime: id, PermissionMode: cfg.Mode}
		if adapter, ok := a.adapters[id]; ok {
			if c, ok := adapter.(agent.Configurable); ok {
				previews[id] = c.Preview(t, cfg)
				continue
			}
		}
		previews[id] = PreviewRuntime(id, t, cfg)
	}
	return SettingsState{
		Settings: settings.Clone(),
		Previews: previews,
		DataDir:  a.dataDir,
	}
}

func runtimeConfigsChanged(prev, next domain.RuntimeSettings) bool {
	if len(prev.Runtimes) != len(next.Runtimes) {
		return true
	}
	for id, cfg := range next.Runtimes {
		if probeConfigHash(id, prev.ConfigFor(id)) != probeConfigHash(id, cfg) {
			return true
		}
	}
	return false
}

func (a *App) saveSettings(settings domain.RuntimeSettings) (SettingsState, error) {
	clean, err := ValidateRuntimeSettings(settings)
	if err != nil {
		return SettingsState{}, err
	}
	if err := SaveRuntimeSettings(a.dataDir, clean); err != nil {
		return SettingsState{}, err
	}
	prev := a.settings
	a.settings = clean
	if a.cua != nil {
		a.cua.SetConfig(clean.ComputerUse)
	}
	if a.tern != nil {
		a.tern.SetConfig(clean.CLITerminal)
	}
	if runtimeConfigsChanged(prev, clean) {
		a.invalidateProbeCache("")
	}
	return a.settingsState(clean), nil
}

func (a *App) invalidateProbeCache(rt string) {
	a.probeMu.Lock()
	if rt == "" {
		clear(a.probeCache)
		clear(a.probeInFlight)
	} else {
		delete(a.probeCache, rt)
		delete(a.probeInFlight, rt)
	}
	a.probeMu.Unlock()
	a.persistProbeCache()
}

func (a *App) persistProbeCache() {
	if strings.TrimSpace(a.dataDir) == "" {
		return
	}
	a.probeSaveMu.Lock()
	defer a.probeSaveMu.Unlock()
	// Snapshot under the save lock so a delayed writer sees the latest entries.
	a.probeMu.Lock()
	snap := maps.Clone(a.probeCache)
	a.probeMu.Unlock()
	_ = saveProbeCacheEntries(a.dataDir, snap)
}

func (a *App) probeOne(ctx context.Context, rt string, ad agent.Adapter, cfg domain.RuntimeConfig, force bool) agent.Info {
	return a.probeOneWithOptions(ctx, rt, ad, cfg, force, false)
}

func (a *App) probeOneWithOptions(ctx context.Context, rt string, ad agent.Adapter, cfg domain.RuntimeConfig, force, manualQuota bool) agent.Info {
	if force || manualQuota {
		agent.InvalidateVersionCache(rt)
	}
	cfgHash := probeConfigHash(rt, cfg)
	a.probeMu.Lock()
	if !force && !manualQuota {
		if entry, ok := a.probeCache[rt]; ok && entry.configHash == cfgHash && !runtimeQuotaIncomplete(rt, entry.info) {
			ttl := probeFreshTTL
			if rt == "agy" && entry.info.Available && len(entry.info.Models) > 0 {
				ttl = agyProbeFreshTTL
			}
			if !entry.info.Available || len(entry.info.Models) == 0 {
				ttl = probeEmptyTTL
			}
			if time.Since(entry.updatedAt) < ttl {
				a.probeMu.Unlock()
				return entry.info
			}
		}
	}
	if a.probeInFlight == nil {
		a.probeInFlight = make(map[string]*probeCall)
	}
	// Singleflight: join an already-running live probe for the same runtime+config
	// instead of spawning duplicate CLI subprocesses on startup.
	if existing, ok := a.probeInFlight[rt]; ok && existing.configHash == cfgHash &&
		(!force || existing.force) && (!manualQuota || existing.manualQuota) {
		a.probeMu.Unlock()
		select {
		case <-existing.done:
			return existing.info
		case <-ctx.Done():
			a.probeMu.Lock()
			entry, hasCached := a.probeCache[rt]
			a.probeMu.Unlock()
			if hasCached && entry.configHash == cfgHash {
				return entry.info
			}
			return agent.Info{}
		}
	}
	call := &probeCall{done: make(chan struct{}), configHash: cfgHash, force: force || manualQuota, manualQuota: manualQuota}
	a.probeInFlight[rt] = call
	a.probeMu.Unlock()

	probeCtx := ctx
	if manualQuota {
		probeCtx = agent.WithManualQuota(ctx)
	}
	var info agent.Info
	if c, ok := ad.(agent.Configurable); ok {
		info = c.ProbeWith(probeCtx, cfg)
	} else {
		info = ad.Probe(probeCtx)
	}

	a.probeMu.Lock()
	publish := a.probeInFlight[rt] == call
	if publish {
		updatedAt := time.Now()
		cacheInfo := info
		if rt == "codex" {
			if entry, ok := a.probeCache[rt]; ok && entry.configHash == cfgHash {
				retainRuntimeQuota(rt, &info, entry.info, updatedAt)
			}
			cacheInfo = cachedCodexInfo(info, updatedAt)
		} else if rt == "agy" {
			if entry, ok := a.probeCache[rt]; ok && entry.configHash == cfgHash {
				retainManualAGYQuota(&info, entry.info, updatedAt, manualQuota)
			}
			cacheInfo = info
		} else if rt == "claude" {
			if entry, ok := a.probeCache[rt]; ok && entry.configHash == cfgHash {
				retainPassiveClaudeQuota(&info, entry.info, updatedAt)
			}
			cacheInfo = info
		}
		if a.probeCache == nil {
			a.probeCache = make(map[string]cachedProbe)
		}
		a.probeCache[rt] = cachedProbe{info: cacheInfo, configHash: cfgHash, updatedAt: updatedAt}
		delete(a.probeInFlight, rt)
	}
	call.info = info
	close(call.done)
	a.probeMu.Unlock()

	if publish {
		a.persistProbeCache()
	}
	return info
}

// WarmProbes refreshes stale or missing runtime probes in parallel in the background
// right after daemon startup so fresh model lists are ready without blocking the UI.
func (a *App) WarmProbes(ctx context.Context) {
	if ctx.Err() != nil {
		return
	}
	settings := a.runtimeSettings()
	var workers sync.WaitGroup
	for key, adapter := range a.adapters {
		k, ad := key, adapter
		cfg := settings.ConfigFor(k)
		workers.Go(func() {
			_ = a.probeOne(ctx, k, ad, cfg, false)
		})
	}
	workers.Wait()
}

func (a *App) cachedRuntimes(settings domain.RuntimeSettings, rt string) map[string]agent.Info {
	a.probeMu.Lock()
	defer a.probeMu.Unlock()
	now := time.Now()
	out := make(map[string]agent.Info, len(a.probeCache))
	for k, entry := range a.probeCache {
		if rt != "" && k != rt {
			continue
		}
		if entry.configHash == probeConfigHash(k, settings.ConfigFor(k)) && entry.info.Available {
			info := entry.info
			if k == "claude" || k == "agy" {
				info.Quota = pruneExpiredQuota(info.Quota, now)
			}
			out[k] = info
		}
	}
	return out
}

// recordLiveQuota merges protocol-streamed quota buckets (e.g. Claude Code's
// official `rate_limit_event` stream-json packet) into the cached probe entry
// and persists it to disk so UI quota cards update immediately with zero direct
// HTTP API calls.
func (a *App) recordLiveQuota(rt string, incoming agent.QuotaInfo) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" || !hasQuotaData(&incoming) {
		return
	}
	now := time.Now()
	settings := a.runtimeSettings()
	cfgHash := probeConfigHash(rt, settings.ConfigFor(rt))

	a.probeMu.Lock()
	if a.probeCache == nil {
		a.probeCache = make(map[string]cachedProbe)
	}
	entry, ok := a.probeCache[rt]
	if !ok || entry.configHash != cfgHash {
		entry = cachedProbe{
			info:       agent.Info{Name: rt, Available: true},
			configHash: cfgHash,
			updatedAt:  now,
		}
	}
	merged := mergeLiveQuota(entry.info.Quota, incoming, now)
	if merged == nil {
		a.probeMu.Unlock()
		return
	}
	entry.info.Quota = merged
	a.probeCache[rt] = entry
	a.probeMu.Unlock()

	a.persistProbeCache()
}

func (a *App) runtimeCommands(p RuntimeCommandsParams) []domain.AgentCommand {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if rt == "" {
		rt = "codex"
	}
	var probed []domain.AgentCommand
	if cached, ok := a.cachedRuntimes(a.runtimeSettings(), rt)[rt]; ok {
		probed = cached.Commands
	}
	return extensions.DiscoverManagedCommands(a.extensionSettings(), rt, "", p.Worktree, p.ProjectPath, probed)
}

func (a *App) probeRuntimes(ctx context.Context, p ProbeParams) map[string]agent.Info {
	settings := a.runtimeSettings()
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if p.CachedOnly {
		return a.cachedRuntimes(settings, rt)
	}
	if rt != "" {
		ad, ok := a.adapters[rt]
		if !ok {
			return map[string]agent.Info{}
		}
		info := a.probeOneWithOptions(ctx, rt, ad, settings.ConfigFor(rt), p.Force, p.ManualQuota)
		return map[string]agent.Info{rt: info}
	}
	out := make(map[string]agent.Info, len(a.adapters))
	var workers sync.WaitGroup
	var mu sync.Mutex
	for key, adapter := range a.adapters {
		k, ad := key, adapter
		cfg := settings.ConfigFor(k)
		workers.Go(func() {
			info := a.probeOneWithOptions(ctx, k, ad, cfg, p.Force, p.ManualQuota)
			mu.Lock()
			out[k] = info
			mu.Unlock()
		})
	}
	workers.Wait()
	return out
}

// ProbeAllWithConfig probes every registered runtime using persisted launch settings.
func ProbeAllWithConfig(ctx context.Context, adapters map[string]agent.Adapter, settings domain.RuntimeSettings) map[string]agent.Info {
	out := make(map[string]agent.Info, len(adapters))
	var workers sync.WaitGroup
	var mu sync.Mutex
	for key, adapter := range adapters {
		k, ad := key, adapter
		cfg := settings.ConfigFor(k)
		workers.Go(func() {
			var info agent.Info
			if c, ok := ad.(agent.Configurable); ok {
				info = c.ProbeWith(ctx, cfg)
			} else {
				info = ad.Probe(ctx)
			}
			mu.Lock()
			out[k] = info
			mu.Unlock()
		})
	}
	workers.Wait()
	return out
}
