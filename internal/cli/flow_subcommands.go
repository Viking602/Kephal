package cli

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/tern"
)

func resolveCLICwd(ioCfg flowIO, flagCwd string) string {
	cwd := strings.TrimSpace(flagCwd)
	if cwd == "" {
		cwd = ioCfg.cwd()
	}
	if cwd != "" {
		if abs, err := filepath.Abs(cwd); err == nil {
			cwd = abs
		}
	}
	return cwd
}

func runCatalogList(ctx context.Context, client ipc.Client, ioCfg flowIO, kind string, args []string) error {
	var (
		asJSON  bool
		flagCwd string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--json":
			asJSON = true
		case a == "--cwd" || a == "-cwd":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a path", a)}
			}
			flagCwd = args[i+1]
			i++
		case strings.HasPrefix(a, "--cwd="):
			flagCwd = strings.TrimPrefix(a, "--cwd=")
		default:
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown argument %q", a)}
		}
	}
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	var cat tern.Catalog
	if err := client.Call(ctx, "dag.catalog.list", "", app.DAGCatalogListParams{
		Cwd: resolveCLICwd(ioCfg, flagCwd),
	}, &cat); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	var skipped []tern.UntrustedPackage
	for _, sk := range cat.SkippedUntrusted {
		if sk.Kind == kind {
			skipped = append(skipped, sk)
		}
	}

	if kind == "node" {
		if asJSON {
			return writeJSONOutput(ioCfg.Stdout, struct {
				Nodes            []tern.NodePackage      `json:"nodes"`
				SkippedUntrusted []tern.UntrustedPackage `json:"skipped_untrusted,omitempty"`
			}{Nodes: cat.Nodes, SkippedUntrusted: skipped})
		}
		for _, np := range cat.Nodes {
			desc := firstNonEmpty(np.Summary, np.Plugin.Description, np.Plugin.Name)
			fmt.Fprintf(ioCfg.Stdout, "%s\t%s\t%s\n", np.Plugin.ID, np.Source, oneLineSummary(desc))
		}
	} else {
		if asJSON {
			return writeJSONOutput(ioCfg.Stdout, struct {
				Flows            []tern.FlowPackage      `json:"flows"`
				SkippedUntrusted []tern.UntrustedPackage `json:"skipped_untrusted,omitempty"`
			}{Flows: cat.Flows, SkippedUntrusted: skipped})
		}
		for _, fp := range cat.Flows {
			desc := firstNonEmpty(fp.Summary, fp.Workflow.Description, fp.Workflow.Name)
			fmt.Fprintf(ioCfg.Stdout, "%s\t%s\t%s\n", fp.Workflow.ID, fp.Source, oneLineSummary(desc))
		}
	}
	for _, sk := range skipped {
		fmt.Fprintf(ioCfg.Stdout, "# untrusted %s %q at %s (run: kephal flow trust %s)\n", sk.Kind, sk.ID, sk.Dir, sk.Dir)
	}
	flushWriter(ioCfg.Stdout)
	return nil
}

func runCatalogInspect(ctx context.Context, client ipc.Client, ioCfg flowIO, kind string, args []string) error {
	var (
		flagCwd     string
		positionals []string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--cwd" || a == "-cwd":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a path", a)}
			}
			flagCwd = args[i+1]
			i++
		case strings.HasPrefix(a, "--cwd="):
			flagCwd = strings.TrimPrefix(a, "--cwd=")
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) != 1 {
		return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("usage: kephal %s inspect <id|path>", kind)}
	}
	target := strings.TrimSpace(positionals[0])
	cwd := resolveCLICwd(ioCfg, flagCwd)

	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	var cat tern.Catalog
	if err := client.Call(ctx, "dag.catalog.list", "", app.DAGCatalogListParams{Cwd: cwd}, &cat); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	if kind == "node" {
		for _, np := range cat.Nodes {
			if np.Plugin.ID == target {
				doc := tern.SyncNodeMarkdown(np.ContractMD, np.Plugin)
				fmt.Fprint(ioCfg.Stdout, doc)
				flushWriter(ioCfg.Stdout)
				return nil
			}
		}
		if pkg, _, err := tern.NewManager(ioCfg.DataDir).ResolveNodePlugin(target, cwd); err == nil {
			doc := tern.SyncNodeMarkdown(pkg.ContractMD, pkg.Plugin)
			fmt.Fprint(ioCfg.Stdout, doc)
			flushWriter(ioCfg.Stdout)
			return nil
		}
		return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("node %q not found", target)}
	}

	for _, fp := range cat.Flows {
		if fp.Workflow.ID == target {
			doc := tern.SyncFlowMarkdown(fp.ContractMD, fp.Workflow)
			fmt.Fprint(ioCfg.Stdout, doc)
			flushWriter(ioCfg.Stdout)
			return nil
		}
	}
	if pkg, _, err := tern.NewManager(ioCfg.DataDir).ResolveFlow(target, cwd); err == nil {
		doc := tern.SyncFlowMarkdown(pkg.ContractMD, pkg.Workflow)
		fmt.Fprint(ioCfg.Stdout, doc)
		flushWriter(ioCfg.Stdout)
		return nil
	}
	return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("flow %q not found", target)}
}

