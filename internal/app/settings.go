package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
	"akivli/internal/runtime/agy"
	"akivli/internal/runtime/claude"
	"akivli/internal/runtime/codex"
)

const settingsFileName = "settings.json"

// SettingsState is returned by settings.get and settings.save IPC methods.
type SettingsState struct {
	Settings domain.RuntimeSettings        `json:"settings"`
	Previews map[string]agent.LaunchPreview `json:"previews"`
	DataDir  string                        `json:"data_dir"`
}

// ThreadModeParams updates an existing session's permission mode.
type ThreadModeParams struct {
	ThreadID       string                `json:"ThreadID"`
	PermissionMode domain.PermissionMode `json:"PermissionMode"`
}

// ThreadConfigParams updates an existing session's model, thinking effort, permission mode, and/or speed tier.
type ThreadConfigParams struct {
	ThreadID       string                 `json:"ThreadID"`
	Model          *string                `json:"Model,omitempty"`
	Effort         *domain.EffortLevel    `json:"Effort,omitempty"`
	PermissionMode *domain.PermissionMode `json:"PermissionMode,omitempty"`
	ServiceTier    *domain.ServiceTier    `json:"ServiceTier,omitempty"`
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
		known := false
		for _, k := range domain.KnownRuntimes {
			if k == id {
				known = true
				break
			}
		}
		if !known {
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
		clean.Runtimes[id] = cfg
	}
	return clean, nil
}

// PreviewRuntime builds a launch command preview for a runtime ID and config.
// Both the daemon and the desktop UI use this exact function so previews never
// drift from actual execution behavior.
func PreviewRuntime(runtimeID string, thread domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex":
		return (codex.Adapter{Executable: os.Getenv("AKIVLI_CODEX")}).Preview(thread, cfg)
	case "claude":
		return claude.Adapter(os.Getenv("AKIVLI_CLAUDE")).Preview(thread, cfg)
	case "agy":
		return agy.Adapter(os.Getenv("AKIVLI_AGY")).Preview(thread, cfg)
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
	previews := make(map[string]agent.LaunchPreview, len(domain.KnownRuntimes))
	for _, id := range domain.KnownRuntimes {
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

func (a *App) saveSettings(settings domain.RuntimeSettings) (SettingsState, error) {
	clean, err := ValidateRuntimeSettings(settings)
	if err != nil {
		return SettingsState{}, err
	}
	if err := SaveRuntimeSettings(a.dataDir, clean); err != nil {
		return SettingsState{}, err
	}
	a.settings = clean
	return a.settingsState(clean), nil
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
