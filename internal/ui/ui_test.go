package ui

import (
	"bytes"
	"context"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/tern"
	"kephal/internal/workspace"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/transfer"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
)

func demoDesktop() *desktop {
	now := time.Now()
	s := &desktop{
		connected:       true,
		project:         "proj-1",
		selected:        "thr-1",
		sessions:        make(map[string]*sessionView),
		panels:          make(map[string]*panelView),
		collapsed:       make(map[string]bool),
		settingsRuntime: "codex",
		settingsDataDir: `C:\Users\dev\AppData\Roaming\akivli`,
		runtimeSettings: domain.RuntimeSettings{Runtimes: map[string]domain.RuntimeConfig{
			"codex":  {Mode: domain.ModeBypass, Model: "gpt-6.2-sol", Effort: domain.EffortHigh, ServiceTier: domain.TierFast, ExtraArgs: "--enable web_search_request"},
			"claude": {Mode: domain.ModeBypass, Model: "opus", Effort: domain.EffortHigh},
			"agy":    {Mode: domain.ModeBypass, Model: "gemini-4-neon", Effort: domain.EffortMedium},
		}},
		prefs: prefs{
			LayoutVersion: 2,
			Language:      "zh-Hans",
			Appearance:    "dark",
			Theme:         "spring-missive",
			Sidebar:       sidebarDefaultWidth,
			Main:          62,
			TerminalSplit: 70,
			ShowWorkspace: true,
			ShowChecks:    true,
			BottomTab:     0,
			Settled:       map[string]bool{"thr-5": true},
		},
		probes: map[string]agent.Info{
			"codex": {
				Available: true, Version: "codex-cli 0.171.0", Path: `C:\Users\dev\AppData\Local\Programs\OpenAI\Codex\bin\codex.exe`, Diagnostic: "The app-server handshake passed.",
				Account: &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro", Email: "dev@example.com"},
				Models: []domain.ModelInfo{
					{
						ID: "gpt-6.2-sol", Name: "GPT-6.2-Sol", IsDefault: true, DefaultEffort: domain.EffortMax,
						Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra},
						DefaultServiceTier: domain.TierUltrafast,
						ServiceTiers: []domain.ServiceTierOption{
							{Tier: domain.TierStandard, Name: "Standard"},
							{Tier: domain.TierFast, Name: "Fast", Description: "2x speed, increased usage"},
							{Tier: domain.TierUltrafast, Name: "Ultrafast", Description: "Fastest responses"},
						},
					},
					{
						ID: "gpt-6.2-astra", Name: "GPT-6.2-Astra", DefaultEffort: domain.EffortMax,
						Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra},
						DefaultServiceTier: domain.TierStandard,
						ServiceTiers: []domain.ServiceTierOption{
							{Tier: domain.TierStandard, Name: "Standard"},
							{Tier: domain.TierFast, Name: "Fast", Description: "2x speed, increased usage"},
						},
					},
					{
						ID: "gpt-6.1-terra", Name: "GPT-6.1 Terra", DefaultEffort: domain.EffortMax,
						Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra},
						DefaultServiceTier: domain.TierStandard,
						ServiceTiers: []domain.ServiceTierOption{
							{Tier: domain.TierStandard, Name: "Standard"},
							{Tier: domain.TierFast, Name: "Fast", Description: "1.5x speed"},
						},
					},
					{
						ID: "gpt-6-luna", Name: "GPT-6-Luna", DefaultEffort: domain.EffortMax,
						Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax},
						DefaultServiceTier: domain.TierStandard,
						ServiceTiers: []domain.ServiceTierOption{
							{Tier: domain.TierStandard, Name: "Standard"},
							{Tier: domain.TierFast, Name: "Fast", Description: "1.5x speed"},
						},
					},
				},
			},
			"claude": {
				Available: true, Version: "2.1.328 (Claude Code)", Path: `C:\Users\dev\AppData\Local\Microsoft\WinGet\Packages\Anthropic.ClaudeCode\claude.exe`, Diagnostic: "CLI detected. Supports supervised plan, auto-accept edits, auto, and full-access modes.",
				Account: &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Max", Email: "dev@anthropic-team.io"},
				Models: []domain.ModelInfo{
					{ID: "opus", Name: "Claude Opus 5.5", ResolvedID: "claude-opus-5-5", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax}},
					{ID: "claude-fable-5[1m]", Name: "Claude Fable 5", ResolvedID: "claude-fable-5", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax}},
					{ID: "sonnet", Name: "Claude Sonnet 5.5", ResolvedID: "claude-sonnet-5-5", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax}},
					{ID: "haiku", Name: "Claude Haiku 5.5", ResolvedID: "claude-haiku-5-5", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax}},
				},
			},
			"agy": {Available: false, Diagnostic: "AGY CLI executable was not found on PATH."},
		},
		snapshot: domain.Snapshot{
			Projects: []domain.Project{
				{ID: "proj-1", Name: "Akivili", Path: `D:\code\Akivili`, Branch: "main", HasChanges: true},
				{ID: "proj-2", Name: "lobe-workbench", Path: `D:\code\lobe-workbench`, Branch: "feat/ui-v2"},
			},
			Threads: []domain.Thread{
				{
					ID: "thr-1", ProjectID: "proj-1", Title: "重绘工作台桌面 UI",
					Runtime: "codex", Model: "gpt-6.2-sol", PermissionMode: domain.ModeBypass, Effort: domain.EffortHigh, ServiceTier: domain.TierFast,
					Branch: "akivli/ui-redesign", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-1`,
				},
				{
					ID: "thr-2", ProjectID: "proj-1", Title: "修复 IPC 分片消息超时",
					Runtime: "claude", Model: "sonnet", PermissionMode: domain.ModeAuto,
					Branch: "akivli/ipc-chunk", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-2`,
				},
				{
					ID: "thr-3", ProjectID: "proj-1", Title: "Claude 审查任务 · UI 重构",
					Runtime: "claude", Model: "opus", TaskID: "task-1", Role: "reviewer",
					Branch: "akivli/review-ui", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-3`,
				},
				{
					ID: "thr-4", ProjectID: "proj-2", Title: "AGY 流式输出协议接入",
					Runtime: "agy", Model: "gemini-4-neon", PermissionMode: domain.ModeBypass,
					Branch: "akivli/agy-stream", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-4`,
				},
				{
					ID: "thr-5", ProjectID: "proj-2", Title: "初始化仓库脚手架",
					Runtime: "codex", Model: "gpt-6.2-sol",
					Branch: "main", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-5`,
				},
			},
			Runs: []domain.Run{
				{ID: "run-1", ThreadID: "thr-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-3 * time.Minute), Detail: "Redesigned UI with Lobe MyGo and AI Logo."},
				{ID: "run-2", ThreadID: "thr-1", Kind: "check", State: domain.Completed, Input: "go test ./...", CreatedAt: now.Add(-2 * time.Minute), ArtifactID: "art-91f8c2a1e4d0"},
				{ID: "run-3", ThreadID: "thr-2", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-1 * time.Minute)},
				{ID: "run-5", ThreadID: "thr-3", Kind: "review", State: domain.Completed, CreatedAt: now.Add(-18 * time.Minute)},
				{ID: "run-4", ThreadID: "thr-4", Kind: "agent", State: domain.Failed, CreatedAt: now.Add(-2 * time.Hour), Detail: "CLI exited with status 1"},
				{ID: "run-6", ThreadID: "thr-5", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-228 * 24 * time.Hour)},
			},
			Tasks: []domain.Task{
				{
					ID: "task-1", Title: "审核 Lobe UI 替换改动", State: domain.TaskReady,
					SourceThreadID: "thr-1", TargetThreadID: "thr-2", WorkerThreadID: "thr-3",
					ReviewerThreadID: "thr-3", ReviewID: "rev-1", Attempt: 1,
					ContractDigest: "a84e9021f41b2c0d", EvidenceID: "ev-8c3f1a92b014",
					Detail: "所有单元测试与静态检查通过，无回归问题。",
				},
			},
			Approvals: []domain.Approval{
				{
					ID: "appr-1", ThreadID: "thr-1", RunID: "run-1", ItemID: "item-9",
					Method:    "item/commandExecution/requestApproval",
					Summary:   "go test -race ./... && go vet ./...",
					ExpiresAt: now.Add(2 * time.Minute),
				},
			},
		},
	}
	s.target.Store(s.selected)
	s.workbench.dagTemplate = "pr_merge"
	s.workbench.dag.plugins = tern.BuiltinNodePlugins()

	view := s.session("thr-1")
	view.loadedDraft = true
	view.history = []domain.Entry{
		{Seq: 1, ID: "e-1", RunID: "run-1", Kind: "input", Title: "User", Text: "用 lobe-mygo 组件库和 ailogo 重绘整个 Akivili 桌面 UI。"},
		{Seq: 2, ID: "e-2", RunID: "run-1", Kind: "tool", Title: "Shell · powershell -Command \"go list -m all\"", Status: "completed (0)", Text: "github.com/lobehub/lobe-mygo\ngithub.com/yldm-tech/ai-logo/mygo"},
		{Seq: 3, ID: "e-3", RunID: "run-1", Kind: "tool", Title: "File changes", Status: "completed", Text: "internal/ui/theme.go\n+func themeConfigFor(preset string) *ltheme.Config"},
		{Seq: 4, ID: "e-4", RunID: "run-1", Kind: "assistant", Title: "Codex", Text: "已完成整体 UI 重绘，主要改进包括：\n\n- **工作台布局架构**：无边框融合标题栏、可折叠侧边栏（带项目 Monogram 徽章与状态脉动点）、居中 760px 阅读流和底部可拖拽终端抽屉。\n- **Lobe MyGo 组件替换**：全面替换为 `lobe-mygo` 原生组件与内置 Lucide 图标。\n- **AI 品牌标识**：使用 `ai-logo` 渲染 Codex、Claude Code、AGY、Git 与 Chrome 矢量 Logo。\n\n```go\ncfg := themeConfigFor(s.prefs.Theme)\nc.SetTheme(cfg.Theme(dark))\n```"},
		{Seq: 5, ID: "e-5", RunID: "run-1", Kind: "usage", Title: "Token usage", Text: domain.MarshalUsage(domain.UsageMetrics{
			TotalTokens:  14820,
			OutputTokens: 1240,
			InputTokens:  13580,
			TokensPerSec: 142.6,
			DurationMs:   8700,
			ServiceTier:  string(domain.TierFast),
		})},
	}

	pv := s.panel("thr-1")
	pv.loaded = true
	pv.changes = []workspace.Change{
		{Path: "internal/ui/theme.go", Status: "A"},
		{Path: "internal/ui/logos.go", Status: "A"},
		{Path: "internal/ui/layout.go", Status: "M"},
		{Path: "internal/ui/chat.go", Status: "M"},
		{Path: "internal/ui/workspace.go", Status: "M"},
	}
	s.page = 1
	return s
}

func mergeUITestHistory(v *sessionView, activeRunID string, entries ...domain.Entry) {
	v.merge(entries, v.older)
	v.syncTimelineSignals(activeRunID)
}

func newUITesterWithContext(view func(), width, height float32) (*ui.Tester, *ui.Context) {
	var ctx *ui.Context
	tt := ui.NewTester(func() {
		ctx = ui.Current()
		view()
	}, width, height)
	return tt, ctx
}

func TestWorkbenchPopoversProjectsAndStreamingInteractions(t *testing.T) {
	t.Run("new-session-unified-model-picker-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.probes["agy"] = agent.Info{
			Available: true, Version: "1.5.13",
			Models: []domain.ModelInfo{
				{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, DefaultEffort: domain.EffortHigh, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
				{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon", DefaultEffort: domain.EffortMedium, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
				{ID: "gemini-pro-orchestrator-neon", Name: "Orchestrator (Neon)"},
			},
		}
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.openNew()
		s.newRuntime = "claude"
		s.newModel = "opus"
		rx := s.rxInit()
		rx.newRuntime.Set(s.newRuntime)
		rx.newModel.Set(s.newModel)
		s.setNewModelPopOpen(true)
		tt, viewContext := newUITesterWithContext(s.view, 1420, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		// Full-Height Cindy Model Picker: shows real probed models cleanly without hardcoded mock leaks!
		if !tt.HasText("GPT-6.2-Sol") || !tt.HasText("Claude Opus 5.5") {
			t.Fatal("model picker popover did not render real probed models")
		}
		if tt.HasText("gpt-5.4") || tt.HasText("claude-sonnet-4-6") {
			t.Fatal("model picker leaked hardcoded mock models")
		}

		// Selecting a different model commits & immediately closes the picker (Cindy 1-click select)!
		if err := tt.Click("GPT-6.2-Sol"); err != nil {
			t.Fatalf("select GPT-6.2-Sol: %v", err)
		}
		if s.newModelPopOpen || s.newModel != "gpt-6.2-sol" {
			t.Fatalf("selecting model should commit and close picker (open=%v model=%q)", s.newModelPopOpen, s.newModel)
		}

		// Click right-zone Quick Config pill to open the dedicated Thinking Level Flow Capsule slider & drag to Ultra!
		if err := tt.Click("执行 Agent · 高"); err != nil {
			t.Fatalf("open quick config popover for GPT-6.2-Sol: %v", err)
		}
		slInfo, ok := tt.AccessByRole(ui.RoleSlider, "思考等级")
		if !ok || slInfo.Bounds.W < 80 {
			t.Fatalf("expected Flow Capsule slider inside quick config popover, got ok=%v bounds=%+v", ok, slInfo.Bounds)
		}
		cy := slInfo.Bounds.Y + slInfo.Bounds.H/2
		tt.Press(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.50, Y: cy}, 0)
		tt.MoveTo(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.96, Y: cy})
		tt.Advance(24 * time.Millisecond)
		if s.newEffort != domain.EffortUltra {
			t.Fatalf("dragging slider to right edge did not live-update to Ultra, got %q", s.newEffort)
		}
		tt.Release(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.96, Y: cy})
		tt.Advance(400 * time.Millisecond)
		if !tt.HasText("Ultra") || tt.HasText("使用额度消耗更快") {
			t.Fatal("quick config popover should show Ultra cleanly without descriptive quota bloat (R-24)")
		}

		// Switch directly via "换模型" to GPT-6-Luna -> must not allow Ultra thinking level (clamps to Max)!
		if err := tt.Click("换模型"); err != nil {
			t.Fatalf("click 换模型: %v", err)
		}
		if err := tt.Click("GPT-6-Luna"); err != nil {
			t.Fatalf("select GPT-6-Luna: %v", err)
		}
		if err := tt.Click("执行 Agent · 最大"); err != nil {
			t.Fatalf("open quick config popover for GPT-6-Luna: %v", err)
		}
		if tt.HasText("Ultra") {
			t.Fatal("GPT-6-Luna must not show unsupported Ultra thinking level")
		}

		// Verify standalone toolbar Speed button advertises Ultrafast for GPT-6.2-Sol and hides it for GPT-6.1 Terra (R-38)
		if err := tt.Click("换模型"); err != nil {
			t.Fatalf("click 换模型 back to GPT-6.2-Sol: %v", err)
		}
		if err := tt.Click("GPT-6.2-Sol"); err != nil {
			t.Fatalf("select GPT-6.2-Sol: %v", err)
		}
		viewContext.Post(func() {
			s.setNewModelPopOpen(false)
			s.setModelPickerEffortPopup("")
			s.setNewSpeedPopOpen(true)
		})
		tt.Frame()
		if !tt.HasText("超快") {
			t.Fatal("gpt-6.2-sol should advertise Ultrafast speed tier in standalone toolbar speed menu")
		}
		viewContext.Post(func() {
			s.setNewSpeedPopOpen(false)
			s.newModel = "gpt-6.1-terra"
			rx.newModel.Set(s.newModel)
			s.setNewSpeedPopOpen(true)
		})
		tt.Frame()
		if tt.HasText("超快") {
			t.Fatal("GPT-6.1 Terra must not show unsupported Ultrafast speed tier")
		}
		if !tt.HasText("快速") {
			t.Fatal("GPT-6.1 Terra should still show Fast speed tier in standalone toolbar speed menu")
		}
		viewContext.Post(func() { s.setNewSpeedPopOpen(false) })

		// Verify empty live probe never falls back to hardcoded mock models
		viewContext.Post(func() {
			s.setNewEffortPopOpen(false)
			s.setNewModelPopOpen(true)
			s.probes["codex"] = agent.Info{Available: true, Version: "0.171.0"}
			s.probes["claude"] = agent.Info{Available: true, Version: "2.1.328"}
			s.probes["agy"] = agent.Info{Available: true, Version: "1.5.13"}
			s.newModel = ""
			s.runtimeSettings = domain.DefaultRuntimeSettings()
			s.modelProviderTab = "claude"
			rx.newModel.Set(s.newModel)
			rx.modelProviderTab.Set(s.modelProviderTab)
			s.bumpProbes()
			s.bumpSettings()
		})
		tt.Frame()
		if tt.HasText("claude-sonnet-4-6") || tt.HasText("gpt-5.4") {
			t.Fatal("empty probe must never fall back to mock models")
		}
		if !tt.HasText("暂无已连接的模型供应商") || !tt.HasText("重新检测") {
			t.Fatal("empty probe should render empty state with Re-detect button")
		}
	})

	t.Run("permission-popover-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.openNew()
		tt, viewContext := newUITesterWithContext(s.view, 1420, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()

		// Click the real permission trigger button (catches double-toggle bugs!)
		if err := tt.Click("完全访问"); err != nil {
			t.Fatalf("click permission mode trigger: %v", err)
		}
		if !s.newPermMenuOpen || !tt.HasText("权限模式") || !tt.HasText("允许执行命令和编辑，无需确认。") {
			t.Fatalf("permission popover did not open on real click (open=%v)", s.newPermMenuOpen)
		}
		if err := tt.Click("自动审批"); err != nil {
			t.Fatalf("select auto mode from permission popover: %v", err)
		}
		if s.newPermMode != domain.ModeAuto || s.newPermMenuOpen {
			t.Fatalf("expected newPermMode=auto and menu closed, got mode=%s open=%v", s.newPermMode, s.newPermMenuOpen)
		}

		// Also verify Switch project popover opens on real click
		if err := tt.Click("切换项目"); err != nil {
			t.Fatalf("click switch project trigger: %v", err)
		}
		if !s.newProjectMenuOpen || !tt.HasText("添加项目") {
			t.Fatalf("switch project popover did not open on real click (newOpen=%v)", s.newProjectMenuOpen)
		}
		settleTesterFrames(tt, 250*time.Millisecond)
		saveShotIfRequested(t, "new-session-project-switcher", tt.Image())
		// The sidebar also shows the project name. Click the checkout path
		// inside the open switcher row so we don't hit the sidebar group.
		if err := tt.Click(s.projectFor("proj-2").Path); err != nil {
			t.Fatalf("switch project from popover: %v", err)
		}
		if s.project != "proj-2" || s.newProjectMenuOpen {
			t.Fatalf("expected project proj-2 and closed popover, got project=%q newOpen=%v", s.project, s.newProjectMenuOpen)
		}

		// Verify new-session workspace mode defaults to local checkout (worktree OFF) and offers opt-in worktree for Git projects.
		project := s.projectFor("proj-2")
		project.GitRoot = project.Path
		project.BaseCommit = "46b9620f4ee3da35e1dfd355d29aebb66afa9678"
		viewContext.Post(func() {
			s.upsertProjectLocally(project)
			s.openNewFor("proj-2")
		})
		tt.Frame()
		if s.newWorkspaceMode != domain.WorkspaceLocal {
			t.Fatalf("expected default newWorkspaceMode=local, got %q", s.newWorkspaceMode)
		}
		if err := tt.Click("工作区: 当前工作副本"); err != nil {
			t.Fatalf("click workspace mode selector: %v", err)
		}
		if !s.newWorkspaceMenuOpen || !tt.HasText("独立工作树") {
			t.Fatalf("workspace mode popover did not open (open=%v)", s.newWorkspaceMenuOpen)
		}
		if err := tt.Click("独立工作树"); err != nil {
			t.Fatalf("select isolated worktree option: %v", err)
		}
		if s.newWorkspaceMode != domain.WorkspaceWorktree || s.newWorkspaceMenuOpen {
			t.Fatalf("expected newWorkspaceMode=worktree and menu closed, got mode=%q open=%v", s.newWorkspaceMode, s.newWorkspaceMenuOpen)
		}
		if err := tt.Click("工作区: 独立工作树"); err != nil {
			t.Fatalf("re-open workspace mode selector: %v", err)
		}
		if err := tt.Click("当前工作副本"); err != nil {
			t.Fatalf("switch back to local checkout option: %v", err)
		}
		if s.newWorkspaceMode != domain.WorkspaceLocal || s.newWorkspaceMenuOpen {
			t.Fatalf("expected newWorkspaceMode=local and menu closed, got mode=%q open=%v", s.newWorkspaceMode, s.newWorkspaceMenuOpen)
		}

		// Also verify clicking the fused Codex pill on an active thread opens the v10/v11-light
		// Model Picker directly, while the standalone Permission toolbar button opens permission mode (R-38).
		viewContext.Post(func() {
			s.setComposingNew(false)
			s.setSelected("thr-1")
			s.setModelPopOpen(false)
			s.setEffortPopOpen(false)
			s.setComposerPermMenuOpen(false)
		})
		tt.Frame()
		if err := tt.Click("GPT-6.2-Sol 高"); err != nil {
			t.Fatalf("click fused thread model+effort pill: %v", err)
		}
		if !s.modelPopOpen || !tt.HasText("GPT-6.2-Astra") || !tt.HasText("高") {
			t.Fatalf("left zone of twin pill did not open full-height model picker directly (open=%v)", s.modelPopOpen)
		}
		if err := tt.Click("执行 Agent · 高"); err != nil {
			t.Fatalf("click right zone quick config pill: %v", err)
		}
		if s.modelPopOpen || s.modelEffortPopKey == "" || !tt.HasText("思考等级") {
			t.Fatalf("right zone of twin pill did not open Quick Agent & Effort popover (open=%v key=%q)", s.modelPopOpen, s.modelEffortPopKey)
		}
		viewContext.Post(func() {
			s.setModelPickerEffortPopup("")
			s.setModelPopOpen(false)
		})
		tt.Frame()
		if err := tt.Click("完全访问"); err != nil {
			t.Fatalf("click standalone toolbar permission button on active thread: %v", err)
		}
		if !s.composerPermMenuOpen || !tt.HasText("权限模式") {
			t.Fatalf("standalone toolbar permission popover did not open (open=%v)", s.composerPermMenuOpen)
		}
		if err := tt.Click("允许编辑"); err != nil {
			t.Fatalf("select auto-accept-edits from toolbar permission popover: %v", err)
		}
		if cur, ok := s.current(); !ok || cur.PermissionMode != domain.ModeAutoAcceptEdits || s.composerPermMenuOpen {
			t.Fatalf("expected thread mode auto-accept-edits and permission popover closed, got mode=%s open=%v", cur.PermissionMode, s.composerPermMenuOpen)
		}
	})

	t.Run("tactile-effort-slider-popovers-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.openNew()
		s.newRuntime = "codex"
		s.newModel = "gpt-6.2-sol"
		s.newEffort = domain.EffortXHigh
		s.newServiceTier = domain.TierStandard
		rx := s.rxInit()
		rx.newRuntime.Set(s.newRuntime)
		rx.newModel.Set(s.newModel)
		rx.newEffort.Set(s.newEffort)
		rx.newServiceTier.Set(s.newServiceTier)
		tt, viewContext := newUITesterWithContext(s.view, 1420, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()

		// Verify standalone Speed toolbar popover selects Fast / Ultrafast cleanly (R-38)
		viewContext.Post(func() { s.setNewSpeedPopOpen(true) })
		tt.Frame()
		if !tt.HasText("标准") || !tt.HasText("快速") || !tt.HasText("超快") {
			t.Fatal("standalone speed toolbar popover did not render speed tiers")
		}
		if err := tt.Click("快速"); err != nil {
			t.Fatalf("select Fast from speed popover: %v", err)
		}
		if s.newServiceTier != domain.TierFast {
			t.Fatalf("expected Fast selected, got tier=%q", s.newServiceTier)
		}
		viewContext.Post(func() { s.setNewSpeedPopOpen(true) })
		tt.Frame()
		if err := tt.Click("超快"); err != nil {
			t.Fatalf("select Ultrafast from speed popover: %v", err)
		}
		if s.newServiceTier != domain.TierUltrafast {
			t.Fatalf("expected Ultrafast selected, got tier=%q", s.newServiceTier)
		}
		viewContext.Post(func() { s.setNewSpeedPopOpen(false) })
		tt.Frame()

		// Open Cindy v2 Model Picker popover via a real user click on left zone, then open Quick Effort Popover via right zone
		if err := tt.Click("GPT-6.2-Sol 极高"); err != nil {
			t.Fatalf("click model picker pill: %v", err)
		}
		if !s.newModelPopOpen || !tt.HasText("极高") || !tt.HasText("GPT-6.2-Sol") {
			t.Fatalf("model picker popover did not open via real click (open=%v)", s.newModelPopOpen)
		}
		if err := tt.Click("执行 Agent · 极高"); err != nil {
			t.Fatalf("click right-zone quick config pill: %v", err)
		}
		if s.newModelPopOpen || s.modelEffortPopKey == "" || !tt.HasText("思考等级") {
			t.Fatalf("quick config popover did not open via right-zone pill (open=%v key=%q)", s.newModelPopOpen, s.modelEffortPopKey)
		}

		// Real pointer drag across the Flow Capsule slider (no ReduceMotion!)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		slInfo, ok := tt.AccessByRole(ui.RoleSlider, "思考等级")
		if !ok || slInfo.Bounds.W < 100 {
			t.Fatalf("expected integrated Flow Capsule slider role, got ok=%v bounds=%+v", ok, slInfo.Bounds)
		}
		cy := slInfo.Bounds.Y + slInfo.Bounds.H/2
		// Press near middle and drag smoothly to Ultra (94%)
		tt.Press(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.60, Y: cy}, 0)
		tt.MoveTo(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.94, Y: cy})
		tt.Advance(48 * time.Millisecond)
		if s.newEffort != domain.EffortUltra {
			t.Fatalf("expected live Ultra transition while dragging, got %q", s.newEffort)
		}
		// Release into Ultra; no descriptive quota warning text (R-24)
		tt.Release(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.94, Y: cy})
		tt.Advance(420 * time.Millisecond)
		if !tt.HasText("Ultra") || tt.HasText("使用额度消耗更快") {
			t.Fatal("Ultra Flow Capsule should render cleanly without descriptive bloat")
		}

		// Click aligned step label directly beneath slider ("中")
		if err := tt.Click("中"); err != nil {
			t.Fatalf("click step label 中: %v", err)
		}
		if s.newEffort != domain.EffortMedium {
			t.Fatalf("expected Medium after clicking step label 中, got %q", s.newEffort)
		}

		// Switch back to Model Picker via "换模型" and pick GPT-6.2-Astra -> commits & auto-closes!
		if err := tt.Click("换模型"); err != nil {
			t.Fatalf("click 换模型: %v", err)
		}
		if err := tt.Click("GPT-6.2-Astra"); err != nil {
			t.Fatalf("pick GPT-6.2-Astra: %v", err)
		}
		if s.newModel != "gpt-6.2-astra" || s.newModelPopOpen {
			t.Fatalf("picking new model should commit and auto-close picker (model=%q open=%v)", s.newModel, s.newModelPopOpen)
		}
		// Re-open picker and click the already-selected model -> closes the popover cleanly!
		viewContext.Post(func() { s.setNewModelPopOpen(true) })
		tt.Frame()
		if err := tt.Click("GPT-6.2-Astra"); err != nil {
			t.Fatalf("click active GPT-6.2-Astra to close: %v", err)
		}
		if s.newModelPopOpen {
			t.Fatal("clicking already-selected model did not close picker popover")
		}
	})

	t.Run("project-add-remove-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		// Open Settings -> Project page on proj-1 (Akivili with Git baseline)
		s.snapshot.Projects[0].GitRoot = s.snapshot.Projects[0].Path
		s.snapshot.Projects[0].BaseCommit = "deadbeef"
		s.openProjectSettings("proj-1")
		tt, viewContext := newUITesterWithContext(s.view, 1420, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{"设置应用于", "名称", "项目图标", "置顶", "归档", "新会话", "模型", "工作区", "工作副本", "危险操作", "移除项目", "独立工作树"} {
			if !tt.HasText(want) {
				t.Fatalf("settings Project page missing expected section %q", want)
			}
		}

		// Real click: open Project Icon picker and switch to rose
		if err := tt.Click("选择图标"); err != nil {
			t.Fatalf("open icon picker: %v", err)
		}
		if !s.settingsProjectIconPopOpen {
			t.Fatal("project icon picker popover did not open")
		}
		if err := tt.Click("rose"); err != nil {
			t.Fatalf("select rose color swatch: %v", err)
		}
		if pr := s.projectFor("proj-1"); pr.Icon == nil || pr.Icon.Color != "rose" {
			t.Fatalf("expected proj-1 icon color rose, got %+v", pr.Icon)
		}
		viewContext.Post(func() {
			s.settingsProjectIconPopOpen = false
			s.rxInit().settingsProjectIconPopOpen.Set(false)
		})
		tt.Frame()

		// Real click: toggle Pin and Archive on proj-1
		if err := tt.Click("置顶项目"); err != nil {
			t.Fatalf("toggle pin switch: %v", err)
		}
		if !s.projectFor("proj-1").Pinned {
			t.Fatal("expected proj-1 to become pinned")
		}
		if err := tt.Click("归档: Akivili"); err != nil {
			t.Fatalf("archive proj-1: %v", err)
		}
		if !s.projectFor("proj-1").Archived {
			t.Fatal("expected proj-1 to become archived")
		}
		if err := tt.Click("取消归档: Akivili"); err != nil {
			t.Fatalf("unarchive proj-1: %v", err)
		}
		if s.projectFor("proj-1").Archived {
			t.Fatal("expected proj-1 to be unarchived")
		}

		// Select proj-2 (lobe-workbench, no running tasks), scroll Danger Zone into view, and click Remove project
		viewContext.Post(func() { s.openProjectSettings("proj-2") })
		tt.Frame()
		tt.Wheel(ui.Point{X: 800, Y: 500}, 0, 260, false, 0)
		tt.Frame()
		if err := tt.Click("移除项目: lobe-workbench"); err != nil {
			t.Fatalf("click Remove project button: %v", err)
		}
		if !tt.HasText("仅从程序内移除") || !tt.HasText("本地文件夹不会被修改或删除") {
			t.Fatal("remove project confirmation modal did not reassure user about disk safety")
		}

		if err := tt.Click("仅从程序内移除"); err != nil {
			t.Fatalf("confirm remove project: %v", err)
		}
		if len(s.snapshot.Projects) != 1 || s.snapshot.Projects[0].ID != "proj-1" {
			t.Fatalf("expected only proj-1 to remain after removal, got %+v", s.snapshot.Projects)
		}
		for _, th := range s.snapshot.Threads {
			if th.ProjectID == "proj-2" {
				t.Fatalf("expected threads of removed proj-2 to be cleaned up, found %+v", th)
			}
		}
	})

	t.Run("sidebar-project-filter-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()

		// Open searchable project filter popover via real click
		if err := tt.Click("按项目筛选"); err != nil {
			t.Fatalf("click sidebar project filter trigger: %v", err)
		}
		if !s.filterMenuOpen || !tt.HasText("全部项目") || !tt.HasText("仅看运行中") || !tt.HasText("项目设置") {
			t.Fatalf("sidebar project filter popover did not render expected rows (open=%v)", s.filterMenuOpen)
		}

		// Click lobe-workbench inside the filter popover to scope sidebar threads
		if err := tt.Click("仅看此项目: lobe-workbench"); err != nil {
			t.Fatalf("select lobe-workbench in filter popover: %v", err)
		}
		if s.filterMenuOpen || !s.isProjectFiltered("proj-2") {
			t.Fatalf("expected filter popover closed and proj-2 selected, got open=%v ids=%v", s.filterMenuOpen, s.activeFilterProjectIDs())
		}

		// Re-open filter popover and jump straight to Project Settings
		if err := tt.Click("按项目筛选"); err != nil {
			t.Fatalf("reopen filter popover: %v", err)
		}
		if err := tt.Click("项目设置"); err != nil {
			t.Fatalf("click Project settings from filter footer: %v", err)
		}
		if !s.settings || s.settingsTab != 5 || s.settingsProjectID != "proj-2" {
			t.Fatalf("expected Settings -> Project focused on proj-2, got settings=%v tab=%d proj=%q", s.settings, s.settingsTab, s.settingsProjectID)
		}
	})

	t.Run("chat-streaming-tools-stop-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.snapshot.Runs[0].State = domain.Running
		v := s.session("thr-1")
		v.history = []domain.Entry{
			{Seq: 1, ID: "r1/input", RunID: "run-1", Kind: "input", Title: "User", Text: "分析一下这个项目\n"},
			{Seq: 2, ID: "r1/think-1", RunID: "run-1", Kind: "reasoning", Title: "Thinking", Status: "completed",
				Text: "先查看项目入口与路由结构，再核对工单审批调用链。"},
			{Seq: 3, ID: "r1/asst-1", RunID: "run-1", Kind: "assistant", Title: "Codex", Status: "completed",
				Text: "我会先用 `audit-verify-explain-grade-5` 技能做源码走查，梳理项目用途、启动流程、业务模块和可见风险。"},
			{Seq: 4, ID: "r1/t1", RunID: "run-1", Kind: "tool", Title: `Shell · /bin/zsh -lc "nl -ba src/utils/request/axios.ts | sed -n '1,260p'"`, Status: "completed (0)",
				Text: "1\timport axios from 'axios'\n2\texport const client = axios.create()"},
			{Seq: 5, ID: "r1/t2", RunID: "run-1", Kind: "tool", Title: `Shell · /bin/zsh -lc "rg -n 'usePolling|fetchSheet' src/views"`, Status: "failed (1)",
				Text: ""},
			{Seq: 6, ID: "r1/t3", RunID: "run-1", Kind: "tool", Title: `Shell · /bin/zsh -lc "rg --files src/views/iteration | sort"`, Status: "completed (0)",
				Text: "src/views/iteration/AIReview.vue\nsrc/views/iteration/Detail.vue"},
			{Seq: 7, ID: "r1/t4", RunID: "run-1", Kind: "tool", Title: `Shell · /bin/zsh -lc "git check-ignore auto-types/components.d.ts .env.local"`, Status: "completed (0)",
				Text: "auto-types/components.d.ts\n.env.local"},
			{Seq: 8, ID: "r1/t5", RunID: "run-1", Kind: "tool", Title: "Shell · /bin/zsh -lc \"python3 - <<'PY'\nimport json\nprint('ok')\nPY\"", Status: "failed (2)",
				Text: "Traceback: file not found"},
			{Seq: 9, ID: "r1/asst-2", RunID: "run-1", Kind: "assistant", Title: "Codex", Status: "inProgress",
				Text: "确认当前工作树是「翼控」前端。主要代码集中在变更、发布和变更防御。"},
		}
		tt, viewContext := newUITesterWithContext(s.view, 1420, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		// Advance streaming markdown reveal smoothly
		for range 8 {
			tt.Advance(24 * time.Millisecond)
		}
		// Completed tool segment above the streaming reply stays collapsed into ONE calm tool chip
		// while reasoning and assistant prose remain visible inline.
		if !tt.HasText("调用了 5 个工具") || !tt.HasText("1 次失败") || !tt.HasText("确认当前工作树") {
			t.Fatalf("expected collapsed completed tool segment ('调用了 5 个工具' + '1 次失败') above streaming reply, got texts=%v", tt.Texts())
		}
		if tt.HasText("1 个文件 · 1 次搜索 · 列目录 1") {
			t.Fatalf("live intermediate steps should stay collapsed by default, got texts=%v", tt.Texts())
		}
		// Expand the 5-tool segment on demand to verify flat Codex-style tool list (no nested ExploreGroup).
		viewContext.Post(func() { v.setExpanded(workSegmentKey("run-1", 0), true) })
		tt.Frame()
		if !tt.HasText("已读取 axios.ts") || !tt.HasText("已对“usePolling|fetchSheet”进行搜索") ||
			!tt.HasText("已列出 views/iteration 中的文件") || !tt.HasText("Command failed (python3") {
			t.Fatalf("expected flat Codex-style tool rows when expanded, got texts=%v", tt.Texts())
		}
		if tt.HasText("completed (0)") || tt.HasText("| sort") {
			t.Fatal("tool group leaked raw shell pipes or noisy completed (0) badges")
		}
		// Stop button must live in the composer bottom-right slot (no separate top-bar Stop or top-right Running pill)
		if _, ok := tt.AccessByRole(ui.RoleButton, "停止生成"); !ok {
			t.Fatal("expected Stop generation button inside composer")
		}
		if slices.Contains(tt.Texts(), "执行中") {
			t.Fatal("top-right titlebar must not show redundant Running badge")
		}
		// Verify hovering the user bubble reveals its copy button with ZERO layout shift on rows below
		beforeRect, okBefore := tt.Find("先查看项目入口与路由结构，再核对工单审批调用链。")
		bubbleRect, okBubble := tt.Find("分析一下这个项目")
		if !okBefore || !okBubble {
			t.Fatalf("expected user bubble and reasoning row bounds (bubble=%v row=%v)", okBubble, okBefore)
		}
		tt.MoveTo(ui.Point{X: bubbleRect.X + bubbleRect.W/2, Y: bubbleRect.Y + bubbleRect.H/2})
		for range 8 {
			tt.Advance(24 * time.Millisecond)
		}
		afterRect, _ := tt.Find("先查看项目入口与路由结构，再核对工单审批调用链。")
		if beforeRect.Y != afterRect.Y {
			t.Fatalf("hovering user bubble shifted content below: beforeY=%.1f afterY=%.1f", beforeRect.Y, afterRect.Y)
		}
		tt.MoveTo(ui.Point{X: 10, Y: 10})
		for range 8 {
			tt.Advance(24 * time.Millisecond)
		}

		// All 5 flat tools are already visible directly inside the expanded segment; click axios.ts to inspect details.
		if !tt.HasText("已读取 axios.ts") || !tt.HasText("views/iteration") || !tt.HasText("Command failed (python3") {
			t.Fatal("expanded flat tool segment did not display Codex-style rows")
		}
		if err := tt.Click("已读取 axios.ts"); err != nil {
			t.Fatalf("expand axios.ts tool details: %v", err)
		}
		for range 12 {
			tt.Advance(24 * time.Millisecond)
		}
		// Type draft while running -> composer shows Steer + compact Stop + Queue button
		viewContext.Post(func() { v.setDraft("重点看一下发布审批链路的错误处理") })
		tt.Frame()
		if !tt.HasText("引导") {
			t.Fatal("expected inline Steer button inside composer when typing during active Codex turn")
		}
	})
}

func TestComposerRunningActionGestures(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	s.snapshot.Approvals = nil
	s.snapshot.Runs[0].State = domain.Running
	v := s.session(s.selected)
	v.draft = "先检查目录选择器"
	tt, viewContext := newUITesterWithContext(s.view, 1120, 740)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	button := func(label string) ui.Rect {
		t.Helper()
		info, ok := tt.AccessByRole(ui.RoleButton, s.tr(label))
		if !ok || info.Disabled {
			t.Fatalf("missing enabled %q button", label)
		}
		return info.Bounds
	}
	steer, stop, queue := button("Steer now"), button("Stop generation"), button("Queue message")
	if stop.X-(steer.X+steer.W) < 7 || queue.X-(stop.X+stop.W) < 7 {
		t.Fatalf("running actions are too close: steer=%v stop=%v queue=%v", steer, stop, queue)
	}
	saveShotIfRequested(t, "composer-running-actions", tt.Image())
	x, y := steer.X+6, steer.Y+steer.H/2
	tt.Press(ui.Point{X: x, Y: y}, 0)
	tt.Release(ui.Point{X: x + 18, Y: y})
	if v.draft == "" {
		t.Fatal("drag inside Steer consumed the draft")
	}
	tt.ClickAt(ui.Point{X: x + 18, Y: y})
	if v.draft != "" || len(v.history) == 0 || v.history[len(v.history)-1].Kind != "steer" {
		t.Fatal("single click did not steer the active run")
	}
	viewContext.Post(func() { v.setDraft("加入队列") })
	tt.Frame()
	queue = button("Queue message")
	x, y = queue.X+queue.W/2, queue.Y+queue.H/2
	tt.ClickAt(ui.Point{X: x, Y: y})
	if v.draft != "" || s.snapshot.Runs[0].State != domain.Queued {
		t.Fatal("single click did not queue the draft")
	}
	stop = button("Stop generation")
	if x < stop.X || x > stop.X+stop.W || y < stop.Y || y > stop.Y+stop.H {
		t.Fatalf("expected Stop in the former Queue slot, got %v for %v", stop, queue)
	}
	viewContext.Post(func() {
		s.lastPrefs = clonePrefs(s.prefs)
		v.timelineLoaded = true
		v.rxInit().timelineLoaded.Set(true)
		s.writes = make(chan func(context.Context), 4)
	})
	tt.Frame()
	tt.ClickCount(ui.Point{X: x, Y: y}, 2)
	if len(s.writes) != 0 {
		t.Fatal("second click passed through Queue to Stop")
	}
	tt.Advance(time.Second)
	tt.ClickAt(ui.Point{X: x, Y: y})
	if len(s.writes) != 1 {
		t.Fatal("a separate click on Stop should cancel the run")
	}
}

func TestUIInteractions(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals = nil
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.session("thr-1").history = nil

	tt, viewContext := newUITesterWithContext(s.view, 1420, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Starter prompt fills draft
	if err := tt.Click("梳理项目结构"); err != nil {
		t.Fatalf("click starter prompt: %v", err)
	}
	if s.session("thr-1").draft == "" {
		t.Fatal("starter prompt did not populate draft")
	}

	// Keyboard shortcuts toggle sidebar, workspace, terminal, and command palette
	tt.Key(ui.Cmd, ui.KeyB)
	if !s.prefs.SidebarHidden {
		t.Fatal("Cmd/Ctrl+B did not collapse sidebar")
	}
	tt.Key(ui.Cmd, ui.KeyB)
	if s.prefs.SidebarHidden {
		t.Fatal("Cmd/Ctrl+B did not restore sidebar")
	}

	tt.Key(ui.Cmd, ui.KeyBackslash)
	if !s.prefs.ShowWorkspace {
		t.Fatal("Cmd/Ctrl+\\ did not toggle workspace")
	}

	tt.Key(ui.Cmd, ui.KeyJ)
	if !s.prefs.ShowChecks {
		t.Fatal("Cmd/Ctrl+J did not open Git log drawer")
	}
	tt.Key(ui.Cmd, ui.KeyJ)
	if s.prefs.ShowChecks {
		t.Fatal("Cmd/Ctrl+J did not close Git log drawer")
	}

	tt.Key(ui.Cmd, ui.KeyK)
	if !s.paletteOpen {
		t.Fatal("Cmd/Ctrl+K did not open command palette")
	}
	tt.Key(ui.Cmd, ui.KeyK)
	if s.paletteOpen {
		t.Fatal("Cmd/Ctrl+K did not close command palette")
	}

	// Filter by project and active status
	viewContext.Post(func() { s.setFilterProject("proj-2") })
	tt.Frame()
	if act, set := s.splitInboxThreads(""); len(act) != 1 || act[0].ID != "thr-4" || len(set) != 1 || set[0].ID != "thr-5" {
		t.Fatalf("project filter split returned active=%v settled=%v", act, set)
	}
	viewContext.Post(func() {
		s.setFilterProject("")
		s.setFilterActiveOnly(true)
	})
	tt.Frame()
	if got := s.filteredInboxThreads(""); len(got) != 1 || got[0].ID != "thr-2" {
		t.Fatalf("active filter returned %v", got)
	}
	viewContext.Post(func() { s.setFilterActiveOnly(false) })
	tt.Frame()

	// Archive / Unarchive current session via Cmd/Ctrl+E (archive requires confirmation)
	if s.isSettled("thr-1") {
		t.Fatal("thr-1 should start active")
	}
	tt.Key(ui.Cmd, ui.KeyE)
	if !s.needsConfirm || s.isSettled("thr-1") {
		t.Fatal("Cmd/Ctrl+E should open archive confirmation dialog before archiving")
	}
	if err := tt.Click("确认归档"); err != nil {
		t.Fatalf("click confirm archive: %v", err)
	}
	if !s.isSettled("thr-1") {
		t.Fatal("confirming archive dialog did not archive thr-1")
	}
	if tt.HasText("已收尾") {
		t.Fatal("home sidebar must not render legacy 已收尾 section")
	}
	viewContext.Post(func() { s.setSettled("thr-1", false) })
	tt.Frame()
	if s.isSettled("thr-1") {
		t.Fatal("unarchiving thr-1 failed")
	}
	viewContext.Post(func() { s.setSelected("thr-1") })
	tt.Frame()
	// Running threads stay active even if marked archived
	viewContext.Post(func() { s.setSettled("thr-2", true) })
	tt.Frame()
	if s.isSettled("thr-2") {
		t.Fatal("running thread should remain active")
	}

	// Verify main workbench sidebar footer no longer shows local daemon status or runtime status strip
	if tt.HasText("本地") {
		t.Fatal("main workbench sidebar should not show local status badge (belongs in Settings)")
	}

	// Full-page Settings navigation, Bypass toggle, Save, and Escape exit
	tt.Key(ui.Cmd, ui.KeyComma)
	if !s.settings {
		t.Fatal("Cmd/Ctrl+, did not open Settings")
	}
	if err := tt.Click("Agent 供应商"); err != nil {
		t.Fatalf("click Agent providers nav: %v", err)
	}
	if s.settingsTab != 1 {
		t.Fatalf("expected settingsTab=1, got %d", s.settingsTab)
	}
	if err := tt.Click("超快"); err != nil {
		t.Fatalf("click Codex Ultrafast speed tier in Settings: %v", err)
	}
	if s.settingsDraft.ConfigFor("codex").ServiceTier != domain.TierUltrafast {
		t.Fatalf("expected codex draft speed tier ultrafast, got %s", s.settingsDraft.ConfigFor("codex").ServiceTier)
	}
	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("click Claude Code master list row: %v", err)
	}
	if s.settingsRuntime != "claude" {
		t.Fatalf("expected settingsRuntime=claude, got %q", s.settingsRuntime)
	}
	if err := tt.Click("需审批"); err != nil {
		t.Fatalf("click supervised mode: %v", err)
	}
	if s.settingsDraft.ConfigFor("claude").Mode != domain.ModeApprovalRequired {
		t.Fatalf("expected claude draft mode approval-required, got %s", s.settingsDraft.ConfigFor("claude").Mode)
	}
	if err := tt.Click("允许编辑"); err != nil {
		t.Fatalf("click auto-accept-edits mode: %v", err)
	}
	if s.settingsDraft.ConfigFor("claude").Mode != domain.ModeAutoAcceptEdits {
		t.Fatalf("expected claude draft mode auto-accept-edits, got %s", s.settingsDraft.ConfigFor("claude").Mode)
	}
	if err := tt.Click("完全访问"); err != nil {
		t.Fatalf("click full-access mode: %v", err)
	}
	if s.settingsDraft.ConfigFor("claude").Mode != domain.ModeFullAccess {
		t.Fatalf("expected claude draft mode full-access, got %s", s.settingsDraft.ConfigFor("claude").Mode)
	}
	tt.Key(0, ui.KeyEscape)
	if s.settings {
		t.Fatal("Escape did not close Settings workspace")
	}

	// Interactive Cindy v2 Model Picker -> 1-click select & auto-close -> open Quick Config Popover -> drag slider to Ultra
	viewContext.Post(func() { s.setModelPopOpen(true) })
	tt.Frame()
	if err := tt.Click("GPT-6.2-Astra"); err != nil {
		t.Fatalf("select GPT-6.2-Astra from model popover: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.Model != "gpt-6.2-astra" {
		t.Fatalf("model did not update to gpt-6.2-astra: %+v", cur)
	}
	if s.modelPopOpen {
		t.Fatalf("selecting model should immediately close model picker")
	}
	if err := tt.Click("执行 Agent · 高"); err != nil {
		t.Fatalf("open quick config popover for GPT-6.2-Astra: %v", err)
	}
	slInfo, ok := tt.AccessByRole(ui.RoleSlider, "思考等级")
	if !ok {
		t.Fatal("expected tactile thinking slider inside Quick Config popover")
	}
	cy := slInfo.Bounds.Y + slInfo.Bounds.H/2
	tt.Press(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.96, Y: cy}, 0)
	tt.Release(ui.Point{X: slInfo.Bounds.X + slInfo.Bounds.W*0.96, Y: cy})
	tt.Frame()
	if cur, ok := s.current(); !ok || cur.Effort != domain.EffortUltra {
		t.Fatalf("effort did not update to ultra: %+v", cur)
	}
	if tt.HasText("使用额度消耗更快") {
		t.Fatal("thinking deck must not show descriptive quota warning text (R-24)")
	}
	viewContext.Post(func() { s.setModelPickerEffortPopup("") })
	tt.Frame()

	// Right-zone quick pill reopens Quick Config popover cleanly + clicking step label restores effort
	if err := tt.Click("执行 Agent · Ultra"); err != nil {
		t.Fatalf("click quick effort pill: %v", err)
	}
	if s.modelEffortPopKey == "" || !tt.HasText("Ultra") {
		t.Fatalf("quick config popover did not reopen cleanly (key=%q)", s.modelEffortPopKey)
	}
	if err := tt.Click("高"); err != nil {
		t.Fatalf("click effort step label 高: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.Effort != domain.EffortHigh {
		t.Fatalf("clicking step label 高 did not update effort, got %q", cur.Effort)
	}
	viewContext.Post(func() {
		s.setModelPickerEffortPopup("")
		s.setModelPopOpen(false)
	})

	// Mid-session agent switching inside existing Codex thread: open picker, switch rail to Claude Code, select Claude Opus 5.5
	viewContext.Post(func() {
		s.setModelPopOpen(true)
		s.modelProviderTab = ""
		s.rxInit().modelProviderTab.Set("")
	})
	tt.Frame()
	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("click Claude Code rail button in existing session picker: %v", err)
	}
	if err := tt.Click("Claude Opus 5.5"); err != nil {
		t.Fatalf("select Claude Opus 5.5 mid-session: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.Runtime != "claude" || cur.Model != "opus" {
		t.Fatalf("mid-session agent switch did not update thread runtime/model: %+v", cur)
	}
	// Restore back to Codex GPT-6.2-Astra so subsequent speed/steer checks in this test keep working.
	rtBack, mBack := "codex", "gpt-6.2-astra"
	viewContext.Post(func() {
		s.updateThreadConfig(s.selected, &rtBack, &mBack, nil, nil, nil)
		s.setEffortPopOpen(false)
		s.setModelPopOpen(false)
	})
	tt.Frame()
	tt.Frame()

	// GPT-6.2-Astra does NOT support Ultrafast; switch back to GPT-6.2-Sol then use standalone toolbar Speed button (R-38)
	viewContext.Post(func() { s.setComposerSpeedMenuOpen(true) })
	tt.Frame()
	if tt.HasText("超快") {
		t.Fatal("GPT-6.2-Astra should not offer Ultrafast speed tier")
	}
	viewContext.Post(func() {
		s.setComposerSpeedMenuOpen(false)
		mSol := "gpt-6.2-sol"
		s.updateThreadConfig(s.selected, &rtBack, &mSol, nil, nil, nil)
		s.setComposerSpeedMenuOpen(true)
	})
	tt.Frame()
	if err := tt.Click("超快"); err != nil {
		t.Fatalf("select Ultrafast from standalone toolbar speed popover: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierUltrafast {
		t.Fatalf("speed tier did not update to ultrafast: %+v", cur)
	}
	viewContext.Post(func() { s.setComposerSpeedMenuOpen(true) })
	tt.Frame()
	if err := tt.Click("标准"); err != nil {
		t.Fatalf("select Standard from standalone toolbar speed popover: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierStandard {
		t.Fatalf("speed tier did not update to explicit standard: %+v", cur)
	}
	viewContext.Post(func() {
		s.setComposerSpeedMenuOpen(false)
		s.setModelPopOpen(false)
	})
	tt.Frame()

	// Usage metrics parsing backwards compatibility (legacy integer vs structured JSON)
	if m, ok := domain.ParseUsage("14820"); !ok || m.TotalTokens != 14820 || m.TokensPerSec != 0 {
		t.Fatalf("legacy ParseUsage failed: %+v ok=%v", m, ok)
	}
	if m, ok := domain.ParseUsage(domain.MarshalUsage(domain.UsageMetrics{
		TotalTokens: 14820, OutputTokens: 1240, TokensPerSec: 142.6, DurationMs: 8700,
	})); !ok || m.TotalTokens != 14820 || m.OutputTokens != 1240 || m.TokensPerSec < 142 {
		t.Fatalf("structured ParseUsage failed: %+v ok=%v", m, ok)
	}

	// New Session Canvas + Unified Multi-Provider Model Picker
	tt.Key(ui.Cmd, ui.KeyN)
	if !s.composingNew {
		t.Fatal("Cmd/Ctrl+N did not enter new session canvas")
	}
	viewContext.Post(func() { s.setNewModelPopOpen(true) })
	tt.Frame()
	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("filter Claude Code on provider rail: %v", err)
	}
	if err := tt.Click("Claude Sonnet 5.5"); err != nil {
		t.Fatalf("pick Claude Sonnet 5.5 from unified new-session picker: %v", err)
	}
	if s.newRuntime != "claude" || s.newModel != "sonnet" {
		t.Fatalf("unified picker did not switch runtime+model: rt=%q model=%q", s.newRuntime, s.newModel)
	}
	viewContext.Post(func() {
		s.setNewComposerDraft("检查登录鉴权流程并补全单元测试")
		s.sendNewSession()
	})
	tt.Frame()
	if s.composingNew {
		t.Fatal("sendNewSession did not transition into the created session")
	}
	if cur, ok := s.current(); !ok || cur.Runtime != "claude" || cur.Model != "sonnet" || cur.PermissionMode != domain.ModeBypass {
		t.Fatalf("created session did not inherit claude model and settings bypass mode: %+v", cur)
	}

	// In-app one-click install directly from Settings (and cancel)
	viewContext.Post(func() { s.openSettings(1, "agy") })
	tt.Frame()
	if err := tt.Click("一键安装"); err != nil {
		t.Fatalf("click one-click install for AGY: %v", err)
	}
	if s.installJobs["agy"].State != app.InstallRunning {
		t.Fatalf("expected AGY install state running, got %+v", s.installJobs["agy"])
	}
	tt.Frame()
	if err := tt.Click("取消安装"); err != nil {
		t.Fatalf("click cancel install for AGY: %v", err)
	}
	if s.installJobs["agy"].State != app.InstallCancelled {
		t.Fatalf("expected AGY install state cancelled, got %+v", s.installJobs["agy"])
	}
	viewContext.Post(func() { s.setSettingsOpen(false) })
	tt.Frame()

	// Spotlight Add Project & Fast Directory Picker interactions
	viewContext.Post(func() { s.pickProject() })
	tt.Frame()
	if !s.picker.open || s.picker.mode != pickerModeSources {
		t.Fatalf("pickProject did not open Spotlight sources modal: %+v", s.picker)
	}
	if err := tt.Click("本地文件夹"); err != nil {
		t.Fatalf("click local folder source: %v", err)
	}
	if s.picker.mode != pickerModeLocal {
		t.Fatalf("expected pickerModeLocal, got %d", s.picker.mode)
	}
	// Seed cached folder entries so UI test clicks deterministically without external disk assumptions
	viewContext.Post(func() {
		s.picker.pathInput = "D:/code"
		s.putDirCache(cacheKeyForDir(filepath.FromSlash("D:/")), &cachedDirListing{
			entries: []cachedDirEntry{{name: "code", lowerName: "code"}}, fetchedAt: time.Now(),
		})
		s.syncPickerSignals()
		s.refreshDirBrowser(false)
	})
	tt.Frame()
	if err := tt.Click("code"); err != nil {
		t.Fatalf("click directory row to drill in: %v", err)
	}
	if s.picker.pathInput != "D:/code/" {
		t.Fatalf("expected drilled path D:/code/, got %q", s.picker.pathInput)
	}
	if err := tt.Click("返回"); err != nil {
		t.Fatalf("click back to sources: %v", err)
	}
	if s.picker.mode != pickerModeSources {
		t.Fatalf("expected return to pickerModeSources, got %d", s.picker.mode)
	}
	if err := tt.Click("GitHub 仓库"); err != nil {
		t.Fatalf("click GitHub repository source: %v", err)
	}
	if s.picker.mode != pickerModeGitHub {
		t.Fatalf("expected pickerModeGitHub, got %d", s.picker.mode)
	}
	viewContext.Post(func() { s.closeProjectPicker() })
	tt.Frame()

	// Queue & Steering Messages interactions: queue, collapse/expand, inline edit, promote-to-steer, cancel
	thread := s.snapshot.Threads[1] // sendNewSession prepended a thread.
	q1 := domain.Run{ID: "ui-q-1", ThreadID: thread.ID, Kind: "agent", State: domain.Queued, Input: "第一条排队消息", CreatedAt: time.Now()}
	q2 := domain.Run{ID: "ui-q-2", ThreadID: thread.ID, Kind: "agent", State: domain.Queued, Input: "第二条排队消息", CreatedAt: time.Now()}
	viewContext.Post(func() {
		s.selectThread(thread)
		s.snapshot.Runs[0].State = domain.Running
		s.snapshot.Runs[0].ThreadID = s.selected
		s.snapshot.Runs = append([]domain.Run{q2, q1}, s.snapshot.Runs...)
		s.runsChanged()
		s.syncRunsSignals()
	})
	tt.Frame()
	tt.Frame()
	if got := s.queuedAgentRuns(s.selected); len(got) != 2 || got[0].ID != "ui-q-1" || got[1].ID != "ui-q-2" {
		t.Fatalf("unexpected FIFO queued runs: %+v", got)
	}
	// Collapse & expand queue stack
	if err := tt.Click("收起"); err != nil {
		t.Fatalf("click collapse queue: %v", err)
	}
	if !s.session(s.selected).queueCollapsed {
		t.Fatal("queue did not collapse")
	}
	if err := tt.Click("展开"); err != nil {
		t.Fatalf("click expand queue: %v", err)
	}
	if s.session(s.selected).queueCollapsed {
		t.Fatal("queue did not expand")
	}
	// Inline edit queued message + save
	vSel := s.session(s.selected)
	viewContext.Post(func() {
		s.startEditQueued(vSel, q1)
		vSel.setEditingQueue(q1.ID, "第一条排队消息（已修改）")
	})
	tt.Frame()
	if err := tt.Click("保存"); err != nil {
		t.Fatalf("save edited queued message: %v", err)
	}
	if got := s.queuedAgentRuns(s.selected); len(got) != 2 || got[0].Input != "第一条排队消息（已修改）" {
		t.Fatalf("edited queued message did not persist: %+v", got)
	}
	// Promote first queued message to live Codex steering message
	if err := tt.Click("立即发送"); err != nil {
		t.Fatalf("click send now / promote to steer: %v", err)
	}
	if got := s.queuedAgentRuns(s.selected); len(got) != 1 || got[0].ID != "ui-q-2" {
		t.Fatalf("promoted queued message was not removed from queue: %+v", got)
	}
	foundSteer := false
	for _, e := range vSel.history {
		if e.Kind == "steer" && e.Text == "第一条排队消息（已修改）" {
			foundSteer = true
			break
		}
	}
	if !foundSteer {
		t.Fatalf("promoted message did not create steer entry in history: %+v", vSel.history)
	}
	// Remove remaining queued message cleanly
	if err := tt.Click("取消排队"); err != nil {
		t.Fatalf("click remove queued message: %v", err)
	}
	if got := s.queuedAgentRuns(s.selected); len(got) != 0 {
		t.Fatalf("expected empty queue after cancel, got %+v", got)
	}

	// Verify AI logos resolve without error for every supported runtime & tool
	for _, id := range []string{"codex", "openai", "claude", "gemini", "agy", "chrome", "git"} {
		if aiBrandSVG(id, true) == nil {
			t.Fatalf("missing color AI logo for %s", id)
		}
		if aiBrandSVG(id, false) == nil {
			t.Fatalf("missing mono AI logo for %s", id)
		}
	}
}

func TestCleanReasoningTitle(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"**我先跑离线回归检查**", "我先跑离线回归检查"},
		{"**Comparing baseline test behavior**\nNext detail line", "Comparing baseline test behavior"},
		{"### **Preparing** `read-only` type-check", "Preparing read-only type-check"},
		{"**Checking** `foo_bar.go`", "Checking foo_bar.go"},
		{"\n  - *Investigating auth flow*  ", "Investigating auth flow"},
	}
	for _, tc := range cases {
		if got := cleanReasoningTitle(tc.in); got != tc.want {
			t.Errorf("cleanReasoningTitle(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestWorkDurationDividerAndFolding(t *testing.T) {
	if got := formatWorkDuration(56*time.Second, true, false); got != "56 秒" {
		t.Fatalf("zh 56s = %q", got)
	}
	if got := formatWorkDuration(72*time.Second, true, false); got != "1 分 12 秒" {
		t.Fatalf("zh 72s = %q", got)
	}
	if got := formatWorkDuration(56*time.Second, false, false); got != "56s" {
		t.Fatalf("en 56s = %q", got)
	}

	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{{
		ID:         "run-settled",
		ThreadID:   s.selected,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-57 * time.Second),
		StartedAt:  now.Add(-56 * time.Second),
		FinishedAt: now,
	}}
	s.session(s.selected).history = []domain.Entry{
		{Seq: 1, ID: "rs/input", RunID: "run-settled", Kind: "input", Title: "User", Text: "继续"},
		{Seq: 2, ID: "rs/think", RunID: "run-settled", Kind: "reasoning", Title: "Thinking", Status: "completed", Text: "**检查回归测试**"},
		{Seq: 3, ID: "rs/tool1", RunID: "run-settled", Kind: "tool", Title: `Shell · /bin/zsh -lc "cat README.md"`, Status: "completed (0)", Text: "ok"},
		{Seq: 4, ID: "rs/asst1", RunID: "run-settled", Kind: "assistant", Title: "Codex", Status: "completed", Text: "我先看一下文档。"},
		{Seq: 5, ID: "rs/asst2", RunID: "run-settled", Kind: "assistant", Title: "Codex", Status: "completed", Text: "所有检查均已通过。"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Settled turn folds intermediate process (reasoning + tools) inside '已工作 56 秒' keeping ONLY final replies visible!
	if !tt.HasText("已工作 56 秒") {
		t.Fatal("expected settled turn tool-bar divider label '已工作 56 秒'")
	}
	if !tt.HasText("我先看一下文档。") || !tt.HasText("所有检查均已通过。") {
		t.Fatal("expected final assistant replies immediately visible inline")
	}
	if tt.HasText("检查回归测试") || tt.HasText("README.md") {
		t.Fatal("expected intermediate reasoning & tool step collapsed inside '已工作 56 秒' by default")
	}

	// Clicking "已工作 56 秒" must smoothly expand the folded reasoning & collapsed tool bar
	// without dumping raw tool names until the user clicks "调用了 1 个工具".
	if err := tt.Click("已工作 56 秒"); err != nil {
		t.Fatalf("click '已工作 56 秒' disclosure: %v", err)
	}
	if !tt.HasText("检查回归测试") || !tt.HasText("调用了 1 个工具") || tt.HasText("README.md") {
		t.Fatalf("expanding '已工作 56 秒' should reveal reasoning + collapsed '调用了 1 个工具' bar (hiding raw tool name), texts=%v", tt.Texts())
	}
	if err := tt.Click("调用了 1 个工具"); err != nil {
		t.Fatalf("click '调用了 1 个工具' disclosure: %v", err)
	}
	if !tt.HasText("README.md") {
		t.Fatal("expanding '调用了 1 个工具' did not reveal underlying tool step")
	}
}

func TestSettingsKeepsComposerInactive(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals = nil
	v := s.session(s.selected)
	const draft = "Keep this draft open"
	v.draft = draft
	tt := ui.NewTester(s.view, 1160, 640)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if err := tt.Click(s.tr("Message")); err != nil {
		t.Fatal(err)
	}

	runs := len(s.snapshot.Runs)
	tt.Key(ui.Cmd, ui.KeyComma)
	if !s.settings {
		t.Fatal("settings did not open")
	}
	tt.Key(0, ui.KeyEnter)
	if v.draft != draft || len(s.snapshot.Runs) != runs {
		t.Fatal("Enter reached the composer while settings was open")
	}

	tt.Key(ui.Cmd, ui.KeyComma)
	if s.settings {
		t.Fatal("settings did not close")
	}
	tt.Key(0, ui.KeyEnter)
	if v.draft != "" || len(s.snapshot.Runs) != runs+1 {
		t.Fatal("composer focus was not restored after closing settings")
	}
}

func TestComposerMessageLaunch(t *testing.T) {
	const message = "检查消息发送时的动效。"
	for _, tc := range []struct {
		name   string
		reduce bool
	}{
		{"click", false},
		{"keyboard-reduced-motion", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance = "light"
			s.prefs.ShowChecks, s.prefs.ShowWorkspace = false, false
			s.snapshot.Approvals = nil
			v := s.session(s.selected)
			v.draft = message
			tt, viewContext := newUITesterWithContext(s.view, 1160, 640)
			tt.SetPreferences(ui.Preferences{ReduceMotion: tc.reduce, TextScale: 1})
			tt.Frame()
			if tc.reduce {
				if err := tt.Click(s.tr("Message")); err != nil {
					t.Fatal(err)
				}
				tt.Key(ui.Cmd, ui.KeyEnter)
			} else if err := tt.Click(s.tr("Send")); err != nil {
				t.Fatal(err)
			}
			tt.Advance(24 * time.Millisecond)
			launch := v.sentMessage
			inFlight, ok := tt.Find(message)
			if v.draft != "" || launch.runID == "" || launch.startedAt.IsZero() || !ok {
				t.Fatalf("expected the sent message to leave the composer and animate: %+v", launch)
			}

			tt.Advance(110 * time.Millisecond)
			if v.sentMessage.acceptedAt.IsZero() != tc.reduce {
				t.Fatal("reduced motion should settle after the fade, while the launch is still moving")
			}
			tt.Advance(messageLaunchDuration)
			settled, ok := tt.Find(message)
			if !ok || !v.sentMessage.acceptedAt.IsZero() {
				t.Fatalf("expected the sent message to settle in the queue: %+v", v.sentMessage)
			}
			composer, ok := tt.Find(s.tr("Message"))
			if !ok || composer.Y-settled.Y-settled.H < 50 || composer.Y-settled.Y-settled.H > 120 {
				t.Fatalf("expected a compact lifted landing above the composer: message y=%v h=%v, composer y=%v (gap=%.1f)", settled.Y, settled.H, composer.Y, composer.Y-settled.Y-settled.H)
			}
			if tc.reduce {
				if inFlight.Y != settled.Y {
					t.Fatalf("reduced motion moved the message from y=%v to y=%v", inFlight.Y, settled.Y)
				}
				return
			}
			if inFlight.Y <= settled.Y+28 {
				t.Fatalf("message did not travel upward from y=%v to y=%v", inFlight.Y, settled.Y)
			}

			// Dispatching an already sent item must not replay the composer animation.
			run := s.snapshot.Runs[0]
			run.State = domain.Completed
			viewContext.Post(func() {
				s.snapshot.Runs[0] = run
				s.runsChanged()
				s.syncRunsSignals()
				mergeUITestHistory(v, "", domain.Entry{
					Seq: 6, ID: run.ID + "/input", RunID: run.ID,
					Kind: "input", Title: "User", Text: run.Input,
				})
			})
			tt.Frame()
			persisted, ok := tt.Find(message)
			if !v.sentMessage.acceptedAt.IsZero() || !ok {
				t.Fatal("dispatch must leave the message settled in the timeline")
			}
			if composer.Y-persisted.Y-persisted.H < 40 {
				t.Fatalf("dispatch lost compact landing above composer: y=%v, queued y=%v", persisted.Y, settled.Y)
			}

			// Opening the drawer animates it into view and reduces the height available for the landing.
			viewContext.Post(func() { s.setShowChecks(true) })
			tt.Frame()
			tt.Advance(250 * time.Millisecond)
			tt.Frame()
			if v.sentMessage.lift != 0 || !tt.HasText(message) {
				t.Fatalf("expected the sent message to stay visible in the shorter pane, lift=%v", v.sentMessage.lift)
			}

			// Once the assistant replies to the sent message, the send lift must release
			// so finished replies sit cleanly right above the composer without excessive whitespace.
			viewContext.Post(func() {
				s.setShowChecks(false)
				mergeUITestHistory(v, "", domain.Entry{
					Seq: 7, ID: run.ID + "/asst", RunID: run.ID,
					Kind: "assistant", Title: "AGY", Status: "completed",
					Text: "已完成提交并核对远端分支状态。",
				})
			})
			tt.Frame()
			tt.Advance(250 * time.Millisecond)
			tt.Frame()
			if v.sentMessage.lift != 0 {
				t.Fatalf("expected sentMessage.lift to release once assistant replies, got lift=%v", v.sentMessage.lift)
			}
			replyRect, okReply := tt.Find("已完成提交并核对远端分支状态。")
			compAfter, okComp := tt.Find(s.tr("Message"))
			if !okReply || !okComp {
				t.Fatalf("missing settled reply or composer rect (reply=%v comp=%v)", okReply, okComp)
			}
			// compAfter.Y is the TextArea top (~14px inside the composer card); verify Codex-style breathing gap (~50-85px to TextArea, ~36-70px to card border).
			gapToInput := compAfter.Y - (replyRect.Y + replyRect.H)
			if gapToInput > 90 || gapToInput < 36 {
				t.Fatalf("expected Codex-style resting gap above composer after reply, got %.1fpx (replyBottom=%.1f inputY=%.1f atEnd=%v scrollY=%.1f)", gapToInput, replyRect.Y+replyRect.H, compAfter.Y, v.listPinnedEnd, v.timelineScroll.Y())
			}
		})
	}
}

func TestFloatingFrostedComposerPassThrough(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance = appearance
			s.prefs.ShowChecks = false
			s.prefs.ShowWorkspace = false
			s.snapshot.Approvals = nil
			now := time.Now().UTC()
			s.snapshot.Runs = []domain.Run{
				{ID: "r1", ThreadID: s.selected, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-90 * time.Second), FinishedAt: now.Add(-60 * time.Second)},
				{ID: "r2", ThreadID: s.selected, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-45 * time.Second), FinishedAt: now.Add(-10 * time.Second)},
				{ID: "q1", ThreadID: s.selected, Kind: "agent", State: domain.Queued, Input: "顺便检查一下 dark mode 样式", CreatedAt: now},
				{ID: "q2", ThreadID: s.selected, Kind: "agent", State: domain.Queued, Input: "最后跑一下完整回归测试", CreatedAt: now},
			}
			s.session(s.selected).history = []domain.Entry{
				{Seq: 1, ID: "r1/in", RunID: "r1", Kind: "input", Title: "User", Text: "帮我梳理整个项目的架构、关键模块和最近改动"},
				{Seq: 2, ID: "r1/asst", RunID: "r1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "核心模块分布在以下目录：\n\n- `cmd/akivli/main.go`：桌面 GUI 与守护进程生命周期管理。\n- `internal/app/handoff.go`：跨 Agent 会话转换与增量同步引擎。\n- `internal/ui/chat.go`：时间线、折叠耗时分割线与悬浮磨砂输入框。\n\n```go\nfunc capture(command ...string) ([]byte, error) {\n    return exec.Command(command[0], command[1:]...).CombinedOutput()\n}\n```"},
				{Seq: 3, ID: "r2/in", RunID: "r2", Kind: "input", Title: "User", Text: "再把每个关键文件的边界情况列一下，确保滚动内容足够长可以穿过悬浮输入框和底部按钮"},
				{Seq: 4, ID: "r2/asst", RunID: "r2", Kind: "assistant", Title: "Claude Code", Status: "completed", Text: "已核查所有边界情况：\n\n1. 主程序退出时通过 `stdin` 管道通知后台守护进程立即退出，不留孤儿进程。\n2. 历史会话切换 Agent 后首次自动打包 `<session_handoff>`，切回原 Agent 仅做增量补齐。\n3. 列表底部预留悬浮输入框高度，向上滚动时内容可从底部按钮两侧与磨砂玻璃输入框背后自然穿过。\n\n```ts\nexport interface FloatingGlassComposer {\n  blurRadius: number;\n  passThroughOuter: boolean;\n  scrollThroughContent: true;\n}\n```\n\n所有单元测试均已通过，可以继续下一步优化。"},
			}
			tt := ui.NewTester(s.view, 1280, 760)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			// Scroll back up to the top so message cards visibly scroll behind the floating frosted composer & pill!
			s.session(s.selected).timelineScroll.ScrollTo(0, 0)
			tt.Frame()
			tt.Frame()
			if !tt.HasText("滚动到底部 · 2 条已排队") {
				t.Fatalf("expected floating jump-to-bottom pill with queue count when scrolled up")
			}
		})
	}
}

func TestToolCardMultiLineAndLightbulbIcon(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{{
		ID:        "run-ml",
		ThreadID:  s.selected,
		Kind:      "agent",
		State:     domain.Running,
		StartedAt: now.Add(-18 * time.Second),
	}}
	v := s.session(s.selected)
	v.history = []domain.Entry{
		{Seq: 1, ID: "ml/in", RunID: "run-ml", Kind: "input", Title: "User", Text: "检查一下这个项目的安全配置和路由"},
		{Seq: 2, ID: "ml/think", RunID: "run-ml", Kind: "reasoning", Title: "Thinking", Status: "completed", Text: "**核查 .env.local 与登录路由注册情况**\n先检查 git 追踪的环境变量与 v-html 使用位置。"},
		{
			Seq:    3,
			ID:     "ml/t1",
			RunID:  "run-ml",
			Kind:   "tool",
			Title:  "Shell · /bin/zsh -lc \"git show HEAD:.env.local | python3 -c 'import sys\nfor i, line in enumerate(sys.stdin, 1):\n    val = line.strip()\n    print(i, val)'\"",
			Status: "failed (1)",
			Text:   "\n  File \"<string>\", line 4\n    SyntaxError: f-string expression part cannot include a backslash\n.gitignore:15:*.local  .env.local\n",
		},
		{
			Seq:    4,
			ID:     "ml/t2",
			RunID:  "run-ml",
			Kind:   "tool",
			Title:  "Shell · /bin/zsh -lc \"rg -n 'getDefenceScenarios\\\\(' src\nnl -ba src/router/base/index.ts | sed -n '24,50p'\nnl -ba src/views/UserLogin.vue | sed -n '1,65p'\nrg -n 'v-html' src\"",
			Status: "completed (0)",
			Text:   "56 .main {\n57   width: 368px;\n58   height: 460px;\n59   background: #FFFFFF;\n60   border-radius: 20px;\n}\nsrc/views/components/MirrorRelease/InstanceTable.vue:199: <span v-html=\"formatLogLine(line)\"></span>",
		},
		{
			Seq:    5,
			ID:     "ml/t3",
			RunID:  "run-ml",
			Kind:   "tool",
			Title:  `Shell · /bin/zsh -lc "node -e 'console.log(123)'"`,
			Status: "completed (0)",
			Text:   "123",
		},
	}
	// Pre-expand live work bar, group, and both multi-line tools to inspect unified terminal cards & labels
	v.expanded[workSegmentKey("run-ml", 0)] = true
	v.expanded["ml/t1/group"] = true
	v.expanded["ml/t1"] = true
	v.expanded["ml/t2"] = true

	tt := ui.NewTester(s.view, 1180, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Ensure search pattern never shows quadruple-escaped backslashes `\\\\(`
	if tt.HasText(`\\\\(`) {
		t.Fatal("tool label leaked double-escaped backslashes")
	}
	if !tt.HasText("等 4 条命令") {
		t.Fatal("expected compound 4-line shell script to indicate multi-command count")
	}
	if !tt.HasText("退出码 1") {
		t.Fatal("expanded failed tool row should show exit code 1")
	}
	if !tt.HasText("核查 .env.local 与登录路由注册情况") {
		t.Fatal("expected cleaned reasoning heading")
	}
}

func TestTimelineVirtualizesExpandedTools(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	finished := time.Now()
	const runID = "scroll-tools"
	s.snapshot.Runs = []domain.Run{
		{ID: runID, ThreadID: s.selected, Kind: "agent", State: domain.Completed, StartedAt: finished.Add(-12 * time.Second), FinishedAt: finished},
	}
	v := s.session(s.selected)
	v.history = []domain.Entry{{Seq: 1, ID: "scroll-input", RunID: runID, Kind: "input", Text: "检查日志"}}
	for i := range 120 {
		v.history = append(v.history, domain.Entry{
			Seq: int64(i + 2), ID: fmt.Sprintf("scroll-file-%03d", i), RunID: runID,
			Kind: "tool", Title: "Read", Status: "completed", Text: fmt.Sprintf(`{"path":"log-%03d.txt"}`, i),
		})
	}
	v.history = append(v.history, domain.Entry{Seq: 122, ID: "scroll-reply", RunID: runID, Kind: "assistant", Text: "日志已检查。"})

	tt, viewContext := newUITesterWithContext(s.view, 1000, 720)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if err := tt.Click("已工作 12 秒"); err != nil {
		t.Fatal(err)
	}
	if err := tt.Click("调用了 120 个工具"); err != nil {
		t.Fatal(err)
	}
	if !tt.HasText("log-000.txt") || tt.HasText("log-119.txt") {
		t.Fatal("the expanded tool segment should virtualize and build nearby tools only")
	}

	before := v.timelineScroll.Y()
	tt.Scroll(ui.Point{X: 640, Y: 360}, 0, 5000)
	if !tt.HasText("log-119.txt") || tt.HasText("log-000.txt") {
		t.Fatal("scrolling should realize the later tools and release the earlier ones")
	}
	if v.timelineScroll.Y() <= before || v.scrollUntil.IsZero() {
		t.Fatal("the floating composer should track timeline scrolling")
	}
	lastTool := v.history[len(v.history)-2]
	lastTool.Text = `{"path":"updated-log.txt"}`
	viewContext.Post(func() { mergeUITestHistory(v, "", lastTool) })
	tt.Frame()
	if !tt.HasText("updated-log.txt") || tt.HasText("log-119.txt") {
		t.Fatal("the visible tool row should update when history changes")
	}
}

func TestLiveStatusInlineUnderWorkDivider(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == s.selected {
			s.snapshot.Threads[i].Runtime = "agy"
			s.snapshot.Threads[i].Model = "gemini-3-pro"
		}
	}
	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{{
		ID:        "run-live-agy",
		ThreadID:  s.selected,
		Kind:      "agent",
		State:     domain.Running,
		StartedAt: now.Add(-17 * time.Second),
	}}
	s.session(s.selected).history = []domain.Entry{
		{Seq: 1, ID: "la/in", RunID: "run-live-agy", Kind: "input", Title: "User", Text: "继续分析"},
	}

	tt := ui.NewTester(s.view, 1180, 680)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// V1 Breathing Trace: quiet agent identity header + sole bottom NowLine (status + Esc 中断,
	// with no duration shown on thinking and no duplicate "正在工作 …" divider above it).
	status, okStatus := tt.AccessNamed("思考中")
	stop, okStop := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStatus || !okStop {
		t.Fatalf("expected V1 NowLine with status and Esc 中断 (status=%v stop=%v)", okStatus, okStop)
	}
	if tt.HasText("17s") {
		t.Fatal("thinking row must not display duration")
	}
	if tt.HasText("正在工作 17 秒") {
		t.Fatal("live turn must not render a second \"正在工作\" header above the live row")
	}
	if dy := (stop.Bounds.Y + stop.Bounds.H/2) - (status.Bounds.Y + status.Bounds.H/2); dy < -4 || dy > 4 || stop.Bounds.X <= status.Bounds.X {
		t.Fatalf("expected Esc 中断 on the same NowLine row right of status, got status=%+v stop=%+v", status.Bounds, stop.Bounds)
	}
	if in, ok := tt.AccessNamed("继续分析"); ok {
		if dy := status.Bounds.Y - (in.Bounds.Y + in.Bounds.H); dy < 0 || dy > 140 {
			t.Fatalf("expected V1 NowLine directly below the turn header & prompt, got prompt=%+v status=%+v", in.Bounds, status.Bounds)
		}
	}
}

func TestInterruptedToolsStopSpinningAndCompactResultNotices(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil

	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{
		{
			ID:         "run-int-1",
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      domain.Interrupted,
			StartedAt:  now.Add(-8 * time.Minute),
			FinishedAt: now.Add(-3*time.Minute - 8*time.Second),
		},
		{
			ID:         "run-fail-short",
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      domain.Failed,
			StartedAt:  now.Add(-3 * time.Minute),
			FinishedAt: now.Add(-90 * time.Second),
		},
		{
			ID:         "run-int-tools",
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      domain.Interrupted,
			StartedAt:  now.Add(-80 * time.Second),
			FinishedAt: now.Add(-11 * time.Second),
		},
		{
			ID:         "run-fail-long",
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      domain.Failed,
			StartedAt:  now.Add(-10 * time.Second),
			FinishedAt: now.Add(-4 * time.Second),
		},
		{
			ID:         "run-done",
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      domain.Completed,
			StartedAt:  now.Add(-3 * time.Second),
			FinishedAt: now.Add(-1 * time.Second),
		},
		{
			ID:        "run-live-check",
			ThreadID:  "other-thread",
			Kind:      "agent",
			State:     domain.Running,
			StartedAt: now,
		},
	}

	// Unit checks for classifyToolEntry & summarizeToolGroup
	legacyInFlight := domain.Entry{
		ID:     "t-legacy",
		RunID:  "run-int-tools",
		Kind:   "tool",
		Title:  "read_file",
		Status: "inProgress",
		Text:   "{\"Path\":\"/Users/dev/project/internal/ui/chat.go\",\"StartLine\":1}\npackage ui\n",
	}
	ptLegacy := s.classifyToolEntry(legacyInFlight)
	if ptLegacy.IsRunning {
		t.Fatal("legacy inProgress tool on interrupted run must NOT keep spinning")
	}
	if !ptLegacy.IsInterrupted {
		t.Fatal("legacy inProgress tool on interrupted run must be marked IsInterrupted")
	}
	if ptLegacy.Label != "读取 chat.go" || ptLegacy.FileKey != "/Users/dev/project/internal/ui/chat.go" {
		t.Fatalf("expected AGY PascalCase Path extraction with trailing output, got label=%q fileKey=%q", ptLegacy.Label, ptLegacy.FileKey)
	}

	doneLegacy := legacyInFlight
	doneLegacy.RunID = "run-done"
	ptDone := s.classifyToolEntry(doneLegacy)
	if ptDone.IsRunning || ptDone.IsInterrupted {
		t.Fatalf("completed run tool must not spin or show interrupted, got %+v", ptDone)
	}

	liveTool := legacyInFlight
	liveTool.RunID = "run-live-check"
	ptLive := s.classifyToolEntry(liveTool)
	if !ptLive.IsRunning || ptLive.IsInterrupted {
		t.Fatalf("active running run tool should remain live, got %+v", ptLive)
	}

	// Render full chat view matching the user's screenshots (short interrupt, short fail, handoff, interrupted tools, long multi-line error)
	v := s.session(s.selected)
	v.history = []domain.Entry{
		{Seq: 1, ID: "r1/in", RunID: "run-int-1", Kind: "input", Title: "User", Text: "检查一下代码结构"},
		{Seq: 2, ID: "r1/res", RunID: "run-int-1", Kind: "result", Status: string(domain.Interrupted), Text: "Codex confirmed interruption."},
		{Seq: 3, ID: "r2/in", RunID: "run-fail-short", Kind: "input", Title: "User", Text: "继续"},
		{Seq: 4, ID: "r2/res", RunID: "run-fail-short", Kind: "result", Status: string(domain.Failed), Text: "User acknowledged the unknown outcome. The original turn was not replayed."},
		{Seq: 5, ID: "h1", Kind: "handoff", Title: "codex->agy", Status: "completed"},
		{Seq: 6, ID: "r3/in", RunID: "run-int-tools", Kind: "input", Title: "User", Text: "继续分析"},
		{Seq: 7, ID: "r3/t1", RunID: "run-int-tools", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/main.go"}` + "\npackage main"},
		{Seq: 8, ID: "r3/t2", RunID: "run-int-tools", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/router.go"}` + "\npackage main"},
		{Seq: 9, ID: "r3/t3", RunID: "run-int-tools", Kind: "tool", Title: "read_file", Status: "inProgress", Text: `{"Path":"/repo/src/handler.go"}`},
		{Seq: 10, ID: "r3/res", RunID: "run-int-tools", Kind: "result", Status: string(domain.Interrupted), Text: "The managed provider process exited after interruption."},
		{Seq: 11, ID: "r4/in", RunID: "run-fail-long", Kind: "input", Title: "User", Text: "部署验证"},
		{Seq: 12, ID: "r4/res", RunID: "run-fail-long", Kind: "result", Status: string(domain.Failed), Text: "Provider API request failed (HTTP 429 Too Many Requests): rate limit exceeded for workspace model quota.\nRetry-After: 30s — please wait briefly or switch to another provider."},
	}
	// Expand the interrupted turn's work header AND its tool segment to verify flat tools, no spinner, and clean "已中断" badges
	v.expanded["work-hdr/run-int-tools"] = true
	v.expanded["work-seg/run-int-tools/0"] = true

	tt := ui.NewTester(s.view, 1180, 920)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if !tt.HasText("已读取 main.go") || !tt.HasText("已读取 router.go") || !tt.HasText("已读取 handler.go") {
		t.Fatalf("expected interrupted turn tool segment to render all 3 flat read rows, got texts=%v", tt.Texts())
	}
	if !tt.HasText("已中断") || !tt.HasText("继续") {
		t.Fatal("expected interrupted step and V1 interrupted continuation bar ('已中断' + '继续')")
	}
	if tt.HasText("正在读取") {
		t.Fatal("interrupted run must not show live '正在读取' text")
	}
	if !tt.HasText("已跳过未确认回合") || !tt.HasText("已停止当前执行") {
		t.Fatalf("expected compact localized result notices, got texts=%v", tt.Texts())
	}
	// "已中断当前回合" only restates the bar's own "已中断" lead label, so it is dropped
	// instead of reading "已中断 4 分 52 秒 · 已中断当前回合".
	if tt.HasText("已中断当前回合") {
		t.Fatalf("interrupted bar must not repeat the interruption in its note, got texts=%v", tt.Texts())
	}

}

func TestLiveStatusAboveToolsAndSettledTurnNeverFoldsFinalOutput(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == s.selected {
			s.snapshot.Threads[i].Runtime = "agy"
			s.snapshot.Threads[i].Model = "gemini-4-neon"
		}
	}

	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{
		{
			ID:         "run-settled-legacy-agy",
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      domain.Completed,
			StartedAt:  now.Add(-3 * time.Minute),
			FinishedAt: now.Add(-70 * time.Second),
		},
		{
			ID:        "run-live-tools",
			ThreadID:  s.selected,
			Kind:      "agent",
			State:     domain.Running,
			StartedAt: now.Add(-24 * time.Second),
		},
	}

	v := s.session(s.selected)
	v.history = []domain.Entry{
		// Settled turn simulating legacy out-of-order AGY DB records where final report (`agy-reply`) had Seq BEFORE tools!
		{Seq: 1, ID: "s1/in", RunID: "run-settled-legacy-agy", Kind: "input", Title: "User", Text: "审查一下整体代码隐患"},
		{Seq: 2, ID: "s1/agy-reply", RunID: "run-settled-legacy-agy", Kind: "assistant", Title: "AGY", Status: "completed", Text: "### 核心逻辑与稳定性隐患\n- `axios.ts` 拦截器漏写了 `return`，会导致业务错误码校验不可达。\n- `guard.ts` 权限检查未忽略 query 参数，存在绕过风险。"},
		{Seq: 3, ID: "s1/t1", RunID: "run-settled-legacy-agy", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/axios.ts"}` + "\nexport default axios"},
		{Seq: 4, ID: "s1/t2", RunID: "run-settled-legacy-agy", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/guard.ts"}` + "\nexport function guard() {}"},
		{Seq: 5, ID: "s1/t3", RunID: "run-settled-legacy-agy", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/router.ts"}` + "\nexport const routes = []"},
		{Seq: 6, ID: "s1/t4", RunID: "run-settled-legacy-agy", Kind: "tool", Title: "run_command", Status: "completed", Text: `{"CommandLine":"pnpm test"}` + "\nPASS"},

		// Active live turn with tools already running/completed — live status MUST stay directly below the divider, ABOVE tools!
		{Seq: 7, ID: "l1/in", RunID: "run-live-tools", Kind: "input", Title: "User", Text: "继续检查前端路由"},
		{Seq: 8, ID: "l1/t1", RunID: "run-live-tools", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/PersonalCenter.vue"}`},
		{Seq: 9, ID: "l1/t2", RunID: "run-live-tools", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/user.ts"}`},
		{Seq: 10, ID: "l1/t3", RunID: "run-live-tools", Kind: "tool", Title: "run_command", Status: "completed", Text: `{"CommandLine":"echo \"=== pnpm test ===\""}`},
		{Seq: 11, ID: "l1/usage", RunID: "run-live-tools", Kind: "usage", Text: `{"output_tokens":1200,"total_tokens":2900,"tokens_per_sec":107.0}`},
	}
	v.expanded["l1/t1/group"] = true

	tt := ui.NewTester(s.view, 1180, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Settled turn MUST keep final assistant report visible (NOT folded away into "已工作 1 分 50 秒"),
	// while its 4 intermediate tools ARE folded into the V1 TurnSummary receipt.
	if !tt.HasText("核心逻辑与稳定性隐患") {
		t.Fatal("settled turn must keep final assistant report visible below the receipt")
	}
	if tt.HasText("axios.ts") && tt.HasText("router.ts") {
		t.Fatal("settled turn intermediate tools should be folded inside the work receipt by default")
	}

	// 2. Live turn stays collapsed by default into compact tool count ('调用了 3 个工具') + calm '思考中' + '中断'.
	liveStop, okStop := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop || !tt.HasText("思考中") || !tt.HasText("调用了 3 个工具") {
		t.Fatalf("expected collapsed live work bar ('思考中' + '调用了 3 个工具' + '中断') (stop=%v), texts=%v", okStop, tt.Texts())
	}
	if tt.HasText("2 个文件") {
		t.Fatal("live turn tools should remain collapsed by default until user clicks to expand")
	}
	if tt.HasText("24s") {
		t.Fatal("thinking live bar must not display elapsed timer")
	}
	if tt.HasText("正在工作 24 秒") {
		t.Fatal("live turn must not duplicate the timer in a separate working header")
	}

	// 3. Clicking the live tool bar ('调用了 3 个工具') expands the flat folded tools cleanly below the stationary single bar.
	if err := tt.Click("调用了 3 个工具"); err != nil {
		t.Fatalf("click tool bar ('调用了 3 个工具') to expand: %v", err)
	}
	tt.Frame()
	liveTools, okTools := tt.Find("已读取 PersonalCenter.vue")
	liveStop, _ = tt.AccessByRole(ui.RoleButton, "中断")
	if !okTools || !(liveTools.Y > liveStop.Bounds.Y) {
		t.Fatalf("expected expanded tools ('已读取 PersonalCenter.vue') directly below the unified live tool bar, got tools.Y=%.1f stop.Y=%.1f ok=%v texts=%v",
			liveTools.Y, liveStop.Bounds.Y, okTools, tt.Texts())
	}

}

func TestFileLinkAndToolFileIcons(t *testing.T) {
	// 1. Unit checks for parseFileLinkDest
	windowsFileURIPath := "/C:/work/Build report.txt"
	if runtime.GOOS == "windows" {
		windowsFileURIPath = windowsFileURIPath[1:]
	}
	for _, tc := range []struct {
		dest     string
		wantOK   bool
		wantPath string
		wantLine int
	}{
		{"file:///Users/dev/Akivili/internal/store/timeline_test.go#L68-L115", true, "/Users/dev/Akivili/internal/store/timeline_test.go", 68},
		{"file:///C:/work/Build%20report.txt#L12", true, windowsFileURIPath, 12},
		{"src/invalid%00name.txt", false, "", 0},
		{"/Users/dev/repo/src/axios.ts:42:10", true, "/Users/dev/repo/src/axios.ts", 42},
		{"src/views/WorkflowNode.vue", true, "src/views/WorkflowNode.vue", 0},
		{".env.local", true, ".env.local", 0},
		{"CLAUDE.md", true, "CLAUDE.md", 0},
		{"Dockerfile", true, "Dockerfile", 0},
		{"https://github.com/foo/bar/blob/main/app.go", false, "", 0},
		{"#heading-1", false, "", 0},
		{"mailto:a@b.com", false, "", 0},
	} {
		got, ok := parseFileLinkDest(tc.dest)
		if ok != tc.wantOK || (ok && (got.Path != tc.wantPath || got.Line != tc.wantLine)) {
			t.Errorf("parseFileLinkDest(%q) = (%+v, %v), want (%q:%d, %v)", tc.dest, got, ok, tc.wantPath, tc.wantLine, tc.wantOK)
		}
	}

	// 2. Verify distinct language SVG selection
	if fileIconForPath("timeline_test.go") != fileIconGo {
		t.Fatal("expected Go icon for .go")
	}
	if fileIconForPath("axios.ts") != fileIconTS {
		t.Fatal("expected TS icon for .ts")
	}
	if fileIconForPath("WorkflowNode.vue") != fileIconVue {
		t.Fatal("expected Vue icon for .vue")
	}
	if fileIconForPath("check-front-review-recovery.mjs") != fileIconJS {
		t.Fatal("expected JS icon for .mjs")
	}
	if fileIconForPath(".env.local") != fileIconEnv {
		t.Fatal("expected Env icon for .env.local")
	}
	if fileIconForPath("CLAUDE.md") != fileIconMarkdown {
		t.Fatal("expected Markdown icon for .md")
	}

	// 3. Render a realistic chat + tool list + workspace file explorer to visually verify every icon
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = true
	s.snapshot.Approvals = nil
	s.page = 0
	pv := s.panel(s.selected)
	pv.loaded = true
	pv.dir = "src"
	pv.files = []workspace.FileNode{
		{Name: "views", Path: "src/views", Directory: true},
		{Name: "timeline_test.go", Path: "src/timeline_test.go"},
		{Name: "axios.ts", Path: "src/axios.ts"},
		{Name: "WorkflowNode.vue", Path: "src/WorkflowNode.vue"},
		{Name: "check-front-review-recovery.mjs", Path: "src/check-front-review-recovery.mjs"},
		{Name: "App.tsx", Path: "src/App.tsx"},
		{Name: "main.py", Path: "src/main.py"},
		{Name: "lib.rs", Path: "src/lib.rs"},
		{Name: "schema.sql", Path: "src/schema.sql"},
		{Name: "deploy.sh", Path: "src/deploy.sh"},
		{Name: "styles.scss", Path: "src/styles.scss"},
		{Name: "package.json", Path: "src/package.json"},
		{Name: ".env.local", Path: "src/.env.local"},
		{Name: "Dockerfile", Path: "src/Dockerfile"},
		{Name: "CLAUDE.md", Path: "src/CLAUDE.md"},
	}

	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{{
		ID:         "run-icons",
		ThreadID:   s.selected,
		Kind:       "agent",
		State:      domain.Completed,
		StartedAt:  now.Add(-50 * time.Second),
		FinishedAt: now.Add(-10 * time.Second),
	}}
	v := s.session(s.selected)
	v.history = []domain.Entry{
		{Seq: 1, ID: "ic/in", RunID: "run-icons", Kind: "input", Title: "User", Text: "列出需要修复的文件清单"},
		{Seq: 2, ID: "ic/t1", RunID: "run-icons", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/WorkflowNode.vue"}`},
		{Seq: 3, ID: "ic/t2", RunID: "run-icons", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/src/axios.ts"}`},
		{Seq: 4, ID: "ic/t3", RunID: "run-icons", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"/repo/internal/store/timeline_test.go"}`},
		{Seq: 5, ID: "ic/asst", RunID: "run-icons", Kind: "assistant", Title: "AGY", Status: "completed", Text: strings.Join([]string{
			"1. **P0 — 安全止血与鉴权收口**",
			"   - 立即轮换 [.env.local](file:///repo/.env.local) 中泄露的 Token，修复 [guard.ts](file:///repo/src/guard.ts#L77) 白名单校验。",
			"2. **P1 — 修复基础链路与回归脚本**",
			"   - 修复 [axios.ts](file:///repo/src/axios.ts#L76) 请求拦截器漏 `return`；将 [lowcodeAxios.js](file:///repo/src/lowcodeAxios.js) 改为隔离实例。",
			"   - 修复 [WorkflowNode.vue](file:///repo/src/WorkflowNode.vue#L120) 防抖 Promise 永久挂起问题。",
			"   - 更新 [check-front-review-recovery.mjs](file:///repo/scripts/check-front-review-recovery.mjs) 与 [package.json](file:///repo/package.json)。",
			"3. **P2 — 后端验证与文档**",
			"   - 补充 [timeline_test.go · L68–115](file:///repo/internal/store/timeline_test.go#L68-L115) 与 [ui_test.go · L1930–2065](file:///repo/internal/ui/ui_test.go#L1930-L2065)。",
			"   - 同步更新 [CLAUDE.md](file:///repo/CLAUDE.md)、[schema.sql](file:///repo/db/schema.sql)、[Dockerfile](file:///repo/Dockerfile) 和 [deploy.sh](file:///repo/scripts/deploy.sh)，参考 [官方文档](https://go.dev/doc)。",
		}, "\n")},
	}
	v.expanded["work-hdr/run-icons"] = true
	v.expanded["ic/t1/group"] = true

	tt := ui.NewTester(s.view, 1340, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// File links must carry the inline icon object rune (\uFFFC) while https:// links must NOT.
	if !tt.HasText("\uFFFC\u2060axios.ts") || !tt.HasText("\uFFFC\u2060WorkflowNode.vue") || !tt.HasText("\uFFFC\u2060timeline_test.go · L68–115") {
		t.Fatalf("expected inline file icons on markdown file links, got texts sample")
	}
	if tt.HasText("\uFFFC\u2060官方文档") {
		t.Fatal("https web link must NOT receive a file icon")
	}

}

func TestFileLinkDefaultAppMenu(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.snapshot.Threads[0].Worktree = t.TempDir()
	external := filepath.ToSlash(filepath.Join(t.TempDir(), "other document.pdf"))
	v := s.session(s.selected)
	v.history = []domain.Entry{{
		ID: "assistant/file-menu", Kind: "assistant", Title: "Codex",
		Text: "本地 [报告](docs/Build%20report.txt:42)\n\n图片 [预览](images/preview.png)\n\n" +
			"附件 [外部文档](<" + external + ">)\n\n网页 [网站](https://example.invalid)",
	}}
	tt := ui.NewTester(s.view, 1100, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	openLinkMenu := func(label string) []string {
		t.Helper()
		link, ok := tt.AccessByRole(ui.RoleLink, label)
		if !ok || link.Bounds.Empty() {
			t.Fatalf("could not find the visible link %q", label)
		}
		tt.RightClickAt(link.Bounds.Center())
		var items []string
		for _, item := range tt.AccessAll() {
			if item.Role == ui.RoleMenuItem {
				items = append(items, item.Name)
			}
		}
		if len(items) == 0 {
			t.Fatalf("no menu opened for link %q", label)
		}
		return items
	}
	for _, tc := range []struct {
		link string
		want []string
	}{
		{"报告", []string{"打开文件", "用默认程序打开", "复制路径"}},
		{"预览", []string{"预览图片", "用默认程序打开", "复制路径"}},
		{"外部文档", []string{"打开文件", "用默认程序打开", "复制路径"}},
	} {
		items := openLinkMenu(tc.link)
		if len(items) < len(tc.want) || !slices.Equal(items[:len(tc.want)], tc.want) {
			t.Fatalf("menu for %q = %v, want prefix %v", tc.link, items, tc.want)
		}
		tt.Key(0, ui.KeyEscape)
	}
	if slices.Contains(openLinkMenu("网站"), "用默认程序打开") {
		t.Fatal("the default file app action was shown for a web link")
	}
}

func TestChatOpensLocalFilesInWorkspace(t *testing.T) {
	s := demoDesktop()
	s.prefs.ShowChecks, s.prefs.ShowWorkspace = false, false
	s.snapshot.Approvals, s.snapshot.Runs = nil, nil
	root := t.TempDir()
	s.snapshot.Threads[0].Worktree = root
	artifactDir := t.TempDir()
	report := filepath.Join(artifactDir, "设计报告 #1.md")
	source := filepath.Join(artifactDir, "asset_hw_device.go")
	data := filepath.Join(root, "report.xlsx")
	for name, content := range map[string]string{
		report: "# Contract design\n\nSee [Source file](asset_hw_device.go).",
		source: "package inventory",
		data:   strings.Repeat("x", workspace.MaxFile+1),
	} {
		if err := os.WriteFile(name, []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	location := filepath.ToSlash(report)
	if !strings.HasPrefix(location, "/") {
		location = "/" + location
	}
	link := url.URL{Scheme: "file", Path: location}
	s.session(s.selected).history = []domain.Entry{{
		ID: "assistant/local-report", Kind: "assistant", Title: "AGY",
		Text: "[设计报告](" + link.String() + ")",
	}}
	tester, viewContext := newUITesterWithContext(s.view, 1440, 900)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tester.Frame()
	clickFileLink := func(label string) {
		t.Helper()
		link, ok := tester.AccessByRole(ui.RoleLink, label)
		if !ok || link.Bounds.Empty() {
			t.Fatalf("could not find the visible file link %q", label)
		}
		tester.ClickAt(link.Bounds.Center())
	}
	clickFileLink("设计报告")
	settleFrames(t, tester, 450*time.Millisecond)
	pv := s.panel(s.selected)
	if s.page != wsPageFiles || !s.prefs.ShowWorkspace || pv.file.Path != report || !pv.mdPreview ||
		pv.edit == nil || !pv.edit.ReadOnly || !tester.HasText("Contract design") {
		t.Fatalf("expected a rendered read-only Markdown preview, got page %d and file %q", s.page, pv.file.Path)
	}
	clickFileLink("Source file")
	if pv.file.Path != source || pv.edit == nil || !pv.edit.ReadOnly || pv.edit.Buffer.String() != "package inventory" {
		t.Fatalf("expected the linked source file in the same directory, got %q", pv.file.Path)
	}

	viewContext.Post(func() { s.openFile(s.selected, "report.xlsx") })
	tester.Frame()
	if pv.file.Path != data || !pv.file.Binary || pv.edit != nil {
		t.Fatalf("expected the large spreadsheet to open as a binary file in the panel, got %q", pv.file.Path)
	}
}

func TestWindowsMarkdownFileLinksResolveDrivePaths(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("requires Windows path semantics")
	}
	const worktree = `D:\code\Akivili`
	for _, tc := range []struct {
		dest, wantAbs, wantRel string
		wantLine               int
	}{
		{"/D:/code/Akivili/dist/kephal-windows-amd64.zip", `D:\code\Akivili\dist\kephal-windows-amd64.zip`, "dist/kephal-windows-amd64.zip", 0},
		{"D:/code/Akivili/dist/kephal-windows-amd64.zip", `D:\code\Akivili\dist\kephal-windows-amd64.zip`, "dist/kephal-windows-amd64.zip", 0},
		{"/C:/Release%20files/便携版.zip", `C:\Release files\便携版.zip`, "", 0},
		{"/D:/code/Akivili/internal/ui/file_icons.go:532", `D:\code\Akivili\internal\ui\file_icons.go`, "internal/ui/file_icons.go", 532},
		{"file:///C:/Release%20files/便携版.zip", `C:\Release files\便携版.zip`, "", 0},
		{"file://server/releases/kephal.zip", `\\server\releases\kephal.zip`, "", 0},
	} {
		parsed, ok := parseFileLinkDest(tc.dest)
		if !ok || parsed.Line != tc.wantLine {
			t.Errorf("parseFileLinkDest(%q) = (%+v, %v), want file at line %d", tc.dest, parsed, ok, tc.wantLine)
			continue
		}
		abs, rel, inWorktree := resolveFilePathForThread(parsed.Path, worktree)
		if abs != tc.wantAbs || rel != tc.wantRel || inWorktree != (tc.wantRel != "") {
			t.Errorf("resolving %q = (%q, %q, %t), want (%q, %q, %t)", tc.dest, abs, rel, inWorktree, tc.wantAbs, tc.wantRel, tc.wantRel != "")
		}
	}
}

func makeSamplePNG(w, h int, c1, c2 color.RGBA) []byte {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			t := float64(x+y) / float64(max(1, w+h-2))
			img.SetRGBA(x, y, color.RGBA{
				R: uint8(float64(c1.R)*(1-t) + float64(c2.R)*t),
				G: uint8(float64(c1.G)*(1-t) + float64(c2.G)*t),
				B: uint8(float64(c1.B)*(1-t) + float64(c2.B)*t),
				A: 255,
			})
		}
	}
	// Draw a crisp inner white mock UI card so thumbnails look realistic in snapshots
	for y := h / 5; y < h*4/5; y++ {
		for x := w / 6; x < w*5/6; x++ {
			if y < h/5+6 || y > h*4/5-6 || x < w/6+6 || x > w*5/6-6 {
				img.SetRGBA(x, y, color.RGBA{255, 255, 255, 255})
			}
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

func TestComposerFileAttachments(t *testing.T) {
	s := demoDesktop()
	s.settingsDataDir = t.TempDir()
	s.snapshot.Approvals = nil
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks, s.prefs.ShowWorkspace = false, false
	dir := t.TempDir()
	report := filepath.Join(dir, "项目说明.md")
	sheet := filepath.Join(dir, "tasks.csv")
	body := []byte("# 项目说明\n")
	if err := os.WriteFile(report, body, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sheet, []byte("task,status\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	tt, viewContext := newUITesterWithContext(s.view, 1160, 720)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if !tt.HasText("添加附件") {
		t.Fatal("expected a general attachment button")
	}
	if err := tt.Click(s.tr("Message")); err != nil {
		t.Fatal(err)
	}
	data, err := transfer.FileData(report)
	if err != nil {
		t.Fatal(err)
	}
	tt.SetClipboardData(data)
	tt.Key(ui.Cmd, ui.KeyV)
	tt.Frame()

	composer, ok := tt.Find(s.tr("Message"))
	if !ok || !tt.DropFiles(ui.Point{X: composer.X + 8, Y: composer.Y + 8}, sheet) {
		t.Fatal("expected the composer to accept a dropped CSV")
	}
	v := s.session(s.selected)
	if len(v.attachments) != 2 || v.draft != "" {
		t.Fatalf("expected pasted and dropped files to stage without adding text: %+v", v.attachments)
	}
	for i, path := range []string{report, sheet} {
		att := v.attachments[i]
		want, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		raw, err := os.ReadFile(att.Path)
		if err != nil || !bytes.Equal(raw, want) || att.Path == path ||
			att.Name != filepath.Base(path) || filepath.Ext(att.Path) != filepath.Ext(path) || att.ImageMIME() != "" {
			t.Fatalf("expected an unchanged local copy of %q: %+v (%v)", path, att, err)
		}
		if !tt.HasText(att.Name) {
			t.Fatalf("expected a card with the attachment filename %q", att.Name)
		}
	}

	if err := tt.Click(s.tr("Send")); err != nil {
		t.Fatal(err)
	}
	tt.Advance(messageFadeDuration)
	runs := s.queuedAgentRuns(s.selected)
	if len(runs) != 1 || len(runs[0].Attachments) != 2 || len(v.attachments) != 0 || !tt.HasText(filepath.Base(report)) {
		t.Fatal("expected an attachment-only message with both file cards in the queue")
	}

	viewContext.Post(func() { s.openNew() })
	tt.Frame()
	if !tt.HasText("添加附件") {
		t.Fatal("expected the new session to offer the same attachment button")
	}
}

func TestImagePasteAndRedesignedWorkspaceSidebar(t *testing.T) {
	s := demoDesktop()
	s.settingsDataDir = t.TempDir()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = true
	s.snapshot.Approvals = nil
	s.page = 0

	// Use realistic long auto-generated worktree branch + uncommitted changes flag to test shortened header & subtle warning pill
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == s.selected {
			s.snapshot.Threads[i].Branch = "kephal/59ddc72e7b4fbb8167af2ee8"
			s.snapshot.Threads[i].BaseCommit = "abc1234"
			s.snapshot.Threads[i].Worktree = "/Users/viking/.kephal/worktrees/59ddc72e7b4fbb8167af2ee8"
		}
	}
	for i := range s.snapshot.Projects {
		if s.snapshot.Projects[i].ID == s.project {
			s.snapshot.Projects[i].HasChanges = true
			s.snapshot.Projects[i].GitRoot = s.snapshot.Projects[i].Path
			s.snapshot.Projects[i].BaseCommit = "abc1234"
			s.snapshot.Projects[i].WorkspaceMode = domain.WorkspaceWorktree
		}
	}

	pv := s.panel(s.selected)
	pv.loaded = true
	pv.dir = "src/views"
	pv.files = []workspace.FileNode{
		{Name: "components", Path: "src/views/components", Directory: true},
		{Name: "hooks", Path: "src/views/hooks", Directory: true},
		{Name: "PersonalCenter.vue", Path: "src/views/PersonalCenter.vue"},
		{Name: "WorkflowNode.vue", Path: "src/views/WorkflowNode.vue"},
		{Name: "axios.ts", Path: "src/views/axios.ts"},
		{Name: "check-front-review-recovery.mjs", Path: "src/views/check-front-review-recovery.mjs"},
		{Name: "timeline_test.go", Path: "src/views/timeline_test.go"},
		{Name: ".env.local", Path: "src/views/.env.local"},
		{Name: ".gitignore", Path: "src/views/.gitignore"},
		{Name: "package.json", Path: "src/views/package.json"},
		{Name: "CLAUDE.md", Path: "src/views/CLAUDE.md"},
		{Name: "index.html", Path: "src/views/index.html"},
		{Name: "Dockerfile", Path: "src/views/Dockerfile"},
	}
	pv.changes = []workspace.Change{
		{Path: "internal/ui/workspace.go", Status: "M"},
		{Path: "internal/ui/attachments.go", Status: "A"},
		{Path: "src/views/WorkflowNode.vue", Status: "M"},
		{Path: "old/legacy.js", Status: "D"},
	}

	// Pre-save a sample image for a prior sent user message in the timeline
	sentBytes := makeSamplePNG(220, 150, color.RGBA{56, 189, 248, 255}, color.RGBA{99, 102, 241, 255})
	sentAtt, err := s.saveAttachmentBytes(sentBytes, "sidebar-design.png")
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{{
		ID:         "run-img",
		ThreadID:   s.selected,
		Kind:       "agent",
		State:      domain.Completed,
		StartedAt:  now.Add(-20 * time.Second),
		FinishedAt: now.Add(-4 * time.Second),
	}}
	v := s.session(s.selected)
	v.history = []domain.Entry{
		{
			Seq:         1,
			ID:          "img/in",
			RunID:       "run-img",
			Kind:        "input",
			Title:       "User",
			Text:        "参考这张截图重绘一下侧边栏",
			Attachments: []domain.Attachment{sentAtt},
		},
		{
			Seq:    2,
			ID:     "img/asst",
			RunID:  "run-img",
			Kind:   "assistant",
			Title:  "AGY",
			Status: "completed",
			Text:   "已按参考图重构了 [workspace.go](file:///repo/internal/ui/workspace.go) 和 [attachments.go](file:///repo/internal/ui/attachments.go)，支持 `⌘V` 直接粘贴截图并实时预览。",
		},
	}

	tt := ui.NewTester(s.view, 1340, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Verify shortened worktree branch label (NOT raw 24-char hex) and clickable breadcrumbs
	if !tt.HasText("kephal/59ddc72e") {
		t.Fatal("expected shortened workspace branch label kephal/59ddc72e")
	}
	if !tt.HasText("根目录") || !tt.HasText("src") || !tt.HasText("views") {
		t.Fatal("expected interactive workspace breadcrumbs")
	}

	// Simulate pasting a real PNG image from clipboard via Cmd+V into the composer!
	pastedPNG := makeSamplePNG(160, 120, color.RGBA{16, 185, 129, 255}, color.RGBA{14, 165, 233, 255})
	tt.Click("消息")
	tt.SetClipboardData(transfer.New(transfer.NewItem(transfer.Bytes(transfer.PNG, pastedPNG))))
	tt.Key(ui.Cmd, ui.KeyV)
	tt.Frame()

	if len(v.attachments) != 1 {
		t.Fatalf("expected Cmd+V PNG clipboard paste to stage 1 image attachment, got %d", len(v.attachments))
	}
	if _, err := os.Stat(v.attachments[0].Path); err != nil {
		t.Fatalf("expected pasted PNG file saved to disk at %q: %v", v.attachments[0].Path, err)
	}
	if v.draft != "" {
		t.Fatalf("pasting image should not insert garbage text into draft, got %q", v.draft)
	}

	// Stage a second pasted image so we also visually verify multi-image thumbnail strip
	pastedPNG2 := makeSamplePNG(160, 120, color.RGBA{249, 115, 22, 255}, color.RGBA{236, 72, 153, 255})
	tt.SetClipboardData(transfer.New(transfer.NewItem(transfer.Bytes(transfer.PNG, pastedPNG2))))
	tt.Key(ui.Cmd, ui.KeyV)
	tt.Frame()
	if len(v.attachments) != 2 {
		t.Fatalf("expected 2 staged image attachments, got %d", len(v.attachments))
	}

}

func TestSubagentDisplayCards(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.prefs.SidebarHidden = true
	s.snapshot.Approvals = nil

	thr := s.snapshot.Threads[0]
	now := time.Now()
	s.snapshot.Runs = []domain.Run{
		{
			ID:         "run-settled-sub",
			ThreadID:   thr.ID,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-90 * time.Second),
			StartedAt:  now.Add(-90 * time.Second),
			FinishedAt: now.Add(-42 * time.Second),
		},
		{
			ID:        "run-live-sub",
			ThreadID:  thr.ID,
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-14 * time.Second),
			StartedAt: now.Add(-14 * time.Second),
		},
	}

	v := s.session(thr.ID)
	v.history = []domain.Entry{
		// Settled turn that used 2 parallel AGY subagents + Codex wait + final answer
		{Seq: 1, ID: "s1/in", RunID: "run-settled-sub", Kind: "input", Title: "User", Text: "并行排查鉴权与状态管理链路，并汇总风险"},
		{
			Seq: 2, ID: "s1/sub-agy-1", RunID: "run-settled-sub", Kind: "tool", Title: "invoke_subagent", Status: "completed",
			Text: `{"TypeName":"research","Role":"鉴权守卫排查","Model":"flash","Workspace":"inherit","Prompt":"检查 src/router/guard.ts 与 postMessage 鉴权链路，梳理高危边界。"}` + "\n" +
				`{"conversationId":"conv_9f2a1bc84122","response":"已完成排查：\n- [guard.ts](file:///repo/src/router/guard.ts#L77) 缺少 event.origin 白名单校验\n- [axios.ts](file:///repo/src/utils/request/axios.ts#L76) 请求拦截器异常分支遗漏 return"}`,
		},
		{
			Seq: 3, ID: "s1/sub-codex-wait", RunID: "run-settled-sub", Kind: "tool", Title: "collab:wait", Status: "completed",
			Text: `{"provider":"codex","tool":"wait","model":"gpt-6.2-sol","reasoningEffort":"high","receiverThreadIds":["thr-worker-alpha","thr-worker-beta"],"agentsStates":{"thr-worker-alpha":{"status":"completed","message":"已完成 [WorkflowNode.vue](file:///repo/src/views/components/WorkflowNode.vue#L120) 防抖逻辑审计。"},"thr-worker-beta":{"status":"errored","message":"执行 scripts/check-review.mjs 时缺少测试环境变量。"}}}`,
		},
		{Seq: 4, ID: "s1/asst", RunID: "run-settled-sub", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成并行子代理排查，共定位 **2 项 P0 安全与链路缺陷**。"},

		// Native Akivili delegated task entry
		{Seq: 5, ID: "s1/task", Kind: "task", Title: "修复鉴权白名单与单测", Status: "task_ready", Text: "已完成 [guard.ts](file:///repo/src/router/guard.ts) 白名单校验并通过 `pnpm test` 回归验证。"},

		// Live turn with Claude nested-step running subagent + AGY failed subagent + send_message
		{Seq: 6, ID: "s2/in", RunID: "run-live-sub", Kind: "input", Title: "User", Text: "继续并行修复并跑完整验证"},
		{
			Seq: 7, ID: "s2/sub-claude-live", RunID: "run-live-sub", Kind: "tool", Title: "Agent", Status: "inProgress",
			Text: `{"description":"深度扫描拦截器与会话状态","subagent_type":"Explore","model":"claude-sonnet-4-6","isolation":"worktree","run_in_background":true,"prompt":"遍历 src/utils/request 目录，定位所有共享 axios 实例并给出隔离修复方案。","_stepCount":4,"_steps":[{"tool":"Glob","target":"src/utils/request/**"},{"tool":"Read","target":"/repo/src/utils/request/axios.ts"},{"tool":"Grep","target":"axios.create"},{"tool":"Read","target":"/repo/src/lowcode/utils/lowcodeAxios.js"}]}`,
		},
		{
			Seq: 8, ID: "s2/sub-err", RunID: "run-live-sub", Kind: "tool", Title: "invoke_subagent", Status: "failed",
			Text: `{"TypeName":"self","Role":"端到端回归测试执行","Model":"pro","Workspace":"branch","Prompt":"运行端到端回归测试脚本并输出失败堆栈。"}` + "\n" +
				`{"error":{"message":"permission denied: cannot bind local test port 4173"}}`,
		},
		{
			Seq: 9, ID: "s2/sub-msg", RunID: "run-live-sub", Kind: "tool", Title: "send_message", Status: "completed",
			Text: `{"Recipient":"鉴权守卫排查","Message":"补充核对低代码路由 /system/detail 的权限兜底逻辑。"}` + "\n" + `"delivered"`,
		},
	}

	// Verify content-first timeline row partitioning: both settled and live subagents
	// fold cleanly inside their turn's work header so main conversation prose always comes first.
	rows := s.buildTimelineRows(thr.ID, v.history)
	foundSettledSubFold := false
	foundLiveSubFold := false
	for _, r := range rows {
		if r.kind == timelineRowWorkHeader && r.runID == "run-settled-sub" {
			if got := countSubagentsInRows(r.folded); got != 2 {
				t.Fatalf("expected 2 folded subagents on settled turn header, got %d", got)
			}
			foundSettledSubFold = true
		}
		if r.kind == timelineRowWorkHeader && r.runID == "run-live-sub" {
			if got := countSubagentsInRows(r.folded); got != 3 {
				t.Fatalf("expected 3 folded live subagent items on live turn header, got %d", got)
			}
			foundLiveSubFold = true
		}
		if r.kind == timelineRowSubagentGroup {
			t.Fatalf("subagent group %q should not sit at top-level outside work-hdr (content-first)", r.key)
		}
	}
	if !foundSettledSubFold || !foundLiveSubFold {
		t.Fatalf("missing expected folded subagent timeline rows: settled=%v live=%v", foundSettledSubFold, foundLiveSubFold)
	}

	// Verify parser extracts structured fields across AGY, Codex, Claude.
	agyInfo := s.parseSubagentEntry(v.history[1])
	if agyInfo.Role != "鉴权守卫排查" || agyInfo.AgentType != "research" || agyInfo.Model != "flash" || agyInfo.AgentID != "conv_9f2a1bc84122" || !strings.Contains(agyInfo.Output, "guard.ts") {
		t.Fatalf("unexpected parsed AGY subagent info: %+v", agyInfo)
	}
	codexInfo := s.parseSubagentEntry(v.history[2])
	if codexInfo.Action != subActionWait || len(codexInfo.Targets) != 2 || codexInfo.Effort != "high" {
		t.Fatalf("unexpected parsed Codex collab info: %+v", codexInfo)
	}
	claudeInfo := s.parseSubagentEntry(v.history[6])
	if !claudeInfo.IsRunning || claudeInfo.AgentType != "Explore" || claudeInfo.Workspace != "worktree" || !claudeInfo.Background || claudeInfo.ChildCount != 4 || len(claudeInfo.ChildSteps) != 4 {
		t.Fatalf("unexpected parsed Claude live subagent info: %+v", claudeInfo)
	}

	// Render collapsed view first: main reply stays primary; subagents are calm work-bar chips.
	tt, viewContext := newUITesterWithContext(s.view, 1180, 920)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if !tt.HasText("2 个子智能体") {
		t.Fatal("expected settled turn header to show '2 个子智能体' chip")
	}
	if !tt.HasText("3 个子智能体") {
		t.Fatal("expected live turn work bar to show '3 个子智能体' chip")
	}
	if tt.HasText("端到端回归测试执行") {
		t.Fatal("live subagent rows should remain folded until user expands work-hdr or opens side panel")
	}

	// Expand live work bar: compact subagent group appears seamlessly inside the turn trace with zero divider line.
	viewContext.Post(func() { v.setExpanded(workSegmentKey("run-live-sub", 0), true) })
	tt.Frame()
	if !tt.HasText("深度扫描拦截器与会话状态") || !tt.HasText("Explore") || !tt.HasText("端到端回归测试执行") {
		t.Fatal("expected compact subagent group rows inside expanded live turn trace")
	}

	// Clicking a compact subagent row opens the dedicated right-side subagent panel.
	if err := tt.Click("深度扫描拦截器与会话状态"); err != nil {
		t.Fatalf("clicking compact subagent row failed: %v", err)
	}
	tt.Frame()
	if !s.subagentPanelOpen || s.selectedSubagentID != "s2/sub-claude-live" {
		t.Fatalf("expected subagent panel open for s2/sub-claude-live, open=%v sel=%q", s.subagentPanelOpen, s.selectedSubagentID)
	}

}

func TestCodexSubAgentMojibakeRepairAndNoOverviewCard(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.prefs.SidebarHidden = false
	s.snapshot.Approvals = nil

	thr := s.snapshot.Threads[0]
	now := time.Now()
	s.snapshot.Runs = []domain.Run{
		{
			ID:        "run-codex-sub",
			ThreadID:  thr.ID,
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-15 * time.Second),
			StartedAt: now.Add(-15 * time.Second),
		},
	}

	v := s.session(thr.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "c1/in", RunID: "run-codex-sub", Kind: "input", Title: "User", Text: "读取 README 并启动个 subagent 输出个你好"},
		{
			Seq: 2, ID: "c1/ps-mojibake", RunID: "run-codex-sub", Kind: "tool",
			Title:  `Shell · "C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe" -Command 'Get-Content -Raw -LiteralPath README.md'`,
			Status: "completed (0)",
			Text:   "# akivli\r\n\r\n鐢?Go 鍜?MyGo 鏋勫缓鐨勬湰鍦板\ue63f Agent 寮€鍙戝伐浣滃彴銆?\r\n\r\n## 鍚\ue21a姩\r\n",
		},
		{
			Seq: 3, ID: "c1/codex-sub", RunID: "run-codex-sub", Kind: "tool",
			Title:  "collab:subAgent",
			Status: "completed",
			Text:   `{"provider":"codex","tool":"subAgent","kind":"completed","agentThreadId":"01a1f8d6-9abc-76a2-81dd-057e10a315a8","agentPath":"/root/greet","role":"greet","nickname":"Sartre","model":"gpt-6.2-sol","reasoningEffort":"max","output":"你好"}`,
		},
		{Seq: 4, ID: "c1/asst", RunID: "run-codex-sub", Kind: "assistant", Title: "Codex", Status: "completed", Text: "子代理回复「你好」。"},
	}

	info := s.parseSubagentEntry(v.history[2])
	if info.Action != subActionSpawn || info.Role != "greet" || info.AgentType != "Sartre" || info.Model != "gpt-6.2-sol" || info.Effort != "max" || info.Output != "你好" || info.AgentID != "01a1f8d6-9abc-76a2-81dd-057e10a315a8" {
		t.Fatalf("unexpected parsed Codex subAgentActivity info: %+v", info)
	}

	// Expand live work bar, shell command group/row, and Codex subagent card.
	v.expanded[workSegmentKey("run-codex-sub", 0)] = true
	v.expanded["c1/ps-mojibake/group"] = true
	v.expanded["c1/ps-mojibake"] = true
	v.expanded["sub:c1/codex-sub"] = true

	// Render at wide desktop resolution (1280x900) where the removed floating overview card used to appear.
	tt := ui.NewTester(s.view, 1280, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Floating overview card must be completely absent.
	if tt.HasText("浏览工作区文件") || tt.HasText("刷新变更") || tt.HasText("Browse workspace files") {
		t.Fatal("floating workspace overview card should be removed")
	}

	// 2. Codex subagent card must be rendered with role, nickname chip, model, and reply.
	if !tt.HasText("greet") || !tt.HasText("Sartre") || !tt.HasText("GPT-6.2-Sol") || !tt.HasText("你好") {
		t.Fatal("expected Codex subAgentActivity card to render role, nickname, model, and output")
	}

	// 3. On Windows, PowerShell CP936 mojibake output should be cleanly repaired in display.
	if runtime.GOOS == "windows" {
		if !tt.HasText("构建的本地多 Agent 开发工作台") || !tt.HasText("启动") {
			t.Fatal("expected Windows PowerShell CP936 mojibake in tool output to be repaired for display")
		}
	}

}

func TestEditLineStatsMultiFileAndRollingAnimation(t *testing.T) {
	// 1. Multi-file Codex `File changes` diff stats
	twoFileDiff := strings.Join([]string{
		`C:\repo\internal\ui\chat.go`,
		`@@ -10,3 +10,6 @@`,
		` func render() {`,
		`-	oldLine()`,
		`+	newLine1()`,
		`+	newLine2()`,
		`+	newLine3()`,
		`+	newLine4()`,
		` }`,
		``,
		`C:\repo\internal\ui\ui_test.go`,
		`@@ -20,2 +20,4 @@`,
		`-	t.Fatal("old")`,
		`+	t.Log("ok")`,
		`+	t.Log("pass")`,
		`+	t.Log("done")`,
	}, "\n")

	files, added, removed := parseUnifiedDiffEditStats(twoFileDiff)
	if len(files) != 2 || added != 7 || removed != 2 {
		t.Fatalf("expected 2 files +7 -2, got files=%+v +%d -%d", files, added, removed)
	}
	if files[0].Added != 4 || files[0].Removed != 1 || files[1].Added != 3 || files[1].Removed != 1 {
		t.Fatalf("unexpected per-file counts: %+v", files)
	}

	// 2. Claude Edit JSON with surrounding context lines should compute minimal changed lines (+2 -1, not +4 -3)
	claudeEdit := `{"file_path":"internal/ui/layout.go","old_string":"line1\noldMid\nline3\n","new_string":"line1\nnewMidA\nnewMidB\nline3\n"}`
	cFiles, cAdd, cDel, _ := extractJSONEditStats(claudeEdit)
	if len(cFiles) != 1 || cAdd != 2 || cDel != 1 {
		t.Fatalf("expected minimal Claude Edit stats +2 -1, got files=%+v +%d -%d", cFiles, cAdd, cDel)
	}

	// 3. Claude Write & AGY MultiReplace JSON stats
	writeJSON := `{"file_path":"internal/ui/new.go","content":"package ui\n\nfunc hi() {}\n"}`
	_, wAdd, wDel, _ := extractJSONEditStats(writeJSON)
	if wAdd != 3 || wDel != 0 {
		t.Fatalf("expected Write stats +3 -0, got +%d -%d", wAdd, wDel)
	}
	agyMulti := `{"TargetFile":"internal/ui/app.go","ReplacementChunks":[{"TargetContent":"a\nb","ReplacementContent":"a\nb2\nb3"},{"TargetContent":"x","ReplacementContent":"y"}]}`
	_, mAdd, mDel, _ := extractJSONEditStats(agyMulti)
	if mAdd != 3 || mDel != 2 {
		t.Fatalf("expected AGY multi-replace stats +3 -2, got +%d -%d", mAdd, mDel)
	}

	// 4. Group summary must count ALL edited files (2, not 1!) and sum total +added/-removed
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.prefs.SidebarHidden = false
	s.snapshot.Approvals = nil

	thr := s.snapshot.Threads[0]
	now := time.Now()
	s.snapshot.Runs = []domain.Run{
		{ID: "run-edit-done", ThreadID: thr.ID, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-40 * time.Second), StartedAt: now.Add(-40 * time.Second), FinishedAt: now.Add(-15 * time.Second)},
		{ID: "run-edit-live", ThreadID: thr.ID, Kind: "agent", State: domain.Running, CreatedAt: now.Add(-8 * time.Second), StartedAt: now.Add(-8 * time.Second)},
	}

	editEntry := domain.Entry{
		Seq: 2, ID: "e1/fc", RunID: "run-edit-done", Kind: "tool", Title: "File changes", Status: "completed", Text: twoFileDiff,
	}
	cmdEntry := domain.Entry{
		Seq: 3, ID: "e1/cmd", RunID: "run-edit-done", Kind: "tool", Title: "Shell · go test ./...", Status: "completed (0)", Text: "ok",
	}
	lbl, _, gAdd, gDel, _ := s.summarizeToolGroup([]parsedTool{s.classifyToolEntry(editEntry), s.classifyToolEntry(cmdEntry)})
	if !strings.Contains(lbl, "编辑了 2 个文件") || gAdd != 7 || gDel != 2 {
		t.Fatalf("expected group summary with 2 edited files and +7 -2, got label=%q +%d -%d", lbl, gAdd, gDel)
	}

	// 5. Rolling animation test: verify live streaming edit counts tick upward through intermediate numbers!
	liveChunk1 := "internal/ui/tool_activity.go\n@@ -1,2 +1,12 @@\n-old1\n-old2\n" + strings.Repeat("+added line\n", 12)
	liveChunk2 := liveChunk1 + strings.Repeat("+more line\n", 18) + "-old3\n-old4\n"

	v := s.session(thr.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "e1/in", RunID: "run-edit-done", Kind: "input", Title: "User", Text: "修复编辑文件行数展示与动画"},
		editEntry,
		cmdEntry,
		{Seq: 4, ID: "e1/asst", RunID: "run-edit-done", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成基础文件变更。"},
		{Seq: 5, ID: "e2/in", RunID: "run-edit-live", Kind: "input", Title: "User", Text: "继续补齐流式跳动动画"},
		{Seq: 6, ID: "e2/live-fc", RunID: "run-edit-live", Kind: "tool", Title: "File changes", Status: "inProgress", Text: liveChunk1},
	}
	v.expanded["work-hdr/run-edit-done"] = true
	v.expanded["work-seg/run-edit-done/0"] = true
	v.expanded[workSegmentKey("run-edit-live", 0)] = true
	v.expanded["e2/live-fc/group"] = true

	tt, viewContext := newUITesterWithContext(s.view, 1180, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	// Advance partway through the 340ms count-up animation from 0 -> 12
	tt.Advance(90 * time.Millisecond)
	midTexts := tt.Texts()
	sawRollingIntermediate := false
	for _, txt := range midTexts {
		if strings.HasPrefix(txt, "+") && len(txt) > 1 {
			var n int
			if _, err := fmt.Sscanf(txt, "+%d", &n); err == nil && n > 0 && n < 12 {
				sawRollingIntermediate = true
				break
			}
		}
	}
	if !sawRollingIntermediate {
		t.Fatalf("expected live edit counter to roll through an intermediate value (0 < n < 12) at 90ms, texts=%v", midTexts)
	}

	// Stream a second patch chunk (+30 -4) while still running, then advance to settle
	edit := v.history[5]
	edit.Text = liveChunk2
	viewContext.Post(func() { mergeUITestHistory(v, edit.RunID, edit) })
	tt.Advance(90 * time.Millisecond)
	tt.Advance(500 * time.Millisecond)

	if !tt.HasText("已编辑 chat.go") || !tt.HasText("已编辑 ui_test.go") || !tt.HasText("tool_activity.go") {
		t.Fatalf("expected each settled file edit on its own row, texts=%v", tt.Texts())
	}
	if !tt.HasText("-1") || !tt.HasText("+4") || !tt.HasText("+3") {
		t.Fatal("expected per-file +N -M diff counts")
	}
	if !tt.HasText("+30") || !tt.HasText("-4") {
		t.Fatal("expected live streaming edit counter to settle on updated +30 -4")
	}

	// 6. Switching Light -> Dark must snap selected sidebar card background immediately (no white-on-light flash)
	viewContext.Post(func() { s.setAppearancePref("dark") })
	tt.Frame()
	if rect, ok := tt.Find("重绘工作台桌面 UI"); ok {
		img := tt.Image()
		px := img.RGBAAt(int(rect.X), int(rect.Y)-10)
		if px.R > 80 || px.G > 80 || px.B > 90 {
			t.Fatalf("selected sidebar card flashed bright background on Light->Dark switch: rgba=%+v", px)
		}
	}
}

func TestRuntimeEventsPlansAndInteractiveUserInputUI(t *testing.T) {
	// Verify partial streaming JSON extraction (Claude input_json_delta before closing '}')
	partialEdit := `{"file_path":"internal/ui/chat.go","old_string":"line1\nold\n","new_string":"line1\nnewA\nnewB\nnewC`
	pFiles, pAdd, pDel, _ := extractJSONEditStats(partialEdit)
	if len(pFiles) != 1 || shortBasePath(pFiles[0].Path) != "chat.go" || pAdd != 3 || pDel != 1 {
		t.Fatalf("expected partial streaming JSON edit stats for chat.go (+3 -1), got files=%+v +%d -%d", pFiles, pAdd, pDel)
	}

	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.prefs.SidebarHidden = false

	thr := s.snapshot.Threads[0]
	now := time.Now()
	s.snapshot.Runs = []domain.Run{
		{ID: "run-events-live", ThreadID: thr.ID, Kind: "agent", State: domain.Running, CreatedAt: now.Add(-18 * time.Second), StartedAt: now.Add(-18 * time.Second)},
	}
	s.snapshot.Approvals = []domain.Approval{
		{
			ID:        "appr-q1",
			ThreadID:  thr.ID,
			RunID:     "run-events-live",
			Method:    "item/tool/requestUserInput",
			Summary:   `{"questions":[{"id":"q1","header":"部署目标","question":"请选择本次发布的目标环境","isOther":true,"options":[{"label":"Staging 预发环境","description":"先部署到预发环境做自动化回归"},{"label":"Production 生产环境","description":"直接发布至线上主干"}]}]}`,
			Digest:    "dig-q1",
			State:     "pending",
			ExpiresAt: now.Add(4 * time.Minute),
		},
	}

	v := s.session(thr.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "ev/in", RunID: "run-events-live", Kind: "input", Title: "User", Text: "排查全链路事件并准备发布"},
		{Seq: 2, ID: "ev/plan", RunID: "run-events-live", Kind: "plan", Title: "Plan", Status: "inProgress", Text: `{"explanation":"按协议层到 UI 层逐步完成事件覆盖","steps":[{"step":"补齐 Codex / Claude / AGY 流式协议解析","status":"completed"},{"step":"接入实时计划卡片与上下文压缩提醒","status":"completed"},{"step":"渲染交互式提问与权限升级卡片","status":"inProgress"},{"step":"执行端到端单测与视觉截图验收","status":"pending"}]}`},
		{Seq: 3, ID: "ev/compact", RunID: "run-events-live", Kind: "event", Title: "compact", Status: "completed", Text: `{"trigger":"auto","preTokens":128000,"postTokens":24000}`},
		{Seq: 4, ID: "ev/reroute", RunID: "run-events-live", Kind: "event", Title: "reroute", Status: "completed", Text: `{"fromModel":"gpt-6.2-sol","toModel":"gpt-6.2-safe","reason":"highRiskCyberActivity"}`},
		{Seq: 5, ID: "ev/rl", RunID: "run-events-live", Kind: "event", Title: "ratelimit", Status: "warning", Text: `{"limitName":"5h","usedPercent":86,"resetsAt":1795182000}`},
		{Seq: 6, ID: "ev/hook", RunID: "run-events-live", Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"PreToolUse","durationMs":24,"message":"lint passed"}`},
		{Seq: 7, ID: "ev/guard", RunID: "run-events-live", Kind: "event", Title: "guardian", Status: "completed", Text: `{"status":"approved","riskLevel":"low","rationale":"Read-only command"}`},
		{Seq: 8, ID: "ev/retry", RunID: "run-events-live", Kind: "diagnostic", Title: "retry", Status: "warning", Text: `{"message":"HTTP 429 rate limited, retrying in 2s","willRetry":true}`},
	}

	tt := ui.NewTester(s.view, 1220, 920)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	for _, want := range []string{"执行计划", "2/4", "上下文已自动压缩", "模型已切换", "配额提醒", "自动安全审查", "自动重试中", "需要你的输入", "Staging 预发环境", "提交回答"} {
		if !tt.HasText(want) {
			t.Fatalf("expected UI to render %q, texts=%v", want, tt.Texts())
		}
	}

	// Click an option in the interactive user-input card to verify selection works cleanly
	if err := tt.Click("Staging 预发环境"); err != nil {
		t.Fatalf("click interactive option failed: %v", err)
	}
	tt.Frame()

}

func TestTimelineQuotaNoticeAnimatesOnceOnArrival(t *testing.T) {
	for _, reduceMotion := range []bool{false, true} {
		t.Run(fmt.Sprintf("reduce-motion=%t", reduceMotion), func(t *testing.T) {
			th := domain.Thread{ID: "quota-thread", Runtime: "codex"}
			run := domain.Run{ID: "quota-run", ThreadID: th.ID, State: domain.Running}
			s := &desktop{snapshot: domain.Snapshot{Runs: []domain.Run{run}}}
			s.prefs.Language = "zh-Hans"
			v := s.session(th.ID)
			history := domain.Entry{Seq: 1, ID: "history-quota", RunID: run.ID, Kind: "event", Title: "ratelimit", Text: `{"usedPercent":80}`}
			v.merge([]domain.Entry{history}, false)
			p := resolvePalette("spring-missive", false, ui.Preferences{})
			var viewContext *ui.Context
			tt := ui.NewTesterWith(func() {
				viewContext = ui.Current()
				historyRev := v.rxInit().historyRev
				ui.Watch(historyRev.Get, func(_, _ uint64) {
					s.syncLiveEntryArrivals(v, s.reduceMotionPeek())
				})
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.Canvas)).Children(func() {
					ui.For(func() []domain.Entry {
						_ = historyRev.Get()
						return v.history
					}, func(entry domain.Entry) string { return entry.ID }, func(entry domain.Entry) {
						s.entry(p, th, v, timelineRow{entry: entry})
					})
				})
			}, 760, 120, ui.TesterOptions{ReduceMotion: reduceMotion})
			if !tt.HasText("80%") || tt.FrameRequested() {
				t.Fatal("loaded quota notice must render without an entrance animation")
			}

			live := domain.Entry{Seq: 2, ID: "live-quota", RunID: run.ID, Kind: "event", Title: "ratelimit", Text: `{"usedPercent":87}`}
			viewContext.Post(func() { mergeUITestHistory(v, run.ID, live) })
			tt.Frame()
			if got := tt.FrameRequested(); got == reduceMotion {
				t.Fatalf("quota notice has pending animation frame=%t with Reduce Motion=%t", got, reduceMotion)
			}
			if !reduceMotion {
				start := tt.Image()
				tt.Advance(75 * time.Millisecond)
				middle := tt.Image()
				tt.Advance(180 * time.Millisecond)
				if bytes.Equal(start.Pix, middle.Pix) || bytes.Equal(middle.Pix, tt.Image().Pix) {
					t.Fatal("quota notice must render distinct start, middle, and settled frames")
				}
			}
			if !tt.HasText("87%") || tt.FrameRequested() {
				t.Fatal("quota notice must settle after its entrance")
			}
			live.Text = `{"usedPercent":89}`
			viewContext.Post(func() { mergeUITestHistory(v, run.ID, live) })
			tt.Frame()
			if !tt.HasText("89%") || tt.FrameRequested() {
				t.Fatalf("quota update did not settle in one frame: pending=%v texts=%v", tt.FrameRequested(), tt.Texts())
			}
		})
	}
}

func TestTurnWarningsPopover(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	th := s.snapshot.Threads[0]
	now := time.Now()
	const runID = "warning-run"
	const configMessage = "Codex is ignoring 1 unrecognized configuration setting.\ncomputer_use.windows.always_allowed_app_ids is ignored."
	s.snapshot.Runs = []domain.Run{
		{ID: runID, ThreadID: th.ID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-8 * time.Second)},
	}
	v := s.session(th.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "input", RunID: runID, Kind: "input", Title: "User", Text: "检查当前项目"},
		{Seq: 2, ID: "config-warning", RunID: runID, Kind: "diagnostic", Title: "warning", Status: "warning", Text: fmt.Sprintf(`{"source":"configWarning","message":%q}`, configMessage)},
		{Seq: 3, ID: "warning-duplicate", RunID: runID, Kind: "diagnostic", Title: "warning", Status: "warning", Text: fmt.Sprintf(`{"source":"warning","message":%q}`, configMessage)},
		{Seq: 4, ID: "feature-warning", RunID: runID, Kind: "diagnostic", Title: "warning", Status: "warning", Text: "Under-development features enabled: async_compaction. Under-development features are incomplete and may behave unpredictably."},
		{Seq: 5, ID: "retry", RunID: runID, Kind: "diagnostic", Title: "retry", Status: "warning", Text: "Retrying after a transient error."},
		{Seq: 6, ID: "quota", RunID: runID, Kind: "event", Title: "ratelimit", Status: "warning", Text: `{"usedPercent":86}`},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1220, 800)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if _, ok := tt.Find("提醒"); !ok {
		t.Fatal("missing warning icon before the assistant reply")
	}
	if !tt.HasText("配额提醒") || !tt.HasText("自动重试中") {
		t.Fatal("quota and retry must still appear inline")
	}

	const lastWarning = "Last warning: verify the new configuration."
	entries := make([]domain.Entry, 0, 15)
	firstSeq := int64(len(v.history) + 1)
	for i := 0; i < 12; i++ {
		message := fmt.Sprintf("Warning %d: A configuration setting will be removed in an upcoming release.", i+1)
		if i == 11 {
			message = lastWarning
		}
		entries = append(entries, domain.Entry{
			Seq: firstSeq + int64(i), ID: fmt.Sprintf("warning-%d", i), RunID: runID,
			Kind: "diagnostic", Title: "warning", Status: "warning", Text: message,
		})
	}
	seq := firstSeq + int64(len(entries)) - 1
	entries = append(entries,
		domain.Entry{Seq: seq + 1, ID: "preamble", RunID: runID, Kind: "assistant", Title: "Codex", Text: "我先检查项目入口。"},
		domain.Entry{Seq: seq + 2, ID: "thinking", RunID: runID, Kind: "reasoning", Text: "检查依赖和测试。"},
		domain.Entry{Seq: seq + 3, ID: "reply", RunID: runID, Kind: "assistant", Title: "Codex", Text: "项目入口和测试已经检查完毕。"},
	)
	viewContext.Post(func() {
		s.snapshot.Runs[0].State = domain.Completed
		s.snapshot.Runs[0].FinishedAt = now
		s.runsChanged()
		s.syncRunsSignals()
		mergeUITestHistory(v, "", entries...)
	})
	tt.Frame()

	var anchors []string
	for _, row := range s.buildTimelineRows(th.ID, v.history) {
		if len(row.warnings) > 0 {
			anchors = append(anchors, row.key)
		}
	}
	if !slices.Equal(anchors, []string{"reply"}) {
		t.Fatalf("expected one warning icon on the visible reply, got %v", anchors)
	}
	if tt.HasText("computer_use.windows.always_allowed_app_ids") || tt.HasText("async_compaction") {
		t.Fatal("ordinary warnings should be hidden until hovering")
	}
	bounds, ok := tt.Find("提醒")
	if !ok {
		t.Fatal("missing warning icon on the reply")
	}
	tt.MoveTo(ui.Point{X: bounds.X + bounds.W/2, Y: bounds.Y + bounds.H/2})
	if !tt.HasText("computer_use.windows.always_allowed_app_ids") || !tt.HasText("async_compaction") {
		t.Fatalf("expected both full warnings on initial hover, got %v", tt.Texts())
	}
	if count := strings.Count(strings.Join(tt.Texts(), "\n"), "computer_use.windows.always_allowed_app_ids"); count != 1 {
		t.Fatalf("expected one copy of the repeated warning, got %d", count)
	}
	list, ok := tt.Find("本轮提醒")
	if !ok {
		t.Fatal("missing warning list on hover")
	}
	x, y := list.X+list.W/2, list.Y+list.H/2
	tt.MoveTo(ui.Point{X: x, Y: y})
	tt.Advance(250 * time.Millisecond)
	if !tt.HasText("async_compaction") {
		t.Fatal("warning list closed while moving into it")
	}
	tt.Scroll(ui.Point{X: x, Y: y}, 0, 1500)
	tt.Advance(250 * time.Millisecond)
	last, ok := tt.Find(lastWarning)
	// The last row ends flush with the list bottom; float32 layout sums can
	// overshoot that edge by a few hundred-thousandths of a pixel.
	const edge = 0.01
	if !ok || last.Y < list.Y-edge || last.Y+last.H > list.Y+list.H+edge {
		t.Fatalf("scroll did not bring the last warning into view, list=%+v last=%+v", list, last)
	}
	tt.MoveTo(ui.Point{X: 10, Y: 10})
	tt.Advance(300 * time.Millisecond)
	if tt.HasText("async_compaction") {
		t.Fatal("warning list stayed open after leaving the icon and panel")
	}
	if err := tt.Click("提醒"); err != nil {
		t.Fatal(err)
	}
	tt.MoveTo(ui.Point{X: 10, Y: 10})
	tt.Advance(300 * time.Millisecond)
	if _, ok := tt.Find("本轮提醒"); !ok {
		t.Fatal("click should keep the warning list open after the pointer leaves")
	}
	tt.Key(0, ui.KeyEscape)
	if _, ok := tt.Find("本轮提醒"); ok {
		t.Fatal("Escape should close the pinned warning list")
	}

	viewContext.Post(func() {
		v.history = v.history[:6]
		v.historyRevision++
		v.syncTimelineSignals("")
	})
	tt.Frame()
	if _, ok := tt.Find("提醒"); !ok {
		t.Fatal("warning icon was lost for a turn that ended without a reply")
	}
	if err := tt.Click("提醒"); err != nil {
		t.Fatal(err)
	}
	if v.expanded["work-hdr/"+runID] {
		t.Fatal("opening warnings should not expand the work details")
	}
}

func TestDimOneClickInstallUsesDefaultMethod(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.probes["dim"] = agent.Info{Name: "DimAgent"}
	s.openSettings(1, "dim")
	tt := ui.NewTester(s.view, 1280, 900)
	tt.Frame()
	if err := tt.Click("一键安装"); err != nil {
		t.Fatal(err)
	}
	job := s.installJobs["dim"]
	if job.State != app.InstallRunning || job.Method != "" {
		t.Fatalf("one-click install must let the backend pick the method, got %+v", job)
	}
	if tt.HasText(s.tr("Official installer")) {
		t.Fatalf("pending install shows the wrong method, texts=%v", tt.Texts())
	}
}

func TestSettingsAgentProvidersAccountQuotaAndUpdateUI(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	now := time.Now()

	// Codex: update available (0.167.2 -> 0.171.0) + ChatGPT Pro account + credits + 7d/5h quota
	codexInfo := s.probes["codex"]
	codexInfo.Version = "codex-cli 0.167.2"
	codexInfo.Path = `C:\Users\19000\AppData\Local\Programs\OpenAI\Codex\bin\codex.exe`
	codexInfo.LatestVersion = "0.171.0"
	codexInfo.UpdateAvailable = true
	codexInfo.Account = &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: "chatgpt",
		Email:      "viking962@icloud.com",
		Plan:       "Pro",
	}
	codexInfo.Quota = &agent.QuotaInfo{
		Credits:      "47,960",
		ResetCredits: 3,
		Buckets: []agent.QuotaBucket{
			{ID: "codex:5h", Group: "Codex", Label: "5h", UsedPercent: 18, ResetsAt: now.Add(2*time.Hour + 15*time.Minute).Unix(), WindowMinutes: 300},
			{ID: "codex:7d", Group: "Codex", Label: "7d", UsedPercent: 4, ResetsAt: now.Add(5*24*time.Hour + 6*time.Hour).Unix(), WindowMinutes: 10080},
		},
	}
	s.probes["codex"] = codexInfo

	// Claude Code: update available (2.1.292 -> 2.1.329) + OAuth Max 20x + 5h/7d quota
	claudeInfo := s.probes["claude"]
	claudeInfo.Version = "2.1.292 (Claude Code)"
	claudeInfo.Path = `C:\Users\19000\AppData\Local\Microsoft\WinGet\Packages\Anthropic.ClaudeCode\claude.exe`
	claudeInfo.LatestVersion = "2.1.329"
	claudeInfo.UpdateAvailable = true
	claudeInfo.Account = &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: "oauth",
		Email:      "dev@anthropic-team.io",
		Plan:       "Max 20x",
		Workspace:  "Akivili Studio",
	}
	claudeInfo.Quota = &agent.QuotaInfo{
		Buckets: []agent.QuotaBucket{
			{ID: "five_hour", Group: "Claude", Label: "5h", UsedPercent: 74, ResetsAt: now.Add(1*time.Hour + 40*time.Minute).Unix(), WindowMinutes: 300},
			{ID: "seven_day", Group: "Claude", Label: "7d", UsedPercent: 28, ResetsAt: now.Add(4 * 24 * time.Hour).Unix(), WindowMinutes: 10080},
		},
	}
	s.probes["claude"] = claudeInfo

	// AGY: already up to date (1.5.13 == 1.5.13 -> NO Update button!) + 2 model quota groups
	agyInfo := s.probes["agy"]
	agyInfo.Available = true
	agyInfo.Version = "1.5.13"
	agyInfo.Path = `C:\Users\19000\AppData\Local\agy\bin\agy.exe`
	agyInfo.LatestVersion = "1.5.13"
	agyInfo.UpdateAvailable = false
	agyInfo.Account = &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: "google",
	}
	agyInfo.Quota = &agent.QuotaInfo{
		Buckets: []agent.QuotaBucket{
			{ID: "gemini-5h", Group: "Gemini Models", Label: "5h", UsedPercent: 15.4, ResetsAt: now.Add(2*time.Hour + 8*time.Minute).Unix(), WindowMinutes: 300},
			{ID: "gemini-weekly", Group: "Gemini Models", Label: "7d", UsedPercent: 52.5, ResetsAt: now.Add(5*24*time.Hour + 11*time.Hour).Unix(), WindowMinutes: 10080},
			{ID: "3p-5h", Group: "Claude and GPT models", Label: "5h", UsedPercent: 0, ResetsAt: now.Add(5 * time.Hour).Unix(), WindowMinutes: 300},
			{ID: "3p-weekly", Group: "Claude and GPT models", Label: "7d", UsedPercent: 7.5, ResetsAt: now.Add(4*24*time.Hour + 18*time.Hour).Unix(), WindowMinutes: 10080},
		},
	}
	s.probes["agy"] = agyInfo

	s.openSettings(1, "agy")
	tt, viewContext := newUITesterWithContext(s.view, 1420, 920)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// AGY is up-to-date: must NOT show Update button; must show "已是最新" and both quota groups
	for _, item := range tt.AccessAll() {
		if item.Role == ui.RoleButton && (item.Name == s.tr("Update") || strings.HasPrefix(item.Name, s.tr("Update to")+" ")) {
			t.Fatalf("up-to-date AGY rendered Update button %q", item.Name)
		}
	}
	for _, want := range []string{"v1.5.13", "已是最新", "账号与额度", "Gemini 模型", "Claude 与 GPT 模型", "剩余 85%", "剩余 48%", "剩余 100%", "剩余 93%"} {
		if !tt.HasText(want) {
			t.Fatalf("AGY provider page missing %q, texts=%v", want, tt.Texts())
		}
	}
	// Sidebar must show clean semver for Codex (not "codex-cli")
	if tt.HasText("codex-cli ·") {
		t.Fatal("sidebar should display parsed semver for Codex rather than 'codex-cli'")
	}

	// Switch to Codex: must show account email, plan badge, and quota.
	viewContext.Post(func() { s.openSettings(1, "codex") })
	tt.Frame()
	for _, want := range []string{"账号与额度", "viking962@icloud.com", "Pro", "每周额度"} {
		if !tt.HasText(want) {
			t.Fatalf("Codex provider page missing %q, texts=%v", want, tt.Texts())
		}
	}

	// Even if a probe transiently has Quota buckets without Account, still render a signed-in header row.
	codexNoAcc := s.probes["codex"]
	codexNoAcc.Account = nil
	viewContext.Post(func() {
		s.probes["codex"] = codexNoAcc
		s.bumpProbes()
	})
	tt.Frame()
	if !tt.HasText("ChatGPT 账号") || !tt.HasText("每周额度") {
		t.Fatalf("expected fallback signed-in account row when Account is nil alongside quota buckets, texts=%v", tt.Texts())
	}
	if btn, ok := tt.AccessByRole(ui.RoleButton, "可用重置 ×3"); !ok || !btn.Disabled {
		t.Fatal("reset credits without account identity should remain read-only")
	}
	viewContext.Post(func() {
		s.probes["codex"] = codexInfo
		s.bumpProbes()
		s.openSettings(1, "agy")
	})
	tt.Frame()

	// Switch to Codex: must show Update button + email + Pro + credits + reset credits + quota
	viewContext.Post(func() { s.openSettings(1, "codex") })
	tt.Frame()
	tt.Advance(220 * time.Millisecond)
	for _, want := range []string{"v0.167.2", "更新至 v0.171.0", "viking962@icloud.com", "Pro", "47,960", "可用重置 ×3", "剩余 82%", "剩余 96%"} {
		if !tt.HasText(want) {
			t.Fatalf("Codex provider page missing %q, texts=%v", want, tt.Texts())
		}
	}

	// Switch to Claude Code: must show Update button + OAuth account + Max 20x + 5h/7d quota
	viewContext.Post(func() { s.openSettings(1, "claude") })
	tt.Frame()
	tt.Advance(220 * time.Millisecond)
	for _, want := range []string{"v2.1.292", "更新至 v2.1.329", "dev@anthropic-team.io", "Max 20x", "剩余 26%", "剩余 72%"} {
		if !tt.HasText(want) {
			t.Fatalf("Claude provider page missing %q, texts=%v", want, tt.Texts())
		}
	}

	// Verify Claude Code with raw AuthMethod="none" never leaks literal "none" onto Usage dashboard.
	claudeNone := s.probes["claude"]
	claudeNone.Quota = nil
	claudeNone.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "none"}
	viewContext.Post(func() {
		s.probes["claude"] = claudeNone
		s.bumpProbes()
		s.openSettings(4, "")
	})
	tt.Frame()
	if tt.HasText("none") {
		t.Fatalf("Claude Code card must NOT display raw auth method 'none', texts=%v", tt.Texts())
	}
}

func TestSidebarCardHoverStabilityAndBranchDisplay(t *testing.T) {
	// Unit checks for displayThreadBranch & isAutoWorktreeBranch.
	projMain := domain.Project{ID: "proj-1", Name: "Akivili", Branch: "main"}
	projPlain := domain.Project{ID: "proj-plain", Name: "Notes", Branch: ""}
	cases := []struct {
		name   string
		thread domain.Thread
		proj   domain.Project
		want   string
	}{
		{
			name:   "auto worktree hex id resolves to project branch",
			thread: domain.Thread{ID: "1364c07e0eb50a3ff88c0961", Branch: "kephal/1364c07e0eb50a3ff88c0961"},
			proj:   projMain,
			want:   "main",
		},
		{
			name:   "auto worktree matching thread id resolves to project branch",
			thread: domain.Thread{ID: "thr-custom-id", Branch: "kephal/thr-custom-id"},
			proj:   projMain,
			want:   "main",
		},
		{
			name:   "any single-prefix auto worktree matching thread id resolves to project branch",
			thread: domain.Thread{ID: "5b64fc2819665edd3690bee3", Branch: "wt/5b64fc2819665edd3690bee3"},
			proj:   projMain,
			want:   "main",
		},
		{
			name:   "human named kephal branch preserved",
			thread: domain.Thread{ID: "thr-1", Branch: "kephal/ui-redesign"},
			proj:   projMain,
			want:   "kephal/ui-redesign",
		},
		{
			name:   "regular feature branch preserved",
			thread: domain.Thread{ID: "thr-2", Branch: "feat/sidebar-polish"},
			proj:   projMain,
			want:   "feat/sidebar-polish",
		},
		{
			name:   "empty thread branch falls back to project branch",
			thread: domain.Thread{ID: "thr-3", Branch: ""},
			proj:   projMain,
			want:   "main",
		},
		{
			name:   "plain non-git folder returns empty string",
			thread: domain.Thread{ID: "thr-4", Branch: ""},
			proj:   projPlain,
			want:   "",
		},
	}
	for _, tc := range cases {
		if got := displayThreadBranch(tc.thread, tc.proj); got != tc.want {
			t.Fatalf("%s: displayThreadBranch = %q, want %q", tc.name, got, tc.want)
		}
	}

	// Verify worktree UI context stays strictly hidden unless worktree mode is opted in.
	localProj := domain.Project{ID: "p-loc", Name: "Demo", Path: "/repo/demo", GitRoot: "/repo/demo", Branch: "main", BaseCommit: "abc"}
	optInProj := localProj
	optInProj.WorkspaceMode = domain.WorkspaceWorktree
	localThread := domain.Thread{ID: "t-loc", ProjectID: localProj.ID, Worktree: "/repo/demo", Branch: "main"}
	isolatedThread := domain.Thread{ID: "t-wt", ProjectID: localProj.ID, Worktree: "/home/dev/.kephal/worktrees/t-wt", Branch: "kephal/t-wt"}
	if showsWorktreeContext(localThread, localProj) {
		t.Fatal("local checkout session must not show worktree context")
	}
	if showsWorktreeContext(isolatedThread, localProj) {
		t.Fatal("project without opt-in worktree mode must not show worktree context")
	}
	if !showsWorktreeContext(isolatedThread, optInProj) {
		t.Fatal("opt-in isolated worktree session should show worktree context")
	}
	perSessionWT := isolatedThread
	perSessionWT.WorkspaceMode = domain.WorkspaceWorktree
	if !showsWorktreeContext(perSessionWT, localProj) {
		t.Fatal("per-session opt-in worktree should show worktree context on default-local project")
	}
	sMenu := demoDesktop()
	sMenu.prefs.Language = "zh-CN"
	sMenu.snapshot.Projects = []domain.Project{localProj}
	localItems := sMenu.threadMenuItems(localThread, "main", false)
	for _, it := range localItems {
		if it.Key == "copy-wt" && it.Label != "复制目录路径" {
			t.Fatalf("expected local session menu item to say 复制目录路径, got %q", it.Label)
		}
	}
	sMenu.snapshot.Projects = []domain.Project{optInProj}
	wtItems := sMenu.threadMenuItems(isolatedThread, "main", false)
	for _, it := range wtItems {
		if it.Key == "copy-wt" && it.Label != "复制工作树路径" {
			t.Fatalf("expected opt-in worktree session menu item to say 复制工作树路径, got %q", it.Label)
		}
	}

	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	now := time.Now().UTC()
	s.snapshot.Threads = []domain.Thread{
		{
			ID:        "1364c07e0eb50a3ff88c0961",
			ProjectID: "proj-1",
			Title:     "扫描一下当前项目",
			Runtime:   "agy",
			Model:     "gemini-3.1-pro",
			Branch:    "kephal/1364c07e0eb50a3ff88c0961",
			Worktree:  `C:\Users\dev\.kephal\worktrees\1364c07e0eb50a3ff88c0961`,
		},
		{
			ID:        "a9f12c40e12b9d7711223344",
			ProjectID: "proj-2",
			Title:     "优化侧边栏卡片交互与分支展示",
			Runtime:   "codex",
			Model:     "gpt-5.4",
			Branch:    "kephal/a9f12c40e12b9d7711223344",
			Worktree:  `C:\Users\dev\.kephal\worktrees\a9f12c40e12b9d7711223344`,
		},
	}
	s.snapshot.Runs = []domain.Run{
		{
			ID:        "r-card-1",
			ThreadID:  "1364c07e0eb50a3ff88c0961",
			Kind:      "agent",
			State:     domain.Completed,
			CreatedAt: now.Add(-1 * time.Hour),
		},
		{
			ID:        "r-card-2",
			ThreadID:  "a9f12c40e12b9d7711223344",
			Kind:      "agent",
			State:     domain.Completed,
			CreatedAt: now.Add(-2 * time.Hour),
		},
	}
	s.selected = "1364c07e0eb50a3ff88c0961"

	tt := ui.NewTester(s.view, 1280, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Verify auto worktree branch IDs are NOT rendered; real branch names ARE rendered.
	for _, forbidden := range []string{"kephal/1364c07e0eb50a3ff88c0961", "kephal/a9f12c40e12b9d7711223344"} {
		if tt.HasText(forbidden) {
			t.Fatalf("sidebar card should not render raw auto worktree branch %q, texts=%v", forbidden, tt.Texts())
		}
	}
	for _, want := range []string{"main", "feat/ui-v2"} {
		if !tt.HasText(want) {
			t.Fatalf("sidebar card should render clean branch name %q, texts=%v", want, tt.Texts())
		}
	}

	card1Idle, ok1 := tt.AccessByRole(ui.RoleButton, "扫描一下当前项目")
	card2Idle, ok2 := tt.AccessByRole(ui.RoleButton, "优化侧边栏卡片交互与分支展示")
	if !ok1 || !ok2 {
		t.Fatalf("expected both sidebar session cards in accessibility tree (ok1=%v ok2=%v)", ok1, ok2)
	}

	// Hover the first (selected) card: "归档" appears, height & sibling position must remain identical (0px jump).
	tt.MoveTo(ui.Point{X: card1Idle.Bounds.X + card1Idle.Bounds.W*0.5, Y: card1Idle.Bounds.Y + card1Idle.Bounds.H*0.5})
	tt.Advance(200 * time.Millisecond)

	if !tt.HasText("归档") {
		t.Fatalf("expected hover archive action '归档' on card1, texts=%v", tt.Texts())
	}
	card1Hover, ok1h := tt.AccessByRole(ui.RoleButton, "扫描一下当前项目")
	card2AfterHover1, ok2h := tt.AccessByRole(ui.RoleButton, "优化侧边栏卡片交互与分支展示")
	if !ok1h || !ok2h {
		t.Fatalf("expected cards present while hovered (ok1=%v ok2=%v)", ok1h, ok2h)
	}
	if math.Abs(float64(card1Hover.Bounds.H-card1Idle.Bounds.H)) > 0.01 {
		t.Fatalf("selected card grew on hover: idle H=%.2f -> hover H=%.2f", card1Idle.Bounds.H, card1Hover.Bounds.H)
	}
	if math.Abs(float64(card2AfterHover1.Bounds.Y-card2Idle.Bounds.Y)) > 0.01 {
		t.Fatalf("sibling card shifted vertically on hover: idle Y=%.2f -> hover Y=%.2f", card2Idle.Bounds.Y, card2AfterHover1.Bounds.Y)
	}

	// Hover the second (unselected) card: must also remain identically sized.
	tt.MoveTo(ui.Point{X: card2Idle.Bounds.X + card2Idle.Bounds.W*0.5, Y: card2Idle.Bounds.Y + card2Idle.Bounds.H*0.5})
	tt.Advance(200 * time.Millisecond)

	card2Hover, ok2b := tt.AccessByRole(ui.RoleButton, "优化侧边栏卡片交互与分支展示")
	if !ok2b {
		t.Fatal("expected card2 present while hovered")
	}
	if math.Abs(float64(card2Hover.Bounds.H-card2Idle.Bounds.H)) > 0.01 {
		t.Fatalf("unselected card grew on hover: idle H=%.2f -> hover H=%.2f", card2Idle.Bounds.H, card2Hover.Bounds.H)
	}

}

func TestSubagentIdentityCardNoRightOverflow(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	threadID := s.selected
	runID := "run-sub-overflow-1"
	s.snapshot.Runs = []domain.Run{{
		ID:         runID,
		ThreadID:   threadID,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-60 * time.Second),
		StartedAt:  now.Add(-58 * time.Second),
		FinishedAt: now.Add(-7 * time.Second),
	}}
	v := s.session(threadID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "e-in", RunID: runID, Kind: "input", Title: "User", Text: "检查子智能体面板排版"},
		{
			Seq: 2, ID: "sub-kuhn", RunID: runID, Kind: "tool", Title: "spawn_agent", Status: "completed",
			StartedAt: now.Add(-58 * time.Second), EndedAt: now.Add(-7 * time.Second),
			Text: `{"nickname":"Kuhn","agent_path":"/root/scale_review","model":"gpt-6.2-sol","reasoning_effort":"max","result":"长会话审查未发现必须阻止推送的问题。"}`,
		},
		{Seq: 3, ID: "e-asst", RunID: runID, Kind: "assistant", Title: "Codex", Text: "已完成审查。", Status: "completed"},
	}
	s.selectedSubagentID = "sub-kuhn"
	s.subagentPanelOpen = true

	const winW = 1280
	tt := ui.NewTester(s.view, winW, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)

	// The identity card's copy button must sit comfortably inside the floating panel's right inset
	// (panel right margin 10 + card outer padding 12 + card inner padding 12 = 34px from window right edge).
	copyBtn, ok := tt.AccessByRole(ui.RoleButton, "Copy")
	if !ok {
		copyBtn, ok = tt.AccessByRole(ui.RoleButton, "复制")
	}
	if !ok {
		t.Fatalf("expected identity card copy button in subagent panel, texts=%v", tt.Texts())
	}
	rightGap := float32(winW) - (copyBtn.Bounds.X + copyBtn.Bounds.W)
	if rightGap < 28 {
		t.Fatalf("subagent identity card copy button overflowed/clipped right edge: bounds=%+v rightGap=%.1fpx (want >=28px)", copyBtn.Bounds, rightGap)
	}
}

func TestConcurrentAgentUpdatesRefreshCompletedRuntimeImmediately(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()

	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}

	var (
		mu         sync.Mutex
		probedRTs  []string
		statusTick int
	)
	finishedAt := time.Now().UTC()
	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			switch req.Method {
			case "runtime.install.status":
				mu.Lock()
				statusTick++
				mu.Unlock()
				// Pi is STILL updating, while DimAgent has already completed updating to 0.1.0-alpha.31.
				return app.InstallStatusResponse{
					Jobs: map[string]app.InstallJob{
						"pi": {
							Runtime: "pi",
							Method:  "official",
							Action:  "update",
							State:   app.InstallRunning,
							Message: "Updating…",
						},
						"dim": {
							Runtime:    "dim",
							Method:     "npm",
							Action:     "update",
							State:      app.InstallSucceeded,
							Message:    "Update completed.",
							BinaryPath: "/opt/homebrew/bin/dim",
							Version:    "0.1.0-alpha.31",
							FinishedAt: finishedAt,
						},
					},
				}, nil
			case "probe":
				var p app.ProbeParams
				if err := json.Unmarshal(req.Params, &p); err != nil {
					return nil, err
				}
				mu.Lock()
				probedRTs = append(probedRTs, p.Runtime)
				mu.Unlock()
				if p.Runtime == "dim" {
					return map[string]agent.Info{
						"dim": {
							Name:            "DimAgent",
							Path:            "/opt/homebrew/bin/dim",
							Version:         "0.1.0-alpha.31",
							LatestVersion:   "0.1.0-alpha.31",
							UpdateAvailable: false,
							Available:       true,
							Account:         &agent.AccountInfo{LoggedIn: true},
						},
					}, nil
				}
				return map[string]agent.Info{}, nil
			default:
				return nil, fmt.Errorf("unexpected IPC method %q", req.Method)
			}
		})
	}()

	uiQueue := make(chan func(), 32)
	drainUI := func() {
		for {
			select {
			case fn := <-uiQueue:
				fn()
			default:
				return
			}
		}
	}

	s := demoDesktop()
	s.ctx = ctx
	s.connected = true
	s.client = ipc.Client{DataDir: dir}
	s.postOverride = func(fn func()) { uiQueue <- fn }
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.probes["pi"] = agent.Info{
		Name:            "Pi",
		Path:            "/opt/homebrew/bin/pi",
		Version:         "0.63.0",
		LatestVersion:   "0.64.0",
		UpdateAvailable: true,
		Available:       true,
	}
	s.probes["dim"] = agent.Info{
		Name:            "DimAgent",
		Path:            "/opt/homebrew/bin/dim",
		Version:         "0.1.0-alpha.30",
		LatestVersion:   "0.1.0-alpha.31",
		UpdateAvailable: true,
		Available:       true,
		Account:         &agent.AccountInfo{LoggedIn: true},
	}
	s.installJobs = map[string]app.InstallJob{
		"pi":  {Runtime: "pi", Method: "official", Action: "update", State: app.InstallRunning, Message: "Updating…"},
		"dim": {Runtime: "dim", Method: "npm", Action: "update", State: app.InstallRunning, Message: "Updating…"},
	}

	s.openSettings(1, "dim")
	// Drain status + probe callbacks triggered by loadInstallStatus / ensureInstallPoll.
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		drainUI()
		mu.Lock()
		gotDimProbe := slices.Contains(probedRTs, "dim")
		mu.Unlock()
		if s.installJobs["dim"].State == app.InstallSucceeded &&
			s.probes["dim"].Version == "0.1.0-alpha.31" &&
			!s.probes["dim"].UpdateAvailable &&
			gotDimProbe {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	drainUI()

	// Pi MUST still be running (never waited on Pi to finish).
	if s.installJobs["pi"].State != app.InstallRunning {
		t.Fatalf("expected Pi to remain InstallRunning, got %+v", s.installJobs["pi"])
	}
	if !s.installPolling {
		t.Fatal("expected install poller to stay active while Pi is still running")
	}
	// DimAgent MUST already reflect 0.1.0-alpha.31 and clear UpdateAvailable immediately!
	dimInfo := s.probes["dim"]
	if dimInfo.Version != "0.1.0-alpha.31" || dimInfo.UpdateAvailable {
		t.Fatalf("expected DimAgent probe refreshed immediately while Pi is still running, got %+v", dimInfo)
	}
	mu.Lock()
	gotProbed := slices.Clone(probedRTs)
	mu.Unlock()
	if !slices.Contains(gotProbed, "dim") {
		t.Fatalf("expected targeted probe for dim, got %v", gotProbed)
	}

	// Render Settings -> Agent Providers and assert UI matches updated DimAgent while Pi still updates.
	tt := ui.NewTester(s.view, 1280, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if tt.HasText("v0.1.0-alpha.30") {
		t.Fatalf("stale pre-update version badge v0.1.0-alpha.30 still rendered while Pi updates: texts=%v", tt.Texts())
	}
	if !tt.HasText("v0.1.0-alpha.31") {
		t.Fatalf("expected updated version badge v0.1.0-alpha.31, texts=%v", tt.Texts())
	}
	if tt.HasText("更新至 v0.1.0-alpha.31") {
		t.Fatalf("stale update button still shown for already-updated DimAgent: texts=%v", tt.Texts())
	}
	if !tt.HasText(s.tr("Updating…")) {
		t.Fatalf("expected Pi card to still show Updating… while DimAgent is refreshed: texts=%v", tt.Texts())
	}
}

func TestCompletedUpdateIgnoresStaleInFlightProbeAndQueuesFollowUp(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()

	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}

	releaseStaleProbe := make(chan struct{})
	staleProbeStarted := make(chan struct{}, 1)
	var (
		mu         sync.Mutex
		probeCount int
	)
	go func() {
		_ = ipc.Serve(ctx, ln, func(callCtx context.Context, req ipc.Request) (any, error) {
			if req.Method != "probe" {
				return nil, fmt.Errorf("unexpected IPC method %q", req.Method)
			}
			mu.Lock()
			probeCount++
			n := probeCount
			mu.Unlock()
			if n == 1 {
				select {
				case staleProbeStarted <- struct{}{}:
				default:
				}
				select {
				case <-releaseStaleProbe:
				case <-callCtx.Done():
					return nil, callCtx.Err()
				}
				// Stale pre-update response carrying the old version.
				return map[string]agent.Info{
					"dim": {
						Name:            "DimAgent",
						Path:            "/opt/homebrew/bin/dim",
						Version:         "0.1.0-alpha.30",
						LatestVersion:   "0.1.0-alpha.31",
						UpdateAvailable: true,
						Available:       true,
					},
				}, nil
			}
			// Second probe returns the freshly updated binary metadata.
			return map[string]agent.Info{
				"dim": {
					Name:            "DimAgent",
					Path:            "/opt/homebrew/bin/dim",
					Version:         "0.1.0-alpha.31",
					LatestVersion:   "0.1.0-alpha.31",
					UpdateAvailable: false,
					Available:       true,
					Models:          []domain.ModelInfo{{ID: "dim-latest", Name: "Dim Latest"}},
				},
			}, nil
		})
	}()

	uiQueue := make(chan func(), 32)
	drainUI := func() {
		for {
			select {
			case fn := <-uiQueue:
				fn()
			default:
				return
			}
		}
	}

	s := demoDesktop()
	s.ctx = ctx
	s.connected = true
	s.client = ipc.Client{DataDir: dir}
	s.postOverride = func(fn func()) { uiQueue <- fn }
	s.probes["dim"] = agent.Info{
		Name:            "DimAgent",
		Path:            "/opt/homebrew/bin/dim",
		Version:         "0.1.0-alpha.30",
		LatestVersion:   "0.1.0-alpha.31",
		UpdateAvailable: true,
		Available:       true,
	}
	s.installJobs = map[string]app.InstallJob{
		"pi":  {Runtime: "pi", Action: "update", State: app.InstallRunning},
		"dim": {Runtime: "dim", Action: "update", State: app.InstallRunning},
	}

	// Start a pre-update probe for dim and wait until it is actively in flight.
	s.probeRuntimesWith([]string{"dim"}, false)
	select {
	case <-staleProbeStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for initial probe to start")
	}

	// Dim finishes updating while Pi is still running AND while the stale probe is still in flight.
	s.applyInstallStatus(app.InstallStatusResponse{
		Jobs: map[string]app.InstallJob{
			"pi": {Runtime: "pi", Action: "update", State: app.InstallRunning},
			"dim": {
				Runtime:    "dim",
				Action:     "update",
				State:      app.InstallSucceeded,
				BinaryPath: "/opt/homebrew/bin/dim",
				Version:    "0.1.0-alpha.31",
				FinishedAt: time.Now().UTC(),
			},
		},
	})
	if s.probes["dim"].Version != "0.1.0-alpha.31" || s.probes["dim"].UpdateAvailable {
		t.Fatalf("expected immediate optimistic probe reconcile, got %+v", s.probes["dim"])
	}

	// Release the stale probe; it must NOT regress dim back to 0.1.0-alpha.30 and MUST trigger the queued post-update probe.
	close(releaseStaleProbe)
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		drainUI()
		if s.probes["dim"].Version != "0.1.0-alpha.31" {
			t.Fatalf("stale in-flight probe regressed DimAgent version to %q", s.probes["dim"].Version)
		}
		if len(s.probes["dim"].Models) > 0 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	drainUI()
	if s.probes["dim"].Version != "0.1.0-alpha.31" || s.probes["dim"].UpdateAvailable || len(s.probes["dim"].Models) == 0 {
		t.Fatalf("expected queued post-update probe to populate fresh catalog without regression, got %+v", s.probes["dim"])
	}
}

func TestConcurrentAuthRefreshesCompletedRuntimeImmediately(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()

	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}

	var (
		mu        sync.Mutex
		probedRTs []string
	)
	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method != "probe" {
				return nil, fmt.Errorf("unexpected IPC method %q", req.Method)
			}
			var p app.ProbeParams
			if err := json.Unmarshal(req.Params, &p); err != nil {
				return nil, err
			}
			mu.Lock()
			probedRTs = append(probedRTs, p.Runtime)
			mu.Unlock()
			return map[string]agent.Info{
				p.Runtime: {
					Name:      runtimeName(p.Runtime),
					Available: true,
					Account:   &agent.AccountInfo{LoggedIn: true, Email: "claude@example.test"},
				},
			}, nil
		})
	}()

	uiQueue := make(chan func(), 16)
	s := demoDesktop()
	s.ctx = ctx
	s.connected = true
	s.client = ipc.Client{DataDir: dir}
	s.postOverride = func(fn func()) { uiQueue <- fn }
	s.authJobs = map[string]app.AuthJob{
		"codex":  {Runtime: "codex", Action: "login", State: app.AuthRunning},
		"claude": {Runtime: "claude", Action: "login", State: app.AuthRunning},
	}

	// Claude finishes OAuth sign-in while Codex is still waiting on browser login.
	s.applyAuthStatus(app.AuthStatusResponse{
		Jobs: map[string]app.AuthJob{
			"codex": {Runtime: "codex", Action: "login", State: app.AuthRunning},
			"claude": {
				Runtime: "claude",
				Action:  "login",
				State:   app.AuthSucceeded,
				Account: &agent.AccountInfo{LoggedIn: true, Email: "claude@example.test"},
			},
		},
	})

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case fn := <-uiQueue:
			fn()
		default:
			time.Sleep(10 * time.Millisecond)
		}
		if acc := s.probes["claude"].Account; acc != nil && acc.Email == "claude@example.test" {
			break
		}
	}
	mu.Lock()
	got := slices.Clone(probedRTs)
	mu.Unlock()
	if !slices.Equal(got, []string{"claude"}) {
		t.Fatalf("expected immediate probe only for completed auth runtime [claude], got %v", got)
	}
}

func TestCodexNonBlockingAskUIAndSteerSubmission(t *testing.T) {
	// 1. Tool classifier recognizes Codex async ask tools
	ptAsync := demoDesktop().classifyToolEntry(domain.Entry{
		ID:     "t-async-ask",
		Kind:   "tool",
		Title:  "request_user_input_async",
		Status: "completed",
		Text:   `{"questions":[{"title":"Keep telemetry enabled?"}]}`,
	})
	if ptAsync.Category != toolCatMCP || ptAsync.VerbDone != "向你提问" || ptAsync.Object != "Keep telemetry enabled?" {
		t.Fatalf("expected request_user_input_async classified as ask tool with title label, got %+v", ptAsync)
	}

	// 2. Non-blocking item/tool/requestUserInput must NOT hijack sidebar pending-approval badge or NowLine into paused wait
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	now := time.Now().UTC()
	runID := "run-nb-codex"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  s.selected,
		Kind:      "agent",
		State:     domain.Running,
		StartedAt: now.Add(-12 * time.Second),
	}}
	s.snapshot.Approvals = []domain.Approval{{
		ID:        "ap-nb-1",
		ThreadID:  s.selected,
		RunID:     runID,
		Method:    "item/tool/requestUserInput",
		State:     "pending",
		Summary:   `{"isBlocking":false,"autoResolutionMs":60000,"questions":[{"id":"fmt","header":"Format","question":"Prefer JSON or YAML output?","isOther":true,"options":[{"label":"JSON"},{"label":"YAML"}]}]}`,
		ExpiresAt: now.Add(60 * time.Second),
	}}
	v := s.session(s.selected)
	v.draft = "unsent composer text"
	v.history = []domain.Entry{
		{Seq: 1, ID: "nb/in", RunID: runID, Kind: "input", Title: "User", Text: "Generate config exporter"},
		{Seq: 2, ID: "nb/t1", RunID: runID, Kind: "tool", Title: "read_file", Status: "inProgress", Text: `{"path":"internal/app/app.go"}`},
	}

	if s.threadHasPendingApproval(s.selected) {
		t.Fatal("non-blocking item/tool/requestUserInput must not mark threadHasPendingApproval=true")
	}
	selThread, _ := s.thread(s.selected)
	nowInfo := s.deriveNowLineInfo(selThread, s.snapshot.Runs[0], v, now)
	if nowInfo.kind == nowKindWait {
		t.Fatalf("non-blocking ask must not hijack NowLine into waiting state: %+v", nowInfo)
	}

	tt, viewContext := newUITesterWithContext(s.view, 1200, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if !tt.HasText("异步提问") || !tt.HasText("后台继续运行") || !tt.HasText("Prefer JSON or YAML output?") {
		t.Fatalf("expected non-blocking approval card rendered with async badge, got texts=%v", tt.Texts())
	}

	// 3. Persistent async_user_input event card renders above composer, submits via steer while active without clobbering draft, and dismisses
	viewContext.Post(func() {
		prev := s.snapshot
		s.snapshot.Approvals = nil
		s.syncSnapshotSignals(prev, s.snapshot)
		mergeUITestHistory(v, runID, domain.Entry{
			Seq:    3,
			ID:     "async-ask-msg-1",
			RunID:  runID,
			Kind:   "event",
			Title:  "async_user_input",
			Status: "completed",
			Text:   `{"isBlocking":false,"delivery":"async","questions":[{"id":"q-0","question":"Should I also update the README?","isOther":true,"options":[{"label":"Yes, update README"},{"label":"Skip README"}]}]}`,
		})
	})
	tt.Frame()
	if !tt.HasText("Should I also update the README?") || !tt.HasText("Yes, update README") {
		t.Fatalf("expected async_user_input interactive card above composer, got texts=%v", tt.Texts())
	}
	if err := tt.Click("Yes, update README"); err != nil {
		t.Fatalf("click async option: %v", err)
	}
	tt.Frame()
	if err := tt.Click("提交回答"); err != nil {
		t.Fatalf("click submit async answer: %v", err)
	}
	tt.Frame()

	if v.draft != "unsent composer text" {
		t.Fatalf("submitting async ask must not touch composer draft, got %q", v.draft)
	}
	if len(pendingAsyncUserInputEntries(v)) != 0 {
		t.Fatalf("expected async ask dismissed after reply, still pending: %+v", pendingAsyncUserInputEntries(v))
	}
	last := v.history[len(v.history)-1]
	if last.Kind != "steer" || last.RunID != runID || !strings.Contains(last.Text, "Yes, update README") {
		t.Fatalf("expected active-run async ask answer appended as steer entry, got %+v", last)
	}

	// 4. After turn completes (idle), answering a fresh async_user_input queues a new follow-up run
	viewContext.Post(func() {
		s.snapshot.Runs[0].State = domain.Completed
		s.snapshot.Runs[0].FinishedAt = now
		s.runsChanged()
		s.syncRunsSignals()
		mergeUITestHistory(v, "", domain.Entry{
			Seq:    5,
			ID:     "async-ask-msg-2",
			RunID:  runID,
			Kind:   "event",
			Title:  "async_user_input",
			Status: "completed",
			Text:   `{"isBlocking":false,"delivery":"async","questions":[{"id":"q-0","question":"Tag release after build?","isOther":true,"options":[{"label":"Tag v1.2.0"},{"label":"No tag"}]}]}`,
		})
	})
	tt.Frame()
	if err := tt.Click("Tag v1.2.0"); err != nil {
		t.Fatalf("click idle async option: %v", err)
	}
	tt.Frame()
	if err := tt.Click("提交回答"); err != nil {
		t.Fatalf("click submit idle async answer: %v", err)
	}
	tt.Frame()
	queued := s.queuedAgentRuns(s.selected)
	if len(queued) != 1 || !strings.Contains(queued[0].Input, "Tag v1.2.0") {
		t.Fatalf("expected idle async ask answer to enqueue follow-up run, got %+v", queued)
	}
	if v.draft != "unsent composer text" {
		t.Fatalf("idle async ask submission must preserve composer draft, got %q", v.draft)
	}

	// 5. A subsequent user input entry must automatically retire earlier unanswered async asks
	viewContext.Post(func() {
		mergeUITestHistory(v, "",
			domain.Entry{Seq: 6, ID: "async-ask-old", RunID: runID, Kind: "event", Title: "async_user_input", Status: "completed", Text: `{"questions":[{"id":"q-0","question":"Old question?"}]}`},
			domain.Entry{Seq: 7, ID: "new-user-in", RunID: "run-next", Kind: "input", Title: "User", Text: "New prompt"},
		)
	})
	tt.Frame()
	if got := pendingAsyncUserInputEntries(v); len(got) != 0 {
		t.Fatalf("expected older async_user_input before Kind=input retired, got %+v", got)
	}
}

func TestSidebarRunningCardAndContextMenuStayFresh(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.Language = "en"
	now := time.Now().UTC()
	th := domain.Thread{
		ID:        "th-live-meta",
		ProjectID: "proj-1",
		Title:     "Initial Running Title",
		Runtime:   "codex",
		Model:     "gpt-5.4",
		Effort:    domain.EffortMedium,
		Branch:    "",
	}
	s.snapshot.Projects = []domain.Project{{ID: "proj-1", Name: "Demo", Path: "/tmp/demo", Branch: ""}}
	s.snapshot.Threads = []domain.Thread{th}
	s.snapshot.Runs = []domain.Run{{
		ID:        "run-live-meta",
		ThreadID:  th.ID,
		Kind:      "agent",
		State:     domain.Running,
		StartedAt: now.Add(-5 * time.Second),
	}}
	s.selected = th.ID

	// Initially neither thread nor project has a branch -> copy-branch hidden.
	if got := s.threadRawBranch(th); got != "" {
		t.Fatalf("expected empty raw branch initially, got %q", got)
	}
	hasCopyBranch := func(items []overlay.MenuItem) bool {
		for _, it := range items {
			if it.Key == "copy-branch" {
				return true
			}
		}
		return false
	}
	if hasCopyBranch(s.threadMenuItems(th, s.threadRawBranch(th), false)) {
		t.Fatal("expected copy-branch hidden when branch is empty")
	}

	// Render sidebarRunningCard and verify live updates when thread metadata changes.
	tt, viewContext := newUITesterWithContext(func() {
		s.sidebarRunningCard(s.palPeek(), th, now)
	}, 360, 120)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if !tt.HasText("Initial Running Title") {
		t.Fatalf("expected initial running card title, got texts=%v", tt.Texts())
	}

	viewContext.Post(func() {
		prev := s.snapshot
		updated := th
		updated.Title = "Updated Running Title"
		updated.Runtime = "claude"
		updated.Model = "claude-opus-4-6"
		updated.Effort = domain.EffortHigh
		updated.Branch = "feat/checkout-branch"
		s.snapshot.Threads = []domain.Thread{updated}
		s.syncSnapshotSignals(prev, s.snapshot)
	})
	tt.Frame()
	if !tt.HasText("Updated Running Title") {
		t.Fatalf("expected running card to display updated title without remount, got texts=%v", tt.Texts())
	}

	liveTh, ok := s.thread(th.ID)
	if !ok {
		t.Fatal("expected live thread in snapshot")
	}
	if got := s.threadRawBranch(liveTh); got != "feat/checkout-branch" {
		t.Fatalf("expected live branch feat/checkout-branch, got %q", got)
	}
	if !hasCopyBranch(s.threadMenuItems(liveTh, s.threadRawBranch(liveTh), false)) {
		t.Fatal("expected copy-branch shown after checkout")
	}
	// If thread branch clears and project has a branch, live resolution falls back to project branch.
	s.snapshot.Projects[0].Branch = "main"
	liveTh.Branch = ""
	if got := s.threadRawBranch(liveTh); got != "main" {
		t.Fatalf("expected fallback to project branch main, got %q", got)
	}
}
