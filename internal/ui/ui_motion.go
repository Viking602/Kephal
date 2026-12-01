package ui

import (
	"math"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"kephal/internal/ui/kubai"
)

const (
	disclosureOpenDur  = 240 * time.Millisecond
	disclosureCloseDur = 190 * time.Millisecond
	quotaRevealDur     = 280 * time.Millisecond
)

var disclosureOpenEase = ui.CubicBezier(0.22, 1.0, 0.36, 1.0)

func (s *desktop) reduceMotion(c *ui.Context) bool {
	return c.Preferences().ReduceMotion || s.prefs.ReduceMotion
}

func (s *desktop) upwardPopupTransition(c *ui.Context) ui.ElementTransition {
	if s.reduceMotion(c) || s.themeWave.active {
		return ui.ElementTransition{Duration: -1}
	}
	transition := motion.Toward(motion.Popup(), motion.Top)
	transition.Position = true
	return transition
}

// animatedDisclosureProgress evaluates a smooth 0..1 progress curve on host for
// collapsible panels and rotating chevrons. Settles strictly to 0 FPS at rest and
// snaps immediately under ReduceMotion or active theme-wave transitions.
func (s *desktop) animatedDisclosureProgress(host ui.Element, key string, open, reduceMotion bool) float32 {
	target := boolToF32(open)
	if reduceMotion || s.themeWave.active {
		return host.Jump(key, target)
	}
	dur := disclosureCloseDur
	ease := ui.EaseInOut
	if open {
		dur = disclosureOpenDur
		ease = disclosureOpenEase
	}
	return host.AnimateWith(key, target, dur, ease)
}

// animatedDisclosureBody renders a zero-flash height + opacity + Y-glide disclosure
// body controlled by a progress value previously evaluated on host.
// Using host's cached natural height prevents the classic 1-frame open height flash.
func (s *desktop) animatedDisclosureBody(c *ui.Context, host ui.Element, key string, open bool, prog float32, content func()) {
	if !open && prog <= 0.001 {
		return
	}
	clip := ui.Column(c.Key(key + "-clip")).FillWidth().Shrink(0)
	var inner ui.Element
	clip.Children(func() {
		inner = ui.Column(c.Key(key + "-inner")).FillWidth().Shrink(0)
		if prog < 0.999 {
			inner.Opacity(clamp01(prog * 1.45)).Translate(0, -(1-prog)*8)
		}
		inner.Children(content)
	})
	measuredH := ui.Local(host, key+"-h", func() *float32 { h := float32(0); return &h })
	if bh := inner.Bounds().H; bh > 0 {
		**measuredH = bh
	}
	if prog < 0.999 {
		clip.ClipY().Height(prog * **measuredH)
	}
}

// animatedDisclosureOn mounts a zero-gap smooth height/opacity disclosure anchored
// on an always-mounted parent host element. When closed and settled, it mounts no
// child element at all so parent flexbox Gap is never inflated.
func (s *desktop) animatedDisclosureOn(c *ui.Context, host ui.Element, key string, open, reduceMotion bool, content func()) float32 {
	prog := s.animatedDisclosureProgress(host, key+"-prog", open, reduceMotion)
	s.animatedDisclosureBody(c, host, key, open, prog, content)
	return prog
}

// animatedDisclosure renders a self-hosted disclosure (suitable inside zero-gap
// containers such as settingsFlatGroup).
func (s *desktop) animatedDisclosure(c *ui.Context, key string, open, reduceMotion bool, content func()) float32 {
	host := ui.Column(c.Key(key + "-host")).FillWidth().Shrink(0)
	prog := s.animatedDisclosureProgress(host, key+"-prog", open, reduceMotion)
	if open || prog > 0.001 {
		host.Children(func() {
			s.animatedDisclosureBody(c, host, key, open, prog, content)
		})
	}
	return prog
}

