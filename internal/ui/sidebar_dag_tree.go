package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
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
	// The workbench memo tracks tab updates. The preferences revision also
	// covers multi-project changes that leave the single-project ID empty.
	if rx := s.rx; rx != nil {
		_ = rx.prefsRev.Get()
		_ = rx.projects.Get()
	}
	return s.buildSidebarDAGTree(s.workbench.dag.runs, s.workbench.ternStatus.Tabs, s.cliTabMatchesSidebarFilter, nil)
}

// desktopSidebarDAGTree builds the tree for the session sidebar, where runs nest
// under the Kephal thread that started them.
func (s *desktop) desktopSidebarDAGTree() sidebarDAGTree {
	return s.buildSidebarDAGTree(s.workbench.dag.runs, s.workbench.ternStatus.Tabs, nil, func(key string) bool {
		return strings.HasPrefix(key, "thread:")
	})
}

func (s *desktop) desktopSidebarDAGTreeReactive() sidebarDAGTree {
	rx := s.rxInit()
	wrx := s.wbRx()
	_ = wrx.dagRev.Get()
	_ = wrx.cliRev.Get()
	_ = rx.projects.Get()
	_ = rx.prefsRev.Get()
	_ = rx.filterProject.Get()
	return s.desktopSidebarDAGTree()
}

func (s *desktop) sidebarDAGExpanded(key string) bool {
	if rx := s.rx; rx != nil {
		return rx.sidebarDAGGroups.Has(key)
	}
	return s.workbench.dag.sidebarExpanded[key]
}

func (s *desktop) toggleSidebarDAGExpanded(key string) {
	d := &s.workbench.dag
	if d.sidebarExpanded == nil {
		d.sidebarExpanded = make(map[string]bool)
	}
	open := !d.sidebarExpanded[key]
	groups := s.rxInit().sidebarDAGGroups
	d.sidebarExpanded[key] = open
	if open {
		groups.Add(key)
	} else {
		groups.Delete(key)
	}
	s.bumpWorkbench()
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
	if wrx := s.workbench.rx; wrx != nil {
		_ = wrx.dagRev.Get()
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

// sidebarDAGRunBadge summarizes runs for a collapsed group with a status dot and count.
func (s *desktop) sidebarDAGRunBadge(key string, runs []store.DAGRunRecord) {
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
	dot := func() style.Color {
		p := s.pal()
		switch {
		case waiting > 0:
			return p.Warning
		case running > 0:
			return p.Accent
		default:
			return dagRunStateColor(runs[0].State, p)
		}
	}
	count := running + waiting
	if count == 0 {
		count = len(runs)
	}
	ui.Row().Key(key+"-badge").Style(
		style.Height(16), style.Padding(0, 6), style.Gap(4), style.Radius(8),
		style.Align(style.Center), style.NoShrink(true),
		style.Background(func() style.Color { return dot().Alpha(0.14) }),
	).Children(func() {
		ui.Box().Style(style.Width(5), style.Height(5), style.Radius(2.5), style.Background(dot), style.NoShrink(true))
		ui.Text(fmt.Sprint(count)).Style(style.FontSize(10), style.FontWeight(600), style.FontFeatures("tnum"), style.TextColor(dot), style.SingleLine(true))
	})
}

func (s *desktop) sidebarDAGDisclosure(key string, label func() string, open func() bool, indent float32, trailing func()) ui.Element {
	hovered := ui.NewSignal(false)
	btn := ui.ButtonBase().Key("sb-dag-disc-"+key).Label(label).Expanded(open).Style(
		style.Width(style.Fill), style.Height(26), style.Padding(0, 6, 0, 8+indent), style.Gap(6),
		style.Radius(radiusControl), style.Align(style.Center), style.Cursor(style.CursorPointer),
		style.BorderWidth(1), style.BorderColor(style.Transparent),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			bg, fg := style.Transparent, p.TextSubtle
			if hovered.Get() {
				bg, fg = p.SidebarRowHover, p.Text
			}
			return style.Of(style.Background(bg), style.TextColor(fg), sidebarRowTransition(p, s.reduceMotion()))
		}),
	).OnHover(hovered.Set)
	btn.Children(func() {
		ui.Icon(func() *ui.SVG {
			if open() {
				return kubai.ChevronDown()
			}
			return kubai.ChevronRight()
		}).Style(style.FontSize(11), style.NoShrink(true))
		ui.Icon(kubai.GitBranch()).Style(style.FontSize(11), style.NoShrink(true),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })))
		ui.Text(label).Style(style.FontSize(10.5), style.FontWeight(600), style.FontFeatures("tnum"),
			style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
		trailing()
	}).OnClick(func() { s.toggleSidebarDAGExpanded(key) })
	return btn
}

