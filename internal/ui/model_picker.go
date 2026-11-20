package ui

import (
	"fmt"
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
	models := s.runtimeModels(rt)
	if len(models) == 0 {
		return domain.ModelInfo{}, false
	}
	for _, m := range models {
		if m.IsDefault {
			return m, true
		}
	}
	return models[0], true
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
		Background(p.Surface).Border(1, p.BorderSubtle).Transition(uiButtonTransition)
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

			ui.Scroll(c.Key(key+"-scroll")).MaxHeight(260).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for _, m := range models {
						info := m
						selected := (activeModel != "" && info.MatchesID(activeModel)) ||
							(activeModel == "" && fallbackModel != "" && info.MatchesID(fallbackModel))
						row := ui.ButtonBase(c.Key(key+"-opt-"+info.ID)).Label(info.Name).
							FillWidth().Height(32).Padding(0, 8).Gap(8).Radius(7).
							Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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

type cosmicStar struct {
	fx, fy     float32
	rad, alpha float32
	driftX     float32
	driftY     float32
	freq       float64
	phase      float64
	sparkle    bool
}

var ultraStarField = []cosmicStar{
	// Hero 4-point glowing sparkle stars (foreground)
	{fx: 0.145, fy: 0.56, rad: 1.55, alpha: 0.96, driftX: 0.016, driftY: -0.008, freq: 2.3, phase: 0.4, sparkle: true},
	{fx: 0.505, fy: 0.48, rad: 1.75, alpha: 0.98, driftX: 0.019, driftY: -0.010, freq: 1.9, phase: 1.9, sparkle: true},
	{fx: 0.755, fy: 0.58, rad: 1.65, alpha: 0.95, driftX: 0.015, driftY: 0.007, freq: 2.5, phase: 3.7, sparkle: true},
	// Midground twinkling constellation stars
	{fx: 0.068, fy: 0.48, rad: 1.25, alpha: 0.85, driftX: 0.012, driftY: -0.005, freq: 2.7, phase: 0.9},
	{fx: 0.098, fy: 0.36, rad: 0.90, alpha: 0.62, driftX: 0.009, driftY: 0.004, freq: 3.1, phase: 2.1},
	{fx: 0.210, fy: 0.68, rad: 1.05, alpha: 0.70, driftX: 0.011, driftY: -0.006, freq: 2.4, phase: 4.2},
	{fx: 0.265, fy: 0.31, rad: 0.95, alpha: 0.58, driftX: 0.008, driftY: 0.005, freq: 2.9, phase: 1.3},
	{fx: 0.325, fy: 0.55, rad: 1.30, alpha: 0.82, driftX: 0.014, driftY: -0.007, freq: 2.1, phase: 5.0},
	{fx: 0.388, fy: 0.38, rad: 0.85, alpha: 0.54, driftX: 0.009, driftY: 0.004, freq: 3.4, phase: 0.2},
	{fx: 0.435, fy: 0.62, rad: 1.35, alpha: 0.88, driftX: 0.013, driftY: -0.005, freq: 2.6, phase: 2.8},
	{fx: 0.478, fy: 0.34, rad: 1.10, alpha: 0.74, driftX: 0.010, driftY: 0.006, freq: 2.2, phase: 4.6},
	{fx: 0.568, fy: 0.66, rad: 1.05, alpha: 0.66, driftX: 0.011, driftY: -0.006, freq: 3.0, phase: 1.7},
	{fx: 0.622, fy: 0.41, rad: 1.20, alpha: 0.80, driftX: 0.013, driftY: 0.005, freq: 2.5, phase: 3.3},
	{fx: 0.678, fy: 0.30, rad: 0.95, alpha: 0.60, driftX: 0.008, driftY: -0.004, freq: 3.3, phase: 5.5},
	{fx: 0.708, fy: 0.69, rad: 0.85, alpha: 0.55, driftX: 0.009, driftY: 0.004, freq: 2.8, phase: 0.7},
	{fx: 0.812, fy: 0.39, rad: 1.15, alpha: 0.72, driftX: 0.012, driftY: -0.005, freq: 2.3, phase: 2.4},
	{fx: 0.868, fy: 0.57, rad: 1.25, alpha: 0.80, driftX: 0.014, driftY: 0.006, freq: 2.9, phase: 4.1},
	{fx: 0.925, fy: 0.44, rad: 0.90, alpha: 0.58, driftX: 0.010, driftY: -0.004, freq: 3.2, phase: 1.5},
	// Deep background dust stars (slow parallax)
	{fx: 0.175, fy: 0.42, rad: 0.70, alpha: 0.42, driftX: 0.005, driftY: -0.002, freq: 1.7, phase: 3.0},
	{fx: 0.360, fy: 0.67, rad: 0.75, alpha: 0.44, driftX: 0.006, driftY: 0.002, freq: 1.6, phase: 1.1},
	{fx: 0.595, fy: 0.53, rad: 0.72, alpha: 0.45, driftX: 0.005, driftY: -0.003, freq: 1.8, phase: 4.8},
	{fx: 0.840, fy: 0.68, rad: 0.70, alpha: 0.40, driftX: 0.005, driftY: 0.002, freq: 1.5, phase: 2.2},
}

type speedParticle struct {
	fx, fy     float32
	rad, alpha float32
	speedMul   float64
	freq       float64
	phase      float64
}

// speedParticleField defines luminous streaming particles inside the filled
// slider track when Codex Fast or Ultrafast speed tiers are enabled.
var speedParticleField = []speedParticle{
	{fx: 0.06, fy: 0.34, rad: 1.15, alpha: 0.84, speedMul: 0.92, freq: 2.1, phase: 0.3},
	{fx: 0.12, fy: 0.68, rad: 1.45, alpha: 0.94, speedMul: 1.24, freq: 1.8, phase: 1.5},
	{fx: 0.17, fy: 0.48, rad: 0.90, alpha: 0.62, speedMul: 0.78, freq: 2.7, phase: 2.9},
	{fx: 0.23, fy: 0.26, rad: 1.00, alpha: 0.72, speedMul: 1.05, freq: 2.3, phase: 4.1},
	{fx: 0.29, fy: 0.74, rad: 1.30, alpha: 0.88, speedMul: 1.16, freq: 1.9, phase: 0.8},
	{fx: 0.36, fy: 0.42, rad: 1.50, alpha: 0.96, speedMul: 1.32, freq: 2.0, phase: 3.4},
	{fx: 0.42, fy: 0.62, rad: 0.85, alpha: 0.56, speedMul: 0.74, freq: 2.9, phase: 5.0},
	{fx: 0.49, fy: 0.29, rad: 1.20, alpha: 0.82, speedMul: 1.08, freq: 2.4, phase: 1.2},
	{fx: 0.55, fy: 0.55, rad: 1.05, alpha: 0.76, speedMul: 0.95, freq: 2.2, phase: 4.6},
	{fx: 0.62, fy: 0.72, rad: 1.35, alpha: 0.90, speedMul: 1.28, freq: 1.7, phase: 2.1},
	{fx: 0.68, fy: 0.36, rad: 0.95, alpha: 0.68, speedMul: 0.84, freq: 2.6, phase: 0.6},
	{fx: 0.74, fy: 0.58, rad: 1.40, alpha: 0.92, speedMul: 1.20, freq: 2.1, phase: 3.8},
	{fx: 0.81, fy: 0.28, rad: 1.10, alpha: 0.78, speedMul: 1.02, freq: 2.5, phase: 5.3},
	{fx: 0.87, fy: 0.66, rad: 1.25, alpha: 0.86, speedMul: 1.14, freq: 1.9, phase: 1.9},
	{fx: 0.93, fy: 0.44, rad: 0.90, alpha: 0.64, speedMul: 0.80, freq: 2.8, phase: 4.2},
	{fx: 0.98, fy: 0.52, rad: 1.30, alpha: 0.88, speedMul: 1.36, freq: 2.2, phase: 2.6},
}

// effortSliderState retains continuous pointer-drag progress and smoothly
// integrated particle travel distance per slider instance so dragging feels
// fluid and switching Fast <-> Ultrafast accelerates smoothly without jumps.
type effortSliderState struct {
	rawVal       float64
	wasDragging  bool
	initialized  bool
	lastLevel    domain.EffortLevel
	lastCount    int
	particleDist float64
	lastAnimAt   time.Time
	speedRate    float64
}

// ultraHintState tracks the brief transient "Uses quota faster" notice shown in
// the Effort Card's subtitle slot right after entering Ultra, before flipping
// smoothly back to the active model switcher label.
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

func (s *desktop) effortSliderStateFor(key string, idx int, level domain.EffortLevel, count int) *effortSliderState {
	if s.effortSliders == nil {
		s.effortSliders = make(map[string]*effortSliderState, 8)
	}
	st := s.effortSliders[key]
	if st == nil {
		st = &effortSliderState{
			rawVal:       float64(idx),
			initialized:  true,
			lastLevel:    level,
			lastCount:    count,
			particleDist: 0.14,
		}
		s.effortSliders[key] = st
	}
	return st
}

func ultraAccentColor(dark bool) ui.Color {
	if dark {
		return ui.Hex("#A78BFA")
	}
	return ui.Hex("#7C4DFF")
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

// tactileEffortSlider renders a compact Codex-Desktop style interactive pill slider with:
//   - Continuous pixel-accurate pointer dragging with gentle magnetic detent pull
//   - SwiftUI-style spring glide & settle + press lift + drag velocity stretch
//   - Speed-driven streaming particles (Fast vs ~3.2x faster Ultrafast warp streaks)
//   - GPU-cache-optimal 3-layer separation:
//     1) sl.Draw: static track, fill, cosmic Oklab gradient & aura (ZERO AnimationFrame / stop churn)
//     2) PassThrough particle child: pure-SDF pt.Fill particles at capped 60fps (0 gradient stops,
//        0 shadows, 0 heap allocs -> 100% MyGo repaintParts partial-damage GPU fast path!)
//     3) sl.DrawOver: crisp elevated pure-white thumb knob & rim layered cleanly above particles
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
	if len(levels) < 2 {
		return
	}
	idx := effortIndex(levels, current)
	activeLevel := levels[idx]
	maxIdx := float64(len(levels) - 1)
	hasUltraStop := levels[len(levels)-1] == domain.EffortUltra
	normSpeed := domain.EffectiveServiceTier(speed, domain.TierStandard)

	st := s.effortSliderStateFor(key, idx, activeLevel, len(levels))
	// Sync external state changes (tick clicks, reset button, model switch) when not mid-drag.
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

	const (
		boxH   float32 = 36
		trackH float32 = 26
		thumbD float32 = 28
		padX   float32 = 15
	)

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
		posSpring = ui.SpringOptions{Duration: 300 * time.Millisecond, Bounce: 0.24, Precision: 0.0005}
	}
	animFrac := clampF32(sl.Spring("pos", targetFrac, posSpring), -0.02, 1.02)

	hoverTarget := float32(0)
	if !disabled && (sl.Hovered() || dragging) {
		hoverTarget = 1
	}
	pressTarget := float32(0)
	if dragging {
		pressTarget = 1
	}
	hoverAmt := clampF32(sl.Spring("hover", hoverTarget, ui.SpringOptions{Duration: 180 * time.Millisecond, Bounce: 0}), 0, 1)
	pressAmt := clampF32(sl.Spring("press", pressTarget, ui.SpringOptions{Duration: 200 * time.Millisecond, Bounce: 0.25}), 0, 1.25)

	vx, _ := sl.DragVelocity()
	stretchTarget := float32(0)
	if dragging {
		stretchTarget = clampF32(float32(math.Abs(float64(vx)))/2200.0, 0, 0.13)
	}
	stretchAmt := clampF32(sl.Spring("stretch", stretchTarget, ui.SpringOptions{Duration: 140 * time.Millisecond, Bounce: 0}), 0, 0.15)

	// Continuous cosmic Ultra morph
	ultraTarget := float32(0)
	if hasUltraStop {
		if dragging {
			rawRamp := float32((st.rawVal - (maxIdx - 0.72)) / 0.64)
			ultraTarget = clampF32(rawRamp, 0, 1)
		} else if activeLevel == domain.EffortUltra {
			ultraTarget = 1
		}
	}
	ultraBlend := clampF32(sl.Spring("ultra", ultraTarget, ui.SpringOptions{Duration: 320 * time.Millisecond, Bounce: 0, Precision: 0.002}), 0, 1)

	// Smooth speed tier blends (Standard -> Fast -> Ultrafast)
	fastTarget := float32(0)
	hyperTarget := float32(0)
	if normSpeed == domain.TierFast {
		fastTarget = 1
	} else if normSpeed == domain.TierUltrafast {
		fastTarget = 1
		hyperTarget = 1
	}
	fastBlend := clampF32(sl.Spring("fast", fastTarget, ui.SpringOptions{Duration: 260 * time.Millisecond, Bounce: 0, Precision: 0.002}), 0, 1)
	hyperBlend := clampF32(sl.Spring("hyper", hyperTarget, ui.SpringOptions{Duration: 260 * time.Millisecond, Bounce: 0, Precision: 0.002}), 0, 1)

	geometry := func(r ui.Rect) (cy, trackRad, minX, maxX, span, cx float32, trackR, fillR ui.Rect, ok bool) {
		if r.W <= thumbD+4 {
			return
		}
		cy = r.Y + r.H/2
		trackR = ui.Rect{X: r.X + 2, Y: cy - trackH/2, W: r.W - 4, H: trackH}
		trackRad = trackH / 2
		minX = trackR.X + trackRad
		maxX = trackR.X + trackR.W - trackRad
		span = max(float32(1), maxX-minX)
		cx = clampF32(minX+span*animFrac, minX-2, maxX+2)
		fillEnd := clampF32(cx+trackRad, trackR.X+trackH, trackR.X+trackR.W)
		fillR = ui.Rect{X: trackR.X, Y: trackR.Y, W: max(trackH, fillEnd-trackR.X), H: trackH}
		ok = true
		return
	}

	// LAYER 1 (Static/Cached in scene): Track recess, solid ink fill, stop dots, and cosmic gradient.
	// Never calls AnimationFrame so Oklab gradient stops and outer shadows never churn the GPU cache.
	sl.Draw(func(pt *ui.Painter, r ui.Rect) {
		cy, trackRad, minX, _, span, cx, trackR, fillR, ok := geometry(r)
		if !ok {
			return
		}

		// Subtle static ambient cosmic aura on Ultra
		if ultraBlend > 0.01 {
			auraAlpha := float32(0.34) * ultraBlend
			if p.Dark {
				auraAlpha = float32(0.46) * ultraBlend
			}
			pt.Shadow(trackR, trackRad, 0, 2, 13*ultraBlend, 1.0*ultraBlend, ui.RGBA(124, 77, 255, auraAlpha))
		}

		// Base recessed pill track
		trackBg := ui.Hex("#EAEAEF")
		if p.Dark {
			trackBg = ui.Hex("#252730")
		}
		pt.Fill(trackR, trackBg, trackRad)

		pt.Clip(trackR, trackRad, func() {
			// Normal solid ink fill
			inkAlpha := clampF32(1.0-ultraBlend*0.92, 0, 1)
			if inkAlpha > 0.01 {
				fillCol := ui.Hex("#0B0B0F")
				if p.Dark {
					// In dark mode, standard uses crisp bright ink; Fast/Ultrafast morphs to deep
					// obsidian-indigo so luminous streaming particles shine with high contrast.
					fillCol = ui.Hex("#ECECF2").Mix(ui.Hex("#14192C"), fastBlend)
				}
				pt.Fill(fillR, fillCol.Alpha(inkAlpha), trackRad)
				if p.Dark && fastBlend > 0.05 {
					pt.Stroke(fillR, ui.RGBA(130, 155, 240, 0.34*fastBlend*inkAlpha), trackRad, 1)
				}
			}

			// Discrete stop dots:
			// - Unfilled dots (right of thumb) stay crisp during Fast/Ultrafast (like Codex Desktop)
			// - Filled dots (left of thumb) fade cleanly as speed particles light up the filled bar
			unfilledLayerAlpha := clampF32(1.0-ultraBlend*1.35, 0, 1)
			filledLayerAlpha := unfilledLayerAlpha * clampF32(1.0-fastBlend*1.15, 0, 1)
			if unfilledLayerAlpha > 0.01 {
				filledDot := ui.Hex("#666670")
				unfilledDot := ui.Hex("#B8B8C4")
				if p.Dark {
					filledDot = ui.Hex("#888894")
					unfilledDot = ui.Hex("#545664")
				}
				for i := range levels {
					tx := minX + span*(float32(i)/float32(len(levels)-1))
					dist := float32(math.Abs(float64(tx - cx)))
					if dist < thumbD/2-2 {
						continue
					}
					isLeft := tx < cx
					dotAlpha := unfilledLayerAlpha
					dc := unfilledDot
					if isLeft {
						dotAlpha = filledLayerAlpha
						dc = filledDot
					}
					if dotAlpha <= 0.01 {
						continue
					}
					prox := clampF32(1.0-(dist-(thumbD/2-2))/24.0, 0, 1)
					dotR := float32(1.9) + 0.45*prox
					if prox > 0.05 && dragging {
						dc = dc.Mix(ui.Hex("#FFFFFF"), 0.25*prox)
					}
					pt.Fill(ui.Rect{X: tx - dotR, Y: cy - dotR, W: dotR * 2, H: dotR * 2}, dc.Alpha(dotAlpha), dotR)
				}
			}

			// Static 5-stop Oklab cosmic Ultra gradient (cached cleanly in Layer 1)
			if ultraBlend > 0.005 {
				cosmic := ui.LinearGradient{
					Angle: 90,
					Oklab: true,
					Stops: []ui.GradientStop{
						{Color: ui.Hex("#0A36A6").Alpha(ultraBlend), At: 0.00},
						{Color: ui.Hex("#3646E8").Alpha(ultraBlend), At: 0.28},
						{Color: ui.Hex("#8B46F8").Alpha(ultraBlend), At: 0.58},
						{Color: ui.Hex("#7856F9").Alpha(ultraBlend), At: 0.82},
						{Color: ui.Hex("#A17EFC").Alpha(ultraBlend), At: 1.00},
					},
				}
				pt.FillGradient(trackR, cosmic, trackRad)
			}
		})
	})

	// LAYER 2 (GPU-cache-friendly animated particle pass):
	// Mounted ONLY when Fast, Ultrafast, or Ultra is active. Uses ONLY pure-SDF pt.Fill
	// primitives (zero gradient stops, zero shadows, zero heap allocations) at capped 60fps
	// so MyGo stays in its repaintParts() Metal partial-damage fast path indefinitely.
	if ultraBlend > 0.005 || fastBlend > 0.005 {
		sl.Children(func() {
			ui.Box(c.Key(key+"-particles")).Absolute().Fill().PassThrough().Draw(func(pt *ui.Painter, r ui.Rect) {
				_, trackRad, _, _, _, cx, trackR, fillR, ok := geometry(r)
				if !ok {
					return
				}

				// Smoothly integrate particle travel distance so switching Fast <-> Ultrafast
				// accelerates/decelerates cleanly with zero teleportation.
				targetRate := 0.032 // serene Ultra drift on Standard
				switch normSpeed {
				case domain.TierFast:
					targetRate = 0.24 // crisp 1.5x streaming cruise
				case domain.TierUltrafast:
					targetRate = 0.78 // ~3.25x faster hyper-velocity warp stream
				}

				var phase float64
				if pt.Preferences().ReduceMotion {
					phase = 1.2
					st.speedRate = targetRate
				} else {
					now := pt.Now()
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

				// 2A. Fast / Ultrafast streaming luminous particles flowing right-to-left out from the thumb
				speedAlpha := fastBlend * clampF32(1.0-ultraBlend*0.95, 0, 1)
				if speedAlpha > 0.01 && fillR.W > trackH+2 {
					rightEdge := cx - 2
					pt.Clip(fillR, trackRad, func() {
						for _, sp := range speedParticleField {
							px := math.Mod(float64(sp.fx)-dist*sp.speedMul, 1.0)
							if px < 0 {
								px += 1.0
							}
							sx := trackR.X + trackR.W*float32(px)
							if sx < fillR.X-10 || sx > rightEdge+8 {
								continue
							}
							// Smooth emergence from behind the thumb and soft fade at left cap
							leftFade := clampF32((sx-fillR.X)/12.0, 0, 1)
							rightFade := clampF32((rightEdge-sx)/10.0, 0, 1)
							edgeFade := min(leftFade, rightFade)
							if edgeFade <= 0.01 {
								continue
							}
							// Subtle vertical bob on Fast; tightens into pure velocity streams on Ultrafast
							bobAmp := float32(0.035) * (1.0 - 0.72*hyperBlend)
							fy := clampF32(sp.fy+float32(math.Sin(phase*sp.freq+sp.phase))*bobAmp, 0.18, 0.82)
							sy := trackR.Y + trackR.H*fy
							twinkle := float32(0.76) + float32(0.24)*float32(math.Sin(phase*sp.freq+sp.phase))
							alpha := sp.alpha * twinkle * edgeFade * speedAlpha
							sr := sp.rad * (0.90 + 0.16*twinkle)

							if hyperBlend > 0.02 {
								// Ultrafast warp-streak tail trailing rightward behind leftward-moving particles
								trailLen := (2.6 + sr*4.4) * hyperBlend * float32(0.75+0.35*sp.speedMul)
								haloH := sr * 2.5
								haloW := trailLen + haloH
								pt.Fill(
									ui.Rect{X: sx - haloH*0.5, Y: sy - haloH/2, W: haloW, H: haloH},
									ui.RGBA(198, 214, 255, alpha*0.24),
									haloH/2,
								)
								innerLen := trailLen * 0.62
								innerH := sr * 1.35
								pt.Fill(
									ui.Rect{X: sx - sr*0.9, Y: sy - innerH/2, W: innerLen + sr*1.3, H: innerH},
									ui.RGBA(238, 244, 255, alpha*0.58),
									innerH/2,
								)
							} else {
								// Fast crisp glowing star halo (matches Codex Desktop speed dots)
								haloR := sr * 2.15
								pt.Fill(
									ui.Rect{X: sx - haloR, Y: sy - haloR, W: haloR * 2, H: haloR * 2},
									ui.RGBA(255, 255, 255, alpha*0.22),
									haloR,
								)
							}
							// Crisp bright leading particle core
							pt.Fill(
								ui.Rect{X: sx - sr, Y: sy - sr, W: sr * 2, H: sr * 2},
								ui.RGBA(255, 255, 255, alpha),
								sr,
							)
						}
					})
				}

				// 2B. Cosmic Ultra parallax starfield (flowing right-to-left) + pure-SDF 4-point sparkles
				if ultraBlend > 0.01 {
					pt.Clip(trackR, trackRad, func() {
						for _, cs := range ultraStarField {
							mul := 0.55 + float64(cs.driftX)*32.0
							px := math.Mod(float64(cs.fx)-dist*mul, 1.0)
							if px < 0 {
								px += 1.0
							}
							fy := clampF32(cs.fy+float32(math.Sin(phase*0.85+cs.phase))*0.055*(1.0-0.65*hyperBlend), 0.18, 0.82)
							twinkle := float32(0.68) + float32(0.32)*float32(math.Sin(phase*cs.freq+cs.phase))
							sx := trackR.X + trackR.W*float32(px)
							sy := trackR.Y + trackR.H*fy
							alpha := cs.alpha * twinkle * ultraBlend
							sr := cs.rad * 0.86 * (0.88 + 0.18*twinkle)

							if hyperBlend > 0.02 {
								trailLen := (2.2 + sr*4.0) * hyperBlend * float32(0.75+0.4*mul)
								th := max(float32(0.9), sr*1.25)
								pt.Fill(
									ui.Rect{X: sx - sr, Y: sy - th/2, W: trailLen + sr, H: th},
									ui.RGBA(232, 220, 255, alpha*0.42),
									th/2,
								)
							}
							if cs.sparkle {
								// Pure SDF layered glow + 4-point star glint (zero radial gradient churn!)
								glowR := sr * 2.5
								pt.Fill(
									ui.Rect{X: sx - glowR, Y: sy - glowR, W: glowR * 2, H: glowR * 2},
									ui.RGBA(235, 222, 255, 0.22*alpha),
									glowR,
								)
								arm := sr * 2.05
								thick := max(float32(0.8), sr*0.42)
								pt.Fill(ui.Rect{X: sx - arm, Y: sy - thick/2, W: arm * 2, H: thick}, ui.RGBA(255, 255, 255, 0.86*alpha), thick/2)
								pt.Fill(ui.Rect{X: sx - thick/2, Y: sy - arm, W: thick, H: arm * 2}, ui.RGBA(255, 255, 255, 0.86*alpha), thick/2)
							}
							pt.Fill(ui.Rect{X: sx - sr, Y: sy - sr, W: sr * 2, H: sr * 2}, ui.RGBA(255, 255, 255, alpha), sr)
						}
					})
				}
			})
		})
	}

	// LAYER 3 (Static/Cached above particles): Outer rim + tactile elevated pure-white thumb knob.
	sl.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		cy, trackRad, _, _, _, cx, trackR, _, ok := geometry(r)
		if !ok {
			return
		}

		trackBorder := ui.RGBA(0, 0, 0, 0.07)
		if p.Dark {
			trackBorder = ui.RGBA(255, 255, 255, 0.09)
		}
		if ultraBlend > 0.01 {
			pt.Stroke(trackR, ui.RGBA(205, 185, 255, 0.34*ultraBlend), trackRad, 1)
		}
		if ultraBlend < 0.99 {
			pt.Stroke(trackR, trackBorder.Alpha(1-ultraBlend), trackRad, 1)
		}

		// Tactile elevated pure-white circular thumb knob with spring lift & drag stretch
		baseScale := float32(1.0) + 0.03*hoverAmt + 0.08*pressAmt
		wKnob := thumbD * baseScale * (1.0 + stretchAmt)
		hKnob := thumbD * baseScale * (1.0 - stretchAmt*0.32)
		thumbR := ui.Rect{X: cx - wKnob/2, Y: cy - hKnob/2, W: wKnob, H: hKnob}
		thumbRad := min(wKnob, hKnob) / 2

		ringAmt := max(hoverAmt*0.35, pressAmt)
		if ringAmt > 0.01 {
			ringExpand := 2.2 * ringAmt
			ringR := ui.Rect{X: thumbR.X - ringExpand, Y: thumbR.Y - ringExpand, W: thumbR.W + ringExpand*2, H: thumbR.H + ringExpand*2}
			ringCol := ui.RGBA(0, 0, 0, 0.08*ringAmt)
			if p.Dark {
				ringCol = ui.RGBA(255, 255, 255, 0.14*ringAmt)
			}
			if ultraBlend > 0.05 {
				ringCol = ringCol.Mix(ui.RGBA(167, 139, 250, 0.34*ringAmt), ultraBlend)
			}
			pt.Fill(ringR, ringCol, thumbRad+ringExpand)
		}

		shadowY := 1.8 + 2.2*pressAmt
		shadowBlur := 6.0 + 6.5*pressAmt + 1.8*hoverAmt
		shadowCol := ui.RGBA(0, 0, 0, 0.16+0.10*pressAmt)
		if ultraBlend > 0.1 {
			shadowCol = shadowCol.Mix(ui.RGBA(76, 29, 149, 0.32+0.14*pressAmt), ultraBlend)
		}
		pt.Shadow(thumbR, thumbRad, 0, shadowY, shadowBlur, 0, shadowCol)
		pt.Fill(thumbR, ui.Hex("#FFFFFF"), thumbRad)

		rim := ui.RGBA(0, 0, 0, 0.10)
		if p.Dark {
			rim = ui.RGBA(0, 0, 0, 0.26)
		}
		if ultraBlend > 0.05 {
			rim = rim.Mix(ui.RGBA(139, 92, 246, 0.36), ultraBlend)
		}
		pt.Stroke(thumbR, rim, thumbRad, 1)
	})
}