func runFlowStatus(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	var (
		watch        bool
		asJSON       bool
		humanTimeout string
		waitTimeout  string
		positionals  []string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "-w" || a == "--watch":
			watch = true
		case a == "--json":
			asJSON = true
		case a == "--human-timeout" || a == "-human-timeout":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a duration", a)}
			}
			humanTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--human-timeout="):
			humanTimeout = strings.TrimPrefix(a, "--human-timeout=")
		case a == "--wait-timeout" || a == "-wait-timeout":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a duration", a)}
			}
			waitTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--wait-timeout="):
			waitTimeout = strings.TrimPrefix(a, "--wait-timeout=")
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) > 1 {
		return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unexpected extra arguments: %v", positionals[1:])}
	}
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	if len(positionals) == 0 {
		if watch {
			return &ExitError{Code: ExitCodeError, Err: errors.New("-w/--watch requires a run_id")}
		}
		var list app.DAGRunListResult
		if err := client.Call(ctx, "dag.run.list", "", app.DAGRunListParams{Limit: 20}, &list); err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
		if asJSON {
			return writeJSONOutput(ioCfg.Stdout, list)
		}
		if len(list.Runs) == 0 {
			fmt.Fprintln(ioCfg.Stdout, "no runs")
			flushWriter(ioCfg.Stdout)
			return nil
		}
		for _, r := range list.Runs {
			fmt.Fprintf(ioCfg.Stdout, "%s\t%s\t%s\t%s\n", r.ID, r.State, r.WorkflowID, oneLineSummary(firstNonEmpty(r.Summary, r.Goal, r.WorkflowName)))
		}
		flushWriter(ioCfg.Stdout)
		return nil
	}

	runID := strings.TrimSpace(positionals[0])
	if watch {
		timeouts, err := resolveFlowTimeouts(ioCfg.stdoutTTY(), waitTimeout, humanTimeout, ioCfg.env)
		if err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
		return waitAndRenderDAGRun(ctx, client, ioCfg, runID, timeouts, asJSON)
	}

	var snap app.DAGRunSnapshotResult
	if err := client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	payload := buildFlowResultOutput(snap)
	if asJSON {
		return writeJSONOutput(ioCfg.Stdout, payload)
	}
	writeTextFlowResult(ioCfg.Stdout, payload)
	flushWriter(ioCfg.Stdout)
	return nil
}

func runFlowResolve(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	var (
		port         string
		note         string
		wait         bool
		asJSON       bool
		humanTimeout string
		waitTimeout  string
		positionals  []string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--port" || a == "-port":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a port name", a)}
			}
			port = args[i+1]
			i++
		case strings.HasPrefix(a, "--port="):
			port = strings.TrimPrefix(a, "--port=")
		case a == "--note" || a == "-note":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires text", a)}
			}
			note = args[i+1]
			i++
		case strings.HasPrefix(a, "--note="):
			note = strings.TrimPrefix(a, "--note=")
		case a == "--wait" || a == "-wait":
			wait = true
		case a == "--json":
			asJSON = true
		case a == "--human-timeout" || a == "-human-timeout":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a duration", a)}
			}
			humanTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--human-timeout="):
			humanTimeout = strings.TrimPrefix(a, "--human-timeout=")
		case a == "--wait-timeout" || a == "-wait-timeout":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a duration", a)}
			}
			waitTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--wait-timeout="):
			waitTimeout = strings.TrimPrefix(a, "--wait-timeout=")
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) < 1 || len(positionals) > 2 {
		return &ExitError{Code: ExitCodeError, Err: errors.New("usage: kephal flow resolve <run_id> [node_id] --port <port> [--note ...] [--wait]")}
	}
	if strings.TrimSpace(port) == "" {
		return &ExitError{Code: ExitCodeError, Err: errors.New("--port is required")}
	}
	runID := strings.TrimSpace(positionals[0])
	nodeID := ""
	if len(positionals) == 2 {
		nodeID = strings.TrimSpace(positionals[1])
	}
	var timeouts flowWaitTimeouts
	if wait {
		var err error
		timeouts, err = resolveFlowTimeouts(ioCfg.stdoutTTY(), waitTimeout, humanTimeout, ioCfg.env)
		if err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
	}
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	var snap app.DAGRunSnapshotResult
	if err := client.Call(ctx, "dag.run.resolve", "", app.DAGRunResolveParams{
		RunID:  runID,
		NodeID: nodeID,
		Port:   strings.TrimSpace(port),
		Note:   note,
	}, &snap); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	if wait {
		return waitAndRenderDAGRun(ctx, client, ioCfg, runID, timeouts, asJSON)
	}
	if asJSON {
		return writeJSONOutput(ioCfg.Stdout, flowResultOutput{Status: "resolved", RunID: runID})
	}
	fmt.Fprintf(ioCfg.Stdout, "status: resolved\nrun_id: %s\n", runID)
	flushWriter(ioCfg.Stdout)
	return nil
}

