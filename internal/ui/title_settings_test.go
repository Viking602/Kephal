package ui

import (
	"testing"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"

	"github.com/egoist/mygo/ui"
)

func seedTitlePickerProbes() map[string]agent.Info {
	return map[string]agent.Info{
		"codex": {
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro"},
			Models: []domain.ModelInfo{
				{ID: "gpt-5.3-codex", Name: "GPT-5.3 Codex", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
				{ID: "gpt-5-mini", Name: "GPT-5 Mini", Description: "Fast lightweight coding model"},
			},
		},
		"claude": {
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Max"},
			Models: []domain.ModelInfo{
				{ID: "claude-sonnet-4-5", Name: "Claude Sonnet 4.5", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortHigh}},
				{ID: "claude-haiku-4-5", Name: "Claude Haiku 4.5", Description: "Fast and compact"},
			},
		},
		"agy": {
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google"},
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
	tt.Wheel(ui.Point{X: 800, Y: 480}, 0, 520, false, 0)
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

	// Toggle auto-generate off -> persists in runtimeSettings & settingsDraft.
	toggleBtn, okToggle := tt.AccessByRole(ui.RoleSwitch, "自动生成会话标题")
	if !okToggle || !toggleBtn.Checked {
		t.Fatal("expected the auto-title switch to start enabled")
	}
	tt.ClickAt(ui.Point{X: toggleBtn.Bounds.X + toggleBtn.Bounds.W/2, Y: toggleBtn.Bounds.Y + toggleBtn.Bounds.H/2})
	tt.Frame()
	if s.runtimeSettings.TitleGenerator.IsEnabled() {
		t.Fatal("expected auto-generate session title to be disabled after toggle")
	}
	if !s.settingsDraft.TitleGenerator.Disabled {
		t.Fatal("expected settingsDraft.TitleGenerator to stay synced with runtimeSettings")
	}
	// Toggle back on.
	tt.ClickAt(ui.Point{X: toggleBtn.Bounds.X + toggleBtn.Bounds.W/2, Y: toggleBtn.Bounds.Y + toggleBtn.Bounds.H/2})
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

	// Switch left rail to AGY, then click Gemini 2.5 Flash -> selects & closes in one click.
	agyBtn, okAGY := tt.AccessByRole(ui.RoleButton, "AGY")
	if !okAGY {
		t.Fatal("missing AGY rail button in title model picker")
	}
	tt.ClickAt(ui.Point{X: agyBtn.Bounds.X + agyBtn.Bounds.W/2, Y: agyBtn.Bounds.Y + agyBtn.Bounds.H/2})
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
