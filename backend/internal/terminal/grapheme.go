package terminal

import "unicode"

type gcbProp uint8

const (
	gcbOther gcbProp = iota
	gcbCR
	gcbLF
	gcbControl
	gcbExtend
	gcbZWJ
	gcbRegionalIndicator
	gcbPrepend
	gcbSpacingMark
	gcbL
	gcbV
	gcbT
	gcbLV
	gcbLVT
	gcbExtPic
)

const (
	gcbStateGround uint8 = iota
	gcbStateExtPic
	gcbStateExtPicZWJ
	gcbStateRIOdd
)

func classifyGCB(r rune) gcbProp {
	if r < 0x0300 {
		switch {
		case r == '\r':
			return gcbCR
		case r == '\n':
			return gcbLF
		case r < 0x20 || r >= 0x7f && r <= 0x9f || r == 0x00ad:
			return gcbControl
		case r == 0x00a9 || r == 0x00ae:
			return gcbExtPic
		default:
			return gcbOther
		}
	}
	switch {
	case r <= 0x036f:
		return gcbExtend
	case r >= 0x3000 && r <= 0x9fff:
		if r >= 0x302a && r <= 0x302f || r == 0x3099 || r == 0x309a {
			return gcbExtend
		}
		if r == 0x3030 || r == 0x303d || r == 0x3297 || r == 0x3299 {
			return gcbExtPic
		}
		return gcbOther
	case r == 0x200c:
		return gcbExtend
	case r == 0x200d:
		return gcbZWJ
	case r >= 0x20d0 && r <= 0x20ff:
		return gcbExtend
	case r >= 0xfe00 && r <= 0xfe0f || r >= 0xfe20 && r <= 0xfe2f || r == 0xff9e || r == 0xff9f:
		return gcbExtend
	case r >= 0x1f1e6 && r <= 0x1f1ff:
		return gcbRegionalIndicator
	case r >= 0x1f3fb && r <= 0x1f3ff:
		return gcbExtend
	case r >= 0xe0020 && r <= 0xe007f || r >= 0xe0100 && r <= 0xe01ef:
		return gcbExtend
	case r >= 0x1f000 && r <= 0x1faff:
		return gcbExtPic
	case isExtendedPictographicBMP(r):
		return gcbExtPic
	case r >= 0xac00 && r <= 0xd7a3:
		if (r-0xac00)%28 == 0 {
			return gcbLV
		}
		return gcbLVT
	case r >= 0x1100 && r <= 0x115f || r >= 0xa960 && r <= 0xa97c:
		return gcbL
	case r >= 0x1160 && r <= 0x11a7 || r >= 0xd7b0 && r <= 0xd7c6:
		return gcbV
	case r >= 0x11a8 && r <= 0x11ff || r >= 0xd7cb && r <= 0xd7fb:
		return gcbT
	case isJoinerOrPrepend(r):
		return gcbPrepend
	}
	if unicode.Is(unicode.Mn, r) || unicode.Is(unicode.Me, r) {
		return gcbExtend
	}
	if unicode.Is(unicode.Mc, r) {
		return gcbSpacingMark
	}
	if unicode.Is(unicode.Cf, r) || unicode.Is(unicode.Zl, r) || unicode.Is(unicode.Zp, r) {
		return gcbControl
	}
	return gcbOther
}

func isExtendedPictographicBMP(r rune) bool {
	if r < 0x203c || r > 0x2b55 {
		return false
	}
	switch {
	case r >= 0x2600 && r <= 0x27bf,
		r >= 0x231a && r <= 0x231b,
		r >= 0x23e9 && r <= 0x23f3,
		r >= 0x23f8 && r <= 0x23fa,
		r == 0x203c || r == 0x2049 || r == 0x2122 || r == 0x2139,
		r >= 0x2194 && r <= 0x2199,
		r == 0x21a9 || r == 0x21aa || r == 0x2328 || r == 0x23cf || r == 0x24c2,
		r == 0x25aa || r == 0x25ab || r == 0x25b6 || r == 0x25c0,
		r >= 0x25fb && r <= 0x25fe,
		r == 0x2934 || r == 0x2935,
		r >= 0x2b05 && r <= 0x2b07,
		r == 0x2b1b || r == 0x2b1c || r == 0x2b50 || r == 0x2b55:
		return true
	}
	return false
}

func initialGCBState(p gcbProp) uint8 {
	switch p {
	case gcbExtPic:
		return gcbStateExtPic
	case gcbRegionalIndicator:
		return gcbStateRIOdd
	default:
		return gcbStateGround
	}
}

// stepGCB advances the UAX #29 grapheme state machine and reports whether a
// cluster boundary occurs before curr.
func stepGCB(prev gcbProp, state uint8, curr gcbProp) (brk bool, nextState uint8) {
	// GB3: CR x LF
	if prev == gcbCR && curr == gcbLF {
		return false, gcbStateGround
	}
	// GB4, GB5: break around Control / CR / LF
	if prev == gcbCR || prev == gcbLF || prev == gcbControl ||
		curr == gcbCR || curr == gcbLF || curr == gcbControl {
		return true, initialGCBState(curr)
	}
	// GB6, GB7, GB8: Hangul syllable sequences
	if prev == gcbL && (curr == gcbL || curr == gcbV || curr == gcbLV || curr == gcbLVT) ||
		(prev == gcbLV || prev == gcbV) && (curr == gcbV || curr == gcbT) ||
		(prev == gcbLVT || prev == gcbT) && curr == gcbT {
		return false, gcbStateGround
	}
	// GB9: x (Extend | ZWJ)
	if curr == gcbExtend {
		if state == gcbStateExtPic {
			return false, gcbStateExtPic
		}
		return false, gcbStateGround
	}
	if curr == gcbZWJ {
		if state == gcbStateExtPic {
			return false, gcbStateExtPicZWJ
		}
		return false, gcbStateGround
	}
	// GB9a: x SpacingMark
	if curr == gcbSpacingMark {
		return false, gcbStateGround
	}
	// GB9b: Prepend x
	if prev == gcbPrepend {
		return false, initialGCBState(curr)
	}
	// GB11: ExtPic Extend* ZWJ x ExtPic
	if state == gcbStateExtPicZWJ && curr == gcbExtPic {
		return false, gcbStateExtPic
	}
	// GB12, GB13: RI x RI (pair by pair)
	if state == gcbStateRIOdd && curr == gcbRegionalIndicator {
		return false, gcbStateGround
	}
	// GB999: Any ÷ Any
	return true, initialGCBState(curr)
}
