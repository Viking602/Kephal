package ui

import (
	"context"
	"image/color"
	"math"
	"testing"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
	"kephal/internal/terminal"
)

func TestCLITerminalCodexPromptPixels(t *testing.T) {
	const cols = 36
	// Codex 0.172.0 fallback colors. The non-ASCII marker is its own run.
	bg := terminal.Style{Background: terminal.RGBColor(68, 68, 68)}
	ink := bg
	ink.Foreground = terminal.RGBColor(238, 238, 238)
	markerInk := ink
	markerInk.Attr = terminal.Bold | terminal.Faint
	padding := []terminal.Run{{Width: cols, Style: bg}}
	marker := []terminal.Run{
		{Width: 1, Text: "›", Style: markerInk},
		{Col: 1, Width: 1, Text: " ", Style: markerInk},
		{Col: 2, Width: 4, Text: "MMMM", Style: ink},
		{Col: 6, Width: cols - 6, Style: bg},
	}
	line := []terminal.Run{{Width: 6, Text: "  MMMM", Style: ink}, {Col: 6, Width: cols - 6, Style: bg}}
	history := []terminal.Row{
		{Index: 0, ID: 1, Runs: padding},
		{Index: 1, ID: 2, Runs: marker},
		{Index: 2, ID: 3, Runs: line},
	}
	screen := []terminal.Row{
		{Index: 0, ID: 4, Runs: line}, {Index: 1, ID: 5, Runs: padding},
		{Index: 2, ID: 6}, {Index: 3, ID: 7, Runs: line},
		{Index: 4, ID: 8}, {Index: 5, ID: 9}, {Index: 6, ID: 10},
	}
	left, right := style.Hex("#28527a"), style.Hex("#d9b880")
	for _, theme := range []struct {
		name         string
		bg, fg       style.Color
		shade, alpha float64
	}{
		{"dark", style.Hex("#102838"), style.Hex("#4beb74"), 255, 0.16},
		{"light", style.Hex("#f2dfbc"), style.Hex("#7a1240"), 0, 0.02},
	} {
		for _, kind := range []string{"codex", "shell"} {
			t.Run(theme.name+"/"+kind, func(t *testing.T) {
				s := demoDesktop()
				s.prefs.Appearance = theme.name
				a := &s.prefs.TerminalAppearance
				a.Background, a.Foreground, a.FontSize = theme.bg, theme.fg, 18
				v := &nativeTerminalView{ctx: context.Background(), queue: make(chan terminalRequest, 32), panes: make(map[int]*terminalViewport)}
				if err := v.apply(terminal.Frame{Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
					Panes: []terminal.PaneFrame{{ID: 1, Size: terminal.Size{Rows: len(screen), Cols: cols},
						HistoryEnd: int64(len(history)), History: history, Rows: screen}},
				}); err != nil {
					t.Fatal(err)
				}
				tb := app.TernTab{BlockID: "vpty-test", AgentKind: kind}
				s.cliPTYView(tb.BlockID).term = v
				tt, post := newTesterWithPost(func() {
					ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(left)).Draw(func(pt *ui.Painter, r ui.Rect) {
						r.W /= 2
						r.X += r.W
						pt.Fill(r, right, 0)
					}).Children(func() { s.cliBuiltinTerminalViewport(tb) })
				}, 400, 240)
				tt.Frame()
				vp := v.panes[1]
				scrollPoint := ui.Point{X: 40, Y: 40}
				tt.Wheel(scrollPoint, 0, -10*vp.cellH, true, 0)
				tt.Frame()
				grid, ok := tt.Find(s.tr("Terminal"))
				if !ok || vp.offset != len(history) {
					t.Fatalf("could not scroll to prompt: grid=%v offset=%d", grid, vp.offset)
				}
				for _, transparency := range []int{0, 100} {
					post(func() {
						a.BackgroundTransparency = terminalPercent{Set: true, Value: transparency}
						s.bumpPrefs()
					})
					tt.Frame()
					check := func(label string, row int, prompt, text bool) {
						t.Helper()
						shot := tt.Image()
						y := int(grid.Y + 3 + (float32(row)+0.5)*vp.cellH)
						for _, sample := range []struct {
							col  int
							wall style.Color
						}{{9, left}, {30, right}} {
							x := int(grid.X + 5 + (float32(sample.col)+0.5)*vp.cellW)
							want := color.RGBA{68, 68, 68, 255}
							if prompt && kind == "codex" {
								base := theme.bg
								if transparency == 100 {
									base = sample.wall
								}
								tint := func(b uint8) uint8 { return uint8(math.Round(float64(b)*(1-theme.alpha) + theme.shade*theme.alpha)) }
								want = color.RGBA{tint(base.R), tint(base.G), tint(base.B), 255}
							}
							if got := shot.RGBAAt(x, y); !codexPixelNear(got, want, 1) {
								t.Errorf("%s (%d%%) at (%d,%d): got %v, want %v", label, transparency, x, y, got, want)
							}
						}
						if text {
							want := color.RGBA{238, 238, 238, 255}
							if prompt && kind == "codex" {
								want = color.RGBA{theme.fg.R, theme.fg.G, theme.fg.B, 255}
							}
							// Look for ink inside the M glyphs without depending on edge antialiasing.
							for y := int(grid.Y + 3 + float32(row)*vp.cellH); y < int(grid.Y+3+float32(row+1)*vp.cellH); y++ {
								for x := int(grid.X + 5 + 2*vp.cellW); x < int(grid.X+5+6*vp.cellW); x++ {
									if codexPixelNear(shot.RGBAAt(x, y), want, 12) {
										return
									}
								}
							}
							t.Errorf("%s (%d%%): no glyph pixels near %v", label, transparency, want)
						}
					}
					for i, label := range []string{"upper padding", "marker line", "first continuation", "second continuation", "lower padding"} {
						check(label, i, true, i > 0 && i < 4)
					}
					check("unrelated output", 6, false, true)
					tt.Wheel(scrollPoint, 0, 2.5*vp.cellH, true, 0)
					tt.Frame()
					if vp.offset != 1 {
						t.Fatalf("expected continuation at top, offset=%d", vp.offset)
					}
					check("first continuation with marker above viewport", 0, true, true)
					tt.Wheel(scrollPoint, 0, -10*vp.cellH, true, 0)
					tt.Frame()
				}
			})
		}
	}
}

func codexPixelNear(got, want color.RGBA, tolerance int) bool {
	return math.Abs(float64(got.R)-float64(want.R)) <= float64(tolerance) &&
		math.Abs(float64(got.G)-float64(want.G)) <= float64(tolerance) &&
		math.Abs(float64(got.B)-float64(want.B)) <= float64(tolerance) && got.A == want.A
}
