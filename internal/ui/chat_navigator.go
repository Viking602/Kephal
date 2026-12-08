package ui

import (
	"fmt"
	"math"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

type chatNavMarkerKind uint8

const (
	navMarkerUser chatNavMarkerKind = iota
	navMarkerSteer
	navMarkerError
	navMarkerInterrupted
	navMarkerWaiting
)

// chatNavMarker represents one key message anchor along the desktop conversation
// navigation rail, mapped directly to a virtualized ui.List row index.
type chatNavMarker struct {
	listIndex   int
	rowKey      string
	kind        chatNavMarkerKind
	title       string
	preview     string
	pending     bool
	scrollToEnd bool
}

func (k chatNavMarkerKind) label(s *desktop) string {
	switch k {
	case navMarkerUser:
		return s.tr("User message")
	case navMarkerSteer:
		return s.tr("Steering message")
	case navMarkerError:
		return s.tr("Error")
	case navMarkerInterrupted:
		return s.tr("Interrupted")
	case navMarkerWaiting:
		return s.tr("Waiting for input")
	default:
		return s.tr("Position")
	}
}

func (k chatNavMarkerKind) color(p palette, active bool) style.Color {
	switch k {
	case navMarkerError:
		if active {
			return p.Danger
		}
		return p.Danger.Alpha(0.76)
	case navMarkerInterrupted:
		if active {
			return p.Warning
		}
		return p.Warning.Alpha(0.80)
	case navMarkerWaiting:
		if active {
			return p.Accent
		}
		return p.Accent.Alpha(0.82)
	case navMarkerSteer:
		if active {
			return p.Accent
		}
		return p.Accent.Alpha(0.62)
	default:
		if active {
			return p.Text
		}
		if p.Dark {
			return p.TextMuted.Alpha(0.42)
		}
		return p.TextMuted.Alpha(0.36)
	}
}

func (k chatNavMarkerKind) isPriority() bool {
	return k == navMarkerError || k == navMarkerInterrupted || k == navMarkerWaiting
}

func (m chatNavMarker) isPriority() bool {
	return m.kind.isPriority()
}

// extractChatNavMarkers scans the flattened timeline list rows (matching ui.List
// indices 1:1) plus live pending approvals / async user-input prompts to build
// chronological key-message markers for the conversation navigator.
func extractChatNavMarkers(s *desktop, rows []timelineListRow, approvals []domain.Approval, asyncAsks []domain.Entry) []chatNavMarker {
	pendingAsyncIDs := make(map[string]bool, len(asyncAsks))
	for _, a := range asyncAsks {
		if a.ID != "" {
			pendingAsyncIDs[a.ID] = true
		}
	}
	seenAsyncIDs := make(map[string]bool, len(asyncAsks))
	markers := make([]chatNavMarker, 0, min(len(rows), 32)+len(approvals)+len(asyncAsks))

	for i, lr := range rows {
		if lr.kind != timelineListContent || lr.folded || lr.inSegment || lr.model == nil {
			continue
		}
		m := lr.model
		switch m.kind {
		case timelineRowWorkHeader:
			// Surface key async questions or error events folded inside a collapsed turn receipt
			// so users can still jump right to that turn even while intermediate steps are collapsed.
			if !m.isSegment && len(m.folded) > 0 {
				var scanFolded func(list []timelineRow)
				scanFolded = func(list []timelineRow) {
					for _, sub := range list {
						if len(sub.folded) > 0 {
							scanFolded(sub.folded)
						}
						if sub.kind != timelineRowEntry {
							continue
						}
						e := sub.entry
						if e.Kind != "event" && e.Kind != "diagnostic" {
							continue
						}
						titleKey := strings.ToLower(strings.TrimSpace(e.Title))
						switch {
						case titleKey == "async_user_input":
							if e.ID != "" && seenAsyncIDs[e.ID] {
								continue
							}
							seenAsyncIDs[e.ID] = true
							title, prev := extractAsyncQuestionNavText(s, e)
							markers = append(markers, chatNavMarker{
								listIndex: i,
								rowKey:    lr.key,
								kind:      navMarkerWaiting,
								title:     title,
								preview:   prev,
								pending:   pendingAsyncIDs[e.ID],
							})
						case titleKey == "error":
							obj, trailing := splitLeadingJSONObject(e.Text)
							msg := runtimeEventMessage(obj, trailing)
							title, prev := splitNavHeadlineAndPreview(msg, s.tr("Runtime error"))
							markers = append(markers, chatNavMarker{
								listIndex: i,
								rowKey:    lr.key,
								kind:      navMarkerError,
								title:     title,
								preview:   prev,
							})
						}
					}
				}
				scanFolded(m.folded)
			}

		case timelineRowInterruptedBar:
			title, prev := splitNavHeadlineAndPreview(m.entry.Text, s.tr("Turn interrupted"))
			markers = append(markers, chatNavMarker{
				listIndex: i,
				rowKey:    lr.key,
				kind:      navMarkerInterrupted,
				title:     title,
				preview:   prev,
			})

		case timelineRowLiveStatus:
			if s.runStateFor(m.runID) == domain.NeedsReconcile {
				markers = append(markers, chatNavMarker{
					listIndex: i,
					rowKey:    lr.key,
					kind:      navMarkerInterrupted,
					title:     s.state(domain.NeedsReconcile),
				})
			}

		case timelineRowEntry:
			e := m.entry
			switch e.Kind {
			case "input":
				title, prev := extractUserNavText(s, e)
				markers = append(markers, chatNavMarker{
					listIndex: i,
					rowKey:    lr.key,
					kind:      navMarkerUser,
					title:     title,
					preview:   prev,
				})

			case "steer":
				title, prev := extractUserNavText(s, e)
				markers = append(markers, chatNavMarker{
					listIndex: i,
					rowKey:    lr.key,
					kind:      navMarkerSteer,
					title:     title,
					preview:   prev,
				})

			case "result":
				st := domain.State(e.Status)
				switch st {
				case domain.Failed:
					title, prev := splitNavHeadlineAndPreview(e.Text, s.tr("Runtime error"))
					markers = append(markers, chatNavMarker{
						listIndex: i,
						rowKey:    lr.key,
						kind:      navMarkerError,
						title:     title,
						preview:   prev,
					})
				case domain.Interrupted, domain.Cancelled, domain.NeedsReconcile:
					title, prev := splitNavHeadlineAndPreview(e.Text, s.state(st))
					markers = append(markers, chatNavMarker{
						listIndex: i,
						rowKey:    lr.key,
						kind:      navMarkerInterrupted,
						title:     title,
						preview:   prev,
					})
				}

			case "event", "diagnostic":
				titleKey := strings.ToLower(strings.TrimSpace(e.Title))
				switch {
				case titleKey == "async_user_input":
					seenAsyncIDs[e.ID] = true
					title, prev := extractAsyncQuestionNavText(s, e)
					markers = append(markers, chatNavMarker{
						listIndex: i,
						rowKey:    lr.key,
						kind:      navMarkerWaiting,
						title:     title,
						preview:   prev,
						pending:   pendingAsyncIDs[e.ID],
					})

				case isHookEntry(e) && isHookFailed(e):
					raw := strings.TrimSpace(e.Text)
					if raw == "" {
						raw = strings.TrimSpace(e.Title)
					}
					title, prev := splitNavHeadlineAndPreview(raw, s.tr("Hook failed"))
					markers = append(markers, chatNavMarker{
						listIndex: i,
						rowKey:    lr.key,
						kind:      navMarkerError,
						title:     title,
						preview:   prev,
					})

				case titleKey == "interrupt":
					obj, trailing := splitLeadingJSONObject(e.Text)
					msg := runtimeEventMessage(obj, trailing)
					title, prev := splitNavHeadlineAndPreview(msg, s.tr("Interrupt"))
					markers = append(markers, chatNavMarker{
						listIndex: i,
						rowKey:    lr.key,
						kind:      navMarkerInterrupted,
						title:     title,
						preview:   prev,
					})

				case titleKey == "ratelimit":
					obj, trailing := splitLeadingJSONObject(e.Text)
					used := jsonInt64Field(obj, "usedPercent")
					depleted := jsonBoolField(obj, "depleted")
					if strings.EqualFold(e.Status, "failed") || used >= 100 || depleted {
						msg := runtimeEventMessage(obj, trailing)
						title, prev := splitNavHeadlineAndPreview(msg, s.tr("Rate limit reached"))
						markers = append(markers, chatNavMarker{
							listIndex: i,
							rowKey:    lr.key,
							kind:      navMarkerError,
							title:     title,
							preview:   prev,
						})
					}

				case titleKey == "error" || (strings.EqualFold(e.Status, "failed") && titleKey != "retry"):
					obj, trailing := splitLeadingJSONObject(e.Text)
					msg := runtimeEventMessage(obj, trailing)
					title, prev := splitNavHeadlineAndPreview(msg, s.tr("Runtime error"))
					markers = append(markers, chatNavMarker{
						listIndex: i,
						rowKey:    lr.key,
						kind:      navMarkerError,
						title:     title,
						preview:   prev,
					})
				}
			}
		}
	}

	tailIdx := max(0, len(rows)-1)
	for _, a := range asyncAsks {
		if a.ID != "" && seenAsyncIDs[a.ID] {
			continue
		}
		title, prev := extractAsyncQuestionNavText(s, a)
		markers = append(markers, chatNavMarker{
			listIndex:   tailIdx,
			rowKey:      "pending-async/" + a.ID,
			kind:        navMarkerWaiting,
			title:       title,
			preview:     prev,
			pending:     true,
			scrollToEnd: true,
		})
	}
	for _, ap := range approvals {
		title, prev := extractApprovalNavText(s, ap)
		markers = append(markers, chatNavMarker{
			listIndex:   tailIdx,
			rowKey:      "pending-approval/" + ap.ID,
			kind:        navMarkerWaiting,
			title:       title,
			preview:     prev,
			pending:     true,
			scrollToEnd: true,
		})
	}
	return markers
}

func extractUserNavText(s *desktop, e domain.Entry) (string, string) {
	raw := strings.TrimSpace(e.Text)
	if pm, ok := domain.ParsePeerMessage(raw); ok {
		body := strings.TrimSpace(pm.Body)
		if body == "" {
			body = strings.TrimSpace(pm.SenderTitle)
		}
		return splitNavHeadlineAndPreview(body, s.tr("User message"))
	}
	if raw == "" && len(e.Attachments) > 0 {
		first := strings.TrimSpace(e.Attachments[0].Name)
		if first == "" {
			first = s.tr("Attachment")
		}
		if len(e.Attachments) > 1 {
			return fmt.Sprintf("%s (+%d)", truncateInline(first, 48), len(e.Attachments)-1), ""
		}
		return truncateInline(first, 56), ""
	}
	fallback := s.tr("User message")
	if e.Kind == "steer" {
		fallback = s.tr("Steering message")
	}
	return splitNavHeadlineAndPreview(raw, fallback)
}

func extractAsyncQuestionNavText(s *desktop, e domain.Entry) (string, string) {
	if qs, ok := parseAsyncUserInputEvent(e); ok && len(qs) > 0 {
		title := truncateInline(strings.TrimSpace(qs[0].Question), 64)
		if title == "" {
			title = truncateInline(strings.TrimSpace(qs[0].Header), 64)
		}
		if title == "" {
			title = s.tr("Waiting for input")
		}
		var extras []string
		if len(qs) > 1 {
			for _, q := range qs[1:] {
				if txt := strings.TrimSpace(q.Question); txt != "" {
					extras = append(extras, truncateInline(txt, 72))
				}
				if len(extras) >= 2 {
					break
				}
			}
		} else if len(qs[0].Options) > 0 {
			var opts []string
			for _, o := range qs[0].Options {
				if lbl := strings.TrimSpace(o.Label); lbl != "" {
					opts = append(opts, lbl)
				}
				if len(opts) >= 3 {
					break
				}
			}
			if len(opts) > 0 {
				extras = append(extras, strings.Join(opts, " · "))
			}
		}
		return title, strings.Join(extras, "\n")
	}
	return splitNavHeadlineAndPreview(e.Text, s.tr("Waiting for input"))
}

func extractApprovalNavText(s *desktop, ap domain.Approval) (string, string) {
	if ap.Method == "item/tool/requestUserInput" {
		if qs, ok := parseAsyncUserInputEvent(domain.Entry{Kind: "event", Title: "async_user_input", Text: ap.Summary}); ok && len(qs) > 0 {
			return extractAsyncQuestionNavText(s, domain.Entry{Kind: "event", Title: "async_user_input", Text: ap.Summary})
		}
	}
	raw := strings.TrimSpace(ap.Summary)
	if raw == "" {
		raw = strings.TrimSpace(ap.Method)
	}
	return splitNavHeadlineAndPreview(raw, s.tr("Waiting for approval"))
}

func splitNavHeadlineAndPreview(raw, fallback string) (string, string) {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	var cleaned []string
	for _, line := range lines {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			continue
		}
		cleaned = append(cleaned, trimmed)
		if len(cleaned) >= 4 {
			break
		}
	}
	if len(cleaned) == 0 {
		return fallback, ""
	}
	title := truncateInline(cleaned[0], 68)
	if len(cleaned) == 1 {
		// If the single line is long, spill the tail into the muted preview line.
		runes := []rune(cleaned[0])
		if len(runes) > 36 {
			title = truncateInline(cleaned[0], 36)
			rest := strings.TrimSpace(string(runes[36:]))
			return title, truncateInline(rest, 140)
		}
		return title, ""
	}
	rest := strings.Join(cleaned[1:], "\n")
	return title, truncateInline(rest, 160)
}

