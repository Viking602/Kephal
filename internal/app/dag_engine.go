package app

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	"kephal/internal/store"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

const (
	dagNodeSummaryMaxRunes = 1000
	dagHumanExpireDuration = 7 * 24 * time.Hour
)

// dagUpstreamContext carries a direct upstream node's bounded summary and file paths.
type dagUpstreamContext struct {
	NodeID    string   `json:"node_id"`
	Title     string   `json:"title"`
	Ports     []string `json:"ports,omitempty"`
	Summary   string   `json:"summary,omitempty"`
	OutputRel string   `json:"output_rel,omitempty"`
	Artifacts []string `json:"artifacts,omitempty"`
}

// nodeAttemptSpec describes one concrete node attempt executed by a nodeRunner.
type nodeAttemptSpec struct {
	DAGRunID     string
	Workflow     tern.ResolvedWorkflow
	Node         tern.ResolvedNode
	Attempt      int
	Iteration    int
	Retry        bool
	Goal         string
	Cwd          string
	ProjectID    string
	Props        map[string]string
	RunDir       string
	AttemptDir   string
	ArtifactsDir string
	OutputRel            string
	Depth                int
	Upstreams            []dagUpstreamContext
	RecordObservedWrites func([]string)
}

// dagNodeRetryableError marks a node execution error as eligible for a single
// same-iteration retry (crash recovery, sandbox violation, missing port followup).
type dagNodeRetryableError struct {
	Err error
}

func (e dagNodeRetryableError) Error() string {
	if e.Err == nil {
		return "retryable node error"
	}
	return e.Err.Error()
}

func (e dagNodeRetryableError) Unwrap() error { return e.Err }

func isRetryableNodeError(err error) bool {
	var re dagNodeRetryableError
	return errors.As(err, &re)
}

// dagNodeAuthError marks an agent node that stopped because its runtime lost
// its login (expired OAuth, signed out, account verification). Instead of
// failing, the run is parked as interrupted, like after a daemon restart, so
// `kephal flow resume --retry-interrupted` re-runs the node after a re-login.
type dagNodeAuthError struct {
	Err error
}

func (e dagNodeAuthError) Error() string { return e.Err.Error() }

func (e dagNodeAuthError) Unwrap() error { return e.Err }

func isAuthNodeError(err error) bool {
	var ae dagNodeAuthError
	return errors.As(err, &ae)
}

// nodeRunner executes a single node attempt and returns selected output ports,
// a concise summary, optional artifact paths, or an error.
type nodeRunner interface {
	Run(ctx context.Context, attempt nodeAttemptSpec) (ports []string, summary string, artifacts []string, err error)
}

type nodeRunnerFunc func(ctx context.Context, attempt nodeAttemptSpec) ([]string, string, []string, error)

func (f nodeRunnerFunc) Run(ctx context.Context, attempt nodeAttemptSpec) ([]string, string, []string, error) {
	return f(ctx, attempt)
}

// dagHumanNotifier delivers out-of-band notifications when a workflow blocks on a human gate.
type dagHumanNotifier interface {
	NotifyHumanGate(ctx context.Context, info dagHumanGateNotice) error
}

type dagHumanGateNotice struct {
	DAGRunID       string
	WorkflowID     string
	WorkflowName   string
	NodeID         string
	NodeTitle      string
	AvailablePorts []string
	DefaultPort    string
	Summary        string
	Artifacts      []string
}

type dagRunStartSpec struct {
	Kind             string
	Workflow         tern.ResolvedWorkflow
	ProjectID        string
	Cwd              string
	Goal             string
	Props            map[string]string
	CallerKind       string
	CallerPaneID     string
	Caller           *DAGAgentMeta
	HumanTimeoutSec  int
	Depth            int
	RequireIsolation bool
}

type dagAttemptResultFile struct {
	DAGRunID   string   `json:"dag_run_id"`
	NodeID     string   `json:"node_id"`
	Attempt    int      `json:"attempt"`
	Iteration  int      `json:"iteration"`
	State      string   `json:"state"`
	Ports      []string `json:"ports,omitempty"`
	Summary    string   `json:"summary,omitempty"`
	Artifacts  []string `json:"artifacts,omitempty"`
	OutputRel  string   `json:"output_rel,omitempty"`
	Error      string   `json:"error,omitempty"`
	DurationMs int64    `json:"duration_ms"`
}

type dagRunBlackboardFile struct {
	RunID         string                `json:"run_id"`
	Kind          string                `json:"kind"`
	WorkflowID    string                `json:"workflow_id"`
	WorkflowName  string                `json:"workflow_name"`
	Goal          string                `json:"goal,omitempty"`
	Props         map[string]string     `json:"props,omitempty"`
	Cwd           string                `json:"cwd,omitempty"`
	State         string                `json:"state"`
	TerminalPorts []string              `json:"terminal_ports,omitempty"`
	Summary       string                `json:"summary,omitempty"`
	Error         string                `json:"error,omitempty"`
	Isolation     string                `json:"isolation"`
	Warnings      []string              `json:"warnings,omitempty"`
	CreatedAt     int64                 `json:"created_at"`
	UpdatedAt     int64                 `json:"updated_at"`
	EndedAt       *int64                `json:"ended_at,omitempty"`
	DurationMs    int64                 `json:"duration_ms,omitempty"`
	Snapshot      tern.ResolvedWorkflow `json:"snapshot"`
}

type dagEngine struct {
	app    *App
	ctx    context.Context
	cancel context.CancelFunc

	mu             sync.Mutex
	controllers    map[string]*dagRunController
	overrideRunner nodeRunner
	judgeDecider   dagJudgeDecider
	notifier       dagHumanNotifier
	nowFn          func() time.Time
	wg             sync.WaitGroup

	activeRunsMu sync.Mutex
	activeRuns   map[string]*dagAgentRunBinding
}

func newDAGEngine(parent context.Context, a *App) *dagEngine {
	ctx, cancel := context.WithCancel(parent)
	return &dagEngine{
		app:         a,
		ctx:         ctx,
		cancel:      cancel,
		controllers: make(map[string]*dagRunController),
		activeRuns:  make(map[string]*dagAgentRunBinding),
		nowFn: time.Now,
		notifier: osDAGHumanNotifier{
			shouldNotify: func() bool {
				return a == nil || a.runtimeSettings().Notifications.AllowsWaitingInput()
			},
		},
	}
}

type osDAGHumanNotifier struct {
	shouldNotify func() bool
}

func (n osDAGHumanNotifier) NotifyHumanGate(ctx context.Context, info dagHumanGateNotice) error {
	if n.shouldNotify != nil && !n.shouldNotify() {
		return nil
	}
	wfName := strings.TrimSpace(info.WorkflowName)
	if wfName == "" {
		wfName = info.WorkflowID
	}
	nodeTitle := strings.TrimSpace(info.NodeTitle)
	if nodeTitle == "" {
		nodeTitle = info.NodeID
	}
	title := fmt.Sprintf("[Kephal 审批门禁] %s · %s", wfName, nodeTitle)

	summaryLine := strings.TrimSpace(strings.ReplaceAll(info.Summary, "\r\n", "\n"))
	if idx := strings.IndexByte(summaryLine, '\n'); idx >= 0 {
		summaryLine = strings.TrimSpace(summaryLine[:idx])
	}
	port := strings.TrimSpace(info.DefaultPort)
	if port == "" && len(info.AvailablePorts) > 0 {
		port = info.AvailablePorts[0]
	}
	if port == "" {
		port = "<port>"
	}
	resolveHint := fmt.Sprintf("kephal flow resolve %s --port %s", info.DAGRunID, port)
	body := resolveHint
	if summaryLine != "" {
		body = summaryLine + "\n" + resolveHint
	}
	return platform.SendDesktopNotification(ctx, platform.NotifySpec{
		AppName: "Kephal",
		Title:   title,
		Body:    body,
		Urgency: "critical",
	})
}

