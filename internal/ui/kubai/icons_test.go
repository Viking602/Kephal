package kubai

import (
	"image/color"
	"testing"
)

func TestAllKubaiLineIconsParseAndRender(t *testing.T) {
	if len(allIcons) < 150 {
		t.Fatalf("expected >= 150 Kubai Line icons, got %d", len(allIcons))
	}
	for _, tc := range allIcons {
		svg := tc.icon.get()
		if svg == nil {
			t.Fatalf("icon %q returned nil SVG", tc.name)
		}
		w, h := svg.Size()
		if w != 24 || h != 24 {
			t.Fatalf("icon %q size = (%v,%v), want (24,24)", tc.name, w, h)
		}
		img := svg.Image(24, 24, color.RGBA{R: 20, G: 120, B: 100, A: 255})
		if img == nil {
			t.Fatalf("icon %q rasterized to nil", tc.name)
		}
		nonEmpty := 0
		for i := 3; i < len(img.Pix); i += 4 {
			if img.Pix[i] > 0 {
				nonEmpty++
			}
		}
		if nonEmpty < 6 {
			t.Fatalf("icon %q rasterized with too few opaque pixels: %d", tc.name, nonEmpty)
		}
	}
}
