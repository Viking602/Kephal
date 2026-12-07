package kephalimage

import (
	"fmt"
	"image"
	"math"
	"time"

	"github.com/egoist/mygo/internal/gpu"
	"github.com/egoist/mygo/internal/scene"
	"github.com/egoist/mygo/ui"
)

// BackdropEffectInfo describes a single backdrop-reading OpEffect (e.g.
// glass.Blur / glass.Glass) emitted in a frame's main scene.
type BackdropEffectInfo struct {
	EffectName    string
	Rect          image.Rectangle
	Area          image.Rectangle
	Blur          float32
	Down          int
	Sigma         float32
	Radius        int
	TapsPerPx     int
	SampledPixels int64
	TotalTaps     int64
	InDamage      bool
}

// FrameGPUReport summarizes both scene-level damage/backdrop analysis and
// (when available on Windows) real D3D11 hardware GPU frame timing.
type FrameGPUReport struct {
	AdapterName         string
	Software            bool
	HasGPUTiming        bool
	GPUWhole            time.Duration
	CPUEncode           time.Duration
	GPUNoBackdrops      time.Duration
	GPUPartialEst       time.Duration
	Width, Height       int
	OpCount             int
	ShadowCount         int
	MaskedClipCount     int
	RawDamagePct        float64
	FinalDamagePct      float64
	PartialRedraw       bool
	DamageRects         []image.Rectangle
	BackdropCount       int
	ActiveBackdropCount int
	BackdropTapsTotal   int64
	BackdropTapsActive  int64
	Backdrops           []BackdropEffectInfo
	CanvasCount         int
	CanvasRedraws       int
	CanvasIDs           []uint64
	RedrawnCanvasIDs    []uint64
}

// GPUProbeOptions configures a headless GPU & scene-damage probe.
type GPUProbeOptions struct {
	Width       int
	Height      int
	Scale       float32
	FrameRate   float64
	Dark        bool
	Preferences ui.Preferences
	EnableGPU   bool
}

// GPUProbe renders ui.Recorder frames, analyzes scene.Differ + gpu.Part
// partial redraw and backdrop blur workloads, and optionally times every frame
// on the hardware GPU (D3D11 on Windows).
type GPUProbe struct {
	rec         *ui.Recorder
	diff        scene.Differ
	part        gpu.Part
	canvasVer   map[uint64]uint64
	hasPrev     bool
	width       int
	height      int
	adapterName string
	software    bool
	gpu         gpuTimer
}

type gpuTimer interface {
	Render(s *scene.Scene) (time.Duration, error)
	AdapterName() string
	Software() bool
	Release()
}

// NewGPUProbe constructs a GPUProbe for view.
func NewGPUProbe(view func(), opts GPUProbeOptions) (*GPUProbe, error) {
	if opts.Width <= 0 {
		opts.Width = 1280
	}
	if opts.Height <= 0 {
		opts.Height = 800
	}
	if opts.Scale <= 0 {
		opts.Scale = 1
	}
	if opts.FrameRate <= 0 {
		opts.FrameRate = 60
	}
	rec := ui.NewRecorder(view, ui.RecorderOptions{
		Width:       opts.Width,
		Height:      opts.Height,
		Scale:       opts.Scale,
		FrameRate:   opts.FrameRate,
		Dark:        opts.Dark,
		Preferences: opts.Preferences,
	})
	p := &GPUProbe{
		rec:       rec,
		canvasVer: make(map[uint64]uint64),
		width:     opts.Width,
		height:    opts.Height,
	}
	if opts.EnableGPU {
		g, err := newGPUTimer(opts.Width, opts.Height)
		if err != nil {
			rec.Close()
			return nil, err
		}
		if g != nil {
			p.gpu = g
			p.adapterName = g.AdapterName()
			p.software = g.Software()
		}
	}
	return p, nil
}

// Close releases recorder and GPU resources.
func (p *GPUProbe) Close() {
	if p == nil {
		return
	}
	if p.gpu != nil {
		p.gpu.Release()
		p.gpu = nil
	}
	if p.rec != nil {
		p.rec.Close()
		p.rec = nil
	}
}

// Do runs fn on the probe's reactive graph outside a frame.
func (p *GPUProbe) Do(fn func()) {
	if p != nil && p.rec != nil && fn != nil {
		p.rec.Do(fn)
	}
}

