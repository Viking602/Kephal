package ui

import (
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/domain"
	"kephal/internal/app"
	"kephal/internal/store"
	"kephal/internal/tern"
	"kephal/internal/ui/kubai"
)

const (
	dagNodeW       float32 = 264
	dagNodeHeaderH float32 = 38
	dagInputPortY  float32 = 56
	dagPortDrawR   float32 = 5.5
	dagPortHitR    float32 = 15.0
	dagMinScale    float32 = 0.38
	dagMaxScale    float32 = 1.85
	dagMinimapW    float32 = 168
	dagMinimapH    float32 = 104
	dagMinimapPad  float32 = 14
)

const (
	dagGestureNone = iota
	dagGesturePan
	dagGestureNodeDrag
	dagGestureConnect
	dagGestureMinimap
)

type dagStudioUIState struct {
	loaded           bool
	loading          bool
	loadedTemplateID string
	workflow         app.DAGWorkflow
	workflows        []app.DAGWorkflowMeta
	plugins          []app.DAGNodePlugin
	dirty            bool
	saving           bool
	savedFlashUntil  time.Time
	launchingNode    bool
	launchMsg        string
	launchOK         bool

	// Camera & viewport
	panX              float32
	panY              float32
	scale             float32
	needsFit          bool
	cameraInitialized bool
	locked            bool
	lastCanvasRect    ui.Rect
	camAnim           dagCameraAnim
	layoutAnim        dagLayoutAnim

	// Selection & hover
	selectedNodeID   string
	selectedEdgeIdx  int
	hoveredNodeID    string
	hoveredEdgeIdx   int
	hoveredOutNodeID string
	hoveredOutPort   string
	hoveredInNodeID  string

	// Popovers & Inspector sync
	addMenuOpen         bool
	inspRunnerMenuOpen  bool
	ctxMenuOpen         bool
	ctxMenuGen          uint64
	ctxMenuX            float32
	ctxMenuY            float32
	ctxMenuHitKind      string
	ctxMenuNodeID       string
	ctxMenuEdgeIdx      int
	inspSyncNodeID      string
	inspOutputsDraft    string
	inspMaxLoopsDraft   string
	inspTimeoutSecDraft string
	inspModelDraft      string
	inspEffortDraft     string
	inspExtraDraft      string

	// JSON DSL view (native syntax-highlighted editor.View)
	dslMode   bool
	dslEditor *editor.State
	dslErr    string

	// Unified canvas gesture state
	gesture           int
	dragNodeID        string
	dragStartX        float32
	dragStartY        float32
	dragOrigNodeX     float32
	dragOrigNodeY     float32
	dragOrigPanX      float32
	dragOrigPanY      float32
	dragMoved         bool
	connectFromNodeID string
	connectFromPort   string
	connectCurX       float32
	connectCurY       float32
	connectSnapNodeID string
	hasGuideX         bool
	guideX            float32
	hasGuideY         bool
	guideY            float32

	// Node Plugin Studio (Tab 1) state
	ns dagNodeStudioState

	// Live DAG Run observation & timeline (T9.1) + Human Gate Card (T9.2)
	runs                   []store.DAGRunRecord
	runsMenuOpen           bool
	runsLoading            bool
	startingDAGRun         bool
	autoAttachedInitialRun bool
	activeRunID            string
	activeRun              *app.DAGRunSnapshotResult
	humanNoteDraft string
	resolvingHuman bool

	// Validation, cycle back-edge prompt, and untrusted project package review (T9.3)
	validationErrs     []tern.ValidationError
	cyclePromptEdgeIdx int
	untrustedPkgs      []tern.UntrustedPackage
	trustDialogPkg     *tern.UntrustedPackage
	trustSubmitting    bool

	// Left sidebar DAG runs section dismiss/hide & 200ms non-zero-frame UI motion state
	dagSidebarHidden      bool
	dagSidebarSectionAnim presenceAnim
	lastSidebarRuns       []store.DAGRunRecord
	lastSidebarHistory    []store.DAGRunRecord
	sidebarExpanded       map[string]bool // collapsible sidebar DAG groups: "grp:<caller>", "orphans", "history"
	subTabAnim            settingsRevealAnim
	dslViewAnim           settingsRevealAnim
	toolbarEditAnim       presenceAnim
	lastSubTabThumbPos    float32
	lastDSLThumbPos       float32
	lastStageW            float32
	lastStageWinW         float32
	lastStageSideHidden   bool
	inspectorAnim         presenceAnim
	inspectorContentAnim  settingsRevealAnim
	lastInspNodeID        string
	lastInspEdgeIdx       int
	emptyStateAnim        presenceAnim
	masterCardAnim        presenceAnim
	runGlow               map[string]*presenceAnim // 200 ms glow in/out per running node
	runGlowPulse          bool                     // a node is running and motion is on: breathe its glow
	routeCache            dagRouteCache
	runBannerAnim         presenceAnim
	lastBannerRun         *app.DAGRunSnapshotResult
	humanGateAnim         presenceAnim
	lastHumanGate         *dagHumanGateInfo
	validationAnim        presenceAnim
	lastValidationErrs    []tern.ValidationError
	untrustedPillAnim     presenceAnim
	lastUntrustedCount    int
	trustDialogAnim       presenceAnim
	lastTrustDialogPkg    *tern.UntrustedPackage
}

type dagKindVisual struct {
	color ui.Color
	label string
	icon  *ui.SVG
}

func resolveDAGKindVisual(kind string, p palette) dagKindVisual {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "trigger":
		c := ui.Hex("#06B6D4")
		if !p.Dark {
			c = ui.Hex("#0891B2")
		}
		return dagKindVisual{color: c, label: "Trigger", icon: kubai.Zap()}
	case "verification", "blackbox":
		c := ui.Hex("#F43F5E")
		if !p.Dark {
			c = ui.Hex("#E11D48")
		}
		return dagKindVisual{color: c, label: "Blackbox", icon: kubai.FlaskConical()}
	case "exec", "shell":
		c := ui.Hex("#14B8A6")
		if !p.Dark {
			c = ui.Hex("#0D9488")
		}
		return dagKindVisual{color: c, label: "Exec", icon: kubai.Terminal()}
	case "judge", "jev":
		c := ui.Hex("#F59E0B")
		if !p.Dark {
			c = ui.Hex("#D97706")
		}
		return dagKindVisual{color: c, label: "Judge", icon: kubai.Sparkles()}
	case "gate":
		c := ui.Hex("#10B981")
		if !p.Dark {
			c = ui.Hex("#059669")
		}
		return dagKindVisual{color: c, label: "Gate", icon: kubai.ShieldCheck()}
	default:
		c := ui.Hex("#8B5CF6")
		if !p.Dark {
			c = ui.Hex("#6D28D9")
		}
		return dagKindVisual{color: c, label: "Agent", icon: kubai.Bot()}
	}
}

func dagNodeOutputs(n app.DAGNode) []string {
	if len(n.Outputs) > 0 {
		return n.Outputs
	}
	return []string{"next"}
}

func dagNodeHeight(n app.DAGNode) float32 {
	outs := dagNodeOutputs(n)
	return max(float32(148), float32(94+len(outs)*24))
}

func dagInputPortPos(n app.DAGNode) (float32, float32) {
	return n.X, n.Y + dagInputPortY
}

func dagOutputPortPos(n app.DAGNode, portName string) (float32, float32) {
	outs := dagNodeOutputs(n)
	idx := 0
	if portName != "" {
		for i, o := range outs {
			if o == portName {
				idx = i
				break
			}
		}
	}
	bodyTop := dagNodeHeaderH + 28
	// Reserve bottom 32px for the full-width Sandbox meta strip so ports never collide with badges.
	span := dagNodeHeight(n) - bodyTop - 32
	if span < 20 {
		span = 20
	}
	y := n.Y + bodyTop + (float32(idx)+0.5)/float32(len(outs))*span
	return n.X + dagNodeW, y
}

// dagMasterCardSpec computes the virtual, read-only Master Controller card positioned to the
// left of the entry nodes whenever a live/historical DAG run is attached to the canvas.
func (s *desktop) dagMasterCardSpec() (rect ui.Rect, rootIDs []string, ok bool) {
	d := &s.workbench.dag
	if d.activeRun == nil || len(d.workflow.Nodes) == 0 {
		return ui.Rect{}, nil, false
	}
	hasIncoming := make(map[string]bool, len(d.workflow.Nodes))
	for _, e := range d.workflow.Edges {
		if e.BackEdge {
			continue
		}
		if e.To != "" && e.From != e.To {
			hasIncoming[e.To] = true
		}
	}
	minX := float32(1e9)
	var sumRootY float32
	for _, n := range d.workflow.Nodes {
		if n.X < minX {
			minX = n.X
		}
		if !hasIncoming[n.ID] {
			rootIDs = append(rootIDs, n.ID)
			sumRootY += n.Y + dagNodeHeight(n)*0.5
		}
	}
	if len(rootIDs) == 0 {
		first := d.workflow.Nodes[0]
		rootIDs = []string{first.ID}
		sumRootY = first.Y + dagNodeHeight(first)*0.5
	}
	avgY := sumRootY / float32(len(rootIDs))
	const masterH float32 = 148
	rect = ui.Rect{
		X: minX - (dagNodeW + 108),
		Y: float32(math.Round(float64(avgY - masterH*0.5))),
		W: dagNodeW,
		H: masterH,
	}
	return rect, rootIDs, true
}

func dagEdgeControlPoints(x1, y1, x2, y2 float32) (c1x, c1y, c2x, c2y float32) {
	if x2 >= x1+24 {
		dx := clampF32((x2-x1)*0.48, 56, 220)
		return x1 + dx, y1, x2 - dx, y2
	}
	// Graceful downward feedback arch for backward retry/loop edges (clears node bottom edges cleanly).
	dx := clampF32(absF32(x1-x2)*0.32+108, 108, 240)
	loopY := max(y1, y2) + 162
	return x1 + dx, loopY, x2 - dx, loopY
}

func cubicBezierPoint(x0, y0, c1x, c1y, c2x, c2y, x3, y3, t float32) (float32, float32) {
	u := 1 - t
	u2 := u * u
	u3 := u2 * u
	t2 := t * t
	t3 := t2 * t
	x := u3*x0 + 3*u2*t*c1x + 3*u*t2*c2x + t3*x3
	y := u3*y0 + 3*u2*t*c1y + 3*u*t2*c2y + t3*y3
	return x, y
}

func cubicBezierEndTangent(x0, y0, c1x, c1y, c2x, c2y, x3, y3 float32) (float32, float32) {
	dx := x3 - c2x
	dy := y3 - c2y
	if dx*dx+dy*dy < 0.001 {
		dx = x3 - c1x
		dy = y3 - c1y
	}
	if dx*dx+dy*dy < 0.001 {
		dx = x3 - x0
		dy = y3 - y0
	}
	l := float32(math.Hypot(float64(dx), float64(dy)))
	if l < 0.0001 {
		return 1, 0
	}
	return dx / l, dy / l
}

func pointToSegmentDistSq(px, py, ax, ay, bx, by float32) float32 {
	vx, vy := bx-ax, by-ay
	wx, wy := px-ax, py-ay
	c1 := wx*vx + wy*vy
	if c1 <= 0 {
		return wx*wx + wy*wy
	}
	c2 := vx*vx + vy*vy
	if c2 <= c1 {
		dx, dy := px-bx, py-by
		return dx*dx + dy*dy
	}
	b := c1 / c2
	projX, projY := ax+b*vx, ay+b*vy
	dx, dy := px-projX, py-projY
	return dx*dx + dy*dy
}

func formatDAGSandboxMounts(sb app.DAGNodeSandbox) string {
	mode := strings.TrimSpace(sb.Mode)
	if mode == "" {
		mode = "worktree"
	}
	if len(sb.Mounts) == 0 {
		return mode
	}
	parts := make([]string, 0, len(sb.Mounts))
	for _, m := range sb.Mounts {
		if strings.TrimSpace(m.Path) == "" {
			continue
		}
		acc := strings.TrimSpace(m.Access)
		if acc == "" {
			acc = "rw"
		}
		parts = append(parts, m.Path+"="+acc)
	}
	if len(parts) == 0 {
		return mode
	}
	return mode + ": " + strings.Join(parts, ", ")
}

func (s *desktop) ensureDAGStudioDefaults() {
	d := &s.workbench.dag
	if d.scale <= 0 {
		d.scale = 1.0
	}
	if d.selectedEdgeIdx == 0 && len(d.workflow.Edges) == 0 && d.selectedNodeID == "" {
		d.selectedEdgeIdx = -1
	}
	if !d.loaded && len(d.workflow.Nodes) == 0 {
		tpl := strings.TrimSpace(s.workbench.dagTemplate)
		if tpl != "" {
			if wf, ok := tern.BuiltinDAGWorkflow(tpl); ok {
				d.workflow = wf
			} else {
				d.workflow = tern.BlankDAGWorkflow(tpl, "自定义编排模板")
			}
			d.loadedTemplateID = d.workflow.ID
			d.needsFit = true
		} else {
			d.workflow = app.DAGWorkflow{
				Nodes: []app.DAGNode{},
				Edges: []app.DAGEdge{},
			}
			d.loadedTemplateID = ""
		}
		d.selectedEdgeIdx = -1
		d.hoveredEdgeIdx = -1
	}
}

func (s *desktop) loadDAGStudioTemplate(templateID string) {
	s.ensureDAGStudioDefaults()
	d := &s.workbench.dag
	templateID = strings.TrimSpace(templateID)
	s.workbench.dagTemplate = templateID
	d.selectedNodeID = ""
	d.selectedEdgeIdx = -1
	d.hoveredNodeID = ""
	d.hoveredEdgeIdx = -1
	d.launchMsg = ""
	d.activeRunID = ""
	d.activeRun = nil
	d.dslMode = false
	d.dslErr = ""
	d.validationErrs = nil
	d.cyclePromptEdgeIdx = -1
	d.camAnim = dagCameraAnim{}
	d.layoutAnim = dagLayoutAnim{}

	// Apply immediate local template fallback so UI updates with zero lag.
	if templateID == "" {
		d.workflow = app.DAGWorkflow{
			Nodes: []app.DAGNode{},
			Edges: []app.DAGEdge{},
		}
		d.loadedTemplateID = ""
	} else if wf, ok := tern.BuiltinDAGWorkflow(templateID); ok {
		d.workflow = wf
		d.loadedTemplateID = templateID
	} else {
		d.workflow = tern.BlankDAGWorkflow(templateID, "自定义编排模板")
		d.loadedTemplateID = templateID
	}
	d.dirty = false
	d.needsFit = true

	if s.writes == nil || !s.connected {
		d.loaded = true
		return
	}
	d.loading = true
	var out app.DAGStudioState
	s.callQuiet("dag.studio.get", app.DAGStudioParams{TemplateID: templateID}, &out, func(err error) {
		d.loading = false
		if err == nil {
			d.loaded = true
			if len(out.Workflow.Nodes) > 0 || out.Workflow.ID != "" {
				d.workflow = out.Workflow
				d.loadedTemplateID = out.Workflow.ID
				s.workbench.dagTemplate = out.Workflow.ID
			} else if templateID == "" {
				d.workflow = app.DAGWorkflow{
					Nodes: []app.DAGNode{},
					Edges: []app.DAGEdge{},
				}
				d.loadedTemplateID = ""
				s.workbench.dagTemplate = ""
			}
			d.workflows = out.Workflows
			s.workbench.ternStatus.Workflows = out.Workflows
			d.plugins = out.Nodes
			d.dirty = false
			d.needsFit = true
		}
		s.refreshDAGRuns("")
		s.refreshDAGCatalog()
	})
}

func (s *desktop) saveDAGWorkflow(explicit bool) {
	d := &s.workbench.dag
	if strings.TrimSpace(d.workflow.ID) == "" {
		d.workflow.ID = strings.TrimSpace(s.workbench.dagTemplate)
		if d.workflow.ID == "" {
			d.workflow.ID = fmt.Sprintf("tpl_%d", time.Now().Unix()%100000)
			s.workbench.dagTemplate = d.workflow.ID
			d.loadedTemplateID = d.workflow.ID
		}
	}
	if strings.TrimSpace(d.workflow.Name) == "" {
		if s.isZH() {
			d.workflow.Name = "自定义编排模板"
		} else {
			d.workflow.Name = "Custom Workflow"
		}
	}
	if verrs := s.validateDAGWorkflowLocal(); len(verrs) > 0 {
		d.validationErrs = verrs
		d.dirty = true
		if explicit {
			s.focusDAGValidationError(verrs[0])
			s.pushErrorToast(verrs[0].Message)
		}
		return
	}
	d.validationErrs = nil
	d.cyclePromptEdgeIdx = -1
	d.dirty = false
	if explicit {
		d.savedFlashUntil = time.Now().Add(2 * time.Second)
	}
	// Update local workflows catalog title immediately.
	found := false
	for i := range d.workflows {
		if d.workflows[i].ID == d.workflow.ID {
			d.workflows[i].Name = d.workflow.Name
			found = true
			break
		}
	}
	if !found {
		d.workflows = append(d.workflows, app.DAGWorkflowMeta{ID: d.workflow.ID, Name: d.workflow.Name})
	}
	if s.writes == nil || !s.connected {
		if explicit {
			if s.isZH() {
				s.pushSaveToast("已保存编排模板")
			} else {
				s.pushSaveToast("Workflow template saved")
			}
		}
		return
	}
	d.saving = true
	var out app.DAGStudioState
	s.callQuiet("dag.workflow.save", d.workflow, &out, func(err error) {
		d.saving = false
		if err == nil {
			d.validationErrs = nil
			if len(out.Workflows) > 0 {
				d.workflows = out.Workflows
				s.workbench.ternStatus.Workflows = out.Workflows
			}
			if explicit {
				if s.isZH() {
					s.pushSaveToast("已保存编排模板 · " + d.workflow.Name)
				} else {
					s.pushSaveToast("Saved workflow · " + d.workflow.Name)
				}
			}
		} else {
			d.dirty = true
			d.validationErrs = []tern.ValidationError{{Code: "save_failed", Message: err.Error()}}
			s.pushErrorToast(err.Error())
		}
	})
}

func (s *desktop) createBlankDAGWorkflow() {
	d := &s.workbench.dag
	id := fmt.Sprintf("tpl_%d", time.Now().Unix()%100000)
	name := fmt.Sprintf("自定义模板 %s", time.Now().Format("15:04"))
	if !s.isZH() {
		name = fmt.Sprintf("Custom Flow %s", time.Now().Format("15:04"))
	}
	d.workflow = tern.BlankDAGWorkflow(id, name)
	d.loadedTemplateID = id
	s.workbench.dagTemplate = id
	d.selectedNodeID = "n1"
	d.selectedEdgeIdx = -1
	d.needsFit = true
	s.saveDAGWorkflow(true)
}

func (s *desktop) duplicateDAGWorkflow() {
	d := &s.workbench.dag
	raw, _ := json.Marshal(d.workflow)
	var cp app.DAGWorkflow
	_ = json.Unmarshal(raw, &cp)
	cp.ID = fmt.Sprintf("tpl_%d", time.Now().Unix()%100000)
	if s.isZH() {
		cp.Name = strings.TrimSpace(cp.Name) + " (副本)"
	} else {
		cp.Name = strings.TrimSpace(cp.Name) + " (Copy)"
	}
	d.workflow = cp
	d.loadedTemplateID = cp.ID
	s.workbench.dagTemplate = cp.ID
	s.saveDAGWorkflow(true)
}

