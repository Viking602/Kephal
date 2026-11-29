//go:build !windows

package platform

import (
	"os"
	"os/exec"
	"runtime"
)

func InitProcess() func() {
	return func() {}
}

func DisplayRefreshRate() int32 {
	return 60
}

func WheelDelta(dx, dy float32) (float32, float32) {
	return dx, dy
}

func WheelTicks(dx, dy float32) (float32, float32) {
	// Match MyGo's discrete wheel step: 40 DIPs/line on macOS (surface.go),
	// 50 DIPs/notch on Linux GTK (surface.go).
	perTick := float32(50.0)
	if runtime.GOOS == "darwin" {
		perTick = 40.0
	}
	return dx / perTick, dy / perTick
}

func EnsurePrivateDir(dir string) {
	_ = os.Chmod(dir, 0o700)
}

func BindChildProcessTree(_ int) func() {
	return func() {}
}

func HideCmd(_ *exec.Cmd) {}