// sidebarDAGRunList renders each run followed by its node terminals and child runs.
func (s *desktop) sidebarDAGRunList(tree sidebarDAGTree, runs []store.DAGRunRecord, indent float32) {
	ui.For(runs, func(r store.DAGRunRecord) string { return r.ID }, func(r store.DAGRunRecord) {
		s.sidebarDAGRunRow(r, indent, tree.finished, true)
		ui.For(tree.nodeTabs[r.ID], func(tb app.TernTab) string { return tb.BlockID }, func(tb app.TernTab) {
			s.sidebarCLITabRow(tb, indent+14)
		})
		if children := tree.children[r.ID]; len(children) > 0 {
			s.sidebarDAGRunList(tree, children, indent+14)
		}
	})
}

func (s *desktop) sidebarDAGAction(key string, label func() string, icon *ui.SVG, iconSize float32,
	colors func(palette, bool) (style.Color, style.Color), onClick func(),
) ui.Element {
	hovered := ui.NewSignal(false)
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Width(20), style.Height(20), style.Radius(6), style.NoShrink(true),
		style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			fg, bg := colors(p, hovered.Get())
			return style.Of(style.TextColor(fg), style.Background(bg), uiMotionTransition(p, s.reduceMotion()))
		}),
	).OnHover(hovered.Set)
	btn.Children(func() { ui.Icon(icon).Style(style.FontSize(iconSize)) }).OnClick(onClick)
	return btn
}

func (s *desktop) sidebarDAGHistoryGroup(tree sidebarDAGTree, runs []store.DAGRunRecord, key, clearKey string, label func() string, indent float32) ui.Element {
	listed := tree.subtree(runs)
	open := func() bool { return s.sidebarDAGExpanded(key) }
	header := s.sidebarDAGDisclosure(key, func() string { return fmt.Sprintf("%s · %d", label(), len(listed)) }, open, indent, func() {
		tip := s.trPairSig("Clear history", "清除历史")
		btn := s.sidebarDAGAction(clearKey, tip, kubai.Trash2(), 10.5, func(p palette, hovered bool) (style.Color, style.Color) {
			if hovered {
				return p.Text, p.SidebarRowHover
			}
			return p.TextSubtle.Alpha(0.75), style.Transparent
		}, func() { s.clearSidebarDAGHistory(listed) })
		overlay.Tooltip(btn, tip, overlay.TooltipProps{})
	})
	ui.Show(open, func() { s.sidebarDAGRunList(tree, runs, indent+10) })
	return header
}

// sidebarDAGCallerGroup nests a session's live runs and collapsed history under its row.
func (s *desktop) sidebarDAGCallerGroup(tree sidebarDAGTree, callerKey string, indent float32) {
	runs := tree.byCaller[callerKey]
	history := tree.historyByCaller[callerKey]
	if len(runs) == 0 && len(history) == 0 {
		return
	}
	key := "grp:" + callerKey
	open := func() bool { return s.sidebarDAGExpanded(key) }
	listed := tree.subtree(runs)
	title := s.trSig("DAG runs")
	s.sidebarDAGDisclosure(key, func() string { return fmt.Sprintf("%s · %d", title(), len(listed)) }, open, indent, func() {
		s.sidebarDAGRunBadge("sb-dag-"+key, listed)
	})
	ui.Show(open, func() {
		s.sidebarDAGRunList(tree, runs, indent+10)
		if len(history) > 0 {
			historyKey := sidebarDAGTabHistoryKey(callerKey)
			s.sidebarDAGHistoryGroup(tree, history, historyKey, "sb-dag-clear-"+historyKey, s.trPairSig("History", "历史"), indent+10)
		}
	})
}

func (s *desktop) hideSidebarDAGSection() {
	s.workbench.dag.dagSidebarHidden = true
	s.bumpDAG()
}

