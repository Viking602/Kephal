package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"unicode/utf8"

	"kephal/internal/domain"
)

func (s *Store) Claim(ctx context.Context) (domain.Run, domain.Thread, error) {
	for range 8 {
		var r domain.Run
		var t domain.Thread
		poisonSettled := false
		err := s.write(ctx, func(tx *sql.Tx) error {
			var err error
			r, err = one[domain.Run](tx, `SELECT runs.data FROM outbox
				JOIN runs ON runs.id=outbox.run_id JOIN threads ON threads.id=runs.thread_id
				WHERE outbox.state='queued' AND runs.state='queued'
				AND NOT EXISTS(SELECT 1 FROM leases WHERE thread_id=threads.id)
				AND NOT EXISTS(SELECT 1 FROM runs active WHERE active.thread_id=threads.id AND active.state IN ('dispatching','running','cancelling','needs_reconcile'))
				AND NOT EXISTS(
					SELECT 1 FROM tasks pending JOIN runs busy ON busy.thread_id=pending.target_thread_id
					WHERE pending.worker_thread_id=threads.id AND busy.state IN ('dispatching','running','cancelling','needs_reconcile')
				)
				ORDER BY outbox.ordinal LIMIT 1`)
			if err != nil {
				return err
			}
			t, err = one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", r.ThreadID)
			if err != nil {
				return err
			}
			if r.TaskID != "" {
				var exists bool
				if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM tasks WHERE id=?)", r.TaskID).Scan(&exists); err != nil {
					return err
				}
				if !exists {
					// Quarantine orphaned task run so it never head-of-line blocks other queued threads.
					now := time.Now().UTC()
					r.State = domain.Failed
					r.Detail = "Delegated task record no longer exists."
					if r.StartedAt.IsZero() {
						r.StartedAt = now
					}
					r.FinishedAt = now
					if err := saveRun(tx, r); err != nil {
						return err
					}
					if _, err := tx.Exec("UPDATE outbox SET state='settled' WHERE run_id=?", r.ID); err != nil {
						return err
					}
					if _, err := event(tx, "RunFinished", "host", r.ThreadID, r.ID, r.Epoch); err != nil {
						return err
					}
					poisonSettled = true
					return nil
				}
			}
			t.Epoch++
			t.InstanceID = domain.ID()
			now := time.Now().UTC()
			t.StorageTier = domain.StorageTierHot
			t.LastActiveAt = now
			r.State, r.Epoch, r.InstanceID = domain.Dispatching, t.Epoch, t.InstanceID
			if r.StartedAt.IsZero() {
				r.StartedAt = now
			}
			if err := saveThread(tx, t); err != nil {
				return err
			}
			if err := saveRun(tx, r); err != nil {
				return err
			}
			if _, err := tx.Exec("INSERT INTO leases(thread_id,run_id) VALUES(?,?)", t.ID, r.ID); err != nil {
				return err
			}
			if _, err := tx.Exec("UPDATE outbox SET state='dispatching' WHERE run_id=?", r.ID); err != nil {
				return err
			}
			seq, err := event(tx, "RunDispatching", "host", t.ID, r.ID, r.Epoch)
			if err != nil {
				return err
			}
			if r.Kind == "agent" {
				e := domain.Entry{
					Seq: seq, ID: r.ID + "/input", RunID: r.ID, Kind: "input",
					Title: inputTitle(r.Kind), Text: r.Input, Attachments: r.Attachments, Skills: r.Skills, Delegations: r.Delegations,
				}
				if err := put(tx, e, `INSERT INTO timeline(id,thread_id,seq,run_id,data) VALUES(?,?,?,?,?)
					ON CONFLICT(id) DO UPDATE SET seq=excluded.seq,run_id=excluded.run_id,data=excluded.data`, e.ID, t.ID, e.Seq, e.RunID); err != nil {
					return err
				}
			}
			return claimTask(tx, r)
		})
		if err != nil {
			return domain.Run{}, domain.Thread{}, err
		}
		if poisonSettled {
			continue
		}
		return r, t, nil
	}
	return domain.Run{}, domain.Thread{}, domain.ErrNotFound
}

func (s *Store) IsLeased(threadID string) (bool, error) {
	return s.IsLeasedContext(context.Background(), threadID)
}

func (s *Store) IsLeasedContext(ctx context.Context, threadID string) (bool, error) {
	var locked bool
	err := s.rdb.QueryRowContext(ctx, "SELECT EXISTS(SELECT 1 FROM leases WHERE thread_id=?)", threadID).Scan(&locked)
	return locked, err
}

