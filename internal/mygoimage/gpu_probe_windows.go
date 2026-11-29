//go:build windows

package vorteximage

import (
	"time"

	"github.com/egoist/mygo/internal/gpu/d3d11"
	"github.com/egoist/mygo/internal/scene"
)

type d3d11GPUTimer struct {
	off      *d3d11.Offscreen
	name     string
	software bool
}

func newGPUTimer(w, h int) (gpuTimer, error) {
	off, err := d3d11.NewOffscreen(w, h)
	if err != nil {
		return nil, err
	}
	var name string
	var sw bool
	if fr, err := d3d11.NewFrames(16, 16); err == nil {
		name = fr.Name()
		sw = fr.Software()
		fr.Release()
	}
	return &d3d11GPUTimer{
		off:      off,
		name:     name,
		software: sw,
	}, nil
}

func (g *d3d11GPUTimer) Render(s *scene.Scene) (time.Duration, error) {
	return g.off.Render(s)
}

func (g *d3d11GPUTimer) AdapterName() string { return g.name }
func (g *d3d11GPUTimer) Software() bool      { return g.software }

func (g *d3d11GPUTimer) Release() {
	if g.off != nil {
		g.off.Release()
		g.off = nil
	}
}
