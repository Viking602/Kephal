package ui

import (
	"image"
	"image/png"
	"os"
	"path/filepath"
	"testing"

	"github.com/egoist/mygo/ui"
)

func saveCroppedTopRightShot(t *testing.T, name string, full *image.RGBA) {
	t.Helper()
	dir := os.Getenv("KEPHAL_WALLPAPER_SHOT_DIR")
	if dir == "" || full == nil {
		return
	}
	saveShotIfRequested(t, name, full)
	b := full.Bounds()
	w := min(420, b.Dx())
	h := min(120, b.Dy())
	crop := full.SubImage(image.Rect(b.Max.X-w, b.Min.Y, b.Max.X, b.Min.Y+h))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir shots: %v", err)
	}
	f, err := os.Create(filepath.Join(dir, name+"-crop.png"))
	if err != nil {
		t.Fatalf("create crop shot: %v", err)
	}
	defer f.Close()
	if err := png.Encode(f, crop); err != nil {
		t.Fatalf("encode crop shot: %v", err)
	}
}

func TestWindowsCaptionControlsInsideFloatingCapsule(t *testing.T) {
	cases := []struct {
		name       string
		theme      string
		appearance string
	}{
		{name: "light-firefly", theme: "spring-missive", appearance: "light"},
		{name: "dark-nebula", theme: "nebula", appearance: "dark"},
		{name: "light-graphite", theme: "graphite", appearance: "light"},
		{name: "dark-graphite", theme: "graphite", appearance: "dark"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := nebulaDemoDesktop(tc.appearance)
			s.prefs.Theme = tc.theme
			s.prefs.Appearance = tc.appearance
			s.prefs.Language = "zh-Hans"
			s.forceCustomWinControls = true
			s.windowStateInit = true
			s.windowFocused = true

			var minHits, maxHits, closeHits int
			s.winMinimizeFn = func() { minHits++ }
			s.winMaximizeToggleFn = func() {
				maxHits++
				s.winMaximized = !s.winMaximized
				s.rxInit().winMaximized.Set(s.winMaximized)
			}
			s.winCloseFn = func() { closeHits++ }

			tt := ui.NewTester(s.view, 1360, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			// Windows with HideWindowButtons: true reports zero native TitleBar insets.
			tt.SetTitleBar(ui.TitleBar{})
			tt.Frame()

			minBtn, okMin := tt.AccessByRole(ui.RoleButton, "最小化")
			maxBtn, okMax := tt.AccessByRole(ui.RoleButton, "最大化")
			closeBtn, okClose := tt.AccessByRole(ui.RoleButton, "关闭")
			if !okMin || !okMax || !okClose {
				t.Fatalf("expected all 3 custom Windows caption buttons, got min=%v max=%v close=%v", okMin, okMax, okClose)
			}

			// Verify strict containment inside the floating topbar capsule:
			// capsule sits at y=10..50, x=10..1350 (sideMargin=10, padTop=10, innerH=40).
			// Every button must have >=5px vertical & right margin inside the capsule (never overflowing!).
			const (
				capsuleTop    float32 = 10
				capsuleBottom float32 = 50
				capsuleRight  float32 = 1350
			)
			for _, b := range []ui.AccessInfo{minBtn, maxBtn, closeBtn} {
				if b.Bounds.Y < capsuleTop+4 || b.Bounds.Y+b.Bounds.H > capsuleBottom-4 {
					t.Fatalf("button %q vertically overflows floating capsule [%.1f..%.1f]: bounds=%+v",
						b.Name, capsuleTop, capsuleBottom, b.Bounds)
				}
				if b.Bounds.X+b.Bounds.W > capsuleRight-4 {
					t.Fatalf("button %q overflows floating capsule right edge %.1f: bounds=%+v",
						b.Name, capsuleRight, b.Bounds)
				}
			}
			if !(minBtn.Bounds.X < maxBtn.Bounds.X && maxBtn.Bounds.X < closeBtn.Bounds.X) {
				t.Fatalf("expected left-to-right order Min < Max < Close, got min=%.1f max=%.1f close=%.1f",
					minBtn.Bounds.X, maxBtn.Bounds.X, closeBtn.Bounds.X)
			}

			// Hover Minimize and capture visual verification shot.
			tt.MoveTo(ui.Point{X: minBtn.Bounds.X + minBtn.Bounds.W/2, Y: minBtn.Bounds.Y + minBtn.Bounds.H/2})
			tt.Frame()
			saveCroppedTopRightShot(t, "win-caption-hover-min-"+tc.name, tt.Image())

			// Hover Close and verify the Fluent red hover fill is strictly inside the capsule
			// (zero red overflow above y=10, below y=50, or past x=1350!).
			tt.MoveTo(ui.Point{X: closeBtn.Bounds.X + closeBtn.Bounds.W/2, Y: closeBtn.Bounds.Y + closeBtn.Bounds.H/2})
			tt.Frame()
			closeImg := tt.Image()
			saveCroppedTopRightShot(t, "win-caption-hover-close-"+tc.name, closeImg)
			isFluentRed := func(x, y int) bool {
				c := closeImg.RGBAAt(x, y)
				return c.R > 160 && c.G < 80 && c.B < 80
			}
			// Sample interior of Close button away from the white X glyph (top-left inner corner).
			if !isFluentRed(int(closeBtn.Bounds.X)+4, int(closeBtn.Bounds.Y)+4) {
				t.Fatalf("expected Fluent red hover pill inside Close button, got rgba=%+v",
					closeImg.RGBAAt(int(closeBtn.Bounds.X)+4, int(closeBtn.Bounds.Y)+4))
			}
			// Sample outside the capsule (above y=10, below y=50, right of x=1350): must NEVER be red!
			for _, pt := range [][2]int{
				{int(closeBtn.Bounds.X) + 16, 4},    // above capsule
				{int(closeBtn.Bounds.X) + 16, 54},   // below capsule
				{1355, int(closeBtn.Bounds.Y) + 14}, // right of capsule
			} {
				if isFluentRed(pt[0], pt[1]) {
					t.Fatalf("Close button red hover leaked outside floating capsule at (%d,%d): rgba=%+v",
						pt[0], pt[1], closeImg.RGBAAt(pt[0], pt[1]))
				}
			}

			// Click Minimize, Maximize (switches label to 向下还原), and Close.
			tt.ClickAt(ui.Point{X: minBtn.Bounds.X + minBtn.Bounds.W/2, Y: minBtn.Bounds.Y + minBtn.Bounds.H/2})
			tt.ClickAt(ui.Point{X: maxBtn.Bounds.X + maxBtn.Bounds.W/2, Y: maxBtn.Bounds.Y + maxBtn.Bounds.H/2})
			tt.Frame()
			if !s.winMaximized {
				t.Fatal("expected clicking Maximize button to toggle winMaximized=true")
			}
			if _, okRestore := tt.AccessByRole(ui.RoleButton, "向下还原"); !okRestore {
				t.Fatal("expected Maximize button label to switch to '向下还原' when maximized")
			}
			tt.ClickAt(ui.Point{X: closeBtn.Bounds.X + closeBtn.Bounds.W/2, Y: closeBtn.Bounds.Y + closeBtn.Bounds.H/2})
			if minHits != 1 || maxHits != 1 || closeHits != 1 {
				t.Fatalf("expected 1 click per caption button, got min=%d max=%d close=%d", minHits, maxHits, closeHits)
			}
		})
	}

	// Narrow viewport (<860px) also renders Windows controls cleanly inside compact header.
	sNarrow := nebulaDemoDesktop("light")
	sNarrow.prefs.Language = "zh-Hans"
	sNarrow.forceCustomWinControls = true
	ttNarrow := ui.NewTester(sNarrow.view, 760, 820)
	ttNarrow.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttNarrow.SetTitleBar(ui.TitleBar{})
	ttNarrow.Frame()
	for _, lbl := range []string{"最小化", "最大化", "关闭"} {
		if _, ok := ttNarrow.AccessByRole(ui.RoleButton, lbl); !ok {
			t.Fatalf("narrow compact header missing custom Windows button %q", lbl)
		}
	}

	// macOS (TitleBar.Left > 0) must NEVER render custom Windows caption buttons.
	ttNarrow.Resize(1360, 860)
	ttNarrow.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
	ttNarrow.Frame()
	if _, ok := ttNarrow.AccessByRole(ui.RoleButton, "最小化"); ok {
		t.Fatal("macOS titlebar (bar.Left > 0) must NOT render custom Windows caption buttons")
	}
}
