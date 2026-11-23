package ui

import (
	"math"
	"slices"
	"strings"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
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
		return speedTierSpec{tier: tier, label: liveName, desc: liveDesc, icon: lucide.Gauge()}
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
	if strings.EqualFold(strings.TrimSpace(rt), "codex") {
		return allSpecs
	}
	return nil
}

func (s *desktop) defaultServiceTierForModel(rt, modelID string) domain.ServiceTier {
	var target domain.ModelInfo
	found := false
	if strings.TrimSpace(modelID) != "" {
		target, found = s.findModel(rt, modelID)
	} else {
		target, found = s.defaultModelFor(rt)
	}
	if found && target.DefaultServiceTier != domain.TierDefault && target.SupportsServiceTier(target.DefaultServiceTier) {
		return target.DefaultServiceTier
	}
	return domain.TierStandard
}

// resolvedServiceTier returns the concrete speed tier currently active for (rt, modelID):
// explicit selection (only if supported by THIS model!) -> model/CLI configured default -> Standard.
func (s *desktop) resolvedServiceTier(rt, modelID string, explicit domain.ServiceTier) domain.ServiceTier {
	tiers := s.serviceTiersForModel(rt, modelID)
	if len(tiers) == 0 {
		return domain.TierStandard
	}
	supports := func(t domain.ServiceTier) bool {
		for _, sp := range tiers {
			if sp.tier == t {
				return true
			}
		}
		return false
	}
	if norm := domain.NormalizeServiceTier(explicit); norm != domain.TierDefault && supports(norm) {
		return norm
	}
	if def := s.defaultServiceTierForModel(rt, modelID); def != domain.TierDefault && supports(def) {
		return def
	}
	return domain.TierStandard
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

// modelSelectorPill renders a clean [Brand Icon] <model name> [⌄] button with an interactive
// icon-tagged model picker popover populated from real live CLI probes (+ custom model input).
func (s *desktop) modelSelectorPill(
	c *ui.Context,
	p palette,
	key, runtimeID, currentModel, fallbackModel string,
	open *bool,
	disabled bool,
	fullWidth bool,
	placement overlay.Placement,
	onSelect func(string),
) {
	effID := s.effectiveModelID(runtimeID, currentModel, fallbackModel)
	shown := displayModelName(s, runtimeID, currentModel, fallbackModel)
	if strings.TrimSpace(currentModel) == "" && strings.TrimSpace(fallbackModel) == "" {
		if def, ok := s.defaultModelFor(runtimeID); ok && def.Name != "" {
			shown = s.tr("CLI default") + " (" + def.Name + ")"
		} else {
			shown = s.tr("CLI default")
		}
	}
	btn := ui.ButtonBase(c.Key(key)).Label(shown).
		Padding(0, 9).Gap(6).AlignItems(ui.Center).Disabled(disabled).
		Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition)
	if fullWidth {
		btn.FillWidth().Height(34).Radius(8).Justify(ui.Start)
	} else {
		btn.Height(24).Radius(7).Shrink(0)
	}
	if disabled {
		btn.Opacity(0.55).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
		if btn.Hovered() || *open {
			btn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
		}
	}

	btn.Children(func() {
		modelLogo(c, runtimeID, effID, 14)
		lbl := ui.Text(c, shown).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
		if !fullWidth {
			lbl.FontSize(11.5).MaxWidth(164)
		}
		if fullWidth {
			lbl.Grow(1)
		}
		ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
	})

	if disabled {
		*open = false
		return
	}

	overlay.Popover(c.Key(key+"-pop"), btn, open, overlay.PopoverProps{Placement: placement}, func() {
		live := s.runtimeModels(runtimeID)
		models := append([]domain.ModelInfo(nil), live...)
		activeModel := strings.TrimSpace(currentModel)
		if activeModel != "" && !s.hasLiveModel(runtimeID, activeModel) {
			models = append([]domain.ModelInfo{{ID: activeModel, Name: activeModel}}, models...)
		}

		ui.Column(c).Width(272).Gap(4).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Padding(2, 6, 4, 6).Children(func() {
				ui.Text(c, s.tr("Select model")).FontSize(11.5).FontWeight(620).TextColor(p.TextMuted).Grow(1)
				if currentModel != "" {
					clr := ui.ButtonBase(c.Key(key+"-use-default")).Label(s.tr("Reset")).
						Height(20).Padding(0, 6).Radius(5).Cursor(ui.CursorPointer)
					if clr.Hovered() {
						clr.Background(p.SurfaceHover)
					}
					clr.Children(func() {
						ui.Text(c, s.tr("CLI default")).FontSize(10.5).TextColor(p.TextSubtle)
					}).OnClick(func() {
						*open = false
						if onSelect != nil {
							onSelect("")
						}
					})
				}
			})

			ui.Scroll(c.Key(key + "-scroll")).MaxHeight(260).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for _, m := range models {
						info := m
						selected := (activeModel != "" && info.MatchesID(activeModel)) ||
							(activeModel == "" && fallbackModel != "" && info.MatchesID(fallbackModel))
						row := ui.ButtonBase(c.Key(key+"-opt-"+info.ID)).Label(info.Name).
							FillWidth().Height(32).Padding(0, 8).Gap(8).Radius(7).
							Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
						if selected {
							row.Background(p.AccentSurface)
						} else if row.Hovered() {
							row.Background(p.SurfaceHover)
						}
						row.Children(func() {
							modelLogo(c, runtimeID, info.ID, 15)
							weight := 500
							if selected {
								weight = 620
							}
							ui.Text(c, info.Name).FontSize(12.5).FontWeight(weight).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							if selected {
								ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
							}
						}).OnClick(func() {
							*open = false
							if onSelect != nil {
								onSelect(info.ID)
							}
						})
					}
					if len(models) == 0 {
						if s.isProbingRuntime(runtimeID) {
							ui.Row(c).FillWidth().Padding(10, 8).Gap(8).AlignItems(ui.Center).Children(func() {
								spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(13).TextColor(p.Accent).Shrink(0)
								spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
								ui.Text(c, s.tr("Loading models…")).FontSize(12).TextColor(p.TextMuted)
							})
						} else {
							ui.Row(c).FillWidth().Padding(8, 8).Gap(8).AlignItems(ui.Center).Children(func() {
								ui.Text(c, s.tr("No models available")).FontSize(12).TextColor(p.TextMuted).Grow(1)
								ref := ui.ButtonBase(c.Key(key+"-reprobe")).Label(s.tr("Re-detect")).
									Height(22).Padding(0, 7).Radius(5).Cursor(ui.CursorPointer).
									Background(p.Surface).Border(1, p.BorderSubtle)
								if ref.Hovered() {
									ref.Background(p.SurfaceHover)
								}
								ref.Children(func() {
									ui.Text(c, s.tr("Re-detect")).FontSize(11).TextColor(p.Text)
								}).OnClick(s.probeForce)
							})
						}
					}
				})
			})

			// Custom model input row
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(4, 0, 4, 0)
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Children(func() {
					in := field.Input(c.Key(key+"-custom-input"), &s.customModelDraft, field.InputProps{
						Placeholder: s.tr("Custom model ID…"),
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).Font("monospace").FontSize(11.5).Label(s.tr("Custom model ID…"))
					in.OnTextKey(func(tk ui.TextKey) bool {
						if tk.Key == ui.KeyEnter {
							v := strings.TrimSpace(tk.Text())
							if v != "" {
								s.customModelDraft = ""
								*open = false
								if onSelect != nil {
									onSelect(v)
								}
							}
							return true
						}
						return false
					})
				})
				lobeBtn(c, p, key+"-apply-custom", s.tr("Apply"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Disabled: strings.TrimSpace(s.customModelDraft) == "",
				}).OnClick(func() {
					v := strings.TrimSpace(s.customModelDraft)
					if v != "" {
						s.customModelDraft = ""
						*open = false
						if onSelect != nil {
							onSelect(v)
						}
					}
				})
			})
		})
	})
}

type stardustNode struct {
	fx, fy   float32 // normalized position inside track
	rad      float32 // base particle radius
	alpha    float32 // peak opacity
	speedMul float64 // parallax drift multiplier
	freq     float64 // breathing / twinkle frequency
	phase    float64 // initial phase offset
	hero     bool    // hero 4-point star / bright firefly / lead data glint
	lane     int     // discrete vertical lane for Codex precision data stream
}

// stardustField defines 18 harmoniously spaced, non-clumping celestial/firefly/data-stream points.
// Earlier indices wake up first so higher thinking levels smoothly illuminate richer constellations.
var stardustField = []stardustNode{
	// Core sparse points (visible gently even at Low / Medium)
	{fx: 0.14, fy: 0.48, rad: 1.35, alpha: 0.92, speedMul: 0.92, freq: 2.0, phase: 0.4, hero: true, lane: 1},
	{fx: 0.26, fy: 0.34, rad: 1.20, alpha: 0.84, speedMul: 0.74, freq: 2.5, phase: 2.1, hero: false, lane: 0},
	{fx: 0.42, fy: 0.64, rad: 1.40, alpha: 0.94, speedMul: 1.10, freq: 1.8, phase: 3.9, hero: true, lane: 2},
	// Medium tier awakening
	{fx: 0.08, fy: 0.62, rad: 1.05, alpha: 0.78, speedMul: 0.68, freq: 2.8, phase: 1.2, hero: false, lane: 2},
	{fx: 0.56, fy: 0.38, rad: 1.25, alpha: 0.86, speedMul: 0.86, freq: 2.2, phase: 4.6, hero: false, lane: 0},
	{fx: 0.72, fy: 0.56, rad: 1.15, alpha: 0.82, speedMul: 1.02, freq: 2.6, phase: 0.8, hero: false, lane: 1},
	{fx: 0.84, fy: 0.34, rad: 1.35, alpha: 0.92, speedMul: 0.90, freq: 2.1, phase: 5.2, hero: true, lane: 0},
	// High tier awakening
	{fx: 0.27, fy: 0.44, rad: 1.45, alpha: 0.94, speedMul: 1.16, freq: 1.9, phase: 2.8, hero: true, lane: 1},
	{fx: 0.62, fy: 0.70, rad: 1.25, alpha: 0.86, speedMul: 0.94, freq: 2.3, phase: 1.5, hero: false, lane: 2},
	{fx: 0.91, fy: 0.36, rad: 1.05, alpha: 0.76, speedMul: 0.80, freq: 2.9, phase: 4.1, hero: false, lane: 0},
	{fx: 0.14, fy: 0.68, rad: 0.90, alpha: 0.66, speedMul: 0.56, freq: 3.2, phase: 3.3, hero: false, lane: 2},
	{fx: 0.49, fy: 0.56, rad: 1.35, alpha: 0.92, speedMul: 1.08, freq: 2.1, phase: 0.2, hero: true, lane: 1},
	// XHigh / Max / Ultra full brilliance awakening
	{fx: 0.76, fy: 0.28, rad: 1.10, alpha: 0.82, speedMul: 0.88, freq: 2.7, phase: 5.7, hero: false, lane: 0},
	{fx: 0.05, fy: 0.56, rad: 0.85, alpha: 0.62, speedMul: 0.52, freq: 2.4, phase: 1.9, hero: false, lane: 1},
	{fx: 0.39, fy: 0.40, rad: 0.95, alpha: 0.72, speedMul: 0.76, freq: 3.0, phase: 4.8, hero: false, lane: 0},
	{fx: 0.67, fy: 0.56, rad: 1.45, alpha: 0.96, speedMul: 1.22, freq: 1.7, phase: 2.4, hero: true, lane: 1},
	{fx: 0.86, fy: 0.48, rad: 1.00, alpha: 0.78, speedMul: 0.96, freq: 2.6, phase: 0.9, hero: false, lane: 1},
	{fx: 0.23, fy: 0.26, rad: 0.88, alpha: 0.64, speedMul: 0.64, freq: 3.3, phase: 3.6, hero: false, lane: 0},
}

