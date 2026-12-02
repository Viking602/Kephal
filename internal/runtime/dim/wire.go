package dim

import (
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"strings"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"
)

const (
	protocolVersionMax   = 4
	protocolVersionFloor = 3
	maxFrameBytes        = 16 * 1024 * 1024
)

// newUUIDv4 generates an RFC 4122 version-4 UUID string required by Dim's
// submissionId and temporary MCP bindingId boundary validators.
func newUUIDv4() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		binary.BigEndian.Uint32(b[0:4]),
		binary.BigEndian.Uint16(b[4:6]),
		binary.BigEndian.Uint16(b[6:8]),
		binary.BigEndian.Uint16(b[8:10]),
		b[10:16],
	), nil
}

// JSON-RPC 2.0 wire envelopes.

type rpcRequest struct {
	JSONRPC string `json:"jsonrpc"`
	ID      int64  `json:"id"`
	Method  string `json:"method"`
	Params  any    `json:"params"`
}

type rpcEnvelope struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data,omitempty"`
}

func (e *rpcError) Error() string {
	if e == nil {
		return ""
	}
	if appCode := e.appCode(); appCode != "" {
		return fmt.Sprintf("dim rpc error %d (%s): %s", e.Code, appCode, e.Message)
	}
	return fmt.Sprintf("dim rpc error %d: %s", e.Code, e.Message)
}

type errorData struct {
	AppError  string         `json:"appError"`
	Code      string         `json:"code"`
	ErrorCode string         `json:"errorCode"`
	Details   map[string]any `json:"details"`
}

func (e *rpcError) appCode() string {
	if e == nil || len(e.Data) == 0 {
		return ""
	}
	var d errorData
	if err := json.Unmarshal(e.Data, &d); err != nil {
		return ""
	}
	if d.AppError != "" {
		return d.AppError
	}
	if d.Code != "" {
		return d.Code
	}
	return d.ErrorCode
}

func (e *rpcError) isProtocolVersionRefused() bool {
	if e == nil {
		return false
	}
	if e.appCode() == "protocol_version" {
		return true
	}
	lower := strings.ToLower(e.Message)
	return strings.Contains(lower, "protocol_version") || strings.Contains(lower, "protocol version")
}

func (e *rpcError) isSessionNotFound() bool {
	if e == nil {
		return false
	}
	code := strings.ToLower(e.appCode())
	if strings.Contains(code, "session_not_found") || code == "session_unknown" {
		return true
	}
	lower := strings.ToLower(e.Message)
	return strings.Contains(lower, "session not found") || strings.Contains(lower, "unknown session")
}

// Handshake & Daemon control types.

type helloParams struct {
	ProtocolVersion uint32 `json:"protocolVersion"`
	ClientKind      string `json:"clientKind"`
	ClientName      string `json:"clientName,omitempty"`
}

type daemonProfile struct {
	Kind              string `json:"kind"`
	ModelConfigSha256 string `json:"modelConfigSha256,omitempty"`
}

type helloResult struct {
	InstanceID      string        `json:"instanceId"`
	ServerVersion   string        `json:"serverVersion"`
	BuildID         string        `json:"buildId,omitempty"`
	ProtocolVersion uint32        `json:"protocolVersion"`
	DaemonProfile   daemonProfile `json:"daemonProfile"`
	Features        []string      `json:"features,omitempty"`
}

// Model & Session wire structs (strictly aligned with dim-app-server deny_unknown_fields).

type modelSelectionWire struct {
	Provider string `json:"provider,omitempty"`
	ModelID  string `json:"modelId,omitempty"`
}

type modelIDWire struct {
	ProviderID string `json:"providerId"`
	ModelID    string `json:"modelId"`
}

type modelPreferenceUpdateWire struct {
	ReasoningEffort any `json:"reasoningEffort,omitempty"`
	ServiceTier     any `json:"serviceTier,omitempty"`
}

type modelPreferencesWire struct {
	ReasoningEffort string `json:"reasoningEffort,omitempty"`
	ServiceTier     string `json:"serviceTier,omitempty"`
}

type permissionPolicyWire struct {
	Preset          string   `json:"preset"`
	AllowedTools    []string `json:"allowedTools,omitempty"`
	DisallowedTools []string `json:"disallowedTools,omitempty"`
}

