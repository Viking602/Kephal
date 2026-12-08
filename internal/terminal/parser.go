package terminal

import (
	"bytes"
	"fmt"
	"strconv"
	"strings"
)

const (
	ground = iota
	escape
	csi
	controlString
	stringEscape
	charset0
	charset1
)

const maxControlPayload = 12 << 20

type parser struct {
	state    int
	kind     byte
	params   []byte
	payload  []byte
	overlong bool
	utf8Tail []byte
	replies  []byte
	depth    int
}

func (p *parser) feed(s *screen, data []byte) []byte {
	if len(p.utf8Tail) > 0 {
		data = append(p.utf8Tail, data...)
		p.utf8Tail = nil
	}
	for len(data) > 0 {
		if p.state == ground {
			b := data[0]
			if b >= 0x20 && b < 0x7f && !s.canJoinNext {
				data = data[s.writeASCII(data):]
				continue
			}
			if b == '\r' && len(data) >= 2 && data[1] == '\n' && !s.newline {
				bf := s.active()
				if !s.altActive {
					s.observeCompletedLine(bf.lines[bf.row])
				}
				bf.col, bf.pending = 0, false
				s.clearLast()
				if bf.row == bf.bottom {
					if bf.top == 0 && bf.bottom == len(bf.lines)-1 {
						s.scrollUpOne(bf)
					} else {
						s.scroll(bf.top, bf.bottom, 1, true)
					}
				} else {
					bf.row = min(bf.row+1, s.size.Rows-1)
				}
				data = data[2:]
				continue
			}
			if b == 0x1b && len(data) >= 3 && data[1] == '[' {
				// A complete CSI in this read can borrow the input. Split sequences
				// and embedded control characters use the incremental state machine.
				i := 2
				for i < len(data) && i < 514 && data[i] >= 0x30 && data[i] <= 0x3f {
					i++
				}
				if i < len(data) && data[i] >= 0x40 && data[i] <= 0x7e {
					p.dispatchCSI(s, data[2:i], data[i])
					data = data[i+1:]
					continue
				}
			}
			if b >= 0x80 {
				if !s.insert && s.wrap && !s.charsets[s.activeCharset] && !s.canJoinNext {
					if used := s.writeStandaloneUTF8(data); used > 0 {
						data = data[used:]
						continue
					}
				}
				n := s.writeUnicode(data)
				if n == 0 {
					p.utf8Tail = append(p.utf8Tail[:0], data...)
					break
				}
				data = data[n:]
				continue
			}
			if b >= 0x20 && b < 0x7f && s.canJoinNext && !s.charsets[s.activeCharset] {
				n := s.writeUnicode(data)
				data = data[n:]
				continue
			}
		}
		p.byte(s, data[0])
		data = data[1:]
	}
	if !s.altActive && s.main != nil && s.main.row >= 0 && s.main.row < len(s.main.lines) {
		s.observeCursorLine(s.main.lines[s.main.row])
	}
	out := p.replies
	p.replies = nil
	return out
}

