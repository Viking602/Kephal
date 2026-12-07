package ui

import (
	"image"
	"testing"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestFileIconsFollowAppearance(t *testing.T) {
	files := []string{"go.mod", "go.sum", ".gitignore", "README.md", "report.pdf", "index.tsx"}
	background := ui.NewSignal(s.Hex("#EAE7E2"))
	cfg := themeConfigFor("spring-missive")
	tt := ui.NewTester(func() {
		ui.Current().SetThemes(cfg.Theme(false), cfg.Theme(true))
		ui.Column().Style(s.Width(s.Fill), s.Height(s.Fill), s.Background(background)).Children(func() {
			ui.Row().Children(func() {
				for _, name := range files {
					fileIconView(name, 24)
				}
			})
			ui.Row().Children(func() {
				for _, name := range files {
					icon, ok := fileLinkInlineIcon(name, 25)
					if !ok {
						t.Fatalf("no inline icon for %s", name)
					}
					ui.Box().Style(s.Width(24), s.Height(24)).Draw(icon.Draw)
				}
			})
		})
	}, float32(len(files)*24), 48)

	check := func(mode string) {
		img := tt.Image()
		bg := background.Peek()
		corner := img.RGBAAt(0, 0)
		if corner.R != bg.R || corner.G != bg.G || corner.B != bg.B {
			t.Fatalf("%s icons were not drawn on the requested background", mode)
		}
		for i, name := range files {
			for row := range 2 {
				rect := image.Rect(i*24, row*24, (i+1)*24, (row+1)*24)
				visible := 0
				for y := rect.Min.Y; y < rect.Max.Y; y++ {
					for x := rect.Min.X; x < rect.Max.X; x++ {
						pixel := img.RGBAAt(x, y)
						ink := s.RGB(pixel.R, pixel.G, pixel.B)
						if contrastRatio(ink, bg) >= 3 {
							visible++
						}
					}
				}
				if visible < 12 {
					t.Errorf("%s %s row %d has only %d clearly visible pixels", mode, name, row, visible)
				}
			}
		}
		saveShotIfRequested(t, "file-icons-"+mode, img)
	}
	check("light")
	background.Set(s.Hex("#484C64"))
	tt.SetDark(true)
	check("dark")
}

func TestBrandMarksRespectTintAndArtwork(t *testing.T) {
	tint := s.Hex("#628AB1")
	cfg := themeConfigFor("spring-missive")
	tt := ui.NewTester(func() {
		ui.Current().SetThemes(cfg.Theme(false), cfg.Theme(true))
		ui.Row().Style(s.Width(s.Fill), s.Height(s.Fill), s.Background(s.Hex("#DBD7D1"))).Children(func() {
			runtimeLogoTinted("ollama", 32, tint)
			runtimeLogoTinted("agy", 32, tint)
		})
	}, 64, 32)
	light := tt.Image()
	tt.SetDark(true)
	darkImg := tt.Image()
	for _, img := range []*image.RGBA{light, darkImg} {
		found := false
		for y := range 32 {
			for x := range 32 {
				px := img.RGBAAt(x, y)
				found = found || px.R == tint.R && px.G == tint.G && px.B == tint.B
			}
		}
		if !found {
			t.Fatal("monochrome brand failed to use the supplied icon tint")
		}
	}
	warm, cool := false, false
	for y := range 32 {
		for x := 32; x < 64; x++ {
			px := light.RGBAAt(x, y)
			if px != darkImg.RGBAAt(x, y) {
				t.Fatal("multicolor brand artwork changed with the color scheme")
			}
			warm = warm || int(px.R)-int(px.B) > 50
			cool = cool || int(px.B)-int(px.R) > 50
		}
	}
	if !warm || !cool {
		t.Fatal("expected the original warm and cool colors in the Antigravity mark")
	}
}
