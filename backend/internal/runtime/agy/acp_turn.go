package agy

import (
	"bytes"
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

// acpApprovalTTL bounds how long an AGY permission request waits for a decision.
const acpApprovalTTL = 5 * time.Minute

const (
	agyModelCatalogUnavailableMsg = "AGY failed to load its available model catalog from the server (likely a temporary network issue). Please retry."
	agyVerificationRequiredMsg    = "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser."
)

// modelCatalogUnavailableError signals that the AGY ACP process failed to load its server-side
// model catalog (typically due to a transient loadCodeAssist network failure). Failing fast
// here avoids sending session/prompt into a degraded process that would stall and emit
// "failed to construct executor: unknown model key MODEL_PLACEHOLDER_...".
type modelCatalogUnavailableError struct {
	cause error
}

func (e modelCatalogUnavailableError) Error() string { return agyModelCatalogUnavailableMsg }
func (e modelCatalogUnavailableError) Unwrap() error { return e.cause }

type acpPermOption struct {
	OptionID string `json:"optionId"`
	Name     string `json:"name"`
	Kind     string `json:"kind"`
}

type acpPending struct {
	wireID  json.RawMessage
	kind    string // "" / "permission" | "question"
	options []acpPermOption
	expires time.Time
}

type acpTool struct {
	name, title, kind, status string
	input, output, errText    string
	exitCode                  *int
}

// acpTurn maps one session/prompt round-trip onto Kephal timeline updates.
type acpTurn struct {
	conn  *acpConn
	spec  agent.Spec
	sink  agent.Sink
	speed *agent.SpeedTracker

	model                string
	openKind             string // "assistant" | "reasoning" while a text entry is streaming
	openID               string
	seq                  int
	tools                map[string]*acpTool
	toolOrder            []string
	planToolIDs          map[string]bool
	subagents            *acpSubagentTracker
	pending              map[string]acpPending
	cancelling           bool
	sawUpdate            bool
	ctxUsed              int64
	ctxSize              int64
	heldWarningRaw       string // buffered "\n⚠ ...\n" assistant chunk until confirmed terminal or followed by real text
	heldWarningMsg       string // cleaned error text extracted from heldWarningRaw
	heldWarningRetryable bool
}

func newACPTurn(conn *acpConn, spec agent.Spec, sink agent.Sink) *acpTurn {
	sid := ""
	if conn != nil {
		sid = conn.sessionID
	}
	return &acpTurn{
		conn:        conn,
		spec:        spec,
		sink:        sink,
		speed:       agent.NewSpeedTracker(time.Now(), ""),
		tools:       make(map[string]*acpTool, 8),
		planToolIDs: make(map[string]bool, 4),
		subagents:   newACPSubagentTracker(sid, spec),
		pending:     make(map[string]acpPending, 2),
	}
}

func (t *acpTurn) diag(key, msg string) {
	b, _ := json.Marshal(map[string]any{"message": msg})
	_ = t.sink.Update(agent.Update{ID: "acp-" + key, Kind: "diagnostic", Title: "warning", Status: "warning", Text: string(b)})
}

// configure applies model, thinking level and mode with session/set_config_option. Unknown
// values are reported as warnings instead of failing the turn, except when the ACP process
// failed to load its model catalog at all (in which case we fail fast so Kephal can evict
// the degraded process and retry cleanly).
func (t *acpTurn) configure(ctx context.Context, d acpDesired) error {
	st := t.conn.snapshot()
	if model := d.Model; model != "" {
		if len(st.modelOptions) > 0 && !st.modelOptions[model] {
			if base, eff, ok := splitAGYVariantID(model); ok && st.modelOptions[base] {
				model = base
				if d.Effort == "" && !d.Orchestrator {
					d.Effort = eff
				}
			}
		}
		switch {
		case st.model == model:
		case len(st.modelOptions) > 0 && !st.modelOptions[model]:
			t.diag("model", fmt.Sprintf("AGY does not offer model %q; continuing with %q.", model, st.model))
		default:
			if err := t.setOption(ctx, "model", model, d); err != nil {
				return err
			}
		}
	}
	st = t.conn.snapshot()
	if st.modelCatalogUnavailable() {
		return modelCatalogUnavailableError{}
	}
	if d.Effort != "" && len(st.thoughtOptions) > 0 {
		if lvl := pickThoughtLevel(d.Effort, st.thoughtOptions); lvl != "" && lvl != st.thought {
			if err := t.setOption(ctx, "thought_level", lvl, d); err != nil {
				return err
			}
		}
	}
	st = t.conn.snapshot()
	modeTarget := d.Mode
	if domain.IsReadOnlyAgentRole(t.spec.Thread.Role) && modeTarget != "" && len(st.modeOptions) > 0 && !st.modeOptions[modeTarget] {
		if st.modeOptions["default"] {
			modeTarget = "default"
		} else {
			modeTarget = ""
		}
	}
	if modeTarget != "" && st.mode != modeTarget && (len(st.modeOptions) == 0 || st.modeOptions[modeTarget]) {
		if err := t.setOption(ctx, "mode", modeTarget, d); err != nil {
			return err
		}
	}
	t.model = t.conn.snapshot().model
	if t.model == "" {
		t.model = d.Model
	}
	return nil
}

// setOption returns an error when the connection is gone or when the AGY server's model
// catalog could not be loaded; otherwise rejected values become warnings so a stale model
// or mode never blocks the user's message.
func (t *acpTurn) setOption(ctx context.Context, id, value string, d acpDesired) error {
	callCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	sid := t.conn.sessionID
	raw, err := t.conn.callRaw(callCtx, "session/set_config_option", map[string]any{"sessionId": sid, "configId": id, "value": value})
	if err == nil {
		var r struct {
			ConfigOptions json.RawMessage `json:"configOptions"`
		}
		if json.Unmarshal(raw, &r) == nil {
			t.conn.applyConfigOptions(r.ConfigOptions)
		}
		return nil
	}
	if isMethodNotFound(err) {
		// Older ACP servers: fall back to the dedicated setters.
		switch id {
		case "mode":
			err = t.conn.call(callCtx, "session/set_mode", map[string]any{"sessionId": sid, "modeId": value}, nil)
			if err == nil {
				t.conn.mu.Lock()
				t.conn.state.mode = value
				t.conn.mu.Unlock()
			}
		case "model", "thought_level":
			model, lvl := value, string(d.Effort)
			if id == "thought_level" {
				model, lvl = t.conn.snapshot().model, value
			}
			variant := model
			if lvl != "" && !d.Orchestrator {
				variant = model + "-" + lvl
			}
			err = t.conn.call(callCtx, "session/set_model", map[string]any{"sessionId": sid, "modelId": variant}, nil)
			if err == nil {
				t.conn.mu.Lock()
				t.conn.state.model = model
				if id == "thought_level" {
					t.conn.state.thought = lvl
				}
				t.conn.mu.Unlock()
			}
		}
		if err == nil {
			return nil
		}
	}
	if !t.conn.alive() {
		return err
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if id == "model" && t.conn.snapshot().modelCatalogUnavailable() {
		return modelCatalogUnavailableError{cause: err}
	}
	t.diag(id, fmt.Sprintf("AGY rejected %s %q: %v", id, value, err))
	return nil
}

func pickThoughtLevel(effort domain.EffortLevel, opts map[string]bool) string {
	chain := []string{string(effort)}
	switch effort {
	case domain.EffortUltra:
		chain = append(chain, "max", "xhigh", "high")
	case domain.EffortMax:
		chain = append(chain, "xhigh", "high")
	case domain.EffortXHigh:
		chain = append(chain, "high")
	}
	for _, c := range chain {
		if opts[c] {
			return c
		}
	}
	return ""
}

// splitAGYVariantID splits a combined ACP model ID such as "gemini-4-neon-high".
func splitAGYVariantID(id string) (string, domain.EffortLevel, bool) {
	low := strings.ToLower(id)
	for _, sfx := range agyEffortSuffixes {
		if strings.HasSuffix(low, sfx.idSuffix) {
			if base := strings.TrimSpace(id[:len(id)-len(sfx.idSuffix)]); base != "" {
				return base, sfx.effort, true
			}
		}
	}
	return "", "", false
}

type promptResult struct {
	gen     int
	steerID string
	raw     json.RawMessage
	err     error
}

func (t *acpTurn) promptBlocks() []map[string]any {
	text := agent.FormatSkillsForStreamPrompt("agy", t.spec.Run.Input, t.spec.Run.Skills)
	if len(t.spec.Run.Attachments) > 0 {
		body := strings.TrimSpace(text)
		if body == "" {
			body = "Please inspect the attachments."
		}
		text = agent.AppendAttachmentPaths(body, t.spec.Run.Attachments)
	}
	return []map[string]any{{"type": "text", "text": text}}
}

// run sends session/prompt and streams updates until the prompt response arrives. Mid-turn
// steer controls send an additional session/prompt on the same sessionId, which AGY ACP
// handles by handing the active turn lease to the newer prompt without interrupting running
// tool calls. clean reports whether the ACP server is still in a reusable state.
func (t *acpTurn) run(ctx context.Context, controls <-chan agent.Control) (agent.Outcome, bool) {
	sid := t.conn.sessionID
	if err := t.sink.Bound(sid, t.model); err != nil {
		return agent.Result(domain.Failed, err.Error()), false
	}
	if err := t.sink.Started(sid); err != nil {
		return agent.Result(domain.Failed, err.Error()), false
	}
	events, detach := t.conn.attach()
	defer detach()
	if events == nil {
		return agent.Outcome{}, false
	}
	promptCtx, cancelPrompt := context.WithCancel(context.Background())
	defer cancelPrompt()
	turnDone := make(chan struct{})
	defer close(turnDone)

	results := make(chan promptResult, 8)
	inFlight := make(map[int]struct{}, 4)
	pendingSteers := make(map[int]string, 4)
	latestGen := 0
	var completedPrompt promptResult

	startPrompt := func(steerID string, blocks []map[string]any) error {
		await, err := t.conn.sendRequest(ctx, "session/prompt", map[string]any{"sessionId": sid, "prompt": blocks})
		if err != nil {
			return err
		}
		latestGen++
		gen := latestGen
		inFlight[gen] = struct{}{}
		if steerID != "" {
			pendingSteers[gen] = steerID
		}
		go func() {
			raw, err := await(promptCtx)
			select {
			case results <- promptResult{gen: gen, steerID: steerID, raw: raw, err: err}:
			case <-turnDone:
			}
		}()
		return nil
	}

	ackSteer := func(gen int, status string) {
		steerID, ok := pendingSteers[gen]
		if !ok {
			return
		}
		delete(pendingSteers, gen)
		_ = t.sink.Update(agent.Update{ID: steerID, Kind: "steer", Status: status})
	}

	ackNextInFlight := func() {
		nextGen := 0
		for g := range inFlight {
			if nextGen == 0 || g < nextGen {
				nextGen = g
			}
		}
		if nextGen != 0 {
			ackSteer(nextGen, "acknowledged")
		}
	}

	declinePendingSteers := func() {
		for g := range pendingSteers {
			ackSteer(g, "declined")
		}
	}

	drainEvents := func() {
		for _, m := range events.drain() {
			t.handle(m)
		}
	}

	t.subagents.seedExisting(sid)
	if err := startPrompt("", t.promptBlocks()); err != nil {
		return t.finish(promptResult{err: err})
	}

	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	var stopAfter <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			t.conn.kill()
			t.end("interrupted")
			return agent.StoppedOutcome(ctx), false
		case c, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			switch c.Kind {
			case "cancel":
				if !t.cancelling {
					t.cancel()
					stopAfter = time.After(10 * time.Second)
				}
			case "approval":
				t.decide(c.ID, c.Decision)
			case "steer":
				text := strings.TrimSpace(c.Text)
				if t.cancelling || text == "" || !t.conn.alive() {
					if c.ID != "" {
						_ = t.sink.Update(agent.Update{ID: c.ID, Kind: "steer", Status: "declined"})
					}
					continue
				}
				// Close any open reasoning/assistant entry so post-steer output renders
				// below the user's steering bubble in strict chronological order.
				t.flushHeldWarning()
				t.finishOpen("completed")
				if err := startPrompt(c.ID, []map[string]any{{"type": "text", "text": text}}); err != nil && c.ID != "" {
					_ = t.sink.Update(agent.Update{ID: c.ID, Kind: "steer", Status: "unknown"})
				}
			}
		case <-stopAfter:
			t.conn.kill()
			t.end("interrupted")
			return agent.Result(domain.Interrupted, "AGY did not stop after interruption; the ACP server was terminated."), false
		case now := <-ticker.C:
			t.expire(now)
			t.syncBackgroundSubagents()
		case <-events.ready:
			m, hasMsg, closed := events.next()
			if closed {
				declinePendingSteers()
				t.end("failed")
				if t.cancelling {
					return agent.Result(domain.Interrupted, "AGY confirmed interruption."), false
				}
				return agent.Result(domain.Failed, t.conn.exitError("session/prompt").Error()), false
			}
			if !hasMsg {
				continue
			}
			t.handle(m)
		case res := <-results:
			// Every notification the server sent before its response is already queued.
			drainEvents()
			delete(inFlight, res.gen)

			if res.err == nil {
				ackSteer(res.gen, "acknowledged")
				if res.gen > completedPrompt.gen {
					completedPrompt = res
				}
				if len(inFlight) > 0 {
					// The superseded prompt can finish before the replacement finishes streaming.
					if res.gen == completedPrompt.gen {
						ackNextInFlight()
					}
					t.recordPromptUsage(res.raw)
					continue
				}
				for g := range pendingSteers {
					ackSteer(g, "acknowledged")
				}
				return t.finish(completedPrompt)
			}

			if !t.conn.alive() {
				declinePendingSteers()
				return t.finish(res)
			}
			if res.steerID != "" {
				// A rejected steer may reach this loop after the original prompt's
				// success. Correct any inferred acknowledgment and keep that outcome.
				delete(pendingSteers, res.gen)
				_ = t.sink.Update(agent.Update{ID: res.steerID, Kind: "steer", Status: "declined"})
			}
			if len(inFlight) > 0 {
				continue
			}
			if completedPrompt.gen != 0 {
				return t.finish(completedPrompt)
			}
			return t.finish(res)
		}
	}
}