func (p *parser) byte(s *screen, b byte) {
	if b == 0x18 || b == 0x1a {
		p.state, p.payload = ground, nil
		return
	}
	switch p.state {
	case controlString:
		switch {
		case b == 0x1b:
			p.state = stringEscape
		case b == 0x07 && p.kind == ']':
			p.finishString(s, 1)
		case !p.overlong:
			if len(p.payload) >= maxControlPayload {
				p.overlong, p.payload = true, nil
			} else {
				p.payload = append(p.payload, b)
			}
		}
		return
	case stringEscape:
		if b == '\\' {
			p.finishString(s, 2)
		} else if b == 0x1b && p.kind == 'P' &&
			(p.overlong || bytes.HasPrefix(p.payload, []byte("tmux;"))) {
			p.state = controlString
			if !p.overlong {
				if len(p.payload) < maxControlPayload {
					p.payload = append(p.payload, b)
				} else {
					p.overlong, p.payload = true, nil
				}
			}
		} else {
			p.state, p.payload = escape, nil
			p.byte(s, b)
		}
		return
	}
	if b == 0x1b {
		p.state = escape
		return
	}
	if b < 0x20 {
		p.control(s, b)
		return
	}
	if b == 0x7f {
		return
	}
	switch p.state {
	case escape:
		p.state = ground
		bf := s.active()
		switch b {
		case '[':
			p.state, p.params, p.overlong = csi, p.params[:0], false
		case ']', 'P', '_', 'X', '^':
			p.state, p.kind, p.payload, p.overlong = controlString, b, nil, false
		case '(':
			p.state = charset0
		case ')':
			p.state = charset1
		case '7':
			s.saveCursor()
		case '8':
			s.restoreCursor()
		case 'D':
			s.lineFeed(false)
		case 'E':
			s.lineFeed(false)
			s.move(bf.row, 0)
		case 'M':
			s.lineFeed(true)
		case 'H':
			s.tabStops[bf.col] = true
		case 'c':
			s.reset()
		}
	case charset0, charset1:
		s.charsets[p.state-charset0] = b == '0'
		p.state = ground
	case csi:
		if b >= 0x40 && b <= 0x7e {
			p.state = ground
			if !p.overlong {
				p.dispatchCSI(s, p.params, b)
			}
		} else if len(p.params) < 512 {
			p.params = append(p.params, b)
		} else {
			p.overlong = true
		}
	}
}

func (p *parser) control(s *screen, b byte) {
	bf := s.active()
	switch b {
	case '\r':
		s.move(bf.row, 0)
	case '\n', '\v', '\f':
		s.lineFeed(false)
		if s.newline {
			s.move(bf.row, 0)
		}
	case '\t':
		s.tab(1)
	case '\b':
		s.move(bf.row, bf.col-1)
	case 0x0e:
		s.activeCharset = 1
	case 0x0f:
		s.activeCharset = 0
	}
}

func (p *parser) reply(text string) {
	if len(p.replies)+len(text) <= 64<<10 {
		p.replies = append(p.replies, text...)
	}
}

func (p *parser) finishString(s *screen, termLen int) {
	data, kind, overlong := p.payload, p.kind, p.overlong
	p.state, p.payload = ground, nil
	if overlong {
		return
	}
	switch kind {
	case ']':
		command, value, ok := strings.Cut(string(data), ";")
		if !ok {
			return
		}
		switch command {
		case "0", "2":
			if len(value) <= 1024 {
				s.handleOSCTitle(value)
			}
		case "7":
			if len(value) <= 2048 {
				s.handleOSC7(value)
			}
		case "10", "11":
			if value == "?" {
				color, fallback := s.defaultColors.Foreground, uint8(0xde)
				if command == "11" {
					color, fallback = s.defaultColors.Background, 0x16
				}
				r, g, b, ok := color.RGB()
				if !ok {
					r, g, b = fallback, fallback, fallback
				}
				p.reply(fmt.Sprintf("\x1b]%s;rgb:%04x/%04x/%04x\x1b\\", command, uint16(r)*0x101, uint16(g)*0x101, uint16(b)*0x101))
			}
		case "133":
			s.handleOSC133(value)
		case "1337":
			s.itermImage(value)
		case "7501":
			s.handleOSC7501(p, value, 2+len(data)+termLen)
		case "7577":
			s.handleOSC7577(value, 2+len(data)+termLen)
		}
	case '_':
		if len(data) > 0 && data[0] == 'G' {
			p.reply(s.kittyImage(string(data[1:])))
		}
	case 'P':
		if inner, ok := bytes.CutPrefix(data, []byte("tmux;")); ok {
			if p.depth < 4 {
				wrapped := parser{depth: p.depth + 1}
				p.reply(string(wrapped.feed(s, inner)))
			}
		} else if i := bytes.IndexByte(data, 'q'); i >= 0 && numericParams(data[:i]) {
			s.sixelImage(data[:i], data[i+1:])
		}
	}
}

func numericParams(data []byte) bool {
	for _, b := range data {
		if (b < '0' || b > '9') && b != ';' {
			return false
		}
	}
	return true
}

