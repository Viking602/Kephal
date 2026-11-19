package domain

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"time"
)

func ID() string {
	return rand.Text()
}

func Digest(b []byte) string {
	hash := sha256.Sum256(b)
	return hex.EncodeToString(hash[:])
}

var (
	ErrNotFound = errors.New("record not found")
	ErrConflict = errors.New("state changed or an operation is already in progress")
	ErrInvalid  = errors.New("invalid input")
)

type Project struct {
	ID, Name, Path, GitRoot, Branch, BaseCommit string
	HasChanges                                  bool
}

type Thread struct {
	ID, ProjectID, Title, Runtime, Model, ProviderID string
	Worktree, Branch, BaseCommit, Draft, InstanceID  string
	Epoch                                            int64
	TaskID                                           string
	Role                                             string
	PermissionMode                                   PermissionMode `json:"PermissionMode,omitempty"`
	Effort                                           EffortLevel    `json:"Effort,omitempty"`
	ServiceTier                                      ServiceTier    `json:"ServiceTier,omitempty"`
}

type State string

const (
	Queued         State = "queued"
	Dispatching    State = "dispatching"
	Running        State = "running"
	Cancelling     State = "cancelling"
	Completed      State = "completed"
	Failed         State = "failed"
	Interrupted    State = "interrupted"
	Cancelled      State = "cancelled"
	NeedsReconcile State = "needs_reconcile"
)

type Run struct {
	ID, ThreadID, Kind, Input, ProviderID, InstanceID, Detail, ArtifactID string
	State                                                                 State
	Epoch                                                                 int64
	CreatedAt                                                             time.Time
	TaskID                                                                string
}

type Entry struct {
	Seq                                  int64
	ID, RunID, Kind, Title, Text, Status string
}

type Approval struct {
	ID, ThreadID, RunID, InstanceID, ItemID  string
	Method, Summary, Digest, State, Decision string
	Epoch                                    int64
	ExpiresAt                                time.Time
}

type Artifact struct {
	ID, RunID, Kind, Digest string
	Size                    int64
	CreatedAt               time.Time
}

type Snapshot struct {
	CutoffSeq int64
	Projects  []Project
	Threads   []Thread
	Runs      []Run
	Timeline  []Entry
	Approvals []Approval
	HasOlder  bool
	Tasks     []Task
}

type Event struct {
	Seq           int64     `json:"seq"`
	EventID       string    `json:"event_id"`
	SchemaVersion int       `json:"schema_version"`
	Kind          string    `json:"kind"`
	Source        string    `json:"source"`
	ThreadID      string    `json:"thread_id,omitempty"`
	RunID         string    `json:"run_id,omitempty"`
	Epoch         int64     `json:"execution_epoch,omitempty"`
	At            time.Time `json:"timestamp"`
}