func (s *Store) Bind(ctx context.Context, expected domain.Run, providerID, model string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		r, err := ownedRun(tx, expected)
		if err != nil {
			return err
		}
		t, err := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", r.ThreadID)
		if err != nil {
			return err
		}
		if t.ProviderID != "" && t.ProviderID != providerID {
			return fmt.Errorf("%w: provider returned a different session ID", domain.ErrConflict)
		}
		if providerID != "" {
			t.ProviderID = providerID
			if t.RuntimeSessions == nil {
				t.RuntimeSessions = make(map[string]string)
			}
			t.RuntimeSessions[t.Runtime] = providerID
		}
		seq, err := event(tx, "SessionBound", t.Runtime, t.ID, r.ID, r.Epoch)
		if err != nil {
			return err
		}
		if model != "" {
			if t.Model != "" && !strings.EqualFold(model, t.Model) {
				t.ContextWindow = 0
				t.ContextWindowSeq = seq
			}
			t.Model = model
		}
		return saveThread(tx, t)
	})
}

// ResetProviderSession clears a missing native session ID for the thread's active runtime
// so the owning run can start a fresh session and replay Kephal's timeline context.
func (s *Store) ResetProviderSession(ctx context.Context, expected domain.Run, missingProviderID string) (domain.Thread, error) {
	var updated domain.Thread
	err := s.write(ctx, func(tx *sql.Tx) error {
		r, err := ownedRun(tx, expected)
		if err != nil {
			return err
		}
		t, err := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", r.ThreadID)
		if err != nil {
			return err
		}
		if missingProviderID != "" && t.ProviderID != "" && t.ProviderID != missingProviderID {
			return fmt.Errorf("%w: thread session already changed", domain.ErrConflict)
		}
		t.ProviderID = ""
		if t.RuntimeSessions != nil {
			if missingProviderID == "" || t.RuntimeSessions[t.Runtime] == missingProviderID {
				delete(t.RuntimeSessions, t.Runtime)
			}
		}
		if t.RuntimeSessionSeqs != nil {
			delete(t.RuntimeSessionSeqs, t.Runtime)
		}
		if err := saveThread(tx, t); err != nil {
			return err
		}
		updated = t
		return nil
	})
	return updated, err
}

func ownedRun(tx *sql.Tx, expected domain.Run) (domain.Run, error) {
	r, err := one[domain.Run](tx, "SELECT data FROM runs WHERE id=?", expected.ID)
	if err != nil {
		return r, err
	}
	if r.Epoch != expected.Epoch || r.InstanceID != expected.InstanceID {
		return r, domain.ErrConflict
	}
	switch r.State {
	case domain.Dispatching, domain.Running, domain.Cancelling:
		return r, nil
	default:
		return r, domain.ErrConflict
	}
}

func (s *Store) Started(ctx context.Context, expected domain.Run, turnID, source string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		r, err := ownedRun(tx, expected)
		if err != nil {
			return err
		}
		if r.State != domain.Cancelling {
			r.State = domain.Running
		}
		r.ProviderID = turnID
		if err := saveRun(tx, r); err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE outbox SET state='acknowledged' WHERE run_id=?", r.ID); err != nil {
			return err
		}
		_, err = event(tx, "RunStarted", source, r.ThreadID, r.ID, r.Epoch)
		return err
	})
}

type Update struct {
	Skills                        []domain.SkillInvocation
	Delegations                   []domain.AgentMention
	Attachments                   []domain.Attachment
	ID, Kind, Title, Text, Status string
	Append                        bool
	ExitCode                      *int
}

const (
	MaxEntryText    = 64 * 1024
	outputRingLines = 200
	outputRingBytes = 32 * 1024
)

func limitedRing(text string, fromEnd bool, maxBytes int) string {
	if len(text) <= maxBytes {
		return text
	}
	if fromEnd {
		text = text[len(text)-maxBytes:]
		for len(text) > 0 && !utf8.RuneStart(text[0]) {
			text = text[1:]
		}
		return text
	}
	text = text[:maxBytes]
	for len(text) > 0 && !utf8.ValidString(text) {
		text = text[:len(text)-1]
	}
	return text
}

func countNewlines(s string) int {
	if s == "" {
		return 0
	}
	return strings.Count(s, "\n")
}

func takeFirstLines(s string, maxLines int) string {
	if maxLines <= 0 || s == "" {
		return ""
	}
	start := 0
	for range maxLines {
		i := strings.IndexByte(s[start:], '\n')
		if i < 0 {
			return s
		}
		start += i + 1
	}
	return s[:start-1]
}

