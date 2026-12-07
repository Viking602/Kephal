package ui

import (
	"fmt"
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/store"
	"kephal/internal/tern"
	"kephal/internal/ui/kubai"
)

// sidebarDAGTree arranges DAG runs for the sidebar: runs nest under the session
// (terminal tab or desktop thread) that started them, finished ones in a collapsed
// per-session history; runs without a visible caller are grouped together, with a
// global history for the finished ones. A run started from inside another run's
// node nests under that parent run. Node terminals ("DAG实时 · <node> (<run-id>)")
// nest under their run instead of appearing as top-level terminal sessions.
type sidebarDAGTree struct {
	topTabs  []app.TernTab
	byCaller map[string][]store.DAGRunRecord
	// historyByCaller holds finished runs whose caller is shown.
	historyByCaller map[string][]store.DAGRunRecord
	orphans         []store.DAGRunRecord
	// history holds finished runs whose caller is not shown.
	history  []store.DAGRunRecord
	nodeTabs map[string][]app.TernTab
	// children holds nested runs by parent run ID, in run-list order.
	children map[string][]store.DAGRunRecord
	// finished counts every finished run in the tree, nested ones included.
	finished int
}

// subtree flattens runs with their nested child runs, in render order.
func (t sidebarDAGTree) subtree(runs []store.DAGRunRecord) []store.DAGRunRecord {
	out := make([]store.DAGRunRecord, 0, len(runs))
	var walk func([]store.DAGRunRecord)
	walk = func(rs []store.DAGRunRecord) {
		for _, r := range rs {
			out = append(out, r)
			walk(t.children[r.ID])
		}
	}
	walk(runs)
	return out
}

// sidebarDAGTabHistoryKey is the expand-state key of a caller's 「历史」 subgroup.
func sidebarDAGTabHistoryKey(callerKey string) string { return "hist:" + callerKey }

const (
	sidebarDAGOrphansKey = "orphans"
	sidebarDAGHistoryKey = "history"
)

// dagRunCallerKey identifies the session that started a run: "cli:<blockID>" for a
// terminal tab or "thread:<threadID>" for a Kephal session. CallerPaneID is the
// caller's KEPHAL_PANE_ID (<session>:<pane>, where session is "cli:<blockID>" or
// "thread:<threadID>"); CallerThreadID comes from the run's caller.json.
func dagRunCallerKey(r store.DAGRunRecord) string {
	pane := strings.TrimSpace(r.CallerPaneID)
	for _, kind := range []string{"cli", "thread"} {
		rest, ok := strings.CutPrefix(pane, kind+":")
		if !ok {
			continue
		}
		if i := strings.LastIndexByte(rest, ':'); i > 0 {
			rest = rest[:i]
		}
		if rest = strings.TrimSpace(rest); rest != "" {
			return kind + ":" + rest
		}
	}
	if tid := strings.TrimSpace(r.CallerThreadID); tid != "" {
		return "thread:" + tid
	}
	return ""
}

// dagRunIDFromTabTitle extracts the run ID from a DAG node terminal title such as
// "DAG实时 · 读日志 (dag-bca2c62e)" or "Pi接管 · 读日志 (dag-bca2c62e)".
func dagRunIDFromTabTitle(title string) string {
	title = strings.TrimSpace(title)
	if !strings.HasSuffix(title, ")") {
		return ""
	}
	i := strings.LastIndexByte(title, '(')
	if i < 0 {
		return ""
	}
	return strings.TrimSpace(title[i+1 : len(title)-1])
}

func isDAGRunFinishedState(state string) bool {
	return tern.DAGRunExecState(strings.TrimSpace(state)).IsTerminal()
}

// dagRunMatchesSidebarFilter applies the sidebar project filter to a run.
func (s *desktop) dagRunMatchesSidebarFilter(r store.DAGRunRecord) bool {
	ids := s.activeFilterProjectIDs()
	if len(ids) == 0 {
		return true
	}
	if r.ProjectID != "" && slices.Contains(ids, r.ProjectID) {
		return true
	}
	return slices.Contains(ids, s.projectIDForPath(r.Cwd))
}

