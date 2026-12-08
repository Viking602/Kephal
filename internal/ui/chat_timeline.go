package ui

import (
	"fmt"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

type timelineRowKind int

const (
	timelineRowEntry timelineRowKind = iota
	timelineRowToolGroup
	timelineRowToolStep
	timelineRowSubagentGroup
	timelineRowHookGroup
	timelineRowLiveTurnHeader
	timelineRowWorkHeader
	timelineRowLiveStatus
	timelineRowNowLine
	timelineRowInterruptedBar
	timelineRowChanges
)

type timelineRow struct {
	kind           timelineRowKind
	key            string
	runID          string
	entry          domain.Entry
	tools          []domain.Entry
	hooks          []domain.Entry
	folded         []timelineRow
	warnings       []string
	isLive         bool
	isSegment      bool
	isStreaming    bool
	afterReasoning bool
	afterToolSeg   bool
	tailAfter      string
	showContinue   bool
	forceHeader    bool
	startedAt      time.Time
	duration       time.Duration
	toolSummary    *toolGroupSummary
	turnChanges    *domain.TurnChanges
	changeTree     []*changeTreeNode
	parallelTotal  int
	parallelIndex  int
	traceStats     turnTraceStats
	usage          *domain.UsageMetrics

	showTurnSubagents bool
}

type timelineCache struct {
	threadID, worktree            string
	historyRevision, runsRevision uint64
	history                       []domain.Entry
	runs                          []domain.Run
	rows                          []timelineRow
	firstLiveRow                  int
	tailRun                       string
	tailHistoryStart              int
	tailRevision                  uint64
	firstLiveListRow              int
	settledListPrefix             []timelineListRow
	expanded                      map[string]bool
	disclosures                   map[string]*disclosureAnim
	listRows                      []timelineListRow
	wake                          timelineWake
	resumeFrame                   time.Time
	viewport                      timelineViewport
	hookInspector                 turnHookInspector
}

type timelineViewport struct {
	size      ui.Size
	suspended bool
	anchor    string
	offset    float32
}

// timelineWake requests the next structural update only while a disclosure,
// settle, or live-trace grace period is pending.
type timelineWake struct {
	frame, structure bool
	delay            time.Duration
}

func (w *timelineWake) after(delay time.Duration) {
	if delay > 0 && (w.delay == 0 || delay < w.delay) {
		w.delay = delay
	}
}

type chatTimelineItem struct {
	key  string
	data *ui.Signal[timelineListRow]
}

// The timeline model patches active reasoning and tool entries in place.
// A mounted row needs its own snapshot to detect those changes.
func snapshotTimelineRow(row timelineRow) timelineRow {
	row.tools = slices.Clone(row.tools)
	row.folded = snapshotTimelineRows(row.folded)
	return row
}

func snapshotTimelineRows(rows []timelineRow) []timelineRow {
	cloned := slices.Clone(rows)
	for i := range cloned {
		cloned[i] = snapshotTimelineRow(cloned[i])
	}
	return cloned
}

func (s *desktop) timeline(
	thread func() domain.Thread,
	v *sessionView,
	queued func() []domain.Run,
	approvals func() []domain.Approval,
	asyncAsks func() []domain.Entry,
	bottomInset func() float32,
) {
	c := ui.Current()
	rx, vrx := s.rxInit(), v.rxInit()
	id := ui.Untrack(thread).ID
	items := ui.NewSignalFunc([]chatTimelineItem(nil), slices.Equal)
	markersSig := ui.NewSignalFunc([]chatNavMarker(nil), slices.Equal)
	var latestNavRows []timelineListRow
	byKey := make(map[string]chatTimelineItem)
	mounted := make(map[string]ui.Element)
	suspended := func() bool {
		win := c.Size().Get()
		return rx.windowHidden.Get() || win.Height <= 1 || win.Width <= 1
	}
	topPad := func() float32 {
		_ = rx.runsRev.Get()
		_, running := s.active(id)
		if thread().TaskID == "" && s.hasVisiblePlanPulldown(v, running) {
			return 30
		}
		return 16
	}
	list := ui.List(items, func(item chatTimelineItem) string { return item.key }, func(item chatTimelineItem, slot ui.ListRow) {
		mounted[item.key] = slot.Element()
		ui.OnCleanup(func() { delete(mounted, item.key) })
		chatLane(func() { s.chatTimelineRow(thread, v, item, slot.Index, queued) })
	}).FollowEnd().Style(
		style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Height(style.Fill),
		style.PaddingX(22), style.PaddingTop(topPad), style.PaddingBottom(bottomInset),
		style.Dynamic(func() style.Attr {
			if suspended() {
				// A minimized window can report a tiny surface. Keep the list's
				// measured row heights and anchor until its viewport is usable.
				size := v.timelineCache.viewport.size
				return style.Of(style.MinWidth(size.Width), style.MinHeight(size.Height))
			}
			return style.Attr{}
		}),
	)
	v.trackTimelineScroll(list.Key("timeline").Label(s.trSig("Conversation")))
	listSize := list.Size()
	clearResume := func(now time.Time) {
		// Virtual rows first mounted by this layout must also see the snap.
		v.timelineCache.resumeFrame = now
		v.snapStreamOnEnter = false
		s.bgResumeSnap = false
		if v.listPinnedEnd {
			list.ScrollToEnd()
		}
	}
	resume := ui.OnFrame(func(frame ui.Frame) bool {
		clearResume(frame.Now)
		return false
	})
	resume.Stop()
	type resumeState struct{ suspended, focused, laidOut bool }
	ui.Watch(func() resumeState {
		return resumeState{suspended(), rx.windowFocused.Get(), listSize.Get().Height > 1}
	}, func(state, prev resumeState) {
		if state.suspended {
			resume.Stop()
			return
		}
		if !state.laidOut || (!v.snapStreamOnEnter && !s.bgResumeSnap) {
			return
		}
		if !prev.laidOut {
			clearResume(c.Now())
		} else {
			resume.Start()
		}
	})
	snapScroll := func() bool {
		_ = rx.stageAnimActive.Get()
		return s.reduceMotion() || suspended() || s.bottomDrawerInFlight
	}
	ui.Watch(snapScroll, func(snap, _ bool) {
		if snap {
			list.FollowAnimation(ui.Animation{Duration: time.Nanosecond})
		} else {
			list.FollowAnimation(ui.Animation{Spring: ui.SpringOptions{Duration: 220 * time.Millisecond}})
		}
	})
	type viewportState struct {
		y, maxY   float32
		size      ui.Size
		suspended bool
	}
	ui.Watch(func() viewportState {
		return viewportState{
			y: v.timelineScroll.Y(), maxY: v.timelineScroll.MaxY(), size: listSize.Get(), suspended: suspended(),
		}
	}, func(state, _ viewportState) {
		viewport := &v.timelineCache.viewport
		if state.suspended {
			if !viewport.suspended && !v.listPinnedEnd {
				list.HoldPlace()
			}
			viewport.suspended = true
			return
		}
		if viewport.suspended {
			viewport.suspended = false
			if v.listPinnedEnd {
				list.ScrollToEnd()
			} else {
				list.HoldPlace()
				rows := items.Peek()
				if index := slices.IndexFunc(rows, func(item chatTimelineItem) bool { return item.key == viewport.anchor }); index >= 0 {
					// Restore a viewport starting at the saved offset in its
					// first row. Pixel totals before that row may be estimates.
					height := max(0, viewport.size.Height-topPad()-bottomInset())
					list.Reveal(index, viewport.offset, height)
				}
			}
			return
		}
		if state.size.Height <= 1 || state.size.Width <= 1 {
			return
		}
		if v.listLastH > 1 && v.listPinnedEnd && absF32(state.size.Height-v.listLastH) > 1 {
			list.ScrollToEnd()
		}
		v.listLastH = state.size.Height
		viewport.size = state.size
		if !s.bottomDrawerInFlight {
			v.listPinnedEnd = state.maxY-state.y <= 0.5
			rows := items.Peek()
			if first, _ := list.Visible(); first >= 0 && first < len(rows) {
				key := rows[first].key
				if row, ok := mounted[key]; ok {
					viewport.anchor = key
					viewport.offset = max(0, list.LayoutBounds().Y+topPad()-row.LayoutBounds().Y)
				}
			}
		}
	})
	ui.Watch(func() style.Edges {
		top := topPad()
		bottom := max(float32(8), bottomInset()-16)
		if h := listSize.Get().Height; h > 0 {
			bottom = min(bottom, max(float32(8), h-top-64))
		}
		return style.Pad(top, 2, bottom, 0)
	}, func(insets, _ style.Edges) { list.ScrollbarInsets(insets) })

	updateItems := func(rows []timelineListRow, older, hasQueue bool) {
		next := make([]chatTimelineItem, 0, len(rows)+2)
		flatRows := make([]timelineListRow, 0, len(rows)+2)
		seen := make(map[string]struct{}, len(rows)+2)
		appendRow := func(row timelineListRow) {
			item, exists := byKey[row.key]
			if row.model != nil && row.model.kind == timelineRowChanges {
				row.changeReveal = v.turnChangesReveal[row.model.key]
			}
			if !exists || !reflect.DeepEqual(item.data.Peek(), row) {
				if row.model != nil {
					snapshot := snapshotTimelineRow(*row.model)
					row.model = &snapshot
				}
				row.items = snapshotTimelineRows(row.items)
				if exists {
					item.data.Set(row)
				} else {
					item = chatTimelineItem{row.key, ui.NewSignalFunc(row, nil)}
					byKey[row.key] = item
				}
			}
			next = append(next, item)
			flatRows = append(flatRows, row)
			seen[row.key] = struct{}{}
		}
		if older {
			appendRow(timelineListRow{kind: timelineListOlder, key: "load-older-" + id})
		}
		for i, row := range rows {
			if i == 0 && older {
				row.gap = 16
			}
			appendRow(row)
		}
		if hasQueue {
			gap := float32(0)
			if len(next) > 0 {
				gap = 16
			}
			appendRow(timelineListRow{kind: timelineListQueued, key: "queue-stack-" + id, gap: gap})
		}
		for key := range byKey {
			if _, keep := seen[key]; !keep {
				delete(byKey, key)
			}
		}
		v.timelineCount = len(next)
		latestNavRows = flatRows
		items.Set(next)
		var apList []domain.Approval
		var askList []domain.Entry
		if approvals != nil {
			apList = ui.Untrack(approvals)
		}
		if asyncAsks != nil {
			askList = ui.Untrack(asyncAsks)
		}
		markersSig.Set(extractChatNavMarkers(s, latestNavRows, apList, askList))
	}
	// Keep markers reactive to live approvals, async questions, and language changes.
	type navMarkerDeps struct {
		lang      string
		approvals []domain.Approval
		asyncAsks []domain.Entry
	}
	ui.WatchFunc(func() navMarkerDeps {
		deps := navMarkerDeps{lang: rx.language.Get()}
		if approvals != nil {
			deps.approvals = approvals()
		}
		if asyncAsks != nil {
			deps.asyncAsks = asyncAsks()
		}
		return deps
	}, func(deps, _ navMarkerDeps) {
		markersSig.Set(extractChatNavMarkers(s, latestNavRows, deps.approvals, deps.asyncAsks))
	}, func(a, b navMarkerDeps) bool {
		return a.lang == b.lang && slices.Equal(a.approvals, b.approvals) && slices.EqualFunc(a.asyncAsks, b.asyncAsks, sameTimelineEntry)
	})
	initialized := false

	// Structural updates run on model changes or a pending animation deadline.
	// Per-entry Markdown owns its own text and completion signals.
	pulse := ui.NewSignal[uint64](0)
	tick := func() { pulse.Set(pulse.Peek() + 1) }
	frames := ui.OnFrame(func(ui.Frame) bool {
		tick()
		return true
	})
	frames.Stop()
	var cancel func()
	ui.OnCleanup(func() {
		if cancel != nil {
			cancel()
		}
	})
	type timelineInput struct {
		history, runs, tick uint64
		worktree            string
		reduce, snap, older bool
		open                []string
		queued              []domain.Run
	}
	ui.WatchFunc(func() timelineInput {
		keys := vrx.expanded.Keys()
		slices.Sort(keys)
		return timelineInput{
			history: vrx.historyRev.Get(), runs: rx.runsRev.Get(), tick: pulse.Get(), worktree: thread().Worktree,
			reduce: s.reduceMotion() || s.themeWaveActive(), snap: rx.windowHidden.Get() || s.snapTimelineStream(v, c.Now()),
			older: vrx.older.Get(), open: keys, queued: queued(),
		}
	}, func(input, prev timelineInput) {
		stable := input.runs == prev.runs && input.older == prev.older && input.reduce == prev.reduce &&
			input.snap == prev.snap && input.worktree == prev.worktree && slices.Equal(input.open, prev.open) &&
			slices.EqualFunc(input.queued, prev.queued, sameTimelineRun)
		if stable && input.history != prev.history && input.tick == prev.tick && s.updateStreamingAssistantRows(v, prev.history) {
			return
		}
		if cancel != nil {
			cancel()
			cancel = nil
		}
		t := ui.Untrack(thread)
		reduceMotion := input.reduce || input.snap
		s.syncQueuePromotions(v, input.queued, reduceMotion)
		s.syncLiveEntryArrivals(v, reduceMotion)
		model := s.cachedTimelineRows(id, v)
		cache := &v.timelineCache
		cache.wake = timelineWake{}
		s.syncOlderHistoryReveal(v, reduceMotion)
		s.syncTurnSettleStates(t, v, model, reduceMotion)
		s.syncTurnChangesReveal(v, model, reduceMotion)
		s.syncLiveTraceGrace(v, model[cache.firstLiveRow:], reduceMotion)
		if s.syncDisclosureAnims(v, model, reduceMotion, input.tick != prev.tick) || !slices.Equal(input.open, prev.open) {
			list.HoldPlace()
		}

		if !initialized || !stable || input.history != prev.history || cache.wake.structure {
			initialized = true
			updateItems(s.buildTimelineListRows(v, model), input.older, len(input.queued) > 0)
		}
		if cache.wake.frame {
			frames.Start()
		} else {
			frames.Stop()
			if cache.wake.delay > 0 {
				cancel = c.After(cache.wake.delay, tick)
			}
		}
	}, func(a, b timelineInput) bool { return reflect.DeepEqual(a, b) })

	s.chatTimelineNavigator(id, v, list, markersSig, listSize, topPad, bottomInset)
}

func (s *desktop) snapTimelineStream(v *sessionView, now time.Time) bool {
	return s.bgResumeSnap || v.snapStreamOnEnter || v.timelineCache.resumeFrame == now
}

func (s *desktop) chatTimelineRow(thread func() domain.Thread, v *sessionView, item chatTimelineItem, index func() int, queued func() []domain.Run) {
	ui.Box().Style(style.Height(func() float32 {
		row := item.data.Get()
		gap := row.gap
		if row.disclosure != nil {
			gap *= row.disclosure.revealProgress()
		}
		if row.settle != nil {
			gap *= 1 - row.settle.foldingProgress()
		}
		if change := row.changeReveal; change != nil && change.revealPhase() == changesRevealing {
			gap *= clamp01(change.revealProgress())
		}
		return gap
	}))
	initial := item.data.Peek()
	wrap := ui.Column().Style(style.Width(style.Fill), style.MinWidth(0))
	if !isNavSelfHighlightedRow(initial) {
		s.attachNavRowHighlight(v, wrap, initial.key)
	}
	if anim := v.olderRowReveal(initial, ui.Untrack(index), s.reduceMotionPeek()); anim != nil {
		wrap.Style(ui.LiveOpacity(anim), ui.LivePose(func() style.Transform {
			return style.Transform{Y: -(1 - anim.Get()) * 16}
		}))
	}
	wrap.Children(func() {
		ui.Show(func() bool {
			row := item.data.Get()
			return row.kind == timelineListContent && row.model != nil && row.model.kind == timelineRowEntry && row.model.entry.Kind == "assistant" && !row.folded
		}, func() {
			s.assistantEntry(thread, v, func() timelineRow { return *item.data.Get().model })
		}, func() {
			switch initial.kind {
			case timelineListOlder:
				s.loadEarlierMessagesRow(ui.Untrack(thread), v)
			case timelineListQueued:
				s.queuedStack(thread, v, queued)
			case timelineListLiveTrace:
				ui.Show(func() bool { return item.data.Get().settle == nil }, func() {
					s.renderLiveTraceGroupReactive(thread, v, item.data)
				}, func() {
					ui.Dynamic(func() {
						_ = s.rxInit().language.Get()
						s.renderTimelineListRow(s.pal(), thread(), v, item.data.Get())
					})
				})
			default:
				if initial.kind == timelineListContent && initial.model != nil && !initial.folded && initial.reveal == nil && !initial.inSegment {
					if initial.model.kind == timelineRowEntry && initial.model.entry.Kind == "reasoning" {
						ui.Show(func() bool {
							r := item.data.Get()
							return r.settle == nil && r.reveal == nil && !r.folded && !r.inSegment && r.model != nil
						}, func() {
							s.reasoningBlockReactive(thread, v, func() timelineRow { return *item.data.Get().model }, true)
						}, func() {
							ui.Dynamic(func() {
								_ = s.rxInit().language.Get()
								s.renderTimelineListRow(s.pal(), thread(), v, item.data.Get())
							})
						})
						return
					}
					if initial.model.kind == timelineRowWorkHeader && initial.model.isLive {
						ui.Show(func() bool {
							r := item.data.Get()
							return r.settle == nil && r.reveal == nil && !r.inSegment && r.model != nil && r.model.isLive
						}, func() {
							s.v1LiveWorkBarReactive(thread, v, func() timelineRow { return *item.data.Get().model })
						}, func() {
							ui.Dynamic(func() {
								_ = s.rxInit().language.Get()
								row := item.data.Get()
								if row.model != nil && v != nil {
									_ = v.isExpanded(row.model.key)
								}
								s.renderTimelineListRow(s.pal(), thread(), v, row)
							})
						})
						return
					}
				}
				rx := s.rxInit()
				state := ui.NewMemo(func() domain.State {
					_ = rx.runsRev.Get()
					if model := item.data.Get().model; model != nil {
						return s.runStateFor(model.runID)
					}
					return ""
				})
				ui.Dynamic(func() {
					_ = rx.language.Get()
					_ = state.Get()
					row := item.data.Get()
					if model := row.model; model != nil {
						switch model.kind {
						case timelineRowToolGroup:
							_ = v.isExpanded(model.key + "/group")
						case timelineRowWorkHeader, timelineRowInterruptedBar:
							_ = v.isExpanded(model.key)
						}
					}
					s.renderTimelineListRow(s.pal(), thread(), v, row)
				})
			}
		})
	})
}

// updateStreamingAssistantRows advances the cached model without notifying the
// virtual list when the only changed data already reached its Markdown readers.
func (s *desktop) updateStreamingAssistantRows(v *sessionView, previous uint64) bool {
	cache := &v.timelineCache
	if cache.rows == nil || cache.historyRevision != previous || !v.onlyStreamContentChangedSince(previous) || len(v.streamPositions) == 0 {
		return false
	}
	for _, pos := range v.streamPositions {
		e := v.history[pos]
		if e.Kind == "assistant" {
			continue
		}
		if e.Kind == "reasoning" && v.rx != nil && v.rx.entryText[e.ID] != nil &&
			strings.TrimSpace(e.Text) != "" && isReasoningEntryLive(e, v.history, true) {
			continue
		}
		return false
	}
	if !s.patchStreamingRows(v) {
		return false
	}
	cache.historyRevision = v.historyRevision
	v.streamPositions = v.streamPositions[:0]
	return true
}

func (s *desktop) retainTimelineCache(v *sessionView) {
	views := s.recentTimelineViews
	if len(views) > 0 && views[len(views)-1] == v {
		return
	}
	if i := slices.Index(views, v); i >= 0 {
		views = slices.Delete(views, i, i+1)
	}
	const keep = 4
	if len(views) == keep {
		views[0].timelineCache = timelineCache{}
		views = slices.Delete(views, 0, 1)
	}
	s.recentTimelineViews = append(views, v)
}

// Other threads contribute only their most recent and active runs to snapshots.
// Preserve a cached timeline's settled history when that window becomes smaller.
func (cache *timelineCache) matchesRuns(threadID string, runs []domain.Run) bool {
	old := cache.runs
	for _, run := range runs {
		if run.ThreadID != threadID {
			continue
		}
		for len(old) > 0 && old[0].ID != run.ID {
			if isActiveRunState(old[0].State) || old[0].State == domain.Queued {
				return false
			}
			old = old[1:]
		}
		if len(old) == 0 || !sameTimelineRun(old[0], run) {
			return false
		}
		old = old[1:]
	}
	for _, run := range old {
		if isActiveRunState(run.State) || run.State == domain.Queued {
			return false
		}
	}
	return true
}

func (s *desktop) cachedTimelineRows(threadID string, v *sessionView) []timelineRow {
	s.retainTimelineCache(v)
	cache := &v.timelineCache
	thread, _ := s.thread(threadID)
	sameSession := cache.threadID == threadID && cache.worktree == thread.Worktree
	if s.win != nil {
		if sameSession && (cache.runsRevision == s.runsRevision || cache.matchesRuns(threadID, s.snapshot.Runs)) {
			cache.runsRevision = s.runsRevision
			if cache.historyRevision == v.historyRevision {
				return cache.rows
			}
			if v.onlyStreamContentChangedSince(cache.historyRevision) && s.patchStreamingRows(v) {
				cache.historyRevision = v.historyRevision
				v.streamPositions = v.streamPositions[:0]
				return cache.rows
			}
			if cache.tailRun != "" && cache.tailRevision == v.historyRevision {
				// Only the contiguous active turn changed. Earlier completed turns
				// retain their disclosure models, summaries and parsed file trees.
				tail := s.buildTimelineRows(threadID, v.history[cache.tailHistoryStart:])
				// Flat list entries point into rows. Reuse them only while the
				// backing array containing their settled models stays in place.
				if cache.firstLiveRow+len(tail) > cap(cache.rows) {
					cache.settledListPrefix = nil
				} else if cache.listRows != nil {
					cache.settledListPrefix = cache.listRows[:cache.firstLiveListRow]
					clear(cache.listRows[cache.firstLiveListRow:])
				}
				clear(cache.rows[cache.firstLiveRow:])
				cache.rows = append(cache.rows[:cache.firstLiveRow], tail...)
				cache.listRows = nil
				cache.historyRevision = v.historyRevision
				v.streamPositions = v.streamPositions[:0]
				return cache.rows
			}
		}
		clear(cache.runs)
		cache.runs = cache.runs[:0]
		for _, run := range s.snapshot.Runs {
			if run.ThreadID == threadID {
				cache.runs = append(cache.runs, run)
			}
		}
	} else {
		// Detached views may supply history and runs directly without merging a snapshot.
		if sameSession && slices.EqualFunc(cache.history, v.history, sameTimelineEntry) &&
			slices.EqualFunc(cache.runs, s.snapshot.Runs, sameTimelineRun) {
			return cache.rows
		}
		cache.history = slices.Clone(v.history)
		cache.runs = slices.Clone(s.snapshot.Runs)
	}
	cache.threadID = threadID
	cache.worktree = thread.Worktree
	cache.historyRevision = v.historyRevision
	cache.runsRevision = s.runsRevision
	cache.rows = s.buildTimelineRows(threadID, v.history)
	v.streamPositions = v.streamPositions[:0]
	cache.firstLiveRow = len(cache.rows)
	active, hasActive := s.active(threadID)
	for i := range cache.rows {
		r := &cache.rows[i]
		if r.isLive || (hasActive && s.isRunActiveState(r.runID)) {
			cache.firstLiveRow = i
			break
		}
	}
	cache.tailRun = ""
	if s.win != nil && hasActive && cache.firstLiveRow > 0 && cache.firstLiveRow < len(cache.rows) {
		start := len(v.history)
		for start > 0 && v.history[start-1].RunID == active.ID {
			start--
		}
		// Late, interleaved events can attach hooks, usage and warnings to
		// earlier rows. Such histories need the full chronological builder.
		if start < len(v.history) && !slices.ContainsFunc(v.history[:start], func(e domain.Entry) bool { return e.RunID == active.ID }) &&
			!slices.ContainsFunc(cache.rows[cache.firstLiveRow:], func(r timelineRow) bool { return r.runID != active.ID }) {
			cache.tailRun, cache.tailHistoryStart, cache.tailRevision = active.ID, start, v.historyRevision
		}
	}
	cache.listRows, cache.settledListPrefix = nil, nil
	return cache.rows
}

func (s *desktop) patchStreamingRows(v *sessionView) bool {
	cache := &v.timelineCache
	for _, pos := range v.streamPositions {
		e := v.history[pos]
		switch s.runStateFor(e.RunID) {
		case domain.Running, domain.Dispatching, domain.Cancelling:
		default:
			return false
		}
		if e.Kind == "usage" {
			// The latest valid usage belongs to the last assistant entry, even
			// when the runtime keeps updating an earlier usage record in place.
			var lastAssistant string
			var metrics *domain.UsageMetrics
			start := 0
			if cache.tailRun == e.RunID && cache.tailRevision == v.historyRevision {
				start = cache.tailHistoryStart
			}
			for i := len(v.history) - 1; i >= start && (lastAssistant == "" || metrics == nil); i-- {
				item := &v.history[i]
				if item.RunID != e.RunID {
					continue
				}
				if item.Kind == "assistant" && lastAssistant == "" {
					lastAssistant = item.ID
				}
				if item.Kind == "usage" && metrics == nil {
					if m, ok := domain.ParseUsage(item.Text); ok {
						metrics = &m
					}
				}
			}
			for i := len(cache.rows) - 1; lastAssistant != "" && i >= cache.firstLiveRow; i-- {
				row := &cache.rows[i]
				if row.entry.ID == lastAssistant && row.kind == timelineRowEntry {
					row.usage = metrics
					break
				}
			}
			continue
		}
		if !patchStreamingRow(cache, e, v.history) {
			return false
		}
	}
	return true
}

func patchStreamingRow(cache *timelineCache, e domain.Entry, history []domain.Entry) bool {
	for i := len(cache.rows) - 1; i >= cache.firstLiveRow; i-- {
		row := &cache.rows[i]
		if row.runID != e.RunID {
			continue
		}
		switch e.Kind {
		case "assistant":
			if row.isStreaming && row.entry.ID == e.ID {
				row.entry = e
				return true
			}
		case "reasoning":
			if row.entry.Kind == e.Kind && reasoningRowTail(*row).ID == e.ID && isReasoningEntryLive(e, history, true) {
				if strings.TrimSpace(reasoningRowTail(*row).Text) == "" {
					return false
				}
				if len(row.tools) > 0 {
					row.tools[len(row.tools)-1] = e
				} else {
					row.entry = e
				}
				// Keep live trace bundle copies synchronized in place so streaming
				// reasoning deltas (both single-segment and merged multi-segment notes)
				// do not tear down or remount the active Markdown view.
				patchedList := false
				for li := len(cache.listRows) - 1; li >= cache.firstLiveListRow && li >= 0; li-- {
					lr := &cache.listRows[li]
					if lr.kind == timelineListLiveTrace {
						for ii := range lr.items {
							if lr.items[ii].kind == timelineRowEntry && lr.items[ii].entry.Kind == "reasoning" && reasoningRowTail(lr.items[ii]).ID == e.ID {
								if len(lr.items[ii].tools) > 0 {
									lr.items[ii].tools[len(lr.items[ii].tools)-1] = e
								} else {
									lr.items[ii].entry = e
								}
								patchedList = true
								break
							}
						}
					}
				}
				if !patchedList {
					cache.listRows = nil
				}
				return true
			}
		case "tool":
			for j := len(row.folded) - 1; j >= 0; j-- {
				step := &row.folded[j]
				if step.kind != timelineRowToolStep {
					continue
				}
				for k := range step.tools {
					if step.tools[k].ID == e.ID {
						step.tools[k] = e
						step.toolSummary = nil
						return true
					}
				}
			}
		}
	}
	return false
}

func sameIntPtr(a, b *int) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

func sameTimelineEntry(a, b domain.Entry) bool {
	return a.Seq == b.Seq && a.ID == b.ID && a.RunID == b.RunID && a.Kind == b.Kind &&
		a.Title == b.Title && a.Text == b.Text && a.Status == b.Status &&
		a.StartedAt.Equal(b.StartedAt) && a.EndedAt.Equal(b.EndedAt) &&
		sameIntPtr(a.ExitCode, b.ExitCode) &&
		a.OutputHead == b.OutputHead && a.OutputTail == b.OutputTail &&
		a.OutputLines == b.OutputLines && a.OutputBytes == b.OutputBytes &&
		slices.Equal(a.Attachments, b.Attachments) && slices.Equal(a.Skills, b.Skills) &&
		slices.EqualFunc(a.Delegations, b.Delegations, func(a, b domain.AgentMention) bool {
			readOnlyEqual := boolPtrEqual(a.ReadOnly, b.ReadOnly)
			a.ReadOnly, b.ReadOnly = nil, nil
			return readOnlyEqual && a == b
		})
}

func sameTimelineRun(a, b domain.Run) bool {
	return a.ID == b.ID && a.ThreadID == b.ThreadID && a.Kind == b.Kind && a.TaskID == b.TaskID &&
		a.State == b.State && a.StartedAt.Equal(b.StartedAt) && a.CreatedAt.Equal(b.CreatedAt) && a.FinishedAt.Equal(b.FinishedAt) &&
		a.Detail == b.Detail && a.Input == b.Input && slices.Equal(a.Attachments, b.Attachments) &&
		slices.Equal(a.Skills, b.Skills) && agentMentionsEqualUI(a.Delegations, b.Delegations)
}

// markParallelSteps annotates consecutive overlapping timelineRowToolStep rows
// so V1 renders a 2px cyan left rail + `并行 n` cap (SPEC §5.1, §5.4).
func markParallelSteps(rows []timelineRow) {
	isRunningStatus := func(st string) bool {
		low := strings.ToLower(strings.TrimSpace(st))
		return low == "inprogress" || low == "running"
	}
	overlaps := func(a, b timelineRow) bool {
		if a.kind != timelineRowToolStep || b.kind != timelineRowToolStep || len(a.tools) == 0 || len(b.tools) == 0 {
			return false
		}
		ea := a.tools[len(a.tools)-1]
		eb := b.tools[0]
		if isRunningStatus(ea.Status) && isRunningStatus(eb.Status) {
			return true
		}
		if !ea.StartedAt.IsZero() && !ea.EndedAt.IsZero() && !eb.StartedAt.IsZero() && !ea.StartedAt.Equal(ea.EndedAt) {
			return eb.StartedAt.Add(100 * time.Millisecond).Before(ea.EndedAt)
		}
		return false
	}
	for i := 0; i < len(rows); {
		if rows[i].kind != timelineRowToolStep {
			i++
			continue
		}
		j := i + 1
		for j < len(rows) && overlaps(rows[j-1], rows[j]) {
			j++
		}
		if count := j - i; count >= 2 {
			for k := 0; k < count; k++ {
				rows[i+k].parallelTotal = count
				rows[i+k].parallelIndex = k
			}
		}
		i = j
	}
}

// demoteSingletonExploreGroups turns any 1-entry ExploreGroup into a clean standalone
// StepLine so a single `Read README.md` doesn't get wrapped in an unnecessary group header.
func demoteSingletonExploreGroups(rows []timelineRow) {
	for i := range rows {
		if rows[i].kind == timelineRowToolGroup && len(rows[i].tools) == 1 {
			rows[i].kind = timelineRowToolStep
		}
	}
}

// coalesceAdjacentTimelineGroups merges adjacent subagent groups, explore groups, or
// consecutive reasoning blocks within a single turn span after filtering out non-step entries.
func coalesceAdjacentTimelineGroups(rows []timelineRow) []timelineRow {
	if len(rows) < 2 {
		return rows
	}
	out := rows[:0]
	for _, r := range rows {
		if len(out) > 0 {
			prev := &out[len(out)-1]
			if prev.kind == r.kind && prev.runID == r.runID &&
				(r.kind == timelineRowSubagentGroup || r.kind == timelineRowToolGroup) {
				prev.tools = append(prev.tools, r.tools...)
				continue
			}
			if prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" &&
				r.kind == timelineRowEntry && r.entry.Kind == "reasoning" && prev.runID == r.runID &&
				max(1, len(prev.tools))+max(1, len(r.tools)) <= reasoningEntriesPerBlock {
				mergeReasoningIntoRow(prev, reasoningRowEntries(r)...)
				continue
			}
		}
		out = append(out, r)
	}
	return out
}

func singleEditRowFileKey(pt parsedTool) string {
	if pt.Category != toolCatEdit || pt.IsRealError || len(pt.EditFiles) > 1 {
		return ""
	}
	if len(pt.EditFiles) == 1 && strings.TrimSpace(pt.EditFiles[0].Path) != "" {
		return strings.ToLower(normalizeEditFileKey(pt.EditFiles[0].Path))
	}
	if strings.TrimSpace(pt.FileKey) != "" {
		return strings.ToLower(normalizeEditFileKey(pt.FileKey))
	}
	return ""
}

// coalesceConsecutiveFileEdits merges adjacent single-file edit tool steps targeting the
// same file within the same run into one growing edit record (preserving chronological
// order across different files and keeping failed edits separate for visibility).
func (s *desktop) coalesceConsecutiveFileEdits(rows []timelineRow) []timelineRow {
	if len(rows) < 2 {
		return rows
	}
	out := rows[:0]
	for _, r := range rows {
		if len(out) > 0 && r.kind == timelineRowToolStep && len(r.tools) > 0 {
			prev := &out[len(out)-1]
			if prev.kind == timelineRowToolStep && prev.runID == r.runID && len(prev.tools) > 0 {
				last, next := prev.tools[len(prev.tools)-1], r.tools[0]
				if isEditToolTitle(strings.TrimSpace(last.Title)) && isEditToolTitle(strings.TrimSpace(next.Title)) &&
					sameSingleFileEdit(s.classifyToolEntry(last), s.classifyToolEntry(next)) {
					prev.tools = append(prev.tools, r.tools...)
					continue
				}
			}
		}
		out = append(out, r)
	}
	return out
}

func sameSingleFileEdit(a, b parsedTool) bool {
	key := singleEditRowFileKey(a)
	return key != "" && key == singleEditRowFileKey(b)
}

// isFoldableWorkRow reports whether a timeline row belongs to foldable tool/command/subagent
// execution trace. Reasoning (thinking), assistant prose, user steering, failed hooks, plans,
// and diagnostics NEVER fold into work-hdr — they remain directly visible in chronological order.
func isFoldableWorkRow(row timelineRow) bool {
	switch row.kind {
	case timelineRowToolGroup, timelineRowToolStep, timelineRowSubagentGroup:
		return true
	default:
		return false
	}
}

func segmentHasRunningTool(rows []timelineRow) bool {
	for _, r := range rows {
		for _, tool := range r.tools {
			st := strings.ToLower(strings.TrimSpace(tool.Status))
			if st == "" || st == "inprogress" || st == "running" {
				return true
			}
		}
	}
	return false
}

// segmentWorkDuration returns the elapsed wall time covered by one contiguous folded work segment.
func segmentWorkDuration(rows []timelineRow) time.Duration {
	var minStart, maxEnd time.Time
	consider := func(e domain.Entry) {
		if !e.StartedAt.IsZero() && (minStart.IsZero() || e.StartedAt.Before(minStart)) {
			minStart = e.StartedAt
		}
		end := e.EndedAt
		if end.IsZero() {
			end = e.StartedAt
		}
		if !end.IsZero() && (maxEnd.IsZero() || end.After(maxEnd)) {
			maxEnd = end
		}
	}
	for _, r := range rows {
		if len(r.tools) > 0 {
			for _, tool := range r.tools {
				consider(tool)
			}
		} else {
			consider(r.entry)
		}
	}
	if minStart.IsZero() || maxEnd.IsZero() || maxEnd.Before(minStart) {
		return 0
	}
	return maxEnd.Sub(minStart)
}

func workSegmentKeyPrefix(runID string) string {
	return "work-hdr/" + runID + "/seg/"
}

func workSegmentKey(runID string, segIdx int) string {
	return fmt.Sprintf("%s%d", workSegmentKeyPrefix(runID), segIdx)
}

// A tool-only turn can have thousands of rows but only one visible segment.
func workSegmentRowCount(rows []timelineRow) int {
	count, inTools := 0, false
	for i := range rows {
		tool := isFoldableWorkRow(rows[i])
		if !tool || !inTools {
			count++
		}
		inTools = tool
	}
	return count
}

// partitionTurnWorkSegments walks a turn's entries in strict chronological order, folding ONLY
// contiguous spans of tools, subagents, and reasoning into compact work-header bars while
// keeping every assistant reply, steering message, and non-tool entry visible inline.
func (s *desktop) partitionTurnWorkSegments(runID string, body []timelineRow) ([]timelineRow, []int) {
	items := make([]timelineRow, 0, workSegmentRowCount(body))
	var segIndices []int
	for i := 0; i < len(body); {
		if !isFoldableWorkRow(body[i]) {
			items = append(items, body[i])
			i++
			continue
		}
		j := i + 1
		for j < len(body) && isFoldableWorkRow(body[j]) {
			j++
		}
		span := append([]timelineRow(nil), body[i:j]...)
		segIdx := len(segIndices)
		segIndices = append(segIndices, len(items))
		items = append(items, timelineRow{
			kind:       timelineRowWorkHeader,
			key:        workSegmentKey(runID, segIdx),
			runID:      runID,
			folded:     span,
			duration:   segmentWorkDuration(span),
			traceStats: s.collectTurnTraceStats(span, nil),
		})
		i = j
	}
	return items, segIndices
}

func settledSegmentKey(runID string, segIdx int) string {
	return fmt.Sprintf("work-seg/%s/%d", runID, segIdx)
}

// partitionSettledWorkSegments folds contiguous tool/explore/subagent spans inside a settled
// turn's expanded process into compact collapsible `[Wrench] 调用了 N 个工具 >` segment bars,
// matching the exact chronological structure shown while the turn ran instead of dumping raw
// command/tool names directly when expanding `已工作 N 秒`.
func (s *desktop) partitionSettledWorkSegments(runID string, steps []timelineRow) []timelineRow {
	if len(steps) == 0 {
		return steps
	}
	items := make([]timelineRow, 0, workSegmentRowCount(steps))
	segIdx := 0
	for i := 0; i < len(steps); {
		if !isFoldableWorkRow(steps[i]) {
			items = append(items, steps[i])
			i++
			continue
		}
		j := i + 1
		for j < len(steps) && isFoldableWorkRow(steps[j]) {
			j++
		}
		span := append([]timelineRow(nil), steps[i:j]...)
		items = append(items, timelineRow{
			kind:       timelineRowWorkHeader,
			key:        settledSegmentKey(runID, segIdx),
			runID:      runID,
			isSegment:  true,
			folded:     span,
			duration:   segmentWorkDuration(span),
			traceStats: s.collectTurnTraceStats(span, nil),
		})
		segIdx++
		i = j
	}
	return items
}

func (s *desktop) buildTimelineRows(threadID string, history []domain.Entry) []timelineRow {
	raw := make([]timelineRow, 0, len(history))
	turnHooks := make(map[string][]domain.Entry)
	type turnUsage struct {
		lastAssistant string
		metrics       *domain.UsageMetrics
	}
	usage := make(map[string]turnUsage)
	hostSubagentRuns := hostKephalSubagentsByRun(history)
	for _, e := range history {
		if e.RunID != "" {
			switch e.Kind {
			case "assistant":
				u := usage[e.RunID]
				u.lastAssistant = e.ID
				usage[e.RunID] = u
			case "usage":
				if m, ok := domain.ParseUsage(e.Text); ok {
					u := usage[e.RunID]
					u.metrics = &m
					usage[e.RunID] = u
				}
			}
		}
		if isHiddenKephalSubagentWrapper(e, hostSubagentRuns) {
			continue
		}
		if e.Kind == "usage" || (e.Kind == "result" && e.Status == string(domain.Completed) && e.Text == "") {
			continue
		}
		// Timing-only reasoning belongs to the live status. Leaving it out of
		// the rows also keeps the surrounding tool calls in one disclosure.
		if (e.Kind == "assistant" || e.Kind == "reasoning") && strings.TrimSpace(e.Text) == "" {
			continue
		}
		if e.Kind == "input" && e.RunID != "" {
			if r, ok := s.run(e.RunID); ok && (r.State == domain.Queued || (r.State == domain.Cancelled && r.Kind == "agent" && r.TaskID == "")) {
				continue
			}
		}
		// Extract routine turn hooks BEFORE grouping so interleaved preToolUse/postToolUse
		// hooks never fragment consecutive subagents or read-only explore steps.
		// Failed/blocked hooks stay inline while still being counted in turnHooks in order.
		if isHookEntry(e) {
			if e.RunID != "" {
				turnHooks[e.RunID] = append(turnHooks[e.RunID], e)
				if !isHookFailed(e) {
					continue
				}
			} else if !isHookFailed(e) {
				if len(raw) > 0 && raw[len(raw)-1].kind == timelineRowHookGroup && raw[len(raw)-1].runID == "" {
					raw[len(raw)-1].hooks = append(raw[len(raw)-1].hooks, e)
					continue
				}
				raw = append(raw, timelineRow{
					kind:  timelineRowHookGroup,
					key:   "hook-grp/" + e.ID,
					hooks: []domain.Entry{e},
				})
				continue
			}
		}
		if e.Kind == "tool" && isSubagentToolEntry(e) {
			if e.RunID != "" && len(raw) > 0 {
				prev := &raw[len(raw)-1]
				if prev.kind == timelineRowSubagentGroup && prev.runID == e.RunID {
					prev.tools = append(prev.tools, e)
					continue
				}
			}
			raw = append(raw, timelineRow{
				kind:  timelineRowSubagentGroup,
				key:   e.ID,
				runID: e.RunID,
				tools: []domain.Entry{e},
			})
			continue
		}
		if e.Kind == "tool" {
			// Flat chronological tool list (Codex style): list every tool call directly
			// under the turn/segment header without nested ExploreGroup sub-groups.
			raw = append(raw, timelineRow{
				kind:  timelineRowToolStep,
				key:   e.ID,
				runID: e.RunID,
				tools: []domain.Entry{e},
			})
			continue
		}
		// Merge consecutive reasoning entries within the same turn immediately (live or settled)
		// so multi-segment thinking unfolds inside ONE continuous block and vertical rail instead
		// of splitting into a second header that abruptly flashes/teleports upon completion.
		if e.Kind == "reasoning" && e.RunID != "" && len(raw) > 0 {
			prev := &raw[len(raw)-1]
			if prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" && prev.runID == e.RunID &&
				len(prev.tools) < reasoningEntriesPerBlock {
				mergeReasoningIntoRow(prev, e)
				continue
			}
		}
		raw = append(raw, timelineRow{
			kind:  timelineRowEntry,
			key:   e.ID,
			runID: e.RunID,
			entry: e,
		})
	}
	demoteSingletonExploreGroups(raw)
	for i := range raw {
		r := &raw[i]
		if r.entry.Kind == "assistant" {
			if u := usage[r.runID]; u.lastAssistant == r.entry.ID {
				r.usage = u.metrics
			}
		}
	}

	out := make([]timelineRow, 0, min(len(raw), max(4, 4*len(usage))))
	warnings := make(map[string][]string)
	worktree := ""
	for _, th := range s.snapshot.Threads {
		if th.ID == threadID {
			worktree = th.Worktree
			break
		}
	}
	activeRun, hasActive := s.active(threadID)
	usageDuration := func(runID string) time.Duration {
		if m := usage[runID].metrics; m != nil {
			return max(time.Duration(m.DurationMs)*time.Millisecond, 0)
		}
		return 0
	}
	emittedActive := false
	for i := 0; i < len(raw); {
		item := raw[i]
		if item.runID == "" {
			if item.kind == timelineRowEntry && item.entry.Kind == "changes" {
				if parsed, ok := domain.ParseTurnChanges(item.entry.Text); ok && len(parsed.Files) > 0 {
					tc := parsed
					out = append(out, timelineRow{
						kind:        timelineRowChanges,
						key:         "turn-changes/" + item.key,
						turnChanges: &tc,
						changeTree:  buildChangeTree(tc.Files),
					})
				}
				i++
				continue
			}
			out = append(out, item)
			i++
			continue
		}
		runID := item.runID
		j := i
		for j < len(raw) && raw[j].runID == runID {
			j++
		}
		span := raw[i:j]
		i = j

		// Emit leading user input bubble first (if present in this span).
		startIdx := 0
		if span[0].kind == timelineRowEntry && span[0].entry.Kind == "input" {
			out = append(out, span[0])
			startIdx = 1
		}
		var turnChanges *domain.TurnChanges
		hasChangesEntry := false
		body := slices.DeleteFunc(span[startIdx:], func(row timelineRow) bool {
			e := row.entry
			if row.kind == timelineRowEntry && e.Kind == "changes" {
				hasChangesEntry = true
				if parsed, ok := domain.ParseTurnChanges(e.Text); ok && len(parsed.Files) > 0 {
					tc := parsed
					turnChanges = &tc
				}
				return true
			}
			if e.Kind != "diagnostic" || !strings.EqualFold(strings.TrimSpace(e.Title), "warning") {
				return false
			}
			obj, trailing := splitLeadingJSONObject(e.Text)
			if message := runtimeEventMessage(obj, trailing); message != "" {
				if pth := jsonStringField(obj, "path"); pth != "" && !strings.Contains(message, pth) {
					message += "\n" + pth
				}
				if !slices.Contains(warnings[runID], message) {
					warnings[runID] = append(warnings[runID], message)
				}
			}
			return true
		})
		body = coalesceAdjacentTimelineGroups(body)
		body = s.coalesceConsecutiveFileEdits(body)
		markParallelSteps(body)
		startedAt, duration, isLive := s.runWorkTiming(runID, usageDuration)
		runState := s.runStateFor(runID)

		if isLive {
			if hasActive && runID == activeRun.ID {
				emittedActive = true
			}
			if runState == domain.NeedsReconcile {
				out = append(out, timelineRow{
					kind:   timelineRowLiveStatus,
					key:    "live-status/" + runID,
					runID:  runID,
					isLive: true,
				})
				out = append(out, body...)
				continue
			}

			// Top live turn header ("已工作 N 秒" + full-width 1px bottom divider) anchors
			// the turn in the exact same 32px slot that settled v1TurnSummary occupies.
			out = append(out, timelineRow{
				kind:      timelineRowLiveTurnHeader,
				key:       "live-turn-hdr/" + runID,
				runID:     runID,
				isLive:    true,
				startedAt: startedAt,
			})

			// Chronological tool-only folding: ONLY contiguous tool/command/subagent spans fold
			// into compact work bars; BOTH reasoning (thinking) and assistant replies stream and
			// remain visible directly inline in strict chronological order.
			liveItems, segIndices := s.partitionTurnWorkSegments(runID, body)
			if len(liveItems) > 0 {
				last := &liveItems[len(liveItems)-1]
				if last.kind == timelineRowEntry && last.entry.Kind == "assistant" {
					st := strings.ToLower(strings.TrimSpace(last.entry.Status))
					if st != "completed" && st != "failed" && st != "interrupted" {
						last.isStreaming = true
					}
				}
			}
			if len(liveItems) == 0 {
				out = append(out, timelineRow{
					kind:      timelineRowWorkHeader,
					key:       "live-init/" + runID,
					runID:     runID,
					isLive:    true,
					startedAt: startedAt,
				})
				continue
			}

			hasTailLiveBar := false
			hasEarlierRunningTool := false
			lastIdx := len(liveItems) - 1
			for _, idx := range segIndices {
				seg := &liveItems[idx]
				seg.isSegment = true
				// Keep ONLY the active tail tool segment live on ONE stationary bar for
				// the whole sequence of consecutive tools (Tool 1 -> pause -> Tool 2 -> Tool 3),
				// flipping only the active tool slot in place instead of repeatedly splitting into
				// a settled chip + a separate bottom "思考中" row. Earlier segments (followed by
				// reasoning or assistant text) remain cleanly settled; if an earlier segment still
				// has a running background subagent or command, surface it on the bottom live-tail/
				// bar so waiting progress stays visible at the end of the conversation.
				if idx == lastIdx {
					seg.isLive = true
					seg.startedAt = startedAt
					hasTailLiveBar = true
				} else if segmentHasRunningTool(seg.folded) {
					hasEarlierRunningTool = true
				}
			}

			// Avoid stacking a duplicate "思考中" bar when reasoning or assistant text is already
			// visibly streaming at the tail; if the last item is settled while the run is still
			// running — or an earlier background tool/subagent is still executing — append a
			// calm bottom live indicator.
			if !hasTailLiveBar {
				last := liveItems[len(liveItems)-1]
				tailStreaming := false
				if last.kind == timelineRowEntry {
					switch last.entry.Kind {
					case "assistant":
						tailStreaming = last.isStreaming
					case "reasoning":
						tailStreaming = isReasoningEntryLive(reasoningRowTail(last), history, true)
					}
				}
				if !tailStreaming || hasEarlierRunningTool {
					tailAfter := last.key
					if last.kind == timelineRowEntry && last.entry.Kind == "reasoning" {
						tailAfter = reasoningRowTail(last).ID
					}
					liveItems = append(liveItems, timelineRow{
						kind:           timelineRowWorkHeader,
						key:            "live-tail/" + runID,
						runID:          runID,
						isLive:         true,
						afterReasoning: !hasEarlierRunningTool && last.kind == timelineRowEntry && last.entry.Kind == "reasoning",
						afterToolSeg:   !hasEarlierRunningTool && last.kind == timelineRowWorkHeader && len(last.folded) > 0,
						tailAfter:      tailAfter,
						startedAt:      startedAt,
					})
				}
			}
			// The newest live bar stays relevant while the parent moves on to
			// another tool segment and a delegated task continues in the background.
			for j := len(liveItems) - 1; j >= 0; j-- {
				if liveItems[j].kind == timelineRowWorkHeader && liveItems[j].isLive {
					liveItems[j].showTurnSubagents = true
					break
				}
			}
			out = append(out, liveItems...)
			continue
		}

		if turnChanges == nil && !hasChangesEntry {
			turnChanges = s.extractTurnChangesFromTools(body, worktree)
		}

		if len(body) == 0 && len(warnings[runID]) == 0 && len(turnHooks[runID]) == 0 && turnChanges == nil {
			continue
		}

		// Split trailing result alerts (interrupted/failed) from turn work/output.
		tailResultStart := len(body)
		for tailResultStart > 0 && body[tailResultStart-1].kind == timelineRowEntry && body[tailResultStart-1].entry.Kind == "result" {
			tailResultStart--
		}
		workAndReply := body[:tailResultStart]
		trailingResults := body[tailResultStart:]
		traceStats := s.collectTurnTraceStats(workAndReply, turnChanges)

		// Detect interrupted or failed turn from runState or trailing result entries.
		isInterruptedTurn := runState == domain.Interrupted
		isFailedTurn := runState == domain.Failed
		if !isInterruptedTurn && !isFailedTurn {
			for _, tr := range trailingResults {
				switch domain.State(tr.entry.Status) {
				case domain.Interrupted:
					isInterruptedTurn = true
				case domain.Failed:
					isFailedTurn = true
				}
			}
		}

		// Preserve any user-authored steering messages inline; never hide them inside a collapsed work group.
		hasSteer := false
		for _, b := range workAndReply {
			if b.kind == timelineRowEntry && b.entry.Kind == "steer" {
				hasSteer = true
				break
			}
		}

		// Interrupted turns emit ONE unified borderless bar (`timelineRowInterruptedBar`)
		// holding all folded intermediate process steps (keeping user steering inline) plus
		// the Continue action on the latest stopped turn.
		if isInterruptedTurn {
			var intrDetail domain.Entry
			for _, tr := range trailingResults {
				if strings.TrimSpace(tr.entry.Text) != "" {
					intrDetail = tr.entry
					break
				}
			}
			var intrFolded []timelineRow
			var intrInline []timelineRow
			for _, b := range workAndReply {
				if b.kind == timelineRowEntry && b.entry.Kind == "steer" {
					intrInline = append(intrInline, b)
				} else {
					intrFolded = append(intrFolded, b)
				}
			}
			intrFolded = s.partitionSettledWorkSegments(runID, intrFolded)
			out = append(out, timelineRow{
				kind:         timelineRowInterruptedBar,
				key:          "work-hdr/" + runID,
				runID:        runID,
				entry:        intrDetail,
				folded:       intrFolded,
				duration:     duration,
				traceStats:   traceStats,
				showContinue: !hasActive && i >= len(raw),
			})
			out = append(out, intrInline...)
			if turnChanges != nil {
				out = append(out, timelineRow{
					kind:        timelineRowChanges,
					key:         "turn-changes/" + runID,
					runID:       runID,
					turnChanges: turnChanges,
					changeTree:  buildChangeTree(turnChanges.Files),
				})
			}
			continue
		}

		// Failed turns and steered turns keep steering messages, assistant replies, and
		// failure notices visible directly, while folding intermediate tool/reasoning steps.
		if isFailedTurn || hasSteer {
			var fFolded []timelineRow
			var fInline []timelineRow
			for _, b := range workAndReply {
				if b.kind == timelineRowEntry && (b.entry.Kind == "steer" || b.entry.Kind == "assistant") {
					fInline = append(fInline, b)
				} else {
					fFolded = append(fFolded, b)
				}
			}
			fFolded = s.partitionSettledWorkSegments(runID, fFolded)
			out = append(out, timelineRow{
				kind:       timelineRowWorkHeader,
				key:        "work-hdr/" + runID,
				runID:      runID,
				folded:     fFolded,
				duration:   duration,
				traceStats: traceStats,
			})
			out = append(out, fInline...)
			out = append(out, trailingResults...)
			if turnChanges != nil {
				out = append(out, timelineRow{
					kind:        timelineRowChanges,
					key:         "turn-changes/" + runID,
					runID:       runID,
					turnChanges: turnChanges,
					changeTree:  buildChangeTree(turnChanges.Files),
				})
			}
			continue
		}

		// Completed turn: collapse intermediate process (thoughts, tools, subagents, preambles)
		// into ONE unified TurnSummary receipt and keep ONLY the final assistant output visible
		// directly below it (clicking the receipt expands the full process on demand).
		var interSteps []timelineRow
		var finalReplies []timelineRow
		if len(workAndReply) > 0 {
			trailStart := len(workAndReply)
			for trailStart > 0 && workAndReply[trailStart-1].kind == timelineRowEntry && workAndReply[trailStart-1].entry.Kind == "assistant" {
				trailStart--
			}
			if trailStart < len(workAndReply) {
				interSteps = workAndReply[:trailStart:trailStart]
				finalReplies = workAndReply[trailStart:]
				finalReplies[0].forceHeader = true
			} else {
				lastAsstIdx := -1
				for k := len(workAndReply) - 1; k >= 0; k-- {
					if workAndReply[k].kind == timelineRowEntry && workAndReply[k].entry.Kind == "assistant" {
						lastAsstIdx = k
						break
					}
				}
				if lastAsstIdx >= 0 {
					reply := workAndReply[lastAsstIdx]
					reply.forceHeader = true
					finalReplies = []timelineRow{reply}
					interSteps = slices.Delete(workAndReply, lastAsstIdx, lastAsstIdx+1)
				} else {
					interSteps = workAndReply
				}
			}
		}

		// Surface failed/blocked hooks directly inline instead of hiding them inside folded work steps.
		var failedHooks []timelineRow
		if len(interSteps) > 0 {
			filtered := interSteps[:0]
			for _, step := range interSteps {
				if step.kind == timelineRowEntry && isHookEntry(step.entry) && isHookFailed(step.entry) {
					failedHooks = append(failedHooks, step)
					continue
				}
				filtered = append(filtered, step)
			}
			interSteps = filtered
		}

		hasWorkReceipt := len(interSteps) > 0 || (len(warnings[runID]) > 0 && len(finalReplies) == 0) || (duration > 0 && len(warnings[runID]) == 0)
		if hasWorkReceipt && len(finalReplies) > 0 {
			// The settled TurnSummary receipt ("已工作 N 秒") directly above already displays
			// the agent logo; avoid stacking a duplicate agent avatar header or popping +31px on settle.
			finalReplies[0].forceHeader = false
		}
		if len(interSteps) > 0 {
			interSteps = s.partitionSettledWorkSegments(runID, interSteps)
			out = append(out, timelineRow{
				kind:       timelineRowWorkHeader,
				key:        "work-hdr/" + runID,
				runID:      runID,
				folded:     interSteps,
				duration:   duration,
				traceStats: traceStats,
			})
		} else if (len(warnings[runID]) > 0 && len(finalReplies) == 0) || (duration > 0 && len(warnings[runID]) == 0) {
			out = append(out, timelineRow{
				kind:       timelineRowWorkHeader,
				key:        "work-hdr/" + runID,
				runID:      runID,
				duration:   duration,
				traceStats: traceStats,
			})
		}
		out = append(out, failedHooks...)
		out = append(out, finalReplies...)
		out = append(out, trailingResults...)
		if turnChanges != nil {
			out = append(out, timelineRow{
				kind:        timelineRowChanges,
				key:         "turn-changes/" + runID,
				runID:       runID,
				turnChanges: turnChanges,
				changeTree:  buildChangeTree(turnChanges.Files),
			})
		}
	}
	if hasActive && !emittedActive {
		if activeRun.State == domain.NeedsReconcile {
			out = append(out, timelineRow{
				kind:   timelineRowLiveStatus,
				key:    "live-status/" + activeRun.ID,
				runID:  activeRun.ID,
				isLive: true,
			})
		} else {
			out = append(out,
				timelineRow{
					kind:      timelineRowLiveTurnHeader,
					key:       "live-turn-hdr/" + activeRun.ID,
					runID:     activeRun.ID,
					isLive:    true,
					startedAt: activeRun.StartedAt,
				},
				timelineRow{
					kind:      timelineRowWorkHeader,
					key:       "live-init/" + activeRun.ID,
					runID:     activeRun.ID,
					isLive:    true,
					startedAt: activeRun.StartedAt,
				},
			)
		}
	}
	placeTurnWarnings(out, warnings)
	out = placeTurnHooks(out, turnHooks)
	return out
}

func placeTurnHooks(rows []timelineRow, hooksByRun map[string][]domain.Entry) []timelineRow {
	if len(hooksByRun) == 0 {
		return rows
	}
	// Prefer the turn's work/live bar so routine hooks stay unobtrusive alongside
	// turn metadata; fall back to the assistant reply header if there was no work bar.
	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowWorkHeader && row.kind != timelineRowLiveStatus && row.kind != timelineRowInterruptedBar {
			continue
		}
		if entries := hooksByRun[row.runID]; len(entries) > 0 {
			row.hooks = entries
			delete(hooksByRun, row.runID)
		}
	}
	for i := range rows {
		if len(hooksByRun) == 0 {
			break
		}
		row := &rows[i]
		if row.kind != timelineRowEntry || row.entry.Kind != "assistant" {
			continue
		}
		if entries := hooksByRun[row.runID]; len(entries) > 0 {
			row.hooks = entries
			row.forceHeader = true
			delete(hooksByRun, row.runID)
		}
	}
	// If any turn consisted solely of hooks (no tools, reasoning, or reply yet),
	// emit a single compact grouped divider right after its leading input bubble.
	if len(hooksByRun) == 0 {
		return rows
	}
	out := make([]timelineRow, 0, len(rows)+len(hooksByRun))
	for _, row := range rows {
		out = append(out, row)
		if row.kind == timelineRowEntry && row.entry.Kind == "input" {
			if entries := hooksByRun[row.runID]; len(entries) > 0 {
				out = append(out, timelineRow{
					kind:  timelineRowHookGroup,
					key:   "hook-grp/" + row.runID,
					runID: row.runID,
					hooks: entries,
				})
				delete(hooksByRun, row.runID)
			}
		}
	}
	for runID, entries := range hooksByRun {
		if len(entries) > 0 {
			out = append(out, timelineRow{
				kind:  timelineRowHookGroup,
				key:   "hook-grp/" + runID,
				runID: runID,
				hooks: entries,
			})
		}
	}
	return out
}

