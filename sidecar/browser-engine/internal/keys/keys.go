package keys

import (
	"runtime"
	"strings"
	"unicode"
	"unicode/utf8"

	"vortex-browser-engine/internal/wire"
)

type KeySpec struct {
	Key    string // DOM KeyboardEvent.key
	Code   string // DOM KeyboardEvent.code
	VK     int32  // Windows virtual key code (shared by CDP & CEF)
	Mac    int32  // macOS virtual key code
	Char   uint16 // optional char emitted on keydown (e.g. '\r' for Enter)
	USB    uint16 // USB keyboard usage ID
	DOMKey uint32 // Chromium logical key encoding
}

var namedTable = map[string]KeySpec{
	"Enter":        {Key: "Enter", Code: "Enter", VK: 0x0D, Mac: 36, Char: '\r', USB: 0x28, DOMKey: 0x40000D},
	"Backspace":    {Key: "Backspace", Code: "Backspace", VK: 0x08, Mac: 51, USB: 0x2A, DOMKey: 0x400008},
	"Delete":       {Key: "Delete", Code: "Delete", VK: 0x2E, Mac: 117, USB: 0x4C, DOMKey: 0x40007F},
	"Tab":          {Key: "Tab", Code: "Tab", VK: 0x09, Mac: 48, USB: 0x2B, DOMKey: 0x400009},
	"Escape":       {Key: "Escape", Code: "Escape", VK: 0x1B, Mac: 53, USB: 0x29, DOMKey: 0x40001B},
	"ArrowLeft":    {Key: "ArrowLeft", Code: "ArrowLeft", VK: 0x25, Mac: 123, USB: 0x50, DOMKey: 0x200302},
	"ArrowRight":   {Key: "ArrowRight", Code: "ArrowRight", VK: 0x27, Mac: 124, USB: 0x4F, DOMKey: 0x200303},
	"ArrowUp":      {Key: "ArrowUp", Code: "ArrowUp", VK: 0x26, Mac: 126, USB: 0x52, DOMKey: 0x200304},
	"ArrowDown":    {Key: "ArrowDown", Code: "ArrowDown", VK: 0x28, Mac: 125, USB: 0x51, DOMKey: 0x200301},
	"Home":         {Key: "Home", Code: "Home", VK: 0x24, Mac: 115, USB: 0x4A, DOMKey: 0x200306},
	"End":          {Key: "End", Code: "End", VK: 0x23, Mac: 119, USB: 0x4D, DOMKey: 0x200305},
	"PageUp":       {Key: "PageUp", Code: "PageUp", VK: 0x21, Mac: 116, USB: 0x4B, DOMKey: 0x200308},
	"PageDown":     {Key: "PageDown", Code: "PageDown", VK: 0x22, Mac: 121, USB: 0x4E, DOMKey: 0x200307},
	"F1":           {Key: "F1", Code: "F1", VK: 0x70, Mac: 122, USB: 0x3A, DOMKey: 0x200801},
	"F2":           {Key: "F2", Code: "F2", VK: 0x71, Mac: 120, USB: 0x3B, DOMKey: 0x200802},
	"F3":           {Key: "F3", Code: "F3", VK: 0x72, Mac: 99, USB: 0x3C, DOMKey: 0x200803},
	"F4":           {Key: "F4", Code: "F4", VK: 0x73, Mac: 118, USB: 0x3D, DOMKey: 0x200804},
	"F5":           {Key: "F5", Code: "F5", VK: 0x74, Mac: 96, USB: 0x3E, DOMKey: 0x200805},
	"F6":           {Key: "F6", Code: "F6", VK: 0x75, Mac: 97, USB: 0x3F, DOMKey: 0x200806},
	"F7":           {Key: "F7", Code: "F7", VK: 0x76, Mac: 98, USB: 0x40, DOMKey: 0x200807},
	"F8":           {Key: "F8", Code: "F8", VK: 0x77, Mac: 100, USB: 0x41, DOMKey: 0x200808},
	"F9":           {Key: "F9", Code: "F9", VK: 0x78, Mac: 101, USB: 0x42, DOMKey: 0x200809},
	"F10":          {Key: "F10", Code: "F10", VK: 0x79, Mac: 109, USB: 0x43, DOMKey: 0x20080A},
	"F11":          {Key: "F11", Code: "F11", VK: 0x7A, Mac: 103, USB: 0x44, DOMKey: 0x20080B},
	"F12":          {Key: "F12", Code: "F12", VK: 0x7B, Mac: 111, USB: 0x45, DOMKey: 0x20080C},
	"ShiftLeft":    {Key: "Shift", Code: "ShiftLeft", VK: 0xA0, Mac: 56, USB: 0xE1, DOMKey: 0x20010D},
	"ShiftRight":   {Key: "Shift", Code: "ShiftRight", VK: 0xA1, Mac: 60, USB: 0xE5, DOMKey: 0x20010D},
	"ControlLeft":  {Key: "Control", Code: "ControlLeft", VK: 0xA2, Mac: 59, USB: 0xE0, DOMKey: 0x200105},
	"ControlRight": {Key: "Control", Code: "ControlRight", VK: 0xA3, Mac: 62, USB: 0xE4, DOMKey: 0x200105},
	"AltLeft":      {Key: "Alt", Code: "AltLeft", VK: 0xA4, Mac: 58, USB: 0xE2, DOMKey: 0x200102},
	"AltRight":     {Key: "Alt", Code: "AltRight", VK: 0xA5, Mac: 61, USB: 0xE6, DOMKey: 0x200102},
	"MetaLeft":     {Key: "Meta", Code: "MetaLeft", VK: 0x5B, Mac: 55, USB: 0xE3, DOMKey: 0x200109},
	"MetaRight":    {Key: "Meta", Code: "MetaRight", VK: 0x5C, Mac: 54, USB: 0xE7, DOMKey: 0x200109},
}