// buildSidebarDAGTree splits tabs into top-level sessions and run node terminals and
// places every run. showTab filters top-level tabs; callerShown reports whether a
// caller key is rendered elsewhere in the list (otherwise its runs become orphans).
func (s *desktop) buildSidebarDAGTree(runs []store.DAGRunRecord, tabs []app.TernTab, showTab func(app.TernTab) bool, callerShown func(string) bool) sidebarDAGTree {
	tree := sidebarDAGTree{
		byCaller:        make(map[string][]store.DAGRunRecord),
		historyByCaller: make(map[string][]store.DAGRunRecord),
		nodeTabs:        make(map[string][]app.TernTab),
		children:        make(map[string][]store.DAGRunRecord),
	}
	known := make(map[string]bool, len(runs))
	byID := make(map[string]store.DAGRunRecord, len(runs))
	for _, r := range runs {
		known[r.ID] = true
		byID[r.ID] = r
	}
	for _, tb := range tabs {
		if id := dagRunIDFromTabTitle(tb.Title); id != "" && known[id] {
			tree.nodeTabs[id] = append(tree.nodeTabs[id], tb)
			continue
		}
		if showTab == nil || showTab(tb) {
			tree.topTabs = append(tree.topTabs, tb)
		}
	}
	shown := callerShown
	if shown == nil {
		top := make(map[string]bool, len(tree.topTabs))
		for _, tb := range tree.topTabs {
			top["cli:"+tb.BlockID] = true
		}
		shown = func(key string) bool { return top[key] }
	}

	// A run nests under its parent run when the parent is listed, unless the run
	// is live and the parent finished (a live run never hides in a history).
	parentOf := func(r store.DAGRunRecord) (string, bool) {
		pid := strings.TrimSpace(r.ParentRunID)
		parent, ok := byID[pid]
		if pid == "" || pid == r.ID || !ok {
			return "", false
		}
		if !isDAGRunFinishedState(r.State) && isDAGRunFinishedState(parent.State) {
			return "", false
		}
		return pid, true
	}
	nestedIn := make(map[string]string)
	for _, r := range runs {
		pid, ok := parentOf(r)
		// Corrupt parent links that loop back leave the run at top level.
		for cur, steps := pid, 0; ok && cur != ""; steps++ {
			if cur == r.ID || steps > len(runs) {
				ok = false
				break
			}
			cur, _ = parentOf(byID[cur])
		}
		if ok {
			nestedIn[r.ID] = pid
		}
	}

	placed := make(map[string]bool, len(runs))
	place := func(r store.DAGRunRecord) {
		key := dagRunCallerKey(r)
		finished := isDAGRunFinishedState(r.State)
		switch {
		case key != "" && shown(key) && finished:
			tree.historyByCaller[key] = append(tree.historyByCaller[key], r)
		case key != "" && shown(key):
			tree.byCaller[key] = append(tree.byCaller[key], r)
		case !s.dagRunMatchesSidebarFilter(r):
			return
		case finished:
			tree.history = append(tree.history, r)
		default:
			tree.orphans = append(tree.orphans, r)
		}
		placed[r.ID] = true
	}
	for _, r := range runs {
		if _, nested := nestedIn[r.ID]; !nested {
			place(r)
		}
	}
	// A nested run whose parent ended up hidden (project filter) is placed on its
	// own; repeat until stable since that can uncover deeper runs.
	visible := func(id string) bool {
		for steps := 0; steps <= len(runs); steps++ {
			pid, nested := nestedIn[id]
			if !nested {
				return placed[id]
			}
			id = pid
		}
		return false
	}
	for changed := true; changed; {
		changed = false
		for _, r := range runs {
			if pid, nested := nestedIn[r.ID]; nested && !visible(pid) {
				delete(nestedIn, r.ID)
				place(r)
				changed = true
			}
		}
	}
	for _, r := range runs {
		if pid, nested := nestedIn[r.ID]; nested {
			tree.children[pid] = append(tree.children[pid], r)
		}
		if isDAGRunFinishedState(r.State) && visible(r.ID) {
			tree.finished++
		}
	}
	return tree
}