func runFlowResume(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	var (
		retryInterrupted bool
		retryFailed      bool
		wait             bool
		asJSON           bool
		humanTimeout     string
		waitTimeout      string
		positionals      []string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--retry-interrupted":
			retryInterrupted = true
		case a == "--retry-failed":
			retryFailed = true
		case a == "--wait" || a == "-wait":
			wait = true
		case a == "--json":
			asJSON = true
		case a == "--human-timeout" || a == "-human-timeout":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a duration", a)}
			}
			humanTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--human-timeout="):
			humanTimeout = strings.TrimPrefix(a, "--human-timeout=")
		case a == "--wait-timeout" || a == "-wait-timeout":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a duration", a)}
			}
			waitTimeout = args[i+1]
			i++
		case strings.HasPrefix(a, "--wait-timeout="):
			waitTimeout = strings.TrimPrefix(a, "--wait-timeout=")
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) != 1 {
		return &ExitError{Code: ExitCodeError, Err: errors.New("usage: kephal flow resume <run_id> [--retry-interrupted] [--retry-failed] [--wait]")}
	}
	runID := strings.TrimSpace(positionals[0])
	var timeouts flowWaitTimeouts
	if wait {
		var err error
		timeouts, err = resolveFlowTimeouts(ioCfg.stdoutTTY(), waitTimeout, humanTimeout, ioCfg.env)
		if err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
	}
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	// A resume from an agent pane (or a DAG node) re-attaches the run to that
	// session, using the same caller rules as `flow run`.
	caller := flowCallerFromEnv(ioCfg)
	var snap app.DAGRunSnapshotResult
	if err := client.Call(ctx, "dag.run.resume", "", app.DAGRunResumeParams{
		RunID:            runID,
		RetryInterrupted: retryInterrupted,
		RetryFailed:      retryFailed,
		CallerPaneID:     caller.paneID,
		CallerThreadID:   caller.threadID,
		CallerAgent:      caller.agent,
		CallerModel:      caller.model,
		CallerEffort:     caller.effort,
		ParentRunID:      caller.parentRunID,
		ParentNodeID:     caller.parentNodeID,
	}, &snap); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	if wait {
		return waitAndRenderDAGRun(ctx, client, ioCfg, runID, timeouts, asJSON)
	}
	if asJSON {
		return writeJSONOutput(ioCfg.Stdout, flowResultOutput{Status: "resumed", RunID: runID})
	}
	fmt.Fprintf(ioCfg.Stdout, "status: resumed\nrun_id: %s\n", runID)
	flushWriter(ioCfg.Stdout)
	return nil
}

func runFlowCancel(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	var (
		reason      string
		asJSON      bool
		positionals []string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--reason" || a == "-reason":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a reason", a)}
			}
			reason = args[i+1]
			i++
		case strings.HasPrefix(a, "--reason="):
			reason = strings.TrimPrefix(a, "--reason=")
		case a == "--json":
			asJSON = true
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) != 1 {
		return &ExitError{Code: ExitCodeError, Err: errors.New("usage: kephal flow cancel <run_id> [--reason ...]")}
	}
	runID := strings.TrimSpace(positionals[0])
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	var snap app.DAGRunSnapshotResult
	if err := client.Call(ctx, "dag.run.cancel", "", app.DAGRunCancelParams{
		RunID:  runID,
		Reason: reason,
	}, &snap); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	if asJSON {
		return writeJSONOutput(ioCfg.Stdout, flowResultOutput{Status: "cancelled", RunID: runID})
	}
	fmt.Fprintf(ioCfg.Stdout, "status: cancelled\nrun_id: %s\n", runID)
	flushWriter(ioCfg.Stdout)
	return nil
}