func (e *dagEngine) now() time.Time {
	e.mu.Lock()
	fn := e.nowFn
	e.mu.Unlock()
	if fn != nil {
		return fn()
	}
	return time.Now()
}

func (e *dagEngine) setTestRunner(r nodeRunner) {
	e.mu.Lock()
	e.overrideRunner = r
	e.mu.Unlock()
}

func (e *dagEngine) setJudgeDecider(d dagJudgeDecider) {
	e.mu.Lock()
	e.judgeDecider = d
	e.mu.Unlock()
}

func (e *dagEngine) getJudgeDecider() dagJudgeDecider {
	e.mu.Lock()
	d := e.judgeDecider
	e.mu.Unlock()
	if d != nil {
		return d
	}
	if e.app != nil && e.app.judge != nil {
		return e.app.judge
	}
	return nil
}

func (e *dagEngine) setClock(fn func() time.Time) {
	e.mu.Lock()
	e.nowFn = fn
	e.mu.Unlock()
}

func (e *dagEngine) setNotifier(n dagHumanNotifier) {
	e.mu.Lock()
	e.notifier = n
	e.mu.Unlock()
}

func (e *dagEngine) getNotifier() dagHumanNotifier {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.notifier
}

// Shutdown stops all active DAG scheduler goroutines cleanly without marking
// in-flight runs as failed so crash recovery can inspect them on next startup.
func (e *dagEngine) Shutdown() {
	if e == nil {
		return
	}
	e.cancel()
	e.wg.Wait()
}

func (e *dagEngine) runnerFor(node tern.ResolvedNode) nodeRunner {
	e.mu.Lock()
	override := e.overrideRunner
	e.mu.Unlock()
	if override != nil {
		return override
	}
	switch node.RunnerKind {
	case "exec":
		return &dagShellRunner{engine: e}
	case "agent":
		return &dagAgentRunner{engine: e}
	case "jev":
		return &dagJudgeRunner{engine: e}
	default:
		return nodeRunnerFunc(func(_ context.Context, attempt nodeAttemptSpec) ([]string, string, []string, error) {
			return nil, "", nil, fmt.Errorf("runner %q (%s) is not yet configured", attempt.Node.Runner, attempt.Node.RunnerKind)
		})
	}
}

func newDAGRunID() string {
	var b [4]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("dag-%x", time.Now().UnixNano()&0xffffffff)
	}
	return "dag-" + hex.EncodeToString(b[:])
}

func truncateDAGSummary(s string, maxRunes int) string {
	s = strings.TrimSpace(s)
	if maxRunes <= 0 || utf8.RuneCountInString(s) <= maxRunes {
		return s
	}
	runes := []rune(s)
	return strings.TrimSpace(string(runes[:maxRunes]))
}

// prepareDAGRunDir allocates the blackboard run directory according to Design 3.4:
// `<cwd>/.kephal/runs/<runID>` (ensuring `.kephal/.gitignore` includes `runs/`),
// falling back to `<dataDir>/dag-runs/<runID>` when cwd is empty or read-only.
func prepareDAGRunDir(dataDir, cwd, runID string) (string, error) {
	tryInit := func(base string, ensureGitignore bool) (string, error) {
		runDir := filepath.Join(base, runID)
		if err := os.MkdirAll(filepath.Join(runDir, "artifacts"), 0o700); err != nil {
			return "", err
		}
		if err := os.MkdirAll(filepath.Join(runDir, "nodes"), 0o700); err != nil {
			return "", err
		}
		if ensureGitignore {
			if err := ensureKephalRunsGitignore(filepath.Dir(base)); err != nil {
				return "", err
			}
		}
		return runDir, nil
	}

	if strings.TrimSpace(cwd) != "" {
		if absCwd, err := filepath.Abs(cwd); err == nil {
			if fi, serr := os.Stat(absCwd); serr == nil && fi.IsDir() {
				if dir, derr := tryInit(filepath.Join(absCwd, ".kephal", "runs"), true); derr == nil {
					return dir, nil
				}
			}
		}
	}
	if strings.TrimSpace(dataDir) == "" {
		return "", errors.New("cannot allocate DAG run directory without cwd or dataDir")
	}
	return tryInit(filepath.Join(dataDir, "dag-runs"), false)
}

func ensureKephalRunsGitignore(kephalDir string) error {
	giPath := filepath.Join(kephalDir, ".gitignore")
	raw, err := os.ReadFile(giPath)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	lines := strings.Split(strings.ReplaceAll(string(raw), "\r\n", "\n"), "\n")
	for _, line := range lines {
		t := strings.TrimSpace(line)
		if t == "runs/" || t == "runs" || t == "/runs/" {
			return nil
		}
	}
	var b strings.Builder
	b.Write(raw)
	if len(raw) > 0 && raw[len(raw)-1] != '\n' {
		b.WriteByte('\n')
	}
	b.WriteString("runs/\n")
	return os.WriteFile(giPath, []byte(b.String()), 0o600)
}