func number(text string) int {
	n, _ := strconv.Atoi(text)
	return min(max(n, 0), 1<<20)
}

func param(params []int, i, fallback int) int {
	if i >= len(params) || params[i] == 0 {
		return fallback
	}
	return params[i]
}

func (p *parser) dispatchCSI(s *screen, raw []byte, final byte) {
	if final == 'm' {
		s.sgr(raw)
		return
	}
	if len(raw) == 0 {
		switch final {
		case 'H', 'f':
			s.home()
			return
		case 'K':
			s.eraseLine(0)
			return
		}
	}
	prefix := byte(0)
	if len(raw) > 0 && raw[0] >= 0x3c && raw[0] <= 0x3f {
		prefix, raw = raw[0], raw[1:]
	}
	var intermediate byte
	if n := len(raw); n > 0 && raw[n-1] >= 0x20 && raw[n-1] <= 0x2f {
		intermediate, raw = raw[n-1], raw[:n-1]
	}
	var params [12]int
	ps := params[:0]
	for {
		value, tail := csiNumber(raw)
		ps = append(ps, value)
		if len(tail) == 0 {
			break
		}
		if tail[0] != ';' {
			return
		}
		raw = tail[1:]
	}
	n := param(ps, 0, 1)
	b := s.active()
	if final == 'h' || final == 'l' {
		for _, mode := range ps {
			s.setMode(prefix == '?', mode, final == 'h')
		}
		return
	}
	if final == 'u' && prefix != 0 {
		s.keyboardMode(p, prefix, ps)
		return
	}
	if final == 'p' && intermediate == '$' {
		mode := s.queryMode(prefix == '?', n)
		mark := ""
		if prefix == '?' {
			mark = "?"
		}
		p.reply(fmt.Sprintf("\x1b[%s%d;%d$y", mark, n, mode))
		return
	}
	if final == 'c' {
		if prefix == '>' {
			p.reply("\x1b[>0;1;0c")
		} else if prefix == 0 {
			p.reply("\x1b[?62;4;6;22c")
		}
		return
	}
	if final == 'n' {
		switch n {
		case 5:
			p.reply("\x1b[0n")
		case 6:
			row := b.row + 1
			if s.origin {
				row -= b.top
			}
			mark := ""
			if prefix == '?' {
				mark = "?"
			}
			p.reply(fmt.Sprintf("\x1b[%s%d;%dR", mark, row, b.col+1))
		}
		return
	}
	if final == 'S' && prefix == '?' {
		switch n {
		case 1:
			p.reply("\x1b[?1;0;256S")
		case 2:
			p.reply("\x1b[?2;0;4096;4096S")
		}
		return
	}
	if prefix != 0 && !(prefix == '?' && (final == 'J' || final == 'K')) {
		return
	}
	top, bottom := 0, s.size.Rows-1
	if s.origin || b.row >= b.top && b.row <= b.bottom {
		top, bottom = b.top, b.bottom
	}
	switch final {
	case 'A':
		s.move(max(b.row-n, top), b.col)
	case 'B', 'e':
		s.move(min(b.row+n, bottom), b.col)
	case 'C', 'a':
		s.move(b.row, b.col+n)
	case 'D':
		s.move(b.row, b.col-n)
	case 'E':
		s.move(min(b.row+n, bottom), 0)
	case 'F':
		s.move(max(b.row-n, top), 0)
	case 'G', 0x60:
		s.move(b.row, n-1)
	case 'H', 'f', 'd':
		row, col := n-1, param(ps, 1, 1)-1
		if final == 'd' {
			col = b.col
		}
		if s.origin {
			row = min(row+b.top, b.bottom)
		}
		s.move(row, col)
	case 'I':
		s.tab(min(n, s.size.Cols))
	case 'Z':
		s.tab(-min(n, s.size.Cols))
	case 'J':
		s.eraseDisplay(ps[0])
	case 'K':
		s.eraseLine(ps[0])
	case 'X':
		s.eraseCells(b.lines[b.row], b.col, b.col+n)
		s.clearLast()
	case '@':
		s.shiftCells(b.lines[b.row], b.col, n)
		s.clearLast()
	case 'P':
		s.shiftCells(b.lines[b.row], b.col, -n)
		s.clearLast()
	case 'L', 'M':
		if b.row >= b.top && b.row <= b.bottom {
			if final == 'L' {
				n = -n
			}
			s.scroll(b.row, b.bottom, n, false)
			s.move(b.row, 0)
		}
	case 'S', 'T':
		if final == 'T' {
			n = -n
		}
		s.scroll(b.top, b.bottom, n, final == 'S')
		s.clearLast()
	case 'r':
		a, z := n-1, param(ps, 1, s.size.Rows)-1
		a, z = min(a, s.size.Rows-1), min(z, s.size.Rows-1)
		if a < z {
			b.top, b.bottom = a, z
			s.home()
		}
	case 'g':
		switch ps[0] {
		case 0:
			s.tabStops[b.col] = false
		case 3:
			clear(s.tabStops)
		}
	case 's':
		s.saveCursor()
	case 'u':
		s.restoreCursor()
	case 'q':
		if intermediate == ' ' {
			s.cursorShape = min(ps[0], 6)
		}
	case 'b':
		count := min(n, s.size.Cols*s.size.Rows)
		if s.lastCluster != "" {
			g := s.lastCluster
			w := glyphWidth(g)
			for range count {
				s.putCluster(g, w)
			}
		} else if s.lastRune != 0 {
			r := s.lastRune
			w := runeWidth(r)
			for range count {
				s.putRune(r, w)
			}
		}
	case 't':
		switch n {
		case 14:
			p.reply(fmt.Sprintf("\x1b[4;%d;%dt", s.size.Rows*s.size.CellHeight, s.size.Cols*s.size.CellWidth))
		case 16:
			p.reply(fmt.Sprintf("\x1b[6;%d;%dt", s.size.CellHeight, s.size.CellWidth))
		case 18:
			p.reply(fmt.Sprintf("\x1b[8;%d;%dt", s.size.Rows, s.size.Cols))
		}
	}
}

