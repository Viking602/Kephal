package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"kephal/internal/domain"
)

// DAGRunRecord mirrors a row in the dag_runs table.
type DAGRunRecord struct {
	ID                string `json:"id"`
	Kind              string `json:"kind"`
	WorkflowID        string `json:"workflow_id"`
	WorkflowName      string `json:"workflow_name"`
	ProjectID         string `json:"project_id,omitempty"`
	Cwd               string `json:"cwd,omitempty"`
	Goal              string `json:"goal,omitempty"`
	PropsJSON         string `json:"props_json"`
	SnapshotJSON      string `json:"snapshot_json"`
	State             string `json:"state"`
	TerminalPortsJSON string `json:"terminal_ports_json"`
	Summary           string `json:"summary,omitempty"`
	RunDir            string `json:"run_dir,omitempty"`
	CallerKind        string `json:"caller_kind"`
	CallerPaneID      string `json:"caller_pane_id,omitempty"`
	// CallerThreadID is not persisted in dag_runs; the daemon fills it from the run
	// dir's caller.json when listing runs so the sidebar can nest a run under the
	// Kephal session that started it.
	CallerThreadID string `json:"caller_thread_id,omitempty"`
	// ParentRunID is not persisted in dag_runs either: it names the run whose node
	// started this run (from caller.json, or derived from the node attempt thread
	// for runs started before caller.json carried it).
	ParentRunID     string `json:"parent_run_id,omitempty"`
	HumanTimeoutSec int    `json:"human_timeout_sec"`
	Error           string `json:"error,omitempty"`
	CreatedAt       int64  `json:"created_at"`
	UpdatedAt       int64  `json:"updated_at"`
	EndedAt         *int64 `json:"ended_at,omitempty"`
}

// DAGNodeStateRecord mirrors a row in the dag_node_states table.
type DAGNodeStateRecord struct {
	DAGRunID      string `json:"dag_run_id"`
	NodeID        string `json:"node_id"`
	State         string `json:"state"`
	Attempts      int    `json:"attempts"`
	Iterations    int    `json:"iterations"`
	LastPortsJSON string `json:"last_ports_json"`
	LastSummary   string `json:"last_summary,omitempty"`
	LastRunID     string `json:"last_run_id,omitempty"`
	LastOutputRel string `json:"last_output_rel,omitempty"`
	BlockedSince  *int64 `json:"blocked_since,omitempty"`
	NotifiedAt    *int64 `json:"notified_at,omitempty"`
	UpdatedAt     int64  `json:"updated_at"`
}

// DAGNodeAttemptRecord mirrors a row in the dag_node_attempts table.
type DAGNodeAttemptRecord struct {
	DAGRunID          string `json:"dag_run_id"`
	NodeID            string `json:"node_id"`
	Attempt           int    `json:"attempt"`
	Iteration         int    `json:"iteration"`
	ThreadID          string `json:"thread_id,omitempty"`
	RunID             string `json:"run_id,omitempty"`
	State             string `json:"state"`
	SelectedPortsJSON string `json:"selected_ports_json"`
	Summary           string `json:"summary,omitempty"`
	OutputRel         string `json:"output_rel,omitempty"`
	ArtifactsJSON     string `json:"artifacts_json"`
	Error             string `json:"error,omitempty"`
	StartedAt         int64  `json:"started_at"`
	EndedAt           *int64 `json:"ended_at,omitempty"`
	DurationMs        int64  `json:"duration_ms"`
}

// DAGRunSnapshot bundles a persisted DAG run with its current node states and attempt history.
type DAGRunSnapshot struct {
	Run      DAGRunRecord           `json:"run"`
	Nodes    []DAGNodeStateRecord   `json:"nodes"`
	Attempts []DAGNodeAttemptRecord `json:"attempts"`
}

// DAGRunListFilter filters ListDAGRuns queries.
type DAGRunListFilter struct {
	States    []string
	ProjectID string
	Limit     int
}

// DAGAttemptFinish specifies fields updated when completing an attempt row.
type DAGAttemptFinish struct {
	DAGRunID          string
	NodeID            string
	Attempt           int
	ThreadID          string
	RunID             string
	State             string
	SelectedPortsJSON string
	Summary           string
	OutputRel         string
	ArtifactsJSON     string
	Error             string
	EndedAt           int64
	DurationMs        int64
}

