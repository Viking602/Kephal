package ui

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/tern"
)

func freshDesktopForTest() *desktop {
	s := &desktop{
		connected:       true,
		sessions:        make(map[string]*sessionView),
		panels:          make(map[string]*panelView),
		collapsed:       make(map[string]bool),
		settingsRuntime: "claude",
		runtimeSettings: domain.DefaultRuntimeSettings(),
		settingsDraft:   domain.DefaultRuntimeSettings(),
		prefs: prefs{
			LayoutVersion: 4,
			Language:      "zh-Hans",
			Appearance:    "dark",
			Theme:         "spring-missive",
			Sidebar:       sidebarDefaultWidth,
			Main:          62,
			TerminalSplit: 70,
			Settled:       make(map[string]bool),
		},
	}
	s.target.Store("")
	return s
}

func TestPrefsCLIModeKeepaliveAndWorkspacePersistence(t *testing.T) {
	dir := t.TempDir()
	orig := prefs{
		LayoutVersion:    4,
		Thread:           "thr-9",
		Language:         "zh-Hans",
		Appearance:       "dark",
		Theme:            "spring-missive",
		Sidebar:          sidebarDefaultWidth,
		Main:             62,
		TerminalSplit:    70,
		ShowWorkspace:    true,
		Project:          "proj-2",
		CLIMode:          true,
		ActiveCLIBlockID: "vpty-2",
		WorkspaceTabs:    []int{wsPageChanges, wsPageTerminal},
		WorkspacePage:    wsPageTerminal,
		Settled:          map[string]bool{"thr-1": true},
	}
	if !prefsEqual(orig, clonePrefs(orig)) {
		t.Fatal("clonePrefs should produce an equal prefs copy")
	}
	changed := clonePrefs(orig)
	changed.ActiveCLIBlockID = "vpty-3"
	if prefsEqual(orig, changed) {
		t.Fatal("prefsEqual must detect ActiveCLIBlockID changes")
	}

	if err := writePrefs(dir, orig); err != nil {
		t.Fatalf("writePrefs: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "layout.json"))
	if err != nil {
		t.Fatalf("read layout.json: %v", err)
	}
	var loaded prefs
	if err := json.Unmarshal(raw, &loaded); err != nil {
		t.Fatalf("unmarshal layout.json: %v", err)
	}
	if !prefsEqual(orig, loaded) {
		t.Fatalf("round-trip prefs mismatch:\ngot:  %+v\nwant: %+v", loaded, orig)
	}

	s := freshDesktopForTest()
	s.prefs = loaded
	s.applyRestoredPrefs()
	if s.project != "proj-2" || !s.workbench.cliMode || s.workbench.mode != workbenchCLI || s.workbench.activeBlockID != "vpty-2" {
		t.Fatalf("applyRestoredPrefs did not restore CLI state: proj=%q cliMode=%v mode=%q activeBlock=%q",
			s.project, s.workbench.cliMode, s.workbench.mode, s.workbench.activeBlockID)
	}
	if !slices.Equal(s.wsOpenTabs, []int{wsPageChanges, wsPageTerminal}) || s.page != wsPageTerminal {
		t.Fatalf("applyRestoredPrefs did not restore workspace tabs/page: tabs=%v page=%d", s.wsOpenTabs, s.page)
	}

	// Verify mutators sync prefs immediately.
	s.selectWorkbenchProject("proj-3")
	if s.prefs.Project != "proj-3" {
		t.Fatalf("expected prefs.Project=proj-3, got %q", s.prefs.Project)
	}
	s.openWorkspacePage(wsPageFiles)
	if !slices.Contains(s.prefs.WorkspaceTabs, wsPageFiles) || s.prefs.WorkspacePage != wsPageFiles {
		t.Fatalf("openWorkspacePage did not sync prefs: tabs=%v page=%d", s.prefs.WorkspaceTabs, s.prefs.WorkspacePage)
	}
	s.removeWorkspaceTab(wsPageFiles)
	if slices.Contains(s.prefs.WorkspaceTabs, wsPageFiles) {
		t.Fatalf("removeWorkspaceTab did not sync prefs: tabs=%v", s.prefs.WorkspaceTabs)
	}
	s.setCLIMode(false)
	if s.prefs.CLIMode {
		t.Fatal("setCLIMode(false) must update prefs.CLIMode")
	}
}

func TestRefreshTernStatusPreservesRestoredBlockAndAutoRecoversLegacyLayout(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	mockStatus := app.TernStatus{
		Available:          true,
		LastSpawnedBlockID: "vpty-2",
		Tabs: []app.TernTab{
			{BlockID: "vpty-1", Title: "CLAUDE #1", AgentKind: "claude", HostKind: domain.CLITermHostBuiltin, Live: true},
			{BlockID: "vpty-2", Title: "CLAUDE #2", AgentKind: "claude", HostKind: domain.CLITermHostBuiltin, Live: true},
		},
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = ipc.Serve(ctx, listener, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method == "tern.status" {
				return mockStatus, nil
			}
			return nil, nil
		})
	}()
	var desktops []*desktop
	defer func() {
		cancel()
		_ = listener.Close()
		<-done
		for _, ds := range desktops {
			if ds.layoutDone != nil {
				<-ds.layoutDone
			}
		}
	}()

	runSync := func(s *desktop) {
		desktops = append(desktops, s)
		s.ctx = ctx
		s.client = ipc.Client{DataDir: dir}
		s.writes = make(chan func(context.Context), 8)
		s.postOverride = func(fn func()) { fn() }
		s.refreshTernStatusForce(true)
		select {
		case fn := <-s.writes:
			fn(ctx)
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for tern.status write op")
		}
	}

	// Case 1: Restored ActiveCLIBlockID ("vpty-1") must NOT be clobbered by LastSpawnedBlockID ("vpty-2") on first hydration.
	s1 := freshDesktopForTest()
	s1.prefs.CLIMode = true
	s1.prefs.ActiveCLIBlockID = "vpty-1"
	s1.applyRestoredPrefs()
	runSync(s1)
	if s1.workbench.activeBlockID != "vpty-1" {
		t.Fatalf("initial hydration clobbered restored ActiveCLIBlockID: got %q, want vpty-1", s1.workbench.activeBlockID)
	}
	if s1.workbench.lastSeenSpawnBlk != "vpty-2" {
		t.Fatalf("expected lastSeenSpawnBlk recorded as vpty-2, got %q", s1.workbench.lastSeenSpawnBlk)
	}

	// Case 2: Legacy layout.json (CLIMode=false, no GUI threads) auto-switches to CLI mode when live daemon CLI tabs exist.
	s2 := freshDesktopForTest()
	s2.applyRestoredPrefs()
	runSync(s2)
	if !s2.workbench.cliMode || s2.workbench.mode != workbenchCLI {
		t.Fatalf("expected legacy layout with live CLI tabs to auto-recover CLI mode, got cliMode=%v mode=%q",
			s2.workbench.cliMode, s2.workbench.mode)
	}
}

func TestFreshInstallDAGIsEmptyAndDoesNotAutoAttachCompletedRuns(t *testing.T) {
	s := freshDesktopForTest()
	s.workbench.ternLoaded = true
	s.setWorkbenchMode(workbenchDAG)

	tt, view := newUITesterWithContext(s.view, 1440, 880)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	d := &s.workbench.dag
	if len(d.workflow.Nodes) != 0 {
		t.Fatalf("fresh install DAG canvas must have 0 nodes, got %d", len(d.workflow.Nodes))
	}
	if len(d.workflows) != 0 {
		t.Fatalf("fresh install DAG workflows list must be empty, got %+v", d.workflows)
	}
	if s.workbench.dagTemplate != "" {
		t.Fatalf("fresh install dagTemplate must be empty, got %q", s.workbench.dagTemplate)
	}
	if !tt.HasText("暂无编排工作流") || !tt.HasText("新建空白工作流") {
		t.Fatalf("expected fresh install empty-state guide card, texts=%v", tt.Texts())
	}
	if tt.HasText("PR Merge 双盲验收流") || tt.HasText("PR 双盲验收") || tt.HasText("预设模板") {
		t.Fatal("fresh install DAG Studio must NOT show preset workflow templates")
	}
	if err := tt.Click("未选择工作流"); err != nil {
		t.Fatalf("open workflow dropdown: %v", err)
	}
	tt.Frame()
	if tt.HasText("从预设模板开始") || tt.HasText("PR Merge 双盲验收流") || tt.HasText("Bug 复现与修复流") || tt.HasText("新功能双轨契约流") {
		t.Fatalf("workflow dropdown must NOT show preset templates, texts=%v", tt.Texts())
	}
	tt.Key(0, ui.KeyEscape)

	// Completed runs must NOT be auto-attached by refreshDAGRuns and must NOT badge DAG Studio nav row.
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = ipc.Serve(ctx, listener, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method == "dag.run.list" {
				return app.DAGRunListResult{
					Runs: []store.DAGRunRecord{
						{ID: "run-old-1", WorkflowID: "custom_1", WorkflowName: "Old Flow", State: string(tern.RunCompleted)},
					},
				}, nil
			}
			return nil, nil
		})
	}()
	defer func() {
		cancel()
		_ = listener.Close()
		<-done
		if s.layoutDone != nil {
			<-s.layoutDone
		}
	}()

	s.ctx = ctx
	s.client = ipc.Client{DataDir: dir}
	s.writes = make(chan func(context.Context), 8)
	s.postOverride = view.Post
	view.Post(func() { s.refreshDAGRuns("") })
	tt.Frame()
	select {
	case fn := <-s.writes:
		fn(ctx)
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for dag.run.list")
	}
	tt.Frame()
	if len(d.runs) != 1 || d.runs[0].ID != "run-old-1" {
		t.Fatalf("expected to load the historical run, got %+v", d.runs)
	}
	if d.activeRunID != "" || d.activeRun != nil {
		t.Fatalf("completed historical run must NOT be auto-attached: activeRunID=%q", d.activeRunID)
	}

	if tt.HasExactText("1") {
		t.Fatal("completed DAG run must not show active count badge on DAG Studio nav row")
	}
}

