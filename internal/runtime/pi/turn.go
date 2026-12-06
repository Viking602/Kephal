package pi

import (
	"bytes"
	"context"
	"encoding/base64"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

const (
	rpcApprovalTTL    = 5 * time.Minute
	rpcMaxImageBytes  = 15 << 20
	legacySettleGrace = 350 * time.Millisecond
)

type rpcPendingUI struct {
	reqID   string
	method  string // "confirm" | "select" | "input" | "editor"
	options []string
	expires time.Time
}

type rpcToolState struct {
	id         string
	name       string
	input      string
	output     string
	errText    string
	status     string
	durationMs int64
}

type rpcUsage struct {
	Input       int64 `json:"input"`
	Output      int64 `json:"output"`
	CacheRead   int64 `json:"cacheRead"`
	CacheWrite  int64 `json:"cacheWrite"`
	Reasoning   int64 `json:"reasoning"`
	TotalTokens int64 `json:"totalTokens"`
	Cost        struct {
		Total float64 `json:"total"`
	} `json:"cost"`
}

type rpcTurn struct {
	conn *rpcConn
	spec agent.Spec
	sink agent.Sink

	model      string
	ctxWindow  int64
	ctxTokens  int64
	turnID     string
	speed      *agent.SpeedTracker
	lastUsage  time.Time
	cancelling bool

	seq      int
	openKind string
	openID   string

	// Track streamed content blocks within the active assistant message so
	// message_end only backfills text/thinking if deltas were not streamed.
	msgHasTextDelta     bool
	msgHasThinkingDelta bool

	tools       map[string]*rpcToolState
	pending     map[string]rpcPendingUI
	openRetries []agent.Update

	// Last assistant failure / stop state observed across the run.
	lastStopReason string
	lastErrorMsg   string
	sawAnyEvent    bool
	sawAgentEnd    bool
	lastWillRetry  bool
}

func newRPCTurn(conn *rpcConn, spec agent.Spec, sink agent.Sink) *rpcTurn {
	st := conn.snapshot()
	model := firstNonEmpty(st.ModelID(), strings.TrimSpace(spec.Thread.Model), strings.TrimSpace(spec.Config.Model))
	ctxWin := int64(0)
	if st.Model != nil && st.Model.ContextWindow > 0 {
		ctxWin = st.Model.ContextWindow
	}
	return &rpcTurn{
		conn:      conn,
		spec:      spec,
		sink:      sink,
		model:     model,
		ctxWindow: ctxWin,
		turnID:    domain.ID(),
		speed:     agent.NewSpeedTracker(time.Now(), ""),
		tools:     make(map[string]*rpcToolState),
		pending:   make(map[string]rpcPendingUI),
	}
}

func (t *rpcTurn) setServiceTier(tier domain.ServiceTier) {
	t.speed = agent.NewSpeedTracker(time.Now(), string(tier))
}

func mapEffortToPiThinking(e domain.EffortLevel) string {
	switch domain.NormalizeEffortLevel(e) {
	case domain.EffortLow:
		return "low"
	case domain.EffortMedium:
		return "medium"
	case domain.EffortHigh:
		return "high"
	case domain.EffortXHigh:
		return "xhigh"
	case domain.EffortMax:
		return "max"
	case domain.EffortUltra:
		return "max"
	default:
		return ""
	}
}

func splitProviderModel(raw string) (provider, modelID string) {
	s := strings.TrimSpace(raw)
	if i := strings.IndexByte(s, '/'); i > 0 && i < len(s)-1 {
		return strings.TrimSpace(s[:i]), strings.TrimSpace(s[i+1:])
	}
	return "", s
}

func (t *rpcTurn) configure(ctx context.Context, want desiredConfig) error {
	st := t.conn.snapshot()

	// 1. Model selection (when requested and different from active model).
	if want.Model != "" && !strings.EqualFold(st.ModelID(), want.Model) {
		prov, mid := splitProviderModel(want.Model)
		if prov == "" {
			// Resolve bare model ID against available models so set_model gets the provider.
			if models, err := t.conn.getAvailableModels(ctx); err == nil {
				for _, m := range models {
					if strings.EqualFold(m.ID, mid) || strings.EqualFold(m.QualifiedID(), want.Model) {
						prov, mid = m.Provider, m.ID
						break
					}
				}
			}
		}
		if prov != "" && mid != "" {
			var selected rpcModel
			err := t.conn.call(ctx, "set_model", map[string]any{
				"provider": prov,
				"modelId":  mid,
			}, &selected)
			if err == nil {
				st.Model = &selected
				t.conn.setState(st)
				t.model = selected.QualifiedID()
				if selected.ContextWindow > 0 {
					t.ctxWindow = selected.ContextWindow
				}
			} else if want.RequireModel {
				return fmt.Errorf("Pi could not select model %s: %w", want.Model, err)
			}
		}
	}
	if want.RequireModel && !strings.EqualFold(st.ModelID(), want.Model) {
		return fmt.Errorf("Pi could not select model %s", want.Model)
	}

	// 2. Thinking level selection (clamped smoothly to available levels).
	if wantLevel := mapEffortToPiThinking(want.Effort); wantLevel != "" && !strings.EqualFold(st.ThinkingLevel, wantLevel) {
		candidates := piThinkingFallbackOrder(wantLevel)
		if avail := t.availableThinkingLevels(ctx); len(avail) > 0 {
			for _, cand := range candidates {
				if avail[cand] {
					wantLevel = cand
					break
				}
			}
		}
		if err := t.conn.call(ctx, "set_thinking_level", map[string]any{"level": wantLevel}, nil); err == nil {
			st.ThinkingLevel = wantLevel
			t.conn.setState(st)
		}
	}

	if t.ctxWindow <= 0 {
		t.ctxWindow = domain.InferModelContextWindow("pi", t.model)
	}
	return nil
}

func (t *rpcTurn) availableThinkingLevels(ctx context.Context) map[string]bool {
	var resp struct {
		Levels []string `json:"levels"`
	}
	if err := t.conn.call(ctx, "get_available_thinking_levels", nil, &resp); err != nil || len(resp.Levels) == 0 {
		return nil
	}
	out := make(map[string]bool, len(resp.Levels))
	for _, lv := range resp.Levels {
		if s := strings.ToLower(strings.TrimSpace(lv)); s != "" {
			out[s] = true
		}
	}
	return out
}

func piThinkingFallbackOrder(level string) []string {
	switch level {
	case "max":
		return []string{"max", "xhigh", "high", "medium", "low", "minimal", "off"}
	case "xhigh":
		return []string{"xhigh", "high", "medium", "low", "minimal", "off"}
	case "high":
		return []string{"high", "medium", "low", "minimal", "off"}
	case "medium":
		return []string{"medium", "low", "high", "minimal", "off"}
	case "low":
		return []string{"low", "minimal", "medium", "off"}
	default:
		return []string{level}
	}
}

func (t *rpcTurn) promptPayload() (string, []map[string]any) {
	prompt := strings.TrimSpace(t.spec.Run.Input)
	var images []map[string]any
	var nonImageAtts []domain.Attachment
	for _, att := range t.spec.Run.Attachments {
		mime := att.ImageMIME()
		if mime == "" {
			nonImageAtts = append(nonImageAtts, att)
			continue
		}
		data, err := os.ReadFile(att.Path)
		if err != nil || len(data) == 0 || len(data) > rpcMaxImageBytes {
			nonImageAtts = append(nonImageAtts, att)
			continue
		}
		images = append(images, map[string]any{
			"type":     "image",
			"data":     base64.StdEncoding.EncodeToString(data),
			"mimeType": mime,
		})
	}
	prompt = agent.AppendAttachmentPaths(prompt, nonImageAtts)
	if len(t.spec.Run.Skills) > 0 {
		prompt = agent.FormatSkillsForStreamPrompt("pi", prompt, t.spec.Run.Skills)
	}
	return prompt, images
}

func (t *rpcTurn) run(ctx context.Context, controls <-chan agent.Control) (agent.Outcome, bool) {
	events, detach := t.conn.attach()
	defer detach()

	prompt, images := t.promptPayload()
	// Handle Kephal's `/compact` slash command natively through Pi RPC `compact`.
	if isCompactPrompt(prompt) {
		return t.runCompact(ctx, prompt, events, controls)
	}

	req := map[string]any{"message": prompt}
	if len(images) > 0 {
		req["images"] = images
	}

	type promptAck struct {
		disposition string
		err         error
	}
	ackCh := make(chan promptAck, 1)
	go func() {
		var resp struct {
			Disposition string `json:"disposition"`
		}
		err := t.conn.call(ctx, "prompt", req, &resp)
		ackCh <- promptAck{disposition: strings.ToLower(strings.TrimSpace(resp.Disposition)), err: err}
	}()

	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()

	var (
		promptAcked  bool
		promptDisp   string
		settled      bool
		settledAbort bool
		stopAfter    <-chan time.Time
		legacyTimer  *time.Timer
		legacyC      <-chan time.Time
	)
	stopLegacyTimer := func() {
		if legacyTimer != nil {
			legacyTimer.Stop()
			legacyTimer = nil
		}
		legacyC = nil
	}
	defer stopLegacyTimer()

	drainEvents := func() {
		for _, ev := range events.drain() {
			if t.handle(ev) {
				settled = true
				settledAbort = t.extractAborted(ev.Raw)
			}
		}
	}

	for {
		if settled {
			drainEvents()
			return t.finish(ctx, settledAbort, nil)
		}
		select {
		case <-ctx.Done():
			t.conn.kill()
			t.end("interrupted")
			return agent.StoppedOutcome(ctx), false

		case ack := <-ackCh:
			promptAcked = true
			promptDisp = ack.disposition
			if ack.err != nil {
				drainEvents()
				return t.finish(ctx, t.cancelling, ack.err)
			}
			if promptDisp == "handled" {
				// Extension/input handler consumed the prompt without starting an agent run.
				drainEvents()
				return t.finish(ctx, false, nil)
			}
			if t.sawAgentEnd && !t.lastWillRetry && legacyTimer == nil {
				legacyTimer = time.NewTimer(legacySettleGrace)
				legacyC = legacyTimer.C
			}

		case ctrl, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			switch ctrl.Kind {
			case "cancel":
				if !t.cancelling {
					t.cancelling = true
					t.cancel()
					stopAfter = time.After(10 * time.Second)
				}
			case "approval":
				t.decide(ctrl.ID, ctrl.Decision)
			case "steer":
				t.steer(ctx, ctrl)
			}

		case <-stopAfter:
			t.conn.kill()
			t.end("interrupted")
			return agent.Result(domain.Interrupted, "Pi did not stop after interruption; the RPC process was terminated."), false

		case <-legacyC:
			legacyTimer = nil
			legacyC = nil
			// Compatibility with older Pi versions that emitted agent_end without agent_settled.
			if promptAcked && t.sawAgentEnd && !t.lastWillRetry {
				stCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
				st, err := t.conn.getState(stCtx)
				cancel()
				if err == nil && !st.IsStreaming && !st.IsCompacting && st.PendingMessageCount == 0 {
					drainEvents()
					return t.finish(ctx, t.cancelling, nil)
				}
				legacyTimer = time.NewTimer(legacySettleGrace)
				legacyC = legacyTimer.C
			}

		case now := <-ticker.C:
			t.expire(now)

		case <-events.ready:
			ev, hasMsg, closed := events.next()
			if closed {
				t.end("failed")
				if t.cancelling {
					return agent.Result(domain.Interrupted, "Pi confirmed interruption."), false
				}
				return agent.Result(domain.Failed, t.conn.exitError("prompt").Error()), false
			}
			if !hasMsg {
				continue
			}
			t.sawAnyEvent = true
			if t.handle(ev) {
				stopLegacyTimer()
				settled = true
				settledAbort = t.extractAborted(ev.Raw)
				continue
			}
			if ev.Type == "agent_end" && !t.lastWillRetry && promptAcked {
				stopLegacyTimer()
				legacyTimer = time.NewTimer(legacySettleGrace)
				legacyC = legacyTimer.C
			} else if ev.Type == "agent_start" || ev.Type == "auto_retry_start" || ev.Type == "compaction_start" {
				stopLegacyTimer()
			}
		}
	}
}

func isCompactPrompt(prompt string) bool {
	p := strings.TrimSpace(prompt)
	return p == "/compact" || strings.HasPrefix(p, "/compact ")
}

func (t *rpcTurn) runCompact(ctx context.Context, prompt string, events *rpcInbox, controls <-chan agent.Control) (agent.Outcome, bool) {
	instructions := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(prompt), "/compact"))
	fields := map[string]any{}
	if instructions != "" {
		fields["customInstructions"] = instructions
	}
	_ = t.sink.Update(agent.Update{
		ID:     "pi-compact-" + t.turnID,
		Kind:   "event",
		Title:  "compaction",
		Text:   `{"status":"running","message":"Compacting conversation context..."}`,
		Status: "inProgress",
	})
	type compactRes struct {
		summary      string
		tokensBefore int64
		tokensAfter  int64
		err          error
	}
	compactCtx, cancelCompact := context.WithTimeout(ctx, 5*time.Minute)
	defer cancelCompact()
	done := make(chan compactRes, 1)
	go func() {
		var data struct {
			Summary              string `json:"summary"`
			TokensBefore         int64  `json:"tokensBefore"`
			EstimatedTokensAfter int64  `json:"estimatedTokensAfter"`
		}
		err := t.conn.call(compactCtx, "compact", fields, &data)
		done <- compactRes{
			summary:      data.Summary,
			tokensBefore: data.TokensBefore,
			tokensAfter:  data.EstimatedTokensAfter,
			err:          err,
		}
	}()
	var stopAfter <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			t.conn.kill()
			return agent.StoppedOutcome(ctx), false
		case ctrl, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			switch ctrl.Kind {
			case "cancel":
				if !t.cancelling {
					t.cancelling = true
					cancelCompact()
					t.cancel()
					stopAfter = time.After(10 * time.Second)
				}
			case "approval":
				t.decide(ctrl.ID, ctrl.Decision)
			case "steer":
				if ctrl.ID != "" {
					_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "declined"})
				}
			}
		case <-stopAfter:
			t.conn.kill()
			return agent.Result(domain.Interrupted, "Pi did not stop compaction after interruption; the RPC process was terminated."), false
		case <-events.ready:
			ev, hasMsg, closed := events.next()
			if closed {
				if t.cancelling {
					return agent.Result(domain.Interrupted, "Pi confirmed interruption."), false
				}
				return agent.Result(domain.Failed, t.conn.exitError("compact").Error()), false
			}
			if !hasMsg {
				continue
			}
			t.handle(ev)
		case res := <-done:
			for _, ev := range events.drain() {
				t.handle(ev)
			}
			if res.err != nil {
				if t.cancelling {
					_ = t.sink.Update(agent.Update{
						ID:     "pi-compact-" + t.turnID,
						Kind:   "event",
						Title:  "compaction",
						Text:   marshalJSONString(map[string]any{"status": "cancelled", "message": "Compaction interrupted."}),
						Status: "failed",
					})
					return agent.Result(domain.Interrupted, "Compaction interrupted."), t.conn.alive()
				}
				_ = t.sink.Update(agent.Update{
					ID:     "pi-compact-" + t.turnID,
					Kind:   "event",
					Title:  "compaction",
					Text:   marshalJSONString(map[string]any{"status": "failed", "message": res.err.Error()}),
					Status: "failed",
				})
				return agent.Result(domain.Failed, res.err.Error()), t.conn.alive()
			}
			msg := "Conversation compacted."
			if res.tokensBefore > 0 && res.tokensAfter > 0 {
				msg = fmt.Sprintf("Compacted context from %d to ~%d tokens.", res.tokensBefore, res.tokensAfter)
			} else if res.tokensBefore > 0 {
				msg = fmt.Sprintf("Compacted context (%d tokens before).", res.tokensBefore)
			}
			_ = t.sink.Update(agent.Update{
				ID:     "pi-compact-" + t.turnID,
				Kind:   "event",
				Title:  "compaction",
				Text:   marshalJSONString(map[string]any{"status": "completed", "message": msg, "summary": res.summary}),
				Status: "completed",
			})
			t.refreshSessionStats(ctx)
			return agent.Result(domain.Completed, ""), t.conn.alive()
		}
	}
}

