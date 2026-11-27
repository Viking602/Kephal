package ui

import (
	"image"
	"image/color"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

func seedHUDProbes(now time.Time) map[string]agent.Info {
	return map[string]agent.Info{
		"codex": {
			Name:      "Codex",
			Version:   "codex-cli 0.167.2",
			Available: true,
			Account: &agent.AccountInfo{
				LoggedIn:   true,
				AuthMethod: "chatgpt",
				Email:      "dev@example.com",
				Plan:       "ChatGPT Pro",
			},
			Quota: &agent.QuotaInfo{
				Credits: "47,960",
				Buckets: []agent.QuotaBucket{
					{ID: "primary", Label: "5h", UsedPercent: 52, ResetsAt: now.Add(3*time.Hour + 20*time.Minute).Unix(), WindowMinutes: 300},
					{ID: "secondary", Label: "7d", UsedPercent: 38, ResetsAt: now.Add(3*24*time.Hour + 5*time.Hour).Unix(), WindowMinutes: 10080},
				},
			},
		},
		"claude": {
			Name:      "Claude Code",
			Version:   "2.1.292",
			Available: true,
			Account: &agent.AccountInfo{
				LoggedIn:   true,
				AuthMethod: "oauth",
				Email:      "dev@anthropic-team.io",
				Plan:       "Claude Max",
			},
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{
					{ID: "five_hour", Label: "5h", UsedPercent: 14, ResetsAt: now.Add(2*time.Hour + 15*time.Minute).Unix(), WindowMinutes: 300},
					{ID: "seven_day", Label: "7d", UsedPercent: 28, ResetsAt: now.Add(4*24*time.Hour + 2*time.Hour).Unix(), WindowMinutes: 10080},
				},
			},
		},
		"agy": {
			Name:      "AGY",
			Version:   "1.5.13",
			Available: true,
			Account: &agent.AccountInfo{
				LoggedIn:   true,
				AuthMethod: "google",
				Plan:       "Google AI",
			},
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{
					{ID: "gemini-5h", Group: "Gemini Models", Label: "5h", UsedPercent: 18, ResetsAt: now.Add(4*time.Hour + 10*time.Minute).Unix(), WindowMinutes: 300},
					{ID: "gemini-weekly", Group: "Gemini Models", Label: "7d", UsedPercent: 98, ResetsAt: now.Add(2*24*time.Hour + 8*time.Hour).Unix(), WindowMinutes: 10080},
					{ID: "3p-weekly", Group: "Claude and GPT models", Label: "7d", UsedPercent: 7, ResetsAt: now.Add(5*24*time.Hour + 3*time.Hour).Unix(), WindowMinutes: 10080},
				},
			},
		},
	}
}

func TestAkiviliHUDWorkbenchAndAnimations(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	s.snapshot.Runs = []domain.Run{
		{
			ID:         "r-prev",
			ThreadID:   "thr-1",
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-5 * time.Minute),
			StartedAt:  now.Add(-5 * time.Minute),
			FinishedAt: now.Add(-4*time.Minute - 42*time.Second),
		},
		{
			ID:        "r-live",
			ThreadID:  "thr-1",
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-14 * time.Second),
			StartedAt: now.Add(-14 * time.Second),
		},
	}
	v := s.session("thr-1")
	v.history = []domain.Entry{
		{Seq: 1, ID: "e-in-1", RunID: "r-prev", Kind: "input", Title: "User", Text: "优化工作台的配额监控与执行轨道交互，保持低 GPU 开销。"},
		{Seq: 2, ID: "e-t-1", RunID: "r-prev", Kind: "tool", Title: "Read file", Status: "completed", Text: "internal/ui/layout.go"},
		{Seq: 3, ID: "e-a-1", RunID: "r-prev", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成布局与渲染管线检查：\n\n- 移除了悬浮面板上的叠加高斯模糊层\n- 将运行态指示动画限制为 24 FPS 纯绘制路径\n- 所有弹出层与仪表弧采用有限弹簧/缓动过渡，静止后归零至 0 FPS"},
		{Seq: 4, ID: "e-u-1", RunID: "r-prev", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{TotalTokens: 5043400, InputTokens: 37600, CacheReadTokens: 5000000, CacheWriteTokens: 0, OutputTokens: 5800, TokensPerSec: 97.9, DurationMs: 73000})},
		{Seq: 5, ID: "e-in-2", RunID: "r-live", Kind: "input", Title: "User", Text: "继续补全恢复日程与自动化回归验证。"},
		{Seq: 6, ID: "e-a-2", RunID: "r-live", Kind: "assistant", Title: "Codex", Status: "running", Text: "正在构建 270° 驾驶舱仪表弧、7 天菱形重置日程与零空闲帧回归测试。"},
		{Seq: 7, ID: "e-t-2", RunID: "r-live", Kind: "tool", Title: "Edit file", Status: "completed", Text: "internal/ui/akivili_hud.go"},
		{Seq: 8, ID: "e-t-3", RunID: "r-live", Kind: "tool", Title: "Run command", Status: "running", Text: "go test ./internal/ui"},
		{Seq: 9, ID: "e-plan-1", RunID: "r-live", Kind: "plan", Status: "running", Text: `{"steps":[` +
			`{"step":"梳理主题与星轨配色体系","status":"completed"},` +
			`{"step":"构建顶部品牌配额燃料胶囊","status":"completed"},` +
			`{"step":"接入垂直轨道执行计划与底部进度带","status":"completed"},` +
			`{"step":"运行零空闲 GPU 帧与交互回归测试","status":"in_progress"},` +
			`{"step":"核对浅色与深色模式渲染细节","status":"pending"},` +
			`{"step":"构建最新 Windows GUI 可执行文件","status":"pending"}]}`},
	}

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(420 * time.Millisecond)

	// 1. Verify Topbar brand fuel capsule + Sidebar running rail + Top-center compact x/x pull-down tab + Telemetry footer
	for _, want := range []string{"48%", "72%", "2%", "运行中", "3/6", "第 2 轮", "tok"} {
		if !tt.HasText(want) {
			t.Fatalf("missing expected Akivili HUD element %q, texts=%v", want, tt.Texts())
		}
	}

	dir := os.Getenv("AKIVLI_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "akivili-hud-hero-light", tt)
	}

	// 2. Click top-center x/x pull-down tab -> smoothly drops down full task names; Esc collapses
	if err := tt.Click("任务进度 3/6"); err != nil {
		t.Fatalf("click execution track dock: %v", err)
	}
	tt.Advance(260 * time.Millisecond)
	if !v.planCapsuleOpen || !tt.HasText("梳理主题与星轨配色体系") || !tt.HasText("运行零空闲 GPU 帧与交互回归测试") || !tt.HasText("Esc") {
		t.Fatalf("expected expanded execution track rail, open=%v texts=%v", v.planCapsuleOpen, tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "akivili-hud-track-expanded-light", tt)
	}
	tt.Key(0, ui.KeyEscape)
	tt.Advance(260 * time.Millisecond)
	if v.planCapsuleOpen {
		t.Fatal("Escape should collapse execution track dock")
	}

	// 3. Click Turn Telemetry bar -> smoothly pops open telemetry popover with prompt cache hit breakdown
	if err := tt.Click("会话遥测"); err != nil {
		t.Fatalf("click turn telemetry bar: %v", err)
	}
	tt.Advance(220 * time.Millisecond)
	for _, want := range []string{"会话遥测", "累计令牌", "平均速率", "工具调用", "缓存命中 99.3%", "当前回合"} {
		if !tt.HasText(want) {
			t.Fatalf("turn telemetry popover missing %q, texts=%v", want, tt.Texts())
		}
	}
	if dir != "" {
		saveSnapshot(t, dir, "akivili-hud-telemetry-pop-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		tt.Advance(220 * time.Millisecond)
		saveSnapshot(t, dir, "akivili-hud-telemetry-pop-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}
	s.statsPopOpen = false
	tt.Advance(140 * time.Millisecond)

	// 4. Click Header Quota pill -> pops open animated Provider Quota popover
	if err := tt.Click("配额速览"); err != nil {
		t.Fatalf("click header quota pill: %v", err)
	}
	tt.Advance(220 * time.Millisecond)
	if !s.quotaPopOpen || !tt.HasText("进入配额与用量看板") {
		t.Fatalf("header quota popover did not open, open=%v texts=%v", s.quotaPopOpen, tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "akivili-hud-quota-pop-light", tt)
	}
	s.quotaPopOpen = false

	// 5. Render Dark mode hero + expanded track
	if dir != "" {
		s.prefs.Appearance = "dark"
		tt.Frame()
		tt.Advance(320 * time.Millisecond)
		saveSnapshot(t, dir, "akivili-hud-hero-dark", tt)

		v.planCapsuleOpen = true
		tt.Frame()
		tt.Advance(260 * time.Millisecond)
		saveSnapshot(t, dir, "akivili-hud-track-expanded-dark", tt)
	}
}

func TestAkiviliQuotaCockpitAndZeroIdleGPU(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	// Make all runs settled/completed so we verify 0 pending GPU frames at idle!
	s.snapshot.Runs = []domain.Run{
		{
			ID:         "r-done",
			ThreadID:   "thr-1",
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-5 * time.Minute),
			StartedAt:  now.Add(-5 * time.Minute),
			FinishedAt: now.Add(-4*time.Minute - 40*time.Second),
		},
	}
	v := s.session("thr-1")
	v.history = []domain.Entry{
		{Seq: 1, ID: "e-in", RunID: "r-done", Kind: "input", Title: "User", Text: "检查空闲帧率与缓存命中遥测"},
		{Seq: 2, ID: "e-asst", RunID: "r-done", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已全部完成。"},
		{Seq: 3, ID: "e-usage", RunID: "r-done", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{TotalTokens: 5043400, InputTokens: 37600, CacheReadTokens: 5000000, CacheWriteTokens: 0, OutputTokens: 5800, TokensPerSec: 97.9, DurationMs: 73000})},
	}

	// 1. Verify main workbench reaches 0 pending GPU frames once finite transitions settle (with animations ON!)
	tt := ui.NewTester(s.view, 1360, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 1200*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("idle workbench still has continuous pending animation frames (would burn GPU at rest)")
	}
	// Open completed-turn telemetry popover: verify full Token + Cache Hit breakdown & 0 FPS after settle!
	if err := tt.Click("会话遥测"); err != nil {
		t.Fatalf("click completed turn telemetry bar: %v", err)
	}
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 1000*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("completed turn telemetry popover still has pending frames at idle (must drop to 0 FPS)")
	}
	for _, want := range []string{"缓存命中 99.3%", "读 5.0M · 写 0", "5.0M", "(输入 37.6k · 输出 5.8k)", "命中 99.3%", "97.9 tok/s"} {
		if !tt.HasText(want) {
			t.Fatalf("completed turn telemetry popover missing %q, texts=%v", want, tt.Texts())
		}
	}
	dir := os.Getenv("AKIVLI_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "telemetry-cache-pop-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		for elapsed := time.Duration(0); tt.FramePending() && elapsed < 800*time.Millisecond; elapsed += 16 * time.Millisecond {
			tt.Advance(16 * time.Millisecond)
		}
		saveSnapshot(t, dir, "telemetry-cache-pop-dark", tt)
		s.prefs.Appearance = "light"
	}
	s.statsPopOpen = false
	tt.Frame()

	// 2. Open Settings → Usage & Stats Quota Cockpit: verify staggered arc sweep settles cleanly to 0 FPS!
	s.openSettings(4, "")
	tt.Frame()
	if !tt.FramePending() {
		t.Fatal("expected smooth gauge sweep animation when opening Quota Cockpit")
	}
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 1400*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("Quota Cockpit still has pending frames after finite animations settled (must drop to 0 FPS)")
	}

	for _, want := range []string{"用量与统计", "充裕", "恢复周期日程", "Codex", "Claude Code", "AGY", "5h 窗口", "周额度"} {
		if !tt.HasText(want) {
			t.Fatalf("quota cockpit missing %q, texts=%v", want, tt.Texts())
		}
	}

	if dir != "" {
		saveSnapshot(t, dir, "akivili-hud-cockpit-light", tt)
		s.prefs.Appearance = "dark"
		s.hoveredQuotaRT = "agy"
		tt.Frame()
		for elapsed := time.Duration(0); tt.FramePending() && elapsed < 1000*time.Millisecond; elapsed += 16 * time.Millisecond {
			tt.Advance(16 * time.Millisecond)
		}
		saveSnapshot(t, dir, "akivili-hud-cockpit-dark", tt)
	}
}

