package ui

import (
	"fmt"
	"maps"
	"time"

	"github.com/egoist/mygo/ui"
	"vortex/internal/ui/kubai"
	"vortex/internal/app"
	"vortex/internal/domain"
)

type runSettlePhase uint8

const (
	settleWaitingReveal runSettlePhase = iota
	settleFolding
	settleDone
)

type runSettleState struct {
	runID       string
	phase       runSettlePhase
	completedAt time.Time
	revealedAt  time.Time
	foldStartAt time.Time
	naturalH    float32
	progress    float32
	liveItems   []timelineRow
}

type turnChangesPhase uint8

const (
	changesWaitingReveal turnChangesPhase = iota
	changesRevealing
	changesDone
)

type turnChangesRevealAnim struct {
	phase       turnChangesPhase
	completedAt time.Time
	revealedAt  time.Time
	startedAt   time.Time
	naturalH    float32
	progress    float32
}

type disclosureAnim struct {
	opening   bool
	from      float32
	startedAt time.Time
	naturalH  float32
	progress  float32
}

func easeOutQuad(t float32) float32 {
	t = clamp01(t)
	return 1 - (1-t)*(1-t)
}

func easeOutCubic(t float32) float32 {
	t = clamp01(t)
	inv := 1 - t
	return 1 - inv*inv*inv
}

func smoothEaseInOut(t float32) float32 {
	t = clamp01(t)
	return t * t * (3 - 2*t)
}

// syncDisclosureAnims drives smooth 60fps height/opacity/glide animations for list-level
// disclosures (settled turn summaries, interrupted turn bars, and explore tool groups)
// triggered by user clicks, then hands off invisibly to virtualized ui.List rows at 0 FPS.
func (s *desktop) syncDisclosureAnims(c *ui.Context, t domain.Thread, v *sessionView, reduceMotion bool) bool {
	if v == nil || len(v.disclosureAnims) == 0 {
		return false
	}
	if reduceMotion {
		clear(v.disclosureAnims)
		return false
	}
	rows := s.cachedTimelineRows(t.ID, v.history)
	validKeys := make(map[string]struct{}, 8)
	var registerKeys func(list []timelineRow, includeWorkHeaders bool)
	registerKeys = func(list []timelineRow, includeWorkHeaders bool) {
		for idx := range list {
			r := &list[idx]
			if r.kind == timelineRowToolGroup {
				validKeys[r.key+"/group"] = struct{}{}
			} else if len(r.folded) > 0 && (r.kind == timelineRowWorkHeader || r.kind == timelineRowInterruptedBar) {
				if includeWorkHeaders {
					validKeys[r.key] = struct{}{}
				}
				if v.expanded[r.key] {
					registerKeys(r.folded, includeWorkHeaders)
				}
			}
		}
	}
	for i := range rows {
		row := &rows[i]
		// Both active-turn work headers and settled work headers animate smoothly via disclosureAnims
		// so clicking a running tool segment glides open/closed cleanly before handing off to virtualized rows.
		if s.isRunActiveState(row.runID) && isLiveTraceBundleRow(row) {
			registerKeys(rows[i:i+1], true)
			continue
		}
		if row.kind == timelineRowWorkHeader && !row.isLive && !row.isSegment && len(row.folded) > 0 {
			if st := v.turnSettle[row.runID]; st != nil && st.phase == settleWaitingReveal && !v.expanded[row.key] {
				registerKeys(st.liveItems, true)
			}
		}
		registerKeys(rows[i:i+1], true)
	}

	const (
		expandDur   = 220 * time.Millisecond
		collapseDur = 180 * time.Millisecond
		minRevDur   = 80 * time.Millisecond
	)
	now := c.Now()
	anyActive := false
	for key, anim := range v.disclosureAnims {
		if _, ok := validKeys[key]; !ok || anim == nil {
			delete(v.disclosureAnims, key)
			continue
		}
		target := float32(0)
		baseDur := collapseDur
		if anim.opening {
			target = 1
			baseDur = expandDur
		}
		span := target - anim.from
		absSpan := span
		if absSpan < 0 {
			absSpan = -absSpan
		}
		if absSpan < 0.001 {
			delete(v.disclosureAnims, key)
			continue
		}
		dur := time.Duration(float32(baseDur) * absSpan)
		if dur < minRevDur {
			dur = minRevDur
		}
		if anim.startedAt.IsZero() {
			anim.startedAt = now
			anim.progress = anim.from
			anyActive = true
			c.AnimationFrame()
			continue
		}
		el := now.Sub(anim.startedAt)
		if el >= dur {
			anim.progress = target
			delete(v.disclosureAnims, key)
			continue
		}
		frac := float32(el) / float32(dur)
		var eased float32
		if anim.opening {
			eased = easeOutQuad(frac)
		} else {
			eased = smoothEaseInOut(frac)
		}
		anim.progress = clamp01(anim.from + span*eased)
		anyActive = true
		c.AnimationFrame()
	}
	return anyActive
}

// syncLiveEntryArrivals seeds pre-existing history IDs on the first non-empty snapshot so
// loaded history renders immediately at 0 FPS, and tags any assistant or reasoning entry
// that arrives later during an active (or live-observed) run in v.liveArrived. That way
// short mid-turn commentary prose or fast reasoning summaries that arrive already marked
// "completed" alongside the next tool call STILL glide smoothly through streamPacer +
// 680ms ink bloom instead of slamming onto screen in 0ms.
func (s *desktop) syncLiveEntryArrivals(v *sessionView, reduceMotion bool) {
	if v == nil || len(v.history) == 0 {
		return
	}
	if v.knownEntries == nil {
		v.knownEntries = make(map[string]struct{}, max(len(v.history), 16))
	}
	if !v.historySeeded {
		for _, e := range v.history {
			v.knownEntries[e.ID] = struct{}{}
		}
		v.historySeeded = true
		return
	}
	for _, e := range v.history {
		if _, seen := v.knownEntries[e.ID]; seen {
			continue
		}
		v.knownEntries[e.ID] = struct{}{}
		if reduceMotion || s.bgResumeSnap || s.windowHidden || (e.Kind != "assistant" && e.Kind != "reasoning" && e.Kind != "tool" && e.Kind != "subagent") {
			continue
		}
		if e.RunID == "" {
			continue
		}
		active := s.isRunActiveState(e.RunID)
		if !active && !v.seenLiveRuns[e.RunID] {
			continue
		}
		if v.liveArrived == nil {
			v.liveArrived = make(map[string]bool, 16)
		}
		v.liveArrived[e.ID] = true
		if e.Kind == "assistant" {
			if v.streamedRuns == nil {
				v.streamedRuns = make(map[string]bool, 8)
			}
			v.streamedRuns[e.RunID] = true
			if v.entryRevealing == nil {
				v.entryRevealing = make(map[string]bool, 16)
			}
			v.entryRevealing[e.ID] = true
		}
	}
}