func (s *desktop) deleteDAGWorkflowByID(delID string) {
	d := &s.workbench.dag
	delID = strings.TrimSpace(delID)
	d.selectedNodeID = ""
	d.selectedEdgeIdx = -1
	d.validationErrs = nil
	d.cyclePromptEdgeIdx = -1
	if delID == "" {
		d.workflow = app.DAGWorkflow{Nodes: []app.DAGNode{}, Edges: []app.DAGEdge{}}
		d.loadedTemplateID = ""
		s.workbench.dagTemplate = ""
		d.dirty = false
		return
	}
	// Optimistically remove from saved workflows immediately.
	kept := make([]app.DAGWorkflowMeta, 0, len(d.workflows))
	for _, m := range d.workflows {
		if m.ID != delID {
			kept = append(kept, m)
		}
	}
	d.workflows = kept
	s.workbench.ternStatus.Workflows = kept
	if d.workflow.ID == delID {
		d.workflow = app.DAGWorkflow{Nodes: []app.DAGNode{}, Edges: []app.DAGEdge{}}
		d.loadedTemplateID = ""
		s.workbench.dagTemplate = ""
		d.dirty = false
	}
	if s.writes == nil || !s.connected {
		d.needsFit = true
		if s.isZH() {
			s.pushSaveToast("已删除工作流")
		} else {
			s.pushSaveToast("Workflow deleted")
		}
		return
	}
	var out app.DAGStudioState
	s.call("dag.workflow.delete", app.DAGDeleteParams{ID: delID}, &out, func(err error) {
		if err == nil {
			d.workflows = out.Workflows
			s.workbench.ternStatus.Workflows = out.Workflows
			if d.workflow.ID == "" || d.workflow.ID == delID {
				d.workflow = out.Workflow
				d.loadedTemplateID = out.Workflow.ID
				s.workbench.dagTemplate = out.Workflow.ID
			}
			d.dirty = false
			d.needsFit = true
			if s.isZH() {
				s.pushSaveToast("已删除工作流")
			} else {
				s.pushSaveToast("Workflow deleted")
			}
		}
	})
}

func (s *desktop) deleteOrResetDAGWorkflow() {
	d := &s.workbench.dag
	s.deleteDAGWorkflowByID(d.workflow.ID)
}

func (s *desktop) addDAGNodeFromPlugin(np app.DAGNodePlugin) {
	d := &s.workbench.dag
	d.addMenuOpen = false
	d.locked = false
	if strings.TrimSpace(d.workflow.ID) == "" {
		d.workflow.ID = fmt.Sprintf("tpl_%d", time.Now().Unix()%100000)
		if strings.TrimSpace(d.workflow.Name) == "" {
			if s.isZH() {
				d.workflow.Name = fmt.Sprintf("自定义模板 %s", time.Now().Format("15:04"))
			} else {
				d.workflow.Name = fmt.Sprintf("Custom Flow %s", time.Now().Format("15:04"))
			}
		}
		d.loadedTemplateID = d.workflow.ID
		s.workbench.dagTemplate = d.workflow.ID
	}
	id := fmt.Sprintf("n%d", time.Now().UnixNano()%1000000)
	vw := d.lastCanvasRect.W
	vh := d.lastCanvasRect.H
	if vw <= 100 {
		vw = 960
	}
	if vh <= 100 {
		vh = 600
	}
	sc := d.scale
	if sc <= 0 {
		sc = 1
	}
	wx := float32(math.Round(float64((vw*0.36 - d.panX) / sc)))
	wy := float32(math.Round(float64((vh*0.42 - d.panY) / sc)))
	// Avoid stacking directly on top of an existing node.
	for _, existing := range d.workflow.Nodes {
		if absF32(existing.X-wx) < 24 && absF32(existing.Y-wy) < 24 {
			wx += 36
			wy += 36
		}
	}
	propVals := make(map[string]string, len(np.Properties))
	for _, pr := range np.Properties {
		if pr.Default != "" {
			propVals[pr.Name] = pr.Default
		}
	}
	kind := np.Category
	if kind == "" {
		kind = np.Runner.Kind
	}
	if kind == "" {
		kind = "agent"
	}
	runner := np.Runner.Runtime
	if runner == "" {
		if np.Runner.Kind == "exec" {
			runner = "shell"
		} else {
			runner = "claude"
		}
	}
	outs := append([]string(nil), np.Outputs...)
	if len(outs) == 0 {
		outs = []string{"next"}
	}
	d.workflow.Nodes = append(d.workflow.Nodes, app.DAGNode{
		ID:         id,
		PluginID:   np.ID,
		X:          wx,
		Y:          wy,
		Title:      np.Name,
		Kind:       kind,
		Runner:     runner,
		Sandbox:    formatDAGSandboxMounts(np.Sandbox),
		Outputs:    outs,
		Desc:       np.Description,
		Prompt:     np.ScriptBody,
		PropValues: propVals,
	})
	d.selectedNodeID = id
	d.selectedEdgeIdx = -1
	d.dirty = true
	s.saveDAGWorkflow(false)
}

func (s *desktop) deleteSelectedDAGEntity() {
	d := &s.workbench.dag
	if d.selectedNodeID != "" {
		delID := d.selectedNodeID
		keptNodes := make([]app.DAGNode, 0, len(d.workflow.Nodes))
		for _, n := range d.workflow.Nodes {
			if n.ID != delID {
				keptNodes = append(keptNodes, n)
			}
		}
		keptEdges := make([]app.DAGEdge, 0, len(d.workflow.Edges))
		for _, e := range d.workflow.Edges {
			if e.From != delID && e.To != delID {
				keptEdges = append(keptEdges, e)
			}
		}
		d.workflow.Nodes = keptNodes
		d.workflow.Edges = keptEdges
		d.selectedNodeID = ""
		if len(keptNodes) == 0 {
			d.validationErrs = nil
			d.cyclePromptEdgeIdx = -1
			if d.workflow.ID != "" {
				s.deleteDAGWorkflowByID(d.workflow.ID)
			}
			return
		}
		d.dirty = true
		s.saveDAGWorkflow(false)
		return
	}
	if d.selectedEdgeIdx >= 0 && d.selectedEdgeIdx < len(d.workflow.Edges) {
		idx := d.selectedEdgeIdx
		d.workflow.Edges = append(d.workflow.Edges[:idx], d.workflow.Edges[idx+1:]...)
		d.selectedEdgeIdx = -1
		d.dirty = true
		s.saveDAGWorkflow(false)
	}
}

func (s *desktop) duplicateSelectedDAGNode() {
	d := &s.workbench.dag
	var src *app.DAGNode
	for i := range d.workflow.Nodes {
		if d.workflow.Nodes[i].ID == d.selectedNodeID {
			src = &d.workflow.Nodes[i]
			break
		}
	}
	if src == nil {
		return
	}
	cp := *src
	cp.ID = fmt.Sprintf("n%d", time.Now().UnixNano()%1000000)
	cp.X += 42
	cp.Y += 42
	if s.isZH() {
		cp.Title += " (副本)"
	} else {
		cp.Title += " (Copy)"
	}
	cp.Outputs = append([]string(nil), src.Outputs...)
	if src.PropValues != nil {
		cp.PropValues = make(map[string]string, len(src.PropValues))
		for k, v := range src.PropValues {
			cp.PropValues[k] = v
		}
	}
	d.workflow.Nodes = append(d.workflow.Nodes, cp)
	d.selectedNodeID = cp.ID
	d.selectedEdgeIdx = -1
	d.dirty = true
	s.saveDAGWorkflow(false)
}

func (s *desktop) autoLayoutDAGWorkflow() {
	d := &s.workbench.dag
	nodes := d.workflow.Nodes
	if len(nodes) == 0 {
		return
	}
	fromPos := make(map[string]dagNodePos, len(nodes))
	for _, n := range nodes {
		fromPos[n.ID] = dagNodePos{x: n.X, y: n.Y}
	}
	indexByID := make(map[string]int, len(nodes))
	inDeg := make([]int, len(nodes))
	adj := make([][]int, len(nodes))
	preds := make([][]int, len(nodes))
	for i, n := range nodes {
		indexByID[n.ID] = i
	}
	for _, e := range d.workflow.Edges {
		u, okU := indexByID[e.From]
		v, okV := indexByID[e.To]
		if !okU || !okV || u == v {
			continue
		}
		adj[u] = append(adj[u], v)
		preds[v] = append(preds[v], u)
		inDeg[v]++
	}

	layer := make([]int, len(nodes))
	visited := make([]bool, len(nodes))
	queue := make([]int, 0, len(nodes))
	for i := range nodes {
		if inDeg[i] == 0 {
			queue = append(queue, i)
		}
	}
	for len(queue) > 0 {
		u := queue[0]
		queue = queue[1:]
		visited[u] = true
		for _, v := range adj[u] {
			if layer[v] < layer[u]+1 {
				layer[v] = layer[u] + 1
			}
			inDeg[v]--
			if inDeg[v] == 0 {
				queue = append(queue, v)
			}
		}
	}
	// Place any cyclic / unvisited nodes cleanly in the next layer after their predecessors.
	for i := range nodes {
		if visited[i] {
			continue
		}
		maxP := 0
		for _, pIdx := range preds[i] {
			if layer[pIdx]+1 > maxP {
				maxP = layer[pIdx] + 1
			}
		}
		layer[i] = maxP
	}

	maxLayer := 0
	byLayer := make(map[int][]int)
	for i, l := range layer {
		if l > maxLayer {
			maxLayer = l
		}
		byLayer[l] = append(byLayer[l], i)
	}

	const (
		colStepX float32 = 342
		startX   float32 = 48
		centerY  float32 = 240
		gapY     float32 = 46
	)
	for l := 0; l <= maxLayer; l++ {
		grp := byLayer[l]
		if len(grp) == 0 {
			continue
		}
		// Barycenter sort using predecessor Y positions to reduce wire crossings.
		if l > 0 {
			sort.SliceStable(grp, func(a, b int) bool {
				avgY := func(idx int) float32 {
					if len(preds[idx]) == 0 {
						return nodes[idx].Y
					}
					var sum float32
					for _, pIdx := range preds[idx] {
						sum += nodes[pIdx].Y
					}
					return sum / float32(len(preds[idx]))
				}
				return avgY(grp[a]) < avgY(grp[b])
			})
		}
		var totalH float32
		for idxPos, nodeIdx := range grp {
			totalH += dagNodeHeight(nodes[nodeIdx])
			if idxPos > 0 {
				totalH += gapY
			}
		}
		curY := centerY - totalH*0.5
		if curY < 40 {
			curY = 40
		}
		for _, nodeIdx := range grp {
			nodes[nodeIdx].X = startX + float32(l)*colStepX
			nodes[nodeIdx].Y = float32(math.Round(float64(curY)))
			curY += dagNodeHeight(nodes[nodeIdx]) + gapY
		}
	}
	toPos := make(map[string]dagNodePos, len(nodes))
	moved := false
	for _, n := range nodes {
		toPos[n.ID] = dagNodePos{x: n.X, y: n.Y}
		if prev, ok := fromPos[n.ID]; ok && (absF32(prev.x-n.X) > 0.5 || absF32(prev.y-n.Y) > 0.5) {
			moved = true
		}
	}
	if moved {
		d.layoutAnim = dagLayoutAnim{
			pending: true,
			from:    fromPos,
			to:      toPos,
		}
	} else {
		d.layoutAnim = dagLayoutAnim{}
	}
	d.dirty = true
	if d.cameraInitialized && d.lastCanvasRect.W > 80 && d.lastCanvasRect.H > 80 {
		s.triggerFitAndCenterDAGCanvas(d.lastCanvasRect)
	} else {
		d.needsFit = true
	}
	s.saveDAGWorkflow(false)
}

func (s *desktop) computeDAGFitTarget(canvasRect ui.Rect) (scale, panX, panY float32, ok bool) {
	d := &s.workbench.dag
	if len(d.workflow.Nodes) == 0 {
		return 1.0, 0, 0, true
	}
	if canvasRect.W < 80 || canvasRect.H < 80 {
		return 0, 0, 0, false
	}
	minX := float32(1e9)
	minY := float32(1e9)
	maxX := float32(-1e9)
	maxY := float32(-1e9)
	for _, n := range d.workflow.Nodes {
		nh := dagNodeHeight(n)
		if n.X < minX {
			minX = n.X
		}
		if n.Y < minY {
			minY = n.Y
		}
		if n.X+dagNodeW > maxX {
			maxX = n.X + dagNodeW
		}
		if n.Y+nh > maxY {
			maxY = n.Y + nh
		}
	}
	if masterR, _, hasMaster := s.dagMasterCardSpec(); hasMaster {
		if masterR.X < minX {
			minX = masterR.X
		}
		if masterR.Y < minY {
			minY = masterR.Y
		}
		if masterR.X+masterR.W > maxX {
			maxX = masterR.X + masterR.W
		}
		if masterR.Y+masterR.H > maxY {
			maxY = masterR.Y + masterR.H
		}
	}
	graphW := max(float32(1), maxX-minX)
	graphH := max(float32(1), maxY-minY)
	padX := float32(72)
	padTop := float32(76)
	padBot := float32(84)
	availW := max(float32(180), canvasRect.W-padX*2)
	availH := max(float32(160), canvasRect.H-padTop-padBot)
	sc := min(availW/graphW, availH/graphH)
	sc = clampF32(sc, 0.52, 1.02)
	px := float32(math.Round(float64((canvasRect.W-graphW*sc)*0.5 - minX*sc)))
	py := float32(math.Round(float64(padTop + (availH-graphH*sc)*0.5 - minY*sc)))
	return sc, px, py, true
}

func (s *desktop) fitAndCenterDAGCanvas(canvasRect ui.Rect) {
	d := &s.workbench.dag
	sc, px, py, ok := s.computeDAGFitTarget(canvasRect)
	if !ok {
		return
	}
	d.camAnim = dagCameraAnim{}
	d.scale = sc
	d.panX = px
	d.panY = py
	d.needsFit = false
	d.cameraInitialized = true
}

func (s *desktop) triggerFitAndCenterDAGCanvas(canvasRect ui.Rect) {
	d := &s.workbench.dag
	if !d.cameraInitialized {
		s.fitAndCenterDAGCanvas(canvasRect)
		return
	}
	sc, px, py, ok := s.computeDAGFitTarget(canvasRect)
	if !ok {
		return
	}
	d.needsFit = false
	if absF32(sc-d.scale) < 0.001 && absF32(px-d.panX) < 0.5 && absF32(py-d.panY) < 0.5 {
		d.scale, d.panX, d.panY = sc, px, py
		d.camAnim = dagCameraAnim{}
		return
	}
	d.camAnim = dagCameraAnim{
		pending:   true,
		fromPanX:  d.panX,
		fromPanY:  d.panY,
		fromScale: d.scale,
		toPanX:    px,
		toPanY:    py,
		toScale:   sc,
	}
}

func (s *desktop) zoomDAGCanvasAt(newScale, anchorSX, anchorSY float32) {
	d := &s.workbench.dag
	d.camAnim = dagCameraAnim{}
	oldScale := d.scale
	if oldScale <= 0 {
		oldScale = 1
	}
	clamped := clampF32(newScale, dagMinScale, dagMaxScale)
	if absF32(clamped-oldScale) < 0.0005 {
		return
	}
	wx := (anchorSX - d.panX) / oldScale
	wy := (anchorSY - d.panY) / oldScale
	d.scale = clamped
	d.panX = anchorSX - wx*clamped
	d.panY = anchorSY - wy*clamped
}

func (s *desktop) triggerZoomDAGCanvasAt(newScale, anchorSX, anchorSY float32) {
	d := &s.workbench.dag
	baseScale := d.scale
	basePanX := d.panX
	basePanY := d.panY
	if d.camAnim.active || d.camAnim.pending {
		baseScale = d.camAnim.toScale
		basePanX = d.camAnim.toPanX
		basePanY = d.camAnim.toPanY
	}
	if baseScale <= 0 {
		baseScale = 1
	}
	clamped := clampF32(newScale, dagMinScale, dagMaxScale)
	if absF32(clamped-baseScale) < 0.0005 {
		return
	}
	wx := (anchorSX - basePanX) / baseScale
	wy := (anchorSY - basePanY) / baseScale
	toPanX := anchorSX - wx*clamped
	toPanY := anchorSY - wy*clamped
	d.camAnim = dagCameraAnim{
		pending:   true,
		fromPanX:  d.panX,
		fromPanY:  d.panY,
		fromScale: d.scale,
		toPanX:    toPanX,
		toPanY:    toPanY,
		toScale:   clamped,
	}
}

func (s *desktop) launchSingleDAGNode(n app.DAGNode) {
	d := &s.workbench.dag
	if d.launchingNode {
		return
	}
	if s.writes == nil || !s.connected {
		d.launchOK = true
		d.launchMsg = fmt.Sprintf("已模拟启动节点 [%s]", n.Title)
		s.spawnTernAgentTab(n.Runner, "DAG · "+n.Title, n.Prompt)
		return
	}
	d.launchingNode = true
	d.launchMsg = ""
	var out app.DAGLaunchNodeResult
	s.call("dag.node.launch", app.DAGLaunchNodeParams{
		ProjectID: s.activeBoardProjectID(),
		Title:     n.Title,
		Colors:    s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors(),
		Kind:      n.Kind,
		Runner:    n.Runner,
		Sandbox:   n.Sandbox,
		Desc:      n.Desc,
		Prompt:    n.Prompt,
	}, &out, func(err error) {
		d.launchingNode = false
		if err != nil {
			d.launchOK = false
			d.launchMsg = err.Error()
			return
		}
		d.launchOK = out.OK
		d.launchMsg = out.Message
		if out.OK && out.BlockID != "" {
			s.workbench.lastSeenSpawnBlk = out.BlockID
			s.workbench.activeBlockID = out.BlockID
			s.refreshTernStatus()
		}
	})
}

func (s *desktop) openDAGDSLMode() {
	d := &s.workbench.dag
	raw, _ := json.MarshalIndent(d.workflow, "", "  ")
	text := string(raw) + "\n"
	buf := editor.NewBuffer(text)
	buf.SetLanguage(editor.LanguageFor("workflow.json"))
	d.dslEditor = &editor.State{
		Buffer:   buf,
		Font:     ui.Font{Family: s.codeFontFamily(), Size: 12.5},
		SoftWrap: false,
	}
	d.dslErr = ""
	d.dslMode = true
}

func (s *desktop) formatDAGDSLEditor() {
	d := &s.workbench.dag
	if d.dslEditor == nil || d.dslEditor.Buffer == nil {
		return
	}
	var parsed any
	if err := json.Unmarshal([]byte(d.dslEditor.Buffer.String()), &parsed); err != nil {
		d.dslErr = "JSON: " + err.Error()
		return
	}
	pretty, err := json.MarshalIndent(parsed, "", "  ")
	if err != nil {
		d.dslErr = err.Error()
		return
	}
	buf := editor.NewBuffer(string(pretty) + "\n")
	buf.SetLanguage(editor.LanguageFor("workflow.json"))
	d.dslEditor.Buffer = buf
	d.dslErr = ""
}

