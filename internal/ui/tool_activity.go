package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

func clamp01(v float32) float32 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

// liveClockSignal returns a reactive time signal that ticks every interval while active
// and cancels its timer on unmount. When active is false, zero timers are scheduled.
func liveClockSignal(active bool, interval time.Duration) *ui.Signal[time.Time] {
	c := ui.Current()
	sig := ui.NewSignal(c.Now())
	if !active || interval <= 0 {
		return sig
	}
	var cancel func()
	stop := func() {
		if cancel != nil {
			cancel()
			cancel = nil
		}
	}
	var tick func()
	tick = func() {
		cancel = c.After(interval, func() {
			cancel = nil
			sig.Set(c.Now())
			tick()
		})
	}
	tick()
	ui.OnCleanup(stop)
	return sig
}

// liveClockSignalFunc returns a reactive time signal that ticks every interval while
// active() is true, cancelling immediately whenever active() becomes false or the scope unmounts.
func liveClockSignalFunc(active func() bool, interval time.Duration) *ui.Signal[time.Time] {
	c := ui.Current()
	sig := ui.NewSignal(c.Now())
	if active == nil || interval <= 0 {
		return sig
	}
	var cancel func()
	stop := func() {
		if cancel != nil {
			cancel()
			cancel = nil
		}
	}
	var tick func()
	tick = func() {
		if !ui.Untrack(active) {
			stop()
			return
		}
		cancel = c.After(interval, func() {
			cancel = nil
			if !ui.Untrack(active) {
				return
			}
			sig.Set(c.Now())
			tick()
		})
	}
	ui.Watch(active, func(on, _ bool) {
		if on {
			if cancel == nil {
				sig.Set(c.Now())
				tick()
			}
		} else {
			stop()
		}
	})
	ui.OnCleanup(stop)
	return sig
}

// animatedDiffStats renders crisp tabular +added / -removed line counts.
// While an edit is actively streaming, counts roll smoothly in with a subtle upward hop
// and surface glow; already-settled historical entries render statically at 0 FPS.
func animatedDiffStats[P paletteValue](pal P, key string, added, removed int, running bool) {
	if added <= 0 && removed <= 0 {
		return
	}
	var addVal, delVal, addHop, delHop *ui.Animated
	if running {
		if added > 0 {
			addVal = ui.Keyframes([]ui.Keyframe{
				{At: 0, Value: 0},
				{At: 340 * time.Millisecond, Value: float32(added), Ease: ui.EaseOut},
			})
			addHop = ui.Keyframes([]ui.Keyframe{
				{At: 0, Value: 1},
				{At: 380 * time.Millisecond, Value: 0, Ease: ui.EaseOut},
			})
		}
		if removed > 0 {
			delVal = ui.Keyframes([]ui.Keyframe{
				{At: 0, Value: 0},
				{At: 340 * time.Millisecond, Value: float32(removed), Ease: ui.EaseOut},
			})
			delHop = ui.Keyframes([]ui.Keyframe{
				{At: 0, Value: 1},
				{At: 380 * time.Millisecond, Value: 0, Ease: ui.EaseOut},
			})
		}
	}

	row := ui.Row().Key(key).Style(style.Align(style.Center), style.Gap(3), style.NoShrink(true))
	row.Children(func() {
		if added > 0 {
			chip := ui.Box().Key(key+"/add").Style(style.Padding(0, 1), style.Radius(3.5), style.NoShrink(true))
			if addHop != nil {
				chip.Style(
					style.Background(func() style.Color {
						a := clamp01(0.18 * clamp01(addHop.Get()))
						if a <= 0.01 {
							return style.Transparent
						}
						return readPalette(pal).SuccessSurface.Alpha(a)
					}),
					ui.LivePose(func() style.Transform {
						h := addHop.Get()
						if h == 0 {
							return style.Transform{}
						}
						return style.Transform{Y: -1.5 * h}
					}),
				)
			}
			chip.Children(func() {
				textStyle := style.Of(
					style.Font(func() string { return readPalette(pal).CodeFont }),
					style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(460),
					style.TextColor(func() style.Color { return readPalette(pal).DiffAdd }),
					style.SingleLine(true),
				)
				if addVal != nil {
					ui.Text(func() string {
						return fmt.Sprintf("+%d", max(0, int(math.Round(float64(addVal.Get())))))
					}).Style(textStyle)
				} else {
					ui.Textf("+%d", added).Style(textStyle)
				}
			})
		}
		if removed > 0 {
			chip := ui.Box().Key(key+"/del").Style(style.Padding(0, 1), style.Radius(3.5), style.NoShrink(true))
			if delHop != nil {
				chip.Style(
					style.Background(func() style.Color {
						a := clamp01(0.18 * clamp01(delHop.Get()))
						if a <= 0.01 {
							return style.Transparent
						}
						return readPalette(pal).DangerSurface.Alpha(a)
					}),
					ui.LivePose(func() style.Transform {
						h := delHop.Get()
						if h == 0 {
							return style.Transform{}
						}
						return style.Transform{Y: -1.5 * h}
					}),
				)
			}
			chip.Children(func() {
				textStyle := style.Of(
					style.Font(func() string { return readPalette(pal).CodeFont }),
					style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(460),
					style.TextColor(func() style.Color { return readPalette(pal).DiffDel }),
					style.SingleLine(true),
				)
				if delVal != nil {
					ui.Text(func() string {
						return fmt.Sprintf("-%d", max(0, int(math.Round(float64(delVal.Get())))))
					}).Style(textStyle)
				} else {
					ui.Textf("-%d", removed).Style(textStyle)
				}
			})
		}
	})
}

