package ui

import (
	"fmt"
	"reflect"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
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

func subagentPanelAccent(p palette) style.Color {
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

type hostKephalRunSubagents struct {
	any bool
	ids map[string]bool
}

func hostKephalSubagentsByRun(entries []domain.Entry) map[string]hostKephalRunSubagents {
	var out map[string]hostKephalRunSubagents
	for _, e := range entries {
		if e.Kind == "tool" && strings.EqualFold(strings.TrimSpace(e.Title), "kephal:subagent") {
			if out == nil {
				out = make(map[string]hostKephalRunSubagents, 2)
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

func isHiddenKephalSubagentWrapper(e domain.Entry, hostRuns map[string]hostKephalRunSubagents) bool {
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
	if lower == "kephal:subagent" {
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
	} else if lowerTitle == "kephal:subagent" {
		base = "kephal:subagent"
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
	case "kephal:subagent":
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
func (s *desktop) subagentGroup(p palette, t domain.Thread, v *sessionView, items []domain.Entry) {
	if len(items) == 0 {
		return
	}
	now := ui.Current().Now()
	infos := make([]subagentInfo, len(items))
	runningCount, doneCount, errCount := 0, 0, 0
	focusID, focusPriority := items[0].ID, 0
	for i, entry := range items {
		info := s.parseSubagentEntry(entry)
		infos[i] = info
		priority := 0
		switch {
		case info.IsRunning:
			runningCount++
			priority = 2
		case info.IsError:
			errCount++
			priority = 1
		case !info.IsInterrupted:
			doneCount++
		}
		if priority > focusPriority {
			focusID, focusPriority = entry.ID, priority
		}
	}
	if len(items) == 1 {
		ui.Box().Key("sub-single-"+items[0].ID).Style(style.Width(style.Fill), style.MaxWidth(760)).Children(func() {
			s.subagentCompactRow(p, t, items[0], infos[0], now, false)
		})
		return
	}

	rx := s.rxInit()
	moreKey := "sub-more-" + items[0].ID
	hasOverflow := len(items) > 5
	baseCount := len(items)
	if hasOverflow {
		baseCount = 4
	}
	overflowExpanded := func() bool { return v.isExpanded(moreKey) }
	groupEl := ui.Column().Key("sub-group-"+items[0].ID).Style(
		style.Width(style.Fill), style.MaxWidth(760), style.Padding(5, 6), style.Gap(2), style.Radius(11), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			border := liquidGlassBorder(p).Alpha(0.60)
			if runningCount > 0 {
				border = p.RunAccent.Alpha(0.32)
			}
			return style.Of(style.Background(settingsGlassTint(p, 0.44, 0.30)), style.BorderColor(border))
		}),
	)
	groupEl.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Height(26), style.Padding(0, 4, 1, 5), style.Gap(6), style.Align(style.Center)).Children(func() {
			ui.Icon(kubai.Bot()).Style(style.FontSize(12.5), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
				switch {
				case runningCount > 0:
					return p.RunAccent
				case errCount > 0:
					return p.FailAccent
				default:
					return p.IconMuted
				}
			})))
			ui.Text(s.trPairSig(fmt.Sprintf("%d subagents", len(items)), fmt.Sprintf("%d 个子智能体", len(items)))).
				Style(style.FontSize(12), style.FontWeight(600), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
			renderCount := func(n int, label string, fg func() style.Color) {
				if n > 0 {
					translated := s.trSig(label)
					ui.Text(func() string { return fmt.Sprintf("· %d %s", n, translated()) }).
						Style(style.FontSize(11), style.TextColor(fg), style.SingleLine(true))
				}
			}
			renderCount(runningCount, "running", s.palColor(func(p palette) style.Color { return p.RunAccent }))
			renderCount(doneCount, "completed", s.palColor(func(p palette) style.Color { return p.OkText }))
			renderCount(errCount, "failed", s.palColor(func(p palette) style.Color { return p.FailAccent }))
			ui.Spacer()

			panelBtn := ui.ButtonBase().Key("sub-open-panel-"+items[0].ID).
				Label(s.trSig("Toggle subagents panel")).Expanded(rx.subagentPanelOpen.Get).
				Style(style.Height(22), style.Padding(0, 7), style.Gap(4), style.Radius(6), style.Align(style.Center),
					style.NoShrink(true), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
						if rx.subagentPanelOpen.Get() {
							return style.Of(p.TransitionAttr, style.Background(subagentPanelAccent(p).Alpha(0.11)))
						}
						return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover)))
					}))
			panelFg := s.palColor(func(p palette) style.Color {
				if rx.subagentPanelOpen.Get() {
					return subagentPanelAccent(p)
				}
				return p.TextMuted
			})
			panelBtn.Children(func() {
				ui.Text(s.trPairSig("Open side panel", "侧栏查看")).Style(style.FontSize(11), style.FontWeight(540), style.TextColor(panelFg), style.SingleLine(true))
				ui.Icon(kubai.PanelRightOpen()).Style(style.FontSize(11), style.TextColor(panelFg), style.NoShrink(true))
			}).OnClick(func() {
				if rx.subagentPanelOpen.Peek() {
					s.setSubagentPanelOpen(false)
					return
				}
				s.setSubagentFilterAgent("")
				s.setSelectedSubagentID(focusID)
				s.setSubagentPanelOpen(true)
			})
		})

		for i := 0; i < baseCount; i++ {
			s.subagentCompactRow(p, t, items[i], infos[i], now, true)
		}
		if hasOverflow {
			overProg := s.animatedDisclosure(moreKey+"-body", overflowExpanded, s.reduceMotion, func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
					for i := baseCount; i < len(items); i++ {
						s.subagentCompactRow(p, t, items[i], infos[i], now, true)
					}
				})
			})
			moreLabel, collapseLabel := s.trSig("Show %d more subagents"), s.trSig("Collapse subagents")
			toggleLabel := func() string {
				if overflowExpanded() {
					return collapseLabel()
				}
				return fmt.Sprintf(moreLabel(), len(items)-baseCount)
			}
			ui.ButtonBase().Key(moreKey).Label(toggleLabel).Expanded(overflowExpanded).Style(
				style.Height(26), style.Padding(0, 7), style.Gap(5), style.Radius(6), style.AlignSelf(style.Start),
				style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover)))
				}),
			).OnClick(func() { v.toggleExpanded(moreKey) }).Children(func() {
				ui.Icon(kubai.ChevronDown()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.NoShrink(true),
					ui.LivePose(func() style.Transform { return style.Transform{Rotate: 180 * overProg.Get()} }))
				ui.Text(toggleLabel).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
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
func (s *desktop) subagentCompactRow(p palette, t domain.Thread, item domain.Entry, info subagentInfo, now time.Time, inGroup bool) {
	rx := s.rxInit()
	execAgent := inferSubagentExecutor(info, t.Runtime)
	viewing := ui.NewMemo(func() bool { return rx.subagentPanelOpen.Get() && rx.selectedSubagentID.Get() == item.ID })
	clock := liveClockSignal(info.IsRunning, 250*time.Millisecond)
	duration := func() time.Duration {
		if info.IsRunning {
			return entryDuration(item, clock.Get(), true)
		}
		return entryDuration(item, now, false)
	}
	v := s.sessions[t.ID]
	snapKey := "sub/" + item.ID
	runLblText := s.tr("Running")
	settleAnim, settle := s.stepSettleState(v, snapKey, info.IsRunning, func() liveStepSnapshot {
		return liveStepSnapshot{
			hadDuration:   entryDuration(item, now, true) >= time.Second,
			subRunningLbl: runLblText,
			hadShimmer:    true,
		}
	})
	if info.IsRunning {
		recordLiveStepDurationSeen(v, snapKey, duration)
	}
	panelAcc := s.palColor(subagentPanelAccent)
	displayName := subagentDisplayName(info)
	shortRole := subagentShortPath(info)
	snippet := func() string {
		_ = rx.language.Get()
		return s.subagentCompactSnippet(info)
	}

	rowBtn := ui.ButtonBase().Key("sub-grow-"+item.ID).Label(displayName).
		Style(style.Width(style.Fill), style.MinHeight(30), style.Padding(3, 8, 3, 7), style.Gap(7),
			style.Radius(7), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
			s.palStyle(func(p palette) style.Attr {
				if viewing.Get() {
					acc := subagentPanelAccent(p)
					return style.Of(p.TransitionAttr, style.Background(acc.Alpha(0.10)), style.BorderColor(acc.Alpha(0.28)), style.BorderWidth(1))
				}
				hover := style.Hover(style.Background(p.SurfaceHover.Alpha(0.70)))
				if inGroup {
					return style.Of(p.TransitionAttr, hover)
				}
				bg := p.PanelOpaque.Alpha(0.50)
				if p.Dark {
					bg = p.Surface.Alpha(0.38)
				}
				return style.Of(p.TransitionAttr, hover, style.Background(bg), style.BorderColor(p.BorderSubtle), style.BorderWidth(1))
			}))
	ui.Watch(rx.subagentPanelOpen.Get, func(open, _ bool) {
		s.syncSubagentPanelOpenState(open)
		if !open {
			s.consumeSubagentRestoreRow(item.ID, rowBtn)
		}
	})
	s.trackSubagentTimelineRow(t.ID, item.ID, rowBtn)

	var avWrap, titleEl ui.Element
	rowBtn.Children(func() {
		avWrap = ui.Box().Style(style.NoShrink(true)).Children(func() {
			v1SubagentAvatarSettling(s.pal, "sub-g-av-"+item.ID, execAgent, info, 19, s.reduceMotion, settle)
		})

		titleEl = ui.Text(displayName).Style(style.FontSize(12.5), style.FontWeight(590), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(210), style.NoShrink(true))

		if shortRole != "" {
			ui.Text(truncateInline(shortRole, 22)).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.Ellipsis("…"), style.NoShrink(true))
		} else if modelMeta := formatSubagentModelDisplay(info); modelMeta != "" || info.Effort != "" {
			if info.Effort != "" {
				if modelMeta != "" {
					modelMeta += " · " + info.Effort
				} else {
					modelMeta = info.Effort
				}
			}
			ui.Text(truncateInline(modelMeta, 26)).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.Ellipsis("…"), style.NoShrink(true))
		}

		ui.Show(func() bool { return snippet() != "" }, func() {
			ui.Text(snippet).Style(style.FontSize(12), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
				style.TextColor(s.palColor(func(p palette) style.Color {
					if info.IsError {
						return p.FailAccent
					}
					return p.TextMuted
				})))
		}, func() { ui.Spacer() })

		ui.Row().Style(style.Align(style.Center), style.Gap(6), style.NoShrink(true)).Children(func() {
			steps := max(info.ChildCount, len(info.ChildSteps))
			if steps > 0 {
				en, zh := fmt.Sprintf("%d steps", steps), fmt.Sprintf("%d 步", steps)
				if info.IsRunning {
					en, zh = fmt.Sprintf("step %d", steps), fmt.Sprintf("第 %d 步", steps)
				}
				ui.Text(s.trPairSig(en, zh)).Style(style.FontSize(11), style.FontFeatures("tnum"), style.SingleLine(true),
					style.TextColor(s.palColor(func(p palette) style.Color {
						if info.IsRunning {
							return p.RunAccent
						}
						if settle != nil {
							return p.RunAccent.Mix(p.TextSubtle, traceSegmentEase(settle.Get()))
						}
						return p.TextSubtle
					})))

			}

			revealAttr := settleMetaRevealStyle(settle)
			switch {
			case info.IsRunning:
				runEl := liveText("sub-run-lbl-"+item.ID, s.trSig("Running"), true, s.reduceMotion).
					Style(style.FontSize(11), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.RunAccent })), style.SingleLine(true), style.NoShrink(true))
				if v != nil {
					ui.Watch(runEl.Size().Get, func(sz, _ ui.Size) {
						if sz.Width > 0 {
							if snap, ok := v.liveStepSnap[snapKey]; ok && snap.subRunningLbl == runLblText {
								snap.subRunningW = sz.Width
								v.liveStepSnap[snapKey] = snap
							}
						}
					})
				}
			default:
				if settle != nil && settleAnim != nil && settleAnim.snap.subRunningLbl != "" {
					fromW := settleAnim.snap.subRunningW
					if fromW <= 0 {
						fromW = estimateStepVerbWidth(settleAnim.snap.subRunningLbl)
					}
					width := func() float32 { return fromW * (1 - traceSegmentEase(settle.Get())) }
					ui.Show(func() bool { return settle.Get() < 0.999 && width() > 0.25 }, func() {
						ui.Row().Key("sub-run-exit-"+item.ID).Style(
							style.Width(width), style.Height(16), style.Overflow(style.Clip),
							style.Align(style.Center), style.Justify(style.Start), style.NoShrink(true),
							ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(settle.Get()*2.2)) }),
						).IgnoreInput(true).Children(func() {
							ui.Text(settleAnim.snap.subRunningLbl).Style(style.FontSize(11), style.FontWeight(580),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.RunAccent })), style.SingleLine(true), style.NoShrink(true))
						})
					})
				}
				switch {
				case info.IsError:
					ui.Text(s.trSig("Failed")).Style(style.FontSize(11), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.FailAccent })), style.SingleLine(true), revealAttr)
				case info.IsInterrupted:
					ui.Text(s.trSig("Stopped")).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), revealAttr)
				case duration() < time.Second && steps == 0:
					ui.Text(s.trSig("Done")).Style(style.FontSize(11), style.FontWeight(540), style.TextColor(s.palColor(func(p palette) style.Color { return p.OkText })), style.SingleLine(true), revealAttr)
				}
			}

			ui.Show(func() bool { return duration() >= time.Second }, func() {
				durAttr := style.Attr{}
				if settle != nil && settleAnim != nil && !settleAnim.snap.hadDuration {
					durAttr = revealAttr
				}
				ui.Text(func() string {
					_ = rx.language.Get()
					return fmtTraceDur(duration(), s.isZH())
				}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.SingleLine(true),
					style.TextColor(s.palColor(func(p palette) style.Color {
						if info.IsRunning {
							return p.RunAccent
						}
						if settle != nil && settleAnim != nil && settleAnim.snap.hadDuration {
							return p.RunAccent.Mix(p.TextSubtle, traceSegmentEase(settle.Get()))
						}
						return p.TextSubtle
					})), durAttr)
			})
			ui.Show(viewing.Get, func() {
				ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(panelAcc), style.NoShrink(true))
					ui.Text(s.trPairSig("Viewing", "查看中")).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(panelAcc), style.SingleLine(true))
				})
			}, func() {
				ui.Icon(kubai.ChevronRight()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
			})
		})
	}).OnClick(func() {
		s.recordSubagentCardOrigin(item.ID, rowBtn.Bounds(), avWrap.Bounds(), titleEl.Bounds(), rowBtn.FocusVisible())
		if filter := rx.subagentFilterAgent.Peek(); filter != "" && filter != execAgent {
			s.setSubagentFilterAgent("")
		}
		s.setSelectedSubagentID(item.ID)
		s.setSubagentPanelOpen(true)
	})

	overlay.Tooltip(rowBtn, func() string {
		_ = rx.language.Get()
		return s.subagentRowTooltip(t, execAgent, info)
	}, overlay.TooltipProps{})
}