var asciiPunctuation = map[rune]struct {
	code string
	usb  uint16
}{
	' ': {"Space", 0x2C}, '-': {"Minus", 0x2D}, '=': {"Equal", 0x2E},
	'[': {"BracketLeft", 0x2F}, ']': {"BracketRight", 0x30}, '\\': {"Backslash", 0x31},
	';': {"Semicolon", 0x33}, '\'': {"Quote", 0x34}, '`': {"Backquote", 0x35},
	',': {"Comma", 0x36}, '.': {"Period", 0x37}, '/': {"Slash", 0x38},
}

func AsciiCode(ch rune) string {
	switch {
	case ch >= 'a' && ch <= 'z', ch >= 'A' && ch <= 'Z':
		return "Key" + string(unicode.ToUpper(ch))
	case ch >= '0' && ch <= '9':
		return "Digit" + string(ch)
	default:
		return asciiPunctuation[ch].code
	}
}

func AsciiUSBCode(ch rune) uint16 {
	ch = unicode.ToLower(ch)
	switch {
	case ch >= 'a' && ch <= 'z':
		return uint16(ch-'a') + 0x04
	case ch >= '1' && ch <= '9':
		return uint16(ch-'1') + 0x1E
	case ch == '0':
		return 0x27
	default:
		return asciiPunctuation[ch].usb
	}
}

func PhysicalChar(msg wire.HostMsg, fallback rune) rune {
	if msg.Physical != "" {
		if r, _ := utf8.DecodeRuneInString(msg.Physical); AsciiCode(r) != "" {
			return r
		}
	}
	return fallback
}

func ShiftASCII(ch rune) rune {
	const unshifted = "1234567890-=[]\\;',./`"
	const shifted = "!@#$%^&*()_+{}|:\"<>?~"
	if i := strings.IndexRune(unshifted, ch); i >= 0 {
		return rune(shifted[i])
	}
	return unicode.ToUpper(ch)
}

func LookupNamed(name string) (KeySpec, bool) {
	s, ok := namedTable[name]
	return s, ok
}

// CDPModifiers converts Vortex modifier bits into Chromium DevTools Input modifier bitmask:
// Alt=1, Ctrl=2, Meta/Command=4, Shift=8.
func CDPModifiers(bits uint8) int {
	m := 0
	if bits&wire.ModAlt != 0 {
		m |= 1
	}
	if bits&wire.ModCtrl != 0 {
		m |= 2
	}
	if bits&wire.ModCmd != 0 {
		m |= 4
	}
	if bits&wire.ModShift != 0 {
		m |= 8
	}
	return m
}

