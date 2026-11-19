package ui

import (
	"math"
	"slices"
	"strings"

	"akivli/internal/app"
	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/choice"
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

func displayModelName(s *desktop, runtimeID, model, fallback string) string {
	if m := strings.TrimSpace(model); m != "" {
		return m
	}
	if f := strings.TrimSpace(fallback); f != "" {
		return f
	}
	return s.tr("CLI default")
}

// modelSelectorPill renders a clean [Brand Icon] <model name> [⌄] button with an interactive
// icon-tagged model picker popover (presets + custom model input).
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
	shown := displayModelName(s, runtimeID, currentModel, fallbackModel)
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
		modelLogo(c, runtimeID, shown, 14)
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
		models := append([]string(nil), domain.KnownModels(runtimeID)...)
		activeModel := strings.TrimSpace(currentModel)
		if activeModel != "" && !slices.Contains(models, activeModel) {
			models = append([]string{activeModel}, models...)
		}

		ui.Column(c).Width(256).Gap(4).Children(func() {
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

			for _, m := range models {
				modelID := m
				selected := strings.EqualFold(activeModel, modelID) || (activeModel == "" && strings.EqualFold(fallbackModel, modelID))
				row := ui.ButtonBase(c.Key(key+"-opt-"+modelID)).Label(modelID).
					FillWidth().Height(32).Padding(0, 8).Gap(8).Radius(7).
					Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
				if selected {
					row.Background(p.AccentSurface)
				} else if row.Hovered() {
					row.Background(p.SurfaceHover)
				}
				row.Children(func() {
					modelLogo(c, runtimeID, modelID, 15)
					nameCol := p.Text
					weight := 500
					if selected {
						weight = 620
					}
					ui.Text(c, modelID).FontSize(12.5).FontWeight(weight).TextColor(nameCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					if selected {
						ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
					}
				}).OnClick(func() {
					*open = false
					if onSelect != nil {
						onSelect(modelID)
					}
				})
			}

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

// effortSliderControl renders a draggable Lobe Slider snapped across discrete thinking levels
// with clickable step labels and a live tier badge.
func (s *desktop) effortSliderControl(
	c *ui.Context,
	p palette,
	key, runtimeID string,
	current domain.EffortLevel,
	disabled bool,
	showDesc bool,
	onChange func(domain.EffortLevel),
) {
	levels := domain.SupportedEfforts(runtimeID)
	idx := effortIndex(levels, current)
	val := float64(idx)
	activeLevel := levels[idx]

	ui.Column(c.Key(key)).FillWidth().Gap(6).Children(func() {
		// Header row: Brain icon + Thinking level title + Active level badge
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			iconColor := p.IconMuted
			if activeLevel != domain.EffortDefault {
				iconColor = p.Accent
			}
			ui.Icon(c, lucide.Brain()).FontSize(14).TextColor(iconColor).Shrink(0)
			ui.Text(c, s.tr("Thinking level")).FontSize(12.5).FontWeight(600).TextColor(p.Text).Grow(1)

			badgeBg, badgeBorder, badgeFg := p.Surface, p.BorderSubtle, p.TextMuted
			if activeLevel != domain.EffortDefault {
				badgeBg, badgeBorder, badgeFg = p.AccentSurface, p.Accent.Alpha(0.35), p.Accent
			}
			ui.Text(c, s.effortLabel(activeLevel)).FontSize(11).FontWeight(620).TextColor(badgeFg).
				Padding(2, 8).Radius(999).Background(badgeBg).Border(1, badgeBorder).SingleLine()
		})

		// Draggable Lobe choice.Slider snapped to discrete thinking tiers
		slider := choice.Slider(c.Key(key+"-slider"), &val, choice.SliderProps{
			Min:      0,
			Max:      float64(len(levels) - 1),
			Step:     1,
			Disabled: disabled,
		}).Label(s.tr("Thinking level"))
		if slider.Changed() && !disabled {
			nextIdx := int(math.Round(val))
			nextIdx = max(0, min(len(levels)-1, nextIdx))
			if levels[nextIdx] != activeLevel && onChange != nil {
				onChange(levels[nextIdx])
			}
		}

		// Clickable step tick labels aligned along the track
		ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
			for i, lvl := range levels {
				stepLvl := lvl
				isCur := i == idx
				tick := ui.ButtonBase(c.Key(key+"-tick-"+string(stepLvl))).Label(s.effortLabel(stepLvl)).
					Padding(2, 4).Radius(5).Disabled(disabled).Transition(uiButtonTransition)
				if !disabled {
					tick.Cursor(ui.CursorPointer)
					if tick.Hovered() && !isCur {
						tick.Background(p.SurfaceHover)
					}
				}
				fg := p.TextSubtle
				weight := 480
				if isCur {
					fg = p.Accent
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

		if showDesc {
			ui.Text(c, s.effortDescription(activeLevel)).FontSize(11).LineHeight(1.4).TextColor(p.TextMuted)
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
						models := append([]string(nil), domain.KnownModels(rt)...)
						if rt == currentRT && activeModel != "" && !slices.Contains(models, activeModel) {
							models = append([]string{activeModel}, models...)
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
							modelID := m
							selected := rt == currentRT && strings.EqualFold(activeModel, modelID)
							row := ui.ButtonBase(c.Key(key+"-"+rt+"-"+modelID)).Label(modelID).
								FillWidth().Height(32).Padding(0, 8).Gap(8).Radius(7).
								Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
							if selected {
								row.Background(p.AccentSurface)
							} else if row.Hovered() {
								row.Background(p.SurfaceHover)
							}
							row.Children(func() {
								modelLogo(c, rt, modelID, 15)
								weight := 500
								if selected {
									weight = 620
								}
								ui.Text(c, modelID).FontSize(12.5).FontWeight(weight).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if selected {
									ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
								}
							}).OnClick(func() {
								*open = false
								if onSelect != nil {
									onSelect(rt, modelID)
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
		ui.Icon(c, lucide.Brain()).FontSize(12).TextColor(fg).Shrink(0)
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
			s.effortSliderControl(c, p, key+"-slider-ctrl", runtimeID, eff, false, true, onChange)
		})
	})
}

// composerEffortPill renders the Thinking Effort pill inside an existing session composer.
func (s *desktop) composerEffortPill(c *ui.Context, p palette, t domain.Thread, disabled bool) {
	eff := s.effectiveThreadEffort(t)
	s.effortPopoverPill(c, p, "composer-effort-"+t.ID, t.Runtime, eff, &s.effortPopOpen, disabled, 24, func(next domain.EffortLevel) {
		lvl := next
		s.updateThreadConfig(t.ID, nil, &lvl, nil, nil)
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
			desc:  s.tr("Standard inference speed and quota usage."),
			icon:  lucide.Gauge(),
		},
		{
			tier:  domain.TierFast,
			label: "Fast",
			desc:  s.tr("Priority inference tier for faster streaming responses."),
			icon:  lucide.Zap(),
		},
		{
			tier:  domain.TierUltrafast,
			label: "Ultrafast",
			desc:  s.tr("Ultra-low latency tier for rapid coding and tool loops."),
			icon:  lucide.Rocket(),
		},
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
