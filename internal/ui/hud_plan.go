package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// ============================================================================
// 2. Floating Execution Track Dock (Smooth Accordion + Bottom Ribbon, Zero Blur Stack)
// ============================================================================

type hudFloatValue interface {
	float32 | func() float32 | *ui.Animated | *ui.Signal[float32] | *ui.Memo[float32]
}

func readHUDFloat[F hudFloatValue](v F) float32 {
	switch x := any(v).(type) {
	case float32:
		return x
	case func() float32:
		if x != nil {
			return x()
		}
	case *ui.Animated:
		if x != nil {
			return x.Get()
		}
	case *ui.Signal[float32]:
		if x != nil {
			return x.Get()
		}
	case *ui.Memo[float32]:
		if x != nil {
			return x.Get()
		}
	}
	return 0
}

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
func planProgressBadges[P paletteValue](pal P, prefix string, done, total, failed, skipped int, allDone, isZH bool) {
	countLabel := fmt.Sprintf("%d/%d", done, total)
	if prefix != "" {
		countLabel = prefix + " " + countLabel
	}
	ui.Row().Style(
		style.Height(22), style.Padding(0, 8), style.Radius(999), style.Align(style.Center), style.NoShrink(true),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := readPalette(pal)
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
			return style.Of(style.Background(mainBg), style.BorderColor(mainBd))
		}),
	).Children(func() {
		ui.Text(countLabel).Style(
			style.FontSize(11), style.FontWeight(600), style.FontFeatures("tnum"), style.SingleLine(true),
			style.TextColor(func() style.Color {
				p := readPalette(pal)
				if allDone {
					return p.Success
				}
				return p.Accent
			}),
		)
	})

	if failed > 0 {
		failText := fmt.Sprintf("%d failed", failed)
		if isZH {
			failText = fmt.Sprintf("%d 失败", failed)
		}
		ui.Row().Style(
			style.Height(22), style.Padding(0, 7.5), style.Gap(5), style.Radius(999), style.Align(style.Center), style.NoShrink(true),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := readPalette(pal)
				failBg := p.Danger.Alpha(0.085)
				failBd := p.Danger.Alpha(0.22)
				if p.Dark {
					failBg = p.Danger.Alpha(0.16)
					failBd = p.Danger.Alpha(0.28)
				}
				return style.Of(style.Background(failBg), style.BorderColor(failBd))
			}),
		).Children(func() {
			ui.Box().Style(
				style.Width(5.5), style.Height(5.5), style.Radius(999), style.NoShrink(true),
				style.Background(func() style.Color { return readPalette(pal).Danger }),
			)
			ui.Text(failText).Style(
				style.FontSize(11), style.FontWeight(580), style.FontFeatures("tnum"), style.SingleLine(true),
				style.TextColor(func() style.Color { return readPalette(pal).Danger }),
			)
		})
	} else if skipped > 0 {
		skipText := fmt.Sprintf("%d skipped", skipped)
		if isZH {
			skipText = fmt.Sprintf("%d 跳过", skipped)
		}
		ui.Row().Style(
			style.Height(22), style.Padding(0, 7.5), style.Radius(999), style.Align(style.Center), style.NoShrink(true),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := readPalette(pal)
				return style.Of(
					style.Background(settingsGlassTint(p, 0.46, 0.32)),
					style.BorderColor(settingsGlassCardBorder(p)),
				)
			}),
		).Children(func() {
			ui.Text(skipText).Style(
				style.FontSize(11), style.FontWeight(540), style.FontFeatures("tnum"), style.SingleLine(true),
				style.TextColor(func() style.Color { return readPalette(pal).TextMuted }),
			)
		})
	}
}

