package ui

import (
	"cmp"
	"math"
	"slices"
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
)

// Obstacle-aware orthogonal edge routing for the DAG canvas.
//
// Every edge leaves its source port to the right and enters the target's input
// port from the left. Paths are orthogonal polylines (drawn with rounded
// corners) that never cross a node card: a route either jogs through a free
// vertical channel between node columns (Z route) or detours through a free
// horizontal channel above/below the cards (C route, used when the target is
// left of the source). Back edges always take their own outer channel above or
// below the cards they span. Edges from one source node to the same target are
// bundled into one path with a combined label, and labels are placed so they
// never overlap a card or another label.
//
// Distinct routes never share a run. Edges are routed one at a time (forward
// before back, left to right) and each candidate path pays for running on,
// hugging, touching or crossing a route placed earlier, so parallel runs take
// separate channels dagRouteLane apart. Routes sharing a port fan out of / into
// it on separate port lanes and only meet inside that port's short stub zone.
// The router is deterministic: the same layout always yields the same paths.

const (
	dagRouteStub      float32 = 24 // straight run out of / into a port (its stub zone)
	dagRouteBusX      float32 = 12 // where bundled ports merge into one path
	dagRouteMargin    float32 = 14 // clearance kept around every card
	dagRouteCorner    float32 = 10 // rounded corner radius
	dagRouteLane      float32 = 10 // gap between parallel routes and between port lanes
	dagLabelH         float32 = 21
	dagLabelClear     float32 = 4
	dagRouteOverlapC  float32 = 2400 // cost of running on (or hugging) another route
	dagRouteCrossC    float32 = 90   // cost of crossing another route
	dagRoutePortLanes         = 4    // port lanes on each side of a shared port
)

type dagPt struct{ X, Y float32 }

// dagEdgeRoute is one drawn path. Several edges with the same source node, target
// node and back-edge flag share one route.
type dagEdgeRoute struct {
	EdgeIdxs []int     // workflow edge indexes drawn by this route (first = primary)
	Points   []dagPt   // orthogonal polyline from the anchor port to the target input
	Stubs    [][]dagPt // per extra bundled port: polyline joining the anchor bus
	StubIdx  []int     // edge index of each stub
	Label    string    // combined label ("not_worse · worse · broken")
	LabelR   ui.Rect   // label pill rect (zero W when unlabeled)
	BackEdge bool
	From     string
}

type dagSeg struct {
	a, b dagPt
}

func (sg dagSeg) horizontal() bool { return sg.a.Y == sg.b.Y }

func (sg dagSeg) length() float32 { return absF32(sg.b.X-sg.a.X) + absF32(sg.b.Y-sg.a.Y) }

func dagNodeRect(n app.DAGNode) ui.Rect {
	return ui.Rect{X: n.X, Y: n.Y, W: dagNodeW, H: dagNodeHeight(n)}
}

func inflateRect(r ui.Rect, m float32) ui.Rect {
	return ui.Rect{X: r.X - m, Y: r.Y - m, W: r.W + 2*m, H: r.H + 2*m}
}

func rectsOverlap(a, b ui.Rect) bool {
	return a.X < b.X+b.W && b.X < a.X+a.W && a.Y < b.Y+b.H && b.Y < a.Y+a.H
}

// segHitsRect reports whether an axis-aligned segment passes through r's interior.
func segHitsRect(sg dagSeg, r ui.Rect) bool {
	minX, maxX := min(sg.a.X, sg.b.X), max(sg.a.X, sg.b.X)
	minY, maxY := min(sg.a.Y, sg.b.Y), max(sg.a.Y, sg.b.Y)
	return maxX > r.X && minX < r.X+r.W && maxY > r.Y && minY < r.Y+r.H
}

func polySegs(pts []dagPt) []dagSeg {
	out := make([]dagSeg, 0, len(pts))
	for i := 1; i < len(pts); i++ {
		if pts[i] != pts[i-1] {
			out = append(out, dagSeg{pts[i-1], pts[i]})
		}
	}
	return out
}

// simplifyPoly drops duplicate and collinear points.
func simplifyPoly(pts []dagPt) []dagPt {
	return simplifyPolyInPlace(slices.Clone(pts))
}

// simplifyPolyInPlace is simplifyPoly reusing pts' storage.
func simplifyPolyInPlace(pts []dagPt) []dagPt {
	out := pts[:0]
	for _, p := range pts {
		if len(out) > 0 && out[len(out)-1] == p {
			continue
		}
		if len(out) >= 2 {
			a, b := out[len(out)-2], out[len(out)-1]
			if (a.X == b.X && b.X == p.X) || (a.Y == b.Y && b.Y == p.Y) {
				out[len(out)-1] = p
				continue
			}
		}
		out = append(out, p)
	}
	return out
}

// dagLabelWidth estimates the pill width of an edge label (10px code font).
func dagLabelWidth(label string) float32 {
	var w float32
	for _, r := range label {
		if r < utf8.RuneSelf {
			w += 6.2
		} else {
			w += 10.5
		}
	}
	return clampF32(w+18, 34, 240)
}

func dagEdgeDisplayLabel(e app.DAGEdge) string {
	lbl := strings.TrimSpace(e.Label)
	if lbl == "" {
		lbl = strings.TrimSpace(e.FromPort)
	}
	return lbl
}

