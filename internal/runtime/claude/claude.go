package claude

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
	"akivli/internal/runtime/stdio"
	"akivli/internal/runtime/streamjson"
)

type Codec struct{}

func Adapter(exe string) streamjson.Adapter {
	return streamjson.Adapter{Codec: Codec{}, Command: "claude", Executable: exe,
		Restriction: "Supports supervised plan, auto-accept edits, auto, and full-access modes."}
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

	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	args := []string{
		"-p", "--input-format", "stream-json", "--output-format", "stream-json",
		"--verbose", "--include-partial-messages",
	}
	switch mode {
	case domain.ModeFullAccess:
		args = append(args,
			"--dangerously-skip-permissions",
			"--permission-mode", "bypassPermissions",
			"--tools", "default",
		)
	case domain.ModeAuto:
		args = append(args,
			"--permission-mode", "auto",
			"--tools", "default",
		)
	case domain.ModeAutoAcceptEdits:
		args = append(args,
			"--permission-mode", "acceptEdits",
			"--tools", "default",
		)
	default: // ModeApprovalRequired
		args = append(args,
			"--permission-mode", "plan",
			"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
			"--tools", "Read,Glob,Grep",
		)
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
	var pathNotes []string
	for _, att := range attachments {
		p := strings.TrimSpace(att.Path)
		if p == "" {
			continue
		}
		name := strings.TrimSpace(att.Name)
		if name == "" {
			name = "image.png"
		}
		pathNotes = append(pathNotes, fmt.Sprintf("[Attached image %q is saved at: %s]", name, p))
		b, err := os.ReadFile(p)
		if err != nil || len(b) == 0 || len(b) > maxImageBytes {
			continue
		}
		mime := strings.TrimSpace(att.MIMEType)
		if mime == "" {
			mime = "image/png"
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
		body = "Please inspect the attached image(s)."
	}
	if len(pathNotes) > 0 {
		body += "\n\n" + strings.Join(pathNotes, "\n")
	}
	blocks = append(blocks, map[string]any{"type": "text", "text": body})
	return map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": blocks}}
}

type block struct {
	Type, Text, Thinking, ID, Name string
	Input                          json.RawMessage
	ToolUseID                      string `json:"tool_use_id"`
	IsError                        bool   `json:"is_error"`
	Content                        json.RawMessage
}

func (Codec) Decode(raw json.RawMessage) (streamjson.Event, error) {
	var m struct {
		Type, Subtype, Model, Result string
		SessionID                    string `json:"session_id"`
		ParentToolUseID              string `json:"parent_tool_use_id"`
		IsError                      bool   `json:"is_error"`
		Errors                       []string
		StructuredOutput             json.RawMessage `json:"structured_output"`
		PermissionDenials            []struct {
			ToolName string `json:"tool_name"`
		} `json:"permission_denials"`
		Usage struct {
			InputTokens          int64 `json:"input_tokens"`
			OutputTokens         int64 `json:"output_tokens"`
			CacheReadInputTokens int64 `json:"cache_read_input_tokens"`
		} `json:"usage"`
		Message struct {
			ID      string
			Content []block
		}
		Event struct {
			Type  string
			Index int
			Delta struct{ Type, Text, Thinking string }
			Usage struct {
				OutputTokens int64 `json:"output_tokens"`
			} `json:"usage"`
		}
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return streamjson.Event{}, fmt.Errorf("decode Claude stream-json: %w", err)
	}
	out := streamjson.Event{SessionID: m.SessionID}
	// Nested subagent messages carry parent_tool_use_id; keep their internal text/tool
	// frames from polluting the parent timeline and instead surface child tool steps
	// on the parent Agent/Task subagent card.
	if parentID := strings.TrimSpace(m.ParentToolUseID); parentID != "" {
		if m.Type == "assistant" {
			for _, item := range m.Message.Content {
				if item.Type == "tool_use" && strings.TrimSpace(item.Name) != "" {
					out.ChildSteps = append(out.ChildSteps, streamjson.SubagentStep{
						ParentID: parentID,
						Tool:     strings.TrimSpace(item.Name),
						Target:   summarizeChildToolTarget(item.Input),
						Status:   "completed",
					})
				}
			}
		}
		return out, nil
	}
	switch m.Type {
	case "system":
		if m.Subtype == "init" {
			out.Model = m.Model
		}
	case "stream_event":
		if m.Event.Type == "content_block_delta" && m.Event.Delta.Type == "text_delta" {
			out.Updates = []agent.Update{{ID: "claude-text-" + strconv.Itoa(m.Event.Index),
				Kind: "assistant", Title: "Claude Code", Text: m.Event.Delta.Text, Status: "inProgress", Append: true}}
		} else if m.Event.Type == "content_block_delta" && m.Event.Delta.Type == "thinking_delta" && m.Event.Delta.Thinking != "" {
			out.Updates = []agent.Update{{ID: "claude-think-" + strconv.Itoa(m.Event.Index),
				Kind: "reasoning", Title: "Thinking", Text: m.Event.Delta.Thinking, Status: "inProgress", Append: true}}
		} else if m.Event.Type == "message_delta" && m.Event.Usage.OutputTokens > 0 {
			out.Usage = &domain.UsageMetrics{OutputTokens: m.Event.Usage.OutputTokens}
		}
	case "assistant", "user":
		for i, item := range m.Message.Content {
			switch item.Type {
			case "text":
				if m.Type == "assistant" {
					out.Updates = append(out.Updates, agent.Update{ID: "claude-text-" + strconv.Itoa(i),
						Kind: "assistant", Title: "Claude Code", Text: item.Text, Status: "completed"})
				}
			case "thinking":
				if m.Type == "assistant" && item.Thinking != "" {
					out.Updates = append(out.Updates, agent.Update{ID: "claude-think-" + strconv.Itoa(i),
						Kind: "reasoning", Title: "Thinking", Text: item.Thinking, Status: "completed"})
				}
			case "tool_use":
				out.Updates = append(out.Updates, agent.Update{ID: item.ID, Kind: "tool", Title: item.Name, Text: string(item.Input), Status: "inProgress"})
			case "tool_result":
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
		case strings.HasPrefix(strings.ToLower(strings.TrimSpace(m.Result)), "not logged in"):
			state, detail = domain.Failed, "Claude Code requires CLI authentication for this model."
		case m.IsError || m.Subtype != "success":
			state, detail = domain.Failed, strings.Join(m.Errors, "\n")
			if detail == "" {
				detail = m.Result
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
		if total := m.Usage.InputTokens + m.Usage.CacheReadInputTokens + m.Usage.OutputTokens; total > 0 || m.Usage.OutputTokens > 0 {
			out.Usage = &domain.UsageMetrics{
				InputTokens:  m.Usage.InputTokens + m.Usage.CacheReadInputTokens,
				OutputTokens: m.Usage.OutputTokens,
				TotalTokens:  total,
			}
		}
	}
	return out, nil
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

// ProbeModels queries the local Claude Code CLI via stream-json control_request
// initialize (zero LLM turns / zero tokens) and returns the real available models.
func (Codec) ProbeModels(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) []domain.ModelInfo {
	probeCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()

	args := append(append([]string(nil), resolved.PrefixArgs...),
		"-p", "--input-format", "stream-json", "--output-format", "stream-json",
		"--verbose", "--settings", `{"disableAllHooks":true}`,
	)
	env := agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID", agent.ToolTokenEnv}, cfg.Env)
	p, err := stdio.Open(probeCtx, resolved.Path, "", args, env)
	if err != nil {
		return nil
	}
	defer p.Close()

	if err := p.Write(map[string]any{
		"type":       "control_request",
		"request_id": "akivli-probe",
		"request":    map[string]any{"subtype": "initialize"},
	}); err != nil {
		return nil
	}

	for {
		select {
		case <-probeCtx.Done():
			return nil
		case packet, ok := <-p.Packets:
			if !ok {
				return nil
			}
			if packet.Err != nil {
				continue
			}
			if models, ok := ParseInitModels(packet.JSON); ok {
				return models
			}
		}
	}
}

// ParseInitModels parses a Claude Code stream-json control_response for
// initialize and extracts the real model catalog. Returns ok=true when the
// packet was a valid control_response payload.
func ParseInitModels(raw []byte) ([]domain.ModelInfo, bool) {
	var msg struct {
		Type     string `json:"type"`
		Response struct {
			Subtype  string `json:"subtype"`
			Response struct {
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
		return nil, false
	}
	entries := msg.Response.Response.Models
	if len(entries) == 0 {
		return nil, true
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
	return out, true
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