// navRailSlot maps a visual tick slot on the rail back to its underlying marker index.
type navRailSlot struct {
	markerIdx int
	y         float32 // relative to rail top
}

// navRailGeom holds pure layout geometry for the desktop conversation navigation rail.
type navRailGeom struct {
	visible    bool
	narrow     bool
	left       float32
	top        float32
	width      float32
	height     float32
	padY       float32
	slotStep   float32
	availTop   float32
	availBot   float32
	stageW     float32
	baseTickW  float32
	activeW    float32
	hoverPeakW float32
	slots      []navRailSlot
}

func sameNavRailGeom(a, b navRailGeom) bool {
	return a.visible == b.visible &&
		a.narrow == b.narrow &&
		a.left == b.left &&
		a.top == b.top &&
		a.width == b.width &&
		a.height == b.height &&
		a.padY == b.padY &&
		a.slotStep == b.slotStep &&
		a.availTop == b.availTop &&
		a.availBot == b.availBot &&
		a.stageW == b.stageW &&
		a.baseTickW == b.baseTickW &&
		a.activeW == b.activeW &&
		a.hoverPeakW == b.hoverPeakW &&
		slices.Equal(a.slots, b.slots)
}

// computeNavRailGeom computes deterministic layout for the ChatGPT-style vertical
// navigation rail, adapting cleanly to narrow windows, short chats, and 100+ turn logs.
func computeNavRailGeom(stageW, stageH, topPad, bottomInset, maxY float32, markers []chatNavMarker, activeIdx int) navRailGeom {
	const (
		minStageW float32 = 260
		minAvailH float32 = 96
		padY      float32 = 8
		slotStep  float32 = 8.5
	)
	availTop := topPad + 10
	availBot := max(availTop, stageH-bottomInset-14)
	availH := availBot - availTop
	if stageW < minStageW || availH < minAvailH {
		return navRailGeom{}
	}
	// Hide cleanly on short unscrollable conversations with fewer than 2 key messages.
	if len(markers) < 2 && maxY <= 60 {
		return navRailGeom{}
	}
	// Also skip empty marker sets unless there is genuine scroll length to scrub.
	if len(markers) == 0 && maxY <= 120 {
		return navRailGeom{}
	}

	narrow := stageW < 840
	left := float32(10)
	width := float32(24)
	baseTickW := float32(4.5)
	activeW := float32(14)
	hoverPeakW := float32(19)
	if narrow {
		left = 4
		width = 18
		baseTickW = 4
		activeW = 11
		hoverPeakW = 15
	}

	maxRailH := min(availH, max(float32(120), availH*0.68))
	maxSlots := max(3, int((maxRailH-2*padY)/slotStep)+1)
	selected := sampleNavMarkerIndices(markers, maxSlots, activeIdx)

	var railH float32
	var actualStep float32 = slotStep
	if len(selected) >= 2 {
		railH = float32(len(selected)-1)*slotStep + 2*padY
		if railH > maxRailH {
			railH = maxRailH
		}
		actualStep = (railH - 2*padY) / float32(len(selected)-1)
	} else {
		railH = min(maxRailH, max(float32(72), min(float32(148), availH*0.36)))
	}

	slots := make([]navRailSlot, len(selected))
	for i, mIdx := range selected {
		var sy float32
		if len(selected) == 1 {
			sy = railH * 0.5
		} else {
			sy = padY + float32(i)*actualStep
		}
		slots[i] = navRailSlot{markerIdx: mIdx, y: sy}
	}

	top := availTop + max(float32(0), (availH-railH)/2)
	return navRailGeom{
		visible:    true,
		narrow:     narrow,
		left:       left,
		top:        top,
		width:      width,
		height:     railH,
		padY:       padY,
		slotStep:   max(float32(6), actualStep),
		availTop:   availTop,
		availBot:   availBot,
		stageW:     stageW,
		baseTickW:  baseTickW,
		activeW:    activeW,
		hoverPeakW: hoverPeakW,
		slots:      slots,
	}
}

