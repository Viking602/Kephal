package store

import (
	"database/sql"
	"errors"
	"fmt"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func (s *Store) Task(id string) (domain.Task, error) {
	return one[domain.Task](s.rdb, "SELECT data FROM tasks WHERE id=?", id)
}

func (c *Command) CreateTask(task domain.Task, worker, reviewer domain.Thread, input string) (domain.Task, error) {
	if _, err := c.CreateThread(worker); err != nil {
		return task, err
	}
	if reviewer.ID != "" {
		if _, err := c.CreateThread(reviewer); err != nil {
			return task, err
		}
		task.ReviewerThreadID = reviewer.ID
	}
	task.State, task.CreatedAt, task.Attempt = domain.TaskQueued, time.Now().UTC(), 1
	seq, err := event(c.tx, "TaskCreated", "host", task.SourceThreadID, "", 0)
	if err != nil {
		return task, err
	}
	if err := put(c.tx, task, "INSERT INTO tasks(id,source_thread_id,target_thread_id,worker_thread_id,ordinal,data) VALUES(?,?,?,?,?,?)",
		task.ID, task.SourceThreadID, task.TargetThreadID, task.WorkerThreadID, seq); err != nil {
		return task, err
	}
	run, err := c.enqueue(task.WorkerThreadID, input, "agent", false, task.ID)
	if err != nil {
		return task, err
	}
	task.WorkerRunID = run.ID
	if err := mailbox(c.tx, task, task.SourceThreadID, task.TargetThreadID, "task_request", task.Request); err != nil {
		return task, err
	}
	return task, saveTask(c.tx, task)
}

func saveTask(tx *sql.Tx, t domain.Task) error {
	b, err := json.Marshal(t)
	if err != nil {
		return err
	}
	_, err = tx.Exec("UPDATE tasks SET data=? WHERE id=?", b, t.ID)
	return err
}

func mailbox(tx *sql.Tx, task domain.Task, from, to, kind, body string) error {
	id := domain.ID()
	if _, err := tx.Exec("INSERT INTO messages(id,task_id,sender_thread_id,target_thread_id,kind) VALUES(?,?,?,?,?)",
		id, task.ID, from, to, kind); err != nil {
		return err
	}
	seq, err := event(tx, "MessageReceived", "host", to, "", 0)
	if err != nil {
		return err
	}
	return saveEntry(tx, to, domain.Entry{Seq: seq, ID: id, Kind: "task", Title: task.Title, Text: body, Status: kind})
}

func (c *Command) AcceptTask(id, evidence string, stale bool) (domain.Task, error) {
	task, err := one[domain.Task](c.tx, "SELECT data FROM tasks WHERE id=?", id)
	if err != nil {
		return task, err
	}
	if task.State != domain.TaskReady || task.EvidenceID == "" || task.EvidenceID != evidence {
		return task, domain.ErrConflict
	}
	if stale {
		task.State, task.Detail = domain.TaskBlocked, "The verified worktree snapshot changed. Verification is stale."
	} else {
		task.State, task.Detail = domain.TaskAccepted, ""
	}
	return task, taskChanged(c.tx, task, "", 0)
}

func (c *Command) staleTaskForThread(thread string) error {
	task, err := one[domain.Task](c.tx, "SELECT data FROM tasks WHERE worker_thread_id=?", thread)
	if errors.Is(err, domain.ErrNotFound) {
		return nil
	}
	if err != nil {
		return err
	}
	if task.State == domain.TaskReady || task.State == domain.TaskAccepted {
		task.State, task.Detail = domain.TaskBlocked, "The worktree was edited after verification."
		return taskChanged(c.tx, task, "", 0)
	}
	return nil
}

func taskChanged(tx *sql.Tx, task domain.Task, runID string, epoch int64) error {
	if _, err := event(tx, "TaskStateChanged", "host", task.WorkerThreadID, runID, epoch); err != nil {
		return err
	}
	return saveTask(tx, task)
}

func claimTask(tx *sql.Tx, r domain.Run) error {
	if r.TaskID == "" || r.Kind != "agent" {
		return nil
	}
	task, err := one[domain.Task](tx, "SELECT data FROM tasks WHERE id=?", r.TaskID)
	if err != nil {
		return err
	}
	task.State = domain.TaskImplementing
	return taskChanged(tx, task, r.ID, r.Epoch)
}

type Followup struct {
	ReviewPrompt string
	Review       *domain.Review
}

func advanceTask(tx *sql.Tx, r domain.Run, follow Followup) error {
	if r.TaskID == "" {
		return nil
	}
	task, err := one[domain.Task](tx, "SELECT data FROM tasks WHERE id=?", r.TaskID)
	if err != nil {
		if errors.Is(err, domain.ErrNotFound) {
			return nil
		}
		return err
	}
	task.Detail = r.Detail
	switch {
	case r.State == domain.NeedsReconcile:
		task.State = domain.TaskReconcile
	case r.State == domain.Cancelled || r.State == domain.Interrupted:
		task.State = domain.TaskCancelled
	case r.State != domain.Completed || r.ArtifactID == "":
		task.State = domain.TaskBlocked
		if task.Detail == "" {
			task.Detail = "The worker did not produce the required evidence."
		}
	case r.ID == task.WorkerRunID:
		task.State, task.SnapshotID, task.Detail = domain.TaskVerifying, r.ArtifactID, ""
		check, err := (&Command{tx}).enqueue(task.WorkerThreadID, task.Check, "check", false, task.ID)
		if err != nil {
			return err
		}
		task.CheckRunID = check.ID
	case r.ID == task.CheckRunID:
		task.EvidenceID = r.ArtifactID
		if task.ReviewerThreadID == "" {
			return readyTask(tx, task, r)
		}
		if follow.ReviewPrompt == "" {
			task.State = domain.TaskBlocked
			break
		}
		audit, err := (&Command{tx}).enqueue(task.ReviewerThreadID, follow.ReviewPrompt, "review", false, task.ID)
		if err != nil {
			return err
		}
		task.State, task.ReviewRunID = domain.TaskReviewing, audit.ID
	case r.ID == task.ReviewRunID && follow.Review != nil:
		return applyReview(tx, task, r, *follow.Review)
	default:
		return domain.ErrConflict
	}
	return taskChanged(tx, task, r.ID, r.Epoch)
}

func applyReview(tx *sql.Tx, task domain.Task, r domain.Run, review domain.Review) error {
	if task.ID != review.TaskID || task.Attempt != review.Attempt || task.SnapshotID != review.SnapshotID || task.EvidenceID != review.EvidenceID {
		return domain.ErrConflict
	}
	review.ArtifactID = r.ArtifactID
	if err := put(tx, review, "INSERT INTO reviews(id,task_id,run_id,attempt,data) VALUES(?,?,?,?,?)",
		review.ID, task.ID, r.ID, review.Attempt); err != nil {
		return err
	}
	task.ReviewID = review.ID
	switch review.Verdict.Decision {
	case "accepted":
		return readyTask(tx, task, r)
	case "revision_requested":
		findings, err := json.Marshal(review.Verdict.Findings)
		if err != nil {
			return err
		}
		hash := domain.Digest(findings)
		if task.Attempt >= 4 || hash == task.ReviewSignature || time.Since(task.CreatedAt) > 2*time.Hour {
			task.State, task.Detail = domain.TaskBlocked, "The review still requires changes. The revision limit or repeated-findings limit was reached."
			break
		}
		input := "Revise the current task worktree in response to the following review findings. " +
			"Preserve the original task and contract, leave the changes uncommitted, and summarize the fixes.\n\n" + string(findings)
		repair, err := (&Command{tx}).enqueue(task.WorkerThreadID, input, "agent", false, task.ID)
		if err != nil {
			return err
		}
		task.Attempt++
		task.ReviewSignature, task.WorkerRunID = hash, repair.ID
		task.CheckRunID, task.ReviewRunID = "", ""
		task.SnapshotID, task.EvidenceID = "", ""
		task.State, task.Detail = domain.TaskQueued, "Changes requested by Claude. A revision is queued."
	case "blocked":
		task.State, task.Detail = domain.TaskBlocked, "Claude blocked acceptance. Inspect the review findings."
	default:
		return domain.ErrInvalid
	}
	return taskChanged(tx, task, r.ID, r.Epoch)
}

func readyTask(tx *sql.Tx, task domain.Task, r domain.Run) error {
	task.State, task.Detail = domain.TaskReady, ""
	text := fmt.Sprintf("Verification passed for %q. Worktree session %s. Snapshot %s. Evidence %s.",
		task.Title, task.WorkerThreadID, task.SnapshotID, task.EvidenceID)
	if task.ReviewID != "" {
		text += " Claude review " + task.ReviewID + " accepted this snapshot."
	}
	if err := mailbox(tx, task, task.WorkerThreadID, task.SourceThreadID, "task_result", text); err != nil {
		return err
	}
	if task.WakeSource {
		wake := "A handoff you requested returned an implementation and verification result. " +
			"Continue the necessary changes in your own project using the frozen contract, keep changes uncommitted, " +
			"and report which integration checks you actually ran.\nTask ID: " + task.ID + "\n" + text
		if task.Contract != "" {
			wake += "\n\nFrozen contract (revision 1):\n" + task.Contract
		}
		if _, err := (&Command{tx}).enqueue(task.SourceThreadID, wake, "agent", false, ""); err != nil {
			if !errors.Is(err, domain.ErrConflict) {
				return err
			}
			task.Detail = "The result was received. The source session queue is full."
		}
	}
	return taskChanged(tx, task, r.ID, r.Epoch)
}

func (s *Store) Review(id string) (domain.Review, error) {
	return one[domain.Review](s.rdb, "SELECT data FROM reviews WHERE id=?", id)
}