func takeLastLines(s string, maxLines int) string {
	if maxLines <= 0 || s == "" {
		return ""
	}
	end := len(s)
	for range maxLines {
		i := strings.LastIndexByte(s[:end], '\n')
		if i < 0 {
			return s
		}
		end = i
	}
	return s[end+1:]
}

func updateToolOutputRing(e *domain.Entry, text string, appendMode bool) {
	if !appendMode {
		if text == "" {
			return
		}
		e.OutputBytes = len(text)
		norm := strings.ReplaceAll(text, "\r\n", "\n")
		trimmed := strings.TrimSuffix(norm, "\n")
		if trimmed == "" {
			e.OutputLines = 0
			e.OutputHead = ""
			e.OutputTail = ""
			return
		}
		e.OutputLines = strings.Count(trimmed, "\n") + 1
		if e.OutputLines > outputRingLines*2 || len(text) > MaxEntryText {
			e.OutputHead = limitedRing(takeFirstLines(trimmed, outputRingLines), false, outputRingBytes)
			e.OutputTail = limitedRing(takeLastLines(trimmed, outputRingLines), true, outputRingBytes)
		} else {
			e.OutputHead = ""
			e.OutputTail = limitedRing(takeLastLines(trimmed, 12), true, 4096)
		}
		return
	}
	if text == "" {
		return
	}
	prevBytes := e.OutputBytes
	e.OutputBytes += len(text)
	norm := strings.ReplaceAll(text, "\r\n", "\n")
	if prevBytes == 0 {
		trimmed := strings.TrimSuffix(norm, "\n")
		if trimmed != "" {
			e.OutputLines = strings.Count(trimmed, "\n") + 1
		}
	} else {
		e.OutputLines += countNewlines(norm)
		if e.OutputLines == 0 && strings.TrimSpace(norm) != "" {
			e.OutputLines = 1
		}
	}
	// Populate OutputHead until it reaches outputRingLines (first 200 lines).
	if countNewlines(e.OutputHead) < outputRingLines && len(e.OutputHead) < outputRingBytes {
		e.OutputHead = limitedRing(takeFirstLines(e.OutputHead+norm, outputRingLines), false, outputRingBytes)
	}
	// Always keep the trailing 200 lines in OutputTail for LiveSlice & long-output folding.
	e.OutputTail = limitedRing(takeLastLines(e.OutputTail+norm, outputRingLines), true, outputRingBytes)
}

func limited(text string, fromEnd bool) string {
	if len(text) <= MaxEntryText {
		return text
	}
	if fromEnd {
		text = text[len(text)-MaxEntryText+64:]
		for !utf8.RuneStart(text[0]) {
			text = text[1:]
		}
		return "[… earlier output omitted …]\n" + text
	}
	text = text[:MaxEntryText-64]
	for !utf8.ValidString(text) {
		text = text[:len(text)-1]
	}
	return text + domain.TruncatedOutputSuffix
}

func (s *Store) Updates(ctx context.Context, expected domain.Run, source string, updates []Update) error {
	if len(updates) == 0 {
		return nil
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		r, err := ownedRun(tx, expected)
		if err != nil {
			return err
		}
		for _, u := range updates {
			if err := updateEntry(tx, r, source, u); err != nil {
				return err
			}
		}
		return nil
	})
}

func updateEntry(tx *sql.Tx, r domain.Run, source string, u Update) error {
	id := r.ID + "/" + u.ID
	e, err := one[domain.Entry](tx, "SELECT data FROM timeline WHERE id=?", id)
	if err != nil && !errors.Is(err, domain.ErrNotFound) {
		return err
	}
	kind := "ToolUpdated"
	switch {
	case u.Kind == "steer":
		kind = "RunSteered"
	case u.Kind == "assistant", u.Kind == "reasoning", u.Kind == "usage":
		kind = "TextDelta"
	case u.Kind == "plan":
		kind = "PlanUpdated"
	case u.Kind == "changes":
		kind = "TurnChanges"
	case u.Kind == "event":
		kind = "RuntimeEvent"
	case u.Kind == "diagnostic":
		kind = "Diagnostic"
	case e.Seq == 0:
		kind = "ToolStarted"
	case u.Status != "" && u.Status != "inProgress":
		kind = "ToolFinished"
	}
	seq, err := eventForEntry(tx, kind, source, r.ThreadID, r.ID, r.Epoch, &e.Seq)
	if err != nil {
		return err
	}
	now := time.Now().UTC()
	if e.Seq == 0 {
		e = domain.Entry{Seq: seq, ID: id, RunID: r.ID, Kind: u.Kind, StartedAt: now}
	}
	if len(u.Skills) > 0 {
		e.Skills = u.Skills
	}
	if len(u.Delegations) > 0 {
		e.Delegations = u.Delegations
	}
	if len(u.Attachments) > 0 {
		e.Attachments = u.Attachments
	}
	if u.Title != "" {
		e.Title = limited(u.Title, false)
	}
	if u.Status != "" {
		e.Status = u.Status
		if u.Status != "inProgress" && u.Status != "running" && e.EndedAt.IsZero() {
			e.EndedAt = now
		}
	}
	if u.ExitCode != nil {
		code := *u.ExitCode
		e.ExitCode = &code
	}
	if u.Kind == "tool" {
		updateToolOutputRing(&e, u.Text, u.Append)
	}
	if u.Append {
		e.Text = limited(e.Text+u.Text, u.Kind == "tool")
	} else if u.Text != "" {
		e.Text = limited(u.Text, false)
	}
	if e.Kind == "usage" && e.Text != "" {
		if err := upsertRunUsageTx(tx, r.ThreadID, r.ID, e.Text); err != nil {
			return err
		}
	}
	return saveEntry(tx, r.ThreadID, e)
}

