package codex

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
)

type collabAgentState struct {
	Status  string  `json:"status"`
	Message *string `json:"message,omitempty"`
}

type item struct {
	ID, Type, Text, Status                     string
	Command, Cwd, AggregatedOutput, Name, Tool string
	Server, Query                              string
	ExitCode                                   *int
	Changes                                    []struct{ Path, Diff string }
	Summary                                    []string

	// Collab / subagent tool call fields
	Prompt            *string                     `json:"prompt,omitempty"`
	Model             *string                     `json:"model,omitempty"`
	ReasoningEffort   *string                     `json:"reasoningEffort,omitempty"`
	SenderThreadID    string                      `json:"senderThreadId,omitempty"`
	ReceiverThreadIDs []string                    `json:"receiverThreadIds,omitempty"`
	AgentsStates      map[string]collabAgentState `json:"agentsStates,omitempty"`

	// MCP & dynamic tool call payloads
	Arguments    json.RawMessage `json:"arguments,omitempty"`
	Result       json.RawMessage `json:"result,omitempty"`
	Error        json.RawMessage `json:"error,omitempty"`
	ContentItems json.RawMessage `json:"contentItems,omitempty"`
	Success      *bool           `json:"success,omitempty"`
}

type tokenUsageBucket struct {
	TotalTokens           int64 `json:"totalTokens"`
	InputTokens           int64 `json:"inputTokens"`
	OutputTokens          int64 `json:"outputTokens"`
	ReasoningOutputTokens int64 `json:"reasoningOutputTokens"`
}

type notification struct {
	ThreadID, TurnID, ItemID, Delta string
	Item                            item
	Turn                            turn
	RequestID                       json.RawMessage
	TokenUsage                      struct {
		Last  tokenUsageBucket `json:"last"`
		Total tokenUsageBucket `json:"total"`
	} `json:"tokenUsage"`
}

func (r *run) handle(msg envelope) (*agent.Outcome, error) {
	if len(msg.ID) != 0 {
		return nil, r.approval(msg)
	}
	switch msg.Method {
	case "item/started", "item/completed", "item/agentMessage/delta",
		"item/reasoning/summaryTextDelta", "item/reasoning/textDelta",
		"item/commandExecution/outputDelta", "item/fileChange/outputDelta",
		"turn/completed", "serverRequest/resolved", "thread/tokenUsage/updated":
	default:
		return nil, nil
	}
	var n notification
	if err := json.Unmarshal(msg.Params, &n); err != nil {
		return nil, fmt.Errorf("decode %s: %w", msg.Method, err)
	}
	if n.ThreadID != r.thread || (n.TurnID != "" && n.TurnID != r.turn) {
		return nil, nil
	}
	switch msg.Method {
	case "turn/completed":
		if n.Turn.ID != r.turn {
			return nil, nil
		}
		if err := r.emitFinalUsage(); err != nil {
			return nil, err
		}
		out := completion(n.Turn)
		return &out, nil
	case "serverRequest/resolved":
		for id, a := range r.pending {
			if string(a.wireID) == string(n.RequestID) {
				delete(r.pending, id)
				return nil, r.sink.ApprovalResolved(id, "resolved")
			}
		}
	case "item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta",
		"item/commandExecution/outputDelta", "item/fileChange/outputDelta":
		if n.ItemID == "" || n.Delta == "" {
			return nil, nil
		}
		u := agent.Update{ID: n.ItemID, Kind: "tool", Text: n.Delta, Append: true}
		now := time.Now()
		switch msg.Method {
		case "item/agentMessage/delta":
			u.Kind, u.Title, u.Status = "assistant", "Codex", "inProgress"
			r.speed.RecordDelta(now, n.Delta)
		case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
			u.Kind, u.Title, u.Status = "reasoning", "Thinking", "inProgress"
			r.speed.RecordDelta(now, n.Delta)
		}
		if err := r.sink.Update(u); err != nil {
			return nil, err
		}
		if (u.Kind == "assistant" || u.Kind == "reasoning") && r.speed.ShouldEmit(now) {
			if err := r.emitUsage(now); err != nil {
				return nil, err
			}
		}
		return nil, nil
	case "item/started", "item/completed":
		done := msg.Method == "item/completed"
		if isToolItemType(n.Item.Type) {
			if done {
				r.speed.ResumeGeneration(time.Now())
			} else {
				r.speed.PauseGeneration(time.Now())
			}
		}
		if u := itemUpdate(n.Item, done); u.Kind != "" {
			return nil, r.sink.Update(u)
		}
	case "thread/tokenUsage/updated":
		last := n.TokenUsage.Last
		tot := n.TokenUsage.Total
		stepOut := max(last.OutputTokens, last.ReasoningOutputTokens)
		totOut := max(tot.OutputTokens, tot.ReasoningOutputTokens)
		if last.TotalTokens > 0 || stepOut > 0 || tot.TotalTokens > 0 || totOut > 0 {
			now := time.Now()
			r.speed.RecordExactUsage(now, stepOut, last.InputTokens, last.TotalTokens, totOut, tot.TotalTokens)
			return nil, r.emitUsage(now)
		}
	}
	return nil, nil
}

