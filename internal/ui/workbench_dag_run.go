package ui

import (
	"fmt"
	"math"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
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

func (s *desktop) dagPresence(anim *presenceAnim, open func() bool) *ui.Memo[presenceFrame] {
	c := ui.Current()
	ui.OnCleanup(anim.stopTick)
	return ui.NewMemo(func() presenceFrame {
		progress, visible := anim.eval(c, open(), uiMotionDur, s.reduceMotion(), s.themeWaveActive() || s.pal().InstantTransition)
		return presenceFrame{progress: progress, visible: visible}
	})
}

func dagPresenceStyle(anim *ui.Memo[presenceFrame], x, y, scale float32) style.Attr {
	return style.Of(ui.LiveOpacity(func() float32 { return anim.Get().progress }), ui.LivePose(func() style.Transform {
		remaining := 1 - anim.Get().progress
		return style.Transform{X: remaining * x, Y: remaining * y, Scale: 1 - remaining*scale}
	}))
}

func (s *desktop) dagOverlayWidth() float32 {
	if size := s.workbench.dag.canvasSize; size != nil {
		if width := size.Get().Width; width > 0 {
			return width
		}
	}
	return s.dagStageWidth()
}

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
		// The in-flight list may predate the change that asked for this one.
		d.runsRefreshPending = true
		if p := strings.TrimSpace(preferRunID); p != "" {
			d.runsPendingPrefer = p
		}
		return
	}
	d.runsLoading = true
	s.bumpWorkbench()
	prevActiveID := strings.TrimSpace(d.activeRunID)
	prevRunIDs := make(map[string]struct{}, len(d.runs))
	for _, r := range d.runs {
		prevRunIDs[r.ID] = struct{}{}
	}
	var listRes app.DAGRunListResult
	s.callQuiet("dag.run.list", app.DAGRunListParams{
		Limit: 20,
	}, &listRes, func(err error) {
		defer s.bumpDAG()
		d.runsLoading = false
		if d.runsRefreshPending {
			prefer := d.runsPendingPrefer
			d.runsRefreshPending, d.runsPendingPrefer = false, ""
			defer s.refreshDAGRuns(prefer)
		}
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
		if strings.TrimSpace(d.activeRunID) != prevActiveID {
			return
		}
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
	s.bumpDAG()
	var snap app.DAGRunSnapshotResult
	s.callQuiet("dag.run.get", app.DAGRunGetParams{RunID: runID}, &snap, func(err error) {
		defer s.bumpDAG()
		if err != nil {
			return
		}
		if d.activeRunID != runID {
			return
		}
		if current := d.activeRun; current != nil && current.Run.ID == runID && current.Run.UpdatedAt > snap.Run.UpdatedAt {
			return
		}
		d.activeRun = &snap
		if switchWorkflow && strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
			var rw tern.ResolvedWorkflow
			if uerr := json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw); uerr == nil && len(rw.Workflow.Nodes) > 0 {
				d.workflow = rw.Workflow
				d.loadedTemplateID = rw.Workflow.ID
				s.workbench.dagTemplate = rw.Workflow.ID
				s.wbRx().dagTemplate.Set(rw.Workflow.ID)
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
	s.bumpDAG()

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
			defer s.bumpDAG()
			d.startingDAGRun = false
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.workbench.dagGoalDraft = ""
			s.wbRx().dagGoalDraft.Set("")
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
			defer s.bumpDAG()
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
	s.setNarrowPage(1)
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

type dagNodeTerminalKey struct {
	runID, nodeID, mode string
	attempt             int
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
	s.wbRx().composingCLI.Set(false)
	s.setCLIMode(true)
	s.bumpWorkbench()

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
		s.wbRx().activeBlockID.Set(id)
		s.bumpCLI()
		return
	}

	// With an explicit attempt, an exited built-in tab can be resumed without
	// creating a second terminal for the same attempt.
	d := &s.workbench.dag
	key := dagNodeTerminalKey{runID, strings.TrimSpace(nodeID), mode, attempt}
	if blockID := d.nodeTerminals[key]; blockID != "" {
		for _, tab := range s.workbench.ternStatus.Tabs {
			if tab.BlockID == blockID && !tab.Live && !s.isBlockClosing(blockID) {
				s.workbench.activeBlockID = blockID
				s.wbRx().activeBlockID.Set(blockID)
				s.bumpCLI()
				s.reopenBuiltinCLITab(blockID)
				return
			}
		}
		delete(d.nodeTerminals, key)
	}

	var created app.TernTab
	params := app.DAGOpenNodeTerminalParams{
		RunID:   runID,
		NodeID:  strings.TrimSpace(nodeID),
		Attempt: attempt,
		Mode:    mode,
		Colors:  s.prefs.TerminalAppearance.resolve(s.palPeek()).defaultColors(),
	}
	s.call("dag.node.open_terminal", params, &created, func(err error) {
		defer s.bumpDAG()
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
			s.wbRx().composingCLI.Set(false)
			s.wbRx().activeBlockID.Set(created.BlockID)
			s.bumpCLI()
			if strings.HasPrefix(created.BlockID, "vpty-") {
				if attempt > 0 {
					if d.nodeTerminals == nil {
						d.nodeTerminals = make(map[dagNodeTerminalKey]string)
					}
					d.nodeTerminals[key] = created.BlockID
				}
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

func (s *desktop) renderDAGCanvasContextMenu() {
	rd := &s.workbench.dag
	wrx := s.wbRx()
	ui.Watch(wrx.dagCtxMenuOpen.Get, func(open, _ bool) {
		if rd.ctxMenuOpen != open {
			rd.ctxMenuOpen = open
			s.bumpWorkbench()
		}
	})
	type contextKey struct {
		open       bool
		generation uint64
		zh         bool
	}
	ui.DynamicOn(func() contextKey {
		if !wrx.dagCtxMenuOpen.Get() {
			return contextKey{}
		}
		_ = wrx.dagRev.Get()
		_ = s.rxInit().language.Get()
		return contextKey{open: true, generation: rd.ctxMenuGen, zh: s.isZH()}
	}, func(key contextKey) {
		if key.open {
			s.renderDAGContextMenuAt(wrx.dagCtxMenuOpen, key.zh)
		}
	})
}

func (s *desktop) renderDAGContextMenuAt(open *ui.Signal[bool], zh bool) {
	c := ui.Current()
	d := &s.workbench.dag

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
		gen := d.ctxMenuGen
		c.Post(func() {
			if d.ctxMenuGen == gen {
				open.Set(false)
			}
		})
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
	menu := ui.MenuBase(open)
	menu.Trigger.Key(fmt.Sprintf("dag-ctx-anchor-%d", d.ctxMenuGen)).IgnoreInput(true).Style(
		style.Position(style.Absolute), style.Left(left), style.Top(top), style.Width(0), style.Height(0),
	)
	items := make([]overlay.MenuItem, 0, len(actions))
	for _, action := range actions {
		items = append(items, action.item)
	}
	menu.Popup(func(panel ui.Element) {
		panel.Key("dag-ctx-menu")
		styleLiquidMenuPanelReactive(panel, s.pal, motion.Bottom, s.themeWaveActive)
		panel.Children(func() {
			list := ui.Column().Key("dag-ctx-list").Style(style.Width(style.Fill), style.Gap(1.5))
			renderLiquidMenuBody(list, "dag-ctx", "dag-ctx-hl", "dag-ctx",
				func() []overlay.MenuItem { return items }, s.pal, s.themeWaveActive,
				func(i int) ui.Element { return menu.Separator().Key(i) },
				func(key string) ui.Element { return menu.Item().Key(key) },
				func(key string) {
					for _, action := range actions {
						if action.item.Key == key && action.run != nil {
							action.run()
							return
						}
					}
				},
			)
		})
	}, ui.Placement{Side: ui.SideBottom, Align: style.Start})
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

func dagNodeStateVisual(state string, p palette) (style.Color, string) {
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

func dagRunStateColor(state string, p palette) style.Color {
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

func (s *desktop) renderDAGRunsDropdown() {
	d := &s.workbench.dag
	rx := s.rxInit()
	wrx := s.wbRx()
	open := wrx.dagRunsMenuOpen
	ui.Watch(open.Get, func(visible, _ bool) {
		if d.runsMenuOpen != visible {
			d.runsMenuOpen = visible
			s.bumpWorkbench()
		}
	})
	label := func() string {
		_ = wrx.dagRev.Get()
		_ = rx.language.Get()
		if snap := d.activeRun; snap != nil {
			return fmt.Sprintf("%s · %s", truncateRunes(snap.Run.ID, 12), snap.Run.State)
		}
		if len(d.runs) > 0 {
			return fmt.Sprintf(s.trPair("Runs (%d)", "运行 (%d)"), len(d.runs))
		}
		return s.trPair("Runs", "运行记录")
	}
	runsBtn := ui.ButtonBase().Key("dag-runs-dropdown").Label(label).Expanded(open).Style(
		style.Height(28), style.Padding(0, 9), style.Gap(5), style.Radius(radiusControl),
		style.Align(style.Center), style.Shrink(1), style.MinWidth(0), style.BorderWidth(1), style.Cursor(style.CursorPointer),
		s.palStyle(func(p palette) style.Attr {
			active := style.Of(style.Background(p.SurfaceHover), style.BorderColor(p.Accent.Alpha(0.55)))
			if open.Get() {
				return style.Of(uiMotionTransition(p, s.reduceMotion()), active)
			}
			return style.Of(uiMotionTransition(p, s.reduceMotion()), style.Background(p.Surface), style.BorderColor(p.Border), style.Hover(active))
		}),
	)
	runsBtn.Children(func() {
		ui.Show(func() bool {
			_ = wrx.dagRev.Get()
			return d.activeRun != nil
		}, func() {
			ui.Box().Style(style.Width(6.5), style.Height(6.5), style.Radius(3.5), style.NoShrink(true),
				style.Background(func() style.Color {
					_ = wrx.dagRev.Get()
					if snap := d.activeRun; snap != nil {
						return dagRunStateColor(snap.Run.State, s.pal())
					}
					return s.pal().TextSubtle
				}),
			)
		}, func() {
			ui.Icon(kubai.Activity()).Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
		})
		ui.Text(label).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.FontWeight(590),
			style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1),
			style.MaxWidth(func() float32 {
				if s.dagStageWidth() < 1020 {
					return 120
				}
				return 164
			}))
		ui.Icon(kubai.ChevronDown()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
	}).OnClick(func() {
		visible := !open.Peek()
		open.Set(visible)
		if visible {
			s.refreshDAGRuns(d.activeRunID)
		}
	})
	ui.PopoverBase(runsBtn, open, func(panel ui.Element) {
		panel.Key("dag-runs-dropdown-pop")
		styleLiquidMenuPanelReactive(panel, s.pal, motion.Bottom, s.themeWaveActive)
		panel.Children(func() {
			ui.Column().Style(style.Width(316), style.Gap(4)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Padding(2, 6, 4, 6), style.Align(style.Center), style.Gap(6)).Children(func() {
					ui.Text(s.trPairSig("Recent DAG Runs", "最近 DAG 运行")).Style(style.FontSize(11), style.FontWeight(630),
						style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Grow(1))
					ui.Show(func() bool {
						_ = wrx.dagRev.Get()
						return slices.ContainsFunc(d.runs, func(run store.DAGRunRecord) bool {
							return tern.DAGRunExecState(strings.TrimSpace(run.State)).IsTerminal()
						})
					}, func() {
						lobeBtn(s.pal, "dag-runs-clear-finished", s.trPairSig("Clear Finished", "清除已结束"), btnOpts{
							Variant: action.Default, Size: ltheme.Small, Icon: kubai.Trash2(), Danger: true,
						}).OnClick(func() {
							if s.writes == nil || !s.connected {
								s.clearSidebarDAGHistory(d.runs)
							} else {
								s.clearFinishedSidebarDAGRuns()
							}
						})
					})
					nebulaGradientButton(s.pal, "dag-runs-start-headless", s.trPairSig("Run Now", "后台运行"), kubai.Play(), 26, func() bool {
						_ = wrx.dagRev.Get()
						return !rx.connected.Get() || d.startingDAGRun
					}, func() {
						open.Set(false)
						s.startHeadlessDAGRun()
					})
				})
				ui.Show(func() bool {
					_ = wrx.dagRev.Get()
					return d.activeRunID != ""
				}, func() {
					nebulaSecondaryButton(s.pal, "dag-runs-clear-active", s.trPairSig("Back to Template Edit View", "退出运行态（仅编辑模板）"), kubai.X(), 26, false, func() {
						d.activeRunID = ""
						d.activeRun = nil
						open.Set(false)
						s.bumpDAG()
					}).Style(style.Width(style.Fill))
				})
				ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
				ui.Show(func() bool {
					_ = wrx.dagRev.Get()
					return len(d.runs) > 0
				}, func() {
					ui.ScrollView().Key("dag-runs-list-scroll").Style(style.MaxHeight(300), style.Width(style.Fill)).Children(func() {
						ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
							ui.For(func() []store.DAGRunRecord {
								_ = wrx.dagRev.Get()
								return d.runs
							}, func(r store.DAGRunRecord) string { return r.ID }, func(r store.DAGRunRecord) {
								s.renderDAGRunMenuRow(r, open)
							})
						})
					})
				}, func() {
					ui.Text(s.trPairSig("No DAG runs yet. Run via CLI (`kephal flow run`) or click Run Now.", "暂无运行记录。可通过 CLI（kephal flow run）或点击上方「后台运行」启动。")).
						Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Padding(8, 8))
				})
			})
		})
	}, ui.Placement{Side: ui.SideBottom, Align: style.Start, Offset: 6})
}

func (s *desktop) renderDAGRunMenuRow(r store.DAGRunRecord, open *ui.Signal[bool]) {
	selected := func() bool {
		_ = s.wbRx().dagRev.Get()
		return s.workbench.dag.activeRunID == r.ID
	}
	color := func() style.Color { return dagRunStateColor(r.State, s.pal()) }
	ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(4)).Children(func() {
		ui.ButtonBase().Key("dag-run-item-"+r.ID).Label(r.ID).Style(
			style.Grow(1), style.MinWidth(0), style.Padding(7, 8), style.Gap(8), style.Radius(8), style.Align(style.Center),
			style.Justify(style.Start), style.Cursor(style.CursorPointer), glassOptionRowStyle(s.pal, selected),
		).Children(func() {
			ui.Box().Style(style.Width(7), style.Height(7), style.Radius(3.5), style.Background(color), style.NoShrink(true))
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
					ui.Text(firstNonEmptyUI(r.WorkflowName, r.WorkflowID)).Style(style.FontSize(11.5), style.FontWeight(600),
						style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
					ui.Text(r.State).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10), style.FontWeight(620),
						style.TextColor(color), style.SingleLine(true), style.NoShrink(true))
				})
				suffix := time.Unix(r.UpdatedAt, 0).Format("15:04:05")
				if goal := strings.TrimSpace(r.Goal); goal != "" {
					suffix = truncateRunes(goal, 26)
				}
				ui.Text(r.ID+" · "+suffix).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10),
					style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true), style.Ellipsis("…"))
			})
		}).OnClick(func() {
			open.Set(false)
			s.loadDAGRunSnapshot(r.ID, true)
		})
		s.wbGhostIconBtn("dag-run-del-"+r.ID, s.trPairSig("Delete run", "删除此运行记录"), func() *ui.SVG { return kubai.X() }, nil, true).
			OnClick(func() { s.closeSidebarDAGRun(r.ID) })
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