// StartRun persists a new DAG run and launches its scheduler goroutine.
func (e *dagEngine) StartRun(ctx context.Context, spec dagRunStartSpec) (store.DAGRunSnapshot, error) {
	if e == nil || e.app == nil || e.app.db == nil {
		return store.DAGRunSnapshot{}, domain.ErrInvalid
	}
	if err := checkDAGNestingDepth(spec.Depth); err != nil {
		return store.DAGRunSnapshot{}, err
	}
	if errs := tern.ValidateWorkflow(spec.Workflow); len(errs) > 0 {
		msgs := make([]string, len(errs))
		for i, ve := range errs {
			msgs[i] = ve.Message
		}
		return store.DAGRunSnapshot{}, fmt.Errorf("%w: workflow validation failed: %s", domain.ErrInvalid, strings.Join(msgs, "; "))
	}
	if spec.RequireIsolation && spec.Workflow.HasDegradedIsolation() {
		if state, warns := e.app.dagIsolation(spec.Workflow, spec.Cwd); state == "degraded" {
			return store.DAGRunSnapshot{}, fmt.Errorf("%w: sandbox_unsupported: workflow requires container or deny mount isolation unavailable with the selected sandbox backend (%s)", domain.ErrInvalid, strings.Join(warns, "; "))
		}
	}

	runID := newDAGRunID()
	runDir, err := prepareDAGRunDir(e.app.dataDir, spec.Cwd, runID)
	if err != nil {
		return store.DAGRunSnapshot{}, err
	}

	snapRaw, err := json.Marshal(spec.Workflow)
	if err != nil {
		return store.DAGRunSnapshot{}, err
	}
	props := maps.Clone(spec.Props)
	if props == nil {
		props = map[string]string{}
	}
	propsRaw, err := json.Marshal(props)
	if err != nil {
		return store.DAGRunSnapshot{}, err
	}

	kind := strings.TrimSpace(spec.Kind)
	if kind == "" {
		kind = "flow"
	}
	callerKind := strings.TrimSpace(spec.CallerKind)
	if callerKind == "" {
		callerKind = "cli"
	}
	humanTimeout := spec.HumanTimeoutSec
	if humanTimeout == 0 {
		if spec.Workflow.Workflow.HumanTimeoutSec > 0 {
			humanTimeout = spec.Workflow.Workflow.HumanTimeoutSec
		} else {
			humanTimeout = 300
		}
	}

	now := e.now().Unix()
	runRec := store.DAGRunRecord{
		ID:                runID,
		Kind:              kind,
		WorkflowID:        spec.Workflow.Workflow.ID,
		WorkflowName:      spec.Workflow.Workflow.Name,
		ProjectID:         spec.ProjectID,
		Cwd:               spec.Cwd,
		Goal:              spec.Goal,
		PropsJSON:         string(propsRaw),
		SnapshotJSON:      string(snapRaw),
		State:             string(tern.RunRunning),
		TerminalPortsJSON: "[]",
		RunDir:            runDir,
		CallerKind:        callerKind,
		CallerPaneID:      spec.CallerPaneID,
		HumanTimeoutSec:   humanTimeout,
		CreatedAt:         now,
		UpdatedAt:         now,
	}

	initialNodes := dagInitialNodeStates(runID, spec.Workflow, now)
	if err := e.app.db.CreateDAGRun(ctx, runRec, initialNodes); err != nil {
		return store.DAGRunSnapshot{}, err
	}

	ctrl := e.newController(runRec, spec.Workflow, props, spec.Depth)
	e.writeRunJSON(runRec)
	writeDAGCallerFile(runDir, spec.Caller)

	e.mu.Lock()
	e.controllers[runID] = ctrl
	e.mu.Unlock()

	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		defer func() {
			e.mu.Lock()
			if e.controllers[runID] == ctrl {
				delete(e.controllers, runID)
			}
			e.mu.Unlock()
		}()
		ctrl.run(true)
	}()

	return e.app.db.GetDAGRun(ctx, runID)
}

// ResolveHuman delivers a human decision to a running/waiting controller.
func (e *dagEngine) ResolveHuman(ctx context.Context, dagRunID, nodeID, port, note string) (store.DAGRunSnapshot, error) {
	snap, err := e.app.db.GetDAGRun(ctx, dagRunID)
	if err != nil {
		return store.DAGRunSnapshot{}, err
	}
	var wf tern.ResolvedWorkflow
	if err := json.Unmarshal([]byte(snap.Run.SnapshotJSON), &wf); err != nil {
		return store.DAGRunSnapshot{}, err
	}

	// If nodeID is omitted, find the unique waiting_human node.
	targetNodeID := strings.TrimSpace(nodeID)
	if targetNodeID == "" {
		var waiting []string
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeWaitingHuman) {
				waiting = append(waiting, ns.NodeID)
			}
		}
		if len(waiting) == 0 {
			return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s has no node waiting for human approval", domain.ErrConflict, dagRunID)
		}
		if len(waiting) > 1 {
			return store.DAGRunSnapshot{}, fmt.Errorf("%w: multiple nodes waiting for human approval (%s); specify node_id", domain.ErrInvalid, strings.Join(waiting, ", "))
		}
		targetNodeID = waiting[0]
	}

	rn, ok := wf.NodeByID(targetNodeID)
	if !ok {
		return store.DAGRunSnapshot{}, fmt.Errorf("%w: unknown node %q", domain.ErrNotFound, targetNodeID)
	}
	port = strings.TrimSpace(port)
	if !slices.Contains(rn.Outputs, port) {
		return store.DAGRunSnapshot{}, fmt.Errorf("%w: port %q is not valid for node %q (valid: %v)", domain.ErrInvalid, port, targetNodeID, rn.Outputs)
	}

	e.mu.Lock()
	ctrl := e.controllers[dagRunID]
	e.mu.Unlock()
	if ctrl == nil {
		return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s scheduler is not active", domain.ErrConflict, dagRunID)
	}

	reply := make(chan error, 1)
	select {
	case ctrl.evCh <- dagControllerEvent{
		kind:   "human_resolved",
		nodeID: targetNodeID,
		port:   port,
		note:   note,
		reply:  reply,
	}:
	case <-ctx.Done():
		return store.DAGRunSnapshot{}, ctx.Err()
	case <-ctrl.done:
		return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s already stopped", domain.ErrConflict, dagRunID)
	}
	select {
	case rerr := <-reply:
		if rerr != nil {
			return store.DAGRunSnapshot{}, rerr
		}
	case <-ctx.Done():
		return store.DAGRunSnapshot{}, ctx.Err()
	}
	return e.app.db.GetDAGRun(ctx, dagRunID)
}

// CancelRun requests cancellation of an active or waiting DAG run.
func (e *dagEngine) CancelRun(ctx context.Context, dagRunID, reason string) (store.DAGRunSnapshot, error) {
	e.mu.Lock()
	ctrl := e.controllers[dagRunID]
	e.mu.Unlock()
	if ctrl != nil {
		reply := make(chan error, 1)
		select {
		case ctrl.evCh <- dagControllerEvent{kind: "cancel", reason: reason, reply: reply}:
		case <-ctx.Done():
			return store.DAGRunSnapshot{}, ctx.Err()
		case <-ctrl.done:
		}
		select {
		case <-reply:
		case <-ctx.Done():
			return store.DAGRunSnapshot{}, ctx.Err()
		case <-ctrl.done:
		}
		return e.app.db.GetDAGRun(ctx, dagRunID)
	}

	// If no live controller (e.g. interrupted run), transition persisted state directly.
	snap, err := e.app.db.GetDAGRun(ctx, dagRunID)
	if err != nil {
		return store.DAGRunSnapshot{}, err
	}
	st := tern.DAGRunExecState(snap.Run.State)
	if st.IsTerminal() {
		return snap, nil
	}
	now := e.now().Unix()
	ended := now
	snap.Run.State = string(tern.RunCancelled)
	snap.Run.Error = formatDAGError("cancelled", reason)
	snap.Run.UpdatedAt = now
	snap.Run.EndedAt = &ended
	if err := e.updateDAGRun(ctx, snap.Run); err != nil {
		return store.DAGRunSnapshot{}, err
	}
	return e.app.db.GetDAGRun(ctx, dagRunID)
}

// DAGResumeOptions selects which nodes ResumeRun may re-launch.
type DAGResumeOptions struct {
	// RetryInterrupted re-launches nodes in 'interrupted' state of an
	// interrupted run as a same-iteration retry.
	RetryInterrupted bool
	// RetryFailed re-opens a terminal 'failed' run and re-launches only its
	// failed nodes (plus nodes orphaned in running/ready when the run failed)
	// as a same-iteration retry. Completed nodes keep their recorded ports,
	// summaries and artifacts and are not re-executed.
	RetryFailed bool
	// Caller, when set, re-attaches the run to the session that resumed it
	// (a different terminal pane or thread), so it follows that session.
	Caller *DAGResumeCaller
}

// DAGResumeCaller is the resuming session: the pane persisted in dag_runs and
// the caller metadata rewritten to the run's caller.json.
type DAGResumeCaller struct {
	PaneID string
	Meta   *DAGAgentMeta
}

