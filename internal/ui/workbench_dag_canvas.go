package ui

import (
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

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
	panX           float32
	panY           float32
	scale          float32
	needsFit       bool
	locked         bool
	lastCanvasRect ui.Rect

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
	humanNoteDraft         string
	resolvingHuman         bool

	// Validation, cycle back-edge prompt, and untrusted project package review (T9.3)
	validationErrs     []tern.ValidationError
	cyclePromptEdgeIdx int
	untrustedPkgs      []tern.UntrustedPackage
	trustDialogPkg     *tern.UntrustedPackage
	trustSubmitting    bool
}

type dagKindVisual struct {
	color style.Color
	label string
	icon  *ui.SVG
}

func resolveDAGKindVisual(kind string, p palette) dagKindVisual {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "trigger":
		c := style.Hex("#06B6D4")
		if !p.Dark {
			c = style.Hex("#0891B2")
		}
		return dagKindVisual{color: c, label: "Trigger", icon: kubai.Zap()}
	case "verification", "blackbox":
		c := style.Hex("#F43F5E")
		if !p.Dark {
			c = style.Hex("#E11D48")
		}
		return dagKindVisual{color: c, label: "Blackbox", icon: kubai.FlaskConical()}
	case "exec", "shell":
		c := style.Hex("#14B8A6")
		if !p.Dark {
			c = style.Hex("#0D9488")
		}
		return dagKindVisual{color: c, label: "Exec", icon: kubai.Terminal()}
	case "judge", "jev":
		c := style.Hex("#F59E0B")
		if !p.Dark {
			c = style.Hex("#D97706")
		}
		return dagKindVisual{color: c, label: "Judge", icon: kubai.Sparkles()}
	case "gate":
		c := style.Hex("#10B981")
		if !p.Dark {
			c = style.Hex("#059669")
		}
		return dagKindVisual{color: c, label: "Gate", icon: kubai.ShieldCheck()}
	default:
		c := style.Hex("#8B5CF6")
		if !p.Dark {
			c = style.Hex("#6D28D9")
		}
		return dagKindVisual{color: c, label: "Agent", icon: kubai.Bot()}
	}
}

func dagMeasureSpan(pt *ui.Painter, span ui.Span, maxW float32) (float32, float32) {
	l := pt.ShapeText(span.Text, span.Style, maxW)
	if l == nil {
		return 0, 0
	}
	return l.Width, l.Height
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
		tpl := s.workbench.dagTemplate
		if tpl == "" {
			tpl = "pr_merge"
			s.workbench.dagTemplate = tpl
		}
		if wf, ok := tern.BuiltinDAGWorkflow(tpl); ok {
			d.workflow = wf
		} else {
			d.workflow = tern.BlankDAGWorkflow(tpl, "自定义编排模板")
		}
		d.loadedTemplateID = d.workflow.ID
		d.selectedEdgeIdx = -1
		d.hoveredEdgeIdx = -1
		d.needsFit = true
	}
	if len(d.plugins) == 0 {
		d.plugins = tern.BuiltinNodePlugins()
	}
	if len(d.workflows) == 0 {
		d.workflows = []app.DAGWorkflowMeta{
			{ID: "pr_merge", Name: "PR Merge 双盲验收流", Builtin: true},
			{ID: "bug_fix", Name: "Bug 复现与修复流", Builtin: true},
			{ID: "feature", Name: "新功能双轨契约流", Builtin: true},
		}
	}
}

func (s *desktop) loadDAGStudioTemplate(templateID string) {
	s.ensureDAGStudioDefaults()
	d := &s.workbench.dag
	wrx := s.wbRx()
	if strings.TrimSpace(templateID) == "" {
		templateID = "pr_merge"
	}
	s.workbench.dagTemplate = templateID
	wrx.dagTemplate.Set(templateID)
	d.selectedNodeID = ""
	d.selectedEdgeIdx = -1
	d.hoveredNodeID = ""
	d.hoveredEdgeIdx = -1
	d.launchMsg = ""
	d.activeRunID = ""
	d.activeRun = nil
	d.dslMode = false
	wrx.dagDSLMode.Set(false)
	d.dslErr = ""
	d.validationErrs = nil
	d.cyclePromptEdgeIdx = -1

	// Apply immediate local template fallback so UI updates with zero lag.
	if wf, ok := tern.BuiltinDAGWorkflow(templateID); ok {
		d.workflow = wf
	} else {
		d.workflow = tern.BlankDAGWorkflow(templateID, "自定义编排模板")
	}
	d.loadedTemplateID = templateID
	d.dirty = false
	d.needsFit = true
	if d.lastCanvasRect.W > 60 && d.lastCanvasRect.H > 60 {
		s.fitAndCenterDAGCanvas(d.lastCanvasRect)
	}

	if s.writes == nil || !s.connected {
		d.loaded = true
		s.bumpDAG()
		return
	}
	d.loading = true
	s.bumpDAG()
	var out app.DAGStudioState
	s.callQuiet("dag.studio.get", app.DAGStudioParams{TemplateID: templateID}, &out, func(err error) {
		d.loading = false
		if err == nil {
			d.loaded = true
			if len(out.Workflow.Nodes) > 0 || out.Workflow.ID != "" {
				d.workflow = out.Workflow
				d.loadedTemplateID = out.Workflow.ID
				s.workbench.dagTemplate = out.Workflow.ID
				wrx.dagTemplate.Set(out.Workflow.ID)
			}
			if len(out.Workflows) > 0 {
				d.workflows = out.Workflows
				s.workbench.ternStatus.Workflows = out.Workflows
			}
			if len(out.Nodes) > 0 {
				d.plugins = out.Nodes
			}
			d.dirty = false
			d.needsFit = true
			if d.lastCanvasRect.W > 60 && d.lastCanvasRect.H > 60 {
				s.fitAndCenterDAGCanvas(d.lastCanvasRect)
			}
		}
		s.bumpDAG()
		s.refreshDAGRuns("")
		s.refreshDAGCatalog()
	})
}

func (s *desktop) saveDAGWorkflow(explicit bool) {
	d := &s.workbench.dag
	if strings.TrimSpace(d.workflow.ID) == "" {
		d.workflow.ID = s.workbench.dagTemplate
		if d.workflow.ID == "" {
			d.workflow.ID = "pr_merge"
		}
	}
	if strings.TrimSpace(d.workflow.Name) == "" {
		d.workflow.Name = d.workflow.ID
	}
	if verrs := s.validateDAGWorkflowLocal(); len(verrs) > 0 {
		d.validationErrs = verrs
		d.dirty = true
		if explicit {
			s.focusDAGValidationError(verrs[0])
			s.pushErrorToast(verrs[0].Message)
		}
		s.bumpDAG()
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
		s.bumpDAG()
		return
	}
	d.saving = true
	s.bumpDAG()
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
		s.bumpDAG()
	})
}

func (s *desktop) createBlankDAGWorkflow() {
	d := &s.workbench.dag
	wrx := s.wbRx()
	id := fmt.Sprintf("tpl_%d", time.Now().Unix()%100000)
	name := fmt.Sprintf("自定义模板 %s", time.Now().Format("15:04"))
	if !s.isZH() {
		name = fmt.Sprintf("Custom Flow %s", time.Now().Format("15:04"))
	}
	d.workflow = tern.BlankDAGWorkflow(id, name)
	d.loadedTemplateID = id
	s.workbench.dagTemplate = id
	wrx.dagTemplate.Set(id)
	d.selectedNodeID = "n1"
	d.selectedEdgeIdx = -1
	d.needsFit = true
	if d.lastCanvasRect.W > 60 && d.lastCanvasRect.H > 60 {
		s.fitAndCenterDAGCanvas(d.lastCanvasRect)
	}
	s.saveDAGWorkflow(true)
}

func (s *desktop) duplicateDAGWorkflow() {
	d := &s.workbench.dag
	wrx := s.wbRx()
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
	wrx.dagTemplate.Set(cp.ID)
	s.saveDAGWorkflow(true)
}

func (s *desktop) deleteOrResetDAGWorkflow() {
	d := &s.workbench.dag
	wrx := s.wbRx()
	delID := d.workflow.ID
	if delID == "" {
		return
	}
	d.selectedNodeID = ""
	d.selectedEdgeIdx = -1
	if s.writes == nil || !s.connected {
		if wf, ok := tern.BuiltinDAGWorkflow(delID); ok {
			d.workflow = wf
		} else {
			d.workflow, _ = tern.BuiltinDAGWorkflow("pr_merge")
			kept := make([]app.DAGWorkflowMeta, 0, len(d.workflows))
			for _, m := range d.workflows {
				if m.ID != delID {
					kept = append(kept, m)
				}
			}
			d.workflows = kept
		}
		d.loadedTemplateID = d.workflow.ID
		s.workbench.dagTemplate = d.workflow.ID
		wrx.dagTemplate.Set(d.workflow.ID)
		d.needsFit = true
		if d.lastCanvasRect.W > 60 && d.lastCanvasRect.H > 60 {
			s.fitAndCenterDAGCanvas(d.lastCanvasRect)
		}
		s.bumpDAG()
		return
	}
	var out app.DAGStudioState
	s.call("dag.workflow.delete", app.DAGDeleteParams{ID: delID}, &out, func(err error) {
		if err == nil {
			d.workflow = out.Workflow
			d.loadedTemplateID = out.Workflow.ID
			s.workbench.dagTemplate = out.Workflow.ID
			wrx.dagTemplate.Set(out.Workflow.ID)
			if len(out.Workflows) > 0 {
				d.workflows = out.Workflows
				s.workbench.ternStatus.Workflows = out.Workflows
			}
			d.needsFit = true
			if d.lastCanvasRect.W > 60 && d.lastCanvasRect.H > 60 {
				s.fitAndCenterDAGCanvas(d.lastCanvasRect)
			}
			if s.isZH() {
				s.pushSaveToast("已删除 / 重置模板")
			} else {
				s.pushSaveToast("Template deleted / reset")
			}
		}
		s.bumpDAG()
	})
}

func (s *desktop) addDAGNodeFromPlugin(np app.DAGNodePlugin) {
	d := &s.workbench.dag
	wrx := s.wbRx()
	d.addMenuOpen = false
	wrx.dagAddMenuOpen.Set(false)
	d.locked = false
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
	d.dirty = true
	d.needsFit = true
	if d.lastCanvasRect.W > 60 && d.lastCanvasRect.H > 60 {
		s.fitAndCenterDAGCanvas(d.lastCanvasRect)
	}
	s.saveDAGWorkflow(false)
}

func (s *desktop) fitAndCenterDAGCanvas(canvasRect ui.Rect) {
	d := &s.workbench.dag
	if len(d.workflow.Nodes) == 0 {
		d.scale = 1.0
		d.panX = 0
		d.panY = 0
		d.needsFit = false
		s.bumpDAG()
		return
	}
	if canvasRect.W < 80 || canvasRect.H < 80 {
		return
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
	d.scale = sc
	d.panX = float32(math.Round(float64((canvasRect.W-graphW*sc)*0.5 - minX*sc)))
	d.panY = float32(math.Round(float64(padTop + (availH-graphH*sc)*0.5 - minY*sc)))
	d.needsFit = false
	s.bumpDAG()
}

func (s *desktop) zoomDAGCanvasAt(newScale, anchorSX, anchorSY float32) {
	d := &s.workbench.dag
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
	s.bumpDAGCanvas()
}

func (s *desktop) launchSingleDAGNode(n app.DAGNode) {
	d := &s.workbench.dag
	if d.launchingNode {
		return
	}
	if s.writes == nil || !s.connected {
		d.launchOK = true
		d.launchMsg = fmt.Sprintf("已模拟启动节点 [%s]", n.Title)
		s.bumpDAG()
		s.spawnTernAgentTab(n.Runner, "DAG · "+n.Title, n.Prompt)
		return
	}
	d.launchingNode = true
	d.launchMsg = ""
	s.bumpDAG()
	var out app.DAGLaunchNodeResult
	s.call("dag.node.launch", app.DAGLaunchNodeParams{
		ProjectID: s.activeBoardProjectID(),
		Title:     n.Title,
		Colors:    s.prefs.TerminalAppearance.resolve(s.palPeek()).defaultColors(),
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
			s.bumpDAG()
			return
		}
		d.launchOK = out.OK
		d.launchMsg = out.Message
		if out.OK && out.BlockID != "" {
			s.workbench.lastSeenSpawnBlk = out.BlockID
			s.workbench.activeBlockID = out.BlockID
			s.wbRx().activeBlockID.Set(out.BlockID)
			s.refreshTernStatus()
		}
		s.bumpDAG()
	})
}

