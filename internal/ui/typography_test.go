package ui

import (
	"fmt"
	"slices"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

func TestLabelEmphasisKeepsNativeGlyphs(t *testing.T) {
	const text = "另存网页为 PDF · Settings"
	for _, dark := range []bool{false, true} {
		for _, scale := range []float32{1, 1.25, 1.5} {
			t.Run(fmt.Sprintf("dark=%t/scale=%g", dark, scale), func(t *testing.T) {
				p := resolvePalette("spring-missive", dark, ui.Preferences{})
				selected := false
				view := func(c *ui.Context) {
					c.SetTheme(themeConfigFor("spring-missive").Theme(dark))
					ui.Row(c).Fill().Padding(8).AlignItems(ui.Center).Background(p.PanelOpaque).Children(func() {
						emphasizedText(c, text, 12.5, 500, p.Text, selected).SingleLine().Ellipsis("…").MaxWidth(105)
					})
				}
				rec := ui.NewRecorder(view, ui.RecorderOptions{Width: 300, Height: 72, Scale: scale, Dark: dark})
				defer rec.Close()
				regular := slices.Clone(rec.Frame(0).Glyphs)
				selected = true
				strong := rec.Frame(16 * time.Millisecond).Glyphs
				if len(regular) == 0 || len(strong) != 2*len(regular) {
					t.Fatalf("expected one stroke per fill glyph, regular=%d emphasized=%d", len(regular), len(strong))
				}
				if !slices.Equal(regular, strong[len(regular):]) {
					t.Fatal("emphasis changed the native fill glyph, pixel position or raster")
				}
				saveShotIfRequested(t, fmt.Sprintf("label-emphasis-%t-%.0f", dark, scale*100), ui.Render(view, 180, 42, scale))
			})
		}
	}
}

func TestThemeTextContrastAcrossSurfaces(t *testing.T) {
	for _, preset := range themePresets {
		for _, dark := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/dark=%t", preset.ID, dark), func(t *testing.T) {
				p := resolvePalette(preset.ID, dark, ui.Preferences{})
				for _, base := range []ui.Color{p.Canvas, p.Bg2, p.PanelOpaque} {
					for _, surface := range []ui.Color{base, p.SurfacePressed, p.SidebarRowSelected, p.CodeBg} {
						bg := base.Mix(surface, float32(surface.A)/255)
						bg.A = 255
						for name, ink := range map[string]ui.Color{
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
