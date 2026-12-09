package claude

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	goruntime "runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/stdio"
	"kephal/internal/runtime/streamjson"
)

type Codec struct{}

func Adapter(exe string) streamjson.Adapter {
	return streamjson.Adapter{
		Codec:       Codec{},
		Command:     "claude",
		Executable:  exe,
		Restriction: "Supports supervised plan, auto-accept edits, auto, and full-access modes.",
		Pool:        streamjson.NewPool(),
	}
}

func (Codec) Name() string { return "Claude Code" }

func (c Codec) Args(t domain.Thread) []string {
	args, _ := c.ArgsFor(t, domain.RuntimeConfig{})
	return args
}

func (Codec) ArgsFor(t domain.Thread, cfg domain.RuntimeConfig) ([]string, error) {
	model := strings.TrimSpace(t.Model)
	if model == "" {
		model = strings.TrimSpace(cfg.Model)
	}

	// Lightweight title generation runs stay strictly read-only with no tools, hooks, MCP, or session writes.
	//
	// disableAllHooks is intentional for these internal one-shot calls (title,
	// reviewer, catalog probe): they run without tools, so tool guards have nothing
	// to guard, and firing the user's SessionStart/Stop/UserPromptSubmit hooks for
	// Kephal's own bookkeeping would cause side effects (notifications, blocked
	// stops) the user never asked for. Real agent sessions get their hook set from
	// the isolated profile's --settings file (see extensions.claudeMaterializer),
	// which never sets disableAllHooks.
	if t.Role == "title" {
		args := []string{
			"-p", "--input-format", "stream-json", "--output-format", "stream-json",
			"--verbose", "--no-session-persistence",
			"--permission-mode", "plan",
			"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
			"--tools", "", "--setting-sources", "", "--settings", `{"disableAllHooks":true}`,
		}
		if model != "" {
			args = append(args, "--model", model)
		}
		if effort := domain.EffectiveEffort(t.Effort, cfg.Effort); effort != "" {
			args = append(args, "--effort", string(effort))
		}
		return args, nil
	}

	// Independent code reviewers stay strictly read-only with no tools or hooks,
	// regardless of the runtime's default permission mode or extra flags.
	if t.Role == "reviewer" {
		args := []string{
			"-p", "--input-format", "stream-json", "--output-format", "stream-json",
			"--verbose", "--include-partial-messages",
			"--permission-mode", "plan",
			"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
			"--tools", "", "--setting-sources", "", "--settings", `{"disableAllHooks":true}`,
			"--json-schema", reviewSchema,
		}
		if model != "" {
			args = append(args, "--model", model)
		}
		if t.ProviderID != "" {
			args = append(args, "--resume", t.ProviderID)
		}
		return args, nil
	}

	if domain.IsReadOnlyAgentRole(t.Role) {
		args := []string{
			"-p", "--input-format", "stream-json", "--output-format", "stream-json",
			"--verbose", "--include-partial-messages",
		}
		if t.ProviderID != "" {
			args = append(args, "--resume", t.ProviderID)
		}
		if model != "" {
			args = append(args, "--model", model)
		}
		if effort := domain.EffectiveEffort(t.Effort, cfg.Effort); effort != "" {
			args = append(args, "--effort", string(effort))
		}
		extra, err := agent.SplitArgs(cfg.ExtraArgs)
		if err != nil {
			return nil, err
		}
		args = append(args, extra...)
		args = append(args,
			"--permission-mode", "plan",
			"--permission-prompts", "none",
			"--tools", "Read,Glob,Grep",
			"--disallowedTools", "Bash,PowerShell,Edit,Write,MultiEdit,NotebookEdit",
		)
		if t.Role == domain.RoleDAGNodeReadOnly {
			args = append(args, "--allowedTools", "mcp__"+domain.BuiltinWorkspaceMCPID+"__*")
		}
		return args, nil
	}

	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	args := []string{
		"-p", "--input-format", "stream-json", "--output-format", "stream-json",
		"--verbose", "--include-partial-messages",
	}
	args = append(args, PermissionArgs(mode)...)
	if mode == domain.ModeApprovalRequired {
		args = append(args,
			"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
			"--tools", "Read,Glob,Grep",
		)
	} else {
		args = append(args, "--tools", "default")
	}
	if t.ProviderID != "" {
		args = append(args, "--resume", t.ProviderID)
	}
	if model != "" {
		args = append(args, "--model", model)
	}
	if effort := domain.EffectiveEffort(t.Effort, cfg.Effort); effort != "" {
		args = append(args, "--effort", string(effort))
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, err
	}
	args = append(args, extra...)
	return args, nil
}

const reviewSchema = `{"type":"object","properties":{"decision":{"type":"string","enum":["accepted","revision_requested","blocked"]},"findings":{"type":"array","items":{"type":"object","properties":{"file":{"type":"string"},"line":{"type":"integer"},"issue":{"type":"string"}},"required":["file","line","issue"],"additionalProperties":false}}},"required":["decision","findings"],"additionalProperties":false}`

func (Codec) Input(text string) any {
	return map[string]any{"type": "user", "message": map[string]string{"role": "user", "content": text}}
}

func (Codec) InputWithAttachments(text string, attachments []domain.Attachment) any {
	if len(attachments) == 0 {
		return (Codec{}).Input(text)
	}
	const maxImageBytes = 15 << 20
	blocks := make([]map[string]any, 0, 1+len(attachments))
	for _, att := range attachments {
		mime, path := att.ImageMIME(), strings.TrimSpace(att.Path)
		if mime == "" || path == "" {
			continue
		}
		b, err := os.ReadFile(path)
		if err != nil || len(b) == 0 || len(b) > maxImageBytes {
			continue
		}
		blocks = append(blocks, map[string]any{
			"type": "image",
			"source": map[string]any{
				"type":       "base64",
				"media_type": mime,
				"data":       base64.StdEncoding.EncodeToString(b),
			},
		})
	}
	body := strings.TrimSpace(text)
	if body == "" {
		body = "Please inspect the attachments."
	}
	blocks = append(blocks, map[string]any{"type": "text", "text": agent.AppendAttachmentPaths(body, attachments)})
	return map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": blocks}}
}

type block struct {
	Type, Text, Thinking, ID, Name string
	Input                          json.RawMessage
	ToolUseID                      string `json:"tool_use_id"`
	IsError                        bool   `json:"is_error"`
	Content                        json.RawMessage
}

type activeToolBlock struct {
	id           string
	name         string
	buf          strings.Builder
	emittedBytes int
}

type claudeUsage struct {
	InputTokens              int64  `json:"input_tokens"`
	OutputTokens             int64  `json:"output_tokens"`
	CacheReadInputTokens     *int64 `json:"cache_read_input_tokens"`
	CacheCreationInputTokens *int64 `json:"cache_creation_input_tokens"`
}

