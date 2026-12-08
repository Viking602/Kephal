package terminal

import (
	"unicode/utf8"
)

const (
	trailing   uint8  = 3
	clusterBit uint32 = 1 << 31
)

// cell is a 16-byte pointer-free value type (GC noscan).
// Single-codepoint glyphs store their rune in ch (0 = blank).
// Multi-codepoint grapheme clusters store clusterBit | (index+1) into line.clusters.
type cell struct {
	ch   uint32
	fg   Color
	bg   Color
	attr Attr
	span uint8 // width-two leader (2) or trailing cell (3); zero is an ordinary cell
	_    uint16
}

func (c cell) style() Style {
	return Style{Foreground: c.fg, Background: c.bg, Attr: c.attr}
}

type line struct {
	id           int64
	rev          int64
	wrapAt       int // physical cells belonging to this soft-wrapped row, zero at a hard break
	used         int // upper bound on non-zero cells: cells[used:] are cell{}
	clusterBytes int
	hasWide      bool
	cells        []cell
	clusters     []string
	cache        *Row
}

func (l *line) addCluster(text string) uint32 {
	if n := len(l.clusters); n > 0 && l.clusters[n-1] == text {
		return clusterBit | uint32(n)
	}
	if len(l.clusters) >= max(len(l.cells)*2, 64) {
		l.compactClusters()
	}
	l.clusters = append(l.clusters, text)
	l.clusterBytes += len(text)
	return clusterBit | uint32(len(l.clusters))
}

func (l *line) compactClusters() {
	remap := make([]uint32, len(l.clusters))
	next := make([]string, 0, len(l.cells))
	bytes := 0
	for i := range l.used {
		ch := l.cells[i].ch
		if ch&clusterBit == 0 {
			continue
		}
		oldIdx := int(ch&^clusterBit) - 1
		if oldIdx < 0 || oldIdx >= len(l.clusters) {
			l.cells[i].ch = 0
			continue
		}
		if remap[oldIdx] == 0 {
			txt := l.clusters[oldIdx]
			next = append(next, txt)
			bytes += len(txt)
			remap[oldIdx] = clusterBit | uint32(len(next))
		}
		l.cells[i].ch = remap[oldIdx]
	}
	l.clusters = next
	l.clusterBytes = bytes
}

func (l *line) cellText(c cell) string {
	if c.ch == 0 {
		return ""
	}
	if c.ch&clusterBit != 0 {
		idx := int(c.ch&^clusterBit) - 1
		if idx >= 0 && idx < len(l.clusters) {
			return l.clusters[idx]
		}
		return ""
	}
	if c.ch < 0x80 {
		return ascii[c.ch]
	}
	return string(rune(c.ch))
}

func (l *line) cellNaturalWidth(c cell) int {
	if c.ch == 0 {
		return 1
	}
	if c.ch&clusterBit != 0 {
		return glyphWidth(l.cellText(c))
	}
	return runeWidth(rune(c.ch))
}