func TestSidebarDAGRunsCloseButtonHideAndContextMenu(t *testing.T) {
	s := freshDesktopForTest()
	s.workbench.ternLoaded = true
	s.workbench.cliMode = true
	s.workbench.mode = workbenchCLI
	s.workbench.dag.runs = []store.DAGRunRecord{
		{ID: "run-active-1", WorkflowID: "wf-a", WorkflowName: "部署流水线", State: string(tern.RunRunning)},
		{ID: "run-done-2", WorkflowID: "wf-b", WorkflowName: "历史验收流", State: string(tern.RunCompleted)},
	}
	s.workbench.dag.activeRunID = "run-active-1"

	tt, view := newUITesterWithContext(s.view, 1360, 860)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	// Caller-less live runs group under 「DAG 编排运行」, finished runs under 「DAG 历史」; both start collapsed.
	if !tt.HasText("DAG 编排运行 · 1") || !tt.HasText("DAG 历史 · 1") || tt.HasText("部署流水线") || tt.HasText("历史验收流") {
		t.Fatalf("expected collapsed orphan + history DAG groups, texts=%v", tt.Texts())
	}
	for _, hdr := range []string{"DAG 编排运行 · 1", "DAG 历史 · 1"} {
		if err := tt.Click(hdr); err != nil {
			t.Fatalf("expand %s: %v", hdr, err)
		}
		tt.Frame()
	}
	if !tt.HasText("部署流水线") || !tt.HasText("历史验收流") {
		t.Fatalf("expected expanded sidebar DAG groups, texts=%v", tt.Texts())
	}

	// 1. Click row close × button on first run (关闭并移除) -> removes run-active-1 and clears activeRunID.
	if err := tt.Click("关闭并移除"); err != nil {
		t.Fatalf("click row close button: %v", err)
	}
	tt.Frame()
	if len(s.workbench.dag.runs) != 1 || s.workbench.dag.runs[0].ID != "run-done-2" {
		t.Fatalf("expected run-active-1 closed, remaining=%+v", s.workbench.dag.runs)
	}
	if s.workbench.dag.activeRunID != "" {
		t.Fatalf("expected activeRunID cleared when closing active run, got %q", s.workbench.dag.activeRunID)
	}

	// 2. Right-click remaining row -> context menu shows close & remove option -> removes run-done-2.
	rowRect, ok := tt.Find("历史验收流")
	if !ok {
		t.Fatalf("expected remaining run row visible, texts=%v", tt.Texts())
	}
	tt.RightClickAt(ui.Point{X: rowRect.X + rowRect.W*0.5, Y: rowRect.Y + rowRect.H*0.5})
	tt.Frame()
	if !tt.HasText("关闭并移除此记录") || !tt.HasText("隐藏 DAG 运行栏") {
		t.Fatalf("expected right-click context menu for sidebar DAG run, texts=%v", tt.Texts())
	}
	if err := tt.Click("关闭并移除此记录"); err != nil {
		t.Fatalf("click context menu close item: %v", err)
	}
	tt.Frame()
	if len(s.workbench.dag.runs) != 0 {
		t.Fatalf("expected all runs removed via context menu, got %+v", s.workbench.dag.runs)
	}

	// 3. Header close button hides the DAG section even while runs exist.
	view.Post(func() {
		s.workbench.dag.runs = []store.DAGRunRecord{
			{ID: "run-keep-3", WorkflowID: "wf-c", WorkflowName: "保留运行", State: string(tern.RunRunning)},
		}
		s.bumpDAG()
	})
	tt.Frame()
	if err := tt.Click("关闭 DAG 运行栏"); err != nil {
		t.Fatalf("click header hide button: %v", err)
	}
	tt.Frame()
	if !s.workbench.dag.dagSidebarHidden {
		t.Fatal("expected dagSidebarHidden == true after clicking header close button")
	}
	if tt.HasText("保留运行") || tt.HasText("DAG 编排运行 · 1") {
		t.Fatal("expected sidebar DAG runs hidden after clicking header close button")
	}
}

