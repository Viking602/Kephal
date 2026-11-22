package ui

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

type subagentAction string

const (
	subActionSpawn   subagentAction = "spawn"
	subActionWait    subagentAction = "wait"
	subActionMessage subagentAction = "message"
	subActionManage  subagentAction = "manage"
)

type subagentTargetState struct {
	ID      string
	Status  string
	Message string
}

type subagentChildStep struct {
	Tool   string `json:"tool"`
	Target string `json:"target,omitempty"`
	Status string `json:"status,omitempty"`
}

type subagentInfo struct {
	Action        subagentAction
	RawTool       string
	ProviderHint  string
	Role          string
	Nickname      string
	AgentPath     string
	AgentType     string
	Model         string
	Effort        string
	Workspace     string
	Background    bool
	Prompt        string
	Output        string
	AgentID       string
	Targets       []subagentTargetState
	ChildSteps    []subagentChildStep
	ChildCount    int
	FilesCount    int
	StartedAt     time.Time
	EndedAt       time.Time
	IsRunning     bool
	IsInterrupted bool
	IsError       bool
}

func subagentPanelAccent(p palette) ui.Color {
	if p.Dark {
		return ui.Hex("#A78BFA")
	}
	return ui.Hex("#7C3AED")
}

func subagentDisplayName(info subagentInfo) string {
	if s := strings.TrimSpace(info.Nickname); s != "" {
		return s
	}
	if s := strings.TrimSpace(info.Role); s != "" {
		return s
	}
	if s := strings.TrimSpace(info.AgentType); s != "" {
		return s
	}
	return "Subagent"
}

func subagentShortPath(info subagentInfo) string {
	if p := strings.TrimSpace(info.AgentPath); p != "" {
		return p
	}
	if info.Nickname != "" && info.Role != "" && !strings.EqualFold(info.Nickname, info.Role) {
		return info.Role
	}
	if info.AgentType != "" && !strings.EqualFold(info.AgentType, subagentDisplayName(info)) {
		return info.AgentType
	}
	return ""
}

// normalizedToolBaseName strips optional MCP server prefixes (`server / tool` or `mcp_<server>_<tool>`)
// and returns the lowercase base tool name for matching.
func normalizedToolBaseName(title string) string {
	s := strings.TrimSpace(title)
	if idx := strings.LastIndex(s, " / "); idx >= 0 {
		s = strings.TrimSpace(s[idx+3:])
	}
	lower := strings.ToLower(s)
	if strings.HasPrefix(lower, "mcp_") {
		// Match common MCP delegation suffixes such as mcp_t3-code_delegate_task.
		for _, suffix := range []string{"_delegate_task", "_task_status", "_task_cancel", "_invoke_subagent", "_send_message", "_manage_subagents"} {
			if strings.HasSuffix(lower, suffix) {
				return strings.TrimPrefix(suffix, "_")
			}
		}
	}
	return lower
}

func isSubagentToolEntry(e domain.Entry) bool {
	if e.Kind != "tool" {
		return false
	}
	title := strings.TrimSpace(e.Title)
	if title == "" {
		return false
	}
	lower := strings.ToLower(title)
	if strings.HasPrefix(lower, "collab:") {
		return true
	}
	base := normalizedToolBaseName(title)
	switch base {
	case "agent", "invoke_subagent", "define_subagent", "manage_subagents",
		"send_message", "sendmessage", "run_workflow", "swarm",
		"taskoutput", "taskstop", "teamcreate", "teamdelete",
		"spawn_agent", "spawnagent", "send_input", "sendinput",
		"wait_agent", "close_agent", "closeagent", "resume_agent", "resumeagent",
		"interrupt_agent", "interruptagent", "list_agents", "listagents", "followup_task", "followuptask",
		"delegate_task", "task_status", "task_cancel":
		return true
	case "task":
		// Claude Code's Task tool carries JSON with description/prompt/subagent_type.
		trimmed := strings.TrimSpace(e.Text)
		if trimmed == "" || strings.HasPrefix(trimmed, "{") {
			return true
		}
		return false
	case "wait":
		obj, _ := splitLeadingJSONObject(e.Text)
		if obj != nil {
			if _, ok := obj["receiverThreadIds"]; ok {
				return true
			}
			if _, ok := obj["agentsStates"]; ok {
				return true
			}
			if _, ok := obj["ids"]; ok {
				return true
			}
		}
		return false
	default:
		return false
	}
}

// splitLeadingJSONObject decodes a leading JSON object from raw (if present) and
// returns both the decoded map and the trimmed trailing payload (e.g. tool output).
func splitLeadingJSONObject(raw string) (map[string]any, string) {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(trimmed, "{") {
		return nil, trimmed
	}
	dec := json.NewDecoder(strings.NewReader(trimmed))
	var obj map[string]any
	if err := dec.Decode(&obj); err != nil || obj == nil {
		return nil, trimmed
	}
	off := int(dec.InputOffset())
	if off < 0 || off > len(trimmed) {
		return obj, ""
	}
	return obj, strings.TrimSpace(trimmed[off:])
}

func jsonStringField(obj map[string]any, keys ...string) string {
	if len(obj) == 0 {
		return ""
	}
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	lower := make(map[string]string, len(obj))
	for k, v := range obj {
		if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
			lower[strings.ToLower(k)] = strings.TrimSpace(s)
		}
	}
	for _, k := range keys {
		if s := lower[strings.ToLower(k)]; s != "" {
			return s
		}
	}
	return ""
}

func jsonBoolField(obj map[string]any, keys ...string) bool {
	if len(obj) == 0 {
		return false
	}
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			if b, ok := v.(bool); ok {
				return b
			}
		}
	}
	for k, v := range obj {
		lk := strings.ToLower(k)
		for _, want := range keys {
			if lk == strings.ToLower(want) {
				if b, ok := v.(bool); ok {
					return b
				}
			}
		}
	}
	return false
}

func jsonStringSliceField(obj map[string]any, keys ...string) []string {
	if len(obj) == 0 {
		return nil
	}
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			if arr, ok := v.([]any); ok {
				var out []string
				for _, it := range arr {
					if s, ok := it.(string); ok && strings.TrimSpace(s) != "" {
						out = append(out, strings.TrimSpace(s))
					}
				}
				if len(out) > 0 {
					return out
				}
			}
		}
	}
	return nil
}

// cleanTrailingOutput extracts human-readable output text (and optional agent/task ID)
// from trailing tool output that may be plain Markdown, a quoted JSON string, a JSON
// object (with response/result/summary/message/error), or multiple concatenated JSON values.
func cleanTrailingOutput(rest string) (output string, agentID string) {
	rest = strings.TrimSpace(rest)
	if rest == "" || rest == "null" {
		return "", ""
	}
	// Try decoding one or more JSON values (e.g. AGY output + optional error object).
	if strings.HasPrefix(rest, `"`) || strings.HasPrefix(rest, "{") || strings.HasPrefix(rest, "[") {
		dec := json.NewDecoder(strings.NewReader(rest))
		var parts []string
		consumed := 0
		for dec.More() {
			var val any
			if err := dec.Decode(&val); err != nil {
				break
			}
			consumed = int(dec.InputOffset())
			switch v := val.(type) {
			case string:
				if t := strings.TrimSpace(v); t != "" {
					parts = append(parts, t)
				}
			case map[string]any:
				if agentID == "" {
					agentID = jsonStringField(v, "conversationId", "conversation_id", "taskId", "task_id", "agentId", "agent_id", "threadId", "thread_id", "id")
				}
				if txt := jsonStringField(v, "response", "result", "summary", "output", "message", "content", "text", "error", "detail"); txt != "" {
					parts = append(parts, txt)
				} else if errObj, ok := v["error"].(map[string]any); ok {
					if em := jsonStringField(errObj, "message", "error", "detail"); em != "" {
						parts = append(parts, em)
					}
				} else if workState := jsonStringField(v, "workState", "status", "state"); workState != "" {
					parts = append(parts, workState)
				}
			case []any:
				for _, elem := range v {
					if m, ok := elem.(map[string]any); ok {
						if txt := jsonStringField(m, "text", "message", "content"); txt != "" {
							parts = append(parts, txt)
						}
					} else if s, ok := elem.(string); ok && strings.TrimSpace(s) != "" {
						parts = append(parts, strings.TrimSpace(s))
					}
				}
			}
		}
		if consumed > 0 && consumed < len(rest) {
			if rem := strings.TrimSpace(rest[consumed:]); rem != "" && rem != "null" {
				parts = append(parts, rem)
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "\n\n"), agentID
		}
		if consumed > 0 && agentID != "" {
			return "", agentID
		}
	}
	return rest, agentID
}

func cleanSubagentPreview(raw string, maxRunes int) string {
	for _, line := range strings.Split(raw, "\n") {
		s := strings.TrimSpace(line)
		if s == "" || strings.HasPrefix(s, "```") || strings.HasPrefix(s, "---") {
			continue
		}
		s = strings.TrimLeft(s, "#>-*• ")
		s = strings.TrimSpace(s)
		s = strings.ReplaceAll(s, "**", "")
		s = strings.ReplaceAll(s, "__", "")
		s = strings.ReplaceAll(s, "`", "")
		if s != "" {
			return truncateInline(s, maxRunes)
		}
	}
	return ""
}

func shortAgentRef(id string) string {
	id = strings.TrimSpace(id)
	if id == "" {
		return ""
	}
	if len(id) <= 18 {
		return id
	}
	return id[:6] + "…" + id[len(id)-6:]
}

func inferModelProvider(model, fallback string) string {
	m := strings.ToLower(strings.TrimSpace(model))
	switch {
	case strings.Contains(m, "claude") || strings.Contains(m, "opus") || strings.Contains(m, "sonnet") || strings.Contains(m, "haiku"):
		return "claude"
	case strings.Contains(m, "gpt") || strings.Contains(m, "codex") || strings.HasPrefix(m, "o1") || strings.HasPrefix(m, "o3") || strings.HasPrefix(m, "o4"):
		return "codex"
	case strings.Contains(m, "gemini") || strings.Contains(m, "flash") || strings.Contains(m, "pro") && fallback == "agy":
		return "agy"
	default:
		return fallback
	}
}

func formatSubagentModelChip(model string) string {
	m := strings.TrimSpace(model)
	lower := strings.ToLower(m)
	switch lower {
	case "", "inherit", "default":
		return ""
	case "flash":
		return "Flash"
	case "flash_lite":
		return "Flash Lite"
	case "pro":
		return "Pro"
	case "opus":
		return "Opus"
	case "sonnet":
		return "Sonnet"
	case "haiku":
		return "Haiku"
	default:
		return shortModelDisplay(m)
	}
}