type startupConnectionWire struct {
	APIFormat string            `json:"apiFormat"`
	BaseURL   string            `json:"baseUrl"`
	APIKey    string            `json:"apiKey,omitempty"`
	AuthToken string            `json:"authToken,omitempty"`
	Headers   map[string]string `json:"headers,omitempty"`
}

type startupInputWire struct {
	Connection      *startupConnectionWire `json:"connection,omitempty"`
	ContextWindow   uint64                 `json:"contextWindow,omitempty"`
	MaxOutputTokens uint64                 `json:"maxOutputTokens,omitempty"`
}

type sessionCreateParams struct {
	Cwd                string                     `json:"cwd"`
	Model              *modelSelectionWire        `json:"model,omitempty"`
	ModelPreferences   *modelPreferenceUpdateWire `json:"modelPreferences,omitempty"`
	Startup            *startupInputWire          `json:"startup,omitempty"`
	SystemPrompt       *string                    `json:"systemPrompt,omitempty"`
	AppendSystemPrompt *string                    `json:"appendSystemPrompt,omitempty"`
	Tools              *[]string                  `json:"tools,omitempty"`
	PermissionPolicy   *permissionPolicyWire      `json:"permissionPolicy,omitempty"`
	AgentID            *string                    `json:"agentId,omitempty"`
	Interactive        *bool                      `json:"interactive,omitempty"`
	Origin             *string                    `json:"origin,omitempty"`
}

type sessionCreateResult struct {
	SessionID        string                `json:"sessionId"`
	Model            modelIDWire           `json:"model"`
	ModelPreferences *modelPreferencesWire `json:"modelPreferences,omitempty"`
	Sequence         uint64                `json:"sequence"`
}

type sessionAttachParams struct {
	SessionID string `json:"sessionId"`
	Display   bool   `json:"display,omitempty"`
}

type branchCursorWire struct {
	BranchID string `json:"branchId"`
	Sequence uint64 `json:"sequence"`
}

type sessionAttachResult struct {
	SessionID        string                `json:"sessionId"`
	Cwd              string                `json:"cwd"`
	Model            modelIDWire           `json:"model"`
	Running          bool                  `json:"running"`
	Sequence         uint64                `json:"sequence"`
	DefaultBranch    *branchCursorWire     `json:"defaultBranch,omitempty"`
	ModelPreferences *modelPreferencesWire `json:"modelPreferences,omitempty"`
}

type sessionIDParams struct {
	SessionID string `json:"sessionId"`
}

type sessionDeleteParams struct {
	SessionID       string `json:"sessionId"`
	RequireInactive bool   `json:"requireInactive,omitempty"`
}

type sessionStopParams struct {
	SessionID string `json:"sessionId"`
	BranchID  string `json:"branchId,omitempty"`
	Reason    string `json:"reason,omitempty"`
}

type permissionGetParams struct {
	SessionID string `json:"sessionId"`
	BranchID  string `json:"branchId"`
}

type permissionResult struct {
	Version uint64               `json:"version"`
	Policy  permissionPolicyWire `json:"policy"`
}

type permissionUpdateParams struct {
	SessionID       string               `json:"sessionId"`
	BranchID        string               `json:"branchId"`
	ExpectedVersion uint64               `json:"expectedVersion"`
	Policy          permissionPolicyWire `json:"policy"`
}

type modelUpdateParams struct {
	SessionID        string                     `json:"sessionId"`
	BranchID         string                     `json:"branchId,omitempty"`
	ProviderID       string                     `json:"providerId,omitempty"`
	ModelID          string                     `json:"modelId,omitempty"`
	ModelPreferences *modelPreferenceUpdateWire `json:"modelPreferences,omitempty"`
	Startup          *startupInputWire          `json:"startup,omitempty"`
}

type imageSourceWire struct {
	Type      string `json:"type"`
	FileID    string `json:"fileId,omitempty"`
	MediaType string `json:"mediaType"`
	Data      string `json:"data,omitempty"`
	URL       string `json:"url,omitempty"`
}

type contentBlockWire struct {
	Type   string           `json:"type"`
	Text   string           `json:"text,omitempty"`
	Source *imageSourceWire `json:"source,omitempty"`
}

