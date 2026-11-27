package ui

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"vortex/internal/domain"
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

func cleanSubagentPath(raw string) string {
	p := strings.TrimSpace(raw)
	if p == "" {
		return ""
	}
	p = strings.TrimPrefix(p, "/root/")
	p = strings.Trim(p, "/")
	return strings.TrimSpace(p)
}

func subagentShortPath(info subagentInfo) string {
	display := subagentDisplayName(info)
	if p := cleanSubagentPath(info.AgentPath); p != "" {
		if !strings.EqualFold(p, display) {
			return p
		}
	}
	if r := strings.TrimSpace(info.Role); r != "" && !strings.EqualFold(r, display) {
		return r
	}
	if at := strings.TrimSpace(info.AgentType); at != "" && !strings.EqualFold(at, display) {
		return at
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
		// Match common MCP delegation suffixes such as mcp_<server>_delegate_task.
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

// stripMarkdownLinks turns Markdown links/images (`[label](url)` or `![alt](url)`,
// including truncated unclosed URL tails like `[file.go](/tmp/foo...`) into plain
// readable labels so raw filesystem paths never leak into compact previews.
func stripMarkdownLinks(s string) string {
	if !strings.ContainsRune(s, '[') {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); {
		start := i
		if s[i] == '!' && i+1 < len(s) && s[i+1] == '[' {
			i++
		}
		if s[i] != '[' {
			b.WriteByte(s[i])
			i++
			continue
		}
		closeBracket := strings.IndexByte(s[i+1:], ']')
		if closeBracket < 0 {
			b.WriteString(s[start:])
			break
		}
		labelStart := i + 1
		labelEnd := labelStart + closeBracket
		if labelEnd+1 < len(s) && s[labelEnd+1] == '(' {
			label := strings.TrimSpace(s[labelStart:labelEnd])
			// Scan matching ')' accounting for nested parens; if truncated before ')',
			// drop the unfinished URL tail rather than leaking a raw file path.
			depth := 1
			j := labelEnd + 2
			for j < len(s) && depth > 0 {
				switch s[j] {
				case '(':
					depth++
				case ')':
					depth--
				}
				j++
			}
			b.WriteString(label)
			i = j
			continue
		}
		b.WriteByte(s[start])
		i = start + 1
	}
	return b.String()
}

func cleanSubagentPreview(raw string, maxRunes int) string {
	for _, line := range strings.Split(raw, "\n") {
		s := strings.TrimSpace(line)
		if s == "" || strings.HasPrefix(s, "```") || strings.HasPrefix(s, "---") {
			continue
		}
		s = strings.TrimLeft(s, "#>-*• ")
		s = strings.TrimSpace(s)
		s = normalizeMarkdownDirectives(s)
		s = stripMarkdownLinks(s)
		s = strings.ReplaceAll(s, "**", "")
		s = strings.ReplaceAll(s, "__", "")
		s = strings.ReplaceAll(s, "`", "")
		s = strings.Join(strings.Fields(s), " ")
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

// subagentGroup renders subagent activity inside an expanded turn work trace using
// one unified, ultra-compact visual grammar:
//   - 1 subagent: a single calm 30px trace row aligned with tool steps.
//   - ≥2 subagents: a quiet Nebula glass compact list container (1 line per subagent).
//
// Clicking any row opens that subagent directly in the dedicated right-side
// subagentPanel so main conversation prose (正文) always stays primary and uncluttered.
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

	now := c.Now()
	if runningCount > 0 {
		c.After(250 * time.Millisecond)
	}

	// Single subagent: render one calm single-line row directly in the trace stream.
	if len(items) == 1 {
		ui.Box(c.Key("sub-single-" + items[0].ID)).FillWidth().MaxWidth(760).Children(func() {
			s.subagentCompactRow(c, p, t, items[0], infos[0], now, false)
		})
		return
	}

	zh := s.isZH()
	moreKey := "sub-more-" + items[0].ID
	hasOverflow := len(items) > 5
	overflowExpanded := hasOverflow && v.expanded[moreKey]
	baseCount := len(items)
	if hasOverflow {
		baseCount = 4
	}
	reduceMotion := s.reduceMotion(c)

	groupBg := p.Surface.Alpha(0.50)
	groupBorder := p.BorderSubtle
	if !p.Dark {
		groupBg = p.PanelOpaque.Alpha(0.58)
	}
	if runningCount > 0 {
		groupBorder = p.RunAccent.Alpha(0.26)
	}

	// Pick default focus target for the group header's "侧栏查看" button:
	// prioritize running -> failed -> first item.
	focusID := items[0].ID
	for i := range items {
		if infos[i].IsRunning {
			focusID = items[i].ID
			break
		}
	}
	if focusID == items[0].ID {
		for i := range items {
			if infos[i].IsError {
				focusID = items[i].ID
				break
			}
		}
	}

	groupEl := ui.Column(c.Key("sub-group-"+items[0].ID)).FillWidth().MaxWidth(760).
		Padding(5, 6, 5, 6).Gap(2).Radius(10).
		Background(groupBg).Border(1, groupBorder)
	overProg := float32(0)
	if hasOverflow {
		overProg = s.animatedDisclosureProgress(groupEl, moreKey+"-fold", overflowExpanded, reduceMotion)
	}
	groupEl.Children(func() {
		// Compact single-line group header
		ui.Row(c).FillWidth().Height(26).Padding(0, 4, 1, 5).Gap(6).AlignItems(ui.Center).Children(func() {
			icCol := p.IconMuted
			if runningCount > 0 {
				icCol = p.RunAccent
			} else if errCount > 0 {
				icCol = p.FailAccent
			}
			ui.Icon(c, lucide.Bot()).Size(12.5, 12.5).FontSize(12.5).TextColor(icCol).Shrink(0)
			hdrTitle := fmt.Sprintf("%d %s", len(items), s.tr("subagents"))
			if zh {
				hdrTitle = fmt.Sprintf("%d 个子智能体", len(items))
			}
			ui.Text(c, hdrTitle).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()

			if runningCount > 0 {
				ui.Text(c, fmt.Sprintf("· %d %s", runningCount, s.tr("running"))).FontSize(11).FontWeight(560).TextColor(p.RunAccent).SingleLine()
			}
			if doneCount > 0 {
				ui.Text(c, fmt.Sprintf("· %d %s", doneCount, s.tr("completed"))).FontSize(11).TextColor(p.OkText).SingleLine()
			}
			if errCount > 0 {
				ui.Text(c, fmt.Sprintf("· %d %s", errCount, s.tr("failed"))).FontSize(11).TextColor(p.FailAccent).SingleLine()
			}
			ui.Spacer(c)

			panelLbl := s.tr("Open side panel")
			if zh {
				panelLbl = "侧栏查看"
			}
			panelBtn := ui.ButtonBase(c.Key("sub-open-panel-"+items[0].ID)).Label(s.tr("Toggle subagents panel")).
				Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if s.subagentPanelOpen {
				panelBtn.Background(subagentPanelAccent(p).Alpha(0.11))
			} else if panelBtn.Hovered() {
				panelBtn.Background(p.SurfaceHover)
			}
			panelBtn.Children(func() {
				btnFg := p.TextMuted
				if s.subagentPanelOpen {
					btnFg = subagentPanelAccent(p)
				}
				ui.Text(c, panelLbl).FontSize(11).FontWeight(540).TextColor(btnFg).SingleLine()
				ui.Icon(c, lucide.PanelRightOpen()).Size(11, 11).FontSize(11).TextColor(btnFg).Shrink(0)
			}).OnClick(func() {
				if s.subagentPanelOpen {
					s.subagentPanelOpen = false
					return
				}
				s.selectedSubagentID = focusID
				s.subagentPanelOpen = true
			})
		})

		// Compact 1-line subagent rows
		for i := 0; i < baseCount; i++ {
			s.subagentCompactRow(c, p, t, items[i], infos[i], now, true)
		}

		// Overflow toggle when >5 subagents (smooth height/opacity disclosure + rotating chevron)
		if hasOverflow {
			s.animatedDisclosureBody(c, groupEl, moreKey+"-body", overflowExpanded, overProg, func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for i := baseCount; i < len(items); i++ {
						s.subagentCompactRow(c, p, t, items[i], infos[i], now, true)
					}
				})
			})
			rem := len(items) - baseCount
			toggleLbl := fmt.Sprintf(s.tr("Show %d more subagents"), rem)
			if overflowExpanded {
				toggleLbl = s.tr("Collapse subagents")
			}
			moreBtn := ui.ButtonBase(c.Key(moreKey)).Label(toggleLbl).
				Height(26).Padding(0, 7).Gap(5).Radius(6).AlignSelf(ui.Start).
				AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
				Transition(p.Transition)
			if moreBtn.Hovered() {
				moreBtn.Background(p.SurfaceHover)
			}
			moreBtn.Children(func() {
				ui.Icon(c, lucide.ChevronDown()).Size(12, 12).FontSize(12).TextColor(p.TextMuted).Shrink(0).Rotate(180 * overProg)
				ui.Text(c, toggleLbl).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
			}).OnClick(func() {
				v.toggleTimelineDetails(moreKey)
			})
		}
	})
}