// reattachCaller persists a resume's caller on the run and reports whether it
// changed anything. It is best effort: a failure keeps the old caller and never
// fails the resume itself.
func (e *dagEngine) reattachCaller(ctx context.Context, run store.DAGRunRecord, caller *DAGResumeCaller) bool {
	if caller == nil {
		return false
	}
	if strings.TrimSpace(run.CallerPaneID) != strings.TrimSpace(caller.PaneID) {
		if err := e.app.db.SetDAGRunCallerPane(ctx, run.ID, caller.PaneID); err != nil {
			return false
		}
	}
	writeDAGCallerFile(run.RunDir, caller.Meta)
	return true
}

// writeDAGCallerFile records who started (or last resumed) a run in its run dir.
func writeDAGCallerFile(runDir string, meta *DAGAgentMeta) {
	if meta == nil || strings.TrimSpace(runDir) == "" {
		return
	}
	if raw, err := json.MarshalIndent(meta, "", "  "); err == nil {
		_ = os.WriteFile(filepath.Join(runDir, "caller.json"), append(raw, '\n'), 0o600)
	}
}

// ResumeRun resumes an interrupted or waiting_human DAG run, or, with
// opts.RetryFailed, a failed run. Resuming any other terminal run, or a failed
// run without RetryFailed, returns domain.ErrConflict instead of silently
// reporting success.
func (e *dagEngine) ResumeRun(ctx context.Context, dagRunID string, opts DAGResumeOptions) (store.DAGRunSnapshot, error) {
	snap, err := e.app.db.GetDAGRun(ctx, dagRunID)
	if err != nil {
		return store.DAGRunSnapshot{}, err
	}
	st := tern.DAGRunExecState(snap.Run.State)
	retryFailed := false
	if st.IsTerminal() {
		if st != tern.RunFailed {
			return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s is %s and cannot be resumed; start a new run instead", domain.ErrConflict, dagRunID, st)
		}
		if !opts.RetryFailed {
			return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s is failed (terminal); pass retry_failed=true (`kephal flow resume %s --retry-failed`) to re-run only its failed nodes", domain.ErrConflict, dagRunID, dagRunID)
		}
		retryFailed = true
	}

	e.mu.Lock()
	existing := e.controllers[dagRunID]
	e.mu.Unlock()
	if existing != nil {
		if retryFailed {
			return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s is still shutting down; retry shortly", domain.ErrConflict, dagRunID)
		}
		// Already live: only move it to the resuming session. The live
		// controller keeps mirroring status to the pane it started with.
		if e.reattachCaller(ctx, snap.Run, opts.Caller) {
			if fresh, gerr := e.app.db.GetDAGRun(ctx, dagRunID); gerr == nil {
				return fresh, nil
			}
		}
		return snap, nil
	}

	wf, props, err := dagRunWorkflowAndProps(snap.Run)
	if err != nil {
		return store.DAGRunSnapshot{}, err
	}

	if st == tern.RunInterrupted && !opts.RetryInterrupted {
		return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s is interrupted; pass retry_interrupted=true to resume", domain.ErrConflict, dagRunID)
	}

	now := e.now().Unix()
	var effectsToLaunch []tern.SchedEffect
	if (st == tern.RunInterrupted && opts.RetryInterrupted) || retryFailed {
		retryable := func(state string) bool {
			if retryFailed {
				// A node failure fails the whole run and cancels sibling
				// attempts, leaving them in running/ready with no worker.
				return state == string(tern.NodeFailed) || state == string(tern.NodeRunning) || state == string(tern.NodeReady)
			}
			return state == string(tern.NodeInterrupted)
		}
		var updatedNodes []store.DAGNodeStateRecord
		var newAttempts []store.DAGNodeAttemptRecord
		for _, ns := range snap.Nodes {
			if !retryable(ns.State) {
				continue
			}
			ns.State = string(tern.NodeRunning)
			ns.Attempts++
			if ns.Iterations < 1 {
				ns.Iterations = 1
			}
			ns.UpdatedAt = now
			updatedNodes = append(updatedNodes, ns)
			newAttempts = append(newAttempts, store.DAGNodeAttemptRecord{
				DAGRunID:          dagRunID,
				NodeID:            ns.NodeID,
				Attempt:           ns.Attempts,
				Iteration:         ns.Iterations,
				State:             "running",
				SelectedPortsJSON: "[]",
				ArtifactsJSON:     "[]",
				StartedAt:         now,
			})
			effectsToLaunch = append(effectsToLaunch, tern.SchedEffect{
				Kind:      tern.EffectStartNode,
				NodeID:    ns.NodeID,
				Attempt:   ns.Attempts,
				Iteration: ns.Iterations,
				Retry:     true,
			})
		}
		if retryFailed && len(updatedNodes) == 0 {
			return store.DAGRunSnapshot{}, fmt.Errorf("%w: run %s is failed but has no failed node to retry (run error: %s); start a new run instead", domain.ErrConflict, dagRunID, strings.TrimSpace(snap.Run.Error))
		}
		// Close attempts orphaned when the run failed (cancelled siblings).
		var finishStale []store.DAGAttemptFinish
		if retryFailed {
			for _, att := range snap.Attempts {
				if att.State != "running" {
					continue
				}
				finishStale = append(finishStale, store.DAGAttemptFinish{
					DAGRunID:   dagRunID,
					NodeID:     att.NodeID,
					Attempt:    att.Attempt,
					State:      "interrupted",
					Error:      "cancelled when the run failed",
					EndedAt:    now,
					DurationMs: max(int64(0), (now-att.StartedAt)*1000),
				})
			}
		}
		runRec := snap.Run
		runRec.State = string(tern.RunRunning)
		runRec.Error = ""
		runRec.EndedAt = nil
		runRec.UpdatedAt = now
		if err := e.commitDAGStep(ctx, store.DAGStepMutation{
			DAGRunID:       dagRunID,
			Run:            &runRec,
			NodeStates:     updatedNodes,
			NewAttempts:    newAttempts,
			FinishAttempts: finishStale,
			EventKind:      "DAGRunUpdated",
		}); err != nil {
			return store.DAGRunSnapshot{}, err
		}
		snap, err = e.app.db.GetDAGRun(ctx, dagRunID)
		if err != nil {
			return store.DAGRunSnapshot{}, err
		}
	}
	if e.reattachCaller(ctx, snap.Run, opts.Caller) {
		if fresh, gerr := e.app.db.GetDAGRun(ctx, dagRunID); gerr == nil {
			snap = fresh
		}
	}

	ctrl := e.newController(snap.Run, wf, props, 0)
	e.mu.Lock()
	e.controllers[dagRunID] = ctrl
	e.mu.Unlock()

	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		defer func() {
			e.mu.Lock()
			if e.controllers[dagRunID] == ctrl {
				delete(e.controllers, dagRunID)
			}
			e.mu.Unlock()
		}()
		for _, eff := range effectsToLaunch {
			ctrl.scheduleOrLaunchEffect(eff)
		}
		ctrl.run(false)
	}()

	return snap, nil
}

type dagControllerEvent struct {
	kind       string // "node_done", "node_failed", "human_resolved", "cancel", "expire_human"
	nodeID     string
	attempt    int
	iteration  int
	ports      []string
	port       string
	summary    string
	note       string
	artifacts  []string
	outputRel  string
	durationMs int64
	retryable  bool
	reason     string
	reply      chan error
}