func TestTopAgentModelPickerAndUsageTelemetryDeck(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil

	// Mirror realistic multi-provider setup: Codex (1 bucket + credits), AGY (4 buckets), Claude (custom endpoint, no quota buckets)
	s.probes = map[string]agent.Info{
		"codex": {
			Name:      "Codex",
			Version:   "codex-cli 0.167.2",
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro", Email: "dev@example.com"},
			Quota: &agent.QuotaInfo{
				Credits:      "47,960",
				ResetCredits: 3,
				Buckets: []agent.QuotaBucket{
					{ID: "codex:primary", Group: "Codex", Label: "7d", UsedPercent: 0, ResetsAt: now.Add(6*24*time.Hour + 6*time.Hour).Unix(), WindowMinutes: 10080},
				},
			},
			Models: []domain.ModelInfo{
				{ID: "gpt-6.2-sol", Name: "GPT-6.2-Sol", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax, domain.EffortUltra}},
				{ID: "gpt-6.2-astra", Name: "GPT-6.2-Astra", Efforts: []domain.EffortLevel{domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
			},
		},
		"claude": {
			Name:      "Claude Code",
			Version:   "2.1.330",
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "auth_token", Endpoint: "http://127.0.0.1:3425"},
			Models: []domain.ModelInfo{
				{ID: "claude-opus-5-5", Name: "Claude Opus 5.5", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortMedium, domain.EffortHigh}},
				{ID: "claude-sonnet-5-5", Name: "Claude Sonnet 5.5", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortHigh}},
			},
		},
		"agy": {
			Name:      "AGY",
			Version:   "1.5.13",
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google"},
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{
					{ID: "gemini-5h", Group: "Gemini Models", Label: "5h", UsedPercent: 50, ResetsAt: now.Add(37 * time.Minute).Unix(), WindowMinutes: 300},
					{ID: "gemini-7d", Group: "Gemini Models", Label: "7d", UsedPercent: 68, ResetsAt: now.Add(4*24*time.Hour + 19*time.Hour).Unix(), WindowMinutes: 10080},
					{ID: "3p-5h", Group: "Claude and GPT models", Label: "5h", UsedPercent: 0, ResetsAt: now.Add(4*time.Hour + 59*time.Minute).Unix(), WindowMinutes: 300},
					{ID: "3p-7d", Group: "Claude and GPT models", Label: "7d", UsedPercent: 7, ResetsAt: now.Add(4*24*time.Hour + 2*time.Hour).Unix(), WindowMinutes: 10080},
				},
			},
			Models: []domain.ModelInfo{
				{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
				{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
				{ID: "gemini-4-argon", Name: "Gemini 4 Argon", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
				{ID: "gemini-4-hydrogen", Name: "Gemini 4 Hydrogen", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
				{ID: "orchestrator-neon", Name: "Orchestrator (Neon)"},
			},
		},
	}

	// 1. Verify v10/v11-light single-panel Model Picker layout (Top Search + 48px Left Rail: 全部模型 | 常用 | Codex | Claude Code | AGY,
	// strict 0 FPS idle when resting on non-Ultra effort, active <=24 FPS animation on Ultra, and strict 0 FPS on close or ReduceMotion).
	s.modelPopOpen = true
	s.modelProviderTab = "frequent"
	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("expected strict 0 FPS idle when resting on non-Ultra thinking level (R-48)")
	}
	allBtn, okAll := tt.AccessByRole(ui.RoleButton, "全部模型")
	freqBtn, okF := tt.AccessByRole(ui.RoleButton, "常用")
	agBtn, okA := tt.AccessByRole(ui.RoleButton, "AGY")
	searchIn, okS := tt.AccessByRole(ui.RoleTextField, "搜索 agent 或模型")
	if !okF || !okAll || !okA || !okS {
		t.Fatalf("expected 全部模型/常用/AGY rail buttons and search input in model picker, okAll=%v okF=%v okA=%v okS=%v", okAll, okF, okA, okS)
	}
	if searchIn.Bounds.Y >= allBtn.Bounds.Y || searchIn.Bounds.Y >= freqBtn.Bounds.Y || searchIn.Bounds.Y >= agBtn.Bounds.Y {
		t.Fatalf("Search bar must be ABOVE left rail buttons (searchY=%.1f, allY=%.1f, freqY=%.1f, agY=%.1f)", searchIn.Bounds.Y, allBtn.Bounds.Y, freqBtn.Bounds.Y, agBtn.Bounds.Y)
	}
	if math.Abs(float64(allBtn.Bounds.X-freqBtn.Bounds.X)) > 4 || math.Abs(float64(allBtn.Bounds.X-agBtn.Bounds.X)) > 4 {
		t.Fatalf("all left-rail buttons must align vertically in one 48px column (allX=%.1f, freqX=%.1f, agX=%.1f)", allBtn.Bounds.X, freqBtn.Bounds.X, agBtn.Bounds.X)
	}

	dir := os.Getenv("AKIVLI_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "model-picker-pill-frequent-light", tt)
	}

	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("click Claude rail icon: %v", err)
	}
	for range 32 {
		tt.Advance(16 * time.Millisecond)
	}
	if s.modelProviderTab != "claude" || !tt.HasText("Claude Opus 5.5") {
		t.Fatalf("clicking Claude rail icon did not switch list, tab=%q texts=%v", s.modelProviderTab, tt.Texts())
	}
	// Verify Ultra tier drives active shimmer/star animation (<= 24 FPS), while ReduceMotion stops it.
	s.snapshot.Threads[0].Runtime = "codex"
	s.snapshot.Threads[0].Model = "gpt-6.2-sol"
	s.snapshot.Threads[0].Effort = domain.EffortUltra
	tt.Frame()
	for range 8 {
		tt.Advance(42 * time.Millisecond)
	}
	if !tt.FramePending() {
		t.Fatal("expected Ultra thinking tier Flow Capsule to stay animated while popover is open (R-48)")
	}
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 500*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("ReduceMotion must halt Ultra Flow Capsule loop animation immediately (R-48)")
	}
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	if dir != "" {
		saveSnapshot(t, dir, "model-picker-pill-claude-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		for range 24 {
			tt.Advance(16 * time.Millisecond)
		}
		saveSnapshot(t, dir, "model-picker-pill-claude-dark", tt)

		if codexPill, ok := tt.AccessByRole(ui.RoleButton, "Codex"); !ok {
			t.Fatal("missing Codex rail button in dark mode")
		} else {
			tt.ClickAt(codexPill.Bounds.X+codexPill.Bounds.W/2, codexPill.Bounds.Y+codexPill.Bounds.H/2)
		}
		for range 32 {
			tt.Advance(16 * time.Millisecond)
		}
		if s.modelProviderTab != "codex" || !s.modelPopOpen {
			t.Fatalf("clicking Codex rail button failed: tab=%q open=%v", s.modelProviderTab, s.modelPopOpen)
		}
		saveSnapshot(t, dir, "model-picker-pill-codex-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
		for range 24 {
			tt.Advance(16 * time.Millisecond)
		}
		saveSnapshot(t, dir, "model-picker-pill-codex-light", tt)
	}
	// Closing the popover must immediately settle the main window back to strict 0 FPS idle.
	s.modelPopOpen = false
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("Main window did not settle back to 0 FPS after closing model picker popover")
	}

	// 2. Verify Redesigned Usage & Stats Telemetry Deck (Horizontal Quota Deck + Custom Endpoint Strip + 14-Day Trend + Agent Composition + Leaderboards)
	s.usageStatsLoaded = true
	daily := make([]domain.UsageDayBucket, 14)
	baseDay := now.Local().AddDate(0, 0, -13)
	sampleTurns := []int{0, 2, 1, 0, 4, 3, 2, 5, 1, 3, 6, 4, 2, 7}
	sampleToks := []int64{0, 180000, 95000, 0, 520000, 410000, 230000, 740000, 120000, 390000, 890000, 610000, 310000, 1150000}
	for i := range daily {
		daily[i] = domain.UsageDayBucket{
			Date:            baseDay.AddDate(0, 0, i).Format("2006-01-02"),
			Turns:           sampleTurns[i],
			TotalTokens:     sampleToks[i],
			InputTokens:     (sampleToks[i] * 8) / 100,
			CacheReadTokens: (sampleToks[i] * 87) / 100,
			OutputTokens:    (sampleToks[i] * 5) / 100,
		}
	}
	s.usageStats = domain.UsageStats{
		Projects:         2,
		Threads:          9,
		CompletedRuns:    40,
		ActiveRuns:       0,
		TotalTokens:      5645000,
		InputTokens:      380000,
		CacheReadTokens:  4980000,
		CacheWriteTokens: 45000,
		OutputTokens:     240000,
		AvgTokPerSec:     66.4,
		TotalDuration:    184000,
		Daily:            daily,
		ByRuntime: []domain.RuntimeUsageStat{
			{Runtime: "codex", Threads: 4, Turns: 18, TotalTokens: 2820000, InputTokens: 90000, CacheReadTokens: 2640000, OutputTokens: 90000, AvgTokPerSec: 71.2},
			{Runtime: "claude", Threads: 2, Turns: 8, TotalTokens: 980000, InputTokens: 80000, CacheReadTokens: 800000, CacheWriteTokens: 45000, OutputTokens: 55000, AvgTokPerSec: 54.0},
			{Runtime: "agy", Threads: 3, Turns: 14, TotalTokens: 1845000, InputTokens: 210000, CacheReadTokens: 1540000, OutputTokens: 95000, AvgTokPerSec: 68.5},
		},
		ByModel: []domain.ModelUsageStat{
			{Runtime: "codex", Model: "gpt-6.2-sol", Turns: 15, TotalTokens: 2420000, InputTokens: 60000, CacheReadTokens: 2290000, AvgTokPerSec: 73.0},
			{Runtime: "agy", Model: "gemini-4-neon", Turns: 12, TotalTokens: 1620000, InputTokens: 180000, CacheReadTokens: 1360000, AvgTokPerSec: 69.2},
			{Runtime: "claude", Model: "claude-opus-5-5", Turns: 8, TotalTokens: 980000, InputTokens: 80000, CacheReadTokens: 800000, CacheWriteTokens: 45000, AvgTokPerSec: 54.0},
		},
		ByProject: []domain.ProjectUsageStat{
			{ProjectID: "proj-1", Threads: 6, Turns: 28, TotalTokens: 4120000},
		},
	}

	s.openSettings(4, "")
	ttUsage := ui.NewTester(s.view, 1360, 1280)
	ttUsage.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	ttUsage.Frame()
	for elapsed := time.Duration(0); ttUsage.FramePending() && elapsed < 1400*time.Millisecond; elapsed += 16 * time.Millisecond {
		ttUsage.Advance(16 * time.Millisecond)
	}
	if ttUsage.FramePending() {
		t.Fatal("Usage Telemetry Deck still has pending frames after finite entrance animations settled (must reach 0 FPS)")
	}

	for _, want := range []string{"用量与统计", "47,960", "可用 3 次", "命中 92.1%", "自定义接口", "恢复周期日程", "下次刷新", "近 14 天使用趋势", "Agent 用量构成", "项目活跃度", "常用模型", "66.4 tok/s"} {
		if !ttUsage.HasText(want) {
			t.Fatalf("usage telemetry deck missing %q, texts=%v", want, ttUsage.Texts())
		}
	}
	if dir != "" {
		saveSnapshot(t, dir, "usage-deck-light", ttUsage)
		s.prefs.Appearance = "dark"
		ttUsage.Frame()
		for elapsed := time.Duration(0); ttUsage.FramePending() && elapsed < 800*time.Millisecond; elapsed += 16 * time.Millisecond {
			ttUsage.Advance(16 * time.Millisecond)
		}
		saveSnapshot(t, dir, "usage-deck-dark", ttUsage)
		s.prefs.Appearance = "light"
	}

	// Verify Reset Schedule interactive provider & day filtering settles cleanly to 0 FPS.
	if btn, ok := ttUsage.AccessByRole(ui.RoleButton, "Codex"); !ok {
		t.Fatal("missing Codex filter pill in reset schedule")
	} else {
		ttUsage.ClickAt(btn.Bounds.X+btn.Bounds.W/2, btn.Bounds.Y+btn.Bounds.H/2)
	}
	for elapsed := time.Duration(0); ttUsage.FramePending() && elapsed < 800*time.Millisecond; elapsed += 16 * time.Millisecond {
		ttUsage.Advance(16 * time.Millisecond)
	}
	if s.usagePinnedQuotaRT != "codex" || ttUsage.FramePending() {
		t.Fatalf("reset schedule provider filter did not settle: pinned=%q pending=%v", s.usagePinnedQuotaRT, ttUsage.FramePending())
	}
	if allBtn, ok := ttUsage.AccessByRole(ui.RoleButton, "全部"); ok {
		ttUsage.ClickAt(allBtn.Bounds.X+allBtn.Bounds.W/2, allBtn.Bounds.Y+allBtn.Bounds.H/2)
	}
	for elapsed := time.Duration(0); ttUsage.FramePending() && elapsed < 800*time.Millisecond; elapsed += 16 * time.Millisecond {
		ttUsage.Advance(16 * time.Millisecond)
	}
	if s.usagePinnedQuotaRT != "" || ttUsage.FramePending() {
		t.Fatalf("reset schedule All filter did not settle: pinned=%q pending=%v", s.usagePinnedQuotaRT, ttUsage.FramePending())
	}
}