func (s *desktop) sidebarDAGSectionProgress(open func() bool) *ui.Animated {
	c := ui.Current()
	state := &s.workbench.dag.dagSidebarSectionAnim
	progress := ui.NewAnimated(state.current, ui.Animation{})
	animate := func(remaining time.Duration) {
		if remaining <= 0 {
			progress.Jump(state.to)
			return
		}
		progress.Animate(state.to, ui.Animation{Duration: remaining, Ease: easeOutCubic})
	}
	start := ui.OnFrame(func(f ui.Frame) bool {
		state.startedAt = f.Now
		animate(uiMotionDur)
		return false
	})
	start.Stop()
	type sectionMotion struct{ open, instant bool }
	ui.Watch(func() sectionMotion {
		return sectionMotion{open(), s.reduceMotion() || s.pal().InstantTransition || s.themeWaveActive()}
	}, func(next, _ sectionMotion) {
		target := boolToF32(next.open)
		if state.to != target {
			state.startedAt = time.Time{}
		}
		state.to = target
		state.active = !next.instant && progress.Peek() != target
		switch {
		case !state.active:
			start.Stop()
			progress.Jump(target)
		case state.startedAt.IsZero():
			start.Start()
		default:
			animate(uiMotionDur - c.Now().Sub(state.startedAt))
		}
	})
	ui.Watch(progress.Get, func(value, _ float32) {
		state.current = value
		if value == state.to {
			state.active = false
		}
	})
	return progress
}

// renderSidebarDAGSections renders the orphan and global history groups below the terminals.
func (s *desktop) renderSidebarDAGSections(tree sidebarDAGTree) {
	rx := s.rxInit()
	wrx := s.wbRx()
	open := func() bool {
		_ = wrx.dagRev.Get()
		return (len(tree.orphans) > 0 || len(tree.history) > 0) && !s.workbench.dag.dagSidebarHidden
	}
	ui.Watch(open, func(visible, _ bool) {
		if visible {
			rx.lastSidebarDAGTree = tree
		}
	})
	progress := s.sidebarDAGSectionProgress(open)
	ui.Watch(progress.Get, func(value, _ float32) {
		if value == 0 && !open() {
			rx.lastSidebarDAGTree = sidebarDAGTree{}
		}
	})
	clearFinished := s.trPairSig("Clear finished runs", "清除已结束运行")
	hideSection := s.trPairSig("Hide DAG section", "隐藏 DAG 运行栏")
	headerMenu := func(target ui.Element) {
		liquidContextMenu(target, func() []overlay.MenuItem {
			return []overlay.MenuItem{
				{Key: "clear_finished", Label: clearFinished(), Icon: kubai.Trash2(), Disabled: tree.finished == 0},
				{Key: "hide_section", Label: hideSection(), Icon: kubai.X()},
			}
		}, s.pal, s.themeWaveActive, func(key string) {
			switch key {
			case "clear_finished":
				s.clearFinishedSidebarDAGRuns()
			case "hide_section":
				s.hideSidebarDAGSection()
			}
		})
	}
	ui.Show(func() bool { return open() || progress.Get() > 0 }, func() {
		tree := rx.lastSidebarDAGTree
		ui.Column().Key("sb-cli-dag-section").Style(
			style.Width(style.Fill), style.Padding(6, 0, 0, 0), style.Gap(2),
			ui.LiveOpacity(progress.Get),
			ui.LivePose(func() style.Transform { return style.Transform{Y: (1 - progress.Get()) * 8} }),
		).IgnoreInput(func() bool { return !open() }).Children(func() {
			if len(tree.orphans) > 0 {
				open := func() bool { return s.sidebarDAGExpanded(sidebarDAGOrphansKey) }
				listed := tree.subtree(tree.orphans)
				title := s.trSig("DAG runs")
				header := s.sidebarDAGDisclosure(sidebarDAGOrphansKey, func() string { return fmt.Sprintf("%s · %d", title(), len(listed)) }, open, 0, func() {
					s.sidebarDAGRunBadge("sb-dag-orphans", listed)
					tip := s.trPairSig("Close DAG runs section", "关闭 DAG 运行栏")
					btn := s.sidebarDAGAction("sb-cli-dag-hide-btn", tip, kubai.X(), 11, func(p palette, hovered bool) (style.Color, style.Color) {
						if hovered {
							return p.Danger, p.DangerSurface
						}
						return p.TextSubtle.Alpha(0.75), style.Transparent
					}, s.hideSidebarDAGSection)
					overlay.Tooltip(btn, tip, overlay.TooltipProps{})
				})
				headerMenu(header)
				ui.Show(open, func() { s.sidebarDAGRunList(tree, tree.orphans, 10) })
			}
			if len(tree.history) > 0 {
				headerMenu(s.sidebarDAGHistoryGroup(tree, tree.history, sidebarDAGHistoryKey,
					"sb-cli-dag-clear-fin", s.trSig("DAG history"), 0))
			}
		})
	})
}

