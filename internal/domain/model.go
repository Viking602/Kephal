package domain

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"path/filepath"
	"strings"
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

// ProjectIcon stores an optional custom icon or monogram color for a project.
type ProjectIcon struct {
	Kind  string `json:"kind,omitempty"`  // "", "monogram", "lucide"
	Text  string `json:"text,omitempty"`  // optional custom 1-2 char monogram text
	Name  string `json:"name,omitempty"`  // lucide icon key when Kind == "lucide"
	Color string `json:"color,omitempty"` // swatch key (e.g. "rose", "blue", "emerald", ...)
}

// IsZero reports whether the icon represents the automatic default monogram.
func (ic *ProjectIcon) IsZero() bool {
	if ic == nil {
		return true
	}
	return strings.TrimSpace(ic.Kind) == "" && strings.TrimSpace(ic.Color) == "" &&
		strings.TrimSpace(ic.Name) == "" && strings.TrimSpace(ic.Text) == ""
}

// WorkspaceMode controls where new sessions for a Git project start.
type WorkspaceMode string

const (
	WorkspaceLocal    WorkspaceMode = "local"    // Current local checkout directory directly (default)
	WorkspaceWorktree WorkspaceMode = "worktree" // Isolated Git worktree per session (opt-in)
)

// NormalizeWorkspaceMode canonicalizes a workspace mode string.
func NormalizeWorkspaceMode(m WorkspaceMode) WorkspaceMode {
	switch strings.ToLower(strings.TrimSpace(string(m))) {
	case string(WorkspaceLocal):
		return WorkspaceLocal
	case string(WorkspaceWorktree):
		return WorkspaceWorktree
	default:
		return ""
	}
}

// ValidWorkspaceMode reports whether m is empty or a supported workspace mode.
func ValidWorkspaceMode(m WorkspaceMode) bool {
	switch strings.ToLower(strings.TrimSpace(string(m))) {
	case "", string(WorkspaceWorktree), string(WorkspaceLocal):
		return true
	default:
		return false
	}
}

type Project struct {
	ID, Name, Path, GitRoot, Branch, BaseCommit string
	HasChanges                                  bool
	Icon                                        *ProjectIcon  `json:"Icon,omitempty"`
	Pinned                                      bool          `json:"Pinned,omitempty"`
	Archived                                    bool          `json:"Archived,omitempty"`
	DefaultRuntime                              string        `json:"DefaultRuntime,omitempty"`
	DefaultModel                                string        `json:"DefaultModel,omitempty"`
	DefaultEffort                               EffortLevel   `json:"DefaultEffort,omitempty"`
	DefaultServiceTier                          ServiceTier   `json:"DefaultServiceTier,omitempty"`
	WorkspaceMode                               WorkspaceMode `json:"WorkspaceMode,omitempty"`
}

// HasGitBaseline reports whether the project is backed by a Git repository with at least one commit,
// which is required for isolated worktrees and baseline diffs.
func (p Project) HasGitBaseline() bool {
	return p.GitRoot != "" && p.BaseCommit != ""
}

// EffectiveWorkspaceMode resolves where new sessions in p will run.
// Sessions run in the current local checkout by default; isolated Git worktrees
// are only created when explicitly opted in via WorkspaceWorktree.
func (p Project) EffectiveWorkspaceMode() WorkspaceMode {
	if !p.HasGitBaseline() {
		return WorkspaceLocal
	}
	if NormalizeWorkspaceMode(p.WorkspaceMode) == WorkspaceWorktree {
		return WorkspaceWorktree
	}
	return WorkspaceLocal
}

const (
	StorageTierHot      = "hot"
	StorageTierWarm     = "warm"
	StorageTierArchived = "archived"

	ArchiveModeLossless  = "lossless"
	ArchiveModeCompacted = "compacted"

	RoleDAGNode          = "dag-node"
	RoleDAGNodeReadOnly  = "dag-node-readonly"
	DAGHeadlessProjectID = "__dag_headless__"
)

// IsDAGNodeRole reports whether role belongs to a headless DAG workflow node thread.
func IsDAGNodeRole(role string) bool {
	return role == RoleDAGNode || role == RoleDAGNodeReadOnly
}

// IsReadOnlyAgentRole reports whether role enforces read-only agent tool permissions.
func IsReadOnlyAgentRole(role string) bool {
	return role == "subagent-readonly" || role == RoleDAGNodeReadOnly
}

// NormalizeArchiveMode canonicalizes an archive compression mode ("lossless" or "compacted").
func NormalizeArchiveMode(mode string) string {
	switch strings.ToLower(strings.TrimSpace(mode)) {
	case ArchiveModeCompacted:
		return ArchiveModeCompacted
	default:
		return ArchiveModeLossless
	}
}

