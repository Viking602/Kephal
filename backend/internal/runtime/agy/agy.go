package agy

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/streamjson"
)

// Codec decodes AGY's print-mode stream-json output. It backs the legacy transport
// (StreamAdapter, KEPHAL_AGY_TRANSPORT=stream-json) and the CLI probes; live turns use the
// ACP adapter in acp.go.
type Codec struct{}

func (Codec) Name() string { return "AGY" }

func (c Codec) Args(t domain.Thread) []string {
	args, _ := c.ArgsFor(t, domain.RuntimeConfig{})
	return args
}

func (Codec) ArgsFor(t domain.Thread, cfg domain.RuntimeConfig) ([]string, error) {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	args := []string{"--input-format", "stream-json", "--output-format", "stream-json"}
	if !domain.IsReadOnlyAgentRole(t.Role) {
		args = append(args, PermissionArgs(mode)...)
	}
	if t.ProviderID != "" {
		args = append(args, "--conversation", t.ProviderID)
	}
	model := strings.TrimSpace(t.Model)
	if model == "" {
		model = strings.TrimSpace(cfg.Model)
	}
	if model != "" {
		args = append(args, "--model", model)
	}
	if domain.IsOrchestratorModel(model) {
		// AGY rejects `--effort` on Orchestrator models; Planner and Executor models/efforts
		// are supplied per-session via `--settings '{"orchestrator":{"planner":"...","executor":"..."}}'`.
		if settingsJSON := buildAGYOrchestratorSettingsJSON(domain.EffectiveOrchestratorConfig(t.Orchestrator, cfg.Orchestrator)); settingsJSON != "" {
			args = append(args, "--settings", settingsJSON)
		}
	} else if effort := domain.EffectiveEffort(t.Effort, cfg.Effort); effort != "" {
		args = append(args, "--effort", string(effort))
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, err
	}
	args = append(args, extra...)
	if domain.IsReadOnlyAgentRole(t.Role) {
		args = append(args, "--mode", "plan")
	}
	return args, nil
}

func (Codec) Input(text string) any {
	return map[string]any{"event": "user", "message": map[string]string{"content": text}}
}

func (Codec) InputWithAttachments(text string, attachments []domain.Attachment) any {
	if len(attachments) == 0 {
		return (Codec{}).Input(text)
	}
	body := strings.TrimSpace(text)
	if body == "" {
		body = "Please inspect the attachments."
	}
	return (Codec{}).Input(agent.AppendAttachmentPaths(body, attachments))
}

func cleanRawJSON(raw json.RawMessage) string {
	s := strings.TrimSpace(string(raw))
	if s == "" || s == "null" {
		return ""
	}
	return s
}

func mapAGYStepStatus(state string) string {
	switch strings.ToUpper(strings.TrimSpace(state)) {
	case "DONE", "COMPLETED", "SUCCESS":
		return "completed"
	case "ERROR", "FAILED":
		return "failed"
	case "CANCELLED", "CANCELED", "INTERRUPTED", "STOPPED":
		return "interrupted"
	default:
		return "inProgress"
	}
}

type agyUsage struct {
	Input              int64  `json:"input_tokens"`
	Output             int64  `json:"output_tokens"`
	Thinking           int64  `json:"thinking_tokens"`
	Total              int64  `json:"total_tokens"`
	CacheRead          *int64 `json:"cache_read_tokens"`
	CacheWrite         *int64 `json:"cache_write_tokens"`
	Cached             *int64 `json:"cached_tokens"`
	CacheReadInput     *int64 `json:"cache_read_input_tokens"`
	CacheCreationInput *int64 `json:"cache_creation_input_tokens"`
	ContextWindow      int64  `json:"context_window"`
	MaxContextTokens   int64  `json:"max_context_tokens"`
}

