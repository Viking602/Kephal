package ui

import (
	"fmt"
	"math"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// ============================================================================
// V1 NowLine (Bottom sole live status bar, SPEC §5.5, `13-V1-anatomy` G)
// ============================================================================

type nowLineKind string

const (
	nowKindExec    nowLineKind = "exec"
	nowKindThink   nowLineKind = "think"
	nowKindWrite   nowLineKind = "write"
	nowKindWait    nowLineKind = "wait"
	nowKindWaitSub nowLineKind = "waitsub"
	nowKindQueued  nowLineKind = "queued"
)

type nowLineInfo struct {
	kind         nowLineKind
	subText      string
	phase        orbPhase
	runningSubs  []subagentPanelItem
	toolIcon     *ui.SVG
	verbRunning  string
	activeToolID string
}

// isReasoningEntryLive reports whether a reasoning entry is currently streaming
// (not explicitly finished and not already superseded by a later work entry in the run).
func isReasoningEntryLive(e domain.Entry, history []domain.Entry, isRunActive bool) bool {
	if !isRunActive || e.Kind != "reasoning" {
		return false
	}
	lowSt := strings.ToLower(strings.TrimSpace(e.Status))
	if lowSt == "completed" || lowSt == "failed" || lowSt == "interrupted" || lowSt == "cancelled" {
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
		if cand.Kind == "usage" || cand.Kind == "diagnostic" {
			continue
		}
		// A later tool/assistant/reasoning/result entry exists in this run.
		return false
	}
	return true
}

func (s *desktop) hasOtherActiveRun(threadID, excludeRunID string) bool {
	if threadID == "" {
		return false
	}
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != threadID || r.ID == excludeRunID {
			continue
		}
		switch r.State {
		case domain.Running, domain.Dispatching, domain.Cancelling, domain.NeedsReconcile:
			return true
		}
	}
	return false
}

func (s *desktop) deriveNowLineInfo(t domain.Thread, run domain.Run, v *sessionView, now time.Time) nowLineInfo {
	zh := s.isZH()
	pendingApprovals := 0
	for _, a := range s.snapshot.Approvals {
		if a.ThreadID == t.ID && a.Decision == "" && !isNonBlockingUserInputApproval(a) {
			pendingApprovals++
		}
	}
	subItems, _ := s.collectSubagentsForRun(v, run.ID, t.Runtime)
	var runningSubs []subagentPanelItem
	for _, it := range subItems {
		if it.Info.IsRunning {
			runningSubs = append(runningSubs, it)
		}
	}

	if pendingApprovals > 0 {
		sub := fmt.Sprintf("%d 个待批准", pendingApprovals)
		if !zh {
			sub = fmt.Sprintf("%d pending approval", pendingApprovals)
		}
		return nowLineInfo{kind: nowKindWait, subText: sub, phase: phaseApproval, runningSubs: runningSubs}
	}

	if run.State == domain.Dispatching {
		// Dispatching runs are already claimed and launching the runtime session
		// (e.g. cold-starting AGY ACP / Codex / Claude); never mislabel initial startup as "排队中".
		return nowLineInfo{kind: nowKindThink, phase: phaseThinking, runningSubs: runningSubs}
	}
	if run.State == domain.Queued {
		if s.hasOtherActiveRun(t.ID, run.ID) {
			return nowLineInfo{kind: nowKindQueued, phase: phaseThinking, runningSubs: runningSubs}
		}
		return nowLineInfo{kind: nowKindThink, phase: phaseThinking, runningSubs: runningSubs}
	}

	// Scan running regular tools, active assistant streaming, and in-flight reasoning.
	var runningTools []domain.Entry
	var longTool *domain.Entry
	var liveThinkHeading string
	var streamingAsst bool
	var history []domain.Entry
	if v != nil {
		history = v.history
	}
	for i := range history {
		e := history[i]
		if e.RunID != run.ID {
			continue
		}
		lowSt := strings.ToLower(strings.TrimSpace(e.Status))
		inFlight := lowSt == "" || lowSt == "inprogress" || lowSt == "running"
		switch e.Kind {
		case "tool":
			if !inFlight || isSubagentToolEntry(e) {
				continue
			}
			runningTools = append(runningTools, e)
			if longTool == nil && entryDuration(e, now, true) >= 3*time.Second {
				ee := e
				longTool = &ee
			}
		case "reasoning":
			if isReasoningEntryLive(e, history, true) {
				liveThinkHeading = cleanReasoningTitle(e.Text)
			}
		case "assistant":
			if inFlight && strings.TrimSpace(e.Text) != "" {
				streamingAsst = true
			}
		}
	}

	if len(runningTools) > 0 {
		var parts []string
		if len(runningTools) > 1 {
			if zh {
				parts = append(parts, fmt.Sprintf("%d 个并行步骤", len(runningTools)))
			} else {
				parts = append(parts, fmt.Sprintf("%d parallel steps", len(runningTools)))
			}
		}
		target := runningTools[len(runningTools)-1]
		if longTool != nil {
			target = *longTool
		}
		pt := s.classifyToolEntry(target)
		if len(runningSubs) > 0 {
			if zh {
				parts = append(parts, fmt.Sprintf("另有 %d 个子智能体在后台", len(runningSubs)))
			} else {
				parts = append(parts, fmt.Sprintf("%d subagents in background", len(runningSubs)))
			}
		}
		return nowLineInfo{
			kind:         nowKindExec,
			subText:      strings.Join(parts, " · "),
			phase:        toolCategoryOrbPhase(pt),
			runningSubs:  runningSubs,
			toolIcon:     pt.Icon,
			verbRunning:  pt.VerbRunning,
			activeToolID: target.ID,
		}
	}

	if len(runningSubs) > 0 {
		var subParts []string
		for _, it := range runningSubs {
			name := subagentDisplayName(it.Info)
			steps := max(it.Info.ChildCount, len(it.Info.ChildSteps))
			what := ""
			if len(it.Info.ChildSteps) > 0 {
				lbl, _ := s.formatChildStepLabel(it.Info.ChildSteps[len(it.Info.ChildSteps)-1])
				what = truncateInline(lbl, 28)
			}
			if zh {
				if steps > 0 && what != "" {
					subParts = append(subParts, fmt.Sprintf("%s 第 %d 步 · %s", name, steps, what))
				} else if what != "" {
					subParts = append(subParts, fmt.Sprintf("%s · %s", name, what))
				} else {
					subParts = append(subParts, name)
				}
			} else if steps > 0 {
				subParts = append(subParts, fmt.Sprintf("%s step %d", name, steps))
			} else {
				subParts = append(subParts, name)
			}
		}
		return nowLineInfo{
			kind:        nowKindWaitSub,
			subText:     strings.Join(subParts, " · "),
			phase:       phaseThinking,
			runningSubs: runningSubs,
		}
	}

	if streamingAsst {
		return nowLineInfo{kind: nowKindWrite, phase: phaseStreaming, runningSubs: runningSubs}
	}

	return nowLineInfo{
		kind:        nowKindThink,
		subText:     liveThinkHeading,
		phase:       phaseThinking,
		runningSubs: runningSubs,
	}
}

func (s *desktop) deriveNowLineState(t domain.Thread, run domain.Run, history []domain.Entry, now time.Time) (nowLineKind, string, orbPhase, []subagentPanelItem) {
	info := s.deriveNowLineInfo(t, run, &sessionView{history: history}, now)
	return info.kind, info.subText, info.phase, info.runningSubs
}

func (s *desktop) liveBarVerbLabel(info nowLineInfo, zh bool) string {
	switch info.kind {
	case nowKindExec:
		if v := strings.TrimSpace(info.verbRunning); v != "" {
			return v
		}
		switch info.phase {
		case phaseToolSearch:
			if zh {
				return "正在搜索"
			}
			return s.tr("Searching")
		case phaseToolEdit:
			if zh {
				return "正在编辑"
			}
			return s.tr("Editing")
		case phaseToolTest:
			if zh {
				return "正在测试"
			}
			return s.tr("Testing")
		case phaseToolWeb:
			if zh {
				return "正在检索"
			}
			return s.tr("Fetching")
		default:
			if zh {
				return "正在运行"
			}
			return s.tr("Running")
		}
	case nowKindThink:
		if zh {
			return "思考中"
		}
		return s.tr("Thinking")
	case nowKindWrite:
		if zh {
			return "正在回复"
		}
		return s.tr("Replying")
	case nowKindWait:
		if zh {
			return "等待你批准"
		}
		return s.tr("Waiting for your approval")
	case nowKindWaitSub:
		if zh {
			if len(info.runningSubs) > 1 {
				return fmt.Sprintf("等待 %d 个子智能体", len(info.runningSubs))
			}
			return "等待子智能体"
		}
		if len(info.runningSubs) > 1 {
			return fmt.Sprintf("Waiting for %d subagents", len(info.runningSubs))
		}
		return "Waiting for subagent"
	default:
		if zh {
			return "排队中"
		}
		return s.tr("Queued")
	}
}

func (s *desktop) v1InterruptButton(p palette, runID string, zh bool) {
	stopLabel := s.trPairSig("Interrupt", "中断")
	escBtn := ui.ButtonBase().Key("v1-now-stop-"+runID).Label(stopLabel).Group().
		Style(style.Height(22), style.Padding(0, 6), style.Gap(4), style.Radius(7), style.Align(style.Center),
			style.NoShrink(true), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
				return style.Of(traceStopBtnTransition(p, s.reduceMotion()), style.Hover(style.Background(p.FailAccent.Alpha(0.09))))
			})).
		OnClick(func() { s.changeRun("run.cancel", runID) })
	escBtn.Children(func() {
		ui.Box().Style(style.Height(16), style.Padding(0, 4.5), style.Radius(4), style.Align(style.Center),
			style.Justify(style.Center), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.Surface.Alpha(0.85)), style.BorderColor(p.Border.Alpha(0.75)),
					style.GroupHover(style.Background(p.FailAccent.Alpha(0.10)), style.BorderColor(p.FailAccent.Alpha(0.28))))
			})).Children(func() {
			ui.Text("Esc").Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(9.5), style.FontWeight(540), style.SingleLine(true),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.TextColor(p.TextSubtle.Alpha(0.85)), style.GroupHover(style.TextColor(p.FailAccent)))
				}))
		})
		ui.Text(stopLabel).Style(style.FontSize(11.5), style.FontWeight(500), style.SingleLine(true),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.TextColor(p.TextSubtle), style.GroupHover(style.TextColor(p.FailAccent)))
			}))
	})
}