func (s *desktop) parseSubagentEntry(e domain.Entry) subagentInfo {
	title := strings.TrimSpace(e.Title)
	lowerTitle := strings.ToLower(title)
	lowerStatus := strings.ToLower(strings.TrimSpace(e.Status))
	rawInFlight := lowerStatus == "inprogress" || lowerStatus == "running"
	runState := s.runStateFor(e.RunID)
	runLive := runState == domain.Dispatching || runState == domain.Running || runState == domain.Cancelling
	running := runLive && rawInFlight
	interrupted := lowerStatus == "interrupted" || (!runLive && rawInFlight && runState != domain.Completed)
	isErr := strings.HasPrefix(lowerStatus, "failed") || strings.HasPrefix(lowerStatus, "declined") || strings.HasPrefix(lowerStatus, "error")
	zh := s.isZH()

	obj, trailing := splitLeadingJSONObject(e.Text)
	output, outAgentID := cleanTrailingOutput(trailing)

	base := normalizedToolBaseName(title)
	if sub, ok := strings.CutPrefix(lowerTitle, "collab:"); ok {
		base = "collab:" + strings.TrimSpace(sub)
	}

	info := subagentInfo{
		Action:        subActionSpawn,
		RawTool:       title,
		StartedAt:     e.StartedAt,
		EndedAt:       e.EndedAt,
		IsRunning:     running,
		IsInterrupted: interrupted,
		IsError:       isErr,
		Output:        output,
		AgentID:       outAgentID,
	}

	if obj != nil {
		info.ProviderHint = jsonStringField(obj, "executorAgent", "executor_agent", "executor", "provider")
		info.Nickname = jsonStringField(obj, "nickname", "agentNickname", "agent_nickname", "name")
		info.AgentPath = jsonStringField(obj, "agentPath", "agent_path")
		if info.AgentID == "" {
			info.AgentID = jsonStringField(obj, "agentThreadId", "agent_thread_id", "conversationId", "conversation_id", "taskId", "task_id", "recipient", "Recipient", "to", "agentId", "agent_id")
		}
		if info.Output == "" {
			info.Output = jsonStringField(obj, "output", "response", "result")
		}
		info.Model = jsonStringField(obj, "model", "Model")
		if tgt, ok := obj["target"].(map[string]any); ok {
			if info.ProviderHint == "" {
				info.ProviderHint = jsonStringField(tgt, "executorAgent", "provider", "driverKind")
			}
			if info.Model == "" {
				info.Model = jsonStringField(tgt, "model")
			}
			if info.Effort == "" {
				if opts, ok := tgt["options"].(map[string]any); ok {
					info.Effort = jsonStringField(opts, "effort")
				}
			}
		}
		if info.Effort == "" {
			info.Effort = jsonStringField(obj, "reasoningEffort", "reasoning_effort", "effort")
		}
		ws := jsonStringField(obj, "workspace", "Workspace", "isolation")
		if !strings.EqualFold(ws, "inherit") && !strings.EqualFold(ws, "shared") {
			info.Workspace = ws
		}
		info.Background = jsonBoolField(obj, "run_in_background", "background") || strings.EqualFold(jsonStringField(obj, "mode"), "async")

		// Nested Claude subagent child steps injected by streamjson.
		if rawSteps, ok := obj["_steps"]; ok {
			if b, err := json.Marshal(rawSteps); err == nil {
				var steps []subagentChildStep
				if json.Unmarshal(b, &steps) == nil {
					info.ChildSteps = steps
				}
			}
		}
		if cnt, ok := obj["_stepCount"].(float64); ok && cnt > 0 {
			info.ChildCount = int(cnt)
		} else {
			info.ChildCount = len(info.ChildSteps)
		}
		if len(info.ChildSteps) > 0 {
			fileSet := make(map[string]struct{}, 4)
			for _, st := range info.ChildSteps {
				tLow := strings.ToLower(strings.TrimSpace(st.Tool))
				if st.Target != "" && (tLow == "read" || tLow == "read_file" || tLow == "view_file" ||
					tLow == "edit" || tLow == "write" || tLow == "multiedit" || tLow == "edit_file" || tLow == "write_file") {
					fileSet[normalizeEditFileKey(st.Target)] = struct{}{}
				}
			}
			info.FilesCount = len(fileSet)
		}

		// Codex collabAgentToolCall target states.
		receivers := jsonStringSliceField(obj, "receiverThreadIds", "ids", "ConversationIds")
		if info.AgentID == "" && len(receivers) == 1 {
			info.AgentID = receivers[0]
		}
		statesMap, _ := obj["agentsStates"].(map[string]any)
		if len(statesMap) > 0 || len(receivers) > 0 {
			seen := make(map[string]struct{}, len(receivers)+len(statesMap))
			addTarget := func(id string) {
				if id == "" {
					return
				}
				if _, dup := seen[id]; dup {
					return
				}
				seen[id] = struct{}{}
				st := subagentTargetState{ID: id}
				if rawState, ok := statesMap[id].(map[string]any); ok {
					st.Status = jsonStringField(rawState, "status")
					st.Message = jsonStringField(rawState, "message")
				}
				info.Targets = append(info.Targets, st)
			}
			for _, id := range receivers {
				addTarget(id)
			}
			extraIDs := make([]string, 0, len(statesMap))
			for id := range statesMap {
				if _, dup := seen[id]; !dup {
					extraIDs = append(extraIDs, id)
				}
			}
			sort.Strings(extraIDs)
			for _, id := range extraIDs {
				addTarget(id)
			}
		}
	}

	// Map action, role, agent type, and prompt cleanly per tool family.
	switch base {
	case "collab:subagent":
		info.Action = subActionSpawn
		if info.ProviderHint == "" && inferModelProvider(info.Model, "") == "" {
			info.ProviderHint = "codex"
		}
		info.Prompt = jsonStringField(obj, "prompt", "message", "task")
		pathLbl := strings.TrimSpace(strings.TrimPrefix(strings.TrimPrefix(jsonStringField(obj, "agentPath", "agent_path"), "/root/"), "/"))
		nickname := jsonStringField(obj, "nickname", "agentNickname", "agent_nickname")
		info.AgentType = jsonStringField(obj, "agentRole", "agent_role", "agentType", "agent_type")
		info.Role = pathLbl
		if info.Role == "" {
			info.Role = jsonStringField(obj, "role", "title", "description", "nickname")
		}
		if info.Role == "" && info.Prompt != "" {
			info.Role = cleanSubagentPreview(info.Prompt, 54)
		}
		if info.Role == "" {
			if zh {
				info.Role = "子智能体"
			} else {
				info.Role = "Subagent"
			}
		}
		if info.AgentType == "" && nickname != "" && !strings.EqualFold(nickname, info.Role) {
			info.AgentType = nickname
		}
		if strings.EqualFold(info.Role, info.AgentType) {
			info.AgentType = ""
		}

	case "collab:spawnagent", "spawn_agent", "spawnagent":
		info.Action = subActionSpawn
		if info.ProviderHint == "" && inferModelProvider(info.Model, "") == "" {
			info.ProviderHint = "codex"
		}
		info.Prompt = jsonStringField(obj, "prompt", "message", "task")
		info.AgentType = jsonStringField(obj, "agent_type", "agentType", "role")
		info.Role = jsonStringField(obj, "nickname", "title", "description", "role")
		if info.Role == "" {
			info.Role = strings.TrimSpace(strings.TrimPrefix(strings.TrimPrefix(jsonStringField(obj, "agentPath", "agent_path"), "/root/"), "/"))
		}
		if info.Role == "" && info.Prompt != "" {
			info.Role = cleanSubagentPreview(info.Prompt, 54)
		}
		if info.Role == "" {
			if zh {
				info.Role = "启动子智能体"
			} else {
				info.Role = "Spawn subagent"
			}
		}

	case "collab:wait", "wait_agent", "wait", "task_status", "taskoutput":
		info.Action = subActionWait
		if strings.HasPrefix(base, "collab:") {
			info.ProviderHint = "codex"
		}
		n := len(info.Targets)
		if base == "task_status" || base == "taskoutput" {
			if zh {
				info.Role = "获取子智能体结果"
			} else {
				info.Role = "Check subagent result"
			}
		} else if n > 1 {
			if zh {
				if running {
					info.Role = fmt.Sprintf("等待 %d 个子智能体完成", n)
				} else {
					info.Role = fmt.Sprintf("已汇总 %d 个子智能体结果", n)
				}
			} else if running {
				info.Role = fmt.Sprintf("Waiting for %d subagents", n)
			} else {
				info.Role = fmt.Sprintf("Collected %d subagent results", n)
			}
		} else {
			if zh {
				if running {
					info.Role = "等待子智能体完成"
				} else {
					info.Role = "子智能体执行汇总"
				}
			} else if running {
				info.Role = "Waiting for subagent"
			} else {
				info.Role = "Subagent result"
			}
		}

	case "collab:sendinput", "collab:sendmessage", "collab:followuptask", "send_input", "sendinput", "send_message", "sendmessage":
		info.Action = subActionMessage
		if strings.HasPrefix(base, "collab:") {
			info.ProviderHint = "codex"
		}
		info.Prompt = jsonStringField(obj, "message", "Message", "prompt", "content", "input")
		recipient := jsonStringField(obj, "recipient", "Recipient", "to", "name")
		if recipient == "" && info.AgentID != "" {
			recipient = "#" + shortAgentRef(info.AgentID)
		}
		summary := jsonStringField(obj, "summary")
		switch {
		case summary != "":
			info.Role = summary
		case recipient != "":
			if zh {
				info.Role = "向子智能体 " + recipient + " 发送消息"
			} else {
				info.Role = "Message to " + recipient
			}
		default:
			if zh {
				info.Role = "向子智能体发送消息"
			} else {
				info.Role = "Message subagent"
			}
		}

	case "collab:closeagent", "close_agent", "closeagent":
		info.Action = subActionManage
		info.ProviderHint = "codex"
		if zh {
			info.Role = "关闭子智能体"
		} else {
			info.Role = "Close subagent"
		}
		if info.AgentID != "" {
			info.Role += " #" + shortAgentRef(info.AgentID)
		}

	case "collab:resumeagent", "resume_agent", "resumeagent":
		info.Action = subActionManage
		info.ProviderHint = "codex"
		if zh {
			info.Role = "恢复子智能体"
		} else {
			info.Role = "Resume subagent"
		}
		if info.AgentID != "" {
			info.Role += " #" + shortAgentRef(info.AgentID)
		}

	case "collab:interruptagent", "interrupt_agent", "interruptagent", "task_cancel", "taskstop":
		info.Action = subActionManage
		info.Prompt = jsonStringField(obj, "reason")
		if zh {
			info.Role = "终止子智能体任务"
		} else {
			info.Role = "Stop subagent"
		}
		if info.AgentID != "" {
			info.Role += " #" + shortAgentRef(info.AgentID)
		}

	case "collab:listagents", "list_agents", "listagents":
		info.Action = subActionManage
		if zh {
			info.Role = "列出运行中的子智能体"
		} else {
			info.Role = "List subagents"
		}

	case "define_subagent":
		info.Action = subActionManage
		info.ProviderHint = "agy"
		name := jsonStringField(obj, "Name", "name")
		info.Prompt = jsonStringField(obj, "Description", "description")
		if name != "" {
			if zh {
				info.Role = "定义子智能体 · " + name
			} else {
				info.Role = "Define subagent · " + name
			}
		} else if zh {
			info.Role = "定义子智能体"
		} else {
			info.Role = "Define subagent"
		}

	case "manage_subagents":
		info.Action = subActionManage
		info.ProviderHint = "agy"
		act := strings.ToLower(jsonStringField(obj, "Action", "action"))
		switch act {
		case "kill", "kill_all":
			if zh {
				info.Role = "终止子智能体"
			} else {
				info.Role = "Terminate subagents"
			}
		default:
			if zh {
				info.Role = "查看子智能体状态"
			} else {
				info.Role = "Inspect subagents"
			}
		}

	case "teamcreate", "teamdelete":
		info.Action = subActionManage
		info.ProviderHint = "claude"
		teamName := jsonStringField(obj, "team_name", "name")
		if base == "teamdelete" {
			if zh {
				info.Role = "解散协作团队"
			} else {
				info.Role = "Delete agent team"
			}
		} else if teamName != "" {
			if zh {
				info.Role = "创建协作团队 · " + teamName
			} else {
				info.Role = "Create team · " + teamName
			}
		} else if zh {
			info.Role = "创建协作团队"
		} else {
			info.Role = "Create agent team"
		}

	case "swarm":
		info.ProviderHint = "agy"
		act := strings.ToLower(jsonStringField(obj, "action"))
		name := jsonStringField(obj, "name")
		info.Prompt = jsonStringField(obj, "brief", "title")
		switch act {
		case "add":
			info.Action = subActionSpawn
			info.AgentType = "swarm"
			if name != "" {
				info.Role = name
			} else if info.Prompt != "" {
				info.Role = cleanSubagentPreview(info.Prompt, 52)
			} else if zh {
				info.Role = "启动协作 Worker"
			} else {
				info.Role = "Spawn swarm worker"
			}
		case "kill":
			info.Action = subActionManage
			if zh {
				info.Role = "结束协作 Worker"
			} else {
				info.Role = "Stop swarm worker"
			}
			if name != "" {
				info.Role += " · " + name
			}
		default:
			info.Action = subActionManage
			if zh {
				info.Role = "协作群组状态"
			} else {
				info.Role = "Swarm status"
			}
		}

	case "run_workflow":
		info.Action = subActionSpawn
		info.ProviderHint = "agy"
		info.AgentType = "workflow"
		info.Role = jsonStringField(obj, "Description", "description")
		info.Prompt = jsonStringField(obj, "ScriptPath", "scriptPath")
		if info.Role == "" {
			if zh {
				info.Role = "运行编排工作流"
			} else {
				info.Role = "Run agent workflow"
			}
		}

	default:
		// Claude `Agent` / `Task`, AGY `invoke_subagent`, MCP `delegate_task`.
		info.Action = subActionSpawn
		if info.ProviderHint == "" && inferModelProvider(info.Model, "") == "" {
			switch base {
			case "invoke_subagent":
				info.ProviderHint = "agy"
			case "agent", "task":
				info.ProviderHint = "claude"
			}
		}
		info.AgentType = jsonStringField(obj, "TypeName", "subagent_type", "agent_type")
		info.Role = jsonStringField(obj, "Role", "description", "title", "name", "role")
		info.Prompt = jsonStringField(obj, "Prompt", "prompt", "task", "brief")
		if info.Role == "" && info.Prompt != "" {
			info.Role = cleanSubagentPreview(info.Prompt, 54)
		}
		if info.Role == "" {
			if info.AgentType != "" {
				info.Role = info.AgentType
			} else if zh {
				info.Role = "子智能体任务"
			} else {
				info.Role = "Subagent task"
			}
		}
		// Avoid duplicating identical role and type badge.
		if strings.EqualFold(info.Role, info.AgentType) {
			info.AgentType = ""
		}
	}

	return info
}