func TestPR3UIAnimations200msNoZeroFrameJumpAndZeroFPSRest(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.ternLoaded = true
	s.workbench.dagTemplate = "motion-fixture"
	s.setWorkbenchMode(workbenchDAG)

	tt, view := newUITesterWithContext(s.view, 1440, 880)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	// Settle initial DAG Studio render first.
	tt.Frame()
	tt.Advance(350 * time.Millisecond)
	tt.Frame()

	d := &s.workbench.dag
	nodeID := d.workflow.Nodes[0].ID
	motionPending := func() bool { return tt.FrameRequested() || tt.Timers() > 0 }

	// 1. Right DAG Inspector: opens from prog == 0 on frame 0 (no 0-frame jump), animates at +100ms, settles to 0 FPS by +250ms.
	view.Post(func() {
		d.selectedNodeID = nodeID
		s.bumpDAG()
	})
	tt.Frame()
	if d.inspectorAnim.current != 0 {
		t.Fatalf("inspector must start at prog=0 on frame 0 (no 0-frame jump), got %.3f", d.inspectorAnim.current)
	}
	if !motionPending() {
		t.Fatal("expected a scheduled frame or timer as the inspector opens")
	}
	tt.Advance(100 * time.Millisecond)
	if d.inspectorAnim.current <= 0.1 || d.inspectorAnim.current >= 0.99 {
		t.Fatalf("expected inspector mid-flight progress at +100ms, got %.3f", d.inspectorAnim.current)
	}
	tt.Advance(150 * time.Millisecond)
	tt.Frame()
	if d.inspectorAnim.current != 1 || d.inspectorAnim.active {
		t.Fatalf("expected inspector settled at 1.0 after 250ms, got current=%.3f active=%v", d.inspectorAnim.current, d.inspectorAnim.active)
	}
	if motionPending() {
		t.Fatal("expected inspector settled strictly to 0 FPS (no pending frame or timer)")
	}

	// Close inspector -> animates 1 -> 0 and settles to 0 FPS.
	view.Post(func() {
		d.selectedNodeID = ""
		s.bumpDAG()
	})
	tt.Frame()
	if !d.inspectorAnim.active || !motionPending() {
		t.Fatal("expected inspector close to animate smoothly over 200ms")
	}
	tt.Advance(250 * time.Millisecond)
	tt.Frame()
	if d.inspectorAnim.current != 0 || motionPending() {
		t.Fatalf("expected closed inspector at 0 and 0 FPS, got current=%.3f pending=%v", d.inspectorAnim.current, motionPending())
	}

	// 2. Live Run Floating Banner + Validation Overlay + Trust Confirmation Modal all obey 200ms non-zero-frame lifecycle.
	view.Post(func() {
		d.activeRunID = "run-anim-1"
		d.activeRun = &app.DAGRunSnapshotResult{
			Run: store.DAGRunRecord{ID: "run-anim-1", WorkflowID: d.workflow.ID, State: string(tern.RunRunning)},
		}
		d.validationErrs = []tern.ValidationError{{Code: "cycle_detected", NodeID: nodeID, Message: "test cycle"}}
		d.trustDialogPkg = &tern.UntrustedPackage{ID: "pkg-1", Kind: "flow", Dir: "/tmp/pkg-1"}
		s.wbRx().dagTrustDialogOpen.Set(true)
		s.bumpDAG()
	})

	tt.Frame()
	if d.runBannerAnim.current != 0 || d.validationAnim.current != 0 || d.trustDialogAnim.current != 0 {
		t.Fatalf("overlays must start at prog=0 on frame 0 (no 0-frame jump): banner=%.3f val=%.3f trust=%.3f",
			d.runBannerAnim.current, d.validationAnim.current, d.trustDialogAnim.current)
	}
	if !motionPending() {
		t.Fatal("expected a scheduled frame or timer as the overlays open")
	}
	tt.Advance(100 * time.Millisecond)
	if d.runBannerAnim.current <= 0.1 || d.validationAnim.current <= 0.1 || d.trustDialogAnim.current <= 0.1 {
		t.Fatalf("expected mid-flight progress at +100ms: banner=%.3f val=%.3f trust=%.3f",
			d.runBannerAnim.current, d.validationAnim.current, d.trustDialogAnim.current)
	}
	tt.Advance(200 * time.Millisecond)
	tt.Frame()
	if d.runBannerAnim.current != 1 || d.validationAnim.current != 1 || d.trustDialogAnim.current != 1 {
		t.Fatalf("expected overlays settled at 1.0: banner=%.3f val=%.3f trust=%.3f",
			d.runBannerAnim.current, d.validationAnim.current, d.trustDialogAnim.current)
	}
	if motionPending() {
		next, _ := tt.NextTimer()
		t.Fatalf("expected overlays settled strictly to 0 FPS after 300ms, frame=%v timers=%d next=%v banner=%t validation=%t trust=%t",
			tt.FrameRequested(), tt.Timers(), next, d.runBannerAnim.scheduled, d.validationAnim.scheduled, d.trustDialogAnim.scheduled)
	}

	// 3. Left sidebar DAG section entrance in CLI mode also starts at 0 and settles to 0 FPS.
	view.Post(func() {
		d.activeRun = nil
		d.activeRunID = ""
		d.validationErrs = nil
		d.trustDialogPkg = nil
		s.wbRx().dagTrustDialogOpen.Set(false)
		s.bumpDAG()
		s.setCLIMode(true)
	})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)
	tt.Frame()

	view.Post(func() {
		d.runs = []store.DAGRunRecord{
			{ID: "run-sb-1", WorkflowID: "wf-1", WorkflowName: "动画测试流", State: string(tern.RunRunning)},
		}
		s.bumpDAG()
	})
	tt.Frame()
	const sectionLabel = "DAG 编排运行 · 1"
	start, found := tt.Find(sectionLabel)
	if !found || !tt.FrameRequested() {
		t.Fatal("expected sidebar DAG section to mount with an entrance transition")
	}
	tt.Advance(100 * time.Millisecond)
	mid, found := tt.Find(sectionLabel)
	if !found || !tt.FrameRequested() {
		t.Fatal("expected sidebar DAG section to still be animating after 100ms")
	}
	tt.Advance(150 * time.Millisecond)
	tt.Frame()
	end, found := tt.Find(sectionLabel)
	if !found || !(start.Y > mid.Y && mid.Y > end.Y) || absF32(start.Y-end.Y-8) > 0.75 || motionPending() {
		t.Fatalf("expected sidebar DAG section to slide in from 8 px and settle at 0 FPS, got y=%.2f → %.2f → %.2f pending=%v",
			start.Y, mid.Y, end.Y, motionPending())
	}
}