// Step builds the frame at time at, runs Differ + Part damage analysis, inspects
// all backdrop effects and cached canvases, and times the frame on GPU when enabled.
func (p *GPUProbe) Step(at time.Duration, fn ...func()) (FrameGPUReport, error) {
	var before func()
	if len(fn) > 0 {
		before = fn[0]
	}
	s := p.rec.Frame(at, before)
	rep := FrameGPUReport{
		AdapterName: p.adapterName,
		Software:    p.software,
		Width:       s.Width,
		Height:      s.Height,
		OpCount:     len(s.Ops),
	}

	frameRect := image.Rect(0, 0, s.Width, s.Height)
	totalPixels := float64(max(1, s.Width*s.Height))

	// Track cached canvas versions to prove whether .Cache() layers stay warm.
	s.EachCanvas(func(img *scene.Image) {
		if img == nil {
			return
		}
		rep.CanvasCount++
		id := img.ID()
		ver := img.Version()
		rep.CanvasIDs = append(rep.CanvasIDs, id)
		if prev, ok := p.canvasVer[id]; !ok || prev != ver {
			rep.CanvasRedraws++
			rep.RedrawnCanvasIDs = append(rep.RedrawnCanvasIDs, id)
			p.canvasVer[id] = ver
		}
	})

	// Run exact same scene.Differ + AddBackdrops + gpu.Part.Set as d3d11.Renderer.
	rawDamage, known := p.diff.Diff(s)
	known = known && p.hasPrev
	if known {
		rawArea := rectSlicePixels(rawDamage, frameRect)
		rep.RawDamagePct = float64(rawArea) * 100.0 / totalPixels
		if p.part.Set(rawDamage, s.Width, s.Height, func(d []image.Rectangle) []image.Rectangle {
			return p.diff.AddBackdrops(s, d)
		}) {
			rep.PartialRedraw = true
			finalArea := 0
			for _, sc := range p.part.Rects {
				r := image.Rect(int(sc.Left), int(sc.Top), int(sc.Right), int(sc.Bottom)).Intersect(frameRect)
				if !r.Empty() {
					rep.DamageRects = append(rep.DamageRects, r)
					finalArea += r.Dx() * r.Dy()
				}
			}
			rep.FinalDamagePct = float64(finalArea) * 100.0 / totalPixels
		} else {
			rep.PartialRedraw = false
			// Still record what AddBackdrops expanded to before >=50% fallback.
			finalArea := 0
			for _, sc := range p.part.Rects {
				r := image.Rect(int(sc.Left), int(sc.Top), int(sc.Right), int(sc.Bottom)).Intersect(frameRect)
				if !r.Empty() {
					rep.DamageRects = append(rep.DamageRects, r)
					finalArea += r.Dx() * r.Dy()
				}
			}
			rep.FinalDamagePct = float64(finalArea) * 100.0 / totalPixels
		}
	} else {
		rep.RawDamagePct = 100
		rep.FinalDamagePct = 100
		rep.PartialRedraw = false
		rep.DamageRects = []image.Rectangle{frameRect}
	}

	bounds := p.diff.Bounds()
	for i := range s.Ops {
		op := &s.Ops[i]
		if op.Kind == scene.OpPushClip {
			if cs := scene.ClipShapeOf(op, s.Stops); cs.Masks() {
				rep.MaskedClipCount++
			}
			continue
		}
		if op.Kind == scene.OpShadow {
			rep.ShadowCount++
			continue
		}
		if op.Kind != scene.OpEffect || int(op.Start) >= len(s.Effects) {
			continue
		}
		fx := &s.Effects[op.Start]
		if fx.Effect == nil || !fx.Effect.Backdrop {
			continue
		}
		var clipped image.Rectangle
		if i < len(bounds) {
			clipped = bounds[i]
		}
		if clipped.Empty() {
			continue
		}
		bd := s.BackdropOf(op.Transform.Bounds(op.Rect), fx.Blur, s.Width, s.Height)
		tapsPerPx := 1
		if bd.Radius > 0 {
			// Separable horizontal + vertical Gaussian blur pass.
			tapsPerPx = 2 * (2*bd.Radius + 1)
		}
		down := max(1, bd.Down)
		sw := int64(math.Ceil(float64(bd.Area.Dx()) / float64(down)))
		sh := int64(math.Ceil(float64(bd.Area.Dy()) / float64(down)))
		sampledPx := sw * sh
		totalTaps := sampledPx * int64(tapsPerPx)

		inDamage := !rep.PartialRedraw
		if rep.PartialRedraw {
			need := bd.Area.Union(clipped)
			for _, dr := range rep.DamageRects {
				if dr.Overlaps(need) {
					inDamage = true
					break
				}
			}
		}

		info := BackdropEffectInfo{
			EffectName:    fx.Effect.Name,
			Rect:          clipped,
			Area:          bd.Area,
			Blur:          fx.Blur,
			Down:          down,
			Sigma:         bd.Sigma,
			Radius:        bd.Radius,
			TapsPerPx:     tapsPerPx,
			SampledPixels: sampledPx,
			TotalTaps:     totalTaps,
			InDamage:      inDamage,
		}
		rep.Backdrops = append(rep.Backdrops, info)
		rep.BackdropCount++
		rep.BackdropTapsTotal += totalTaps
		if inDamage {
			rep.ActiveBackdropCount++
			rep.BackdropTapsActive += totalTaps
		}
	}

	p.diff.Remember(s)
	p.hasPrev = true

	if p.gpu != nil {
		d, err := p.gpu.Render(s)
		if err != nil {
			return rep, err
		}
		rep.HasGPUTiming = true
		rep.GPUWhole = d
		if enc, ok := p.gpu.(interface{ Encoded() time.Duration }); ok {
			rep.CPUEncode = enc.Encoded()
		}

		// Measure scene without backdrop OpEffects to isolate exact backdrop GPU cost.
		noBD := cloneSceneWithoutBackdrops(s)
		if dNoBD, err := p.gpu.Render(noBD); err == nil {
			rep.GPUNoBackdrops = dNoBD
		}

		// Estimate real partial-redraw GPU cost when PartialRedraw is active by
		// clipping all ops to the exact damage bounding box (same scissor culling
		// d3d11.drawBuilt performs for part.Rects).
		if rep.PartialRedraw && len(rep.DamageRects) > 0 {
			var u image.Rectangle
			for _, dr := range rep.DamageRects {
				u = u.Union(dr)
			}
			clipped := cloneSceneClipped(s, u)
			if dPart, err := p.gpu.Render(clipped); err == nil {
				rep.GPUPartialEst = dPart
			}
		} else {
			rep.GPUPartialEst = d
		}
	}

	return rep, nil
}