// syncTurnSettleStates orchestrates a silky Live -> Settled transition for completed runs:
//  1. Holds the live layout steady while a fast streaming final reply finishes its liquid reveal
//     (plus a 160ms breathing beat) so text never teleports under the user's eyes mid-stream.
//  2. Smoothly collapses the intermediate process from its measured natural height to 0 over
//     340ms while fading in the settled "已工作 N 秒" receipt right above it.
//  3. Settles strictly to 0 FPS once complete (or skips immediately for loaded history / ReduceMotion).
func (s *desktop) syncTurnSettleStates(c *ui.Context, t domain.Thread, v *sessionView, reduceMotion bool) bool {
	if !reduceMotion {
		for _, r := range s.snapshot.Runs {
			if r.ThreadID == t.ID && (r.State == domain.Running || r.State == domain.Dispatching) {
				if v.seenLiveRuns == nil {
					v.seenLiveRuns = make(map[string]bool, 8)
				}
				v.seenLiveRuns[r.ID] = true
			}
		}
	}
	rows := s.cachedTimelineRows(t.ID, v.history)
	now := c.Now()
	const (
		maxWaitReveal = 2500 * time.Millisecond
		settleBreath  = 160 * time.Millisecond
		foldDur       = 340 * time.Millisecond
	)
	anyActive := false
	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowWorkHeader || row.isLive || row.isSegment || len(row.folded) == 0 || row.runID == "" {
			continue
		}
		if s.runStateFor(row.runID) != domain.Completed {
			continue
		}
		if reduceMotion || s.bgResumeSnap || s.windowHidden || !v.seenLiveRuns[row.runID] || v.expanded[row.key] {
			if st := v.turnSettle[row.runID]; st != nil {
				st.phase = settleDone
				st.progress = 1
			} else if s.bgResumeSnap || s.windowHidden {
				if v.turnSettle == nil {
					v.turnSettle = make(map[string]*runSettleState, 8)
				}
				v.turnSettle[row.runID] = &runSettleState{
					runID:    row.runID,
					phase:    settleDone,
					progress: 1,
				}
			}
			if s.bgResumeSnap || s.windowHidden {
				for j := i + 1; j < len(rows) && rows[j].runID == row.runID; j++ {
					if rows[j].kind == timelineRowEntry && rows[j].entry.ID != "" {
						delete(v.entryRevealing, rows[j].entry.ID)
					}
				}
			}
			continue
		}
		if v.turnSettle == nil {
			v.turnSettle = make(map[string]*runSettleState, 8)
		}
		st := v.turnSettle[row.runID]
		if st == nil {
			liveItems := make([]timelineRow, len(row.folded))
			copy(liveItems, row.folded)
			segIdx := 0
			for idx := range liveItems {
				if liveItems[idx].kind == timelineRowWorkHeader && liveItems[idx].isSegment {
					liveItems[idx].key = workSegmentKey(row.runID, segIdx)
					segIdx++
				}
			}
			st = &runSettleState{
				runID:       row.runID,
				completedAt: now,
				liveItems:   liveItems,
			}
			if v.streamedRuns[row.runID] {
				st.phase = settleWaitingReveal
			} else {
				st.phase = settleFolding
				st.foldStartAt = now
			}
			v.turnSettle[row.runID] = st
		}
		switch st.phase {
		case settleWaitingReveal:
			stillRevealing := false
			for j := i + 1; j < len(rows) && rows[j].runID == row.runID; j++ {
				if rows[j].kind == timelineRowEntry && rows[j].entry.Kind == "assistant" && v.entryRevealing[rows[j].entry.ID] {
					stillRevealing = true
					break
				}
			}
			if stillRevealing && now.Sub(st.completedAt) < maxWaitReveal {
				anyActive = true
				c.AnimationFrame()
				continue
			}
			if st.revealedAt.IsZero() {
				st.revealedAt = now
			}
			if now.Sub(st.revealedAt) < settleBreath {
				anyActive = true
				c.AnimationFrame()
				continue
			}
			st.phase = settleFolding
			st.foldStartAt = now
			st.progress = 0
			anyActive = true
			c.AnimationFrame()
		case settleFolding:
			if st.naturalH <= 0 {
				// First folding frame measures the exact natural height of intermediate steps
				// before shrinking so the final answer starts gliding from 0.0px offset.
				st.foldStartAt = now
				st.progress = 0
				anyActive = true
				c.AnimationFrame()
				continue
			}
			el := now.Sub(st.foldStartAt)
			if el >= foldDur {
				st.progress = 1
				st.phase = settleDone
				continue
			}
			st.progress = smoothEaseInOut(float32(el) / float32(foldDur))
			anyActive = true
			c.AnimationFrame()
		}
	}
	return anyActive
}

// syncTurnChangesReveal smoothly choreographs the arrival of a completed turn's
// "N changed files" card so it never slams onto screen at full height while the
// final reply is still finishing its reveal. Loaded history, ReduceMotion, and
// background-restored turns settle immediately at 0 FPS.
func (s *desktop) syncTurnChangesReveal(c *ui.Context, t domain.Thread, v *sessionView, reduceMotion bool) bool {
	if v == nil {
		return false
	}
	rows := s.cachedTimelineRows(t.ID, v.history)
	now := c.Now()
	const (
		maxWaitReveal      = 2500 * time.Millisecond
		changesBreathDelay = 90 * time.Millisecond
		changesRevealDur   = 320 * time.Millisecond
	)
	anyActive := false
	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowChanges || row.runID == "" {
			continue
		}
		if !v.seenLiveRuns[row.runID] {
			continue
		}
		if reduceMotion || s.bgResumeSnap || s.windowHidden {
			if v.turnChangesReveal == nil {
				v.turnChangesReveal = make(map[string]*turnChangesRevealAnim, 8)
			}
			v.turnChangesReveal[row.key] = &turnChangesRevealAnim{
				phase:    changesDone,
				progress: 1,
			}
			continue
		}
		if v.turnChangesReveal == nil {
			v.turnChangesReveal = make(map[string]*turnChangesRevealAnim, 8)
		}
		st := v.turnChangesReveal[row.key]
		if st == nil {
			st = &turnChangesRevealAnim{
				phase:       changesWaitingReveal,
				completedAt: now,
			}
			v.turnChangesReveal[row.key] = st
		}
		switch st.phase {
		case changesWaitingReveal:
			stillRevealing := false
			for j := range rows {
				if rows[j].runID == row.runID && rows[j].kind == timelineRowEntry && rows[j].entry.Kind == "assistant" && v.entryRevealing[rows[j].entry.ID] {
					stillRevealing = true
					break
				}
			}
			if stillRevealing && now.Sub(st.completedAt) < maxWaitReveal {
				anyActive = true
				c.AnimationFrame()
				continue
			}
			if st.revealedAt.IsZero() {
				st.revealedAt = now
			}
			if now.Sub(st.revealedAt) < changesBreathDelay {
				anyActive = true
				c.AnimationFrame()
				continue
			}
			st.phase = changesRevealing
			st.startedAt = now
			st.progress = 0
			anyActive = true
			c.AnimationFrame()
		case changesRevealing:
			if st.naturalH <= 0 {
				// Frame 0 measures natural card height invisibly at 0px height (zero flash).
				st.startedAt = now
				st.progress = 0
				anyActive = true
				c.AnimationFrame()
				continue
			}
			el := now.Sub(st.startedAt)
			if el >= changesRevealDur {
				st.progress = 1
				st.phase = changesDone
				continue
			}
			st.progress = easeOutCubic(float32(el) / float32(changesRevealDur))
			anyActive = true
			c.AnimationFrame()
		}
	}
	return anyActive
}