func (t *rpcTurn) steer(ctx context.Context, ctrl agent.Control) {
	text := strings.TrimSpace(ctrl.Text)
	if t.cancelling || text == "" || !t.conn.alive() {
		if ctrl.ID != "" {
			_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "declined"})
		}
		return
	}
	// Close any open streaming block so post-steer output renders below the steering bubble.
	t.finishOpen("completed")
	steerCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	var resp struct {
		Disposition string `json:"disposition"`
	}
	if err := t.conn.call(steerCtx, "steer", map[string]any{"message": text}, &resp); err != nil {
		if ctrl.ID != "" {
			_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "declined"})
		}
		return
	}
	if ctrl.ID != "" {
		_ = t.sink.Update(agent.Update{ID: ctrl.ID, Kind: "steer", Status: "acknowledged"})
	}
}

func (t *rpcTurn) cancel() {
	for id, p := range t.pending {
		_ = t.conn.respondUI(p.reqID, map[string]any{"cancelled": true})
		_ = t.sink.ApprovalResolved(id, "expired")
		delete(t.pending, id)
	}
	go func() {
		cancelCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		// Clear queued steering/follow-up messages before abort so Pi settles immediately.
		_ = t.conn.call(cancelCtx, "clear_queue", nil, nil)
		_ = t.conn.call(cancelCtx, "abort", nil, nil)
	}()
}