type toolGroupSummary struct {
	language         string
	tools            []parsedTool
	live             *parsedTool
	label            string
	icon             *ui.SVG
	added, removed   int
	interruptedCount int
	explore          exploreGroupStats
	exploreLabel     string
}

func (s *desktop) toolSummary(row *timelineRow) *toolGroupSummary {
	if summary := row.toolSummary; summary != nil && summary.language == s.prefs.Language {
		return summary
	}
	summary := &toolGroupSummary{
		language: s.prefs.Language,
		tools:    make([]parsedTool, len(row.tools)),
	}
	for i, item := range row.tools {
		summary.tools[i] = s.classifyToolEntry(item)
		if summary.tools[i].IsRunning {
			summary.live = &summary.tools[i]
		}
	}
	summary.label, summary.icon, summary.added, summary.removed, summary.interruptedCount = s.summarizeToolGroup(summary.tools)
	summary.explore = computeExploreGroupStats(row.tools, summary.tools)
	summary.exploreLabel = formatExploreCounts(summary.explore, s.isZH())
	row.toolSummary = summary
	return summary
}

func toolCategoryOrbPhase(pt parsedTool) orbPhase {
	switch pt.Category {
	case toolCatRead, toolCatSearch, toolCatList, toolCatImage:
		return phaseToolSearch
	case toolCatEdit, toolCatScript:
		return phaseToolEdit
	case toolCatWeb, toolCatMCP:
		return phaseToolWeb
	case toolCatWait:
		return phaseToolWait
	case toolCatTest, toolCatBuild:
		return phaseToolTest
	case toolCatCommand, toolCatGit:
		low := strings.ToLower(pt.RawCommand + " " + pt.Label)
		if strings.Contains(low, "test") || strings.Contains(low, "vet") || strings.Contains(low, "build") || strings.Contains(low, "pytest") {
			return phaseToolTest
		}
		return phaseToolShell
	default:
		return phaseToolShell
	}
}

func (s *desktop) toolGroup(p palette, v *sessionView, row *timelineRow) {
	s.v1ExploreGroup(p, v, row)
}

func (s *desktop) toolGroupEntry(p palette, v *sessionView, row *timelineRow, index int) {
	c := ui.Current()
	top, bottom := float32(0), float32(0)
	if index == 0 {
		top = 2
	}
	if index == len(row.tools)-1 {
		bottom = 2
	}
	summary := s.toolSummary(row)
	e := row.tools[index]
	pt := summary.tools[index]
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	ui.Box().Style(style.Width(style.Fill), style.Padding(top, 0, bottom, 13)).Children(func() {
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(1, 0, bottom, 12),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 0, 1.5),
		).Children(func() {
			s.v1RenderStep(p, v, e, pt, 1, dur, 0, 0, true)
		})
	})
}