func (s *desktop) subagentTargetStatusLabel(status string) (string, string) {
	zh := s.isZH()
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "running":
		if zh {
			return "运行中", "running"
		}
		return "Running", "running"
	case "pendinginit":
		if zh {
			return "初始化中", "running"
		}
		return "Starting", "running"
	case "completed":
		if zh {
			return "已完成", "completed"
		}
		return "Done", "completed"
	case "errored", "failed":
		if zh {
			return "失败", "failed"
		}
		return "Failed", "failed"
	case "interrupted":
		if zh {
			return "已中断", "interrupted"
		}
		return "Interrupted", "interrupted"
	case "shutdown":
		if zh {
			return "已关闭", "muted"
		}
		return "Closed", "muted"
	case "notfound":
		if zh {
			return "未找到", "muted"
		}
		return "Not found", "muted"
	default:
		if status == "" {
			if zh {
				return "未知", "muted"
			}
			return "Unknown", "muted"
		}
		return status, "muted"
	}
}

func (s *desktop) formatChildStepLabel(step subagentChildStep) (string, *ui.SVG) {
	zh := s.isZH()
	tool := strings.ToLower(strings.TrimSpace(step.Tool))
	target := strings.TrimSpace(step.Target)
	switch tool {
	case "read", "read_file", "view_file":
		name := shortBasePath(target)
		if name == "" {
			name = truncateInline(target, 36)
		}
		if zh {
			return strings.TrimSpace("读取 " + name), lucide.FileText()
		}
		return strings.TrimSpace("Read " + name), lucide.FileText()
	case "edit", "write", "multiedit", "edit_file", "write_file":
		name := shortBasePath(target)
		if name == "" {
			name = truncateInline(target, 36)
		}
		if zh {
			return strings.TrimSpace("编辑 " + name), lucide.Pencil()
		}
		return strings.TrimSpace("Edit " + name), lucide.Pencil()
	case "grep", "grep_search", "glob", "find_by_name":
		if zh {
			return strings.TrimSpace("搜索 " + truncateInline(target, 36)), lucide.Search()
		}
		return strings.TrimSpace("Search " + truncateInline(target, 36)), lucide.Search()
	case "bash", "run_command", "shell":
		if zh {
			return strings.TrimSpace("运行 " + truncateInline(target, 40)), lucide.Terminal()
		}
		return strings.TrimSpace("Run " + truncateInline(target, 40)), lucide.Terminal()
	case "websearch", "webfetch", "web_fetch", "search_web":
		if zh {
			return strings.TrimSpace("检索 " + truncateInline(target, 38)), lucide.Globe()
		}
		return strings.TrimSpace("Web " + truncateInline(target, 38)), lucide.Globe()
	default:
		lbl := strings.TrimSpace(step.Tool)
		if target != "" {
			lbl += " · " + truncateInline(target, 34)
		}
		return lbl, lucide.Wrench()
	}
}

