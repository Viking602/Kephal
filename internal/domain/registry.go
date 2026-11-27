package domain

import (
	"slices"
	"strings"
	"sync"
)

// RuntimeCapabilities declares optional features supported by an agent runtime.
type RuntimeCapabilities struct {
	SpeedTiers   bool `json:"speed_tiers,omitempty"`
	MidTurnSteer bool `json:"mid_turn_steer,omitempty"`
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
			},
		},
		{
			ID:       "claude",
			Name:     "Claude Code",
			Short:    "Claude",
			BrandHue: huePtr(18),
			LogoSlug: "claude",
		},
		{
			ID:       "agy",
			Name:     "AGY",
			Short:    "AGY",
			BrandHue: huePtr(228),
			LogoSlug: "antigravity",
			Capabilities: RuntimeCapabilities{
				MidTurnSteer: true,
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
		if d.BrandHue != nil {
			h := *d.BrandHue
			d.BrandHue = &h
		}
		out[i] = d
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
			if d.BrandHue != nil {
				h := *d.BrandHue
				d.BrandHue = &h
			}
			return d, true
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
	if desc.BrandHue != nil {
		desc.BrandHue = huePtr(*desc.BrandHue)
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
