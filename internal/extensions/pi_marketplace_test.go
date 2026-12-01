package extensions

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"kephal/internal/domain"
)

func TestSearchPiMarketplaceAndCompatPrecheck(t *testing.T) {
	ClearPiMarketplaceCache()
	t.Cleanup(ClearPiMarketplaceCache)

	hits := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits++
		if r.URL.Path != "/-/v1/search" {
			http.NotFound(w, r)
			return
		}
		if !strings.Contains(r.URL.Query().Get("text"), "keywords:pi-package") {
			t.Errorf("expected keywords:pi-package in query text, got %q", r.URL.Query().Get("text"))
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"total": 40,
			"objects": [
				{
					"downloads": {"monthly": 1194562, "weekly": 250000},
					"updated": "2026-11-27T09:12:00Z",
					"package": {
						"name": "pi-web-access",
						"version": "0.48.0",
						"description": "Web search, URL fetching, GitHub repo cloning and PDF extraction",
						"keywords": ["pi-package", "web-search", "fetch"],
						"license": "MIT",
						"date": "2026-11-25T10:00:00Z",
						"publisher": {"username": "alice"},
						"links": {
							"npm": "https://www.npmjs.com/package/pi-web-access",
							"repository": "git+https://github.com/acme/pi-web-access.git"
						}
					}
				},
				{
					"downloads": {"monthly": 2451203, "weekly": 576053},
					"package": {
						"name": "pi-mcp-adapter",
						"version": "7.0.1",
						"description": "MCP (Model Context Protocol) adapter extension for Pi coding agent",
						"keywords": ["pi-package", "mcp"],
						"license": "MIT",
						"date": "2026-11-26T10:00:00Z",
						"publisher": {"username": "nico"}
					}
				},
				{
					"downloads": {"monthly": 159889, "weekly": 30000},
					"package": {
						"name": "pi-claude-bridge",
						"version": "0.13.1",
						"description": "Pi extension that uses Claude Code (via Agent SDK) as a model provider.",
						"keywords": ["pi-package", "claude-agent-sdk"],
						"license": "MIT",
						"date": "2026-11-20T10:00:00Z",
						"publisher": {"username": "bob"}
					}
				},
				{
					"downloads": {"monthly": 5400, "weekly": 1200},
					"package": {
						"name": "pi-theme-tokyo",
						"version": "1.0.0",
						"description": "Tokyo Night terminal color theme for Pi",
						"keywords": ["pi-package", "theme"],
						"license": "MIT",
						"date": "2026-11-18T10:00:00Z",
						"publisher": {"username": "carol"}
					}
				}
			]
		}`))
	}))
	defer srv.Close()

	prevBase := piRegistryBaseURL
	prevClient := piMarketHTTP
	piRegistryBaseURL = srv.URL
	piMarketHTTP = srv.Client()
	t.Cleanup(func() {
		piRegistryBaseURL = prevBase
		piMarketHTTP = prevClient
	})

	installed := []domain.ManagedPlugin{
		{ID: "pi-web-access", Name: "pi-web-access", Version: "0.47.0", Source: "npm:pi-web-access", Format: domain.PluginFormatPi, Enabled: true},
	}

	res, err := SearchPiMarketplace(context.Background(), PiMarketplaceSearchOptions{
		Sort:      "popular",
		Installed: installed,
	})
	if err != nil {
		t.Fatalf("SearchPiMarketplace failed: %v", err)
	}
	if res.Total != 40 || !res.HasMore || len(res.Packages) != 4 {
		t.Fatalf("unexpected search summary: total=%d hasMore=%v len=%d", res.Total, res.HasMore, len(res.Packages))
	}
	// Popular sort puts pi-mcp-adapter (2.45M) first.
	if res.Packages[0].Name != "pi-mcp-adapter" {
		t.Fatalf("expected popular sort first=pi-mcp-adapter, got %q", res.Packages[0].Name)
	}

	byName := map[string]domain.PiMarketplacePackage{}
	for _, p := range res.Packages {
		byName[p.Name] = p
	}
	if !byName["pi-web-access"].Installed || byName["pi-web-access"].InstalledVersion != "0.47.0" {
		t.Fatalf("expected pi-web-access marked installed v0.47.0, got %+v", byName["pi-web-access"])
	}
	if byName["pi-web-access"].Compat.Level != domain.PiCompatCompatible {
		t.Fatalf("expected pi-web-access compatible, got %+v", byName["pi-web-access"].Compat)
	}
	if byName["pi-mcp-adapter"].Compat.Level != domain.PiCompatPartial {
		t.Fatalf("expected pi-mcp-adapter partial (MCP overlap), got %+v", byName["pi-mcp-adapter"].Compat)
	}
	if byName["pi-claude-bridge"].Compat.Level != domain.PiCompatIncompatible || !byName["pi-claude-bridge"].Compat.HardBlocked {
		t.Fatalf("expected pi-claude-bridge hard-blocked incompatible, got %+v", byName["pi-claude-bridge"].Compat)
	}
	if byName["pi-theme-tokyo"].Compat.Level != domain.PiCompatIncompatible {
		t.Fatalf("expected pi-theme-tokyo incompatible (themes only), got %+v", byName["pi-theme-tokyo"].Compat)
	}
	if byName["pi-web-access"].RepositoryURL != "https://github.com/acme/pi-web-access" {
		t.Fatalf("expected cleaned github repo URL, got %q", byName["pi-web-access"].RepositoryURL)
	}

	// Second identical search hits cache.
	res2, err := SearchPiMarketplace(context.Background(), PiMarketplaceSearchOptions{Sort: "popular"})
	if err != nil || !res2.FromCache || hits != 1 {
		t.Fatalf("expected cache hit (fromCache=%v hits=%d err=%v)", res2.FromCache, hits, err)
	}
}

func TestCheckPiPluginCompatibilityPackumentGitHubAndLocal(t *testing.T) {
	ClearPiMarketplaceCache()
	t.Cleanup(ClearPiMarketplaceCache)

	regSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/@postman/postman-plugin/latest":
			_, _ = w.Write([]byte(`{
				"name": "@postman/postman-plugin",
				"version": "0.10.0",
				"description": "Postman API engineering skills and extension",
				"license": "Apache-2.0",
				"keywords": ["pi-package", "skills"],
				"engines": {"node": ">=20"},
				"pi": {"skills": ["./skills"], "extensions": ["./dist/ext.js"]},
				"dist": {"unpackedSize": 184320}
			}`))
		case "/pi-claude-bridge/latest":
			_, _ = w.Write([]byte(`{
				"name": "pi-claude-bridge",
				"version": "0.13.1",
				"description": "Claude Code provider bridge",
				"keywords": ["pi-package"],
				"dependencies": {"@anthropic-ai/claude-agent-sdk": "0.3.0"},
				"pi": {"extensions": ["./src/index.ts"]}
			}`))
		case "/pi-macos-only/latest":
			_, _ = w.Write([]byte(`{
				"name": "pi-macos-only",
				"version": "1.0.0",
				"description": "macOS helper",
				"keywords": ["pi-package"],
				"os": ["darwin"],
				"pi": {"extensions": ["./index.ts"]}
			}`))
		case "/pi-native-tui/latest":
			_, _ = w.Write([]byte(`{
				"name": "pi-native-tui",
				"version": "2.0.0",
				"description": "Native DB + statusline helper",
				"keywords": ["pi-package"],
				"scripts": {"postinstall": "node build.js"},
				"dependencies": {"better-sqlite3": "^11.0.0", "@mariozechner/pi-tui": "^1.0.0"},
				"pi": {"extensions": ["./index.js"], "themes": ["./themes/dark.json"]}
			}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer regSrv.Close()

	ghSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/acme/pi-gh-skills/HEAD/package.json" {
			_, _ = w.Write([]byte(`{
				"name": "pi-gh-skills",
				"version": "1.2.0",
				"description": "Clean GitHub skills bundle",
				"keywords": ["pi-package"],
				"pi": {"skills": ["./skills"]}
			}`))
			return
		}
		http.NotFound(w, r)
	}))
	defer ghSrv.Close()

	prevBase, prevGH, prevHTTP, prevOS := piRegistryBaseURL, piGitHubRawBase, piMarketHTTP, piHostOSOverride
	piRegistryBaseURL = regSrv.URL
	piGitHubRawBase = ghSrv.URL
	piMarketHTTP = regSrv.Client()
	piHostOSOverride = "win32"
	t.Cleanup(func() {
		piRegistryBaseURL = prevBase
		piGitHubRawBase = prevGH
		piMarketHTTP = prevHTTP
		piHostOSOverride = prevOS
	})

	// 1. Scoped npm package -> Compatible + skills/extensions capabilities
	chk1, err := CheckPiPluginCompatibility(context.Background(), "@postman/postman-plugin", "", nil)
	if err != nil {
		t.Fatalf("scoped npm compat check failed: %v", err)
	}
	if chk1.Source != "npm:@postman/postman-plugin" || chk1.Compat.Level != domain.PiCompatCompatible || !chk1.Compat.Inspected {
		t.Fatalf("unexpected @postman compat check: %+v", chk1)
	}
	if !slices.Contains(chk1.Compat.Capabilities, "skills") || !slices.Contains(chk1.Compat.Capabilities, "extensions") {
		t.Fatalf("expected skills+extensions capabilities, got %v", chk1.Compat.Capabilities)
	}

	// 2. Anthropic provider bridge -> HardBlocked Incompatible
	chk2, err := CheckPiPluginCompatibility(context.Background(), "npm:pi-claude-bridge", "", nil)
	if err != nil {
		t.Fatalf("pi-claude-bridge check failed: %v", err)
	}
	if chk2.Compat.Level != domain.PiCompatIncompatible || !chk2.Compat.HardBlocked {
		t.Fatalf("expected pi-claude-bridge hard blocked, got %+v", chk2.Compat)
	}

	// 3. OS mismatch (darwin on win32) -> HardBlocked Incompatible
	chk3, err := CheckPiPluginCompatibility(context.Background(), "npm:pi-macos-only", "", nil)
	if err != nil {
		t.Fatalf("pi-macos-only check failed: %v", err)
	}
	if chk3.Compat.Level != domain.PiCompatIncompatible || !chk3.Compat.HardBlocked {
		t.Fatalf("expected pi-macos-only hard blocked on win32, got %+v", chk3.Compat)
	}

	// 4. Postinstall + native addon + TUI dep + themes -> Partial with warnings
	chk4, err := CheckPiPluginCompatibility(context.Background(), "npm:pi-native-tui", "", nil)
	if err != nil {
		t.Fatalf("pi-native-tui check failed: %v", err)
	}
	if chk4.Compat.Level != domain.PiCompatPartial || chk4.Compat.HardBlocked || !chk4.Compat.HasPostinstall {
		t.Fatalf("expected pi-native-tui partial with postinstall, got %+v", chk4.Compat)
	}

	// 5. GitHub URL -> remote package.json inspection
	chk5, err := CheckPiPluginCompatibility(context.Background(), "git:github.com/acme/pi-gh-skills", "", nil)
	if err != nil {
		t.Fatalf("github check failed: %v", err)
	}
	if chk5.Name != "pi-gh-skills" || chk5.Compat.Level != domain.PiCompatCompatible || !chk5.Compat.Inspected {
		t.Fatalf("expected github package.json inspected compatible, got %+v", chk5)
	}

	// 6. Local JS/TS static API inspection
	tmp := t.TempDir()

	cleanExt := filepath.Join(tmp, "clean.ts")
	_ = os.WriteFile(cleanExt, []byte(`
export default function (pi) {
  pi.registerTool({ name: "hello", execute: async () => "ok" });
  pi.registerCommand("ping", { handler: async (_a, ctx) => ctx.ui.notify("pong", "info") });
  pi.on("tool_call", async (_e, ctx) => { await ctx.ui.confirm("Proceed?", "ok"); });
}
`), 0o600)
	upClean, ok := InspectPluginPath(cleanExt, domain.OriginVortex)
	if !ok || upClean.Item.PiCompat == nil || upClean.Item.PiCompat.Level != domain.PiCompatCompatible {
		t.Fatalf("expected clean local .ts compatible, got ok=%v compat=%+v", ok, upClean.Item.PiCompat)
	}
	for _, wantCap := range []string{"tools", "commands", "hooks", "dialogs", "notify"} {
		if !slices.Contains(upClean.Item.PiCompat.Capabilities, wantCap) {
			t.Fatalf("expected capability %q in %v", wantCap, upClean.Item.PiCompat.Capabilities)
		}
	}

	mixedExt := filepath.Join(tmp, "mixed.ts")
	_ = os.WriteFile(mixedExt, []byte(`
export default function (pi) {
  pi.registerTool({ name: "scan", execute: async () => "ok" });
  pi.on("session_start", (_e, ctx) => { ctx.ui.setStatus("scan", "ready"); });
}
`), 0o600)
	if rep := AnalyzeLocalPiPluginCompat(mixedExt); rep == nil || rep.Level != domain.PiCompatPartial {
		t.Fatalf("expected mixed tool+setStatus extension partial, got %+v", rep)
	}

	customOnlyExt := filepath.Join(tmp, "tui-only.ts")
	_ = os.WriteFile(customOnlyExt, []byte(`
export default function (pi) {
  export function openOverlay(ctx) { return ctx.ui.custom((tui) => tui); }
}
`), 0o600)
	if rep := AnalyzeLocalPiPluginCompat(customOnlyExt); rep == nil || rep.Level != domain.PiCompatIncompatible {
		t.Fatalf("expected custom-TUI-only extension incompatible, got %+v", rep)
	}

	anthExt := filepath.Join(tmp, "anth-provider.ts")
	_ = os.WriteFile(anthExt, []byte(`
export default function (pi) {
  pi.registerProvider("anthropic-custom", { baseUrl: "https://api.anthropic.com" });
}
`), 0o600)
	if rep := AnalyzeLocalPiPluginCompat(anthExt); rep == nil || rep.Level != domain.PiCompatIncompatible || !rep.HardBlocked {
		t.Fatalf("expected anthropic provider extension hard-blocked, got %+v", rep)
	}
}