// OpKindTiming reports hardware GPU timing breakdown by scene operation kind.
type OpKindTiming struct {
	EmptyGPU      time.Duration
	FullGPU       time.Duration
	NoEffectsGPU  time.Duration
	NoShadowsGPU  time.Duration
	NoImagesGPU   time.Duration
	NoGradientsGPU time.Duration
	NoFillsGPU    time.Duration
	NoGlyphsGPU   time.Duration
	TopOps        []string
}

// DiagnoseFrame profiles the last built frame on the hardware GPU by isolating
// each operation category (effects, shadows, images, gradients, fills, glyphs)
// and returning the largest pixel-area operations.
func (p *GPUProbe) DiagnoseFrame(at time.Duration) (OpKindTiming, error) {
	s := p.rec.Frame(at, nil)
	var out OpKindTiming
	if p.gpu == nil {
		return out, nil
	}
	// Warm clock briefly, then average 10 runs of each variant so RTX boost clock stays constant!
	avg := func(sc *scene.Scene) (time.Duration, error) {
		// 2 warmup + 10 timed
		for range 2 {
			if _, err := p.gpu.Render(sc); err != nil {
				return 0, err
			}
		}
		var sum time.Duration
		const n = 10
		for range n {
			d, err := p.gpu.Render(sc)
			if err != nil {
				return 0, err
			}
			sum += d
		}
		return sum / n, nil
	}
	filter := func(drop func(op *scene.Op) bool) *scene.Scene {
		cp := *s
		ops := make([]scene.Op, 0, len(s.Ops))
		for i := range s.Ops {
			op := s.Ops[i]
			if drop(&op) {
				continue
			}
			ops = append(ops, op)
		}
		cp.Ops = ops
		return &cp
	}

	empty := *s
	empty.Ops = nil
	var err error
	if out.EmptyGPU, err = avg(&empty); err != nil {
		return out, err
	}
	if out.FullGPU, err = avg(s); err != nil {
		return out, err
	}
	if out.NoEffectsGPU, err = avg(filter(func(op *scene.Op) bool { return op.Kind == scene.OpEffect })); err != nil {
		return out, err
	}
	if out.NoShadowsGPU, err = avg(filter(func(op *scene.Op) bool { return op.Kind == scene.OpShadow })); err != nil {
		return out, err
	}
	if out.NoImagesGPU, err = avg(filter(func(op *scene.Op) bool { return op.Kind == scene.OpImage })); err != nil {
		return out, err
	}
	if out.NoGradientsGPU, err = avg(filter(func(op *scene.Op) bool { return op.Kind == scene.OpFill && op.Paint != scene.PaintSolid })); err != nil {
		return out, err
	}
	if out.NoFillsGPU, err = avg(filter(func(op *scene.Op) bool { return op.Kind == scene.OpFill })); err != nil {
		return out, err
	}
	if out.NoGlyphsGPU, err = avg(filter(func(op *scene.Op) bool { return op.Kind == scene.OpGlyphs })); err != nil {
		return out, err
	}

	type opEntry struct {
		area int64
		desc string
	}
	var entries []opEntry
	for i := range s.Ops {
		op := &s.Ops[i]
		if op.Kind == scene.OpPushClip || op.Kind == scene.OpPopClip {
			continue
		}
		b := op.Transform.Bounds(op.Rect)
		area := int64(b.W) * int64(b.H)
		if area < 50000 {
			continue
		}
		kindName := opKindString(op.Kind)
		extra := ""
		switch op.Kind {
		case scene.OpFill:
			extra = fmt.Sprintf("paint=%d rgba=(%d,%d,%d,%d)", op.Paint, op.Color.R, op.Color.G, op.Color.B, op.Color.A)
		case scene.OpShadow:
			extra = fmt.Sprintf("blur=%.1f rgba=(%d,%d,%d,%d) cast=%.0fx%.0f", op.Blur, op.Color.R, op.Color.G, op.Color.B, op.Color.A, op.Cast.W, op.Cast.H)
		case scene.OpImage:
			if op.Image != nil {
				extra = fmt.Sprintf("img=%dx%d id=%d", op.Image.W, op.Image.H, op.Image.ID())
			}
		case scene.OpEffect:
			if int(op.Start) < len(s.Effects) && s.Effects[op.Start].Effect != nil {
				fx := &s.Effects[op.Start]
				extra = fmt.Sprintf("fx=%s blur=%.2f bd=%v", fx.Effect.Name, fx.Blur, fx.Effect.Backdrop)
			}
		}
		entries = append(entries, opEntry{
			area: area,
			desc: fmt.Sprintf("%-8s %4.0fx%-4.0f@(%4.0f,%4.0f) area=%.2fMP %s",
				kindName, b.W, b.H, b.X, b.Y, float64(area)/1e6, extra),
		})
	}
	// Simple insertion sort descending by area.
	for i := 1; i < len(entries); i++ {
		for j := i; j > 0 && entries[j].area > entries[j-1].area; j-- {
			entries[j], entries[j-1] = entries[j-1], entries[j]
		}
	}
	limit := min(20, len(entries))
	for i := 0; i < limit; i++ {
		out.TopOps = append(out.TopOps, entries[i].desc)
	}
	return out, nil
}