// localRevealAnim evaluates a deterministic directional slide+fade transition stored
// locally on host via ui.Local. First render initializes cleanly to settled state
// (0 extra frames); switching activeKey triggers a smooth ease-out glide.
func (s *desktop) localRevealAnim(c *ui.Context, host ui.Element, key, activeKey string, order int, dur time.Duration, reduceMotion bool) (float32, float32) {
	anim := ui.Local(host, key, func() *settingsRevealAnim {
		return &settingsRevealAnim{
			key:       activeKey,
			lastOrder: order,
		}
	})
	prog, dir, _ := (*anim).eval(c, activeKey, order, dur, reduceMotion, s.themeWave.active)
	return prog, dir
}

// quotaSpinnerIcon renders a smoothly rotating LoaderCircle while active and
// switches cleanly back to a static idleIcon (0 FPS) once settled.
func (s *desktop) quotaSpinnerIcon(c *ui.Context, host ui.Element, key string, size float32, col ui.Color, active bool, idleIcon *ui.SVG, reduceMotion bool) {
	start := ui.Local(host, key+"-spin", func() *time.Time { t := time.Time{}; return &t })
	if !active {
		**start = time.Time{}
		ui.Icon(c, idleIcon).FontSize(size).TextColor(col).Shrink(0)
		return
	}
	ic := ui.Icon(c, kubai.LoaderCircle()).FontSize(size).TextColor(col).Shrink(0)
	if reduceMotion || s.themeWave.active {
		return
	}
	now := c.Now()
	if (**start).IsZero() {
		**start = now
	}
	elapsedMs := float64(now.Sub(**start).Milliseconds())
	if elapsedMs < 0 {
		elapsedMs = 0
	}
	angle := float32(math.Mod(elapsedMs, 900.0) / 900.0 * 360.0)
	ic.Rotate(angle)
	c.AnimationFrame()
}

// quotaQueryShimmerBarOn renders a compact 3px indeterminate sweeping accent bar
// wrapped in a smooth height disclosure while a provider quota query is in flight.
// Runs paint-only at 30 FPS while active and settles strictly to 0 FPS when done.
func (s *desktop) quotaQueryShimmerBarOn(c *ui.Context, host ui.Element, p palette, key string, active, reduceMotion bool, topPad, bottomPad float32) {
	start := ui.Local(host, key+"-shimmer-start", func() *time.Time { t := time.Time{}; return &t })
	if active {
		if (**start).IsZero() {
			**start = c.Now()
		}
	} else {
		**start = time.Time{}
	}
	s.animatedDisclosureOn(c, host, key+"-shimmer-fold", active, reduceMotion, func() {
		wrap := ui.Box(c).FillWidth().Padding(topPad, 0, bottomPad, 0).Shrink(0)
		wrap.Children(func() {
			track := ui.Box(c.Key(key + "-shimmer-track")).FillWidth().Height(3).Shrink(0)
			startAt := **start
			isActive := active
			rm := reduceMotion || s.themeWave.active
			accent := p.Accent
			trackCol := p.Accent.Alpha(0.14)
			if p.Dark {
				trackCol = p.Accent.Alpha(0.18)
			}
			track.Draw(func(pt *ui.Painter, r ui.Rect) {
				if r.W <= 1 || r.H <= 0.5 {
					return
				}
				rad := r.H / 2
				pt.Fill(r, trackCol, rad)
				if rm {
					bw := r.W * 0.44
					pt.Fill(ui.Rect{X: r.X + (r.W-bw)*0.5, Y: r.Y, W: bw, H: r.H}, accent.Alpha(0.55), rad)
					return
				}
				if !isActive {
					return
				}
				elapsedMs := float64(pt.Now().Sub(startAt).Milliseconds())
				if elapsedMs < 0 {
					elapsedMs = 0
				}
				u := float32(math.Mod(elapsedMs, 1150.0) / 1150.0)
				eased := u * u * (3 - 2*u)
				barW := max(r.W*0.36, 28)
				rawX := r.X - barW + (r.W+barW)*eased
				x0 := max(rawX, r.X)
				x1 := min(rawX+barW, r.X+r.W)
				if x1 > x0+0.5 {
					pt.Fill(ui.Rect{X: x0, Y: r.Y, W: x1 - x0, H: r.H}, accent.Alpha(0.88), rad)
				}
				pt.AnimationFrameRate(30)
			})
		})
	})
}

