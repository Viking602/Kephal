package ui

import (
	"testing"
	"time"
)

func TestLiveShimmerNeverDropsBelowLegibleFloor(t *testing.T) {
	for i := 0; i <= 240; i++ {
		phase := float32(i) / 240
		g := liveShimmerMask(phase, 1)
		if len(g.Stops) > 32 {
			t.Fatalf("mask has %d stops; the renderer takes at most 32", len(g.Stops))
		}
		for _, st := range g.Stops {
			a := float32(st.Color.A) / 255
			if a < liveShimmerFloor-0.01 {
				t.Fatalf("phase %.3f: alpha %.3f at %.2f dips below floor %.2f", phase, a, st.At, liveShimmerFloor)
			}
		}
	}
}

func TestLiveShimmerSettledIsSolid(t *testing.T) {
	g := liveShimmerMask(0.3, 0)
	for _, st := range g.Stops {
		if st.Color.A != 255 {
			t.Fatalf("amount 0 must be fully opaque, got alpha %d at %.2f", st.Color.A, st.At)
		}
	}
}

func TestLiveShimmerBandCrossesThenRests(t *testing.T) {
	if c := liveShimmerCenter(0); c > 0 {
		t.Fatalf("sweep should start left of the text, got centre %.2f", c)
	}
	if c := liveShimmerCenter(liveShimmerSweep * 0.999); c < 1 {
		t.Fatalf("sweep should end right of the text, got centre %.2f", c)
	}
	rest := liveShimmerCenter((1 + liveShimmerSweep) / 2)
	for x := float32(0); x <= 1; x += 0.125 {
		if a := liveShimmerAlpha(x, rest, 1); a != liveShimmerFloor {
			t.Fatalf("resting band should leave the text at the floor, got %.3f at x=%.2f", a, x)
		}
	}
	// Monotonic: the band never jumps backwards during a sweep.
	prev := liveShimmerCenter(0)
	for i := 1; i < 100; i++ {
		c := liveShimmerCenter(liveShimmerSweep * float32(i) / 100)
		if c < prev {
			t.Fatalf("band moved backwards at step %d", i)
		}
		prev = c
	}
}

func TestLiveShimmerPhaseIsSharedAcrossLabels(t *testing.T) {
	now := time.Date(2026, 11, 23, 22, 0, 0, 0, time.UTC)
	a := liveShimmerPhaseAt(now)
	b := liveShimmerPhaseAt(now.Add(liveShimmerPeriod))
	if a != b {
		t.Fatalf("phase must repeat every period: %.4f vs %.4f", a, b)
	}
	if p := liveShimmerPhaseAt(now.Add(liveShimmerPeriod / 2)); p < 0 || p >= 1 {
		t.Fatalf("phase out of range: %.4f", p)
	}
}

func TestRedundantInterruptNote(t *testing.T) {
	for _, s := range []string{"已中断当前回合", "已中断", "Codex confirmed interruption", "Interrupted"} {
		if !isRedundantInterruptNote(s, "已中断") {
			t.Fatalf("%q should be treated as a repeat of the lead label", s)
		}
	}
	if isRedundantInterruptNote("网络连接断开，请重试", "已中断") {
		t.Fatal("a genuinely different reason must stay visible")
	}
}