// sampleNavMarkerIndices selects up to maxSlots markers in chronological order,
// preserving the endpoints, active marker, and priority (error/interrupted/waiting) markers.
func sampleNavMarkerIndices(markers []chatNavMarker, maxSlots, activeIdx int) []int {
	n := len(markers)
	if n == 0 || maxSlots <= 0 {
		return nil
	}
	if n <= maxSlots {
		out := make([]int, n)
		for i := range out {
			out[i] = i
		}
		return out
	}

	picked := make(map[int]bool, maxSlots)
	add := func(idx int) {
		if idx >= 0 && idx < n && !picked[idx] && len(picked) < maxSlots {
			picked[idx] = true
		}
	}
	add(0)
	add(n - 1)
	if activeIdx >= 0 && activeIdx < n {
		add(activeIdx)
	}
	// Reserve priority markers (errors, interruptions, waiting-for-input).
	for i := range markers {
		if markers[i].isPriority() {
			add(i)
		}
	}
	// Fill remaining slots evenly across the full range.
	if rem := maxSlots - len(picked); rem > 0 {
		for k := 1; k <= maxSlots && len(picked) < maxSlots; k++ {
			idx := int(math.Round(float64(k) * float64(n-1) / float64(maxSlots+1)))
			add(idx)
		}
		for i := 0; i < n && len(picked) < maxSlots; i++ {
			add(i)
		}
	}

	out := make([]int, 0, len(picked))
	for idx := range picked {
		out = append(out, idx)
	}
	slices.Sort(out)
	return out
}

