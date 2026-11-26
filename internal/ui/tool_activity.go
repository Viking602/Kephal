package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"vortex/internal/domain"
)

type disclosureOpenState struct {
	open bool
	last bool
}

type repairedTextCache struct {
	raw   string
	fixed string
}

type diffCounterAnimState struct {
	initialized bool
	wasLive     bool
	lastAdded   int
	lastRemoved int
}

func clamp01(v float32) float32 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

// animatedDiffStats renders crisp tabular +added / -removed line counts.
// While an edit is actively streaming (or transitioning from live -> settled),
// counts roll smoothly between updates with an upward spring hop and subtle
// surface glow; already-settled historical entries render statically without bounce.
func animatedDiffStats(c *ui.Context, p palette, key string, added, removed int, running bool) {
	if added <= 0 && removed <= 0 {
		return
	}
	row := ui.Row(c.Key(key)).AlignItems(ui.Center).Gap(3).Shrink(0)
	st := ui.Local(row, "diff-anim", func() diffCounterAnimState {
		return diffCounterAnimState{}
	})
	if !st.initialized {
		st.initialized = true
		st.wasLive = running
		if running {
			row.Jump("add-val", 0)
			row.Jump("del-val", 0)
			if added > 0 {
				row.Jump("add-hop", 1)
			}
			if removed > 0 {
				row.Jump("del-hop", 1)
			}
		} else {
			row.Jump("add-val", float32(added))
			row.Jump("del-val", float32(removed))
			row.Jump("add-hop", 0)
			row.Jump("del-hop", 0)
		}
		st.lastAdded, st.lastRemoved = added, removed
	} else {
		if running {
			st.wasLive = true
		}
		if st.wasLive || running {
			if added != st.lastAdded {
				row.Jump("add-hop", 1)
				st.lastAdded = added
			}
			if removed != st.lastRemoved {
				row.Jump("del-hop", 1)
				st.lastRemoved = removed
			}
		} else {
			row.Jump("add-val", float32(added))
			row.Jump("del-val", float32(removed))
			st.lastAdded, st.lastRemoved = added, removed
		}
	}

	addF := row.AnimateTo("add-val", float32(added), motion.Smooth(340*time.Millisecond))
	delF := row.AnimateTo("del-val", float32(removed), motion.Smooth(340*time.Millisecond))
	addHop := row.AnimateTo("add-hop", 0, motion.Bouncy(380*time.Millisecond))
	delHop := row.AnimateTo("del-hop", 0, motion.Bouncy(380*time.Millisecond))
	liveF := row.AnimateTo("live-glow", boolToF32(running), ui.Animation{Duration: 220 * time.Millisecond, NonMotion: true})

	pulse := float32(1)
	if running {
		phase := row.Loop("diff-pulse", 1300*time.Millisecond, ui.Linear)
		pulse = 0.82 + 0.18*float32(0.5+0.5*math.Sin(float64(phase)*2*math.Pi))
	}

	dispAdded := max(0, int(math.Round(float64(addF))))
	dispRemoved := max(0, int(math.Round(float64(delF))))

	row.Children(func() {
		if added > 0 || dispAdded > 0 {
			glow := clamp01(addHop)
			bgAlpha := clamp01(0.52*liveF*pulse + 0.42*glow)
			chip := ui.Box(c.Key(key+"/add")).Padding(0, 3.5).Radius(4).Shrink(0)
			if bgAlpha > 0.01 {
				chip.Background(p.SuccessSurface.Alpha(bgAlpha))
			}
			if addHop != 0 {
				chip.Translate(0, -3.0*addHop)
			}
			if glow > 0.005 {
				sc := 1 + 0.07*glow
				chip.Scale(sc, sc)
			}
			chip.Children(func() {
				ui.Text(c, fmt.Sprintf("+%d", dispAdded)).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11.5).FontWeight(620).TextColor(p.DiffAdd).SingleLine()
			})
		}
		if removed > 0 || dispRemoved > 0 {
			glow := clamp01(delHop)
			bgAlpha := clamp01(0.52*liveF*pulse + 0.42*glow)
			chip := ui.Box(c.Key(key+"/del")).Padding(0, 3.5).Radius(4).Shrink(0)
			if bgAlpha > 0.01 {
				chip.Background(p.DangerSurface.Alpha(bgAlpha))
			}
			if delHop != 0 {
				chip.Translate(0, -3.0*delHop)
			}
			if glow > 0.005 {
				sc := 1 + 0.07*glow
				chip.Scale(sc, sc)
			}
			chip.Children(func() {
				ui.Text(c, fmt.Sprintf("-%d", dispRemoved)).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11.5).FontWeight(620).TextColor(p.DiffDel).SingleLine()
			})
		}
	})
}

