package agy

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
	return streamjson.Adapter{Codec: Codec{}, Command: "agy", Executable: exe,
		Restriction: "Supports CLI default, auto, and bypass launch modes."}
}

func (Codec) Name() string { return "AGY" }

func (c Codec) Args(t domain.Thread) []string {
	args, _ := c.ArgsFor(t, domain.RuntimeConfig{})
	return args
}

func (Codec) ArgsFor(t domain.Thread, cfg domain.RuntimeConfig) ([]string, error) {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	args := []string{"--input-format", "stream-json", "--output-format", "stream-json"}
	switch mode {
	case domain.ModeBypass:
		args = append(args, "--dangerously-skip-permissions")
	case domain.ModeAuto:
		args = append(args, "--mode", "auto")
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

func (Codec) Input(text string) any {
	return map[string]any{"event": "user", "message": map[string]string{"content": text}}
}

func (Codec) Decode(raw json.RawMessage) (streamjson.Event, error) {
	var m struct {
		Event          string
		ConversationID string `json:"conversation_id"`
		Init           struct{ Model string }
		Step           struct {
			ConversationID string `json:"conversation_id"`
			Type           string `json:"step_type"`
			Text           string `json:"text_delta"`
			Name           string `json:"tool_name"`
			Index          int    `json:"step_index"`
			State          string
			Tool           struct {
				Parameters, Output, Error json.RawMessage
			} `json:"tool_info"`
		} `json:"step_update"`
		Result struct {
			ConversationID            string `json:"conversation_id"`
			Status, Response, Message string
			Error                     json.RawMessage
			Usage                     struct {
				Input  int64 `json:"input_tokens"`
				Output int64 `json:"output_tokens"`
				Total  int64 `json:"total_tokens"`
			}
		}
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return streamjson.Event{}, fmt.Errorf("decode AGY stream-json: %w", err)
	}
	out := streamjson.Event{SessionID: m.ConversationID}
	switch m.Event {
	case "init":
		out.Model = m.Init.Model
	case "step_update":
		out.SessionID = m.Step.ConversationID
		id := "step-" + strconv.Itoa(m.Step.Index)
		switch m.Step.Type {
		case "agent_response":
			out.Updates = []agent.Update{{ID: "agy-reply", Kind: "assistant", Title: "AGY", Text: m.Step.Text, Append: true}}
		case "tool":
			status := "inProgress"
			if m.Step.State == "DONE" {
				status = "completed"
			}
			payload := strings.TrimSpace(string(m.Step.Tool.Parameters) + "\n" + string(m.Step.Tool.Output))
			if len(m.Step.Tool.Error) > 0 && string(m.Step.Tool.Error) != "null" {
				status, payload = "failed", payload+"\n"+string(m.Step.Tool.Error)
				errorText := strings.ToLower(string(m.Step.Tool.Error))
				out.Denied = strings.Contains(errorText, "permission") || strings.Contains(errorText, "approval")
			}
			out.Updates = []agent.Update{{ID: id, Kind: "tool", Title: m.Step.Name, Text: payload, Status: status}}
		}
	case "result":
		out.SessionID = m.Result.ConversationID
		state, detail := domain.Completed, ""
		if m.Result.Status != "SUCCESS" {
			state = domain.Failed
			detail = strings.TrimSpace(m.Result.Status + " " + m.Result.Message + " " + string(m.Result.Error))
		}
		if m.Result.Response != "" {
			out.Updates = append(out.Updates, agent.Update{ID: "agy-reply", Kind: "assistant", Title: "AGY", Text: m.Result.Response, Status: "completed"})
		}
		if m.Result.Usage.Total > 0 || m.Result.Usage.Output > 0 {
			out.Usage = &domain.UsageMetrics{
				InputTokens:  m.Result.Usage.Input,
				OutputTokens: m.Result.Usage.Output,
				TotalTokens:  m.Result.Usage.Total,
			}
			out.Updates = append(out.Updates, agent.Update{ID: "usage", Kind: "usage", Title: "Session tokens", Text: strconv.FormatInt(m.Result.Usage.Total, 10)})
		}
		result := agent.Result(state, detail)
		out.Result = &result
	}
	return out, nil
}
