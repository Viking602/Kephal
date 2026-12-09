package cli

import (
	"fmt"
	"math"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

type historyMarkerKind string

const (
	historyMarkerUser        historyMarkerKind = "user"
	historyMarkerError       historyMarkerKind = "error"
	historyMarkerInterrupted historyMarkerKind = "interrupted"
	historyMarkerWaiting     historyMarkerKind = "waiting"
)

func (k historyMarkerKind) tag() string {
	switch k {
	case historyMarkerUser:
		return "USER"
	case historyMarkerError:
		return "ERROR"
	case historyMarkerInterrupted:
		return "INT"
	case historyMarkerWaiting:
		return "WAIT"
	default:
		return "MSG"
	}
}

func (k historyMarkerKind) label() string {
	switch k {
	case historyMarkerUser:
		return "User"
	case historyMarkerError:
		return "Error"
	case historyMarkerInterrupted:
		return "Interrupted"
	case historyMarkerWaiting:
		return "Waiting"
	default:
		return "Message"
	}
}

func (k historyMarkerKind) ansiColor() string {
	switch k {
	case historyMarkerUser:
		return "36" // cyan
	case historyMarkerError:
		return "31" // red
	case historyMarkerInterrupted:
		return "33" // yellow
	case historyMarkerWaiting:
		return "35" // magenta
	default:
		return "37"
	}
}

func (k historyMarkerKind) railSymbol() string {
	switch k {
	case historyMarkerError:
		return "!"
	case historyMarkerWaiting:
		return "?"
	case historyMarkerInterrupted:
		return "~"
	default:
		return "•"
	}
}

func (k historyMarkerKind) priority() int {
	switch k {
	case historyMarkerError:
		return 4
	case historyMarkerWaiting:
		return 3
	case historyMarkerInterrupted:
		return 2
	case historyMarkerUser:
		return 1
	default:
		return 0
	}
}

// historyMarker identifies a key conversation message and its exact starting
// line in the current wrapped CLI viewport buffer.
type historyMarker struct {
	Index   int               `json:"index"`
	Kind    historyMarkerKind `json:"kind"`
	EntryID string            `json:"entry_id,omitempty"`
	Line    int               `json:"line"`
	Title   string            `json:"title"`
	Preview string            `json:"preview,omitempty"`
	Pending bool              `json:"pending,omitempty"`
}

type historyViewerMode uint8

const (
	historyModeBrowse historyViewerMode = iota
	historyModePicker
	historyModeHelp
)

type historyMarkerFilter uint8

const (
	historyFilterAll historyMarkerFilter = iota
	historyFilterUser
	historyFilterError
	historyFilterWaiting
)

func (f historyMarkerFilter) matches(k historyMarkerKind) bool {
	switch f {
	case historyFilterUser:
		return k == historyMarkerUser
	case historyFilterError:
		return k == historyMarkerError || k == historyMarkerInterrupted
	case historyFilterWaiting:
		return k == historyMarkerWaiting
	default:
		return true
	}
}

func (f historyMarkerFilter) label() string {
	switch f {
	case historyFilterUser:
		return "User"
	case historyFilterError:
		return "Err/Int"
	case historyFilterWaiting:
		return "Wait"
	default:
		return "All"
	}
}

type historyRenderedLine struct {
	plain     string
	ansi      string
	markerIdx int // >= 0 on the header line of a key message
}

type historyKeyKind uint8

const (
	hkeyNone historyKeyKind = iota
	hkeyRune
	hkeyUp
	hkeyDown
	hkeyPageUp
	hkeyPageDown
	hkeyHome
	hkeyEnd
	hkeyEnter
	hkeyEscape
	hkeyTab
	hkeyCtrlC
	hkeyCtrlD
	hkeyCtrlU
)

type historyKey struct {
	Kind historyKeyKind
	Rune rune
}

// decodeHistoryKey decodes one keyboard event (including VT/ANSI arrow, Home,
// End, and PageUp/PageDown sequences) from raw terminal input bytes.
func decodeHistoryKey(buf []byte) (historyKey, int) {
	if len(buf) == 0 {
		return historyKey{}, 0
	}
	b := buf[0]
	switch b {
	case 0x03:
		return historyKey{Kind: hkeyCtrlC}, 1
	case 0x04:
		return historyKey{Kind: hkeyCtrlD}, 1
	case 0x15:
		return historyKey{Kind: hkeyCtrlU}, 1
	case '\r', '\n':
		return historyKey{Kind: hkeyEnter}, 1
	case '\t':
		return historyKey{Kind: hkeyTab}, 1
	case 0x1b:
		if len(buf) == 1 {
			return historyKey{Kind: hkeyEscape}, 1
		}
		if buf[1] == '[' {
			if len(buf) >= 3 {
				switch buf[2] {
				case 'A':
					return historyKey{Kind: hkeyUp}, 3
				case 'B':
					return historyKey{Kind: hkeyDown}, 3
				case 'H':
					return historyKey{Kind: hkeyHome}, 3
				case 'F':
					return historyKey{Kind: hkeyEnd}, 3
				case '1', '4', '5', '6', '7', '8':
					if len(buf) >= 4 && buf[3] == '~' {
						switch buf[2] {
						case '1', '7':
							return historyKey{Kind: hkeyHome}, 4
						case '4', '8':
							return historyKey{Kind: hkeyEnd}, 4
						case '5':
							return historyKey{Kind: hkeyPageUp}, 4
						case '6':
							return historyKey{Kind: hkeyPageDown}, 4
						}
					}
				}
			}
			// Consume unrecognized CSI sequence cleanly.
			i := 2
			for i < len(buf) && (buf[i] < 0x40 || buf[i] > 0x7e) {
				i++
			}
			if i < len(buf) {
				i++
			}
			return historyKey{Kind: hkeyNone}, i
		}
		if buf[1] == 'O' && len(buf) >= 3 {
			switch buf[2] {
			case 'A':
				return historyKey{Kind: hkeyUp}, 3
			case 'B':
				return historyKey{Kind: hkeyDown}, 3
			case 'H':
				return historyKey{Kind: hkeyHome}, 3
			case 'F':
				return historyKey{Kind: hkeyEnd}, 3
			}
			return historyKey{Kind: hkeyNone}, 3
		}
		return historyKey{Kind: hkeyEscape}, 1
	}
	r, sz := utf8.DecodeRune(buf)
	if r == utf8.RuneError && sz == 1 {
		return historyKey{Kind: hkeyNone}, 1
	}
	return historyKey{Kind: hkeyRune, Rune: r}, sz
}

// historyViewer is a pure keyboard-first terminal viewer for Kephal thread
// conversation histories with scroll position feedback, key-message markers,
// a terminal scrollbar rail, and an interactive key-message picker.
type historyViewer struct {
	thread    domain.Thread
	entries   []domain.Entry
	runs      []domain.Run
	approvals []domain.Approval
	hasOlder  bool

	width  int
	height int

	lines           []historyRenderedLine
	markers         []historyMarker
	top             int
	highlightLine   int
	highlightMarker int

	mode         historyViewerMode
	pickerFilter historyMarkerFilter
	pickerCursor int
	pickerScroll int
	statusNote   string
	quit         bool
}

func newHistoryViewer(thread domain.Thread, entries []domain.Entry, runs []domain.Run, approvals []domain.Approval, hasOlder bool, width, height int) *historyViewer {
	v := &historyViewer{
		thread:          thread,
		entries:         entries,
		runs:            runs,
		approvals:       approvals,
		hasOlder:        hasOlder,
		highlightLine:   -1,
		highlightMarker: -1,
	}
	v.Resize(width, height)
	v.JumpToEnd()
	return v
}

func (v *historyViewer) railEnabled() bool {
	return v.width >= 54
}

func (v *historyViewer) showRail() bool {
	return v.railEnabled() && len(v.lines) > 0
}

func (v *historyViewer) contentWidth() int {
	w := v.width
	if v.railEnabled() {
		w -= 3 // space + 1-col rail + 1 breathing col
	}
	if w < 16 {
		w = max(12, v.width)
	}
	return w
}

func (v *historyViewer) bodyRows() int {
	return max(1, v.height-2)
}

func (v *historyViewer) maxTop() int {
	return max(0, len(v.lines)-v.bodyRows())
}

// Resize updates terminal dimensions and re-wraps all conversation lines and
// marker line indices cleanly while preserving proportional scroll location.
func (v *historyViewer) Resize(width, height int) {
	if width <= 0 {
		width = 80
	}
	if height <= 0 {
		height = 24
	}
	prevMax := v.maxTop()
	prevRatio := 0.0
	if prevMax > 0 {
		prevRatio = float64(v.top) / float64(prevMax)
	}
	pinnedMarker := v.highlightMarker

	v.width = max(24, width)
	v.height = max(5, height)
	v.rebuildLayout()

	if pinnedMarker >= 0 && pinnedMarker < len(v.markers) {
		v.highlightLine = v.markers[pinnedMarker].Line
		v.scrollToLine(v.markers[pinnedMarker].Line)
		return
	}
	if prevMax > 0 {
		v.top = clampInt(int(math.Round(prevRatio*float64(v.maxTop()))), 0, v.maxTop())
	} else {
		v.top = clampInt(v.top, 0, v.maxTop())
	}
}

func (v *historyViewer) rebuildLayout() {
	cw := v.contentWidth()
	v.lines = nil
	v.markers = nil

	if v.hasOlder {
		v.appendStyledLine(cw, "(earlier messages exist; rerun with larger --limit to load more)", "2", -1)
		v.appendBlank()
	}

	pendingAsync := pendingCLIAsyncAsks(v.entries)
	runStateByID := make(map[string]domain.State, len(v.runs))
	for _, r := range v.runs {
		runStateByID[r.ID] = r.State
	}

	addMarker := func(kind historyMarkerKind, entryID, title, preview string, pending bool) int {
		idx := len(v.markers)
		v.markers = append(v.markers, historyMarker{
			Index:   idx + 1,
			Kind:    kind,
			EntryID: entryID,
			Line:    len(v.lines),
			Title:   title,
			Preview: preview,
			Pending: pending,
		})
		return idx
	}

	for _, e := range v.entries {
		switch e.Kind {
		case "usage", "changes":
			continue

		case "input", "user", "steer":
			body := strings.TrimSpace(e.Text)
			if pm, ok := domain.ParsePeerMessage(body); ok {
				body = firstNonEmpty(strings.TrimSpace(pm.Body), strings.TrimSpace(pm.SenderTitle))
			}
			if body == "" && len(e.Attachments) > 0 {
				body = fmt.Sprintf("[%d attachment(s): %s]", len(e.Attachments), firstNonEmpty(e.Attachments[0].Name, "file"))
			}
			label := "You"
			if e.Kind == "steer" {
				label = "Steering"
			} else if strings.TrimSpace(e.Title) != "" && !strings.EqualFold(strings.TrimSpace(e.Title), "user") {
				label = strings.TrimSpace(e.Title)
			}
			title, prev := splitCLIHeadline(body, label)
			mIdx := addMarker(historyMarkerUser, e.ID, title, prev, false)
			hdr := fmt.Sprintf("[%s #%d] %s", historyMarkerUser.tag(), mIdx+1, label)
			v.appendStyledLine(cw, hdr, "1;36", mIdx)
			if body != "" {
				v.appendWrappedBlock(cw, body, "  ", "")
			}
			v.appendBlank()

		case "assistant":
			body := strings.TrimSpace(e.Text)
			if body == "" {
				continue
			}
			label := firstNonEmpty(strings.TrimSpace(e.Title), strings.TrimSpace(v.thread.Runtime), "Assistant")
			v.appendStyledLine(cw, fmt.Sprintf("[%s]", label), "1;32", -1)
			v.appendWrappedBlock(cw, body, "  ", "")
			v.appendBlank()

		case "reasoning":
			body := strings.TrimSpace(e.Text)
			if body == "" {
				continue
			}
			snippet := truncateCLIRunes(oneLineSummary(body), max(24, cw-14))
			v.appendStyledLine(cw, "[thinking] "+snippet, "2;35", -1)
			v.appendBlank()

		case "tool", "command", "mcp", "file_change":
			title := firstNonEmpty(strings.TrimSpace(e.Title), e.Kind)
			status := firstNonEmpty(strings.TrimSpace(e.Status), "done")
			low := strings.ToLower(status)
			isFailed := strings.HasPrefix(low, "failed") || low == "error" || low == "rejected" || (e.ExitCode != nil && *e.ExitCode != 0)
			if isFailed {
				detail := strings.TrimSpace(firstNonEmpty(e.OutputTail, e.OutputHead, e.Text))
				head, prev := splitCLIHeadline(firstNonEmpty(title+": "+oneLineSummary(detail), title), title)
				mIdx := addMarker(historyMarkerError, e.ID, head, prev, false)
				v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] Tool %s (%s)", historyMarkerError.tag(), mIdx+1, title, status), "1;31", mIdx)
				if detail != "" {
					v.appendWrappedBlock(cw, truncateCLIRunes(detail, 240), "  ", "2")
				}
				v.appendBlank()
			} else {
				v.appendStyledLine(cw, fmt.Sprintf("▸ %s (%s)", title, status), "2", -1)
			}

		case "result":
			st := domain.State(strings.TrimSpace(e.Status))
			body := strings.TrimSpace(e.Text)
			if st == domain.Completed && body == "" {
				continue
			}
			switch st {
			case domain.Failed:
				title, prev := splitCLIHeadline(body, "Runtime error")
				mIdx := addMarker(historyMarkerError, e.ID, title, prev, false)
				v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] Failed", historyMarkerError.tag(), mIdx+1), "1;31", mIdx)
				if body != "" {
					v.appendWrappedBlock(cw, body, "  ", "31")
				}
				v.appendBlank()
			case domain.Interrupted, domain.Cancelled, domain.NeedsReconcile:
				title, prev := splitCLIHeadline(body, string(st))
				mIdx := addMarker(historyMarkerInterrupted, e.ID, title, prev, false)
				v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] %s", historyMarkerInterrupted.tag(), mIdx+1, strings.ToUpper(string(st))), "1;33", mIdx)
				if body != "" {
					v.appendWrappedBlock(cw, body, "  ", "33")
				}
				v.appendBlank()
			default:
				if body != "" {
					v.appendStyledLine(cw, "[result] "+oneLineSummary(body), "2", -1)
					v.appendBlank()
				}
			}

		case "error":
			body := strings.TrimSpace(e.Text)
			title, prev := splitCLIHeadline(body, firstNonEmpty(e.Title, "Error"))
			mIdx := addMarker(historyMarkerError, e.ID, title, prev, false)
			v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] Error", historyMarkerError.tag(), mIdx+1), "1;31", mIdx)
			if body != "" {
				v.appendWrappedBlock(cw, body, "  ", "31")
			}
			v.appendBlank()

		case "event", "diagnostic":
			titleKey := strings.ToLower(strings.TrimSpace(e.Title))
			switch {
			case titleKey == "async_user_input":
				qTitle, qPrev := extractCLIAsyncAskText(e.Text)
				isPending := pendingAsync[e.ID]
				mIdx := addMarker(historyMarkerWaiting, e.ID, qTitle, qPrev, isPending)
				suffix := ""
				if isPending {
					suffix = " (pending)"
				}
				v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] Waiting for input%s", historyMarkerWaiting.tag(), mIdx+1, suffix), "1;35", mIdx)
				v.appendWrappedBlock(cw, qTitle, "  ", "")
				if qPrev != "" {
					v.appendWrappedBlock(cw, qPrev, "  ", "2")
				}
				v.appendBlank()

			case titleKey == "interrupt":
				msg := extractCLIEventMessage(e.Text)
				title, prev := splitCLIHeadline(msg, "Interrupted")
				mIdx := addMarker(historyMarkerInterrupted, e.ID, title, prev, false)
				v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] Interrupt", historyMarkerInterrupted.tag(), mIdx+1), "1;33", mIdx)
				if msg != "" {
					v.appendWrappedBlock(cw, msg, "  ", "33")
				}
				v.appendBlank()

			case titleKey == "error" || strings.EqualFold(e.Status, "failed") || isCLIHardRateLimit(titleKey, e.Status, e.Text):
				msg := extractCLIEventMessage(e.Text)
				title, prev := splitCLIHeadline(msg, firstNonEmpty(e.Title, "Runtime error"))
				mIdx := addMarker(historyMarkerError, e.ID, title, prev, false)
				v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] %s", historyMarkerError.tag(), mIdx+1, firstNonEmpty(e.Title, "Error")), "1;31", mIdx)
				if msg != "" {
					v.appendWrappedBlock(cw, msg, "  ", "31")
				}
				v.appendBlank()
			}
		}
	}

	// Surface live pending blocking approvals at the end of the transcript.
	for _, ap := range v.approvals {
		if ap.ThreadID != "" && v.thread.ID != "" && ap.ThreadID != v.thread.ID {
			continue
		}
		if ap.State != "" && !strings.EqualFold(ap.State, "pending") {
			continue
		}
		title, prev := extractCLIApprovalText(ap)
		mIdx := addMarker(historyMarkerWaiting, ap.ID, title, prev, true)
		v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] Waiting for approval (pending)", historyMarkerWaiting.tag(), mIdx+1), "1;35", mIdx)
		v.appendWrappedBlock(cw, title, "  ", "")
		if prev != "" {
			v.appendWrappedBlock(cw, prev, "  ", "2")
		}
		v.appendBlank()
	}

	// Surface interrupted/reconcile active run if no trailing result entry recorded it.
	if len(v.entries) > 0 {
		lastRunID := v.entries[len(v.entries)-1].RunID
		if st := runStateByID[lastRunID]; st == domain.NeedsReconcile {
			hasInt := false
			for i := len(v.markers) - 1; i >= 0; i-- {
				if v.markers[i].Kind == historyMarkerInterrupted {
					hasInt = true
					break
				}
			}
			if !hasInt {
				mIdx := addMarker(historyMarkerInterrupted, lastRunID, "Run needs reconcile", "", true)
				v.appendStyledLine(cw, fmt.Sprintf("[%s #%d] Needs reconcile", historyMarkerInterrupted.tag(), mIdx+1), "1;33", mIdx)
			}
		}
	}

	// Trim trailing blank line for crisp end alignment.
	for len(v.lines) > 1 && v.lines[len(v.lines)-1].plain == "" {
		v.lines = v.lines[:len(v.lines)-1]
	}
	if len(v.lines) == 0 {
		v.appendStyledLine(cw, "(no messages in this conversation)", "2", -1)
	}
}

