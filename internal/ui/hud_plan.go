package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"vortex/internal/domain"
)

// ============================================================================
// 2. Floating Execution Track Dock (Smooth Accordion + Bottom Ribbon, Zero Blur Stack)
// ============================================================================

type latestPlanState struct {
	EntryID      string
	RunID        string
	Plan         parsedPlan
	DoneCount    int
	ActiveCount  int
	FailedCount  int
	SkippedCount int
	ActiveIdx    int
	TotalSteps   int
	ActiveLabel  string
	AllDone      bool
}

func latestThreadPlan(history []domain.Entry) (latestPlanState, bool) {
	for i := len(history) - 1; i >= 0; i-- {
		e := history[i]
		if e.Kind != "plan" {
			continue
		}
		plan := parsePlanEntry(e.Text)
		if len(plan.Steps) == 0 {
			continue
		}
		done, active, failed, skipped := 0, 0, 0, 0
		activeIdx := -1
		firstFailed := -1
		firstPending := -1
		for idx, st := range plan.Steps {
			switch normalizeUIPlanStepStatus(st.Status) {
			case "completed":
				done++
			case "inProgress":
				active++
				if activeIdx < 0 {
					activeIdx = idx
				}
			case "failed":
				failed++
				if firstFailed < 0 {
					firstFailed = idx
				}
			case "skipped":
				skipped++
			default:
				if firstPending < 0 {
					firstPending = idx
				}
			}
		}
		total := len(plan.Steps)
		allDone := total > 0 && failed == 0 && done+skipped == total
		label := ""
		if activeIdx >= 0 {
			label = strings.TrimSpace(plan.Steps[activeIdx].Step)
		} else if firstFailed >= 0 {
			label = strings.TrimSpace(plan.Steps[firstFailed].Step)
		} else if firstPending >= 0 {
			label = strings.TrimSpace(plan.Steps[firstPending].Step)
		} else if total > 0 {
			label = strings.TrimSpace(plan.Steps[total-1].Step)
		}
		return latestPlanState{
			EntryID:      e.ID,
			RunID:        e.RunID,
			Plan:         plan,
			DoneCount:    done,
			ActiveCount:  active,
			FailedCount:  failed,
			SkippedCount: skipped,
			ActiveIdx:    activeIdx,
			TotalSteps:   total,
			ActiveLabel:  label,
			AllDone:      allDone,
		}, true
	}
	return latestPlanState{}, false
}

// planProgressBadges renders calm, translucent Liquid Glass pills for execution progress
// and optional failure/skip counters, shared by the floating dock and inline timeline plan cards.
func planProgressBadges(c *ui.Context, p palette, prefix string, done, total, failed, skipped int, allDone, isZH bool) {
	mainCol := p.Accent
	if allDone {
		mainCol = p.Success
	}
	mainBg := mainCol.Alpha(0.10)
	mainBd := mainCol.Alpha(0.22)
	if p.Dark {
		mainBg = mainCol.Alpha(0.17)
		mainBd = mainCol.Alpha(0.28)
	}
	countLabel := fmt.Sprintf("%d/%d", done, total)
	if prefix != "" {
		countLabel = prefix + " " + countLabel
	}
	ui.Row(c).Height(22).Padding(0, 8).Radius(999).AlignItems(ui.Center).Shrink(0).
		Background(mainBg).Border(1, mainBd).Children(func() {
		ui.Text(c, countLabel).FontSize(11).FontWeight(600).
			FontFeatures("tnum").TextColor(mainCol).SingleLine()
	})

	if failed > 0 {
		failBg := p.Danger.Alpha(0.085)
		failBd := p.Danger.Alpha(0.22)
		if p.Dark {
			failBg = p.Danger.Alpha(0.16)
			failBd = p.Danger.Alpha(0.28)
		}
		failText := fmt.Sprintf("%d failed", failed)
		if isZH {
			failText = fmt.Sprintf("%d 失败", failed)
		}
		ui.Row(c).Height(22).Padding(0, 7.5).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(failBg).Border(1, failBd).Children(func() {
			ui.Box(c).Size(5.5, 5.5).Radius(999).Background(p.Danger).Shrink(0)
			ui.Text(c, failText).FontSize(11).FontWeight(580).
				FontFeatures("tnum").TextColor(p.Danger).SingleLine()
		})
	} else if skipped > 0 {
		skipText := fmt.Sprintf("%d skipped", skipped)
		if isZH {
			skipText = fmt.Sprintf("%d 跳过", skipped)
		}
		ui.Row(c).Height(22).Padding(0, 7.5).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(settingsGlassTint(p, 0.46, 0.32)).Border(1, settingsGlassCardBorder(p)).Children(func() {
			ui.Text(c, skipText).FontSize(11).FontWeight(540).
				FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
		})
	}
}