func (s *desktop) subagentTargetsSection(p palette, t domain.Thread, entryID string, targets []subagentTargetState) {
	hdr := s.trSig("Subagent states")
	cardBg := s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.36, 0.24) })
	cardBd := s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.65) })
	ui.Column().Style(style.Width(style.Fill), style.Gap(6)).Children(func() {
		ui.Text(func() string { return fmt.Sprintf("%s · %d", hdr(), len(targets)) }).Style(style.FontSize(11), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
		ui.Column().Style(style.Width(style.Fill), style.Gap(6)).Children(func() {
			for i, tg := range targets {
				_, tone := s.subagentTargetStatusLabel(tg.Status)
				label := func() string {
					_ = s.rxInit().language.Get()
					lbl, _ := s.subagentTargetStatusLabel(tg.Status)
					return lbl
				}
				colors := ui.NewMemo(func() [3]style.Color {
					p := s.pal()
					var accent style.Color
					switch tone {
					case "running":
						accent = p.RunAccent
					case "completed":
						accent = p.OkText
					case "failed":
						accent = p.FailAccent
					case "interrupted":
						accent = p.Warning
					default:
						return [3]style.Color{p.TextSubtle, p.TextMuted, p.SurfaceHover}
					}
					return [3]style.Color{accent, accent, accent.Alpha(0.12)}
				})
				ui.Column().Key(fmt.Sprintf("sub-tg-%s-%d", entryID, i)).Style(style.Width(style.Fill), style.Padding(8, 10), style.Gap(5), style.Radius(9), style.Background(cardBg), style.BorderWidth(1), style.BorderColor(cardBd)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
						ui.Box().Style(style.Width(6), style.Height(6)).Style(style.Radius(999), style.Background(func() style.Color { return colors.Get()[0] }), style.NoShrink(true))
						ui.Text("#"+shortAgentRef(tg.ID)).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true)).Selectable()
						ui.Spacer()
						ui.Box().Style(style.Height(18), style.Padding(0, 6), style.Radius(999), style.Align(style.Center), style.Justify(style.Center), style.Background(func() style.Color { return colors.Get()[2] }), style.NoShrink(true)).Children(func() {
							ui.Text(label).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(func() style.Color { return colors.Get()[1] }), style.SingleLine(true))
						})
					})
					if tg.Message != "" {
						s.chatMarkdown(t, fmt.Sprintf("sub-tg-md-%s-%d", entryID, i), tg.Message, lmarkdown.MarkdownProps{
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

// taskTimelineCard renders Kephal's delegated task / handoff trace item as a flat
// borderless left-rail block (no card box).
func (s *desktop) taskTimelineCard(p palette, t domain.Thread, e domain.Entry) {
	stLower := strings.ToLower(strings.TrimSpace(e.Status))
	statusLabel := e.Status
	switch stLower {
	case "task_request":
		statusLabel = "Delegated"
	case "task_ready", "ready_for_acceptance":
		statusLabel = "Ready for acceptance"
	case "task_accepted", "accepted", "completed":
		statusLabel = "Accepted"
	case "task_blocked", "blocked", "needs_reconcile":
		statusLabel = "Blocked"
	case "task_note":
		statusLabel = "Task note"
	}
	colors := ui.NewMemo(func() [3]style.Color {
		p := s.pal()
		switch stLower {
		case "task_request", "implementing", "verifying", "reviewing":
			return [3]style.Color{p.Accent.Alpha(0.65), p.Accent, p.Accent}
		case "task_ready", "ready_for_acceptance", "task_accepted", "accepted", "completed":
			return [3]style.Color{p.Success.Alpha(0.70), p.Success, p.Success}
		case "task_blocked", "blocked", "needs_reconcile":
			return [3]style.Color{p.Warning.Alpha(0.75), p.Warning, p.Warning}
		case "task_note":
			return [3]style.Color{p.BorderSubtle, p.Accent, p.Info}
		default:
			return [3]style.Color{p.Accent.Alpha(0.65), p.Accent, p.Info}
		}
	})

	matchedTask, hasTask := s.findTaskForEntry(t, e)
	var workerThread domain.Thread
	hasWorker := false
	if hasTask {
		if w, ok := s.thread(matchedTask.WorkerThreadID); ok && w.ID != t.ID {
			workerThread = w
			hasWorker = true
		}
	}

	ui.Column().Key("task-card-"+e.ID).Style(style.Width(style.Fill), style.MaxWidth(760), style.Margin(2, 0, 4, 4), style.Padding(3, 0, 3, 12), style.Gap(5), style.BorderColor(func() style.Color { return colors.Get()[0] }), style.BorderWidth(0, 0, 0, 1.5)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Icon(kubai.GitPullRequest()).Style(style.Width(13.5), style.Height(13.5)).Style(style.FontSize(13.5), style.TextColor(func() style.Color { return colors.Get()[1] }), style.NoShrink(true))
			ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Align(style.Center), style.Gap(6)).Children(func() {
				ui.Text(e.Title).Style(style.FontSize(13), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
				if hasWorker && workerThread.Runtime != "" {
					ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						runtimeLogo(workerThread.Runtime, 11)
						ui.Text(runtimeName(workerThread.Runtime)).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
					})
				}
			})
			if statusLabel != "" {
				ui.Text(s.trSig(statusLabel)).Style(style.FontSize(11), style.FontWeight(560), style.TextColor(func() style.Color { return colors.Get()[2] }), style.SingleLine(true), style.NoShrink(true))
			}
			if hasWorker {
				openBtn := ui.ButtonBase().Key("task-open-worker-"+e.ID).Label(s.trSig("Open worker")).
					Style(style.Height(22), style.Padding(0, 6), style.Gap(4), style.Radius(5), style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer)).Style(s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }))
				openBtn.Style(s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }))
				openBtn.Children(func() {
					ui.Text(s.trSig("Open worker")).Style(style.FontSize(11), style.FontWeight(520), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
					ui.Icon(kubai.ChevronRight()).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
				}).OnClick(func() { s.selectThread(workerThread) })
			}
		})

		if strings.TrimSpace(e.Text) != "" {
			ui.Box().Style(style.Width(style.Fill), style.Padding(0, 0, 0, 22)).Children(func() {
				s.chatMarkdown(t, "task-md-"+e.ID, e.Text, lmarkdown.MarkdownProps{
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
	mountedRows     map[string]ui.Element
	locateEntry     string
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
	previous := idx
	idx = &sessionSubagentIndex{historyRevision: v.historyRevision}
	if previous != nil {
		idx.mountedRows, idx.locateEntry = previous.mountedRows, previous.locateEntry
	}
	hosts := hostKephalSubagentsByRun(v.history)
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
		if !isHiddenKephalSubagentWrapper(*e, hosts) {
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
	rx := s.rxInit()
	items = filterSubagentPanelItems(items, rx.subagentFilterAgent.Peek())
	if len(items) <= 1 {
		return
	}
	cur := max(0, subagentPanelItemIndex(items, rx.selectedSubagentID.Peek()))
	next := (cur + delta + len(items)) % len(items)
	s.setSelectedSubagentID(items[next].Entry.ID)
}

func filterSubagentPanelItems(items []subagentPanelItem, executor string) []subagentPanelItem {
	if executor == "" {
		return items
	}
	var filtered []subagentPanelItem
	for _, item := range items {
		if item.Spec.Executor == executor {
			filtered = append(filtered, item)
		}
	}
	if len(filtered) == 0 {
		return items
	}
	return filtered
}

func subagentPanelItemIndex(items []subagentPanelItem, id string) int {
	for i, item := range items {
		if item.Entry.ID == id {
			return i
		}
	}
	return -1
}

func (s *desktop) trackSubagentTimelineRow(threadID, entryID string, row ui.Element) {
	v := s.session(threadID)
	idx := s.subagentIndex(v)
	if idx.mountedRows == nil {
		idx.mountedRows = make(map[string]ui.Element)
	}
	rows := idx.mountedRows
	rows[entryID] = row
	ui.OnCleanup(func() {
		if rows[entryID] == row {
			delete(rows, entryID)
		}
	})
	ui.Watch(row.Size().Get, func(sz, _ ui.Size) {
		if sz.Height > 0 && v.subagents.locateEntry == entryID {
			v.subagents.locateEntry = ""
			row.ScrollIntoView(ui.ScrollIntoViewOptions{Align: style.Center})
		}
	})
}

func (s *desktop) locateSubagentInTimeline(t domain.Thread, v *sessionView, entryID string) {
	if v == nil || entryID == "" {
		return
	}
	idx := s.subagentIndex(v)
	if row := idx.mountedRows[entryID]; row.Valid() {
		row.ScrollIntoView(ui.ScrollIntoViewOptions{Align: style.Center})
		return
	}
	var find func(timelineRow) ([]string, bool)
	find = func(row timelineRow) ([]string, bool) {
		if row.entry.ID == entryID {
			return nil, true
		}
		for i, tool := range row.tools {
			if tool.ID == entryID {
				if row.kind == timelineRowSubagentGroup && len(row.tools) > 5 && i >= 4 {
					return []string{"sub-more-" + row.tools[0].ID}, true
				}
				return nil, true
			}
		}
		for _, child := range row.folded {
			if keys, ok := find(child); ok {
				return append(keys, row.key), true
			}
		}
		return nil, false
	}
	rows := s.timelineListRows(t.ID, v)
	for i, row := range rows {
		var keys []string
		var found bool
		if row.model != nil {
			keys, found = find(*row.model)
		} else {
			for _, item := range row.items {
				if keys, found = find(item); found {
					break
				}
			}
		}
		if !found {
			continue
		}
		idx.locateEntry = entryID
		for _, key := range keys {
			v.setExpanded(key, true)
		}
		// A mounted row centers itself once it has bounds. Scroll toward
		// its enclosing timeline row to bring virtualized rows into range.
		if v.timelineScroll != nil && !idx.mountedRows[entryID].Valid() {
			y := ui.Untrack(v.timelineScroll.MaxY) * float32(i) / float32(max(1, len(rows)-1))
			v.timelineScroll.ScrollTo(0, y)
		}
		return
	}
}

// subagentPanel mounts the side panel for the currently selected thread.
func (s *desktop) subagentPanel(compactDrawer bool) {
	rx := s.rxInit()
	ui.Watch(rx.subagentPanelOpen.Get, func(open, _ bool) { s.syncSubagentPanelOpenState(open) })
	type threadKey struct{ id, runtime, worktree string }
	ui.DynamicOn(func() threadKey {
		_ = rx.selected.Get()
		_ = rx.threads.Get()
		t, _ := s.currentReactive()
		return threadKey{t.ID, t.Runtime, t.Worktree}
	}, func(key threadKey) {
		if key.id == "" {
			return
		}
		t := ui.Untrack(func() domain.Thread {
			t, _ := s.currentReactive()
			return t
		})
		s.renderSubagentPanel(t, s.session(t.ID), compactDrawer)
	})
}

type subagentTab struct {
	id, name, executor string
	count              int
}

type subagentTabStatus struct {
	status      satStatus
	interrupted bool
}

var subagentFilterExecutors = [...]string{"codex", "claude", "agy", "pi", "dim", "opencode"}

func (s *desktop) renderSubagentPanel(t domain.Thread, v *sessionView, compactDrawer bool) {
	rx, vrx := s.rxInit(), v.rxInit()
	items := ui.NewMemoFunc(func() []subagentPanelItem {
		_ = vrx.subagentsRev.Get()
		_ = vrx.historyRev.Get()
		_ = rx.runsRev.Get()
		_ = rx.language.Get()
		_ = rx.selectedSubagentID.Get()
		items, _ := s.threadSubagents(t)
		return items
	}, func(a, b []subagentPanelItem) bool { return reflect.DeepEqual(a, b) })
	filtered := ui.NewMemoFunc(func() []subagentPanelItem {
		return filterSubagentPanelItems(items.Get(), rx.subagentFilterAgent.Get())
	}, func(a, b []subagentPanelItem) bool { return reflect.DeepEqual(a, b) })
	activeIndex := ui.NewMemo(func() int {
		values := filtered.Get()
		if len(values) == 0 {
			return -1
		}
		return max(0, subagentPanelItemIndex(values, rx.selectedSubagentID.Get()))
	})
	activeItem := ui.NewMemoFunc(func() subagentPanelItem {
		if idx := activeIndex.Get(); idx >= 0 {
			return filtered.Get()[idx]
		}
		return subagentPanelItem{}
	}, func(a, b subagentPanelItem) bool { return reflect.DeepEqual(a, b) })
	activeID := func() string { return activeItem.Get().Entry.ID }
	ui.Watch(activeID, func(id, _ string) {
		if id != "" && id != rx.selectedSubagentID.Peek() {
			s.setSelectedSubagentID(id)
		}
	})
	type counts struct {
		total, running, failed int
		executors              [len(subagentFilterExecutors)]int
	}
	totals := ui.NewMemo(func() counts {
		values := items.Get()
		n := counts{total: len(values)}
		for _, item := range values {
			if item.Info.IsRunning {
				n.running++
			} else if item.Info.IsError {
				n.failed++
			}
			for i, id := range subagentFilterExecutors {
				if item.Spec.Executor == id {
					n.executors[i]++
					break
				}
			}
		}
		return n
	})
	ui.Watch(func() string {
		filter := rx.subagentFilterAgent.Get()
		if filter != "" && subagentPanelItemIndexForExecutor(items.Get(), filter) < 0 {
			return filter
		}
		return ""
	}, func(stale, _ string) {
		if stale != "" {
			s.setSubagentFilterAgent("")
		}
	})
	tabs := ui.NewMemoFunc(func() []subagentTab {
		values := filtered.Get()
		keys := make([]subagentTab, len(values))
		for i, item := range values {
			keys[i] = subagentTab{id: item.Entry.ID, name: subagentDisplayName(item.Info), executor: item.Spec.Executor}
		}
		return keys
	}, slices.Equal)

	panelRoot := ui.Box().Key("subagent-panel-"+t.ID).
		Style(style.Width(style.Fill), style.Height(style.Fill), style.Grow(1), style.MinWidth(0), style.MinHeight(0))
	lastPointerTarget := ""
	panelRoot.Children(func() {
		ui.Column().Key("sub-panel-body-"+t.ID).
			Style(style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Padding(42, 0, 0, 0)).
			Children(func() {
				ui.Show(func() bool { return totals.Get().total > 0 }, func() {
					type filterCounts struct {
						total     int
						executors [len(subagentFilterExecutors)]int
					}
					ui.DynamicOn(func() filterCounts {
						n := totals.Get()
						return filterCounts{n.total, n.executors}
					}, func(n filterCounts) {
						if n.total < 6 {
							return
						}
						keys := []subagentTab{{count: n.total}}
						for i, id := range subagentFilterExecutors {
							if n.executors[i] > 0 {
								keys = append(keys, subagentTab{id: id, name: orbAgentShortName(id), executor: id, count: n.executors[i]})
							}
						}
						s.subagentPanelTabs("sub-filter-"+t.ID, keys, rx.subagentFilterAgent.Get, nil, nil, s.setSubagentFilterAgent)
					})
					ui.Dynamic(func() {
						keys := tabs.Get()
						if len(keys) > 1 {
							state := func(id string) subagentTabStatus {
								for _, item := range filtered.Get() {
									if item.Entry.ID == id {
										return subagentTabStatus{item.Spec.Status, item.Info.IsInterrupted}
									}
								}
								return subagentTabStatus{}
							}
							s.subagentPanelTabs("sub-tabs-"+t.ID, keys, activeID, state,
								func() bool { return activeID() != lastPointerTarget },
								func(id string) {
									lastPointerTarget = id
									s.setSelectedSubagentID(id)
								})
						}
					})
					ui.Box().Key("sub-detail-host-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip)).
						Children(func() {
							reveal := s.localRevealAnim("sub-detail-"+t.ID, activeID, activeIndex.Get, 190*time.Millisecond, s.reduceMotion)
							ui.DynamicOn(activeID, func(id string) {
								if id == "" {
									return
								}
								scroll := ui.NewScrollState()
								ui.Dynamic(func() {
									item := activeItem.Get()
									_ = rx.language.Get()
									if item.Entry.ID == id {
										padding := float32(10)
										if compactDrawer || len(tabs.Get()) > 1 || totals.Get().total >= 6 {
											padding = 8
										}
										s.subagentPanelDetail(panelRoot, t, v, item, padding, scroll, reveal)
									}
								})
							})
						})
				}, func() {
					ui.DynamicOn(rx.language.Get, func(_ string) {
						s.wsEmptyState(s.palPeek(), "sub-panel-empty-"+t.ID, kubai.Sparkles(), s.tr("No active subagents"),
							s.trPair("Delegated subagent results and execution traces will appear here.", "当主代理启动或委派子智能体后，结果与执行轨迹会在此呈现。"), "", nil)
					})
				})
			})

		dock := ui.Row().Key("subagent-dock-bar-"+t.ID).
			Style(style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0), style.Height(42),
				style.Padding(0, 10, 0, 12), style.Gap(6), style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
				style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.60) }))).
			MaterialFunc(func() ui.Material {
				p := s.pal()
				return shellGlassMaterial(p, resolveAtelierChrome(p).TopbarBg, 0.44, 0.44, 18, s.stageAnimActive())
			})
		dock.Children(func() {
			accent := s.palColor(func(p palette) style.Color {
				n := totals.Get()
				if n.running > 0 {
					return p.RunAccent
				}
				if n.failed > 0 {
					return p.FailAccent
				}
				return p.Accent
			})
			ui.Box().Style(style.Width(22), style.Height(22), style.Radius(6.5), style.Align(style.Center),
				style.Justify(style.Center), style.NoShrink(true), style.BorderWidth(1),
				style.Background(func() style.Color { return accent().Alpha(0.12) }),
				style.BorderColor(func() style.Color { return accent().Alpha(0.28) }),
			).Children(func() {
				ui.Icon(kubai.Sparkles()).Style(style.FontSize(12.5), style.TextColor(accent), style.NoShrink(true))
			})
			ui.Text(s.trSig("Subagents")).Style(style.FontSize(12.5), style.FontWeight(620), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
			ui.Show(func() bool { return totals.Get().total > 0 }, func() {
				ui.Box().Style(style.Height(18), style.Padding(0, 6), style.Radius(999), style.Align(style.Center),
					style.Justify(style.Center), style.BorderWidth(1), style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.55, 0.38) })),
					style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.55) })),
				).Children(func() {
					ui.Text(func() string { return fmt.Sprint(totals.Get().total) }).Style(style.FontSize(10.5), style.FontWeight(600),
						style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
				})
			})
			ui.Show(func() bool { n := totals.Get(); return n.running > 0 || n.failed > 0 }, func() {
				running, failed := s.trSig("running"), s.trSig("failed")
				ui.Row().Style(style.Height(19), style.Padding(0, 7), style.Gap(4), style.Radius(999), style.Align(style.Center),
					style.NoShrink(true), style.BorderWidth(1), style.Background(func() style.Color { return accent().Alpha(0.12) }),
					style.BorderColor(func() style.Color { return accent().Alpha(0.26) }),
				).Children(func() {
					ui.Show(func() bool { return totals.Get().running > 0 }, func() {
						paintSpinningIcon("sub-hdr-spin-"+t.ID, kubai.Loader(), 10, 9, accent, 850*time.Millisecond, s.reduceMotion)
					})
					ui.Text(func() string {
						n := totals.Get()
						if n.running > 0 {
							return fmt.Sprintf("%d %s", n.running, running())
						}
						return fmt.Sprintf("%d %s", n.failed, failed())
					}).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(accent), style.SingleLine(true))
				})
			})
			ui.Spacer()

			ui.Show(func() bool { return len(filtered.Get()) > 1 }, func() {
				ui.Row().Style(style.Height(24), style.Padding(0, 2), style.Gap(1), style.Radius(7.5), style.Align(style.Center),
					style.BorderWidth(1), style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.44, 0.30) })),
					style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.55) })),
				).Children(func() {
					cycle := func(delta int) {
						values := filtered.Peek()
						i := (max(0, activeIndex.Peek()) + delta + len(values)) % len(values)
						lastPointerTarget = values[i].Entry.ID
						s.setSelectedSubagentID(lastPointerTarget)
					}
					s.subagentPanelButton("sub-panel-prev", s.trPairSig("Previous (⌘[)", "上一个 (⌘[)"), kubai.ChevronLeft(), 20,
						func(ui.Element) { cycle(-1) })
					ui.Text(func() string { return fmt.Sprintf("%d/%d", activeIndex.Get()+1, len(filtered.Get())) }).
						Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.Padding(0, 3), style.SingleLine(true))
					s.subagentPanelButton("sub-panel-next", s.trPairSig("Next (⌘])", "下一个 (⌘])"), kubai.ChevronRight(), 20,
						func(ui.Element) { cycle(1) })
				})
			})
			ui.Show(func() bool { return activeID() != "" }, func() {
				s.subagentPanelButton("sub-panel-locate", s.trPairSig("Locate in main session", "在主会话中定位"), kubai.LocateFixed(), 26,
					func(ui.Element) { s.locateSubagentInTimeline(t, v, activeItem.Peek().Entry.ID) })
			})
			closeBtn := s.subagentPanelButton("close-subagent-panel", s.trSig("Close"), kubai.X(), 26, func(b ui.Element) {
				s.markSubagentPanelClosedByKeyboard(b.FocusVisible())
				s.setSubagentPanelOpen(false)
			})
			ui.Watch(s.subagentExpandStore().originSeq.Get, func(_, _ uint64) {
				s.consumeSubagentFocusClose(closeBtn)
			})
		})
	})
}