func (u agyUsage) toMetrics() *domain.UsageMetrics {
	var cacheRead, cacheWrite int64
	cacheKnown := false
	switch {
	case u.CacheRead != nil:
		cacheRead = *u.CacheRead
		cacheKnown = true
	case u.CacheReadInput != nil:
		cacheRead = *u.CacheReadInput
		cacheKnown = true
	case u.Cached != nil:
		cacheRead = *u.Cached
		cacheKnown = true
	}
	switch {
	case u.CacheWrite != nil:
		cacheWrite = *u.CacheWrite
		cacheKnown = true
	case u.CacheCreationInput != nil:
		cacheWrite = *u.CacheCreationInput
		cacheKnown = true
	}
	if cacheRead < 0 {
		cacheRead = 0
	}
	if cacheWrite < 0 {
		cacheWrite = 0
	}
	outTok := max(u.Output, u.Thinking)
	// Verified against live `agy --output-format stream-json`:
	//   - `input_tokens` is ALWAYS uncached (fresh) input tokens (e.g. 2286 uncached + 7968 cache_read_tokens)
	//   - `total_tokens` in AGY is often `input_tokens + output_tokens` (excluding cache_read_tokens),
	//     so normalize TotalTokens = max(u.Total, input + cacheRead + cacheWrite + output).
	// Only subtract cached_tokens from input_tokens if an OpenAI-style `cached_tokens` alias was used
	// AND input + output == total AND input >= cached_tokens.
	uncachedIn := u.Input
	if u.CacheRead == nil && u.CacheReadInput == nil && u.Cached != nil && cacheRead > 0 &&
		u.Total > 0 && u.Input+outTok == u.Total && u.Input >= cacheRead {
		uncachedIn -= cacheRead
	}
	sumAll := uncachedIn + cacheRead + cacheWrite + outTok
	total := max(u.Total, sumAll)
	if total <= 0 && outTok <= 0 && uncachedIn <= 0 && cacheRead <= 0 && cacheWrite <= 0 {
		return nil
	}
	ctxWin := max(u.ContextWindow, u.MaxContextTokens)
	return &domain.UsageMetrics{
		InputTokens:      uncachedIn,
		CacheReadTokens:  cacheRead,
		CacheWriteTokens: cacheWrite,
		CacheKnown:       cacheKnown || cacheRead > 0 || cacheWrite > 0,
		ContextTokens:    total,
		ContextWindow:    ctxWin,
		OutputTokens:     outTok,
		TotalTokens:      total,
	}
}

// NewDecoder returns a stateful per-turn AGY stream-json decoder.
// AGY's `step_update.usage` reports exact per-step usage for THIS turn, whereas
// `result.usage` on resumed conversations (`num_turns > 1`) is conversation-cumulative
// across all earlier turns. Summing distinct step_index usages per turn prevents
// double-counting prior turns and preserves multi-step totals even if interrupted.
func (Codec) NewDecoder() streamjson.Decoder {
	return &streamDecoder{
		stepUsages:         make(map[int]domain.UsageMetrics),
		latestStepIdx:      -1,
		latestAgentStep:    -1,
		checkedActiveThink: make(map[int]bool),
		tx:                 newAGYTranscriptSync(),
	}
}

type streamDecoder struct {
	convID             string
	stepUsages         map[int]domain.UsageMetrics
	latestStepIdx      int
	latestAgentStep    int
	contextWindow      int64
	checkedActiveThink map[int]bool
	tx                 *agyTranscriptSync
}

func (d *streamDecoder) sumStepUsages() *domain.UsageMetrics {
	if len(d.stepUsages) == 0 {
		return nil
	}
	var sum domain.UsageMetrics
	for _, u := range d.stepUsages {
		sum.InputTokens += u.InputTokens
		sum.CacheReadTokens += u.CacheReadTokens
		sum.CacheWriteTokens += u.CacheWriteTokens
		sum.OutputTokens += u.OutputTokens
		sum.TotalTokens += u.TotalTokens
		if u.CacheKnown {
			sum.CacheKnown = true
		}
		if u.ContextWindow > sum.ContextWindow {
			sum.ContextWindow = u.ContextWindow
		}
	}
	if d.latestStepIdx >= 0 {
		if last, ok := d.stepUsages[d.latestStepIdx]; ok && last.TotalTokens > 0 {
			sum.ContextTokens = last.TotalTokens
		}
	}
	if d.contextWindow > sum.ContextWindow {
		sum.ContextWindow = d.contextWindow
	}
	if all := sum.InputTokens + sum.CacheReadTokens + sum.CacheWriteTokens + sum.OutputTokens; all > sum.TotalTokens {
		sum.TotalTokens = all
	}
	return &sum
}

func (Codec) Decode(raw json.RawMessage) (streamjson.Event, error) {
	return (&streamDecoder{
		stepUsages:         make(map[int]domain.UsageMetrics),
		latestStepIdx:      -1,
		latestAgentStep:    -1,
		checkedActiveThink: make(map[int]bool),
		tx:                 newAGYTranscriptSync(),
	}).Decode(raw)
}

