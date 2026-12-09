package agy

import (
	"bytes"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	agent "kephal/internal/runtime"
)

const (
	acpSubagentMaxChildSteps      = 40
	acpSubagentJSONBudget         = 54 * 1024
	acpSubagentPromptBudget       = 8 * 1024
	acpSubagentOutputBudget       = 40 * 1024
	acpSubagentMaxTailReadBytes   = 16 << 20
	acpSubagentSpawnMarker        = "Created the following subagent:"
	acpSubagentSystemMessageOpen  = "<SYSTEM_MESSAGE>"
	acpSubagentSystemMessageClose = "</SYSTEM_MESSAGE>"
)

type agySubagentStep struct {
	Tool   string `json:"tool"`
	Target string `json:"target,omitempty"`
	Status string `json:"status,omitempty"`
}

type jsonlTailer struct {
	path    string
	offset  int64
	partial []byte
}

func (tl *jsonlTailer) readLines(path string, handle func(line []byte)) {
	if tl == nil || strings.TrimSpace(path) == "" {
		return
	}
	if tl.path != path {
		tl.path = path
		tl.offset = 0
		tl.partial = nil
	}
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer func() { _ = f.Close() }()

	info, err := f.Stat()
	if err != nil {
		return
	}
	if info.Size() < tl.offset {
		tl.offset = 0
		tl.partial = nil
	}
	if info.Size() == tl.offset {
		return
	}
	if tl.offset > 0 {
		if _, err := f.Seek(tl.offset, io.SeekStart); err != nil {
			return
		}
	}
	chunk, err := io.ReadAll(io.LimitReader(f, acpSubagentMaxTailReadBytes))
	if err != nil || len(chunk) == 0 {
		return
	}
	tl.offset += int64(len(chunk))
	buf := append(tl.partial, chunk...)
	tl.partial = nil

	for len(buf) > 0 {
		nl := bytes.IndexByte(buf, '\n')
		if nl < 0 {
			tl.partial = append([]byte(nil), buf...)
			break
		}
		line := bytes.TrimSpace(buf[:nl])
		buf = buf[nl+1:]
		if len(line) == 0 {
			continue
		}
		handle(line)
	}
}

type acpSpawnExpectation struct {
	role     string
	typeName string
	prompt   string
}

type acpDiscoveredSpawn struct {
	stepIdx  int
	convID   string
	logPath  string
	role     string
	typeName string
	prompt   string
	bound    bool
}

type acpTrackedSubagent struct {
	toolCallID string
	baseInput  string
	role       string
	typeName   string
	prompt     string

	spawned bool
	status  string // "inProgress" | "completed" | "failed" | "interrupted"

	convID          string
	logPath         string
	childTail       jsonlTailer
	steps           []agySubagentStep
	stepByResultIdx map[int]int
	totalSteps      int
	output          string

	dirty bool
}

// acpSubagentTracker correlates AGY's native `invoke_subagent` calls (which AGY ACP
// immediately marks "completed" on spawn with no rawOutput or child events) against
// AGY's local parent/child JSONL transcripts so Kephal can stream live background
// progress, child steps, and final subagent outputs during the active turn.
type acpSubagentTracker struct {
	parentConvID string
	extraRoots   []string
	parentTail   jsonlTailer

	seeded          bool
	expectations    map[int]acpSpawnExpectation
	spawns          []*acpDiscoveredSpawn
	spawnsByConv    map[string]*acpDiscoveredSpawn
	completedByConv map[string]string

	order  []string
	byTool map[string]*acpTrackedSubagent
	byConv map[string]*acpTrackedSubagent
}

func newACPSubagentTracker(parentConvID string, spec agent.Spec) *acpSubagentTracker {
	return &acpSubagentTracker{
		parentConvID:    strings.TrimSpace(parentConvID),
		extraRoots:      collectAGYBrainRoots(spec),
		expectations:    make(map[int]acpSpawnExpectation, 8),
		spawnsByConv:    make(map[string]*acpDiscoveredSpawn, 8),
		completedByConv: make(map[string]string, 8),
		byTool:          make(map[string]*acpTrackedSubagent, 4),
		byConv:          make(map[string]*acpTrackedSubagent, 4),
	}
}