func (s *desktop) toolItem(p palette, v *sessionView, e domain.Entry) {
	c := ui.Current()
	pt := s.classifyToolEntry(e)
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	s.v1RenderStep(p, v, e, pt, 1, dur, 0, 0, false)
}

func (s *desktop) toolEntryRow(p palette, v *sessionView, e domain.Entry, pt parsedTool) {
	c := ui.Current()
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	s.v1RenderStep(p, v, e, pt, 1, dur, 0, 0, false)
}

func boolToF32(v bool) float32 {
	if v {
		return 1
	}
	return 0
}

func cleanReasoningFirstLine(body string) string {
	line := ""
	for _, raw := range strings.Split(body, "\n") {
		if t := strings.TrimSpace(raw); t != "" {
			line = t
			break
		}
	}
	if line == "" {
		return ""
	}
	line = strings.TrimLeft(line, "#>- ")
	line = strings.TrimSpace(line)
	line = strings.ReplaceAll(line, "**", "")
	line = strings.ReplaceAll(line, "__", "")
	line = strings.ReplaceAll(line, "`", "")
	line = strings.Trim(line, "*_ ")
	return strings.TrimSpace(line)
}

func cleanReasoningTitle(body string) string {
	return truncateInline(cleanReasoningFirstLine(body), 64)
}

// reasoningBodyWithoutHeadline strips a leading heading line that is already shown
// on the live thinking header so the same sentence is not rendered twice back-to-back.
func reasoningBodyWithoutHeadline(body, headline string) string {
	trimmed := strings.TrimSpace(body)
	if trimmed == "" || headline == "" {
		return trimmed
	}
	lines := strings.Split(strings.ReplaceAll(trimmed, "\r\n", "\n"), "\n")
	firstIdx := -1
	for i, raw := range lines {
		if strings.TrimSpace(raw) != "" {
			firstIdx = i
			break
		}
	}
	if firstIdx < 0 {
		return ""
	}
	if cleanReasoningFirstLine(lines[firstIdx]) != headline {
		return trimmed
	}
	rest := strings.TrimSpace(strings.Join(lines[firstIdx+1:], "\n"))
	if rest != "" {
		return rest
	}
	// Single-line thought: only show body while live if the line is long enough to truncate.
	if len([]rune(headline)) > 48 {
		return trimmed
	}
	return ""
}

// pickReasoningGroupHeadline chooses the most informative summary line across a
// merged group of consecutive settled reasoning blocks (preferring real analytical
// headings over routine "Polling..." / "Waiting..." filler).
func pickReasoningGroupHeadline(entries []domain.Entry) string {
	fallback := ""
	for i := len(entries) - 1; i >= 0; i-- {
		h := cleanReasoningFirstLine(entries[i].Text)
		if h == "" {
			continue
		}
		if fallback == "" {
			fallback = h
		}
		low := strings.ToLower(h)
		if strings.HasPrefix(low, "polling") || strings.HasPrefix(low, "waiting") || strings.HasPrefix(low, "awaiting") {
			continue
		}
		return h
	}
	return fallback
}

// normalizeReasoningMarkdown promotes a standalone bold heading line ("**Title**\nBody")
// into a clean paragraph break ("**Title**\n\nBody") so reasoning summaries don't mash
// their heading and explanation onto one cramped line.
func normalizeReasoningMarkdown(src string) string {
	trimmed := strings.TrimSpace(src)
	if !strings.Contains(trimmed, "\n") {
		return trimmed
	}
	lines := strings.Split(strings.ReplaceAll(trimmed, "\r\n", "\n"), "\n")
	var out strings.Builder
	out.Grow(len(trimmed) + 8)
	for i, line := range lines {
		if i > 0 {
			out.WriteByte('\n')
		}
		out.WriteString(line)
		t := strings.TrimSpace(line)
		if len(t) >= 5 && strings.HasPrefix(t, "**") && strings.HasSuffix(t, "**") &&
			!strings.Contains(t[2:len(t)-2], "**") &&
			i+1 < len(lines) && strings.TrimSpace(lines[i+1]) != "" {
			out.WriteByte('\n')
		}
	}
	return out.String()
}

