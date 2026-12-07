package ui

import (
	"fmt"
	"math"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/store"
	"kephal/internal/tern"
	"kephal/internal/ui/kubai"
)

const dagMasterNodeID = "__master__"

func (s *desktop) onDAGRunUpdated(runID string) {
	if s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	runID = strings.TrimSpace(runID)
	prefer := strings.TrimSpace(d.activeRunID)
	if runID != "" && runID != prefer && !d.dirty {
		if d.activeRun == nil || tern.DAGRunExecState(strings.TrimSpace(d.activeRun.Run.State)).IsTerminal() {
			prefer = runID
		}
	}
	if prefer == "" && runID != "" {
		prefer = runID
	}
	s.refreshDAGRuns(prefer)
}

func (s *desktop) refreshDAGRuns(preferRunID string) {
	if s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	if d.runsLoading {
		return
	}
	d.runsLoading = true
	prevActiveID := strings.TrimSpace(d.activeRunID)
	prevRunIDs := make(map[string]struct{}, len(d.runs))
	for _, r := range d.runs {
		prevRunIDs[r.ID] = struct{}{}
	}
	var listRes app.DAGRunListResult
	s.callQuiet("dag.run.list", app.DAGRunListParams{
		Limit: 20,
	}, &listRes, func(err error) {
		d.runsLoading = false
		if err != nil {
			return
		}
		if d.dagSidebarHidden {
			if strings.TrimSpace(preferRunID) != "" {
				d.dagSidebarHidden = false
			} else {
				for _, r := range listRes.Runs {
					if _, existed := prevRunIDs[r.ID]; !existed && isDAGRunActiveState(r.State) {
						d.dagSidebarHidden = false
						break
					}
				}
			}
		}
		d.runs = listRes.Runs
		targetID := strings.TrimSpace(preferRunID)
		switchWf := false
		if targetID == "" {
			targetID = strings.TrimSpace(d.activeRunID)
		}
		if targetID != "" && targetID != prevActiveID {
			switchWf = true
		}
		if targetID == "" {
			// 1. Prefer an active (running / waiting_human) run matching the currently open workflow.
			for _, r := range d.runs {
				st := tern.DAGRunExecState(r.State)
				if (st == tern.RunRunning || st == tern.RunWaitingHuman) && (r.WorkflowID == d.workflow.ID || d.workflow.ID == "") {
					targetID = r.ID
					switchWf = r.WorkflowID != "" && r.WorkflowID != d.workflow.ID
					break
				}
			}
		}
		if targetID == "" && !d.autoAttachedInitialRun {
			// 2. Otherwise auto-attach only to actively running / waiting_human runs across workflows.
			// Never auto-attach completed historical runs on fresh open.
			for _, r := range d.runs {
				st := tern.DAGRunExecState(r.State)
				if st == tern.RunRunning || st == tern.RunWaitingHuman {
					targetID = r.ID
					switchWf = true
					break
				}
			}
		}
		if targetID != "" {
			d.autoAttachedInitialRun = true
			s.loadDAGRunSnapshot(targetID, switchWf)
		}
	})
}

func (s *desktop) loadDAGRunSnapshot(runID string, switchWorkflow bool) {
	runID = strings.TrimSpace(runID)
	if runID == "" || s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	d.activeRunID = runID
	var snap app.DAGRunSnapshotResult
	s.callQuiet("dag.run.get", app.DAGRunGetParams{RunID: runID}, &snap, func(err error) {
		if err != nil {
			return
		}
		if d.activeRunID != runID {
			return
		}
		d.activeRun = &snap
		if switchWorkflow && strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
			var rw tern.ResolvedWorkflow
			if uerr := json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw); uerr == nil && len(rw.Workflow.Nodes) > 0 {
				d.workflow = rw.Workflow
				d.loadedTemplateID = rw.Workflow.ID
				s.workbench.dagTemplate = rw.Workflow.ID
				d.dirty = false
				d.needsFit = true
			}
		}
	})
}

func (s *desktop) startHeadlessDAGRun() {
	if s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	if d.startingDAGRun {
		return
	}
	target := strings.TrimSpace(d.workflow.ID)
	if target == "" {
		target = strings.TrimSpace(s.workbench.dagTemplate)
	}
	if target == "" && len(d.workflow.Nodes) == 0 {
		if s.isZH() {
			s.pushErrorToast("请先新建或选择一个 DAG 工作流")
		} else {
			s.pushErrorToast("Create or select a DAG workflow first")
		}
		return
	}
	projID := s.activeBoardProjectID()
	cwd := strings.TrimSpace(s.projectFor(projID).Path)
	d.startingDAGRun = true

	dispatchStart := func() {
		var res app.DAGRunSnapshotResult
		s.call("dag.run.start", app.DAGRunStartParams{
			Kind:       "flow",
			Target:     target,
			Goal:       strings.TrimSpace(s.workbench.dagGoalDraft),
			ProjectID:  projID,
			Cwd:        cwd,
			CallerKind: "gui",
		}, &res, func(err error) {
			d.startingDAGRun = false
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.workbench.dagGoalDraft = ""
			d.autoAttachedInitialRun = true
			d.activeRunID = res.Run.ID
			d.activeRun = &res
			s.refreshDAGRuns(res.Run.ID)
		})
	}

	if len(d.workflow.Nodes) > 0 && (d.dirty || !slices.Contains([]string{"pr_merge", "bug_fix", "feature"}, target)) {
		wf := d.workflow
		if strings.TrimSpace(wf.ID) == "" {
			wf.ID = target
		}
		s.call("dag.workflow.save", wf, nil, func(err error) {
			if err != nil {
				d.startingDAGRun = false
				s.pushErrorToast(err.Error())
				return
			}
			d.dirty = false
			dispatchStart()
		})
		return
	}
	dispatchStart()
}

func (s *desktop) openDAGNodeThread(threadID, projectID string) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	var target domain.Thread
	found := false
	for _, th := range s.snapshot.Threads {
		if th.ID == threadID {
			target = th
			found = true
			break
		}
	}
	if !found {
		target = domain.Thread{
			ID:        threadID,
			ProjectID: strings.TrimSpace(projectID),
		}
	}
	s.setWorkbenchMode(workbenchSessions)
	s.selectThread(target)
	s.narrowPage = 1
}

func latestDAGNodeAttempt(snap *app.DAGRunSnapshotResult, nodeID string) (store.DAGNodeAttemptRecord, bool) {
	if snap == nil || strings.TrimSpace(nodeID) == "" {
		return store.DAGNodeAttemptRecord{}, false
	}
	var (
		best  store.DAGNodeAttemptRecord
		found bool
	)
	for _, att := range snap.Attempts {
		if att.NodeID != nodeID {
			continue
		}
		if !found || att.Attempt >= best.Attempt {
			best = att
			found = true
		}
	}
	return best, found
}

func (s *desktop) openDAGNodeInTerminal(runID, nodeID string, attempt int, mode string) {
	runID = strings.TrimSpace(runID)
	if runID == "" {
		return
	}
	mode = strings.ToLower(strings.TrimSpace(mode))
	if mode != "attach" {
		mode = "logs"
	}
	s.workbench.composingCLI = false
	s.setCLIMode(true)

	if s.writes == nil || !s.connected {
		id := fmt.Sprintf("vpty-dag-%d", len(s.workbench.ternStatus.Tabs)+1)
		title := fmt.Sprintf("DAG实时 · %s (%s)", firstNonEmptyUI(nodeID, "node"), runID)
		if mode == "attach" {
			title = fmt.Sprintf("Pi接管 · %s (%s)", firstNonEmptyUI(nodeID, "node"), runID)
		}
		tb := app.TernTab{
			BlockID:    id,
			Title:      title,
			AgentKind:  "pi",
			HostKind:   domain.CLITermHostBuiltin,
			HostID:     domain.CLITermHostBuiltin,
			HostLabel:  tern.HostDisplayLabel(domain.CLITermHostBuiltin, s.isZH()),
			ShellLabel: s.activeCLIShellLabel(),
			Live:       true,
			Shown:      true,
			Focused:    true,
		}
		s.workbench.ternStatus.Tabs = append(s.workbench.ternStatus.Tabs, tb)
		s.workbench.activeBlockID = id
		s.workbench.lastSeenSpawnBlk = id
		return
	}

	var created app.TernTab
	params := app.DAGOpenNodeTerminalParams{
		RunID:   runID,
		NodeID:  strings.TrimSpace(nodeID),
		Attempt: attempt,
		Mode:    mode,
		Colors:  s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors(),
	}
	s.call("dag.node.open_terminal", params, &created, func(err error) {
		if err != nil {
			s.workbench.dag.launchOK = false
			s.workbench.dag.launchMsg = err.Error()
			return
		}
		if created.BlockID != "" {
			s.workbench.ternStatusGen++
			s.workbench.composingCLI = false
			s.workbench.lastSeenSpawnBlk = created.BlockID
			s.workbench.activeBlockID = created.BlockID
			if strings.HasPrefix(created.BlockID, "vpty-") {
				s.ensureCLIBuiltinPTYAttached(created.BlockID)
			}
			s.refreshTernStatusForce(false)
		}
	})
}

func (s *desktop) openDAGNodeByCurrentMode(runID, nodeID string) {
	runID = strings.TrimSpace(runID)
	nodeID = strings.TrimSpace(nodeID)
	if runID == "" {
		return
	}
	att, hasAtt := latestDAGNodeAttempt(s.workbench.dag.activeRun, nodeID)
	if s.workbench.cliMode {
		attNum := 0
		if hasAtt {
			attNum = att.Attempt
		}
		s.openDAGNodeInTerminal(runID, nodeID, attNum, "logs")
		return
	}
	if hasAtt && strings.TrimSpace(att.ThreadID) != "" {
		projID := ""
		if s.workbench.dag.activeRun != nil {
			projID = s.workbench.dag.activeRun.Run.ProjectID
		}
		s.openDAGNodeThread(att.ThreadID, projID)
		return
	}
	s.openDAGNodeInTerminal(runID, nodeID, 0, "logs")
}

