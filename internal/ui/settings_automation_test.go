package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestSettingsAutomationTechnicalDetailsDisclosureAndCopy(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.computer.loaded = true
	s.computer.state = domain.ComputerState{
		Config: domain.ComputerUseConfig{Enabled: true},
		Status: domain.ComputerDriverStatus{
			Installed:     true,
			Version:       "0.5.2",
			BinaryPath:    "/Users/test/.local/bin/cua-driver",
			AppBundlePath: "/Applications/CuaDriver.app",
			DaemonRunning: true,
			DaemonPID:     97046,
			PermissionState: domain.ComputerPermissionState{
				Required:                  true,
				Status:                    domain.PermGranted,
				Accessibility:             domain.PermGranted,
				ScreenRecording:           domain.PermGranted,
				ScreenRecordingCapturable: domain.PermGranted,
				Attribution:               "driver-daemon",
			},
		},
	}
	s.openSettings(7, "")

	tt := ui.NewTester(s.view, 1280, 900)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)

	// Closed initially: safeguard card sits directly below Technical details header.
	guardClosed, okGuard := tt.Find("内置安全防护")
	if !okGuard {
		t.Fatalf("missing safety guards section, texts=%v", tt.Texts())
	}
	closedY := guardClosed.Y

	// Click Technical details -> must smoothly animate open (not snap instantaneously in 1 frame).
	if err := tt.Click("技术详情"); err != nil {
		t.Fatalf("click Technical details: %v", err)
	}
	tt.Frame()
	if !tt.FrameRequested() {
		t.Fatal("expected Technical details disclosure animation to be active right after click")
	}
	// Advance a couple frames so inner height is measured and animated mid-flight (~80ms).
	for range 5 {
		tt.Frame()
	}
	guardMid, okMid := tt.Find("内置安全防护")
	if !okMid {
		t.Fatal("missing safety guards section mid-open")
	}
	midY := guardMid.Y

	// Settle completely.
	for range 25 {
		tt.Advance(16 * time.Millisecond)
	}
	guardOpen, okOpen := tt.Find("内置安全防护")
	if !okOpen {
		t.Fatal("missing safety guards section when open")
	}
	openY := guardOpen.Y

	if !(closedY < midY && midY < openY) {
		t.Fatalf("expected smooth animated expansion pushing lower card down (closedY=%.1f < midY=%.1f < openY=%.1f)", closedY, midY, openY)
	}
	if tt.FrameRequested() {
		t.Fatal("expected Technical details open animation to settle cleanly to 0 FPS")
	}

	// Removed row ("适用范围") must not appear anywhere in Technical details.
	if tt.HasText("适用范围") || tt.HasText("支持持续扩展") {
		t.Fatalf("expected removed '适用范围' row to be absent, texts=%v", tt.Texts())
	}
	if !tt.HasText("kephal_computer") || !tt.HasText("97046") {
		t.Fatalf("expected remaining Technical details fields to render, texts=%v", tt.Texts())
	}

	// Click again -> must smoothly animate closed back to closedY and settle to 0 FPS.
	if err := tt.Click("技术详情"); err != nil {
		t.Fatalf("click Technical details to close: %v", err)
	}
	tt.Frame()
	for range 5 {
		tt.Frame()
	}
	guardClosing, _ := tt.Find("内置安全防护")
	if !(closedY < guardClosing.Y && guardClosing.Y < openY) {
		t.Fatalf("expected smooth animated collapse (closedY=%.1f < closingY=%.1f < openY=%.1f)", closedY, guardClosing.Y, openY)
	}
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}
	guardFinal, _ := tt.Find("内置安全防护")
	if dy := guardFinal.Y - closedY; dy < -1.5 || dy > 1.5 {
		t.Fatalf("expected lower card to return cleanly to closedY=%.1f, got %.1f", closedY, guardFinal.Y)
	}
	if tt.FrameRequested() {
		t.Fatal("expected Technical details close animation to settle cleanly to 0 FPS")
	}
}

func TestSettingsAutomationAutoCheckUpdatesToggleAndBadge(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.computer.loaded = true
	s.computer.state = domain.ComputerState{
		Config: domain.ComputerUseConfig{Enabled: true},
		Status: domain.ComputerDriverStatus{
			Installed:     true,
			Version:       "0.73.3",
			DaemonRunning: true,
			PermissionState: domain.ComputerPermissionState{
				Required: true,
				Status:   domain.PermGranted,
			},
		},
		Update: domain.ComputerUpdateInfo{
			CurrentVersion:  "0.73.3",
			LatestVersion:   "0.73.4",
			UpdateAvailable: true,
		},
	}
	s.runtimeSettings.ComputerUse = s.computer.state.Config
	s.openSettings(7, "")

	tt := ui.NewTester(s.view, 1280, 900)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	// 1. Auto-check row renders, driver row surfaces discovered version, and nav badge shows v0.73.4.
	if !tt.HasText("自动检查驱动更新") {
		t.Fatalf("expected auto-check driver updates row in Automation settings, texts=%v", tt.Texts())
	}
	if !tt.HasText("v0.73.3 · 运行中 · 发现新版本 v0.73.4") {
		t.Fatalf("expected driver row description to display discovered update version, texts=%v", tt.Texts())
	}
	if !tt.HasText("更新至 v0.73.4") {
		t.Fatalf("expected update action button '更新至 v0.73.4', texts=%v", tt.Texts())
	}
	if got := s.computerNavBadge(); got != "v0.73.4" {
		t.Fatalf("expected Automation nav badge 'v0.73.4' when update available, got %q", got)
	}

	// 2. Clicking the auto-check toggle persists DisableAutoCheck=true (default is enabled).
	if !s.runtimeSettings.ComputerUse.IsAutoCheckEnabled() {
		t.Fatal("expected driver auto-check enabled by default")
	}
	if err := tt.Click("自动检查驱动更新"); err != nil {
		t.Fatalf("click auto-check driver updates switch: %v", err)
	}
	tt.Frame()
	if s.runtimeSettings.ComputerUse.IsAutoCheckEnabled() || !s.computer.state.Config.DisableAutoCheck {
		t.Fatalf("expected auto-check disabled after toggle click, runtime=%+v state=%+v",
			s.runtimeSettings.ComputerUse, s.computer.state.Config)
	}

	// 3. Toggling back ON re-enables auto-check cleanly.
	if err := tt.Click("自动检查驱动更新"); err != nil {
		t.Fatalf("re-click auto-check driver updates switch: %v", err)
	}
	tt.Frame()
	if !s.runtimeSettings.ComputerUse.IsAutoCheckEnabled() || s.computer.state.Config.DisableAutoCheck {
		t.Fatalf("expected auto-check re-enabled after second click, runtime=%+v state=%+v",
			s.runtimeSettings.ComputerUse, s.computer.state.Config)
	}
}