func (l *line) wire(index int) Row {
	if l.cache == nil {
		r := &Row{ID: l.id, Wrapped: l.wrapAt != 0}
		if l.wrapAt != len(l.cells) {
			r.WrapWidth = l.wrapAt
		}
		if l.used > 0 {
			type textSlice struct {
				runIdx     int
				start, end int
			}
			var runBuf [64]Run
			var sliceBuf [64]textSlice
			var txtBuf [2048]byte
			runs := runBuf[:0]
			slices := sliceBuf[:0]
			txtLen := 0

			const (
				kindNone = iota
				kindBlank
				kindASCII
				kindOther
			)
			prevKind := kindNone
			asciiStart := 0

			flushASCII := func() {
				if prevKind == kindASCII {
					n := txtLen - asciiStart
					if n == 1 {
						runs[len(runs)-1].Text = ascii[txtBuf[asciiStart]]
						txtLen = asciiStart
					} else if n > 1 {
						slices = append(slices, textSlice{len(runs) - 1, asciiStart, txtLen})
					}
				}
			}

			limit := min(l.used, len(l.cells))
			for i := range limit {
				c := l.cells[i]
				if c.span == trailing {
					continue
				}
				if c == (cell{}) {
					flushASCII()
					prevKind = kindNone
					continue
				}
				st := c.style()
				if c.span == 0 && len(runs) > 0 && st == runs[len(runs)-1].Style {
					last := &runs[len(runs)-1]
					if last.Col+last.Width == i {
						if c.ch == 0 && prevKind == kindBlank {
							last.Width++
							continue
						}
						if c.ch > 0 && c.ch < 0x80 && prevKind == kindASCII && txtLen < len(txtBuf) {
							txtBuf[txtLen] = byte(c.ch)
							txtLen++
							last.Width++
							continue
						}
					}
				}
				flushASCII()
				runs = append(runs, Run{Col: i, Width: max(int(c.span), 1), Style: st})
				switch {
				case c.ch == 0:
					prevKind = kindBlank
				case c.ch < 0x80 && c.span == 0 && txtLen < len(txtBuf):
					asciiStart = txtLen
					txtBuf[txtLen] = byte(c.ch)
					txtLen++
					prevKind = kindASCII
				case c.ch&clusterBit != 0:
					runs[len(runs)-1].Text = l.cellText(c)
					prevKind = kindOther
				default:
					var u [utf8.UTFMax]byte
					un := utf8.EncodeRune(u[:], rune(c.ch))
					if txtLen+un <= len(txtBuf) {
						start := txtLen
						copy(txtBuf[txtLen:], u[:un])
						txtLen += un
						slices = append(slices, textSlice{len(runs) - 1, start, txtLen})
					} else {
						runs[len(runs)-1].Text = string(rune(c.ch))
					}
					prevKind = kindOther
				}
			}
			flushASCII()

			if len(runs) > 0 {
				if txtLen > 0 {
					joined := string(txtBuf[:txtLen])
					for _, sp := range slices {
						runs[sp.runIdx].Text = joined[sp.start:sp.end]
					}
				}
				r.Runs = make([]Run, len(runs))
				copy(r.Runs, runs)
			}
		}
		l.cache = r
	}
	row := *l.cache
	row.Index = index
	return row
}

func (l *line) touch(rev int64) { l.rev, l.cache = rev, nil }

type savedCursor struct {
	row, col int
	style    Style
	pending  bool
	valid    bool
}

type screenBuffer struct {
	lines       []*line
	scrolled    int64 // last revision that moved the entire viewport
	row, col    int
	top, bottom int
	pending     bool
	saved       savedCursor
}

type screen struct {
	size                  Size
	main, alt             *screenBuffer
	altActive             bool
	nextRowID, rev        int64
	history               scrollback
	spareRows             []*line
	style                 Style
	defaultColors         DefaultColors
	title                 string
	loc                   locationTracker
	visible               bool
	cursorShape           int
	wrap, origin, insert  bool
	newline, appCursor    bool
	bracketedPaste, focus bool
	syncOutput            bool
	mouseMode             int
	mouseSGR              bool
	kittyKeys             int
	keyStack              []int
	charsets              [2]bool
	activeCharset         int
	tabStops              []bool
	hasLast               bool
	lastRow               int
	lastCol               int
	lastRune              rune
	lastCluster           string
	canJoinNext           bool
	clusterCache          [64]cachedCluster
	parser                parser
	graphics              graphics
	programStatus         programStatusStore
	statusRev             int64
	osc7577               osc7577State
}

func (s *screen) handleOSC7577(value string, rawLen int) {
	s.osc7577.handle(value, rawLen)
}

const historyLimit = 1 << 20

func newScreen(size Size) *screen {
	s := &screen{size: size, visible: true, wrap: true}
	s.main = s.newBuffer()
	s.resetTabs()
	return s
}

func (s *screen) clearLast() {
	s.hasLast, s.canJoinNext = false, false
}

func (s *screen) setLastSingle(row, col int, r rune, join bool) {
	s.hasLast, s.lastRow, s.lastCol, s.lastRune, s.canJoinNext = true, row, col, r, join
	if s.lastCluster != "" {
		s.lastCluster = ""
	}
}

func (s *screen) lastGlyph() string {
	if s.lastCluster != "" {
		return s.lastCluster
	}
	if s.lastRune == 0 {
		return ""
	}
	if s.lastRune < 0x80 {
		return ascii[s.lastRune]
	}
	return string(s.lastRune)
}

