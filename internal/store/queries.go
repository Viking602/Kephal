package store

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"vortex/internal/domain"
)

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
	return s.SnapshotWithExtras(ctx, thread, nil)
}

func (s *Store) SnapshotWithExtras(ctx context.Context, thread string, extraThreads []string) (domain.Snapshot, error) {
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
	// Include timelines for every non-selected thread that is actively running or
	// explicitly reported dirty by recent events, so background sessions keep
	// streaming smoothly in memory and never bulk-dump when the user switches back.
	const maxExtraTimelines = 16
	extraSet := make(map[string]struct{}, len(extraThreads)+4)
	extraOrder := make([]string, 0, len(extraThreads)+4)
	addExtra := func(tid string) {
		if tid == "" || tid == thread || len(extraOrder) >= maxExtraTimelines {
			return
		}
		if _, exists := extraSet[tid]; exists {
			return
		}
		extraSet[tid] = struct{}{}
		extraOrder = append(extraOrder, tid)
	}
	for _, r := range out.Runs {
		switch r.State {
		case domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
			addExtra(r.ThreadID)
		}
	}
	for _, tid := range extraThreads {
		addExtra(tid)
	}
	if len(extraOrder) > 0 {
		out.ExtraTimelines = make(map[string]domain.ThreadTimeline, len(extraOrder))
		for _, tid := range extraOrder {
			entries, hasOlder, terr := timeline(tx, tid, 0)
			if terr != nil {
				return out, terr
			}
			out.ExtraTimelines[tid] = domain.ThreadTimeline{
				Entries:  entries,
				HasOlder: hasOlder,
			}
		}
	}
	// Return all pending approvals across threads so sidebar indicators stay live
	// and switching to a session with a pending question/approval renders immediately.
	out.Approvals, err = many[domain.Approval](tx, `SELECT approvals.data FROM approvals JOIN runs ON runs.id=approvals.run_id
		WHERE approvals.state='pending' ORDER BY approvals.id`)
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
