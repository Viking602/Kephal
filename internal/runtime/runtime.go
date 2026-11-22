package runtime

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"akivli/internal/domain"
)

type Capability struct {
	State, Reason string
}

type LaunchPreview struct {
	Executable   string                `json:"executable"`
	ResolvedPath string                `json:"resolved_path,omitempty"`
	Args         []string              `json:"args"`
	CommandLine  string                `json:"command_line"`
	RPCParams    map[string]any        `json:"rpc_params,omitempty"`
	EnvKeys      []string              `json:"env_keys,omitempty"`
	Mode         domain.PermissionMode `json:"mode"`
	Error        string                `json:"error,omitempty"`
}

type AccountInfo struct {
	LoggedIn   bool   `json:"logged_in"`
	AuthMethod string `json:"auth_method,omitempty"`
	Email      string `json:"email,omitempty"`
	Plan       string `json:"plan,omitempty"`
	Workspace  string `json:"workspace,omitempty"`
	Endpoint   string `json:"endpoint,omitempty"`
}

type QuotaBucket struct {
	ID            string  `json:"id,omitempty"`
	Group         string  `json:"group,omitempty"`
	Label         string  `json:"label"`
	UsedPercent   float64 `json:"used_percent"`
	ResetsAt      int64   `json:"resets_at,omitempty"`
	WindowMinutes int     `json:"window_minutes,omitempty"`
	Description   string  `json:"description,omitempty"`
}

type QuotaInfo struct {
	Buckets      []QuotaBucket `json:"buckets,omitempty"`
	Credits      string        `json:"credits,omitempty"`
	Unlimited    bool          `json:"unlimited,omitempty"`
	ResetCredits int           `json:"reset_credits,omitempty"`
	Note         string        `json:"note,omitempty"`
	UpdatedAt    int64         `json:"updated_at,omitempty"`
}

type Info struct {
	Name, Path, Version, Diagnostic string
	Available                       bool
	LatestVersion                   string                `json:"LatestVersion,omitempty"`
	UpdateAvailable                 bool                  `json:"UpdateAvailable,omitempty"`
	Account                         *AccountInfo          `json:"Account,omitempty"`
	Quota                           *QuotaInfo            `json:"Quota,omitempty"`
	Capabilities                    map[string]Capability
	Models                          []domain.ModelInfo    `json:"Models,omitempty"`
	Commands                        []domain.AgentCommand `json:"Commands,omitempty"`
	Launch                          *LaunchPreview        `json:"Launch,omitempty"`
}

type Spec struct {
	Thread domain.Thread
	Run    domain.Run
	Tools  *ToolAccess
	Config domain.RuntimeConfig
}

// AppendAttachmentPaths includes local file references in an agent prompt.
func AppendAttachmentPaths(text string, attachments []domain.Attachment) string {
	var notes []string
	for _, att := range attachments {
		path := strings.TrimSpace(att.Path)
		if path == "" {
			continue
		}
		name := strings.TrimSpace(att.Name)
		if name == "" {
			name = filepath.Base(path)
		}
		kind := "file"
		if att.ImageMIME() != "" {
			kind = "image"
		}
		notes = append(notes, fmt.Sprintf("[Attached %s %q is saved at: %s]", kind, name, path))
	}
	if len(notes) == 0 {
		return text
	}
	if text != "" {
		return text + "\n\n" + strings.Join(notes, "\n")
	}
	return strings.Join(notes, "\n")
}

type ToolAccess struct {
	Executable, DataDir, Token string
}

const ToolTokenEnv = "AKIVLI_WORKSPACE_TOKEN"

type Update struct {
	ID, Kind, Title, Text, Status string
	Append                        bool
	ExitCode                      *int
}

type ApprovalRequest struct {
	ID, ItemID, Method, Summary, Digest string
	ExpiresAt                           time.Time
}

type Control struct {
	Kind, ID, Decision, Text string
}

type Sink interface {
	Bound(providerID, model string) error
	Started(turnID string) error
	Update(Update) error
	Approval(ApprovalRequest) error
	ApprovalResolved(id, state string) error
}

type Outcome struct {
	State      domain.State
	Detail     string
	Structured json.RawMessage
}

type Adapter interface {
	Probe(context.Context) Info
	Execute(context.Context, Spec, Sink, <-chan Control) Outcome
}

// Configurable is optionally implemented by adapters that support per-runtime
// launch settings and deterministic command previews.
type Configurable interface {
	ProbeWith(context.Context, domain.RuntimeConfig) Info
	Preview(domain.Thread, domain.RuntimeConfig) LaunchPreview
}

// SessionManager is optionally implemented by adapters that pool warm CLI
// subprocesses across turns of a thread.
type SessionManager interface {
	EvictThread(threadID string)
	Close() error
}

func SafeText(s string, max int) string {
	s = strings.ToValidUTF8(s, "")
	if len(s) > max {
		s = strings.ToValidUTF8(s[:max], "") + "…"
	}
	return s
}

func Result(state domain.State, detail string) Outcome {
	return Outcome{State: state, Detail: SafeText(detail, 1024)}
}