func (s *desktop) renderDAGCanvasContextMenu(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	if !d.ctxMenuOpen {
		return
	}

	type dagCtxAction struct {
		item overlay.MenuItem
		run  func()
	}
	var actions []dagCtxAction
	addItem := func(key, label string, icon *ui.SVG, disabled, danger bool, fn func()) {
		actions = append(actions, dagCtxAction{
			item: overlay.MenuItem{Key: key, Label: label, Icon: icon, Disabled: disabled, Danger: danger},
			run:  fn,
		})
	}
	addDiv := func() {
		actions = append(actions, dagCtxAction{item: overlay.MenuItem{Divider: true}})
	}

	if d.ctxMenuNodeID == dagMasterNodeID && d.activeRun != nil {
		if d.activeRun.Caller != nil && strings.TrimSpace(d.activeRun.Caller.ThreadID) != "" {
			openMasterLbl := "Open Master Controller Conversation (GUI)"
			if zh {
				openMasterLbl = "在桌面模式打开主控对话 (GUI)"
			}
			tid := d.activeRun.Caller.ThreadID
			pid := d.activeRun.Run.ProjectID
			addItem("open-master-gui", openMasterLbl, kubai.Monitor(), false, false, func() {
				s.openDAGNodeThread(tid, pid)
			})
			addDiv()
		}
		fitLbl := "Fit & Center Canvas"
		if zh {
			fitLbl = "自动居中适应画布"
		}
		addItem("fit-dag-master", fitLbl, kubai.Maximize2(), false, false, func() {
			s.fitAndCenterDAGCanvas(d.lastCanvasRect)
		})
	} else if d.ctxMenuNodeID != "" {
		var node app.DAGNode
		foundNode := false
		for _, n := range d.workflow.Nodes {
			if n.ID == d.ctxMenuNodeID {
				node = n
				foundNode = true
				break
			}
		}
		if foundNode {
			runner := strings.ToLower(strings.TrimSpace(node.Runner))
			hasRun := d.activeRun != nil
			att, hasAtt := latestDAGNodeAttempt(d.activeRun, node.ID)
			hasThread := hasAtt && strings.TrimSpace(att.ThreadID) != ""

			if hasRun {
				runID := d.activeRun.Run.ID
				projID := d.activeRun.Run.ProjectID
				attNum := 0
				if hasAtt {
					attNum = att.Attempt
				}
				if s.workbench.cliMode {
					lbl := "Open in Current Mode (Terminal Live)"
					if zh {
						lbl = "按当前模式打开（终端实时输出）"
					}
					addItem("open-mode", lbl, kubai.Terminal(), false, false, func() {
						s.openDAGNodeByCurrentMode(runID, node.ID)
					})
				} else {
					lbl := "Open in Current Mode (Desktop Chat)"
					if zh {
						lbl = "按当前模式打开（桌面对话视图）"
					}
					addItem("open-mode", lbl, kubai.MessageSquare(), false, false, func() {
						s.openDAGNodeByCurrentMode(runID, node.ID)
					})
				}
				addDiv()

				logsLbl := "Open Live Output in Terminal (CLI Logs)"
				if zh {
					logsLbl = "在终端打开实时输出 (CLI Logs)"
				}
				addItem("open-cli-logs", logsLbl, kubai.Terminal(), false, false, func() {
					s.openDAGNodeInTerminal(runID, node.ID, attNum, "logs")
				})

				if runner == "pi" || runner == "claude" || runner == "codex" {
					attachLbl := fmt.Sprintf("Reconnect %s Interactive CLI", strings.ToUpper(runner))
					if runner == "pi" {
						if zh {
							attachLbl = "在终端重连 Pi 交互会话 (pi --session)"
						} else {
							attachLbl = "Reconnect Pi Interactive Session (pi --session)"
						}
					} else if zh {
						attachLbl = fmt.Sprintf("在终端重连 %s 交互会话", strings.ToUpper(runner))
					}
					addItem("open-cli-attach", attachLbl, kubai.Play(), false, false, func() {
						s.openDAGNodeInTerminal(runID, node.ID, attNum, "attach")
					})
				}

				guiLbl := "Open Conversation in Desktop Mode (GUI)"
				if zh {
					guiLbl = "在桌面模式打开对话 (GUI)"
				}
				addItem("open-gui", guiLbl, kubai.Monitor(), !hasThread, false, func() {
					s.openDAGNodeThread(att.ThreadID, projID)
				})

				if hg, ok := dagWaitingHumanForNode(d.activeRun, d.workflow, node.ID); ok && len(hg.Ports) > 0 {
					addDiv()
					for _, portName := range hg.Ports {
						port := portName
						pLbl := "Approve Gate: " + port
						if zh {
							pLbl = "人工审批放行: " + port
						}
						addItem("gate-"+port, pLbl, kubai.Check(), d.resolvingHuman, false, func() {
							s.resolveDAGHumanGate(hg.RunID, hg.NodeID, port)
						})
					}
				}
				addDiv()
			}

			launchLbl := "Run This Node in Terminal"
			dupLbl := "Duplicate Node"
			delLbl := "Delete Node"
			if zh {
				launchLbl = "单独在终端试跑此节点"
				dupLbl = "复制节点"
				delLbl = "删除节点"
			}
			addItem("launch-node", launchLbl, kubai.Play(), d.launchingNode, false, func() {
				s.launchSingleDAGNode(node)
			})
			addItem("dup-node", dupLbl, kubai.Copy(), d.locked, false, func() {
				d.selectedNodeID = node.ID
				d.selectedEdgeIdx = -1
				s.duplicateSelectedDAGNode()
			})
			addItem("del-node", delLbl, kubai.Trash2(), d.locked, true, func() {
				d.selectedNodeID = node.ID
				d.selectedEdgeIdx = -1
				s.deleteSelectedDAGEntity()
			})
		}
	} else if d.ctxMenuHitKind == "edge" && d.ctxMenuEdgeIdx >= 0 && d.ctxMenuEdgeIdx < len(d.workflow.Edges) {
		edgeIdx := d.ctxMenuEdgeIdx
		delLbl := "Delete Edge"
		if zh {
			delLbl = "删除连线"
		}
		addItem("del-edge", delLbl, kubai.Trash2(), d.locked, true, func() {
			d.selectedNodeID = ""
			d.selectedEdgeIdx = edgeIdx
			s.deleteSelectedDAGEntity()
		})
	} else {
		runLbl, fitLbl, layoutLbl, dslLbl := "Run Current DAG Workflow", "Fit & Center Canvas", "Auto Layout", "Edit JSON DSL"
		if zh {
			runLbl = "运行当前 DAG 工作流"
			fitLbl = "自动居中适应画布"
			layoutLbl = "自动拓扑排版"
			dslLbl = "切换 JSON DSL 源码"
		}
		addItem("run-dag", runLbl, kubai.Play(), d.startingDAGRun, false, func() {
			s.startHeadlessDAGRun()
		})
		addDiv()
		addItem("fit-dag", fitLbl, kubai.Maximize2(), false, false, func() {
			s.fitAndCenterDAGCanvas(d.lastCanvasRect)
		})
		addItem("layout-dag", layoutLbl, kubai.GitBranch(), d.locked, false, func() {
			s.autoLayoutDAGWorkflow()
		})
		addItem("dsl-dag", dslLbl, kubai.Code(), false, false, func() {
			s.openDAGDSLMode()
		})
	}

	if len(actions) == 0 {
		d.ctxMenuOpen = false
		return
	}

	const estW float32 = 276
	estH := float32(16)
	for _, a := range actions {
		if a.item.Divider {
			estH += 9
		} else {
			estH += 30
		}
	}
	left := d.ctxMenuX
	top := d.ctxMenuY
	if d.lastCanvasRect.W > 0 && left+estW > d.lastCanvasRect.W-8 {
		left = max(float32(8), d.lastCanvasRect.W-estW-8)
	}
	if d.lastCanvasRect.H > 0 && top+estH > d.lastCanvasRect.H-8 {
		top = max(float32(8), d.lastCanvasRect.H-estH-8)
	}

	anchor := ui.Box(c.Key(fmt.Sprintf("dag-ctx-anchor-%d", d.ctxMenuGen))).
		Absolute().Left(left).Top(top).Size(0, 0).IgnoreInput(true)
	popup := ui.ContextMenuBase(c, anchor, &d.ctxMenuOpen)
	rm := p.ReduceMotion || c.Preferences().ReduceMotion
	instant := s.themeWave.active || p.Transition.Duration < 0
	popup.Popup(func(panel ui.Element) {
		panel.AttachedOrigin()
		styleLiquidMenuPanelDir(panel, p, motion.Bottom, s.themeWave.active)
		panel.Children(func() {
			list := ui.Column(c.Key("dag-ctx-list")).FillWidth().Gap(1.5)
			stagger := beginMenuStagger(c, list, "dag-ctx", len(actions), rm, instant)
			var hlItems []menuHighlightItem
			var hlOwned bool
			activeKey := ""
			kbdHighlight := false
			list.Children(func() {
				visIdx := 0
				for i, act := range actions {
					it := act.item
					fn := act.run
					if it.Divider {
						div := ui.Box(c.Key(i)).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						stagger.Apply(div, visIdx, 1)
						continue
					}
					itemKey := fmt.Sprintf("dag-ctx-%d-%s", i, it.Key)
					row := popup.Item()
					active := renderLiquidMenuItemWithHighlight(c, row, it, p, &hlOwned)
					baseOp := float32(1)
					if it.Disabled {
						baseOp = 0.45
					}
					stagger.Apply(row, visIdx, baseOp)
					visIdx++
					if !it.Disabled {
						hlItems = append(hlItems, menuHighlightItem{Key: itemKey, El: row, Danger: it.Danger})
						if active {
							activeKey = itemKey
							if row.Highlighted() || row.Focused() {
								kbdHighlight = true
							}
						}
					}
					if row.Clicked() && !it.Disabled {
						d.ctxMenuOpen = false
						if fn != nil {
							fn()
						}
					}
				}
			})
			snap := attachSlidingMenuHighlight(list, "dag-ctx-hl", activeKey, hlItems, menuHighlightOpts{
				Radius:            radiusMenuRow,
				KeyboardTriggered: kbdHighlight,
				ReduceMotion:      rm,
				Instant:           instant,
			}, func(pt *ui.Painter, pr ui.Rect, dangerMix, _, alpha float32) {
				paintLiquidMenuHighlight(pt, p, pr, radiusMenuRow, dangerMix, alpha)
			})
			hlOwned = snap.Active
		})
	})
}