func (d *streamDecoder) Decode(raw json.RawMessage) (streamjson.Event, error) {
	var m struct {
		Event          string
		ConversationID string          `json:"conversation_id"`
		Message        json.RawMessage `json:"message"`
		Status         string          `json:"status"`
		Error          json.RawMessage `json:"error"`
		Init           struct {
			Model string `json:"model"`
		}
		Usage      *agyUsage       `json:"usage"`
		Checkpoint json.RawMessage `json:"checkpoint"`
		Step       struct {
			ConversationID string          `json:"conversation_id"`
			Type           string          `json:"step_type"`
			Text           string          `json:"text_delta"`
			FullText       string          `json:"text"`
			Content        json.RawMessage `json:"content"`
			ThinkingDelta  string          `json:"thinking_delta"`
			ThoughtDelta   string          `json:"thought_delta"`
			Thinking       string          `json:"thinking"`
			Thought        string          `json:"thought"`
			Name           string          `json:"tool_name"`
			Index          int             `json:"step_index"`
			State          string
			Error          json.RawMessage `json:"error"`
			Usage          *agyUsage       `json:"usage"`
			Tool           struct {
				Name                      string `json:"name"`
				Parameters, Output, Error json.RawMessage
				OutputDelta               string          `json:"output_delta"`
				Summary                   json.RawMessage `json:"summary"`
			} `json:"tool_info"`
			Plan json.RawMessage `json:"plan"`
		} `json:"step_update"`
		Result struct {
			ConversationID string          `json:"conversation_id"`
			Status         string          `json:"status"`
			Response       json.RawMessage `json:"response"`
			Message        json.RawMessage `json:"message"`
			Error          json.RawMessage `json:"error"`
			Usage          agyUsage        `json:"usage"`
		}
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return streamjson.Event{}, fmt.Errorf("decode AGY stream-json: %w", err)
	}
	out := streamjson.Event{SessionID: m.ConversationID}
	topMsg := decodeAGYText(m.Message)
	stepContent := decodeAGYText(m.Step.Content)
	toolSummary := decodeAGYText(m.Step.Tool.Summary)
	switch strings.ToLower(strings.TrimSpace(m.Event)) {
	case "init":
		if m.ConversationID != "" {
			d.convID = m.ConversationID
			d.tx.seedExisting(m.ConversationID)
		}
		out.Model = m.Init.Model
	case "step_update":
		if m.Step.ConversationID != "" {
			out.SessionID = m.Step.ConversationID
		}
		convID := firstNonEmpty(m.Step.ConversationID, m.ConversationID, d.convID)
		if convID != "" {
			d.convID = convID
		}
		if m.Step.Usage != nil {
			if u := m.Step.Usage.toMetrics(); u != nil {
				d.stepUsages[m.Step.Index] = *u
				if m.Step.Index >= d.latestStepIdx {
					d.latestStepIdx = m.Step.Index
				}
				if u.ContextWindow > d.contextWindow {
					d.contextWindow = u.ContextWindow
				}
				out.Usage = d.sumStepUsages()
			}
		}
		id := "step-" + strconv.Itoa(m.Step.Index)
		status := mapAGYStepStatus(m.Step.State)
		switch strings.ToLower(strings.TrimSpace(m.Step.Type)) {
		case "user_input":
			// Already recorded as the user's input bubble.
		case "agent_response":
			if m.Step.Index > d.latestAgentStep {
				d.latestAgentStep = m.Step.Index
			}
			if td := firstNonEmpty(m.Step.ThinkingDelta, m.Step.ThoughtDelta); td != "" {
				d.tx.markThinkingEmitted(m.Step.Index)
				out.Updates = append(out.Updates, agent.Update{ID: id + "-think", Kind: "reasoning", Title: "Thinking", Text: td, Status: status, Append: true})
			} else if tf := firstNonEmpty(m.Step.Thinking, m.Step.Thought); tf != "" {
				d.tx.markThinkingEmitted(m.Step.Index)
				out.Updates = append(out.Updates, agent.Update{ID: id + "-think", Kind: "reasoning", Title: "Thinking", Text: tf, Status: status})
			} else if convID != "" && (status != "inProgress" || !d.checkedActiveThink[m.Step.Index]) {
				// AGY CLI's stream-json stdout omits thinking text on agent_response frames
				// even when thinking_tokens > 0, while synchronously flushing the full thinking
				// text to transcript_full.jsonl for the same step_index.
				if status == "inProgress" {
					d.checkedActiveThink[m.Step.Index] = true
				}
				d.tx.sync(convID)
				if th := d.tx.takeThinking(m.Step.Index); th != "" {
					out.Updates = append(out.Updates, agent.Update{ID: id + "-think", Kind: "reasoning", Title: "Thinking", Text: th, Status: "completed"})
				}
			}
			if m.Step.Text != "" {
				out.Updates = append(out.Updates, agent.Update{ID: id, Kind: "assistant", Title: "AGY", Text: m.Step.Text, Status: status, Append: true})
			} else if full := firstNonEmpty(m.Step.FullText, stepContent); full != "" {
				out.Updates = append(out.Updates, agent.Update{ID: id, Kind: "assistant", Title: "AGY", Text: full, Status: status})
			} else if status != "inProgress" {
				// Terminal DONE/ERROR frame with empty text_delta must finalize streaming status.
				out.Updates = append(out.Updates, agent.Update{ID: id, Kind: "assistant", Title: "AGY", Status: status, Append: true})
			}
		case "thinking", "thought", "reasoning", "planner_thought":
			d.tx.markThinkingEmitted(m.Step.Index)
			if delta := firstNonEmpty(m.Step.Text, m.Step.ThinkingDelta, m.Step.ThoughtDelta); delta != "" {
				out.Updates = []agent.Update{{ID: id, Kind: "reasoning", Title: "Thinking", Text: delta, Status: status, Append: true}}
			} else if full := firstNonEmpty(m.Step.FullText, stepContent, m.Step.Thinking, m.Step.Thought); full != "" {
				out.Updates = []agent.Update{{ID: id, Kind: "reasoning", Title: "Thinking", Text: full, Status: status}}
			} else if status != "inProgress" {
				out.Updates = []agent.Update{{ID: id, Kind: "reasoning", Title: "Thinking", Status: status, Append: true}}
			}
		case "tool", "tool_info", "command", "shell":
			title := firstNonEmpty(m.Step.Name, m.Step.Tool.Name, m.Step.Type)
			rawParams := m.Step.Tool.Parameters
			plannerStep := -1
			if convID != "" {
				d.tx.sync(convID)
				rawParams, plannerStep = d.tx.enrichToolParams(m.Step.Index, title, rawParams)
				if plannerStep >= 0 {
					if th := d.tx.takeThinking(plannerStep); th != "" {
						out.Updates = append(out.Updates, agent.Update{
							ID:     "step-" + strconv.Itoa(plannerStep) + "-think",
							Kind:   "reasoning",
							Title:  "Thinking",
							Text:   th,
							Status: "completed",
						})
					}
				}
			}
			if agent.IsPlanToolName(title) {
				if rawPlan, planStatus, ok := agent.DecodeStepsPlan(rawParams); ok {
					out.Updates = append(out.Updates, agent.Update{
						ID:     "agy-plan",
						Kind:   "plan",
						Title:  "Plan",
						Text:   rawPlan,
						Status: planStatus,
					})
				}
				break
			}
			var parts []string
			if params := cleanRawJSON(rawParams); params != "" {
				parts = append(parts, params)
			}
			if output := cleanRawJSON(m.Step.Tool.Output); output != "" {
				parts = append(parts, output)
			} else if m.Step.Tool.OutputDelta != "" {
				parts = append(parts, m.Step.Tool.OutputDelta)
			} else if status != "inProgress" && convID != "" {
				if txOut := d.tx.toolOutput(m.Step.Index); txOut != "" {
					parts = append(parts, txOut)
				} else if toolSummary != "" && len(parts) == 0 {
					parts = append(parts, toolSummary)
				}
			} else if toolSummary != "" && len(parts) == 0 {
				parts = append(parts, toolSummary)
			}
			errRaw := cleanRawJSON(m.Step.Tool.Error)
			if errRaw == "" {
				errRaw = cleanRawJSON(m.Step.Error)
			}
			if errRaw != "" {
				status = "failed"
				parts = append(parts, errRaw)
				errorText := strings.ToLower(errRaw)
				out.Denied = strings.Contains(errorText, "permission") || strings.Contains(errorText, "approval")
			}
			out.Updates = append(out.Updates, agent.Update{ID: id, Kind: "tool", Title: title, Text: strings.Join(parts, "\n"), Status: status})
		case "plan", "task_plan", "todo", "checklist":
			if rawPlan, planStatus, ok := agent.DecodeStepsPlan(m.Step.Plan); ok {
				out.Updates = []agent.Update{{ID: "agy-plan", Kind: "plan", Title: "Plan", Text: rawPlan, Status: planStatus}}
			} else if txt := firstNonEmpty(m.Step.Text, m.Step.FullText, stepContent, decodeAGYText(m.Step.Plan)); txt != "" {
				out.Updates = []agent.Update{{ID: id, Kind: "plan", Title: "Plan", Text: txt, Status: status, Append: m.Step.Text != ""}}
			}
		case "checkpoint", "compaction", "context_compaction":
			title := "checkpoint"
			if strings.Contains(strings.ToLower(m.Step.Type), "compact") {
				title = "compact"
			}
			msgText := firstNonEmpty(m.Step.FullText, stepContent, m.Step.Text)
			b, _ := json.Marshal(map[string]any{"message": msgText, "trigger": "auto"})
			out.Updates = []agent.Update{{ID: id, Kind: "event", Title: title, Status: status, Text: string(b)}}
		case "error", "warning", "status", "system":
			kind := "diagnostic"
			title := strings.ToLower(strings.TrimSpace(m.Step.Type))
			if title == "status" || title == "system" {
				kind = "event"
				title = "status"
			}
			msgText := firstNonEmpty(m.Step.FullText, stepContent, m.Step.Text, cleanRawJSON(m.Step.Error))
			if msgText != "" {
				if title == "error" {
					status = "failed"
				} else if title == "warning" {
					status = "warning"
				}
				b, _ := json.Marshal(map[string]any{"message": msgText})
				out.Updates = []agent.Update{{ID: id, Kind: kind, Title: title, Status: status, Text: string(b)}}
			}
		case "subagent", "agent", "workflow":
			var parts []string
			if params := cleanRawJSON(m.Step.Tool.Parameters); params != "" {
				parts = append(parts, params)
			}
			if output := cleanRawJSON(m.Step.Tool.Output); output != "" {
				parts = append(parts, output)
			}
			if errRaw := cleanRawJSON(m.Step.Tool.Error); errRaw != "" {
				status = "failed"
				parts = append(parts, errRaw)
			}
			title := firstNonEmpty(m.Step.Name, m.Step.Tool.Name, "invoke_subagent")
			out.Updates = []agent.Update{{ID: id, Kind: "tool", Title: title, Text: strings.Join(parts, "\n"), Status: status}}
		}
	case "checkpoint", "compaction", "context_compacted":
		title := "checkpoint"
		if strings.Contains(strings.ToLower(m.Event), "compact") {
			title = "compact"
		}
		msgText := firstNonEmpty(decodeAGYCheckpoint(m.Checkpoint), topMsg)
		b, _ := json.Marshal(map[string]any{"message": msgText, "trigger": "auto"})
		out.Updates = append(out.Updates, agent.Update{
			ID:     title + "-" + domain.ID()[:8],
			Kind:   "event",
			Title:  title,
			Status: "completed",
			Text:   string(b),
		})
	case "usage", "token_usage":
		if m.Usage != nil {
			out.Usage = m.Usage.toMetrics()
		}
	case "error", "warning", "status", "rate_limit":
		ev := strings.ToLower(strings.TrimSpace(m.Event))
		kind, title, status := "diagnostic", ev, "warning"
		if ev == "error" {
			status = "failed"
		} else if ev == "status" {
			kind = "event"
		} else if ev == "rate_limit" {
			kind, title = "event", "ratelimit"
		}
		msgText := firstNonEmpty(topMsg, cleanRawJSON(m.Error), m.Status)
		if msgText != "" {
			b, _ := json.Marshal(map[string]any{"message": msgText, "status": m.Status})
			out.Updates = append(out.Updates, agent.Update{
				ID:     title + "-" + domain.ID()[:8],
				Kind:   kind,
				Title:  title,
				Status: status,
				Text:   string(b),
			})
		}
	case "result":
		if m.Result.ConversationID != "" {
			out.SessionID = m.Result.ConversationID
		}
		if convID := firstNonEmpty(m.Result.ConversationID, m.ConversationID, d.convID); convID != "" && d.latestAgentStep >= 0 {
			d.tx.sync(convID)
			if th := d.tx.takeThinking(d.latestAgentStep); th != "" {
				out.Updates = append(out.Updates, agent.Update{
					ID:     "step-" + strconv.Itoa(d.latestAgentStep) + "-think",
					Kind:   "reasoning",
					Title:  "Thinking",
					Text:   th,
					Status: "completed",
				})
			}
		}
		resResponse := decodeAGYText(m.Result.Response)
		resMessage := decodeAGYText(m.Result.Message)
		state, detail := domain.Completed, ""
		switch strings.ToUpper(strings.TrimSpace(m.Result.Status)) {
		case "SUCCESS", "COMPLETED", "":
			state = domain.Completed
		case "CANCELLED", "CANCELED":
			state = domain.Cancelled
			detail = firstNonEmpty(resMessage, "Cancelled.")
		case "INTERRUPTED":
			state = domain.Interrupted
			detail = firstNonEmpty(resMessage, "Interrupted.")
		default:
			state = domain.Failed
			detail = strings.TrimSpace(m.Result.Status + " " + resMessage + " " + cleanRawJSON(m.Result.Error))
		}
		if resResponse != "" {
			out.Updates = append(out.Updates, agent.Update{ID: "agy-reply", Kind: "assistant", Title: "AGY", Text: resResponse, Status: "completed"})
		}
		var finalUsage *domain.UsageMetrics
		if len(d.stepUsages) > 0 {
			finalUsage = d.sumStepUsages()
		} else {
			finalUsage = m.Result.Usage.toMetrics()
		}
		if finalUsage != nil {
			out.Usage = finalUsage
			out.Updates = append(out.Updates, agent.Update{ID: "usage", Kind: "usage", Title: "Session tokens", Text: domain.MarshalUsage(*finalUsage)})
		}
		result := agent.Result(state, detail)
		if state == domain.Failed && agent.IsBareVerificationError(detail) {
			result.Detail = agyVerificationRequiredMsg
			result.SilentRetry = true
		}
		out.Result = &result
	}
	return out, nil
}