func dagEdgeSourcePort(e app.DAGEdge) string {
	if e.FromPort == "" && e.Label != "" {
		return e.Label
	}
	return e.FromPort
}

// routeDAGEdges computes routes for all edges of a workflow.
func routeDAGEdges(nodes []app.DAGNode, edges []app.DAGEdge) []dagEdgeRoute {
	nodeByID := make(map[string]app.DAGNode, len(nodes))
	nodeIdx := make(map[string]int, len(nodes))
	obstacles := make([]ui.Rect, 0, len(nodes))
	for i, n := range nodes {
		nodeByID[n.ID] = n
		nodeIdx[n.ID] = i
		obstacles = append(obstacles, inflateRect(dagNodeRect(n), dagRouteMargin))
	}

	// 1. Bundle edges by (from, to, backEdge).
	type bundleKey struct {
		from, to string
		back     bool
	}
	var order []bundleKey
	groups := make(map[bundleKey][]int)
	for i, e := range edges {
		if _, ok := nodeByID[e.From]; !ok {
			continue
		}
		if _, ok := nodeByID[e.To]; !ok {
			continue
		}
		k := bundleKey{e.From, e.To, e.BackEdge}
		if _, seen := groups[k]; !seen {
			order = append(order, k)
		}
		groups[k] = append(groups[k], i)
	}

	// Route forward edges first, then back edges, so loops pick their outer
	// channels around the already-drawn forward structure. Within each class,
	// shorter edges go first: the first route into a port takes the port line and
	// longer ones nest outside it, so parallel lanes stay sorted and do not cross.
	span := func(k bundleKey) float32 {
		a, b := nodeByID[k.from], nodeByID[k.to]
		return absF32(b.X-(a.X+dagNodeW)) + absF32(b.Y-a.Y)
	}
	sort.SliceStable(order, func(i, j int) bool {
		a, b := order[i], order[j]
		if a.back != b.back {
			return !a.back
		}
		if sa, sb := span(a), span(b); sa != sb {
			return sa < sb
		}
		na, nb := nodeByID[a.from], nodeByID[b.from]
		if na.X != nb.X {
			return na.X < nb.X
		}
		return na.Y < nb.Y
	})

	// 2. Anchor each bundle on its middle port (ports in top-to-bottom order).
	type item struct {
		k      bundleKey
		idxs   []int
		anchor int
		s, t   dagPt
		os, ot []float32 // candidate lanes at the output / input port
	}
	items := make([]item, len(order))
	for n, k := range order {
		idxs := groups[k]
		src, dst := nodeByID[k.from], nodeByID[k.to]
		sort.SliceStable(idxs, func(i, j int) bool {
			_, yi := dagOutputPortPos(src, dagEdgeSourcePort(edges[idxs[i]]))
			_, yj := dagOutputPortPos(src, dagEdgeSourcePort(edges[idxs[j]]))
			return yi < yj
		})
		anchor := idxs[len(idxs)/2]
		ax, ay := dagOutputPortPos(src, dagEdgeSourcePort(edges[anchor]))
		tx, ty := dagInputPortPos(dst)
		items[n] = item{k: k, idxs: idxs, anchor: anchor, s: dagPt{ax, ay}, t: dagPt{tx, ty}}
	}

	// 3. Forward routes sharing a port get its lanes in the order of their far
	// ends, so their runs stack the way they arrive and need not cross. Back
	// edges take the nearest free lanes when they are routed.
	rr := newDAGRouter(obstacles)
	byPort := func(out bool) map[dagPt][]int {
		m := map[dagPt][]int{}
		for n, it := range items {
			if it.k.back {
				continue
			}
			p := it.t
			if out {
				p = it.s
			}
			m[p] = append(m[p], n)
		}
		return m
	}
	for _, out := range []bool{true, false} {
		for p, ns := range byPort(out) {
			far := make([]dagPt, len(ns))
			for i, n := range ns {
				far[i] = items[n].s
				if out {
					far[i] = items[n].t
				}
			}
			for i, o := range dagAssignPortLanes(p.Y, far) {
				it := &items[ns[i]]
				if out {
					it.os = []float32{o}
					rr.srcLanes[p] = append(rr.srcLanes[p], o)
				} else {
					it.ot = []float32{o}
					rr.dstLanes[p] = append(rr.dstLanes[p], o)
				}
			}
		}
	}

	// 4. Route.
	routes := make([]dagEdgeRoute, 0, len(items))
	for _, it := range items {
		k, idxs, anchor := it.k, it.idxs, it.anchor
		route := dagEdgeRoute{From: k.from, BackEdge: k.back}
		route.EdgeIdxs = append([]int{anchor}, slices.DeleteFunc(slices.Clone(idxs), func(i int) bool { return i == anchor })...)
		var labels []string
		for _, i := range idxs {
			if l := dagEdgeDisplayLabel(edges[i]); l != "" && !slices.Contains(labels, l) {
				labels = append(labels, l)
			}
		}
		route.Label = strings.Join(labels, " · ")
		if k.back {
			if route.Label == "" {
				route.Label = "↻ loop"
			} else {
				route.Label = "↻ " + route.Label
			}
		}

		os, ot := it.os, it.ot
		if os == nil {
			os = dagPortLaneCands(rr.srcLanes[it.s])
		}
		if ot == nil {
			ot = dagPortLaneCands(rr.dstLanes[it.t])
		}
		var srcLane float32
		route.Points, srcLane = rr.route(it.s, it.t, nodeIdx[k.from], nodeIdx[k.to], k.back, os, ot)
		busX := dagRouteBusX
		if srcLane != 0 {
			busX = min(busX, dagLaneJog(srcLane)-3)
		}
		src := nodeByID[k.from]
		for _, i := range idxs {
			if i == anchor {
				continue
			}
			px, py := dagOutputPortPos(src, dagEdgeSourcePort(edges[i]))
			if py == it.s.Y {
				continue // same port: shares the anchor path entirely
			}
			stub := []dagPt{{px, py}, {px + busX, py}, {px + busX, it.s.Y}}
			route.Stubs = append(route.Stubs, stub)
			route.StubIdx = append(route.StubIdx, i)
			rr.addUsed(stub, stub[0], it.t)
		}
		routes = append(routes, route)
	}

	placeDAGEdgeLabels(routes, nodes)
	return routes
}

