package ui

import (
	"math"
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
)

// rynFixLayout is the exact node layout of ~/.kephal/workflows/ryn_fix/flow.json.
func rynFixLayout() ([]app.DAGNode, []app.DAGEdge) {
	nodes := []app.DAGNode{
		{ID: "n1", X: 60, Y: 500, Title: "Opus 写代码", Kind: "agent", Runner: "claude", Outputs: []string{"pushed", "blocked"}},
		{ID: "n2", X: 700, Y: 120, Title: "黑盒测试 bc.sh", Kind: "exec", Runner: "shell", Outputs: []string{"ran", "refused"}},
		{ID: "n3", X: 1340, Y: 120, Title: "PI 起草测试记录", Kind: "agent", Runner: "pi", Outputs: []string{"not_worse", "worse", "broken"}},
		{ID: "n4", X: 700, Y: 880, Title: "PI 机械预审", Kind: "agent", Runner: "pi", Outputs: []string{"clean", "findings"}},
		{ID: "n5", X: 1980, Y: 500, Title: "Opus 合入判断", Kind: "judge", Runner: "claude", Outputs: []string{"merge_ready", "rework", "needs_human"}},
	}
	edges := []app.DAGEdge{
		{From: "n1", FromPort: "pushed", To: "n2", Label: "pushed"},
		{From: "n1", FromPort: "pushed", To: "n4", Label: "pushed"},
		{From: "n2", FromPort: "ran", To: "n3", Label: "ran"},
		{From: "n2", FromPort: "refused", To: "n5", Label: "refused"},
		{From: "n3", FromPort: "not_worse", To: "n5", Label: "not_worse"},
		{From: "n3", FromPort: "worse", To: "n5", Label: "worse"},
		{From: "n3", FromPort: "broken", To: "n5", Label: "broken"},
		{From: "n4", FromPort: "clean", To: "n5", Label: "clean"},
		{From: "n4", FromPort: "findings", To: "n5", Label: "findings"},
		{From: "n5", FromPort: "rework", To: "n1", Label: "rework", BackEdge: true},
	}
	return nodes, edges
}

// rynSweepLayout is ryn_sweep with n4 dragged below-left of n3, as in the report.
func rynSweepLayout() ([]app.DAGNode, []app.DAGEdge) {
	nodes := []app.DAGNode{
		{ID: "n1", X: 60, Y: 120, Title: "main 黑盒基线", Kind: "exec", Runner: "shell", Outputs: []string{"ran", "refused"}},
		{ID: "n2", X: 700, Y: 120, Title: "PI 起草基线记录", Kind: "agent", Runner: "pi", Outputs: []string{"not_worse", "worse", "broken"}},
		{ID: "n3", X: 1340, Y: 120, Title: "Opus 分诊", Kind: "judge", Runner: "claude", Outputs: []string{"tasks", "needs_human", "no_defects"}},
		{ID: "n4", X: 1100, Y: 420, Title: "并行 ryn_fix", Kind: "exec", Runner: "shell", Outputs: []string{"merge_ready", "none_ready", "none"}},
	}
	edges := []app.DAGEdge{
		{From: "n1", FromPort: "ran", To: "n2", Label: "ran"},
		{From: "n2", FromPort: "not_worse", To: "n3", Label: "not_worse"},
		{From: "n2", FromPort: "worse", To: "n3", Label: "worse"},
		{From: "n3", FromPort: "tasks", To: "n4", Label: "tasks"},
	}
	return nodes, edges
}

func routeSegs(rt dagEdgeRoute) []dagSeg {
	segs := polySegs(rt.Points)
	for _, st := range rt.Stubs {
		segs = append(segs, polySegs(st)...)
	}
	return segs
}

func assertCleanDAGRouting(t *testing.T, name string, nodes []app.DAGNode, edges []app.DAGEdge) []dagEdgeRoute {
	t.Helper()
	routes := routeDAGEdges(nodes, edges)
	covered := map[int]bool{}
	for _, rt := range routes {
		for _, i := range rt.EdgeIdxs {
			covered[i] = true
		}
	}
	if len(covered) != len(edges) {
		t.Fatalf("%s: every edge must be drawn, covered %d of %d", name, len(covered), len(edges))
	}
	nodeByID := map[string]app.DAGNode{}
	for _, n := range nodes {
		nodeByID[n.ID] = n
	}
	for ri, rt := range routes {
		// (a) no segment runs through/under any card.
		for _, sg := range routeSegs(rt) {
			if sg.a.X != sg.b.X && sg.a.Y != sg.b.Y {
				t.Fatalf("%s: route %d has a non-orthogonal segment %+v", name, ri, sg)
			}
			for _, n := range nodes {
				if segHitsRect(sg, dagNodeRect(n)) {
					t.Fatalf("%s: route %v (%s) passes under card %s: %+v", name, rt.EdgeIdxs, rt.Label, n.ID, sg)
				}
			}
		}
		// Routes never touch ports other than their own endpoints.
		own := map[dagPt]bool{rt.Points[0]: true, rt.Points[len(rt.Points)-1]: true}
		for _, st := range rt.Stubs {
			own[st[0]] = true
		}
		for _, n := range nodes {
			ports := []dagPt{}
			ix, iy := dagInputPortPos(n)
			ports = append(ports, dagPt{ix, iy})
			for _, o := range dagNodeOutputs(n) {
				ox, oy := dagOutputPortPos(n, o)
				ports = append(ports, dagPt{ox, oy})
			}
			for _, pp := range ports {
				if own[pp] {
					continue
				}
				for _, sg := range routeSegs(rt) {
					if d := pointToSegmentDistSq(pp.X, pp.Y, sg.a.X, sg.a.Y, sg.b.X, sg.b.Y); d < 10*10 {
						t.Fatalf("%s: route %v (%s) passes %.1fpx from a port of %s at %+v", name, rt.EdgeIdxs, rt.Label, sqrtF(d), n.ID, pp)
					}
				}
			}
		}
	}
	// (b) labels never overlap each other or a card.
	for i, a := range routes {
		if a.Label == "" {
			continue
		}
		if a.LabelR.W <= 0 {
			t.Fatalf("%s: label %q not placed", name, a.Label)
		}
		for _, n := range nodes {
			if rectsOverlap(a.LabelR, dagNodeRect(n)) {
				t.Fatalf("%s: label %q overlaps card %s", name, a.Label, n.ID)
			}
		}
		for j, b := range routes {
			if j > i && b.Label != "" && rectsOverlap(a.LabelR, b.LabelR) {
				t.Fatalf("%s: labels %q and %q overlap (%+v / %+v)", name, a.Label, b.Label, a.LabelR, b.LabelR)
			}
		}
		// The label sits on its own path.
		cx, cy := a.LabelR.X+a.LabelR.W*0.5, a.LabelR.Y+a.LabelR.H*0.5
		if d := distToPolySq(cx, cy, a.Points); d > 1 {
			t.Fatalf("%s: label %q is %.1fpx off its own path", name, a.Label, sqrtF(d))
		}
	}
	return routes
}

