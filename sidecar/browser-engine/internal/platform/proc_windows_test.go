//go:build windows

package platform

import (
	"math"
	"testing"
	"unsafe"
)

func TestWindowsStructSizesAndRefreshRate(t *testing.T) {
	if got := unsafe.Sizeof(devModeW{}); got != 220 {
		t.Fatalf("expected DEVMODEW size 220, got %d", got)
	}
	if got := unsafe.Sizeof(processPowerThrottlingState{}); got != 12 {
		t.Fatalf("expected PROCESS_POWER_THROTTLING_STATE size 12, got %d", got)
	}
	if hz := DisplayRefreshRate(); hz < 60 || hz > 250 {
		t.Fatalf("unexpected DisplayRefreshRate: %d", hz)
	}
	for in, want := range map[int32]int32{60: 60, 144: 144, 240: 240, 360: 180, 480: 240, 500: 250} {
		if got := targetRefreshRate(in); got != want {
			t.Errorf("targetRefreshRate(%d) = %d, want %d", in, got, want)
		}
	}
}

func TestWheelDeltaAndTicksExactNotch(t *testing.T) {
	lines, chars := readWheelConfig()
	oneNotchY := lines * mygoWindowsWheelLineDIPs
	oneNotchX := chars * mygoWindowsWheelLineDIPs
	dx, dy := WheelDelta(oneNotchX, -oneNotchY)
	if math.Abs(float64(dx-120)) > 0.01 || math.Abs(float64(dy+120)) > 0.01 {
		t.Fatalf("expected exact +-120 WHEEL_DELTA, got dx=%v dy=%v", dx, dy)
	}
	tx, ty := WheelTicks(oneNotchX, -oneNotchY)
	if math.Abs(float64(tx-1)) > 0.001 || math.Abs(float64(ty+1)) > 0.001 {
		t.Fatalf("expected exact +-1.0 wheel ticks, got tx=%v ty=%v", tx, ty)
	}
}
