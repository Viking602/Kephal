//go:build !windows && !darwin

package kephalimage

func newGPUTimer(w, h int) (gpuTimer, error) {
	return nil, nil
}
