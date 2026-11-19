package codex

import (
	"encoding/json"
	"fmt"
	"math"
	"strings"
	"time"
	"unicode/utf8"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
)

type item struct {
	ID, Type, Text, Status                     string
	Command, Cwd, AggregatedOutput, Name, Tool string
	Server, Query                              string
	ExitCode                                   *int
	Changes                                    []struct{ Path, Diff string }
}

type notification struct {
	ThreadID, TurnID, ItemID, Delta string
	Item                            item
	Turn                            turn
	RequestID                       json.RawMessage
	TokenUsage                      struct {
		Last struct {
			TotalTokens           int64 `json:"totalTokens"`
			InputTokens           int64 `json:"inputTokens"`
			OutputTokens          int64 `json:"outputTokens"`
			ReasoningOutputTokens int64 `json:"reasoningOutputTokens"`
		} `json:"last"`
	} `json:"tokenUsage"`
}

func (r *run) handle(msg envelope) (*agent.Outcome, error) {
	if len(msg.ID) != 0 {
		return nil, r.approval(msg)
	}
	switch msg.Method {
	case "item/started", "item/completed", "item/agentMessage/delta", "item/commandExecution/outputDelta",
		"item/fileChange/outputDelta", "turn/completed", "serverRequest/resolved", "thread/tokenUsage/updated":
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
	case "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta":
		if n.ItemID == "" || n.Delta == "" {
			return nil, nil
		}
		kind := "tool"
		if msg.Method == "item/agentMessage/delta" {
			kind = "assistant"
			r.recordStreamDelta(n.Delta)
		}
		if err := r.sink.Update(agent.Update{ID: n.ItemID, Kind: kind, Text: n.Delta, Append: true}); err != nil {
			return nil, err
		}
		if kind == "assistant" {
			if err := r.maybeEmitLiveUsage(); err != nil {
				return nil, err
			}
		}
		return nil, nil
	case "item/started", "item/completed":
		if u := itemUpdate(n.Item, msg.Method == "item/completed"); u.Kind != "" {
			return nil, r.sink.Update(u)
		}
	case "thread/tokenUsage/updated":
		last := n.TokenUsage.Last
		if last.TotalTokens > 0 || last.OutputTokens > 0 || last.ReasoningOutputTokens > 0 {
			outTok := max(last.OutputTokens, last.ReasoningOutputTokens)
			estimated := false
			if outTok == 0 {
				outTok = r.estimatedOutputTokens()
				estimated = outTok > 0
			}
			elapsed := r.generationElapsed()
			tps := 0.0
			if outTok > 0 && elapsed > 0 {
				tps = float64(outTok) / elapsed.Seconds()
			}
			metrics := domain.UsageMetrics{
				TotalTokens:  last.TotalTokens,
				OutputTokens: outTok,
				InputTokens:  last.InputTokens,
				TokensPerSec: tps,
				DurationMs:   elapsed.Milliseconds(),
				ServiceTier:  r.usageTierLabel(),
				Estimated:    estimated,
			}
			r.exactUsage = true
			r.lastMetrics = metrics
			r.lastSpeedEmit = time.Now()
			return nil, r.sink.Update(agent.Update{
				ID:    "usage",
				Kind:  "usage",
				Title: "Token usage",
				Text:  domain.MarshalUsage(metrics),
			})
		}
	}
	return nil, nil
}

func (r *run) recordStreamDelta(delta string) {
	if r.firstDeltaAt.IsZero() {
		r.firstDeltaAt = time.Now()
	}
	for i := 0; i < len(delta); {
		if delta[i] < utf8.RuneSelf {
			r.asciiChars++
			i++
			continue
		}
		_, size := utf8.DecodeRuneInString(delta[i:])
		r.nonASCIIRunes++
		i += size
	}
}

func (r *run) estimatedOutputTokens() int64 {
	est := r.asciiChars/4.0 + r.nonASCIIRunes/1.5
	if est < 1 {
		return 0
	}
	return int64(math.Round(est))
}

func (r *run) generationElapsed() time.Duration {
	base := r.firstDeltaAt
	if base.IsZero() {
		base = r.startedAt
	}
	if base.IsZero() {
		return 0
	}
	d := time.Since(base)
	if d < 150*time.Millisecond {
		d = 150 * time.Millisecond
	}
	return d
}

func (r *run) usageTierLabel() string {
	if r.serviceTier == string(domain.TierFast) || r.serviceTier == string(domain.TierUltrafast) {
		return r.serviceTier
	}
	return ""
}

func (r *run) maybeEmitLiveUsage() error {
	now := time.Now()
	if !r.lastSpeedEmit.IsZero() && now.Sub(r.lastSpeedEmit) < 350*time.Millisecond {
		return nil
	}
	outTok := r.estimatedOutputTokens()
	if outTok < 4 {
		return nil
	}
	elapsed := r.generationElapsed()
	metrics := r.lastMetrics
	if !r.exactUsage || outTok > metrics.OutputTokens {
		metrics.OutputTokens = outTok
		metrics.Estimated = !r.exactUsage
	}
	if elapsed > 0 && metrics.OutputTokens > 0 {
		metrics.TokensPerSec = float64(metrics.OutputTokens) / elapsed.Seconds()
		metrics.DurationMs = elapsed.Milliseconds()
	}
	metrics.ServiceTier = r.usageTierLabel()
	r.lastMetrics = metrics
	r.lastSpeedEmit = now
	return r.sink.Update(agent.Update{
		ID:    "usage",
		Kind:  "usage",
		Title: "Token usage",
		Text:  domain.MarshalUsage(metrics),
	})
}

func (r *run) emitFinalUsage() error {
	if r.exactUsage {
		return nil
	}
	outTok := r.estimatedOutputTokens()
	if outTok == 0 {
		return nil
	}
	elapsed := r.generationElapsed()
	metrics := domain.UsageMetrics{
		OutputTokens: outTok,
		TokensPerSec: float64(outTok) / elapsed.Seconds(),
		DurationMs:   elapsed.Milliseconds(),
		ServiceTier:  r.usageTierLabel(),
		Estimated:    true,
	}
	r.lastMetrics = metrics
	return r.sink.Update(agent.Update{
		ID:    "usage",
		Kind:  "usage",
		Title: "Token usage",
		Text:  domain.MarshalUsage(metrics),
	})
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
		return agent.Result(domain.NeedsReconcile, "Unknown Codex turn status: "+t.Status)
	}
}

func itemUpdate(it item, done bool) agent.Update {
	if it.ID == "" {
		return agent.Update{}
	}
	u := agent.Update{ID: it.ID, Kind: "tool", Status: it.Status}
	if done && u.Status == "" {
		u.Status = "completed"
	}
	switch it.Type {
	case "agentMessage":
		u.Kind, u.Title, u.Text = "assistant", "Codex", it.Text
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
	case "mcpToolCall":
		u.Title = it.Server + " / " + it.Tool
	case "webSearch":
		u.Title = "Web search · " + it.Query
	case "dynamicToolCall":
		u.Title = it.Tool
	default:
		return agent.Update{}
	}
	u.Title = agent.SafeText(u.Title, 600)
	return u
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