func TestDAGNodeStudioEmptyAndRealDeletion(t *testing.T) {
	s := freshDesktopForTest()
	s.workbench.ternLoaded = true
	s.workbench.dagSubTab = 1 // Node Plugin Studio
	s.setWorkbenchMode(workbenchDAG)

	tt, view := newUITesterWithContext(s.view, 1440, 880)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	d := &s.workbench.dag
	if len(d.plugins) != 0 {
		t.Fatalf("fresh install Node Plugin Studio must have 0 demo plugins, got %d", len(d.plugins))
	}
	if !tt.HasText("暂无节点插件") || !tt.HasText("新建节点插件") {
		t.Fatalf("expected empty Node Plugin Studio guide card, texts=%v", tt.Texts())
	}
	if tt.HasText("人工终审与合入门禁") || tt.HasText("主管立项与契约冻结") {
		t.Fatal("fresh install Node Plugin Studio must NOT pre-load demo node plugins")
	}

	// Create a new plugin, verify it appears, then click Delete (ns-del-btn) and verify it is truly removed to 0.
	if err := tt.Click("新建节点插件"); err != nil {
		t.Fatalf("click 新建节点插件: %v", err)
	}
	tt.Frame()
	if len(d.plugins) != 1 || d.ns.loadedID == "" {
		t.Fatalf("expected 1 plugin after creation, got len=%d loadedID=%q", len(d.plugins), d.ns.loadedID)
	}
	if err := tt.Click("Delete"); err != nil {
		t.Fatalf("click Delete on node plugin: %v", err)
	}
	tt.Frame()
	if len(d.plugins) != 0 || d.ns.loadedID != "" {
		t.Fatalf("expected 0 plugins after deleting only plugin, got len=%d loadedID=%q", len(d.plugins), d.ns.loadedID)
	}
	if !tt.HasText("暂无节点插件") {
		t.Fatalf("expected empty state restored after deleting last plugin, texts=%v", tt.Texts())
	}

	// Switch to Template Canvas: create blank workflow (1 node), delete the last node -> workflow cleared with 0 nodes and 0 validation errors.
	if err := tt.Click("模板编辑器"); err != nil {
		t.Fatalf("switch to template editor: %v", err)
	}
	view.Post(s.createBlankDAGWorkflow)
	tt.Frame()
	if len(d.workflow.Nodes) != 1 {
		t.Fatalf("expected 1 starter node in blank workflow, got %d", len(d.workflow.Nodes))
	}
	view.Post(func() {
		d.selectedNodeID = d.workflow.Nodes[0].ID
		s.deleteSelectedDAGEntity()
	})
	tt.Frame()
	if len(d.workflow.Nodes) != 0 || len(d.validationErrs) != 0 || d.workflow.ID != "" {
		t.Fatalf("deleting last node should cleanly clear workflow with no validation error: id=%q nodes=%d verrs=%v",
			d.workflow.ID, len(d.workflow.Nodes), d.validationErrs)
	}
}