func (s *desktop) renderDAGMasterInspectorPanel() {
	ui.Dynamic(func() {
		_ = s.wbRx().dagRev.Get()
		_ = s.rxInit().language.Get()
		p := s.pal()
		zh := s.isZH()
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
		masterCol := style.Hex("#6366F1")
		if p.Dark {
			masterCol = style.Hex("#A5B4FC")
		}
		ui.Row().Style(style.Width(style.Fill), style.Height(42), style.Padding(0, 14), style.Gap(8), style.Align(style.Center), style.NoShrink(true), style.BorderColor(p.BorderSubtle), style.BorderWidth(0, 0, 1, 0)).Children(func() {
			if slug := aiBrandSlug(cliLogoID(rtID)); slug != "" {
				if svg, _ := brandSVG(slug, true); svg != nil {
					ui.Icon(svg).Style(style.FontSize(14), style.TextColor(masterCol), style.NoShrink(true))
				}
			} else {
				ui.Icon(kubai.Cpu()).Style(style.FontSize(13.5), style.TextColor(masterCol), style.NoShrink(true))
			}
			hdr := "Master Controller"
			if zh {
				hdr = "主控调度 Agent"
			}
			ui.Text(hdr).Style(style.FontSize(13), style.FontWeight(640), style.TextColor(p.Text), style.Grow(1), style.SingleLine(true))
			cls := ui.ButtonBase().Key("dag-master-insp-close").Label("Close").Style(style.Width(24), style.Height(24)).Style(style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer))
			cls.Style(style.Hover(style.Background(p.SurfaceHover)))
			cls.Children(func() {
				ui.Icon(kubai.X()).Style(style.FontSize(12.5), style.TextColor(p.TextMuted))
			}).
				OnClick(func() {
					d.selectedNodeID = ""
					s.bumpDAG()
				})
		})

		ui.ScrollView().Key("dag-master-insp-scroll").Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0)).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 14), style.Gap(12)).Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Padding(10, 11), style.Gap(6), style.Radius(9), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(masterCol.Alpha(0.40))).Children(func() {
					ui.Text(title).Style(style.FontSize(13), style.FontWeight(650), style.TextColor(p.Text))
					ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(6), style.Align(style.Center)).Children(func() {
						nebulaStatusPill(agentPill, masterCol)
						if modelEffort != "" {
							nebulaStatusPill(modelEffort, p.Accent)
						}
						nebulaStatusPill(channelLbl, p.TextSubtle)
					})
					if fullModel != "" {
						lbl := "Model: " + fullModel
						if zh {
							lbl = "完整模型: " + fullModel
						}
						if fullEffort != "" {
							lbl += " (" + fullEffort + ")"
						}
						ui.Text(lbl).Style(style.Font(p.CodeFont), style.FontSize(10.5), style.TextColor(p.TextMuted))
					}
					ui.Text("Run ID: "+snap.Run.ID+" · "+snap.Run.State).Style(style.Font(p.CodeFont), style.FontSize(10.5), style.TextColor(p.TextSubtle))
				})
				if g := strings.TrimSpace(snap.Run.Goal); g != "" {
					ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
						gHdr := "Dispatched Goal"
						if zh {
							gHdr = "主控下发目标 (Goal)"
						}
						ui.Text(gHdr).Style(style.FontSize(11), style.FontWeight(620), style.TextColor(p.TextSubtle))
						ui.Text(g).Style(style.FontSize(11.5), style.LineHeight(1.45), style.TextColor(p.Text), style.Padding(8, 10), style.Radius(8), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle))
					})
				}

				// Summary of worker agents inside this DAG run
				ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
					wHdr := "Orchestrated DAG Nodes"
					if zh {
						wHdr = "所调度的 DAG 节点 Agent"
					}
					ui.Text(wHdr).Style(style.FontSize(11), style.FontWeight(620), style.TextColor(p.TextSubtle))
					for _, n := range d.workflow.Nodes {
						nrt, nmod, neff := s.dagNodeLiveAgentMeta(n)
						line := fmt.Sprintf("%s → %s", n.Title, dagAgentDisplayLabel(nrt, zh))
						if me := dagFormatModelEffort(nmod, neff); me != "" {
							line += " (" + me + ")"
						}
						ui.Text(line).Key("dag-master-worker-"+n.ID).Style(style.Font(p.CodeFont), style.FontSize(10.5), style.TextColor(p.TextMuted), style.Padding(5, 8), style.Radius(6), style.Background(p.Surface))
					}
				})

				if threadID != "" {
					btnLbl := "Open Master Conversation (Desktop) →"
					if zh {
						btnLbl = "在桌面模式打开主控对话 →"
					}
					lobeBtn(p, "dag-master-open-thread", btnLbl, btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    kubai.MessageSquare(),
					}).Style(style.Width(style.Fill)).OnClick(func() {
						s.openDAGNodeThread(threadID, snap.Run.ProjectID)
					})
				}
			})
		})
	})
}