type dagRunController struct {
	engine *dagEngine
	runID  string
	wf     tern.ResolvedWorkflow
	props  map[string]string
	depth  int

	runCtx    context.Context
	runCancel context.CancelFunc
	evCh      chan dagControllerEvent
	done      chan struct{}
	attemptWG sync.WaitGroup

	// Serialization for intersecting rw paths (used in T4.8).
	rwConflicts  map[string][]string
	activeWrites map[string]bool
	pendingQueue []tern.SchedEffect

	overlapMu      sync.Mutex
	activeTrackers map[string]*dagOverlapTracker

	callerPaneID     string
	mirroredChildren map[string]bool
}

func (e *dagEngine) newController(runRec store.DAGRunRecord, wf tern.ResolvedWorkflow, props map[string]string, depth int) *dagRunController {
	runCtx, runCancel := context.WithCancel(e.ctx)
	return &dagRunController{
		engine:           e,
		runID:            runRec.ID,
		wf:               wf,
		props:            props,
		depth:            depth,
		runCtx:           runCtx,
		runCancel:        runCancel,
		evCh:             make(chan dagControllerEvent, 64),
		done:             make(chan struct{}),
		rwConflicts:      tern.ComputeRWConflicts(wf),
		activeWrites:     make(map[string]bool),
		activeTrackers:   make(map[string]*dagOverlapTracker),
		callerPaneID:     strings.TrimSpace(runRec.CallerPaneID),
		mirroredChildren: make(map[string]bool),
	}
}

func (c *dagRunController) run(sendInitialStart bool) {
	defer close(c.done)
	defer func() {
		c.runCancel()
		c.attemptWG.Wait()
	}()

	if sendInitialStart {
		if terminal := c.applyAndDispatch(tern.SchedEvent{Kind: tern.EventStart}, nil, nil); terminal {
			return
		}
	}

	expireTick := time.NewTicker(30 * time.Second)
	defer expireTick.Stop()

	for {
		select {
		case <-c.engine.ctx.Done():
			// Daemon shutdown: stop goroutine cleanly without marking run failed.
			return

		case <-expireTick.C:
			if c.checkHumanExpired() {
				return
			}

		case ev := <-c.evCh:
			switch ev.kind {
			case "node_done":
				delete(c.activeWrites, ev.nodeID)
				portsRaw, _ := json.Marshal(ev.ports)
				artsRaw, _ := json.Marshal(ev.artifacts)
				summary := truncateDAGSummary(ev.summary, dagNodeSummaryMaxRunes)
				fin := []store.DAGAttemptFinish{{
					DAGRunID:          c.runID,
					NodeID:            ev.nodeID,
					Attempt:           ev.attempt,
					State:             "done",
					SelectedPortsJSON: string(portsRaw),
					Summary:           summary,
					OutputRel:         ev.outputRel,
					ArtifactsJSON:     string(artsRaw),
					EndedAt:           c.engine.now().Unix(),
					DurationMs:        ev.durationMs,
				}}
				meta := map[string]dagNodePersistMeta{
					ev.nodeID: {
						LastSummary:   &summary,
						LastOutputRel: &ev.outputRel,
					},
				}
				terminal := c.applyAndDispatch(tern.SchedEvent{
					Kind:   tern.EventNodeFinished,
					NodeID: ev.nodeID,
					Ports:  ev.ports,
				}, fin, meta)
				c.drainPendingWrites()
				if terminal {
					return
				}

			case "node_failed":
				delete(c.activeWrites, ev.nodeID)
				summary := truncateDAGSummary(ev.summary, dagNodeSummaryMaxRunes)
				fin := []store.DAGAttemptFinish{{
					DAGRunID:   c.runID,
					NodeID:     ev.nodeID,
					Attempt:    ev.attempt,
					State:      "failed",
					Summary:    summary,
					OutputRel:  ev.outputRel,
					Error:      ev.reason,
					EndedAt:    c.engine.now().Unix(),
					DurationMs: ev.durationMs,
				}}
				meta := map[string]dagNodePersistMeta{
					ev.nodeID: {
						LastSummary:   &summary,
						LastOutputRel: &ev.outputRel,
					},
				}
				terminal := c.applyAndDispatch(tern.SchedEvent{
					Kind:      tern.EventNodeFailed,
					NodeID:    ev.nodeID,
					Retryable: ev.retryable,
					Reason:    ev.reason,
				}, fin, meta)
				c.drainPendingWrites()
				if terminal {
					return
				}

			case "node_auth_lost":
				// Park the whole run; returning stops every sibling attempt.
				c.interruptForAuth(ev)
				return

			case "human_resolved":
				snap, err := c.engine.app.db.GetDAGRun(c.engine.ctx, c.runID)
				if err != nil {
					if ev.reply != nil {
						ev.reply <- err
					}
					continue
				}
				var curAttempt int
				var startedAt int64
				for _, ns := range snap.Nodes {
					if ns.NodeID == ev.nodeID {
						if ns.State != string(tern.NodeWaitingHuman) {
							if ev.reply != nil {
								ev.reply <- fmt.Errorf("%w: node %q is %s, not waiting_human", domain.ErrConflict, ev.nodeID, ns.State)
							}
							curAttempt = -1
						} else {
							curAttempt = ns.Attempts
						}
						break
					}
				}
				if curAttempt < 0 {
					continue
				}
				for _, att := range snap.Attempts {
					if att.NodeID == ev.nodeID && att.Attempt == curAttempt {
						startedAt = att.StartedAt
						break
					}
				}
				nowUnix := c.engine.now().Unix()
				durMs := max(int64(0), (nowUnix-startedAt)*1000)
				summary := truncateDAGSummary(strings.TrimSpace(ev.note), dagNodeSummaryMaxRunes)
				if summary == "" {
					summary = fmt.Sprintf("Human selected port %q", ev.port)
				}
				outputRel := filepath.ToSlash(filepath.Join("nodes", ev.nodeID, fmt.Sprintf("attempt-%d", curAttempt), "output.md"))
				attemptDir := filepath.Join(snap.Run.RunDir, "nodes", ev.nodeID, fmt.Sprintf("attempt-%d", curAttempt))
				_ = os.MkdirAll(attemptDir, 0o700)
				_ = os.WriteFile(filepath.Join(attemptDir, "output.md"), []byte(summary+"\n"), 0o600)
				_ = writeAttemptResultJSON(attemptDir, dagAttemptResultFile{
					DAGRunID:   c.runID,
					NodeID:     ev.nodeID,
					Attempt:    curAttempt,
					State:      "done",
					Ports:      []string{ev.port},
					Summary:    summary,
					OutputRel:  outputRel,
					DurationMs: durMs,
				})
				portsRaw, _ := json.Marshal([]string{ev.port})
				fin := []store.DAGAttemptFinish{{
					DAGRunID:          c.runID,
					NodeID:            ev.nodeID,
					Attempt:           curAttempt,
					State:             "done",
					SelectedPortsJSON: string(portsRaw),
					Summary:           summary,
					OutputRel:         outputRel,
					EndedAt:           nowUnix,
					DurationMs:        durMs,
				}}
				meta := map[string]dagNodePersistMeta{
					ev.nodeID: {
						LastSummary:   &summary,
						LastOutputRel: &outputRel,
						ClearBlocked:  true,
					},
				}
				terminal := c.applyAndDispatch(tern.SchedEvent{
					Kind:   tern.EventHumanResolved,
					NodeID: ev.nodeID,
					Port:   ev.port,
				}, fin, meta)
				if ev.reply != nil {
					ev.reply <- nil
				}
				if terminal {
					return
				}

			case "cancel", "expire_human":
				c.runCancel()
				reason := ev.reason
				if ev.kind == "expire_human" && reason == "" {
					reason = "human_gate_expired"
				}
				c.applyAndDispatch(tern.SchedEvent{Kind: tern.EventCancel, Reason: reason}, nil, nil)
				if ev.reply != nil {
					ev.reply <- nil
				}
				return
			}
		}
	}
}

