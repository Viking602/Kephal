package ui

import (
	"os"
	"testing"
	"time"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"github.com/egoist/mygo/ui"
)

func seedTitlePickerProbes() map[string]agent.Info {
	return map[string]agent.Info{
		"codex": {
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "gpt-5.3-codex", Name: "GPT-5.3 Codex", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
				{ID: "gpt-5-mini", Name: "GPT-5 Mini", Description: "Fast lightweight coding model"},
			},
		},
		"claude": {
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "claude-sonnet-4-5", Name: "Claude Sonnet 4.5", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortHigh}},
				{ID: "claude-haiku-4-5", Name: "Claude Haiku 4.5", Description: "Fast and compact"},
			},
		},
		"agy": {
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "agy-orchestrator", Name: "AGY Orchestrator", Description: "Dual-model planner & executor"},
				{ID: "gemini-3-pro", Name: "Gemini 3 Pro", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortHigh}},
				{ID: "gemini-2.5-flash", Name: "Gemini 2.5 Flash", Description: "Low-latency fast summarization"},
			},
		},
	}
}

func TestTitleGeneratorSettingsAndModelPicker(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.probes = seedTitlePickerProbes()
	s.openSettings(0, "")

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	// Scroll Settings Tab 0 down so the "任务标题生成" card is fully in view.
	tt.Wheel(800, 480, 0, -320)
	tt.Frame()

	if !tt.HasText("任务标题生成") {
		t.Fatalf("expected '任务标题生成' section in Settings Tab 0, texts=%v", tt.Texts())
	}
	if !tt.HasText("自动生成会话标题") || !tt.HasText("标题生成模型") {
		t.Fatalf("expected title generation rows in Settings Tab 0, texts=%v", tt.Texts())
	}
	if !tt.HasText("自动选择轻量模型") {
		t.Fatalf("expected default auto trigger label '自动选择轻量模型', texts=%v", tt.Texts())
	}

	dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "title-settings-1-light-auto", tt)
	}

	// Toggle auto-generate off -> persists in runtimeSettings & settingsDraft.
	toggleBtn, okToggle := tt.AccessByRole(ui.RoleButton, "自动生成会话标题")
	if !okToggle {
		t.Fatal("missing auto-title toggle button")
	}
	tt.ClickAt(toggleBtn.Bounds.X+toggleBtn.Bounds.W/2, toggleBtn.Bounds.Y+toggleBtn.Bounds.H/2)
	tt.Frame()
	if s.runtimeSettings.TitleGenerator.IsEnabled() {
		t.Fatal("expected auto-generate session title to be disabled after toggle")
	}
	if !s.settingsDraft.TitleGenerator.Disabled {
		t.Fatal("expected settingsDraft.TitleGenerator to stay synced with runtimeSettings")
	}
	// Toggle back on.
	tt.ClickAt(toggleBtn.Bounds.X+toggleBtn.Bounds.W/2, toggleBtn.Bounds.Y+toggleBtn.Bounds.H/2)
	tt.Frame()
	if !s.runtimeSettings.TitleGenerator.IsEnabled() {
		t.Fatal("expected auto-generate session title to be re-enabled")
	}

	// Open the cross-agent ModelOnly picker.
	if err := tt.Click("自动选择轻量模型"); err != nil {
		t.Fatalf("click title model picker trigger: %v", err)
	}
	tt.Frame()
	tt.Advance(250 * time.Millisecond)

	if !s.settingsTitleModelPopOpen {
		t.Fatal("expected settingsTitleModelPopOpen to be true")
	}
	if tt.HasText("思考等级") {
		t.Fatal("expected ModelOnly title picker to omit Zone 3 '思考等级' deck")
	}
	if tt.HasText("AGY Orchestrator") {
		t.Fatal("expected ExcludeOrchestrator to hide AGY Orchestrator in title model picker")
	}
	if !tt.HasText("GPT-5 Mini") || !tt.HasText("Claude Haiku 4.5") || !tt.HasText("Gemini 2.5 Flash") {
		t.Fatalf("expected cross-agent models in title picker, texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "title-settings-2-light-picker", tt)
	}

	// Switch left rail to AGY, then click Gemini 2.5 Flash -> selects & closes in one click.
	agyBtn, okAGY := tt.AccessByRole(ui.RoleButton, "AGY")
	if !okAGY {
		t.Fatal("missing AGY rail button in title model picker")
	}
	tt.ClickAt(agyBtn.Bounds.X+agyBtn.Bounds.W/2, agyBtn.Bounds.Y+agyBtn.Bounds.H/2)
	tt.Frame()
	if err := tt.Click("Gemini 2.5 Flash"); err != nil {
		t.Fatalf("click Gemini 2.5 Flash: %v", err)
	}
	tt.Frame()
	if s.settingsTitleModelPopOpen {
		t.Fatal("expected ModelOnly picker to close immediately after selecting a model")
	}
	if s.runtimeSettings.TitleGenerator.Runtime != "agy" || s.runtimeSettings.TitleGenerator.Model != "gemini-2.5-flash" {
		t.Fatalf("unexpected TitleGenerator config: %+v", s.runtimeSettings.TitleGenerator)
	}
	if !tt.HasText("Gemini 2.5 Flash") || !tt.HasText("恢复自动选择") {
		t.Fatalf("expected selected model label and reset button, texts=%v", tt.Texts())
	}

	// Dark mode snapshot with selected model & reset pill visible.
	if dir != "" {
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "title-settings-3-dark-selected", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// Click reset button -> returns to Auto mode.
	if err := tt.Click("恢复自动选择"); err != nil {
		t.Fatalf("click 恢复自动选择: %v", err)
	}
	tt.Frame()
	if s.runtimeSettings.TitleGenerator.Runtime != "" || s.runtimeSettings.TitleGenerator.Model != "" {
		t.Fatalf("expected reset TitleGenerator to clear Runtime/Model, got %+v", s.runtimeSettings.TitleGenerator)
	}
	if !tt.HasText("自动选择轻量模型") {
		t.Fatalf("expected trigger to return to '自动选择轻量模型', texts=%v", tt.Texts())
	}
}

func TestThreadMenuRegenerateTitleItem(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	th := s.snapshot.Threads[0]

	items := s.threadMenuItems(th, "main", false)
	found := false
	for _, it := range items {
		if it.Key == "regen-title" {
			found = true
			if it.Label != "重新生成标题" || it.Disabled {
				t.Fatalf("unexpected regen-title menu item: %+v", it)
			}
		}
	}
	if !found {
		t.Fatalf("expected regen-title menu item in %+v", items)
	}

	s.titleGenInFlight = map[string]bool{th.ID: true}
	items = s.threadMenuItems(th, "main", false)
	for _, it := range items {
		if it.Key == "regen-title" {
			if it.Label != "正在生成标题…" || !it.Disabled {
				t.Fatalf("expected disabled generating item, got %+v", it)
			}
		}
	}
}

func TestSettingsUnifiedGlassDashboard(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.probes = seedHUDProbes(now)
	// Verify Claude Code with raw AuthMethod="none" never leaks literal "none" onto the card.
	claudeInfo := s.probes["claude"]
	claudeInfo.Quota = nil
	claudeInfo.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "none"}
	s.probes["claude"] = claudeInfo

	dir := os.Getenv("AKIVLI_GLASS_SETTINGS_DIR")

	tt := ui.NewTester(s.view, 1440, 920)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})

	// 1. Tab 4: Usage & Quota Dashboard (Light & Dark)
	s.openSettings(4, "")
	tt.Frame()
	if tt.HasText("none") {
		t.Fatalf("Claude Code card must NOT display raw auth method 'none', texts=%v", tt.Texts())
	}
	if !tt.HasText("用量与统计") || !tt.HasText("恢复周期日程") || !tt.HasText("刷新配额") {
		t.Fatalf("missing usage dashboard sections, texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "glass-1-usage-light", tt)
		// Hover over a Reset Schedule row to inspect the luminous glass hover treatment.
		if r, ok := tt.Find("Gemini 模型 · 周额度"); ok {
			tt.Move(r.X+r.W*0.5, r.Y+r.H*0.5)
			tt.Frame()
			saveSnapshot(t, dir, "glass-1b-usage-hover-light", tt)
			s.prefs.Appearance = "dark"
			tt.Frame()
			saveSnapshot(t, dir, "glass-2b-usage-hover-dark", tt)
			tt.Move(4, 4)
			tt.Frame()
		} else {
			s.prefs.Appearance = "dark"
			tt.Frame()
		}
		saveSnapshot(t, dir, "glass-2-usage-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 2. Tab 5: Projects Settings (Light & Dark)
	s.openProjectSettings(s.snapshot.Projects[0].ID)
	tt.Frame()
	if !tt.HasText("名称") || !tt.HasText("项目图标") || !tt.HasText("移除项目") {
		t.Fatalf("missing projects settings rows, texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "glass-3-projects-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "glass-4-projects-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 3. Tab 1: Agent Providers (Light)
	s.openSettings(1, "codex")
	tt.Frame()
	if dir != "" {
		saveSnapshot(t, dir, "glass-5-agents-light", tt)
	}
}