func (s *screen) reset() {
	s.clearHistory()
	s.style = Style{}
	s.wrap, s.visible = true, true
	s.origin, s.insert, s.newline, s.appCursor = false, false, false, false
	s.bracketedPaste, s.focus, s.mouseSGR, s.syncOutput = false, false, false, false
	s.altActive, s.alt = false, nil
	s.clearLast()
	s.lastRune, s.lastCluster = 0, ""
	s.mouseMode, s.cursorShape, s.kittyKeys = 0, 0, 0
	s.keyStack, s.activeCharset, s.charsets = nil, 0, [2]bool{}
	s.main = s.newBuffer()
	s.resetTabs()
	s.graphics.clear(s.rev)
	if s.programStatus.clearAll() {
		s.statusRev = s.rev
	}
}

func (s *screen) home() {
	row := 0
	if s.origin {
		row = s.active().top
	}
	s.move(row, 0)
}

func (s *screen) setMode(private bool, mode int, on bool) {
	if !private {
		switch mode {
		case 4:
			s.insert = on
		case 20:
			s.newline = on
		}
		return
	}
	switch mode {
	case 1:
		s.appCursor = on
	case 6:
		s.origin = on
		s.home()
	case 7:
		s.wrap = on
		if !on {
			s.active().pending = false
		}
	case 25:
		s.visible = on
	case 47, 1047, 1049:
		s.alternate(mode, on)
	case 1048:
		if on {
			s.saveCursor()
		} else {
			s.restoreCursor()
		}
	case 9, 1000, 1002, 1003:
		if on {
			s.mouseMode = mode
		} else if s.mouseMode == mode {
			s.mouseMode = 0
		}
	case 1004:
		s.focus = on
	case 1006:
		s.mouseSGR = on
	case 2004:
		s.bracketedPaste = on
	case 2026:
		s.syncOutput = on
	}
}

