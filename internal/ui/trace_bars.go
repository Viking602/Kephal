package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"vortex/internal/domain"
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
	kind        nowLineKind
	subText     string
	phase       orbPhase
	runningSubs []subagentPanelItem
	toolIcon    *ui.SVG
	verbRunning string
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

func (s *desktop) deriveNowLineInfo(t domain.Thread, run domain.Run, history []domain.Entry, now time.Time) nowLineInfo {
	zh := s.isZH()
	pendingApprovals := 0
	for _, a := range s.snapshot.Approvals {
		if a.ThreadID == t.ID && a.Decision == "" {
			pendingApprovals++
		}
	}
	subItems, _ := s.collectSubagentsForRun(history, run.ID, t.Runtime)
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
	for i := range history {
		e := history[i]
		if e.RunID != run.ID {
			continue
		}
		lowSt := strings.ToLower(strings.TrimSpace(e.Status))
		inFlight := lowSt == "" || lowSt == "inprogress" || lowSt == "running"
		switch e.Kind {
		case "tool":
			if isSubagentToolEntry(e) {
				continue
			}
			if inFlight {
				runningTools = append(runningTools, e)
				if longTool == nil && entryDuration(e, now, true) >= 3*time.Second {
					ee := e
					longTool = &ee
				}
			}
		case "reasoning":
			if isReasoningEntryLive(e, history, true) {
				body := strings.TrimSpace(e.Text)
				if body != "" || entryDuration(e, now, true) >= 2500*time.Millisecond {
					liveThinkHeading = cleanReasoningTitle(body)
				}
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
			kind:        nowKindExec,
			subText:     strings.Join(parts, " · "),
			phase:       toolCategoryOrbPhase(pt),
			runningSubs: runningSubs,
			toolIcon:    pt.Icon,
			verbRunning: pt.VerbRunning,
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
	info := s.deriveNowLineInfo(t, run, history, now)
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

func (s *desktop) v1InterruptButton(c *ui.Context, p palette, runID string, zh bool) {
	stopLbl := s.tr("Interrupt")
	if zh {
		stopLbl = "中断"
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	escBtn := ui.ButtonBase(c.Key("v1-now-stop-"+runID)).Label(stopLbl).
		Height(22).Padding(0, 6).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(traceStopBtnTransition(p, reduceMotion)).
		OnClick(func() { s.changeRun("run.cancel", runID) })
	if escBtn.Hovered() {
		escBtn.Background(p.FailAccent.Alpha(0.09))
	}
	escBtn.Children(func() {
		capBg := p.Surface.Alpha(0.85)
		capBd := p.Border.Alpha(0.75)
		if escBtn.Hovered() {
			capBg = p.FailAccent.Alpha(0.10)
			capBd = p.FailAccent.Alpha(0.28)
		}
		ui.Box(c).Height(16).Padding(0, 4.5).Radius(4).Center().
			Background(capBg).Border(1, capBd).Children(func() {
			capFg := p.TextSubtle.Alpha(0.85)
			if escBtn.Hovered() {
				capFg = p.FailAccent
			}
			ui.Text(c, "Esc").Font(p.CodeFont).FontSize(9.5).FontWeight(540).TextColor(capFg).SingleLine()
		})
		stopFg := p.TextSubtle
		if escBtn.Hovered() {
			stopFg = p.FailAccent
		}
		ui.Text(c, stopLbl).FontSize(11.5).FontWeight(500).TextColor(stopFg).SingleLine()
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

// liveSegmentAppearProgress returns a 0→1 ease-out entrance progress over 240ms for a
// newly arriving live tool segment, working reliably across ui.List row boundaries where
// MyGo's ElementTransition.Enter does not trigger on newly mounted parents.
func (s *desktop) liveSegmentAppearProgress(c *ui.Context, v *sessionView, row timelineRow, reduceMotion bool) float32 {
	if reduceMotion || s.bgResumeSnap || s.windowHidden || v == nil || len(row.folded) == 0 {
		return 1
	}
	leadID := segmentLeadEntryID(row)
	if leadID == "" {
		return 1
	}
	arrived := v.liveArrived[leadID]
	key := "tool-appear/" + leadID
	if s.msgAppear == nil || len(s.msgAppear) > 4096 {
		s.msgAppear = make(map[string]time.Time, 64)
	}
	at, ok := s.msgAppear[key]
	if !ok {
		if arrived {
			at = c.Now()
		}
		s.msgAppear[key] = at
	}
	if at.IsZero() {
		return 1
	}
	const dur = 240 * time.Millisecond
	el := c.Now().Sub(at)
	if el >= dur {
		return 1
	}
	c.AnimationFrame()
	return ui.EaseOut(clamp01(float32(el) / float32(dur)))
}

// v1LiveWorkBar renders the unified collapsed-by-default live progress bar for an active turn.
// Shares row.key ("work-hdr/" + runID) with settled v1TurnSummary so turn completion morphs in
// place with zero height jump. Intermediate steps remain folded until the user clicks to inspect.
func (s *desktop) v1LiveWorkBar(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	if run.State != domain.Running && run.State != domain.Dispatching && run.State != domain.Cancelling {
		return
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	width, _ := c.Size()
	narrow := width < 480
	now := c.Now()

	info := s.deriveNowLineInfo(t, run, v.history, now)
	subItems, subs := s.subagentsForWorkRow(v.history, t.Runtime, row)
	elapsed, hasElapsed := liveRunElapsed(c, run)
	stats := row.traceStats
	expandable := len(row.folded) > 0
	open := expandable && v.expanded[row.key]
	// Tool segments track their own elapsed duration (since the live turn header above
	// already shows total turn time); pure thinking/waiting indicators omit redundant timers.
	var shownDur time.Duration
	showDur := false
	if stats.Steps > 0 {
		if segDur := segmentLiveDuration(row.folded, now); segDur >= 2*time.Second {
			shownDur = segDur
			showDur = true
		} else if !row.isSegment && hasElapsed && elapsed >= 2*time.Second {
			shownDur = elapsed
			showDur = true
		}
	}

	targetKind := info.kind
	targetVerb := s.liveBarVerbLabel(info, zh)
	targetSub := info.subText
	targetIcon := info.toolIcon

	appearK := s.liveSegmentAppearProgress(c, v, row, reduceMotion)
	appearBox := ui.Box(c.Key(row.key + "/appear")).FillWidth()
	if appearK < 0.999 && !open {
		appearBox.ClipY().Height(26 * appearK).Opacity(appearK)
	}

	appearBox.Children(func() {
		wrapTr := traceRowEnterTransition(p, reduceMotion, true)
		if row.isSegment || row.afterReasoning || row.afterToolSeg {
			wrapTr = traceCollapseTransition(p, reduceMotion)
		}
		wrap := ui.Row(c.Key(row.key + "/wrap")).FillWidth().AlignItems(ui.Center).Gap(6).
			Transition(wrapTr)
		if appearK < 0.999 && !open {
			wrap.Translate(0, (1-appearK)*-5)
		}

		// Anti-strobe 320ms dwell so rapid back-to-back commands morph smoothly without flickering,
		// and brief empty-thinking gaps between tools don't flash "思考中".
		type liveBarDwellState struct {
			initialized bool
			kind        nowLineKind
			verb        string
			subText     string
			toolIcon    *ui.SVG
			switchedAt  time.Time
			dipSince    time.Time
		}
		st := ui.Local(wrap, "live-bar-dwell:"+run.ID, func() liveBarDwellState {
			return liveBarDwellState{}
		})
		const minDwell = 320 * time.Millisecond
		const thinkDipDwell = 280 * time.Millisecond
		if !st.initialized || reduceMotion || targetKind == nowKindWait {
			st.initialized = true
			st.kind = targetKind
			st.verb = targetVerb
			st.subText = targetSub
			st.toolIcon = targetIcon
			st.switchedAt = now
			st.dipSince = time.Time{}
		} else if st.kind != targetKind || st.verb != targetVerb || st.subText != targetSub {
			since := now.Sub(st.switchedAt)
			if since < minDwell {
				c.After(minDwell - since)
			} else if st.kind == nowKindExec && targetKind == nowKindThink && targetSub == "" {
				if st.dipSince.IsZero() {
					st.dipSince = now
					c.After(thinkDipDwell)
				} else if rem := thinkDipDwell - now.Sub(st.dipSince); rem > 0 {
					c.After(rem)
				} else {
					st.kind = targetKind
					st.verb = targetVerb
					st.subText = targetSub
					st.toolIcon = targetIcon
					st.switchedAt = now
					st.dipSince = time.Time{}
				}
			} else {
				st.kind = targetKind
				st.verb = targetVerb
				st.subText = targetSub
				st.toolIcon = targetIcon
				st.switchedAt = now
				st.dipSince = time.Time{}
			}
		} else {
			st.dipSince = time.Time{}
		}

		shownKind := st.kind
		shownVerb := st.verb
		shownSub := st.subText
		shownIcon := st.toolIcon

		// When the user expands the live bar to watch steps below, switch the header to a
		// neutral turn-level "正在工作" label + spinner so the live step's verb ("思考中" / "正在测试")
		// is never duplicated across the header and the active child row right below it.
		barVerb := shownVerb
		barIconKind := shownKind
		if open && shownKind != nowKindWait {
			if zh {
				barVerb = "正在工作"
			} else {
				barVerb = s.tr("Working")
			}
			barIconKind = nowKindWrite
		}

		if shownKind == nowKindWait {
			wrap.Padding(0, 0, 0, 8).BorderWidth(0, 0, 0, 2).BorderColor(p.WaitAccent)
		}

		icTr := traceIconCrossfadeTransition(p, reduceMotion)
		wrap.Children(func() {
			renderContents := func(prog float32) {
				// 1. Persistent 20x20 icon slot aligned on the same vertical gutter as reasoning & tool steps.
				// When sitting directly beneath a settled reasoning block with no tools yet, use the calm
				// loader instead of repeating the Sparkles glyph right under "✨ 思考了 N 秒".
				ui.Box(c.Key(row.key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					switch barIconKind {
					case nowKindWait:
						ui.Box(c.Key(row.key+"/ic-wait")).Size(20, 20).Center().Transition(icTr).Children(func() {
							ui.Icon(c, lucide.Clock()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.WaitAccent).Shrink(0)
						})
					case nowKindThink:
						if (row.afterReasoning || row.afterToolSeg) && !expandable {
							ui.Box(c.Key(row.key+"/ic-spin")).Size(20, 20).Center().Transition(icTr).Children(func() {
								v1SpinningLoaderIcon(c, row.key+"/ic-spin-v", 12.5, p.RunAccent.Alpha(0.85), reduceMotion)
							})
						} else {
							ui.Box(c.Key(row.key+"/ic-think")).Size(20, 20).Center().Transition(icTr).Children(func() {
								v1LiveStepIcon(c, row.key+"/ic-think-v", lucide.Sparkles(), 13, p.RunAccent, reduceMotion)
							})
						}
					case nowKindExec:
						ic := shownIcon
						if ic == nil {
							ic = lucide.Terminal()
						}
						ui.Box(c.Key(row.key+"/ic-exec")).Size(20, 20).Center().Transition(icTr).Children(func() {
							v1LiveStepIcon(c, row.key+"/ic-exec-v", ic, 13, p.RunAccent, reduceMotion)
						})
					default:
						ui.Box(c.Key(row.key+"/ic-spin")).Size(20, 20).Center().Transition(icTr).Children(func() {
							v1SpinningLoaderIcon(c, row.key+"/ic-spin-v", 13, p.RunAccent, reduceMotion)
						})
					}
				})

				// 2. Status verb — calm editorial medium weight matching reasoning & settled receipts,
				// shimmering subtly while active and solid amber while awaiting approval.
				waiting := shownKind == nowKindWait
				lblFg := p.TextMuted
				if waiting {
					lblFg = p.WaitAccent
				}
				lblEl := liveText(c, row.key+"/live-lbl", barVerb, !waiting, reduceMotion).
					FontSize(12).FontWeight(540).TextColor(lblFg).SingleLine().Shrink(0)
				if !reduceMotion {
					lblEl.ContentTransition(traceTextMorph(false, false))
				}

				// 2b. Tabular elapsed timer + high-level tool/edit summary counts (never raw commands/paths).
				metaSep := func() {
					ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.65)).SingleLine().Shrink(0)
				}
				if showDur {
					metaSep()
					ui.Text(c.Key(row.key+"/live-dur"), formatWorkDuration(shownDur, zh, true)).
						FontSize(11.5).FontWeight(480).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
				if stats.Steps > 0 {
					metaSep()
					toolTxt := fmt.Sprintf("调用了 %d 个工具", stats.Steps)
					if !zh {
						if stats.Steps == 1 {
							toolTxt = "1 tool call"
						} else {
							toolTxt = fmt.Sprintf("%d tool calls", stats.Steps)
						}
					}
					ui.Text(c.Key(row.key+"/live-steps"), toolTxt).FontSize(11.5).FontWeight(480).
						FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
				if stats.EditCalls > 0 {
					metaSep()
					editTxt := fmt.Sprintf("编辑了 %d 次", stats.EditCalls)
					if !zh {
						if stats.EditCalls == 1 {
							editTxt = "1 edit"
						} else {
							editTxt = fmt.Sprintf("%d edits", stats.EditCalls)
						}
					}
					ui.Text(c.Key(row.key+"/live-edits"), editTxt).FontSize(11.5).FontWeight(480).
						FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}

				// 3. Mini subagent avatars when waiting on subagents
				if shownKind == nowKindWaitSub && len(info.runningSubs) > 0 {
					ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
						limit := min(len(info.runningSubs), 3)
						for _, it := range info.runningSubs[:limit] {
							v1SubagentAvatar(c, p, "livebar-sav-"+it.Entry.ID, it.Spec.Executor, it.Info, 18, reduceMotion)
						}
					})
				}

				// 4. Concise non-tool inline hint (approval/subagent/parallel summary only).
				if !open && shownSub != "" && !narrow {
					metaSep()
					subEl := ui.Text(c.Key(row.key+"/live-sub"), shownSub).FontSize(11.5).
						TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
					if !reduceMotion {
						subEl.ContentTransition(traceTextMorph(false, false))
					}
				}

				// 5. Expand chevron sits right beside the summary counts.
				if expandable {
					ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			}

			if expandable {
				bar := ui.ButtonBase(c.Key(row.key+"/toggle")).Expanded(open).
					Shrink(1).MinWidth(0).Height(26).Padding(0, 8, 0, 2).Gap(6).Radius(7).
					AlignItems(ui.Center).Justify(ui.Start).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					OnClick(func() {
						v.toggleTimelineDetails(row.key)
					})
				if bar.Hovered() {
					bar.Background(p.SurfaceHover.Alpha(0.55))
				} else if shownKind == nowKindExec && p.Spring {
					bar.Background(p.RunAccent.Alpha(0.045))
				}
				prog := bar.Animate("fold", boolToF32(open), 220*time.Millisecond)
				bar.Children(func() { renderContents(prog) })
			} else {
				ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
					AlignItems(ui.Center).Justify(ui.Start).
					Children(func() { renderContents(0) })
			}

			ui.Spacer(c)

			// Right sibling controls (never nested inside toggle button)
			s.turnSubagentsChip(c, p, row.key, subItems, subs)
			s.turnHooks(c, p, row.key, row.hooks, true)
			s.turnWarnings(c, p, row.key, row.warnings)
			s.v1InterruptButton(c, p, run.ID, zh)
		})
	})
}

// turnSubagentsChip renders a unified, whisper-quiet subagent summary chip on both
// live work bars and settled turn receipts. Clicking opens the dedicated right-side
// subagentPanel focused on this turn's subagents while keeping main prose unobstructed.
func (s *desktop) turnSubagentsChip(c *ui.Context, p palette, key string, items []subagentPanelItem, subs []satOrbSpec) {
	if len(items) == 0 || len(subs) == 0 {
		return
	}
	zh := s.isZH()
	runningCount, errCount := 0, 0
	viewingThisRun := false
	focusID := items[0].Entry.ID
	pickedFocus := false
	for _, it := range items {
		if it.Entry.ID == s.selectedSubagentID {
			viewingThisRun = true
		}
		if it.Info.IsRunning {
			runningCount++
			if !pickedFocus {
				focusID = it.Entry.ID
				pickedFocus = true
			}
		} else if it.Info.IsError {
			errCount++
		}
	}
	if !pickedFocus {
		for _, it := range items {
			if it.Info.IsError {
				focusID = it.Entry.ID
				break
			}
		}
	}

	subTxt := fmt.Sprintf("%d %s", len(items), s.tr("subagents"))
	if zh {
		subTxt = fmt.Sprintf("%d 个子智能体", len(items))
	} else if len(items) == 1 {
		subTxt = "1 subagent"
	}

	activeOpen := s.subagentPanelOpen && viewingThisRun
	subBtn := ui.ButtonBase(c.Key(key+"/subs-toggle")).Label(s.tr("Toggle subagents panel")).
		Height(22).Padding(0, 7, 0, 5).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)

	txtCol := p.TextMuted
	switch {
	case activeOpen:
		acc := subagentPanelAccent(p)
		subBtn.Background(acc.Alpha(0.13)).Border(1, acc.Alpha(0.32))
		txtCol = acc
	case errCount > 0:
		subBtn.Background(p.FailAccent.Alpha(0.10))
		txtCol = p.FailAccent
	case runningCount > 0:
		subBtn.Background(p.RunAccent.Alpha(0.09))
		txtCol = p.RunAccent
	case subBtn.Hovered():
		subBtn.Background(p.SurfaceHover)
		txtCol = p.Text
	}
	if !activeOpen && subBtn.Hovered() {
		subBtn.Background(p.SurfaceHover)
	}

	subBtn.Children(func() {
		// Show deduplicated executor logos (max 3, no redundant "+N" count badge since
		// the exact count is already printed right beside the logos).
		var uniqExecs []string
		for _, it := range items {
			exec := it.Spec.Executor
			if exec == "" {
				continue
			}
			seen := false
			for _, ex := range uniqExecs {
				if ex == exec {
					seen = true
					break
				}
			}
			if !seen {
				uniqExecs = append(uniqExecs, exec)
				if len(uniqExecs) >= 3 {
					break
				}
			}
		}
		if len(uniqExecs) > 0 {
			ui.Row(c.Key(key + "/subs-logos")).AlignItems(ui.Center).Shrink(0).Children(func() {
				for i, exec := range uniqExecs {
					mLeft := float32(0)
					if i > 0 {
						mLeft = -4
					}
					ui.Box(c).Size(15, 15).Radius(7.5).Center().Margin(0, 0, 0, mLeft).
						Background(p.PanelOpaque).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
						runtimeLogo(c, exec, 10)
					})
				}
			})
		}
		ui.Text(c, subTxt).FontSize(11).FontWeight(570).FontFeatures("tnum").TextColor(txtCol).SingleLine()
		if errCount > 0 {
			errTxt := fmt.Sprintf("· %d", errCount)
			ui.Text(c, errTxt).FontSize(10.5).FontWeight(600).FontFeatures("tnum").TextColor(p.FailAccent).SingleLine()
		}
	}).OnClick(func() {
		if activeOpen {
			s.subagentPanelOpen = false
			return
		}
		s.selectedSubagentID = focusID
		s.subagentPanelOpen = true
	})
	overlay.Tooltip(c, subBtn, s.tr("Toggle subagents panel"), overlay.TooltipProps{})
}

// v1NowLine renders a fallback standalone live status bar when explicitly emitted.
func (s *desktop) v1NowLine(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	if run.State != domain.Running && run.State != domain.Dispatching && run.State != domain.Cancelling {
		return
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	width, _ := c.Size()
	narrow := width < 480
	now := c.Now()

	info := s.deriveNowLineInfo(t, run, v.history, now)
	kind, subText, _, runningSubs := info.kind, info.subText, info.phase, info.runningSubs

	elapsed, hasElapsed := liveRunElapsed(c, run)
	label := s.liveBarVerbLabel(info, zh)

	line := ui.Row(c.Key("v1-now-"+run.ID)).FillWidth().Height(32).Padding(0, 6, 0, 4).Gap(8).
		AlignItems(ui.Center).Transition(traceCollapseTransition(p, reduceMotion))
	if kind == nowKindWait {
		line.Padding(0, 6, 0, 10).BorderWidth(0, 0, 0, 2).BorderColor(p.WaitAccent)
	}

	icTr := traceIconCrossfadeTransition(p, reduceMotion)
	line.Children(func() {
		// Crisp 14px vector status glyph inside persistent 20×20 slot with smooth crossfade
		ui.Box(c.Key("v1-now-ic-slot-"+run.ID)).Size(20, 20).Center().Shrink(0).Children(func() {
			switch kind {
			case nowKindWait:
				ui.Box(c.Key("v1-now-ic-wait-"+run.ID)).Size(20, 20).Center().Transition(icTr).Children(func() {
					ui.Icon(c, lucide.Clock()).Size(14, 14).FontSize(14).TextColor(p.WaitAccent).Shrink(0)
				})
			case nowKindThink:
				ui.Box(c.Key("v1-now-ic-think-"+run.ID)).Size(20, 20).Center().Transition(icTr).Children(func() {
					v1LiveStepIcon(c, "v1-now-ic-"+run.ID, lucide.Sparkles(), 14, p.RunAccent, reduceMotion)
				})
			default:
				ui.Box(c.Key("v1-now-ic-spin-"+run.ID)).Size(20, 20).Center().Transition(icTr).Children(func() {
					v1SpinningLoaderIcon(c, "v1-now-ic-"+run.ID, 14, p.RunAccent, reduceMotion)
				})
			}
		})

		// Status label: one element in every state (shimmer while active, solid amber while
		// awaiting approval) so state changes morph instead of remounting.
		waiting := kind == nowKindWait
		lblFg := p.Text
		if waiting {
			lblFg = p.WaitAccent
		}
		lblEl := liveText(c, "v1-now-lbl-"+run.ID, label, !waiting, reduceMotion).
			FontSize(12.5).FontWeight(600).TextColor(lblFg).SingleLine().Shrink(0)
		if !reduceMotion {
			lblEl.ContentTransition(traceTextMorph(false, false))
		}

		// Subagent mini avatars when in waitsub mode
		if kind == nowKindWaitSub && len(runningSubs) > 0 {
			ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
				limit := min(len(runningSubs), 3)
				for _, it := range runningSubs[:limit] {
					v1SubagentAvatar(c, p, "now-sav-"+it.Entry.ID, it.Spec.Executor, it.Info, 18, reduceMotion)
				}
			})
		}

		// Supplementary text (cross-faded on change)
		if subText != "" && !narrow {
			stEl := ui.Text(c.Key("v1-now-sub-"+run.ID), subText).FontSize(12.5).
				TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			if !reduceMotion {
				stEl.ContentTransition(traceTextMorph(false, false))
			}
		} else {
			ui.Spacer(c)
		}

		// Right side: continuous turn timer (same formatter as the sidebar card and
		// composer telemetry, always shown so the row never changes width) + [Esc] 中断
		if hasElapsed && !narrow {
			ui.Text(c, formatWorkDuration(elapsed, zh, true)).FontFeatures("tnum").
				FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		s.v1InterruptButton(c, p, run.ID, zh)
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
				pt := s.classifyToolEntry(e)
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
// Whole-turn bars report the full run's subagents; interleaved segment bars only report
// subagents that belong to that segment so chips never duplicate across segments.
func (s *desktop) subagentsForWorkRow(history []domain.Entry, parentRuntime string, row timelineRow) ([]subagentPanelItem, []satOrbSpec) {
	items, sats := s.collectSubagentsForRun(history, row.runID, parentRuntime)
	if !row.isSegment || len(items) == 0 {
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
	if len(folded) == 0 {
		return ""
	}
	if len(folded) == 1 {
		f := folded[0]
		switch f.kind {
		case timelineRowToolGroup:
			if sum := s.toolSummary(&f); sum != nil {
				if desc := formatExploreCounts(computeExploreGroupStats(f.tools, sum.tools, time.Now()), s.isZH()); desc != "" {
					return truncateInline(desc, 48)
				}
				if sum.label != "" {
					return truncateInline(sum.label, 48)
				}
			}
		case timelineRowEntry:
			if f.entry.Kind == "reasoning" {
				if len(f.tools) > 1 {
					return truncateInline(pickReasoningGroupHeadline(f.tools), 48)
				}
				return truncateInline(cleanReasoningFirstLine(f.entry.Text), 48)
			}
		}
		return ""
	}
	var lastGroupHint string
	toolRowCount := 0
	for _, f := range folded {
		switch f.kind {
		case timelineRowToolStep:
			toolRowCount++
		case timelineRowToolGroup:
			toolRowCount++
			if sum := s.toolSummary(&f); sum != nil {
				if desc := formatExploreCounts(computeExploreGroupStats(f.tools, sum.tools, time.Now()), s.isZH()); desc != "" {
					lastGroupHint = truncateInline(desc, 44)
				} else if sum.label != "" {
					lastGroupHint = truncateInline(sum.label, 44)
				}
			}
		}
	}
	if toolRowCount == 1 {
		return lastGroupHint
	}
	return ""
}

// segmentLeadIcon picks a consistent tool icon for collapsed tool segment bars
// ("调用了 N 个工具" / "N tool calls") so single-tool segments never show mismatched
// document/file icons next to a generic tool-call summary.
func (s *desktop) segmentLeadIcon(folded []timelineRow) *ui.SVG {
	hasRegularTool := false
	hasSubagent := false
	for _, f := range folded {
		switch f.kind {
		case timelineRowToolStep, timelineRowToolGroup:
			hasRegularTool = true
		case timelineRowSubagentGroup:
			hasSubagent = true
		}
	}
	if !hasRegularTool && hasSubagent {
		return lucide.GitFork()
	}
	return lucide.Wrench()
}

func turnHeaderDividerColor(p palette) ui.Color {
	if p.Spring && !p.Dark {
		return ui.Hex("#E5E0D3").Alpha(0.82)
	}
	if p.Dark {
		return p.Border.Alpha(0.62)
	}
	return p.Border.Alpha(0.68)
}

func renderTurnHeaderDivider(c *ui.Context, p palette) {
	ui.Box(c).FillWidth().Height(1).Margin(5, 0, 0, 0).Background(turnHeaderDividerColor(p))
}

// v1LiveTurnHeader renders the calm top turn header ("已工作 N 秒") with a crisp full-width
// 1px divider line directly beneath it, matching settled v1TurnSummary in exact 32px geometry
// so the divider line stays anchored from live execution through settle with zero vertical jump.
func (s *desktop) v1LiveTurnHeader(c *ui.Context, p palette, t domain.Thread, row timelineRow) {
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	live := row.isLive
	dur := row.duration
	if live {
		if run, ok := s.run(row.runID); ok {
			if el, ok := liveRunElapsed(c, run); ok {
				dur = el
			}
		} else if !row.startedAt.IsZero() {
			el := c.Now().Sub(row.startedAt)
			if el < 0 {
				el = 0
			}
			dur = el
			c.After(time.Second)
		}
	}
	var lbl string
	if zh {
		lbl = "已工作 " + formatWorkDuration(dur, true, live)
	} else if live {
		lbl = "Working for " + formatWorkDuration(dur, false, true)
	} else {
		lbl = "Worked for " + formatWorkDuration(dur, false, false)
	}

	ui.Column(c.Key(row.key + "/wrap")).FillWidth().Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
				AlignItems(ui.Center).Justify(ui.Start).Children(func() {
				ui.Box(c.Key(row.key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					runtimeLogo(c, t.Runtime, 13.5)
				})
				liveText(c, row.key+"/live-lbl", lbl, live, reduceMotion).
					FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
			})
			ui.Spacer(c)
		})
		renderTurnHeaderDivider(c, p)
	})
}

// v1TurnSummary renders a flat horizontal disclosure header for completed, interrupted,
// failed, or interleaved tool/thought segment bars. Top-level settled turn headers keep
// label + chevron grouped on the left with a full-width 1px divider directly underneath.
func (s *desktop) v1TurnSummary(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	zh := s.isZH()
	runState := s.runStateFor(row.runID)
	stats := row.traceStats
	open := v.expanded[row.key]
	expandable := len(row.folded) > 0
	showTurnDivider := !row.isSegment && !s.isRunActiveState(row.runID)
	subItems, subs := s.subagentsForWorkRow(v.history, t.Runtime, row)

	leadLbl := s.workHeaderLabel(row.duration, false)
	titleCol := p.TextMuted
	segHint := ""
	showStepMeta := stats.Steps > 0
	if row.isSegment {
		segHint = s.segmentPreviewHint(row.folded)
		switch {
		case stats.Steps > 0 && stats.ThoughtCount > 0:
			if zh {
				leadLbl = fmt.Sprintf("思考并调用了 %d 个工具", stats.Steps)
			} else if stats.Steps == 1 {
				leadLbl = "Thought · 1 tool"
			} else {
				leadLbl = fmt.Sprintf("Thought · %d tools", stats.Steps)
			}
			showStepMeta = false
		case stats.Steps > 0:
			if zh {
				leadLbl = fmt.Sprintf("调用了 %d 个工具", stats.Steps)
			} else if stats.Steps == 1 {
				leadLbl = "1 tool call"
			} else {
				leadLbl = fmt.Sprintf("%d tool calls", stats.Steps)
			}
			showStepMeta = false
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
		titleCol = p.FailAccent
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
		titleCol = p.TextMuted
	}

	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	renderRow := func(headerRow ui.Element) {
		headerRow.Children(func() {
			metaSep := func() {
				ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Shrink(0)
			}
			metaItem := func(icon *ui.SVG, text string, fg ui.Color) {
				metaSep()
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					if icon != nil {
						ui.Icon(c, icon).Size(11.5, 11.5).FontSize(11.5).TextColor(fg).Shrink(0)
					}
					ui.Text(c, text).FontSize(11.5).FontWeight(500).FontFeatures("tnum").TextColor(fg).SingleLine()
				})
			}

			icTr := traceIconCrossfadeTransition(p, reduceMotion)

			renderContents := func(prog float32) {
				// Shared ic-slot & live-lbl keys with v1LiveWorkBar so a live tool segment morphs
				// smoothly in place (190ms icon crossfade + 280ms shimmer ease-out + verb crossfade)
				// instead of remounting and flashing when its command finishes.
				ui.Box(c.Key(row.key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					ui.Box(c.Key(row.key+"/ic-done")).Size(20, 20).Center().Transition(icTr).Children(func() {
						if row.isSegment {
							if stats.Steps == 0 && stats.ThoughtCount > 0 {
								ui.Icon(c, lucide.Sparkles()).Size(12.5, 12.5).FontSize(12.5).TextColor(reasoningNarrationIcon(p)).Shrink(0)
							} else {
								ui.Icon(c, s.segmentLeadIcon(row.folded)).Size(12.5, 12.5).FontSize(12.5).TextColor(p.IconMuted).Shrink(0)
							}
						} else {
							runtimeLogo(c, t.Runtime, 13.5)
						}
					})
				})

				lblEl := liveText(c, row.key+"/live-lbl", leadLbl, false, reduceMotion).
					FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(titleCol).SingleLine().Shrink(0)
				if !reduceMotion {
					lblEl.ContentTransition(traceTextMorph(false, false))
				}

				if showStepMeta {
					stepTxt := fmt.Sprintf("%d 步", stats.Steps)
					if !zh {
						stepTxt = fmt.Sprintf("%d steps", stats.Steps)
					}
					metaItem(nil, stepTxt, p.TextSubtle)
				}

				if row.isSegment && stats.Steps > 0 && row.duration >= 2*time.Second {
					metaItem(nil, formatWorkDuration(row.duration, zh, false), p.TextSubtle)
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
						metaItem(nil, lbl, p.TextSubtle)
					}
				} else if stats.EditedFiles > 0 {
					lbl := fmt.Sprintf("编辑 %d 个文件", stats.EditedFiles)
					if !zh {
						lbl = fmt.Sprintf("Edited %d files", stats.EditedFiles)
					}
					metaItem(nil, lbl, p.TextSubtle)
				} else if stats.EditCalls > 0 {
					lbl := fmt.Sprintf("编辑了 %d 次", stats.EditCalls)
					if !zh {
						if stats.EditCalls == 1 {
							lbl = "1 edit"
						} else {
							lbl = fmt.Sprintf("%d edits", stats.EditCalls)
						}
					}
					metaItem(nil, lbl, p.TextSubtle)
				}
				if stats.RealFailures > 0 {
					if stats.FailuresFixed {
						lbl := fmt.Sprintf("%d 次失败 · 已修复", stats.RealFailures)
						if !zh {
							lbl = fmt.Sprintf("%d failed · fixed", stats.RealFailures)
						}
						metaItem(lucide.RotateCw(), lbl, p.TextSubtle)
					} else {
						lbl := fmt.Sprintf("%d 次失败", stats.RealFailures)
						if !zh {
							lbl = fmt.Sprintf("%d failed", stats.RealFailures)
						}
						metaItem(lucide.X(), lbl, p.FailAccent)
					}
				}
				if stats.Subagents > 0 && len(subItems) == 0 {
					lbl := fmt.Sprintf("%d 个子智能体", stats.Subagents)
					if stats.SubagentFailed > 0 {
						lbl = fmt.Sprintf("子智能体 %d 个 · %d 失败", stats.Subagents, stats.SubagentFailed)
					} else if !zh {
						lbl = fmt.Sprintf("%d subagents", stats.Subagents)
					}
					fg := subagentPanelAccent(p)
					if stats.SubagentFailed > 0 {
						fg = p.FailAccent
					}
					metaItem(nil, lbl, fg)
				}
				if !row.isSegment && stats.ThoughtCount > 0 && stats.Steps == 0 {
					s.thoughtCountChip(c, p, t.Runtime, row.key+"/thoughts", stats.ThoughtCount)
				}

				if !open && segHint != "" {
					metaSep()
					subEl := ui.Text(c.Key(row.key+"/live-sub"), segHint).FontSize(11.5).TextColor(p.TextSubtle).
						SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
					if !reduceMotion {
						subEl.ContentTransition(traceTextMorph(false, false))
					}
				}

				if expandable {
					ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			}

			if expandable {
				bar := ui.ButtonBase(c.Key(row.key+"/toggle")).Expanded(open).
					Shrink(1).MinWidth(0).Height(26).Padding(0, 8, 0, 2).Gap(6).Radius(7).
					AlignItems(ui.Center).Justify(ui.Start).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					OnClick(func() {
						v.toggleTimelineDetails(row.key)
					})
				if bar.Hovered() {
					bar.Background(p.SurfaceHover.Alpha(0.55))
				}
				prog := bar.Animate("fold", boolToF32(open), 220*time.Millisecond)
				bar.Children(func() { renderContents(prog) })
			} else {
				ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
					AlignItems(ui.Center).Justify(ui.Start).
					Children(func() { renderContents(0) })
			}

			ui.Spacer(c)

			s.turnSubagentsChip(c, p, row.key, subItems, subs)
			s.turnHooks(c, p, row.key, row.hooks, false)
			s.turnWarnings(c, p, row.key, row.warnings)
		})
	}

	if showTurnDivider {
		ui.Column(c.Key(row.key + "/wrap")).FillWidth().Children(func() {
			renderRow(ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6))
			renderTurnHeaderDivider(c, p)
		})
		return
	}

	appearK := s.liveSegmentAppearProgress(c, v, row, reduceMotion)
	appearBox := ui.Box(c.Key(row.key + "/appear")).FillWidth()
	if appearK < 0.999 && !open {
		appearBox.ClipY().Height(26 * appearK).Opacity(appearK)
	}
	appearBox.Children(func() {
		wrap := ui.Row(c.Key(row.key + "/wrap")).FillWidth().AlignItems(ui.Center).Gap(6)
		if row.isSegment && s.isRunActiveState(row.runID) {
			wrap.Transition(traceCollapseTransition(p, reduceMotion))
		}
		if appearK < 0.999 && !open {
			wrap.Translate(0, (1-appearK)*-5)
		}
		renderRow(wrap)
	})
}

// v1InterruptedBar renders a single unified bar for an interrupted turn matching the
// turn-header grammar (label + chevron on left, chips/Continue on right, 1px divider below).
func (s *desktop) v1InterruptedBar(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	zh := s.isZH()
	st := row.traceStats
	open := v.expanded[row.key]
	expandable := len(row.folded) > 0
	subItems, subs := s.subagentsForWorkRow(v.history, t.Runtime, row)

	leadLbl := s.tr("Interrupted")
	if row.duration > 0 {
		leadLbl = fmt.Sprintf("%s %s", leadLbl, formatWorkDuration(row.duration, zh, false))
	}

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

	ui.Column(c.Key("v1-intr-bar-" + row.runID)).FillWidth().Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			renderContents := func(prog float32) {
				ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
					runtimeLogo(c, t.Runtime, 13.5)
				})
				ui.Text(c, leadLbl).FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
				if note != "" {
					ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Shrink(0)
					ui.Text(c, note).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
				}
				if expandable {
					ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			}

			if expandable {
				bar := ui.ButtonBase(c.Key(row.key+"/toggle")).Expanded(open).
					Shrink(1).MinWidth(0).Height(26).Padding(0, 8, 0, 2).Gap(6).Radius(7).
					AlignItems(ui.Center).Justify(ui.Start).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					OnClick(func() {
						v.toggleTimelineDetails(row.key)
					})
				if bar.Hovered() {
					bar.Background(p.SurfaceHover.Alpha(0.55))
				}
				prog := bar.Animate("fold", boolToF32(open), 220*time.Millisecond)
				bar.Children(func() { renderContents(prog) })
			} else {
				ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
					AlignItems(ui.Center).Justify(ui.Start).
					Children(func() { renderContents(0) })
			}

			ui.Spacer(c)

			s.turnSubagentsChip(c, p, row.key, subItems, subs)
			s.turnHooks(c, p, row.key, row.hooks, false)
			s.turnWarnings(c, p, row.key, row.warnings)

			if row.showContinue {
				contLbl := s.tr("Continue")
				if zh {
					contLbl = "继续"
				}
				contBtn := ui.ButtonBase(c.Key("v1-intr-cont-"+row.runID)).Label(contLbl).
					Height(24).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					Disabled(!s.connected)
				if contBtn.Hovered() {
					contBtn.Background(p.SurfaceHover)
				}
				contBtn.Children(func() {
					ui.Icon(c, lucide.RotateCw()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.Text).Shrink(0)
					ui.Text(c, contLbl).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine()
				}).OnClick(func() {
					v.draft = contLbl
					s.send(t.ID)
				})
			}
		})
		renderTurnHeaderDivider(c, p)
	})
}

