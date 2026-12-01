package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"kephal/internal/domain"
	"github.com/egoist/mygo/ui"
)

const (
	maxOrbDots          = 520
	satMaxOrbDots       = 40
	orbAutoThrottleMs   = 4.0
	orbThrottleFrames   = 30
	orbDoneSettleSec    = 0.90
	orbInterruptFallSec = 0.90
	// orbSettleContractDur is how long a stopped orb takes to contract into its brand mark.
	orbSettleContractDur = 360 * time.Millisecond
)

// isSettledOrbPhase reports the terminal phases (完成 / 失败 / 已中断). They never render
// particles at rest: the last live frame contracts into the crisp agent ailogo mark with a
// small status glyph, then the orb drops to 0 FPS.
func isSettledOrbPhase(ph orbPhase) bool {
	return ph == phaseDone || ph == phaseError || ph == phaseInterrupted
}

// settledOrbGlyphColor is the status glyph fill for a settled orb.
func settledOrbGlyphColor(dark bool, ph orbPhase) ui.Color {
	switch ph {
	case phaseError:
		return nebulaSessionStatusColor(dark, "failed")
	case phaseDone:
		return nebulaSessionStatusColor(dark, "done")
	default:
		if dark {
			return ui.Hex("#8E89B3")
		}
		return ui.Hex("#7A7598")
	}
}

type orbDotFrame struct {
	nx, ny     float32
	z          float32
	r          float32
	a          float32
	cr, cg, cb float32
	hl         float32
}

// agentOrbOpts configures Vortex's theme-adaptive Kubai Line animated status widget.
type agentOrbOpts struct {
	Effort        domain.EffortLevel
	Dark          bool
	Theme         palette
	ReduceMotion  bool
	DisableAura   bool
	StartMark     bool
	CoreScale     float32
	OrbitRadius   float32
	SatScale      float32
	OrbitSpeed    float64
	OrbitTiltDeg  float64
	Trail         float32
	MaxVisibleSat int
	StatusRing    bool
	Satellites    []satOrbSpec
	FixedTime     float64 // >=0 forces deterministic time (for galleries/tests)
	UseFixedTime  bool
	// MorphFrom / MorphU render a frozen mid-transition frame (galleries/spec snapshots):
	MorphFrom orbPhase
	MorphU    float32
}

type agentOrbWidgetState struct {
	initialized bool
	agentID     string
	phase       orbPhase
	prevPhase   orbPhase
	simTime     float64
	phaseStart  time.Time
	lastTick    time.Time
	morphStart  time.Time
}

func orbParticleBudgetBySize(size float32) int {
	switch {
	case size <= 16:
		return 40
	case size <= 20:
		return 64
	case size <= 26:
		return 96
	case size <= 44:
		return 148
	case size <= 72:
		return 248
	default:
		return 332
	}
}

func orbDotPxScale(size float32, n int) float64 {
	base := math.Pow(float64(max(size, 6))/220.0, 0.56)
	dc := math.Sqrt(240.0 / float64(max(n, 32)))
	if dc < 0.86 {
		dc = 0.86
	}
	if dc > 1.26 {
		dc = 1.26
	}
	return base * dc * 2.1
}

func cycleBrandMix(t float64, p orbParams) (m float64, prog float64, hasProg bool) {
	md, sd, mo := p.MarkDwell, p.StateDwell, p.Morph
	cyc := md + sd + mo*2.0
	if cyc <= 0.001 {
		return 0, 0, false
	}
	u := math.Mod(t, cyc)
	if u < 0 {
		u += cyc
	}
	if u < md {
		return 1.0, 0.0, true
	}
	u -= md
	span := math.Max(0.001, cyc-md)
	if u < mo {
		return 1.0 - smootherStepF64(u/math.Max(0.001, mo)), u / span, true
	}
	u -= mo
	if u < sd {
		return 0.0, (mo + u) / span, true
	}
	u -= sd
	return smootherStepF64(math.Min(1.0, u/math.Max(0.001, mo))), (mo + sd + u) / span, true
}

func rgbMix3(r0, g0, b0, r1, g1, b1, k float64) (float64, float64, float64) {
	return r0 + (r1-r0)*k, g0 + (g1-g0)*k, b0 + (b1-b0)*k
}

func rgbDesat3(r, g, b, k float64) (float64, float64, float64) {
	gray := r*0.30 + g*0.59 + b*0.11
	return rgbMix3(r, g, b, gray, gray, gray, k)
}

func clampByteF64(v float64) uint8 {
	if v <= 0 {
		return 0
	}
	if v >= 255 {
		return 255
	}
	return uint8(math.Round(v))
}