func (s *screen) newBuffer() *screenBuffer {
	b := &screenBuffer{lines: make([]*line, s.size.Rows), bottom: s.size.Rows - 1}
	for i := range b.lines {
		b.lines[i] = s.newLine()
	}
	return b
}

func (s *screen) newLine() *line {
	l := s.emptyLine()
	if blank := s.blank(); blank != (cell{}) {
		for i := range l.cells {
			l.cells[i] = blank
		}
		l.used = len(l.cells)
	}
	return l
}

func (s *screen) emptyLine() *line {
	s.nextRowID++
	cols := s.size.Cols
	if n := len(s.spareRows); n > 0 {
		l := s.spareRows[n-1]
		s.spareRows[n-1] = nil
		s.spareRows = s.spareRows[:n-1]
		if cap(l.cells) >= cols && cap(l.cells) <= max(cols*2, 128) {
			oldLen := len(l.cells)
			if l.used > 0 {
				clear(l.cells[:min(l.used, oldLen)])
			}
			if oldLen != cols {
				l.cells = l.cells[:cols]
				if cols > oldLen {
					clear(l.cells[oldLen:cols])
				}
			}
			if len(l.clusters) > 0 {
				clear(l.clusters)
				l.clusters = l.clusters[:0]
			}
			if l.cache != nil {
				l.cache = nil
			}
			l.id, l.rev = s.nextRowID, s.rev
			l.wrapAt, l.used, l.clusterBytes, l.hasWide = 0, 0, 0, false
			return l
		}
	}
	return &line{id: s.nextRowID, rev: s.rev, cells: make([]cell, cols)}
}

func (s *screen) recycleRow(l *line) {
	s.graphics.removeRow(l.id, s.rev)
	if len(s.spareRows) < max(s.size.Rows*2, 128) {
		s.spareRows = append(s.spareRows, l)
	}
}

func (s *screen) blank() cell {
	return cell{bg: s.style.Background}
}

func (s *screen) active() *screenBuffer {
	if s.altActive {
		return s.alt
	}
	return s.main
}

func (s *screen) resetTabs() {
	s.tabStops = make([]bool, s.size.Cols)
	for i := 8; i < len(s.tabStops); i += 8 {
		s.tabStops[i] = true
	}
}

func (s *screen) move(row, col int) {
	b := s.active()
	b.row, b.col = min(max(row, 0), s.size.Rows-1), min(max(col, 0), s.size.Cols-1)
	b.pending = false
	s.clearLast()
}

func (s *screen) tab(delta int) {
	b := s.active()
	col := b.col
	step := 1
	if delta < 0 {
		step, delta = -1, -delta
	}
	for range delta {
		for col+step >= 0 && col+step < s.size.Cols {
			col += step
			if s.tabStops[col] {
				break
			}
		}
	}
	s.move(b.row, col)
}

func (s *screen) lineFeed(reverse bool) {
	b := s.active()
	b.pending = false
	s.clearLast()
	if reverse {
		if b.row == b.top {
			s.scroll(b.top, b.bottom, -1, false)
		} else {
			b.row = max(b.row-1, 0)
		}
		return
	}
	if !s.altActive {
		s.observeCompletedLine(b.lines[b.row])
	}
	if b.row == b.bottom {
		if b.top == 0 && b.bottom == len(b.lines)-1 {
			s.scrollUpOne(b)
		} else {
			s.scroll(b.top, b.bottom, 1, true)
		}
	} else {
		b.row = min(b.row+1, s.size.Rows-1)
	}
}

func (s *screen) scrollUpOne(b *screenBuffer) {
	s.clearLast()
	evicted := b.lines[0]
	var fresh *line
	if !s.altActive {
		fresh = s.pushHistorySwap(evicted)
	} else {
		s.recycleRow(evicted)
		fresh = s.newLine()
	}
	copy(b.lines, b.lines[1:])
	b.lines[len(b.lines)-1] = fresh
	b.scrolled = s.rev
}