func (c *Command) Steer(runID, entryID string, msg domain.Run) (domain.Run, error) {
	r, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", runID)
	if err != nil {
		return r, err
	}
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", r.ThreadID)
	if err != nil {
		return r, err
	}
	if r.State != domain.Running || r.ProviderID == "" || !domain.RuntimeSupportsSteer(t.Runtime) || r.Kind != "agent" || t.TaskID != "" {
		return r, domain.ErrConflict
	}
	if len(msg.Attachments)+len(msg.Skills)+len(msg.Delegations) > 0 && t.Runtime != "codex" {
		return r, domain.ErrConflict
	}
	err = updateEntry(c.tx, r, "host", Update{ID: entryID, Kind: "steer", Attachments: msg.Attachments, Skills: msg.Skills, Delegations: msg.Delegations, Text: msg.Input, Status: "dispatching"})
	if err != nil {
		return r, err
	}
	if len(msg.Delegations) > 0 {
		r.Delegations = append(r.Delegations, msg.Delegations...)
		if err := saveRun(c.tx, r); err != nil {
			return r, err
		}
	}
	if t.Draft == msg.Input {
		t.DraftDelegations = nil
		t.Draft = ""
		err = saveThread(c.tx, t)
	}
	return r, err
}

// SteerPeer persists a cross-session collaboration steering message into the active
// run's timeline before dispatching it to the runtime control channel so status-only
// runtime acknowledgments preserve the sender title and message body.
func (c *Command) SteerPeer(runID, entryID, title, text string) (domain.Run, error) {
	r, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", runID)
	if err != nil {
		return r, err
	}
	t, err := one[domain.Thread](c.tx, "SELECT data FROM threads WHERE id=?", r.ThreadID)
	if err != nil {
		return r, err
	}
	if r.State != domain.Running || r.ProviderID == "" || !domain.RuntimeSupportsSteer(t.Runtime) || r.Kind != "agent" || t.TaskID != "" {
		return r, domain.ErrConflict
	}
	err = updateEntry(c.tx, r, "peer", Update{ID: entryID, Kind: "steer", Title: title, Text: text, Status: "dispatching"})
	return r, err
}

func (s *Store) ActiveRun(threadID string) (domain.Run, error) {
	return one[domain.Run](s.rdb, `SELECT data FROM runs WHERE thread_id=? AND state IN ('dispatching','running','cancelling','needs_reconcile') ORDER BY ordinal DESC LIMIT 1`, threadID)
}

type PromoteResult struct {
	Mode             string
	Run              domain.Run
	SteerID          string
	Text             string
	InterruptedRunID string
}

func cancelQueuedClean(tx *sql.Tx, r domain.Run) (domain.Run, error) {
	now := time.Now().UTC()
	if r.CreatedAt.IsZero() {
		r.CreatedAt = now
	}
	if r.StartedAt.IsZero() {
		r.StartedAt = now
	}
	if r.FinishedAt.IsZero() {
		r.FinishedAt = now
	}
	r.State = domain.Cancelled
	if err := saveRun(tx, r); err != nil {
		return r, err
	}
	if _, err := tx.Exec("UPDATE outbox SET state='settled' WHERE run_id=?", r.ID); err != nil {
		return r, err
	}
	if _, err := tx.Exec("DELETE FROM timeline WHERE id=?", r.ID+"/input"); err != nil {
		return r, err
	}
	_, err := event(tx, "RunCancelled", "host", r.ThreadID, r.ID, r.Epoch)
	return r, err
}