// evalAgentOrbFrame computes all n dots of a parameterized Section 11 orb into out (zero heap allocs).
func evalAgentOrbFrame(
	out *[maxOrbDots]orbDotFrame,
	p orbParams,
	size float32,
	t, phaseTime float64,
	dark, reduceMotion, lowLoad bool,
	hoverYaw, hoverTilt float64,
	maxDotsCap int,
) int {
	dotsMul := p.Dots
	if lowLoad {
		dotsMul *= 0.60
	}
	n := int(math.Round(float64(orbParticleBudgetBySize(size)) * dotsMul))
	if n < 12 {
		n = 12
	}
	if n > maxOrbDots {
		n = maxOrbDots
	}
	if maxDotsCap > 0 && n > maxDotsCap {
		n = maxDotsCap
	}

	rawCloud := rawCloudForBrand(p.Brand)
	var binding *logoCloudBinding
	if len(rawCloud) > 0 {
		cloudCap := len(rawCloud)
		if p.Loop != loopLogo {
			cloudCap *= 2
		}
		if n > cloudCap {
			n = cloudCap
		}
		binding = getLogoBinding(p.Brand, min(n, len(rawCloud)))
	}

	st := t*p.Speed + p.StartAt*10.0
	if p.Reverse {
		st = -t*p.Speed + p.StartAt*10.0
	}
	if reduceMotion {
		if p.LogoMix == 0 {
			st = settledOrbFixedTime(p.Phase) * p.Speed
		} else {
			st = 0
		}
	}

	m := 0.0
	hasProg := false
	prog := 0.0
	switch {
	case p.Loop == loopLogo:
		m = 1.0
	case binding != nil && reduceMotion:
		if p.Phase == phaseError || p.Phase == phaseInterrupted || p.LogoMix == 0 {
			m = 0.0
		} else {
			m = 1.0
		}
	case binding != nil && p.LogoMix > 0:
		offset := 0.0
		if !p.StartMark {
			offset = p.MarkDwell + p.Morph
		}
		cm, cp, hp := cycleBrandMix(st+offset, p)
		m = cm * p.LogoMix
		prog = cp
		hasProg = hp
	}

	var loopCtx orbLoopCtx
	if binding != nil {
		loopCtx.cloud = binding.pts
	}
	loopCtx.pt = phaseTime
	loopCtx.small = size <= 24
	if reduceMotion && (p.Phase == phaseError || p.Phase == phaseInterrupted) {
		// End-frame freeze for error scatter / interrupted fall in ReduceMotion (Spec 11.9)
		loopCtx.pt = 2.0
	}

	rotFrac := st / 12.0
	if hasProg {
		rotFrac = prog
	}
	if p.Loop == loopLogo {
		rotFrac = 0
	}
	wobYaw, wobTilt := 0.0, 0.0
	if !reduceMotion {
		wobYaw = p.Wobble * 0.35 * math.Sin(st*1.3)
		wobTilt = p.Wobble * 0.12 * math.Cos(st*1.1)
	}
	yaw0 := p.Turn*math.Pi/180.0 + p.Spin*thinkingLogosTwoPi*rotFrac + wobYaw + hoverYaw
	tilt0 := p.Tilt*math.Pi/180.0*(1.0-m*0.6) + wobTilt + hoverTilt
	sy, cy := math.Sin(yaw0), math.Cos(yaw0)
	stl, ctl := math.Sin(tilt0), math.Cos(tilt0)

	c1Col, c2Col := p.Primary, p.Secondary
	if !dark {
		c1Col, c2Col = p.PrimaryLight, p.SecondaryLight
	}
	c1r, c1g, c1b := float64(c1Col.R), float64(c1Col.G), float64(c1Col.B)
	c2r, c2g, c2b := float64(c2Col.R), float64(c2Col.G), float64(c2Col.B)

	inkR, inkG, inkB := 236.0, 234.0, 250.0
	if !dark {
		inkR, inkG, inkB = 28.0, 24.0, 56.0
	}

	accCol := p.Accent
	if p.StateAccent != stateAccentNone {
		accCol = orbStateAccentColor(dark, p.StateAccent)
	}
	accR, accG, accB := float64(accCol.R), float64(accCol.G), float64(accCol.B)

	// Done settle highlight fades out gracefully after 300ms (Spec 11.5)
	effHighlight := p.Highlight
	if p.Settle && phaseTime > 0.30 {
		fade := 1.0 - clamp01F64((phaseTime-0.30)/0.60)
		effHighlight *= fade
	}

	rpx := orbDotPxScale(size, n)

	for i := 0; i < n; i++ {
		lx, ly, lz, lSize, lHL, lAlpha := evalOrbLoop(p.Loop, i, n, st, &loopCtx)
		x, y, z := lx*p.Spread, ly*p.Spread, lz*p.Spread
		if m > 0 && binding != nil && len(binding.pts) > 0 {
			seatIdx := i % len(binding.pts)
			if len(binding.seats) > 0 {
				seatIdx = binding.seats[i%len(binding.seats)]
				if seatIdx >= len(binding.pts) {
					seatIdx = i % len(binding.pts)
				}
			}
			cp := binding.pts[seatIdx]
			x += (float64(cp.x)*0.92 - x) * m
			y += (float64(cp.y)*0.92 - y) * m
			z += (float64(cp.z) - z) * m
		}

		// Yaw & tilt + perspective projection (exact orb-engine.js lines 255-256)
		rx := x*cy + z*sy
		rz := -x*sy + z*cy
		ry := y*ctl - rz*stl
		rz = y*stl + rz*ctl
		denom := 1.0 - rz*0.22*p.Perspective
		if denom < 0.25 {
			denom = 0.25
		}
		persp := 1.0 / denom
		rx *= persp
		ry *= persp

		depth := clamp01F64((rz + 1.0) * 0.5)
		rDot := (0.55 + 0.9*depth*p.DepthSize) * lSize * p.DotSize * rpx
		if rDot < 0.35 {
			rDot = 0.35
		}
		alpha := p.Opacity * lAlpha * (1.0 - p.DepthFade*0.5*(1.0-depth))

		// Color resolution (mono / brand / dual / multi + chroma + highlight + desat + depth shade)
		var cr, cg, cb float64
		switch p.ColorMode {
		case colorModeMono:
			cr, cg, cb = rgbMix3(inkR, inkG, inkB, c1r, c1g, c1b, 0.12)
		case colorModeDual:
			cr, cg, cb = rgbMix3(c1r, c1g, c1b, c2r, c2g, c2b, clamp01F64((ly+1.0)*0.5))
		case colorModeMulti:
			if len(p.Multi) > 0 {
				idx := (i*7 + int(math.Floor(hash2D(float64(i), 1.0)*3.0))) % len(p.Multi)
				mc := p.Multi[idx]
				cr, cg, cb = float64(mc.R), float64(mc.G), float64(mc.B)
			} else {
				cr, cg, cb = c1r, c1g, c1b
			}
		default:
			cr, cg, cb = c1r, c1g, c1b
		}
		if p.ColorMode != colorModeMono {
			cr, cg, cb = rgbMix3(inkR, inkG, inkB, cr, cg, cb, p.Chroma)
		}

		isAcc := effHighlight > 0 && hash2D(float64(i), 11.3) < effHighlight
		if isAcc {
			cr, cg, cb = accR, accG, accB
			rDot *= 1.25
		}
		if lHL > 0 {
			if dark {
				cr, cg, cb = rgbMix3(cr, cg, cb, 255, 255, 255, lHL*0.7)
			} else {
				tr, tg, tb := rgbMix3(cr, cg, cb, 0, 0, 0, 0.35)
				cr, cg, cb = rgbMix3(cr, cg, cb, tr, tg, tb, lHL*0.7)
			}
		}
		if p.Desat > 0 {
			dk := p.Desat
			if isAcc {
				dk *= 0.20
			}
			cr, cg, cb = rgbDesat3(cr, cg, cb, dk)
		}
		if dark {
			cr, cg, cb = rgbMix3(cr, cg, cb, 12, 10, 28, (1.0-depth)*0.35)
		} else {
			cr, cg, cb = rgbMix3(cr, cg, cb, 20, 16, 40, (1.0-depth)*0.12)
		}

		hlOut := lHL
		if hlOut == 0 && isAcc {
			hlOut = 0.5
		}
		out[i] = orbDotFrame{
			nx: float32(rx),
			ny: float32(-ry), // screen Y-down
			z:  float32(rz),
			r:  float32(rDot),
			a:  float32(clamp01F64(alpha)),
			cr: float32(cr),
			cg: float32(cg),
			cb: float32(cb),
			hl: float32(hlOut),
		}
	}
	return n
}