func runFlowShim(ioCfg flowIO, args []string) error {
	dir := filepath.Join(ioCfg.cwd(), "scripts")
	var positionals []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--dir" || a == "-dir":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a directory", a)}
			}
			dir = args[i+1]
			i++
		case strings.HasPrefix(a, "--dir="):
			dir = strings.TrimPrefix(a, "--dir=")
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) != 1 {
		return &ExitError{Code: ExitCodeError, Err: errors.New("usage: kephal flow shim <flow> [--dir ./scripts]")}
	}
	flowID := strings.TrimSpace(positionals[0])
	if !isSafeFlowShimID(flowID) {
		return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("invalid flow identifier %q for shim filename", flowID)}
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	target := filepath.Join(dir, flowID)
	f, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o755)
	if err != nil {
		if os.IsExist(err) {
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("shim target %s already exists; refusing to overwrite", target)}
		}
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	script := fmt.Sprintf("#!/usr/bin/env sh\nset -eu\nexec kephal flow run '%s' \"$@\"\n", flowID)
	_, writeErr := f.WriteString(script)
	closeErr := f.Close()
	if writeErr != nil {
		_ = os.Remove(target)
		return &ExitError{Code: ExitCodeError, Err: writeErr}
	}
	if closeErr != nil {
		return &ExitError{Code: ExitCodeError, Err: closeErr}
	}
	_ = os.Chmod(target, 0o755)
	fmt.Fprintln(ioCfg.Stdout, target)
	flushWriter(ioCfg.Stdout)
	return nil
}

func isSafeFlowShimID(id string) bool {
	if id == "" || id == "." || id == ".." || len(id) > 128 {
		return false
	}
	for _, r := range id {
		ok := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.'
		if !ok {
			return false
		}
	}
	return true
}

func runFlowTrust(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	var (
		flagCwd     string
		positionals []string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "--cwd" || a == "-cwd":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a directory", a)}
			}
			flagCwd = args[i+1]
			i++
		case strings.HasPrefix(a, "--cwd="):
			flagCwd = strings.TrimPrefix(a, "--cwd=")
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) != 1 {
		return &ExitError{Code: ExitCodeError, Err: errors.New("usage: kephal flow trust <flow|path>")}
	}
	if !ioCfg.stdinTTY() {
		return &ExitError{
			Code: ExitCodeError,
			Err:  errors.New("kephal flow trust requires an interactive terminal (stdin must be a TTY); refusing non-interactive trust confirmation"),
		}
	}

	target := strings.TrimSpace(positionals[0])
	cwd := resolveCLICwd(ioCfg, flagCwd)
	pkgDir, err := locateProjectPackageDir(target, cwd)
	if err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	runners, scripts, err := inspectPackageForTrust(pkgDir)
	if err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	runnerText := "(none)"
	if len(runners) > 0 {
		runnerText = strings.Join(runners, ", ")
	}
	scriptText := "(none)"
	if len(scripts) > 0 {
		scriptText = strings.Join(scripts, ", ")
	}
	fmt.Fprintf(ioCfg.Stdout, "Package: %s\nRunners: %s\nScripts: %s\nTrust this package? [y/N]: ", pkgDir, runnerText, scriptText)
	flushWriter(ioCfg.Stdout)

	reader := ioCfg.Stdin
	if reader == nil {
		reader = os.Stdin
	}
	line, readErr := bufio.NewReader(reader).ReadString('\n')
	if readErr != nil && !errors.Is(readErr, io.EOF) {
		return &ExitError{Code: ExitCodeError, Err: readErr}
	}
	ans := strings.ToLower(strings.TrimSpace(line))
	if ans != "y" && ans != "yes" {
		return &ExitError{Code: ExitCodeError, Err: errors.New("trust confirmation cancelled")}
	}

	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	trusted := true
	var res app.DAGTrustSetResult
	if err := client.Call(ctx, "dag.trust.set", "", app.DAGTrustSetParams{
		Dir:     pkgDir,
		Trusted: &trusted,
	}, &res); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	fmt.Fprintf(ioCfg.Stdout, "trusted: %s\n", pkgDir)
	flushWriter(ioCfg.Stdout)
	return nil
}

func locateProjectPackageDir(target, cwd string) (string, error) {
	hasManifest := func(dir string) bool {
		if _, err := os.Stat(filepath.Join(dir, "flow.json")); err == nil {
			return true
		}
		if _, err := os.Stat(filepath.Join(dir, "node.json")); err == nil {
			return true
		}
		return false
	}
	tryPath := func(p string) (string, bool) {
		if p == "" {
			return "", false
		}
		if !filepath.IsAbs(p) && cwd != "" {
			p = filepath.Join(cwd, p)
		}
		abs, err := filepath.Abs(p)
		if err != nil {
			return "", false
		}
		info, err := os.Stat(abs)
		if err != nil {
			return "", false
		}
		if !info.IsDir() {
			abs = filepath.Dir(abs)
		}
		if hasManifest(abs) {
			return abs, true
		}
		return "", false
	}

	if dir, ok := tryPath(target); ok {
		return dir, nil
	}
	if cwd != "" {
		for _, sub := range []string{"flows", "nodes"} {
			if dir, ok := tryPath(filepath.Join(cwd, ".kephal", sub, target)); ok {
				return dir, nil
			}
		}
	}
	return "", fmt.Errorf("could not locate flow or node package %q (expected flow.json or node.json)", target)
}