func (s *screen) queryMode(private bool, mode int) int {
	value := false
	if !private {
		switch mode {
		case 4:
			value = s.insert
		case 20:
			value = s.newline
		default:
			return 0
		}
	} else {
		switch mode {
		case 1:
			value = s.appCursor
		case 6:
			value = s.origin
		case 7:
			value = s.wrap
		case 25:
			value = s.visible
		case 9, 1000, 1002, 1003:
			value = s.mouseMode == mode
		case 47, 1047, 1049:
			value = s.altActive
		case 1004:
			value = s.focus
		case 1006:
			value = s.mouseSGR
		case 2004:
			value = s.bracketedPaste
		case 2026:
			value = s.syncOutput
		default:
			return 0
		}
	}
	if value {
		return 1
	}
	return 2
}

func (s *screen) keyboardMode(p *parser, prefix byte, ps []int) {
	switch prefix {
	case '>':
		if len(s.keyStack) < 32 {
			s.keyStack = append(s.keyStack, s.kittyKeys)
		}
		s.kittyKeys = ps[0] & 1
	case '<':
		for range min(param(ps, 0, 1), 32) {
			if len(s.keyStack) == 0 {
				s.kittyKeys = 0
				break
			}
			i := len(s.keyStack) - 1
			s.kittyKeys, s.keyStack = s.keyStack[i], s.keyStack[:i]
		}
	case '=':
		flags := ps[0] & 1
		switch param(ps, 1, 1) {
		case 1:
			s.kittyKeys = flags
		case 2:
			s.kittyKeys |= flags
		case 3:
			s.kittyKeys &^= flags
		}
	case '?':
		p.reply(fmt.Sprintf("\x1b[?%du", s.kittyKeys))
	}
}

func (s *screen) eraseLine(mode int) {
	b := s.active()
	l := b.lines[b.row]
	switch mode {
	case 0:
		s.eraseCells(l, b.col, s.size.Cols)
	case 1:
		s.eraseCells(l, 0, b.col+1)
	case 2:
		s.eraseCells(l, 0, s.size.Cols)
		s.graphics.removeRow(l.id, s.rev)
	}
	s.clearLast()
}

func (s *screen) eraseDisplay(mode int) {
	b := s.active()
	switch mode {
	case 0:
		s.eraseLine(0)
		for _, l := range b.lines[b.row+1:] {
			s.eraseCells(l, 0, s.size.Cols)
			s.graphics.removeRow(l.id, s.rev)
		}
	case 1:
		s.eraseLine(1)
		for _, l := range b.lines[:b.row] {
			s.eraseCells(l, 0, s.size.Cols)
			s.graphics.removeRow(l.id, s.rev)
		}
	case 2:
		for _, l := range b.lines {
			s.eraseCells(l, 0, s.size.Cols)
			s.graphics.removeRow(l.id, s.rev)
		}
	case 3:
		s.clearHistory()
	}
	s.clearLast()
}

// csiNumber consumes a numeric field. Empty fields have value zero.
func csiNumber(raw []byte) (int, []byte) {
	var n int
	for len(raw) > 0 && raw[0] >= '0' && raw[0] <= '9' {
		n = min(n*10+int(raw[0]-'0'), 1<<20)
		raw = raw[1:]
	}
	return n, raw
}

