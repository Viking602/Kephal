package ui

import (
	"fmt"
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
	state.Hooks = append(state.Hooks, domain.HookItem{
		Key: "user-hook:user-claude:rtk",
		Config: domain.HookConfig{
			ID: "rtk", Name: "PreToolUse · ~/.claude/settings.json", Event: domain.HookPreToolUse, Matcher: "Bash",
			Command: "rtk hook claude", Origin: domain.OriginUserClaude, Enabled: true, Runtimes: []string{"claude"},
			SourcePath: "/home/u/.claude/settings.json",
		},
	})
	state.SkippedUserItems = []domain.SkippedImport{{Kind: "plugin", Name: "missing@mkt", Reason: "enabled but not installed under ~/.claude/plugins"}}
	sum := state.Summaries["claude"]
	sum.ActiveMCPs = []domain.ActiveMCP{{Key: "user-mcp:user-claude:context-mode", ID: "context-mode", Source: domain.HookSourceUser}}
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
		tt := ui.NewTester(s.view, 1280, 1400)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{
			s.tr("Hook enforcement"), s.tr("Honor project hook files"),
			"/repo/.claude/settings.local.json", "Project · Claude", "Project: kephal",
			s.tr("Import user-level config"), "rtk hook claude", "/home/u/.claude/settings.json",
			fmt.Sprintf(s.tr("Not imported: %s %s (%s)"), "plugin", "missing@mkt", "enabled but not installed under ~/.claude/plugins"),
			fmt.Sprintf(s.tr("User · %s"), "Claude"),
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

		s.ext.agentFilterRT = "claude"
		tt = ui.NewTester(s.view, 1280, 1400)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{s.tr("Kephal managed"), s.tr("Project"), "context-mode", s.tr("User")} {
			if !tt.HasText(want) {
				t.Fatalf("lang=%s active hooks panel missing %q, texts=%v", lang, want, tt.Texts())
			}
		}
	}
}