func (s *desktop) subagentCompactSnippet(info subagentInfo) string {
	switch {
	case info.IsRunning && len(info.ChildSteps) > 0:
		lbl, _ := s.formatChildStepLabel(info.ChildSteps[len(info.ChildSteps)-1])
		return lbl
	case info.IsError && info.Output != "":
		return cleanSubagentPreview(info.Output, 96)
	case info.Output != "":
		return cleanSubagentPreview(info.Output, 96)
	case len(info.Targets) > 0:
		for _, tg := range info.Targets {
			if tg.Message != "" {
				return cleanSubagentPreview(tg.Message, 96)
			}
		}
	case info.Prompt != "":
		return cleanSubagentPreview(info.Prompt, 96)
	}
	if info.IsError {
		return s.tr("Subagent did not finish")
	}
	return ""
}

func (s *desktop) subagentRowTooltip(t domain.Thread, execAgent string, info subagentInfo) string {
	parentAgent := canonicalOrbAgentID(t.Runtime)
	parts := []string{
		fmt.Sprintf(s.tr("Delegated by %s → executed by %s"), orbAgentDisplayName(parentAgent), orbAgentDisplayName(execAgent)),
	}
	if mp := formatSubagentModelChip(info.Model); mp != "" {
		if info.Effort != "" {
			mp += " · " + info.Effort
		}
		parts = append(parts, mp)
	} else if info.Effort != "" {
		parts = append(parts, info.Effort)
	}
	if info.Workspace != "" {
		parts = append(parts, info.Workspace)
	}
	return strings.Join(parts, " · ")
}