func (s *desktop) renderDAGRunFloatingBanner() {
	d := &s.workbench.dag
	activeRun := ui.NewMemo(func() *app.DAGRunSnapshotResult {
		_ = s.wbRx().dagRev.Get()
		return d.activeRun
	})
	open := func() bool { return activeRun.Get() != nil }
	presence := s.dagPresence(&d.runBannerAnim, open)
	displayed := ui.NewSignal(activeRun.Peek())
	ui.Watch(activeRun.Get, func(run, _ *app.DAGRunSnapshotResult) {
		if run != nil {
			displayed.Set(run)
		}
	})
	ui.Show(func() bool { return presence.Get().visible }, func() {
		ui.Dynamic(func() {
			snap := displayed.Get()
			if snap == nil {
				return
			}
			_ = s.rxInit().language.Get()
			p := s.pal()
			zh := s.isZH()
			st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
			col := dagRunStateColor(snap.Run.State, p)
			doneCount := 0
			for _, ns := range snap.Nodes {
				if ns.State == string(tern.NodeDone) || ns.State == string(tern.NodeSkipped) {
					doneCount++
				}
			}
			callerRT, _, callerAgentPill, callerME, _, callerThreadID := dagCallerDisplayInfo(snap, zh)
			masterCol := style.Hex("#6366F1")
			if p.Dark {
				masterCol = style.Hex("#A5B4FC")
			}
			motionStyle := uiMotionTransition(p, s.reduceMotion())
			bar := ui.Row().Key("dag-live-run-banner").Style(style.Position(style.Absolute), style.Right(14), style.Top(func() float32 {
				if s.dagOverlayWidth() < 860 {
					return 54
				}
				return 12
			}), style.ZIndex(10), style.Height(34), style.MaxWidth(func() float32 { return max(220, s.dagOverlayWidth()-28) }),
				style.Padding(0, 10), style.Gap(7), style.Radius(radiusShell), style.Align(style.Center), style.Overflow(style.Clip),
				style.Background(p.PanelOpaque), style.BorderWidth(1), style.BorderColor(col.Alpha(0.55)),
				style.Shadow(style.BoxShadow{Y: 8, Blur: 22, Color: p.Shadow.Alpha(0.20)}), dagPresenceStyle(presence, 0, -12, 0)).
				IgnoreInput(func() bool { return !open() })
			bar.Children(func() {
				ui.Box().Style(style.Width(7), style.Height(7)).Style(style.Radius(3.5), style.Background(col), style.NoShrink(true))
				ui.Text(snap.Run.ID).Style(style.Font(p.CodeFont), style.FontSize(11), style.FontWeight(620), style.TextColor(p.Text), style.SingleLine(true))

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
				mBtn := ui.ButtonBase().Key("dag-live-run-master-pill").Label(masterTxt).
					Style(style.Height(22), style.Padding(0, 7), style.Gap(4), style.Radius(5.5), style.Align(style.Center), style.Background(masterCol.Alpha(0.13)), style.BorderWidth(1), style.BorderColor(masterCol.Alpha(0.35)), style.Cursor(style.CursorPointer), motionStyle)
				mBtn.Children(func() {
					if slug := aiBrandSlug(cliLogoID(callerRT)); slug != "" {
						if svg, _ := brandSVG(slug, true); svg != nil {
							ui.Icon(svg).Style(style.FontSize(10.5), style.TextColor(masterCol), style.NoShrink(true))
						}
					}
					ui.Text(truncateRunes(masterTxt, 32)).Style(style.Font(p.CodeFont), style.FontSize(10), style.FontWeight(620), style.TextColor(masterCol), style.SingleLine(true))
				}).OnClick(func() {
					if callerThreadID != "" {
						s.openDAGNodeThread(callerThreadID, snap.Run.ProjectID)
					} else {
						d.selectedNodeID = dagMasterNodeID
						d.selectedEdgeIdx = -1
						s.bumpDAG()
					}
				})

				nebulaStatusPill(fmt.Sprintf("%s · %d/%d", snap.Run.State, doneCount, len(snap.Nodes)), col)
				label, warn := dagIsolationChip(snap.Isolation, zh)
				s.sandboxChip("dag-live-run-isolation", label, warn, strings.Join(snap.Warnings, "\n"))
				if st == tern.RunRunning || st == tern.RunWaitingHuman {
					canLbl := "Cancel"
					if zh {
						canLbl = "取消"
					}
					cBtn := ui.ButtonBase().Key("dag-live-run-cancel").Label(canLbl).
						Style(style.Height(22), style.Padding(0, 7), style.Radius(5.5), style.Align(style.Center), style.Justify(style.Center), style.Background(p.DangerSurface), style.BorderWidth(1), style.BorderColor(p.Danger.Alpha(0.35)), style.Cursor(style.CursorPointer), motionStyle)
					cBtn.Children(func() {
						ui.Text(canLbl).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(p.Danger), style.SingleLine(true))
					}).OnClick(func() {
						var out app.DAGRunSnapshotResult
						s.call("dag.run.cancel", app.DAGRunCancelParams{RunID: snap.Run.ID, Reason: "cancelled from GUI"}, &out, func(err error) {
							defer s.bumpDAG()
							if err == nil && d.activeRunID == snap.Run.ID {
								d.activeRun = &out
								s.refreshDAGRuns(snap.Run.ID)
							}
						})
					})
				}
				cls := ui.ButtonBase().Key("dag-live-run-dismiss").Label("Close").Style(style.Width(20), style.Height(20)).Style(style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer))
				cls.Style(style.Hover(style.Background(p.SurfaceHover)))
				cls.Children(func() {
					ui.Icon(kubai.X()).Style(style.FontSize(11), style.TextColor(p.TextMuted))
				}).OnClick(func() {
					d.activeRunID = ""
					d.activeRun = nil
					s.bumpDAG()
				})
			})
		})
	})
}