func (v *historyViewer) appendBlank() {
	if len(v.lines) > 0 && v.lines[len(v.lines)-1].plain != "" {
		v.lines = append(v.lines, historyRenderedLine{markerIdx: -1})
	}
}

func (v *historyViewer) appendStyledLine(width int, text, ansiCode string, markerIdx int) {
	wrapped := wrapDisplayLines(text, width)
	for i, ln := range wrapped {
		m := -1
		if i == 0 {
			m = markerIdx
		}
		styled := ln
		if ansiCode != "" && ln != "" {
			styled = "\x1b[" + ansiCode + "m" + ln + "\x1b[0m"
		}
		v.lines = append(v.lines, historyRenderedLine{plain: ln, ansi: styled, markerIdx: m})
	}
}

func (v *historyViewer) appendWrappedBlock(width int, text, indent, ansiCode string) {
	indentW := displayWidth(indent)
	bodyW := max(8, width-indentW)
	rawLines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	for _, raw := range rawLines {
		wrapped := wrapDisplayLines(raw, bodyW)
		for _, ln := range wrapped {
			full := indent + ln
			styled := full
			if ansiCode != "" && ln != "" {
				styled = indent + "\x1b[" + ansiCode + "m" + ln + "\x1b[0m"
			}
			v.lines = append(v.lines, historyRenderedLine{plain: full, ansi: styled, markerIdx: -1})
		}
	}
}