func (s *desktop) ensureDAGDSLEditor() {
	d := &s.workbench.dag
	raw, _ := json.MarshalIndent(d.workflow, "", "  ")
	text := string(raw) + "\n"
	buf := editor.NewBuffer(text)
	buf.SetLanguage(editor.LanguageFor("workflow.json"))
	d.dslEditor = &editor.State{
		Buffer:   buf,
		Font:     editor.Font{Family: s.codeFontFamily(), Size: 12.5},
		SoftWrap: false,
	}
}

func (s *desktop) openDAGDSLMode() {
	d := &s.workbench.dag
	wrx := s.wbRx()
	s.ensureDAGDSLEditor()
	d.dslErr = ""
	d.dslMode = true
	wrx.dagDSLMode.Set(true)
	s.bumpDAG()
}

func (s *desktop) formatDAGDSLEditor() {
	d := &s.workbench.dag
	if d.dslEditor == nil || d.dslEditor.Buffer == nil {
		return
	}
	var parsed any
	if err := json.Unmarshal([]byte(d.dslEditor.Buffer.String()), &parsed); err != nil {
		d.dslErr = "JSON: " + err.Error()
		s.bumpDAG()
		return
	}
	pretty, err := json.MarshalIndent(parsed, "", "  ")
	if err != nil {
		d.dslErr = err.Error()
		s.bumpDAG()
		return
	}
	buf := editor.NewBuffer(string(pretty) + "\n")
	buf.SetLanguage(editor.LanguageFor("workflow.json"))
	d.dslEditor.Buffer = buf
	d.dslEditor.Refresh()
	d.dslErr = ""
	s.bumpDAG()
}

func (s *desktop) applyDAGDSLEditor() {
	d := &s.workbench.dag
	wrx := s.wbRx()
	if d.dslEditor == nil || d.dslEditor.Buffer == nil {
		return
	}
	var parsed app.DAGWorkflow
	if err := json.Unmarshal([]byte(d.dslEditor.Buffer.String()), &parsed); err != nil {
		d.dslErr = "JSON: " + err.Error()
		s.bumpDAG()
		return
	}
	if len(parsed.Nodes) == 0 {
		if s.isZH() {
			d.dslErr = "缺少 nodes 数组或节点为空"
		} else {
			d.dslErr = "nodes array is empty"
		}
		s.bumpDAG()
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
	wrx.dagTemplate.Set(parsed.ID)
	d.selectedNodeID = ""
	d.selectedEdgeIdx = -1
	d.dslErr = ""
	d.dslMode = false
	wrx.dagDSLMode.Set(false)
	d.needsFit = true
	if d.lastCanvasRect.W > 60 && d.lastCanvasRect.H > 60 {
		s.fitAndCenterDAGCanvas(d.lastCanvasRect)
	}
	s.saveDAGWorkflow(true)
}

// wbGhostIconBtn renders a 26×26 reactive ghost icon button with tooltip for Workbench/DAG toolbars.
func (s *desktop) wbGhostIconBtn(
	key string,
	tip func() string,
	icon func() *ui.SVG,
	active func() bool,
	danger bool,
) ui.Element {
	hovered := ui.NewSignal(false)
	isActive := func() bool {
		if active != nil {
			return active()
		}
		return false
	}
	btn := ui.ButtonBase().Key(key).Label(tip).Style(
		style.Width(26), style.Height(26), style.Radius(7),
		style.Align(style.Center), style.Justify(style.Center),
		style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			if danger {
				bg := style.Transparent
				if hovered.Get() {
					bg = p.DangerSurface
				}
				return style.Of(style.Background(bg), p.TransitionAttr)
			}
			if isActive() {
				return style.Of(
					style.Background(p.AccentSurface),
					style.BorderWidth(1),
					style.BorderColor(p.Accent.Alpha(0.45)),
					p.TransitionAttr,
				)
			}
			bg := style.Transparent
			if hovered.Get() {
				bg = p.SurfaceHover
			}
			return style.Of(style.Background(bg), style.BorderWidth(0), p.TransitionAttr)
		}),
	)
	btn.OnHover(func(in bool) { hovered.Set(in) })
	btn.Children(func() {
		ui.Dynamic(func() {
			ic := icon()
			if ic == nil {
				return
			}
			ui.Icon(ic).Style(
				style.FontSize(12.5),
				style.TextColor(func() style.Color {
					p := s.pal()
					if danger {
						if hovered.Get() {
							return p.Danger
						}
						return p.IconMuted
					}
					if isActive() {
						return p.Accent
					}
					if hovered.Get() {
						return p.Text
					}
					return p.IconMuted
				}),
			)
		})
	})
	overlay.Tooltip(btn, tip, overlay.TooltipProps{})
	return btn
}

// ══════════════════════════════════════════════════════════════════════════════
// NATIVE GPU TEMPLATE STUDIO (Canvas + Floating Glass Toolbars + Inspector)
// ══════════════════════════════════════════════════════════════════════════════

func (s *desktop) renderNativeDAGTemplateStudio() {
	s.ensureDAGStudioDefaults()
	d := &s.workbench.dag
	wrx := s.wbRx()

	// Keyboard shortcuts guarded at invocation time via ui.Current().FocusTakesText().
	ui.Shortcut(ui.Cmd, ui.KeyS, func() {
		if ui.Current().FocusTakesText() {
			return
		}
		if d.dslMode {
			s.applyDAGDSLEditor()
		} else {
			s.saveDAGWorkflow(true)
		}
	})
	ui.Shortcut(ui.Cmd, ui.Key0, func() {
		if ui.Current().FocusTakesText() || d.dslMode {
			return
		}
		s.fitAndCenterDAGCanvas(d.lastCanvasRect)
	})
	deleteEntity := func() {
		if ui.Current().FocusTakesText() || d.dslMode || d.locked {
			return
		}
		if d.selectedNodeID != "" || d.selectedEdgeIdx >= 0 {
			s.deleteSelectedDAGEntity()
		}
	}
	ui.Shortcut(0, ui.KeyDelete, deleteEntity)
	ui.Shortcut(0, ui.KeyBackspace, deleteEntity)

	isDSL := func() bool {
		_ = wrx.dagRev.Get()
		return wrx.dagDSLMode.Get() || d.dslMode
	}

	ui.Show(isDSL, func() {
		// JSON DSL Editor full overlay view (native Zed-style editor.View!)
		s.renderNativeDAGDSLPane()
	}, func() {
		hasInspector := func() bool {
			_ = wrx.dagRev.Get()
			return d.selectedNodeID != "" || (d.selectedEdgeIdx >= 0 && d.selectedEdgeIdx < len(d.workflow.Edges))
		}

		ui.Row().Key("dag-template-split").Style(style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0)).Children(func() {
			// Left/Main Area: Infinite Native GPU Canvas + Floating Glass Controls
			stage := ui.Box().Key("dag-canvas-host").Style(style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip))
			stage.Children(func() {
				s.renderNativeDAGCanvas()
				s.renderDAGFloatingTopToolbar()
				s.renderDAGValidationOverlay()
				s.renderDAGRunFloatingBanner()
				s.renderDAGHumanGateOverlay()
				s.renderDAGFloatingBottomControls()
				s.renderDAGTrustConfirmDialog()
				s.renderDAGCanvasContextMenu()
			})

			// Right Area: Smooth Node / Edge Inspector Panel
			ui.Show(hasInspector, func() {
				s.renderDAGInspectorPanel()
			})
		})
	})
}

func (s *desktop) renderNativeDAGDSLPane() {
	d := &s.workbench.dag
	wrx := s.wbRx()
	if d.dslEditor == nil {
		s.ensureDAGDSLEditor()
	}

	ui.Effect(func() {
		p := s.pal()
		native := ui.Current().Theme()
		if d.dslEditor == nil {
			return
		}
		d.dslEditor.Font.Family = p.CodeFont
		edTheme := p.editorTheme(native)
		edTheme.Background = p.CodeBg
		edTheme.ActiveLine = p.Accent.Alpha(0.06)
		d.dslEditor.Theme = edTheme
		d.dslEditor.Refresh()
	})

	ui.Column().Key("dag-dsl-root").Style(style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0)).Children(func() {
		ui.Row().Style(
			style.Width(style.Fill), style.Height(42), style.Padding(0, 14), style.Gap(8),
			style.Align(style.Center), style.NoShrink(true),
			style.Background(func() style.Color { return s.pal().Surface.Alpha(0.65) }),
			style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
			style.BorderWidth(0, 0, 1, 0),
		).Children(func() {
			s.renderDAGModeSwitch()
			ui.Icon(kubai.Code()).Style(style.FontSize(13.5), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
			ui.Text(func() string {
				if s.isZH() {
					return "模板 JSON DSL 源码"
				}
				return "Workflow JSON DSL"
			}).Style(
				style.FontSize(12.5), style.FontWeight(630),
				style.TextColor(func() style.Color { return s.pal().Text }),
				style.MinWidth(0), style.Shrink(1), style.SingleLine(true), style.Ellipsis("…"),
			)
			ui.Dynamic(func() {
				_ = wrx.dagRev.Get()
				if d.dslErr != "" {
					nebulaStatusPill(d.dslErr, s.pal().Danger)
				}
			})
			ui.Spacer()
			lobeBtn(s.pal, "dag-dsl-format", func() string {
				if s.isZH() {
					return "格式化"
				}
				return "Format"
			}, btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    kubai.AlignLeft(),
			}).OnClick(s.formatDAGDSLEditor)
			lobeBtn(s.pal, "dag-dsl-apply", func() string {
				if s.isZH() {
					return "应用到画布并保存"
				}
				return "Apply & Save"
			}, btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Check(),
			}).OnClick(s.applyDAGDSLEditor)
		})

		editor.View(d.dslEditor).Key("dag-dsl-editor").Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	})
}

func (s *desktop) renderDAGModeSwitch() {
	d := &s.workbench.dag
	wrx := s.wbRx()
	mode := 0
	if d.dslMode {
		mode = 1
	}
	modeSig := ui.NewSignal(mode)
	ui.Watch(wrx.dagDSLMode.Get, func(cur, _ bool) {
		want := 0
		if cur {
			want = 1
		}
		if modeSig.Peek() != want {
			modeSig.Set(want)
		}
	})
	ui.Watch(modeSig.Get, func(cur, prev int) {
		if cur == prev {
			return
		}
		if cur == 1 {
			if !d.dslMode {
				s.openDAGDSLMode()
			}
		} else {
			if d.dslMode {
				d.dslMode = false
				d.dslErr = ""
				wrx.dagDSLMode.Set(false)
				s.bumpDAG()
			}
		}
	})
	ui.DynamicOn(func() bool { return s.isZH() }, func(zh bool) {
		choices := []glassChoice{
			{label: "Canvas", icon: kubai.GitFork()},
			{label: "JSON", icon: kubai.Code()},
		}
		if zh {
			choices[0].label = "画布"
			choices[1].label = "DSL"
		}
		glassSegmentedChoices(s.pal, "dag-view-mode", modeSig, choices)
	})
}

