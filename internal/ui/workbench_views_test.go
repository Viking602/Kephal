package ui

import (
	"testing"
	"time"

	"vortex/internal/app"
	"github.com/egoist/mygo/ui"
)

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

	tt := ui.NewTester(s.view, 1360, 860)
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
	if !tt.HasText("任务看板 (Task Board)") || !tt.HasText("编写播放器切页帧率黑盒基准") {
		t.Fatalf("expected Task Board content rendered, texts=%v", tt.Texts())
	}
	if tt.FramePending() {
		t.Fatal("expected Task Board view to settle cleanly to 0 FPS")
	}

	// 2. Flip the top bar [GUI | CLI] toggle switch to CLI (0 tabs -> shows centered CLI Agent Launchpad).
	if err := tt.Click("CLI"); err != nil {
		t.Fatalf("click CLI: %v", err)
	}
	tt.Frame()
	if !s.workbench.cliMode || s.workbench.mode != workbenchCLI {
		t.Fatalf("expected cliMode=true and workbenchCLI mode, got cliMode=%v mode=%q", s.workbench.cliMode, s.workbench.mode)
	}
	if !tt.HasText("Claude Code") || !tt.HasText("OpenAI Codex") || !tt.HasText("Antigravity (AGY)") || !tt.HasText("切换项目") {
		t.Fatalf("expected centered CLI Agent Launchpad cards + Switch project button rendered, texts=%v", tt.Texts())
	}

	// Pick Antigravity (AGY) on the center launchpad and open the interactive CLI tab.
	if err := tt.Click("Antigravity (AGY)"); err != nil {
		t.Fatalf("click Antigravity (AGY) card: %v", err)
	}
	tt.Frame()
	if err := tt.Click("直接打开 Antigravity (AGY) 终端 ↵"); err != nil {
		t.Fatalf("click 直接打开 Antigravity (AGY) 终端 ↵: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != 1 || s.workbench.composingCLI {
		t.Fatalf("expected 1 active tab and composingCLI=false, got tabs=%d composingCLI=%v", len(s.workbench.ternStatus.Tabs), s.workbench.composingCLI)
	}

	// Click '新建 Agent 终端' on the left sidebar to reopen the CLI Launchpad and start a task with initial prompt.
	if err := tt.Click("新建 Agent 终端"); err != nil {
		t.Fatalf("click 新建 Agent 终端: %v", err)
	}
	tt.Frame()
	if !s.workbench.composingCLI {
		t.Fatal("expected composingCLI=true after clicking 新建 Agent 终端")
	}
	s.workbench.cliAgent = "claude"
	s.workbench.cliPromptDraft = "审查当前分支改动并运行测试"
	tt.Frame()
	if err := tt.Click("发送并启动 Claude Code ↵"); err != nil {
		t.Fatalf("click 发送并启动 Claude Code ↵: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != 2 {
		t.Fatalf("expected 2 agent tabs after prompt launch, got %d", len(s.workbench.ternStatus.Tabs))
	}
	tt.Advance(300 * time.Millisecond)
	if tt.FramePending() {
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
	if tt.FramePending() {
		t.Fatal("expected DAG Workflow view to settle cleanly to 0 FPS")
	}

	s.workbench.dagGoalDraft = "验收播放器切页帧率修复"
	tt.Frame()
	if err := tt.Click("启动编排"); err != nil {
		t.Fatalf("click 启动编排: %v", err)
	}
	tt.Frame()
	if s.workbench.mode != workbenchCLI || len(s.workbench.ternStatus.Tabs) != 3 {
		t.Fatalf("expected DAG Lead Agent launch to switch into workbenchCLI with 3 tabs, got mode=%q tabs=%d", s.workbench.mode, len(s.workbench.ternStatus.Tabs))
	}

	// 4. Flip the top bar [GUI | CLI] toggle switch back to GUI.
	if err := tt.Click("GUI"); err != nil {
		t.Fatalf("click GUI: %v", err)
	}
	tt.Frame()
	if s.workbench.cliMode || s.workbench.mode != workbenchSessions {
		t.Fatalf("expected cliMode=false and workbenchSessions mode, got cliMode=%v mode=%q", s.workbench.cliMode, s.workbench.mode)
	}
}
