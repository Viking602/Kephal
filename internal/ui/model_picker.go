package ui

import (
	"math"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

func (s *desktop) effortLabel(e domain.EffortLevel) string {
	switch domain.NormalizeEffortLevel(e) {
	case domain.EffortLow:
		return s.tr("Effort low")
	case domain.EffortMedium:
		return s.tr("Effort medium")
	case domain.EffortHigh:
		return s.tr("Effort high")
	case domain.EffortXHigh:
		return s.tr("Effort xhigh")
	case domain.EffortMax:
		return s.tr("Effort max")
	case domain.EffortUltra:
		return s.tr("Effort ultra")
	default:
		return s.tr("Effort default")
	}
}

func (s *desktop) effortDescription(e domain.EffortLevel) string {
	switch domain.NormalizeEffortLevel(e) {
	case domain.EffortLow:
		return s.tr("Fast responses with light reasoning for quick edits.")
	case domain.EffortMedium:
		return s.tr("Balanced speed and reasoning depth for daily tasks.")
	case domain.EffortHigh:
		return s.tr("Deep reasoning for architecture and multi-file refactoring.")
	case domain.EffortXHigh:
		return s.tr("Extended reasoning budget for tough debugging and design.")
	case domain.EffortMax:
		return s.tr("Maximum thinking budget for the hardest problems.")
	case domain.EffortUltra:
		return s.tr("Maximum reasoning with automatic task delegation.")
	default:
		return s.tr("Use the CLI or model's built-in default thinking level.")
	}
}

func effortIndex(levels []domain.EffortLevel, current domain.EffortLevel) int {
	norm := domain.NormalizeEffortLevel(current)
	for i, lvl := range levels {
		if lvl == norm {
			return i
		}
	}
	return 0
}

func (s *desktop) runtimeModels(rt string) []domain.ModelInfo {
	if s.probes == nil {
		return nil
	}
	return s.probes[rt].Models
}

func (s *desktop) findModel(rt, id string) (domain.ModelInfo, bool) {
	q := strings.TrimSpace(id)
	if q == "" {
		return domain.ModelInfo{}, false
	}
	for _, m := range s.runtimeModels(rt) {
		if m.MatchesID(q) {
			return m, true
		}
	}
	return domain.ModelInfo{}, false
}

func (s *desktop) hasLiveModel(rt, id string) bool {
	_, ok := s.findModel(rt, id)
	return ok
}

func (s *desktop) defaultModelFor(rt string) (domain.ModelInfo, bool) {
	return domain.DefaultModel(s.runtimeModels(rt))
}

func (s *desktop) effectiveModelID(rt, model, fallback string) string {
	if m := strings.TrimSpace(model); m != "" {
		return m
	}
	if f := strings.TrimSpace(fallback); f != "" {
		return f
	}
	if def, ok := s.defaultModelFor(rt); ok {
		return def.ID
	}
	return ""
}

func (s *desktop) effortsForModel(rt, modelID string) []domain.EffortLevel {
	var target domain.ModelInfo
	found := false
	if strings.TrimSpace(modelID) != "" {
		target, found = s.findModel(rt, modelID)
	} else {
		target, found = s.defaultModelFor(rt)
	}
	if found {
		if len(target.Efforts) > 0 {
			levels := make([]domain.EffortLevel, 0, len(target.Efforts)+1)
			levels = append(levels, domain.EffortDefault)
			for _, lvl := range target.Efforts {
				norm := domain.NormalizeEffortLevel(lvl)
				if norm != domain.EffortDefault && !slices.Contains(levels, norm) {
					levels = append(levels, norm)
				}
			}
			return levels
		}
		return []domain.EffortLevel{domain.EffortDefault}
	}
	return domain.SupportedEfforts(rt)
}

// pickerEffortsForModel returns ONLY the real concrete thinking levels supported by the model
// (without a synthetic "Default" entry) for the 3-pane model picker.
func (s *desktop) pickerEffortsForModel(rt, modelID string) []domain.EffortLevel {
	var target domain.ModelInfo
	found := false
	if strings.TrimSpace(modelID) != "" {
		target, found = s.findModel(rt, modelID)
	} else {
		target, found = s.defaultModelFor(rt)
	}
	if found {
		if len(target.Efforts) == 0 {
			return nil
		}
		out := make([]domain.EffortLevel, 0, len(target.Efforts))
		for _, lvl := range target.Efforts {
			norm := domain.NormalizeEffortLevel(lvl)
			if norm != domain.EffortDefault && !slices.Contains(out, norm) {
				out = append(out, norm)
			}
		}
		return out
	}
	fallback := domain.SupportedEfforts(rt)
	out := make([]domain.EffortLevel, 0, len(fallback))
	for _, lvl := range fallback {
		if lvl != domain.EffortDefault {
			out = append(out, lvl)
		}
	}
	return out
}

func (s *desktop) defaultEffortForModel(rt, modelID string) domain.EffortLevel {
	var target domain.ModelInfo
	found := false
	if strings.TrimSpace(modelID) != "" {
		target, found = s.findModel(rt, modelID)
	} else {
		target, found = s.defaultModelFor(rt)
	}
	if !found {
		return domain.EffortDefault
	}
	if target.DefaultEffort != domain.EffortDefault && target.SupportsEffort(target.DefaultEffort) {
		return target.DefaultEffort
	}
	if len(target.Efforts) == 0 {
		return domain.EffortDefault
	}
	for _, pref := range []domain.EffortLevel{domain.EffortHigh, domain.EffortMedium} {
		if target.SupportsEffort(pref) {
			return pref
		}
	}
	return target.Efforts[0]
}

// resolvedEffort returns the concrete thinking level currently active for (rt, modelID):
// explicit selection (when supported by this model) -> model/CLI configured default -> nil.
func (s *desktop) resolvedEffort(rt, modelID string, explicit domain.EffortLevel) domain.EffortLevel {
	norm := domain.NormalizeEffortLevel(explicit)
	levels := s.pickerEffortsForModel(rt, modelID)
	if len(levels) == 0 {
		return domain.EffortDefault
	}
	if norm != domain.EffortDefault && slices.Contains(levels, norm) {
		return norm
	}
	if def := s.defaultEffortForModel(rt, modelID); def != domain.EffortDefault && slices.Contains(levels, def) {
		return def
	}
	return levels[0]
}

// serviceTiersForModel returns the real speed tiers advertised by this specific model.
func (s *desktop) serviceTiersForModel(rt, modelID string) []speedTierSpec {
	var target domain.ModelInfo
	found := false
	if strings.TrimSpace(modelID) != "" {
		target, found = s.findModel(rt, modelID)
	} else {
		target, found = s.defaultModelFor(rt)
	}
	allSpecs := s.codexSpeedSpecs()
	specFor := func(tier domain.ServiceTier, liveName, liveDesc string) speedTierSpec {
		for _, sp := range allSpecs {
			if sp.tier == tier {
				if liveDesc != "" {
					sp.desc = liveDesc
				}
				return sp
			}
		}
		return speedTierSpec{tier: tier, label: liveName, desc: liveDesc, icon: kubai.Gauge()}
	}
	if found {
		if len(target.ServiceTiers) == 0 {
			return nil
		}
		out := make([]speedTierSpec, 0, len(target.ServiceTiers))
		for _, opt := range target.ServiceTiers {
			out = append(out, specFor(opt.Tier, opt.Name, opt.Description))
		}
		return out
	}
	normRT := strings.ToLower(strings.TrimSpace(rt))
	if normRT == "codex" {
		return allSpecs
	}
	if normRT == "pi" || normRT == "dim" {
		lowModel := strings.ToLower(strings.TrimSpace(modelID))
		if strings.HasPrefix(lowModel, "openai-codex/") || strings.HasPrefix(lowModel, "openai/") {
			return allSpecs
		}
	}
	return nil
}

func (s *desktop) defaultServiceTierForModel(rt, modelID string) domain.ServiceTier {
	return s.resolvedServiceTier(rt, modelID, domain.TierDefault)
}

// resolvedServiceTier returns the concrete speed tier currently active for (rt, modelID):
// explicit selection (only if supported by THIS model!) -> model/CLI configured default -> Standard.
func (s *desktop) resolvedServiceTier(rt, modelID string, explicit domain.ServiceTier) domain.ServiceTier {
	if len(s.serviceTiersForModel(rt, modelID)) == 0 {
		return domain.TierStandard
	}
	tier := domain.ResolveModelServiceTier(s.runtimeModels(rt), modelID, explicit)
	return domain.EffectiveServiceTier(tier, domain.TierStandard)
}

func displayModelName(s *desktop, runtimeID, model, fallback string) string {
	if m := strings.TrimSpace(model); m != "" {
		if info, ok := s.findModel(runtimeID, m); ok && info.Name != "" {
			return info.Name
		}
		return m
	}
	if f := strings.TrimSpace(fallback); f != "" {
		if info, ok := s.findModel(runtimeID, f); ok && info.Name != "" {
			return info.Name
		}
		return f
	}
	if def, ok := s.defaultModelFor(runtimeID); ok && def.Name != "" {
		return def.Name
	}
	if s.isProbingRuntime(runtimeID) {
		return s.tr("Loading models…")
	}
	return s.tr("CLI default")
}

// effortSliderState keeps the wave phase and burst timing across picker updates.
type effortSliderState struct {
	lastLevel    domain.EffortLevel
	lastSpeed    domain.ServiceTier
	lastRuntime  string
	wavePhase    float64
	lastAnimAt   time.Time
	kineticUntil time.Time
	speedRate    float64
	switchAt     time.Time
}

// ultraHintState tracks the brief quota notice after choosing Ultra.
type ultraHintState struct {
	initialized bool
	wasUltra    bool
	until       time.Time
}

func (s *desktop) ultraHintStateFor(key string) *ultraHintState {
	if s.ultraHints == nil {
		s.ultraHints = make(map[string]*ultraHintState, 4)
	}
	st := s.ultraHints[key]
	if st == nil {
		st = &ultraHintState{}
		s.ultraHints[key] = st
	}
	return st
}

func (s *desktop) effortSliderStateFor(key string, level domain.EffortLevel, speed domain.ServiceTier, runtime string) *effortSliderState {
	if s.effortSliders == nil {
		s.effortSliders = make(map[string]*effortSliderState, 8)
	}
	st := s.effortSliders[key]
	if st == nil {
		st = &effortSliderState{lastLevel: level, lastSpeed: speed, lastRuntime: runtime, wavePhase: 0.14}
		s.effortSliders[key] = st
	}
	return st
}

func (s *desktop) animateEffortValue(target func() float32, a ui.Animation) *ui.Animated {
	x := ui.NewAnimated(ui.Untrack(target), a)
	type motionTarget struct {
		value float32
		snap  bool
	}
	ui.Watch(func() motionTarget {
		return motionTarget{target(), s.reduceMotion() || s.themeWaveActive()}
	}, func(next, _ motionTarget) {
		if next.snap {
			x.Jump(next.value)
		} else {
			x.Animate(next.value, a)
		}
	})
	return x
}

func ultraAccentColor(dark bool) style.Color {
	if dark {
		return style.Hex("#F472B6")
	}
	return style.Hex("#BE185D")
}

// flowCapsuleSlider renders the full-bodied capsule thinking-level slider:
//   - Interaction backed by ui.SliderBase with integer Step(1) (R-46)
//   - 20px regular / 16px compact matte-gradient capsule track with concentric inset white thumb,
//     precision brand center pip, integrated detent pips (and subtle default-stop ring),
//     Bouncy spring snap, and floating pill drag tooltip
//   - Smooth spring feedback during hover/drag and a paced glow at Ultra
//   - Mathematically aligned clickable capsule step pills beneath every detent stop
//   - When len(levels) == 0 (no-effort model), renders a clean minimal read-only default capsule.
type flowCapsuleOpts struct {
	Compact     bool
	SliderLabel string
	StepPrefix  string
}

func (s *desktop) flowCapsuleSlider(

	p palette,
	key string,
	runtimeID string,
	levels []domain.EffortLevel,
	current domain.EffortLevel,
	defaultEffort domain.EffortLevel,
	readOnly bool,
	disabled bool,
	onChange func(domain.EffortLevel),
) {
	s.flowCapsuleSliderWithOpts(p, key, runtimeID, levels, current, defaultEffort, readOnly, disabled, flowCapsuleOpts{}, onChange)
}

func (s *desktop) flowCapsuleSliderWithOpts(
	_ palette,
	key string,
	runtimeID string,
	levels []domain.EffortLevel,
	current domain.EffortLevel,
	defaultEffort domain.EffortLevel,
	readOnly bool,
	disabled bool,
	opts flowCapsuleOpts,
	onChange func(domain.EffortLevel),
) {
	locked := readOnly || disabled

	// No-effort model -> clean minimal read-only default capsule (0 FPS, R-22).
	if len(levels) == 0 {
		noneH := float32(58)
		pillH := float32(28)
		if opts.Compact {
			noneH = 34
			pillH = 24
		}
		ui.Column().Key(key+"-none").Style(style.Width(style.Fill), style.Height(noneH), style.Justify(style.Center), style.Align(style.Center)).Children(func() {
			color := s.palColor(func(p palette) style.Color { return agentColors(runtimeID, p.Dark).Acc })
			ui.Row().Key(key+"-default-pill").Style(
				style.Width(style.Fill), style.Height(pillH), style.Radius(pillH*0.5), style.Align(style.Center),
				style.Justify(style.Center), style.Gap(6), style.BorderWidth(1), style.TextColor(color),
				s.palStyle(func(p palette) style.Attr {
					ink := agentColors(runtimeID, p.Dark).Acc2
					if p.Dark {
						return style.Of(style.Background(ink.Alpha(0.12)), style.BorderColor(ink.Alpha(0.28)))
					}
					return style.Of(style.Background(ink.Alpha(0.08)), style.BorderColor(ink.Alpha(0.22)))
				}),
			).Children(func() {
				ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(color), style.NoShrink(true))
				ui.Text(s.trSig("Effort default")).Style(style.FontSize(12), style.FontWeight(580), style.SingleLine(true))
			})
		})
		return
	}

	idx := effortIndex(levels, current)
	raw := ui.NewSignal(float64(idx))
	selected := ui.NewSignal(levels[idx])
	dragging := ui.NewSignal(false)
	hovered := ui.NewSignal(false)
	maxIdx := float64(max(1, len(levels)-1))
	commit := func(index int) {
		level := levels[index]
		if level != selected.Peek() && !locked {
			selected.Set(level)
			if onChange != nil {
				onChange(level)
			}
		}
	}

	var (
		sliderH   float32 = 34 // 20px full-bodied capsule track + concentric 14px inset thumb
		trackH    float32 = 20
		trackRad  float32 = 10
		thumbBase float32 = 14
		padX      float32 = 10
		labelRowH float32 = 24
	)
	if opts.Compact {
		sliderH = 26
		trackH = 16
		trackRad = 8
		thumbBase = 11
		padX = 8
		labelRowH = 20
	}
	sliderLabel := func() string {
		if label := strings.TrimSpace(opts.SliderLabel); label != "" {
			return label
		}
		return s.trSig("Thinking level")()
	}

	defIdx := -1
	if defaultEffort != domain.EffortDefault {
		for i, lvl := range levels {
			if lvl == defaultEffort {
				defIdx = i
				break
			}
		}
	}

	ui.Column().Key(key+"-wrap").Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
		c := ui.Current()
		sl := ui.SliderBase(raw, 0, maxIdx, ui.SliderOptions{Step: 1}).Key(key).
			Style(
				style.Width(style.Fill), style.Height(sliderH), style.Padding(0, padX, 0, padX),
				style.Cursor(style.CursorGrab), style.Pressed(style.Cursor(style.CursorGrabbing)),
				style.Disabled(style.Cursor(style.CursorNotAllowed)),
			).Disabled(locked || len(levels) < 2).Label(sliderLabel).FocusRing(false)
		sl.OnPointer(func(ev ui.PointerEvent) {
			switch ev.Kind {
			case ui.PointerPress:
				if ev.Button == 0 {
					dragging.Set(true)
				}
			case ui.PointerCancel, ui.PointerRelease:
				dragging.Set(false)
			}
		}).OnHover(func(in bool) {
			hovered.Set(in && !locked)
		}).OnChange(func() {
			commit(min(len(levels)-1, max(0, int(math.Round(raw.Peek())))))
		})

		position := s.animateEffortValue(func() float32 {
			if len(levels) == 1 {
				return 1
			}
			return clampF32(float32(raw.Get()/maxIdx), 0, 1)
		}, ui.Bouncy)
		stretching := s.animateEffortValue(func() float32 { return boolToF32(dragging.Get()) }, ui.Bouncy)
		hoverAmount := s.animateEffortValue(func() float32 {
			hover := hovered.Get()
			return boolToF32(dragging.Get() || hover)
		}, ui.Animation{Duration: 150 * time.Millisecond})
		ultra := s.animateEffortValue(func() float32 {
			return boolToF32(selected.Get() == domain.EffortUltra)
		}, ui.Animation{Duration: 240 * time.Millisecond, NonMotion: true})
		ui.Effect(func() {
			_ = s.pal()
			_ = s.rxInit().language.Get()
			_, _, _, _ = position.Get(), stretching.Get(), hoverAmount.Get(), ultra.Get()
			_ = dragging.Get()
			sl.Repaint()
		})

		var pulseStart, nextPulse time.Time
		var pulse float32
		pulseLoop := ui.OnFrame(func(f ui.Frame) bool {
			if !f.Now.Before(nextPulse) {
				nextPulse = f.Now.Add(time.Second / 24)
				phase := f.Now.Sub(pulseStart).Seconds() * (2 * math.Pi / 1.6)
				pulse = float32(0.5 - 0.5*math.Cos(phase))
				sl.Repaint()
			}
			return true
		})
		pulseLoop.Stop()
		ui.Watch(func() bool {
			return selected.Get() == domain.EffortUltra && !locked && !s.reduceMotionIn(c)
		}, func(active, _ bool) {
			if active {
				pulseStart = c.Now()
				nextPulse = pulseStart
				pulseLoop.Start()
			} else {
				pulseLoop.Stop()
				pulse = 0
				sl.Repaint()
			}
		})

		sl.Draw(func(pt *ui.Painter, r ui.Rect) {
			p := s.palPeek()
			animFrac := clampF32(position.Peek(), 0, 1)
			ultraBlend := clampF32(ultra.Peek(), 0, 1)
			gradFrom, gradTo, accAnim := p.SendGrad[0], p.SendGrad[1], p.Accent
			if p.Mono {
				if p.Dark {
					gradFrom, gradTo, accAnim = style.Hex("#6C7382"), style.Hex("#CFD5E0"), style.Hex("#D8DCE4")
				} else {
					gradFrom, gradTo, accAnim = style.Hex("#252830"), style.Hex("#5B6372"), style.Hex("#23262D")
				}
			}
			if r.W <= trackH+4 {
				return
			}
			cy := r.Y + r.H*0.5
			trackR := ui.Rect{X: r.X, Y: cy - trackH*0.5, W: r.W, H: trackH}
			minX := trackR.X + trackRad
			maxX := trackR.X + trackR.W - trackRad
			span := max(float32(1), maxX-minX)
			cx := clampF32(minX+span*animFrac, minX, maxX)

			// 1. Recessed full-bodied capsule track
			trackBg := style.RGBA(34, 26, 82, 0.075)
			trackBd := style.RGBA(34, 26, 82, 0.10)
			if p.Dark {
				trackBg = style.RGBA(255, 255, 255, 0.095)
				trackBd = style.RGBA(255, 255, 255, 0.12)
			} else if p.Spring {
				trackBg = style.RGBA(36, 42, 53, 0.085)
				trackBd = style.RGBA(36, 42, 53, 0.10)
			}
			pt.Fill(trackR, trackBg, trackRad)
			pt.Border(trackR, trackBd, 1, trackRad)

			// 2. Active filled capsule in brand / Ultra gradient
			fillEnd := clampF32(cx+trackRad, trackR.X+trackH, trackR.X+trackR.W)
			fillR := ui.Rect{X: trackR.X, Y: trackR.Y, W: max(trackH, fillEnd-trackR.X), H: trackH}

			s0 := gradFrom.Mix(p.UltraGrad[0], ultraBlend)
			s1 := gradFrom.Mix(gradTo, 0.5).Mix(p.UltraGrad[1], ultraBlend)
			s2 := gradTo.Mix(p.UltraGrad[2], ultraBlend)
			if !locked && (ultraBlend > 0.3 || dragging.Peek()) {
				glowCol := accAnim.Alpha(0.22)
				if ultraBlend > 0.3 {
					glowCol = p.UltraGrad[1].Alpha(0.30 + 0.10*pulse)
				}
				pt.Shadow(fillR, trackRad, 0, 0, 6, 0, glowCol)
			}
			pt.FillGradient(fillR, ui.LinearGradient{
				Angle: 90,
				Oklab: true,
				Stops: []ui.GradientStop{
					{Color: s0, At: 0},
					{Color: s1, At: 0.52},
					{Color: s2, At: 1},
				},
			}, trackRad)
			pt.Clip(fillR, trackRad, func() {
				// Subtle top inner highlight for a sculpted matte capsule rim
				pt.Fill(ui.Rect{X: fillR.X + 1, Y: fillR.Y + 0.5, W: max(float32(0), fillR.W-2), H: 1.2}, style.RGBA(255, 255, 255, 0.24), 0.6)
			})

			// 3. Integrated detent stops directly inside the capsule
			unfilledPip := style.RGBA(15, 23, 42, 0.22)
			if p.Dark {
				unfilledPip = style.RGBA(255, 255, 255, 0.25)
			}
			filledPipR := float32(1.6)
			unfilledPipR := float32(1.75)
			defRingR := float32(3.2)
			if opts.Compact {
				filledPipR = 1.35
				unfilledPipR = 1.45
				defRingR = 2.6
			}
			for i := range levels {
				var tx float32
				if len(levels) > 1 {
					tx = minX + span*(float32(i)/float32(len(levels)-1))
				} else {
					tx = maxX
				}
				if absF32(tx-cx) < thumbBase*0.65 {
					continue
				}
				if tx < cx {
					// Filled stop: crisp soft white dot inside active capsule
					pt.Fill(ui.Rect{X: tx - filledPipR, Y: cy - filledPipR, W: filledPipR * 2, H: filledPipR * 2}, style.RGBA(255, 255, 255, 0.72), filledPipR)
				} else if i == defIdx {
					// Unfilled built-in default stop: subtle integrated accent ring inside capsule
					pt.Fill(ui.Rect{X: tx - defRingR, Y: cy - defRingR, W: defRingR * 2, H: defRingR * 2}, p.PanelOpaque.Alpha(0.85), defRingR)
					pt.Border(ui.Rect{X: tx - defRingR, Y: cy - defRingR, W: defRingR * 2, H: defRingR * 2}, accAnim.Alpha(0.75), 1.35, defRingR)
				} else {
					// Unfilled stop: clean minimal detent pip
					pt.Fill(ui.Rect{X: tx - unfilledPipR, Y: cy - unfilledPipR, W: unfilledPipR * 2, H: unfilledPipR * 2}, unfilledPip, unfilledPipR)
				}
			}
		})

		// 4. Concentric inset white thumb + precision brand center grip pip
		sl.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			p := s.palPeek()
			animFrac := clampF32(position.Peek(), 0, 1)
			stretch := clampF32(stretching.Peek(), 0, 1.25)
			hoverAmt := clampF32(hoverAmount.Peek(), 0, 1)
			ultraBlend := clampF32(ultra.Peek(), 0, 1)
			accAnim := p.Accent
			if r.W <= trackH+4 {
				return
			}
			cy := r.Y + r.H*0.5
			trackR := ui.Rect{X: r.X, Y: cy - trackH*0.5, W: r.W, H: trackH}
			minX := trackR.X + trackRad
			maxX := trackR.X + trackR.W - trackRad
			span := max(float32(1), maxX-minX)
			cx := clampF32(minX+span*animFrac, minX, maxX)

			// Thumb smoothly elongates horizontally while staying strictly inside the capsule
			var wKnob, hKnob float32
			if opts.Compact {
				wKnob = thumbBase + stretch*3.5
				hKnob = thumbBase - stretch*0.8
			} else {
				wKnob = thumbBase + stretch*4.5
				hKnob = thumbBase - stretch*1.0
			}
			halfW := wKnob * 0.5
			knobInset := max(float32(1.5), (trackH-hKnob)*0.5)
			kx := clampF32(cx, trackR.X+knobInset+halfW, trackR.X+trackR.W-knobInset-halfW)
			thumbR := ui.Rect{X: kx - halfW, Y: cy - hKnob*0.5, W: wKnob, H: hKnob}
			thumbRad := min(wKnob, hKnob) * 0.5

			ringCol := accAnim
			if ultraBlend > 0.3 {
				ringCol = p.UltraGrad[1]
			}

			// Subtle interactive hover/drag ring contained inside the capsule
			if hoverAmt > 0.01 {
				hPad := float32(1.5) * hoverAmt
				haloR := ui.Rect{X: thumbR.X - hPad, Y: thumbR.Y - hPad, W: thumbR.W + hPad*2, H: thumbR.H + hPad*2}
				pt.Fill(haloR, style.RGBA(255, 255, 255, 0.28*hoverAmt), thumbRad+hPad)
			}

			// Clean physical contact shadow inside capsule
			shAlpha := float32(0.20)
			if p.Dark {
				shAlpha = 0.38
			}
			pt.Shadow(thumbR, thumbRad, 0, 1, 3.5, 0, style.RGBA(0, 0, 0, shAlpha))

			// Pure white inset cap framed by the colored capsule
			pt.Fill(thumbR, style.Hex("#FFFFFF"), thumbRad)

			// Precision center brand grip pip (elongates into micro-bar while dragging)
			pipW := float32(4.2) + stretch*2.8
			pipH := float32(4.2) - stretch*0.8
			if opts.Compact {
				pipW = float32(3.2) + stretch*2.0
				pipH = float32(3.2) - stretch*0.6
			}
			pipR := min(pipW, pipH) * 0.5
			pt.Fill(ui.Rect{X: kx - pipW*0.5, Y: cy - pipH*0.5, W: pipW, H: pipH}, ringCol, pipR)

			// Minimal floating drag tooltip pill directly above capsule while dragging
			if dragging.Peek() {
				level := selected.Peek()
				layout := ui.ShapeText(s.effortLabel(level), style.Of(style.FontSize(11), style.FontWeight(620)), 140)
				bw := max(float32(36), layout.Width+14)
				bh := float32(19)
				bRad := bh * 0.5
				bx := clampF32(kx-bw*0.5, r.X, r.X+r.W-bw)
				by := trackR.Y - bh - 4
				bR := ui.Rect{X: bx, Y: by, W: bw, H: bh}
				pillFill := agentColors(runtimeID, p.Dark).Acc2
				if level == domain.EffortUltra {
					pillFill = p.Accent2Fill
				}
				pt.Shadow(bR, bRad, 0, 2, 8, 0, style.RGBA(0, 0, 0, 0.24))
				pt.Fill(bR, pillFill, bRad)
				pt.Text(layout, bx+(bw-layout.Width)*0.5, by+(bh-layout.Height)*0.5, style.Hex("#FFFFFF"))
			}
		})

		// 5. Evenly distributed clickable effort capsule pills beneath every detent stop.
		//    Using SpaceBetween keeps edge pills ("Ultra", "最大", etc.) flush inside the
		//    track bounds even in compact two-column widths without overflowing the right edge.
		stepFontSize := float32(11.5)
		stepH := float32(20)
		stepPadX := float32(6.5)
		if opts.Compact {
			stepFontSize = 11
			stepH = 18
			stepPadX = 5
		}
		if len(levels) >= 6 {
			stepFontSize = 10.5
			stepPadX = 4
			if opts.Compact {
				stepFontSize = 10
				stepPadX = 3.5
			}
		} else if len(levels) == 5 && !opts.Compact {
			stepPadX = 5.5
		}
		justify := style.SpaceBetween
		if len(levels) == 1 {
			justify = style.Center
		}
		ui.Row().Style(style.Width(style.Fill), style.Height(labelRowH), style.Align(style.Center), style.Justify(justify)).Children(func() {
			for index, level := range levels {
				label := func() string {
					_ = s.rxInit().language.Get()
					return s.effortLabel(level)
				}
				accessLabel := func() string {
					if opts.StepPrefix != "" {
						return opts.StepPrefix + " " + label()
					}
					return label()
				}
				ui.ButtonBase().Key(key+"-step-"+string(level)).Label(accessLabel).Disabled(locked).Style(
					style.Height(stepH), style.Padding(0, stepPadX), style.Radius(stepH*0.5), style.Align(style.Center),
					style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.Disabled(style.Cursor(style.CursorNotAllowed)),
					s.palStyle(func(p palette) style.Attr {
						if selected.Get() == level {
							ink := agentColors(runtimeID, p.Dark).Acc
							if level == domain.EffortUltra {
								ink = p.Accent2
							}
							return style.Of(style.TextColor(ink), style.Background(ink.Alpha(0.11)), p.TransitionAttr)
						}
						return style.Of(style.TextColor(p.TextMuted),
							style.Hover(style.Background(p.SurfaceHover), style.TextColor(p.Text)), p.TransitionAttr)
					}),
				).Children(func() {
					ui.Text(label).Style(style.FontSize(stepFontSize), style.FontWeight(480), style.SingleLine(true))
				}).OnClick(func() {
					raw.Set(float64(index))
					commit(index)
				})
			}
		})
	})
}