// resolveActiveNavMarker picks the key message corresponding to the viewport's
// current visible row window and scroll offset.
func resolveActiveNavMarker(markers []chatNavMarker, first, last, totalRows int, y, maxY float32, preferredIdx int) int {
	n := len(markers)
	if n == 0 {
		return -1
	}
	if preferredIdx >= 0 && preferredIdx < n {
		m := markers[preferredIdx]
		if m.scrollToEnd && (maxY <= 0.5 || maxY-y <= 16) {
			return preferredIdx
		}
		if !m.scrollToEnd && m.listIndex >= first && m.listIndex < last {
			return preferredIdx
		}
	}
	if maxY > 0.5 && maxY-y <= 12 {
		return n - 1
	}
	if y <= 2 {
		return 0
	}
	// Prefer a marker visibly sitting near the top half of the viewport.
	mid := first + max(1, (last-first)/2)
	for i, m := range markers {
		if !m.scrollToEnd && m.listIndex >= first && m.listIndex < mid {
			return i
		}
	}
	// Otherwise stay anchored on the turn currently being read (last marker at or above top).
	best := 0
	for i, m := range markers {
		if !m.scrollToEnd && m.listIndex <= first {
			best = i
		}
	}
	if best == 0 && totalRows > 0 && last >= totalRows {
		return n - 1
	}
	return best
}

// navTickWidth computes the ChatGPT dock-style Gaussian bell-curve width for a tick.
func navTickWidth(tickY, focusY, slotStep, baseW, peakW float32, hovered bool) float32 {
	if slotStep < 1 {
		slotStep = 8.5
	}
	sigma := float64(1.6)
	if hovered {
		sigma = 2.0
	}
	d := float64(absF32(tickY-focusY)) / float64(slotStep)
	influence := float32(math.Exp(-(d * d) / (2 * sigma * sigma)))
	return baseW + (peakW-baseW)*influence
}

func (g navRailGeom) slotAtY(localY float32) int {
	if len(g.slots) == 0 {
		return -1
	}
	best := 0
	bestDist := absF32(localY - g.slots[0].y)
	for i := 1; i < len(g.slots); i++ {
		if d := absF32(localY - g.slots[i].y); d < bestDist {
			best, bestDist = i, d
		}
	}
	return best
}

func (g navRailGeom) fractionAtY(localY float32) float32 {
	trackH := g.height - 2*g.padY
	if trackH <= 1 {
		return 0
	}
	return clamp01((localY - g.padY) / trackH)
}

func (g navRailGeom) markerForDragY(localY float32, markerCount int) int {
	if markerCount <= 0 {
		return -1
	}
	if markerCount == 1 {
		return 0
	}
	// When all markers fit directly on the rail, snap to the exact slot under pointer.
	if len(g.slots) == markerCount {
		if sIdx := g.slotAtY(localY); sIdx >= 0 {
			return g.slots[sIdx].markerIdx
		}
	}
	// When sampled (very long chats), map continuously across all 0..markerCount-1.
	frac := g.fractionAtY(localY)
	return min(markerCount-1, max(0, int(math.Round(float64(frac)*float64(markerCount-1)))))
}

func (g navRailGeom) yForMarker(markerIdx, markerCount int) float32 {
	for _, sl := range g.slots {
		if sl.markerIdx == markerIdx {
			return sl.y
		}
	}
	trackH := max(float32(1), g.height-2*g.padY)
	if markerCount <= 1 {
		return g.height * 0.5
	}
	return g.padY + trackH*clamp01(float32(markerIdx)/float32(markerCount-1))
}

