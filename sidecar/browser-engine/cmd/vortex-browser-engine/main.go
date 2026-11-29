package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"runtime"

	"vortex-browser-engine/internal/cef"
	"vortex-browser-engine/internal/server"
)

func init() {
	// CEF UI message pump requires the main goroutine pinned to OS thread 0.
	runtime.LockOSThread()
}

func main() {
	// CEF renderer/GPU/utility child processes respawn this same pure-Go binary
	// with `--type=...`. Opt them out of Windows 11 windowless timer throttling
	// BEFORE entering cef_execute_process so GPU capture frames don't bunch to 15.6ms.
	if handled, code := cef.MaybeExecuteSubprocess(); handled {
		os.Exit(code)
	}

	sock := flag.String("socket", filepath.Join(os.TempDir(), "vortex-browser-engine.sock"), "private AF_UNIX socket path")
	profile := flag.String("profile", "", "browser profile directory")
	printCefDir := flag.Bool("print-cef-dir", false, "print resolved CEF runtime directory and exit")
	flag.Parse()

	if *printCefDir {
		fmt.Println(cef.ResolveCEFDir())
		return
	}

	profDir := *profile
	if profDir == "" {
		profDir = os.Getenv("VORTEX_BROWSER_PROFILE")
	}
	if profDir == "" {
		profDir = filepath.Join(os.TempDir(), "vortex-browser-profile")
	}

	err := server.Run(server.Options{
		SocketPath: *sock,
		ProfileDir: profDir,
		OnListening: func() {
			_, _ = os.Stdout.WriteString("listening\n")
			_ = os.Stdout.Sync()
		},
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "vortex-browser-engine: %v\n", err)
		os.Exit(1)
	}
}
