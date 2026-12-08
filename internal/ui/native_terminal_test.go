package ui

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"image/png"
	"runtime"
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/terminal"
)

func TestNativeTerminalSidebarDocking(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language, s.prefs.BottomTab = "en", 1
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace, s.page = true, wsPageTerminal
	thread := domain.Thread{ID: "thr-1", ProjectID: "proj-1"}
	pv := s.panel(thread.ID)
	v := &nativeTerminalView{ctx: context.Background(), panes: make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64), queue: make(chan terminalRequest, 128)}
	pv.terminal = v
	size := terminal.Size{Cols: 20, Rows: 8}
	layout := &terminal.Layout{Split: 1, Ratio: 0.5, A: &terminal.Layout{Pane: 1}, B: &terminal.Layout{Pane: 2}}
	const directory = "D:\\code\\Akivili"
	if err := v.apply(terminal.Frame{Sequence: 1, Active: 2, Layout: layout, Panes: []terminal.PaneFrame{
		{ID: 1, Title: "build log", Size: size}, {ID: 2, Title: directory, Size: size},
	}}); err != nil {
		t.Fatal(err)
	}
	tt, post := newTesterWithPost(func() {
		rx := s.rxInit()
		p := s.palPeek()
		ui.Show(func() bool { return rx.showWorkspace.Get() && rx.page.Get() == wsPageTerminal }, func() {
			s.terminalPanel(p, thread, pv)
		}, func() {
			s.terminalBody(p, thread, pv, "terminal-view", false, terminalWorkspace)
		})
	}, 620, 300)
	tt.Frame()
	tt.Frame()
	for _, label := range []string{"Pane 2", "build log", directory, "Split right", "Split below", "Close pane", "Stop terminal", "Reopen terminal"} {
		if tt.HasText(label) {
			t.Fatalf("sidebar contains %q", label)
		}
	}
	if len(v.panes) != 1 || v.panes[2] == nil {
		t.Fatal("hidden split was mounted in the sidebar")
	}
	if grid, ok := tt.Find("Terminal"); !ok || grid.Y != 36 {
		t.Fatalf("the sidebar shell title left a header above the grid: %+v", grid)
	}
	tt.Type("echo sidebar")
	typed := false
	for len(v.queue) > 0 {
		r := <-v.queue
		if r.action == "colors" {
			continue // Default colors belong to the whole session.
		}
		if r.params.Pane != 2 {
			t.Fatalf("sidebar sent %s to hidden pane %d", r.action, r.params.Pane)
		}
		if r.params.Event.Text == "echo sidebar" {
			typed = true
		}
	}
	if !typed {
		t.Fatal("sidebar input did not reach the active terminal")
	}
	if err := tt.Click("Terminal settings"); err != nil {
		t.Fatal(err)
	}
	if !s.settings || s.settingsTab != 9 || !s.cliTerm.showAppearance {
		t.Fatal("toolbar did not open built-in terminal appearance")
	}
	// Switching to full workspace terminal surface restores the split panes cleanly.
	post(func() {
		s.setSettingsOpen(false)
		s.setShowWorkspace(false)
	})
	tt.Frame()
	if !tt.HasText("build log") || !tt.HasText("Split right") || !tt.HasText("Split below") || tt.HasText(directory) ||
		tt.HasText("Pane 2") || tt.HasText("Stop terminal") {
		t.Fatalf("workspace terminal surface did not restore the existing split: %v", tt.Texts())
	}
	// A finished active pane must never offer to restart another live pane.
	if err := v.apply(terminal.Frame{Sequence: 2, BaseSequence: 1, Active: 2,
		Panes: []terminal.PaneFrame{{ID: 2, Title: directory, Ended: true, ExitCode: 7, Size: size}}}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		s.setShowWorkspace(true)
		v.bumpRev()
	})
	tt.Frame()
	if !tt.HasText("Exit 7") || tt.HasText("Reopen terminal") {
		t.Fatalf("unexpected partially exited terminal: %v", tt.Texts())
	}
	if err := v.apply(terminal.Frame{Sequence: 3, BaseSequence: 2, Active: 2,
		Panes: []terminal.PaneFrame{{ID: 1, Ended: true, Size: size}}}); err != nil {
		t.Fatal(err)
	}
	post(v.bumpRev)
	tt.Frame()
	if !tt.HasText("Reopen terminal") {
		t.Fatal("all shells exited without a way to reopen the terminal")
	}
}

