package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/tern"
)

const (
	// ExitCodeSuccess indicates a DAG run completed with all terminal ports in success_ports.
	ExitCodeSuccess = 0
	// ExitCodeError indicates an engine failure, invalid arguments, or cancelled/interrupted run.
	ExitCodeError = 1
	// ExitCodeWaiting indicates handoff while waiting_human or still running on wait timeout.
	ExitCodeWaiting = 2
	// ExitCodeNegative indicates a DAG run completed cleanly with a non-success terminal port.
	ExitCodeNegative = 3
)

// ExitError carries an explicit process exit code for CLI commands such as
// `kephal flow` and `kephal node`.
type ExitError struct {
	Code   int
	Err    error
	Silent bool
}

func (e *ExitError) Error() string {
	if e == nil || e.Err == nil {
		return ""
	}
	return e.Err.Error()
}

func (e *ExitError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// ExitCode maps any error returned by cli.Run to its process exit status.
func ExitCode(err error) int {
	if err == nil {
		return ExitCodeSuccess
	}
	var exitErr *ExitError
	if errors.As(err, &exitErr) {
		return exitErr.Code
	}
	return ExitCodeError
}

type flowIO struct {
	Stdin           io.Reader
	Stdout          io.Writer
	Stderr          io.Writer
	IsStdinTTY      func() bool
	IsStdoutTTY     func() bool
	IsStderrTTY     func() bool
	DataDir         string
	ExplicitDataDir bool
	Ensure          func(context.Context, ipc.Client) error
	GetEnv          func(string) string
	GetWd           func() (string, error)
	OpenTTY         func() (io.WriteCloser, error)
}

func defaultFlowIO(dataDir string, explicit bool) flowIO {
	return flowIO{
		Stdin:           os.Stdin,
		Stdout:          os.Stdout,
		Stderr:          os.Stderr,
		IsStdinTTY:      func() bool { return isFileTTY(os.Stdin) },
		IsStdoutTTY:     func() bool { return isFileTTY(os.Stdout) },
		IsStderrTTY:     func() bool { return isFileTTY(os.Stderr) },
		DataDir:         dataDir,
		ExplicitDataDir: explicit,
		Ensure:          EnsureDaemon,
		GetEnv:          os.Getenv,
		GetWd:           os.Getwd,
	}
}

func (ioCfg flowIO) env(key string) string {
	if ioCfg.GetEnv != nil {
		return ioCfg.GetEnv(key)
	}
	return os.Getenv(key)
}

func (ioCfg flowIO) stdoutTTY() bool {
	if ioCfg.IsStdoutTTY != nil {
		return ioCfg.IsStdoutTTY()
	}
	return false
}

func (ioCfg flowIO) stdinTTY() bool {
	if ioCfg.IsStdinTTY != nil {
		return ioCfg.IsStdinTTY()
	}
	return false
}

func (ioCfg flowIO) stderrTTY() bool {
	if ioCfg.IsStderrTTY != nil {
		return ioCfg.IsStderrTTY()
	}
	return false
}

func (ioCfg flowIO) cwd() string {
	if ioCfg.GetWd != nil {
		if wd, err := ioCfg.GetWd(); err == nil {
			return wd
		}
	}
	wd, _ := os.Getwd()
	return wd
}

func (ioCfg flowIO) ensure(ctx context.Context, client ipc.Client) error {
	if ioCfg.Ensure != nil {
		return ioCfg.Ensure(ctx, client)
	}
	return nil
}

// flowCaller identifies who runs a flow command, for start and resume alike.
type flowCaller struct {
	paneID, threadID          string
	agent, model, effort      string
	parentRunID, parentNodeID string
}

// flowCallerFromEnv reads the calling session: the terminal pane only for an
// agent (no controlling TTY), the Kephal thread, and, inside a DAG node
// process, the run and node that process belongs to.
func flowCallerFromEnv(ioCfg flowIO) flowCaller {
	var c flowCaller
	if !canOpenControllingTTY(ioCfg) {
		c.paneID = strings.TrimSpace(ioCfg.env("KEPHAL_PANE_ID"))
	}
	c.threadID = strings.TrimSpace(ioCfg.env(agent.ThreadIDEnv))
	c.agent, c.model, c.effort = inferCLICallerMeta(ioCfg.env)
	c.parentRunID = strings.TrimSpace(ioCfg.env(agent.DAGRunIDEnv))
	if c.parentRunID != "" {
		c.parentNodeID = strings.TrimSpace(ioCfg.env(agent.DAGNodeIDEnv))
	}
	return c
}

func inferCLICallerMeta(getEnv func(string) string) (agentName, model, effort string) {
	if getEnv == nil {
		return "", "", ""
	}
	agentName = strings.TrimSpace(getEnv("KEPHAL_CALLER_AGENT"))
	model = strings.TrimSpace(getEnv("KEPHAL_CALLER_MODEL"))
	effort = strings.TrimSpace(getEnv("KEPHAL_CALLER_EFFORT"))
	if agentName == "" {
		switch {
		case strings.TrimSpace(getEnv("CLAUDECODE")) != "" || strings.TrimSpace(getEnv("CLAUDE_CODE_ENTRYPOINT")) != "":
			agentName = "claude"
		case strings.TrimSpace(getEnv("CODEX_THREAD_ID")) != "" || strings.TrimSpace(getEnv("CODEX_SANDBOX")) != "":
			agentName = "codex"
		case strings.TrimSpace(getEnv("ANTIGRAVITY_CLI")) != "" || strings.TrimSpace(getEnv("GEMINI_CLI")) != "":
			agentName = "agy"
		case strings.TrimSpace(getEnv("PI_CODING_AGENT_DIR")) != "":
			agentName = "pi"
		}
	}
	return agentName, model, effort
}

func isFileTTY(f *os.File) bool {
	if f == nil {
		return false
	}
	info, err := f.Stat()
	if err != nil {
		return false
	}
	return (info.Mode() & os.ModeCharDevice) != 0
}

func flushWriter(w io.Writer) {
	if fl, ok := w.(interface{ Flush() error }); ok {
		_ = fl.Flush()
	}
}

// extractDataDirArg extracts any `--data-dir` / `-data-dir` flag from args
// regardless of position while preserving all remaining subcommand arguments.
func extractDataDirArg(args []string) (dataDir string, rest []string, explicit bool, err error) {
	rest = make([]string, 0, len(args))
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			rest = append(rest, args[i:]...)
			break
		}
		if a == "--data-dir" || a == "-data-dir" {
			if i+1 >= len(args) {
				return "", nil, false, fmt.Errorf("%s requires a directory path", a)
			}
			dataDir = args[i+1]
			explicit = true
			i++
			continue
		}
		if v, ok := strings.CutPrefix(a, "--data-dir="); ok {
			dataDir = v
			explicit = true
			continue
		}
		if v, ok := strings.CutPrefix(a, "-data-dir="); ok {
			dataDir = v
			explicit = true
			continue
		}
		rest = append(rest, a)
	}
	return dataDir, rest, explicit, nil
}

