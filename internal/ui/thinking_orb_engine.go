package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"akivli/internal/domain"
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

// agentOrbOpts configures the Section 11 parameterized Thinking Orb widget.
type agentOrbOpts struct {
	Effort        domain.EffortLevel
	Dark          bool
	ReduceMotion  bool
	DisableAura   bool
	StartMark     bool // true: start from Logo mark before blooming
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
	// with UseFixedTime and 0 < MorphU < 1, the orb shows MorphFrom re-forming into phase.
	MorphFrom orbPhase
	MorphU    float32
}

type agentOrbWidgetState struct {
	initialized bool
	agentID     string
	phase       orbPhase
	count       int
	simTime     float64
	phaseStart  time.Time
	lastTick    time.Time

	fromDots   [maxOrbDots]orbDotFrame
	curDots    [maxOrbDots]orbDotFrame
	morphStart time.Time

	slowFrames int
	lowLoad    bool

	// liveN is how many dots the last live (non-settled) frame painted; the settle
	// contraction animates exactly those dots into the brand mark.
	liveN int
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
	if rx <= 1 || ry <= 1 {
		return
	}
	steps := max(10, int(math.Abs(float64(sweepAng))*12))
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
	pt.StrokePath(&path, strokeW, col)
}

func paintOrbDashedRing(pt *ui.Painter, cx, cy, rad, strokeW float32, col ui.Color) {
	const segs = 12
	step := float32(thinkingLogosTwoPi / segs)
	for i := 0; i < segs; i++ {
		paintOrbArc(pt, cx, cy, rad, rad, float32(i)*step, step*0.48, strokeW, col)
	}
}