func (v *historyViewer) scrollToLine(line int) {
	target := line
	if target > 0 {
		target = line - 1 // keep 1 line of context above when possible
	}
	v.top = clampInt(target, 0, v.maxTop())
}

func (v *historyViewer) JumpToTop() {
	v.top = 0
	v.highlightLine = -1
	v.highlightMarker = -1
	v.statusNote = "Top"
}

func (v *historyViewer) JumpToEnd() {
	v.top = v.maxTop()
	v.highlightLine = -1
	v.highlightMarker = -1
	v.statusNote = "Latest"
}

func (v *historyViewer) JumpToMarker(idx int) bool {
	if idx < 0 || idx >= len(v.markers) {
		return false
	}
	m := v.markers[idx]
	v.highlightMarker = idx
	v.highlightLine = m.Line
	v.scrollToLine(m.Line)
	v.statusNote = fmt.Sprintf("Jumped to #%d/%d [%s]", m.Index, len(v.markers), m.Kind.label())
	return true
}

// ActiveMarkerIndex returns the key marker corresponding to the current viewport.
func (v *historyViewer) ActiveMarkerIndex() int {
	if len(v.markers) == 0 {
		return -1
	}
	if v.highlightMarker >= 0 && v.highlightMarker < len(v.markers) {
		line := v.markers[v.highlightMarker].Line
		if line >= v.top && line < v.top+v.bodyRows() {
			return v.highlightMarker
		}
	}
	best := 0
	end := v.top + v.bodyRows()
	for i, m := range v.markers {
		if m.Line >= v.top && m.Line < end {
			return i
		}
		if m.Line <= v.top {
			best = i
		}
	}
	return best
}