func collectAGYBrainRoots(spec agent.Spec) []string {
	var roots []string
	seen := make(map[string]bool, 4)
	add := func(root string) {
		root = strings.TrimSpace(root)
		if root == "" {
			return
		}
		clean := filepath.Clean(root)
		if seen[clean] {
			return
		}
		seen[clean] = true
		roots = append(roots, clean)
	}
	extractGeminiDir := func(args []string) {
		for i := 0; i < len(args); i++ {
			a := strings.TrimSpace(args[i])
			switch {
			case a == "--gemini-dir" || a == "--gemini_dir":
				if i+1 < len(args) {
					add(filepath.Join(strings.TrimSpace(args[i+1]), "antigravity-cli", "brain"))
					i++
				}
			case strings.HasPrefix(a, "--gemini-dir="):
				add(filepath.Join(strings.TrimSpace(strings.TrimPrefix(a, "--gemini-dir=")), "antigravity-cli", "brain"))
			case strings.HasPrefix(a, "--gemini_dir="):
				add(filepath.Join(strings.TrimSpace(strings.TrimPrefix(a, "--gemini_dir=")), "antigravity-cli", "brain"))
			}
		}
	}
	if spec.Profile != nil {
		if wd := strings.TrimSpace(spec.Profile.WorkDir); wd != "" {
			add(filepath.Join(wd, "antigravity-cli", "brain"))
		}
		extractGeminiDir(spec.Profile.ExtraArgs)
	}
	if spec.Tools != nil && strings.TrimSpace(spec.Tools.DataDir) != "" {
		add(filepath.Join(spec.Tools.DataDir, "runtime-profiles", "agy", "state", "brain"))
	}
	if extra, err := agent.SplitArgs(spec.Config.ExtraArgs); err == nil {
		extractGeminiDir(extra)
	}
	return roots
}

func isAGYBackgroundSubagentTool(name string) bool {
	n := strings.ToLower(strings.TrimSpace(name))
	if idx := strings.LastIndex(n, " / "); idx >= 0 {
		n = strings.TrimSpace(n[idx+3:])
	}
	if idx := strings.IndexByte(n, '('); idx > 0 {
		n = strings.TrimSpace(n[:idx])
	}
	n = strings.TrimPrefix(n, "run ")
	return n == "invoke_subagent"
}

func isAGYManageSubagentsTool(name string) bool {
	n := strings.ToLower(strings.TrimSpace(name))
	if idx := strings.LastIndex(n, " / "); idx >= 0 {
		n = strings.TrimSpace(n[idx+3:])
	}
	n = strings.TrimPrefix(n, "run ")
	return n == "manage_subagents"
}

func isAGYSendMessageTool(name string) bool {
	n := strings.ToLower(strings.TrimSpace(name))
	if idx := strings.LastIndex(n, " / "); idx >= 0 {
		n = strings.TrimSpace(n[idx+3:])
	}
	n = strings.TrimPrefix(n, "run ")
	return n == "send_message"
}

func (tr *acpSubagentTracker) resolveTranscript(convID, explicitPath string) string {
	if p := strings.TrimSpace(explicitPath); p != "" {
		// Prefer sibling transcript_full.jsonl when AGY's logAbsoluteUri points at compact transcript.jsonl.
		dir := filepath.Dir(p)
		full := filepath.Join(dir, "transcript_full.jsonl")
		if info, err := os.Stat(full); err == nil && info.Mode().IsRegular() {
			return full
		}
		if info, err := os.Stat(p); err == nil && info.Mode().IsRegular() {
			return p
		}
	}
	cid := strings.TrimSpace(convID)
	if cid == "" {
		return ""
	}
	for _, root := range tr.extraRoots {
		if p := transcriptPathInRoot(root, cid); p != "" {
			return p
		}
	}
	if tr.parentTail.path != "" {
		// Parent path: <brainRoot>/<parentConvID>/.system_generated/logs/<file>
		brainRoot := filepath.Dir(filepath.Dir(filepath.Dir(filepath.Dir(tr.parentTail.path))))
		if p := transcriptPathInRoot(brainRoot, cid); p != "" {
			return p
		}
	}
	return resolveAGYTranscriptPath(cid)
}