// segmentLiveDuration returns the elapsed wall time since the earliest tool in a live
// segment started, so mid-turn tool segments show their own duration rather than
// repeating the whole turn's elapsed clock.
func segmentLiveDuration(rows []timelineRow, now time.Time) time.Duration {
	var minStart time.Time
	for _, r := range rows {
		for _, tool := range r.tools {
			if !tool.StartedAt.IsZero() && (minStart.IsZero() || tool.StartedAt.Before(minStart)) {
				minStart = tool.StartedAt
			}
		}
		if !r.entry.StartedAt.IsZero() && (minStart.IsZero() || r.entry.StartedAt.Before(minStart)) {
			minStart = r.entry.StartedAt
		}
	}
	if minStart.IsZero() || now.Before(minStart) {
		return 0
	}
	return now.Sub(minStart)
}

// segmentLeadEntryID returns the stable entry ID of the first tool/entry inside a folded
// segment, used to drive a smooth once-per-segment entrance animation when tools arrive live.
func segmentLeadEntryID(row timelineRow) string {
	for _, f := range row.folded {
		if len(f.tools) > 0 && f.tools[0].ID != "" {
			return f.tools[0].ID
		}
		if f.entry.ID != "" {
			return f.entry.ID
		}
	}
	return ""
}

type liveToolBarSnapshot struct {
	kind          nowLineKind
	icon          *ui.SVG
	verb          string
	verbAndSepW   float32
	hadSpringTint bool
	shown         liveTraceStatus
	shownAt       time.Time
}

type liveTailAppearance struct {
	after string
	at    time.Time
}

type toolBarSettleAnim struct {
	snap      liveToolBarSnapshot
	startedAt time.Time
}

func estimateLiveVerbAndSepWidth(verb string) float32 {
	var w float32
	for _, r := range verb {
		if r > 0x7F {
			w += 12.5
		} else {
			w += 7.0
		}
	}
	return max(w+18, 34)
}

// liveSegmentAppearProgress returns a (raw, eased) 0→1 entrance progress for a newly arriving
// live tool segment (280ms) or post-thinking/post-tool live indicator (240ms).
// If a live-tail/ indicator was already visible at the same slot right before the first tool
// arrived, the new segment inherits that stationary bar seamlessly (skipping height collapse
// and triggering an in-place vertical slot flip instead).
func (s *desktop) liveSegmentAppearProgress(v *sessionView, row timelineRow, reduceMotion bool) (float32, float32) {
	c := ui.Current()
	if reduceMotion || s.bgResumeSnap || s.windowHidden || v == nil {
		return 1, 1
	}
	now := c.Now()
	// Standalone live-tail indicator below a settled thought/tool unfolds smoothly over 240ms.
	if len(row.folded) == 0 {
		if !row.afterReasoning && !row.afterToolSeg {
			return 1, 1
		}
		if v.liveTailAppear == nil {
			v.liveTailAppear = make(map[string]liveTailAppearance, 4)
		}
		appear, ok := v.liveTailAppear[row.runID]
		// Virtual row remounts should not replay the pause between the same two steps.
		if !ok || appear.after != row.tailAfter {
			appear = liveTailAppearance{after: row.tailAfter, at: now}
			v.liveTailAppear[row.runID] = appear
		}
		const tailDur = 240 * time.Millisecond
		el := now.Sub(appear.at)
		if el >= tailDur {
			return 1, 1
		}
		raw := clamp01(float32(el) / float32(tailDur))
		return raw, ui.CubicBezier(0.22, 1.0, 0.36, 1.0)(raw)
	}

	leadID := segmentLeadEntryID(row)
	if leadID == "" {
		return 1, 1
	}
	arrived := v.liveArrived[leadID]
	key := "tool-appear/" + leadID
	if s.msgAppear == nil || len(s.msgAppear) > 4096 {
		s.msgAppear = make(map[string]time.Time, 64)
	}
	at, ok := s.msgAppear[key]
	if !ok {
		// If live-tail/ was just rendered in this exact slot, seamlessly take over the
		// stationary bar with an in-place vertical slot flip instead of bouncing height 26->0->26.
		if lastTail := v.liveTailSeenAt[row.runID]; !lastTail.IsZero() && now.Sub(lastTail) < 150*time.Millisecond {
			at = time.Time{}
			if v.segInheritedTail == nil {
				v.segInheritedTail = make(map[string]string, 4)
			}
			v.segInheritedTail[row.key] = v.liveTailVerb[row.runID]
			delete(v.liveTailSeenAt, row.runID)
			delete(v.liveTailAppear, row.runID)
		} else if arrived {
			at = now
		}
		s.msgAppear[key] = at
	}
	if at.IsZero() {
		return 1, 1
	}
	const dur = 280 * time.Millisecond
	el := now.Sub(at)
	if el >= dur {
		return 1, 1
	}
	raw := clamp01(float32(el) / float32(dur))
	return raw, ui.CubicBezier(0.22, 1.0, 0.36, 1.0)(raw)
}

func (s *desktop) liveTraceInfo(t domain.Thread, v *sessionView, runID string, now func() time.Time) *ui.Memo[nowLineInfo] {
	rx := s.rxInit()
	return ui.NewMemoFunc(func() nowLineInfo {
		_ = rx.runsRev.Get()
		_ = rx.approvals.Get()
		_ = rx.language.Get()
		if v != nil {
			_ = v.rxInit().historyRev.Get()
			_ = v.rxInit().subagentsRev.Get()
		}
		run, _ := s.run(runID)
		return s.deriveNowLineInfo(t, run, v, now())
	}, func(a, b nowLineInfo) bool { return reflect.DeepEqual(a, b) })
}

type liveTraceSlot struct {
	kind         nowLineKind
	verb, toolID string
	icon         *ui.SVG
}

type liveTraceStatus struct {
	slot liveTraceSlot
	hint string
}

func (s *desktop) liveTraceDwell(tgt func() liveTraceStatus, prior liveToolBarSnapshot) (*ui.Signal[liveTraceStatus], func() time.Time) {
	c := ui.Current()
	initial, switched := prior.shown, prior.shownAt
	if switched.IsZero() {
		initial, switched = ui.Untrack(tgt), c.Now()
	}
	shown := ui.NewSignal(initial)
	var cancel func()
	stop := func() {
		if cancel != nil {
			cancel()
			cancel = nil
		}
	}
	ui.OnCleanup(stop)
	type dwellTarget struct {
		status  liveTraceStatus
		instant bool
	}
	ui.Watch(func() dwellTarget {
		return dwellTarget{tgt(), s.reduceMotion() || s.themeWaveActive()}
	}, func(next, _ dwellTarget) {
		stop()
		prev := shown.Peek()
		if next.status == prev {
			return
		}
		show := func() {
			switched = c.Now()
			shown.Set(next.status)
		}
		delay := 280*time.Millisecond - c.Now().Sub(switched)
		if prev.slot.kind == nowKindExec && next.status.slot.kind == nowKindThink && next.status.hint == "" {
			delay = max(delay, 420*time.Millisecond)
		}
		if delay <= 0 || next.instant || next.status.slot.kind == nowKindWait {
			show()
		} else {
			cancel = c.After(delay, show)
		}
	})
	return shown, func() time.Time { return switched }
}

func (s *desktop) traceSegmentAppearance(v *sessionView, row timelineRow) *ui.Animated {
	raw, _ := s.liveSegmentAppearProgress(v, row, s.reduceMotionPeek())
	anim := ui.NewAnimated(raw, ui.Animation{})
	ui.Watch(func() bool {
		return s.reduceMotion() || s.themeWaveActive() || s.rxInit().windowHidden.Get()
	}, func(snap, _ bool) {
		rem := 1 - anim.Peek()
		if snap || rem <= 0 {
			anim.Jump(1)
			return
		}
		duration := 280 * time.Millisecond
		if len(row.folded) == 0 {
			duration = 240 * time.Millisecond
		}
		anim.Animate(1, ui.Animation{Duration: time.Duration(float32(duration) * rem), Ease: ui.Linear})
	})
	return anim
}

var traceSegmentEase = ui.CubicBezier(0.16, 1.0, 0.30, 1.0)

func (s *desktop) traceSegmentWrap(row timelineRow, open func() bool, appear *ui.Animated, render func(ui.Element)) {
	active := func() bool { return !open() && appear.Get() < 0.999 }
	ui.Box().Key(row.key+"/appear").Style(style.Width(style.Fill),
		style.Dynamic(func() style.Attr {
			if active() {
				return style.Of(style.Overflow(style.ClipY), style.Height(26*traceSegmentEase(appear.Get())))
			}
			return style.Attr{}
		}), ui.LiveOpacity(func() float32 {
			if active() {
				return ui.EaseOut(clamp01(appear.Get() * 1.35))
			}
			return 1
		})).Children(func() {
		wrap := ui.Row().Key(row.key+"/wrap").Style(style.Width(style.Fill), style.Align(style.Center),
			style.Gap(6), style.NoShrink(true), ui.LivePose(func() style.Transform {
				if active() {
					// Soft upward settle without slicing content off the top edge.
					return style.Transform{Y: 5 * (1 - traceSegmentEase(appear.Get()))}
				}
				return style.Transform{}
			}))
		render(wrap)
	})
}

func traceRunStartedAt(run domain.Run) time.Time {
	if !run.StartedAt.IsZero() {
		return run.StartedAt
	}
	return run.CreatedAt
}

// v1LiveWorkBar shows the active work slot and separately updates its timer,
// status, and disclosure.
func (s *desktop) v1LiveWorkBar(_ palette, t domain.Thread, v *sessionView, row timelineRow) {
	s.v1LiveWorkBarReactive(func() domain.Thread { return t }, v, func() timelineRow { return row })
}