// JumpMarkerRelative steps to the next (delta > 0) or previous (delta < 0)
// key message matching filter.
func (v *historyViewer) JumpMarkerRelative(delta int, filter historyMarkerFilter) bool {
	if len(v.markers) == 0 {
		v.statusNote = "No key messages"
		return false
	}
	cur := v.ActiveMarkerIndex()
	if cur < 0 {
		cur = 0
	}
	// If we haven't explicitly pinned a marker yet and cur itself matches when
	// stepping backward from below its line, allow landing cleanly on it.
	if delta > 0 {
		for i := cur + 1; i < len(v.markers); i++ {
			if filter.matches(v.markers[i].Kind) {
				return v.JumpToMarker(i)
			}
		}
		if filter.matches(v.markers[cur].Kind) && v.highlightMarker != cur {
			return v.JumpToMarker(cur)
		}
		v.statusNote = fmt.Sprintf("Last %s marker", strings.ToLower(filter.label()))
		return false
	}
	if delta < 0 {
		if v.highlightMarker != cur && v.markers[cur].Line < v.top && filter.matches(v.markers[cur].Kind) {
			return v.JumpToMarker(cur)
		}
		for i := cur - 1; i >= 0; i-- {
			if filter.matches(v.markers[i].Kind) {
				return v.JumpToMarker(i)
			}
		}
		if filter.matches(v.markers[cur].Kind) && v.highlightMarker != cur {
			return v.JumpToMarker(cur)
		}
		v.statusNote = fmt.Sprintf("First %s marker", strings.ToLower(filter.label()))
		return false
	}
	return false
}

func (v *historyViewer) filteredMarkers(filter historyMarkerFilter) []int {
	var out []int
	for i, m := range v.markers {
		if filter.matches(m.Kind) {
			out = append(out, i)
		}
	}
	return out
}

func (v *historyViewer) openPicker() {
	v.mode = historyModePicker
	v.statusNote = ""
	filtered := v.filteredMarkers(v.pickerFilter)
	if len(filtered) == 0 && v.pickerFilter != historyFilterAll {
		v.pickerFilter = historyFilterAll
		filtered = v.filteredMarkers(v.pickerFilter)
	}
	active := v.ActiveMarkerIndex()
	v.pickerCursor = 0
	for i, idx := range filtered {
		if idx == active {
			v.pickerCursor = i
			break
		}
	}
	v.ensurePickerCursorVisible(len(filtered))
}

func (v *historyViewer) ensurePickerCursorVisible(total int) {
	if total <= 0 {
		v.pickerCursor, v.pickerScroll = 0, 0
		return
	}
	v.pickerCursor = clampInt(v.pickerCursor, 0, total-1)
	listRows := max(1, v.bodyRows()-2)
	if v.pickerCursor < v.pickerScroll {
		v.pickerScroll = v.pickerCursor
	}
	if v.pickerCursor >= v.pickerScroll+listRows {
		v.pickerScroll = v.pickerCursor - listRows + 1
	}
	v.pickerScroll = clampInt(v.pickerScroll, 0, max(0, total-listRows))
}

