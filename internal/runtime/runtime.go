package runtime

import (
	"context"
	"encoding/json"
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

type Info struct {
	Name, Path, Version, Diagnostic string
	Available                       bool
	Capabilities                    map[string]Capability
	Models                          []domain.ModelInfo `json:"Models,omitempty"`
	Launch                          *LaunchPreview     `json:"Launch,omitempty"`
}

type Spec struct {
	Thread domain.Thread
	Run    domain.Run
	Tools  *ToolAccess
	Config domain.RuntimeConfig
}

type ToolAccess struct {
	Executable, DataDir, Token string
}

const ToolTokenEnv = "AKIVLI_WORKSPACE_TOKEN"

type Update struct {
	ID, Kind, Title, Text, Status string
	Append                        bool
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
