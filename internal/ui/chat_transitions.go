package ui

import (
	"maps"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

type runSettlePhase uint8

const (
	settleWaitingReveal runSettlePhase = iota
	settleFolding
	settleDone
)

type runSettleState struct {
	phase       runSettlePhase
	completedAt time.Time
	revealedAt  time.Time
	foldStartAt time.Time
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
func (s *desktop) syncDisclosureAnims(c *ui.Context, v *sessionView, rows []timelineRow, reduceMotion bool) bool {
	if v == nil || len(v.disclosureAnims) == 0 {
		return false
	}
	if reduceMotion {
		clear(v.disclosureAnims)
		return false
	}
	validKeys := make(map[string]struct{}, len(v.disclosureAnims))
	register := func(key string) {
		if _, active := v.disclosureAnims[key]; active {
			validKeys[key] = struct{}{}
		}
	}
	var registerKeys func(list []timelineRow, includeWorkHeaders bool)
	registerKeys = func(list []timelineRow, includeWorkHeaders bool) {
		for idx := range list {
			if len(validKeys) == len(v.disclosureAnims) {
				break
			}
			r := &list[idx]
			if r.kind == timelineRowToolGroup {
				register(r.key + "/group")
			} else if len(r.folded) > 0 && (r.kind == timelineRowWorkHeader || r.kind == timelineRowInterruptedBar) {
				if includeWorkHeaders {
					register(r.key)
				}
				if v.expanded[r.key] {
					registerKeys(r.folded, includeWorkHeaders)
				}
			}
		}
	}
	for i := range rows {
		if len(validKeys) == len(v.disclosureAnims) {
			break
		}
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

// syncLiveEntryArrivals seeds loaded history, then tracks new entries from live
// runs. Replies and reasoning can already be complete in their first snapshot.
func (s *desktop) syncLiveEntryArrivals(v *sessionView, reduceMotion bool) {
	if v == nil || len(v.history) == 0 {
		return
	}
	if s.win != nil && v.knownEntries != nil && (v.arrivalsRevision == v.historyRevision || v.onlyStreamContentChangedSince(v.arrivalsRevision)) {
		v.arrivalsRevision = v.historyRevision
		return
	}
	v.arrivalsRevision = v.historyRevision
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
		if reduceMotion || s.bgResumeSnap || s.windowHidden || e.RunID == "" {
			continue
		}
		switch e.Kind {
		case "assistant", "reasoning", "tool", "subagent":
		case "event", "diagnostic":
			if v.olderReveal.entryIDs[e.ID] || !strings.EqualFold(strings.TrimSpace(e.Title), "ratelimit") {
				continue
			}
		default:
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
func (s *desktop) syncTurnSettleStates(c *ui.Context, t domain.Thread, v *sessionView, rows []timelineRow, reduceMotion bool) bool {
	if !reduceMotion {
		observe := func(id string) {
			if v.seenLiveRuns == nil {
				v.seenLiveRuns = make(map[string]bool, 8)
			}
			v.seenLiveRuns[id] = true
		}
		if s.indexRuns() {
			for _, id := range s.threadRunPositions[t.ID].running {
				observe(id)
			}
		} else {
			for _, r := range s.snapshot.Runs {
				if r.ThreadID == t.ID && (r.State == domain.Running || r.State == domain.Dispatching) {
					observe(r.ID)
				}
			}
		}
	}
	if len(v.seenLiveRuns) == 0 && !s.bgResumeSnap && !s.windowHidden {
		return false
	}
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
		if !v.seenLiveRuns[row.runID] && !s.bgResumeSnap && !s.windowHidden {
			continue
		}
		if s.runStateFor(row.runID) != domain.Completed {
			continue
		}
		if reduceMotion || s.bgResumeSnap || s.windowHidden || !v.seenLiveRuns[row.runID] || v.expanded[row.key] {
			if st := v.turnSettle[row.runID]; st != nil {
				st.phase = settleDone
				st.progress = 1
				st.liveItems = nil
			} else if s.bgResumeSnap || s.windowHidden {
				if v.turnSettle == nil {
					v.turnSettle = make(map[string]*runSettleState, 8)
				}
				v.turnSettle[row.runID] = &runSettleState{
					phase:    settleDone,
					progress: 1,
				}
			}
			v.clearLiveSegmentDisclosures(row.runID)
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
			if wait := maxWaitReveal - now.Sub(st.completedAt); stillRevealing && wait > 0 {
				anyActive = true
				c.After(min(wait, 50*time.Millisecond))
				continue
			}
			if st.revealedAt.IsZero() {
				st.revealedAt = now
			}
			if wait := settleBreath - now.Sub(st.revealedAt); wait > 0 {
				anyActive = true
				c.After(wait)
				continue
			}
			st.phase = settleFolding
			st.foldStartAt = now
			st.progress = 0
			anyActive = true
			c.AnimationFrame()
		case settleFolding:
			el := now.Sub(st.foldStartAt)
			if el >= foldDur {
				st.progress = 1
				st.phase = settleDone
				st.liveItems = nil
				v.clearLiveSegmentDisclosures(row.runID)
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
func (s *desktop) syncTurnChangesReveal(c *ui.Context, v *sessionView, rows []timelineRow, reduceMotion bool) bool {
	if len(v.seenLiveRuns) == 0 {
		return false
	}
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
			if wait := maxWaitReveal - now.Sub(st.completedAt); stillRevealing && wait > 0 {
				anyActive = true
				c.After(min(wait, 50*time.Millisecond))
				continue
			}
			if st.revealedAt.IsZero() {
				st.revealedAt = now
			}
			if wait := changesBreathDelay - now.Sub(st.revealedAt); wait > 0 {
				anyActive = true
				c.After(wait)
				continue
			}
			st.phase = changesRevealing
			st.startedAt = now
			st.progress = 0
			anyActive = true
			c.AnimationFrame()
		case changesRevealing:
			el := now.Sub(st.startedAt)
			if el >= changesRevealDur {
				st.progress = 1
				st.phase = changesDone
				continue
			}
			if st.naturalH <= 0 {
				// A card outside the viewport still settles by the same deadline.
				st.progress = 0
				anyActive = true
				c.AnimationFrame()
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
	timelineListDisclosureAnim
)

type timelineListRow struct {
	kind          timelineListRowKind
	key           string
	animKey       string
	model         *timelineRow
	editFile      *fileEditStat
	items         []timelineRow
	settle        *runSettleState
	disclosure    *disclosureAnim
	settleOpacity float32
	reveal        *detailReveal
	gap           float32
	folded        bool
	inSegment     bool
	leadingGap    bool
	toolIndex     int
}

// Nested expanded groups share progress with their visible descendants. The
// list structure stays valid while the animation clock advances.
type detailReveal struct {
	anim   *disclosureAnim
	parent *detailReveal
}

func (r *detailReveal) opacity() float32 {
	alpha := float32(1)
	for ; r != nil; r = r.parent {
		alpha = min(alpha, r.anim.progress)
	}
	return alpha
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
	return isActiveRunState(s.runStateFor(runID))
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
func (s *desktop) syncLiveTraceGrace(c *ui.Context, v *sessionView, rows []timelineRow, reduceMotion bool) {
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

func hasActiveTurnSettle(v *sessionView, rows []timelineRow) bool {
	if v == nil {
		return false
	}
	if len(v.liveSegGraceActive) > 0 || len(v.liveReasonGraceActive) > 0 {
		return true
	}
	if len(v.entryRevealing) > 0 && slices.ContainsFunc(rows, func(row timelineRow) bool { return row.afterReasoning }) {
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

// Keep adjacent trace items together for their local transitions. Bound each
// virtual row so a long active turn cannot build and measure its whole trace
// when the viewport intersects just one part of it.
const liveTraceItemsPerRow = 4

// Consecutive reasoning shares a heading within each virtual row.
const reasoningEntriesPerBlock = 8

func (s *desktop) appendBundledLiveItems(listRows []timelineListRow, items []timelineRow, v *sessionView, firstGap float32, runID string) []timelineListRow {
	for i := 0; i < len(items); {
		row := &items[i]
		gap := firstGap
		if i > 0 {
			gap = timelineRowGap(&items[i-1], row)
		}
		if !isLiveTraceBundleRow(row) {
			listRows = s.appendTimelineListRows(listRows, row, v.expanded, nil, gap, false, false, nil)
			i++
			continue
		}
		// Expanded tool sections get their own virtual rows beneath the header.
		var group []timelineRow
		groupGap := gap
		leadingGap := false
		flushGroup := func() {
			if len(group) == 0 {
				return
			}
			listRows = append(listRows, timelineListRow{
				kind:       timelineListLiveTrace,
				key:        "live-trace/" + group[0].key,
				items:      group,
				gap:        groupGap,
				leadingGap: leadingGap,
			})
			group = nil
			groupGap = 4
			leadingGap = false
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
			if len(group) == liveTraceItemsPerRow {
				flushGroup()
				groupGap = 0
				leadingGap = true
			}
			group = append(group, cur)
			if cur.kind == timelineRowWorkHeader && len(cur.folded) > 0 &&
				(v.disclosureAnims[cur.key] != nil || v.expanded[cur.key]) {
				flushGroup()
				listRows = s.appendTimelineDetails(listRows, &items[j], v.expanded, v.disclosureAnims, false, nil)
			}
			j++
		}
		flushGroup()
		i = j
	}
	return listRows
}

func (s *desktop) timelineListRows(threadID string, v *sessionView) []timelineListRow {
	return s.buildTimelineListRows(v, s.cachedTimelineRows(threadID, v))
}

func (s *desktop) buildTimelineListRows(v *sessionView, rows []timelineRow) []timelineListRow {
	settleActive := hasActiveTurnSettle(v, rows)
	cache := &v.timelineCache
	sameDisclosures := !settleActive && maps.Equal(cache.expanded, v.expanded) && maps.Equal(cache.disclosures, v.disclosureAnims)
	if cache.listRows != nil && sameDisclosures {
		return cache.listRows
	}

	// Hand each visible detail to the same virtual list, so opening a long
	// tool group does not turn it into a single oversized row.
	start := 0
	listRows := cache.settledListPrefix
	cache.settledListPrefix = nil
	if len(listRows) > 0 && sameDisclosures {
		start = cache.firstLiveRow
	} else {
		listRows = make([]timelineListRow, 0, len(rows))
	}
	cache.firstLiveListRow = 0
	for i := start; i < len(rows); {
		if i == cache.firstLiveRow {
			cache.firstLiveListRow = len(listRows)
		}
		row := &rows[i]
		var prev *timelineRow
		if i > 0 {
			prev = &rows[i-1]
		}
		gap := timelineRowGap(prev, row)

		if s.isRunActiveState(row.runID) && isLiveTraceBundleRow(row) {
			runID := row.runID
			j := i
			for j < len(rows) && rows[j].runID == runID && isLiveTraceBundleRow(&rows[j]) {
				j++
			}
			listRows = s.appendBundledLiveItems(listRows, rows[i:j], v, gap, runID)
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
					listRows = s.appendBundledLiveItems(listRows, st.liveItems, v, 10, row.runID)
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
					first := len(listRows)
					listRows = s.appendBundledLiveItems(listRows, st.liveItems, v, 10, row.runID)
					for j := first; j < len(listRows); j++ {
						listRows[j].settle = st
						listRows[j].gap *= 1 - st.progress
					}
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
		listRows = s.appendTimelineListRows(listRows, row, v.expanded, v.disclosureAnims, gap, false, false, nil)
		i++
	}
	if !settleActive {
		cache.expanded = maps.Clone(v.expanded)
		cache.disclosures = maps.Clone(v.disclosureAnims)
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

func (s *desktop) multiFileStepEdits(row *timelineRow) []fileEditStat {
	if row.kind == timelineRowToolStep && len(row.tools) == 1 {
		return s.classifyToolEntry(row.tools[0]).multiFileEdits()
	}
	return nil
}

func (s *desktop) appendTimelineListRows(rows []timelineListRow, row *timelineRow, expanded map[string]bool, discAnims map[string]*disclosureAnim, gap float32, folded, inSegment bool, reveal *detailReveal) []timelineListRow {
	item := timelineListRow{kind: timelineListContent, key: row.key, model: row, gap: gap, folded: folded, inSegment: inSegment, reveal: reveal}
	if files := s.multiFileStepEdits(row); len(files) > 0 {
		// Give each file its own virtual row while the trace statistics still
		// refer to the one original tool call.
		for i := range files {
			item.key = row.key + "/file/" + normalizeEditFileKey(files[i].Path)
			item.editFile = &files[i]
			rows = append(rows, item)
			item.gap = 2
		}
		return rows
	}
	rows = append(rows, item)
	if row.kind != timelineRowToolGroup && len(row.folded) == 0 {
		return rows
	}
	return s.appendTimelineDetails(rows, row, expanded, discAnims, inSegment, reveal)
}

func (s *desktop) appendTimelineDetails(rows []timelineListRow, row *timelineRow, expanded map[string]bool, discAnims map[string]*disclosureAnim, inSegment bool, reveal *detailReveal) []timelineListRow {
	group := row.kind == timelineRowToolGroup
	segment := row.kind == timelineRowWorkHeader && row.isSegment
	key := row.key
	gap := float32(8)
	if group {
		key += "/group"
		gap = 0
	} else if segment {
		gap = 2
		inSegment = true
	}
	anim := discAnims[key]
	if anim == nil && !expanded[key] {
		return rows
	}
	// Large disclosures stay in the virtual list throughout their animation.
	// Keep their row heights so the list can stop building at the viewport.
	if anim != nil && s.timelineDetailCount(row, expanded, 12) <= 12 {
		return append(rows, timelineListRow{
			kind:       timelineListDisclosureAnim,
			key:        "disc-anim/" + key,
			animKey:    key,
			model:      row,
			disclosure: anim,
			gap:        gap,
			reveal:     reveal,
			inSegment:  inSegment,
		})
	}
	if anim != nil {
		reveal = &detailReveal{anim: anim, parent: reveal}
	}
	if group {
		for i, tool := range row.tools {
			rows = append(rows, timelineListRow{kind: timelineListTool, key: row.key + "/tool/" + tool.ID, model: row, toolIndex: i, inSegment: inSegment, reveal: reveal})
		}
	} else {
		for j := range row.folded {
			childGap := foldedRowGap(row.folded, j)
			if segment {
				childGap = 2
			}
			rows = s.appendTimelineListRows(rows, &row.folded[j], expanded, discAnims, childGap, true, inSegment, reveal)
		}
	}
	return rows
}

func (s *desktop) timelineDetailCount(row *timelineRow, expanded map[string]bool, limit int) int {
	if row.kind == timelineRowToolGroup {
		return len(row.tools)
	}
	count := len(row.folded)
	for j := range row.folded {
		if count > limit {
			break
		}
		child := &row.folded[j]
		count += max(0, len(s.multiFileStepEdits(child))-1)
		if child.kind == timelineRowEntry && child.entry.Kind == "reasoning" {
			count += max(0, len(child.tools)-1)
		}
		key := child.key
		if child.kind == timelineRowToolGroup {
			key += "/group"
		}
		if expanded[key] {
			count += s.timelineDetailCount(child, expanded, limit-count)
		}
	}
	return count
}

func (s *desktop) renderTimelineListRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineListRow) {
	if row.settle != nil {
		s.renderFoldingProcessRow(c, p, t, v, row)
		return
	}
	if alpha := row.reveal.opacity(); alpha < 1 {
		row.reveal = nil
		ui.Column(c.Key(row.key+"/detail-reveal")).FillWidth().Opacity(alpha).Translate(0, -(1-alpha)*6).
			Children(func() { s.renderTimelineListRow(c, p, t, v, row) })
		return
	}
	if row.kind == timelineListDisclosureAnim {
		s.renderDisclosureAnimRow(c, p, t, v, row)
		return
	}
	if row.inSegment {
		ui.Box(c).FillWidth().Padding(0, 0, 0, 10).Children(func() {
			ui.Column(c).FillWidth().Padding(0, 0, 0, 15).Children(func() {
				inner := row
				inner.inSegment = false
				s.renderTimelineListRow(c, p, t, v, inner)
			})
		})
		return
	}
	if row.kind == timelineListTool {
		s.toolGroupEntry(c, p, v, row.model, row.toolIndex)
		return
	}
	if row.kind == timelineListLiveTrace {
		s.renderLiveTraceGroup(c, p, t, v, row)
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
		if row.editFile != nil {
			e := model.tools[0]
			s.v1FileEditStep(c, p, v, e, s.classifyToolEntry(e), *row.editFile, false)
		} else {
			s.v1StepRow(c, p, v, model)
		}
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

func (s *desktop) renderLiveTraceGroup(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineListRow) {
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	collapseTr := traceCollapseTransition(p, reduceMotion)
	ui.Column(c.Key(row.key)).FillWidth().Children(func() {
		for i := range row.items {
			item := &row.items[i]
			if i > 0 || row.leadingGap {
				gap := ui.Box(c.Key(item.key + "/trace-gap")).Height(6).Transition(collapseTr)
				switch {
				case item.kind == timelineRowWorkHeader:
					if _, ak := s.liveSegmentAppearProgress(c, v, *item, reduceMotion); ak < 0.999 {
						gap.Height(6 * ak)
					}
				case item.kind == timelineRowEntry && item.entry.Kind == "reasoning":
					entries := reasoningRowEntries(*item)
					live := isReasoningEntryLive(reasoningRowTail(*item), v.history, s.isRunActiveState(item.runID))
					if _, ak, _ := s.liveReasoningAppearProgress(c, v, entries, live, reduceMotion); ak < 0.999 {
						gap.Height(6 * ak)
					}
				}
			}
			s.renderTimelineListRow(c, p, t, v, timelineListRow{
				kind:  timelineListContent,
				key:   item.key,
				model: item,
			})
		}
	})
}

// Collapse each visible virtual row in place while the completed turn folds.
func (s *desktop) renderFoldingProcessRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineListRow) {
	k := clamp01(row.settle.progress)
	row.settle = nil
	outer := ui.Box(c.Key("fold-proc-clip-" + row.key)).FillWidth()
	natural := ui.Local(outer, "height", func() float32 { return 0 })
	if *natural > 0 {
		outer.ClipY().Height(*natural * (1 - k))
		if k >= 0.8 {
			return
		}
	} else if k >= 0.8 {
		outer.ClipY().Height(0)
		return
	}
	outer.Children(func() {
		inner := ui.Column(c.Key("fold-proc-inner-"+row.key)).FillWidth().Shrink(0).
			Opacity(clamp01(1-k*1.25)).Translate(0, -k*10)
		inner.Children(func() {
			s.renderTimelineListRow(c, p, t, v, row)
		})
		if h := inner.LayoutBounds().H; h > 0 {
			*natural = h
		}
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
				ui.Box(c).FillWidth().Padding(0, 0, 0, 10).Children(func() {
					ui.Column(c).FillWidth().Padding(1, 0, 1, 15).Gap(2).Children(func() {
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
				})
			}
			if model.kind == timelineRowToolGroup {
				if row.inSegment {
					ui.Box(c).FillWidth().Padding(0, 0, 0, 11.25).Children(func() {
						ui.Column(c).FillWidth().Padding(1, 0, 1, 15.5).Children(func() {
							renderToolGroupChildren(model, 40)
						})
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

func (v *sessionView) clearLiveSegmentDisclosures(runID string) {
	if v == nil || runID == "" {
		return
	}
	prefix := workSegmentKeyPrefix(runID)
	for k := range v.expanded {
		if strings.HasPrefix(k, prefix) {
			delete(v.expanded, k)
		}
	}
	for k := range v.disclosureAnims {
		if strings.HasPrefix(k, prefix) {
			delete(v.disclosureAnims, k)
		}
	}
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
					paintSpinningIcon(c, "load-older-spin-"+t.ID, kubai.LoaderCircle(), 12.5, 12.5, p.Accent, 850*time.Millisecond, reduceMotion)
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
				breath := wsBreathAlpha(c, reduceMotion, 0)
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
