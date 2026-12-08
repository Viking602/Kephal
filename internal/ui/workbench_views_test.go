package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
	"kephal/internal/domain"
)

func TestTerminalPickerSelectedCardContrast(t *testing.T) {
	for _, theme := range []string{"spring-missive", "nebula", "graphite"} {
		for _, mode := range []string{"light", "dark"} {
			t.Run(theme+"/"+mode, func(t *testing.T) {
				s := demoDesktop()
				s.prefs.Theme, s.prefs.Appearance, s.prefs.Language = theme, mode, "zh-CN"
				s.openSettings(9, "")
				tt := ui.NewTester(s.view, 1360, 980)
				tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
				tt.Advance(350 * time.Millisecond)
				check := func(label string) {
					t.Helper()
					row, ok := tt.AccessByRole(ui.RoleButton, label)
					if !ok || !row.Selected || row.Disabled {
						t.Fatalf("expected selected terminal option %q, got %+v", label, row)
					}
					img := tt.Image()
					bg := img.RGBAAt(int(row.Bounds.X+row.Bounds.W-12), int(row.Bounds.Y+row.Bounds.H-9))
					if ratio := contrastRatio(s.palPeek().TextMuted, style.RGB(bg.R, bg.G, bg.B)); ratio < 4.5 {
						t.Fatalf("description on selected card %q has contrast %.2f over %v", label, ratio, bg)
					}
				}
				check("内置终端")
				saveShotIfRequested(t, "terminal-selection-"+theme+"-"+mode, tt.Image())
				if err := tt.Click("自定义托管终端程序"); err != nil {
					t.Fatal(err)
				}
				tt.Advance(300 * time.Millisecond)
				check("自定义托管终端程序")
				if previous, _ := tt.AccessByRole(ui.RoleButton, "内置终端"); previous.Selected {
					t.Fatal("previous host still selected")
				}
			})
		}
	}
}