// subagentGroup renders a standalone V1 SubagentCard (1 item), a paired pair of
// SubagentCards (2 items), or a compact V1 SubagentGroup container (≥3 items)
// matching tool-calls-v3 SPEC §5.13 (`19-V1-subagent-states-light.png`).
func (s *desktop) subagentGroup(c *ui.Context, p palette, t domain.Thread, v *sessionView, items []domain.Entry) {
	if len(items) == 0 {
		return
	}
	infos := make([]subagentInfo, len(items))
	runningCount, doneCount, errCount := 0, 0, 0
	for i, it := range items {
		info := s.parseSubagentEntry(it)
		infos[i] = info
		switch {
		case info.IsRunning:
			runningCount++
		case info.IsError:
			errCount++
		case !info.IsInterrupted:
			doneCount++
		}
	}

	if len(items) == 1 {
		s.subagentCard(c, p, t, v, items[0], infos[0])
		return
	}

	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	now := c.Now()
	if runningCount > 0 {
		c.After(250 * time.Millisecond)
	}

	// 2 subagents: render two flat left-rail subagent trace blocks without a duplicate outer rail.
	if len(items) == 2 {
		col := ui.Column(c.Key("sub-pair-" + items[0].ID)).FillWidth().MaxWidth(760).Gap(6)
		col.Children(func() {
			ui.Row(c).FillWidth().Padding(0, 2).Gap(6).AlignItems(ui.Center).Children(func() {
				icCol := p.IconMuted
				if runningCount > 0 {
					icCol = p.RunAccent
				}
				ui.Icon(c, lucide.Bot()).Size(13, 13).FontSize(13).TextColor(icCol).Shrink(0)
				hdr := fmt.Sprintf("2 %s", s.tr("subagents"))
				if zh {
					hdr = "2 个子智能体"
				}
				ui.Text(c, hdr).FontSize(12).FontWeight(600).TextColor(p.TextMuted).SingleLine()
				if runningCount > 0 {
					ui.Text(c, fmt.Sprintf("· %d %s", runningCount, s.tr("running"))).FontSize(11.5).FontWeight(540).TextColor(p.RunAccent).SingleLine()
				}
				if doneCount > 0 && runningCount > 0 {
					ui.Text(c, fmt.Sprintf("· %d %s", doneCount, s.tr("completed"))).FontSize(11.5).TextColor(p.OkText).SingleLine()
				}
				if errCount > 0 {
					ui.Text(c, fmt.Sprintf("· %d %s", errCount, s.tr("failed"))).FontSize(11.5).TextColor(p.FailAccent).SingleLine()
				}
				ui.Spacer(c)
			})
			for i := range items {
				s.subagentCardInner(c, p, t, v, items[i], infos[i], runningCount > 0)
			}
		})
		return
	}

	// ≥3 subagents: compact V1 SubagentGroup container (SPEC §5.13).
	moreKey := "sub-more-" + items[0].ID
	overflowCollapsed := len(items) > 5 && !v.expanded[moreKey]
	visibleCount := len(items)
	if overflowCollapsed {
		visibleCount = 4
	}

	railCol := p.BorderSubtle
	if runningCount > 0 {
		railCol = p.RunAccent.Alpha(0.65)
	}

	ui.Column(c.Key("sub-group-"+items[0].ID)).FillWidth().MaxWidth(760).Gap(2).Children(func() {
		// Flat borderless group header line
		ui.Row(c).FillWidth().Height(28).Padding(0, 4).Gap(7).AlignItems(ui.Center).Children(func() {
			icCol := p.IconMuted
			if runningCount > 0 {
				icCol = p.RunAccent
			}
			ui.Icon(c, lucide.Bot()).Size(13.5, 13.5).FontSize(13.5).TextColor(icCol).Shrink(0)
			hdrTitle := fmt.Sprintf("%d %s", len(items), s.tr("subagents"))
			if zh {
				hdrTitle = fmt.Sprintf("%d 个子智能体", len(items))
			}
			ui.Text(c, hdrTitle).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine()

			if runningCount > 0 {
				ui.Text(c, fmt.Sprintf("· %d %s", runningCount, s.tr("running"))).FontSize(11.5).FontWeight(560).TextColor(p.RunAccent).SingleLine()
			}
			if doneCount > 0 {
				ui.Text(c, fmt.Sprintf("· %d %s", doneCount, s.tr("completed"))).FontSize(11.5).TextColor(p.OkText).SingleLine()
			}
			if errCount > 0 {
				ui.Text(c, fmt.Sprintf("· %d %s", errCount, s.tr("failed"))).FontSize(11.5).TextColor(p.FailAccent).SingleLine()
			}
			ui.Spacer(c)

			viewAllLbl := s.tr("View all")
			if zh {
				viewAllLbl = "查看全部"
			}
			panelBtn := ui.ButtonBase(c.Key("sub-open-panel-"+items[0].ID)).Label(s.tr("Toggle subagents panel")).
				Height(22).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if s.subagentPanelOpen {
				panelBtn.Background(subagentPanelAccent(p).Alpha(0.12))
			} else if panelBtn.Hovered() {
				panelBtn.Background(p.SurfaceHover)
			}
			panelBtn.Children(func() {
				ui.Icon(c, lucide.ExternalLink()).Size(11, 11).FontSize(11).TextColor(p.TextMuted).Shrink(0)
				ui.Text(c, viewAllLbl).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
			}).OnClick(func() {
				if s.selectedSubagentID == "" {
					s.selectedSubagentID = items[0].ID
				}
				s.subagentPanelOpen = !s.subagentPanelOpen
			})
		})

		// Flat left-rail list of compact 1-line rows (no card box)
		ui.Column(c).FillWidth().Margin(0, 0, 0, 10).Padding(2, 0, 2, 10).Gap(1).
			BorderWidth(0, 0, 0, 1.5).BorderColor(railCol).Children(func() {
			for i := 0; i < visibleCount; i++ {
				item := items[i]
				info := infos[i]
				execAgent := inferSubagentExecutor(info, t.Runtime)
				viewing := s.subagentPanelOpen && s.selectedSubagentID == item.ID
				dur := entryDuration(item, now, info.IsRunning)

				rowBtn := ui.ButtonBase(c.Key("sub-grow-"+item.ID)).Label(subagentDisplayName(info)).
					FillWidth().MinHeight(30).Padding(3, 6, 3, 6).Gap(8).Radius(6).
					AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
				if viewing {
					rowBtn.Background(subagentPanelAccent(p).Alpha(0.09))
				} else if rowBtn.Hovered() {
					rowBtn.Background(p.SurfaceHover.Alpha(0.65))
				}

				snippet := ""
				if info.IsRunning && len(info.ChildSteps) > 0 {
					lbl, _ := s.formatChildStepLabel(info.ChildSteps[len(info.ChildSteps)-1])
					snippet = lbl
				} else if info.IsError && info.Output != "" {
					snippet = cleanSubagentPreview(info.Output, 64)
				} else if info.Output != "" {
					snippet = cleanSubagentPreview(info.Output, 64)
				} else if len(info.Targets) > 0 && info.Targets[0].Message != "" {
					snippet = cleanSubagentPreview(info.Targets[0].Message, 64)
				} else if info.Prompt != "" {
					snippet = cleanSubagentPreview(info.Prompt, 64)
				}

				rowBtn.Children(func() {
					v1SubagentAvatar(c, p, "sub-g-av-"+item.ID, execAgent, info, 20, reduceMotion)

					ui.Text(c, subagentDisplayName(info)).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
					if sp := subagentShortPath(info); sp != "" {
						ui.Text(c, truncateInline(sp, 20)).Font("monospace").FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
					}
					if snippet != "" {
						snipCol := p.TextMuted
						if info.IsError {
							snipCol = p.FailAccent
						}
						ui.Text(c, snippet).FontSize(12).TextColor(snipCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					} else {
						ui.Spacer(c)
					}

					ui.Row(c).AlignItems(ui.Center).Gap(7).Shrink(0).Children(func() {
						steps := max(info.ChildCount, len(info.ChildSteps))
						if steps > 0 {
							stTxt := fmt.Sprintf("第 %d 步", steps)
							if !zh {
								stTxt = fmt.Sprintf("step %d", steps)
							}
							stCol := p.TextSubtle
							if info.IsRunning {
								stCol = p.RunAccent
							}
							ui.Text(c, stTxt).FontSize(11).FontFeatures("tnum").TextColor(stCol).SingleLine()
						}
						if info.IsError {
							ui.Text(c, s.tr("Failed")).FontSize(11).FontWeight(580).TextColor(p.FailAccent).SingleLine()
						} else if info.IsInterrupted {
							ui.Text(c, s.tr("Stopped")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
						} else if !info.IsRunning {
							ui.Text(c, s.tr("Done")).FontSize(11).FontWeight(560).TextColor(p.OkText).SingleLine()
						}
						if dur >= time.Second {
							dCol := p.TextSubtle
							if info.IsRunning {
								dCol = p.RunAccent
							}
							ui.Text(c, fmtTraceDur(dur, zh)).Font("monospace").FontFeatures("tnum").FontSize(11).TextColor(dCol).SingleLine()
						}
						ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
					})
				}).OnClick(func() {
					s.selectedSubagentID = item.ID
					s.subagentPanelOpen = true
				})
			}

			// Flat borderless overflow toggle when >5 subagents
			if len(items) > 5 {
				rem := len(items) - 4
				toggleLbl := fmt.Sprintf(s.tr("Show %d more subagents"), rem)
				toggleIc := lucide.ChevronDown()
				if !overflowCollapsed {
					toggleLbl = s.tr("Collapse subagents")
					toggleIc = lucide.ChevronUp()
				}
				moreBtn := ui.ButtonBase(c.Key(moreKey)).Label(toggleLbl).
					Height(26).Padding(0, 6).Gap(5).Radius(5).AlignSelf(ui.Start).
					AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
					Transition(p.Transition)
				if moreBtn.Hovered() {
					moreBtn.Background(p.SurfaceHover)
				}
				moreBtn.Children(func() {
					ui.Icon(c, toggleIc).Size(12, 12).FontSize(12).TextColor(p.TextMuted).Shrink(0)
					ui.Text(c, toggleLbl).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
				}).OnClick(func() {
					v.toggleTimelineDetails(moreKey)
				})
			}
		})
	})
}

func (s *desktop) subagentCard(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry, info subagentInfo) {
	s.subagentCardInner(c, p, t, v, e, info, false)
}

func (s *desktop) subagentCardInner(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry, info subagentInfo, inRail bool) {
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	execAgent := inferSubagentExecutor(info, t.Runtime)
	parentAgent := canonicalOrbAgentID(t.Runtime)
	isCrossAgent := execAgent != parentAgent
	execSpec := agentColors(execAgent, p.Dark)
	now := c.Now()
	dur := entryDuration(e, now, info.IsRunning)
	if info.IsRunning {
		c.After(250 * time.Millisecond)
	}

	viewingInPanel := s.subagentPanelOpen && s.selectedSubagentID == e.ID
	hasDetails := info.Prompt != "" || info.Output != "" || len(info.Targets) > 0 || len(info.ChildSteps) > 0 || info.AgentID != ""
	panelAcc := subagentPanelAccent(p)

	railCol := p.BorderSubtle
	railW := float32(1.5)
	if viewingInPanel {
		railCol = panelAcc.Alpha(0.85)
		railW = 2.5
	} else if info.IsRunning {
		railCol = p.RunAccent.Alpha(0.80)
		railW = 2
	} else if info.IsError {
		railCol = p.FailAccent.Alpha(0.75)
		railW = 2
	}

	expandKey := "sub:" + e.ID
	expanded := v.expanded[expandKey]

	block := ui.Column(c.Key("sub-card-"+e.ID)).FillWidth().MaxWidth(760).Margin(2, 0, 4, 4).
		Padding(4, 4, 4, 12).Gap(5).BorderWidth(0, 0, 0, railW).BorderColor(railCol)
	if viewingInPanel {
		block.Background(panelAcc.Alpha(0.045))
	}

	block.Children(func() {
		bodyWrap := ui.Column(c).FillWidth().Gap(5)
		bodyWrap.Children(func() {
			// ── Row 1: Avatar (22px) + Name + Path + Model·Effort (inline muted text) | Right status + timer ──
			hdrRow := ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8)
			hdrRow.Children(func() {
				v1SubagentAvatar(c, p, "sub-av-"+e.ID, execAgent, info, 22, reduceMotion)

				ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Text(c, subagentDisplayName(info)).FontSize(13).FontWeight(620).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)

					if sp := subagentShortPath(info); sp != "" {
						ui.Text(c, truncateInline(sp, 28)).Font("monospace").FontSize(11.5).TextColor(p.TextSubtle).
							SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
					}

					modelPill := formatSubagentModelChip(info.Model)
					if info.Effort != "" {
						if modelPill != "" {
							modelPill += " · " + info.Effort
						} else {
							modelPill = info.Effort
						}
					}
					if modelPill != "" {
						ui.Text(c, "· "+modelPill).Font("monospace").FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
					}

					if isCrossAgent {
						ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle).SingleLine()
							runtimeLogoTinted(c, execAgent, 11, execSpec.LogoMono)
							ui.Text(c, s.tr("Cross-agent handoff")).FontSize(11).FontWeight(540).TextColor(execSpec.Acc).SingleLine()
						})
					}

					if info.Workspace != "" {
						ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Icon(c, lucide.GitBranch()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, info.Workspace).FontSize(11).TextColor(p.TextSubtle).SingleLine()
						})
					}
				})

				// Right status + timer
				ui.Row(c).AlignItems(ui.Center).Gap(6).Shrink(0).Children(func() {
					switch {
					case info.IsRunning:
						if reduceMotion {
							ui.Text(c, s.tr("Running")).FontSize(11.5).FontWeight(600).TextColor(p.RunAccent).SingleLine()
						} else {
							display.Text(c, s.tr("Running"), display.TextProps{
								FontSize: 11.5, Type: display.TextDefault, Rows: 1, Shiny: true,
							}).FontWeight(600).TextColor(p.RunAccent).Shrink(0)
						}
					case info.IsError:
						ui.Row(c).AlignItems(ui.Center).Gap(3).Children(func() {
							ui.Icon(c, lucide.X()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.FailAccent).Shrink(0)
							ui.Text(c, s.tr("Failed")).FontSize(11.5).FontWeight(600).TextColor(p.FailAccent).SingleLine()
						})
					case info.IsInterrupted:
						ui.Row(c).AlignItems(ui.Center).Gap(3).Children(func() {
							ui.Icon(c, lucide.Ban()).Size(11, 11).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, s.tr("Stopped")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
						})
					default:
						ui.Row(c).AlignItems(ui.Center).Gap(3).Children(func() {
							ui.Icon(c, lucide.Check()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.OkText).Shrink(0)
							ui.Text(c, s.tr("Done")).FontSize(11.5).FontWeight(580).TextColor(p.OkText).SingleLine()
						})
					}
					if dur >= time.Second {
						dCol := p.TextSubtle
						if info.IsRunning {
							dCol = p.RunAccent
						}
						ui.Text(c, fmtTraceDur(dur, zh)).Font("monospace").FontFeatures("tnum").
							FontSize(11).TextColor(dCol).SingleLine()
					}
				})
			})
			routeTip := fmt.Sprintf(s.tr("Delegated by %s → executed by %s"), orbAgentDisplayName(parentAgent), orbAgentDisplayName(execAgent))
			overlay.Tooltip(c, hdrRow, routeTip, overlay.TooltipProps{})

			// ── Row 2: Live FlipSlot (running) | Result up to 3 lines (done) | Error box (failed) ──
			switch {
			case info.IsRunning:
				if len(info.ChildSteps) > 0 {
					lastIdx := len(info.ChildSteps) - 1
					lastStep := info.ChildSteps[lastIdx]
					flipKey := fmt.Sprintf("%d|%s|%s", lastIdx, lastStep.Tool, lastStep.Target)
					ui.Box(c).FillWidth().Padding(0, 4, 0, 32).Children(func() {
						v1FlipSlot(c, p, "sub-flip-"+e.ID, 24, lastIdx, flipKey, reduceMotion, func(idx int, burstCap int) {
							if idx < 0 || idx >= len(info.ChildSteps) {
								idx = len(info.ChildSteps) - 1
							}
							st := info.ChildSteps[idx]
							lbl, _ := s.formatChildStepLabel(st)
							ph := childStepOrbPhase(st)
							ui.Row(c).FillWidth().Height(24).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Box(c).Size(16, 16).Center().Shrink(0).Opacity(0.86).Children(func() {
									agentOrb(c, fmt.Sprintf("sub-flip-orb-%s-%d", e.ID, idx), execAgent, ph, 14, false, agentOrbOpts{
										Dark:         p.Dark,
										ReduceMotion: reduceMotion,
										DisableAura:  true,
										UseFixedTime: true,
										FixedTime:    settledOrbFixedTime(ph),
									}, ui.Element{}, 0, 0)
								})
								ui.Text(c, lbl).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if burstCap > 0 {
									ui.Box(c).Height(16).Padding(0, 4).Radius(4).Center().Background(p.RunAccent.Alpha(0.14)).Children(func() {
										ui.Text(c, fmt.Sprintf("+%d", burstCap)).Font("monospace").FontSize(10).FontWeight(600).TextColor(p.RunAccent).SingleLine()
									})
								}
							})
						})
					})
				} else if info.Prompt != "" {
					ui.Box(c).FillWidth().Padding(0, 4, 0, 32).Children(func() {
						ui.Text(c, cleanSubagentPreview(info.Prompt, 120)).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
					})
				}

			case info.IsError:
				errMsg := cleanSubagentPreview(info.Output, 180)
				if errMsg == "" {
					errMsg = s.tr("Subagent did not finish")
				}
				ui.Row(c).FillWidth().Margin(0, 0, 0, 30).Gap(6).AlignItems(ui.Start).Children(func() {
					ui.Icon(c, lucide.TriangleAlert()).Size(12.5, 12.5).FontSize(12.5).TextColor(p.FailAccent).Margin(2, 0, 0, 0).Shrink(0)
					ui.Text(c, errMsg).FontSize(12).LineHeight(1.45).TextColor(p.FailAccent).MaxLines(2).Ellipsis("…").Grow(1).MinWidth(0)
				})

			default:
				preview := ""
				if info.Output != "" {
					preview = strings.TrimSpace(info.Output)
				} else if len(info.Targets) > 0 {
					for _, tg := range info.Targets {
						if tg.Message != "" {
							preview = strings.TrimSpace(tg.Message)
							break
						}
					}
				} else if info.Prompt != "" {
					preview = strings.TrimSpace(info.Prompt)
				}
				if preview != "" && !expanded {
					ui.Box(c).FillWidth().Padding(0, 4, 0, 30).Children(func() {
						ui.Text(c, cleanSubagentPreview(preview, 220)).FontSize(12).LineHeight(1.48).
							TextColor(p.TextMuted).MaxLines(3).Ellipsis("…")
					})
				}
			}

			// ── Row 3: Footer stats + 展开 (inline) + 查看会话 (opens side panel) ──
			ui.Row(c).FillWidth().Padding(0, 0, 0, 30).Gap(8).AlignItems(ui.Center).Children(func() {
				var metaParts []string
				steps := max(info.ChildCount, len(info.ChildSteps))
				if steps > 0 {
					if zh {
						if info.IsRunning {
							metaParts = append(metaParts, fmt.Sprintf("第 %d 步", steps))
						} else {
							metaParts = append(metaParts, fmt.Sprintf("%d 步", steps))
						}
					} else {
						metaParts = append(metaParts, fmt.Sprintf("%d steps", steps))
					}
				}
				if info.FilesCount > 0 {
					if zh {
						metaParts = append(metaParts, fmt.Sprintf("%d 个文件", info.FilesCount))
					} else {
						metaParts = append(metaParts, fmt.Sprintf("%d files", info.FilesCount))
					}
				}
				if len(info.Targets) > 1 {
					if zh {
						metaParts = append(metaParts, fmt.Sprintf("%d 个目标", len(info.Targets)))
					} else {
						metaParts = append(metaParts, fmt.Sprintf("%d targets", len(info.Targets)))
					}
				}
				if info.Background {
					if zh {
						metaParts = append(metaParts, "后台")
					} else {
						metaParts = append(metaParts, "async")
					}
				}
				if len(metaParts) > 0 {
					ui.Text(c, strings.Join(metaParts, " · ")).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
				}
				ui.Spacer(c)

				if hasDetails {
					expLbl := s.tr("Expand")
					if expanded {
						expLbl = s.tr("Collapse")
					}
					expBtn := ui.ButtonBase(c.Key("sub-inline-"+e.ID)).Label(expLbl).
						Height(22).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if expanded || expBtn.Hovered() {
						expBtn.Background(p.SurfaceHover)
					}
					expBtn.Children(func() {
						ic := lucide.ChevronDown()
						if expanded {
							ic = lucide.ChevronUp()
						}
						ui.Text(c, expLbl).FontSize(11).FontWeight(520).TextColor(p.TextMuted).SingleLine()
						ui.Icon(c, ic).Size(11, 11).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					}).OnClick(func() {
						v.toggleTimelineDetails(expandKey)
					})
				}

				if viewingInPanel {
					viewingLbl := s.tr("Viewing in side panel")
					if zh {
						viewingLbl = "正在侧边面板查看"
					}
					ui.Row(c).Height(22).Padding(0, 4).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Box(c).Size(6, 6).Radius(3).Background(panelAcc).Shrink(0)
						ui.Text(c, viewingLbl).FontSize(11).FontWeight(600).TextColor(panelAcc).SingleLine()
					})
				} else {
					viewLbl := s.tr("View session")
					if zh {
						viewLbl = "查看会话"
					}
					viewBtn := ui.ButtonBase(c.Key("sub-view-"+e.ID)).Label(viewLbl).
						Height(22).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if viewBtn.Hovered() {
						viewBtn.Background(p.SurfaceHover)
					}
					viewBtn.Children(func() {
						ui.Text(c, viewLbl).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						ui.Icon(c, lucide.ExternalLink()).Size(11, 11).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					}).OnClick(func() {
						s.selectedSubagentID = e.ID
						s.subagentPanelOpen = true
					})
				}
			})
		})

		// Inline expandable preview directly on the rail (no boxed container)
		if expanded && hasDetails {
			ui.Column(c).FillWidth().Padding(6, 0, 4, 30).Gap(8).Children(func() {
				if len(info.Targets) > 0 {
					s.subagentTargetsSection(c, p, t, e.ID, info.Targets)
				}
				if len(info.ChildSteps) > 0 {
					steps := info.ChildSteps
					if len(steps) > 8 {
						steps = steps[len(steps)-8:]
					}
					s.subagentChildStepsSection(c, p, e.ID, execAgent, steps, info.ChildCount, reduceMotion)
				}
				if info.Prompt != "" {
					promptHdr := s.tr("Task prompt")
					if info.Action == subActionMessage {
						promptHdr = s.tr("Message content")
					}
					s.subagentTextSection(c, p, "prompt-"+e.ID, promptHdr, info.Prompt, false)
				}
				if info.Output != "" {
					outHdr := s.tr("Subagent result")
					if info.IsError {
						outHdr = s.tr("Error details")
					}
					s.subagentMarkdownSection(c, p, t, "out-"+e.ID, outHdr, info.Output, info.IsError)
				}
			})
		}
	})
}