// dagAssignPortLanes gives each route meeting at a port (at height portY) a lane
// offset in the top-to-bottom order of its far end, centred on the port line:
// routes from above stack above it, routes from below under it. Ties on height
// put the far end nearer the port on the inner lane.
func dagAssignPortLanes(portY float32, far []dagPt) []float32 {
	idx := make([]int, len(far))
	above, below, level := 0, 0, 0
	for i, p := range far {
		idx[i] = i
		switch {
		case p.Y < portY-0.5:
			above++
		case p.Y > portY+0.5:
			below++
		default:
			level++
		}
	}
	key := func(p dagPt) float32 {
		if p.Y < portY {
			return -p.X // above: the far end farther along stacks innermost (last)
		}
		return p.X
	}
	sort.SliceStable(idx, func(a, b int) bool {
		pa, pb := far[idx[a]], far[idx[b]]
		if pa.Y != pb.Y {
			return pa.Y < pb.Y
		}
		return key(pa) < key(pb)
	})
	zero := above // first level route, or the first route from below
	if level == 0 && above > 0 && above >= below {
		zero = above - 1
	}
	out := make([]float32, len(far))
	for rank, i := range idx {
		k := min(max(rank-zero, -dagRoutePortLanes), dagRoutePortLanes)
		out[i] = float32(k) * dagRouteLane
	}
	return out
}

// dagRouteCache keeps the routes of the last layout routed, so repaints that
// move no card and change no edge (hover, panning, the running-node pulse)
// reuse them instead of routing again.
type dagRouteCache struct {
	valid  bool
	nodes  []dagRouteNodeKey
	edges  []app.DAGEdge
	routes []dagEdgeRoute
}

// dagRouteNodeKey is what routing reads from a card: its id, position and ports.
type dagRouteNodeKey struct {
	id   string
	x, y float32
	outs []string
}

func (c *dagRouteCache) get(nodes []app.DAGNode, edges []app.DAGEdge) []dagEdgeRoute {
	if c.valid && len(c.nodes) == len(nodes) && slices.Equal(c.edges, edges) {
		same := true
		for i, n := range nodes {
			k := &c.nodes[i]
			if k.id != n.ID || k.x != n.X || k.y != n.Y || !slices.Equal(k.outs, n.Outputs) {
				same = false
				break
			}
		}
		if same {
			return c.routes
		}
	}
	c.nodes = c.nodes[:0]
	for _, n := range nodes {
		c.nodes = append(c.nodes, dagRouteNodeKey{n.ID, n.X, n.Y, slices.Clone(n.Outputs)})
	}
	c.edges = append(c.edges[:0], edges...)
	c.routes = routeDAGEdges(nodes, edges)
	c.valid = true
	return c.routes
}

// dagUsedSeg is a segment of an already routed edge together with the output
// port it leaves and the input port it enters.
type dagUsedSeg struct {
	dagRun
	src, dst dagPt
}

// dagRouter routes edges one at a time against the cards and every route placed
// so far. Distinct routes never share a run: parallel runs take separate
// channels dagRouteLane apart, and routes that share a port fan out of / into it
// on separate port lanes that only meet inside the port's own short stub zone.
type dagRouter struct {
	obstacles []ui.Rect
	xs, ys    []float32 // channels beside card edges (sorted, deduplicated)
	used      []dagUsedSeg
	srcLanes  map[dagPt][]float32 // lane offsets taken at each output port
	dstLanes  map[dagPt][]float32 // lane offsets taken at each input port
	maxY      float32

	raw, simp []dagPt // scratch buffers reused across candidates
	cands     []dagRouteCand
	xbuf      []float32
	zones     []ui.Rect
}

func newDAGRouter(obstacles []ui.Rect) *dagRouter {
	rr := &dagRouter{
		obstacles: obstacles,
		srcLanes:  map[dagPt][]float32{},
		dstLanes:  map[dagPt][]float32{},
		maxY:      -float32(math.MaxFloat32),
	}
	minY := float32(math.MaxFloat32)
	for _, r := range obstacles {
		rr.xs = append(rr.xs, r.X-dagRouteLane, r.X+r.W+dagRouteLane)
		rr.ys = append(rr.ys, r.Y-dagRouteLane, r.Y+r.H+dagRouteLane)
		minY, rr.maxY = min(minY, r.Y), max(rr.maxY, r.Y+r.H)
	}
	if len(obstacles) > 0 {
		rr.ys = append(rr.ys, minY-2*dagRouteLane, rr.maxY+2*dagRouteLane)
	}
	slices.Sort(rr.xs)
	slices.Sort(rr.ys)
	rr.xs = slices.Compact(rr.xs)
	rr.ys = slices.Compact(rr.ys)
	return rr
}

