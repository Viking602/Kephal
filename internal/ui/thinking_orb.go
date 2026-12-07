package ui

import (
	"math"
	"sort"
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// orbMode selects one of the 7 Thinking Logos 3D brand-particle animation states
// (ported from Thinking Logos, MIT, Enes Öztürk) plus the 0-FPS Idle Brand Logo dome.
type orbMode uint8

const (
	orbWorking    orbMode = iota // work:    Brand Logo <-> 3D Torus Knot with luminous traveling head (running/shell)
	orbThinking                  // assemble: Brand Logo <-> 3D Churning Sphere with floating outer halo (reasoning)
	orbSearching                 // scan:    Brand Logo <-> 13-arm Meridian Sphere with sweeping radar beam (search/read/grep)
	orbSolving                   // solve:   Brand Logo <-> 3D Rubik's Cube with live 90° slice rotations (test/build/plan)
	orbGenerating                // crystal: Brand Logo <-> Faceted 3D Crystal with glowing seam front (edit/write/composing)
	orbListening                 // wave:    Brand Logo <-> 3D Floating Harmonic Wave Field (web/mcp/subagent/listening)
	orbWaiting                   // wait:    Brand Logo <-> 9 Stacked Breathing Accordion Rings (queued/dispatching/approval)
	orbIdle                      // Rest 3D Brand Logo dome (strictly 0 FPS at rest, cursor gravity awake on hover)
)

const (
	maxLogoDots           = 340
	logoCrossMorphDur     = 520 * time.Millisecond
	thinkingLogosTwoPi    = math.Pi * 2.0
	thinkingLogosPhiAngle = math.Pi * (3.0 - 2.23606797749979)
)

// thinkingLogoSpec configures the brand silhouette, effort density/cadence, and theme shading.
type thinkingLogoSpec struct {
	Brand      string             // "openai" | "claude" | "gemini" | "antigravity" | ""
	Effort     domain.EffortLevel // tunes animation cadence (Low..Ultra)
	Dark       bool               // Light vs Dark fallback when Theme is zero
	Theme      palette            // active theme palette for theme-adaptive Kubai Line colors
	Monochrome bool               // true uses neutral ink rather than theme accent
	StartMark  bool               // retained for callsite compatibility
}

type rgbTint struct {
	r, g, b float64
}

func brandThinkingTint(brand string, dark, monochrome bool, fallback style.Color) rgbTint {
	if monochrome {
		return rgbTint{float64(fallback.R), float64(fallback.G), float64(fallback.B)}
	}
	var c style.Color
	switch brand {
	case "openai":
		if dark {
			c = style.Hex("#7EE0C3") // Thinking Logos mint emerald
		} else {
			c = style.Hex("#0B785D") // Crisp deep architectural emerald on #FFFFFF
		}
	case "claude":
		if dark {
			c = style.Hex("#E4825F") // Warm glowing Claude terracotta
		} else {
			c = style.Hex("#C2522D") // Rich architectural terracotta on #FFFFFF
		}
	case "gemini":
		if dark {
			c = style.Hex("#A58BF5") // Luminous Gemini amethyst
		} else {
			c = style.Hex("#5B4CE6") // Crisp royal amethyst-indigo on #FFFFFF
		}
	case "antigravity":
		if dark {
			c = style.Hex("#68AEFF") // Luminous cobalt-sky
		} else {
			c = style.Hex("#2157E2") // Crisp architectural deep cobalt on #FFFFFF
		}
	case "pi":
		if dark {
			c = style.Hex("#C084FC") // Luminous Pi orchid-violet
		} else {
			c = style.Hex("#7E22CE") // Crisp architectural violet on #FFFFFF
		}
	case "dim":
		if dark {
			c = style.Hex("#4ADE80") // Luminous Dim jade-mint
		} else {
			c = style.Hex("#15803D") // Crisp architectural jade on #FFFFFF
		}
	default:
		c = fallback
	}
	return rgbTint{float64(c.R), float64(c.G), float64(c.B)}
}

func rawCloudForBrand(brand string) []bakedLogoPoint {
	switch brand {
	case "openai":
		return bakedLogoOpenAI
	case "claude":
		return bakedLogoClaude
	case "gemini":
		return bakedLogoGemini
	case "antigravity":
		return bakedLogoAntigravity
	case "opencode":
		return bakedLogoOpenCode
	default:
		return bakedLogoAntigravity
	}
}

// logoCloudBinding holds an FPS-subsampled brand cloud and its precomputed
// angularly-matched Fibonacci-sphere seat map (matching Thinking Logos n6).
type logoCloudBinding struct {
	pts   []bakedLogoPoint
	seats []int
}

type logoBindingKey struct {
	brand string
	count int
}

var (
	logoBindingMu    sync.RWMutex
	logoBindingCache = map[logoBindingKey]*logoCloudBinding{}
)

func getLogoBinding(brand string, targetCount int) *logoCloudBinding {
	raw := rawCloudForBrand(brand)
	if len(raw) == 0 {
		return nil
	}
	n := targetCount
	if n > len(raw) {
		n = len(raw)
	}
	if n < 24 {
		n = min(24, len(raw))
	}
	key := logoBindingKey{brand: brand, count: n}

	logoBindingMu.RLock()
	if b, ok := logoBindingCache[key]; ok {
		logoBindingMu.RUnlock()
		return b
	}
	logoBindingMu.RUnlock()

	pts := raw[:n]
	seats := computeLogoSeats(pts)
	binding := &logoCloudBinding{pts: pts, seats: seats}

	logoBindingMu.Lock()
	logoBindingCache[key] = binding
	logoBindingMu.Unlock()
	return binding
}

// computeLogoSeats pairs each logo point with a Fibonacci-sphere index by matching
// polar angle atan2(y, x) so particles travel along short, untangled arcs during morphs.
func computeLogoSeats(pts []bakedLogoPoint) []int {
	n := len(pts)
	logoIdx := make([]int, n)
	sphereIdx := make([]int, n)
	logoAng := make([]float64, n)
	sphereAng := make([]float64, n)

	for i := 0; i < n; i++ {
		logoIdx[i] = i
		sphereIdx[i] = i
		logoAng[i] = math.Atan2(float64(pts[i].y), float64(pts[i].x))
		sx, sy, _ := fibSphere(i, n)
		sphereAng[i] = math.Atan2(sy, sx)
	}
	sort.Slice(logoIdx, func(a, b int) bool { return logoAng[logoIdx[a]] < logoAng[logoIdx[b]] })
	sort.Slice(sphereIdx, func(a, b int) bool { return sphereAng[sphereIdx[a]] < sphereAng[sphereIdx[b]] })

	seats := make([]int, n)
	for i := 0; i < n; i++ {
		seats[logoIdx[i]] = sphereIdx[i]
	}
	return seats
}

// logoParticleBudget chooses the particle count and dual-dwell cycle cadence for the
// widget size and effort tier: every cycle holds cleanly on the recognizable 3D Brand Logo
// (markDwell), morphs smoothly into the active 3D state (stateDwell), and morphs back.
func logoParticleBudget(size float32, effort domain.EffortLevel) (count int, speed, markDwell, stateDwell, morph float64) {
	// Cadence scales with thinking effort (matching Thinking Logos' intelligence slider):
	// lighter effort = brisker cycle & fewer dots; deeper effort = denser & more deliberate.
	switch domain.NormalizeEffortLevel(effort) {
	case domain.EffortLow:
		speed, markDwell, stateDwell, morph = 1.18, 1.55, 2.00, 0.85
	case domain.EffortHigh:
		speed, markDwell, stateDwell, morph = 0.96, 1.95, 2.85, 1.05
	case domain.EffortXHigh:
		speed, markDwell, stateDwell, morph = 0.90, 2.05, 3.15, 1.12
	case domain.EffortMax, domain.EffortUltra:
		speed, markDwell, stateDwell, morph = 0.84, 2.15, 3.40, 1.18
	default:
		speed, markDwell, stateDwell, morph = 1.04, 1.80, 2.45, 0.95
	}

	switch {
	case size <= 20:
		return 64, speed, markDwell, stateDwell, morph
	case size <= 26:
		return 96, speed, markDwell, stateDwell, morph
	case size <= 44:
		switch domain.NormalizeEffortLevel(effort) {
		case domain.EffortLow:
			return 112, speed, markDwell, stateDwell, morph
		case domain.EffortHigh:
			return 184, speed, markDwell, stateDwell, morph
		case domain.EffortXHigh:
			return 220, speed, markDwell, stateDwell, morph
		case domain.EffortMax, domain.EffortUltra:
			return 248, speed, markDwell, stateDwell, morph
		default:
			return 148, speed, markDwell, stateDwell, morph
		}
	case size <= 72:
		return 248, speed, markDwell, stateDwell, morph
	default:
		return 332, speed, markDwell, stateDwell, morph
	}
}

// ── Exact Thinking Logos Mathematical Primitives ──

func hash2D(x, y float64) float64 {
	v := math.Sin(x*12.9898+y*78.233) * 43758.5453
	return v - math.Floor(v)
}

func valueNoise2D(x, y float64) float64 {
	xi := math.Floor(x)
	yi := math.Floor(y)
	fx := x - xi
	fy := y - yi
	fx = fx * fx * (3.0 - 2.0*fx)
	fy = fy * fy * (3.0 - 2.0*fy)
	a := hash2D(xi, yi)
	b := hash2D(xi+1, yi)
	c := hash2D(xi, yi+1)
	d := hash2D(xi+1, yi+1)
	return a + (b-a)*fx + (c-a)*fy + (a-b-c+d)*fx*fy
}

func fibSphere(i, n int) (float64, float64, float64) {
	y := 1.0 - 2.0*(float64(i)+0.5)/float64(n)
	rad := math.Sqrt(max(0.0, 1.0-y*y))
	ang := float64(i) * thinkingLogosPhiAngle
	return rad * math.Cos(ang), y, rad * math.Sin(ang)
}

func angleDiff(a, b float64) float64 {
	return math.Atan2(math.Sin(a-b), math.Cos(a-b))
}

func clamp01F64(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func expoEaseInOut(e float64) float64 {
	if e <= 0 {
		return 0
	}
	if e >= 1 {
		return 1
	}
	if e < 0.5 {
		return math.Pow(2.0, 20.0*e-10.0) / 2.0
	}
	return (2.0 - math.Pow(2.0, -20.0*e+10.0)) / 2.0
}

func morphBlend(e, expo float64) float64 {
	s := e * e * e * (e*(e*6.0-15.0) + 10.0)
	return s + (expoEaseInOut(e)-s)*expo
}

func smoothVel(e, ramp float64) float64 {
	n := math.Min(0.49, math.Max(0.001, ramp))
	r := 1.0 / (1.0 - n)
	if e <= 0 {
		return 0
	}
	if e >= 1 {
		return 1
	}
	if e < n {
		l := e / n
		return r * n * (l*l*l - l*l*l*l*0.5)
	}
	if e > 1.0-n {
		l := (1.0 - e) / n
		return 1.0 - r*n*(l*l*l-l*l*l*l*0.5)
	}
	return r * (n*0.5 + (e - n))
}

type logoCycle struct {
	m     float64 // 1 = full recognizable Brand Logo, 0 = full 3D state shape
	turns float64
	workT float64 // [0, stateDwell] while actively inside the 3D state phase, -1 otherwise
	prog  float64 // [0, 1] progressive trace/crystallization cursor across morph-out -> stateDwell -> morph-back
	inAct bool    // true during active stateDwell (enables glowing traveling head)
	cycle float64
}

// evalLogoCycle drives a balanced 4-stage loop:
//  1. [0, markDwell):                       m = 1    (Brand Logo clearly held & breathing in 3D)
//  2. [markDwell, markDwell+morph):         m: 1→0   (Smooth morph: Brand Logo -> 3D State)
//  3. [markDwell+morph, +stateDwell):       m = 0    (Full 3D State animation)
//  4. [markDwell+morph+stateDwell, cycle):  m: 0→1   (Smooth morph: 3D State -> Brand Logo)
func evalLogoCycle(t, markDwell, stateDwell, morph, turns, settle, expo float64) logoCycle {
	cycle := markDwell + stateDwell + morph*2.0
	u := math.Mod(t, cycle)
	if u < 0 {
		u += cycle
	}
	// Stage 1: Crisp 3D Brand Logo hold
	if u < markDwell {
		return logoCycle{m: 1.0, turns: 0, workT: -1, prog: 0, inAct: false, cycle: cycle}
	}
	// Stage 2: Morph from Brand Logo (m=1) -> 3D State (m=0)
	afterMark := u - markDwell
	activeSpan := morph + stateDwell + morph*settle
	tf := turns * smoothVel(math.Min(1.0, afterMark/math.Max(0.001, activeSpan)), 0.22)
	if afterMark < morph {
		f := afterMark / morph
		return logoCycle{
			m:     morphBlend(1.0-f, expo),
			turns: tf,
			workT: -1,
			prog:  0.18 * f,
			inAct: false,
			cycle: cycle,
		}
	}
	// Stage 3: Full active 3D State dwell
	workT := afterMark - morph
	if workT < stateDwell {
		return logoCycle{
			m:     0.0,
			turns: tf,
			workT: workT,
			prog:  0.18 + 0.82*(workT/math.Max(0.001, stateDwell)),
			inAct: true,
			cycle: cycle,
		}
	}
	// Stage 4: Morph from 3D State (m=0) -> Brand Logo (m=1)
	ret := workT - stateDwell
	f := clamp01F64(ret / morph)
	return logoCycle{
		m:     morphBlend(f, expo),
		turns: tf,
		workT: -1,
		prog:  1.0,
		inAct: false,
		cycle: cycle,
	}
}

func logoInkWhite(depth01, edge float64) float64 {
	// Matching Thinking Logos Je(n, depth, edge): inkFar=0.60, inkSpan=0.50, inkRim=0.16
	return 0.60 - 0.50*depth01 - 0.16*(1.0-edge)
}

// ── Rubik's Cube Slice Engine for orbSolving (exact port of Pa, Na, a6, c6) ──

type rubikMove struct {
	axis int
	lo   float64
	hi   float64
	ang  float64
}

var rubikMovesCache = buildRubikMoves(6, 0.62)

func buildRubikMoves(count int, half float64) []rubikMove {
	moves := make([]rubikMove, count)
	step := 2.0 * half / 3.0
	for i := 0; i < count; i++ {
		axis := min(2, int(math.Floor(hash2D(float64(i), 2.3)*3.0)))
		lo := -half + step*float64(min(2, int(math.Floor(hash2D(float64(i), 5.9)*3.0))))
		dir := -1.0
		if hash2D(float64(i), 7.7) < 0.5 {
			dir = 1.0
		}
		moves[i] = rubikMove{axis: axis, lo: lo, hi: lo + step, ang: dir * (math.Pi * 0.5)}
	}
	return moves
}

func evalRubikTimeline(phase float64, moveCount int) ([6]float64, int) {
	var amt [6]float64
	total := float64(2 * moveCount)
	o := math.Mod(phase, total)
	if o < 0 {
		o += total
	}
	active := -1
	s := int(math.Floor(o))
	a := o - float64(s)
	t := math.Min(1.0, a/0.7)
	inv := 1.0 - t
	h := 1.0 - inv*inv*inv
	if s < moveCount {
		for d := 0; d < s; d++ {
			amt[d] = 1.0
		}
		amt[s] = h
		active = s
	} else {
		d := 2*moveCount - 1 - s
		if d >= 0 && d < moveCount {
			for v := 0; v < d; v++ {
				amt[v] = 1.0
			}
			amt[d] = 1.0 - h
			active = d
		}
	}
	return amt, active
}

func applyRubikMoves(x, y, z float64, moves []rubikMove, amt [6]float64, active int) (float64, float64, float64, bool) {
	isAct := false
	for u, mv := range moves {
		if amt[u] <= 0 {
			continue
		}
		var coord float64
		switch mv.axis {
		case 0:
			coord = x
		case 1:
			coord = y
		default:
			coord = z
		}
		if coord < mv.lo || coord >= mv.hi {
			continue
		}
		if u == active {
			isAct = true
		}
		ang := mv.ang * amt[u]
		ca, sa := math.Cos(ang), math.Sin(ang)
		switch mv.axis {
		case 0:
			ny := y*ca - z*sa
			z = y*sa + z*ca
			y = ny
		case 1:
			nx := x*ca + z*sa
			z = -x*sa + z*ca
			x = nx
		default:
			nx := x*ca - y*sa
			y = x*sa + y*ca
			x = nx
		}
	}
	return x, y, z, isAct
}

// ── Per-Particle Frame State & 7 Authentic State Generators ──

type logoDotFrame struct {
	nx, ny float32 // normalized screen-plane offset in [-1.25, 1.25] (ny positive downward)
	z      float32 // camera depth in [-1.1, 1.1]
	r      float32 // dot radius in CSS px
	white  float32 // Thinking Logos ink parameter (<0 = super highlight, 0 = full ink, 1 = faded)
	alpha  float32 // dot opacity in [0, 1]
	k      float32 // chroma saturation mix in [0, 1] (used by crystal crystallization front)
}

func computeDotScale(size float32, n int) float64 {
	// Calibrated so desktop 20..56px badges render individually crisp luminous particles
	// while 96..148px showcases match Thinking Logos' exact proportion.
	base := math.Pow(float64(size)/220.0, 0.56)
	densityComp := math.Sqrt(240.0 / float64(max(n, 32)))
	if densityComp < 0.86 {
		densityComp = 0.86
	}
	if densityComp > 1.26 {
		densityComp = 1.26
	}
	return base * densityComp
}

func rotateYawTilt(x, y, z, sinYaw, cosYaw, sinTilt, cosTilt float64) (nx, ny, nz float64) {
	d := x*cosYaw + z*sinYaw
	v := -x*sinYaw + z*cosYaw
	w := y*cosTilt - v*sinTilt
	nz = y*sinTilt + v*cosTilt
	return d, -w, nz // flip Y from math-up to screen-down
}

// evalThinkingLogoFrame computes the exact 3D particle state for all n dots of a brand logo
// in any of the 7 Thinking Logos modes + Idle Brand Logo dome.
func evalThinkingLogoFrame(
	out *[maxLogoDots]logoDotFrame,
	binding *logoCloudBinding,
	mode orbMode,
	t, markDwell, stateDwell, morph float64,
	size float32,
	hoverYaw, hoverTilt float64,
) int {
	if binding == nil {
		return 0
	}
	pts := binding.pts
	seats := binding.seats
	n := len(pts)
	if n > maxLogoDots {
		n = maxLogoDots
	}
	rScale := computeDotScale(size, n)
	const rMin = 0.36
	// Gentle living 3D sculptural sway while resting on the Brand Logo (m > 0)
	markYaw := 0.22 * math.Sin(t*1.55)
	markTilt := 0.09 * math.Cos(t*1.20)

	switch mode {
	case orbIdle:
		// Pure 3D Brand Logo dome facing forward cleanly (0 FPS at rest, tilts smoothly on hover)
		sinY, cosY := math.Sin(hoverYaw), math.Cos(hoverYaw)
		sinT, cosT := math.Sin(hoverTilt), math.Cos(hoverTilt)
		for i := 0; i < n; i++ {
			p := pts[i]
			nx, ny, nz := rotateYawTilt(float64(p.x), float64(p.y), float64(p.z), sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			r := math.Max(rMin, (0.58+1.36*depth)*rScale)
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(logoInkWhite(depth, float64(p.e))),
				alpha: 1.0,
				k:     1.0,
			}
		}

	case orbThinking:
		// assemble (u6): Brand Logo <-> 3D Thinking Orb with noise churn + floating halo particles
		cyc := evalLogoCycle(t, markDwell, stateDwell, morph, 1.0, 0.1, 0.3)
		d := cyc.m
		yaw := thinkingLogosTwoPi*cyc.turns + markYaw*d + hoverYaw
		tilt := 0.34*(1.0-d) + markTilt*d + hoverTilt
		sinY, cosY := math.Sin(yaw), math.Cos(yaw)
		sinT, cosT := math.Sin(tilt), math.Cos(tilt)
		flightFade := math.Sin(math.Pi * d)
		rBase := 0.56 - 0.08*d
		for i := 0; i < n; i++ {
			p := pts[i]
			sx, sy, sz := fibSphere(seats[i], n)
			rad := 0.92 * (1.0 + 0.09*(valueNoise2D(sx*2.0+t*0.7, sz*2.0)-0.5)*2.0)
			lx, ly, lz := float64(p.x), float64(p.y), float64(p.z)
			halo := 0.0
			if hash2D(float64(i), 6.7) < 0.12 {
				halo = d
				v := math.Sin(t*1.4 + hash2D(float64(i), 8.3)*thinkingLogosTwoPi)
				k := 1.0 + 0.16*(0.5+0.5*v)*halo
				lx *= k
				ly *= k
				lz += 0.65 * v * halo
			}
			hx := sx*rad + (lx-sx*rad)*d
			hy := sy*rad + (ly-sy*rad)*d
			hz := sz*rad + (lz-sz*rad)*d
			nx, ny, nz := rotateYawTilt(hx, hy, hz, sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			r := math.Max(rMin, (rBase+1.44*depth+0.20*halo)*rScale)
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(logoInkWhite(depth, float64(p.e)*d+(1.0-d))),
				alpha: float32(1.0 - 0.25*flightFade),
				k:     1.0,
			}
		}

	case orbSearching:
		// scan (r6): Brand Logo <-> 13-arm Meridian Sphere with sweeping luminous radar scan
		cyc := evalLogoCycle(t, markDwell, stateDwell, morph, 1.0, 0.1, 0.3)
		d := cyc.m
		v := 1.0 - d
		w := thinkingLogosTwoPi * cyc.turns
		yaw := w + markYaw*d + hoverYaw
		tilt := 0.34*v + markTilt*d + hoverTilt
		sinY, cosY := math.Sin(yaw), math.Cos(yaw)
		sinT, cosT := math.Sin(tilt), math.Cos(tilt)
		scanLon := w + math.Pi*0.5 + 1.05*math.Sin(t*0.85)
		const (
			sphereR   = 0.94
			poleEase  = 1.4
			arms      = 13
			armDepth  = 0.72
			scanWidth = 0.22
			dimBase   = 0.48
		)
		for i := 0; i < n; i++ {
			p := pts[i]
			seat := seats[i]
			sx, sy, sz := fibSphere(seat, n)
			signY := 1.0
			if sy < 0 {
				signY = -1.0
			}
			j := signY * math.Pow(math.Abs(sy), poleEase)
			denom := math.Sqrt(math.Max(1e-9, 1.0-sy*sy))
			scaleXZ := math.Sqrt(math.Max(0.0, 1.0-j*j)) / denom
			hx, hy, hz := sx*scaleXZ, j, sz*scaleXZ
			armMod := (seat % arms) % 3
			armW := 1.0
			if armMod == 1 {
				armW = 1.0 - armDepth*0.5
			} else if armMod == 2 {
				armW = 1.0 - armDepth
			}
			tx, ty, tz := hx*sphereR, hy*sphereR, hz*sphereR
			px := float64(p.x) + (tx-float64(p.x))*v
			py := float64(p.y) + (ty-float64(p.y))*v
			pz := float64(p.z) + (tz-float64(p.z))*v
			angD := angleDiff(math.Atan2(hz, hx), scanLon)
			scan := math.Exp(-(angD*angD)/scanWidth) * v
			nx, ny, nz := rotateYawTilt(px, py, pz, sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			r := math.Max(rMin, (0.50+1.40*depth*(armW*v+d)+1.35*scan)*rScale)
			white := logoInkWhite(depth, float64(p.e)*d+(1.0-d)) + 0.24*(1.0-armW)*v - 0.34*scan
			alpha := 1.0 - (1.0-dimBase)*v*(1.0-math.Min(1.0, scan))
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(white),
				alpha: float32(alpha),
				k:     1.0,
			}
		}

	case orbWorking:
		// work (s6): Brand Logo <-> 3D Torus Knot (wraps=3, knotTurns=2) with glowing traveling head
		cyc := evalLogoCycle(t, markDwell, stateDwell, morph, 0, 0.1, 0.3)
		w := cyc.m
		y := 1.0 - w
		yaw := (0.42+0.30*math.Sin(t*0.26))*y + markYaw*w + hoverYaw
		tilt := 0.42*y + markTilt*w + hoverTilt
		sinY, cosY := math.Sin(yaw), math.Cos(yaw)
		sinT, cosT := math.Sin(tilt), math.Cos(tilt)
		headPos := cyc.prog * float64(n)
		feather := math.Max(1.0, float64(n)*0.025)
		headWidth := math.Max(1.4, float64(n)*0.018)
		inDwell := cyc.inAct
		spin := t * 0.24
		cosSp, sinSp := math.Cos(spin), math.Sin(spin)
		for i := 0; i < n; i++ {
			p := pts[i]
			seat := float64(seats[i])
			ang := seat / float64(n) * thinkingLogosTwoPi
			ringR := 0.62 + 0.30*math.Cos(2.0*ang)
			qx := ringR * math.Cos(3.0*ang)
			qy := 0.30 * math.Sin(2.0*ang)
			qz := ringR * math.Sin(3.0*ang)
			fx := qx*cosSp + qz*sinSp
			fz := -qx*sinSp + qz*cosSp
			px := float64(p.x) + (fx-float64(p.x))*y
			py := float64(p.y) + (qy-float64(p.y))*y
			pz := float64(p.z) + (fz-float64(p.z))*y
			vis := 0.16 + 0.84*clamp01F64((headPos-seat)/feather)
			head := 0.0
			if inDwell {
				diff := (seat - headPos) / headWidth
				head = math.Exp(-(diff * diff))
			}
			nx, ny, nz := rotateYawTilt(px, py, pz, sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			r := math.Max(rMin, ((0.50*w+0.72*y)+1.48*depth+1.25*head*y)*rScale)
			white := logoInkWhite(depth, float64(p.e)*w+(1.0-w)) - 0.42*head*y
			alpha := 1.0 - (1.0-vis)*y
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(white),
				alpha: float32(alpha),
				k:     1.0,
			}
		}

	case orbSolving:
		// solve (f6): Brand Logo <-> 3D Rubik's Cube undergoing 6 real 90° face-slice rotations
		cyc := evalLogoCycle(t, markDwell, stateDwell, morph, 1.0, 0.1, 0.3)
		w := cyc.m
		y := 1.0 - w
		yaw := thinkingLogosTwoPi*cyc.turns + markYaw*w + hoverYaw
		tilt := 0.36*y + markTilt*w + hoverTilt
		sinY, cosY := math.Sin(yaw), math.Cos(yaw)
		sinT, cosT := math.Sin(tilt), math.Cos(tilt)
		const (
			cubeHalf  = 0.62
			moveCount = 6
		)
		cProg := 0.0
		if cyc.workT >= 0 {
			cProg = clamp01F64(cyc.workT / math.Max(0.001, stateDwell))
		}
		amt, activeMove := evalRubikTimeline(cProg*float64(2*moveCount), moveCount)
		for i := 0; i < n; i++ {
			p := pts[i]
			sx, sy, sz := fibSphere(seats[i], n)
			mAbs := math.Max(math.Abs(sx), math.Max(math.Abs(sy), math.Abs(sz)))
			if mAbs < 1e-6 {
				mAbs = 1.0
			}
			cx := sx / mAbs * cubeHalf
			cy := sy / mAbs * cubeHalf
			cz := sz / mAbs * cubeHalf
			rx, ry, rz, isAct := applyRubikMoves(cx, cy, cz, rubikMovesCache, amt, activeMove)
			px := float64(p.x) + (rx-float64(p.x))*y
			py := float64(p.y) + (ry-float64(p.y))*y
			pz := float64(p.z) + (rz-float64(p.z))*y
			nx, ny, nz := rotateYawTilt(px, py, pz, sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			actBoost := 0.0
			actInk := 0.0
			if isAct {
				actBoost = 0.34 * y
				actInk = 0.14 * y
			}
			r := math.Max(rMin, ((0.50*w+0.58*y)+1.40*depth+actBoost)*rScale)
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(logoInkWhite(depth, float64(p.e)*w+(1.0-w)) - actInk),
				alpha: 1.0,
				k:     1.0,
			}
		}

	case orbListening:
		// wave (d6): Brand Logo <-> 3D Floating Harmonic Wave Field
		cyc := evalLogoCycle(t, markDwell, stateDwell, morph, 0, 0.1, 0.3)
		d := cyc.m
		v := 1.0 - d
		yaw := 0.42*math.Sin(t*0.55)*v + markYaw*d + hoverYaw
		tilt := 0.26*v + markTilt*d + hoverTilt
		sinY, cosY := math.Sin(yaw), math.Cos(yaw)
		sinT, cosT := math.Sin(tilt), math.Cos(tilt)
		for i := 0; i < n; i++ {
			p := pts[i]
			sx, sy, sz := fibSphere(seats[i], n)
			wv := math.Sin(sx*3.1-t*1.9)*0.62 + math.Sin(sx*6.7+t*1.9*0.55)*0.38
			amp := 1.0 + 0.52*wv
			lump := 1.0 + 0.12*(valueNoise2D(sx*2.0+t*0.35, sz*2.0)-0.5)*2.0
			tx := sx * 1.12 * lump
			ty := sy * 0.50 * lump * amp
			tz := sz * 1.12 * lump
			px := float64(p.x) + (tx-float64(p.x))*v
			py := float64(p.y) + (ty-float64(p.y))*v
			pz := float64(p.z) + (tz-float64(p.z))*v
			nx, ny, nz := rotateYawTilt(px, py, pz, sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			loud := clamp01F64(wv*0.5 + 0.5)
			r := math.Max(rMin, ((0.50*d+0.58*v)+1.44*depth+0.32*loud*v)*rScale)
			white := logoInkWhite(depth, float64(p.e)*d+(1.0-d)) - 0.16*loud*v
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(white),
				alpha: 1.0,
				k:     1.0,
			}
		}

	case orbWaiting:
		// wait (p6): Brand Logo <-> 9 Stacked Breathing Accordion Rings
		cyc := evalLogoCycle(t, markDwell, stateDwell, morph, 0, 0.1, 0.3)
		d := cyc.m
		v := 1.0 - d
		yaw := 0.22*math.Sin(t*0.30)*v + markYaw*d + hoverYaw
		tilt := 0.42*v + markTilt*d + hoverTilt
		sinY, cosY := math.Sin(yaw), math.Cos(yaw)
		sinT, cosT := math.Sin(tilt), math.Cos(tilt)
		const rings = 9
		perRing := math.Ceil(float64(n) / float64(rings))
		breathe := math.Sin(t * 0.75)
		height := 1.50 * (1.0 + 0.20*breathe)
		wide := 0.82 * (1.0 - 0.20*0.72*breathe)
		spin := t * 0.16
		for i := 0; i < n; i++ {
			p := pts[i]
			seat := seats[i]
			ringIdx := seat % rings
			u := float64(ringIdx)/float64(rings-1) - 0.5
			taper := math.Cos(u * math.Pi * 0.78)
			rad := wide * taper
			ang := math.Floor(float64(seat)/float64(rings))/perRing*thinkingLogosTwoPi + spin
			tx := math.Cos(ang) * rad
			ty := u * height
			tz := math.Sin(ang) * rad
			px := float64(p.x) + (tx-float64(p.x))*v
			py := float64(p.y) + (ty-float64(p.y))*v
			pz := float64(p.z) + (tz-float64(p.z))*v
			nx, ny, nz := rotateYawTilt(px, py, pz, sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			loud := clamp01F64(taper)
			r := math.Max(rMin, ((0.50*d+0.58*v)+1.40*depth+0.26*loud*v)*rScale)
			white := logoInkWhite(depth, float64(p.e)*d+(1.0-d)) - 0.12*loud*v
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(white),
				alpha: 1.0,
				k:     1.0,
			}
		}

	case orbGenerating:
		// crystal (k6): Brand Logo <-> Faceted 3D Octahedral Crystal with luminous crystallization seam
		cyc := evalLogoCycle(t, markDwell, stateDwell, morph, 0, 0.1, 0.3)
		w := cyc.m
		y := 1.0 - w
		yaw := (0.50+0.24*math.Sin(t*0.32))*y + markYaw*w + hoverYaw
		tilt := 0.20*y + markTilt*w + hoverTilt
		sinY, cosY := math.Sin(yaw), math.Cos(yaw)
		sinT, cosT := math.Sin(tilt), math.Cos(tilt)
		const crystalR = 0.94
		spin := t * 0.30
		cosSp, sinSp := math.Cos(spin), math.Sin(spin)
		front := cyc.prog
		inDwell := cyc.inAct
		const (
			feather   = 0.035
			headWidth = 0.016
		)
		for i := 0; i < n; i++ {
			p := pts[i]
			seat := seats[i]
			sx, sy, sz := fibSphere(seat, n)
			l1 := math.Max(1e-6, math.Abs(sx)+math.Abs(sy)+math.Abs(sz))
			cx := sx / l1 * crystalR
			cy := sy / l1 * crystalR
			cz := sz / l1 * crystalR
			rank := float64(seat) / float64(n)
			lit := clamp01F64((front - rank) / feather)
			head := 0.0
			if inDwell {
				diff := (rank - front) / headWidth
				head = math.Exp(-(diff * diff))
			}
			kx := cx*cosSp + cz*sinSp
			kz := -cx*sinSp + cz*cosSp
			px := float64(p.x) + (kx-float64(p.x))*y
			py := float64(p.y) + (cy-float64(p.y))*y
			pz := float64(p.z) + (kz-float64(p.z))*y
			nx, ny, nz := rotateYawTilt(px, py, pz, sinY, cosY, sinT, cosT)
			depth := clamp01F64((nz + 1.0) * 0.5)
			unlit := (1.0 - lit) * y
			r := math.Max(rMin, ((0.50*w+0.58*y)+1.40*depth+1.15*head*y)*rScale)
			white := logoInkWhite(depth, float64(p.e)*w+(1.0-w)) + 0.30*unlit - 0.42*head*y
			chroma := math.Max(1.0-unlit, math.Min(1.0, head*1.35)*y)
			out[i] = logoDotFrame{
				nx:    float32(nx),
				ny:    float32(ny),
				z:     float32(nz),
				r:     float32(r),
				white: float32(white),
				alpha: 1.0,
				k:     float32(chroma),
			}
		}
	}
	return n
}

// shadeThinkingDot implements Thinking Logos' light/dark brand-tinted ink shading (Pi + e6)
// with crisp highlight accentuation when white < 0 (radar scan, knot head, crystal seam).
func shadeThinkingDot(tint rgbTint, white, k float32, dark bool) style.Color {
	w := float64(white)
	spec := 0.0
	if w < 0 {
		spec = math.Min(1.0, -w*2.2)
		w = 0
	} else if w > 1 {
		w = 1
	}
	kf := clamp01F64(float64(k))
	t := w
	if dark {
		t = 1.0 - w
	}

	channel := func(base float64) uint8 {
		var u, s float64
		if dark {
			u = base * t
			s = 255.0 * t
		} else {
			u = 255.0 + (base-255.0)*(1.0-t)
			// Keep unlit crystal neutral facets sleek architectural silver-pearl on #FFFFFF (never muddy charcoal)
			s = 255.0 - (255.0-148.0)*(1.0-t)
		}
		v := s + (u-s)*kf
		if spec > 0 {
			if dark {
				v += (255.0 - v) * spec * 0.38
			} else {
				v *= 1.0 - spec*0.24
			}
		}
		if v < 0 {
			return 0
		}
		if v > 255 {
			return 255
		}
		return uint8(math.Round(v))
	}

	return style.RGB(channel(tint.r), channel(tint.g), channel(tint.b))
}

type thinkingLogoWidgetState struct {
	initialized bool
	mode        orbMode
	prevMode    orbMode
	simTime     float64
	lastTick    time.Time
	morphStart  time.Time
	lastUsed    time.Time
}

var (
	thinkingLogoStateMu sync.Mutex
	thinkingLogoStates  = map[string]*thinkingLogoWidgetState{}
)

func getThinkingLogoState(key string, initMode orbMode) *thinkingLogoWidgetState {
	if key == "" {
		return &thinkingLogoWidgetState{
			initialized: true,
			mode:        initMode,
			prevMode:    initMode,
		}
	}
	now := time.Now()
	thinkingLogoStateMu.Lock()
	defer thinkingLogoStateMu.Unlock()
	if st, ok := thinkingLogoStates[key]; ok {
		st.lastUsed = now
		return st
	}
	if len(thinkingLogoStates) > 256 {
		for k, v := range thinkingLogoStates {
			if now.Sub(v.lastUsed) > 30*time.Second {
				delete(thinkingLogoStates, k)
			}
		}
	}
	st := &thinkingLogoWidgetState{
		initialized: true,
		mode:        initMode,
		prevMode:    initMode,
		lastUsed:    now,
	}
	thinkingLogoStates[key] = st
	return st
}

// thinkingLogoOrb renders Kephal's Theme-Adaptive Animated Kubai Line status icon
// (zero particles): each semantic orbMode maps to a crisp multi-layer Kubai Line vector
// glyph tinted dynamically from the active theme palette with smooth cross-mode transitions
// and strict 0 FPS at rest / ReduceMotion.
func thinkingLogoOrb(
	key string,
	mode orbMode,
	size float32,
	animate bool,
	spec thinkingLogoSpec,
	fallbackColor style.Color,
	host ui.Element,
	centerXInHost, centerYInHost float32,
) ui.Element {
	_ = host
	_ = centerXInHost
	_ = centerYInHost
	c := ui.Current()
	el := ui.Box().Key(key).Style(style.Width(size), style.Height(size), style.NoShrink(true))
	reduceMotion := spec.Theme.ReduceMotion || c.Preferences().ReduceMotion
	_, speed, _, _, _ := logoParticleBudget(size, spec.Effort)

	st := getThinkingLogoState(key, mode)

	// Subtle pointer hover lift / micro-tilt (strictly 0 FPS when untouched)
	springAnim := ui.Animation{Spring: ui.SpringOptions{Duration: 220 * time.Millisecond, Bounce: 0.08, Precision: 0.01}}
	gx := ui.NewAnimated(0, springAnim)
	gy := ui.NewAnimated(0, springAnim)
	gs := ui.NewAnimated(0, springAnim)
	if !reduceMotion {
		el.OnPointerMove(func(px, py float32) {
			rad := max(size*0.5, 8)
			gx.Set(clampF32((px-rad)/rad, -1, 1))
			gy.Set(clampF32((py-rad)/rad, -1, 1))
			gs.Set(1)
		}).OnHover(func(in bool) {
			if !in {
				gx.Set(0)
				gy.Set(0)
				gs.Set(0)
			}
		})
		ui.Effect(func() {
			_ = gx.Get()
			_ = gy.Get()
			_ = gs.Get()
			el.Repaint()
		})
	}

	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		const modeFadeDur = 340 * time.Millisecond
		now := pt.Now()
		rm := reduceMotion || pt.Preferences().ReduceMotion
		if mode != st.mode {
			if !rm {
				if !st.morphStart.IsZero() && st.prevMode != st.mode {
					if now.Sub(st.morphStart) >= modeFadeDur*40/100 {
						st.prevMode = st.mode
						st.morphStart = now
					}
				} else {
					st.prevMode = st.mode
					st.morphStart = now
				}
			} else {
				st.prevMode = mode
				st.morphStart = time.Time{}
			}
			st.mode = mode
		}

		morphActive := false
		rawMorphU := float32(1.0)
		if !rm && !st.morphStart.IsZero() && st.prevMode != st.mode {
			elapsed := now.Sub(st.morphStart)
			if elapsed < modeFadeDur {
				rawMorphU = clamp01(float32(elapsed) / float32(modeFadeDur))
				morphActive = true
			} else {
				st.prevMode = st.mode
				st.morphStart = time.Time{}
			}
		}

		isLive := animate && mode != orbIdle && !rm
		if isLive || morphActive {
			if !st.lastTick.IsZero() {
				dt := now.Sub(st.lastTick).Seconds()
				if dt > 0 && dt < 0.25 && isLive {
					st.simTime += dt * speed
				}
			}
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

		cols := resolveKubaiThemeColors(spec.Theme, spec.Dark, orbPhaseForOrbMode(mode))
		if spec.Monochrome && fallbackColor.A > 0 {
			cols = kubaiMotionColors{
				Primary:   fallbackColor,
				Secondary: fallbackColor.Alpha(0.75),
				Tint:      fallbackColor.Alpha(0.10),
			}
		}

		cx, cy := r.X+r.W*0.5, r.Y+r.H*0.5
		side := min(r.W, r.H)
		gsVal := clampF32(gs.Peek(), 0, 1)
		hoverScale := 1.0 + 0.05*gsVal
		hoverRot := gx.Peek() * 6.0 * gsVal
		hoverDY := gy.Peek() * 1.2 * gsVal

		drawKindStyled := func(m orbMode, alpha, scaleMul, dyPx, rotDeg float32) {
			if alpha <= 0.01 {
				return
			}
			sc := hoverScale * scaleMul
			pt.Transform(ui.Translation(0, hoverDY+dyPx).Then(ui.Rotation(hoverRot+rotDeg)).Then(ui.Scaling(sc, sc)).Around(cx, cy), func() {
				paintKubaiMotionIcon(pt, kubaiKindForOrbMode(m), r, st.simTime, cols, alpha, isLive)
			})
		}

		if morphActive {
			outOp, outSc, outDY, outRot, inOp, inSc, inDY, inRot, pulse := kubaiMorphStageCurves(rawMorphU)
			if pulse > 0.02 {
				var halo ui.Path
				pt.FillPath(halo.Circle(cx, cy, side*(0.42+0.12*pulse)), cols.Primary.Alpha(0.11*pulse))
			}
			drawKindStyled(st.prevMode, outOp, outSc, outDY*side, outRot)
			drawKindStyled(st.mode, inOp, inSc, inDY*side, inRot)
		} else {
			drawKindStyled(st.mode, 1, 1, 0, 0)
		}
	})

	return el
}

// thinkingOrb provides a convenient compatibility wrapper around thinkingLogoOrb
// using neutral tint when no brand is specified.
func thinkingOrb(
	key string,
	mode orbMode,
	size float32,
	animate bool,
	dotColor style.Color,
	host ui.Element,
	orbCenterXInHost, orbCenterYInHost float32,
) ui.Element {
	return thinkingLogoOrb(key, mode, size, animate, thinkingLogoSpec{
		Brand:      "antigravity",
		Dark:       dotColor.R > 140 && dotColor.G > 140 && dotColor.B > 140,
		Monochrome: true,
		StartMark:  true,
	}, dotColor, host, orbCenterXInHost, orbCenterYInHost)
}

// heroOrbSquircle renders Kephal's theme-harmonious architectural squircle hosting the
// crisp vector brand mark (or Kephal v6 mark when brand is empty) with subtle theme tint
// and smooth hover micro-lift (zero particles, strictly 0 FPS at rest).
func heroOrbSquircle[P paletteValue](pal P, key string, boxSize float32, brand string) ui.Element {
	c := ui.Current()
	palFn := func() palette { return readPalette(pal) }
	palPeek := func() palette { return ui.Untrack(palFn) }
	rad := boxSize * 0.27

	box := ui.Box().Key(key).Group().Style(
		style.Width(boxSize),
		style.Height(boxSize),
		style.Radius(rad),
		style.Align(style.Center),
		style.Justify(style.Center),
		style.NoShrink(true),
		style.BorderWidth(1),
		style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := palFn()
			bg := p.SurfaceRaised
			border := p.Border
			if p.Dark {
				bg = p.PanelOpaque
				border = p.BorderStrong.Alpha(0.70)
			}
			cols := resolveKubaiThemeColors(p, p.Dark, phaseIdle)
			return style.Of(
				style.Background(bg),
				style.BorderColor(border),
				style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 14, Spread: 0, Color: p.Shadow.Alpha(0.55)}),
				style.Hover(
					style.BorderColor(cols.Primary.Alpha(0.55)),
					style.Shadow(style.BoxShadow{X: 0, Y: 8, Blur: 22, Spread: 0, Color: cols.Primary.Alpha(0.16)}),
				),
				p.TransitionAttr,
			)
		}),
	)
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := palPeek()
		cols := resolveKubaiThemeColors(p, p.Dark, phaseIdle)
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Stops: []ui.GradientStop{
				{Color: cols.Primary.Alpha(0.10), At: 0},
				{Color: cols.Secondary.Alpha(0.06), At: 1},
			},
		}, rad)
	})
	if reactivePal, ok := any(pal).(func() palette); ok && reactivePal != nil {
		ui.Effect(func() {
			_ = reactivePal()
			box.Repaint()
		})
	}
	markSz := boxSize * 0.50
	box.Children(func() {
		wrap := ui.Box().Style(
			style.Align(style.Center),
			style.Justify(style.Center),
			style.Dynamic(func() style.Attr {
				p := palFn()
				rm := p.ReduceMotion || c.Preferences().ReduceMotion
				if rm {
					return p.TransitionAttr
				}
				return style.Of(
					p.TransitionAttr,
					style.GroupHover(style.Scale(1.06)),
				)
			}),
		)
		wrap.Children(func() {
			if strings.TrimSpace(brand) == "" {
				kephalBrandMarkReactive(palFn, markSz*0.86)
				return
			}
			primaryCol := func() style.Color {
				p := palFn()
				return resolveKubaiThemeColors(p, p.Dark, phaseIdle).Primary
			}
			if hasBrandLogo(brand) {
				runtimeLogoTinted(brand, markSz, primaryCol)
				return
			}
			ui.Icon(kubai.Sparkles()).Style(
				style.Width(markSz),
				style.Height(markSz),
				style.FontSize(markSz),
				style.TextColor(primaryCol),
			)
		})
	})
	return box
}