func (s *desktop) subagentTargetsSection(c *ui.Context, p palette, t domain.Thread, entryID string, targets []subagentTargetState) {
	hdr := s.tr("Subagent states")
	ui.Column(c).FillWidth().Gap(4).Children(func() {
		ui.Text(c, fmt.Sprintf("%s · %d", hdr, len(targets))).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
		ui.Column(c).FillWidth().Gap(5).Padding(2, 0, 2, 10).BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
			for i, tg := range targets {
				stLbl, stTone := s.subagentTargetStatusLabel(tg.Status)
				dotCol := p.TextSubtle
				badgeFg := p.TextMuted
				switch stTone {
				case "running":
					dotCol, badgeFg = p.Accent, p.Accent
				case "completed":
					dotCol, badgeFg = p.Success, p.Success
				case "failed":
					dotCol, badgeFg = p.Danger, p.Danger
				case "interrupted":
					dotCol, badgeFg = p.Warning, p.Warning
				}
				ui.Column(c.Key(fmt.Sprintf("sub-tg-%s-%d", entryID, i))).FillWidth().Gap(3).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Box(c).Size(6, 6).Radius(999).Background(dotCol).Shrink(0)
						ui.Text(c, "#"+shortAgentRef(tg.ID)).Font("monospace").FontSize(11).FontWeight(560).
							TextColor(p.Text).SingleLine().Selectable()
						ui.Spacer(c)
						ui.Text(c, stLbl).FontSize(10.5).FontWeight(560).TextColor(badgeFg).SingleLine().Shrink(0)
					})
					if tg.Message != "" {
						s.chatMarkdown(c, t, fmt.Sprintf("sub-tg-md-%s-%d", entryID, i), tg.Message, lmarkdown.MarkdownProps{
							Variant:    lmarkdown.Chat,
							FontSize:   12,
							LineHeight: 1.5,
						})
					}
				})
			}
		})
	})
}

func (s *desktop) subagentChildStepsSection(c *ui.Context, p palette, entryID, execAgent string, steps []subagentChildStep, totalCount int, reduceMotion bool) {
	hdr := s.tr("Subagent activity")
	if totalCount > 0 {
		if s.isZH() {
			hdr = fmt.Sprintf("%s · %d 步", hdr, totalCount)
		} else {
			hdr = fmt.Sprintf("%s · %d steps", hdr, totalCount)
		}
	}
	ui.Column(c).FillWidth().Gap(4).Children(func() {
		ui.Text(c, hdr).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
		ui.Scroll(c.Key("sub-steps-scroll-" + entryID)).MaxHeight(132).FillWidth().Children(func() {
			ui.Column(c).FillWidth().Margin(0, 0, 0, 4).Padding(2, 0, 2, 10).
				BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Gap(3).Children(func() {
				for idx, st := range steps {
					lbl, _ := s.formatChildStepLabel(st)
					ph := childStepOrbPhase(st)
					rowH := float32(20)
					if p.Nebula {
						rowH = 28
					}
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).MinHeight(rowH).Children(func() {
						ui.Box(c).Size(16, 16).Center().Shrink(0).Opacity(0.82).Children(func() {
							agentOrb(c, fmt.Sprintf("sub-step-orb-%s-%d", entryID, idx), execAgent, ph, 14, false, agentOrbOpts{
								Dark:         p.Dark,
								ReduceMotion: reduceMotion,
								DisableAura:  true,
								UseFixedTime: true,
								FixedTime:    settledOrbFixedTime(ph),
							}, ui.Element{}, 0, 0)
						})
						ui.Text(c, lbl).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
					})
				}
			})
		})
	})
}

