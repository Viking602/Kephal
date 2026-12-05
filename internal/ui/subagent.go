package ui

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"

	"kephal/internal/domain"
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
	ModelName     string
	Effort        string
	ReadOnly      bool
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
	return p.Accent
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
		for _, suffix := range []string{
			"_delegate_task", "_subagent_followup", "_subagent_wait", "_subagent_status", "_subagent_cancel",
			"_task_status", "_task_cancel", "_invoke_subagent", "_send_message", "_manage_subagents",
		} {
			if strings.HasSuffix(lower, suffix) {
				return strings.TrimPrefix(suffix, "_")
			}
		}
	}
	return lower
}

func workspaceMCPToolName(title string) (string, bool) {
	server, tool, ok := domain.SplitBuiltinMCPToolName(title)
	if ok && server == domain.BuiltinWorkspaceMCPID {
		return tool, true
	}
	return "", false
}

func unwrapAGYWorkspaceMCPCall(e domain.Entry) (toolName string, args map[string]any, trailing string, ok bool) {
	if normalizedToolBaseName(e.Title) != "call_mcp_tool" {
		return "", nil, "", false
	}
	obj, rest := splitLeadingJSONObject(e.Text)
	if obj == nil {
		return "", nil, rest, false
	}
	server := jsonStringField(obj, "ServerName", "serverName", "server_name", "server")
	if domain.CanonicalBuiltinMCPID(server) != domain.BuiltinWorkspaceMCPID {
		return "", nil, rest, false
	}
	toolName = strings.ToLower(jsonStringField(obj, "ToolName", "toolName", "tool_name", "tool"))
	if toolName == "" {
		return "", nil, rest, false
	}
	for _, k := range []string{"Arguments", "arguments", "Args", "args"} {
		if m, exists := obj[k].(map[string]any); exists {
			args = m
			break
		}
	}
	return toolName, args, rest, true
}

type hostVortexRunSubagents struct {
	any bool
	ids map[string]bool
}

func hostVortexSubagentsByRun(entries []domain.Entry) map[string]hostVortexRunSubagents {
	var out map[string]hostVortexRunSubagents
	for _, e := range entries {
		if e.Kind == "tool" && strings.EqualFold(strings.TrimSpace(e.Title), "vortex:subagent") {
			if out == nil {
				out = make(map[string]hostVortexRunSubagents, 2)
			}
			cur := out[e.RunID]
			cur.any = true
			if obj, _ := splitLeadingJSONObject(e.Text); obj != nil {
				if subID := jsonStringField(obj, "subagentId", "subagent_id"); subID != "" {
					if cur.ids == nil {
						cur.ids = make(map[string]bool, 4)
					}
					cur.ids[subID] = true
				}
			}
			out[e.RunID] = cur
		}
	}
	return out
}

func extractWrapperSubagentIDs(args map[string]any, trailing string) []string {
	var ids []string
	seen := make(map[string]bool, 4)
	add := func(id string) {
		id = strings.TrimSpace(id)
		if id != "" && !seen[id] {
			seen[id] = true
			ids = append(ids, id)
		}
	}
	collectFromObj := func(obj map[string]any) {
		if len(obj) == 0 {
			return
		}
		if id := jsonStringField(obj, "subagent_id", "subagentId"); id != "" {
			add(id)
		}
		for _, id := range jsonStringSliceField(obj, "subagent_ids", "subagentIds") {
			add(id)
		}
	}
	collectFromObj(args)
	if obj, _ := splitLeadingJSONObject(trailing); obj != nil {
		collectFromObj(obj)
	}
	return ids
}

func isHiddenVortexSubagentWrapper(e domain.Entry, hostRuns map[string]hostVortexRunSubagents) bool {
	if len(hostRuns) == 0 || e.Kind != "tool" || strings.HasPrefix(e.Title, "Shell · ") || e.Title == "File changes" {
		return false
	}
	info, hasRun := hostRuns[e.RunID]
	if !hasRun || !info.any {
		return false
	}
	lowStatus := strings.ToLower(strings.TrimSpace(e.Status))
	if strings.HasPrefix(lowStatus, "failed") || strings.HasPrefix(lowStatus, "declined") || strings.HasPrefix(lowStatus, "error") {
		return false
	}
	tl, args, trailing, ok := unwrapAGYWorkspaceMCPCall(e)
	if !ok {
		tl, ok = workspaceMCPToolName(e.Title)
		if ok {
			args, trailing = splitLeadingJSONObject(e.Text)
		}
	}
	if !ok {
		return false
	}
	ids := extractWrapperSubagentIDs(args, trailing)
	allInRun := func() bool {
		if len(ids) == 0 || len(info.ids) == 0 {
			return false
		}
		for _, id := range ids {
			if !info.ids[id] {
				return false
			}
		}
		return true
	}
	switch tl {
	case "delegate_task":
		if len(ids) > 0 && len(info.ids) > 0 {
			return allInRun()
		}
		return true
	case "subagent_wait", "subagent_followup", "subagent_cancel":
		if len(ids) > 0 && len(info.ids) > 0 {
			return allInRun()
		}
		return len(ids) == 0
	case "subagent_status":
		return allInRun()
	default:
		return false
	}
}