func (t *acpTurn) recordPromptUsage(raw json.RawMessage) {
	var r struct {
		Usage *struct {
			Input      int64 `json:"inputTokens"`
			Output     int64 `json:"outputTokens"`
			CacheRead  int64 `json:"cachedReadTokens"`
			CacheWrite int64 `json:"cachedWriteTokens"`
			Thought    int64 `json:"thoughtTokens"`
			Total      int64 `json:"totalTokens"`
		} `json:"usage"`
	}
	if len(raw) == 0 || json.Unmarshal(raw, &r) != nil || r.Usage == nil {
		return
	}
	now := time.Now()
	out := max(r.Usage.Output, r.Usage.Thought)
	u := domain.UsageMetrics{
		InputTokens:      r.Usage.Input,
		CacheReadTokens:  r.Usage.CacheRead,
		CacheWriteTokens: r.Usage.CacheWrite,
		CacheKnown:       true,
		OutputTokens:     out,
		TotalTokens:      max(r.Usage.Total, r.Usage.Input+r.Usage.CacheRead+r.Usage.CacheWrite+out),
	}
	st := t.conn.snapshot()
	u.ContextTokens = max(t.ctxUsed, st.contextUsed)
	if u.ContextTokens == 0 {
		u.ContextTokens = u.TotalTokens
	}
	u.ContextWindow = max(t.ctxSize, st.contextSize)
	if u.ContextWindow <= 0 {
		u.ContextWindow = domain.InferModelContextWindow("agy", t.model)
	}
	if u.OutputTokens > 0 || u.TotalTokens > 0 || u.ContextTokens > 0 {
		t.speed.RecordStreamUsage(now, u, true)
		t.emitUsage(now)
	}
}