// seedExisting advances the parent transcript tailer past prior turns' records so
// resumed conversations never bind old spawns or old completion messages to new calls.
func (tr *acpSubagentTracker) seedExisting(parentConvID string) {
	if tr == nil {
		return
	}
	if cid := strings.TrimSpace(parentConvID); cid != "" {
		tr.parentConvID = cid
	}
	if tr.parentConvID == "" {
		return
	}
	p := tr.resolveTranscript(tr.parentConvID, "")
	if p == "" {
		return
	}
	tr.parentTail.readLines(p, func([]byte) {})
	tr.seeded = true
}

func (tr *acpSubagentTracker) register(toolCallID, rawInput string, spawned bool) *acpTrackedSubagent {
	if tr == nil || strings.TrimSpace(toolCallID) == "" {
		return nil
	}
	sub := tr.byTool[toolCallID]
	if sub == nil {
		sub = &acpTrackedSubagent{
			toolCallID:      toolCallID,
			status:          "inProgress",
			stepByResultIdx: make(map[int]int, 16),
		}
		tr.byTool[toolCallID] = sub
		tr.order = append(tr.order, toolCallID)
	}
	if in := strings.TrimSpace(rawInput); in != "" {
		sub.baseInput = in
		role, typeName, prompt := extractInvokeSubagentMeta(in)
		if role != "" {
			sub.role = role
		}
		if typeName != "" {
			sub.typeName = typeName
		}
		if prompt != "" {
			sub.prompt = prompt
		}
	}
	if spawned {
		sub.spawned = true
	}
	return sub
}

func (tr *acpSubagentTracker) markTerminal(toolCallID, status, errText string) {
	if tr == nil {
		return
	}
	sub := tr.byTool[toolCallID]
	if sub == nil {
		return
	}
	if sub.status != status {
		sub.status = status
		sub.dirty = true
	}
	if strings.TrimSpace(errText) != "" && sub.output == "" {
		sub.output = strings.TrimSpace(errText)
		sub.dirty = true
	}
}

func (tr *acpSubagentTracker) hasTracked() bool {
	return tr != nil && len(tr.order) > 0
}

func (tr *acpSubagentTracker) lookup(toolCallID string) *acpTrackedSubagent {
	if tr == nil {
		return nil
	}
	return tr.byTool[toolCallID]
}

// sync tails the parent transcript (for spawned conversationIds and SYSTEM_MESSAGE
// completions) and each active child's transcript (for live tool steps), returning
// toolCallIDs whose timeline representation changed.
func (tr *acpSubagentTracker) sync() []string {
	if tr == nil || len(tr.order) == 0 {
		return nil
	}
	if tr.parentConvID != "" {
		if p := tr.resolveTranscript(tr.parentConvID, ""); p != "" {
			tr.parentTail.readLines(p, tr.ingestParentLine)
		}
	}
	tr.bindSpawns()

	for _, id := range tr.order {
		sub := tr.byTool[id]
		if sub == nil || sub.convID == "" {
			continue
		}
		if sub.status == "inProgress" || sub.totalSteps == 0 {
			if cp := tr.resolveTranscript(sub.convID, sub.logPath); cp != "" {
				sub.childTail.readLines(cp, func(line []byte) {
					tr.ingestChildLine(sub, line)
				})
			}
		}
		if msg, ok := tr.completedByConv[sub.convID]; ok {
			delete(tr.completedByConv, sub.convID)
			if sub.status == "inProgress" {
				sub.status = "completed"
				sub.dirty = true
			}
			// Mark any trailing child steps as completed once the child reported back.
			for i := range sub.steps {
				if sub.steps[i].Status == "inProgress" {
					sub.steps[i].Status = "completed"
					sub.dirty = true
				}
			}
			if trimmed := strings.TrimSpace(msg); trimmed != "" && trimmed != sub.output {
				sub.output = trimmed
				sub.dirty = true
			}
		}
	}

	var changed []string
	for _, id := range tr.order {
		if sub := tr.byTool[id]; sub != nil && sub.dirty {
			sub.dirty = false
			changed = append(changed, id)
		}
	}
	return changed
}

