package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

func TestScriptPluginSettingsUIAndTopbarBadge(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.ext.loaded = true
	s.ext.subTab = 2 // Plugins tab
	s.ext.pluginBadgesLoaded = true
	s.ext.pluginBadges = []domain.PluginBadge{
		{PluginID: "pr-guardian", ID: "runs", Label: "PR Guardian", Value: "3", Tone: "accent", Command: "pr-guardian"},
	}
	s.ext.state = domain.ExtensionsState{
		Settings: domain.DefaultExtensionSettings(),
		Plugins: []domain.PluginItem{
			{
				Key:         "managed-plugin:pr-guardian",
				ID:          "pr-guardian",
				Name:        "PR Guardian",
				Version:     "0.1.0",
				Description: "Embedded moejs TypeScript plugin",
				Path:        "/tmp/pr-guardian",
				Format:      domain.PluginFormatScript,
				Origin:      domain.OriginKephal,
				Enabled:     true,
				Script: &domain.PluginScriptConfig{
					Entry:         "index.ts",
					TimeoutMs:     5000,
					MemoryLimitMB: 32,
					Permissions:   []string{"kv", "ui:toast", "ui:badge"},
				},
				ScriptCommands: []domain.PluginCommandSpec{
					{PluginID: "pr-guardian", Name: "pr-guardian", Title: "PR Guardian", Handler: "onCommand"},
				},
				ScriptTools: []domain.PluginToolSpec{
					{PluginID: "pr-guardian", Name: "pr_guardian_note", Handler: "onTool"},
				},
				HookEvents:   []domain.HookEvent{domain.HookPreToolUse},
				BadgeHandler: "getBadges",
			},
		},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
	tt.Frame()
	tt.Advance(240 * time.Millisecond)

	// 1. Verify topbar declarative plugin badge renders natively at 0 FPS idle.
	if _, ok := tt.Find("PR Guardian · 3"); !ok {
		t.Fatal("expected topbar to render declarative plugin badge 'PR Guardian · 3'")
	}
	if tt.FrameRequested() {
		t.Fatal("expected topbar with plugin badge to settle strictly to 0 FPS")
	}

	// 2. Open Settings -> Extensions -> Plugins tab and inspect script plugin controls.
	viewContext.Post(func() {
		s.ext.subTab = 2
		s.ext.pluginExpanded = map[string]bool{"managed-plugin:pr-guardian": true}
		s.bumpExt()
		s.openSettings(6, "")
	})
	tt.Frame()
	tt.Advance(240 * time.Millisecond)

	for _, want := range []string{"新建 JS/TS 插件", "moejs · JS/TS", "重载", "/pr-guardian", "plugin_pr_guardian_note"} {
		if _, ok := tt.Find(want); !ok {
			t.Fatalf("expected Settings -> Extensions -> Plugins to render %q", want)
		}
	}

	// 3. Click "新建 JS/TS 插件" to open creation drawer cleanly.
	if err := tt.Click("新建 JS/TS 插件"); err != nil {
		t.Fatalf("click 新建 JS/TS 插件: %v", err)
	}
	tt.Frame()
	tt.Advance(240 * time.Millisecond)
	if !s.ext.createScriptPluginOpen {
		t.Fatal("expected clicking 新建 JS/TS 插件 to open script plugin creation form")
	}
	if _, ok := tt.Find("创建插件"); !ok {
		t.Fatal("expected script plugin creation form to show 创建插件 button")
	}

	tt.Advance(4 * time.Second)
	if tt.FrameRequested() {
		t.Fatal("expected Extensions Plugins UI to settle strictly to 0 FPS")
	}
}
