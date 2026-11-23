package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
	"akivli/internal/ipc"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
	"akivli/internal/runtime/agy"
	"akivli/internal/runtime/claude"
	"akivli/internal/runtime/codex"
	"akivli/internal/store"
	"akivli/internal/tools"
	"akivli/internal/ui"
	"akivli/internal/workspace/webcheck"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	// Strip legacy macOS LaunchServices process serial number flag (e.g. -psn_0_12345)
	// passed when launching from a .app bundle via Finder / open.
	filtered := make([]string, 0, len(args))
	for _, a := range args {
		if strings.HasPrefix(a, "-psn_") {
			continue
		}
		filtered = append(filtered, a)
	}
	args = filtered

	mode := "gui"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		mode, args = args[0], args[1:]
	}
	if mode != "gui" && mode != "daemon" && mode != "mcp" {
		platform.AttachParentConsole()
	} else {
		for _, a := range args {
			if a == "-h" || a == "-help" || a == "--help" {
				platform.AttachParentConsole()
				break
			}
		}
	}
	var dataDir string
	flags := flag.NewFlagSet(mode, flag.ContinueOnError)
	flags.StringVar(&dataDir, "data-dir", os.Getenv("AKIVLI_DATA_DIR"), "local database, worktrees and artifacts")
	commandID := flags.String("command-id", "", "stable command ID for retrying a ctl mutation")
	exitWithParent := flags.Bool("exit-with-parent", false, "shut down the daemon when stdin closes")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	}
	if dataDir == "" {
		base, err := os.UserConfigDir()
		if err != nil {
			return err
		}
		dataDir = filepath.Join(base, "akivli")
	}
	dir, err := filepath.Abs(dataDir)
	if err != nil {
		return err
	}
	adapters := map[string]agent.Adapter{
		"codex":  codex.NewAdapter(os.Getenv("AKIVLI_CODEX")),
		"claude": claude.Adapter(os.Getenv("AKIVLI_CLAUDE")),
		"agy":    agy.Adapter(os.Getenv("AKIVLI_AGY")),
	}
	ctx, cancel := signal.NotifyContext(context.Background(), platform.ShutdownSignals()...)
	defer cancel()
	client := ipc.Client{DataDir: dir}
	switch mode {
	case "gui":
		ds := &daemonSession{client: client}
		defer ds.Stop()
		return ui.Run(client, ds.Ensure, ds.Stop)
	case "daemon":
		var parentPipe io.Reader
		if *exitWithParent {
			parentPipe = os.Stdin
		}
		return daemon(ctx, dir, adapters, parentPipe)
	case "mcp":
		return tools.Serve(ctx, client, os.Getenv(agent.ToolTokenEnv))
	case "doctor":
		settings, _ := app.LoadRuntimeSettings(dir)
		health := map[string]any{"DataDir": dir, "IPCVersion": ipc.Version, "Runtimes": app.ProbeAllWithConfig(ctx, adapters, settings)}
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
	case "ctl":
		if flags.NArg() < 1 || flags.NArg() > 2 {
			return errors.New("usage: akivli ctl [--data-dir DIR] [--command-id ID] METHOD [JSON]")
		}
		if *commandID == "" {
			*commandID = domain.ID()
		}
		data := json.RawMessage("null")
		if flags.NArg() == 2 {
			data = json.RawMessage(flags.Arg(1))
			if flags.Arg(1) == "-" {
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
		if err := client.Call(ctx, flags.Arg(0), *commandID, data, &result); err != nil {
			return err
		}
		return printJSON(result)
	default:
		return fmt.Errorf("unknown mode %q. Use gui, daemon, mcp, doctor or ctl", mode)
	}
}

func printJSON(v any) error {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}

func daemon(parent context.Context, dir string, adapters map[string]agent.Adapter, parentPipe io.Reader) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	lock, err := platform.Lock(filepath.Join(dir, "daemon.lock"))
	if err != nil {
		return fmt.Errorf("could not acquire daemon ownership of %s: %w", dir, err)
	}
	defer lock.Close()
	ln, err := ipc.Listen(dir)
	if err != nil {
		return err
	}
	defer ln.Close()
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	db, err := store.Open(ctx, dir)
	if err != nil {
		return err
	}
	defer db.Close()
	a, err := app.New(ctx, dir, db, adapters, cancel)
	if err != nil {
		return err
	}
	go a.WarmProbes(ctx)
	if parentPipe != nil {
		go func() {
			_, _ = io.Copy(io.Discard, parentPipe)
			a.RequestShutdown()
		}()
	}
	err = ipc.Serve(ctx, ln, a.Handle)
	cancel()
	a.Wait()
	return err
}