func (u claudeUsage) toMetrics() (domain.UsageMetrics, bool) {
	var cacheRead, cacheWrite int64
	cacheKnown := false
	if u.CacheReadInputTokens != nil {
		cacheRead = *u.CacheReadInputTokens
		cacheKnown = true
	}
	if u.CacheCreationInputTokens != nil {
		cacheWrite = *u.CacheCreationInputTokens
		cacheKnown = true
	}
	if cacheRead < 0 {
		cacheRead = 0
	}
	if cacheWrite < 0 {
		cacheWrite = 0
	}
	total := u.InputTokens + cacheRead + cacheWrite + u.OutputTokens
	if total <= 0 && u.OutputTokens <= 0 && !cacheKnown {
		return domain.UsageMetrics{}, false
	}
	return domain.UsageMetrics{
		InputTokens:      u.InputTokens,
		CacheReadTokens:  cacheRead,
		CacheWriteTokens: cacheWrite,
		CacheKnown:       cacheKnown || cacheRead > 0 || cacheWrite > 0,
		OutputTokens:     u.OutputTokens,
		TotalTokens:      total,
	}, total > 0 || u.OutputTokens > 0
}

type claudeModelUsage struct {
	InputTokens              int64 `json:"inputTokens"`
	OutputTokens             int64 `json:"outputTokens"`
	CacheReadInputTokens     int64 `json:"cacheReadInputTokens"`
	CacheCreationInputTokens int64 `json:"cacheCreationInputTokens"`
	ContextWindow            int64 `json:"contextWindow"`
}

type streamDecoder struct {
	blocks            map[int]*activeToolBlock
	planToolIDs       map[string]bool
	thinkingBlocks    map[int]bool
	streamedThinking  map[int]bool
	textBlocks        map[int]bool
	streamedText      map[int]bool
	msgUsages         map[string]domain.UsageMetrics
	activeMsgID       string
	msgSeq            int
	lastContextTokens int64
	contextWindow     int64
}

func (Codec) NewDecoder() streamjson.Decoder {
	return &streamDecoder{
		blocks:           make(map[int]*activeToolBlock, 4),
		planToolIDs:      make(map[string]bool, 4),
		thinkingBlocks:   make(map[int]bool, 2),
		streamedThinking: make(map[int]bool, 2),
		textBlocks:       make(map[int]bool, 2),
		streamedText:     make(map[int]bool, 2),
		msgUsages:        make(map[string]domain.UsageMetrics, 4),
	}
}

func (Codec) Decode(raw json.RawMessage) (streamjson.Event, error) {
	return (&streamDecoder{
		blocks:           make(map[int]*activeToolBlock, 4),
		planToolIDs:      make(map[string]bool, 4),
		thinkingBlocks:   make(map[int]bool, 2),
		streamedThinking: make(map[int]bool, 2),
		textBlocks:       make(map[int]bool, 2),
		streamedText:     make(map[int]bool, 2),
		msgUsages:        make(map[string]domain.UsageMetrics, 4),
	}).Decode(raw)
}

func (d *streamDecoder) mergeMsgUsage(id string, u domain.UsageMetrics) *domain.UsageMetrics {
	if id == "" {
		if d.activeMsgID == "" {
			d.msgSeq++
			d.activeMsgID = "msg-" + strconv.Itoa(d.msgSeq)
		}
		id = d.activeMsgID
	} else {
		d.activeMsgID = id
	}
	cur := d.msgUsages[id]
	if u.InputTokens > cur.InputTokens {
		cur.InputTokens = u.InputTokens
	}
	if u.CacheReadTokens > cur.CacheReadTokens {
		cur.CacheReadTokens = u.CacheReadTokens
	}
	if u.CacheWriteTokens > cur.CacheWriteTokens {
		cur.CacheWriteTokens = u.CacheWriteTokens
	}
	if u.OutputTokens > cur.OutputTokens {
		cur.OutputTokens = u.OutputTokens
	}
	if u.CacheKnown || cur.CacheReadTokens > 0 || cur.CacheWriteTokens > 0 {
		cur.CacheKnown = true
	}
	cur.TotalTokens = cur.InputTokens + cur.CacheReadTokens + cur.CacheWriteTokens + cur.OutputTokens
	d.msgUsages[id] = cur
	if cur.TotalTokens > 0 {
		d.lastContextTokens = cur.TotalTokens
	}
	return d.sumMsgUsages()
}

func (d *streamDecoder) sumMsgUsages() *domain.UsageMetrics {
	if len(d.msgUsages) == 0 {
		return nil
	}
	var sum domain.UsageMetrics
	for _, u := range d.msgUsages {
		sum.InputTokens += u.InputTokens
		sum.CacheReadTokens += u.CacheReadTokens
		sum.CacheWriteTokens += u.CacheWriteTokens
		sum.OutputTokens += u.OutputTokens
		sum.TotalTokens += u.TotalTokens
		if u.CacheKnown {
			sum.CacheKnown = true
		}
	}
	sum.ContextTokens = d.lastContextTokens
	sum.ContextWindow = d.contextWindow
	if sum.TotalTokens <= 0 && sum.OutputTokens <= 0 {
		return nil
	}
	return &sum
}

func formatClaudeTodoPlan(rawInput json.RawMessage) (string, string, bool) {
	return agent.DecodeStepsPlan(rawInput)
}

