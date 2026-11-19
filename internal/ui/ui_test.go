package ui

import (
	"image/png"
	"os"
	"path/filepath"
	"testing"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
	agent "akivli/internal/runtime"
	"akivli/internal/workspace"
	"github.com/egoist/mygo/ui"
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
			"codex":  {Mode: domain.ModeBypass, Model: "gpt-5.3-codex", Effort: domain.EffortHigh, ServiceTier: domain.TierFast, ExtraArgs: "--enable web_search_request"},
			"claude": {Mode: domain.ModeBypass, Model: "claude-sonnet-4-6", Effort: domain.EffortHigh},
			"agy":    {Mode: domain.ModeBypass, Model: "gemini-3-pro", Effort: domain.EffortMedium},
		}},
		prefs: prefs{
			LayoutVersion: 2,
			Language:      "zh-Hans",
			Appearance:    "dark",
			Theme:         "t3-code",
			Sidebar:       264,
			Main:          62,
			TerminalSplit: 70,
			ShowWorkspace: true,
			ShowChecks:    true,
			BottomTab:     0,
			Settled:       map[string]bool{"thr-5": true},
		},
		probes: map[string]agent.Info{
			"codex":  {Available: true, Version: "0.167.2", Path: `C:\Users\dev\AppData\Local\Programs\OpenAI\Codex\bin\codex.exe`, Diagnostic: "The app-server handshake passed."},
			"claude": {Available: true, Version: "2.1.292 (Claude Code)", Path: `C:\Users\dev\AppData\Local\Microsoft\WinGet\Packages\Anthropic.ClaudeCode\claude.exe`, Diagnostic: "CLI detected. Supports safe plan, auto-edit, and bypass launch modes."},
			"agy":    {Available: false, Diagnostic: "AGY CLI executable was not found on PATH."},
		},
		snapshot: domain.Snapshot{
			Projects: []domain.Project{
				{ID: "proj-1", Name: "Akivili", Path: `D:\code\Akivili`, Branch: "main", HasChanges: true},
				{ID: "proj-2", Name: "lobe-workbench", Path: `D:\code\lobe-workbench`, Branch: "feat/ui-v2"},
			},
			Threads: []domain.Thread{
				{
					ID: "thr-1", ProjectID: "proj-1", Title: "重绘 T3 Code 风格工作台 UI",
					Runtime: "codex", Model: "gpt-5.3-codex", PermissionMode: domain.ModeBypass, Effort: domain.EffortHigh, ServiceTier: domain.TierFast,
					Branch: "akivli/ui-redesign", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-1`,
				},
				{
					ID: "thr-2", ProjectID: "proj-1", Title: "修复 IPC 分片消息超时",
					Runtime: "claude", Model: "claude-sonnet-4-6", PermissionMode: domain.ModeAuto,
					Branch: "akivli/ipc-chunk", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-2`,
				},
				{
					ID: "thr-3", ProjectID: "proj-1", Title: "Claude 审查任务 · UI 重构",
					Runtime: "claude", Model: "claude-opus-4-6", TaskID: "task-1", Role: "reviewer",
					Branch: "akivli/review-ui", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-3`,
				},
				{
					ID: "thr-4", ProjectID: "proj-2", Title: "AGY 流式输出协议接入",
					Runtime: "agy", Model: "gemini-3-pro", PermissionMode: domain.ModeBypass,
					Branch: "akivli/agy-stream", Worktree: `C:\Users\dev\AppData\Roaming\akivli\wt\thr-4`,
				},
				{
					ID: "thr-5", ProjectID: "proj-2", Title: "初始化仓库脚手架",
					Runtime: "codex", Model: "gpt-5.3-codex",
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
					Method: "item/commandExecution/requestApproval",
					Summary: "go test -race ./... && go vet ./...",
					ExpiresAt: now.Add(2 * time.Minute),
				},
			},
		},
	}
	s.target.Store(s.selected)

	view := s.session("thr-1")
	view.loadedDraft = true
	view.history = []domain.Entry{
		{Seq: 1, ID: "e-1", RunID: "run-1", Kind: "input", Title: "User", Text: "参考 T3 Code 的布局和质感，用 lobe-mygo 组件库和 ailogo 重绘整个 Akivili 桌面 UI。"},
		{Seq: 2, ID: "e-2", RunID: "run-1", Kind: "tool", Title: "Shell · powershell -Command \"go list -m all\"", Status: "completed (0)", Text: "github.com/lobehub/lobe-mygo\ngithub.com/yldm-tech/ai-logo/mygo"},
		{Seq: 3, ID: "e-3", RunID: "run-1", Kind: "tool", Title: "File changes", Status: "completed", Text: "internal/ui/theme.go\n+func themeConfigFor(preset string) *ltheme.Config"},
		{Seq: 4, ID: "e-4", RunID: "run-1", Kind: "assistant", Title: "Codex", Text: "已完成整体 UI 重绘，主要改进包括：\n\n- **T3 Code 布局架构**：无边框融合标题栏、可折叠侧边栏（带项目 Monogram 徽章与状态脉动点）、居中 760px 阅读流和底部可拖拽终端抽屉。\n- **Lobe MyGo 组件替换**：全面替换为 `lobe-mygo` 原生组件与内置 Lucide 图标。\n- **AI 品牌标识**：使用 `ai-logo` 渲染 Codex、Claude Code、AGY、Git 与 Chrome 矢量 Logo。\n\n```go\ncfg := themeConfigFor(s.prefs.Theme)\nc.SetTheme(cfg.Theme(dark))\n```"},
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

func saveSnapshot(t *testing.T, dir, name string, tt *ui.Tester) {
	t.Helper()
	if dir == "" {
		return
	}
	if err := os.MkdirAll(dir, 0755); err != nil {
		t.Fatal(err)
	}
	f, err := os.Create(filepath.Join(dir, name+".png"))
	if err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(f, tt.Image()); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestRedesignedUIRendersAndSnapshots(t *testing.T) {
	dir := os.Getenv("AKIVLI_UI_SNAPSHOTS")

	t.Run("dark-workbench", func(t *testing.T) {
		s := demoDesktop()
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("akivli") || !tt.HasText("重绘 T3 Code 风格工作台 UI") {
			t.Fatal("main workbench did not render expected titles")
		}
		saveSnapshot(t, dir, "01-dark-workbench", tt)
	})

	t.Run("light-workbench", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.page = 3 // Handoffs tab
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "02-light-handoffs", tt)
	})

	t.Run("welcome-empty-thread", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.session("thr-1").history = nil
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "03-welcome-canvas", tt)
	})

	t.Run("settings-appearance", func(t *testing.T) {
		s := demoDesktop()
		s.openSettings(0, "codex")
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("常规与外观") {
			t.Fatal("settings appearance page did not render")
		}
		saveSnapshot(t, dir, "04-settings-appearance", tt)
	})

	t.Run("settings-agents-codex-bypass", func(t *testing.T) {
		s := demoDesktop()
		s.openSettings(1, "codex")
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("思考等级") || !tt.HasText("Bypass") || !tt.HasText("响应速度") || !tt.HasText("Ultrafast") {
			t.Fatal("settings agents codex page did not render thinking level, bypass, and speed controls")
		}
		saveSnapshot(t, dir, "05-settings-agents-codex", tt)
	})

	t.Run("settings-agents-claude-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.openSettings(1, "claude")
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "05b-settings-agents-claude-light", tt)
	})

	t.Run("settings-agents-agy", func(t *testing.T) {
		s := demoDesktop()
		s.openSettings(1, "agy")
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("一键安装") {
			t.Fatal("uninstalled AGY page missing one-click install button")
		}
		saveSnapshot(t, dir, "05c-settings-agents-agy", tt)
	})

	t.Run("settings-agy-installing", func(t *testing.T) {
		s := demoDesktop()
		s.openSettings(1, "agy")
		s.installJobs["agy"] = app.InstallJob{
			Runtime: "agy",
			Method:  "official",
			State:   app.InstallRunning,
			Message: "Installing…",
			Output:  "Downloading Antigravity CLI (windows-amd64)...\nVerifying SHA-256 checksum... OK\nInstalling binary to C:\\Users\\dev\\.local\\bin\\agy.exe...",
		}
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "05f-settings-agy-installing", tt)
	})

	t.Run("settings-shortcuts", func(t *testing.T) {
		s := demoDesktop()
		s.openSettings(2, "codex")
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "05d-settings-shortcuts", tt)
	})

	t.Run("settings-daemon", func(t *testing.T) {
		s := demoDesktop()
		s.openSettings(3, "codex")
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "05e-settings-daemon", tt)
	})

	t.Run("new-session-canvas", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.openNew()
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("开始新会话") {
			t.Fatal("new session canvas did not render")
		}
		saveSnapshot(t, dir, "06-new-session", tt)
	})

	t.Run("new-session-unified-model-picker", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.openNew()
		s.newModelPopOpen = true
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "06b-new-session-model-picker", tt)
	})

	t.Run("new-session-no-cli-install", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.probes = map[string]agent.Info{
			"codex":  {Available: false},
			"claude": {Available: false},
			"agy":    {Available: false},
		}
		s.openNew()
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "06c-new-session-no-cli", tt)
	})

	t.Run("command-palette", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.openPalette()
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "07-command-palette", tt)
	})

	t.Run("composer-model-popover", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.modelPopOpen = true
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "09-composer-model-popover", tt)
	})

	t.Run("composer-effort-slider-popover", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.effortPopOpen = true
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "10-composer-effort-slider", tt)
	})

	t.Run("composer-light-model-effort", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.effortPopOpen = true
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "11-light-effort-slider", tt)
	})

	t.Run("narrow-compact", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.narrowPage = 1
		tt := ui.NewTester(s.view, 760, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "08-narrow-compact", tt)
	})

	t.Run("project-picker-sources-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.openProjectPicker()
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("来源") || !tt.HasText("本地文件夹") || !tt.HasText("GitHub 仓库") {
			t.Fatal("project picker sources modal did not render")
		}
		saveSnapshot(t, dir, "12-project-picker-sources-light", tt)
	})

	t.Run("project-picker-local-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.openProjectPicker()
		s.picker.mode = pickerModeLocal
		s.picker.pathInput = "D:/code"
		s.picker.exactDirValid = true
		s.picker.visibleDirs = []dirRowItem{{name: "code", fullPath: "D:/code"}}
		s.picker.totalMatches = 1
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("目录") || !tt.HasText("添加") {
			t.Fatal("project picker local directory modal did not render")
		}
		saveSnapshot(t, dir, "13-project-picker-local-light", tt)
	})

	t.Run("project-picker-local-dark", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.openProjectPicker()
		s.picker.mode = pickerModeLocal
		s.picker.pathInput = "D:/code/"
		s.picker.exactDirValid = true
		s.picker.visibleDirs = []dirRowItem{
			{name: "Akivili", fullPath: "D:/code/Akivili"},
			{name: "cindy", fullPath: "D:/code/cindy"},
			{name: "lobe-workbench", fullPath: "D:/code/lobe-workbench"},
			{name: "t3code", fullPath: "D:/code/t3code"},
		}
		s.picker.totalMatches = 4
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "14-project-picker-local-dark", tt)
	})

	t.Run("project-picker-create-dark", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.openProjectPicker()
		s.enterPickerMode(pickerModeCreate)
		s.picker.nameOrURL = "my-agent-app"
		s.picker.destParent = "D:/code"
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		saveSnapshot(t, dir, "15-project-picker-create-dark", tt)
	})

	t.Run("codex-speed-popover-dark", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.speedPopOpen = true
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("Ultrafast") || !tt.HasText("tok/s") {
			t.Fatal("codex speed popover or token speed badge did not render")
		}
		saveSnapshot(t, dir, "16-codex-speed-popover-dark", tt)
	})

	t.Run("codex-ultrafast-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.snapshot.Threads[0].ServiceTier = domain.TierUltrafast
		s.snapshot.Runs[0].State = domain.Running
		v := s.session("thr-1")
		v.history[len(v.history)-1].Text = domain.MarshalUsage(domain.UsageMetrics{
			OutputTokens: 612,
			TokensPerSec: 238.4,
			DurationMs:   2570,
			ServiceTier:  string(domain.TierUltrafast),
			Estimated:    true,
		})
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("Ultrafast") || !tt.HasText("238 tok/s") {
			t.Fatal("ultrafast live token speed did not render")
		}
		saveSnapshot(t, dir, "17-codex-ultrafast-light", tt)
	})

	t.Run("queue-and-steer-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.snapshot.Runs[0].State = domain.Running
		v := s.session("thr-1")
		v.history = append(v.history, domain.Entry{
			Seq: 6, ID: "run-1/steer-1", RunID: "run-1", Kind: "steer",
			Text: "顺便检查一下设置页在浅色模式下的对比度", Status: "acknowledged",
		})
		tsBase := time.Date(2026, 11, 19, 22, 28, 0, 0, time.Local)
		// Runs slice is newest-first; queuedAgentRuns reverses to FIFO display order.
		queuedRuns := []domain.Run{
			{ID: "run-q-4", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase.Add(20 * time.Second),
				Input: "队列与引导消息也需要支持一下"},
			{ID: "run-q-3", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase.Add(15 * time.Second),
				Input: "codex的 Fast ultrafast也都需要支持切换 并且支持一下token速度展示"},
			{ID: "run-q-2", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase.Add(10 * time.Second),
				Input: "选择目录这里我很喜欢这种方式 复刻一下 并且注意性能"},
			{ID: "run-q-1", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase,
				Input: "并且支持一下像T3CODE一样的直接在应用程序里安装而不是额外还要需要用户去找单独下载安装的方式"},
		}
		s.snapshot.Runs = append(queuedRuns, s.snapshot.Runs...)
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		tt.Frame()
		if !tt.HasText("立即发送") || !tt.HasText("收起") || !tt.HasText("引导消息") {
			t.Fatal("queued messages or steering message did not render")
		}
		saveSnapshot(t, dir, "18-queue-steer-light", tt)
	})

	t.Run("queue-edit-dark", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.snapshot.Runs[0].State = domain.Running
		tsBase := time.Date(2026, 11, 19, 22, 28, 0, 0, time.Local)
		queuedRuns := []domain.Run{
			{ID: "run-q-2", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase.Add(15 * time.Second),
				Input: "队列与引导消息也需要支持一下"},
			{ID: "run-q-1", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase,
				Input: "codex的 Fast ultrafast也都需要支持切换 并且支持一下token速度展示"},
		}
		s.snapshot.Runs = append(queuedRuns, s.snapshot.Runs...)
		v := s.session("thr-1")
		s.startEditQueued(v, queuedRuns[1])
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		tt.Frame()
		saveSnapshot(t, dir, "19-queue-edit-dark", tt)
	})

	t.Run("queue-collapsed-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Appearance = "light"
		s.snapshot.Approvals = nil
		s.prefs.ShowChecks = false
		s.prefs.ShowWorkspace = false
		s.snapshot.Runs[0].State = domain.Running
		tsBase := time.Date(2026, 11, 19, 22, 28, 0, 0, time.Local)
		queuedRuns := []domain.Run{
			{ID: "run-q-3", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase.Add(20 * time.Second),
				Input: "队列与引导消息也需要支持一下"},
			{ID: "run-q-2", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase.Add(10 * time.Second),
				Input: "选择目录这里我很喜欢这种方式 复刻一下"},
			{ID: "run-q-1", ThreadID: "thr-1", Kind: "agent", State: domain.Queued, CreatedAt: tsBase,
				Input: "codex的 Fast ultrafast也都需要支持切换"},
		}
		s.snapshot.Runs = append(queuedRuns, s.snapshot.Runs...)
		s.session("thr-1").queueCollapsed = true
		tt := ui.NewTester(s.view, 1420, 900)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		tt.Frame()
		if !tt.HasText("3 条排队消息") || !tt.HasText("展开") {
			t.Fatal("collapsed queue summary did not render")
		}
		saveSnapshot(t, dir, "20-queue-collapsed-light", tt)
	})
}

func TestUIInteractions(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals = nil
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.session("thr-1").history = nil

	tt := ui.NewTester(s.view, 1420, 900)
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
	if !s.prefs.ShowChecks || s.prefs.BottomTab != 1 {
		t.Fatal("Cmd/Ctrl+J did not open terminal drawer")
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
	s.filterProject = "proj-2"
	tt.Frame()
	if act, set := s.splitInboxThreads(""); len(act) != 1 || act[0].ID != "thr-4" || len(set) != 1 || set[0].ID != "thr-5" {
		t.Fatalf("project filter split returned active=%v settled=%v", act, set)
	}
	s.filterProject = ""
	s.filterActiveOnly = true
	if got := s.filteredInboxThreads(""); len(got) != 1 || got[0].ID != "thr-2" {
		t.Fatalf("active filter returned %v", got)
	}
	s.filterActiveOnly = false

	// Settle / Reopen current session via Cmd/Ctrl+E and collapse settled section
	if s.isSettled("thr-1") {
		t.Fatal("thr-1 should start active")
	}
	tt.Key(ui.Cmd, ui.KeyE)
	if !s.isSettled("thr-1") {
		t.Fatal("Cmd/Ctrl+E did not settle current session")
	}
	tt.Key(ui.Cmd, ui.KeyE)
	if s.isSettled("thr-1") {
		t.Fatal("Cmd/Ctrl+E did not reopen current session")
	}
	// Running threads stay active even if marked settled
	s.setSettled("thr-2", true)
	if s.isSettled("thr-2") {
		t.Fatal("running thread should remain active")
	}
	if err := tt.Click("已收尾"); err != nil {
		t.Fatalf("click settled toggle: %v", err)
	}
	if !s.prefs.SettledCollapsed {
		t.Fatal("clicking 已收尾 header did not collapse settled section")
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
	if err := tt.Click("Ultrafast"); err != nil {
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
	if err := tt.Click("只读安全"); err != nil {
		t.Fatalf("click safe plan mode: %v", err)
	}
	if s.settingsDraft.ConfigFor("claude").Mode != domain.ModeDefault {
		t.Fatalf("expected claude draft mode default, got %s", s.settingsDraft.ConfigFor("claude").Mode)
	}
	if err := tt.Click("Bypass"); err != nil {
		t.Fatalf("click Bypass mode: %v", err)
	}
	if s.settingsDraft.ConfigFor("claude").Mode != domain.ModeBypass {
		t.Fatalf("expected claude draft mode bypass, got %s", s.settingsDraft.ConfigFor("claude").Mode)
	}
	tt.Key(0, ui.KeyEscape)
	if s.settings {
		t.Fatal("Escape did not close Settings workspace")
	}

	// Interactive Model selector popover + Thinking effort slider popover
	s.modelPopOpen = true
	tt.Frame()
	if err := tt.Click("gpt-5.4"); err != nil {
		t.Fatalf("select gpt-5.4 from model popover: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.Model != "gpt-5.4" {
		t.Fatalf("model did not update to gpt-5.4: %+v", cur)
	}
	s.effortPopOpen = true
	tt.Frame()
	if err := tt.Click("极高"); err != nil {
		t.Fatalf("select xhigh thinking effort: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.Effort != domain.EffortXHigh {
		t.Fatalf("effort did not update to xhigh: %+v", cur)
	}
	s.effortPopOpen = false
	tt.Frame()

	// Codex speed tier popover switching (Fast -> Ultrafast -> Standard)
	s.speedPopOpen = true
	tt.Frame()
	if err := tt.Click("Ultrafast"); err != nil {
		t.Fatalf("select Ultrafast from speed popover: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierUltrafast {
		t.Fatalf("speed tier did not update to ultrafast: %+v", cur)
	}
	s.speedPopOpen = true
	tt.Frame()
	if err := tt.Click("标准"); err != nil {
		t.Fatalf("select Standard from speed popover: %v", err)
	}
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierStandard {
		t.Fatalf("speed tier did not update to explicit standard: %+v", cur)
	}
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

	// T3-Code / Cindy style New Session Canvas + Unified Multi-Provider Model Picker
	tt.Key(ui.Cmd, ui.KeyN)
	if !s.composingNew {
		t.Fatal("Cmd/Ctrl+N did not enter new session canvas")
	}
	s.newModelPopOpen = true
	tt.Frame()
	if err := tt.Click("claude-sonnet-4-6"); err != nil {
		t.Fatalf("pick claude-sonnet-4-6 from unified new-session picker: %v", err)
	}
	if s.newRuntime != "claude" || s.newModel != "claude-sonnet-4-6" {
		t.Fatalf("unified picker did not switch runtime+model: rt=%q model=%q", s.newRuntime, s.newModel)
	}
	s.newDraft = "检查登录鉴权流程并补全单元测试"
	s.sendNewSession()
	tt.Frame()
	if s.composingNew {
		t.Fatal("sendNewSession did not transition into the created session")
	}
	if cur, ok := s.current(); !ok || cur.Runtime != "claude" || cur.Model != "claude-sonnet-4-6" || cur.PermissionMode != domain.ModeBypass {
		t.Fatalf("created session did not inherit claude model and settings bypass mode: %+v", cur)
	}

	// In-app one-click install directly from Settings (and cancel)
	s.openSettings(1, "agy")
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
	s.settings = false
	tt.Frame()

	// Spotlight Add Project & Fast Directory Picker interactions
	s.pickProject()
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
	s.picker.pathInput = "D:/code"
	s.picker.visibleDirs = []dirRowItem{{name: "code", fullPath: "D:/code"}}
	s.picker.exactDirValid = true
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
	s.closeProjectPicker()
	tt.Frame()

	// Queue & Steering Messages interactions: queue, collapse/expand, inline edit, promote-to-steer, cancel
	s.selectThread(s.snapshot.Threads[1]) // thr-1 (note sendNewSession prepended a new thread at index 0)
	s.snapshot.Runs[0].State = domain.Running
	s.snapshot.Runs[0].ThreadID = s.selected
	q1 := domain.Run{ID: "ui-q-1", ThreadID: s.selected, Kind: "agent", State: domain.Queued, Input: "第一条排队消息", CreatedAt: time.Now()}
	q2 := domain.Run{ID: "ui-q-2", ThreadID: s.selected, Kind: "agent", State: domain.Queued, Input: "第二条排队消息", CreatedAt: time.Now()}
	s.snapshot.Runs = append([]domain.Run{q2, q1}, s.snapshot.Runs...)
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
	s.startEditQueued(vSel, q1)
	vSel.editingQueueDraft = "第一条排队消息（已修改）"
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