// exitCodeForDAGSnapshot returns exit code 0, 1, 2, or 3 according to Design 9.1.
func exitCodeForDAGSnapshot(snap app.DAGRunSnapshotResult, waitTimedOut bool) int {
	state := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
	switch state {
	case tern.RunCompleted:
		var wf tern.ResolvedWorkflow
		if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
			_ = json.Unmarshal([]byte(snap.Run.SnapshotJSON), &wf)
		}
		if len(wf.Workflow.SuccessPorts) == 0 {
			return ExitCodeSuccess
		}
		var termPorts []string
		if strings.TrimSpace(snap.Run.TerminalPortsJSON) != "" {
			_ = json.Unmarshal([]byte(snap.Run.TerminalPortsJSON), &termPorts)
		}
		if len(termPorts) == 0 {
			return ExitCodeNegative
		}
		for _, p := range termPorts {
			if !slices.Contains(wf.Workflow.SuccessPorts, p) {
				return ExitCodeNegative
			}
		}
		return ExitCodeSuccess
	case tern.RunWaitingHuman:
		return ExitCodeWaiting
	case tern.RunRunning, tern.RunPending:
		if waitTimedOut {
			return ExitCodeWaiting
		}
		return ExitCodeWaiting
	default:
		return ExitCodeError
	}
}

func runFlow(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		printFlowUsage(ioCfg.Stdout)
		if len(args) == 0 {
			return &ExitError{Code: ExitCodeError, Err: errors.New("missing flow subcommand"), Silent: true}
		}
		return nil
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "ls":
		return runCatalogList(ctx, client, ioCfg, "flow", rest)
	case "inspect":
		return runCatalogInspect(ctx, client, ioCfg, "flow", rest)
	case "run":
		return runFlowOrNodeRun(ctx, client, ioCfg, "flow", rest)
	case "status":
		return runFlowStatus(ctx, client, ioCfg, rest)
	case "logs", "tail":
		return runFlowLogs(ctx, client, ioCfg, rest)
	case "wait":
		return runFlowWait(ctx, client, ioCfg, rest)
	case "resolve":
		return runFlowResolve(ctx, client, ioCfg, rest)
	case "resume":
		return runFlowResume(ctx, client, ioCfg, rest)
	case "cancel":
		return runFlowCancel(ctx, client, ioCfg, rest)
	case "shim":
		return runFlowShim(ioCfg, rest)
	case "trust":
		return runFlowTrust(ctx, client, ioCfg, rest)
	default:
		return &ExitError{
			Code: ExitCodeError,
			Err:  fmt.Errorf("unknown flow subcommand %q. Use ls, inspect, run, status, logs, wait, resolve, resume, cancel, shim or trust", sub),
		}
	}
}

