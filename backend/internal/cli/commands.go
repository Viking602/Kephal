package cli

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/cua"
	"kephal/internal/domain"
	"kephal/internal/extensions"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/workspace/webcheck"
)

func runDoctor(ctx context.Context, dir string, client ipc.Client, adapters map[string]agent.Adapter) error {
	settings, _ := app.LoadRuntimeSettings(dir)
	health := map[string]any{
		"DataDir":        dir,
		"IPCVersion":     ipc.Version,
		"Runtimes":       app.ProbeAllWithConfig(ctx, adapters, settings),
		"ComputerDriver": cua.ProbeStatus(ctx, cua.StatusOptions{DriverPathOverride: settings.ComputerUse.DriverPath}),
	}
	if chrome, err := webcheck.FindChrome(); err == nil {
		health["Chrome"] = chrome
	} else {
		health["Chrome"] = err.Error()
	}
	for _, command := range []string{"git"} {
		path, err := platform.FindExecutable(command)
		if err != nil {
			health[command] = err.Error()
		} else {
			health[command] = path
		}
	}
	if err := ping(ctx, client); err == nil {
		health["Daemon"] = "connected"
	} else {
		health["Daemon"] = "not connected"
	}
	return printJSON(health)
}

func runCtl(ctx context.Context, client ipc.Client, commandID string, posArgs []string) error {
	if len(posArgs) < 1 || len(posArgs) > 2 {
		return errors.New("usage: kephal ctl [--data-dir DIR] [--command-id ID] METHOD [JSON]")
	}
	if strings.EqualFold(strings.TrimSpace(posArgs[0]), "restart") {
		force := len(posArgs) == 2 && posArgs[1] == "--force"
		if len(posArgs) == 2 && !force {
			return errors.New("usage: kephal ctl [--data-dir DIR] restart [--force]")
		}
		if err := restartDaemon(ctx, client, app.PrepareRestartParams{Force: force}); err != nil {
			return err
		}
		info, err := pingConnectInfo(ctx, client)
		if err != nil {
			return err
		}
		return printJSON(info)
	}
	if commandID == "" {
		commandID = domain.ID()
	}
	data := json.RawMessage("null")
	if len(posArgs) == 2 {
		data = json.RawMessage(posArgs[1])
		if posArgs[1] == "-" {
			b, err := io.ReadAll(io.LimitReader(os.Stdin, (2<<20)+1))
			if err != nil {
				return err
			}
			if len(b) > 2<<20 {
				return errors.New("input exceeds limit")
			}
			data = b
		}
	}
	var result json.RawMessage
	if err := client.Call(ctx, posArgs[0], commandID, data, &result); err != nil {
		return err
	}
	return printJSON(result)
}

func runHookShim(args []string) int {
	fs := flag.NewFlagSet("hook-shim", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	rt := fs.String("runtime", "", "agent runtime id (claude, codex, agy, pi, dim)")
	ev := fs.String("event", "", "canonical hook event name")
	id := fs.String("id", "", "hook id")
	cwd := fs.String("cwd", "", "optional working directory")
	timeoutSec := fs.Int("timeout", 30, "hook timeout in seconds")
	pluginDir := fs.String("plugin-dir", "", "optional moejs script plugin root directory")
	handler := fs.String("handler", "", "optional exported JS/TS handler name")
	dataDir := fs.String("data-dir", os.Getenv("KEPHAL_DATA_DIR"), "optional Kephal data directory for plugin KV/data")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 1
	}
	if strings.TrimSpace(*pluginDir) != "" && strings.TrimSpace(*handler) != "" {
		dir := strings.TrimSpace(*dataDir)
		if dir == "" {
			dir, _ = resolveDataDir("")
		}
		return extensions.RunScriptHookShim(context.Background(), dir, *rt, *ev, *id, *pluginDir, *handler, *cwd, *timeoutSec, os.Stdin, os.Stdout, os.Stderr)
	}
	shellCmd := strings.TrimSpace(strings.Join(fs.Args(), " "))
	if shellCmd == "" {
		fmt.Fprintln(os.Stderr, "hook-shim: missing shell command after --")
		return 1
	}
	return extensions.RunHookShim(context.Background(), *rt, *ev, *id, *cwd, *timeoutSec, shellCmd, os.Stdin, os.Stdout, os.Stderr)
}

func runGuardDesktopInput(args []string) int {
	fs := flag.NewFlagSet("guard-desktop-input", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	rt := fs.String("runtime", "", "agent runtime id (claude, codex, agy, pi, dim)")
	enabled := fs.Bool("enabled", false, "whether "+domain.BuiltinComputerMCPID+" is currently enabled")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 1
	}
	return cua.RunShellGuardHook(*rt, *enabled, os.Stdin, os.Stdout, os.Stderr)
}