// effortSliderState retains continuous pointer-drag progress and smoothly
// integrated particle travel distance per slider instance so dragging feels
// fluid, switching Codex/Claude/AGY & thinking levels animates smoothly, and
// idle periods settle cleanly to 0 FPS once kinetic bursts finish.
type effortSliderState struct {
	rawVal         float64
	wasDragging    bool
	initialized    bool
	lastLevel      domain.EffortLevel
	lastSpeed      domain.ServiceTier
	lastRuntime    string
	lastCount      int
	particleDist   float64
	lastAnimAt     time.Time
	kineticUntil   time.Time
	speedRate      float64
	switchAt       time.Time
	switchDir      float32
	switchFromFrac float32
}

// ultraHintState tracks the brief transient "Uses quota faster" notice shown in
// the Thinking Level header right after entering Ultra.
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

func (s *desktop) effortSliderStateFor(key string, idx int, level domain.EffortLevel, speed domain.ServiceTier, count int) *effortSliderState {
	if s.effortSliders == nil {
		s.effortSliders = make(map[string]*effortSliderState, 8)
	}
	st := s.effortSliders[key]
	if st == nil {
		st = &effortSliderState{
			rawVal:       float64(idx),
			initialized:  true,
			lastLevel:    level,
			lastSpeed:    speed,
			lastCount:    count,
			particleDist: 0.14,
		}
		s.effortSliders[key] = st
	}
	return st
}

func ultraAccentColor(dark bool) ui.Color {
	if dark {
		return ui.Hex("#F472B6")
	}
	return ui.Hex("#BE185D")
}

// flowCapsuleStars defines deterministic celestial star coordinates inside the Flow Capsule.
var flowCapsuleStars = [7]struct {
	fx, fy float32
	rad    float32
	phase  float64
	freq   float64
}{
	{0.12, 0.36, 1.35, 0.4, 2.2},
	{0.24, 0.68, 1.05, 1.9, 2.8},
	{0.38, 0.34, 1.45, 3.1, 2.0},
	{0.53, 0.66, 1.15, 0.9, 2.6},
	{0.67, 0.38, 1.40, 4.4, 2.3},
	{0.80, 0.62, 1.10, 2.5, 2.9},
	{0.91, 0.42, 1.30, 5.1, 2.1},
}

// flowCapsuleSlider renders the Nebula Glass v10/v11-light Flow Capsule (流光胶囊) slider
// (Spec 3.3, 3.7, R-06, R-16, R-22, R-46, R-47, R-48):
//   - Interaction backed by ui.SliderBase with integer Step(1) (R-46)
//   - Appearance fully custom painted with Element.Draw (track, gradient fill, white inner highlight,
//     white tick dots, default-effort indicator dot, white stretching thumb with Bouncy snap,
//     and floating drag tooltip)
//   - Looping shimmer & star particles run ONLY while dragging or in EffortUltra at <= 24 FPS,
//     respecting Preferences().ReduceMotion (R-48); strictly 0 FPS when resting on non-Ultra levels!
//   - When len(levels) == 0 (no-effort model), renders a full-width non-draggable "默认" capsule
//     with dimmed (~10%) static sheen and zero star particles (R-22).
type flowCapsuleOpts struct {
	Compact     bool
	SliderLabel string
	StepPrefix  string
}

func (s *desktop) flowCapsuleSlider(
	c *ui.Context,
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
	s.flowCapsuleSliderWithOpts(c, p, key, runtimeID, levels, current, defaultEffort, readOnly, disabled, flowCapsuleOpts{}, onChange)
}