func (t *acpTurn) finish(res promptResult) (agent.Outcome, bool) {
	for id, p := range t.pending {
		_ = t.conn.respond(p.wireID, map[string]any{"outcome": map[string]string{"outcome": "cancelled"}})
		_ = t.sink.ApprovalResolved(id, "expired")
		delete(t.pending, id)
	}
	if res.err != nil {
		if t.cancelling {
			t.end("interrupted")
			return agent.Result(domain.Interrupted, "AGY confirmed interruption."), t.conn.alive()
		}
		t.flushHeldWarning()
		t.end("failed")
		out := agent.Result(domain.Failed, res.err.Error())
		out.Retryable = agent.IsTransientRetryableError(out.Detail)
		if !out.Retryable && agent.IsBareVerificationError(out.Detail) {
			out.Detail = agyVerificationRequiredMsg
			out.SilentRetry = true
		}
		return out, false
	}
	var r struct {
		StopReason string `json:"stopReason"`
		Usage      *struct {
			Input      int64 `json:"inputTokens"`
			Output     int64 `json:"outputTokens"`
			CacheRead  int64 `json:"cachedReadTokens"`
			CacheWrite int64 `json:"cachedWriteTokens"`
			Thought    int64 `json:"thoughtTokens"`
			Total      int64 `json:"totalTokens"`
		} `json:"usage"`
	}
	_ = json.Unmarshal(res.raw, &r)
	now := time.Now()
	var u domain.UsageMetrics
	if r.Usage != nil {
		out := max(r.Usage.Output, r.Usage.Thought)
		u = domain.UsageMetrics{
			InputTokens:      r.Usage.Input,
			CacheReadTokens:  r.Usage.CacheRead,
			CacheWriteTokens: r.Usage.CacheWrite,
			CacheKnown:       true,
			OutputTokens:     out,
			TotalTokens:      max(r.Usage.Total, r.Usage.Input+r.Usage.CacheRead+r.Usage.CacheWrite+out),
		}
	}
	st := t.conn.snapshot()
	u.ContextTokens = max(t.ctxUsed, st.contextUsed)
	if u.ContextTokens == 0 {
		u.ContextTokens = u.TotalTokens
	}
	u.ContextWindow = max(t.ctxSize, st.contextSize)
	if u.ContextWindow <= 0 {
		u.ContextWindow = domain.InferModelContextWindow("agy", t.model)
	}
	if u.OutputTokens > 0 || u.TotalTokens > 0 || u.ContextTokens > 0 {
		t.speed.RecordStreamUsage(now, u, true)
	}
	t.emitUsage(now)

	switch r.StopReason {
	case "", "end_turn":
		// AGY ACP server emits terminal errors (e.g. "\n⚠ There was a network issue
		// connecting to the server, please try again.\n" or "\n⚠ Verification Required\n")
		// as a final agent_message_chunk followed by stopReason="end_turn". Convert those
		// into a Failed outcome so Kephal can auto-retry transient errors or surface clear
		// diagnostics + Continue/Retry actions instead of stopping silently as "completed".
		if t.heldWarningMsg != "" {
			msg := t.heldWarningMsg
			detail := formatAGYACPWarningDetail(msg)
			isAuthOrVerif := agent.IsAuthOrVerificationError(msg)
			retryable := (t.heldWarningRetryable || agent.IsTransientRetryableError(msg)) && !isAuthOrVerif
			t.heldWarningRaw, t.heldWarningMsg, t.heldWarningRetryable = "", "", false
			t.end("failed")
			out := agent.Result(domain.Failed, detail)
			out.Retryable = retryable
			out.SilentRetry = !retryable && agent.IsBareVerificationError(msg)
			clean := t.conn.alive() &&
				!t.conn.snapshot().modelCatalogUnavailable() &&
				!isAGYModelCatalogError(msg) &&
				!isAuthOrVerif
			return out, clean
		}
		t.end("completed")
		return agent.Result(domain.Completed, ""), true
	case "max_tokens":
		t.flushHeldWarning()
		t.end("completed")
		return agent.Result(domain.Completed, "AGY stopped because the response reached its token limit."), true
	case "max_turn_requests":
		t.flushHeldWarning()
		t.end("completed")
		return agent.Result(domain.Completed, "AGY stopped after reaching its model request limit for this turn."), true
	case "refusal":
		t.flushHeldWarning()
		t.end("failed")
		return agent.Result(domain.Failed, "AGY refused to continue this request."), true
	case "cancelled":
		t.flushHeldWarning()
		t.end("interrupted")
		return agent.Result(domain.Interrupted, "AGY confirmed interruption."), true
	default:
		t.flushHeldWarning()
		t.end("completed")
		return agent.Result(domain.Completed, "AGY stopped: "+r.StopReason), true
	}
}