func TestDAGStudioNoJudgeButtonAndSubTab200msAnimation(t *testing.T) {
	s := freshDesktopForTest()
	s.workbench.cliMode = true
	s.workbench.ternLoaded = true
	s.setWorkbenchMode(workbenchDAG)

	const windowWidth = 1280
	tt := ui.NewTester(s.view, windowWidth, 880)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	// Settle initial mount.
	tt.Frame()
	tt.Advance(350 * time.Millisecond)
	tt.Frame()

	// Judge demo button and redundant controls must be completely gone.
	for _, forbidden := range []string{"试跑门禁", "Test Gate", "运行 DAG", "去模板画布组装 →"} {
		if tt.HasText(forbidden) {
			t.Fatalf("DAG Studio must NOT render %q, texts=%v", forbidden, tt.Texts())
		}
	}
	for _, required := range []string{"返回终端", "模板编辑器", "节点编辑器", "启动编排"} {
		if !tt.HasText(required) {
			t.Fatalf("DAG Studio missing expected control %q, texts=%v", required, tt.Texts())
		}
	}

	d := &s.workbench.dag

	// 1. Click 节点编辑器: thumb & subTabAnim must start at 0 on frame 0 (no 0-frame jump), animate mid-flight at +100ms, settle to 0 FPS by +280ms.
	if err := tt.Click("节点编辑器"); err != nil {
		t.Fatalf("click 节点编辑器: %v", err)
	}
	if s.workbench.dagSubTab != 1 {
		t.Fatalf("expected dagSubTab=1, got %d", s.workbench.dagSubTab)
	}
	if tt.HasText("试跑门禁") || tt.HasText("去模板画布组装 →") {
		t.Fatalf("Node Editor topbar must stay clean, texts=%v", tt.Texts())
	}
	if d.lastSubTabThumbPos > 0.05 {
		t.Fatalf("subtab thumb must start at ~0 on frame 0 (no 0-frame jump), got %.3f", d.lastSubTabThumbPos)
	}
	if !d.subTabAnim.active || !tt.FrameRequested() {
		t.Fatalf("expected active 200ms subtab animation after clicking 节点编辑器, active=%v pending=%v", d.subTabAnim.active, tt.FrameRequested())
	}
	tt.Advance(100 * time.Millisecond)
	if d.lastSubTabThumbPos <= 0.15 || d.lastSubTabThumbPos >= 0.98 {
		t.Fatalf("expected subtab thumb mid-flight at +100ms, got %.3f", d.lastSubTabThumbPos)
	}
	if !tt.FrameRequested() {
		t.Fatal("expected FramePending() == true mid-flight at +100ms")
	}
	tt.Advance(180 * time.Millisecond)
	tt.Frame()
	if d.lastSubTabThumbPos < 0.99 || d.subTabAnim.active || tt.FrameRequested() {
		t.Fatalf("expected subtab switch settled at 1.0 and 0 FPS, thumb=%.3f animActive=%v pending=%v",
			d.lastSubTabThumbPos, d.subTabAnim.active, tt.FrameRequested())
	}

	// 2. Click 模板编辑器 back: thumb animates 1 -> 0 smoothly and settles to 0 FPS.
	if err := tt.Click("模板编辑器"); err != nil {
		t.Fatalf("click 模板编辑器: %v", err)
	}
	if s.workbench.dagSubTab != 0 {
		t.Fatalf("expected dagSubTab=0, got %d", s.workbench.dagSubTab)
	}
	if d.lastSubTabThumbPos < 0.95 || !tt.FrameRequested() {
		t.Fatalf("expected reverse subtab thumb starting near 1.0 with pending frame, thumb=%.3f pending=%v",
			d.lastSubTabThumbPos, tt.FrameRequested())
	}
	tt.Advance(100 * time.Millisecond)
	if d.lastSubTabThumbPos <= 0.02 || d.lastSubTabThumbPos >= 0.85 {
		t.Fatalf("expected reverse subtab thumb mid-flight at +100ms, got %.3f", d.lastSubTabThumbPos)
	}
	tt.Advance(180 * time.Millisecond)
	tt.Frame()
	if d.lastSubTabThumbPos > 0.01 || tt.FrameRequested() {
		t.Fatalf("expected reverse subtab settled at 0 and 0 FPS, thumb=%.3f pending=%v",
			d.lastSubTabThumbPos, tt.FrameRequested())
	}

	// 3. Click DSL and back to 画布: thumb seeds from previous position across mount swap (no 0-frame jump) and settles to 0 FPS.
	if err := tt.Click("DSL"); err != nil {
		t.Fatalf("click DSL: %v", err)
	}
	if !d.dslMode || d.lastDSLThumbPos > 0.05 || !d.dslViewAnim.active || !tt.FrameRequested() {
		t.Fatalf("expected DSL switch to start smoothly from 0 on frame 0, dsl=%v thumb=%.3f anim=%v pending=%v",
			d.dslMode, d.lastDSLThumbPos, d.dslViewAnim.active, tt.FrameRequested())
	}
	tt.Advance(100 * time.Millisecond)
	if d.lastDSLThumbPos <= 0.15 || d.lastDSLThumbPos >= 0.98 {
		t.Fatalf("expected DSL thumb mid-flight at +100ms, got %.3f", d.lastDSLThumbPos)
	}
	tt.Advance(180 * time.Millisecond)
	tt.Frame()
	if d.lastDSLThumbPos < 0.99 || tt.FrameRequested() {
		t.Fatalf("expected DSL switch settled at 1.0 and 0 FPS, thumb=%.3f pending=%v", d.lastDSLThumbPos, tt.FrameRequested())
	}

	if err := tt.Click("画布"); err != nil {
		t.Fatalf("click 画布: %v", err)
	}
	if d.dslMode || d.lastDSLThumbPos < 0.95 || !tt.FrameRequested() {
		t.Fatalf("expected return to Canvas to start smoothly from 1.0, dsl=%v thumb=%.3f pending=%v",
			d.dslMode, d.lastDSLThumbPos, tt.FrameRequested())
	}
	tt.Advance(280 * time.Millisecond)
	tt.Frame()
	if d.lastDSLThumbPos > 0.01 || tt.FrameRequested() {
		t.Fatalf("expected Canvas return settled at 0 and 0 FPS, thumb=%.3f pending=%v", d.lastDSLThumbPos, tt.FrameRequested())
	}

	// The remaining launch action must fit and surface errors at the old toolbar regression width.
	launch, found := tt.Find("启动编排")
	if !found || launch.W <= 0 || launch.X < 0 || launch.X+launch.W > windowWidth {
		t.Fatalf("expected launch action inside the %dpx window, got %+v", windowWidth, launch)
	}
	if err := tt.Click("启动编排"); err != nil {
		t.Fatalf("click launch action: %v", err)
	}
	tt.Frame()
	message, found := tt.Find("请先新建或选择一个 DAG 工作流")
	if !found || s.topToast.phase == topToastIdle || message.Y > 90 {
		t.Fatalf("expected empty-workflow error in the unified top toast, texts=%v", tt.Texts())
	}
}

