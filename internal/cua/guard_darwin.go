//go:build darwin

package cua

import (
	"context"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/ebitengine/purego"
)

var (
	darwinGuardOnce        sync.Once
	cgSecondsSinceEvent    func(sourceStateID int32, eventType uint32) float64
	carbonSecureInputCheck func() bool
)

func initDarwinGuardSymbols() {
	darwinGuardOnce.Do(func() {
		if cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL); err == nil {
			purego.RegisterLibFunc(&cgSecondsSinceEvent, cg, "CGEventSourceSecondsSinceLastEventType")
		}
		if carbon, err := purego.Dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", purego.RTLD_LAZY|purego.RTLD_GLOBAL); err == nil {
			purego.RegisterLibFunc(&carbonSecureInputCheck, carbon, "IsSecureEventInputEnabled")
		}
	})
}

// QueryDesktopState inspects macOS idle time, secure event input state, and screen lock status.
func QueryDesktopState(ctx context.Context) DesktopState {
	initDarwinGuardSymbols()
	var st DesktopState

	// 1. HID system idle seconds (kCGEventSourceStateHIDSystemState = 1, kCGAnyInputEventType = ^uint32(0))
	if cgSecondsSinceEvent != nil {
		sec := cgSecondsSinceEvent(1, ^uint32(0))
		if sec >= 0 && sec < 1e9 {
			st.IdleSeconds = sec
			st.IdleKnown = true
		}
	}

	// 2. Carbon IsSecureEventInputEnabled() — detects password fields / secure input mode
	if carbonSecureInputCheck != nil {
		st.SecureInputEnabled = carbonSecureInputCheck()
	}

	// 3. Screen lock check via ioreg (fast ~15ms, no CF bridging needed)
	st.ScreenLocked = isDarwinScreenLocked(ctx)
	return st
}

func isDarwinScreenLocked(ctx context.Context) bool {
	cctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(cctx, "/usr/sbin/ioreg", "-n", "Root", "-d1")
	cmd.WaitDelay = 2 * time.Second
	out, err := cmd.Output()
	if err != nil {
		return false
	}
	s := string(out)
	return strings.Contains(s, `"CGSSessionScreenIsLocked"=Yes`) ||
		strings.Contains(s, `"CGSSessionScreenIsLocked" = Yes`) ||
		strings.Contains(s, `"CGSSessionScreenIsLocked"=true`)
}