func (s *desktop) flowCapsuleSliderWithOpts(
	c *ui.Context,
	p palette,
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
	spec := agentColors(runtimeID, p.Dark)
	locked := readOnly || disabled

	// No-effort model -> full-width non-draggable "默认" capsule (R-22).
	if len(levels) == 0 {
		noneH := float32(66)
		if opts.Compact {
			noneH = 34
		}
		ui.Column(c.Key(key + "-none")).FillWidth().Height(noneH).Justify(ui.Center).AlignItems(ui.Center).Children(func() {
			pill := ui.Box(c.Key(key + "-default-pill")).FillWidth().Height(18).Radius(9).Center()
			pill.Draw(func(pt *ui.Painter, r ui.Rect) {
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 90,
					Oklab: true,
					Stops: []ui.GradientStop{
						{Color: spec.GradFrom, At: 0},
						{Color: spec.GradTo, At: 1},
					},
				}, 9)
				pt.Clip(r, 9, func() {
					// Top crisp highlight rim (R-06)
					pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: 1.5}, ui.RGBA(255, 255, 255, 0.24), 0)
					// Dimmed static ~10% shimmer sheen, zero stars, 0 FPS (R-22)
					shX := r.X + r.W*0.28
					pt.FillGradient(ui.Rect{X: shX, Y: r.Y, W: 54, H: r.H}, ui.LinearGradient{
						Angle: 100,
						Stops: []ui.GradientStop{
							{Color: ui.RGBA(255, 255, 255, 0), At: 0},
							{Color: ui.RGBA(255, 255, 255, 0.10), At: 0.5},
							{Color: ui.RGBA(255, 255, 255, 0), At: 1},
						},
					}, 0)
				})
			})
			pill.Children(func() {
				ui.Text(c, s.tr("Effort default")).FontSize(10.5).FontWeight(620).TextColor(ui.Hex("#FFFFFF")).SingleLine()
			})
		})
		return
	}

	idx := effortIndex(levels, current)
	activeLevel := levels[idx]
	maxIdx := float64(max(1, len(levels)-1))
	st := s.effortSliderStateFor(key, idx, activeLevel, domain.TierStandard, len(levels))

	if !st.wasDragging && (st.lastLevel != activeLevel || st.lastCount != len(levels)) {
		st.rawVal = float64(idx)
		st.lastLevel = activeLevel
		st.lastCount = len(levels)
	}
	if st.rawVal < 0 {
		st.rawVal = 0
	} else if st.rawVal > maxIdx {
		st.rawVal = maxIdx
	}

	var (
		sliderH   float32 = 44 // top 22px headroom (drag bubble + default dot) + 18px track + 4px bottom
		trackTop  float32 = 22
		trackH    float32 = 18
		trackRad  float32 = 9
		thumbBase float32 = 14
		padX      float32 = 9
		labelRowH float32 = 20
	)
	if opts.Compact {
		sliderH = 26
		trackTop = 7
		trackH = 15
		trackRad = 7.5
		thumbBase = 12
		padX = 8
		labelRowH = 18
	}
	sliderLabel := strings.TrimSpace(opts.SliderLabel)
	if sliderLabel == "" {
		sliderLabel = s.tr("Thinking level")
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

	ui.Column(c.Key(key + "-wrap")).FillWidth().Gap(0).Children(func() {
		// Integer-step SliderBase (R-46)
		sl := ui.SliderBase(c.Key(key), &st.rawVal, 0, maxIdx).Step(1).
			FillWidth().Height(sliderH).PaddingX(padX).
			Disabled(locked).Label(sliderLabel).FocusRing(false)
		if locked {
			sl.Cursor(ui.CursorNotAllowed)
		} else {
			sl.Cursor(ui.CursorGrab)
		}

		btn, isHeld := sl.PressedButton()
		dragging := !locked && isHeld && btn == 0
		if dragging {
			sl.Cursor(ui.CursorGrabbing)
		}

		if !locked && (dragging || sl.Changed() || st.wasDragging) {
			snapped := int(math.Round(st.rawVal))
			snapped = max(0, min(len(levels)-1, snapped))
			if !dragging {
				st.rawVal = float64(snapped)
			}
			if levels[snapped] != activeLevel {
				activeLevel = levels[snapped]
				idx = snapped
				st.lastLevel = activeLevel
				if onChange != nil {
					onChange(activeLevel)
				}
			}
		}
		st.wasDragging = dragging

		isUltra := activeLevel == domain.EffortUltra
		targetFrac := float32(0)
		if len(levels) > 1 {
			targetFrac = clampF32(float32(idx)/float32(len(levels)-1), 0, 1)
		} else {
			targetFrac = 1
		}

		// Bouncy spring snap on release, tight follow while dragging (Section 3.7, R-47).
		posAnim := ui.Bouncy
		if dragging {
			posAnim = ui.Animation{Spring: ui.SpringOptions{Duration: 90 * time.Millisecond, Bounce: 0.04, Precision: 0.001}}
		}
		animFrac := clampF32(sl.AnimateTo("flow-pos", targetFrac, posAnim), 0, 1)

		stretchTarget := float32(0)
		if dragging {
			stretchTarget = 1
		}
		stretch := clampF32(sl.AnimateTo("flow-stretch", stretchTarget, ui.Bouncy), 0, 1.25)

		ultraTarget := float32(0)
		if isUltra {
			ultraTarget = 1
		}
		ultraBlend := clampF32(sl.AnimateTo("flow-ultra", ultraTarget, ui.Animation{Duration: 240 * time.Millisecond, NonMotion: true}), 0, 1)

		// Smoothly interpolate agent gradient colors across model switches.
		gradFrom := sl.AnimateColor("flow-gf", spec.GradFrom, ui.Animation{Duration: 240 * time.Millisecond, Oklab: true, NonMotion: true})
		gradTo := sl.AnimateColor("flow-gt", spec.GradTo, ui.Animation{Duration: 240 * time.Millisecond, Oklab: true, NonMotion: true})
		accAnim := sl.AnimateColor("flow-acc", spec.Acc, ui.Animation{Duration: 240 * time.Millisecond, Oklab: true, NonMotion: true})

		sl.Draw(func(pt *ui.Painter, r ui.Rect) {
			if r.W <= trackH+4 {
				return
			}
			trackR := ui.Rect{X: r.X, Y: r.Y + trackTop, W: r.W, H: trackH}
			cy := trackR.Y + trackRad
			minX := trackR.X + trackRad
			maxX := trackR.X + trackR.W - trackRad
			span := max(float32(1), maxX-minX)
			cx := clampF32(minX+span*animFrac, minX, maxX)

			// 1. Default effort indicator dot above track
			if defIdx >= 0 && len(levels) > 1 {
				df := float32(defIdx) / float32(len(levels)-1)
				dx := minX + span*df
				dy := trackR.Y - 6
				dotR := float32(2)
				if opts.Compact {
					dy = trackR.Y - 4.5
					dotR = 1.75
				}
				dotCol := accAnim
				if locked {
					dotCol = dotCol.Alpha(0.5)
				}
				pt.Shadow(ui.Rect{X: dx - dotR, Y: dy - dotR, W: dotR * 2, H: dotR * 2}, dotR, 0, 0, 4, 0, dotCol.Alpha(0.7))
				pt.Fill(ui.Rect{X: dx - dotR, Y: dy - dotR, W: dotR * 2, H: dotR * 2}, dotCol, dotR)
			}

			// 2. Unfilled capsule track (Section 3.3 exact dark/light values)
			trackBg := ui.RGBA(34, 26, 82, 0.06)
			trackBd := ui.RGBA(34, 26, 82, 0.10)
			if p.Dark {
				trackBg = ui.RGBA(255, 255, 255, 0.08)
				trackBd = ui.RGBA(255, 255, 255, 0.12)
			}
			pt.Fill(trackR, trackBg, trackRad)
			pt.Stroke(trackR, trackBd, trackRad, 1)

			// 3. Filled capsule gradient + outer glow + white specular highlight (R-06)
			fillEnd := clampF32(cx+trackRad, trackR.X+trackH, trackR.X+trackR.W)
			fillR := ui.Rect{X: trackR.X, Y: trackR.Y, W: max(trackH, fillEnd-trackR.X), H: trackH}

			glowCol := accAnim.Alpha(0.50)
			if ultraBlend > 0.3 {
				glowCol = p.UltraGrad[1].Alpha(0.65)
			}
			if !locked {
				blur := float32(10) + ultraBlend*5 + stretch*3
				pt.Shadow(fillR, trackRad, 0, 0, blur, 0, glowCol)
			}

			// Blend normal 2-stop agent gradient with Ultra 3-stop purple->pink->gold gradient.
			s0 := gradFrom.Mix(p.UltraGrad[0], ultraBlend)
			s1 := gradFrom.Mix(gradTo, 0.5).Mix(p.UltraGrad[1], ultraBlend)
			s2 := gradTo.Mix(p.UltraGrad[2], ultraBlend)
			pt.FillGradient(fillR, ui.LinearGradient{
				Angle: 90,
				Oklab: true,
				Stops: []ui.GradientStop{
					{Color: s0, At: 0},
					{Color: s1, At: 0.52},
					{Color: s2, At: 1},
				},
			}, trackRad)

			// 4. Inner specular highlight, shimmer sweep & star particles (R-06, R-48)
			loopActive := !locked && !pt.Preferences().ReduceMotion && (dragging || isUltra)
			var animPhase float64
			if loopActive {
				pt.AnimationFrameRate(24) // Strictly <= 24 FPS (R-48)
				animPhase = float64(pt.Now().UnixMilli()%60000) / 1000.0
			}

			pt.Clip(fillR, trackRad, func() {
				// Crisp white top specular highlight so Light theme never looks gray (R-06)
				pt.Fill(ui.Rect{X: fillR.X, Y: fillR.Y, W: fillR.W, H: 1.5}, ui.RGBA(255, 255, 255, 0.36), 0)

				// Diagonal shimmer band
				shimmerW := float32(48)
				var shX float32
				if loopActive {
					t := float32(math.Mod(animPhase*0.62, 1.35)) - 0.18
					shX = fillR.X + (fillR.W+shimmerW)*t - shimmerW
				} else {
					shX = fillR.X + min(fillR.W*0.32, 34)
				}
				shAlpha := float32(0.32)
				if loopActive {
					shAlpha = 0.48
				}
				pt.FillGradient(ui.Rect{X: shX, Y: fillR.Y, W: shimmerW, H: fillR.H}, ui.LinearGradient{
					Angle: 100,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(255, 255, 255, 0), At: 0},
						{Color: ui.RGBA(255, 255, 255, shAlpha*0.65), At: 0.42},
						{Color: ui.RGBA(255, 255, 255, shAlpha), At: 0.50},
						{Color: ui.RGBA(255, 255, 255, shAlpha*0.65), At: 0.58},
						{Color: ui.RGBA(255, 255, 255, 0), At: 1},
					},
				}, 0)

				// Star particles ONLY while dragging or in Ultra tier (R-48)!
				if loopActive {
					for _, star := range flowCapsuleStars {
						drift := float32(math.Mod(float64(star.fx)+animPhase*0.14, 1.0))
						sx := fillR.X + 8 + max(float32(0), fillR.W-22)*drift
						sy := fillR.Y + 3 + (fillR.H-6)*star.fy
						twinkle := float32(0.45) + 0.55*float32(0.5+0.5*math.Sin(animPhase*star.freq+star.phase))
						sr := star.rad * (0.75 + 0.35*twinkle)
						pt.Fill(ui.Rect{X: sx - sr*1.7, Y: sy - sr*1.7, W: sr * 3.4, H: sr * 3.4}, ui.RGBA(255, 255, 255, 0.25*twinkle), sr*1.7)
						pt.Fill(ui.Rect{X: sx - sr, Y: sy - sr, W: sr * 2, H: sr * 2}, ui.RGBA(255, 255, 255, 0.92*twinkle), sr)
					}
				}
			})

			// 5. White tick dots on filled stops; muted tick dots on unfilled stops
			unfilledDot := ui.RGBA(34, 26, 82, 0.18)
			if p.Dark {
				unfilledDot = ui.RGBA(255, 255, 255, 0.24)
			}
			for i := range levels {
				var tx float32
				if len(levels) > 1 {
					tx = minX + span*(float32(i)/float32(len(levels)-1))
				} else {
					tx = maxX
				}
				if absF32(tx-cx) < 8 {
					continue
				}
				dc := unfilledDot
				if tx < cx {
					dc = ui.RGBA(255, 255, 255, 0.88)
				}
				pt.Fill(ui.Rect{X: tx - 1.5, Y: cy - 1.5, W: 3, H: 3}, dc, 1.5)
			}
		})

		// 6. White stretching pill thumb + floating drag tooltip above thumb
		sl.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			if r.W <= trackH+4 {
				return
			}
			trackR := ui.Rect{X: r.X, Y: r.Y + trackTop, W: r.W, H: trackH}
			cy := trackR.Y + trackRad
			minX := trackR.X + trackRad
			maxX := trackR.X + trackR.W - trackRad
			span := max(float32(1), maxX-minX)
			cx := clampF32(minX+span*animFrac, minX, maxX)

			// Thumb stretches horizontally during drag & bounces back on release (R-16, Section 3.7).
			wKnob := thumbBase + stretch*5.5
			hKnob := thumbBase - stretch*1.0
			thumbR := ui.Rect{X: cx - wKnob/2, Y: cy - hKnob/2, W: wKnob, H: hKnob}
			thumbRad := min(wKnob, hKnob) / 2

			ringCol := accAnim
			if ultraBlend > 0.3 {
				ringCol = p.UltraGrad[1]
			}
			pt.Shadow(thumbR, thumbRad, 0, 1, 8, 0, ringCol.Alpha(0.75))
			pt.Stroke(ui.Rect{X: thumbR.X - 1, Y: thumbR.Y - 1, W: thumbR.W + 2, H: thumbR.H + 2}, ringCol.Alpha(0.45), thumbRad+1, 2)
			pt.Fill(thumbR, ui.Hex("#FFFFFF"), thumbRad)

			// Floating drag tooltip pill right above thumb (Section 3.3, R-16)
			if dragging {
				lbl := s.effortLabel(activeLevel)
				tw, _ := pt.MeasureText(120, ui.Span{Text: lbl, Size: 10.5, Weight: 650})
				bw := max(float32(34), tw+14)
				bh := float32(18)
				bx := clampF32(cx-bw/2, trackR.X, trackR.X+trackR.W-bw)
				by := trackR.Y - bh - 4
				bR := ui.Rect{X: bx, Y: by, W: bw, H: bh}
				pillFill := spec.Acc2
				if isUltra {
					pillFill = p.Accent2Fill
				}
				pt.Shadow(bR, 6, 0, 4, 10, 0, p.Shadow.Alpha(0.55))
				pt.Fill(bR, pillFill, 6)
				pt.Text(bx+(bw-tw)/2, by+3, lbl, 10.5, ui.Hex("#FFFFFF"))
			}
		})

		// 7. Clickable effort labels aligned cleanly beneath the track
		ui.Row(c).FillWidth().Height(labelRowH).AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
			for _, lvl := range levels {
				step := lvl
				isCur := step == activeLevel
				stepLbl := s.effortLabel(step)
				accessLbl := stepLbl
				if opts.StepPrefix != "" {
					accessLbl = opts.StepPrefix + " " + stepLbl
				}
				stepBtn := ui.ButtonBase(c.Key(key+"-step-"+string(step))).Label(accessLbl).
					Height(18).Padding(0, 3).Radius(4).Center().Disabled(locked).Transition(p.Transition)
				if !locked {
					stepBtn.Cursor(ui.CursorPointer)
					if !isCur && stepBtn.Hovered() {
						stepBtn.Background(p.SurfaceHover)
					}
				}
				fg := p.TextSubtle
				fw := 460
				if isCur {
					fw = 650
					if step == domain.EffortUltra {
						fg = p.Accent2
					} else {
						fg = p.Text
					}
				} else if !locked && stepBtn.Hovered() {
					fg = p.Text
				}
				stepBtn.Children(func() {
					ui.Text(c, stepLbl).FontSize(10).FontWeight(fw).TextColor(fg).SingleLine()
				}).OnClick(func() {
					if !locked && onChange != nil && step != activeLevel {
						onChange(step)
					}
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
)

func sliderVendorSVGs() (openaiSVG, claudeSVG, geminiSVG, agySVG *ui.SVG) {
	if sliderIconOpenAI == nil {
		sliderIconOpenAI = aiBrandSVG("openai", false)
		sliderIconClaude = aiBrandSVG("claude", false)
		sliderIconGemini = aiBrandSVG("gemini", false)
		sliderIconAGY = aiBrandSVG("agy", false)
	}
	return sliderIconOpenAI, sliderIconClaude, sliderIconGemini, sliderIconAGY
}

func (s *desktop) tactileEffortSlider(
	c *ui.Context,
	p palette,
	key string,
	levels []domain.EffortLevel,
	current domain.EffortLevel,
	speed domain.ServiceTier,
	disabled bool,
	onChange func(domain.EffortLevel),
) {
	s.tactileEffortSliderStyled(c, p, key, "agy", levels, current, speed, p.Accent, p.Accent.Mix(ui.Hex("#38BDF8"), 0.45), false, disabled, onChange)
}

func (s *desktop) tactileEffortSliderStyled(
	c *ui.Context,
	p palette,
	key string,
	runtimeStyle string,
	levels []domain.EffortLevel,
	current domain.EffortLevel,
	speed domain.ServiceTier,
	brandAccent ui.Color,
	brandSecondary ui.Color,
	compact bool,
	disabled bool,
	onChange func(domain.EffortLevel),
) {
	if len(levels) < 2 {
		return
	}
	if brandAccent.A == 0 {
		brandAccent = p.Accent
	}
	if brandSecondary.A == 0 {
		brandSecondary = brandAccent
	}
	normRT := strings.ToLower(strings.TrimSpace(runtimeStyle))
	if normRT != "codex" && normRT != "claude" && normRT != "agy" {
		normRT = "agy"
	}
	idx := effortIndex(levels, current)
	activeLevel := levels[idx]
	maxIdx := float64(len(levels) - 1)
	hasUltraStop := levels[len(levels)-1] == domain.EffortUltra
	normSpeed := domain.EffectiveServiceTier(speed, domain.TierStandard)
	nowFrame := c.Now()

	st := s.effortSliderStateFor(key, idx, activeLevel, normSpeed, len(levels))
	triggerSwitchBurst := func(prevIdx, nextIdx int) {
		if prevIdx == nextIdx {
			return
		}
		st.switchAt = nowFrame
		if nextIdx > prevIdx {
			st.switchDir = 1
		} else {
			st.switchDir = -1
		}
		if maxIdx > 0 {
			st.switchFromFrac = clampF32(float32(prevIdx)/float32(maxIdx), 0, 1)
		}
		st.kineticUntil = nowFrame.Add(1800 * time.Millisecond)
	}
	// Trigger a snappy 640ms kinetic showcase immediately when switching Codex <-> Claude <-> AGY tab/model!
	if st.lastRuntime == "" {
		st.lastRuntime = normRT
	} else if st.lastRuntime != normRT {
		st.lastRuntime = normRT
		st.switchAt = nowFrame
		st.switchDir = 1
		st.kineticUntil = nowFrame.Add(640 * time.Millisecond)
	}
	// Trigger kinetic showcase on speed tier switch, then settle cleanly back to 0 FPS when untouched.
	if st.lastSpeed != normSpeed {
		st.lastSpeed = normSpeed
		if normSpeed == domain.TierFast || normSpeed == domain.TierUltrafast {
			st.kineticUntil = nowFrame.Add(1800 * time.Millisecond)
		}
	}
	// Sync external state changes (step label clicks, reset button, model switch) when not mid-drag.
	if !st.wasDragging && (st.lastLevel != activeLevel || st.lastCount != len(levels)) {
		prevIdx := effortIndex(levels, st.lastLevel)
		if st.lastCount == len(levels) && st.lastLevel != activeLevel {
			triggerSwitchBurst(prevIdx, idx)
		} else if activeLevel == domain.EffortUltra && st.lastLevel != domain.EffortUltra {
			st.kineticUntil = nowFrame.Add(1800 * time.Millisecond)
		}
		st.rawVal = float64(idx)
		st.lastLevel = activeLevel
		st.lastCount = len(levels)
	}
	if st.rawVal < 0 {
		st.rawVal = 0
	} else if st.rawVal > maxIdx {
		st.rawVal = maxIdx
	}

	boxH := float32(28)
	trackH := float32(20)
	thumbD := float32(16)
	padX := float32(10)
	if compact {
		boxH = 26
		trackH = 18
		thumbD = 14
		padX = 9
	}

	// Continuous SliderBase (no Step(1)!) so dragging follows the pointer smoothly every frame.
	sl := ui.SliderBase(c.Key(key), &st.rawVal, 0, maxIdx).
		FillWidth().Height(boxH).PaddingX(padX).
		Disabled(disabled).Label(s.tr("Thinking level")).FocusRing(false)
	if disabled {
		sl.Opacity(0.55).Cursor(ui.CursorNotAllowed)
	} else {
		sl.Cursor(ui.CursorGrab)
	}

	btn, isHeld := sl.PressedButton()
	dragging := !disabled && isHeld && btn == 0
	if dragging {
		sl.Cursor(ui.CursorGrabbing)
	}

	// Keyboard stepping (Left/Right/Home/End) moves cleanly by 1 discrete stop.
	if !disabled && sl.Focused() {
		stepTo := -1
		switch {
		case sl.Shortcut(0, ui.KeyLeft) || sl.Shortcut(0, ui.KeyDown):
			stepTo = max(0, idx-1)
		case sl.Shortcut(0, ui.KeyRight) || sl.Shortcut(0, ui.KeyUp):
			stepTo = min(len(levels)-1, idx+1)
		case sl.Shortcut(0, ui.KeyHome):
			stepTo = 0
		case sl.Shortcut(0, ui.KeyEnd):
			stepTo = len(levels) - 1
		}
		if stepTo >= 0 && stepTo != idx {
			triggerSwitchBurst(idx, stepTo)
			st.rawVal = float64(stepTo)
			st.lastLevel = levels[stepTo]
			activeLevel = levels[stepTo]
			idx = stepTo
			if onChange != nil {
				onChange(levels[stepTo])
			}
		}
	}

	// Live preview & commit while dragging, then smooth magnetic spring snap on release.
	if dragging {
		previewIdx := int(math.Round(st.rawVal))
		previewIdx = max(0, min(len(levels)-1, previewIdx))
		if levels[previewIdx] != activeLevel {
			triggerSwitchBurst(idx, previewIdx)
			activeLevel = levels[previewIdx]
			idx = previewIdx
			st.lastLevel = activeLevel
			if onChange != nil {
				onChange(activeLevel)
			}
		}
	} else if st.wasDragging {
		snapped := int(math.Round(st.rawVal))
		snapped = max(0, min(len(levels)-1, snapped))
		st.rawVal = float64(snapped)
		if levels[snapped] != activeLevel {
			triggerSwitchBurst(idx, snapped)
			activeLevel = levels[snapped]
			idx = snapped
			st.lastLevel = activeLevel
			if onChange != nil {
				onChange(activeLevel)
			}
		}
	} else if sl.Changed() && !disabled {
		snapped := int(math.Round(st.rawVal))
		snapped = max(0, min(len(levels)-1, snapped))
		st.rawVal = float64(snapped)
		if levels[snapped] != activeLevel {
			triggerSwitchBurst(idx, snapped)
			activeLevel = levels[snapped]
			idx = snapped
			st.lastLevel = activeLevel
			if onChange != nil {
				onChange(activeLevel)
			}
		}
	}
	st.wasDragging = dragging

	// Target visual position with subtle magnetic detent feel near notches while dragging.
	var targetVal float64
	if dragging {
		nearest := math.Round(st.rawVal)
		delta := st.rawVal - nearest
		norm := math.Abs(delta) * 2.0
		targetVal = nearest + delta*(0.62+0.38*norm*norm)
	} else {
		targetVal = float64(idx)
	}
	targetFrac := clampF32(float32(targetVal/maxIdx), 0, 1)

	var posSpring ui.SpringOptions
	if dragging {
		posSpring = ui.SpringOptions{Stiffness: 920, Damping: 46, Precision: 0.0005}
	} else {
		posSpring = ui.SpringOptions{Duration: 280 * time.Millisecond, Bounce: 0.20, Precision: 0.0005}
	}
	animFrac := clampF32(sl.Spring("pos", targetFrac, posSpring), 0, 1)

	hovered := !disabled && sl.Hovered()
	hoverTarget := float32(0)
	if hovered || dragging {
		hoverTarget = 1
	}
	pressTarget := float32(0)
	if dragging {
		pressTarget = 1
	}
	hoverAmt := clampF32(sl.Spring("hover", hoverTarget, ui.SpringOptions{Duration: 180 * time.Millisecond, Bounce: 0}), 0, 1)
	pressAmt := clampF32(sl.Spring("press", pressTarget, ui.SpringOptions{Duration: 190 * time.Millisecond, Bounce: 0.20}), 0, 1.2)

	vx, _ := sl.DragVelocity()
	stretchTarget := float32(0)
	if dragging {
		stretchTarget = clampF32(float32(math.Abs(float64(vx)))/2400.0, 0, 0.14)
	}
	stretchAmt := clampF32(sl.Spring("stretch", stretchTarget, ui.SpringOptions{Duration: 140 * time.Millisecond, Bounce: 0}), 0, 0.14)

	// Continuous Ultra cosmic-indigo morph
	ultraTarget := float32(0)
	if hasUltraStop {
		if dragging {
			rawRamp := float32((st.rawVal - (maxIdx - 0.72)) / 0.64)
			ultraTarget = clampF32(rawRamp, 0, 1)
		} else if activeLevel == domain.EffortUltra {
			ultraTarget = 1
		}
	}
	ultraBlend := clampF32(sl.Spring("ultra", ultraTarget, ui.SpringOptions{Duration: 300 * time.Millisecond, Bounce: 0, Precision: 0.002}), 0, 1)

	// Smooth speed tier blends (Standard -> Fast -> Ultrafast)
	fastTarget := float32(0)
	hyperTarget := float32(0)
	if normSpeed == domain.TierFast {
		fastTarget = 1
	} else if normSpeed == domain.TierUltrafast {
		fastTarget = 1
		hyperTarget = 1
	}
	fastBlend := clampF32(sl.Spring("fast", fastTarget, ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0, Precision: 0.002}), 0, 1)
	hyperBlend := clampF32(sl.Spring("hyper", hyperTarget, ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0, Precision: 0.002}), 0, 1)

	// Smooth cross-fade weights between the 3 agent cosmic worlds (Codex Emerald Stream | Claude Golden Fireflies | AGY Sapphire-Violet Starlight)
	codexTarget, claudeTarget, agyTarget := float32(0), float32(0), float32(0)
	switch normRT {
	case "codex":
		codexTarget = 1
	case "claude":
		claudeTarget = 1
	default:
		agyTarget = 1
	}
	codexW := clampF32(sl.Spring("rt-codex", codexTarget, ui.SpringOptions{Duration: 300 * time.Millisecond, Bounce: 0, Precision: 0.004}), 0, 1)
	claudeW := clampF32(sl.Spring("rt-claude", claudeTarget, ui.SpringOptions{Duration: 300 * time.Millisecond, Bounce: 0, Precision: 0.004}), 0, 1)
	agyW := clampF32(sl.Spring("rt-agy", agyTarget, ui.SpringOptions{Duration: 300 * time.Millisecond, Bounce: 0, Precision: 0.004}), 0, 1)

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
		cx = clampF32(minX+span*animFrac, minX, maxX)
		fillEnd := clampF32(cx+trackRad, trackR.X+trackH, trackR.X+trackR.W)
		fillR = ui.Rect{X: trackR.X, Y: trackR.Y, W: max(trackH, fillEnd-trackR.X), H: trackH}
		ok = true
		return
	}

	// Deep, pure-flat per-agent night-sky palette that visibly deepens & enriches from 低 -> 极高 -> Ultra!
	intelFrac := clampF32(animFrac, 0, 1)
	activeDeepColors := func() (startCol, midCol, endCol, coreCol ui.Color) {
		// Curated deep pure-flat 3-stop spectrum per agent:
		// Codex:  Deep Obsidian Forest-Emerald
		// Claude: Deep Velvet Espresso-Amber
		// AGY:    Deep Midnight Sapphire-Violet Cosmos
		codexS, codexM, codexE := ui.Hex("#021F1A"), ui.Hex("#065F46"), ui.Hex("#0F766E")
		claudeS, claudeM, claudeE := ui.Hex("#260E07"), ui.Hex("#7C2D12"), ui.Hex("#B45309")
		agyS, agyM, agyE := ui.Hex("#080E2B"), ui.Hex("#1E1B5E"), ui.Hex("#4338CA")
		if p.Dark {
			codexS, codexM, codexE = ui.Hex("#04241E"), ui.Hex("#065F46"), ui.Hex("#10B981")
			claudeS, claudeM, claudeE = ui.Hex("#2B1109"), ui.Hex("#8A3416"), ui.Hex("#D97706")
			agyS, agyM, agyE = ui.Hex("#0B1130"), ui.Hex("#262270"), ui.Hex("#4F46E5")
		}

		// Smoothly blend the 3 agent palettes via spring weights
		wSum := max(float32(0.001), codexW+claudeW+agyW)
		mix3 := func(c1, c2, c3 ui.Color) ui.Color {
			c12 := c1.Mix(c2, claudeW/max(float32(0.001), codexW+claudeW))
			return c12.Mix(c3, agyW/wSum)
		}
		rtStart := mix3(codexS, claudeS, agyS)
		rtMid := mix3(codexM, claudeM, agyM)
		rtEnd := mix3(codexE, claudeE, agyE)

		// Low starts calm deep slate-tinted; rising intelligence deepens & charges the full sky!
		lowBase := ui.Hex("#2D3548").Mix(rtMid, 0.35)
		if p.Dark {
			lowBase = ui.Hex("#32394D").Mix(rtMid, 0.35)
		}
		charge := clampF32(0.22+intelFrac*0.78, 0, 1)
		startCol = lowBase.Mix(rtStart, charge)
		midCol = lowBase.Mix(rtMid, charge)
		endCol = lowBase.Mix(rtEnd, clampF32(0.40+intelFrac*0.60, 0, 1))

		// Fast / Ultrafast cyber-emerald-cyan boost (primarily Codex)
		if fastBlend > 0.005 {
			fS, fM, fE := ui.Hex("#04262E"), ui.Hex("#0E5A7A"), ui.Hex("#06B6D4")
			hS, hM, hE := ui.Hex("#021E26"), ui.Hex("#0D6E6E"), ui.Hex("#2DD4BF")
			startCol = startCol.Mix(fS.Mix(hS, hyperBlend), fastBlend*0.85)
			midCol = midCol.Mix(fM.Mix(hM, hyperBlend), fastBlend*0.85)
			endCol = endCol.Mix(fE.Mix(hE, hyperBlend), fastBlend*0.85)
		}

		// Ultra grand deep-space obsidian-violet cosmos
		if ultraBlend > 0.005 {
			uS, uM, uE := ui.Hex("#070B1E"), ui.Hex("#2E1065"), ui.Hex("#5B21B6")
			startCol = startCol.Mix(uS, ultraBlend)
			midCol = midCol.Mix(uM, ultraBlend)
			endCol = endCol.Mix(uE, ultraBlend)
		}
		coreCol = midCol.Mix(endCol, 0.45)
		return
	}

	// LAYER 1 (Pure-flat deep night-sky capsule, zero 3D shadow, zero glossy reflection, crisp unfilled stops).
	sl.Draw(func(pt *ui.Painter, r ui.Rect) {
		cy, trackRad, minX, _, span, cx, trackR, fillR, ok := geometry(r)
		if !ok {
			return
		}

		// Clean flat neutral unfilled track (ZERO drop shadow, ZERO 3D bevel)
		trackBg := ui.Hex("#D5DCE8")
		if p.Dark {
			trackBg = ui.Hex("#1B1F2E")
		}
		pt.Fill(trackR, trackBg, trackRad)

		startCol, midCol, endCol, _ := activeDeepColors()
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
						{Color: ui.Hex("#070B1E").Alpha(ultraBlend), At: 0.00},
						{Color: ui.Hex("#2E1065").Alpha(ultraBlend), At: 0.50},
						{Color: ui.Hex("#5B21B6").Alpha(ultraBlend), At: 1.00},
					},
				}, trackRad)
			} else {
				pt.FillGradient(targetFillR, fillGrad, trackRad)
			}

			// Minimal crisp unfilled stop dots ahead of the thumb
			unfilledDot := ui.Hex("#8A94A8")
			if p.Dark {
				unfilledDot = ui.Hex("#4E566E")
			}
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

	// LAYER 2 (Vendor-Fused Pure-Flat Deep Stardust / Firefly / Code-Stream Track):
	// Fuses each Coding Agent vendor's unmistakable brand DNA cleanly into the 18px flat deep capsule:
	//   - Codex (OpenAI):      Left `>_` terminal prompt + 3-lane emerald-mint code data streams & block cursor tips
	//   - Claude (Anthropic):  Left warm Claude sunburst watermark + drifting warm golden fireflies & miniature ✳ bursts
	//   - AGY (Antigravity):   Left levitating Antigravity `A` arch + deep sapphire-violet starfield & real Gemini ✦ sparkles
	//                          with whisper-soft Google 4-tone celestial halos
	// Animates continuously at 60 FPS whenever visible (respecting ReduceMotion); closes cleanly to 0 FPS once popover dismisses.
	iqDensity := clampF32(sl.Spring("iq-density", max(intelFrac, ultraBlend), ui.SpringOptions{
		Duration:  340 * time.Millisecond,
		Bounce:    0.06,
		Precision: 0.004,
	}), 0, 1)
	openaiSVG, claudeSVG, geminiSVG, agySVG := sliderVendorSVGs()

	sl.Children(func() {
		ui.Box(c.Key(key + "-intel-fx")).Absolute().Fill().PassThrough().Draw(func(pt *ui.Painter, r ui.Rect) {
			cy, trackRad, _, _, _, cx, trackR, fillR, ok := geometry(r)
			if !ok {
				return
			}
			nowDraw := pt.Now()
			kineticActive := !disabled && !pt.Preferences().ReduceMotion

			// Flow velocity scales gently by agent character + intelligence level + Codex speed tier
			baseRate := 0.026*float64(agyW) + 0.020*float64(claudeW) + 0.052*float64(codexW)
			targetRate := baseRate + 0.032*float64(iqDensity) + 0.028*float64(ultraBlend)
			switch normSpeed {
			case domain.TierFast:
				targetRate = 0.24
			case domain.TierUltrafast:
				targetRate = 0.78
			}

			var phase float64
			if !kineticActive {
				// Respect ReduceMotion / disabled with a crisp static composition (0 FPS)
				phase = 1.35 + float64(iqDensity)*1.8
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
					st.particleDist = math.Mod(st.particleDist+dt*st.speedRate, 1000.0)
				}
				phase = float64(now.UnixMilli()%3600000) / 1000.0
				pt.AnimationFrameRate(60)
			}
			dist := st.particleDist

			clipR := fillR
			rightEdge := cx - thumbD/2 - 2
			if ultraBlend > 0.5 {
				clipR = trackR
				rightEdge = trackR.X + trackR.W - 2
			}
			if clipR.W <= trackH+2 {
				return
			}

			// Active visibility budget: Low wakes ~18% (soft/restrained), High ~75%, XHigh/Max/Ultra 100%!
			activeBudget := clampF32(0.16+iqDensity*0.86+ultraBlend*0.25+fastBlend*0.20, 0, 1.05)

			// Left origin space reserved cleanly for the vendor anchor emblem when bar is wide enough
			anchorFade := clampF32((rightEdge-(trackR.X+22))/16.0, 0, 1)
			streamStartX := trackR.X + 4 + anchorFade*14

			pt.Clip(clipR, trackRad, func() {
				// ─── LEFT VENDOR ORIGIN ANCHOR (Clean subtle brand DNA at track entry) ───
				if anchorFade > 0.05 {
					ax := trackR.X + 10.5
					// Codex: Crisp minimalist `>_` terminal CLI prompt!
					if codexW > 0.02 {
						ca := anchorFade * codexW * (0.68 + 0.28*iqDensity)
						promptCol := ui.Hex("#D1FAE5").Alpha(ca)
						if fastBlend > 0.3 {
							promptCol = ui.Hex("#A5F3FC").Alpha(ca)
						}
						// Crisp '>' chevron
						pt.Line(ax-3.5, cy-2.8, ax-0.5, cy, 1.4, promptCol)
						pt.Line(ax-0.5, cy, ax-3.5, cy+2.8, 1.4, promptCol)
						// '_' cursor bar gently pulsing
						curPulse := float32(0.65) + 0.35*float32(math.Sin(phase*5.0))
						pt.Fill(ui.Rect{X: ax + 0.8, Y: cy + 2.0, W: 3.6, H: 1.25}, ui.RGBA(255, 255, 255, ca*curPulse), 0.5)
					}
					// Claude: Subtle warm Anthropic sunburst watermark gently breathing
					if claudeW > 0.02 && claudeSVG != nil {
						la := anchorFade * claudeW * (0.42 + 0.30*iqDensity)
						sz := float32(8.5)
						rot := float32(phase * 14.0)
						pt.Transform(ui.Rotation(rot), ax, cy, func() {
							pt.Icon(claudeSVG, ui.Rect{X: ax - sz/2, Y: cy - sz/2, W: sz, H: sz}, ui.Hex("#FEF3C7").Alpha(la))
						})
					}
					// AGY: Subtle Antigravity `A` arch gently levitating in zero gravity
					if agyW > 0.02 && agySVG != nil {
						ga := anchorFade * agyW * (0.48 + 0.32*iqDensity)
						sz := float32(8.5)
						hoverY := float32(math.Sin(phase*1.8)) * 0.75
						pt.Icon(agySVG, ui.Rect{X: ax - sz/2, Y: cy - sz/2 + hoverY, W: sz, H: sz}, ui.Hex("#E0F2FE").Alpha(ga))
					}
				}

				// ─── VENDOR-DNA STARDUST / FIREFLY / CODE-STREAM PARTICLES ───
				googleHalos := [4]ui.Color{
					ui.Hex("#60A5FA"), // Google Sapphire Blue
					ui.Hex("#C4B5FD"), // DeepMind Celestial Violet
					ui.Hex("#34D399"), // Google Mint
					ui.Hex("#FBBF24"), // Google Warm Gold
				}

				for i, sp := range stardustField {
					thresh := float32(i) / float32(len(stardustField))
					vis := clampF32((activeBudget-thresh)/0.18, 0, 1)
					if vis <= 0.02 {
						continue
					}

					// Horizontal travel: Codex streams right (+dist out of `>_`), Claude/AGY drift serenely
					var px float64
					if codexW > 0.5 && ultraBlend < 0.5 {
						px = math.Mod(float64(sp.fx)+dist*sp.speedMul, 1.0)
					} else {
						px = math.Mod(float64(sp.fx)-dist*sp.speedMul, 1.0)
						if px < 0 {
							px += 1.0
						}
					}
					sx := trackR.X + trackR.W*float32(px)
					if sx < streamStartX || sx > rightEdge+4 {
						continue
					}
					edgeFade := min(clampF32((sx-streamStartX)/10.0, 0, 1), clampF32((rightEdge-sx)/10.0, 0, 1))
					if edgeFade <= 0.02 {
						continue
					}

					levelBright := float32(0.45) + 0.55*iqDensity + 0.15*ultraBlend
					twinkle := float32(0.62) + float32(0.38)*float32(math.Sin(phase*sp.freq+sp.phase))
					baseAlpha := clampF32(sp.alpha*twinkle*edgeFade*vis*levelBright, 0, 0.96)

					// ─── 1. CODEX: Precision Terminal Emerald Code/Token Streams ───
					if codexW > 0.02 && ultraBlend < 0.95 {
						cw := codexW * (1.0 - ultraBlend*0.85)
						a := baseAlpha * cw
						laneY := trackR.Y + 4.5 + float32(sp.lane)*4.5
						dashLen := (float32(2.8) + sp.rad*1.7 + iqDensity*1.8) * (1.0 + fastBlend*0.9 + hyperBlend*2.1)
						dashH := float32(1.5)
						if sp.hero {
							dashH = 2.0
						}
						tailCol := ui.Hex("#6EE7B7")
						if fastBlend > 0.3 {
							tailCol = ui.Hex("#67E8F9")
						}
						// Crisp terminal code stream bar + crisp square CLI block cursor tip!
						pt.Fill(ui.Rect{X: sx - dashLen, Y: laneY - dashH/2, W: dashLen, H: dashH}, tailCol.Alpha(a*0.56), 0.75)
						blk := dashH + 0.3
						pt.Fill(ui.Rect{X: sx - blk/2, Y: laneY - blk/2, W: blk, H: blk}, ui.RGBA(255, 255, 255, a*0.96), 0.5)
						if sp.hero && (iqDensity > 0.65 || fastBlend > 0.3) {
							hr := float32(2.8)
							pt.Fill(ui.Rect{X: sx - hr, Y: laneY - hr, W: hr * 2, H: hr * 2}, tailCol.Alpha(a*0.22), hr)
						}
					}

					// ─── 2. CLAUDE: Warm Golden Fireflies + Miniature Claude Sunburst Asterisks (✳) ───
					if claudeW > 0.02 && ultraBlend < 0.95 {
						lw := claudeW * (1.0 - ultraBlend*0.85)
						a := baseAlpha * lw
						bob := float32(math.Sin(phase*(sp.freq*0.65)+sp.phase)) * 0.13
						fy := clampF32(sp.fy+bob, 0.22, 0.78)
						sy := trackR.Y + trackR.H*fy
						rOrb := sp.rad * (0.85 + 0.25*twinkle)
						warmHalo := ui.Hex("#F59E0B")
						warmCore := ui.Hex("#FEF3C7")
						if sp.hero && claudeSVG != nil && iqDensity > 0.38 {
							// Miniature authentic Claude Sunburst asterisk floating inside warm amber aura!
							h2 := rOrb * 2.6
							pt.Fill(ui.Rect{X: sx - h2, Y: sy - h2, W: h2 * 2, H: h2 * 2}, warmHalo.Alpha(a*0.20), h2)
							sz := float32(5.6) + rOrb*1.1
							rot := float32(phase*20.0 + sp.phase*57.0)
							pt.Transform(ui.Rotation(rot), sx, sy, func() {
								pt.Icon(claudeSVG, ui.Rect{X: sx - sz/2, Y: sy - sz/2, W: sz, H: sz}, ui.Hex("#FFFBEB").Alpha(a*0.95))
							})
						} else {
							h1 := rOrb * 2.0
							pt.Fill(ui.Rect{X: sx - h1, Y: sy - h1, W: h1 * 2, H: h1 * 2}, warmHalo.Alpha(a*0.24), h1)
							pt.Fill(ui.Rect{X: sx - rOrb, Y: sy - rOrb, W: rOrb * 2, H: rOrb * 2}, warmCore.Alpha(a*0.92), rOrb)
						}
					}

					// ─── 3. AGY & ULTRA: Deep Sapphire-Violet Starlight + Real Gemini Sparkles (✦) ───
					starWeight := max(agyW, ultraBlend)
					if starWeight > 0.02 {
						a := baseAlpha * starWeight
						bob := float32(math.Sin(phase*0.8+sp.phase)) * 0.04 * (1.0 - 0.7*hyperBlend)
						fy := clampF32(sp.fy+bob, 0.20, 0.80)
						sy := trackR.Y + trackR.H*fy
						rStar := sp.rad * (0.82 + 0.22*twinkle)

						tintHalo := googleHalos[i%2] // icy sapphire & celestial violet by default
						if agyW > 0.5 && ultraBlend < 0.4 && iqDensity > 0.65 {
							// Whisper-subtle Google 4-tone celestial halo accent on high intelligence
							tintHalo = googleHalos[i%len(googleHalos)]
						}

						// Warp streak when combined with Ultrafast
						if hyperBlend > 0.05 {
							trailW := (3.0 + rStar*4.2) * hyperBlend
							th := max(float32(1.0), rStar*1.1)
							pt.Fill(ui.Rect{X: sx - rStar, Y: sy - th/2, W: trailW, H: th}, tintHalo.Alpha(a*0.42), th/2)
						}

						if sp.hero && geminiSVG != nil && (iqDensity > 0.36 || ultraBlend > 0.2) {
							// Authentic Gemini 4-point sparkle SVG floating over soft flat celestial halo!
							sz := (float32(5.4) + rStar*1.6) * (0.88 + 0.20*twinkle)
							hr := sz * 0.62
							pt.Fill(ui.Rect{X: sx - hr, Y: sy - hr, W: hr * 2, H: hr * 2}, tintHalo.Alpha(a*0.22), hr)
							pt.Icon(geminiSVG, ui.Rect{X: sx - sz/2, Y: sy - sz/2, W: sz, H: sz}, ui.RGBA(255, 255, 255, a*0.96))
						} else {
							hr := rStar * 2.0
							pt.Fill(ui.Rect{X: sx - hr, Y: sy - hr, W: hr * 2, H: hr * 2}, tintHalo.Alpha(a*0.22), hr)
							pt.Fill(ui.Rect{X: sx - rStar, Y: sy - rStar, W: rStar * 2, H: rStar * 2}, ui.RGBA(255, 255, 255, a*0.94), rStar)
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
		cy, _, _, _, _, cx, _, _, ok := geometry(r)
		if !ok {
			return
		}

		_, _, _, coreCol := activeDeepColors()

		switchPulse := float32(0)
		if !st.switchAt.IsZero() && !pt.Preferences().ReduceMotion {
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
		pt.Fill(thumbR, ui.Hex("#FFFFFF"), thumbRad)

		// Intelligence scales emblem presence smoothly from Low (0.80) -> XHigh/Max/Ultra (1.05)
		emblemSz := (thumbD * 0.64) * (0.82 + 0.24*intelFrac + 0.06*ultraBlend + switchPulse*0.9)
		emblemAlpha := float32(0.76) + 0.24*intelFrac
		emblemRect := ui.Rect{X: cx - emblemSz/2, Y: cy - emblemSz/2, W: emblemSz, H: emblemSz}

		// Cross-fade authentic vendor emblems seamlessly during tab/agent switches
		if codexW > 0.02 && openaiSVG != nil {
			rot := intelFrac*180.0 + ultraBlend*60.0 + switchPulse*45.0
			pt.Transform(ui.Rotation(rot), cx, cy, func() {
				pt.Icon(openaiSVG, emblemRect, coreCol.Alpha(emblemAlpha*codexW))
			})
		}
		if claudeW > 0.02 && claudeSVG != nil {
			rot := intelFrac*60.0 + switchPulse*30.0
			pt.Transform(ui.Rotation(rot), cx, cy, func() {
				pt.Icon(claudeSVG, emblemRect, coreCol.Alpha(emblemAlpha*claudeW))
			})
		}
		if agyW > 0.02 && geminiSVG != nil {
			pt.Icon(geminiSVG, emblemRect, coreCol.Alpha(emblemAlpha*agyW))
		}
	})
}

func (s *desktop) prepareFullModelPicker(allowSwitchRT bool, runtimeID string) {
	s.modelSearch = ""
	s.modelSearchFocus = true
	s.modelPermMenuOpen = false
	s.modelAgentMenuRT = ""
	s.modelManageOpen = false
	if !allowSwitchRT {
		s.modelProviderTab = runtimeID
	} else if domain.IsKnownRuntime(runtimeID) {
		// Start focused on the active session's provider tab while keeping all
		// other agents and All/Favorites one click away on the left rail.
		s.modelProviderTab = runtimeID
	} else {
		s.modelProviderTab = ""
	}
	// Trigger live CLI model probe if any available runtime still has no models loaded.
	for _, desc := range domain.RegisteredRuntimes() {
		rt := desc.ID
		if s.probes[rt].Available && len(s.probes[rt].Models) == 0 && !s.isProbingRuntime(rt) {
			s.probe()
			break
		}
	}
}

// effortSliderControl renders the tactile draggable pill slider in Settings
// with clickable step labels and a live tier badge.
func (s *desktop) effortSliderControl(
	c *ui.Context,
	p palette,
	key, runtimeID, modelID string,
	current domain.EffortLevel,
	disabled bool,
	showDesc bool,
	onChange func(domain.EffortLevel),
) {
	levels := s.effortsForModel(runtimeID, modelID)
	idx := effortIndex(levels, current)
	activeLevel := levels[idx]
	sliderDisabled := disabled || len(levels) <= 1

	ui.Column(c.Key(key)).FillWidth().Gap(8).Children(func() {
		// Header row: Brain icon + Thinking level title + Active level badge
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			iconColor := p.IconMuted
			if activeLevel == domain.EffortUltra {
				iconColor = ultraAccentColor(p.Dark)
			} else if activeLevel != domain.EffortDefault {
				iconColor = p.Accent
			}
			ui.Icon(c, lucide.Lightbulb()).FontSize(14).TextColor(iconColor).Shrink(0)
			ui.Text(c, s.tr("Thinking level")).FontSize(12.5).FontWeight(600).TextColor(p.Text).Grow(1)

			badgeBg, badgeBorder, badgeFg := p.Surface, p.BorderSubtle, p.TextMuted
			if activeLevel == domain.EffortUltra {
				uc := ultraAccentColor(p.Dark)
				badgeBg, badgeBorder, badgeFg = uc.Alpha(0.14), uc.Alpha(0.40), uc
			} else if activeLevel != domain.EffortDefault {
				badgeBg, badgeBorder, badgeFg = p.AccentSurface, p.Accent.Alpha(0.35), p.Accent
			}
			ui.Text(c, s.effortLabel(activeLevel)).FontSize(11).FontWeight(620).TextColor(badgeFg).
				Padding(2, 8).Radius(999).Background(badgeBg).Border(1, badgeBorder).SingleLine()
		})

		if len(levels) > 1 {
			rtB1, rtB2 := providerBrandPalette(runtimeID, p)
			s.tactileEffortSliderStyled(c, p, key+"-slider", runtimeID, levels, activeLevel, domain.TierStandard, rtB1, rtB2, false, sliderDisabled, onChange)

			// Clickable step tick labels aligned along the track
			ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
				for i, lvl := range levels {
					stepLvl := lvl
					isCur := i == idx
					tick := ui.ButtonBase(c.Key(key+"-tick-"+string(stepLvl))).Label(s.effortLabel(stepLvl)).
						Padding(2, 4).Radius(5).Disabled(sliderDisabled).Transition(p.Transition)
					if !sliderDisabled {
						tick.Cursor(ui.CursorPointer)
						if tick.Hovered() && !isCur {
							tick.Background(p.SurfaceHover)
						}
					}
					fg := p.TextSubtle
					weight := 480
					if isCur {
						if stepLvl == domain.EffortUltra {
							fg = ultraAccentColor(p.Dark)
						} else {
							fg = p.Accent
						}
						weight = 650
					}
					tick.Children(func() {
						ui.Text(c, s.effortLabel(stepLvl)).FontSize(11).FontWeight(weight).TextColor(fg).SingleLine()
					}).OnClick(func() {
						if stepLvl != activeLevel && onChange != nil {
							onChange(stepLvl)
						}
					})
				}
			})
		}

		if showDesc {
			desc := s.effortDescription(activeLevel)
			if activeLevel == domain.EffortDefault {
				if def := s.defaultEffortForModel(runtimeID, modelID); def != domain.EffortDefault {
					desc += " (" + s.effortLabel(def) + ")"
				}
			}
			ui.Text(c, desc).FontSize(11).LineHeight(1.4).TextColor(p.TextMuted)
		}
	})
}

// unifiedModelSelectorPill renders a T3-Code / Cindy style unified multi-provider model selector
// for creating a new session: the trigger displays only [Brand Icon] <model name> [⌄], and the
// popover lets the user pick any model across all available runtimes (Codex/OpenAI, Claude, AGY)
// without a separate runtime step.
func (s *desktop) unifiedModelSelectorPill(
	c *ui.Context,
	p palette,
	key string,
	currentRT, currentModel string,
	open *bool,
	disabled bool,
	placement overlay.Placement,
	onSelect func(rt, model string),
) {
	fallback := s.runtimeSettings.ConfigFor(currentRT).Model
	shown := displayModelName(s, currentRT, currentModel, fallback)

	btn := ui.ButtonBase(c.Key(key)).Label(shown).
		Height(26).Padding(0, 9).Gap(6).Radius(7).AlignItems(ui.Center).
		Shrink(1).MinWidth(0).Disabled(disabled).
		Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.55).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
		if btn.Hovered() || *open {
			btn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
		}
	}
	btn.Children(func() {
		modelLogo(c, currentRT, shown, 14)
		ui.Text(c, shown).FontSize(12).FontWeight(550).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
		ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
	})

	if disabled {
		*open = false
		return
	}

	overlay.Popover(c.Key(key+"-pop"), btn, open, overlay.PopoverProps{Placement: placement}, func() {
		activeModel := strings.TrimSpace(currentModel)
		ui.Column(c).Width(272).Gap(4).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Padding(2, 6, 4, 6).Children(func() {
				ui.Text(c, s.tr("Select model")).FontSize(11.5).FontWeight(620).TextColor(p.TextMuted).Grow(1)
				cfgLink := ui.ButtonBase(c.Key(key+"-open-rt-settings")).Label(s.tr("Settings")).
					Height(20).Padding(0, 6).Gap(4).Radius(5).Cursor(ui.CursorPointer)
				if cfgLink.Hovered() {
					cfgLink.Background(p.SurfaceHover)
				}
				cfgLink.Children(func() {
					ui.Icon(c, lucide.Settings()).FontSize(11).TextColor(p.TextSubtle)
					ui.Text(c, s.tr("Settings")).FontSize(10.5).TextColor(p.TextSubtle)
				}).OnClick(func() {
					*open = false
					s.openSettings(1, currentRT)
				})
			})

			ui.Scroll(c.Key(key + "-scroll")).MaxHeight(300).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for gi, desc := range domain.RegisteredRuntimes() {
						rt := desc.ID
						avail := s.probes[rt].Available
						if gi > 0 {
							ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(4, 6, 4, 6)
						}
						models := append([]domain.ModelInfo(nil), s.runtimeModels(rt)...)
						if rt == currentRT && activeModel != "" && !s.hasLiveModel(rt, activeModel) {
							models = append([]domain.ModelInfo{{ID: activeModel, Name: activeModel}}, models...)
						}
						if !avail {
							installing := s.installJobs[rt].State == app.InstallRunning
							ui.Row(c).FillWidth().Padding(4, 8).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Opacity(0.65).Children(func() {
									runtimeLogo(c, rt, 14)
									ui.Text(c, runtimeName(rt)).FontSize(12).FontWeight(560).TextColor(p.TextMuted).SingleLine()
								})
								if installing {
									ui.Text(c, s.tr("Installing…")).FontSize(10.5).FontWeight(560).TextColor(p.Accent).
										Padding(2, 7).Radius(5).Background(p.AccentSurface).SingleLine()
								} else {
									inst := ui.ButtonBase(c.Key(key+"-install-"+rt)).Label(s.tr("Install now")+" "+runtimeName(rt)).
										Height(22).Padding(0, 8).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
										Cursor(ui.CursorPointer).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35)).
										Transition(p.Transition)
									if inst.Hovered() {
										inst.Background(p.Accent.Alpha(0.22)).BorderColor(p.Accent)
									}
									inst.Children(func() {
										ui.Icon(c, lucide.Download()).FontSize(11).TextColor(p.Accent).Shrink(0)
										ui.Text(c, s.tr("Install")).FontSize(11).FontWeight(600).TextColor(p.Accent).SingleLine()
									}).OnClick(func() {
										*open = false
										s.openSettings(1, rt)
										s.startInstall(rt, "")
									})
								}
							})
							continue
						}
						for _, m := range models {
							info := m
							selected := rt == currentRT && info.MatchesID(activeModel)
							row := ui.ButtonBase(c.Key(key+"-"+rt+"-"+info.ID)).Label(info.Name).
								FillWidth().Height(32).Padding(0, 8).Gap(8).Radius(7).
								Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
							if selected {
								row.Background(p.AccentSurface)
							} else if row.Hovered() {
								row.Background(p.SurfaceHover)
							}
							row.Children(func() {
								modelLogo(c, rt, info.ID, 15)
								weight := 500
								if selected {
									weight = 620
								}
								ui.Text(c, info.Name).FontSize(12.5).FontWeight(weight).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if selected {
									ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
								}
							}).OnClick(func() {
								*open = false
								if onSelect != nil {
									onSelect(rt, info.ID)
								}
							})
						}
					}
				})
			})

			// Custom model input for the active runtime
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(4, 0, 4, 0)
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Children(func() {
					in := field.Input(c.Key(key+"-custom-input"), &s.customModelDraft, field.InputProps{
						Placeholder: s.tr("Custom model ID…"),
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).Font("monospace").FontSize(11.5).Label(s.tr("Custom model ID…"))
					in.OnTextKey(func(tk ui.TextKey) bool {
						if tk.Key == ui.KeyEnter {
							v := strings.TrimSpace(tk.Text())
							if v != "" {
								s.customModelDraft = ""
								*open = false
								if onSelect != nil {
									onSelect(currentRT, v)
								}
							}
							return true
						}
						return false
					})
				})
				lobeBtn(c, p, key+"-apply-custom", s.tr("Apply"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Disabled: strings.TrimSpace(s.customModelDraft) == "",
				}).OnClick(func() {
					v := strings.TrimSpace(s.customModelDraft)
					if v != "" {
						s.customModelDraft = ""
						*open = false
						if onSelect != nil {
							onSelect(currentRT, v)
						}
					}
				})
			})
		})
	})
}