func sqrtF(v float32) float32 { return float32(math.Sqrt(float64(v))) }

func TestDAGRoutingRynFixIsClean(t *testing.T) {
	nodes, edges := rynFixLayout()
	routes := assertCleanDAGRouting(t, "ryn_fix", nodes, edges)
	var bundle, back *dagEdgeRoute
	for i := range routes {
		switch {
		case routes[i].From == "n3":
			bundle = &routes[i]
		case routes[i].BackEdge:
			back = &routes[i]
		}
	}
	if bundle == nil || len(bundle.EdgeIdxs) != 3 || bundle.Label != "not_worse · worse · broken" || len(bundle.Stubs) != 2 {
		t.Fatalf("n3→n5 edges must be one bundled route with a combined label, got %+v", bundle)
	}
	if back == nil || back.Label != "↻ rework" {
		t.Fatalf("back edge route missing: %+v", back)
	}
	// (c) the back-edge label sits on its own channel, clear of n4's port column.
	n4 := nodes[3]
	col := ui.Rect{X: n4.X + dagNodeW - 30, Y: n4.Y, W: 60, H: dagNodeHeight(n4)}
	if rectsOverlap(back.LabelR, col) {
		t.Fatalf("rework label %+v sits on n4's port column", back.LabelR)
	}
	// Hit testing resolves each bundled port stub to its own edge.
	for i, st := range bundle.Stubs {
		mx, my := (st[0].X+st[1].X)*0.5, st[0].Y
		if got := hitTestDAGEdgeRoutes(routes, mx, my, 6); got != bundle.StubIdx[i] {
			t.Fatalf("stub %d hit = %d, want %d", i, got, bundle.StubIdx[i])
		}
	}
	lr := bundle.LabelR
	if got := hitTestDAGEdgeRoutes(routes, lr.X+lr.W*0.5, lr.Y+lr.H*0.5, 6); got != bundle.EdgeIdxs[0] {
		t.Fatalf("label hit = %d, want %d", got, bundle.EdgeIdxs[0])
	}
}

func TestDAGRoutingTargetBelowLeftAvoidsOtherPorts(t *testing.T) {
	nodes, edges := rynSweepLayout()
	routes := assertCleanDAGRouting(t, "ryn_sweep", nodes, edges)
	for _, rt := range routes {
		if rt.From == "n2" && !strings.Contains(rt.Label, "not_worse") {
			t.Fatalf("n2→n3 edges must bundle, got %q", rt.Label)
		}
	}
}

func TestDAGRoutingBundleLabelClearsBusJoint(t *testing.T) {
	nodes, edges := rynFixLayout()
	for _, rt := range routeDAGEdges(nodes, edges) {
		for _, st := range rt.Stubs {
			bus := dagSeg{st[1], st[2]}
			if segHitsRect(bus, rt.LabelR) || segHitsRect(dagSeg{st[0], st[1]}, rt.LabelR) {
				t.Fatalf("label %q %+v covers its bundle joint %+v", rt.Label, rt.LabelR, st)
			}
		}
	}
}

// TestDAGCanvasRendersRoutedRynFix paints the ryn_fix canvas end to end (set
// KEPHAL_WALLPAPER_SHOT_DIR to save dag-ryn-fix-routing.png for review).
func TestDAGCanvasRendersRoutedRynFix(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.workbench.ternLoaded = true
	s.setWorkbenchMode(workbenchDAG)
	nodes, edges := rynFixLayout()
	d := &s.workbench.dag
	d.workflow = app.DAGWorkflow{ID: "ryn_fix", Name: "ryn_fix", Nodes: nodes, Edges: edges}
	d.needsFit = true
	tt := ui.NewTester(s.view, 1600, 980)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	for i := 0; i < 4; i++ {
		tt.Frame()
	}
	saveShotIfRequested(t, "dag-ryn-fix-routing", tt.Image())
}