func dagNodeRunState(snap *app.DAGRunSnapshotResult, nodeID string) (store.DAGNodeStateRecord, bool) {
	if snap == nil || nodeID == "" {
		return store.DAGNodeStateRecord{}, false
	}
	for _, ns := range snap.Nodes {
		if ns.NodeID == nodeID {
			return ns, true
		}
	}
	return store.DAGNodeStateRecord{}, false
}

func dagNodeAttemptsFor(snap *app.DAGRunSnapshotResult, nodeID string) []store.DAGNodeAttemptRecord {
	if snap == nil || nodeID == "" {
		return nil
	}
	var out []store.DAGNodeAttemptRecord
	for _, att := range snap.Attempts {
		if att.NodeID == nodeID {
			out = append(out, att)
		}
	}
	return out
}

func dagNodeStateVisual(state string, p palette) (ui.Color, string) {
	switch tern.NodeExecState(strings.TrimSpace(state)) {
	case tern.NodeRunning, tern.NodeReady:
		return p.Accent, "RUN"
	case tern.NodeWaitingHuman:
		return p.Warning, "WAIT"
	case tern.NodeDone:
		return p.Success, "DONE"
	case tern.NodeFailed:
		return p.Danger, "FAIL"
	case tern.NodeInterrupted:
		return p.Warning, "INT"
	case tern.NodeSkipped:
		return p.TextMuted, "SKIP"
	default:
		return p.TextSubtle, "PEND"
	}
}

func dagRunStateColor(state string, p palette) ui.Color {
	switch tern.DAGRunExecState(strings.TrimSpace(state)) {
	case tern.RunRunning:
		return p.Accent
	case tern.RunWaitingHuman, tern.RunInterrupted:
		return p.Warning
	case tern.RunCompleted:
		return p.Success
	case tern.RunFailed:
		return p.Danger
	default:
		return p.TextMuted
	}
}

func dagParseJSONStringList(raw string) []string {
	var list []string
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	_ = json.Unmarshal([]byte(raw), &list)
	return list
}

func (s *desktop) renderDAGRunsDropdown(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	btnLbl := "Runs"
	if zh {
		btnLbl = "运行记录"
	}
	badgeCol := p.TextSubtle
	if d.activeRun != nil {
		badgeCol = dagRunStateColor(d.activeRun.Run.State, p)
		btnLbl = fmt.Sprintf("%s · %s", truncateRunes(d.activeRun.Run.ID, 12), d.activeRun.Run.State)
	} else if len(d.runs) > 0 {
		if zh {
			btnLbl = fmt.Sprintf("运行 (%d)", len(d.runs))
		} else {
			btnLbl = fmt.Sprintf("Runs (%d)", len(d.runs))
		}
	}

	motionTr := uiMotionTransition(p, s.reduceMotion(c))
	lblMaxW := float32(164)
	if s.dagStageWidth(c) < 1020 {
		lblMaxW = 120
	}
	runsBtn := ui.ButtonBase(c.Key("dag-runs-dropdown")).Label(btnLbl).
		Height(28).Padding(0, 9).Gap(5).Radius(radiusControl).AlignItems(ui.Center).Shrink(1).MinWidth(0).
		Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(motionTr)
	if runsBtn.Hovered() || d.runsMenuOpen {
		runsBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.55))
	}
	runsBtn.Children(func() {
		if d.activeRun != nil {
			ui.Box(c).Size(6.5, 6.5).Radius(3.5).Background(badgeCol).Shrink(0)
		} else {
			ui.Icon(c, kubai.Activity()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
		}
		ui.Text(c, btnLbl).Font(p.CodeFont).FontSize(11).FontWeight(590).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(lblMaxW).MinWidth(0).Shrink(1)
		ui.Icon(c, kubai.ChevronDown()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
	}).OnClick(func() {
		d.runsMenuOpen = !d.runsMenuOpen
		if d.runsMenuOpen {
			s.refreshDAGRuns(d.activeRunID)
		}
	})

	ui.PopoverBase(c.Key("dag-runs-dropdown-pop"), runsBtn, &d.runsMenuOpen, func(panel ui.Element) {
		panel.AttachTo(runsBtn, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
		styleLiquidMenuPanel(panel, p, s.themeWave.active)
		panel.Children(func() {
			ui.Column(c).Width(316).Gap(4).Children(func() {
				ui.Row(c).FillWidth().Padding(2, 6, 4, 6).AlignItems(ui.Center).Gap(6).Children(func() {
					hdr := "Recent DAG Runs"
					if zh {
						hdr = "最近 DAG 运行"
					}
					ui.Text(c, hdr).FontSize(11).FontWeight(630).TextColor(p.TextSubtle).Grow(1)
					hasFinished := false
					for _, r := range d.runs {
						if !isDAGRunActiveState(r.State) {
							hasFinished = true
							break
						}
					}
					if hasFinished {
						clrFinLbl := "Clear Finished"
						if zh {
							clrFinLbl = "清除已结束"
						}
						clrFinBtn := ui.ButtonBase(c.Key("dag-runs-clear-finished")).Label(clrFinLbl).
							Height(24).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer).Transition(motionTr)
						if clrFinBtn.Hovered() {
							clrFinBtn.Background(p.DangerSurface).BorderColor(p.Danger.Alpha(0.35))
						}
						clrFinBtn.Children(func() {
							fg := p.TextMuted
							if clrFinBtn.Hovered() {
								fg = p.Danger
							}
							ui.Icon(c, kubai.Trash2()).FontSize(10.5).TextColor(fg).Shrink(0)
							ui.Text(c, clrFinLbl).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
						}).OnClick(s.clearFinishedSidebarDAGRuns)
					}
					startLbl := "Run Now"
					if zh {
						startLbl = "后台运行"
					}
					lobeBtn(c, p, "dag-runs-start-headless", startLbl, btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.Play(),
						Loading:  d.startingDAGRun,
						Disabled: !s.connected || d.startingDAGRun,
					}).OnClick(func() {
						d.runsMenuOpen = false
						s.startHeadlessDAGRun()
					})
				})

				if d.activeRunID != "" {
					clrLbl := "Back to Template Edit View"
					if zh {
						clrLbl = "退出运行态（仅编辑模板）"
					}
					clrBtn := ui.ButtonBase(c.Key("dag-runs-clear-active")).Label(clrLbl).
						FillWidth().Padding(6, 8).Gap(6).Radius(7).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(motionTr)
					if clrBtn.Hovered() {
						clrBtn.Background(p.SurfaceHover)
					}
					clrBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
						ui.Text(c, clrLbl).FontSize(11.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						d.activeRunID = ""
						d.activeRun = nil
						d.runsMenuOpen = false
					})
				}

				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

				if len(d.runs) == 0 {
					empty := "No DAG runs yet. Run via CLI (`kephal flow run`) or click Run Now."
					if zh {
						empty = "暂无运行记录。可通过 CLI（kephal flow run）或点击上方「后台运行」启动。"
					}
					ui.Text(c, empty).FontSize(11).LineHeight(1.4).TextColor(p.TextSubtle).Padding(8, 8)
				} else {
					ui.Scroll(c.Key("dag-runs-list-scroll")).MaxHeight(300).FillWidth().Children(func() {
						ui.Column(c).FillWidth().Gap(2).Children(func() {
							for _, rec := range d.runs {
								r := rec
								col := dagRunStateColor(r.State, p)
								selected := d.activeRunID == r.ID
								delClicked := false
								row := ui.ButtonBase(c.Key("dag-run-item-" + r.ID)).Label(r.ID).
									FillWidth().Padding(7, 8).Gap(8).Radius(8).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(motionTr)
								if selected {
									row.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.38))
								} else if row.Hovered() {
									row.Background(p.SurfaceHover)
								}
								row.Children(func() {
									ui.Box(c).Size(7, 7).Radius(3.5).Background(col).Shrink(0)
									ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
										ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
											title := strings.TrimSpace(r.WorkflowName)
											if title == "" {
												title = r.WorkflowID
											}
											ui.Text(c, title).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
											ui.Text(c, r.State).Font(p.CodeFont).FontSize(10).FontWeight(620).TextColor(col).SingleLine().Shrink(0)
										})
										sub := fmt.Sprintf("%s · %s", r.ID, time.Unix(r.UpdatedAt, 0).Format("15:04:05"))
										if g := strings.TrimSpace(r.Goal); g != "" {
											sub = fmt.Sprintf("%s · %s", r.ID, truncateRunes(g, 26))
										}
										ui.Text(c, sub).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
									})
									delTip := "Delete run"
									if zh {
										delTip = "删除此运行记录"
									}
									delBtn := ui.ButtonBase(c.Key("dag-run-del-" + r.ID)).Label(delTip).
										Size(20, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(motionTr)
									delFg := p.TextSubtle.Alpha(0.55)
									if delBtn.Hovered() {
										delBtn.Background(p.DangerSurface)
										delFg = p.Danger
									}
									delBtn.Children(func() {
										ui.Icon(c, kubai.X()).FontSize(10.5).TextColor(delFg)
									})
									if delBtn.Clicked() {
										delClicked = true
										s.closeSidebarDAGRun(r.ID)
									}
								})
								if row.Clicked() && !delClicked {
									d.runsMenuOpen = false
									s.loadDAGRunSnapshot(r.ID, true)
								}
							}
						})
					})
				}
			})
		})
	})
}