func TestNativeTerminalSidebarToolbar(t *testing.T) {
	const width, height = 280, 240
	for _, mode := range []struct {
		name string
		dark bool
	}{{"light", false}, {"dark", true}} {
		t.Run(mode.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Appearance = mode.name
			s.prefs.ReduceMotion = true
			s.prefs.ShowWorkspace, s.page = true, wsPageTerminal
			s.wsOpenTabs = []int{wsPageFiles, wsPageTerminal}
			s.prefs.TerminalAppearance.BackgroundTransparency = terminalPercent{Set: true, Value: 81}
			thread := domain.Thread{ID: "toolbar-thread", Branch: "feature/terminal-toolbar-long-branch"}
			s.selected = thread.ID
			s.snapshot.Threads = []domain.Thread{thread}
			v := &nativeTerminalView{
				ctx: context.Background(), panes: make(map[int]*terminalViewport), queue: make(chan terminalRequest, 32),
			}
			size := terminal.Size{Cols: 45, Rows: 7}
			if err := v.apply(terminal.Frame{
				Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
				Panes: []terminal.PaneFrame{{ID: 1, Size: size, Rows: []terminal.Row{
					{ID: 1, Runs: []terminal.Run{{Text: "Welcome to Nushell", Width: 18}}},
				}}},
			}); err != nil {
				t.Fatal(err)
			}
			s.panel(thread.ID).terminal = v
			p := resolvePalette("spring-missive", mode.dark, ui.Preferences{})
			p.Wallpaper = presetWallpaperBitmap("alpine-dusk", true)
			tt, post := newTesterWithPost(func() {
				s.initViewReactive(ui.Current())
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill)).Draw(func(pt *ui.Painter, r ui.Rect) {
					drawThemeBackdropRounded(pt, r, p, 0)
				}).Children(func() { s.workspace(func() bool { return false }) })
			}, width, height)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			status, ok := tt.Find(s.tr("Attached"))
			settings, settingsOK := tt.AccessByRole(ui.RoleButton, s.trPair("Terminal settings", "终端设置"))
			if !ok || !settingsOK || status.X+status.W > settings.Bounds.X || settings.Bounds.X+settings.Bounds.W > width {
				t.Fatalf("terminal toolbar overflows or overlaps at %d DIP: status %+v, settings %+v",
					width, status, settings.Bounds)
			}
			post(func() {
				thread.Branch = "main"
				s.snapshot.Threads = []domain.Thread{thread}
				s.syncThreadsSignals()
			})
			tt.Frame()
			saveShotIfRequested(t, "right-terminal-toolbar-"+mode.name, tt.Image())

			if err := v.apply(terminal.Frame{Sequence: 2, BaseSequence: 1, Active: 1,
				Panes: []terminal.PaneFrame{{ID: 1, Size: size, Ended: true}}}); err != nil {
				t.Fatal(err)
			}
			post(v.bumpRev)
			tt.Frame()
			if !tt.HasText("已退出") || tt.HasText(s.tr("Attached")) || !tt.HasText("重新打开终端") {
				t.Fatalf("unexpected toolbar after the shell exits: %v", tt.Texts())
			}
		})
	}
}

func TestNativeTerminalReflowKeepsSelectionAndScrollAnchor(t *testing.T) {
	run := func(col, width int, text string) terminal.Run {
		return terminal.Run{Col: col, Width: width, Text: text}
	}
	old := &terminalDisplayPane{PaneFrame: terminal.PaneFrame{
		Size: terminal.Size{Cols: 5, Rows: 2}, HistoryEnd: 2,
		History: []terminal.Row{{ID: 10, Runs: []terminal.Run{run(0, 3, "top")}},
			{ID: 20, Wrapped: true, WrapWidth: 4, Runs: []terminal.Run{run(0, 4, "abc ")}}},
		Rows: []terminal.Row{{ID: 21, Wrapped: true, Runs: []terminal.Run{run(0, 2, "界"), run(2, 3, "Q  ")}},
			{ID: 22, Runs: []terminal.Run{run(0, 2, "👩🏽‍💻"), run(2, 1, "z")}}}}}
	next := &terminalDisplayPane{PaneFrame: terminal.PaneFrame{
		Size: terminal.Size{Cols: 3, Rows: 2}, HistoryEnd: 4,
		History: []terminal.Row{old.History[0],
			{ID: 20, Wrapped: true, Runs: []terminal.Run{run(0, 3, "abc")}},
			{ID: 31, Wrapped: true, Runs: []terminal.Run{run(0, 1, " "), run(1, 2, "界")}},
			{ID: 32, Wrapped: true, Runs: []terminal.Run{run(0, 3, "Q  ")}}},
		Rows: []terminal.Row{{ID: 33, Runs: old.Rows[1].Runs}, {ID: 34}}}}
	p := terminalViewport{data: old, offset: 1, selected: true,
		anchor: terminalPoint{20, 1}, end: terminalPoint{22, 1}, font: ui.Font{Family: "monospace"}}
	want := "bc 界Q  👩🏽‍💻"
	if got := p.copyText(); got != want {
		t.Fatalf("original selection = %q", got)
	}
	p.update(next, p.font)
	if got := p.copyText(); got != want || p.visibleRows()[0].ID != 20 {
		t.Fatalf("reflow selection %q, top %d, endpoints %+v to %+v", got, p.visibleRows()[0].ID, p.anchor, p.end)
	}
	p.anchor, p.end = p.end, p.anchor
	p.offset = 0
	if got := p.copyText(); got != want {
		t.Fatalf("backwards selection spanning off-screen history = %q", got)
	}
	// The same emoji took just one cell in a one-column terminal.
	single := &terminalDisplayPane{PaneFrame: terminal.PaneFrame{
		Size: terminal.Size{Cols: 1, Rows: 2}, Rows: []terminal.Row{
			{ID: 99, Wrapped: true, Runs: []terminal.Run{run(0, 1, "👩🏽‍💻")}},
			{ID: 100, Runs: []terminal.Run{run(0, 1, "z")}}}}}
	wide := &terminalDisplayPane{PaneFrame: terminal.PaneFrame{
		Size: terminal.Size{Cols: 3, Rows: 2}, Rows: []terminal.Row{
			{ID: 99, Runs: old.Rows[1].Runs}, {ID: 101}}}}
	_, at, ok := wide.reflowPoint(single, terminalPoint{100, 0})
	if !ok || at != (terminalPoint{99, 2}) {
		t.Fatalf("single-column remap = %+v, %t", at, ok)
	}
}