// v1LiveWorkBarReactive keeps a single persistent live tool bar mounted across
// consecutive tool calls (Tool 1 -> Tool 2 -> pause -> Tool 3) so the spinner phase,
// vertical slot cross-glide, horizontal slot width easing, and tool-count cross-fades
// run fluidly in place without tearing down the row.
func (s *desktop) v1LiveWorkBarReactive(thread func() domain.Thread, v *sessionView, rowFn func() timelineRow) {
	c := ui.Current()
	rx := s.rxInit()
	initRow := ui.Untrack(rowFn)
	rowKey := initRow.key
	runID := initRow.runID

	ui.Show(func() bool {
		_ = rx.runsRev.Get()
		st := s.runStateFor(runID)
		return st == domain.Running || st == domain.Dispatching || st == domain.Cancelling
	}, func() {
		expandableFn := func() bool { return len(rowFn().folded) > 0 }
		open := func() bool { return expandableFn() && v != nil && v.isExpanded(rowKey) }
		fold := s.animatedDisclosureProgress(open, s.reduceMotion)
		statsMemo := ui.NewMemo(func() turnTraceStats { return rowFn().traceStats })
		appear := s.traceSegmentAppearance(v, initRow)
		clock := liveClockSignal(true, time.Second)
		info := s.liveTraceInfo(ui.Untrack(thread), v, runID, clock.Get)
		var prior liveToolBarSnapshot
		if v != nil && initRow.isSegment {
			prior = v.liveToolBarSnap[rowKey]
		}
		shown, shownAt := s.liveTraceDwell(func() liveTraceStatus {
			_ = rx.language.Get()
			in := info.Get()
			return liveTraceStatus{
				slot: liveTraceSlot{kind: in.kind, verb: s.liveBarVerbLabel(in, s.isZH()), toolID: in.activeToolID, icon: in.toolIcon},
				hint: in.subText,
			}
		}, prior)
		working := s.trPairSig("Working", "正在工作")
		currentSlot := ui.NewMemo(func() liveTraceSlot {
			slot := shown.Get().slot
			if open() && slot.kind != nowKindWait {
				return liveTraceSlot{kind: nowKindWrite, verb: working()}
			}
			return slot
		})
		waiting := func() bool { return shown.Get().slot.kind == nowKindWait }
		duration := func() time.Duration {
			r := rowFn()
			if r.traceStats.Steps == 0 {
				return 0
			}
			now := clock.Get()
			if d := segmentLiveDuration(r.folded, now); d >= 2*time.Second {
				return d
			}
			if !r.isSegment {
				_ = rx.runsRev.Get()
				run, _ := s.run(runID)
				if start := traceRunStartedAt(run); !start.IsZero() {
					return max(0, now.Sub(start))
				}
			}
			return 0
		}

		previous := ui.NewSignal(liveTraceSlot{})
		flip := ui.NewAnimated(1, ui.Animation{Duration: 260 * time.Millisecond, Ease: ui.Linear})
		ui.Watch(currentSlot.Get, func(cur, prev liveTraceSlot) {
			if prev.verb == "" && v != nil {
				if inherited := v.segInheritedTail[rowKey]; inherited != "" {
					prev = liveTraceSlot{kind: nowKindThink, verb: inherited}
					delete(v.segInheritedTail, rowKey)
				}
			}
			if prev.verb != "" && prev != cur && !s.reduceMotionPeek() && !s.themeWaveActivePeek() {
				previous.Set(prev)
				flip.Jump(0)
				flip.Set(1)
			} else {
				flip.Jump(1)
			}
		})

		s.traceSegmentWrap(initRow, open, appear, func(wrap ui.Element) {
			wrap.Style(s.palStyle(func(p palette) style.Attr {
				if waiting() {
					return style.Of(style.Padding(0, 0, 0, 8), style.BorderWidth(0, 0, 0, 2), style.BorderColor(p.WaitAccent))
				}
				return style.Attr{}
			}))
			wrap.Children(func() {
				barStyle := style.Of(style.Shrink(1), style.MinWidth(0), style.Height(26), style.Padding(0, 8, 0, 2),
					style.Gap(6), style.Radius(7), style.Align(style.Center), style.Justify(style.Start))
				bar := ui.ButtonBase().Key(rowKey+"/toggle").Expanded(open).Disabled(func() bool { return !expandableFn() }).
					Style(barStyle, s.palStyle(func(p palette) style.Attr {
						var trAttr style.Attr
						if !p.InstantTransition && !s.reduceMotion() {
							trAttr = ui.Animate(&ui.Transition{
								Animation: ui.Animation{Duration: 240 * time.Millisecond, Ease: traceSegmentEase},
								Colors:    true, Width: true,
							})
						} else {
							trAttr = p.TransitionAttr
						}
						if !expandableFn() {
							return trAttr
						}
						attrs := style.Of(style.Cursor(style.CursorPointer), trAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))))
						if p.Spring {
							return style.Of(attrs, style.Background(p.RunAccent.Alpha(0.04)))
						}
						return attrs
					})).OnClick(func() {
					if ui.Untrack(expandableFn) && v != nil {
						v.toggleTimelineDetails(rowKey)
					}
				})
				bar.Children(func() {
					slotBox := ui.Box().Key(rowKey+"/flip-slot").Style(
						style.Height(22), style.Overflow(style.Clip), style.NoShrink(true),
						s.palStyle(func(p palette) style.Attr {
							if p.InstantTransition || s.reduceMotion() {
								return style.Attr{}
							}
							return ui.Animate(&ui.Transition{
								Animation: ui.Animation{Duration: 240 * time.Millisecond, Ease: traceSegmentEase},
								Width:     true,
							})
						}),
					)
					slotBox.Children(func() {
						ui.Show(func() bool { return flip.Get() < 0.999 && previous.Get().verb != "" }, func() {
							ui.Row().Key(rowKey+"/flip-out").Style(style.Position(style.Absolute), style.Top(0), style.Left(0),
								style.Height(22), style.Gap(6), style.Align(style.Center), style.NoShrink(true),
								ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(flip.Get()*1.55)) }),
								ui.LivePose(func() style.Transform {
									k := traceSegmentEase(flip.Get())
									return style.Transform{Y: -8 * k, Scale: 1 - 0.04*k, OriginX: style.Frac(0), OriginY: style.Frac(0.5)}
								})).PassThrough(true).Children(func() {
								s.renderLiveTraceSlot(rowFn, rowKey+"/out", previous.Get, false)
							})
						})
						ui.Row().Key(rowKey+"/flip-cur").Style(
							style.Height(22), style.Gap(6), style.Align(style.Center), style.NoShrink(true),
							ui.LiveOpacity(func() float32 {
								raw := flip.Get()
								if raw >= 0.999 {
									return 1
								}
								return ui.EaseOut(clamp01((raw - 0.08) / 0.92))
							}),
							ui.LivePose(func() style.Transform {
								raw := flip.Get()
								if raw >= 0.999 {
									return style.Transform{}
								}
								k := traceSegmentEase(raw)
								return style.Transform{Y: 8 * (1 - k), Scale: 0.96 + 0.04*k, OriginX: style.Frac(0), OriginY: style.Frac(0.5)}
							})).Children(func() {
							s.renderLiveTraceSlot(rowFn, rowKey+"/cur", currentSlot.Get, true)
						})
					})
					s.rememberLiveTraceSlot(v, rowFn, slotBox, currentSlot.Get, shown.Get, shownAt)

					ui.Row().Key(rowKey+"/meta-glide").Style(
						style.Gap(6), style.Align(style.Center), style.Shrink(1), style.MinWidth(0),
						s.palStyle(func(p palette) style.Attr {
							if p.InstantTransition || s.reduceMotion() {
								return style.Attr{}
							}
							return ui.Animate(&ui.Transition{
								Animation: ui.Animation{Duration: 240 * time.Millisecond, Ease: traceSegmentEase},
								Position:  true,
							})
						}),
					).Children(func() {
						ui.Show(func() bool { return statsMemo.Get().Steps > 0 }, func() {
							s.traceBarMeta(nil, func() string {
								_ = rx.language.Get()
								n := statsMemo.Get().Steps
								if s.isZH() {
									return fmt.Sprintf("调用了 %d 个工具", n)
								}
								if n == 1 {
									return "1 tool call"
								}
								return fmt.Sprintf("%d tool calls", n)
							}, s.palColor(func(p palette) style.Color { return p.TextSubtle }))
						})
						ui.Show(func() bool { return duration() >= 2*time.Second }, func() {
							s.traceBarMeta(nil, func() string {
								_ = rx.language.Get()
								return formatWorkDuration(duration(), s.isZH(), true)
							}, s.palColor(func(p palette) style.Color { return p.TextSubtle }))
						})
						ui.Show(func() bool { return statsMemo.Get().EditCalls > 0 }, func() {
							s.traceBarMeta(nil, func() string {
								_ = rx.language.Get()
								n := statsMemo.Get().EditCalls
								if s.isZH() {
									return fmt.Sprintf("编辑了 %d 次", n)
								}
								if n == 1 {
									return "1 edit"
								}
								return fmt.Sprintf("%d edits", n)
							}, s.palColor(func(p palette) style.Color { return p.TextSubtle }))
						})
						ui.Show(func() bool { return statsMemo.Get().RealFailures > 0 }, func() {
							fixedFn := func() bool { return statsMemo.Get().FailuresFixed }
							ui.Show(fixedFn, func() {
								s.traceBarMeta(kubai.RotateCw(), func() string {
									_ = rx.language.Get()
									n := statsMemo.Get().RealFailures
									if s.isZH() {
										return fmt.Sprintf("%d 次失败 · 已修复", n)
									}
									return fmt.Sprintf("%d failed · fixed", n)
								}, s.palColor(func(p palette) style.Color { return p.TextSubtle }))
							}, func() {
								s.traceBarMeta(kubai.X(), func() string {
									_ = rx.language.Get()
									n := statsMemo.Get().RealFailures
									if s.isZH() {
										return fmt.Sprintf("%d 次失败", n)
									}
									return fmt.Sprintf("%d failed", n)
								}, s.palColor(func(p palette) style.Color { return p.FailAccent }))
							})
						})
						s.liveTraceAvatars(rowKey, func() []subagentPanelItem {
							if shown.Get().slot.kind == nowKindWaitSub {
								return info.Get().runningSubs
							}
							return nil
						})
						hint := func() string { return shown.Get().hint }
						ui.Show(func() bool { return !open() && hint() != "" && c.Size().Get().Width >= 480 }, func() {
							ui.Text("·").Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.65) })), style.NoShrink(true))
							ui.Text(hint).Key(rowKey+"/live-sub").Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0)).
								ContentTransition(traceTextMorph(s.reduceMotionPeek(), false))
						})
						ui.Show(expandableFn, func() {
							s.traceFoldChevron(fold)
						})
					})
				})
				ui.Spacer()
				ui.Dynamic(func() {
					_ = rx.runsRev.Get()
					r := rowFn()
					if v != nil {
						_ = v.rxInit().subagentsRev.Get()
						_ = v.rxInit().historyRev.Get()
					}
					items, subs := s.subagentsForWorkRow(v, ui.Untrack(thread).Runtime, r)
					s.turnSubagentsChip(s.palPeek(), rowKey, items, subs)
				})
				ui.Dynamic(func() {
					r := rowFn()
					s.turnHooks(v, rowKey, r.hooks, true)
					s.turnWarnings(s.palPeek(), rowKey, r.warnings)
				})
				s.v1InterruptButton(s.palPeek(), runID, s.isZH())
			})
		})
	})
}