func TestDAGStudioLowResolutionZeroHorizontalOverflow(t *testing.T) {
	assertInBounds := func(t *testing.T, tt *ui.Tester, winW int, contextLabel string, targets ...string) {
		t.Helper()
		for _, lbl := range targets {
			r, ok := tt.Find(lbl)
			if !ok {
				t.Fatalf("[%s] missing expected element %q (texts=%v)", contextLabel, lbl, tt.Texts())
			}
			if r.W <= 0 || r.X < -0.5 || r.X+r.W > float32(winW)+0.5 {
				t.Fatalf("[%s] element %q overflowed viewport [0, %d]: rect=%+v", contextLabel, lbl, winW, r)
			}
		}
	}

	cases := []struct {
		name          string
		winW, winH    int
		sidebarHidden bool
	}{
		{"min_740x560_default", 740, 560, false},
		{"min_740x560_sidebar_hidden", 740, 560, true},
		{"narrow_960x680_sidebar_open", 960, 680, false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := freshDesktopForTest()
			s.prefs.SidebarHidden = tc.sidebarHidden
			s.workbench.cliMode = true
			s.workbench.ternLoaded = true
			s.setWorkbenchMode(workbenchDAG)

			tt, view := newUITesterWithContext(s.view, float32(tc.winW), float32(tc.winH))
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			tt.Frame()

			// 1. Template Editor empty state
			assertInBounds(t, tt, tc.winW, "template-empty",
				"返回终端", "模板编辑器", "节点编辑器", "启动编排", "暂无编排工作流", "新建空白工作流", "添加节点",
			)

			// 2. Template Editor with workflow + Inspector open
			d := &s.workbench.dag
			view.Post(func() {
				s.createBlankDAGWorkflow()
				d.selectedNodeID = d.workflow.Nodes[0].ID
				s.bumpDAG()
			})
			tt.Frame()
			tt.Frame()
			assertInBounds(t, tt, tc.winW, "template-inspector",
				"返回终端", "启动编排", "保存", "节点实例配置",
			)
			if d.lastCanvasRect.W <= 0 || d.lastCanvasRect.X < -0.5 || d.lastCanvasRect.X+d.lastCanvasRect.W > float32(tc.winW)+0.5 {
				t.Fatalf("[template-inspector] canvas rect overflowed [0, %d]: %+v", tc.winW, d.lastCanvasRect)
			}

			// 3. Node Editor empty state (regression for right-edge ns-empty-host overflow)
			view.Post(func() {
				s.workbench.dagSubTab = 1
				s.wbRx().dagSubTab.Set(1)
				s.bumpDAG()
			})
			tt.Frame()
			tt.Frame()
			assertInBounds(t, tt, tc.winW, "nodes-empty",
				"返回终端", "节点插件库", "暂无节点插件", "新建节点插件", "+ AI Agent 节点", "+ 人工审批门禁",
			)

			// 4. Node Editor with active plugin in compact 2-pane mode
			view.Post(s.createNewNodePlugin)
			tt.Frame()
			tt.Frame()
			assertInBounds(t, tt, tc.winW, "nodes-active",
				"节点插件库", "参数配置", "脚本源码", "保存节点", "Delete",
			)
		})
	}
}
