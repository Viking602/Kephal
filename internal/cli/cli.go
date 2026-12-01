package cli

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"

	"github.com/MoeForge/moego/json"

	cefentry "vortex-browser-engine/entry"
	"vortex/internal/buildinfo"
	"vortex/internal/ipc"
	"vortex/internal/platform"
	agent "vortex/internal/runtime"
	"vortex/internal/runtime/agy"
	"vortex/internal/runtime/claude"
	"vortex/internal/runtime/codex"
	"vortex/internal/runtime/dim"
	"vortex/internal/runtime/pi"
	"vortex/internal/tools"
	"vortex/internal/ui"
)

// Run parses CLI arguments and dispatches to the requested application mode
// (gui, daemon, mcp, hook-shim, doctor, or ctl).
func Run(args []string) error {
	args = stripLaunchArgs(args)

	mode := "gui"
	if len(os.Args) > 0 && strings.Contains(strings.ToLower(filepath.Base(os.Args[0])), "browser-engine") {
		mode = "browser-engine"
	}
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		mode, args = args[0], args[1:]
	}
	if mode == "hook-shim" {
		os.Exit(runHookShim(args))
	}
	if mode == "guard-desktop-input" {
		os.Exit(runGuardDesktopInput(args))
	}
	if mode == "browser-engine" {
		return cefentry.RunCLI(args)
	}
	attachConsoleIfNeeded(mode, args)
	if mode == "relay" {
		dir, err := resolveDataDir(os.Getenv("VORTEX_DATA_DIR"))
		if err != nil {
			return err
		}
		ctx, cancel := signal.NotifyContext(context.Background(), platform.ShutdownSignals()...)
		defer cancel()
		return runRelay(ctx, dir, ipc.Client{DataDir: dir}, args)
	}

	var dataDir string
	flags := flag.NewFlagSet(mode, flag.ContinueOnError)
	flags.StringVar(&dataDir, "data-dir", os.Getenv("VORTEX_DATA_DIR"), "local database, worktrees and artifacts")
	commandID := flags.String("command-id", "", "stable command ID for retrying a ctl mutation")
	exitWithParent := flags.Bool("exit-with-parent", false, "shut down the daemon when stdin closes")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	}

	dir, err := resolveDataDir(dataDir)
	if err != nil {
		return err
	}
	adapters := newAdapters()

	ctx, cancel := signal.NotifyContext(context.Background(), platform.ShutdownSignals()...)
	defer cancel()
	client := ipc.Client{DataDir: dir}

	switch mode {
	case "gui":
		// Enforce strictly one GUI main process per edition (Release ~/.vortex
		// vs DEV ~/.vortex-dev). A duplicate launch restores & focuses the
		// running window and exits cleanly.
		guard, acquired, err := platform.AcquireSingleInstance(dir)
		if err != nil {
			return err
		}
		if !acquired {
			_ = platform.ActivateExistingInstance(dir)
			return nil
		}
		defer guard.Close()

		_ = platform.DisableBackgroundThrottling()
		defer platform.EnableHighResTimer()()
		ds := &daemonSession{client: client, adapters: adapters}
		defer ds.Stop()
		return ui.Run(client, ds.Ensure, ds.Stop, guard, ds.LocalApp)
	case "daemon":
		_ = platform.DisableBackgroundThrottling()
		var parentPipe io.Reader
		if *exitWithParent {
			parentPipe = os.Stdin
		}
		return runDaemon(ctx, dir, adapters, parentPipe)
	case "mcp":
		return tools.Serve(ctx, client, os.Getenv(agent.ToolTokenEnv))
	case "computer-mcp":
		return tools.ServeComputer(ctx, client, os.Getenv(agent.ToolTokenEnv), os.Getenv(agent.ThreadIDEnv))
	case "browser-mcp":
		return tools.ServeBrowser(ctx, client, os.Getenv(agent.ToolTokenEnv), os.Getenv(agent.ThreadIDEnv))
	case "doctor":
		return runDoctor(ctx, dir, client, adapters)
	case "ctl":
		return runCtl(ctx, client, *commandID, flags.Args())
	default:
		return fmt.Errorf("unknown mode %q. Use gui, daemon, mcp, computer-mcp, browser-mcp, relay, hook-shim, guard-desktop-input, doctor or ctl", mode)
	}
}

// stripLaunchArgs strips legacy macOS LaunchServices process serial number flags
// (e.g. -psn_0_12345) passed when launching from a .app bundle via Finder / open.
func stripLaunchArgs(args []string) []string {
	filtered := make([]string, 0, len(args))
	for _, a := range args {
		if strings.HasPrefix(a, "-psn_") {
			continue
		}
		filtered = append(filtered, a)
	}
	return filtered
}

func attachConsoleIfNeeded(mode string, args []string) {
	if mode != "gui" && mode != "daemon" && mode != "mcp" && mode != "computer-mcp" && mode != "browser-mcp" && mode != "browser-engine" {
		platform.AttachParentConsole()
		return
	}
	for _, a := range args {
		if a == "-h" || a == "-help" || a == "--help" {
			platform.AttachParentConsole()
			return
		}
	}
}

func resolveDataDir(dataDir string) (string, error) {
	if dataDir == "" {
		var err error
		dataDir, err = buildinfo.DefaultDataDir()
		if err != nil {
			return "", err
		}
	}
	return filepath.Abs(dataDir)
}

func newAdapters() map[string]agent.Adapter {
	return map[string]agent.Adapter{
		"codex":  codex.NewAdapter(os.Getenv("VORTEX_CODEX")),
		"claude": claude.Adapter(os.Getenv("VORTEX_CLAUDE")),
		"agy":    agy.Adapter(os.Getenv("VORTEX_AGY")),
		"pi":     pi.NewAdapter(os.Getenv("VORTEX_PI")),
		"dim":    dim.NewAdapter(os.Getenv("VORTEX_DIM")),
	}
}

func printJSON(v any) error {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}
