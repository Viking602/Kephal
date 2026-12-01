package terminal

import (
	"encoding/binary"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/width"
)

// allPrintableASCII8 reports whether all 8 bytes in w lie in [0x20, 0x7e].
func allPrintableASCII8(w uint64) bool {
	const hi = 0x8080808080808080
	const lo = 0x0101010101010101
	return w&hi == 0 && (w-0x20*lo)&hi == 0 && (w+lo)&hi == 0
}

func loadUint64LE(b []byte) uint64 {
	return binary.LittleEndian.Uint64(b)
}

func runeWidth(r rune) int {
	switch {
	case r < 0x80:
		return 1
	case r >= 0x4e00 && r <= 0x9fff,
		r >= 0x3400 && r <= 0x4dbf,
		r >= 0xac00 && r <= 0xd7a3,
		r >= 0xf900 && r <= 0xfaff,
		r >= 0xff01 && r <= 0xff60,
		r >= 0xffe0 && r <= 0xffe6,
		r >= 0x20000 && r <= 0x3fffd:
		return 2
	case r >= 0x00a0 && r <= 0x10ff,
		r >= 0x2500 && r <= 0x259f,
		r >= 0x2800 && r <= 0x28ff,
		r >= 0xe000 && r <= 0xf8ff:
		return 1
	case r == '\ufe0f' || r == '\u20e3' || r >= 0x1f1e6 && r <= 0x1f1ff:
		return 2
	}
	switch width.LookupRune(r).Kind() {
	case width.EastAsianWide, width.EastAsianFullwidth:
		return 2
	default:
		return 1
	}
}

func glyphWidth(g string) int {
	r, n := utf8.DecodeRuneInString(g)
	if n < len(g) {
		if strings.ContainsRune(g, '\ufe0e') {
			return 1
		}
		if strings.ContainsRune(g, '\ufe0f') || strings.ContainsRune(g, '\u20e3') {
			return 2
		}
	}
	return runeWidth(r)
}

func isJoinerOrPrepend(r rune) bool {
	if r < 0x0600 {
		return false
	}
	switch {
	case r == 0x200d,
		r >= 0x0600 && r <= 0x0605,
		r == 0x06dd,
		r == 0x070f,
		r == 0x0890 || r == 0x0891,
		r == 0x08e2,
		r == 0x110bd || r == 0x110cd,
		r == 0x111c2 || r == 0x111c3,
		r == 0x1193f || r == 0x11941,
		r == 0x11a3a,
		r >= 0x11a84 && r <= 0x11a89,
		r == 0x11d46,
		r == 0x11f02:
		return true
	}
	return false
}

// safeNextLead classifies UTF-8 lead bytes that can follow a standalone BMP
// starter without starting an Extend / ZWJ / SpacingMark sequence:
//   1 = unconditionally safe (0x00..0xcb, 0xe4..0xe9, 0xee)
//   2 = safe subject to 2nd/3rd byte check (0xe2, 0xe3, 0xef)
//   0 = may extend previous cluster; fall back to UAX #29 segmenter
var safeNextLead = func() (t [256]uint8) {
	for i := range 0xcc {
		t[i] = 1
	}
	for i := 0xe4; i <= 0xe9; i++ {
		t[i] = 1
	}
	t[0xee] = 1
	t[0xe2] = 2
	t[0xe3] = 2
	t[0xef] = 2
	return t
}()

func cannotExtendSlow(rest []byte) bool {
	b0 := rest[0]
	if b0 == 0xef {
		return len(rest) >= 2 && (rest[1] == 0xbc || rest[1] == 0xbd)
	}
	if b0 == 0xe2 {
		return len(rest) >= 2 && rest[1] >= 0x84
	}
	if b0 == 0xe3 && len(rest) >= 3 {
		b1, b2 := rest[1], rest[2]
		return !(b1 == 0x80 && b2 >= 0xaa && b2 <= 0xaf) && !(b1 == 0x82 && (b2 == 0x99 || b2 == 0x9a))
	}
	return false
}