// subagentCompactRow renders a single calm 30px subagent row. Clicking opens or focuses
// the subagent directly in the dedicated right-side subagentPanel.
func (s *desktop) subagentCompactRow(c *ui.Context, p palette, t domain.Thread, item domain.Entry, info subagentInfo, now time.Time, inGroup bool) {
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	execAgent := inferSubagentExecutor(info, t.Runtime)
	viewing := s.subagentPanelOpen && s.selectedSubagentID == item.ID
	dur := entryDuration(item, now, info.IsRunning)
	panelAcc := subagentPanelAccent(p)
	displayName := subagentDisplayName(info)
	shortRole := subagentShortPath(info)
	snippet := s.subagentCompactSnippet(info)

	rowBtn := ui.ButtonBase(c.Key("sub-grow-"+item.ID)).Label(displayName).
		FillWidth().MinHeight(30).Padding(3, 8, 3, 7).Gap(7).Radius(7).
		AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
	if viewing {
		rowBtn.Background(panelAcc.Alpha(0.10)).Border(1, panelAcc.Alpha(0.28))
	} else if rowBtn.Hovered() {
		rowBtn.Background(p.SurfaceHover.Alpha(0.70))
	} else if !inGroup {
		if p.Dark {
			rowBtn.Background(p.Surface.Alpha(0.38)).Border(1, p.BorderSubtle)
		} else {
			rowBtn.Background(p.PanelOpaque.Alpha(0.50)).Border(1, p.BorderSubtle)
		}
	}

	rowBtn.Children(func() {
		v1SubagentAvatar(c, p, "sub-g-av-"+item.ID, execAgent, info, 19, reduceMotion)

		ui.Text(c, displayName).FontSize(12.5).FontWeight(590).TextColor(p.Text).
			SingleLine().Ellipsis("…").MaxWidth(210).Shrink(0)

		if shortRole != "" {
			ui.Text(c, truncateInline(shortRole, 22)).FontSize(11).TextColor(p.TextSubtle).
				SingleLine().Ellipsis("…").Shrink(0)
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

		ui.Row(c).AlignItems(ui.Center).Gap(6).Shrink(0).Children(func() {
			steps := max(info.ChildCount, len(info.ChildSteps))
			if steps > 0 {
				var stTxt string
				if zh {
					if info.IsRunning {
						stTxt = fmt.Sprintf("第 %d 步", steps)
					} else {
						stTxt = fmt.Sprintf("%d 步", steps)
					}
				} else {
					if info.IsRunning {
						stTxt = fmt.Sprintf("step %d", steps)
					} else {
						stTxt = fmt.Sprintf("%d steps", steps)
					}
				}
				stCol := p.TextSubtle
				if info.IsRunning {
					stCol = p.RunAccent
				}
				ui.Text(c, stTxt).FontSize(11).FontFeatures("tnum").TextColor(stCol).SingleLine()
			}

			switch {
			case info.IsRunning:
				liveText(c, "sub-run-lbl-"+item.ID, s.tr("Running"), true, reduceMotion).
					FontSize(11).FontWeight(580).TextColor(p.RunAccent).SingleLine().Shrink(0)
			case info.IsError:
				ui.Text(c, s.tr("Failed")).FontSize(11).FontWeight(580).TextColor(p.FailAccent).SingleLine()
			case info.IsInterrupted:
				ui.Text(c, s.tr("Stopped")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
			case dur < time.Second && steps == 0:
				ui.Text(c, s.tr("Done")).FontSize(11).FontWeight(540).TextColor(p.OkText).SingleLine()
			}

			if dur >= time.Second {
				dCol := p.TextSubtle
				if info.IsRunning {
					dCol = p.RunAccent
				}
				ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11).TextColor(dCol).SingleLine()
			}

			if viewing {
				viewingLbl := s.tr("Viewing")
				if zh {
					viewingLbl = "查看中"
				}
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Box(c).Size(6, 6).Radius(3).Background(panelAcc).Shrink(0)
					ui.Text(c, viewingLbl).FontSize(10.5).FontWeight(580).TextColor(panelAcc).SingleLine()
				})
			} else {
				ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			}
		})
	}).OnClick(func() {
		s.selectedSubagentID = item.ID
		s.subagentPanelOpen = true
	})

	overlay.Tooltip(c, rowBtn, s.subagentRowTooltip(t, execAgent, info), overlay.TooltipProps{})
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
						ui.Text(c, "#"+shortAgentRef(tg.ID)).Font(p.CodeFont).FontSize(11).FontWeight(560).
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