func isToolItemType(t string) bool {
	switch t {
	case "commandExecution", "fileChange", "mcpToolCall", "webSearch", "dynamicToolCall", "collabAgentToolCall":
		return true
	default:
		return false
	}
}

func (r *run) emitUsage(now time.Time) error {
	m := r.speed.Snapshot(now)
	if m.OutputTokens == 0 && m.TotalTokens == 0 {
		return nil
	}
	r.speed.MarkEmitted(now, m)
	return r.sink.Update(agent.Update{
		ID:    "usage",
		Kind:  "usage",
		Title: "Token usage",
		Text:  domain.MarshalUsage(m),
	})
}

func (r *run) emitFinalUsage() error {
	return r.emitUsage(time.Now())
}

func completion(t turn) agent.Outcome {
	switch t.Status {
	case "completed":
		return agent.Result(domain.Completed, "")
	case "interrupted":
		return agent.Result(domain.Interrupted, "Codex confirmed interruption.")
	case "failed":
		detail := "Codex reported a failed turn."
		if t.Error != nil && t.Error.Message != "" {
			detail = t.Error.Message
		}
		return agent.Result(domain.Failed, detail)
	default:
		return agent.Result(domain.Failed, "Unknown Codex turn status: "+t.Status)
	}
}

func itemUpdate(it item, done bool) agent.Update {
	if it.ID == "" {
		return agent.Update{}
	}
	u := agent.Update{ID: it.ID, Kind: "tool", Status: it.Status}
	if done && u.Status == "" {
		u.Status = "completed"
	} else if !done && u.Status == "" {
		u.Status = "inProgress"
	}
	switch it.Type {
	case "agentMessage":
		u.Kind, u.Title, u.Text = "assistant", "Codex", it.Text
	case "reasoning":
		u.Kind, u.Title = "reasoning", "Thinking"
		if len(it.Summary) > 0 {
			u.Text = strings.Join(it.Summary, "\n\n")
		} else if it.Text != "" {
			u.Text = it.Text
		}
	case "commandExecution":
		u.Title = "Shell · " + it.Command
		u.Text = it.AggregatedOutput
		if it.ExitCode != nil {
			u.Status = fmt.Sprintf("%s (%d)", u.Status, *it.ExitCode)
		}
	case "fileChange":
		u.Title = "File changes"
		names := make([]string, 0, len(it.Changes))
		for _, change := range it.Changes {
			if change.Diff == "" {
				names = append(names, change.Path)
			} else {
				names = append(names, change.Path+"\n"+change.Diff)
			}
		}
		u.Text = strings.Join(names, "\n\n")
	case "collabAgentToolCall":
		tool := strings.TrimSpace(it.Tool)
		if tool == "" {
			tool = "spawnAgent"
		}
		u.Title = "collab:" + tool
		payload := map[string]any{
			"provider": "codex",
			"tool":     tool,
		}
		if it.Prompt != nil && strings.TrimSpace(*it.Prompt) != "" {
			payload["prompt"] = strings.TrimSpace(*it.Prompt)
		}
		if it.Model != nil && strings.TrimSpace(*it.Model) != "" {
			payload["model"] = strings.TrimSpace(*it.Model)
		}
		if it.ReasoningEffort != nil && strings.TrimSpace(*it.ReasoningEffort) != "" {
			payload["reasoningEffort"] = strings.TrimSpace(*it.ReasoningEffort)
		}
		if it.SenderThreadID != "" {
			payload["senderThreadId"] = it.SenderThreadID
		}
		if len(it.ReceiverThreadIDs) > 0 {
			payload["receiverThreadIds"] = it.ReceiverThreadIDs
		}
		if len(it.AgentsStates) > 0 {
			payload["agentsStates"] = it.AgentsStates
		}
		if raw, err := json.Marshal(payload); err == nil {
			u.Text = string(raw)
		}
	case "mcpToolCall":
		u.Title = it.Server + " / " + it.Tool
		u.Text = joinRawToolParts(it.Arguments, it.Result, it.Error)
	case "webSearch":
		u.Title = "Web search · " + it.Query
	case "dynamicToolCall":
		u.Title = it.Tool
		if it.Success != nil && !*it.Success && u.Status == "completed" {
			u.Status = "failed"
		}
		u.Text = joinRawToolParts(it.Arguments, it.ContentItems, it.Error)
	default:
		return agent.Update{}
	}
	u.Title = agent.SafeText(u.Title, 600)
	return u
}