// interruptForAuth parks the run as interrupted after ev's node lost its
// runtime login. The node and every sibling that was running or queued become
// interrupted with their attempts closed, which is the state a daemon restart
// leaves, so `kephal flow resume --retry-interrupted` re-runs exactly them.
func (c *dagRunController) interruptForAuth(ev dagControllerEvent) {
	ctx := c.engine.ctx
	snap, err := c.engine.app.db.GetDAGRun(ctx, c.runID)
	if err != nil {
		slog.Error("dag engine load snapshot failed", "run_id", c.runID, "error", err)
		return
	}
	now := c.engine.now().Unix()
	var nodes []store.DAGNodeStateRecord
	for _, ns := range snap.Nodes {
		if ns.NodeID == ev.nodeID || ns.State == string(tern.NodeRunning) || ns.State == string(tern.NodeReady) {
			nodes = append(nodes, ns)
		}
	}
	finish := interruptRunningAttempts(snap, fmt.Sprintf("interrupted: node %q lost its runtime login", ev.nodeID), now)
	for i, fin := range finish {
		if fin.NodeID == ev.nodeID && fin.Attempt == ev.attempt {
			finish[i].Summary = truncateDAGSummary(ev.summary, dagNodeSummaryMaxRunes)
			finish[i].OutputRel, finish[i].Error, finish[i].DurationMs = ev.outputRel, ev.reason, ev.durationMs
		}
	}
	errText := formatDAGError("auth_expired", fmt.Sprintf(
		"node %q lost its runtime login: %s. Log in again (e.g. /login), then run `kephal flow resume %s --retry-interrupted`",
		ev.nodeID, ev.reason, c.runID))
	if err := c.engine.parkDAGRunInterrupted(ctx, snap.Run, errText, nodes, finish, now); err != nil {
		slog.Error("dag engine commit auth interrupt failed", "run_id", c.runID, "error", err)
	}
}

func (c *dagRunController) applyAndDispatch(ev tern.SchedEvent, finishes []store.DAGAttemptFinish, meta map[string]dagNodePersistMeta) bool {
	snap, err := c.engine.app.db.GetDAGRun(c.engine.ctx, c.runID)
	if err != nil {
		slog.Error("dag engine load snapshot failed", "run_id", c.runID, "error", err)
		return true
	}
	curState := dagRunStateFromSnapshot(c.wf, snap)
	nextState, effects := tern.Advance(c.wf, curState, ev)

	nowUnix := c.engine.now().Unix()
	runSummary := ""
	if nextState.State == tern.RunCompleted {
		runSummary = summarizeDAGCompletion(c.wf, snap, nextState, meta)
	}
	mut := dagStepMutationFromAdvance(snap, c.wf, nextState, effects, finishes, meta, runSummary, nowUnix)
	if err := c.engine.commitDAGStep(c.engine.ctx, mut); err != nil {
		slog.Error("dag engine commit step failed", "run_id", c.runID, "error", err)
		return true
	}

	c.mirrorPaneProgramStatus(nextState, snap.Run.WorkflowName)

	if nextState.State.IsTerminal() {
		return true
	}

	for _, eff := range effects {
		switch eff.Kind {
		case tern.EffectStartNode:
			c.scheduleOrLaunchEffect(eff)
		case tern.EffectWaitHuman:
			c.enterHumanGate(eff)
		}
	}
	return false
}

func (c *dagRunController) scheduleOrLaunchEffect(eff tern.SchedEffect) {
	rn, ok := c.wf.NodeByID(eff.NodeID)
	if !ok {
		return
	}
	if rn.IsWritable() && len(tern.NodeRWPaths(rn)) > 0 {
		for activeID := range c.activeWrites {
			if tern.HasRWConflict(c.rwConflicts, eff.NodeID, activeID) {
				c.pendingQueue = append(c.pendingQueue, eff)
				return
			}
		}
		c.activeWrites[eff.NodeID] = true
	}
	c.launchNodeAttempt(eff)
}

func (c *dagRunController) drainPendingWrites() {
	if len(c.pendingQueue) == 0 {
		return
	}
	remaining := c.pendingQueue[:0]
	for _, eff := range c.pendingQueue {
		blocked := false
		for activeID := range c.activeWrites {
			if tern.HasRWConflict(c.rwConflicts, eff.NodeID, activeID) {
				blocked = true
				break
			}
		}
		if blocked {
			remaining = append(remaining, eff)
			continue
		}
		c.activeWrites[eff.NodeID] = true
		c.launchNodeAttempt(eff)
	}
	c.pendingQueue = remaining
}