func placeTurnWarnings(rows []timelineRow, warnings map[string][]string) {
	if len(warnings) == 0 {
		return
	}
	// For an active run, anchor warnings directly on its unified live work/status bar.
	// Once settled, anchor warnings on the final visible reply header (or fall back to work header).
	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowLiveStatus && !(row.kind == timelineRowWorkHeader && row.isLive) {
			continue
		}
		if messages := warnings[row.runID]; len(messages) > 0 {
			row.warnings = messages
			delete(warnings, row.runID)
		}
	}
	for _, kind := range [...]timelineRowKind{timelineRowEntry, timelineRowWorkHeader, timelineRowInterruptedBar} {
		if len(warnings) == 0 {
			return
		}
		for i := len(rows) - 1; i >= 0; i-- {
			row := &rows[i]
			if row.kind != kind || (kind == timelineRowEntry && row.entry.Kind != "assistant") {
				continue
			}
			if messages := warnings[row.runID]; len(messages) > 0 {
				row.warnings = messages
				if kind == timelineRowEntry && !row.forceHeader {
					// Avoid forcing a duplicate agent avatar header if an earlier assistant
					// message or settled work receipt in the same turn already owns the header;
					// the reply's footer hosts the warning icon cleanly instead.
					hasTurnHeader := false
					for j := 0; j < i; j++ {
						if rows[j].runID != row.runID {
							continue
						}
						if rows[j].kind == timelineRowWorkHeader || (rows[j].kind == timelineRowEntry && rows[j].entry.Kind == "assistant" && rows[j].forceHeader) {
							hasTurnHeader = true
							break
						}
					}
					if !hasTurnHeader {
						row.forceHeader = true
					}
				}
				delete(warnings, row.runID)
			}
		}
	}
}