// handleManageSubagents marks killed subagents as interrupted when the parent invokes
// `manage_subagents` with Action "kill" or "kill_all".
func (tr *acpSubagentTracker) handleManageSubagents(rawInput string) []string {
	if tr == nil || len(tr.order) == 0 || strings.TrimSpace(rawInput) == "" {
		return nil
	}
	var obj map[string]any
	if json.Unmarshal([]byte(rawInput), &obj) != nil || obj == nil {
		return nil
	}
	action := strings.ToLower(strings.TrimSpace(mapStringField(obj, "Action", "action")))
	if action != "kill" && action != "kill_all" {
		return nil
	}
	var targetIDs map[string]bool
	if action == "kill" {
		ids := mapStringSliceField(obj, "ConversationIds", "conversationIds", "conversation_ids")
		if len(ids) == 0 {
			return nil
		}
		targetIDs = make(map[string]bool, len(ids))
		for _, id := range ids {
			targetIDs[id] = true
		}
	}
	var changed []string
	for _, id := range tr.order {
		sub := tr.byTool[id]
		if sub == nil || sub.status != "inProgress" {
			continue
		}
		if action == "kill_all" || (sub.convID != "" && targetIDs[sub.convID]) {
			sub.status = "interrupted"
			sub.dirty = false
			changed = append(changed, id)
		}
	}
	return changed
}

// handleSendMessage reactivates a previously completed tracked subagent if the parent
// continues its conversation via `send_message` with `Recipient == sub.convID`.
func (tr *acpSubagentTracker) handleSendMessage(rawInput string) []string {
	if tr == nil || len(tr.order) == 0 || strings.TrimSpace(rawInput) == "" {
		return nil
	}
	var obj map[string]any
	if json.Unmarshal([]byte(rawInput), &obj) != nil || obj == nil {
		return nil
	}
	recipient := strings.TrimSpace(mapStringField(obj, "Recipient", "recipient"))
	if recipient == "" {
		return nil
	}
	sub := tr.byConv[recipient]
	if sub == nil || sub.status == "inProgress" {
		return nil
	}
	sub.status = "inProgress"
	sub.dirty = false
	return []string{sub.toolCallID}
}

func (tr *acpSubagentTracker) ingestParentLine(line []byte) {
	var rec agyTranscriptRecord
	if json.Unmarshal(line, &rec) != nil {
		return
	}
	switch strings.ToUpper(strings.TrimSpace(rec.Type)) {
	case "PLANNER_RESPONSE":
		for k, tc := range rec.ToolCalls {
			if !isAGYBackgroundSubagentTool(tc.Name) {
				continue
			}
			norm := normalizeAGYTranscriptArgs(tc.Args)
			role, typeName, prompt := extractInvokeSubagentMeta(string(norm))
			tr.expectations[rec.StepIndex+1+k] = acpSpawnExpectation{
				role:     role,
				typeName: typeName,
				prompt:   prompt,
			}
		}
	case "GENERIC":
		convID, logURI, ok := parseAGYSubagentSpawnContent(rec.Content)
		if !ok {
			return
		}
		if _, dup := tr.spawnsByConv[convID]; dup {
			return
		}
		exp := tr.expectations[rec.StepIndex]
		sp := &acpDiscoveredSpawn{
			stepIdx:  rec.StepIndex,
			convID:   convID,
			logPath:  fileURIToPath(logURI),
			role:     exp.role,
			typeName: exp.typeName,
			prompt:   exp.prompt,
		}
		tr.spawns = append(tr.spawns, sp)
		tr.spawnsByConv[convID] = sp
	case "SYSTEM_MESSAGE":
		for _, msg := range parseAGYSystemMessages(rec.Content) {
			if msg.sender == "" || strings.Contains(msg.sender, "/") {
				continue
			}
			tr.completedByConv[msg.sender] = msg.content
		}
	}
}