func (s *screen) scroll(top, bottom, delta int, record bool) {
	s.clearLast()
	b := s.active()
	n := min(abs(delta), bottom-top+1)
	if n == 0 {
		return
	}
	if delta > 0 {
		for _, l := range b.lines[top : top+n] {
			if record && top == 0 && !s.altActive {
				s.pushHistory(l)
			} else {
				s.recycleRow(l)
			}
		}
		copy(b.lines[top:bottom+1], b.lines[top+n:bottom+1])
		for i := bottom + 1 - n; i <= bottom; i++ {
			b.lines[i] = s.newLine()
		}
	} else {
		for _, l := range b.lines[bottom+1-n : bottom+1] {
			s.recycleRow(l)
		}
		copy(b.lines[top+n:bottom+1], b.lines[top:bottom+1-n])
		for i := top; i < top+n; i++ {
			b.lines[i] = s.newLine()
		}
	}
	if top == 0 && bottom == len(b.lines)-1 {
		b.scrolled = s.rev
	} else {
		for _, l := range b.lines[top : bottom+1] {
			l.rev = s.rev // Positions changed; cached cells remain valid.
		}
	}
}

func abs(n int) int {
	if n < 0 {
		return -n
	}
	return n
}

var ascii = func() (a [128]string) {
	for i := range a {
		a[i] = string(rune(i))
	}
	return a
}()

var decGraphicsRunes = [...]rune{
	'◆', '▒', '␉', '␌', '␍', '␊', '°', '±', '␤', '␋', '┘', '┐', '┌', '└', '┼', '⎺',
	'⎻', '─', '⎼', '⎽', '├', '┤', '┴', '┬', '│', '≤', '≥', 'π', '≠', '£', '·',
}

func (s *screen) putASCII(c byte) {
	if s.charsets[s.activeCharset] && c >= 0x60 && c <= 0x7e {
		s.putRune(decGraphicsRunes[c-0x60], 1)
		return
	}
	s.putRune(rune(c), 1)
}

func (s *screen) writeASCII(data []byte) int {
	if s.insert || !s.wrap || s.charsets[s.activeCharset] {
		for i, c := range data {
			if c < 0x20 || c >= 0x7f {
				return i
			}
			s.putASCII(c)
		}
		return len(data)
	}
	b := s.active()
	cols := s.size.Cols
	fg, bg, attr := s.style.Foreground, s.style.Background, s.style.Attr
	rev := s.rev
	newlineMode := s.newline
	at := 0
	haveLast := false
	var lastRow, lastCol int
	var lastByte byte

	for at < len(data) && data[at] >= 0x20 && data[at] < 0x7f {
		if b.pending {
			s.wrapLine(b)
		}
		limit := min(len(data)-at, cols-b.col)
		l := b.lines[b.row]
		cells := l.cells
		j := 0
		if !l.hasWide {
			// No width-2 cells exist on this line; 8-byte SWAR runs even on overwrites.
			for j+8 <= limit {
				w := loadUint64LE(data[at+j:])
				if !allPrintableASCII8(w) {
					break
				}
				dst := cells[b.col+j : b.col+j+8 : b.col+j+8]
				dst[0] = cell{ch: uint32(byte(w)), fg: fg, bg: bg, attr: attr}
				dst[1] = cell{ch: uint32(byte(w >> 8)), fg: fg, bg: bg, attr: attr}
				dst[2] = cell{ch: uint32(byte(w >> 16)), fg: fg, bg: bg, attr: attr}
				dst[3] = cell{ch: uint32(byte(w >> 24)), fg: fg, bg: bg, attr: attr}
				dst[4] = cell{ch: uint32(byte(w >> 32)), fg: fg, bg: bg, attr: attr}
				dst[5] = cell{ch: uint32(byte(w >> 40)), fg: fg, bg: bg, attr: attr}
				dst[6] = cell{ch: uint32(byte(w >> 48)), fg: fg, bg: bg, attr: attr}
				dst[7] = cell{ch: uint32(byte(w >> 56)), fg: fg, bg: bg, attr: attr}
				j += 8
			}
			for j < limit {
				c := data[at+j]
				if c < 0x20 || c >= 0x7f {
					break
				}
				cells[b.col+j] = cell{ch: uint32(c), fg: fg, bg: bg, attr: attr}
				j++
			}
		} else {
			for j < limit {
				c := data[at+j]
				if c < 0x20 || c >= 0x7f {
					break
				}
				col := b.col + j
				if cells[col].span != 0 {
					s.eraseCells(l, col, col+1)
				}
				cells[col] = cell{ch: uint32(c), fg: fg, bg: bg, attr: attr}
				j++
			}
		}
		endCol := b.col + j
		if endCol > l.used {
			l.used = endCol
		}
		l.rev, l.cache = rev, nil
		at += j
		haveLast, lastRow, lastCol, lastByte = true, b.row, endCol-1, data[at-1]
		b.col = endCol
		if b.col == cols {
			b.col--
			b.pending = true
		}
		// Consume \r\n directly inside the ASCII loop so multi-line output never bounces out.
		if !newlineMode && at+1 < len(data) && data[at] == '\r' && data[at+1] == '\n' {
			if !s.altActive {
				s.observeCompletedLine(l)
			}
			b.col, b.pending, haveLast = 0, false, false
			if b.row == b.bottom {
				if b.top == 0 && b.bottom == len(b.lines)-1 {
					s.scrollUpOne(b)
				} else {
					s.scroll(b.top, b.bottom, 1, true)
				}
			} else {
				b.row = min(b.row+1, s.size.Rows-1)
			}
			at += 2
		}
	}
	if haveLast {
		s.setLastSingle(lastRow, lastCol, rune(lastByte), false)
	} else if at > 0 {
		s.clearLast()
	}
	return at
}