func (c *Command) EditQueued(runID, text string) (domain.Run, error) {
	r, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", runID)
	if err != nil {
		return r, err
	}
	if r.State != domain.Queued || r.Kind != "agent" || r.TaskID != "" {
		return r, fmt.Errorf("%w: only queued user messages can be edited", domain.ErrConflict)
	}
	if strings.TrimSpace(text) == "" && len(r.Delegations) == 0 && len(r.Attachments) == 0 && len(r.Skills) == 0 {
		return r, fmt.Errorf("%w: message cannot be empty", domain.ErrInvalid)
	}
	r.Input = text
	if err := saveRun(c.tx, r); err != nil {
		return r, err
	}
	// If an older DB had an early input bubble in timeline, keep it synced.
	if e, err := one[domain.Entry](c.tx, "SELECT data FROM timeline WHERE id=?", r.ID+"/input"); err == nil {
		e.Text = text
		if err := saveEntry(c.tx, r.ThreadID, e); err != nil {
			return r, err
		}
	}
	_, err = event(c.tx, "RunUpdated", "host", r.ThreadID, r.ID, r.Epoch)
	return r, err
}

func (c *Command) PromoteToSteer(queuedRunID, activeRunID, steerEntryID string) (PromoteResult, error) {
	q, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", queuedRunID)
	if err != nil {
		return PromoteResult{}, err
	}
	if q.State != domain.Queued || q.Kind != "agent" || q.TaskID != "" {
		return PromoteResult{}, fmt.Errorf("%w: queued message is no longer pending", domain.ErrConflict)
	}
	active, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", activeRunID)
	if err != nil {
		return PromoteResult{}, err
	}
	if active.ThreadID != q.ThreadID {
		return PromoteResult{}, domain.ErrConflict
	}
	if _, err := cancelQueuedClean(c.tx, q); err != nil {
		return PromoteResult{}, err
	}
	steered, err := c.Steer(activeRunID, steerEntryID, q)
	if err != nil {
		return PromoteResult{}, err
	}
	return PromoteResult{
		Mode:    "steer",
		Run:     steered,
		SteerID: steerEntryID,
		Text:    q.Input,
	}, nil
}

func (c *Command) PromoteToFront(queuedRunID, interruptRunID string) (PromoteResult, error) {
	q, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", queuedRunID)
	if err != nil {
		return PromoteResult{}, err
	}
	if q.State != domain.Queued || q.Kind != "agent" || q.TaskID != "" {
		return PromoteResult{}, fmt.Errorf("%w: queued message is no longer pending", domain.ErrConflict)
	}
	var minOrd, curOrd int64
	if err := c.tx.QueryRow("SELECT COALESCE(MIN(ordinal),0) FROM outbox WHERE state='queued'").Scan(&minOrd); err != nil {
		return PromoteResult{}, err
	}
	if err := c.tx.QueryRow("SELECT ordinal FROM outbox WHERE run_id=?", q.ID).Scan(&curOrd); err != nil {
		return PromoteResult{}, err
	}
	if curOrd > minOrd {
		nextOrd := minOrd - 1
		if _, err := c.tx.Exec("UPDATE outbox SET ordinal=? WHERE run_id=?", nextOrd, q.ID); err != nil {
			return PromoteResult{}, err
		}
		if _, err := c.tx.Exec("UPDATE runs SET ordinal=? WHERE id=?", nextOrd, q.ID); err != nil {
			return PromoteResult{}, err
		}
	}
	res := PromoteResult{Mode: "front", Run: q, Text: q.Input}
	if interruptRunID != "" {
		active, err := one[domain.Run](c.tx, `SELECT data FROM runs WHERE id=? AND thread_id=? AND state IN ('dispatching','running','cancelling','needs_reconcile')`, interruptRunID, q.ThreadID)
		if err == nil {
			if _, err := c.Cancel(active.ID); err != nil {
				return PromoteResult{}, err
			}
			res.Mode = "interrupt_and_run"
			res.InterruptedRunID = active.ID
			return res, nil
		}
		if !errors.Is(err, domain.ErrNotFound) {
			return PromoteResult{}, err
		}
	}
	if _, err := event(c.tx, "RunUpdated", "host", q.ThreadID, q.ID, q.Epoch); err != nil {
		return PromoteResult{}, err
	}
	return res, nil
}

