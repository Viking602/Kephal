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
	const dur = 240 * time.Millisecond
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
func (s *desktop) reasoningBlock(_ palette, t domain.Thread, v *sessionView, entries []domain.Entry, isRunActive, defaultOpen bool) {
	if len(entries) == 0 {
		return
	}
	row := timelineRow{
		kind:   timelineRowEntry,
		key:    entries[0].ID,
		runID:  entries[0].RunID,
		entry:  entries[0],
		isLive: isRunActive,
	}
	if len(entries) > 1 {
		row.tools = entries
	}
	s.reasoningBlockReactive(func() domain.Thread { return t }, v, func() timelineRow { return row }, defaultOpen)
}

// reasoningBlockReactive keeps a single stable widget tree across live streaming,
// 1 -> 2 -> N merged segments, and live -> settled transitions without tearing down
// Markdown views or header transitions:
//   - live: breathing Brain + shimmering "思考中" + right-side [Esc 中断] + segments unfolding
//     smoothly beneath each other with silky ink bloom (zero mid-stream height clipping).
//   - settled: calm Brain + "思考了 N 秒" (or "思考了 N 秒 · M 段") morphing cleanly in place
//     via ContentTransition with zero layout shift (click header to fold/unfold on demand).
func (s *desktop) reasoningBlockReactive(thread func() domain.Thread, v *sessionView, rowFn func() timelineRow, defaultOpen bool) {
	c := ui.Current()
	rx := s.rxInit()
	initRow := ui.Untrack(rowFn)
	initEntries := reasoningRowEntries(initRow)
	if len(initEntries) == 0 {
		return
	}
	lead := initEntries[0]
	key := lead.ID + "/reasoning"

	entriesMemo := ui.NewMemoFunc(func() []domain.Entry {
		return reasoningRowEntries(rowFn())
	}, func(a, b []domain.Entry) bool {
		if len(a) != len(b) {
			return false
		}
		for i := range a {
			if a[i].ID != b[i].ID || a[i].Status != b[i].Status || a[i].Text != b[i].Text ||
				!a[i].StartedAt.Equal(b[i].StartedAt) || !a[i].EndedAt.Equal(b[i].EndedAt) {
				return false
			}
		}
		return true
	})

	isRunActiveMemo := ui.NewMemo(func() bool {
		_ = rx.runsRev.Get()
		r := rowFn()
		if lead.RunID != "" {
			return s.isRunActiveState(lead.RunID)
		}
		return r.isLive
	})

	type reasoningMeta struct {
		rawLive  bool
		live     bool
		hasBody  bool
		headline string
		count    int
	}
	var history []domain.Entry
	if v != nil {
		history = v.history
	}
	computeMeta := func(entries []domain.Entry, isRunActive bool) (reasoningMeta, []domain.Entry) {
		hist := history
		if v != nil {
			hist = v.history
		}
		nonEmpty := make([]domain.Entry, 0, len(entries))
		rawLive := false
		anyRevealing := false
		for _, item := range entries {
			if isReasoningEntryLive(item, hist, isRunActive) {
				rawLive = true
			}
			if strings.TrimSpace(item.Text) != "" {
				nonEmpty = append(nonEmpty, item)
			}
			if v != nil && v.entryRevealing[item.ID] {
				anyRevealing = true
			}
		}
		tail := entries[len(entries)-1]
		isTail := isTailTimelineEntry(tail, hist)
		graceHold := !rawLive && isRunActive && isTail && v != nil &&
			(anyRevealing || v.liveReasonGraceActive[lead.ID])
		live := rawLive || graceHold
		return reasoningMeta{
			rawLive:  rawLive,
			live:     live,
			hasBody:  len(nonEmpty) > 0,
			headline: pickReasoningGroupHeadline(entries),
			count:    len(entries),
		}, nonEmpty
	}

	metaMemo := ui.NewMemo(func() reasoningMeta {
		if v != nil {
			vrx := v.rxInit()
			_ = vrx.historyRev.Get()
			_ = vrx.liveGraceRev.Get()
		}
		m, _ := computeMeta(entriesMemo.Get(), isRunActiveMemo.Get())
		return m
	})
	nonEmptyIDs := ui.NewMemoFunc(func() []domain.Entry {
		_, ne := computeMeta(entriesMemo.Get(), isRunActiveMemo.Get())
		return ne
	}, func(a, b []domain.Entry) bool {
		if len(a) != len(b) {
			return false
		}
		for i := range a {
			if a[i].ID != b[i].ID {
				return false
			}
		}
		return true
	})

	initMeta := ui.Untrack(metaMemo.Get)
	if !initMeta.hasBody && !initMeta.live {
		return
	}

	rawLiveFn := func() bool { return metaMemo.Get().rawLive }
	liveFn := func() bool { return metaMemo.Get().live }
	hasBodyFn := func() bool { return metaMemo.Get().hasBody }

	nowSig := liveClockSignalFunc(rawLiveFn, 250*time.Millisecond)
	totalDurFn := func() time.Duration {
		entries := entriesMemo.Get()
		active := isRunActiveMemo.Get()
		hist := history
		if v != nil {
			hist = v.history
		}
		cur := c.Now()
		if rawLiveFn() {
			cur = nowSig.Get()
		}
		var d time.Duration
		for _, item := range entries {
			itemLive := isReasoningEntryLive(item, hist, active)
			d += entryDuration(item, cur, itemLive)
		}
		return d
	}

	appearRaw, seenLive := s.liveReasoningAppearAnim(v, initEntries, initMeta.live)
	appearEase := ui.CubicBezier(0.16, 1.0, 0.30, 1.0)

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
					return ui.EaseOut(clamp01(raw * 1.35))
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
					// Gentle upward settle instead of negative top-edge chopping.
					return style.Transform{Y: 5 * (1 - k)}
				}))
			}
			hdrRow.Children(func() {
				tr := ui.ButtonBase().Key(key+"/toggle").Expanded(openSig.Get).Disabled(func() bool { return !hasBodyFn() }).Style(
					style.Grow(1), style.MinWidth(0), style.Height(24),
					style.Padding(0, 6, 0, 2), style.Gap(6), style.Radius(6),
					style.Align(style.Center), style.Justify(style.Start),
					s.palStyle(func(p palette) style.Attr {
						if hasBodyFn() {
							return style.Of(
								style.Cursor(style.CursorPointer),
								style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))),
								p.TransitionAttr,
							)
						}
						return p.TransitionAttr
					}),
				).OnClick(func() {
					if !ui.Untrack(hasBodyFn) {
						return
					}
					next := !openSig.Peek()
					openSig.Set(next)
					if v != nil {
						v.setExpanded(key, next)
					}
				})

				tr.Children(func() {
					// Single-slot continuous Brain painter: breathes in RunAccent while live,
					// smoothly cools down in color/alpha/size over 280ms when settled, and
					// renders statically at 0 FPS once settled (or for loaded history).
					initBrainSettle := float32(1)
					if ui.Untrack(liveFn) {
						initBrainSettle = 0
					}
					brainSettle := ui.NewAnimated(initBrainSettle, ui.Animation{})
					brainBox := ui.Box().Key(key+"/ic-slot").Style(
						style.Width(20), style.Height(20),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					)
					ui.Watch(func() bool { return liveFn() }, func(isLive, prevLive bool) {
						target := float32(1)
						if isLive {
							target = 0
						}
						if isLive == prevLive || s.reduceMotionPeek() || s.themeWaveActivePeek() || s.rxInit().windowHidden.Peek() {
							brainSettle.Jump(target)
							return
						}
						brainSettle.Animate(target, ui.Animation{Duration: stepSettleDur, Ease: traceSegmentEase})
					})
					ui.Effect(func() {
						_ = s.pal()
						_ = s.reduceMotion()
						_ = brainSettle.Get()
						if brainBox.Valid() {
							brainBox.Repaint()
						}
					})
					brainBox.Draw(func(pt *ui.Painter, r ui.Rect) {
						p := ui.Untrack(s.pal)
						k := clamp01(brainSettle.Peek())
						rm := ui.Untrack(s.reduceMotion) || pt.Preferences().ReduceMotion
						iconSz := 13.5 - 0.5*k
						ir := ui.Rect{
							X: r.X + (r.W-iconSz)*0.5,
							Y: r.Y + (r.H-iconSz)*0.5,
							W: iconSz,
							H: iconSz,
						}
						settledCol := reasoningNarrationIcon(p)
						if k >= 0.999 {
							pt.Icon(kubai.Brain(), ir, settledCol)
							return
						}
						liveCol := p.RunAccent
						if !rm {
							liveCol = liveCol.Alpha(liveBreathAt(pt.Now()))
						}
						pt.Icon(kubai.Brain(), ir, liveCol.Mix(settledCol, k))
						if k <= 0.001 && !rm {
							pt.AnimationFrameRate(30)
						}
					})

					ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(6), style.Align(style.Center)).Children(func() {
						hdrLabel := func() string {
							_ = rx.language.Get()
							zh := s.isZH()
							m := metaMemo.Get()
							if m.live {
								if zh {
									return "思考中"
								}
								return s.tr("Thinking…")
							}
							d := totalDurFn()
							if m.count > 1 {
								if d >= time.Second {
									if zh {
										return fmt.Sprintf("思考了 %s · %d 段", formatWorkDuration(d, true, false), m.count)
									}
									return fmt.Sprintf("Thought for %s · %d notes", formatWorkDuration(d, false, false), m.count)
								}
								if zh {
									return fmt.Sprintf("已思考 · %d 段", m.count)
								}
								return fmt.Sprintf("Thought · %d notes", m.count)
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
						hdrEl := liveText(key+"/hdr-lbl", hdrLabel, liveFn, s.reduceMotion).Style(
							style.FontSize(12), style.FontWeight(540), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color {
								if liveFn() {
									return p.TextMuted
								}
								return p.TextSubtle
							})),
							style.SingleLine(true), style.NoShrink(true),
						)
						if !s.reduceMotionPeek() {
							hdrEl.ContentTransition(traceTextMorph(false, false))
						}
						ui.Show(hasBodyFn, func() {
							ui.Icon(kubai.ChevronRight()).Key(key+"/chevron").Style(
								style.Width(11.5), style.Height(11.5), style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.NoShrink(true), ui.LivePose(func() style.Transform {
									return style.Transform{Rotate: 90 * prog.Get()}
								}),
							)
						})

						ui.Show(func() bool { return liveFn() && totalDurFn() >= 2*time.Second }, func() {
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

						ui.Show(func() bool {
							return metaMemo.Get().headline != "" && (!openSig.Get() || prog.Get() < 0.85)
						}, func() {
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
								ui.Text(func() string { return metaMemo.Get().headline }).Key(key+"/headline").Style(
									style.FontSize(12),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
								)
							})
						})
					})
				})

				ui.Show(func() bool { return liveFn() && isRunActiveMemo.Get() && lead.RunID != "" }, func() {
					s.v1InterruptButton(s.palPeek(), lead.RunID, s.isZH())
				})
			})
		})

		// Persistent single disclosure body: never swaps subtrees at 280ms and never
		// height-clips actively streaming lines while letting new text float in softly.
		ui.Show(hasBodyFn, func() {
			s.animatedDisclosureBody(key+"/body", openSig.Get, prog, func() {
				bodyOuter := ui.Column().Key(key+"/body-pad").Style(style.Width(style.Fill), style.NoShrink(true), style.Padding(0, 0, 0, 11.25))
				if appearRaw != nil {
					bodyOuter.Style(
						ui.LiveOpacity(func() float32 {
							raw := appearRaw.Get()
							if raw >= 0.999 {
								return 1
							}
							return ui.EaseOut(clamp01((raw - 0.06) / 0.94))
						}),
						ui.LivePose(func() style.Transform {
							raw := appearRaw.Get()
							if raw >= 0.999 {
								return style.Transform{}
							}
							k := appearEase(clamp01((raw - 0.06) / 0.94))
							return style.Transform{Y: 4 * (1 - k)}
						}),
					)
				}
				bodyOuter.Children(func() {
					bodyCol := ui.Column().Key(key+"/body").Style(style.Width(style.Fill), style.Gap(6), style.Padding(2, 4, 6, 17.5))
					bodyCol.Children(func() {
						ui.For(nonEmptyIDs.Get, func(item domain.Entry) string { return item.ID }, func(initItem domain.Entry) {
							t := ui.Untrack(thread)
							pNow := s.palPeek()
							rmNow := s.reduceMotionPeek()
							histNow := history
							if v != nil {
								histNow = v.history
							}
							itemRawLiveInit := isReasoningEntryLive(initItem, histNow, ui.Untrack(isRunActiveMemo.Get))
							itemArrived := v != nil && v.liveArrived[initItem.ID]
							mdKey := initItem.ID + "/think-md"
							persist := s.markdownStreamState(t.ID, mdKey)
							wasRevealing := v != nil && v.entryRevealing[initItem.ID]
							itemLiveAnim := itemRawLiveInit || itemArrived || wasRevealing || (persist.pacer.initialized && persist.pacer.pacingPrev)

							seg := ui.Box().Key(initItem.ID + "/seg").Style(style.Width(style.Fill))
							if initItem.ID != lead.ID && (itemLiveAnim || ui.Untrack(liveFn) || seenLive) {
								seg.Style(s.palStyle(func(p palette) style.Attr {
									return traceCollapseTransition(p, s.reduceMotion())
								}))
							}
							seg.Children(func() {
								props := lmarkdown.MarkdownProps{
									Variant:     lmarkdown.Chat,
									FontSize:    max(12, pNow.ChatFontSize-1.5),
									LineHeight:  1.58,
									Animated:    itemLiveAnim && !rmNow,
									Smoothing:   lmarkdown.Silky,
									Granularity: lmarkdown.ByWord,
								}
								if v != nil && itemLiveAnim {
									textSig := v.entryTextSig(initItem.ID, initItem.Text)
									doneSig := v.entryDoneSig(initItem.ID, !itemRawLiveInit)
									itemStreaming := func() bool {
										if !isRunActiveMemo.Get() || doneSig.Get() {
											return false
										}
										_ = v.rxInit().historyRev.Get()
										for _, cur := range entriesMemo.Get() {
											if cur.ID == initItem.ID {
												return isReasoningEntryLive(cur, v.history, true)
											}
										}
										return false
									}
									shown, sourceDone := s.paceAssistantText(t.ID, mdKey, v, func() string {
										return normalizeReasoningMarkdown(textSig.Get())
									}, itemStreaming, itemArrived)
									inkDone := ui.NewSignal(true)
									revealed := func() bool { return sourceDone.Get() && inkDone.Get() }
									mdEl := s.chatMarkdownCore(t, mdKey, shown.Get, sourceDone.Get, true, props, true, t.Worktree)
									ui.Watch(func() bool { return chatMarkdownRevealed(mdEl) }, func(done, _ bool) { inkDone.Set(done) })
									if itemArrived {
										delete(v.liveArrived, initItem.ID)
									}
									ui.Watch(func() bool {
										return !isRunActiveMemo.Get() || !openSig.Get() || revealed()
									}, func(ready, _ bool) {
										if ready {
											if v.entryRevealing[initItem.ID] {
												delete(v.entryRevealing, initItem.ID)
												bumpU64(v.rxInit().liveGraceRev)
											}
										} else {
											if v.entryRevealing == nil {
												v.entryRevealing = make(map[string]bool, 16)
											}
											if !v.entryRevealing[initItem.ID] {
												v.entryRevealing[initItem.ID] = true
												bumpU64(v.rxInit().liveGraceRev)
											}
										}
									})
									ui.OnCleanup(func() {
										if !persist.mounted {
											delete(v.entryRevealing, initItem.ID)
										}
									})
								} else {
									s.chatMarkdownNarration(t, mdKey, normalizeReasoningMarkdown(initItem.Text), props)
									if itemArrived && v != nil {
										delete(v.liveArrived, initItem.ID)
									}
									if v != nil {
										delete(v.entryRevealing, initItem.ID)
									}
								}
							})
						})
					})
				})
			})
			if v != nil {
				ui.Watch(openSig.Get, func(isOpen, _ bool) {
					if !isOpen {
						for _, item := range ui.Untrack(entriesMemo.Get) {
							delete(v.entryRevealing, item.ID)
						}
					}
				})
			}
		}, func() {
			if v != nil {
				for _, item := range ui.Untrack(entriesMemo.Get) {
					delete(v.entryRevealing, item.ID)
				}
			}
		})
	})
}
