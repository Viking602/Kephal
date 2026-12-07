package terminal

import (
	"io"
	"os"
	"runtime"
	"strings"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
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
	Command        []string
	Dir            string
	Env            []string
	Colors         DefaultColors
	SessionID      string
	DisableOSC7577 bool
	OnResumeChange func(paneID int, rec *ResumeRecord)
}

type ptyProcess interface {
	io.ReadWriteCloser
	Resize(Size) error
	Wait() int
	ptyDev() uint64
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
	for _, kv := range opts.Env {
		name, _, _ := strings.Cut(kv, "=")
		if strings.EqualFold(name, OSC7577TokenEnv) {
			continue
		}
		out = append(out, kv)
	}
	return out
}

// buildPTYEnv strips any inherited OSC7577_TOKEN from base and opts.Env before
// injecting this PTY pane's fresh per-pane token (Design 8.4 Role 1), and
// replaces any base entries overridden by terminalEnv(opts) through the same
// runtime.BuildEnv merge every other child process uses.
func buildPTYEnv(base []string, opts Options, osc7577Token string) []string {
	overrides := terminalEnv(opts)
	extra := make([]domain.EnvVar, 0, len(overrides))
	for _, kv := range overrides {
		name, value, _ := strings.Cut(kv, "=")
		extra = append(extra, domain.EnvVar{Key: name, Value: value})
	}
	out := agent.BuildEnv(base, nil, extra)
	if osc7577Token != "" {
		out = append(out, OSC7577TokenEnv+"="+osc7577Token)
	}
	return out
}