func (s *desktop) renderDAGNodeRunSection(node app.DAGNode) {
	ui.Dynamic(func() {
		_ = s.wbRx().dagRev.Get()
		_ = s.rxInit().language.Get()
		_ = s.rxInit().cliMode.Get()
		p := s.pal()
		zh := s.isZH()
		d := &s.workbench.dag
		snap := d.activeRun
		ns, ok := dagNodeRunState(snap, node.ID)
		if !ok {
			return
		}
		col, _ := dagNodeStateVisual(ns.State, p)
		attempts := dagNodeAttemptsFor(snap, node.ID)
		ui.Column().Style(style.Width(style.Fill), style.Padding(9, 10), style.Gap(7), style.Radius(9), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(col.Alpha(0.38))).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
				hdr := "Live Execution"
				if zh {
					hdr = "实时运行状态"
				}
				ui.Box().Style(style.Width(6.5), style.Height(6.5)).Style(style.Radius(3.5), style.Background(col), style.NoShrink(true))
				ui.Text(hdr).Style(style.FontSize(11), style.FontWeight(640), style.TextColor(col), style.Grow(1))
				meta := fmt.Sprintf("%s · iter %d · att %d", ns.State, ns.Iterations, ns.Attempts)
				if node.MaxLoops > 1 {
					meta = fmt.Sprintf("%s · iter %d/%d · att %d", ns.State, ns.Iterations, node.MaxLoops, ns.Attempts)
				}
				ui.Text(meta).Style(style.Font(p.CodeFont), style.FontSize(10), style.FontWeight(600), style.TextColor(p.TextMuted), style.SingleLine(true))
			})

			if ns.State == string(tern.NodeWaitingHuman) {
				if hg, ok := dagWaitingHumanForNode(snap, d.workflow, node.ID); ok {
					s.renderDAGHumanGateCardBody(p, zh, "insp-"+node.ID, hg)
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
			ui.Row().Style(style.Width(style.Fill), style.Padding(5, 8), style.Gap(6), style.Radius(6), style.Align(style.Center), style.Background(p.PanelOpaque), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
				if slug := aiBrandSlug(cliLogoID(nrt)); slug != "" && nrt != "shell" && nrt != "human" {
					if svg, _ := brandSVG(slug, true); svg != nil {
						ui.Icon(svg).Style(style.FontSize(11.5), style.TextColor(p.Accent), style.NoShrink(true))
					}
				}
				lbl := "Agent: " + agentInfo
				if zh {
					lbl = "执行 Agent: " + agentInfo
				}
				ui.Text(lbl).Style(style.Font(p.CodeFont), style.FontSize(10.5), style.FontWeight(600), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"))
			})
			if ports := dagParseJSONStringList(ns.LastPortsJSON); len(ports) > 0 {
				ui.Textf("ports: %s", strings.Join(ports, ", ")).Style(style.Font(p.CodeFont), style.FontSize(10.5), style.TextColor(p.TextMuted))
			}
			if sum := strings.TrimSpace(ns.LastSummary); sum != "" {
				ui.Text(truncateRunes(sum, 140)).Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(p.Text))
			}
			for _, a := range attempts {
				att := a
				attCol, _ := dagNodeStateVisual(att.State, p)
				ui.Column().Key(fmt.Sprintf("dag-att-%s-%d", node.ID, att.Attempt)).Style(style.Width(style.Fill), style.Padding(6, 8), style.Gap(4), style.Radius(7), style.Background(p.PanelOpaque), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(5)).Children(func() {
						ui.Textf("#%d (iter %d)", att.Attempt, att.Iteration).Style(style.Font(p.CodeFont), style.FontSize(10.5), style.FontWeight(620), style.TextColor(p.Text), style.Grow(1))
						ui.Text(att.State).Style(style.Font(p.CodeFont), style.FontSize(10), style.FontWeight(600), style.TextColor(attCol), style.SingleLine(true))
					})
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(5)).Children(func() {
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
						pb := ui.ButtonBase().Key(fmt.Sprintf("dag-att-open-%s-%d", node.ID, att.Attempt)).Label(primaryLbl).
							Style(style.Height(21), style.Padding(0, 7), style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Background(p.AccentSurface), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.38)), style.Cursor(style.CursorPointer))
						pb.Children(func() {
							ui.Text(primaryLbl).Style(style.FontSize(10), style.FontWeight(620), style.TextColor(p.Accent), style.SingleLine(true))
						}).OnClick(func() {
							if primaryCLI {
								s.openDAGNodeInTerminal(snap.Run.ID, node.ID, att.Attempt, "logs")
							} else {
								s.openDAGNodeThread(att.ThreadID, snap.Run.ProjectID)
							}
						})

						if primaryCLI && hasThread {
							altLbl := "Desktop"
							if zh {
								altLbl = "桌面"
							}
							ab := ui.ButtonBase().Key(fmt.Sprintf("dag-att-alt-%s-%d", node.ID, att.Attempt)).Label(altLbl).
								Style(style.Height(21), style.Padding(0, 6), style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle), style.Cursor(style.CursorPointer))
							ab.Children(func() {
								ui.Text(altLbl).Style(style.FontSize(10), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true))
							}).OnClick(func() {
								s.openDAGNodeThread(att.ThreadID, snap.Run.ProjectID)
							})
						} else if !primaryCLI {
							altLbl := "Terminal"
							if zh {
								altLbl = "终端"
							}
							ab := ui.ButtonBase().Key(fmt.Sprintf("dag-att-alt-%s-%d", node.ID, att.Attempt)).Label(altLbl).
								Style(style.Height(21), style.Padding(0, 6), style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle), style.Cursor(style.CursorPointer))
							ab.Children(func() {
								ui.Text(altLbl).Style(style.FontSize(10), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true))
							}).OnClick(func() {
								s.openDAGNodeInTerminal(snap.Run.ID, node.ID, att.Attempt, "logs")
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
							rb := ui.ButtonBase().Key(fmt.Sprintf("dag-att-attach-%s-%d", node.ID, att.Attempt)).Label(attLbl).
								Style(style.Height(21), style.Padding(0, 6), style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle), style.Cursor(style.CursorPointer))
							rb.Children(func() {
								ui.Text(attLbl).Style(style.FontSize(10), style.FontWeight(560), style.TextColor(p.Text), style.SingleLine(true))
							}).OnClick(func() {
								s.openDAGNodeInTerminal(snap.Run.ID, node.ID, att.Attempt, "attach")
							})
						}
					})
					if att.Summary != "" {
						ui.Text(truncateRunes(att.Summary, 100)).Style(style.FontSize(10.5), style.LineHeight(1.35), style.TextColor(p.TextMuted))
					}
					if att.Error != "" {
						ui.Text(truncateRunes(att.Error, 100)).Style(style.Font(p.CodeFont), style.FontSize(10), style.TextColor(p.Danger))
					}
				})
			}
		})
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
	s.bumpWorkbench()
	note := strings.TrimSpace(d.humanNoteDraft)
	var out app.DAGRunSnapshotResult
	s.call("dag.run.resolve", app.DAGRunResolveParams{
		RunID:  runID,
		NodeID: nodeID,
		Port:   port,
		Note:   note,
	}, &out, func(err error) {
		defer s.bumpWorkbench()
		d.resolvingHuman = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		if d.activeRunID == runID {
			d.humanNoteDraft = ""
			s.wbRx().dagHumanNoteDraft.Set("")
			d.activeRun = &out
			s.bumpDAG()
			s.refreshDAGRuns(runID)
		}
		if s.isZH() {
			s.pushSaveToast("已提交人工门禁决策：" + port)
		} else {
			s.pushSaveToast("Human gate resolved: " + port)
		}
	})
}