func (t *acpTurn) emitUsage(now time.Time) {
	m := t.speed.Snapshot(now)
	if m.OutputTokens == 0 && m.TotalTokens == 0 && m.ContextTokens == 0 {
		return
	}
	t.speed.MarkEmitted(now, m)
	_ = t.sink.Update(agent.Update{ID: "usage", Kind: "usage", Title: "Token usage", Text: domain.MarshalUsage(m)})
}

// cancel asks AGY to stop the turn (ACP session/cancel) and withdraws open permission
// requests, which the protocol requires to be answered as cancelled.
func (t *acpTurn) cancel() {
	t.cancelling = true
	for id, p := range t.pending {
		if p.kind == "question" {
			_ = t.conn.respond(p.wireID, map[string]any{"answers": map[string]any{}, "cancelled": true})
		} else {
			_ = t.conn.respond(p.wireID, map[string]any{"outcome": map[string]string{"outcome": "cancelled"}})
		}
		_ = t.sink.ApprovalResolved(id, "expired")
		delete(t.pending, id)
	}
	if err := t.conn.notify("session/cancel", map[string]any{"sessionId": t.conn.sessionID}); err != nil {
		t.conn.kill()
	}
}

func (t *acpTurn) handle(m rpcMsg) {
	switch m.Method {
	case "session/update":
		var p struct {
			SessionID string          `json:"sessionId"`
			Update    json.RawMessage `json:"update"`
		}
		if json.UnmarshalNoCopy(m.Params, &p) != nil {
			return
		}
		if p.SessionID != "" && p.SessionID != t.conn.sessionID {
			return
		}
		t.sawUpdate = true
		t.update(p.Update)
	case "session/request_permission":
		if len(m.ID) > 0 {
			t.permission(m)
		}
	case "session/request_user_input", "session/ask_question", "ask_question", "item/tool/requestUserInput":
		if len(m.ID) > 0 {
			t.askQuestion(m)
		}
	default:
		if len(m.ID) > 0 {
			_ = t.conn.respondError(m.ID, rpcMethodNotFound, "Method not supported by Kephal: "+m.Method)
		}
	}
}