func inspectPackageForTrust(pkgDir string) (runners []string, scripts []string, err error) {
	return tern.InspectPackageForTrust(pkgDir)
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

func oneLineSummary(s string) string {
	s = strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n"))
	if idx := strings.IndexByte(s, '\n'); idx >= 0 {
		s = strings.TrimSpace(s[:idx])
	}
	return s
}

func runFlowLogs(ctx context.Context, client ipc.Client, ioCfg flowIO, args []string) error {
	var (
		follow      bool
		browse      bool
		attemptNum  int
		positionals []string
	)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positionals = append(positionals, args[i+1:]...)
			break
		}
		switch {
		case a == "-h" || a == "--help":
			fmt.Fprintln(ioCfg.Stdout, "Usage: kephal flow logs <run_id> [node_id] [-f|--follow] [-b|--browse] [--attempt N]")
			flushWriter(ioCfg.Stdout)
			return nil
		case a == "-f" || a == "--follow":
			follow = true
		case a == "-b" || a == "--browse":
			browse = true
		case a == "--attempt" || a == "-attempt":
			if i+1 >= len(args) {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("%s requires a positive integer", a)}
			}
			n, err := strconv.Atoi(strings.TrimSpace(args[i+1]))
			if err != nil || n <= 0 {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("invalid --attempt value %q", args[i+1])}
			}
			attemptNum = n
			i++
		case strings.HasPrefix(a, "--attempt="):
			raw := strings.TrimPrefix(a, "--attempt=")
			n, err := strconv.Atoi(strings.TrimSpace(raw))
			if err != nil || n <= 0 {
				return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("invalid --attempt value %q", raw)}
			}
			attemptNum = n
		case strings.HasPrefix(a, "-"):
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unknown flag %q", a)}
		default:
			positionals = append(positionals, a)
		}
	}
	if len(positionals) == 0 {
		return &ExitError{Code: ExitCodeError, Err: errors.New("usage: kephal flow logs <run_id> [node_id] [-f|--follow] [--attempt N]")}
	}
	if len(positionals) > 2 {
		return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("unexpected extra arguments: %v", positionals[2:])}
	}
	if err := ioCfg.ensure(ctx, client); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}

	runID := strings.TrimSpace(positionals[0])
	nodeID := ""
	if len(positionals) >= 2 {
		nodeID = strings.TrimSpace(positionals[1])
	}

	var snap app.DAGRunSnapshotResult
	if err := client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err != nil {
		return &ExitError{Code: ExitCodeError, Err: err}
	}
	if nodeID == "" {
		nodeID = pickDefaultDAGLogNode(snap)
	}
	if nodeID == "" {
		return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("no nodes found in DAG run %q", runID)}
	}

	nodeTitle, runner := resolveDAGLogNodeMeta(snap, nodeID)
	out := ioCfg.Stdout
	fmt.Fprintf(out, "\x1b[1;36m━━━ Kephal DAG 节点日志 ━━━\x1b[0m\n")
	fmt.Fprintf(out, "\x1b[2mRun:\x1b[0m %s  \x1b[2mWorkflow:\x1b[0m %s  \x1b[2mState:\x1b[0m %s\n",
		snap.Run.ID, firstNonEmpty(snap.Run.WorkflowName, snap.Run.WorkflowID), snap.Run.State)
	if runner != "" {
		fmt.Fprintf(out, "\x1b[2mNode:\x1b[0m %s (%s)  \x1b[2mRunner:\x1b[0m %s\n", nodeTitle, nodeID, runner)
	} else {
		fmt.Fprintf(out, "\x1b[2mNode:\x1b[0m %s (%s)\n", nodeTitle, nodeID)
	}
	if follow {
		fmt.Fprintf(out, "\x1b[2mMode: live follow (Ctrl+C 退出实时流)\x1b[0m\n")
	}
	fmt.Fprintln(out)
	flushWriter(out)

	att, hasAtt := selectDAGAttemptRecord(snap.Attempts, nodeID, attemptNum)
	if browse {
		if !hasAtt || strings.TrimSpace(att.ThreadID) == "" {
			return &ExitError{Code: ExitCodeError, Err: fmt.Errorf("node %q has no conversation thread history to browse", nodeID)}
		}
		hio := defaultHistoryIO()
		if ioCfg.Stdin != nil {
			hio.Stdin = ioCfg.Stdin
			if f, ok := ioCfg.Stdin.(*os.File); ok {
				hio.InFile = f
			} else {
				hio.InFile = nil
			}
		}
		if ioCfg.Stdout != nil {
			hio.Stdout = ioCfg.Stdout
			if f, ok := ioCfg.Stdout.(*os.File); ok {
				hio.OutFile = f
			} else {
				hio.OutFile = nil
			}
		}
		if ioCfg.Stderr != nil {
			hio.Stderr = ioCfg.Stderr
		}
		hio.EnsureFn = func(ctx context.Context, c ipc.Client) error { return ioCfg.ensure(ctx, c) }
		if err := runHistory(ctx, client, hio, []string{att.ThreadID}); err != nil {
			return &ExitError{Code: ExitCodeError, Err: err}
		}
		return nil
	}
	if !hasAtt {
		if !follow || tern.DAGRunExecState(snap.Run.State).IsTerminal() {
			fmt.Fprintln(out, "\x1b[2m(该节点尚未开始执行)\x1b[0m")
			flushWriter(out)
			return nil
		}
		fmt.Fprintln(out, "\x1b[2m等待节点开始执行...\x1b[0m")
		flushWriter(out)
		for !hasAtt {
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(400 * time.Millisecond):
			}
			if err := client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err != nil {
				return &ExitError{Code: ExitCodeError, Err: err}
			}
			att, hasAtt = selectDAGAttemptRecord(snap.Attempts, nodeID, attemptNum)
			if !hasAtt && tern.DAGRunExecState(snap.Run.State).IsTerminal() {
				fmt.Fprintf(out, "\x1b[2m(DAG 已结束: %s，节点未执行)\x1b[0m\n", snap.Run.State)
				flushWriter(out)
				return nil
			}
		}
	}

	fmt.Fprintf(out, "\x1b[2mAttempt #%d · state=%s\x1b[0m\n", att.Attempt, att.State)
	if strings.TrimSpace(att.ThreadID) != "" {
		fmt.Fprintf(out, "\x1b[2mThread:\x1b[0m %s\n", att.ThreadID)
	}
	fmt.Fprintln(out)
	flushWriter(out)

	state := &flowLogStreamState{
		out:            out,
		defaultTitle:   firstNonEmpty(runner, "agent"),
		seenText:       make(map[string]string, 16),
		seenToolStatus: make(map[string]string, 16),
		seenStatic:     make(map[string]bool, 16),
	}
	var (
		lastEventSeq int64
		fileOffset   int64
		announcedTh  = strings.TrimSpace(att.ThreadID) != ""
	)

	for {
		if strings.TrimSpace(att.ThreadID) != "" {
			if !announcedTh {
				state.ensureLineBreak()
				fmt.Fprintf(out, "\x1b[2mThread:\x1b[0m %s\n\n", att.ThreadID)
				flushWriter(out)
				announcedTh = true
			}
			var ts domain.Snapshot
			if err := client.Call(ctx, "snapshot", "", app.ThreadParams{
				ThreadID:   att.ThreadID,
				Limit:      300,
				SkipExtras: true,
			}, &ts); err != nil {
				return &ExitError{Code: ExitCodeError, Err: err}
			}
			if lastEventSeq == 0 && ts.CutoffSeq > 0 {
				lastEventSeq = ts.CutoffSeq
			}
			state.renderTimeline(ts.Timeline)
			flushWriter(out)

			if !follow {
				break
			}
			if err := client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err == nil {
				if nextAtt, ok := selectDAGAttemptRecord(snap.Attempts, nodeID, att.Attempt); ok {
					att = nextAtt
				}
			}
			if isDAGAttemptTerminal(att.State) && !hasActiveRunForThread(ts.Runs, att.ThreadID) {
				// Final snapshot pass to flush any trailing chunks persisted right at completion.
				var finalTS domain.Snapshot
				if err := client.Call(ctx, "snapshot", "", app.ThreadParams{
					ThreadID:   att.ThreadID,
					Limit:      300,
					SkipExtras: true,
				}, &finalTS); err == nil {
					state.renderTimeline(finalTS.Timeline)
				}
				break
			}

			var evs []domain.Event
			if err := client.Call(ctx, "events", "", app.EventsParams{
				After:      lastEventSeq,
				WaitMillis: 450,
			}, &evs); err != nil {
				if ctx.Err() != nil {
					return nil
				}
				select {
				case <-ctx.Done():
					return nil
				case <-time.After(400 * time.Millisecond):
				}
			} else {
				for _, ev := range evs {
					if ev.Seq > lastEventSeq {
						lastEventSeq = ev.Seq
					}
				}
			}
			continue
		}

		// Non-thread node (e.g. shell / human) or agent node awaiting thread binding: tail output.md.
		outPath := resolveDAGAttemptOutputPath(snap.Run.RunDir, att)
		if outPath != "" {
			if data, err := os.ReadFile(outPath); err == nil && int64(len(data)) > fileOffset {
				_, _ = out.Write(data[fileOffset:])
				fileOffset = int64(len(data))
				flushWriter(out)
			}
		}
		if !follow {
			if fileOffset == 0 && strings.TrimSpace(att.Summary) != "" {
				fmt.Fprintln(out, att.Summary)
				flushWriter(out)
			}
			break
		}
		if isDAGAttemptTerminal(att.State) {
			break
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(350 * time.Millisecond):
		}
		if err := client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err == nil {
			if nextAtt, ok := selectDAGAttemptRecord(snap.Attempts, nodeID, att.Attempt); ok {
				att = nextAtt
			}
		}
	}

	state.ensureLineBreak()
	ports := parseJSONStringSlice(att.SelectedPortsJSON)
	portText := ""
	if len(ports) > 0 {
		portText = "  ports=[" + strings.Join(ports, ",") + "]"
	}
	durText := ""
	if att.DurationMs > 0 {
		durText = fmt.Sprintf("  %.1fs", float64(att.DurationMs)/1000.0)
	}
	statusColor := "32"
	if att.State == string(tern.NodeFailed) || att.State == string(tern.NodeInterrupted) {
		statusColor = "31"
	} else if att.State == string(tern.NodeWaitingHuman) || att.State == string(tern.NodeRunning) {
		statusColor = "33"
	}
	fmt.Fprintf(out, "\n\x1b[1;%sm━━━ 节点状态: %s%s%s ━━━\x1b[0m\n", statusColor, att.State, portText, durText)
	if strings.TrimSpace(att.Summary) != "" {
		fmt.Fprintf(out, "\x1b[2mSummary:\x1b[0m %s\n", oneLineSummary(att.Summary))
	}
	if strings.TrimSpace(att.Error) != "" {
		fmt.Fprintf(out, "\x1b[31mError:\x1b[0m %s\n", strings.TrimSpace(att.Error))
	}
	flushWriter(out)
	return nil
}