func (s *desktop) renderDAGHumanGateOverlay() {
	d := &s.workbench.dag
	activeGate := ui.NewMemoFunc(func() dagHumanGateInfo {
		_ = s.wbRx().dagRev.Get()
		hg, ok := dagWaitingHumanInfo(d.activeRun, d.workflow)
		if !ok || d.selectedNodeID == hg.NodeID {
			return dagHumanGateInfo{}
		}
		return hg
	}, func(a, b dagHumanGateInfo) bool {
		return a.RunID == b.RunID && a.NodeID == b.NodeID && a.NodeTitle == b.NodeTitle &&
			slices.Equal(a.Ports, b.Ports) && slices.Equal(a.UpstreamSummaries, b.UpstreamSummaries) && slices.Equal(a.ArtifactPaths, b.ArtifactPaths)
	})
	open := func() bool { return activeGate.Get().NodeID != "" }
	presence := s.dagPresence(&d.humanGateAnim, open)
	displayed := ui.NewSignalFunc(activeGate.Peek(), nil)
	ui.WatchFunc(activeGate.Get, func(current, _ dagHumanGateInfo) {
		if current.NodeID != "" {
			displayed.Set(current)
		}
	}, nil)
	ui.Show(func() bool { return presence.Get().visible }, func() {
		ui.Dynamic(func() {
			hg := displayed.Get()
			_ = s.rxInit().language.Get()
			p := s.pal()
			zh := s.isZH()
			card := ui.Column().Key("dag-human-gate-overlay").Style(style.Position(style.Absolute), style.Right(14), style.Top(54), style.ZIndex(12), style.Width(func() float32 { return min(348, max(220, s.dagOverlayWidth()-28)) }), style.Padding(12, 13), style.Gap(8), style.Radius(radiusShell), style.Background(p.PanelOpaque), style.BorderWidth(1.5), style.BorderColor(p.Warning.Alpha(0.75)), style.Shadow(style.BoxShadow{X: 0, Y: 12, Blur: 28, Spread: 0, Color: p.Shadow.Alpha(0.28)}), dagPresenceStyle(presence, 14, -8, 0)).IgnoreInput(func() bool { return !open() })
			card.Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(7)).Children(func() {
					ui.Box().Style(style.Width(8), style.Height(8)).Style(style.Radius(4), style.Background(p.Warning), style.NoShrink(true))
					hdr := "Human Gate Approval"
					if zh {
						hdr = "人工门禁待审批"
					}
					ui.Text(hdr).Style(style.FontSize(12), style.FontWeight(650), style.TextColor(p.Warning), style.Grow(1))
					ui.Textf("%s · %s", hg.NodeID, truncateRunes(hg.NodeTitle, 18)).
						Style(style.Font(p.CodeFont), style.FontSize(10.5), style.TextColor(p.TextMuted), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
				})
				s.renderDAGHumanGateCardBody(p, zh, "overlay-"+hg.NodeID, hg)
			})
		})
	})
}