// planExpandTogglePill renders an unmistakable translucent glass expand/collapse affordance
// inside plan card headers (downward chevron rotates smoothly to upward when expanded).
func planExpandTogglePill[P paletteValue, B1, B2 ui.BoolValue, F hudFloatValue](
	pal P, expanded B1, prog F, parentHovered B2, tr func(string) string,
) {
	ui.Row().Style(
		style.Height(23), style.Padding(0, 7, 0, 8.5), style.Gap(3.5), style.Radius(999),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := readPalette(pal)
			if readBool(parentHovered) {
				return style.Of(
					style.Background(settingsGlassHoverBg(p)),
					style.BorderColor(settingsGlassHoverBorder(p)),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(settingsGlassTint(p, 0.56, 0.36)),
				style.BorderColor(settingsGlassCardBorder(p)),
				p.TransitionAttr,
			)
		}),
	).Children(func() {
		ui.Text(func() string {
			if readBool(expanded) {
				return tr("Collapse")
			}
			return tr("Expand")
		}).Style(
			style.FontSize(11), style.FontWeight(550), style.SingleLine(true),
			style.TextColor(func() style.Color {
				p := readPalette(pal)
				if readBool(parentHovered) {
					return p.Text
				}
				return p.TextMuted
			}),
		)
		ui.Icon(kubai.ChevronDown()).Style(
			style.FontSize(12), style.NoShrink(true),
			style.TextColor(func() style.Color {
				p := readPalette(pal)
				if readBool(parentHovered) {
					return p.Text
				}
				return p.IconMuted
			}),
			ui.LivePose(func() style.Transform {
				return style.Transform{Rotate: 180 * readHUDFloat(prog)}
			}),
		)
	})
}

// renderPlanStepRail draws the unified Kephal vertical orbital rail checklist with
// crystalline inset translucent glass capsules for active/failed steps and zero rail breaks.
func renderPlanStepRail[P paletteValue](pal P, keyPrefix string, steps []parsedPlanStep, tr func(string) string) {
	_, staticPal := any(pal).(palette)
	ui.Column().Style(style.Width(style.Fill), style.Gap(0)).Children(func() {
		for idx, step := range steps {
			st := normalizeUIPlanStepStatus(step.Status)
			isDone := st == "completed"
			isActive := st == "inProgress"
			isFailed := st == "failed"
			isSkipped := st == "skipped"
			isLast := idx == len(steps)-1
			isFirst := idx == 0

			row := ui.Row().Key(fmt.Sprintf("%s-%d", keyPrefix, idx)).
				Style(style.Width(style.Fill), style.Height(36), style.Padding(0, 10), style.Align(style.Center), style.Gap(10))

			// Inset crystalline glass capsule (2px top/bottom inset leaves a crisp 4px visual
			// breather between parallel active steps while keeping the vertical rail continuous).
			if isActive || isFailed {
				if !staticPal {
					ui.Effect(func() {
						_ = readPalette(pal)
						row.Repaint()
					})
				}
				row.Draw(func(pt *ui.Painter, r ui.Rect) {
					p := ui.Untrack(func() palette { return readPalette(pal) })
					var capBg, capBd style.Color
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
							capBg = style.Hex("#FFFFFF").Alpha(scaleGlassTint(0.62, p.GlassLevel))
							capBd = p.Accent.Alpha(0.24)
						}
					}
					capR := ui.Rect{X: r.X, Y: r.Y + 2, W: r.W, H: r.H - 4}
					pt.Fill(capR, capBg, 10)
					pt.Border(capR, capBd, 1, 10)
				})
			}

			row.Children(func() {
				// Connected vertical orbital rail + status node (100% continuous across rows)
				nodeBox := ui.Box().Style(style.Width(18), style.Height(36), style.NoShrink(true))
				if !staticPal {
					ui.Effect(func() {
						_ = readPalette(pal)
						nodeBox.Repaint()
					})
				}
				nodeBox.Draw(func(pt *ui.Painter, r ui.Rect) {
					p := ui.Untrack(func() palette { return readPalette(pal) })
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

				ui.Text(strings.TrimSpace(step.Step)).Style(
					style.FontSize(12.5), style.FontWeight(450),
					style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
					style.TextColor(func() style.Color {
						p := readPalette(pal)
						if isFailed {
							return p.Danger
						}
						if isActive {
							return p.Text
						}
						if isDone {
							return p.Text.Mix(p.TextMuted, 0.22)
						}
						if isSkipped {
							return p.TextSubtle
						}
						return p.TextMuted
					}),
				)

				switch {
				case isDone:
					ui.Text(tr("Completed")).Style(
						style.FontSize(11), style.FontWeight(520), style.SingleLine(true), style.NoShrink(true),
						style.TextColor(func() style.Color { return readPalette(pal).Success }),
					)
				case isFailed:
					ui.Row().Style(
						style.Height(20), style.Padding(0, 8), style.Radius(999), style.Align(style.Center), style.NoShrink(true),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := readPalette(pal)
							chipBg, chipBd := p.Danger.Alpha(0.09), p.Danger.Alpha(0.24)
							if p.Dark {
								chipBg, chipBd = p.Danger.Alpha(0.17), p.Danger.Alpha(0.30)
							}
							return style.Of(style.Background(chipBg), style.BorderColor(chipBd))
						}),
					).Children(func() {
						ui.Text(tr("Failed")).Style(
							style.FontSize(10.5), style.FontWeight(580), style.SingleLine(true),
							style.TextColor(func() style.Color { return readPalette(pal).Danger }),
						)
					})
				case isActive:
					ui.Row().Style(
						style.Height(20), style.Padding(0, 8), style.Radius(999), style.Align(style.Center), style.NoShrink(true),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := readPalette(pal)
							chipBg, chipBd := p.Accent.Alpha(0.10), p.Accent.Alpha(0.24)
							if p.Dark {
								chipBg, chipBd = p.Accent.Alpha(0.18), p.Accent.Alpha(0.30)
							}
							return style.Of(style.Background(chipBg), style.BorderColor(chipBd))
						}),
					).Children(func() {
						ui.Text(tr("In progress")).Style(
							style.FontSize(10.5), style.FontWeight(580), style.SingleLine(true),
							style.TextColor(func() style.Color { return readPalette(pal).Accent }),
						)
					})
				case isSkipped:
					ui.Text(tr("Skipped")).Style(
						style.FontSize(11), style.SingleLine(true), style.NoShrink(true),
						style.TextColor(func() style.Color { return readPalette(pal).TextSubtle }),
					)
				default:
					ui.Text(tr("Not started")).Style(
						style.FontSize(11), style.SingleLine(true), style.NoShrink(true),
						style.TextColor(func() style.Color { return readPalette(pal).TextSubtle }),
					)
				}
			})
		}
	})
}

