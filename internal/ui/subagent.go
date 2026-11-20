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
	IsRunning     bool
	IsInterrupted bool
	IsError       bool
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
		IsRunning:     running,
		IsInterrupted: interrupted,
		IsError:       isErr,
		Output:        output,
		AgentID:       outAgentID,
	}

	if obj != nil {
		info.ProviderHint = jsonStringField(obj, "provider")
		if info.AgentID == "" {
			info.AgentID = jsonStringField(obj, "conversationId", "conversation_id", "taskId", "task_id", "recipient", "Recipient", "to", "agentId", "agent_id")
		}
		info.Model = jsonStringField(obj, "model", "Model")
		if info.Model == "" {
			if tgt, ok := obj["target"].(map[string]any); ok {
				info.Model = jsonStringField(tgt, "model")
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
	case "collab:spawnagent", "spawn_agent", "spawnagent":
		info.Action = subActionSpawn
		info.ProviderHint = "codex"
		info.Prompt = jsonStringField(obj, "prompt", "message", "task")
		info.AgentType = jsonStringField(obj, "agent_type", "agentType", "role")
		info.Role = jsonStringField(obj, "nickname", "title", "description", "role")
		if info.Role == "" && info.Prompt != "" {
			info.Role = cleanSubagentPreview(info.Prompt, 54)
		}
		if info.Role == "" {
			if zh {
				info.Role = "启动子代理"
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
				info.Role = "获取子代理结果"
			} else {
				info.Role = "Check subagent result"
			}
		} else if n > 1 {
			if zh {
				if running {
					info.Role = fmt.Sprintf("等待 %d 个子代理完成", n)
				} else {
					info.Role = fmt.Sprintf("已汇总 %d 个子代理结果", n)
				}
			} else if running {
				info.Role = fmt.Sprintf("Waiting for %d subagents", n)
			} else {
				info.Role = fmt.Sprintf("Collected %d subagent results", n)
			}
		} else {
			if zh {
				if running {
					info.Role = "等待子代理完成"
				} else {
					info.Role = "子代理执行汇总"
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
				info.Role = "向子代理 " + recipient + " 发送消息"
			} else {
				info.Role = "Message to " + recipient
			}
		default:
			if zh {
				info.Role = "向子代理发送消息"
			} else {
				info.Role = "Message subagent"
			}
		}

	case "collab:closeagent", "close_agent", "closeagent":
		info.Action = subActionManage
		info.ProviderHint = "codex"
		if zh {
			info.Role = "关闭子代理"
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
			info.Role = "恢复子代理"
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
			info.Role = "终止子代理任务"
		} else {
			info.Role = "Stop subagent"
		}
		if info.AgentID != "" {
			info.Role += " #" + shortAgentRef(info.AgentID)
		}

	case "collab:listagents", "list_agents", "listagents":
		info.Action = subActionManage
		if zh {
			info.Role = "列出运行中的子代理"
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
				info.Role = "定义子代理 · " + name
			} else {
				info.Role = "Define subagent · " + name
			}
		} else if zh {
			info.Role = "定义子代理"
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
				info.Role = "终止子代理"
			} else {
				info.Role = "Terminate subagents"
			}
		default:
			if zh {
				info.Role = "查看子代理状态"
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
		switch base {
		case "invoke_subagent":
			info.ProviderHint = "agy"
		case "agent", "task":
			info.ProviderHint = "claude"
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
				info.Role = "子代理任务"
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

// subagentGroup renders a standalone subagent card (for a single call) or a cohesive
// multi-subagent cluster (when several subagents run in parallel or sequence).
func (s *desktop) subagentGroup(c *ui.Context, p palette, t domain.Thread, v *sessionView, items []domain.Entry) {
	if len(items) == 0 {
		return
	}
	infos := make([]subagentInfo, len(items))
	spawnCount, runningCount, doneCount, errCount := 0, 0, 0, 0
	for i, it := range items {
		info := s.parseSubagentEntry(it)
		infos[i] = info
		if info.Action == subActionSpawn {
			spawnCount++
		}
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
	hdrTitle := fmt.Sprintf("Subagent activity · %d", len(items))
	if spawnCount >= 2 {
		if zh {
			hdrTitle = fmt.Sprintf("并行子代理 · %d", len(items))
		} else {
			hdrTitle = fmt.Sprintf("Parallel subagents · %d", len(items))
		}
	} else if zh {
		hdrTitle = fmt.Sprintf("子代理协作 · %d", len(items))
	}

	ui.Column(c.Key("sub-group-"+items[0].ID)).FillWidth().MaxWidth(760).Gap(6).Children(func() {
		ui.Row(c).FillWidth().Padding(0, 2).Gap(6).AlignItems(ui.Center).Children(func() {
			iconCol := p.IconMuted
			if runningCount > 0 {
				iconCol = p.Accent
			}
			ui.Icon(c, lucide.GitFork()).FontSize(12.5).TextColor(iconCol).Shrink(0)
			ui.Text(c, hdrTitle).FontSize(12).FontWeight(560).TextColor(p.TextMuted).SingleLine()

			if runningCount > 0 {
				lbl := fmt.Sprintf("%d %s", runningCount, s.tr("running"))
				ui.Text(c, "· "+lbl).FontSize(11.5).FontWeight(520).TextColor(p.Accent).SingleLine()
			}
			if doneCount > 0 && runningCount > 0 {
				lbl := fmt.Sprintf("%d %s", doneCount, s.tr("completed"))
				ui.Text(c, "· "+lbl).FontSize(11.5).TextColor(p.Success.Alpha(0.9)).SingleLine()
			}
			if errCount > 0 {
				lbl := fmt.Sprintf("%d %s", errCount, s.tr("failed"))
				ui.Text(c, "· "+lbl).FontSize(11.5).TextColor(p.Danger.Alpha(0.9)).SingleLine()
			}
		})

		ui.Column(c).FillWidth().Gap(6).Children(func() {
			for i, it := range items {
				s.subagentCard(c, p, t, v, it, infos[i])
			}
		})
	})
}

func (s *desktop) subagentCard(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry, info subagentInfo) {
	zh := s.isZH()
	hasDetails := info.Prompt != "" || info.Output != "" || len(info.Targets) > 0 || len(info.ChildSteps) > 0 || info.AgentID != ""

	cardBg := p.SurfaceRaised
	borderCol := p.Border
	if p.Dark {
		cardBg = p.Surface
		borderCol = p.BorderSubtle
	}
	if info.IsRunning {
		borderCol = p.Accent.Alpha(0.32)
	} else if info.IsError {
		borderCol = p.Danger.Alpha(0.30)
	} else if info.IsInterrupted {
		borderCol = p.Warning.Alpha(0.28)
	}

	// Build a crisp 1-line collapsed preview so the user can scan what each subagent did.
	preview := ""
	previewAccent := false
	if info.IsRunning && len(info.ChildSteps) > 0 {
		last := info.ChildSteps[len(info.ChildSteps)-1]
		stepLbl, _ := s.formatChildStepLabel(last)
		if info.ChildCount > 1 {
			if zh {
				preview = fmt.Sprintf("%s · 已执行 %d 步", stepLbl, info.ChildCount)
			} else {
				preview = fmt.Sprintf("%s · %d steps", stepLbl, info.ChildCount)
			}
		} else {
			preview = stepLbl
		}
		previewAccent = true
	} else if info.Action == subActionMessage && info.Prompt != "" {
		preview = cleanSubagentPreview(info.Prompt, 92)
	} else if len(info.Targets) > 0 {
		for _, tg := range info.Targets {
			if tg.Message != "" {
				preview = cleanSubagentPreview(tg.Message, 92)
				break
			}
		}
		if preview == "" && info.Prompt != "" {
			preview = cleanSubagentPreview(info.Prompt, 92)
		}
	} else if info.Output != "" {
		preview = cleanSubagentPreview(info.Output, 92)
	} else if info.Prompt != "" {
		preview = cleanSubagentPreview(info.Prompt, 92)
	}

	// Determine status pill label and colors.
	var statusText string
	var statusBg, statusFg ui.Color
	var statusIcon *ui.SVG
	switch {
	case info.IsRunning:
		statusBg = p.AccentSurface
		statusFg = p.Accent
		if info.ChildCount > 0 {
			if zh {
				statusText = fmt.Sprintf("运行中 · %d 步", info.ChildCount)
			} else {
				statusText = fmt.Sprintf("Running · %d", info.ChildCount)
			}
		} else {
			statusText = s.tr("Running")
		}
	case info.IsError:
		statusBg = p.DangerSurface
		statusFg = p.Danger
		statusIcon = lucide.CircleAlert()
		statusText = s.tr("Failed")
	case info.IsInterrupted:
		statusBg = p.WarningSurface
		statusFg = p.Warning
		statusIcon = lucide.CircleStop()
		statusText = s.tr("Stopped")
	default:
		statusBg = p.SuccessSurface
		statusFg = p.Success
		statusIcon = lucide.Check()
		if len(info.Targets) > 1 {
			doneTargets := 0
			failedTargets := 0
			for _, tg := range info.Targets {
				switch strings.ToLower(strings.TrimSpace(tg.Status)) {
				case "completed":
					doneTargets++
				case "errored", "failed":
					failedTargets++
				}
			}
			if failedTargets > 0 && doneTargets < len(info.Targets) {
				statusBg = p.WarningSurface
				statusFg = p.Warning
				statusIcon = lucide.CircleAlert()
			}
			if zh {
				statusText = fmt.Sprintf("%d/%d 已完成", doneTargets, len(info.Targets))
			} else {
				statusText = fmt.Sprintf("%d/%d done", doneTargets, len(info.Targets))
			}
		} else {
			statusText = s.tr("Done")
		}
	}

	// Icon tile visual tokens by action and state.
	var tileBg, tileBorder, tileFg ui.Color
	var tileIcon *ui.SVG
	switch {
	case info.IsRunning:
		tileBg, tileBorder, tileFg = p.AccentSurface, p.Accent.Alpha(0.24), p.Accent
	case info.IsError:
		tileBg, tileBorder, tileFg, tileIcon = p.DangerSurface, p.Danger.Alpha(0.24), p.Danger, lucide.CircleAlert()
	case info.IsInterrupted:
		tileBg, tileBorder, tileFg, tileIcon = p.WarningSurface, p.Warning.Alpha(0.24), p.Warning, lucide.CircleStop()
	default:
		switch info.Action {
		case subActionMessage:
			tileBg, tileBorder, tileFg, tileIcon = p.InfoSurface, p.Info.Alpha(0.22), p.Info, lucide.MessageSquare()
		case subActionWait:
			tileBg, tileBorder, tileFg, tileIcon = p.SurfaceHover, p.BorderSubtle, p.TextMuted, lucide.Clock()
		case subActionManage:
			tileBg, tileBorder, tileFg, tileIcon = p.SurfaceHover, p.BorderSubtle, p.TextMuted, lucide.GitFork()
		default:
			tileBg, tileBorder, tileFg, tileIcon = p.AccentSurface.Alpha(0.85), p.Accent.Alpha(0.20), p.Accent, lucide.Bot()
		}
	}

	acc := ui.AccordionBase(c.Key("sub-acc-" + e.ID))
	openPtr := syncDisclosureState(acc.Root, v.expanded, "sub:"+e.ID)
	expanded := *openPtr

	card := acc.Root.FillWidth().MaxWidth(760).Radius(10).Background(cardBg).Border(1, borderCol).Clip()
	if !p.Dark {
		card.Shadow(0, 1, 3, 0, ui.RGBA(15, 23, 42, 0.04))
	}
	card.Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()

		tr := sec.Trigger.FillWidth().Padding(9, 12).Gap(10).AlignItems(ui.Center).
			Transition(uiButtonTransition)
		if hasDetails {
			tr.Cursor(ui.CursorPointer)
			if tr.Hovered() {
				tr.Background(p.SurfaceHover.Alpha(0.60))
			}
		} else {
			tr.Disabled(true)
		}

		tr.Children(func() {
			// Left icon tile
			ui.Box(c).Size(26, 26).Radius(7).Center().Shrink(0).
				Background(tileBg).Border(1, tileBorder).Children(func() {
				if info.IsRunning {
					spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(13.5).TextColor(tileFg)
					spin.Rotate(spin.Loop("sub-spin", 1100*time.Millisecond, ui.Linear) * 360)
				} else {
					ui.Icon(c, tileIcon).FontSize(13.5).TextColor(tileFg)
				}
			})

			// Middle: headline + compact chips + optional collapsed 1-line preview
			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Text(c, info.Role).FontSize(13).FontWeight(580).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)

					if info.AgentType != "" {
						ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.AccentSurface.Alpha(0.75)).Children(func() {
							ui.Text(c, info.AgentType).FontSize(10.5).FontWeight(540).TextColor(p.Accent).SingleLine()
						})
					}

					if modelLabel := formatSubagentModelChip(info.Model); modelLabel != "" {
						modelProv := inferModelProvider(info.Model, info.ProviderHint)
						ui.Row(c).Height(18).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.SurfaceHover).Border(1, p.BorderSubtle).Children(func() {
							if modelProv != "" {
								runtimeLogo(c, modelProv, 11)
							}
							ui.Text(c, modelLabel).FontSize(10.5).FontWeight(500).TextColor(p.TextMuted).SingleLine()
						})
					}

					if info.Workspace != "" {
						ui.Row(c).Height(18).Padding(0, 6).Gap(3).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.SurfaceHover).Children(func() {
							ui.Icon(c, lucide.GitBranch()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, info.Workspace).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
						})
					}

					if info.Background {
						bgLbl := "Async"
						if zh {
							bgLbl = "后台"
						}
						ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.InfoSurface).Children(func() {
							ui.Text(c, bgLbl).FontSize(10.5).FontWeight(520).TextColor(p.Info).SingleLine()
						})
					}
				})

				if preview != "" && !expanded {
					if previewAccent && info.IsRunning {
						display.Text(c, preview, display.TextProps{
							FontSize: 11.5,
							Type:     display.TextSecondary,
							Rows:     1,
							Shiny:    true,
						}).Ellipsis("…").MinWidth(0)
					} else {
						prevCol := p.TextMuted
						if previewAccent {
							prevCol = p.Accent.Mix(p.TextMuted, 0.35)
						}
						ui.Text(c, preview).FontSize(11.5).TextColor(prevCol).SingleLine().Ellipsis("…").MinWidth(0)
					}
				}
			})

			// Right: compact status pill + disclosure chevron
			ui.Row(c).AlignItems(ui.Center).Gap(6).Shrink(0).Children(func() {
				ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(statusBg).Children(func() {
					if info.IsRunning {
						ui.Box(c).Size(6, 6).Radius(999).Background(statusFg).Shrink(0)
					} else if statusIcon != nil {
						ui.Icon(c, statusIcon).FontSize(10.5).TextColor(statusFg).Shrink(0)
					}
					ui.Text(c, statusText).FontSize(10.5).FontWeight(560).TextColor(statusFg).SingleLine()
				})
				if hasDetails {
					ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			})
		})

		if hasDetails {
			panel := sec.Panel(func() {
				ui.Column(c).FillWidth().Padding(10, 12, 12, 12).Gap(10).
					BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
					// 1. Multi-agent target statuses (Codex collab)
					if len(info.Targets) > 0 {
						s.subagentTargetsSection(c, p, t, e.ID, info.Targets)
					}

					// 2. Nested child tool steps (Claude parent_tool_use_id)
					if len(info.ChildSteps) > 0 {
						s.subagentChildStepsSection(c, p, e.ID, info.ChildSteps, info.ChildCount)
					}

					// 3. Task / Message instruction
					if info.Prompt != "" {
						promptHdr := s.tr("Task prompt")
						if info.Action == subActionMessage {
							promptHdr = s.tr("Message content")
						}
						s.subagentTextSection(c, p, "prompt-"+e.ID, promptHdr, info.Prompt, false)
					}

					// 4. Final output / error rendered with rich Markdown + colored file icons
					if info.Output != "" {
						outHdr := s.tr("Subagent result")
						if info.IsError {
							outHdr = s.tr("Error details")
						}
						s.subagentMarkdownSection(c, p, t, "out-"+e.ID, outHdr, info.Output, info.IsError)
					}

					// 5. Quiet metadata footer
					if info.AgentID != "" || info.Effort != "" {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Padding(2, 0, 0, 0).Children(func() {
							if info.AgentID != "" {
								ui.Text(c, "ID · "+shortAgentRef(info.AgentID)).Font("monospace").FontSize(10.5).
									TextColor(p.TextSubtle).SingleLine().Selectable()
							}
							if info.Effort != "" {
								ui.Text(c, s.tr("Thinking level")+" · "+info.Effort).FontSize(10.5).
									TextColor(p.TextSubtle).SingleLine()
							}
							ui.Spacer(c)
							if info.RawTool != "" {
								ui.Text(c, info.RawTool).Font("monospace").FontSize(10).TextColor(p.TextSubtle.Alpha(0.8)).SingleLine()
							}
						})
					}
				})
			})
			if panel != (ui.Element{}) {
				panel.Opacity(prog)
			}
		}
	})
}

