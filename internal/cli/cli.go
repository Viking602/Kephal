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

	cefentry "kephal-browser-engine/entry"
	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/agy"
	"kephal/internal/runtime/claude"
	"kephal/internal/runtime/codex"
	"kephal/internal/runtime/dim"
	"kephal/internal/runtime/pi"
	"kephal/internal/sandbox"
	"kephal/internal/tools"
	"kephal/internal/ui"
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
	if mode == "version" || mode == "--version" || mode == "-version" {
		fmt.Printf("%s v%s (%s", buildinfo.ProductName, buildinfo.Version(), buildinfo.Channel())
		if c := buildinfo.Commit(); c != "" {
			fmt.Printf(", commit %s", c)
		}
		if d := buildinfo.BuildDate(); d != "" {
			fmt.Printf(", built %s", d)
		}
		fmt.Println(")")
		return nil
	}
	if mode == "hook-shim" {
		os.Exit(runHookShim(args))
	}
	if mode == sandbox.LandlockHelperMode {
		os.Exit(sandbox.RunLandlockHelper(args, os.Stderr))
	}
	if mode == "guard-desktop-input" {
		os.Exit(runGuardDesktopInput(args))
	}
	if mode == "browser-engine" {
		return cefentry.RunCLI(args)
	}
	attachConsoleIfNeeded(mode, args)
	if mode == "relay" {
		dir, err := resolveDataDir(os.Getenv("KEPHAL_DATA_DIR"))
		if err != nil {
			return err
		}
		ctx, cancel := signal.NotifyContext(context.Background(), platform.ShutdownSignals()...)
		defer cancel()
		return runRelay(ctx, dir, ipc.Client{DataDir: dir}, args)
	}
	if mode == "history" {
		rawDir, rest, _, err := extractDataDirArg(args)
		if err != nil {
			return err
		}
		if rawDir == "" {
			rawDir = os.Getenv("KEPHAL_DATA_DIR")
		}
		dir, err := resolveDataDir(rawDir)
		if err != nil {
			return err
		}
		ctx, cancel := signal.NotifyContext(context.Background(), platform.ShutdownSignals()...)
		defer cancel()
		return runHistory(ctx, ipc.Client{DataDir: dir}, defaultHistoryIO(), rest)
	}
	if mode == "flow" || mode == "dag" || mode == "node" {
		rawDir, rest, explicitDir, err := extractDataDirArg(args)
		if err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
		if rawDir == "" {
			rawDir = os.Getenv("KEPHAL_DATA_DIR")
		}
		dir, err := resolveDataDir(rawDir)
		if err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
		ctx, cancel := signal.NotifyContext(context.Background(), flowInterruptSignals()...)
		defer cancel()
		client := ipc.Client{DataDir: dir}
		ioCfg := defaultFlowIO(dir, explicitDir)
		if mode == "node" {
			return runNode(ctx, client, ioCfg, rest)
		}
		return runFlow(ctx, client, ioCfg, rest)
	}

	var dataDir string
	flags := flag.NewFlagSet(mode, flag.ContinueOnError)
	flags.StringVar(&dataDir, "data-dir", os.Getenv("KEPHAL_DATA_DIR"), "local database, worktrees and artifacts")
	commandID := flags.String("command-id", "", "stable command ID for retrying a ctl mutation")
	exitWithParent := flags.Bool("exit-with-parent", false, "shut down the daemon when stdin closes")
	externalMCP := flags.Bool("external", false, "serve external DAG orchestration MCP tools without a session token")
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
		// Enforce strictly one GUI main process per edition (Release ~/.kephal
		// vs DEV ~/.kephal-dev). A duplicate launch restores & focuses the
		// running window and exits cleanly.
		guard, acquired, err := platform.AcquireSingleInstance(dir)
		if err != nil {
			return err
		}
		if !acquired {
			_ = platform.ActivateExistingInstance(dir)
			err := ensureGUIDaemon(ctx, client)
			var busy *app.DaemonBusyError
			if errors.As(err, &busy) {
				return nil
			}
			return err
		}
		defer guard.Close()

		_ = platform.DisableBackgroundThrottling()
		defer platform.EnableHighResTimer()()
		ds := &daemonSession{client: client}
		defer ds.Stop()
		return ui.Run(client, ds.Ensure, func(ctx context.Context, req app.PrepareRestartParams) error {
			return restartDaemon(ctx, client, req)
		}, ds.Stop, guard)
	case "daemon":
		_ = platform.DisableBackgroundThrottling()
		var parentPipe io.Reader
		if *exitWithParent {
			parentPipe = os.Stdin
		}
		return runDaemon(ctx, dir, adapters, parentPipe)
	case "mcp":
		if *externalMCP {
			if err := EnsureDaemon(ctx, client); err != nil {
				return err
			}
			wd, _ := os.Getwd()
			return tools.ServeExternal(ctx, client, tools.ExternalMCPOptions{
				Cwd:          wd,
				CallerPaneID: os.Getenv("KEPHAL_PANE_ID"),
			})
		}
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
		return fmt.Errorf("unknown mode %q. Use gui, daemon, history, flow, dag, node, mcp, computer-mcp, browser-mcp, relay, hook-shim, guard-desktop-input, doctor or ctl", mode)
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
		"codex":  codex.NewAdapter(os.Getenv("KEPHAL_CODEX")),
		"claude": claude.Adapter(os.Getenv("KEPHAL_CLAUDE")),
		"agy":    agy.Adapter(os.Getenv("KEPHAL_AGY")),
		"pi":     pi.NewAdapter(os.Getenv("KEPHAL_PI")),
		"dim":    dim.NewAdapter(os.Getenv("KEPHAL_DIM")),
	}
}

func printJSON(v any) error {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}