func (d *streamDecoder) Decode(raw json.RawMessage) (streamjson.Event, error) {
	var m struct {
		Type, Subtype, Model string
		RequestID            string          `json:"request_id"`
		Request              json.RawMessage `json:"request"`
		Result               json.RawMessage `json:"result"`
		SessionID            string          `json:"session_id"`
		ParentToolUseID      string          `json:"parent_tool_use_id"`
		IsError              bool            `json:"is_error"`
		IsReplay             bool            `json:"isReplay"`
		Error                json.RawMessage `json:"error"`
		Errors               []json.RawMessage
		Status               json.RawMessage `json:"status"`
		Summary              string          `json:"summary"`
		StructuredOutput     json.RawMessage `json:"structured_output"`
		PermissionDenials    []struct {
			ToolName string `json:"tool_name"`
		} `json:"permission_denials"`
		Usage           claudeUsage                 `json:"usage"`
		ModelUsage      map[string]claudeModelUsage `json:"modelUsage"`
		CompactMetadata *struct {
			Trigger    string `json:"trigger"`
			PreTokens  int64  `json:"pre_tokens"`
			PostTokens int64  `json:"post_tokens"`
		} `json:"compact_metadata"`
		CompactMetadataCamel *struct {
			Trigger    string `json:"trigger"`
			PreTokens  int64  `json:"preTokens"`
			PostTokens int64  `json:"postTokens"`
		} `json:"compactMetadata"`
		// Hook / background task system fields
		HookID           string   `json:"hook_id"`
		HookName         string   `json:"hook_name"`
		HookEvent        string   `json:"hook_event"`
		Outcome          string   `json:"outcome"`
		Output           string   `json:"output"`
		Stderr           string   `json:"stderr"`
		TaskID           string   `json:"task_id"`
		ToolUseID        string   `json:"tool_use_id"`
		ToolName         string   `json:"tool_name"`
		Description      string   `json:"description"`
		TaskType         string   `json:"task_type"`
		LastToolName     string   `json:"last_tool_name"`
		ElapsedSeconds   float64  `json:"elapsed_time_seconds"`
		IsAuthenticating bool     `json:"isAuthenticating"`
		AuthOutput       []string `json:"output_lines"`
		RateLimitInfo    *struct {
			Status             string  `json:"status"`
			ResetsAt           int64   `json:"resetsAt"`
			ResetsAtSnake      int64   `json:"resets_at"`
			Utilization        float64 `json:"utilization"`
			RateLimitType      string  `json:"rateLimitType"`
			RateLimitTypeSnake string  `json:"rate_limit_type"`
		} `json:"rate_limit_info"`
		Message struct {
			ID      string
			Model   string
			Content json.RawMessage
			Usage   *claudeUsage `json:"usage"`
		}
		Event struct {
			Type         string
			Index        int
			ContentBlock *struct {
				Type string `json:"type"`
				ID   string `json:"id"`
				Name string `json:"name"`
			} `json:"content_block"`
			Delta struct {
				Type        string `json:"type"`
				Text        string `json:"text"`
				Thinking    string `json:"thinking"`
				PartialJSON string `json:"partial_json"`
			} `json:"delta"`
			Message *struct {
				ID    string      `json:"id"`
				Model string      `json:"model"`
				Usage claudeUsage `json:"usage"`
			} `json:"message"`
			Usage claudeUsage `json:"usage"`
		}
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return streamjson.Event{}, fmt.Errorf("decode Claude stream-json: %w", err)
	}
	out := streamjson.Event{SessionID: m.SessionID}
	if m.IsReplay {
		return out, nil
	}
	msgBlocks := decodeClaudeBlocks(m.Message.Content)
	statusText := decodeClaudeText(m.Status)
	errText, errCode := decodeClaudeError(m.Error)
	resultText := decodeClaudeText(m.Result)
	// Nested subagent messages carry parent_tool_use_id; keep their internal text/tool
	// frames from polluting the parent timeline and instead surface child tool steps
	// on the parent Agent/Task subagent card.
	if parentID := strings.TrimSpace(m.ParentToolUseID); parentID != "" &&
		m.Type != "control_request" && m.Type != "control_cancel_request" && m.Type != "result" {
		switch m.Type {
		case "assistant":
			for _, item := range msgBlocks {
				if item.Type == "tool_use" && strings.TrimSpace(item.Name) != "" {
					out.ChildSteps = append(out.ChildSteps, streamjson.SubagentStep{
						ParentID: parentID,
						Tool:     strings.TrimSpace(item.Name),
						Target:   summarizeChildToolTarget(item.Input),
						Status:   "completed",
					})
				}
			}
		case "tool_progress":
			if strings.TrimSpace(m.ToolName) != "" {
				target := ""
				if m.ElapsedSeconds >= 1 {
					target = fmt.Sprintf("%.0fs", m.ElapsedSeconds)
				}
				out.ChildSteps = append(out.ChildSteps, streamjson.SubagentStep{
					ParentID: parentID,
					Tool:     strings.TrimSpace(m.ToolName),
					Target:   target,
					Status:   "inProgress",
				})
			}
		}
		return out, nil
	}

	switch m.Type {
	case "system":
		switch m.Subtype {
		case "init":
			out.Model = m.Model
		case "compact_boundary":
			trigger := "auto"
			var preTok, postTok int64
			if m.CompactMetadata != nil {
				if m.CompactMetadata.Trigger != "" {
					trigger = m.CompactMetadata.Trigger
				}
				preTok, postTok = m.CompactMetadata.PreTokens, m.CompactMetadata.PostTokens
			} else if m.CompactMetadataCamel != nil {
				if m.CompactMetadataCamel.Trigger != "" {
					trigger = m.CompactMetadataCamel.Trigger
				}
				preTok, postTok = m.CompactMetadataCamel.PreTokens, m.CompactMetadataCamel.PostTokens
			}
			if postTok > 0 {
				d.lastContextTokens = postTok
			}
			b, _ := json.Marshal(map[string]any{
				"trigger":    trigger,
				"preTokens":  preTok,
				"postTokens": postTok,
			})
			out.Updates = append(out.Updates, agent.Update{
				ID:     "compact-" + domain.ID()[:8],
				Kind:   "event",
				Title:  "compact",
				Status: "completed",
				Text:   string(b),
			})
		case "status":
			if st := strings.TrimSpace(statusText); st != "" {
				b, _ := json.Marshal(map[string]any{"status": st})
				out.Updates = append(out.Updates, agent.Update{
					ID:     "claude-status",
					Kind:   "event",
					Title:  "status",
					Status: "inProgress",
					Text:   string(b),
				})
			}
		case "hook_started", "hook_progress", "hook_response":
			hid := strings.TrimSpace(m.HookID)
			if hid == "" {
				hid = strings.TrimSpace(m.HookName)
			}
			if hid == "" {
				hid = domain.ID()[:8]
			}
			status := "inProgress"
			if m.Subtype == "hook_response" {
				if strings.EqualFold(m.Outcome, "error") || strings.EqualFold(m.Outcome, "failed") || strings.EqualFold(m.Outcome, "blocked") {
					status = "failed"
				} else {
					status = "completed"
				}
			}
			msgText := strings.TrimSpace(m.Output)
			if errTxt := strings.TrimSpace(m.Stderr); errTxt != "" {
				if msgText != "" {
					msgText += "\n" + errTxt
				} else {
					msgText = errTxt
				}
			}
			b, _ := json.Marshal(map[string]any{
				"eventName":   m.HookEvent,
				"handlerType": m.HookName,
				"status":      m.Outcome,
				"message":     msgText,
			})
			out.Updates = append(out.Updates, agent.Update{
				ID:     "hook-" + hid,
				Kind:   "event",
				Title:  "hook",
				Status: status,
				Text:   string(b),
			})
		case "task_started", "task_progress", "task_notification":
			tid := strings.TrimSpace(m.ToolUseID)
			if tid == "" {
				tid = strings.TrimSpace(m.TaskID)
			}
			if tid == "" {
				break
			}
			if m.Subtype == "task_progress" && strings.TrimSpace(m.LastToolName) != "" {
				out.ChildSteps = append(out.ChildSteps, streamjson.SubagentStep{
					ParentID: tid,
					Tool:     strings.TrimSpace(m.LastToolName),
					Target:   strings.TrimSpace(m.Description),
					Status:   "inProgress",
				})
				break
			}
			status := "inProgress"
			if m.Subtype == "task_notification" {
				switch strings.ToLower(strings.TrimSpace(statusText)) {
				case "failed", "error":
					status = "failed"
				case "stopped", "cancelled", "interrupted":
					status = "interrupted"
				default:
					status = "completed"
				}
			}
			payload := map[string]any{
				"provider":    "claude",
				"taskId":      m.TaskID,
				"description": strings.TrimSpace(m.Description),
				"agentType":   strings.TrimSpace(m.TaskType),
				"output":      strings.TrimSpace(m.Summary),
			}
			if raw, err := json.Marshal(payload); err == nil {
				out.Updates = append(out.Updates, agent.Update{
					ID:     "task-" + tid,
					Kind:   "tool",
					Title:  "Agent",
					Status: status,
					Text:   string(raw),
				})
			}
		}

	case "stream_event":
		switch m.Event.Type {
		case "message_start":
			clear(d.thinkingBlocks)
			clear(d.streamedThinking)
			clear(d.textBlocks)
			clear(d.streamedText)
			if m.Event.Message != nil {
				if m.Event.Message.Model != "" {
					out.Model = m.Event.Message.Model
				}
				msgID := strings.TrimSpace(m.Event.Message.ID)
				if msgID == "" {
					d.msgSeq++
					msgID = "msg-" + strconv.Itoa(d.msgSeq)
				}
				d.activeMsgID = msgID
				if um, ok := m.Event.Message.Usage.toMetrics(); ok {
					out.Usage = d.mergeMsgUsage(msgID, um)
				}
			}
		case "content_block_start":
			if m.Event.ContentBlock != nil {
				switch m.Event.ContentBlock.Type {
				case "text":
					d.textBlocks[m.Event.Index] = true
				case "thinking":
					d.thinkingBlocks[m.Event.Index] = true
					out.Updates = append(out.Updates, agent.Update{
						ID:     "claude-think-" + strconv.Itoa(m.Event.Index),
						Kind:   "reasoning",
						Title:  "Thinking",
						Status: "inProgress",
					})
				case "tool_use":
					if m.Event.ContentBlock.ID != "" {
						b := &activeToolBlock{
							id:   m.Event.ContentBlock.ID,
							name: m.Event.ContentBlock.Name,
						}
						d.blocks[m.Event.Index] = b
						if agent.IsPlanToolName(b.name) {
							d.planToolIDs[b.id] = true
						} else {
							out.Updates = append(out.Updates, agent.Update{
								ID:     b.id,
								Kind:   "tool",
								Title:  b.name,
								Status: "inProgress",
							})
						}
					}
				}
			}
		case "content_block_delta":
			switch m.Event.Delta.Type {
			case "text_delta":
				if m.Event.Delta.Text != "" {
					d.textBlocks[m.Event.Index] = true
					d.streamedText[m.Event.Index] = true
				}
				out.Updates = []agent.Update{{ID: "claude-text-" + strconv.Itoa(m.Event.Index),
					Kind: "assistant", Title: "Claude Code", Text: m.Event.Delta.Text, Status: "inProgress", Append: true}}
			case "thinking_delta":
				if m.Event.Delta.Thinking != "" {
					d.thinkingBlocks[m.Event.Index] = true
					d.streamedThinking[m.Event.Index] = true
					out.Updates = []agent.Update{{ID: "claude-think-" + strconv.Itoa(m.Event.Index),
						Kind: "reasoning", Title: "Thinking", Text: m.Event.Delta.Thinking, Status: "inProgress", Append: true}}
				}
			case "input_json_delta":
				if chunk := m.Event.Delta.PartialJSON; chunk != "" {
					out.DeltaText = chunk
					if b := d.blocks[m.Event.Index]; b != nil {
						b.buf.WriteString(chunk)
						if agent.IsPlanToolName(b.name) {
							d.planToolIDs[b.id] = true
							if planJSON, planStatus, ok := formatClaudeTodoPlan(json.RawMessage(b.buf.String())); ok {
								out.Updates = append(out.Updates, agent.Update{
									ID:     "claude-plan",
									Kind:   "plan",
									Title:  "Plan",
									Text:   planJSON,
									Status: planStatus,
								})
							}
						} else if b.buf.Len()-b.emittedBytes >= 48 || strings.Contains(chunk, `\n`) {
							b.emittedBytes = b.buf.Len()
							out.Updates = append(out.Updates, agent.Update{
								ID:     b.id,
								Kind:   "tool",
								Title:  b.name,
								Text:   b.buf.String(),
								Status: "inProgress",
							})
						}
					}
				}
			}
		case "content_block_stop":
			if d.thinkingBlocks[m.Event.Index] {
				out.Updates = append(out.Updates, agent.Update{
					ID:     "claude-think-" + strconv.Itoa(m.Event.Index),
					Kind:   "reasoning",
					Title:  "Thinking",
					Status: "completed",
					Append: true,
				})
				delete(d.thinkingBlocks, m.Event.Index)
			}
			if d.textBlocks[m.Event.Index] {
				if d.streamedText[m.Event.Index] {
					out.Updates = append(out.Updates, agent.Update{
						ID:     "claude-text-" + strconv.Itoa(m.Event.Index),
						Kind:   "assistant",
						Title:  "Claude Code",
						Status: "completed",
						Append: true,
					})
				}
				delete(d.textBlocks, m.Event.Index)
			}
			if b := d.blocks[m.Event.Index]; b != nil {
				if b.buf.Len() > 0 {
					if agent.IsPlanToolName(b.name) {
						d.planToolIDs[b.id] = true
						if planJSON, planStatus, ok := formatClaudeTodoPlan(json.RawMessage(b.buf.String())); ok {
							out.Updates = append(out.Updates, agent.Update{
								ID:     "claude-plan",
								Kind:   "plan",
								Title:  "Plan",
								Text:   planJSON,
								Status: planStatus,
							})
						}
					} else if b.buf.Len() > b.emittedBytes {
						out.Updates = append(out.Updates, agent.Update{
							ID:     b.id,
							Kind:   "tool",
							Title:  b.name,
							Text:   b.buf.String(),
							Status: "inProgress",
						})
					}
				}
				delete(d.blocks, m.Event.Index)
			}
		case "message_delta":
			if um, ok := m.Event.Usage.toMetrics(); ok {
				out.Usage = d.mergeMsgUsage(d.activeMsgID, um)
			}
		}

	case "control_request":
		if cr, ok := decodeClaudeControlRequest(m.RequestID, m.Request); ok {
			out.ControlRequests = append(out.ControlRequests, cr)
		}
	case "control_cancel_request":
		if id := strings.TrimSpace(m.RequestID); id != "" {
			out.ControlRequests = append(out.ControlRequests, streamjson.ControlRequest{RequestID: id, Cancelled: true})
		}

	case "tool_progress":
		if strings.TrimSpace(m.ToolUseID) != "" && m.ElapsedSeconds >= 1 {
			out.Updates = append(out.Updates, agent.Update{
				ID:     strings.TrimSpace(m.ToolUseID),
				Kind:   "tool",
				Status: "inProgress",
			})
		}

	case "tool_use_summary":
		if sum := strings.TrimSpace(m.Summary); sum != "" {
			b, _ := json.Marshal(map[string]any{"message": sum})
			out.Updates = append(out.Updates, agent.Update{
				ID:     "summary-" + domain.ID()[:8],
				Kind:   "event",
				Title:  "status",
				Status: "completed",
				Text:   string(b),
			})
		}

	case "rate_limit_event":
		if m.RateLimitInfo != nil {
			rlType := strings.TrimSpace(m.RateLimitInfo.RateLimitType)
			if rlType == "" {
				rlType = strings.TrimSpace(m.RateLimitInfo.RateLimitTypeSnake)
			}
			resetsAt := m.RateLimitInfo.ResetsAt
			if resetsAt == 0 {
				resetsAt = m.RateLimitInfo.ResetsAtSnake
			}
			if bucket, ok := parseClaudeRateLimitBucket(rlType, m.RateLimitInfo.Utilization, resetsAt); ok {
				out.Quota = &agent.QuotaInfo{
					Buckets:   []agent.QuotaBucket{bucket},
					UpdatedAt: time.Now().Unix(),
				}
			}
			st := strings.ToLower(strings.TrimSpace(m.RateLimitInfo.Status))
			usedFrac := m.RateLimitInfo.Utilization
			if usedFrac > 1 {
				usedFrac /= 100
			}
			if st == "allowed_warning" || st == "rejected" || usedFrac >= 0.8 {
				status := "warning"
				if st == "rejected" {
					status = "failed"
				}
				pct := int(m.RateLimitInfo.Utilization * 100)
				if m.RateLimitInfo.Utilization > 1 {
					pct = int(m.RateLimitInfo.Utilization)
				}
				normResets := resetsAt
				if normResets > 1_000_000_000_000 {
					normResets /= 1000
				}
				b, _ := json.Marshal(map[string]any{
					"status":      m.RateLimitInfo.Status,
					"limitName":   rlType,
					"usedPercent": pct,
					"resetsAt":    normResets,
				})
				out.Updates = append(out.Updates, agent.Update{
					ID:     "ratelimit",
					Kind:   "event",
					Title:  "ratelimit",
					Status: status,
					Text:   string(b),
				})
			}
		}

	case "auth_status":
		if errText != "" || m.IsAuthenticating {
			status := "warning"
			if errText != "" {
				status = "failed"
			}
			msgText := errText
			if msgText == "" {
				msgText = strings.TrimSpace(strings.Join(m.AuthOutput, "\n"))
			}
			if msgText == "" && m.IsAuthenticating {
				msgText = "Authenticating with Claude…"
			}
			b, _ := json.Marshal(map[string]any{"message": msgText, "isAuthenticating": m.IsAuthenticating})
			out.Updates = append(out.Updates, agent.Update{
				ID:     "claude-auth",
				Kind:   "diagnostic",
				Title:  "auth",
				Status: status,
				Text:   string(b),
			})
		}

	case "error":
		if errText != "" {
			b, _ := json.Marshal(map[string]any{"message": errText, "code": errCode})
			out.Updates = append(out.Updates, agent.Update{
				ID:     "err-" + domain.ID()[:8],
				Kind:   "diagnostic",
				Title:  "error",
				Status: "failed",
				Text:   string(b),
			})
		}

	case "assistant", "user":
		if m.Type == "assistant" {
			if m.Message.Usage != nil {
				if um, ok := m.Message.Usage.toMetrics(); ok {
					out.Usage = d.mergeMsgUsage(strings.TrimSpace(m.Message.ID), um)
				}
			}
			if errText != "" {
				b, _ := json.Marshal(map[string]any{"message": errText, "code": errCode})
				out.Updates = append(out.Updates, agent.Update{
					ID:     "err-" + domain.ID()[:8],
					Kind:   "diagnostic",
					Title:  "error",
					Status: "failed",
					Text:   string(b),
				})
			}
		}
		for i, item := range msgBlocks {
			switch item.Type {
			case "text":
				if m.Type == "assistant" && !d.streamedText[i] {
					out.Updates = append(out.Updates, agent.Update{ID: "claude-text-" + strconv.Itoa(i),
						Kind: "assistant", Title: "Claude Code", Text: item.Text, Status: "completed"})
				}
			case "thinking":
				if m.Type == "assistant" && item.Thinking != "" && !d.streamedThinking[i] {
					out.Updates = append(out.Updates, agent.Update{ID: "claude-think-" + strconv.Itoa(i),
						Kind: "reasoning", Title: "Thinking", Text: item.Thinking, Status: "completed"})
				}
			case "tool_use":
				if agent.IsPlanToolName(item.Name) {
					d.planToolIDs[item.ID] = true
					if planJSON, planStatus, ok := formatClaudeTodoPlan(item.Input); ok {
						out.Updates = append(out.Updates, agent.Update{
							ID:     "claude-plan",
							Kind:   "plan",
							Title:  "Plan",
							Text:   planJSON,
							Status: planStatus,
						})
						continue
					}
				}
				out.Updates = append(out.Updates, agent.Update{ID: item.ID, Kind: "tool", Title: item.Name, Text: string(item.Input), Status: "inProgress"})
			case "tool_result":
				if d.planToolIDs[item.ToolUseID] {
					delete(d.planToolIDs, item.ToolUseID)
					continue
				}
				status := "completed"
				if item.IsError {
					status = "failed"
				}
				out.Updates = append(out.Updates, agent.Update{ID: item.ToolUseID, Kind: "tool", Text: formatToolResultContent(item.Content), Status: status})
			}
		}

	case "result":
		state, detail := domain.Completed, ""
		switch {
		case strings.HasPrefix(strings.ToLower(strings.TrimSpace(resultText)), "not logged in"):
			state, detail = domain.Failed, "Claude Code requires CLI authentication for this model."
		case m.IsError || m.Subtype != "success":
			var errs []string
			for _, rawErr := range m.Errors {
				if msg, _ := decodeClaudeError(rawErr); msg != "" {
					errs = append(errs, msg)
				}
			}
			state, detail = domain.Failed, strings.Join(errs, "\n")
			if detail == "" {
				detail = resultText
			}
			if detail == "" {
				detail = errText
			}
			if detail == "" {
				detail = "Claude returned " + m.Subtype
			}
		case len(m.PermissionDenials) != 0:
			state, detail = domain.Failed, "Claude reported tool permission denials."
		}
		result := agent.Result(state, detail)
		result.Structured = m.StructuredOutput
		out.Result = &result
		var modelCtxWin int64
		for _, mu := range m.ModelUsage {
			if mu.ContextWindow > modelCtxWin {
				modelCtxWin = mu.ContextWindow
			}
		}
		if modelCtxWin > 0 {
			d.contextWindow = modelCtxWin
		}
		if um, ok := m.Usage.toMetrics(); ok {
			out.Usage = &um
		} else if sum := d.sumMsgUsages(); sum != nil {
			out.Usage = sum
		} else if len(m.ModelUsage) > 0 {
			var agg domain.UsageMetrics
			for _, mu := range m.ModelUsage {
				agg.InputTokens += mu.InputTokens
				agg.CacheReadTokens += mu.CacheReadInputTokens
				agg.CacheWriteTokens += mu.CacheCreationInputTokens
				agg.OutputTokens += mu.OutputTokens
			}
			agg.TotalTokens = agg.InputTokens + agg.CacheReadTokens + agg.CacheWriteTokens + agg.OutputTokens
			if agg.TotalTokens > 0 || agg.OutputTokens > 0 {
				agg.CacheKnown = true
				out.Usage = &agg
			}
		}
		if out.Usage != nil {
			if d.lastContextTokens > 0 {
				out.Usage.ContextTokens = d.lastContextTokens
			} else if out.Usage.ContextTokens == 0 && out.Usage.TotalTokens > 0 {
				out.Usage.ContextTokens = out.Usage.TotalTokens
			}
			if d.contextWindow > 0 {
				out.Usage.ContextWindow = d.contextWindow
			}
		}
	}
	return out, nil
}

