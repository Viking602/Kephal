//go:build !windows && !darwin

package vorteximage

func newGPUTimer(w, h int) (gpuTimer, error) {
	return nil, nil
}