func (s *desktop) renderDAGFloatingTopToolbar() {
	d := &s.workbench.dag
	wrx := s.wbRx()

	nameSig := ui.NewSignal(d.workflow.Name)
	ui.Watch(wrx.dagRev.Get, func(_, _ uint64) {
		if nameSig.Peek() != d.workflow.Name {
			nameSig.Set(d.workflow.Name)
		}
	})
	ui.Watch(wrx.dagAddMenuOpen.Get, func(cur, _ bool) {
		d.addMenuOpen = cur
	})

	bar := ui.Row().Key("dag-float-top-bar").Style(
		style.Position(style.Absolute), style.Left(14), style.Top(12), style.ZIndex(10),
		style.Height(36), style.Padding(0, 8), style.Gap(6), style.Radius(radiusShell),
		style.Align(style.Center),
		style.Background(func() style.Color { return s.pal().PanelOpaque }),
		style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Border }),
		style.Dynamic(func() style.Attr {
			return style.Shadow(style.BoxShadow{X: 0, Y: 8, Blur: 24, Spread: 0, Color: s.pal().Shadow.Alpha(0.22)})
		}),
	)
	bar.Children(func() {
		s.renderDAGModeSwitch()

		ui.Box().Style(style.Width(1), style.Height(16), style.Background(func() style.Color { return s.pal().BorderSubtle }), style.NoShrink(true))

		// Inline Editable Template Name
		nameBox := ui.Row().Style(style.Width(168), style.Height(25), style.Padding(0, 8), style.Align(style.Center))
		styleGlassField(nameBox, s.pal, nil)
		namePH := func() string {
			if s.isZH() {
				return "编排模板名称"
			}
			return "Template name"
		}
		nameBox.Children(func() {
			in := glassTextInput(s.pal, nameSig)
			in.Placeholder(namePH)
			in.OnChange(func() {
				d.workflow.Name = nameSig.Peek()
				d.dirty = true
				s.bumpDAGCanvas()
			})
			in.OnSubmit(func() {
				d.workflow.Name = nameSig.Peek()
				s.saveDAGWorkflow(true)
			})
			in.Key("dag-tpl-name-in").Label(namePH).FocusRing(false).Style(
				style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
				style.Grow(1), style.MinWidth(0), style.FontSize(11.5), style.FontWeight(600),
				style.TextColor(func() style.Color { return s.pal().Text }),
			)
		})

		// + Add Node from Plugin Library Popover
		addLbl := func() string {
			if s.isZH() {
				return "添加节点"
			}
			return "Add Node"
		}
		addHov := ui.NewSignal(false)
		addBtn := ui.ButtonBase().Key("dag-add-node-btn").Label(addLbl).Style(
			style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(radiusControl),
			style.Align(style.Center), style.NoShrink(true),
			style.BorderWidth(1), style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				if addHov.Get() || wrx.dagAddMenuOpen.Get() {
					return style.Of(style.Background(p.SurfaceHover), style.BorderColor(p.Accent.Alpha(0.5)))
				}
				return style.Of(style.Background(p.SurfaceRaised), style.BorderColor(p.Border))
			}),
		)
		addBtn.OnHover(func(in bool) { addHov.Set(in) })
		addBtn.Children(func() {
			ui.Icon(kubai.Plus()).Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
			ui.Text(addLbl).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
			ui.Icon(kubai.ChevronDown()).Style(style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
		})
		liquidPopover("dag-add-node-pop", addBtn, wrx.dagAddMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
			ui.Column().Style(style.Width(300), style.Gap(3)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "从节点插件库添加"
					}
					return "Node Plugin Library"
				}).Style(style.FontSize(11), style.FontWeight(620), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Padding(2, 8, 4, 8))
				ui.ScrollView().Key("dag-add-node-scroll").Style(style.MaxHeight(320), style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0)).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
						ui.Dynamic(func() {
							_ = wrx.dagRev.Get()
							for _, plug := range d.plugins {
								np := plug
								row := ui.ButtonBase().Key("dag-pal-"+np.ID).Label(np.Name).Style(
									style.Width(style.Fill), style.Padding(7, 8), style.Gap(8), style.Radius(8),
									style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										return style.Hover(style.Background(s.pal().SurfaceHover))
									}),
								)
								row.Children(func() {
									ui.Box().Style(
										style.Width(24), style.Height(24), style.Radius(6.5),
										style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
										style.BorderWidth(1),
										style.Dynamic(func() style.Attr {
											vis := resolveDAGKindVisual(np.Category, s.pal())
											return style.Of(style.Background(vis.color.Alpha(0.14)), style.BorderColor(vis.color.Alpha(0.32)))
										}),
									).Children(func() {
										vis0 := resolveDAGKindVisual(np.Category, s.palPeek())
										ui.Icon(vis0.icon).Style(style.FontSize(12.5), style.TextColor(func() style.Color {
											return resolveDAGKindVisual(np.Category, s.pal()).color
										}))
									})
									ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
										ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Align(style.Center)).Children(func() {
											ui.Text(np.Name).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
											ui.Row().Style(
												style.Height(16), style.Padding(0, 5), style.Radius(4.5),
												style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
												style.Background(func() style.Color {
													return resolveDAGKindVisual(np.Category, s.pal()).color.Alpha(0.14)
												}),
											).Children(func() {
												vis0 := resolveDAGKindVisual(np.Category, s.palPeek())
												ui.Text(vis0.label).Style(style.FontSize(9.5), style.FontWeight(640), style.TextColor(func() style.Color {
													return resolveDAGKindVisual(np.Category, s.pal()).color
												}), style.SingleLine(true))
											})
										})
										if np.Description != "" {
											ui.Text(np.Description).Style(style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true), style.Ellipsis("…"))
										}
									})
								}).OnClick(func() {
									s.addDAGNodeFromPlugin(np)
								})
							}
						})
					})
				})
				ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Margin(3, 6), style.Background(func() style.Color { return s.pal().BorderSubtle }))
				newPlugLbl := func() string {
					if s.isZH() {
						return "+ 去节点编辑器新建插件 →"
					}
					return "+ Create custom node plugin →"
				}
				jumpRow := ui.ButtonBase().Key("dag-pal-new-plugin").Label(newPlugLbl).Style(
					style.Width(style.Fill), style.Padding(7, 8), style.Gap(6), style.Radius(8),
					style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						return style.Hover(style.Background(s.pal().AccentSurface))
					}),
				)
				jumpRow.Children(func() {
					ui.Icon(kubai.Blocks()).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
					ui.Text(newPlugLbl).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
				}).OnClick(func() {
					d.addMenuOpen = false
					wrx.dagAddMenuOpen.Set(false)
					s.workbench.dagSubTab = 1
					wrx.dagSubTab.Set(1)
					s.bumpDAG()
				})
			})
		})

		// Auto-Layout Button
		s.wbGhostIconBtn("dag-auto-layout", func() string {
			if s.isZH() {
				return "自动排版"
			}
			return "Auto Layout"
		}, func() *ui.SVG { return kubai.WandSparkles() }, nil, false).OnClick(s.autoLayoutDAGWorkflow)

		// Duplicate / Reset / Delete actions
		s.wbGhostIconBtn("dag-dup-tpl", func() string {
			if s.isZH() {
				return "另存为副本"
			}
			return "Duplicate template"
		}, func() *ui.SVG { return kubai.Copy() }, nil, false).OnClick(s.duplicateDAGWorkflow)

		s.wbGhostIconBtn("dag-del-tpl", func() string {
			if s.isZH() {
				return "重置 / 删除当前模板"
			}
			return "Reset / Delete template"
		}, func() *ui.SVG { return kubai.Trash2() }, nil, false).OnClick(s.deleteOrResetDAGWorkflow)

		ui.Box().Style(style.Width(1), style.Height(16), style.Background(func() style.Color { return s.pal().BorderSubtle }), style.NoShrink(true))

		// Save button with live dirty dot
		saveLbl := func() string {
			if s.isZH() {
				return "保存"
			}
			return "Save"
		}
		isDirty := func() bool {
			_ = wrx.dagRev.Get()
			_ = wrx.dagCanvasRev.Get()
			return d.dirty
		}
		saveHov := ui.NewSignal(false)
		saveBtn := ui.ButtonBase().Key("dag-save-tpl").Label(saveLbl).Style(
			style.Height(25), style.Padding(0, 9), style.Gap(5), style.Radius(7),
			style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				if isDirty() {
					return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)), p.TransitionAttr)
				}
				if saveHov.Get() {
					return style.Of(style.Background(p.SurfaceHover), style.BorderColor(p.Border), p.TransitionAttr)
				}
				return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle), p.TransitionAttr)
			}),
		)
		saveBtn.OnHover(func(in bool) { saveHov.Set(in) })
		saveBtn.Children(func() {
			ui.Show(isDirty, func() {
				ui.Box().Style(style.Width(5.5), style.Height(5.5), style.Radius(3), style.Background(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
			}, func() {
				ui.Icon(kubai.Save()).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().IconMuted }), style.NoShrink(true))
			})
			ui.Text(saveLbl).Style(
				style.FontSize(11.5), style.FontWeight(590),
				style.TextColor(func() style.Color {
					if isDirty() {
						return s.pal().Accent
					}
					return s.pal().Text
				}),
				style.SingleLine(true),
			)
		}).OnClick(func() { s.saveDAGWorkflow(true) })
	})
}