func (tr *acpSubagentTracker) bindSpawns() {
	for _, sp := range tr.spawns {
		if sp.bound {
			continue
		}
		var chosen *acpTrackedSubagent
		// 1. Exact (role, typeName, prompt) match.
		if sp.role != "" || sp.prompt != "" {
			for _, id := range tr.order {
				sub := tr.byTool[id]
				if sub == nil || sub.convID != "" {
					continue
				}
				if sp.role != "" && !strings.EqualFold(sub.role, sp.role) {
					continue
				}
				if sp.typeName != "" && !strings.EqualFold(sub.typeName, sp.typeName) {
					continue
				}
				if sp.prompt != "" && sub.prompt != "" && !sameSubagentPrompt(sub.prompt, sp.prompt) {
					continue
				}
				chosen = sub
				break
			}
		}
		// 2. Role + TypeName match.
		if chosen == nil && sp.role != "" {
			for _, id := range tr.order {
				sub := tr.byTool[id]
				if sub == nil || sub.convID != "" {
					continue
				}
				if strings.EqualFold(sub.role, sp.role) && (sp.typeName == "" || strings.EqualFold(sub.typeName, sp.typeName)) {
					chosen = sub
					break
				}
			}
		}
		// 3. Chronological fallback to earliest unbound invoke_subagent.
		if chosen == nil {
			for _, id := range tr.order {
				sub := tr.byTool[id]
				if sub != nil && sub.convID == "" {
					chosen = sub
					break
				}
			}
		}
		if chosen == nil {
			continue
		}
		sp.bound = true
		chosen.convID = sp.convID
		chosen.logPath = sp.logPath
		chosen.dirty = true
		tr.byConv[sp.convID] = chosen
	}
}

func (tr *acpSubagentTracker) ingestChildLine(sub *acpTrackedSubagent, line []byte) {
	var rec agyTranscriptRecord
	if json.Unmarshal(line, &rec) != nil {
		return
	}
	switch strings.ToUpper(strings.TrimSpace(rec.Type)) {
	case "PLANNER_RESPONSE":
		if len(rec.ToolCalls) == 0 {
			return
		}
		// Earlier steps whose results weren't individually matched are settled once the planner advances.
		for i := range sub.steps {
			if sub.steps[i].Status == "inProgress" {
				sub.steps[i].Status = "completed"
				sub.dirty = true
			}
		}
		for k, tc := range rec.ToolCalls {
			toolName := strings.TrimSpace(tc.Name)
			if toolName == "" {
				continue
			}
			norm := normalizeAGYTranscriptArgs(tc.Args)
			target := extractAGYChildStepTarget(toolName, norm)
			step := agySubagentStep{
				Tool:   toolName,
				Target: target,
				Status: "inProgress",
			}
			sub.totalSteps++
			sub.steps = append(sub.steps, step)
			if len(sub.steps) > acpSubagentMaxChildSteps {
				drop := len(sub.steps) - acpSubagentMaxChildSteps
				sub.steps = sub.steps[drop:]
				// Shift cached result-step indices after ring trim.
				for stepKey, idx := range sub.stepByResultIdx {
					if idx < drop {
						delete(sub.stepByResultIdx, stepKey)
					} else {
						sub.stepByResultIdx[stepKey] = idx - drop
					}
				}
			}
			sub.stepByResultIdx[rec.StepIndex+1+k] = len(sub.steps) - 1
			sub.dirty = true
		}
	case "GENERIC":
		if idx, ok := sub.stepByResultIdx[rec.StepIndex]; ok && idx >= 0 && idx < len(sub.steps) {
			st := mapAGYStepStatus(rec.Status)
			if sub.steps[idx].Status != st {
				sub.steps[idx].Status = st
				sub.dirty = true
			}
		}
	}
}