func decodeAGYText(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	var parts []struct {
		Text    string `json:"text"`
		Content string `json:"content"`
	}
	if json.Unmarshal(raw, &parts) == nil {
		var out []string
		for _, p := range parts {
			if t := firstNonEmpty(p.Text, p.Content); t != "" {
				out = append(out, t)
			}
		}
		if len(out) > 0 {
			return strings.Join(out, "\n")
		}
	}
	var obj struct {
		Text    string `json:"text"`
		Content string `json:"content"`
		Message string `json:"message"`
		Summary string `json:"summary"`
	}
	if json.Unmarshal(raw, &obj) == nil {
		if t := firstNonEmpty(obj.Text, obj.Content, obj.Message, obj.Summary); t != "" {
			return t
		}
	}
	return trimmed
}

func decodeAGYCheckpoint(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return strings.TrimSpace(s)
	}
	var cp struct {
		Summary string `json:"summary"`
		Message string `json:"message"`
	}
	if json.Unmarshal(raw, &cp) == nil {
		return firstNonEmpty(cp.Summary, cp.Message)
	}
	return ""
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

func agyEnv(extra []domain.EnvVar) []string {
	env := agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID", agent.ToolTokenEnv}, extra)
	// Prevent AGY CLI from spawning its detached `--bg-updater` child on Windows,
	// which runs `agy.exe --version` without CREATE_NO_WINDOW / SW_HIDE and flashes
	// a visible console window whenever its 15-minute auto-update check TTL expires.
	return agent.WithDefaultEnv(env, domain.EnvVar{Key: "AGY_CLI_DISABLE_AUTO_UPDATE", Value: "true"})
}