func clampF32(v, lo, hi float32) float32 {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

// tactileEffortSlider renders a refined Light/Dark-harmonious interactive pill slider with:
//   - Continuous pixel-accurate pointer dragging with gentle magnetic detent pull
//   - Spring glide & settle + press lift + subtle drag velocity stretch
//   - Harmonious Light & Dark track/fill palettes (never a harsh black bar on white!)
//   - Kinetic particle bursts on speed/Ultra transitions and while hovering/dragging,
//     settling smoothly back to 0 FPS when resting untouched.
var (
	sliderIconOpenAI *ui.SVG
	sliderIconClaude *ui.SVG
	sliderIconGemini *ui.SVG
	sliderIconAGY    *ui.SVG
	sliderIconPi     *ui.SVG
	sliderIconDim    *ui.SVG
)

func sliderVendorSVGs() (openaiSVG, claudeSVG, geminiSVG, agySVG, piSVG, dimSVG *ui.SVG) {
	if sliderIconOpenAI == nil {
		sliderIconOpenAI = aiBrandSVG("openai", false)
		sliderIconClaude = aiBrandSVG("claude", false)
		sliderIconGemini = aiBrandSVG("gemini", false)
		sliderIconAGY = aiBrandSVG("agy", false)
		sliderIconPi = aiBrandSVG("pi", false)
		sliderIconDim = aiBrandSVG("dim", false)
	}
	return sliderIconOpenAI, sliderIconClaude, sliderIconGemini, sliderIconAGY, sliderIconPi, sliderIconDim
}

func (s *desktop) tactileEffortSlider(

	p palette,
	key string,
	levels []domain.EffortLevel,
	current domain.EffortLevel,
	speed domain.ServiceTier,
	disabled bool,
	onChange func(domain.EffortLevel),
) {
	s.tactileEffortSliderStyled(p, key, "agy", levels, ui.NewSignal(current).Get, speed, p.Accent, p.Accent.Mix(style.Hex("#38BDF8"), 0.45), false, disabled, onChange)
}

func (s *desktop) tactileEffortSliderStyled(
	_ palette,
	key string,
	runtimeStyle string,
	levels []domain.EffortLevel,
	current func() domain.EffortLevel,
	speed domain.ServiceTier,
	_, _ style.Color,
	compact bool,
	disabled bool,
	onChange func(domain.EffortLevel),
) {
	if len(levels) < 2 {
		return
	}
	normRT := strings.ToLower(strings.TrimSpace(runtimeStyle))
	switch normRT {
	case "codex", "claude", "agy", "pi", "dim":
	default:
		normRT = "agy"
	}
	initial := effortIndex(levels, ui.Untrack(current))
	raw := ui.NewSignal(float64(initial))
	dragging := ui.NewSignal(false)
	hovered := ui.NewSignal(false)
	velocity := ui.NewSignal(float32(0))
	selection := ui.NewSignal(initial)
	ui.Watch(current, func(level, _ domain.EffortLevel) {
		if next := effortIndex(levels, level); next != selection.Peek() && !dragging.Peek() {
			selection.Set(next)
			raw.Set(float64(next))
		}
	})
	maxIdx := float64(len(levels) - 1)
	hasUltraStop := levels[len(levels)-1] == domain.EffortUltra
	normSpeed := domain.EffectiveServiceTier(speed, domain.TierStandard)
	c := ui.Current()
	st := s.effortSliderStateFor(key, levels[initial], normSpeed, normRT)
	if st.lastRuntime != normRT {
		st.lastRuntime, st.switchAt, st.kineticUntil = normRT, c.Now(), c.Now().Add(640*time.Millisecond)
	}
	if st.lastSpeed != normSpeed {
		st.lastSpeed = normSpeed
		if normSpeed == domain.TierFast || normSpeed == domain.TierUltrafast {
			st.kineticUntil = c.Now().Add(1800 * time.Millisecond)
		}
	}
	if st.lastLevel != levels[initial] {
		st.lastLevel, st.switchAt, st.kineticUntil = levels[initial], c.Now(), c.Now().Add(1800*time.Millisecond)
	}

	boxH, trackH, thumbD, padX := float32(28), float32(20), float32(16), float32(10)
	if compact {
		boxH, trackH, thumbD, padX = 26, 18, 14, 9
	}
	index := func(value float64) int { return min(len(levels)-1, max(0, int(math.Round(value)))) }
	commit := func(next int) {
		if disabled || next == selection.Peek() {
			return
		}
		selection.Set(next)
		st.lastLevel = levels[next]
		st.switchAt = c.Now()
		st.kineticUntil = st.switchAt.Add(1800 * time.Millisecond)
		if onChange != nil {
			onChange(levels[next])
		}
	}

	sl := ui.SliderBase(raw, 0, maxIdx).Key(key).Disabled(disabled).Label(s.trSig("Thinking level")).FocusRing(false).Style(
		style.Width(style.Fill), style.Height(boxH), style.Padding(0, padX, 0, padX),
		style.Cursor(style.CursorGrab), style.Pressed(style.Cursor(style.CursorGrabbing)),
		style.Disabled(style.Cursor(style.CursorNotAllowed), style.Opacity(0.55)),
	)
	var startX float32
	var lastMove time.Time
	sl.OnPointer(func(ev ui.PointerEvent) {
		switch ev.Kind {
		case ui.PointerPress:
			if ev.Button == 0 {
				startX, lastMove = ev.Window.X, c.Now()
				dragging.Set(true)
			}
		case ui.PointerMove:
			if dragging.Peek() {
				now := c.Now()
				if dt := now.Sub(lastMove).Seconds(); dt > 0 {
					speed := float32(math.Abs(float64(ev.Window.X-startX)) / dt)
					velocity.Set(min(0.14, speed/2400))
				}
				startX, lastMove = ev.Window.X, now
			}
		case ui.PointerCancel, ui.PointerRelease:
			if dragging.Peek() {
				dragging.Set(false)
				velocity.Set(0)
				raw.Set(float64(selection.Peek()))
			}
		}
	}).OnHover(func(in bool) {
		hovered.Set(in && !disabled)
	}).OnChange(func() {
		next := index(raw.Peek())
		if !dragging.Peek() {
			raw.Set(float64(next))
		}
		commit(next)
	}).OnKey(func(ev ui.KeyEvent) bool {
		if ev.Mods != 0 || disabled {
			return false
		}
		next := selection.Peek()
		switch ev.Key {
		case ui.KeyLeft, ui.KeyDown, ui.KeyPageDown:
			next = max(0, next-1)
		case ui.KeyRight, ui.KeyUp, ui.KeyPageUp:
			next = min(len(levels)-1, next+1)
		case ui.KeyHome:
			next = 0
		case ui.KeyEnd:
			next = len(levels) - 1
		default:
			return false
		}
		raw.Set(float64(next))
		commit(next)
		return true
	})

	position := s.animateEffortValue(func() float32 {
		value := raw.Get()
		if dragging.Get() {
			nearest := math.Round(value)
			delta := value - nearest
			norm := math.Abs(delta) * 2
			value = nearest + delta*(0.62+0.38*norm*norm)
		}
		return clampF32(float32(value/maxIdx), 0, 1)
	}, ui.Animation{Spring: ui.SpringOptions{Duration: 250 * time.Millisecond, Bounce: 0.20, Precision: 0.0005}})
	hover := s.animateEffortValue(func() float32 {
		inside := hovered.Get()
		return boolToF32(dragging.Get() || inside)
	}, ui.Animation{Duration: 180 * time.Millisecond})
	press := s.animateEffortValue(func() float32 { return boolToF32(dragging.Get()) }, ui.Bouncy)
	stretch := s.animateEffortValue(velocity.Get, ui.Animation{Duration: 140 * time.Millisecond})
	ultra := s.animateEffortValue(func() float32 {
		value := raw.Get()
		if !hasUltraStop {
			return 0
		}
		if dragging.Get() {
			return clampF32(float32((value-(maxIdx-0.72))/0.64), 0, 1)
		}
		return boolToF32(levels[selection.Get()] == domain.EffortUltra)
	}, ui.Animation{Duration: 250 * time.Millisecond, NonMotion: true})
	fastBlend := boolToF32(normSpeed == domain.TierFast || normSpeed == domain.TierUltrafast)
	hyperBlend := boolToF32(normSpeed == domain.TierUltrafast)
	codexW := boolToF32(normRT == "codex")
	claudeW := boolToF32(normRT == "claude")
	agyW := boolToF32(normRT == "agy")
	piW := boolToF32(normRT == "pi")
	dimW := boolToF32(normRT == "dim")

	repaint := func(el ui.Element) {
		ui.Effect(func() {
			_ = s.pal()
			_, _, _, _, _ = position.Get(), hover.Get(), press.Get(), stretch.Get(), ultra.Get()
			_, _, _ = selection.Get(), dragging.Get(), hovered.Get()
			el.Repaint()
		})
	}
	repaint(sl)

	// Geometry: Tall pure-flat capsule (18px compact / 20px regular) with concentric inset flat thumb (14px / 16px).
	geometry := func(r ui.Rect) (cy, trackRad, minX, maxX, span, cx float32, trackR, fillR ui.Rect, ok bool) {
		if r.W <= trackH+6 {
			return
		}
		cy = r.Y + r.H/2
		trackR = ui.Rect{X: r.X + 1, Y: cy - trackH/2, W: r.W - 2, H: trackH}
		trackRad = trackH / 2
		minX = trackR.X + trackRad
		maxX = trackR.X + trackR.W - trackRad
		span = max(float32(1), maxX-minX)
		cx = clampF32(minX+span*clampF32(position.Peek(), 0, 1), minX, maxX)
		fillEnd := clampF32(cx+trackRad, trackR.X+trackH, trackR.X+trackR.W)
		fillR = ui.Rect{X: trackR.X, Y: trackR.Y, W: max(trackH, fillEnd-trackR.X), H: trackH}
		ok = true
		return
	}

	// Theme-adaptive pure-flat capsule spectrum that follows the active Kephal theme
	// (FireFly emerald-teal + champagne-gold, Nebula violet + cyan, Light & Dark)
	// and deepens cleanly from Low -> High -> Ultra with zero hardcoded off-theme colors.
	activeDeepColors := func(p palette, intelFrac, ultraBlend float32) (startCol, midCol, endCol, coreCol style.Color) {
		themeCols := resolveKubaiThemeColors(p, p.Dark, phaseThinking)
		themeRun := resolveKubaiThemeColors(p, p.Dark, phaseToolShell)
		anchor := style.Hex("#18202D")
		if p.Dark {
			anchor = style.Hex("#0E131D")
		}
		baseS := anchor.Mix(themeCols.Primary, 0.34)
		baseM := themeCols.Primary.Mix(anchor, 0.26)
		baseE := themeCols.Primary.Mix(themeCols.Secondary, 0.48)

		lowSlate := p.TextSubtle.Mix(baseM, 0.46)
		if p.Dark {
			lowSlate = style.Hex("#252C3D").Mix(baseM, 0.48)
		}
		charge := clampF32(0.28+intelFrac*0.72, 0, 1)
		startCol = lowSlate.Mix(baseS, charge)
		midCol = lowSlate.Mix(baseM, charge)
		endCol = lowSlate.Mix(baseE, clampF32(0.45+intelFrac*0.55, 0, 1))

		// Fast / Ultrafast brightens toward the theme's active execution accent
		if fastBlend > 0.005 {
			fS := anchor.Mix(themeRun.Primary, 0.42)
			fM := themeRun.Primary.Mix(themeRun.Secondary, 0.25+0.25*hyperBlend)
			fE := themeRun.Secondary.Mix(style.RGB(255, 255, 255), 0.14*hyperBlend)
			startCol = startCol.Mix(fS, fastBlend*0.78)
			midCol = midCol.Mix(fM, fastBlend*0.78)
			endCol = endCol.Mix(fE, fastBlend*0.78)
		}

		// Ultra deepens into rich full-span dual-tone theme saturation
		if ultraBlend > 0.005 {
			uS := anchor.Mix(themeCols.Primary, 0.48)
			uM := themeCols.Primary.Mix(themeCols.Secondary, 0.42)
			uE := themeCols.Secondary.Mix(themeCols.Primary, 0.18)
			startCol = startCol.Mix(uS, ultraBlend)
			midCol = midCol.Mix(uM, ultraBlend)
			endCol = endCol.Mix(uE, ultraBlend)
		}
		coreCol = midCol.Mix(endCol, 0.45)
		return
	}

	// LAYER 1 (Theme-adaptive pure-flat capsule, zero 3D shadow, crisp unfilled stops).
	sl.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := s.palPeek()
		intelFrac := clampF32(position.Peek(), 0, 1)
		ultraBlend := clampF32(ultra.Peek(), 0, 1)
		cy, trackRad, minX, _, span, cx, trackR, fillR, ok := geometry(r)
		if !ok {
			return
		}

		trackBg := p.SurfaceHover.Mix(p.Border, 0.35)
		if p.Dark {
			trackBg = p.Surface.Mix(p.Border, 0.28)
		}
		pt.Fill(trackR, trackBg, trackRad)

		startCol, midCol, endCol, _ := activeDeepColors(p, intelFrac, ultraBlend)
		pt.Clip(trackR, trackRad, func() {
			targetFillR := fillR
			if ultraBlend > 0.5 {
				targetFillR = trackR
			}
			fillGrad := ui.LinearGradient{
				Angle: 90,
				Oklab: true,
				Stops: []ui.GradientStop{
					{Color: startCol, At: 0.00},
					{Color: midCol, At: 0.52},
					{Color: endCol, At: 1.00},
				},
			}
			if ultraBlend > 0.01 && ultraBlend < 0.99 {
				pt.FillGradient(fillR, fillGrad, trackRad)
				pt.FillGradient(trackR, ui.LinearGradient{
					Angle: 90,
					Oklab: true,
					Stops: []ui.GradientStop{
						{Color: startCol.Alpha(ultraBlend), At: 0.00},
						{Color: midCol.Alpha(ultraBlend), At: 0.50},
						{Color: endCol.Alpha(ultraBlend), At: 1.00},
					},
				}, trackRad)
			} else {
				pt.FillGradient(targetFillR, fillGrad, trackRad)
			}

			// Minimal crisp unfilled stop dots ahead of the thumb
			unfilledDot := p.TextSubtle.Alpha(0.55)
			for i := range levels {
				tx := minX + span*(float32(i)/float32(len(levels)-1))
				if tx <= cx+trackRad+2 || ultraBlend > 0.5 {
					continue
				}
				dotR := float32(1.7)
				pt.Fill(ui.Rect{X: tx - dotR, Y: cy - dotR, W: dotR * 2, H: dotR * 2}, unfilledDot, dotR)
			}
		})
	})

	// LAYER 2 (Theme-adaptive luminous wave sheen & geometric cadence ticks — ZERO particles):
	// Pairs the clean left vendor anchor mark with graduated architectural cadence lines and
	// a subtle gliding harmonic sheen tinted by the active theme palette. Settles strictly
	// to 0 FPS once idle bursts finish or under ReduceMotion.
	openaiSVG, claudeSVG, geminiSVG, agySVG, piSVG, dimSVG := sliderVendorSVGs()

	sl.Children(func() {
		fx := ui.Box().Key(key+"-intel-fx").Style(style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill)).PassThrough(true)
		repaint(fx)
		fx.Draw(func(pt *ui.Painter, r ui.Rect) {
			p := s.palPeek()
			ultraBlend := clampF32(ultra.Peek(), 0, 1)
			iqDensity := max(clampF32(position.Peek(), 0, 1), ultraBlend)
			themeCols := resolveKubaiThemeColors(p, p.Dark, phaseThinking)
			cy, trackRad, _, _, _, cx, trackR, fillR, ok := geometry(r)
			if !ok {
				return
			}
			nowDraw := pt.Now()
			kineticBurst := !st.kineticUntil.IsZero() && nowDraw.Before(st.kineticUntil)
			kineticActive := !disabled && !(p.ReduceMotion || pt.Preferences().ReduceMotion) && (hovered.Peek() || dragging.Peek() || kineticBurst)

			targetRate := 0.24 + 0.18*float64(iqDensity) + 0.14*float64(ultraBlend)
			switch normSpeed {
			case domain.TierFast:
				targetRate = 0.65
			case domain.TierUltrafast:
				targetRate = 1.25
			}

			var phase float64
			if !kineticActive {
				// Crisp static theme-tinted composition at strictly 0 FPS when resting or ReduceMotion.
				phase = 0.42
				st.speedRate = targetRate
				st.lastAnimAt = time.Time{}
			} else {
				now := nowDraw
				if st.lastAnimAt.IsZero() {
					st.lastAnimAt = now
					st.speedRate = targetRate
				} else {
					dt := now.Sub(st.lastAnimAt).Seconds()
					st.lastAnimAt = now
					if dt < 0 {
						dt = 0
					} else if dt > 0.05 {
						dt = 0.05
					}
					ease := min(1.0, dt*7.5)
					st.speedRate += (targetRate - st.speedRate) * ease
					st.wavePhase = math.Mod(st.wavePhase+dt*st.speedRate, 1000.0)
				}
				phase = st.wavePhase
				pt.AnimationFrameRate(30)
			}

			clipR := fillR
			rightEdge := cx - thumbD/2 - 2
			if ultraBlend > 0.5 {
				clipR = trackR
				rightEdge = trackR.X + trackR.W - 2
			}
			if clipR.W <= trackH+2 {
				return
			}

			anchorFade := clampF32((rightEdge-(trackR.X+22))/16.0, 0, 1)
			barStartX := trackR.X + 6 + anchorFade*15
			sheenHighlight := themeCols.Secondary.Mix(style.RGB(255, 255, 255), 0.72)

			pt.Clip(clipR, trackRad, func() {
				// ─── LEFT VENDOR ORIGIN ANCHOR ───
				if anchorFade > 0.05 {
					ax := trackR.X + 10.5
					if codexW > 0.02 {
						ca := anchorFade * codexW * (0.72 + 0.24*iqDensity)
						promptCol := sheenHighlight.Alpha(ca)
						pt.Line(ax-3.5, cy-2.8, ax-0.5, cy, 1.4, promptCol)
						pt.Line(ax-0.5, cy, ax-3.5, cy+2.8, 1.4, promptCol)
						curPulse := float32(0.85)
						if kineticActive {
							curPulse = 0.65 + 0.35*float32(math.Sin(phase*6.0))
						}
						pt.Fill(ui.Rect{X: ax + 0.8, Y: cy + 2.0, W: 3.6, H: 1.25}, style.RGBA(255, 255, 255, ca*curPulse), 0.5)
					}
					if claudeW > 0.02 && claudeSVG != nil {
						la := anchorFade * claudeW * (0.48 + 0.30*iqDensity)
						sz := float32(8.5)
						rot := float32(0)
						if kineticActive {
							rot = float32(phase * 32.0)
						}
						pt.Transform(ui.Rotation(rot).Around(ax, cy), func() {
							pt.Icon(claudeSVG, ui.Rect{X: ax - sz/2, Y: cy - sz/2, W: sz, H: sz}, sheenHighlight.Alpha(la))
						})
					}
					if agyW > 0.02 && agySVG != nil {
						ga := anchorFade * agyW * (0.52 + 0.30*iqDensity)
						sz := float32(8.5)
						hoverY := float32(0)
						if kineticActive {
							hoverY = float32(math.Sin(phase*4.0)) * 0.65
						}
						pt.Icon(agySVG, ui.Rect{X: ax - sz/2, Y: cy - sz/2 + hoverY, W: sz, H: sz}, sheenHighlight.Alpha(ga))
					}
					if piW > 0.02 && piSVG != nil {
						pa := anchorFade * piW * (0.56 + 0.30*iqDensity)
						sz := float32(8.5)
						pt.Icon(piSVG, ui.Rect{X: ax - sz/2, Y: cy - sz/2, W: sz, H: sz}, sheenHighlight.Alpha(pa))
					}
					if dimW > 0.02 && dimSVG != nil {
						da := anchorFade * dimW * (0.56 + 0.30*iqDensity)
						sz := float32(8.5)
						pt.Icon(dimSVG, ui.Rect{X: ax - sz/2, Y: cy - sz/2, W: sz, H: sz}, sheenHighlight.Alpha(da))
					}
				}

				// ─── LUMINOUS THEME WAVE SHEEN (ZERO PARTICLES) ───
				spanW := rightEdge - barStartX
				if spanW > 12 {
					sweep := float32(math.Mod(phase*0.55, 1.0))
					bandW := max(float32(28), spanW*0.42)
					bandX := barStartX - bandW*0.35 + sweep*(spanW+bandW*0.70)
					sheenAlpha := float32(0.14) + 0.14*iqDensity + 0.10*ultraBlend + 0.08*fastBlend
					if !kineticActive {
						sheenAlpha *= 0.55
					}
					pt.FillGradient(ui.Rect{X: bandX, Y: trackR.Y, W: bandW, H: trackR.H}, ui.LinearGradient{
						Angle: 90,
						Stops: []ui.GradientStop{
							{Color: sheenHighlight.Alpha(0), At: 0.0},
							{Color: sheenHighlight.Alpha(sheenAlpha), At: 0.5},
							{Color: sheenHighlight.Alpha(0), At: 1.0},
						},
					}, 0)

					// Graduated precision cadence ticks illuminated along the wave crest
					const tickSpacing = float32(7.5)
					tickCount := int(spanW / tickSpacing)
					if tickCount > 24 {
						tickCount = 24
					}
					for i := 0; i < tickCount; i++ {
						tx := barStartX + 4 + float32(i)*tickSpacing
						if tx > rightEdge-5 {
							break
						}
						u := float32(i) / max(float32(1), float32(tickCount-1))
						crestDist := float32(math.Abs(float64(u - sweep)))
						crestBoost := clampF32(1.0-crestDist*3.2, 0, 1)
						edgeFade := min(clampF32((tx-barStartX)/10.0, 0, 1), clampF32((rightEdge-tx)/10.0, 0, 1))
						tickH := float32(3.2) + iqDensity*2.6 + crestBoost*(1.8+ultraBlend*1.4)
						tickA := (0.14 + 0.24*iqDensity + 0.34*crestBoost) * edgeFade
						pt.Fill(ui.Rect{X: tx - 0.75, Y: cy - tickH*0.5, W: 1.5, H: tickH}, sheenHighlight.Alpha(tickA), 0.75)
					}

					// Subtle vector chevrons on Fast / Ultrafast tiers
					if fastBlend > 0.08 && spanW > 24 {
						chevN := 2
						if hyperBlend > 0.4 {
							chevN = 3
						}
						for i := 0; i < chevN; i++ {
							cu := float32(math.Mod(phase*0.85+float64(i)/float64(chevN), 1.0))
							cxv := barStartX + 8 + cu*(spanW-16)
							ef := min(clampF32((cxv-barStartX)/12.0, 0, 1), clampF32((rightEdge-cxv)/12.0, 0, 1))
							ca := fastBlend * ef * (0.45 + 0.30*hyperBlend)
							col := style.RGBA(255, 255, 255, ca)
							pt.Line(cxv-2.4, cy-2.6, cxv+0.8, cy, 1.35, col)
							pt.Line(cxv+0.8, cy, cxv-2.4, cy+2.6, 1.35, col)
						}
					}
				}
			})
		})
	})

	// LAYER 3 (Flush Inset Pure-Flat Thumb housing the Authentic Vendor Brand Dial — ZERO 3D shadow!):
	//   - Codex:  OpenAI Hexagonal Blossom SVG smoothly rotating 0° -> 180° as thinking depth rises!
	//   - Claude: Anthropic 12-Ray Sunburst SVG smoothly blooming & rotating 0° -> 60°!
	//   - AGY:    Gemini 4-Point Sparkle SVG smoothly scaling & intensifying with thinking depth!
	sl.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		p := s.palPeek()
		intelFrac := clampF32(position.Peek(), 0, 1)
		ultraBlend := clampF32(ultra.Peek(), 0, 1)
		hoverAmt := clampF32(hover.Peek(), 0, 1)
		pressAmt := clampF32(press.Peek(), 0, 1.2)
		stretchAmt := clampF32(stretch.Peek(), 0, 0.14)
		cy, _, _, _, _, cx, _, _, ok := geometry(r)
		if !ok {
			return
		}

		_, _, _, coreCol := activeDeepColors(p, intelFrac, ultraBlend)

		switchPulse := float32(0)
		if !st.switchAt.IsZero() && !(p.ReduceMotion || pt.Preferences().ReduceMotion) {
			el := float32(pt.Now().Sub(st.switchAt).Seconds())
			if el >= 0 && el < 0.34 {
				switchPulse = float32(math.Sin(float64(el/0.34)*math.Pi)) * 0.10
			}
		}
		baseScale := float32(1.0) + 0.03*hoverAmt + 0.06*pressAmt + switchPulse
		wKnob := thumbD * baseScale * (1.0 + stretchAmt*0.45)
		hKnob := thumbD * baseScale * (1.0 - stretchAmt*0.15)
		thumbR := ui.Rect{X: cx - wKnob/2, Y: cy - hKnob/2, W: wKnob, H: hKnob}
		thumbRad := min(wKnob, hKnob) / 2

		// Pure flat white disc tucked flush inside the 18px deep starry capsule (ZERO drop shadow!)
		pt.Fill(thumbR, style.Hex("#FFFFFF"), thumbRad)

		// Intelligence scales emblem presence smoothly from Low (0.80) -> XHigh/Max/Ultra (1.05)
		emblemSz := (thumbD * 0.64) * (0.82 + 0.24*intelFrac + 0.06*ultraBlend + switchPulse*0.9)
		emblemAlpha := float32(0.76) + 0.24*intelFrac
		emblemRect := ui.Rect{X: cx - emblemSz/2, Y: cy - emblemSz/2, W: emblemSz, H: emblemSz}

		// Cross-fade authentic vendor emblems seamlessly during tab/agent switches
		if codexW > 0.02 && openaiSVG != nil {
			rot := intelFrac*180.0 + ultraBlend*60.0 + switchPulse*45.0
			pt.Transform(ui.Rotation(rot).Around(cx, cy), func() {
				pt.Icon(openaiSVG, emblemRect, coreCol.Alpha(emblemAlpha*codexW))
			})
		}
		if claudeW > 0.02 && claudeSVG != nil {
			rot := intelFrac*60.0 + switchPulse*30.0
			pt.Transform(ui.Rotation(rot).Around(cx, cy), func() {
				pt.Icon(claudeSVG, emblemRect, coreCol.Alpha(emblemAlpha*claudeW))
			})
		}
		if agyW > 0.02 && geminiSVG != nil {
			pt.Icon(geminiSVG, emblemRect, coreCol.Alpha(emblemAlpha*agyW))
		}
		if piW > 0.02 && piSVG != nil {
			pt.Icon(piSVG, emblemRect, coreCol.Alpha(emblemAlpha*piW))
		}
		if dimW > 0.02 && dimSVG != nil {
			pt.Icon(dimSVG, emblemRect, coreCol.Alpha(emblemAlpha*dimW))
		}
	})
}