// HandleKey processes one keyboard event and reports whether the viewer wants to quit.
func (v *historyViewer) HandleKey(k historyKey) bool {
	if k.Kind == hkeyCtrlC {
		v.quit = true
		return true
	}
	switch v.mode {
	case historyModeHelp:
		if k.Kind != hkeyNone {
			v.mode = historyModeBrowse
		}
		return false

	case historyModePicker:
		filtered := v.filteredMarkers(v.pickerFilter)
		switch k.Kind {
		case hkeyEscape, hkeyTab:
			v.mode = historyModeBrowse
		case hkeyUp:
			v.pickerCursor--
			v.ensurePickerCursorVisible(len(filtered))
		case hkeyDown:
			v.pickerCursor++
			v.ensurePickerCursorVisible(len(filtered))
		case hkeyPageUp:
			v.pickerCursor -= max(1, v.bodyRows()-3)
			v.ensurePickerCursorVisible(len(filtered))
		case hkeyPageDown:
			v.pickerCursor += max(1, v.bodyRows()-3)
			v.ensurePickerCursorVisible(len(filtered))
		case hkeyHome:
			v.pickerCursor = 0
			v.ensurePickerCursorVisible(len(filtered))
		case hkeyEnd:
			v.pickerCursor = max(0, len(filtered)-1)
			v.ensurePickerCursorVisible(len(filtered))
		case hkeyEnter:
			if v.pickerCursor >= 0 && v.pickerCursor < len(filtered) {
				v.mode = historyModeBrowse
				v.JumpToMarker(filtered[v.pickerCursor])
			} else {
				v.mode = historyModeBrowse
			}
		case hkeyRune:
			switch k.Rune {
			case 'q', 'm':
				v.mode = historyModeBrowse
			case 'k':
				v.pickerCursor--
				v.ensurePickerCursorVisible(len(filtered))
			case 'j':
				v.pickerCursor++
				v.ensurePickerCursorVisible(len(filtered))
			case 'g':
				v.pickerCursor = 0
				v.ensurePickerCursorVisible(len(filtered))
			case 'G':
				v.pickerCursor = max(0, len(filtered)-1)
				v.ensurePickerCursorVisible(len(filtered))
			case '1':
				v.pickerFilter = historyFilterAll
				v.pickerCursor, v.pickerScroll = 0, 0
			case '2':
				v.pickerFilter = historyFilterUser
				v.pickerCursor, v.pickerScroll = 0, 0
			case '3':
				v.pickerFilter = historyFilterError
				v.pickerCursor, v.pickerScroll = 0, 0
			case '4':
				v.pickerFilter = historyFilterWaiting
				v.pickerCursor, v.pickerScroll = 0, 0
			}
		}
		return false
	}

	// Browse mode
	scrollBy := func(delta int) {
		v.top = clampInt(v.top+delta, 0, v.maxTop())
		v.highlightMarker = -1
		v.statusNote = ""
	}
	halfPage := max(1, v.bodyRows()/2)
	fullPage := max(1, v.bodyRows()-1)

	switch k.Kind {
	case hkeyUp:
		scrollBy(-1)
	case hkeyDown:
		scrollBy(1)
	case hkeyPageUp:
		scrollBy(-fullPage)
	case hkeyPageDown:
		scrollBy(fullPage)
	case hkeyCtrlU:
		scrollBy(-halfPage)
	case hkeyCtrlD:
		scrollBy(halfPage)
	case hkeyHome:
		v.JumpToTop()
	case hkeyEnd:
		v.JumpToEnd()
	case hkeyTab:
		v.openPicker()
	case hkeyRune:
		switch k.Rune {
		case 'q':
			v.quit = true
			return true
		case 'j':
			scrollBy(1)
		case 'k':
			scrollBy(-1)
		case ' ':
			scrollBy(fullPage)
		case 'b':
			scrollBy(-fullPage)
		case 'g':
			v.JumpToTop()
		case 'G':
			v.JumpToEnd()
		case ']', 'n':
			v.JumpMarkerRelative(1, historyFilterAll)
		case '[', 'p':
			v.JumpMarkerRelative(-1, historyFilterAll)
		case 'u':
			v.JumpMarkerRelative(1, historyFilterUser)
		case 'U':
			v.JumpMarkerRelative(-1, historyFilterUser)
		case 'e':
			v.JumpMarkerRelative(1, historyFilterError)
		case 'E':
			v.JumpMarkerRelative(-1, historyFilterError)
		case 'w':
			v.JumpMarkerRelative(1, historyFilterWaiting)
		case 'W':
			v.JumpMarkerRelative(-1, historyFilterWaiting)
		case 'm', '/':
			v.openPicker()
		case '?', 'h':
			v.mode = historyModeHelp
		}
	}
	return v.quit
}

func (v *historyViewer) PositionPercent() int {
	mt := v.maxTop()
	if mt <= 0 {
		return 100
	}
	return clampInt(int(math.Round(float64(v.top)*100.0/float64(mt))), 0, 100)
}

// Render builds a full ANSI terminal frame sized strictly to (width, height).
func (v *historyViewer) Render() string {
	var b strings.Builder
	b.Grow(v.width * v.height * 2)
	b.WriteString("\x1b[H") // move cursor to top-left

	// 1. Header bar
	b.WriteString("\x1b[7m")
	b.WriteString(padOrTruncateDisplay(v.headerText(), v.width))
	b.WriteString("\x1b[0m\x1b[K\r\n")

	// 2. Body rows
	bodyH := v.bodyRows()
	switch v.mode {
	case historyModePicker:
		v.renderPickerBody(&b, bodyH)
	case historyModeHelp:
		v.renderHelpBody(&b, bodyH)
	default:
		v.renderBrowseBody(&b, bodyH)
	}

	// 3. Footer bar (no trailing newline on last row to prevent terminal scroll)
	b.WriteString("\x1b[7m")
	b.WriteString(padOrTruncateDisplay(v.footerText(), v.width))
	b.WriteString("\x1b[0m\x1b[K")
	return b.String()
}

