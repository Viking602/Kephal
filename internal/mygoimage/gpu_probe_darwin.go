//go:build darwin

package vorteximage

import (
	"time"

	"github.com/egoist/mygo/internal/gpu/metal"
	"github.com/egoist/mygo/internal/scene"
)

type metalGPUTimer struct {
	off  *metal.Offscreen
	name string
}

func newGPUTimer(w, h int) (gpuTimer, error) {
	off, err := metal.NewOffscreen(w, h)
	if err != nil {
		return nil, err
	}
	var name string
	if fr, err := metal.NewFrames(); err == nil {
		name = fr.Name()
		fr.Release()
	}
	return &metalGPUTimer{
		off:  off,
		name: name,
	}, nil
}

func (g *metalGPUTimer) Render(s *scene.Scene) (time.Duration, error) {
	return g.off.Render(s)
}

func (g *metalGPUTimer) Encoded() time.Duration { return g.off.Encoded() }

func (g *metalGPUTimer) AdapterName() string { return g.name }
func (g *metalGPUTimer) Software() bool      { return false }

func (g *metalGPUTimer) Release() {
	if g.off != nil {
		g.off.Release()
		g.off = nil
	}
}