func (rr *dagRouter) addUsed(pts []dagPt, src, dst dagPt) {
	for _, sg := range polySegs(pts) {
		rr.used = append(rr.used, dagUsedSeg{runOf(sg), src, dst})
	}
}

// dagPortZone is the stub zone of a port: the short run out of an output port
// (out) or into an input port inside which routes sharing that port may meet.
func dagPortZone(p dagPt, out bool) ui.Rect {
	h := (float32(dagRoutePortLanes) + 0.5) * dagRouteLane
	x := p.X - dagRouteStub
	if out {
		x = p.X
	}
	return ui.Rect{X: x - 0.5, Y: p.Y - h, W: dagRouteStub + 1, H: 2 * h}
}

// dagLaneJog is how far from its port a route on port lane offset o jogs onto
// the port line. Outer lanes jog nearer the port, so nested lanes never cross.
func dagLaneJog(o float32) float32 {
	k := float32(math.Round(float64(absF32(o) / dagRouteLane)))
	return dagRouteStub - 6 - (k-1)*3
}

// dagPortLaneCands lists the lane offsets a new route may take at a port: the
// port line itself while it is free, else the nearest free lane on each side.
func dagPortLaneCands(taken []float32) []float32 {
	if !slices.Contains(taken, 0) {
		return []float32{0}
	}
	var out []float32
	for _, side := range []float32{-1, 1} {
		for k := 1; k <= dagRoutePortLanes; k++ {
			if o := side * float32(k) * dagRouteLane; !slices.Contains(taken, o) {
				out = append(out, o)
				break
			}
		}
	}
	if len(out) == 0 {
		out = []float32{0} // saturated port: share the port line
	}
	return out
}

func segSpan(sg dagSeg) (lo, hi, at float32) {
	if sg.horizontal() {
		return min(sg.a.X, sg.b.X), max(sg.a.X, sg.b.X), sg.a.Y
	}
	return min(sg.a.Y, sg.b.Y), max(sg.a.Y, sg.b.Y), sg.a.X
}

func ptInRect(r ui.Rect, x, y float32) bool {
	return x >= r.X && x <= r.X+r.W && y >= r.Y && y <= r.Y+r.H
}

// segTouchesRect reports whether an axis-aligned segment meets r (edges included).
func segTouchesRect(sg dagSeg, r ui.Rect) bool {
	return max(sg.a.X, sg.b.X) >= r.X && min(sg.a.X, sg.b.X) <= r.X+r.W &&
		max(sg.a.Y, sg.b.Y) >= r.Y && min(sg.a.Y, sg.b.Y) <= r.Y+r.H
}

// dagSpanOutside is the length of the run [lo, hi] on line at (horizontal or
// vertical) that lies outside every zone.
func dagSpanOutside(lo, hi, at float32, horizontal bool, zones []ui.Rect) float32 {
	out := hi - lo
	for _, z := range zones {
		zlo, zhi, zat0, zat1 := z.X, z.X+z.W, z.Y, z.Y+z.H
		if !horizontal {
			zlo, zhi, zat0, zat1 = z.Y, z.Y+z.H, z.X, z.X+z.W
		}
		if at >= zat0 && at <= zat1 {
			out -= max(0, min(hi, zhi)-max(lo, zlo))
		}
	}
	return out
}

// dagRun is an axis-aligned segment as the run [lo, hi] along the line at.
type dagRun struct {
	h          bool // horizontal: at is y, lo/hi are x
	lo, hi, at float32
}

func runOf(sg dagSeg) dagRun {
	lo, hi, at := segSpan(sg)
	return dagRun{sg.horizontal(), lo, hi, at}
}

// dagRunConflict is the cost of placing run a next to run u of another route.
// Sharing u's line or hugging it closer than a lane costs an overlap; a
// collinear run continuing u's line, or a corner touching u, reads as a joint
// and costs a fraction of that; a clean crossing costs dagRouteCrossC. Contact
// inside a port zone both routes share (zones) is free.
func dagRunConflict(a, u dagRun, zones []ui.Rect) float32 {
	if a.h == u.h {
		d := absF32(a.at - u.at)
		if d >= dagRouteLane-0.5 {
			return 0
		}
		lo, hi := max(a.lo, u.lo), min(a.hi, u.hi)
		if hi-lo > 0.5 {
			if dagSpanOutside(lo, hi, a.at, a.h, zones) <= 0.5 && dagSpanOutside(lo, hi, u.at, a.h, zones) <= 0.5 {
				return 0
			}
			return dagRouteOverlapC
		}
		if d < 0.5 && lo-hi <= 4*dagRouteLane {
			m := (lo + hi) * 0.5
			x, y := m, a.at
			if !a.h {
				x, y = a.at, m
			}
			for _, z := range zones {
				if ptInRect(z, x, y) {
					return 0
				}
			}
			return dagRouteOverlapC * 0.25
		}
		return 0
	}
	h, v := a, u
	if !a.h {
		h, v = u, a
	}
	const tol = dagRouteLane * 0.5
	if v.at < h.lo-tol || v.at > h.hi+tol || h.at < v.lo-tol || h.at > v.hi+tol {
		return 0
	}
	for _, z := range zones {
		if ptInRect(z, v.at, h.at) {
			return 0
		}
	}
	if v.at > h.lo+tol && v.at < h.hi-tol && h.at > v.lo+tol && h.at < v.hi-tol {
		return dagRouteCrossC
	}
	return dagRouteOverlapC * 0.5
}

