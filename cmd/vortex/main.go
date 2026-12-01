package main

import (
	"fmt"
	"os"
	"runtime"

	"kephal/internal/buildinfo"
	"kephal/internal/cli"
	"kephal/internal/platform"
	cefentry "vortex-browser-engine/entry"
)

func init() {
	// CEF subprocesses, browser-engine message pump, and MyGo GUI all require
	// the main goroutine pinned to OS thread 0.
	runtime.LockOSThread()
}

func main() {
	// Assign a consistent Windows AppUserModelID before spawning or entering
	// any CEF subprocess or creating GUI windows so Windows groups all
	// processes of this edition (Release vs DEV) under one identity.
	platform.SetAppUserModelID(buildinfo.AppUserModelID())

	// Intercept CEF child processes (--type=gpu-process, --type=renderer,
	// --type=utility) immediately so they share the desktop executable without
	// initializing any GUI, daemon, or SQLite state.
	if handled, code := cefentry.MaybeExecuteSubprocess(); handled {
		os.Exit(code)
	}
	if err := cli.Run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