func (s *desktop) hasVisiblePlanPulldown(v *sessionView, running bool) bool {
	if v == nil {
		return false
	}
	vrx := v.rxInit()
	_ = vrx.historyRev.Get()
	ps, ok := s.sessionPlan(v)
	if !ok || ps.TotalSteps == 0 || v.planDismissedID == ps.EntryID {
		return false
	}
	return running || !ps.AllDone || vrx.planCapsuleOpen.Get()
}

type floatingPlanSnapshot struct {
	ps      latestPlanState
	running bool
	visible bool
}

func (s *desktop) floatingPlanCapsule(t domain.Thread, v *sessionView) {
	if v == nil {
		return
	}
	rx := s.rxInit()
	vrx := v.rxInit()

	planSnap := ui.NewMemoFunc(func() floatingPlanSnapshot {
		_ = vrx.historyRev.Get()
		_ = rx.runsRev.Get()
		open := vrx.planCapsuleOpen.Get()
		ps, ok := s.sessionPlan(v)
		if !ok || ps.TotalSteps == 0 || v.planDismissedID == ps.EntryID {
			return floatingPlanSnapshot{}
		}
		_, running := s.active(t.ID)
		if !running && ps.AllDone && !open {
			return floatingPlanSnapshot{}
		}
		return floatingPlanSnapshot{ps: ps, running: running, visible: true}
	}, nil)

	ui.Show(func() bool { return planSnap.Get().visible }, func() {
		c := ui.Current()
		measuredH := ui.NewSignal[float32](0)
		dragging := ui.NewSignal(false)
		dragMoved := ui.NewSignal(false)
		triggerHovered := ui.NewSignal(false)

		var (
			dragStartH   float32
			dragRawH     float32
			lastWinY     float32
			lastMoveAt   time.Time
			lastVelY     float32
			lastDragEnd  time.Time
			useSpringVel bool
		)

		estSheetH := func() float32 {
			st := planSnap.Get()
			explEst := float32(0)
			if st.ps.Plan.Explanation != "" {
				explEst = 28
			}
			return float32(38) + min(float32(300), float32(len(st.ps.Plan.Steps)*36)+18+explEst)
		}
		sheetH := func() float32 {
			if mh := measuredH.Get(); mh > 0 {
				return mh
			}
			return estSheetH()
		}
		sheetHPeek := func() float32 {
			if mh := measuredH.Peek(); mh > 0 {
				return mh
			}
			return ui.Untrack(estSheetH)
		}

		initOpen := boolToF32(vrx.planCapsuleOpen.Peek())
		prog := ui.NewAnimated(initOpen, ui.Animation{
			Spring: ui.SpringOptions{Duration: 280 * time.Millisecond, Bounce: 0.04},
		})

		animateToOpen := func(isOpen bool, vel float32) {
			target := boolToF32(isOpen)
			if s.reduceMotionPeek() || s.themeWaveActivePeek() {
				prog.Jump(target)
				return
			}
			anim := ui.Animation{Spring: ui.SpringOptions{Duration: 280 * time.Millisecond, Bounce: 0.04, Velocity: vel}}
			if !isOpen {
				anim = ui.Animation{Spring: ui.SpringOptions{Duration: 220 * time.Millisecond, Bounce: 0, Velocity: vel}}
			}
			prog.Animate(target, anim)
		}

		watchInit := false
		ui.Watch(vrx.planCapsuleOpen.Get, func(isOpen, _ bool) {
			if !watchInit {
				watchInit = true
				return
			}
			if dragging.Peek() && dragMoved.Peek() {
				return
			}
			vel := float32(0)
			if useSpringVel {
				vel = lastVelY / max(sheetHPeek(), 1)
				useSpringVel = false
			}
			animateToOpen(isOpen, vel)
		})

		popW := func() float32 {
			winW := float32(960)
			if sz := c.Size().Get(); sz.Width > 0 {
				winW = sz.Width
			}
			return min(float32(520), max(float32(300), winW-32))
		}

		// Transparent click-outside scrim while open so clicking anywhere on the timeline
		// smoothly rolls the pull-down shade back up into the top header.
		ui.Show(vrx.planCapsuleOpen.Get, func() {
			ui.Box().Key("plan-track-scrim-"+t.ID).Style(
				style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill),
			).OnClick(func() {
				v.setPlanCapsuleOpen(false)
			})
		})

		isDragging := func() bool { return dragging.Get() && dragMoved.Get() }
		showSheet := func() bool {
			return vrx.planCapsuleOpen.Get() || prog.Get() > 0.002 || isDragging()
		}

		// The session header sits directly above conversation on both desktop and narrow
		// viewports, so y=0 attaches the hanging pull-down shade flush beneath the hairline.
		wrap := ui.Column().Key("plan-track-wrap-"+t.ID).Style(
			style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0), style.Align(style.Center),
		).PassThrough(true)

		wrap.Children(func() {
			// 1. Pull-down curtain sheet: unrolls straight down from underneath the top header,
			//    carrying the pull-tab handle along its bottom center edge (no bottom progress bar).
			ui.Show(showSheet, func() {
				clip := ui.Column().Key("plan-sheet-clip-"+t.ID).Style(
					style.NoShrink(true),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						w := popW()
						pr := prog.Get()
						sh := sheetH()
						isAnim := isDragging() || pr < 0.998 || pr > 1.002
						if !isAnim {
							return style.Width(w)
						}
						clipH := max(float32(0), sh*pr)
						clamped := clamp01(pr)
						attrs := []style.Attr{
							style.Width(w),
							style.Overflow(style.ClipY),
							style.Height(clipH),
							style.Radius(0, 0, 14, 14),
						}
						if clamped > 0.02 {
							attrs = append(attrs, style.Shadow(style.BoxShadow{
								X: 0, Y: 12, Blur: 30, Spread: 0,
								Color: liquidGlassShadow(p).Alpha(clamped),
							}))
						}
						return style.Of(attrs...)
					}),
				)

				clip.Children(func() {
					sheet := ui.Column().Key("plan-track-sheet-"+t.ID).Style(
						style.NoShrink(true),
						style.Overflow(style.Clip),
						style.BorderWidth(0, 1, 1, 1),
						style.Radius(0, 0, 14, 14),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							w := popW()
							pr := prog.Get()
							isAnim := isDragging() || pr < 0.998 || pr > 1.002
							attrs := []style.Attr{
								style.Width(w),
								style.BorderColor(liquidGlassBorder(p)),
								style.TextColor(p.Text),
							}
							if !isAnim {
								attrs = append(attrs, style.Shadow(style.BoxShadow{
									X: 0, Y: 12, Blur: 30, Spread: 0,
									Color: liquidGlassShadow(p),
								}))
							}
							return style.Of(attrs...)
						}),
						ui.LivePose(func() style.Transform {
							pr := prog.Get()
							isAnim := isDragging() || pr < 0.998 || pr > 1.002
							if !isAnim {
								return style.Transform{}
							}
							// Roll-down shade physics: bottom of sheet emerges from the top slot first
							// as it slides smoothly downward behind the clip boundary.
							return style.Transform{Y: -(1 - clamp01(pr)) * sheetH()}
						}),
						ui.LiveOpacity(func() float32 {
							pr := prog.Get()
							isAnim := isDragging() || pr < 0.998 || pr > 1.002
							if !isAnim {
								return 1
							}
							return clamp01(clamp01(pr) * 3.5)
						}),
					).MaterialFunc(func() ui.Material {
						return liquidDropdownMaterial(s.pal(), false)
					})

					sheetSz := sheet.Size()
					ui.Watch(sheetSz.Get, func(sz, _ ui.Size) {
						if sz.Height > 0 {
							measuredH.Set(sz.Height)
						}
					})

					sheet.Children(func() {
						// Header strip: clickable progress badge (collapses on click) + Esc hint + collapse pill
						ui.Row().Style(
							style.Width(style.Fill), style.Height(38), style.Padding(0, 12), style.Gap(8),
							style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
							style.BorderColor(func() style.Color { return s.pal().BorderSubtle.Alpha(0.65) }),
						).Children(func() {
							ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Cursor(style.CursorPointer)).OnClick(func() {
								v.setPlanCapsuleOpen(false)
							}).Children(func() {
								orbitalStatusNode(
									"plan-pop-orbit-"+t.ID, 16,
									func() bool { st := planSnap.Get(); return st.running && !st.ps.AllDone },
									func() bool { return planSnap.Get().ps.AllDone },
									s.pal,
								)
								ui.Dynamic(func() {
									_ = rx.language.Get()
									st := planSnap.Get()
									planProgressBadges(s.pal, s.tr("Task progress"), st.ps.DoneCount, st.ps.TotalSteps, st.ps.FailedCount, st.ps.SkippedCount, st.ps.AllDone, s.isZH())
								})
							})
							ui.Spacer()
							ui.Row().Style(
								style.Height(20), style.Padding(0, 6), style.Radius(6), style.Align(style.Center), style.NoShrink(true),
								style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.Background(settingsGlassTint(p, 0.50, 0.34)),
										style.BorderColor(settingsGlassCardBorder(p)),
									)
								}),
							).Children(func() {
								ui.Text("Esc").Style(
									style.FontSize(9.5), style.FontWeight(540), style.SingleLine(true),
									style.Font(func() string { return s.pal().CodeFont }),
									style.TextColor(func() style.Color { return s.pal().TextSubtle }),
								)
							})
							closeHovered := ui.NewSignal(false)
							closeBtn := ui.ButtonBase().Key("plan-pop-collapse-" + t.ID).Label(s.trSig("Collapse")).
								Style(style.Cursor(style.CursorPointer))
							closeBtn.OnHover(func(in bool) { closeHovered.Set(in) })
							closeBtn.Children(func() {
								planExpandTogglePill(s.pal, true, float32(1), closeHovered.Get, s.tr)
							}).OnClick(func() {
								v.setPlanCapsuleOpen(false)
							})
						})

						// Scrollable checklist of all task names (no bottom progress ribbon)
						ui.ScrollView().Key("plan-track-scroll-"+t.ID).Style(
							style.MaxHeight(300), style.Width(style.Fill),
						).ScrollbarInsets(style.Pad(4, 0, 6, 0)).Children(func() {
							ui.Column().Style(style.Width(style.Fill), style.Padding(6, scrollbarGutter, 12, 10), style.Gap(4)).Children(func() {
								ui.Dynamic(func() {
									_ = rx.language.Get()
									st := planSnap.Get()
									if st.ps.Plan.Explanation != "" {
										ui.Text(st.ps.Plan.Explanation).Style(
											style.FontSize(12), style.LineHeight(1.45), style.Padding(2, 10, 4, 10),
											style.TextColor(func() style.Color { return s.pal().TextMuted }),
										).Selectable()
									}
									renderPlanStepRail(s.pal, "track-step", st.ps.Plan.Steps, s.tr)
								})
							})
						})
					})
				})
			})

			// 2. Hanging pull-down tab handle: rides directly attached to the bottom center edge
			//    of the unrolling curtain, supporting both click-to-pull-down and direct mouse drag.
			trigger := ui.ButtonBase().Key("plan-track-trigger-"+t.ID).Label(func() string {
				_ = rx.language.Get()
				st := planSnap.Get()
				return fmt.Sprintf("%s %d/%d", s.tr("Task progress"), st.ps.DoneCount, st.ps.TotalSteps)
			}).Style(
				style.Height(24), style.Padding(0, 10, 0, 9), style.Gap(5.5), style.Align(style.Center),
				style.NoShrink(true), style.Overflow(style.Clip), style.Cursor(style.CursorPointer),
				style.BorderWidth(0, 1, 1, 1), style.Radius(0, 0, 10, 10),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					tabShadow := style.RGBA(15, 23, 42, 0.08)
					if p.Dark {
						tabShadow = style.RGBA(0, 0, 0, 0.34)
					}
					borderCol := floatingDockGlassBorder(p)
					if triggerHovered.Get() || vrx.planCapsuleOpen.Get() || isDragging() {
						borderCol = p.BorderStrong
					}
					marginTop := float32(0)
					if showSheet() && clamp01(prog.Get()) > 0.02 {
						// Overlap 1px with the sheet's bottom border so handle & drawer fuse seamlessly.
						marginTop = -1
					}
					return style.Of(
						style.BorderColor(borderCol),
						style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 14, Spread: 0, Color: tabShadow}),
						style.Margin(marginTop, 0, 0, 0),
					)
				}),
			).MaterialFunc(func() ui.Material {
				p := s.pal()
				elevated := triggerHovered.Get() || vrx.planCapsuleOpen.Get() || isDragging()
				activeTint := floatingDockGlassTint(p, elevated)
				return liquidPillMaterial(p, activeTint, frostedOpaqueFallback(activeTint), true, false)
			})
			trigger.OnHover(func(in bool) { triggerHovered.Set(in) })

			// Interactive pull-down / pull-up drag gesture on the handle
			trigger.OnPointer(func(ev ui.PointerEvent) {
				now := c.Now()
				switch ev.Kind {
				case ui.PointerPress:
					if ev.Button != 0 {
						return
					}
					sh := sheetHPeek()
					dragStartH = clamp01(prog.Peek()) * sh
					dragRawH = dragStartH
					lastWinY = ev.Window.Y
					lastMoveAt = now
					lastVelY = 0
					dragging.Set(true)
					dragMoved.Set(false)
				case ui.PointerMove:
					if !dragging.Peek() {
						return
					}
					dy := ev.Window.Y - lastWinY
					if dt := now.Sub(lastMoveAt).Seconds(); dt > 0.001 && dy != 0 {
						lastVelY = dy / float32(dt)
					}
					lastWinY = ev.Window.Y
					lastMoveAt = now
					if dy != 0 {
						dragRawH += dy
						if delta := dragRawH - dragStartH; delta > 3 || delta < -3 {
							dragMoved.Set(true)
						}
						if dragMoved.Peek() {
							sh := max(sheetHPeek(), 1)
							ratio := dragRawH / sh
							switch {
							case ratio < 0:
								ratio = 0
							case ratio > 1:
								// Gentle rubber-band overscroll past the fully pulled-down position.
								ratio = 1 + min(float32(0.06), (ratio-1)*0.22)
							}
							prog.Jump(ratio)
						}
					}
				case ui.PointerRelease:
					if !dragging.Peek() {
						return
					}
					wasMoved := dragMoved.Peek()
					dragging.Set(false)
					dragMoved.Set(false)
					if wasMoved {
						sh := max(sheetHPeek(), 1)
						wasOpen := vrx.planCapsuleOpen.Peek()
						var nextOpen bool
						switch {
						case lastVelY > 220:
							nextOpen = true
						case lastVelY < -220:
							nextOpen = false
						case !wasOpen:
							nextOpen = dragRawH >= sh*0.24
						default:
							nextOpen = dragRawH > sh*0.76
						}
						lastDragEnd = now
						if nextOpen {
							s.setStatsPopOpen(false)
							s.setContextPopOpen(false)
						}
						if nextOpen != wasOpen {
							useSpringVel = true
							v.setPlanCapsuleOpen(nextOpen)
						} else {
							animateToOpen(nextOpen, lastVelY/sh)
						}
					}
				case ui.PointerCancel:
					if !dragging.Peek() {
						return
					}
					dragging.Set(false)
					dragMoved.Set(false)
					animateToOpen(vrx.planCapsuleOpen.Peek(), 0)
				}
			})

			trigger.Children(func() {
				orbitalStatusNode(
					"plan-orbit-"+t.ID, 13,
					func() bool { st := planSnap.Get(); return st.running && !st.ps.AllDone },
					func() bool { return planSnap.Get().ps.AllDone },
					s.pal,
				)
				ui.Text(func() string {
					st := planSnap.Get()
					return fmt.Sprintf("%d/%d", st.ps.DoneCount, st.ps.TotalSteps)
				}).Style(
					style.FontSize(11.5), style.FontWeight(560), style.FontFeatures("tnum"), style.SingleLine(true),
					style.TextColor(func() style.Color {
						p := s.pal()
						st := planSnap.Get()
						if st.ps.AllDone {
							return p.Success
						}
						if st.ps.FailedCount > 0 {
							return p.Danger
						}
						return p.Text
					}),
				)
				ui.Icon(kubai.ChevronDown()).Style(
					style.FontSize(11.5), style.NoShrink(true),
					style.TextColor(func() style.Color {
						p := s.pal()
						if triggerHovered.Get() || vrx.planCapsuleOpen.Get() || isDragging() {
							return p.Text
						}
						return p.IconMuted
					}),
					ui.LivePose(func() style.Transform {
						return style.Transform{Rotate: 180 * clamp01(prog.Get())}
					}),
				)
			}).OnClick(func() {
				now := c.Now()
				if !lastDragEnd.IsZero() && now.Sub(lastDragEnd) < 120*time.Millisecond {
					return
				}
				next := !vrx.planCapsuleOpen.Peek()
				v.setPlanCapsuleOpen(next)
				if next {
					s.setStatsPopOpen(false)
					s.setContextPopOpen(false)
				}
			})
		})
	})
}