type Thread struct {
	ID, ProjectID, Title, Runtime, Model, ProviderID string
	Worktree, Branch, BaseCommit, Draft, InstanceID  string
	DraftDelegations                                 []AgentMention `json:"DraftDelegations,omitempty"`
	Epoch                                            int64
	TaskID                                           string
	Role                                             string
	PermissionMode                                   PermissionMode         `json:"PermissionMode,omitempty"`
	Effort                                           EffortLevel            `json:"Effort,omitempty"`
	ModelEfforts                                     map[string]EffortLevel `json:"ModelEfforts,omitempty"`
	ServiceTier                                      ServiceTier            `json:"ServiceTier,omitempty"`
	Orchestrator                                     *OrchestratorConfig    `json:"Orchestrator,omitempty"`
	RuntimeSessions                                  map[string]string      `json:"RuntimeSessions,omitempty"`
	RuntimeSessionSeqs                               map[string]int64       `json:"RuntimeSessionSeqs,omitempty"`
	PendingHandoffFrom                               string                 `json:"PendingHandoffFrom,omitempty"`
	ContextWindow                                    int64                  `json:"ContextWindow,omitempty"`
	ContextWindowSeq                                 int64                  `json:"ContextWindowSeq,omitempty"` // Ignore window reports recorded before this configuration change.
	WorkspaceMode                                    WorkspaceMode          `json:"WorkspaceMode,omitempty"`
	Archived                                         bool                   `json:"Archived,omitempty"`
	StorageTier                                      string                 `json:"StorageTier,omitempty"`
	LastActiveAt                                     time.Time              `json:"LastActiveAt,omitempty"`
	ArchivedAt                                       time.Time              `json:"ArchivedAt,omitempty"`
	ArchiveMode                                      string                 `json:"ArchiveMode,omitempty"`
	ArchiveBytes                                     int64                  `json:"ArchiveBytes,omitempty"`
	HandoffSummary                                   string                 `json:"HandoffSummary,omitempty"`
	NativeEvicted                                    bool                   `json:"NativeEvicted,omitempty"`
}

// ModelEffortKey returns the canonical per-session effort memory key ("<runtime>/<model>").
// Both components are trimmed and lowercased. Returns "" if either is empty.
func ModelEffortKey(runtimeID, modelID string) string {
	rt := strings.ToLower(strings.TrimSpace(runtimeID))
	m := strings.ToLower(strings.TrimSpace(modelID))
	if rt == "" || m == "" {
		return ""
	}
	return rt + "/" + m
}

// HasGitBaseline reports whether this thread has a Git commit baseline for worktree diffs and snapshots.
func (t Thread) HasGitBaseline() bool {
	return t.BaseCommit != ""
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

// Attachment is a user-supplied image or file attached to a prompt.
type Attachment struct {
	ID        string `json:"id,omitempty"`
	Name      string `json:"name,omitempty"`
	Path      string `json:"path"`
	MIMEType  string `json:"mimeType,omitempty"`
	SizeBytes int64  `json:"sizeBytes,omitempty"`
}

// ImageMIME returns the media type accepted by the runtimes' native image input.
// Older attachments with no media type can be identified by their saved extension.
func (a Attachment) ImageMIME() string {
	mime := strings.ToLower(strings.TrimSpace(a.MIMEType))
	switch mime {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		return mime
	case "":
		switch strings.ToLower(filepath.Ext(a.Path)) {
		case ".png":
			return "image/png"
		case ".jpg", ".jpeg":
			return "image/jpeg"
		case ".gif":
			return "image/gif"
		case ".webp":
			return "image/webp"
		}
	}
	return ""
}

type Run struct {
	ID, ThreadID, Kind, Input, ProviderID, InstanceID, Detail, ArtifactID string
	State                                                                 State
	Epoch                                                                 int64
	CreatedAt                                                             time.Time
	StartedAt                                                             time.Time `json:"StartedAt,omitempty"`
	FinishedAt                                                            time.Time `json:"FinishedAt,omitempty"`
	TaskID                                                                string
	Attachments                                                           []Attachment      `json:"Attachments,omitempty"`
	Skills                                                                []SkillInvocation `json:"Skills,omitempty"`
	Delegations                                                           []AgentMention    `json:"Delegations,omitempty"`
}

const TruncatedOutputSuffix = "\n[… output truncated …]"

type Entry struct {
	Seq                                  int64
	ID, RunID, Kind, Title, Text, Status string
	Attachments                          []Attachment      `json:"Attachments,omitempty"`
	Skills                               []SkillInvocation `json:"Skills,omitempty"`
	Delegations                          []AgentMention    `json:"Delegations,omitempty"`
	StartedAt                            time.Time         `json:"StartedAt,omitempty"`
	EndedAt                              time.Time         `json:"EndedAt,omitempty"`
	ExitCode                             *int              `json:"ExitCode,omitempty"`
	OutputHead                           string            `json:"OutputHead,omitempty"`
	OutputTail                           string            `json:"OutputTail,omitempty"`
	OutputLines                          int               `json:"OutputLines,omitempty"`
	OutputBytes                          int               `json:"OutputBytes,omitempty"`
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

type ThreadTimeline struct {
	Entries  []Entry `json:"Entries"`
	HasOlder bool    `json:"HasOlder"`
	Delta    bool    `json:"Delta,omitempty"`
}

type Snapshot struct {
	CutoffSeq       int64                     `json:"CutoffSeq"`
	BrowserRevision uint64                    `json:"BrowserRevision,omitempty"`
	Projects        []Project                 `json:"Projects"`
	Threads         []Thread                  `json:"Threads"`
	Runs            []Run                     `json:"Runs"`
	Timeline        []Entry                   `json:"Timeline"`
	TimelineDelta   bool                      `json:"TimelineDelta,omitempty"`
	ExtraTimelines  map[string]ThreadTimeline `json:"ExtraTimelines,omitempty"`
	Approvals       []Approval                `json:"Approvals"`
	HasOlder        bool                      `json:"HasOlder"`
	Tasks           []Task                    `json:"Tasks"`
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
