package ui

import (
	"fmt"
	"slices"
	"strings"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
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
	c *ui.Context,
	p palette,
	key, rt, modelID string,
	explicit *domain.OrchestratorConfig,
	readOnly, disabled bool,
	onChange func(*domain.OrchestratorConfig),
) {
	roleOpts := s.orchestratorRoleOptionsFor(rt, modelID)
	cur := s.resolvedOrchestratorConfig(rt, modelID, explicit)
	spec := agentColors(rt, p.Dark)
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

		pillBg := p.Surface
		roleBadgeBg := spec.Acc.Alpha(0.14)
		if !p.Dark {
			pillBg = ui.RGBA(34, 26, 82, 0.04)
			roleBadgeBg = spec.Acc.Alpha(0.11)
		}
		effText := s.tr("Effort default")
		if len(levels) > 0 {
			effText = s.effortLabel(resolvedEff)
		}
		effCol := spec.Acc
		if resolvedEff == domain.EffortUltra {
			effCol = p.Accent2
		}

		ui.Column(c.Key(key + "-" + roleKey)).FillWidth().Gap(1).Children(func() {
			// Line 1 (H=26): [Role pill]  [◂  Model Name  1/4  ▸]  ActiveEffort
			ui.Row(c).FillWidth().Height(26).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Box(c).Height(22).Padding(0, 7).Radius(5).Center().Shrink(0).
					Background(roleBadgeBg).Border(1, spec.Acc.Alpha(0.24)).Children(func() {
					ui.Text(c, roleLabel).FontSize(11.5).FontWeight(650).TextColor(spec.Acc).SingleLine()
				})

				selRow := ui.Row(c).Grow(1).MinWidth(0).Height(26).Padding(0, 3).Gap(2).Radius(7).
					AlignItems(ui.Center).Background(pillBg).Border(1, p.BorderSubtle)
				selRow.Children(func() {
					prevBtn := ui.ButtonBase(c.Key(key+"-"+roleKey+"-prev")).Label(roleLabel+" prev").
						Size(20, 20).Radius(5).Center().Shrink(0).Disabled(!canCycle)
					if canCycle {
						prevBtn.Cursor(ui.CursorPointer)
						if prevBtn.Hovered() {
							prevBtn.Background(p.SurfaceHover)
						}
					} else {
						prevBtn.Opacity(0.32)
					}
					prevBtn.Children(func() {
						ui.Icon(c, lucide.ChevronLeft()).FontSize(12).TextColor(p.TextMuted)
					}).OnClick(func() {
						nextM := cycleRoleModel(candidates, curModel, -1)
						nextE := s.resolvedEffort(rt, nextM, curEff)
						setRole(nextM, nextE)
					})

					midBtn := ui.ButtonBase(c.Key(key+"-"+roleKey+"-name")).Label(s.orchestratorModelDisplayName(rt, curModel)).
						Grow(1).MinWidth(0).Height(22).Padding(0, 4).Gap(5).Radius(5).AlignItems(ui.Center).Justify(ui.Center).
						Disabled(!canCycle)
					if canCycle {
						midBtn.Cursor(ui.CursorPointer)
						if midBtn.Hovered() {
							midBtn.Background(p.SurfaceHover)
						}
					}
					midBtn.Children(func() {
						ui.Text(c, s.orchestratorModelDisplayName(rt, curModel)).
							FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
						if len(candidates) > 1 {
							ui.Text(c, fmt.Sprintf("%d/%d", idx+1, len(candidates))).
								Font(defaultAppFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).
								SingleLine().Shrink(0)
						}
					}).OnClick(func() {
						nextM := cycleRoleModel(candidates, curModel, 1)
						nextE := s.resolvedEffort(rt, nextM, curEff)
						setRole(nextM, nextE)
					})

					nextBtn := ui.ButtonBase(c.Key(key+"-"+roleKey+"-next")).Label(roleLabel+" next").
						Size(20, 20).Radius(5).Center().Shrink(0).Disabled(!canCycle)
					if canCycle {
						nextBtn.Cursor(ui.CursorPointer)
						if nextBtn.Hovered() {
							nextBtn.Background(p.SurfaceHover)
						}
					} else {
						nextBtn.Opacity(0.32)
					}
					nextBtn.Children(func() {
						ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextMuted)
					}).OnClick(func() {
						nextM := cycleRoleModel(candidates, curModel, 1)
						nextE := s.resolvedEffort(rt, nextM, curEff)
						setRole(nextM, nextE)
					})
				})

				ui.Text(c, effText).FontSize(11.5).FontWeight(650).TextColor(effCol).
					SingleLine().Shrink(0)
			})

			// Line 2: Compact draggable Flow Capsule slider spanning full deck width (zero label truncation)
			s.flowCapsuleSliderWithOpts(
				c, p, key+"-"+roleKey+"-flow", rt, levels, resolvedEff, defEff, readOnly, disabled,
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

	ui.Column(c).FillWidth().Grow(1).Gap(5).Children(func() {
		renderRoleBlock("planner", s.tr("Planner"), roleOpts.Planners, cur.PlannerModel, cur.PlannerEffort, func(nextM string, nextE domain.EffortLevel) {
			next := cur
			next.PlannerModel = nextM
			next.PlannerEffort = nextE
			commit(next)
		})
		ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle.Alpha(0.75))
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
func (s *desktop) settingsOrchestratorRows(c *ui.Context, p palette, rt string, cfg domain.RuntimeConfig, narrow bool) {
	roleOpts := s.orchestratorRoleOptionsFor(rt, cfg.Model)
	cur := s.resolvedOrchestratorConfig(rt, cfg.Model, cfg.Orchestrator)

	saveOrch := func(next domain.OrchestratorConfig) {
		updated := s.settingsDraft.ConfigFor(rt)
		cp := next
		updated.Orchestrator = domain.NormalizeOrchestratorConfig(&cp)
		s.settingsDraft.Runtimes[rt] = updated
		s.settingsSaved = false
		s.settingsErr = ""
	}

	renderRow := func(roleKey, title, desc string, candidates []string, curModel string, curEff domain.EffortLevel, divider bool, setRole func(string, domain.EffortLevel)) {
		levels := s.pickerEffortsForModel(rt, curModel)
		resolvedEff := s.resolvedEffort(rt, curModel, curEff)
		row := ui.Column(c.Key("settings-orch-"+rt+"-"+roleKey)).FillWidth().Padding(14, 18).Gap(10)
		if divider {
			row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
		}
		row.Children(func() {
			top := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center)
			if narrow {
				top.Column().AlignItems(ui.Stretch)
			}
			top.Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, title).FontSize(13.5).FontWeight(580).TextColor(p.Text)
					ui.Text(c, desc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				})

				// Candidate model segmented pills
				ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).Wrap().
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					for _, cand := range candidates {
						cid := cand
						active := strings.EqualFold(curModel, cid)
						lbl := s.orchestratorModelShortTag(rt, cid)
						pill := ui.ButtonBase(c.Key("settings-orch-m-"+roleKey+"-"+cid)).Label(s.orchestratorModelDisplayName(rt, cid)).
							Height(26).Padding(0, 9).Radius(7).AlignItems(ui.Center).Shrink(0).
							Cursor(ui.CursorPointer).Transition(p.Transition)
						if active {
							pill.Background(p.SurfaceRaised).Border(1, p.Border)
						} else if pill.Hovered() {
							pill.Background(p.SurfaceHover).Border(1, ui.Transparent)
						} else {
							pill.Background(ui.Transparent).Border(1, ui.Transparent)
						}
						fg, fw := p.TextMuted, 500
						if active {
							fg, fw = p.Text, 600
						}
						pill.Children(func() {
							ui.Text(c, lbl).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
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
				spec := agentColors(rt, p.Dark)
				defEff := s.defaultEffortForModel(rt, curModel)
				effRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center)
				if narrow {
					effRow.Column().AlignItems(ui.Stretch).Gap(6)
				}
				effRow.Children(func() {
					ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Text(c, s.tr("Thinking level")).FontSize(12).TextColor(p.TextMuted).SingleLine()
						ui.Text(c, s.effortLabel(resolvedEff)).FontSize(12).FontWeight(650).TextColor(spec.Acc).SingleLine()
					})
					if !narrow {
						ui.Spacer(c)
					}
					sliderBox := ui.Box(c).Shrink(0)
					if narrow {
						sliderBox.FillWidth()
					} else {
						sliderBox.Width(240)
					}
					sliderBox.Children(func() {
						s.flowCapsuleSliderWithOpts(
							c, p, "settings-orch-e-"+rt+"-"+roleKey, rt, levels, resolvedEff, defEff, false, false,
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