func (s *screen) writeStandaloneUTF8(data []byte) int {
	b := s.active()
	cols := s.size.Cols
	fg, bg, attr := s.style.Foreground, s.style.Background, s.style.Attr
	rev := s.rev
	newlineMode := s.newline
	at := 0
	haveLast := false
	var lastRow, lastCol int
	var lastR rune

	for at < len(data) {
		b0 := data[at]
		if b0 >= 0x20 && b0 < 0x7f {
			if b.pending {
				s.wrapLine(b)
			}
			l := b.lines[b.row]
			limit := min(len(data)-at, cols-b.col)
			j := 0
			if !l.hasWide {
				for j < limit && data[at+j] >= 0x20 && data[at+j] < 0x7f {
					l.cells[b.col+j] = cell{ch: uint32(data[at+j]), fg: fg, bg: bg, attr: attr}
					j++
				}
			} else {
				for j < limit && data[at+j] >= 0x20 && data[at+j] < 0x7f {
					col := b.col + j
					if l.cells[col].span != 0 {
						s.eraseCells(l, col, col+1)
					}
					l.cells[col] = cell{ch: uint32(data[at+j]), fg: fg, bg: bg, attr: attr}
					j++
				}
			}
			endCol := b.col + j
			if endCol > l.used {
				l.used = endCol
			}
			l.rev, l.cache = rev, nil
			at += j
			haveLast, lastRow, lastCol, lastR = true, b.row, endCol-1, rune(data[at-1])
			b.col = endCol
			if b.col == cols {
				b.col--
				b.pending = true
			}
			if !newlineMode && at+1 < len(data) && data[at] == '\r' && data[at+1] == '\n' {
				if !s.altActive {
					s.observeCompletedLine(l)
				}
				b.col, b.pending, haveLast = 0, false, false
				if b.row == b.bottom {
					if b.top == 0 && b.bottom == len(b.lines)-1 {
						s.scrollUpOne(b)
					} else {
						s.scroll(b.top, b.bottom, 1, true)
					}
				} else {
					b.row = min(b.row+1, s.size.Rows-1)
				}
				at += 2
			}
			continue
		}
		if b0 < 0x80 {
			break
		}
		var r rune
		var sz, w int
		// Inline CJK Unified Ideographs (0xe4..0xe9 -> U+4000..U+9fff, width 2)
		if b0 >= 0xe4 && b0 <= 0xe9 && at+3 <= len(data) {
			b1, b2 := data[at+1], data[at+2]
			if b1&0xc0 == 0x80 && b2&0xc0 == 0x80 {
				safe := at+3 == len(data)
				if !safe {
					switch safeNextLead[data[at+3]] {
					case 1:
						safe = true
					case 2:
						safe = cannotExtendSlow(data[at+3:])
					}
				}
				if safe {
					r = rune(b0&0x0f)<<12 | rune(b1&0x3f)<<6 | rune(b2&0x3f)
					sz, w = 3, 2
				}
			}
		}
		if sz == 0 {
			var ok bool
			r, sz, w, ok = decodeStandaloneSlow(data[at:])
			if !ok {
				break
			}
		}
		w = min(w, cols)
		if b.pending || b.col+w > cols {
			if s.wrap {
				s.wrapLine(b)
			} else {
				b.col = cols - w
			}
		}
		b.pending = false
		l := b.lines[b.row]
		col := b.col
		if l.hasWide && col < l.used && (l.cells[col].span != 0 || (w == 2 && col+1 < l.used && l.cells[col+1].span != 0)) {
			s.eraseCells(l, col, col+w)
		}
		if w == 2 {
			l.cells[col] = cell{ch: uint32(r), fg: fg, bg: bg, attr: attr, span: 2}
			l.cells[col+1] = cell{fg: fg, bg: bg, attr: attr, span: trailing}
			l.hasWide = true
		} else {
			l.cells[col] = cell{ch: uint32(r), fg: fg, bg: bg, attr: attr}
		}
		endCol := col + w
		if endCol > l.used {
			l.used = endCol
		}
		l.rev, l.cache = rev, nil
		haveLast, lastRow, lastCol, lastR = true, b.row, col, r
		b.col = endCol
		if b.col == cols {
			b.col--
			b.pending = s.wrap
		}
		at += sz
		if !newlineMode && at+1 < len(data) && data[at] == '\r' && data[at+1] == '\n' {
			if !s.altActive {
				s.observeCompletedLine(l)
			}
			b.col, b.pending, haveLast = 0, false, false
			if b.row == b.bottom {
				if b.top == 0 && b.bottom == len(b.lines)-1 {
					s.scrollUpOne(b)
				} else {
					s.scroll(b.top, b.bottom, 1, true)
				}
			} else {
				b.row = min(b.row+1, s.size.Rows-1)
			}
			at += 2
		}
	}
	if haveLast {
		s.setLastSingle(lastRow, lastCol, lastR, false)
	} else if at > 0 {
		s.clearLast()
	}
	return at
}