type userInputWire struct {
	Content []contentBlockWire `json:"content"`
}

type sessionSubmitParams struct {
	SessionID    string         `json:"sessionId"`
	SubmissionID string         `json:"submissionId,omitempty"`
	BranchID     string         `json:"branchId,omitempty"`
	User         *userInputWire `json:"user,omitempty"`
	Mode         string         `json:"mode,omitempty"`
}

type sessionSubmitResult struct {
	Event struct {
		ID string `json:"id"`
	} `json:"event"`
}

type attachmentImportParams struct {
	SessionID string `json:"sessionId"`
	Name      string `json:"name,omitempty"`
	Path      string `json:"path"`
	Image     bool   `json:"image,omitempty"`
}

type attachmentImportResult struct {
	AttachmentID string           `json:"attachmentId"`
	Path         string           `json:"path"`
	Bytes        uint64           `json:"bytes"`
	Image        *imageSourceWire `json:"image,omitempty"`
}

// Approval & Question RPC payloads.

type approvalRespondParams struct {
	SessionID string `json:"sessionId"`
	BranchID  string `json:"branchId,omitempty"`
	RequestID string `json:"requestId"`
	Decision  string `json:"decision"`
}

type questionRespondParams struct {
	SessionID string `json:"sessionId"`
	BranchID  string `json:"branchId"`
	RequestID string `json:"requestId"`
	CallID    string `json:"callId"`
	Answers   any    `json:"answers,omitempty"`
	Declined  *bool  `json:"declined,omitempty"`
}

type pendingQuestionsParams struct {
	SessionID string          `json:"sessionId"`
	BranchID  string          `json:"branchId"`
	Through   uint64          `json:"through,omitempty"`
	After     json.RawMessage `json:"after,omitempty"`
}

type pendingQuestionBatch struct {
	EventID   string         `json:"eventId"`
	RequestID string         `json:"requestId"`
	Calls     []toolCallWire `json:"calls"`
}

type pendingQuestionsResult struct {
	Through uint64                 `json:"through"`
	Batches []pendingQuestionBatch `json:"batches"`
	Next    json.RawMessage        `json:"next"`
}

// Notification & Timeline event structs.

type rawEventWire struct {
	ID           string          `json:"id"`
	Sequence     uint64          `json:"sequence"`
	CreateAt     uint64          `json:"create_at"`
	ParentCallID string          `json:"parent_call_id,omitempty"`
	Type         string          `json:"type"`
	Name         string          `json:"name"`
	Data         json.RawMessage `json:"data"`
}

type sessionEventNoticeWire struct {
	SessionID string       `json:"sessionId"`
	BranchID  string       `json:"branchId"`
	Event     rawEventWire `json:"event"`
}

type toolProgressWire struct {
	CallID    string `json:"callId"`
	Name      string `json:"name"`
	Arguments string `json:"arguments"`
}

type retryProgressWire struct {
	Attempt     uint8  `json:"attempt"`
	MaxAttempts uint8  `json:"maxAttempts"`
	RetryAtMs   uint64 `json:"retryAtMs"`
	Kind        string `json:"kind"`
	Reason      string `json:"reason"`
}

type modelProgressNoticeWire struct {
	SessionID         string             `json:"sessionId"`
	BranchID          string             `json:"branchId"`
	TurnID            string             `json:"turnId,omitempty"`
	RequestID         string             `json:"requestId,omitempty"`
	TextPartID        string             `json:"textPartId,omitempty"`
	ThinkingPartID    string             `json:"thinkingPartId,omitempty"`
	ThinkingStartedAt uint64             `json:"thinkingStartedAt,omitempty"`
	Text              string             `json:"text"`
	TextOffset        int                `json:"textOffset"`
	Thinking          string             `json:"thinking"`
	ThinkingOffset    int                `json:"thinkingOffset"`
	Tools             []toolProgressWire `json:"tools,omitempty"`
	Retry             *retryProgressWire `json:"retry,omitempty"`
}

type approvalCallWire struct {
	Name  string         `json:"name"`
	Input map[string]any `json:"input"`
}

type approvalRequestNoticeWire struct {
	SessionID string           `json:"sessionId"`
	BranchID  string           `json:"branchId"`
	RequestID string           `json:"requestId"`
	Call      approvalCallWire `json:"call"`
	Reason    string           `json:"reason"`
}