func (c *Command) Cancel(runID string) (domain.Run, error) {
	r, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", runID)
	if err != nil {
		return r, err
	}
	switch r.State {
	case domain.Queued:
		if r.Kind == "agent" && r.TaskID == "" {
			return cancelQueuedClean(c.tx, r)
		}
		r.State = domain.Cancelled
		return r, finish(c.tx, r, "host", nil, Followup{})
	case domain.Running, domain.Dispatching:
		r.State = domain.Cancelling
		if err := saveRun(c.tx, r); err != nil {
			return r, err
		}
		if err := invalidateApprovals(c.tx, r); err != nil {
			return r, err
		}
		_, err = event(c.tx, "RunCancelling", "host", r.ThreadID, r.ID, r.Epoch)
		return r, err
	case domain.NeedsReconcile:
		r.State = domain.Cancelled
		if r.Detail == "" {
			r.Detail = "Cancelled by user."
		}
		return r, finish(c.tx, r, "host", nil, Followup{})
	case domain.Cancelling, domain.Cancelled, domain.Interrupted:
		return r, nil
	default:
		return r, domain.ErrConflict
	}
}

func (c *Command) Reconcile(runID string) (domain.Run, error) {
	r, err := one[domain.Run](c.tx, "SELECT data FROM runs WHERE id=?", runID)
	if err != nil {
		return r, err
	}
	if r.State != domain.NeedsReconcile {
		return r, domain.ErrConflict
	}
	r.State = domain.Failed
	r.Detail = "User acknowledged the unknown outcome. The original turn was not replayed."
	return r, finish(c.tx, r, "host", nil, Followup{})
}

func (s *Store) Finish(ctx context.Context, expected domain.Run, state domain.State, source, detail string, artifact *domain.Artifact, follow Followup) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		r, err := ownedRun(tx, expected)
		if err != nil {
			return err
		}
		r.State, r.Detail = state, limited(detail, false)
		return finish(tx, r, source, artifact, follow)
	})
}

func finish(tx *sql.Tx, r domain.Run, source string, artifact *domain.Artifact, follow Followup) error {
	if artifact != nil {
		r.ArtifactID = artifact.ID
		if err := put(tx, artifact, "INSERT INTO artifacts(id,run_id,data) VALUES(?,?,?)", artifact.ID, r.ID); err != nil {
			return err
		}
		if _, err := event(tx, "ArtifactReady", source, r.ThreadID, r.ID, r.Epoch); err != nil {
			return err
		}
	}
	if r.FinishedAt.IsZero() {
		r.FinishedAt = time.Now().UTC()
	}
	if err := saveRun(tx, r); err != nil {
		return err
	}
	if err := invalidateApprovals(tx, r); err != nil {
		return err
	}
	if err := settleSteer(tx, r); err != nil {
		return err
	}
	if err := settleInFlightEntries(tx, r); err != nil {
		return err
	}
	var prevOutboxState string
	_ = tx.QueryRow("SELECT state FROM outbox WHERE run_id=?", r.ID).Scan(&prevOutboxState)
	outboxState := "settled"
	if r.State == domain.NeedsReconcile {
		outboxState = "unknown"
	} else if _, err := tx.Exec("DELETE FROM leases WHERE run_id=?", r.ID); err != nil {
		return err
	}
	if _, err := tx.Exec("UPDATE outbox SET state=? WHERE run_id=?", outboxState, r.ID); err != nil {
		return err
	}
	seq, err := event(tx, "RunFinished", source, r.ThreadID, r.ID, r.Epoch)
	if err != nil {
		return err
	}
	if err := saveEntry(tx, r.ThreadID, domain.Entry{
		Seq: seq, ID: r.ID + "/result", RunID: r.ID, Kind: "result", Text: r.Detail, Status: string(r.State),
	}); err != nil {
		return err
	}
	if r.Kind == "agent" && (r.State == domain.Completed || (r.State == domain.Interrupted && prevOutboxState == "acknowledged")) {
		if err := markRuntimeSessionSynced(tx, r.ThreadID, seq); err != nil {
			return err
		}
	}
	// Freeze settled run entries into a zstd-compressed warm chunk and mark the thread warm.
	// Never allow non-critical chunk packing errors to roll back lease release or run settlement.
	if r.State != domain.NeedsReconcile {
		packErr, txErr := runSavepoint(tx, "pack_run", func() error {
			_, _, _, err := packRunIntoChunkTx(tx, r.ThreadID, r.ID)
			return err
		})
		if txErr != nil {
			return txErr
		}
		if packErr != nil {
			slog.Warn("pack run into warm chunk failed; keeping hot timeline entries", "run", r.ID, "thread", r.ThreadID, "error", packErr)
		}
		if t, terr := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", r.ThreadID); terr == nil {
			t.LastActiveAt = r.FinishedAt
			if !t.Archived {
				t.StorageTier = domain.StorageTierWarm
			}
			if t.ProviderID != "" {
				t.NativeEvicted = false
			}
			t.HandoffSummary = ""
			if err := saveThread(tx, t); err != nil {
				return err
			}
		}
	}
	return advanceTask(tx, r, follow)
}