func syncDisclosureState(el ui.Element, expanded map[string]bool, key string) *bool {
	st := ui.Local(el, "open:"+key, func() disclosureOpenState {
		cur := expanded[key]
		return disclosureOpenState{open: cur, last: cur}
	})
	if st.open != st.last {
		expanded[key] = st.open
	}
	cur := expanded[key]
	st.open, st.last = cur, cur
	return &st.open
}

type toolGroupSummary struct {
	language         string
	tools            []parsedTool
	live             *parsedTool
	label            string
	icon             *ui.SVG
	added, removed   int
	interruptedCount int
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

func (s *desktop) toolGroup(c *ui.Context, p palette, v *sessionView, row *timelineRow) {
	s.v1ExploreGroup(c, p, v, row)
}

func (s *desktop) toolGroupEntry(c *ui.Context, p palette, v *sessionView, row *timelineRow, index int) {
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
	if pt.IsRunning {
		c.After(250 * time.Millisecond)
	}
	ui.Column(c).FillWidth().Margin(top, 0, bottom, 13).Padding(1, 0, bottom, 12).
		BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
		s.v1RenderStep(c, p, v, e, pt, 1, dur, 0, 0, true)
	})
}

func (s *desktop) toolItem(c *ui.Context, p palette, v *sessionView, e domain.Entry) {
	pt := s.classifyToolEntry(e)
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	if pt.IsRunning {
		c.After(250 * time.Millisecond)
	}
	s.v1RenderStep(c, p, v, e, pt, 1, dur, 0, 0, false)
}

