//go:build darwin || linux

package cli

import (
	"context"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"syscall"
	"time"
)

func configureGUIProcess(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
}

func requestGUIClose(p *os.Process, sig os.Signal) error { return p.Signal(sig) }

func activateNativeGUI(pid int) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if runtime.GOOS == "darwin" {
		const activate = `ObjC.import('AppKit'); function run(args) { $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(args[0])).activateWithOptions($.NSApplicationActivateIgnoringOtherApps); }`
		_ = exec.CommandContext(ctx, "/usr/bin/osascript", "-l", "JavaScript", "-e", activate, strconv.Itoa(pid)).Run()
		return
	}
	_ = exec.CommandContext(ctx, "xdotool", "search", "--onlyvisible", "--pid", strconv.Itoa(pid), "windowactivate").Run()
}