func TestWorkbenchNavigationBoardCLIAndDAGViews(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.boardState = app.BoardState{
		ProjectID: "proj-1",
		RepoSlug:  "bintis/Akivili",
		Items: []app.BoardItem{
			{
				ID:            "b-1",
				ProjectID:     "proj-1",
				Title:         "编写播放器切页帧率黑盒基准",
				Description:   "屏蔽业务源码测量点击后 TTFP 与像素差分",
				Source:        "github",
				IssueNumber:   42,
				Column:        "backlog",
				AssignedAgent: "codex",
			},
		},
		Issues: []app.GitHubIssue{
			{
				Number: 42,
				Title:  "Player frame drop when switching tabs",
				Body:   "Verify click latency in blackbox harness.",
				State:  "open",
			},
		},
	}
	s.workbench.ternLoaded = true
	s.workbench.ternStatus = app.TernStatus{
		Available: true,
		Version:   "tern 0.9.36",
		Tabs:      nil, // Start with 0 tabs to verify first-time CLI onboarding launchpad
	}

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Switch to Task Board from Left Sidebar.
	if err := tt.Click("任务看板"); err != nil {
		t.Fatalf("click 任务看板: %v", err)
	}
	tt.Frame()
	if s.workbench.mode != workbenchBoard {
		t.Fatalf("expected workbenchBoard mode, got %q", s.workbench.mode)
	}
	if !tt.HasText("任务看板") || !tt.HasText("编写播放器切页帧率黑盒基准") {
		t.Fatalf("expected Task Board content rendered, texts=%v", tt.Texts())
	}
	if tt.FrameRequested() {
		t.Fatal("expected Task Board view to settle cleanly to 0 FPS")
	}

	// Open Terminal from the top bar with no terminal tabs.
	if err := tt.Click("终端"); err != nil {
		t.Fatalf("click CLI: %v", err)
	}
	tt.Frame()
	if !s.workbench.cliMode || s.workbench.mode != workbenchCLI {
		t.Fatalf("expected cliMode=true and workbenchCLI mode, got cliMode=%v mode=%q", s.workbench.cliMode, s.workbench.mode)
	}
	if !tt.HasText("Claude Code") || !tt.HasText("OpenAI Codex") || !tt.HasText("Antigravity (AGY)") || !tt.HasText("切换项目") {
		t.Fatalf("expected centered CLI Agent Launchpad cards + Switch project button rendered, texts=%v", tt.Texts())
	}

	// Clicking Antigravity (AGY) on the 2x3 quick-launch grid immediately opens an interactive CLI tab in 1 click.
	if err := tt.Click("Antigravity (AGY)"); err != nil {
		t.Fatalf("click Antigravity (AGY) card: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != 1 || s.workbench.composingCLI {
		t.Fatalf("expected 1 active tab and composingCLI=false after 1-click launch, got tabs=%d composingCLI=%v", len(s.workbench.ternStatus.Tabs), s.workbench.composingCLI)
	}

	// Click '新建终端' on the left sidebar to reopen the CLI Launchpad and start a task with an initial prompt.
	if err := tt.Click("新建终端"); err != nil {
		t.Fatalf("click 新建终端: %v", err)
	}
	tt.Frame()
	if !s.workbench.composingCLI {
		t.Fatal("expected composingCLI=true after clicking 新建终端")
	}
	viewContext.Post(func() {
		s.workbench.cliAgent = "claude"
		s.workbench.cliPromptDraft = "审查当前分支改动并运行测试"
		s.wbRx().cliAgent.Set(s.workbench.cliAgent)
		s.wbRx().cliPromptDraft.Set(s.workbench.cliPromptDraft)
	})
	tt.Frame()
	if err := tt.Click("发送启动 ↵"); err != nil {
		t.Fatalf("click 发送启动 ↵: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != 2 {
		t.Fatalf("expected 2 agent tabs after prompt launch, got %d", len(s.workbench.ternStatus.Tabs))
	}
	tt.Advance(300 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected Multi-Tab Agent CLI view to settle cleanly to 0 FPS")
	}

	// 3. Switch to Independent DAG Workflow View and launch Lead Agent from the single consolidated Top Bar.
	if err := tt.Click("DAG 编排"); err != nil {
		t.Fatalf("click DAG 编排: %v", err)
	}
	tt.Frame()
	if s.workbench.mode != workbenchDAG {
		t.Fatalf("expected workbenchDAG mode, got %q", s.workbench.mode)
	}
	if !tt.HasText("模板编辑器") || !tt.HasText("节点编辑器") || !tt.HasText("返回终端") || !tt.HasText("PR Merge 双盲验收流") || !tt.HasText("启动编排") {
		t.Fatalf("expected Back button + Template/Node Editor switch + DAG Top Bar controls rendered, texts=%v", tt.Texts())
	}
	// Verify 1-click Back exit from DAG returns cleanly to CLI mode, then re-enter DAG.
	if err := tt.Click("返回终端"); err != nil {
		t.Fatalf("click 返回终端: %v", err)
	}
	tt.Frame()
	if s.workbench.mode != workbenchCLI {
		t.Fatalf("expected 返回终端 to exit DAG back to workbenchCLI, got %q", s.workbench.mode)
	}
	if err := tt.Click("DAG 编排"); err != nil {
		t.Fatalf("re-enter DAG 编排: %v", err)
	}
	tt.Frame()
	// Toggle to Node Editor and back to Template Editor, verifying clean 0-FPS settle.
	if err := tt.Click("节点编辑器"); err != nil {
		t.Fatalf("click 节点编辑器: %v", err)
	}
	tt.Frame()
	if s.workbench.dagSubTab != 1 {
		t.Fatalf("expected dagSubTab=1 (Node Editor), got %d", s.workbench.dagSubTab)
	}
	if err := tt.Click("模板编辑器"); err != nil {
		t.Fatalf("click 模板编辑器: %v", err)
	}
	tt.Frame()
	tt.Advance(400 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected DAG Workflow view to settle cleanly to 0 FPS")
	}

	viewContext.Post(func() {
		s.workbench.dagGoalDraft = "验收播放器切页帧率修复"
		s.wbRx().dagGoalDraft.Set(s.workbench.dagGoalDraft)
	})
	tt.Frame()
	if err := tt.Click("启动编排"); err != nil {
		t.Fatalf("click 启动编排: %v", err)
	}
	tt.Frame()
	if s.workbench.mode != workbenchCLI || len(s.workbench.ternStatus.Tabs) != 3 {
		t.Fatalf("expected DAG Lead Agent launch to switch into workbenchCLI with 3 tabs, got mode=%q tabs=%d", s.workbench.mode, len(s.workbench.ternStatus.Tabs))
	}

	// 4. Flip the top bar [GUI | CLI] toggle switch back to GUI.
	if err := tt.Click("桌面"); err != nil {
		t.Fatalf("click GUI: %v", err)
	}
	tt.Frame()
	if s.workbench.cliMode || s.workbench.mode != workbenchSessions {
		t.Fatalf("expected cliMode=false and workbenchSessions mode, got cliMode=%v mode=%q", s.workbench.cliMode, s.workbench.mode)
	}
}

func TestCLITerminalSettingsAndModeSwitchAnimations(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.ternLoaded = true
	s.workbench.ternStatus = app.TernStatus{Available: true}

	// Enable full animations (ReduceMotion: false) to verify both motion activation AND strict 0-FPS settle.
	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(500 * time.Millisecond)

	// 1. GUI -> CLI triggers smooth sliding thumb, sidebar crossfade, stage glide, and launchpad stagger.
	if err := tt.Click("终端"); err != nil {
		t.Fatalf("click CLI: %v", err)
	}
	tt.Frame()
	if !tt.FrameRequested() {
		t.Fatal("expected active switch animations right after flipping GUI -> CLI")
	}
	if !tt.HasText("内置终端") || !tt.HasText("终端与 Shell 设置") || !tt.HasText("快速启动 · 点击即开终端") {
		t.Fatalf("expected consolidated Host/Shell pills and Quick Launch grid in redesigned CLI Launchpad, texts=%v", tt.Texts())
	}
	// Advance past all springs/staggers and confirm strict 0-FPS settle.
	for i := 0; i < 6; i++ {
		tt.Advance(120 * time.Millisecond)
	}
	if tt.FrameRequested() {
		t.Fatal("expected GUI -> CLI launchpad animations to settle cleanly to 0 FPS")
	}

	// 2. Switching command-bar target Agent via the inline target pill triggers micro-glide, then settles cleanly.
	if err := tt.Click("目标 Agent：Claude Code"); err != nil {
		t.Fatalf("open command-bar target agent popover: %v", err)
	}
	tt.Frame()
	if !s.workbench.cliAgentMenuOpen {
		t.Fatal("expected command-bar target agent popover open")
	}
	viewContext.Post(func() {
		s.workbench.cliAgent = "codex"
		s.workbench.cliAgentMenuOpen = false
		s.wbRx().cliAgent.Set(s.workbench.cliAgent)
		s.wbRx().cliAgentMenuOpen.Set(false)
	})
	tt.Frame()
	if !tt.FrameRequested() {
		t.Fatal("expected target pill micro-glide when switching selected CLI agent")
	}
	for i := 0; i < 6; i++ {
		tt.Advance(110 * time.Millisecond)
	}
	if s.workbench.cliAgentAnim.active || s.workbench.cliComposeAnim.active || s.workbench.stageAnim.active {
		t.Fatalf("expected agent switch micro-animations to settle, active=%v/%v/%v",
			s.workbench.cliAgentAnim.active, s.workbench.cliComposeAnim.active, s.workbench.stageAnim.active)
	}

	// 3. Launch 2 tabs (via command-bar CTA + 1-click card) and click between them in sidebar to verify spring glide & 0-FPS settle.
	if err := tt.Click("打开终端 ↵"); err != nil {
		t.Fatalf("launch first CLI tab via command bar: %v", err)
	}
	tt.Frame()
	if err := tt.Click("新建终端"); err != nil {
		t.Fatalf("open launchpad for second tab: %v", err)
	}
	tt.Frame()
	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("1-click launch second CLI tab: %v", err)
	}
	tt.Frame()
	for i := 0; i < 6; i++ {
		tt.Advance(120 * time.Millisecond)
	}
	if len(s.workbench.ternStatus.Tabs) != 2 {
		t.Fatalf("expected 2 CLI tabs, got %d", len(s.workbench.ternStatus.Tabs))
	}
	// Switch back to first tab in sidebar -> triggers spring glide + subview animation -> settles cleanly to 0 FPS.
	if err := tt.Click(s.workbench.ternStatus.Tabs[0].Title); err != nil {
		t.Fatalf("click first CLI tab in sidebar: %v", err)
	}
	tt.Frame()
	if !tt.FrameRequested() {
		t.Fatal("expected spring glide & viewport animation when switching CLI tabs")
	}
	for i := 0; i < 6; i++ {
		tt.Advance(120 * time.Millisecond)
	}
	if tt.FrameRequested() {
		t.Fatal("expected CLI tab switch animations to settle cleanly to 0 FPS")
	}

	// 4. Open CLI Terminal Settings (Tab 9) via Launchpad button, verify custom host & custom shell disclosures.
	viewContext.Post(func() { s.openSettings(9, "") })
	tt.Frame()
	if !tt.HasText("CLI 终端与 Shell") || !tt.HasText("托管启动终端程序") || !tt.HasText("终端启动 Shell") || !tt.HasText("启动命令预览") {
		t.Fatalf("expected CLI Terminal settings page rendered, texts=%v", tt.Texts())
	}
	if err := tt.Click("自定义托管终端程序"); err != nil {
		t.Fatalf("select custom terminal host: %v", err)
	}
	tt.Frame()
	if err := tt.Click("自定义 Shell"); err != nil {
		t.Fatalf("select custom shell: %v", err)
	}
	tt.Frame()
	for i := 0; i < 6; i++ {
		tt.Advance(100 * time.Millisecond)
	}
	if !tt.HasText("自定义托管终端可执行文件路径") || !tt.HasText("自定义 Shell 可执行文件路径") {
		t.Fatalf("expected custom host & shell disclosure inputs rendered, texts=%v", tt.Texts())
	}
	if tt.FrameRequested() {
		t.Fatal("expected CLI Terminal settings disclosures to settle cleanly to 0 FPS")
	}

	// 5. Uniform card dimensions check: every host card shares identical width & height,
	// every shell card shares identical width & height, and rapid switching completes without lag.
	tt.Frame()
	var hostW, hostH float32
	for _, h := range s.cliTerm.caps.Hosts {
		lbl := h.Name
		if h.NameZH != "" {
			lbl = h.NameZH
		}
		acc, ok := tt.AccessByRole(ui.RoleButton, lbl)
		if !ok {
			t.Fatalf("expected host card button %q in accessibility tree", lbl)
		}
		if hostW == 0 {
			hostW, hostH = acc.Bounds.W, acc.Bounds.H
		} else if absF32(acc.Bounds.W-hostW) > 1.0 || absF32(acc.Bounds.H-hostH) > 1.0 {
			t.Fatalf("host card %q size mismatch: got %.1fx%.1f, want %.1fx%.1f", lbl, acc.Bounds.W, acc.Bounds.H, hostW, hostH)
		}
	}
	var shellW, shellH float32
	for _, sh := range s.cliTerm.caps.Shells {
		lbl := sh.Name
		if sh.NameZH != "" {
			lbl = sh.NameZH
		}
		acc, ok := tt.AccessByRole(ui.RoleButton, lbl)
		if !ok {
			t.Fatalf("expected shell card button %q in accessibility tree", lbl)
		}
		if shellW == 0 {
			shellW, shellH = acc.Bounds.W, acc.Bounds.H
		} else if absF32(acc.Bounds.W-shellW) > 1.0 || absF32(acc.Bounds.H-shellH) > 1.0 {
			t.Fatalf("shell card %q size mismatch: got %.1fx%.1f, want %.1fx%.1f", lbl, acc.Bounds.W, acc.Bounds.H, shellW, shellH)
		}
	}

	// 6. Render & rapid-switch performance guard: 20 steady frames + rapid host switches must stay silky fast
	// (no per-frame exec.LookPath / os.Stat syscalls on the UI thread).
	start := time.Now()
	for i := 0; i < 20; i++ {
		tt.Frame()
	}
	elapsed := time.Since(start)
	t.Logf("settingsCLITerminalPage steady render: 20 frames in %v (%.2fms/frame CPU software raster), hostCard=%.0fx%.0f shellCard=%.0fx%.0f",
		elapsed, float64(elapsed.Microseconds())/20000.0, hostW, hostH, shellW, shellH)
	if elapsed > 600*time.Millisecond {
		t.Fatalf("settingsCLITerminalPage frame budget regression: 20 frames took %v (expected < 600ms)", elapsed)
	}
}

func TestTopDropDownSaveToastLifecycle(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil // quiet idle workbench behind Settings so 0-FPS assertions measure only Settings + top toast
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.ternLoaded = true
	s.workbench.ternStatus = app.TernStatus{Available: true}

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	// 1. Open CLI Terminal Settings and click a shell option -> triggers top drop-down toast above Settings.
	viewContext.Post(func() { s.openSettings(9, "") })
	tt.Frame()
	for i := 0; i < 5; i++ {
		tt.Advance(80 * time.Millisecond)
	}
	if s.topToast.phase != topToastIdle {
		t.Fatalf("expected toast idle initially, got phase=%d", s.topToast.phase)
	}

	// Trigger save via saveCLITerminalConfig (same path as clicking any host/shell option).
	viewContext.Post(func() { s.saveCLITerminalConfig(s.cliTerm.draft) })
	tt.Frame()
	if s.topToast.phase != topToastEntering {
		t.Fatalf("expected toast to enter drop-down animation on save, got phase=%d", s.topToast.phase)
	}
	if !tt.HasText("已保存托管终端与 Shell 设置") {
		t.Fatalf("expected top drop-down save toast visible, texts=%v", tt.Texts())
	}
	if !tt.FrameRequested() {
		t.Fatal("expected active drop-down animation frames while entering")
	}

	// 2. Finish enter animation (280ms) -> transitions to topToastHolding (resting cleanly at top).
	tt.Advance(140 * time.Millisecond)
	if s.topToast.phase != topToastEntering {
		t.Fatalf("expected toast still sliding down mid-enter, got phase=%d", s.topToast.phase)
	}
	tt.Advance(180 * time.Millisecond)
	if s.topToast.phase != topToastHolding {
		t.Fatalf("expected toast resting in holding phase after enter, got phase=%d", s.topToast.phase)
	}
	if !tt.HasText("已保存托管终端与 Shell 设置") {
		t.Fatal("expected toast text still visible during hold")
	}

	// 3. Pushing a second save toast while holding updates the text and resets the timer smoothly.
	viewContext.Post(s.saveRuntimeSettings)
	tt.Frame()
	wantSaved := s.tr("Saved and applied to daemon")
	if !tt.HasText(wantSaved) {
		t.Fatalf("expected updated save toast message %q from runtime settings, texts=%v", wantSaved, tt.Texts())
	}
	tt.Advance(200 * time.Millisecond)
	if s.topToast.phase != topToastHolding {
		t.Fatalf("expected refreshed toast to settle back into holding phase, got phase=%d", s.topToast.phase)
	}

	// 4. Advance past hold duration (2300ms) -> enters smooth slide-up retraction (topToastLeaving).
	tt.Advance(2350 * time.Millisecond)
	if s.topToast.phase != topToastLeaving {
		t.Fatalf("expected toast to begin retracting upward after hold, got phase=%d", s.topToast.phase)
	}
	if !tt.FrameRequested() {
		t.Fatal("expected active animation frames while retracting upward")
	}

	// 5. Finish leave animation (220ms) -> strictly returns to topToastIdle and 0 FPS.
	tt.Advance(260 * time.Millisecond)
	if s.topToast.phase != topToastIdle {
		t.Fatalf("expected toast completely retracted to idle, got phase=%d", s.topToast.phase)
	}
	if tt.HasText(wantSaved) {
		t.Fatal("expected retracted toast to no longer be rendered")
	}
	if tt.FrameRequested() {
		t.Fatal("expected retracted toast to settle cleanly to 0 FPS")
	}

	// 6. Manual dismiss button click retracts cleanly AND must NOT close the Settings modal underneath.
	viewContext.Post(func() { s.pushSaveToast("已保存扩展配置") })
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if !tt.HasText("已保存扩展配置") {
		t.Fatal("expected manual-dismiss test toast visible")
	}
	if err := tt.Click(s.tr("Dismiss")); err != nil {
		t.Fatalf("click top toast dismiss button: %v", err)
	}
	tt.Frame()
	if !s.settings {
		t.Fatal("clicking top toast dismiss button must NOT accidentally close Settings modal")
	}
	if s.topToast.phase != topToastLeaving {
		t.Fatalf("expected dismiss click to trigger smooth slide-up retraction, got phase=%d", s.topToast.phase)
	}
	tt.Advance(260 * time.Millisecond)
	if s.topToast.phase != topToastIdle || tt.HasText("已保存扩展配置") || tt.FrameRequested() {
		t.Fatalf("expected manually dismissed toast to finish retracting to idle/0-FPS, phase=%d pending=%v",
			s.topToast.phase, tt.FrameRequested())
	}
}

func TestCLIModeSyncsWithTerminalSettingsChange(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.ternLoaded = true
	// Simulate an existing stale Tern block loaded before the user changed terminal host in Settings.
	s.runtimeSettings.CLITerminal = domain.CLITerminalConfig{Host: domain.CLITermHostTern, Shell: domain.CLIShellAuto}
	s.settingsDraft.CLITerminal = s.runtimeSettings.CLITerminal
	s.cliTerm.draft = s.runtimeSettings.CLITerminal
	s.workbench.ternStatus = app.TernStatus{
		Available: true,
		Tabs: []app.TernTab{
			{
				BlockID:    "171798691843",
				Title:      "CLAUDE #1",
				AgentKind:  "claude",
				HostKind:   domain.CLITermHostTern,
				HostID:     domain.CLITermHostTern,
				HostLabel:  "Tern",
				ShellLabel: "Nushell",
				Live:       true,
			},
		},
	}
	s.workbench.activeBlockID = "171798691843"

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Switch Managed Terminal Host from Tern -> Built-in terminal + PowerShell in Settings.
	viewContext.Post(func() {
		s.saveCLITerminalConfig(domain.CLITerminalConfig{
			Host:  domain.CLITermHostBuiltin,
			Shell: domain.CLIShellPowerShell,
		})
		// Saving Agent Providers settings should keep the new CLI terminal settings.
		s.saveRuntimeSettings()
	})
	tt.Frame()
	if s.runtimeSettings.CLITerminal.Host != domain.CLITermHostBuiltin || s.runtimeSettings.CLITerminal.Shell != domain.CLIShellPowerShell {
		t.Fatalf("saveRuntimeSettings clobbered CLITerminal: %+v", s.runtimeSettings.CLITerminal)
	}

	// Stale Tern tab must have been pruned immediately and CLI Mode must land on synced Launchpad.
	if len(s.workbench.ternStatus.Tabs) != 0 {
		t.Fatalf("expected stale Tern tab pruned when switching away from Tern, got %+v", s.workbench.ternStatus.Tabs)
	}
	if !s.workbench.composingCLI {
		t.Fatal("expected switching host away from active tab to land on synced CLI Launchpad")
	}

	// Flip to CLI Mode and verify synced Host & Shell are shown cleanly in both sidebar and Launchpad.
	viewContext.Post(func() { s.setCLIMode(true) })
	tt.Frame()
	if tt.HasText("CLAUDE #1") {
		t.Fatal("stale Tern tab must not reappear after switching terminal host in Settings")
	}
	if !tt.HasText("内置终端") {
		t.Fatalf("expected CLI Mode synced to Built-in terminal, texts=%v", tt.Texts())
	}
}

func TestCLIModeRightPanelFixedTogglePositionAndSmoothSwitch(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.ternLoaded = true
	s.workbench.ternStatus = app.TernStatus{
		Available: true,
		Tabs: []app.TernTab{
			{
				BlockID:    "vpty-1",
				Title:      "CLAUDE CLI",
				AgentKind:  "claude",
				HostKind:   domain.CLITermHostBuiltin,
				HostID:     domain.CLITermHostBuiltin,
				HostLabel:  "Built-in terminal",
				ShellLabel: "Windows PowerShell",
				Cwd:        s.snapshot.Projects[0].Path,
				Live:       true,
			},
		},
	}
	s.workbench.activeBlockID = "vpty-1"

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for i := 0; i < 6; i++ {
		tt.Advance(80 * time.Millisecond)
	}

	// 1. Capture exact topbar positions in GUI mode: [桌面 | 终端], Bottom Terminal toggle, Right Workspace toggle.
	guiBtnInGUI, ok := tt.AccessByRole(ui.RoleButton, "桌面")
	if !ok {
		t.Fatal("expected GUI toggle button in GUI mode")
	}
	cliBtnInGUI, ok := tt.AccessByRole(ui.RoleButton, "终端")
	if !ok {
		t.Fatal("expected CLI toggle button in GUI mode")
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, s.tr("Toggle Git log")); !ok {
		t.Fatal("expected bottom Git log drawer toggle in GUI mode")
	}
	rightBtnInGUI, ok := tt.AccessByRole(ui.RoleButton, s.tr("Toggle workspace panel"))
	if !ok {
		t.Fatal("expected right workspace panel toggle in GUI mode")
	}

	// 2. Switch GUI -> CLI and measure full animated transition frame cost + settle.
	start := time.Now()
	if err := tt.Click("终端"); err != nil {
		t.Fatalf("click CLI: %v", err)
	}
	tt.Frame()
	frames := 1
	for i := 0; i < 20; i++ {
		tt.Advance(16 * time.Millisecond)
		frames++
	}
	switchElapsed := time.Since(start)
	t.Logf("GUI -> CLI transition (%d frames): %v (%.2fms/frame CPU software raster)",
		frames, switchElapsed, float64(switchElapsed.Microseconds())/float64(frames*1000))
	if switchElapsed > 800*time.Millisecond {
		t.Fatalf("GUI -> CLI transition too slow: %d frames took %v", frames, switchElapsed)
	}
	if tt.FrameRequested() {
		t.Fatal("expected GUI -> CLI transition to settle strictly to 0 FPS")
	}

	// 3. Verify [桌面 | 终端] did NOT move horizontally, Bottom Drawer button is GONE,
	//    and Right Workspace button IS PRESENT at the exact same X position!
	guiBtnInCLI, ok := tt.AccessByRole(ui.RoleButton, "桌面")
	if !ok {
		t.Fatal("expected GUI toggle button in CLI mode")
	}
	cliBtnInCLI, ok := tt.AccessByRole(ui.RoleButton, "终端")
	if !ok {
		t.Fatal("expected CLI toggle button in CLI mode")
	}
	if absF32(guiBtnInCLI.Bounds.X-guiBtnInGUI.Bounds.X) > 0.5 || absF32(cliBtnInCLI.Bounds.X-cliBtnInGUI.Bounds.X) > 0.5 {
		t.Fatalf("[桌面 | 终端] moved horizontally on switch! GUI: %.1f->%.1f, CLI: %.1f->%.1f",
			guiBtnInGUI.Bounds.X, guiBtnInCLI.Bounds.X, cliBtnInGUI.Bounds.X, cliBtnInCLI.Bounds.X)
	}
	if _, hasBottom := tt.AccessByRole(ui.RoleButton, s.tr("Toggle Git log")); hasBottom {
		t.Fatal("bottom Git log drawer button must NOT be shown in CLI mode")
	}
	rightBtnInCLI, ok := tt.AccessByRole(ui.RoleButton, s.tr("Toggle workspace panel"))
	if !ok {
		t.Fatal("expected right workspace panel toggle button in CLI mode")
	}
	if absF32(rightBtnInCLI.Bounds.X-rightBtnInGUI.Bounds.X) > 0.5 {
		t.Fatalf("right workspace toggle shifted horizontally in CLI mode: %.1f -> %.1f",
			rightBtnInGUI.Bounds.X, rightBtnInCLI.Bounds.X)
	}

	// 4. Open Right Workspace Panel in CLI mode and verify it renders cleanly alongside CLI stage
	//    even when no GUI thread is selected (project-backed CLI workspace).
	viewContext.Post(func() { s.setSelected("") })
	tt.Frame()
	if err := tt.Click(s.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("click right workspace panel toggle in CLI mode: %v", err)
	}
	tt.Frame()
	for i := 0; i < 18; i++ {
		tt.Advance(20 * time.Millisecond)
	}
	if !s.prefs.ShowWorkspace {
		t.Fatal("expected ShowWorkspace=true after clicking right workspace toggle in CLI mode")
	}
	if !tt.HasText(s.tr("Files")) || !tt.HasText(s.tr("Changes")) {
		t.Fatalf("expected right Workspace Panel tabs rendered in CLI mode, texts=%v", tt.Texts())
	}
	if tt.FrameRequested() {
		t.Fatal("expected CLI + Right Workspace Panel to settle strictly to 0 FPS")
	}

	// 5. Switch CLI -> GUI and verify [桌面 | 终端] stays locked at the exact same X coordinate.
	viewContext.Post(func() { s.setSelected(s.snapshot.Threads[0].ID) })
	tt.Frame()
	if err := tt.Click("桌面"); err != nil {
		t.Fatalf("click GUI: %v", err)
	}
	tt.Frame()
	if s.workbench.stageAnim.active {
		t.Fatal("returning from CLI should restore the conversation with its settled header material")
	}
	for i := 0; i < 20; i++ {
		tt.Advance(16 * time.Millisecond)
	}
	guiBtnBack, ok := tt.AccessByRole(ui.RoleButton, "桌面")
	if !ok || absF32(guiBtnBack.Bounds.X-guiBtnInGUI.Bounds.X) > 0.5 {
		t.Fatalf("[桌面 | 终端] shifted after returning to GUI: want %.1f got %.1f", guiBtnInGUI.Bounds.X, guiBtnBack.Bounds.X)
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, s.tr("Toggle Git log")); !ok {
		t.Fatal("expected bottom Git log drawer toggle restored in GUI mode")
	}

	// Switch language, then return to Desktop before the terminal slide finishes.
	viewContext.Post(func() { s.setLanguagePref("en") })
	tt.Frame()
	mustClick(t, tt, "Terminal")
	if !s.workbench.stageAnim.active {
		t.Fatal("expected CLI stage reveal to be in flight")
	}
	mustClick(t, tt, "Desktop")
	if s.workbench.stageAnim.active {
		t.Fatal("the in-flight CLI stage reveal continued after returning to GUI")
	}
}

func TestRedesignedCLITerminalWorkbenchFlows(t *testing.T) {
	if got := cliAgentDisplayName("pi", true); got != "Pi" {
		t.Fatalf("cliAgentDisplayName(pi) = %q, want Pi", got)
	}
	if got := cliAgentDisplayName("dim", false); got != "DimAgent" {
		t.Fatalf("cliAgentDisplayName(dim) = %q, want DimAgent", got)
	}
	if got := cliAgentCommandHint("shell", "系统默认（zsh）"); got != "zsh" {
		t.Fatalf("cliAgentCommandHint(shell, 系统默认（zsh）) = %q, want zsh", got)
	}

	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.ternLoaded = true
	s.workbench.ternStatus = app.TernStatus{Available: true}
	s.prefs.Appearance = "light"
	s.setCLIMode(true)

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	saveShotIfRequested(t, "cli-redesign-launchpad-light", tt.Image())

	viewContext.Post(func() { s.setAppearancePref("dark") })
	tt.Frame()
	tt.Frame()
	saveShotIfRequested(t, "cli-redesign-launchpad-dark", tt.Image())
	viewContext.Post(func() { s.setAppearancePref("light") })
	tt.Frame()

	// 1. Redundant Launchpad DAG/Board buttons & old sidebar env summary box must be gone.
	for _, removed := range []string{"用 DAG 编排多 Agent 协作 →", "从任务看板选任务 →"} {
		if tt.HasText(removed) {
			t.Fatalf("redundant launchpad link %q must not be rendered", removed)
		}
	}

	// 2. Desktop width renders a clean 2×3 quick-launch grid (Claude/Codex/AGY on row 1, Pi/Dim/Shell on row 2).
	claudeBtn, okC := tt.AccessByRole(ui.RoleButton, "Claude Code")
	agyBtn, okA := tt.AccessByRole(ui.RoleButton, "Antigravity (AGY)")
	piBtn, okP := tt.AccessByRole(ui.RoleButton, "Pi")
	shellBtn, okS := tt.AccessByRole(ui.RoleButton, "本地终端 (Shell)")
	if !okC || !okA || !okP || !okS {
		t.Fatalf("expected all quick-launch cards rendered (c=%v a=%v p=%v s=%v)", okC, okA, okP, okS)
	}
	claudeRect, agyRect, piRect, shellRect := claudeBtn.Bounds, agyBtn.Bounds, piBtn.Bounds, shellBtn.Bounds
	if absF32(claudeRect.Y-agyRect.Y) > 6 {
		t.Fatalf("expected 3 columns on desktop row 1 (claude=%+v agy=%+v)", claudeRect, agyRect)
	}
	if piRect.Y <= claudeRect.Y+claudeRect.H {
		t.Fatalf("expected Pi on row 2 below Claude (claude=%+v pi=%+v)", claudeRect, piRect)
	}
	if absF32(piRect.Y-shellRect.Y) > 6 {
		t.Fatalf("expected Shell on row 2 alongside Pi (pi=%+v shell=%+v)", piRect, shellRect)
	}
	if !tt.HasText("zsh") && !tt.HasText("shell") {
		t.Fatalf("expected concise shell command hint on local shell card, texts=%v", tt.Texts())
	}

	// 3. Narrow width cleanly reflows the grid to 2 columns (AGY moves to row 2 below Claude).
	tt.Resize(780, 760)
	tt.Frame()
	tt.Frame()
	claudeNarrowBtn, okCN := tt.AccessByRole(ui.RoleButton, "Claude Code")
	codexNarrowBtn, okXN := tt.AccessByRole(ui.RoleButton, "OpenAI Codex")
	agyNarrowBtn, okAN := tt.AccessByRole(ui.RoleButton, "Antigravity (AGY)")
	if !okCN || !okXN || !okAN {
		t.Fatalf("expected cards visible at narrow width (c=%v x=%v a=%v)", okCN, okXN, okAN)
	}
	claudeNarrow, codexNarrow, agyNarrow := claudeNarrowBtn.Bounds, codexNarrowBtn.Bounds, agyNarrowBtn.Bounds
	if absF32(claudeNarrow.Y-codexNarrow.Y) > 6 || agyNarrow.Y <= claudeNarrow.Y+claudeNarrow.H {
		t.Fatalf("expected responsive 2-column grid at narrow width (claude=%+v codex=%+v agy=%+v)", claudeNarrow, codexNarrow, agyNarrow)
	}

	// Restore desktop width and verify sidebar quick local shell + 1-click Pi launch + quick-close × without bleed.
	tt.Resize(1360, 860)
	tt.Frame()
	tt.Frame()
	if err := tt.Click("快速打开本地 Shell"); err != nil {
		t.Fatalf("click sidebar quick local shell: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != 1 || s.workbench.ternStatus.Tabs[0].AgentKind != "shell" {
		t.Fatalf("expected 1 shell tab from sidebar quick-shell, got %+v", s.workbench.ternStatus.Tabs)
	}
	if err := tt.Click("新建终端"); err != nil {
		t.Fatalf("open launchpad from sidebar: %v", err)
	}
	tt.Frame()
	if err := tt.Click("Pi"); err != nil {
		t.Fatalf("1-click launch Pi card: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != 2 || s.workbench.ternStatus.Tabs[1].AgentKind != "pi" {
		t.Fatalf("expected 2nd tab to be Pi, got %+v", s.workbench.ternStatus.Tabs)
	}
	// Selected sidebar row exposes quick-close × ('关闭终端'); clicking it closes the active tab cleanly.
	if err := tt.Click("关闭终端"); err != nil {
		t.Fatalf("click sidebar quick-close button: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != 1 || s.workbench.ternStatus.Tabs[0].AgentKind != "shell" {
		t.Fatalf("expected Pi tab closed leaving shell tab, got %+v", s.workbench.ternStatus.Tabs)
	}
	tt.Advance(200 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected ReduceMotion redesigned CLI workbench to settle cleanly to 0 FPS")
	}
}

func TestRedesignedTaskBoardAndNativeDAGStudio(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.prefs.Language = "zh-CN"
	s.prefs.Theme = "nebula"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.ternLoaded = true
	s.workbench.ternStatus = app.TernStatus{Available: true}
	s.workbench.boardState = app.BoardState{
		ProjectID: "proj-1",
		RepoSlug:  "bintis/Akivili",
		Items: []app.BoardItem{
			{
				ID:            "t-1",
				ProjectID:     "proj-1",
				Title:         "编写播放器切页帧率黑盒基准",
				Description:   "物理屏蔽 src 目录，验证切页首帧延迟 <= 60ms 与像素差分容忍度",
				Source:        "github",
				IssueNumber:   42,
				Labels:        []string{"perf", "blackbox"},
				Column:        "backlog",
				AssignedAgent: "codex",
				Workflow:      "pr_merge",
			},
			{
				ID:            "t-2",
				ProjectID:     "proj-1",
				Title:         "重构原生 DAG 贝塞尔连线与拖拽连桩",
				Description:   "移除 WebView2 依赖，使用 MyGo GPU Painter 原生绘制节点、端口、箭头与小地图",
				Source:        "agent",
				Column:        "in_progress",
				AssignedAgent: "claude",
				Workflow:      "feature",
				TernBlockID:   "vpty-dag-1",
			},
			{
				ID:            "t-3",
				ProjectID:     "proj-1",
				Title:         "核查 Mu System-1 门禁路由置信度阈值",
				Description:   "对边界失败日志运行 3 轮回归判定并人工复核结论",
				Source:        "dag",
				Column:        "review",
				AssignedAgent: "agy",
				Workflow:      "pr_merge",
			},
			{
				ID:            "t-4",
				ProjectID:     "proj-1",
				Title:         "修复 Windows 终端字体缩放对齐",
				Description:   "DPI 150% 下单元格基线像素级对齐",
				Source:        "manual",
				Column:        "done",
				AssignedAgent: "pi",
				Workflow:      "bug_fix",
			},
		},
		Issues: []app.GitHubIssue{
			{
				Number: 42,
				Title:  "Player frame drop when switching tabs",
				Body:   "Verify click latency and settle frames in blackbox harness.",
				State:  "open",
				URL:    "https://github.com/bintis/Akivili/issues/42",
				Labels: []string{"perf", "bug"},
			},
			{
				Number: 57,
				Title:  "Support topological auto-layout in native DAG editor",
				Body:   "Arrange workflow nodes left-to-right cleanly with minimal edge crossings.",
				State:  "open",
				URL:    "https://github.com/bintis/Akivili/issues/57",
				Labels: []string{"enhancement", "dag"},
			},
		},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1440, 880)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})

	// ── 1. Task Board Light & Dark Snapshots + Filter + Inspector ──
	viewContext.Post(func() {
		s.setWorkbenchMode(workbenchBoard)
		s.setAppearancePref("light")
	})
	tt.Frame()
	tt.Frame()
	saveShotIfRequested(t, "board-redesign-light", tt.Image())

	viewContext.Post(func() { s.setAppearancePref("dark") })
	tt.Frame()
	tt.Advance(250 * time.Millisecond)
	tt.Frame()
	saveShotIfRequested(t, "board-redesign-dark", tt.Image())

	// Filter by Agent (Claude -> only t-2 visible).
	if err := tt.Click("Claude"); err != nil {
		t.Fatalf("click Claude filter: %v", err)
	}
	tt.Frame()
	if !tt.HasText("重构原生 DAG 贝塞尔连线与拖拽连桩") || tt.HasText("编写播放器切页帧率黑盒基准") {
		t.Fatalf("expected Claude filter to isolate t-2")
	}
	if err := tt.Click("全部"); err != nil {
		t.Fatalf("click All filter: %v", err)
	}
	tt.Frame()

	// Click a card title to open the right-side Task Detail Inspector & capture screenshot.
	if err := tt.Click("编写播放器切页帧率黑盒基准"); err != nil {
		t.Fatalf("open task detail inspector: %v", err)
	}
	tt.Frame()
	if s.workbench.selectedTaskID != "t-1" || !tt.HasText("任务详情") || !tt.HasText("保存修改") {
		t.Fatalf("expected task detail inspector open for t-1, selected=%q", s.workbench.selectedTaskID)
	}
	saveShotIfRequested(t, "board-inspector-dark", tt.Image())

	// Switch to GitHub Issues tab and verify #42 shows "已在看板" while #57 can be imported.
	if err := tt.Click("GitHub Issues"); err != nil {
		t.Fatalf("switch to GitHub Issues tab: %v", err)
	}
	tt.Frame()
	tt.Advance(250 * time.Millisecond)
	if !tt.HasText("已在看板") || !tt.HasText("导入到任务看板") {
		t.Fatalf("expected imported badge for #42 and import CTA for #57")
	}
	saveShotIfRequested(t, "board-issues-dark", tt.Image())
	if tt.FrameRequested() {
		t.Fatal("expected redesigned Task Board to settle cleanly to 0 FPS")
	}

	// ── 2. Native GPU DAG Studio (ZERO WebView) ──
	viewContext.Post(func() {
		s.workbench.dagSubTab = 0
		s.wbRx().dagSubTab.Set(0)
		s.setWorkbenchMode(workbenchDAG)
		s.setAppearancePref("light")
	})
	tt.Frame()
	tt.Frame()
	if s.activeStageUsesNativeWebView() {
		t.Fatal("DAG stage MUST NOT report activeStageUsesNativeWebView() == true")
	}
	// Verify zero WebViews exist anywhere on the DAG canvas!
	if wv := tt.WebViewAt(ui.Point{X: 720, Y: 440}); wv != nil {
		t.Fatalf("DAG stage MUST NOT embed any WebView, got %T", wv)
	}
	saveShotIfRequested(t, "dag-canvas-light", tt.Image())

	viewContext.Post(func() { s.setAppearancePref("dark") })
	tt.Frame()
	tt.Advance(250 * time.Millisecond)
	tt.Frame()
	saveShotIfRequested(t, "dag-canvas-dark", tt.Image())

	// Interactive Canvas: Click node n4 on the GPU canvas -> selects n4 & opens Node Inspector.
	d := &s.workbench.dag
	canvasR := d.lastCanvasRect
	if canvasR.W < 400 || canvasR.H < 300 {
		t.Fatalf("expected native DAG canvas laid out, got rect=%+v", canvasR)
	}
	var n4 app.DAGNode
	for _, n := range d.workflow.Nodes {
		if n.ID == "n4" {
			n4 = n
			break
		}
	}
	n4ScreenX := canvasR.X + d.panX + (n4.X+dagNodeW*0.5)*d.scale
	n4ScreenY := canvasR.Y + d.panY + (n4.Y+dagNodeHeight(n4)*0.5)*d.scale
	tt.ClickAt(ui.Point{X: n4ScreenX, Y: n4ScreenY})
	tt.Frame()
	if d.selectedNodeID != "n4" || !tt.HasText("节点实例配置") {
		t.Fatalf("expected clicking canvas node n4 to select it & open inspector, selected=%q", d.selectedNodeID)
	}
	saveShotIfRequested(t, "dag-inspector-dark", tt.Image())

	// Drag node n4 by +50,+35 DIPs on canvas and verify its world position moved.
	origX, origY := n4.X, n4.Y
	tt.Press(ui.Point{X: n4ScreenX, Y: n4ScreenY}, 0)
	tt.MoveTo(ui.Point{X: n4ScreenX + 50, Y: n4ScreenY + 35})
	tt.Release(ui.Point{X: n4ScreenX + 50, Y: n4ScreenY + 35})
	tt.Frame()
	for _, n := range d.workflow.Nodes {
		if n.ID == "n4" {
			if absF32(n.X-origX) < 10 || absF32(n.Y-origY) < 10 {
				t.Fatalf("expected dragging node n4 to move it, before=(%.1f,%.1f) after=(%.1f,%.1f)", origX, origY, n.X, n.Y)
			}
			break
		}
	}

	// Close inspector & fit canvas so all 6 nodes are centered, then drag wire from n6[done] back to n4 -> creates feedback loop edge!
	viewContext.Post(func() {
		d.selectedNodeID = ""
		s.bumpDAG()
	})
	tt.Frame()
	viewContext.Post(func() { s.fitAndCenterDAGCanvas(d.lastCanvasRect) })
	tt.Frame()
	canvasR = d.lastCanvasRect
	prevEdges := len(d.workflow.Edges)
	var n6, n4Cur app.DAGNode
	for _, n := range d.workflow.Nodes {
		if n.ID == "n6" {
			n6 = n
		}
		if n.ID == "n4" {
			n4Cur = n
		}
	}
	ox, oy := dagOutputPortPos(n6, "done")
	ix, iy := dagInputPortPos(n4Cur)
	startSX := canvasR.X + d.panX + ox*d.scale
	startSY := canvasR.Y + d.panY + oy*d.scale
	endSX := canvasR.X + d.panX + ix*d.scale
	endSY := canvasR.Y + d.panY + iy*d.scale
	tt.Press(ui.Point{X: startSX, Y: startSY}, 0)
	tt.MoveTo(ui.Point{X: endSX, Y: endSY})
	tt.Release(ui.Point{X: endSX, Y: endSY})
	tt.Frame()
	if len(d.workflow.Edges) != prevEdges+1 {
		t.Fatalf("expected wire drag n6[done]->n4 to create new edge, edges before=%d after=%d", prevEdges, len(d.workflow.Edges))
	}
	saveShotIfRequested(t, "dag-feedback-edge-dark", tt.Image())

	// Wheel zoom changes scale.
	scaleBefore := d.scale
	tt.Wheel(ui.Point{X: canvasR.X + canvasR.W*0.5, Y: canvasR.Y + canvasR.H*0.5}, 0, -120, false, 0)
	tt.Frame()
	if d.scale <= scaleBefore {
		t.Fatalf("expected wheel zoom-in to increase scale, before=%.3f after=%.3f", scaleBefore, d.scale)
	}

	// Auto-layout button snaps graph cleanly & settles at 0 FPS.
	if err := tt.Click("自动排版"); err != nil {
		t.Fatalf("click auto-layout: %v", err)
	}
	tt.Frame()
	tt.Frame()

	// JSON DSL Editor view (native syntax-highlighted editor.View).
	if err := tt.Click("DSL"); err != nil {
		t.Fatalf("click DSL mode: %v", err)
	}
	tt.Frame()
	if !d.dslMode || !tt.HasText("模板 JSON DSL 源码") {
		t.Fatalf("expected native JSON DSL editor open")
	}
	saveShotIfRequested(t, "dag-dsl-dark", tt.Image())
	if err := tt.Click("画布"); err != nil {
		t.Fatalf("exit DSL mode: %v", err)
	}
	tt.Frame()
	if d.dslMode {
		t.Fatal("Canvas should close the JSON editor")
	}

	// Node Plugin Studio (native 3-pane IDE).
	if err := tt.Click("节点编辑器"); err != nil {
		t.Fatalf("switch to Node Editor: %v", err)
	}
	tt.Frame()
	tt.Frame()
	if !tt.HasText("节点插件库") || !tt.HasText("节点声明、沙盒与参数表单设计器") {
		t.Fatalf("expected native Node Plugin Studio rendered")
	}
	saveShotIfRequested(t, "dag-nodes-dark", tt.Image())

	viewContext.Post(func() { s.setAppearancePref("light") })
	tt.Frame()
	tt.Advance(250 * time.Millisecond)
	tt.Frame()
	saveShotIfRequested(t, "dag-nodes-light", tt.Image())

	tt.Advance(250 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected Native DAG Studio to settle cleanly to 0 FPS")
	}
}

func TestCLISidebarMatchesDesktopSidebarStyleAndGeometry(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-CN"
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = appearance
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.workbench.ternLoaded = true
			s.workbench.ternStatus = app.TernStatus{Available: true, Version: "tern 0.9.36"}

			tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			tt.Frame()

			deskBtn, ok := tt.Find("新建会话")
			if !ok {
				t.Fatal("missing Desktop 新建会话 button")
			}
			deskBoard, ok := tt.Find("任务看板")
			if !ok {
				t.Fatal("missing Desktop 任务看板 button")
			}
			saveShotIfRequested(t, "sidebar-desktop-"+appearance, tt.Image())

			// Switch to Terminal (CLI) mode and verify identical CTA geometry + flat borderless fill.
			viewContext.Post(func() { s.setCLIMode(true) })
			tt.Frame()
			tt.Frame()

			cliBtn, ok := tt.Find("新建终端")
			if !ok {
				t.Fatal("missing CLI 新建终端 button")
			}
			cliBoard, ok := tt.Find("任务看板")
			if !ok {
				t.Fatal("missing CLI 任务看板 button")
			}
			if deskBtn.X != cliBtn.X || deskBtn.Y != cliBtn.Y || deskBtn.W != cliBtn.W || deskBtn.H != cliBtn.H {
				t.Fatalf("CTA geometry mismatch Desktop=%+v vs CLI=%+v", deskBtn, cliBtn)
			}
			if deskBoard.Y != cliBoard.Y {
				t.Fatalf("任务看板 vertical position shifted between Desktop (Y=%.1f) and CLI (Y=%.1f)", deskBoard.Y, cliBoard.Y)
			}

			// Verify flat borderless rest appearance (sample empty right-center area inside 新建终端,
			// comparing against sidebar background right next to 任务看板 — no teal solid CTA fill).
			img := tt.Image()
			sampleX := int(cliBtn.X + cliBtn.W*0.62)
			sampleY := int(cliBtn.Y + cliBtn.H*0.5)
			refX := int(cliBoard.X + cliBoard.W*0.62)
			refY := int(cliBoard.Y + cliBoard.H*0.5)
			cBtn := img.RGBAAt(sampleX, sampleY)
			cRef := img.RGBAAt(refX, refY)
			diff := absInt(int(cBtn.R)-int(cRef.R)) + absInt(int(cBtn.G)-int(cRef.G)) + absInt(int(cBtn.B)-int(cRef.B))
			if diff > 24 {
				t.Fatalf("expected flat borderless 新建终端 matching sidebar surface: btn=%+v ref=%+v (diff=%d)", cBtn, cRef, diff)
			}
			saveShotIfRequested(t, "sidebar-cli-"+appearance, img)
		})
	}
}