// effortPopoverPill renders a compact Thinking Effort pill whose popover hosts a draggable Slider.
func (s *desktop) effortPopoverPill(
	c *ui.Context,
	p palette,
	key, runtimeID string,
	eff domain.EffortLevel,
	open *bool,
	disabled bool,
	height float32,
	onChange func(domain.EffortLevel),
) {
	label := s.effortLabel(eff)

	btn := ui.ButtonBase(c.Key(key)).Label(s.tr("Thinking level")+" · "+label).
		Height(height).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Disabled(disabled).Transition(p.Transition)
	bg, border, fg := p.Surface, p.BorderSubtle, p.TextMuted
	if eff != domain.EffortDefault {
		bg, border, fg = p.AccentSurface, p.Accent.Alpha(0.35), p.Accent
	}
	btn.Background(bg).Border(1, border)
	if disabled {
		btn.Opacity(0.55).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
		if btn.Hovered() || *open {
			btn.BorderColor(p.BorderStrong)
		}
	}
	btn.Children(func() {
		ui.Icon(c, lucide.Lightbulb()).FontSize(12).TextColor(fg).Shrink(0)
		ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(fg).SingleLine()
		ui.Icon(c, lucide.ChevronDown()).FontSize(11).TextColor(fg.Alpha(0.75)).Shrink(0)
	})

	if disabled {
		*open = false
		return
	}

	overlay.Popover(c.Key(key+"-pop"), btn, open, overlay.PopoverProps{
		Placement: overlay.Top,
	}, func() {
		ui.Column(c).Width(288).Padding(2, 4).Children(func() {
			s.effortSliderControl(c, p, key+"-slider-ctrl", runtimeID, "", eff, false, true, onChange)
		})
	})
}