func (t *rpcTurn) extractAborted(raw json.RawMessage) bool {
	var ev struct {
		Aborted bool `json:"aborted"`
	}
	_ = json.UnmarshalNoCopy(raw, &ev)
	return ev.Aborted
}

// handle processes one RPC event and returns true when the run has settled (`agent_settled`).
func (t *rpcTurn) handle(env rpcEnvelope) bool {
	switch env.Type {
	case "agent_settled":
		return true

	case "agent_start":
		t.sawAgentEnd = false
		t.lastWillRetry = false

	case "agent_end":
		var ev struct {
			WillRetry bool `json:"willRetry"`
		}
		_ = json.UnmarshalNoCopy(env.Raw, &ev)
		t.sawAgentEnd = true
		t.lastWillRetry = ev.WillRetry

	case "message_start":
		var ev struct {
			Message struct {
				Role string `json:"role"`
			} `json:"message"`
		}
		if json.UnmarshalNoCopy(env.Raw, &ev) == nil && ev.Message.Role == "assistant" {
			t.msgHasTextDelta = false
			t.msgHasThinkingDelta = false
		}

	case "message_update":
		t.handleMessageUpdate(env.Raw)

	case "message_end":
		t.handleMessageEnd(env.Raw)

	case "tool_execution_start":
		t.settleOpenRetries("completed")
		t.handleToolStart(env.Raw)

	case "tool_execution_update":
		t.handleToolUpdate(env.Raw)

	case "tool_execution_end":
		t.handleToolEnd(env.Raw)

	case "compaction_start":
		var ev struct {
			Reason string `json:"reason"`
		}
		_ = json.UnmarshalNoCopy(env.Raw, &ev)
		t.finishOpen("completed")
		msg := "Compacting conversation context..."
		if ev.Reason != "" {
			msg = fmt.Sprintf("Compacting conversation context (%s)...", ev.Reason)
		}
		_ = t.sink.Update(agent.Update{
			ID:     "pi-compact-" + t.turnID,
			Kind:   "event",
			Title:  "compaction",
			Text:   marshalJSONString(map[string]any{"reason": ev.Reason, "message": msg}),
			Status: "inProgress",
		})

	case "compaction_end":
		var ev struct {
			Reason       string `json:"reason"`
			Aborted      bool   `json:"aborted"`
			ErrorMessage string `json:"errorMessage"`
			Result       *struct {
				TokensBefore         int64 `json:"tokensBefore"`
				EstimatedTokensAfter int64 `json:"estimatedTokensAfter"`
			} `json:"result"`
		}
		_ = json.UnmarshalNoCopy(env.Raw, &ev)
		status := "completed"
		msg := "Context compaction completed."
		if ev.Aborted {
			status = "interrupted"
			msg = "Context compaction aborted."
		} else if ev.ErrorMessage != "" {
			status = "failed"
			msg = "Context compaction failed: " + ev.ErrorMessage
		} else if ev.Result != nil && ev.Result.TokensBefore > 0 {
			if ev.Result.EstimatedTokensAfter > 0 {
				msg = fmt.Sprintf("Compacted context from %d to ~%d tokens.", ev.Result.TokensBefore, ev.Result.EstimatedTokensAfter)
			} else {
				msg = fmt.Sprintf("Compacted context (%d tokens before).", ev.Result.TokensBefore)
			}
		}
		_ = t.sink.Update(agent.Update{
			ID:     "pi-compact-" + t.turnID,
			Kind:   "event",
			Title:  "compaction",
			Text:   marshalJSONString(map[string]any{"reason": ev.Reason, "message": msg}),
			Status: status,
		})

	case "auto_retry_start":
		var ev struct {
			Attempt      int    `json:"attempt"`
			MaxAttempts  int    `json:"maxAttempts"`
			DelayMs      int    `json:"delayMs"`
			ErrorMessage string `json:"errorMessage"`
		}
		_ = json.UnmarshalNoCopy(env.Raw, &ev)
		t.finishOpen("completed")
		t.settleOpenRetries("failed")
		msg := fmt.Sprintf("Retrying (%d/%d): %s", ev.Attempt, ev.MaxAttempts, strings.TrimSpace(ev.ErrorMessage))
		u := agent.Update{
			ID:     fmt.Sprintf("pi-retry-%s-%d", t.turnID, ev.Attempt),
			Kind:   "event",
			Title:  "retry",
			Text:   marshalJSONString(map[string]any{"attempt": ev.Attempt, "maxAttempts": ev.MaxAttempts, "delayMs": ev.DelayMs, "message": msg}),
			Status: "inProgress",
		}
		t.openRetries = append(t.openRetries, u)
		_ = t.sink.Update(u)

	case "auto_retry_end":
		var ev struct {
			Success    bool   `json:"success"`
			Attempt    int    `json:"attempt"`
			FinalError string `json:"finalError"`
		}
		_ = json.UnmarshalNoCopy(env.Raw, &ev)
		status := "completed"
		msg := fmt.Sprintf("Retry succeeded on attempt %d.", ev.Attempt)
		if !ev.Success {
			status = "failed"
			msg = firstNonEmpty(ev.FinalError, "Retry exhausted.")
			t.lastErrorMsg = msg
		}
		targetID := fmt.Sprintf("pi-retry-%s-%d", t.turnID, max(1, ev.Attempt))
		for _, prev := range t.openRetries {
			if prev.ID != targetID {
				prev.Status = "failed"
				_ = t.sink.Update(prev)
			}
		}
		t.openRetries = nil
		_ = t.sink.Update(agent.Update{
			ID:     targetID,
			Kind:   "event",
			Title:  "retry",
			Text:   marshalJSONString(map[string]any{"success": ev.Success, "attempt": ev.Attempt, "message": msg}),
			Status: status,
		})

	case "extension_error":
		var ev struct {
			ExtensionPath string `json:"extensionPath"`
			Event         string `json:"event"`
			Error         string `json:"error"`
		}
		_ = json.UnmarshalNoCopy(env.Raw, &ev)
		if strings.TrimSpace(ev.Error) != "" {
			t.seq++
			_ = t.sink.Update(agent.Update{
				ID:     fmt.Sprintf("pi-ext-err-%d", t.seq),
				Kind:   "event",
				Title:  "extension",
				Text:   marshalJSONString(map[string]any{"extension": ev.ExtensionPath, "event": ev.Event, "message": ev.Error}),
				Status: "failed",
			})
		}

	case "extension_ui_request":
		t.handleExtensionUI(env)
	}
	return false
}

