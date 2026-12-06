package ui

import (
	"testing"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/store"
	"kephal/internal/tern"
)

func TestDAGRunCallerKey(t *testing.T) {
	cases := []struct {
		run  store.DAGRunRecord
		want string
	}{
		{store.DAGRunRecord{CallerPaneID: "cli:vpty-abc:2"}, "cli:vpty-abc"},
		{store.DAGRunRecord{CallerPaneID: "thread:th-1:1"}, "thread:th-1"},
		{store.DAGRunRecord{CallerThreadID: "th-9"}, "thread:th-9"},
		{store.DAGRunRecord{CallerPaneID: "cli:vpty-x:1", CallerThreadID: "th-9"}, "cli:vpty-x"},
		{store.DAGRunRecord{CallerKind: "cli"}, ""},
	}
	for _, tc := range cases {
		if got := dagRunCallerKey(tc.run); got != tc.want {
			t.Fatalf("dagRunCallerKey(%+v) = %q, want %q", tc.run, got, tc.want)
		}
	}
	if got := dagRunIDFromTabTitle("DAG实时 · PI 读日志起草测试记录 (dag-bca2c62e)"); got != "dag-bca2c62e" {
		t.Fatalf("run id from node tab title = %q", got)
	}
}

func dagTreeFixture() *desktop {
	s := freshDesktopForTest()
	s.workbench.ternLoaded = true
	s.workbench.cliMode = true
	s.workbench.mode = workbenchCLI
	s.workbench.ternStatus.Tabs = []app.TernTab{
		{BlockID: "vpty-main", Title: "主会话 claude", AgentKind: "shell", Live: true},
		{BlockID: "vpty-node", Title: "DAG实时 · 读日志起草测试记录 (dag-live)", AgentKind: "shell", Live: true},
	}
	s.workbench.dag.runs = []store.DAGRunRecord{
		{ID: "dag-live", WorkflowName: "黑盒测试", State: string(tern.RunRunning), CallerKind: "cli", CallerPaneID: "cli:vpty-main:1"},
		{ID: "dag-orphan", WorkflowName: "外部触发流", State: string(tern.RunRunning), CallerKind: "cli"},
		{ID: "dag-gone", WorkflowName: "已关闭终端流", State: string(tern.RunRunning), CallerPaneID: "cli:vpty-closed:1"},
		{ID: "dag-failed", WorkflowName: "合并前机械预审", State: string(tern.RunFailed), CallerPaneID: "cli:vpty-main:1"},
	}
	return s
}

func TestTerminalSidebarNestsDAGRunUnderCallerSession(t *testing.T) {
	s := dagTreeFixture()
	tree := s.terminalSidebarDAGTree()
	if len(tree.topTabs) != 1 || tree.topTabs[0].BlockID != "vpty-main" {
		t.Fatalf("node terminal must not be a top-level session, top=%+v", tree.topTabs)
	}
	if got := tree.byCaller["cli:vpty-main"]; len(got) != 1 || got[0].ID != "dag-live" {
		t.Fatalf("expected dag-live nested under its caller tab, got %+v", tree.byCaller)
	}
	if got := tree.nodeTabs["dag-live"]; len(got) != 1 || got[0].BlockID != "vpty-node" {
		t.Fatalf("expected node terminal nested under its run, got %+v", tree.nodeTabs)
	}

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if !tt.HasText("终端会话 · 1") || !tt.HasText("主会话 claude") {
		t.Fatalf("expected only the caller session at top level, texts=%v", tt.Texts())
	}
	if tt.HasText("黑盒测试") || tt.HasText("DAG实时 · 读日志起草测试记录 (dag-live)") {
		t.Fatalf("caller DAG group must start collapsed, texts=%v", tt.Texts())
	}
	// The caller group holds 1 run; the orphan group holds the 2 runs without a visible caller.
	if !tt.HasText("DAG 编排运行 · 1") || !tt.HasText("DAG 编排运行 · 2") {
		t.Fatalf("expected caller group (1) and orphan group (2), texts=%v", tt.Texts())
	}
	if err := tt.Click("DAG 编排运行 · 1"); err != nil {
		t.Fatalf("expand caller group: %v", err)
	}
	tt.Frame()
	if !tt.HasText("黑盒测试") || !tt.HasText("DAG实时 · 读日志起草测试记录 (dag-live)") {
		t.Fatalf("expanded caller group should list the run and its node terminal, texts=%v", tt.Texts())
	}
	callerRow, _ := tt.Find("主会话 claude")
	runRow, _ := tt.Find("黑盒测试")
	nodeRow, _ := tt.Find("DAG实时 · 读日志起草测试记录 (dag-live)")
	orphanHdr, _ := tt.Find("DAG 编排运行 · 2")
	if !(callerRow.Y < runRow.Y && runRow.Y < nodeRow.Y && nodeRow.Y < orphanHdr.Y) {
		t.Fatalf("expected caller > run > node nesting order, got caller=%v run=%v node=%v orphan=%v", callerRow, runRow, nodeRow, orphanHdr)
	}
}