type speedTierSpec struct {
	tier  domain.ServiceTier
	label string
	desc  string
	icon  *ui.SVG
}

func (s *desktop) codexSpeedSpecs() []speedTierSpec {
	return []speedTierSpec{
		{
			tier:  domain.TierStandard,
			label: s.tr("Standard"),
			desc:  s.tr("Default speed"),
			icon:  kubai.Gauge(),
		},
		{
			tier:  domain.TierFast,
			label: s.tr("Fast"),
			desc:  s.tr("1.5x speed, higher usage"),
			icon:  kubai.Zap(),
		},
		{
			tier:  domain.TierUltrafast,
			label: s.tr("Ultrafast"),
			desc:  s.tr("Fastest responses for latency-sensitive work"),
			icon:  kubai.Rocket(),
		},
	}
}

func (s *desktop) speedMenuSubtitle(sp speedTierSpec) string {
	switch sp.tier {
	case domain.TierFast:
		return s.tr("1.5x speed, higher usage")
	case domain.TierUltrafast:
		return s.tr("Fastest responses for latency-sensitive work")
	default:
		return s.tr("Default speed")
	}
}

func (s *desktop) speedTierLabel(tier domain.ServiceTier) string {
	switch domain.EffectiveServiceTier(tier, domain.TierStandard) {
	case domain.TierFast:
		return "Fast"
	case domain.TierUltrafast:
		return "Ultrafast"
	default:
		return s.tr("Standard")
	}
}