func (s *desktop) subagentTargetsSection(c *ui.Context, p palette, t domain.Thread, entryID string, targets []subagentTargetState) {
	hdr := s.tr("Subagent states")
	ui.Column(c).FillWidth().Gap(5).Children(func() {
		ui.Text(c, fmt.Sprintf("%s · %d", hdr, len(targets))).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
		ui.Column(c).FillWidth().Gap(5).Children(func() {
			for i, tg := range targets {
				stLbl, stTone := s.subagentTargetStatusLabel(tg.Status)
				dotCol := p.TextSubtle
				badgeBg := p.SurfaceHover
				badgeFg := p.TextMuted
				switch stTone {
				case "running":
					dotCol, badgeBg, badgeFg = p.Accent, p.AccentSurface, p.Accent
				case "completed":
					dotCol, badgeBg, badgeFg = p.Success, p.SuccessSurface, p.Success
				case "failed":
					dotCol, badgeBg, badgeFg = p.Danger, p.DangerSurface, p.Danger
				case "interrupted":
					dotCol, badgeBg, badgeFg = p.Warning, p.WarningSurface, p.Warning
				}
				ui.Column(c.Key(fmt.Sprintf("sub-tg-%s-%d", entryID, i))).FillWidth().Padding(7, 10).Gap(5).
					Radius(8).Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Box(c).Size(6, 6).Radius(999).Background(dotCol).Shrink(0)
						ui.Text(c, "#"+shortAgentRef(tg.ID)).Font("monospace").FontSize(11).FontWeight(560).
							TextColor(p.Text).SingleLine().Selectable()
						ui.Spacer(c)
						ui.Row(c).Height(18).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).
							Background(badgeBg).Children(func() {
							ui.Text(c, stLbl).FontSize(10).FontWeight(560).TextColor(badgeFg).SingleLine()
						})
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

func (s *desktop) subagentChildStepsSection(c *ui.Context, p palette, entryID string, steps []subagentChildStep, totalCount int) {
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
				for _, st := range steps {
					lbl, ic := s.formatChildStepLabel(st)
					toolLower := strings.ToLower(strings.TrimSpace(st.Tool))
					isFileStep := st.Target != "" && (toolLower == "read" || toolLower == "read_file" || toolLower == "view_file" ||
						toolLower == "edit" || toolLower == "write" || toolLower == "multiedit" || toolLower == "edit_file" || toolLower == "write_file")
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).MinHeight(20).Children(func() {
						if isFileStep {
							fileIconView(c, st.Target, 12.5)
						} else {
							ui.Icon(c, ic).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
						}
						ui.Text(c, lbl).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
					})
				}
			})
		})
	})
}