// dagRouteCand is one candidate path shape on output lane os and input lane ot:
// straight (the lanes line up), Z (through vertical channel x) or C (out to
// column x, along channel y, back along column xb).
type dagRouteCand struct {
	os, ot   float32
	c        bool
	x, y, xb float32
	base     float32 // length + bends + bias: a lower bound of the full cost
	seq      int
	straight bool
}

// route picks the cheapest card-free orthogonal path from output port s to
// input port t on one of the given port lanes, records it as used, and returns
// it with its output-port lane. Candidates are tried cheapest-first by length,
// so the costly conflict checks stop as soon as no longer path can win.
func (rr *dagRouter) route(s, t dagPt, srcObs, dstObs int, back bool, srcCands, dstCands []float32) ([]dagPt, float32) {
	srcZ, dstZ := dagPortZone(s, true), dagPortZone(t, false)
	s1x, t1x := s.X+dagRouteStub, t.X-dagRouteStub

	// build fills rr.raw with: port s, its lane jog, the middle, the target lane jog, t.
	build := func(c dagRouteCand) []dagPt {
		ys, yt := s.Y+c.os, t.Y+c.ot
		raw := append(rr.raw[:0], s)
		if c.os != 0 {
			jx := s.X + dagLaneJog(c.os)
			raw = append(raw, dagPt{jx, s.Y}, dagPt{jx, ys})
		}
		switch {
		case c.straight:
		case c.c:
			raw = append(raw, dagPt{c.x, ys}, dagPt{c.x, c.y}, dagPt{c.xb, c.y}, dagPt{c.xb, yt})
		default:
			raw = append(raw, dagPt{c.x, ys}, dagPt{c.x, yt})
		}
		if c.ot != 0 {
			jx := t.X - dagLaneJog(c.ot)
			raw = append(raw, dagPt{jx, yt}, dagPt{jx, t.Y})
		}
		raw = append(raw, t)
		rr.raw = raw
		rr.simp = append(rr.simp[:0], raw...)
		return simplifyPolyInPlace(rr.simp)
	}
	add := func(c dagRouteCand, bias float32) {
		pts := build(c)
		c.base = bias + (absF32(c.os)+absF32(c.ot))*0.5 // prefer inner lanes
		for i := 1; i < len(pts); i++ {
			c.base += absF32(pts[i].X-pts[i-1].X) + absF32(pts[i].Y-pts[i-1].Y) + 30 // fewer bends read better
		}
		c.seq = len(rr.cands)
		rr.cands = append(rr.cands, c)
	}

	var best []dagPt
	bestCost := float32(math.MaxFloat32)
	var bestConflict, bestOs float32
	evaluate := func() {
		slices.SortFunc(rr.cands, func(a, b dagRouteCand) int {
			if a.base != b.base {
				return cmp.Compare(a.base, b.base)
			}
			return a.seq - b.seq // generation order breaks ties deterministically
		})
		for _, c := range rr.cands {
			if c.base >= bestCost {
				return // sorted: no later candidate can win
			}
			pts := build(c)
			if !rr.clearOfCards(pts, srcZ, dstZ, srcObs, dstObs) {
				continue
			}
			var conflict float32
			for i := 1; i < len(pts) && c.base+conflict < bestCost; i++ {
				conflict += rr.conflicts(dagSeg{pts[i-1], pts[i]}, s, t, srcZ, dstZ)
			}
			if c.base+conflict < bestCost {
				best = append(best[:0], pts...)
				bestCost, bestConflict, bestOs = c.base+conflict, conflict, c.os
			}
		}
	}

	if !back && t1x >= s1x {
		rr.cands = rr.cands[:0]
		mid := (s1x + t1x) * 0.5
		// Vertical channels: the midpoint, the port stubs and every card edge
		// between them, each with lanes on both sides.
		zxs := rr.xbuf[:0]
		for _, x := range append([]float32{mid, s1x, t1x}, rr.xs...) {
			if x < s1x || x > t1x {
				continue
			}
			for lane := float32(-3); lane <= 3; lane++ {
				if xx := x + lane*dagRouteLane; xx >= s1x && xx <= t1x {
					zxs = append(zxs, xx)
				}
			}
		}
		slices.Sort(zxs)
		zxs = slices.Compact(zxs)
		rr.xbuf = zxs
		for _, os := range srcCands {
			for _, ot := range dstCands {
				if s.Y+os == t.Y+ot {
					add(dagRouteCand{os: os, ot: ot, straight: true}, 0)
				}
				// Z routes through a vertical channel between the ports.
				for _, xx := range zxs {
					add(dagRouteCand{os: os, ot: ot, x: xx}, absF32(xx-mid)*0.05)
				}
			}
		}
		evaluate()
	}
	// C routes through a horizontal channel: always for back edges (which take
	// their own outer channel above or below the cards they span), and for
	// forward edges whose target lies left of the source or whose Z routes are
	// blocked or overlap another route. Detour columns stay near the ports.
	if back || best == nil || bestConflict >= dagRouteOverlapC*0.25 {
		rr.cands = rr.cands[:0]
		const detourReach float32 = 420
		var xaCands, xbCands []float32
		for k := float32(0); k <= 3; k++ {
			xaCands = append(xaCands, s1x+k*dagRouteLane)
			xbCands = append(xbCands, t1x-k*dagRouteLane)
		}
		for _, x := range rr.xs {
			if x > s1x+3*dagRouteLane && x <= s1x+detourReach {
				xaCands = append(xaCands, x)
			}
			if x < t1x-3*dagRouteLane && x >= t1x-detourReach {
				xbCands = append(xbCands, x)
			}
		}
		type chanY struct{ y, bias float32 }
		var cys []chanY
		if back {
			lo, hi := min(s1x, t1x)-detourReach, max(s1x, t1x)+detourReach
			top, bot := float32(math.MaxFloat32), -float32(math.MaxFloat32)
			for _, r := range rr.obstacles {
				if r.X+r.W >= lo && r.X <= hi {
					top, bot = min(top, r.Y), max(bot, r.Y+r.H)
				}
			}
			for k := float32(1); k <= 6; k++ {
				cys = append(cys, chanY{top - k*dagRouteLane, k}, chanY{bot + k*dagRouteLane, k})
			}
		} else {
			for _, y := range rr.ys {
				for lane := float32(-1); lane <= 1; lane++ {
					cys = append(cys, chanY{y + lane*dagRouteLane, absF32(lane)})
				}
			}
		}
		for _, os := range srcCands {
			for _, ot := range dstCands {
				for _, cy := range cys {
					for _, xa := range xaCands {
						for _, xb := range xbCands {
							add(dagRouteCand{os: os, ot: ot, c: true, x: xa, y: cy.y, xb: xb}, cy.bias)
						}
					}
				}
			}
		}
		evaluate()
	}
	if best == nil {
		// No clean route (cards overlap each other): go below everything.
		y := rr.maxY + 3*dagRouteLane
		best = simplifyPoly([]dagPt{s, {s1x, s.Y}, {s1x, y}, {t1x, y}, {t1x, t.Y}, t})
		bestOs = 0
	}
	if back {
		bestOt := t.Y - best[len(best)-2].Y
		rr.srcLanes[s] = append(rr.srcLanes[s], bestOs)
		rr.dstLanes[t] = append(rr.dstLanes[t], bestOt)
	}
	rr.addUsed(best, s, t)
	return best, bestOs
}

