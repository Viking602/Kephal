//go:build !windows

package vorteximage

// macOS (CADisplayLink + Metal) and Linux (GTK frame clock + OpenGL) already
// pace frames natively at the display refresh rate without DWM heuristics.
func configurePlatformPacing(float64) {}