func joinRawToolParts(parts ...json.RawMessage) string {
	var out []string
	for _, raw := range parts {
		s := strings.TrimSpace(string(raw))
		if s == "" || s == "null" {
			continue
		}
		out = append(out, s)
	}
	return strings.Join(out, "\n")
}

func (r *run) approval(msg envelope) error {
	if msg.Method != "item/commandExecution/requestApproval" && msg.Method != "item/fileChange/requestApproval" {
		return r.reject(msg.ID)
	}
	var p struct {
		ThreadID, TurnID, ItemID, Reason, Command, Cwd, GrantRoot string
		AvailableDecisions                                        []json.RawMessage
		NetworkApprovalContext                                    *struct{ Host, Protocol string }
	}
	if err := json.Unmarshal(msg.Params, &p); err != nil {
		return r.reject(msg.ID)
	}
	if r.cancelling || p.ThreadID != r.thread || p.TurnID != r.turn || p.ItemID == "" || len(r.pending) >= 8 {
		return r.answer(msg.ID, "decline")
	}
	summary := strings.TrimSpace(strings.Join([]string{p.Command, p.Cwd, p.GrantRoot, p.Reason}, "\n"))
	if p.NetworkApprovalContext != nil {
		summary = p.NetworkApprovalContext.Host + " (" + p.NetworkApprovalContext.Protocol + ")\n" + p.Reason
	}
	if summary == "" {
		summary = "Inspect the corresponding tool item before deciding."
	}
	canAccept := len(p.AvailableDecisions) == 0
	for _, d := range p.AvailableDecisions {
		canAccept = canAccept || string(d) == `"accept"`
	}
	if !canAccept {
		return r.answer(msg.ID, "decline")
	}
	for _, a := range r.pending {
		if string(a.wireID) == string(msg.ID) {
			return nil
		}
	}
	a := agent.ApprovalRequest{
		ID: domain.ID(), ItemID: p.ItemID, Method: msg.Method,
		Summary: agent.SafeText(summary, 3000), Digest: domain.Digest(msg.Params), ExpiresAt: time.Now().UTC().Add(2 * time.Minute),
	}
	if err := r.sink.Approval(a); err != nil {
		return r.answer(msg.ID, "decline")
	}
	r.pending[a.ID] = pendingApproval{wireID: msg.ID, expires: a.ExpiresAt, canAccept: true}
	return nil
}
