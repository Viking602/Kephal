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

	"akivli/internal/domain"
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
	db, err := sql.Open("sqlite", filepath.Join(dir, "akivli.sqlite"))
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
	files := []string{"migrations/001_initial.sql", "migrations/002_tasks.sql", "migrations/003_reviews.sql", "migrations/004_tools.sql"}
	if version > len(files) {
		return fmt.Errorf("database version %d requires a newer akivli", version)
	}
	if version > 0 && version < len(files) {
		dir := filepath.Join(s.dir, "backups")
		if err := os.MkdirAll(dir, 0700); err != nil {
			return err
		}
		name := filepath.Join(dir, fmt.Sprintf("akivli-schema-%d-%s.sqlite", version, time.Now().UTC().Format("20060102T150405.000000000Z")))
		if _, err := s.db.ExecContext(ctx, "VACUUM INTO ?", name); err != nil {
			return fmt.Errorf("database backup before migration: %w", err)
		}
	}
	for _, filename := range files[version:] {
		schema, err := migrations.ReadFile(filename)
		if err != nil {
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
			return err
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

const historyPage = 24

func timeline(q reader, thread string, before int64) ([]domain.Entry, bool, error) {
	if before == 0 {
		before = 1<<63 - 1
	}
	rows, err := many[domain.Entry](q, `SELECT data FROM (
		SELECT seq,data FROM timeline WHERE thread_id=? AND seq<? ORDER BY seq DESC LIMIT ?
	) ORDER BY seq`, thread, before, historyPage+1)
	if len(rows) > historyPage {
		return rows[1:], true, err
	}
	return rows, false, err
}

func (s *Store) History(thread string, before int64) ([]domain.Entry, bool, error) {
	return timeline(s.db, thread, before)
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

func (c *Command) CreateThread(thread domain.Thread) (domain.Thread, error) {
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

func (c *Command) SetThreadMode(id string, mode domain.PermissionMode) (domain.Thread, error) {
	return c.UpdateThreadConfig(id, nil, nil, &mode, nil)
}

func (c *Command) UpdateThreadConfig(id string, model *string, effort *domain.EffortLevel, mode *domain.PermissionMode, tier *domain.ServiceTier) (domain.Thread, error) {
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
	if model != nil {
		t.Model = strings.TrimSpace(*model)
	}
	if effort != nil {
		t.Effort = domain.NormalizeEffortLevel(*effort)
	}
	if mode != nil {
		t.PermissionMode = domain.NormalizePermissionMode(*mode)
	}
	if tier != nil {
		t.ServiceTier = domain.NormalizeServiceTier(*tier)
	}
	if _, err := event(c.tx, "ThreadConfigChanged", "host", t.ID, "", t.Epoch); err != nil {
		return domain.Thread{}, err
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
	return c.enqueue(threadID, input, kind, clearDraft, "")
}

func (c *Command) enqueue(threadID, input, kind string, clearDraft bool, taskID string) (domain.Run, error) {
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
	r := domain.Run{ID: domain.ID(), ThreadID: threadID, Input: input, Kind: kind, State: domain.Queued, CreatedAt: time.Now().UTC(), TaskID: taskID}
	seq, err := event(c.tx, "RunQueued", "host", threadID, r.ID, t.Epoch)
	if err != nil {
		return r, err
	}
	if err := put(c.tx, r, "INSERT INTO runs(id,thread_id,state,ordinal,data) VALUES(?,?,?,?,?)", r.ID, threadID, r.State, seq); err != nil {
		return r, err
	}
	if _, err := c.tx.Exec("INSERT INTO outbox(run_id,state,ordinal) VALUES(?,'queued',?)", r.ID, seq); err != nil {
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
	return r, saveEntry(c.tx, threadID, domain.Entry{Seq: seq, ID: r.ID + "/input", RunID: r.ID, Kind: "input", Title: inputTitle(kind), Text: input})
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