func cannotExtendCluster(rest []byte) bool {
	if len(rest) == 0 {
		return true
	}
	switch safeNextLead[rest[0]] {
	case 1:
		return true
	case 2:
		return cannotExtendSlow(rest)
	default:
		return false
	}
}

// decodeStandaloneSlow handles non-Han standalone 2-byte and 3-byte UTF-8 starters.
func decodeStandaloneSlow(data []byte) (r rune, size int, w int, ok bool) {
	b0 := data[0]
	if b0 >= 0xc2 && b0 <= 0xcb {
		if len(data) < 2 || data[1]&0xc0 != 0x80 {
			return 0, 0, 0, false
		}
		r = rune(b0&0x1f)<<6 | rune(data[1]&0x3f)
		if r >= 0x00a0 && cannotExtendCluster(data[2:]) {
			return r, 2, runeWidth(r), true
		}
		return 0, 0, 0, false
	}
	if b0 >= 0xe2 && b0 <= 0xef && len(data) >= 3 {
		b1, b2 := data[1], data[2]
		if b1&0xc0 != 0x80 || b2&0xc0 != 0x80 || (b0 == 0xed && b1 >= 0xa0) {
			return 0, 0, 0, false
		}
		if !cannotExtendCluster(data[3:]) {
			return 0, 0, 0, false
		}
		r = rune(b0&0x0f)<<12 | rune(b1&0x3f)<<6 | rune(b2&0x3f)
		switch {
		case r >= 0x3400 && r <= 0x4dbf,
			r >= 0xf900 && r <= 0xfaff,
			r >= 0xff01 && r <= 0xff60,
			r >= 0xffe0 && r <= 0xffe6:
			return r, 3, 2, true
		case r >= 0x3000 && r <= 0x303f && (r < 0x302a || r > 0x302f),
			r >= 0x3041 && r <= 0x3096,
			r >= 0x309b && r <= 0x30ff,
			r >= 0x2010 && r <= 0x2027,
			r >= 0x2190 && r <= 0x25ff,
			r >= 0x2800 && r <= 0x28ff,
			r >= 0xe000 && r <= 0xf8ff:
			return r, 3, runeWidth(r), true
		}
		return 0, 0, 0, false
	}
	// 4-byte UTF-8: standalone Emoji (U+1f300..U+1faff, excluding skin-tone modifiers U+1f3fb..U+1f3ff)
	if b0 == 0xf0 && len(data) >= 4 {
		b1, b2, b3 := data[1], data[2], data[3]
		if b1 >= 0x90 && b1 <= 0xbf && b2&0xc0 == 0x80 && b3&0xc0 == 0x80 {
			r = rune(b0&0x07)<<18 | rune(b1&0x3f)<<12 | rune(b2&0x3f)<<6 | rune(b3&0x3f)
			if r >= 0x1f300 && r <= 0x1faff && (r < 0x1f3fb || r > 0x1f3ff) && cannotExtendCluster(data[4:]) {
				return r, 4, runeWidth(r), true
			}
		}
	}
	return 0, 0, 0, false
}

type cachedCluster struct {
	text  string
	width uint8
}

func runesEqualString(part []rune, s string) bool {
	i := 0
	for _, r := range s {
		if i >= len(part) || part[i] != r {
			return false
		}
		i++
	}
	return i == len(part)
}

func (s *screen) internCluster(part []rune) (string, int) {
	if len(part) <= 8 {
		var h uint32 = 2166136261
		for _, r := range part {
			h = (h ^ uint32(r)) * 16777619
		}
		slot := &s.clusterCache[h&63]
		if slot.text != "" && runesEqualString(part, slot.text) {
			return slot.text, int(slot.width)
		}
		txt := string(part)
		w := glyphWidth(txt)
		*slot = cachedCluster{text: txt, width: uint8(w)}
		return txt, w
	}
	txt := string(part)
	return txt, glyphWidth(txt)
}
