package keys

import (
	"runtime"
	"unicode"

	"vortex-browser-engine/internal/wire"
)

type KeySpec struct {
	Key    string // DOM KeyboardEvent.key
	Code   string // DOM KeyboardEvent.code
	VK     int32  // Windows virtual key code (shared by CDP & CEF)
	Mac    int32  // macOS virtual key code
	Char   uint16 // optional char emitted on keydown (e.g. '\r' for Enter)
}

var namedTable = map[string]KeySpec{
	"Enter":      {Key: "Enter", Code: "Enter", VK: 0x0D, Mac: 36, Char: '\r'},
	"Backspace":  {Key: "Backspace", Code: "Backspace", VK: 0x08, Mac: 51},
	"Delete":     {Key: "Delete", Code: "Delete", VK: 0x2E, Mac: 117},
	"Tab":        {Key: "Tab", Code: "Tab", VK: 0x09, Mac: 48},
	"Escape":     {Key: "Escape", Code: "Escape", VK: 0x1B, Mac: 53},
	"ArrowLeft":  {Key: "ArrowLeft", Code: "ArrowLeft", VK: 0x25, Mac: 123},
	"ArrowRight": {Key: "ArrowRight", Code: "ArrowRight", VK: 0x27, Mac: 124},
	"ArrowUp":    {Key: "ArrowUp", Code: "ArrowUp", VK: 0x26, Mac: 126},
	"ArrowDown":  {Key: "ArrowDown", Code: "ArrowDown", VK: 0x28, Mac: 125},
	"Home":       {Key: "Home", Code: "Home", VK: 0x24, Mac: 115},
	"End":        {Key: "End", Code: "End", VK: 0x23, Mac: 119},
	"PageUp":     {Key: "PageUp", Code: "PageUp", VK: 0x21, Mac: 116},
	"PageDown":   {Key: "PageDown", Code: "PageDown", VK: 0x22, Mac: 121},
	"F1":         {Key: "F1", Code: "F1", VK: 0x70, Mac: 122},
	"F2":         {Key: "F2", Code: "F2", VK: 0x71, Mac: 120},
	"F3":         {Key: "F3", Code: "F3", VK: 0x72, Mac: 99},
	"F4":         {Key: "F4", Code: "F4", VK: 0x73, Mac: 118},
	"F5":         {Key: "F5", Code: "F5", VK: 0x74, Mac: 96},
	"F6":         {Key: "F6", Code: "F6", VK: 0x75, Mac: 97},
	"F7":         {Key: "F7", Code: "F7", VK: 0x76, Mac: 98},
	"F8":         {Key: "F8", Code: "F8", VK: 0x77, Mac: 100},
	"F9":         {Key: "F9", Code: "F9", VK: 0x78, Mac: 101},
	"F10":        {Key: "F10", Code: "F10", VK: 0x79, Mac: 109},
	"F11":        {Key: "F11", Code: "F11", VK: 0x7A, Mac: 103},
	"F12":        {Key: "F12", Code: "F12", VK: 0x7B, Mac: 111},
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