// clearOfCards reports whether no segment of pts passes through a card's
// clearance. Segments meeting a port's own stub zone sit inside that card's
// clearance and are exempt from it.
func (rr *dagRouter) clearOfCards(pts []dagPt, srcZ, dstZ ui.Rect, srcObs, dstObs int) bool {
	for i := 1; i < len(pts); i++ {
		sg := dagSeg{pts[i-1], pts[i]}
		nearSrc, nearDst := segTouchesRect(sg, srcZ), segTouchesRect(sg, dstZ)
		for oi, r := range rr.obstacles {
			if (oi == srcObs && nearSrc) || (oi == dstObs && nearDst) {
				continue
			}
			if segHitsRect(sg, r) {
				return false
			}
		}
	}
	return true
}

// conflicts sums dagRunConflict of sg (of the route s→t) against every route
// placed so far.
func (rr *dagRouter) conflicts(sg dagSeg, s, t dagPt, srcZ, dstZ ui.Rect) float32 {
	const tol = dagRouteLane * 0.5
	a := runOf(sg)
	var cost float32
	for i := range rr.used {
		u := &rr.used[i]
		// Cheap rejects: parallel runs a lane or more apart, perpendicular
		// runs that do not reach each other.
		if u.h == a.h {
			if absF32(u.at-a.at) >= dagRouteLane-0.5 {
				continue
			}
		} else if u.at < a.lo-tol || u.at > a.hi+tol || a.at < u.lo-tol || a.at > u.hi+tol {
			continue
		}
		rr.zones = rr.zones[:0]
		if u.src == s {
			rr.zones = append(rr.zones, srcZ)
		}
		if u.dst == t {
			rr.zones = append(rr.zones, dstZ)
		}
		cost += dagRunConflict(a, u.dagRun, rr.zones)
	}
	return cost
}

