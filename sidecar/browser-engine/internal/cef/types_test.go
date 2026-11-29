package cef

import (
	"testing"
	"unsafe"
)

func TestWheelInputEventABI(t *testing.T) {
	if unsafe.Sizeof(uintptr(0)) != 8 {
		t.Skip("ABI offset assertions are for 64-bit CEF 158")
	}
	var ev WheelInputEvent
	if got := unsafe.Sizeof(ev); got != 80 {
		t.Fatalf("WheelInputEvent size = %d, want 80 (cef_wheel_input_event_t)", got)
	}
	checks := []struct {
		name string
		got  uintptr
		want uintptr
	}{
		{"Size", unsafe.Offsetof(ev.Size), 0},
		{"Modifiers", unsafe.Offsetof(ev.Modifiers), 8},
		{"Timestamp", unsafe.Offsetof(ev.Timestamp), 16},
		{"X", unsafe.Offsetof(ev.X), 24},
		{"Y", unsafe.Offsetof(ev.Y), 28},
		{"ScreenX", unsafe.Offsetof(ev.ScreenX), 32},
		{"ScreenY", unsafe.Offsetof(ev.ScreenY), 36},
		{"DeltaX", unsafe.Offsetof(ev.DeltaX), 40},
		{"DeltaY", unsafe.Offsetof(ev.DeltaY), 44},
		{"WheelTicksX", unsafe.Offsetof(ev.WheelTicksX), 48},
		{"WheelTicksY", unsafe.Offsetof(ev.WheelTicksY), 52},
		{"DeltaUnits", unsafe.Offsetof(ev.DeltaUnits), 56},
		{"Phase", unsafe.Offsetof(ev.Phase), 60},
		{"MomentumPhase", unsafe.Offsetof(ev.MomentumPhase), 64},
		{"RailsMode", unsafe.Offsetof(ev.RailsMode), 68},
		{"AccelerationRatioX", unsafe.Offsetof(ev.AccelerationRatioX), 72},
		{"AccelerationRatioY", unsafe.Offsetof(ev.AccelerationRatioY), 76},
	}
	for _, c := range checks {
		if c.got != c.want {
			t.Errorf("WheelInputEvent.%s offset = %d, want %d", c.name, c.got, c.want)
		}
	}
}

func TestCompositionUnderlineABI(t *testing.T) {
	if unsafe.Sizeof(uintptr(0)) != 8 {
		t.Skip("ABI offset assertions are for 64-bit CEF 158")
	}
	var u CompositionUnderline
	if got := unsafe.Sizeof(u); got != 32 {
		t.Fatalf("CompositionUnderline size = %d, want 32 (cef_composition_underline_t)", got)
	}
	checks := []struct {
		name string
		got  uintptr
		want uintptr
	}{
		{"Size", unsafe.Offsetof(u.Size), 0},
		{"Range", unsafe.Offsetof(u.Range), 8},
		{"Color", unsafe.Offsetof(u.Color), 16},
		{"BackgroundColor", unsafe.Offsetof(u.BackgroundColor), 20},
		{"Thick", unsafe.Offsetof(u.Thick), 24},
		{"Style", unsafe.Offsetof(u.Style), 28},
	}
	for _, c := range checks {
		if c.got != c.want {
			t.Errorf("CompositionUnderline.%s offset = %d, want %d", c.name, c.got, c.want)
		}
	}
}