func paintOrbDotBuffer(pt *ui.Painter, dots []orbDotFrame, cx, cy, scale float32, glow float64, lowLoad bool) {
	n := len(dots)
	if n == 0 {
		return
	}
	var order [maxOrbDots]int
	for i := 0; i < n; i++ {
		order[i] = i
	}
	for i := 1; i < n; i++ {
		idx := order[i]
		zv := dots[idx].z
		j := i - 1
		for j >= 0 && dots[order[j]].z > zv {
			order[j+1] = order[j]
			j--
		}
		order[j+1] = idx
	}
	effGlow := glow
	if lowLoad {
		effGlow = 0
	}
	for k := 0; k < n; k++ {
		d := dots[order[k]]
		if d.a < 0.02 {
			continue
		}
		col := ui.RGB(clampByteF64(float64(d.cr)), clampByteF64(float64(d.cg)), clampByteF64(float64(d.cb))).Alpha(d.a)
		px, py := cx+d.nx*scale, cy+d.ny*scale
		if effGlow > 0.05 && d.hl > 0.22 {
			var halo ui.Path
			pt.FillPath(halo.Circle(px, py, d.r*(1.6+float32(effGlow)*0.9)), col.Alpha(d.a*float32(effGlow)*0.30))
		}
		var dot ui.Path
		pt.FillPath(dot.Circle(px, py, d.r), col)
	}
}

func paintOrbAura(pt *ui.Painter, cx, cy, scale float32, primary ui.Color, aura float64) {
	if aura <= 0.01 || scale < 8 {
		return
	}
	// Multi-ring soft radial brand aura matching orb-engine.js radial gradient
	rOuter := scale * 1.32
	for _, ring := range [3]struct {
		rf, af float32
	}{
		{1.00, 0.045},
		{0.68, 0.065},
		{0.38, 0.085},
	} {
		var p ui.Path
		pt.FillPath(p.Circle(cx, cy, rOuter*ring.rf), primary.Alpha(ring.af*float32(aura)))
	}
}

type satComputedPos struct {
	idx  int
	ang  float64
	x, y float32
	z    float32
	ss   float32
	item *satOrbSpec // nil means "+N" overflow bead
}