// inferActiveOrbMode inspects the latest streaming entry of an active run to select
// the matching Thinking Logos state (Thinking / Searching / Working / Solving /
// Generating / Listening / Waiting).
func inferActiveOrbMode(history []domain.Entry, runID string, state domain.State) orbMode {
	if state == domain.Dispatching || state == domain.Queued {
		return orbWaiting
	}
	if runID == "" {
		return orbWorking
	}
	for i := len(history) - 1; i >= 0; i-- {
		e := history[i]
		if e.RunID != runID {
			continue
		}
		switch e.Kind {
		case "usage", "event", "diagnostic", "changes":
			continue
		case "plan":
			return orbSolving
		case "reasoning":
			if e.Status == "" || e.Status == "inProgress" || e.Status == "running" {
				return orbThinking
			}
		case "tool":
			if e.Status == "" || e.Status == "inProgress" || e.Status == "running" {
				return classifyActiveToolOrbMode(e)
			}
		case "assistant":
			if strings.TrimSpace(e.Text) != "" && e.Status != "completed" && e.Status != "failed" && e.Status != "interrupted" {
				return orbGenerating
			}
		}
		break
	}
	return orbWorking
}

func isWaitToolName(name string) bool {
	switch name {
	case "wait", "sleep", "collab:wait", "wait_agent", "subagent_wait", "functions.wait":
		return true
	}
	if !strings.HasSuffix(name, "subagent_wait") {
		return false
	}
	tool, ok := workspaceMCPToolName(name)
	return ok && tool == "subagent_wait"
}