func runNode(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		printNodeUsage(ioCfg.Stdout)
		if len(args) == 0 {
			return &ExitError{Code: ExitCodeError, Err: errors.New("missing node subcommand"), Silent: true}
		}
		return nil
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "ls":
		return runCatalogList(ctx, client, ioCfg, "node", rest)
	case "inspect":
		return runCatalogInspect(ctx, client, ioCfg, "node", rest)
	case "run":
		return runFlowOrNodeRun(ctx, client, ioCfg, "node", rest)
	default:
		return &ExitError{
			Code: ExitCodeError,
			Err:  fmt.Errorf("unknown node subcommand %q. Use ls, inspect or run", sub),
		}
	}
}

func printFlowUsage(w io.Writer) {
	if w == nil {
		return
	}
	fmt.Fprintln(w, "Usage: kephal flow <ls|inspect|run|status|logs|wait|resolve|resume|cancel|shim|trust> [flags]")
}

func printNodeUsage(w io.Writer) {
	if w == nil {
		return
	}
	fmt.Fprintln(w, "Usage: kephal node <ls|inspect|run> [flags]")
}

type flowWaitTimeouts struct {
	WaitTimeout     time.Duration // 0 means unlimited
	HumanInfinite   bool
	HumanTimeout    time.Duration // valid when !HumanInfinite; 0 means immediate Scheme B
	HumanTimeoutSec int           // -1 = infinite, 0 = immediate Scheme B, >0 = seconds
}

// resolveFlowTimeouts resolves wait & human timeouts according to Design 9.1:
//   - stdout TTY: both unlimited by default
//   - stdout non-TTY: wait=100s, human=5m by default
//   - env KEPHAL_WAIT_TIMEOUT / KEPHAL_HUMAN_TIMEOUT override defaults
//   - explicit CLI flags override env and defaults
func resolveFlowTimeouts(isStdoutTTY bool, waitFlag, humanFlag string, getEnv func(string) string) (flowWaitTimeouts, error) {
	var out flowWaitTimeouts
	if isStdoutTTY {
		out.WaitTimeout = 0
		out.HumanInfinite = true
		out.HumanTimeoutSec = -1
	} else {
		out.WaitTimeout = 100 * time.Second
		out.HumanInfinite = false
		out.HumanTimeout = 5 * time.Minute
		out.HumanTimeoutSec = 300
	}

	rawWait := strings.TrimSpace(waitFlag)
	if rawWait == "" && getEnv != nil {
		rawWait = strings.TrimSpace(getEnv("KEPHAL_WAIT_TIMEOUT"))
	}
	if rawWait != "" {
		d, inf, err := parseTimeoutSpec(rawWait, true)
		if err != nil {
			return flowWaitTimeouts{}, fmt.Errorf("invalid wait timeout %q: %w", rawWait, err)
		}
		if inf {
			out.WaitTimeout = 0
		} else {
			out.WaitTimeout = d
		}
	}

	rawHuman := strings.TrimSpace(humanFlag)
	if rawHuman == "" && getEnv != nil {
		rawHuman = strings.TrimSpace(getEnv("KEPHAL_HUMAN_TIMEOUT"))
	}
	if rawHuman != "" {
		d, inf, err := parseTimeoutSpec(rawHuman, false)
		if err != nil {
			return flowWaitTimeouts{}, fmt.Errorf("invalid human timeout %q: %w", rawHuman, err)
		}
		if inf {
			out.HumanInfinite = true
			out.HumanTimeout = 0
			out.HumanTimeoutSec = -1
		} else {
			out.HumanInfinite = false
			out.HumanTimeout = d
			if d == 0 {
				out.HumanTimeoutSec = 0
			} else {
				sec := int(math.Ceil(d.Seconds()))
				if sec < 1 {
					sec = 1
				}
				out.HumanTimeoutSec = sec
			}
		}
	}

	return out, nil
}

