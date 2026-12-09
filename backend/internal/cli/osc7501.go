package cli

import (
	"encoding/base64"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

const (
	osc7501MaxTitleRaw = 192
	osc7501MaxMsgRaw   = 2048
	osc7501MaxSegLen   = 32
	osc7501MaxAppLen   = 32
)

// sanitizeOSC7501Segment restricts an ID segment or app token to [A-Za-z0-9_.+-]
// and caps its byte length to maxLen (at most 32).
func sanitizeOSC7501Segment(raw string, maxLen int) string {
	if maxLen <= 0 || maxLen > osc7501MaxSegLen {
		maxLen = osc7501MaxSegLen
	}
	var b strings.Builder
	for i := 0; i < len(raw) && b.Len() < maxLen; i++ {
		c := raw[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
			c == '_' || c == '.' || c == '+' || c == '-'
		if ok {
			b.WriteByte(c)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "x"
	}
	return b.String()
}

// sanitizeOSC7501ID sanitizes a hierarchical slash-separated OSC 7501 ID.
func sanitizeOSC7501ID(parts ...string) string {
	clean := make([]string, 0, len(parts))
	for _, p := range parts {
		if strings.TrimSpace(p) == "" {
			continue
		}
		for _, sub := range strings.Split(p, "/") {
			if strings.TrimSpace(sub) == "" {
				continue
			}
			if len(clean) >= 8 {
				break
			}
			clean = append(clean, sanitizeOSC7501Segment(sub, osc7501MaxSegLen))
		}
	}
	id := strings.Join(clean, "/")
	if len(id) > 128 {
		id = id[:128]
		id = strings.TrimSuffix(id, "/")
	}
	return id
}

func sanitizeOSC7501Text(raw string, maxBytes int) string {
	var b strings.Builder
	for _, r := range raw {
		if r <= 0x1F || r == 0x7F || (r >= 0x80 && r <= 0x9F) {
			b.WriteByte(' ')
		} else {
			b.WriteRune(r)
		}
	}
	s := strings.TrimSpace(b.String())
	if len(s) <= maxBytes {
		return s
	}
	// Truncate cleanly on a UTF-8 rune boundary.
	for len(s) > maxBytes {
		_, size := utf8.DecodeLastRuneInString(s)
		if size <= 0 {
			s = s[:maxBytes]
			break
		}
		s = s[:len(s)-size]
	}
	return strings.TrimSpace(s)
}

func encodeOSC7501Base64(raw string, maxBytes int) string {
	clean := sanitizeOSC7501Text(raw, maxBytes)
	if clean == "" {
		return ""
	}
	return base64.StdEncoding.EncodeToString([]byte(clean))
}

// formatOSC7501 builds a single OSC 7501 ST-terminated sequence matching
// internal/terminal/status.go. Never emits query sequences ("?").
func formatOSC7501(rec terminal.ProgramStatus, tmux bool) string {
	state := rec.State
	if state == "" {
		return ""
	}
	parts := []string{"state=" + string(state)}
	if rec.Kind != "" && state == terminal.ProgramStateBlocked {
		parts = append(parts, "kind="+string(rec.Kind))
	}
	if rec.ID != "" {
		parts = append(parts, "id="+sanitizeOSC7501ID(rec.ID))
	}
	if rec.App != "" {
		parts = append(parts, "app="+sanitizeOSC7501Segment(rec.App, osc7501MaxAppLen))
	}
	if rec.Progress != nil && (state == terminal.ProgramStateWorking || state == terminal.ProgramStateBlocked) {
		pct := min(max(*rec.Progress, 0), 100)
		parts = append(parts, "progress="+strconv.Itoa(pct))
	}
	if rec.Title != "" {
		if enc := encodeOSC7501Base64(rec.Title, osc7501MaxTitleRaw); enc != "" {
			parts = append(parts, "title="+enc)
		}
	}
	if rec.Message != "" {
		if enc := encodeOSC7501Base64(rec.Message, osc7501MaxMsgRaw); enc != "" {
			parts = append(parts, "msg="+enc)
		}
	}
	seq := "\x1b]7501;" + strings.Join(parts, ":") + "\x1b\\"
	if tmux {
		return wrapTmuxDCS(seq)
	}
	return seq
}

// formatOSC94 builds an OSC 9;4 terminal progress sequence (state: 0=clear,
// 1=normal, 2=error, 3=indeterminate, 4=paused/blocked).
func formatOSC94(state int, pct int, tmux bool) string {
	pct = min(max(pct, 0), 100)
	seq := fmt.Sprintf("\x1b]9;4;%d;%d\x1b\\", state, pct)
	if tmux {
		return wrapTmuxDCS(seq)
	}
	return seq
}

func wrapTmuxDCS(seq string) string {
	return "\x1bPtmux;" + strings.ReplaceAll(seq, "\x1b", "\x1b\x1b") + "\x1b\\"
}

// dagProgressEmitter writes out-of-band OSC 7501 + OSC 9;4 updates to the
// controlling TTY (/dev/tty or CONOUT$), and optionally renders a human progress
// tree to stderr ONLY when stderr is a TTY.
type dagProgressEmitter struct {
	runID           string
	rootID          string
	workflowTitle   string
	tmux            bool
	tty             io.WriteCloser
	stderrTTY       io.Writer // nil unless stderr is a TTY
	activeNodes     map[string]string
	lastProgress    int
	lastTree        string
	finished        bool
	osc7577Token    string
	osc7577Argv     []string
	osc7577Cwd      string
	osc7577Reported bool
}

func canOpenControllingTTY(ioCfg flowIO) bool {
	openFn := ioCfg.OpenTTY
	if openFn == nil {
		openFn = openControllingTTY
	}
	w, err := openFn()
	if err != nil || w == nil {
		return false
	}
	_ = w.Close()
	return true
}

func newDAGProgressEmitter(ioCfg flowIO, runID, workflowTitle string) *dagProgressEmitter {
	var tty io.WriteCloser
	openFn := ioCfg.OpenTTY
	if openFn == nil {
		openFn = openControllingTTY
	}
	if w, err := openFn(); err == nil {
		tty = w
	}

	var stderrTTY io.Writer
	if ioCfg.stderrTTY() && ioCfg.Stderr != nil {
		stderrTTY = ioCfg.Stderr
	}

	rootID := sanitizeOSC7501ID(runID)
	if strings.TrimSpace(workflowTitle) == "" {
		workflowTitle = runID
	}

	var (
		osc7577Token string
		osc7577Argv  []string
		osc7577Cwd   string
	)
	// Design 8.4 Role 3: report OSC 7577 ONLY when OSC7577_TOKEN is present AND
	// stdout is a TTY (interactive foreground command, never when piped by an agent).
	if ioCfg.stdoutTTY() {
		if tok := strings.TrimSpace(ioCfg.env(terminal.OSC7577TokenEnv)); terminal.ValidOSC7577Token(tok) {
			osc7577Token = tok
			exe := buildinfo.ExecutablePath()
			if exe == "" {
				exe = "kephal"
			}
			argv := []string{exe, "flow", "wait", runID}
			if ioCfg.ExplicitDataDir && strings.TrimSpace(ioCfg.DataDir) != "" {
				argv = append(argv, "--data-dir", ioCfg.DataDir)
			}
			osc7577Argv = argv
			if wd := strings.TrimSpace(ioCfg.cwd()); wd != "" {
				if abs, err := filepath.Abs(wd); err == nil {
					osc7577Cwd = abs
				}
			}
		}
	}

	return &dagProgressEmitter{
		runID:         runID,
		rootID:        rootID,
		workflowTitle: workflowTitle,
		tmux:          strings.TrimSpace(ioCfg.env("TMUX")) != "",
		tty:           tty,
		stderrTTY:     stderrTTY,
		activeNodes:   make(map[string]string),
		lastProgress:  -1,
		osc7577Token:  osc7577Token,
		osc7577Argv:   osc7577Argv,
		osc7577Cwd:    osc7577Cwd,
	}
}

func (e *dagProgressEmitter) HasTTY() bool {
	return e != nil && e.tty != nil
}

func (e *dagProgressEmitter) writeTTY(s string) {
	if e == nil || e.tty == nil || s == "" {
		return
	}
	_, _ = io.WriteString(e.tty, s)
	flushWriter(e.tty)
}

func (e *dagProgressEmitter) Start() {
	if e == nil || e.finished {
		return
	}
	pct := 0
	e.lastProgress = 0
	e.writeTTY(formatOSC7501(terminal.ProgramStatus{
		ID:       e.rootID,
		State:    terminal.ProgramStateWorking,
		App:      "kephal",
		Progress: &pct,
		Title:    e.workflowTitle,
	}, e.tmux))
	e.writeTTY(formatOSC94(1, 0, e.tmux))
	if e.osc7577Token != "" && e.tty != nil && len(e.osc7577Argv) > 0 {
		if seq, err := terminal.FormatOSC7577Report(os.Getpid(), time.Now().Unix(), e.osc7577Argv, e.osc7577Cwd, e.osc7577Token); err == nil {
			if e.tmux {
				seq = wrapTmuxDCS(seq)
			}
			e.writeTTY(seq)
			e.osc7577Reported = true
		}
	}
}

func (e *dagProgressEmitter) Update(snap app.DAGRunSnapshotResult) {
	if e == nil || e.finished {
		return
	}
	if strings.TrimSpace(snap.Run.WorkflowName) != "" {
		e.workflowTitle = snap.Run.WorkflowName
	}
	var wf tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
		_ = json.Unmarshal([]byte(snap.Run.SnapshotJSON), &wf)
	}
	nodeInfo := make(map[string]tern.ResolvedNode, len(wf.Nodes))
	for _, n := range wf.Nodes {
		nodeInfo[n.ID] = n
	}

	total := len(snap.Nodes)
	doneCount := 0
	hasBlocked := false
	currentActive := make(map[string]bool)

	for _, ns := range snap.Nodes {
		st := tern.NodeExecState(ns.State)
		switch st {
		case tern.NodeDone, tern.NodeSkipped:
			doneCount++
		case tern.NodeRunning, tern.NodeReady, tern.NodeWaitingHuman:
			currentActive[ns.NodeID] = true
			rn := nodeInfo[ns.NodeID]
			title := firstNonEmpty(rn.Title, ns.NodeID)
			childID := sanitizeOSC7501ID(e.rootID, ns.NodeID)
			appName := firstNonEmpty(rn.Runner, "kephal")
			if st == tern.NodeWaitingHuman {
				hasBlocked = true
				portHint := ""
				if len(rn.Outputs) > 0 {
					portHint = fmt.Sprintf("kephal flow resolve %s --port %s", e.runID, rn.Outputs[0])
				}
				sig := "blocked:" + title + ":" + portHint
				if e.activeNodes[ns.NodeID] != sig {
					e.activeNodes[ns.NodeID] = sig
					e.writeTTY(formatOSC7501(terminal.ProgramStatus{
						ID:      childID,
						State:   terminal.ProgramStateBlocked,
						Kind:    terminal.ProgramBlockPermission,
						App:     "kephal",
						Title:   title,
						Message: portHint,
					}, e.tmux))
				}
			} else {
				msg := fmt.Sprintf("attempt %d", max(ns.Attempts, 1))
				if rn.MaxLoops > 1 && ns.Iterations > 0 {
					msg = fmt.Sprintf("iteration %d/%d", ns.Iterations, rn.MaxLoops)
				}
				sig := "working:" + title + ":" + msg
				if e.activeNodes[ns.NodeID] != sig {
					e.activeNodes[ns.NodeID] = sig
					e.writeTTY(formatOSC7501(terminal.ProgramStatus{
						ID:      childID,
						State:   terminal.ProgramStateWorking,
						App:     appName,
						Title:   title,
						Message: msg,
					}, e.tmux))
				}
			}
		}
	}

	// Clear child records that are no longer active.
	for nodeID := range e.activeNodes {
		if !currentActive[nodeID] {
			e.writeTTY(formatOSC7501(terminal.ProgramStatus{
				ID:    sanitizeOSC7501ID(e.rootID, nodeID),
				State: terminal.ProgramStateClear,
			}, e.tmux))
			delete(e.activeNodes, nodeID)
		}
	}

	pct := 0
	if total > 0 {
		pct = min(max((doneCount*100)/total, 0), 99)
	}
	rootState := terminal.ProgramStateWorking
	osc94State := 1
	var blockKind terminal.ProgramBlockKind
	if hasBlocked || tern.DAGRunExecState(snap.Run.State) == tern.RunWaitingHuman {
		rootState = terminal.ProgramStateBlocked
		blockKind = terminal.ProgramBlockPermission
		osc94State = 4
	}
	if pct != e.lastProgress || rootState == terminal.ProgramStateBlocked {
		e.lastProgress = pct
		e.writeTTY(formatOSC7501(terminal.ProgramStatus{
			ID:       e.rootID,
			State:    rootState,
			Kind:     blockKind,
			App:      "kephal",
			Progress: &pct,
			Title:    e.workflowTitle,
		}, e.tmux))
		e.writeTTY(formatOSC94(osc94State, pct, e.tmux))
	}

	e.renderStderrTree(snap, nodeInfo, pct)
}

func (e *dagProgressEmitter) renderStderrTree(snap app.DAGRunSnapshotResult, nodeInfo map[string]tern.ResolvedNode, pct int) {
	if e.stderrTTY == nil {
		return
	}
	var b strings.Builder
	fmt.Fprintf(&b, "[%s] %s (%d%%)\n", e.runID, e.workflowTitle, pct)
	for _, ns := range snap.Nodes {
		title := ns.NodeID
		if rn, ok := nodeInfo[ns.NodeID]; ok && rn.Title != "" {
			title = rn.Title
		}
		fmt.Fprintf(&b, "  - %s (%s): %s\n", ns.NodeID, title, ns.State)
	}
	rendered := b.String()
	if rendered != e.lastTree {
		e.lastTree = rendered
		_, _ = io.WriteString(e.stderrTTY, rendered)
		flushWriter(e.stderrTTY)
	}
}

// Finish clears all child records and writes the root terminal state BEFORE
// the caller writes the final result block to stdout, then closes the TTY.
func (e *dagProgressEmitter) Finish(snap app.DAGRunSnapshotResult) {
	if e == nil || e.finished {
		return
	}
	e.finished = true
	if strings.TrimSpace(snap.Run.WorkflowName) != "" {
		e.workflowTitle = snap.Run.WorkflowName
	}

	// 1. Clear all residual child records deterministically.
	childIDs := make([]string, 0, len(e.activeNodes))
	for nodeID := range e.activeNodes {
		childIDs = append(childIDs, nodeID)
	}
	slices.Sort(childIDs)
	for _, nodeID := range childIDs {
		e.writeTTY(formatOSC7501(terminal.ProgramStatus{
			ID:    sanitizeOSC7501ID(e.rootID, nodeID),
			State: terminal.ProgramStateClear,
		}, e.tmux))
		delete(e.activeNodes, nodeID)
	}

	// 2. Emit root terminal state + OSC 9;4 finish sequence.
	st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
	switch st {
	case tern.RunCompleted:
		e.writeTTY(formatOSC7501(terminal.ProgramStatus{
			ID:    e.rootID,
			State: terminal.ProgramStateDone,
			App:   "kephal",
			Title: e.workflowTitle,
		}, e.tmux))
		e.writeTTY(formatOSC94(0, 0, e.tmux))
	case tern.RunWaitingHuman:
		pct := max(e.lastProgress, 0)
		e.writeTTY(formatOSC7501(terminal.ProgramStatus{
			ID:       e.rootID,
			State:    terminal.ProgramStateBlocked,
			Kind:     terminal.ProgramBlockPermission,
			App:      "kephal",
			Progress: &pct,
			Title:    e.workflowTitle,
			Message:  fmt.Sprintf("kephal flow resolve %s --port <port>", e.runID),
		}, e.tmux))
		e.writeTTY(formatOSC94(4, pct, e.tmux))
	case tern.RunRunning, tern.RunPending:
		e.writeTTY(formatOSC7501(terminal.ProgramStatus{
			ID:    e.rootID,
			State: terminal.ProgramStateClear,
		}, e.tmux))
		e.writeTTY(formatOSC94(0, 0, e.tmux))
	default:
		e.writeTTY(formatOSC7501(terminal.ProgramStatus{
			ID:      e.rootID,
			State:   terminal.ProgramStateError,
			App:     "kephal",
			Title:   e.workflowTitle,
			Message: snap.Run.Error,
		}, e.tmux))
		e.writeTTY(formatOSC94(2, 100, e.tmux))
	}

	if e.osc7577Reported && e.osc7577Token != "" && e.tty != nil {
		if seq, err := terminal.FormatOSC7577Clear(os.Getpid(), time.Now().Unix(), e.osc7577Token); err == nil {
			if e.tmux {
				seq = wrapTmuxDCS(seq)
			}
			e.writeTTY(seq)
		}
		e.osc7577Reported = false
	}

	if e.tty != nil {
		_ = e.tty.Close()
		e.tty = nil
	}
}
