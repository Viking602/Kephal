package ui

import (
	"context"
	"encoding/json"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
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

func TestSidebarDAGSectionKeepsEntranceProgressOnRunRefresh(t *testing.T) {
	s := dagTreeFixture()
	d := &s.workbench.dag
	d.runs = nil
	tt, post := newTesterWithPost(func() {
		s.initViewReactive(ui.Current())
		ui.Dynamic(func() {
			_ = s.wbRx().dagRev.Get()
			s.renderSidebarDAGSections(s.terminalSidebarDAGTree())
		})
	}, 280, 420)
	tt.Frame()
	post(func() {
		d.runs = []store.DAGRunRecord{{ID: "run-a", State: string(tern.RunRunning)}}
		s.bumpDAG()
	})
	tt.Frame()
	if d.dagSidebarSectionAnim.current != 0 || !tt.FrameRequested() {
		t.Fatalf("section entrance must start at zero and schedule a frame, progress=%.3f pending=%v",
			d.dagSidebarSectionAnim.current, tt.FrameRequested())
	}
	tt.Advance(64 * time.Millisecond)
	mid := d.dagSidebarSectionAnim.current
	if mid <= 0 || mid >= 1 {
		t.Fatalf("expected a mid-entrance frame, progress=%.3f", mid)
	}
	post(func() {
		d.runs = append(d.runs, store.DAGRunRecord{ID: "run-b", State: string(tern.RunRunning)})
		s.bumpDAG()
	})
	tt.Frame()
	if got := d.dagSidebarSectionAnim.current; got < mid || got >= 1 {
		t.Fatalf("refresh interrupted the entrance, before=%.3f after=%.3f", mid, got)
	}
	tt.Advance(uiMotionDur)
	if d.dagSidebarSectionAnim.current != 1 || tt.FrameRequested() {
		t.Fatalf("section entrance did not settle, progress=%.3f pending=%v",
			d.dagSidebarSectionAnim.current, tt.FrameRequested())
	}
}

func TestTerminalSidebarFinishedDAGRunMovesToHistory(t *testing.T) {
	s := dagTreeFixture()
	// A finished run whose caller tab is closed still lands in the global history.
	s.workbench.dag.runs = append(s.workbench.dag.runs,
		store.DAGRunRecord{ID: "dag-old", WorkflowName: "旧终端流", State: string(tern.RunCompleted), CallerPaneID: "cli:vpty-closed:1"})
	tt, post := newTesterWithPost(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	// dag-failed's caller tab is shown, so it sits in that tab's history, not the global one.
	if !tt.HasText("DAG 历史 · 1") || tt.HasText("合并前机械预审") || hasExactText(tt, "历史 · 1") {
		t.Fatalf("only the closed-tab run belongs in the global history, texts=%v", tt.Texts())
	}
	tree := s.terminalSidebarDAGTree()
	if got := tree.historyByCaller["cli:vpty-main"]; len(got) != 1 || got[0].ID != "dag-failed" {
		t.Fatalf("finished run must go to its caller tab's history, got %+v", tree.historyByCaller)
	}
	if len(tree.history) != 1 || tree.history[0].ID != "dag-old" || tree.finished != 2 {
		t.Fatalf("global history keeps only runs without a shown caller, history=%+v finished=%d", tree.history, tree.finished)
	}

	// The live run completes: it leaves the live list and joins its tab's history.
	post(func() {
		s.workbench.dag.runs[0].State = string(tern.RunCompleted)
		s.bumpDAG()
	})
	tt.Frame()
	tree = s.terminalSidebarDAGTree()
	if len(tree.byCaller) != 0 || len(tree.historyByCaller["cli:vpty-main"]) != 2 || len(tree.history) != 1 {
		t.Fatalf("completed run must move to its tab history, byCaller=%+v tabHistory=%+v history=%+v", tree.byCaller, tree.historyByCaller, tree.history)
	}
	if !tt.HasText("DAG 编排运行 · 0") || !tt.HasText("DAG 历史 · 1") {
		t.Fatalf("expected the tab group (0 live) and the global history, texts=%v", tt.Texts())
	}
	if err := tt.Click("DAG 编排运行 · 0"); err != nil {
		t.Fatalf("expand tab group: %v", err)
	}
	tt.Frame()
	if !hasExactText(tt, "历史 · 2") || tt.HasText("合并前机械预审") {
		t.Fatalf("tab history must start collapsed with count 2, texts=%v", tt.Texts())
	}
	if err := tt.Click("历史 · 2"); err != nil {
		t.Fatalf("expand tab history: %v", err)
	}
	tt.Frame()
	if !tt.HasText("黑盒测试") || !tt.HasText("合并前机械预审") || !tt.HasText("dag-failed · failed") || tt.HasText("旧终端流") {
		t.Fatalf("expanded tab history should list the tab's finished runs with status, texts=%v", tt.Texts())
	}
	callerRow, _ := tt.Find("主会话 claude")
	histHdr, _ := tt.Find("历史 · 2")
	failedRow, _ := tt.Find("合并前机械预审")
	globalHdr, _ := tt.Find("DAG 历史 · 1")
	if !(callerRow.Y < histHdr.Y && histHdr.Y < failedRow.Y && failedRow.Y < globalHdr.Y) {
		t.Fatalf("tab history must nest inside the tab group, caller=%v hist=%v row=%v global=%v", callerRow, histHdr, failedRow, globalHdr)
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

func TestTerminalSidebarTabHistoryClearRemovesOnlyThatTabsRuns(t *testing.T) {
	s := dagTreeFixture()
	s.workbench.dag.runs = append(s.workbench.dag.runs,
		store.DAGRunRecord{ID: "dag-old", WorkflowName: "旧终端流", State: string(tern.RunCompleted), CallerPaneID: "cli:vpty-closed:1"})
	s.workbench.dag.sidebarExpanded = map[string]bool{"grp:cli:vpty-main": true, sidebarDAGTabHistoryKey("cli:vpty-main"): true}
	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if !hasExactText(tt, "历史 · 1") || !tt.HasText("合并前机械预审") || !tt.HasText("DAG 历史 · 1") {
		t.Fatalf("expected expanded tab history and the global history, texts=%v", tt.Texts())
	}
	// Tab rows render above the global section, so the first trash is the tab's.
	if err := tt.Click("清除历史"); err != nil {
		t.Fatalf("click tab history trash: %v", err)
	}
	tt.Frame()
	ids := map[string]bool{}
	for _, r := range s.workbench.dag.runs {
		ids[r.ID] = true
	}
	if ids["dag-failed"] || !ids["dag-old"] || !ids["dag-live"] || !ids["dag-orphan"] {
		t.Fatalf("tab history clear must remove only that tab's finished runs, left=%v", ids)
	}
}

func TestSidebarNestsRunStartedFromAnotherRunsNode(t *testing.T) {
	s := dagTreeFixture()
	s.workbench.dag.runs = append(s.workbench.dag.runs,
		// Started from inside dag-live's node: no caller pane of its own.
		store.DAGRunRecord{ID: "dag-kid", WorkflowName: "单元检查", State: string(tern.RunRunning), ParentRunID: "dag-live", CallerThreadID: "th-node"},
		// A finished nested run stays with its live parent.
		store.DAGRunRecord{ID: "dag-kid-done", WorkflowName: "已完成检查", State: string(tern.RunCompleted), ParentRunID: "dag-live", CallerPaneID: "cli:vpty-main:1"},
		// A live run never hides under a finished parent: it uses its own caller.
		store.DAGRunRecord{ID: "dag-late", WorkflowName: "晚到检查", State: string(tern.RunRunning), ParentRunID: "dag-failed", CallerPaneID: "cli:vpty-main:1"},
		// Corrupt parent loops stay at top level instead of vanishing.
		store.DAGRunRecord{ID: "dag-loop-a", State: string(tern.RunRunning), ParentRunID: "dag-loop-b"},
		store.DAGRunRecord{ID: "dag-loop-b", State: string(tern.RunRunning), ParentRunID: "dag-loop-a"},
	)
	s.workbench.ternStatus.Tabs = append(s.workbench.ternStatus.Tabs,
		app.TernTab{BlockID: "vpty-kid-node", Title: "DAG实时 · 跑单测 (dag-kid)", AgentKind: "shell", Live: true})
	tree := s.terminalSidebarDAGTree()
	if got := tree.children["dag-live"]; len(got) != 2 || got[0].ID != "dag-kid" || got[1].ID != "dag-kid-done" {
		t.Fatalf("nested runs must hang under their parent run, children=%+v", tree.children)
	}
	if got := tree.byCaller["cli:vpty-main"]; len(got) != 2 || got[0].ID != "dag-live" || got[1].ID != "dag-late" {
		t.Fatalf("tab group keeps the parent and the un-nestable live run, got %+v", got)
	}
	for _, r := range tree.orphans {
		if r.ID == "dag-kid" {
			t.Fatalf("nested run must not be an orphan: %+v", tree.orphans)
		}
	}
	if len(tree.orphans) != 4 {
		t.Fatalf("expected the 2 fixture orphans plus the 2 looped runs, got %+v", tree.orphans)
	}
	if tree.finished != 2 {
		t.Fatalf("finished count must include nested finished runs, got %d", tree.finished)
	}

	s.workbench.dag.sidebarExpanded = map[string]bool{"grp:cli:vpty-main": true}
	tabs := tree.visibleTabs(s)
	foundNode := false
	for _, tb := range tabs {
		foundNode = foundNode || tb.BlockID == "vpty-kid-node"
	}
	if !foundNode {
		t.Fatalf("visibleTabs must include node terminals of nested runs, got %+v", tabs)
	}

	tt := ui.NewTester(s.view, 1360, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if !tt.HasText("DAG 编排运行 · 4") {
		t.Fatalf("tab group count covers nested runs, texts=%v", tt.Texts())
	}
	parentRow, _ := tt.Find("黑盒测试")
	kidRow, ok := tt.Find("单元检查")
	kidNode, _ := tt.Find("DAG实时 · 跑单测 (dag-kid)")
	lateRow, _ := tt.Find("晚到检查")
	if !ok || !(parentRow.Y < kidRow.Y && kidRow.Y < kidNode.Y && kidNode.Y < lateRow.Y) {
		t.Fatalf("nested run must render under its parent, before the next tab run, parent=%v kid=%v node=%v late=%v texts=%v", parentRow, kidRow, kidNode, lateRow, tt.Texts())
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

func TestDesktopSidebarThreadGroupHasHistory(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	if len(s.snapshot.Threads) == 0 {
		t.Fatal("fixture needs threads")
	}
	th := s.snapshot.Threads[0]
	s.workbench.dag.runs = []store.DAGRunRecord{
		{ID: "dag-th-done", WorkflowName: "线程历史流", State: string(tern.RunCompleted), CallerKind: "mcp", CallerThreadID: th.ID},
	}
	tree := s.desktopSidebarDAGTree()
	if got := tree.historyByCaller["thread:"+th.ID]; len(got) != 1 || len(tree.history) != 0 {
		t.Fatalf("finished run must sit in its thread's history, got %+v / %+v", tree.historyByCaller, tree.history)
	}
	tt := ui.NewTester(s.view, 1440, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	if err := tt.Click("DAG 编排运行 · 0"); err != nil {
		t.Fatalf("expand thread group: %v texts=%v", err, tt.Texts())
	}
	tt.Frame()
	if err := tt.Click("历史 · 1"); err != nil {
		t.Fatalf("expand thread history: %v texts=%v", err, tt.Texts())
	}
	tt.Frame()
	if !tt.HasText("线程历史流") {
		t.Fatalf("expected the thread's finished run listed, texts=%v", tt.Texts())
	}
}

// hasExactText reports whether the frame shows exactly s (HasText matches
// substrings, and 「历史 · 1」 is a substring of 「DAG 历史 · 1」).
func hasExactText(tt *ui.Tester, s string) bool {
	_, ok := tt.Find(s)
	return ok
}

// A run started after the panel has loaded must show up without any other UI
// action. The daemon writes DAGRunCreated and DAGRunUpdated a few milliseconds
// apart, so the GUI's long poll wakes on the create alone and the update is
// already behind the cutoff of the snapshot that follows.
func TestSidebarShowsDAGRunCreatedAfterPanelLoaded(t *testing.T) {
	s := dagTreeFixture()
	d := &s.workbench.dag
	smoke := store.DAGRunRecord{ID: "dag-smoke", WorkflowName: "sleep smoke", State: string(tern.RunCancelled), CallerKind: "cli", CallerPaneID: "cli:vpty-main:1"}
	fresh := store.DAGRunRecord{ID: "dag-fresh", WorkflowName: "黑盒测试", State: string(tern.RunRunning), CallerKind: "cli", CallerPaneID: "cli:vpty-main:1"}
	d.runs = nil
	tabs := s.workbench.ternStatus.Tabs

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	log := []domain.Event{
		{Seq: 11, Kind: "DAGRunCreated", Source: "dag", RunID: fresh.ID},
		{Seq: 12, Kind: "DAGRunUpdated", Source: "dag", RunID: fresh.ID},
	}
	var mu sync.Mutex
	maxSeq := int64(10)
	start := make(chan struct{})
	served := make(chan struct{})
	go func() {
		defer close(served)
		_ = ipc.Serve(ctx, listener, func(rctx context.Context, req ipc.Request) (any, error) {
			mu.Lock()
			defer mu.Unlock()
			switch req.Method {
			case "snapshot":
				return domain.Snapshot{CutoffSeq: maxSeq}, nil
			case "tern.status":
				return app.TernStatus{Tabs: tabs}, nil
			case "dag.run.list":
				if maxSeq > 10 {
					return app.DAGRunListResult{Runs: []store.DAGRunRecord{fresh, smoke}}, nil
				}
				return app.DAGRunListResult{Runs: []store.DAGRunRecord{smoke}}, nil
			case "events":
				var p app.EventsParams
				if err := json.Unmarshal(req.Params, &p); err != nil {
					return nil, err
				}
				var out []domain.Event
				for _, e := range log {
					if e.Seq > p.After && e.Seq <= maxSeq {
						out = append(out, e)
					}
				}
				if len(out) > 0 {
					return out, nil
				}
				mu.Unlock()
				started := false
				select {
				case <-start:
					started = true
				case <-rctx.Done():
				case <-time.After(20 * time.Millisecond):
				}
				mu.Lock()
				if started && maxSeq == 10 {
					// The poll wakes on the create's commit; the update commits right after.
					maxSeq = 12
					return log[:1], nil
				}
				return []domain.Event{}, nil
			}
			return nil, nil
		})
	}()

	tt, post := newTesterWithPost(func() {
		s.initViewReactive(ui.Current())
		ui.Dynamic(func() {
			_ = s.wbRx().dagRev.Get()
			s.sidebarDAGCallerGroup(s.terminalSidebarDAGTree(), "cli:vpty-main", 10)
		})
	}, 280, 420)
	s.ctx = ctx
	s.client = ipc.Client{DataDir: dir}
	s.ensure = func(context.Context) error { return nil }
	s.changes = make(chan struct{}, 1)
	s.writes = make(chan func(context.Context), 64)
	s.postOverride = post
	watched := make(chan struct{})
	go s.writeLoop()
	go func() {
		defer close(watched)
		s.watch()
	}()
	defer func() {
		cancel()
		_ = listener.Close()
		<-watched
		<-served
		if s.layoutDone != nil {
			<-s.layoutDone
		}
	}()

	waitFor := func(what string, ok func() bool) {
		t.Helper()
		deadline := time.Now().Add(3 * time.Second)
		for !ok() {
			if time.Now().After(deadline) {
				t.Fatalf("%s; runs=%+v texts=%v", what, d.runs, tt.Texts())
			}
			tt.Frame()
			time.Sleep(5 * time.Millisecond)
		}
	}
	waitFor("panel never loaded the cancelled smoke run", func() bool {
		return tt.HasText("DAG 编排运行 · 0") && len(d.runs) == 1
	})
	close(start)
	waitFor("run created after the panel loaded never appeared", func() bool {
		return tt.HasText("DAG 编排运行 · 1")
	})
}

// An update that lands while a DAG list refresh is in flight must not be
// dropped: the in-flight list was read before the update, so the panel only
// reaches the final state if a follow-up refresh runs.
func TestSidebarAppliesDAGRunUpdateDuringInFlightRefresh(t *testing.T) {
	s := dagTreeFixture()
	d := &s.workbench.dag
	run := store.DAGRunRecord{ID: "dag-a", WorkflowName: "黑盒测试", State: string(tern.RunRunning), CallerKind: "cli", CallerPaneID: "cli:vpty-main:1"}
	d.runs = nil

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	var mu sync.Mutex
	lists := 0
	served := make(chan struct{})
	go func() {
		defer close(served)
		_ = ipc.Serve(ctx, listener, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method != "dag.run.list" {
				return nil, nil
			}
			mu.Lock()
			defer mu.Unlock()
			lists++
			r := run
			if lists > 1 {
				r.State = string(tern.RunCompleted)
			}
			return app.DAGRunListResult{Runs: []store.DAGRunRecord{r}}, nil
		})
	}()
	defer func() {
		cancel()
		_ = listener.Close()
		<-served
	}()

	tt, post := newTesterWithPost(func() {
		s.initViewReactive(ui.Current())
		ui.Dynamic(func() {
			_ = s.wbRx().dagRev.Get()
			s.sidebarDAGCallerGroup(s.terminalSidebarDAGTree(), "cli:vpty-main", 10)
		})
	}, 280, 420)
	s.ctx = ctx
	s.client = ipc.Client{DataDir: dir}
	s.writes = make(chan func(context.Context), 8)
	s.postOverride = post
	tt.Frame()

	// The first list call is queued; the daemon reads the still-running run.
	post(func() { s.refreshDAGRuns("") })
	tt.Frame()
	var inFlight func(context.Context)
	select {
	case inFlight = <-s.writes:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for dag.run.list")
	}
	// The run completes and its DAGRunUpdated arrives before that call returns.
	post(func() { s.onDAGRunUpdated(run.ID) })
	tt.Frame()
	inFlight(ctx)

	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		tt.Frame()
		select {
		case fn := <-s.writes:
			fn(ctx)
		default:
			time.Sleep(5 * time.Millisecond)
		}
	}
	if len(d.runs) != 1 || d.runs[0].State != string(tern.RunCompleted) || !tt.HasText("DAG 编排运行 · 0") {
		t.Fatalf("panel kept the state read before the update; runs=%+v texts=%v", d.runs, tt.Texts())
	}
}

// A terminal that exits while a tern.status call is in flight must leave the
// sidebar: that call was answered before the exit, so a forced refresh asked
// for in the meantime has to run once it returns.
func TestTernStatusRefreshRequestedDuringInFlightCallIsNotDropped(t *testing.T) {
	s := dagTreeFixture()
	tabs := s.workbench.ternStatus.Tabs
	gone := app.TernTab{BlockID: "vpty-exited", Title: "已退出终端", AgentKind: "shell", Live: true}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	var mu sync.Mutex
	calls := 0
	served := make(chan struct{})
	go func() {
		defer close(served)
		_ = ipc.Serve(ctx, listener, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method != "tern.status" {
				return nil, nil
			}
			mu.Lock()
			defer mu.Unlock()
			calls++
			if calls == 1 {
				return app.TernStatus{Tabs: append(slices.Clone(tabs), gone)}, nil
			}
			return app.TernStatus{Tabs: tabs}, nil
		})
	}()
	defer func() {
		cancel()
		_ = listener.Close()
		<-served
	}()

	tt, post := newTesterWithPost(func() { s.initViewReactive(ui.Current()) }, 280, 420)
	s.ctx = ctx
	s.client = ipc.Client{DataDir: dir}
	s.writes = make(chan func(context.Context), 8)
	s.postOverride = post
	tt.Frame()

	post(func() { s.refreshTernStatusForce(true) })
	tt.Frame()
	var inFlight func(context.Context)
	select {
	case inFlight = <-s.writes:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for tern.status")
	}
	// The PTY exits while the call is in flight, and the exit handler asks for
	// a refresh. The daemon had already read the tab as live.
	post(func() { s.refreshTernStatus() })
	tt.Frame()
	inFlight(ctx)

	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		tt.Frame()
		select {
		case fn := <-s.writes:
			fn(ctx)
		default:
			time.Sleep(5 * time.Millisecond)
		}
	}
	for _, tb := range s.terminalSidebarDAGTree().topTabs {
		if tb.BlockID == gone.BlockID {
			t.Fatalf("exited terminal still in the sidebar; tern.status calls=%d tabs=%+v", calls, s.workbench.ternStatus.Tabs)
		}
	}
}