// parseTimeoutSpec parses duration specs like "100s", "5m", "0", "0s", "infinite".
// When zeroMeansInfinite is true (--wait-timeout), "0" and "0s" mean unlimited.
// When zeroMeansInfinite is false (--human-timeout), "0" and "0s" mean immediate 0s (Scheme B),
// while "infinite"/"inf"/"none"/"-1" mean unlimited.
func parseTimeoutSpec(raw string, zeroMeansInfinite bool) (time.Duration, bool, error) {
	s := strings.ToLower(strings.TrimSpace(raw))
	switch s {
	case "infinite", "inf", "unlimited", "none", "-1":
		return 0, true, nil
	case "0", "0s":
		if zeroMeansInfinite {
			return 0, true, nil
		}
		return 0, false, nil
	}
	if secs, err := strconv.Atoi(s); err == nil {
		if secs < 0 {
			return 0, true, nil
		}
		if secs == 0 && zeroMeansInfinite {
			return 0, true, nil
		}
		return time.Duration(secs) * time.Second, false, nil
	}
	d, err := time.ParseDuration(s)
	if err != nil {
		return 0, false, err
	}
	if d < 0 {
		return 0, true, nil
	}
	if d == 0 && zeroMeansInfinite {
		return 0, true, nil
	}
	return d, false, nil
}

type flowRunArgs struct {
	Target           string
	Goal             string
	Props            map[string]string
	Cwd              string
	HumanTimeout     string
	WaitTimeout      string
	RequireIsolation bool
	JSON             bool
	Async            bool
}

func parseFlowRunArgs(args []string) (flowRunArgs, error) {
	out := flowRunArgs{Props: map[string]string{}}
	var positionals []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--goal" || a == "-goal":
			if i+1 >= len(args) {
				return out, fmt.Errorf("%s requires a value", a)
			}
			out.Goal = args[i+1]
			i++
		case strings.HasPrefix(a, "--goal="):
			out.Goal = strings.TrimPrefix(a, "--goal=")
		case a == "--prop" || a == "-prop":
			if i+1 >= len(args) {
				return out, fmt.Errorf("%s requires key=value", a)
			}
			if err := addPropKV(out.Props, args[i+1]); err != nil {
				return out, err
			}
			i++
		case strings.HasPrefix(a, "--prop="):
			if err := addPropKV(out.Props, strings.TrimPrefix(a, "--prop=")); err != nil {
				return out, err
			}
		case a == "--cwd" || a == "-cwd":
			if i+1 >= len(args) {
				return out, fmt.Errorf("%s requires a path", a)
			}
			out.Cwd = args[i+1]
			i++
		case strings.HasPrefix(a, "--cwd="):
			out.Cwd = strings.TrimPrefix(a, "--cwd=")
		case a == "--human-timeout" || a == "-human-timeout":
			if i+1 >= len(args) {
				return out, fmt.Errorf("%s requires a duration", a)
			}
			out.HumanTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--human-timeout="):
			out.HumanTimeout = strings.TrimPrefix(a, "--human-timeout=")
		case a == "--wait-timeout" || a == "-wait-timeout":
			if i+1 >= len(args) {
				return out, fmt.Errorf("%s requires a duration", a)
			}
			out.WaitTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--wait-timeout="):
			out.WaitTimeout = strings.TrimPrefix(a, "--wait-timeout=")
		case a == "--require-isolation":
			out.RequireIsolation = true
		case a == "--json":
			out.JSON = true
		case a == "--async":
			out.Async = true
		case strings.HasPrefix(a, "-"):
			return out, fmt.Errorf("unknown flag %q", a)
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) == 0 {
		return out, errors.New("target flow/node ID or path is required")
	}
	if len(positionals) > 1 {
		return out, fmt.Errorf("unexpected extra arguments: %v", positionals[1:])
	}
	out.Target = strings.TrimSpace(positionals[0])
	return out, nil
}

func addPropKV(dst map[string]string, raw string) error {
	k, v, ok := strings.Cut(raw, "=")
	k = strings.TrimSpace(k)
	if !ok || k == "" {
		return fmt.Errorf("invalid --prop %q: expected key=value", raw)
	}
	dst[k] = v
	return nil
}

type flowWaitArgs struct {
	RunID        string
	HumanTimeout string
	WaitTimeout  string
	JSON         bool
}

func parseFlowWaitArgs(args []string) (flowWaitArgs, error) {
	var out flowWaitArgs
	var positionals []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--human-timeout" || a == "-human-timeout":
			if i+1 >= len(args) {
				return out, fmt.Errorf("%s requires a duration", a)
			}
			out.HumanTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--human-timeout="):
			out.HumanTimeout = strings.TrimPrefix(a, "--human-timeout=")
		case a == "--wait-timeout" || a == "-wait-timeout":
			if i+1 >= len(args) {
				return out, fmt.Errorf("%s requires a duration", a)
			}
			out.WaitTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--wait-timeout="):
			out.WaitTimeout = strings.TrimPrefix(a, "--wait-timeout=")
		case a == "--json":
			out.JSON = true
		case strings.HasPrefix(a, "-"):
			return out, fmt.Errorf("unknown flag %q", a)
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) == 0 {
		return out, errors.New("run_id is required")
	}
	if len(positionals) > 1 {
		return out, fmt.Errorf("unexpected extra arguments: %v", positionals[1:])
	}
	out.RunID = strings.TrimSpace(positionals[0])
	return out, nil
}