func (v *historyViewer) headerText() string {
	title := firstNonEmpty(strings.TrimSpace(v.thread.Title), strings.TrimSpace(v.thread.ID), "Conversation")
	pct := v.PositionPercent()
	total := len(v.lines)
	startLine := min(total, v.top+1)
	endLine := min(total, v.top+v.bodyRows())
	markerPart := ""
	if len(v.markers) > 0 {
		if active := v.ActiveMarkerIndex(); active >= 0 {
			m := v.markers[active]
			markerPart = fmt.Sprintf(" [%d/%d %s]", m.Index, len(v.markers), m.Kind.label())
		}
	}
	if v.width < 52 {
		right := fmt.Sprintf(" %d%%%s", pct, markerPart)
		rightW := displayWidth(right)
		if rightW+1 >= v.width {
			right = fmt.Sprintf(" %d%%", pct)
			rightW = displayWidth(right)
		}
		leftW := v.width - rightW - 1
		if leftW <= 0 {
			return truncateDisplay(strings.TrimLeft(right, " "), v.width)
		}
		left := " " + truncateDisplay(title, leftW)
		gap := max(0, v.width-displayWidth(left)-rightW)
		return left + strings.Repeat(" ", gap) + right
	}
	right := fmt.Sprintf(" L %d-%d/%d (%d%%)%s ", startLine, endLine, total, pct, markerPart)
	rightW := displayWidth(right)
	const prefix = " Kephal · "
	prefixW := displayWidth(prefix)
	if titleBudget := v.width - rightW - prefixW - 1; titleBudget >= 4 {
		left := prefix + truncateDisplay(title, titleBudget)
		gap := max(1, v.width-displayWidth(left)-rightW)
		return left + strings.Repeat(" ", gap) + right
	}
	if titleBudget := v.width - rightW - 2; titleBudget >= 4 {
		left := " " + truncateDisplay(title, titleBudget)
		gap := max(1, v.width-displayWidth(left)-rightW)
		return left + strings.Repeat(" ", gap) + right
	}
	if rightW <= v.width {
		return strings.Repeat(" ", v.width-rightW) + right
	}
	compactRight := fmt.Sprintf(" %d%%%s ", pct, markerPart)
	if crW := displayWidth(compactRight); crW <= v.width {
		if titleBudget := v.width - crW - 2; titleBudget >= 2 {
			left := " " + truncateDisplay(title, titleBudget)
			gap := max(1, v.width-displayWidth(left)-crW)
			return left + strings.Repeat(" ", gap) + compactRight
		}
		return strings.Repeat(" ", v.width-crW) + compactRight
	}
	return truncateDisplay(strings.TrimSpace(compactRight), v.width)
}

func (v *historyViewer) footerText() string {
	switch v.mode {
	case historyModePicker:
		if v.width < 56 {
			return " [j/k]Move [1-4]Filter [Enter]Jump [Esc]Back"
		}
		return " j/k Move · 1 All · 2 User · 3 Err/Int · 4 Wait · Enter Jump · Esc Back"
	case historyModeHelp:
		return " Press any key to return to conversation history"
	}
	if v.statusNote != "" {
		if v.width < 56 {
			return " " + v.statusNote + " · [m]List [q]Quit"
		}
		return " " + v.statusNote + "  |  g/G Top/End · [/] Key msg · u/e/w Filter · m Picker · ? Help · q Quit"
	}
	if v.width < 56 {
		return " g/G Top/End · n/p Msg · m List · ? Help · q Quit"
	}
	if v.width < 88 {
		return " j/k Scroll · g/G Top/End · [/] Key · u/e/w Type · m Picker · ? Help · q Quit"
	}
	return " j/k Scroll · PgUp/Dn Page · g/G Top/End · [/] Key msg · u/e/w User/Err/Wait · m Picker · ? Help · q Quit"
}

func (v *historyViewer) renderBrowseBody(b *strings.Builder, bodyH int) {
	rail := v.showRail()
	cw := v.contentWidth()
	var railCells []string
	if rail {
		railCells = v.buildScrollbarRail(bodyH)
	}
	for r := 0; r < bodyH; r++ {
		lineIdx := v.top + r
		var lineStr string
		if lineIdx >= 0 && lineIdx < len(v.lines) {
			ln := v.lines[lineIdx]
			if lineIdx == v.highlightLine {
				// Highlight jumped-to target header unmistakably.
				lineStr = "\x1b[1;7m" + padOrTruncateDisplay("▸ "+ln.plain, cw) + "\x1b[0m"
			} else {
				lineW := displayWidth(ln.plain)
				if lineW > cw {
					lineStr = padOrTruncateDisplay(ln.plain, cw)
				} else {
					lineStr = ln.ansi + strings.Repeat(" ", cw-lineW)
				}
			}
		} else {
			lineStr = strings.Repeat(" ", cw)
		}
		b.WriteString(lineStr)
		if rail {
			b.WriteByte(' ')
			b.WriteString(railCells[r])
		}
		b.WriteString("\x1b[K\r\n")
	}
}

// buildScrollbarRail maps current viewport thumb and all key-message markers
// onto a 1-column vertical terminal scrollbar spanning bodyH rows.
func (v *historyViewer) buildScrollbarRail(bodyH int) []string {
	cells := make([]string, bodyH)
	total := max(1, len(v.lines))

	// Determine thumb span.
	thumbStart := 0
	thumbEnd := bodyH - 1
	if total > bodyH {
		thumbLen := max(1, int(math.Round(float64(bodyH)*float64(bodyH)/float64(total))))
		thumbStart = int(math.Round(float64(v.top) * float64(bodyH-thumbLen) / float64(max(1, total-bodyH))))
		thumbStart = clampInt(thumbStart, 0, max(0, bodyH-thumbLen))
		thumbEnd = min(bodyH-1, thumbStart+thumbLen-1)
	}

	// Project markers onto rows, keeping highest-priority marker per row.
	markerAtRow := make([]*historyMarker, bodyH)
	for i := range v.markers {
		m := &v.markers[i]
		row := 0
		if total > 1 && bodyH > 1 {
			row = int(math.Round(float64(m.Line) * float64(bodyH-1) / float64(total-1)))
			row = clampInt(row, 0, bodyH-1)
		}
		if cur := markerAtRow[row]; cur == nil || m.Kind.priority() > cur.Kind.priority() {
			markerAtRow[row] = m
		}
	}

	for r := 0; r < bodyH; r++ {
		inThumb := r >= thumbStart && r <= thumbEnd
		if m := markerAtRow[r]; m != nil {
			if inThumb {
				cells[r] = "\x1b[1;7;" + m.Kind.ansiColor() + "m" + m.Kind.railSymbol() + "\x1b[0m"
			} else {
				cells[r] = "\x1b[1;" + m.Kind.ansiColor() + "m" + m.Kind.railSymbol() + "\x1b[0m"
			}
			continue
		}
		if inThumb {
			cells[r] = "\x1b[1m█\x1b[0m"
		} else {
			cells[r] = "\x1b[2m│\x1b[0m"
		}
	}
	return cells
}