// sidebarCLITabElement gives the selection glide the element for any visible terminal row.
func (s *desktop) sidebarCLITabElement(blockID string) (ui.Element, bool) {
	el, ok := s.rxInit().sidebarCLITabElements[blockID]
	return el, ok
}

// sidebarCLITabRow renders one terminal, including node terminals nested under a run.
func (s *desktop) sidebarCLITabRow(tb app.TernTab, indent float32) {
	c, rx, wrx := ui.Current(), s.rxInit(), s.wbRx()
	rowHov := ui.NewSignal(false)
	tabTitleFn := func() string {
		_ = rx.workbenchRev.Get()
		_ = rx.cliTermRev.Get()
		_ = wrx.cliRev.Get()
		_ = rx.language.Get()
		return s.cliTabDisplayTitle(tb)
	}
	selectedFn := func() bool {
		return wrx.activeBlockID.Get() == tb.BlockID &&
			rx.workbenchMode.Get() == workbenchCLI &&
			!wrx.composingCLI.Get()
	}
	actionClicked := false

	mainBtn := ui.ButtonBase().Key("sb-tern-sel-"+tb.BlockID).Label(tabTitleFn).Style(
		style.Width(style.Fill),
		style.Padding(7, 8, 7, 11+indent),
		style.Gap(8),
		style.Radius(radiusControl),
		style.Align(style.Center),
		style.BorderWidth(1),
		style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			tr := sidebarRowTransition(p, s.reduceMotion())
			sel := selectedFn()
			switch {
			case sel && rx.sidebarCLIGlideActive.Get():
				return style.Of(style.Background(style.Transparent), style.BorderColor(style.Transparent), tr)
			case sel:
				return style.Of(style.Background(p.SidebarRowSelected), style.BorderColor(p.AccentFill.Alpha(0.32)), tr)
			case rowHov.Get():
				return style.Of(style.Background(p.SidebarRowHover), style.BorderColor(style.Transparent), tr)
			default:
				return style.Of(style.Background(style.Transparent), style.BorderColor(style.Transparent), tr)
			}
		}),
	)
	rx.sidebarCLITabElements[tb.BlockID] = mainBtn
	ui.OnCleanup(func() {
		if rx.sidebarCLITabElements[tb.BlockID] == mainBtn {
			delete(rx.sidebarCLITabElements, tb.BlockID)
			delete(s.workbench.cliTabRects, tb.BlockID)
		}
	})
	mainBtn.OnHover(func(in bool) { rowHov.Set(in) })
	mainBtn.Draw(func(_ *ui.Painter, r ui.Rect) {
		if s.workbench.cliTabRects == nil {
			s.workbench.cliTabRects = make(map[string]ui.Rect)
		}
		s.workbench.cliTabRects[tb.BlockID] = r
	})

	mainBtn.Children(func() {
		ui.Box().Style(
			style.Width(6),
			style.Height(6),
			style.Radius(3),
			style.NoShrink(true),
			style.Background(func() style.Color {
				_ = rx.workbenchRev.Get()
				_ = rx.cliTermRev.Get()
				p := s.pal()
				if tabStatus, _ := s.cliTabProgramStatus(tb); tabStatus != nil {
					return resolveProgramStatusVisual(p, *tabStatus).dot
				}
				if tb.Live {
					return p.Success
				}
				return p.TextSubtle.Alpha(0.55)
			}),
		)
		if tb.AgentKind != "shell" {
			runtimeLogo(cliLogoID(tb.AgentKind), 13.5)
		} else {
			ui.Icon(kubai.Terminal()).Style(
				style.FontSize(13.5),
				style.NoShrink(true),
				style.TextColor(func() style.Color {
					p := s.pal()
					if selectedFn() {
						return p.Text
					}
					return p.IconMuted
				}),
			)
		}
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1.5)).Children(func() {
			ui.Text(tabTitleFn).Style(
				style.FontSize(12.5),
				style.SingleLine(true),
				style.Ellipsis("…"),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					wt := style.Weight(520)
					if selectedFn() {
						wt = 600
					}
					return style.Of(style.FontWeight(wt), style.TextColor(p.Text))
				}),
			)
			ui.Dynamic(func() {
				_ = rx.workbenchRev.Get()
				_ = rx.cliTermRev.Get()
				_ = rx.language.Get()
				zh := s.isZH()
				if tabStatus, _ := s.cliTabProgramStatus(tb); tabStatus != nil {
					stVal := *tabStatus
					ui.Text(programStatusHeadline(stVal, zh)).Style(
						style.FontSize(10.5),
						style.FontWeight(560),
						style.FontFeatures("tnum"),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.TextColor(func() style.Color {
							return resolveProgramStatusVisual(s.pal(), stVal).fg
						}),
					)
					return
				}
				parts := make([]string, 0, 3)
				dispTitle := s.cliTabDisplayTitle(tb)
				_, _, remoteTarget, liveCwd := s.cliTabLiveState(tb)
				if remoteTarget != "" && !strings.Contains(strings.ToLower(dispTitle), strings.ToLower(remoteTarget)) {
					parts = append(parts, remoteTarget)
				} else if dir := cliSidebarSubtitlePath(liveCwd, dispTitle); dir != "" {
					parts = append(parts, dir)
				}
				if sh := strings.TrimSpace(tb.ShellLabel); sh != "" {
					parts = append(parts, sh)
				}
				if backend := strings.TrimSpace(tb.Sandbox); backend != "" {
					parts = append(parts, domain.SandboxBackendLabel(backend))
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
					ui.Text(strings.Join(parts, " · ")).Style(
						style.FontSize(10),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextSubtle))
						}),
					)
				}
			})
		})

		ui.Show(func() bool { return rowHov.Get() || selectedFn() }, func() {
			clsTip := s.trPairSig("Close terminal", "关闭终端")
			clsHov := ui.NewSignal(false)
			clsBtn := ui.ButtonBase().Key("sb-tern-close-"+tb.BlockID).Label(clsTip).Style(
				style.Width(20),
				style.Height(20),
				style.Radius(6),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
				style.Cursor(style.CursorPointer),
				style.Background(func() style.Color {
					if clsHov.Get() {
						return s.pal().DangerSurface
					}
					return style.Transparent
				}),
			)
			clsBtn.OnHover(func(in bool) { clsHov.Set(in) })
			clsBtn.Children(func() {
				ui.Icon(kubai.X()).Style(
					style.FontSize(11.5),
					style.TextColor(func() style.Color {
						p := s.pal()
						if clsHov.Get() {
							return p.Danger
						}
						return p.TextSubtle
					}),
				)
			}).OnClick(func() {
				actionClicked = true
				c.Post(func() { actionClicked = false })
				s.closeTernTab(tb.BlockID)
			})
		})
	}).OnClick(func() {
		if actionClicked {
			actionClicked = false
			return
		}
		s.workbench.composingCLI = false
		wrx.composingCLI.Set(false)
		s.setCLIMode(true)
		s.selectTernTab(tb)
	})
	s.ternTabContextMenu(mainBtn, tb)
}