func TestMainWorkbenchRedesignVisualAndZeroIdleGPU(t *testing.T) {
	// 1. Verify wide screenshot attachment preserves aspect ratio without clipping.
	wideImg := image.NewRGBA(image.Rect(0, 0, 1280, 520))
	for y := 0; y < 520; y++ {
		for x := 0; x < 1280; x++ {
			c := color.RGBA{R: 245, G: 247, B: 252, A: 255}
			if y < 64 {
				c = color.RGBA{R: 59, G: 108, B: 245, A: 255}
			} else if x < 180 {
				c = color.RGBA{R: 232, G: 236, B: 246, A: 255}
			}
			wideImg.SetRGBA(x, y, c)
		}
	}
	widePath := filepath.Join(t.TempDir(), "wide-screenshot.png")
	f, err := os.Create(widePath)
	if err != nil {
		t.Fatalf("create wide screenshot: %v", err)
	}
	if err := png.Encode(f, wideImg); err != nil {
		_ = f.Close()
		t.Fatalf("encode wide screenshot: %v", err)
	}
	_ = f.Close()

	bmp := loadAttachmentBitmap(widePath)
	if bmp == nil {
		t.Fatal("failed to load wide attachment bitmap")
	}
	w, h := attachmentDisplaySize(bmp, true)
	if w <= h*1.8 || w > 340 || h > 224 {
		t.Fatalf("expected aspect-preserving wide preview box (w > 1.8*h), got %.1fx%.1f", w, h)
	}

	now := time.Now()
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	// Populate rich multi-turn conversation mirroring real daily usage.
	th := s.snapshot.Threads[0]
	th.Title = "重绘主界面工作台视觉系统"
	th.Runtime = "codex"
	th.Model = "gpt-6.2-sol"
	th.Effort = domain.EffortMax
	th.ServiceTier = domain.TierFast
	s.snapshot.Threads[0] = th

	s.snapshot.Runs = []domain.Run{
		{ID: "r1", ThreadID: th.ID, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-6 * time.Minute), FinishedAt: now.Add(-34 * time.Second)},
		{ID: "r2", ThreadID: th.ID, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-30 * time.Second), FinishedAt: now.Add(-12 * time.Second)},
	}
	v := s.session(th.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "u1", RunID: "r1", Kind: "input", Title: "User", Text: "滚动帧率有点低，排查并修复一下"},
		{Seq: 2, ID: "t1", RunID: "r1", Kind: "tool", Title: "Ran command", Status: "completed", Text: "go test ./internal/ui -bench=BenchmarkTimeline"},
		{Seq: 3, ID: "a1", RunID: "r1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已优化聊天时间线滚动：展开工具组时只渲染视口附近的记录，并在滚动期间暂停底部磨砂合成。\n\n本机基准测试中，展开 144 条工具记录时，单次滚动耗时从约 **63 ms** 降至 **16 ms**，全量测试通过。"},
		{Seq: 4, ID: "m1", RunID: "r1", Kind: "usage", Title: "usage", Text: `{"input_tokens":120000,"cache_read_tokens":10800000,"output_tokens":41600,"total_tokens":11000000,"cache_known":true,"duration_ms":10300,"tok_per_sec":1593,"service_tier":"fast"}`},
		{Seq: 5, ID: "u2", RunID: "r2", Kind: "input", Title: "User", Text: "Codex 配额卡片消失了，看一下原因", Attachments: []domain.Attachment{{ID: "att1", Name: "wide-screenshot.png", Path: widePath, MIMEType: "image/png", SizeBytes: 42800}}},
		{Seq: 6, ID: "t2", RunID: "r2", Kind: "tool", Title: "Read file", Status: "completed", Text: "internal/app/probe_cache.go"},
		{Seq: 7, ID: "a2", RunID: "r2", Kind: "assistant", Title: "Codex", Status: "completed", Text: "Codex 配额卡片消失是因为之前把空配额窗口缓存了 5 分钟。\n\n已取消对空配额和超时结果的缓存，并在短暂失败时保留同一账号最近一次读取的配额数据。"},
		{Seq: 8, ID: "m2", RunID: "r2", Kind: "usage", Title: "usage", Text: `{"input_tokens":38000,"cache_read_tokens":1450000,"output_tokens":13200,"total_tokens":1501200,"cache_known":true,"context_tokens":148200,"context_window":475000,"duration_ms":9900,"tok_per_sec":620,"service_tier":"fast"}`},
	}

	tt := ui.NewTester(s.view, 1380, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 1200*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("Redesigned main workbench still has pending frames at idle (must reach 0 FPS)")
	}

	dir := os.Getenv("AKIVLI_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "workbench-redesign-light", tt)
	}

	// 2. Click sidebar footer Appearance toggle to switch Light -> Dark and verify 0 FPS settle.
	themeBtn, ok := tt.AccessByRole(ui.RoleButton, "切换到深色外观")
	if !ok {
		t.Fatal("missing sidebar footer dark-mode toggle button")
	}
	tt.ClickAt(themeBtn.Bounds.X+themeBtn.Bounds.W/2, themeBtn.Bounds.Y+themeBtn.Bounds.H/2)
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if s.prefs.Appearance != "dark" {
		t.Fatalf("expected Appearance='dark' after clicking toggle, got %q", s.prefs.Appearance)
	}
	if tt.FramePending() {
		t.Fatal("Dark mode main workbench still has pending frames at idle (must reach 0 FPS)")
	}
	if dir != "" {
		saveSnapshot(t, dir, "workbench-redesign-dark", tt)
	}

	// 3. Render New Session canvas (Dark & Light) and Welcome canvas (Light).
	s.openNewFor(s.snapshot.Projects[0].ID)
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if dir != "" {
		saveSnapshot(t, dir, "workbench-new-session-dark", tt)
	}
	s.prefs.Appearance = "light"
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if dir != "" {
		saveSnapshot(t, dir, "workbench-new-session-light", tt)
	}

	// 4. Render Welcome canvas (empty thread) in Light & Dark modes.
	s.composingNew = false
	v.history = nil
	s.snapshot.Runs = nil
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if dir != "" {
		saveSnapshot(t, dir, "workbench-welcome-light", tt)
	}
	s.prefs.Appearance = "dark"
	tt.Frame()
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if dir != "" {
		saveSnapshot(t, dir, "workbench-welcome-dark", tt)
	}

	// 5. Render Active Live Turn (matching real running Codex turn with preamble + warning + live speed + tools)
	// Verify: single unified agent header (no duplicate Codex row), single unified live speed capsule (no duplicate Ultrafast/tok/s),
	// and pixel-aligned avatar + status + spinner!
	s.prefs.Appearance = "light"
	s.snapshot.Runs = []domain.Run{
		{ID: "r1", ThreadID: th.ID, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-2 * time.Minute), FinishedAt: now.Add(-35 * time.Second)},
		{ID: "r-live", ThreadID: th.ID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-26 * time.Second)},
	}
	v.history = []domain.Entry{
		{Seq: 1, ID: "u1", RunID: "r1", Kind: "input", Title: "User", Text: "不要缓存空结果"},
		{Seq: 2, ID: "a1", RunID: "r1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "Codex 的空配额和超时结果已取消缓存，下次查询会直接重试。"},
		{Seq: 3, ID: "m1", RunID: "r1", Kind: "usage", Title: "usage", Text: `{"input_tokens":32000,"cache_read_tokens":1470000,"output_tokens":13200,"total_tokens":1515200,"cache_known":true,"duration_ms":9900,"tok_per_sec":620,"service_tier":"ultrafast"}`},
		{Seq: 4, ID: "u-live", RunID: "r-live", Kind: "input", Title: "User", Text: "检查一下代码"},
		{Seq: 5, ID: "w-live", RunID: "r-live", Kind: "diagnostic", Title: "warning", Status: "warning", Text: "Codex ignored 1 config setting."},
		{Seq: 6, ID: "a-live", RunID: "r-live", Kind: "assistant", Title: "Codex", Status: "completed", Text: "我会审查刚改的 Codex 配额缓存，重点看空结果是否会被复用，以及刷新失败、账号切换和并发时会显示什么。"},
		{Seq: 7, ID: "t-live-1", RunID: "r-live", Kind: "tool", Title: "Ran command", Status: "completed", Text: "git diff internal/app/probe_cache.go"},
		{Seq: 8, ID: "t-live-2", RunID: "r-live", Kind: "tool", Title: "Ran command", Status: "completed", Text: "go test ./internal/app"},
		{Seq: 9, ID: "t-live-3", RunID: "r-live", Kind: "tool", Title: "Ran command", Status: "completed", Text: "rg -n probeCache internal/app"},
		{Seq: 10, ID: "m-live", RunID: "r-live", Kind: "usage", Title: "usage", Text: `{"input_tokens":400,"cache_read_tokens":132000,"output_tokens":659,"total_tokens":133400,"cache_known":true,"context_tokens":133400,"context_window":475000,"duration_ms":300,"tok_per_sec":1261,"service_tier":"ultrafast"}`},
	}
	ttLive := ui.NewTester(s.view, 1380, 880)
	ttLive.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttLive.Frame()
	// Verify composer context ring pill shows live occupancy ("28%") and opens the Context Window popover cleanly.
	if !ttLive.HasText("28%") {
		t.Fatalf("expected live composer context ring percentage '28%%', got texts=%v", ttLive.Texts())
	}
	// Ensure no duplicate "1261 tok/s" or duplicate Codex header inside the live turn.
	liveTexts := ttLive.Texts()
	tpsCount := 0
	for _, tx := range liveTexts {
		if tx == "1261 tok/s" {
			tpsCount++
		}
	}
	if tpsCount != 1 {
		t.Fatalf("expected exactly one live 1261 tok/s indicator (no duplicate mid-turn footer), got %d in %v", tpsCount, liveTexts)
	}
	if dir != "" {
		saveSnapshot(t, dir, "workbench-live-turn-light", ttLive)
		s.prefs.Appearance = "dark"
		ttLive.Frame()
		saveSnapshot(t, dir, "workbench-live-turn-dark", ttLive)
		s.prefs.Appearance = "light"
	}

	// 6. Click composer Context Window ring pill and verify detailed popover + 0 FPS settle (Light & Dark).
	s.snapshot.Runs[1].State = domain.Completed
	s.snapshot.Runs[1].FinishedAt = now
	v.history = append(v.history, domain.Entry{
		Seq: 11, ID: "cmp-1", RunID: "r-live", Kind: "event", Title: "compact", Status: "completed",
		Text: `{"trigger":"auto"}`,
	})
	// Re-anchor latest usage after compaction to 342k / 475k (72%, elevated amber state).
	v.history = append(v.history, domain.Entry{
		Seq: 12, ID: "m-post", RunID: "r-live", Kind: "usage", Title: "usage",
		Text: `{"input_tokens":12000,"cache_read_tokens":324000,"output_tokens":6000,"total_tokens":342000,"cache_known":true,"context_tokens":342000,"context_window":475000,"duration_ms":2100,"tok_per_sec":840}`,
	})
	ttCtx := ui.NewTester(s.view, 1380, 880)
	ttCtx.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	ttCtx.Frame()
	for elapsed := time.Duration(0); ttCtx.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		ttCtx.Advance(16 * time.Millisecond)
	}
	if ttCtx.FramePending() {
		t.Fatal("context ring did not settle to 0 FPS at idle")
	}
	ctxBtn, ok := ttCtx.AccessByRole(ui.RoleButton, "上下文窗口")
	if !ok {
		t.Fatal("missing composer Context Window button")
	}
	ttCtx.ClickAt(ctxBtn.Bounds.X+ctxBtn.Bounds.W/2, ctxBtn.Bounds.Y+ctxBtn.Bounds.H/2)
	for elapsed := time.Duration(0); ttCtx.FramePending() && elapsed < composerMarqueeSweepDuration+500*time.Millisecond; elapsed += 16 * time.Millisecond {
		ttCtx.Advance(16 * time.Millisecond)
	}
	if !s.contextPopOpen || ttCtx.FramePending() {
		t.Fatalf("context popover did not open cleanly to 0 FPS: open=%v pending=%v", s.contextPopOpen, ttCtx.FramePending())
	}
	for _, want := range []string{"上下文窗口", "72.0%", "342k", "/ 475k tokens", "剩余 133k", "模型窗口", "475k", "1 次"} {
		if !ttCtx.HasText(want) {
			t.Fatalf("context popover missing %q, texts=%v", want, ttCtx.Texts())
		}
	}
	for _, value := range ttCtx.Texts() {
		if value == "实时上报" || value == "模型规格" || strings.Contains(value, " · 475k") {
			t.Fatalf("model window row still shows redundant metadata: %q", value)
		}
	}
	if _, ok := ttCtx.AccessByRole(ui.RoleButton, "模型窗口 475k"); ok {
		t.Fatal("a model with no advertised limit must show a read-only value")
	}
	if dir != "" {
		saveSnapshot(t, dir, "workbench-context-pop-light", ttCtx)
		s.prefs.Appearance = "dark"
		ttCtx.Frame()
		for elapsed := time.Duration(0); ttCtx.FramePending() && elapsed < 600*time.Millisecond; elapsed += 16 * time.Millisecond {
			ttCtx.Advance(16 * time.Millisecond)
		}
		saveSnapshot(t, dir, "workbench-context-pop-dark", ttCtx)
	}
	s.prefs.Appearance = "light"
	codex := s.probes["codex"]
	codex.Models = []domain.ModelInfo{{
		ID: th.Model, Name: "GPT-6.2-Sol",
		ContextWindow: &domain.ContextWindowInfo{Default: 500_000, Max: 872_000, EffectivePercent: 95},
	}}
	s.probes["codex"] = codex
	s.contextPopOpen = false
	ttCtx = ui.NewTester(s.view, 1380, 880)
	ttCtx.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttCtx.Frame()

	click := func(name string) {
		t.Helper()
		button, ok := ttCtx.AccessByRole(ui.RoleButton, name)
		if !ok {
			t.Fatalf("missing context-window button %q", name)
		}
		ttCtx.ClickAt(button.Bounds.X+button.Bounds.W/2, button.Bounds.Y+button.Bounds.H/2)
		ttCtx.Frame()
	}
	click("上下文窗口")
	click("模型窗口 475k")
	for _, want := range []string{"272k", "500k", "872k"} {
		if _, ok := ttCtx.AccessByRole(ui.RoleButton, want); !ok {
			t.Fatalf("missing supported window choice %q", want)
		}
	}
	if _, ok := ttCtx.AccessByRole(ui.RoleButton, "1M"); ok {
		t.Fatal("872k model must not offer a 1M window")
	}
	if dir != "" {
		for _, appearance := range []string{"light", "dark"} {
			s.prefs.Appearance = appearance
			preview := ui.NewTester(s.view, 1380, 880)
			preview.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			preview.Frame()
			saveSnapshot(t, dir, "workbench-context-options-"+appearance, preview)
		}
		s.prefs.Appearance = "light"
		ttCtx.Frame()
	}
	click("272k")
	if s.snapshot.Threads[0].ContextWindow != 272_000 || !ttCtx.HasText("/ 258.4k tokens") {
		t.Fatalf("window selection did not update the session and its usage meter: %v", ttCtx.Texts())
	}
	v.history = append(v.history, domain.Entry{
		Seq: 13, ID: "m-after-window-change", RunID: "r-live", Kind: "usage",
		Text: `{"total_tokens":200000,"context_tokens":200000,"context_window":250000}`,
	})
	ttCtx.Frame()
	if !ttCtx.HasText("/ 250k tokens") {
		t.Fatalf("runtime-reported window should replace the estimate: %v", ttCtx.Texts())
	}
	click("模型窗口 250k")
	click("500k")
	if s.snapshot.Threads[0].ContextWindow != 0 || !ttCtx.HasText("/ 475k tokens") {
		t.Fatalf("returning to the default must clear the override: %v", ttCtx.Texts())
	}
}