func runFlowOrNodeRun(ctx context.Context, client ipc.Client, ioCfg flowIO, kind string, args []string) error {
	parsed, err := parseFlowRunArgs(args)
	if err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	timeouts, err := resolveFlowTimeouts(ioCfg.stdoutTTY(), parsed.WaitTimeout, parsed.HumanTimeout, ioCfg.env)
	if err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	cwd := strings.TrimSpace(parsed.Cwd)
	if cwd == "" {
		cwd = ioCfg.cwd()
	}
	if cwd != "" {
		if abs, err := filepath.Abs(cwd); err == nil {
			cwd = abs
		}
	}

	depth := 0
	if raw := strings.TrimSpace(ioCfg.env("KEPHAL_DAG_DEPTH")); raw != "" {
		if n, convErr := strconv.Atoi(raw); convErr == nil && n >= 0 {
			depth = n
		}
	}

	startHumanSec := timeouts.HumanTimeoutSec
	if startHumanSec < 0 {
		startHumanSec = -1
	}

	caller := flowCallerFromEnv(ioCfg)

	var started app.DAGRunSnapshotResult
	if err := client.Call(ctx, "dag.run.start", "", app.DAGRunStartParams{
		Kind:             kind,
		Target:           parsed.Target,
		Goal:             parsed.Goal,
		Props:            parsed.Props,
		Cwd:              cwd,
		CallerKind:       "cli",
		CallerPaneID:     caller.paneID,
		CallerThreadID:   caller.threadID,
		CallerAgent:      caller.agent,
		CallerModel:      caller.model,
		CallerEffort:     caller.effort,
		HumanTimeoutSec:  startHumanSec,
		Depth:            depth + 1,
		RequireIsolation: parsed.RequireIsolation,
		ParentRunID:      caller.parentRunID,
		ParentNodeID:     caller.parentNodeID,
	}, &started); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	runID := started.Run.ID
	if parsed.JSON {
		if parsed.Async {
			return writeJSONOutput(ioCfg.Stdout, flowResultOutput{
				Status: "started",
				RunID:  runID,
			})
		}
	} else {
		fmt.Fprintf(ioCfg.Stdout, "status: started\nrun_id: %s\n", runID)
		flushWriter(ioCfg.Stdout)
		if parsed.Async {
			return nil
		}
	}

	return waitAndRenderDAGRun(ctx, client, ioCfg, runID, timeouts, parsed.JSON)
}

func runFlowWait(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	parsed, err := parseFlowWaitArgs(args)
	if err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	timeouts, err := resolveFlowTimeouts(ioCfg.stdoutTTY(), parsed.WaitTimeout, parsed.HumanTimeout, ioCfg.env)
	if err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	return waitAndRenderDAGRun(ctx, client, ioCfg, parsed.RunID, timeouts, parsed.JSON)
}

func waitAndRenderDAGRun(ctx context.Context, client ipc.Client, ioCfg flowIO, runID string, timeouts flowWaitTimeouts, asJSON bool) error {
	startTime := time.Now()
	var waitDeadline time.Time
	if timeouts.WaitTimeout > 0 {
		waitDeadline = startTime.Add(timeouts.WaitTimeout)
	}
	var humanSeenAt time.Time
	var lastSnap app.DAGRunSnapshotResult
	haveSnap := false

	emitter := newDAGProgressEmitter(ioCfg, runID, runID)
	emitter.Start()
	defer func() {
		emitter.Finish(lastSnap)
	}()

	finishAndRender := func(snap app.DAGRunSnapshotResult, waitTimedOut bool) error {
		emitter.Finish(snap)
		return renderFinalDAGOutput(ioCfg.Stdout, snap, waitTimedOut, asJSON)
	}

	for {
		if ctx.Err() != nil {
			// Signal received (SIGINT/SIGTERM/SIGHUP): never cancel the run!
			return renderInterruptedWaitHandoff(client, ioCfg, emitter, runID, lastSnap, haveSnap, asJSON)
		}

		chunkMs := 25000
		if !waitDeadline.IsZero() {
			rem := time.Until(waitDeadline)
			if rem <= 0 {
				if !haveSnap {
					fetchCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
					_ = client.Call(fetchCtx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &lastSnap)
					cancel()
					haveSnap = lastSnap.Run.ID != ""
				}
				return finishAndRender(lastSnap, true)
			}
			if int(rem.Milliseconds()) < chunkMs {
				chunkMs = max(int(rem.Milliseconds()), 50)
			}
		}
		if !timeouts.HumanInfinite && timeouts.HumanTimeout > 0 && !humanSeenAt.IsZero() {
			remHuman := time.Until(humanSeenAt.Add(timeouts.HumanTimeout))
			if remHuman <= 0 {
				return finishAndRender(lastSnap, false)
			}
			if int(remHuman.Milliseconds()) < chunkMs {
				chunkMs = max(int(remHuman.Milliseconds()), 50)
			}
		}

		ht := timeouts.HumanTimeoutSec
		var snap app.DAGRunSnapshotResult
		err := client.Call(ctx, "dag.run.wait", "", app.DAGRunWaitParams{
			RunID:           runID,
			WaitMs:          chunkMs,
			HumanTimeoutSec: &ht,
		}, &snap)
		if err != nil {
			if ctx.Err() != nil {
				return renderInterruptedWaitHandoff(client, ioCfg, emitter, runID, lastSnap, haveSnap, asJSON)
			}
			emitter.Finish(lastSnap)
			return &ExitError{Code: ExitCodeError, Err: err}
		}
		lastSnap = snap
		haveSnap = true
		emitter.Update(snap)

		st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
		if st.IsTerminal() || st == tern.RunInterrupted {
			return finishAndRender(snap, false)
		}

		if st == tern.RunWaitingHuman {
			if !timeouts.HumanInfinite {
				if timeouts.HumanTimeout == 0 || !snap.TimedOut {
					return finishAndRender(snap, false)
				}
				if humanSeenAt.IsZero() {
					humanSeenAt = earliestBlockedTime(snap)
				}
				if time.Since(humanSeenAt) >= timeouts.HumanTimeout {
					return finishAndRender(snap, false)
				}
			}
		} else {
			humanSeenAt = time.Time{}
		}

		if !waitDeadline.IsZero() && time.Now().After(waitDeadline) {
			return finishAndRender(snap, true)
		}
	}
}

