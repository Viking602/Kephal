package ui

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	mygostyle "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/terminal"
)

func TestNativeTerminalAppearanceSettings(t *testing.T) {
	s := demoDesktop()
	s.connected = false
	s.prefs.Language = "en"
	s.openSettings(9, "")
	tt := ui.NewTester(s.view, 1440, 1100)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	click := func(label string) {
		t.Helper()
		if err := tt.Click(label); err != nil {
			t.Fatal(err)
		}
		tt.Frame()
	}
	click("Terminal appearance")
	click("Bar")
	a := &s.prefs.TerminalAppearance
	if a.CursorShape != cursorBar {
		t.Fatalf("cursor shape = %d", a.CursorShape)
	}
	setSlider := func(label string, key ui.Key) {
		t.Helper()
		slider, ok := tt.AccessByRole(ui.RoleSlider, label)
		if !ok || slider.Bounds.H == 0 {
			t.Fatalf("missing slider %s", label)
		}
		tt.ClickAt(slider.Bounds.Center())
		tt.Key(0, key)
		tt.Frame()
	}
	setSlider("Font size", ui.KeyEnd)
	setSlider("Background transparency", ui.KeyEnd)
	setSlider("Cursor opacity", ui.KeyHome)
	if a.FontSize != 32 || a.BackgroundTransparency != (terminalPercent{true, 100}) || a.CursorOpacity != (terminalPercent{true, 0}) {
		t.Fatalf("sliders did not update preferences: %+v", a)
	}
	click("Use code font")
	tt.Advance(300 * time.Millisecond)
	click(bundledMonoFont)
	if a.FontFamily != bundledMonoFont || s.prefs.CodeFont != "" {
		t.Fatalf("terminal font %q, global code font %q", a.FontFamily, s.prefs.CodeFont)
	}
	tt.Advance(300 * time.Millisecond)
	// A hex edit traverses the actual color popover and its retained input state.
	colorButton, ok := tt.AccessByRole(ui.RoleButton, "Text color")
	if !ok {
		t.Fatal("missing text color picker")
	}
	tt.ClickAt(colorButton.Bounds.Center())
	tt.Advance(300 * time.Millisecond)
	click("Hex")
	tt.Key(ui.Cmd, ui.KeyA)
	tt.Type("#12ab34")
	tt.Key(0, ui.KeyEnter)
	tt.Frame()
	if a.Foreground != mygostyle.Hex("#12ab34") {
		t.Fatalf("color picker committed %+v", a.Foreground)
	}
	tt.Key(0, ui.KeyEscape)
	tt.Advance(300 * time.Millisecond)
	if !s.settings {
		t.Fatal("closing the color picker closed terminal settings")
	}
	before := clonePrefs(s.prefs)
	dir := t.TempDir()
	if err := writePrefs(dir, before); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(dir, "layout.json"))
	if err != nil {
		t.Fatal(err)
	}
	var loaded prefs
	if err := json.Unmarshal(b, &loaded); err != nil || !prefsEqual(loaded, before) {
		t.Fatalf("appearance did not survive reloading: %+v, %v", loaded.TerminalAppearance, err)
	}
	click("Reset appearance")
	tt.Frame()
	if *a != (terminalAppearancePrefs{}) || prefsEqual(before, s.prefs) {
		t.Fatalf("reset did not restore inherited settings: %+v", a)
	}
}