func subagentPanelItemIndexForExecutor(items []subagentPanelItem, executor string) int {
	for i, item := range items {
		if item.Spec.Executor == executor {
			return i
		}
	}
	return -1
}

func (s *desktop) subagentPanelButton(key string, label func() string, icon *ui.SVG, size float32, onClick func(ui.Element)) ui.Element {
	b := ui.ButtonBase().Key(key).Label(label).Group().Style(style.Width(size), style.Height(size), style.Radius(7.5),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		s.palStyle(func(p palette) style.Attr {
			attrs := style.Hover(style.Background(p.SurfaceHover.Alpha(0.75)), style.BorderColor(floatingDockGlassBorder(p).Alpha(0.60)), style.BorderWidth(1))
			if s.reduceMotion() {
				return attrs
			}
			return style.Of(attrs, p.TransitionAttr, style.Pressed(style.Pose(style.Transform{Scale: 0.92})))
		}))
	b.Children(func() {
		ui.Icon(icon).Style(style.FontSize(13), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.TextColor(p.IconMuted), style.GroupHover(style.TextColor(p.Text)))
		}))
	}).OnClick(func() { onClick(b) })
	overlay.Tooltip(b, label, overlay.TooltipProps{})
	return b
}

func (s *desktop) subagentPanelTabs(key string, tabs []subagentTab, activeKey func() string,
	tabStatus func(string) subagentTabStatus, keyboard func() bool, selectTab func(string),
) {
	filter := tabStatus == nil
	tabPrefix := "sub-tab-"
	if filter {
		tabPrefix = "sub-filter-"
	}
	ui.ScrollView().Key(key+"/scroll").Scrollbars(false).
		Style(style.Direction(style.Horizontal), style.Overflow(style.ScrollX), style.Width(style.Fill), style.NoShrink(true)).
		Children(func() {
			track := ui.Row().Key(key).Style(style.Padding(8, 14, 6, 14), style.Gap(5), style.Align(style.Center), style.NoShrink(true))
			gliding := ui.NewSignal(false)
			var pills []elasticPillItem
			paint := func(pt *ui.Painter, r ui.Rect, alpha float32) {
				p := s.palPeek()
				radius, border := float32(8.5), floatingDockGlassBorder(p)
				if filter {
					radius = 999
					tint := p.Accent
					if id := ui.Untrack(activeKey); id != "" {
						tint = agentColors(id, p.Dark).Acc
					}
					border = tint.Alpha(0.45)
				}
				paintLiquidElasticPill(pt, p, r, radius, border, floatingDockGlassShadow(p), 6, ui.Untrack(s.stageAnimActive), alpha)
			}
			ui.Effect(func() {
				_ = s.pal()
				_ = s.stageAnimActive()
				track.Repaint()
			})
			allLabel := s.trSig("All")
			track.Children(func() {
				for _, tab := range tabs {
					active := func() bool { return activeKey() == tab.id }
					label := func() string {
						if filter && tab.id == "" {
							return allLabel()
						}
						return tab.name
					}
					caption := func() string {
						if filter {
							return fmt.Sprintf("%s %d", label(), tab.count)
						}
						return truncateInline(tab.name, 18)
					}
					height, radius := float32(28), float32(8.5)
					if filter {
						height, radius = 24, 999
					}
					b := ui.ButtonBase().Key(tabPrefix+tab.id).Label(label).AccessSelected(active).Group().
						Style(style.Height(height), style.Padding(0, 9, 0, 7), style.Gap(5.5), style.Radius(radius), style.Align(style.Center),
							style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1), style.BorderColor(style.Transparent),
							s.palStyle(func(p palette) style.Attr {
								if active() {
									return p.TransitionAttr
								}
								attr := style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.60))))
								if filter {
									return style.Of(attr, style.Background(settingsGlassTint(p, 0.36, 0.22)))
								}
								return attr
							}))
					pills = append(pills, elasticPillItem{Key: tab.id, El: b})
					paintElasticPillFallbackReactive(b, active, gliding.Get, 0, paint)
					b.Children(func() {
						if tab.executor != "" {
							if filter {
								runtimeLogoTinted(tab.executor, 11, func() style.Color { return agentColors(tab.executor, s.pal().Dark).LogoMono })
							} else {
								runtimeLogo(tab.executor, 12.5)
								state := ui.NewMemo(func() subagentTabStatus { return tabStatus(tab.id) })
								ui.Show(func() bool { return state.Get().status == satRun }, func() {
									paintSpinningIcon(key+"/spin/"+tab.id, kubai.Loader(), 9, 8,
										s.palColor(func(p palette) style.Color { return p.RunAccent }), 850*time.Millisecond, s.reduceMotion)
								}, func() {
									ui.Box().Style(style.Width(5.5), style.Height(5.5), style.Radius(3), style.NoShrink(true),
										style.Background(s.palColor(func(p palette) style.Color {
											dot := state.Get()
											switch {
											case dot.status == satFail:
												return p.FailAccent
											case dot.interrupted:
												return p.TextSubtle
											default:
												return p.OkText
											}
										})))
								})
							}
						}
						ui.Text(caption).Style(style.FontSize(11.5), style.FontWeight(520), style.SingleLine(true),
							s.palStyle(func(p palette) style.Attr {
								fg := p.TextMuted
								if active() {
									fg = p.Text
								}
								return style.Of(style.TextColor(fg), style.GroupHover(style.TextColor(p.Text)))
							}))
					}).OnClick(func() { selectTab(tab.id) })
				}
			})
			attachElasticPillReactive(track, key, activeKey, pills, func() elasticPillOpts {
				return elasticPillOpts{
					Axis: elasticPillHorizontal, MaxCrossSqueeze: 0.15, ReduceMotion: s.reduceMotion(),
					Instant: s.pal().InstantTransition || s.themeWaveActive(), KeyboardTriggered: keyboard != nil && keyboard(),
				}
			}, gliding, paint)
		})
}