// Segment a bounded run once when multi-codepoint grapheme clusters may be
// present. Including the previous cell gives an incomplete flag, combining
// sequence or ZWJ emoji the same boundaries across PTY reads.
func (s *screen) writeUnicode(data []byte) int {
	const maxClusterBytes = 128
	var buf [256]rune
	n, prefix := 0, 0
	if s.hasLast {
		if s.lastCluster != "" {
			if len(s.lastCluster) < maxClusterBytes {
				for _, r := range s.lastCluster {
					buf[prefix] = r
					prefix++
				}
				n = prefix
			}
		} else if s.lastRune != 0 {
			buf[0] = s.lastRune
			prefix = 1
			n = 1
		}
	}
	used := 0
	for used < len(data) && n < len(buf) {
		b := data[used]
		if b < 0x20 || b == 0x7f || b < 0x80 && s.charsets[s.activeCharset] {
			break
		}
		if b < 0x80 && used > 0 && !isJoinerOrPrepend(buf[n-1]) {
			break
		}
		r, size := rune(b), 1
		if b >= 0x80 {
			r, size = utf8.DecodeRune(data[used:])
			if size == 1 && !utf8.FullRune(data[used:]) {
				break
			}
		}
		buf[n] = r
		n++
		used += size
	}
	if n == prefix {
		return 0
	}
	emitCluster := func(start, end int) {
		if end <= prefix {
			return
		}
		extend := start < prefix
		part := buf[start:end]
		for len(part) > 0 {
			chunk := part
			size := 0
			for i, r := range chunk {
				rl := max(utf8.RuneLen(r), 1)
				if size+rl > maxClusterBytes && i > 0 {
					chunk = chunk[:i]
					break
				}
				size += rl
			}
			if len(chunk) == 1 && !extend {
				r := chunk[0]
				if r < 0x80 {
					s.putASCII(byte(r))
				} else {
					s.putRune(r, runeWidth(r))
				}
			} else {
				text, gw := s.internCluster(chunk)
				w := min(gw, s.size.Cols)
				if extend {
					s.extendGlyph(text, w)
				} else {
					s.putCluster(text, w)
				}
			}
			part = part[len(chunk):]
			extend = false
		}
	}
	clusterStart := 0
	prevProp := classifyGCB(buf[0])
	state := initialGCBState(prevProp)
	for i := 1; i < n; i++ {
		currProp := classifyGCB(buf[i])
		brk, nextState := stepGCB(prevProp, state, currProp)
		if brk {
			emitCluster(clusterStart, i)
			clusterStart = i
		}
		prevProp, state = currProp, nextState
	}
	emitCluster(clusterStart, n)
	return used
}

