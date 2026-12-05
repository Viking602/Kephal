package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/ui/kubai"
	"kephal/internal/domain"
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

type sessionPlanCache struct {
	historyRevision uint64
	state           latestPlanState
	valid           bool
}

func (s *desktop) sessionPlan(v *sessionView) (latestPlanState, bool) {
	cache := &v.planCache
	if s.win == nil || !cache.valid || (cache.historyRevision != v.historyRevision && !v.onlyStreamContentChangedSince(cache.historyRevision)) {
		cache.state, _ = latestThreadPlan(v.history)
		cache.valid = true
	}
	cache.historyRevision = v.historyRevision
	return cache.state, cache.state.TotalSteps > 0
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
		ui.Icon(c, kubai.ChevronDown()).FontSize(12).TextColor(iconCol).Shrink(0).Rotate(180 * prog)
	})
}

// renderPlanStepRail draws the unified Kephal vertical orbital rail checklist with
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
				if isFailed {
					textCol = p.Danger
				} else if isActive {
					textCol = p.Text
				} else if isDone {
					textCol = p.Text.Mix(p.TextMuted, 0.22)
				} else if isSkipped {
					textCol = p.TextSubtle
				}
				ui.Text(c, strings.TrimSpace(step.Step)).FontSize(12.5).FontWeight(450).TextColor(textCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)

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
	ps, ok := s.sessionPlan(v)
	if !ok || ps.TotalSteps == 0 || v.planDismissedID == ps.EntryID {
		return false
	}
	return running || !ps.AllDone || v.planCapsuleOpen
}

type planPulldownState struct {
	measuredH    float32
	dragActive   bool
	dragMoved    bool
	dragStartH   float32
	dragRawH     float32
	lastDragEnd  time.Time
	lastVelocity float32
	useSpringVel bool
}