// agentOrb renders Akivili's Section 11 parameterized Thinking Orb (with optional orbiting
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
	targetCount := int(math.Round(float64(orbParticleBudgetBySize(coreSize)) * p.Dots))
	if targetCount < 12 {
		targetCount = 12
	}
	if targetCount > maxOrbDots {
		targetCount = maxOrbDots
	}

	st := ui.Local(el, "ak-orb-st", func() agentOrbWidgetState {
		startT := 0.0
		if !opt.StartMark {
			startT = p.MarkDwell + p.Morph + p.StateDwell*0.30
		}
		return agentOrbWidgetState{
			initialized: true,
			agentID:     p.Agent,
			phase:       phase,
			count:       targetCount,
			simTime:     startT,
		}
	})

	// Smooth magnetic cursor gravity spring (matches existing Thinking Logos interaction)
	var targetGX, targetGY, targetStr float32
	over := false
	if !reduceMotion && !opt.UseFixedTime {
		if host != (ui.Element{}) {
			px, py, isOver := host.PointerPosition()
			if isOver {
				over = true
				rad := max(size*0.5, 10)
				targetGX = clampF32((px-centerXInHost)/(rad*2.2), -1.35, 1.35)
				targetGY = clampF32((py-centerYInHost)/(rad*1.6), -1.35, 1.35)
				targetStr = 1.0
			}
		} else {
			px, py, isOver := el.PointerPosition()
			if isOver {
				over = true
				rad := max(size*0.5, 8)
				targetGX = clampF32((px-rad)/rad, -1.25, 1.25)
				targetGY = clampF32((py-rad)/rad, -1.25, 1.25)
				targetStr = 1.0
			}
		}
	}
	if isSettledOrbPhase(phase) {
		targetStr = 0 // settled marks are static; no hover gravity
	}
	springOpts := ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0.10, Precision: 0.008}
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
	if settledPhase {
		over = false
	}

	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		frameBegin := time.Now()
		cx := r.X + r.W*0.5
		cy := r.Y + r.H*0.5
		scale := min(r.W, r.H) * coreScale * 0.44
		if scale < 3 {
			return
		}

		now := pt.Now()
		if st.phaseStart.IsZero() {
			st.phaseStart = now
		}

		// Detect phase or agent switch -> trigger 520ms cross-morph (or 120ms opacity fade in ReduceMotion)
		if phase != st.phase || p.Agent != st.agentID || targetCount != st.count {
			prevPhase := st.phase
			if st.count > 0 {
				// Re-form from whatever is on screen right now (mid-morph included), so rapid
				// state changes redirect smoothly instead of jumping. New dots grow from the centre.
				st.fromDots = st.curDots
				for i := st.count; i < targetCount && i < maxOrbDots; i++ {
					st.fromDots[i] = orbDotFrame{r: 0.4, cr: st.curDots[0].cr, cg: st.curDots[0].cg, cb: st.curDots[0].cb}
				}
				st.morphStart = now
			} else {
				st.morphStart = time.Time{}
			}
			st.phaseStart = now
			if settledPhase {
				// Settled phases do not cross-morph; the contraction below replaces it,
				// starting from the last live frame.
				st.morphStart = time.Time{}
				if !isSettledOrbPhase(prevPhase) {
					st.fromDots = st.curDots
				}
			}
			if phase != prevPhase && phase != phaseIdle {
				if prevPhase == phaseIdle {
					st.simTime = 0
				} else if st.simTime >= p.MarkDwell*0.85 {
					st.simTime = p.MarkDwell + p.Morph
				}
			}
			st.phase = phase
			st.agentID = p.Agent
			st.count = targetCount
		}

		crossDur := time.Duration(p.CrossMorphMs) * time.Millisecond
		if crossDur <= 0 {
			crossDur = logoCrossMorphDur
		}
		if reduceMotion {
			crossDur = 0 // ReduceMotion: switch states directly
		}
		morphActive := false
		crossU := float32(1.0)
		if opt.UseFixedTime && opt.MorphU > 0 && opt.MorphU < 1 && !settledPhase {
			fp := resolveOrbParams(agentID, opt.MorphFrom, opt.Effort)
			var fromBuf [maxOrbDots]orbDotFrame
			fn := evalAgentOrbFrame(&fromBuf, fp, coreSize, opt.FixedTime, opt.FixedTime, opt.Dark, false, false, 0, 0, 0)
			st.fromDots = fromBuf
			for i := fn; i < maxOrbDots; i++ {
				st.fromDots[i] = orbDotFrame{r: 0.4}
			}
			raw := opt.MorphU
			crossU = raw * raw * (3.0 - 2.0*raw)
			morphActive = true
		} else if !st.morphStart.IsZero() && !opt.UseFixedTime {
			elapsed := now.Sub(st.morphStart)
			if elapsed < crossDur {
				raw := clampF32(float32(elapsed)/float32(crossDur), 0, 1)
				crossU = raw * raw * (3.0 - 2.0*raw)
				morphActive = true
			} else {
				st.morphStart = time.Time{}
			}
		}

		phaseElapsed := now.Sub(st.phaseStart).Seconds()
		if opt.UseFixedTime {
			phaseElapsed = max(0.0, opt.FixedTime)
		}

		// Settled phases drop cleanly to 0 FPS once complete (Spec 11.5)
		settled := settledPhase
		if phase == phaseIdle {
			settled = true
		} else if phase == phaseDone && phaseElapsed >= orbDoneSettleSec {
			settled = true
		} else if phase == phaseInterrupted && phaseElapsed >= orbInterruptFallSec {
			settled = true
		}

		shouldRun := animate && !settled && !opt.UseFixedTime
		if !reduceMotion && !opt.UseFixedTime {
			if !st.lastTick.IsZero() {
				dt := now.Sub(st.lastTick).Seconds()
				if dt > 0 && dt < 0.25 {
					if shouldRun {
						st.simTime += dt
					} else if over {
						st.simTime += dt * 0.75
					}
				}
			}
			if shouldRun || over || morphActive {
				st.lastTick = now
				fps := float32(36)
				if size <= 22 && !over && !morphActive {
					fps = 28
				} else if over || gs > 0.04 || morphActive {
					fps = 60
				}
				pt.AnimationFrameRate(fps)
			} else {
				st.lastTick = time.Time{}
			}
		} else if morphActive && !opt.UseFixedTime {
			pt.AnimationFrameRate(36)
		}

		evalT := st.simTime
		if opt.UseFixedTime {
			evalT = opt.FixedTime
		}

		hoverYaw := float64(gx) * 0.42 * float64(gs)
		hoverTilt := -float64(gy) * 0.34 * float64(gs)

		var targetDots [maxOrbDots]orbDotFrame
		n := 0
		if settledPhase {
			// Contract the last live frame toward the centre (ease-out spring, ≤360ms) while the
			// brand mark fades in on top; nothing is painted once the spring has landed.
			if settleK < 0.995 && st.liveN > 0 {
				k := 1 - settleK
				for i := 0; i < st.liveN; i++ {
					d := st.fromDots[i]
					d.nx *= k
					d.ny *= k
					d.r *= 0.6 + 0.4*k
					d.a *= k
					targetDots[i] = d
				}
				n = st.liveN
			}
		} else {
			n = evalAgentOrbFrame(&targetDots, p, coreSize, evalT, phaseElapsed, opt.Dark, reduceMotion, st.lowLoad, hoverYaw, hoverTilt, 0)
			st.liveN = n
		}

		swirl := float32(0)
		if morphActive && !reduceMotion {
			swirl = float32(math.Sin(float64(crossU)*math.Pi) * 0.22)
		}
		cosSw := float32(math.Cos(float64(swirl)))
		sinSw := float32(math.Sin(float64(swirl)))

		for i := 0; i < n; i++ {
			d := targetDots[i]
			if morphActive && !settledPhase {
				a := st.fromDots[i]
				if reduceMotion {
					d.a *= crossU
				} else {
					nx := a.nx + (d.nx-a.nx)*crossU
					ny := a.ny + (d.ny-a.ny)*crossU
					nz := a.z + (d.z-a.z)*crossU
					d = orbDotFrame{
						nx: nx*cosSw + nz*sinSw,
						ny: ny,
						z:  -nx*sinSw + nz*cosSw,
						r:  a.r + (d.r-a.r)*crossU,
						a:  a.a + (d.a-a.a)*crossU,
						cr: a.cr + (d.cr-a.cr)*crossU,
						cg: a.cg + (d.cg-a.cg)*crossU,
						cb: a.cb + (d.cb-a.cb)*crossU,
						hl: a.hl + (d.hl-a.hl)*crossU,
					}
				}
			}
			// Magnetic cursor gravity plume
			if gs > 0.004 && !reduceMotion {
				dx := clampF32(gx, -1.25, 1.25) - d.nx
				dy := clampF32(gy, -1.25, 1.25) - d.ny
				pull := gs * 0.28 / (0.36 + (dx*dx+dy*dy)*1.25)
				d.nx += dx * pull
				d.ny += dy * pull
			}
			st.curDots[i] = d
		}

		// Brand radial aura behind core orb (coreSize >= 24, disabled in lowLoad)
		aura := p.Aura
		if settledPhase {
			aura *= float64(1 - settleK) // settled marks carry no glow
		}
		if !st.lowLoad && !opt.DisableAura && aura > 0.001 && coreSize >= 24 {
			auraCol := p.Primary
			if !opt.Dark {
				auraCol = p.PrimaryLight
			}
			paintOrbAura(pt, cx, cy, scale, auraCol, aura)
		}

		if !hasSat {
			paintOrbDotBuffer(pt, st.curDots[:n], cx, cy, scale, p.Glow, st.lowLoad)
		} else {
			sats, overflow := computeSatellitePositions(
				opt.Satellites, cx, cy, scale, min(r.W, r.H),
				orbitRadius, satScale, orbitTilt, orbitSpeed, evalT, maxVis, reduceMotion,
			)
			drawOneSat := func(sp satComputedPos) {
				// Subtle elliptical orbital trail behind each satellite (disabled in ReduceMotion)
				if trail > 0 && !reduceMotion && !st.lowLoad {
					trailCol := ui.RGBA(255, 255, 255, 0.12*trail)
					if !opt.Dark {
						trailCol = ui.RGBA(28, 24, 56, 0.12*trail)
					}
					rx := scale * orbitRadius
					ry := rx * float32(math.Cos(orbitTilt*math.Pi/180.0)*0.9)
					paintOrbArc(pt, cx, cy, rx, ry, float32(sp.ang-0.5*float64(trail)), float32(0.5*float64(trail)), max(float32(1), sp.ss*0.08), trailCol)
				}
				if sp.item == nil {
					// "+N" overflow bead with crisp frosted backdrop so count stays legible over core particles
					beadBg := ui.RGBA(22, 19, 44, 0.88)
					beadBorder := ui.RGBA(255, 255, 255, 0.34)
					if !opt.Dark {
						beadBg = ui.RGBA(255, 255, 255, 0.92)
						beadBorder = ui.RGBA(28, 24, 56, 0.28)
					}
					var bg ui.Path
					pt.FillPath(bg.Circle(sp.x, sp.y, sp.ss*0.48), beadBg)
					paintOrbArc(pt, sp.x, sp.y, sp.ss*0.48, sp.ss*0.48, 0, float32(thinkingLogosTwoPi), 1.2, beadBorder)
					_ = overflow
					return
				}
				it := *sp.item
				satPhase, satT := it.Phase, evalT+float64(sp.idx)*1.7
				if isSettledOrbPhase(satPhase) {
					// Stopped subagents: a round, static brand dome; the status ring carries the state.
					satPhase, satT = phaseIdle, 0
				}
				spParams := resolveOrbParams(it.Executor, satPhase, domain.EffortDefault)
				spParams.Aura = 0
				spParams.Glow = 0.15
				execPrim := spParams.Primary
				if !opt.Dark {
					execPrim = spParams.PrimaryLight
				}
				if st.lowLoad {
					// Auto-throttle fallback: 6px solid executor dot (Spec 11.10)
					var dot ui.Path
					pt.FillPath(dot.Circle(sp.x, sp.y, 3), execPrim)
				} else {
					var sBuf [maxOrbDots]orbDotFrame
					sn := evalAgentOrbFrame(&sBuf, spParams, sp.ss, satT, 2.0, opt.Dark, reduceMotion, false, 0, 0, satMaxOrbDots)
					paintOrbDotBuffer(pt, sBuf[:sn], sp.x, sp.y, sp.ss*0.44, spParams.Glow, false)
				}
				if opt.StatusRing {
					ringCol := satStatusColor(opt.Dark, it.Status, execPrim)
					ringW := clampF32(sp.ss*0.05, 1.0, 2.5)
					rad := sp.ss * 0.56
					switch it.Status {
					case satRun:
						ang := float32(sp.idx)
						if !reduceMotion {
							ang += float32(evalT * 3.0)
						}
						paintOrbArc(pt, sp.x, sp.y, rad, rad, ang, float32(math.Pi*1.3), ringW, ringCol)
					case satQueued:
						paintOrbDashedRing(pt, sp.x, sp.y, rad, ringW, ringCol)
					default:
						paintOrbArc(pt, sp.x, sp.y, rad, rad, 0, float32(thinkingLogosTwoPi), ringW, ringCol)
					}
				}
			}

			// Back-to-front depth occlusion: rear satellites -> core orb -> front satellites
			for _, sp := range sats {
				if sp.z < 0 {
					drawOneSat(sp)
				}
			}
			paintOrbDotBuffer(pt, st.curDots[:n], cx, cy, scale, p.Glow, st.lowLoad)
			for _, sp := range sats {
				if sp.z >= 0 {
					drawOneSat(sp)
				}
			}
		}

		// Auto-throttle guard (Spec 11.10): 30 consecutive frames > 4ms -> lowLoad mode
		if !opt.UseFixedTime {
			if float64(time.Since(frameBegin).Microseconds())/1000.0 > orbAutoThrottleMs {
				st.slowFrames++
				if st.slowFrames >= orbThrottleFrames {
					st.lowLoad = true
				}
			} else if st.slowFrames > 0 {
				st.slowFrames--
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
						ui.Text(c, fmt.Sprintf("+%d", overflow)).Font(defaultAppFont).FontFeatures("tnum").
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
				ui.Text(c, fmt.Sprintf("+%d", overflow)).Font(defaultAppFont).FontFeatures("tnum").
					FontSize(max(float32(8.5), badgeSize*0.52)).FontWeight(650).TextColor(p.Text).SingleLine()
			})
		}
	})
}