// ProbeModels executes `agy models` and parses the live model catalog.
// It streams stdout without waiting on leaked background child FDs and ensures
// a valid working directory (home dir) so the AGY CLI never hangs on `/`.
func (Codec) ProbeModels(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) []domain.ModelInfo {
	probeCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	args := append(append([]string(nil), resolved.PrefixArgs...), "models")
	isolatedEnv, cleanupProbeHome := prepareAGYProbeHome(probeCtx, agyEnv(cfg.Env))
	defer cleanupProbeHome()
	cmd := exec.CommandContext(probeCtx, resolved.Path, args...)
	if probeHome := agyHomeDir(isolatedEnv); probeHome != "" {
		cmd.Dir = probeHome
	} else if home, err := os.UserHomeDir(); err == nil && home != "" {
		cmd.Dir = home
	}
	cmd.Env = isolatedEnv
	cmd.Stderr = io.Discard
	platform.Hide(cmd)

	stdout, childOut, err := platform.OpenChildOutputPipe()
	if err != nil {
		return nil
	}
	cmd.Stdout = childOut
	proc, err := platform.Start(cmd)
	_ = childOut.Close()
	if err != nil {
		_ = stdout.Close()
		return nil
	}
	defer func() {
		proc.Stop()
		_ = stdout.Close()
	}()

	var (
		mu       sync.Mutex
		buf      bytes.Buffer
		hasData  bool
		lastData time.Time
	)
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		tmp := make([]byte, 8192)
		for {
			n, rerr := stdout.Read(tmp)
			if n > 0 {
				mu.Lock()
				buf.Write(tmp[:min(n, (2<<20)-buf.Len())])
				hasData = true
				lastData = time.Now()
				mu.Unlock()
			}
			if rerr != nil {
				return
			}
		}
	}()

	waitDone := make(chan struct{})
	go func() {
		defer close(waitDone)
		_ = proc.Wait()
	}()

	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	var eofTimer *time.Timer
	var eofC <-chan time.Time

	for {
		select {
		case <-waitDone:
			select {
			case <-readDone:
			case <-time.After(100 * time.Millisecond):
			}
			if eofTimer != nil {
				eofTimer.Stop()
			}
			mu.Lock()
			raw := buf.String()
			mu.Unlock()
			return ParseModelsOutput(raw)
		case <-readDone:
			readDone = nil
			eofTimer = time.NewTimer(50 * time.Millisecond)
			eofC = eofTimer.C
		case <-eofC:
			cancel()
			mu.Lock()
			raw := buf.String()
			mu.Unlock()
			return ParseModelsOutput(raw)
		case <-tick.C:
			mu.Lock()
			got := hasData
			idle := time.Since(lastData)
			raw := buf.String()
			mu.Unlock()
			if got && idle >= 500*time.Millisecond {
				if parsed := ParseModelsOutput(raw); len(parsed) > 0 {
					cancel()
					return parsed
				}
			}
		case <-probeCtx.Done():
			if eofTimer != nil {
				eofTimer.Stop()
			}
			mu.Lock()
			raw := buf.String()
			mu.Unlock()
			return ParseModelsOutput(raw)
		}
	}
}