type flowLogStreamState struct {
	out            io.Writer
	defaultTitle   string
	activeStreamID string
	needNewline    bool
	seenText       map[string]string
	seenToolStatus map[string]string
	seenStatic     map[string]bool
}

func (st *flowLogStreamState) ensureLineBreak() {
	if st.needNewline {
		fmt.Fprintln(st.out)
		st.needNewline = false
	}
	st.activeStreamID = ""
}

func (st *flowLogStreamState) renderTimeline(entries []domain.Entry) {
	for _, e := range entries {
		switch e.Kind {
		case "user":
			if st.seenStatic[e.ID] {
				continue
			}
			st.seenStatic[e.ID] = true
			preview := oneLineSummary(e.Text)
			if len([]rune(preview)) > 140 {
				preview = string([]rune(preview)[:140]) + "…"
			}
			if preview != "" {
				st.ensureLineBreak()
				fmt.Fprintf(st.out, "\x1b[2m[prompt] %s\x1b[0m\n\n", preview)
			}

		case "reasoning":
			prev := st.seenText[e.ID]
			if e.Text == prev || e.Text == "" {
				continue
			}
			delta := computeLogDelta(prev, e.Text)
			st.seenText[e.ID] = e.Text
			if delta == "" {
				continue
			}
			if st.activeStreamID != e.ID {
				st.ensureLineBreak()
				fmt.Fprintf(st.out, "\x1b[2;35m[thinking]\x1b[0m ")
				st.activeStreamID = e.ID
			}
			fmt.Fprintf(st.out, "\x1b[2m%s\x1b[0m", delta)
			st.needNewline = !strings.HasSuffix(delta, "\n")

		case "assistant":
			prev := st.seenText[e.ID]
			if e.Text == prev || e.Text == "" {
				continue
			}
			delta := computeLogDelta(prev, e.Text)
			st.seenText[e.ID] = e.Text
			if delta == "" {
				continue
			}
			if st.activeStreamID != e.ID {
				st.ensureLineBreak()
				label := firstNonEmpty(e.Title, st.defaultTitle, "assistant")
				fmt.Fprintf(st.out, "\x1b[1;32m[%s]\x1b[0m\n", label)
				st.activeStreamID = e.ID
			}
			fmt.Fprint(st.out, delta)
			st.needNewline = !strings.HasSuffix(delta, "\n")

		case "tool", "command", "mcp", "file_change":
			sig := e.Status + "|" + strconv.Itoa(len(e.Text)) + "|" + strconv.Itoa(len(e.OutputHead))
			if st.seenToolStatus[e.ID] == sig {
				continue
			}
			prevSig := st.seenToolStatus[e.ID]
			st.seenToolStatus[e.ID] = sig
			st.ensureLineBreak()
			title := firstNonEmpty(e.Title, e.Kind)
			status := firstNonEmpty(e.Status, "running")
			if prevSig == "" || !strings.HasPrefix(prevSig, e.Status+"|") {
				fmt.Fprintf(st.out, "\x1b[33m▸ %s\x1b[0m \x1b[1m%s\x1b[0m \x1b[2m(%s)\x1b[0m\n", e.Kind, title, status)
			}
			lowSt := strings.ToLower(strings.TrimSpace(e.Status))
			if lowSt == "done" || lowSt == "completed" || lowSt == "failed" || lowSt == "error" || lowSt == "rejected" {
				snippet := strings.TrimSpace(firstNonEmpty(e.OutputTail, e.OutputHead, e.Text))
				if snippet != "" && !st.seenStatic[e.ID+"/out"] {
					st.seenStatic[e.ID+"/out"] = true
					rs := []rune(snippet)
					if len(rs) > 360 {
						snippet = string(rs[:360]) + "…"
					}
					for _, ln := range strings.Split(strings.ReplaceAll(snippet, "\r\n", "\n"), "\n") {
						fmt.Fprintf(st.out, "\x1b[2m  %s\x1b[0m\n", ln)
					}
				}
			}

		case "error", "warning", "result":
			if st.seenStatic[e.ID] || strings.TrimSpace(e.Text) == "" {
				continue
			}
			st.seenStatic[e.ID] = true
			st.ensureLineBreak()
			col := "36"
			if e.Kind == "error" {
				col = "31"
			} else if e.Kind == "warning" {
				col = "33"
			}
			fmt.Fprintf(st.out, "\x1b[%sm[%s]\x1b[0m %s\n", col, e.Kind, strings.TrimSpace(e.Text))

		case "usage":
			if st.seenStatic[e.ID] {
				continue
			}
			st.seenStatic[e.ID] = true
			if m, ok := domain.ParseUsage(e.Text); ok && m.TotalTokens > 0 {
				st.ensureLineBreak()
				fmt.Fprintf(st.out, "\x1b[2m[usage] output=%d total=%d tok\x1b[0m\n", m.OutputTokens, m.TotalTokens)
			}
		}
	}
}