func (s *desktop) subagentPanelDetail(panelRoot ui.Element, t domain.Thread, v *sessionView, item subagentPanelItem,
	heroTopPad float32, scroll *ui.ScrollState, reveal *revealAnimHandle,
) {
	p := s.palPeek()
	zh := s.isZH()
	info := item.Info
	execSpec := func() agentColorSpec { return agentColors(item.Spec.Executor, s.pal().Dark) }
	clock := liveClockSignal(info.IsRunning, 250*time.Millisecond)
	duration := func() time.Duration { return entryDuration(item.Entry, clock.Get(), info.IsRunning) }
	stepsCount := max(info.ChildCount, len(info.ChildSteps))
	idCardBorder := s.palColor(func(p palette) style.Color {
		switch {
		case info.IsRunning:
			return p.RunAccent.Alpha(0.32)
		case info.IsError:
			return p.FailAccent.Alpha(0.30)
		default:
			return settingsGlassCardBorder(p)
		}
	})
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

	detailStage := ui.Column().Key("sub-detail-stage-"+t.ID+"-"+item.Entry.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	var heroCard, heroAvWrap, heroTitleEl, specStrip, bodyScroll ui.Element
	detailStage.Children(func() {
		ui.Box().Style(style.Width(style.Fill), style.Padding(heroTopPad, 14, 4, 14), style.NoShrink(true)).Children(func() {
			heroCard = ui.Column().Key("sub-panel-id-"+item.Entry.ID).Style(style.Width(style.Fill), style.Padding(12, 12), style.Gap(9), style.Radius(12), style.Overflow(style.Clip), style.BorderWidth(1), style.BorderColor(idCardBorder)).MaterialFunc(func() ui.Material {
				p := s.pal()
				if s.stageAnimActive() {
					return shellGlassMaterial(p, p.Surface, 0.48, 0.32, 12, true)
				}
				return settingsGlassCardMaterial(p)
			})

			heroCard.Children(func() {
				// Row 1: Avatar + Title/Path + Status & Telemetry + Copy Button
				ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Center)).Children(func() {
					heroAvWrap = ui.Box().Style(style.NoShrink(true)).Children(func() {
						v1SubagentAvatar(s.pal, "sub-panel-av-"+item.Entry.ID, item.Spec.Executor, info, 34, s.reduceMotion)
					})

					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
							heroTitleEl = ui.Text(subagentDisplayName(info)).Style(style.FontSize(14.5), style.FontWeight(650), style.LetterSpacing(-0.15), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
							if sp := subagentShortPath(info); sp != "" {
								ui.Text(truncateInline(sp, 24)).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
							}
						})

						ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6), style.Wrap(true)).Children(func() {
							status := "Done"
							fg := func(p palette) style.Color { return p.OkText }
							bg := func(p palette) style.Color { return p.OkText.Alpha(0.13) }
							switch {
							case info.IsRunning:
								status = "Running"
								fg = func(p palette) style.Color { return p.RunAccent }
								bg = func(p palette) style.Color { return p.RunAccent.Alpha(0.14) }
							case info.IsError:
								status = "Failed"
								fg = func(p palette) style.Color { return p.FailAccent }
								bg = func(p palette) style.Color { return p.FailAccent.Alpha(0.14) }
							case info.IsInterrupted:
								status = "Stopped"
								fg = func(p palette) style.Color { return p.TextSubtle }
								bg = func(p palette) style.Color { return p.SurfaceHover }
							}
							stFg, stBg := s.palColor(fg), s.palColor(bg)
							ui.Row().Style(style.Height(19), style.Padding(0, 7), style.Gap(4.5), style.Radius(999), style.Align(style.Center), style.Background(stBg), style.NoShrink(true)).Children(func() {
								if info.IsRunning {
									ui.Box().Style(style.Width(5.5), style.Height(5.5)).Style(style.Radius(3), style.Background(stFg), style.NoShrink(true))
								}
								ui.Text(s.trSig(status)).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(stFg), style.SingleLine(true))
							})

							ui.Show(func() bool { return duration() >= time.Second }, func() {
								ui.Row().Style(style.Gap(3.5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
									ui.Icon(kubai.Clock()).Style(style.Width(10.5), style.Height(10.5)).Style(style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
									ui.Text(func() string {
										_ = s.rxInit().language.Get()
										return fmtTraceDur(duration(), s.isZH())
									}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
								})
							})
							if stepsCount > 0 {
								stNumLbl := fmt.Sprintf("%d 步", stepsCount)
								if !zh {
									stNumLbl = fmt.Sprintf("%d steps", stepsCount)
								}
								ui.Row().Style(style.Gap(3.5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
									ui.Icon(kubai.Layers()).Style(style.Width(10.5), style.Height(10.5)).Style(style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
									ui.Text(stNumLbl).Style(style.FontSize(10.5), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
								})
							}
						})
					})

					if copyPayload != "" {
						ui.Box().Style(style.NoShrink(true)).Children(func() {
							action.CopyButton(copyPayload, action.CopyButtonProps{Size: ltheme.Small}).Key("sub-panel-copy-" + item.Entry.ID)
						})
					}
				})

				// Row 2: Structured Spec Badges Strip (model/effort, read-only, cross-agent delegation, workspace)
				if hasSpecBadges {
					specStrip = ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(5), style.Align(style.Center))
					specStrip.Children(func() {
						if modelTxt != "" {
							ui.Row().Style(style.Height(21), style.Padding(0, 7), style.Gap(4.5), style.Radius(6.5), style.Align(style.Center), style.Background(s.palColor(func(p palette) style.Color { return p.Surface.Alpha(0.55) })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.55) })), style.NoShrink(true)).Children(func() {
								runtimeLogoTinted(item.Spec.Executor, 10.5, func() style.Color { return execSpec().LogoMono })
								ui.Text(modelTxt).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
							})
						}
						if info.ReadOnly {
							roLbl := "Read-only"
							if zh {
								roLbl = "只读"
							}
							ui.Row().Style(style.Height(21), style.Padding(0, 6.5), style.Gap(4), style.Radius(6.5), style.Align(style.Center), style.Background(s.palColor(func(p palette) style.Color { return p.InfoSurface })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.Info.Alpha(0.24) })), style.NoShrink(true)).Children(func() {
								ui.Icon(kubai.Eye()).Style(style.Width(10.5), style.Height(10.5)).Style(style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Info })), style.NoShrink(true))
								ui.Text(roLbl).Style(style.FontSize(10.5), style.FontWeight(560), style.TextColor(s.palColor(func(p palette) style.Color { return p.Info })), style.SingleLine(true))
							})
						}
						if item.IsCross {
							crossLbl := fmt.Sprintf("由 %s 委派", orbAgentShortName(item.ParentID))
							if !zh {
								crossLbl = fmt.Sprintf("from %s", orbAgentShortName(item.ParentID))
							}
							ui.Row().Style(style.Height(21), style.Padding(0, 6.5), style.Gap(4), style.Radius(6.5), style.Align(style.Center), style.Background(func() style.Color { return execSpec().Acc.Alpha(0.12) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return execSpec().Acc.Alpha(0.26) }), style.NoShrink(true)).Children(func() {
								runtimeLogoTinted(item.Spec.Executor, 10.5, func() style.Color { return execSpec().LogoMono })
								ui.Text(crossLbl).Style(style.FontSize(10.5), style.FontWeight(560), style.TextColor(func() style.Color { return execSpec().Acc }), style.SingleLine(true))
							})
						}
						if info.Workspace != "" {
							ui.Row().Style(style.Height(21), style.Padding(0, 6.5), style.Gap(4), style.Radius(6.5), style.Align(style.Center), style.Background(s.palColor(func(p palette) style.Color { return p.Surface.Alpha(0.45) })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })), style.NoShrink(true)).Children(func() {
								ui.Icon(kubai.GitBranch()).Style(style.Width(10.5), style.Height(10.5)).Style(style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
								ui.Text(info.Workspace).Style(style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
							})
						}
					})
				}

				// Live shimmer hairline along card bottom while executing (0 FPS when idle).
				if info.IsRunning {
					ui.Dynamic(func() {
						wsShimmerBar(s.pal(), "sub-panel-shimmer-"+item.Entry.ID, s.reduceMotion())
					})
				}
			})
		})

		// ── 5. Content-First Full-Height Reading Body ──
		bodyScroll = ui.ScrollView().Key("sub-panel-scroll-"+t.ID+"-"+item.Entry.ID).Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill)).TrackScroll(scroll)
		bodyScroll.Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(12, 16, 22, 16), style.Gap(14)).Children(func() {
				hasProse := strings.TrimSpace(info.Output) != ""

				// Priority 1: Final Output Prose or Error Notice — unobstructed full-height reading
				if hasProse {
					if info.IsError {
						ui.Column().Key("sp-err-"+item.Entry.ID).Style(style.Width(style.Fill), style.Padding(12, 14), style.Radius(11), style.Gap(6), style.Background(s.palColor(func(p palette) style.Color { return p.FailAccent.Alpha(0.08) })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.FailAccent.Alpha(0.26) }))).Children(func() {
							ui.Row().Style(style.Align(style.Center), style.Gap(6)).Children(func() {
								ui.Icon(kubai.TriangleAlert()).Style(style.Width(13), style.Height(13)).Style(style.FontSize(13), style.TextColor(s.palColor(func(p palette) style.Color { return p.FailAccent })), style.NoShrink(true))
								ui.Text(s.tr("Error details")).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(s.palColor(func(p palette) style.Color { return p.FailAccent })), style.SingleLine(true))
							})
							s.chatMarkdown(t, "md-panel-out-"+item.Entry.ID, info.Output, lmarkdown.MarkdownProps{
								Variant:    lmarkdown.Chat,
								FontSize:   13,
								LineHeight: 1.62,
							})
						})
					} else {
						s.chatMarkdown(t, "md-panel-out-"+item.Entry.ID, info.Output, lmarkdown.MarkdownProps{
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
					ui.Row().Style(style.Width(style.Fill), style.Padding(12, 14), style.Radius(11), style.Gap(9), style.Align(style.Center), style.Background(s.palColor(func(p palette) style.Color { return p.RunAccent.Alpha(0.08) })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.RunAccent.Alpha(0.24) }))).Children(func() {
						paintSpinningIcon("sp-live-ring-"+item.Entry.ID, kubai.Loader(), 14, 12, s.palColor(func(p palette) style.Color { return p.RunAccent }), 850*time.Millisecond, s.reduceMotion)
						liveText("sp-live-msg-"+item.Entry.ID, liveMsg, true, s.reduceMotion).
							Style(style.FontSize(12.5), style.FontWeight(530), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
						if stepsCount > 0 {
							stBadge := fmt.Sprintf("%d 步", stepsCount)
							if !zh {
								stBadge = fmt.Sprintf("%d", stepsCount)
							}
							ui.Box().Style(style.Height(18), style.Padding(0, 6), style.Radius(999), style.Align(style.Center), style.Justify(style.Center), style.Background(s.palColor(func(p palette) style.Color { return p.RunAccent.Alpha(0.14) })), style.NoShrink(true)).Children(func() {
								ui.Text(stBadge).Style(style.FontSize(10.5), style.FontWeight(580), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.RunAccent })), style.SingleLine(true))
							})
						}
					})
				} else if len(info.Targets) == 0 && len(info.ChildSteps) == 0 && info.Prompt == "" {
					emptyNote := "暂无文本返回"
					if !zh {
						emptyNote = "No text output returned"
					}
					ui.Text(emptyNote).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
				}

				// Priority 2: Multi-target states (Codex collab)
				if len(info.Targets) > 0 {
					s.subagentTargetsSection(p, t, "panel-"+item.Entry.ID, info.Targets)
				}

				// Priority 3: Execution steps (frosted glass accordion, default collapsed once output prose exists)
				if len(info.ChildSteps) > 0 {
					stepsKey := "sub-panel-steps:" + item.Entry.ID
					stepsOpen := func() bool { return v.isExpanded(stepsKey) || !hasProse && !v.isExpanded(stepsKey+"/closed") }
					prog := s.animatedDisclosureProgress(stepsOpen, s.reduceMotion)
					stepsTitle := s.tr("Execution trace")
					stepsBadge := fmt.Sprintf("%d", stepsCount)
					stepsHdr := fmt.Sprintf("%s · %d", stepsTitle, stepsCount)
					if zh {
						stepsTitle = "执行步骤"
						stepsBadge = fmt.Sprintf("%d 步", stepsCount)
						stepsHdr = fmt.Sprintf("执行步骤 · %d 步", stepsCount)
					}
					ui.Column().Style(style.Width(style.Fill), style.Radius(11), style.Overflow(style.Clip), style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.36, 0.24) })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.55) }))).Children(func() {
						toggleBtn := ui.ButtonBase().Key("sp-steps-toggle-"+item.Entry.ID).Label(stepsHdr).
							Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 10), style.Gap(6), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer)).Style(s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }))
						toggleBtn.Expanded(stepsOpen).Style(s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))) }))
						toggleBtn.Children(func() {
							ui.Icon(kubai.ChevronRight()).Style(style.Width(12), style.Height(12)).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true)).Style(ui.LivePose(func() style.Transform { return style.Transform{Rotate: 90 * prog.Get()} }))
							ui.Icon(kubai.ListChecks()).Style(style.Width(12), style.Height(12)).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
							ui.Text(stepsTitle).Style(style.FontSize(12), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
							ui.Spacer()
							ui.Box().Style(style.Height(18), style.Padding(0, 6), style.Radius(999), style.Align(style.Center), style.Justify(style.Center), style.Background(s.palColor(func(p palette) style.Color { return p.Surface.Alpha(0.55) })), style.NoShrink(true)).Children(func() {
								ui.Text(stepsBadge).Style(style.FontSize(10.5), style.FontWeight(560), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
							})
						}).OnClick(func() {
							on := !ui.Untrack(stepsOpen)
							v.setExpanded(stepsKey, on)
							v.setExpanded(stepsKey+"/closed", !on)
						})

						s.animatedDisclosureBody(stepsKey, stepsOpen, prog, func() {
							ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.50) })))
							ui.Box().Style(style.Width(style.Fill), style.Padding(8, 10, 10, 12)).Children(func() {
								ui.Column().Style(style.Width(style.Fill), style.Gap(3), style.Padding(1, 0, 1, 9), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.65) })), style.BorderWidth(0, 0, 0, 1.5)).Children(func() {
									for idx, st := range info.ChildSteps {
										isLastRunning := info.IsRunning && idx == len(info.ChildSteps)-1
										lbl, ic := s.formatChildStepLabel(st)
										stLow := strings.ToLower(strings.TrimSpace(st.Status))
										ui.Row().Key(fmt.Sprintf("sp-st-%s-%d", item.Entry.ID, idx)).Style(style.Width(style.Fill), style.MinHeight(24), style.Gap(7), style.Align(style.Center)).Children(func() {
											if isLastRunning {
												v1LiveStepIcon(fmt.Sprintf("sp-ic-%s-%d", item.Entry.ID, idx), ic, 12.5, s.palColor(func(p palette) style.Color { return p.RunAccent }), s.reduceMotion)
											} else {
												ui.Box().Key(fmt.Sprintf("sp-ic-box-%s-%d", item.Entry.ID, idx)).Style(style.Width(18), style.Height(18)).Style(style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true)).Children(func() {
													ui.Icon(ic).Style(style.Width(12), style.Height(12)).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
												})
											}
											txtCol := s.palColor(func(p palette) style.Color {
												if isLastRunning {
													return p.Text
												}
												return p.TextMuted
											})
											ui.Text(lbl).Style(style.FontSize(12), style.TextColor(txtCol), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
											if stLow == "failed" || stLow == "error" {
												ui.Icon(kubai.X()).Style(style.Width(11), style.Height(11)).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.FailAccent })), style.NoShrink(true))
											} else if !isLastRunning && (stLow == "completed" || stLow == "done" || stLow == "success" || (!info.IsRunning && !info.IsError)) {
												ui.Icon(kubai.Check()).Style(style.Width(11), style.Height(11)).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.OkText.Alpha(0.85) })), style.NoShrink(true))
											}
										})
									}
								})
							})
						})
					})
				}

				// Priority 4: Delegated task prompt (frosted glass accordion, shown only when non-empty)
				if info.Prompt != "" {
					promptKey := "sub-panel-prompt:" + item.Entry.ID
					promptOpen := func() bool { return v.isExpanded(promptKey) || !hasProse && !v.isExpanded(promptKey+"/closed") }
					prog := s.animatedDisclosureProgress(promptOpen, s.reduceMotion)
					taskHdr := s.tr("Task prompt")
					if zh {
						taskHdr = "委派任务"
					}
					ui.Column().Style(style.Width(style.Fill), style.Radius(11), style.Overflow(style.Clip), style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.36, 0.24) })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.55) }))).Children(func() {
						pBtn := ui.ButtonBase().Key("sp-prompt-toggle-"+item.Entry.ID).Label(taskHdr).
							Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 10), style.Gap(6), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer)).Style(s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }))
						pBtn.Expanded(promptOpen).Style(s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))) }))
						pBtn.Children(func() {
							ui.Icon(kubai.ChevronRight()).Style(style.Width(12), style.Height(12)).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true)).Style(ui.LivePose(func() style.Transform { return style.Transform{Rotate: 90 * prog.Get()} }))
							ui.Icon(kubai.MessageSquare()).Style(style.Width(12), style.Height(12)).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
							ui.Text(taskHdr).Style(style.FontSize(12), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
						}).OnClick(func() {
							on := !ui.Untrack(promptOpen)
							v.setExpanded(promptKey, on)
							v.setExpanded(promptKey+"/closed", !on)
						})

						s.animatedDisclosureBody(promptKey, promptOpen, prog, func() {
							ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.50) })))
							ui.Box().Style(style.Width(style.Fill), style.Padding(10, 12)).Children(func() {
								ui.Text(info.Prompt).Style(style.FontSize(12), style.LineHeight(1.55), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted }))).Selectable()
							})
						})
					})
				}
			})
		})
	})
	heroSnap := s.evalSubagentHeroExpand(panelRoot, heroCard, heroAvWrap, heroTitleEl,
		func() string { return item.Entry.ID }, s.reduceMotion)
	detailStage.Style(ui.LivePose(func() style.Transform {
		if heroSnap.Get().InFlight {
			return style.Transform{}
		}
		return style.Transform{X: (1 - reveal.Progress.Get()) * 14 * reveal.Dir.Get()}
	}), ui.LiveOpacity(func() float32 {
		hero := heroSnap.Get()
		if hero.InFlight {
			if hero.ReduceMotion {
				return hero.StageAlpha
			}
			return 1
		}
		prog := reveal.Progress.Get()
		if reveal.Dir.Get() == 0 {
			return prog
		}
		return 0.2 + 0.8*prog
	}))
	bodyAlpha := ui.LiveOpacity(func() float32 {
		hero := heroSnap.Get()
		if hero.InFlight && !hero.ReduceMotion {
			return hero.BodyAlpha
		}
		return 1
	})
	if specStrip.Valid() {
		specStrip.Style(bodyAlpha)
	}
	bodyScroll.Style(bodyAlpha)
}