// terminalSidebarDAGTree builds the tree for the terminal sidebar.
func (s *desktop) terminalSidebarDAGTree() sidebarDAGTree {
	return s.buildSidebarDAGTree(s.workbench.dag.runs, s.workbench.ternStatus.Tabs, s.cliTabMatchesSidebarFilter, nil)
}

// desktopSidebarDAGTree builds the tree for the session sidebar, where runs nest
// under the Kephal thread that started them.
func (s *desktop) desktopSidebarDAGTree() sidebarDAGTree {
	return s.buildSidebarDAGTree(s.workbench.dag.runs, s.workbench.ternStatus.Tabs, nil, func(key string) bool {
		return strings.HasPrefix(key, "thread:")
	})
}

func (s *desktop) sidebarDAGExpanded(key string) bool {
	return s.workbench.dag.sidebarExpanded[key]
}

func (s *desktop) toggleSidebarDAGExpanded(key string) {
	d := &s.workbench.dag
	if d.sidebarExpanded == nil {
		d.sidebarExpanded = make(map[string]bool)
	}
	d.sidebarExpanded[key] = !d.sidebarExpanded[key]
}

// visibleTabs lists every terminal row the sidebar renders this frame, top-level and
// nested, so the selection glide can track nested node terminals too.
func (t sidebarDAGTree) visibleTabs(s *desktop) []app.TernTab {
	out := slices.Clone(t.topTabs)
	add := func(runs []store.DAGRunRecord) {
		for _, r := range t.subtree(runs) {
			out = append(out, t.nodeTabs[r.ID]...)
		}
	}
	for key, runs := range t.byCaller {
		if s.sidebarDAGExpanded("grp:" + key) {
			add(runs)
		}
	}
	for key, runs := range t.historyByCaller {
		if s.sidebarDAGExpanded("grp:"+key) && s.sidebarDAGExpanded(sidebarDAGTabHistoryKey(key)) {
			add(runs)
		}
	}
	if !s.workbench.dag.dagSidebarHidden {
		if s.sidebarDAGExpanded(sidebarDAGOrphansKey) {
			add(t.orphans)
		}
		if s.sidebarDAGExpanded(sidebarDAGHistoryKey) {
			add(t.history)
		}
	}
	return out
}

// sidebarDAGRunBadge summarizes live runs for a collapsed group: status dot + count.
func sidebarDAGRunBadge(c *ui.Context, p palette, key string, runs []store.DAGRunRecord) {
	if len(runs) == 0 {
		return
	}
	running, waiting := 0, 0
	for _, r := range runs {
		switch tern.DAGRunExecState(strings.TrimSpace(r.State)) {
		case tern.RunRunning:
			running++
		case tern.RunWaitingHuman:
			waiting++
		}
	}
	dotCol := dagRunStateColor(runs[0].State, p)
	switch {
	case waiting > 0:
		dotCol = p.Warning
	case running > 0:
		dotCol = p.Accent
	}
	n := running + waiting
	if n == 0 {
		n = len(runs)
	}
	ui.Row(c.Key(key+"-badge")).Height(16).Padding(0, 6).Gap(4).Radius(8).AlignItems(ui.Center).Shrink(0).
		Background(dotCol.Alpha(0.14)).Children(func() {
		ui.Box(c).Size(5, 5).Radius(2.5).Background(dotCol).Shrink(0)
		ui.Text(c, fmt.Sprint(n)).FontSize(10).FontWeight(600).FontFeatures("tnum").TextColor(dotCol).SingleLine()
	})
}