func speedTierColors(p palette, tier domain.ServiceTier) (bg, border, fg style.Color, icon *ui.SVG) {
	switch domain.EffectiveServiceTier(tier, domain.TierStandard) {
	case domain.TierFast:
		return p.AccentSurface, p.Accent.Alpha(0.42), p.Accent, kubai.Zap()
	case domain.TierUltrafast:
		if p.Mono {
			return p.AccentSurface, p.BorderStrong, p.Text, kubai.Rocket()
		}
		if p.Dark {
			return style.Hex("#8b5cf6").Alpha(0.11), style.Hex("#a78bfa").Alpha(0.32), style.Hex("#b5a7e8"), kubai.Rocket()
		}
		return style.Hex("#7c3aed").Alpha(0.11), style.Hex("#7c3aed").Alpha(0.35), style.Hex("#6d28d9"), kubai.Rocket()
	default:
		return p.Surface, p.BorderSubtle, p.TextMuted, kubai.Gauge()
	}
}

type composerPickerOpts struct {
	Key                  string
	AllowSwitchRT        bool
	ReadOnly             bool
	Disabled             bool
	DisabledReason       string
	ModelOnly            bool   // omit effort bar & Thinking Deck; close immediately on model pick
	TriggerLabel         string // optional custom trigger label (e.g. Auto mode) when ModelOnly
	ExcludeOrchestrator  bool   // hide composite multi-model orchestrator entries
	RuntimeID            string
	Model                string
	FallbackModel        string
	Effort               domain.EffortLevel
	ModelEfforts         map[string]domain.EffortLevel
	SpeedTier            domain.ServiceTier
	Orchestrator         *domain.OrchestratorConfig
	PermissionMode       domain.PermissionMode
	QuickOpen            *bool
	FullOpen             *bool
	StartFull            bool
	OnSelectModel        func(rt, model string)
	OnSelectEffort       func(domain.EffortLevel)
	OnSelectSpeed        func(domain.ServiceTier)
	OnSelectOrchestrator func(*domain.OrchestratorConfig)
	OnSelectMode         func(domain.PermissionMode)
}