func (v *historyViewer) renderPickerBody(b *strings.Builder, bodyH int) {
	filtered := v.filteredMarkers(v.pickerFilter)
	v.ensurePickerCursorVisible(len(filtered))

	// Counts per filter
	nAll := len(v.markers)
	nUser, nErr, nWait := 0, 0, 0
	for _, m := range v.markers {
		switch m.Kind {
		case historyMarkerUser:
			nUser++
		case historyMarkerError, historyMarkerInterrupted:
			nErr++
		case historyMarkerWaiting:
			nWait++
		}
	}

	tabText := fmt.Sprintf(" Key Messages: [1]All(%d) [2]User(%d) [3]Err/Int(%d) [4]Wait(%d) · Filter: %s",
		nAll, nUser, nErr, nWait, v.pickerFilter.label())
	if v.width < 60 {
		tabText = fmt.Sprintf(" [%s] 1:%d 2:%d 3:%d 4:%d", v.pickerFilter.label(), nAll, nUser, nErr, nWait)
	}
	b.WriteString("\x1b[1m")
	b.WriteString(padOrTruncateDisplay(tabText, v.width))
	b.WriteString("\x1b[0m\x1b[K\r\n")

	if bodyH <= 1 {
		return
	}
	sep := strings.Repeat("─", max(1, v.width))
	b.WriteString("\x1b[2m" + sep + "\x1b[0m\x1b[K\r\n")

	listRows := max(0, bodyH-2)
	totalLines := max(1, len(v.lines)-1)
	for r := 0; r < listRows; r++ {
		fi := v.pickerScroll + r
		if fi >= len(filtered) {
			if r == 0 && len(filtered) == 0 {
				b.WriteString("\x1b[2m" + padOrTruncateDisplay("  (no matching key messages)", v.width) + "\x1b[0m\x1b[K\r\n")
			} else {
				b.WriteString(strings.Repeat(" ", v.width) + "\x1b[K\r\n")
			}
			continue
		}
		m := v.markers[filtered[fi]]
		pct := clampInt(int(math.Round(float64(m.Line)*100.0/float64(totalLines))), 0, 100)
		prefix := "  "
		if fi == v.pickerCursor {
			prefix = "▸ "
		}
		pendingMark := ""
		if m.Pending {
			pendingMark = "*"
		}
		rowText := fmt.Sprintf("%s#%d [%-5s%s] %3d%% %s", prefix, m.Index, m.Kind.tag(), pendingMark, pct, m.Title)
		if fi == v.pickerCursor {
			b.WriteString("\x1b[1;7m" + padOrTruncateDisplay(rowText, v.width) + "\x1b[0m\x1b[K\r\n")
		} else {
			b.WriteString("\x1b[" + m.Kind.ansiColor() + "m" + padOrTruncateDisplay(rowText, v.width) + "\x1b[0m\x1b[K\r\n")
		}
	}
}

func (v *historyViewer) renderHelpBody(b *strings.Builder, bodyH int) {
	helpLines := []string{
		" Kephal CLI Conversation History — Keyboard Navigation",
		" ─────────────────────────────────────────────────────",
		"  j / ↓, k / ↑        Scroll down / up one line",
		"  Space / PgDn, b/PgUp Page down / up",
		"  Ctrl+D / Ctrl+U      Half-page down / up",
		"  g / Home, G / End    Jump to beginning / latest message",
		"  ] / n, [ / p         Jump to next / previous key message",
		"  u / U                Jump to next / previous User message",
		"  e / E                Jump to next / previous Error / Interrupted",
		"  w / W                Jump to next / previous Waiting-for-input",
		"  m / Tab / /          Open Key Message Picker (1-4 filter, Enter jump)",
		"  q / Ctrl+C           Quit history viewer",
	}
	for r := 0; r < bodyH; r++ {
		txt := ""
		if r < len(helpLines) {
			txt = helpLines[r]
		}
		b.WriteString(padOrTruncateDisplay(txt, v.width) + "\x1b[K\r\n")
	}
}

// RenderPlain produces a non-interactive plain text view with header & markers summary.
func (v *historyViewer) RenderPlain() string {
	var b strings.Builder
	title := firstNonEmpty(strings.TrimSpace(v.thread.Title), strings.TrimSpace(v.thread.ID), "Conversation")
	fmt.Fprintf(&b, "=== Kephal History: %s (%d lines, %d key markers) ===\n\n", title, len(v.lines), len(v.markers))
	for _, ln := range v.lines {
		b.WriteString(ln.plain)
		b.WriteByte('\n')
	}
	return b.String()
}

// RenderMarkersTable produces a concise indexed list of key messages for non-TTY output.
func (v *historyViewer) RenderMarkersTable() string {
	var b strings.Builder
	title := firstNonEmpty(strings.TrimSpace(v.thread.Title), strings.TrimSpace(v.thread.ID), "Conversation")
	fmt.Fprintf(&b, "Key markers for %s (%d total):\n", title, len(v.markers))
	if len(v.markers) == 0 {
		b.WriteString("  (none)\n")
		return b.String()
	}
	totalLines := max(1, len(v.lines)-1)
	for _, m := range v.markers {
		pct := clampInt(int(math.Round(float64(m.Line)*100.0/float64(totalLines))), 0, 100)
		pending := ""
		if m.Pending {
			pending = " [PENDING]"
		}
		fmt.Fprintf(&b, "  #%d  %-11s  L%-4d (%3d%%)%s  %s\n", m.Index, m.Kind.label(), m.Line+1, pct, pending, m.Title)
	}
	return b.String()
}