func opKindString(k scene.Kind) string {
	switch k {
	case scene.OpFill:
		return "Fill"
	case scene.OpShadow:
		return "Shadow"
	case scene.OpGlyphs:
		return "Glyphs"
	case scene.OpImage:
		return "Image"
	case scene.OpEffect:
		return "Effect"
	case scene.OpHole:
		return "Hole"
	default:
		return fmt.Sprintf("Op(%d)", k)
	}
}

func cloneSceneWithoutBackdrops(s *scene.Scene) *scene.Scene {
	cp := *s
	ops := make([]scene.Op, 0, len(s.Ops))
	for _, op := range s.Ops {
		if op.Kind == scene.OpEffect && int(op.Start) < len(s.Effects) {
			fx := &s.Effects[op.Start]
			if fx.Effect != nil && fx.Effect.Backdrop {
				continue
			}
		}
		ops = append(ops, op)
	}
	cp.Ops = ops
	return &cp
}

func cloneSceneClipped(s *scene.Scene, clip image.Rectangle) *scene.Scene {
	cp := *s
	ops := make([]scene.Op, 0, len(s.Ops)+2)
	ops = append(ops, scene.Op{
		Kind: scene.OpPushClip,
		Rect: scene.Rect{
			X: float32(clip.Min.X),
			Y: float32(clip.Min.Y),
			W: float32(clip.Dx()),
			H: float32(clip.Dy()),
		},
		Transform: scene.Affine{},
	})
	ops = append(ops, s.Ops...)
	ops = append(ops, scene.Op{Kind: scene.OpPopClip})
	cp.Ops = ops
	return &cp
}

func rectSlicePixels(rects []image.Rectangle, clip image.Rectangle) int {
	// Union overlapping rectangles conservatively via bounding merge for non-double-counting.
	var merged []image.Rectangle
	for _, r := range rects {
		r = r.Intersect(clip)
		if r.Empty() {
			continue
		}
		merged = append(merged, r)
	}
	for i := 0; i < len(merged); i++ {
		for j := i + 1; j < len(merged); j++ {
			if merged[i].Overlaps(merged[j]) {
				merged[i] = merged[i].Union(merged[j])
				merged = append(merged[:j], merged[j+1:]...)
				j = i
			}
		}
	}
	total := 0
	for _, r := range merged {
		total += r.Dx() * r.Dy()
	}
	return total
}