func (s *desktop) renderDAGHumanGateCardBody(p palette, zh bool, keyPrefix string, hg dagHumanGateInfo) {
	d := &s.workbench.dag

	// Upstream summary
	upHdr := "Upstream Summary"
	if zh {
		upHdr = "上游执行摘要"
	}
	ui.Column().Style(style.Width(style.Fill), style.Gap(3)).Children(func() {
		ui.Text(upHdr).Style(style.FontSize(10.5), style.FontWeight(620), style.TextColor(p.TextSubtle))
		if len(hg.UpstreamSummaries) == 0 {
			fallback := "Waiting for human decision to continue this workflow."
			if zh {
				fallback = "等待人工选择出口以继续执行。"
			}
			if d.activeRun != nil && strings.TrimSpace(d.activeRun.Run.Goal) != "" {
				fallback = truncateRunes(d.activeRun.Run.Goal, 140)
			}
			ui.Text(fallback).Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(p.Text))
		} else {
			for idx, sum := range hg.UpstreamSummaries {
				ui.Text(sum).Key(fmt.Sprintf("%s-up-%d", keyPrefix, idx)).
					Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(p.Text))
			}
		}
	})

	// Artifact paths
	if len(hg.ArtifactPaths) > 0 {
		artHdr := "Artifacts"
		if zh {
			artHdr = "产物路径"
		}
		ui.Column().Style(style.Width(style.Fill), style.Gap(2), style.Padding(6, 8), style.Radius(7), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
			ui.Text(artHdr).Style(style.FontSize(10), style.FontWeight(620), style.TextColor(p.TextSubtle))
			for idx, ap := range hg.ArtifactPaths {
				if idx >= 4 {
					break
				}
				ui.Text(ap).Key(fmt.Sprintf("%s-art-%d", keyPrefix, idx)).
					Style(style.Font(p.CodeFont), style.FontSize(10), style.TextColor(p.TextMuted), style.SingleLine(true), style.Ellipsis("…"))
			}
		})
	}

	// Operator note input
	notePH := s.trPairSig("Optional decision note…", "可选审批备注…")
	noteBox := ui.Row().Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 9), style.Align(style.Center))
	styleGlassField(noteBox, s.pal, nil).Children(func() {
		draft := s.wbRx().dagHumanNoteDraft
		in := glassTextInput(s.pal, draft)
		in.Placeholder(notePH).FocusRing(false).OnChange(func() {
			d.humanNoteDraft = draft.Peek()
			s.bumpWorkbench()
		})
		in.Key(keyPrefix+"-note").Label(notePH).Style(
			style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }), style.Grow(1),
			style.MinWidth(0), style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().Text }),
		)
	})

	// One action button per declared output port
	ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(6)).Children(func() {
		for idx, portName := range hg.Ports {
			pt := portName
			variant := action.Default
			if idx == 0 {
				variant = action.Primary
			}
			lobeBtn(p, keyPrefix+"-port-"+pt, pt, btnOpts{
				Variant: variant,
				Size:    ltheme.Small,
				LoadingFn: func() bool {
					_ = s.rxInit().workbenchRev.Get()
					return d.resolvingHuman
				},
				DisabledFn: func() bool {
					_ = s.rxInit().workbenchRev.Get()
					return !s.rxInit().connected.Get() || d.resolvingHuman
				},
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
					s.animateDAGCamera(sc, toPanX, toPanY)
				} else {
					d.panX, d.panY = toPanX, toPanY
				}
				break
			}
		}
		s.bumpDAG()
		return
	}
	if ve.EdgeFrom != "" && ve.EdgeTo != "" {
		for idx, e := range d.workflow.Edges {
			if e.From == ve.EdgeFrom && e.To == ve.EdgeTo {
				d.selectedNodeID = ""
				d.selectedEdgeIdx = idx
				s.bumpDAG()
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
	s.bumpDAG()
	s.saveDAGWorkflow(false)
}

func (s *desktop) renderDAGValidationOverlay() {
	d := &s.workbench.dag
	issues := ui.NewMemoFunc(func() []tern.ValidationError {
		_ = s.wbRx().dagRev.Get()
		return d.validationErrs
	}, slices.Equal[[]tern.ValidationError])
	open := func() bool { return len(issues.Get()) > 0 }
	presence := s.dagPresence(&d.validationAnim, open)
	displayed := ui.NewSignalFunc(issues.Peek(), slices.Equal[[]tern.ValidationError])
	ui.WatchFunc(issues.Get, func(errs, _ []tern.ValidationError) {
		if len(errs) > 0 {
			displayed.Set(errs)
		}
	}, slices.Equal[[]tern.ValidationError])
	ui.Show(func() bool { return presence.Get().visible }, func() {
		ui.Dynamic(func() {
			errs := displayed.Get()
			p := s.pal()
			zh := s.isZH()
			panel := ui.Column().Key("dag-validation-overlay").Style(style.Position(style.Absolute), style.Left(14), style.Top(56), style.ZIndex(11), style.MaxWidth(func() float32 { return min(520, max(220, s.dagOverlayWidth()-28)) }), style.Padding(9, 11), style.Gap(6), style.Radius(radiusShell), style.Background(p.PanelOpaque), style.BorderWidth(1.2), style.BorderColor(p.Danger.Alpha(0.65)), style.Shadow(style.BoxShadow{X: 0, Y: 8, Blur: 22, Spread: 0, Color: p.Shadow.Alpha(0.22)}), dagPresenceStyle(presence, 0, -10, 0)).IgnoreInput(func() bool { return !open() })
			panel.Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6), style.Wrap(true)).Children(func() {
					ui.Icon(kubai.ShieldAlert()).Style(style.FontSize(12.5), style.TextColor(p.Danger), style.NoShrink(true))
					hdr := fmt.Sprintf("Workflow Validation (%d)", len(errs))
					if zh {
						hdr = fmt.Sprintf("工作流校验未通过（%d 项）", len(errs))
					}
					ui.Text(hdr).Style(style.FontSize(11.5), style.FontWeight(640), style.TextColor(p.Danger), style.Grow(1))
					if open() && d.cyclePromptEdgeIdx >= 0 && d.cyclePromptEdgeIdx < len(d.workflow.Edges) {
						beLbl := "Mark as Back-Edge"
						if zh {
							beLbl = "标为回环边"
						}
						idx := d.cyclePromptEdgeIdx
						lobeBtn(p, "dag-cycle-mark-backedge", beLbl, btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
						}).OnClick(func() {
							s.markCycleEdgeAsBackEdge(idx)
						})
					}
					cls := ui.ButtonBase().Key("dag-val-dismiss").Label("Dismiss").Style(style.Width(20), style.Height(20)).Style(style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer))
					cls.Children(func() {
						ui.Icon(kubai.X()).Style(style.FontSize(11), style.TextColor(p.TextMuted))
					}).OnClick(func() {
						d.validationErrs = nil
						d.cyclePromptEdgeIdx = -1
						s.bumpDAG()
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
					row := ui.ButtonBase().Key(fmt.Sprintf("dag-val-err-%d", idx)).Label(ve.Message).
						Style(style.Width(style.Fill), style.Padding(5, 7), style.Gap(6), style.Radius(6), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer), style.Background(p.DangerSurface))
					row.Children(func() {
						ui.Text(loc+ve.Message).Style(style.FontSize(11), style.LineHeight(1.35), style.TextColor(p.Text), style.Grow(1))
					}).OnClick(func() {
						s.focusDAGValidationError(ve)
					})
				}
			})
		})
	})
}