func earliestBlockedTime(snap app.DAGRunSnapshotResult) time.Time {
	var earliest int64
	for _, ns := range snap.Nodes {
		if ns.State == string(tern.NodeWaitingHuman) && ns.BlockedSince != nil {
			if earliest == 0 || *ns.BlockedSince < earliest {
				earliest = *ns.BlockedSince
			}
		}
	}
	if earliest > 0 {
		return time.Unix(earliest, 0)
	}
	return time.Now()
}

func renderInterruptedWaitHandoff(client ipc.Client, ioCfg flowIO, emitter *dagProgressEmitter, runID string, lastSnap app.DAGRunSnapshotResult, haveSnap bool, asJSON bool) error {
	if !haveSnap || lastSnap.Run.ID == "" {
		fetchCtx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
		var fresh app.DAGRunSnapshotResult
		if err := client.Call(fetchCtx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &fresh); err == nil && fresh.Run.ID != "" {
			lastSnap = fresh
			haveSnap = true
		}
		cancel()
	}
	if !haveSnap {
		lastSnap = app.DAGRunSnapshotResult{
			Run: store.DAGRunRecord{
				ID:    runID,
				State: string(tern.RunRunning),
			},
		}
	}
	emitter.Finish(lastSnap)
	return renderFinalDAGOutput(ioCfg.Stdout, lastSnap, true, asJSON)
}

type flowResultOutput struct {
	Status         string   `json:"status"`
	RunID          string   `json:"run_id"`
	Ports          []string `json:"ports,omitempty"`
	Duration       string   `json:"duration,omitempty"`
	NodesExecuted  int      `json:"nodes_executed,omitempty"`
	Retries        int      `json:"retries,omitempty"`
	Summary        string   `json:"summary,omitempty"`
	Artifacts      []string `json:"artifacts,omitempty"`
	BlockedNode    string   `json:"blocked_node,omitempty"`
	AvailablePorts []string `json:"available_ports,omitempty"`
	ActiveNodes    []string `json:"active_nodes,omitempty"`
	FailedNode     string   `json:"failed_node,omitempty"`
	Error          string   `json:"error,omitempty"`
	Output         string   `json:"output,omitempty"`
	ResumeCmd      string   `json:"resume_cmd,omitempty"`
	Details        string   `json:"details,omitempty"`
	Warnings       []string `json:"warnings,omitempty"`
}

