//go:build windows

package vorteximage

import "testing"

func TestShouldUseUncappedPacing(t *testing.T) {
	cases := []struct {
		name      string
		surfaceHz float64
		dwmHz     float64
		want      bool
	}{
		{"60Hz matched", 60, 60, false},
		{"120Hz matched", 120, 120, false},
		{"144Hz matched", 144, 144, false},
		{"240Hz matched", 240, 240, false},
		{"500Hz matched", 500, 500, false},
		{"240Hz fractional DWM match", 240, 239.76, false},
		{"mixed 240Hz monitor with 60Hz DWM", 240, 60, true},
		{"mixed 144Hz monitor with 60Hz DWM", 144, 60, true},
		{"unknown DWM stays paced", 240, 0, false},
	}
	for _, tc := range cases {
		if got := shouldUseUncappedPacing(tc.surfaceHz, tc.dwmHz); got != tc.want {
			t.Errorf("%s: shouldUseUncappedPacing(%.2f, %.2f) = %v, want %v", tc.name, tc.surfaceHz, tc.dwmHz, got, tc.want)
		}
	}
}

func TestDWMCompositionRefreshRateNoPanic(t *testing.T) {
	if hz := dwmCompositionRefreshRate(); hz < 0 {
		t.Fatalf("negative DWM refresh rate: %v", hz)
	}
}