func dagCompactModelName(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	for _, pfx := range []string{"magpie/", "anthropic/", "openai/", "google/"} {
		if strings.HasPrefix(strings.ToLower(s), pfx) {
			s = s[len(pfx):]
			break
		}
	}
	if strings.HasPrefix(strings.ToLower(s), "claude-") {
		s = s[len("claude-"):]
	}
	return truncateRunes(s, 22)
}

func dagFormatModelEffort(model, effort string) string {
	m := dagCompactModelName(model)
	e := strings.TrimSpace(effort)
	if strings.EqualFold(e, "default") {
		e = ""
	}
	if m != "" && e != "" {
		return m + " · " + e
	}
	if m != "" {
		return m
	}
	return e
}

func dagAgentDisplayLabel(runner string, zh bool) string {
	switch strings.ToLower(strings.TrimSpace(runner)) {
	case "claude":
		return "Claude Code"
	case "pi":
		return "Pi Agent"
	case "codex":
		return "Codex"
	case "agy", "antigravity":
		return "AGY"
	case "dim":
		return "DimAgent"
	case "shell":
		if zh {
			return "Shell 脚本"
		}
		return "Shell"
	case "human":
		if zh {
			return "人工门禁"
		}
		return "Human Gate"
	case "mude-1.0":
		return "Mu 1.0"
	case "openjev-9b":
		return "Jev-9B"
	default:
		if strings.TrimSpace(runner) == "" {
			return "Agent"
		}
		return strings.TrimSpace(runner)
	}
}

func dagCallerDisplayInfo(snap *app.DAGRunSnapshotResult, zh bool) (runtimeID, title, agentPill, modelEffort, channelLabel, threadID string) {
	if snap == nil {
		return "", "", "", "", "", ""
	}
	callerKind := strings.ToLower(strings.TrimSpace(snap.Run.CallerKind))
	switch callerKind {
	case "mcp":
		channelLabel = "MCP · flow_run"
	case "gui":
		if zh {
			channelLabel = "GUI 手动运行"
		} else {
			channelLabel = "GUI Launch"
		}
	default:
		channelLabel = "CLI · flow run"
	}

	if c := snap.Caller; c != nil {
		runtimeID = strings.ToLower(strings.TrimSpace(c.Runtime))
		threadID = strings.TrimSpace(c.ThreadID)
		modelEffort = dagFormatModelEffort(c.Model, c.Effort)
		if runtimeID != "" {
			agentPill = dagAgentDisplayLabel(runtimeID, zh)
			title = strings.TrimSpace(c.Title)
			if title == "" {
				if zh {
					title = agentPill + " 主控"
				} else {
					title = agentPill + " Master"
				}
			}
			return
		}
	}

	switch callerKind {
	case "mcp":
		if zh {
			title = "MCP 主控调度"
			agentPill = "外部 MCP Agent"
		} else {
			title = "MCP Orchestrator"
			agentPill = "MCP Agent"
		}
	case "gui":
		if zh {
			title = "桌面手动调度"
			agentPill = "Kephal GUI"
		} else {
			title = "Desktop Launch"
			agentPill = "Kephal GUI"
		}
	default:
		if zh {
			title = "CLI 终端主控"
			agentPill = "CLI 命令行"
		} else {
			title = "CLI Orchestrator"
			agentPill = "CLI"
		}
	}
	return
}

func (s *desktop) dagNodeLiveAgentMeta(n app.DAGNode) (runtimeID, fullModel, effort string) {
	runtimeID = strings.ToLower(strings.TrimSpace(n.Runner))
	if runtimeID == "" {
		runtimeID = "claude"
	}
	if s.workbench.dag.activeRun != nil && s.workbench.dag.activeRun.NodeAgents != nil {
		if m, ok := s.workbench.dag.activeRun.NodeAgents[n.ID]; ok {
			if strings.TrimSpace(m.Runtime) != "" {
				runtimeID = strings.ToLower(strings.TrimSpace(m.Runtime))
			}
			fullModel = strings.TrimSpace(m.Model)
			effort = strings.TrimSpace(m.Effort)
		}
	}
	// Without live run metadata, show the node's own model/effort pin.
	if fullModel == "" {
		fullModel = strings.TrimSpace(n.Model)
	}
	if effort == "" {
		effort = strings.TrimSpace(string(n.Effort))
	}
	return runtimeID, fullModel, effort
}

func (s *desktop) renderDAGMasterInspectorPanel(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	snap := d.activeRun
	if snap == nil {
		return
	}
	rtID, title, agentPill, modelEffort, channelLbl, threadID := dagCallerDisplayInfo(snap, zh)
	fullModel := ""
	fullEffort := ""
	if snap.Caller != nil {
		fullModel = strings.TrimSpace(snap.Caller.Model)
		fullEffort = strings.TrimSpace(snap.Caller.Effort)
	}
	masterCol := ui.Hex("#6366F1")
	if p.Dark {
		masterCol = ui.Hex("#A5B4FC")
	}

	ui.Row(c).FillWidth().Height(42).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		if slug := aiBrandSlug(cliLogoID(rtID)); slug != "" {
			if svg, _ := brandSVG(slug, true); svg != nil {
				ui.Icon(c, svg).FontSize(14).TextColor(masterCol).Shrink(0)
			}
		} else {
			ui.Icon(c, kubai.Cpu()).FontSize(13.5).TextColor(masterCol).Shrink(0)
		}
		hdr := "Master Controller"
		if zh {
			hdr = "主控调度 Agent"
		}
		ui.Text(c, hdr).FontSize(13).FontWeight(640).TextColor(p.Text).Grow(1).SingleLine()
		cls := ui.ButtonBase(c.Key("dag-master-insp-close")).Label("Close").Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer)
		if cls.Hovered() {
			cls.Background(p.SurfaceHover)
		}
		cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(12.5).TextColor(p.TextMuted) }).
			OnClick(func() { d.selectedNodeID = "" })
	})

	ui.Scroll(c.Key("dag-master-insp-scroll")).Grow(1).FillWidth().MinHeight(0).Children(func() {
		ui.Column(c).FillWidth().Padding(14, 14).Gap(12).Children(func() {
			ui.Column(c).FillWidth().Padding(10, 11).Gap(6).Radius(9).
				Background(p.Surface).Border(1, masterCol.Alpha(0.40)).Children(func() {
				ui.Text(c, title).FontSize(13).FontWeight(650).TextColor(p.Text)
				ui.Row(c).FillWidth().Wrap().Gap(6).AlignItems(ui.Center).Children(func() {
					nebulaStatusPill(c, agentPill, masterCol)
					if modelEffort != "" {
						nebulaStatusPill(c, modelEffort, p.Accent)
					}
					nebulaStatusPill(c, channelLbl, p.TextSubtle)
				})
				if fullModel != "" {
					lbl := "Model: " + fullModel
					if zh {
						lbl = "完整模型: " + fullModel
					}
					if fullEffort != "" {
						lbl += " (" + fullEffort + ")"
					}
					ui.Text(c, lbl).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted)
				}
				ui.Text(c, "Run ID: "+snap.Run.ID+" · "+snap.Run.State).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle)
			})

			if g := strings.TrimSpace(snap.Run.Goal); g != "" {
				ui.Column(c).FillWidth().Gap(4).Children(func() {
					gHdr := "Dispatched Goal"
					if zh {
						gHdr = "主控下发目标 (Goal)"
					}
					ui.Text(c, gHdr).FontSize(11).FontWeight(620).TextColor(p.TextSubtle)
					ui.Text(c, g).FontSize(11.5).LineHeight(1.45).TextColor(p.Text).Padding(8, 10).Radius(8).Background(p.Surface).Border(1, p.BorderSubtle)
				})
			}

			// Summary of worker agents inside this DAG run
			ui.Column(c).FillWidth().Gap(5).Children(func() {
				wHdr := "Orchestrated DAG Nodes"
				if zh {
					wHdr = "所调度的 DAG 节点 Agent"
				}
				ui.Text(c, wHdr).FontSize(11).FontWeight(620).TextColor(p.TextSubtle)
				for _, n := range d.workflow.Nodes {
					nrt, nmod, neff := s.dagNodeLiveAgentMeta(n)
					line := fmt.Sprintf("%s → %s", n.Title, dagAgentDisplayLabel(nrt, zh))
					if me := dagFormatModelEffort(nmod, neff); me != "" {
						line += " (" + me + ")"
					}
					ui.Text(c.Key("dag-master-worker-"+n.ID), line).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).Padding(5, 8).Radius(6).Background(p.Surface)
				}
			})

			if threadID != "" {
				btnLbl := "Open Master Conversation (Desktop) →"
				if zh {
					btnLbl = "在桌面模式打开主控对话 →"
				}
				lobeBtn(c, p, "dag-master-open-thread", btnLbl, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.MessageSquare(),
				}).FillWidth().OnClick(func() {
					s.openDAGNodeThread(threadID, snap.Run.ProjectID)
				})
			}
		})
	})
}