func (s *desktop) floatingPlanCapsule(c *ui.Context, p palette, t domain.Thread, v *sessionView, activeRun domain.Run, running bool) {
	ps, ok := s.sessionPlan(v)
	if !ok || ps.TotalSteps == 0 {
		return
	}
	if v.planDismissedID == ps.EntryID {
		return
	}
	if !running && ps.AllDone && !v.planCapsuleOpen {
		return
	}

	rawCount := fmt.Sprintf("%d/%d", ps.DoneCount, ps.TotalSteps)
	winW, _ := c.Size()
	// The session header sits directly above conversation on both desktop and narrow
	// viewports, so y=0 attaches the hanging pull-down shade flush beneath the hairline.
	topOffset := float32(0)

	tabTint := floatingDockGlassTint(p, v.planCapsuleOpen)
	tabBorder := floatingDockGlassBorder(p)
	tabShadow := ui.RGBA(15, 23, 42, 0.08)
	if p.Dark {
		tabShadow = ui.RGBA(0, 0, 0, 0.34)
	}

	countCol := p.Text
	if ps.AllDone {
		countCol = p.Success
	} else if ps.FailedCount > 0 {
		countCol = p.Danger
	}

	// Transparent click-outside scrim while open so clicking anywhere on the timeline
	// smoothly rolls the pull-down shade back up into the top header.
	if v.planCapsuleOpen {
		ui.Box(c.Key("plan-track-scrim-" + t.ID)).Absolute().Fill().
			OnClick(func() { v.planCapsuleOpen = false })
	}

	popW := min(float32(520), max(float32(300), winW-32))
	explEst := float32(0)
	if ps.Plan.Explanation != "" {
		explEst = 28
	}
	estSheetH := float32(38) + min(float32(300), float32(len(ps.Plan.Steps)*36)+18+explEst)

	wrap := ui.Column(c.Key("plan-track-wrap-" + t.ID)).Absolute().Top(topOffset).Left(0).Right(0).
		AlignItems(ui.Center).PassThrough()
	st := ui.Local(wrap, "plan-pulldown-st", func() planPulldownState { return planPulldownState{} })
	sheetH := st.measuredH
	if sheetH <= 0 {
		sheetH = estSheetH
	}

	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	dragging := st.dragActive && st.dragMoved
	openTarget := boolToF32(v.planCapsuleOpen)

	var prog float32
	if dragging {
		ratio := st.dragRawH / max(sheetH, 1)
		switch {
		case ratio < 0:
			ratio = 0
		case ratio > 1:
			// Gentle rubber-band overscroll past the fully pulled-down position.
			ratio = 1 + min(float32(0.06), (ratio-1)*0.22)
		}
		prog = wrap.Jump("plan-pull-prog", ratio)
	} else if reduceMotion {
		st.useSpringVel = false
		prog = wrap.Jump("plan-pull-prog", openTarget)
	} else {
		vel := float32(0)
		if st.useSpringVel {
			vel = st.lastVelocity
			st.useSpringVel = false
		}
		anim := ui.Animation{Spring: ui.SpringOptions{Duration: 280 * time.Millisecond, Bounce: 0.04, Velocity: vel}}
		if !v.planCapsuleOpen {
			anim = ui.Animation{Spring: ui.SpringOptions{Duration: 220 * time.Millisecond, Bounce: 0, Velocity: vel}}
		}
		prog = wrap.AnimateTo("plan-pull-prog", openTarget, anim)
	}

	showSheet := v.planCapsuleOpen || prog > 0.002 || dragging
	clampedProg := clamp01(prog)

	wrap.Children(func() {
		// 1. Pull-down curtain sheet: unrolls straight down from underneath the top header,
		//    carrying the pull-tab handle along its bottom center edge (no bottom progress bar).
		if showSheet {
			clipH := max(float32(0), sheetH*prog)
			clip := ui.Column(c.Key("plan-sheet-clip-"+t.ID)).Width(popW).Shrink(0)
			isAnimatingOrDragging := dragging || prog < 0.998 || prog > 1.002
			if isAnimatingOrDragging {
				clip.ClipY().Height(clipH).Radius(0, 0, 14, 14)
				if clampedProg > 0.02 {
					clip.Shadow(0, 12, 30, 0, liquidGlassShadow(p).Alpha(clampedProg))
				}
			}

			var sheet ui.Element
			clip.Children(func() {
				sheet = ui.Column(c.Key("plan-track-sheet-"+t.ID)).Width(popW).Shrink(0).
					Radius(0, 0, 14, 14).
					Material(liquidDropdownMaterial(p, s.themeWave.active)).
					BorderWidth(0, 1, 1, 1).BorderColor(liquidGlassBorder(p)).
					Clip().TextColor(p.Text)
				if !isAnimatingOrDragging {
					sheet.Shadow(0, 12, 30, 0, liquidGlassShadow(p))
				} else {
					// Roll-down shade physics: bottom of sheet emerges from the top slot first
					// as it slides smoothly downward behind the clip boundary.
					rollOffset := -(1 - clampedProg) * sheetH
					sheet.Translate(0, rollOffset).Opacity(clamp01(clampedProg * 3.5))
				}

				sheet.Children(func() {
					// Header strip: clickable progress badge (collapses on click) + Esc hint + collapse pill
					ui.Row(c).FillWidth().Height(38).Padding(0, 12).Gap(8).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.65)).Children(func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Cursor(ui.CursorPointer).OnClick(func() {
							v.planCapsuleOpen = false
						}).Children(func() {
							orbitalStatusNode(c, "plan-pop-orbit-"+t.ID, 16, running && !ps.AllDone, ps.AllDone, p)
							planProgressBadges(c, p, s.tr("Task progress"), ps.DoneCount, ps.TotalSteps, ps.FailedCount, ps.SkippedCount, ps.AllDone, s.isZH())
						})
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

					// Scrollable checklist of all task names (no bottom progress ribbon)
					ui.Scroll(c.Key("plan-track-scroll-" + t.ID)).MaxHeight(300).FillWidth().ScrollbarInsets(4, 0, 6, 0).Children(func() {
						ui.Column(c).FillWidth().Padding(6, scrollbarGutter, 12, 10).Gap(4).Children(func() {
							if ps.Plan.Explanation != "" {
								ui.Text(c, ps.Plan.Explanation).FontSize(12).LineHeight(1.45).
									TextColor(p.TextMuted).Padding(2, 10, 4, 10).Selectable()
							}
							renderPlanStepRail(c, p, "track-step", ps.Plan.Steps, s.tr)
						})
					})
				})
			})
			if bh := sheet.Bounds().H; bh > 0 {
				st.measuredH = bh
			}
		}

		// 2. Hanging pull-down tab handle: rides directly attached to the bottom center edge
		//    of the unrolling curtain, supporting both click-to-pull-down and direct mouse drag.
		trigger := ui.ButtonBase(c.Key("plan-track-trigger-"+t.ID)).Label(s.tr("Task progress")+" "+rawCount).
			Height(24).Padding(0, 10, 0, 9).Gap(5.5).AlignItems(ui.Center).Shrink(0).
			Radius(0, 0, 10, 10).BorderWidth(0, 1, 1, 1).BorderColor(tabBorder).Clip().
			Shadow(0, 4, 14, 0, tabShadow).Cursor(ui.CursorPointer)
		if showSheet && clampedProg > 0.02 {
			// Overlap 1px with the sheet's bottom border so handle & drawer fuse seamlessly.
			trigger.Margin(-1, 0, 0, 0)
		}

		activeTint := tabTint
		if trigger.Hovered() || v.planCapsuleOpen || dragging {
			activeTint = floatingDockGlassTint(p, true)
			trigger.BorderColor(p.BorderStrong)
		}
		trigger.Material(liquidPillMaterial(p, activeTint, frostedOpaqueFallback(activeTint), true, false))

		// Interactive pull-down / pull-up drag gesture on the handle
		_, dy, held := trigger.Dragged()
		_, vy, ended := trigger.DragEnded()
		canceled := trigger.PressCanceled()
		now := c.Now()
		if held {
			if !st.dragActive {
				st.dragActive = true
				st.dragMoved = false
				st.dragStartH = clampedProg * sheetH
				st.dragRawH = st.dragStartH
			}
			if dy != 0 {
				st.dragRawH += dy
				if delta := st.dragRawH - st.dragStartH; delta > 3 || delta < -3 {
					st.dragMoved = true
				}
				if st.dragMoved {
					c.AnimationFrame()
				}
			}
		} else if st.dragActive || ended || canceled {
			if st.dragActive && st.dragMoved && !canceled {
				wasOpen := v.planCapsuleOpen
				switch {
				case vy > 220:
					v.planCapsuleOpen = true
				case vy < -220:
					v.planCapsuleOpen = false
				case !wasOpen:
					v.planCapsuleOpen = st.dragRawH >= sheetH*0.24
				default:
					v.planCapsuleOpen = st.dragRawH > sheetH*0.76
				}
				if v.planCapsuleOpen {
					s.statsPopOpen = false
					s.contextPopOpen = false
				}
				st.lastVelocity = vy / max(sheetH, 1)
				st.useSpringVel = true
				st.lastDragEnd = now
				c.AnimationFrame()
			}
			st.dragActive = false
			st.dragMoved = false
		}

		trigger.Children(func() {
			orbitalStatusNode(c, "plan-orbit-"+t.ID, 13, running && !ps.AllDone, ps.AllDone, p)
			ui.Text(c, rawCount).FontSize(11.5).FontWeight(560).FontFeatures("tnum").
				TextColor(countCol).SingleLine()
			chevCol := p.IconMuted
			if trigger.Hovered() || v.planCapsuleOpen || dragging {
				chevCol = p.Text
			}
			ui.Icon(c, kubai.ChevronDown()).FontSize(11.5).TextColor(chevCol).Shrink(0).Rotate(180 * clampedProg)
		}).OnClick(func() {
			if !st.lastDragEnd.IsZero() && now.Sub(st.lastDragEnd) < 120*time.Millisecond {
				return
			}
			v.planCapsuleOpen = !v.planCapsuleOpen
			if v.planCapsuleOpen {
				s.statsPopOpen = false
				s.contextPopOpen = false
			}
		})
	})
}