func buildFlowResultOutput(snap app.DAGRunSnapshotResult) flowResultOutput {
	var wf tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
		_ = json.Unmarshal([]byte(snap.Run.SnapshotJSON), &wf)
	}
	nodeInfo := make(map[string]tern.ResolvedNode, len(wf.Nodes))
	for _, n := range wf.Nodes {
		nodeInfo[n.ID] = n
	}

	state := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
	out := flowResultOutput{
		Status:   string(state),
		RunID:    snap.Run.ID,
		Warnings: snap.Warnings,
	}

	switch state {
	case tern.RunCompleted:
		var ports []string
		if strings.TrimSpace(snap.Run.TerminalPortsJSON) != "" {
			_ = json.Unmarshal([]byte(snap.Run.TerminalPortsJSON), &ports)
		}
		out.Ports = ports
		executed, retries := countExecutedAndRetries(snap)
		out.NodesExecuted = executed
		out.Retries = retries
		out.Duration = formatDAGDuration(snap.Run.CreatedAt, snap.Run.EndedAt)
		out.Summary = strings.TrimSpace(snap.Run.Summary)
		out.Artifacts = collectRunArtifacts(snap)

	case tern.RunWaitingHuman:
		var blockedNode store.DAGNodeStateRecord
		found := false
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeWaitingHuman) {
				blockedNode = ns
				found = true
				break
			}
		}
		if found {
			rn := nodeInfo[blockedNode.NodeID]
			title := rn.Title
			if title == "" {
				title = blockedNode.NodeID
			}
			out.BlockedNode = fmt.Sprintf("%s (%s)", blockedNode.NodeID, title)
			out.AvailablePorts = slices.Clone(rn.Outputs)
			out.Summary = strings.TrimSpace(blockedNode.LastSummary)
			portHint := "<port>"
			if len(rn.Outputs) > 0 {
				portHint = "<" + strings.Join(rn.Outputs, "|") + ">"
			}
			out.ResumeCmd = fmt.Sprintf("kephal flow resolve %s %s --port %s --wait", snap.Run.ID, blockedNode.NodeID, portHint)
		} else {
			out.ResumeCmd = fmt.Sprintf("kephal flow resolve %s --port <port> --wait", snap.Run.ID)
		}
		if snap.Run.RunDir != "" {
			out.Details = displayRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, "run.json"))
		}

	case tern.RunRunning, tern.RunPending:
		out.Status = string(tern.RunRunning)
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeRunning) || ns.State == string(tern.NodeReady) {
				rn := nodeInfo[ns.NodeID]
				title := rn.Title
				if title == "" {
					title = ns.NodeID
				}
				if rn.MaxLoops > 0 && ns.Iterations > 0 {
					out.ActiveNodes = append(out.ActiveNodes, fmt.Sprintf("%s (%s, iteration %d/%d)", ns.NodeID, title, ns.Iterations, rn.MaxLoops))
				} else {
					out.ActiveNodes = append(out.ActiveNodes, fmt.Sprintf("%s (%s)", ns.NodeID, title))
				}
			}
		}
		out.ResumeCmd = fmt.Sprintf("kephal flow wait %s", snap.Run.ID)

	default:
		// failed, cancelled, interrupted
		out.Error = strings.TrimSpace(snap.Run.Error)
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeFailed) || ns.State == string(tern.NodeInterrupted) {
				rn := nodeInfo[ns.NodeID]
				title := rn.Title
				if title == "" {
					title = ns.NodeID
				}
				out.FailedNode = fmt.Sprintf("%s (%s)", ns.NodeID, title)
				if out.Summary == "" {
					out.Summary = strings.TrimSpace(ns.LastSummary)
				}
				if ns.LastOutputRel != "" && snap.Run.RunDir != "" {
					out.Output = displayRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, ns.LastOutputRel))
				}
				break
			}
		}
		if out.Output == "" {
			for i := len(snap.Attempts) - 1; i >= 0; i-- {
				att := snap.Attempts[i]
				if att.OutputRel != "" && snap.Run.RunDir != "" {
					out.Output = displayRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, att.OutputRel))
					if out.Error == "" && att.Error != "" {
						out.Error = att.Error
					}
					break
				}
			}
		}
		if state == tern.RunInterrupted {
			out.ResumeCmd = fmt.Sprintf("kephal flow resume %s --retry-interrupted --wait", snap.Run.ID)
		}
		if state == tern.RunFailed {
			for _, ns := range snap.Nodes {
				if ns.State == string(tern.NodeFailed) {
					out.ResumeCmd = fmt.Sprintf("kephal flow resume %s --retry-failed --wait", snap.Run.ID)
					break
				}
			}
		}
	}
	return out
}

func renderFinalDAGOutput(w io.Writer, snap app.DAGRunSnapshotResult, waitTimedOut bool, asJSON bool) error {
	payload := buildFlowResultOutput(snap)
	if asJSON {
		if err := writeJSONOutput(w, payload); err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
	} else {
		writeTextFlowResult(w, payload)
		flushWriter(w)
	}
	code := exitCodeForDAGSnapshot(snap, waitTimedOut)
	if code == ExitCodeSuccess {
		return nil
	}
	return &ExitError{Code: code, Silent: true}
}

func writeJSONOutput(w io.Writer, v any) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		return err
	}
	flushWriter(w)
	return nil
}