// sidebarDAGDisclosure renders a collapsible group header row (chevron + label + badge).
func (s *desktop) sidebarDAGDisclosure(c *ui.Context, p palette, key, label string, open bool, indent float32, rowTr ui.ElementTransition, trailing func()) ui.Element {
	btn := ui.ButtonBase(c.Key("sb-dag-disc-"+key)).Label(label).
		FillWidth().Height(26).Padding(0, 6, 0, 8+indent).Gap(6).Radius(radiusControl).AlignItems(ui.Center).
		Cursor(ui.CursorPointer).Transition(rowTr)
	fg := p.TextSubtle
	if btn.Hovered() {
		btn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
		fg = p.Text
	} else {
		btn.Background(ui.Transparent).Border(1, ui.Transparent)
	}
	btn.Children(func() {
		chev := kubai.ChevronRight()
		if open {
			chev = kubai.ChevronDown()
		}
		ui.Icon(c, chev).FontSize(11).TextColor(fg).Shrink(0)
		ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.IconMuted).Shrink(0)
		ui.Text(c, label).FontSize(10.5).FontWeight(600).FontFeatures("tnum").TextColor(fg).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
		if trailing != nil {
			trailing()
		}
	}).OnClick(func() { s.toggleSidebarDAGExpanded(key) })
	return btn
}

// sidebarDAGRunList renders run rows with their node terminals and nested child
// runs beneath.
func (s *desktop) sidebarDAGRunList(c *ui.Context, p palette, zh bool, rowTr ui.ElementTransition, tree sidebarDAGTree, runs []store.DAGRunRecord, indent float32, interactive bool) {
	for _, r := range runs {
		s.sidebarDAGRunRow(c, p, zh, r, rowTr, indent, tree.finished, interactive)
		for _, nt := range tree.nodeTabs[r.ID] {
			s.sidebarCLITabRow(c, p, nt, zh, rowTr, indent+14)
		}
		if kids := tree.children[r.ID]; len(kids) > 0 {
			s.sidebarDAGRunList(c, p, zh, rowTr, tree, kids, indent+14, interactive)
		}
	}
}

// sidebarDAGClearHistoryButton is the trash button on a history header: it deletes
// exactly the finished runs that history lists (nested ones included).
func (s *desktop) sidebarDAGClearHistoryButton(c *ui.Context, p palette, zh bool, key string, motionTr ui.ElementTransition, runs []store.DAGRunRecord, enabled bool) {
	tip := "Clear history"
	if zh {
		tip = "清除历史"
	}
	clrBtn := ui.ButtonBase(c.Key(key)).Label(tip).
		Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(motionTr)
	clrFg := p.TextSubtle.Alpha(0.75)
	if clrBtn.Hovered() {
		clrBtn.Background(p.SidebarRowHover)
		clrFg = p.Text
	}
	clrBtn.Children(func() {
		ui.Icon(c, kubai.Trash2()).FontSize(10.5).TextColor(clrFg)
	}).OnClick(func() {
		if enabled {
			s.clearSidebarDAGHistory(runs)
		}
	})
	overlay.Tooltip(c, clrBtn, tip, overlay.TooltipProps{})
}

