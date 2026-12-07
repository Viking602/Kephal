package ui

import (
	"slices"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

var (
	uiAGYDefaultPlanners  = []string{"gemini-4-neon", "gemini-4-carbon", "gemini-4-argon", "claude-opus-5-5"}
	uiAGYDefaultExecutors = []string{"gemini-4-hydrogen", "claude-sonnet-5-5"}
)

func (s *desktop) isAGYOrchestrator(rt, modelID string) bool {
	return strings.EqualFold(strings.TrimSpace(rt), "agy") && domain.IsOrchestratorModel(modelID)
}

func (s *desktop) orchestratorRoleOptionsFor(rt, modelID string) domain.OrchestratorRoleOptions {
	if m, ok := s.findModel(rt, modelID); ok && m.Orchestrator != nil &&
		(len(m.Orchestrator.Planners) > 0 || len(m.Orchestrator.Executors) > 0) {
		return *m.Orchestrator
	}
	models := s.runtimeModels(rt)
	liveByLower := make(map[string]string, len(models))
	var nonOrch []string
	for _, m := range models {
		if domain.IsOrchestratorModel(m.ID) {
			continue
		}
		liveByLower[strings.ToLower(m.ID)] = m.ID
		nonOrch = append(nonOrch, m.ID)
	}
	pick := func(pref []string) []string {
		out := make([]string, 0, len(pref))
		for _, want := range pref {
			if actual, ok := liveByLower[strings.ToLower(want)]; ok {
				out = append(out, actual)
			}
		}
		if len(out) == 0 && len(nonOrch) > 0 {
			return append([]string(nil), nonOrch...)
		}
		if len(out) == 0 {
			return append([]string(nil), pref...)
		}
		return out
	}
	planners := pick(uiAGYDefaultPlanners)
	executors := pick(uiAGYDefaultExecutors)
	opts := domain.OrchestratorRoleOptions{
		Planners:  planners,
		Executors: executors,
	}
	if len(planners) > 0 {
		opts.DefaultPlanner = planners[0]
	}
	if len(executors) > 0 {
		opts.DefaultExecutor = executors[0]
	}
	return opts
}

func (s *desktop) resolvedOrchestratorConfig(rt, modelID string, explicit *domain.OrchestratorConfig) domain.OrchestratorConfig {
	roleOpts := s.orchestratorRoleOptionsFor(rt, modelID)
	rtCfg := s.runtimeSettings.ConfigFor(rt)
	eff := domain.EffectiveOrchestratorConfig(explicit, rtCfg.Orchestrator)

	out := domain.OrchestratorConfig{}
	if eff != nil {
		out = *eff
	}
	if out.PlannerModel == "" {
		out.PlannerModel = roleOpts.DefaultPlanner
	}
	if out.PlannerModel == "" && len(roleOpts.Planners) > 0 {
		out.PlannerModel = roleOpts.Planners[0]
	}
	if out.ExecutorModel == "" {
		out.ExecutorModel = roleOpts.DefaultExecutor
	}
	if out.ExecutorModel == "" && len(roleOpts.Executors) > 0 {
		out.ExecutorModel = roleOpts.Executors[0]
	}
	// If the stored role model isn't in the candidate list (only when live candidates exist),
	// keep explicit custom IDs intact; resolve efforts against each role model's supported ladder.
	out.PlannerEffort = s.resolvedEffort(rt, out.PlannerModel, out.PlannerEffort)
	out.ExecutorEffort = s.resolvedEffort(rt, out.ExecutorModel, out.ExecutorEffort)
	return out
}

func (s *desktop) orchestratorModelDisplayName(rt, modelID string) string {
	id := strings.TrimSpace(modelID)
	if id == "" {
		return s.tr("Effort default")
	}
	if m, ok := s.findModel(rt, id); ok && strings.TrimSpace(m.Name) != "" {
		return m.Name
	}
	return id
}

func (s *desktop) orchestratorModelShortTag(rt, modelID string) string {
	name := strings.TrimSpace(s.orchestratorModelDisplayName(rt, modelID))
	low := strings.ToLower(name)
	for _, prefix := range []string{"gemini 4 ", "gemini 3.8 ", "gemini ", "claude "} {
		if strings.HasPrefix(low, prefix) && len(name) > len(prefix) {
			return strings.TrimSpace(name[len(prefix):])
		}
	}
	return name
}

func cycleRoleModel(candidates []string, current string, delta int) string {
	if len(candidates) == 0 {
		return current
	}
	idx := -1
	for i, id := range candidates {
		if strings.EqualFold(id, current) {
			idx = i
			break
		}
	}
	if idx < 0 {
		return candidates[0]
	}
	next := (idx + delta + len(candidates)) % len(candidates)
	return candidates[next]
}

func roleModelIndex(candidates []string, current string) int {
	for i, id := range candidates {
		if strings.EqualFold(id, current) {
			return i
		}
	}
	return 0
}

// orchestratorStudioDeck renders Zone 3 of the Model Studio popover when AGY's Orchestrator
// is the committed model, allowing independent Planner and Executor model + effort selection.
func (s *desktop) orchestratorStudioDeck(
	p palette,
	key, rt, modelID string,
	explicit *domain.OrchestratorConfig,
	readOnly, disabled bool,
	onChange func(*domain.OrchestratorConfig),
) {
	if !p.Text.IsSet() {
		p = s.palPeek()
	}
	roleOpts := s.orchestratorRoleOptionsFor(rt, modelID)
	cur := s.resolvedOrchestratorConfig(rt, modelID, explicit)
	locked := readOnly || disabled || onChange == nil

	commit := func(next domain.OrchestratorConfig) {
		if locked {
			return
		}
		cp := next
		onChange(&cp)
	}

	renderRoleBlock := func(roleKey, roleLabel string, candidates []string, curModel string, curEff domain.EffortLevel, setRole func(nextModel string, nextEff domain.EffortLevel)) {
		levels := s.pickerEffortsForModel(rt, curModel)
		resolvedEff := s.resolvedEffort(rt, curModel, curEff)
		defEff := s.defaultEffortForModel(rt, curModel)
		idx := roleModelIndex(candidates, curModel)
		canCycle := !locked && len(candidates) > 1

		effText := s.tr("Effort default")
		if len(levels) > 0 {
			effText = s.effortLabel(resolvedEff)
		}

		ui.Column().Key(key+"-"+roleKey).Style(style.Width(style.Fill), style.Gap(1)).Children(func() {
			// Line 1 (H=26): [Role pill]  [◂  Model Name  1/4  ▸]  ActiveEffort
			ui.Row().Style(style.Width(style.Fill), style.Height(26), style.Gap(6), style.Align(style.Center)).Children(func() {
				ui.Box().Style(
					style.Height(22), style.Padding(0, 7), style.Radius(5),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						spec := agentColors(rt, p.Dark)
						roleBadgeBg := spec.Acc.Alpha(0.14)
						if !p.Dark {
							roleBadgeBg = spec.Acc.Alpha(0.11)
						}
						return style.Of(
							style.Background(roleBadgeBg),
							style.BorderColor(spec.Acc.Alpha(0.24)),
						)
					}),
				).Children(func() {
					ui.Text(roleLabel).Style(
						style.FontSize(11.5), style.FontWeight(650),
						style.TextColor(s.palColor(func(p palette) style.Color { return agentColors(rt, p.Dark).Acc })),
						style.SingleLine(true),
					)
				})

				selRow := ui.Row().Style(
					style.Grow(1), style.MinWidth(0), style.Height(26),
					style.Padding(0, 3), style.Gap(2), style.Radius(7),
					style.Align(style.Center), style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						pillBg := p.Surface
						if !p.Dark {
							pillBg = style.RGBA(34, 26, 82, 0.04)
						}
						return style.Of(
							style.Background(pillBg),
							style.BorderColor(p.BorderSubtle),
						)
					}),
				)
				selRow.Children(func() {
					navBtnStyle := func(can bool) style.Attr {
						if can {
							return style.Of(
								style.Cursor(style.CursorPointer),
								s.palStyle(func(p palette) style.Attr {
									return style.Hover(style.Background(p.SurfaceHover))
								}),
							)
						}
						return style.Opacity(0.32)
					}

					prevBtn := ui.ButtonBase().Key(key+"-"+roleKey+"-prev").Label(roleLabel+" prev").
						Disabled(!canCycle).
						Style(
							style.Width(20), style.Height(20), style.Radius(5),
							style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
							navBtnStyle(canCycle),
						)
					prevBtn.Children(func() {
						ui.Icon(kubai.ChevronLeft()).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					}).OnClick(func() {
						nextM := cycleRoleModel(candidates, curModel, -1)
						nextE := s.resolvedEffort(rt, nextM, curEff)
						setRole(nextM, nextE)
					})

					midStyle := style.Of(
						style.Grow(1), style.MinWidth(0), style.Height(22),
						style.Padding(0, 4), style.Gap(5), style.Radius(5),
						style.Align(style.Center), style.Justify(style.Center),
					)
					if canCycle {
						midStyle = style.Of(
							midStyle,
							style.Cursor(style.CursorPointer),
							s.palStyle(func(p palette) style.Attr {
								return style.Hover(style.Background(p.SurfaceHover))
							}),
						)
					}
					midBtn := ui.ButtonBase().Key(key+"-"+roleKey+"-name").Label(s.orchestratorModelDisplayName(rt, curModel)).
						Disabled(!canCycle).
						Style(midStyle)
					midBtn.Children(func() {
						ui.Text(s.orchestratorModelDisplayName(rt, curModel)).
							Style(
								style.FontSize(12), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
							)
						if len(candidates) > 1 {
							ui.Textf("%d/%d", idx+1, len(candidates)).
								Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"), style.FontSize(10.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.NoShrink(true),
								)
						}
					}).OnClick(func() {
						nextM := cycleRoleModel(candidates, curModel, 1)
						nextE := s.resolvedEffort(rt, nextM, curEff)
						setRole(nextM, nextE)
					})

					nextBtn := ui.ButtonBase().Key(key+"-"+roleKey+"-next").Label(roleLabel+" next").
						Disabled(!canCycle).
						Style(
							style.Width(20), style.Height(20), style.Radius(5),
							style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
							navBtnStyle(canCycle),
						)
					nextBtn.Children(func() {
						ui.Icon(kubai.ChevronRight()).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					}).OnClick(func() {
						nextM := cycleRoleModel(candidates, curModel, 1)
						nextE := s.resolvedEffort(rt, nextM, curEff)
						setRole(nextM, nextE)
					})
				})

				ui.Text(effText).Style(
					style.FontSize(11.5), style.FontWeight(650),
					style.TextColor(s.palColor(func(p palette) style.Color {
						if resolvedEff == domain.EffortUltra {
							return p.Accent2
						}
						return agentColors(rt, p.Dark).Acc
					})),
					style.SingleLine(true), style.NoShrink(true),
				)
			})

			// Line 2: Compact draggable Flow Capsule slider spanning full deck width (zero label truncation)
			s.flowCapsuleSliderWithOpts(
				p, key+"-"+roleKey+"-flow", rt, levels, resolvedEff, defEff, readOnly, disabled,
				flowCapsuleOpts{
					Compact:     true,
					SliderLabel: roleLabel + " " + s.tr("Thinking level"),
					StepPrefix:  roleLabel,
				},
				func(next domain.EffortLevel) {
					setRole(curModel, next)
				},
			)
		})
	}

	ui.Column().Style(style.Width(style.Fill), style.Grow(1), style.Gap(5)).Children(func() {
		renderRoleBlock("planner", s.tr("Planner"), roleOpts.Planners, cur.PlannerModel, cur.PlannerEffort, func(nextM string, nextE domain.EffortLevel) {
			next := cur
			next.PlannerModel = nextM
			next.PlannerEffort = nextE
			commit(next)
		})
		ui.Box().Style(
			style.Width(style.Fill), style.Height(1),
			style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.75) })),
		)
		renderRoleBlock("executor", s.tr("Executor"), roleOpts.Executors, cur.ExecutorModel, cur.ExecutorEffort, func(nextM string, nextE domain.EffortLevel) {
			next := cur
			next.ExecutorModel = nextM
			next.ExecutorEffort = nextE
			commit(next)
		})
	})
}