func TestNativeTerminalAppearanceRendering(t *testing.T) {
	s := demoDesktop()
	v := &nativeTerminalView{ctx: context.Background(), queue: make(chan terminalRequest, 64), panes: make(map[int]*terminalViewport)}
	if err := v.apply(terminal.Frame{Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{ID: 1, Size: terminal.Size{Rows: 3, Cols: 10}, Cursor: terminal.Cursor{Visible: true},
			Rows: []terminal.Row{{ID: 1, Runs: []terminal.Run{{Col: 2, Width: 1, Text: "x"},
				{Col: 3, Width: 1, Style: terminal.Style{Background: terminal.IndexedColor(1)}}}}}}}}); err != nil {
		t.Fatal(err)
	}
	p := palette{CodeFont: defaultCodeFont, TerminalFg: mygostyle.Hex("#eeeeee"), TerminalBg: mygostyle.RGBA(8, 17, 31, 0.75), TerminalCursor: mygostyle.Hex("#227799")}
	base := s.prefs.TerminalAppearance.resolve(p)
	if base.font.Size != 13 || base.font.Family != p.CodeFont || base.backdrop != p.TerminalBg || base.foreground != p.TerminalFg {
		t.Fatalf("legacy defaults changed: %+v", base)
	}
	if base.shape(1) != cursorBlock || base.shape(3) != cursorUnderline || base.shape(6) != cursorBar {
		t.Fatal("auto cursor did not follow VT shapes")
	}
	bg := mygostyle.Hex("#102030")
	a := &s.prefs.TerminalAppearance
	tt, post := newTesterWithPost(func() {
		rx := s.rxInit()
		ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Height(mygostyle.Fill), mygostyle.Background(bg)).Children(func() {
			s.nativeTerminal(v, terminalSidebar).Style(mygostyle.Basis(0), mygostyle.Grow(1))
			ui.Box().Style(mygostyle.Width(10), mygostyle.Height(mygostyle.Fill), mygostyle.NoShrink(true),
				mygostyle.Background(func() mygostyle.Color {
					_ = rx.prefsRev.Get()
					return a.resolve(s.pal()).backdrop
				}))
		})
	}, 300, 100)
	tt.Frame()
	tt.Frame()
	vp := v.panes[1]
	oldWidth, oldHeight, oldCols := vp.cellW, vp.cellH, vp.sentSize.Cols
	vp.glyph("unused after resize", 0)
	post(func() {
		a.FontSize, a.Background, a.Foreground = 24, mygostyle.Hex("#e02030"), mygostyle.Hex("#aa8866")
		a.ANSI[1], a.CursorColor, a.CursorShape = mygostyle.Hex("#123456"), mygostyle.Hex("#00ee33"), cursorBar
		a.BackgroundTransparency = terminalPercent{true, 100}
		s.bumpPrefs()
	})
	tt.Frame()
	image := tt.Image()
	pixel := image.RGBAAt(200, 90)
	if pixel.R != bg.R || pixel.G != bg.G || pixel.B != bg.B {
		t.Fatalf("transparent terminal covered its parent: %v", pixel)
	}
	if vp.font.Size != 24 || vp.cellW <= oldWidth || vp.cellH <= oldHeight || vp.sentSize.Cols >= oldCols || vp.glyphs[terminalGlyph{text: "unused after resize"}] != nil {
		t.Fatalf("font change did not reshape and resize the terminal: font %+v, PTY %+v", vp.font, vp.sentSize)
	}
	if v.style.color(terminal.IndexedColor(1), p.TerminalFg) != a.ANSI[1] ||
		v.style.color(terminal.RGBColor(17, 51, 85), p.TerminalFg) != mygostyle.Hex("#113355") ||
		v.style.color(terminal.IndexedColor(196), p.TerminalFg) != mygostyle.Hex("#ff0000") {
		t.Fatal("palette override changed the wrong ANSI or truecolor entry")
	}
	if mark, adjacent := image.RGBAAt(5, 6), image.RGBAAt(9, 6); mark.G != 238 || adjacent.G != bg.G {
		t.Fatalf("bar cursor pixels: %v, adjacent %v", mark, adjacent)
	}
	if px := image.RGBAAt(7+int(3*vp.cellW), 6); px.R != 0x12 || px.G != 0x34 || px.B != 0x56 {
		t.Fatalf("transparency faded the explicit ANSI background: %v", px)
	}
	post(func() {
		a.BackgroundTransparency.Value = 50
		s.bumpPrefs()
	})
	tt.Frame()
	half := tt.Image().RGBAAt(200, 90)
	if reference := tt.Image().RGBAAt(295, 90); half != reference {
		t.Fatalf("terminal composited its backdrop more than once: %v, expected %v", half, reference)
	}
	post(func() {
		a.BackgroundTransparency.Value = 0
		s.bumpPrefs()
	})
	tt.Frame()
	opaque := tt.Image().RGBAAt(200, 90)
	if opaque.R != a.Background.R || half.R <= bg.R || half.R >= opaque.R {
		t.Fatalf("background transparency levels: %v, %v, %v", pixel, half, opaque)
	}
	if err := v.apply(terminal.Frame{Sequence: 2, BaseSequence: 1, Active: 1,
		Panes: []terminal.PaneFrame{{ID: 1, Size: vp.data.Size, Cursor: terminal.Cursor{Visible: true, Col: 2}}}}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		a.CursorShape, a.CursorOpacity = cursorBlock, terminalPercent{true, 100}
		s.bumpPrefs()
		v.bumpRev()
	})
	tt.Frame()
	glyphVisible := false
	for y := 4; y < int(vp.cellH)+2; y++ {
		for x := int(5+2*vp.cellW) + 1; x < int(5+3*vp.cellW); x++ {
			if tt.Image().RGBAAt(x, y).G < 90 {
				glyphVisible = true
			}
		}
	}
	if !glyphVisible {
		t.Fatal("a fully opaque block cursor concealed the glyph underneath")
	}
}

