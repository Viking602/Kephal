package claude

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
	"akivli/internal/runtime/streamjson"
)

type Codec struct{}

func Adapter(exe string) streamjson.Adapter {
	return streamjson.Adapter{Codec: Codec{}, Command: "claude", Executable: exe,
		Restriction: "Supports safe plan, auto-edit, and bypass launch modes."}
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
	case domain.ModeBypass:
		args = append(args,
			"--dangerously-skip-permissions",
			"--permission-mode", "bypassPermissions",
			"--tools", "default",
		)
	case domain.ModeAuto:
		args = append(args,
			"--permission-mode", "acceptEdits",
			"--tools", "default",
		)
	default:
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

type block struct {
	Type, Text, ID, Name string
	Input                json.RawMessage
	ToolUseID            string `json:"tool_use_id"`
	IsError              bool   `json:"is_error"`
	Content              json.RawMessage
}

func (Codec) Decode(raw json.RawMessage) (streamjson.Event, error) {
	var m struct {
		Type, Subtype, Model, Result string
		SessionID                    string `json:"session_id"`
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
			Delta struct{ Type, Text string }
			Usage struct {
				OutputTokens int64 `json:"output_tokens"`
			} `json:"usage"`
		}
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return streamjson.Event{}, fmt.Errorf("decode Claude stream-json: %w", err)
	}
	out := streamjson.Event{SessionID: m.SessionID}
	switch m.Type {
	case "system":
		if m.Subtype == "init" {
			out.Model = m.Model
		}
	case "stream_event":
		if m.Event.Type == "content_block_delta" && m.Event.Delta.Type == "text_delta" {
			out.Updates = []agent.Update{{ID: "claude-text-" + strconv.Itoa(m.Event.Index),
				Kind: "assistant", Title: "Claude Code", Text: m.Event.Delta.Text, Append: true}}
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
			case "tool_use":
				out.Updates = append(out.Updates, agent.Update{ID: item.ID, Kind: "tool", Title: item.Name, Text: string(item.Input), Status: "inProgress"})
			case "tool_result":
				status := "completed"
				if item.IsError {
					status = "failed"
				}
				out.Updates = append(out.Updates, agent.Update{ID: item.ToolUseID, Kind: "tool", Text: string(item.Content), Status: status})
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