func runSavepoint(tx *sql.Tx, name string, run func() error) (runErr, txErr error) {
	if _, err := tx.Exec("SAVEPOINT " + name); err != nil {
		return nil, err
	}
	runErr = run()
	if runErr != nil {
		if _, err := tx.Exec("ROLLBACK TO " + name); err != nil {
			return runErr, err
		}
	}
	_, txErr = tx.Exec("RELEASE " + name)
	return runErr, txErr
}

func markRuntimeSessionSynced(tx *sql.Tx, threadID string, seq int64) error {
	t, err := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", threadID)
	if err != nil {
		return err
	}
	if t.Runtime == "" {
		return nil
	}
	if t.RuntimeSessionSeqs == nil {
		t.RuntimeSessionSeqs = make(map[string]int64)
	}
	if seq > t.RuntimeSessionSeqs[t.Runtime] {
		t.RuntimeSessionSeqs[t.Runtime] = seq
	}
	if t.ProviderID != "" {
		if t.RuntimeSessions == nil {
			t.RuntimeSessions = make(map[string]string)
		}
		t.RuntimeSessions[t.Runtime] = t.ProviderID
	}
	t.PendingHandoffFrom = ""
	if err := saveThread(tx, t); err != nil {
		return err
	}
	pending, err := many[domain.Entry](tx, `SELECT data FROM timeline WHERE thread_id=?
		AND json_extract(CAST(data AS TEXT),'$.Kind')='handoff'
		AND json_extract(CAST(data AS TEXT),'$.Status')='pending'`, threadID)
	if err != nil {
		return err
	}
	for _, e := range pending {
		e.Status = "synced"
		if err := saveEntry(tx, threadID, e); err != nil {
			return err
		}
	}
	return nil
}

func settleSteer(tx *sql.Tx, r domain.Run) error {
	rows, err := many[domain.Entry](tx, `SELECT data FROM timeline WHERE thread_id=?
		AND json_extract(CAST(data AS TEXT),'$.RunID')=?
		AND json_extract(CAST(data AS TEXT),'$.Kind')='steer'
		AND json_extract(CAST(data AS TEXT),'$.Status')='dispatching'`, r.ThreadID, r.ID)
	if err != nil {
		return err
	}
	status := "not_delivered"
	if r.State == domain.NeedsReconcile {
		status = "unknown"
	}
	for _, e := range rows {
		e.Status = status
		if err := saveEntry(tx, r.ThreadID, e); err != nil {
			return err
		}
	}
	return nil
}

func settleInFlightEntries(tx *sql.Tx, r domain.Run) error {
	rows, err := many[domain.Entry](tx, `SELECT data FROM timeline WHERE thread_id=?
		AND json_extract(CAST(data AS TEXT),'$.RunID')=?
		AND json_extract(CAST(data AS TEXT),'$.Kind') IN ('tool','reasoning','assistant')
		AND json_extract(CAST(data AS TEXT),'$.Status') IN ('inProgress','running')`, r.ThreadID, r.ID)
	if err != nil {
		return err
	}
	nextStatus := "completed"
	switch r.State {
	case domain.Interrupted, domain.Cancelled:
		nextStatus = "interrupted"
	case domain.Failed:
		nextStatus = "failed"
	}
	for _, e := range rows {
		e.Status = nextStatus
		if err := saveEntry(tx, r.ThreadID, e); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) Recover(ctx context.Context) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		runs, err := many[domain.Run](tx, "SELECT data FROM runs WHERE state IN ('dispatching','running','cancelling','needs_reconcile')")
		if err != nil {
			return err
		}
		for _, r := range runs {
			r.State = domain.Interrupted
			r.Detail = "Stopped when the application closed."
			finishErr, txErr := runSavepoint(tx, "recover_run", func() error {
				return finish(tx, r, "host", nil, Followup{})
			})
			if txErr != nil {
				return txErr
			}
			if finishErr != nil {
				slog.Warn("run recovery fell back to lease cleanup", "run", r.ID, "error", finishErr)
				if err := interruptRunTx(tx, r); err != nil {
					return err
				}
				if err := settleOutboxTx(tx, r.ID); err != nil {
					return err
				}
			}
		}
		_, err = tx.Exec("DELETE FROM leases WHERE run_id IN (SELECT id FROM runs WHERE state IN ('completed','failed','interrupted','cancelled'))")
		return err
	})
}

