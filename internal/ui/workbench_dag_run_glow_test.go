package ui

import (
	"fmt"
	"image"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/store"
	"kephal/internal/tern"
)

// rynFixRunDesktop shows the ryn_fix canvas with a run attached. Node n1
// finished (firing `pushed`) and n2 has the specified state.
func rynFixRunDesktop(t *testing.T, theme, appearance string, reduceMotion bool, activeNodeState tern.NodeExecState) (*desktop, *ui.Tester, *ui.Context) {
	t.Helper()
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.Theme = theme
	s.prefs.Appearance = appearance
	s.workbench.ternLoaded = true
	s.setWorkbenchMode(workbenchDAG)
	nodes, edges := rynFixLayout()
	d := &s.workbench.dag
	d.workflow = app.DAGWorkflow{ID: "ryn_fix", Name: "ryn_fix", Nodes: nodes, Edges: edges}
	d.needsFit = true
	d.activeRunID = "run-glow"
	d.activeRun = &app.DAGRunSnapshotResult{
		Run: store.DAGRunRecord{ID: "run-glow", WorkflowID: "ryn_fix", State: string(tern.RunRunning)},
		Nodes: []store.DAGNodeStateRecord{
			{NodeID: "n1", State: string(tern.NodeDone), LastPortsJSON: `["pushed"]`},
			{NodeID: "n2", State: string(activeNodeState)},
			{NodeID: "n3", State: string(tern.NodePending)},
			{NodeID: "n4", State: string(tern.NodePending)},
			{NodeID: "n5", State: string(tern.NodePending)},
		},
	}
	tt, c := newTesterWithContext(s.view, 1600, 980)
	tt.SetPreferences(ui.Preferences{ReduceMotion: reduceMotion, TextScale: 1})
	return s, tt, c
}

// dagHaloContrast is how far the pixels just above node id's card differ from
// the canvas further above it (summed RGB distance, averaged along the edge).
func dagHaloContrast(s *desktop, img *image.RGBA, id string) float64 {
	d := &s.workbench.dag
	var n app.DAGNode
	for _, x := range d.workflow.Nodes {
		if x.ID == id {
			n = x
		}
	}
	r := d.lastCanvasRect
	scr := func(wx, wy float32) (int, int) {
		return int(r.X + d.panX + wx*d.scale), int(r.Y + d.panY + wy*d.scale)
	}
	var sum float64
	samples := 0
	for f := float32(0.25); f <= 0.75; f += 0.05 {
		x, y := scr(n.X+dagNodeW*f, n.Y-5)
		_, yRef := scr(0, n.Y-70)
		a, b := img.RGBAAt(x, y), img.RGBAAt(x, yRef)
		sum += absF64(float64(a.R)-float64(b.R)) + absF64(float64(a.G)-float64(b.G)) + absF64(float64(a.B)-float64(b.B))
		samples++
	}
	return sum / float64(samples)
}

func absF64(v float64) float64 {
	if v < 0 {
		return -v
	}
	return v
}

// The running node (n2) lights up with a halo in its runner accent; finished
// and pending nodes look as before. Checked across the themes the canvas
// handles, with a static highlight under reduce motion.
func TestDAGRunningNodeGlowsAcrossThemes(t *testing.T) {
	for _, th := range []struct{ theme, appearance string }{
		{"spring-missive", "dark"}, {"spring-missive", "light"},
		{"nebula", "dark"}, {"nebula", "light"},
		{"graphite", "dark"}, {"graphite", "light"},
	} {
		name := th.theme + "/" + th.appearance
		s, tt, _ := rynFixRunDesktop(t, th.theme, th.appearance, true, tern.NodeRunning)
		for i := 0; i < 4; i++ {
			tt.Frame()
		}
		d := &s.workbench.dag
		if got := d.runGlowAmount("n2"); got != 1 {
			t.Fatalf("%s: running n2 glow = %.2f, want 1 (static under reduce motion)", name, got)
		}
		for _, id := range []string{"n1", "n3", "n4", "n5"} {
			if got := d.runGlowAmount(id); got != 0 {
				t.Fatalf("%s: %s is not running but glows %.2f", name, id, got)
			}
		}
		img := tt.Image()
		saveShotIfRequested(t, "dag-run-glow-"+th.theme+"-"+th.appearance, img)
		run, idle := dagHaloContrast(s, img, "n2"), dagHaloContrast(s, img, "n3")
		if run < 30 || run < 3*idle {
			t.Fatalf("%s: running halo contrast %.1f vs idle card %.1f; want a clearly visible halo", name, run, idle)
		}
		// Reduce motion: a static highlight that asks for no frames.
		if tt.FrameRequested() || tt.Timers() > 0 {
			t.Fatalf("%s: a static running highlight must not keep redrawing", name)
		}
	}
}

