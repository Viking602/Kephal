package terminal

import "io"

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

type Options struct {
	Command []string
	Dir     string
	Env     []string
}

type ptyProcess interface {
	io.ReadWriteCloser
	Resize(Size) error
	Wait() int
}

func terminalEnv(opts Options) []string {
	out := []string{"TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Kephal"}
	return append(out, opts.Env...)
}
