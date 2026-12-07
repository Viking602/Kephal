package ui

import (
	"bytes"
	"testing"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestAmbientGradientPreservesRoundedSurfacePixels(t *testing.T) {
	render := func(clipped bool, g ui.RadialGradient) []byte {
		v := ui.NewTester(func() {
			ui.Box().Style(s.Width(s.Fill), s.Height(s.Fill), s.Background(s.Hex("#343B4B"))).Draw(func(pt *ui.Painter, _ ui.Rect) {
				r := ui.Rect{X: 7.5, Y: -13.75, W: 513, H: 422}
				if clipped {
					fillAmbientGradient(pt, r, g, 23)
				} else {
					pt.FillRadialGradient(r, g, 23)
				}
			})
		}, 516, 440)
		return bytes.Clone(v.Image().Pix)
	}
	for _, center := range []ui.Point{{}, {X: 0.08, Y: 0.06}, {X: 0.94, Y: 0.96}} {
		g := ui.RadialGradient{Center: center, Radius: 190, Stops: []ui.GradientStop{
			{At: 0, Color: s.RGBA(96, 178, 168, 0.73)},
			{At: 0.4, Color: s.RGBA(98, 125, 170, 0.28)},
			{At: 0.72, Color: s.RGBA(96, 178, 168, 0)},
		}}
		got, want := render(true, g), render(false, g)
		if !bytes.Equal(got, want) {
			t.Fatalf("cropping changed the gradient at center %+v", center)
		}
	}
}