func (s *desktop) renderLiveTraceSlot(rowFn func() timelineRow, key string, slot func() liveTraceSlot, shimmer bool) {
	type glyph struct {
		kind  nowLineKind
		icon  *ui.SVG
		isSpin bool
	}
	accent := s.palColor(func(p palette) style.Color { return p.RunAccent })
	ui.Box().Key(key+"/ic").Style(style.Width(20), style.Height(20), style.Align(style.Center),
		style.Justify(style.Center), style.NoShrink(true)).Children(func() {
		ui.DynamicOn(func() glyph {
			st := slot()
			r := rowFn()
			isSpin := st.kind == nowKindThink && (r.afterReasoning || r.afterToolSeg || len(r.folded) > 0 && r.traceStats.Steps > 0)
			return glyph{st.kind, st.icon, isSpin}
		}, func(g glyph) {
			switch g.kind {
			case nowKindWait:
				ui.Icon(kubai.Clock()).Style(style.FontSize(13.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.WaitAccent })), style.NoShrink(true))
			case nowKindThink:
				if g.isSpin {
					v1SpinningLoaderIcon(key+"/spin", 12.5, accent, s.reduceMotion)
				} else {
					v1LiveStepIcon(key+"/think", kubai.Brain(), 13.5, accent, s.reduceMotion)
				}
			case nowKindExec:
				if g.icon == nil {
					g.icon = kubai.Terminal()
				}
				v1LiveStepIcon(key+"/exec", g.icon, 13, accent, s.reduceMotion)
			default:
				v1SpinningLoaderIcon(key+"/spin", 13, accent, s.reduceMotion)
			}
		})
	})
	liveText(key+"/lbl", func() string { return slot().verb }, func() bool { return shimmer && slot().kind != nowKindWait }, s.reduceMotion).
		Style(style.FontSize(12.5), style.FontWeight(450), style.SingleLine(true), style.NoShrink(true),
			style.TextColor(s.palColor(func(p palette) style.Color {
				if slot().kind == nowKindWait {
					return p.WaitAccent
				}
				return p.TextMuted
			})))
}

func (s *desktop) rememberLiveTraceSlot(v *sessionView, rowFn func() timelineRow, slotBox ui.Element,
	current func() liveTraceSlot, shown func() liveTraceStatus, shownAt func() time.Time,
) {
	if v == nil {
		return
	}
	c := ui.Current()
	size := slotBox.Size()
	ui.Effect(func() {
		row := rowFn()
		if row.isSegment && len(row.folded) > 0 {
			slot, width, spring := current(), size.Get().Width, s.pal().Spring
			if v.liveToolBarSnap == nil {
				v.liveToolBarSnap = make(map[string]liveToolBarSnapshot, 4)
			}
			spanWidth := estimateLiveVerbAndSepWidth(slot.verb)
			if width > 28 {
				spanWidth = max(width-10, 30)
			}
			v.liveToolBarSnap[row.key] = liveToolBarSnapshot{
				kind: slot.kind, icon: slot.icon, verb: slot.verb, verbAndSepW: spanWidth,
				hadSpringTint: spring, shown: shown(), shownAt: shownAt(),
			}
			delete(v.toolSettleAnims, row.key)
		} else if len(row.folded) == 0 && strings.HasPrefix(row.key, "live-tail/") {
			_ = v.rxInit().historyRev.Get()
			if v.liveTailSeenAt == nil {
				v.liveTailSeenAt = make(map[string]time.Time, 4)
				v.liveTailVerb = make(map[string]string, 4)
			}
			v.liveTailSeenAt[row.runID], v.liveTailVerb[row.runID] = c.Now(), current().verb
		}
	})
}

func (s *desktop) traceBarMeta(icon *ui.SVG, text func() string, fg func() style.Color) {
	ui.Text("·").Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.65) })), style.SingleLine(true), style.NoShrink(true))
	ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(style.FontSize(11.5), style.TextColor(fg), style.NoShrink(true))
		}
		txt := ui.Text(text).Style(style.FontSize(11.5), style.FontWeight(480), style.FontFeatures("tnum"),
			style.TextColor(fg), style.SingleLine(true))
		if !s.reduceMotionPeek() {
			txt.ContentTransition(traceTextMorph(false, false))
		}
	})
}

func (s *desktop) traceFoldChevron(fold *ui.Animated) {
	ui.Icon(kubai.ChevronRight()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true),
		ui.LivePose(func() style.Transform { return style.Transform{Rotate: 90 * fold.Get()} }))
}

func (s *desktop) liveTraceAvatars(key string, items func() []subagentPanelItem) {
	ui.Show(func() bool { return len(items()) > 0 }, func() {
		ui.Row().Style(style.Gap(3), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			ui.For(func() []subagentPanelItem {
				values := items()
				return values[:min(len(values), 3)]
			}, func(it subagentPanelItem) string { return it.Entry.ID }, func(it subagentPanelItem) {
				v1SubagentAvatar(s.pal, key+"/sav/"+it.Entry.ID, it.Spec.Executor, it.Info, 18, s.reduceMotion)
			})
		})
	})
}

// turnSubagentsChip renders a unified, whisper-quiet subagent summary chip on both
// live work bars and settled turn receipts. Clicking opens the dedicated right-side
// subagentPanel focused on this turn's subagents while keeping main prose unobstructed.
func (s *desktop) turnSubagentsChip(p palette, key string, items []subagentPanelItem, subs []satOrbSpec) {
	if len(items) == 0 || len(subs) == 0 {
		return
	}
	rx := s.rxInit()
	active := ui.NewMemo(func() bool {
		if !rx.subagentPanelOpen.Get() {
			return false
		}
		return subagentPanelItemIndex(items, rx.selectedSubagentID.Get()) >= 0
	})
	running, failed, priority := 0, 0, 0
	focusID := items[0].Entry.ID
	var executors []string
	for _, item := range items {
		switch {
		case item.Info.IsRunning:
			running++
			if priority < 2 {
				focusID, priority = item.Entry.ID, 2
			}
		case item.Info.IsError:
			failed++
			if priority < 1 {
				focusID, priority = item.Entry.ID, 1
			}
		}
		exec := item.Spec.Executor
		if exec != "" && len(executors) < 3 && !slices.Contains(executors, exec) {
			executors = append(executors, exec)
		}
	}
	label := s.trSig("Toggle subagents panel")
	b := ui.ButtonBase().Key(key+"/subs-toggle").Label(label).Expanded(active.Get).Group().
		Style(style.Height(22), style.Padding(0, 7, 0, 5), style.Gap(5), style.Radius(7), style.Align(style.Center),
			style.NoShrink(true), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
				if active.Get() {
					accent := subagentPanelAccent(p)
					return style.Of(p.TransitionAttr, style.Background(accent.Alpha(0.13)), style.BorderWidth(1), style.BorderColor(accent.Alpha(0.32)))
				}
				hover := style.Hover(style.Background(p.SurfaceHover))
				if failed > 0 {
					return style.Of(p.TransitionAttr, style.Background(p.FailAccent.Alpha(0.10)), hover)
				}
				if running > 0 {
					return style.Of(p.TransitionAttr, style.Background(p.RunAccent.Alpha(0.09)), hover)
				}
				return style.Of(p.TransitionAttr, hover)
			}))
	b.Children(func() {
		if len(executors) > 0 {
			ui.Row().Key(key+"/subs-logos").Style(style.Align(style.Center), style.NoShrink(true)).Children(func() {
				for i, exec := range executors {
					left := float32(0)
					if i > 0 {
						left = -4
					}
					ui.Box().Style(style.Width(15), style.Height(15), style.Radius(7.5), style.Align(style.Center),
						style.Justify(style.Center), style.Margin(0, 0, 0, left), style.Background(s.palColor(func(p palette) style.Color { return p.PanelOpaque })),
						style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })), style.NoShrink(true)).Children(func() {
						runtimeLogo(exec, 10)
					})
				}
			})
		}
		en := fmt.Sprintf("%d subagents", len(items))
		if len(items) == 1 {
			en = "1 subagent"
		}
		ui.Text(s.trPairSig(en, fmt.Sprintf("%d 个子智能体", len(items)))).
			Style(style.FontSize(11), style.FontWeight(570), style.FontFeatures("tnum"), style.SingleLine(true), s.palStyle(func(p palette) style.Attr {
				switch {
				case active.Get():
					return style.TextColor(subagentPanelAccent(p))
				case failed > 0:
					return style.TextColor(p.FailAccent)
				case running > 0:
					return style.TextColor(p.RunAccent)
				default:
					return style.Of(style.TextColor(p.TextMuted), style.GroupHover(style.TextColor(p.Text)))
				}
			}))
		if failed > 0 {
			ui.Textf("· %d", failed).Style(style.FontSize(10.5), style.FontWeight(600),
				style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.FailAccent })), style.SingleLine(true))
		}
	}).OnClick(func() {
		if active.Peek() {
			s.setSubagentPanelOpen(false)
		} else {
			s.setSubagentFilterAgent("")
			s.setSelectedSubagentID(focusID)
			s.setSubagentPanelOpen(true)
		}
	})
	overlay.Tooltip(b, label, overlay.TooltipProps{})
}