func (s *desktop) refreshDAGCatalog() {
	if s.writes == nil || !s.connected {
		return
	}
	d := &s.workbench.dag
	projectID := s.activeBoardProjectID()
	var cat tern.Catalog
	s.callQuiet("dag.catalog.list", app.DAGCatalogListParams{
		ProjectID: projectID,
	}, &cat, func(err error) {
		defer s.bumpDAG()
		if err != nil || projectID != s.activeBoardProjectID() {
			return
		}
		d.untrustedPkgs = cat.SkippedUntrusted
	})
}

func (s *desktop) renderDAGUntrustedPill() {
	d := &s.workbench.dag
	count := ui.NewMemo(func() int { _ = s.wbRx().dagRev.Get(); return len(d.untrustedPkgs) })
	open := func() bool { return count.Get() > 0 }
	presence := s.dagPresence(&d.untrustedPillAnim, open)
	displayed := ui.NewSignal(count.Peek())
	ui.Watch(count.Get, func(n, _ int) {
		if n > 0 {
			displayed.Set(n)
		}
	})
	label := func() string { return fmt.Sprintf(s.trPair("Untrusted (%d)", "未信任包 (%d)"), displayed.Get()) }
	ui.Show(func() bool { return presence.Get().visible }, func() {
		ui.ButtonBase().Key("dag-untrusted-pill").Label(label).IgnoreInput(func() bool { return !open() }).Style(
			style.Height(28), style.Padding(0, 9), style.Gap(5), style.Radius(radiusControl), style.Align(style.Center),
			style.NoShrink(true), style.BorderWidth(1), style.Cursor(style.CursorPointer), dagPresenceStyle(presence, 0, 0, 0.08),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.Warning.Alpha(0.14)), style.BorderColor(p.Warning.Alpha(0.45)), uiMotionTransition(p, s.reduceMotion()))
			}),
		).Children(func() {
			ui.Icon(kubai.ShieldAlert()).Style(style.FontSize(12), style.NoShrink(true), style.TextColor(func() style.Color { return s.pal().Warning }))
			ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(610), style.SingleLine(true), style.TextColor(func() style.Color { return s.pal().Warning }))
		}).OnClick(func() {
			if len(d.untrustedPkgs) > 0 {
				pkg := d.untrustedPkgs[0]
				d.trustDialogPkg = &pkg
				s.wbRx().dagTrustDialogOpen.Set(true)
				s.bumpDAG()
			}
		})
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
	s.bumpWorkbench()
	trustTrue := true
	var out app.DAGTrustSetResult
	s.call("dag.trust.set", app.DAGTrustSetParams{
		Dir:     dir,
		Trusted: &trustTrue,
	}, &out, func(err error) {
		defer s.bumpWorkbench()
		d.trustSubmitting = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		d.trustDialogPkg = nil
		s.wbRx().dagTrustDialogOpen.Set(false)
		s.refreshDAGCatalog()
		s.loadDAGStudioTemplate(s.workbench.dagTemplate)
		if s.isZH() {
			s.pushSaveToast("已信任项目级包：" + filepath.Base(dir))
		} else {
			s.pushSaveToast("Trusted project package: " + filepath.Base(dir))
		}
	})
}

