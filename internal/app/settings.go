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
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/extensions"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/agy"
	"kephal/internal/runtime/claude"
	"kephal/internal/runtime/codex"
	"kephal/internal/runtime/dim"
	"kephal/internal/runtime/pi"
)

const settingsFileName = "settings.json"

// SettingsState is returned by settings.get and settings.save IPC methods.
type SettingsState struct {
	Settings  domain.RuntimeSettings         `json:"settings"`
	Previews  map[string]agent.LaunchPreview `json:"previews"`
	DataDir   string                         `json:"data_dir"`
	CodexAuth *agent.AccountInfo             `json:"codex_auth,omitempty"`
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

func (a *App) sessionServiceTier(settings domain.RuntimeSettings, rt, model string, preferred domain.ServiceTier) domain.ServiceTier {
	if !domain.RuntimeSupportsSpeed(rt) {
		return domain.TierDefault
	}
	cfg := settings.ConfigFor(rt)
	if strings.TrimSpace(string(preferred)) == "" {
		preferred = cfg.ServiceTier
	}
	if preferred == domain.TierStandard {
		return preferred
	}
	if strings.TrimSpace(model) == "" {
		model = cfg.Model
	}
	models := a.cachedRuntimes(settings, rt)[rt].Models
	if rt == "codex" && model != "" && len(models) == 0 {
		// A previous session can resume before the first live probe finishes.
		home, _ := os.UserHomeDir()
		models = domain.MergeConfiguredModelCatalog(rt, agent.ReadCodexCachedModels(home, a.dataDir), settings.ModelProviders)
	}
	return domain.ResolveModelServiceTier(models, model, preferred)
}

// validateContextWindow uses the same Codex model catalog sent to the desktop.
func (a *App) validateContextWindow(choice domain.ContextWindowSelection) (string, error) {
	settings := a.runtimeSettings()
	models := a.cachedRuntimes(settings, "codex")["codex"].Models
	defaultModel := strings.TrimSpace(settings.ConfigFor("codex").Model)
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
	// Codex login & native models are always shared by default across OpenAI Responses runtimes.
	bridgeOn := true
	loaded.BridgeCodexToPi = &bridgeOn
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
	clean.Storage = domain.NormalizeStorageConfig(settings.Storage)
	clean.Sandbox = domain.NormalizeSandboxConfig(settings.Sandbox)
	clean.Updater = domain.NormalizeUpdaterConfig(settings.Updater)
	clean.Notifications = domain.NormalizeNotificationConfig(settings.Notifications)

	// Codex login & native models are always shared by default across OpenAI Responses runtimes.
	bridge := true
	clean.BridgeCodexToPi = &bridge
	autoMagpie := true
	if settings.AutoSyncLocalMagpie != nil {
		autoMagpie = *settings.AutoSyncLocalMagpie
	}
	clean.AutoSyncLocalMagpie = &autoMagpie

	if len(settings.ModelProviders) > 0 {
		seenProv := make(map[string]bool, len(settings.ModelProviders))
		clean.ModelProviders = make([]domain.CustomModelProvider, 0, len(settings.ModelProviders))
		for _, rawProv := range settings.ModelProviders {
			if domain.IsUnsupportedProviderAPI(rawProv.API) {
				return clean, fmt.Errorf("%w: protocol %q is not supported by any registered runtime", domain.ErrInvalid, rawProv.API)
			}
			p := rawProv.Clone()
			if p.ID == "" {
				return clean, fmt.Errorf("%w: model provider id is required", domain.ErrInvalid)
			}
			if len(p.Name) > 80 {
				return clean, fmt.Errorf("%w: model provider name %q exceeds 80 characters", domain.ErrInvalid, p.Name)
			}
			lowID := strings.ToLower(p.ID)
			if seenProv[lowID] {
				return clean, fmt.Errorf("%w: duplicate model provider id %q", domain.ErrInvalid, p.ID)
			}
			seenProv[lowID] = true
			if p.BaseURL != "" && !strings.HasPrefix(p.BaseURL, "http://") && !strings.HasPrefix(p.BaseURL, "https://") {
				return clean, fmt.Errorf("%w: model provider %q base_url must start with http:// or https://", domain.ErrInvalid, p.Name)
			}
			if p.Enabled && p.BaseURL == "" {
				return clean, fmt.Errorf("%w: model provider %q requires a base_url", domain.ErrInvalid, p.Name)
			}
			clean.ModelProviders = append(clean.ModelProviders, p)
		}
	}
	return clean, nil
}

// PreviewRuntime builds a launch command preview for a runtime ID and config.
// Both the daemon and the desktop UI use this exact function so previews never
// drift from actual execution behavior.
func PreviewRuntime(runtimeID string, thread domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex":
		return (codex.Adapter{Executable: os.Getenv("KEPHAL_CODEX")}).Preview(thread, cfg)
	case "claude":
		return claude.Adapter(os.Getenv("KEPHAL_CLAUDE")).Preview(thread, cfg)
	case "agy":
		return agy.Adapter(os.Getenv("KEPHAL_AGY")).Preview(thread, cfg)
	case "pi":
		return pi.NewAdapter(os.Getenv("KEPHAL_PI")).Preview(thread, cfg)
	case "dim":
		return dim.NewAdapter(os.Getenv("KEPHAL_DIM")).Preview(thread, cfg)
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
	home, _ := os.UserHomeDir()
	codexAuth := agent.ReadCodexHostAuth(home, envVarsAsStrings(settings.ConfigFor("codex").Env)).ToAccountInfo()
	return SettingsState{
		Settings:  settings.Clone(),
		Previews:  previews,
		DataDir:   a.dataDir,
		CodexAuth: codexAuth,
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
	// The sandbox section is owned by sandbox.config.save; a generic settings save
	// from a stale UI draft must never silently weaken the user's isolation choice.
	clean.Sandbox = a.runtimeSettings().Sandbox.Clone()
	if err := SaveRuntimeSettings(a.dataDir, clean); err != nil {
		return SettingsState{}, err
	}
	a.mu.Lock()
	prev := a.settings
	a.settings = clean
	a.mu.Unlock()
	if a.cua != nil {
		a.cua.SetConfig(clean.ComputerUse)
	}
	if a.tern != nil {
		a.tern.SetConfig(clean.CLITerminal)
	}
	if a.updater != nil {
		a.updater.SetConfig(clean.Updater)
	}
	providersChanged := modelProvidersChanged(prev, clean)
	if providersChanged {
		a.evictPiRuntimePool()
		a.invalidateProviderQuotaCache()
	}
	if runtimeConfigsChanged(prev, clean) {
		a.invalidateProbeCache("")
	} else if providersChanged {
		for _, rt := range domain.CustomProviderRuntimeIDs() {
			a.markProbeCacheStale(rt)
		}
	}
	return a.settingsState(clean), nil
}

func (a *App) markProbeCacheStale(rt string) {
	a.probeMu.Lock()
	if entry, ok := a.probeCache[rt]; ok {
		entry.updatedAt = time.Time{}
		a.probeCache[rt] = entry
	}
	delete(a.probeInFlight, rt)
	a.probeMu.Unlock()
}

func (a *App) invalidateProbeCache(rt string) {
	a.probeMu.Lock()
	if rt == "" {
		clear(a.probeCache)
		clear(a.probeInFlight)
		clear(a.quotaInFlight)
	} else {
		delete(a.probeCache, rt)
		delete(a.probeInFlight, rt)
		delete(a.quotaInFlight, rt)
	}
	a.probeMu.Unlock()
	a.persistProbeCache()
}

func (a *App) persistProbeCache() {
	if strings.TrimSpace(a.dataDir) == "" {
		return
	}
	ctx, cancel := context.WithTimeout(a.lifecycleCtx(), 3*time.Second)
	defer cancel()
	unlock, err := a.lockEntity(ctx, "probe-cache-file")
	if err != nil {
		return
	}
	defer unlock()
	// Snapshot after entering the write queue so the file reflects the latest entries.
	a.probeMu.Lock()
	snap := maps.Clone(a.probeCache)
	a.probeMu.Unlock()
	_ = saveProbeCacheEntries(a.dataDir, snap)
}

func (a *App) probeOne(ctx context.Context, rt string, ad agent.Adapter, cfg domain.RuntimeConfig, force bool) agent.Info {
	return a.probeOneWithOptions(ctx, rt, ad, cfg, force, false, false)
}

func (a *App) probeOneWithOptions(ctx context.Context, rt string, ad agent.Adapter, cfg domain.RuntimeConfig, force, fetchQuota, manualQuota bool) agent.Info {
	needQuota := fetchQuota || manualQuota
	if force || manualQuota {
		agent.InvalidateVersionCache(rt)
	}
	cfgHash := probeConfigHash(rt, cfg)
	a.probeMu.Lock()
	if rt == "codex" && a.codexQuotaReset != nil && a.codexQuotaReset.configHash == cfgHash {
		reset := a.codexQuotaReset
		a.probeMu.Unlock()
		return a.waitForProbeCall(ctx, rt, cfgHash, reset)
	}
	if !force && !needQuota {
		if entry, ok := a.probeCache[rt]; ok && entry.configHash == cfgHash && !runtimeQuotaIncomplete(rt, entry.info) {
			ttl := probeFreshTTL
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
		(!force || existing.force) && (!needQuota || existing.fetchQuota) && (!manualQuota || existing.manualQuota) {
		a.probeMu.Unlock()
		return a.waitForProbeCall(ctx, rt, cfgHash, existing)
	}
	call := &probeCall{
		done:        make(chan struct{}),
		configHash:  cfgHash,
		force:       force || needQuota,
		fetchQuota:  needQuota,
		manualQuota: manualQuota,
	}
	a.probeInFlight[rt] = call
	a.probeMu.Unlock()

	probeTimeout := 25 * time.Second
	if needQuota {
		probeTimeout = 40 * time.Second
	}
	baseCtx := a.lifecycleCtx()
	if ctx != nil {
		baseCtx = context.WithoutCancel(ctx)
	}
	execCtx, cancelExec := context.WithTimeout(baseCtx, probeTimeout)
	stopOnShutdown := context.AfterFunc(a.lifecycleCtx(), cancelExec)
	go func() {
		defer stopOnShutdown()
		defer cancelExec()
		defer close(call.done)
		probeCtx := agent.WithDataDir(execCtx, a.dataDir)
		if needQuota {
			probeCtx = agent.WithQuotaProbe(probeCtx)
		}
		if rt == "pi" {
			st := a.runtimeSettings()
			proxyBase, proxyToken := a.proxyForRuntime("pi", st)
			probeCtx = agent.WithPiBridgeConfig(probeCtx, agent.PiBridgeConfig{
				BridgeCodexToPi: st.IsCodexPiBridgeEnabled(),
				CodexModels:     a.cachedNativeCodexModels(),
				ModelProviders:  st.ModelProviders,
				ProxyBaseURL:    proxyBase,
				ProxyToken:      proxyToken,
			})
		}
		var info agent.Info
		if c, ok := ad.(agent.Configurable); ok {
			info = c.ProbeWith(probeCtx, cfg)
		} else {
			info = ad.Probe(probeCtx)
		}

		var (
			prevQuota *agent.QuotaInfo
			updatedAt = time.Now()
		)
		a.probeMu.Lock()
		publish := a.probeInFlight[rt] == call
		if publish {
			existingEntry, hasExisting := a.probeCache[rt]
			if hasExisting && existingEntry.configHash == cfgHash {
				prevQuota = existingEntry.info.Quota
			}
			// Never clobber an Available: true cached catalog with a timeout/cancelled result.
			preserveAvailable := execCtx.Err() != nil && !info.Available && hasExisting &&
				existingEntry.configHash == cfgHash && existingEntry.info.Available
			if preserveAvailable {
				info = existingEntry.info
			} else {
				cacheInfo := info
				if rt == "codex" {
					if hasExisting && existingEntry.configHash == cfgHash {
						retainRuntimeQuota(rt, &info, existingEntry.info, updatedAt)
					}
					cacheInfo = cachedCodexInfo(info, updatedAt)
				} else if rt == "agy" {
					if hasExisting && existingEntry.configHash == cfgHash {
						retainManualAGYQuota(&info, existingEntry.info, updatedAt, true)
					}
					cacheInfo = cachedAGYInfo(info, updatedAt)
				} else if domain.RuntimeSupportsManualQuotaRefresh(rt) {
					if hasExisting && existingEntry.configHash == cfgHash {
						retainManualAGYQuota(&info, existingEntry.info, updatedAt, manualQuota)
					}
					cacheInfo = info
				} else if cap, ok := domain.RuntimeSubscriptionQuotaCap(rt); ok && cap.SyncMode == domain.QuotaSyncPassive {
					if hasExisting && existingEntry.configHash == cfgHash {
						retainPassiveClaudeQuota(&info, existingEntry.info, updatedAt)
					}
					cacheInfo = info
				}
				if a.probeCache == nil {
					a.probeCache = make(map[string]cachedProbe)
				}
				a.probeCache[rt] = cachedProbe{info: cacheInfo, configHash: cfgHash, updatedAt: updatedAt}
			}
			delete(a.probeInFlight, rt)
		}
		call.info = info
		a.probeMu.Unlock()

		if publish && execCtx.Err() == nil {
			a.persistProbeCache()
			qs := a.ensureQuotaSync()
			syncNow := qs.clock()
			if hasQuotaData(info.Quota) && (info.Quota == nil || info.Quota.Note == "") {
				qs.recordSync(rt, syncNow)
			} else if runtimeSupportsActiveQuotaSync(rt) {
				signedOut := info.Account != nil && !info.Account.LoggedIn
				authBlocked := signedOut || (info.Quota != nil && agent.IsAuthOrVerificationError(info.Quota.Note))
				if authBlocked {
					qs.recordFailure(rt, true, syncNow)
				} else if info.Quota != nil && info.Quota.Note != "" {
					qs.recordFailure(rt, false, syncNow)
				}
			}
			if quotaMeaningfullyChanged(prevQuota, info.Quota) || (needQuota && hasQuotaData(info.Quota)) {
				a.notifyQuotaUpdated(rt)
			}
		}
	}()
	return a.waitForProbeCall(ctx, rt, cfgHash, call)
}

func (a *App) waitForProbeCall(ctx context.Context, rt, cfgHash string, existing *probeCall) agent.Info {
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

func (a *App) probeQuotaOnly(ctx context.Context, rt string, ad agent.Adapter, cfg domain.RuntimeConfig, manualQuota bool) agent.Info {
	info, _, _ := a.probeQuotaOnlyStatus(ctx, rt, ad, cfg, manualQuota)
	return info
}

// probeQuotaOnlyStatus refreshes only account/quota metadata when the adapter
// implements agent.QuotaProber and a valid model catalog is already cached.
// Falls back to a full probe (with quota authorized) when no catalog is cached
// or the adapter does not implement QuotaProber.
func (a *App) probeQuotaOnlyStatus(ctx context.Context, rt string, ad agent.Adapter, cfg domain.RuntimeConfig, manualQuota bool) (agent.Info, bool, bool) {
	qp, supportsQuotaOnly := ad.(agent.QuotaProber)
	cfgHash := probeConfigHash(rt, cfg)

	a.probeMu.Lock()
	if rt == "codex" && a.codexQuotaReset != nil && a.codexQuotaReset.configHash == cfgHash {
		reset := a.codexQuotaReset
		a.probeMu.Unlock()
		info := a.waitForProbeCall(ctx, rt, cfgHash, reset)
		return info, hasQuotaData(info.Quota) && info.Quota.Note == "", info.Account != nil && !info.Account.LoggedIn
	}
	entry, hasCache := a.probeCache[rt]
	hasCatalog := hasCache && entry.configHash == cfgHash && entry.info.Available && len(entry.info.Models) > 0
	if !supportsQuotaOnly || !hasCatalog {
		a.probeMu.Unlock()
		info := a.probeOneWithOptions(ctx, rt, ad, cfg, true, true, manualQuota)
		signedOut := info.Account != nil && !info.Account.LoggedIn
		authBlocked := signedOut || (info.Quota != nil && agent.IsAuthOrVerificationError(info.Quota.Note))
		refreshed := !signedOut && hasQuotaData(info.Quota) && (info.Quota == nil || info.Quota.Note == "")
		return info, refreshed, authBlocked
	}
	if existing, ok := a.probeInFlight[rt]; ok && existing.configHash == cfgHash && existing.fetchQuota && (!manualQuota || existing.manualQuota) {
		a.probeMu.Unlock()
		info := a.waitForProbeCall(ctx, rt, cfgHash, existing)
		signedOut := info.Account != nil && !info.Account.LoggedIn
		authBlocked := signedOut || (info.Quota != nil && agent.IsAuthOrVerificationError(info.Quota.Note))
		refreshed := !signedOut && hasQuotaData(info.Quota) && (info.Quota == nil || info.Quota.Note == "")
		return info, refreshed, authBlocked
	}
	if a.quotaInFlight == nil {
		a.quotaInFlight = make(map[string]*probeCall)
	}
	if existing, ok := a.quotaInFlight[rt]; ok && existing.configHash == cfgHash && (!manualQuota || existing.manualQuota) {
		a.probeMu.Unlock()
		info := a.waitForProbeCall(ctx, rt, cfgHash, existing)
		signedOut := info.Account != nil && !info.Account.LoggedIn
		authBlocked := signedOut || (info.Quota != nil && agent.IsAuthOrVerificationError(info.Quota.Note))
		refreshed := !signedOut && hasQuotaData(info.Quota) && (info.Quota == nil || info.Quota.Note == "")
		return info, refreshed, authBlocked
	}
	call := &probeCall{
		done:        make(chan struct{}),
		configHash:  cfgHash,
		force:       true,
		fetchQuota:  true,
		manualQuota: manualQuota,
	}
	a.quotaInFlight[rt] = call
	a.probeMu.Unlock()

	baseQuotaCtx := a.lifecycleCtx()
	if ctx != nil {
		baseQuotaCtx = context.WithoutCancel(ctx)
	}
	execCtx, cancelExec := context.WithTimeout(baseQuotaCtx, 30*time.Second)
	stopQuotaOnShutdown := context.AfterFunc(a.lifecycleCtx(), cancelExec)
	var (
		liveOKOut      atomic.Bool
		authBlockedOut atomic.Bool
	)
	go func() {
		defer stopQuotaOnShutdown()
		defer cancelExec()
		defer close(call.done)
		acc, quota := qp.ProbeQuota(agent.WithQuotaProbe(agent.WithDataDir(execCtx, a.dataDir)), cfg)
		updatedAt := time.Now()
		signedOut := acc != nil && !acc.LoggedIn
		authBlocked := signedOut || (quota != nil && agent.IsAuthOrVerificationError(quota.Note))
		liveOK := !signedOut && hasQuotaData(quota) && (quota == nil || quota.Note == "")
		liveOKOut.Store(liveOK)
		authBlockedOut.Store(authBlocked)

		var (
			info       agent.Info
			prevQuota  *agent.QuotaInfo
			publish    bool
			shouldSave bool
		)
		a.probeMu.Lock()
		publish = a.quotaInFlight[rt] == call
		latest, stillCached := a.probeCache[rt]
		if stillCached && latest.configHash == cfgHash {
			prev := latest.info
			prevQuota = prev.Quota
			info = prev
			if !manualQuota && !liveOK && !signedOut && hasQuotaData(prev.Quota) {
				// Background auto-sync encountered a transient error while valid cached quota exists:
				// preserve cached account & unexpired quota cleanly without flashing warning notes.
				if rt == "agy" {
					if pruned := pruneExpiredQuota(prev.Quota, updatedAt); pruned != nil {
						pruned.Note = ""
						info.Quota = pruned
					} else {
						info.Quota = nil
					}
				} else if cap, ok := domain.RuntimeSubscriptionQuotaCap(rt); ok && (cap.ManualRefresh || cap.SyncMode == domain.QuotaSyncPassive) {
					info.Quota = pruneExpiredQuota(prev.Quota, updatedAt)
				}
				if acc != nil && acc.LoggedIn {
					info.Account = acc
				}
			} else {
				if acc != nil {
					info.Account = acc
				}
				info.Quota = quota
				cacheInfo := info
				if rt == "codex" {
					retainRuntimeQuota(rt, &info, prev, updatedAt)
					cacheInfo = cachedCodexInfo(info, updatedAt)
				} else if rt == "agy" {
					retainManualAGYQuota(&info, prev, updatedAt, manualQuota)
					cacheInfo = cachedAGYInfo(info, updatedAt)
				} else if domain.RuntimeSupportsManualQuotaRefresh(rt) {
					retainManualAGYQuota(&info, prev, updatedAt, manualQuota)
					cacheInfo = info
				} else if cap, ok := domain.RuntimeSubscriptionQuotaCap(rt); ok && cap.SyncMode == domain.QuotaSyncPassive {
					retainPassiveClaudeQuota(&info, prev, updatedAt)
					cacheInfo = info
				}
				if publish && execCtx.Err() == nil {
					a.probeCache[rt] = cachedProbe{info: cacheInfo, configHash: cfgHash, updatedAt: updatedAt}
					shouldSave = true
				}
			}
		}
		if publish {
			delete(a.quotaInFlight, rt)
		}
		call.info = info
		a.probeMu.Unlock()

		if publish && shouldSave {
			a.persistProbeCache()
		}
		if liveOK {
			qs := a.ensureQuotaSync()
			qs.recordSync(rt, qs.clock())
		}
		if publish && (quotaMeaningfullyChanged(prevQuota, info.Quota) || liveOK) {
			a.notifyQuotaUpdated(rt)
		}
	}()
	waited := a.waitForProbeCall(ctx, rt, cfgHash, call)
	select {
	case <-call.done:
		return waited, liveOKOut.Load(), authBlockedOut.Load()
	default:
		signedOut := waited.Account != nil && !waited.Account.LoggedIn
		authBlocked := signedOut || (waited.Quota != nil && agent.IsAuthOrVerificationError(waited.Quota.Note))
		refreshed := !signedOut && hasQuotaData(waited.Quota) && (waited.Quota == nil || waited.Quota.Note == "")
		return waited, refreshed, authBlocked
	}
}

func (a *App) coldStartProbeOne(ctx context.Context, rt string, ad agent.Adapter, cfg domain.RuntimeConfig) agent.Info {
	qs := a.ensureQuotaSync()
	now := qs.clock()
	cfgHash := probeConfigHash(rt, cfg)

	a.probeMu.Lock()
	if existing, ok := a.probeInFlight[rt]; ok && existing.configHash == cfgHash && existing.fetchQuota {
		a.probeMu.Unlock()
		return a.waitForProbeCall(ctx, rt, cfgHash, existing)
	}
	if existing, ok := a.quotaInFlight[rt]; ok && existing.configHash == cfgHash {
		a.probeMu.Unlock()
		return a.waitForProbeCall(ctx, rt, cfgHash, existing)
	}
	entry, hasCache := a.probeCache[rt]
	cacheValid := hasCache && entry.configHash == cfgHash && entry.info.Available
	modelTTL := probeFreshTTL
	if rt == "agy" {
		modelTTL = agyModelFreshTTL
	}
	hasFreshModels := cacheValid && len(entry.info.Models) > 0 && time.Since(entry.updatedAt) < modelTTL
	a.probeMu.Unlock()

	// Deduplicate daemon WarmProbes and the UI's initial ColdStart RPC within a single boot.
	if hasCache && entry.configHash == cfgHash && qs.coldStartRecentlyAttempted(rt, now) {
		return entry.info
	}
	qs.markColdStartAttempt(rt, now)

	if hasFreshModels {
		if runtimeSupportsActiveQuotaSync(rt) {
			if _, ok := ad.(agent.QuotaProber); ok {
				info, _, _ := a.probeQuotaOnlyStatus(ctx, rt, ad, cfg, false)
				return info
			}
		} else {
			return entry.info
		}
	}
	return a.probeOneWithOptions(ctx, rt, ad, cfg, true, true, false)
}

// WarmProbes refreshes runtime catalogs and fetches live quota once on daemon
// cold start in parallel in the background without blocking the UI.
func (a *App) WarmProbes(ctx context.Context) {
	if ctx.Err() != nil {
		return
	}
	a.syncLocalMagpie(ctx, false)
	settings := a.runtimeSettings()
	var workers sync.WaitGroup
	for key, adapter := range a.adapters {
		k, ad := key, adapter
		cfg := settings.ConfigFor(k)
		workers.Go(func() {
			_ = a.coldStartProbeOne(ctx, k, ad, cfg)
		})
	}
	workers.Wait()
}

func (a *App) cachedRuntimes(settings domain.RuntimeSettings, rt string) map[string]agent.Info {
	a.probeMu.Lock()
	now := time.Now()
	var codexModels []domain.ModelInfo
	if cEntry, ok := a.probeCache["codex"]; ok {
		codexModels = agent.FilterNativeCodexModels(cEntry.info.Models)
	}
	out := make(map[string]agent.Info, len(a.probeCache))
	for k, entry := range a.probeCache {
		if rt != "" && k != rt {
			continue
		}
		if entry.configHash == probeConfigHash(k, settings.ConfigFor(k)) && entry.info.Available {
			info := entry.info
			if cap, ok := domain.RuntimeSubscriptionQuotaCap(k); ok && (k == "agy" || cap.ManualRefresh || cap.SyncMode == domain.QuotaSyncPassive) {
				info.Quota = pruneExpiredQuota(info.Quota, now)
			}
			out[k] = info
		}
	}
	a.probeMu.Unlock()
	home, _ := os.UserHomeDir()
	for k, info := range out {
		out[k] = enrichRuntimeCatalog(k, info, settings, codexModels, home, a.dataDir)
	}
	return out
}

// recordLiveQuota merges protocol-streamed quota buckets (e.g. Claude Code's
// official `rate_limit_event` or Codex's `account/rateLimits/updated`) into the
// cached probe entry, persists changes to disk, and notifies connected UIs.
func (a *App) recordLiveQuota(rt string, incoming agent.QuotaInfo) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" || !hasQuotaData(&incoming) {
		return
	}
	now := time.Now()
	settings := a.runtimeSettings()
	cfgHash := probeConfigHash(rt, settings.ConfigFor(rt))

	a.probeMu.Lock()
	if rt == "codex" && a.codexQuotaReset != nil && a.codexQuotaReset.configHash == cfgHash {
		a.probeMu.Unlock()
		return
	}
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
	prevQuota := entry.info.Quota
	merged := mergeLiveQuota(prevQuota, incoming, now)
	if merged == nil {
		a.probeMu.Unlock()
		return
	}
	changed := quotaMeaningfullyChanged(prevQuota, merged)
	entry.info.Quota = merged
	a.probeCache[rt] = entry
	a.probeMu.Unlock()

	qs := a.ensureQuotaSync()
	qs.recordSync(rt, qs.clock())
	if changed {
		a.persistProbeCache()
		a.notifyQuotaUpdated(rt)
	}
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
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !p.CachedOnly && (p.ColdStart || p.Force) && (rt == "" || domain.IsCustomProviderEligibleRuntime(rt)) {
		a.syncLocalMagpie(ctx, p.Force)
	}
	settings := a.runtimeSettings()
	if p.CachedOnly {
		return a.cachedRuntimes(settings, rt)
	}
	runOne := func(k string, ad agent.Adapter) agent.Info {
		cfg := settings.ConfigFor(k)
		if p.ColdStart {
			return a.coldStartProbeOne(ctx, k, ad, cfg)
		}
		return a.probeOneWithOptions(ctx, k, ad, cfg, p.Force, p.ManualQuota, p.ManualQuota)
	}
	if rt != "" {
		ad, ok := a.adapters[rt]
		if !ok {
			return map[string]agent.Info{}
		}
		info := runOne(rt, ad)
		home, _ := os.UserHomeDir()
		info = enrichRuntimeCatalog(rt, info, settings, a.cachedNativeCodexModels(), home, a.dataDir)
		return map[string]agent.Info{rt: info}
	}
	out := make(map[string]agent.Info, len(a.adapters))
	var workers sync.WaitGroup
	var mu sync.Mutex
	for key, adapter := range a.adapters {
		k, ad := key, adapter
		workers.Go(func() {
			info := runOne(k, ad)
			mu.Lock()
			out[k] = info
			mu.Unlock()
		})
	}
	workers.Wait()
	home, _ := os.UserHomeDir()
	return enrichRuntimeMap(out, settings, home, a.dataDir)
}

// ProbeAllWithConfig probes every registered runtime using persisted launch settings.
func ProbeAllWithConfig(ctx context.Context, adapters map[string]agent.Adapter, settings domain.RuntimeSettings) map[string]agent.Info {
	out := make(map[string]agent.Info, len(adapters))
	var workers sync.WaitGroup
	var mu sync.Mutex
	home, _ := os.UserHomeDir()
	dataDir := agent.DataDirFromContext(ctx)
	cachedCodex := agent.ReadCodexCachedModels(home, dataDir)
	for key, adapter := range adapters {
		k, ad := key, adapter
		cfg := settings.ConfigFor(k)
		workers.Go(func() {
			pCtx := ctx
			if k == "pi" {
				pCtx = agent.WithPiBridgeConfig(pCtx, agent.PiBridgeConfig{
					BridgeCodexToPi: settings.IsCodexPiBridgeEnabled(),
					CodexModels:     cachedCodex,
					ModelProviders:  settings.ModelProviders,
				})
			}
			var info agent.Info
			if c, ok := ad.(agent.Configurable); ok {
				info = c.ProbeWith(pCtx, cfg)
			} else {
				info = ad.Probe(pCtx)
			}
			mu.Lock()
			out[k] = info
			mu.Unlock()
		})
	}
	workers.Wait()
	return enrichRuntimeMap(out, settings, home, dataDir)
}