// renderText produces the compact, valid-JSON timeline text for a tracked invoke_subagent
// entry, preserving its original arguments while attaching live background metadata
// (`background`, `conversationId`, `_steps`, `_stepCount`, `output`) within store.MaxEntryText.
func (tr *acpSubagentTracker) renderText(toolCallID string, st *acpTool) string {
	sub := tr.lookup(toolCallID)
	if sub == nil {
		return st.text()
	}
	baseRaw := firstNonEmpty(sub.baseInput, st.input)
	obj := make(map[string]any, 12)
	if baseRaw != "" {
		_ = json.Unmarshal([]byte(baseRaw), &obj)
	}
	if obj == nil {
		obj = make(map[string]any, 12)
	}
	if prompt, ok := obj["Prompt"].(string); ok && len(prompt) > acpSubagentPromptBudget {
		obj["Prompt"] = truncateUTF8WithSuffix(prompt, acpSubagentPromptBudget, "…")
	} else if prompt, ok := obj["prompt"].(string); ok && len(prompt) > acpSubagentPromptBudget {
		obj["prompt"] = truncateUTF8WithSuffix(prompt, acpSubagentPromptBudget, "…")
	}
	obj["background"] = true
	if sub.convID != "" {
		obj["conversationId"] = sub.convID
	}
	if sub.totalSteps > 0 {
		obj["_stepCount"] = sub.totalSteps
	}
	if len(sub.steps) > 0 {
		obj["_steps"] = sub.steps
	}

	outStr := strings.TrimSpace(sub.output)
	if outStr == "" {
		outStr = strings.TrimSpace(st.output)
	}
	if st.errText != "" && !strings.Contains(outStr, st.errText) {
		if outStr != "" {
			outStr += "\n" + strings.TrimSpace(st.errText)
		} else {
			outStr = strings.TrimSpace(st.errText)
		}
	}
	if outStr != "" {
		outStr = truncateUTF8WithSuffix(outStr, acpSubagentOutputBudget, "\n\n… (truncated in timeline preview)")
		obj["output"] = outStr
	}

	b, err := json.Marshal(obj)
	if err != nil {
		return st.text()
	}
	for len(b) > acpSubagentJSONBudget && len(outStr) > 512 {
		excess := len(b) - acpSubagentJSONBudget + 512
		budget := len(outStr) - excess
		if budget >= len(outStr) {
			budget = len(outStr) / 2
		}
		if budget < 512 {
			budget = 512
		}
		outStr = truncateUTF8WithSuffix(outStr, budget, "\n\n… (truncated in timeline preview)")
		obj["output"] = outStr
		trimmed, merr := json.Marshal(obj)
		if merr != nil {
			break
		}
		b = trimmed
		if budget == 512 {
			break
		}
	}
	return string(b)
}

func extractInvokeSubagentMeta(raw string) (role, typeName, prompt string) {
	if strings.TrimSpace(raw) == "" {
		return "", "", ""
	}
	var obj map[string]any
	if json.Unmarshal([]byte(raw), &obj) != nil || obj == nil {
		return "", "", ""
	}
	role = mapStringField(obj, "Role", "role", "title", "name")
	typeName = mapStringField(obj, "TypeName", "typeName", "type_name", "subagent_type")
	prompt = mapStringField(obj, "Prompt", "prompt", "task")
	return role, typeName, prompt
}

func sameSubagentPrompt(a, b string) bool {
	a, b = strings.TrimSpace(a), strings.TrimSpace(b)
	if a == b {
		return true
	}
	// Compact transcript.jsonl can truncate long Prompt arguments; match on prefix.
	const minPrefix = 64
	if len(a) >= minPrefix && len(b) >= minPrefix {
		n := min(len(a), len(b))
		if n > 256 {
			n = 256
		}
		return a[:n] == b[:n]
	}
	return false
}

func parseAGYSubagentSpawnContent(content string) (convID, logURI string, ok bool) {
	stripped := stripAGYTranscriptTimestamps(content)
	if !strings.HasPrefix(stripped, acpSubagentSpawnMarker) {
		return "", "", false
	}
	rest := stripped[len(acpSubagentSpawnMarker):]
	brace := strings.IndexByte(rest, '{')
	if brace < 0 {
		return "", "", false
	}
	var payload struct {
		ConversationID string `json:"conversationId"`
		LogAbsoluteURI string `json:"logAbsoluteUri"`
	}
	dec := json.NewDecoder(strings.NewReader(rest[brace:]))
	if err := dec.Decode(&payload); err != nil {
		return "", "", false
	}
	convID = strings.TrimSpace(payload.ConversationID)
	if convID == "" {
		return "", "", false
	}
	return convID, strings.TrimSpace(payload.LogAbsoluteURI), true
}

type agySystemMessage struct {
	sender  string
	content string
}