func (s *desktop) renderDAGRunFloatingBanner(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	wantOpen := d.activeRun != nil
	if wantOpen {
		d.lastBannerRun = d.activeRun
	}
	prog, vis := d.runBannerAnim.eval(
		c,
		wantOpen,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !vis {
		return
	}
	snap := d.activeRun
	if snap == nil {
		snap = d.lastBannerRun
	}
	if snap == nil {
		return
	}
	motionTr := uiMotionTransition(p, reduceMotion)
	st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
	col := dagRunStateColor(snap.Run.State, p)
	doneCount := 0
	for _, ns := range snap.Nodes {
		if ns.State == string(tern.NodeDone) || ns.State == string(tern.NodeSkipped) {
			doneCount++
		}
	}
	callerRT, _, callerAgentPill, callerME, _, callerThreadID := dagCallerDisplayInfo(snap, zh)
	masterCol := ui.Hex("#6366F1")
	if p.Dark {
		masterCol = ui.Hex("#A5B4FC")
	}

	canvasW := d.lastCanvasRect.W
	if canvasW <= 50 {
		canvasW = s.dagStageWidth(c)
	}
	bannerTop := float32(12)
	if canvasW < 860 {
		bannerTop = 54
	}
	bar := ui.Row(c.Key("dag-live-run-banner")).Absolute().Right(14).Top(bannerTop).ZIndex(10).
		Height(34).MaxWidth(max(float32(220), canvasW-28)).Padding(0, 10).Gap(7).Radius(radiusShell).AlignItems(ui.Center).Clip().IgnoreInput(!wantOpen).
		Background(p.PanelOpaque).Border(1, col.Alpha(0.55)).Shadow(0, 8, 22, 0, p.Shadow.Alpha(0.20))
	if prog < 0.999 {
		bar.Translate(0, -12*(1-prog)).Opacity(prog)
	}
	bar.Children(func() {
		ui.Box(c).Size(7, 7).Radius(3.5).Background(col).Shrink(0)
		ui.Text(c, snap.Run.ID).Font(p.CodeFont).FontSize(11).FontWeight(620).TextColor(p.Text).SingleLine()

		// Master Controller quick pill (clickable when linked to a Kephal thread)
		masterTxt := callerAgentPill
		if callerME != "" {
			masterTxt += " · " + callerME
		}
		if zh {
			masterTxt = "主控: " + masterTxt
		} else {
			masterTxt = "Master: " + masterTxt
		}
		mBtn := ui.ButtonBase(c.Key("dag-live-run-master-pill")).Label(masterTxt).
			Height(22).Padding(0, 7).Gap(4).Radius(5.5).AlignItems(ui.Center).
			Background(masterCol.Alpha(0.13)).Border(1, masterCol.Alpha(0.35)).Cursor(ui.CursorPointer).Transition(motionTr)
		mBtn.Children(func() {
			if slug := aiBrandSlug(cliLogoID(callerRT)); slug != "" {
				if svg, _ := brandSVG(slug, true); svg != nil {
					ui.Icon(c, svg).FontSize(10.5).TextColor(masterCol).Shrink(0)
				}
			}
			ui.Text(c, truncateRunes(masterTxt, 32)).Font(p.CodeFont).FontSize(10).FontWeight(620).TextColor(masterCol).SingleLine()
		}).OnClick(func() {
			if !wantOpen {
				return
			}
			if callerThreadID != "" {
				s.openDAGNodeThread(callerThreadID, snap.Run.ProjectID)
			} else {
				d.selectedNodeID = dagMasterNodeID
				d.selectedEdgeIdx = -1
			}
		})

		nebulaStatusPill(c, fmt.Sprintf("%s · %d/%d", snap.Run.State, doneCount, len(snap.Nodes)), col)
		isoLabel, isoWarn := dagIsolationChip(snap.Isolation, zh)
		s.sandboxChip(c, p, "dag-live-run-isolation", isoLabel, isoWarn, strings.Join(snap.Warnings, "\n"))
		if st == tern.RunRunning || st == tern.RunWaitingHuman {
			canLbl := "Cancel"
			if zh {
				canLbl = "取消"
			}
			cBtn := ui.ButtonBase(c.Key("dag-live-run-cancel")).Label(canLbl).
				Height(22).Padding(0, 7).Radius(5.5).Center().Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.35)).Cursor(ui.CursorPointer).Transition(motionTr)
			cBtn.Children(func() {
				ui.Text(c, canLbl).FontSize(10.5).FontWeight(600).TextColor(p.Danger).SingleLine()
			}).OnClick(func() {
				if !wantOpen {
					return
				}
				var out app.DAGRunSnapshotResult
				s.call("dag.run.cancel", app.DAGRunCancelParams{RunID: snap.Run.ID, Reason: "cancelled from GUI"}, &out, func(err error) {
					if err == nil {
						d.activeRun = &out
						s.refreshDAGRuns(snap.Run.ID)
					}
				})
			})
		}
		cls := ui.ButtonBase(c.Key("dag-live-run-dismiss")).Label("Close").Size(20, 20).Radius(5).Center().Cursor(ui.CursorPointer).Transition(motionTr)
		if cls.Hovered() {
			cls.Background(p.SurfaceHover)
		}
		cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted) }).OnClick(func() {
			if !wantOpen {
				return
			}
			d.activeRunID = ""
			d.activeRun = nil
		})
	})
}

func (s *desktop) renderDAGNodeRunSection(c *ui.Context, p palette, zh bool, node app.DAGNode) {
	d := &s.workbench.dag
	ns, ok := dagNodeRunState(d.activeRun, node.ID)
	if !ok {
		return
	}
	col, _ := dagNodeStateVisual(ns.State, p)
	motionTr := uiMotionTransition(p, s.reduceMotion(c))
	attempts := dagNodeAttemptsFor(d.activeRun, node.ID)

	ui.Column(c).FillWidth().Padding(9, 10).Gap(7).Radius(9).
		Background(p.Surface).Border(1, col.Alpha(0.38)).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			hdr := "Live Execution"
			if zh {
				hdr = "实时运行状态"
			}
			ui.Box(c).Size(6.5, 6.5).Radius(3.5).Background(col).Shrink(0)
			ui.Text(c, hdr).FontSize(11).FontWeight(640).TextColor(col).Grow(1)
			meta := fmt.Sprintf("%s · iter %d · att %d", ns.State, ns.Iterations, ns.Attempts)
			if node.MaxLoops > 1 {
				meta = fmt.Sprintf("%s · iter %d/%d · att %d", ns.State, ns.Iterations, node.MaxLoops, ns.Attempts)
			}
			ui.Text(c, meta).Font(p.CodeFont).FontSize(10).FontWeight(600).TextColor(p.TextMuted).SingleLine()
		})

		if ns.State == string(tern.NodeWaitingHuman) {
			if hg, ok := dagWaitingHumanForNode(d.activeRun, d.workflow, node.ID); ok {
				s.renderDAGHumanGateCardBody(c, p, zh, "insp-"+node.ID, hg)
			}
		}

		// Explicit Node Agent + Model + Effort info strip
		nrt, nmod, neff := s.dagNodeLiveAgentMeta(node)
		agentInfo := dagAgentDisplayLabel(nrt, zh)
		if nmod != "" {
			agentInfo += " · " + nmod
		}
		if neff != "" && !strings.EqualFold(neff, "default") {
			agentInfo += " (" + neff + ")"
		}
		ui.Row(c).FillWidth().Padding(5, 8).Gap(6).Radius(6).AlignItems(ui.Center).
			Background(p.PanelOpaque).Border(1, p.BorderSubtle).Children(func() {
			if slug := aiBrandSlug(cliLogoID(nrt)); slug != "" && nrt != "shell" && nrt != "human" {
				if svg, _ := brandSVG(slug, true); svg != nil {
					ui.Icon(c, svg).FontSize(11.5).TextColor(p.Accent).Shrink(0)
				}
			}
			lbl := "Agent: " + agentInfo
			if zh {
				lbl = "执行 Agent: " + agentInfo
			}
			ui.Text(c, lbl).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…")
		})

		if ports := dagParseJSONStringList(ns.LastPortsJSON); len(ports) > 0 {
			ui.Text(c, fmt.Sprintf("ports: %s", strings.Join(ports, ", "))).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted)
		}
		if sum := strings.TrimSpace(ns.LastSummary); sum != "" {
			ui.Text(c, truncateRunes(sum, 140)).FontSize(11).LineHeight(1.4).TextColor(p.Text)
		}

		for _, a := range attempts {
			att := a
			attCol, _ := dagNodeStateVisual(att.State, p)
			ui.Column(c.Key(fmt.Sprintf("dag-att-%s-%d", node.ID, att.Attempt))).FillWidth().Padding(6, 8).Gap(4).Radius(7).
				Background(p.PanelOpaque).Border(1, p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
					ui.Text(c, fmt.Sprintf("#%d (iter %d)", att.Attempt, att.Iteration)).Font(p.CodeFont).FontSize(10.5).FontWeight(620).TextColor(p.Text).Grow(1)
					ui.Text(c, att.State).Font(p.CodeFont).FontSize(10).FontWeight(600).TextColor(attCol).SingleLine()
				})
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
					runner := strings.ToLower(strings.TrimSpace(node.Runner))
					hasThread := strings.TrimSpace(att.ThreadID) != ""
					primaryCLI := s.workbench.cliMode || !hasThread
					primaryLbl := "Desktop →"
					if primaryCLI {
						primaryLbl = "Terminal →"
						if zh {
							primaryLbl = "终端打开 →"
						}
					} else if zh {
						primaryLbl = "桌面打开 →"
					}
					pb := ui.ButtonBase(c.Key(fmt.Sprintf("dag-att-open-%s-%d", node.ID, att.Attempt))).Label(primaryLbl).
						Height(21).Padding(0, 7).Radius(5).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.38)).Cursor(ui.CursorPointer).Transition(motionTr)
					pb.Children(func() {
						ui.Text(c, primaryLbl).FontSize(10).FontWeight(620).TextColor(p.Accent).SingleLine()
					}).OnClick(func() {
						if primaryCLI {
							s.openDAGNodeInTerminal(d.activeRun.Run.ID, node.ID, att.Attempt, "logs")
						} else {
							s.openDAGNodeThread(att.ThreadID, d.activeRun.Run.ProjectID)
						}
					})

					if primaryCLI && hasThread {
						altLbl := "Desktop"
						if zh {
							altLbl = "桌面"
						}
						ab := ui.ButtonBase(c.Key(fmt.Sprintf("dag-att-alt-%s-%d", node.ID, att.Attempt))).Label(altLbl).
							Height(21).Padding(0, 6).Radius(5).Center().Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer).Transition(motionTr)
						ab.Children(func() {
							ui.Text(c, altLbl).FontSize(10).FontWeight(560).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.openDAGNodeThread(att.ThreadID, d.activeRun.Run.ProjectID)
						})
					} else if !primaryCLI {
						altLbl := "Terminal"
						if zh {
							altLbl = "终端"
						}
						ab := ui.ButtonBase(c.Key(fmt.Sprintf("dag-att-alt-%s-%d", node.ID, att.Attempt))).Label(altLbl).
							Height(21).Padding(0, 6).Radius(5).Center().Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer).Transition(motionTr)
						ab.Children(func() {
							ui.Text(c, altLbl).FontSize(10).FontWeight(560).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.openDAGNodeInTerminal(d.activeRun.Run.ID, node.ID, att.Attempt, "logs")
						})
					}

					if runner == "pi" || runner == "claude" || runner == "codex" {
						attLbl := "Attach CLI"
						if runner == "pi" {
							if zh {
								attLbl = "重连 Pi"
							} else {
								attLbl = "Attach Pi"
							}
						} else if zh {
							attLbl = "重连 CLI"
						}
						rb := ui.ButtonBase(c.Key(fmt.Sprintf("dag-att-attach-%s-%d", node.ID, att.Attempt))).Label(attLbl).
							Height(21).Padding(0, 6).Radius(5).Center().Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer).Transition(motionTr)
						rb.Children(func() {
							ui.Text(c, attLbl).FontSize(10).FontWeight(560).TextColor(p.Text).SingleLine()
						}).OnClick(func() {
							s.openDAGNodeInTerminal(d.activeRun.Run.ID, node.ID, att.Attempt, "attach")
						})
					}
				})
				if att.Summary != "" {
					ui.Text(c, truncateRunes(att.Summary, 100)).FontSize(10.5).LineHeight(1.35).TextColor(p.TextMuted)
				}
				if att.Error != "" {
					ui.Text(c, truncateRunes(att.Error, 100)).Font(p.CodeFont).FontSize(10).TextColor(p.Danger)
				}
			})
		}
	})
}