// isTailTimelineEntry reports whether e is the latest substantive entry in its run
// (ignoring routine usage/diagnostic/event telemetry).
func isTailTimelineEntry(e domain.Entry, history []domain.Entry) bool {
	if e.RunID == "" {
		return false
	}
	for i := len(history) - 1; i >= 0; i-- {
		cand := history[i]
		if cand.RunID != e.RunID {
			continue
		}
		if cand.ID == e.ID {
			return true
		}
		switch cand.Kind {
		case "usage", "diagnostic", "event":
			continue
		default:
			return false
		}
	}
	return true
}

// liveReasoningAppearAnim returns an animated raw 0..1 progress value over 280ms for a newly
// arriving reasoning block during an active turn (covering both streaming blocks and burst-
// completed thinking summaries via v.liveArrived). Settled/historical blocks return (nil, seenLive).
func (s *desktop) liveReasoningAppearAnim(v *sessionView, entries []domain.Entry, live bool) (*ui.Animated, bool) {
	if len(entries) == 0 {
		return nil, false
	}
	c := ui.Current()
	leadID := entries[0].ID
	if leadID == "" {
		return nil, false
	}
	arrived := live
	if !arrived && v != nil {
		for _, item := range entries {
			if v.liveArrived[item.ID] {
				arrived = true
				break
			}
		}
	}
	key := leadID + "/think"
	if s.msgAppear == nil || len(s.msgAppear) > 4096 {
		s.msgAppear = make(map[string]time.Time, 64)
	}
	at, ok := s.msgAppear[key]
	if !ok {
		if arrived && !s.bgResumeSnap && !s.windowHidden {
			at = c.Now()
		}
		s.msgAppear[key] = at
	}
	if at.IsZero() {
		return nil, false
	}
	if s.reduceMotionPeek() || s.bgResumeSnap || s.windowHidden {
		return nil, true
	}
	const dur = 280 * time.Millisecond
	el := c.Now().Sub(at)
	if el >= dur {
		return nil, true
	}
	startRaw := clamp01(float32(el) / float32(dur))
	rem := dur - el
	if rem < time.Millisecond {
		return nil, true
	}
	anim := ui.Keyframes([]ui.Keyframe{
		{At: 0, Value: startRaw},
		{At: rem, Value: 1, Ease: ui.Linear},
	})
	return anim, true
}