type approvalCancelledNoticeWire struct {
	SessionID string `json:"sessionId"`
	BranchID  string `json:"branchId"`
	RequestID string `json:"requestId"`
	Reason    string `json:"reason"`
}

type approvalResolvedNoticeWire struct {
	SessionID string `json:"sessionId"`
	BranchID  string `json:"branchId"`
	RequestID string `json:"requestId"`
	Decision  string `json:"decision"`
}

type sessionNoticeWire struct {
	SessionID string          `json:"sessionId"`
	Source    string          `json:"source"`
	Kind      string          `json:"kind"`
	Data      json.RawMessage `json:"data"`
}

type sessionClosedNoticeWire struct {
	SessionID string `json:"sessionId"`
	Reason    string `json:"reason,omitempty"`
}

type turnStartDataWire struct {
	TurnID string `json:"turn_id"`
}

type turnEndDataWire struct {
	TurnID string `json:"turn_id"`
	Status string `json:"status"`
	Reason string `json:"reason,omitempty"`
	Error  string `json:"error,omitempty"`
}

type stepDataWire struct {
	TurnID    string `json:"turn_id"`
	RequestID string `json:"request_id"`
}

type deltaDataWire struct {
	TurnID    string `json:"turn_id"`
	RequestID string `json:"request_id"`
	Delta     string `json:"delta"`
}

type inputEventDataWire struct {
	InputID string `json:"input_id"`
}

type toolCallWire struct {
	ID    string         `json:"id"`
	Name  string         `json:"name"`
	Input map[string]any `json:"input"`
}

type toolUseStartDataWire struct {
	TurnID    string `json:"turn_id"`
	RequestID string `json:"request_id"`
	CallID    string `json:"call_id"`
	Name      string `json:"name"`
}

type toolUseDataWire struct {
	TurnID    string       `json:"turn_id"`
	RequestID string       `json:"request_id"`
	Call      toolCallWire `json:"call"`
}

type toolCallDataWire struct {
	TurnID    string         `json:"turn_id"`
	RequestID string         `json:"request_id"`
	Calls     []toolCallWire `json:"calls"`
}

type toolStartDataWire struct {
	TurnID      string `json:"turn_id"`
	RequestID   string `json:"request_id"`
	CallEventID string `json:"call_event_id"`
	CallID      string `json:"call_id"`
}

type toolEffectWire struct {
	Kind     string `json:"kind"`
	Path     string `json:"path,omitempty"`
	Command  string `json:"command,omitempty"`
	ExitCode *int   `json:"exitCode,omitempty"`
	Signal   string `json:"signal,omitempty"`
}

type toolResultWire struct {
	Content           json.RawMessage  `json:"content"`
	StructuredContent map[string]any   `json:"structuredContent,omitempty"`
	IsError           *bool            `json:"isError,omitempty"`
	Effects           []toolEffectWire `json:"effects,omitempty"`
}

type toolCallResultItemWire struct {
	CallID string         `json:"call_id"`
	Result toolResultWire `json:"result"`
}

type toolCompletedDataWire struct {
	TurnID      string         `json:"turn_id"`
	RequestID   string         `json:"request_id"`
	CallID      string         `json:"call_id"`
	Result      toolResultWire `json:"result"`
	CallEventID string         `json:"call_event_id"`
}

type toolResultDataWire struct {
	TurnID      string                   `json:"turn_id"`
	RequestID   string                   `json:"request_id"`
	CallEventID string                   `json:"call_event_id,omitempty"`
	Results     []toolCallResultItemWire `json:"results"`
}

type modelFailureWire struct {
	Kind         string `json:"kind"`
	Status       int    `json:"status,omitempty"`
	ProviderCode string `json:"providerCode,omitempty"`
	Reason       string `json:"reason,omitempty"`
}

type modelPresentationWire struct {
	Source        string `json:"source"`
	Reason        string `json:"reason"`
	ServerMessage string `json:"serverMessage,omitempty"`
	Action        string `json:"action,omitempty"`
}

