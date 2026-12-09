package store

import (
	"context"
	"database/sql"
	"errors"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func (s *Store) Events(ctx context.Context, after int64) ([]domain.Event, error) {
	rows, err := s.rdb.QueryContext(ctx, `SELECT seq,event_id,kind,source,thread_id,run_id,epoch,at,schema_version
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
	deltaPageCap      = 1000
	compactToolLimit  = 2048
	compactFieldLimit = 384
	compactOutputCap  = 1024
)

// TimelineOptions configures bounded, incremental, or compact timeline queries
// for bandwidth-constrained remote/mobile clients while preserving full PC defaults
// when zero-valued.
type TimelineOptions struct {
	Limit               int              // max entries per page (0 = default historyPage)
	MaxTurns            int              // if > 0, keep at most the newest MaxTurns distinct RunIDs
	AfterSeq            int64            // if > 0, delta sync returning only entries with seq > AfterSeq
	Compact             bool             // if true, trim oversized tool payloads while keeping metadata JSON valid
	SkipExtras          bool             // if true, do not auto-bundle ExtraTimelines of unrelated active threads
	TimelineEventsAfter int64            // if > 0, include only background timelines changed since this snapshot cutoff
	TimelineCursors     map[string]int64 // last snapshot applied to each known desktop timeline
}

func truncateUTF8Head(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	n := maxBytes
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

func truncateUTF8Tail(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	start := len(s) - maxBytes
	for start < len(s) && !utf8.RuneStart(s[start]) {
		start++
	}
	return s[start:]
}

func compactToolEntry(e domain.Entry) domain.Entry {
	if e.Kind != "tool" {
		return e
	}
	if len(e.Text) > compactToolLimit {
		trimmed := strings.TrimSpace(e.Text)
		compacted := false
		if strings.HasPrefix(trimmed, "{") {
			var obj map[string]any
			dec := json.NewDecoder(strings.NewReader(trimmed))
			if err := dec.Decode(&obj); err == nil && len(obj) > 0 {
				changed := false
				for k, v := range obj {
					if str, ok := v.(string); ok && len(str) > compactFieldLimit {
						obj[k] = truncateUTF8Head(str, compactFieldLimit) + "\n… [已折叠]"
						changed = true
					}
				}
				tail := strings.TrimSpace(trimmed[dec.InputOffset():])
				if changed || (dec.InputOffset() <= compactOutputCap && len(tail) > compactOutputCap) {
					if b, merr := json.Marshal(obj); merr == nil {
						e.Text = string(b)
						if tail != "" {
							if len(tail) > compactOutputCap {
								tail = truncateUTF8Head(tail, compactOutputCap) + "\n… [已折叠完整输出]"
							}
							e.Text += "\n" + tail
						}
						compacted = true
					}
				}
			}
		}
		if !compacted {
			e.Text = truncateUTF8Head(e.Text, compactOutputCap) + "\n… [已折叠完整输出]"
		}
	}
	if len(e.OutputHead) > compactOutputCap {
		e.OutputHead = truncateUTF8Head(e.OutputHead, compactOutputCap)
	}
	if len(e.OutputTail) > compactOutputCap {
		e.OutputTail = truncateUTF8Tail(e.OutputTail, compactOutputCap)
	}
	return e
}

// CompactEntries trims tool previews after any historical write details have
// been recovered, before sending a compact timeline to a client.
func CompactEntries(rows []domain.Entry) []domain.Entry {
	for i := range rows {
		if rows[i].Kind == "tool" {
			rows[i] = compactToolEntry(rows[i])
		}
	}
	return rows
}

func trimToRecentTurns(rows []domain.Entry, maxTurns int) []domain.Entry {
	if maxTurns <= 0 || len(rows) == 0 {
		return rows
	}
	seenRuns := make(map[string]struct{}, maxTurns)
	cutIdx := 0
	for i := len(rows) - 1; i >= 0; i-- {
		rid := rows[i].RunID
		if rid == "" {
			continue
		}
		if _, ok := seenRuns[rid]; !ok {
			if len(seenRuns) >= maxTurns {
				cutIdx = i + 1
				break
			}
			seenRuns[rid] = struct{}{}
		}
	}
	if cutIdx > 0 && cutIdx < len(rows) {
		return rows[cutIdx:]
	}
	return rows
}

func (s *Store) timeline(q reader, thread string, before int64) ([]domain.Entry, bool, error) {
	return s.timelineWithOptions(q, thread, before, TimelineOptions{})
}

func (s *Store) isThreadArchived(q reader, thread string) bool {
	if thread == "" {
		return false
	}
	var tier string
	if err := q.QueryRow("SELECT storage_tier FROM threads WHERE id=?", thread).Scan(&tier); err != nil {
		return false
	}
	return tier == domain.StorageTierArchived
}

func (s *Store) timelineWithOptions(q reader, thread string, before int64, opts TimelineOptions) ([]domain.Entry, bool, error) {
	if thread == "" {
		return []domain.Entry{}, false, nil
	}
	if s.isThreadArchived(q, thread) {
		return s.archiveTimelineWithOptions(thread, before, opts)
	}

	// Delta sync: return only entries with seq > AfterSeq across hot timeline and warm chunks.
	if opts.AfterSeq > 0 {
		hotRows, err := many[domain.Entry](q, `SELECT data FROM timeline
			WHERE thread_id=? AND seq>? ORDER BY seq LIMIT ?`, thread, opts.AfterSeq, deltaPageCap)
		if err != nil {
			return nil, false, err
		}
		chunkRows, err := loadThreadChunksAfterSeq(q, thread, opts.AfterSeq)
		if err != nil {
			return nil, false, err
		}
		rows := mergeSortedEntries(chunkRows, hotRows)
		if len(rows) > deltaPageCap {
			rows = rows[:deltaPageCap]
		}
		if opts.Compact {
			rows = CompactEntries(rows)
		}
		return rows, false, nil
	}

	if before == 0 {
		before = 1<<63 - 1
	}
	pageLimit := historyPage
	if opts.Limit > 0 && opts.Limit < historyPage {
		pageLimit = opts.Limit
	}
	// When capping by turns, fetch enough raw rows locally so a multi-tool turn stays intact
	// before trimming cleanly to the newest `MaxTurns` turns.
	queryLimit := pageLimit
	if opts.MaxTurns > 0 && queryLimit < 160 {
		queryLimit = 160
	}

	hotRows, err := many[domain.Entry](q, `SELECT data FROM timeline
		WHERE thread_id=? AND seq<? ORDER BY seq DESC LIMIT ?`, thread, before, queryLimit+1)
	if err != nil {
		return nil, false, err
	}
	slices.Reverse(hotRows)

	chunkRows, hasOlderChunks, err := loadThreadChunksBeforeSeq(q, thread, before, queryLimit+1)
	if err != nil {
		return nil, false, err
	}

	rows := mergeSortedEntries(chunkRows, hotRows)
	hadMoreRaw := len(rows) > queryLimit || hasOlderChunks
	if len(rows) > queryLimit {
		rows = rows[len(rows)-queryLimit:]
	}
	if hadMoreRaw && len(rows) > 0 {
		// Keep the oldest included RunID complete so a single turn with many tool calls
		// is never split in half (hiding the user's prompt behind "Load earlier messages").
		if oldestRun := rows[0].RunID; oldestRun != "" {
			// Skip snapping if MaxTurns will immediately drop this oldest run anyway.
			needSnap := true
			if opts.MaxTurns > 0 {
				distinctRuns := make(map[string]struct{}, opts.MaxTurns+1)
				for _, r := range rows {
					if r.RunID != "" {
						distinctRuns[r.RunID] = struct{}{}
					}
				}
				if len(distinctRuns) > opts.MaxTurns {
					needSnap = false
				}
			}
			if needSnap {
				extraHot, err := many[domain.Entry](q, `SELECT data FROM timeline
					WHERE thread_id=? AND seq<? AND coalesce(run_id,json_extract(data,'$.RunID'))=?
					ORDER BY seq DESC LIMIT ?`, thread, rows[0].Seq, oldestRun, historyRunSnapCap)
				if err != nil {
					return nil, false, err
				}
				slices.Reverse(extraHot)
				var extraChunk []domain.Entry
				if chunks, cerr := loadRunChunkRows(q, thread, oldestRun); cerr == nil && len(chunks) > 0 {
					for _, ch := range chunks {
						decoded, derr := decodeChunkPayload(ch.Codec, ch.Payload)
						if derr != nil {
							return nil, false, derr
						}
						for _, e := range decoded {
							if e.Seq < rows[0].Seq {
								extraChunk = append(extraChunk, e)
							}
						}
					}
				} else if cerr != nil {
					return nil, false, cerr
				}
				extra := mergeSortedEntries(extraChunk, extraHot)
				if len(extra) > historyRunSnapCap {
					extra = extra[len(extra)-historyRunSnapCap:]
				}
				if len(extra) > 0 {
					rows = append(extra, rows...)
				}
			}
		}
	}

	trimmedByTurns := false
	if opts.MaxTurns > 0 {
		prevLen := len(rows)
		rows = trimToRecentTurns(rows, opts.MaxTurns)
		trimmedByTurns = len(rows) < prevLen
	}

	if opts.Compact {
		rows = CompactEntries(rows)
	}

	if len(rows) == 0 {
		return rows, false, nil
	}
	if !hadMoreRaw && !trimmedByTurns {
		return rows, false, nil
	}
	older, err := hasOlderTimelineTx(q, thread, rows[0].Seq)
	if err != nil {
		return nil, false, err
	}
	return rows, older, nil
}

func (s *Store) History(thread string, before int64) ([]domain.Entry, bool, error) {
	return s.timeline(s.rdb, thread, before)
}

func (s *Store) HistoryWithOptions(thread string, before int64, opts TimelineOptions) ([]domain.Entry, bool, error) {
	return s.timelineWithOptions(s.rdb, thread, before, opts)
}

func (s *Store) TimelineEntry(thread, entryID string) (domain.Entry, error) {
	var (
		e   domain.Entry
		err error
	)
	if thread != "" {
		e, err = one[domain.Entry](s.rdb, "SELECT data FROM timeline WHERE thread_id=? AND id=?", thread, entryID)
	} else {
		e, err = one[domain.Entry](s.rdb, "SELECT data FROM timeline WHERE id=?", entryID)
	}
	if err == nil {
		return hydrateEntry(e), nil
	}
	if !errors.Is(err, domain.ErrNotFound) {
		return domain.Entry{}, err
	}
	if e, cerr := lookupEntryInChunksTx(s.rdb, thread, entryID); cerr == nil {
		return hydrateEntry(e), nil
	} else if !errors.Is(cerr, domain.ErrNotFound) {
		return domain.Entry{}, cerr
	}
	if thread != "" && s.isThreadArchived(s.rdb, thread) {
		return s.archiveTimelineEntry(thread, entryID)
	}
	return domain.Entry{}, domain.ErrNotFound
}

func (s *Store) ThreadTimeline(thread string) ([]domain.Entry, error) {
	if s.isThreadArchived(s.rdb, thread) {
		return s.archiveAllEntries(thread)
	}
	hotRows, err := many[domain.Entry](s.rdb, "SELECT data FROM timeline WHERE thread_id=? ORDER BY seq", thread)
	if err != nil {
		return nil, err
	}
	chunkRows, err := loadAllThreadChunks(s.rdb, thread)
	if err != nil {
		return nil, err
	}
	return mergeSortedEntries(chunkRows, hotRows), nil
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
		if r.State == domain.Cancelled && needStart && needEnd && !r.CreatedAt.IsZero() {
			r.StartedAt = r.CreatedAt
			r.FinishedAt = r.CreatedAt
			continue
		}
		rows, err := q.Query(`SELECT kind, at FROM events WHERE run_id=? AND kind IN ('RunDispatching','RunFinished','RunCancelled') ORDER BY seq`, r.ID)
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
			} else if (kind == "RunFinished" || kind == "RunCancelled") && isTerminal && r.FinishedAt.IsZero() {
				r.FinishedAt = ts
			}
		}
		_ = rows.Close()
		if r.StartedAt.IsZero() && !r.CreatedAt.IsZero() {
			r.StartedAt = r.CreatedAt
		}
		if isTerminal && r.FinishedAt.IsZero() && !r.StartedAt.IsZero() {
			r.FinishedAt = r.StartedAt
		}
	}
}

func (s *Store) Snapshot(ctx context.Context, thread string) (domain.Snapshot, error) {
	return s.SnapshotWithOptions(ctx, thread, nil, TimelineOptions{})
}

func (s *Store) SnapshotWithExtras(ctx context.Context, thread string, extraThreads []string) (domain.Snapshot, error) {
	return s.SnapshotWithOptions(ctx, thread, extraThreads, TimelineOptions{})
}

func (s *Store) SnapshotWithOptions(ctx context.Context, thread string, extraThreads []string, opts TimelineOptions) (domain.Snapshot, error) {
	var out domain.Snapshot
	tx, err := s.rdb.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return out, err
	}
	defer tx.Rollback()
	if err := tx.QueryRowContext(ctx, "SELECT COALESCE(MAX(seq),0) FROM events").Scan(&out.CutoffSeq); err != nil {
		return out, err
	}
	out.Projects, err = many[domain.Project](tx, "SELECT data FROM projects WHERE id!=? ORDER BY path", domain.DAGHeadlessProjectID)
	if err != nil {
		return out, err
	}
	out.Threads, err = many[domain.Thread](tx, `SELECT CASE WHEN id=? THEN data ELSE
		json_remove(CAST(data AS TEXT),'$.Draft') END FROM threads
		WHERE id=? OR COALESCE(json_extract(CAST(data AS TEXT),'$.Role'),'') NOT IN ('dag-node','dag-node-readonly')
		ORDER BY ordinal DESC`, thread, thread)
	if err != nil {
		return out, err
	}
	archivedSet := make(map[string]bool)
	for _, th := range out.Threads {
		if th.StorageTier == domain.StorageTierArchived {
			archivedSet[th.ID] = true
		}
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
	if thread != "" && !archivedSet[thread] {
		foreground, err := s.snapshotTimeline(tx, thread, out.CutoffSeq, opts)
		if err != nil {
			return out, err
		}
		out.Timeline, out.HasOlder, out.TimelineDelta = foreground.Entries, foreground.HasOlder, foreground.Delta
	} else if thread == "" {
		out.Timeline = []domain.Entry{}
	}
	// Include active background timelines on initial load, and only changed ones on subsequent refreshes.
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
	if !opts.SkipExtras && opts.TimelineEventsAfter > 0 {
		threads, err := changedTimelineThreads(tx, thread, opts.TimelineEventsAfter, maxExtraTimelines)
		if err != nil {
			return out, err
		}
		for _, tid := range threads {
			addExtra(tid)
		}
	} else if !opts.SkipExtras {
		for _, r := range out.Runs {
			switch r.State {
			case domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
				addExtra(r.ThreadID)
			}
		}
	}
	for _, tid := range extraThreads {
		addExtra(tid)
	}
	extraOpts := opts
	extraOpts.AfterSeq = 0
	var archivedExtras []string
	if len(extraOrder) > 0 {
		out.ExtraTimelines = make(map[string]domain.ThreadTimeline, len(extraOrder))
		for _, tid := range extraOrder {
			if archivedSet[tid] {
				archivedExtras = append(archivedExtras, tid)
				continue
			}
			tl, terr := s.snapshotTimeline(tx, tid, out.CutoffSeq, extraOpts)
			if terr != nil {
				return out, terr
			}
			out.ExtraTimelines[tid] = tl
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
	if err := tx.Commit(); err != nil {
		return out, err
	}
	// Read seekable .karc archives outside the SQLite read transaction so disk/zstd I/O
	// never holds a database connection.
	if thread != "" && archivedSet[thread] {
		entries, older, aerr := s.archiveTimelineWithOptions(thread, 0, opts)
		if aerr != nil {
			return out, aerr
		}
		out.Timeline, out.HasOlder, out.TimelineDelta = entries, older, false
	}
	for _, tid := range archivedExtras {
		entries, older, aerr := s.archiveTimelineWithOptions(tid, 0, extraOpts)
		if aerr != nil {
			return out, aerr
		}
		out.ExtraTimelines[tid] = domain.ThreadTimeline{Entries: entries, HasOlder: older}
	}
	return out, nil
}

func (s *Store) snapshotTimeline(tx *sql.Tx, thread string, cutoff int64, opts TimelineOptions) (domain.ThreadTimeline, error) {
	after := opts.TimelineCursors[thread]
	if thread != "" && after > 0 && after <= cutoff && cutoff-after <= deltaPageCap && opts.AfterSeq == 0 && opts.MaxTurns == 0 && opts.Limit == 0 {
		entries, delta, err := changedTimelineEntries(tx, thread, after)
		if err != nil {
			return domain.ThreadTimeline{}, err
		}
		if delta {
			if opts.Compact {
				entries = CompactEntries(entries)
			}
			return domain.ThreadTimeline{Entries: entries, Delta: true}, nil
		}
	}
	entries, older, err := s.timelineWithOptions(tx, thread, 0, opts)
	return domain.ThreadTimeline{Entries: entries, HasOlder: older}, err
}

// Runtime updates keep the original entry sequence even as stdout, reasoning or
// usage changes. Read each changed entry once inside the snapshot transaction.
// Lifecycle and untracked events can also remove or rewrite multiple entries.
func changedTimelineEntries(tx *sql.Tx, thread string, after int64) ([]domain.Entry, bool, error) {
	var full bool
	err := tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM events WHERE seq>? AND (thread_id=? OR thread_id='')
		AND entry_seq IS NULL AND kind NOT IN ('DraftSaved','QuotaUpdated'))`, after, thread).Scan(&full)
	if err != nil || full {
		return nil, false, err
	}
	entries, err := many[domain.Entry](tx, `SELECT data FROM timeline WHERE thread_id=? AND seq IN (
		SELECT CASE WHEN entry_seq=0 THEN seq ELSE entry_seq END FROM events WHERE seq>? AND thread_id=?
	) ORDER BY seq`, thread, after, thread)
	return hydrateEntries(entries), true, err
}

func changedTimelineThreads(tx *sql.Tx, selected string, after int64, limit int) ([]string, error) {
	// The snapshot and this query share a transaction, so updates committed
	// between the event poll and snapshot request still reach background views.
	rows, err := tx.Query(`SELECT thread_id FROM events WHERE seq>? AND thread_id<>'' AND thread_id<>? AND kind<>'DraftSaved'
		GROUP BY thread_id ORDER BY MAX(seq) DESC LIMIT ?`, after, selected, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var threads []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		threads = append(threads, id)
	}
	return threads, rows.Err()
}

func (s *Store) Project(id string) (domain.Project, error) {
	return one[domain.Project](s.rdb, "SELECT data FROM projects WHERE id=?", id)
}

func (s *Store) Thread(id string) (domain.Thread, error) {
	return one[domain.Thread](s.rdb, "SELECT data FROM threads WHERE id=?", id)
}

func (s *Store) Run(id string) (domain.Run, error) {
	return s.RunContext(context.Background(), id)
}

func (s *Store) RunContext(ctx context.Context, id string) (domain.Run, error) {
	return scanOne[domain.Run](s.rdb.QueryRowContext(ctx, "SELECT data FROM runs WHERE id=?", id))
}

func (s *Store) Artifact(id string) (domain.Artifact, error) {
	return one[domain.Artifact](s.rdb, "SELECT data FROM artifacts WHERE id=?", id)
}