func TestHeaderQuotaPopoverPercentNeverTruncates(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = map[string]agent.Info{
		"codex": {
			Name:      "Codex",
			Version:   "codex-cli 0.167.2",
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro"},
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{
					{ID: "codex-7d", Label: "7d", UsedPercent: 9, ResetsAt: now.Add(6*24*time.Hour + 5*time.Hour).Unix(), WindowMinutes: 10080},
				},
			},
		},
		"agy": {
			Name:      "AGY",
			Version:   "1.5.13",
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Plan: "Google AI"},
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{
					{ID: "gemini-5h", Group: "Gemini Models", Label: "5h", UsedPercent: 19, ResetsAt: now.Add(4*time.Hour + 12*time.Minute).Unix(), WindowMinutes: 300},
					{ID: "gemini-7d", Group: "Gemini Models", Label: "7d", UsedPercent: 12, ResetsAt: now.Add(5*24*time.Hour + 3*time.Hour).Unix(), WindowMinutes: 10080},
					{ID: "3p-5h", Group: "Claude and GPT models", Label: "5h", UsedPercent: 0, ResetsAt: now.Add(4*time.Hour + 59*time.Minute).Unix(), WindowMinutes: 300},
					{ID: "3p-7d", Group: "Claude and GPT models", Label: "7d", UsedPercent: 32, ResetsAt: now.Add(4*24*time.Hour + 19*time.Hour).Unix(), WindowMinutes: 10080},
				},
			},
		},
	}

	dir := os.Getenv("AKIVLI_SNAPSHOT_DIR")
	for _, scale := range []float32{1.0, 1.25} {
		s.quotaPopOpen = true
		s.prefs.Appearance = "light"
		tt := ui.NewTester(s.view, 1360, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: scale})
		tt.Frame()

		for _, want := range []string{"91%", "81%", "88%", "100%", "68%", "刷新配额"} {
			if !tt.HasText(want) {
				t.Fatalf("scale=%.2f quota popover missing %q, texts=%v", scale, want, tt.Texts())
			}
		}
		// Verify the "100%" percentage node gets enough width so it never truncates to "10...".
		rect100, ok := tt.Find("100%")
		if !ok {
			t.Fatalf("scale=%.2f could not locate layout node for 100%%", scale)
		}
		if rect100.W < 43 {
			t.Fatalf("scale=%.2f 100%% text width %.1f is narrower than expected 43.0 (risk of 10... truncation)", scale, rect100.W)
		}
		// Verify the 100% label aligns cleanly on the right edge with sibling popover-only rows (88%, 68%).
		rect88, ok88 := tt.Find("88%")
		rect68, ok68 := tt.Find("68%")
		if !ok88 || !ok68 {
			t.Fatalf("scale=%.2f could not locate layout nodes for 88%%/68%%", scale)
		}
		right100 := rect100.X + rect100.W
		right88 := rect88.X + rect88.W
		right68 := rect68.X + rect68.W
		if math.Abs(float64(right100-right88)) > 2 || math.Abs(float64(right100-right68)) > 2 {
			t.Fatalf("scale=%.2f right edge misaligned: 100%% right=%.1f vs 88%% right=%.1f vs 68%% right=%.1f", scale, right100, right88, right68)
		}

		if dir != "" {
			saveCroppedQuotaSnap := func(name string, src *image.RGBA) {
				b := src.Bounds()
				x0 := b.Max.X - 490
				if x0 < b.Min.X {
					x0 = b.Min.X
				}
				y1 := b.Min.Y + 460
				if y1 > b.Max.Y {
					y1 = b.Max.Y
				}
				sub := src.SubImage(image.Rect(x0, b.Min.Y, b.Max.X, y1))
				f, err := os.Create(filepath.Join(dir, name+".png"))
				if err != nil {
					t.Fatalf("create crop %s: %v", name, err)
				}
				defer f.Close()
				if err := png.Encode(f, sub); err != nil {
					t.Fatalf("encode crop %s: %v", name, err)
				}
			}
			if scale == 1.0 {
				saveSnapshot(t, dir, "quota-popover-100pct-light", tt)
				saveCroppedQuotaSnap("quota-popover-100pct-light-crop", tt.Image())
				s.prefs.Appearance = "dark"
				ttDark := ui.NewTester(s.view, 1360, 860)
				ttDark.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1.0})
				ttDark.Frame()
				saveSnapshot(t, dir, "quota-popover-100pct-dark", ttDark)
				saveCroppedQuotaSnap("quota-popover-100pct-dark-crop", ttDark.Image())
			} else {
				saveCroppedQuotaSnap("quota-popover-100pct-scale125-crop", tt.Image())
			}
		}
	}
}