func (t *rpcTurn) handleMessageUpdate(raw json.RawMessage) {
	var ev struct {
		Usage                 *rpcUsage `json:"usage"`
		AssistantMessageEvent struct {
			Type     string `json:"type"`
			Delta    string `json:"delta"`
			Content  string `json:"content"`
			ID       string `json:"id"`
			ToolName string `json:"toolName"`
			ToolCall *struct {
				ID        string          `json:"id"`
				Name      string          `json:"name"`
				Arguments json.RawMessage `json:"arguments"`
			} `json:"toolCall"`
			Reason string `json:"reason"`
			Error  *struct {
				ErrorMessage string `json:"errorMessage"`
			} `json:"error"`
		} `json:"assistantMessageEvent"`
	}
	if json.Unmarshal(raw, &ev) != nil {
		return
	}
	now := time.Now()
	ae := ev.AssistantMessageEvent
	switch ae.Type {
	case "text_delta":
		if ae.Delta != "" {
			t.settleOpenRetries("completed")
			t.msgHasTextDelta = true
			t.emitText("assistant", ae.Delta)
			t.speed.RecordDelta(now, ae.Delta)
			t.maybeEmitUsage(now, false)
		}
	case "thinking_delta":
		if ae.Delta != "" {
			t.settleOpenRetries("completed")
			t.msgHasThinkingDelta = true
			t.emitText("reasoning", ae.Delta)
			t.speed.RecordDelta(now, ae.Delta)
			t.maybeEmitUsage(now, false)
		}
	case "text_end":
		if !t.msgHasTextDelta && ae.Content != "" {
			t.msgHasTextDelta = true
			t.emitText("assistant", ae.Content)
		}
		if t.openKind == "assistant" {
			t.finishOpen("completed")
		}
	case "thinking_end":
		if !t.msgHasThinkingDelta && ae.Content != "" {
			t.msgHasThinkingDelta = true
			t.emitText("reasoning", ae.Content)
		}
		if t.openKind == "reasoning" {
			t.finishOpen("completed")
		}
	case "toolcall_start":
		if ae.ID != "" && ae.ToolName != "" {
			t.finishOpen("completed")
			st := t.ensureTool(ae.ID, ae.ToolName)
			t.emitTool(st)
		}
	case "toolcall_end":
		if ae.ToolCall != nil && ae.ToolCall.ID != "" {
			t.finishOpen("completed")
			st := t.ensureTool(ae.ToolCall.ID, ae.ToolCall.Name)
			if len(ae.ToolCall.Arguments) > 0 {
				st.input = compactJSON(ae.ToolCall.Arguments)
			}
			t.emitTool(st)
		}
	case "error":
		if ae.Error != nil && strings.TrimSpace(ae.Error.ErrorMessage) != "" {
			t.lastErrorMsg = strings.TrimSpace(ae.Error.ErrorMessage)
		}
		if ae.Reason != "" {
			t.lastStopReason = ae.Reason
		}
	}
	if ev.Usage != nil {
		t.recordUsage(now, *ev.Usage, false)
	}
}

