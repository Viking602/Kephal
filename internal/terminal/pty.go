package terminal

import (
	"io"
	"os"
	"runtime"
)

// Size is the character grid and, when known, its device-pixel cell size.
type Size struct {
	Cols, Rows int
	CellWidth  int
	CellHeight int
}

func (s Size) normalized() Size {
	s.Cols = min(max(s.Cols, 1), 500)
	s.Rows = min(max(s.Rows, 1), 200)
	s.CellWidth = min(max(s.CellWidth, 0), 128)
	s.CellHeight = min(max(s.CellHeight, 0), 128)
	return s
}

// DefaultColors supplies RGB colors for OSC 10 and 11 queries. Each unset or
// indexed color uses the emulator's historical default for that query.
type DefaultColors struct {
	Foreground Color
	Background Color
}

type Options struct {
	Command []string
	Dir     string
	Env     []string
	Colors  DefaultColors
}

type ptyProcess interface {
	io.ReadWriteCloser
	Resize(Size) error
	Wait() int
}

func terminalEnv(opts Options) []string {
	out := []string{"TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Kephal"}
	if os.Getenv("PI_IMAGE_PROTOCOL") == "" {
		protocol := "kitty"
		if runtime.GOOS == "windows" {
			// System ConPTY forwards OSC 1337 but can drop Kitty's APC sequences.
			protocol = "iterm2"
		}
		out = append(out, "PI_IMAGE_PROTOCOL="+protocol)
	}
	return append(out, opts.Env...)
}
