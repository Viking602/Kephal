package ui

import (
	"fmt"
	"slices"
	"testing"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestSelectedGlassOptionKeepsNativeGlyphs(t *testing.T) {
	const text = "另存网页为 PDF · Settings"
	for _, dark := range []bool{false, true} {
		for _, scale := range []float32{1, 1.25, 1.5} {
			t.Run(fmt.Sprintf("dark=%t/scale=%g", dark, scale), func(t *testing.T) {
				p := resolvePalette("spring-missive", dark, ui.Preferences{})
				selected := ui.NewSignal(false)
				view := func() {
					c := ui.Current()
					c.SetTheme(themeConfigFor("spring-missive").Theme(dark))
					ui.Row().Style(s.Width(s.Fill), s.Height(s.Fill), s.Padding(8), s.Align(s.Center), s.Background(p.PanelOpaque)).Children(func() {
						row := ui.Row().Style(s.Radius(9), s.Padding(4, 8))
						styleGlassOptionRow(row, func() palette { return p }, selected.Get)
						row.Children(func() {
							ui.Text(text).Style(s.FontSize(12.5), s.FontWeight(500), s.TextColor(p.Text), s.SingleLine(true), s.Ellipsis("…"), s.MaxWidth(105))
						})
					})
				}
				rec := ui.NewRecorder(view, ui.RecorderOptions{Width: 300, Height: 72, Scale: scale, Dark: dark})
				defer rec.Close()
				regular := slices.Clone(rec.Frame(0, nil).Glyphs)
				rec.Do(func() { selected.Set(true) })
				active := rec.Frame(250*time.Millisecond, nil).Glyphs
				if len(regular) == 0 || !slices.Equal(regular, active) {
					t.Fatal("selection changed the native glyphs, pixel positions or raster")
				}
				saveShotIfRequested(t, fmt.Sprintf("selected-glass-option-%t-%.0f", dark, scale*100), ui.Render(view, 180, 42, scale))
			})
		}
	}
}

func TestThemeTextContrastAcrossSurfaces(t *testing.T) {
	for _, preset := range themePresets {
		for _, dark := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/dark=%t", preset.ID, dark), func(t *testing.T) {
				p := resolvePalette(preset.ID, dark, ui.Preferences{})
				for _, base := range []s.Color{p.Canvas, p.Bg2, p.PanelOpaque} {
					for _, surface := range []s.Color{base, p.SurfacePressed, p.SidebarRowSelected, p.CodeBg} {
						bg := base.Mix(surface, float32(surface.A)/255)
						bg.A = 255
						for name, ink := range map[string]s.Color{
							"body": p.Text, "muted": p.TextMuted, "metadata and placeholders": p.TextSubtle, "multiplier": p.MultiplierText,
						} {
							if contrastRatio(ink, bg) < 4.5 {
								t.Errorf("%s text on %+v has contrast %.2f", name, bg, contrastRatio(ink, bg))
							}
						}
					}
				}
				tk := lobeTokensFrom(p)
				if tk.Text != p.Text || tk.TextSecondary != p.TextMuted || tk.TextPlaceholder != p.TextSubtle {
					t.Fatal("native and component-library text colors differ")
				}
			})
		}
	}
}