func (s *screen) extendGlyph(text string, width int) {
	b := s.active()
	l, col := b.lines[s.lastRow], s.lastCol
	c := l.cells[col]
	lastR, _ := utf8.DecodeLastRuneInString(text)
	if width == max(int(c.span), 1) {
		l.cells[col].ch = l.addCluster(text)
		l.touch(s.rev)
		s.lastRune, s.lastCluster, s.canJoinNext = lastR, text, isJoinerOrPrepend(lastR)
		return
	}
	// A variation selector can change the width, including at the margin.
	st := c.style()
	s.eraseCells(l, col, col+max(int(c.span), 1))
	b.col, b.pending = col, false
	style := s.style
	s.style = st
	s.putCluster(text, width)
	s.style = style
}

func (s *screen) putRune(r rune, n int) {
	b := s.active()
	n = min(n, s.size.Cols)
	if b.pending || b.col+n > s.size.Cols {
		if s.wrap {
			s.wrapLine(b)
		} else {
			b.col = s.size.Cols - n
		}
	}
	b.pending = false
	l := b.lines[b.row]
	if s.insert {
		s.shiftCells(l, b.col, n)
	}
	if l.hasWide && b.col < l.used && (l.cells[b.col].span != 0 || n > 1) {
		s.eraseCells(l, b.col, b.col+n)
	}
	s.setLastSingle(b.row, b.col, r, isJoinerOrPrepend(r))
	fg, bg, attr := s.style.Foreground, s.style.Background, s.style.Attr
	if n == 2 {
		l.cells[b.col] = cell{ch: uint32(r), fg: fg, bg: bg, attr: attr, span: 2}
		l.cells[b.col+1] = cell{fg: fg, bg: bg, attr: attr, span: trailing}
		l.hasWide = true
	} else {
		l.cells[b.col] = cell{ch: uint32(r), fg: fg, bg: bg, attr: attr}
	}
	endCol := b.col + n
	if endCol > l.used {
		l.used = endCol
	}
	l.touch(s.rev)
	b.col = endCol
	if b.col == s.size.Cols {
		b.col--
		b.pending = s.wrap
	}
}

func (s *screen) putCluster(g string, n int) {
	r, rw := utf8.DecodeRuneInString(g)
	if rw == len(g) {
		s.putRune(r, n)
		return
	}
	b := s.active()
	n = min(n, s.size.Cols)
	if b.pending || b.col+n > s.size.Cols {
		if s.wrap {
			s.wrapLine(b)
		} else {
			b.col = s.size.Cols - n
		}
	}
	b.pending = false
	l := b.lines[b.row]
	if s.insert {
		s.shiftCells(l, b.col, n)
	}
	if l.hasWide && b.col < l.used && (l.cells[b.col].span != 0 || n > 1) {
		s.eraseCells(l, b.col, b.col+n)
	}
	lastR, _ := utf8.DecodeLastRuneInString(g)
	s.hasLast, s.lastRow, s.lastCol, s.lastRune, s.lastCluster, s.canJoinNext = true, b.row, b.col, lastR, g, isJoinerOrPrepend(lastR)
	ch := l.addCluster(g)
	fg, bg, attr := s.style.Foreground, s.style.Background, s.style.Attr
	if n == 2 {
		l.cells[b.col] = cell{ch: ch, fg: fg, bg: bg, attr: attr, span: 2}
		l.cells[b.col+1] = cell{fg: fg, bg: bg, attr: attr, span: trailing}
		l.hasWide = true
	} else {
		l.cells[b.col] = cell{ch: ch, fg: fg, bg: bg, attr: attr}
	}
	endCol := b.col + n
	if endCol > l.used {
		l.used = endCol
	}
	l.touch(s.rev)
	b.col = endCol
	if b.col == s.size.Cols {
		b.col--
		b.pending = s.wrap
	}
}

func (s *screen) putGlyph(g string, n int) {
	s.putCluster(g, n)
}

func (s *screen) wrapLine(b *screenBuffer) {
	row := b.lines[b.row]
	if b.pending {
		row.wrapAt = len(row.cells)
	} else {
		// A wide glyph moves to the next row with one column to spare.
		s.eraseCells(row, b.col, len(row.cells))
		row.wrapAt = b.col
	}
	row.touch(s.rev)
	s.lineFeed(false)
	b.col = 0
}