// chatTimelineNavigator renders the ChatGPT-style floating scroll-position track
// and key-message tick rail on the left edge of the conversation stage, with
// dock-style hover magnification, a floating preview card, click-to-jump,
// drag-to-scrub, and keyboard navigation.
func (s *desktop) chatTimelineNavigator(
	id string,
	v *sessionView,
	list *ui.ListElement[chatTimelineItem, string],
	markersSig *ui.Signal[[]chatNavMarker],
	listSize ui.Reader[ui.Size],
	topPad func() float32,
	bottomInset func() float32,
) {
	c := ui.Current()
	rx, vrx := s.rxInit(), v.rxInit()

	hovered := ui.NewSignal(false)
	dragging := ui.NewSignal(false)
	pointerY := ui.NewSignal[float32](-1)
	preferredIdx := ui.NewSignal(-1)
	hoverMarkerIdx := ui.NewSignal(-1)

	var (
		dragStartY        float32
		dragMoved         bool
		cancelHighlightFn func()
		lastJumpAt        time.Time
	)
	ui.OnCleanup(func() {
		if cancelHighlightFn != nil {
			cancelHighlightFn()
			cancelHighlightFn = nil
		}
	})

	// Clear any clicked-marker pin once the user manually scrolls after a jump settles.
	ui.Watch(v.timelineScroll.Y, func(y, prev float32) {
		if absF32(y-prev) <= 2 {
			return
		}
		if dragging.Peek() || v.timelineScroll.Scrolling() {
			return
		}
		if !lastJumpAt.IsZero() && c.Now().Sub(lastJumpAt) < 380*time.Millisecond {
			return
		}
		if preferredIdx.Peek() >= 0 {
			preferredIdx.Set(-1)
		}
	})

	triggerHighlight := func(rowKey string) {
		if cancelHighlightFn != nil {
			cancelHighlightFn()
			cancelHighlightFn = nil
		}
		if rowKey == "" {
			vrx.navHighlightKey.Set("")
			return
		}
		vrx.navHighlightKey.Set(rowKey)
		cancelHighlightFn = c.After(1150*time.Millisecond, func() {
			if vrx.navHighlightKey.Peek() == rowKey {
				vrx.navHighlightKey.Set("")
			}
		})
	}

	jumpToMarker := func(idx int, animate bool) {
		markers := markersSig.Peek()
		if idx < 0 || idx >= len(markers) {
			return
		}
		m := markers[idx]
		preferredIdx.Set(idx)
		lastJumpAt = c.Now()
		if m.scrollToEnd {
			v.scrollTimelineToEnd()
			triggerHighlight("")
			return
		}
		v.listPinnedEnd = false
		list.HoldPlace()
		if animate && !s.reduceMotionPeek() {
			list.ScrollTo(m.listIndex, style.Start, ui.Animation{Duration: 220 * time.Millisecond, Ease: easeOutCubic})
		} else {
			list.ScrollTo(m.listIndex, style.Start)
		}
		triggerHighlight(m.rowKey)
	}

	stepMarker := func(delta int) {
		markers := markersSig.Peek()
		if len(markers) == 0 {
			return
		}
		first, last := list.Visible()
		cur := resolveActiveNavMarker(markers, first, last, v.timelineCount, v.timelineScroll.Y(), v.timelineScroll.MaxY(), preferredIdx.Peek())
		next := cur + delta
		if next < 0 {
			next = 0
		}
		if next >= len(markers) {
			next = len(markers) - 1
		}
		jumpToMarker(next, true)
	}

	canHandleNavShortcut := func() bool {
		return rx.selected.Peek() == id && !rx.settings.Peek() && !rx.cliMode.Peek() && !rx.paletteOpen.Peek() && !rx.composingNew.Peek()
	}
	ui.Shortcut(ui.Cmd|ui.Alt, ui.KeyUp, func() {
		if canHandleNavShortcut() {
			stepMarker(-1)
		}
	})
	ui.Shortcut(ui.Cmd|ui.Alt, ui.KeyDown, func() {
		if canHandleNavShortcut() {
			stepMarker(1)
		}
	})

	type navViewState struct {
		geom      navRailGeom
		markers   []chatNavMarker
		activeIdx int
		scrollY   float32
		maxY      float32
		viewH     float32
		progress  float32
	}

	navState := ui.NewMemoFunc(func() navViewState {
		sz := listSize.Get()
		y := v.timelineScroll.Y()
		maxY := v.timelineScroll.MaxY()
		markers := markersSig.Get()
		pref := preferredIdx.Get()
		first, last := list.Visible()
		activeIdx := resolveActiveNavMarker(markers, first, last, v.timelineCount, y, maxY, pref)
		geom := computeNavRailGeom(sz.Width, sz.Height, topPad(), bottomInset(), maxY, markers, activeIdx)
		prog := float32(0)
		if maxY > 0.5 {
			prog = clamp01(y / maxY)
		} else if len(markers) > 1 && activeIdx >= 0 {
			prog = clamp01(float32(activeIdx) / float32(len(markers)-1))
		}
		return navViewState{
			geom:      geom,
			markers:   markers,
			activeIdx: activeIdx,
			scrollY:   y,
			maxY:      maxY,
			viewH:     max(float32(0), sz.Height-topPad()-bottomInset()),
			progress:  prog,
		}
	}, nil)

	// Separate memo with strict structural equality so normal scrolling NEVER
	// dirties layout on the rail's Left/Top/Width/Height (preserving 500Hz GPU partial redraw).
	geomMemo := ui.NewMemoFunc(func() navRailGeom {
		return navState.Get().geom
	}, sameNavRailGeom)

	// Paint the rail's ticks and progress spine inside list.DrawOver so normal
	// scrolling updates them in the EXACT same paint pass as the list (zero second
	// pass, preserving 500Hz GPU partial redraws). Hover/drag/theme/marker changes
	// explicitly repaint the list.
	ui.Effect(func() {
		_ = geomMemo.Get()
		_ = markersSig.Get()
		_ = preferredIdx.Get()
		_ = hovered.Get()
		_ = dragging.Get()
		_ = pointerY.Get()
		_ = hoverMarkerIdx.Get()
		_ = s.pal()
		list.Repaint()
	})

	list.DrawOver(func(pt *ui.Painter, listRect ui.Rect) {
		g := geomMemo.Peek()
		if !g.visible || listRect.W <= 0 || listRect.H <= 0 {
			return
		}
		markers := markersSig.Peek()
		y := ui.Untrack(v.timelineScroll.Y)
		maxY := ui.Untrack(v.timelineScroll.MaxY)
		first, last := list.Visible()
		activeIdx := resolveActiveNavMarker(markers, first, last, v.timelineCount, y, maxY, preferredIdx.Peek())
		viewH := max(float32(0), listRect.H-ui.Untrack(topPad)-ui.Untrack(bottomInset))
		prog := float32(0)
		if maxY > 0.5 {
			prog = clamp01(y / maxY)
		} else if len(markers) > 1 && activeIdx >= 0 {
			prog = clamp01(float32(activeIdx) / float32(len(markers)-1))
		}
		r := ui.Rect{
			X: listRect.X + g.left,
			Y: listRect.Y + g.top,
			W: g.width,
			H: g.height,
		}
		p := s.palPeek()
		isHover := hovered.Peek() || dragging.Peek()
		isDrag := dragging.Peek()

		// 1. Minimal vertical scroll thumb ONLY when there are no key-message ticks
		// (long pure-assistant stream fallback). When key ticks exist, render only
		// the clean ChatGPT-style hairline dash stack without an extra vertical bar.
		if len(g.slots) == 0 {
			if maxY > 24 {
				trackX := r.X + 2
				trackTop := r.Y + g.padY
				trackH := max(float32(12), r.H-2*g.padY)
				trackAlpha := float32(0.20)
				if isHover {
					trackAlpha = 0.36
				}
				pt.Fill(ui.Rect{X: trackX, Y: trackTop, W: 2, H: trackH}, p.BorderStrong.Alpha(trackAlpha), 1)

				totalH := maxY + max(viewH, 1)
				thumbRatio := clampF32(viewH/totalH, 0.12, 1.0)
				thumbH := max(float32(10), trackH*thumbRatio)
				thumbY := trackTop + (trackH-thumbH)*prog
				thumbCol := p.TextMuted.Alpha(0.55)
				if isDrag {
					thumbCol = p.Accent
				} else if isHover {
					thumbCol = p.Text.Alpha(0.78)
				}
				pt.Fill(ui.Rect{X: trackX, Y: thumbY, W: 2, H: thumbH}, thumbCol, 1)
			}
			return
		}

		// 2. ChatGPT-style horizontal key-message hairline ticks with bell-curve magnification.
		tickX := r.X + 2
		focusY := float32(-1)
		focusedMarker := activeIdx
		if isHover && pointerY.Peek() >= 0 {
			focusY = pointerY.Peek()
			if hm := hoverMarkerIdx.Peek(); hm >= 0 {
				focusedMarker = hm
			}
		} else if maxY > 24 && len(g.slots) >= 2 {
			focusY = g.padY + (g.height-2*g.padY)*prog
		} else if activeIdx >= 0 {
			focusY = g.yForMarker(activeIdx, len(markers))
		}

		peakW := g.activeW
		if isHover {
			peakW = g.hoverPeakW
		}
		maxAllowedW := max(float32(5), r.W-(tickX-r.X)-1)
		if peakW > maxAllowedW {
			peakW = maxAllowedW
		}

		// Clip to the compact rail bounds so all changed ticks coalesce into at
		// most one tiny damage rect in scene.Differ even on ultrawide single-pane scrolls.
		pt.Clip(r, 0, func() {
			for _, sl := range g.slots {
				if sl.markerIdx < 0 || sl.markerIdx >= len(markers) {
					continue
				}
				m := markers[sl.markerIdx]
				isActive := sl.markerIdx == activeIdx
				isFocused := isHover && sl.markerIdx == focusedMarker

				tw := g.baseTickW
				if focusY >= 0 {
					tw = navTickWidth(sl.y, focusY, g.slotStep, g.baseTickW, peakW, isHover)
				}
				if isFocused {
					tw = peakW
				} else if isActive && !isHover {
					tw = min(maxAllowedW, g.activeW)
				}
				if m.isPriority() && tw < g.baseTickW+2 {
					tw = min(maxAllowedW, g.baseTickW+2)
				}

				th := float32(1.25)
				if isFocused {
					th = 1.9
				} else if isActive {
					th = 1.7
				} else if m.isPriority() {
					th = 1.5
				}

				col := m.kind.color(p, isActive || isFocused)
				if isHover && !isFocused && !isActive && !m.isPriority() {
					if p.Dark {
						col = p.TextMuted.Alpha(0.52)
					} else {
						col = p.TextMuted.Alpha(0.46)
					}
				}
				pt.Fill(ui.Rect{
					X: tickX,
					Y: r.Y + sl.y - th/2,
					W: tw,
					H: th,
				}, col, th/2)
			}
		})
	})

	ui.Show(func() bool { return geomMemo.Get().visible }, func() {
		railLabel := func() string {
			st := navState.Get()
			pct := int(math.Round(float64(st.progress) * 100))
			if len(st.markers) > 0 && st.activeIdx >= 0 {
				return fmt.Sprintf("%s · %d/%d · %d%%", s.tr("Conversation navigator"), st.activeIdx+1, len(st.markers), pct)
			}
			return fmt.Sprintf("%s · %d%%", s.tr("Conversation navigator"), pct)
		}

		updatePointerFocus := func(localY float32) int {
			st := navState.Peek()
			g := st.geom
			clampedY := clampF32(localY, 0, g.height)
			pointerY.Set(clampedY)
			if len(st.markers) == 0 {
				hoverMarkerIdx.Set(-1)
				return -1
			}
			var mIdx int
			if dragging.Peek() {
				mIdx = g.markerForDragY(clampedY, len(st.markers))
			} else if sl := g.slotAtY(clampedY); sl >= 0 {
				mIdx = g.slots[sl].markerIdx
			} else {
				mIdx = -1
			}
			hoverMarkerIdx.Set(mIdx)
			return mIdx
		}

		scrubToLocalY := func(localY float32) {
			st := navState.Peek()
			g := st.geom
			mIdx := updatePointerFocus(localY)
			frac := g.fractionAtY(clampF32(localY, 0, g.height))
			if st.maxY > 0.5 {
				v.listPinnedEnd = frac >= 0.995
				list.HoldPlace()
				preferredIdx.Set(-1)
				if frac >= 0.995 {
					v.scrollTimelineToEnd()
				} else {
					v.timelineScroll.ScrollTo(0, frac*st.maxY)
				}
			} else if mIdx >= 0 {
				jumpToMarker(mIdx, false)
			}
		}

		rail := ui.Box().Key(id+"/chat-nav-rail").Label(railLabel).Focusable().Style(
			style.Position(style.Absolute),
			style.Left(func() float32 { return geomMemo.Get().left }),
			style.Top(func() float32 { return geomMemo.Get().top }),
			style.Width(func() float32 { return geomMemo.Get().width }),
			style.Height(func() float32 { return geomMemo.Get().height }),
			style.ZIndex(2),
			style.Cursor(style.CursorPointer),
		)

		rail.OnHover(func(in bool) {
			hovered.Set(in)
			if !in && !dragging.Peek() {
				pointerY.Set(-1)
				hoverMarkerIdx.Set(-1)
			}
		}).OnPointerMove(func(_, y float32) {
			if !hovered.Peek() {
				hovered.Set(true)
			}
			updatePointerFocus(y)
		}).OnPointer(func(ev ui.PointerEvent) {
			switch ev.Kind {
			case ui.PointerPress:
				if ev.Button != 0 {
					return
				}
				dragging.Set(true)
				hovered.Set(true)
				dragStartY = ev.Y
				dragMoved = false
				mIdx := updatePointerFocus(ev.Y)
				if mIdx >= 0 && len(navState.Peek().markers) > 0 {
					st := navState.Peek()
					if len(st.markers) == 0 && st.maxY > 0.5 {
						scrubToLocalY(ev.Y)
					}
				} else if navState.Peek().maxY > 0.5 {
					scrubToLocalY(ev.Y)
				}
			case ui.PointerMove:
				if !dragging.Peek() || ev.Button != 0 {
					return
				}
				if !dragMoved && absF32(ev.Y-dragStartY) >= 4 {
					dragMoved = true
				}
				if dragMoved {
					scrubToLocalY(ev.Y)
				} else {
					updatePointerFocus(ev.Y)
				}
			case ui.PointerRelease:
				if !dragging.Peek() {
					return
				}
				wasDrag := dragMoved
				dragging.Set(false)
				dragMoved = false
				mIdx := updatePointerFocus(ev.Y)
				if !wasDrag {
					if mIdx >= 0 {
						jumpToMarker(mIdx, true)
					} else if navState.Peek().maxY > 0.5 {
						scrubToLocalY(ev.Y)
					}
				} else if mIdx >= 0 {
					st := navState.Peek()
					if mIdx == len(st.markers)-1 && st.geom.fractionAtY(ev.Y) >= 0.98 {
						v.scrollTimelineToEnd()
					}
				}
				if !hovered.Peek() {
					pointerY.Set(-1)
					hoverMarkerIdx.Set(-1)
				}
			case ui.PointerCancel:
				dragging.Set(false)
				dragMoved = false
				if !hovered.Peek() {
					pointerY.Set(-1)
					hoverMarkerIdx.Set(-1)
				}
			}
		}).OnKey(func(ev ui.KeyEvent) bool {
			markers := markersSig.Peek()
			switch ev.Key {
			case ui.KeyUp:
				stepMarker(-1)
				return true
			case ui.KeyDown:
				stepMarker(1)
				return true
			case ui.KeyHome:
				if len(markers) > 0 {
					jumpToMarker(0, true)
				} else {
					list.HoldPlace()
					v.timelineScroll.ScrollTo(0, 0)
				}
				return true
			case ui.KeyEnd:
				v.scrollTimelineToEnd()
				if len(markers) > 0 {
					preferredIdx.Set(len(markers) - 1)
				}
				return true
			case ui.KeyEnter, ui.KeySpace:
				if idx := hoverMarkerIdx.Peek(); idx >= 0 {
					jumpToMarker(idx, true)
					return true
				}
			}
			return false
		})

		// 3. Floating ChatGPT-style preview card (mounted ONLY while hovered or dragging
		// so idle / normal 500Hz scrolling pays zero backdrop-glass cost).
		showPreview := func() bool {
			return (hovered.Get() || dragging.Get()) && pointerY.Get() >= 0
		}
		ui.Show(showPreview, func() {
			cardW := func() float32 {
				g := geomMemo.Get()
				cardLeft := g.left + g.width + 6
				return min(float32(252), max(float32(160), g.stageW-cardLeft-16))
			}
			cardLeft := func() float32 {
				g := geomMemo.Get()
				return g.left + g.width + 6
			}
			cardTop := func() float32 {
				g := geomMemo.Get()
				py := pointerY.Get()
				if py < 0 {
					py = g.height * 0.5
				}
				ideal := g.top + py - 34
				maxTop := max(g.availTop, g.availBot-118)
				return clampF32(ideal, g.availTop, maxTop)
			}

			card := ui.Column().Key(id+"/chat-nav-preview").Style(
				style.Position(style.Absolute),
				style.Left(cardLeft),
				style.Top(cardTop),
				style.Width(cardW),
				style.Padding(10, 12),
				style.Gap(5),
				style.Radius(14),
				style.BorderWidth(1),
				style.ZIndex(3),
				s.palStyle(func(p palette) style.Attr {
					shadow := style.RGBA(15, 23, 42, 0.13)
					if p.Dark {
						shadow = style.RGBA(0, 0, 0, 0.44)
					}
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{Y: 6, Blur: 20, Color: shadow}),
					)
				}),
			).IgnoreInput(true)

			card.MaterialFunc(func() ui.Material {
				p := s.pal()
				base := style.Hex("#FFFFFF")
				if p.Dark {
					base = p.SurfaceRaised
				}
				return translucentGlassMaterial(p, base, 0.94, 0.92)
			})

			card.Children(func() {
				type previewPayload struct {
					hasMarker bool
					kind      chatNavMarkerKind
					typeLabel string
					title     string
					preview   string
					posLabel  string
					pending   bool
				}
				payload := ui.NewMemoFunc(func() previewPayload {
					_ = rx.language.Get()
					st := navState.Get()
					idx := hoverMarkerIdx.Get()
					pct := int(math.Round(float64(st.progress) * 100))
					if dragging.Get() && pointerY.Get() >= 0 && st.maxY > 0.5 {
						pct = int(math.Round(float64(st.geom.fractionAtY(pointerY.Get())) * 100))
					}
					if idx >= 0 && idx < len(st.markers) {
						m := st.markers[idx]
						return previewPayload{
							hasMarker: true,
							kind:      m.kind,
							typeLabel: m.kind.label(s),
							title:     m.title,
							preview:   m.preview,
							posLabel:  fmt.Sprintf("%d / %d · %d%%", idx+1, len(st.markers), pct),
							pending:   m.pending,
						}
					}
					return previewPayload{
						hasMarker: false,
						typeLabel: s.tr("Conversation position"),
						title:     fmt.Sprintf("%d%%", pct),
						posLabel:  fmt.Sprintf("%d%%", pct),
					}
				}, nil)

				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
					ui.Box().Style(
						style.Width(6), style.Height(6), style.Radius(3), style.NoShrink(true),
						style.Background(func() style.Color {
							p := s.pal()
							pl := payload.Get()
							if !pl.hasMarker {
								return p.TextMuted
							}
							return pl.kind.color(p, true)
						}),
					)
					ui.Text(func() string {
						pl := payload.Get()
						if pl.pending {
							return pl.typeLabel + " · " + s.tr("Pending")
						}
						return pl.typeLabel
					}).Style(
						style.FontSize(11), style.FontWeight(560),
						style.TextColor(func() style.Color {
							p := s.pal()
							pl := payload.Get()
							if pl.hasMarker && pl.kind.isPriority() {
								return pl.kind.color(p, true)
							}
							return p.TextMuted
						}),
						style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
					)
					ui.Text(func() string { return payload.Get().posLabel }).Style(
						style.FontFeatures("tnum"), style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true), style.NoShrink(true),
					)
				})

				ui.Text(func() string { return payload.Get().title }).Style(
					style.FontSize(13), style.FontWeight(620), style.LineHeight(1.38),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					style.MaxLines(2), style.Ellipsis("…"),
				)

				ui.Show(func() bool { return payload.Get().preview != "" }, func() {
					ui.Text(func() string { return payload.Get().preview }).Style(
						style.FontSize(12), style.LineHeight(1.42),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.MaxLines(3), style.Ellipsis("…"),
					)
				})
			})
		})
	})
}

