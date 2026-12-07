package ui

import (
	"fmt"
	"image"
	"testing"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestSettingsPreviewCorners(t *testing.T) {
	const padding, gap = 16, 16
	for _, scale := range []float32{1, 1.25, 1.5, 2} {
		t.Run(fmt.Sprint(scale), func(t *testing.T) {
			p := resolvePalette("spring-missive", false, ui.Preferences{})
			p.Border = style.Transparent
			tt := ui.NewTester(func() {
				ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(padding), style.Gap(gap), style.Background(style.Hex("#FFFFFF"))).Children(func() {
					settingsSliderPreview(p, "one-layer", func(pt *ui.Painter, r ui.Rect) {
						pt.Fill(r, style.Hex("#000000"), 0)
					}, func() {})
					settingsSliderPreview(p, "three-layers", func(pt *ui.Painter, r ui.Rect) {
						pt.Fill(r, style.Hex("#000000"), 0)
						pt.Fill(r, style.Hex("#000000"), 0)
						pt.Fill(r, style.Hex("#000000"), 0)
					}, func() {})
				})
			}, 200, 64)
			tt.SetScale(scale)
			img := tt.Image()
			left := int(padding * scale)
			step := int((68 + gap) * scale)
			corner := int(radiusControl * scale)
			var softened int
			for y := left; y < left+corner; y++ {
				for x := left; x < left+corner; x++ {
					a, b := img.RGBAAt(x, y), img.RGBAAt(x+step, y)
					if a != b {
						t.Fatalf("layer count changed edge coverage at %d,%d: %v vs %v", x-left, y-left, a, b)
					}
					if a.R > 0 && a.R < 255 {
						softened++
					}
				}
			}
			if softened < 3 || img.RGBAAt(left, left).R != 255 || img.RGBAAt(left+corner, left+corner).R != 0 {
				t.Fatal("preview must have an antialiased round edge and an opaque center")
			}
		})
	}
}

func TestAppearanceSliderPreviewsAlign(t *testing.T) {
	for _, dark := range []bool{false, true} {
		appearance := "light"
		if dark {
			appearance = "dark"
		}
		t.Run(appearance, func(t *testing.T) {
			prefs := ui.Preferences{ReduceMotion: true, TextScale: 1}
			p := resolvePalette("spring-missive", dark, prefs)
			p.Wallpaper = presetWallpaperBitmap("alpine-dusk", true)
			p.WallpaperFit = ui.Cover
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Appearance = appearance
			s.prefs.Wallpaper = wallpaperPresetRef("alpine-dusk")
			tt := ui.NewTesterWith(func() {
				c := ui.Current()
				c.SetTheme(themeConfigFor("spring-missive").Theme(dark))
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(16)).Draw(func(pt *ui.Painter, r ui.Rect) {
					drawThemeBackdropRounded(pt, r, p, 0)
				}).Children(func() {
					s.settingsFlatGroup(p, s.tr("General & Appearance"), func() {
						s.settingsGlassTransparencyRow(func() bool { return false })
						s.settingsWallpaperTextClarityRow(false)
					})
				})
			}, 900, 226, ui.TesterOptions{Dark: dark, Preferences: prefs})
			transparency, ok := tt.AccessByRole(ui.RoleSlider, s.tr("Glass transparency"))
			clarity, okClarity := tt.AccessByRole(ui.RoleSlider, s.tr("Text clarity"))
			if !ok || !okClarity || transparency.Bounds.X != clarity.Bounds.X || transparency.Bounds.W != clarity.Bounds.W {
				t.Fatalf("preview and slider columns do not align: %v vs %v", transparency.Bounds, clarity.Bounds)
			}
			img := tt.Image()
			crop := img.SubImage(image.Rect(16, 12, 884, 201)).(*image.RGBA)
			saveShotIfRequested(t, "settings-slider-corners-"+appearance, crop)
		})
	}
}