func (s *desktop) subagentTextSection(c *ui.Context, p palette, key, label, text string, isErr bool) {
	railCol := p.BorderSubtle
	if isErr {
		railCol = p.Danger.Alpha(0.70)
	}
	ui.Column(c).FillWidth().Gap(3).Children(func() {
		ui.Row(c).FillWidth().Height(22).AlignItems(ui.Center).Children(func() {
			ui.Text(c, label).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			action.CopyButton(c.Key("copy-"+key), text, action.CopyButtonProps{Size: ltheme.Small})
		})
		ui.Box(c).FillWidth().Padding(2, 0, 2, 10).BorderWidth(0, 0, 0, 1.5).BorderColor(railCol).Children(func() {
			ui.Scroll(c.Key("scroll-" + key)).MaxHeight(156).FillWidth().Children(func() {
				ui.Text(c, text).FontSize(12).LineHeight(1.52).TextColor(p.Text).Selectable()
			})
		})
	})
}

func (s *desktop) subagentMarkdownSection(c *ui.Context, p palette, t domain.Thread, key, label, md string, isErr bool) {
	railCol := p.BorderSubtle
	if isErr {
		railCol = p.Danger.Alpha(0.70)
	}
	ui.Column(c).FillWidth().Gap(3).Children(func() {
		ui.Row(c).FillWidth().Height(22).AlignItems(ui.Center).Children(func() {
			ui.Text(c, label).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			action.CopyButton(c.Key("copy-"+key), md, action.CopyButtonProps{Size: ltheme.Small})
		})
		ui.Box(c).FillWidth().Padding(2, 0, 2, 10).BorderWidth(0, 0, 0, 1.5).BorderColor(railCol).Children(func() {
			ui.Scroll(c.Key("scroll-" + key)).MaxHeight(280).FillWidth().Children(func() {
				s.chatMarkdown(c, t, "md-"+key, md, lmarkdown.MarkdownProps{
					Variant:    lmarkdown.Chat,
					FontSize:   12.5,
					LineHeight: 1.55,
				})
			})
		})
	})
}

func countSubagentsInRows(rows []timelineRow) int {
	n := 0
	for _, r := range rows {
		if r.kind == timelineRowSubagentGroup {
			n += len(r.tools)
		}
	}
	return n
}

func (s *desktop) findTaskForEntry(t domain.Thread, e domain.Entry) (domain.Task, bool) {
	title := strings.TrimSpace(e.Title)
	for _, tk := range s.snapshot.Tasks {
		if tk.Title == title && (tk.SourceThreadID == t.ID || tk.TargetThreadID == t.ID || tk.WorkerThreadID == t.ID) {
			return tk, true
		}
	}
	return domain.Task{}, false
}

// taskTimelineCard renders Akivili's delegated task / handoff trace item as a flat
// borderless left-rail block (no card box).
func (s *desktop) taskTimelineCard(c *ui.Context, p palette, t domain.Thread, e domain.Entry) {
	stLower := strings.ToLower(strings.TrimSpace(e.Status))
	railCol, tileFg, badgeFg := p.Accent.Alpha(0.65), p.Accent, p.Info
	statusLabel := s.tr(e.Status)
	switch stLower {
	case "task_request", "implementing", "verifying", "reviewing":
		badgeFg = p.Accent
		if stLower == "task_request" {
			statusLabel = s.tr("Delegated")
		}
	case "task_ready", "ready_for_acceptance":
		railCol, tileFg, badgeFg = p.Success.Alpha(0.70), p.Success, p.Success
		statusLabel = s.tr("Ready for acceptance")
	case "task_accepted", "accepted", "completed":
		railCol, tileFg, badgeFg = p.Success.Alpha(0.70), p.Success, p.Success
		statusLabel = s.tr("Accepted")
	case "task_blocked", "blocked", "needs_reconcile":
		railCol, tileFg, badgeFg = p.Warning.Alpha(0.75), p.Warning, p.Warning
		statusLabel = s.tr("Blocked")
	case "task_note":
		railCol = p.BorderSubtle
		statusLabel = s.tr("Task note")
	}

	matchedTask, hasTask := s.findTaskForEntry(t, e)
	var workerThread domain.Thread
	hasWorker := false
	if hasTask {
		if w, ok := s.thread(matchedTask.WorkerThreadID); ok && w.ID != t.ID {
			workerThread = w
			hasWorker = true
		}
	}

	ui.Column(c.Key("task-card-"+e.ID)).FillWidth().MaxWidth(760).Margin(2, 0, 4, 4).Padding(3, 0, 3, 12).Gap(5).
		BorderWidth(0, 0, 0, 1.5).BorderColor(railCol).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			ui.Icon(c, lucide.GitPullRequest()).Size(13.5, 13.5).FontSize(13.5).TextColor(tileFg).Shrink(0)
			ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Text(c, e.Title).FontSize(13).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
				if hasWorker && workerThread.Runtime != "" {
					ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
						runtimeLogo(c, workerThread.Runtime, 11)
						ui.Text(c, runtimeName(workerThread.Runtime)).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					})
				}
			})
			if statusLabel != "" {
				ui.Text(c, statusLabel).FontSize(11).FontWeight(560).TextColor(badgeFg).SingleLine().Shrink(0)
			}
			if hasWorker {
				openBtn := ui.ButtonBase(c.Key("task-open-worker-"+e.ID)).Label(s.tr("Open worker")).
					Height(22).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if openBtn.Hovered() {
					openBtn.Background(p.SurfaceHover)
				}
				openBtn.Children(func() {
					ui.Text(c, s.tr("Open worker")).FontSize(11).FontWeight(520).TextColor(p.TextMuted).SingleLine()
					ui.Icon(c, lucide.ChevronRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
				}).OnClick(func() { s.selectThread(workerThread) })
			}
		})

		if strings.TrimSpace(e.Text) != "" {
			ui.Box(c).FillWidth().Padding(0, 0, 0, 22).Children(func() {
				s.chatMarkdown(c, t, "task-md-"+e.ID, e.Text, lmarkdown.MarkdownProps{
					Variant:    lmarkdown.Chat,
					FontSize:   12.5,
					LineHeight: 1.5,
				})
			})
		}
	})
}

// ============================================================================
// Section 11: Subagent Orbital Telemetry & Dedicated Subagent Side Panel
// ============================================================================

type subagentPanelItem struct {
	Entry    domain.Entry
	Info     subagentInfo
	Spec     satOrbSpec
	IsCross  bool
	ParentID string
}

func childStepOrbPhase(st subagentChildStep) orbPhase {
	tool := strings.ToLower(strings.TrimSpace(st.Tool))
	target := strings.ToLower(strings.TrimSpace(st.Target))
	switch {
	case strings.Contains(tool, "search"), strings.Contains(tool, "grep"), strings.Contains(tool, "glob"),
		strings.Contains(tool, "read"), strings.Contains(tool, "find"), strings.Contains(tool, "list"):
		return phaseToolSearch
	case strings.Contains(tool, "edit"), strings.Contains(tool, "write"), strings.Contains(tool, "patch"),
		strings.Contains(tool, "file"):
		return phaseToolEdit
	case strings.Contains(tool, "web"), strings.Contains(tool, "fetch"), strings.Contains(tool, "browser"),
		strings.Contains(tool, "mcp"):
		return phaseToolWeb
	case strings.Contains(tool, "test"), strings.Contains(tool, "build"), strings.Contains(tool, "vet"):
		return phaseToolTest
	case strings.Contains(tool, "bash"), strings.Contains(tool, "shell"), strings.Contains(tool, "command"):
		if strings.Contains(target, "test") || strings.Contains(target, "vet") || strings.Contains(target, "build") || strings.Contains(target, "pytest") {
			return phaseToolTest
		}
		if strings.Contains(target, "rg ") || strings.Contains(target, "grep ") || strings.Contains(target, "get-content") || strings.Contains(target, "select-string") {
			return phaseToolSearch
		}
		return phaseToolShell
	}
	return phaseThinking
}

func subagentOrbPhase(info subagentInfo) orbPhase {
	switch {
	case info.IsError:
		return phaseError
	case info.IsInterrupted:
		return phaseInterrupted
	case !info.IsRunning:
		return phaseDone
	case info.Action == subActionWait:
		return phaseApproval
	}
	if len(info.ChildSteps) > 0 {
		if ph := childStepOrbPhase(info.ChildSteps[len(info.ChildSteps)-1]); ph != phaseThinking {
			return ph
		}
	}
	roleLow := strings.ToLower(info.Role + " " + info.Prompt)
	switch {
	case strings.Contains(roleLow, "search") || strings.Contains(roleLow, "搜索") || strings.Contains(roleLow, "检索") || strings.Contains(roleLow, "扫描") || strings.Contains(roleLow, "grep"):
		return phaseToolSearch
	case strings.Contains(roleLow, "edit") || strings.Contains(roleLow, "write") || strings.Contains(roleLow, "修改") || strings.Contains(roleLow, "重构") || strings.Contains(roleLow, "补丁"):
		return phaseToolEdit
	case strings.Contains(roleLow, "test") || strings.Contains(roleLow, "验证") || strings.Contains(roleLow, "测试") || strings.Contains(roleLow, "build"):
		return phaseToolTest
	case strings.Contains(roleLow, "shell") || strings.Contains(roleLow, "命令") || strings.Contains(roleLow, "运行"):
		return phaseToolShell
	case strings.Contains(roleLow, "web") || strings.Contains(roleLow, "文档") || strings.Contains(roleLow, "fetch"):
		return phaseToolWeb
	default:
		return phaseThinking
	}
}

func subagentSatStatus(info subagentInfo) satStatus {
	switch {
	case info.IsError:
		return satFail
	case info.IsInterrupted:
		return satQueued
	case info.IsRunning:
		if info.Action == subActionWait {
			return satWait
		}
		return satRun
	default:
		return satDone
	}
}

// collectSubagentsForRun returns both detailed panel items and compact satOrbSpecs
// for the given runID (or the latest run containing subagents when runID is empty or has none).
func (s *desktop) collectSubagentsForRun(history []domain.Entry, runID, parentRuntime string) ([]subagentPanelItem, []satOrbSpec) {
	if len(history) == 0 {
		return nil, nil
	}
	targetRun := runID
	if targetRun != "" {
		foundInRun := false
		for _, e := range history {
			if e.RunID == targetRun && isSubagentToolEntry(e) {
				foundInRun = true
				break
			}
		}
		if !foundInRun {
			return nil, nil
		}
	} else {
		// Pick the most recent run that had subagents.
		for i := len(history) - 1; i >= 0; i-- {
			if isSubagentToolEntry(history[i]) {
				targetRun = history[i].RunID
				break
			}
		}
	}

	parentID := canonicalOrbAgentID(parentRuntime)
	var items []subagentPanelItem
	execTotals := make(map[string]int, 4)
	for _, e := range history {
		if targetRun != "" && e.RunID != targetRun {
			continue
		}
		if !isSubagentToolEntry(e) {
			continue
		}
		info := s.parseSubagentEntry(e)
		exec := inferSubagentExecutor(info, parentRuntime)
		execTotals[exec]++
		items = append(items, subagentPanelItem{
			Entry:    e,
			Info:     info,
			IsCross:  exec != parentID,
			ParentID: parentID,
			Spec: satOrbSpec{
				ID:       e.ID,
				Executor: exec,
				Phase:    subagentOrbPhase(info),
				Status:   subagentSatStatus(info),
				Task:     info.Role,
				Model:    formatSubagentModelChip(info.Model),
			},
		})
	}
	if len(items) == 0 {
		return nil, nil
	}
	// Spec 11.7: same-agent duplicates are distinguished by "#1", "#2", ...
	execIdx := make(map[string]int, len(execTotals))
	sats := make([]satOrbSpec, len(items))
	for i := range items {
		exec := items[i].Spec.Executor
		execIdx[exec]++
		lbl := orbAgentShortName(exec)
		if execTotals[exec] > 1 {
			lbl = fmt.Sprintf("%s #%d", lbl, execIdx[exec])
		}
		items[i].Spec.Label = lbl
		sats[i] = items[i].Spec
	}
	return items, sats
}