type dagHumanGateInfo struct {
	RunID             string
	NodeID            string
	NodeTitle         string
	Ports             []string
	UpstreamSummaries []string
	ArtifactPaths     []string
}

func dagWaitingHumanInfo(snap *app.DAGRunSnapshotResult, wf app.DAGWorkflow) (dagHumanGateInfo, bool) {
	if snap == nil {
		return dagHumanGateInfo{}, false
	}
	for _, ns := range snap.Nodes {
		if ns.State == string(tern.NodeWaitingHuman) {
			return dagWaitingHumanForNode(snap, wf, ns.NodeID)
		}
	}
	return dagHumanGateInfo{}, false
}

func dagWaitingHumanForNode(snap *app.DAGRunSnapshotResult, wf app.DAGWorkflow, nodeID string) (dagHumanGateInfo, bool) {
	if snap == nil || nodeID == "" {
		return dagHumanGateInfo{}, false
	}
	// Prefer the run's persisted workflow snapshot if present.
	effWF := wf
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
		var rw tern.ResolvedWorkflow
		if err := json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw); err == nil && len(rw.Workflow.Nodes) > 0 {
			effWF = rw.Workflow
		}
	}

	var targetNode *app.DAGNode
	nodeTitles := make(map[string]string, len(effWF.Nodes))
	for i := range effWF.Nodes {
		n := &effWF.Nodes[i]
		title := strings.TrimSpace(n.Title)
		if title == "" {
			title = n.ID
		}
		nodeTitles[n.ID] = title
		if n.ID == nodeID {
			targetNode = n
		}
	}

	info := dagHumanGateInfo{
		RunID:     snap.Run.ID,
		NodeID:    nodeID,
		NodeTitle: nodeID,
		Ports:     []string{"approved", "rejected"},
	}
	if targetNode != nil {
		if t := strings.TrimSpace(targetNode.Title); t != "" {
			info.NodeTitle = t
		}
		if outs := dagNodeOutputs(*targetNode); len(outs) > 0 {
			info.Ports = outs
		}
	}

	// Collect direct upstream node IDs targeting this gate node.
	var upIDs []string
	for _, e := range effWF.Edges {
		if e.To == nodeID && e.From != "" && !slices.Contains(upIDs, e.From) {
			upIDs = append(upIDs, e.From)
		}
	}

	// Pick latest done attempt per upstream node (or all done attempts if none wired).
	latestByNode := map[string]store.DAGNodeAttemptRecord{}
	for _, att := range snap.Attempts {
		if att.State != string(tern.NodeDone) {
			continue
		}
		if len(upIDs) > 0 && !slices.Contains(upIDs, att.NodeID) {
			continue
		}
		if prev, ok := latestByNode[att.NodeID]; !ok || att.Attempt > prev.Attempt {
			latestByNode[att.NodeID] = att
		}
	}
	appendArtifact := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if snap.Run.RunDir != "" && !filepath.IsAbs(p) {
			p = filepath.Join(snap.Run.RunDir, p)
		}
		if !slices.Contains(info.ArtifactPaths, p) {
			info.ArtifactPaths = append(info.ArtifactPaths, p)
		}
	}
	order := upIDs
	if len(order) == 0 {
		for nid := range latestByNode {
			order = append(order, nid)
		}
	}
	for _, uid := range order {
		att, ok := latestByNode[uid]
		if !ok {
			continue
		}
		label := nodeTitles[uid]
		if label == "" {
			label = uid
		}
		if sum := strings.TrimSpace(att.Summary); sum != "" {
			info.UpstreamSummaries = append(info.UpstreamSummaries, fmt.Sprintf("[%s] %s", label, truncateRunes(sum, 160)))
		}
		if att.OutputRel != "" {
			appendArtifact(att.OutputRel)
		}
		for _, ap := range dagParseJSONStringList(att.ArtifactsJSON) {
			appendArtifact(ap)
		}
	}
	if len(info.ArtifactPaths) == 0 && strings.TrimSpace(snap.Run.RunDir) != "" {
		appendArtifact(filepath.Join(snap.Run.RunDir, "run.json"))
	}
	return info, true
}

func (s *desktop) resolveDAGHumanGate(runID, nodeID, port string) {
	if s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	if d.resolvingHuman {
		return
	}
	d.resolvingHuman = true
	note := strings.TrimSpace(d.humanNoteDraft)
	var out app.DAGRunSnapshotResult
	s.call("dag.run.resolve", app.DAGRunResolveParams{
		RunID:  runID,
		NodeID: nodeID,
		Port:   port,
		Note:   note,
	}, &out, func(err error) {
		d.resolvingHuman = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		d.humanNoteDraft = ""
		d.activeRun = &out
		s.refreshDAGRuns(runID)
		if s.isZH() {
			s.pushSaveToast("已提交人工门禁决策：" + port)
		} else {
			s.pushSaveToast("Human gate resolved: " + port)
		}
	})
}

func (s *desktop) renderDAGHumanGateOverlay(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	hg, ok := dagWaitingHumanInfo(d.activeRun, d.workflow)
	// If the inspector is already open on this exact waiting_human node, avoid duplicating the full card.
	wantOpen := ok && d.selectedNodeID != hg.NodeID
	if wantOpen {
		hgCopy := hg
		d.lastHumanGate = &hgCopy
	}
	prog, vis := d.humanGateAnim.eval(
		c,
		wantOpen,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !vis {
		return
	}
	if !wantOpen {
		if d.lastHumanGate == nil {
			return
		}
		hg = *d.lastHumanGate
	}
	canvasW := d.lastCanvasRect.W
	if canvasW <= 50 {
		canvasW = s.dagStageWidth(c)
	}
	card := ui.Column(c.Key("dag-human-gate-overlay")).Absolute().Right(14).Top(54).ZIndex(12).
		Width(min(float32(348), max(float32(220), canvasW-28))).Padding(12, 13).Gap(8).Radius(radiusShell).IgnoreInput(!wantOpen).
		Background(p.PanelOpaque).Border(1.5, p.Warning.Alpha(0.75)).Shadow(0, 12, 28, 0, p.Shadow.Alpha(0.28))
	if prog < 0.999 {
		card.Translate(14*(1-prog), -8*(1-prog)).Opacity(prog)
	}
	card.Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Children(func() {
			ui.Box(c).Size(8, 8).Radius(4).Background(p.Warning).Shrink(0)
			hdr := "Human Gate Approval"
			if zh {
				hdr = "人工门禁待审批"
			}
			ui.Text(c, hdr).FontSize(12).FontWeight(650).TextColor(p.Warning).Grow(1)
			ui.Text(c, fmt.Sprintf("%s · %s", hg.NodeID, truncateRunes(hg.NodeTitle, 18))).
				Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Shrink(0)
		})
		s.renderDAGHumanGateCardBody(c, p, zh, "overlay-"+hg.NodeID, hg)
	})
}