// reasoningBlock renders consecutive reasoning entries under one persistent
// header while streaming and after settling.
// Keeping a single stable widget tree across 1 -> 2 -> N segments eliminates the abrupt
// unmount/remount snap when multi-segment thinking completes:
//   - live: breathing Brain + shimmering "思考中" + right-side [Esc 中断] + segments unfolding
//     smoothly beneath each other with the same ink reveal.
//   - settled: calm Brain + "思考了 N 秒" (or "思考了 N 秒 · M 段") morphing cleanly in place
//     with zero layout shift (click header to fold/unfold on demand).
func (s *desktop) reasoningBlock(_ palette, t domain.Thread, v *sessionView, entries []domain.Entry, isRunActive, defaultOpen bool) {
	c := ui.Current()
	if len(entries) == 0 {
		return
	}
	rx := s.rxInit()
	lead := entries[0]
	tail := entries[len(entries)-1]
	now := c.Now()

	var initialDur time.Duration
	nonEmpty := make([]domain.Entry, 0, len(entries))
	rawLive := false
	anyRevealing := false
	for _, item := range entries {
		itemLive := isReasoningEntryLive(item, v.history, isRunActive)
		if itemLive {
			rawLive = true
		}
		initialDur += entryDuration(item, now, itemLive)
		if strings.TrimSpace(item.Text) != "" {
			nonEmpty = append(nonEmpty, item)
		}
		if v != nil && v.entryRevealing[item.ID] {
			anyRevealing = true
		}
	}
	isTail := isTailTimelineEntry(tail, v.history)
	graceHold := !rawLive && isRunActive && isTail && v != nil &&
		(anyRevealing || v.liveReasonGraceActive[lead.ID])
	live := rawLive || graceHold
	if len(nonEmpty) == 0 && !live && initialDur < 2500*time.Millisecond {
		// SPEC §5.3: Hide empty settled reasoning blocks shorter than 2.5s.
		return
	}

	nowSig := liveClockSignal(rawLive, 250*time.Millisecond)
	totalDurFn := func() time.Duration {
		if !rawLive {
			return initialDur
		}
		cur := nowSig.Get()
		var d time.Duration
		for _, item := range entries {
			itemLive := isReasoningEntryLive(item, v.history, isRunActive)
			d += entryDuration(item, cur, itemLive)
		}
		return d
	}

	key := lead.ID + "/reasoning"
	headline := pickReasoningGroupHeadline(entries)
	hasBody := len(nonEmpty) > 0
	appearRaw, seenLive := s.liveReasoningAppearAnim(v, entries, live)
	appearEase := ui.CubicBezier(0.22, 1.0, 0.36, 1.0)

	initOpen := defaultOpen
	if v != nil {
		if explicit, ok := v.expanded[key]; ok {
			initOpen = explicit
		}
	}
	openSig := ui.NewSignal(initOpen)
	if v != nil {
		ui.Watch(func() bool { return v.isExpanded(key) }, func(_, _ bool) {
			if explicit, ok := v.expanded[key]; ok && openSig.Peek() != explicit {
				openSig.Set(explicit)
			}
		})
	}
	prog := s.animatedDisclosureProgress(openSig.Get, s.reduceMotion)
	hovered := ui.NewSignal(false)

	root := ui.Column().Key(key + "/root").Style(style.Width(style.Fill))
	root.Children(func() {
		hdrClip := ui.Box().Key(key + "/hdr-clip").Style(style.Width(style.Fill))
		if appearRaw != nil {
			hdrClip.Style(
				style.Dynamic(func() style.Attr {
					k := appearEase(appearRaw.Get())
					if k >= 0.999 {
						return style.Attr{}
					}
					return style.Of(style.Overflow(style.ClipY), style.Height(24*k))
				}),
				ui.LiveOpacity(func() float32 {
					raw := appearRaw.Get()
					if raw >= 0.999 {
						return 1
					}
					return ui.EaseOut(clamp01(raw * 1.5))
				}),
			)
		}
		hdrClip.Children(func() {
			hdrRow := ui.Row().Key(key+"/hdr-row").Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6), style.NoShrink(true))
			if appearRaw != nil {
				hdrRow.Style(ui.LivePose(func() style.Transform {
					k := appearEase(appearRaw.Get())
					if k >= 0.999 {
						return style.Transform{}
					}
					return style.Transform{Y: -24 * (1 - k)}
				}))
			}
			hdrRow.Children(func() {
				tr := ui.ButtonBase().Key(key+"/toggle").Expanded(openSig.Get).Style(
					style.Grow(1), style.MinWidth(0), style.Height(24),
					style.Padding(0, 6, 0, 2), style.Gap(6), style.Radius(6),
					style.Align(style.Center), style.Justify(style.Start),
					s.palStyle(func(p palette) style.Attr {
						if hasBody {
							return style.Of(
								style.Cursor(style.CursorPointer),
								style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))),
								p.TransitionAttr,
							)
						}
						return p.TransitionAttr
					}),
				)
				if hasBody {
					tr.OnHover(func(in bool) { hovered.Set(in) }).OnClick(func() {
						next := !openSig.Peek()
						openSig.Set(next)
						if v != nil {
							v.setExpanded(key, next)
						}
					})
				} else {
					tr.Disabled(true)
				}

				tr.Children(func() {
					ui.Box().Key(key+"/ic-slot").Style(
						style.Width(20), style.Height(20),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					).Children(func() {
						icStyle := s.palStyle(func(p palette) style.Attr {
							return traceIconCrossfadeTransition(p, s.reduceMotion())
						})
						if live {
							ui.Box().Key(key+"/live-wrap").Style(
								style.Width(20), style.Height(20),
								style.Align(style.Center), style.Justify(style.Center),
								icStyle,
							).Children(func() {
								v1LiveStepIcon(key+"/live-ic", kubai.Brain(), 13.5, s.palColor(func(p palette) style.Color { return p.RunAccent }), s.reduceMotion)
							})
						} else {
							ui.Box().Key(key+"/ok-wrap").Style(
								style.Width(20), style.Height(20),
								style.Align(style.Center), style.Justify(style.Center),
								icStyle,
							).Children(func() {
								ui.Icon(kubai.Brain()).Style(
									style.Width(13), style.Height(13), style.FontSize(13),
									style.TextColor(s.palColor(func(p palette) style.Color { return reasoningNarrationIcon(p) })),
									style.NoShrink(true),
								)
							})
						}
					})

					ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(6), style.Align(style.Center)).Children(func() {
						hdrLabel := func() string {
							_ = rx.language.Get()
							zh := s.isZH()
							if live {
								if zh {
									return "思考中"
								}
								return s.tr("Thinking…")
							}
							d := totalDurFn()
							if len(entries) > 1 {
								if d >= time.Second {
									if zh {
										return fmt.Sprintf("思考了 %s · %d 段", formatWorkDuration(d, true, false), len(entries))
									}
									return fmt.Sprintf("Thought for %s · %d notes", formatWorkDuration(d, false, false), len(entries))
								}
								if zh {
									return fmt.Sprintf("已思考 · %d 段", len(entries))
								}
								return fmt.Sprintf("Thought · %d notes", len(entries))
							}
							if d >= time.Second {
								if zh {
									return "思考了 " + formatWorkDuration(d, true, false)
								}
								return "Thought for " + formatWorkDuration(d, false, false)
							}
							if zh {
								return "已思考"
							}
							return "Thought"
						}
						hdrEl := liveText(key+"/hdr-lbl", hdrLabel, live, s.reduceMotion).Style(
							style.FontSize(12), style.FontWeight(540), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color {
								if live {
									return p.TextMuted
								}
								return p.TextSubtle
							})),
							style.SingleLine(true), style.NoShrink(true),
						)
						if !s.reduceMotionPeek() {
							hdrEl.ContentTransition(traceTextMorph(false, false))
						}

						if live {
							ui.Show(func() bool { return totalDurFn() >= 2*time.Second }, func() {
								ui.Text(func() string {
									_ = rx.language.Get()
									return formatWorkDuration(totalDurFn(), s.isZH(), true)
								}).Key(key+"/live-dur").Style(
									style.FontSize(11.5), style.FontWeight(480), style.FontFeatures("tnum"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.NoShrink(true),
									s.palStyle(func(p palette) style.Attr {
										return traceStopBtnTransition(p, s.reduceMotion())
									}),
								)
							})
						}

						if headline != "" {
							ui.Show(func() bool { return !openSig.Get() || prog.Get() < 0.85 }, func() {
								ui.Row().Key(key+"/prev-wrap").Style(
									style.Gap(6), style.Align(style.Center), style.MinWidth(0), style.Shrink(1),
									ui.LiveOpacity(func() float32 {
										return clamp01((1 - prog.Get()) * 1.45)
									}),
								).Children(func() {
									ui.Text("·").Style(
										style.FontSize(11.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.75) })),
										style.SingleLine(true), style.NoShrink(true),
									)
									ui.Text(headline).Key(key+"/headline").Style(
										style.FontSize(12),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
									)
								})
							})
						}
					})

					if hasBody {
						ui.Show(func() bool {
							return hovered.Get() || !openSig.Get() || prog.Get() < 0.999
						}, func() {
							ui.Icon(kubai.ChevronRight()).Style(
								style.Width(11.5), style.Height(11.5), style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.NoShrink(true),
								ui.LivePose(func() style.Transform {
									return style.Transform{Rotate: 90 * prog.Get()}
								}),
							)
						})
					}
				})

				if live && isRunActive && lead.RunID != "" {
					s.v1InterruptButton(s.palPeek(), lead.RunID, s.isZH())
				}
			})
		})

		if hasBody {
			renderBody := func() {
				bodyCol := ui.Column().Key(key+"/body").Style(style.Width(style.Fill), style.Gap(6), style.Padding(2, 4, 6, 17.5))
				bodyCol.Children(func() {
					pNow := s.palPeek()
					rmNow := s.reduceMotionPeek()
					for idx, item := range nonEmpty {
						itemRawLive := isReasoningEntryLive(item, v.history, isRunActive)
						itemArrived := v != nil && v.liveArrived[item.ID]
						itemLiveAnim := itemRawLive || itemArrived
						seg := ui.Box().Key(item.ID + "/seg").Style(style.Width(style.Fill))
						if idx > 0 && (itemLiveAnim || live || seenLive) {
							seg.Style(s.palStyle(func(p palette) style.Attr {
								return traceCollapseTransition(p, s.reduceMotion())
							}))
						}
						seg.Children(func() {
							mdEl := s.chatMarkdownNarration(t, item.ID+"/think-md", normalizeReasoningMarkdown(item.Text), lmarkdown.MarkdownProps{
								Variant:     lmarkdown.Chat,
								FontSize:    max(12, pNow.ChatFontSize-1.5),
								LineHeight:  1.58,
								Animated:    itemLiveAnim && !rmNow,
								Smoothing:   lmarkdown.Silky,
								Granularity: lmarkdown.ByWord,
							})
							if itemArrived {
								delete(v.liveArrived, item.ID)
							}
							if isRunActive && openSig.Peek() && v != nil {
								revealed := !itemRawLive && chatMarkdownRevealed(mdEl)
								if v.entryRevealing == nil {
									v.entryRevealing = make(map[string]bool, 16)
								}
								if revealed {
									delete(v.entryRevealing, item.ID)
								} else if itemLiveAnim || v.entryRevealing[item.ID] {
									v.entryRevealing[item.ID] = true
								}
							} else if v != nil {
								delete(v.entryRevealing, item.ID)
							}
						})
					}
				})
			}

			if appearRaw == nil {
				s.animatedDisclosureBody(key+"/body", openSig.Get, prog, func() {
					ui.Column().Style(style.Width(style.Fill), style.NoShrink(true), style.Padding(0, 0, 0, 11.25)).Children(renderBody)
				})
			} else {
				effProg := func() float32 {
					raw := appearRaw.Get()
					bodyK := float32(1)
					if raw < 0.999 {
						bodyK = appearEase(clamp01((raw - 0.10) / 0.90))
					}
					return prog.Get() * bodyK
				}
				measuredH := ui.NewSignal[float32](0)
				ui.Show(func() bool {
					return openSig.Get() || prog.Get() > 0.001
				}, func() {
					clip := ui.Column().Key(key+"/body-clip").Style(
						style.Width(style.Fill), style.NoShrink(true),
						style.Dynamic(func() style.Attr {
							ep := effProg()
							if ep >= 0.999 {
								return style.Attr{}
							}
							h := measuredH.Get()
							if h <= 0 {
								return style.Of(style.Overflow(style.ClipY), style.Height(0))
							}
							return style.Of(style.Overflow(style.ClipY), style.Height(ep*h))
						}),
					)
					clip.Children(func() {
						inner := ui.Column().Key(key+"/body-inner").Style(
							style.Width(style.Fill), style.NoShrink(true), style.Padding(0, 0, 0, 11.25),
							ui.LiveOpacity(func() float32 {
								ep := effProg()
								if ep >= 0.999 {
									return 1
								}
								opScale := float32(1.45)
								if !openSig.Get() {
									opScale = 1.35
								}
								return clamp01(ep * opScale)
							}),
							ui.LivePose(func() style.Transform {
								ep := effProg()
								if ep >= 0.999 {
									return style.Transform{}
								}
								return style.Transform{Y: -(1 - ep) * 7}
							}),
						)
						innerSize := inner.Size()
						ui.Watch(innerSize.Get, func(sz, _ ui.Size) {
							if sz.Height > 0 {
								measuredH.Set(sz.Height)
							}
						})
						inner.Children(renderBody)
					})
				})
			}
			if v != nil {
				ui.Watch(openSig.Get, func(isOpen, _ bool) {
					if !isOpen {
						for _, item := range entries {
							delete(v.entryRevealing, item.ID)
						}
					}
				})
			}
		} else if v != nil {
			for _, item := range entries {
				delete(v.entryRevealing, item.ID)
			}
		}
	})
}