func computeSatellitePositions(
	subs []satOrbSpec,
	cx, cy, coreScalePx, boxSize float32,
	orbitRadius, satScale float32,
	orbitTiltDeg, orbitSpeed, simTime float64,
	maxVisible int,
	reduceMotion bool,
) (positions []satComputedPos, overflow int) {
	if len(subs) == 0 {
		return nil, 0
	}
	if maxVisible < 1 {
		maxVisible = 5
	}
	shownCount := len(subs)
	if len(subs) > maxVisible {
		overflow = len(subs) - (maxVisible - 1)
		shownCount = maxVisible - 1
	}
	totalSlots := shownCount
	if overflow > 0 {
		totalSlots++
	}
	R := float64(coreScalePx * orbitRadius)
	tilt := orbitTiltDeg * math.Pi / 180.0
	rot := 0.0
	if !reduceMotion {
		rot = simTime * orbitSpeed * thinkingLogosTwoPi / 10.0
	}
	baseSatSize := max(float32(8), boxSize*satScale)

	positions = make([]satComputedPos, 0, totalSlots)
	for k := 0; k < totalSlots; k++ {
		a := thinkingLogosTwoPi*float64(k)/float64(totalSlots) + rot - 0.5
		sx := math.Cos(a) * R
		sz := math.Sin(a) * R
		syy := sz * math.Cos(tilt)
		zNorm := float32(math.Sin(a))
		ss := baseSatSize * (0.86 + 0.14*(zNorm+1)*0.5)
		var it *satOrbSpec
		if k < shownCount {
			cp := subs[k]
			it = &cp
		}
		positions = append(positions, satComputedPos{
			idx:  k,
			ang:  a,
			x:    cx + float32(sx),
			y:    cy + float32(syy*0.9),
			z:    zNorm,
			ss:   ss,
			item: it,
		})
	}
	return positions, overflow
}

func paintOrbArc(pt *ui.Painter, cx, cy, rx, ry float32, startAng, sweepAng, strokeW float32, col ui.Color) {
	if rx <= 1 || ry <= 1 || math.Abs(float64(sweepAng)) < 1e-4 {
		return
	}
	steps := max(16, int(math.Abs(float64(sweepAng))*18))
	var path ui.Path
	for i := 0; i <= steps; i++ {
		a := float64(startAng) + float64(sweepAng)*float64(i)/float64(steps)
		x := cx + rx*float32(math.Cos(a))
		y := cy + ry*float32(math.Sin(a))
		if i == 0 {
			path.MoveTo(x, y)
		} else {
			path.LineTo(x, y)
		}
	}
	pt.StrokePath(path.Cap(ui.RoundCap), strokeW, col)
}

// kubaiMorphStageCurves computes silky two-stage icon morph choreography over u ∈ [0,1]:
// outgoing glyph softly lifts, counter-rotates and compresses away (u ∈ [0, 0.50]), while
// incoming glyph blooms smoothly into place with a delicate spring overshoot (u ∈ [0.30, 1.0]).
func kubaiMorphStageCurves(u float32) (outOp, outScale, outDYFrac, outRot, inOp, inScale, inDYFrac, inRot, pulse float32) {
	u = clamp01(u)
	outT := clamp01(u / 0.50)
	outEase := outT * outT * (3 - 2*outT)
	outOp = 1 - outEase
	outScale = 1.0 - 0.34*outEase
	outDYFrac = -0.13 * outEase
	outRot = -11.0 * outEase

	inT := clamp01((u - 0.30) / 0.70)
	inv := 1 - inT
	inEase := 1 - inv*inv*inv
	bloom := float32(0.065 * math.Sin(float64(inT)*math.Pi))
	inOp = ui.EaseOut(clamp01(inT * 1.38))
	inScale = 0.62 + 0.38*inEase + bloom
	inDYFrac = 0.13 * (1 - inEase)
	inRot = 11.0 * (1 - inEase)

	pulse = float32(math.Sin(float64(u) * math.Pi))
	return
}

func paintOrbDashedRing(pt *ui.Painter, cx, cy, rad, strokeW float32, col ui.Color) {
	const segs = 12
	step := float32(thinkingLogosTwoPi / segs)
	for i := 0; i < segs; i++ {
		paintOrbArc(pt, cx, cy, rad, rad, float32(i)*step, step*0.48, strokeW, col)
	}
}