// planExpandTogglePill renders an unmistakable translucent glass expand/collapse affordance
// inside plan card headers (downward chevron rotates smoothly to upward when expanded).
func planExpandTogglePill(c *ui.Context, p palette, expanded bool, prog float32, parentHovered bool, tr func(string) string) {
	pillBg := settingsGlassTint(p, 0.56, 0.36)
	pillBd := settingsGlassCardBorder(p)
	labelCol := p.TextMuted
	iconCol := p.IconMuted
	if parentHovered {
		pillBg = settingsGlassHoverBg(p)
		pillBd = settingsGlassHoverBorder(p)
		labelCol = p.Text
		iconCol = p.Text
	}
	toggleText := tr("Expand")
	if expanded {
		toggleText = tr("Collapse")
	}
	ui.Row(c).Height(23).Padding(0, 7, 0, 8.5).Gap(3.5).Radius(999).
		AlignItems(ui.Center).Shrink(0).
		Background(pillBg).Border(1, pillBd).Transition(p.Transition).Children(func() {
		ui.Text(c, toggleText).FontSize(11).FontWeight(550).TextColor(labelCol).SingleLine()
		ui.Icon(c, lucide.ChevronDown()).FontSize(12).TextColor(iconCol).Shrink(0).Rotate(180 * prog)
	})
}