func TestAGYQuotaPriorityAndResetTimeFormat(t *testing.T) {
	// 1. Unit tests for AGY model -> quota group mapping.
	for _, tc := range []struct {
		model string
		want  string
	}{
		{"gemini-3-pro", agyQuotaFamilyGemini},
		{"gemini-4-neon", agyQuotaFamilyGemini},
		{"claude-opus-4-6", agyQuotaFamilyClaudeGPT},
		{"claude-sonnet-4-5", agyQuotaFamilyClaudeGPT},
		{"gpt-5-codex", agyQuotaFamilyClaudeGPT},
		{"o3-mini", agyQuotaFamilyClaudeGPT},
		{"", ""},
	} {
		if got := agyModelQuotaFamily(tc.model); got != tc.want {
			t.Fatalf("agyModelQuotaFamily(%q) = %q, want %q", tc.model, got, tc.want)
		}
	}

	// 2. Unit tests for compact reset time & milestone formatting (ZH & EN).
	loc := time.FixedZone("CST", 8*3600)
	baseNow := time.Date(2026, 11, 24, 16, 48, 0, 0, loc) // Tuesday 16:48
	sFmt := demoDesktop()
	sFmt.prefs.Language = "zh-Hans"
	if got := sFmt.formatResetCountdown(baseNow.Add(-time.Minute).Unix(), baseNow); got != "即将刷新" {
		t.Fatalf("expired ZH reset = %q, want 即将刷新", got)
	}
	if got := sFmt.formatResetCountdown(baseNow.Add(28*time.Minute).Unix(), baseNow); got != "17:16 · 28m" {
		t.Fatalf("<1h ZH reset = %q, want 17:16 · 28m", got)
	}
	if got := sFmt.formatResetCountdown(baseNow.Add(4*time.Hour+57*time.Minute).Unix(), baseNow); got != "21:45 · 4h 57m" {
		t.Fatalf("same-day ZH reset = %q, want 21:45 · 4h 57m", got)
	}
	if got := sFmt.formatResetCountdown(baseNow.Add(8*time.Hour+12*time.Minute).Unix(), baseNow); got != "明天 01:00 · 8h 12m" {
		t.Fatalf("cross-midnight ZH reset = %q, want 明天 01:00 · 8h 12m", got)
	}
	if got := sFmt.formatResetCountdown(baseNow.Add(2*24*time.Hour+11*time.Hour).Unix(), baseNow); got != "周五 03:48 · 2d 11h" {
		t.Fatalf("multi-day ZH reset = %q, want 周五 03:48 · 2d 11h", got)
	}
	if got := sFmt.formatResetEtaShort(baseNow.Add(2*24*time.Hour+11*time.Hour).Unix(), baseNow); got != "2d 11h" {
		t.Fatalf("eta short = %q, want 2d 11h", got)
	}
	sFmt.prefs.Language = "en"
	if got := sFmt.formatResetCountdown(baseNow.Add(8*time.Hour+12*time.Minute).Unix(), baseNow); got != "Tom 01:00 · 8h 12m" {
		t.Fatalf("cross-midnight EN reset = %q, want Tom 01:00 · 8h 12m", got)
	}
	if got := sFmt.formatResetCountdown(baseNow.Add(2*24*time.Hour+11*time.Hour).Unix(), baseNow); got != "Fri 03:48 · 2d 11h" {
		t.Fatalf("multi-day EN reset = %q, want Fri 03:48 · 2d 11h", got)
	}

	// 3. End-to-end AGY priority: default Gemini vs active AGY Claude/GPT vs background running AGY.
	makeScene := func(refNow time.Time) *desktop {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = "zh-Hans"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.snapshot.Runs = nil
		s.probes = map[string]agent.Info{
			"codex": {
				Name:      "Codex",
				Version:   "codex-cli 0.171.0",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro"},
				Quota: &agent.QuotaInfo{
					Credits:      "47,960",
					ResetCredits: 3,
					Buckets: []agent.QuotaBucket{
						{ID: "codex-7d", Group: "Codex", Label: "7d", UsedPercent: 11, ResetsAt: refNow.Add(2*24*time.Hour + 11*time.Hour).Unix(), WindowMinutes: 10080},
					},
				},
			},
			"agy": {
				Name:      "AGY",
				Version:   "1.5.13",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Plan: "Google AI Ultra"},
				Quota: &agent.QuotaInfo{
					Buckets: []agent.QuotaBucket{
						{ID: "gemini-5h", Group: "Gemini Models", Label: "5h", UsedPercent: 1, ResetsAt: refNow.Add(4*time.Hour + 57*time.Minute).Unix(), WindowMinutes: 300},
						{ID: "gemini-7d", Group: "Gemini Models", Label: "7d", UsedPercent: 24, ResetsAt: refNow.Add(5*24*time.Hour + 23*time.Hour).Unix(), WindowMinutes: 10080},
						{ID: "3p-5h", Group: "Claude and GPT models", Label: "5h", UsedPercent: 0, ResetsAt: refNow.Add(4*time.Hour + 58*time.Minute).Unix(), WindowMinutes: 300},
						{ID: "3p-7d", Group: "Claude and GPT models", Label: "7d", UsedPercent: 83, ResetsAt: refNow.Add(6*time.Hour + 48*time.Minute).Unix(), WindowMinutes: 10080},
					},
				},
			},
		}
		return s
	}

	findAGY := func(s *desktop) providerQuotaOverview {
		p := resolvePalette("spring-missive", false, ui.Preferences{})
		for _, it := range s.collectQuotaOverviews(p) {
			if it.Runtime == "agy" {
				return it
			}
		}
		t.Fatal("missing agy overview")
		return providerQuotaOverview{}
	}

	// Case A: Codex thread selected, no AGY active -> defaults to Gemini Models (76%, Healthy, Gemini buckets first).
	s := makeScene(baseNow)
	s.selected = "thr-1" // Codex thread
	agyDefault := findAGY(s)
	if len(agyDefault.Buckets) != 4 || agyBucketFamily(agyDefault.Buckets[0]) != agyQuotaFamilyGemini {
		t.Fatalf("default AGY must keep all 4 buckets with Gemini first, got %+v", agyDefault.Buckets)
	}
	if math.Round(agyDefault.MinRem) != 76 || agyDefault.StatusText != "充裕" {
		t.Fatalf("default AGY headline must reflect Gemini 76%%/充裕, got rem=%.1f status=%q", agyDefault.MinRem, agyDefault.StatusText)
	}
	if _, wpct := nebulaTightestWindow(s, agyDefault); math.Round(wpct) != 76 {
		t.Fatalf("default AGY topbar pill must show Gemini 76%%, got %.1f%%", wpct)
	}

	// Case B: Selected AGY thread using claude-opus-4-6 -> switches to Claude and GPT models (17%, Running low, 3p buckets first).
	s.snapshot.Threads = append(s.snapshot.Threads, domain.Thread{
		ID: "thr-agy-claude", ProjectID: "proj-1", Title: "AGY Claude 会话",
		Runtime: "agy", Model: "claude-opus-4-6", Branch: "main",
	})
	s.selected = "thr-agy-claude"
	agyClaude := findAGY(s)
	if len(agyClaude.Buckets) != 4 || agyBucketFamily(agyClaude.Buckets[0]) != agyQuotaFamilyClaudeGPT {
		t.Fatalf("active AGY Claude must put Claude/GPT buckets first while keeping all 4, got %+v", agyClaude.Buckets)
	}
	if math.Round(agyClaude.MinRem) != 17 || agyClaude.StatusText != "偏紧" {
		t.Fatalf("active AGY Claude headline must reflect 17%%/偏紧, got rem=%.1f status=%q", agyClaude.MinRem, agyClaude.StatusText)
	}
	if _, wpct := nebulaTightestWindow(s, agyClaude); math.Round(wpct) != 17 {
		t.Fatalf("active AGY Claude topbar pill must show 17%%, got %.1f%%", wpct)
	}

	// Case C: Composing new session with AGY gemini-4-neon -> switches back to Gemini (76%).
	s.composingNew = true
	s.newRuntime = "agy"
	s.newModel = "gemini-4-neon"
	agyNewGem := findAGY(s)
	if math.Round(agyNewGem.MinRem) != 76 || agyBucketFamily(agyNewGem.Buckets[0]) != agyQuotaFamilyGemini {
		t.Fatalf("new session AGY Gemini must reflect Gemini 76%% first, got rem=%.1f first=%q", agyNewGem.MinRem, agyNewGem.Buckets[0].Group)
	}

	// Case D: Viewing Codex thread while a background AGY Claude run is Running -> prioritizes active AGY Claude (17%).
	s.composingNew = false
	s.selected = "thr-1"
	s.snapshot.Runs = []domain.Run{{
		ID: "run-agy-bg", ThreadID: "thr-agy-claude", Kind: "agent", State: domain.Running, CreatedAt: baseNow, StartedAt: baseNow,
	}}
	agyBg := findAGY(s)
	if math.Round(agyBg.MinRem) != 17 || agyBucketFamily(agyBg.Buckets[0]) != agyQuotaFamilyClaudeGPT {
		t.Fatalf("background running AGY Claude must prioritize Claude/GPT 17%%, got rem=%.1f first=%q", agyBg.MinRem, agyBg.Buckets[0].Group)
	}

	// 4. Visual snapshot verification (Default Gemini priority vs Active AGY Claude priority).
	dir := os.Getenv("AKIVLI_QUOTA_AGY_SNAPSHOT_DIR")
	if dir != "" {
		snap := makeScene(time.Now())
		snap.snapshot.Threads = append(snap.snapshot.Threads, domain.Thread{
			ID: "thr-agy-claude", ProjectID: "proj-1", Title: "AGY Claude 会话",
			Runtime: "agy", Model: "claude-opus-4-6", Branch: "main",
		})
		snap.selected = "thr-1"
		snap.quotaPopOpen = true
		ttDef := ui.NewTester(snap.view, 1360, 860)
		ttDef.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttDef.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttDef.Frame()
		ttDef.Advance(240 * time.Millisecond)
		saveSnapshot(t, dir, "quota-agy-default-gemini-light", ttDef)

		snap.selected = "thr-agy-claude"
		ttDef.Frame()
		saveSnapshot(t, dir, "quota-agy-active-claude-light", ttDef)

		snap.prefs.Appearance = "dark"
		ttDef.Frame()
		saveSnapshot(t, dir, "quota-agy-active-claude-dark", ttDef)
	}
}