func shortModelDisplay(name string) string {
	s := strings.TrimSpace(name)
	for _, prefix := range []string{"claude ", "gemini ", "claude-", "gemini-"} {
		if strings.HasPrefix(strings.ToLower(s), prefix) && len(s) > len(prefix) {
			return strings.TrimSpace(s[len(prefix):])
		}
	}
	return s
}

func permissionModeIcon(mode domain.PermissionMode) *ui.SVG {
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeFullAccess:
		return kubai.ShieldOff()
	case domain.ModeAuto:
		return kubai.ShieldCheck()
	case domain.ModeAutoAcceptEdits:
		return kubai.PenLine()
	default:
		return kubai.Lock()
	}
}

func (s *desktop) permissionModeFullLabel(mode domain.PermissionMode) string {
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeFullAccess:
		return s.tr("Full access")
	case domain.ModeAuto:
		return s.tr("Auto")
	case domain.ModeAutoAcceptEdits:
		return s.tr("Auto-accept edits")
	default:
		return s.tr("Supervised")
	}
}

func (s *desktop) permissionModeShortDesc(mode domain.PermissionMode) string {
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeFullAccess:
		return s.tr("Allow commands and edits without prompts.")
	case domain.ModeAuto:
		return s.tr("Auto-approve routine actions; confirm risky ones.")
	case domain.ModeAutoAcceptEdits:
		return s.tr("Auto-approve edits, ask before other actions.")
	default:
		return s.tr("Ask before commands and file changes.")
	}
}

// bindPickerOpen bridges the composer fields to the signals used by MyGo overlays.
func (s *desktop) bindPickerOpen(flag *bool) *ui.Signal[bool] {
	if flag == nil {
		return nil
	}
	rx := s.rxInit()
	var open *ui.Signal[bool]
	mirror := func(value bool) { *flag = value }
	switch flag {
	case &s.modelPopOpen:
		open, mirror = rx.modelPopOpen, s.setModelPopOpen
	case &s.newModelPopOpen:
		open, mirror = rx.newModelPopOpen, s.setNewModelPopOpen
	case &s.effortPopOpen:
		open, mirror = rx.effortPopOpen, s.setEffortPopOpen
	case &s.newEffortPopOpen:
		open, mirror = rx.newEffortPopOpen, s.setNewEffortPopOpen
	case &s.speedPopOpen:
		open, mirror = rx.speedPopOpen, s.setSpeedPopOpen
	case &s.newSpeedPopOpen:
		open, mirror = rx.newSpeedPopOpen, s.setNewSpeedPopOpen
	case &s.composerSpeedMenuOpen:
		open, mirror = rx.composerSpeedMenu, s.setComposerSpeedMenuOpen
	case &s.composerPermMenuOpen:
		open, mirror = rx.composerPermMenuOpen, s.setComposerPermMenuOpen
	case &s.newPermMenuOpen:
		open, mirror = rx.newPermMenuOpen, s.setNewPermMenuOpen
	case &s.settingsModelPopOpen:
		open = rx.settingsModelPopOpen
	case &s.settingsProjectModelPopOpen:
		open = rx.settingsProjectModelPopOpen
	case &s.settingsProjectEffortPopOpen:
		open = rx.settingsProjectEffortPopOpen
	case &s.settingsTitleModelPopOpen:
		open = rx.settingsTitleModelPopOpen
	default:
		open = ui.NewSignal(*flag)
	}
	ui.Watch(open.Get, func(value, _ bool) {
		if *flag != value {
			mirror(value)
			s.syncBrowserFastInput()
		}
	})
	return open
}

func (s *desktop) setModelPickerSearch(value string) {
	s.modelSearch = value
	s.rxInit().modelSearch.Set(value)
}

func (s *desktop) setModelPickerIndex(index int) {
	s.modelSelectedIdx = index
	s.rxInit().modelSelectedIdx.Set(index)
}