func (s *desktop) applyDAGDSLEditor() {
	d := &s.workbench.dag
	if d.dslEditor == nil || d.dslEditor.Buffer == nil {
		return
	}
	var parsed app.DAGWorkflow
	if err := json.Unmarshal([]byte(d.dslEditor.Buffer.String()), &parsed); err != nil {
		d.dslErr = "JSON: " + err.Error()
		return
	}
	if len(parsed.Nodes) == 0 {
		if s.isZH() {
			d.dslErr = "缺少 nodes 数组或节点为空"
		} else {
			d.dslErr = "nodes array is empty"
		}
		return
	}
	if parsed.ID == "" {
		parsed.ID = d.workflow.ID
	}
	if parsed.Edges == nil {
		parsed.Edges = []app.DAGEdge{}
	}
	d.workflow = parsed
	d.loadedTemplateID = parsed.ID
	s.workbench.dagTemplate = parsed.ID
	d.selectedNodeID = ""
	d.selectedEdgeIdx = -1
	d.dslErr = ""
	d.dslMode = false
	d.needsFit = true
	s.saveDAGWorkflow(true)
}

// ══════════════════════════════════════════════════════════════════════════════
// NATIVE GPU TEMPLATE STUDIO (Canvas + Floating Glass Toolbars + Inspector)
// ══════════════════════════════════════════════════════════════════════════════

func (s *desktop) renderNativeDAGTemplateStudio(c *ui.Context, p palette) {
	s.ensureDAGStudioDefaults()
	d := &s.workbench.dag
	zh := s.isZH()
	reduceMotion := s.reduceMotion(c)

	// Keyboard shortcuts when canvas is active and no text input has focus.
	if !c.FocusTakesText() {
		if c.Shortcut(ui.Cmd, ui.KeyS) {
			if d.dslMode {
				s.applyDAGDSLEditor()
			} else {
				s.saveDAGWorkflow(true)
			}
		}
		if !d.dslMode {
			if c.Shortcut(ui.Cmd, ui.Key0) {
				s.triggerFitAndCenterDAGCanvas(d.lastCanvasRect)
			}
			if !d.locked && (c.Shortcut(0, ui.KeyDelete) || c.Shortcut(0, ui.KeyBackspace)) {
				if d.selectedNodeID != "" || d.selectedEdgeIdx >= 0 {
					s.deleteSelectedDAGEntity()
				}
			}
		}
	}

	dslKey := "canvas"
	dslOrder := 0
	if d.dslMode {
		dslKey = "dsl"
		dslOrder = 1
	}
	dslProg, dslDir, _ := d.dslViewAnim.eval(
		c,
		dslKey,
		dslOrder,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)

	// JSON DSL Editor full overlay view (native Zed-style editor.View!)
	if d.dslMode {
		s.renderNativeDAGDSLPane(c, p, zh, dslProg, dslDir)
		return
	}

	hasInspector := d.selectedNodeID != "" || (d.selectedEdgeIdx >= 0 && d.selectedEdgeIdx < len(d.workflow.Edges))
	if hasInspector {
		d.lastInspNodeID = d.selectedNodeID
		d.lastInspEdgeIdx = d.selectedEdgeIdx
	}
	inspProg, inspVis := d.inspectorAnim.eval(
		c,
		hasInspector,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)

	stageW := s.dagStageWidth(c)
	targetInspW := min(float32(338), max(float32(236), float32(math.Round(float64(stageW*0.42)))))

	splitRow := ui.Row(c.Key("dag-template-split")).Grow(1).Fill().MinWidth(0).MinHeight(0).Clip()
	if dslProg < 0.999 {
		applyDirectionalReveal(splitRow, dslProg, dslDir, true, 16, 0)
	}
	splitRow.Children(func() {
		// Left/Main Area: Infinite Native GPU Canvas + Floating Glass Controls
		stage := ui.Box(c.Key("dag-canvas-host")).Grow(1).Basis(0).FillHeight().MinWidth(0).MinHeight(0).Clip()
		stage.Children(func() {
			s.renderNativeDAGCanvas(c, p, zh)
			s.renderDAGEmptyCanvasCard(c, p, zh, reduceMotion)
			s.renderDAGFloatingTopToolbar(c, p, zh, reduceMotion)
			s.renderDAGValidationOverlay(c, p, zh)
			s.renderDAGRunFloatingBanner(c, p, zh)
			s.renderDAGHumanGateOverlay(c, p, zh)
			s.renderDAGFloatingBottomControls(c, p, zh, reduceMotion)
			s.renderDAGTrustConfirmDialog(c, p, zh)
			s.renderDAGCanvasContextMenu(c, p, zh)
		})

		// Right Area: Smooth 200ms Node / Edge / Master Inspector Panel
		if inspVis {
			inspNodeID := d.selectedNodeID
			inspEdgeIdx := d.selectedEdgeIdx
			if !hasInspector {
				inspNodeID = d.lastInspNodeID
				inspEdgeIdx = d.lastInspEdgeIdx
			}
			wrapW := float32(math.Round(float64(targetInspW * inspProg)))
			wrap := ui.Box(c.Key("dag-inspector-wrap")).Width(wrapW).FillHeight().MinHeight(0).Shrink(0).Clip().IgnoreInput(!hasInspector)
			wrap.Children(func() {
				s.renderDAGInspectorPanel(c, p, zh, reduceMotion, inspNodeID, inspEdgeIdx, targetInspW, inspProg)
			})
		}
	})
}

func (s *desktop) renderDAGEmptyCanvasCard(c *ui.Context, p palette, zh, reduceMotion bool) {
	d := &s.workbench.dag
	wantOpen := len(d.workflow.Nodes) == 0 && d.activeRun == nil
	prog, vis := d.emptyStateAnim.eval(
		c,
		wantOpen,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !vis {
		return
	}

	layer := ui.Box(c.Key("dag-empty-state-layer")).Absolute().Left(0).Top(0).Right(0).Bottom(0).Padding(16).ZIndex(6).Center().IgnoreInput(!wantOpen)
	layer.Children(func() {
		card := ui.Column(c.Key("dag-empty-state-card")).FillWidth().MaxWidth(420).Padding(22, 24).Gap(14).Radius(16).
			AlignItems(ui.Center).
			Background(p.PanelOpaque).Border(1, p.Border).Shadow(0, 14, 34, 0, p.Shadow.Alpha(0.22))
		if prog < 0.999 {
			sc := 0.96 + 0.04*prog
			card.Translate(0, (1-prog)*12).Scale(sc, sc).Opacity(prog)
		}
		card.Children(func() {
			ui.Box(c).Size(44, 44).Radius(12).Center().
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.30)).Children(func() {
				ui.Icon(c, kubai.GitFork()).FontSize(20).TextColor(p.Accent)
			})

			title := "No DAG Workflow Yet"
			subtitle := "Start from a blank canvas to compose your own Agents, scripts, and human gates."
			newLbl := "New Blank Workflow"
			if zh {
				title = "暂无编排工作流"
				subtitle = "从空白画布开始自由编排你的 Agent、脚本与人工门禁节点。"
				newLbl = "新建空白工作流"
			}
			ui.Column(c).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
				ui.Text(c, title).FontSize(15).FontWeight(650).TextColor(p.Text).SingleLine()
				ui.Text(c, subtitle).FontSize(12).LineHeight(1.5).TextColor(p.TextMuted).TextAlign(ui.Center)
			})

			lobeBtn(c, p, "dag-empty-new-blank", newLbl, btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Plus(),
			}).OnClick(func() {
				if wantOpen {
					s.createBlankDAGWorkflow()
				}
			})
		})
	})
}

func (s *desktop) renderNativeDAGDSLPane(c *ui.Context, p palette, zh bool, dslProg, dslDir float32) {
	d := &s.workbench.dag
	if d.dslEditor == nil {
		s.openDAGDSLMode()
	}
	root := ui.Column(c.Key("dag-dsl-root")).Grow(1).Fill().MinWidth(0).MinHeight(0).Clip()
	if dslProg < 0.999 {
		applyDirectionalReveal(root, dslProg, dslDir, true, 16, 0)
	}
	root.Children(func() {
		ui.Row(c).FillWidth().Height(42).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
			Background(p.Surface.Alpha(0.65)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			title := "Workflow JSON DSL"
			fmtLbl := "Format"
			applyLbl := "Apply & Save"
			if zh {
				title = "模板 JSON DSL 源码"
				fmtLbl = "格式化"
				applyLbl = "应用到画布并保存"
			}
			s.renderDAGModeSwitch(c, p, zh)
			ui.Icon(c, kubai.Code()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
			ui.Text(c, title).FontSize(12.5).FontWeight(630).TextColor(p.Text).MinWidth(0).Shrink(1).SingleLine().Ellipsis("…")
			if d.dslErr != "" {
				nebulaStatusPill(c, d.dslErr, p.Danger)
			}
			ui.Spacer(c)
			lobeBtn(c, p, "dag-dsl-format", fmtLbl, btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    kubai.AlignLeft(),
			}).OnClick(s.formatDAGDSLEditor)
			lobeBtn(c, p, "dag-dsl-apply", applyLbl, btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Check(),
			}).OnClick(s.applyDAGDSLEditor)
		})

		d.dslEditor.Font.Family = p.CodeFont
		edTheme := p.editorTheme(c.Theme())
		edTheme.Background = p.CodeBg
		edTheme.ActiveLine = p.Accent.Alpha(0.06)
		d.dslEditor.Theme = edTheme
		editor.View(c.Key("dag-dsl-editor"), d.dslEditor).Grow(1).FillWidth().MinHeight(0)
	})
}

func (s *desktop) renderDAGModeSwitch(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	const (
		segH   float32 = 24
		segGap float32 = 2
		padX   float32 = 2.5
	)
	segW := float32(58)
	if !zh {
		segW = 66
	}
	targetPos := float32(0)
	if d.dslMode {
		targetPos = 1
	}

	bg, border := glassChoiceTrackColors(p)
	track := ui.Row(c.Key("dag-view-mode-track")).Role(ui.RoleTabList).FocusGroup(ui.Horizontal).
		Height(segH+5).Padding(2.5, padX).Gap(segGap).Radius(radiusPill).AlignItems(ui.Center).Shrink(0).
		Background(bg).Border(1, border)

	d.lastDSLThumbPos = animateLiquidSegmentThumb(track, p, "dag-dsl-pos", targetPos,
		liquidSegmentGeom{SegW: segW, SegH: segH, Gap: segGap, PadX: padX, Stretch: 0.14, Squeeze: 0.06},
		reduceMotion || p.Transition.Duration < 0 || s.themeWave.active, &d.lastDSLThumbPos)

	motionTr := uiMotionTransition(p, reduceMotion)
	opts := []struct {
		dsl   bool
		key   string
		label string
		icon  *ui.SVG
	}{
		{false, "canvas", "Canvas", kubai.GitFork()},
		{true, "dsl", "JSON", kubai.Code()},
	}
	if zh {
		opts[0].label = "画布"
		opts[1].label = "DSL"
	}
	track.Children(func() {
		for _, item := range opts {
			opt := item
			active := d.dslMode == opt.dsl
			btn := ui.ButtonBase(c.Key("dag-view-mode-"+opt.key)).Role(ui.RoleTab).Label(opt.label).AccessSelected(active).
				Width(segW).Height(segH).Gap(4).Radius(radiusPill).Center().
				Border(1, ui.Transparent).Cursor(ui.CursorPointer).Transition(motionTr)
			fg := p.TextMuted
			fw := 520
			if active {
				fg = p.Text
				fw = 600
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p))
				fg = p.Text
			}
			if !reduceMotion && btn.Pressed() {
				btn.Scale(0.95, 0.95)
				if !active {
					btn.Background(settingsGlassHoverBg(p))
				}
			}
			btn.Children(func() {
				icCol := p.IconMuted
				if active {
					icCol = p.Accent
				}
				ui.Icon(c, opt.icon).FontSize(11.5).TextColor(icCol).Shrink(0)
				ui.Text(c, opt.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
			}).OnClick(func() {
				if opt.dsl {
					if !d.dslMode {
						s.openDAGDSLMode()
					}
				} else if d.dslMode {
					d.dslMode = false
					d.dslErr = ""
				}
			})
		}
	})
}

func (s *desktop) renderDAGFloatingTopToolbar(c *ui.Context, p palette, zh, reduceMotion bool) {
	d := &s.workbench.dag
	bypass := s.ghGlassBypass()
	canvasW := d.lastCanvasRect.W
	if canvasW <= 50 {
		canvasW = s.dagStageWidth(c)
	}
	hasActiveWorkflow := len(d.workflow.Nodes) > 0 || strings.TrimSpace(d.workflow.ID) != "" || d.dirty
	editProg, editVis := d.toolbarEditAnim.eval(
		c,
		hasActiveWorkflow,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)

	bar := ui.Row(c.Key("dag-float-top-bar")).Absolute().Left(14).Top(12).ZIndex(10).
		Height(36).MaxWidth(max(float32(220), canvasW-28)).Padding(0, 8).Gap(6).Radius(radiusShell).AlignItems(ui.Center).Clip().
		Background(p.PanelOpaque).Border(1, p.Border).Shadow(0, 8, 24, 0, p.Shadow.Alpha(0.22))
	bar.Children(func() {
		s.renderDAGModeSwitch(c, p, zh)

		ui.Box(c).Width(1).Height(16).Background(p.BorderSubtle).Shrink(0)

		// + Add Node from Plugin Library Popover
		addLbl := "Add Node"
		if zh {
			addLbl = "添加节点"
		}
		addBtn := ui.ButtonBase(c.Key("dag-add-node-btn")).Label(addLbl).
			Height(26).Padding(0, 9).Gap(5).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).
			Background(p.SurfaceRaised).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(uiMotionTransition(p, reduceMotion))
		if addBtn.Hovered() || d.addMenuOpen {
			addBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.5))
		}
		addBtn.Children(func() {
			ui.Icon(c, kubai.Plus()).FontSize(12).TextColor(p.Accent).Shrink(0)
			ui.Text(c, addLbl).FontSize(11.5).FontWeight(580).TextColor(p.Text).SingleLine()
			ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
		})
		liquidPopover(c, "dag-add-node-pop", addBtn, &d.addMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
			ui.Column(c).Width(300).Gap(3).Children(func() {
				baseHdr := "Basic Nodes"
				if zh {
					baseHdr = "基础节点"
				}
				ui.Text(c, baseHdr).FontSize(11).FontWeight(620).TextColor(p.TextSubtle).Padding(2, 8, 2, 8)
				primitives := []app.DAGNodePlugin{
					{
						Name:        func() string { if zh { return "AI Agent 节点" }; return "AI Agent Node" }(),
						Category:    "agent",
						Description: func() string { if zh { return "空白协作 Agent 节点" }; return "Blank collaborative AI Agent node" }(),
						Outputs:     []string{"done", "failed"},
						Sandbox:     app.DAGNodeSandbox{Mode: "worktree", Mounts: []app.DAGNodeMount{{Path: ".", Access: "rw"}}},
						Runner:      app.DAGNodeRunner{Kind: "agent", Runtime: "claude"},
					},
					{
						Name:        func() string { if zh { return "Shell 脚本节点" }; return "Shell Script Node" }(),
						Category:    "exec",
						Description: func() string { if zh { return "确定性命令 / 构建测试节点" }; return "Deterministic shell command node" }(),
						Outputs:     []string{"passed", "failed"},
						Sandbox:     app.DAGNodeSandbox{Mode: "host", Mounts: []app.DAGNodeMount{{Path: ".", Access: "rw"}}},
						Runner:      app.DAGNodeRunner{Kind: "exec", Runtime: "shell"},
					},
					{
						Name:        func() string { if zh { return "人工审批门禁" }; return "Human Approval Gate" }(),
						Category:    "gate",
						Description: func() string { if zh { return "挂起等待人工确认放行" }; return "Pause workflow for human decision" }(),
						Outputs:     []string{"approved", "rejected"},
						Sandbox:     app.DAGNodeSandbox{Mode: "readonly", Mounts: []app.DAGNodeMount{{Path: ".", Access: "ro"}}},
						Runner:      app.DAGNodeRunner{Kind: "human", Runtime: "human"},
					},
					{
						Name:        func() string { if zh { return "Mu 门禁路由" }; return "Mu Gate Router" }(),
						Category:    "judge",
						Description: func() string { if zh { return "根据上游证据执行分支路由" }; return "Route downstream branches from evidence" }(),
						Outputs:     []string{"accepted", "retry", "human"},
						Sandbox:     app.DAGNodeSandbox{Mode: "blackboard"},
						Runner:      app.DAGNodeRunner{Kind: "jev", Runtime: "mude-1.0"},
					},
				}
				renderPalItem := func(key string, np app.DAGNodePlugin) {
					vis := resolveDAGKindVisual(np.Category, p)
					row := ui.ButtonBase(c.Key(key)).Label(np.Name).
						FillWidth().Padding(7, 8).Gap(8).Radius(8).AlignItems(ui.Center).Justify(ui.Start).
						Cursor(ui.CursorPointer).Transition(uiMotionTransition(p, reduceMotion))
					if row.Hovered() {
						row.Background(p.SurfaceHover)
					}
					row.Children(func() {
						ui.Box(c).Size(24, 24).Radius(6.5).Center().Shrink(0).
							Background(vis.color.Alpha(0.14)).Border(1, vis.color.Alpha(0.32)).Children(func() {
							ui.Icon(c, vis.icon).FontSize(12.5).TextColor(vis.color)
						})
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							ui.Row(c).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
								ui.Text(c, np.Name).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								ui.Row(c).Height(16).Padding(0, 5).Radius(4.5).Center().Shrink(0).
									Background(vis.color.Alpha(0.14)).Children(func() {
									ui.Text(c, vis.label).FontSize(9.5).FontWeight(640).TextColor(vis.color).SingleLine()
								})
							})
							if np.Description != "" {
								ui.Text(c, np.Description).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							}
						})
					}).OnClick(func() {
						s.addDAGNodeFromPlugin(np)
					})
				}
				ui.Scroll(c.Key("dag-add-node-scroll")).MaxHeight(340).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).Children(func() {
					ui.Column(c).FillWidth().Gap(2).Children(func() {
						for idx, prim := range primitives {
							renderPalItem(fmt.Sprintf("dag-pal-prim-%d", idx), prim)
						}
						if len(d.plugins) > 0 {
							ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
							hdr := "Saved Node Plugins"
							if zh {
								hdr = "已保存节点插件"
							}
							ui.Text(c, hdr).FontSize(10.5).FontWeight(620).TextColor(p.TextSubtle).Padding(2, 8, 2, 8)
							for _, plug := range d.plugins {
								renderPalItem("dag-pal-"+plug.ID, plug)
							}
						}
					})
				})
				ui.Box(c).FillWidth().Height(1).Margin(3, 6).Background(p.BorderSubtle)
				newPlugLbl := "+ Create custom node plugin →"
				if zh {
					newPlugLbl = "+ 去节点编辑器新建插件 →"
				}
				jumpRow := ui.ButtonBase(c.Key("dag-pal-new-plugin")).Label(newPlugLbl).
					FillWidth().Padding(7, 8).Gap(6).Radius(8).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
				if jumpRow.Hovered() {
					jumpRow.Background(p.AccentSurface)
				}
				jumpRow.Children(func() {
					ui.Icon(c, kubai.Blocks()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
					ui.Text(c, newPlugLbl).FontSize(11.5).FontWeight(600).TextColor(p.Accent).SingleLine()
				}).OnClick(func() {
					d.addMenuOpen = false
					s.workbench.dagSubTab = 1
				})
			})
		})

		// Workflow authoring controls (shown cleanly once a workflow is open or has nodes)
		if editVis {
			editGrp := ui.Row(c.Key("dag-float-edit-grp")).Gap(5).AlignItems(ui.Center).Shrink(1).MinWidth(0).IgnoreInput(!hasActiveWorkflow)
			if editProg < 0.999 {
				sc := 0.96 + 0.04*editProg
				editGrp.Scale(sc, sc).Opacity(editProg)
			}
			editGrp.Children(func() {
				if canvasW >= 520 {
					nameW := float32(148)
					if canvasW < 640 {
						nameW = 104
					}
					nameBox := ui.Row(c).Width(nameW).Height(25).Padding(0, 8).AlignItems(ui.Center).Shrink(1).MinWidth(76)
					styleGlassField(nameBox, p, false)
					namePH := "Workflow name"
					if zh {
						namePH = "工作流名称"
					}
					nameBox.Children(func() {
						in := glassTextInput(c.Key("dag-wf-name-input"), p, &d.workflow.Name).
							Placeholder(namePH).PlaceholderColor(p.TextSubtle).
							Label(namePH).Grow(1).MinWidth(0).FontSize(11.5).FontWeight(600).TextColor(p.Text).FocusRing(false)
						if in.Changed() {
							d.dirty = true
						}
						in.OnSubmit(func() { s.saveDAGWorkflow(true) })
					})
				}

				// Auto-Layout Button
				layoutLbl := "Auto Layout"
				if zh {
					layoutLbl = "自动排版"
				}
				s.ghGhostIconBtn(c, p, "dag-auto-layout", layoutLbl, kubai.WandSparkles(), false, false).
					OnClick(s.autoLayoutDAGWorkflow)

				// Duplicate / Delete actions
				if canvasW >= 580 {
					dupLbl := "Duplicate workflow"
					if zh {
						dupLbl = "另存为副本"
					}
					s.ghGhostIconBtn(c, p, "dag-dup-tpl", dupLbl, kubai.Copy(), false, false).
						OnClick(s.duplicateDAGWorkflow)
				}
				delLbl := "Delete current workflow"
				if zh {
					delLbl = "删除当前工作流"
				}
				s.ghGhostIconBtn(c, p, "dag-del-tpl", delLbl, kubai.Trash2(), false, false).
					OnClick(s.deleteOrResetDAGWorkflow)

				ui.Box(c).Width(1).Height(16).Background(p.BorderSubtle).Shrink(0)

				// Save button with live dirty dot
				saveLbl := "Save"
				if zh {
					saveLbl = "保存"
				}
				saveBtn := ui.ButtonBase(c.Key("dag-save-tpl")).Label(saveLbl).
					Height(25).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(uiMotionTransition(p, reduceMotion))
				if d.dirty {
					saveBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
				} else {
					saveBtn.Background(p.Surface).Border(1, p.BorderSubtle)
					if saveBtn.Hovered() {
						saveBtn.Background(p.SurfaceHover).BorderColor(p.Border)
					}
				}
				saveFg := p.Text
				if d.dirty {
					saveFg = p.Accent
				}
				saveBtn.Children(func() {
					if d.dirty {
						ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Accent).Shrink(0)
					} else {
						ui.Icon(c, kubai.Save()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
					}
					ui.Text(c, saveLbl).FontSize(11.5).FontWeight(590).TextColor(saveFg).SingleLine()
				}).OnClick(func() { s.saveDAGWorkflow(true) })
			})
		}

		_ = reduceMotion
		_ = bypass
	})
}