func TestNativeTerminalDrawsImagesAndSplit(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	v := &nativeTerminalView{
		ctx: ctx, cancel: cancel, panes: make(map[int]*terminalViewport),
		queue: make(chan terminalRequest, 128), splitRatios: make(map[int]float64),
		report: func(err error) { t.Error(err) },
	}
	src := image.NewNRGBA(image.Rect(0, 0, 1, 1))
	constr := color.NRGBA{R: 233, G: 12, B: 147, A: 255}
	src.SetNRGBA(0, 0, constr)
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, src); err != nil {
		t.Fatal(err)
	}
	size := terminal.Size{Cols: 28, Rows: 10, CellWidth: 8, CellHeight: 16}
	if err := v.apply(terminal.Frame{
		Sequence: 1, Active: 2,
		Layout: &terminal.Layout{Split: 1, Ratio: 0.6, A: &terminal.Layout{Pane: 1}, B: &terminal.Layout{Pane: 2}},
		Panes: []terminal.PaneFrame{
			{ID: 1, Title: "Image pane", Size: size,
				Rows: []terminal.Row{{ID: 1}}, GraphicsChanged: true, ImageIDs: []int64{1},
				Images:     []terminal.Image{{ID: 1, Width: 1, Height: 1, Data: encoded.Bytes()}},
				Placements: []terminal.Placement{{ImageID: 1, RowID: 1, Width: 1, Height: 1, Cols: 2, Rows: 2}}},
			{ID: 2, Title: "Text pane", Size: size, Rows: []terminal.Row{
				{ID: 7, Runs: []terminal.Run{{Col: 0, Width: 2, Text: "中"}, {Col: 2, Width: 2, Text: "👩🏽‍💻"}}},
			}},
		},
	}); err != nil {
		t.Fatal(err)
	}
	s := demoDesktop()
	s.prefs.Appearance = "light"
	tb := app.TernTab{BlockID: "vpty-test"}
	s.cliPTYView(tb.BlockID).term = v
	tt, post := newTesterWithPost(func() {
		s.cliBuiltinTerminalViewport(tb)
	}, 640, 260)
	tt.Frame()
	tt.Frame()
	if !tt.HasText("Image pane") || !tt.HasText("Text pane") || len(v.panes) != 2 {
		t.Fatalf("both panes must be rendered, got %v", tt.Texts())
	}
	img := tt.Image()
	painted := false
	for y := 0; y < img.Bounds().Dy(); y++ {
		for x := 0; x < img.Bounds().Dx(); x++ {
			c := img.RGBAAt(x, y)
			if c.R == constr.R && c.G == constr.G && c.B == constr.B {
				painted = true
			}
		}
	}
	if !painted {
		pane := v.panes[1]
		t.Fatalf("inline image pixels were not painted (terminal size %+v, image count %d)", pane.sentSize, len(pane.data.assets))
	}
	right := v.panes[2]
	if runtime.GOOS == "darwin" {
		var grid ui.Rect
		for _, node := range tt.AccessAll() {
			if node.Name == s.tr("Terminal") && node.Bounds.X > grid.X {
				grid = node.Bounds
			}
		}
		if grid.W == 0 {
			t.Fatal("missing the right terminal grid")
		}
		left, top := int(grid.X+5+2*right.cellW), int(grid.Y+3)
		colored := false
		for y := top; y < top+int(right.cellH); y++ {
			for x := left; x < left+int(2*right.cellW); x++ {
				c := img.RGBAAt(x, y)
				if int(c.R)-int(c.B) > 60 && int(c.R)-int(c.G) > 25 {
					colored = true
				}
			}
		}
		if !colored {
			t.Fatalf("the joined emoji was not painted with its color font at (%d,%d)", left, top)
		}
	}
	tt.Type("中文")
	typed := false
	for len(v.queue) > 0 {
		req := <-v.queue
		if req.action == "input" && req.params.Event.Kind == "text" {
			typed = req.params.Pane == 2 && req.params.Event.Text == "中文"
		}
	}
	if !typed {
		t.Fatal("text input did not reach the focused pane")
	}
	right.selected, right.anchor, right.end = true, terminalPoint{7, 0}, terminalPoint{7, 3}
	if got := right.copyText(); got != "中👩🏽‍💻" {
		t.Fatalf("copied %q", got)
	}
	if err := v.apply(terminal.Frame{Sequence: 2, BaseSequence: 1, Active: 2,
		Layout: &terminal.Layout{Split: 1, Vertical: true, Ratio: 0.6, A: &terminal.Layout{Pane: 1}, B: &terminal.Layout{Pane: 2}}}); err != nil {
		t.Fatal(err)
	}
	post(v.bumpRev)
	tt.Frame()
	a, _ := tt.Find("Image pane")
	b, _ := tt.Find("Text pane")
	if a.Y >= b.Y || a.X != b.X {
		t.Fatalf("stacked panes have unexpected positions: %+v, %+v", a, b)
	}
	if err := v.apply(terminal.Frame{Sequence: 3, BaseSequence: 2, Active: 2,
		Layout: &terminal.Layout{Pane: 2}}); err != nil {
		t.Fatal(err)
	}
	if len(v.display.Load().panes) != 1 {
		t.Fatal("removed split retained its viewport data")
	}
	post(v.bumpRev)
	tt.Frame()
	if tt.HasText("Text pane") {
		t.Fatal("single CLI pane should not repeat its title below the tab header")
	}
}

