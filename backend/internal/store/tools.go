package store

import (
	"fmt"

	"kephal/internal/domain"
)

func (c *Command) SendNote(run domain.Run, t domain.Task, target, body string) (domain.Entry, error) {
	current, err := ownedRun(c.tx, run)
	if err != nil || current.State != domain.Running {
		return domain.Entry{}, domain.ErrConflict
	}
	var n int
	if err := c.tx.QueryRow("SELECT count(*) FROM mailbox_notes WHERE task_id=?", t.ID).Scan(&n); err != nil {
		return domain.Entry{}, err
	}
	if n >= 40 {
		return domain.Entry{}, fmt.Errorf("%w: task mailbox is full", domain.ErrConflict)
	}
	id := domain.ID()
	if _, err := c.tx.Exec("INSERT INTO mailbox_notes(id,task_id,sender_thread_id,target_thread_id) VALUES(?,?,?,?)",
		id, t.ID, current.ThreadID, target); err != nil {
		return domain.Entry{}, err
	}
	seq, err := event(c.tx, "MessageReceived", "mcp", target, run.ID, run.Epoch)
	if err != nil {
		return domain.Entry{}, err
	}
	out := domain.Entry{Seq: seq, ID: id, RunID: run.ID, Kind: "task", Title: t.Title, Text: body, Status: "task_note"}
	return out, saveEntry(c.tx, target, out)
}

func (c *Command) Publish(run domain.Run, a domain.Artifact, name string) (domain.PublishedArtifact, error) {
	current, err := ownedRun(c.tx, run)
	if err != nil || current.State != domain.Running {
		return domain.PublishedArtifact{}, domain.ErrConflict
	}
	var count int
	if err := c.tx.QueryRow("SELECT count(*) FROM artifacts WHERE run_id=?", run.ID).Scan(&count); err != nil {
		return domain.PublishedArtifact{}, err
	}
	if count >= 20 {
		return domain.PublishedArtifact{}, fmt.Errorf("%w: run artifact limit reached", domain.ErrConflict)
	}
	r := domain.PublishedArtifact{ID: a.ID, ThreadID: run.ThreadID, Name: name, Digest: a.Digest}
	if err := c.tx.QueryRow(`SELECT COALESCE(MAX(revision),0)+1 FROM published_artifacts WHERE thread_id=? AND name=?`,
		r.ThreadID, name).Scan(&r.Revision); err != nil {
		return r, err
	}
	if err := put(c.tx, a, "INSERT INTO artifacts(id,run_id,data) VALUES(?,?,?)", a.ID, run.ID); err != nil {
		return r, err
	}
	if err := put(c.tx, r, "INSERT INTO published_artifacts(thread_id,name,revision,artifact_id,data) VALUES(?,?,?,?,?)",
		r.ThreadID, name, r.Revision, r.ID); err != nil {
		return r, err
	}
	_, err = event(c.tx, "ArtifactReady", "mcp", run.ThreadID, run.ID, run.Epoch)
	return r, err
}

func (s *Store) Published(thread, name string, revision int) (domain.PublishedArtifact, error) {
	return one[domain.PublishedArtifact](s.rdb, `SELECT data FROM published_artifacts
		WHERE thread_id=? AND name=? AND revision=?`, thread, name, revision)
}