func (s *desktop) modelSelectorPill(
	key, runtimeID string,
	current func() string,
	fallback string,
	open *ui.Signal[bool],
	disabled, fullWidth bool,
	placement overlay.Placement,
	onSelect func(string),
) {
	rx := s.rxInit()
	shown := func() string {
		_ = rx.probesRev.Get()
		_ = rx.language.Get()
		if current() != "" || fallback != "" {
			return displayModelName(s, runtimeID, current(), fallback)
		}
		label := s.tr("CLI default")
		if def, ok := s.defaultModelFor(runtimeID); ok && def.Name != "" {
			label += " (" + def.Name + ")"
		}
		return label
	}
	height := float32(24)
	width := style.Attr{}
	labelWidth := style.MaxWidth(164)
	if fullWidth {
		height, width, labelWidth = 34, style.Width(style.Fill), style.Grow(1)
	}
	expanded := func() bool { return open != nil && open.Get() && !disabled }
	button := ui.ButtonBase().Key(key).Label(shown).Expanded(expanded).Disabled(disabled).Style(
		width, style.Height(height), style.Padding(0, 9), style.Gap(6), style.Align(style.Center),
		style.Cursor(style.CursorPointer), style.Disabled(style.Cursor(style.CursorNotAllowed), style.Opacity(0.55)),
		glassFieldStyle(s.pal, nil),
		s.palStyle(func(p palette) style.Attr {
			if expanded() {
				return style.Of(style.Background(settingsGlassControlBg(p, true)), style.BorderColor(p.Accent.Alpha(0.75)))
			}
			return style.Attr{}
		}),
	)
	button.Children(func() {
		ui.DynamicOn(func() string {
			_ = rx.probesRev.Get()
			return s.effectiveModelID(runtimeID, current(), fallback)
		}, func(id string) {
			modelLogo(runtimeID, id, 14)
		})
		ui.Text(shown).Style(
			labelWidth, style.FontSize(12), style.FontWeight(540), style.SingleLine(true), style.Ellipsis("…"),
			style.MinWidth(0), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
		)
		s.pickerChevron(expanded)
	})

	if open == nil {
		return
	}
	ui.Watch(open.Get, func(next, _ bool) {
		if !next {
			return
		}
		if disabled {
			open.Set(false)
			return
		}
		s.setModelPickerSearch("")
		s.setModelPickerIndex(-1)
	})
	if disabled {
		return
	}
	liquidPopover(key+"-pop", button, open, placement, s.pal, s.stageAnimActive, func() {
		choose := func(id string) {
			open.Set(false)
			if onSelect != nil {
				onSelect(id)
			}
		}
		models := ui.NewMemoFunc(func() []domain.ModelInfo {
			_ = rx.probesRev.Get()
			active := strings.TrimSpace(current())
			text := strings.ToLower(strings.TrimSpace(rx.modelSearch.Get()))
			var list []domain.ModelInfo
			if active != "" && !s.hasLiveModel(runtimeID, active) && strings.Contains(strings.ToLower(active), text) {
				list = append(list, domain.ModelInfo{ID: active, Name: active})
			}
			for _, model := range s.runtimeModels(runtimeID) {
				if strings.Contains(strings.ToLower(model.Name), text) || strings.Contains(strings.ToLower(model.ID), text) {
					list = append(list, model)
				}
			}
			return list
		}, func(before, after []domain.ModelInfo) bool {
			return slices.EqualFunc(before, after, func(a, b domain.ModelInfo) bool {
				return a.ID == b.ID && a.Name == b.Name && a.ResolvedID == b.ResolvedID && slices.Equal(a.Aliases, b.Aliases)
			})
		})
		ui.Column().Style(style.Width(272), style.Gap(4)).Children(func() {
			ui.Row().Style(style.Align(style.Center), style.Padding(2, 6, 4, 6)).Children(func() {
				ui.Text(s.trSig("Select model")).Style(
					style.FontSize(11.5), style.FontWeight(620), style.Grow(1),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)
				ui.Show(func() bool { return current() != "" }, func() {
					settingsGlassButton(s.pal, key+"-use-default", s.trSig("CLI default"), nil, false, false, false, func() { choose("") })
				})
			})

			rows := make(map[string]ui.Element)
			search := s.glassSearchInput(key+"-search", rx.modelSearch, s.trSig("Search models…"), 30)
			search.OnTextKey(func(ev ui.TextKey) bool {
				if ev.Mods != 0 {
					return false
				}
				items := models.Peek()
				if len(items) == 0 {
					return false
				}
				idx := rx.modelSelectedIdx.Peek()
				switch ev.Key {
				case ui.KeyDown:
					idx = (idx + 1) % len(items)
				case ui.KeyUp:
					if idx <= 0 {
						idx = len(items)
					}
					idx--
				case ui.KeyEnter:
					if idx >= 0 && idx < len(items) {
						choose(items[idx].ID)
						return true
					}
					return false
				default:
					return false
				}
				s.setModelPickerIndex(idx)
				if row, ok := rows[items[idx].ID]; ok {
					row.ScrollIntoView(ui.ScrollIntoViewOptions{})
				}
				return true
			})
			ui.Watch(rx.modelSearch.Get, func(value, _ string) {
				s.modelSearch = value
				s.setModelPickerIndex(-1)
			})
			ui.Watch(func() int { return len(models.Get()) }, func(n, _ int) {
				if rx.modelSelectedIdx.Peek() >= n {
					s.setModelPickerIndex(-1)
				}
			})
			scroll := ui.NewScrollState()
			ui.ScrollView().Key(key+"-scroll").TrackScroll(scroll).Style(
				style.MaxHeight(260), style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0),
			).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
				list := ui.Column().Key(key+"-list").Style(style.Width(style.Fill), style.Gap(2))
				options := s.newPickerMenuHighlight(list, key+"-list-hl", 8, func() string {
					items := models.Get()
					if idx := rx.modelSelectedIdx.Get(); idx >= 0 && idx < len(items) {
						return items[idx].ID
					}
					return ""
				})
				stagger := beginMenuStagger(list, key+"-list", len(models.Peek()), s.reduceMotionPeek(), s.themeWaveActivePeek())
				list.Children(func() {
					ui.For(models.Get, func(model domain.ModelInfo) string { return model.ID }, func(model domain.ModelInfo) {
						selected := func() bool {
							active := current()
							if active == "" {
								active = fallback
							}
							return model.MatchesID(active)
						}
						row := ui.ButtonBase().Key(key+"-opt-"+model.ID).Label(model.Name).AccessSelected(selected).
							Style(
								style.Width(style.Fill), style.Height(32), style.Padding(0, 8), style.Gap(8), style.Radius(8),
								style.Justify(style.Start), style.Cursor(style.CursorPointer), style.BorderWidth(1),
								s.palStyle(func(p palette) style.Attr {
									return menuRowReflowTransition(p, s.reduceMotion(), s.themeWaveActive())
								}),
							)
						options.bind(row, model.ID, selected)
						rows[model.ID] = row
						ui.OnCleanup(func() { delete(rows, model.ID) })
						idx := slices.IndexFunc(models.Peek(), func(option domain.ModelInfo) bool { return option.ID == model.ID })
						stagger.Apply(row, idx, 1)
						row.Children(func() {
							modelLogo(runtimeID, model.ID, 15)
							ui.Text(model.Name).Style(
								style.FontSize(12.5), style.FontWeight(500), style.SingleLine(true), style.Ellipsis("…"),
								style.Grow(1), style.MinWidth(0), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
						}).OnClick(func() { choose(model.ID) })
					})
				})
				ui.Show(func() bool { return len(models.Get()) == 0 }, func() {
					s.modelPickerEmpty(key, runtimeID)
				})
			})
			s.modelCustomInput(key, choose)
		})
	})
}

func (s *desktop) modelPickerEmpty(key, runtimeID string) {
	rx := s.rxInit()
	ui.Row().Style(style.Width(style.Fill), style.Padding(8), style.Gap(8), style.Align(style.Center)).Children(func() {
		ui.Show(func() bool {
			_ = rx.probesRev.Get()
			return s.isProbingRuntime(runtimeID)
		}, func() {
			paintSpinningIcon("model-picker-spin-"+runtimeID, kubai.LoaderCircle(), 13, 13,
				s.palColor(func(p palette) style.Color { return p.Accent }), time.Second, s.reduceMotion)
			ui.Text(s.trSig("Loading models…")).Style(
				style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			)
		}, func() {
			ui.Text(func() string {
				if strings.TrimSpace(rx.modelSearch.Get()) != "" {
					return s.trSig("No matching models")()
				}
				return s.trSig("No models available")()
			}).Style(
				style.FontSize(12), style.Grow(1), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			)
			ui.Show(func() bool { return strings.TrimSpace(rx.modelSearch.Get()) == "" }, func() {
				settingsGlassButton(s.pal, key+"-reprobe", s.trSig("Re-detect"), kubai.RefreshCw(), false, false, false, s.probeForce)
			})
		})
	})
}

func (s *desktop) modelCustomInput(key string, choose func(string)) {
	draft := s.rxInit().customModelDraft
	apply := func() {
		if value := strings.TrimSpace(draft.Peek()); value != "" {
			s.customModelDraft = ""
			draft.Set("")
			choose(value)
		}
	}
	ui.Box().Style(
		style.Width(style.Fill), style.Height(1), style.Margin(4, 0),
		style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
	)
	ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
			label := s.trSig("Custom model ID…")
			glassFieldInput(s.pal, draft, field.InputProps{Variant: field.InputOutlined, Size: ltheme.Small}).
				Placeholder(label).OnSubmit(apply).OnChange(func() { s.customModelDraft = draft.Peek() }).
				Key(key+"-custom").Label(label).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5))
		})
		lobeBtn(s.pal, key+"-apply-custom", s.trSig("Apply"), btnOpts{
			Variant: action.Primary, Size: ltheme.Small, DisabledFn: func() bool { return strings.TrimSpace(draft.Get()) == "" },
		}).OnClick(apply)
	})
}

func (s *desktop) pickerChevron(expanded func() bool) {
	rotation := s.animateEffortValue(func() float32 { return 180 * boolToF32(expanded()) },
		ui.Animation{Duration: 160 * time.Millisecond, Ease: ui.EaseOut})
	ui.Icon(kubai.ChevronDown()).Style(
		style.FontSize(11.5), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
		ui.LivePose(func() style.Transform { return style.Transform{Rotate: rotation.Get()} }),
	)
}

type pickerMenuHighlight struct {
	pal     func() palette
	hover   *ui.Signal[string]
	glide   *ui.Signal[bool]
	active  func() string
	cursor  *ui.Memo[menuActiveHighlight]
	mounted *ui.Set[string]
	items   map[string]pickerHighlightRow
	paint   func(*ui.Painter, ui.Rect, float32)
}

type pickerHighlightRow struct {
	el   ui.Element
	skip func() bool
}

func (s *desktop) newPickerMenuHighlight(host ui.Element, key string, radius float32, keyboard func() string) *pickerMenuHighlight {
	h := s.pickerHighlightRows(radius, keyboard)
	s.attachPickerHighlight(h, host, key, radius, nil)
	return h
}

func (s *desktop) pickerHighlightRows(radius float32, keyboard func() string) *pickerMenuHighlight {
	h := &pickerMenuHighlight{
		pal: s.pal, hover: ui.NewSignal(""), glide: ui.NewSignal(false),
		items: make(map[string]pickerHighlightRow), mounted: ui.NewSet[string](),
		paint: func(pt *ui.Painter, r ui.Rect, alpha float32) {
			paintGlassHoverHighlight(pt, s.palPeek(), r, radius, alpha)
		},
	}
	h.cursor = resolveMenuActiveHighlight(keyboard, h.hover.Get)
	h.active = func() string {
		k := h.cursor.Get().Key
		if k != "" && h.mounted.Has(k) && !h.items[k].skip() {
			return k
		}
		return ""
	}
	return h
}

func (s *desktop) attachPickerHighlight(h *pickerMenuHighlight, host ui.Element, key string, radius float32, scroll *ui.ScrollState) {
	attachSlidingMenuHighlightReactive(host, key, h.active, func() []menuHighlightItem {
		list := make([]menuHighlightItem, 0, len(h.items))
		for k, item := range h.items {
			list = append(list, menuHighlightItem{Key: k, El: item.el})
		}
		return list
	}, func() menuHighlightOpts {
		p := s.pal()
		return menuHighlightOpts{
			Radius: radius, ReduceMotion: s.reduceMotion(), Instant: p.InstantTransition || s.themeWaveActive(),
			KeyboardTriggered: h.cursor.Get().FromKeyboard, Scroll: scroll,
		}
	}, h.glide, func(pt *ui.Painter, r ui.Rect, _, _, alpha float32) { h.paint(pt, r, alpha) })
	ui.Effect(func() { _ = s.pal(); host.Repaint() })
	if scroll != nil {
		ui.Effect(func() {
			_ = scroll.Y()
			host.Repaint()
		})
	}
}

func (h *pickerMenuHighlight) track(row ui.Element, key string, skip func() bool, onHover func(bool)) {
	h.trackSlot(row, row, key, skip, onHover)
}

// trackSlot tracks pointer hover on hitEl (e.g. a gapless outer row wrapper) while
// measuring highlight capsule geometry from visualEl so moving between rows never
// hits an inter-row hover dead-zone.
func (h *pickerMenuHighlight) trackSlot(hitEl, visualEl ui.Element, key string, skip func() bool, onHover func(bool)) {
	h.items[key] = pickerHighlightRow{visualEl, skip}
	h.mounted.Add(key)
	ui.OnCleanup(func() {
		if h.items[key].el == visualEl {
			h.mounted.Delete(key)
			delete(h.items, key)
			if h.hover.Peek() == key {
				h.hover.Set("")
			}
		}
	})
	hitEl.OnHover(func(over bool) {
		if onHover != nil {
			onHover(over)
		}
		if over {
			h.hover.Set(key)
		} else if h.hover.Peek() == key {
			h.hover.Set("")
		}
	})
}