func (s *desktop) prepareFullModelPicker(allowSwitchRT bool, runtimeID string) {
	s.modelSearch = ""
	s.modelSearchFocus = true
	s.modelPermMenuOpen = false
	if !allowSwitchRT {
		s.modelProviderTab = runtimeID
	} else if slices.Contains(domain.KnownRuntimes, runtimeID) {
		// Start focused on the active session's provider tab while keeping all
		// other agents and All/Favorites one click away on the left rail.
		s.modelProviderTab = runtimeID
	} else {
		s.modelProviderTab = ""
	}
	// Trigger live CLI model probe if any available runtime still has no models loaded.
	for _, rt := range domain.KnownRuntimes {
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
			s.tactileEffortSlider(c, p, key+"-slider", levels, activeLevel, domain.TierStandard, sliderDisabled, onChange)

			// Clickable step tick labels aligned along the track
			ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
				for i, lvl := range levels {
					stepLvl := lvl
					isCur := i == idx
					tick := ui.ButtonBase(c.Key(key+"-tick-"+string(stepLvl))).Label(s.effortLabel(stepLvl)).
						Padding(2, 4).Radius(5).Disabled(sliderDisabled).Transition(uiButtonTransition)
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
		Background(p.Surface).Border(1, p.BorderSubtle).Transition(uiButtonTransition)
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

			ui.Scroll(c.Key(key+"-scroll")).MaxHeight(300).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for gi, rtID := range domain.KnownRuntimes {
						rt := rtID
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
										Transition(uiButtonTransition)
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
								Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
		Disabled(disabled).Transition(uiButtonTransition)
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

// speedTierBadge renders a compact read-only badge for Fast / Ultrafast in headers or timeline stats.
func (s *desktop) speedTierBadge(c *ui.Context, p palette, tier domain.ServiceTier) {
	eff := domain.EffectiveServiceTier(tier, domain.TierStandard)
	if eff == domain.TierStandard {
		return
	}
	bg, border, fg, ic := speedTierColors(p, eff)
	ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
		Background(bg).Border(1, border).Children(func() {
		ui.Icon(c, ic).FontSize(11).TextColor(fg).Shrink(0)
		ui.Text(c, s.speedTierLabel(eff)).FontSize(10.5).FontWeight(640).TextColor(fg).SingleLine()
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
		Disabled(disabled).Background(bg).Border(1, border).Transition(uiButtonTransition)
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
					Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
	Key            string
	AllowSwitchRT  bool
	RuntimeID      string
	Model          string
	FallbackModel  string
	Effort         domain.EffortLevel
	SpeedTier      domain.ServiceTier
	PermissionMode domain.PermissionMode
	Disabled       bool
	QuickOpen      *bool
	FullOpen       *bool
	StartFull      bool
	OnSelectModel  func(rt, model string)
	OnSelectEffort func(domain.EffortLevel)
	OnSelectSpeed  func(domain.ServiceTier)
	OnSelectMode   func(domain.PermissionMode)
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
				Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
		Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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

// composerModelPopover renders the fused Codex-style single capsule trigger
// ([Logo] Model Effort ⌄) that opens a compact tactile effort-slider card first
// (with speed toggle, hoverable Model › switcher, and reset button) and seamlessly
// expands in-place into the 3-pane Model + Thinking Level + Speed + Permission picker.
func (s *desktop) composerModelPopover(c *ui.Context, p palette, opts composerPickerOpts) {
	effModelID := s.effectiveModelID(opts.RuntimeID, opts.Model, opts.FallbackModel)
	shownModel := displayModelName(s, opts.RuntimeID, opts.Model, opts.FallbackModel)
	levels := s.pickerEffortsForModel(opts.RuntimeID, effModelID)
	effActive := s.resolvedEffort(opts.RuntimeID, effModelID, opts.Effort)
	defEff := s.defaultEffortForModel(opts.RuntimeID, effModelID)
	speedSpecs := s.serviceTiersForModel(opts.RuntimeID, effModelID)
	effSpeed := s.resolvedServiceTier(opts.RuntimeID, effModelID, opts.SpeedTier)
	isUltra := effActive == domain.EffortUltra
	hasEffort := len(levels) > 0 && effActive != domain.EffortDefault
	canQuick := len(levels) >= 2 && opts.QuickOpen != nil

	if opts.FullOpen != nil && *opts.FullOpen && opts.QuickOpen != nil && *opts.QuickOpen {
		*opts.QuickOpen = false
	}
	if opts.QuickOpen != nil && *opts.QuickOpen && !canQuick {
		*opts.QuickOpen = false
		if opts.FullOpen != nil {
			*opts.FullOpen = true
		}
	}

	isQuick := opts.QuickOpen != nil && *opts.QuickOpen
	isFull := opts.FullOpen != nil && *opts.FullOpen
	popOpen := isQuick || isFull

	closeAll := func() {
		s.quickSpeedMenuOpen = false
		if opts.QuickOpen != nil {
			*opts.QuickOpen = false
		}
		if opts.FullOpen != nil {
			*opts.FullOpen = false
		}
	}

	triggerLabel := shownModel
	if hasEffort {
		triggerLabel = shownModel + " " + s.effortLabel(effActive)
	}

	btn := ui.ButtonBase(c.Key(opts.Key)).Label(triggerLabel).
		Height(28).Padding(0, 9, 0, 9).Gap(5).Radius(999).AlignItems(ui.Center).
		Shrink(1).MinWidth(0).Disabled(opts.Disabled).Transition(uiButtonTransition)
	if opts.Disabled {
		btn.Opacity(0.5).Cursor(ui.CursorNotAllowed).Background(p.SurfaceHover.Alpha(0.5)).Border(1, ui.Transparent)
	} else {
		btn.Cursor(ui.CursorPointer)
		if popOpen {
			bCol := p.Border
			if p.Dark {
				bCol = p.BorderStrong
			}
			if isUltra {
				bCol = ultraAccentColor(p.Dark).Alpha(0.38)
			}
			btn.Background(p.SurfaceHover).Border(1, bCol)
		} else if btn.Hovered() {
			btn.Background(p.SurfaceHover).Border(1, p.BorderSubtle)
		} else if p.Dark {
			btn.Background(p.SurfaceHover.Alpha(0.72)).Border(1, p.BorderSubtle.Alpha(0.65))
		} else {
			btn.Background(p.SurfaceHover.Alpha(0.62)).Border(1, ui.Transparent)
		}
	}

	chevTarget := float32(0)
	if popOpen {
		chevTarget = 180
	}
	chevRot := btn.Spring("chev-rot", chevTarget, ui.SpringOptions{Duration: 200 * time.Millisecond, Bounce: 0.1})

	btn.Children(func() {
		modelLogo(c, opts.RuntimeID, effModelID, 14)
		ui.Text(c, shownModel).FontSize(12).FontWeight(550).TextColor(p.Text).
			SingleLine().Ellipsis("…").MinWidth(0)

		if (len(speedSpecs) > 1 && effSpeed != domain.TierStandard) || hasEffort {
			ui.Row(c).Gap(3.5).AlignItems(ui.Center).Shrink(0).Children(func() {
				if len(speedSpecs) > 1 && effSpeed != domain.TierStandard {
					_, _, spdFg, spdIc := speedTierColors(p, effSpeed)
					ui.Icon(c, spdIc).FontSize(11.5).TextColor(spdFg).Shrink(0)
				}
				if hasEffort {
					effCol := p.TextMuted
					effWeight := 460
					if isUltra {
						effCol = ultraAccentColor(p.Dark)
						effWeight = 600
					}
					ui.Text(c, s.effortLabel(effActive)).FontSize(12).FontWeight(effWeight).
						TextColor(effCol).SingleLine()
				}
			})
		}

		chev := ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
		if chevRot != 0 {
			chev.Rotate(chevRot)
		}
	})

	if opts.Disabled {
		closeAll()
		return
	}
	if btn.Clicked() {
		s.quickSpeedMenuOpen = false
		if popOpen {
			closeAll()
		} else if !opts.StartFull && canQuick {
			*opts.QuickOpen = true
			if opts.FullOpen != nil {
				*opts.FullOpen = false
			}
		} else {
			if opts.QuickOpen != nil {
				*opts.QuickOpen = false
			}
			if opts.FullOpen != nil {
				*opts.FullOpen = true
			}
			s.prepareFullModelPicker(opts.AllowSwitchRT, opts.RuntimeID)
		}
	}

	showFull := (opts.FullOpen != nil && *opts.FullOpen) || !canQuick
	activeOpen := opts.FullOpen
	if !showFull && opts.QuickOpen != nil {
		activeOpen = opts.QuickOpen
	}
	if activeOpen == nil {
		return
	}
	if !*activeOpen {
		if s.quickSpeedMenuOpen {
			s.quickSpeedMenuOpen = false
		}
		if st := s.ultraHints[opts.Key]; st != nil {
			st.initialized = false
			st.until = time.Time{}
		}
	}

	ui.PopoverBase(c.Key(opts.Key+"-pop"), btn, activeOpen, func(panel ui.Element) {
		panel.AttachTo(btn, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 8, 0).AttachedOrigin()
		panel.TextColor(p.Text)

		// Single unified morphing shell: smoothly springs between:
		//   morph = 0 -> Compact Effort + Speed Slider Card (258 x 100, constant height even on Ultra)
		//   morph = 1 -> Compact 2-Pane Model Picker (328 x 312, NO duplicate right effort pane!)
		const (
			effortW float32 = 258
			effortH float32 = 100
			modelW  float32 = 328
			modelH  float32 = 312
			railW   float32 = 44
			hdrH    float32 = 36
			footerH float32 = 34
		)

		// Track transient Ultra quota notice in the center subtitle slot (~2s then return to model name)
		now := c.Now()
		uh := s.ultraHintStateFor(opts.Key)
		if !uh.initialized {
			uh.initialized = true
			uh.wasUltra = isUltra
			uh.until = time.Time{}
		} else if isUltra && !uh.wasUltra {
			uh.wasUltra = true
			uh.until = now.Add(2000 * time.Millisecond)
		} else if !isUltra && uh.wasUltra {
			uh.wasUltra = false
			uh.until = time.Time{}
		}

		morphTarget := float32(0)
		if showFull {
			morphTarget = 1
		}
		morph := clampF32(panel.Spring("morph", morphTarget, ui.SpringOptions{
			Duration:  270 * time.Millisecond,
			Bounce:    0.12,
			Precision: 0.002,
		}), 0, 1)

		curW := effortW + (modelW-effortW)*morph
		curH := effortH + (modelH-effortH)*morph
		curRad := float32(18) - 2*morph

		spdTarget := float32(0)
		if !showFull && s.quickSpeedMenuOpen && len(speedSpecs) > 1 && opts.OnSelectSpeed != nil {
			spdTarget = 1
		}
		spdAnim := clampF32(panel.Spring("spd-menu", spdTarget, ui.SpringOptions{
			Duration:  190 * time.Millisecond,
			Bounce:    0.10,
			Precision: 0.005,
		}), 0, 1)

		goToModels := func() {
			s.quickSpeedMenuOpen = false
			uh.until = time.Time{}
			if opts.QuickOpen != nil {
				*opts.QuickOpen = false
			}
			if opts.FullOpen != nil {
				*opts.FullOpen = true
			}
			s.prepareFullModelPicker(opts.AllowSwitchRT, opts.RuntimeID)
		}
		goToEffort := func() {
			s.modelPermMenuOpen = false
			s.quickSpeedMenuOpen = false
			if opts.FullOpen != nil {
				*opts.FullOpen = false
			}
			if opts.QuickOpen != nil {
				*opts.QuickOpen = true
			}
		}
		afterSelectModel := func(rt, modelID string) {
			nextLevels := s.pickerEffortsForModel(rt, modelID)
			if len(nextLevels) >= 2 && opts.QuickOpen != nil {
				goToEffort()
			} else {
				closeAll()
			}
		}

		// Render Effort + Speed Quick View content
		renderEffortView := func() {
			ui.Column(c).FillWidth().Padding(10, 12, 9, 12).Gap(5).Children(func() {
				// Top row: [Speed ⚡] | [Effort + Model › hover card] | [Reset ↻]
				ui.Row(c).FillWidth().Height(38).AlignItems(ui.Start).Gap(4).Children(func() {
					// Left: Speed tier menu trigger (only when this model supports >1 speed tier)
					if len(speedSpecs) > 1 && opts.OnSelectSpeed != nil {
						spBg, spBorder, spFg, spIc := speedTierColors(p, effSpeed)
						iconSVG := lucide.Zap()
						if effSpeed == domain.TierUltrafast {
							iconSVG = spIc
						}
						icCol := p.IconMuted
						if effSpeed != domain.TierStandard {
							icCol = spFg
						}
						spdBtn := ui.ButtonBase(c.Key(opts.Key+"-quick-spd")).Label(s.tr("Speed tier")).
							Size(26, 26).Radius(8).Center().Shrink(0).Margin(3, 0, 0, 0).
							Cursor(ui.CursorPointer).Transition(uiButtonTransition)
						if s.quickSpeedMenuOpen {
							if effSpeed != domain.TierStandard {
								spdBtn.Background(spBg).Border(1, spBorder)
							} else {
								spdBtn.Background(p.SurfaceHover).Border(1, p.BorderSubtle)
							}
						} else if effSpeed != domain.TierStandard {
							spdBtn.Background(spBg).Border(1, spBorder)
						} else if spdBtn.Hovered() {
							spdBtn.Background(p.SurfaceHover).Border(1, ui.Transparent)
						} else {
							spdBtn.Border(1, ui.Transparent)
						}
						spdBtn.Children(func() {
							ui.Icon(c, iconSVG).FontSize(14).TextColor(icCol)
						}).OnClick(func() {
							s.quickSpeedMenuOpen = !s.quickSpeedMenuOpen
						})
						if !s.quickSpeedMenuOpen {
							curLabel := s.tr("Speed tier")
							for _, sp := range speedSpecs {
								if sp.tier == effSpeed {
									curLabel = sp.label + " · " + s.speedMenuSubtitle(sp)
									break
								}
							}
							overlay.Tooltip(c, spdBtn, curLabel, overlay.TooltipProps{})
						}
					} else {
						ui.Box(c).Size(26, 26).Shrink(0)
					}

					// Center: Unified clickable hover-card wrapping Effort title + Model › switcher
					titleColTarget := p.Text
					if isUltra {
						titleColTarget = ultraAccentColor(p.Dark)
					}
					titleCol := panel.AnimateColor("quick-eff-title-col", titleColTarget, ui.Animation{
						Duration:  220 * time.Millisecond,
						Oklab:     true,
						NonMotion: true,
					})
					ui.Column(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Children(func() {
						mBtn := ui.ButtonBase(c.Key(opts.Key+"-open-models")).Label(s.tr("Select model") + ": " + shownModel).
							Padding(3, 8, 4, 8).MinWidth(136).Radius(10).AlignItems(ui.Center).Justify(ui.Center).
							Background(p.SurfaceHover.Alpha(0)).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
						if mBtn.Pressed() {
							mBtn.Background(p.SurfacePressed)
						} else if mBtn.Hovered() {
							mBtn.Background(p.SurfaceHover)
							if !uh.until.IsZero() {
								uh.until = time.Time{}
							}
						}
						subCol := p.TextMuted
						chevCol := p.TextSubtle
						if mBtn.Hovered() {
							subCol = p.Text
							chevCol = p.TextMuted
						}

						showUltraHint := !showFull && isUltra && !uh.until.IsZero() && now.Before(uh.until)
						if showUltraHint {
							if rem := uh.until.Sub(now); rem > 0 {
								c.After(rem)
							}
						}
						hintTarget := float32(0)
						if showUltraHint {
							hintTarget = 1
						}
						hintMix := clampF32(panel.Spring("ultra-hint-mix", hintTarget, ui.SpringOptions{
							Duration:  220 * time.Millisecond,
							Bounce:    0.08,
							Precision: 0.005,
						}), 0, 1)

						renderModelSub := func() {
							ui.Row(c).Gap(2.5).AlignItems(ui.Center).Justify(ui.Center).Children(func() {
								ui.Text(c, shownModel).FontSize(11.5).FontWeight(460).
									TextColor(subCol).SingleLine().Ellipsis("…").MaxWidth(122)
								ui.Icon(c, lucide.ChevronRight()).FontSize(11).TextColor(chevCol).Shrink(0)
							})
						}
						renderUltraHintSub := func() {
							ui.Text(c, s.tr("Uses quota faster")).FontSize(11).FontWeight(540).
								TextColor(ultraAccentColor(p.Dark).Alpha(0.92)).SingleLine()
						}

						mBtn.Children(func() {
							ui.Column(c).Gap(1).AlignItems(ui.Center).Children(func() {
								ui.Text(c, s.effortLabel(effActive)).FontSize(15).FontWeight(650).
									TextColor(titleCol).SingleLine()
								ui.Box(c).Width(136).Height(16).Center().Clip().Children(func() {
									switch {
									case hintMix <= 0.01 && hintTarget == 0:
										renderModelSub()
									case hintMix >= 0.99 && hintTarget == 1:
										renderUltraHintSub()
									default:
										modOp := clampF32(1.0-hintMix*1.7, 0, 1)
										if modOp > 0.01 {
											ui.Box(c).Absolute().Fill().Center().
												Opacity(modOp).Translate(0, -6*hintMix).Children(renderModelSub)
										}
										hintOp := clampF32((hintMix-0.25)/0.75, 0, 1)
										if hintOp > 0.01 {
											ui.Box(c).Absolute().Fill().Center().
												Opacity(hintOp).Translate(0, 6*(1-hintMix)).Children(renderUltraHintSub)
										}
									}
								})
							})
						}).OnClick(goToModels)
					})

					// Right: Reset to model default thinking level
					atDefault := defEff == domain.EffortDefault || effActive == defEff
					rstBtn := ui.ButtonBase(c.Key(opts.Key+"-quick-reset")).Label(s.tr("Reset thinking level")).
						Size(26, 26).Radius(8).Center().Shrink(0).Margin(3, 0, 0, 0).
						Disabled(atDefault).Transition(uiButtonTransition)
					if atDefault {
						rstBtn.Opacity(0.36)
					} else {
						rstBtn.Cursor(ui.CursorPointer)
						if rstBtn.Hovered() {
							rstBtn.Background(p.SurfaceHover)
						}
					}
					rstBtn.Children(func() {
						ui.Icon(c, lucide.RotateCcw()).FontSize(13.5).TextColor(p.IconMuted)
					}).OnClick(func() {
						if opts.OnSelectEffort != nil {
							opts.OnSelectEffort(domain.EffortDefault)
						}
					})
					overlay.Tooltip(c, rstBtn, s.tr("Reset thinking level"), overlay.TooltipProps{})
				})

				// Compact GPU-cached tactile speed/cosmic particle slider
				s.tactileEffortSlider(c, p, opts.Key+"-quick-tactile", levels, effActive, effSpeed, false, func(next domain.EffortLevel) {
					if opts.OnSelectEffort != nil {
						opts.OnSelectEffort(next)
					}
				})
			})
		}

		// Render Focused 2-Pane Model Picker View (Agent Rail + Search & Grouped Model List, NO duplicate effort pane!)
		renderModelListView := func() {
			type modelCandidate struct {
				rt   string
				info domain.ModelInfo
			}

			var runtimesToList []string
			if !opts.AllowSwitchRT {
				runtimesToList = []string{opts.RuntimeID}
			} else if s.modelProviderTab != "" {
				runtimesToList = []string{s.modelProviderTab}
			} else {
				runtimesToList = domain.KnownRuntimes
			}

			query := strings.ToLower(strings.TrimSpace(s.modelSearch))
			activeModel := strings.TrimSpace(opts.Model)
			var candidates []modelCandidate
			var unavailableRTs []string
			exactMatch := false
			anyLoading := false

			for _, rt := range runtimesToList {
				if opts.AllowSwitchRT && !s.probes[rt].Available {
					if s.isProbingRuntime(rt) {
						anyLoading = true
					} else {
						unavailableRTs = append(unavailableRTs, rt)
					}
					continue
				}
				models := append([]domain.ModelInfo(nil), s.runtimeModels(rt)...)
				if len(models) == 0 && s.isProbingRuntime(rt) {
					anyLoading = true
				}
				if rt == opts.RuntimeID && activeModel != "" && !s.hasLiveModel(rt, activeModel) {
					models = append([]domain.ModelInfo{{ID: activeModel, Name: activeModel}}, models...)
				}
				for _, m := range models {
					if query != "" &&
						!strings.Contains(strings.ToLower(m.Name), query) &&
						!strings.Contains(strings.ToLower(m.ID), query) &&
						!strings.Contains(strings.ToLower(m.ResolvedID), query) &&
						!strings.Contains(strings.ToLower(runtimeName(rt)), query) &&
						!strings.Contains(strings.ToLower(rt), query) {
						continue
					}
					if query != "" && m.MatchesID(s.modelSearch) {
						exactMatch = true
					}
					candidates = append(candidates, modelCandidate{rt: rt, info: m})
				}
			}

			var favCandidates, regularCandidates []modelCandidate
			for _, cand := range candidates {
				if s.isFavoriteModel(cand.rt, cand.info.ID) {
					favCandidates = append(favCandidates, cand)
				} else {
					regularCandidates = append(regularCandidates, cand)
				}
			}
			orderedCandidates := make([]modelCandidate, 0, len(candidates))
			orderedCandidates = append(orderedCandidates, favCandidates...)
			orderedCandidates = append(orderedCandidates, regularCandidates...)

			railBg := p.Sidebar
			if p.Dark {
				railBg = p.Canvas
			}

			ui.Column(c).Fill().Children(func() {
				// Top aligned header across both panes: [‹ Back] | [🔍 Search models…  count]
				ui.Row(c).FillWidth().Height(hdrH).AlignItems(ui.Center).Shrink(0).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					// Top-left cell (44px): Back button to morph smoothly back to Effort Card
					ui.Row(c).Width(railW).FillHeight().Center().Shrink(0).
						Background(railBg).BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
						if canQuick {
							bk := ui.ButtonBase(c.Key(opts.Key+"-back-effort")).Label(s.tr("Back")).
								Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(uiButtonTransition)
							if bk.Hovered() {
								bk.Background(p.SurfaceHover)
							}
							bk.Children(func() {
								ui.Icon(c, lucide.ChevronLeft()).FontSize(14.5).TextColor(p.TextMuted)
							}).OnClick(goToEffort)
							overlay.Tooltip(c, bk, s.tr("Thinking level"), overlay.TooltipProps{})
						} else {
							modelLogo(c, opts.RuntimeID, effModelID, 15)
						}
					})

					// Search input bar
					searchWrap := ui.Row(c).Grow(1).MinWidth(0).FillHeight().Padding(0, 10).Gap(6).AlignItems(ui.Center)
					searchWrap.Children(func() {
						sIconCol := p.IconMuted
						if searchWrap.FocusWithin() || s.modelSearch != "" {
							sIconCol = p.Accent
						}
						ui.Icon(c, lucide.Search()).FontSize(13).TextColor(sIconCol).Shrink(0)
						in := ui.TextInputBase(c.Key(opts.Key+"-search"), &s.modelSearch).
							Placeholder(s.tr("Search models…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Search models…")).Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false)
						if s.modelSearchFocus && showFull {
							s.modelSearchFocus = false
							in.Focus()
						}
						in.OnTextKey(func(tk ui.TextKey) bool {
							switch tk.Key {
							case ui.KeyEscape:
								closeAll()
								return true
							case ui.KeyEnter:
								raw := strings.TrimSpace(tk.Text())
								if len(orderedCandidates) > 0 && (raw == "" || exactMatch) {
									chosen := orderedCandidates[0]
									if opts.OnSelectModel != nil {
										opts.OnSelectModel(chosen.rt, chosen.info.ID)
									}
									afterSelectModel(chosen.rt, chosen.info.ID)
									return true
								}
								if raw != "" {
									targetRT := opts.RuntimeID
									if opts.AllowSwitchRT && s.modelProviderTab != "" {
										targetRT = s.modelProviderTab
									}
									if opts.OnSelectModel != nil {
										opts.OnSelectModel(targetRT, raw)
									}
									s.modelSearch = ""
									afterSelectModel(targetRT, raw)
									return true
								}
							}
							if tk.Mods == ui.Cmd && tk.Key >= ui.Key1 && tk.Key <= ui.Key9 {
								idx := int(tk.Key - ui.Key1)
								if idx >= 0 && idx < len(orderedCandidates) {
									chosen := orderedCandidates[idx]
									if opts.OnSelectModel != nil {
										opts.OnSelectModel(chosen.rt, chosen.info.ID)
									}
									afterSelectModel(chosen.rt, chosen.info.ID)
									return true
								}
							}
							return false
						})
						if s.modelSearch != "" {
							clr := ui.ButtonBase(c.Key(opts.Key+"-search-clr")).Label(s.tr("Clear search")).
								Size(17, 17).Radius(9).Center().Shrink(0).Cursor(ui.CursorPointer)
							if clr.Hovered() {
								clr.Background(p.SurfaceHover)
							}
							clr.Children(func() { ui.Icon(c, lucide.X()).FontSize(11).TextColor(p.TextMuted) }).
								OnClick(func() { s.modelSearch = ""; s.modelSearchFocus = true })
						} else if len(orderedCandidates) > 0 {
							ui.Text(c, fmt.Sprint(len(orderedCandidates))).Font("monospace").FontFeatures("tnum").
								FontSize(10.5).TextColor(p.TextSubtle).Padding(1, 5).Radius(999).
								Background(p.Surface).SingleLine().Shrink(0)
						}
					})
				})

				// Main 2-pane body: [Provider Rail] | [Scrollable Grouped Model List]
				ui.Row(c).FillWidth().Grow(1).MinHeight(0).AlignItems(ui.Stretch).Children(func() {
					// Pane 1: Soft-tinted Left Provider Rail with spring-sliding active indicator
					railCol := ui.Column(c.Key(opts.Key+"-rail")).Width(railW).Shrink(0).FillHeight().
						Padding(6, 0).Gap(3).AlignItems(ui.Center).
						Background(railBg).BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle)

					activeRailIdx := 0
					if opts.AllowSwitchRT {
						for i, rtID := range domain.KnownRuntimes {
							if s.modelProviderTab == rtID {
								activeRailIdx = i + 1
								break
							}
						}
					}
					targetRailY := float32(6 + 8)
					if opts.AllowSwitchRT && activeRailIdx > 0 {
						targetRailY = float32(6+32+3+7+3+(activeRailIdx-1)*35) + 8
					}
					animRailY := railCol.Spring("rail-y", targetRailY, ui.SpringOptions{
						Duration: 220 * time.Millisecond,
						Bounce:   0.16,
					})

					railCol.Children(func() {
						if len(domain.KnownRuntimes) <= 5 || !opts.AllowSwitchRT {
							ui.Box(c).Absolute().Right(1).Top(animRailY).Width(2.5).Height(16).Radius(2).Background(p.Accent)
						}

						railBtn := func(keyID, label, tip string, active, enabled, showDot bool, renderIcon func()) {
							item := ui.Row(c).FillWidth().Height(32).AlignItems(ui.Center).Justify(ui.Center)
							item.Children(func() {
								b := ui.ButtonBase(c.Key(opts.Key+"-rail-"+keyID)).Label(label).
									Size(30, 30).Radius(8).Center().Disabled(!enabled).Transition(uiButtonTransition)
								if !enabled {
									b.Opacity(0.35).Cursor(ui.CursorNotAllowed)
								} else {
									b.Cursor(ui.CursorPointer)
									if active {
										b.Background(p.SurfaceRaised).Border(1, p.Border)
									} else if b.Hovered() {
										b.Background(p.SurfaceHover)
									}
								}
								b.Children(func() {
									renderIcon()
									if showDot {
										ui.Box(c).Absolute().Top(3).Right(3).Size(5, 5).Radius(3).
											Background(p.Warning).Border(1, railBg)
									}
								}).OnClick(func() {
									s.modelProviderTab = keyID
								})
								if tip != "" {
									overlay.Tooltip(c, b, tip, overlay.TooltipProps{})
								}
							})
						}

						if opts.AllowSwitchRT {
							railBtn("", s.tr("All models"), s.tr("Favorites & all models"), s.modelProviderTab == "", true, false, func() {
								col := p.IconMuted
								if s.modelProviderTab == "" {
									col = ui.Hex("#F59E0B")
								}
								ui.Icon(c, lucide.Star()).FontSize(15).TextColor(col)
							})
							ui.Box(c).Width(20).Height(1).Background(p.BorderSubtle).Margin(3, 0)
							renderProviders := func() {
								for _, rtID := range domain.KnownRuntimes {
									rt := rtID
									active := s.modelProviderTab == rt
									n := len(s.runtimeModels(rt))
									tip := runtimeName(rt)
									if n > 0 {
										tip = fmt.Sprintf("%s · %d", runtimeName(rt), n)
									}
									unavailable := !s.probes[rt].Available && !s.isProbingRuntime(rt)
									railBtn(rt, runtimeName(rt), tip, active, true, unavailable, func() {
										runtimeLogo(c, rt, 16)
									})
								}
							}
							if len(domain.KnownRuntimes) > 5 {
								ui.Scroll(c.Key(opts.Key+"-rail-scroll")).Grow(1).MinHeight(0).FillWidth().Children(func() {
									ui.Column(c).FillWidth().Gap(3).AlignItems(ui.Center).Children(renderProviders)
								})
							} else {
								renderProviders()
							}
						} else {
							railBtn(opts.RuntimeID, runtimeName(opts.RuntimeID), runtimeName(opts.RuntimeID), true, true, false, func() {
								runtimeLogo(c, opts.RuntimeID, 16)
							})
						}
					})

					// Pane 2: Focused Model List (clicking a model selects it & morphs straight to Thinking Level!)
					ui.Scroll(c.Key(opts.Key+"-models-scroll")).Grow(1).MinWidth(0).FillHeight().Children(func() {
						ui.Column(c).FillWidth().Padding(5, 11, 6, 6).Gap(1.5).Children(func() {
							renderModelRow := func(rowIdx int, item modelCandidate, keyPrefix string) {
								selected := item.rt == opts.RuntimeID &&
									(item.info.MatchesID(activeModel) ||
										(activeModel == "" && item.info.MatchesID(opts.FallbackModel)) ||
										(activeModel == "" && opts.FallbackModel == "" && item.info.IsDefault))
								fav := s.isFavoriteModel(item.rt, item.info.ID)
								starClicked := false

								row := ui.ButtonBase(c.Key(fmt.Sprintf("%s-%s-%s-%s", opts.Key, keyPrefix, item.rt, item.info.ID))).
									Label(item.info.Name).FillWidth().Height(29).Padding(0, 7, 0, 8).Gap(6).Radius(7).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
								if selected {
									row.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24))
								} else if row.Hovered() {
									row.Background(p.SurfaceHover).Border(1, ui.Transparent)
								} else {
									row.Border(1, ui.Transparent)
								}
								row.Children(func() {
									modelLogo(c, item.rt, item.info.ID, 14.5)
									weight := 490
									if selected {
										weight = 620
									}
									ui.Text(c, item.info.Name).FontSize(12).FontWeight(weight).TextColor(p.Text).
										SingleLine().Ellipsis("…").MinWidth(0)
									if item.info.IsDefault {
										ui.Text(c, s.tr("Effort default")).FontSize(9).FontWeight(540).TextColor(p.TextSubtle).
											Padding(1, 4).Radius(4).Background(p.Surface).Border(1, p.BorderSubtle).SingleLine().Shrink(0)
									}
									ui.Spacer(c)

									ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
										if fav || row.Hovered() {
											starTip := s.tr("Add to favorites")
											if fav {
												starTip = s.tr("Remove from favorites")
											}
											stBtn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-star-%s-%s-%s", opts.Key, keyPrefix, item.rt, item.info.ID))).
												Label(starTip + ": " + item.info.Name).
												Size(18, 18).Radius(5).Center().Cursor(ui.CursorPointer)
											if stBtn.Hovered() {
												stBtn.Background(p.SurfaceHover)
											}
											stCol := p.IconMuted
											if fav {
												stCol = ui.Hex("#F59E0B")
											}
											stBtn.Children(func() {
												ui.Icon(c, lucide.Star()).FontSize(11).TextColor(stCol)
											})
											overlay.Tooltip(c, stBtn, starTip, overlay.TooltipProps{})
											if stBtn.Clicked() {
												starClicked = true
												s.toggleFavoriteModel(item.rt, item.info.ID)
											}
										}
										if rowIdx < 9 {
											ui.Text(c, shortcut(fmt.Sprint(rowIdx+1))).Font("monospace").FontFeatures("tnum").
												FontSize(10.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine()
										}
										if selected {
											ui.Icon(c, lucide.Check()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
										}
									})
								})
								if row.Clicked() && !starClicked {
									if opts.OnSelectModel != nil {
										opts.OnSelectModel(item.rt, item.info.ID)
									}
									afterSelectModel(item.rt, item.info.ID)
								}
							}

							rowIdx := 0
							if len(favCandidates) > 0 {
								ui.Row(c).FillWidth().Padding(3, 7, 2, 7).Gap(4).AlignItems(ui.Center).Children(func() {
									ui.Icon(c, lucide.Star()).FontSize(10.5).TextColor(ui.Hex("#F59E0B")).Shrink(0)
									ui.Text(c, s.tr("Favorites")).FontSize(10.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine()
								})
								for _, item := range favCandidates {
									renderModelRow(rowIdx, item, "fav")
									rowIdx++
								}
								if len(regularCandidates) > 0 {
									ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(3, 5)
								}
							}

							multiProvider := opts.AllowSwitchRT && s.modelProviderTab == "" && len(runtimesToList) > 1
							lastRT := ""
							for _, item := range regularCandidates {
								if multiProvider && item.rt != lastRT {
									if lastRT != "" {
										ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(4, 5, 2, 5)
									}
									ui.Row(c).FillWidth().Padding(3, 7, 2, 7).Gap(5).AlignItems(ui.Center).Children(func() {
										runtimeLogo(c, item.rt, 11.5)
										ui.Text(c, runtimeName(item.rt)).FontSize(10.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine()
									})
									lastRT = item.rt
								}
								renderModelRow(rowIdx, item, "m")
								rowIdx++
							}

							if len(orderedCandidates) > 0 && anyLoading && query == "" {
								ui.Row(c).FillWidth().Padding(5, 8).Gap(6).AlignItems(ui.Center).Children(func() {
									spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(11.5).TextColor(p.Accent).Shrink(0)
									spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
									ui.Text(c, s.tr("Loading models…")).FontSize(11).TextColor(p.TextSubtle)
								})
							}

							if raw := strings.TrimSpace(s.modelSearch); raw != "" && !exactMatch {
								targetRT := opts.RuntimeID
								if opts.AllowSwitchRT && s.modelProviderTab != "" {
									targetRT = s.modelProviderTab
								}
								customRow := ui.ButtonBase(c.Key(opts.Key+"-use-custom")).Label(raw).
									FillWidth().Height(29).Padding(0, 8).Gap(6).Radius(7).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
									Background(p.AccentSurface).Transition(uiButtonTransition)
								customRow.Children(func() {
									ui.Icon(c, lucide.Plus()).FontSize(13).TextColor(p.Accent).Shrink(0)
									ui.Text(c, s.tr("Use custom model")+": "+raw).FontSize(12).FontWeight(560).TextColor(p.Accent).
										SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								}).OnClick(func() {
									if opts.OnSelectModel != nil {
										opts.OnSelectModel(targetRT, raw)
									}
									s.modelSearch = ""
									afterSelectModel(targetRT, raw)
								})
							}

							for _, rtID := range unavailableRTs {
								rt := rtID
								installing := s.installJobs[rt].State == app.InstallRunning
								ui.Row(c).FillWidth().Padding(6, 8).Gap(6).Radius(7).AlignItems(ui.Center).
									Background(p.Surface.Alpha(0.65)).Children(func() {
									ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Opacity(0.7).Children(func() {
										runtimeLogo(c, rt, 14)
										ui.Text(c, runtimeName(rt)).FontSize(12).FontWeight(540).TextColor(p.TextMuted).SingleLine()
									})
									if installing {
										ui.Text(c, s.tr("Installing…")).FontSize(10.5).FontWeight(560).TextColor(p.Accent).SingleLine()
									} else {
										inst := ui.ButtonBase(c.Key(opts.Key+"-inst-"+rt)).Label(s.tr("Install now")+" "+runtimeName(rt)).
											Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
											Cursor(ui.CursorPointer).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32))
										if inst.Hovered() {
											inst.Background(p.Accent.Alpha(0.22))
										}
										inst.Children(func() {
											ui.Icon(c, lucide.Download()).FontSize(10.5).TextColor(p.Accent).Shrink(0)
											ui.Text(c, s.tr("Install")).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
										}).OnClick(func() {
											closeAll()
											s.openSettings(1, rt)
											s.startInstall(rt, "")
										})
									}
								})
							}

							if len(orderedCandidates) == 0 && len(unavailableRTs) == 0 && query == "" {
								if anyLoading {
									ui.Row(c).FillWidth().Padding(20, 10).Gap(7).AlignItems(ui.Center).Justify(ui.Center).Children(func() {
										spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(13).TextColor(p.Accent).Shrink(0)
										spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
										ui.Text(c, s.tr("Loading models from local CLI…")).FontSize(12).TextColor(p.TextMuted)
									})
								} else {
									ui.Column(c).FillWidth().Padding(18, 10).Gap(8).AlignItems(ui.Center).Children(func() {
										ui.Text(c, s.tr("No models available")).FontSize(12).TextColor(p.TextMuted)
										ref := ui.ButtonBase(c.Key(opts.Key+"-reprobe")).Label(s.tr("Re-detect")).
											Height(24).Padding(0, 9).Gap(5).Radius(6).AlignItems(ui.Center).
											Cursor(ui.CursorPointer).Background(p.Surface).Border(1, p.BorderSubtle).
											Transition(uiButtonTransition)
										if ref.Hovered() {
											ref.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
										}
										ref.Children(func() {
											ui.Icon(c, lucide.RefreshCw()).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
											ui.Text(c, s.tr("Re-detect")).FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
										}).OnClick(s.probeForce)
									})
								}
							}
						})
					})
				})

				// Compact Bottom Footer Bar (34px): Settings | Quick hint | Permission Mode pill
				ui.Row(c).FillWidth().Height(footerH).Padding(0, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
					Background(railBg.Alpha(0.65)).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
					cfgBtn := ui.ButtonBase(c.Key(opts.Key+"-settings")).Label(s.tr("Settings")).
						Height(23).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					if cfgBtn.Hovered() {
						cfgBtn.Background(p.SurfaceHover)
					}
					cfgBtn.Children(func() {
						ui.Icon(c, lucide.Settings()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
						ui.Text(c, s.tr("Settings")).FontSize(11.5).FontWeight(520).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						closeAll()
						s.openSettings(1, opts.RuntimeID)
					})

					ui.Text(c, shortcut("1–9")).Font("monospace").FontFeatures("tnum").
						FontSize(10.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine()

					ui.Spacer(c)

					if opts.OnSelectMode != nil {
						effMode := domain.NormalizePermissionMode(opts.PermissionMode)
						pBtn := ui.ButtonBase(c.Key(opts.Key+"-perm-menu")).Label(s.permissionModeFullLabel(effMode)).
							Height(23).Padding(0, 8).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
							Background(p.SurfaceRaised).Border(1, p.BorderSubtle).
							Cursor(ui.CursorPointer).Transition(uiButtonTransition)
						if pBtn.Hovered() || s.modelPermMenuOpen {
							pBtn.Background(p.SurfaceHover).BorderColor(p.Border)
						}
						fg := p.TextMuted
						if s.modelPermMenuOpen || effMode != domain.DefaultPermissionMode {
							fg = p.Text
						}
						pBtn.Children(func() {
							ui.Icon(c, permissionModeIcon(effMode)).FontSize(12).TextColor(fg).Shrink(0)
							ui.Text(c, s.permissionModeFullLabel(effMode)).FontSize(11.5).FontWeight(540).TextColor(fg).SingleLine()
							ui.Icon(c, lucide.ChevronUp()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
						}).OnClick(func() {
							s.modelPermMenuOpen = !s.modelPermMenuOpen
						})
					}
				})

				// Inline permission sub-popover rendered inside the compact panel bounds
				if opts.OnSelectMode != nil && s.modelPermMenuOpen {
					effMode := domain.NormalizePermissionMode(opts.PermissionMode)
					ui.Box(c.Key(opts.Key+"-perm-inline-pop")).Absolute().Right(8).Bottom(38).
						Padding(6).Radius(11).Background(p.SurfaceRaised).Border(1, p.Border).
						Shadow(0, 10, 28, 0, p.Shadow).Children(func() {
						s.permissionModeList(c, p, opts.Key+"-perm-menu", effMode, func(opt domain.PermissionMode) {
							s.modelPermMenuOpen = false
							opts.OnSelectMode(opt)
						})
					})
				}
			})
		}

		// Compose transparent vertical wrapper: optional animated Speed Menu above + unified morphing card below
		panel.Children(func() {
			ui.Column(c).Gap(6).AlignItems(ui.End).Children(func() {
				// Animated Speed Menu floating cleanly above ⚡ (only in Effort Mode)
				if (spdAnim > 0.01 || spdTarget > 0) && len(speedSpecs) > 1 && opts.OnSelectSpeed != nil {
					spdWrap := ui.Row(c).Width(curW).Justify(ui.Start)
					spdWrap.Children(func() {
						menu := ui.Column(c.Key(opts.Key+"-quick-spd-menu")).Width(224).Padding(6).Gap(2).Radius(16).
							Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 12, 32, 0, p.Shadow).
							Opacity(clampF32(max(float32(0.02), spdAnim), 0, 1)).Translate(0, (1-spdAnim)*6)
						if spdTarget == 0 {
							menu.PassThrough()
						}
						menu.Children(func() {
							for _, spec := range speedSpecs {
								sp := spec
								isCur := effSpeed == sp.tier
								row := ui.ButtonBase(c.Key(opts.Key+"-qspd-"+string(sp.tier))).Label(sp.label).
									FillWidth().Padding(8, 10).Gap(10).Radius(10).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
								if isCur {
									row.Background(p.Surface)
								} else if row.Hovered() {
									row.Background(p.SurfaceHover)
								}
								row.Children(func() {
									ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
										weight := 540
										if isCur {
											weight = 620
										}
										ui.Text(c, sp.label).FontSize(13).FontWeight(weight).TextColor(p.Text).SingleLine()
										ui.Text(c, s.speedMenuSubtitle(sp)).FontSize(11).LineHeight(1.32).TextColor(p.TextMuted)
									})
									if isCur {
										ui.Icon(c, lucide.Check()).FontSize(14).TextColor(p.Text).Shrink(0)
									}
								}).OnClick(func() {
									opts.OnSelectSpeed(sp.tier)
									s.quickSpeedMenuOpen = false
								})
							}
						})
					})
				}

				// ONE unified spring-morphing card shell shared across Effort Mode <-> Model Picker Mode
				borderCol := p.Border
				if isUltra && morph < 0.99 {
					borderCol = p.Border.Mix(ultraAccentColor(p.Dark).Alpha(0.38), 1-morph)
				}
				card := ui.Box(c.Key(opts.Key+"-morph-card")).Size(curW, curH).Radius(curRad).
					Background(p.SurfaceRaised).Border(1, borderCol).Shadow(0, 14, 36, 0, p.Shadow).Clip()

				card.Children(func() {
					switch {
					case morph <= 0.005 && !showFull:
						// Pure resting Effort + Speed Card (zero extra layers)
						renderEffortView()
					case morph >= 0.995 && showFull:
						// Pure resting 2-Pane Model Picker (zero particle animation frames)
						renderModelListView()
					default:
						// Active spring morph: bottom-right-grounded Dynamic-Island crossfade + directional push/pop slide.
						// Because the popover anchors its bottom-right corner above the trigger pill, anchoring effLayer
						// to Right(0).Bottom(0) keeps it visually grounded in place as the card expands up & left.
						effOpacity := clampF32(1.0-morph*2.4, 0, 1)
						if effOpacity > 0.01 || !showFull {
							effLayer := ui.Box(c.Key(opts.Key+"-morph-eff")).Absolute().Right(0).Bottom(0).Width(effortW).Height(effortH).
								Opacity(max(float32(0.02), effOpacity)).Translate(-22*morph, 0)
							if showFull {
								effLayer.PassThrough()
							}
							effLayer.Children(renderEffortView)
						}
						modOpacity := clampF32((morph-0.24)/0.76, 0, 1)
						if modOpacity > 0.01 || showFull {
							modLayer := ui.Box(c.Key(opts.Key+"-morph-mod")).Absolute().Left(0).Top(0).Width(modelW).Height(modelH).
								Opacity(max(float32(0.02), modOpacity)).Translate(22*(1-morph), 0)
							if !showFull {
								modLayer.PassThrough()
							}
							modLayer.Children(renderModelListView)
						}
					}
				})
			})
		})
	})
}