type quotaRevealLocal struct {
	hadBuckets bool
	wasProbing bool
	revealAt   time.Time
}

// trackQuotaReveal observes per-runtime bucket arrival (!hadBuckets -> hasBuckets)
// and probe completion (wasProbing -> !probing && hasBuckets) on host using the
// deterministic UI clock c.Now(), returning:
//   - enterAt: timestamp passed to animatedFluidFuelBar / cockpitArcGauge so gauges
//     sweep smoothly from 0% when quota arrives or refreshes
//   - revealProg: 0..1 ease-out entrance progress for fading/gliding newly arrived
//     quota content into place (settles cleanly to 1.0 at 0 FPS).
func (s *desktop) trackQuotaReveal(
	c *ui.Context,
	host ui.Element,
	key string,
	hasBuckets, probing, reduceMotion bool,
	fallbackEnterAt time.Time,
) (time.Time, float32) {
	st := ui.Local(host, key, func() *quotaRevealLocal {
		return &quotaRevealLocal{
			hadBuckets: hasBuckets,
			wasProbing: probing,
		}
	})
	now := c.Now()
	justArrived := !(*st).hadBuckets && hasBuckets
	justFinishedProbe := (*st).wasProbing && !probing && hasBuckets
	if justArrived || justFinishedProbe {
		if !reduceMotion && !s.themeWave.active {
			(*st).revealAt = now
		}
	}
	(*st).hadBuckets = hasBuckets
	(*st).wasProbing = probing

	if reduceMotion || s.themeWave.active {
		return time.Time{}, 1
	}

	enterAt := fallbackEnterAt
	if !(*st).revealAt.IsZero() && (*st).revealAt.After(enterAt) {
		enterAt = (*st).revealAt
	}

	revealProg := float32(1)
	if !(*st).revealAt.IsZero() {
		elapsed := now.Sub((*st).revealAt)
		if elapsed < 0 {
			revealProg = 0
			c.AnimationFrame()
		} else if elapsed < quotaRevealDur {
			frac := clamp01(float32(elapsed) / float32(quotaRevealDur))
			inv := 1 - frac
			revealProg = 1 - inv*inv*inv
			c.AnimationFrame()
		}
	}
	return enterAt, revealProg
}

// quotaCardEnterTransition returns a refined entrance transition for dynamically
// appearing quota cards and chips (skipped under ReduceMotion / theme wave).
func (s *desktop) quotaCardEnterTransition(reduceMotion bool) ui.ElementTransition {
	if reduceMotion || s.themeWave.active {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Enter: &ui.Motion{
			Opacity: 0,
			Scale:   0.975,
			Y:       6,
		},
		Duration: 260 * time.Millisecond,
		Ease:     disclosureOpenEase,
	}
}

// withEnterMotion clones base and attaches a smooth mount-entrance motion unless
// ReduceMotion or a theme wave is active.
func (s *desktop) withEnterMotion(base ui.ElementTransition, reduceMotion bool, enter ui.Motion) ui.ElementTransition {
	if reduceMotion || s.themeWave.active || base.Duration < 0 {
		return base
	}
	t := base
	if t.Duration == 0 {
		t.Duration = 220 * time.Millisecond
	}
	if t.Ease == nil {
		t.Ease = disclosureOpenEase
	}
	m := enter
	t.Enter = &m
	return t
}

// settingsStatusLabel returns a localized short status string for querying states.
func (s *desktop) queryingQuotaLabel() string {
	if s.isZH() {
		return "正在查询配额…"
	}
	return "Checking quota…"
}

func (s *desktop) queryingShortLabel() string {
	if s.isZH() {
		return "查询中…"
	}
	return "Checking…"
}