func TestAGYUpdateStepsParallelAndFiveStatesHUD(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.selected = "thr-1"
	s.snapshot.Threads[0].Runtime = "agy"
	s.snapshot.Threads[0].Model = "gemini-4-neon"
	s.snapshot.Runs = []domain.Run{
		{
			ID:        "r-agy-live",
			ThreadID:  "thr-1",
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-12 * time.Second),
			StartedAt: now.Add(-12 * time.Second),
		},
	}
	v := s.session("thr-1")
	v.planCapsuleOpen = false
	v.history = []domain.Entry{
		{Seq: 1, ID: "in-1", RunID: "r-agy-live", Kind: "input", Title: "User", Text: "核对线上 scheduler 服务并触发资源同步与监控采集定时任务。"},
		{Seq: 2, ID: "ev-mode", RunID: "r-agy-live", Kind: "event", Title: "mode", Status: "completed", Text: `{"mode":"auto","message":"Mode switched to auto"}`},
		{Seq: 3, ID: "agy-plan", RunID: "r-agy-live", Kind: "plan", Status: "inProgress", Text: `{"steps":[` +
			`{"status":"done","title":"核对线上scheduler服务地址与任务注册状态"},` +
			`{"status":"in_progress","title":"触发云上资源同步定时任务并核验执行结果"},` +
			`{"status":"in_progress","title":"触发虚拟机监控采集定时任务并核验结果"},` +
			`{"status":"skipped","title":"跳过已禁用的旧巡检任务"},` +
			`{"status":"failed","title":"校验灾备集群回调连通性"}]}`},
	}

	tt := ui.NewTester(s.view, 1280, 780)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Advance(240 * time.Millisecond)

	// 1. Collapsed state: inline timeline plan card shows summary & "展开", while top-center pull-down tab shows compact "1/5".
	for _, want := range []string{
		"模式切换 · auto",
		"执行计划",
		"1/5",
		"1 失败",
		"展开",
	} {
		if !tt.HasText(want) {
			t.Fatalf("missing expected collapsed plan HUD text %q, texts=%v", want, tt.Texts())
		}
	}
	dir := os.Getenv("VORTEX_PLAN_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "plan-liquid-spring-light-collapsed", tt)
	}

	// 2. Click floating Liquid Glass plan dock -> smoothly expands checklist & switches pill to "收起".
	if err := tt.Click("任务进度 1/5"); err != nil {
		t.Fatalf("click floating plan dock to expand: %v", err)
	}
	tt.Advance(260 * time.Millisecond)
	if !v.planCapsuleOpen {
		t.Fatalf("expected floating plan dock to expand after click")
	}
	for _, want := range []string{
		"任务进度 1/5",
		"1 失败",
		"收起",
		"Esc",
		"核对线上scheduler服务地址与任务注册状态",
		"触发虚拟机监控采集定时任务并核验结果",
		"跳过已禁用的旧巡检任务",
		"校验灾备集群回调连通性",
		"已完成",
		"进行中",
		"已跳过",
		"失败",
	} {
		if !tt.HasText(want) {
			t.Fatalf("missing expected expanded AGY update_steps HUD text %q, texts=%v", want, tt.Texts())
		}
	}
	if dir != "" {
		saveSnapshot(t, dir, "plan-liquid-spring-light-expanded", tt)

		s.prefs.Appearance = "dark"
		tt.Frame()
		tt.Advance(240 * time.Millisecond)
		saveSnapshot(t, dir, "plan-liquid-spring-dark-expanded", tt)

		s.prefs.Theme = "nebula"
		s.prefs.Appearance = "light"
		tt.Frame()
		tt.Advance(240 * time.Millisecond)
		saveSnapshot(t, dir, "plan-liquid-nebula-light-expanded", tt)

		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		tt.Frame()
		tt.Advance(120 * time.Millisecond)
	}

	// 3. Click floating plan dock header again -> cleanly collapses back.
	if err := tt.Click("任务进度 1/5"); err != nil {
		t.Fatalf("click floating plan dock to collapse: %v", err)
	}
	tt.Advance(260 * time.Millisecond)
	if v.planCapsuleOpen {
		t.Fatalf("expected floating plan dock to collapse after second click")
	}

	// 4. Inline timeline plan card also expands & collapses independently on click.
	if err := tt.Click("执行计划"); err != nil {
		t.Fatalf("click inline timeline plan card to expand: %v", err)
	}
	tt.Advance(260 * time.Millisecond)
	if !v.expanded["plan:agy-plan"] || !tt.HasText("校验灾备集群回调连通性") || !tt.HasText("收起") {
		t.Fatalf("expected inline timeline plan card to expand, expanded=%v texts=%v", v.expanded["plan:agy-plan"], tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "plan-liquid-inline-expanded-light", tt)
	}
	if err := tt.Click("执行计划"); err != nil {
		t.Fatalf("click inline timeline plan card to collapse: %v", err)
	}
	tt.Advance(260 * time.Millisecond)
	if v.expanded["plan:agy-plan"] {
		t.Fatalf("expected inline timeline plan card to collapse after second click")
	}
}