func (h *pickerMenuHighlight) bind(row ui.Element, key string, selected func() bool) {
	h.track(row, key, selected, nil)
	row.Style(style.BorderWidth(1), style.Dynamic(func() style.Attr {
		p := h.pal()
		if selected() {
			return style.Of(style.Background(settingsGlassActivePillBg(p)), style.BorderColor(p.Accent.Alpha(0.32)), p.TransitionAttr)
		}
		return style.Of(
			style.Background(style.Transparent), style.BorderColor(style.Transparent),
			style.FocusVisible(style.BorderColor(p.Accent.Alpha(0.50))), p.TransitionAttr,
		)
	}))
	paintElasticPillFallbackReactive(row, func() bool { return h.active() == key && !selected() }, h.glide.Get, 0, h.paint)
}

func (s *desktop) prepareFullModelPicker(_ bool, _ string) {
	rx := s.rxInit()
	s.setModelPickerSearch("")
	s.setModelPickerIndex(-1)
	s.modelSearchFocus = true
	s.clearModelPickerMenus()
	s.modelProviderTab = ""
	rx.modelProviderTab.Set("")
	// Some installed CLIs report model metadata only after the account probe.
	for _, desc := range domain.RegisteredRuntimes() {
		rt := desc.ID
		info := s.probes[rt]
		if info.Available && len(info.Models) == 0 && info.Account == nil && !s.isProbingRuntime(rt) {
			s.probe()
			break
		}
	}
}

func (s *desktop) unifiedModelSelectorPill(
	_ palette,
	key, currentRT, currentModel string,
	legacyOpen *bool,
	disabled bool,
	placement overlay.Placement,
	onSelect func(rt, model string),
) {
	rx := s.rxInit()
	open := s.bindPickerOpen(legacyOpen)
	fallback := func() string { _ = rx.settingsRev.Get(); return s.runtimeSettings.ConfigFor(currentRT).Model }
	label := func() string {
		_ = rx.probesRev.Get()
		_ = rx.language.Get()
		return displayModelName(s, currentRT, currentModel, fallback())
	}
	expanded := func() bool { return open != nil && open.Get() && !disabled }
	btn := ui.ButtonBase().Key(key).Label(label).Expanded(expanded).Disabled(disabled).Style(
		style.Height(26), style.Padding(0, 9), style.Gap(6), style.Radius(7), style.Align(style.Center),
		style.Shrink(1), style.MinWidth(0), glassFieldStyle(s.pal, nil),
		style.Cursor(style.CursorPointer), style.Disabled(style.Cursor(style.CursorNotAllowed), style.Opacity(0.55)),
	)
	btn.Children(func() {
		ui.DynamicOn(func() string {
			_ = rx.probesRev.Get()
			return s.effectiveModelID(currentRT, currentModel, fallback())
		}, func(id string) {
			modelLogo(currentRT, id, 14)
		})
		ui.Text(label).Style(
			style.FontSize(12), style.FontWeight(550), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
		)
		s.pickerChevron(expanded)
	})
	if open == nil || disabled {
		return
	}
	liquidPopover(key+"-pop", btn, open, placement, s.pal, s.stageAnimActive, func() {
		choose := func(rt, model string) {
			open.Set(false)
			if onSelect != nil {
				onSelect(rt, model)
			}
		}
		options := func() composerPickerOpts {
			return composerPickerOpts{AllowSwitchRT: true, RuntimeID: currentRT, Model: currentModel, FallbackModel: fallback()}
		}
		catalog := func() []pickerProviderGroup {
			_ = rx.probesRev.Get()
			_ = rx.mpRev.Get()
			_ = rx.language.Get()
			return s.buildPickerCatalog(options())
		}
		ui.Column().Style(style.Width(272), style.Gap(4)).Children(func() {
			ui.Row().Style(style.Align(style.Center), style.Padding(2, 6, 4, 6)).Children(func() {
				ui.Text(s.trSig("Select model")).Style(
					style.FontSize(11.5), style.FontWeight(620), style.Grow(1),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)
				settingsGlassButton(s.pal, key+"-open-rt-settings", s.trSig("Settings"), kubai.Settings(), false, false, false, func() {
					open.Set(false)
					s.openSettings(1, currentRT)
				})
			})
			ui.ScrollView().Key(key+"-scroll").Style(
				style.MaxHeight(300), style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0),
			).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
				list := ui.Column().Key(key+"-list").Style(style.Width(style.Fill), style.Gap(2))
				highlight := s.newPickerMenuHighlight(list, key+"-list-hl", 7, nil)
				list.Children(func() {
					ui.For(catalog, func(group pickerProviderGroup) string { return group.Key }, func(group pickerProviderGroup) {
						ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
							ui.For(group.Models, func(model pickerCanonicalModel) string { return model.CanonicalKey }, func(model pickerCanonicalModel) {
								selected := func() bool { return s.isCanonicalModelSelected(model, options()) }
								row := ui.ButtonBase().Key(key+"-"+model.CanonicalKey).Label(model.DisplayName).AccessSelected(selected).Style(
									style.Width(style.Fill), style.Height(32), style.Padding(0, 8), style.Gap(8), style.Radius(7),
									style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
								)
								highlight.bind(row, model.CanonicalKey, selected)
								row.Children(func() {
									modelLogo(model.PrimaryRT, model.PrimaryModel.ID, 15)
									ui.Text(model.DisplayName).Style(
										style.FontSize(12.5), style.FontWeight(500), style.SingleLine(true), style.Ellipsis("…"),
										style.Grow(1), style.MinWidth(0), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									)
								}).OnClick(func() {
									rt, id := s.canonicalSelectTarget(model, currentRT)
									choose(rt, id)
								})
							})
						})
					})
				})
			})
			s.modelCustomInput(key, func(id string) { choose(currentRT, id) })
		})
	})
}

func (s *desktop) effortSliderControl(
	key, runtimeID, modelID string,
	current *ui.Signal[domain.EffortLevel],
	disabled bool,
	showDesc bool,
	onChange func(domain.EffortLevel),
) {
	rx := s.rxInit()
	levels := ui.NewMemoFunc(func() []domain.EffortLevel {
		_ = rx.probesRev.Get()
		return s.effortsForModel(runtimeID, modelID)
	}, slices.Equal)
	active := func() domain.EffortLevel {
		items := levels.Get()
		if len(items) == 0 {
			return domain.EffortDefault
		}
		return items[effortIndex(items, current.Get())]
	}
	ink := s.palColor(func(p palette) style.Color {
		switch active() {
		case domain.EffortUltra:
			return ultraAccentColor(p.Dark)
		case domain.EffortDefault:
			return p.TextMuted
		default:
			return p.Accent
		}
	})
	label := func() string { _ = rx.language.Get(); return s.effortLabel(active()) }
	ui.Column().Key(key).Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
			ui.Icon(kubai.Brain()).Style(style.FontSize(14), style.TextColor(ink), style.NoShrink(true))
			ui.Text(s.trSig("Thinking level")).Style(
				style.FontSize(12.5), style.FontWeight(600), style.Grow(1), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Text(label).Style(
				style.FontSize(11), style.FontWeight(620), style.TextColor(ink), style.Padding(2, 8),
				style.Radius(999), style.BorderWidth(1), style.SingleLine(true),
				style.Background(func() style.Color { return ink().Alpha(0.14) }),
				style.BorderColor(func() style.Color { return ink().Alpha(0.35) }),
			)
		})

		ui.Dynamic(func() {
			items := levels.Get()
			if len(items) <= 1 {
				return
			}
			commit := func(level domain.EffortLevel) {
				if level != current.Peek() {
					current.Set(level)
					if onChange != nil {
						onChange(level)
					}
				}
			}
			s.tactileEffortSliderStyled(s.palPeek(), key+"-slider", runtimeID, items, active, domain.TierStandard,
				style.Transparent, style.Transparent, false, disabled, commit)
			ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween), style.Align(style.Center)).Children(func() {
				for _, level := range items {
					stepLabel := func() string { _ = rx.language.Get(); return s.effortLabel(level) }
					ui.ButtonBase().Key(key+"-tick-"+string(level)).Label(stepLabel).Disabled(disabled).Style(
						style.Padding(2, 4), style.Radius(5), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							if active() == level {
								return style.Of(style.TextColor(ink()), p.TransitionAttr)
							}
							return style.Of(style.TextColor(p.TextSubtle), style.Hover(style.Background(p.SurfaceHover)), p.TransitionAttr)
						}),
					).Children(func() {
						ui.Text(stepLabel).Style(style.FontSize(11), style.FontWeight(480), style.SingleLine(true))
					}).OnClick(func() { commit(level) })
				}
			})
		})

		if showDesc {
			ui.Text(func() string {
				_ = rx.language.Get()
				level := active()
				desc := s.effortDescription(level)
				if level == domain.EffortDefault {
					if def := s.defaultEffortForModel(runtimeID, modelID); def != domain.EffortDefault {
						desc += " (" + s.effortLabel(def) + ")"
					}
				}
				return desc
			}).Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
		}
	})
}

func (s *desktop) effortPopoverPill(
	_ palette,
	key, runtimeID string,
	eff domain.EffortLevel,
	legacyOpen *bool,
	disabled bool,
	height float32,
	onChange func(domain.EffortLevel),
) {
	open := s.bindPickerOpen(legacyOpen)
	selected := ui.NewSignal(eff)
	expanded := func() bool { return open != nil && open.Get() && !disabled }
	label := func() string { _ = s.rxInit().language.Get(); return s.effortLabel(selected.Get()) }
	btn := ui.ButtonBase().Key(key).Label(func() string { return s.trSig("Thinking level")() + " · " + label() }).
		Expanded(expanded).Disabled(disabled).Style(
		style.Height(height), style.Padding(0, 8), style.Gap(5), style.Radius(7), style.Align(style.Center),
		style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1),
		style.Disabled(style.Opacity(0.55), style.Cursor(style.CursorNotAllowed)),
		s.palStyle(func(p palette) style.Attr {
			bg, bd, ink := p.Surface, p.BorderSubtle, p.TextMuted
			if selected.Get() != domain.EffortDefault {
				bg, bd, ink = p.AccentSurface, p.Accent.Alpha(0.35), p.Accent
			}
			if expanded() {
				bd = p.BorderStrong
			}
			return style.Of(
				style.Background(bg), style.BorderColor(bd), style.TextColor(ink),
				style.Hover(style.BorderColor(p.BorderStrong)), p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		ui.Icon(kubai.Brain()).Style(style.FontSize(12.5), style.NoShrink(true))
		ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(580), style.SingleLine(true))
		s.pickerChevron(expanded)
	})
	if open == nil || disabled {
		return
	}
	liquidPopover(key+"-pop", btn, open, overlay.Top, s.pal, s.stageAnimActive, func() {
		ui.Column().Style(style.Width(288), style.Padding(2, 4)).Children(func() {
			s.effortSliderControl(key+"-slider-ctrl", runtimeID, "", selected, false, true, onChange)
		})
	})
}

func (s *desktop) composerEffortPill(p palette, t domain.Thread, disabled bool) {
	eff := s.effectiveThreadEffort(t)
	s.effortPopoverPill(p, "composer-effort-"+t.ID, t.Runtime, eff, &s.effortPopOpen, disabled, 24, func(next domain.EffortLevel) {
		s.updateThreadConfig(t.ID, nil, nil, &next, nil, nil)
	})
}

func (s *desktop) speedTierBadge(_ palette, tier domain.ServiceTier) {
	tier = domain.EffectiveServiceTier(tier, domain.TierStandard)
	if tier == domain.TierStandard {
		return
	}
	_, _, _, icon := speedTierColors(s.palPeek(), tier)
	ui.Row().Style(
		style.Height(18), style.Padding(0, 6), style.Gap(3.5), style.Radius(5), style.Align(style.Center), style.NoShrink(true),
		s.palStyle(func(p palette) style.Attr {
			bg, _, ink, _ := speedTierColors(p, tier)
			wash := bg.Alpha(0.75)
			if p.Dark {
				wash, ink = ink.Alpha(0.10), ink.Alpha(0.86)
			}
			return style.Of(style.Background(wash), style.TextColor(ink))
		}),
	).Children(func() {
		ui.Icon(icon).Style(style.Width(10.5), style.Height(10.5), style.FontSize(10.5), style.NoShrink(true))
		ui.Text(func() string {
			_ = s.rxInit().language.Get()
			return s.speedTierLabel(tier)
		}).Style(style.FontSize(10.5), style.FontWeight(540), style.SingleLine(true))
	})
}

