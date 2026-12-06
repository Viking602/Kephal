package ui

import (
	"math"
	"sort"
	"strings"
	"unicode/utf8"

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
// left of the source, e.g. back edges). Edges from one source node to the same
// target are bundled into one path with a combined label, and labels are placed
// so they never overlap a card or another label.

const (
	dagRouteStub     float32 = 24 // straight run out of / into a port
	dagRouteBusX     float32 = 12 // where bundled ports merge into one path
	dagRouteMargin   float32 = 14 // clearance kept around every card
	dagRouteCorner   float32 = 10 // rounded corner radius
	dagRouteLane     float32 = 8  // spacing between parallel routes sharing a channel
	dagLabelH        float32 = 21
	dagLabelClear    float32 = 4
	dagRouteOverlapC float32 = 400 // cost of running on top of another route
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
	out := make([]dagPt, 0, len(pts))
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
	obstacles := make([]ui.Rect, 0, len(nodes))
	for _, n := range nodes {
		nodeByID[n.ID] = n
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

	// Route forward edges first, then back edges, so loops pick channels around
	// the already-drawn forward structure.
	sort.SliceStable(order, func(i, j int) bool { return !order[i].back && order[j].back })

	var used []dagSeg
	routes := make([]dagEdgeRoute, 0, len(order))
	for _, k := range order {
		idxs := groups[k]
		src, dst := nodeByID[k.from], nodeByID[k.to]
		// Ports in top-to-bottom order; the middle one anchors the bundle.
		sort.SliceStable(idxs, func(i, j int) bool {
			_, yi := dagOutputPortPos(src, dagEdgeSourcePort(edges[idxs[i]]))
			_, yj := dagOutputPortPos(src, dagEdgeSourcePort(edges[idxs[j]]))
			return yi < yj
		})
		anchor := idxs[len(idxs)/2]
		ax, ay := dagOutputPortPos(src, dagEdgeSourcePort(edges[anchor]))
		tx, ty := dagInputPortPos(dst)

		route := dagEdgeRoute{From: k.from, BackEdge: k.back}
		route.EdgeIdxs = append([]int{anchor}, without(idxs, anchor)...)
		var labels []string
		for _, i := range idxs {
			if l := dagEdgeDisplayLabel(edges[i]); l != "" && !containsStr(labels, l) {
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

		route.Points = bestDAGRoute(dagPt{ax, ay}, dagPt{tx, ty}, obstacles, used)
		for _, i := range idxs {
			if i == anchor {
				continue
			}
			px, py := dagOutputPortPos(src, dagEdgeSourcePort(edges[i]))
			if py == ay {
				continue // same port: shares the anchor path entirely
			}
			route.Stubs = append(route.Stubs, []dagPt{{px, py}, {px + dagRouteBusX, py}, {px + dagRouteBusX, ay}})
			route.StubIdx = append(route.StubIdx, i)
		}
		used = append(used, polySegs(route.Points)...)
		routes = append(routes, route)
	}

	placeDAGEdgeLabels(routes, nodes)
	return routes
}

func without(xs []int, v int) []int {
	out := make([]int, 0, len(xs))
	for _, x := range xs {
		if x != v {
			out = append(out, x)
		}
	}
	return out
}

func containsStr(xs []string, v string) bool {
	for _, x := range xs {
		if x == v {
			return true
		}
	}
	return false
}

// bestDAGRoute picks the cheapest collision-free orthogonal path from an output
// port s to an input port t.
func bestDAGRoute(s, t dagPt, obstacles []ui.Rect, used []dagSeg) []dagPt {
	s1 := dagPt{s.X + dagRouteStub, s.Y}
	t1 := dagPt{t.X - dagRouteStub, t.Y}

	// Candidate vertical channels and horizontal channels derived from card edges.
	var xs, ys []float32
	for _, r := range obstacles {
		xs = append(xs, r.X-dagRouteLane, r.X+r.W+dagRouteLane)
		ys = append(ys, r.Y-dagRouteLane, r.Y+r.H+dagRouteLane)
	}
	minY, maxY := float32(math.MaxFloat32), float32(-math.MaxFloat32)
	for _, r := range obstacles {
		minY, maxY = min(minY, r.Y), max(maxY, r.Y+r.H)
	}
	if len(obstacles) > 0 {
		ys = append(ys, minY-2*dagRouteLane, maxY+2*dagRouteLane)
	}

	type cand struct {
		pts  []dagPt
		cost float32
	}
	var best *cand
	consider := func(raw []dagPt, bias float32) {
		// raw always starts with the port stub s→s1 and ends with t1→t; the stubs
		// sit inside the clearance of their own cards and are exempt from checks.
		inner := polySegs(raw[1 : len(raw)-1])
		for _, sg := range inner {
			for _, r := range obstacles {
				if segHitsRect(sg, r) {
					return
				}
			}
		}
		pts := simplifyPoly(raw)
		segs := polySegs(pts)
		var cost float32
		for _, sg := range segs {
			cost += sg.length()
		}
		cost += float32(len(segs)) * 30 // fewer bends read better
		for _, sg := range segs {
			for _, u := range used {
				if parallelOverlap(sg, u) && !(sg.b == t1 && u.b == t1) && !(sg.b == t && u.b == t) {
					cost += dagRouteOverlapC
				}
			}
		}
		cost += bias
		if best == nil || cost < best.cost {
			best = &cand{pts: pts, cost: cost}
		}
	}

	// Straight line when the ports line up.
	if s.Y == t.Y && t1.X >= s1.X {
		consider([]dagPt{s, s1, t1, t}, 0)
	}
	// Z routes through a vertical channel between the ports.
	if t1.X >= s1.X {
		mid := (s1.X + t1.X) * 0.5
		cands := append([]float32{mid, s1.X, t1.X}, xs...)
		for _, x := range cands {
			if x < s1.X || x > t1.X {
				continue
			}
			for lane := float32(0); lane <= 3; lane++ {
				for _, sign := range []float32{1, -1} {
					xx := x + sign*lane*dagRouteLane
					if xx < s1.X || xx > t1.X {
						continue
					}
					consider([]dagPt{s, s1, {xx, s.Y}, {xx, t.Y}, t1, t}, absF32(xx-mid)*0.05)
				}
			}
		}
	}
	if best != nil && t1.X >= s1.X {
		return best.pts
	}
	// C routes through a horizontal channel (target left of the source, back
	// edges, or no free vertical channel). Detour columns stay near the ports.
	const detourReach float32 = 420
	xaCands := []float32{s1.X}
	xbCands := []float32{t1.X}
	for _, x := range xs {
		if x > s1.X && x <= s1.X+detourReach {
			xaCands = append(xaCands, x)
		}
		if x < t1.X && x >= t1.X-detourReach {
			xbCands = append(xbCands, x)
		}
	}
	for _, y := range ys {
		for _, xa := range xaCands {
			for _, xb := range xbCands {
				consider([]dagPt{s, s1, {xa, s.Y}, {xa, y}, {xb, y}, {xb, t.Y}, t1, t}, 0)
			}
		}
	}
	if best != nil {
		return best.pts
	}
	// No clean route (cards overlap each other): go below everything.
	y := maxY + 3*dagRouteLane
	return simplifyPoly([]dagPt{s, s1, {s1.X, y}, {t1.X, y}, t1, t})
}

// parallelOverlap reports whether two segments run along the same line closer
// than one lane and overlap in extent.
func parallelOverlap(a, b dagSeg) bool {
	if a.horizontal() != b.horizontal() {
		return false
	}
	if a.horizontal() {
		if absF32(a.a.Y-b.a.Y) >= dagRouteLane {
			return false
		}
		return min(max(a.a.X, a.b.X), max(b.a.X, b.b.X))-max(min(a.a.X, a.b.X), min(b.a.X, b.b.X)) > 2
	}
	if absF32(a.a.X-b.a.X) >= dagRouteLane {
		return false
	}
	return min(max(a.a.Y, a.b.Y), max(b.a.Y, b.b.Y))-max(min(a.a.Y, a.b.Y), min(b.a.Y, b.b.Y)) > 2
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

// paintDAGEdgeRoute draws one routed (possibly bundled) edge.
func (s *desktop) paintDAGEdgeRoute(pt *ui.Painter, p palette, rt dagEdgeRoute, srcColor ui.Color, selected, hovered, invalid bool) {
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
		pt.FillPath(&arrow, strokeCol)
	}

	if rt.Label == "" || rt.LabelR.W <= 0 {
		return
	}
	span := ui.Span{Text: rt.Label, Font: p.CodeFont, Size: 10, Weight: 580, Color: p.TextMuted}
	if selected {
		span.Color = p.Warning
	} else if hovered || rt.BackEdge {
		span.Color = strokeCol
	}
	pillR := rt.LabelR
	tw, th := pt.MeasureText(pillR.W, span)
	pillBg := p.PanelOpaque
	if !p.Dark {
		pillBg = ui.Hex("#FFFFFF")
	}
	pillBd := p.BorderStrong
	if selected {
		pillBd = p.Warning.Alpha(0.75)
	} else if hovered || rt.BackEdge {
		pillBd = strokeCol.Alpha(0.65)
	}
	pt.Shadow(pillR, pillR.H*0.5, 0, 2, 7, 0, p.Shadow.Alpha(0.20))
	pt.Fill(pillR, pillBg, pillR.H*0.5)
	pt.Stroke(pillR, pillBd, pillR.H*0.5, 1)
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