// isNavSelfHighlightedRow reports whether a timeline row paints its arrival
// highlight directly on its own message bubble (input / steer / peer bubbles)
// rather than across the full chat-lane wrapper.
func isNavSelfHighlightedRow(row timelineListRow) bool {
	if row.kind != timelineListContent || row.model == nil || row.folded || row.inSegment {
		return false
	}
	if row.model.kind != timelineRowEntry {
		return false
	}
	k := row.model.entry.Kind
	return k == "input" || k == "steer"
}

// attachNavRowHighlight paints a layout-neutral arrival highlight strictly
// inside wrap's bounds for full-width timeline rows (errors, interruptions,
// waiting prompts, and turn headers).
func (s *desktop) attachNavRowHighlight(v *sessionView, wrap ui.Element, rowKey string) {
	if v == nil || rowKey == "" {
		return
	}
	vrx := v.rxInit()
	prevActive := false
	ui.Effect(func() {
		active := vrx.navHighlightSel.Is(rowKey)
		if active {
			_ = s.pal()
		}
		if active || prevActive {
			wrap.Repaint()
			prevActive = active
		}
	})
	wrap.Draw(func(pt *ui.Painter, r ui.Rect) {
		if vrx.navHighlightKey.Peek() != rowKey || r.W <= 2 || r.H <= 2 {
			return
		}
		p := s.palPeek()
		hlCol := p.Accent
		bgAlpha := float32(0.62)
		borderAlpha := float32(0.55)
		if p.Dark {
			bgAlpha = 0.50
			borderAlpha = 0.65
		}
		if p.Mono {
			hlCol = p.Text
			bgAlpha = 0.35
			borderAlpha = 0.50
		}
		rad := min(float32(10), min(r.W, r.H)*0.45)
		pt.Fill(r, p.AccentSurface.Alpha(bgAlpha), rad)
		pt.Border(r, hlCol.Alpha(borderAlpha), 1.25, rad)
		barH := max(float32(0), r.H-8)
		if barH >= 6 {
			pt.Fill(ui.Rect{X: r.X + 2, Y: r.Y + 4, W: 3, H: barH}, hlCol.Alpha(0.90), 1.5)
		}
	})
}