// v1NowLine renders a fallback standalone live status bar when explicitly emitted.
func (s *desktop) v1NowLine(p palette, t domain.Thread, v *sessionView, row timelineRow) {
	c := ui.Current()
	rx := s.rxInit()
	ui.Show(func() bool {
		_ = rx.runsRev.Get()
		st := s.runStateFor(row.runID)
		return st == domain.Running || st == domain.Dispatching || st == domain.Cancelling
	}, func() {
		clock := liveClockSignal(true, time.Second)
		info := s.liveTraceInfo(t, v, row.runID, clock.Get)
		waiting := func() bool { return info.Get().kind == nowKindWait }
		wide := func() bool { return c.Size().Get().Width >= 480 }
		line := ui.Row().Key("v1-now-"+row.runID).Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 6, 0, 4),
			style.Gap(8), style.Align(style.Center), s.palStyle(func(p palette) style.Attr {
				attrs := traceCollapseTransition(p, s.reduceMotion())
				if waiting() {
					return style.Of(attrs, style.Padding(0, 6, 0, 10), style.BorderWidth(0, 0, 0, 2), style.BorderColor(p.WaitAccent))
				}
				return attrs
			}))
		line.Children(func() {
			ui.Box().Key("v1-now-ic-slot-"+row.runID).Style(style.Width(20), style.Height(20), style.Align(style.Center),
				style.Justify(style.Center), style.NoShrink(true)).Children(func() {
				accent := s.palColor(func(p palette) style.Color { return p.RunAccent })
				ui.DynamicOn(func() nowLineKind { return info.Get().kind }, func(kind nowLineKind) {
					ui.Box().Style(style.Width(20), style.Height(20), style.Align(style.Center), style.Justify(style.Center),
						s.palStyle(func(p palette) style.Attr { return traceIconCrossfadeTransition(p, s.reduceMotion()) })).Children(func() {
						switch kind {
						case nowKindWait:
							ui.Icon(kubai.Clock()).Style(style.FontSize(14), style.TextColor(s.palColor(func(p palette) style.Color { return p.WaitAccent })), style.NoShrink(true))
						case nowKindThink:
							v1LiveStepIcon("v1-now-ic-"+row.runID, kubai.Brain(), 14, accent, s.reduceMotion)
						default:
							v1SpinningLoaderIcon("v1-now-ic-"+row.runID, 14, accent, s.reduceMotion)
						}
					})
				})
			})

			liveText("v1-now-lbl-"+row.runID, func() string {
				_ = rx.language.Get()
				return s.liveBarVerbLabel(info.Get(), s.isZH())
			}, func() bool { return !waiting() }, s.reduceMotion).Style(style.FontSize(12.5), style.FontWeight(600),
				style.SingleLine(true), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
					if waiting() {
						return p.WaitAccent
					}
					return p.Text
				}))).ContentTransition(traceTextMorph(s.reduceMotionPeek(), false))

			s.liveTraceAvatars("now/"+row.runID, func() []subagentPanelItem {
				if st := info.Get(); st.kind == nowKindWaitSub {
					return st.runningSubs
				}
				return nil
			})
			ui.Show(func() bool { return wide() && info.Get().subText != "" }, func() {
				ui.Text(func() string { return info.Get().subText }).Key("v1-now-sub-"+row.runID).
					Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0)).
					ContentTransition(traceTextMorph(s.reduceMotionPeek(), false))
			}, func() { ui.Spacer() })
			start := ui.NewMemo(func() time.Time {
				_ = rx.runsRev.Get()
				run, _ := s.run(row.runID)
				return traceRunStartedAt(run)
			})
			ui.Show(func() bool { return wide() && !start.Get().IsZero() }, func() {
				ui.Text(func() string {
					_ = rx.language.Get()
					return formatWorkDuration(max(0, clock.Get().Sub(start.Get())), s.isZH(), true)
				}).Style(style.FontFeatures("tnum"), style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true))
			})
			s.v1InterruptButton(p, row.runID, s.isZH())
		})
	})
}

// ============================================================================
// V1 TurnSummary Receipt & Interrupted / Failed Turn Bars (SPEC §5.7, §5.8)
// ============================================================================

type turnTraceStats struct {
	Steps          int
	EditCalls      int
	EditedFiles    int
	HasVerify      bool
	VerifyPassed   bool
	VerifyLabel    string
	RealFailures   int
	FailuresFixed  bool
	Subagents      int
	SubagentFailed int
	ThoughtCount   int
}

func (s *desktop) collectTurnTraceStats(rows []timelineRow, turnChanges *domain.TurnChanges) turnTraceStats {
	var st turnTraceStats
	// A successful Codex shell step's receipt depends on the command.
	// Parse stdout when its detail is opened, or when discriminating errors.
	var lastCommand string
	var lastShell parsedTool
	receiptTool := func(e domain.Entry) parsedTool {
		raw, shell := strings.CutPrefix(e.Title, "Shell · ")
		if shell && raw != "" && (e.Status == "completed" || e.Status == "completed (0)") && (e.ExitCode == nil || *e.ExitCode == 0) {
			if raw != lastCommand {
				lastCommand, lastShell = raw, s.classifyShellCommand(raw, false, e.ExitCode)
			}
			return lastShell
		}
		return s.classifyToolEntry(e)
	}
	fileSet := make(map[string]struct{}, 8)
	if turnChanges != nil {
		for _, f := range turnChanges.Files {
			fileSet[normalizeEditFileKey(f.Path)] = struct{}{}
		}
	}
	for _, r := range rows {
		switch r.kind {
		case timelineRowToolGroup, timelineRowToolStep:
			for _, e := range r.tools {
				pt := receiptTool(e)
				st.Steps++
				if pt.Category == toolCatEdit || (pt.Category == toolCatScript && (len(pt.EditFiles) > 0 || pt.FileKey != "")) {
					st.EditCalls++
				}
				if pt.Category == toolCatEdit || pt.Category == toolCatScript {
					for _, f := range pt.EditFiles {
						if k := normalizeEditFileKey(f.Path); k != "" {
							fileSet[k] = struct{}{}
						}
					}
					if pt.FileKey != "" {
						fileSet[normalizeEditFileKey(pt.FileKey)] = struct{}{}
					}
				}
				if pt.IsRealError {
					st.RealFailures++
				}
				if pt.IsVerify && !pt.IsRunning && !pt.IsInterrupted {
					st.HasVerify = true
					st.VerifyPassed = !pt.IsRealError
					if pt.Category == toolCatTest {
						st.VerifyLabel = "test"
					} else {
						st.VerifyLabel = "build"
					}
				}
			}
		case timelineRowSubagentGroup:
			for _, e := range r.tools {
				info := s.parseSubagentEntry(e)
				st.Steps++
				st.Subagents++
				if info.IsError {
					st.SubagentFailed++
				}
			}
		case timelineRowEntry:
			if r.entry.Kind == "reasoning" {
				if len(r.tools) > 1 {
					st.ThoughtCount += len(r.tools)
				} else if strings.TrimSpace(r.entry.Text) != "" {
					st.ThoughtCount++
				}
			}
		}
	}
	st.EditedFiles = len(fileSet)
	if st.RealFailures > 0 && st.HasVerify && st.VerifyPassed {
		st.FailuresFixed = true
	}
	return st
}

// subagentsForWorkRow returns the subagents relevant to a work header or interrupted bar.
// Whole-turn bars and the newest live bar report the full run. Other segment
// bars report the subagents that belong to their own steps.
func (s *desktop) subagentsForWorkRow(v *sessionView, parentRuntime string, row timelineRow) ([]subagentPanelItem, []satOrbSpec) {
	items, sats := s.collectSubagentsForRun(v, row.runID, parentRuntime)
	if !row.isSegment || row.showTurnSubagents || len(items) == 0 {
		return items, sats
	}
	want := make(map[string]struct{}, 4)
	for _, f := range row.folded {
		if f.kind == timelineRowSubagentGroup {
			for _, tool := range f.tools {
				want[tool.ID] = struct{}{}
			}
		}
	}
	if len(want) == 0 {
		return nil, nil
	}
	var outItems []subagentPanelItem
	var outSats []satOrbSpec
	for i, it := range items {
		if _, ok := want[it.Entry.ID]; ok {
			outItems = append(outItems, it)
			outSats = append(outSats, sats[i])
		}
	}
	return outItems, outSats
}

// segmentPreviewHint returns a concise count-only inline hint for a collapsed tool/thought
// segment bar (e.g. aggregate explore counts or reasoning headline), never exposing individual
// raw tool commands or file paths while collapsed.
func (s *desktop) segmentPreviewHint(folded []timelineRow) string {
	if len(folded) == 1 {
		f := &folded[0]
		if f.kind == timelineRowEntry && f.entry.Kind == "reasoning" {
			if len(f.tools) > 1 {
				return truncateInline(pickReasoningGroupHeadline(f.tools), 48)
			}
			return truncateInline(cleanReasoningFirstLine(f.entry.Text), 48)
		}
	}
	var tool *timelineRow
	for i := range folded {
		switch folded[i].kind {
		case timelineRowToolStep, timelineRowToolGroup:
			if tool != nil {
				return ""
			}
			tool = &folded[i]
		}
	}
	if tool == nil || tool.kind != timelineRowToolGroup {
		return ""
	}
	limit := 44
	if len(folded) == 1 {
		limit = 48
	}
	return truncateInline(s.toolSummary(tool).exploreLabel, limit)
}

// segmentLeadIcon picks a consistent tool icon for collapsed tool segment bars
// ("调用了 N 个工具" / "N tool calls") so single-tool segments never show mismatched
// document/file icons next to a generic tool-call summary.
func (s *desktop) segmentLeadIcon(folded []timelineRow) *ui.SVG {
	hasSubagent := false
	for i := range folded {
		switch folded[i].kind {
		case timelineRowToolStep, timelineRowToolGroup:
			return kubai.Wrench()
		case timelineRowSubagentGroup:
			hasSubagent = true
		}
	}
	if hasSubagent {
		return kubai.GitFork()
	}
	return kubai.Wrench()
}

func turnHeaderDividerColor(p palette) style.Color {
	if p.Spring && !p.Dark {
		return style.Hex("#E5E0D3").Alpha(0.82)
	}
	if p.Dark {
		return p.Border.Alpha(0.62)
	}
	return p.Border.Alpha(0.68)
}

func renderTurnHeaderDivider[P paletteValue](pal P) {
	ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Margin(5, 0, 0, 0),
		style.Background(func() style.Color { return turnHeaderDividerColor(readPalette(pal)) }))
}