func (s *desktop) renderDAGFloatingBottomControls(c *ui.Context, p palette, zh, reduceMotion bool) {
	d := &s.workbench.dag
	canvasW := d.lastCanvasRect.W
	if canvasW <= 50 {
		canvasW = s.dagStageWidth(c)
	}
	bar := ui.Row(c.Key("dag-float-bottom-bar")).Absolute().Left(14).Bottom(14).ZIndex(10).
		Height(34).MaxWidth(max(float32(180), canvasW-28)).Padding(0, 7).Gap(4).Radius(10).AlignItems(ui.Center).Clip().
		Background(p.PanelOpaque).Border(1, p.Border).Shadow(0, 8, 22, 0, p.Shadow.Alpha(0.20))
	bar.Children(func() {
		fitTip := "Fit to canvas (⌘0)"
		lockTip := "Lock canvas dragging"
		if zh {
			fitTip = "自动居中适应画布"
			if d.locked {
				lockTip = "已锁定拖拽（点击解锁）"
			} else {
				lockTip = "允许拖拽（点击锁定）"
			}
		}
		motionTr := uiMotionTransition(p, reduceMotion)
		s.ghGhostIconBtn(c, p, "dag-ctrl-fit", fitTip, kubai.LocateFixed(), false, false).
			OnClick(func() { s.triggerFitAndCenterDAGCanvas(d.lastCanvasRect) })

		lockIcon := kubai.Unlock()
		if d.locked {
			lockIcon = kubai.Lock()
		}
		s.ghGhostIconBtn(c, p, "dag-ctrl-lock", lockTip, lockIcon, d.locked, false).
			OnClick(func() { d.locked = !d.locked })

		ui.Box(c).Width(1).Height(15).Background(p.BorderSubtle).Shrink(0)

		zOutTip, zInTip := "Zoom out", "Zoom in"
		if zh {
			zOutTip = "缩小"
			zInTip = "放大"
		}
		cx := d.lastCanvasRect.W * 0.5
		cy := d.lastCanvasRect.H * 0.5
		s.ghGhostIconBtn(c, p, "dag-ctrl-zoom-out", zOutTip, kubai.ZoomOut(), false, false).
			OnClick(func() { s.triggerZoomDAGCanvasAt(d.scale/1.15, cx, cy) })

		pctLbl := fmt.Sprintf("%d%%", int(math.Round(float64(d.scale*100))))
		pctBtn := ui.ButtonBase(c.Key("dag-ctrl-zoom-pct")).Label("Reset zoom to 100%").
			Height(24).MinWidth(42).Padding(0, 5).Radius(6).Center().Cursor(ui.CursorPointer).Transition(motionTr)
		if pctBtn.Hovered() {
			pctBtn.Background(p.SurfaceHover)
		}
		pctBtn.Children(func() {
			ui.Text(c, pctLbl).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).FontWeight(580).TextColor(p.TextMuted).SingleLine()
		}).OnClick(func() {
			s.triggerZoomDAGCanvasAt(1.0, cx, cy)
		})

		s.ghGhostIconBtn(c, p, "dag-ctrl-zoom-in", zInTip, kubai.ZoomIn(), false, false).
			OnClick(func() { s.triggerZoomDAGCanvasAt(d.scale*1.15, cx, cy) })

		if canvasW >= 460 {
			ui.Box(c).Width(1).Height(15).Background(p.BorderSubtle).Shrink(0)

			stat := fmt.Sprintf("%d nodes · %d edges", len(d.workflow.Nodes), len(d.workflow.Edges))
			if zh {
				stat = fmt.Sprintf("%d 节点 · %d 连线", len(d.workflow.Nodes), len(d.workflow.Edges))
			}
			ui.Text(c, stat).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).Padding(0, 5).SingleLine()
		}
		_ = reduceMotion
	})
}

// ══════════════════════════════════════════════════════════════════════════════
// PURE NATIVE GPU VECTOR DAG CANVAS (Painter + Pointer/Wheel/Wire State Machine)
// ══════════════════════════════════════════════════════════════════════════════

func (s *desktop) dagMinimapRect(canvasW, canvasH float32) ui.Rect {
	return ui.Rect{
		X: canvasW - dagMinimapW - dagMinimapPad,
		Y: canvasH - dagMinimapH - dagMinimapPad,
		W: dagMinimapW,
		H: dagMinimapH,
	}
}

func (s *desktop) dagGraphWorldBounds() (minX, minY, maxX, maxY float32, ok bool) {
	d := &s.workbench.dag
	if len(d.workflow.Nodes) == 0 {
		return 0, 0, 1000, 600, false
	}
	minX, minY = float32(1e9), float32(1e9)
	maxX, maxY = float32(-1e9), float32(-1e9)
	for _, n := range d.workflow.Nodes {
		nh := dagNodeHeight(n)
		if n.X < minX {
			minX = n.X
		}
		if n.Y < minY {
			minY = n.Y
		}
		if n.X+dagNodeW > maxX {
			maxX = n.X + dagNodeW
		}
		if n.Y+nh > maxY {
			maxY = n.Y + nh
		}
	}
	if masterR, _, hasMaster := s.dagMasterCardSpec(); hasMaster {
		if masterR.X < minX {
			minX = masterR.X
		}
		if masterR.Y < minY {
			minY = masterR.Y
		}
		if masterR.X+masterR.W > maxX {
			maxX = masterR.X + masterR.W
		}
		if masterR.Y+masterR.H > maxY {
			maxY = masterR.Y + masterR.H
		}
	}
	return minX - 80, minY - 80, maxX + 80, maxY + 80, true
}

func (s *desktop) hitTestDAGCanvas(sx, sy float32) (kind string, nodeID string, portName string, edgeIdx int) {
	d := &s.workbench.dag
	sc := d.scale
	if sc <= 0 {
		sc = 1
	}
	wx := (sx - d.panX) / sc
	wy := (sy - d.panY) / sc

	// 1. Minimap hit-test (in local canvas screen space).
	if d.lastCanvasRect.W > 360 && d.lastCanvasRect.H > 220 {
		mm := s.dagMinimapRect(d.lastCanvasRect.W, d.lastCanvasRect.H)
		if sx >= mm.X && sx <= mm.X+mm.W && sy >= mm.Y && sy <= mm.Y+mm.H {
			return "minimap", "", "", -1
		}
	}

	// 2. Output & Input ports (topmost order — reverse slice order).
	hitR2 := (dagPortHitR / max(sc, 0.5))
	hitR2 *= hitR2
	for i := len(d.workflow.Nodes) - 1; i >= 0; i-- {
		n := d.workflow.Nodes[i]
		for _, outPort := range dagNodeOutputs(n) {
			px, py := dagOutputPortPos(n, outPort)
			dx, dy := wx-px, wy-py
			if dx*dx+dy*dy <= hitR2 {
				return "out_port", n.ID, outPort, -1
			}
		}
		ix, iy := dagInputPortPos(n)
		dx, dy := wx-ix, wy-iy
		if dx*dx+dy*dy <= hitR2 {
			return "in_port", n.ID, "in", -1
		}
	}

	// 3. Node card bodies (reverse slice order so top-painted node wins).
	for i := len(d.workflow.Nodes) - 1; i >= 0; i-- {
		n := d.workflow.Nodes[i]
		nh := dagNodeHeight(n)
		if wx >= n.X && wx <= n.X+dagNodeW && wy >= n.Y && wy <= n.Y+nh {
			return "node", n.ID, "", -1
		}
	}
	if masterR, _, hasMaster := s.dagMasterCardSpec(); hasMaster {
		if wx >= masterR.X && wx <= masterR.X+masterR.W && wy >= masterR.Y && wy <= masterR.Y+masterR.H {
			return "node", dagMasterNodeID, "", -1
		}
	}

	// 4. Edges (routed polylines, bundle stubs and label pills).
	edgeThresh := clampF32(11.0/max(sc, 0.5), 8, 20)
	bestEdge := hitTestDAGEdgeRoutes(d.routeCache.get(d.workflow.Nodes, d.workflow.Edges), wx, wy, edgeThresh)
	if bestEdge >= 0 {
		return "edge", "", "", bestEdge
	}
	return "bg", "", "", -1
}

func (s *desktop) panToMinimapPoint(sx, sy float32) {
	d := &s.workbench.dag
	mm := s.dagMinimapRect(d.lastCanvasRect.W, d.lastCanvasRect.H)
	minX, minY, maxX, maxY, ok := s.dagGraphWorldBounds()
	if !ok || mm.W <= 8 || mm.H <= 8 {
		return
	}
	gw := max(float32(1), maxX-minX)
	gh := max(float32(1), maxY-minY)
	pad := float32(8)
	ms := min((mm.W-pad*2)/gw, (mm.H-pad*2)/gh)
	ox := mm.X + (mm.W-gw*ms)*0.5
	oy := mm.Y + (mm.H-gh*ms)*0.5
	wx := minX + (sx-ox)/ms
	wy := minY + (sy-oy)/ms
	d.camAnim = dagCameraAnim{}
	d.panX = d.lastCanvasRect.W*0.5 - wx*d.scale
	d.panY = d.lastCanvasRect.H*0.5 - wy*d.scale
}

func (s *desktop) stepDAGCanvasAnims(c *ui.Context, p palette) (layoutProg, masterProg float32) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	bypass := reduceMotion || s.themeWave.active || p.Transition.Duration < 0
	now := c.Now()

	// 1. 200ms discrete camera fit/zoom/focus animation (never 0-frame jump).
	if d.camAnim.pending || d.camAnim.active {
		if bypass {
			d.panX = d.camAnim.toPanX
			d.panY = d.camAnim.toPanY
			d.scale = d.camAnim.toScale
			d.camAnim = dagCameraAnim{}
		} else if d.camAnim.pending {
			d.camAnim.pending = false
			d.camAnim.active = true
			d.camAnim.startedAt = now
			d.panX = d.camAnim.fromPanX
			d.panY = d.camAnim.fromPanY
			d.scale = d.camAnim.fromScale
			c.AnimationFrame()
		} else {
			elapsed := now.Sub(d.camAnim.startedAt)
			if elapsed >= uiMotionDur {
				d.panX = d.camAnim.toPanX
				d.panY = d.camAnim.toPanY
				d.scale = d.camAnim.toScale
				d.camAnim = dagCameraAnim{}
			} else {
				t := clamp01(float32(elapsed) / float32(uiMotionDur))
				inv := 1 - t
				eased := 1 - inv*inv*inv
				d.panX = d.camAnim.fromPanX + (d.camAnim.toPanX-d.camAnim.fromPanX)*eased
				d.panY = d.camAnim.fromPanY + (d.camAnim.toPanY-d.camAnim.fromPanY)*eased
				d.scale = d.camAnim.fromScale + (d.camAnim.toScale-d.camAnim.fromScale)*eased
				c.AnimationFrame()
			}
		}
	}

	// 2. 200ms auto-layout node coordinate glide.
	layoutProg = 1
	if d.layoutAnim.pending || d.layoutAnim.active {
		if bypass || d.gesture == dagGestureNodeDrag {
			d.layoutAnim = dagLayoutAnim{}
		} else if d.layoutAnim.pending {
			d.layoutAnim.pending = false
			d.layoutAnim.active = true
			d.layoutAnim.startedAt = now
			layoutProg = 0
			c.AnimationFrame()
		} else {
			elapsed := now.Sub(d.layoutAnim.startedAt)
			if elapsed >= uiMotionDur {
				d.layoutAnim = dagLayoutAnim{}
				layoutProg = 1
			} else {
				t := clamp01(float32(elapsed) / float32(uiMotionDur))
				inv := 1 - t
				layoutProg = 1 - inv*inv*inv
				c.AnimationFrame()
			}
		}
	}

	// 3. 200ms Master Controller card entrance on live run attach.
	_, _, hasMaster := s.dagMasterCardSpec()
	masterProg, _ = d.masterCardAnim.eval(c, hasMaster, uiMotionDur, reduceMotion, s.themeWave.active || p.Transition.Duration < 0)

	// 4. 200 ms glow in/out of running nodes (the slow pulse is painted).
	s.stepDAGRunGlow(c, reduceMotion, s.themeWave.active || p.Transition.Duration < 0)
	return layoutProg, masterProg
}

// stepDAGRunGlow eases each node's running glow in and out over uiMotionDur. It
// only asks for frames while a glow changes; nodes that never ran hold no state.
func (s *desktop) stepDAGRunGlow(c *ui.Context, reduceMotion, bypass bool) {
	d := &s.workbench.dag
	seen := make(map[string]bool, len(d.runGlow))
	pulse := false
	for _, n := range d.workflow.Nodes {
		running := dagNodeRunning(d.activeRun, n.ID)
		a := d.runGlow[n.ID]
		if a == nil {
			if !running {
				continue
			}
			if d.runGlow == nil {
				d.runGlow = map[string]*presenceAnim{}
			}
			a = &presenceAnim{}
			d.runGlow[n.ID] = a
		}
		seen[n.ID] = true
		a.eval(c, running, uiMotionDur, reduceMotion, bypass)
		pulse = pulse || running
	}
	for id, a := range d.runGlow {
		if !seen[id] || (!a.wantOpen && !a.active) {
			delete(d.runGlow, id)
		}
	}
	d.runGlowPulse = pulse && !reduceMotion
}

// runGlowAmount is how far node id's running glow has faded in (0..1).
func (d *dagStudioUIState) runGlowAmount(id string) float32 {
	if a := d.runGlow[id]; a != nil {
		return clamp01(a.current)
	}
	return 0
}