func parseAGYSystemMessages(raw string) []agySystemMessage {
	body := strings.ReplaceAll(raw, "\r\n", "\n")
	if openIdx := strings.Index(body, "\n"+acpSubagentSystemMessageOpen+"\n"); openIdx >= 0 {
		body = body[openIdx+len("\n"+acpSubagentSystemMessageOpen+"\n"):]
	} else if openIdx := strings.Index(body, acpSubagentSystemMessageOpen); openIdx >= 0 {
		body = body[openIdx+len(acpSubagentSystemMessageOpen):]
	}
	if closeIdx := strings.LastIndex(body, acpSubagentSystemMessageClose); closeIdx >= 0 {
		body = body[:closeIdx]
	}
	body = strings.TrimSpace(body)
	if !strings.Contains(body, "[Message]") {
		return nil
	}

	var out []agySystemMessage
	for len(body) > 0 {
		start := strings.Index(body, "[Message]")
		if start < 0 {
			break
		}
		body = body[start+len("[Message]"):]
		next := strings.Index(body, "\n[Message]")
		block := body
		if next >= 0 {
			block = body[:next]
			body = body[next+1:]
		} else {
			body = ""
		}
		senderIdx := strings.Index(block, "sender=")
		if senderIdx < 0 {
			continue
		}
		afterSender := block[senderIdx+len("sender="):]
		endSender := strings.IndexAny(afterSender, " \t\r\n")
		var sender, tail string
		if endSender < 0 {
			sender = strings.TrimSpace(afterSender)
		} else {
			sender = strings.TrimSpace(afterSender[:endSender])
			tail = afterSender[endSender:]
		}
		if sender == "" {
			continue
		}
		msgContent := ""
		if contentIdx := strings.Index(tail, "content="); contentIdx >= 0 {
			msgContent = strings.TrimSpace(tail[contentIdx+len("content="):])
		}
		out = append(out, agySystemMessage{sender: sender, content: msgContent})
	}
	return out
}

func fileURIToPath(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if !strings.HasPrefix(strings.ToLower(s), "file://") {
		return s
	}
	u, err := url.Parse(s)
	if err != nil {
		return ""
	}
	p := u.Path
	if u.Host != "" && !strings.EqualFold(u.Host, "localhost") {
		p = "//" + u.Host + p
	} else if len(p) >= 3 && p[0] == '/' && isASCIILetter(p[1]) && p[2] == ':' {
		p = p[1:]
	}
	return filepath.FromSlash(p)
}

func isASCIILetter(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

func extractAGYChildStepTarget(toolName string, rawArgs json.RawMessage) string {
	if len(rawArgs) == 0 {
		return ""
	}
	var obj map[string]any
	if json.Unmarshal(rawArgs, &obj) != nil || obj == nil {
		return ""
	}
	var target string
	switch strings.ToLower(strings.TrimSpace(toolName)) {
	case "read_file", "view_file", "edit_file", "write_file", "write_to_file",
		"replace_file_content", "multi_replace_file_content", "delete_file",
		"view_file_outline", "view_code_item":
		target = mapStringField(obj, "Path", "path", "TargetFile", "target_file", "AbsolutePath", "file_path", "filePath")
	case "list_dir", "list_directory":
		target = mapStringField(obj, "DirectoryPath", "Path", "path")
	case "grep_search", "grep":
		target = mapStringField(obj, "Query", "query", "Pattern", "pattern", "SearchPath", "search_path")
	case "find_by_name", "glob":
		target = mapStringField(obj, "Pattern", "pattern", "SearchDirectory", "Path", "path")
	case "run_command", "bash", "shell", "powershell":
		target = mapStringField(obj, "toolSummary", "CommandLine", "command", "cmd")
	case "search_web":
		target = mapStringField(obj, "query", "Query")
	case "read_url_content", "web_fetch", "webfetch":
		target = mapStringField(obj, "Url", "url")
	case "call_mcp_tool":
		srv := mapStringField(obj, "ServerName", "serverName", "server")
		tl := mapStringField(obj, "ToolName", "toolName", "tool")
		if srv != "" && tl != "" {
			target = srv + " / " + tl
		} else {
			target = firstNonEmpty(tl, srv)
		}
	case "send_message":
		target = mapStringField(obj, "Recipient", "recipient")
	default:
		target = mapStringField(obj, "Path", "path", "Query", "query", "Pattern", "pattern", "toolSummary", "CommandLine", "Url", "url", "Name", "name")
	}
	target = strings.Join(strings.Fields(strings.TrimSpace(target)), " ")
	return truncateUTF8WithSuffix(target, 120, "…")
}

func mapStringField(obj map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	return ""
}

func mapStringSliceField(obj map[string]any, keys ...string) []string {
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

func truncateUTF8WithSuffix(s string, maxBytes int, suffix string) string {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s
	}
	keep := maxBytes - len(suffix)
	if keep <= 0 {
		keep = maxBytes
		suffix = ""
	}
	for keep > 0 && !utf8.RuneStart(s[keep]) {
		keep--
	}
	return s[:keep] + suffix
}