func decodeClaudeBlocks(raw json.RawMessage) []block {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed[0] != '[' {
		return nil
	}
	var blocks []block
	if json.Unmarshal(raw, &blocks) != nil {
		return nil
	}
	return blocks
}

func decodeClaudeText(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return strings.TrimSpace(s)
	}
	var obj struct {
		Message string `json:"message"`
		Text    string `json:"text"`
		Status  string `json:"status"`
	}
	if json.Unmarshal(raw, &obj) == nil {
		for _, v := range []string{obj.Message, obj.Text, obj.Status} {
			if t := strings.TrimSpace(v); t != "" {
				return t
			}
		}
	}
	return trimmed
}

func decodeClaudeError(raw json.RawMessage) (msg, code string) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return "", ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		s = strings.TrimSpace(s)
		return s, s
	}
	var obj struct {
		Type    string `json:"type"`
		Code    string `json:"code"`
		Message string `json:"message"`
	}
	if json.Unmarshal(raw, &obj) == nil {
		code = strings.TrimSpace(obj.Code)
		if code == "" {
			code = strings.TrimSpace(obj.Type)
		}
		msg = strings.TrimSpace(obj.Message)
		if msg == "" {
			msg = code
		}
		return msg, code
	}
	return trimmed, ""
}

func formatToolResultContent(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	var str string
	if err := json.Unmarshal(raw, &str); err == nil {
		return strings.TrimSpace(str)
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if err := json.Unmarshal(raw, &blocks); err == nil && len(blocks) > 0 {
		var parts []string
		for _, b := range blocks {
			if t := strings.TrimSpace(b.Text); t != "" {
				parts = append(parts, t)
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "\n\n")
		}
	}
	return trimmed
}

func summarizeChildToolTarget(input json.RawMessage) string {
	if len(input) == 0 {
		return ""
	}
	var obj map[string]any
	if err := json.Unmarshal(input, &obj); err != nil {
		return ""
	}
	for _, key := range []string{"file_path", "filePath", "path", "pattern", "command", "query", "url", "description", "prompt"} {
		if v, ok := obj[key]; ok {
			if s, ok := v.(string); ok {
				s = strings.TrimSpace(strings.ReplaceAll(strings.ReplaceAll(s, "\r", " "), "\n", " "))
				if s != "" {
					runes := []rune(s)
					if len(runes) > 72 {
						return strings.TrimSpace(string(runes[:71])) + "…"
					}
					return s
				}
			}
		}
	}
	return ""
}

func claudeEnv(extra []domain.EnvVar) []string {
	env := agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID", agent.ToolTokenEnv}, extra)
	// Suppress background CLI self-updater during Kephal-managed invocations;
	// updates are surfaced explicitly in Kephal Settings.
	return agent.WithDefaultEnv(env, domain.EnvVar{Key: "DISABLE_AUTOUPDATER", Value: "1"})
}

// claudeConflictingCloudSwitches lists Claude Code cloud provider switches whose
// presence causes Claude Code to ignore ANTHROPIC_BASE_URL and route directly to a
// cloud vendor endpoint. Stripping them for custom Anthropic/Magpie sessions keeps
// custom routing reliable without modifying host shell or ~/.claude configuration.
var claudeConflictingCloudSwitches = []string{
	"CLAUDE_CODE_USE_BEDROCK",
	"CLAUDE_CODE_USE_VERTEX",
	"CLAUDE_CODE_USE_FOUNDRY",
	"CLAUDE_CODE_USE_ANTHROPIC_AWS",
	"CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
	"CLAUDE_CODE_USE_MANTLE",
	"ANTHROPIC_MODEL",
}

// claudeTierFallbackEnvKeys are Claude Code's tier/helper model variables. Pointing
// them at the selected custom model prevents internal Haiku/subagent/compaction calls
// from failing against third-party Anthropic-compatible gateways or Magpie.
var claudeTierFallbackEnvKeys = []string{
	"ANTHROPIC_DEFAULT_OPUS_MODEL",
	"ANTHROPIC_DEFAULT_SONNET_MODEL",
	"ANTHROPIC_DEFAULT_HAIKU_MODEL",
	"ANTHROPIC_SMALL_FAST_MODEL",
	"CLAUDE_CODE_SUBAGENT_MODEL",
}

func isOfficialAnthropicBaseURL(raw string) bool {
	u := strings.ToLower(strings.TrimRight(strings.TrimSpace(raw), "/"))
	return u == "https://api.anthropic.com" || u == "https://api.anthropic.com/v1"
}

// ResolveCustomModelExecution resolves qualified custom Anthropic-compatible or Magpie
// model IDs (`<providerID>/<modelID>`) into a bare CLI `--model` value and session-scoped
// `ANTHROPIC_BASE_URL` / `ANTHROPIC_AUTH_TOKEN` (or `ANTHROPIC_API_KEY` for official
// Anthropic API) / `ANTHROPIC_CUSTOM_HEADERS` / tier fallback env overrides without
// mutating global host `~/.claude` settings.
func (c Codec) ResolveCustomModelExecution(t domain.Thread, cfg domain.RuntimeConfig, providers []domain.CustomModelProvider) (domain.Thread, []domain.EnvVar, []string, string) {
	return c.ResolveCustomModelExecutionWithProxy(t, cfg, providers, "", "")
}

// ResolveCustomModelExecutionWithProxy extends ResolveCustomModelExecution to route
// OAuth-authenticated custom providers through Kephal's local loopback proxy so
// short-lived OAuth tokens refresh automatically without leaking to subprocess envs.
func (Codec) ResolveCustomModelExecutionWithProxy(t domain.Thread, cfg domain.RuntimeConfig, providers []domain.CustomModelProvider, proxyBaseURL, proxyToken string) (domain.Thread, []domain.EnvVar, []string, string) {
	selected := strings.TrimSpace(t.Model)
	if selected == "" {
		selected = strings.TrimSpace(cfg.Model)
	}
	prov, entry, ok := domain.ResolveCustomModel(providers, "claude", selected)
	if !ok {
		return t, nil, nil, ""
	}
	_, effURL, ok := domain.ResolveProviderEndpointForRuntime(prov, "claude")
	if !ok {
		return t, nil, nil, ""
	}
	isMagpie := domain.NormalizeProviderAPI(prov.API) == domain.ProviderAPIMagpie
	// Strip trailing `/v1/messages` if pasted directly.
	if low := strings.ToLower(effURL); strings.HasSuffix(low, "/v1/messages") {
		effURL = strings.TrimRight(effURL[:len(effURL)-len("/v1/messages")], "/")
	}
	useOAuthProxy := prov.UsesOAuth() && strings.TrimSpace(proxyBaseURL) != "" && strings.TrimSpace(proxyToken) != ""
	if useOAuthProxy {
		effURL = strings.TrimRight(strings.TrimSpace(proxyBaseURL), "/") + "/_kephal/provider/" + prov.ID + "/" + string(domain.ProviderAPIAnthropic)
	}
	eff := t
	eff.Model = entry.ID
	var extra []domain.EnvVar
	if effURL != "" {
		extra = append(extra, domain.EnvVar{Key: "ANTHROPIC_BASE_URL", Value: effURL})
	}
	strip := append([]string(nil), claudeConflictingCloudSwitches...)
	apiKey := ""
	if useOAuthProxy {
		apiKey = strings.TrimSpace(proxyToken)
	} else {
		apiKey = agent.ResolveAPIKeyRef(prov.APIKey, claudeEnv(cfg.Env))
		if isMagpie {
			apiKey = domain.ResolveMagpieAuthToken(apiKey, "claude")
		}
	}
	if apiKey != "" {
		if !isMagpie && !useOAuthProxy && isOfficialAnthropicBaseURL(effURL) {
			extra = append(extra, domain.EnvVar{Key: "ANTHROPIC_API_KEY", Value: apiKey})
			strip = append(strip, "ANTHROPIC_AUTH_TOKEN")
		} else {
			extra = append(extra, domain.EnvVar{Key: "ANTHROPIC_AUTH_TOKEN", Value: apiKey})
			strip = append(strip, "ANTHROPIC_API_KEY")
		}
	}
	// Route Claude Code's internal tier/helper/subagent calls to the selected custom model
	// unless the user explicitly pinned a tier env var in cfg.Env.
	userPinned := map[string]bool{}
	for _, kv := range cfg.Env {
		if k := strings.ToUpper(strings.TrimSpace(kv.Key)); k != "" && strings.TrimSpace(kv.Value) != "" {
			userPinned[k] = true
		}
	}
	if !isOfficialAnthropicBaseURL(effURL) || isMagpie || useOAuthProxy {
		for _, tierKey := range claudeTierFallbackEnvKeys {
			if !userPinned[tierKey] {
				extra = append(extra, domain.EnvVar{Key: tierKey, Value: entry.ID})
			}
		}
	}
	if len(prov.Headers) > 0 || useOAuthProxy {
		lines := make([]string, 0, len(prov.Headers)+1)
		for k, v := range prov.Headers {
			kk := strings.TrimSpace(k)
			vv := strings.TrimSpace(v)
			if kk != "" && vv != "" {
				if useOAuthProxy && strings.EqualFold(kk, "X-Kephal-Proxy-Token") {
					continue
				}
				lines = append(lines, kk+": "+vv)
			}
		}
		if useOAuthProxy {
			lines = append(lines, "X-Kephal-Proxy-Token: "+strings.TrimSpace(proxyToken))
		}
		if len(lines) > 0 {
			// Deterministic ordering keeps launch signatures stable across turns.
			sort.Strings(lines)
			extra = append(extra, domain.EnvVar{Key: "ANTHROPIC_CUSTOM_HEADERS", Value: strings.Join(lines, "\n")})
		}
	}
	return eff, extra, strip, domain.CustomModelQualifiedID(prov.ID, entry.ID)
}

// prepareClaudeProbeConfigDir isolates CLAUDE_CONFIG_DIR inside Kephal's dataDir
// whenever Claude auth does not depend exclusively on macOS Keychain lookup keyed
// by the default config dir. It stages a private copy of login credentials.
func prepareClaudeProbeConfigDir(ctx context.Context, cfgEnv []domain.EnvVar) ([]domain.EnvVar, func()) {
	for _, kv := range cfgEnv {
		if strings.EqualFold(strings.TrimSpace(kv.Key), "CLAUDE_CONFIG_DIR") && strings.TrimSpace(kv.Value) != "" {
			return nil, func() {}
		}
	}
	if strings.TrimSpace(os.Getenv("CLAUDE_CONFIG_DIR")) != "" {
		return nil, func() {}
	}
	home, _ := os.UserHomeDir()
	credSrc := ""
	if home != "" {
		cand := filepath.Join(home, ".claude", ".credentials.json")
		if _, err := os.Lstat(cand); err == nil {
			credSrc = cand
		}
	}
	hasTokenAuth := strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY")) != "" ||
		strings.TrimSpace(os.Getenv("ANTHROPIC_AUTH_TOKEN")) != ""
	for _, kv := range cfgEnv {
		if (strings.EqualFold(kv.Key, "ANTHROPIC_API_KEY") || strings.EqualFold(kv.Key, "ANTHROPIC_AUTH_TOKEN")) && strings.TrimSpace(kv.Value) != "" {
			hasTokenAuth = true
		}
	}
	if goruntime.GOOS == "darwin" && credSrc == "" && !hasTokenAuth {
		return nil, func() {}
	}
	var probeDir string
	cleanup := func() {}
	if dataDir := agent.DataDirFromContext(ctx); dataDir != "" {
		probeDir = filepath.Join(dataDir, "runtime-profiles", "claude", "probe")
		if err := os.MkdirAll(probeDir, 0o700); err != nil {
			return nil, cleanup
		}
	} else {
		tmp, err := os.MkdirTemp("", "kephal-claude-probe-*")
		if err != nil {
			return nil, cleanup
		}
		probeDir = tmp
		cleanup = func() { _ = os.RemoveAll(tmp) }
	}
	dst := filepath.Join(probeDir, ".credentials.json")
	if raw, err := os.ReadFile(credSrc); err == nil {
		if f, err := os.CreateTemp(probeDir, ".credentials-*"); err == nil {
			_, writeErr := f.Write(raw)
			closeErr := f.Close()
			if writeErr == nil && closeErr == nil {
				_ = os.Rename(f.Name(), dst)
			}
			_ = os.Remove(f.Name())
		}
	} else if errors.Is(err, os.ErrNotExist) || credSrc == "" {
		_ = os.Remove(dst)
	}
	return []domain.EnvVar{{Key: "CLAUDE_CONFIG_DIR", Value: probeDir}}, cleanup
}

// ProbeModels queries the local Claude Code CLI via stream-json control_request
// initialize (zero LLM turns / zero tokens) and returns the real available models.
func (c Codec) ProbeModels(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) []domain.ModelInfo {
	models, _ := c.ProbeCatalog(ctx, resolved, cfg)
	return models
}

// ProbeCatalog queries the local Claude Code CLI via stream-json control_request
// initialize (zero LLM turns / zero tokens) and returns both the real available
// models and all discovered slash commands & skills in one round-trip.
func (Codec) ProbeCatalog(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) ([]domain.ModelInfo, []domain.AgentCommand) {
	probeCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()

	args := append(append([]string(nil), resolved.PrefixArgs...),
		"-p", "--input-format", "stream-json", "--output-format", "stream-json",
		"--verbose", "--no-session-persistence",
		"--setting-sources", "",
		"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
		"--settings", `{"disableAllHooks":true}`,
	)
	probeEnvOverrides, cleanupProbe := prepareClaudeProbeConfigDir(probeCtx, cfg.Env)
	defer cleanupProbe()
	env := claudeEnv(append(append([]domain.EnvVar(nil), cfg.Env...), probeEnvOverrides...))
	p, err := stdio.Open(probeCtx, resolved.Path, "", args, env)
	if err != nil {
		return nil, agent.DiscoverRuntimeCommands("claude", "", nil)
	}
	defer p.Close()

	if err := p.Write(map[string]any{
		"type":       "control_request",
		"request_id": "kephal-probe",
		"request":    map[string]any{"subtype": "initialize"},
	}); err != nil {
		return nil, agent.DiscoverRuntimeCommands("claude", "", nil)
	}

	for {
		select {
		case <-probeCtx.Done():
			return nil, agent.DiscoverRuntimeCommands("claude", "", nil)
		case packet, ok := <-p.Packets:
			if !ok {
				return nil, agent.DiscoverRuntimeCommands("claude", "", nil)
			}
			if packet.Err != nil {
				continue
			}
			if models, cmds, ok := ParseInitCatalog(packet.JSON); ok {
				return models, agent.DiscoverRuntimeCommands("claude", "", cmds)
			}
		}
	}
}

// ParseInitModels parses a Claude Code stream-json control_response for
// initialize and extracts the real model catalog. Returns ok=true when the
// packet was a valid control_response payload.
func ParseInitModels(raw []byte) ([]domain.ModelInfo, bool) {
	models, _, ok := ParseInitCatalog(raw)
	return models, ok
}

// ParseInitCatalog parses a Claude Code stream-json control_response for
// initialize and extracts both the real model catalog and live slash commands.
func ParseInitCatalog(raw []byte) ([]domain.ModelInfo, []domain.AgentCommand, bool) {
	var msg struct {
		Type     string `json:"type"`
		Response struct {
			Subtype  string `json:"subtype"`
			Response struct {
				Commands []struct {
					Name         string `json:"name"`
					Description  string `json:"description"`
					ArgumentHint string `json:"argumentHint"`
				} `json:"commands"`
				Models []struct {
					Value                 string   `json:"value"`
					ResolvedModel         string   `json:"resolvedModel"`
					DisplayName           string   `json:"displayName"`
					Description           string   `json:"description"`
					SupportedEffortLevels []string `json:"supportedEffortLevels"`
				} `json:"models"`
			} `json:"response"`
		} `json:"response"`
	}
	if err := json.Unmarshal(raw, &msg); err != nil || msg.Type != "control_response" {
		return nil, nil, false
	}
	cmds := make([]domain.AgentCommand, 0, len(msg.Response.Response.Commands))
	for _, c := range msg.Response.Response.Commands {
		name := strings.TrimSpace(strings.TrimPrefix(c.Name, "/"))
		if name == "" || strings.HasPrefix(name, "__") {
			continue
		}
		scope := "builtin"
		if strings.Contains(name, ":") {
			scope = "plugin"
		}
		cmds = append(cmds, domain.AgentCommand{
			Name:         name,
			Description:  strings.TrimSpace(c.Description),
			ArgumentHint: strings.TrimSpace(c.ArgumentHint),
			Kind:         domain.CommandKindSlash,
			Scope:        scope,
			Source:       "claude",
		})
	}
	entries := msg.Response.Response.Models
	if len(entries) == 0 {
		return nil, cmds, true
	}

	defaultResolved := ""
	hasConcrete := false
	for _, e := range entries {
		if strings.EqualFold(strings.TrimSpace(e.Value), "default") {
			defaultResolved = strings.TrimSpace(e.ResolvedModel)
		} else if strings.TrimSpace(e.Value) != "" {
			hasConcrete = true
		}
	}

	out := make([]domain.ModelInfo, 0, len(entries))
	seen := make(map[string]struct{}, len(entries))
	hasDefault := false
	for _, e := range entries {
		val := strings.TrimSpace(e.Value)
		if val == "" {
			continue
		}
		if hasConcrete && strings.EqualFold(val, "default") {
			continue
		}
		key := strings.ToLower(val)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}

		name := formatClaudeModelName(val, e.DisplayName, e.Description)
		resolved := strings.TrimSpace(e.ResolvedModel)
		var efforts []domain.EffortLevel
		seenEff := make(map[domain.EffortLevel]struct{}, len(e.SupportedEffortLevels))
		for _, rawEff := range e.SupportedEffortLevels {
			lvl := domain.NormalizeEffortLevel(domain.EffortLevel(rawEff))
			if lvl == domain.EffortDefault {
				continue
			}
			if _, ok := seenEff[lvl]; ok {
				continue
			}
			seenEff[lvl] = struct{}{}
			efforts = append(efforts, lvl)
		}
		isDef := defaultResolved != "" && resolved != "" && strings.EqualFold(resolved, defaultResolved)
		if isDef {
			hasDefault = true
		}
		out = append(out, domain.ModelInfo{
			ID:          val,
			Name:        name,
			ResolvedID:  resolved,
			Description: strings.TrimSpace(e.Description),
			IsDefault:   isDef,
			Efforts:     efforts,
		})
	}
	if !hasDefault && len(out) > 0 {
		out[0].IsDefault = true
	}
	return out, cmds, true
}

