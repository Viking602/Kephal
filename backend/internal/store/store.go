package store

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"path/filepath"
	"runtime"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"
	sqlite "modernc.org/sqlite"

	"kephal/internal/domain"
)

type sqliteConnector struct {
	path    string
	pragmas []string
}

func (c *sqliteConnector) Connect(ctx context.Context) (driver.Conn, error) {
	conn, err := (&sqlite.Driver{}).Open(c.path)
	if err != nil {
		return nil, err
	}
	if execer, ok := conn.(driver.ExecerContext); ok {
		for _, p := range c.pragmas {
			if _, perr := execer.ExecContext(ctx, p, nil); perr != nil {
				_ = conn.Close()
				return nil, perr
			}
		}
	}
	return conn, nil
}

func (c *sqliteConnector) Driver() driver.Driver { return &sqlite.Driver{} }

type Store struct {
	db           *sql.DB
	rdb          *sql.DB
	writeSem     chan struct{}
	dir          string
	mu           sync.Mutex
	changed      chan struct{}
	archives     *archiveCache
	archiveFiles sync.Map
}

func Open(ctx context.Context, dir string) (*Store, error) {
	dbPath := filepath.Join(dir, "kephal.sqlite")
	db := sql.OpenDB(&sqliteConnector{
		path: dbPath,
		pragmas: []string{
			"PRAGMA busy_timeout=10000",
			"PRAGMA foreign_keys=ON",
		},
	})
	db.SetMaxOpenConns(1)
	s := &Store{
		db:       db,
		rdb:      db,
		writeSem: make(chan struct{}, 1),
		dir:      dir,
		changed:  make(chan struct{}),
		archives: newArchiveCache(8),
	}
	if err := s.init(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	rdb := sql.OpenDB(&sqliteConnector{
		path: dbPath,
		pragmas: []string{
			"PRAGMA busy_timeout=5000",
			"PRAGMA query_only=ON",
			"PRAGMA foreign_keys=ON",
		},
	})
	readConns := max(4, min(8, runtime.NumCPU()))
	rdb.SetMaxOpenConns(readConns)
	rdb.SetMaxIdleConns(readConns)
	s.rdb = rdb
	return s, nil
}

func (s *Store) Dir() string { return s.dir }

func (s *Store) Close() error {
	if s.archives != nil {
		s.archives.Clear()
	}
	var rerr error
	if s.rdb != nil && s.rdb != s.db {
		rerr = s.rdb.Close()
	}
	werr := s.db.Close()
	if werr != nil {
		return werr
	}
	return rerr
}

// EmitEvent records a global daemon event (such as QuotaUpdated) and wakes
// connected UI event followers.
func (s *Store) EmitEvent(ctx context.Context, kind, source string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := event(tx, kind, source, "", "", 0)
		return err
	})
}

func (s *Store) Signal() <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.changed
}

func (s *Store) write(ctx context.Context, fn func(*sql.Tx) error) error {
	if s.writeSem != nil {
		select {
		case s.writeSem <- struct{}{}:
			defer func() { <-s.writeSem }()
		case <-ctx.Done():
			return ctx.Err()
		}
	}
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
	return scanOne[T](q.QueryRow(query, args...))
}

func scanOne[T any](row *sql.Row) (T, error) {
	var v T
	var b []byte
	err := row.Scan(&b)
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
	var b sql.RawBytes
	for rows.Next() {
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
	return eventForEntry(tx, kind, source, thread, run, epoch, nil)
}

func eventForEntry(tx *sql.Tx, kind, source, thread, run string, epoch int64, entrySeq *int64) (int64, error) {
	result, err := tx.Exec(`INSERT INTO events(event_id,kind,source,thread_id,run_id,epoch,at,schema_version,entry_seq)
		VALUES(?,?,?,?,?,?,?,1,?)`, domain.ID(), kind, source, thread, run, epoch, time.Now().UTC().Format(time.RFC3339Nano), entrySeq)
	if err != nil {
		return 0, err
	}
	return result.LastInsertId()
}

func (s *Store) Receipt(id, fingerprint string) (json.RawMessage, error) {
	return receipt(s.rdb, id, fingerprint)
}

func (s *Store) ReceiptContext(ctx context.Context, id, fingerprint string) (json.RawMessage, error) {
	return scanReceipt(s.rdb.QueryRowContext(ctx, "SELECT fingerprint,result FROM commands WHERE id=?", id), fingerprint)
}

func receipt(q reader, id, fingerprint string) (json.RawMessage, error) {
	return scanReceipt(q.QueryRow("SELECT fingerprint,result FROM commands WHERE id=?", id), fingerprint)
}

func scanReceipt(row *sql.Row, fingerprint string) (json.RawMessage, error) {
	var after string
	var b []byte
	err := row.Scan(&after, &b)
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