func (s *screen) sgr(raw []byte) {
	// Fast path for SGR reset (\x1b[m, \x1b[0m) and basic 8-color foreground (\x1b[30m..\x1b[37m).
	switch len(raw) {
	case 0:
		s.style = Style{}
		return
	case 1:
		if raw[0] == '0' {
			s.style = Style{}
			return
		}
		if raw[0] == '1' {
			s.style.Attr |= Bold
			return
		}
		if raw[0] == '2' {
			s.style.Attr |= Faint
			return
		}
	case 2:
		if raw[0] == '3' && raw[1] >= '0' && raw[1] <= '7' {
			s.style.Foreground = IndexedColor(int(raw[1] - '0'))
			return
		}
		if raw[0] == '3' && raw[1] == '9' {
			s.style.Foreground = 0
			return
		}
	case 4:
		if raw[1] == ';' && raw[2] == '3' && raw[3] >= '0' && raw[3] <= '7' {
			switch raw[0] {
			case '0':
				s.style = Style{Foreground: IndexedColor(int(raw[3] - '0'))}
				return
			case '1':
				s.style.Attr |= Bold
				s.style.Foreground = IndexedColor(int(raw[3] - '0'))
				return
			case '2':
				s.style.Attr |= Faint
				s.style.Foreground = IndexedColor(int(raw[3] - '0'))
				return
			}
		}
	}
	if len(raw) >= 10 && raw[0] == '3' && raw[1] == '8' && raw[2] == ';' && raw[3] == '2' && raw[4] == ';' {
		r, t1 := csiNumber(raw[5:])
		if len(t1) > 0 && t1[0] == ';' {
			g, t2 := csiNumber(t1[1:])
			if len(t2) > 0 && t2[0] == ';' {
				b, t3 := csiNumber(t2[1:])
				if len(t3) == 0 {
					s.style.Foreground = RGBColor(r, g, b)
					return
				}
				if t3[0] == ';' {
					s.style.Foreground = RGBColor(r, g, b)
					raw = t3[1:]
				}
			}
		}
	}
	for {
		n, tail := csiNumber(raw)
		if len(tail) != 0 && tail[0] != ';' && tail[0] != ':' {
			return
		}
		if n == 38 || n == 48 || n == 58 {
			var c Color
			c, tail = sgrColor(tail)
			if c != 0 {
				switch n {
				case 38:
					s.style.Foreground = c
				case 48:
					s.style.Background = c
				}
			}
		} else {
			s.attribute(n)
		}
		// Unused colon subparameters belong to the current attribute.
		for len(tail) > 0 && tail[0] == ':' {
			_, tail = csiNumber(tail[1:])
		}
		if len(tail) == 0 || tail[0] != ';' {
			return
		}
		raw = tail[1:]
	}
}

// Indexed and RGB colors accept both xterm's semicolon form and the colon
// form, which may carry a color space before the three RGB components.
func sgrColor(raw []byte) (Color, []byte) {
	if len(raw) == 0 {
		return 0, raw
	}
	sep := raw[0]
	mode, tail := csiNumber(raw[1:])
	if len(tail) == 0 || tail[0] != sep {
		return 0, raw
	}
	if mode == 5 {
		i, rest := csiNumber(tail[1:])
		return IndexedColor(i), rest
	}
	if mode != 2 {
		return 0, raw
	}
	var rgb [3]int
	count := 0
	for len(tail) > 0 && tail[0] == sep && (sep == ':' || count < 3) {
		var n int
		n, tail = csiNumber(tail[1:])
		rgb[0], rgb[1], rgb[2] = rgb[1], rgb[2], n
		count++
	}
	if count < 3 {
		return 0, raw
	}
	return RGBColor(rgb[0], rgb[1], rgb[2]), tail
}

func (s *screen) attribute(n int) {
	switch {
	case n == 0:
		s.style = Style{}
	case n == 1:
		s.style.Attr |= Bold
	case n == 2:
		s.style.Attr |= Faint
	case n == 3:
		s.style.Attr |= Italic
	case n == 4:
		s.style.Attr |= Underline
	case n == 7:
		s.style.Attr |= Inverse
	case n == 8:
		s.style.Attr |= Invisible
	case n == 9:
		s.style.Attr |= Strike
	case n == 22:
		s.style.Attr &^= Bold | Faint
	case n == 23:
		s.style.Attr &^= Italic
	case n == 24:
		s.style.Attr &^= Underline
	case n == 27:
		s.style.Attr &^= Inverse
	case n == 28:
		s.style.Attr &^= Invisible
	case n == 29:
		s.style.Attr &^= Strike
	case n >= 30 && n <= 37:
		s.style.Foreground = IndexedColor(n - 30)
	case n >= 40 && n <= 47:
		s.style.Background = IndexedColor(n - 40)
	case n >= 90 && n <= 97:
		s.style.Foreground = IndexedColor(n - 90 + 8)
	case n >= 100 && n <= 107:
		s.style.Background = IndexedColor(n - 100 + 8)
	case n == 39:
		s.style.Foreground = 0
	case n == 49:
		s.style.Background = 0
	}
}
