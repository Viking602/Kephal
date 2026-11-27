package ui

import (
	"math"
	"testing"

	"github.com/egoist/mygo/ui"
)

func TestComposerMarqueeGeometryAndStops(t *testing.T) {
	// Verify perimeter angle increases strictly monotonically across a full clockwise lap
	// on a wide 720x110 composer card and hits exact cardinal directions.
	const w, h float32 = 720, 110
	if got := composerPerimeterAngle(w, h, 0); math.Abs(float64(got)) > 0.01 {
		t.Fatalf("frac=0 angle=%v, want 0", got)
	}
	if got := composerPerimeterAngle(w, h, 0.5); math.Abs(float64(got-180)) > 0.01 {
		t.Fatalf("frac=0.5 angle=%v, want 180", got)
	}

	prev := float32(-1)
	for i := 0; i < 200; i++ {
		f := float32(i) / 200
		ang := composerPerimeterAngle(w, h, f)
		if ang < 0 || ang >= 360 {
			t.Fatalf("angle out of range [0,360): frac=%v ang=%v", f, ang)
		}
		if prev >= 0 && ang <= prev {
			t.Fatalf("perimeter angle not strictly monotonic at frac=%v: prev=%v cur=%v", f, prev, ang)
		}
		prev = ang
	}

	// Verify gradient stops stay strictly ordered [0, 1] at every phase across all themes.
	for _, pal := range []palette{
		resolvePalette("spring-missive", false, ui.Preferences{}),
		resolvePalette("spring-missive", true, ui.Preferences{}),
		resolvePalette("nebula", false, ui.Preferences{}),
		resolvePalette("nebula", true, ui.Preferences{}),
	} {
		mc := composerMarqueePalette(pal)
		for i := 0; i < 36; i++ {
			phase := float32(i) / 36
			g := composerMarqueeGradient(w, h, phase, 1, mc, 0.95, 1)
			if len(g.Stops) < 6 {
				t.Fatalf("expected dual-beam stops, got %d", len(g.Stops))
			}
			for j := 1; j < len(g.Stops); j++ {
				if g.Stops[j].At < g.Stops[j-1].At {
					t.Fatalf("phase=%.3f unsorted stops at idx %d: %.4f < %.4f", phase, j, g.Stops[j].At, g.Stops[j-1].At)
				}
			}
			if g.Stops[0].At != 0 || g.Stops[len(g.Stops)-1].At != 1 {
				t.Fatalf("phase=%.3f stops must start at 0 and end at 1, got %v..%v", phase, g.Stops[0].At, g.Stops[len(g.Stops)-1].At)
			}
		}
	}
}

func TestComposerActivationMarqueeRunsOnceThenSettlesSteady(t *testing.T) {
	// 1. Mid-activation sweep: marquee is vividly active and advances monotonically.
	p1, m1, s1 := composerActivationMarqueeState(true, 1.0, 0.25)
	p2, m2, s2 := composerActivationMarqueeState(true, 1.0, 0.55)
	if m1 < 0.99 || m2 < 0.99 {
		t.Fatalf("expected full marquee intensity during mid-sweep, got m1=%v m2=%v", m1, m2)
	}
	if p2 <= p1 {
		t.Fatalf("expected marquee phase to advance during sweep: p1=%v p2=%v", p1, p2)
	}
	if s2 <= s1 {
		t.Fatalf("expected steady focus ring to ramp up underneath: s1=%v s2=%v", s1, s2)
	}

	// 2. Tail dissolve: marquee smoothly fades down while steady glow reaches full brightness.
	_, mDissolve, sDissolve := composerActivationMarqueeState(true, 1.0, 0.90)
	if mDissolve <= 0 || mDissolve >= 0.8 {
		t.Fatalf("expected marquee to dissolve near end of sweep, got %v", mDissolve)
	}
	if sDissolve < 0.99 {
		t.Fatalf("expected steady ring already at full brightness before marquee finishes, got %v", sDissolve)
	}

	// 3. Settled focused state: marquee is completely off (0 idle frames), steady ring stays lit.
	_, mSettled, sSettled := composerActivationMarqueeState(true, 1.0, 1.0)
	if mSettled != 0 || sSettled != 1.0 {
		t.Fatalf("expected settled state marquee=0 steady=1, got marquee=%v steady=%v", mSettled, sSettled)
	}

	// 4. Blur fade-out: never plays reverse marquee; fades only steady ring with focusT.
	_, mBlur, sBlur := composerActivationMarqueeState(false, 0.5, 0.4)
	if mBlur != 0 || sBlur != 0.5 {
		t.Fatalf("expected blur fade marquee=0 steady=0.5, got marquee=%v steady=%v", mBlur, sBlur)
	}
}