func (s *desktop) renderDAGTrustConfirmDialog() {
	c := ui.Current()
	d := &s.workbench.dag
	rx := s.rxInit()
	open := s.wbRx().dagTrustDialogOpen
	presence := s.dagPresence(&d.trustDialogAnim, open.Get)
	ui.Watch(func() bool { return presence.Get().visible }, func(visible, _ bool) {
		if !visible && d.trustDialogPkg != nil {
			d.trustDialogPkg = nil
			s.bumpDAG()
		}
	})
	title := s.trPairSig("Trust Project DAG Package?", "确认信任项目级 DAG 包？")
	ui.DialogBase(open, func(backdrop, panel ui.Element) {
		backdrop.Key("dag-trust-dialog-backdrop").MaterialFunc(func() ui.Material {
			p := s.pal()
			return modalScrimGlassMaterial(p, p.Shadow.Alpha(0.45), 7)
		}).Style(style.Align(style.Center), style.Justify(style.Center), style.Padding(24))
		panel.Key("dag-trust-dialog-card").Label(title).MaterialFunc(func() ui.Material {
			return liquidDialogMaterial(s.pal(), false)
		}).Style(style.Width(style.Fill), style.MaxWidth(460), style.Radius(radiusShell), style.BorderWidth(1),
			style.Overflow(style.Clip), dagPresenceStyle(presence, 0, 10, 0.05),
			s.palStyle(func(p palette) style.Attr {
				exit := instantTransitionAttr
				if !s.reduceMotionIn(c) && !s.themeWaveActive() && !p.InstantTransition {
					exit = style.Of(
						ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: uiMotionDur, Ease: easeOutCubic}, Opacity: true}),
						style.Exit(style.Opacity(0)),
					)
				}
				return style.Of(style.BorderColor(p.Warning.Alpha(0.65)),
					style.Shadow(style.BoxShadow{Y: 18, Blur: 40, Color: p.Shadow.Alpha(0.35)}), exit)
			}),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Padding(11, 12, 0, 18), style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.ShieldAlert()).Style(style.FontSize(16), style.NoShrink(true), style.TextColor(func() style.Color { return s.pal().Warning }))
				ui.Text(title).Style(style.FontSize(14), style.FontWeight(650), style.Grow(1), style.TextColor(func() style.Color { return s.pal().Text }))
				ui.ButtonBase().Key("dag-trust-dialog-close").Label(s.trSig("Close")).Style(
					style.Width(26), style.Height(26), style.Radius(6), style.Align(style.Center),
					style.Justify(style.Center), style.Cursor(style.CursorPointer),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Hover(style.Background(p.SurfaceHover)), uiMotionTransition(p, s.reduceMotion()))
					}),
				).Children(func() {
					ui.Icon(kubai.X()).Style(style.FontSize(13), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				}).OnClick(func() { open.Set(false) })
			})
			ui.Dynamic(func() {
				_ = rx.language.Get()
				if d.trustDialogPkg == nil {
					return
				}
				pkg := *d.trustDialogPkg
				p := s.pal()
				zh := s.isZH()
				ui.Column().Style(style.Width(style.Fill), style.Padding(16, 18), style.Gap(10)).Children(func() {
					desc := "Project packages may execute scripts or expose descriptions to agents. Review before trusting:"
					if zh {
						desc = "项目级包可能执行脚本或将契约摘要暴露给 Agent，请在确认以下信息后再信任："
					}
					ui.Text(desc).Style(style.FontSize(11.5), style.LineHeight(1.45), style.TextColor(p.TextMuted))

					runnersTxt := "(none)"
					if len(pkg.Runners) > 0 {
						runnersTxt = strings.Join(pkg.Runners, ", ")
					}
					scriptsTxt := "(none)"
					if len(pkg.Scripts) > 0 {
						scriptsTxt = strings.Join(pkg.Scripts, ", ")
					}
					ui.Column().Style(style.Width(style.Fill), style.Padding(10, 11), style.Gap(6), style.Radius(8), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
						row := func(k, v string) {
							ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Start)).Children(func() {
								ui.Text(k).Style(style.FontSize(11), style.FontWeight(620), style.TextColor(p.TextSubtle), style.Width(78), style.NoShrink(true))
								ui.Text(v).Style(style.Font(p.CodeFont), style.FontSize(11), style.LineHeight(1.35), style.TextColor(p.Text), style.Grow(1))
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

					ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Justify(style.End)).Children(func() {
						cancelLbl := "Cancel"
						trustLbl := "Trust Package"
						if zh {
							cancelLbl = "取消"
							trustLbl = "确认信任"
						}
						lobeBtn(p, "dag-trust-cancel", cancelLbl, btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
						}).OnClick(func() { open.Set(false) })
						lobeBtn(p, "dag-trust-confirm", trustLbl, btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							LoadingFn: func() bool {
								_ = rx.workbenchRev.Get()
								return d.trustSubmitting
							},
							DisabledFn: func() bool {
								_ = rx.workbenchRev.Get()
								return !rx.connected.Get() || d.trustSubmitting
							},
						}).OnClick(func() {
							s.confirmTrustDAGPackage(pkg.Dir)
						})
					})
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

// The node card labels both executing and ready nodes RUN.
func dagNodeRunningState(state string) bool {
	switch tern.NodeExecState(strings.TrimSpace(state)) {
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
	amount float32     // 0..1, follows the target's 200 ms glow fade
	color  style.Color // the running node's runner accent
	flow   bool        // dashes flow toward the target (off under reduce motion)
	phase  float32     // dash offset while flowing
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
	if d.runGlowPulse && pt != nil {
		const speed, period = 22.0, 16.0 // DIPs per second, dash + gap
		t := float64(pt.Now().UnixNano()%int64(time.Hour)) / float64(time.Second)
		live.flow = true
		live.phase = period - float32(math.Mod(t*speed, period))
	}
	return live
}