func AsciiVK(ch rune) int32 {
	switch {
	case ch >= 'a' && ch <= 'z':
		return int32(unicode.ToUpper(ch))
	case ch >= 'A' && ch <= 'Z', ch >= '0' && ch <= '9':
		return int32(ch)
	}
	switch ch {
	case ' ':
		return 0x20
	case '-', '_':
		return 0xBD
	case '=', '+':
		return 0xBB
	case '[', '{':
		return 0xDB
	case ']', '}':
		return 0xDD
	case '\\', '|':
		return 0xDC
	case ';', ':':
		return 0xBA
	case '\'', '"':
		return 0xDE
	case ',', '<':
		return 0xBC
	case '.', '>':
		return 0xBE
	case '/', '?':
		return 0xBF
	case '`', '~':
		return 0xC0
	default:
		return int32(ch)
	}
}

func MacKeyCode(ch rune) int32 {
	switch unicode.ToLower(ch) {
	case 'a':
		return 0
	case 's':
		return 1
	case 'd':
		return 2
	case 'f':
		return 3
	case 'h':
		return 4
	case 'g':
		return 5
	case 'z':
		return 6
	case 'x':
		return 7
	case 'c':
		return 8
	case 'v':
		return 9
	case 'b':
		return 11
	case 'q':
		return 12
	case 'w':
		return 13
	case 'e':
		return 14
	case 'r':
		return 15
	case 'y':
		return 16
	case 't':
		return 17
	case '1', '!':
		return 18
	case '2', '@':
		return 19
	case '3', '#':
		return 20
	case '4', '$':
		return 21
	case '6', '^':
		return 22
	case '5', '%':
		return 23
	case '=', '+':
		return 24
	case '9', '(':
		return 25
	case '7', '&':
		return 26
	case '-', '_':
		return 27
	case '8', '*':
		return 28
	case '0', ')':
		return 29
	case ']', '}':
		return 30
	case 'o':
		return 31
	case 'u':
		return 32
	case '[', '{':
		return 33
	case 'i':
		return 34
	case 'p':
		return 35
	case 'l':
		return 37
	case 'j':
		return 38
	case '\'', '"':
		return 39
	case 'k':
		return 40
	case ';', ':':
		return 41
	case '\\', '|':
		return 42
	case ',', '<':
		return 43
	case '/', '?':
		return 44
	case 'n':
		return 45
	case 'm':
		return 46
	case '.', '>':
		return 47
	case ' ':
		return 49
	case '`', '~':
		return 50
	default:
		return 0
	}
}

func LinuxXKBCode(vk int32) int32 {
	rows := []struct {
		chars string
		base  int32
	}{
		{"1234567890", 10},
		{"QWERTYUIOP", 24},
		{"ASDFGHJKL", 38},
		{"ZXCVBNM", 52},
	}
	for _, r := range rows {
		for i := 0; i < len(r.chars); i++ {
			if int32(r.chars[i]) == vk {
				return r.base + int32(i)
			}
		}
	}
	switch vk {
	case 0x1b:
		return 9
	case 0xbd:
		return 20
	case 0xbb:
		return 21
	case 0x08:
		return 22
	case 0x09:
		return 23
	case 0xdb:
		return 34
	case 0xdd:
		return 35
	case 0x0d:
		return 36
	case 0xba:
		return 47
	case 0xde:
		return 48
	case 0xc0:
		return 49
	case 0xdc:
		return 51
	case 0xbc:
		return 59
	case 0xbe:
		return 60
	case 0xbf:
		return 61
	case 0x20:
		return 65
	case 0xa0:
		return 50
	case 0xa1:
		return 62
	case 0xa2:
		return 37
	case 0xa3:
		return 105
	case 0xa4:
		return 64
	case 0xa5:
		return 108
	case 0x5b:
		return 133
	case 0x5c:
		return 134
	case 0x24:
		return 110
	case 0x26:
		return 111
	case 0x21:
		return 112
	case 0x25:
		return 113
	case 0x27:
		return 114
	case 0x23:
		return 115
	case 0x28:
		return 116
	case 0x22:
		return 117
	case 0x2e:
		return 119
	case 0x7a:
		return 95
	case 0x7b:
		return 96
	}
	if vk >= 0x70 && vk <= 0x79 {
		return 67 + (vk - 0x70)
	}
	return 0
}

func NativeKeyCode(vk, mac int32) int32 {
	switch runtime.GOOS {
	case "darwin":
		return mac
	case "linux":
		return LinuxXKBCode(vk)
	default:
		return nativeWindowsScan(vk)
	}
}