// agentOrb renders Vortex's Section 11 parameterized Thinking Orb (with optional orbiting
// executor-native subagent satellites, 25 loops, 13 phases, 520ms cross-morph, auto-throttle,
// and strict ReduceMotion / 0-FPS idle compliance).
func agentOrb(
	c *ui.Context,
	key string,
	agentID string,
	phase orbPhase,
	size float32,
	animate bool,
	opt agentOrbOpts,
	host ui.Element,
	centerXInHost, centerYInHost float32,
) ui.Element {
	el := ui.Box(c.Key(key)).Size(size, size).Shrink(0)
	reduceMotion := c.Preferences().ReduceMotion || opt.ReduceMotion
	p := resolveOrbParams(agentID, phase, opt.Effort)
	if opt.DisableAura {
		p.Aura = 0
	}
	p.StartMark = opt.StartMark

	hasSat := len(opt.Satellites) > 0
	coreScale := opt.CoreScale
	if coreScale <= 0 {
		if hasSat {
			coreScale = 0.66
		} else {
			coreScale = 1.0
		}
	}
	orbitRadius := opt.OrbitRadius
	if orbitRadius <= 0 {
		orbitRadius = 1.55
	}
	satScale := opt.SatScale
	if satScale <= 0 {
		satScale = 0.30
	}
	orbitSpeed := opt.OrbitSpeed
	if orbitSpeed <= 0 {
		orbitSpeed = 0.45
	}
	orbitTilt := opt.OrbitTiltDeg
	if orbitTilt <= 0 {
		orbitTilt = 64
	}
	trail := opt.Trail
	if trail == 0 && hasSat {
		trail = 0.35
	}
	maxVis := opt.MaxVisibleSat
	if maxVis <= 0 {
		maxVis = 5
	}

	coreSize := size
	if hasSat {
		coreSize = size * coreScale
	}

	st := ui.Local(el, "ak-orb-st", func() agentOrbWidgetState {
		return agentOrbWidgetState{
			initialized: true,
			agentID:     p.Agent,
			phase:       phase,
			prevPhase:   phase,
		}
	})

	// Subtle hover micro-lift / tilt (zero particles, strictly 0 FPS when untouched)
	var targetGX, targetGY, targetStr float32
	if !reduceMotion && !opt.UseFixedTime {
		if host != (ui.Element{}) {
			px, py, isOver := host.PointerPosition()
			if isOver {
				rad := max(size*0.5, 10)
				targetGX = clampF32((px-centerXInHost)/(rad*2.2), -1.0, 1.0)
				targetGY = clampF32((py-centerYInHost)/(rad*1.6), -1.0, 1.0)
				targetStr = 1.0
			}
		} else {
			px, py, isOver := el.PointerPosition()
			if isOver {
				rad := max(size*0.5, 8)
				targetGX = clampF32((px-rad)/rad, -1.0, 1.0)
				targetGY = clampF32((py-rad)/rad, -1.0, 1.0)
				targetStr = 1.0
			}
		}
	}
	if isSettledOrbPhase(phase) {
		targetStr = 0
	}
	springOpts := ui.SpringOptions{Duration: 220 * time.Millisecond, Bounce: 0.08, Precision: 0.01}
	gx := el.Spring("ao-gx", targetGX, springOpts)
	gy := el.Spring("ao-gy", targetGY, springOpts)
	gs := clampF32(el.Spring("ao-gs", targetStr, springOpts), 0, 1)

	settledPhase := isSettledOrbPhase(phase)
	settleTarget := float32(0)
	if settledPhase {
		settleTarget = 1
	}
	var settleK float32
	if reduceMotion || opt.UseFixedTime {
		settleK = el.Jump("ao-settle", settleTarget)
	} else {
		settleK = clampF32(el.Spring("ao-settle", settleTarget, ui.SpringOptions{Duration: orbSettleContractDur, Bounce: 0, Precision: 0.004}), 0, 1)
	}

	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		cx := r.X + r.W*0.5
		cy := r.Y + r.H*0.5
		coreSide := min(r.W, r.H) * coreScale
		if coreSide < 4 {
			return
		}
		coreRect := ui.Rect{X: cx - coreSide*0.5, Y: cy - coreSide*0.5, W: coreSide, H: coreSide}

		now := pt.Now()
		if st.phaseStart.IsZero() {
			st.phaseStart = now
		}

		const phaseFadeDur = 340 * time.Millisecond

		// Smooth 340ms two-stage vector morph when switching active phases (with graceful mid-flight retargeting).
		if phase != st.phase || p.Agent != st.agentID {
			if !reduceMotion && !settledPhase {
				if !st.morphStart.IsZero() && st.prevPhase != st.phase {
					// If we were already mid-morph when another rapid phase arrived:
					// keep the earlier outgoing icon if the previous incoming hadn't emerged yet
					// (avoiding a 1-frame snap to 100%), otherwise smoothly promote the visible incoming icon.
					prevElapsed := now.Sub(st.morphStart)
					if prevElapsed >= phaseFadeDur*40/100 {
						st.prevPhase = st.phase
						st.morphStart = now
					}
				} else {
					st.prevPhase = st.phase
					st.morphStart = now
				}
			} else {
				st.prevPhase = phase
				st.morphStart = time.Time{}
			}
			st.phaseStart = now
			st.phase = phase
			st.agentID = p.Agent
		}

		morphActive := false
		rawMorphU := float32(1.0)
		if opt.UseFixedTime && opt.MorphU > 0 && opt.MorphU < 1 && !settledPhase {
			st.prevPhase = opt.MorphFrom
			rawMorphU = clamp01(opt.MorphU)
			morphActive = true
		} else if !reduceMotion && !st.morphStart.IsZero() && !opt.UseFixedTime && st.prevPhase != st.phase {
			elapsed := now.Sub(st.morphStart)
			if elapsed < phaseFadeDur {
				rawMorphU = clamp01(float32(elapsed) / float32(phaseFadeDur))
				morphActive = true
			} else {
				st.prevPhase = st.phase
				st.morphStart = time.Time{}
			}
		}

		// Settled / Idle phases drop cleanly to 0 FPS once complete.
		settled := settledPhase || phase == phaseIdle
		shouldRun := animate && !settled && !opt.UseFixedTime
		if !reduceMotion && !opt.UseFixedTime {
			if !st.lastTick.IsZero() {
				dt := now.Sub(st.lastTick).Seconds()
				if dt > 0 && dt < 0.25 && shouldRun {
					st.simTime += dt * max(0.75, p.Speed)
				}
			}
			if shouldRun || morphActive {
				st.lastTick = now
				fps := float32(48)
				if morphActive {
					fps = 60
				} else if size <= 20 {
					fps = 36
				}
				pt.AnimationFrameRate(fps)
			} else {
				st.lastTick = time.Time{}
			}
		}

		evalT := st.simTime
		if opt.UseFixedTime {
			evalT = opt.FixedTime
		}

		cols := resolveKubaiThemeColors(opt.Theme, opt.Dark, phase)
		hoverScale := 1.0 + 0.05*gs
		hoverRot := gx * 6.0 * gs
		hoverDY := gy * 1.2 * gs

		drawCore := func() {
			// When settled, fade the live icon smoothly out as the settled brand/status mark fades in.
			coreOpacity := float32(1.0)
			if settledPhase {
				coreOpacity = 1.0 - settleK
				if coreOpacity <= 0.01 {
					return
				}
			}
			// Soft ambient theme glow behind larger hero glyphs (zero dots)
			if !opt.DisableAura && coreSide >= 28 && !settledPhase {
				paintOrbAura(pt, cx, cy, coreSide*0.44, cols.Primary, 0.35)
			}
			paintPhaseStyled := func(ph orbPhase, alpha, scaleMul, dyPx, rotDeg float32) {
				a := alpha * coreOpacity
				if a <= 0.01 {
					return
				}
				phCols := resolveKubaiThemeColors(opt.Theme, opt.Dark, ph)
				sc := hoverScale * scaleMul
				pt.Transform(ui.Translation(0, hoverDY+dyPx).Then(ui.Rotation(hoverRot+rotDeg)).Then(ui.Scaling(sc, sc)), cx, cy, func() {
					paintKubaiMotionIcon(pt, kubaiKindForOrbPhase(ph), coreRect, evalT, phCols, a, shouldRun || opt.UseFixedTime)
				})
			}
			if morphActive {
				outOp, outSc, outDY, outRot, inOp, inSc, inDY, inRot, pulse := kubaiMorphStageCurves(rawMorphU)
				if pulse > 0.02 {
					// Delicate theme-tinted breathing halo bridges the outgoing -> incoming handoff.
					var halo ui.Path
					pt.FillPath(halo.Circle(cx, cy, coreSide*(0.42+0.12*pulse)), cols.Primary.Alpha(0.11*pulse*coreOpacity))
				}
				paintPhaseStyled(st.prevPhase, outOp, outSc, outDY*coreSide, outRot)
				paintPhaseStyled(phase, inOp, inSc, inDY*coreSide, inRot)
			} else {
				paintPhaseStyled(phase, 1, 1, 0, 0)
			}
		}

		if !hasSat {
			drawCore()
		} else {
			scale := min(r.W, r.H) * coreScale * 0.44
			sats, overflow := computeSatellitePositions(
				opt.Satellites, cx, cy, scale, min(r.W, r.H),
				orbitRadius, satScale, orbitTilt, orbitSpeed, evalT, maxVis, reduceMotion,
			)
			// Subtle theme-colored elliptical orbit path
			rx := scale * orbitRadius
			ry := rx * float32(math.Cos(orbitTilt*math.Pi/180.0)*0.9)
			paintOrbArc(pt, cx, cy, rx, ry, 0, float32(thinkingLogosTwoPi), 1.0, cols.Primary.Alpha(0.14))

			drawOneSat := func(sp satComputedPos) {
				if trail > 0 && !reduceMotion {
					paintOrbArc(pt, cx, cy, rx, ry, float32(sp.ang-0.5*float64(trail)), float32(0.5*float64(trail)), max(float32(1), sp.ss*0.07), cols.Secondary.Alpha(0.22*trail))
				}
				if sp.item == nil {
					beadBg := ui.RGBA(22, 19, 44, 0.88)
					beadBorder := cols.Primary.Alpha(0.42)
					if !opt.Dark {
						beadBg = ui.RGBA(255, 255, 255, 0.94)
					}
					var bg ui.Path
					pt.FillPath(bg.Circle(sp.x, sp.y, sp.ss*0.48), beadBg)
					paintOrbArc(pt, sp.x, sp.y, sp.ss*0.48, sp.ss*0.48, 0, float32(thinkingLogosTwoPi), 1.2, beadBorder)
					_ = overflow
					return
				}
				it := *sp.item
				satPhase := it.Phase
				satCols := resolveKubaiThemeColors(opt.Theme, opt.Dark, satPhase)
				satR := ui.Rect{X: sp.x - sp.ss*0.42, Y: sp.y - sp.ss*0.42, W: sp.ss * 0.84, H: sp.ss * 0.84}
				satBg := ui.RGBA(20, 22, 34, 0.86)
				if !opt.Dark {
					satBg = ui.RGBA(255, 255, 255, 0.94)
				}
				var disc ui.Path
				pt.FillPath(disc.Circle(sp.x, sp.y, sp.ss*0.52), satBg)
				paintKubaiMotionIcon(pt, kubaiKindForOrbPhase(satPhase), satR, evalT+float64(sp.idx)*0.8, satCols, 1.0, !isSettledOrbPhase(satPhase) && !reduceMotion)
				if opt.StatusRing {
					ringCol := satStatusColor(opt.Dark, it.Status, satCols.Primary)
					ringW := clampF32(sp.ss*0.055, 1.1, 2.2)
					rad := sp.ss * 0.54
					switch it.Status {
					case satRun:
						ang := float32(sp.idx)
						if !reduceMotion {
							ang += float32(evalT * 2.6)
						}
						paintOrbArc(pt, sp.x, sp.y, rad, rad, ang, float32(math.Pi*1.25), ringW, ringCol)
					case satQueued:
						paintOrbDashedRing(pt, sp.x, sp.y, rad, ringW, ringCol)
					default:
						paintOrbArc(pt, sp.x, sp.y, rad, rad, 0, float32(thinkingLogosTwoPi), ringW, ringCol)
					}
				}
			}

			for _, sp := range sats {
				if sp.z < 0 {
					drawOneSat(sp)
				}
			}
			drawCore()
			for _, sp := range sats {
				if sp.z >= 0 {
					drawOneSat(sp)
				}
			}
		}
	})

	// Settled: crisp brand mark + status glyph, fully inside the core bounds.
	if settledPhase && settleK > 0.01 {
		el.Children(func() {
			off := (size - coreSize) * 0.5
			markOpacity := settleK
			if phase == phaseInterrupted {
				markOpacity *= 0.85
			}
			// Small inline orbs (title pill, composer, run header) give the mark more room.
			markFrac, glyphFrac := float32(0.62), float32(0.38)
			if coreSize < 24 {
				markFrac, glyphFrac = 0.84, 0.34
			}
			sc := 0.72 + 0.28*settleK
			ui.Box(c.Key("ao-settled")).Absolute().Left(off).Top(off).Size(coreSize, coreSize).IgnoreInput(true).Children(func() {
				ui.Box(c).Fill().Center().Opacity(markOpacity).Scale(sc, sc).Children(func() {
					mark := ui.Box(c).Size(coreSize*markFrac, coreSize*markFrac).Center()
					mark.Children(func() {
						spec := agentColors(agentID, opt.Dark)
						if hasBrandLogo(agentID) {
							runtimeLogoTinted(c, agentID, coreSize*markFrac, spec.LogoMono)
							return
						}
						name := runtimeName(agentID)
						if name == "" {
							name = agentID
						}
						ui.Text(c, monogramLetters(name)).FontSize(max(float32(7), coreSize*0.38)).FontWeight(750).TextColor(spec.Acc).SingleLine()
					})
				})
				g := clampF32(coreSize*glyphFrac, 5, 13)
				ring := ui.Hex("#FFFFFF")
				if opt.Dark {
					ring = ui.Hex("#1B1638")
				}
				glyphCol := settledOrbGlyphColor(opt.Dark, phase)
				glyph := ui.Box(c).Absolute().Right(0).Bottom(0).Size(g, g).Opacity(settleK)
				glyph.Draw(func(pt *ui.Painter, r ui.Rect) {
					gcx, gcy := r.X+r.W*0.5, r.Y+r.H*0.5
					rad := min(r.W, r.H) * 0.5
					var bg ui.Path
					inner := rad
					if g >= 8 {
						pt.FillPath(bg.Circle(gcx, gcy, rad), ring)
						inner = rad - 1.2
					}
					var fill ui.Path
					pt.FillPath(fill.Circle(gcx, gcy, inner), glyphCol)
					if g < 9 {
						return
					}
					sw := max(float32(1.1), g*0.12)
					white := ui.Hex("#FFFFFF")
					var sym ui.Path
					switch phase {
					case phaseInterrupted: // pause bars
						dx, h := g*0.12, g*0.18
						sym.MoveTo(gcx-dx, gcy-h)
						sym.LineTo(gcx-dx, gcy+h)
						sym.MoveTo(gcx+dx, gcy-h)
						sym.LineTo(gcx+dx, gcy+h)
					case phaseError: // ×
						h := g * 0.15
						sym.MoveTo(gcx-h, gcy-h)
						sym.LineTo(gcx+h, gcy+h)
						sym.MoveTo(gcx+h, gcy-h)
						sym.LineTo(gcx-h, gcy+h)
					default: // ✓
						sym.MoveTo(gcx-g*0.19, gcy+g*0.01)
						sym.LineTo(gcx-g*0.05, gcy+g*0.15)
						sym.LineTo(gcx+g*0.20, gcy-g*0.13)
					}
					pt.StrokePath(sym.Cap(ui.RoundCap), sw, white)
				})
			})
		})
	}

	// If overflow bead exists in satellites, paint crisp "+N" text cleanly over the bead center
	if hasSat && len(opt.Satellites) > maxVis {
		overflow := len(opt.Satellites) - (maxVis - 1)
		sats, _ := computeSatellitePositions(
			opt.Satellites, size*0.5, size*0.5, size*coreScale*0.44, size,
			orbitRadius, satScale, orbitTilt, orbitSpeed, st.simTime, maxVis, reduceMotion,
		)
		for _, sp := range sats {
			if sp.item == nil {
				fg := ui.Hex("#F3F1FF")
				if !opt.Dark {
					fg = ui.Hex("#1C1838")
				}
				fs := max(float32(7.5), sp.ss*0.36)
				el.Children(func() {
					ui.Box(c).Absolute().Left(sp.x-sp.ss*0.5).Top(sp.y-sp.ss*0.5).Size(sp.ss, sp.ss).Center().IgnoreInput(true).Children(func() {
						ui.Text(c, fmt.Sprintf("+%d", overflow)).FontFeatures("tnum").
							FontSize(fs).FontWeight(650).TextColor(fg).SingleLine()
					})
				})
				break
			}
		}
	}

	return el
}