func computeLogDelta(prev, cur string) string {
	if prev == "" {
		return cur
	}
	if strings.HasPrefix(cur, prev) {
		return cur[len(prev):]
	}
	return "\n" + cur
}

func pickDefaultDAGLogNode(snap app.DAGRunSnapshotResult) string {
	for _, n := range snap.Nodes {
		if n.State == string(tern.NodeRunning) {
			return n.NodeID
		}
	}
	for _, n := range snap.Nodes {
		if n.State == string(tern.NodeWaitingHuman) {
			return n.NodeID
		}
	}
	if len(snap.Attempts) > 0 {
		best := snap.Attempts[len(snap.Attempts)-1]
		for _, a := range snap.Attempts {
			if a.StartedAt >= best.StartedAt {
				best = a
			}
		}
		if strings.TrimSpace(best.NodeID) != "" {
			return best.NodeID
		}
	}
	if len(snap.Nodes) > 0 {
		return snap.Nodes[0].NodeID
	}
	return ""
}

func resolveDAGLogNodeMeta(snap app.DAGRunSnapshotResult, nodeID string) (title, runner string) {
	title = nodeID
	if strings.TrimSpace(snap.Run.SnapshotJSON) == "" {
		return title, ""
	}
	var rw tern.ResolvedWorkflow
	if err := json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw); err != nil {
		return title, ""
	}
	for _, n := range rw.Nodes {
		if n.ID == nodeID {
			if strings.TrimSpace(n.Title) != "" {
				title = n.Title
			}
			runner = strings.ToLower(strings.TrimSpace(n.Runner))
			break
		}
	}
	return title, runner
}