type modelOutputEndDataWire struct {
	TurnID       string                 `json:"turn_id"`
	RequestID    string                 `json:"request_id"`
	Status       string                 `json:"status"`
	FinishReason string                 `json:"finish_reason,omitempty"`
	Error        string                 `json:"error,omitempty"`
	Reason       string                 `json:"reason,omitempty"`
	Failure      *modelFailureWire      `json:"failure,omitempty"`
	Presentation *modelPresentationWire `json:"presentation,omitempty"`
}

type usageWire struct {
	PromptTokens     float64  `json:"promptTokens"`
	CompletionTokens float64  `json:"completionTokens"`
	TotalTokens      float64  `json:"totalTokens"`
	CacheReadTokens  *float64 `json:"cacheReadTokens,omitempty"`
	CacheWriteTokens *float64 `json:"cacheWriteTokens,omitempty"`
	ReasoningTokens  *float64 `json:"reasoningTokens,omitempty"`
	Cost             *float64 `json:"cost,omitempty"`
	Currency         string   `json:"currency,omitempty"`
}

type modelUsageDataWire struct {
	TurnID    string    `json:"turn_id"`
	RequestID string    `json:"request_id"`
	Usage     usageWire `json:"usage"`
}

type contextUsageWire struct {
	ContextWindow        float64 `json:"contextWindow"`
	OutputTokens         float64 `json:"outputTokens"`
	ThresholdTokens      float64 `json:"thresholdTokens"`
	EstimatedInputTokens float64 `json:"estimatedInputTokens"`
	BaselineSource       string  `json:"baselineSource"`
}

type compactionStartDataWire struct {
	Trigger  string `json:"trigger"`
	Strategy string `json:"strategy"`
}

type compactionDataWire struct {
	Status string `json:"status"`
	Reason string `json:"reason,omitempty"`
	Error  string `json:"error,omitempty"`
}

// Provider catalog and account/quota discovery wire types.

type modelQueryParamsWire struct {
	SelectableOnly bool         `json:"selectableOnly,omitempty"`
	ProviderID     string       `json:"providerId,omitempty"`
	ModelID        string       `json:"modelId,omitempty"`
	Query          string       `json:"query,omitempty"`
	After          *modelIDWire `json:"after,omitempty"`
	Limit          uint32       `json:"limit,omitempty"`
}

type modelReasoningWire struct {
	Supported     bool     `json:"supported"`
	EffortOptions []string `json:"effortOptions,omitempty"`
}

type modelServiceTierWire struct {
	Supported bool     `json:"supported"`
	Default   string   `json:"default,omitempty"`
	Options   []string `json:"options,omitempty"`
}

type catalogCapabilitiesWire struct {
	ContextWindow   *uint64 `json:"contextWindow,omitempty"`
	MaxOutputTokens *uint64 `json:"maxOutputTokens,omitempty"`
	Reasoning       bool    `json:"reasoning"`
}

type modelMetadataWire struct {
	Description string                `json:"description,omitempty"`
	Reasoning   *modelReasoningWire   `json:"reasoning,omitempty"`
	ServiceTier *modelServiceTierWire `json:"serviceTier,omitempty"`
}

type providerModelWire struct {
	ID                string                  `json:"id"`
	Name              string                  `json:"name"`
	Capabilities      catalogCapabilitiesWire `json:"capabilities"`
	UnavailableReason string                  `json:"unavailableReason,omitempty"`
	Metadata          *modelMetadataWire      `json:"metadata,omitempty"`
}

type modelRowWire struct {
	ProviderID   string               `json:"providerId"`
	ProviderName string               `json:"providerName"`
	Model        providerModelWire    `json:"model"`
	Disabled     bool                 `json:"disabled"`
	Preferences  modelPreferencesWire `json:"preferences"`
}

type modelPageWire struct {
	Models []modelRowWire `json:"models"`
	Next   *modelIDWire   `json:"next,omitempty"`
}

type providerTargetParamsWire struct {
	ProviderID string `json:"providerId"`
}

type accountProviderDescriptorWire struct {
	ProviderID       string   `json:"providerId"`
	DisplayName      string   `json:"displayName"`
	LoginMethods     []string `json:"loginMethods"`
	DefaultDirectory string   `json:"defaultDirectory,omitempty"`
}