// settingsOrchestratorRows renders Planner & Executor default configuration rows
// inside Settings -> Agents -> AGY whenever AGY's default model is Orchestrator.
func (s *desktop) settingsOrchestratorRows(p palette, rt string, cfg domain.RuntimeConfig, narrow bool) {
	if !p.Text.IsSet() {
		p = s.palPeek()
	}
	roleOpts := s.orchestratorRoleOptionsFor(rt, cfg.Model)
	cur := s.resolvedOrchestratorConfig(rt, cfg.Model, cfg.Orchestrator)

	saveOrch := func(next domain.OrchestratorConfig) {
		updated := s.settingsDraft.ConfigFor(rt)
		cp := next
		updated.Orchestrator = domain.NormalizeOrchestratorConfig(&cp)
		s.settingsDraft.Runtimes[rt] = updated
		s.settingsSaved = false
		s.settingsErr = ""
		s.bumpSettings()
	}

	renderRow := func(roleKey, title, desc string, candidates []string, curModel string, curEff domain.EffortLevel, divider bool, setRole func(string, domain.EffortLevel)) {
		levels := s.pickerEffortsForModel(rt, curModel)
		resolvedEff := s.resolvedEffort(rt, curModel, curEff)
		rowAttrs := []style.Attr{style.Width(style.Fill), style.Padding(14, 18), style.Gap(10)}
		if divider {
			rowAttrs = append(rowAttrs,
				style.BorderWidth(0, 0, 1, 0),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			)
		}
		row := ui.Column().Key("settings-orch-" + rt + "-" + roleKey).Style(rowAttrs...)
		row.Children(func() {
			topAttrs := []style.Attr{style.Width(style.Fill), style.Gap(12), style.Align(style.Center)}
			if narrow {
				topAttrs = append(topAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
			}
			top := ui.Row().Style(topAttrs...)
			top.Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
					ui.Text(title).Style(
						style.FontSize(13.5), style.FontWeight(580),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					)
					ui.Text(desc).Style(
						style.FontSize(12), style.LineHeight(1.45),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				})

				// Candidate model segmented pills
				ui.Row().Style(
					style.Padding(3), style.Gap(2), style.Radius(9),
					style.NoShrink(true), style.Align(style.Center), style.Wrap(true),
					style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(p.Surface),
							style.BorderColor(p.BorderSubtle),
						)
					}),
				).Children(func() {
					for _, cand := range candidates {
						cid := cand
						active := strings.EqualFold(curModel, cid)
						lbl := s.orchestratorModelShortTag(rt, cid)
						pill := ui.ButtonBase().Key("settings-orch-m-"+roleKey+"-"+cid).Label(s.orchestratorModelDisplayName(rt, cid)).
							Style(
								style.Height(26), style.Padding(0, 9), style.Radius(7),
								style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
								style.BorderWidth(1),
								s.palStyle(func(p palette) style.Attr {
									if active {
										return style.Of(
											p.TransitionAttr,
											style.Background(p.SurfaceRaised),
											style.BorderColor(p.Border),
										)
									}
									return style.Of(
										p.TransitionAttr,
										style.Background(style.Transparent),
										style.BorderColor(style.Transparent),
										style.Hover(style.Background(p.SurfaceHover), style.BorderColor(style.Transparent)),
									)
								}),
							)
						pill.Children(func() {
							ui.Text(lbl).Style(
								style.FontSize(11.5), style.FontWeight(500),
								style.TextColor(s.palColor(func(p palette) style.Color {
									if active {
										return p.Text
									}
									return p.TextMuted
								})),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							nextE := resolvedEff
							if nextLevels := s.pickerEffortsForModel(rt, cid); len(nextLevels) > 0 && !slices.Contains(nextLevels, nextE) {
								nextE = s.resolvedEffort(rt, cid, domain.EffortDefault)
							}
							setRole(cid, nextE)
						})
					}
				})
			})

			if len(levels) > 0 {
				defEff := s.defaultEffortForModel(rt, curModel)
				effAttrs := []style.Attr{style.Width(style.Fill), style.Gap(12), style.Align(style.Center)}
				if narrow {
					effAttrs = append(effAttrs, style.Direction(style.Vertical), style.Align(style.Stretch), style.Gap(6))
				}
				effRow := ui.Row().Style(effAttrs...)
				effRow.Children(func() {
					ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						ui.Text(s.tr("Thinking level")).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true),
						)
						ui.Text(s.effortLabel(resolvedEff)).Style(
							style.FontSize(12), style.FontWeight(650),
							style.TextColor(s.palColor(func(p palette) style.Color { return agentColors(rt, p.Dark).Acc })),
							style.SingleLine(true),
						)
					})
					if !narrow {
						ui.Spacer()
					}
					sliderW := style.Width(240)
					if narrow {
						sliderW = style.Width(style.Fill)
					}
					sliderBox := ui.Box().Style(style.NoShrink(true), sliderW)
					sliderBox.Children(func() {
						s.flowCapsuleSliderWithOpts(
							p, "settings-orch-e-"+rt+"-"+roleKey, rt, levels, resolvedEff, defEff, false, false,
							flowCapsuleOpts{
								Compact:     true,
								SliderLabel: title + " " + s.tr("Thinking level"),
								StepPrefix:  title,
							},
							func(next domain.EffortLevel) {
								setRole(curModel, next)
							},
						)
					})
				})
			}
		})
	}

	renderRow(
		"planner",
		s.tr("Planner model"),
		s.tr("Plans steps, decomposes work, and coordinates execution in Orchestrator mode."),
		roleOpts.Planners,
		cur.PlannerModel,
		cur.PlannerEffort,
		true,
		func(nextM string, nextE domain.EffortLevel) {
			next := cur
			next.PlannerModel = nextM
			next.PlannerEffort = nextE
			saveOrch(next)
		},
	)
	renderRow(
		"executor",
		s.tr("Executor model"),
		s.tr("Executes edits, tool calls, and routine sub-steps delegated by the Planner."),
		roleOpts.Executors,
		cur.ExecutorModel,
		cur.ExecutorEffort,
		false,
		func(nextM string, nextE domain.EffortLevel) {
			next := cur
			next.ExecutorModel = nextM
			next.ExecutorEffort = nextE
			saveOrch(next)
		},
	)
}