type agyEffortSuffix struct {
	idSuffix   string
	nameSuffix string
	effort     domain.EffortLevel
}

var agyEffortSuffixes = []agyEffortSuffix{
	{idSuffix: "-xhigh", nameSuffix: " (XHigh)", effort: domain.EffortXHigh},
	{idSuffix: "-medium", nameSuffix: " (Medium)", effort: domain.EffortMedium},
	{idSuffix: "-high", nameSuffix: " (High)", effort: domain.EffortHigh},
	{idSuffix: "-low", nameSuffix: " (Low)", effort: domain.EffortLow},
	{idSuffix: "-max", nameSuffix: " (Max)", effort: domain.EffortMax},
}

var agyEffortOrder = []domain.EffortLevel{
	domain.EffortLow,
	domain.EffortMedium,
	domain.EffortHigh,
	domain.EffortXHigh,
	domain.EffortMax,
}

func matchAGYEffortVariant(id, name string) (baseID, baseName string, effort domain.EffortLevel, ok bool) {
	lowID := strings.ToLower(id)
	lowName := strings.ToLower(name)
	for _, sfx := range agyEffortSuffixes {
		if strings.HasSuffix(lowID, sfx.idSuffix) && strings.HasSuffix(lowName, strings.ToLower(sfx.nameSuffix)) {
			bID := strings.TrimSpace(id[:len(id)-len(sfx.idSuffix)])
			bName := strings.TrimSpace(name[:len(name)-len(sfx.nameSuffix)])
			if bID != "" && bName != "" {
				return bID, bName, sfx.effort, true
			}
		}
	}
	return "", "", domain.EffortDefault, false
}