type accountViewWire struct {
	Issuer        string   `json:"issuer"`
	Subject       string   `json:"subject"`
	Email         string   `json:"email,omitempty"`
	Name          string   `json:"name,omitempty"`
	GrantedScopes []string `json:"grantedScopes,omitempty"`
}

type accountSnapshotWire struct {
	CredentialEpoch string           `json:"credentialEpoch"`
	Generation      uint64           `json:"generation"`
	Account         *accountViewWire `json:"account,omitempty"`
}

type accountUsagePlanWire struct {
	Name   string `json:"name,omitempty"`
	Status string `json:"status,omitempty"`
}

type accountUsageCreditsWire struct {
	UsedUnits      *uint64 `json:"usedUnits,omitempty"`
	TotalUnits     *uint64 `json:"totalUnits,omitempty"`
	RemainingUnits *uint64 `json:"remainingUnits,omitempty"`
	Unlimited      *bool   `json:"unlimited,omitempty"`
	ResetsAt       string  `json:"resetsAt,omitempty"`
}

type accountUsageWindowWire struct {
	DurationHours uint64 `json:"durationHours"`
	TokenUsed     uint64 `json:"tokenUsed"`
	TokenCap      uint64 `json:"tokenCap"`
	StartedAt     string `json:"startedAt,omitempty"`
	ExpiresAt     string `json:"expiresAt,omitempty"`
}

type accountUsageFeatureWire struct {
	Key       string  `json:"key"`
	Used      *uint64 `json:"used,omitempty"`
	Allowance *uint64 `json:"allowance,omitempty"`
	Remaining *uint64 `json:"remaining,omitempty"`
	Unit      string  `json:"unit,omitempty"`
	Unlimited *bool   `json:"unlimited,omitempty"`
	PeriodEnd string  `json:"periodEnd,omitempty"`
}

type accountUsageWire struct {
	Plan     *accountUsagePlanWire     `json:"plan,omitempty"`
	Credits  *accountUsageCreditsWire  `json:"credits,omitempty"`
	Windows  []accountUsageWindowWire  `json:"windows,omitempty"`
	Features []accountUsageFeatureWire `json:"features,omitempty"`
}

// TemporaryMcp wire types.