func countSubagentsInRows(rows []timelineRow) int {
	n := 0
	for _, r := range rows {
		if r.kind == timelineRowSubagentGroup {
			n += len(r.tools)
		} else if len(r.folded) > 0 {
			n += countSubagentsInRows(r.folded)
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

// taskTimelineCard renders Vortex's delegated task / handoff trace item as a flat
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
	if s.selectedSubagentID != "" {
		for _, e := range v.history {
			if e.ID == s.selectedSubagentID && isSubagentToolEntry(e) && e.RunID != "" {
				if items, sats := s.collectSubagentsForRun(v.history, e.RunID, t.Runtime); len(items) > 0 {
					return items, sats
				}
				break
			}
		}
	}
	if activeRun, ok := s.active(t.ID); ok {
		if items, sats := s.collectSubagentsForRun(v.history, activeRun.ID, t.Runtime); len(items) > 0 {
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
		// If folded inside a completed or interrupted turn header (or nested tool segment), expand it first!
		if (r.model.kind == timelineRowWorkHeader || r.model.kind == timelineRowInterruptedBar) && len(r.model.folded) > 0 {
			var findNested func(list []timelineRow) []string
			findNested = func(list []timelineRow) []string {
				for _, f := range list {
					for _, tool := range f.tools {
						if tool.ID == entryID {
							return []string{}
						}
					}
					if len(f.folded) > 0 {
						if keys := findNested(f.folded); keys != nil {
							return append([]string{f.key}, keys...)
						}
					}
				}
				return nil
			}
			if nestedKeys := findNested(r.model.folded); nestedKeys != nil {
				v.expanded[r.model.key] = true
				for _, k := range nestedKeys {
					v.expanded[k] = true
				}
				v.list.ScrollTo(offset+i, ui.Start)
				return
			}
		}
	}
}

// subagentPanel renders the dedicated Subagent Side Panel as a floating Nebula glass card
// (symmetrical with the floating left sidebar on desktop ≥1100px, or a rounded bottom drawer
// on narrow viewports). Follows the content-first hierarchy:
//  1. Minimal unified header (title + count + prev/next + locate + close)
//  2. Single-row horizontally scrollable subagent switcher (never wraps orphan chips)
//  3. Quiet identity bar (avatar, deduplicated name/role, dot-separated meta, single copy button)
//  4. Full-height, un-nested reading surface with final output prose FIRST, and execution trace
//     / delegated prompt collapsed cleanly below on demand.
func (s *desktop) subagentPanel(c *ui.Context, p palette, t domain.Thread, v *sessionView, compactDrawer bool) {
	items, _ := s.threadSubagents(t)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	now := c.Now()

	runningSubs, errSubs := 0, 0
	execCounts := make(map[string]int, 4)
	for _, it := range items {
		if it.Info.IsRunning {
			runningSubs++
		} else if it.Info.IsError {
			errSubs++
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

	// Resolve active selected subagent item and its index (default to first filtered item).
	activeIdx := -1
	for i := range filtered {
		if filtered[i].Entry.ID == s.selectedSubagentID {
			activeIdx = i
			break
		}
	}
	if activeIdx < 0 && len(filtered) > 0 {
		activeIdx = 0
		s.selectedSubagentID = filtered[0].Entry.ID
	}

	panelBg := p.Surface
	cardBorder := p.Border
	if p.Nebula {
		panelBg = p.Sidebar
		if p.Dark {
			cardBorder = ui.Hex("#FFFFFF").Alpha(0.11)
		} else {
			cardBorder = ui.Hex("#4C3896").Alpha(0.095)
		}
	}

	// Outer framing: symmetrical floating glass card on desktop, rounded bottom sheet on narrow screens.
	// Parent animated reveal slot controls exact width/height so internal layout never reflows mid-animation.
	var host ui.Element
	if compactDrawer {
		host = ui.Box(c.Key("subagent-panel-wrap-"+t.ID)).Fill().Padding(0, 8, 8, 8).Shrink(0)
	} else {
		host = ui.Box(c.Key("subagent-panel-wrap-"+t.ID)).Fill().Padding(4, 8, 8, 2).Shrink(0)
	}

	host.Children(func() {
		card := ui.Column(c.Key("subagent-panel-"+t.ID)).Fill().MinHeight(0).
			Radius(14).Clip().Background(panelBg).Border(1, cardBorder)
		if p.Nebula {
			if p.Dark {
				card.Shadow(0, 18, 48, 0, ui.Hex("#000000").Alpha(0.40))
			} else {
				card.Shadow(0, 12, 32, 0, ui.Hex("#6D28D9").Alpha(0.085))
			}
		}

		card.Children(func() {
			// ── 1. Minimal Unified Top Bar (no redundant "← 主会话" or orb toggle) ──
			ui.Row(c).FillWidth().Height(42).Padding(2, 10, 0, 14).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				icCol := p.IconMuted
				if runningSubs > 0 {
					icCol = p.RunAccent
				} else if errSubs > 0 {
					icCol = p.FailAccent
				}
				ui.Icon(c, lucide.Bot()).Size(14, 14).FontSize(14).TextColor(icCol).Shrink(0)
				ui.Text(c, s.tr("Subagents")).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine()

				if len(items) > 0 {
					ui.Box(c).Height(18).Padding(0, 6).Radius(999).Center().
						Background(p.SurfaceHover).Shrink(0).Children(func() {
						ui.Text(c, fmt.Sprintf("%d", len(items))).FontSize(10.5).FontWeight(600).
							FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
					})
				}
				if runningSubs > 0 {
					ui.Text(c, fmt.Sprintf("· %d %s", runningSubs, s.tr("running"))).
						FontSize(11).FontWeight(560).TextColor(p.RunAccent).SingleLine()
				} else if errSubs > 0 {
					ui.Text(c, fmt.Sprintf("· %d %s", errSubs, s.tr("failed"))).
						FontSize(11).FontWeight(560).TextColor(p.FailAccent).SingleLine()
				}

				ui.Spacer(c)

				iconBtn := func(key, label, tip string, ic *ui.SVG, onClick func()) {
					b := ui.ButtonBase(c.Key(key)).Label(label).
						Size(24, 24).Radius(6).Center().Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if b.Hovered() {
						b.Background(p.SurfaceHover)
					}
					b.Children(func() {
						fg := p.TextMuted
						if b.Hovered() {
							fg = p.Text
						}
						ui.Icon(c, ic).Size(13, 13).FontSize(13).TextColor(fg)
					}).OnClick(onClick)
					if tip != "" {
						overlay.Tooltip(c, b, tip, overlay.TooltipProps{})
					}
				}

				if len(filtered) > 1 {
					ui.Row(c).AlignItems(ui.Center).Gap(1).Shrink(0).Children(func() {
						prevTip := "上一个 (⌘[)"
						nextTip := "下一个 (⌘])"
						if !zh {
							prevTip = "Previous (⌘[)"
							nextTip = "Next (⌘])"
						}
						iconBtn("sub-panel-prev", prevTip, prevTip, lucide.ChevronLeft(), func() {
							s.cycleSubagentPanelTab(t, -1)
						})
						ui.Text(c, fmt.Sprintf("%d/%d", activeIdx+1, len(filtered))).
							Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).
							Padding(0, 2).SingleLine()
						iconBtn("sub-panel-next", nextTip, nextTip, lucide.ChevronRight(), func() {
							s.cycleSubagentPanelTab(t, 1)
						})
					})
				}

				if activeIdx >= 0 && v != nil {
					locLbl := s.tr("Locate in main session")
					if zh {
						locLbl = "在主会话中定位"
					}
					activeID := filtered[activeIdx].Entry.ID
					iconBtn("sub-panel-locate", locLbl, locLbl, lucide.LocateFixed(), func() {
						s.locateSubagentInTimeline(t, v, activeID)
					})
				}

				closeTip := s.tr("Close") + " (Esc)"
				iconBtn("close-subagent-panel", s.tr("Close"), closeTip, lucide.X(), func() {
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

			// ── 2. Executor Filter Strip (single-row horizontal, only when ≥6 subagents) ──
			if len(items) >= 6 {
				ui.ScrollHorizontal(c.Key("sub-filter-scroll-" + t.ID)).Scrollbars(false).FillWidth().Shrink(0).Children(func() {
					ui.Row(c).Padding(2, 12, 6, 12).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
						filterChip := func(id, label string, count int, tint ui.Color, showLogo bool) {
							active := s.subagentFilterAgent == id
							btn := ui.ButtonBase(c.Key("sub-filter-"+id)).Label(label).
								Height(22).Padding(0, 8, 0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							fg := p.TextMuted
							if active {
								btn.Background(tint.Alpha(0.16)).Border(1, tint.Alpha(0.42))
								fg = tint
							} else if btn.Hovered() {
								btn.Background(p.SurfaceHover)
								fg = p.Text
							}
							btn.Children(func() {
								if showLogo {
									sp := agentColors(id, p.Dark)
									runtimeLogoTinted(c, id, 11, sp.LogoMono)
								}
								ui.Text(c, fmt.Sprintf("%s %d", label, count)).FontSize(11).FontWeight(560).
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
				})
			}

			// ── 3. Single-Row Horizontal Subagent Switcher (no orphan wrap lines + soft right-edge fade) ──
			if len(filtered) > 1 {
				panelAcc := subagentPanelAccent(p)
				tabWrap := ui.Box(c).FillWidth().Shrink(0)
				if len(filtered) >= 4 {
					fadeBg := panelBg
					tabWrap.DrawOver(func(pt *ui.Painter, r ui.Rect) {
						fw := min(float32(30), r.W*0.12)
						fadeRect := ui.Rect{X: r.X + r.W - fw, Y: r.Y, W: fw, H: r.H}
						pt.FillGradient(fadeRect, ui.LinearGradient{
							From:  fadeBg.Alpha(0),
							To:    fadeBg,
							Angle: 90,
						}, 0)
					})
				}
				tabWrap.Children(func() {
					ui.ScrollHorizontal(c.Key("sub-tabs-scroll-" + t.ID)).Scrollbars(false).FillWidth().Children(func() {
						ui.Row(c).Padding(2, 24, 8, 12).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
							for _, it := range filtered {
								tabItem := it
								isSel := activeIdx >= 0 && filtered[activeIdx].Entry.ID == tabItem.Entry.ID
								tab := ui.ButtonBase(c.Key("sub-tab-"+tabItem.Entry.ID)).Label(subagentDisplayName(tabItem.Info)).
									Height(26).Padding(0, 8, 0, 6).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								fg := p.TextMuted
								if isSel {
									tab.Background(panelAcc.Alpha(0.12)).Border(1, panelAcc.Alpha(0.40))
									fg = panelAcc
								} else if tab.Hovered() {
									tab.Background(p.SurfaceHover)
									fg = p.Text
								}
								dotCol := p.OkText
								switch {
								case tabItem.Info.IsRunning:
									dotCol = p.RunAccent
								case tabItem.Info.IsError:
									dotCol = p.FailAccent
								case tabItem.Info.IsInterrupted:
									dotCol = p.TextSubtle
								}
								tab.Children(func() {
									ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
									ui.Text(c, truncateInline(subagentDisplayName(tabItem.Info), 16)).FontSize(11.5).FontWeight(560).
										TextColor(fg).SingleLine()
								}).OnClick(func() {
									s.selectedSubagentID = tabItem.Entry.ID
								})
							}
						})
					})
				})
			}

			if activeIdx < 0 {
				return
			}
			item := filtered[activeIdx]
			info := item.Info
			execSpec := agentColors(item.Spec.Executor, p.Dark)
			dur := entryDuration(item.Entry, now, info.IsRunning)
			stepsCount := max(info.ChildCount, len(info.ChildSteps))

			// ── 4. Quiet Identity Card (deduplicated meta + single copy button) ──
			idCardBg := p.Surface.Alpha(0.52)
			if !p.Dark {
				idCardBg = p.PanelOpaque.Alpha(0.72)
			}
			ui.Box(c).FillWidth().Padding(0, 12, 2, 12).Shrink(0).Children(func() {
				ui.Row(c.Key("sub-panel-id-"+item.Entry.ID)).FillWidth().
					Padding(10, 12).Gap(10).Radius(10).AlignItems(ui.Center).
					Background(idCardBg).Border(1, p.BorderSubtle).Children(func() {
					v1SubagentAvatar(c, p, "sub-panel-av-"+item.Entry.ID, item.Spec.Executor, info, 30, reduceMotion)

					ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
						// Line 1: Name + deduplicated role/path
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
							ui.Text(c, subagentDisplayName(info)).FontSize(14).FontWeight(640).TextColor(p.Text).
								SingleLine().Ellipsis("…").MinWidth(0)
							if sp := subagentShortPath(info); sp != "" {
								ui.Text(c, truncateInline(sp, 24)).FontSize(11.5).TextColor(p.TextSubtle).
									SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
							}
						})

						// Line 2: Calm dot-separated metadata (status · duration · steps · model · cross-agent only)
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Wrap().Children(func() {
							switch {
							case info.IsRunning:
								ui.Text(c, s.tr("Running")).FontSize(11).FontWeight(600).TextColor(p.RunAccent).SingleLine()
							case info.IsError:
								ui.Text(c, s.tr("Failed")).FontSize(11).FontWeight(600).TextColor(p.FailAccent).SingleLine()
							case info.IsInterrupted:
								ui.Text(c, s.tr("Stopped")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
							default:
								ui.Text(c, s.tr("Done")).FontSize(11).FontWeight(560).TextColor(p.OkText).SingleLine()
							}

							metaDot := func() {
								ui.Text(c, "·").FontSize(10.5).TextColor(p.TextSubtle.Alpha(0.70)).SingleLine()
							}
							if dur >= time.Second {
								metaDot()
								ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
									FontSize(11).TextColor(p.TextSubtle).SingleLine()
							}
							if stepsCount > 0 {
								metaDot()
								stLbl := fmt.Sprintf("%d 步", stepsCount)
								if !zh {
									stLbl = fmt.Sprintf("%d steps", stepsCount)
								}
								ui.Text(c, stLbl).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
							}
							modelTxt := formatSubagentModelChip(info.Model)
							if info.Effort != "" {
								if modelTxt != "" {
									modelTxt += " · " + info.Effort
								} else {
									modelTxt = info.Effort
								}
							}
							if modelTxt != "" {
								metaDot()
								ui.Text(c, modelTxt).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							}
							if item.IsCross {
								metaDot()
								ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
									runtimeLogoTinted(c, item.Spec.Executor, 10.5, execSpec.LogoMono)
									crossLbl := fmt.Sprintf("由 %s 委派", orbAgentShortName(item.ParentID))
									if !zh {
										crossLbl = fmt.Sprintf("from %s", orbAgentShortName(item.ParentID))
									}
									ui.Text(c, crossLbl).FontSize(10.5).FontWeight(560).TextColor(execSpec.Acc).SingleLine()
								})
							}
						})
					})

					copyPayload := info.Output
					if copyPayload == "" {
						copyPayload = info.Prompt
					}
					if copyPayload != "" {
						ui.Box(c).Shrink(0).Children(func() {
							action.CopyButton(c.Key("sub-panel-copy-"+item.Entry.ID), copyPayload, action.CopyButtonProps{Size: ltheme.Small})
						})
					}
				})
			})

			// ── 5. Content-First Full-Height Reading Body (NO nested scrolls, prose FIRST) ──
			ui.Scroll(c.Key("sub-panel-scroll-" + t.ID + "-" + item.Entry.ID)).Grow(1).MinHeight(0).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Padding(12, 16, 20, 16).Gap(14).Children(func() {
					hasProse := strings.TrimSpace(info.Output) != ""

					// Priority 1: Final Output Prose or Error Notice — unobstructed full-height reading
					if hasProse {
						if info.IsError {
							ui.Column(c.Key("sp-err-"+item.Entry.ID)).FillWidth().Padding(10, 12).Radius(10).Gap(6).
								Background(p.FailAccent.Alpha(0.08)).Border(1, p.FailAccent.Alpha(0.28)).Children(func() {
								ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
									ui.Icon(c, lucide.TriangleAlert()).Size(13, 13).FontSize(13).TextColor(p.FailAccent).Shrink(0)
									ui.Text(c, s.tr("Error details")).FontSize(11.5).FontWeight(600).TextColor(p.FailAccent).SingleLine()
								})
								s.chatMarkdown(c, t, "md-panel-out-"+item.Entry.ID, info.Output, lmarkdown.MarkdownProps{
									Variant:    lmarkdown.Chat,
									FontSize:   13,
									LineHeight: 1.6,
								})
							})
						} else {
							s.chatMarkdown(c, t, "md-panel-out-"+item.Entry.ID, info.Output, lmarkdown.MarkdownProps{
								Variant:    lmarkdown.Chat,
								FontSize:   13,
								LineHeight: 1.62,
							})
						}
					} else if info.IsRunning {
						liveMsg := "正在后台执行中…"
						if !zh {
							liveMsg = "Running in background…"
						}
						if len(info.ChildSteps) > 0 {
							if lbl, _ := s.formatChildStepLabel(info.ChildSteps[len(info.ChildSteps)-1]); lbl != "" {
								liveMsg = lbl
							}
						}
						ui.Row(c).FillWidth().Padding(9, 11).Radius(9).Gap(8).AlignItems(ui.Center).
							Background(p.RunAccent.Alpha(0.08)).Border(1, p.RunAccent.Alpha(0.22)).Children(func() {
							v1SpinningLoaderIcon(c, "sp-live-spin-"+item.Entry.ID, 13, p.RunAccent, reduceMotion)
							ui.Text(c, liveMsg).FontSize(12.5).FontWeight(520).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						})
					} else if len(info.Targets) == 0 && len(info.ChildSteps) == 0 && info.Prompt == "" {
						emptyNote := "暂无文本返回"
						if !zh {
							emptyNote = "No text output returned"
						}
						ui.Text(c, emptyNote).FontSize(12.5).TextColor(p.TextSubtle)
					}

					// Priority 2: Multi-target states (Codex collab)
					if len(info.Targets) > 0 {
						s.subagentTargetsSection(c, p, t, "panel-"+item.Entry.ID, info.Targets)
					}

					// Priority 3: Execution steps (default collapsed once output prose exists, expanded while running)
					if len(info.ChildSteps) > 0 {
						stepsKey := "sub-panel-steps:" + item.Entry.ID
						stepsOpen := !hasProse
						if v != nil {
							if toggled, ok := v.expanded[stepsKey]; ok {
								stepsOpen = toggled
							}
						}
						stepsHdr := fmt.Sprintf("%s · %d", s.tr("Execution trace"), stepsCount)
						if zh {
							stepsHdr = fmt.Sprintf("执行步骤 · %d 步", stepsCount)
						}
						ui.Column(c).FillWidth().Gap(6).Children(func() {
							toggleBtn := ui.ButtonBase(c.Key("sp-steps-toggle-"+item.Entry.ID)).Label(stepsHdr).
								FillWidth().Height(26).Padding(0, 6).Gap(6).Radius(7).
								AlignItems(ui.Center).Justify(ui.Start).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							if toggleBtn.Hovered() {
								toggleBtn.Background(p.SurfaceHover.Alpha(0.75))
							}
							prog := toggleBtn.Animate("fold", boolToF32(stepsOpen), 150*time.Millisecond)
							toggleBtn.Children(func() {
								ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
								ui.Text(c, stepsHdr).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted).SingleLine()
								ui.Box(c).Grow(1).Height(1).Margin(0, 2, 0, 4).Background(p.BorderSubtle.Alpha(0.7))
							}).OnClick(func() {
								if v != nil {
									v.expanded[stepsKey] = !stepsOpen
								}
							})

							if stepsOpen {
								ui.Column(c).FillWidth().Gap(2).Padding(2, 0, 2, 8).Children(func() {
									for idx, st := range info.ChildSteps {
										isLastRunning := info.IsRunning && idx == len(info.ChildSteps)-1
										lbl, ic := s.formatChildStepLabel(st)
										ui.Row(c.Key(fmt.Sprintf("sp-st-%s-%d", item.Entry.ID, idx))).FillWidth().MinHeight(24).
											Gap(7).AlignItems(ui.Center).Children(func() {
											if isLastRunning {
												v1LiveStepIcon(c, fmt.Sprintf("sp-ic-%s-%d", item.Entry.ID, idx), ic, 12.5, p.RunAccent, reduceMotion)
											} else {
												ui.Box(c.Key(fmt.Sprintf("sp-ic-box-%s-%d", item.Entry.ID, idx))).Size(18, 18).Center().Shrink(0).Children(func() {
													ui.Icon(c, ic).Size(12, 12).FontSize(12).TextColor(p.IconMuted).Shrink(0)
												})
											}
											txtCol := p.TextMuted
											if isLastRunning {
												txtCol = p.Text
											}
											ui.Text(c, lbl).FontSize(12).TextColor(txtCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
										})
									}
								})
							}
						})
					}

					// Priority 4: Delegated task prompt — shown ONLY when non-empty (no empty placeholder!)
					if info.Prompt != "" {
						promptKey := "sub-panel-prompt:" + item.Entry.ID
						promptOpen := !hasProse
						if v != nil {
							if toggled, ok := v.expanded[promptKey]; ok {
								promptOpen = toggled
							}
						}
						taskHdr := s.tr("Task prompt")
						if zh {
							taskHdr = "委派任务"
						}
						ui.Column(c).FillWidth().Gap(6).Children(func() {
							pBtn := ui.ButtonBase(c.Key("sp-prompt-toggle-"+item.Entry.ID)).Label(taskHdr).
								FillWidth().Height(26).Padding(0, 6).Gap(6).Radius(7).
								AlignItems(ui.Center).Justify(ui.Start).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							if pBtn.Hovered() {
								pBtn.Background(p.SurfaceHover.Alpha(0.75))
							}
							prog := pBtn.Animate("fold", boolToF32(promptOpen), 150*time.Millisecond)
							pBtn.Children(func() {
								ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
								ui.Text(c, taskHdr).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted).SingleLine()
								ui.Box(c).Grow(1).Height(1).Margin(0, 2, 0, 4).Background(p.BorderSubtle.Alpha(0.7))
							}).OnClick(func() {
								if v != nil {
									v.expanded[promptKey] = !promptOpen
								}
							})

							if promptOpen {
								ui.Box(c).FillWidth().Padding(8, 10).Radius(8).
									Background(p.SurfaceHover.Alpha(0.45)).Border(1, p.BorderSubtle).Children(func() {
									ui.Text(c, info.Prompt).FontSize(12).LineHeight(1.55).TextColor(p.TextMuted).Selectable()
								})
							}
						})
					}
				})
			})
		})
	})
}
