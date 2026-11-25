package store

import (
	"context"
	"database/sql"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"vortex/internal/domain"
	_ "modernc.org/sqlite"
)

//go:embed migrations/*.sql
var migrations embed.FS

type Store struct {
	db      *sql.DB
	dir     string
	mu      sync.Mutex
	changed chan struct{}
}

func Open(ctx context.Context, dir string) (*Store, error) {
	db, err := sql.Open("sqlite", filepath.Join(dir, "vortex.sqlite"))
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	s := &Store{db: db, dir: dir, changed: make(chan struct{})}
	if err := s.init(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) init(ctx context.Context) error {
	for _, statement := range []string{
		"PRAGMA busy_timeout=5000", "PRAGMA journal_mode=WAL",
		"PRAGMA synchronous=FULL", "PRAGMA foreign_keys=ON",
	} {
		if _, err := s.db.ExecContext(ctx, statement); err != nil {
			return err
		}
	}
	var version int
	if err := s.db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	files := []string{
		"migrations/001_initial.sql",
		"migrations/002_tasks.sql",
		"migrations/003_reviews.sql",
		"migrations/004_tools.sql",
		"migrations/005_plain_dirs.sql",
	}
	if version > len(files) {
		return fmt.Errorf("database version %d requires a newer vortex", version)
	}
	if version < len(files) {
		if version > 0 {
			dir := filepath.Join(s.dir, "backups")
			if err := os.MkdirAll(dir, 0700); err != nil {
				return err
			}
			name := filepath.Join(dir, fmt.Sprintf("vortex-schema-%d-%s.sqlite", version, time.Now().UTC().Format("20060102T150405.000000000Z")))
			if _, err := s.db.ExecContext(ctx, "VACUUM INTO ?", name); err != nil {
				return fmt.Errorf("database backup before migration: %w", err)
			}
		}
		if _, err := s.db.ExecContext(ctx, "PRAGMA foreign_keys=OFF"); err != nil {
			return err
		}
		for _, filename := range files[version:] {
			schema, err := migrations.ReadFile(filename)
			if err != nil {
				_, _ = s.db.ExecContext(ctx, "PRAGMA foreign_keys=ON")
				return err
			}
			version++
			if err := s.write(ctx, func(tx *sql.Tx) error {
				if _, err := tx.Exec(string(schema)); err != nil {
					return err
				}
				_, err := tx.Exec(fmt.Sprintf("PRAGMA user_version=%d", version))
				return err
			}); err != nil {
				_, _ = s.db.ExecContext(ctx, "PRAGMA foreign_keys=ON")
				return err
			}
		}
		if _, err := s.db.ExecContext(ctx, "PRAGMA foreign_keys=ON"); err != nil {
			return err
		}
		rows, err := s.db.QueryContext(ctx, "PRAGMA foreign_key_check")
		if err != nil {
			return err
		}
		hasViolation := rows.Next()
		_ = rows.Close()
		if hasViolation {
			return errors.New("database foreign key check failed after migration")
		}
	}
	return nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) Signal() <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.changed
}

func (s *Store) write(ctx context.Context, fn func(*sql.Tx) error) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := fn(tx); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	s.mu.Lock()
	close(s.changed)
	s.changed = make(chan struct{})
	s.mu.Unlock()
	return nil
}

type reader interface {
	Query(string, ...any) (*sql.Rows, error)
	QueryRow(string, ...any) *sql.Row
}

func one[T any](q reader, query string, args ...any) (T, error) {
	var v T
	var b []byte
	err := q.QueryRow(query, args...).Scan(&b)
	if errors.Is(err, sql.ErrNoRows) {
		return v, domain.ErrNotFound
	}
	if err != nil {
		return v, err
	}
	err = json.Unmarshal(b, &v)
	return v, err
}

func many[T any](q reader, query string, args ...any) ([]T, error) {
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var output []T
	for rows.Next() {
		var b []byte
		var v T
		if err := rows.Scan(&b); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(b, &v); err != nil {
			return nil, err
		}
		output = append(output, v)
	}
	return output, rows.Err()
}

func put(tx *sql.Tx, v any, query string, args ...any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = tx.Exec(query, append(args, b)...)
	return err
}