func (s *desktop) renderDAGHumanGateCardBody(c *ui.Context, p palette, zh bool, keyPrefix string, hg dagHumanGateInfo) {
	d := &s.workbench.dag

	// Upstream summary
	upHdr := "Upstream Summary"
	if zh {
		upHdr = "上游执行摘要"
	}
	ui.Column(c).FillWidth().Gap(3).Children(func() {
		ui.Text(c, upHdr).FontSize(10.5).FontWeight(620).TextColor(p.TextSubtle)
		if len(hg.UpstreamSummaries) == 0 {
			fallback := "Waiting for human decision to continue this workflow."
			if zh {
				fallback = "等待人工选择出口以继续执行。"
			}
			if d.activeRun != nil && strings.TrimSpace(d.activeRun.Run.Goal) != "" {
				fallback = truncateRunes(d.activeRun.Run.Goal, 140)
			}
			ui.Text(c, fallback).FontSize(11).LineHeight(1.4).TextColor(p.Text)
		} else {
			for idx, sum := range hg.UpstreamSummaries {
				ui.Text(c.Key(fmt.Sprintf("%s-up-%d", keyPrefix, idx)), sum).
					FontSize(11).LineHeight(1.4).TextColor(p.Text)
			}
		}
	})

	// Artifact paths
	if len(hg.ArtifactPaths) > 0 {
		artHdr := "Artifacts"
		if zh {
			artHdr = "产物路径"
		}
		ui.Column(c).FillWidth().Gap(2).Padding(6, 8).Radius(7).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
			ui.Text(c, artHdr).FontSize(10).FontWeight(620).TextColor(p.TextSubtle)
			for idx, ap := range hg.ArtifactPaths {
				if idx >= 4 {
					break
				}
				ui.Text(c.Key(fmt.Sprintf("%s-art-%d", keyPrefix, idx)), ap).
					Font(p.CodeFont).FontSize(10).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
			}
		})
	}

	// Operator note input
	notePH := "Optional decision note…"
	if zh {
		notePH = "可选审批备注…"
	}
	noteBox := ui.Row(c).FillWidth().Height(30).Padding(0, 9).AlignItems(ui.Center)
	styleGlassField(noteBox, p, false)
	noteBox.Children(func() {
		glassTextInput(c.Key(keyPrefix+"-human-note"), p, &d.humanNoteDraft).
			Placeholder(notePH).PlaceholderColor(p.TextSubtle).
			Label(notePH).Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
	})

	// One action button per declared output port
	ui.Row(c).FillWidth().Wrap().Gap(6).Children(func() {
		for idx, portName := range hg.Ports {
			pt := portName
			variant := action.Default
			if idx == 0 {
				variant = action.Primary
			}
			lobeBtn(c, p, keyPrefix+"-port-"+pt, pt, btnOpts{
				Variant:  variant,
				Size:     ltheme.Small,
				Loading:  d.resolvingHuman,
				Disabled: !s.connected || d.resolvingHuman,
			}).OnClick(func() {
				s.resolveDAGHumanGate(hg.RunID, hg.NodeID, pt)
			})
		}
	})
}

func (s *desktop) validateDAGWorkflowLocal() []tern.ValidationError {
	d := &s.workbench.dag
	allPlugins := append(slices.Clone(tern.BuiltinNodePlugins()), d.plugins...)
	rw, err := tern.ResolveWorkflow(d.workflow, allPlugins)
	if err != nil {
		return []tern.ValidationError{{Code: "resolve_error", Message: err.Error()}}
	}
	return tern.ValidateWorkflow(rw)
}

func dagHasNodeValidationErr(errs []tern.ValidationError, nodeID string) bool {
	if nodeID == "" {
		return false
	}
	for _, ve := range errs {
		if ve.NodeID == nodeID {
			return true
		}
	}
	return false
}

func dagHasEdgeValidationErr(errs []tern.ValidationError, from, to string) bool {
	if from == "" || to == "" {
		return false
	}
	for _, ve := range errs {
		if ve.EdgeFrom == from && ve.EdgeTo == to {
			return true
		}
	}
	return false
}

func (s *desktop) focusDAGValidationError(ve tern.ValidationError) {
	d := &s.workbench.dag
	if ve.NodeID != "" {
		d.selectedNodeID = ve.NodeID
		d.selectedEdgeIdx = -1
		for _, n := range d.workflow.Nodes {
			if n.ID == ve.NodeID && d.lastCanvasRect.W > 0 && d.lastCanvasRect.H > 0 {
				sc := d.scale
				if sc <= 0 {
					sc = 1
				}
				toPanX := d.lastCanvasRect.W*0.5 - (n.X+dagNodeW*0.5)*sc
				toPanY := d.lastCanvasRect.H*0.5 - (n.Y+dagNodeHeight(n)*0.5)*sc
				if d.cameraInitialized {
					d.camAnim = dagCameraAnim{
						pending:   true,
						fromPanX:  d.panX,
						fromPanY:  d.panY,
						fromScale: sc,
						toPanX:    toPanX,
						toPanY:    toPanY,
						toScale:   sc,
					}
				} else {
					d.panX = toPanX
					d.panY = toPanY
				}
				break
			}
		}
		return
	}
	if ve.EdgeFrom != "" && ve.EdgeTo != "" {
		for idx, e := range d.workflow.Edges {
			if e.From == ve.EdgeFrom && e.To == ve.EdgeTo {
				d.selectedNodeID = ""
				d.selectedEdgeIdx = idx
				return
			}
		}
	}
}

func (s *desktop) markCycleEdgeAsBackEdge(edgeIdx int) {
	d := &s.workbench.dag
	if edgeIdx < 0 || edgeIdx >= len(d.workflow.Edges) {
		return
	}
	d.workflow.Edges[edgeIdx].BackEdge = true
	toID := d.workflow.Edges[edgeIdx].To
	for i := range d.workflow.Nodes {
		if d.workflow.Nodes[i].ID == toID && d.workflow.Nodes[i].MaxLoops <= 0 {
			d.workflow.Nodes[i].MaxLoops = 3
		}
	}
	d.cyclePromptEdgeIdx = -1
	d.dirty = true
	s.saveDAGWorkflow(false)
}

func (s *desktop) renderDAGValidationOverlay(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	wantOpen := len(d.validationErrs) > 0
	if wantOpen {
		d.lastValidationErrs = slices.Clone(d.validationErrs)
	}
	prog, vis := d.validationAnim.eval(
		c,
		wantOpen,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !vis {
		return
	}
	errs := d.validationErrs
	if len(errs) == 0 {
		errs = d.lastValidationErrs
	}
	if len(errs) == 0 {
		return
	}
	canvasW := d.lastCanvasRect.W
	if canvasW <= 50 {
		canvasW = s.dagStageWidth(c)
	}
	motionTr := uiMotionTransition(p, reduceMotion)
	panel := ui.Column(c.Key("dag-validation-overlay")).Absolute().Left(14).Top(56).ZIndex(11).
		MaxWidth(min(float32(520), max(float32(220), canvasW-28))).Padding(9, 11).Gap(6).Radius(radiusShell).IgnoreInput(!wantOpen).
		Background(p.PanelOpaque).Border(1.2, p.Danger.Alpha(0.65)).Shadow(0, 8, 22, 0, p.Shadow.Alpha(0.22))
	if prog < 0.999 {
		panel.Translate(0, -10*(1-prog)).Opacity(prog)
	}
	panel.Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			ui.Icon(c, kubai.ShieldAlert()).FontSize(12.5).TextColor(p.Danger).Shrink(0)
			hdr := fmt.Sprintf("Workflow Validation (%d)", len(errs))
			if zh {
				hdr = fmt.Sprintf("工作流校验未通过（%d 项）", len(errs))
			}
			ui.Text(c, hdr).FontSize(11.5).FontWeight(640).TextColor(p.Danger).Grow(1)
			if wantOpen && d.cyclePromptEdgeIdx >= 0 && d.cyclePromptEdgeIdx < len(d.workflow.Edges) {
				beLbl := "Mark as Back-Edge"
				if zh {
					beLbl = "标为回环边"
				}
				idx := d.cyclePromptEdgeIdx
				lobeBtn(c, p, "dag-cycle-mark-backedge", beLbl, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
				}).OnClick(func() {
					s.markCycleEdgeAsBackEdge(idx)
				})
			}
			cls := ui.ButtonBase(c.Key("dag-val-dismiss")).Label("Dismiss").Size(20, 20).Radius(5).Center().Cursor(ui.CursorPointer).Transition(motionTr)
			if cls.Hovered() {
				cls.Background(p.SurfaceHover)
			}
			cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted) }).OnClick(func() {
				if !wantOpen {
					return
				}
				d.validationErrs = nil
				d.cyclePromptEdgeIdx = -1
			})
		})
		for idx, verr := range errs {
			if idx >= 4 {
				break
			}
			ve := verr
			loc := ""
			if ve.NodeID != "" {
				loc = fmt.Sprintf("[%s] ", ve.NodeID)
			} else if ve.EdgeFrom != "" && ve.EdgeTo != "" {
				loc = fmt.Sprintf("[%s→%s] ", ve.EdgeFrom, ve.EdgeTo)
			}
			row := ui.ButtonBase(c.Key(fmt.Sprintf("dag-val-err-%d", idx))).Label(ve.Message).
				FillWidth().Padding(5, 7).Gap(6).Radius(6).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
				Background(p.DangerSurface).Transition(motionTr)
			row.Children(func() {
				ui.Text(c, loc+ve.Message).FontSize(11).LineHeight(1.35).TextColor(p.Text).Grow(1)
			}).OnClick(func() {
				if wantOpen {
					s.focusDAGValidationError(ve)
				}
			})
		}
	})
}

func (s *desktop) refreshDAGCatalog() {
	if s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	var cat tern.Catalog
	s.callQuiet("dag.catalog.list", app.DAGCatalogListParams{
		ProjectID: s.activeBoardProjectID(),
	}, &cat, func(err error) {
		if err != nil {
			return
		}
		d.untrustedPkgs = cat.SkippedUntrusted
	})
}