type timelineListRowKind uint8

const (
	timelineListContent timelineListRowKind = iota
	timelineListTool
	timelineListLiveTrace
	timelineListFoldingProcess
	timelineListDisclosureAnim
)

type timelineListRow struct {
	kind          timelineListRowKind
	key           string
	animKey       string
	model         *timelineRow
	items         []timelineRow
	settle        *runSettleState
	disclosure    *disclosureAnim
	settleOpacity float32
	gap           float32
	folded        bool
	inSegment     bool
	toolIndex     int
}

func isTraceStepRow(r *timelineRow) bool {
	if r == nil {
		return false
	}
	switch r.kind {
	case timelineRowToolGroup, timelineRowToolStep:
		return true
	case timelineRowEntry:
		return r.entry.Kind == "reasoning"
	default:
		return false
	}
}

func isLiveTraceBundleRow(r *timelineRow) bool {
	if r == nil {
		return false
	}
	switch r.kind {
	case timelineRowWorkHeader, timelineRowLiveStatus:
		return true
	case timelineRowEntry:
		return r.entry.Kind == "reasoning"
	default:
		return false
	}
}

func reasoningRowEntries(r timelineRow) []domain.Entry {
	if r.kind != timelineRowEntry || r.entry.Kind != "reasoning" {
		return nil
	}
	if len(r.tools) > 0 {
		return r.tools
	}
	return []domain.Entry{r.entry}
}

func reasoningRowTail(r timelineRow) domain.Entry {
	if len(r.tools) > 0 {
		return r.tools[len(r.tools)-1]
	}
	return r.entry
}

func mergeReasoningIntoRow(dst *timelineRow, extra ...domain.Entry) {
	if dst == nil || len(extra) == 0 {
		return
	}
	if len(dst.tools) == 0 {
		dst.tools = append([]domain.Entry{dst.entry}, extra...)
	} else {
		dst.tools = append(dst.tools, extra...)
	}
}

func anyEntryRevealing(v *sessionView, entries []domain.Entry) bool {
	if v == nil {
		return false
	}
	for _, e := range entries {
		if v.entryRevealing[e.ID] {
			return true
		}
	}
	return false
}

func (s *desktop) isRunActiveState(runID string) bool {
	if runID == "" {
		return false
	}
	st := s.runStateFor(runID)
	return st == domain.Running || st == domain.Dispatching || st == domain.Cancelling || st == domain.NeedsReconcile
}

const (
	liveToolTailGrace   = 320 * time.Millisecond
	liveReasonTailGrace = 380 * time.Millisecond
)

// syncLiveTraceGrace coordinates two calm anti-strobe windows during an active turn:
//  1. Tool -> Tool/Waiting (320ms): holds a just-finished tail tool segment stationary so
//     back-to-back commands morph smoothly on one bar without flashing a separate "思考中" row.
//  2. Reasoning -> Tool (380ms): holds a live-seen reasoning entry gently active after its
//     streamPacer finishes revealing so a quick Thinking -> Tool handoff never flashes a
//     phantom bottom "思考中" row in between.
func (s *desktop) syncLiveTraceGrace(c *ui.Context, t domain.Thread, v *sessionView, reduceMotion bool) {
	if v == nil {
		return
	}
	rows := s.cachedTimelineRows(t.ID, v.history)
	now := c.Now()

	// Track which reasoning entries have ever been observed actively streaming so pre-completed
	// history entries never incur an artificial grace delay.
	if !reduceMotion {
		for i := range rows {
			r := &rows[i]
			if r.kind == timelineRowEntry && r.entry.Kind == "reasoning" && s.isRunActiveState(r.runID) {
				tail := reasoningRowTail(*r)
				if isReasoningEntryLive(tail, v.history, true) {
					if v.seenLiveReasoning == nil {
						v.seenLiveReasoning = make(map[string]bool, 8)
					}
					v.seenLiveReasoning[r.entry.ID] = true
					v.seenLiveReasoning[tail.ID] = true
				}
			}
		}
	}

	activeSegKeys := make(map[string]struct{}, 4)
	activeReasonKeys := make(map[string]struct{}, 4)
	clear(v.liveSegGraceActive)
	clear(v.liveReasonGraceActive)

	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowWorkHeader || !row.isLive || len(row.folded) > 0 || i == 0 {
			continue
		}
		prev := &rows[i-1]
		if prev.runID != row.runID {
			continue
		}

		// Case 1: Tail tool segment just finished -> hold live for 320ms anti-strobe grace.
		if row.afterToolSeg && prev.kind == timelineRowWorkHeader && len(prev.folded) > 0 {
			if reduceMotion || s.bgResumeSnap || s.windowHidden {
				delete(v.liveSegGrace, prev.key)
				continue
			}
			activeSegKeys[prev.key] = struct{}{}
			if v.liveSegGrace == nil {
				v.liveSegGrace = make(map[string]time.Time, 4)
			}
			endedAt, ok := v.liveSegGrace[prev.key]
			if !ok {
				endedAt = now
				v.liveSegGrace[prev.key] = endedAt
			}
			if rem := liveToolTailGrace - now.Sub(endedAt); rem > 0 {
				if v.liveSegGraceActive == nil {
					v.liveSegGraceActive = make(map[string]bool, 4)
				}
				v.liveSegGraceActive[prev.key] = true
				c.After(rem)
			}
			continue
		}

		// Case 2: Tail reasoning block just finished -> wait for streamPacer/fade reveal, then
		// hold 380ms calm grace so an imminent next thought segment or tool call unfolds directly
		// with zero flash.
		if row.afterReasoning && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" {
			leadID := prev.entry.ID
			tail := reasoningRowTail(*prev)
			entries := reasoningRowEntries(*prev)
			seen := v.seenLiveReasoning[leadID] || v.seenLiveReasoning[tail.ID]
			if reduceMotion || s.bgResumeSnap || s.windowHidden || !seen {
				delete(v.liveReasonGrace, leadID)
				continue
			}
			activeReasonKeys[leadID] = struct{}{}
			if anyEntryRevealing(v, entries) {
				// Still revealing paced thinking text; hold off starting the post-reveal grace timer.
				delete(v.liveReasonGrace, leadID)
				continue
			}
			if v.liveReasonGrace == nil {
				v.liveReasonGrace = make(map[string]time.Time, 4)
			}
			endedAt, ok := v.liveReasonGrace[leadID]
			if !ok {
				endedAt = now
				v.liveReasonGrace[leadID] = endedAt
			}
			if rem := liveReasonTailGrace - now.Sub(endedAt); rem > 0 {
				if v.liveReasonGraceActive == nil {
					v.liveReasonGraceActive = make(map[string]bool, 4)
				}
				v.liveReasonGraceActive[leadID] = true
				c.After(rem)
			}
		}
	}

	for k := range v.liveSegGrace {
		if _, ok := activeSegKeys[k]; !ok {
			delete(v.liveSegGrace, k)
		}
	}
	for k := range v.liveReasonGrace {
		if _, ok := activeReasonKeys[k]; !ok {
			delete(v.liveReasonGrace, k)
		}
	}
}