func (s *desktop) toolEntryRow(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool) {
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	s.v1RenderStep(c, p, v, e, pt, 1, dur, 0, 0, false)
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

func syncLiveReasoningDisclosure(el ui.Element, expanded map[string]bool, key string, live bool) *bool {
	type reasoningDisclosureState struct {
		open    bool
		last    bool
		userSet bool
	}
	st := ui.Local(el, "open:"+key, func() reasoningDisclosureState {
		// Reasoning stays open and visible by default (matching FlowDown / Lakr233 style);
		// users can click the header to fold or unfold any thought block on demand.
		cur := true
		if explicit, ok := expanded[key]; ok {
			cur = explicit
		}
		return reasoningDisclosureState{open: cur, last: cur}
	})
	if st.open != st.last {
		st.userSet = true
		expanded[key] = st.open
	}
	if explicit, ok := expanded[key]; ok {
		st.open = explicit
	} else if st.userSet {
		st.userSet = false
		st.open = true
	}
	st.last = st.open
	return &st.open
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

// liveReasoningAppearProgress returns (raw, eased, seenLive) over 280ms for a newly arriving
// reasoning block during an active turn (covering both streaming blocks and burst-completed
// thinking summaries via v.liveArrived). Pre-loaded history returns (1, 1, false) at 0 FPS.
func (s *desktop) liveReasoningAppearProgress(c *ui.Context, v *sessionView, entries []domain.Entry, live, reduceMotion bool) (float32, float32, bool) {
	if len(entries) == 0 {
		return 1, 1, false
	}
	leadID := entries[0].ID
	if leadID == "" {
		return 1, 1, false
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
		return 1, 1, false
	}
	if reduceMotion || s.bgResumeSnap || s.windowHidden {
		return 1, 1, true
	}
	const dur = 280 * time.Millisecond
	el := c.Now().Sub(at)
	if el >= dur {
		return 1, 1, true
	}
	raw := clamp01(float32(el) / float32(dur))
	c.AnimationFrame()
	return raw, ui.CubicBezier(0.22, 1.0, 0.36, 1.0)(raw), true
}

// reasoningBlock renders one or more consecutive reasoning entries inside ONE persistent
// header and continuous vertical editorial rail (both while streaming and after settling).
// Keeping a single stable widget tree across 1 -> 2 -> N segments eliminates the abrupt
// unmount/remount snap when multi-segment thinking completes:
//   - live: breathing Sparkles + shimmering "思考中" + right-side [Esc 中断] + segments unfolding
//     smoothly beneath each other inside the same continuous rail with silky 680ms ink reveal.
//   - settled: calm Sparkles + "思考了 N 秒" (or "思考了 N 秒 · M 段") morphing cleanly in place
//     with zero layout shift (click header to fold/unfold on demand).
func (s *desktop) reasoningBlock(c *ui.Context, p palette, t domain.Thread, v *sessionView, entries []domain.Entry, isRunActive bool) {
	if len(entries) == 0 {
		return
	}
	lead := entries[0]
	tail := entries[len(entries)-1]
	now := c.Now()

	var totalDur time.Duration
	nonEmpty := make([]domain.Entry, 0, len(entries))
	rawLive := false
	anyRevealing := false
	for _, item := range entries {
		itemLive := isReasoningEntryLive(item, v.history, isRunActive)
		if itemLive {
			rawLive = true
		}
		totalDur += entryDuration(item, now, itemLive)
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
	if len(nonEmpty) == 0 && !live && totalDur < 2500*time.Millisecond {
		// SPEC §5.3: Hide empty settled reasoning blocks shorter than 2.5s.
		return
	}
	if rawLive {
		c.After(250 * time.Millisecond)
	}

	key := lead.ID + "/reasoning"
	zh := s.isZH()
	headline := pickReasoningGroupHeadline(entries)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	hasBody := len(nonEmpty) > 0
	icTr := traceIconCrossfadeTransition(p, reduceMotion)

	appearRaw, appearK, seenLive := s.liveReasoningAppearProgress(c, v, entries, live, reduceMotion)
	root := ui.Column(c.Key(key + "/root")).FillWidth()
	openPtr := syncLiveReasoningDisclosure(root, v.expanded, key, live)
	open := *openPtr
	foldDur := 200 * time.Millisecond
	foldEase := ui.EaseInOut
	if open {
		foldDur = 240 * time.Millisecond
		foldEase = ui.EaseOut
	}
	prog := root.AnimateWith("fold", boolToF32(open), foldDur, foldEase)
	if v != nil && prog > 0.001 && prog < 0.999 {
		v.list.HoldPlace()
	}
	bodyAppearK := float32(1)
	if appearK < 0.999 {
		bodyRaw := clamp01((appearRaw - 0.10) / 0.90)
		bodyAppearK = ui.CubicBezier(0.22, 1.0, 0.36, 1.0)(bodyRaw)
	}
	effProg := prog * bodyAppearK

	root.Children(func() {
		hdrClip := ui.Box(c.Key(key + "/hdr-clip")).FillWidth()
		if appearK < 0.999 {
			hdrClip.ClipY().Height(24 * appearK).Opacity(ui.EaseOut(clamp01(appearRaw * 1.5)))
		}
		hdrClip.Children(func() {
			hdrRow := ui.Row(c.Key(key + "/hdr-row")).FillWidth().AlignItems(ui.Center).Gap(6).Shrink(0)
			if appearK < 0.999 {
				hdrRow.Translate(0, -24*(1-appearK))
			}
			hdrRow.Children(func() {
			tr := ui.ButtonBase(c.Key(key+"/toggle")).Expanded(open).Grow(1).MinWidth(0).
				Height(24).Padding(0, 6, 0, 2).Gap(6).Radius(6).
				AlignItems(ui.Center).Justify(ui.Start).Transition(p.Transition)
			if hasBody {
				tr.Cursor(ui.CursorPointer).OnClick(func() {
					*openPtr = !*openPtr
					if v != nil {
						v.list.HoldPlace()
					}
				})
				if tr.Hovered() {
					tr.Background(p.SurfaceHover.Alpha(0.55))
				}
			} else {
				tr.Disabled(true)
			}

			tr.Children(func() {
				ui.Box(c.Key(key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					if live {
						ui.Box(c.Key(key+"/live-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
							v1LiveStepIcon(c, key+"/live-ic", lucide.Sparkles(), 12.5, p.RunAccent, reduceMotion)
						})
					} else {
						ui.Box(c.Key(key+"/ok-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
							ui.Icon(c, lucide.Sparkles()).Size(12, 12).FontSize(12).TextColor(reasoningNarrationIcon(p)).Shrink(0)
						})
					}
				})

				ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
					var label string
					if live {
						if zh {
							label = "思考中"
						} else {
							label = s.tr("Thinking…")
						}
					} else if len(entries) > 1 {
						if totalDur >= time.Second {
							if zh {
								label = fmt.Sprintf("思考了 %s · %d 段", formatWorkDuration(totalDur, true, false), len(entries))
							} else {
								label = fmt.Sprintf("Thought for %s · %d notes", formatWorkDuration(totalDur, false, false), len(entries))
							}
						} else if zh {
							label = fmt.Sprintf("已思考 · %d 段", len(entries))
						} else {
							label = fmt.Sprintf("Thought · %d notes", len(entries))
						}
					} else if totalDur >= time.Second {
						if zh {
							label = "思考了 " + formatWorkDuration(totalDur, true, false)
						} else {
							label = "Thought for " + formatWorkDuration(totalDur, false, false)
						}
					} else if zh {
						label = "已思考"
					} else {
						label = "Thought"
					}
					fg := p.TextSubtle
					if live {
						fg = p.TextMuted
					}
					hdrEl := liveText(c, key+"/hdr-lbl", label, live, reduceMotion).
						FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(fg).SingleLine().Shrink(0)
					if !reduceMotion {
						hdrEl.ContentTransition(traceTextMorph(false, false))
					}

					if live && totalDur >= 2*time.Second {
						ui.Text(c.Key(key+"/live-dur"), formatWorkDuration(totalDur, zh, true)).
							FontSize(11.5).FontWeight(480).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0).
							Transition(traceStopBtnTransition(p, reduceMotion))
					}

					if (!open || prog < 0.85) && headline != "" {
						prevOp := clamp01((1 - prog) * 1.45)
						if prevOp > 0.01 {
							ui.Row(c.Key(key + "/prev-wrap")).Gap(6).AlignItems(ui.Center).MinWidth(0).Shrink(1).Opacity(prevOp).Children(func() {
								ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Shrink(0)
								ui.Text(c.Key(key+"/headline"), headline).FontSize(12).TextColor(p.TextSubtle).
									SingleLine().Ellipsis("…").MinWidth(0)
							})
						}
					}
				})

				if hasBody && (tr.Hovered() || !open || prog < 0.999) {
					ui.Icon(c, lucide.ChevronRight()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			})

			if live && isRunActive && lead.RunID != "" {
				s.v1InterruptButton(c, p, lead.RunID, zh)
			}
			})
		})

		if hasBody && (open || prog > 0.001) {
			clip := ui.Column(c.Key(key + "/body-clip")).FillWidth().Shrink(0)
			var inner ui.Element
			clip.Children(func() {
				inner = ui.Column(c.Key(key+"/body-inner")).FillWidth().Shrink(0).Padding(0, 0, 0, 11.25)
				if effProg < 0.999 {
					opScale := float32(1.45)
					if !open {
						opScale = 1.35
					}
					inner.Opacity(clamp01(effProg*opScale)).Translate(0, -(1-effProg)*7)
				}
				inner.Children(func() {
					bodyCol := ui.Column(c.Key(key+"/body")).FillWidth().Gap(6).
						Padding(2, 4, 6, 16).
						BorderWidth(0, 0, 0, 1.5).BorderColor(traceSpineColor(p, live))
					if !reduceMotion {
						bodyCol.Transition(ui.ElementTransition{
							Duration: 220 * time.Millisecond,
							Ease:     motion.SoftEase,
							Colors:   true,
						})
					}
					bodyCol.Children(func() {
						for idx, item := range nonEmpty {
							itemRawLive := isReasoningEntryLive(item, v.history, isRunActive)
							itemArrived := v != nil && v.liveArrived[item.ID]
							itemLiveAnim := itemRawLive || itemArrived
							seg := ui.Box(c.Key(item.ID + "/seg")).FillWidth()
							if !reduceMotion && idx > 0 && (itemLiveAnim || live || seenLive) {
								seg.Transition(traceCollapseTransition(p, false))
							}
							seg.Children(func() {
								mdEl := s.chatMarkdownNarration(c, t, item.ID+"/think-md", normalizeReasoningMarkdown(item.Text), lmarkdown.MarkdownProps{
									Variant:     lmarkdown.Chat,
									FontSize:    max(12, p.ChatFontSize-1.5),
									LineHeight:  1.58,
									Animated:    itemLiveAnim && !reduceMotion,
									Smoothing:   lmarkdown.Silky,
									Granularity: lmarkdown.ByWord,
								})
								if itemArrived {
									delete(v.liveArrived, item.ID)
								}
								if isRunActive && open && v != nil {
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
				})
			})
			measuredH := ui.Local(root, "body-h:"+key, func() *float32 { h := float32(0); return &h })
			if bh := inner.Bounds().H; bh > 0 {
				**measuredH = bh
			}
			if effProg < 0.999 {
				clip.ClipY().Height(effProg * **measuredH)
			}
		} else if v != nil {
			for _, item := range entries {
				delete(v.entryRevealing, item.ID)
			}
		}
	})
}