// composerEffortPill renders the Thinking Effort pill inside an existing session composer.
func (s *desktop) composerEffortPill(c *ui.Context, p palette, t domain.Thread, disabled bool) {
	eff := s.effectiveThreadEffort(t)
	s.effortPopoverPill(c, p, "composer-effort-"+t.ID, t.Runtime, eff, &s.effortPopOpen, disabled, 24, func(next domain.EffortLevel) {
		lvl := next
		s.updateThreadConfig(t.ID, nil, nil, &lvl, nil, nil)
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
			icon:  lucide.Gauge(),
		},
		{
			tier:  domain.TierFast,
			label: s.tr("Fast"),
			desc:  s.tr("1.5x speed, higher usage"),
			icon:  lucide.Zap(),
		},
		{
			tier:  domain.TierUltrafast,
			label: s.tr("Ultrafast"),
			desc:  s.tr("Fastest responses for latency-sensitive work"),
			icon:  lucide.Rocket(),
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

func speedTierColors(p palette, tier domain.ServiceTier) (bg, border, fg ui.Color, icon *ui.SVG) {
	switch domain.EffectiveServiceTier(tier, domain.TierStandard) {
	case domain.TierFast:
		return p.AccentSurface, p.Accent.Alpha(0.42), p.Accent, lucide.Zap()
	case domain.TierUltrafast:
		if p.Dark {
			return ui.Hex("#8b5cf6").Alpha(0.18), ui.Hex("#a78bfa").Alpha(0.45), ui.Hex("#c4b5fd"), lucide.Rocket()
		}
		return ui.Hex("#7c3aed").Alpha(0.11), ui.Hex("#7c3aed").Alpha(0.35), ui.Hex("#6d28d9"), lucide.Rocket()
	default:
		return p.Surface, p.BorderSubtle, p.TextMuted, lucide.Gauge()
	}
}

// speedTierBadge renders a compact, understated read-only tag for Fast / Ultrafast in timeline stats.
func (s *desktop) speedTierBadge(c *ui.Context, p palette, tier domain.ServiceTier) {
	eff := domain.EffectiveServiceTier(tier, domain.TierStandard)
	if eff == domain.TierStandard {
		return
	}
	bg, _, fg, ic := speedTierColors(p, eff)
	wash := bg.Alpha(0.75)
	if p.Dark {
		wash = bg.Alpha(0.85)
	}
	ui.Row(c).Height(18).Padding(0, 6).Gap(3.5).Radius(5).AlignItems(ui.Center).Shrink(0).
		Background(wash).Children(func() {
		ui.Icon(c, ic).Size(10.5, 10.5).FontSize(10.5).TextColor(fg).Shrink(0)
		ui.Text(c, s.speedTierLabel(eff)).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
	})
}

// speedTierPill renders the interactive Codex speed tier switcher pill (Standard / Fast / Ultrafast).
func (s *desktop) speedTierPill(
	c *ui.Context,
	p palette,
	key string,
	current domain.ServiceTier,
	open *bool,
	disabled bool,
	height float32,
	onChange func(domain.ServiceTier),
) {
	eff := domain.EffectiveServiceTier(current, domain.TierStandard)
	label := s.speedTierLabel(eff)
	bg, border, fg, ic := speedTierColors(p, eff)

	btn := ui.ButtonBase(c.Key(key)).Label(s.tr("Speed tier")+" · "+label).
		Height(height).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Disabled(disabled).Background(bg).Border(1, border).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.55).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
		if btn.Hovered() || *open {
			btn.BorderColor(p.BorderStrong)
		}
	}
	btn.Children(func() {
		ui.Icon(c, ic).FontSize(12).TextColor(fg).Shrink(0)
		ui.Text(c, label).FontSize(11.5).FontWeight(600).TextColor(fg).SingleLine()
		ui.Icon(c, lucide.ChevronDown()).FontSize(11).TextColor(fg.Alpha(0.75)).Shrink(0)
	})

	if disabled {
		*open = false
		return
	}

	overlay.Popover(c.Key(key+"-pop"), btn, open, overlay.PopoverProps{
		Placement: overlay.Top,
	}, func() {
		ui.Column(c).Width(256).Gap(4).Children(func() {
			ui.Text(c, s.tr("Codex speed tier")).FontSize(11.5).FontWeight(620).TextColor(p.TextMuted).Padding(2, 8, 4, 8)
			for _, spec := range s.codexSpeedSpecs() {
				opt := spec
				selected := eff == opt.tier
				optBg, _, optFg, optIcon := speedTierColors(p, opt.tier)
				row := ui.ButtonBase(c.Key(key+"-opt-"+string(opt.tier))).Label(opt.label).
					FillWidth().Padding(8, 10).Gap(9).Radius(8).AlignItems(ui.Center).
					Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
				if selected {
					if opt.tier == domain.TierStandard {
						row.Background(p.AccentSurface)
					} else {
						row.Background(optBg)
					}
				} else if row.Hovered() {
					row.Background(p.SurfaceHover)
				}
				row.Children(func() {
					icCol := optFg
					if opt.tier == domain.TierStandard && selected {
						icCol = p.Accent
					}
					ui.Icon(c, optIcon).FontSize(14).TextColor(icCol).Shrink(0)
					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						weight := 540
						if selected {
							weight = 630
						}
						txtCol := p.Text
						if selected && opt.tier != domain.TierStandard {
							txtCol = optFg
						}
						ui.Text(c, opt.label).FontSize(12.5).FontWeight(weight).TextColor(txtCol).SingleLine()
						ui.Text(c, opt.desc).FontSize(11).LineHeight(1.35).TextColor(p.TextMuted)
					})
					if selected {
						chkCol := p.Accent
						if opt.tier != domain.TierStandard {
							chkCol = optFg
						}
						ui.Icon(c, lucide.Check()).FontSize(13).TextColor(chkCol).Shrink(0)
					}
				}).OnClick(func() {
					*open = false
					if onChange != nil {
						onChange(opt.tier)
					}
				})
			}
		})
	})
}