func hasActiveTurnSettle(v *sessionView) bool {
	if v == nil {
		return false
	}
	if len(v.liveSegGraceActive) > 0 || len(v.liveReasonGraceActive) > 0 || len(v.entryRevealing) > 0 || len(v.disclosureAnims) > 0 {
		return true
	}
	for _, st := range v.turnSettle {
		if st != nil && st.phase != settleDone {
			return true
		}
	}
	for _, st := range v.turnChangesReveal {
		if st != nil && st.phase != changesDone {
			return true
		}
	}
	return false
}

func timelineRowGap(prev, row *timelineRow) float32 {
	if prev == nil {
		return 0
	}
	gap := float32(14)
	switch {
	case row.kind == timelineRowEntry && row.entry.Kind == "input":
		gap = 28
	case prev.kind == timelineRowLiveTurnHeader:
		gap = 10
	case isTraceStepRow(row) && (isTraceStepRow(prev) || prev.kind == timelineRowLiveStatus || prev.kind == timelineRowWorkHeader):
		gap = 2
	case row.kind == timelineRowEntry && row.entry.Kind == "assistant" && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning":
		gap = 8
	case row.kind == timelineRowWorkHeader && row.isLive && row.afterToolSeg && prev.kind == timelineRowWorkHeader:
		gap = 4
	case row.kind == timelineRowWorkHeader && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning":
		gap = 6
	case prev.kind == timelineRowWorkHeader && row.kind == timelineRowEntry && row.entry.Kind == "reasoning":
		gap = 6
	case row.kind == timelineRowWorkHeader && prev.kind == timelineRowEntry && prev.entry.Kind == "assistant":
		gap = 10
	case prev.kind == timelineRowWorkHeader && row.kind == timelineRowEntry && row.entry.Kind == "assistant":
		gap = 10
	case row.kind == timelineRowNowLine:
		gap = 6
	case row.kind == timelineRowInterruptedBar:
		gap = 10
	case row.kind == timelineRowSubagentGroup && (isTraceStepRow(prev) || prev.kind == timelineRowLiveStatus || prev.kind == timelineRowWorkHeader):
		gap = 6
	case row.kind == timelineRowChanges:
		gap = 10
	}
	return gap
}

// appendBundledLiveItems appends live-style turn items, grouping each contiguous run of trace
// items (thinking blocks, tool bars, waiting indicators) into ONE timelineListLiveTrace row
// so MyGo's Collapse enter/exit transitions run smoothly at 60fps across Thinking <-> Tool swaps.
func (s *desktop) appendBundledLiveItems(listRows []timelineListRow, items []timelineRow, v *sessionView, firstGap float32, runID string, spanCounter map[string]int) []timelineListRow {
	for i := 0; i < len(items); {
		row := &items[i]
		gap := firstGap
		if i > 0 {
			gap = timelineRowGap(&items[i-1], row)
		}
		if !isLiveTraceBundleRow(row) {
			listRows = appendTimelineListRows(listRows, row, v.expanded, nil, gap, false, false)
			i++
			continue
		}
		// Collect contiguous trace rows for this span into one persistent Column.
		// When a live work/tool header is animating or expanded, split directly after it so
		// the expand/collapse glides via disclosureAnim and then hands off to virtualized ui.List rows!
		var group []timelineRow
		groupGap := gap
		flushGroup := func() {
			if len(group) == 0 {
				return
			}
			idx := spanCounter[runID]
			spanCounter[runID] = idx + 1
			listRows = append(listRows, timelineListRow{
				kind:  timelineListLiveTrace,
				key:   fmt.Sprintf("live-trace/%s/%d", runID, idx),
				items: group,
				gap:   groupGap,
			})
			group = nil
			groupGap = 4
		}
		j := i
		for j < len(items) && items[j].runID == runID && isLiveTraceBundleRow(&items[j]) {
			cur := items[j]
			// Suppress live-tail/ during active tool grace or reasoning reveal/grace windows.
			if cur.kind == timelineRowWorkHeader && cur.isLive && len(cur.folded) == 0 && j > i {
				prev := &items[j-1]
				if cur.afterToolSeg && prev.kind == timelineRowWorkHeader && len(prev.folded) > 0 &&
					v != nil && v.liveSegGraceActive[prev.key] {
					j++
					continue
				}
				if cur.afterReasoning && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" &&
					v != nil && (anyEntryRevealing(v, reasoningRowEntries(*prev)) || v.liveReasonGraceActive[prev.entry.ID]) {
					j++
					continue
				}
			}
			// Keep just-finished tail tool segment visually live during its 320ms anti-strobe grace.
			if cur.kind == timelineRowWorkHeader && !cur.isLive && len(cur.folded) > 0 &&
				v != nil && v.liveSegGraceActive[cur.key] {
				cur.isLive = true
				if r, ok := s.run(cur.runID); ok {
					cur.startedAt = r.StartedAt
					if cur.startedAt.IsZero() {
						cur.startedAt = r.CreatedAt
					}
				}
			}
			group = append(group, cur)
			if cur.kind == timelineRowWorkHeader && len(cur.folded) > 0 && v != nil {
				anim := v.disclosureAnims[cur.key]
				if anim != nil || v.expanded[cur.key] {
					flushGroup()
					segModel := cur
					if anim != nil {
						listRows = append(listRows, timelineListRow{
							kind:       timelineListDisclosureAnim,
							key:        "disc-anim/" + segModel.key,
							animKey:    segModel.key,
							model:      &segModel,
							disclosure: anim,
							gap:        2 * anim.progress,
							folded:     true,
							inSegment:  true,
						})
					} else {
						for k := range segModel.folded {
							listRows = appendTimelineListRows(listRows, &segModel.folded[k], v.expanded, v.disclosureAnims, 2, true, true)
						}
					}
				}
			}
			j++
		}
		flushGroup()
		i = j
	}
	return listRows
}