func (t *acpTurn) update(raw json.RawMessage) {
	var head struct {
		Kind string `json:"sessionUpdate"`
	}
	if json.UnmarshalNoCopy(raw, &head) != nil {
		return
	}
	switch head.Kind {
	case "agent_message_chunk", "agent_thought_chunk":
		var u struct {
			Content struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"content"`
		}
		if json.Unmarshal(raw, &u) != nil {
			return
		}
		if head.Kind == "agent_thought_chunk" {
			t.text("reasoning", u.Content.Text)
		} else {
			t.text("assistant", u.Content.Text)
		}
	case "tool_call", "tool_call_update":
		t.tool(raw)
	case "plan":
		if planJSON, planStatus, ok := agent.DecodeStepsPlan(raw); ok {
			t.emitPlan(planJSON, planStatus)
		}
	case "current_mode_update":
		var u struct {
			CurrentModeID string `json:"currentModeId"`
		}
		if json.Unmarshal(raw, &u) == nil {
			if modeID := strings.TrimSpace(u.CurrentModeID); modeID != "" {
				b, _ := json.Marshal(map[string]any{"mode": modeID, "message": "Mode switched to " + modeID})
				_ = t.sink.Update(agent.Update{
					ID:     "agy-mode-" + modeID,
					Kind:   "event",
					Title:  "mode",
					Text:   string(b),
					Status: "completed",
				})
			}
		}
	case "usage_update":
		var u struct {
			Used int64 `json:"used"`
			Size int64 `json:"size"`
		}
		if json.UnmarshalNoCopy(raw, &u) == nil {
			if u.Used > 0 {
				t.ctxUsed = u.Used
			}
			if u.Size > 0 {
				t.ctxSize = u.Size
			}
			// AGY emits usage_update with used > 0 at the end of each planner response
			// (including right before pausing to wait for background subagents or tasks).
			// Closing the open streaming entry lets waiting prose settle cleanly instead
			// of staying inProgress and suppressing the UI's bottom live status bar.
			if u.Used > 0 && t.openID != "" && t.heldWarningRaw == "" {
				t.finishOpen("completed")
			}
			if t.ctxUsed > 0 || t.ctxSize > 0 {
				now := time.Now()
				ctxWin := t.ctxSize
				if ctxWin <= 0 {
					ctxWin = domain.InferModelContextWindow("agy", t.model)
				}
				t.speed.RecordStreamUsage(now, domain.UsageMetrics{
					ContextTokens: t.ctxUsed,
					ContextWindow: ctxWin,
				}, false)
				t.emitUsage(now)
			}
		}
	}
}

// isAGYModelCatalogError reports whether an AGY error string indicates that AGY's server-side
// model catalog failed to load or became unavailable inside the ACP process.
func isAGYModelCatalogError(msg string) bool {
	low := strings.ToLower(strings.TrimSpace(msg))
	if low == "" {
		return false
	}
	for _, kw := range []string{
		"failed to construct executor",
		"unknown model key",
		"plan model not specified",
		"failed to get model infos",
		"failed to get model config",
		"failed to get load code assist",
		"failed to load its available model catalog",
	} {
		if strings.Contains(low, kw) {
			return true
		}
	}
	return false
}

func formatAGYACPWarningDetail(msg string) string {
	trimmed := strings.TrimSpace(msg)
	if trimmed == "" {
		return ""
	}
	if agent.IsBareVerificationError(trimmed) {
		return agyVerificationRequiredMsg
	}
	return trimmed
}

func stripAGYWarningPrefix(s string) string {
	rest := strings.TrimPrefix(strings.TrimSpace(s), "⚠")
	rest = strings.TrimPrefix(rest, "\ufe0f")
	return strings.TrimSpace(rest)
}

func matchAGYACPWarningLine(firstLine string) (retryable, matched bool) {
	firstLine = strings.TrimSpace(firstLine)
	if firstLine == "" {
		return false, false
	}
	retryable = agent.IsTransientRetryableError(firstLine)
	if retryable || isAGYModelCatalogError(firstLine) || agent.IsAuthOrVerificationError(firstLine) {
		return retryable, true
	}
	low := strings.ToLower(firstLine)
	for _, kw := range []string{
		"error connecting",
		"failed to connect",
		"something went wrong",
		"request failed",
		"stream error",
		"model error",
		"server error",
		"precondition required",
		"forbidden",
		"permission denied",
		"permission_denied",
		"quota exceeded",
		"quota exhausted",
		"exhausted your quota",
		"credits depleted",
		"usage limit",
		"rate limit",
		"too many requests",
		"capacity exhausted",
		"context length exceeded",
		"prompt is too long",
	} {
		if strings.Contains(low, kw) {
			return false, true
		}
	}
	return false, false
}

// splitAGYACPWarningBanner detects AGY ACP server's terminal error chunks formatted as
// "\n⚠ <error message>\n" (single-line or compact multi-line with detail/URL) right before
// stopReason="end_turn". Only recognized runtime/network/auth/verification error banners are
// intercepted so legitimate assistant markdown containing "⚠" is never altered.
func splitAGYACPWarningBanner(chunk string) (prefix, warningRaw, msg string, retryable, ok bool) {
	trimmed := strings.TrimSpace(chunk)
	if trimmed == "" || !strings.Contains(trimmed, "⚠") {
		return chunk, "", "", false, false
	}
	var candidate, rawPart, before string
	if strings.HasPrefix(trimmed, "⚠") {
		if strings.Contains(trimmed, "\n") && (len(trimmed) > 1024 || strings.Count(trimmed, "\n") > 7) {
			return chunk, "", "", false, false
		}
		candidate = trimmed
		rawPart = chunk
	} else {
		// Also handle a trailing "\n⚠ ..." line (or compact multi-line banner) appended
		// at the end of a partial assistant chunk.
		trimmedRight := strings.TrimRight(chunk, " \t\r\n")
		idx := strings.LastIndex(trimmedRight, "\n⚠")
		if idx < 0 {
			return chunk, "", "", false, false
		}
		tail := strings.TrimSpace(trimmedRight[idx+1:])
		if !strings.HasPrefix(tail, "⚠") {
			return chunk, "", "", false, false
		}
		if strings.Contains(tail, "\n") && (len(tail) > 1024 || strings.Count(tail, "\n") > 7) {
			return chunk, "", "", false, false
		}
		candidate = tail
		before = chunk[:idx]
		rawPart = chunk[idx:]
	}
	msg = stripAGYWarningPrefix(candidate)
	if msg == "" {
		return chunk, "", "", false, false
	}
	firstLine := msg
	if nl := strings.IndexByte(firstLine, '\n'); nl >= 0 {
		firstLine = strings.TrimSpace(firstLine[:nl])
	}
	retryable, matched := matchAGYACPWarningLine(firstLine)
	if !matched {
		return chunk, "", "", false, false
	}
	if agent.IsAuthOrVerificationError(msg) {
		retryable = false
	}
	return before, rawPart, msg, retryable, true
}

func (t *acpTurn) flushHeldWarning() {
	if t.heldWarningRaw == "" {
		return
	}
	raw := t.heldWarningRaw
	t.heldWarningRaw, t.heldWarningMsg, t.heldWarningRetryable = "", "", false
	t.emitText("assistant", raw)
}

// text streams assistant / reasoning chunks. Each run of one kind becomes its own entry so
// the timeline keeps strict chronological order around tool calls.
func (t *acpTurn) text(kind, chunk string) {
	if chunk == "" {
		return
	}
	if t.heldWarningRaw != "" && kind == "assistant" && strings.TrimSpace(chunk) == "" {
		t.heldWarningRaw += chunk
		return
	}
	t.flushHeldWarning()
	if kind == "assistant" {
		if before, warnRaw, msg, retryable, ok := splitAGYACPWarningBanner(chunk); ok {
			if before != "" {
				t.emitText("assistant", before)
			}
			t.heldWarningRaw = warnRaw
			t.heldWarningMsg = msg
			t.heldWarningRetryable = retryable
			return
		}
	}
	t.emitText(kind, chunk)
}

func (t *acpTurn) emitText(kind, chunk string) {
	if chunk == "" {
		return
	}
	if t.openKind != kind || t.openID == "" {
		t.finishOpen("completed")
		t.seq++
		prefix := "msg"
		if kind == "reasoning" {
			prefix = "think"
		}
		t.openKind, t.openID = kind, fmt.Sprintf("%s-%d", prefix, t.seq)
	}
	_ = t.sink.Update(agent.Update{ID: t.openID, Kind: kind, Title: textTitle(kind), Text: chunk, Status: "inProgress", Append: true})
	now := time.Now()
	t.speed.RecordDelta(now, chunk)
	if t.speed.ShouldEmit(now) {
		t.emitUsage(now)
	}
}

func textTitle(kind string) string {
	if kind == "reasoning" {
		return "Thinking"
	}
	return "AGY"
}

func (t *acpTurn) finishOpen(status string) {
	if t.openID == "" {
		return
	}
	_ = t.sink.Update(agent.Update{ID: t.openID, Kind: t.openKind, Title: textTitle(t.openKind), Status: status, Append: true})
	t.openID, t.openKind = "", ""
}

// end finalizes the streaming text entry and closes tool calls AGY never reported as
// finished (for example a command or subagent it moved to the background), so no step
// keeps spinning after the turn.
func (t *acpTurn) end(status string) {
	t.syncBackgroundSubagents()
	toolStatus := status
	if status == "interrupted" {
		toolStatus = "cancelled"
	}
	finalStatus := acpToolStatus(toolStatus)
	for _, id := range t.toolOrder {
		if t.planToolIDs[id] {
			continue
		}
		st := t.tools[id]
		if st == nil || t.effectiveToolStatus(id, st) != "inProgress" {
			continue
		}
		st.status = toolStatus
		if t.subagents != nil && t.subagents.lookup(id) != nil {
			t.subagents.markTerminal(id, finalStatus, "")
		}
		_ = t.sink.Update(agent.Update{
			ID: id, Kind: "tool", Title: firstNonEmpty(st.name, st.title, st.kind, "tool"),
			Text: t.toolText(id, st), Status: finalStatus, ExitCode: st.exitCode,
		})
	}
	t.finishOpen(status)
}

func (t *acpTurn) effectiveToolStatus(id string, st *acpTool) string {
	if t.subagents != nil {
		if sub := t.subagents.lookup(id); sub != nil {
			return sub.status
		}
	}
	status := acpToolStatus(st.status)
	if status == "completed" && st.exitCode != nil && *st.exitCode != 0 {
		return "failed"
	}
	return status
}

func (t *acpTurn) toolText(id string, st *acpTool) string {
	if t.subagents != nil && t.subagents.lookup(id) != nil {
		return t.subagents.renderText(id, st)
	}
	return st.text()
}

func (t *acpTurn) emitTrackedSubagents(ids []string, skipID string) {
	for _, id := range ids {
		if id == "" || id == skipID {
			continue
		}
		st := t.tools[id]
		if st == nil {
			continue
		}
		_ = t.sink.Update(agent.Update{
			ID:       id,
			Kind:     "tool",
			Title:    firstNonEmpty(st.name, st.title, st.kind, "invoke_subagent"),
			Text:     t.toolText(id, st),
			Status:   t.effectiveToolStatus(id, st),
			ExitCode: st.exitCode,
		})
	}
}

func (t *acpTurn) syncBackgroundSubagents() {
	if t.subagents == nil || !t.subagents.hasTracked() {
		return
	}
	t.emitTrackedSubagents(t.subagents.sync(), "")
}

type acpToolUpdate struct {
	ID        string          `json:"toolCallId"`
	Name      string          `json:"name"`
	Title     string          `json:"title"`
	Kind      string          `json:"kind"`
	Status    string          `json:"status"`
	RawInput  json.RawMessage `json:"rawInput"`
	Args      json.RawMessage `json:"args"`
	RawOutput json.RawMessage `json:"rawOutput"`
	Content   json.RawMessage `json:"content"`
}

func (t *acpTurn) tool(raw json.RawMessage) *acpTool {
	t.flushHeldWarning()
	var u acpToolUpdate
	if json.UnmarshalNoCopy(raw, &u) != nil || strings.TrimSpace(u.ID) == "" {
		return nil
	}
	id := strings.Clone(strings.TrimSpace(u.ID))
	st := t.tools[id]
	existing := st != nil
	if st == nil {
		st = &acpTool{}
		t.tools[id] = st
		t.toolOrder = append(t.toolOrder, id)
		t.finishOpen("completed")
	}
	mergeACPTool(st, u)
	toolName := firstNonEmpty(st.name, st.title, u.Name, u.Title)
	if t.planToolIDs[id] || agent.IsPlanToolName(toolName) {
		t.planToolIDs[id] = true
		for _, candidate := range []json.RawMessage{u.RawInput, u.Args, json.RawMessage(st.input)} {
			if planJSON, planStatus, ok := agent.DecodeStepsPlan(candidate); ok {
				t.emitPlan(planJSON, planStatus)
				break
			}
		}
		return st
	}
	status := acpToolStatus(st.status)
	if status == "completed" && st.exitCode != nil && *st.exitCode != 0 {
		status = "failed"
	}
	if existing && status != "inProgress" && t.openKind == "assistant" && t.openID != "" && t.heldWarningRaw == "" {
		// Close any waiting assistant prose before a background tool finishes so
		// post-completion text starts cleanly on a new entry.
		t.finishOpen("completed")
	}
	now := time.Now()
	if status == "inProgress" {
		t.speed.PauseGeneration(now)
	} else {
		t.speed.ResumeGeneration(now)
	}

	var extraSubIDs []string
	if isAGYBackgroundSubagentTool(toolName) && t.subagents != nil {
		if status == "failed" || status == "interrupted" || strings.TrimSpace(st.errText) != "" {
			if status == "completed" {
				status = "failed"
			}
			t.subagents.markTerminal(id, status, st.errText)
		} else {
			t.subagents.register(id, st.input, status == "completed")
			if status == "completed" {
				extraSubIDs = t.subagents.sync()
			}
		}
	}

	emitStatus := t.effectiveToolStatus(id, st)
	_ = t.sink.Update(agent.Update{
		ID:       id,
		Kind:     "tool",
		Title:    firstNonEmpty(st.name, st.title, st.kind, "tool"),
		Text:     t.toolText(id, st),
		Status:   emitStatus,
		ExitCode: st.exitCode,
	})
	if len(extraSubIDs) > 0 {
		t.emitTrackedSubagents(extraSubIDs, id)
	}
	if status == "completed" && t.subagents != nil && t.subagents.hasTracked() {
		switch {
		case isAGYManageSubagentsTool(toolName):
			t.emitTrackedSubagents(t.subagents.handleManageSubagents(st.input), "")
		case isAGYSendMessageTool(toolName):
			t.emitTrackedSubagents(t.subagents.handleSendMessage(st.input), "")
		}
	}
	return st
}

func mergeACPTool(st *acpTool, u acpToolUpdate) {
	if s := strings.TrimSpace(u.Name); s != "" {
		st.name = strings.Clone(s)
	}
	if s := strings.TrimSpace(u.Title); s != "" {
		st.title = strings.Clone(s)
	}
	if s := strings.TrimSpace(u.Kind); s != "" {
		st.kind = strings.Clone(s)
	}
	if s := strings.TrimSpace(u.Status); s != "" {
		st.status = strings.Clone(s)
	}
	if in := compactJSON(u.RawInput); in != "" {
		st.input = in
	} else if in := compactJSON(u.Args); in != "" && st.input == "" {
		st.input = in
	}
	if out, errText, code, ok := decodeACPRawOutput(u.RawOutput); ok {
		if out != "" {
			st.output = out
		}
		if errText != "" {
			st.errText = errText
		}
		if code != nil {
			st.exitCode = code
		}
	}
	if contentOut, hasDiff := decodeACPToolContent(u.Content); contentOut != "" {
		if st.output == "" {
			st.output = contentOut
		} else if hasDiff && !strings.Contains(st.output, "\n@@ ") {
			st.output = st.output + "\n" + contentOut
		}
	}
}

func (st *acpTool) text() string {
	parts := make([]string, 0, 3)
	if st.input != "" {
		parts = append(parts, st.input)
	}
	if st.output != "" {
		parts = append(parts, st.output)
	}
	if st.errText != "" && !strings.Contains(st.output, st.errText) {
		parts = append(parts, st.errText)
	}
	return strings.Join(parts, "\n")
}

func acpToolStatus(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "completed":
		return "completed"
	case "failed":
		return "failed"
	case "cancelled", "canceled":
		return "interrupted"
	default:
		return "inProgress"
	}
}

func compactJSON(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) || bytes.Equal(trimmed, []byte("{}")) {
		return ""
	}
	var buf bytes.Buffer
	buf.Grow(len(trimmed))
	if json.Compact(&buf, trimmed) != nil {
		return string(trimmed)
	}
	out := buf.String()
	if out == "{}" || out == "null" {
		return ""
	}
	return out
}

// decodeACPRawOutput reads AGY's rawOutput: {"output":..., "exit_code":..., "error":...}, a
// bare string, or any other JSON value.
func decodeACPRawOutput(raw json.RawMessage) (out, errText string, code *int, ok bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return "", "", nil, false
	}
	var str string
	if json.Unmarshal(trimmed, &str) == nil {
		return str, "", nil, true
	}
	var obj map[string]json.RawMessage
	if json.UnmarshalNoCopy(trimmed, &obj) == nil {
		known := false
		for _, k := range []string{"output", "stdout", "result", "content", "text"} {
			if v, has := obj[k]; has {
				known = true
				if json.Unmarshal(v, &str) == nil {
					out = str
				} else {
					out = compactJSON(v)
				}
				break
			}
		}
		for _, k := range []string{"error", "stderr"} {
			if v, has := obj[k]; has {
				known = true
				if json.Unmarshal(v, &str) == nil {
					errText = str
				} else {
					errText = compactJSON(v)
				}
				break
			}
		}
		for _, k := range []string{"exit_code", "exitCode"} {
			if v, has := obj[k]; has {
				var n int
				if json.Unmarshal(v, &n) == nil {
					known = true
					code = &n
				}
				break
			}
		}
		if !known {
			out = compactJSON(trimmed)
		}
		return out, errText, code, true
	}
	return string(trimmed), "", nil, true
}

// decodeACPToolContent flattens ACP tool content: text blocks and file diffs.
func decodeACPToolContent(raw json.RawMessage) (string, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return "", false
	}
	var items []json.RawMessage
	if json.UnmarshalNoCopy(trimmed, &items) != nil {
		items = []json.RawMessage{trimmed}
	}
	var parts []string
	hasDiff := false
	for _, item := range items {
		var c struct {
			Type    string `json:"type"`
			Content struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"content"`
			Path    string  `json:"path"`
			OldText *string `json:"oldText"`
			NewText string  `json:"newText"`
		}
		if json.Unmarshal(item, &c) != nil {
			continue
		}
		switch c.Type {
		case "content":
			if c.Content.Text != "" {
				parts = append(parts, c.Content.Text)
			}
		case "diff":
			old := ""
			if c.OldText != nil {
				old = *c.OldText
			}
			if d := simpleUnifiedDiff(c.Path, old, c.NewText); d != "" {
				parts = append(parts, d)
				hasDiff = true
			}
		}
	}
	return strings.Join(parts, "\n"), hasDiff
}