func (s *desktop) renderNativeDAGCanvas(c *ui.Context, p palette, zh bool) {
	d := &s.workbench.dag
	canvas := ui.Box(c.Key("dag-native-canvas")).Absolute().Left(0).Top(0).Right(0).Bottom(0).Focusable()
	rNow := canvas.Bounds()
	if rNow.W > 60 && rNow.H > 60 {
		d.lastCanvasRect = rNow
		if d.needsFit {
			s.fitAndCenterDAGCanvas(rNow)
		}
	}
	layoutProg, masterProg := s.stepDAGCanvasAnims(c, p)

	// Cursor feedback based on active gesture & hover target.
	switch {
	case d.gesture == dagGesturePan:
		canvas.Cursor(ui.CursorGrabbing)
	case d.gesture == dagGestureConnect || d.hoveredOutNodeID != "":
		canvas.Cursor(ui.CursorCrosshair)
	case d.gesture == dagGestureNodeDrag:
		canvas.Cursor(ui.CursorGrabbing)
	case d.hoveredNodeID != "" || d.hoveredEdgeIdx >= 0:
		if d.locked {
			canvas.Cursor(ui.CursorPointer)
		} else {
			canvas.Cursor(ui.CursorGrab)
		}
	case !d.locked:
		canvas.Cursor(ui.CursorGrab)
	default:
		canvas.Cursor(ui.CursorDefault)
	}

	// Unified GPU Canvas Pointer, Wheel & Pinch Input Handler
	canvas.HandleInput(func(ev ui.InputEvent) bool {
		switch ev.Kind {
		case ui.InputScroll:
			if d.locked {
				return true
			}
			factor := float32(math.Exp(float64(-ev.DY * 0.0018)))
			s.zoomDAGCanvasAt(d.scale*factor, ev.X, ev.Y)
			return true

		case ui.InputZoom:
			if d.locked {
				return true
			}
			s.zoomDAGCanvasAt(d.scale*ev.Scale, ev.X, ev.Y)
			return true

		case ui.InputPointerDown:
			d.addMenuOpen = false
			d.inspRunnerMenuOpen = false
			d.ctxMenuOpen = false
			d.hasGuideX = false
			d.hasGuideY = false

			// Right mouse button opens context menu for node / edge / canvas.
			if ev.Button == 1 {
				hitKind, hitNode, _, hitEdge := s.hitTestDAGCanvas(ev.X, ev.Y)
				d.ctxMenuX = ev.X
				d.ctxMenuY = ev.Y
				d.ctxMenuHitKind = hitKind
				d.ctxMenuNodeID = hitNode
				d.ctxMenuEdgeIdx = hitEdge
				d.ctxMenuGen++
				d.ctxMenuOpen = true
				switch hitKind {
				case "node", "in_port", "out_port":
					d.selectedNodeID = hitNode
					d.selectedEdgeIdx = -1
					d.hoveredNodeID = hitNode
					d.launchMsg = ""
				case "edge":
					d.selectedNodeID = ""
					d.selectedEdgeIdx = hitEdge
					d.launchMsg = ""
				}
				return true
			}

			// Middle mouse button always pans.
			if ev.Button == 2 && !d.locked {
				d.gesture = dagGesturePan
				d.dragStartX, d.dragStartY = ev.X, ev.Y
				d.dragOrigPanX, d.dragOrigPanY = d.panX, d.panY
				return true
			}
			if ev.Button != 0 {
				return false
			}

			hitKind, hitNode, hitPort, hitEdge := s.hitTestDAGCanvas(ev.X, ev.Y)
			switch hitKind {
			case "minimap":
				d.gesture = dagGestureMinimap
				s.panToMinimapPoint(ev.X, ev.Y)
				return true

			case "out_port":
				if !d.locked {
					d.gesture = dagGestureConnect
					d.connectFromNodeID = hitNode
					d.connectFromPort = hitPort
					d.connectCurX = (ev.X - d.panX) / d.scale
					d.connectCurY = (ev.Y - d.panY) / d.scale
					d.connectSnapNodeID = ""
					return true
				}
				d.selectedNodeID = hitNode
				d.selectedEdgeIdx = -1
				return true

			case "node", "in_port":
				d.selectedNodeID = hitNode
				d.selectedEdgeIdx = -1
				d.launchMsg = ""
				if hitNode == dagMasterNodeID {
					if ev.Clicks >= 2 && d.activeRun != nil && d.activeRun.Caller != nil && strings.TrimSpace(d.activeRun.Caller.ThreadID) != "" {
						d.gesture = dagGestureNone
						s.openDAGNodeThread(d.activeRun.Caller.ThreadID, d.activeRun.Run.ProjectID)
					}
					return true
				}
				if ev.Clicks >= 2 && d.activeRun != nil {
					d.gesture = dagGestureNone
					s.openDAGNodeByCurrentMode(d.activeRun.Run.ID, hitNode)
					return true
				}
				if !d.locked {
					for _, n := range d.workflow.Nodes {
						if n.ID == hitNode {
							d.gesture = dagGestureNodeDrag
							d.dragNodeID = hitNode
							d.dragStartX, d.dragStartY = ev.X, ev.Y
							d.dragOrigNodeX, d.dragOrigNodeY = n.X, n.Y
							d.dragMoved = false
							break
						}
					}
				}
				return true

			case "edge":
				d.selectedNodeID = ""
				d.selectedEdgeIdx = hitEdge
				d.launchMsg = ""
				return true

			default:
				d.selectedNodeID = ""
				d.selectedEdgeIdx = -1
				d.launchMsg = ""
				if !d.locked {
					d.gesture = dagGesturePan
					d.dragStartX, d.dragStartY = ev.X, ev.Y
					d.dragOrigPanX, d.dragOrigPanY = d.panX, d.panY
				}
				return true
			}

		case ui.InputPointerMove:
			switch d.gesture {
			case dagGestureMinimap:
				s.panToMinimapPoint(ev.X, ev.Y)
				return true

			case dagGesturePan:
				d.camAnim = dagCameraAnim{}
				d.panX = d.dragOrigPanX + (ev.X - d.dragStartX)
				d.panY = d.dragOrigPanY + (ev.Y - d.dragStartY)
				return true

			case dagGestureNodeDrag:
				d.layoutAnim = dagLayoutAnim{}
				dx := (ev.X - d.dragStartX) / d.scale
				dy := (ev.Y - d.dragStartY) / d.scale
				if dx*dx+dy*dy > 4 {
					d.dragMoved = true
				}
				nx := float32(math.Round(float64(d.dragOrigNodeX + dx)))
				ny := float32(math.Round(float64(d.dragOrigNodeY + dy)))

				// Subtle 7px alignment snap to sibling nodes' X / Y edges.
				d.hasGuideX = false
				d.hasGuideY = false
				const snapTol float32 = 7
				for _, other := range d.workflow.Nodes {
					if other.ID == d.dragNodeID {
						continue
					}
					if !d.hasGuideX && absF32(nx-other.X) <= snapTol {
						nx = other.X
						d.hasGuideX = true
						d.guideX = other.X
					}
					if !d.hasGuideY && absF32(ny-other.Y) <= snapTol {
						ny = other.Y
						d.hasGuideY = true
						d.guideY = other.Y
					}
				}
				for i := range d.workflow.Nodes {
					if d.workflow.Nodes[i].ID == d.dragNodeID {
						d.workflow.Nodes[i].X = nx
						d.workflow.Nodes[i].Y = ny
						break
					}
				}
				return true

			case dagGestureConnect:
				wx := (ev.X - d.panX) / d.scale
				wy := (ev.Y - d.panY) / d.scale
				d.connectCurX = wx
				d.connectCurY = wy
				d.connectSnapNodeID = ""
				// Snap magnetically to any other node's input port or card body.
				bestD2 := float32(34 * 34)
				for _, n := range d.workflow.Nodes {
					if n.ID == d.connectFromNodeID {
						continue
					}
					ix, iy := dagInputPortPos(n)
					ddx, ddy := wx-ix, wy-iy
					if d2 := ddx*ddx + ddy*ddy; d2 < bestD2 {
						bestD2 = d2
						d.connectSnapNodeID = n.ID
					} else if wx >= n.X && wx <= n.X+dagNodeW && wy >= n.Y && wy <= n.Y+dagNodeHeight(n) {
						d.connectSnapNodeID = n.ID
					}
				}
				return true

			default:
				// Idle hover tracking for crisp hover borders & port cursor feedback.
				hitKind, hitNode, hitPort, hitEdge := s.hitTestDAGCanvas(ev.X, ev.Y)
				d.hoveredNodeID = ""
				d.hoveredEdgeIdx = -1
				d.hoveredOutNodeID = ""
				d.hoveredOutPort = ""
				d.hoveredInNodeID = ""
				switch hitKind {
				case "out_port":
					d.hoveredOutNodeID = hitNode
					d.hoveredOutPort = hitPort
					d.hoveredNodeID = hitNode
				case "in_port":
					d.hoveredInNodeID = hitNode
					d.hoveredNodeID = hitNode
				case "node":
					d.hoveredNodeID = hitNode
				case "edge":
					d.hoveredEdgeIdx = hitEdge
				}
				return false
			}

		case ui.InputPointerUp:
			if ev.Button == 1 {
				return true
			}
			g := d.gesture
			d.gesture = dagGestureNone
			d.hasGuideX = false
			d.hasGuideY = false
			if ev.Canceled {
				return true
			}
			switch g {
			case dagGestureNodeDrag:
				if d.dragMoved {
					d.dirty = true
					s.saveDAGWorkflow(false)
				}
				return true

			case dagGestureConnect:
				targetID := d.connectSnapNodeID
				if targetID != "" && targetID != d.connectFromNodeID {
					// Deduplicate exact same (from, fromPort, to) edge.
					existsIdx := -1
					for idx, e := range d.workflow.Edges {
						if e.From == d.connectFromNodeID && e.FromPort == d.connectFromPort && e.To == targetID {
							existsIdx = idx
							break
						}
					}
					if existsIdx >= 0 {
						d.selectedNodeID = ""
						d.selectedEdgeIdx = existsIdx
					} else {
						d.workflow.Edges = append(d.workflow.Edges, app.DAGEdge{
							From:     d.connectFromNodeID,
							FromPort: d.connectFromPort,
							To:       targetID,
							Label:    d.connectFromPort,
						})
						newIdx := len(d.workflow.Edges) - 1
						d.selectedNodeID = ""
						d.selectedEdgeIdx = newIdx
						d.dirty = true
						verrs := s.validateDAGWorkflowLocal()
						hasCycle := false
						for _, ve := range verrs {
							if ve.Code == "cycle_detected" {
								hasCycle = true
								break
							}
						}
						if hasCycle {
							d.validationErrs = verrs
							d.cyclePromptEdgeIdx = newIdx
							if s.isZH() {
								s.pushErrorToast("检测到成环连线，请将其标注为「回环边」")
							} else {
								s.pushErrorToast("Cycle detected: mark this edge as a Back-Edge")
							}
						} else {
							d.cyclePromptEdgeIdx = -1
							s.saveDAGWorkflow(false)
						}
					}
				}
				d.connectFromNodeID = ""
				d.connectFromPort = ""
				d.connectSnapNodeID = ""
				return true
			}
		}
		return false
	})

	// ── Pure Native GPU Vector Painting Pass ──
	canvas.Draw(func(pt *ui.Painter, r ui.Rect) {
		if r.W <= 2 || r.H <= 2 {
			return
		}
		pt.Clip(r, 0, func() {
			s.paintDAGCanvasBackdropAndGrid(pt, r, p)
			s.paintDAGWorldLayer(pt, r, p, layoutProg, masterProg)
			if r.W > 360 && r.H > 220 && len(d.workflow.Nodes) > 0 {
				s.paintDAGMinimap(pt, r, p)
			}
		})
	})
	_ = zh
}

func (s *desktop) paintDAGCanvasBackdropAndGrid(pt *ui.Painter, r ui.Rect, p palette) {
	d := &s.workbench.dag
	// Rich, theme-native studio backdrop (opaque deep cosmic dark or crisp luminous light)
	// without mixing translucent white Surface RGB channels into dark mode.
	var bgTop, bgBot ui.Color
	if p.Dark {
		bgTop = p.Canvas
		bgBot = p.Bg2
		if bgBot.A == 0 {
			bgBot = p.Canvas
		}
	} else {
		bgTop = p.Canvas.Mix(ui.Hex("#FFFFFF"), 0.55)
		bgBot = p.Bg2.Mix(ui.Hex("#FFFFFF"), 0.45)
	}
	pt.FillGradient(r, ui.LinearGradient{
		Angle: 145,
		Stops: []ui.GradientStop{
			{Color: bgTop, At: 0},
			{Color: bgBot, At: 1},
		},
	}, 0)

	// Adaptive infinite dot grid in screen DIPs.
	sc := d.scale
	if sc <= 0 {
		sc = 1
	}
	step := 24 * sc
	for step < 16 {
		step *= 2
	}
	for step > 48 {
		step *= 0.5
	}
	offX := float32(math.Mod(float64(d.panX), float64(step)))
	if offX < 0 {
		offX += step
	}
	offY := float32(math.Mod(float64(d.panY), float64(step)))
	if offY < 0 {
		offY += step
	}

	dotCol := ui.RGBA(255, 255, 255, 0.085)
	majorCol := ui.RGBA(255, 255, 255, 0.165)
	if !p.Dark {
		dotCol = ui.RGBA(46, 42, 92, 0.14)
		majorCol = ui.RGBA(46, 42, 92, 0.25)
	}
	majorStep := step * 4
	mOffX := float32(math.Mod(float64(d.panX), float64(majorStep)))
	if mOffX < 0 {
		mOffX += majorStep
	}
	mOffY := float32(math.Mod(float64(d.panY), float64(majorStep)))
	if mOffY < 0 {
		mOffY += majorStep
	}

	dotSz := clampF32(1.4*sc, 1.1, 2.2)
	for y := r.Y + offY; y < r.Y+r.H; y += step {
		isMajorY := absF32(float32(math.Mod(float64(y-r.Y-mOffY+majorStep*4), float64(majorStep)))) < 1.5
		for x := r.X + offX; x < r.X+r.W; x += step {
			isMajorX := absF32(float32(math.Mod(float64(x-r.X-mOffX+majorStep*4), float64(majorStep)))) < 1.5
			if isMajorX && isMajorY {
				pt.Fill(ui.Rect{X: x - dotSz*0.65, Y: y - dotSz*0.65, W: dotSz * 1.3, H: dotSz * 1.3}, majorCol, dotSz)
			} else {
				pt.Fill(ui.Rect{X: x - dotSz*0.5, Y: y - dotSz*0.5, W: dotSz, H: dotSz}, dotCol, dotSz*0.5)
			}
		}
	}
}

func (s *desktop) paintDAGWorldLayer(pt *ui.Painter, r ui.Rect, p palette, layoutProg, masterProg float32) {
	d := &s.workbench.dag
	sc := d.scale
	if sc <= 0 {
		sc = 1
	}

	// MyGo Transform.Then applies t first, then next: scale first, then translate.
	worldTransform := ui.Scaling(sc, sc).Then(ui.Translation(r.X+d.panX, r.Y+d.panY))
	pt.Transform(worldTransform, 0, 0, func() {
		renderNodes := make([]app.DAGNode, len(d.workflow.Nodes))
		nodeByID := make(map[string]app.DAGNode, len(d.workflow.Nodes))
		for i, n := range d.workflow.Nodes {
			if layoutProg < 0.999 && d.layoutAnim.active {
				if from, okF := d.layoutAnim.from[n.ID]; okF {
					if to, okT := d.layoutAnim.to[n.ID]; okT {
						n.X = from.x + (to.x-from.x)*layoutProg
						n.Y = from.y + (to.y-from.y)*layoutProg
					}
				}
			}
			renderNodes[i] = n
			nodeByID[n.ID] = n
		}

		// 1. Alignment snap guide lines while dragging a node.
		if d.gesture == dagGestureNodeDrag {
			guideCol := p.Accent.Alpha(0.52)
			if d.hasGuideX {
				var gp ui.Path
				gp.MoveTo(d.guideX, -4000).LineTo(d.guideX, 6000)
				pt.StrokePath(gp.Dash(0, 6, 5), 1.2/sc, guideCol)
			}
			if d.hasGuideY {
				var gp ui.Path
				gp.MoveTo(-4000, d.guideY).LineTo(6000, d.guideY)
				pt.StrokePath(gp.Dash(0, 6, 5), 1.2/sc, guideCol)
			}
		}

		// 2. Bezier Edges + Directional Arrowheads + Midpoint Condition Pills
		masterR, masterRoots, hasMaster := s.dagMasterCardSpec()
		paintMaster := func(selected bool) {
			if masterProg < 0.999 {
				scM := 0.94 + 0.06*masterProg
				cx := masterR.X + masterR.W*0.5
				cy := masterR.Y + masterR.H*0.5
				tx := (1 - masterProg) * -14
				mt := ui.Scaling(scM, scM).Then(ui.Translation(tx, 0))
				pt.Transform(mt, cx, cy, func() {
					s.paintDAGMasterCard(pt, p, masterR, selected)
				})
				return
			}
			s.paintDAGMasterCard(pt, p, masterR, selected)
		}
		if hasMaster {
			masterCol := ui.Hex("#6366F1")
			if p.Dark {
				masterCol = ui.Hex("#A5B4FC")
			}
			if masterProg < 0.999 {
				masterCol = masterCol.Alpha(clamp01(masterProg))
			}
			dispatchLbl := "主控调度"
			if !s.isZH() {
				dispatchLbl = "dispatch"
			}
			mx1 := masterR.X + masterR.W + (1-masterProg)*-14
			my1 := masterR.Y + masterR.H*0.5
			for idx, rootID := range masterRoots {
				rootNode, okR := nodeByID[rootID]
				if !okR {
					continue
				}
				rx2, ry2 := dagInputPortPos(rootNode)
				lbl := ""
				if idx == 0 {
					lbl = dispatchLbl
				}
				s.paintDAGBezierEdge(pt, p, mx1, my1, rx2, ry2, lbl, masterCol, false, d.hoveredNodeID == dagMasterNodeID, true, false, false)
			}
		}

		// Obstacle-aware orthogonal routes; same source→target edges are bundled.
		for _, rt := range d.routeCache.get(renderNodes, d.workflow.Edges) {
			isSel, isHov, isInvalid := false, false, false
			for _, idx := range rt.EdgeIdxs {
				e := d.workflow.Edges[idx]
				isSel = isSel || idx == d.selectedEdgeIdx
				isHov = isHov || idx == d.hoveredEdgeIdx
				isInvalid = isInvalid || dagHasEdgeValidationErr(d.validationErrs, e.From, e.To)
			}
			srcVis := resolveDAGKindVisual(nodeByID[rt.From].Kind, p)
			s.paintDAGEdgeRoute(pt, p, rt, srcVis.color, isSel, isHov, isInvalid, s.dagRouteLive(pt, p, rt, nodeByID))
		}

		// 3. Live Interactive Wire-Creation Preview
		if d.gesture == dagGestureConnect && d.connectFromNodeID != "" {
			if src, ok := nodeByID[d.connectFromNodeID]; ok {
				x1, y1 := dagOutputPortPos(src, d.connectFromPort)
				x2, y2 := d.connectCurX, d.connectCurY
				if d.connectSnapNodeID != "" {
					if dst, okD := nodeByID[d.connectSnapNodeID]; okD {
						x2, y2 = dagInputPortPos(dst)
					}
				}
				s.paintDAGBezierEdge(pt, p, x1, y1, x2, y2, d.connectFromPort, p.Accent, true, false, true, false, false)
			}
		}

		// 4. GPU-Rendered DAG Node Cards (paint selected node last so its shadow & glow sit on top)
		if hasMaster && d.selectedNodeID != dagMasterNodeID {
			paintMaster(false)
		}
		for _, n := range renderNodes {
			if n.ID == d.selectedNodeID {
				continue
			}
			s.paintDAGNodeCard(pt, p, n, false)
		}
		if d.selectedNodeID == dagMasterNodeID && hasMaster {
			paintMaster(true)
		} else if d.selectedNodeID != "" {
			if sel, ok := nodeByID[d.selectedNodeID]; ok {
				s.paintDAGNodeCard(pt, p, sel, true)
			}
		}
	})
}