type composerPickerOpts struct {
	Key                  string
	AllowSwitchRT        bool
	ReadOnly             bool
	Disabled             bool
	DisabledReason       string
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
		return lucide.ShieldOff()
	case domain.ModeAuto:
		return lucide.ShieldCheck()
	case domain.ModeAutoAcceptEdits:
		return lucide.PenLine()
	default:
		return lucide.Lock()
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

// permissionModeList renders the shared Cindy × T3 Code permission mode option rows.
func (s *desktop) permissionModeList(
	c *ui.Context,
	p palette,
	key string,
	effMode domain.PermissionMode,
	onSelect func(domain.PermissionMode),
) {
	ui.Column(c).Width(262).Gap(1.5).Children(func() {
		ui.Text(c, s.tr("Permissions")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 8, 4, 8)
		for _, m := range domain.SupportedPermissionModes() {
			opt := m
			selected := effMode == opt
			row := ui.ButtonBase(c.Key(key+"-opt-"+string(opt))).Label(s.permissionModeFullLabel(opt)).
				FillWidth().Padding(6, 9).Gap(8).Radius(7).AlignItems(ui.Start).
				Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
			switch {
			case selected:
				row.Background(p.SidebarRowSelected)
			case row.Hovered():
				row.Background(p.SurfaceHover)
			}
			row.Children(func() {
				icCol := p.IconMuted
				if selected {
					icCol = p.Text
				}
				ui.Box(c).Padding(2, 0, 0, 0).Shrink(0).Children(func() {
					ui.Icon(c, permissionModeIcon(opt)).FontSize(13).TextColor(icCol)
				})
				ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
					weight := 530
					if selected {
						weight = 620
					}
					ui.Text(c, s.permissionModeFullLabel(opt)).FontSize(12).FontWeight(weight).TextColor(p.Text).SingleLine()
					ui.Text(c, s.permissionModeShortDesc(opt)).FontSize(11).LineHeight(1.32).TextColor(p.TextMuted)
				})
				if selected {
					ui.Box(c).Padding(2, 0, 0, 0).Shrink(0).Children(func() {
						ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent)
					})
				}
			}).OnClick(func() {
				if onSelect != nil {
					onSelect(opt)
				}
			})
		}
	})
}