// v1LiveTurnHeader renders the calm top turn header ("已工作 N 秒") with a crisp full-width
// 1px divider line directly beneath it, matching settled v1TurnSummary in exact 32px geometry
// so the divider line stays anchored from live execution through settle with zero vertical jump.
func (s *desktop) v1LiveTurnHeader(p palette, t domain.Thread, row timelineRow) {
	rx := s.rxInit()
	clock := liveClockSignal(row.isLive, time.Second)
	label := func() string {
		_ = rx.language.Get()
		dur := row.duration
		if row.isLive {
			_ = rx.runsRev.Get()
			start := row.startedAt
			if run, ok := s.run(row.runID); ok {
				if runStart := traceRunStartedAt(run); !runStart.IsZero() {
					start = runStart
				}
			}
			if !start.IsZero() {
				dur = max(0, clock.Get().Sub(start))
			}
		}
		if s.isZH() {
			return "已工作 " + formatWorkDuration(dur, true, row.isLive)
		}
		if row.isLive {
			return "Working for " + formatWorkDuration(dur, false, true)
		}
		return "Worked for " + formatWorkDuration(dur, false, false)
	}
	v := s.sessions[t.ID]
	hdrSettleAnim, hdrSettle := s.stepSettleState(v, "turn-hdr/"+row.runID, row.isLive, func() liveStepSnapshot {
		return liveStepSnapshot{hadShimmer: true}
	})
	if row.isLive && v != nil && row.runID != "" {
		if v.liveStepSnap == nil {
			v.liveStepSnap = make(map[string]liveStepSnapshot, 8)
		}
		v.liveStepSnap["turn-hdr-meta/"+row.runID] = liveStepSnapshot{hadShimmer: true}
		delete(v.stepSettleAnims, "turn-hdr-meta/"+row.runID)
	}
	hdr := ui.Column().Key(row.key+"/wrap").Style(style.Width(style.Fill), s.palStyle(func(p palette) style.Attr {
		if !row.isLive || p.InstantTransition || s.reduceMotion() || s.themeWaveActive() {
			return instantTransitionAttr
		}
		return style.Of(style.Enter(style.Opacity(0), style.Y(6)),
			ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 220 * time.Millisecond, Ease: motion.SoftEase}, Opacity: true, Pose: true}))
	}))
	hdr.Children(func() {
		ui.Row().Key(row.key+"/bar").Style(style.Shrink(1), style.MinWidth(0), style.Height(26),
			style.Padding(0, 6, 0, 2), style.Gap(6), style.Align(style.Center), style.Justify(style.Start)).Children(func() {
			ui.Box().Key(row.key+"/ic-slot").Style(style.Width(20), style.Height(20), style.Align(style.Center),
				style.Justify(style.Center), style.NoShrink(true)).Children(func() { runtimeLogo(t.Runtime, 13.5) })
			if row.isLive {
				liveText(row.key+"/live-lbl", label, true, s.reduceMotion).
					Style(style.FontSize(12), style.FontWeight(540), style.FontFeatures("tnum"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
			} else {
				lblEl := ui.Text(label).Key(row.key+"/live-lbl").
					Style(style.FontSize(12), style.FontWeight(540), style.FontFeatures("tnum"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
				if hdrSettle != nil && hdrSettleAnim != nil {
					applySettlingShimmerMask(lblEl, hdrSettle)
				}
			}
		})
		renderTurnHeaderDivider(s.pal)
	})
}

// v1TurnSummary renders a flat horizontal disclosure header for completed, interrupted,
// failed, or interleaved tool/thought segment bars. Top-level settled turn headers keep
// label + chevron grouped on the left with a full-width 1px divider directly underneath.
func (s *desktop) v1TurnSummary(p palette, t domain.Thread, v *sessionView, row timelineRow) {
	c := ui.Current()
	runState := s.runStateFor(row.runID)
	stats := row.traceStats
	open := func() bool { return v.isExpanded(row.key) }
	expandable := len(row.folded) > 0
	showTurnDivider := !row.isSegment && !s.isRunActiveState(row.runID)
	subItems, subs := s.subagentsForWorkRow(v, t.Runtime, row)

	label := func() string {
		_ = s.rxInit().language.Get()
		zh := s.isZH()
		leadLbl := s.workHeaderLabel(row.duration, false)
		if row.isSegment {
			switch {
			case stats.Steps > 0 && stats.ThoughtCount > 0:
				if zh {
					leadLbl = fmt.Sprintf("思考并调用了 %d 个工具", stats.Steps)
				} else if stats.Steps == 1 {
					leadLbl = "Thought · 1 tool"
				} else {
					leadLbl = fmt.Sprintf("Thought · %d tools", stats.Steps)
				}
			case stats.Steps > 0:
				if zh {
					leadLbl = fmt.Sprintf("调用了 %d 个工具", stats.Steps)
				} else if stats.Steps == 1 {
					leadLbl = "1 tool call"
				} else {
					leadLbl = fmt.Sprintf("%d tool calls", stats.Steps)
				}
			case stats.ThoughtCount > 0:
				if row.duration >= time.Second {
					if zh {
						leadLbl = "思考了 " + formatWorkDuration(row.duration, true, false)
					} else {
						leadLbl = "Thought for " + formatWorkDuration(row.duration, false, false)
					}
				} else if zh {
					leadLbl = "已思考"
				} else {
					leadLbl = "Thought"
				}
			}
		} else if runState == domain.Failed {
			if zh {
				if row.duration > 0 {
					leadLbl = "运行失败 " + formatWorkDuration(row.duration, zh, false)
				} else {
					leadLbl = "运行失败"
				}
			} else {
				leadLbl = "Run failed"
			}
		} else if runState == domain.Interrupted {
			if zh {
				if row.duration > 0 {
					leadLbl = "已中断 " + formatWorkDuration(row.duration, zh, false)
				} else {
					leadLbl = "已中断"
				}
			} else {
				leadLbl = "Interrupted"
			}
		}

		return leadLbl
	}
	showStepMeta := stats.Steps > 0 && !row.isSegment
	segHint := func() string {
		_ = s.rxInit().language.Get()
		if row.isSegment {
			return s.segmentPreviewHint(row.folded)
		}
		return ""
	}
	titleCol := s.palColor(func(p palette) style.Color {
		if !row.isSegment && runState == domain.Failed {
			return p.FailAccent
		}
		return p.TextMuted
	})

	reduceMotion := s.reduceMotionPeek()
	var settleAnim *toolBarSettleAnim
	var settle *ui.Animated
	var hdrMetaSettle *ui.Animated
	if showTurnDivider && v != nil && row.runID != "" {
		_, hdrMetaSettle = s.stepSettleState(v, "turn-hdr-meta/"+row.runID, false, nil)
	}
	if row.isSegment && !showTurnDivider && v != nil {
		if snap, hadLive := v.liveToolBarSnap[row.key]; hadLive {
			delete(v.liveToolBarSnap, row.key)
			if !reduceMotion && !s.bgResumeSnap && !s.windowHidden && stats.Steps > 0 {
				if v.toolSettleAnims == nil {
					v.toolSettleAnims = make(map[string]*toolBarSettleAnim, 4)
				}
				v.toolSettleAnims[row.key] = &toolBarSettleAnim{snap: snap, startedAt: c.Now()}
			}
		}
		settleAnim = v.toolSettleAnims[row.key]
		if settleAnim != nil {
			const settleDur = 300 * time.Millisecond
			elapsed := c.Now().Sub(settleAnim.startedAt)
			if reduceMotion || s.bgResumeSnap || s.windowHidden || elapsed >= settleDur {
				delete(v.toolSettleAnims, row.key)
				settleAnim = nil
			} else {
				settle = ui.NewAnimated(clamp01(float32(elapsed)/float32(settleDur)), ui.Animation{})
				ui.Watch(func() bool { return s.reduceMotion() || s.themeWaveActive() || s.rxInit().windowHidden.Get() },
					func(snap, _ bool) {
						if snap {
							settle.Jump(1)
						} else if rem := settleDur - c.Now().Sub(settleAnim.startedAt); rem > 0 {
							settle.Animate(1, ui.Animation{Duration: rem, Ease: ui.Linear})
						} else {
							settle.Jump(1)
						}
					})
				ui.Watch(settle.Settled, func(rest, _ bool) {
					if rest && settle.Peek() >= 1 && v.toolSettleAnims[row.key] == settleAnim {
						delete(v.toolSettleAnims, row.key)
					}
				})
			}
		}
	}
	var fold *ui.Animated
	if expandable {
		fold = s.animatedDisclosureProgress(open, s.reduceMotion)
	}

	renderRow := func(headerRow ui.Element) {
		headerRow.Children(func() {
			metaSep := func() {
				ui.Text("·").Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.75) })), style.SingleLine(true), style.NoShrink(true))
			}
			subtle := s.palColor(func(p palette) style.Color { return p.TextSubtle })
			failure := s.palColor(func(p palette) style.Color { return p.FailAccent })
			metaItem := func(icon *ui.SVG, label string, fg func() style.Color) {
				s.traceBarMeta(icon, func() string { return label }, fg)
			}
			renderContents := func() {
				if settle != nil {
					s.traceSettlingIcon(row, settleAnim.snap, settle)
				} else {
					ui.Box().Key(row.key+"/ic-slot").Style(style.Width(20), style.Height(20), style.Align(style.Center),
						style.Justify(style.Center), style.NoShrink(true)).Children(func() {
						if !row.isSegment {
							runtimeLogo(t.Runtime, 13.5)
						} else if stats.Steps == 0 && stats.ThoughtCount > 0 {
							ui.Icon(kubai.Brain()).Style(style.FontSize(13), style.TextColor(s.palColor(reasoningNarrationIcon)), style.NoShrink(true))
						} else {
							ui.Icon(s.segmentLeadIcon(row.folded)).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
						}
					})
				}
				ui.Text(label).Key(row.key+"/live-lbl").Style(style.FontSize(12.5), style.FontWeight(450),
					style.FontFeatures("tnum"), style.TextColor(titleCol), style.SingleLine(true), style.NoShrink(true)).
					ContentTransition(traceTextMorph(reduceMotion, false))
				metaWrapStyle := style.Attr{}
				if hdrMetaSettle != nil {
					metaWrapStyle = style.Of(
						ui.LiveOpacity(func() float32 {
							raw := hdrMetaSettle.Get()
							if raw >= 0.999 {
								return 1
							}
							return ui.EaseOut(clamp01((raw - 0.06) / 0.94))
						}),
						ui.LivePose(func() style.Transform {
							raw := hdrMetaSettle.Get()
							if raw >= 0.999 {
								return style.Transform{}
							}
							return style.Transform{X: -3 * (1 - traceSegmentEase(raw))}
						}),
					)
				}
				renderMetaGroup := func() {
					ui.DynamicOn(func() bool {
						_ = s.rxInit().language.Get()
						return s.isZH()
					}, func(zh bool) {

						if showStepMeta {
							stepTxt := fmt.Sprintf("%d 步", stats.Steps)
							if !zh {
								stepTxt = fmt.Sprintf("%d steps", stats.Steps)
							}
							metaItem(nil, stepTxt, subtle)
						}

						if row.isSegment && stats.Steps > 0 && row.duration >= 2*time.Second {
							metaItem(nil, formatWorkDuration(row.duration, zh, false), subtle)
						}

						if row.isSegment {
							if stats.EditCalls > 0 {
								lbl := fmt.Sprintf("编辑了 %d 次", stats.EditCalls)
								if !zh {
									if stats.EditCalls == 1 {
										lbl = "1 edit"
									} else {
										lbl = fmt.Sprintf("%d edits", stats.EditCalls)
									}
								}
								metaItem(nil, lbl, subtle)
							}
						} else if stats.EditedFiles > 0 {
							lbl := fmt.Sprintf("编辑 %d 个文件", stats.EditedFiles)
							if !zh {
								lbl = fmt.Sprintf("Edited %d files", stats.EditedFiles)
							}
							metaItem(nil, lbl, subtle)
						} else if stats.EditCalls > 0 {
							lbl := fmt.Sprintf("编辑了 %d 次", stats.EditCalls)
							if !zh {
								if stats.EditCalls == 1 {
									lbl = "1 edit"
								} else {
									lbl = fmt.Sprintf("%d edits", stats.EditCalls)
								}
							}
							metaItem(nil, lbl, subtle)
						}
						if stats.RealFailures > 0 {
							if stats.FailuresFixed {
								lbl := fmt.Sprintf("%d 次失败 · 已修复", stats.RealFailures)
								if !zh {
									lbl = fmt.Sprintf("%d failed · fixed", stats.RealFailures)
								}
								metaItem(kubai.RotateCw(), lbl, subtle)
							} else {
								lbl := fmt.Sprintf("%d 次失败", stats.RealFailures)
								if !zh {
									lbl = fmt.Sprintf("%d failed", stats.RealFailures)
								}
								metaItem(kubai.X(), lbl, failure)
							}
						}
						if stats.Subagents > 0 && len(subItems) == 0 {
							lbl := fmt.Sprintf("%d 个子智能体", stats.Subagents)
							if stats.SubagentFailed > 0 {
								lbl = fmt.Sprintf("子智能体 %d 个 · %d 失败", stats.Subagents, stats.SubagentFailed)
							} else if !zh {
								lbl = fmt.Sprintf("%d subagents", stats.Subagents)
							}
							fg := s.palColor(subagentPanelAccent)
							if stats.SubagentFailed > 0 {
								fg = failure
							}
							metaItem(nil, lbl, fg)
						}
						if !row.isSegment && stats.ThoughtCount > 0 && stats.Steps == 0 {
							s.thoughtCountChip(p, t.Runtime, row.key+"/thoughts", stats.ThoughtCount)
						}

					})
				}
				if hdrMetaSettle != nil {
					ui.Row().Key(row.key+"/hdr-meta-reveal").Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true), metaWrapStyle).Children(renderMetaGroup)
				} else {
					renderMetaGroup()
				}
				ui.Show(func() bool { return !open() && segHint() != "" }, func() {
					hintReveal := style.Attr{}
					if settle != nil {
						hintReveal = ui.LiveOpacity(func() float32 {
							raw := settle.Get()
							if raw >= 0.999 {
								return 1
							}
							return ui.EaseOut(clamp01((raw - 0.16) / 0.84))
						})
					}
					ui.Row().Key(row.key+"/seg-hint-wrap").Style(style.Gap(6), style.Align(style.Center), style.Shrink(1), style.MinWidth(0), hintReveal).Children(func() {
						metaSep()
						ui.Text(segHint).Key(row.key+"/live-sub").Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true),
							style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0)).
							ContentTransition(traceTextMorph(reduceMotion, false))
					})
				})
				if fold != nil {
					if hdrMetaSettle != nil {
						ui.Box().Key(row.key+"/chev-reveal").Style(style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), metaWrapStyle).Children(func() {
							s.traceFoldChevron(fold)
						})
					} else {
						s.traceFoldChevron(fold)
					}
				}
			}

			if expandable {
				bar := ui.ButtonBase().Key(row.key+"/toggle").Expanded(open).
					Style(style.Shrink(1), style.MinWidth(0), style.Height(26), style.Padding(0, 8, 0, 2), style.Gap(6),
						style.Radius(7), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))))
						}),
					).OnClick(func() {
					if !row.isSegment && !v.isExpanded(row.key) {
						v.collapseFoldedReasonings(row.folded)
					}
					v.toggleTimelineDetails(row.key)
				})
				if settle != nil && settleAnim.snap.hadSpringTint {
					bar.Style(style.Background(s.palColor(func(p palette) style.Color {
						return p.RunAccent.Alpha(0.04 * (1 - traceSegmentEase(settle.Get())))
					})))
				}
				bar.Children(renderContents)
			} else {
				ui.Row().Key(row.key+"/bar").Style(style.Shrink(1), style.MinWidth(0), style.Height(26),
					style.Padding(0, 6, 0, 2), style.Gap(6), style.Align(style.Center), style.Justify(style.Start)).
					Children(renderContents)
			}

			ui.Spacer()

			s.turnSubagentsChip(p, row.key, subItems, subs)
			s.turnHooks(v, row.key, row.hooks, false)
			s.turnWarnings(p, row.key, row.warnings)
			if settle != nil {
				ui.Show(func() bool { return settle.Get() < 0.65 }, func() {
					stopLbl := s.trPairSig("Interrupt", "中断")
					ui.Row().Key(row.key+"/stop-ghost").Style(
						style.Height(22), style.Padding(0, 6), style.Gap(4), style.Radius(7),
						style.Align(style.Center), style.NoShrink(true),
						ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(settle.Get()/0.55)) }),
						ui.LivePose(func() style.Transform {
							k := traceSegmentEase(clamp01(settle.Get() / 0.65))
							return style.Transform{X: 4 * k, Scale: 1 - 0.04*k, OriginX: style.Frac(1), OriginY: style.Frac(0.5)}
						}),
					).IgnoreInput(true).Children(func() {
						ui.Box().Style(style.Height(16), style.Padding(0, 4.5), style.Radius(4), style.Align(style.Center),
							style.Justify(style.Center), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
								return style.Of(style.Background(p.Surface.Alpha(0.85)), style.BorderColor(p.Border.Alpha(0.75)))
							})).Children(func() {
							ui.Text("Esc").Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(9.5), style.FontWeight(540), style.SingleLine(true),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.85) })))
						})
						ui.Text(stopLbl).Style(style.FontSize(11.5), style.FontWeight(500), style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
					})
				})
			}
		})
	}

	if showTurnDivider {
		ui.Column().Key(row.key + "/wrap").Style(style.Width(style.Fill)).Children(func() {
			renderRow(ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)))
			renderTurnHeaderDivider(s.pal)
		})
		return
	}

	appear := s.traceSegmentAppearance(v, row)
	s.traceSegmentWrap(row, open, appear, renderRow)
}