// placeDAGEdgeLabels puts each route's label on one of its own segments so that
// no label overlaps a card or another label. Preference: the first horizontal run
// after leaving the source (near the source port), then the longest runs.
func placeDAGEdgeLabels(routes []dagEdgeRoute, nodes []app.DAGNode) {
	cards := make([]ui.Rect, 0, len(nodes))
	for _, n := range nodes {
		cards = append(cards, inflateRect(dagNodeRect(n), dagLabelClear))
	}
	var placed []ui.Rect
	free := func(r ui.Rect) bool {
		for _, c := range cards {
			if rectsOverlap(r, c) {
				return false
			}
		}
		for _, o := range placed {
			if rectsOverlap(r, inflateRect(o, dagLabelClear)) {
				return false
			}
		}
		return true
	}
	for i := range routes {
		rt := &routes[i]
		if rt.Label == "" {
			continue
		}
		w := dagLabelWidth(rt.Label)
		segs := polySegs(rt.Points)
		if len(segs) == 0 {
			continue
		}
		// Keep labels off the port stubs at both ends.
		segs[0] = clipSegStart(segs[0], dagRouteStub)
		segs[len(segs)-1] = clipSegEnd(segs[len(segs)-1], dagRouteStub)
		ordered := make([]dagSeg, 0, len(segs))
		if !rt.BackEdge {
			for _, sg := range segs {
				if sg.horizontal() && sg.length() >= w+8 {
					ordered = append(ordered, sg)
					break
				}
			}
		}
		rest := append([]dagSeg(nil), segs...)
		sort.SliceStable(rest, func(a, b int) bool {
			ha, hb := rest[a].horizontal(), rest[b].horizontal()
			if ha != hb {
				return ha
			}
			return rest[a].length() > rest[b].length()
		})
		ordered = append(ordered, rest...)
		var chosen ui.Rect
		found := false
		// First pass: the pill must lie fully along a straight run of its own path
		// (never over a bend or a bundle joint); second pass relaxes that.
		for _, mustFit := range []bool{true, false} {
			for _, sg := range ordered {
				if mustFit && !dagLabelFits(sg, w) {
					continue
				}
				for _, f := range []float32{0.5, 0.3, 0.7, 0.15, 0.85} {
					cx := sg.a.X + (sg.b.X-sg.a.X)*f
					cy := sg.a.Y + (sg.b.Y-sg.a.Y)*f
					r := ui.Rect{X: cx - w*0.5, Y: cy - dagLabelH*0.5, W: w, H: dagLabelH}
					if mustFit && !dagLabelWithinSeg(sg, r) {
						continue
					}
					if free(r) {
						chosen, found = r, true
						break
					}
				}
				if found {
					break
				}
			}
			if found {
				break
			}
		}
		if !found {
			// Stack beside the first inner segment until free.
			base := segs[0]
			cx, cy := (base.a.X+base.b.X)*0.5, (base.a.Y+base.b.Y)*0.5
			for k := 1; k < 40 && !found; k++ {
				r := ui.Rect{X: cx - w*0.5, Y: cy - dagLabelH*0.5 + float32(k)*(dagLabelH+dagLabelClear), W: w, H: dagLabelH}
				if free(r) {
					chosen, found = r, true
				}
			}
		}
		rt.LabelR = chosen
		placed = append(placed, chosen)
	}
}

// roundedPolyPath builds a path through pts with rounded corners.
func roundedPolyPath(pts []dagPt) *ui.Path {
	var path ui.Path
	if len(pts) == 0 {
		return &path
	}
	path.MoveTo(pts[0].X, pts[0].Y)
	for i := 1; i < len(pts)-1; i++ {
		prev, cur, next := pts[i-1], pts[i], pts[i+1]
		inLen := absF32(cur.X-prev.X) + absF32(cur.Y-prev.Y)
		outLen := absF32(next.X-cur.X) + absF32(next.Y-cur.Y)
		r := min(dagRouteCorner, inLen*0.5, outLen*0.5)
		ix, iy := unitDir(prev, cur)
		ox, oy := unitDir(cur, next)
		path.LineTo(cur.X-ix*r, cur.Y-iy*r)
		path.QuadTo(cur.X, cur.Y, cur.X+ox*r, cur.Y+oy*r)
	}
	last := pts[len(pts)-1]
	path.LineTo(last.X, last.Y)
	return &path
}

func unitDir(a, b dagPt) (float32, float32) {
	dx, dy := b.X-a.X, b.Y-a.Y
	l := float32(math.Hypot(float64(dx), float64(dy)))
	if l < 0.001 {
		return 0, 0
	}
	return dx / l, dy / l
}

// distToPolySq returns the squared distance from (x, y) to a polyline.
func distToPolySq(x, y float32, pts []dagPt) float32 {
	best := float32(math.MaxFloat32)
	for i := 1; i < len(pts); i++ {
		best = min(best, pointToSegmentDistSq(x, y, pts[i-1].X, pts[i-1].Y, pts[i].X, pts[i].Y))
	}
	return best
}