// paintNavBubbleHighlight draws a full-perimeter arrival highlight strictly
// inside a message bubble's exact rounded contour so all four edges and corners
// stay completely covered and unclipped even against chatLane's ClipX edge.
func paintNavBubbleHighlight(pt *ui.Painter, r ui.Rect, p palette, radii [4]float32) {
	if r.W <= 2 || r.H <= 2 {
		return
	}
	hlCol := p.Accent
	if p.Mono {
		hlCol = p.Text
	}
	fillAlpha := float32(0.11)
	insetAlpha := float32(0.24)
	borderAlpha := float32(0.90)
	if p.Dark {
		fillAlpha = 0.16
		insetAlpha = 0.34
		borderAlpha = 0.94
	}
	uniform := radii[0] == radii[1] && radii[1] == radii[2] && radii[2] == radii[3]
	if uniform {
		rad := min(radii[0], min(r.W, r.H)*0.5)
		pt.Fill(r, hlCol.Alpha(fillAlpha), rad)
		pt.InsetShadow(r, rad, 0, 0, 12, 1, hlCol.Alpha(insetAlpha))
		pt.Border(r, hlCol.Alpha(borderAlpha), 2, rad)
		return
	}
	pt.FillRadii(r, radii, hlCol.Alpha(fillAlpha))
	inset := ui.Rect{X: r.X + 1, Y: r.Y + 1, W: max(0, r.W-2), H: max(0, r.H-2)}
	inRad := [4]float32{
		max(0, radii[0]-1),
		max(0, radii[1]-1),
		max(0, radii[2]-1),
		max(0, radii[3]-1),
	}
	pt.StrokePath(roundedRectRadiiPath(inset, inRad), 2, hlCol.Alpha(borderAlpha))
}