func (s *desktop) traceSettlingIcon(row timelineRow, snap liveToolBarSnapshot, settle *ui.Animated) {
	eased := func() float32 { return traceSegmentEase(settle.Get()) }
	outIcon := snap.icon
	if snap.kind == nowKindThink || outIcon == nil {
		outIcon = kubai.Loader()
	}
	ui.Row().Key(row.key+"/ic-settle-group").Style(style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.Box().Key(row.key+"/ic-slot").Style(style.Width(20), style.Height(22), style.Overflow(style.Clip), style.NoShrink(true)).Children(func() {
			ui.Show(func() bool { return settle.Get() < 0.999 }, func() {
				ui.Box().Key(row.key+"/ic-settle-out").Style(style.Position(style.Absolute), style.Top(0), style.Left(0),
					style.Width(20), style.Height(22), style.Align(style.Center), style.Justify(style.Center),
					ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(settle.Get()*1.55)) }),
					ui.LivePose(func() style.Transform {
						k := eased()
						return style.Transform{Y: -7 * k, Scale: 1 - 0.08*k, OriginX: style.Frac(0.5), OriginY: style.Frac(0.5)}
					})).IgnoreInput(true).Children(func() {
					ui.Icon(outIcon).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.RunAccent.Alpha(0.85) })), style.NoShrink(true))
				})
			})
			ui.Box().Key(row.key+"/ic-settle-in").Style(style.Width(20), style.Height(22), style.Align(style.Center), style.Justify(style.Center),
				ui.LiveOpacity(func() float32 { return ui.EaseOut(clamp01((settle.Get() - 0.08) / 0.92)) }),
				ui.LivePose(func() style.Transform {
					k := eased()
					return style.Transform{Y: 7 * (1 - k), Scale: 0.92 + 0.08*k, OriginX: style.Frac(0.5), OriginY: style.Frac(0.5)}
				})).Children(func() {
				ui.Icon(s.segmentLeadIcon(row.folded)).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
			})
		})
		if snap.verb != "" {
			width := func() float32 { return snap.verbAndSepW * (1 - eased()) }
			ui.Show(func() bool { return width() > 0.25 }, func() {
				ui.Box().Key(row.key+"/settle-verb-collapse").Style(style.Width(width), style.Height(22),
					style.Overflow(style.Clip), style.NoShrink(true)).Children(func() {
					ui.Row().Style(style.Height(22), style.Padding(0, 0, 0, 6), style.Gap(6), style.Align(style.Center),
						ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(settle.Get()*2.5)) }),
						ui.LivePose(func() style.Transform { return style.Transform{Y: -7 * eased()} }),
					).Children(func() {
						ui.Text(snap.verb).Style(style.FontSize(12.5), style.FontWeight(450), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
						ui.Text("·").Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.65) })), style.NoShrink(true))
					})
				})
			})
		}
	})
}