func (s *screen) eraseCells(l *line, start, end int) {
	end = min(end, len(l.cells))
	if start >= end {
		return
	}
	if l.hasWide {
		if start < l.used && l.cells[start].span == trailing && start > 0 {
			start--
		}
		if end < l.used && l.cells[end].span == trailing {
			end++
		}
	}
	blank := s.blank()
	if blank == (cell{}) {
		if start < l.used {
			clearEnd := min(end, l.used)
			clear(l.cells[start:clearEnd])
			if end >= l.used {
				l.used = start
				if start == 0 {
					l.hasWide = false
				}
			}
		}
	} else {
		if start == 0 && end >= l.used {
			l.hasWide = false
		}
		for i := start; i < end; i++ {
			l.cells[i] = blank
		}
		if end > l.used {
			l.used = end
		}
	}
	if end == len(l.cells) {
		l.wrapAt = 0
	}
	l.touch(s.rev)
}

func (s *screen) shiftCells(l *line, at, delta int) {
	n := min(abs(delta), len(l.cells)-at)
	if n == 0 {
		return
	}
	if l.hasWide && at < l.used && l.cells[at].span == trailing {
		s.eraseCells(l, at, at+1)
	}
	if delta > 0 {
		l.used = min(len(l.cells), max(l.used, at)+n)
		copy(l.cells[at+n:l.used], l.cells[at:l.used-n])
		s.eraseCells(l, at, at+n)
	} else {
		copy(l.cells[at:], l.cells[at+n:])
		s.eraseCells(l, len(l.cells)-n, len(l.cells))
	}
	if l.hasWide {
		limit := min(l.used, len(l.cells))
		blank := s.blank()
		for i := range limit {
			c := l.cells[i]
			if c.span == 2 && (i+1 == len(l.cells) || l.cells[i+1].span != trailing) ||
				c.span == trailing && (i == 0 || l.cells[i-1].span != 2) {
				l.cells[i] = blank
				if blank != (cell{}) && i+1 > l.used {
					l.used = i + 1
				}
			}
		}
	}
	l.touch(s.rev)
}

func (s *screen) saveCursor() {
	b := s.active()
	b.saved = savedCursor{row: b.row, col: b.col, style: s.style, pending: b.pending, valid: true}
}

func (s *screen) restoreCursor() {
	b := s.active()
	s.move(b.saved.row, b.saved.col)
	s.style, b.pending = b.saved.style, b.saved.pending
}

func (s *screen) alternate(mode int, on bool) {
	if on == s.altActive {
		return
	}
	if on {
		if mode == 1049 {
			s.saveCursor()
		}
		if s.alt == nil || mode == 1049 {
			s.alt = s.newBuffer()
		}
		s.altActive = true
	} else {
		if mode == 1047 || mode == 1049 {
			for _, l := range s.alt.lines {
				s.graphics.removeRow(l.id, s.rev)
			}
			s.alt = nil
		}
		s.altActive = false
		if mode == 1049 {
			s.restoreCursor()
		}
	}
	for _, l := range s.active().lines {
		l.rev = s.rev
	}
	s.graphics.changed = s.rev
	s.clearLast()
}

func (s *screen) resize(size Size) {
	old := s.size
	s.size = size
	if old.Cols == size.Cols && old.Rows == size.Rows {
		return
	}
	if old.Cols != size.Cols {
		s.reflowMain()
		tabs := s.tabStops
		s.resetTabs()
		copy(s.tabStops, tabs)
	} else {
		s.resizeMainHeight()
	}
	if s.alt != nil {
		s.resizeAlternate()
	}
	if s.altActive || s.hasLast && (s.lastRow != s.main.row || s.lastCol >= size.Cols) {
		s.clearLast()
	}
	for _, b := range []*screenBuffer{s.main, s.alt} {
		if b == nil {
			continue
		}
		if b.bottom == old.Rows-1 {
			b.bottom = size.Rows - 1
		}
		b.bottom = min(b.bottom, size.Rows-1)
		if b.top >= b.bottom {
			b.top, b.bottom = 0, size.Rows-1
		}
	}
	s.graphics.changed = s.rev
}