// The glow eases in over 200 ms, then breathes at the ambient frame rate while
// the node runs, eases out over 200 ms when it ends, and the idle canvas then
// asks for no frames at all.
func TestDAGRunningNodeGlowTransitionsAndIdlesOut(t *testing.T) {
	s, tt, c := rynFixRunDesktop(t, "spring-missive", "dark", false, tern.NodePending)
	d := &s.workbench.dag
	c.Post(func() {
		d.activeRun.Nodes[1].State = string(tern.NodeRunning)
		s.bumpDAG()
	})
	tt.Frame()
	if got := d.runGlowAmount("n2"); got != 0 {
		t.Fatalf("glow must start at 0 on its first frame, got %.2f", got)
	}
	tt.Advance(100 * time.Millisecond)
	if got := d.runGlowAmount("n2"); got <= 0.1 || got >= 0.99 {
		t.Fatalf("glow mid-flight at +100ms = %.2f", got)
	}
	tt.Advance(200 * time.Millisecond)
	tt.Frame()
	if got := d.runGlowAmount("n2"); got != 1 {
		t.Fatalf("glow settled = %.2f, want 1", got)
	}
	// Canvas paint can request a timed repaint at its ambient rate.
	if !d.runGlowPulse || (!tt.FrameRequested() && tt.Timers() == 0) {
		t.Fatal("a running node breathes: expected ambient frames while it runs")
	}
	// The pulse repaints without rebuilding or re-routing.
	routes := d.routeCache.routes
	img1 := dagHaloContrast(s, tt.Image(), "n2")
	tt.Advance(1200 * time.Millisecond)
	img2 := dagHaloContrast(s, tt.Image(), "n2")
	if img1 == img2 {
		t.Fatalf("halo did not breathe: contrast %.1f at both phases", img1)
	}
	if fmt.Sprintf("%p", routes) != fmt.Sprintf("%p", d.routeCache.routes) {
		t.Fatal("repainting the pulse must reuse the cached routes")
	}
	// The run moves on: n2 finished, nothing runs.
	c.Post(func() {
		d.activeRun.Nodes[1].State = string(tern.NodeDone)
		s.bumpDAG()
	})
	tt.Frame()
	if got := d.runGlowAmount("n2"); got != 1 || d.runGlowPulse {
		t.Fatalf("glow must ease out from 1 without pulsing, got %.2f pulse=%v", got, d.runGlowPulse)
	}
	tt.Advance(100 * time.Millisecond)
	if got := d.runGlowAmount("n2"); got <= 0.01 || got >= 0.9 {
		t.Fatalf("glow mid fade-out at +100ms = %.2f", got)
	}
	tt.Advance(200 * time.Millisecond)
	tt.Frame()
	if got := d.runGlowAmount("n2"); got != 0 || len(d.runGlow) != 0 {
		t.Fatalf("glow must be gone after 300ms, got %.2f (%d anims)", got, len(d.runGlow))
	}
	if tt.FrameRequested() || tt.Timers() > 0 {
		t.Fatal("an idle canvas (nothing running) must ask for no frames")
	}
}

// The edge that fed the running node is lit; the others are not.
func TestDAGRunningNodeLightsItsIncomingEdge(t *testing.T) {
	s, tt, _ := rynFixRunDesktop(t, "spring-missive", "dark", true, tern.NodeRunning)
	for i := 0; i < 3; i++ {
		tt.Frame()
	}
	d := &s.workbench.dag
	nodeByID := map[string]app.DAGNode{}
	for _, n := range d.workflow.Nodes {
		nodeByID[n.ID] = n
	}
	p := resolvePalette("spring-missive", true, ui.Preferences{})
	lit := map[string]bool{}
	for _, rt := range d.routeCache.get(d.workflow.Nodes, d.workflow.Edges) {
		if live := s.dagRouteLive(nil, p, rt, nodeByID); live.amount > 0 {
			e := d.workflow.Edges[rt.EdgeIdxs[0]]
			lit[e.From+">"+e.To] = true
			if live.flow {
				t.Fatal("reduce motion: the lit edge must not flow")
			}
		}
	}
	if len(lit) != 1 || !lit["n1>n2"] {
		t.Fatalf("expected only n1→n2 lit, got %v", lit)
	}
}