func (s *desktop) paintDAGBezierEdge(pt *ui.Painter, p palette, x1, y1, x2, y2 float32, label string, srcColor ui.Color, selected, hovered, preview, backEdge, invalid bool) {
	c1x, c1y, c2x, c2y := dagEdgeControlPoints(x1, y1, x2, y2)

	var path ui.Path
	path.MoveTo(x1, y1).CubeTo(c1x, c1y, c2x, c2y, x2, y2)

	strokeCol := p.BorderStrong.Mix(srcColor, 0.55)
	strokeW := float32(2.1)
	if preview {
		strokeCol = p.Accent
		strokeW = 2.4
	} else if invalid {
		strokeCol = p.Danger
		strokeW = 2.8
	} else if selected {
		strokeCol = p.Warning
		strokeW = 3.0
	} else if backEdge {
		strokeCol = p.Warning.Alpha(0.85)
		strokeW = 2.3
	} else if hovered {
		strokeCol = srcColor
		strokeW = 2.6
	}

	// Soft luminous halo for selected/hovered/preview/invalid edges.
	if selected || hovered || preview || invalid {
		var glow ui.Path
		glow.MoveTo(x1, y1).CubeTo(c1x, c1y, c2x, c2y, x2, y2)
		pt.StrokePath(glow.Cap(ui.RoundCap), strokeW+5.0, strokeCol.Alpha(0.18))
	}

	if preview {
		pt.StrokePath(path.Cap(ui.RoundCap).Dash(0, 7, 5), strokeW, strokeCol)
	} else if backEdge {
		pt.StrokePath(path.Cap(ui.RoundCap).Dash(0, 6, 4), strokeW, strokeCol)
	} else {
		pt.StrokePath(path.Cap(ui.RoundCap), strokeW, strokeCol)
	}

	// Crisp vector directional arrowhead aligned to end tangent.
	tx, ty := cubicBezierEndTangent(x1, y1, c1x, c1y, c2x, c2y, x2, y2)
	const arrowLen float32 = 9.0
	const arrowHalfW float32 = 4.2
	tipX, tipY := x2-tx*4.5, y2-ty*4.5
	baseX, baseY := tipX-tx*arrowLen, tipY-ty*arrowLen
	perpX, perpY := -ty, tx
	var arrow ui.Path
	arrow.MoveTo(tipX, tipY).
		LineTo(baseX+perpX*arrowHalfW, baseY+perpY*arrowHalfW).
		LineTo(baseX+tx*2.0, baseY+ty*2.0).
		LineTo(baseX-perpX*arrowHalfW, baseY-perpY*arrowHalfW).
		Close()
	pt.FillPath(&arrow, strokeCol)

	// Midpoint floating label pill
	label = strings.TrimSpace(label)
	if backEdge {
		if label == "" {
			label = "↻ loop"
		} else if !strings.HasPrefix(label, "↻") {
			label = "↻ " + label
		}
	}
	if label == "" {
		return
	}
	mx, my := cubicBezierPoint(x1, y1, c1x, c1y, c2x, c2y, x2, y2, 0.5)
	span := ui.Span{
		Text:   label,
		Font:   p.CodeFont,
		Size:   10,
		Weight: 580,
		Color:  p.TextMuted,
	}
	if selected {
		span.Color = p.Warning
	} else if hovered || preview {
		span.Color = strokeCol
	}
	tw, th := pt.MeasureText(160, span)
	pillW := clampF32(tw+18, 34, 168)
	pillH := max(float32(21), th+6)
	pillR := ui.Rect{X: mx - pillW*0.5, Y: my - pillH*0.5, W: pillW, H: pillH}
	pillBg := p.PanelOpaque
	if !p.Dark {
		pillBg = ui.Hex("#FFFFFF")
	}
	pillBd := p.BorderStrong
	if selected {
		pillBd = p.Warning.Alpha(0.75)
	} else if hovered || preview {
		pillBd = strokeCol.Alpha(0.65)
	}
	pt.Shadow(pillR, pillH*0.5, 0, 2, 7, 0, p.Shadow.Alpha(0.20))
	pt.Fill(pillR, pillBg, pillH*0.5)
	pt.Stroke(pillR, pillBd, pillH*0.5, 1)
	pt.Clip(pillR, pillH*0.5, func() {
		pt.RichText(pillR.X+(pillW-tw)*0.5, pillR.Y+(pillH-th)*0.5, pillW, span)
	})
}

func truncateRunes(s string, maxLen int) string {
	r := []rune(strings.TrimSpace(s))
	if len(r) <= maxLen {
		return string(r)
	}
	return string(r[:maxLen]) + "…"
}

func (s *desktop) paintDAGMasterCard(pt *ui.Painter, p palette, cardR ui.Rect, selected bool) {
	d := &s.workbench.dag
	snap := d.activeRun
	if snap == nil {
		return
	}
	zh := s.isZH()
	rtID, title, agentPill, modelEffort, channelLbl, threadID := dagCallerDisplayInfo(snap, zh)
	masterCol := ui.Hex("#6366F1")
	if p.Dark {
		masterCol = ui.Hex("#A5B4FC")
	}
	hovered := d.hoveredNodeID == dagMasterNodeID
	const cardRad float32 = 12

	if selected {
		pt.Shadow(cardR, cardRad, 0, 8, 26, 0, p.Shadow.Alpha(0.32))
		pt.Stroke(insetRect(cardR, -2.5), masterCol.Alpha(0.34), cardRad+2.5, 3.0)
	} else if hovered {
		pt.Shadow(cardR, cardRad, 0, 8, 22, 0, masterCol.Alpha(0.24))
	} else {
		pt.Shadow(cardR, cardRad, 0, 5, 16, 0, p.Shadow.Alpha(0.18))
	}

	cardBg := ui.Hex("#FFFFFF")
	if p.Dark {
		cardBg = p.PanelOpaque.Mix(ui.Hex("#26224A"), 0.28)
		if p.Mono {
			cardBg = p.PanelOpaque.Mix(ui.Hex("#2A2A30"), 0.35)
		}
	}
	pt.Fill(cardR, cardBg, cardRad)

	var logoSVG *ui.SVG
	if slug := aiBrandSlug(cliLogoID(rtID)); slug != "" {
		if svg, _ := brandSVG(slug, true); svg != nil {
			logoSVG = svg
		}
	}

	pt.Clip(cardR, cardRad, func() {
		hdrR := ui.Rect{X: cardR.X, Y: cardR.Y, W: cardR.W, H: dagNodeHeaderH}
		pt.FillGradient(hdrR, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: masterCol.Alpha(0.14), At: 0},
				{Color: masterCol.Alpha(0.03), At: 1},
			},
		}, 0)
		pt.Fill(ui.Rect{X: cardR.X, Y: cardR.Y, W: cardR.W, H: 2.5}, masterCol.Alpha(0.95), 0)
		pt.Fill(ui.Rect{X: cardR.X, Y: cardR.Y + dagNodeHeaderH, W: cardR.W, H: 1}, p.BorderSubtle, 0)

		icBox := ui.Rect{X: cardR.X + 10, Y: cardR.Y + 9, W: 22, H: 22}
		pt.Fill(icBox, masterCol.Alpha(0.18), 6)
		pt.Stroke(icBox, masterCol.Alpha(0.38), 6, 1)
		if logoSVG != nil {
			pt.Icon(logoSVG, insetRect(icBox, 4.5), masterCol)
		} else {
			pt.Icon(kubai.Cpu(), insetRect(icBox, 4.5), masterCol)
		}

		badgeText := "MASTER"
		if zh {
			badgeText = "主控"
		}
		badgeSpan := ui.Span{Text: badgeText, Size: 9.5, Weight: 680, Color: masterCol}
		bw, bh := pt.MeasureText(80, badgeSpan)
		badgeW := bw + 12
		badgeH := float32(18)
		badgeR := ui.Rect{X: cardR.X + cardR.W - badgeW - 10, Y: cardR.Y + 11, W: badgeW, H: badgeH}
		pt.Fill(badgeR, masterCol.Alpha(0.15), 9)
		pt.Stroke(badgeR, masterCol.Alpha(0.38), 9, 1)
		pt.RichText(badgeR.X+6, badgeR.Y+(badgeH-bh)*0.5, badgeW, badgeSpan)

		titleX := cardR.X + 38
		titleMaxW := max(float32(40), badgeR.X-titleX-8)
		titleSpan := ui.Span{Text: truncateRunes(title, 18), Font: p.UIFont, Size: 12.2, Weight: 660, Color: p.Text}
		_, th := pt.MeasureText(titleMaxW, titleSpan)
		pt.Clip(ui.Rect{X: titleX, Y: cardR.Y + 6, W: titleMaxW, H: 28}, 0, func() {
			pt.RichText(titleX, cardR.Y+2+(dagNodeHeaderH-th)*0.5, titleMaxW, titleSpan)
		})

		// Prominent Master Agent + Model + Effort Row
		rowY := cardR.Y + dagNodeHeaderH + 7
		curX := cardR.X + 12
		aSpan := ui.Span{Text: agentPill, Font: p.CodeFont, Size: 9.8, Weight: 660, Color: masterCol}
		aw, ah := pt.MeasureText(120, aSpan)
		apW := aw + 12
		if logoSVG != nil {
			apW += 13
		}
		aPill := ui.Rect{X: curX, Y: rowY, W: apW, H: 20}
		pt.Fill(aPill, masterCol.Alpha(0.13), 5.5)
		pt.Stroke(aPill, masterCol.Alpha(0.35), 5.5, 1)
		tx := aPill.X + 6
		if logoSVG != nil {
			pt.Icon(logoSVG, ui.Rect{X: aPill.X + 5, Y: aPill.Y + 4.5, W: 11, H: 11}, masterCol)
			tx += 13
		}
		pt.RichText(tx, aPill.Y+(20-ah)*0.5, aw+4, aSpan)
		curX += apW + 5

		if modelEffort != "" {
			availW := cardR.X + cardR.W - 12 - curX
			if availW > 36 {
				mSpan := ui.Span{Text: truncateRunes(modelEffort, int(max(10, availW/5.8))), Font: p.CodeFont, Size: 9.4, Weight: 600, Color: p.Text}
				mw, mh := pt.MeasureText(availW-8, mSpan)
				mW := min(availW, mw+11)
				mPill := ui.Rect{X: curX, Y: rowY, W: mW, H: 20}
				pt.Fill(mPill, p.Surface, 5.5)
				pt.Stroke(mPill, p.BorderSubtle, 5.5, 1)
				pt.Clip(mPill, 5.5, func() {
					pt.RichText(mPill.X+5.5, mPill.Y+(20-mh)*0.5, mW-7, mSpan)
				})
			}
		}

		// Goal snippet
		goalText := strings.TrimSpace(snap.Run.Goal)
		if goalText == "" {
			goalText = snap.Run.WorkflowName
		}
		if goalText != "" {
			descR := ui.Rect{X: cardR.X + 12, Y: cardR.Y + dagNodeHeaderH + 33, W: cardR.W - 24, H: 36}
			pt.Clip(descR, 0, func() {
				pt.RichText(descR.X, descR.Y, descR.W, ui.Span{
					Text:   truncateRunes(goalText, 46),
					Font:   p.UIFont,
					Size:   10.8,
					Weight: 430,
					Color:  p.TextMuted,
				})
			})
		}

		// Bottom strip: channel + click hint
		metaY := cardR.Y + cardR.H - 25
		chSpan := ui.Span{Text: channelLbl, Font: p.CodeFont, Size: 9.2, Weight: 580, Color: p.TextSubtle}
		cw, ch := pt.MeasureText(120, chSpan)
		chR := ui.Rect{X: cardR.X + 12, Y: metaY, W: cw + 10, H: 18}
		pt.Fill(chR, p.Surface, 5)
		pt.Stroke(chR, p.BorderSubtle, 5, 1)
		pt.RichText(chR.X+5, chR.Y+(18-ch)*0.5, cw+2, chSpan)

		if threadID != "" {
			hint := "Double-click chat"
			if zh {
				hint = "双击看主控对话 →"
			}
			hSpan := ui.Span{Text: hint, Font: p.UIFont, Size: 9.4, Weight: 560, Color: masterCol}
			hw, hh := pt.MeasureText(120, hSpan)
			pt.RichText(cardR.X+cardR.W-hw-12, metaY+(18-hh)*0.5, hw+2, hSpan)
		}
	})

	bdCol := masterCol.Alpha(0.75)
	bdW := float32(1.6)
	if selected {
		bdCol = masterCol
		bdW = 2.1
	}
	pt.Stroke(cardR, bdCol, cardRad, bdW)

	// Right-side dispatch port dot
	ox, oy := cardR.X+cardR.W, cardR.Y+cardR.H*0.5
	var oFill, oStroke ui.Path
	pt.FillPath(oFill.Circle(ox, oy, dagPortDrawR), masterCol)
	pt.StrokePath(oStroke.Circle(ox, oy, dagPortDrawR), 2.0, cardBg)
}