func (s *desktop) speedTierPill(_ palette, key string, current domain.ServiceTier, legacyOpen *bool, disabled bool, height float32, onChange func(domain.ServiceTier)) {
	selected := ui.NewSignal(domain.EffectiveServiceTier(current, domain.TierStandard))
	s.speedPickerPill(key, height, s.bindPickerOpen(legacyOpen), selected, func() []speedTierSpec {
		_ = s.rxInit().language.Get()
		return s.codexSpeedSpecs()
	}, func() bool { return disabled }, false, onChange)
}

func (s *desktop) composerSpeedToolbarBtn(_ palette, key, runtimeID, modelID string, current domain.ServiceTier, legacyOpen *bool, locked bool, onChange func(domain.ServiceTier)) {
	rx := s.rxInit()
	open := s.bindPickerOpen(legacyOpen)
	supported := domain.RuntimeSupportsSpeed(runtimeID)
	model := ui.NewMemo(func() string {
		_ = rx.probesRev.Get()
		_ = rx.settingsRev.Get()
		return s.effectiveModelID(runtimeID, modelID, s.runtimeSettings.ConfigFor(runtimeID).Model)
	})
	specs := ui.NewMemoFunc(func() []speedTierSpec {
		_ = rx.probesRev.Get()
		_ = rx.language.Get()
		return s.serviceTiersForModel(runtimeID, model.Get())
	}, slices.Equal)
	committed := func() domain.ServiceTier {
		// Keep the configured tier when the runtime can still resolve it.
		_ = rx.probesRev.Get()
		if supported && len(specs.Get()) > 0 {
			return s.resolvedServiceTier(runtimeID, model.Get(), current)
		}
		return domain.TierStandard
	}
	selected := ui.NewSignal(ui.Untrack(committed))
	ui.Watch(committed, func(next, _ domain.ServiceTier) { selected.Set(next) })
	disabled := func() bool { return locked || !supported || len(specs.Get()) <= 1 }
	btn := s.speedPickerPill(key, 26, open, selected, specs.Get, disabled, true, onChange)
	if !supported {
		overlay.Tooltip(btn, s.trSig("Current agent does not support speed tiers"), overlay.TooltipProps{})
	} else {
		ui.Show(func() bool { return len(specs.Get()) <= 1 }, func() {
			overlay.Tooltip(btn, s.trSig("Current model does not support speed tiers"), overlay.TooltipProps{})
		})
	}
}

func (s *desktop) speedPickerPill(
	key string,
	height float32,
	open *ui.Signal[bool],
	selected *ui.Signal[domain.ServiceTier],
	specs func() []speedTierSpec,
	disabled func() bool,
	toolbar bool,
	onChange func(domain.ServiceTier),
) ui.Element {
	label := func() string {
		_ = s.rxInit().language.Get()
		return s.speedTierLabel(selected.Get())
	}
	expanded := func() bool { return open != nil && open.Get() && !disabled() }
	borderWidth := float32(1)
	if toolbar {
		borderWidth = 0
	}
	btn := ui.ButtonBase().Key(key).
		Label(func() string { return s.trSig("Speed tier")() + " · " + label() }).
		Expanded(expanded).Disabled(disabled).Style(
		style.Height(height), style.Padding(0, 8), style.Gap(5), style.Radius(7),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(borderWidth), style.Cursor(style.CursorPointer),
		style.Disabled(style.Cursor(style.CursorNotAllowed), style.Opacity(0.55)),
		s.palStyle(func(p palette) style.Attr {
			tier := selected.Get()
			bg, border, ink, _ := speedTierColors(p, tier)
			if toolbar {
				bg = style.Transparent
				if expanded() {
					bg = p.SurfaceHover
					if tier == domain.TierStandard {
						ink = p.Text
					}
				}
				return style.Of(
					style.Background(bg), style.TextColor(ink), style.Hover(style.Background(p.SurfaceHover)), p.TransitionAttr,
					style.Disabled(style.TextColor(p.TextSubtle)),
				)
			}
			if expanded() {
				border = p.BorderStrong
			}
			return style.Of(style.Background(bg), style.BorderColor(border), style.TextColor(ink),
				style.Hover(style.BorderColor(p.BorderStrong)), p.TransitionAttr)
		}),
	)
	btn.Children(func() {
		ui.Icon(func() *ui.SVG {
			tier := selected.Get()
			if toolbar && tier != domain.TierUltrafast {
				return kubai.Zap()
			}
			_, _, _, icon := speedTierColors(s.pal(), tier)
			return icon
		}).Style(style.FontSize(12), style.NoShrink(true))
		ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(540), style.SingleLine(true))
		s.pickerChevron(expanded)
	})
	if open == nil {
		return btn
	}
	ui.Watch(func() bool { return open.Get() && disabled() }, func(closePicker, _ bool) {
		if closePicker {
			open.Set(false)
		}
	})
	liquidPopover(key+"-pop", btn, open, overlay.Top, s.pal, s.stageAnimActive, func() {
		ui.Column().Style(style.Width(252), style.Gap(4)).Children(func() {
			ui.Text(s.trSig("Speed tier")).Style(
				style.FontSize(11), style.FontWeight(600), style.Padding(2, 8, 4, 8),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
			listKey := key + "-speed-list"
			if toolbar {
				listKey = key + "-tb-speed-list"
			}
			list := ui.Column().Key(listKey).Style(style.Width(style.Fill), style.Gap(3))
			hlKey := strings.TrimSuffix(listKey, "-list") + "-hl"
			highlight := s.newPickerMenuHighlight(list, hlKey, 9, nil)
			stagger := beginMenuStagger(list, listKey, len(ui.Untrack(specs)), s.reduceMotionPeek(), s.themeWaveActivePeek())
			list.Children(func() {
				ui.For(specs, func(opt speedTierSpec) domain.ServiceTier { return opt.tier }, func(opt speedTierSpec) {
					active := func() bool { return selected.Get() == opt.tier }
					id := key + "-opt-" + string(opt.tier)
					row := ui.ButtonBase().Key(id).Label(opt.label).AccessSelected(active).Style(
						style.Width(style.Fill), style.Padding(6, 9), style.Gap(8), style.Radius(9),
						style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
					)
					highlight.bind(row, id, active)
					if opt.tier != domain.TierStandard {
						row.Style(s.palStyle(func(p palette) style.Attr {
							if active() {
								bg, bd, ink, _ := speedTierColors(p, opt.tier)
								return style.Of(style.Background(bg), style.BorderColor(bd), style.TextColor(ink))
							}
							return style.Of(style.TextColor(p.Text))
						}))
					}
					items := ui.Untrack(specs)
					stagger.Apply(row, slices.IndexFunc(items, func(item speedTierSpec) bool { return item.tier == opt.tier }), 1)
					ink := s.palColor(func(p palette) style.Color {
						if opt.tier == domain.TierStandard && active() {
							return p.Accent
						}
						_, _, color, _ := speedTierColors(p, opt.tier)
						return color
					})
					ic := opt.icon
					if ic == nil {
						_, _, _, ic = speedTierColors(s.palPeek(), opt.tier)
					}
					row.Children(func() {
						ui.Icon(ic).Style(style.FontSize(13), style.TextColor(ink), style.NoShrink(true))
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1.5)).Children(func() {
							ui.Text(opt.label).Style(style.FontSize(12), style.FontWeight(520), style.SingleLine(true))
							description := opt.desc
							if toolbar {
								description = s.speedMenuSubtitle(opt)
							}
							if description != "" {
								ui.Text(description).Style(
									style.FontSize(10.5), style.SingleLine(true), style.Ellipsis("…"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								)
							}
						})
						ui.Show(active, func() {
							ui.Icon(kubai.Check()).Style(style.FontSize(12.5), style.TextColor(ink), style.NoShrink(true))
						})
					}).OnClick(func() {
						selected.Set(opt.tier)
						open.Set(false)
						if onChange != nil {
							onChange(opt.tier)
						}
					})
				})
			})
		})
	})
	return btn
}

func (s *desktop) permissionModeList(_ palette, key string, mode domain.PermissionMode, onSelect func(domain.PermissionMode)) {
	s.permissionPickerRows(key, func() domain.PermissionMode { return mode }, onSelect)
}

func (s *desktop) permissionPickerRows(key string, mode func() domain.PermissionMode, onSelect func(domain.PermissionMode)) {
	rx := s.rxInit()
	ui.Column().Style(style.Width(262), style.Gap(1.5)).Children(func() {
		ui.Text(s.trSig("Permissions")).Style(
			style.FontSize(11), style.FontWeight(600), style.Padding(2, 8, 4, 8),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
		)
		modes := domain.SupportedPermissionModes()
		listKey := key + "-perm-list"
		list := ui.Column().Key(listKey).Style(style.Width(style.Fill), style.Gap(1.5))
		stagger := beginMenuStagger(list, listKey, len(modes), s.reduceMotionPeek(), s.themeWaveActivePeek())
		highlight := s.newPickerMenuHighlight(list, key+"-perm-hl", 9, nil)
		list.Children(func() {
			for i, option := range modes {
				active := func() bool { return mode() == option }
				label := func() string { _ = rx.language.Get(); return s.permissionModeFullLabel(option) }
				subtitle := func() string { _ = rx.language.Get(); return s.permissionModeShortDesc(option) }
				rowKey := key + "-opt-" + string(option)
				row := ui.ButtonBase().Key(rowKey).Label(label).AccessSelected(active).Style(
					style.Width(style.Fill), style.Padding(6, 9), style.Gap(8), style.Radius(9),
					style.Align(style.Start), style.Justify(style.Start), style.Cursor(style.CursorPointer),
				)
				highlight.bind(row, rowKey, active)
				stagger.Apply(row, i, 1)
				row.Children(func() {
					ui.Icon(permissionModeIcon(option)).Style(
						style.Margin(2, 0, 0, 0), style.NoShrink(true), style.FontSize(13),
						style.TextColor(s.palColor(func(p palette) style.Color {
							if active() {
								return p.Text
							}
							return p.IconMuted
						})),
					)
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1.5)).Children(func() {
						ui.Text(label).Style(
							style.FontSize(12), style.FontWeight(530), style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						ui.Text(subtitle).Style(
							style.FontSize(11), style.LineHeight(1.32),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					})
					ui.Show(active, func() {
						ui.Icon(kubai.Check()).Style(
							style.Margin(2, 0, 0, 0), style.NoShrink(true), style.FontSize(13),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
						)
					})
				}).OnClick(func() {
					if onSelect != nil {
						onSelect(option)
					}
				})
			}
		})
	})
}

func (s *desktop) permissionModePopover(_ palette, key string, current domain.PermissionMode, open *bool,
	placement overlay.Placement, chevronUp bool, onSelect func(domain.PermissionMode),
) {
	s.permissionPickerPill(key, current, open, placement, chevronUp, false, false, onSelect)
}

func (s *desktop) composerPermToolbarBtn(_ palette, key string, current domain.PermissionMode, open *bool, disabled bool, onSelect func(domain.PermissionMode)) {
	s.permissionPickerPill(key, current, open, overlay.Top, false, disabled, true, onSelect)
}

func (s *desktop) permissionPickerPill(key string, current domain.PermissionMode, legacyOpen *bool, placement overlay.Placement,
	chevronUp, disabled, toolbar bool, onSelect func(domain.PermissionMode),
) {
	open := s.bindPickerOpen(legacyOpen)
	mode := ui.NewSignal(domain.NormalizePermissionMode(current))
	expanded := func() bool { return open != nil && open.Get() && !disabled }
	label := func() string {
		_ = s.rxInit().language.Get()
		return s.permissionModeFullLabel(mode.Get())
	}
	btn := ui.ButtonBase().Key(key).Label(label).Expanded(expanded).Disabled(disabled).Style(
		style.Height(26), style.Padding(0, 8), style.Gap(5), style.Radius(7),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.Disabled(style.Opacity(0.45), style.Cursor(style.CursorNotAllowed)),
		s.palStyle(func(p palette) style.Attr {
			ink, bg := p.TextMuted, style.Transparent
			if expanded() {
				ink, bg = p.Text, p.SurfaceHover
			}
			if mode.Get() != domain.DefaultPermissionMode {
				ink = p.Text
				if toolbar {
					ink = p.Accent
				}
			}
			return style.Of(style.TextColor(ink), style.Background(bg), style.Hover(style.Background(p.SurfaceHover)), p.TransitionAttr)
		}),
	)
	btn.Children(func() {
		ui.Icon(func() *ui.SVG { return permissionModeIcon(mode.Get()) }).Style(style.FontSize(12), style.NoShrink(true))
		ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(520), style.SingleLine(true))
		if chevronUp {
			ui.Icon(kubai.ChevronUp()).Style(
				style.FontSize(11), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
			)
		} else {
			s.pickerChevron(expanded)
		}
	})
	if open == nil {
		return
	}
	if disabled {
		ui.Watch(open.Get, func(value, _ bool) {
			if value {
				open.Set(false)
			}
		})
		return
	}
	liquidPopover(key+"-pop", btn, open, placement, s.pal, s.stageAnimActive, func() {
		s.permissionPickerRows(key, mode.Get, func(next domain.PermissionMode) {
			mode.Set(next)
			open.Set(false)
			if onSelect != nil {
				onSelect(next)
			}
		})
	})
}
