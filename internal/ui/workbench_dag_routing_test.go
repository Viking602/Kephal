package ui

import (
	"fmt"
	"math"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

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

// routeEnds returns a route's input port and every output port it leaves from
// (its anchor plus bundled stubs).
func routeEnds(rt dagEdgeRoute) (dst dagPt, srcs []dagPt) {
	dst = rt.Points[len(rt.Points)-1]
	srcs = []dagPt{rt.Points[0]}
	for _, st := range rt.Stubs {
		srcs = append(srcs, st[0])
	}
	return dst, srcs
}

// assertNoSharedRuns fails when two different routes run along the same line (or
// hug each other closer than one lane) outside the stub zone of a port both use:
// routes into one input port may meet only on its last dagRouteStub, routes out
// of one output port only on its first.
func assertNoSharedRuns(t *testing.T, name string, routes []dagEdgeRoute) {
	t.Helper()
	for i := range routes {
		for j := i + 1; j < len(routes); j++ {
			a, b := routes[i], routes[j]
			da, sa := routeEnds(a)
			db, sb := routeEnds(b)
			var zones []ui.Rect
			if da == db {
				zones = append(zones, ui.Rect{X: da.X - dagRouteStub, Y: da.Y - 100, W: dagRouteStub, H: 200})
			}
			for _, p := range sa {
				for _, q := range sb {
					if p == q {
						zones = append(zones, ui.Rect{X: p.X, Y: p.Y - 100, W: dagRouteStub, H: 200})
					}
				}
			}
			for _, x := range routeSegs(a) {
				for _, y := range routeSegs(b) {
					if x.horizontal() != y.horizontal() {
						continue
					}
					xlo, xhi, xat := segSpan(x)
					ylo, yhi, yat := segSpan(y)
					lo, hi := max(xlo, ylo), min(xhi, yhi)
					if hi-lo <= 1 || absF32(xat-yat) >= dagRouteLane-0.5 {
						continue
					}
					if out := dagSpanOutside(lo, hi, xat, x.horizontal(), zones); out > 1 {
						what := "share a collinear run"
						if absF32(xat-yat) >= 0.5 {
							what = fmt.Sprintf("run %.1fpx apart (< lane %.0f)", absF32(xat-yat), dagRouteLane)
						}
						t.Fatalf("%s: routes %v (%s) and %v (%s) %s over %.1fpx: %+v / %+v",
							name, a.EdgeIdxs, a.Label, b.EdgeIdxs, b.Label, what, out, x, y)
					}
				}
			}
		}
	}
}

// dagRouteCrossings counts interior crossings between two routes' paths.
func dagRouteCrossings(a, b dagEdgeRoute) int {
	n := 0
	for _, x := range polySegs(a.Points) {
		for _, y := range polySegs(b.Points) {
			if x.horizontal() == y.horizontal() {
				continue
			}
			h, v := x, y
			if !x.horizontal() {
				h, v = y, x
			}
			hlo, hhi, hy := segSpan(h)
			vlo, vhi, vx := segSpan(v)
			if vx > hlo+0.5 && vx < hhi-0.5 && hy > vlo+0.5 && hy < vhi-0.5 {
				n++
			}
		}
	}
	return n
}

func TestDAGRoutingRynFixHasNoSharedRuns(t *testing.T) {
	nodes, edges := rynFixLayout()
	routes := assertCleanDAGRouting(t, "ryn_fix", nodes, edges)
	assertNoSharedRuns(t, "ryn_fix", routes)

	byTarget := func(to string) []dagEdgeRoute {
		var out []dagEdgeRoute
		for _, rt := range routes {
			if edges[rt.EdgeIdxs[0]].To == to {
				out = append(out, rt)
			}
		}
		return out
	}
	// n1 `pushed` fans out to n2 (up) and n4 (down): two trunks, not one.
	var trunks []float32
	for _, rt := range routes {
		if rt.From != "n1" {
			continue
		}
		for _, sg := range polySegs(rt.Points) {
			if !sg.horizontal() && sg.length() > 100 {
				trunks = append(trunks, sg.a.X)
			}
		}
	}
	if len(trunks) != 2 || absF32(trunks[0]-trunks[1]) < dagRouteLane {
		t.Fatalf("n1 fan-out must use two vertical trunks at least a lane apart, got %v", trunks)
	}
	// n2, n3 and n4 converge on n5 on three separate lanes, without crossing.
	into5 := byTarget("n5")
	if len(into5) != 3 {
		t.Fatalf("expected 3 routes into n5, got %d", len(into5))
	}
	lanes := map[float32]bool{}
	for _, rt := range into5 {
		pts := rt.Points
		// The approach run just before the input stub zone.
		lanes[pts[len(pts)-1].Y-dagLaneApproachY(pts)] = true
	}
	if len(lanes) != 3 {
		t.Fatalf("routes into n5 must approach on 3 distinct lanes, got %v", lanes)
	}
	for i := range into5 {
		for j := i + 1; j < len(into5); j++ {
			if n := dagRouteCrossings(into5[i], into5[j]); n > 0 {
				t.Fatalf("routes %q and %q into n5 cross %d times", into5[i].Label, into5[j].Label, n)
			}
		}
	}
	// The rework back edge takes its own outer channel: its long run lies above
	// or below every card and it crosses no other route.
	for _, rt := range routes {
		if !rt.BackEdge {
			continue
		}
		var run dagSeg
		for _, sg := range polySegs(rt.Points) {
			if sg.horizontal() && sg.length() > run.length() {
				run = sg
			}
		}
		above, below := true, true
		for _, n := range nodes {
			r := dagNodeRect(n)
			above = above && run.a.Y < r.Y-dagRouteMargin
			below = below && run.a.Y > r.Y+r.H+dagRouteMargin
		}
		if !above && !below {
			t.Fatalf("back edge run %+v is not in an outer channel", run)
		}
		for _, o := range routes {
			if o.BackEdge {
				continue
			}
			if n := dagRouteCrossings(rt, o); n > 0 {
				t.Fatalf("back edge crosses route %q %d times", o.Label, n)
			}
		}
	}
}

// dagLaneApproachY returns the y of the last horizontal run before a route's
// input stub zone.
func dagLaneApproachY(pts []dagPt) float32 {
	t := pts[len(pts)-1]
	for i := len(pts) - 1; i > 0; i-- {
		a, b := pts[i-1], pts[i]
		if a.Y == b.Y && min(a.X, b.X) < t.X-dagRouteStub {
			return t.Y - a.Y
		}
	}
	return 0
}

// fanInLayout has n sources (above, level with and below the target, near and
// far) all feeding one target input port.
func fanInLayout(n int) ([]app.DAGNode, []app.DAGEdge) {
	nodes := []app.DAGNode{{ID: "t", X: 1500, Y: 600, Title: "target", Kind: "judge", Outputs: []string{"ok"}}}
	var edges []app.DAGEdge
	pos := [][2]float32{{100, 100}, {100, 600}, {100, 1100}, {700, 300}, {700, 900}, {700, 1400}, {100, 1600}}
	for i := 0; i < n; i++ {
		id := fmt.Sprintf("s%d", i)
		nodes = append(nodes, app.DAGNode{ID: id, X: pos[i][0], Y: pos[i][1], Title: id, Kind: "agent", Outputs: []string{"done", "fail"}})
		edges = append(edges, app.DAGEdge{From: id, FromPort: "done", To: "t", Label: "done"})
	}
	return nodes, edges
}

func TestDAGRoutingFanInConvergesOnlyOnInputStub(t *testing.T) {
	for _, n := range []int{3, 4, 5, 7} {
		nodes, edges := fanInLayout(n)
		name := fmt.Sprintf("fan-in %d", n)
		routes := assertCleanDAGRouting(t, name, nodes, edges)
		assertNoSharedRuns(t, name, routes)
		if n > 5 {
			continue
		}
		for i := range routes {
			for j := i + 1; j < len(routes); j++ {
				if c := dagRouteCrossings(routes[i], routes[j]); c > 0 {
					t.Fatalf("%s: routes from %s and %s cross %d times", name, routes[i].From, routes[j].From, c)
				}
			}
		}
	}
}

func TestDAGRoutingFanOutFromOnePort(t *testing.T) {
	nodes := []app.DAGNode{
		{ID: "s", X: 100, Y: 500, Title: "s", Kind: "agent", Outputs: []string{"go", "stop"}},
		{ID: "a", X: 700, Y: 100, Title: "a", Kind: "exec"},
		{ID: "b", X: 700, Y: 500, Title: "b", Kind: "exec"},
		{ID: "c", X: 700, Y: 900, Title: "c", Kind: "exec"},
	}
	var edges []app.DAGEdge
	for _, to := range []string{"a", "b", "c"} {
		edges = append(edges, app.DAGEdge{From: "s", FromPort: "go", To: to, Label: "go"})
	}
	routes := assertCleanDAGRouting(t, "fan-out", nodes, edges)
	assertNoSharedRuns(t, "fan-out", routes)
}

// The router is a pure function of the layout: routing twice gives the same
// paths, and moving every card by the same amount moves every path with it.
func TestDAGRoutingDeterministicAndTranslationStable(t *testing.T) {
	nodes, edges := rynFixLayout()
	a, b := routeDAGEdges(nodes, edges), routeDAGEdges(nodes, edges)
	if !reflect.DeepEqual(a, b) {
		t.Fatal("routing the same layout twice gave different routes")
	}
	moved := slices.Clone(nodes)
	for i := range moved {
		moved[i].X += 40
		moved[i].Y += 64
	}
	c := routeDAGEdges(moved, edges)
	for i := range a {
		if len(a[i].Points) != len(c[i].Points) {
			t.Fatalf("route %d changed shape under translation: %v vs %v", i, a[i].Points, c[i].Points)
		}
		for k, p := range a[i].Points {
			if q := c[i].Points[k]; q.X != p.X+40 || q.Y != p.Y+64 {
				t.Fatalf("route %d point %d: %+v moved to %+v", i, k, p, q)
			}
		}
	}
}

// Dragging a card a pixel at a time moves its routes smoothly: no route flips
// to a different shape or lane back and forth between neighbouring frames.
func TestDAGRoutingStableWhileDragging(t *testing.T) {
	nodes, edges := rynFixLayout()
	shape := func(rts []dagEdgeRoute) string {
		var sb strings.Builder
		for _, rt := range rts {
			fmt.Fprintf(&sb, "%v:%d;", rt.EdgeIdxs, len(rt.Points))
		}
		return sb.String()
	}
	var shapes []string
	for dy := float32(0); dy <= 60; dy++ {
		moved := slices.Clone(nodes)
		moved[3].Y += dy // n4
		rts := routeDAGEdges(moved, edges)
		assertNoSharedRuns(t, fmt.Sprintf("drag n4 +%v", dy), rts)
		shapes = append(shapes, shape(rts))
	}
	for i := 2; i < len(shapes); i++ {
		if shapes[i] == shapes[i-2] && shapes[i] != shapes[i-1] {
			t.Fatalf("route shapes flicker while dragging at frame %d: %s / %s", i, shapes[i-1], shapes[i])
		}
	}
}

// dagGridLayout is a 6x5 grid of 30 cards with forward edges to the next column
// and a few back edges.
func dagGridLayout() ([]app.DAGNode, []app.DAGEdge) {
	var nodes []app.DAGNode
	var edges []app.DAGEdge
	id := func(c, r int) string { return fmt.Sprintf("c%dr%d", c, r) }
	for c := 0; c < 6; c++ {
		for r := 0; r < 5; r++ {
			nodes = append(nodes, app.DAGNode{ID: id(c, r), X: float32(60 + c*560), Y: float32(80 + r*300), Title: id(c, r), Kind: "agent", Outputs: []string{"ok", "fail"}})
			if c < 5 {
				edges = append(edges, app.DAGEdge{From: id(c, r), FromPort: "ok", To: id(c+1, r), Label: "ok"})
				edges = append(edges, app.DAGEdge{From: id(c, r), FromPort: "fail", To: id(c+1, (r+1)%5), Label: "fail"})
			}
		}
	}
	edges = append(edges,
		app.DAGEdge{From: id(5, 0), FromPort: "fail", To: id(0, 0), Label: "retry", BackEdge: true},
		app.DAGEdge{From: id(3, 4), FromPort: "fail", To: id(1, 2), Label: "rework", BackEdge: true},
	)
	return nodes, edges
}

func TestDAGRoutingGridOf30(t *testing.T) {
	nodes, edges := dagGridLayout()
	start := time.Now()
	routes := routeDAGEdges(nodes, edges)
	t.Logf("routed %d nodes / %d edges in %v", len(nodes), len(edges), time.Since(start))
	assertNoSharedRuns(t, "grid", routes)
}

func BenchmarkDAGRoutingGridOf30(b *testing.B) {
	nodes, edges := dagGridLayout()
	for b.Loop() {
		routeDAGEdges(nodes, edges)
	}
}