func formatClaudeModelName(value, displayName, description string) string {
	// Claude's description typically begins with "<Family Version> · <summary>",
	// e.g. "Opus 5.5 · Best for everyday, complex tasks · $4/$20 per Mtok".
	if desc := strings.TrimSpace(description); desc != "" {
		if lead, _, found := strings.Cut(desc, " · "); found {
			lead = strings.TrimSpace(lead)
			low := strings.ToLower(lead)
			if lead != "" && len(lead) <= 32 && !strings.HasPrefix(low, "use the default") {
				if strings.HasPrefix(low, "claude ") {
					return lead
				}
				return "Claude " + lead
			}
		}
	}
	if dn := strings.TrimSpace(displayName); dn != "" {
		low := strings.ToLower(dn)
		switch low {
		case "opus", "sonnet", "haiku", "fable":
			return "Claude " + dn
		}
		return dn
	}
	return value
}

// PermissionArgs maps a Kephal permission mode to Claude Code's permission flags.
// Shared by the chat adapter and interactive CLI terminal tabs.
func PermissionArgs(mode domain.PermissionMode) []string {
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeFullAccess:
		return []string{"--dangerously-skip-permissions", "--permission-mode", "bypassPermissions"}
	case domain.ModeAuto:
		return []string{"--permission-mode", "auto"}
	case domain.ModeAutoAcceptEdits:
		return []string{"--permission-mode", "acceptEdits"}
	default: // ModeApprovalRequired
		return []string{"--permission-mode", "plan"}
	}
}