// simpleUnifiedDiff renders one hunk covering the changed middle of a file (common leading
// and trailing lines trimmed), enough for the timeline's +/− statistics and preview.
func simpleUnifiedDiff(path, oldText, newText string) string {
	if oldText == newText {
		return ""
	}
	split := func(s string) []string {
		if s == "" {
			return nil
		}
		return strings.Split(strings.TrimSuffix(s, "\n"), "\n")
	}
	a, b := split(oldText), split(newText)
	pre := 0
	for pre < len(a) && pre < len(b) && a[pre] == b[pre] {
		pre++
	}
	suf := 0
	for suf < len(a)-pre && suf < len(b)-pre && a[len(a)-1-suf] == b[len(b)-1-suf] {
		suf++
	}
	oldMid, newMid := a[pre:len(a)-suf], b[pre:len(b)-suf]
	var sb strings.Builder
	from := "a/" + path
	if oldText == "" {
		from = "/dev/null"
	}
	fmt.Fprintf(&sb, "--- %s\n+++ b/%s\n@@ -%d,%d +%d,%d @@\n", from, path, pre+1, len(oldMid), pre+1, len(newMid))
	for _, l := range oldMid {
		sb.WriteString("-" + l + "\n")
	}
	for _, l := range newMid {
		sb.WriteString("+" + l + "\n")
	}
	return strings.TrimSuffix(sb.String(), "\n")
}