func (s *desktop) runWorkTiming(runID string, usageDuration func(string) time.Duration) (time.Time, time.Duration, bool) {
	if r, ok := s.run(runID); ok {
		start := r.StartedAt
		if start.IsZero() {
			start = r.CreatedAt
		}
		switch r.State {
		case domain.Dispatching, domain.Running, domain.Cancelling:
			return start, 0, true
		}
		if !start.IsZero() && !r.FinishedAt.IsZero() && !r.FinishedAt.Before(start) {
			return start, r.FinishedAt.Sub(start), false
		}
	}
	return time.Time{}, usageDuration(runID), false
}

func formatWorkDuration(d time.Duration, zh bool, live bool) string {
	if d < 0 {
		d = 0
	}
	secs := int(d / time.Second)
	if !live && d > 0 && secs == 0 {
		if zh {
			return "不到 1 秒"
		}
		return "<1s"
	}
	if secs < 60 {
		if zh {
			return fmt.Sprintf("%d 秒", secs)
		}
		return fmt.Sprintf("%ds", secs)
	}
	hours := secs / 3600
	mins := (secs % 3600) / 60
	remSecs := secs % 60
	if hours > 0 {
		if zh {
			if mins > 0 {
				return fmt.Sprintf("%d 小时 %d 分", hours, mins)
			}
			return fmt.Sprintf("%d 小时", hours)
		}
		if mins > 0 {
			return fmt.Sprintf("%dh %dm", hours, mins)
		}
		return fmt.Sprintf("%dh", hours)
	}
	if zh {
		if remSecs > 0 {
			return fmt.Sprintf("%d 分 %d 秒", mins, remSecs)
		}
		return fmt.Sprintf("%d 分", mins)
	}
	if remSecs > 0 {
		return fmt.Sprintf("%dm %ds", mins, remSecs)
	}
	return fmt.Sprintf("%dm", mins)
}

func (s *desktop) workHeaderLabel(d time.Duration, live bool) string {
	zh := s.prefs.Language != "en"
	if live {
		dur := formatWorkDuration(d, zh, true)
		if zh {
			return "正在工作 " + dur
		}
		return "Working for " + dur
	}
	if d > 0 {
		dur := formatWorkDuration(d, zh, false)
		if zh {
			return "已工作 " + dur
		}
		return "Worked for " + dur
	}
	return s.tr("Work details")
}

// liveRunElapsed is THE live run duration (turn header, sidebar card, title pill all read
// it): now minus StartedAt, or CreatedAt before dispatch.
func liveRunElapsed(run domain.Run, now time.Time) (time.Duration, bool) {
	start := run.StartedAt
	if start.IsZero() {
		start = run.CreatedAt
	}
	if start.IsZero() {
		return 0, false
	}
	el := now.Sub(start)
	if el < 0 {
		el = 0
	}

	return el, true
}
