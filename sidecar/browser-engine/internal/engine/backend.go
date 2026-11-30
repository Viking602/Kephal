package engine

import (
	"fmt"
	"os"
	"strings"

	"vortex-browser-engine/internal/cef"
	"vortex-browser-engine/internal/output"
	"vortex-browser-engine/internal/wire"
)

// Backend is the unified 100% pure-Go (CGO_ENABLED=0) browser engine interface:
//   - CEFBackend (primary default whenever Spotify libcef 158 is present): calls
//     CEF 158 C-API directly via purego with real OSR on_paint -> 3-slot SHM and
//     in-process send_dev_tools_message CDP (zero CGO, zero Rust, zero headless mode).
//   - CDPBackend (fallback when libcef is not installed): drives external Chromium via CDP.
type Backend interface {
	Start() error
	Handle(clientID uint64, msg wire.HostMsg) (keepRunning bool)
	IsEmpty() bool
	HasAwakeTabs() bool
	WaitsForTexture() bool
	PollFrames()
	PumpWork()
	Close()
}

type Factory func(profileDir string, hub *output.Hub, wakePump func(delayMs int64)) Backend

// DefaultFactory selects pure-Go CEF 158 OSR whenever libcef is available (or
// VORTEX_BROWSER_BACKEND=cef), falling back to CDPBackend only if libcef is absent
// or VORTEX_BROWSER_BACKEND=cdp is explicitly requested.
func DefaultFactory(language string) Factory {
	return func(profileDir string, hub *output.Hub, wakePump func(int64)) Backend {
		pref := strings.ToLower(strings.TrimSpace(os.Getenv("VORTEX_BROWSER_BACKEND")))
		if pref == "cdp" {
			return NewCDPBackend(profileDir, hub, language)
		}
		if pref == "cef" || cef.HasLibrary(cef.ResolveCEFDir()) {
			return NewCEFBackend(profileDir, hub, wakePump, language)
		}
		return NewCDPBackend(profileDir, hub, language)
	}
}

func acceptLanguages(locale string) string {
	if base, _, ok := strings.Cut(locale, "-"); ok {
		return locale + "," + base
	}
	return locale
}

func localeOverride(locale string) map[string]any {
	return map[string]any{"locale": strings.ReplaceAll(locale, "-", "_")}
}

func pageCSSZoom(factor float64) map[string]any {
	return map[string]any{"expression": fmt.Sprintf(`(() => {
		const root = document.documentElement;
		if (!root) return;
		const marker = Symbol.for("kephal.browser.pageZoom");
		const previous = root[marker];
		const zoom = %g;
		if (zoom === 1) {
			if (!previous) return;
			if (previous.value) root.style.setProperty("zoom", previous.value, previous.priority);
			else root.style.removeProperty("zoom");
			delete root[marker];
			return;
		}
		root[marker] ??= {value: root.style.getPropertyValue("zoom"), priority: root.style.getPropertyPriority("zoom")};
		root.style.setProperty("zoom", zoom, "important");
	})()`, factor)}
}