// DAGStepMutation groups all SQLite mutations emitted by one scheduler advance
// step so they commit atomically in a single transaction.
type DAGStepMutation struct {
	DAGRunID       string
	Run            *DAGRunRecord
	NodeStates     []DAGNodeStateRecord
	NewAttempts    []DAGNodeAttemptRecord
	FinishAttempts []DAGAttemptFinish
	EventKind      string
}

func defaultJSON(val, fallback string) string {
	if strings.TrimSpace(val) == "" {
		return fallback
	}
	return val
}

func nullInt64Ptr(v *int64) sql.NullInt64 {
	if v == nil {
		return sql.NullInt64{}
	}
	return sql.NullInt64{Int64: *v, Valid: true}
}

func int64PtrFromNull(v sql.NullInt64) *int64 {
	if !v.Valid {
		return nil
	}
	val := v.Int64
	return &val
}

// CreateDAGRun inserts a new dag_runs row and its initial dag_node_states rows
// inside one transaction and wakes Store.Signal() / event followers.
func (s *Store) CreateDAGRun(ctx context.Context, run DAGRunRecord, nodes []DAGNodeStateRecord) error {
	now := time.Now().Unix()
	if run.CreatedAt == 0 {
		run.CreatedAt = now
	}
	if run.UpdatedAt == 0 {
		run.UpdatedAt = run.CreatedAt
	}
	if strings.TrimSpace(run.Kind) == "" {
		run.Kind = "flow"
	}
	if strings.TrimSpace(run.CallerKind) == "" {
		run.CallerKind = "cli"
	}
	if run.HumanTimeoutSec == 0 {
		run.HumanTimeoutSec = 300
	}
	run.PropsJSON = defaultJSON(run.PropsJSON, "{}")
	run.TerminalPortsJSON = defaultJSON(run.TerminalPortsJSON, "[]")

	return s.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec(`INSERT INTO dag_runs(
			id,kind,workflow_id,workflow_name,project_id,cwd,goal,props_json,snapshot_json,
			state,terminal_ports_json,summary,run_dir,caller_kind,caller_pane_id,
			human_timeout_sec,error,created_at,updated_at,ended_at
		) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
			run.ID, run.Kind, run.WorkflowID, run.WorkflowName, run.ProjectID, run.Cwd, run.Goal,
			run.PropsJSON, run.SnapshotJSON, run.State, run.TerminalPortsJSON, run.Summary,
			run.RunDir, run.CallerKind, run.CallerPaneID, run.HumanTimeoutSec, run.Error,
			run.CreatedAt, run.UpdatedAt, nullInt64Ptr(run.EndedAt),
		); err != nil {
			return err
		}
		for _, ns := range nodes {
			if err := upsertDAGNodeStateTx(tx, run.ID, ns, run.UpdatedAt); err != nil {
				return err
			}
		}
		_, err := event(tx, "DAGRunCreated", "dag", "", run.ID, 0)
		return err
	})
}

// CommitDAGStep atomically applies a scheduler step's run update, node state
// projections, new attempt rows, and completed attempt rows in one transaction.
func (s *Store) CommitDAGStep(ctx context.Context, mut DAGStepMutation) error {
	now := time.Now().Unix()
	runID := mut.DAGRunID
	if runID == "" && mut.Run != nil {
		runID = mut.Run.ID
	}
	evKind := strings.TrimSpace(mut.EventKind)
	if evKind == "" {
		evKind = "DAGRunUpdated"
	}

	return s.write(ctx, func(tx *sql.Tx) error {
		if mut.Run != nil {
			r := *mut.Run
			if r.UpdatedAt == 0 {
				r.UpdatedAt = now
			}
			r.TerminalPortsJSON = defaultJSON(r.TerminalPortsJSON, "[]")
			res, err := tx.Exec(`UPDATE dag_runs
				SET state=?, terminal_ports_json=?, summary=?, run_dir=?, error=?, updated_at=?, ended_at=?
				WHERE id=?`,
				r.State, r.TerminalPortsJSON, r.Summary, r.RunDir, r.Error, r.UpdatedAt, nullInt64Ptr(r.EndedAt), r.ID,
			)
			if err != nil {
				return err
			}
			if rows, _ := res.RowsAffected(); rows == 0 {
				return domain.ErrNotFound
			}
		}
		for _, ns := range mut.NodeStates {
			if err := upsertDAGNodeStateTx(tx, runID, ns, now); err != nil {
				return err
			}
		}
		for _, att := range mut.NewAttempts {
			if err := insertDAGNodeAttemptTx(tx, runID, att, now); err != nil {
				return err
			}
		}
		for _, fin := range mut.FinishAttempts {
			if err := finishDAGNodeAttemptTx(tx, runID, fin, now); err != nil {
				return err
			}
		}
		_, err := event(tx, evKind, "dag", "", runID, 0)
		return err
	})
}

// UpdateDAGRun updates mutable fields on a dag_runs row.
func (s *Store) UpdateDAGRun(ctx context.Context, run DAGRunRecord) error {
	return s.CommitDAGStep(ctx, DAGStepMutation{
		DAGRunID: run.ID,
		Run:      &run,
	})
}

// SetDAGRunCallerPane re-attaches a run to another caller pane (a resume from
// a different terminal tab). Scheduler steps never touch caller_pane_id.
func (s *Store) SetDAGRunCallerPane(ctx context.Context, dagRunID, paneID string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(`UPDATE dag_runs SET caller_pane_id=? WHERE id=?`, strings.TrimSpace(paneID), dagRunID)
		if err != nil {
			return err
		}
		if rows, _ := res.RowsAffected(); rows == 0 {
			return domain.ErrNotFound
		}
		_, err = event(tx, "DAGRunUpdated", "dag", "", dagRunID, 0)
		return err
	})
}

// UpsertDAGNodeStates upserts one or more dag_node_states rows in a single transaction.
func (s *Store) UpsertDAGNodeStates(ctx context.Context, dagRunID string, nodes []DAGNodeStateRecord) error {
	return s.CommitDAGStep(ctx, DAGStepMutation{
		DAGRunID:   dagRunID,
		NodeStates: nodes,
	})
}

// AppendDAGNodeAttempt inserts a new attempt record in dag_node_attempts.
func (s *Store) AppendDAGNodeAttempt(ctx context.Context, att DAGNodeAttemptRecord) error {
	return s.CommitDAGStep(ctx, DAGStepMutation{
		DAGRunID:    att.DAGRunID,
		NewAttempts: []DAGNodeAttemptRecord{att},
	})
}

// UpdateDAGNodeAttemptBinding records the persisted thread_id and run_id linked to an active attempt.
func (s *Store) UpdateDAGNodeAttemptBinding(ctx context.Context, dagRunID, nodeID string, attempt int, threadID, runID string) error {
	now := time.Now().Unix()
	return s.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec(`UPDATE dag_node_attempts SET thread_id=?, run_id=?
			WHERE dag_run_id=? AND node_id=? AND attempt=?`,
			threadID, runID, dagRunID, nodeID, attempt,
		); err != nil {
			return err
		}
		if _, err := tx.Exec(`UPDATE dag_node_states SET last_run_id=?, updated_at=?
			WHERE dag_run_id=? AND node_id=?`,
			runID, now, dagRunID, nodeID,
		); err != nil {
			return err
		}
		_, err := event(tx, "DAGRunUpdated", "dag", threadID, dagRunID, 0)
		return err
	})
}

// FinishDAGNodeAttempt updates a dag_node_attempts row with its terminal outcome.
func (s *Store) FinishDAGNodeAttempt(ctx context.Context, fin DAGAttemptFinish) error {
	return s.CommitDAGStep(ctx, DAGStepMutation{
		DAGRunID:       fin.DAGRunID,
		FinishAttempts: []DAGAttemptFinish{fin},
	})
}

// MarkDAGNodeNotified records notified_at on a waiting_human node to prevent duplicate desktop alerts.
func (s *Store) MarkDAGNodeNotified(ctx context.Context, dagRunID, nodeID string, at int64) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec(`UPDATE dag_node_states SET notified_at=?, updated_at=?
			WHERE dag_run_id=? AND node_id=? AND notified_at IS NULL`,
			at, at, dagRunID, nodeID,
		)
		return err
	})
}

func upsertDAGNodeStateTx(tx *sql.Tx, dagRunID string, ns DAGNodeStateRecord, defaultNow int64) error {
	if ns.DAGRunID == "" {
		ns.DAGRunID = dagRunID
	}
	if ns.UpdatedAt == 0 {
		ns.UpdatedAt = defaultNow
	}
	ns.LastPortsJSON = defaultJSON(ns.LastPortsJSON, "[]")
	_, err := tx.Exec(`INSERT INTO dag_node_states(
		dag_run_id,node_id,state,attempts,iterations,last_ports_json,last_summary,
		last_run_id,last_output_rel,blocked_since,notified_at,updated_at
	) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
	ON CONFLICT(dag_run_id, node_id) DO UPDATE SET
		state=excluded.state,
		attempts=excluded.attempts,
		iterations=excluded.iterations,
		last_ports_json=excluded.last_ports_json,
		last_summary=excluded.last_summary,
		last_run_id=excluded.last_run_id,
		last_output_rel=excluded.last_output_rel,
		blocked_since=excluded.blocked_since,
		notified_at=excluded.notified_at,
		updated_at=excluded.updated_at`,
		ns.DAGRunID, ns.NodeID, ns.State, ns.Attempts, ns.Iterations, ns.LastPortsJSON,
		ns.LastSummary, ns.LastRunID, ns.LastOutputRel,
		nullInt64Ptr(ns.BlockedSince), nullInt64Ptr(ns.NotifiedAt), ns.UpdatedAt,
	)
	return err
}

func insertDAGNodeAttemptTx(tx *sql.Tx, dagRunID string, att DAGNodeAttemptRecord, defaultNow int64) error {
	if att.DAGRunID == "" {
		att.DAGRunID = dagRunID
	}
	if att.Iteration < 1 {
		att.Iteration = 1
	}
	if att.StartedAt == 0 {
		att.StartedAt = defaultNow
	}
	att.SelectedPortsJSON = defaultJSON(att.SelectedPortsJSON, "[]")
	att.ArtifactsJSON = defaultJSON(att.ArtifactsJSON, "[]")
	_, err := tx.Exec(`INSERT INTO dag_node_attempts(
		dag_run_id,node_id,attempt,iteration,thread_id,run_id,state,
		selected_ports_json,summary,output_rel,artifacts_json,error,
		started_at,ended_at,duration_ms
	) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
	ON CONFLICT(dag_run_id, node_id, attempt) DO UPDATE SET
		iteration=excluded.iteration,
		thread_id=excluded.thread_id,
		run_id=excluded.run_id,
		state=excluded.state,
		selected_ports_json=excluded.selected_ports_json,
		summary=excluded.summary,
		output_rel=excluded.output_rel,
		artifacts_json=excluded.artifacts_json,
		error=excluded.error,
		ended_at=excluded.ended_at,
		duration_ms=excluded.duration_ms`,
		att.DAGRunID, att.NodeID, att.Attempt, att.Iteration, att.ThreadID, att.RunID,
		att.State, att.SelectedPortsJSON, att.Summary, att.OutputRel, att.ArtifactsJSON,
		att.Error, att.StartedAt, nullInt64Ptr(att.EndedAt), att.DurationMs,
	)
	return err
}

func finishDAGNodeAttemptTx(tx *sql.Tx, dagRunID string, fin DAGAttemptFinish, defaultNow int64) error {
	if fin.DAGRunID == "" {
		fin.DAGRunID = dagRunID
	}
	ended := fin.EndedAt
	if ended == 0 {
		ended = defaultNow
	}
	selPorts := defaultJSON(fin.SelectedPortsJSON, "[]")
	arts := defaultJSON(fin.ArtifactsJSON, "[]")
	res, err := tx.Exec(`UPDATE dag_node_attempts
		SET thread_id=CASE WHEN ?!='' THEN ? ELSE thread_id END,
		    run_id=CASE WHEN ?!='' THEN ? ELSE run_id END,
		    state=?, selected_ports_json=?, summary=?, output_rel=?, artifacts_json=?, error=?,
		    ended_at=?, duration_ms=?
		WHERE dag_run_id=? AND node_id=? AND attempt=?`,
		fin.ThreadID, fin.ThreadID,
		fin.RunID, fin.RunID,
		fin.State, selPorts, fin.Summary, fin.OutputRel, arts, fin.Error,
		ended, fin.DurationMs,
		fin.DAGRunID, fin.NodeID, fin.Attempt,
	)
	if err != nil {
		return err
	}
	if rows, _ := res.RowsAffected(); rows == 0 {
		return domain.ErrNotFound
	}
	return nil
}

// GetDAGRun reads a complete DAGRunSnapshot (master row, node states, and attempt history).
func (s *Store) GetDAGRun(ctx context.Context, id string) (DAGRunSnapshot, error) {
	var snap DAGRunSnapshot
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return snap, err
	}
	defer tx.Rollback()

	run, err := scanDAGRunRow(tx.QueryRow(`SELECT
		id,kind,workflow_id,workflow_name,project_id,cwd,goal,props_json,snapshot_json,
		state,terminal_ports_json,summary,run_dir,caller_kind,caller_pane_id,
		human_timeout_sec,error,created_at,updated_at,ended_at
		FROM dag_runs WHERE id=?`, id))
	if err != nil {
		return snap, err
	}
	snap.Run = run

	nodeRows, err := tx.Query(`SELECT
		dag_run_id,node_id,state,attempts,iterations,last_ports_json,last_summary,
		last_run_id,last_output_rel,blocked_since,notified_at,updated_at
		FROM dag_node_states WHERE dag_run_id=? ORDER BY node_id`, id)
	if err != nil {
		return snap, err
	}
	defer nodeRows.Close()
	snap.Nodes = []DAGNodeStateRecord{}
	for nodeRows.Next() {
		var ns DAGNodeStateRecord
		var blocked, notified sql.NullInt64
		if err := nodeRows.Scan(
			&ns.DAGRunID, &ns.NodeID, &ns.State, &ns.Attempts, &ns.Iterations,
			&ns.LastPortsJSON, &ns.LastSummary, &ns.LastRunID, &ns.LastOutputRel,
			&blocked, &notified, &ns.UpdatedAt,
		); err != nil {
			return snap, err
		}
		ns.BlockedSince = int64PtrFromNull(blocked)
		ns.NotifiedAt = int64PtrFromNull(notified)
		snap.Nodes = append(snap.Nodes, ns)
	}
	if err := nodeRows.Err(); err != nil {
		return snap, err
	}

	attRows, err := tx.Query(`SELECT
		dag_run_id,node_id,attempt,iteration,thread_id,run_id,state,
		selected_ports_json,summary,output_rel,artifacts_json,error,
		started_at,ended_at,duration_ms
		FROM dag_node_attempts WHERE dag_run_id=? ORDER BY started_at ASC, node_id ASC, attempt ASC`, id)
	if err != nil {
		return snap, err
	}
	defer attRows.Close()
	snap.Attempts = []DAGNodeAttemptRecord{}
	for attRows.Next() {
		var att DAGNodeAttemptRecord
		var ended sql.NullInt64
		if err := attRows.Scan(
			&att.DAGRunID, &att.NodeID, &att.Attempt, &att.Iteration, &att.ThreadID, &att.RunID,
			&att.State, &att.SelectedPortsJSON, &att.Summary, &att.OutputRel, &att.ArtifactsJSON,
			&att.Error, &att.StartedAt, &ended, &att.DurationMs,
		); err != nil {
			return snap, err
		}
		att.EndedAt = int64PtrFromNull(ended)
		snap.Attempts = append(snap.Attempts, att)
	}
	return snap, attRows.Err()
}

// ListDAGRuns lists persisted DAG runs filtered by states and/or project_id, newest first.
func (s *Store) ListDAGRuns(ctx context.Context, filter DAGRunListFilter) ([]DAGRunRecord, error) {
	var where []string
	var args []any
	if len(filter.States) > 0 {
		placeholders := make([]string, len(filter.States))
		for i, st := range filter.States {
			placeholders[i] = "?"
			args = append(args, st)
		}
		where = append(where, "state IN ("+strings.Join(placeholders, ",")+")")
	}
	if strings.TrimSpace(filter.ProjectID) != "" {
		where = append(where, "project_id=?")
		args = append(args, strings.TrimSpace(filter.ProjectID))
	}
	query := `SELECT
		id,kind,workflow_id,workflow_name,project_id,cwd,goal,props_json,snapshot_json,
		state,terminal_ports_json,summary,run_dir,caller_kind,caller_pane_id,
		human_timeout_sec,error,created_at,updated_at,ended_at
		FROM dag_runs`
	if len(where) > 0 {
		query += " WHERE " + strings.Join(where, " AND ")
	}
	query += " ORDER BY updated_at DESC, created_at DESC"
	limit := filter.Limit
	if limit <= 0 {
		limit = 50
	}
	query += " LIMIT ?"
	args = append(args, limit)

	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []DAGRunRecord{}
	for rows.Next() {
		var r DAGRunRecord
		var ended sql.NullInt64
		if err := rows.Scan(
			&r.ID, &r.Kind, &r.WorkflowID, &r.WorkflowName, &r.ProjectID, &r.Cwd, &r.Goal,
			&r.PropsJSON, &r.SnapshotJSON, &r.State, &r.TerminalPortsJSON, &r.Summary,
			&r.RunDir, &r.CallerKind, &r.CallerPaneID, &r.HumanTimeoutSec, &r.Error,
			&r.CreatedAt, &r.UpdatedAt, &ended,
		); err != nil {
			return nil, err
		}
		r.EndedAt = int64PtrFromNull(ended)
		out = append(out, r)
	}
	return out, rows.Err()
}

// FindActiveDAGAttemptByRunID looks up the active dag_node_attempts record and
// parent dag_runs record bound to a Kephal domain.Run ID.
func (s *Store) FindActiveDAGAttemptByRunID(ctx context.Context, agentRunID string) (DAGNodeAttemptRecord, DAGRunRecord, error) {
	var att DAGNodeAttemptRecord
	var run DAGRunRecord
	if strings.TrimSpace(agentRunID) == "" {
		return att, run, domain.ErrNotFound
	}
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return att, run, err
	}
	defer tx.Rollback()

	var ended sql.NullInt64
	err = tx.QueryRow(`SELECT
		dag_run_id,node_id,attempt,iteration,thread_id,run_id,state,
		selected_ports_json,summary,output_rel,artifacts_json,error,
		started_at,ended_at,duration_ms
		FROM dag_node_attempts
		WHERE run_id=? AND state='running'
		ORDER BY attempt DESC LIMIT 1`, agentRunID).Scan(
		&att.DAGRunID, &att.NodeID, &att.Attempt, &att.Iteration, &att.ThreadID, &att.RunID,
		&att.State, &att.SelectedPortsJSON, &att.Summary, &att.OutputRel, &att.ArtifactsJSON,
		&att.Error, &att.StartedAt, &ended, &att.DurationMs,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return att, run, domain.ErrNotFound
	}
	if err != nil {
		return att, run, err
	}
	att.EndedAt = int64PtrFromNull(ended)

	run, err = scanDAGRunRow(tx.QueryRow(`SELECT
		id,kind,workflow_id,workflow_name,project_id,cwd,goal,props_json,snapshot_json,
		state,terminal_ports_json,summary,run_dir,caller_kind,caller_pane_id,
		human_timeout_sec,error,created_at,updated_at,ended_at
		FROM dag_runs WHERE id=?`, att.DAGRunID))
	return att, run, err
}

// DAGAttemptOwner names the DAG run (and node) whose attempt ran on a thread.
type DAGAttemptOwner struct {
	DAGRunID     string
	NodeID       string
	CallerPaneID string
	RunDir       string
}

// DAGAttemptOwnersByThread maps each given thread ID to the DAG run whose node
// attempt ran on that thread, so a run started from inside a node can be traced
// back to its parent run. Threads without a DAG attempt are absent.
func (s *Store) DAGAttemptOwnersByThread(ctx context.Context, threadIDs []string) (map[string]DAGAttemptOwner, error) {
	out := make(map[string]DAGAttemptOwner)
	args := make([]any, 0, len(threadIDs))
	seen := make(map[string]bool, len(threadIDs))
	for _, id := range threadIDs {
		if id = strings.TrimSpace(id); id != "" && !seen[id] {
			seen[id] = true
			args = append(args, id)
		}
	}
	if len(args) == 0 {
		return out, nil
	}
	rows, err := s.db.QueryContext(ctx, `SELECT a.thread_id, a.dag_run_id, a.node_id, r.caller_pane_id, r.run_dir
		FROM dag_node_attempts a JOIN dag_runs r ON r.id = a.dag_run_id
		WHERE a.thread_id IN (?`+strings.Repeat(",?", len(args)-1)+`)
		ORDER BY a.started_at`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var tid string
		var o DAGAttemptOwner
		if err := rows.Scan(&tid, &o.DAGRunID, &o.NodeID, &o.CallerPaneID, &o.RunDir); err != nil {
			return nil, err
		}
		out[tid] = o
	}
	return out, rows.Err()
}

// EnsureDAGProject returns a valid projects.id for a DAG node thread: if
// projectID exists it is returned; else if a project matches cwd it is returned;
// otherwise a hidden internal headless project row is created and returned.
func (c *Command) EnsureDAGProject(projectID, cwd string) (string, error) {
	if pid := strings.TrimSpace(projectID); pid != "" {
		if _, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE id=?", pid); err == nil {
			return pid, nil
		}
	}
	if p := strings.TrimSpace(cwd); p != "" {
		if proj, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE path=?", p); err == nil {
			return proj.ID, nil
		}
	}
	proj := domain.Project{
		ID:       domain.DAGHeadlessProjectID,
		Name:     "DAG Headless",
		Path:     domain.DAGHeadlessProjectID,
		Archived: true,
	}
	if err := put(c.tx, proj, `INSERT INTO projects(id,path,data) VALUES(?,?,?) ON CONFLICT(id) DO NOTHING`, proj.ID, proj.Path); err != nil {
		return "", err
	}
	return proj.ID, nil
}

// CountActiveDAGRuns returns the number of DAG runs currently in 'running' or 'waiting_human'.
func (s *Store) CountActiveDAGRuns(ctx context.Context) (int, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM dag_runs WHERE state IN ('running','waiting_human')`).Scan(&count)
	return count, err
}