func (s *desktop) renderDAGFloatingBottomControls() {
	d := &s.workbench.dag
	wrx := s.wbRx()

	bar := ui.Row().Key("dag-float-bottom-bar").Style(
		style.Position(style.Absolute), style.Left(14), style.Bottom(14), style.ZIndex(10),
		style.Height(34), style.Padding(0, 7), style.Gap(4), style.Radius(10),
		style.Align(style.Center),
		style.Background(func() style.Color { return s.pal().PanelOpaque }),
		style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Border }),
		style.Dynamic(func() style.Attr {
			return style.Shadow(style.BoxShadow{X: 0, Y: 8, Blur: 22, Spread: 0, Color: s.pal().Shadow.Alpha(0.20)})
		}),
	)
	bar.Children(func() {
		s.wbGhostIconBtn("dag-ctrl-fit", func() string {
			if s.isZH() {
				return "自动居中适应画布"
			}
			return "Fit to canvas (⌘0)"
		}, func() *ui.SVG { return kubai.LocateFixed() }, nil, false).OnClick(func() {
			s.fitAndCenterDAGCanvas(d.lastCanvasRect)
		})

		isLocked := func() bool {
			_ = wrx.dagRev.Get()
			_ = wrx.dagCanvasRev.Get()
			return d.locked
		}
		s.wbGhostIconBtn("dag-ctrl-lock", func() string {
			if s.isZH() {
				if isLocked() {
					return "已锁定拖拽（点击解锁）"
				}
				return "允许拖拽（点击锁定）"
			}
			return "Lock canvas dragging"
		}, func() *ui.SVG {
			if isLocked() {
				return kubai.Lock()
			}
			return kubai.Unlock()
		}, isLocked, false).OnClick(func() {
			d.locked = !d.locked
			s.bumpDAGCanvas()
		})

		ui.Box().Style(style.Width(1), style.Height(15), style.Background(func() style.Color { return s.pal().BorderSubtle }), style.NoShrink(true))

		s.wbGhostIconBtn("dag-ctrl-zoom-out", func() string {
			if s.isZH() {
				return "缩小"
			}
			return "Zoom out"
		}, func() *ui.SVG { return kubai.ZoomOut() }, nil, false).OnClick(func() {
			s.zoomDAGCanvasAt(d.scale/1.15, d.lastCanvasRect.W*0.5, d.lastCanvasRect.H*0.5)
		})

		pctBtn := ui.ButtonBase().Key("dag-ctrl-zoom-pct").Label("Reset zoom to 100%").Style(
			style.Height(24), style.MinWidth(42), style.Padding(0, 5), style.Radius(6),
			style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr {
				return style.Hover(style.Background(s.pal().SurfaceHover))
			}),
		)
		pctBtn.Children(func() {
			ui.Text(func() string {
				_ = wrx.dagCanvasRev.Get()
				_ = wrx.dagRev.Get()
				return fmt.Sprintf("%d%%", int(math.Round(float64(d.scale*100))))
			}).Style(
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(580),
				style.TextColor(func() style.Color { return s.pal().TextMuted }),
				style.SingleLine(true),
			)
		}).OnClick(func() {
			s.zoomDAGCanvasAt(1.0, d.lastCanvasRect.W*0.5, d.lastCanvasRect.H*0.5)
		})

		s.wbGhostIconBtn("dag-ctrl-zoom-in", func() string {
			if s.isZH() {
				return "放大"
			}
			return "Zoom in"
		}, func() *ui.SVG { return kubai.ZoomIn() }, nil, false).OnClick(func() {
			s.zoomDAGCanvasAt(d.scale*1.15, d.lastCanvasRect.W*0.5, d.lastCanvasRect.H*0.5)
		})

		ui.Box().Style(style.Width(1), style.Height(15), style.Background(func() style.Color { return s.pal().BorderSubtle }), style.NoShrink(true))

		ui.Text(func() string {
			_ = wrx.dagRev.Get()
			if s.isZH() {
				return fmt.Sprintf("%d 节点 · %d 连线", len(d.workflow.Nodes), len(d.workflow.Edges))
			}
			return fmt.Sprintf("%d nodes · %d edges", len(d.workflow.Nodes), len(d.workflow.Edges))
		}).Style(
			style.FontFeatures("tnum"), style.FontSize(10.5),
			style.TextColor(func() style.Color { return s.pal().TextSubtle }),
			style.Padding(0, 5), style.SingleLine(true),
		)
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
	hitR2 := dagPortHitR / max(sc, 0.5)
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

	// 4. Edges (cubic bezier curve distance + midpoint pill rect).
	nodeByID := make(map[string]app.DAGNode, len(d.workflow.Nodes))
	for _, n := range d.workflow.Nodes {
		nodeByID[n.ID] = n
	}
	edgeThresh := clampF32(11.0/max(sc, 0.5), 8, 20)
	edgeThresh2 := edgeThresh * edgeThresh
	bestEdge := -1
	bestDist2 := edgeThresh2
	for idx, e := range d.workflow.Edges {
		a, okA := nodeByID[e.From]
		b, okB := nodeByID[e.To]
		if !okA || !okB {
			continue
		}
		x1, y1 := dagOutputPortPos(a, e.FromPort)
		if e.FromPort == "" && e.Label != "" {
			x1, y1 = dagOutputPortPos(a, e.Label)
		}
		x2, y2 := dagInputPortPos(b)
		c1x, c1y, c2x, c2y := dagEdgeControlPoints(x1, y1, x2, y2)

		// Check midpoint label pill box first.
		mx, my := cubicBezierPoint(x1, y1, c1x, c1y, c2x, c2y, x2, y2, 0.5)
		if e.Label != "" && absF32(wx-mx) <= 44 && absF32(wy-my) <= 13 {
			return "edge", "", "", idx
		}
		px, py := x1, y1
		const segs = 20
		for k := 1; k <= segs; k++ {
			t := float32(k) / float32(segs)
			nx, ny := cubicBezierPoint(x1, y1, c1x, c1y, c2x, c2y, x2, y2, t)
			d2 := pointToSegmentDistSq(wx, wy, px, py, nx, ny)
			if d2 < bestDist2 {
				bestDist2 = d2
				bestEdge = idx
			}
			px, py = nx, ny
		}
	}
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
	d.panX = d.lastCanvasRect.W*0.5 - wx*d.scale
	d.panY = d.lastCanvasRect.H*0.5 - wy*d.scale
	s.bumpDAGCanvas()
}

func (s *desktop) renderNativeDAGCanvas() {
	d := &s.workbench.dag
	wrx := s.wbRx()

	canvas := ui.Box().Key("dag-native-canvas").Focusable().Style(
		style.Position(style.Absolute), style.Left(0), style.Top(0), style.Right(0), style.Bottom(0),
		style.Cursor(func() style.CursorShape {
			_ = wrx.dagCanvasRev.Get()
			_ = wrx.dagRev.Get()
			switch {
			case d.gesture == dagGesturePan:
				return style.CursorGrabbing
			case d.gesture == dagGestureConnect || d.hoveredOutNodeID != "":
				return style.CursorCrosshair
			case d.gesture == dagGestureNodeDrag:
				return style.CursorGrabbing
			case d.hoveredNodeID != "" || d.hoveredEdgeIdx >= 0:
				if d.locked {
					return style.CursorPointer
				}
				return style.CursorGrab
			case !d.locked:
				return style.CursorGrab
			default:
				return style.CursorDefault
			}
		}),
	)

	// Track canvas layout box and run deferred initial fit once real bounds arrive.
	canvasSz := canvas.Size()
	ui.Watch(canvasSz.Get, func(sz, _ ui.Size) {
		rNow := canvas.LayoutBounds()
		if rNow.W <= 0 && sz.Width > 0 {
			rNow = ui.Rect{W: sz.Width, H: sz.Height}
		}
		if rNow.W > 60 && rNow.H > 60 {
			d.lastCanvasRect = rNow
			if d.needsFit {
				s.fitAndCenterDAGCanvas(rNow)
			}
		}
	})

	// Repaint GPU canvas whenever DAG data, camera/hover/drag, palette, or language changes.
	ui.Effect(func() {
		_ = wrx.dagCanvasRev.Get()
		_ = wrx.dagRev.Get()
		_ = s.pal()
		_ = s.isZH()
		_ = canvasSz.Get()
		canvas.Repaint()
	})

	// Wheel / touchpad scroll zoom
	canvas.OnScroll(func(ev ui.ScrollEvent) bool {
		if d.locked {
			return true
		}
		factor := float32(math.Exp(float64(-ev.DY * 0.0018)))
		s.zoomDAGCanvasAt(d.scale*factor, ev.X, ev.Y)
		return true
	})

	// Trackpad pinch zoom
	canvas.OnPinch(func(ev ui.Pinch) {
		if d.locked {
			return
		}
		s.zoomDAGCanvasAt(d.scale*ev.Scale, ev.X, ev.Y)
	})

	// Idle pointer hover tracking (no button pressed)
	canvas.OnPointerMove(func(x, y float32) {
		if d.gesture != dagGestureNone {
			return
		}
		hitKind, hitNode, hitPort, hitEdge := s.hitTestDAGCanvas(x, y)
		prevNode := d.hoveredNodeID
		prevEdge := d.hoveredEdgeIdx
		prevOutNode := d.hoveredOutNodeID
		prevOutPort := d.hoveredOutPort
		prevInNode := d.hoveredInNodeID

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
		if d.hoveredNodeID != prevNode || d.hoveredEdgeIdx != prevEdge ||
			d.hoveredOutNodeID != prevOutNode || d.hoveredOutPort != prevOutPort ||
			d.hoveredInNodeID != prevInNode {
			s.bumpDAGCanvas()
		}
	})

	canvas.OnHover(func(in bool) {
		if !in && d.gesture == dagGestureNone {
			if d.hoveredNodeID != "" || d.hoveredEdgeIdx != -1 || d.hoveredOutNodeID != "" || d.hoveredInNodeID != "" {
				d.hoveredNodeID = ""
				d.hoveredEdgeIdx = -1
				d.hoveredOutNodeID = ""
				d.hoveredOutPort = ""
				d.hoveredInNodeID = ""
				s.bumpDAGCanvas()
			}
		}
	})

	// Unified GPU Canvas Pointer Press / Drag / Connect / Release state machine
	canvas.OnPointer(func(ev ui.PointerEvent) {
		// Ensure lastCanvasRect is fresh before any hit-test or context menu positioning.
		if b := canvas.LayoutBounds(); b.W > 60 && b.H > 60 {
			d.lastCanvasRect = b
		}
		switch ev.Kind {
		case ui.PointerPress:
			d.addMenuOpen = false
			wrx.dagAddMenuOpen.Set(false)
			d.inspRunnerMenuOpen = false
			wrx.dagInspRunnerMenuOpen.Set(false)
			d.ctxMenuOpen = false
			wrx.dagCtxMenuOpen.Set(false)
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
				wrx.dagCtxMenuOpen.Set(true)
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
				s.bumpDAG()
				return
			}

			// Middle mouse button always pans.
			if ev.Button == 2 && !d.locked {
				d.gesture = dagGesturePan
				d.dragStartX, d.dragStartY = ev.Window.X, ev.Window.Y
				d.dragOrigPanX, d.dragOrigPanY = d.panX, d.panY
				s.bumpDAGCanvas()
				return
			}
			if ev.Button != 0 {
				return
			}

			hitKind, hitNode, hitPort, hitEdge := s.hitTestDAGCanvas(ev.X, ev.Y)
			switch hitKind {
			case "minimap":
				d.gesture = dagGestureMinimap
				s.panToMinimapPoint(ev.X, ev.Y)
				return

			case "out_port":
				if !d.locked {
					d.gesture = dagGestureConnect
					d.connectFromNodeID = hitNode
					d.connectFromPort = hitPort
					d.connectCurX = (ev.X - d.panX) / d.scale
					d.connectCurY = (ev.Y - d.panY) / d.scale
					d.connectSnapNodeID = ""
					s.bumpDAGCanvas()
					return
				}
				d.selectedNodeID = hitNode
				d.selectedEdgeIdx = -1
				s.bumpDAG()
				return

			case "node", "in_port":
				d.selectedNodeID = hitNode
				d.selectedEdgeIdx = -1
				d.launchMsg = ""
				if hitNode == dagMasterNodeID {
					if ev.Clicks >= 2 && d.activeRun != nil && d.activeRun.Caller != nil && strings.TrimSpace(d.activeRun.Caller.ThreadID) != "" {
						d.gesture = dagGestureNone
						s.openDAGNodeThread(d.activeRun.Caller.ThreadID, d.activeRun.Run.ProjectID)
					}
					s.bumpDAG()
					return
				}
				if ev.Clicks >= 2 && d.activeRun != nil {
					d.gesture = dagGestureNone
					s.openDAGNodeByCurrentMode(d.activeRun.Run.ID, hitNode)
					s.bumpDAG()
					return
				}
				if !d.locked {
					for _, n := range d.workflow.Nodes {
						if n.ID == hitNode {
							d.gesture = dagGestureNodeDrag
							d.dragNodeID = hitNode
							d.dragStartX, d.dragStartY = ev.Window.X, ev.Window.Y
							d.dragOrigNodeX, d.dragOrigNodeY = n.X, n.Y
							d.dragMoved = false
							break
						}
					}
				}
				s.bumpDAG()
				return

			case "edge":
				d.selectedNodeID = ""
				d.selectedEdgeIdx = hitEdge
				d.launchMsg = ""
				s.bumpDAG()
				return

			default:
				d.selectedNodeID = ""
				d.selectedEdgeIdx = -1
				d.launchMsg = ""
				if !d.locked {
					d.gesture = dagGesturePan
					d.dragStartX, d.dragStartY = ev.Window.X, ev.Window.Y
					d.dragOrigPanX, d.dragOrigPanY = d.panX, d.panY
				}
				s.bumpDAG()
				return
			}

		case ui.PointerMove:
			switch d.gesture {
			case dagGestureMinimap:
				s.panToMinimapPoint(ev.X, ev.Y)
				return

			case dagGesturePan:
				d.panX = d.dragOrigPanX + (ev.Window.X - d.dragStartX)
				d.panY = d.dragOrigPanY + (ev.Window.Y - d.dragStartY)
				s.bumpDAGCanvas()
				return

			case dagGestureNodeDrag:
				sc := d.scale
				if sc <= 0 {
					sc = 1
				}
				dx := (ev.Window.X - d.dragStartX) / sc
				dy := (ev.Window.Y - d.dragStartY) / sc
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
				s.bumpDAGCanvas()
				return

			case dagGestureConnect:
				sc := d.scale
				if sc <= 0 {
					sc = 1
				}
				wx := (ev.X - d.panX) / sc
				wy := (ev.Y - d.panY) / sc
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
				s.bumpDAGCanvas()
				return
			}

		case ui.PointerRelease, ui.PointerCancel:
			if ev.Button == 1 {
				return
			}
			g := d.gesture
			d.gesture = dagGestureNone
			d.hasGuideX = false
			d.hasGuideY = false
			if ev.Kind == ui.PointerCancel {
				d.connectFromNodeID = ""
				d.connectFromPort = ""
				d.connectSnapNodeID = ""
				s.bumpDAGCanvas()
				return
			}
			switch g {
			case dagGestureNodeDrag:
				if d.dragMoved {
					d.dirty = true
					s.saveDAGWorkflow(false)
				} else {
					s.bumpDAGCanvas()
				}
				return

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
						s.bumpDAG()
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
							s.bumpDAG()
						} else {
							d.cyclePromptEdgeIdx = -1
							s.saveDAGWorkflow(false)
						}
					}
				} else {
					s.bumpDAGCanvas()
				}
				d.connectFromNodeID = ""
				d.connectFromPort = ""
				d.connectSnapNodeID = ""
				return

			default:
				s.bumpDAGCanvas()
			}
		}
	})

	// ── Pure Native GPU Vector Painting Pass (strictly .Peek() / s.palPeek() — zero tracked reads!) ──
	canvas.Draw(func(pt *ui.Painter, r ui.Rect) {
		if r.W <= 2 || r.H <= 2 {
			return
		}
		p := s.palPeek()
		zh := ui.Untrack(s.isZH)
		pt.Clip(r, 0, func() {
			s.paintDAGCanvasBackdropAndGrid(pt, r, p)
			s.paintDAGWorldLayer(pt, r, p, zh)
			if r.W > 360 && r.H > 220 && len(d.workflow.Nodes) > 0 {
				s.paintDAGMinimap(pt, r, p)
			}
		})
	})
}