func (s *desktop) paintDAGNodeCard(pt *ui.Painter, p palette, n app.DAGNode, selected bool) {
	d := &s.workbench.dag
	vis := resolveDAGKindVisual(n.Kind, p)
	nh := dagNodeHeight(n)
	cardR := ui.Rect{X: n.X, Y: n.Y, W: dagNodeW, H: nh}
	hovered := d.hoveredNodeID == n.ID
	snapTarget := d.gesture == dagGestureConnect && d.connectSnapNodeID == n.ID
	const cardRad float32 = 12
	liveNS, hasLive := dagNodeRunState(d.activeRun, n.ID)
	liveCol, liveLabel := dagNodeStateVisual(liveNS.State, p)
	accentCol := vis.color
	if hasLive {
		accentCol = liveCol
	}

	// 1. Ambient Elevation Shadow + Selection Halo
	if selected {
		pt.Shadow(cardR, cardRad, 0, 8, 26, 0, p.Shadow.Alpha(0.32))
		pt.Stroke(insetRect(cardR, -2.5), p.Accent.Alpha(0.28), cardRad+2.5, 3.0)
	} else if hasLive && liveNS.State == string(tern.NodeWaitingHuman) {
		pt.Shadow(cardR, cardRad, 0, 8, 24, 0, liveCol.Alpha(0.28))
		pt.Stroke(insetRect(cardR, -2.0), liveCol.Alpha(0.34), cardRad+2.0, 2.4)
	} else if snapTarget {
		pt.Shadow(cardR, cardRad, 0, 8, 22, 0, p.Accent.Alpha(0.26))
		pt.Stroke(insetRect(cardR, -2), p.Accent.Alpha(0.45), cardRad+2, 2.5)
	} else if hovered {
		pt.Shadow(cardR, cardRad, 0, 8, 22, 0, p.Shadow.Alpha(0.24))
	} else {
		pt.Shadow(cardR, cardRad, 0, 5, 16, 0, p.Shadow.Alpha(0.16))
	}
	// Running glow: a soft halo and ring in the node's runner accent, eased in
	// and out over 200 ms. While the node runs it breathes slowly at the ambient
	// frame rate; under reduce motion it holds a static highlight and asks for
	// no frames.
	glow := d.runGlowAmount(n.ID)
	if glow > 0.001 {
		pulse := float32(0.55)
		if d.runGlowPulse {
			pulse = dagRunGlowPulse(pt.Now())
			pt.AnimationFrameRate(hudAmbientFPS)
		}
		haloA, ringA := 0.30+0.22*pulse, 0.50+0.30*pulse
		if !p.Dark {
			haloA, ringA = haloA+0.06, ringA+0.08
		}
		pt.Shadow(cardR, cardRad, 0, 0, 20+12*pulse, 1+3*pulse, vis.color.Alpha(haloA*glow))
		pt.Stroke(insetRect(cardR, -3), vis.color.Alpha(ringA*glow), cardRad+3, 2.0)
	}

	// 2. Card Base Fill (deep crisp obsidian in dark mode, pure crisp white in light mode)
	cardBg := ui.Hex("#FFFFFF")
	if p.Dark {
		cardBg = p.PanelOpaque.Mix(ui.Hex("#26224A"), 0.22)
		if p.Mono {
			cardBg = p.PanelOpaque.Mix(ui.Hex("#2A2A30"), 0.35)
		}
	}
	pt.Fill(cardR, cardBg, cardRad)

	// 3. Clipped Interior (Header Wash, Top Accent Ribbon, Typography, Runner & Sandbox Badges)
	pt.Clip(cardR, cardRad, func() {
		// Top subtle tinted header strip
		hdrR := ui.Rect{X: cardR.X, Y: cardR.Y, W: cardR.W, H: dagNodeHeaderH}
		hdrTintAlpha := float32(0.10)
		if !p.Dark {
			hdrTintAlpha = 0.08
		}
		pt.FillGradient(hdrR, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: accentCol.Alpha(hdrTintAlpha), At: 0},
				{Color: accentCol.Alpha(0.02), At: 1},
			},
		}, 0)
		// Top 2.5px semantic category / live-run accent bar
		pt.Fill(ui.Rect{X: cardR.X, Y: cardR.Y, W: cardR.W, H: 2.5}, accentCol.Alpha(0.92), 0)
		// Header bottom divider
		pt.Fill(ui.Rect{X: cardR.X, Y: cardR.Y + dagNodeHeaderH, W: cardR.W, H: 1}, p.BorderSubtle, 0)

		// Resolve agent runtime, brand logo, and bound/configured model+effort once per card.
		runnerID, nodeModel, nodeEffort := s.dagNodeLiveAgentMeta(n)
		var logoSVG *ui.SVG
		if slug := aiBrandSlug(cliLogoID(runnerID)); slug != "" && runnerID != "shell" && runnerID != "human" && runnerID != "mude-1.0" && runnerID != "openjev-9b" {
			if svg, _ := brandSVG(slug, true); svg != nil {
				logoSVG = svg
			}
		}

		// Header icon tile (22x22): prefer actual Agent brand logo so Claude / Pi / Codex / AGY are recognizable at a glance.
		icBox := ui.Rect{X: cardR.X + 10, Y: cardR.Y + 9, W: 22, H: 22}
		pt.Fill(icBox, vis.color.Alpha(0.16), 6)
		pt.Stroke(icBox, vis.color.Alpha(0.32), 6, 1)
		if logoSVG != nil {
			pt.Icon(logoSVG, insetRect(icBox, 4.5), vis.color)
		} else {
			pt.Icon(vis.icon, insetRect(icBox, 4.5), vis.color)
		}

		// Category or Live Run State micro-badge (top-right)
		badgeText := vis.label
		badgeColor := vis.color
		if hasLive {
			badgeColor = liveCol
			badgeText = liveLabel
			if liveNS.Iterations > 0 {
				if n.MaxLoops > 1 {
					badgeText = fmt.Sprintf("%s %d/%d", liveLabel, liveNS.Iterations, n.MaxLoops)
				} else if liveNS.Attempts > 1 {
					badgeText = fmt.Sprintf("%s #%d", liveLabel, liveNS.Attempts)
				}
			} else if liveNS.Attempts > 0 {
				badgeText = fmt.Sprintf("%s #%d", liveLabel, liveNS.Attempts)
			}
		}
		badgeSpan := ui.Span{Text: badgeText, Size: 9.5, Weight: 650, Color: badgeColor}
		bw, bh := pt.MeasureText(110, badgeSpan)
		badgeW := bw + 12
		badgeH := float32(18)
		badgeR := ui.Rect{X: cardR.X + cardR.W - badgeW - 10, Y: cardR.Y + 11, W: badgeW, H: badgeH}
		pt.Fill(badgeR, badgeColor.Alpha(0.14), 9)
		pt.Stroke(badgeR, badgeColor.Alpha(0.32), 9, 1)
		pt.RichText(badgeR.X+6, badgeR.Y+(badgeH-bh)*0.5, badgeW, badgeSpan)

		// Node Title (clipped cleanly between icon and badge)
		titleX := cardR.X + 38
		titleMaxW := max(float32(40), badgeR.X-titleX-8)
		titleClip := ui.Rect{X: titleX, Y: cardR.Y + 6, W: titleMaxW, H: 28}
		titleSpan := ui.Span{
			Text:   truncateRunes(n.Title, 18),
			Font:   p.UIFont,
			Size:   12.5,
			Weight: 640,
			Color:  p.Text,
		}
		_, th := pt.MeasureText(titleMaxW, titleSpan)
		pt.Clip(titleClip, 0, func() {
			pt.RichText(titleX, cardR.Y+2+(dagNodeHeaderH-th)*0.5, titleMaxW, titleSpan)
		})

		// Body content area (reserving right margin for output port branch labels)
		outs := dagNodeOutputs(n)
		rightReserve := float32(16)
		if len(outs) > 1 || (len(outs) == 1 && outs[0] != "next") {
			rightReserve = 78
		}
		bodyX := cardR.X + 12
		bodyW := max(float32(80), cardR.W-12-rightReserve)

		// Prominent Agent + Model + Effort Identity Strip (directly beneath header divider)
		agentRowY := cardR.Y + dagNodeHeaderH + 6
		agentCurX := bodyX
		agentLabel := dagAgentDisplayLabel(runnerID, s.isZH())
		aSpan := ui.Span{Text: agentLabel, Font: p.CodeFont, Size: 9.8, Weight: 650, Color: vis.color}
		aw, ah := pt.MeasureText(118, aSpan)
		aPillW := aw + 12
		if logoSVG != nil {
			aPillW += 13
		}
		aPill := ui.Rect{X: agentCurX, Y: agentRowY, W: aPillW, H: 20}
		pt.Fill(aPill, vis.color.Alpha(0.13), 5.5)
		pt.Stroke(aPill, vis.color.Alpha(0.34), 5.5, 1)
		atx := aPill.X + 6
		if logoSVG != nil {
			pt.Icon(logoSVG, ui.Rect{X: aPill.X + 5, Y: aPill.Y + 4.5, W: 11, H: 11}, vis.color)
			atx += 13
		}
		pt.RichText(atx, aPill.Y+(20-ah)*0.5, aw+4, aSpan)
		agentCurX += aPillW + 5

		if modelBadge := dagFormatModelEffort(nodeModel, nodeEffort); modelBadge != "" {
			availMW := cardR.X + cardR.W - 12 - agentCurX
			if availMW > 38 {
				mShort := truncateRunes(modelBadge, int(max(10, availMW/5.8)))
				mSpan := ui.Span{Text: mShort, Font: p.CodeFont, Size: 9.4, Weight: 580, Color: p.Text}
				mw, mh := pt.MeasureText(availMW-8, mSpan)
				mW := min(availMW, mw+11)
				mPill := ui.Rect{X: agentCurX, Y: agentRowY, W: mW, H: 20}
				pt.Fill(mPill, p.Surface, 5.5)
				pt.Stroke(mPill, p.BorderSubtle, 5.5, 1)
				pt.Clip(mPill, 5.5, func() {
					pt.RichText(mPill.X+5.5, mPill.Y+(20-mh)*0.5, mW-7, mSpan)
				})
			}
		}

		// Description snippet (below Agent Identity Strip)
		descText := strings.TrimSpace(n.Desc)
		if descText == "" && hasLive {
			descText = strings.TrimSpace(liveNS.LastSummary)
		}
		if descText == "" {
			descText = strings.TrimSpace(n.Prompt)
		}
		if descText != "" {
			descClip := ui.Rect{X: bodyX, Y: cardR.Y + dagNodeHeaderH + 31, W: bodyW, H: 36}
			pt.Clip(descClip, 0, func() {
				pt.RichText(bodyX, descClip.Y, bodyW, ui.Span{
					Text:   truncateRunes(descText, 44),
					Font:   p.UIFont,
					Size:   10.8,
					Weight: 420,
					Color:  p.TextMuted,
				})
			})
		}

		// Bottom Meta Strip: Sandbox Badge + optional Join/Loop tags (spans full card width cleanly below ports!)
		metaY := cardR.Y + nh - 26
		curX := bodyX

		// Sandbox isolation pill (highlights `deny` blackbox isolation in rose and `readonly` in info blue)
		sbText := strings.TrimSpace(n.Sandbox)
		if sbText == "" && n.SandboxCfg != nil {
			sbText = formatDAGSandboxMounts(*n.SandboxCfg)
		}
		enforce, degraded := s.dagNodeSandboxEnforcement(n)
		if enforce != "" {
			sbText = strings.TrimSpace(enforce + " · " + sbText)
			sbText = strings.TrimSuffix(sbText, " ·")
		}
		if sbText != "" {
			availSbW := cardR.X + cardR.W - 12 - curX
			if strings.EqualFold(strings.TrimSpace(n.Join), "all") && availSbW > 96 {
				availSbW -= 56
			}
			if availSbW > 36 {
				sbShort := truncateRunes(sbText, int(max(12, availSbW/5.6)))
				sbColor := p.TextSubtle
				sbBg := p.Surface
				sbBd := p.BorderSubtle
				if degraded {
					sbColor = p.Warning
					sbBg = p.Warning.Alpha(0.13)
					sbBd = p.Warning.Alpha(0.36)
				} else if strings.Contains(strings.ToLower(sbText), "deny") {
					sbColor = p.Danger
					sbBg = p.Danger.Alpha(0.13)
					sbBd = p.Danger.Alpha(0.36)
				} else if strings.Contains(strings.ToLower(sbText), "readonly") || strings.Contains(strings.ToLower(sbText), "ro") {
					sbColor = p.Info
					sbBg = p.Info.Alpha(0.11)
					sbBd = p.Info.Alpha(0.28)
				}
				sbSpan := ui.Span{Text: sbShort, Font: p.CodeFont, Size: 9.2, Weight: 560, Color: sbColor}
				sw, sh := pt.MeasureText(availSbW-8, sbSpan)
				sbW := min(availSbW, sw+12)
				sbR := ui.Rect{X: curX, Y: metaY, W: sbW, H: 19}
				pt.Fill(sbR, sbBg, 5.5)
				pt.Stroke(sbR, sbBd, 5.5, 1)
				pt.Clip(sbR, 5.5, func() {
					pt.RichText(sbR.X+6, sbR.Y+(19-sh)*0.5, sbW-8, sbSpan)
				})
				curX += sbW + 5
			}
		}

		if strings.EqualFold(strings.TrimSpace(n.Join), "all") {
			jSpan := ui.Span{Text: "join:all", Font: p.CodeFont, Size: 9.0, Weight: 600, Color: p.Accent}
			jw, jh := pt.MeasureText(60, jSpan)
			jW := jw + 10
			if curX+jW <= cardR.X+cardR.W-10 {
				jR := ui.Rect{X: curX, Y: metaY, W: jW, H: 19}
				pt.Fill(jR, p.AccentSurface, 5.5)
				pt.Stroke(jR, p.Accent.Alpha(0.32), 5.5, 1)
				pt.RichText(jR.X+5, jR.Y+(19-jh)*0.5, jw+2, jSpan)
			}
		}

		// Multi-branch output port labels (right-aligned next to each output port)
		for _, outName := range outs {
			if len(outs) == 1 && outName == "next" {
				continue
			}
			_, py := dagOutputPortPos(n, outName)
			pSpan := ui.Span{
				Text:   truncateRunes(outName, 12),
				Font:   p.CodeFont,
				Size:   9.2,
				Weight: 580,
				Color:  p.TextSubtle,
			}
			if d.hoveredOutNodeID == n.ID && d.hoveredOutPort == outName {
				pSpan.Color = vis.color
			}
			pw, ph := pt.MeasureText(82, pSpan)
			pt.RichText(cardR.X+cardR.W-pw-12, py-ph*0.5, pw+2, pSpan)
		}
	})

	// 4. Crisp Outer Card Border
	bdCol := p.Border
	bdW := float32(1.1)
	if dagHasNodeValidationErr(d.validationErrs, n.ID) {
		bdCol = p.Danger
		bdW = 2.0
	} else if selected {
		bdCol = p.Accent
		bdW = 1.8
	} else if hasLive {
		bdCol = liveCol.Alpha(0.85)
		bdW = 1.6
		if liveNS.State == string(tern.NodeRunning) || liveNS.State == string(tern.NodeWaitingHuman) || liveNS.State == string(tern.NodeFailed) {
			bdW = 2.0
		}
	} else if snapTarget {
		bdCol = p.Accent
		bdW = 1.8
	} else if hovered {
		bdCol = vis.color.Alpha(0.65)
		bdW = 1.4
	}
	if glow > 0.001 && !selected && !dagHasNodeValidationErr(d.validationErrs, n.ID) {
		bdCol = bdCol.Mix(vis.color, glow)
	}
	pt.Stroke(cardR, bdCol, cardRad, bdW)

	// 5. Input Port (left edge)
	ix, iy := dagInputPortPos(n)
	inR := dagPortDrawR
	inRing := p.BorderStrong
	inCore := cardBg
	if snapTarget || (d.hoveredInNodeID == n.ID) {
		inR = dagPortDrawR + 2.0
		inRing = p.Accent
		inCore = p.Accent
		var halo ui.Path
		pt.FillPath(halo.Circle(ix, iy, inR+4.5), p.Accent.Alpha(0.24))
	} else if d.gesture == dagGestureConnect && d.connectFromNodeID != n.ID {
		inRing = p.Accent.Alpha(0.85)
		var halo ui.Path
		pt.FillPath(halo.Circle(ix, iy, inR+3.0), p.Accent.Alpha(0.14))
	}
	var inFill, inStroke ui.Path
	pt.FillPath(inFill.Circle(ix, iy, inR), inCore)
	pt.StrokePath(inStroke.Circle(ix, iy, inR), 2.0, inRing)

	// 6. Output Ports (right edge)
	for _, outName := range dagNodeOutputs(n) {
		ox, oy := dagOutputPortPos(n, outName)
		outR := dagPortDrawR
		isHot := (d.hoveredOutNodeID == n.ID && d.hoveredOutPort == outName) ||
			(d.gesture == dagGestureConnect && d.connectFromNodeID == n.ID && d.connectFromPort == outName)
		core := cardBg
		ring := vis.color
		if isHot {
			outR = dagPortDrawR + 2.0
			core = vis.color
			var halo ui.Path
			pt.FillPath(halo.Circle(ox, oy, outR+4.0), vis.color.Alpha(0.24))
		}
		var oFill, oStroke ui.Path
		pt.FillPath(oFill.Circle(ox, oy, outR), core)
		pt.StrokePath(oStroke.Circle(ox, oy, outR), 2.0, ring)
	}
}

func (s *desktop) paintDAGMinimap(pt *ui.Painter, r ui.Rect, p palette) {
	d := &s.workbench.dag
	minX, minY, maxX, maxY, ok := s.dagGraphWorldBounds()
	if !ok {
		return
	}
	mmLocal := s.dagMinimapRect(r.W, r.H)
	mm := ui.Rect{X: r.X + mmLocal.X, Y: r.Y + mmLocal.Y, W: mmLocal.W, H: mmLocal.H}

	pt.Shadow(mm, 10, 0, 6, 18, 0, p.Shadow.Alpha(0.22))
	pt.Fill(mm, p.PanelOpaque.Alpha(0.94), 10)
	pt.Stroke(mm, p.Border, 10, 1)

	gw := max(float32(1), maxX-minX)
	gh := max(float32(1), maxY-minY)
	pad := float32(8)
	ms := min((mm.W-pad*2)/gw, (mm.H-pad*2)/gh)
	ox := mm.X + (mm.W-gw*ms)*0.5
	oy := mm.Y + (mm.H-gh*ms)*0.5

	pt.Clip(mm, 10, func() {
		nodeByID := make(map[string]app.DAGNode, len(d.workflow.Nodes))
		for _, n := range d.workflow.Nodes {
			nodeByID[n.ID] = n
		}
		// Mini edges
		for _, e := range d.workflow.Edges {
			a, okA := nodeByID[e.From]
			b, okB := nodeByID[e.To]
			if !okA || !okB {
				continue
			}
			x1 := ox + (a.X+dagNodeW-minX)*ms
			y1 := oy + (a.Y+dagNodeHeight(a)*0.5-minY)*ms
			x2 := ox + (b.X-minX)*ms
			y2 := oy + (b.Y+dagInputPortY-minY)*ms
			pt.Line(x1, y1, x2, y2, 1, p.BorderStrong.Alpha(0.75))
		}
		// Mini nodes
		for _, n := range d.workflow.Nodes {
			vis := resolveDAGKindVisual(n.Kind, p)
			nr := ui.Rect{
				X: ox + (n.X-minX)*ms,
				Y: oy + (n.Y-minY)*ms,
				W: max(float32(4), dagNodeW*ms),
				H: max(float32(3), dagNodeHeight(n)*ms),
			}
			col := vis.color.Alpha(0.72)
			if n.ID == d.selectedNodeID {
				col = p.Accent
			}
			pt.Fill(nr, col, 2)
		}
		// Live viewport frame rectangle
		sc := d.scale
		if sc <= 0 {
			sc = 1
		}
		viewWX := -d.panX / sc
		viewWY := -d.panY / sc
		viewWW := r.W / sc
		viewWH := r.H / sc
		vr := ui.Rect{
			X: ox + (viewWX-minX)*ms,
			Y: oy + (viewWY-minY)*ms,
			W: viewWW * ms,
			H: viewWH * ms,
		}
		pt.Fill(vr, p.Accent.Alpha(0.10), 3)
		pt.Stroke(vr, p.Accent.Alpha(0.75), 3, 1.2)
	})
}

func dagRunnerDisplayShort(runner string) string {
	switch strings.ToLower(strings.TrimSpace(runner)) {
	case "claude":
		return "Claude"
	case "codex":
		return "Codex"
	case "agy", "antigravity":
		return "AGY"
	case "pi":
		return "Pi"
	case "dim":
		return "Dim"
	case "shell":
		return "Shell"
	case "mude-1.0":
		return "Mu 1.0"
	case "openjev-9b":
		return "Jev-9B"
	case "human":
		return "Human"
	default:
		return runner
	}
}

// ══════════════════════════════════════════════════════════════════════════════
// RIGHT-SIDE NODE / EDGE INSPECTOR PANEL (Native MyGo UI)
// ══════════════════════════════════════════════════════════════════════════════