func (s *desktop) timelineListRows(threadID string, v *sessionView) []timelineListRow {
	rows := s.cachedTimelineRows(threadID, v.history)
	settleActive := hasActiveTurnSettle(v)
	cache := &s.timelineCache
	if !settleActive && cache.listRows != nil && maps.Equal(cache.expanded, v.expanded) {
		return cache.listRows
	}

	// Hand each visible detail to the same virtual list, so opening a long
	// tool group does not turn it into a single oversized row.
	listRows := make([]timelineListRow, 0, len(rows))
	spanCounter := make(map[string]int, 4)
	for i := 0; i < len(rows); {
		row := &rows[i]
		var prev *timelineRow
		if i > 0 {
			prev = &rows[i-1]
		}
		gap := timelineRowGap(prev, row)

		// Group contiguous live-turn trace rows (thinking, tool segments, live indicators) into
		// ONE persistent Column so MyGo's Collapse Enter/Exit transitions animate smoothly at 60fps
		// instead of snapping across virtualized ui.List row boundaries.
		if s.isRunActiveState(row.runID) && isLiveTraceBundleRow(row) {
			runID := row.runID
			j := i
			for j < len(rows) && rows[j].runID == runID && isLiveTraceBundleRow(&rows[j]) {
				j++
			}
			listRows = s.appendBundledLiveItems(listRows, rows[i:j], v, gap, runID, spanCounter)
			i = j
			continue
		}

		if row.kind == timelineRowWorkHeader && !row.isLive && !row.isSegment && len(row.folded) > 0 {
			if st := v.turnSettle[row.runID]; st != nil && !v.expanded[row.key] {
				switch st.phase {
				case settleWaitingReveal:
					// Keep the turn header & bottom divider anchored at the exact same 32px slot
					// while the final answer finishes its liquid reveal above the folding process.
					hdr := timelineRow{
						kind:     timelineRowLiveTurnHeader,
						key:      "live-turn-hdr/" + row.runID,
						runID:    row.runID,
						isLive:   false,
						duration: row.duration,
					}
					listRows = append(listRows, timelineListRow{
						kind:  timelineListContent,
						key:   hdr.key,
						model: &hdr,
						gap:   gap,
					})
					listRows = s.appendBundledLiveItems(listRows, st.liveItems, v, 10, row.runID, spanCounter)
					i++
					continue
				case settleFolding:
					// Keep the settled receipt + bottom divider anchored at full opacity while
					// intermediate steps smoothly collapse beneath the divider line.
					listRows = append(listRows, timelineListRow{
						kind:  timelineListContent,
						key:   row.key,
						model: row,
						gap:   gap,
					})
					listRows = append(listRows, timelineListRow{
						kind:   timelineListFoldingProcess,
						key:    "folding-proc/" + row.runID,
						model:  row,
						settle: st,
						gap:    10 * (1 - st.progress),
					})
					i++
					continue
				}
			}
		}
		if row.kind == timelineRowChanges {
			if rev := v.turnChangesReveal[row.key]; rev != nil {
				if rev.phase == changesWaitingReveal {
					i++
					continue
				}
				if rev.phase == changesRevealing {
					gap *= clamp01(rev.progress)
				}
			}
		}
		listRows = appendTimelineListRows(listRows, row, v.expanded, v.disclosureAnims, gap, false, false)
		if len(row.folded) > 0 && !row.isSegment {
			if anim := v.disclosureAnims[row.key]; anim != nil {
				listRows = append(listRows, timelineListRow{
					kind:       timelineListDisclosureAnim,
					key:        "disc-anim/" + row.key,
					animKey:    row.key,
					model:      row,
					disclosure: anim,
					gap:        8 * anim.progress,
				})
			} else if v.expanded[row.key] {
				for j := range row.folded {
					listRows = appendTimelineListRows(listRows, &row.folded[j], v.expanded, v.disclosureAnims, foldedRowGap(row.folded, j), true, false)
				}
			}
		}
		i++
	}
	if !settleActive {
		cache.expanded = maps.Clone(v.expanded)
		cache.listRows = listRows
	} else {
		cache.listRows = nil
	}
	return listRows
}

func foldedRowGap(folded []timelineRow, j int) float32 {
	if j == 0 {
		return 8
	}
	if isTraceStepRow(&folded[j]) && isTraceStepRow(&folded[j-1]) {
		return 2
	}
	if folded[j].kind == timelineRowSubagentGroup || folded[j-1].kind == timelineRowSubagentGroup {
		return 5
	}
	return 7
}

func appendTimelineListRows(rows []timelineListRow, row *timelineRow, expanded map[string]bool, discAnims map[string]*disclosureAnim, gap float32, folded, inSegment bool) []timelineListRow {
	rows = append(rows, timelineListRow{kind: timelineListContent, key: row.key, model: row, gap: gap, folded: folded, inSegment: inSegment})
	if row.kind == timelineRowWorkHeader && row.isSegment && len(row.folded) > 0 {
		if anim := discAnims[row.key]; anim != nil {
			rows = append(rows, timelineListRow{
				kind:       timelineListDisclosureAnim,
				key:        "disc-anim/" + row.key,
				animKey:    row.key,
				model:      row,
				disclosure: anim,
				gap:        2 * anim.progress,
				folded:     true,
				inSegment:  true,
			})
		} else if expanded[row.key] {
			for j := range row.folded {
				rows = appendTimelineListRows(rows, &row.folded[j], expanded, discAnims, 2, true, true)
			}
		}
		return rows
	}
	if row.kind == timelineRowToolGroup {
		gkey := row.key + "/group"
		if anim := discAnims[gkey]; anim != nil {
			rows = append(rows, timelineListRow{
				kind:       timelineListDisclosureAnim,
				key:        "disc-anim/" + gkey,
				animKey:    gkey,
				model:      row,
				disclosure: anim,
				inSegment:  inSegment,
			})
		} else if expanded[gkey] {
			for i, tool := range row.tools {
				rows = append(rows, timelineListRow{kind: timelineListTool, key: row.key + "/tool/" + tool.ID, model: row, toolIndex: i, inSegment: inSegment})
			}
		}
	}
	return rows
}