// sidebarDAGCallerGroup renders the runs a session started as a collapsible child of
// that session's row (collapsed by default, with a running-count badge). Its finished
// runs sit in a collapsed 「历史」 subgroup at the end of the group.
func (s *desktop) sidebarDAGCallerGroup(c *ui.Context, p palette, zh bool, rowTr ui.ElementTransition, tree sidebarDAGTree, callerKey string, indent float32) {
	runs := tree.subtree(tree.byCaller[callerKey])
	history := tree.subtree(tree.historyByCaller[callerKey])
	if len(runs) == 0 && len(history) == 0 {
		return
	}
	key := "grp:" + callerKey
	open := s.sidebarDAGExpanded(key)
	s.sidebarDAGDisclosure(c, p, key, fmt.Sprintf("%s · %d", s.tr("DAG runs"), len(runs)), open, indent, rowTr, func() {
		sidebarDAGRunBadge(c, p, "sb-dag-"+key, runs)
	})
	if !open {
		return
	}
	s.sidebarDAGRunList(c, p, zh, rowTr, tree, tree.byCaller[callerKey], indent+10, true)
	if len(history) == 0 {
		return
	}
	histKey := sidebarDAGTabHistoryKey(callerKey)
	histOpen := s.sidebarDAGExpanded(histKey)
	histLbl := "History"
	if zh {
		histLbl = "历史"
	}
	motionTr := uiMotionTransition(p, s.reduceMotion(c))
	s.sidebarDAGDisclosure(c, p, histKey, fmt.Sprintf("%s · %d", histLbl, len(history)), histOpen, indent+10, rowTr, func() {
		s.sidebarDAGClearHistoryButton(c, p, zh, "sb-dag-clear-"+histKey, motionTr, history, true)
	})
	if histOpen {
		s.sidebarDAGRunList(c, p, zh, rowTr, tree, tree.historyByCaller[callerKey], indent+20, true)
	}
}

// renderSidebarDAGSections renders the orphan-run group and the DAG history below
// the terminal sessions. Both start collapsed.
func (s *desktop) renderSidebarDAGSections(c *ui.Context, p palette, zh bool, rowTr ui.ElementTransition, tree sidebarDAGTree) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	motionTr := uiMotionTransition(p, reduceMotion)

	wantOpen := (len(tree.orphans) > 0 || len(tree.history) > 0) && !d.dagSidebarHidden
	if wantOpen {
		d.lastSidebarRuns = slices.Clone(tree.orphans)
		d.lastSidebarHistory = slices.Clone(tree.history)
	}
	secProg, secVis := d.dagSidebarSectionAnim.eval(
		c,
		wantOpen,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !secVis {
		return
	}
	orphans, history := tree.orphans, tree.history
	if !wantOpen {
		orphans, history = d.lastSidebarRuns, d.lastSidebarHistory
	}
	if len(orphans) == 0 && len(history) == 0 {
		return
	}

	hideTip := "Close DAG runs section"
	clearFinLbl := "Clear finished runs"
	hideLbl := "Hide DAG section"
	if zh {
		hideTip = "关闭 DAG 运行栏"
		clearFinLbl = "清除已结束运行"
		hideLbl = "隐藏 DAG 运行栏"
	}
	headerMenu := func(target ui.Element) {
		if !wantOpen {
			return
		}
		items := func() []overlay.MenuItem {
			return []overlay.MenuItem{
				{Key: "clear_finished", Label: clearFinLbl, Icon: kubai.Trash2(), Disabled: tree.finished == 0},
				{Key: "hide_section", Label: hideLbl, Icon: kubai.X()},
			}
		}
		switch liquidContextMenu(c, target, items, p, s.themeWave.active) {
		case "clear_finished":
			s.clearFinishedSidebarDAGRuns()
		case "hide_section":
			d.dagSidebarHidden = true
		}
	}

	secCol := ui.Column(c.Key("sb-cli-dag-section")).FillWidth().Padding(6, 0, 0, 0).Gap(2)
	if secProg < 0.999 {
		secCol.Opacity(secProg).Translate(0, (1-secProg)*8)
	}
	secCol.Children(func() {
		if len(orphans) > 0 {
			open := s.sidebarDAGExpanded(sidebarDAGOrphansKey)
			listed := tree.subtree(orphans)
			hdr := s.sidebarDAGDisclosure(c, p, sidebarDAGOrphansKey, fmt.Sprintf("%s · %d", s.tr("DAG runs"), len(listed)), open, 0, rowTr, func() {
				sidebarDAGRunBadge(c, p, "sb-dag-orphans", listed)
				hideBtn := ui.ButtonBase(c.Key("sb-cli-dag-hide-btn")).Label(hideTip).
					Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(motionTr)
				hideFg := p.TextSubtle.Alpha(0.75)
				if hideBtn.Hovered() {
					hideBtn.Background(p.DangerSurface)
					hideFg = p.Danger
				}
				hideBtn.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(11).TextColor(hideFg)
				}).OnClick(func() {
					if wantOpen {
						d.dagSidebarHidden = true
					}
				})
				overlay.Tooltip(c, hideBtn, hideTip, overlay.TooltipProps{})
			})
			headerMenu(hdr)
			if open {
				s.sidebarDAGRunList(c, p, zh, rowTr, tree, orphans, 10, wantOpen)
			}
		}
		if len(history) > 0 {
			open := s.sidebarDAGExpanded(sidebarDAGHistoryKey)
			listed := tree.subtree(history)
			hdr := s.sidebarDAGDisclosure(c, p, sidebarDAGHistoryKey, fmt.Sprintf("%s · %d", s.tr("DAG history"), len(listed)), open, 0, rowTr, func() {
				s.sidebarDAGClearHistoryButton(c, p, zh, "sb-cli-dag-clear-fin", motionTr, listed, wantOpen)
			})
			headerMenu(hdr)
			if open {
				s.sidebarDAGRunList(c, p, zh, rowTr, tree, history, 10, wantOpen)
			}
		}
	})
}