func (c *dagRunController) launchNodeAttempt(eff tern.SchedEffect) {
	rn, ok := c.wf.NodeByID(eff.NodeID)
	if !ok {
		return
	}
	snap, err := c.engine.app.db.GetDAGRun(c.engine.ctx, c.runID)
	if err != nil {
		return
	}
	attemptDir := filepath.Join(snap.Run.RunDir, "nodes", rn.ID, fmt.Sprintf("attempt-%d", eff.Attempt))
	_ = os.MkdirAll(attemptDir, 0o700)
	outputRel := filepath.ToSlash(filepath.Join("nodes", rn.ID, fmt.Sprintf("attempt-%d", eff.Attempt), "output.md"))

	var obsMu sync.Mutex
	var observedWrites []string
	spec := nodeAttemptSpec{
		DAGRunID:     c.runID,
		Workflow:     c.wf,
		Node:         rn,
		Attempt:      eff.Attempt,
		Iteration:    eff.Iteration,
		Retry:        eff.Retry,
		Goal:         snap.Run.Goal,
		Cwd:          snap.Run.Cwd,
		ProjectID:    snap.Run.ProjectID,
		Props:        mergeAttemptProps(c.props, rn.PropValues),
		RunDir:       snap.Run.RunDir,
		AttemptDir:   attemptDir,
		ArtifactsDir: filepath.Join(snap.Run.RunDir, "artifacts"),
		OutputRel:    outputRel,
		Depth:        c.depth,
		Upstreams:    collectDirectUpstreams(c.wf, snap, rn.ID),
		RecordObservedWrites: func(paths []string) {
			obsMu.Lock()
			observedWrites = append(observedWrites, paths...)
			obsMu.Unlock()
		},
	}

	trackerKey := fmt.Sprintf("%s#%d", rn.ID, eff.Attempt)
	tracker := c.beginOverlapTracking(trackerKey, rn)
	preSnap, _ := captureDAGROSnapshot(snap.Run.Cwd, rn)

	c.attemptWG.Add(1)
	go func() {
		defer c.attemptWG.Done()
		defer c.endOverlapTracking(trackerKey)
		startTime := c.engine.now()
		attemptCtx := c.runCtx
		var cancelTimeout context.CancelFunc
		if rn.TimeoutSec > 0 {
			attemptCtx, cancelTimeout = context.WithTimeout(c.runCtx, time.Duration(rn.TimeoutSec)*time.Second)
			defer cancelTimeout()
		}

		runner := c.engine.runnerFor(rn)
		ports, summary, artifacts, runErr := runner.Run(attemptCtx, spec)
		durMs := max(int64(0), c.engine.now().Sub(startTime).Milliseconds())

		// If Daemon is shutting down, exit silently without emitting failure.
		if c.engine.ctx.Err() != nil {
			return
		}
		if c.runCtx.Err() != nil {
			return
		}

		// Post-attempt physical sandbox guard for protected ro/deny mounts (Design 6.3).
		if preSnap != nil {
			obsMu.Lock()
			obs := slices.Clone(observedWrites)
			obsMu.Unlock()
			hadConcurrent, concurrentRW := tracker.snapshot()
			if violErr := checkAndRemediateDAGViolations(snap.Run.Cwd, attemptDir, rn, preSnap, obs, hadConcurrent, concurrentRW); violErr != nil {
				runErr = violErr
			}
		}

		summary = truncateDAGSummary(summary, dagNodeSummaryMaxRunes)
		outputPath := filepath.Join(attemptDir, "output.md")
		if _, statErr := os.Stat(outputPath); os.IsNotExist(statErr) {
			body := summary
			if runErr != nil && body == "" {
				body = runErr.Error()
			}
			_ = os.WriteFile(outputPath, []byte(body+"\n"), 0o600)
		}

		if runErr != nil {
			state, kind := "failed", "node_failed"
			if isAuthNodeError(runErr) {
				state, kind = string(tern.NodeInterrupted), "node_auth_lost"
			}
			_ = writeAttemptResultJSON(attemptDir, dagAttemptResultFile{
				DAGRunID:   c.runID,
				NodeID:     rn.ID,
				Attempt:    eff.Attempt,
				Iteration:  eff.Iteration,
				State:      state,
				Summary:    summary,
				OutputRel:  outputRel,
				Error:      runErr.Error(),
				DurationMs: durMs,
			})
			select {
			case c.evCh <- dagControllerEvent{
				kind:       kind,
				nodeID:     rn.ID,
				attempt:    eff.Attempt,
				iteration:  eff.Iteration,
				summary:    summary,
				outputRel:  outputRel,
				durationMs: durMs,
				retryable:  isRetryableNodeError(runErr),
				reason:     runErr.Error(),
			}:
			case <-c.runCtx.Done():
			}
			return
		}

		_ = writeAttemptResultJSON(attemptDir, dagAttemptResultFile{
			DAGRunID:   c.runID,
			NodeID:     rn.ID,
			Attempt:    eff.Attempt,
			Iteration:  eff.Iteration,
			State:      "done",
			Ports:      ports,
			Summary:    summary,
			Artifacts:  artifacts,
			OutputRel:  outputRel,
			DurationMs: durMs,
		})
		select {
		case c.evCh <- dagControllerEvent{
			kind:       "node_done",
			nodeID:     rn.ID,
			attempt:    eff.Attempt,
			iteration:  eff.Iteration,
			ports:      ports,
			summary:    summary,
			artifacts:  artifacts,
			outputRel:  outputRel,
			durationMs: durMs,
		}:
		case <-c.runCtx.Done():
		}
	}()
}

func updateNodeSummaryRecord(snap store.DAGRunSnapshot, nodeID, summary string, now int64) []store.DAGNodeStateRecord {
	for _, ns := range snap.Nodes {
		if ns.NodeID == nodeID {
			ns.LastSummary = summary
			ns.UpdatedAt = now
			return []store.DAGNodeStateRecord{ns}
		}
	}
	return nil
}

// dagRunWorkflowAndProps decodes the workflow snapshot and run props stored on
// a run record.
func dagRunWorkflowAndProps(run store.DAGRunRecord) (tern.ResolvedWorkflow, map[string]string, error) {
	var wf tern.ResolvedWorkflow
	if err := json.Unmarshal([]byte(run.SnapshotJSON), &wf); err != nil {
		return wf, nil, err
	}
	props := map[string]string{}
	if strings.TrimSpace(run.PropsJSON) != "" {
		_ = json.Unmarshal([]byte(run.PropsJSON), &props)
	}
	return wf, props, nil
}

// commitDAGStep commits a run step and, when it carries the run record,
// mirrors it to <run_dir>/run.json first, so the file always matches
// `kephal flow status` by the time waiting callers wake up.
func (e *dagEngine) commitDAGStep(ctx context.Context, mut store.DAGStepMutation) error {
	if mut.Run != nil {
		e.writeRunJSON(*mut.Run)
	}
	return e.app.db.CommitDAGStep(ctx, mut)
}

// updateDAGRun is commitDAGStep for a run-record-only change.
func (e *dagEngine) updateDAGRun(ctx context.Context, run store.DAGRunRecord) error {
	e.writeRunJSON(run)
	return e.app.db.UpdateDAGRun(ctx, run)
}

// writeRunJSON mirrors run to <run_dir>/run.json, with the isolation state
// and warnings computed the same way `kephal flow status` reports them.
func (e *dagEngine) writeRunJSON(run store.DAGRunRecord) {
	if strings.TrimSpace(run.RunDir) == "" {
		return
	}
	wf, props, _ := dagRunWorkflowAndProps(run)
	isolation, warnings := e.app.dagIsolation(wf, run.Cwd)
	var ports []string
	if strings.TrimSpace(run.TerminalPortsJSON) != "" {
		_ = json.Unmarshal([]byte(run.TerminalPortsJSON), &ports)
	}
	var durMs int64
	if run.EndedAt != nil && *run.EndedAt >= run.CreatedAt {
		durMs = (*run.EndedAt - run.CreatedAt) * 1000
	}
	doc := dagRunBlackboardFile{
		RunID:         run.ID,
		Kind:          run.Kind,
		WorkflowID:    run.WorkflowID,
		WorkflowName:  run.WorkflowName,
		Goal:          run.Goal,
		Props:         props,
		Cwd:           run.Cwd,
		State:         run.State,
		TerminalPorts: ports,
		Summary:       run.Summary,
		Error:         run.Error,
		Isolation:     isolation,
		Warnings:      warnings,
		CreatedAt:     run.CreatedAt,
		UpdatedAt:     run.UpdatedAt,
		EndedAt:       run.EndedAt,
		DurationMs:    durMs,
		Snapshot:      wf,
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return
	}
	raw = append(raw, '\n')
	tmp := filepath.Join(run.RunDir, "run.json.tmp")
	final := filepath.Join(run.RunDir, "run.json")
	if err := os.WriteFile(tmp, raw, 0o600); err == nil {
		if err := os.Rename(tmp, final); err != nil {
			_ = os.Remove(tmp)
			_ = os.WriteFile(final, raw, 0o600)
		}
	}
}