func (s *Store) OpenApproval(ctx context.Context, r domain.Run, a domain.Approval) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		current, err := ownedRun(tx, r)
		if err != nil {
			return err
		}
		if current.State == domain.Cancelling {
			return domain.ErrConflict
		}
		_, err = event(tx, "ApprovalRequested", "codex", r.ThreadID, r.ID, r.Epoch)
		if err != nil {
			return err
		}
		return saveApproval(tx, a)
	})
}

func saveApproval(tx *sql.Tx, a domain.Approval) error {
	return put(tx, a, `INSERT INTO approvals(id,run_id,state,data) VALUES(?,?,?,?)
		ON CONFLICT(id) DO UPDATE SET state=excluded.state,data=excluded.data`, a.ID, a.RunID, a.State)
}

func invalidateApprovals(tx *sql.Tx, r domain.Run) error {
	items, err := many[domain.Approval](tx, "SELECT data FROM approvals WHERE run_id=? AND state='pending'", r.ID)
	if err != nil {
		return err
	}
	for _, a := range items {
		a.State = "expired"
		if err := saveApproval(tx, a); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) Approval(id string) (domain.Approval, error) {
	return one[domain.Approval](s.rdb, "SELECT data FROM approvals WHERE id=?", id)
}

// ForceAbortRun guarantees that a terminated worker never leaves an orphaned thread lease
// or stuck active run state if normal Finish fails repeatedly or recovers from a panic.
func (s *Store) ForceAbortRun(ctx context.Context, runID, threadID, detail string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		r, err := one[domain.Run](tx, "SELECT data FROM runs WHERE id=?", runID)
		if err != nil && !errors.Is(err, domain.ErrNotFound) {
			return err
		}
		if err == nil {
			if threadID != "" && r.ThreadID != threadID {
				return domain.ErrConflict
			}
			switch r.State {
			case domain.Queued:
				return domain.ErrConflict
			case domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
				if detail != "" {
					r.Detail = limited(detail, false)
				}
				if err := interruptRunTx(tx, r); err != nil {
					return err
				}
			}
		}
		return settleOutboxTx(tx, runID)
	})
}

func interruptRunTx(tx *sql.Tx, r domain.Run) error {
	r.State = domain.Interrupted
	if r.FinishedAt.IsZero() {
		r.FinishedAt = time.Now().UTC()
	}
	if err := saveRun(tx, r); err != nil {
		return err
	}
	_ = invalidateApprovals(tx, r)
	_ = settleSteer(tx, r)
	_ = settleInFlightEntries(tx, r)
	_ = advanceTask(tx, r, Followup{})
	if seq, err := event(tx, "RunFinished", "host", r.ThreadID, r.ID, r.Epoch); err == nil {
		_ = saveEntry(tx, r.ThreadID, domain.Entry{
			Seq: seq, ID: r.ID + "/result", RunID: r.ID, Kind: "result", Text: r.Detail, Status: string(r.State),
		})
	}
	return nil
}

func settleOutboxTx(tx *sql.Tx, runID string) error {
	if _, err := tx.Exec("DELETE FROM leases WHERE run_id=?", runID); err != nil {
		return err
	}
	_, err := tx.Exec("UPDATE outbox SET state='settled' WHERE run_id=? AND state<>'settled'", runID)
	return err
}
func (c *Command) Decide(id, digest, decision string) (domain.Approval, error) {
	a, err := one[domain.Approval](c.tx, "SELECT data FROM approvals WHERE id=?", id)
	if err != nil {
		return a, err
	}
	if a.State != "pending" || a.Digest != digest || !time.Now().Before(a.ExpiresAt) {
		return a, domain.ErrConflict
	}
	r, err := ownedRun(c.tx, domain.Run{ID: a.RunID, Epoch: a.Epoch, InstanceID: a.InstanceID})
	if err != nil {
		return a, err
	}
	if r.State == domain.Cancelling {
		return a, domain.ErrConflict
	}
	a.State, a.Decision = "decided", decision
	_, err = event(c.tx, "ApprovalDecided", "host", a.ThreadID, a.RunID, a.Epoch)
	if err != nil {
		return a, err
	}
	return a, saveApproval(c.tx, a)
}

func (s *Store) ResolveApproval(ctx context.Context, a domain.Approval, state string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		v, err := one[domain.Approval](tx, "SELECT data FROM approvals WHERE id=?", a.ID)
		if err != nil || v.State == "resolved" || v.State == "expired" {
			return err
		}
		v.State = state
		_, err = event(tx, "ApprovalResolved", "codex", v.ThreadID, v.RunID, v.Epoch)
		if err != nil {
			return err
		}
		return saveApproval(tx, v)
	})
}

func SafeDetail(detail string) string {
	return strings.ToValidUTF8(strings.TrimSpace(detail), "�")
}