func roundedRectRadiiPath(r ui.Rect, rad [4]float32) *ui.Path {
	maxR := min(r.W, r.H) * 0.5
	tl := clampF32(rad[0], 0, maxR)
	tr := clampF32(rad[1], 0, maxR)
	br := clampF32(rad[2], 0, maxR)
	bl := clampF32(rad[3], 0, maxR)
	const k = float32(0.55228475)
	x0, y0, x1, y1 := r.X, r.Y, r.X+r.W, r.Y+r.H
	var path ui.Path
	path.MoveTo(x0+tl, y0)
	path.LineTo(x1-tr, y0)
	if tr > 0 {
		path.CubeTo(x1-tr*(1-k), y0, x1, y0+tr*(1-k), x1, y0+tr)
	}
	path.LineTo(x1, y1-br)
	if br > 0 {
		path.CubeTo(x1, y1-br*(1-k), x1-br*(1-k), y1, x1-br, y1)
	}
	path.LineTo(x0+bl, y1)
	if bl > 0 {
		path.CubeTo(x0+bl*(1-k), y1, x0, y1-bl*(1-k), x0, y1-bl)
	}
	path.LineTo(x0, y0+tl)
	if tl > 0 {
		path.CubeTo(x0, y0+tl*(1-k), x0+tl*(1-k), y0, x0+tl, y0)
	}
	path.Close()
	return &path
}