func (s *desktop) renderDAGUntrustedPill(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	wantOpen := len(d.untrustedPkgs) > 0
	if wantOpen {
		d.lastUntrustedCount = len(d.untrustedPkgs)
	}
	prog, vis := d.untrustedPillAnim.eval(
		c,
		wantOpen,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !vis {
		return
	}
	cnt := len(d.untrustedPkgs)
	if cnt == 0 {
		cnt = d.lastUntrustedCount
	}
	lbl := fmt.Sprintf("Untrusted (%d)", cnt)
	if zh {
		lbl = fmt.Sprintf("未信任包 (%d)", cnt)
	}
	btn := ui.ButtonBase(c.Key("dag-untrusted-pill")).Label(lbl).
		Height(28).Padding(0, 9).Gap(5).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).IgnoreInput(!wantOpen).
		Background(p.Warning.Alpha(0.14)).Border(1, p.Warning.Alpha(0.45)).Cursor(ui.CursorPointer).
		Transition(uiMotionTransition(p, reduceMotion))
	if prog < 0.999 {
		sc := 0.92 + 0.08*prog
		btn.Scale(sc, sc).Opacity(prog)
	}
	btn.Children(func() {
		ui.Icon(c, kubai.ShieldAlert()).FontSize(12).TextColor(p.Warning).Shrink(0)
		ui.Text(c, lbl).FontSize(11.5).FontWeight(610).TextColor(p.Warning).SingleLine()
	}).OnClick(func() {
		if wantOpen && len(d.untrustedPkgs) > 0 {
			pkg := d.untrustedPkgs[0]
			d.trustDialogPkg = &pkg
		}
	})
}

func (s *desktop) confirmTrustDAGPackage(dir string) {
	if s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	if d.trustSubmitting {
		return
	}
	d.trustSubmitting = true
	trustTrue := true
	var out app.DAGTrustSetResult
	s.call("dag.trust.set", app.DAGTrustSetParams{
		Dir:     dir,
		Trusted: &trustTrue,
	}, &out, func(err error) {
		d.trustSubmitting = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		d.trustDialogPkg = nil
		s.refreshDAGCatalog()
		s.loadDAGStudioTemplate(s.workbench.dagTemplate)
		if s.isZH() {
			s.pushSaveToast("已信任项目级包：" + filepath.Base(dir))
		} else {
			s.pushSaveToast("Trusted project package: " + filepath.Base(dir))
		}
	})
}

func (s *desktop) renderDAGTrustConfirmDialog(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	wantOpen := d.trustDialogPkg != nil
	if wantOpen {
		pkgCopy := *d.trustDialogPkg
		d.lastTrustDialogPkg = &pkgCopy
	}
	prog, vis := d.trustDialogAnim.eval(
		c,
		wantOpen,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !vis {
		return
	}
	var pkg tern.UntrustedPackage
	if d.trustDialogPkg != nil {
		pkg = *d.trustDialogPkg
	} else if d.lastTrustDialogPkg != nil {
		pkg = *d.lastTrustDialogPkg
	} else {
		return
	}
	motionTr := uiMotionTransition(p, reduceMotion)
	backdrop := ui.Box(c.Key("dag-trust-dialog-backdrop")).Absolute().Left(0).Top(0).Right(0).Bottom(0).ZIndex(25).Center().
		IgnoreInput(!wantOpen).Background(p.Shadow.Alpha(0.45 * prog))
	backdrop.Children(func() {
		card := ui.Column(c.Key("dag-trust-dialog-card")).Width(460).Padding(16, 18).Gap(10).Radius(radiusShell).
			Background(p.PanelOpaque).Border(1.2, p.Warning.Alpha(0.65)).Shadow(0, 18, 40, 0, p.Shadow.Alpha(0.35))
		if prog < 0.999 {
			sc := 0.95 + 0.05*prog
			card.Scale(sc, sc).Translate(0, (1-prog)*10).Opacity(prog)
		}
		card.Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Icon(c, kubai.ShieldAlert()).FontSize(16).TextColor(p.Warning).Shrink(0)
				hdr := "Trust Project DAG Package?"
				if zh {
					hdr = "确认信任项目级 DAG 包？"
				}
				ui.Text(c, hdr).FontSize(14).FontWeight(650).TextColor(p.Text).Grow(1)
				cls := ui.ButtonBase(c.Key("dag-trust-dialog-close")).Label("Close").Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer).Transition(motionTr)
				if cls.Hovered() {
					cls.Background(p.SurfaceHover)
				}
				cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(12.5).TextColor(p.TextMuted) }).
					OnClick(func() {
						if wantOpen {
							d.trustDialogPkg = nil
						}
					})
			})

			desc := "Project packages may execute scripts or expose descriptions to agents. Review before trusting:"
			if zh {
				desc = "项目级包可能执行脚本或将契约摘要暴露给 Agent，请在确认以下信息后再信任："
			}
			ui.Text(c, desc).FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted)

			runnersTxt := "(none)"
			if len(pkg.Runners) > 0 {
				runnersTxt = strings.Join(pkg.Runners, ", ")
			}
			scriptsTxt := "(none)"
			if len(pkg.Scripts) > 0 {
				scriptsTxt = strings.Join(pkg.Scripts, ", ")
			}

			ui.Column(c).FillWidth().Padding(10, 11).Gap(6).Radius(8).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				row := func(k, v string) {
					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Start).Children(func() {
						ui.Text(c, k).FontSize(11).FontWeight(620).TextColor(p.TextSubtle).Width(78).Shrink(0)
						ui.Text(c, v).Font(p.CodeFont).FontSize(11).LineHeight(1.35).TextColor(p.Text).Grow(1)
					})
				}
				if zh {
					row("包标识", fmt.Sprintf("%s (%s)", pkg.ID, pkg.Kind))
					row("包路径", pkg.Dir)
					row("Runner", runnersTxt)
					row("脚本文件", scriptsTxt)
				} else {
					row("Package", fmt.Sprintf("%s (%s)", pkg.ID, pkg.Kind))
					row("Path", pkg.Dir)
					row("Runners", runnersTxt)
					row("Scripts", scriptsTxt)
				}
			})

			ui.Row(c).FillWidth().Gap(8).Justify(ui.End).Children(func() {
				cancelLbl := "Cancel"
				trustLbl := "Trust Package"
				if zh {
					cancelLbl = "取消"
					trustLbl = "确认信任"
				}
				lobeBtn(c, p, "dag-trust-cancel", cancelLbl, btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
				}).OnClick(func() {
					if wantOpen {
						d.trustDialogPkg = nil
					}
				})
				lobeBtn(c, p, "dag-trust-confirm", trustLbl, btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Loading:  d.trustSubmitting,
					Disabled: !s.connected || d.trustSubmitting,
				}).OnClick(func() {
					if wantOpen {
						s.confirmTrustDAGPackage(pkg.Dir)
					}
				})
			})
		})
	})
}

// dagIsolationChip maps a run's isolation state to the banner chip label.
func dagIsolationChip(isolation string, zh bool) (label string, warn bool) {
	switch {
	case strings.HasPrefix(isolation, "sandboxed:"):
		return domain.SandboxBackendLabel(strings.TrimPrefix(isolation, "sandboxed:")), false
	case isolation == "degraded":
		if zh {
			return "隔离降级", true
		}
		return "Isolation degraded", true
	}
	return "", false
}

// dagNodeRunning reports whether node id of the attached run is executing (the
// states its card labels RUN).
func dagNodeRunning(snap *app.DAGRunSnapshotResult, id string) bool {
	ns, ok := dagNodeRunState(snap, id)
	if !ok {
		return false
	}
	switch tern.NodeExecState(strings.TrimSpace(ns.State)) {
	case tern.NodeRunning, tern.NodeReady:
		return true
	}
	return false
}

// dagRunGlowPeriod is one breath of a running node's ambient glow.
const dagRunGlowPeriod = 2400 * time.Millisecond

// dagRunGlowPulse is the ambient breath (0..1) of a running node's glow at now.
func dagRunGlowPulse(now time.Time) float32 {
	p := int64(dagRunGlowPeriod)
	ph := float64(((now.UnixNano()%p)+p)%p) / float64(p)
	return float32(0.5 - 0.5*math.Cos(2*math.Pi*ph))
}

// dagEdgeLive is the running highlight of an edge that fed a running node.
type dagEdgeLive struct {
	amount float32  // 0..1, follows the target's 200 ms glow fade
	color  ui.Color // the running node's runner accent
	flow   bool     // dashes flow toward the target (off under reduce motion)
	phase  float32  // dash offset while flowing
}

// dagRouteLive returns the running highlight of route rt: lit when its target
// node is running and its source last fired one of rt's ports (or finished
// without reporting ports).
func (s *desktop) dagRouteLive(pt *ui.Painter, p palette, rt dagEdgeRoute, nodeByID map[string]app.DAGNode) dagEdgeLive {
	d := &s.workbench.dag
	if len(rt.EdgeIdxs) == 0 || d.activeRun == nil {
		return dagEdgeLive{}
	}
	to := d.workflow.Edges[rt.EdgeIdxs[0]].To
	amount := d.runGlowAmount(to)
	if amount <= 0.001 {
		return dagEdgeLive{}
	}
	src, ok := dagNodeRunState(d.activeRun, rt.From)
	if !ok {
		return dagEdgeLive{}
	}
	fired := false
	if ports := dagParseJSONStringList(src.LastPortsJSON); len(ports) > 0 {
		for _, i := range rt.EdgeIdxs {
			fired = fired || slices.Contains(ports, dagEdgeSourcePort(d.workflow.Edges[i]))
		}
	} else {
		fired = tern.NodeExecState(strings.TrimSpace(src.State)) == tern.NodeDone
	}
	if !fired {
		return dagEdgeLive{}
	}
	live := dagEdgeLive{amount: amount, color: resolveDAGKindVisual(nodeByID[to].Kind, p).color}
	if d.runGlowPulse {
		const speed, period = 22.0, 16.0 // DIPs per second, dash + gap
		t := float64(pt.Now().UnixNano()%int64(time.Hour)) / float64(time.Second)
		live.flow = true
		live.phase = period - float32(math.Mod(t*speed, period))
	}
	return live
}