func (s *desktop) threadSubagents(t domain.Thread) ([]subagentPanelItem, []satOrbSpec) {
	v := s.sessions[t.ID]
	if v == nil || len(v.history) == 0 {
		return nil, nil
	}
	runID := ""
	if activeRun, ok := s.active(t.ID); ok {
		runID = activeRun.ID
		if items, sats := s.collectSubagentsForRun(v.history, runID, t.Runtime); len(items) > 0 {
			return items, sats
		}
	}
	return s.collectSubagentsForRun(v.history, "", t.Runtime)
}

func (s *desktop) threadHasPendingApproval(threadID string) bool {
	for _, a := range s.snapshot.Approvals {
		if a.ThreadID == threadID && a.Decision == "" {
			return true
		}
	}
	return false
}

// threadOrbPhase resolves the canonical Section 11 orbPhase for a thread across
// Sidebar tiles, Titlebar capsule, Main Running Capsule, and Subagent Panel Hero.
func (s *desktop) threadOrbPhase(t domain.Thread, state domain.State) orbPhase {
	awaitApproval := s.threadHasPendingApproval(t.ID)
	needsConfirm := state == domain.NeedsReconcile
	var hist []domain.Entry
	if v := s.sessions[t.ID]; v != nil {
		hist = v.history
	}
	runID := ""
	if activeRun, ok := s.active(t.ID); ok {
		runID = activeRun.ID
		state = activeRun.State
		needsConfirm = state == domain.NeedsReconcile
	}
	return inferActiveOrbPhase(hist, runID, state, awaitApproval, needsConfirm)
}

func (s *desktop) cycleSubagentPanelTab(t domain.Thread, delta int) {
	items, _ := s.threadSubagents(t)
	if len(items) <= 1 {
		return
	}
	cur := 0
	for i, it := range items {
		if it.Entry.ID == s.selectedSubagentID {
			cur = i
			break
		}
	}
	next := (cur + delta + len(items)) % len(items)
	s.selectedSubagentID = items[next].Entry.ID
}

func (s *desktop) locateSubagentInTimeline(t domain.Thread, v *sessionView, entryID string) {
	if v == nil || entryID == "" {
		return
	}
	rows := s.timelineListRows(t.ID, v)
	offset := 0
	if v.older {
		offset = 1
	}
	for i, r := range rows {
		if r.model == nil {
			continue
		}
		if r.model.entry.ID == entryID {
			v.list.ScrollTo(offset+i, ui.Center)
			return
		}
		for _, tool := range r.model.tools {
			if tool.ID == entryID {
				v.list.ScrollTo(offset+i, ui.Center)
				return
			}
		}
		// If folded inside a completed turn receipt, expand that receipt first!
		if r.model.kind == timelineRowWorkHeader && len(r.model.folded) > 0 {
			for _, f := range r.model.folded {
				for _, tool := range f.tools {
					if tool.ID == entryID {
						v.expanded[r.model.key] = true
						v.list.ScrollTo(offset+i, ui.Start)
						return
					}
				}
			}
		}
	}
}

type subagentPanelLocal struct {
	showOrb bool
}