// sidebarDAGRunRow renders a run's status, quick actions, and context menu.
func (s *desktop) sidebarDAGRunRow(r store.DAGRunRecord, indent float32, finishedCount int, interactive bool) {
	c := ui.Current()
	title := firstNonEmptyUI(r.WorkflowName, r.WorkflowID, r.ID)
	hovered := ui.NewSignal(false)
	actionClicked := false
	openCanvas := func() {
		s.workbench.dag.activeRunID = r.ID
		s.bumpDAG()
		s.loadDAGRunSnapshot(r.ID, true)
		s.setWorkbenchMode(workbenchDAG)
	}
	openLogs := func() { s.openDAGNodeInTerminal(r.ID, "", 0, "logs") }
	closeRun := func() { s.closeSidebarDAGRun(r.ID) }
	quickAction := func(action func()) func() {
		return func() {
			actionClicked = true
			c.Post(func() { actionClicked = false })
			action()
		}
	}

	row := ui.ButtonBase().Key("sb-cli-dag-run-"+r.ID).Label(title).Disabled(!interactive).Style(
		style.Width(style.Fill), style.Padding(6, 6, 6, 10+indent), style.Gap(6),
		style.Radius(radiusControl), style.Align(style.Center), style.Cursor(style.CursorPointer),
		style.BorderWidth(1), style.BorderColor(style.Transparent),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			bg := style.Transparent
			if hovered.Get() {
				bg = p.SidebarRowHover
			}
			return style.Of(style.Background(bg), sidebarRowTransition(p, s.reduceMotion()))
		}),
	).OnHover(hovered.Set)
	row.Children(func() {
		ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.NoShrink(true),
			style.Background(func() style.Color { return dagRunStateColor(r.State, s.pal()) }))
		ui.Icon(kubai.Terminal()).Style(style.FontSize(12), style.NoShrink(true),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })))
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
			ui.Text(title).Style(style.FontSize(12), style.FontWeight(540), style.SingleLine(true), style.Ellipsis("…"),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
			ui.Textf("%s · %s", r.ID, r.State).Style(style.FontSize(9.5), style.SingleLine(true), style.Ellipsis("…"),
				s.palStyle(func(p palette) style.Attr { return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextSubtle)) }))
		})
		ui.Show(hovered.Get, func() {
			s.sidebarDAGAction("sb-cli-dag-open-"+r.ID, s.trPairSig("Open in DAG", "查看 DAG 画布"), kubai.GitBranch(), 11,
				func(p palette, over bool) (style.Color, style.Color) {
					if over {
						return p.Accent, p.AccentSurface
					}
					return p.Accent, style.Transparent
				}, quickAction(openCanvas)).Disabled(!interactive)
		})
		s.sidebarDAGAction("sb-cli-dag-close-"+r.ID, s.trPairSig("Close & remove run", "关闭并移除"), kubai.X(), 11,
			func(p palette, over bool) (style.Color, style.Color) {
				switch {
				case over:
					return p.Danger, p.DangerSurface
				case hovered.Get():
					return p.TextSubtle, style.Transparent
				default:
					return p.TextSubtle.Alpha(0.55), style.Transparent
				}
			}, quickAction(closeRun)).Disabled(!interactive)
	}).OnClick(func() {
		if !actionClicked {
			openLogs()
		}
	})
	if !interactive {
		return
	}
	liquidContextMenu(row, func() []overlay.MenuItem {
		items := []overlay.MenuItem{
			{Key: "canvas", Label: s.trPair("View DAG Canvas", "查看 DAG 画布"), Icon: kubai.GitBranch()},
			{Key: "logs", Label: s.trPair("Open Logs in Terminal", "在终端打开日志"), Icon: kubai.Terminal()},
		}
		if isDAGRunActiveState(r.State) {
			items = append(items, overlay.MenuItem{Key: "cancel", Label: s.trPair("Cancel Run", "取消运行"), Icon: kubai.Square(), Danger: true})
		}
		return append(items,
			overlay.MenuItem{Divider: true},
			overlay.MenuItem{Key: "close", Label: s.trPair("Close & Remove Run", "关闭并移除此记录"), Icon: kubai.X(), Danger: true},
			overlay.MenuItem{Key: "clear_finished", Label: s.trPair("Clear finished runs", "清除已结束运行"), Icon: kubai.Trash2(), Disabled: finishedCount == 0},
			overlay.MenuItem{Key: "hide_section", Label: s.trPair("Hide DAG section", "隐藏 DAG 运行栏"), Icon: kubai.X()},
		)
	}, s.pal, s.themeWaveActive, func(key string) {
		switch key {
		case "canvas":
			openCanvas()
		case "logs":
			openLogs()
		case "cancel":
			if s.writes == nil || !s.connected {
				return
			}
			var out app.DAGRunSnapshotResult
			s.call("dag.run.cancel", app.DAGRunCancelParams{RunID: r.ID, Reason: "cancelled from sidebar"}, &out, func(err error) {
				if err == nil {
					d := &s.workbench.dag
					if d.activeRunID == r.ID {
						d.activeRun = &out
						s.bumpDAG()
					}
					s.refreshDAGRuns(d.activeRunID)
				}
			})
		case "close":
			closeRun()
		case "clear_finished":
			s.clearFinishedSidebarDAGRuns()
		case "hide_section":
			s.hideSidebarDAGSection()
		}
	})
}