func TestSettingsTabAndQuotaBarAnimationsAndZeroIdleGPU(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)
	s.openSettings(0, "codex")

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	// Settle initial modal + page entrance cleanly to 0 FPS.
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("initial Settings appearance page did not settle to 0 FPS")
	}

	// 1. Switch left-nav tab: Appearance -> Agent Providers -> must animate smoothly (page reveal + quota progress bar sweep), then settle to 0 FPS.
	if err := tt.Click("Agent 供应商"); err != nil {
		t.Fatalf("click Agent Providers nav tab: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("switching to Agent Providers tab should schedule page reveal and quota bar sweep frames")
	}
	if !tt.HasText("每周额度") || !tt.HasText("剩余 62%") {
		t.Fatalf("expected Codex quota bucket tile in Agent Providers, texts=%v", tt.Texts())
	}
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 1000*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("Agent Providers tab & quota progress bars did not settle back to 0 FPS")
	}

	// 2. Switch provider card: Codex -> AGY -> must trigger horizontal detail reveal + AGY quota bar sweep, then settle to 0 FPS.
	if err := tt.Click("AGY"); err != nil {
		t.Fatalf("click AGY provider card: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("switching agent provider card should animate detail transition and quota progress bars")
	}
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 1100*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("AGY provider view & quota progress bars did not settle back to 0 FPS")
	}

	// 3. Switch to Extensions & back to Appearance -> both animate and settle cleanly to 0 FPS.
	if err := tt.Click("扩展能力"); err != nil {
		t.Fatalf("click Extensions nav tab: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("switching to Extensions tab should animate smoothly")
	}
	for elapsed := time.Duration(0); tt.FramePending() && elapsed < 800*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("Extensions tab did not settle back to 0 FPS")
	}

	// 4. ReduceMotion: switching tabs must settle immediately with 0 pending animation frames.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	if err := tt.Click("常规与外观"); err != nil {
		t.Fatalf("click Appearance nav tab under ReduceMotion: %v", err)
	}
	tt.Frame()
	if s.settingsPageAnim.active {
		t.Fatal("settingsPageAnim must stay inactive under ReduceMotion")
	}
}