// renderPlanStepRail draws the unified Vortex vertical orbital rail checklist with
// crystalline inset translucent glass capsules for active/failed steps and zero rail breaks.
func renderPlanStepRail(c *ui.Context, p palette, keyPrefix string, steps []parsedPlanStep, tr func(string) string) {
	ui.Column(c).FillWidth().Gap(0).Children(func() {
		for idx, step := range steps {
			st := normalizeUIPlanStepStatus(step.Status)
			isDone := st == "completed"
			isActive := st == "inProgress"
			isFailed := st == "failed"
			isSkipped := st == "skipped"
			isLast := idx == len(steps)-1
			isFirst := idx == 0

			row := ui.Row(c.Key(fmt.Sprintf("%s-%d", keyPrefix, idx))).
				FillWidth().Height(36).Padding(0, 10).AlignItems(ui.Center).Gap(10)

			// Inset crystalline glass capsule (2px top/bottom inset leaves a crisp 4px visual
			// breather between parallel active steps while keeping the vertical rail continuous).
			if isActive || isFailed {
				var capBg, capBd ui.Color
				if isFailed {
					if p.Dark {
						capBg = p.Danger.Alpha(0.11)
						capBd = p.Danger.Alpha(0.24)
					} else {
						capBg = p.Danger.Alpha(0.055)
						capBd = p.Danger.Alpha(0.20)
					}
				} else {
					if p.Dark {
						capBg = p.Accent.Alpha(0.11)
						capBd = p.Accent.Alpha(0.24)
					} else {
						capBg = ui.Hex("#FFFFFF").Alpha(scaleGlassTint(0.62, p.GlassLevel))
						capBd = p.Accent.Alpha(0.24)
					}
				}
				row.Draw(func(pt *ui.Painter, r ui.Rect) {
					capR := ui.Rect{X: r.X, Y: r.Y + 2, W: r.W, H: r.H - 4}
					pt.Fill(capR, capBg, 10)
					pt.Stroke(capR, capBd, 10, 1)
				})
			}

			row.Children(func() {
				// Connected vertical orbital rail + status node (100% continuous across rows)
				nodeBox := ui.Box(c).Size(18, 36).Shrink(0)
				nodeBox.Draw(func(pt *ui.Painter, r ui.Rect) {
					cx, cy := r.X+r.W/2, r.Y+r.H/2
					railCol := p.BorderStrong.Alpha(0.45)
					if isFailed {
						railCol = p.Danger.Alpha(0.42)
					} else if isDone {
						railCol = p.Success.Alpha(0.42)
					} else if isActive {
						railCol = p.Accent.Alpha(0.42)
					}
					if !isFirst {
						pt.Fill(ui.Rect{X: cx - 0.75, Y: r.Y, W: 1.5, H: r.H/2 - 6}, railCol, 0)
					}
					if !isLast {
						nextCol := p.BorderStrong.Alpha(0.38)
						if isFailed {
							nextCol = p.Danger.Alpha(0.42)
						} else if isDone {
							nextCol = p.Success.Alpha(0.42)
						} else if isActive {
							nextCol = p.Accent.Alpha(0.36)
						}
						pt.Fill(ui.Rect{X: cx - 0.75, Y: cy + 6, W: 1.5, H: r.H/2 - 6}, nextCol, 0)
					}
					var outer, inner ui.Path
					switch {
					case isDone:
						pt.FillPath(outer.Circle(cx, cy, 5.5), p.Success)
						pt.FillPath(inner.Circle(cx, cy, 2.0), p.SurfaceRaised)
					case isFailed:
						pt.FillPath(outer.Circle(cx, cy, 7.2), p.Danger.Alpha(0.18))
						pt.FillPath(inner.Circle(cx, cy, 4.3), p.Danger)
					case isActive:
						pt.FillPath(outer.Circle(cx, cy, 7.4), p.Accent.Alpha(0.18))
						pt.FillPath(inner.Circle(cx, cy, 4.1), p.Accent)
					case isSkipped:
						pt.FillPath(outer.Circle(cx, cy, 4.0), p.TextSubtle.Alpha(0.36))
					default:
						pt.StrokePath(outer.Circle(cx, cy, 4.4), 1.4, p.BorderStrong)
					}
				})

				textCol := p.TextMuted
				weight := 450
				if isFailed {
					textCol = p.Danger
					weight = 580
				} else if isActive {
					textCol = p.Text
					weight = 600
				} else if isDone {
					textCol = p.Text.Mix(p.TextMuted, 0.22)
					weight = 480
				} else if isSkipped {
					textCol = p.TextSubtle
					weight = 430
				}
				ui.Text(c, strings.TrimSpace(step.Step)).FontSize(12.5).FontWeight(weight).
					TextColor(textCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)

				switch {
				case isDone:
					ui.Text(c, tr("Completed")).FontSize(11).FontWeight(520).TextColor(p.Success).SingleLine().Shrink(0)
				case isFailed:
					chipBg, chipBd := p.Danger.Alpha(0.09), p.Danger.Alpha(0.24)
					if p.Dark {
						chipBg, chipBd = p.Danger.Alpha(0.17), p.Danger.Alpha(0.30)
					}
					ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(chipBg).Border(1, chipBd).Children(func() {
						ui.Text(c, tr("Failed")).FontSize(10.5).FontWeight(580).TextColor(p.Danger).SingleLine()
					})
				case isActive:
					chipBg, chipBd := p.Accent.Alpha(0.10), p.Accent.Alpha(0.24)
					if p.Dark {
						chipBg, chipBd = p.Accent.Alpha(0.18), p.Accent.Alpha(0.30)
					}
					ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(chipBg).Border(1, chipBd).Children(func() {
						ui.Text(c, tr("In progress")).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
					})
				case isSkipped:
					ui.Text(c, tr("Skipped")).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				default:
					ui.Text(c, tr("Not started")).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
			})
		}
	})
}

func (s *desktop) hasVisiblePlanPulldown(v *sessionView, running bool) bool {
	if v == nil {
		return false
	}
	ps, ok := latestThreadPlan(v.history)
	if !ok || ps.TotalSteps == 0 || v.planDismissedID == ps.EntryID {
		return false
	}
	return running || !ps.AllDone || v.planCapsuleOpen
}

func (s *desktop) floatingPlanCapsule(c *ui.Context, p palette, t domain.Thread, v *sessionView, activeRun domain.Run, running bool) {
	ps, ok := latestThreadPlan(v.history)
	if !ok || ps.TotalSteps == 0 {
		return
	}
	if v.planDismissedID == ps.EntryID {
		return
	}
	if !running && ps.AllDone && !v.planCapsuleOpen {
		return
	}

	settledDone := float32(ps.DoneCount + ps.SkippedCount)
	pct := settledDone * 100 / float32(ps.TotalSteps)
	if !ps.AllDone && ps.ActiveCount > 0 {
		pct = min(float32(100), (settledDone+0.35*float32(ps.ActiveCount))*100/float32(ps.TotalSteps))
	}

	rawCount := fmt.Sprintf("%d/%d", ps.DoneCount, ps.TotalSteps)
	winW, _ := c.Size()
	// On desktop (>=840px) the 40px floating frosted session header spans y=0..40; tucking the
	// top edge at y=39 merges the hanging pull-down tab seamlessly into the header hairline.
	// On narrow viewports, the header sits outside conversation so y=0 attaches directly below it.
	topOffset := float32(39)
	if winW < 840 {
		topOffset = 0
	}

	tabTint := floatingDockGlassTint(p, v.planCapsuleOpen)
	tabBorder := floatingDockGlassBorder(p)
	tabShadow := ui.RGBA(15, 23, 42, 0.08)
	if p.Dark {
		tabShadow = ui.RGBA(0, 0, 0, 0.34)
	}

	paintProgressRibbon := func(pt *ui.Painter, r ui.Rect, shownPct float32) {
		pt.Fill(r, p.BorderSubtle.Alpha(0.35), 0)
		w := r.W * (shownPct / 100)
		if w <= 0.5 {
			return
		}
		fillR := ui.Rect{X: r.X, Y: r.Y, W: w, H: r.H}
		switch {
		case ps.AllDone:
			pt.Fill(fillR, p.Success.Alpha(0.88), 0)
		case ps.FailedCount > 0:
			pt.FillGradient(fillR, ui.LinearGradient{
				Angle: 90,
				Stops: []ui.GradientStop{
					{Color: p.Accent.Alpha(0.85), At: 0},
					{Color: p.Danger.Alpha(0.88), At: 1},
				},
			}, 0)
		case p.Spring:
			pt.FillGradient(fillR, ui.LinearGradient{
				Angle: 90,
				Stops: []ui.GradientStop{
					{Color: ui.Hex("#248F83").Alpha(0.88), At: 0},
					{Color: ui.Hex("#CBB27D").Alpha(0.92), At: 1},
				},
			}, 0)
		case p.Nebula:
			pt.FillGradient(fillR, ui.LinearGradient{
				Angle: 90,
				Stops: []ui.GradientStop{
					{Color: p.SendGrad[0], At: 0},
					{Color: p.SendGrad[1], At: 1},
				},
			}, 0)
		default:
			pt.Fill(fillR, p.Accent.Alpha(0.90), 0)
		}
	}

	countCol := p.Text
	if ps.AllDone {
		countCol = p.Success
	} else if ps.FailedCount > 0 {
		countCol = p.Danger
	}

	ui.Row(c.Key("plan-track-wrap-" + t.ID)).Absolute().Top(topOffset).Left(0).Right(0).
		Justify(ui.Center).PassThrough().Children(func() {
		trigger := ui.ButtonBase(c.Key("plan-track-trigger-"+t.ID)).Label(s.tr("Execution track")+" "+rawCount).
			Height(24).Padding(0, 10, 2, 9).Gap(5.5).AlignItems(ui.Center).
			Radius(0, 0, 10, 10).BorderWidth(0, 1, 1, 1).BorderColor(tabBorder).Clip().
			Shadow(0, 4, 14, 0, tabShadow).Cursor(ui.CursorPointer).
			Transition(motion.Toward(motion.Popup(), motion.Bottom))

		activeTint := tabTint
		if trigger.Hovered() || v.planCapsuleOpen {
			activeTint = floatingDockGlassTint(p, true)
			trigger.BorderColor(p.BorderStrong)
		}
		trigger.Material(liquidPillMaterial(p, activeTint, frostedOpaqueFallback(activeTint), true, s.themeWave.active))

		reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
		openTarget := boolToF32(v.planCapsuleOpen)
		var openProg float32
		if reduceMotion {
			openProg = trigger.Jump("plan-open", openTarget)
		} else {
			openProg = trigger.AnimateTo("plan-open", openTarget, ui.Animation{Duration: 180 * time.Millisecond, Ease: motion.SoftEase})
		}
		shownTabPct := trigger.AnimateTo("plan-tab-pct", pct, hudRibbonAnim)
		trigger.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			paintProgressRibbon(pt, ui.Rect{X: r.X, Y: r.Y + r.H - 2, W: r.W, H: 2}, shownTabPct)
		})

		trigger.Children(func() {
			orbitalStatusNode(c, "plan-orbit-"+t.ID, 13, running && !ps.AllDone, ps.AllDone, modelBrandSlug(t.Runtime, s.effectiveThreadModel(t)), p.Dark, p.Accent, p.Success, p.TextSubtle)
			ui.Text(c, rawCount).FontSize(11.5).FontWeight(620).FontFeatures("tnum").
				TextColor(countCol).SingleLine()
			chevCol := p.IconMuted
			if trigger.Hovered() || v.planCapsuleOpen {
				chevCol = p.Text
			}
			ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(chevCol).Shrink(0).Rotate(180 * openProg)
		}).OnClick(func() {
			v.planCapsuleOpen = !v.planCapsuleOpen
			if v.planCapsuleOpen {
				s.statsPopOpen = false
				s.contextPopOpen = false
			}
		})

		ui.PopoverBase(c.Key("plan-track-pop-"+t.ID), trigger, &v.planCapsuleOpen, func(panel ui.Element) {
			popW := min(float32(520), max(float32(300), winW-32))
			panel.AttachTo(trigger, ui.AnchorBottom, ui.AnchorTop).Margin(6, 0, 0, 0).AttachedOrigin()
			panel.Width(popW).Radius(14).
				Material(liquidDropdownMaterial(p, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).
				Shadow(0, 14, 36, 0, liquidGlassShadow(p)).
				Clip().TextColor(p.Text).
				Transition(motion.Toward(motion.Popup(), motion.Bottom))

			panel.Children(func() {
				ui.Column(c).FillWidth().Children(func() {
					// Dropdown header: progress badge + Esc hint + collapse button
					ui.Row(c).FillWidth().Height(38).Padding(0, 12).Gap(8).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.65)).Children(func() {
						orbitalStatusNode(c, "plan-pop-orbit-"+t.ID, 16, running && !ps.AllDone, ps.AllDone, modelBrandSlug(t.Runtime, s.effectiveThreadModel(t)), p.Dark, p.Accent, p.Success, p.TextSubtle)
						planProgressBadges(c, p, s.tr("Plan track"), ps.DoneCount, ps.TotalSteps, ps.FailedCount, ps.SkippedCount, ps.AllDone, s.isZH())
						ui.Spacer(c)
						ui.Row(c).Height(20).Padding(0, 6).Radius(6).AlignItems(ui.Center).Shrink(0).
							Background(settingsGlassTint(p, 0.50, 0.34)).Border(1, settingsGlassCardBorder(p)).Children(func() {
							ui.Text(c, "Esc").Font(p.CodeFont).FontSize(9.5).FontWeight(540).TextColor(p.TextSubtle).SingleLine()
						})
						closeBtn := ui.ButtonBase(c.Key("plan-pop-collapse-" + t.ID)).Label(s.tr("Collapse")).
							Cursor(ui.CursorPointer)
						closeBtn.Children(func() {
							planExpandTogglePill(c, p, true, 1, closeBtn.Hovered(), s.tr)
						}).OnClick(func() {
							v.planCapsuleOpen = false
						})
					})

					// Scrollable checklist of all task names
					ui.Scroll(c.Key("plan-track-scroll-" + t.ID)).MaxHeight(300).FillWidth().Children(func() {
						ui.Column(c).FillWidth().Padding(6, 10, 10, 10).Gap(4).Children(func() {
							if ps.Plan.Explanation != "" {
								ui.Text(c, ps.Plan.Explanation).FontSize(12).LineHeight(1.45).
									TextColor(p.TextMuted).Padding(2, 10, 4, 10).Selectable()
							}
							renderPlanStepRail(c, p, "track-step", ps.Plan.Steps, s.tr)
						})
					})

					// Luminous progress hairline anchored cleanly along the dropdown's bottom edge
					ribbon := ui.Box(c.Key("plan-ribbon-" + t.ID)).FillWidth().Height(2.5)
					shownPct := ribbon.AnimateTo("ribbon-pct", pct, hudRibbonAnim)
					ribbon.Draw(func(pt *ui.Painter, r ui.Rect) {
						paintProgressRibbon(pt, r, shownPct)
					})
				})
			})
		})
	})
}