// sidebarCLITabRow renders one terminal session row; indent > 0 nests it (DAG node terminals).
func (s *desktop) sidebarCLITabRow(c *ui.Context, p palette, tb app.TernTab, zh bool, rowTr ui.ElementTransition, indent float32) {
	tabTitle := s.cliTabDisplayTitle(tb)
	selected := tb.BlockID == s.workbench.activeBlockID && s.workbench.mode == workbenchCLI && !s.workbench.composingCLI
	actionClicked := false

	mainBtn := ui.ButtonBase(c.Key("sb-tern-sel-"+tb.BlockID)).Label(tabTitle).
		FillWidth().Padding(7, 8, 7, 11+indent).Gap(8).Radius(radiusControl).AlignItems(ui.Center).
		Cursor(ui.CursorPointer).Transition(rowTr)
	if bounds := mainBtn.LayoutBounds(); bounds.H > 10 {
		if s.workbench.cliTabRects == nil {
			s.workbench.cliTabRects = make(map[string]ui.Rect)
		}
		s.workbench.cliTabRects[tb.BlockID] = bounds
	}
	hov := mainBtn.Hovered()
	switch {
	case selected && s.workbench.cliGlideActive:
		mainBtn.Background(ui.Transparent).Border(1, ui.Transparent)
	case selected:
		mainBtn.Background(p.SidebarRowSelected).Border(1, p.AccentFill.Alpha(0.32))
	case hov:
		mainBtn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
	default:
		mainBtn.Background(ui.Transparent).Border(1, ui.Transparent)
	}
	mainBtn.Draw(func(_ *ui.Painter, r ui.Rect) {
		if s.workbench.cliTabRects == nil {
			s.workbench.cliTabRects = make(map[string]ui.Rect)
		}
		s.workbench.cliTabRects[tb.BlockID] = r
	})
	mainBtn.Children(func() {
		tabStatus, _ := s.cliTabProgramStatus(tb)
		dotCol := p.TextSubtle.Alpha(0.55)
		if tabStatus != nil {
			dotCol = resolveProgramStatusVisual(p, *tabStatus).dot
		} else if tb.Live {
			dotCol = p.Success
		}
		ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
		if tb.AgentKind != "shell" {
			runtimeLogo(c, cliLogoID(tb.AgentKind), 13.5)
		} else {
			icCol := p.IconMuted
			if selected {
				icCol = p.Text
			}
			ui.Icon(c, kubai.Terminal()).FontSize(13.5).TextColor(icCol).Shrink(0)
		}
		ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
			wt := 520
			if selected {
				wt = 600
			}
			ui.Text(c, tabTitle).FontSize(12.5).FontWeight(wt).TextColor(p.Text).SingleLine().Ellipsis("…")
			if tabStatus != nil {
				vis := resolveProgramStatusVisual(p, *tabStatus)
				ui.Text(c, programStatusHeadline(*tabStatus, zh)).FontSize(10.5).FontWeight(560).
					FontFeatures("tnum").TextColor(vis.fg).SingleLine().Ellipsis("…")
			} else {
				parts := make([]string, 0, 3)
				if dir := cliShortDirName(tb.Cwd); dir != "" {
					parts = append(parts, dir)
				}
				if sh := strings.TrimSpace(tb.ShellLabel); sh != "" {
					parts = append(parts, sh)
				}
				if sb := strings.TrimSpace(tb.Sandbox); sb != "" {
					parts = append(parts, domain.SandboxBackendLabel(sb))
				}
				if s.workbench.cliPTYs != nil {
					if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
						if n := pv.term.paneCount(); n > 1 {
							if zh {
								parts = append(parts, fmt.Sprintf("%d 窗格", n))
							} else {
								parts = append(parts, fmt.Sprintf("%d panes", n))
							}
						}
					}
				}
				if len(parts) > 0 {
					ui.Text(c, strings.Join(parts, " · ")).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
				}
			}
		})
		if hov || selected {
			clsTip := "Close terminal"
			if zh {
				clsTip = "关闭终端"
			}
			clsBtn := ui.ButtonBase(c.Key("sb-tern-close-"+tb.BlockID)).Label(clsTip).
				Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
			clsFg := p.TextSubtle
			if clsBtn.Hovered() {
				clsBtn.Background(p.DangerSurface)
				clsFg = p.Danger
			}
			clsBtn.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(clsFg)
			})
			if clsBtn.Clicked() {
				actionClicked = true
				s.closeTernTab(tb.BlockID)
			}
		}
	})
	if mainBtn.Clicked() && !actionClicked {
		s.workbench.composingCLI = false
		s.setCLIMode(true)
		s.selectTernTab(tb)
	}
	s.ternTabContextMenu(c, p, mainBtn, tb)
}