// --- Helpers ---

func pendingCLIAsyncAsks(entries []domain.Entry) map[string]bool {
	pending := make(map[string]bool)
	for _, e := range entries {
		if e.Kind == "input" || e.Kind == "user" || e.Kind == "steer" {
			clear(pending)
			continue
		}
		if e.Kind == "event" && strings.EqualFold(strings.TrimSpace(e.Title), "async_user_input") && e.ID != "" {
			pending[e.ID] = true
		}
	}
	return pending
}

func extractCLIAsyncAskText(raw string) (string, string) {
	var payload struct {
		Questions []struct {
			Header   string `json:"header"`
			Question string `json:"question"`
			Options  []struct {
				Label string `json:"label"`
			} `json:"options"`
		} `json:"questions"`
	}
	if err := json.Unmarshal([]byte(raw), &payload); err == nil && len(payload.Questions) > 0 {
		q := payload.Questions[0]
		title := firstNonEmpty(strings.TrimSpace(q.Question), strings.TrimSpace(q.Header), "Waiting for input")
		var opts []string
		for _, o := range q.Options {
			if l := strings.TrimSpace(o.Label); l != "" {
				opts = append(opts, l)
			}
		}
		return truncateCLIRunes(oneLineSummary(title), 120), strings.Join(opts, " · ")
	}
	return splitCLIHeadline(raw, "Waiting for input")
}

func extractCLIApprovalText(ap domain.Approval) (string, string) {
	if ap.Method == "item/tool/requestUserInput" {
		return extractCLIAsyncAskText(ap.Summary)
	}
	return splitCLIHeadline(firstNonEmpty(strings.TrimSpace(ap.Summary), strings.TrimSpace(ap.Method)), "Waiting for approval")
}

func extractCLIEventMessage(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if strings.HasPrefix(trimmed, "{") {
		var obj map[string]any
		if err := json.Unmarshal([]byte(trimmed), &obj); err == nil {
			for _, key := range []string{"message", "error", "detail", "summary", "rationale", "status"} {
				if val, ok := obj[key].(string); ok && strings.TrimSpace(val) != "" {
					return strings.TrimSpace(val)
				}
			}
		}
	}
	return trimmed
}

func isCLIHardRateLimit(titleKey, status, raw string) bool {
	if titleKey != "ratelimit" {
		return false
	}
	if strings.EqualFold(status, "failed") {
		return true
	}
	var obj struct {
		UsedPercent float64 `json:"usedPercent"`
		Depleted    bool    `json:"depleted"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(raw)), &obj); err == nil {
		return obj.Depleted || obj.UsedPercent >= 100
	}
	return false
}

func splitCLIHeadline(raw, fallback string) (string, string) {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	var nonEmpty []string
	for _, ln := range lines {
		t := strings.TrimSpace(ln)
		if t != "" {
			nonEmpty = append(nonEmpty, t)
			if len(nonEmpty) >= 3 {
				break
			}
		}
	}
	if len(nonEmpty) == 0 {
		return fallback, ""
	}
	title := truncateCLIRunes(nonEmpty[0], 96)
	prev := ""
	if len(nonEmpty) > 1 {
		prev = truncateCLIRunes(strings.Join(nonEmpty[1:], " "), 120)
	}
	return title, prev
}

func truncateCLIRunes(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	rs := []rune(s)
	if len(rs) <= maxRunes {
		return s
	}
	if maxRunes <= 1 {
		return "…"
	}
	return string(rs[:maxRunes-1]) + "…"
}

func runeDisplayWidth(r rune) int {
	if r == 0 || unicode.IsControl(r) || unicode.Is(unicode.Mn, r) || unicode.Is(unicode.Me, r) {
		return 0
	}
	if r >= 0x1100 && (r <= 0x115f ||
		r == 0x2329 || r == 0x232a ||
		(r >= 0x2e80 && r <= 0xa4cf && r != 0x303f) ||
		(r >= 0xac00 && r <= 0xd7a3) ||
		(r >= 0xf900 && r <= 0xfaff) ||
		(r >= 0xfe10 && r <= 0xfe19) ||
		(r >= 0xfe30 && r <= 0xfe6f) ||
		(r >= 0xff00 && r <= 0xff60) ||
		(r >= 0xffe0 && r <= 0xffe6) ||
		(r >= 0x1f300 && r <= 0x1faff) ||
		(r >= 0x20000 && r <= 0x3fffd)) {
		return 2
	}
	return 1
}

func displayWidth(s string) int {
	w := 0
	for _, r := range s {
		w += runeDisplayWidth(r)
	}
	return w
}

func truncateDisplay(s string, maxCols int) string {
	if maxCols <= 0 {
		return ""
	}
	if displayWidth(s) <= maxCols {
		return s
	}
	if maxCols == 1 {
		return "…"
	}
	var b strings.Builder
	w := 0
	for _, r := range s {
		rw := runeDisplayWidth(r)
		if w+rw > maxCols-1 {
			break
		}
		b.WriteRune(r)
		w += rw
	}
	b.WriteRune('…')
	return b.String()
}

func padOrTruncateDisplay(s string, cols int) string {
	if cols <= 0 {
		return ""
	}
	t := truncateDisplay(s, cols)
	pad := cols - displayWidth(t)
	if pad > 0 {
		return t + strings.Repeat(" ", pad)
	}
	return t
}

func wrapDisplayLines(text string, maxCols int) []string {
	if maxCols <= 1 {
		maxCols = 1
	}
	if text == "" {
		return []string{""}
	}
	var out []string
	var cur strings.Builder
	curW := 0
	for _, r := range text {
		if r == '\t' {
			r = ' '
		}
		if unicode.IsControl(r) {
			continue
		}
		rw := runeDisplayWidth(r)
		if rw == 0 {
			cur.WriteRune(r)
			continue
		}
		if curW+rw > maxCols && curW > 0 {
			out = append(out, cur.String())
			cur.Reset()
			curW = 0
		}
		cur.WriteRune(r)
		curW += rw
	}
	out = append(out, cur.String())
	return out
}

func clampInt(v, lo, hi int) int {
	if hi < lo {
		return lo
	}
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}