// permissionModePopover renders a clean Cindy × T3 Code style permission selector popover
// with aligned mode icons, concise descriptions, and right-aligned selection checkmarks.
func (s *desktop) permissionModePopover(
	c *ui.Context,
	p palette,
	key string,
	current domain.PermissionMode,
	open *bool,
	placement overlay.Placement,
	chevronUp bool,
	onSelect func(domain.PermissionMode),
) {
	effMode := domain.NormalizePermissionMode(current)
	btn := ui.ButtonBase(c.Key(key)).Label(s.permissionModeFullLabel(effMode)).
		Height(26).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	if btn.Hovered() || *open {
		btn.Background(p.SurfaceHover)
	}
	fg := p.TextMuted
	if *open || effMode != domain.DefaultPermissionMode {
		fg = p.Text
	}
	btn.Children(func() {
		ui.Icon(c, permissionModeIcon(effMode)).FontSize(13).TextColor(fg).Shrink(0)
		ui.Text(c, s.permissionModeFullLabel(effMode)).FontSize(12).FontWeight(530).TextColor(fg).SingleLine()
		chev := lucide.ChevronDown()
		if chevronUp {
			chev = lucide.ChevronUp()
		}
		ui.Icon(c, chev).FontSize(12).TextColor(p.IconMuted).Shrink(0)
	})

	overlay.Popover(c.Key(key+"-pop"), btn, open, overlay.PopoverProps{
		Placement: placement,
	}, func() {
		s.permissionModeList(c, p, key, effMode, func(opt domain.PermissionMode) {
			*open = false
			if onSelect != nil {
				onSelect(opt)
			}
		})
	})
}