func splitAGYModelLine(line string) (string, string, bool) {
	// Strip any carriage-return spinner prefix if present.
	if idx := strings.LastIndexByte(line, '\r'); idx >= 0 {
		line = line[idx+1:]
	}
	line = strings.TrimSpace(line)
	if line == "" {
		return "", "", false
	}
	var id, name string
	if left, right, ok := strings.Cut(line, "\t"); ok {
		id, name = strings.TrimSpace(left), strings.TrimSpace(right)
	} else if idx := strings.Index(line, "  "); idx > 0 {
		id, name = strings.TrimSpace(line[:idx]), strings.TrimSpace(line[idx:])
	} else {
		return "", "", false
	}
	if id == "" || name == "" || strings.ContainsAny(id, " \t") {
		return "", "", false
	}
	for _, r := range id {
		if r > 127 {
			return "", "", false
		}
	}
	return id, name, true
}

// ParseModelsOutput parses stdout from `agy models` (both TSV and aligned-space
// column formats) and collapses multi-effort variants such as
// `gemini-4-neon-{low,medium,high,xhigh}` into base models with `Efforts`.
func ParseModelsOutput(raw string) []domain.ModelInfo {
	type parsedRow struct {
		id, name         string
		baseID, baseName string
		effort           domain.EffortLevel
		hasEffort        bool
	}
	var rows []parsedRow
	baseCounts := make(map[string]int)
	for _, line := range strings.Split(raw, "\n") {
		id, name, ok := splitAGYModelLine(line)
		if !ok {
			continue
		}
		bID, bName, eff, hasEff := matchAGYEffortVariant(id, name)
		if hasEff {
			baseCounts[strings.ToLower(bID)]++
		}
		rows = append(rows, parsedRow{
			id:        id,
			name:      name,
			baseID:    bID,
			baseName:  bName,
			effort:    eff,
			hasEffort: hasEff,
		})
	}

	out := make([]domain.ModelInfo, 0, len(rows))
	idxByID := make(map[string]int, len(rows))
	for _, row := range rows {
		if row.hasEffort && baseCounts[strings.ToLower(row.baseID)] >= 2 {
			key := strings.ToLower(row.baseID)
			if idx, exists := idxByID[key]; exists {
				if !containsEffort(out[idx].Efforts, row.effort) {
					out[idx].Efforts = append(out[idx].Efforts, row.effort)
				}
				continue
			}
			idxByID[key] = len(out)
			out = append(out, domain.ModelInfo{
				ID:            row.baseID,
				Name:          row.baseName,
				Efforts:       []domain.EffortLevel{row.effort},
				DefaultEffort: row.effort,
			})
			continue
		}
		key := strings.ToLower(row.id)
		if _, exists := idxByID[key]; exists {
			continue
		}
		idxByID[key] = len(out)
		out = append(out, domain.ModelInfo{
			ID:   row.id,
			Name: row.name,
		})
	}

	for i := range out {
		if len(out[i].Efforts) > 1 {
			ordered := make([]domain.EffortLevel, 0, len(out[i].Efforts))
			for _, lvl := range agyEffortOrder {
				if containsEffort(out[i].Efforts, lvl) {
					ordered = append(ordered, lvl)
				}
			}
			out[i].Efforts = ordered
		}
	}
	out = consolidateAGYOrchestratorModels(out)
	if len(out) > 0 {
		out[0].IsDefault = true
	}
	return out
}