func (t *rpcTurn) handleMessageEnd(raw json.RawMessage) {
	var ev struct {
		Message struct {
			Role         string          `json:"role"`
			Provider     string          `json:"provider"`
			Model        string          `json:"model"`
			StopReason   string          `json:"stopReason"`
			ErrorMessage string          `json:"errorMessage"`
			CustomType   string          `json:"customType"`
			Display      *bool           `json:"display"`
			Usage        *rpcUsage       `json:"usage"`
			Content      json.RawMessage `json:"content"`
		} `json:"message"`
	}
	if json.Unmarshal(raw, &ev) != nil {
		return
	}
	if ev.Message.Role == "custom" {
		if ev.Message.Display != nil && !*ev.Message.Display {
			return
		}
		txt := extractCustomMessageText(ev.Message.Content)
		if txt != "" {
			t.seq++
			title := firstNonEmpty(strings.TrimSpace(ev.Message.CustomType), "extension")
			_ = t.sink.Update(agent.Update{
				ID:     fmt.Sprintf("pi-custom-%d", t.seq),
				Kind:   "event",
				Title:  title,
				Text:   marshalJSONString(map[string]any{"level": "info", "customType": ev.Message.CustomType, "message": txt}),
				Status: "completed",
			})
		}
		return
	}
	if ev.Message.Role != "assistant" {
		return
	}
	m := ev.Message
	var contentBlocks []struct {
		Type     string `json:"type"`
		Text     string `json:"text"`
		Thinking string `json:"thinking"`
	}
	_ = json.Unmarshal(m.Content, &contentBlocks)
	if m.Model != "" {
		if m.Provider != "" && !strings.Contains(m.Model, "/") {
			t.model = m.Provider + "/" + m.Model
		} else {
			t.model = m.Model
		}
	}
	// Backfill content blocks if the provider didn't stream deltas.
	for _, block := range contentBlocks {
		switch block.Type {
		case "thinking":
			if !t.msgHasThinkingDelta && block.Thinking != "" {
				t.emitText("reasoning", block.Thinking)
				t.finishOpen("completed")
			}
		case "text":
			if !t.msgHasTextDelta && block.Text != "" {
				t.emitText("assistant", block.Text)
				t.finishOpen("completed")
			}
		}
	}
	t.finishOpen("completed")
	if m.StopReason != "" {
		t.lastStopReason = m.StopReason
	}
	if strings.TrimSpace(m.ErrorMessage) != "" {
		t.lastErrorMsg = strings.TrimSpace(m.ErrorMessage)
	}
	if m.Usage != nil {
		t.recordUsage(time.Now(), *m.Usage, true)
	}
}

