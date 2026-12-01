package ui

import (
	"image"
	"testing"

	"github.com/egoist/mygo/ui"
)

func TestFileIconsFollowAppearance(t *testing.T) {
	files := []string{"go.mod", "go.sum", ".gitignore", "README.md", "report.pdf", "index.tsx"}
	dark := false
	background := ui.Hex("#EAE7E2")
	tt := ui.NewTester(func(c *ui.Context) {
		c.SetTheme(themeConfigFor("spring-missive").Theme(dark))
		ui.Column(c).Fill().Background(background).Children(func() {
			ui.Row(c).Children(func() {
				for _, name := range files {
					fileIconView(c, name, 24)
				}
			})
			ui.Row(c).Children(func() {
				for _, name := range files {
					icon, ok := fileLinkInlineIcon(name, 25)
					if !ok {
						t.Fatalf("no inline icon for %s", name)
					}
					ui.Box(c).Size(24, 24).Draw(icon.Draw)
				}
			})
		})
	}, len(files)*24, 48)

	check := func(mode string) {
		img := tt.Image()
		corner := img.RGBAAt(0, 0)
		if corner.R != background.R || corner.G != background.G || corner.B != background.B {
			t.Fatalf("%s icons were not drawn on the requested background", mode)
		}
		for i, name := range files {
			for row := range 2 {
				rect := image.Rect(i*24, row*24, (i+1)*24, (row+1)*24)
				visible := 0
				for y := rect.Min.Y; y < rect.Max.Y; y++ {
					for x := rect.Min.X; x < rect.Max.X; x++ {
						pixel := img.RGBAAt(x, y)
						ink := ui.RGB(pixel.R, pixel.G, pixel.B)
						if contrastRatio(ink, background) >= 3 {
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
	dark = true
	background = ui.Hex("#484C64")
	tt.Frame()
	check("dark")
}

func TestBrandMarksRespectTintAndArtwork(t *testing.T) {
	tint := ui.Hex("#628AB1")
	dark := false
	tt := ui.NewTester(func(c *ui.Context) {
		c.SetTheme(themeConfigFor("spring-missive").Theme(dark))
		ui.Row(c).Fill().Background(ui.Hex("#DBD7D1")).Children(func() {
			runtimeLogoTinted(c, "ollama", 32, tint)
			runtimeLogoTinted(c, "agy", 32, tint)
		})
	}, 64, 32)
	light := tt.Image()
	dark = true
	tt.Frame()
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