func (s *desktop) renderDAGInspectorPanel(c *ui.Context, p palette, zh, reduceMotion bool, selNodeID string, selEdgeIdx int, panelW, panelProg float32) {
	d := &s.workbench.dag
	motionTr := uiMotionTransition(p, reduceMotion)

	contentKey := "none"
	contentOrder := 0
	if selNodeID == dagMasterNodeID {
		contentKey = "master"
		contentOrder = 0
	} else if selNodeID != "" {
		contentKey = "node:" + selNodeID
		contentOrder = 1
	} else if selEdgeIdx >= 0 && selEdgeIdx < len(d.workflow.Edges) {
		contentKey = fmt.Sprintf("edge:%d", selEdgeIdx)
		contentOrder = 2
	}
	bypassContent := s.themeWave.active || p.Transition.Duration < 0 || d.inspectorAnim.active
	contentProg, contentDir, _ := d.inspectorContentAnim.eval(c, contentKey, contentOrder, uiMotionDur, reduceMotion, bypassContent)

	panel := ui.Column(c.Key("dag-inspector-panel")).Width(panelW).MinWidth(0).FillHeight().MinHeight(0).Shrink(0).Clip().
		Background(p.PanelOpaque).BorderWidth(0, 0, 0, 1).BorderColor(p.Border)
	if panelProg < 0.999 {
		panel.Translate((1-panelProg)*18, 0).Opacity(panelProg)
	}
	panel.Children(func() {
		body := ui.Column(c.Key("dag-inspector-body")).Grow(1).Fill().MinHeight(0)
		if contentProg < 0.999 {
			applyDirectionalReveal(body, contentProg, contentDir, false, 8, 0)
			body.Opacity(0.25 + 0.75*contentProg)
		}
		body.Children(func() {
			// Master Controller Inspector
			if selNodeID == dagMasterNodeID && d.activeRun != nil {
				s.renderDAGMasterInspectorPanel(c, p, zh)
				return
			}
			// Edge Inspector
			if selNodeID == "" && selEdgeIdx >= 0 && selEdgeIdx < len(d.workflow.Edges) {
				edge := &d.workflow.Edges[selEdgeIdx]
				var fromNode, toNode *app.DAGNode
				for i := range d.workflow.Nodes {
					if d.workflow.Nodes[i].ID == edge.From {
						fromNode = &d.workflow.Nodes[i]
					}
					if d.workflow.Nodes[i].ID == edge.To {
						toNode = &d.workflow.Nodes[i]
					}
				}
				ui.Row(c).FillWidth().Height(42).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					hdr := "Edge Routing"
					if zh {
						hdr = "连线条件配置"
					}
					ui.Icon(c, kubai.Link2()).FontSize(13.5).TextColor(p.Warning).Shrink(0)
					ui.Text(c, hdr).FontSize(13).FontWeight(640).TextColor(p.Text).Grow(1).SingleLine()
					cls := ui.ButtonBase(c.Key("dag-edge-insp-close")).Label("Close").Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer).Transition(motionTr)
					if cls.Hovered() {
						cls.Background(p.SurfaceHover)
					}
					cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(12.5).TextColor(p.TextMuted) }).
						OnClick(func() { d.selectedEdgeIdx = -1 })
				})

				ui.Column(c).Grow(1).FillWidth().Padding(14, 14).Gap(12).Children(func() {
					fromTitle := edge.From
					if fromNode != nil {
						fromTitle = fromNode.Title
					}
					toTitle := edge.To
					if toNode != nil {
						toTitle = toNode.Title
					}
					ui.Column(c).FillWidth().Padding(10, 11).Gap(6).Radius(9).
						Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
							ui.Text(c, fromTitle).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1)
							ui.Icon(c, kubai.ArrowRight()).FontSize(12).TextColor(p.Accent).Shrink(0)
							ui.Text(c, toTitle).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1)
						})
					})

					if fromNode != nil {
						outs := dagNodeOutputs(*fromNode)
						ui.Column(c).FillWidth().Gap(5).Children(func() {
							lbl := "Source Output Port"
							if zh {
								lbl = "起点输出分支桩"
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
							ui.Row(c).FillWidth().Wrap().Gap(5).Children(func() {
								for _, op := range outs {
									port := op
									active := edge.FromPort == port
									btn := ui.ButtonBase(c.Key("dag-edge-port-" + port)).Label(port).
										Height(24).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer).Transition(motionTr)
									if active {
										btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
									} else {
										btn.Background(p.Surface).Border(1, p.BorderSubtle)
									}
									fg := p.TextMuted
									if active {
										fg = p.Accent
									}
									btn.Children(func() {
										ui.Text(c, port).Font(p.CodeFont).FontSize(11).TextColor(fg).SingleLine()
									}).OnClick(func() {
										edge.FromPort = port
										if strings.TrimSpace(edge.Label) == "" {
											edge.Label = port
										}
										d.dirty = true
										s.saveDAGWorkflow(false)
									})
								}
							})
						})
					}

					ui.Column(c).FillWidth().Gap(4).Children(func() {
						lbl := "Condition / Label"
						if zh {
							lbl = "流转条件 / 分支标签"
						}
						ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
						box := ui.Row(c).FillWidth().Height(32).Padding(0, 9).AlignItems(ui.Center)
						styleGlassField(box, p, false)
						box.Children(func() {
							in := glassTextInput(c.Key("dag-edge-label-in"), p, &edge.Label).
								Placeholder("accepted / retry < 3").PlaceholderColor(p.TextSubtle).
								Label(lbl).Grow(1).MinWidth(0).Font(p.CodeFont).FontSize(12).TextColor(p.Text).FocusRing(false)
							if in.Changed() {
								d.dirty = true
							}
							in.OnSubmit(func() { s.saveDAGWorkflow(false) })
						})
					})

					// Back-Edge (Loop) toggle (T9.3)
					ui.Column(c).FillWidth().Padding(9, 10).Gap(6).Radius(9).
						Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
							beLbl := "Back-Edge (Loop)"
							if zh {
								beLbl = "回环边 (BackEdge)"
							}
							ui.Text(c, beLbl).FontSize(11.5).FontWeight(620).TextColor(p.Text).Grow(1)
							nebulaToggleSwitch(c, p, fmt.Sprintf("dag-edge-backedge-%d", selEdgeIdx), beLbl, edge.BackEdge, false, func(next bool) {
								edge.BackEdge = next
								if next {
									d.cyclePromptEdgeIdx = -1
									// Ensure target loop head has a valid MaxLoops cap if unset.
									if toNode != nil && toNode.MaxLoops <= 0 {
										toNode.MaxLoops = 3
									}
								}
								d.dirty = true
								s.saveDAGWorkflow(false)
							})
						})
						beHint := "Mark cyclic retry edges explicitly so validation accepts bounded loops."
						if zh {
							beHint = "成环边需显式开启回环边标注，并在目标节点设置最大循环次数（MaxLoops）。"
						}
						ui.Text(c, beHint).FontSize(10.5).LineHeight(1.35).TextColor(p.TextSubtle)
					})

					ui.Spacer(c)

					delLbl := "Delete Edge"
					if zh {
						delLbl = "删除此连线"
					}
					nebulaDangerButton(c, p, "dag-edge-del", delLbl, kubai.Trash2(), 30, false, false, s.deleteSelectedDAGEntity).FillWidth()
				})
				return
			}

			// Node Instance Inspector
			var node *app.DAGNode
			for i := range d.workflow.Nodes {
				if d.workflow.Nodes[i].ID == selNodeID {
					node = &d.workflow.Nodes[i]
					break
				}
			}
			if node == nil {
				if d.selectedNodeID == selNodeID {
					d.selectedNodeID = ""
				}
				return
			}
			if d.inspSyncNodeID != node.ID {
				d.inspSyncNodeID = node.ID
				d.inspOutputsDraft = strings.Join(dagNodeOutputs(*node), ", ")
				d.inspMaxLoopsDraft = strconv.Itoa(node.MaxLoops)
				d.inspTimeoutSecDraft = strconv.Itoa(node.TimeoutSec)
				d.inspModelDraft = node.Model
				d.inspEffortDraft = string(node.Effort)
				d.inspExtraDraft = formatDAGNodeExtra(node.Extra)
			}
			vis := resolveDAGKindVisual(node.Kind, p)

			// Header
			ui.Row(c).FillWidth().Height(42).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Box(c).Size(22, 22).Radius(6).Center().Shrink(0).Background(vis.color.Alpha(0.16)).Children(func() {
					ui.Icon(c, vis.icon).FontSize(12).TextColor(vis.color)
				})
				hdr := "Node Configuration"
				if zh {
					hdr = "节点实例配置"
				}
				ui.Text(c, hdr).FontSize(13).FontWeight(640).TextColor(p.Text).Grow(1).SingleLine()
				cls := ui.ButtonBase(c.Key("dag-node-insp-close")).Label("Close").Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer).Transition(motionTr)
				if cls.Hovered() {
					cls.Background(p.SurfaceHover)
				}
				cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(12.5).TextColor(p.TextMuted) }).
					OnClick(func() { d.selectedNodeID = "" })
			})

			ui.Scroll(c.Key("dag-node-insp-scroll")).Grow(1).MinHeight(0).FillWidth().Padding(12, 14).Children(func() {
				ui.Column(c).FillWidth().Gap(11).Children(func() {
					// Prototype plugin link bar
					plugID := node.PluginID
					if plugID == "" {
						plugID = "custom"
					}
					ui.Row(c).FillWidth().Padding(7, 9).Gap(6).Radius(8).AlignItems(ui.Center).
						Background(p.AccentSurface.Alpha(0.65)).Border(1, p.Accent.Alpha(0.24)).Children(func() {
						ui.Icon(c, kubai.Blocks()).FontSize(12).TextColor(p.Accent).Shrink(0)
						ui.Text(c, plugID).Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						edLbl := "Edit Plugin →"
						if zh {
							edLbl = "编辑原型 →"
						}
						eb := ui.ButtonBase(c.Key("dag-insp-jump-plugin")).Label(edLbl).
							Height(21).Padding(0, 7).Radius(5.5).Center().Background(p.SurfaceRaised).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(motionTr)
						eb.Children(func() {
							ui.Text(c, edLbl).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
						}).OnClick(func() {
							if node.PluginID != "" {
								d.ns.activePluginID = node.PluginID
							}
							s.workbench.dagSubTab = 1
						})
					})

				// Live Run State & Attempt Timeline (when observing a DAG run)
				if d.activeRun != nil {
					s.renderDAGNodeRunSection(c, p, zh, *node)
				}

				// Node Title
				dagFieldBox(c, p, "dag-insp-title-"+node.ID, func() string {
					if zh {
						return "画布显示名称"
					}
					return "Display Title"
				}(), &node.Title, false, func() { d.dirty = true }, func() { s.saveDAGWorkflow(false) })

				// Node Description
				dagFieldBox(c, p, "dag-insp-desc-"+node.ID, func() string {
					if zh {
						return "职责摘要"
					}
					return "Summary"
				}(), &node.Desc, false, func() { d.dirty = true }, func() { s.saveDAGWorkflow(false) })

				// Dynamic Plugin Properties Schema Form
				var plug *app.DAGNodePlugin
				for i := range d.plugins {
					if d.plugins[i].ID == node.PluginID {
						plug = &d.plugins[i]
						break
					}
				}
				if plug != nil && len(plug.Properties) > 0 {
					ui.Column(c).FillWidth().Padding(9, 10).Gap(7).Radius(9).
						Background(p.Surface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
						pHdr := "Plugin Properties"
						if zh {
							pHdr = "节点插件参数 (Properties)"
						}
						ui.Text(c, pHdr).FontSize(11).FontWeight(640).TextColor(p.Accent)
						if node.PropValues == nil {
							node.PropValues = make(map[string]string)
						}
						for _, prop := range plug.Properties {
							pr := prop
							curVal, exists := node.PropValues[pr.Name]
							if !exists {
								curVal = pr.Default
							}
							lbl := pr.Label
							if lbl == "" {
								lbl = pr.Name
							}
							if pr.Type == "boolean" {
								on := strings.EqualFold(curVal, "true") || curVal == "1"
								ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
									ui.Text(c, lbl).FontSize(11.5).TextColor(p.Text).Grow(1).SingleLine().Ellipsis("…")
									nebulaToggleSwitch(c, p, "dag-prop-bool-"+node.ID+"-"+pr.Name, lbl, on, false, func(next bool) {
										if next {
											node.PropValues[pr.Name] = "true"
										} else {
											node.PropValues[pr.Name] = "false"
										}
										d.dirty = true
										s.saveDAGWorkflow(false)
									})
								})
							} else {
								valCopy := curVal
								dagFieldBox(c, p, "dag-prop-"+node.ID+"-"+pr.Name, fmt.Sprintf("%s (%s)", lbl, pr.Name), &valCopy, true, func() {
									node.PropValues[pr.Name] = valCopy
									d.dirty = true
								}, func() {
									s.saveDAGWorkflow(false)
								})
							}
						}
					})
				}

				// Runner selector chips
				ui.Column(c).FillWidth().Gap(5).Children(func() {
					rLbl := "Runner Override"
					if zh {
						rLbl = "执行器覆盖"
					}
					ui.Text(c, rLbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
					ui.Row(c).FillWidth().Wrap().Gap(4).Children(func() {
						for _, rn := range []string{"claude", "codex", "agy", "pi", "dim", "shell", "mude-1.0", "human"} {
							rID := rn
							active := strings.EqualFold(node.Runner, rID)
							btn := ui.ButtonBase(c.Key("dag-insp-rn-"+rID)).Label(rID).
								Height(24).Padding(0, 7.5).Gap(4).Radius(6.5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
							if active {
								btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
							} else {
								btn.Background(p.Surface).Border(1, p.BorderSubtle)
							}
							fg := p.TextMuted
							if active {
								fg = p.Text
							}
							btn.Children(func() {
								ui.Text(c, dagRunnerDisplayShort(rID)).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
							}).OnClick(func() {
								node.Runner = rID
								d.dirty = true
								s.saveDAGWorkflow(false)
							})
						}
					})
				})

				// Agent model / effort pins (empty = runtime default) and node identity extra.
				if tern.RunnerCategory(node.Runner, node.Kind) == "agent" {
					mLbl, eLbl := "Model (empty = runtime default)", "Effort (low/medium/high/xhigh/max)"
					if zh {
						mLbl, eLbl = "模型（留空 = 运行时默认）", "推理强度 (low/medium/high/xhigh/max)"
					}
					dagFieldBox(c, p, "dag-insp-model-"+node.ID, mLbl, &d.inspModelDraft, true, func() {
						node.Model = strings.TrimSpace(d.inspModelDraft)
						d.dirty = true
					}, func() { s.saveDAGWorkflow(false) })
					dagFieldBox(c, p, "dag-insp-effort-"+node.ID, eLbl, &d.inspEffortDraft, true, func() {
						node.Effort = domain.EffortLevel(strings.ToLower(strings.TrimSpace(d.inspEffortDraft)))
						d.dirty = true
					}, func() { s.saveDAGWorkflow(false) })
				}
				xLbl := "Extra (key=value, …; e.g. agent_type=reviewer)"
				if zh {
					xLbl = "扩展标识 (key=value, …；如 agent_type=reviewer)"
				}
				dagFieldBox(c, p, "dag-insp-extra-"+node.ID, xLbl, &d.inspExtraDraft, true, func() {
					node.Extra = parseDAGNodeExtra(d.inspExtraDraft)
					d.dirty = true
				}, func() { s.saveDAGWorkflow(false) })

				// Multi-branch Output Ports
				dagFieldBox(c, p, "dag-insp-outputs-"+node.ID, func() string {
					if zh {
						return "多分支出口桩 (逗号分隔)"
					}
					return "Output Ports (comma-separated)"
				}(), &d.inspOutputsDraft, true, func() {
					raw := strings.Split(d.inspOutputsDraft, ",")
					outs := make([]string, 0, len(raw))
					for _, part := range raw {
						if trimmed := strings.TrimSpace(part); trimmed != "" {
							outs = append(outs, trimmed)
						}
					}
					if len(outs) == 0 {
						outs = []string{"next"}
					}
					node.Outputs = outs
					d.dirty = true
				}, func() { s.saveDAGWorkflow(false) })

				// Scheduling Controls: Join, MaxLoops, TimeoutSec (T9.3)
				ui.Column(c).FillWidth().Padding(9, 10).Gap(8).Radius(9).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					sHdr := "Scheduling & Limits"
					if zh {
						sHdr = "调度汇合与上限"
					}
					ui.Text(c, sHdr).FontSize(11).FontWeight(630).TextColor(p.TextSubtle)

					// Join mode selector ("all" | "any")
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						jLbl := "Join Mode"
						if zh {
							jLbl = "汇合策略 (Join)"
						}
						ui.Text(c, jLbl).FontSize(11).TextColor(p.TextMuted).Grow(1)
						curJoin := strings.ToLower(strings.TrimSpace(node.Join))
						if curJoin == "" {
							curJoin = "all"
						}
						for _, jm := range []string{"all", "any"} {
							modeVal := jm
							active := curJoin == modeVal
							jb := ui.ButtonBase(c.Key("dag-insp-join-"+node.ID+"-"+modeVal)).Label(modeVal).
								Height(22).Padding(0, 9).Radius(6).Center().Cursor(ui.CursorPointer)
							if active {
								jb.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
							} else {
								jb.Background(p.PanelOpaque).Border(1, p.BorderSubtle)
							}
							fg := p.TextMuted
							if active {
								fg = p.Accent
							}
							jb.Children(func() {
								ui.Text(c, modeVal).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(fg).SingleLine()
							}).OnClick(func() {
								node.Join = modeVal
								d.dirty = true
								s.saveDAGWorkflow(false)
							})
						}
					})

					ui.Row(c).FillWidth().Gap(8).Children(func() {
						ui.Column(c).Grow(1).MinWidth(0).Children(func() {
							mlLbl := "Max Loops"
							if zh {
								mlLbl = "最大循环 (MaxLoops)"
							}
							dagFieldBox(c, p, "dag-insp-maxloops-"+node.ID, mlLbl, &d.inspMaxLoopsDraft, true, func() {
								if v, err := strconv.Atoi(strings.TrimSpace(d.inspMaxLoopsDraft)); err == nil && v >= 0 {
									node.MaxLoops = v
									d.dirty = true
								}
							}, func() {
								if v, err := strconv.Atoi(strings.TrimSpace(d.inspMaxLoopsDraft)); err == nil && v >= 0 {
									node.MaxLoops = v
								} else {
									d.inspMaxLoopsDraft = strconv.Itoa(node.MaxLoops)
								}
								s.saveDAGWorkflow(false)
							})
						})
						ui.Column(c).Grow(1).MinWidth(0).Children(func() {
							toLbl := "Timeout (sec)"
							if zh {
								toLbl = "超时秒数 (TimeoutSec)"
							}
							dagFieldBox(c, p, "dag-insp-timeout-"+node.ID, toLbl, &d.inspTimeoutSecDraft, true, func() {
								if v, err := strconv.Atoi(strings.TrimSpace(d.inspTimeoutSecDraft)); err == nil && v >= 0 {
									node.TimeoutSec = v
									d.dirty = true
								}
							}, func() {
								if v, err := strconv.Atoi(strings.TrimSpace(d.inspTimeoutSecDraft)); err == nil && v >= 0 {
									node.TimeoutSec = v
								} else {
									d.inspTimeoutSecDraft = strconv.Itoa(node.TimeoutSec)
								}
								s.saveDAGWorkflow(false)
							})
						})
					})
				})

				// Sandbox Boundary
				dagFieldBox(c, p, "dag-insp-sandbox-"+node.ID, func() string {
					if zh {
						return "沙盒隔离边界"
					}
					return "Sandbox Isolation"
				}(), &node.Sandbox, true, func() { d.dirty = true }, func() { s.saveDAGWorkflow(false) })

				// Prompt / Script Override
				ui.Column(c).FillWidth().Gap(4).Children(func() {
					lbl := "Prompt / Script Override"
					if zh {
						lbl = "本实例指令 / 脚本覆盖"
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
					box := ui.Column(c).FillWidth().MinHeight(104).Padding(8, 9)
					styleGlassField(box, p, false)
					box.Children(func() {
						ta := glassTextArea(c.Key("dag-insp-prompt-"+node.ID), p, &node.Prompt).Label(lbl).
							FillWidth().MinHeight(88).Font(p.CodeFont).FontSize(11.5).LineHeight(1.45).TextColor(p.Text).FocusRing(false)
						if ta.Changed() {
							d.dirty = true
						}
					})
				})

				if d.launchMsg != "" {
					col := p.Warning
					if d.launchOK {
						col = p.Success
					}
					ui.Row(c).FillWidth().Padding(7, 9).Radius(7.5).Background(col.Alpha(0.12)).Border(1, col.Alpha(0.32)).Children(func() {
						ui.Text(c, d.launchMsg).FontSize(11).LineHeight(1.4).TextColor(col)
					})
				}
			})
		})

		// Footer Actions: Run Single Node | Duplicate | Delete
		ui.Row(c).FillWidth().Padding(10, 14).Gap(6).AlignItems(ui.Center).Shrink(0).
			BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
			runLbl := "Run Node"
			if zh {
				runLbl = "单独运行节点"
			}
			lobeBtn(c, p, "dag-insp-launch", runLbl, btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     kubai.Play(),
				Loading:  d.launchingNode,
				Disabled: d.launchingNode,
			}).OnClick(func() { s.launchSingleDAGNode(*node) })

			dupTip := "Duplicate node"
			if zh {
				dupTip = "复制节点"
			}
			s.ghGhostIconBtn(c, p, "dag-insp-dup", dupTip, kubai.Copy(), false, false).
				OnClick(s.duplicateSelectedDAGNode)

			ui.Spacer(c)

			delBtn := ui.ButtonBase(c.Key("dag-insp-del")).Label("Delete").
				Size(26, 26).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).
				Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.32)).Transition(motionTr)
			if delBtn.Hovered() {
				delBtn.Background(p.Danger.Alpha(0.24))
			}
			delBtn.Children(func() {
				ui.Icon(c, kubai.Trash2()).FontSize(12.5).TextColor(p.Danger)
			}).OnClick(s.deleteSelectedDAGEntity)
		})
		})
	})
}

func dagFieldBox(c *ui.Context, p palette, key, label string, val *string, mono bool, onChange, onSubmit func()) {
	ui.Column(c).FillWidth().Gap(4).Children(func() {
		ui.Text(c, label).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
		box := ui.Row(c).FillWidth().Height(30).Padding(0, 9).AlignItems(ui.Center)
		styleGlassField(box, p, false)
		box.Children(func() {
			in := glassTextInput(c.Key(key), p, val).Label(label).Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
			if mono {
				in.Font(p.CodeFont)
			}
			if in.Changed() && onChange != nil {
				onChange()
			}
			if onSubmit != nil {
				in.OnSubmit(onSubmit)
			}
		})
	})
}

// formatDAGNodeExtra renders node extra metadata as sorted "key=value, …" text.
func formatDAGNodeExtra(extra map[string]string) string {
	keys := make([]string, 0, len(extra))
	for k := range extra {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, k+"="+extra[k])
	}
	return strings.Join(parts, ", ")
}

// parseDAGNodeExtra parses "key=value, …" text back into node extra metadata.
func parseDAGNodeExtra(raw string) map[string]string {
	var out map[string]string
	for _, part := range strings.Split(raw, ",") {
		k, v, ok := strings.Cut(part, "=")
		k = strings.TrimSpace(k)
		if !ok || k == "" {
			continue
		}
		if out == nil {
			out = make(map[string]string)
		}
		out[k] = strings.TrimSpace(v)
	}
	return out
}

// dagNodeSandboxEnforcement labels how a node's sandbox_cfg is enforced under
// the current sandbox backend: the backend name when sandboxed, "host" (degraded)
// when the node asks for container/deny isolation but agents run on the host.
func (s *desktop) dagNodeSandboxEnforcement(n app.DAGNode) (label string, degraded bool) {
	cwd := ""
	if r := s.workbench.dag.activeRun; r != nil {
		cwd = r.Run.Cwd
	}
	backend := s.runtimeSettings.Sandbox.EffectiveBackend(strings.TrimSpace(cwd))
	needs := (n.SandboxCfg != nil && n.SandboxCfg.DegradesOnHost()) ||
		strings.EqualFold(strings.TrimSpace(n.Sandbox), "container")
	if backend == domain.SandboxNone {
		if needs {
			if s.isZH() {
				return "宿主机(降级)", true
			}
			return "host (degraded)", true
		}
		return "", false
	}
	return domain.SandboxBackendLabel(backend), false
}