func extractCustomMessageText(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	var s string
	if json.Unmarshal(trimmed, &s) == nil {
		return strings.TrimSpace(s)
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(trimmed, &blocks) == nil {
		var parts []string
		for _, b := range blocks {
			if txt := strings.TrimSpace(b.Text); txt != "" {
				parts = append(parts, txt)
			}
		}
		return strings.Join(parts, "\n")
	}
	return ""
}

func (t *rpcTurn) ensureTool(id, name string) *rpcToolState {
	st := t.tools[id]
	if st == nil {
		st = &rpcToolState{id: id, name: name, status: "inProgress"}
		t.tools[id] = st
	} else if st.name == "" && name != "" {
		st.name = name
	}
	return st
}

func (t *rpcTurn) handleToolStart(raw json.RawMessage) {
	var ev struct {
		ToolCallID string          `json:"toolCallId"`
		ToolName   string          `json:"toolName"`
		Args       json.RawMessage `json:"args"`
	}
	if json.Unmarshal(raw, &ev) != nil || ev.ToolCallID == "" {
		return
	}
	t.finishOpen("completed")
	st := t.ensureTool(ev.ToolCallID, ev.ToolName)
	st.status = "inProgress"
	if len(ev.Args) > 0 {
		st.input = compactJSON(ev.Args)
	}
	t.emitTool(st)
}

func (t *rpcTurn) handleToolUpdate(raw json.RawMessage) {
	var ev struct {
		ToolCallID    string          `json:"toolCallId"`
		ToolName      string          `json:"toolName"`
		Args          json.RawMessage `json:"args"`
		PartialResult json.RawMessage `json:"partialResult"`
	}
	if json.Unmarshal(raw, &ev) != nil || ev.ToolCallID == "" {
		return
	}
	st := t.ensureTool(ev.ToolCallID, ev.ToolName)
	if st.input == "" && len(ev.Args) > 0 {
		st.input = compactJSON(ev.Args)
	}
	if txt := extractToolResultText(ev.PartialResult); txt != "" {
		st.output = txt
	}
	t.emitTool(st)
}

func (t *rpcTurn) handleToolEnd(raw json.RawMessage) {
	var ev struct {
		ToolCallID string          `json:"toolCallId"`
		ToolName   string          `json:"toolName"`
		Result     json.RawMessage `json:"result"`
		IsError    bool            `json:"isError"`
		DurationMs int64           `json:"durationMs"`
	}
	if json.Unmarshal(raw, &ev) != nil || ev.ToolCallID == "" {
		return
	}
	st := t.ensureTool(ev.ToolCallID, ev.ToolName)
	st.durationMs = ev.DurationMs
	txt := extractToolResultText(ev.Result)
	if ev.IsError {
		st.status = "failed"
		if txt != "" {
			st.errText = txt
		} else {
			st.errText = "Tool execution failed."
		}
	} else {
		st.status = "completed"
		if txt != "" {
			st.output = txt
		}
	}
	t.emitTool(st)
}

func extractToolResultText(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	var res struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		Details struct {
			Diff string `json:"diff"`
		} `json:"details"`
	}
	if json.Unmarshal(trimmed, &res) == nil {
		var parts []string
		for _, c := range res.Content {
			if c.Text != "" {
				parts = append(parts, c.Text)
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "\n")
		}
		if res.Details.Diff != "" {
			return res.Details.Diff
		}
	}
	var s string
	if json.Unmarshal(trimmed, &s) == nil {
		return s
	}
	return compactJSON(trimmed)
}

func (t *rpcTurn) emitTool(st *rpcToolState) {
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
	now := time.Now()
	if st.status == "inProgress" {
		t.speed.PauseGeneration(now)
	} else {
		t.speed.ResumeGeneration(now)
	}
	title := firstNonEmpty(st.name, "tool")
	var exitCode *int
	if st.status == "failed" {
		code := 1
		exitCode = &code
	} else if st.status == "completed" {
		code := 0
		exitCode = &code
	}
	_ = t.sink.Update(agent.Update{
		ID:       "tool-" + st.id,
		Kind:     "tool",
		Title:    title,
		Text:     strings.Join(parts, "\n"),
		Status:   st.status,
		ExitCode: exitCode,
	})
}