func writeAttemptResultJSON(attemptDir string, res dagAttemptResultFile) error {
	raw, err := json.MarshalIndent(res, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	return os.WriteFile(filepath.Join(attemptDir, "result.json"), raw, 0o600)
}

func collectDirectUpstreams(wf tern.ResolvedWorkflow, snap store.DAGRunSnapshot, targetNodeID string) []dagUpstreamContext {
	nodeByID := make(map[string]tern.ResolvedNode, len(wf.Nodes))
	for _, n := range wf.Nodes {
		nodeByID[n.ID] = n
	}
	stateByID := make(map[string]store.DAGNodeStateRecord, len(snap.Nodes))
	for _, ns := range snap.Nodes {
		stateByID[ns.NodeID] = ns
	}
	latestDoneAttempt := make(map[string]store.DAGNodeAttemptRecord)
	latestArtifacts := make(map[string][]string)
	for _, att := range snap.Attempts {
		if att.State == "done" {
			latestDoneAttempt[att.NodeID] = att
			if strings.TrimSpace(att.ArtifactsJSON) != "" && att.ArtifactsJSON != "[]" {
				var arts []string
				if json.Unmarshal([]byte(att.ArtifactsJSON), &arts) == nil {
					latestArtifacts[att.NodeID] = arts
				}
			}
		}
	}

	seen := make(map[string]bool)
	var out []dagUpstreamContext
	for _, e := range wf.Workflow.Edges {
		if e.To != targetNodeID || seen[e.From] {
			continue
		}
		ns, ok := stateByID[e.From]
		if !ok {
			continue
		}
		var ports []string
		summary := ns.LastSummary
		outputRel := ns.LastOutputRel
		if !e.BackEdge {
			if ns.State != string(tern.NodeDone) {
				continue
			}
			_ = json.Unmarshal([]byte(ns.LastPortsJSON), &ports)
		} else {
			att, hasDone := latestDoneAttempt[e.From]
			if !hasDone {
				continue
			}
			_ = json.Unmarshal([]byte(att.SelectedPortsJSON), &ports)
			if strings.TrimSpace(att.Summary) != "" {
				summary = att.Summary
			}
			if strings.TrimSpace(att.OutputRel) != "" {
				outputRel = att.OutputRel
			}
		}
		seen[e.From] = true
		title := nodeByID[e.From].Title
		if title == "" {
			title = e.From
		}
		out = append(out, dagUpstreamContext{
			NodeID:    e.From,
			Title:     title,
			Ports:     ports,
			Summary:   truncateDAGSummary(summary, dagNodeSummaryMaxRunes),
			OutputRel: outputRel,
			Artifacts: latestArtifacts[e.From],
		})
	}
	return out
}

func mergeAttemptProps(runProps, nodeProps map[string]string) map[string]string {
	out := make(map[string]string, len(nodeProps)+len(runProps))
	for k, v := range nodeProps {
		out[k] = v
	}
	for k, v := range runProps {
		out[k] = v
	}
	return out
}

func summarizeDAGCompletion(wf tern.ResolvedWorkflow, snap store.DAGRunSnapshot, next tern.RunState, meta map[string]dagNodePersistMeta) string {
	stateByID := make(map[string]store.DAGNodeStateRecord, len(snap.Nodes))
	for _, ns := range snap.Nodes {
		stateByID[ns.NodeID] = ns
	}
	var parts []string
	for _, n := range wf.Nodes {
		if next.Nodes[n.ID].State != tern.NodeDone {
			continue
		}
		s := stateByID[n.ID].LastSummary
		if m, ok := meta[n.ID]; ok && m.LastSummary != nil {
			s = *m.LastSummary
		}
		if s = strings.TrimSpace(s); s != "" {
			parts = append(parts, fmt.Sprintf("%s: %s", n.ID, s))
		}
	}
	return truncateDAGSummary(strings.Join(parts, "\n"), dagNodeSummaryMaxRunes)
}

func (c *dagRunController) mirrorPaneProgramStatus(next tern.RunState, workflowTitle string) {
	if c.callerPaneID == "" || c.engine == nil || c.engine.app == nil {
		return
	}
	rootID := c.runID
	if strings.TrimSpace(workflowTitle) == "" {
		workflowTitle = c.wf.Workflow.Name
	}
	if strings.TrimSpace(workflowTitle) == "" {
		workflowTitle = c.runID
	}

	if next.State.IsTerminal() {
		// Clear all residual child records before setting root terminal state.
		for nodeID := range c.mirroredChildren {
			c.engine.app.ApplyPaneProgramStatus(c.callerPaneID, terminal.ProgramStatus{
				ID:    rootID + "/" + nodeID,
				State: terminal.ProgramStateClear,
			})
			delete(c.mirroredChildren, nodeID)
		}
		rootState := terminal.ProgramStateDone
		msg := ""
		if next.State != tern.RunCompleted {
			rootState = terminal.ProgramStateError
			msg = formatDAGError(next.ErrorCode, next.ErrorMessage)
		}
		c.engine.app.ApplyPaneProgramStatus(c.callerPaneID, terminal.ProgramStatus{
			ID:      rootID,
			State:   rootState,
			App:     "kephal",
			Title:   workflowTitle,
			Message: msg,
		})
		return
	}

	total := len(c.wf.Nodes)
	doneCount := 0
	hasBlocked := false
	activeNow := make(map[string]bool)

	for _, rn := range c.wf.Nodes {
		ns := next.Nodes[rn.ID]
		switch ns.State {
		case tern.NodeDone, tern.NodeSkipped:
			doneCount++
		case tern.NodeRunning, tern.NodeReady:
			activeNow[rn.ID] = true
			c.mirroredChildren[rn.ID] = true
			title := rn.Title
			if title == "" {
				title = rn.ID
			}
			appName := rn.Runner
			if appName == "" {
				appName = "kephal"
			}
			c.engine.app.ApplyPaneProgramStatus(c.callerPaneID, terminal.ProgramStatus{
				ID:      rootID + "/" + rn.ID,
				State:   terminal.ProgramStateWorking,
				App:     appName,
				Title:   title,
				Message: fmt.Sprintf("attempt %d", max(ns.Attempts, 1)),
			})
		case tern.NodeWaitingHuman:
			hasBlocked = true
			activeNow[rn.ID] = true
			c.mirroredChildren[rn.ID] = true
			title := rn.Title
			if title == "" {
				title = rn.ID
			}
			msg := ""
			if len(rn.Outputs) > 0 {
				msg = fmt.Sprintf("kephal flow resolve %s --port %s", c.runID, rn.Outputs[0])
			}
			c.engine.app.ApplyPaneProgramStatus(c.callerPaneID, terminal.ProgramStatus{
				ID:      rootID + "/" + rn.ID,
				State:   terminal.ProgramStateBlocked,
				Kind:    terminal.ProgramBlockPermission,
				App:     "kephal",
				Title:   title,
				Message: msg,
			})
		}
	}

	for nodeID := range c.mirroredChildren {
		if !activeNow[nodeID] {
			c.engine.app.ApplyPaneProgramStatus(c.callerPaneID, terminal.ProgramStatus{
				ID:    rootID + "/" + nodeID,
				State: terminal.ProgramStateClear,
			})
			delete(c.mirroredChildren, nodeID)
		}
	}

	pct := 0
	if total > 0 {
		pct = min(max((doneCount*100)/total, 0), 99)
	}
	rootState := terminal.ProgramStateWorking
	var kind terminal.ProgramBlockKind
	if hasBlocked || next.State == tern.RunWaitingHuman {
		rootState = terminal.ProgramStateBlocked
		kind = terminal.ProgramBlockPermission
	}
	c.engine.app.ApplyPaneProgramStatus(c.callerPaneID, terminal.ProgramStatus{
		ID:       rootID,
		State:    rootState,
		Kind:     kind,
		App:      "kephal",
		Progress: &pct,
		Title:    workflowTitle,
	})
}