func (s *desktop) paintDAGCanvasBackdropAndGrid(pt *ui.Painter, r ui.Rect, p palette) {
	d := &s.workbench.dag
	// Rich, theme-native studio backdrop (opaque deep cosmic dark or crisp luminous light)
	// without mixing translucent white Surface RGB channels into dark mode.
	var bgTop, bgBot style.Color
	if p.Dark {
		bgTop = p.Canvas
		bgBot = p.Bg2
		if bgBot.A == 0 {
			bgBot = p.Canvas
		}
	} else {
		bgTop = p.Canvas.Mix(style.Hex("#FFFFFF"), 0.55)
		bgBot = p.Bg2.Mix(style.Hex("#FFFFFF"), 0.45)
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

	dotCol := style.RGBA(255, 255, 255, 0.085)
	majorCol := style.RGBA(255, 255, 255, 0.165)
	if !p.Dark {
		dotCol = style.RGBA(46, 42, 92, 0.14)
		majorCol = style.RGBA(46, 42, 92, 0.25)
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

func (s *desktop) paintDAGWorldLayer(pt *ui.Painter, r ui.Rect, p palette, zh bool) {
	d := &s.workbench.dag
	sc := d.scale
	if sc <= 0 {
		sc = 1
	}

	// MyGo Matrix.Then applies t first, then next: scale first, then translate.
	worldTransform := ui.Scaling(sc, sc).Then(ui.Translation(r.X+d.panX, r.Y+d.panY))
	pt.Transform(worldTransform.Around(0, 0), func() {
		nodeByID := make(map[string]app.DAGNode, len(d.workflow.Nodes))
		for _, n := range d.workflow.Nodes {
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
		if hasMaster {
			masterCol := style.Hex("#6366F1")
			if p.Dark {
				masterCol = style.Hex("#A5B4FC")
			}
			dispatchLbl := "dispatch"
			if zh {
				dispatchLbl = "主控调度"
			}
			mx1 := masterR.X + masterR.W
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

		for idx, e := range d.workflow.Edges {
			a, okA := nodeByID[e.From]
			b, okB := nodeByID[e.To]
			if !okA || !okB {
				continue
			}
			x1, y1 := dagOutputPortPos(a, e.FromPort)
			if e.FromPort == "" && e.Label != "" {
				x1, y1 = dagOutputPortPos(a, e.Label)
			}
			x2, y2 := dagInputPortPos(b)
			isSel := idx == d.selectedEdgeIdx
			isHov := idx == d.hoveredEdgeIdx
			srcVis := resolveDAGKindVisual(a.Kind, p)
			isInvalid := dagHasEdgeValidationErr(d.validationErrs, e.From, e.To)
			s.paintDAGBezierEdge(pt, p, x1, y1, x2, y2, e.Label, srcVis.color, isSel, isHov, false, e.BackEdge, isInvalid)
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
			s.paintDAGMasterCard(pt, p, masterR, false, zh)
		}
		for _, n := range d.workflow.Nodes {
			if n.ID == d.selectedNodeID {
				continue
			}
			s.paintDAGNodeCard(pt, p, n, false, zh)
		}
		if d.selectedNodeID == dagMasterNodeID && hasMaster {
			s.paintDAGMasterCard(pt, p, masterR, true, zh)
		} else if d.selectedNodeID != "" {
			if sel, ok := nodeByID[d.selectedNodeID]; ok {
				s.paintDAGNodeCard(pt, p, sel, true, zh)
			}
		}
	})
}

func (s *desktop) paintDAGBezierEdge(pt *ui.Painter, p palette, x1, y1, x2, y2 float32, label string, srcColor style.Color, selected, hovered, preview, backEdge, invalid bool) {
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
	txtCol := p.TextMuted
	if selected {
		txtCol = p.Warning
	} else if hovered || preview {
		txtCol = strokeCol
	}
	span := ui.Span{
		Text: label,
		Style: style.Of(
			style.Font(p.CodeFont),
			style.FontSize(10),
			style.FontWeight(580),
			style.TextColor(txtCol),
		),
	}
	tw, th := dagMeasureSpan(pt, span, 160)
	pillW := clampF32(tw+18, 34, 168)
	pillH := max(float32(21), th+6)
	pillR := ui.Rect{X: mx - pillW*0.5, Y: my - pillH*0.5, W: pillW, H: pillH}
	pillBg := p.PanelOpaque
	if !p.Dark {
		pillBg = style.Hex("#FFFFFF")
	}
	pillBd := p.BorderStrong
	if selected {
		pillBd = p.Warning.Alpha(0.75)
	} else if hovered || preview {
		pillBd = strokeCol.Alpha(0.65)
	}
	pt.Shadow(pillR, pillH*0.5, 0, 2, 7, 0, p.Shadow.Alpha(0.20))
	pt.Fill(pillR, pillBg, pillH*0.5)
	pt.Border(pillR, pillBd, 1, pillH*0.5)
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

func (s *desktop) paintDAGMasterCard(pt *ui.Painter, p palette, cardR ui.Rect, selected, zh bool) {
	d := &s.workbench.dag
	snap := d.activeRun
	if snap == nil {
		return
	}
	rtID, title, agentPill, modelEffort, channelLbl, threadID := dagCallerDisplayInfo(snap, zh)
	masterCol := style.Hex("#6366F1")
	if p.Dark {
		masterCol = style.Hex("#A5B4FC")
	}
	hovered := d.hoveredNodeID == dagMasterNodeID
	const cardRad float32 = 12

	if selected {
		pt.Shadow(cardR, cardRad, 0, 8, 26, 0, p.Shadow.Alpha(0.32))
		pt.Border(insetRect(cardR, -2.5), masterCol.Alpha(0.34), 3.0, cardRad+2.5)
	} else if hovered {
		pt.Shadow(cardR, cardRad, 0, 8, 22, 0, masterCol.Alpha(0.24))
	} else {
		pt.Shadow(cardR, cardRad, 0, 5, 16, 0, p.Shadow.Alpha(0.18))
	}

	cardBg := style.Hex("#FFFFFF")
	if p.Dark {
		cardBg = p.PanelOpaque.Mix(style.Hex("#26224A"), 0.28)
		if p.Mono {
			cardBg = p.PanelOpaque.Mix(style.Hex("#2A2A30"), 0.35)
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
		pt.Border(icBox, masterCol.Alpha(0.38), 1, 6)
		if logoSVG != nil {
			pt.Icon(logoSVG, insetRect(icBox, 4.5), masterCol)
		} else {
			pt.Icon(kubai.Cpu(), insetRect(icBox, 4.5), masterCol)
		}

		badgeText := "MASTER"
		if zh {
			badgeText = "主控"
		}
		badgeSpan := ui.Span{Text: badgeText, Style: style.Of(style.FontSize(9.5), style.FontWeight(680), style.TextColor(masterCol))}
		bw, bh := dagMeasureSpan(pt, badgeSpan, 80)
		badgeW := bw + 12
		badgeH := float32(18)
		badgeR := ui.Rect{X: cardR.X + cardR.W - badgeW - 10, Y: cardR.Y + 11, W: badgeW, H: badgeH}
		pt.Fill(badgeR, masterCol.Alpha(0.15), 9)
		pt.Border(badgeR, masterCol.Alpha(0.38), 1, 9)
		pt.RichText(badgeR.X+6, badgeR.Y+(badgeH-bh)*0.5, badgeW, badgeSpan)

		titleX := cardR.X + 38
		titleMaxW := max(float32(40), badgeR.X-titleX-8)
		titleSpan := ui.Span{Text: truncateRunes(title, 18), Style: style.Of(style.Font(p.UIFont), style.FontSize(12.2), style.FontWeight(660), style.TextColor(p.Text))}
		_, th := dagMeasureSpan(pt, titleSpan, titleMaxW)
		pt.Clip(ui.Rect{X: titleX, Y: cardR.Y + 6, W: titleMaxW, H: 28}, 0, func() {
			pt.RichText(titleX, cardR.Y+2+(dagNodeHeaderH-th)*0.5, titleMaxW, titleSpan)
		})

		// Prominent Master Agent + Model + Effort Row
		rowY := cardR.Y + dagNodeHeaderH + 7
		curX := cardR.X + 12
		aSpan := ui.Span{Text: agentPill, Style: style.Of(style.Font(p.CodeFont), style.FontSize(9.8), style.FontWeight(660), style.TextColor(masterCol))}
		aw, ah := dagMeasureSpan(pt, aSpan, 120)
		apW := aw + 12
		if logoSVG != nil {
			apW += 13
		}
		aPill := ui.Rect{X: curX, Y: rowY, W: apW, H: 20}
		pt.Fill(aPill, masterCol.Alpha(0.13), 5.5)
		pt.Border(aPill, masterCol.Alpha(0.35), 1, 5.5)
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
				mSpan := ui.Span{Text: truncateRunes(modelEffort, int(max(10, availW/5.8))), Style: style.Of(style.Font(p.CodeFont), style.FontSize(9.4), style.FontWeight(600), style.TextColor(p.Text))}
				mw, mh := dagMeasureSpan(pt, mSpan, availW-8)
				mW := min(availW, mw+11)
				mPill := ui.Rect{X: curX, Y: rowY, W: mW, H: 20}
				pt.Fill(mPill, p.Surface, 5.5)
				pt.Border(mPill, p.BorderSubtle, 1, 5.5)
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
					Text: truncateRunes(goalText, 46),
					Style: style.Of(
						style.Font(p.UIFont),
						style.FontSize(10.8),
						style.FontWeight(430),
						style.TextColor(p.TextMuted),
					),
				})
			})
		}

		// Bottom strip: channel + click hint
		metaY := cardR.Y + cardR.H - 25
		chSpan := ui.Span{Text: channelLbl, Style: style.Of(style.Font(p.CodeFont), style.FontSize(9.2), style.FontWeight(580), style.TextColor(p.TextSubtle))}
		cw, ch := dagMeasureSpan(pt, chSpan, 120)
		chR := ui.Rect{X: cardR.X + 12, Y: metaY, W: cw + 10, H: 18}
		pt.Fill(chR, p.Surface, 5)
		pt.Border(chR, p.BorderSubtle, 1, 5)
		pt.RichText(chR.X+5, chR.Y+(18-ch)*0.5, cw+2, chSpan)

		if threadID != "" {
			hint := "Double-click chat"
			if zh {
				hint = "双击看主控对话 →"
			}
			hSpan := ui.Span{Text: hint, Style: style.Of(style.Font(p.UIFont), style.FontSize(9.4), style.FontWeight(560), style.TextColor(masterCol))}
			hw, hh := dagMeasureSpan(pt, hSpan, 120)
			pt.RichText(cardR.X+cardR.W-hw-12, metaY+(18-hh)*0.5, hw+2, hSpan)
		}
	})

	bdCol := masterCol.Alpha(0.75)
	bdW := float32(1.6)
	if selected {
		bdCol = masterCol
		bdW = 2.1
	}
	pt.Border(cardR, bdCol, bdW, cardRad)

	// Right-side dispatch port dot
	ox, oy := cardR.X+cardR.W, cardR.Y+cardR.H*0.5
	var oFill, oStroke ui.Path
	pt.FillPath(oFill.Circle(ox, oy, dagPortDrawR), masterCol)
	pt.StrokePath(oStroke.Circle(ox, oy, dagPortDrawR), 2.0, cardBg)
}

func (s *desktop) paintDAGNodeCard(pt *ui.Painter, p palette, n app.DAGNode, selected, zh bool) {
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
		pt.Border(insetRect(cardR, -2.5), p.Accent.Alpha(0.28), 3.0, cardRad+2.5)
	} else if hasLive && (liveNS.State == string(tern.NodeRunning) || liveNS.State == string(tern.NodeWaitingHuman)) {
		pt.Shadow(cardR, cardRad, 0, 8, 24, 0, liveCol.Alpha(0.28))
		pt.Border(insetRect(cardR, -2.0), liveCol.Alpha(0.34), 2.4, cardRad+2.0)
	} else if snapTarget {
		pt.Shadow(cardR, cardRad, 0, 8, 22, 0, p.Accent.Alpha(0.26))
		pt.Border(insetRect(cardR, -2), p.Accent.Alpha(0.45), 2.5, cardRad+2)
	} else if hovered {
		pt.Shadow(cardR, cardRad, 0, 8, 22, 0, p.Shadow.Alpha(0.24))
	} else {
		pt.Shadow(cardR, cardRad, 0, 5, 16, 0, p.Shadow.Alpha(0.16))
	}

	// 2. Card Base Fill (deep crisp obsidian in dark mode, pure crisp white in light mode)
	cardBg := style.Hex("#FFFFFF")
	if p.Dark {
		cardBg = p.PanelOpaque.Mix(style.Hex("#26224A"), 0.22)
		if p.Mono {
			cardBg = p.PanelOpaque.Mix(style.Hex("#2A2A30"), 0.35)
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

		// Header icon tile (22x22)
		icBox := ui.Rect{X: cardR.X + 10, Y: cardR.Y + 9, W: 22, H: 22}
		pt.Fill(icBox, vis.color.Alpha(0.16), 6)
		pt.Border(icBox, vis.color.Alpha(0.32), 1, 6)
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
		badgeSpan := ui.Span{Text: badgeText, Style: style.Of(style.FontSize(9.5), style.FontWeight(650), style.TextColor(badgeColor))}
		bw, bh := dagMeasureSpan(pt, badgeSpan, 110)
		badgeW := bw + 12
		badgeH := float32(18)
		badgeR := ui.Rect{X: cardR.X + cardR.W - badgeW - 10, Y: cardR.Y + 11, W: badgeW, H: badgeH}
		pt.Fill(badgeR, badgeColor.Alpha(0.14), 9)
		pt.Border(badgeR, badgeColor.Alpha(0.32), 1, 9)
		pt.RichText(badgeR.X+6, badgeR.Y+(badgeH-bh)*0.5, badgeW, badgeSpan)

		// Node Title (clipped cleanly between icon and badge)
		titleX := cardR.X + 38
		titleMaxW := max(float32(40), badgeR.X-titleX-8)
		titleClip := ui.Rect{X: titleX, Y: cardR.Y + 6, W: titleMaxW, H: 28}
		titleSpan := ui.Span{
			Text: truncateRunes(n.Title, 18),
			Style: style.Of(
				style.Font(p.UIFont),
				style.FontSize(12.5),
				style.FontWeight(640),
				style.TextColor(p.Text),
			),
		}
		_, th := dagMeasureSpan(pt, titleSpan, titleMaxW)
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
		agentLabel := dagAgentDisplayLabel(runnerID, zh)
		aSpan := ui.Span{Text: agentLabel, Style: style.Of(style.Font(p.CodeFont), style.FontSize(9.8), style.FontWeight(650), style.TextColor(vis.color))}
		aw, ah := dagMeasureSpan(pt, aSpan, 118)
		aPillW := aw + 12
		if logoSVG != nil {
			aPillW += 13
		}
		aPill := ui.Rect{X: agentCurX, Y: agentRowY, W: aPillW, H: 20}
		pt.Fill(aPill, vis.color.Alpha(0.13), 5.5)
		pt.Border(aPill, vis.color.Alpha(0.34), 1, 5.5)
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
				mSpan := ui.Span{Text: mShort, Style: style.Of(style.Font(p.CodeFont), style.FontSize(9.4), style.FontWeight(580), style.TextColor(p.Text))}
				mw, mh := dagMeasureSpan(pt, mSpan, availMW-8)
				mW := min(availMW, mw+11)
				mPill := ui.Rect{X: agentCurX, Y: agentRowY, W: mW, H: 20}
				pt.Fill(mPill, p.Surface, 5.5)
				pt.Border(mPill, p.BorderSubtle, 1, 5.5)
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
					Text: truncateRunes(descText, 44),
					Style: style.Of(
						style.Font(p.UIFont),
						style.FontSize(10.8),
						style.FontWeight(420),
						style.TextColor(p.TextMuted),
					),
				})
			})
		}

		// Bottom Meta Strip: Sandbox Badge + optional Join/Loop tags
		metaY := cardR.Y + nh - 26
		curX := bodyX

		sbText := strings.TrimSpace(n.Sandbox)
		if sbText == "" && n.SandboxCfg != nil {
			sbText = formatDAGSandboxMounts(*n.SandboxCfg)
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
				if strings.Contains(strings.ToLower(sbText), "deny") {
					sbColor = p.Danger
					sbBg = p.Danger.Alpha(0.13)
					sbBd = p.Danger.Alpha(0.36)
				} else if strings.Contains(strings.ToLower(sbText), "readonly") || strings.Contains(strings.ToLower(sbText), "ro") {
					sbColor = p.Info
					sbBg = p.Info.Alpha(0.11)
					sbBd = p.Info.Alpha(0.28)
				}
				sbSpan := ui.Span{Text: sbShort, Style: style.Of(style.Font(p.CodeFont), style.FontSize(9.2), style.FontWeight(560), style.TextColor(sbColor))}
				sw, sh := dagMeasureSpan(pt, sbSpan, availSbW-8)
				sbW := min(availSbW, sw+12)
				sbR := ui.Rect{X: curX, Y: metaY, W: sbW, H: 19}
				pt.Fill(sbR, sbBg, 5.5)
				pt.Border(sbR, sbBd, 1, 5.5)
				pt.Clip(sbR, 5.5, func() {
					pt.RichText(sbR.X+6, sbR.Y+(19-sh)*0.5, sbW-8, sbSpan)
				})
				curX += sbW + 5
			}
		}

		if strings.EqualFold(strings.TrimSpace(n.Join), "all") {
			jSpan := ui.Span{Text: "join:all", Style: style.Of(style.Font(p.CodeFont), style.FontSize(9.0), style.FontWeight(600), style.TextColor(p.Accent))}
			jw, jh := dagMeasureSpan(pt, jSpan, 60)
			jW := jw + 10
			if curX+jW <= cardR.X+cardR.W-10 {
				jR := ui.Rect{X: curX, Y: metaY, W: jW, H: 19}
				pt.Fill(jR, p.AccentSurface, 5.5)
				pt.Border(jR, p.Accent.Alpha(0.32), 1, 5.5)
				pt.RichText(jR.X+5, jR.Y+(19-jh)*0.5, jw+2, jSpan)
			}
		}

		// Multi-branch output port labels (right-aligned next to each output port)
		for _, outName := range outs {
			if len(outs) == 1 && outName == "next" {
				continue
			}
			_, py := dagOutputPortPos(n, outName)
			portTxtCol := p.TextSubtle
			if d.hoveredOutNodeID == n.ID && d.hoveredOutPort == outName {
				portTxtCol = vis.color
			}
			pSpan := ui.Span{
				Text: truncateRunes(outName, 12),
				Style: style.Of(
					style.Font(p.CodeFont),
					style.FontSize(9.2),
					style.FontWeight(580),
					style.TextColor(portTxtCol),
				),
			}
			pw, ph := dagMeasureSpan(pt, pSpan, 82)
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
	pt.Border(cardR, bdCol, bdW, cardRad)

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
	pt.Border(mm, p.Border, 1, 10)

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
		pt.Border(vr, p.Accent.Alpha(0.75), 1.2, 3)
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

func (s *desktop) renderDAGInspectorPanel() {
	d := &s.workbench.dag
	wrx := s.wbRx()

	ui.Column().Key("dag-inspector-panel").Style(
		style.Width(338), style.Height(style.Fill), style.MinHeight(0), style.NoShrink(true),
		style.Background(func() style.Color { return s.pal().PanelOpaque }),
		style.BorderColor(func() style.Color { return s.pal().Border }),
		style.BorderWidth(0, 0, 0, 1),
	).Children(func() {
		// Keyed by selected entity identity so typing in inputs does NOT rebuild/steal focus.
		ui.DynamicOn(func() string {
			_ = wrx.dagRev.Get()
			runID := ""
			if d.activeRun != nil {
				runID = d.activeRun.Run.ID
			}
			return fmt.Sprintf("%s|%s|%d|%s", d.loadedTemplateID, d.selectedNodeID, d.selectedEdgeIdx, runID)
		}, func(_ string) {
			// Master Controller Inspector
			if d.selectedNodeID == dagMasterNodeID && d.activeRun != nil {
				s.renderDAGMasterInspectorPanel()
				return
			}
			// Edge Inspector
			if d.selectedNodeID == "" && d.selectedEdgeIdx >= 0 && d.selectedEdgeIdx < len(d.workflow.Edges) {
				s.renderDAGEdgeInspectorBody(d.selectedEdgeIdx)
				return
			}
			// Node Instance Inspector
			if d.selectedNodeID != "" {
				s.renderDAGNodeInspectorBody(d.selectedNodeID)
			}
		})
	})
}

func (s *desktop) renderDAGEdgeInspectorBody(edgeIdx int) {
	d := &s.workbench.dag
	wrx := s.wbRx()
	if edgeIdx < 0 || edgeIdx >= len(d.workflow.Edges) {
		return
	}
	edge := &d.workflow.Edges[edgeIdx]
	var fromNode, toNode *app.DAGNode
	for i := range d.workflow.Nodes {
		if d.workflow.Nodes[i].ID == edge.From {
			fromNode = &d.workflow.Nodes[i]
		}
		if d.workflow.Nodes[i].ID == edge.To {
			toNode = &d.workflow.Nodes[i]
		}
	}

	ui.Row().Style(
		style.Width(style.Fill), style.Height(42), style.Padding(0, 14), style.Gap(8),
		style.Align(style.Center), style.NoShrink(true),
		style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		style.BorderWidth(0, 0, 1, 0),
	).Children(func() {
		ui.Icon(kubai.Link2()).Style(style.FontSize(13.5), style.TextColor(func() style.Color { return s.pal().Warning }), style.NoShrink(true))
		ui.Text(func() string {
			if s.isZH() {
				return "连线条件配置"
			}
			return "Edge Routing"
		}).Style(style.FontSize(13), style.FontWeight(640), style.TextColor(func() style.Color { return s.pal().Text }), style.Grow(1), style.SingleLine(true))
		cls := ui.ButtonBase().Key("dag-edge-insp-close").Label("Close").Style(
			style.Width(24), style.Height(24), style.Radius(6),
			style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr { return style.Hover(style.Background(s.pal().SurfaceHover)) }),
		)
		cls.Children(func() {
			ui.Icon(kubai.X()).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().TextMuted }))
		}).OnClick(func() {
			d.selectedEdgeIdx = -1
			s.bumpDAG()
		})
	})

	ui.Column().Style(style.Grow(1), style.Width(style.Fill), style.Padding(14, 14), style.Gap(12)).Children(func() {
		fromTitle := edge.From
		if fromNode != nil {
			fromTitle = fromNode.Title
		}
		toTitle := edge.To
		if toNode != nil {
			toTitle = toNode.Title
		}
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(10, 11), style.Gap(6), style.Radius(9),
			style.Background(func() style.Color { return s.pal().Surface }),
			style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
				ui.Text(fromTitle).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1))
				ui.Icon(kubai.ArrowRight()).Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
				ui.Text(toTitle).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1))
			})
		})

		if fromNode != nil {
			outs := dagNodeOutputs(*fromNode)
			ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "起点输出分支桩"
					}
					return "Source Output Port"
				}).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(5)).Children(func() {
					for _, op := range outs {
						port := op
						isAct := func() bool {
							_ = wrx.dagRev.Get()
							_ = wrx.dagCanvasRev.Get()
							return edgeIdx < len(d.workflow.Edges) && d.workflow.Edges[edgeIdx].FromPort == port
						}
						btn := ui.ButtonBase().Key("dag-edge-port-"+port).Label(port).Style(
							style.Height(24), style.Padding(0, 8), style.Radius(6),
							style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								if isAct() {
									return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)))
								}
								return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
							}),
						)
						btn.Children(func() {
							ui.Text(port).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(11),
								style.TextColor(func() style.Color {
									if isAct() {
										return s.pal().Accent
									}
									return s.pal().TextMuted
								}),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							if edgeIdx >= len(d.workflow.Edges) {
								return
							}
							e := &d.workflow.Edges[edgeIdx]
							e.FromPort = port
							if strings.TrimSpace(e.Label) == "" {
								e.Label = port
							}
							d.dirty = true
							s.saveDAGWorkflow(false)
						})
					}
				})
			})
		}

		lblSig := ui.NewSignal(edge.Label)
		ui.Watch(wrx.dagRev.Get, func(_, _ uint64) {
			if edgeIdx < len(d.workflow.Edges) && lblSig.Peek() != d.workflow.Edges[edgeIdx].Label {
				lblSig.Set(d.workflow.Edges[edgeIdx].Label)
			}
		})
		ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
			lblFn := func() string {
				if s.isZH() {
					return "流转条件 / 分支标签"
				}
				return "Condition / Label"
			}
			ui.Text(lblFn).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			box := ui.Row().Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 9), style.Align(style.Center))
			styleGlassField(box, s.pal, nil)
			box.Children(func() {
				in := glassTextInput(s.pal, lblSig)
				in.Placeholder("accepted / retry < 3")
				in.OnChange(func() {
					if edgeIdx < len(d.workflow.Edges) {
						d.workflow.Edges[edgeIdx].Label = lblSig.Peek()
						d.dirty = true
						s.bumpDAGCanvas()
					}
				})
				in.OnSubmit(func() {
					if edgeIdx < len(d.workflow.Edges) {
						d.workflow.Edges[edgeIdx].Label = lblSig.Peek()
						s.saveDAGWorkflow(false)
					}
				})
				in.Key(fmt.Sprintf("dag-edge-label-%d", edgeIdx)).Label(lblFn).FocusRing(false).Style(
					style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
					style.Grow(1), style.MinWidth(0),
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(12),
					style.TextColor(func() style.Color { return s.pal().Text }),
				)
			})
		})

		// Back-Edge (Loop) toggle (T9.3)
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(9, 10), style.Gap(6), style.Radius(9),
			style.Background(func() style.Color { return s.pal().Surface }),
			style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
				beLbl := func() string {
					if s.isZH() {
						return "回环边 (BackEdge)"
					}
					return "Back-Edge (Loop)"
				}
				ui.Text(beLbl).Style(style.FontSize(11.5), style.FontWeight(620), style.TextColor(func() style.Color { return s.pal().Text }), style.Grow(1))
				nebulaToggleSwitch(s.pal, fmt.Sprintf("dag-edge-backedge-%d", edgeIdx), beLbl, func() bool {
					_ = wrx.dagRev.Get()
					return edgeIdx < len(d.workflow.Edges) && d.workflow.Edges[edgeIdx].BackEdge
				}, false, func(next bool) {
					if edgeIdx >= len(d.workflow.Edges) {
						return
					}
					d.workflow.Edges[edgeIdx].BackEdge = next
					if next {
						d.cyclePromptEdgeIdx = -1
						if toNode != nil && toNode.MaxLoops <= 0 {
							toNode.MaxLoops = 3
						}
					}
					d.dirty = true
					s.saveDAGWorkflow(false)
				})
			})
			ui.Text(func() string {
				if s.isZH() {
					return "成环边需显式开启回环边标注，并在目标节点设置最大循环次数（MaxLoops）。"
				}
				return "Mark cyclic retry edges explicitly so validation accepts bounded loops."
			}).Style(style.FontSize(10.5), style.LineHeight(1.35), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
		})

		ui.Spacer()

		nebulaDangerButton(s.pal, "dag-edge-del", func() string {
			if s.isZH() {
				return "删除此连线"
			}
			return "Delete Edge"
		}, kubai.Trash2(), 30, false, false, s.deleteSelectedDAGEntity).Style(style.Width(style.Fill))
	})
}