func TestBottomTerminalUsesAppearanceBackdrop(t *testing.T) {
	const width, height = 520, 230
	for _, mode := range []struct {
		name  string
		under mygostyle.Color
	}{
		{"light", mygostyle.Hex("#BCD0DD")},
		{"dark", mygostyle.Hex("#344260")},
	} {
		t.Run(mode.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance = mode.name
			s.page = wsPageTerminal
			thread, ok := s.current()
			if !ok {
				t.Fatal("missing test thread")
			}
			pv := s.panel(thread.ID)
			v := &nativeTerminalView{ctx: context.Background(), queue: make(chan terminalRequest, 64), panes: make(map[int]*terminalViewport)}
			if err := v.apply(terminal.Frame{
				Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
				Panes: []terminal.PaneFrame{{ID: 1, Size: terminal.Size{Rows: 8, Cols: 60},
					Rows: []terminal.Row{{ID: 1, Runs: []terminal.Run{
						{Text: "Terminal output", Width: 15},
					}}},
				}},
			}); err != nil {
				t.Fatal(err)
			}
			pv.terminal = v
			a := &s.prefs.TerminalAppearance
			tt, post := newTesterWithPost(func() {
				s.initViewReactive(ui.Current())
				rx := s.rxInit()
				ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Height(mygostyle.Fill), mygostyle.Background(mode.under)).Children(func() {
					ui.Column().Style(mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Height(mygostyle.Fill)).Children(func() {
						s.terminalPanel(s.palPeek(), thread, pv)
					})
					ui.Box().Style(mygostyle.Width(10), mygostyle.Height(mygostyle.Fill), mygostyle.NoShrink(true),
						mygostyle.Background(func() mygostyle.Color {
							_ = rx.prefsRev.Get()
							return a.resolve(s.pal()).backdrop
						}))
				})
			}, width, height)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			for _, state := range []string{"attached", "empty"} {
				if state == "empty" {
					post(func() {
						pv.terminal = nil
						pv.bumpTerminal()
					})
				}
				for _, percent := range []int{0, 81, 100} {
					post(func() {
						a.BackgroundTransparency = terminalPercent{Set: true, Value: percent}
						s.bumpPrefs()
					})
					tt.Frame()
					shot := tt.Image()
					actual, reference := shot.RGBAAt(12, height-15), shot.RGBAAt(width-5, height-15)
					if actual != reference {
						t.Errorf("%s at %d%% composited over the wrong background: got %v, expected %v", state, percent, actual, reference)
					}
					if state == "attached" && percent == 81 {
						saveShotIfRequested(t, "bottom-terminal-81-"+mode.name, shot)
					}
				}
			}
		})
	}
}