// heroSatOrbStage renders the Subagent Panel's Hero orbital stage (e.g. 348×220 desktop or
// 320×168 compact drawer) with the centered parent orb + orbiting executor-native satellites,
// and optional floating "<Agent> · 子代理" labels synced to each visible satellite when count <= 5 (Spec 11.7).
func heroSatOrbStage(
	c *ui.Context,
	p palette,
	key string,
	parentAgent string,
	phase orbPhase,
	stageW, stageH, orbSize float32,
	animate, showLabels, zh bool,
	opt agentOrbOpts,
) ui.Element {
	if opt.CoreScale <= 0 {
		opt.CoreScale = 0.50
	}
	if opt.OrbitRadius <= 0 {
		opt.OrbitRadius = 1.75
	}
	if opt.SatScale <= 0 {
		opt.SatScale = 0.20
	}
	if opt.MaxVisibleSat <= 0 {
		opt.MaxVisibleSat = 5
	}
	if opt.OrbitSpeed == 0 {
		opt.OrbitSpeed = 0.045
	}
	if opt.OrbitTiltDeg == 0 {
		opt.OrbitTiltDeg = 64
	}
	if opt.Trail == 0 {
		opt.Trail = 0.35
	}
	opt.StatusRing = true
	opt.Dark = p.Dark
	opt.Theme = p

	reduceMotion := opt.ReduceMotion || c.Preferences().ReduceMotion
	stage := ui.Box(c.Key(key)).FillWidth().Height(stageH).Center().Radius(12).Clip().
		Background(p.Canvas.Alpha(0.45)).Border(1, p.BorderSubtle)
	stage.Children(func() {
		orbEl := agentOrb(c, key+"/orb", parentAgent, phase, orbSize, animate, opt, ui.Element{}, 0, 0)
		if !showLabels || len(opt.Satellites) == 0 || len(opt.Satellites) > 5 {
			return
		}
		// Read the orb's live simTime so floating labels stay in lockstep with orbiting satellites.
		evalT := opt.FixedTime
		if !opt.UseFixedTime {
			if st := ui.Local(orbEl, "ak-orb-st", func() agentOrbWidgetState { return agentOrbWidgetState{} }); st != nil {
				evalT = st.simTime
			}
		}
		cx := stageW * 0.5
		cy := stageH * 0.5
		scale := orbSize * opt.CoreScale * 0.44
		sats, _ := computeSatellitePositions(
			opt.Satellites, cx, cy, scale, orbSize,
			opt.OrbitRadius, opt.SatScale, opt.OrbitTiltDeg, opt.OrbitSpeed,
			evalT, opt.MaxVisibleSat, reduceMotion,
		)
		subSuffix := " · Subagent"
		if zh {
			subSuffix = " · 子代理"
		}
		for _, sp := range sats {
			if sp.item == nil {
				continue
			}
			it := *sp.item
			execSpec := agentColors(it.Executor, p.Dark)
			lbl := orbAgentShortName(it.Executor) + subSuffix
			if strings.Contains(it.Label, "#") {
				lbl = it.Label
			}
			// Radiate label outward from orbit center so it never overlaps the core orb or sibling satellites.
			pillW := float32(106)
			pillH := float32(20)
			dx := sp.x - cx
			lx := sp.x - pillW*0.5
			if dx > 22 {
				lx += 16
			} else if dx < -22 {
				lx -= 16
			}
			ly := sp.y + sp.ss*0.58 + 5
			if sp.y < cy {
				ly = sp.y - sp.ss*0.58 - pillH - 5
			}
			lx = clampF32(lx, 8, max(8, stageW-pillW-8))
			ly = clampF32(ly, 6, max(6, stageH-pillH-6))
			pillBg := p.PanelOpaque.Alpha(0.90)
			ui.Row(c.Key(fmt.Sprintf("%s-lbl-%d", key, sp.idx))).Absolute().Left(lx).Top(ly).
				Height(pillH).Padding(0, 6, 0, 5).Gap(4).Radius(999).AlignItems(ui.Center).
				Background(pillBg).Border(1, execSpec.Acc.Alpha(0.35)).IgnoreInput(true).Children(func() {
				runtimeLogoTinted(c, it.Executor, 11, execSpec.LogoMono)
				ui.Text(c, lbl).FontSize(10).FontWeight(600).TextColor(p.Text).SingleLine()
			})
		}
	})
	return stage
}

