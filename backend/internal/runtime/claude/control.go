package claude

import (
	"fmt"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/runtime/streamjson"
)

type claudeAskOption struct {
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
}

type claudeAskQuestion struct {
	ID          string            `json:"id,omitempty"`
	Header      string            `json:"header,omitempty"`
	Question    string            `json:"question"`
	Options     []claudeAskOption `json:"options,omitempty"`
	MultiSelect bool              `json:"multiSelect,omitempty"`
}

func decodeClaudeControlRequest(requestID string, rawReq json.RawMessage) (streamjson.ControlRequest, bool) {
	reqID := strings.TrimSpace(requestID)
	if reqID == "" {
		return streamjson.ControlRequest{}, false
	}
	if len(rawReq) == 0 {
		return streamjson.ControlRequest{RequestID: reqID, AutoDecline: true}, true
	}
	var req struct {
		Subtype   string          `json:"subtype"`
		ToolName  string          `json:"tool_name"`
		ToolUseID string          `json:"tool_use_id"`
		Input     json.RawMessage `json:"input"`
	}
	if err := json.Unmarshal(rawReq, &req); err != nil {
		return streamjson.ControlRequest{RequestID: reqID, AutoDecline: true}, true
	}
	if strings.TrimSpace(req.Subtype) != "can_use_tool" {
		return streamjson.ControlRequest{RequestID: reqID, Subtype: strings.TrimSpace(req.Subtype), AutoDecline: true}, true
	}
	toolName := strings.TrimSpace(req.ToolName)
	cr := streamjson.ControlRequest{
		RequestID: reqID,
		Subtype:   req.Subtype,
		ToolName:  toolName,
		ItemID:    strings.TrimSpace(req.ToolUseID),
		Input:     req.Input,
	}
	if strings.EqualFold(toolName, "AskUserQuestion") {
		var in struct {
			Questions []claudeAskQuestion `json:"questions"`
		}
		if err := json.Unmarshal(req.Input, &in); err == nil && len(in.Questions) > 0 {
			type uiQuestion struct {
				ID          string            `json:"id"`
				Header      string            `json:"header,omitempty"`
				Question    string            `json:"question"`
				IsOther     bool              `json:"isOther"`
				MultiSelect bool              `json:"multiSelect,omitempty"`
				Options     []claudeAskOption `json:"options,omitempty"`
			}
			out := make([]uiQuestion, 0, len(in.Questions))
			for i, q := range in.Questions {
				qText := strings.TrimSpace(q.Question)
				if qText == "" {
					continue
				}
				qid := strings.TrimSpace(q.ID)
				if qid == "" {
					qid = fmt.Sprintf("q%d", i+1)
				}
				out = append(out, uiQuestion{
					ID:          qid,
					Header:      strings.TrimSpace(q.Header),
					Question:    qText,
					IsOther:     true,
					MultiSelect: q.MultiSelect,
					Options:     q.Options,
				})
			}
			if len(out) > 0 {
				b, _ := json.Marshal(map[string]any{"questions": out})
				cr.Method = "item/tool/requestUserInput"
				cr.Summary = string(b)
				return cr, true
			}
		}
	}

	switch strings.ToLower(toolName) {
	case "edit", "write", "multiedit", "notebookedit":
		cr.Method = "item/fileChange/requestApproval"
	default:
		cr.Method = "item/commandExecution/requestApproval"
	}
	summary := toolName
	if compact := strings.TrimSpace(string(req.Input)); compact != "" && compact != "{}" {
		summary = strings.TrimSpace(toolName + "\n" + compact)
	}
	cr.Summary = summary
	return cr, true
}

// BuildControlResponse formats Claude Code's stream-json `control_response` frame
// for both native `AskUserQuestion` interactive answers and tool permissions.
func (Codec) BuildControlResponse(req streamjson.ControlRequest, decision string) any {
	if strings.EqualFold(req.ToolName, "AskUserQuestion") {
		if !strings.HasPrefix(decision, "answer:") {
			return map[string]any{
				"type": "control_response",
				"response": map[string]any{
					"subtype":    "success",
					"request_id": req.RequestID,
					"response": map[string]any{
						"behavior": "deny",
						"message":  "User skipped answering the question.",
					},
				},
			}
		}
		rawAns := strings.TrimPrefix(decision, "answer:")
		parsed := make(map[string][]string)
		_ = json.Unmarshal([]byte(rawAns), &parsed)

		var inObj map[string]any
		if err := json.Unmarshal(req.Input, &inObj); err != nil || inObj == nil {
			inObj = map[string]any{}
		}
		var in struct {
			Questions []claudeAskQuestion `json:"questions"`
		}
		_ = json.Unmarshal(req.Input, &in)
		answersByQuestion := make(map[string]string, len(in.Questions))
		for i, q := range in.Questions {
			qid := strings.TrimSpace(q.ID)
			if qid == "" {
				qid = fmt.Sprintf("q%d", i+1)
			}
			if vals := parsed[qid]; len(vals) > 0 {
				answersByQuestion[q.Question] = strings.Join(vals, ", ")
			}
		}
		inObj["answers"] = answersByQuestion
		return map[string]any{
			"type": "control_response",
			"response": map[string]any{
				"subtype":    "success",
				"request_id": req.RequestID,
				"response": map[string]any{
					"behavior":     "allow",
					"updatedInput": inObj,
				},
			},
		}
	}

	if req.AutoDecline {
		return map[string]any{
			"type": "control_response",
			"response": map[string]any{
				"subtype":    "error",
				"request_id": req.RequestID,
				"error":      "Unsupported control_request subtype: " + req.Subtype,
			},
		}
	}
	if decision == "accept" || decision == "acceptForSession" {
		var updated any = map[string]any{}
		if len(req.Input) > 0 && json.Valid(req.Input) {
			updated = json.RawMessage(req.Input)
		}
		return map[string]any{
			"type": "control_response",
			"response": map[string]any{
				"subtype":    "success",
				"request_id": req.RequestID,
				"response": map[string]any{
					"behavior":     "allow",
					"updatedInput": updated,
				},
			},
		}
	}
	return map[string]any{
		"type": "control_response",
		"response": map[string]any{
			"subtype":    "success",
			"request_id": req.RequestID,
			"response": map[string]any{
				"behavior": "deny",
				"message":  "User declined the tool request.",
			},
		},
	}
}
