package terminal

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

type Modifiers uint8

const (
	Shift Modifiers = 1 << iota
	Alt
	Control
	Super
)

type Mouse struct {
	Kind   string
	Button int
	Col    int
	Row    int
	Mods   Modifiers
}

type Input struct {
	Kind  string
	Text  string
	Key   string
	Mods  Modifiers
	Mouse Mouse
}

func (s *screen) input(in Input) []byte {
	switch in.Kind {
	case "text":
		return []byte(in.Text)
	case "paste":
		txt := strings.NewReplacer("\r\n", "\r", "\n", "\r", "\x1b", "").Replace(in.Text)
		if s.bracketedPaste {
			txt = "\x1b[200~" + txt + "\x1b[201~"
		}
		return []byte(txt)
	case "focus":
		if s.focus {
			if in.Text == "in" {
				return []byte("\x1b[I")
			}
			return []byte("\x1b[O")
		}
	case "mouse":
		return s.mouseInput(in.Mouse)
	case "key":
		return []byte(s.key(in))
	}
	return nil
}

var specialKeys = map[string]string{
	"ArrowUp": "A", "ArrowDown": "B", "ArrowRight": "C", "ArrowLeft": "D",
	"Home": "H", "End": "F", "F1": "P", "F2": "Q", "F3": "R", "F4": "S",
}

var numberedKeys = map[string]int{
	"Insert": 2, "Delete": 3, "PageUp": 5, "PageDown": 6, "F5": 15, "F6": 17,
	"F7": 18, "F8": 19, "F9": 20, "F10": 21, "F11": 23, "F12": 24,
}

func (s *screen) key(in Input) string {
	mods := in.Mods
	if mods&Super != 0 {
		return ""
	}
	if suffix := specialKeys[in.Key]; suffix != "" {
		if mods != 0 {
			return fmt.Sprintf("\x1b[1;%d%s", int(mods)+1, suffix)
		}
		if s.appCursor || strings.HasPrefix(in.Key, "F") {
			return "\x1bO" + suffix
		}
		return "\x1b[" + suffix
	}
	if n := numberedKeys[in.Key]; n != 0 {
		if mods != 0 {
			return fmt.Sprintf("\x1b[%d;%d~", n, int(mods)+1)
		}
		return fmt.Sprintf("\x1b[%d~", n)
	}
	key := in.Key
	switch key {
	case "Enter":
		key = "\r"
	case "Tab":
		if mods == Shift && s.kittyKeys == 0 {
			return "\x1b[Z"
		}
		key = "\t"
	case "Backspace":
		key = "\x7f"
	case "Escape":
		key = "\x1b"
	case "Space":
		key = " "
	}
	r, width := utf8.DecodeRuneInString(key)
	if width == 0 || width != len(key) {
		return ""
	}
	if s.kittyKeys != 0 && (mods != 0 || r == 0x1b) {
		if mods == 0 {
			return fmt.Sprintf("\x1b[%du", unicode.ToLower(r))
		}
		return fmt.Sprintf("\x1b[%d;%du", unicode.ToLower(r), int(mods)+1)
	}
	if mods&Control != 0 {
		switch r = unicode.ToUpper(r); {
		case r == ' ' || r == '@' || r == '2':
			key = "\x00"
		case r >= 'A' && r <= '_':
			key = string(r & 0x1f)
		case r == '/':
			key = "\x1f"
		case r == '?':
			key = "\x7f"
		case r == '\r' || r == '\t' || r == 0x7f || r == 0x1b:
		default:
			return ""
		}
	}
	if mods&Alt != 0 {
		return "\x1b" + key
	}
	return key
}

func (s *screen) mouseInput(m Mouse) []byte {
	mode := s.mouseMode
	if mode == 0 {
		return nil
	}
	code := m.Button
	switch m.Kind {
	case "move":
		if mode < 1002 || code >= 3 && mode != 1003 {
			return nil
		}
		code |= 32
	case "up":
		if mode == 9 {
			return nil
		}
		if !s.mouseSGR {
			code = 3
		}
	case "down", "wheel":
	default:
		return nil
	}
	code |= int(m.Mods&(Shift|Alt|Control)) << 2
	x, y := min(max(m.Col+1, 1), s.size.Cols), min(max(m.Row+1, 1), s.size.Rows)
	if s.mouseSGR {
		suffix := 'M'
		if m.Kind == "up" {
			suffix = 'm'
		}
		return fmt.Appendf(nil, "\x1b[<%d;%d;%d%c", code, x, y, suffix)
	}
	if x > 223 || y > 223 {
		return nil
	}
	return []byte{0x1b, '[', 'M', byte(code + 32), byte(x + 32), byte(y + 32)}
}