func (s *desktop) subagentTextSection(c *ui.Context, p palette, key, label, text string, isErr bool) {
	bg := p.CodeBg
	bd := p.CodeBorder
	if isErr {
		bg = p.DangerSurface.Alpha(0.32)
		bd = p.Danger.Alpha(0.24)
	}
	ui.Column(c).FillWidth().Gap(3).Children(func() {
		ui.Row(c).FillWidth().Height(22).AlignItems(ui.Center).Children(func() {
			ui.Text(c, label).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			action.CopyButton(c.Key("copy-"+key), text, action.CopyButtonProps{Size: ltheme.Small})
		})
		ui.Box(c).FillWidth().Radius(8).Background(bg).Border(1, bd).Clip().Children(func() {
			ui.Scroll(c.Key("scroll-" + key)).MaxHeight(156).FillWidth().Padding(8, 10).Children(func() {
				ui.Text(c, text).FontSize(12).LineHeight(1.52).TextColor(p.Text).Selectable()
			})
		})
	})
}

func (s *desktop) subagentMarkdownSection(c *ui.Context, p palette, t domain.Thread, key, label, md string, isErr bool) {
	bg := p.CodeBg
	bd := p.CodeBorder
	if isErr {
		bg = p.DangerSurface.Alpha(0.32)
		bd = p.Danger.Alpha(0.24)
	}
	ui.Column(c).FillWidth().Gap(3).Children(func() {
		ui.Row(c).FillWidth().Height(22).AlignItems(ui.Center).Children(func() {
			ui.Text(c, label).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			action.CopyButton(c.Key("copy-"+key), md, action.CopyButtonProps{Size: ltheme.Small})
		})
		ui.Box(c).FillWidth().Radius(8).Background(bg).Border(1, bd).Clip().Children(func() {
			ui.Scroll(c.Key("scroll-" + key)).MaxHeight(280).FillWidth().Padding(8, 12).Children(func() {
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

// taskTimelineCard renders Akivili's native delegated task / handoff timeline cards
// in the same calm modern visual language as subagent cards.
func (s *desktop) taskTimelineCard(c *ui.Context, p palette, t domain.Thread, e domain.Entry) {
	cardBg := p.SurfaceRaised
	borderCol := p.Border
	if p.Dark {
		cardBg = p.Surface
		borderCol = p.BorderSubtle
	}

	stLower := strings.ToLower(strings.TrimSpace(e.Status))
	tileBg, tileBorder, tileFg := p.AccentSurface, p.Accent.Alpha(0.24), p.Accent
	badgeBg, badgeFg := p.InfoSurface, p.Info
	statusLabel := s.tr(e.Status)
	switch stLower {
	case "task_request", "implementing", "verifying", "reviewing":
		badgeBg, badgeFg = p.AccentSurface, p.Accent
		if stLower == "task_request" {
			statusLabel = s.tr("Delegated")
		}
	case "task_ready", "ready_for_acceptance":
		tileBg, tileBorder, tileFg = p.SuccessSurface, p.Success.Alpha(0.24), p.Success
		badgeBg, badgeFg = p.SuccessSurface, p.Success
		statusLabel = s.tr("Ready for acceptance")
	case "task_accepted", "accepted", "completed":
		tileBg, tileBorder, tileFg = p.SuccessSurface, p.Success.Alpha(0.24), p.Success
		badgeBg, badgeFg = p.SuccessSurface, p.Success
		statusLabel = s.tr("Accepted")
	case "task_blocked", "blocked", "needs_reconcile":
		tileBg, tileBorder, tileFg = p.WarningSurface, p.Warning.Alpha(0.24), p.Warning
		badgeBg, badgeFg = p.WarningSurface, p.Warning
		statusLabel = s.tr("Blocked")
	case "task_note":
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

	card := ui.Column(c.Key("task-card-"+e.ID)).FillWidth().MaxWidth(760).Radius(10).
		Background(cardBg).Border(1, borderCol).Padding(10, 12).Gap(8)
	if !p.Dark {
		card.Shadow(0, 1, 3, 0, ui.RGBA(15, 23, 42, 0.04))
	}
	card.Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Children(func() {
			ui.Box(c).Size(26, 26).Radius(7).Center().Shrink(0).
				Background(tileBg).Border(1, tileBorder).Children(func() {
				ui.Icon(c, lucide.GitPullRequest()).FontSize(13.5).TextColor(tileFg)
			})
			ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Text(c, e.Title).FontSize(13).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
					if hasWorker && workerThread.Runtime != "" {
						ui.Row(c).Height(18).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.SurfaceHover).Border(1, p.BorderSubtle).Children(func() {
							runtimeLogo(c, workerThread.Runtime, 11)
							ui.Text(c, runtimeName(workerThread.Runtime)).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
						})
					}
				})
			})
			if statusLabel != "" {
				ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(badgeBg).Children(func() {
					ui.Text(c, statusLabel).FontSize(10.5).FontWeight(560).TextColor(badgeFg).SingleLine()
				})
			}
			if hasWorker {
				openBtn := ui.ButtonBase(c.Key("task-open-worker-"+e.ID)).Label(s.tr("Open worker")).
					Height(24).Padding(0, 8).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
					Background(p.SurfaceHover).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
				if openBtn.Hovered() {
					openBtn.Background(p.SurfacePressed)
				}
				openBtn.Children(func() {
					ui.Text(c, s.tr("Open worker")).FontSize(11).FontWeight(520).TextColor(p.Text).SingleLine()
					ui.Icon(c, lucide.ChevronRight()).FontSize(11).TextColor(p.TextMuted).Shrink(0)
				}).OnClick(func() { s.selectThread(workerThread) })
			}
		})

		if strings.TrimSpace(e.Text) != "" {
			ui.Box(c).FillWidth().Padding(8, 10).Radius(8).Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
				s.chatMarkdown(c, t, "task-md-"+e.ID, e.Text, lmarkdown.MarkdownProps{
					Variant:    lmarkdown.Chat,
					FontSize:   12.5,
					LineHeight: 1.5,
				})
			})
		}
	})
}