func isSubagentToolEntry(e domain.Entry) bool {
	if e.Kind != "tool" {
		return false
	}
	title := strings.TrimSpace(e.Title)
	if title == "" || strings.HasPrefix(title, "Shell · ") || title == "File changes" {
		return false
	}
	lower := strings.ToLower(title)
	if lower == "vortex:subagent" {
		return true
	}
	if tl, _, _, ok := unwrapAGYWorkspaceMCPCall(e); ok {
		return tl == "delegate_task" || tl == "subagent_followup" || tl == "subagent_wait" || tl == "subagent_cancel"
	}
	if tl, ok := workspaceMCPToolName(title); ok {
		return tl == "delegate_task" || tl == "subagent_followup" || tl == "subagent_wait" || tl == "subagent_cancel"
	}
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
		"delegate_task", "subagent_followup", "subagent_wait", "subagent_cancel", "task_status", "task_cancel":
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

func formatSubagentModelDisplay(info subagentInfo) string {
	if s := strings.TrimSpace(info.ModelName); s != "" {
		return s
	}
	return formatSubagentModelChip(info.Model)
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
	} else if lowerTitle == "vortex:subagent" {
		base = "vortex:subagent"
	} else if tl, args, rest, ok := unwrapAGYWorkspaceMCPCall(e); ok {
		base = tl
		if args != nil {
			obj = args
		}
		output, outAgentID = cleanTrailingOutput(rest)
	} else if tl, ok := workspaceMCPToolName(title); ok {
		base = tl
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
		info.ProviderHint = jsonStringField(obj, "executorAgent", "executor_agent", "executor", "provider", "agent")
		info.Nickname = jsonStringField(obj, "nickname", "agentNickname", "agent_nickname", "name")
		info.AgentPath = jsonStringField(obj, "agentPath", "agent_path")
		if info.AgentID == "" {
			info.AgentID = jsonStringField(obj, "subagentId", "subagent_id", "agentThreadId", "agent_thread_id", "conversationId", "conversation_id", "taskId", "task_id", "recipient", "Recipient", "to", "agentId", "agent_id")
		}
		if info.Output == "" {
			info.Output = jsonStringField(obj, "output", "response", "result")
		}
		info.Model = jsonStringField(obj, "model", "Model")
		info.ModelName = jsonStringField(obj, "modelName", "model_name")
		info.ReadOnly = jsonBoolField(obj, "readOnly", "read_only")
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
	case "vortex:subagent":
		info.Action = subActionSpawn
		info.Prompt = jsonStringField(obj, "prompt", "task")
		info.Role = jsonStringField(obj, "title", "role", "name")
		if info.Role == "" && info.Prompt != "" {
			info.Role = cleanSubagentPreview(info.Prompt, 54)
		}
		if info.Role == "" {
			if zh {
				info.Role = "子智能体任务"
			} else {
				info.Role = "Subagent task"
			}
		}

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

	case "collab:wait", "wait_agent", "wait", "subagent_wait", "task_status", "taskoutput":
		info.Action = subActionWait
		if strings.HasPrefix(base, "collab:") {
			info.ProviderHint = "codex"
		}
		n := len(info.Targets)
		if base == "task_status" || base == "taskoutput" || base == "subagent_wait" {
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

	case "collab:sendinput", "collab:sendmessage", "collab:followuptask", "send_input", "sendinput", "send_message", "sendmessage", "subagent_followup":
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

	case "collab:interruptagent", "interrupt_agent", "interruptagent", "subagent_cancel", "task_cancel", "taskstop":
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
			return strings.TrimSpace("读取 " + name), kubai.FileText()
		}
		return strings.TrimSpace("Read " + name), kubai.FileText()
	case "edit", "write", "multiedit", "edit_file", "write_file":
		name := shortBasePath(target)
		if name == "" {
			name = truncateInline(target, 36)
		}
		if zh {
			return strings.TrimSpace("编辑 " + name), kubai.Pencil()
		}
		return strings.TrimSpace("Edit " + name), kubai.Pencil()
	case "grep", "grep_search", "glob", "find_by_name":
		if zh {
			return strings.TrimSpace("搜索 " + truncateInline(target, 36)), kubai.Search()
		}
		return strings.TrimSpace("Search " + truncateInline(target, 36)), kubai.Search()
	case "bash", "run_command", "shell":
		if zh {
			return strings.TrimSpace("运行 " + truncateInline(target, 40)), kubai.Terminal()
		}
		return strings.TrimSpace("Run " + truncateInline(target, 40)), kubai.Terminal()
	case "websearch", "webfetch", "web_fetch", "search_web":
		if zh {
			return strings.TrimSpace("检索 " + truncateInline(target, 38)), kubai.Globe()
		}
		return strings.TrimSpace("Web " + truncateInline(target, 38)), kubai.Globe()
	default:
		lbl := strings.TrimSpace(step.Tool)
		if target != "" {
			lbl += " · " + truncateInline(target, 34)
		}
		return lbl, kubai.Wrench()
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

	groupBg := settingsGlassTint(p, 0.44, 0.30)
	groupBorder := liquidGlassBorder(p).Alpha(0.60)
	if runningCount > 0 {
		groupBorder = p.RunAccent.Alpha(0.32)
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
		Padding(5, 6, 5, 6).Gap(2).Radius(11).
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
			ui.Icon(c, kubai.Bot()).Size(12.5, 12.5).FontSize(12.5).TextColor(icCol).Shrink(0)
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
				ui.Icon(c, kubai.PanelRightOpen()).Size(11, 11).FontSize(11).TextColor(btnFg).Shrink(0)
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
				ui.Icon(c, kubai.ChevronDown()).Size(12, 12).FontSize(12).TextColor(p.TextMuted).Shrink(0).Rotate(180 * overProg)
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
	if mp := formatSubagentModelDisplay(info); mp != "" {
		if info.Effort != "" {
			mp += " · " + info.Effort
		}
		parts = append(parts, mp)
	} else if info.Effort != "" {
		parts = append(parts, info.Effort)
	}
	if info.ReadOnly {
		if s.isZH() {
			parts = append(parts, "只读")
		} else {
			parts = append(parts, "Read-only")
		}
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

	s.syncSubagentPanelOpenState(s.subagentPanelOpen)
	rowBtn := ui.ButtonBase(c.Key("sub-grow-"+item.ID)).Label(displayName).
		FillWidth().MinHeight(30).Padding(3, 8, 3, 7).Gap(7).Radius(7).
		AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
	s.consumeSubagentRestoreRow(item.ID, rowBtn)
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

	var avWrap, titleEl ui.Element
	rowBtn.Children(func() {
		avWrap = ui.Box(c).Shrink(0).Children(func() {
			v1SubagentAvatar(c, p, "sub-g-av-"+item.ID, execAgent, info, 19, reduceMotion)
		})

		titleEl = ui.Text(c, displayName).FontSize(12.5).FontWeight(590).TextColor(p.Text).
			SingleLine().Ellipsis("…").MaxWidth(210).Shrink(0)

		if shortRole != "" {
			ui.Text(c, truncateInline(shortRole, 22)).FontSize(11).TextColor(p.TextSubtle).
				SingleLine().Ellipsis("…").Shrink(0)
		} else if modelMeta := formatSubagentModelDisplay(info); modelMeta != "" || info.Effort != "" {
			if info.Effort != "" {
				if modelMeta != "" {
					modelMeta += " · " + info.Effort
				} else {
					modelMeta = info.Effort
				}
			}
			ui.Text(c, truncateInline(modelMeta, 26)).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).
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
				ui.Icon(c, kubai.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			}
		})
	}).OnClick(func() {
		s.recordSubagentCardOrigin(item.ID, rowBtn.Bounds(), avWrap.Bounds(), titleEl.Bounds(), rowBtn.FocusVisible())
		s.selectedSubagentID = item.ID
		s.subagentPanelOpen = true
	})

	overlay.Tooltip(c, rowBtn, s.subagentRowTooltip(t, execAgent, info), overlay.TooltipProps{})
}

func (s *desktop) subagentTargetsSection(c *ui.Context, p palette, t domain.Thread, entryID string, targets []subagentTargetState) {
	hdr := s.tr("Subagent states")
	cardBg := settingsGlassTint(p, 0.36, 0.24)
	cardBd := p.BorderSubtle.Alpha(0.65)
	ui.Column(c).FillWidth().Gap(6).Children(func() {
		ui.Text(c, fmt.Sprintf("%s · %d", hdr, len(targets))).FontSize(11).FontWeight(580).TextColor(p.TextSubtle).SingleLine()
		ui.Column(c).FillWidth().Gap(6).Children(func() {
			for i, tg := range targets {
				stLbl, stTone := s.subagentTargetStatusLabel(tg.Status)
				dotCol := p.TextSubtle
				badgeFg := p.TextMuted
				badgeBg := p.SurfaceHover
				switch stTone {
				case "running":
					dotCol, badgeFg, badgeBg = p.RunAccent, p.RunAccent, p.RunAccent.Alpha(0.12)
				case "completed":
					dotCol, badgeFg, badgeBg = p.OkText, p.OkText, p.OkText.Alpha(0.12)
				case "failed":
					dotCol, badgeFg, badgeBg = p.FailAccent, p.FailAccent, p.FailAccent.Alpha(0.12)
				case "interrupted":
					dotCol, badgeFg, badgeBg = p.Warning, p.Warning, p.Warning.Alpha(0.12)
				}
				ui.Column(c.Key(fmt.Sprintf("sub-tg-%s-%d", entryID, i))).FillWidth().
					Padding(8, 10).Gap(5).Radius(9).
					Background(cardBg).Border(1, cardBd).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Box(c).Size(6, 6).Radius(999).Background(dotCol).Shrink(0)
						ui.Text(c, "#"+shortAgentRef(tg.ID)).Font(p.CodeFont).FontSize(11).FontWeight(580).
							TextColor(p.Text).SingleLine().Selectable()
						ui.Spacer(c)
						ui.Box(c).Height(18).Padding(0, 6).Radius(999).Center().Background(badgeBg).Shrink(0).Children(func() {
							ui.Text(c, stLbl).FontSize(10.5).FontWeight(580).TextColor(badgeFg).SingleLine()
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
			ui.Icon(c, kubai.GitPullRequest()).Size(13.5, 13.5).FontSize(13.5).TextColor(tileFg).Shrink(0)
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
					ui.Icon(c, kubai.ChevronRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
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
	case isWaitToolName(tool):
		return phaseToolWait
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
		return phaseToolWait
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

// Only tool events can change membership. Keep their positions in history order
// so the sidebar, live bar and visible turn receipts share the same lookup.
type sessionSubagentIndex struct {
	historyRevision uint64
	byRun           map[string][]int
	runForEntry     map[string]string
	all             []int
	runsRevision    uint64
	language        string
	parentRuntime   string
	groups          map[string]subagentRunItems
}

type subagentRunItems struct {
	items []subagentPanelItem
	sats  []satOrbSpec
}

func (s *desktop) subagentIndex(v *sessionView) *sessionSubagentIndex {
	idx := v.subagents
	if s.win != nil && idx != nil && (idx.historyRevision == v.historyRevision || v.onlyStreamContentChangedSince(idx.historyRevision)) {
		idx.historyRevision = v.historyRevision
		return idx
	}
	idx = &sessionSubagentIndex{historyRevision: v.historyRevision}
	hosts := hostVortexSubagentsByRun(v.history)
	for pos := range v.history {
		e := &v.history[pos]
		if !isSubagentToolEntry(*e) {
			continue
		}
		if idx.runForEntry == nil {
			idx.runForEntry = make(map[string]string)
			idx.byRun = make(map[string][]int)
		}
		idx.runForEntry[e.ID] = e.RunID
		if !isHiddenVortexSubagentWrapper(*e, hosts) {
			idx.byRun[e.RunID] = append(idx.byRun[e.RunID], pos)
			idx.all = append(idx.all, pos)
		}
	}
	v.subagents = idx
	return idx
}

func (s *desktop) collectSubagentsForRun(v *sessionView, runID, parentRuntime string) ([]subagentPanelItem, []satOrbSpec) {
	if v == nil || len(v.history) == 0 {
		return nil, nil
	}
	idx := s.subagentIndex(v)
	return idx.forRun(s, v.history, runID, parentRuntime)
}

func (idx *sessionSubagentIndex) forRun(s *desktop, history []domain.Entry, runID, parentRuntime string) ([]subagentPanelItem, []satOrbSpec) {
	if len(idx.all) == 0 {
		return nil, nil
	}
	if runID == "" {
		runID = history[idx.all[len(idx.all)-1]].RunID
	}
	positions := idx.byRun[runID]
	if runID == "" {
		// Legacy entries without run IDs share a single thread-wide group.
		positions = idx.all
	}
	if len(positions) == 0 {
		return nil, nil
	}
	if idx.runsRevision != s.runsRevision || idx.language != s.prefs.Language || idx.parentRuntime != parentRuntime {
		clear(idx.groups)
		idx.runsRevision, idx.language, idx.parentRuntime = s.runsRevision, s.prefs.Language, parentRuntime
	}
	if group, ok := idx.groups[runID]; ok {
		return group.items, group.sats
	}

	parentID := canonicalOrbAgentID(parentRuntime)
	items := make([]subagentPanelItem, 0, len(positions))
	execTotals := make(map[string]int, 4)
	for _, pos := range positions {
		e := history[pos]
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
				Model:    formatSubagentModelDisplay(info),
			},
		})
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
	if idx.groups == nil {
		idx.groups = make(map[string]subagentRunItems)
	}
	idx.groups[runID] = subagentRunItems{items: items, sats: sats}
	return items, sats
}

func (s *desktop) threadSubagents(t domain.Thread) ([]subagentPanelItem, []satOrbSpec) {
	v := s.sessions[t.ID]
	if v == nil || len(v.history) == 0 {
		return nil, nil
	}
	idx := s.subagentIndex(v)
	if len(idx.all) == 0 {
		return nil, nil
	}
	if runID := idx.runForEntry[s.selectedSubagentID]; s.selectedSubagentID != "" && runID != "" {
		if items, sats := idx.forRun(s, v.history, runID, t.Runtime); len(items) > 0 {
			return items, sats
		}
	}
	if run, ok := s.active(t.ID); ok && len(idx.byRun[run.ID]) > 0 {
		return idx.forRun(s, v.history, run.ID, t.Runtime)
	}
	return idx.forRun(s, v.history, "", t.Runtime)
}

func (s *desktop) threadHasPendingApproval(threadID string) bool {
	for _, a := range s.snapshot.Approvals {
		if a.ThreadID == threadID && a.Decision == "" && !isNonBlockingUserInputApproval(a) {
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

// subagentPanel renders the dedicated Subagent Side Panel inside Atelier's floating
// Liquid Glass island (or docked bottom/side glass drawer on narrow viewports).
// Follows a 1:1 visual grammar with workspace():
//  1. Flush transparent root filling the outer glass island (zero nested opaque boxes)
//  2. Floating 42px frosted glass dock header with Sparkles emblem, status pill, and glass controls
//  3. Liquid Glass executor filters & tab switcher (no opaque fade smears)
//  4. Frosted Glass Hero Identity Card with structured spec badges & live shimmer hairline
//  5. Full-height content-first reading body with final prose first and frosted glass accordions below.
func (s *desktop) subagentPanel(c *ui.Context, p palette, t domain.Thread, v *sessionView, compactDrawer bool) {
	s.syncSubagentPanelOpenState(true)
	items, _ := s.threadSubagents(t)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	chrome := resolveAtelierChrome(p)
	bypassGlass := s.workbench.stageAnim.active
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

	// Stack layout matching workspace(): content scrolls cleanly underneath the 42px floating frosted header.
	type subagentTabNavState struct {
		lastSelectedID    string
		lastFilterAgent   string
		lastPointerTarget string
	}
	panelRoot := ui.Box(c.Key("subagent-panel-" + t.ID)).Fill().Grow(1).MinWidth(0).MinHeight(0).
		Background(ui.Transparent)
	navSt := ui.Local(panelRoot, "sub-tab-nav", func() subagentTabNavState {
		return subagentTabNavState{
			lastSelectedID:  s.selectedSubagentID,
			lastFilterAgent: s.subagentFilterAgent,
		}
	})
	subTabKeyboardTriggered := false
	if s.subagentFilterAgent != navSt.lastFilterAgent {
		navSt.lastFilterAgent = s.subagentFilterAgent
		navSt.lastSelectedID = s.selectedSubagentID
	} else if s.selectedSubagentID != navSt.lastSelectedID {
		if navSt.lastSelectedID != "" && navSt.lastPointerTarget != s.selectedSubagentID {
			subTabKeyboardTriggered = true
		}
		navSt.lastSelectedID = s.selectedSubagentID
	}

	panelRoot.Children(func() {
		bodyCol := ui.Column(c.Key("sub-panel-body-"+t.ID)).Fill().MinWidth(0).MinHeight(0).
			Padding(42, 0, 0, 0)
		bodyCol.Children(func() {
			if len(items) == 0 {
				emptyDesc := "当主代理启动或委派子智能体后，结果与执行轨迹会在此呈现。"
				if !zh {
					emptyDesc = "Delegated subagent results and execution traces will appear here."
				}
				s.wsEmptyState(c, p, "sub-panel-empty-"+t.ID, kubai.Sparkles(), s.tr("No active subagents"), emptyDesc, "", nil)
				return
			}

			// ── 2. Executor Filter Strip (single-row Liquid Glass chips with shared elastic pill, when >=6 subagents) ──
			if len(items) >= 6 {
				ui.ScrollHorizontal(c.Key("sub-filter-scroll-" + t.ID)).Scrollbars(false).FillWidth().Shrink(0).Children(func() {
					filterTrack := ui.Row(c.Key("sub-filter-track-"+t.ID)).Padding(8, 14, 2, 14).Gap(5).AlignItems(ui.Center).Shrink(0)
					var filterItems []elasticPillItem
					var filterGlide bool
					activeTint := p.Accent
					if s.subagentFilterAgent != "" {
						activeTint = agentColors(s.subagentFilterAgent, p.Dark).Acc
					}
					paintFilterPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
						paintLiquidElasticPill(pt, p, pr, 999, activeTint.Alpha(0.45), floatingDockGlassShadow(p), 5, bypassGlass, alpha)
					}
					filterTrack.Children(func() {
						filterChip := func(id, label string, count int, tint ui.Color, showLogo bool) {
							active := s.subagentFilterAgent == id
							btn := ui.ButtonBase(c.Key("sub-filter-"+id)).Label(label).
								Height(24).Padding(0, 8.5, 0, 7.5).Gap(4.5).Radius(999).AlignItems(ui.Center).Shrink(0).
								Border(1, ui.Transparent).Cursor(ui.CursorPointer)
							applyGlassButtonMotion(btn, p, reduceMotion, false)
							filterItems = append(filterItems, elasticPillItem{Key: id, El: btn})
							fg := p.TextMuted
							if active {
								paintElasticPillFallback(btn, &filterGlide, 0, paintFilterPill)
								fg = p.Text
							} else if btn.Hovered() {
								btn.Background(p.SurfaceHover.Alpha(0.65))
								fg = p.Text
							} else {
								btn.Background(settingsGlassTint(p, 0.36, 0.22))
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
						filterChip("", s.tr("All"), len(items), p.Accent, false)
						for _, agID := range []string{"codex", "claude", "agy", "pi", "dim", "opencode"} {
							if cnt := execCounts[agID]; cnt > 0 {
								sp := agentColors(agID, p.Dark)
								filterChip(agID, orbAgentShortName(agID), cnt, sp.Acc, true)
							}
						}
					})
					filterSnap := attachElasticPill(filterTrack, "sub-filter-"+t.ID, s.subagentFilterAgent, filterItems, elasticPillOpts{
						Axis:            elasticPillHorizontal,
						MaxCrossSqueeze: 0.15,
						ReduceMotion:    reduceMotion,
						Instant:         p.Transition.Duration < 0 || s.themeWave.active,
					}, paintFilterPill)
					filterGlide = filterSnap.Active
				})
			}

			// ── 3. Single-Row Liquid Glass Tab Switcher (shared elastic pill across scrollable tabs) ──
			if len(filtered) > 1 {
				topPad := float32(8)
				if len(items) >= 6 {
					topPad = 4
				}
				ui.Box(c).FillWidth().Shrink(0).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
					ui.ScrollHorizontal(c.Key("sub-tabs-scroll-" + t.ID)).Scrollbars(false).FillWidth().Children(func() {
						tabTrack := ui.Row(c.Key("sub-tabs-track-"+t.ID)).Padding(topPad, 14, 8, 14).Gap(5).AlignItems(ui.Center).Shrink(0)
						var tabItems []elasticPillItem
						var tabGlide bool
						paintTabPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
							paintLiquidElasticPill(pt, p, pr, 8.5, floatingDockGlassBorder(p), floatingDockGlassShadow(p), 6, bypassGlass, alpha)
						}
						tabTrack.Children(func() {
							for _, it := range filtered {
								tabItem := it
								isSel := activeIdx >= 0 && filtered[activeIdx].Entry.ID == tabItem.Entry.ID
								tab := ui.ButtonBase(c.Key("sub-tab-"+tabItem.Entry.ID)).Label(subagentDisplayName(tabItem.Info)).
									Height(28).Padding(0, 9, 0, 7).Gap(5.5).Radius(8.5).AlignItems(ui.Center).Shrink(0).
									Border(1, ui.Transparent).Cursor(ui.CursorPointer)
								applyGlassButtonMotion(tab, p, reduceMotion, false)
								tabItems = append(tabItems, elasticPillItem{Key: tabItem.Entry.ID, El: tab})
								fg := p.TextMuted
								if isSel {
									paintElasticPillFallback(tab, &tabGlide, 0, paintTabPill)
									fg = p.Text
								} else if tab.Hovered() {
									tab.Background(p.SurfaceHover.Alpha(0.55))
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
									runtimeLogo(c, tabItem.Spec.Executor, 12.5)
									if tabItem.Info.IsRunning {
										wsSpinnerRing(c, p, "sub-tab-sp-"+tabItem.Entry.ID, 9, p.RunAccent, reduceMotion)
									} else {
										ui.Box(c).Size(5.5, 5.5).Radius(3).Background(dotCol).Shrink(0)
									}
									ui.Text(c, truncateInline(subagentDisplayName(tabItem.Info), 18)).FontSize(11.5).FontWeight(520).TextColor(fg).SingleLine()
								}).OnClick(func() {
									navSt.lastPointerTarget = tabItem.Entry.ID
									s.selectedSubagentID = tabItem.Entry.ID
								})
							}
						})
						activeTabKey := ""
						if activeIdx >= 0 {
							activeTabKey = filtered[activeIdx].Entry.ID
						}
						tabSnap := attachElasticPill(tabTrack, "sub-tabs-"+t.ID, activeTabKey, tabItems, elasticPillOpts{
							Axis:              elasticPillHorizontal,
							MaxCrossSqueeze:   0.15,
							ReduceMotion:      reduceMotion,
							Instant:           p.Transition.Duration < 0 || s.themeWave.active,
							KeyboardTriggered: subTabKeyboardTriggered,
						}, paintTabPill)
						tabGlide = tabSnap.Active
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

			// ── 4. Frosted Glass Hero Identity Card + Reading Body (slides from selected tab's side) ──
			idCardBorder := settingsGlassCardBorder(p)
			if info.IsRunning {
				idCardBorder = p.RunAccent.Alpha(0.32)
			} else if info.IsError {
				idCardBorder = p.FailAccent.Alpha(0.30)
			}
			heroTopPad := float32(10)
			if compactDrawer || len(filtered) > 1 || len(items) >= 6 {
				heroTopPad = 8
			}
			copyPayload := info.Output
			if copyPayload == "" {
				copyPayload = info.Prompt
			}
			modelTxt := formatSubagentModelDisplay(info)
			if info.Effort != "" {
				if modelTxt != "" {
					modelTxt += " · " + info.Effort
				} else {
					modelTxt = info.Effort
				}
			}
			hasSpecBadges := modelTxt != "" || info.ReadOnly || item.IsCross || info.Workspace != ""

			detailDur := 190 * time.Millisecond
			if subTabKeyboardTriggered {
				detailDur = 135 * time.Millisecond
			}
			detailHost := ui.Column(c.Key("sub-detail-host-" + t.ID)).Grow(1).FillWidth().MinHeight(0).Clip()
			detailHost.Children(func() {
				detailStage := ui.Column(c.Key("sub-detail-stage-" + t.ID + "-" + item.Entry.ID)).Grow(1).FillWidth().MinHeight(0)
				var heroCard, heroAvWrap, heroTitleEl, specStrip, bodyScroll ui.Element
				detailStage.Children(func() {
					ui.Box(c).FillWidth().Padding(heroTopPad, 14, 4, 14).Shrink(0).Children(func() {
						heroCard = ui.Column(c.Key("sub-panel-id-"+item.Entry.ID)).FillWidth().
							Padding(12, 12).Gap(9).Radius(12).Clip().
							Material(settingsGlassCardMaterial(p)).
							Border(1, idCardBorder)
						heroCard.Children(func() {
							// Row 1: Avatar + Title/Path + Status & Telemetry + Copy Button
							ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Center).Children(func() {
								heroAvWrap = ui.Box(c).Shrink(0).Children(func() {
									v1SubagentAvatar(c, p, "sub-panel-av-"+item.Entry.ID, item.Spec.Executor, info, 34, reduceMotion)
								})

								ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
									ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
										heroTitleEl = ui.Text(c, subagentDisplayName(info)).FontSize(14.5).FontWeight(650).
											LetterSpacing(-0.15).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
										if sp := subagentShortPath(info); sp != "" {
											ui.Text(c, truncateInline(sp, 24)).FontSize(11.5).TextColor(p.TextSubtle).
												SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
										}
									})

									ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
										var stLbl string
										var stFg, stBg ui.Color
										switch {
										case info.IsRunning:
											stLbl, stFg, stBg = s.tr("Running"), p.RunAccent, p.RunAccent.Alpha(0.14)
										case info.IsError:
											stLbl, stFg, stBg = s.tr("Failed"), p.FailAccent, p.FailAccent.Alpha(0.14)
										case info.IsInterrupted:
											stLbl, stFg, stBg = s.tr("Stopped"), p.TextSubtle, p.SurfaceHover
										default:
											stLbl, stFg, stBg = s.tr("Done"), p.OkText, p.OkText.Alpha(0.13)
										}
										ui.Row(c).Height(19).Padding(0, 7).Gap(4.5).Radius(999).AlignItems(ui.Center).
											Background(stBg).Shrink(0).Children(func() {
											if info.IsRunning {
												ui.Box(c).Size(5.5, 5.5).Radius(3).Background(stFg).Shrink(0)
											}
											ui.Text(c, stLbl).FontSize(10.5).FontWeight(600).TextColor(stFg).SingleLine()
										})

										if dur >= time.Second {
											ui.Row(c).Gap(3.5).AlignItems(ui.Center).Shrink(0).Children(func() {
												ui.Icon(c, kubai.Clock()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
												ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
													FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
											})
										}
										if stepsCount > 0 {
											stNumLbl := fmt.Sprintf("%d 步", stepsCount)
											if !zh {
												stNumLbl = fmt.Sprintf("%d steps", stepsCount)
											}
											ui.Row(c).Gap(3.5).AlignItems(ui.Center).Shrink(0).Children(func() {
												ui.Icon(c, kubai.Layers()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
												ui.Text(c, stNumLbl).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
											})
										}
									})
								})

								if copyPayload != "" {
									ui.Box(c).Shrink(0).Children(func() {
										action.CopyButton(c.Key("sub-panel-copy-"+item.Entry.ID), copyPayload, action.CopyButtonProps{Size: ltheme.Small})
									})
								}
							})

							// Row 2: Structured Spec Badges Strip (model/effort, read-only, cross-agent delegation, workspace)
							if hasSpecBadges {
								specStrip = ui.Row(c).FillWidth().Wrap().Gap(5).AlignItems(ui.Center)
								specStrip.Children(func() {
									if modelTxt != "" {
										ui.Row(c).Height(21).Padding(0, 7).Gap(4.5).Radius(6.5).AlignItems(ui.Center).
											Background(p.Surface.Alpha(0.55)).Border(1, liquidGlassBorder(p).Alpha(0.55)).Shrink(0).Children(func() {
											runtimeLogoTinted(c, item.Spec.Executor, 10.5, execSpec.LogoMono)
											ui.Text(c, modelTxt).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
										})
									}
									if info.ReadOnly {
										roLbl := "Read-only"
										if zh {
											roLbl = "只读"
										}
										ui.Row(c).Height(21).Padding(0, 6.5).Gap(4).Radius(6.5).AlignItems(ui.Center).
											Background(p.InfoSurface).Border(1, p.Info.Alpha(0.24)).Shrink(0).Children(func() {
											ui.Icon(c, kubai.Eye()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.Info).Shrink(0)
											ui.Text(c, roLbl).FontSize(10.5).FontWeight(560).TextColor(p.Info).SingleLine()
										})
									}
									if item.IsCross {
										crossLbl := fmt.Sprintf("由 %s 委派", orbAgentShortName(item.ParentID))
										if !zh {
											crossLbl = fmt.Sprintf("from %s", orbAgentShortName(item.ParentID))
										}
										ui.Row(c).Height(21).Padding(0, 6.5).Gap(4).Radius(6.5).AlignItems(ui.Center).
											Background(execSpec.Acc.Alpha(0.12)).Border(1, execSpec.Acc.Alpha(0.26)).Shrink(0).Children(func() {
											runtimeLogoTinted(c, item.Spec.Executor, 10.5, execSpec.LogoMono)
											ui.Text(c, crossLbl).FontSize(10.5).FontWeight(560).TextColor(execSpec.Acc).SingleLine()
										})
									}
									if info.Workspace != "" {
										ui.Row(c).Height(21).Padding(0, 6.5).Gap(4).Radius(6.5).AlignItems(ui.Center).
											Background(p.Surface.Alpha(0.45)).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
											ui.Icon(c, kubai.GitBranch()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
											ui.Text(c, info.Workspace).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
										})
									}
								})
							}

							// Live shimmer hairline along card bottom while executing (0 FPS when idle).
							if info.IsRunning {
								wsShimmerBar(c, p, "sub-panel-shimmer-"+item.Entry.ID, reduceMotion)
							}
						})
					})

					// ── 5. Content-First Full-Height Reading Body ──
					bodyScroll = ui.Scroll(c.Key("sub-panel-scroll-" + t.ID + "-" + item.Entry.ID)).Grow(1).MinHeight(0).FillWidth()
					bodyScroll.Children(func() {
						ui.Column(c).FillWidth().Padding(12, 16, 22, 16).Gap(14).Children(func() {
							hasProse := strings.TrimSpace(info.Output) != ""

							// Priority 1: Final Output Prose or Error Notice — unobstructed full-height reading
							if hasProse {
								if info.IsError {
									ui.Column(c.Key("sp-err-"+item.Entry.ID)).FillWidth().Padding(12, 14).Radius(11).Gap(6).
										Background(p.FailAccent.Alpha(0.08)).Border(1, p.FailAccent.Alpha(0.26)).Children(func() {
										ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
											ui.Icon(c, kubai.TriangleAlert()).Size(13, 13).FontSize(13).TextColor(p.FailAccent).Shrink(0)
											ui.Text(c, s.tr("Error details")).FontSize(11.5).FontWeight(600).TextColor(p.FailAccent).SingleLine()
										})
										s.chatMarkdown(c, t, "md-panel-out-"+item.Entry.ID, info.Output, lmarkdown.MarkdownProps{
											Variant:    lmarkdown.Chat,
											FontSize:   13,
											LineHeight: 1.62,
										})
									})
								} else {
									s.chatMarkdown(c, t, "md-panel-out-"+item.Entry.ID, info.Output, lmarkdown.MarkdownProps{
										Variant:    lmarkdown.Chat,
										FontSize:   13,
										LineHeight: 1.65,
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
								ui.Row(c).FillWidth().Padding(12, 14).Radius(11).Gap(9).AlignItems(ui.Center).
									Background(p.RunAccent.Alpha(0.08)).Border(1, p.RunAccent.Alpha(0.24)).Children(func() {
									wsSpinnerRing(c, p, "sp-live-ring-"+item.Entry.ID, 14, p.RunAccent, reduceMotion)
									liveText(c, "sp-live-msg-"+item.Entry.ID, liveMsg, true, reduceMotion).
										FontSize(12.5).FontWeight(530).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									if stepsCount > 0 {
										stBadge := fmt.Sprintf("%d 步", stepsCount)
										if !zh {
											stBadge = fmt.Sprintf("%d", stepsCount)
										}
										ui.Box(c).Height(18).Padding(0, 6).Radius(999).Center().
											Background(p.RunAccent.Alpha(0.14)).Shrink(0).Children(func() {
											ui.Text(c, stBadge).FontSize(10.5).FontWeight(580).FontFeatures("tnum").TextColor(p.RunAccent).SingleLine()
										})
									}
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

							// Priority 3: Execution steps (frosted glass accordion, default collapsed once output prose exists)
							if len(info.ChildSteps) > 0 {
								stepsKey := "sub-panel-steps:" + item.Entry.ID
								stepsOpen := !hasProse
								if v != nil {
									if toggled, ok := v.expanded[stepsKey]; ok {
										stepsOpen = toggled
									}
								}
								stepsTitle := s.tr("Execution trace")
								stepsBadge := fmt.Sprintf("%d", stepsCount)
								stepsHdr := fmt.Sprintf("%s · %d", stepsTitle, stepsCount)
								if zh {
									stepsTitle = "执行步骤"
									stepsBadge = fmt.Sprintf("%d 步", stepsCount)
									stepsHdr = fmt.Sprintf("执行步骤 · %d 步", stepsCount)
								}
								ui.Column(c).FillWidth().Radius(11).Clip().
									Background(settingsGlassTint(p, 0.36, 0.24)).
									Border(1, liquidGlassBorder(p).Alpha(0.55)).Children(func() {
									toggleBtn := ui.ButtonBase(c.Key("sp-steps-toggle-"+item.Entry.ID)).Label(stepsHdr).
										FillWidth().Height(32).Padding(0, 10).Gap(6).
										AlignItems(ui.Center).Justify(ui.Start).
										Cursor(ui.CursorPointer).Transition(p.Transition)
									if toggleBtn.Hovered() {
										toggleBtn.Background(p.SurfaceHover.Alpha(0.55))
									}
									prog := toggleBtn.Animate("fold", boolToF32(stepsOpen), 150*time.Millisecond)
									toggleBtn.Children(func() {
										ui.Icon(c, kubai.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
										ui.Icon(c, kubai.ListChecks()).Size(12, 12).FontSize(12).TextColor(p.IconMuted).Shrink(0)
										ui.Text(c, stepsTitle).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
										ui.Spacer(c)
										ui.Box(c).Height(18).Padding(0, 6).Radius(999).Center().
											Background(p.Surface.Alpha(0.55)).Shrink(0).Children(func() {
											ui.Text(c, stepsBadge).FontSize(10.5).FontWeight(560).FontFeatures("tnum").
												TextColor(p.TextSubtle).SingleLine()
										})
									}).OnClick(func() {
										if v != nil {
											v.expanded[stepsKey] = !stepsOpen
										}
									})

									if stepsOpen {
										ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle.Alpha(0.50))
										ui.Box(c).FillWidth().Padding(8, 10, 10, 12).Children(func() {
											ui.Column(c).FillWidth().Gap(3).Padding(1, 0, 1, 9).
												BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle.Alpha(0.65)).Children(func() {
												for idx, st := range info.ChildSteps {
													isLastRunning := info.IsRunning && idx == len(info.ChildSteps)-1
													lbl, ic := s.formatChildStepLabel(st)
													stLow := strings.ToLower(strings.TrimSpace(st.Status))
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
														if stLow == "failed" || stLow == "error" {
															ui.Icon(c, kubai.X()).Size(11, 11).FontSize(11).TextColor(p.FailAccent).Shrink(0)
														} else if !isLastRunning && (stLow == "completed" || stLow == "done" || stLow == "success" || (!info.IsRunning && !info.IsError)) {
															ui.Icon(c, kubai.Check()).Size(11, 11).FontSize(11).TextColor(p.OkText.Alpha(0.85)).Shrink(0)
														}
													})
												}
											})
										})
									}
								})
							}

							// Priority 4: Delegated task prompt (frosted glass accordion, shown only when non-empty)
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
								ui.Column(c).FillWidth().Radius(11).Clip().
									Background(settingsGlassTint(p, 0.36, 0.24)).
									Border(1, liquidGlassBorder(p).Alpha(0.55)).Children(func() {
									pBtn := ui.ButtonBase(c.Key("sp-prompt-toggle-"+item.Entry.ID)).Label(taskHdr).
										FillWidth().Height(32).Padding(0, 10).Gap(6).
										AlignItems(ui.Center).Justify(ui.Start).
										Cursor(ui.CursorPointer).Transition(p.Transition)
									if pBtn.Hovered() {
										pBtn.Background(p.SurfaceHover.Alpha(0.55))
									}
									prog := pBtn.Animate("fold", boolToF32(promptOpen), 150*time.Millisecond)
									pBtn.Children(func() {
										ui.Icon(c, kubai.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
										ui.Icon(c, kubai.MessageSquare()).Size(12, 12).FontSize(12).TextColor(p.IconMuted).Shrink(0)
										ui.Text(c, taskHdr).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
									}).OnClick(func() {
										if v != nil {
											v.expanded[promptKey] = !promptOpen
										}
									})

									if promptOpen {
										ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle.Alpha(0.50))
										ui.Box(c).FillWidth().Padding(10, 12).Children(func() {
											ui.Text(c, info.Prompt).FontSize(12).LineHeight(1.55).TextColor(p.TextMuted).Selectable()
										})
									}
								})
							}
						})
					})
				})
				heroSnap := s.evalSubagentHeroExpand(c, panelRoot, heroCard, heroAvWrap, heroTitleEl, item.Entry.ID, reduceMotion)
				if heroSnap.InFlight {
					s.localRevealAnim(c, detailHost, "sub-detail-tab-anim", item.Entry.ID, activeIdx, detailDur, true)
					rmSt := ui.Local(detailHost, "sub-detail-tab-anim-rm-fade", func() tabContentFadeState { return tabContentFadeState{key: item.Entry.ID} })
					rmSt.key = item.Entry.ID
					if heroSnap.ReduceMotion {
						detailStage.Opacity(heroSnap.StageAlpha)
					} else {
						if specStrip != (ui.Element{}) {
							specStrip.Opacity(heroSnap.BodyAlpha)
						}
						if bodyScroll != (ui.Element{}) {
							bodyScroll.Opacity(heroSnap.BodyAlpha)
						}
					}
				} else {
					s.applyTabContentReveal(c, detailHost, detailStage, "sub-detail-tab-anim", item.Entry.ID, activeIdx, detailDur, 14, true, reduceMotion)
				}
			})
		})

		// ── 1. Floating 42px Frosted Glass Top Dock Bar (1:1 parity with workspace-dock-bar) ──
		ui.Row(c.Key("subagent-dock-bar-"+t.ID)).Absolute().Top(0).Left(0).Right(0).Height(42).Padding(0, 10, 0, 12).Gap(6).
			AlignItems(ui.Center).
			Material(shellGlassMaterial(p, chrome.TopbarBg, 0.44, 0.44, 18, bypassGlass)).
			BorderWidth(0, 0, 1, 0).BorderColor(liquidGlassBorder(p).Alpha(0.60)).Children(func() {
			emblemTint := p.Accent
			if runningSubs > 0 {
				emblemTint = p.RunAccent
			} else if errSubs > 0 {
				emblemTint = p.FailAccent
			}
			ui.Box(c).Size(22, 22).Radius(6.5).Center().Shrink(0).
				Background(emblemTint.Alpha(0.12)).Border(1, emblemTint.Alpha(0.28)).Children(func() {
				ui.Icon(c, kubai.Sparkles()).Size(12.5, 12.5).FontSize(12.5).TextColor(emblemTint).Shrink(0)
			})
			ui.Text(c, s.tr("Subagents")).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()

			if len(items) > 0 {
				ui.Box(c).Height(18).Padding(0, 6).Radius(999).Center().
					Background(settingsGlassTint(p, 0.55, 0.38)).
					Border(1, liquidGlassBorder(p).Alpha(0.55)).Shrink(0).Children(func() {
					ui.Text(c, fmt.Sprintf("%d", len(items))).FontSize(10.5).FontWeight(600).
						FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
				})
			}
			if runningSubs > 0 {
				ui.Row(c).Height(19).Padding(0, 7, 0, 5).Gap(4).Radius(999).AlignItems(ui.Center).
					Background(p.RunAccent.Alpha(0.12)).Border(1, p.RunAccent.Alpha(0.26)).Shrink(0).Children(func() {
					wsSpinnerRing(c, p, "sub-hdr-spin-"+t.ID, 10, p.RunAccent, reduceMotion)
					ui.Text(c, fmt.Sprintf("%d %s", runningSubs, s.tr("running"))).
						FontSize(10.5).FontWeight(580).TextColor(p.RunAccent).SingleLine()
				})
			} else if errSubs > 0 {
				ui.Box(c).Height(19).Padding(0, 7).Radius(999).Center().
					Background(p.FailAccent.Alpha(0.12)).Border(1, p.FailAccent.Alpha(0.26)).Shrink(0).Children(func() {
					ui.Text(c, fmt.Sprintf("%d %s", errSubs, s.tr("failed"))).
						FontSize(10.5).FontWeight(580).TextColor(p.FailAccent).SingleLine()
				})
			}

			ui.Spacer(c)

			glassIconBtn := func(key, label, tip string, ic *ui.SVG, onClick func()) ui.Element {
				b := ui.ButtonBase(c.Key(key)).Label(label).
					Size(26, 26).Radius(7.5).Center().Shrink(0).Cursor(ui.CursorPointer)
				applyGlassButtonMotion(b, p, reduceMotion, true)
				fg := p.IconMuted
				if b.Hovered() {
					b.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypassGlass)).
						Border(1, floatingDockGlassBorder(p).Alpha(0.6))
					fg = p.Text
				} else {
					b.Border(1, ui.Transparent)
				}
				b.Children(func() {
					ui.Icon(c, ic).Size(13, 13).FontSize(13).TextColor(fg)
				}).OnClick(onClick)
				if tip != "" && !b.Focused() {
					overlay.Tooltip(c, b, tip, overlay.TooltipProps{})
				}
				return b
			}

			if len(filtered) > 1 {
				prevTip := "上一个 (⌘[)"
				nextTip := "下一个 (⌘])"
				if !zh {
					prevTip = "Previous (⌘[)"
					nextTip = "Next (⌘])"
				}
				pagerBtn := func(key, tip string, ic *ui.SVG, onClick func()) {
					b := ui.ButtonBase(c.Key(key)).Label(tip).
						Size(20, 20).Radius(5.5).Center().Shrink(0).Cursor(ui.CursorPointer)
					applyGlassButtonMotion(b, p, reduceMotion, true)
					fg := p.IconMuted
					if b.Hovered() {
						b.Background(p.SurfaceHover.Alpha(0.75))
						fg = p.Text
					}
					b.Children(func() {
						ui.Icon(c, ic).Size(12, 12).FontSize(12).TextColor(fg)
					}).OnClick(onClick)
					overlay.Tooltip(c, b, tip, overlay.TooltipProps{})
				}
				ui.Row(c).Height(24).Padding(0, 2).Gap(1).Radius(7.5).AlignItems(ui.Center).
					Background(settingsGlassTint(p, 0.44, 0.30)).
					Border(1, liquidGlassBorder(p).Alpha(0.55)).Shrink(0).Children(func() {
					pagerBtn("sub-panel-prev", prevTip, kubai.ChevronLeft(), func() {
						s.cycleSubagentPanelTab(t, -1)
						navSt.lastPointerTarget = s.selectedSubagentID
					})
					ui.Text(c, fmt.Sprintf("%d/%d", activeIdx+1, len(filtered))).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).
						Padding(0, 3).SingleLine()
					pagerBtn("sub-panel-next", nextTip, kubai.ChevronRight(), func() {
						s.cycleSubagentPanelTab(t, 1)
						navSt.lastPointerTarget = s.selectedSubagentID
					})
				})
			}

			if activeIdx >= 0 && v != nil {
				locLbl := s.tr("Locate in main session")
				if zh {
					locLbl = "在主会话中定位"
				}
				activeID := filtered[activeIdx].Entry.ID
				glassIconBtn("sub-panel-locate", locLbl, locLbl, kubai.LocateFixed(), func() {
					s.locateSubagentInTimeline(t, v, activeID)
				})
			}

			closeTip := s.tr("Close") + " (Esc)"
			var closeBtn ui.Element
			closeBtn = glassIconBtn("close-subagent-panel", s.tr("Close"), closeTip, kubai.X(), func() {
				s.markSubagentPanelClosedByKeyboard(closeBtn.FocusVisible())
				s.subagentPanelOpen = false
			})
			s.consumeSubagentFocusClose(closeBtn)
		})
	})
}