func (t *acpTurn) emitPlan(planJSON, status string) {
	if strings.TrimSpace(planJSON) == "" {
		return
	}
	_ = t.sink.Update(agent.Update{
		ID:     "agy-plan",
		Kind:   "plan",
		Title:  "Plan",
		Text:   planJSON,
		Status: status,
	})
}

func isReadOnlyAGYTool(kind, name, title string) bool {
	k := strings.ToLower(strings.TrimSpace(kind))
	switch k {
	case "edit", "delete", "move", "execute":
		return false
	}
	for _, raw := range []string{name, title} {
		n := strings.ToLower(strings.TrimSpace(raw))
		if n == "" {
			continue
		}
		if idx := strings.IndexByte(n, '('); idx > 0 {
			n = strings.TrimSpace(n[:idx])
		}
		switch n {
		case "read_file", "view_file", "view_file_outline", "view_code_item",
			"grep_search", "find_by_name", "list_dir", "list_directory",
			"search_web", "read_url_content", "list_resources", "read_resource",
			"update_steps":
			return true
		case "edit_file", "write_file", "write_to_file", "replace_file_content",
			"multi_replace_file_content", "delete_file", "run_command", "command_status",
			"send_command_input", "bash", "powershell", "shell", "call_mcp_tool":
			return false
		}
	}
	return k == "read" || k == "search" || k == "fetch" || k == "think"
}