func writeTextFlowResult(w io.Writer, out flowResultOutput) {
	if w == nil {
		return
	}
	fmt.Fprintf(w, "status: %s\n", out.Status)
	fmt.Fprintf(w, "run_id: %s\n", out.RunID)
	switch out.Status {
	case string(tern.RunCompleted):
		if len(out.Ports) > 0 {
			fmt.Fprintf(w, "ports: %s\n", strings.Join(out.Ports, ", "))
		}
		retryWord := "retries"
		if out.Retries == 1 {
			retryWord = "retry"
		}
		fmt.Fprintf(w, "duration: %s (nodes: %d executed, %d %s)\n", out.Duration, out.NodesExecuted, out.Retries, retryWord)
		writeMultilineField(w, "summary", out.Summary)
		if len(out.Artifacts) > 0 {
			fmt.Fprintln(w, "artifacts:")
			for _, a := range out.Artifacts {
				fmt.Fprintf(w, "  - %s\n", a)
			}
		}
	case string(tern.RunWaitingHuman):
		if out.BlockedNode != "" {
			fmt.Fprintf(w, "blocked_node: %s\n", out.BlockedNode)
		}
		if len(out.AvailablePorts) > 0 {
			fmt.Fprintf(w, "available_ports: [%s]\n", strings.Join(out.AvailablePorts, ", "))
		}
		writeMultilineField(w, "summary", out.Summary)
		if out.ResumeCmd != "" {
			fmt.Fprintf(w, "resume_cmd: %s\n", out.ResumeCmd)
		}
		if out.Details != "" {
			fmt.Fprintf(w, "details: %s\n", out.Details)
		}
	case string(tern.RunRunning):
		if len(out.ActiveNodes) > 0 {
			fmt.Fprintf(w, "active_nodes: %s\n", strings.Join(out.ActiveNodes, ", "))
		}
		if out.ResumeCmd != "" {
			fmt.Fprintf(w, "resume_cmd: %s\n", out.ResumeCmd)
		}
	default:
		if out.FailedNode != "" {
			fmt.Fprintf(w, "failed_node: %s\n", out.FailedNode)
		}
		if out.Error != "" {
			fmt.Fprintf(w, "error: %s\n", out.Error)
		}
		writeMultilineField(w, "summary", out.Summary)
		if out.Output != "" {
			fmt.Fprintf(w, "output: %s\n", out.Output)
		}
		if out.ResumeCmd != "" {
			fmt.Fprintf(w, "resume_cmd: %s\n", out.ResumeCmd)
		}
	}
	if len(out.Warnings) > 0 {
		fmt.Fprintln(w, "warnings:")
		for _, warn := range out.Warnings {
			fmt.Fprintf(w, "  - %s\n", warn)
		}
	}
}

func writeMultilineField(w io.Writer, key, val string) {
	val = strings.TrimSpace(val)
	if val == "" {
		return
	}
	fmt.Fprintf(w, "%s: |\n", key)
	for _, line := range strings.Split(strings.ReplaceAll(val, "\r\n", "\n"), "\n") {
		fmt.Fprintf(w, "  %s\n", line)
	}
}

func countExecutedAndRetries(snap app.DAGRunSnapshotResult) (executed int, retries int) {
	for _, ns := range snap.Nodes {
		if ns.Attempts > 0 {
			executed++
		}
	}
	byNodeIter := make(map[string]int)
	for _, att := range snap.Attempts {
		key := fmt.Sprintf("%s#%d", att.NodeID, max(att.Iteration, 1))
		byNodeIter[key]++
	}
	for _, count := range byNodeIter {
		if count > 1 {
			retries += count - 1
		}
	}
	return executed, retries
}

func formatDAGDuration(createdAt int64, endedAt *int64) string {
	var end int64
	if endedAt != nil {
		end = *endedAt
	} else {
		end = time.Now().Unix()
	}
	if end <= createdAt {
		return "0s"
	}
	return (time.Duration(end-createdAt) * time.Second).String()
}

func collectRunArtifacts(snap app.DAGRunSnapshotResult) []string {
	var out []string
	add := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if snap.Run.RunDir != "" && !filepath.IsAbs(p) {
			p = displayRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, p))
		}
		if !slices.Contains(out, p) {
			out = append(out, p)
		}
	}
	for _, att := range snap.Attempts {
		if att.State != "done" {
			continue
		}
		if strings.TrimSpace(att.ArtifactsJSON) != "" && att.ArtifactsJSON != "[]" {
			var arts []string
			if json.Unmarshal([]byte(att.ArtifactsJSON), &arts) == nil {
				for _, a := range arts {
					add(a)
				}
			}
		}
	}
	return out
}

func displayRunPath(cwd, fullPath string) string {
	if cwd != "" {
		if rel, err := filepath.Rel(cwd, fullPath); err == nil && !strings.HasPrefix(rel, "..") {
			return filepath.ToSlash(rel)
		}
	}
	return filepath.ToSlash(fullPath)
}