// paintDAGEdgeRoute draws one routed (possibly bundled) edge; live lights it up
// while it feeds a running node.
func (s *desktop) paintDAGEdgeRoute(pt *ui.Painter, p palette, rt dagEdgeRoute, srcColor style.Color, selected, hovered, invalid bool, live dagEdgeLive) {
	strokeCol := p.BorderStrong.Mix(srcColor, 0.55)
	strokeW := float32(2.1)
	switch {
	case invalid:
		strokeCol, strokeW = p.Danger, 2.8
	case selected:
		strokeCol, strokeW = p.Warning, 3.0
	case rt.BackEdge:
		strokeCol, strokeW = p.Warning.Alpha(0.85), 2.3
	case hovered:
		strokeCol, strokeW = srcColor, 2.6
	}
	stroke := func(pts []dagPt) {
		if selected || hovered || invalid {
			pt.StrokePath(roundedPolyPath(pts).Cap(ui.RoundCap).Join(ui.RoundJoin), strokeW+5.0, strokeCol.Alpha(0.18))
		}
		path := roundedPolyPath(pts).Cap(ui.RoundCap).Join(ui.RoundJoin)
		if rt.BackEdge {
			path = path.Dash(0, 6, 4)
		}
		pt.StrokePath(path, strokeW, strokeCol)
		if live.amount > 0.001 {
			pt.StrokePath(roundedPolyPath(pts).Cap(ui.RoundCap).Join(ui.RoundJoin), strokeW+4.5, live.color.Alpha(0.18*live.amount))
			lit := roundedPolyPath(pts).Cap(ui.RoundCap).Join(ui.RoundJoin)
			if live.flow {
				lit = lit.Dash(live.phase, 8, 8)
			}
			pt.StrokePath(lit, strokeW+0.3, live.color.Alpha(0.92*live.amount))
		}
	}
	for _, stub := range rt.Stubs {
		stroke(stub)
	}
	stroke(rt.Points)

	// Arrowhead into the target input (routes always enter from the left).
	if n := len(rt.Points); n >= 2 {
		end := rt.Points[n-1]
		tx, ty := unitDir(rt.Points[n-2], end)
		const arrowLen float32 = 9.0
		const arrowHalfW float32 = 4.2
		tipX, tipY := end.X-tx*4.5, end.Y-ty*4.5
		baseX, baseY := tipX-tx*arrowLen, tipY-ty*arrowLen
		perpX, perpY := -ty, tx
		var arrow ui.Path
		arrow.MoveTo(tipX, tipY).
			LineTo(baseX+perpX*arrowHalfW, baseY+perpY*arrowHalfW).
			LineTo(baseX+tx*2.0, baseY+ty*2.0).
			LineTo(baseX-perpX*arrowHalfW, baseY-perpY*arrowHalfW).
			Close()
		arrowCol := strokeCol
		if live.amount > 0.001 {
			arrowCol = strokeCol.Mix(live.color, live.amount)
		}
		pt.FillPath(&arrow, arrowCol)
	}

	if rt.Label == "" || rt.LabelR.W <= 0 {
		return
	}
	labelColor := p.TextMuted
	if selected {
		labelColor = p.Warning
	} else if hovered || rt.BackEdge {
		labelColor = strokeCol
	}
	span := ui.Span{Text: rt.Label, Style: style.Of(style.Font(p.CodeFont), style.FontSize(10), style.FontWeight(580), style.TextColor(labelColor))}
	pillR := rt.LabelR
	tw, th := dagMeasureSpan(pt, span, pillR.W)
	pillBg := p.PanelOpaque
	if !p.Dark {
		pillBg = style.Hex("#FFFFFF")
	}
	pillBd := p.BorderStrong
	if selected {
		pillBd = p.Warning.Alpha(0.75)
	} else if hovered || rt.BackEdge {
		pillBd = strokeCol.Alpha(0.65)
	}
	pt.Shadow(pillR, pillR.H*0.5, 0, 2, 7, 0, p.Shadow.Alpha(0.20))
	pt.Fill(pillR, pillBg, pillR.H*0.5)
	pt.Border(pillR, pillBd, 1, pillR.H*0.5)
	pt.Clip(pillR, pillR.H*0.5, func() {
		pt.RichText(pillR.X+(pillR.W-tw)*0.5, pillR.Y+(pillR.H-th)*0.5, pillR.W, span)
	})
}

// hitTestDAGEdgeRoutes returns the workflow edge index under (wx, wy), or -1.
func hitTestDAGEdgeRoutes(routes []dagEdgeRoute, wx, wy, thresh float32) int {
	best, bestD := -1, thresh*thresh
	for _, rt := range routes {
		if rt.LabelR.W > 0 && wx >= rt.LabelR.X && wx <= rt.LabelR.X+rt.LabelR.W && wy >= rt.LabelR.Y && wy <= rt.LabelR.Y+rt.LabelR.H {
			return rt.EdgeIdxs[0]
		}
		for i, stub := range rt.Stubs {
			// The bus joint is shared; only the port-side run belongs to this edge.
			if d := distToPolySq(wx, wy, stub[:2]); d < bestD {
				best, bestD = rt.StubIdx[i], d
			}
		}
		if d := distToPolySq(wx, wy, rt.Points); d < bestD {
			best, bestD = rt.EdgeIdxs[0], d
		}
	}
	return best
}

func clipSegStart(sg dagSeg, d float32) dagSeg {
	dx, dy := unitDir(sg.a, sg.b)
	d = min(d, sg.length()*0.5)
	sg.a = dagPt{sg.a.X + dx*d, sg.a.Y + dy*d}
	return sg
}

func clipSegEnd(sg dagSeg, d float32) dagSeg {
	dx, dy := unitDir(sg.a, sg.b)
	d = min(d, sg.length()*0.5)
	sg.b = dagPt{sg.b.X - dx*d, sg.b.Y - dy*d}
	return sg
}

// dagLabelFits reports whether a label of width w fits along segment sg.
func dagLabelFits(sg dagSeg, w float32) bool {
	if sg.horizontal() {
		return sg.length() >= w+2*dagRouteCorner
	}
	return sg.length() >= dagLabelH+2*dagRouteCorner
}

// dagLabelWithinSeg reports whether the pill stays within the straight part of sg.
func dagLabelWithinSeg(sg dagSeg, r ui.Rect) bool {
	if sg.horizontal() {
		return r.X >= min(sg.a.X, sg.b.X)+dagRouteCorner && r.X+r.W <= max(sg.a.X, sg.b.X)-dagRouteCorner
	}
	return r.Y >= min(sg.a.Y, sg.b.Y)+dagRouteCorner && r.Y+r.H <= max(sg.a.Y, sg.b.Y)-dagRouteCorner
}