func ping(ctx context.Context, client ipc.Client) error {
	ctx, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
	defer cancel()
	var info app.ConnectInfo
	if err := client.Call(ctx, "ping", "", nil, &info); err != nil {
		return err
	}
	if info.Backend != "akivli" {
		return errors.New("unexpected backend on akivli endpoint")
	}
	return nil
}

type daemonSession struct {
	client  ipc.Client
	mu      sync.Mutex
	cmd     *exec.Cmd
	done    chan struct{}
	pipeW   *os.File
	stopped bool
}

func (d *daemonSession) Ensure(ctx context.Context) error {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return context.Canceled
	}
	d.mu.Unlock()
	if err := ping(ctx, d.client); err == nil {
		return nil
	}
	if err := os.MkdirAll(d.client.DataDir, 0700); err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	logPath := filepath.Join(d.client.DataDir, "daemon.log")
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	pipeR, pipeW, err := os.Pipe()
	if err != nil {
		_ = logFile.Close()
		return err
	}
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		_ = logFile.Close()
		_ = pipeR.Close()
		_ = pipeW.Close()
		return context.Canceled
	}
	cmd := exec.Command(exe, "daemon", "--data-dir", d.client.DataDir, "--exit-with-parent")
	cmd.Dir, cmd.Stdin, cmd.Stdout, cmd.Stderr = d.client.DataDir, pipeR, logFile, logFile
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		if !strings.EqualFold(key, "MYGO_AUTOMATION") {
			cmd.Env = append(cmd.Env, entry)
		}
	}
	platform.Detach(cmd)
	err = cmd.Start()
	_ = logFile.Close()
	_ = pipeR.Close()
	if err != nil {
		d.mu.Unlock()
		_ = pipeW.Close()
		return err
	}
	if d.pipeW != nil {
		_ = d.pipeW.Close()
	}
	done := make(chan struct{})
	d.cmd, d.done, d.pipeW = cmd, done, pipeW
	d.mu.Unlock()
	go func() {
		_ = cmd.Wait()
		close(done)
	}()
	wait, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	for {
		if ping(wait, d.client) == nil {
			return nil
		}
		select {
		case <-done:
			if ping(wait, d.client) == nil {
				return nil
			}
			return fmt.Errorf("daemon exited before ready. See %s", logPath)
		case <-wait.Done():
			return fmt.Errorf("could not connect to the daemon. See %s: %w", logPath, wait.Err())
		case <-time.After(120 * time.Millisecond):
		}
	}
}

func (d *daemonSession) Stop() {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	d.stopped = true
	cmd, done, pipeW := d.cmd, d.done, d.pipeW
	d.cmd, d.done, d.pipeW = nil, nil, nil
	d.mu.Unlock()

	callCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	shutErr := d.client.Call(callCtx, "shutdown", "", nil, nil)
	cancel()

	if pipeW != nil {
		_ = pipeW.Close()
	}

	if done != nil {
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			if cmd != nil && cmd.Process != nil {
				_ = cmd.Process.Kill()
			}
			select {
			case <-done:
			case <-time.After(500 * time.Millisecond):
			}
		}
		return
	}
	if shutErr == nil {
		deadline := time.Now().Add(2500 * time.Millisecond)
		for time.Now().Before(deadline) {
			if ping(context.Background(), d.client) != nil {
				return
			}
			time.Sleep(50 * time.Millisecond)
		}
	}
}
