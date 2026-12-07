package ui

import (
	"testing"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

// The Hooks tab shows the project hook import switch, project-native hooks with
// their source file, the scope of project-scoped managed hooks, and — when one
// agent is selected — the hooks its sessions actually receive and where each
// came from.
func TestSettingsHooksEnforcementAndActiveHooks(t *testing.T) {
	state := seedExtensionsDemoState(true)
	state.Hooks = append(state.Hooks,
		domain.HookItem{
			Key: "project-native-hook:project-claude:settings-local-json-pretooluse-1",
			Config: domain.HookConfig{
				ID: "settings-local-json-pretooluse-1", Name: "PreToolUse · .claude/settings.local.json",
				Event: domain.HookPreToolUse, Matcher: "Bash", Command: "./guard.sh",
				Mode: domain.HookModeNative, Origin: domain.OriginProjectClaude,
				SourcePath: "/repo/.claude/settings.local.json", Enabled: true, Runtimes: []string{"claude"},
			},
		},
		domain.HookItem{
			Key: "managed-hook:repo-stop",
			Config: domain.HookConfig{
				ID: "repo-stop", Name: "Repo stop", Event: domain.HookStop, Command: "./stop.sh",
				Origin: domain.OriginKephal, Enabled: true, ProjectPath: "/work/kephal",
			},
		},
	)
	sum := state.Summaries["claude"]
	sum.ActiveMCPs = []domain.ActiveMCP{{Key: "host-claude:context-mode", ID: "context-mode", Source: domain.HookSourceHost}}
	sum.ActiveHooks = []domain.ActiveHook{
		{Key: "managed-hook:safety-guard", Name: "Safety guard", Event: domain.HookPreToolUse, Source: domain.HookSourceKephal},
		{Key: "project-native-hook:x", Name: "PreToolUse · .claude/settings.local.json", Event: domain.HookPreToolUse, Source: domain.HookSourceProject, SourcePath: "/repo/.claude/settings.local.json"},
	}
	state.Summaries["claude"] = sum

	for _, lang := range []string{"en", "zh-Hans"} {
		s := demoDesktop()
		s.prefs.Language = lang
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.openSettings(6, "")
		s.ext = extUIState{loaded: true, subTab: 3, state: state}
		tt, view := newUITesterWithContext(s.view, 1280, 1400)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{
			s.tr("Hook enforcement"), s.tr("Honor project hook files"),
			"/repo/.claude/settings.local.json", "Project · Claude", "Project: kephal",
		} {
			if lang == "zh-Hans" && want == "Project · Claude" {
				want = "项目 · Claude"
			}
			if lang == "zh-Hans" && want == "Project: kephal" {
				want = "项目：kephal"
			}
			if !tt.HasText(want) {
				t.Fatalf("lang=%s missing %q, texts=%v", lang, want, tt.Texts())
			}
		}

		view.Post(func() {
			s.ext.agentFilterRT = "claude"
			s.bumpExt()
		})
		tt.Frame()
		for _, want := range []string{s.tr("Kephal managed"), s.tr("Project"), "context-mode", s.tr("Host CLI")} {
			if !tt.HasText(want) {
				t.Fatalf("lang=%s active hooks panel missing %q, texts=%v", lang, want, tt.Texts())
			}
		}
	}
}

// Host Import shows each candidate's state (Live / Imported / Not loaded with
// the reason), the global follow-live switch and per-item switches.
func TestHostImportLiveStates(t *testing.T) {
	state := seedExtensionsDemoState(true)
	state.HostHooks = []domain.HostHookCandidate{
		{Key: "host-claude:pretooluse-pretooluse-1", Config: domain.HookConfig{ID: "pretooluse-pretooluse-1", Event: domain.HookPreToolUse, Matcher: "Bash", Command: "rtk hook claude", Origin: domain.OriginHostClaude}, State: domain.HostStateLive},
		{Key: "host-claude:sessionstart-sessionstart-2", Config: domain.HookConfig{ID: "sessionstart-sessionstart-2", Event: domain.HookSessionStart, Command: "cache-heal.mjs", Origin: domain.OriginHostClaude}, State: domain.HostStateNotLoaded, StateNote: "Switched off"},
		{Key: "host-agy:guard", Config: domain.HookConfig{ID: "guard", Event: domain.HookPreToolUse, Command: "agy-guard", Origin: domain.OriginHostAGY}, Imported: true, State: domain.HostStateImported, StateNote: "Kephal copy is used"},
	}
	state.HostMCPs = []domain.HostMCPCandidate{
		{Key: "host-claude:context-mode", Config: domain.MCPServerConfig{ID: "context-mode", Transport: domain.MCPTransportStdio, Command: "bun", Origin: domain.OriginHostClaude}, State: domain.HostStateLive},
		{Key: "host-claude:trilium", Config: domain.MCPServerConfig{ID: "trilium", Transport: domain.MCPTransportStdio, Command: "trilium-mcp", Origin: domain.OriginHostClaude}, State: domain.HostStateNotLoaded, StateNote: "Switched off"},
	}
	for _, lang := range []string{"en", "zh-Hans"} {
		for _, tc := range []struct {
			hostTab int
			want    []string
		}{
			{3, []string{"rtk hook claude", "Live", "Not loaded", "Imported", "Switched off", "Kephal copy is used", "Follow host config live"}},
			{1, []string{"context-mode", "trilium", "Live", "Not loaded", "Switched off"}},
		} {
			s := demoDesktop()
			s.prefs.Language = lang
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = "light"
			s.openSettings(6, "")
			s.ext = extUIState{loaded: true, subTab: 4, hostTab: tc.hostTab, state: state}
			tt := ui.NewTester(s.view, 1280, 1400)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			for _, w := range tc.want {
				if w != "rtk hook claude" && w != "context-mode" && w != "trilium" {
					w = s.tr(w)
				}
				if !tt.HasText(w) {
					t.Fatalf("lang=%s hostTab=%d missing %q, texts=%v", lang, tc.hostTab, w, tt.Texts())
				}
			}
			if sw, ok := tt.AccessByRole(ui.RoleSwitch, s.tr("Follow host config live")); !ok || !sw.Checked || sw.Disabled {
				t.Fatalf("lang=%s hostTab=%d expected the enabled live follow switch, got %+v", lang, tc.hostTab, sw)
			}
		}
	}
}