// permission turns session/request_permission into an Kephal approval card.
func (t *acpTurn) permission(m rpcMsg) {
	var p struct {
		ToolCall json.RawMessage `json:"toolCall"`
		Options  []acpPermOption `json:"options"`
	}
	if json.UnmarshalNoCopy(m.Params, &p) != nil {
		_ = t.conn.respondError(m.ID, rpcInternalError, "invalid permission request")
		return
	}
	cancelled := map[string]any{"outcome": map[string]string{"outcome": "cancelled"}}
	var tu acpToolUpdate
	_ = json.UnmarshalNoCopy(p.ToolCall, &tu)
	if domain.IsReadOnlyAgentRole(t.spec.Thread.Role) {
		if t.cancelling || len(p.Options) == 0 {
			_ = t.conn.respond(m.ID, cancelled)
			return
		}
		st := t.tool(p.ToolCall)
		kind, name, title := tu.Kind, tu.Name, tu.Title
		if st != nil {
			kind = firstNonEmpty(st.kind, kind)
			name = firstNonEmpty(st.name, name)
			title = firstNonEmpty(st.title, title)
		}
		decision := "decline"
		if isReadOnlyAGYTool(kind, name, title) ||
			(t.spec.Thread.Role == domain.RoleDAGNodeReadOnly && strings.Contains(strings.ToLower(name+" "+title), "dag_node_result")) {
			decision = "accept"
		}
		if opt := pickPermissionOption(p.Options, decision); opt != "" {
			_ = t.conn.respond(m.ID, map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": opt}})
		} else {
			_ = t.conn.respond(m.ID, cancelled)
		}
		return
	}
	if t.cancelling || len(t.pending) >= 8 || len(p.Options) == 0 {
		_ = t.conn.respond(m.ID, cancelled)
		return
	}
	st := t.tool(p.ToolCall)
	method := "item/commandExecution/requestApproval"
	kind, title, input := tu.Kind, tu.Title, compactJSON(tu.RawInput)
	if st != nil {
		kind, title, input = firstNonEmpty(st.kind, kind), firstNonEmpty(st.title, title), firstNonEmpty(st.input, input)
	}
	switch kind {
	case "edit", "delete", "move":
		method = "item/fileChange/requestApproval"
	}
	summary := strings.TrimSpace(strings.Join([]string{title, input}, "\n"))
	if summary == "" {
		summary = "AGY asks for permission to run a tool. Inspect the corresponding step before deciding."
	}
	now := time.Now().UTC()
	a := agent.ApprovalRequest{
		ID: domain.ID(), ItemID: strings.Clone(tu.ID), Method: method,
		Summary: agent.SafeText(summary, 3000), Digest: domain.Digest(m.Params), ExpiresAt: now.Add(acpApprovalTTL),
	}
	if err := t.sink.Approval(a); err != nil {
		_ = t.conn.respond(m.ID, cancelled)
		return
	}
	opts := make([]acpPermOption, len(p.Options))
	for i, o := range p.Options {
		opts[i] = acpPermOption{
			OptionID: strings.Clone(o.OptionID),
			Name:     strings.Clone(o.Name),
			Kind:     strings.Clone(o.Kind),
		}
	}
	t.pending[a.ID] = acpPending{wireID: bytes.Clone(m.ID), options: opts, expires: a.ExpiresAt}
}

func pickPermissionOption(options []acpPermOption, decision string) string {
	var kinds []string
	switch decision {
	case "accept":
		kinds = []string{"allow_once", "allow_always"}
	case "acceptForSession":
		kinds = []string{"allow_always", "allow_once"}
	default:
		kinds = []string{"reject_once", "reject_always"}
	}
	for _, k := range kinds {
		for _, o := range options {
			if o.Kind == k {
				return o.OptionID
			}
		}
	}
	return ""
}

// askQuestion bridges native ACP interactive question requests onto Kephal's
// unified `item/tool/requestUserInput` card so AGY's native ask_question flow
// renders identically to Codex and the workspace MCP ask_user.
func (t *acpTurn) askQuestion(m rpcMsg) {
	cancelled := map[string]any{"answers": map[string]any{}, "cancelled": true}
	if t.cancelling || len(t.pending) >= 8 {
		_ = t.conn.respond(m.ID, cancelled)
		return
	}
	var p struct {
		ToolCallID string `json:"toolCallId"`
		ItemID     string `json:"itemId"`
		Questions  []struct {
			ID            string            `json:"id"`
			Header        string            `json:"header"`
			Question      string            `json:"question"`
			Options       []json.RawMessage `json:"options"`
			MultiSelect   bool              `json:"multiSelect"`
			MultiSelectSn bool              `json:"multi_select"`
			IsMultiSelect bool              `json:"is_multi_select"`
			IsMultiJS     bool              `json:"isMultiSelect"`
			IsOther       *bool             `json:"isOther"`
			AllowCustom   *bool             `json:"allow_custom"`
			IsSecret      bool              `json:"isSecret"`
		} `json:"questions"`
	}
	if err := json.Unmarshal(m.Params, &p); err != nil || len(p.Questions) == 0 {
		_ = t.conn.respondError(m.ID, rpcInternalError, "invalid question request")
		return
	}
	type uiOpt struct {
		Label       string `json:"label"`
		Description string `json:"description,omitempty"`
	}
	type uiQ struct {
		ID          string  `json:"id"`
		Header      string  `json:"header,omitempty"`
		Question    string  `json:"question"`
		IsOther     bool    `json:"isOther"`
		MultiSelect bool    `json:"multiSelect,omitempty"`
		IsSecret    bool    `json:"isSecret,omitempty"`
		Options     []uiOpt `json:"options,omitempty"`
	}
	normalized := make([]uiQ, 0, len(p.Questions))
	for i, q := range p.Questions {
		qText := strings.TrimSpace(q.Question)
		if qText == "" {
			continue
		}
		qid := strings.TrimSpace(q.ID)
		if qid == "" {
			qid = fmt.Sprintf("q%d", i+1)
		}
		var opts []uiOpt
		for _, rawOpt := range q.Options {
			var s string
			if json.Unmarshal(rawOpt, &s) == nil {
				if lbl := strings.TrimSpace(s); lbl != "" {
					opts = append(opts, uiOpt{Label: lbl})
				}
				continue
			}
			var obj struct {
				Label       string `json:"label"`
				Title       string `json:"title"`
				Description string `json:"description"`
			}
			if json.Unmarshal(rawOpt, &obj) == nil {
				lbl := firstNonEmpty(strings.TrimSpace(obj.Label), strings.TrimSpace(obj.Title))
				if lbl != "" {
					opts = append(opts, uiOpt{Label: lbl, Description: strings.TrimSpace(obj.Description)})
				}
			}
		}
		allowOther := true
		if q.IsOther != nil {
			allowOther = *q.IsOther
		} else if q.AllowCustom != nil {
			allowOther = *q.AllowCustom
		}
		if len(opts) == 0 {
			allowOther = true
		}
		normalized = append(normalized, uiQ{
			ID:          qid,
			Header:      strings.TrimSpace(q.Header),
			Question:    qText,
			IsOther:     allowOther,
			MultiSelect: q.MultiSelect || q.MultiSelectSn || q.IsMultiSelect || q.IsMultiJS,
			IsSecret:    q.IsSecret,
			Options:     opts,
		})
	}
	if len(normalized) == 0 {
		_ = t.conn.respond(m.ID, cancelled)
		return
	}
	payload, _ := json.Marshal(map[string]any{"questions": normalized})
	now := time.Now().UTC()
	a := agent.ApprovalRequest{
		ID:        domain.ID(),
		ItemID:    firstNonEmpty(strings.TrimSpace(p.ToolCallID), strings.TrimSpace(p.ItemID)),
		Method:    "item/tool/requestUserInput",
		Summary:   agent.SafeText(string(payload), 8000),
		Digest:    domain.Digest(m.Params),
		ExpiresAt: now.Add(acpApprovalTTL),
	}
	if err := t.sink.Approval(a); err != nil {
		_ = t.conn.respond(m.ID, cancelled)
		return
	}
	t.pending[a.ID] = acpPending{wireID: bytes.Clone(m.ID), kind: "question", expires: a.ExpiresAt}
}

func (t *acpTurn) decide(id, decision string) {
	p, ok := t.pending[id]
	if !ok || t.cancelling {
		return
	}
	delete(t.pending, id)
	if p.kind == "question" {
		if strings.HasPrefix(decision, "answer:") {
			raw := strings.TrimPrefix(decision, "answer:")
			var parsed map[string][]string
			answers := map[string]any{}
			if json.Unmarshal([]byte(raw), &parsed) == nil {
				for qid, vals := range parsed {
					if vals == nil {
						vals = []string{}
					}
					answers[qid] = map[string]any{"answers": vals}
				}
			}
			_ = t.conn.respond(p.wireID, map[string]any{"answers": answers})
		} else {
			_ = t.conn.respond(p.wireID, map[string]any{"answers": map[string]any{}, "cancelled": true})
		}
		_ = t.sink.ApprovalResolved(id, "resolved")
		return
	}
	outcome := map[string]any{"outcome": "cancelled"}
	if opt := pickPermissionOption(p.options, decision); opt != "" {
		outcome = map[string]any{"outcome": "selected", "optionId": opt}
	}
	_ = t.conn.respond(p.wireID, map[string]any{"outcome": outcome})
	_ = t.sink.ApprovalResolved(id, "resolved")
}

func (t *acpTurn) expire(now time.Time) {
	for id, p := range t.pending {
		if p.expires.IsZero() || now.Before(p.expires) {
			continue
		}
		if p.kind == "question" {
			_ = t.conn.respond(p.wireID, map[string]any{"answers": map[string]any{}, "cancelled": true})
			_ = t.sink.ApprovalResolved(id, "expired")
			delete(t.pending, id)
			continue
		}
		outcome := map[string]any{"outcome": "cancelled"}
		if opt := pickPermissionOption(p.options, "decline"); opt != "" {
			outcome = map[string]any{"outcome": "selected", "optionId": opt}
		}
		_ = t.conn.respond(p.wireID, map[string]any{"outcome": outcome})
		_ = t.sink.ApprovalResolved(id, "expired")
		delete(t.pending, id)
	}
}