// agyDefaultPlannerOrder and agyDefaultExecutorOrder mirror AGY CLI 1.5.14+'s
// built-in Orchestrator role lists, filtered dynamically against the live model catalog.
var (
	agyDefaultPlannerOrder  = []string{"gemini-4-neon", "gemini-4-carbon", "gemini-4-argon", "claude-opus-5-5"}
	agyDefaultExecutorOrder = []string{"gemini-4-hydrogen", "claude-sonnet-5-5"}
)

func buildAGYOrchestratorSettingsJSON(cfg *domain.OrchestratorConfig) string {
	norm := domain.NormalizeOrchestratorConfig(cfg)
	if norm == nil {
		return ""
	}
	planner := domain.OrchestratorVariantID(norm.PlannerModel, norm.PlannerEffort)
	executor := domain.OrchestratorVariantID(norm.ExecutorModel, norm.ExecutorEffort)
	if planner == "" && executor == "" {
		return ""
	}
	orch := make(map[string]string, 2)
	if planner != "" {
		orch["planner"] = planner
	}
	if executor != "" {
		orch["executor"] = executor
	}
	b, err := json.Marshal(map[string]any{"orchestrator": orch})
	if err != nil {
		return ""
	}
	return string(b)
}

func consolidateAGYOrchestratorModels(models []domain.ModelInfo) []domain.ModelInfo {
	var orchIndices []int
	for i, m := range models {
		if domain.IsOrchestratorModel(m.ID) {
			orchIndices = append(orchIndices, i)
		}
	}
	if len(orchIndices) == 0 {
		return models
	}

	// Build available base model lookup for filtering eligible Planner / Executor lists.
	liveByLower := make(map[string]string, len(models))
	var nonOrchIDs []string
	for _, m := range models {
		if domain.IsOrchestratorModel(m.ID) {
			continue
		}
		liveByLower[strings.ToLower(m.ID)] = m.ID
		nonOrchIDs = append(nonOrchIDs, m.ID)
	}

	pickRole := func(preferred []string) []string {
		out := make([]string, 0, len(preferred))
		for _, want := range preferred {
			if actual, ok := liveByLower[strings.ToLower(want)]; ok {
				out = append(out, actual)
			}
		}
		if len(out) == 0 && len(nonOrchIDs) > 0 {
			return append([]string(nil), nonOrchIDs...)
		}
		return out
	}

	planners := pickRole(agyDefaultPlannerOrder)
	executors := pickRole(agyDefaultExecutorOrder)
	roleOpts := &domain.OrchestratorRoleOptions{
		Planners:  planners,
		Executors: executors,
	}
	if len(planners) > 0 {
		roleOpts.DefaultPlanner = planners[0]
	}
	if len(executors) > 0 {
		roleOpts.DefaultExecutor = executors[0]
	}

	firstIdx := orchIndices[0]
	primary := models[firstIdx]
	primary.Orchestrator = roleOpts
	if len(orchIndices) >= 2 {
		// Multiple orchestrator entries (Neon / Carbon / Argon) collapse into a single
		// Orchestrator row matching AGY CLI 1.5.14+'s `/model` selector while keeping all
		// raw IDs as Aliases so existing sessions continue matching seamlessly.
		primary.Name = "Orchestrator"
		aliases := make([]string, 0, len(orchIndices)-1)
		for _, idx := range orchIndices[1:] {
			aliases = append(aliases, models[idx].ID)
		}
		primary.Aliases = aliases
	}

	out := make([]domain.ModelInfo, 0, len(models)-len(orchIndices)+1)
	for i, m := range models {
		if i == firstIdx {
			out = append(out, primary)
			continue
		}
		if domain.IsOrchestratorModel(m.ID) {
			continue
		}
		out = append(out, m)
	}
	return out
}

func containsEffort(list []domain.EffortLevel, target domain.EffortLevel) bool {
	for _, item := range list {
		if item == target {
			return true
		}
	}
	return false
}

// ProbeCommands discovers AGY's built-in slash commands and installed skills.
func (Codec) ProbeCommands(_ context.Context, _ platform.ResolvedExecutable, _ domain.RuntimeConfig) []domain.AgentCommand {
	return agent.DiscoverRuntimeCommands("agy", "", nil)
}

// PermissionArgs maps a Kephal permission mode to AGY CLI flags. Shared by the
// chat adapter and interactive CLI terminal tabs.
func PermissionArgs(mode domain.PermissionMode) []string {
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeFullAccess:
		return []string{"--dangerously-skip-permissions"}
	case domain.ModeAuto:
		return []string{"--mode", "auto"}
	case domain.ModeAutoAcceptEdits:
		return []string{"--mode", "accept-edits"}
	default:
		return nil
	}
}