// stackedSubagentLogos renders the compact overlapping executor ailogo circles (max 3, or 2 + "+N")
// used in the Running Capsule, Titlebar Running Capsule, and Sidebar (Spec 11.7 / S2 / S3 / S6).
func stackedSubagentLogos(c *ui.Context, p palette, key string, subs []satOrbSpec, badgeSize float32, maxIcons int) {
	if len(subs) == 0 {
		return
	}
	if maxIcons < 2 {
		maxIcons = 3
	}
	showN := len(subs)
	overflow := 0
	if len(subs) > maxIcons {
		showN = maxIcons - 1
		overflow = len(subs) - showN
	}
	ui.Row(c.Key(key)).AlignItems(ui.Center).Shrink(0).Children(func() {
		for i := 0; i < showN; i++ {
			sub := subs[i]
			spec := agentColors(sub.Executor, p.Dark)
			ringCol := satStatusColor(p.Dark, sub.Status, spec.Acc)
			slot := ui.Box(c).Size(badgeSize, badgeSize).Radius(badgeSize*0.5).Center().Shrink(0).
				Background(spec.Tile).Border(1.2, ringCol)
			if i > 0 {
				slot.Margin(0, 0, 0, -badgeSize*0.26)
			}
			slot.Children(func() {
				runtimeLogoTinted(c, sub.Executor, badgeSize*0.62, spec.LogoMono)
			})
		}
		if overflow > 0 {
			ov := ui.Box(c).Height(badgeSize).MinWidth(badgeSize).Padding(0, 4).Radius(badgeSize*0.5).Center().Shrink(0).
				Margin(0, 0, 0, -badgeSize*0.22).Background(p.PanelOpaque).Border(1.2, p.BorderStrong)
			ov.Children(func() {
				ui.Text(c, fmt.Sprintf("+%d", overflow)).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(max(float32(8.5), badgeSize*0.52)).FontWeight(650).TextColor(p.Text).SingleLine()
			})
		}
	})
}