func (s *desktop) renderTimelineListRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineListRow) {
	if row.kind == timelineListDisclosureAnim {
		s.renderDisclosureAnimRow(c, p, t, v, row)
		return
	}
	if row.inSegment {
		ui.Column(c).FillWidth().Margin(0, 0, 0, 10).Padding(0, 0, 0, 14).
			BorderWidth(0, 0, 0, 1).BorderColor(traceSpineColor(p, false)).Children(func() {
			inner := row
			inner.inSegment = false
			s.renderTimelineListRow(c, p, t, v, inner)
		})
		return
	}
	if row.kind == timelineListTool {
		s.toolGroupEntry(c, p, v, row.model, row.toolIndex)
		return
	}
	if row.kind == timelineListLiveTrace {
		s.renderLiveTraceSpine(c, p, t, v, row.key, row.items)
		return
	}
	if row.kind == timelineListFoldingProcess {
		s.renderFoldingProcessRow(c, p, t, v, row.settle)
		return
	}

	model := row.model
	switch model.kind {
	case timelineRowLiveTurnHeader:
		s.v1LiveTurnHeader(c, p, t, *model)
	case timelineRowWorkHeader:
		if model.isLive {
			s.v1LiveWorkBar(c, p, t, v, *model)
		} else if row.settleOpacity > 0 && row.settleOpacity < 0.999 {
			ui.Box(c.Key(model.key + "/settle-fade")).FillWidth().Opacity(row.settleOpacity).Children(func() {
				s.v1TurnSummary(c, p, t, v, *model)
			})
		} else {
			s.v1TurnSummary(c, p, t, v, *model)
		}
	case timelineRowLiveStatus:
		s.liveStatusRow(c, p, t, v, *model)
	case timelineRowNowLine:
		s.v1NowLine(c, p, t, v, *model)
	case timelineRowInterruptedBar:
		s.v1InterruptedBar(c, p, t, v, *model)
	case timelineRowToolGroup:
		s.toolGroup(c, p, v, model)
	case timelineRowToolStep:
		s.v1StepRow(c, p, v, model)
	case timelineRowSubagentGroup:
		s.subagentGroup(c, p, t, v, model.tools)
	case timelineRowHookGroup:
		s.hookGroupDivider(c, p, *model)
	case timelineRowChanges:
		s.turnChangesCard(c, p, t, v, *model)
	default:
		if row.folded {
			switch model.entry.Kind {
			case "reasoning":
				active := s.isRunActiveState(model.runID)
				s.reasoningBlock(c, p, t, v, reasoningRowEntries(*model), active, active)
				return
			case "assistant":
				s.foldedPreambleEntry(c, t, model.entry)
				return
			}
		}
		s.entry(c, p, t, v, *model)
	}
}

func (s *desktop) renderLiveExploreChildren(c *ui.Context, p palette, t domain.Thread, v *sessionView, grp *timelineRow) {
	if grp == nil || grp.kind != timelineRowToolGroup {
		return
	}
	gkey := grp.key + "/group"
	if anim := v.disclosureAnims[gkey]; anim != nil {
		s.renderDisclosureAnimRow(c, p, t, v, timelineListRow{
			kind:       timelineListDisclosureAnim,
			key:        "disc-anim/" + gkey,
			animKey:    gkey,
			model:      grp,
			disclosure: anim,
		})
		return
	}
	if v.expanded[gkey] {
		ui.Column(c.Key("live-grp-body-" + gkey)).FillWidth().Children(func() {
			for k := range grp.tools {
				s.toolGroupEntry(c, p, v, grp, k)
			}
		})
	}
}

// renderLiveTraceSpine renders a contiguous live trace span (thinking blocks, tool bars,
// expanded tool details, and waiting indicators) inside ONE persistent Column connected by a
// whisper-soft 1.5px vertical hairline down the 20x20 icon gutter. Because sibling rows share
// one parent Column instead of separate virtualized ui.List rows, MyGo's Collapse Enter/Exit
// transitions execute smoothly at 60fps across every Thinking <-> Tool transition.
func (s *desktop) renderLiveTraceSpine(c *ui.Context, p palette, t domain.Thread, v *sessionView, key string, items []timelineRow) {
	if len(items) == 0 {
		return
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	collapseTr := traceCollapseTransition(p, reduceMotion)
	ui.Column(c.Key(key)).FillWidth().Children(func() {
		for i := range items {
			item := items[i]
			if i > 0 {
				conn := ui.Box(c.Key(item.key+"/spine-conn")).Height(6).Margin(0, 0, 0, 11.25).
					BorderWidth(0, 0, 0, 1.5).BorderColor(traceSpineColor(p, false)).
					Transition(collapseTr)
				switch {
				case item.kind == timelineRowWorkHeader:
					if _, ak := s.liveSegmentAppearProgress(c, v, item, reduceMotion); ak < 0.999 {
						conn.Height(6 * ak).Opacity(ak)
					}
				case item.kind == timelineRowEntry && item.entry.Kind == "reasoning":
					entries := reasoningRowEntries(item)
					live := isReasoningEntryLive(reasoningRowTail(item), v.history, s.isRunActiveState(item.runID))
					if _, ak, _ := s.liveReasoningAppearProgress(c, v, entries, live, reduceMotion); ak < 0.999 {
						conn.Height(6 * ak).Opacity(ak)
					}
				}
			}
			s.renderTimelineListRow(c, p, t, v, timelineListRow{
				kind:  timelineListContent,
				key:   item.key,
				model: &item,
			})
			if item.kind == timelineRowToolGroup {
				s.renderLiveExploreChildren(c, p, t, v, &item)
			}
		}
	})
}

// renderFoldingProcessRow smoothly collapses a completed turn's intermediate process rows
// from their measured natural height down to 0 over 340ms (clip + fade + gentle upward tuck)
// so the final answer glides cleanly into place instead of teleporting upward in 1 frame.
func (s *desktop) renderFoldingProcessRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, st *runSettleState) {
	if st == nil || len(st.liveItems) == 0 {
		return
	}
	k := clamp01(st.progress)
	outer := ui.Box(c.Key("fold-proc-clip-" + st.runID)).FillWidth().Clip()
	if st.naturalH > 0 {
		h := st.naturalH * (1 - k)
		if h < 0 {
			h = 0
		}
		outer.Height(h)
	}
	outer.Children(func() {
		inner := ui.Column(c.Key("fold-proc-inner-"+st.runID)).FillWidth().
			Opacity(clamp01(1-k*1.25)).Translate(0, -k*10)
		if st.naturalH <= 0 {
			inner.DrawOver(func(_ *ui.Painter, r ui.Rect) {
				if r.H > 0 && st.naturalH <= 0 {
					st.naturalH = r.H
				}
			})
		}
		inner.Children(func() {
			bundled := s.appendBundledLiveItems(nil, st.liveItems, v, 0, st.runID, make(map[string]int, 2))
			for i := range bundled {
				row := bundled[i]
				if i > 0 && row.gap > 0 {
					ui.Box(c).Height(row.gap)
				}
				s.renderTimelineListRow(c, p, t, v, row)
			}
		})
	})
}