// subagentPanel renders the SPEC §5.13 V1 Subagent Session Side Panel (448px on desktop ≥1100px,
// compact bottom/overlay drawer on narrower viewports): ← 主会话, multi-subagent tabs,
// 34px avatar meta header, Task prompt box, V1 Breathing Trace child steps + output Markdown,
// and footer actions (Locate in main session + Copy result).
func (s *desktop) subagentPanel(c *ui.Context, p palette, t domain.Thread, v *sessionView, compactDrawer bool) {
	items, sats := s.threadSubagents(t)
	state := s.threadState(t.ID)
	running := state == domain.Running || state == domain.Dispatching || state == domain.Cancelling
	parentPhase := s.threadOrbPhase(t, state)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	now := c.Now()

	runningSubs := 0
	execCounts := make(map[string]int, 4)
	for _, it := range items {
		if it.Info.IsRunning {
			runningSubs++
		}
		execCounts[it.Spec.Executor]++
	}
	if runningSubs > 0 {
		c.After(250 * time.Millisecond)
	}

	// Reset stale agent filter if no matching items exist.
	if s.subagentFilterAgent != "" && execCounts[s.subagentFilterAgent] == 0 {
		s.subagentFilterAgent = ""
	}

	var filtered []subagentPanelItem
	for _, it := range items {
		if s.subagentFilterAgent == "" || it.Spec.Executor == s.subagentFilterAgent {
			filtered = append(filtered, it)
		}
	}

	// Resolve active selected subagent item (default to first filtered item).
	var activeItem *subagentPanelItem
	for i := range filtered {
		if filtered[i].Entry.ID == s.selectedSubagentID {
			activeItem = &filtered[i]
			break
		}
	}
	if activeItem == nil && len(filtered) > 0 {
		activeItem = &filtered[0]
		s.selectedSubagentID = activeItem.Entry.ID
	}

	panelBg := p.Surface
	if p.Nebula {
		panelBg = p.Sidebar
	}
	panelBorder := p.Border
	root := ui.Column(c.Key("subagent-panel-"+t.ID)).Background(panelBg).Clip().Shrink(0)
	local := ui.Local(root, "sub-panel-local", func() subagentPanelLocal { return subagentPanelLocal{} })
	if compactDrawer {
		root.FillWidth().HeightPercent(52).MinHeight(260).MaxHeight(460).
			Radius(14, 14, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(panelBorder)
	} else {
		root.Width(448).FillHeight().MinHeight(0).BorderWidth(0, 0, 0, 1).BorderColor(panelBorder)
	}

	root.Children(func() {
		// ── Top Bar: ← 主会话 | Subagents count | Orb toggle | × ──
		ui.Row(c).FillWidth().Height(44).Padding(0, 10, 0, 10).Gap(8).AlignItems(ui.Center).Shrink(0).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			backLbl := s.tr("Main session")
			if zh {
				backLbl = "主会话"
			}
			backBtn := ui.ButtonBase(c.Key("sub-panel-back")).Label(backLbl).
				Height(26).Padding(0, 8, 0, 6).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if backBtn.Hovered() {
				backBtn.Background(p.SurfaceHover)
			}
			backBtn.Children(func() {
				ui.Icon(c, lucide.ArrowLeft()).Size(13, 13).FontSize(13).TextColor(p.TextMuted).Shrink(0)
				ui.Text(c, backLbl).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine()
			}).OnClick(func() {
				s.subagentPanelOpen = false
			})

			ui.Box(c).Width(1).Height(14).Background(p.Border).Shrink(0)

			titleTxt := fmt.Sprintf("%s · %d", s.tr("Subagents"), len(items))
			ui.Text(c, titleTxt).FontSize(12).FontWeight(560).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
			if runningSubs > 0 {
				ui.Text(c, fmt.Sprintf("· %d %s", runningSubs, s.tr("running"))).
					FontSize(11.5).FontWeight(600).TextColor(p.RunAccent).SingleLine()
			}
			ui.Spacer(c)

			if len(items) > 0 {
				orbBtn := ui.ButtonBase(c.Key("sub-panel-orb-toggle")).Label(s.tr("Orbital overview")).
					Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				if local.showOrb {
					orbBtn.Background(p.Primary.Alpha(0.14)).Border(1, p.Primary.Alpha(0.32))
				} else if orbBtn.Hovered() {
					orbBtn.Background(p.SurfaceHover)
				}
				orbBtn.Children(func() {
					icCol := p.TextMuted
					if local.showOrb {
						icCol = p.Primary
					}
					ui.Icon(c, lucide.Sparkles()).Size(12.5, 12.5).FontSize(12.5).TextColor(icCol)
				}).OnClick(func() {
					local.showOrb = !local.showOrb
				})
				overlay.Tooltip(c, orbBtn, s.tr("Orbital overview"), overlay.TooltipProps{})
			}

			closeBtn := ui.ButtonBase(c.Key("close-subagent-panel")).Label(s.tr("Close")).
				Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
			if closeBtn.Hovered() {
				closeBtn.Background(p.SurfaceHover)
			}
			closeBtn.Children(func() {
				ui.Icon(c, lucide.X()).Size(13, 13).FontSize(13).TextColor(p.TextMuted)
			}).OnClick(func() {
				s.subagentPanelOpen = false
			})
		})

		if len(items) == 0 {
			ui.Column(c).Grow(1).FillWidth().Center().Padding(24).Gap(8).Children(func() {
				ui.Icon(c, lucide.Bot()).Size(22, 22).FontSize(22).TextColor(p.TextSubtle)
				ui.Text(c, s.tr("No active subagents")).FontSize(13).TextColor(p.TextMuted)
			})
			return
		}

		// Optional Orbital Stage (toggled on demand)
		if local.showOrb {
			stageW := float32(416)
			stageH := float32(180)
			orbSz := float32(160)
			maxVis := 5
			if compactDrawer {
				stageW = 320
				stageH = 148
				orbSz = 132
				maxVis = 3
			}
			ui.Box(c).FillWidth().Padding(10, 12, 6, 12).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				heroSatOrbStage(c, p, "sub-panel-hero-"+t.ID, t.Runtime, parentPhase,
					stageW, stageH, orbSz, running || runningSubs > 0, !compactDrawer && len(sats) <= 5, zh,
					agentOrbOpts{
						Effort:        s.effectiveThreadEffort(t),
						Dark:          p.Dark,
						ReduceMotion:  reduceMotion,
						StartMark:     false,
						CoreScale:     0.50,
						OrbitRadius:   1.95,
						OrbitTiltDeg:  58,
						SatScale:      0.19,
						MaxVisibleSat: maxVis,
						StatusRing:    true,
						Trail:         0.35,
						Satellites:    sats,
					})
			})
		}

		// ── Executor Filter Chips (when >= 6 subagents) ──
		if len(items) >= 6 {
			ui.Row(c).FillWidth().Padding(6, 12, 4, 12).Gap(5).Wrap().AlignItems(ui.Center).Shrink(0).Children(func() {
				filterChip := func(id, label string, count int, tint ui.Color, showLogo bool) {
					active := s.subagentFilterAgent == id
					btn := ui.ButtonBase(c.Key("sub-filter-"+id)).Label(label).
						Height(23).Padding(0, 8, 0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					fg := p.TextMuted
					if active {
						btn.Background(tint.Alpha(0.18)).Border(1, tint.Alpha(0.50))
						fg = tint
					} else if btn.Hovered() {
						btn.Background(p.SurfaceHover).Border(1, p.Border)
						fg = p.Text
					} else {
						btn.Background(p.SurfaceRaised).Border(1, p.BorderSubtle)
					}
					btn.Children(func() {
						if showLogo {
							sp := agentColors(id, p.Dark)
							runtimeLogoTinted(c, id, 11, sp.LogoMono)
						}
						ui.Text(c, fmt.Sprintf("%s %d", label, count)).FontSize(11).FontWeight(580).
							FontFeatures("tnum").TextColor(fg).SingleLine()
					}).OnClick(func() {
						s.subagentFilterAgent = id
					})
				}
				filterChip("", s.tr("All"), len(items), p.Primary, false)
				for _, agID := range []string{"codex", "claude", "agy", "opencode"} {
					if cnt := execCounts[agID]; cnt > 0 {
						sp := agentColors(agID, p.Dark)
						filterChip(agID, orbAgentShortName(agID), cnt, sp.Acc, true)
					}
				}
			})
		}

		// ── Multi-Subagent Tabs (SPEC §5.13, Ctrl+[ / Ctrl+] to switch) ──
		if len(filtered) > 1 {
			panelAcc := subagentPanelAccent(p)
			ui.Row(c).FillWidth().Padding(7, 10, 7, 10).Gap(5).Wrap().AlignItems(ui.Center).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				for _, it := range filtered {
					item := it
					isSel := activeItem != nil && activeItem.Entry.ID == item.Entry.ID
					tab := ui.ButtonBase(c.Key("sub-tab-"+item.Entry.ID)).Label(subagentDisplayName(item.Info)).
						Height(26).Padding(0, 8, 0, 6).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					fg := p.TextMuted
					if isSel {
						tab.Background(panelAcc.Alpha(0.11)).Border(1, panelAcc.Alpha(0.55))
						fg = panelAcc
					} else if tab.Hovered() {
						tab.Background(p.SurfaceHover).Border(1, p.Border)
						fg = p.Text
					} else {
						tab.Background(p.Surface.Alpha(0.5)).Border(1, p.BorderSubtle)
					}
					dotCol := p.OkText
					switch {
					case item.Info.IsRunning:
						dotCol = p.RunAccent
					case item.Info.IsError:
						dotCol = p.FailAccent
					case item.Info.IsInterrupted:
						dotCol = p.TextSubtle
					}
					tab.Children(func() {
						ui.Box(c).Size(6.5, 6.5).Radius(4).Background(dotCol).Shrink(0)
						ui.Text(c, truncateInline(subagentDisplayName(item.Info), 16)).FontSize(11.5).FontWeight(560).
							TextColor(fg).SingleLine()
					}).OnClick(func() {
						s.selectedSubagentID = item.Entry.ID
					})
				}
			})
		}

		if activeItem == nil {
			return
		}
		item := *activeItem
		info := item.Info
		execSpec := agentColors(item.Spec.Executor, p.Dark)
		dur := entryDuration(item.Entry, now, info.IsRunning)

		// ── Meta Header (34px avatar + Name + Path + Model·Effort + Status + Timer) ──
		ui.Row(c).FillWidth().Padding(12, 14, 10, 14).Gap(10).AlignItems(ui.Center).Shrink(0).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			v1SubagentAvatar(c, p, "sub-panel-av-"+item.Entry.ID, item.Spec.Executor, info, 34, reduceMotion)

			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Text(c, subagentDisplayName(info)).FontSize(14).FontWeight(650).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)
					ui.Spacer(c)
					switch {
					case info.IsRunning:
						ui.Text(c, s.tr("Running")).FontSize(11.5).FontWeight(600).TextColor(p.RunAccent).SingleLine()
					case info.IsError:
						ui.Text(c, s.tr("Failed")).FontSize(11.5).FontWeight(600).TextColor(p.FailAccent).SingleLine()
					case info.IsInterrupted:
						ui.Text(c, s.tr("Stopped")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
					default:
						ui.Row(c).Gap(3).AlignItems(ui.Center).Children(func() {
							ui.Icon(c, lucide.Check()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.OkText).Shrink(0)
							ui.Text(c, s.tr("Done")).FontSize(11.5).FontWeight(580).TextColor(p.OkText).SingleLine()
						})
					}
					if dur >= time.Second {
						ui.Text(c, fmtTraceDur(dur, zh)).Font("monospace").FontFeatures("tnum").
							FontSize(11).TextColor(p.TextSubtle).SingleLine()
					}
				})

				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
					if sp := subagentShortPath(info); sp != "" {
						ui.Text(c, sp).Font("monospace").FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					}
					modelPill := formatSubagentModelChip(info.Model)
					if info.Effort != "" {
						if modelPill != "" {
							modelPill += " · " + info.Effort
						} else {
							modelPill = info.Effort
						}
					}
					if modelPill != "" {
						ui.Row(c).Height(17).Padding(0, 5).Radius(4).AlignItems(ui.Center).Shrink(0).
							Background(p.SurfaceHover).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, modelPill).Font("monospace").FontSize(10).TextColor(p.TextMuted).SingleLine()
						})
					}
					tagTxt := s.tr("Same agent")
					tagBg, tagFg := p.SurfaceHover, p.TextSubtle
					if item.IsCross {
						tagTxt = s.tr("Cross-agent")
						tagBg, tagFg = execSpec.Acc.Alpha(0.14), execSpec.Acc
					}
					ui.Row(c).Height(17).Padding(0, 5).Radius(4).AlignItems(ui.Center).Shrink(0).
						Background(tagBg).Children(func() {
						ui.Text(c, tagTxt).FontSize(9.5).FontWeight(600).TextColor(tagFg).SingleLine()
					})
				})
			})
		})

		// ── Scrollable Session Trace Body (Task + V1 Steps + Targets + Result Markdown) ──
		ui.Scroll(c.Key("sub-panel-scroll-"+t.ID+"-"+item.Entry.ID)).Grow(1).MinHeight(0).FillWidth().Children(func() {
			ui.Column(c).FillWidth().Padding(12, 14, 16, 14).Gap(12).Children(func() {
				// 1. Task Prompt Box (with Codex encrypted_content fallback)
				taskHdr := s.tr("Task")
				if zh {
					taskHdr = "任务"
				}
				if info.Prompt != "" {
					s.subagentTextSection(c, p, "panel-prompt-"+item.Entry.ID, taskHdr, info.Prompt, false)
				} else {
					note := "任务提示已由运行时省略或加密"
					if !zh {
						note = "Task prompt omitted or encrypted by runtime"
					}
					ui.Column(c).FillWidth().Padding(2, 0, 2, 10).Gap(3).
						BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
						ui.Text(c, taskHdr).FontSize(10.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine()
						ui.Text(c, note).FontSize(11.5).TextColor(p.TextSubtle)
					})
				}

				// 2. Delegation route line (a11y)
				routeTxt := fmt.Sprintf(s.tr("Delegated by %s → executed by %s"), orbAgentDisplayName(item.ParentID), orbAgentDisplayName(item.Spec.Executor))
				ui.Text(c, routeTxt).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")

				// 3. V1 Breathing Trace child steps
				if len(info.ChildSteps) > 0 {
					stepsHdr := fmt.Sprintf("%s · %d", s.tr("Execution trace"), max(info.ChildCount, len(info.ChildSteps)))
					if zh {
						stepsHdr = fmt.Sprintf("执行步骤 · %d 步", max(info.ChildCount, len(info.ChildSteps)))
					}
					ui.Column(c).FillWidth().Gap(5).Children(func() {
						ui.Text(c, stepsHdr).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).SingleLine()
						ui.Column(c).FillWidth().Gap(2).Padding(4, 0, 4, 10).
							BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
							for idx, st := range info.ChildSteps {
								isLastRunning := info.IsRunning && idx == len(info.ChildSteps)-1
								lbl, _ := s.formatChildStepLabel(st)
								ph := childStepOrbPhase(st)
								ui.Row(c.Key(fmt.Sprintf("sp-st-%s-%d", item.Entry.ID, idx))).FillWidth().MinHeight(24).
									Gap(7).AlignItems(ui.Center).Children(func() {
									orbBox := ui.Box(c.Key(fmt.Sprintf("sp-orb-box-%s-%d", item.Entry.ID, idx))).Size(18, 18).Center().Shrink(0)
									if !isLastRunning {
										orbBox.Opacity(0.82)
									}
									orbBox.Children(func() {
										agentOrb(c, fmt.Sprintf("sp-orb-%s-%d", item.Entry.ID, idx), item.Spec.Executor, ph, 16, isLastRunning, agentOrbOpts{
											Dark:         p.Dark,
											ReduceMotion: reduceMotion,
											DisableAura:  true,
											UseFixedTime: !isLastRunning,
											FixedTime:    settledOrbFixedTime(ph),
										}, ui.Element{}, 0, 0)
									})
									txtCol := p.TextMuted
									if isLastRunning {
										txtCol = p.Text
									}
									ui.Text(c, lbl).FontSize(12).TextColor(txtCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								})
							}
						})
					})
				}

				// 4. Multi-target states (Codex collab)
				if len(info.Targets) > 0 {
					s.subagentTargetsSection(c, p, t, "panel-"+item.Entry.ID, info.Targets)
				}

				// 5. Final Output / Error Markdown
				if info.Output != "" {
					outHdr := s.tr("Subagent result")
					if info.IsError {
						outHdr = s.tr("Error details")
					}
					s.subagentMarkdownSection(c, p, t, "panel-out-"+item.Entry.ID, outHdr, info.Output, info.IsError)
				}
			})
		})

		// ── Footer Bar: 在主会话中定位 | 复制结果 ──
		ui.Row(c).FillWidth().Height(42).Padding(0, 12).Gap(8).AlignItems(ui.Center).Shrink(0).
			BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Background(p.Surface.Alpha(0.75)).Children(func() {
			locLbl := s.tr("Locate in main session")
			if zh {
				locLbl = "在主会话中定位"
			}
			locBtn := ui.ButtonBase(c.Key("sub-panel-locate")).Label(locLbl).
				Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
				Background(p.SurfaceRaised).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(p.Transition)
			if locBtn.Hovered() {
				locBtn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
			}
			locBtn.Children(func() {
				ui.Icon(c, lucide.LocateFixed()).Size(12, 12).FontSize(12).TextColor(p.TextMuted).Shrink(0)
				ui.Text(c, locLbl).FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
			}).OnClick(func() {
				s.locateSubagentInTimeline(t, v, item.Entry.ID)
			})

			ui.Spacer(c)

			copyPayload := info.Output
			if copyPayload == "" {
				copyPayload = info.Prompt
			}
			if copyPayload != "" {
				copyLbl := s.tr("Copy result")
				if zh {
					copyLbl = "复制结果"
				}
				ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Text(c, copyLbl).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
					action.CopyButton(c.Key("sub-panel-copy-"+item.Entry.ID), copyPayload, action.CopyButtonProps{Size: ltheme.Small})
				})
			}
		})
	})
}