// sidebarDAGRunRow renders one DAG run with its open/close actions and context menu.
func (s *desktop) sidebarDAGRunRow(c *ui.Context, p palette, zh bool, r store.DAGRunRecord, rowTr ui.ElementTransition, indent float32, finishedCount int, interactive bool) {
	d := &s.workbench.dag
	motionTr := uiMotionTransition(p, s.reduceMotion(c))
	clearFinLbl := "Clear finished runs"
	hideLbl := "Hide DAG section"
	if zh {
		clearFinLbl = "清除已结束运行"
		hideLbl = "隐藏 DAG 运行栏"
	}
	activeRun := isDAGRunActiveState(r.State)
	dotCol := dagRunStateColor(r.State, p)
	title := firstNonEmptyUI(r.WorkflowName, r.WorkflowID, r.ID)
	actionClicked := false

	rowBtn := ui.ButtonBase(c.Key("sb-cli-dag-run-"+r.ID)).Label(title).
		FillWidth().Padding(6, 6, 6, 10+indent).Gap(6).Radius(radiusControl).AlignItems(ui.Center).
		Cursor(ui.CursorPointer).Transition(rowTr)
	hov := rowBtn.Hovered()
	if hov {
		rowBtn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
	} else {
		rowBtn.Background(ui.Transparent).Border(1, ui.Transparent)
	}
	rowBtn.Children(func() {
		ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
		ui.Icon(c, kubai.Terminal()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
		ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
			ui.Text(c, title).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
			ui.Text(c, fmt.Sprintf("%s · %s", r.ID, r.State)).Font(p.CodeFont).FontSize(9.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
		})
		if hov {
			dagTip := "Open in DAG"
			if zh {
				dagTip = "查看 DAG 画布"
			}
			dagBtn := ui.ButtonBase(c.Key("sb-cli-dag-open-"+r.ID)).Label(dagTip).
				Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(motionTr)
			if dagBtn.Hovered() {
				dagBtn.Background(p.AccentSurface)
			}
			dagBtn.Children(func() {
				ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.Accent)
			})
			if dagBtn.Clicked() {
				actionClicked = true
				if interactive {
					s.workbench.dag.activeRunID = r.ID
					s.loadDAGRunSnapshot(r.ID, true)
					s.setWorkbenchMode(workbenchDAG)
				}
			}
		}
		clsTip := "Close & remove run"
		if zh {
			clsTip = "关闭并移除"
		}
		clsBtn := ui.ButtonBase(c.Key("sb-cli-dag-close-"+r.ID)).Label(clsTip).
			Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(motionTr)
		clsFg := p.TextSubtle.Alpha(0.55)
		if hov {
			clsFg = p.TextSubtle
		}
		if clsBtn.Hovered() {
			clsBtn.Background(p.DangerSurface)
			clsFg = p.Danger
		}
		clsBtn.Children(func() {
			ui.Icon(c, kubai.X()).FontSize(11).TextColor(clsFg)
		})
		if clsBtn.Clicked() {
			actionClicked = true
			if interactive {
				s.closeSidebarDAGRun(r.ID)
			}
		}
	})
	if rowBtn.Clicked() && !actionClicked && interactive {
		s.openDAGNodeInTerminal(r.ID, "", 0, "logs")
	}
	if interactive {
		rowItems := func() []overlay.MenuItem {
			openCanvasLbl := "View DAG Canvas"
			openLogsLbl := "Open Logs in Terminal"
			cancelLbl := "Cancel Run"
			closeRunLbl := "Close & Remove Run"
			if zh {
				openCanvasLbl = "查看 DAG 画布"
				openLogsLbl = "在终端打开日志"
				cancelLbl = "取消运行"
				closeRunLbl = "关闭并移除此记录"
			}
			items := []overlay.MenuItem{
				{Key: "canvas", Label: openCanvasLbl, Icon: kubai.GitBranch()},
				{Key: "logs", Label: openLogsLbl, Icon: kubai.Terminal()},
			}
			if activeRun {
				items = append(items, overlay.MenuItem{Key: "cancel", Label: cancelLbl, Icon: kubai.Square(), Danger: true})
			}
			items = append(items,
				overlay.MenuItem{Divider: true},
				overlay.MenuItem{Key: "close", Label: closeRunLbl, Icon: kubai.X(), Danger: true},
				overlay.MenuItem{Key: "clear_finished", Label: clearFinLbl, Icon: kubai.Trash2(), Disabled: finishedCount == 0},
				overlay.MenuItem{Key: "hide_section", Label: hideLbl, Icon: kubai.X()},
			)
			return items
		}
		switch liquidContextMenu(c, rowBtn, rowItems, p, s.themeWave.active) {
		case "canvas":
			s.workbench.dag.activeRunID = r.ID
			s.loadDAGRunSnapshot(r.ID, true)
			s.setWorkbenchMode(workbenchDAG)
		case "logs":
			s.openDAGNodeInTerminal(r.ID, "", 0, "logs")
		case "cancel":
			if s.writes != nil && s.connected {
				var out app.DAGRunSnapshotResult
				s.call("dag.run.cancel", app.DAGRunCancelParams{RunID: r.ID, Reason: "cancelled from sidebar"}, &out, func(err error) {
					if err == nil {
						if d.activeRunID == r.ID {
							d.activeRun = &out
						}
						s.refreshDAGRuns(d.activeRunID)
					}
				})
			}
		case "close":
			s.closeSidebarDAGRun(r.ID)
		case "clear_finished":
			s.clearFinishedSidebarDAGRuns()
		case "hide_section":
			d.dagSidebarHidden = true
		}
	}
}