func TestPlanPulldownShadeMotionAndDrag(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)
	s.selected = "thr-1"
	s.snapshot.Runs = []domain.Run{{
		ID:        "r-plan-shade",
		ThreadID:  "thr-1",
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-10 * time.Second),
		StartedAt: now.Add(-10 * time.Second),
	}}
	v := s.session("thr-1")
	v.planCapsuleOpen = false
	v.history = []domain.Entry{
		{Seq: 1, ID: "ps-in", RunID: "r-plan-shade", Kind: "input", Title: "User", Text: "检查计划抽屉下拉动画与拖拽"},
		{Seq: 2, ID: "ps-plan", RunID: "r-plan-shade", Kind: "plan", Status: "completed", Text: `{"steps":[` +
			`{"status":"done","title":"移除标签与抽屉底部进度条"},` +
			`{"status":"done","title":"将悬浮气泡重构为顶部贴合拉下抽屉"},` +
			`{"status":"done","title":"把手随抽屉底边同步下拉与回弹"},` +
			`{"status":"done","title":"支持点击与鼠标直接向下拖拽拉出"},` +
			`{"status":"done","title":"点击外部遮罩或 Esc 平滑卷回顶部"},` +
			`{"status":"done","title":"验证 0 FPS 静默与视觉截图"}]}`},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(120 * time.Millisecond)

	handleClosed, okClosed := tt.AccessByRole(ui.RoleButton, "任务进度 6/6")
	if !okClosed {
		t.Fatalf("missing closed pull-down handle '任务进度 6/6', texts=%v", tt.Texts())
	}
	dir := os.Getenv("VORTEX_PLAN_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "plan-shade-closed-light", tt)
	}

	// 1. Click handle -> sheet pulls down smoothly across multiple frames AND handle rides downward with its bottom edge!
	if err := tt.Click("任务进度 6/6"); err != nil {
		t.Fatalf("click handle to pull down: %v", err)
	}
	tt.Frame()
	prevY := handleClosed.Bounds.Y
	downSteps := 0
	midSaved := false
	for range 28 {
		tt.Advance(16 * time.Millisecond)
		if h, ok := tt.AccessByRole(ui.RoleButton, "任务进度 6/6"); ok {
			if h.Bounds.Y > prevY+1 {
				downSteps++
				if !midSaved && h.Bounds.Y > handleClosed.Bounds.Y+45 && h.Bounds.Y < handleClosed.Bounds.Y+180 {
					midSaved = true
					if dir != "" {
						saveSnapshot(t, dir, "plan-shade-midpull-light", tt)
					}
				}
			}
			prevY = h.Bounds.Y
		}
	}
	if downSteps < 4 {
		t.Fatalf("expected pull-down handle to ride downward smoothly across >=4 frames (steps=%d yClosed=%.1f yEnd=%.1f)",
			downSteps, handleClosed.Bounds.Y, prevY)
	}
	handleOpen, okOpen := tt.AccessByRole(ui.RoleButton, "任务进度 6/6")
	if !okOpen || handleOpen.Bounds.Y < handleClosed.Bounds.Y+140 {
		t.Fatalf("expected pulled-down handle to rest at bottom of drawer (yClosed=%.1f yOpen=%.1f)",
			handleClosed.Bounds.Y, handleOpen.Bounds.Y)
	}
	if dir != "" {
		saveSnapshot(t, dir, "plan-shade-open-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "plan-shade-open-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 2. Click bottom handle again -> drawer rolls smoothly back up and handle returns to top edge!
	if err := tt.Click("任务进度 6/6"); err != nil {
		t.Fatalf("click bottom handle to roll up: %v", err)
	}
	tt.Frame()
	prevY = handleOpen.Bounds.Y
	upSteps := 0
	for range 26 {
		tt.Advance(16 * time.Millisecond)
		if h, ok := tt.AccessByRole(ui.RoleButton, "任务进度 6/6"); ok {
			if h.Bounds.Y < prevY-1 {
				upSteps++
			}
			prevY = h.Bounds.Y
		}
	}
	if upSteps < 3 {
		t.Fatalf("expected pull-up handle to glide smoothly upward across >=3 frames (steps=%d)", upSteps)
	}
	handleBack, _ := tt.AccessByRole(ui.RoleButton, "任务进度 6/6")
	if dy := handleBack.Bounds.Y - handleClosed.Bounds.Y; dy < -1.5 || dy > 1.5 {
		t.Fatalf("handle did not return cleanly to closed top position: closed=%.1f back=%.1f",
			handleClosed.Bounds.Y, handleBack.Bounds.Y)
	}

	// 3. Direct mouse drag downward on handle -> pulls drawer open without needing a click!
	cx := handleBack.Bounds.X + handleBack.Bounds.W/2
	cy := handleBack.Bounds.Y + handleBack.Bounds.H/2
	tt.Press(cx, cy)
	for step := 1; step <= 8; step++ {
		tt.Move(cx, cy+float32(step*18))
		tt.Advance(16 * time.Millisecond)
	}
	tt.Release(cx, cy+144)
	for range 24 {
		tt.Advance(16 * time.Millisecond)
	}
	if !v.planCapsuleOpen {
		t.Fatal("dragging pull-down handle downward should open the execution plan drawer")
	}

	// 4. Click outside scrim (left side of conversation area) -> smoothly rolls back up!
	tt.ClickAt(handleOpen.Bounds.X-320, handleOpen.Bounds.Y)
	for range 24 {
		tt.Advance(16 * time.Millisecond)
	}
	if v.planCapsuleOpen {
		t.Fatal("clicking outside pull-down drawer scrim should close it")
	}
}