// v1SubagentAvatar renders the 24px/20px/34px V1 subagent avatar:
// running -> particle orb + 0.9s rotating cyan ring; settled -> brand mark + corner status badge (SPEC §5.13).
func v1SubagentAvatar(c *ui.Context, p palette, key, executor string, info subagentInfo, size float32, reduceMotion bool) {
	live := info.IsRunning
	wrap := ui.Box(c.Key(key)).Size(size, size).Center().Shrink(0)
	if live {
		var angle float64
		if !reduceMotion {
			angle = float64(wrap.Loop("sav-ring", 900*time.Millisecond, ui.Linear)) * 2 * math.Pi
		}
		wrap.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			cx := r.X + r.W*0.5
			cy := r.Y + r.H*0.5
			rad := min(r.W, r.H)*0.5 - 1.1
			pt.Stroke(ui.Rect{X: cx - rad, Y: cy - rad, W: rad * 2, H: rad * 2}, p.RunAccent.Alpha(0.20), rad, 1.4)
			const segs = 16
			pts := make([][2]float32, segs+1)
			startA := angle - math.Pi*0.5
			for i := 0; i <= segs; i++ {
				a := startA + (math.Pi*0.55)*float64(i)/float64(segs)
				pts[i] = [2]float32{cx + float32(math.Cos(a))*rad, cy + float32(math.Sin(a))*rad}
			}
			pt.StrokePolyline(pts, 1.6, p.RunAccent)
		})
	}

	wrap.Children(func() {
		coreSz := max(14, size-4)
		if live {
			ui.Box(c).Size(coreSz, coreSz).Radius(coreSz * 0.5).Center().Children(func() {
				runtimeLogo(c, executor, coreSz*0.68)
			})
			return
		}
		ui.Box(c).Size(coreSz, coreSz).Radius(coreSz*0.30).Center().
			Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
			runtimeLogo(c, executor, coreSz*0.66)
		})

		// Corner status badge (✓ / × / ⊘)
		badgeSz := max(9, size*0.42)
		var bgCol ui.Color
		var ic *ui.SVG
		switch {
		case info.IsError:
			bgCol = p.FailAccent
			ic = lucide.X()
		case info.IsInterrupted:
			bgCol = p.TextSubtle
			ic = lucide.Ban()
		default:
			bgCol = p.OkText
			ic = lucide.Check()
		}
		ui.Box(c).Absolute().Bottom(-1).Right(-1).Size(badgeSz, badgeSz).Radius(badgeSz*0.5).Center().
			Background(bgCol).Border(1, p.PanelOpaque).Children(func() {
			ui.Icon(c, ic).Size(badgeSz*0.65, badgeSz*0.65).FontSize(badgeSz * 0.65).TextColor(ui.Hex("#FFFFFF")).Shrink(0)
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