// v1InterruptedBar renders a single unified bar for an interrupted turn matching the
// turn-header grammar (label + chevron on left, chips/Continue on right, 1px divider below).
func (s *desktop) v1InterruptedBar(p palette, t domain.Thread, v *sessionView, row timelineRow) {
	rx := s.rxInit()
	st := row.traceStats
	open := func() bool { return v.isExpanded(row.key) }
	expandable := len(row.folded) > 0
	subItems, subs := s.subagentsForWorkRow(v, t.Runtime, row)

	var fold *ui.Animated
	if expandable {
		fold = s.animatedDisclosureProgress(open, s.reduceMotion)
	}
	interrupted := s.trSig("Interrupted")
	leadLabel := func() string {
		if row.duration > 0 {
			return fmt.Sprintf("%s %s", interrupted(), formatWorkDuration(row.duration, s.isZH(), false))
		}
		return interrupted()
	}
	noteText := func() string {
		_ = rx.language.Get()
		zh := s.isZH()

		var noteParts []string
		// The runtime's own confirmation ("已中断当前回合", "Codex confirmed interruption.")
		// only repeats the lead label, so it is dropped rather than shown twice in one line.
		if detail := strings.TrimRight(strings.TrimSpace(s.tr(strings.TrimSpace(row.entry.Text))), "。."); detail != "" && !isRedundantInterruptNote(detail, s.tr("Interrupted")) {
			noteParts = append(noteParts, detail)
		}
		if st.Steps > 0 {
			if zh {
				noteParts = append(noteParts, fmt.Sprintf("已完成 %d 步", st.Steps))
			} else {
				noteParts = append(noteParts, fmt.Sprintf("%d steps completed", st.Steps))
			}
		}
		if st.EditedFiles > 0 {
			if zh {
				noteParts = append(noteParts, "已完成的改动保留在工作区")
			} else {
				noteParts = append(noteParts, "completed edits preserved in worktree")
			}
		}
		note := strings.Join(noteParts, " · ")
		if note == "" && !expandable {
			if zh {
				note = "你在执行中途按了 Esc"
			} else {
				note = "Stopped before completion"
			}
		}

		return note
	}

	ui.Column().Key("v1-intr-bar-" + row.runID).Style(style.Width(style.Fill)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
			renderContents := func() {
				ui.Box().Style(style.Width(20), style.Height(20)).Style(style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true)).Children(func() {
					runtimeLogo(t.Runtime, 13.5)
				})
				ui.Text(leadLabel).Style(style.FontSize(12), style.FontWeight(540), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
				ui.Show(func() bool { return noteText() != "" }, func() {
					ui.Text("·").Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.75) })), style.SingleLine(true), style.NoShrink(true))
					ui.Text(noteText).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
				})
				if fold != nil {
					s.traceFoldChevron(fold)
				}
			}

			if expandable {
				ui.ButtonBase().Key(row.key+"/toggle").Expanded(open).
					Style(style.Shrink(1), style.MinWidth(0), style.Height(26), style.Padding(0, 8, 0, 2), style.Gap(6),
						style.Radius(7), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))))
						}),
					).OnClick(func() {
					if !row.isSegment && !v.isExpanded(row.key) {
						v.collapseFoldedReasonings(row.folded)
					}
					v.toggleTimelineDetails(row.key)
				}).Children(renderContents)
			} else {
				ui.Row().Key(row.key+"/bar").Style(style.Shrink(1), style.MinWidth(0), style.Height(26),
					style.Padding(0, 6, 0, 2), style.Gap(6), style.Align(style.Center), style.Justify(style.Start)).
					Children(renderContents)
			}

			ui.Spacer()

			s.turnSubagentsChip(p, row.key, subItems, subs)
			s.turnHooks(v, row.key, row.hooks, false)
			s.turnWarnings(p, row.key, row.warnings)

			if row.showContinue {
				contLbl := s.trSig("Continue")
				contBtn := ui.ButtonBase().Key("v1-intr-cont-"+row.runID).Label(contLbl).
					Style(style.Height(24), style.Padding(0, 8), style.Gap(5), style.Radius(6), style.Align(style.Center),
						style.NoShrink(true), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover)))
						}),
					).Disabled(func() bool { return !rx.connected.Get() })
				contBtn.Children(func() {
					ui.Icon(kubai.RotateCw()).Style(style.Width(11.5), style.Height(11.5)).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.NoShrink(true))
					ui.Text(contLbl).Style(style.FontSize(11.5), style.FontWeight(560), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
				}).OnClick(func() {
					v.setDraft(ui.Untrack(contLbl))
					s.send(t.ID)
				})
			}
		})
		renderTurnHeaderDivider(s.pal)
	})
}

// v1SubagentAvatar shows the executor mark with a running ring or a settled status badge.
func v1SubagentAvatar[P paletteValue, B ui.BoolValue](pal P, key, executor string, info subagentInfo, size float32, reduceMotion B) {
	v1SubagentAvatarSettling(pal, key, executor, info, size, reduceMotion, nil)
}

func v1SubagentAvatarSettling[P paletteValue, B ui.BoolValue](pal P, key, executor string, info subagentInfo, size float32, reduceMotion B, settle *ui.Animated) {
	palFn := func() palette { return readPalette(pal) }
	rm := func() bool { return readBool(reduceMotion) }
	live := info.IsRunning
	wrap := ui.Box().Key(key).Style(style.Width(size), style.Height(size)).Style(style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true))
	const ringPeriod = int64(900 * time.Millisecond)
	if live {
		if _, ok := any(pal).(func() palette); ok {
			ui.Effect(func() {
				_ = palFn()
				wrap.Repaint()
			})
		}
		if _, reactive := any(reduceMotion).(bool); !reactive {
			ui.Effect(func() {
				_ = rm()
				wrap.Repaint()
			})
		}
		wrap.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			p := ui.Untrack(palFn)
			var angle float64
			if !ui.Untrack(rm) && !pt.Preferences().ReduceMotion {
				ns := ((pt.Now().UnixNano() % ringPeriod) + ringPeriod) % ringPeriod
				angle = float64(ns) / float64(ringPeriod) * 2 * math.Pi
				pt.RepaintAfter(time.Second / 30)
			}
			cx := r.X + r.W*0.5
			cy := r.Y + r.H*0.5
			rad := min(r.W, r.H)*0.5 - 1.1
			pt.Border(ui.Rect{X: cx - rad, Y: cy - rad, W: rad * 2, H: rad * 2}, p.RunAccent.Alpha(0.20), 1.4, rad)
			const segs = 16
			var pts [segs + 1][2]float32
			startA := angle - math.Pi*0.5
			for i := 0; i <= segs; i++ {
				a := startA + (math.Pi*0.55)*float64(i)/float64(segs)
				pts[i] = [2]float32{cx + float32(math.Cos(a))*rad, cy + float32(math.Sin(a))*rad}
			}
			pt.StrokePolyline(pts[:], 1.6, p.RunAccent)
		})
	} else if settle != nil {
		ui.Watch(settle.Get, func(_, _ float32) {
			if wrap.Valid() {
				wrap.Repaint()
			}
		})
		wrap.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			raw := settle.Peek()
			if raw >= 0.65 {
				return
			}
			fade := 1 - ui.EaseOut(clamp01(raw/0.58))
			if fade <= 0.005 {
				return
			}
			p := ui.Untrack(palFn)
			ns := ((pt.Now().UnixNano() % ringPeriod) + ringPeriod) % ringPeriod
			angle := float64(ns) / float64(ringPeriod) * 2 * math.Pi
			cx := r.X + r.W*0.5
			cy := r.Y + r.H*0.5
			rad := min(r.W, r.H)*0.5 - 1.1
			pt.Border(ui.Rect{X: cx - rad, Y: cy - rad, W: rad * 2, H: rad * 2}, p.RunAccent.Alpha(0.20*fade), 1.4, rad)
			const segs = 16
			var pts [segs + 1][2]float32
			startA := angle - math.Pi*0.5
			for i := 0; i <= segs; i++ {
				a := startA + (math.Pi*0.55)*float64(i)/float64(segs)
				pts[i] = [2]float32{cx + float32(math.Cos(a))*rad, cy + float32(math.Sin(a))*rad}
			}
			pt.StrokePolyline(pts[:], 1.6, p.RunAccent.Alpha(fade))
		})
	}

	wrap.Children(func() {
		coreSz := max(14, size-4)
		if live {
			ui.Box().Style(style.Width(coreSz), style.Height(coreSz)).Style(style.Radius(coreSz*0.5), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
				runtimeLogo(executor, coreSz*0.68)
			})
			return
		}
		coreStyle := style.Of(
			style.Width(coreSz), style.Height(coreSz),
			style.Align(style.Center), style.Justify(style.Center),
			style.BorderWidth(1),
		)
		if settle != nil {
			coreStyle = style.Of(
				coreStyle,
				style.Radius(func() float32 {
					k := traceSegmentEase(settle.Get())
					return coreSz*(0.5-0.20*k)
				}),
				style.Background(func() style.Color {
					return palFn().SurfaceRaised.Alpha(traceSegmentEase(settle.Get()))
				}),
				style.BorderColor(func() style.Color {
					return palFn().BorderSubtle.Alpha(traceSegmentEase(settle.Get()))
				}),
			)
		} else {
			coreStyle = style.Of(
				coreStyle,
				style.Radius(coreSz*0.30),
				style.Background(func() style.Color { return palFn().SurfaceRaised }),
				style.BorderColor(func() style.Color { return palFn().BorderSubtle }),
			)
		}
		ui.Box().Style(coreStyle).Children(func() {
			runtimeLogo(executor, coreSz*0.66)
		})

		// Corner status badge (✓ / × / ⊘)
		badgeSz := max(9, size*0.42)
		var bgCol func() style.Color
		var ic *ui.SVG
		switch {
		case info.IsError:
			bgCol = func() style.Color { return palFn().FailAccent }
			ic = kubai.X()
		case info.IsInterrupted:
			bgCol = func() style.Color { return palFn().TextSubtle }
			ic = kubai.Ban()
		default:
			bgCol = func() style.Color { return palFn().OkText }
			ic = kubai.Check()
		}
		badgeStyle := style.Of(
			style.Position(style.Absolute), style.Bottom(-1), style.Right(-1),
			style.Radius(badgeSz*0.5), style.Align(style.Center), style.Justify(style.Center),
			style.Background(bgCol), style.BorderWidth(1), style.BorderColor(func() style.Color { return palFn().PanelOpaque }),
			style.Width(badgeSz), style.Height(badgeSz),
		)
		if settle != nil {
			badgeStyle = style.Of(
				badgeStyle,
				ui.LiveOpacity(func() float32 {
					raw := settle.Get()
					if raw >= 0.999 {
						return 1
					}
					return ui.EaseOut(clamp01((raw - 0.14) / 0.86))
				}),
				ui.LivePose(func() style.Transform {
					raw := settle.Get()
					if raw >= 0.999 {
						return style.Transform{}
					}
					k := traceSegmentEase(clamp01((raw - 0.10) / 0.90))
					return style.Transform{Scale: 0.55 + 0.45*k, OriginX: style.Frac(0.5), OriginY: style.Frac(0.5)}
				}),
			)
		}
		ui.Box().Style(badgeStyle).
			Children(func() {
				ui.Icon(ic).Style(style.Width(badgeSz*0.65), style.Height(badgeSz*0.65)).Style(style.FontSize(badgeSz*0.65), style.TextColor(style.Hex("#FFFFFF")), style.NoShrink(true))
			})
	})
}

// isRedundantInterruptNote reports whether a runtime's interruption detail only restates
// the "已中断" / "Interrupted" lead label of the interrupted bar.
func isRedundantInterruptNote(detail, lead string) bool {
	d := strings.ToLower(strings.TrimSpace(detail))
	if d == "" {
		return true
	}
	if l := strings.ToLower(strings.TrimSpace(lead)); l != "" && d == l {
		return true
	}
	if strings.Contains(d, "中断") || strings.Contains(d, "interrupt") {
		// Keep genuinely informative notes (e.g. a reason after the verb) when they are long.
		return len([]rune(d)) <= 32
	}
	return false
}
