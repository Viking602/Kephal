//go:build windows

package cli

import (
	"os"

	"golang.org/x/sys/windows"
)

func historyTermSize(f *os.File) (int, int) {
	if f == nil {
		return 80, 24
	}
	var info windows.ConsoleScreenBufferInfo
	if err := windows.GetConsoleScreenBufferInfo(windows.Handle(f.Fd()), &info); err != nil {
		return 80, 24
	}
	w := int(info.Window.Right-info.Window.Left) + 1
	h := int(info.Window.Bottom-info.Window.Top) + 1
	if w <= 0 || h <= 0 {
		return 80, 24
	}
	return w, h
}

func makeHistoryRawTTY(in, out *os.File) (func(), error) {
	inHandle := windows.Handle(in.Fd())
	var origIn uint32
	if err := windows.GetConsoleMode(inHandle, &origIn); err != nil {
		return nil, err
	}
	rawIn := origIn
	rawIn &^= windows.ENABLE_ECHO_INPUT | windows.ENABLE_LINE_INPUT | windows.ENABLE_PROCESSED_INPUT
	rawIn |= windows.ENABLE_VIRTUAL_TERMINAL_INPUT
	if err := windows.SetConsoleMode(inHandle, rawIn); err != nil {
		return nil, err
	}

	var (
		hasOut  bool
		origOut uint32
		outH    windows.Handle
	)
	if out != nil {
		outH = windows.Handle(out.Fd())
		if err := windows.GetConsoleMode(outH, &origOut); err == nil {
			hasOut = true
			_ = windows.SetConsoleMode(outH, origOut|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
		}
	}

	return func() {
		_ = windows.SetConsoleMode(inHandle, origIn)
		if hasOut {
			_ = windows.SetConsoleMode(outH, origOut)
		}
	}, nil
}

func watchHistoryResize(_ chan os.Signal) func() {
	return func() {}
}