func TestTerminalSidebarGroupsOrphanDAGRuns(t *testing.T) {
	s := dagTreeFixture()
	tree := s.terminalSidebarDAGTree()
	if len(tree.orphans) != 2 || tree.orphans[0].ID != "dag-orphan" || tree.orphans[1].ID != "dag-gone" {
		t.Fatalf("runs without a visible caller must be grouped as orphans, got %+v", tree.orphans)
	}
	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if tt.HasText("外部触发流") {
		t.Fatalf("orphan group must start collapsed, texts=%v", tt.Texts())
	}
	if err := tt.Click("DAG 编排运行 · 2"); err != nil {
		t.Fatalf("expand orphan group: %v", err)
	}
	tt.Frame()
	if !tt.HasText("外部触发流") || !tt.HasText("已关闭终端流") {
		t.Fatalf("expected orphan runs listed after expanding, texts=%v", tt.Texts())
	}
}

func TestTerminalSidebarFinishedDAGRunMovesToHistory(t *testing.T) {
	s := dagTreeFixture()
	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if !tt.HasText("DAG 历史 · 1") || tt.HasText("合并前机械预审") {
		t.Fatalf("failed run belongs in a collapsed history, texts=%v", tt.Texts())
	}

	// The live run completes: it leaves its caller group and joins the history.
	s.workbench.dag.runs[0].State = string(tern.RunCompleted)
	tree := s.terminalSidebarDAGTree()
	if len(tree.byCaller) != 0 || len(tree.history) != 2 {
		t.Fatalf("completed run must move to history, byCaller=%+v history=%+v", tree.byCaller, tree.history)
	}
	tt.Frame()
	if !tt.HasText("DAG 历史 · 2") || tt.HasText("DAG 编排运行 · 1") {
		t.Fatalf("expected history count 2 and no caller group, texts=%v", tt.Texts())
	}
	if err := tt.Click("DAG 历史 · 2"); err != nil {
		t.Fatalf("expand history: %v", err)
	}
	tt.Frame()
	if !tt.HasText("黑盒测试") || !tt.HasText("合并前机械预审") || !tt.HasText("dag-failed · failed") {
		t.Fatalf("expanded history should list finished runs with status, texts=%v", tt.Texts())
	}

	// Failed runs stay clickable: the row opens the run's logs in a terminal.
	before := len(s.workbench.ternStatus.Tabs)
	if err := tt.Click("合并前机械预审"); err != nil {
		t.Fatalf("click failed history run: %v", err)
	}
	tt.Frame()
	if len(s.workbench.ternStatus.Tabs) != before+1 {
		t.Fatalf("clicking a failed history run should open its logs terminal, tabs=%+v", s.workbench.ternStatus.Tabs)
	}
}

func TestDesktopSidebarNestsDAGRunUnderCallerThread(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	if len(s.snapshot.Threads) == 0 {
		t.Fatal("fixture needs threads")
	}
	th := s.snapshot.Threads[0]
	s.workbench.dag.runs = []store.DAGRunRecord{
		{ID: "dag-th", WorkflowName: "线程触发流", State: string(tern.RunRunning), CallerKind: "mcp", CallerThreadID: th.ID},
	}
	tree := s.desktopSidebarDAGTree()
	if got := tree.byCaller["thread:"+th.ID]; len(got) != 1 {
		t.Fatalf("expected run nested under thread %s, got %+v", th.ID, tree.byCaller)
	}
	tt := ui.NewTester(s.view, 1440, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if !tt.HasText("DAG 编排运行 · 1") {
		t.Fatalf("expected DAG group under the caller session row, texts=%v", tt.Texts())
	}
	if err := tt.Click("DAG 编排运行 · 1"); err != nil {
		t.Fatalf("expand: %v", err)
	}
	tt.Frame()
	if !tt.HasText("线程触发流") {
		t.Fatalf("expected run listed after expanding, texts=%v", tt.Texts())
	}
}