func (t *rpcTurn) handleExtensionUI(env rpcEnvelope) {
	var req struct {
		ID          string   `json:"id"`
		Method      string   `json:"method"`
		Title       string   `json:"title"`
		Message     string   `json:"message"`
		Options     []string `json:"options"`
		Placeholder string   `json:"placeholder"`
		Prefill     string   `json:"prefill"`
		NotifyType  string   `json:"notifyType"`
		Timeout     int      `json:"timeout"`
	}
	if json.Unmarshal(env.Raw, &req) != nil {
		return
	}
	switch req.Method {
	case "notify":
		level := strings.ToLower(strings.TrimSpace(req.NotifyType))
		if level == "" {
			level = "info"
		}
		if strings.TrimSpace(req.Message) != "" {
			t.seq++
			status := "completed"
			if level == "error" {
				status = "failed"
			}
			_ = t.sink.Update(agent.Update{
				ID:     fmt.Sprintf("pi-notify-%d", t.seq),
				Kind:   "event",
				Title:  "notice",
				Text:   marshalJSONString(map[string]any{"level": level, "message": req.Message}),
				Status: status,
			})
		}
		return
	case "setStatus", "setWidget", "setTitle", "set_editor_text":
		// Fire-and-forget TUI chrome updates; safely ignored in Kephal.
		return
	}

	if req.ID == "" {
		return
	}
	if t.cancelling || len(t.pending) >= 8 {
		_ = t.conn.respondUI(req.ID, map[string]any{"cancelled": true})
		return
	}

	ttl := rpcApprovalTTL
	if req.Timeout > 0 && time.Duration(req.Timeout)*time.Millisecond < ttl {
		ttl = time.Duration(req.Timeout) * time.Millisecond
	}
	now := time.Now().UTC()

	switch req.Method {
	case "confirm":
		method := "item/commandExecution/requestApproval"
		low := strings.ToLower(req.Title + " " + req.Message)
		if strings.Contains(low, "edit") || strings.Contains(low, "write") || strings.Contains(low, "file") {
			method = "item/fileChange/requestApproval"
		}
		summary := strings.TrimSpace(strings.Join([]string{req.Title, req.Message}, "\n"))
		if summary == "" {
			summary = "Pi requests confirmation before continuing."
		}
		a := agent.ApprovalRequest{
			ID:        domain.ID(),
			ItemID:    req.ID,
			Method:    method,
			Summary:   agent.SafeText(summary, 3000),
			Digest:    domain.Digest(env.Raw),
			ExpiresAt: now.Add(ttl),
		}
		if err := t.sink.Approval(a); err != nil {
			_ = t.conn.respondUI(req.ID, map[string]any{"cancelled": true})
			return
		}
		t.pending[a.ID] = rpcPendingUI{reqID: req.ID, method: "confirm", expires: a.ExpiresAt}

	case "select", "input", "editor":
		type uiOpt struct {
			Label string `json:"label"`
		}
		type uiQ struct {
			ID       string  `json:"id"`
			Header   string  `json:"header,omitempty"`
			Question string  `json:"question"`
			IsOther  bool    `json:"isOther"`
			Options  []uiOpt `json:"options,omitempty"`
		}
		opts := make([]uiOpt, 0, len(req.Options))
		for _, o := range req.Options {
			if s := strings.TrimSpace(o); s != "" {
				opts = append(opts, uiOpt{Label: s})
			}
		}
		qText := firstNonEmpty(req.Title, req.Placeholder, "Pi requests input:")
		if req.Method == "editor" && strings.TrimSpace(req.Prefill) != "" {
			qText += "\n\n" + req.Prefill
		}
		payload, _ := json.Marshal(map[string]any{
			"questions": []uiQ{{
				ID:       "q1",
				Header:   "Pi",
				Question: qText,
				IsOther:  req.Method != "select" || len(opts) == 0,
				Options:  opts,
			}},
		})
		a := agent.ApprovalRequest{
			ID:        domain.ID(),
			ItemID:    req.ID,
			Method:    "item/tool/requestUserInput",
			Summary:   agent.SafeText(string(payload), 8000),
			Digest:    domain.Digest(env.Raw),
			ExpiresAt: now.Add(ttl),
		}
		if err := t.sink.Approval(a); err != nil {
			_ = t.conn.respondUI(req.ID, map[string]any{"cancelled": true})
			return
		}
		t.pending[a.ID] = rpcPendingUI{
			reqID:   req.ID,
			method:  req.Method,
			options: append([]string(nil), req.Options...),
			expires: a.ExpiresAt,
		}
	default:
		_ = t.conn.respondUI(req.ID, map[string]any{"cancelled": true})
	}
}

func (t *rpcTurn) decide(id, decision string) {
	p, ok := t.pending[id]
	if !ok || t.cancelling {
		return
	}
	delete(t.pending, id)
	if p.method == "confirm" {
		switch decision {
		case "accept", "acceptForSession":
			_ = t.conn.respondUI(p.reqID, map[string]any{"confirmed": true})
		case "decline":
			_ = t.conn.respondUI(p.reqID, map[string]any{"confirmed": false})
		default:
			_ = t.conn.respondUI(p.reqID, map[string]any{"cancelled": true})
		}
		_ = t.sink.ApprovalResolved(id, "resolved")
		return
	}
	if strings.HasPrefix(decision, "answer:") {
		raw := strings.TrimPrefix(decision, "answer:")
		var parsed map[string][]string
		if json.Unmarshal([]byte(raw), &parsed) == nil {
			for _, vals := range parsed {
				if len(vals) > 0 {
					_ = t.conn.respondUI(p.reqID, map[string]any{"value": strings.Join(vals, "\n")})
					_ = t.sink.ApprovalResolved(id, "resolved")
					return
				}
			}
		}
	}
	_ = t.conn.respondUI(p.reqID, map[string]any{"cancelled": true})
	_ = t.sink.ApprovalResolved(id, "resolved")
}

func (t *rpcTurn) expire(now time.Time) {
	for id, p := range t.pending {
		if p.expires.IsZero() || now.Before(p.expires) {
			continue
		}
		_ = t.conn.respondUI(p.reqID, map[string]any{"cancelled": true})
		_ = t.sink.ApprovalResolved(id, "expired")
		delete(t.pending, id)
	}
}

func (t *rpcTurn) emitText(kind, chunk string) {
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
	title := "Assistant"
	if kind == "reasoning" {
		title = "Thinking"
	}
	_ = t.sink.Update(agent.Update{
		ID:     t.openID,
		Kind:   kind,
		Title:  title,
		Text:   chunk,
		Status: "inProgress",
		Append: true,
	})
}

func (t *rpcTurn) finishOpen(status string) {
	if t.openID == "" {
		return
	}
	title := "Assistant"
	if t.openKind == "reasoning" {
		title = "Thinking"
	}
	_ = t.sink.Update(agent.Update{ID: t.openID, Kind: t.openKind, Title: title, Status: status})
	t.openKind, t.openID = "", ""
}

func (t *rpcTurn) settleOpenRetries(status string) {
	if len(t.openRetries) == 0 {
		return
	}
	for _, u := range t.openRetries {
		u.Status = status
		_ = t.sink.Update(u)
	}
	t.openRetries = nil
}

func (t *rpcTurn) end(status string) {
	t.settleOpenRetries(status)
	t.finishOpen(status)
	for _, st := range t.tools {
		if st.status == "inProgress" {
			st.status = status
			t.emitTool(st)
		}
	}
}