// composerSpeedToolbarBtn renders the standalone composer toolbar Speed control (R-38).
// Speed tiers are only enabled for runtimes declaring Capabilities.SpeedTiers (Codex);
// other agents show the button disabled with a clear tooltip.
func (s *desktop) composerSpeedToolbarBtn(
	c *ui.Context,
	p palette,
	key, runtimeID, modelID string,
	current domain.ServiceTier,
	open *bool,
	locked bool,
	onChange func(domain.ServiceTier),
) {
	supported := domain.RuntimeSupportsSpeed(runtimeID)
	specs := s.serviceTiersForModel(runtimeID, modelID)
	if supported && len(specs) == 0 {
		specs = s.codexSpeedSpecs()
	}
	eff := domain.TierStandard
	if supported {
		eff = s.resolvedServiceTier(runtimeID, modelID, current)
	}
	label := s.speedTierLabel(eff)
	disabled := locked || !supported || len(specs) <= 1

	fg := p.TextSubtle
	if !disabled {
		if eff != domain.TierStandard {
			_, _, fg, _ = speedTierColors(p, eff)
		} else {
			fg = p.TextMuted
		}
	}
	ic := lucide.Zap()
	if supported && eff == domain.TierUltrafast {
		ic = lucide.Rocket()
	}

	btn := ui.ButtonBase(c.Key(key)).Label(s.tr("Speed tier")+" · "+label).
		Height(26).Padding(0, 7).Gap(4.5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Disabled(disabled).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
		if *open || btn.Hovered() {
			btn.Background(p.SurfaceHover)
			if eff == domain.TierStandard {
				fg = p.Text
			}
		}
	}
	btn.Children(func() {
		ui.Icon(c, ic).FontSize(12).TextColor(fg).Shrink(0)
		ui.Text(c, label).FontSize(11.5).FontWeight(520).TextColor(fg).SingleLine()
		ui.Icon(c, lucide.ChevronDown()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
	})

	if !supported {
		overlay.Tooltip(c, btn, s.tr("Only Codex supports speed tiers"), overlay.TooltipProps{})
	}
	if disabled {
		if open != nil {
			*open = false
		}
		return
	}

	overlay.Popover(c.Key(key+"-pop"), btn, open, overlay.PopoverProps{
		Placement: overlay.Top,
	}, func() {
		ui.Column(c).Width(244).Gap(3).Children(func() {
			ui.Text(c, s.tr("Speed tier")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 8, 4, 8)
			for _, spec := range specs {
				opt := spec
				selected := eff == opt.tier
				optBg, _, optFg, optIcon := speedTierColors(p, opt.tier)
				row := ui.ButtonBase(c.Key(key+"-opt-"+string(opt.tier))).Label(opt.label).
					FillWidth().Padding(6, 9).Gap(8).Radius(7).AlignItems(ui.Center).
					Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
				if selected {
					if opt.tier == domain.TierStandard {
						row.Background(p.SidebarRowSelected)
					} else {
						row.Background(optBg)
					}
				} else if row.Hovered() {
					row.Background(p.SurfaceHover)
				}
				row.Children(func() {
					icCol := optFg
					if opt.tier == domain.TierStandard && selected {
						icCol = p.Accent
					}
					ui.Icon(c, optIcon).FontSize(13).TextColor(icCol).Shrink(0)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
						w := 520
						if selected {
							w = 620
						}
						txtCol := p.Text
						if selected && opt.tier != domain.TierStandard {
							txtCol = optFg
						}
						ui.Text(c, opt.label).FontSize(12).FontWeight(w).TextColor(txtCol).SingleLine()
						if sub := s.speedMenuSubtitle(opt); sub != "" {
							ui.Text(c, sub).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
						}
					})
					if selected {
						ui.Icon(c, lucide.Check()).FontSize(12.5).TextColor(icCol).Shrink(0)
					}
				}).OnClick(func() {
					*open = false
					if onChange != nil {
						onChange(opt.tier)
					}
				})
			}
		})
	})
}

// composerPermToolbarBtn renders the standalone composer toolbar Permission control (R-38).
func (s *desktop) composerPermToolbarBtn(
	c *ui.Context,
	p palette,
	key string,
	current domain.PermissionMode,
	open *bool,
	disabled bool,
	onSelect func(domain.PermissionMode),
) {
	effMode := domain.NormalizePermissionMode(current)
	fg := p.TextMuted
	if effMode != domain.DefaultPermissionMode {
		fg = p.Accent
	}
	btn := ui.ButtonBase(c.Key(key)).Label(s.permissionModeFullLabel(effMode)).
		Height(26).Padding(0, 7).Gap(4.5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Disabled(disabled).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
		if *open || btn.Hovered() {
			btn.Background(p.SurfaceHover)
			if effMode == domain.DefaultPermissionMode {
				fg = p.Text
			}
		}
	}
	btn.Children(func() {
		ui.Icon(c, permissionModeIcon(effMode)).FontSize(12).TextColor(fg).Shrink(0)
		ui.Text(c, s.permissionModeFullLabel(effMode)).FontSize(11.5).FontWeight(520).TextColor(fg).SingleLine()
		ui.Icon(c, lucide.ChevronDown()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
	})

	if disabled {
		if open != nil {
			*open = false
		}
		return
	}

	overlay.Popover(c.Key(key+"-pop"), btn, open, overlay.PopoverProps{
		Placement: overlay.Top,
	}, func() {
		s.permissionModeList(c, p, key, effMode, func(opt domain.PermissionMode) {
			*open = false
			if onSelect != nil {
				onSelect(opt)
			}
		})
	})
}