func event(tx *sql.Tx, kind, source, thread, run string, epoch int64) (int64, error) {
	result, err := tx.Exec(`INSERT INTO events(event_id,kind,source,thread_id,run_id,epoch,at,schema_version)
		VALUES(?,?,?,?,?,?,?,1)`, domain.ID(), kind, source, thread, run, epoch, time.Now().UTC().Format(time.RFC3339Nano))
	if err != nil {
		return 0, err
	}
	return result.LastInsertId()
}

func (s *Store) Events(ctx context.Context, after int64) ([]domain.Event, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT seq,event_id,kind,source,thread_id,run_id,epoch,at,schema_version
		FROM events WHERE seq>? ORDER BY seq LIMIT 256`, after)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []domain.Event{}
	for rows.Next() {
		var e domain.Event
		var at string
		if err := rows.Scan(&e.Seq, &e.EventID, &e.Kind, &e.Source, &e.ThreadID, &e.RunID, &e.Epoch, &at, &e.SchemaVersion); err != nil {
			return nil, err
		}
		e.At, err = time.Parse(time.RFC3339Nano, at)
		if err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

const (
	historyPage       = 240
	historyRunSnapCap = 600
)

func timeline(q reader, thread string, before int64) ([]domain.Entry, bool, error) {
	if before == 0 {
		before = 1<<63 - 1
	}
	rows, err := many[domain.Entry](q, `SELECT data FROM (
		SELECT seq,data FROM timeline WHERE thread_id=? AND seq<? ORDER BY seq DESC LIMIT ?
	) ORDER BY seq`, thread, before, historyPage+1)
	if err != nil {
		return nil, false, err
	}
	if len(rows) <= historyPage {
		return rows, false, nil
	}
	// Keep the newest historyPage entries, then extend backwards through the
	// oldest included RunID so a single turn with many tool calls is never
	// split in half (hiding the user's prompt or earlier tool steps behind
	// "Load earlier messages").
	rows = rows[1:]
	if oldestRun := rows[0].RunID; oldestRun != "" {
		extra, err := many[domain.Entry](q, `SELECT data FROM (
			SELECT seq,data FROM timeline
			WHERE thread_id=? AND seq<? AND json_extract(data,'$.RunID')=?
			ORDER BY seq DESC LIMIT ?
		) ORDER BY seq`, thread, rows[0].Seq, oldestRun, historyRunSnapCap)
		if err != nil {
			return nil, false, err
		}
		if len(extra) > 0 {
			rows = append(extra, rows...)
		}
	}
	var older int
	if err := q.QueryRow(`SELECT 1 FROM timeline WHERE thread_id=? AND seq<? LIMIT 1`, thread, rows[0].Seq).Scan(&older); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return rows, false, nil
		}
		return nil, false, err
	}
	return rows, true, nil
}

func (s *Store) History(thread string, before int64) ([]domain.Entry, bool, error) {
	return timeline(s.db, thread, before)
}

func (s *Store) ThreadTimeline(thread string) ([]domain.Entry, error) {
	return many[domain.Entry](s.db, "SELECT data FROM timeline WHERE thread_id=? ORDER BY seq", thread)
}

func backfillRunTimings(q reader, runs []domain.Run) {
	for i := range runs {
		r := &runs[i]
		needStart := r.StartedAt.IsZero()
		isTerminal := r.State == domain.Completed || r.State == domain.Failed || r.State == domain.Interrupted || r.State == domain.Cancelled
		needEnd := isTerminal && r.FinishedAt.IsZero()
		if !needStart && !needEnd {
			continue
		}
		rows, err := q.Query(`SELECT kind, at FROM events WHERE run_id=? AND kind IN ('RunDispatching','RunFinished') ORDER BY seq`, r.ID)
		if err != nil {
			continue
		}
		for rows.Next() {
			var kind, rawAt string
			if err := rows.Scan(&kind, &rawAt); err != nil {
				continue
			}
			ts, err := time.Parse(time.RFC3339Nano, rawAt)
			if err != nil {
				continue
			}
			if kind == "RunDispatching" && r.StartedAt.IsZero() {
				r.StartedAt = ts
			} else if kind == "RunFinished" && isTerminal && r.FinishedAt.IsZero() {
				r.FinishedAt = ts
			}
		}
		_ = rows.Close()
		if r.StartedAt.IsZero() && !r.CreatedAt.IsZero() {
			r.StartedAt = r.CreatedAt
		}
	}
}

func (s *Store) Snapshot(ctx context.Context, thread string) (domain.Snapshot, error) {
	var out domain.Snapshot
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return out, err
	}
	defer tx.Rollback()
	if err := tx.QueryRow("SELECT COALESCE(MAX(seq),0) FROM events").Scan(&out.CutoffSeq); err != nil {
		return out, err
	}
	out.Projects, err = many[domain.Project](tx, "SELECT data FROM projects ORDER BY path")
	if err != nil {
		return out, err
	}
	out.Threads, err = many[domain.Thread](tx, `SELECT CASE WHEN id=? THEN data ELSE
		json_remove(CAST(data AS TEXT),'$.Draft') END FROM threads ORDER BY ordinal DESC`, thread)
	if err != nil {
		return out, err
	}
	// Navigation never needs finished input bodies, while queued runs keep
	// their Input so the UI can render and edit the pending message queue.
	out.Runs, err = many[domain.Run](tx, `SELECT CASE WHEN state='queued' THEN data ELSE json_remove(CAST(data AS TEXT),'$.Input') END
		FROM runs WHERE (thread_id=? AND ordinal IN
			(SELECT ordinal FROM runs WHERE thread_id=? ORDER BY ordinal DESC LIMIT 16))
		OR (thread_id=? AND state='queued')
		OR state IN ('dispatching','running','cancelling','needs_reconcile')
		OR id IN (SELECT (SELECT id FROM runs r WHERE r.thread_id=t.id ORDER BY ordinal DESC LIMIT 1) FROM threads t)
		ORDER BY ordinal DESC`, thread, thread, thread)
	if err != nil {
		return out, err
	}
	backfillRunTimings(tx, out.Runs)
	out.Timeline, out.HasOlder, err = timeline(tx, thread, 0)
	if err != nil {
		return out, err
	}
	out.Approvals, err = many[domain.Approval](tx, `SELECT approvals.data FROM approvals JOIN runs ON runs.id=approvals.run_id
		WHERE runs.thread_id=? AND approvals.state='pending'`, thread)
	if err != nil {
		return out, err
	}
	out.Tasks, err = many[domain.Task](tx, `SELECT json_remove(CAST(data AS TEXT),'$.Contract','$.Request','$.Check')
		FROM tasks WHERE source_thread_id=? OR target_thread_id=? OR worker_thread_id=? ORDER BY ordinal DESC LIMIT 32`, thread, thread, thread)
	if err != nil {
		return out, err
	}
	return out, tx.Commit()
}

func (s *Store) Project(id string) (domain.Project, error) {
	return one[domain.Project](s.db, "SELECT data FROM projects WHERE id=?", id)
}

func (s *Store) Thread(id string) (domain.Thread, error) {
	return one[domain.Thread](s.db, "SELECT data FROM threads WHERE id=?", id)
}

func (s *Store) Run(id string) (domain.Run, error) {
	return one[domain.Run](s.db, "SELECT data FROM runs WHERE id=?", id)
}

func (s *Store) Artifact(id string) (domain.Artifact, error) {
	return one[domain.Artifact](s.db, "SELECT data FROM artifacts WHERE id=?", id)
}

func (s *Store) Receipt(id, fingerprint string) (json.RawMessage, error) {
	return receipt(s.db, id, fingerprint)
}

func receipt(q reader, id, fingerprint string) (json.RawMessage, error) {
	var after string
	var b []byte
	err := q.QueryRow("SELECT fingerprint,result FROM commands WHERE id=?", id).Scan(&after, &b)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if after != fingerprint {
		return nil, fmt.Errorf("%w: command ID was already used for another request", domain.ErrConflict)
	}
	return b, nil
}

// Command stores the mutation and its receipt in one transaction. The same
// command ID can be retried after a lost response without dispatching it twice.
func (s *Store) Command(ctx context.Context, id, fingerprint string, fn func(*Command) (any, error)) (json.RawMessage, error) {
	var output json.RawMessage
	err := s.write(ctx, func(tx *sql.Tx) error {
		saved, err := receipt(tx, id, fingerprint)
		if err != nil || saved != nil {
			output = saved
			return err
		}
		result, err := fn(&Command{tx})
		if err != nil {
			return err
		}
		output, err = json.Marshal(result)
		if err != nil {
			return err
		}
		_, err = tx.Exec("INSERT INTO commands(id,fingerprint,result) VALUES(?,?,?)", id, fingerprint, []byte(output))
		return err
	})
	return output, err
}

type Command struct{ tx *sql.Tx }

func (c *Command) Import(project domain.Project, pathKey string) (domain.Project, error) {
	old, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE path=?", pathKey)
	if err == nil {
		project.ID = old.ID
		if strings.TrimSpace(old.Name) != "" {
			project.Name = old.Name
		}
		project.Icon = old.Icon
		project.Pinned = old.Pinned
		project.Archived = old.Archived
		project.DefaultRuntime = old.DefaultRuntime
		project.DefaultModel = old.DefaultModel
		project.DefaultEffort = old.DefaultEffort
		project.DefaultServiceTier = old.DefaultServiceTier
		project.WorkspaceMode = old.WorkspaceMode
	} else if !errors.Is(err, domain.ErrNotFound) {
		return project, err
	}
	_, err = event(c.tx, "ProjectImported", "host", "", "", 0)
	if err != nil {
		return project, err
	}
	return project, put(c.tx, project, `INSERT INTO projects(id,path,data) VALUES(?,?,?)
		ON CONFLICT(path) DO UPDATE SET data=excluded.data`, project.ID, pathKey)
}

// ProjectPatch specifies partial updates to a persisted project's metadata and defaults.
type ProjectPatch struct {
	Name               *string
	Icon               *domain.ProjectIcon
	ResetIcon          bool
	Pinned             *bool
	Archived           *bool
	DefaultRuntime     *string
	DefaultModel       *string
	DefaultEffort      *domain.EffortLevel
	DefaultServiceTier *domain.ServiceTier
	ResetModelDefaults bool
	WorkspaceMode      *domain.WorkspaceMode
}

// UpdateProject applies partial settings updates to an existing project record.
func (c *Command) UpdateProject(id string, patch ProjectPatch) (domain.Project, error) {
	proj, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE id=?", id)
	if err != nil {
		return proj, err
	}
	if patch.Name != nil {
		name := strings.TrimSpace(*patch.Name)
		if name == "" {
			return proj, fmt.Errorf("%w: project name cannot be empty", domain.ErrInvalid)
		}
		proj.Name = name
	}
	if patch.ResetIcon {
		proj.Icon = nil
	} else if patch.Icon != nil {
		if patch.Icon.IsZero() {
			proj.Icon = nil
		} else {
			ic := *patch.Icon
			proj.Icon = &ic
		}
	}
	if patch.Pinned != nil {
		proj.Pinned = *patch.Pinned
	}
	if patch.Archived != nil {
		proj.Archived = *patch.Archived
	}
	if patch.ResetModelDefaults {
		proj.DefaultRuntime = ""
		proj.DefaultModel = ""
		proj.DefaultEffort = domain.EffortDefault
		proj.DefaultServiceTier = domain.TierDefault
	} else {
		if patch.DefaultRuntime != nil {
			proj.DefaultRuntime = strings.ToLower(strings.TrimSpace(*patch.DefaultRuntime))
		}
		if patch.DefaultModel != nil {
			proj.DefaultModel = strings.TrimSpace(*patch.DefaultModel)
		}
		if patch.DefaultEffort != nil {
			proj.DefaultEffort = domain.NormalizeEffortLevel(*patch.DefaultEffort)
		}
		if patch.DefaultServiceTier != nil {
			proj.DefaultServiceTier = domain.NormalizeServiceTier(*patch.DefaultServiceTier)
		}
	}
	if patch.WorkspaceMode != nil {
		proj.WorkspaceMode = domain.NormalizeWorkspaceMode(*patch.WorkspaceMode)
	}
	if _, err := event(c.tx, "ProjectUpdated", "host", "", "", 0); err != nil {
		return proj, err
	}
	b, err := json.Marshal(proj)
	if err != nil {
		return proj, err
	}
	_, err = c.tx.Exec("UPDATE projects SET data=? WHERE id=?", b, id)
	return proj, err
}

// RemoveProject removes a project and its in-app session metadata from SQLite
// without touching any directory or files on disk. Returns the removed thread IDs.
func (c *Command) RemoveProject(id string) ([]string, error) {
	if _, err := one[domain.Project](c.tx, "SELECT data FROM projects WHERE id=?", id); err != nil {
		return nil, err
	}
	var active int
	if err := c.tx.QueryRow(`SELECT COUNT(*) FROM runs r
		JOIN threads t ON t.id = r.thread_id
		WHERE t.project_id=? AND r.state IN ('dispatching','running','cancelling','needs_reconcile')`, id).Scan(&active); err != nil {
		return nil, err
	}
	if active > 0 {
		return nil, fmt.Errorf("%w: stop active runs in this project before removing it", domain.ErrConflict)
	}

	rows, err := c.tx.Query("SELECT id FROM threads WHERE project_id=?", id)
	if err != nil {
		return nil, err
	}
	var threadIDs []string
	for rows.Next() {
		var tid string
		if err := rows.Scan(&tid); err != nil {
			_ = rows.Close()
			return nil, err
		}
		threadIDs = append(threadIDs, tid)
	}
	if err := rows.Close(); err != nil {
		return nil, err
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}

	stmts := []struct {
		sql  string
		args []any
	}{
		{
			`DELETE FROM mailbox_notes
			 WHERE sender_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR task_id IN (
			        SELECT id FROM tasks
			        WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    )`,
			[]any{id, id, id, id, id},
		},
		{
			`DELETE FROM messages
			 WHERE sender_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR task_id IN (
			        SELECT id FROM tasks
			        WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    )`,
			[]any{id, id, id, id, id},
		},
		{
			`DELETE FROM reviews
			 WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))
			    OR task_id IN (
			        SELECT id FROM tasks
			        WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			           OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    )`,
			[]any{id, id, id, id},
		},
		{
			`DELETE FROM tasks
			 WHERE source_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR target_thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR worker_thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id, id, id},
		},
		{
			`DELETE FROM published_artifacts
			 WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)
			    OR artifact_id IN (SELECT id FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)))`,
			[]any{id, id},
		},
		{
			`DELETE FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM approvals WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM outbox WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM leases WHERE run_id IN (SELECT id FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?))`,
			[]any{id},
		},
		{
			`DELETE FROM timeline WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id},
		},
		{
			`DELETE FROM runs WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)`,
			[]any{id},
		},
		{
			`DELETE FROM threads WHERE project_id=?`,
			[]any{id},
		},
		{
			`DELETE FROM projects WHERE id=?`,
			[]any{id},
		},
	}
	for _, st := range stmts {
		if _, err := c.tx.Exec(st.sql, st.args...); err != nil {
			return nil, err
		}
	}
	if _, err := event(c.tx, "ProjectRemoved", "host", "", "", 0); err != nil {
		return nil, err
	}
	return threadIDs, nil
}

func (c *Command) CreateThread(thread domain.Thread) (domain.Thread, error) {
	if k := domain.ModelEffortKey(thread.Runtime, thread.Model); k != "" && thread.Effort != domain.EffortDefault {
		if thread.ModelEfforts == nil {
			thread.ModelEfforts = make(map[string]domain.EffortLevel)
		}
		if _, exists := thread.ModelEfforts[k]; !exists {
			thread.ModelEfforts[k] = domain.NormalizeEffortLevel(thread.Effort)
		}
	}
	seq, err := event(c.tx, "ThreadCreated", "host", thread.ID, "", 0)
	if err != nil {
		return thread, err
	}
	return thread, put(c.tx, thread, "INSERT INTO threads(id,project_id,worktree,ordinal,data) VALUES(?,?,?,?,?)",
		thread.ID, thread.ProjectID, thread.Worktree, seq)
}

func (c *Command) Draft(id, text string) (bool, error) {
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", id)
	if err != nil || t.Draft == text {
		return true, err
	}
	t.Draft = text
	if _, err := event(c.tx, "DraftSaved", "host", t.ID, "", t.Epoch); err != nil {
		return false, err
	}
	return true, saveThread(c.tx, t)
}

type ThreadConfigUpdate struct {
	Runtime        *string
	Model          *string
	Effort         *domain.EffortLevel
	PermissionMode *domain.PermissionMode
	ServiceTier    *domain.ServiceTier
	Orchestrator   *domain.OrchestratorConfig
	ContextWindow  *domain.ContextWindowSelection
	DefaultModel   string // Effective Codex default when the session has no explicit model.
}

func (c *Command) SetThreadMode(id string, mode domain.PermissionMode) (domain.Thread, error) {
	return c.UpdateThreadConfig(id, ThreadConfigUpdate{PermissionMode: &mode})
}

// SetThreadTitle updates a session's title and emits a ThreadConfigChanged event.
// When expectedTitle is non-empty and the stored title has already changed (e.g. due
// to a manual user rename), the update is skipped cleanly to avoid overwriting newer edits.
func (c *Command) SetThreadTitle(id, title, expectedTitle string) (domain.Thread, error) {
	title = strings.TrimSpace(title)
	if title == "" || len(title) > 240 {
		return domain.Thread{}, domain.ErrInvalid
	}
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", id)
	if err != nil {
		return domain.Thread{}, err
	}
	if expectedTitle != "" && t.Title != expectedTitle {
		return t, nil
	}
	if t.Title == title {
		return t, nil
	}
	t.Title = title
	if _, err := event(c.tx, "ThreadConfigChanged", "host", t.ID, "", t.Epoch); err != nil {
		return domain.Thread{}, err
	}
	return t, saveThread(c.tx, t)
}

func (c *Command) UpdateThreadConfig(id string, update ThreadConfigUpdate) (domain.Thread, error) {
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", id)
	if err != nil {
		return domain.Thread{}, err
	}
	if t.Role == "reviewer" || t.TaskID != "" {
		return domain.Thread{}, fmt.Errorf("%w: session settings cannot be changed for task or reviewer sessions", domain.ErrConflict)
	}
	var active int
	if err := c.tx.QueryRow(`SELECT COUNT(*) FROM runs WHERE thread_id=? AND state IN ('dispatching','running','cancelling','needs_reconcile')`, id).Scan(&active); err != nil {
		return domain.Thread{}, err
	}
	if active > 0 {
		return domain.Thread{}, fmt.Errorf("%w: wait for the active run to finish before changing session settings", domain.ErrConflict)
	}

	previousRT, previousModel, previousWindow := t.Runtime, t.Model, t.ContextWindow
	if prevKey := domain.ModelEffortKey(previousRT, previousModel); prevKey != "" && t.Effort != domain.EffortDefault {
		if t.ModelEfforts == nil {
			t.ModelEfforts = make(map[string]domain.EffortLevel)
		}
		if _, exists := t.ModelEfforts[prevKey]; !exists {
			t.ModelEfforts[prevKey] = domain.NormalizeEffortLevel(t.Effort)
		}
	}
	switchedRuntime := false
	var (
		handoffEntryID string
		handoffOrigin  string
		handoffUnsync  int
	)
	if update.Runtime != nil {
		nextRT := strings.ToLower(strings.TrimSpace(*update.Runtime))
		if nextRT != "" && nextRT != t.Runtime {
			prevRT := t.Runtime
			switchedRuntime = true
			var maxConvSeq int64
			if err := c.tx.QueryRow(`SELECT COALESCE(MAX(seq),0) FROM timeline
				WHERE thread_id=? AND json_extract(CAST(data AS TEXT),'$.Kind') IN ('input','steer','assistant','tool','task','result')`,
				t.ID).Scan(&maxConvSeq); err != nil {
				return domain.Thread{}, err
			}
			if t.RuntimeSessions == nil {
				t.RuntimeSessions = make(map[string]string)
			}
			if t.RuntimeSessionSeqs == nil {
				t.RuntimeSessionSeqs = make(map[string]int64)
			}
			if t.ProviderID != "" {
				t.RuntimeSessions[prevRT] = t.ProviderID
				if t.RuntimeSessionSeqs[prevRT] == 0 && maxConvSeq > 0 {
					// Legacy single-runtime thread: outgoing native session owns all prior turns.
					t.RuntimeSessionSeqs[prevRT] = maxConvSeq
				}
			}
			t.Runtime = nextRT
			t.ProviderID = t.RuntimeSessions[nextRT]
			if update.Model == nil {
				t.Model = ""
			}
			if !domain.RuntimeSupportsSpeed(nextRT) && update.ServiceTier == nil {
				t.ServiceTier = ""
			}
			if update.Effort == nil {
				nextModel := ""
				if update.Model != nil {
					nextModel = strings.TrimSpace(*update.Model)
				}
				if nextModel == "" {
					nextModel = strings.TrimSpace(update.DefaultModel)
				}
				restored := false
				if k := domain.ModelEffortKey(nextRT, nextModel); k != "" && t.ModelEfforts != nil {
					if mem, ok := t.ModelEfforts[k]; ok {
						t.Effort = domain.NormalizeEffortLevel(mem)
						restored = true
					}
				}
				if !restored && t.Effort != domain.EffortDefault {
					supported := false
					norm := domain.NormalizeEffortLevel(t.Effort)
					for _, lvl := range domain.SupportedEfforts(nextRT) {
						if lvl == norm {
							supported = true
							break
						}
					}
					if !supported {
						t.Effort = domain.EffortDefault
					}
				}
			}
			targetSeq := t.RuntimeSessionSeqs[nextRT]
			if err := c.tx.QueryRow(`SELECT COUNT(*) FROM timeline
				WHERE thread_id=? AND seq>? AND json_extract(CAST(data AS TEXT),'$.Kind') IN ('input','steer','assistant','task')`,
				t.ID, targetSeq).Scan(&handoffUnsync); err != nil {
				return domain.Thread{}, err
			}
			handoffEntryID = fmt.Sprintf("%s/handoff/%d", t.ID, maxConvSeq)
			if handoffUnsync > 0 {
				handoffOrigin = prevRT
				if t.PendingHandoffFrom != "" {
					handoffOrigin = t.PendingHandoffFrom
				}
				t.PendingHandoffFrom = handoffOrigin
			} else {
				t.PendingHandoffFrom = ""
			}
		}
	}

	if update.Model != nil {
		nextModel := strings.TrimSpace(*update.Model)
		if !switchedRuntime && update.Effort == nil && !strings.EqualFold(nextModel, previousModel) {
			if k := domain.ModelEffortKey(t.Runtime, nextModel); k != "" && t.ModelEfforts != nil {
				if mem, ok := t.ModelEfforts[k]; ok {
					t.Effort = domain.NormalizeEffortLevel(mem)
				}
			}
		}
		t.Model = nextModel
	}
	if update.Effort != nil {
		t.Effort = domain.NormalizeEffortLevel(*update.Effort)
	}
	if update.PermissionMode != nil {
		t.PermissionMode = domain.NormalizePermissionMode(*update.PermissionMode)
	}
	if update.ServiceTier != nil {
		t.ServiceTier = domain.NormalizeServiceTier(*update.ServiceTier)
	}
	if update.Orchestrator != nil {
		t.Orchestrator = domain.NormalizeOrchestratorConfig(update.Orchestrator)
	}
	modelChanged := switchedRuntime || !strings.EqualFold(t.Model, previousModel)
	if modelChanged {
		t.ContextWindow = 0
	}
	if choice := update.ContextWindow; choice != nil {
		model := t.Model
		if model == "" {
			model = update.DefaultModel
		}
		if t.Runtime != "codex" || model == "" || !strings.EqualFold(model, choice.Model) {
			return domain.Thread{}, fmt.Errorf("%w: the session model changed before the context window was saved", domain.ErrConflict)
		}
		if t.Model == "" && choice.Tokens > 0 {
			t.Model = model
		}
		t.ContextWindow = choice.Tokens
	}
	if update.Effort != nil || update.Model != nil || switchedRuntime {
		effModel := strings.TrimSpace(t.Model)
		if effModel == "" {
			effModel = strings.TrimSpace(update.DefaultModel)
		}
		if k := domain.ModelEffortKey(t.Runtime, effModel); k != "" {
			if t.ModelEfforts == nil {
				t.ModelEfforts = make(map[string]domain.EffortLevel)
			}
			t.ModelEfforts[k] = domain.NormalizeEffortLevel(t.Effort)
		}
	}
	seq, err := event(c.tx, "ThreadConfigChanged", "host", t.ID, "", t.Epoch)
	if err != nil {
		return domain.Thread{}, err
	}
	if modelChanged || t.ContextWindow != previousWindow {
		t.ContextWindowSeq = seq
	}
	if switchedRuntime && handoffEntryID != "" {
		if handoffUnsync > 0 {
			if err := saveEntry(c.tx, t.ID, domain.Entry{
				Seq:    seq,
				ID:     handoffEntryID,
				Kind:   "handoff",
				Title:  handoffOrigin + "->" + t.Runtime,
				Text:   t.Model,
				Status: "pending",
			}); err != nil {
				return domain.Thread{}, err
			}
		} else {
			if _, err := c.tx.Exec(`DELETE FROM timeline WHERE thread_id=? AND id=? AND json_extract(CAST(data AS TEXT),'$.Status')='pending'`,
				t.ID, handoffEntryID); err != nil {
				return domain.Thread{}, err
			}
		}
	}
	return t, saveThread(c.tx, t)
}

func saveThread(tx *sql.Tx, t domain.Thread) error {
	b, err := json.Marshal(t)
	if err != nil {
		return err
	}
	_, err = tx.Exec("UPDATE threads SET data=? WHERE id=?", b, t.ID)
	return err
}

func saveRun(tx *sql.Tx, r domain.Run) error {
	b, err := json.Marshal(r)
	if err != nil {
		return err
	}
	_, err = tx.Exec("UPDATE runs SET state=?,data=? WHERE id=?", r.State, b, r.ID)
	return err
}

func saveEntry(tx *sql.Tx, thread string, e domain.Entry) error {
	return put(tx, e, `INSERT INTO timeline(id,thread_id,seq,data) VALUES(?,?,?,?)
		ON CONFLICT(id) DO UPDATE SET data=excluded.data`, e.ID, thread, e.Seq)
}

func (c *Command) Enqueue(threadID, input, kind string, clearDraft bool) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, "", nil, nil)
}

func (c *Command) EnqueueWithAttachments(threadID, input, kind string, clearDraft bool, attachments []domain.Attachment) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, "", attachments, nil)
}

func (c *Command) EnqueueWithAttachmentsAndSkills(threadID, input, kind string, clearDraft bool, attachments []domain.Attachment, skills []domain.SkillInvocation) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, "", attachments, skills)
}

func (c *Command) enqueue(threadID, input, kind string, clearDraft bool, taskID string) (domain.Run, error) {
	return c.enqueueWithMedia(threadID, input, kind, clearDraft, taskID, nil, nil)
}

func (c *Command) enqueueWithMedia(threadID, input, kind string, clearDraft bool, taskID string, attachments []domain.Attachment, skills []domain.SkillInvocation) (domain.Run, error) {
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", threadID)
	if err != nil {
		return domain.Run{}, err
	}
	if t.TaskID != "" && t.TaskID != taskID {
		return domain.Run{}, fmt.Errorf("%w: task worktree is reserved for its worker and verification", domain.ErrConflict)
	}
	var queued int
	if err := c.tx.QueryRow("SELECT COUNT(*) FROM runs WHERE thread_id=? AND state='queued'", threadID).Scan(&queued); err != nil {
		return domain.Run{}, err
	}
	if queued >= 32 {
		return domain.Run{}, fmt.Errorf("%w: the session queue is full", domain.ErrConflict)
	}
	var atts []domain.Attachment
	if len(attachments) > 0 {
		atts = append([]domain.Attachment(nil), attachments...)
	}
	var sks []domain.SkillInvocation
	if len(skills) > 0 {
		sks = append([]domain.SkillInvocation(nil), skills...)
	}
	r := domain.Run{
		ID: domain.ID(), ThreadID: threadID, Input: input, Kind: kind,
		State: domain.Queued, CreatedAt: time.Now().UTC(), TaskID: taskID,
		Attachments: atts, Skills: sks,
	}
	seq, err := event(c.tx, "RunQueued", "host", threadID, r.ID, t.Epoch)
	if err != nil {
		return r, err
	}
	if err := put(c.tx, r, "INSERT INTO runs(id,thread_id,state,ordinal,data) VALUES(?,?,?,?,?)", r.ID, threadID, r.State, seq); err != nil {
		return r, err
	}
	if _, err := txExecOutbox(c.tx, r.ID, seq); err != nil {
		return r, err
	}
	if clearDraft && (t.Draft == input || strings.TrimSpace(t.Draft) == strings.TrimSpace(input)) {
		t.Draft = ""
		if err := saveThread(c.tx, t); err != nil {
			return r, err
		}
	}
	if kind == "agent" {
		// Defer writing the user's input bubble until Claim() dispatches the run,
		// so queued messages stay cleanly in the queue stack and never interleave
		// mid-stream with an active assistant response.
		return r, nil
	}
	return r, saveEntry(c.tx, threadID, domain.Entry{
		Seq: seq, ID: r.ID + "/input", RunID: r.ID, Kind: "input",
		Title: inputTitle(kind), Text: input, Attachments: atts, Skills: sks,
	})
}

func txExecOutbox(tx *sql.Tx, runID string, seq int64) (sql.Result, error) {
	return tx.Exec("INSERT INTO outbox(run_id,state,ordinal) VALUES(?,'queued',?)", runID, seq)
}

func inputTitle(kind string) string {
	switch kind {
	case "check":
		return "Verification command"
	case "review":
		return "Review evidence"
	case "browser":
		return "Browser check"
	default:
		return "User"
	}
}

func (c *Command) FileSaved(thread string) (bool, error) {
	_, err := event(c.tx, "FileSaved", "host", thread, "", 0)
	if err != nil {
		return false, err
	}
	err = c.staleTaskForThread(thread)
	return err == nil, err
}