func (t *rpcTurn) recordUsage(now time.Time, u rpcUsage, final bool) {
	out := u.Output + u.Reasoning
	total := max(u.TotalTokens, u.Input+u.CacheRead+u.CacheWrite+out)
	ctxTokens := u.Input + u.CacheRead + u.CacheWrite
	if ctxTokens > t.ctxTokens {
		t.ctxTokens = ctxTokens
	}
	ctxWin := t.ctxWindow
	if ctxWin <= 0 {
		ctxWin = domain.InferModelContextWindow("pi", t.model)
	}
	m := domain.UsageMetrics{
		InputTokens:      u.Input,
		CacheReadTokens:  u.CacheRead,
		CacheWriteTokens: u.CacheWrite,
		CacheKnown:       true,
		OutputTokens:     out,
		TotalTokens:      total,
		ContextTokens:    max(t.ctxTokens, ctxTokens),
		ContextWindow:    ctxWin,
	}
	if m.OutputTokens > 0 || m.TotalTokens > 0 || m.ContextTokens > 0 {
		t.speed.RecordStreamUsage(now, m, final)
		t.maybeEmitUsage(now, final)
	}
}

func (t *rpcTurn) maybeEmitUsage(now time.Time, force bool) {
	if !force && !t.lastUsage.IsZero() && now.Sub(t.lastUsage) < 250*time.Millisecond {
		return
	}
	t.lastUsage = now
	u := t.speed.Snapshot(now)
	if u.ContextWindow <= 0 {
		u.ContextWindow = t.ctxWindow
		if u.ContextWindow <= 0 {
			u.ContextWindow = domain.InferModelContextWindow("pi", t.model)
		}
	}
	if u.ContextTokens == 0 && t.ctxTokens > 0 {
		u.ContextTokens = t.ctxTokens
	}
	b, err := json.Marshal(u)
	if err != nil {
		return
	}
	_ = t.sink.Update(agent.Update{
		ID:     "usage-" + t.turnID,
		Kind:   "usage",
		Title:  "Usage",
		Text:   string(b),
		Status: "completed",
	})
}

func (t *rpcTurn) refreshSessionStats(ctx context.Context) {
	if !t.conn.alive() {
		return
	}
	stCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	var stats struct {
		Tokens struct {
			Input      int64 `json:"input"`
			Output     int64 `json:"output"`
			CacheRead  int64 `json:"cacheRead"`
			CacheWrite int64 `json:"cacheWrite"`
			Total      int64 `json:"total"`
		} `json:"tokens"`
		Cost         float64 `json:"cost"`
		ContextUsage *struct {
			Tokens        int64 `json:"tokens"`
			ContextWindow int64 `json:"contextWindow"`
		} `json:"contextUsage"`
	}
	if err := t.conn.call(stCtx, "get_session_stats", nil, &stats); err != nil {
		return
	}
	if stats.ContextUsage != nil {
		if stats.ContextUsage.Tokens > 0 {
			t.ctxTokens = stats.ContextUsage.Tokens
		}
		if stats.ContextUsage.ContextWindow > 0 {
			t.ctxWindow = stats.ContextUsage.ContextWindow
		}
	}
	now := time.Now()
	if stats.Tokens.Total > 0 || t.ctxTokens > 0 {
		m := domain.UsageMetrics{
			InputTokens:      stats.Tokens.Input,
			CacheReadTokens:  stats.Tokens.CacheRead,
			CacheWriteTokens: stats.Tokens.CacheWrite,
			CacheKnown:       true,
			OutputTokens:     stats.Tokens.Output,
			TotalTokens:      stats.Tokens.Total,
			ContextTokens:    t.ctxTokens,
			ContextWindow:    t.ctxWindow,
		}
		if m.ContextWindow <= 0 {
			m.ContextWindow = domain.InferModelContextWindow("pi", t.model)
		}
		t.speed.RecordStreamUsage(now, m, true)
		t.maybeEmitUsage(now, true)
	}
}

func (t *rpcTurn) finish(ctx context.Context, aborted bool, rpcErr error) (agent.Outcome, bool) {
	for id, p := range t.pending {
		_ = t.conn.respondUI(p.reqID, map[string]any{"cancelled": true})
		_ = t.sink.ApprovalResolved(id, "expired")
		delete(t.pending, id)
	}
	if rpcErr != nil {
		if t.cancelling {
			t.end("interrupted")
			return agent.Result(domain.Interrupted, "Pi confirmed interruption."), t.conn.alive()
		}
		t.end("failed")
		out := agent.Result(domain.Failed, rpcErr.Error())
		out.Retryable = agent.IsTransientRetryableError(out.Detail)
		out.SessionNotFound = isSessionNotFound(rpcErr)
		return out, false
	}
	t.refreshSessionStats(ctx)
	t.maybeEmitUsage(time.Now(), true)

	if aborted || t.cancelling || t.lastStopReason == "aborted" {
		t.end("interrupted")
		return agent.Result(domain.Interrupted, "Pi confirmed interruption."), t.conn.alive()
	}
	if t.lastStopReason == "error" || (t.lastErrorMsg != "" && t.lastStopReason != "stop" && t.lastStopReason != "toolUse") {
		detail := firstNonEmpty(t.lastErrorMsg, "Pi stopped with an error.")
		t.end("failed")
		out := agent.Result(domain.Failed, detail)
		out.Retryable = agent.IsTransientRetryableError(detail) && !agent.IsAuthOrVerificationError(detail)
		return out, t.conn.alive() && !agent.IsAuthOrVerificationError(detail)
	}
	if t.lastStopReason == "length" {
		t.end("completed")
		return agent.Result(domain.Completed, "Pi stopped because the response reached its token limit."), t.conn.alive()
	}
	t.end("completed")
	return agent.Result(domain.Completed, ""), t.conn.alive()
}

func compactJSON(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	var buf bytes.Buffer
	if json.Compact(&buf, trimmed) == nil {
		return buf.String()
	}
	return string(trimmed)
}

func marshalJSONString(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return "{}"
	}
	return string(b)
}