func selectDAGAttemptRecord(attempts []store.DAGNodeAttemptRecord, nodeID string, wantAttempt int) (store.DAGNodeAttemptRecord, bool) {
	var (
		best  store.DAGNodeAttemptRecord
		found bool
	)
	for _, a := range attempts {
		if a.NodeID != nodeID {
			continue
		}
		if wantAttempt > 0 {
			if a.Attempt == wantAttempt {
				return a, true
			}
			continue
		}
		if !found || a.Attempt >= best.Attempt {
			best = a
			found = true
		}
	}
	return best, found
}

func isDAGAttemptTerminal(state string) bool {
	switch tern.NodeExecState(strings.TrimSpace(state)) {
	case tern.NodeDone, tern.NodeFailed, tern.NodeSkipped, tern.NodeInterrupted:
		return true
	default:
		return false
	}
}

func hasActiveRunForThread(runs []domain.Run, threadID string) bool {
	for _, r := range runs {
		if r.ThreadID != threadID {
			continue
		}
		switch r.State {
		case domain.Queued, domain.Dispatching, domain.Running, domain.Cancelling:
			return true
		}
	}
	return false
}

func resolveDAGAttemptOutputPath(runDir string, att store.DAGNodeAttemptRecord) string {
	runDir = strings.TrimSpace(runDir)
	if runDir == "" {
		return ""
	}
	if rel := strings.TrimSpace(att.OutputRel); rel != "" {
		return filepath.Join(runDir, filepath.FromSlash(rel))
	}
	if strings.TrimSpace(att.NodeID) != "" && att.Attempt > 0 {
		return filepath.Join(runDir, "nodes", att.NodeID, fmt.Sprintf("attempt-%d", att.Attempt), "output.md")
	}
	return ""
}

func parseJSONStringSlice(raw string) []string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	var out []string
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		return nil
	}
	return out
}