// renderDisclosureAnimRow renders a height-clipped, fading, gently sliding curtain for a
// user-toggled list disclosure (settled turn summary, interrupted bar, or explore tool group).
// Using ClipY() with a Shrink(0) inner column measures true intrinsic height on Frame 0 while
// clipping at 0px on expand (zero 1-frame flash) and matching full height on collapse (zero pop),
// handing off invisibly to virtualized ui.List rows once settled.
func (s *desktop) renderDisclosureAnimRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineListRow) {
	anim := row.disclosure
	model := row.model
	if anim == nil || model == nil {
		return
	}
	k := clamp01(anim.progress)
	clip := ui.Column(c.Key("disc-clip-" + row.animKey)).FillWidth().Shrink(0)
	var inner ui.Element
	clip.Children(func() {
		inner = ui.Column(c.Key("disc-inner-" + row.animKey)).FillWidth().Shrink(0)
		if k < 0.999 {
			opScale := float32(1.45)
			if !anim.opening {
				opScale = 1.35
			}
			inner.Opacity(clamp01(k*opScale)).Translate(0, -(1-k)*8)
		}
		inner.Children(func() {
			renderToolGroupChildren := func(grp *timelineRow, maxItems int) {
				tLimit := min(len(grp.tools), maxItems)
				for idx := range tLimit {
					s.toolGroupEntry(c, p, v, grp, idx)
				}
			}
			renderSegmentChildren := func(seg *timelineRow) {
				ui.Column(c).FillWidth().Margin(0, 0, 0, 10).Padding(1, 0, 1, 14).Gap(2).
					BorderWidth(0, 0, 0, 1).BorderColor(traceSpineColor(p, false)).Children(func() {
					sLimit := min(len(seg.folded), 20)
					for k := range sLimit {
						sf := seg.folded[k]
						s.renderTimelineListRow(c, p, t, v, timelineListRow{
							kind:   timelineListContent,
							key:    sf.key,
							model:  &sf,
							folded: true,
						})
						if sf.kind == timelineRowToolGroup && v.expanded[sf.key+"/group"] {
							renderToolGroupChildren(&sf, 16)
						}
					}
				})
			}
			if model.kind == timelineRowToolGroup {
				if row.inSegment {
					ui.Column(c).FillWidth().Margin(0, 0, 0, 11.25).Padding(1, 0, 1, 14).
						BorderWidth(0, 0, 0, 1.5).BorderColor(traceSpineColor(p, false)).Children(func() {
						renderToolGroupChildren(model, 40)
					})
					return
				}
				renderToolGroupChildren(model, 40)
				return
			}
			if model.kind == timelineRowWorkHeader && model.isSegment {
				renderSegmentChildren(model)
				return
			}
			limit := min(len(model.folded), 32)
			for j := range limit {
				if j > 0 {
					if gap := foldedRowGap(model.folded, j); gap > 0 {
						ui.Box(c).Height(gap)
					}
				}
				f := model.folded[j]
				s.renderTimelineListRow(c, p, t, v, timelineListRow{
					kind:   timelineListContent,
					key:    f.key,
					model:  &f,
					folded: true,
				})
				if f.kind == timelineRowWorkHeader && f.isSegment && v.expanded[f.key] {
					renderSegmentChildren(&f)
				} else if f.kind == timelineRowToolGroup && v.expanded[f.key+"/group"] {
					renderToolGroupChildren(&f, 24)
				}
			}
		})
	})
	if h := inner.Bounds().H; h > 0 {
		anim.naturalH = h
	}
	if anim.naturalH > 0 {
		if k < 0.999 {
			clip.ClipY().Height(anim.naturalH * k)
		}
	} else if anim.opening {
		clip.ClipY().Height(0)
	}
}

// messageAppear returns the arrival opacity progress (0→1, ease-out over 180ms) of an
// incoming live message. History and already-seen messages return 1 at once; ReduceMotion
// disables the fade. Never adds vertical translate so ui.List.FollowAnimation remains the
// sole smooth vertical motion controller.
func (s *desktop) messageAppear(c *ui.Context, id string, streaming, reduceMotion bool) (float32, bool) {
	if s.msgAppear == nil || len(s.msgAppear) > 4096 {
		s.msgAppear = make(map[string]time.Time, 64)
	}
	at, ok := s.msgAppear[id]
	if !ok {
		if streaming && !s.bgResumeSnap && !s.windowHidden {
			at = c.Now()
		}
		s.msgAppear[id] = at
	}
	if at.IsZero() {
		return 1, false
	}
	if reduceMotion || s.bgResumeSnap || s.windowHidden {
		return 1, true
	}
	const dur = 180 * time.Millisecond
	el := c.Now().Sub(at)
	if el >= dur {
		return 1, true
	}
	c.AnimationFrame()
	return ui.EaseOut(clamp01(float32(el) / float32(dur))), true
}

func (v *sessionView) collapseFoldedReasonings(folded []timelineRow) {
	if v == nil || len(v.expanded) == 0 {
		return
	}
	var walk func(rows []timelineRow)
	walk = func(rows []timelineRow) {
		for _, r := range rows {
			if r.kind == timelineRowEntry && r.entry.Kind == "reasoning" {
				entries := reasoningRowEntries(r)
				if len(entries) > 0 && entries[0].ID != "" {
					delete(v.expanded, entries[0].ID+"/reasoning")
				}
			}
			if len(r.folded) > 0 {
				walk(r.folded)
			}
		}
	}
	walk(folded)
}

func (v *sessionView) toggleTimelineDetails(key string) {
	opening := !v.expanded[key]
	v.expanded[key] = opening
	v.list.HoldPlace()
	if v.disclosureAnims == nil {
		v.disclosureAnims = make(map[string]*disclosureAnim, 4)
	}
	if prev := v.disclosureAnims[key]; prev != nil {
		// Smoothly reverse mid-flight from current progress without restarting or jumping.
		prev.opening = opening
		prev.from = prev.progress
		prev.startedAt = time.Time{}
		return
	}
	start := float32(1)
	if opening {
		start = 0
	}
	v.disclosureAnims[key] = &disclosureAnim{
		opening:  opening,
		from:     start,
		progress: start,
	}
}

type olderHistoryReveal struct {
	gen       int
	seenGen   int
	startedAt time.Time
	active    bool
	entryIDs  map[string]bool
	runIDs    map[string]bool
	staggerN  int
}

const (
	olderRowRevealDur     = 280 * time.Millisecond
	olderRowStaggerStep   = 35 * time.Millisecond
	olderRowMaxStaggerIdx = 6
)

func (v *sessionView) triggerOlderHistoryReveal(entries []domain.Entry) {
	if len(entries) == 0 {
		return
	}
	eIDs := make(map[string]bool, len(entries))
	rIDs := make(map[string]bool, 8)
	for _, e := range entries {
		if e.ID != "" {
			eIDs[e.ID] = true
		}
		if e.RunID != "" {
			rIDs[e.RunID] = true
		}
	}
	stagger := min(len(entries), olderRowMaxStaggerIdx)
	if stagger < 0 {
		stagger = 0
	}
	v.olderReveal.entryIDs = eIDs
	v.olderReveal.runIDs = rIDs
	v.olderReveal.staggerN = stagger
	v.olderReveal.gen++
}

func (s *desktop) syncOlderHistoryReveal(c *ui.Context, v *sessionView, reduceMotion bool) {
	if v == nil {
		return
	}
	r := &v.olderReveal
	if reduceMotion || s.themeWave.active {
		r.seenGen = r.gen
		r.active = false
		r.entryIDs = nil
		r.runIDs = nil
		return
	}
	now := c.Now()
	if r.seenGen != r.gen {
		r.seenGen = r.gen
		r.startedAt = now
		r.active = true
		c.AnimationFrame()
		return
	}
	if !r.active {
		return
	}
	totalDur := olderRowRevealDur + time.Duration(r.staggerN)*olderRowStaggerStep
	if now.Sub(r.startedAt) >= totalDur {
		r.active = false
		r.entryIDs = nil
		r.runIDs = nil
		return
	}
	c.AnimationFrame()
}