func TestPagedHistoryGlyphCacheAndBoxDrawing(t *testing.T) {
	// 1. Paged COW history shares pages across 1-line scrolls and handles non-monotonic reflow IDs.
	var baseRows []terminal.Row
	for i := range 200 {
		baseRows = append(baseRows, terminal.Row{
			ID:    int64(100 + i),
			Index: i,
			Runs:  []terminal.Run{{Col: 0, Width: 3, Text: "log"}},
		})
	}
	pane1, err := applyTerminalPane(nil, terminal.PaneFrame{
		ID:           1,
		Size:         terminal.Size{Cols: 40, Rows: 10},
		HistoryStart: 0,
		HistoryEnd:   200,
		History:      baseRows,
	})
	if err != nil {
		t.Fatal(err)
	}
	// Scroll 1 line with eviction (start: 1, end: 201) -> page 1 (abs 64..127) must share pointer!
	pane2, err := applyTerminalPane(pane1, terminal.PaneFrame{
		ID:           1,
		Size:         terminal.Size{Cols: 40, Rows: 10},
		HistoryStart: 1,
		HistoryEnd:   201,
		History:      []terminal.Row{{ID: 300, Index: 199, Runs: []terminal.Run{{Col: 0, Width: 4, Text: "tail"}}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if pane1.paged.pages[1] != pane2.paged.pages[1] {
		t.Fatal("unchanged history page was not shared across COW frame patch")
	}
	if got := pane2.findRow(300); got != 199 {
		t.Fatalf("findRow(300) = %d, want 199", got)
	}
	if got := pane2.findRow(150); got != 49 {
		t.Fatalf("findRow(150) = %d, want 49", got)
	}

	// 2. Direct NRGBA Pix image + Procedural Box Drawing + 2-tier Glyph Cache rotation.
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	v := &nativeTerminalView{
		ctx: ctx, cancel: cancel, panes: make(map[int]*terminalViewport),
		queue: make(chan terminalRequest, 128), splitRatios: make(map[int]float64),
	}
	rawPix := []byte{12, 222, 98, 255}
	size := terminal.Size{Cols: 20, Rows: 6, CellWidth: 8, CellHeight: 16}
	if err := v.apply(terminal.Frame{
		Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{
			ID: 1, Size: size, GraphicsChanged: true, ImageIDs: []int64{7},
			Images:     []terminal.Image{{ID: 7, Width: 1, Height: 1, Pix: rawPix}},
			Placements: []terminal.Placement{{ImageID: 7, RowID: 1, Width: 1, Height: 1, Cols: 2, Rows: 1}},
			Rows: []terminal.Row{
				{ID: 1, Index: 0},
				{ID: 2, Index: 1, Runs: []terminal.Run{
					{Col: 0, Width: 1, Text: "┌"},
					{Col: 1, Width: 1, Text: "─"},
					{Col: 2, Width: 1, Text: "┐"},
					{Col: 3, Width: 1, Text: "█"},
				}},
			},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	s := demoDesktop()
	s.prefs.Appearance = "light"
	tt := ui.NewTester(func() {
		s.nativeTerminal(v, terminalWorkspace)
	}, 320, 180)
	tt.Frame()
	tt.Frame()
	img := tt.Image()
	foundDirectPix := false
	for y := 0; y < img.Bounds().Dy(); y++ {
		for x := 0; x < img.Bounds().Dx(); x++ {
			c := img.RGBAAt(x, y)
			if c.R == 12 && c.G == 222 && c.B == 98 {
				foundDirectPix = true
			}
		}
	}
	if !foundDirectPix {
		t.Fatal("direct Pix NRGBA image was not rendered without PNG encoding")
	}

	// Verify resident ASCII + hot/cold two-generation rotation preserves hot layout pointer.
	vp := v.panes[1]
	asciiA := vp.glyph("A", 0)
	keepLayout := vp.glyph("persistent-header-line", 0)
	for i := range 2100 {
		_ = vp.glyph("transient-"+string(rune(0x4e00+(i%1000)))+"-"+string(rune('a'+(i%26))), 0)
	}
	if vp.glyph("A", 0) != asciiA {
		t.Fatal("resident ASCII glyph was evicted")
	}
	if vp.glyph("persistent-header-line", 0) != keepLayout {
		t.Fatal("cold-generation glyph was wiped instead of promoted back to hot")
	}
}

func TestCLITerminalHidesRedundantHeaderAndSyncsLiveTitle(t *testing.T) {
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.prefs.Language = "en"
	s.prefs.Theme = "nebula-glass"
	s.prefs.Appearance = "light"
	s.prefs.ReduceMotion = true
	s.prefs.SidebarHidden = false
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.mode = workbenchCLI
	s.workbench.cliMode = true
	s.workbench.composingCLI = false
	s.workbench.activeBlockID = "vpty-live-1"
	s.workbench.ternStatus = app.TernStatus{
		Tabs: []app.TernTab{{
			BlockID:    "vpty-live-1",
			Title:      "SHELL CLI",
			AgentKind:  "shell",
			HostKind:   domain.CLITermHostBuiltin,
			HostLabel:  "Built-in terminal",
			ShellLabel: "zsh",
			Cwd:        "/Users/viking/GolandProjects/Akivili",
			Live:       true,
		}},
	}

	v := &nativeTerminalView{
		ctx:         context.Background(),
		panes:       make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64),
		queue:       make(chan terminalRequest, 64),
	}
	size := terminal.Size{Cols: 80, Rows: 24}
	if err := v.apply(terminal.Frame{
		Sequence: 1,
		Active:   1,
		Layout:   &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{
			ID:     1,
			Title:  "maintain@app-159-115:~",
			Size:   size,
			Cursor: terminal.Cursor{Row: 0, Col: 2, Visible: true, Shape: 5},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	s.cliPTYView("vpty-live-1").term = v

	tt, post := newTesterWithPost(s.view, 1280, 760)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()
	saveShotIfRequested(t, "cli-redesign-active-single", tt.Image())

	// 1. Single-pane CLI terminal must NOT render a redundant inner pane-header bar:
	// the split tools live directly in the consolidated top CLI header on the same vertical row
	// as the host label, with the terminal grid sitting flush beneath it.
	gridRect, okGrid := tt.Find("Terminal")
	hdrBadgeRect, okHdr := tt.Find("Built-in terminal")
	splitRightRect, okSplitR := tt.Find("Split right")
	splitBelowRect, okSplitB := tt.Find("Split below")
	if !okGrid || !okHdr || !okSplitR || !okSplitB {
		t.Fatalf("expected Terminal grid, CLI header badge, and consolidated split buttons (grid=%v hdr=%v splitR=%v splitB=%v)",
			okGrid, okHdr, okSplitR, okSplitB)
	}
	if _, ok := tt.AccessNamed("Close pane"); ok {
		t.Fatal("single-pane CLI terminal must not render multi-pane Close pane control")
	}
	if diff := splitRightRect.Y + splitRightRect.H/2 - (hdrBadgeRect.Y + hdrBadgeRect.H/2); diff < -6 || diff > 6 {
		t.Fatalf("expected Split right button inside consolidated CLI header row (hdr=%+v splitR=%+v)", hdrBadgeRect, splitRightRect)
	}
	if diff := splitBelowRect.Y + splitBelowRect.H/2 - (hdrBadgeRect.Y + hdrBadgeRect.H/2); diff < -6 || diff > 6 {
		t.Fatalf("expected Split below button inside consolidated CLI header row (hdr=%+v splitB=%+v)", hdrBadgeRect, splitBelowRect)
	}
	if gap := gridRect.Y - (hdrBadgeRect.Y + hdrBadgeRect.H); gap > 20 {
		t.Fatalf("expected no 26px inner pane-header between CLI header and terminal grid, got vertical gap=%.1f (hdr=%+v grid=%+v)", gap, hdrBadgeRect, gridRect)
	}

	drainQueue := func() {
		for {
			select {
			case <-v.queue:
			default:
				return
			}
		}
	}
	popAction := func(want string) (terminalRequest, bool) {
		for {
			select {
			case req := <-v.queue:
				if req.action == want {
					return req, true
				}
			default:
				return terminalRequest{}, false
			}
		}
	}

	// Clicking header split controls dispatches horizontal & vertical split requests on the active pane.
	drainQueue()
	if err := tt.Click("Split right"); err != nil {
		t.Fatalf("click Split right: %v", err)
	}
	if req, ok := popAction("split"); !ok || req.params.Pane != 1 || req.params.Vertical {
		t.Fatalf("expected horizontal split on pane 1, ok=%v req=%+v", ok, req)
	}
	drainQueue()
	if err := tt.Click("Split below"); err != nil {
		t.Fatalf("click Split below: %v", err)
	}
	if req, ok := popAction("split"); !ok || req.params.Pane != 1 || !req.params.Vertical {
		t.Fatalf("expected vertical split on pane 1, ok=%v req=%+v", ok, req)
	}

	// 2. Live OSC title must sync to BOTH the left sidebar tab item (button label + text = 2)
	// AND the top CLI header bar (text = 1), totaling 3 entries with zero pane-header duplication.
	if _, ok := tt.AccessByRole(ui.RoleButton, "maintain@app-159-115:~"); !ok {
		t.Fatalf("expected left sidebar CLI tab button synced to live title 'maintain@app-159-115:~', texts=%v", tt.Texts())
	}
	liveCount := 0
	for _, txt := range tt.Texts() {
		if txt == "maintain@app-159-115:~" {
			liveCount++
		}
	}
	if liveCount != 3 {
		t.Fatalf("expected live title 'maintain@app-159-115:~' in sidebar (label+text) and CLI header (text) only (count=3), got %d (texts=%v)", liveCount, tt.Texts())
	}
	if tt.HasText("SHELL CLI") {
		t.Fatalf("expected fallback 'SHELL CLI' replaced by live title while OSC title is set")
	}

	// 3. Updating OSC title to a new command immediately updates both header and sidebar.
	if err := v.apply(terminal.Frame{
		Sequence:     2,
		BaseSequence: 1,
		Active:       1,
		Panes:        []terminal.PaneFrame{{ID: 1, Title: "vim main.go", Size: size}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		v.bumpRev()
		s.bumpCLITerm()
	})
	tt.Frame()
	vimCount := 0
	for _, txt := range tt.Texts() {
		if txt == "vim main.go" {
			vimCount++
		}
	}
	if vimCount != 3 {
		t.Fatalf("expected updated live title 'vim main.go' synced to both sidebar and CLI header (count=3), got %d", vimCount)
	}

	// 4. Bare filesystem path title on a plain shell resolves to the accessed directory
	// name instead of the legacy "SHELL CLI" placeholder.
	if err := v.apply(terminal.Frame{
		Sequence:     3,
		BaseSequence: 2,
		Active:       1,
		Panes:        []terminal.PaneFrame{{ID: 1, Title: "/Users/viking/GolandProjects/shark-cmdb", Size: size}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		v.bumpRev()
		s.bumpCLITerm()
	})
	tt.Frame()
	if tt.HasText("SHELL CLI") {
		t.Fatalf("plain terminal must never fall back to legacy 'SHELL CLI', texts=%v", tt.Texts())
	}
	dirCount := 0
	for _, txt := range tt.Texts() {
		if txt == "shark-cmdb" {
			dirCount++
		}
	}
	if dirCount != 3 {
		t.Fatalf("expected accessed directory 'shark-cmdb' in both sidebar and CLI header when OSC title is a bare path (count=3), got %d (texts=%v)", dirCount, tt.Texts())
	}

	// 5. Multi-pane split surfaces pane count badge and Maximize/Restore toggle in the CLI header.
	if err := v.apply(terminal.Frame{
		Sequence: 4,
		Active:   1,
		Layout: &terminal.Layout{
			Split: 1,
			Ratio: 0.5,
			A:     &terminal.Layout{Pane: 1},
			B:     &terminal.Layout{Pane: 2},
		},
		Panes: []terminal.PaneFrame{
			{ID: 1, Title: "server", Size: size},
			{ID: 2, Title: "tests", Size: size},
		},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		v.bumpRev()
		s.bumpCLITerm()
	})
	tt.Frame()
	if !tt.HasText("2 panes") {
		t.Fatalf("expected '2 panes' badge in CLI header when split, texts=%v", tt.Texts())
	}
	saveShotIfRequested(t, "cli-redesign-active-split", tt.Image())
	if err := tt.Click("Maximize pane"); err != nil {
		t.Fatalf("click Maximize pane: %v", err)
	}
	tt.Frame()
	if !v.isZoomed() || !tt.HasText("Zoomed · 2") {
		t.Fatalf("expected active pane zoomed with 'Zoomed · 2' badge, zoomed=%v texts=%v", v.isZoomed(), tt.Texts())
	}
	if err := tt.Click("Restore panes"); err != nil {
		t.Fatalf("click Restore panes: %v", err)
	}
	tt.Frame()
	if v.isZoomed() {
		t.Fatal("expected Restore panes to clear zoom state")
	}
}

func TestNativeTerminalCursorBlinksWhenFocusedAndStopsUnderReduceMotion(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "en"
	s.prefs.Theme = "nebula-glass"
	s.prefs.ReduceMotion = false
	s.prefs.TerminalAppearance = terminalAppearancePrefs{
		Background:    style.RGB(18, 22, 34),
		Foreground:    style.RGB(235, 240, 250),
		CursorShape:   cursorBar,
		CursorColor:   style.RGB(0, 220, 90),
		CursorOpacity: terminalPercent{Set: true, Value: 100},
	}
	v := &nativeTerminalView{
		ctx:         context.Background(),
		panes:       make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64),
		queue:       make(chan terminalRequest, 64),
	}
	if err := v.apply(terminal.Frame{
		Sequence: 1,
		Active:   1,
		Layout:   &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{
			ID:     1,
			Size:   terminal.Size{Cols: 30, Rows: 6},
			Cursor: terminal.Cursor{Row: 0, Col: 0, Visible: true, Shape: 5},
		}},
	}); err != nil {
		t.Fatal(err)
	}

	hasCursorPixels := func(img *image.RGBA) bool {
		b := img.Bounds()
		for y := b.Min.Y; y < b.Max.Y; y++ {
			for x := b.Min.X; x < b.Max.X; x++ {
				px := img.RGBAAt(x, y)
				if px.R <= 10 && px.G >= 200 && px.B >= 70 && px.B <= 110 {
					return true
				}
			}
		}
		return false
	}

	tt, post := newTesterWithPost(func() {
		s.nativeTerminal(v, terminalCLI).Key("blink-term")
	}, 260, 120)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	if err := tt.Click("Terminal"); err != nil {
		t.Fatalf("focus terminal: %v", err)
	}
	tt.Frame()

	// Phase 0 (t=0): cursor is ON.
	if !hasCursorPixels(tt.Image()) {
		t.Fatal("expected focused terminal cursor visible on initial ON phase")
	}

	// Phase 1 (t=550ms > 530ms): cursor blinks OFF.
	tt.Advance(550 * time.Millisecond)
	if hasCursorPixels(tt.Image()) {
		t.Fatal("expected focused terminal cursor hidden during OFF blink phase at 550ms")
	}

	// Phase 2 (t=1100ms > 1060ms): cursor blinks back ON.
	tt.Advance(550 * time.Millisecond)
	if !hasCursorPixels(tt.Image()) {
		t.Fatal("expected focused terminal cursor visible again during second ON blink phase at 1100ms")
	}

	// Typing during OFF phase resets blink timer and immediately shows cursor solid ON.
	tt.Advance(550 * time.Millisecond)
	if hasCursorPixels(tt.Image()) {
		t.Fatal("expected cursor OFF before typing")
	}
	tt.Type("x")
	tt.Frame()
	if !hasCursorPixels(tt.Image()) {
		t.Fatal("expected cursor immediately solid ON after key input")
	}

	// Under ReduceMotion, cursor remains steady ON without blinking off.
	post(func() { s.setReduceMotionPref(true) })
	tt.Frame()
	tt.Advance(550 * time.Millisecond)
	if !hasCursorPixels(tt.Image()) {
		t.Fatal("expected terminal cursor steady ON under ReduceMotion")
	}
}

func TestPlainTerminalNamingLiveAddressSyncAndNoShellCLI(t *testing.T) {
	s := freshDesktopForTest()
	s.ctx = nil
	s.connected = true
	s.prefs.Language = "zh-CN"
	s.prefs.ReduceMotion = true
	s.prefs.SidebarHidden = false
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Projects = []domain.Project{
		{ID: "proj-akivili", Name: "Akivili", Path: "/Users/viking/GolandProjects/Akivili"},
	}
	s.project = "proj-akivili"
	s.workbench.ternLoaded = true
	s.workbench.mode = workbenchCLI
	s.workbench.cliMode = true
	s.workbench.composingCLI = false

	// 1. Spawning a new plain shell tab must use the project directory name, never "SHELL CLI".
	s.spawnTernAgentTab("shell", "", "")
	if len(s.workbench.ternStatus.Tabs) != 1 {
		t.Fatalf("expected 1 spawned shell tab, got %d", len(s.workbench.ternStatus.Tabs))
	}
	if got := s.workbench.ternStatus.Tabs[0].Title; got != "Akivili" {
		t.Fatalf("expected spawned plain terminal title 'Akivili', got %q", got)
	}

	// 2. Legacy persisted "SHELL CLI" tab + background tab with LiveLocation + Agent CLI tab.
	s.workbench.activeBlockID = "vpty-shell-1"
	s.workbench.ternStatus.Tabs = []app.TernTab{
		{
			BlockID:    "vpty-shell-1",
			Title:      "SHELL CLI", // legacy persisted title must never appear in UI
			AgentKind:  "shell",
			HostKind:   domain.CLITermHostBuiltin,
			HostID:     domain.CLITermHostBuiltin,
			HostLabel:  "Built-in terminal",
			ShellLabel: "zsh",
			Cwd:        "/Users/viking/GolandProjects/Akivili",
			Live:       true,
		},
		{
			BlockID:      "vpty-shell-bg",
			Title:        "SHELL CLI",
			AgentKind:    "shell",
			HostKind:     domain.CLITermHostBuiltin,
			HostID:       domain.CLITermHostBuiltin,
			HostLabel:    "Built-in terminal",
			ShellLabel:   "zsh",
			Cwd:          "/Users/viking/GolandProjects/shark-cmdb",
			LiveLocation: "maintain@shark-26-73:~",
			Live:         true,
		},
		{
			BlockID:    "vpty-claude-1",
			Title:      "CLAUDE CLI",
			AgentKind:  "claude",
			HostKind:   domain.CLITermHostBuiltin,
			HostID:     domain.CLITermHostBuiltin,
			HostLabel:  "Built-in terminal",
			ShellLabel: "zsh",
			Cwd:        "/Users/viking/GolandProjects/Akivili",
			Live:       true,
		},
	}

	size := terminal.Size{Cols: 100, Rows: 28}
	v := &nativeTerminalView{
		ctx:          context.Background(),
		panes:        make(map[int]*terminalViewport),
		splitRatios:  make(map[int]float64),
		queue:        make(chan terminalRequest, 32),
		onMetaChange: s.bumpCLITerm,
	}
	if err := v.apply(terminal.Frame{
		Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{
			ID: 1, Size: size, Cwd: "/Users/viking/GolandProjects/Akivili",
		}},
	}); err != nil {
		t.Fatal(err)
	}
	s.cliPTYView("vpty-shell-1").term = v

	// Bare filesystem path OSC title on an Agent CLI tab must preserve "CLAUDE CLI".
	agentView := &nativeTerminalView{
		ctx:         context.Background(),
		panes:       make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64),
		queue:       make(chan terminalRequest, 32),
	}
	if err := agentView.apply(terminal.Frame{
		Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{
			ID: 1, Size: size, Title: "/Users/viking/GolandProjects/Akivili",
		}},
	}); err != nil {
		t.Fatal(err)
	}
	s.cliPTYView("vpty-claude-1").term = agentView

	tt, post := newTesterWithPost(s.view, 1280, 760)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	if tt.HasText("SHELL CLI") {
		t.Fatalf("legacy 'SHELL CLI' must never render in sidebar or header, texts=%v", tt.Texts())
	}
	if !tt.HasText("Akivili") {
		t.Fatalf("expected active plain terminal to display its directory 'Akivili', texts=%v", tt.Texts())
	}
	if !tt.HasText("maintain@shark-26-73:~") {
		t.Fatalf("expected unattached background plain terminal to display its live SSH location, texts=%v", tt.Texts())
	}
	if !tt.HasText("CLAUDE CLI") {
		t.Fatalf("expected agent CLI tab to keep 'CLAUDE CLI' when OSC title is a bare path, texts=%v", tt.Texts())
	}
	if !tt.HasText("内置终端") {
		t.Fatalf("expected localized Chinese host badge '内置终端' in header, texts=%v", tt.Texts())
	}

	// 3. Automatic live sync on v.bumpRev() alone (WITHOUT manually calling s.bumpCLITerm()):
	// SSH connect -> nested remote prompt -> exit back to a different local directory.
	if err := v.apply(terminal.Frame{
		Sequence: 2, BaseSequence: 1, Active: 1,
		Panes: []terminal.PaneFrame{{
			ID:           1,
			Size:         size,
			Cwd:          "/Users/viking/GolandProjects/Akivili",
			Location:     "maintain@ywzx-harbor-25-109:~",
			RemoteTarget: "172.28.25.249",
		}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() { v.bumpRev() })
	tt.Frame()
	if _, ok := tt.AccessByRole(ui.RoleButton, "maintain@ywzx-harbor-25-109:~"); !ok {
		t.Fatalf("expected sidebar tab auto-synced to SSH host via onMetaChange, texts=%v", tt.Texts())
	}
	if !tt.HasText("172.28.25.249") {
		t.Fatalf("expected SSH target IP '172.28.25.249' surfaced in header/subtitle, texts=%v", tt.Texts())
	}

	// Exit SSH and cd into shark-cmdb -> auto-updates both sidebar and header to "shark-cmdb".
	if err := v.apply(terminal.Frame{
		Sequence: 3, BaseSequence: 2, Active: 1,
		Panes: []terminal.PaneFrame{{
			ID:   1,
			Size: size,
			Cwd:  "/Users/viking/GolandProjects/shark-cmdb",
		}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() { v.bumpRev() })
	tt.Frame()
	if _, ok := tt.AccessByRole(ui.RoleButton, "shark-cmdb"); !ok {
		t.Fatalf("expected sidebar tab auto-updated to local directory 'shark-cmdb' after SSH exit, texts=%v", tt.Texts())
	}
	if tt.HasText("maintain@ywzx-harbor-25-109:~") {
		t.Fatalf("stale remote SSH host must clear after exiting SSH, texts=%v", tt.Texts())
	}
}

func BenchmarkApplyTerminalPanePagedScrollback(b *testing.B) {
	size := terminal.Size{Cols: 120, Rows: 40}
	initRows := make([]terminal.Row, 4000)
	for i := range initRows {
		initRows[i] = terminal.Row{ID: int64(i + 1), Index: i, Runs: []terminal.Run{{Col: 0, Width: 20, Text: "01234567890123456789"}}}
	}
	pane, err := applyTerminalPane(nil, terminal.PaneFrame{
		ID: 1, Size: size, HistoryStart: 0, HistoryEnd: 4000, History: initRows,
	})
	if err != nil {
		b.Fatal(err)
	}
	b.ReportAllocs()
	b.ResetTimer()
	var step int64
	for b.Loop() {
		step++
		pane, _ = applyTerminalPane(pane, terminal.PaneFrame{
			ID:           1,
			Size:         size,
			HistoryStart: step,
			HistoryEnd:   4000 + step,
			History:      []terminal.Row{{ID: 4000 + step, Index: 3999, Runs: []terminal.Run{{Col: 0, Width: 8, Text: "appended"}}}},
			Rows:         []terminal.Row{{ID: 900000 + step, Index: 39, Runs: []terminal.Run{{Col: 0, Width: 6, Text: "prompt"}}}},
		})
	}
}