// DeleteDAGRun permanently removes a DAG run and its node state and attempt rows.
func (s *Store) DeleteDAGRun(ctx context.Context, id string) error {
	id = strings.TrimSpace(id)
	if id == "" {
		return domain.ErrInvalid
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec(`DELETE FROM dag_node_attempts WHERE dag_run_id=?`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM dag_node_states WHERE dag_run_id=?`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM dag_runs WHERE id=?`, id); err != nil {
			return err
		}
		_, err := event(tx, "DAGRunUpdated", "dag", "", id, 0)
		return err
	})
}

// DeleteFinishedDAGRuns removes all non-active (completed/failed/cancelled/interrupted)
// DAG runs and their node state and attempt rows.
func (s *Store) DeleteFinishedDAGRuns(ctx context.Context) (int, error) {
	var deleted int
	err := s.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec(`DELETE FROM dag_node_attempts WHERE dag_run_id IN (SELECT id FROM dag_runs WHERE state NOT IN ('running','waiting_human'))`); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM dag_node_states WHERE dag_run_id IN (SELECT id FROM dag_runs WHERE state NOT IN ('running','waiting_human'))`); err != nil {
			return err
		}
		res, err := tx.Exec(`DELETE FROM dag_runs WHERE state NOT IN ('running','waiting_human')`)
		if err != nil {
			return err
		}
		if n, rerr := res.RowsAffected(); rerr == nil {
			deleted = int(n)
		}
		if deleted > 0 {
			_, err = event(tx, "DAGRunUpdated", "dag", "", "", 0)
			return err
		}
		return nil
	})
	return deleted, err
}

func scanDAGRunRow(row *sql.Row) (DAGRunRecord, error) {
	var r DAGRunRecord
	var ended sql.NullInt64
	err := row.Scan(
		&r.ID, &r.Kind, &r.WorkflowID, &r.WorkflowName, &r.ProjectID, &r.Cwd, &r.Goal,
		&r.PropsJSON, &r.SnapshotJSON, &r.State, &r.TerminalPortsJSON, &r.Summary,
		&r.RunDir, &r.CallerKind, &r.CallerPaneID, &r.HumanTimeoutSec, &r.Error,
		&r.CreatedAt, &r.UpdatedAt, &ended,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return r, domain.ErrNotFound
	}
	if err != nil {
		return r, err
	}
	r.EndedAt = int64PtrFromNull(ended)
	return r, nil
}