func (v *sessionView) rowInOlderRevealBatch(row timelineListRow) bool {
	r := &v.olderReveal
	if !r.active || row.model == nil {
		return false
	}
	m := row.model
	if m.entry.ID != "" {
		return r.entryIDs[m.entry.ID]
	}
	if len(m.tools) > 0 && m.tools[0].ID != "" {
		return r.entryIDs[m.tools[0].ID]
	}
	if len(m.folded) > 0 && m.folded[0].entry.ID != "" {
		return r.entryIDs[m.folded[0].entry.ID]
	}
	if m.runID != "" {
		return r.runIDs[m.runID]
	}
	return false
}

func (v *sessionView) olderRowRevealProgress(c *ui.Context, row timelineListRow, idx int, reduceMotion bool) (float32, bool) {
	if reduceMotion || v == nil || !v.olderReveal.active || !v.rowInOlderRevealBatch(row) {
		return 1, false
	}
	staggerIdx := min(max(idx, 0), v.olderReveal.staggerN)
	delay := time.Duration(staggerIdx) * olderRowStaggerStep
	elapsed := c.Now().Sub(v.olderReveal.startedAt) - delay
	if elapsed <= 0 {
		return 0, true
	}
	if elapsed >= olderRowRevealDur {
		return 1, true
	}
	frac := clamp01(float32(elapsed) / float32(olderRowRevealDur))
	inv := 1 - frac
	return 1 - inv*inv*inv, true
}

func (s *desktop) loadEarlierMessagesRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, reduceMotion bool) {
	fetching := v.fetching
	if fetching {
		if v.fetchingSince.IsZero() {
			v.fetchingSince = c.Now()
		}
	} else {
		v.fetchingSince = time.Time{}
	}

	label := s.tr("Load earlier messages")
	if fetching {
		label = s.tr("Loading earlier messages…")
	}

	ui.Column(c.Key("load-older-wrap")).FillWidth().AlignItems(ui.Center).Gap(10).Padding(0, 0, 6, 0).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(12).Children(func() {
			ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle.Alpha(0.75))

			pill := ui.ButtonBase(c.Key("load-older")).Label(label).
				Height(28).Padding(0, 12).Gap(6).Radius(999).
				AlignItems(ui.Center).Shrink(0).Disabled(fetching).Transition(p.Transition)

			hovered := pill.Hovered() && !fetching
			switch {
			case fetching:
				pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.40)).Cursor(ui.CursorWait)
			case hovered:
				pill.Background(p.SurfaceHover).Border(1, p.Accent.Alpha(0.42)).Cursor(ui.CursorPointer)
			default:
				pill.Background(p.SurfaceRaised).Border(1, p.Border).Cursor(ui.CursorPointer)
			}

			pill.Children(func() {
				if fetching {
					spin := ui.Icon(c, kubai.LoaderCircle()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
					if !reduceMotion {
						spin.Rotate(spin.Loop("load-older-spin", 850*time.Millisecond, ui.Linear) * 360)
					}
					ui.Text(c, label).FontSize(12).FontWeight(560).TextColor(p.Accent).SingleLine()
					return
				}
				icCol := p.TextMuted
				txtCol := p.TextMuted
				if hovered {
					icCol = p.Accent
					txtCol = p.Text
				}
				ic := ui.Icon(c, kubai.History()).FontSize(12.5).TextColor(icCol).Shrink(0)
				if hovered && !reduceMotion {
					ic.Translate(0, -1)
				}
				ui.Text(c, label).FontSize(12).FontWeight(520).TextColor(txtCol).SingleLine()
			}).OnClick(func() { s.history(t.ID, v) })

			ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle.Alpha(0.75))
		})

		// While fetching earlier history (past a 35ms grace delay to avoid flicker on instant local loads),
		// show a compact breathing preview placeholder right beneath the pill.
		if fetching {
			const (
				grace = 35 * time.Millisecond
				fade  = 110 * time.Millisecond
			)
			elapsed := c.Now().Sub(v.fetchingSince)
			var appear float32
			if reduceMotion {
				if elapsed >= grace {
					appear = 1
				} else {
					c.After(grace - elapsed)
				}
			} else if elapsed < grace {
				c.After(grace - elapsed)
			} else if elapsed < grace+fade {
				appear = clamp01(float32(elapsed-grace) / float32(fade))
				c.AnimationFrame()
			} else {
				appear = 1
			}
			if appear > 0.01 {
				skel := ui.Column(c.Key("load-older-skel")).FillWidth().Gap(10).Padding(4, 0, 2, 0).Opacity(appear)
				var breath float32 = 0.58
				if !reduceMotion {
					ph := skel.Loop("load-older-skel-breath", 1200*time.Millisecond, ui.Linear)
					tri := ph * 2
					if tri > 1 {
						tri = 2 - tri
					}
					breath = 0.44 + 0.34*(tri*tri*(3-2*tri))
				}
				barCol := p.Border.Alpha(0.55 * breath)
				if p.Dark {
					barCol = p.BorderStrong.Alpha(0.52 * breath)
				}
				skel.Children(func() {
					ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
						ui.Box(c).Width(188).Height(32).Radius(13).Background(p.SurfaceRaised.Alpha(0.85*breath)).Border(1, p.BorderSubtle.Alpha(0.55*appear))
					})
					ui.Column(c).FillWidth().Gap(7).Padding(0, 0, 0, 12).Children(func() {
						ui.Box(c).Width(360).MaxWidth(480).Height(11).Radius(5.5).Background(barCol)
						ui.Box(c).Width(240).MaxWidth(320).Height(11).Radius(5.5).Background(barCol)
					})
				})
			}
		}
	})
}

func (s *desktop) applyLoadedHistory(v *sessionView, result app.History) {
	v.fetching = false
	v.fetchingSince = time.Time{}
	v.paged, v.older = true, result.HasOlder
	v.merge(result.Entries, result.HasOlder)
	v.triggerOlderHistoryReveal(result.Entries)
	v.list.ScrollTo(0, ui.Start)
}

func (s *desktop) history(id string, v *sessionView) {
	if v.fetching || len(v.history) == 0 {
		return
	}
	v.fetching = true
	v.fetchingSince = time.Time{}
	before := v.history[0].Seq
	go func() {
		var result app.History
		err := s.client.Call(s.ctx, "history", "", app.HistoryParams{ThreadID: id, Before: before}, &result)
		s.post(func() {
			if err != nil {
				v.fetching = false
				v.fetchingSince = time.Time{}
				s.pushErrorToast(err.Error())
				return
			}
			s.applyLoadedHistory(v, result)
		})
	}()
}