type tempMcpServerWire struct {
	Type    string            `json:"type,omitempty"`
	Command string            `json:"command,omitempty"`
	Args    []string          `json:"args,omitempty"`
	Env     map[string]string `json:"env,omitempty"`
	URL     string            `json:"url,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
}

type tempMcpAttachParamsWire struct {
	SessionID string                       `json:"sessionId"`
	BindingID string                       `json:"bindingId"`
	Servers   map[string]tempMcpServerWire `json:"servers"`
}

type tempMcpAddressParamsWire struct {
	SessionID string `json:"sessionId"`
	BindingID string `json:"bindingId"`
}

// AskUser parsing and response mapping (matches crates/dim-client/src/question.rs).

type dimQuestionOption struct {
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
}

type dimQuestion struct {
	ID          string              `json:"id"`
	Header      string              `json:"header,omitempty"`
	Question    string              `json:"question"`
	Options     []dimQuestionOption `json:"options"`
	MultiSelect bool                `json:"multiSelect"`
	AllowCustom bool                `json:"allowCustom"`
}

type dimQuestionAnswer struct {
	QuestionID string   `json:"questionId"`
	Selected   []string `json:"selected"`
	Custom     *string  `json:"custom,omitempty"`
}

func parseDimQuestions(rawInput map[string]any) ([]dimQuestion, bool) {
	if len(rawInput) == 0 {
		return nil, false
	}
	b, err := json.Marshal(rawInput)
	if err != nil {
		return nil, false
	}
	var payload struct {
		Questions []struct {
			ID          string              `json:"id"`
			Header      string              `json:"header"`
			Question    string              `json:"question"`
			Options     []dimQuestionOption `json:"options"`
			MultiSelect bool                `json:"multiSelect"`
			AllowCustom *bool               `json:"allowCustom"`
		} `json:"questions"`
	}
	if err := json.Unmarshal(b, &payload); err != nil {
		return nil, false
	}
	if len(payload.Questions) == 0 || len(payload.Questions) > 4 {
		return nil, false
	}
	out := make([]dimQuestion, 0, len(payload.Questions))
	seenIDs := make(map[string]struct{}, len(payload.Questions))
	for i, raw := range payload.Questions {
		id := raw.ID
		if id == "" {
			id = fmt.Sprintf("%d", i+1)
		}
		if _, dup := seenIDs[id]; dup {
			return nil, false
		}
		seenIDs[id] = struct{}{}
		if utf8.RuneCountInString(raw.Header) > 40 {
			return nil, false
		}
		if strings.TrimSpace(raw.Question) == "" {
			return nil, false
		}
		if len(raw.Options) < 2 || len(raw.Options) > 6 {
			return nil, false
		}
		seenLabels := make(map[string]struct{}, len(raw.Options))
		for _, opt := range raw.Options {
			if strings.TrimSpace(opt.Label) == "" {
				return nil, false
			}
			if _, dup := seenLabels[opt.Label]; dup {
				return nil, false
			}
			seenLabels[opt.Label] = struct{}{}
		}
		allowCustom := true
		if raw.AllowCustom != nil {
			allowCustom = *raw.AllowCustom
		}
		out = append(out, dimQuestion{
			ID:          id,
			Header:      raw.Header,
			Question:    raw.Question,
			Options:     raw.Options,
			MultiSelect: raw.MultiSelect,
			AllowCustom: allowCustom,
		})
	}
	return out, true
}

func buildVortexAskUserSummary(qs []dimQuestion) (string, error) {
	type vortexOpt struct {
		Label       string `json:"label"`
		Description string `json:"description,omitempty"`
	}
	type vortexQ struct {
		ID          string      `json:"id"`
		Header      string      `json:"header,omitempty"`
		Question    string      `json:"question"`
		IsOther     bool        `json:"isOther"`
		MultiSelect bool        `json:"multiSelect,omitempty"`
		Options     []vortexOpt `json:"options,omitempty"`
	}
	out := make([]vortexQ, 0, len(qs))
	for _, q := range qs {
		opts := make([]vortexOpt, 0, len(q.Options))
		for _, o := range q.Options {
			opts = append(opts, vortexOpt{
				Label:       o.Label,
				Description: o.Description,
			})
		}
		out = append(out, vortexQ{
			ID:          q.ID,
			Header:      q.Header,
			Question:    q.Question,
			IsOther:     q.AllowCustom,
			MultiSelect: q.MultiSelect,
			Options:     opts,
		})
	}
	b, err := json.Marshal(map[string]any{"questions": out})
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func buildQuestionRespondParams(sessionID, branchID, requestID, callID string, qs []dimQuestion, decision string) questionRespondParams {
	if branchID == "" {
		branchID = "main"
	}
	p := questionRespondParams{
		SessionID: sessionID,
		BranchID:  branchID,
		RequestID: requestID,
		CallID:    callID,
	}
	if !strings.HasPrefix(decision, "answer:") {
		declined := true
		p.Declined = &declined
		return p
	}
	raw := strings.TrimPrefix(decision, "answer:")
	var byID map[string][]string
	if err := json.Unmarshal([]byte(raw), &byID); err != nil {
		declined := true
		p.Declined = &declined
		return p
	}
	answers := make([]dimQuestionAnswer, 0, len(qs))
	for _, q := range qs {
		vals := byID[q.ID]
		optSet := make(map[string]struct{}, len(q.Options))
		for _, opt := range q.Options {
			optSet[opt.Label] = struct{}{}
		}
		selected := make([]string, 0, len(vals))
		var customParts []string
		for _, v := range vals {
			if v == "" {
				continue
			}
			if _, ok := optSet[v]; ok {
				selected = append(selected, v)
			} else if q.AllowCustom {
				customParts = append(customParts, v)
			}
		}
		ans := dimQuestionAnswer{
			QuestionID: q.ID,
			Selected:   selected,
		}
		if len(customParts) > 0 {
			joined := strings.Join(customParts, ", ")
			ans.Custom = &joined
		}
		answers = append(answers, ans)
	}
	p.Answers = answers
	return p
}

// sliceRunesFrom returns s skipping the first skip Unicode scalar values (runes).
func sliceRunesFrom(s string, skip int) string {
	if skip <= 0 || s == "" {
		return s
	}
	count := 0
	for i := range s {
		if count == skip {
			return s[i:]
		}
		count++
	}
	return ""
}
