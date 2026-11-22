//go:build windows

package platform

import (
	"strings"
	"unicode/utf16"
	"unicode/utf8"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	cpGBK            = 936
	wcNoBestFitChars = 0x00000400
)

var (
	modKernel32             = windows.NewLazySystemDLL("kernel32.dll")
	procWideCharToMultiByte = modKernel32.NewProc("WideCharToMultiByte")
)

// RepairMojibake detects and recovers lines that were originally UTF-8 Chinese text
// misdecoded through the Windows CP936 (GBK) code page (commonly produced by Windows
// PowerShell 5.1 commands such as Get-Content without -Encoding UTF8).
// Valid UTF-8 text (English, Chinese, code, emoji, etc.) is returned unmodified.
func RepairMojibake(s string) string {
	if s == "" || isPureASCII(s) {
		return s
	}
	var b strings.Builder
	changed := false
	start := 0
	for start < len(s) {
		nl := strings.IndexByte(s[start:], '\n')
		var seg, line, ending string
		if nl < 0 {
			seg = s[start:]
			start = len(s)
		} else {
			seg = s[start : start+nl+1]
			start += nl + 1
		}
		if strings.HasSuffix(seg, "\r\n") {
			line = seg[:len(seg)-2]
			ending = "\r\n"
		} else if strings.HasSuffix(seg, "\n") {
			line = seg[:len(seg)-1]
			ending = "\n"
		} else {
			line = seg
			ending = ""
		}

		fixed, ok := repairCP936Line(line)
		if ok {
			if !changed {
				b.Grow(len(s))
				b.WriteString(s[:start-len(seg)])
				changed = true
			}
			b.WriteString(fixed)
			b.WriteString(ending)
		} else if changed {
			b.WriteString(seg)
		}
	}
	if !changed {
		return s
	}
	return b.String()
}

func isPureASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

func encodeCP936(s string) ([]byte, bool) {
	if s == "" {
		return nil, false
	}
	u16 := utf16.Encode([]rune(s))
	if len(u16) == 0 {
		return nil, false
	}
	var usedDefault int32
	n, _, _ := procWideCharToMultiByte.Call(
		cpGBK,
		wcNoBestFitChars,
		uintptr(unsafe.Pointer(&u16[0])),
		uintptr(len(u16)),
		0,
		0,
		0,
		uintptr(unsafe.Pointer(&usedDefault)),
	)
	if n == 0 || usedDefault != 0 {
		return nil, true
	}
	buf := make([]byte, n)
	usedDefault = 0
	n2, _, _ := procWideCharToMultiByte.Call(
		cpGBK,
		wcNoBestFitChars,
		uintptr(unsafe.Pointer(&u16[0])),
		uintptr(len(u16)),
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(len(buf)),
		0,
		uintptr(unsafe.Pointer(&usedDefault)),
	)
	if n2 == 0 || usedDefault != 0 {
		return nil, true
	}
	return buf[:n2], false
}

func isCJKOrPunct(r rune) bool {
	return (r >= 0x4E00 && r <= 0x9FFF) ||
		(r >= 0x3000 && r <= 0x303F) ||
		(r >= 0xFF00 && r <= 0xFFEF) ||
		(r >= 0x3400 && r <= 0x4DBF)
}

func isValidMultiByteUTF8Start(b []byte) (rune, int, bool) {
	if len(b) == 0 || b[0] < 0x80 {
		return 0, 0, false
	}
	r, sz := utf8.DecodeRune(b)
	if r == utf8.RuneError && sz == 1 {
		return 0, 0, false
	}
	return r, sz, true
}

func decodeCleanUTF8(raw []byte) (out string, okCJK, okNonASCII, badSeqs int) {
	var b strings.Builder
	b.Grow(len(raw))
	i := 0
	n := len(raw)
	for i < n {
		if raw[i] < 0x80 {
			b.WriteByte(raw[i])
			i++
			continue
		}
		if r, sz, ok := isValidMultiByteUTF8Start(raw[i:]); ok {
			b.WriteRune(r)
			okNonASCII++
			if isCJKOrPunct(r) {
				okCJK++
			}
			i += sz
			continue
		}
		badSeqs++
		// Consume up to 2 contiguous orphaned high bytes that are not the start of a valid UTF-8 rune.
		j := i + 1
		for j < n && j < i+2 && raw[j] >= 0x80 {
			if _, _, ok := isValidMultiByteUTF8Start(raw[j:]); ok {
				break
			}
			j++
		}
		// PowerShell 5.1 collapses an odd trailing UTF-8 byte + ASCII boundary into '?'.
		// Collapse `<truncated-bytes>?` into a single '?' instead of emitting an ugly "?" pair.
		if j < n && raw[j] == '?' {
			b.WriteByte('?')
			i = j + 1
		} else {
			b.WriteRune(utf8.RuneError)
			i = j
		}
	}
	return b.String(), okCJK, okNonASCII, badSeqs
}

func repairCP936Line(line string) (string, bool) {
	if line == "" || isPureASCII(line) {
		return line, false
	}
	raw, usedDefault := encodeCP936(line)
	if usedDefault || len(raw) == 0 {
		return line, false
	}

	puaCount := 0
	euroCount := 0
	for _, r := range line {
		if r >= 0xE000 && r <= 0xE765 {
			puaCount++
		} else if r == 0x20AC {
			euroCount++
		}
	}

	fixed, okCJK, okNonASCII, bad := decodeCleanUTF8(raw)
	if okCJK < 2 {
		if !((puaCount > 0 || euroCount > 0) && okCJK >= 1 && bad == 0) {
			return line, false
		}
	}
	if okCJK*4 < okNonASCII*3 {
		return line, false
	}
	if bad > 0 && okCJK < bad*2 {
		return line, false
	}

	if puaCount == 0 && euroCount == 0 {
		nonL1 := 0
		totalMB := 0
		for idx := 0; idx < len(raw); {
			if raw[idx] >= 0x80 && idx+1 < len(raw) {
				totalMB++
				b1, b2 := raw[idx], raw[idx+1]
				if !(b1 >= 0xB0 && b1 <= 0xD7 && b2 >= 0xA1 && b2 <= 0xFE) {
					nonL1++
				}
				idx += 2
			} else {
				idx++
			}
		}
		if totalMB == 0 {
			return line, false
		}
		if bad == 0 {
			if nonL1*2 < totalMB {
				return line, false
			}
		} else {
			if okCJK < 4 || nonL1*3 < totalMB*2 {
				return line, false
			}
		}
	}

	return fixed, true
}