func classifyActiveToolOrbMode(e domain.Entry) orbMode {
	title := strings.ToLower(strings.TrimSpace(e.Title))
	switch {
	case isWaitToolName(title):
		return orbWaiting
	case strings.Contains(title, "search"), strings.Contains(title, "grep"), strings.Contains(title, "glob"),
		strings.Contains(title, "find"), strings.Contains(title, "read"), strings.Contains(title, "list"),
		strings.Contains(title, "view_file"), strings.Contains(title, "ls"), strings.Contains(title, "image"):
		return orbSearching
	case strings.Contains(title, "web"), strings.Contains(title, "fetch"), strings.Contains(title, "browser"),
		strings.Contains(title, "mcp"), strings.Contains(title, "subagent"), strings.Contains(title, "agent"),
		strings.Contains(title, "delegate"), strings.Contains(title, "listen"), strings.Contains(title, "audio"):
		return orbListening
	case strings.Contains(title, "edit"), strings.Contains(title, "write"), strings.Contains(title, "patch"),
		strings.Contains(title, "replace"), strings.Contains(title, "create"), strings.Contains(title, "generate"),
		strings.Contains(title, "file change"):
		return orbGenerating
	case strings.Contains(title, "plan"), strings.Contains(title, "todo"), strings.Contains(title, "solve"),
		strings.Contains(title, "test"), strings.Contains(title, "debug"), strings.Contains(title, "build"):
		return orbSolving
	}
	// Inspect shell commands (in either title or text) for search / read / edit / test / build cues
	combined := title + " " + strings.ToLower(e.Text)
	if strings.Contains(combined, "rg ") || strings.Contains(combined, "grep ") || strings.Contains(combined, "select-string") ||
		strings.Contains(combined, "get-childitem") || strings.Contains(combined, "get-content") ||
		strings.Contains(combined, "find ") || strings.Contains(combined, "cat ") {
		return orbSearching
	}
	if strings.Contains(combined, "go test") || strings.Contains(combined, "pytest") || strings.Contains(combined, "vitest") ||
		strings.Contains(combined, "npm test") || strings.Contains(combined, "pnpm test") || strings.Contains(combined, "cargo test") ||
		strings.Contains(combined, "go vet") || strings.Contains(combined, "go build") || strings.Contains(combined, "cargo build") {
		return orbSolving
	}
	return orbWorking
}