func (s *desktop) renderDAGNodeInspectorBody(nodeID string) {
	d := &s.workbench.dag
	wrx := s.wbRx()
	findNode := func() *app.DAGNode {
		for i := range d.workflow.Nodes {
			if d.workflow.Nodes[i].ID == nodeID {
				return &d.workflow.Nodes[i]
			}
		}
		return nil
	}
	node := findNode()
	if node == nil {
		return
	}
	if d.inspSyncNodeID != node.ID {
		d.inspSyncNodeID = node.ID
		d.inspOutputsDraft = strings.Join(dagNodeOutputs(*node), ", ")
		d.inspMaxLoopsDraft = strconv.Itoa(node.MaxLoops)
		d.inspTimeoutSecDraft = strconv.Itoa(node.TimeoutSec)
	}
	vis0 := resolveDAGKindVisual(node.Kind, s.palPeek())

	// Header
	ui.Row().Style(
		style.Width(style.Fill), style.Height(42), style.Padding(0, 14), style.Gap(8),
		style.Align(style.Center), style.NoShrink(true),
		style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		style.BorderWidth(0, 0, 1, 0),
	).Children(func() {
		ui.Box().Style(
			style.Width(22), style.Height(22), style.Radius(6),
			style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
			style.Background(func() style.Color { return resolveDAGKindVisual(node.Kind, s.pal()).color.Alpha(0.16) }),
		).Children(func() {
			ui.Icon(vis0.icon).Style(style.FontSize(12), style.TextColor(func() style.Color {
				return resolveDAGKindVisual(node.Kind, s.pal()).color
			}))
		})
		ui.Text(func() string {
			if s.isZH() {
				return "节点实例配置"
			}
			return "Node Configuration"
		}).Style(style.FontSize(13), style.FontWeight(640), style.TextColor(func() style.Color { return s.pal().Text }), style.Grow(1), style.SingleLine(true))
		cls := ui.ButtonBase().Key("dag-node-insp-close").Label("Close").Style(
			style.Width(24), style.Height(24), style.Radius(6),
			style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr { return style.Hover(style.Background(s.pal().SurfaceHover)) }),
		)
		cls.Children(func() {
			ui.Icon(kubai.X()).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().TextMuted }))
		}).OnClick(func() {
			d.selectedNodeID = ""
			s.bumpDAG()
		})
	})

	ui.ScrollView().Key("dag-node-insp-scroll").Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Padding(12, 14)).Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Gap(11)).Children(func() {
			// Prototype plugin link bar
			plugID := node.PluginID
			if plugID == "" {
				plugID = "custom"
			}
			ui.Row().Style(
				style.Width(style.Fill), style.Padding(7, 9), style.Gap(6), style.Radius(8), style.Align(style.Center),
				style.Background(func() style.Color { return s.pal().AccentSurface.Alpha(0.65) }),
				style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.24) }),
			).Children(func() {
				ui.Icon(kubai.Blocks()).Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
				ui.Text(plugID).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11), style.FontWeight(600),
					style.TextColor(func() style.Color { return s.pal().Text }),
					style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
				)
				edLbl := func() string {
					if s.isZH() {
						return "编辑原型 →"
					}
					return "Edit Plugin →"
				}
				eb := ui.ButtonBase().Key("dag-insp-jump-plugin").Label(edLbl).Style(
					style.Height(21), style.Padding(0, 7), style.Radius(5.5),
					style.Align(style.Center), style.Justify(style.Center),
					style.Background(func() style.Color { return s.pal().SurfaceRaised }),
					style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Border }),
					style.Cursor(style.CursorPointer),
				)
				eb.Children(func() {
					ui.Text(edLbl).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
				}).OnClick(func() {
					if n := findNode(); n != nil && n.PluginID != "" {
						d.ns.activePluginID = n.PluginID
					}
					s.workbench.dagSubTab = 1
					wrx.dagSubTab.Set(1)
					s.bumpDAG()
				})
			})

			// Live Run State & Attempt Timeline (when observing a DAG run)
			ui.Dynamic(func() {
				_ = wrx.dagRev.Get()
				if d.activeRun != nil {
					if cur := findNode(); cur != nil {
						s.renderDAGNodeRunSection(*cur)
					}
				}
			})

			// Node Title
			dagFieldBox(s.pal, "dag-insp-title-"+node.ID, func() string {
				if s.isZH() {
					return "画布显示名称"
				}
				return "Display Title"
			}, &node.Title, false, func() {
				d.dirty = true
				s.bumpDAGCanvas()
			}, func() { s.saveDAGWorkflow(false) })

			// Node Description
			dagFieldBox(s.pal, "dag-insp-desc-"+node.ID, func() string {
				if s.isZH() {
					return "职责摘要"
				}
				return "Summary"
			}, &node.Desc, false, func() {
				d.dirty = true
				s.bumpDAGCanvas()
			}, func() { s.saveDAGWorkflow(false) })

			// Dynamic Plugin Properties Schema Form
			var plug *app.DAGNodePlugin
			for i := range d.plugins {
				if d.plugins[i].ID == node.PluginID {
					plug = &d.plugins[i]
					break
				}
			}
			if plug != nil && len(plug.Properties) > 0 {
				ui.Column().Style(
					style.Width(style.Fill), style.Padding(9, 10), style.Gap(7), style.Radius(9),
					style.Background(func() style.Color { return s.pal().Surface }),
					style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.28) }),
				).Children(func() {
					ui.Text(func() string {
						if s.isZH() {
							return "节点插件参数 (Properties)"
						}
						return "Plugin Properties"
					}).Style(style.FontSize(11), style.FontWeight(640), style.TextColor(func() style.Color { return s.pal().Accent }))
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
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
								ui.Text(lbl).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().Text }), style.Grow(1), style.SingleLine(true), style.Ellipsis("…"))
								nebulaToggleSwitch(s.pal, "dag-prop-bool-"+node.ID+"-"+pr.Name, lbl, func() bool {
									_ = wrx.dagRev.Get()
									v := curVal
									if n := findNode(); n != nil && n.PropValues != nil {
										if pv, ok := n.PropValues[pr.Name]; ok {
											v = pv
										}
									}
									return strings.EqualFold(v, "true") || v == "1"
								}, false, func(next bool) {
									if n := findNode(); n != nil {
										if n.PropValues == nil {
											n.PropValues = make(map[string]string)
										}
										if next {
											n.PropValues[pr.Name] = "true"
										} else {
											n.PropValues[pr.Name] = "false"
										}
										d.dirty = true
										s.saveDAGWorkflow(false)
									}
								})
							})
						} else {
							valCopy := curVal
							dagFieldBox(s.pal, "dag-prop-"+node.ID+"-"+pr.Name, func() string {
								return fmt.Sprintf("%s (%s)", lbl, pr.Name)
							}, &valCopy, true, func() {
								if n := findNode(); n != nil {
									if n.PropValues == nil {
										n.PropValues = make(map[string]string)
									}
									n.PropValues[pr.Name] = valCopy
									d.dirty = true
									s.bumpDAGCanvas()
								}
							}, func() {
								s.saveDAGWorkflow(false)
							})
						}
					}
				})
			}

			// Runner selector chips
			ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "执行器覆盖"
					}
					return "Runner Override"
				}).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(4)).Children(func() {
					for _, rn := range []string{"claude", "codex", "agy", "pi", "dim", "shell", "mude-1.0", "human"} {
						rID := rn
						isAct := func() bool {
							_ = wrx.dagRev.Get()
							_ = wrx.dagCanvasRev.Get()
							n := findNode()
							return n != nil && strings.EqualFold(n.Runner, rID)
						}
						btn := ui.ButtonBase().Key("dag-insp-rn-"+rID).Label(rID).Style(
							style.Height(24), style.Padding(0, 7.5), style.Gap(4), style.Radius(6.5),
							style.Align(style.Center), style.Cursor(style.CursorPointer),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								if isAct() {
									return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)))
								}
								return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
							}),
						)
						btn.Children(func() {
							ui.Text(dagRunnerDisplayShort(rID)).Style(
								style.FontSize(10.5), style.FontWeight(560),
								style.TextColor(func() style.Color {
									if isAct() {
										return s.pal().Text
									}
									return s.pal().TextMuted
								}),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							if n := findNode(); n != nil {
								n.Runner = rID
								d.dirty = true
								s.saveDAGWorkflow(false)
							}
						})
					}
				})
			})

			// Multi-branch Output Ports
			dagFieldBox(s.pal, "dag-insp-outputs-"+node.ID, func() string {
				if s.isZH() {
					return "多分支出口桩 (逗号分隔)"
				}
				return "Output Ports (comma-separated)"
			}, &d.inspOutputsDraft, true, func() {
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
				if n := findNode(); n != nil {
					n.Outputs = outs
					d.dirty = true
					s.bumpDAGCanvas()
				}
			}, func() { s.saveDAGWorkflow(false) })

			// Scheduling Controls: Join, MaxLoops, TimeoutSec (T9.3)
			ui.Column().Style(
				style.Width(style.Fill), style.Padding(9, 10), style.Gap(8), style.Radius(9),
				style.Background(func() style.Color { return s.pal().Surface }),
				style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
			).Children(func() {
				ui.Text(func() string {
					if s.isZH() {
						return "调度汇合与上限"
					}
					return "Scheduling & Limits"
				}).Style(style.FontSize(11), style.FontWeight(630), style.TextColor(func() style.Color { return s.pal().TextSubtle }))

				// Join mode selector ("all" | "any")
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
					ui.Text(func() string {
						if s.isZH() {
							return "汇合策略 (Join)"
						}
						return "Join Mode"
					}).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.Grow(1))
					for _, jm := range []string{"all", "any"} {
						modeVal := jm
						isAct := func() bool {
							_ = wrx.dagRev.Get()
							_ = wrx.dagCanvasRev.Get()
							n := findNode()
							if n == nil {
								return false
							}
							curJoin := strings.ToLower(strings.TrimSpace(n.Join))
							if curJoin == "" {
								curJoin = "all"
							}
							return curJoin == modeVal
						}
						jb := ui.ButtonBase().Key("dag-insp-join-"+node.ID+"-"+modeVal).Label(modeVal).Style(
							style.Height(22), style.Padding(0, 9), style.Radius(6),
							style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								if isAct() {
									return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)))
								}
								return style.Of(style.Background(p.PanelOpaque), style.BorderColor(p.BorderSubtle))
							}),
						)
						jb.Children(func() {
							ui.Text(modeVal).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(10.5), style.FontWeight(600),
								style.TextColor(func() style.Color {
									if isAct() {
										return s.pal().Accent
									}
									return s.pal().TextMuted
								}),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							if n := findNode(); n != nil {
								n.Join = modeVal
								d.dirty = true
								s.saveDAGWorkflow(false)
							}
						})
					}
				})

				ui.Row().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
					ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
						dagFieldBox(s.pal, "dag-insp-maxloops-"+node.ID, func() string {
							if s.isZH() {
								return "最大循环 (MaxLoops)"
							}
							return "Max Loops"
						}, &d.inspMaxLoopsDraft, true, func() {
							if v, err := strconv.Atoi(strings.TrimSpace(d.inspMaxLoopsDraft)); err == nil && v >= 0 {
								if n := findNode(); n != nil {
									n.MaxLoops = v
									d.dirty = true
									s.bumpDAGCanvas()
								}
							}
						}, func() {
							if n := findNode(); n != nil {
								if v, err := strconv.Atoi(strings.TrimSpace(d.inspMaxLoopsDraft)); err == nil && v >= 0 {
									n.MaxLoops = v
								} else {
									d.inspMaxLoopsDraft = strconv.Itoa(n.MaxLoops)
								}
								s.saveDAGWorkflow(false)
							}
						})
					})
					ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
						dagFieldBox(s.pal, "dag-insp-timeout-"+node.ID, func() string {
							if s.isZH() {
								return "超时秒数 (TimeoutSec)"
							}
							return "Timeout (sec)"
						}, &d.inspTimeoutSecDraft, true, func() {
							if v, err := strconv.Atoi(strings.TrimSpace(d.inspTimeoutSecDraft)); err == nil && v >= 0 {
								if n := findNode(); n != nil {
									n.TimeoutSec = v
									d.dirty = true
									s.bumpDAGCanvas()
								}
							}
						}, func() {
							if n := findNode(); n != nil {
								if v, err := strconv.Atoi(strings.TrimSpace(d.inspTimeoutSecDraft)); err == nil && v >= 0 {
									n.TimeoutSec = v
								} else {
									d.inspTimeoutSecDraft = strconv.Itoa(n.TimeoutSec)
								}
								s.saveDAGWorkflow(false)
							}
						})
					})
				})
			})

			// Sandbox Boundary
			dagFieldBox(s.pal, "dag-insp-sandbox-"+node.ID, func() string {
				if s.isZH() {
					return "沙盒隔离边界"
				}
				return "Sandbox Isolation"
			}, &node.Sandbox, true, func() {
				d.dirty = true
				s.bumpDAGCanvas()
			}, func() { s.saveDAGWorkflow(false) })

			// Prompt / Script Override
			promptSig := ui.NewSignal(node.Prompt)
			ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
				lblFn := func() string {
					if s.isZH() {
						return "本实例指令 / 脚本覆盖"
					}
					return "Prompt / Script Override"
				}
				ui.Text(lblFn).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				box := ui.Column().Style(style.Width(style.Fill), style.MinHeight(104), style.Padding(8, 9))
				styleGlassField(box, s.pal, nil)
				box.Children(func() {
					ta := glassTextArea(s.pal, promptSig)
					ta.OnChange(func() {
						if n := findNode(); n != nil {
							n.Prompt = promptSig.Peek()
							d.dirty = true
							s.bumpDAGCanvas()
						}
					})
					ta.Key("dag-insp-prompt-"+node.ID).Label(lblFn).FocusRing(false).Style(
						style.Width(style.Fill), style.MinHeight(88),
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11.5), style.LineHeight(1.45),
						style.TextColor(func() style.Color { return s.pal().Text }),
					)
				})
			})

			// Launch feedback banner
			ui.Dynamic(func() {
				_ = wrx.dagRev.Get()
				if d.launchMsg == "" {
					return
				}
				colFn := func() style.Color {
					if d.launchOK {
						return s.pal().Success
					}
					return s.pal().Warning
				}
				ui.Row().Style(
					style.Width(style.Fill), style.Padding(7, 9), style.Radius(7.5),
					style.Background(func() style.Color { return colFn().Alpha(0.12) }),
					style.BorderWidth(1), style.BorderColor(func() style.Color { return colFn().Alpha(0.32) }),
				).Children(func() {
					ui.Text(d.launchMsg).Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(colFn))
				})
			})
		})
	})

	// Footer Actions: Run Single Node | Duplicate | Delete
	ui.Row().Style(
		style.Width(style.Fill), style.Padding(10, 14), style.Gap(6),
		style.Align(style.Center), style.NoShrink(true),
		style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		style.BorderWidth(1, 0, 0, 0),
	).Children(func() {
		lobeBtn(s.pal, "dag-insp-launch", func() string {
			if s.isZH() {
				return "单独运行节点"
			}
			return "Run Node"
		}, btnOpts{
			Variant: action.Primary,
			Size:    ltheme.Small,
			Icon:    kubai.Play(),
			LoadingFn: func() bool {
				_ = wrx.dagRev.Get()
				return d.launchingNode
			},
			DisabledFn: func() bool {
				_ = wrx.dagRev.Get()
				return d.launchingNode
			},
		}).OnClick(func() {
			if cur := findNode(); cur != nil {
				s.launchSingleDAGNode(*cur)
			}
		})

		s.wbGhostIconBtn("dag-insp-dup", func() string {
			if s.isZH() {
				return "复制节点"
			}
			return "Duplicate node"
		}, func() *ui.SVG { return kubai.Copy() }, nil, false).OnClick(s.duplicateSelectedDAGNode)

		ui.Spacer()

		delBtn := ui.ButtonBase().Key("dag-insp-del").Label("Delete").Style(
			style.Width(26), style.Height(26), style.Radius(7),
			style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
			style.Cursor(style.CursorPointer),
			style.Background(func() style.Color { return s.pal().DangerSurface }),
			style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Danger.Alpha(0.32) }),
			style.Dynamic(func() style.Attr { return style.Hover(style.Background(s.pal().Danger.Alpha(0.24))) }),
		)
		delBtn.Children(func() {
			ui.Icon(kubai.Trash2()).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().Danger }))
		}).OnClick(s.deleteSelectedDAGEntity)
	})
}

func dagFieldBox(pal func() palette, key string, label func() string, val *string, mono bool, onChange, onSubmit func()) {
	sig := ui.NewSignal(*val)
	ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
		ui.Text(label).Style(
			style.FontSize(11), style.FontWeight(600),
			style.TextColor(func() style.Color { return pal().TextSubtle }),
			style.SingleLine(true), style.Ellipsis("…"),
		)
		box := ui.Row().Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 9), style.Align(style.Center))
		styleGlassField(box, pal, nil)
		box.Children(func() {
			in := glassTextInput(pal, sig)
			in.OnChange(func() {
				*val = sig.Peek()
				if onChange != nil {
					onChange()
				}
			})
			if onSubmit != nil {
				in.OnSubmit(func() {
					*val = sig.Peek()
					onSubmit()
				})
			}
			attrs := []style.Attr{
				style.Grow(1), style.MinWidth(0), style.FontSize(11.5),
				style.TextColor(func() style.Color { return pal().Text }),
			}
			if mono {
				attrs = append(attrs, style.Font(func() string { return pal().CodeFont }))
			}
			in.Key(key).Label(label).FocusRing(false).Style(attrs...)
		})
	})
}
