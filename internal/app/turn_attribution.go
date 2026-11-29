package app

import (
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	"vortex/internal/platform"
	agent "vortex/internal/runtime"
	"vortex/internal/workspace"
)

type observedToolClass uint8

const (
	toolClassReadOnly observedToolClass = iota
	toolClassVerify
	toolClassEdit
	toolClassMutating
)

type observedTool struct {
	id                  string
	title               string
	status              string
	class               observedToolClass
	classifiedFromInput bool
	parsedAnyPath       bool
	paths               map[string]struct{} // normalized workspace-relative paths
	unparsedEdit        bool
}

type turnRunRecord struct {
	runID      string
	threadID   string
	worktree   string
	wsKey      string
	startedAt  time.Time
	finishedAt time.Time
	active     bool

	// Other runs in the exact same canonical workspace whose lifetime overlapped this run.
	overlappedRuns map[string]struct{}

	// Historical record of all normalized paths claimed by this run during its turn
	// (preserved even after live advisory locks are released).
	claimedPaths map[string]string // pathKey -> normalized rel path

	// Live tool observations keyed by Update.ID (preserving sticky Title across deltas).
	tools map[string]*observedTool

	// Finalized paths attributed to this run's TurnChanges once completed so later-finishing
	// overlapping sibling runs can reliably exclude them.
	attributedPaths map[string]string // pathKey -> normalized rel path
}

// turnAttributionTracker tracks concurrent agent runs sharing the same canonical workspace
// directory so DiffTurn results are attributed strictly to the session that actually authored
// them instead of leaking concurrent sibling or external changes across sessions.
type turnAttributionTracker struct {
	mu   sync.Mutex
	byWS map[string]map[string]*turnRunRecord // wsKey -> runID -> record
	byID map[string]*turnRunRecord            // runID -> record
}

func newTurnAttributionTracker() *turnAttributionTracker {
	return &turnAttributionTracker{
		byWS: make(map[string]map[string]*turnRunRecord),
		byID: make(map[string]*turnRunRecord),
	}
}

func workspaceRelKey(rel string) string {
	if runtime.GOOS == "windows" {
		return strings.ToLower(rel)
	}
	return rel
}

func isFailedOrCancelledToolStatus(status string) bool {
	low := strings.ToLower(strings.TrimSpace(status))
	if low == "" {
		return false
	}
	return strings.HasPrefix(low, "failed") ||
		strings.HasPrefix(low, "error") ||
		strings.HasPrefix(low, "cancelled") ||
		strings.HasPrefix(low, "canceled") ||
		strings.HasPrefix(low, "declined") ||
		strings.HasPrefix(low, "denied") ||
		strings.HasPrefix(low, "rejected") ||
		strings.HasPrefix(low, "interrupted")
}

// BeginRun registers an active agent run in worktree BEFORE its Git TurnBaseline is captured
// so any already-running sibling in the same workspace is immediately linked as overlapping.
func (t *turnAttributionTracker) BeginRun(worktree, threadID, runID string, initialClaims []string) {
	if t == nil || strings.TrimSpace(runID) == "" {
		return
	}
	wsKey := canonicalWorkspaceKey(worktree)
	if wsKey == "" {
		return
	}

	t.mu.Lock()
	defer t.mu.Unlock()

	if existing := t.byID[runID]; existing != nil {
		return
	}

	rec := &turnRunRecord{
		runID:           runID,
		threadID:        threadID,
		worktree:        worktree,
		wsKey:           wsKey,
		startedAt:       time.Now(),
		active:          true,
		overlappedRuns:  make(map[string]struct{}),
		claimedPaths:    make(map[string]string),
		tools:           make(map[string]*observedTool),
		attributedPaths: make(map[string]string),
	}
	for _, p := range initialClaims {
		if norm, ok := normalizeAttributionClaimPath(worktree, p); ok {
			rec.claimedPaths[workspaceRelKey(norm)] = norm
		}
	}

	wsRuns := t.byWS[wsKey]
	if wsRuns == nil {
		wsRuns = make(map[string]*turnRunRecord)
		t.byWS[wsKey] = wsRuns
	}
	for otherID, other := range wsRuns {
		if otherID == runID || !other.active {
			continue
		}
		rec.overlappedRuns[otherID] = struct{}{}
		other.overlappedRuns[runID] = struct{}{}
	}
	wsRuns[runID] = rec
	t.byID[runID] = rec
}

// RecordClaim adds paths claimed via session_claim_files to the thread's active turn record.
func (t *turnAttributionTracker) RecordClaim(worktree, threadID string, normPaths []string) {
	if t == nil || threadID == "" || len(normPaths) == 0 {
		return
	}
	wsKey := canonicalWorkspaceKey(worktree)
	if wsKey == "" {
		return
	}

	t.mu.Lock()
	defer t.mu.Unlock()

	for _, rec := range t.byWS[wsKey] {
		if !rec.active || rec.threadID != threadID {
			continue
		}
		for _, p := range normPaths {
			if norm, ok := normalizeAttributionClaimPath(rec.worktree, p); ok {
				rec.claimedPaths[workspaceRelKey(norm)] = norm
			}
		}
	}
}

// ObserveUpdate inspects a streamed runtime Update for runID and updates live tool
// classification and explicitly edited workspace paths.
func (t *turnAttributionTracker) ObserveUpdate(runID string, u agent.Update) {
	if t == nil || runID == "" || u.Kind != "tool" {
		return
	}

	t.mu.Lock()
	defer t.mu.Unlock()

	rec := t.byID[runID]
	if rec == nil {
		return
	}
	id := strings.TrimSpace(u.ID)
	if id == "" {
		id = "_anon_" + strings.TrimSpace(u.Title)
	}
	obs := rec.tools[id]
	if obs == nil {
		obs = &observedTool{
			id:    id,
			paths: make(map[string]struct{}),
		}
		rec.tools[id] = obs
	}
	if title := strings.TrimSpace(u.Title); title != "" {
		obs.title = title
	}
	if st := strings.TrimSpace(u.Status); st != "" {
		obs.status = st
	}
	if obs.title == "" {
		// Tool result arrived before any known title; stay conservative unless later resolved.
		if obs.class < toolClassMutating {
			obs.class = toolClassMutating
		}
		return
	}

	refinable := isRefinableShellOrSubagentTitle(obs.title)
	hasInput := hasStructuredCommandInput(obs.title, u.Text)
	if refinable && !hasInput {
		// Status-only ping or non-JSON `tool_result` (e.g. Claude Bash/Agent result):
		// preserve classification learned from the earlier JSON input chunk; if no input
		// has been seen yet, stay conservative until the input arrives.
		if !obs.classifiedFromInput && obs.class < toolClassMutating {
			obs.class = toolClassMutating
		}
		return
	}

	class, extractedPaths, foundAnyRawPath, unparsedEdit := classifyObservedTool(obs.title, u.Text, rec.worktree)
	if foundAnyRawPath {
		obs.parsedAnyPath = true
		obs.unparsedEdit = false
	}
	if len(extractedPaths) > 0 {
		for _, p := range extractedPaths {
			obs.paths[p] = struct{}{}
		}
		obs.unparsedEdit = false
	} else if unparsedEdit && !obs.parsedAnyPath && len(obs.paths) == 0 {
		obs.unparsedEdit = true
	}

	if refinable && hasInput {
		obs.classifiedFromInput = true
		obs.class = class
		return
	}
	if obs.class == toolClassEdit && (len(obs.paths) > 0 || obs.parsedAnyPath) {
		// Already confirmed as a structured edit tool with parsed target path(s); keep edit class.
		return
	}
	if class == toolClassEdit {
		obs.class = toolClassEdit
		return
	}
	if class > obs.class {
		obs.class = class
	}
}

type runEvidenceSummary struct {
	hadDirectEdit      bool
	hadUnparsedEdit    bool
	hadMutatingOp      bool
	hadVerifyOp        bool
	directEdited       map[string]struct{} // non-failed edit tool paths (pathKey)
	allEdited          map[string]struct{} // all edit tool paths including failed (pathKey)
	claimed            map[string]string   // pathKey -> normalized rel path (excluding ".")
	attributed         map[string]struct{} // finalized attributed paths (pathKey)
}

func summarizeRunRecordLocked(rec *turnRunRecord) runEvidenceSummary {
	sum := runEvidenceSummary{
		directEdited: make(map[string]struct{}),
		allEdited:    make(map[string]struct{}),
		claimed:      make(map[string]string, len(rec.claimedPaths)),
		attributed:   make(map[string]struct{}, len(rec.attributedPaths)),
	}
	for k, p := range rec.claimedPaths {
		if p != "" && p != "." {
			sum.claimed[k] = p
		}
	}
	for k := range rec.attributedPaths {
		sum.attributed[k] = struct{}{}
	}
	for _, obs := range rec.tools {
		failed := isFailedOrCancelledToolStatus(obs.status)
		switch obs.class {
		case toolClassEdit:
			if len(obs.paths) == 0 && obs.parsedAnyPath && !obs.unparsedEdit {
				// All target paths were parsed and confirmed to be outside the repository
				// worktree (e.g. an agent artifact file in appDataDir/brain/). Do not count
				// this as an in-repo edit or unscoped workspace mutation.
				continue
			}
			sum.hadDirectEdit = true
			if obs.unparsedEdit && len(obs.paths) == 0 {
				if !failed {
					sum.hadUnparsedEdit = true
				}
			}
			for p := range obs.paths {
				k := workspaceRelKey(p)
				sum.allEdited[k] = struct{}{}
				if !failed {
					sum.directEdited[k] = struct{}{}
				}
			}
		case toolClassMutating:
			sum.hadMutatingOp = true
		case toolClassVerify:
			sum.hadVerifyOp = true
		}
	}
	return sum
}

func pathMatchesClaims(relPath string, claims map[string]string) bool {
	if len(claims) == 0 {
		return false
	}
	normPath := strings.TrimPrefix(path.Clean(strings.ReplaceAll(relPath, `\`, `/`)), "./")
	if normPath == "" || normPath == "." {
		return false
	}
	if runtime.GOOS == "windows" {
		lowPath := strings.ToLower(normPath)
		for k := range claims {
			if k == "." || k == "" {
				continue
			}
			if lowPath == k || strings.HasPrefix(lowPath, k+"/") {
				return true
			}
		}
		return false
	}
	for _, cl := range claims {
		if cl == "." || cl == "" {
			continue
		}
		if normPath == cl || strings.HasPrefix(normPath, cl+"/") {
			return true
		}
	}
	return false
}

// FinalizeTurnChanges filters raw DiffTurn output to ONLY the files attributable to runID,
// records the finalized ownership for later-finishing overlapping runs, and marks runID finished.
// The second return value reports whether this turn executed at least one direct edit tool
// (used to distinguish a legitimately reverted edit from a non-Git/legacy turn).
func (t *turnAttributionTracker) FinalizeTurnChanges(runID string, raw domain.TurnChanges) (domain.TurnChanges, bool) {
	if t == nil || runID == "" {
		return raw, false
	}

	t.mu.Lock()
	defer t.mu.Unlock()

	rec := t.byID[runID]
	if rec == nil {
		return raw, false
	}

	own := summarizeRunRecordLocked(rec)
	hasOverlap := len(rec.overlappedRuns) > 0

	var siblingSummaries []runEvidenceSummary
	if hasOverlap {
		wsRuns := t.byWS[rec.wsKey]
		for sibID := range rec.overlappedRuns {
			if sib := wsRuns[sibID]; sib != nil {
				siblingSummaries = append(siblingSummaries, summarizeRunRecordLocked(sib))
			}
		}
	}

	filtered := filterAttributedTurnChanges(raw, own, siblingSummaries)
	for _, f := range filtered.Files {
		norm := strings.TrimPrefix(path.Clean(strings.ReplaceAll(f.Path, `\`, `/`)), "./")
		if norm != "" && norm != "." {
			rec.attributedPaths[workspaceRelKey(norm)] = norm
		}
	}
	t.markFinishedLocked(rec)
	return filtered, own.hadDirectEdit
}

// AbortRun marks runID finished without attributing files (safe to defer as cleanup).
func (t *turnAttributionTracker) AbortRun(runID string) {
	if t == nil || runID == "" {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if rec := t.byID[runID]; rec != nil && rec.active {
		t.markFinishedLocked(rec)
	}
}

func (t *turnAttributionTracker) markFinishedLocked(rec *turnRunRecord) {
	if !rec.active {
		return
	}
	rec.active = false
	rec.finishedAt = time.Now()
	t.gcWorkspaceLocked(rec.wsKey)
}

func (t *turnAttributionTracker) gcWorkspaceLocked(wsKey string) {
	wsRuns := t.byWS[wsKey]
	if len(wsRuns) == 0 {
		return
	}
	needed := make(map[string]bool, len(wsRuns))
	for id, r := range wsRuns {
		if r.active {
			needed[id] = true
			for ovID := range r.overlappedRuns {
				needed[ovID] = true
			}
		}
	}
	for id := range wsRuns {
		if !needed[id] {
			delete(wsRuns, id)
			delete(t.byID, id)
		}
	}
	if len(wsRuns) == 0 {
		delete(t.byWS, wsKey)
	}
}

func filterAttributedTurnChanges(raw domain.TurnChanges, own runEvidenceSummary, siblings []runEvidenceSummary) domain.TurnChanges {
	if len(raw.Files) == 0 {
		return raw
	}

	// Rule 1: Strictly read-only turns (zero edit tools, zero mutating commands/tools,
	// zero verify commands, zero file claims) can NEVER author repository file changes.
	// Any diff observed on disk during such a turn came from a sibling session or external tool.
	if !own.hadDirectEdit && !own.hadMutatingOp && !own.hadVerifyOp && len(own.claimed) == 0 {
		return domain.TurnChanges{}
	}

	// Rule 2: Turns whose ONLY filesystem writes were structured, successfully-parsed edit
	// tools (plus read-only and pure verify commands like `go test`/`go vet`) cannot create
	// or modify unrelated files outside their own edited/claimed paths — even if a sibling
	// session or external terminal/CLI tab modified other files in the same directory.
	hasUnscopedCapability := own.hadMutatingOp || own.hadUnparsedEdit

	return workspace.FilterTurnChanges(raw, func(filePath string) bool {
		norm := strings.TrimPrefix(path.Clean(strings.ReplaceAll(filePath, `\`, `/`)), "./")
		key := workspaceRelKey(norm)

		_, ownDirect := own.directEdited[key]
		_, ownAnyEdit := own.allEdited[key]
		ownClaimed := pathMatchesClaims(norm, own.claimed)
		ownOwned := ownDirect || ownClaimed

		var sibDirect, sibClaimed, sibAttributed bool
		for _, sib := range siblings {
			if _, ok := sib.directEdited[key]; ok {
				sibDirect = true
			}
			if pathMatchesClaims(norm, sib.claimed) {
				sibClaimed = true
			}
			if _, ok := sib.attributed[key]; ok {
				sibAttributed = true
			}
		}
		sibOwned := sibDirect || sibClaimed || sibAttributed

		// 1. Direct structured edit in THIS turn always wins unless only a failed attempt
		//    occurred while an overlapping sibling actually succeeded/owned the file.
		if ownDirect {
			return true
		}
		if ownAnyEdit && !sibOwned {
			return true
		}

		// 2. If an overlapping sibling directly edited, claimed, or already attributed this
		//    file, exclude it unless THIS turn directly edited it (handled above) or claimed
		//    it while the sibling did NOT directly edit/attribute it.
		if sibOwned {
			if ownClaimed && !sibDirect && !sibAttributed {
				return true
			}
			return false
		}

		// 3. No overlapping sibling claims ownership of this file.
		if ownOwned {
			return true
		}
		return hasUnscopedCapability
	})
}

func normalizeAttributionClaimPath(worktree, raw string) (string, bool) {
	p, err := normalizeClaimPath(worktree, raw)
	if err != nil || p == "" || p == "." {
		return "", false
	}
	return p, true
}

// normalizeWorkspaceRelPath converts a tool-provided path (absolute or relative, Windows or
// POSIX separators) into a clean repo-relative forward-slash path inside worktree.
// Returns ("", false) for empty paths, "/dev/null", or paths outside worktree.
func normalizeWorkspaceRelPath(worktree, raw string) (string, bool) {
	p := strings.TrimSpace(strings.Trim(raw, `"'`))
	if p == "" || p == "/dev/null" || p == "NUL" {
		return "", false
	}
	if strings.HasPrefix(p, "file://") {
		p = strings.TrimPrefix(p, "file://")
		if len(p) >= 3 && p[0] == '/' && isASCIIAlpha(p[1]) && p[2] == ':' {
			p = p[1:]
		}
	}
	slashP := strings.ReplaceAll(p, `\`, `/`)
	isAbs := filepath.IsAbs(p) || strings.HasPrefix(slashP, "/") ||
		(len(slashP) >= 3 && isASCIIAlpha(slashP[0]) && slashP[1] == ':' && slashP[2] == '/')

	if isAbs {
		wt := strings.TrimSpace(worktree)
		if wt == "" {
			return "", false
		}
		if rel, ok := relPathWithinWorktree(wt, p); ok {
			return rel, true
		}
		// Fallback with canonicalized paths (handles symlinks and Windows 8.3/case variants).
		canonWT := platform.CanonicalPath(wt)
		canonP := platform.CanonicalPath(p)
		if rel, ok := relPathWithinWorktree(canonWT, canonP); ok {
			return rel, true
		}
		return "", false
	}

	cleaned := path.Clean(slashP)
	cleaned = strings.TrimPrefix(cleaned, "./")
	if cleaned == "" || cleaned == "." || cleaned == ".." || strings.HasPrefix(cleaned, "../") || strings.HasPrefix(cleaned, "/") {
		return "", false
	}
	return cleaned, true
}

func relPathWithinWorktree(worktree, target string) (string, bool) {
	wt := strings.TrimRight(strings.ReplaceAll(filepath.Clean(worktree), `\`, `/`), "/")
	tp := strings.ReplaceAll(filepath.Clean(target), `\`, `/`)
	if wt == "" || tp == "" {
		return "", false
	}
	prefix := wt + "/"
	caseInsensitive := runtime.GOOS == "windows" ||
		(len(wt) >= 2 && isASCIIAlpha(wt[0]) && wt[1] == ':')
	var rel string
	if caseInsensitive {
		if len(tp) <= len(prefix) || !strings.EqualFold(tp[:len(prefix)], prefix) {
			return "", false
		}
		rel = tp[len(prefix):]
	} else {
		if !strings.HasPrefix(tp, prefix) {
			return "", false
		}
		rel = tp[len(prefix):]
	}
	rel = path.Clean(rel)
	rel = strings.TrimPrefix(rel, "./")
	if rel == "" || rel == "." || rel == ".." || strings.HasPrefix(rel, "../") || strings.HasPrefix(rel, "/") {
		return "", false
	}
	return rel, true
}

func isASCIIAlpha(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

func isRefinableShellOrSubagentTitle(title string) bool {
	low := strings.ToLower(strings.TrimSpace(title))
	switch low {
	case "bash", "powershell", "run_command", "shell", "agent", "task", "invoke_subagent", "call_mcp_tool", "vortex:subagent":
		return true
	}
	if server, toolName, ok := splitMCPServerTool(title); ok && server == "vortex" && (toolName == "delegate_task" || toolName == "subagent_followup") {
		return true
	}
	return strings.HasPrefix(title, "Shell · ")
}

func hasStructuredCommandInput(title, text string) bool {
	if strings.HasPrefix(title, "Shell · ") {
		return strings.TrimSpace(strings.TrimPrefix(title, "Shell · ")) != ""
	}
	trimmed := strings.TrimSpace(text)
	if !strings.HasPrefix(trimmed, "{") {
		return false
	}
	switch strings.ToLower(strings.TrimSpace(title)) {
	case "bash", "powershell", "run_command", "shell":
		return extractAttributionJSONString(trimmed, "command", "cmd", "commandLine", "command_line") != ""
	case "agent", "task", "invoke_subagent":
		return extractAttributionJSONString(trimmed, "TypeName", "typeName", "type_name", "subagent_type", "subagentType", "type", "Prompt", "prompt") != ""
	case "call_mcp_tool":
		return extractAttributionJSONString(trimmed, "ServerName", "serverName", "server_name", "server") != "" &&
			extractAttributionJSONString(trimmed, "ToolName", "toolName", "tool_name", "tool") != ""
	case "vortex:subagent":
		return true
	default:
		if server, toolName, ok := splitMCPServerTool(title); ok && server == "vortex" && (toolName == "delegate_task" || toolName == "subagent_followup") {
			return true
		}
		return true
	}
}

// classifyObservedTool classifies a runtime tool update into read-only, pure verify,
// structured file edit (with normalized repo-relative paths), or arbitrary mutating op.
// foundAnyRawPath is true when at least one path string was parsed from the edit payload
// (even if all parsed paths were outside worktree), distinguishing external-only edits
// from genuinely unparseable edit payloads (unparsedEdit).
// Unrecognized tools default conservatively to toolClassMutating.
func classifyObservedTool(title, text, worktree string) (class observedToolClass, repoPaths []string, foundAnyRawPath bool, unparsedEdit bool) {
	trimmedTitle := strings.TrimSpace(title)
	lowTitle := strings.ToLower(trimmedTitle)

	// 1. Codex Shell command (`Shell · <cmd>`)
	if rawCmd, ok := strings.CutPrefix(trimmedTitle, "Shell · "); ok {
		return classifyShellCommandForAttribution(rawCmd), nil, false, false
	}

	// 2. Codex Web search / Image view / Sleep
	if strings.HasPrefix(trimmedTitle, "Web search") || strings.HasPrefix(trimmedTitle, "Image · ") || lowTitle == "sleep" {
		return toolClassReadOnly, nil, false, false
	}

	// 3. Codex `File changes` / `apply_patch`
	if trimmedTitle == "File changes" || lowTitle == "apply_patch" || lowTitle == "patch" {
		paths, foundAny := extractDiffOrPatchPaths(text, worktree)
		return toolClassEdit, paths, foundAny, !foundAny
	}

	// 4. Structured file edit / write / delete / rename tools across AGY, Claude, Codex, Pi
	switch lowTitle {
	case "edit", "write", "multiedit", "multi_edit", "notebookedit", "notebook_edit",
		"edit_file", "write_file", "write_to_file", "create_file",
		"replace_file_content", "multi_replace_file_content",
		"delete_file", "remove_file", "move_file", "rename_file",
		"str_replace_editor", "str_replace_based_edit_tool":
		paths, foundAny := extractStructuredEditPaths(text, worktree)
		return toolClassEdit, paths, foundAny, !foundAny
	}

	// 5. Image generation (writes only to explicit output path if inside workspace)
	if lowTitle == "image generation" || lowTitle == "image_generation" || lowTitle == "generate_image" {
		paths, foundAny := extractStructuredEditPaths(text, worktree)
		if foundAny {
			return toolClassEdit, paths, true, false
		}
		return toolClassMutating, nil, false, false
	}

	// 6. Shell execution tools (`Bash`, `run_command`, `powershell`, `shell`)
	switch lowTitle {
	case "bash", "powershell", "run_command", "shell":
		cmd := extractAttributionJSONString(text, "command", "cmd", "commandLine", "command_line")
		if cmd == "" {
			return toolClassMutating, nil, false, false
		}
		return classifyShellCommandForAttribution(cmd), nil, false, false
	}

	// 7. Explicitly read-only tools across AGY, Claude, Codex, Pi
	switch lowTitle {
	case "read", "read_file", "view_file", "view_file_outline", "view_code_item",
		"grep", "grep_search", "search", "ripgrep",
		"glob", "find", "find_by_name", "ls", "list_dir", "list_directory",
		"websearch", "web_search", "search_web", "webfetch", "web_fetch", "read_url_content",
		"ask_question", "askuserquestion", "ask_user",
		"update_steps", "todowrite", "todoread", "tasklist", "taskget",
		"enterplanmode", "exitplanmode", "skill", "toolsearch",
		"list_resources", "read_resource", "listmcpresourcestool", "readmcpresourcetool",
		"send_message", "schedule", "manage_subagents",
		"collab:wait", "collab:closeagent",
		"thread_list", "session_claim_files", "session_release_files",
		"message_send", "session_messages", "task_status", "artifact_read", "artifact_publish":
		return toolClassReadOnly, nil, false, false
	}

	// 8. Subagent invocations: read-only ONLY for explicitly read-only subagent types
	if lowTitle == "vortex:subagent" {
		if isReadOnlyVortexSubagentPayload(text, false) {
			return toolClassReadOnly, nil, false, false
		}
		return toolClassMutating, nil, false, false
	}
	switch lowTitle {
	case "invoke_subagent", "agent", "task":
		subType := strings.ToLower(strings.TrimSpace(extractAttributionJSONString(text,
			"TypeName", "typeName", "type_name", "subagent_type", "subagentType", "type")))
		switch subType {
		case "research", "explore", "plan":
			return toolClassReadOnly, nil, false, false
		default:
			return toolClassMutating, nil, false, false
		}
	}

	// 9. AGY `call_mcp_tool` wrapper: check ServerName + ToolName
	if lowTitle == "call_mcp_tool" {
		server := strings.ToLower(strings.TrimSpace(extractAttributionJSONString(text, "ServerName", "serverName", "server_name", "server")))
		toolName := strings.ToLower(strings.TrimSpace(extractAttributionJSONString(text, "ToolName", "toolName", "tool_name", "tool")))
		if isReadOnlyVortexMCPCall(server, toolName, text, true) {
			return toolClassReadOnly, nil, false, false
		}
		return toolClassMutating, nil, false, false
	}

	// 10. Direct MCP tool names (`vortex / thread_list`, `mcp__vortex__thread_list`, `vortex.thread_list`)
	if server, toolName, ok := splitMCPServerTool(trimmedTitle); ok {
		if isReadOnlyVortexMCPCall(server, toolName, text, false) {
			return toolClassReadOnly, nil, false, false
		}
		return toolClassMutating, nil, false, false
	}

	// 11. Unknown / custom tools default conservatively to mutating so we never drop real changes.
	return toolClassMutating, nil, false, false
}

func isReadOnlyVortexMCPCall(server, toolName, text string, wrapped bool) bool {
	if isReadOnlyVortexMCP(server, toolName) {
		return true
	}
	if server == "vortex" && toolName == "delegate_task" {
		return isReadOnlyVortexSubagentPayload(text, wrapped)
	}
	return false
}

func isReadOnlyVortexSubagentPayload(raw string, wrapped bool) bool {
	obj, _ := splitLeadingJSON(raw)
	if obj == nil {
		return false
	}
	checkObj := func(m map[string]any) bool {
		if m == nil {
			return false
		}
		for k, v := range m {
			switch strings.ToLower(strings.TrimSpace(k)) {
			case "readonly", "read_only":
				if b, ok := v.(bool); ok && b {
					return true
				}
			case "mode":
				if s, ok := v.(string); ok {
					switch strings.ToLower(strings.TrimSpace(s)) {
					case "readonly", "read-only", "read_only", "review", "ro":
						return true
					}
				}
			}
		}
		return false
	}
	if checkObj(obj) {
		return true
	}
	if wrapped {
		for _, argKey := range []string{"Arguments", "arguments", "Args", "args"} {
			if sub, ok := obj[argKey].(map[string]any); ok && checkObj(sub) {
				return true
			}
		}
	}
	return false
}

func isReadOnlyVortexMCP(server, toolName string) bool {
	if server != "vortex" {
		return false
	}
	switch toolName {
	case "ask_user", "thread_list", "session_claim_files", "session_release_files",
		"message_send", "session_messages", "task_status", "artifact_read", "artifact_publish",
		"list_agents", "subagent_status", "subagent_wait", "subagent_followup", "subagent_cancel":
		return true
	default:
		return false
	}
}

func splitMCPServerTool(title string) (string, string, bool) {
	low := strings.ToLower(strings.TrimSpace(title))
	if rest, ok := strings.CutPrefix(low, "mcp__"); ok {
		if srv, tl, ok := strings.Cut(rest, "__"); ok && srv != "" && tl != "" {
			return srv, tl, true
		}
	}
	if srv, tl, ok := strings.Cut(low, " / "); ok {
		srv = strings.TrimSpace(srv)
		tl = strings.TrimSpace(tl)
		if srv != "" && tl != "" {
			return srv, tl, true
		}
	}
	if srv, tl, ok := strings.Cut(low, "."); ok {
		if srv == "vortex" && tl != "" {
			return srv, tl, true
		}
	}
	return "", "", false
}

func extractStructuredEditPaths(raw, worktree string) ([]string, bool) {
	var out []string
	foundAnyRaw := false
	seen := make(map[string]struct{}, 4)
	add := func(cand string) {
		trimmed := strings.TrimSpace(strings.Trim(cand, `"'`))
		if trimmed == "" || trimmed == "/dev/null" || trimmed == "NUL" {
			return
		}
		foundAnyRaw = true
		norm, ok := normalizeWorkspaceRelPath(worktree, trimmed)
		if !ok {
			return
		}
		k := workspaceRelKey(norm)
		if _, dup := seen[k]; dup {
			return
		}
		seen[k] = struct{}{}
		out = append(out, norm)
	}

	obj, trailing := splitLeadingJSON(raw)
	if obj != nil {
		for _, k := range []string{
			"file_path", "filePath", "path", "targetFile", "target_file",
			"notebook_path", "notebookPath",
			"source", "source_path", "sourcePath", "old_path", "oldPath",
			"destination", "target_path", "targetPath", "new_path", "newPath",
		} {
			if v := lookupCaseInsensitiveString(obj, k); v != "" {
				add(v)
			}
		}
		for _, listKey := range []string{"files", "paths", "edits"} {
			if arr, ok := lookupCaseInsensitiveSlice(obj, listKey); ok {
				for _, item := range arr {
					switch v := item.(type) {
					case string:
						add(v)
					case map[string]any:
						for _, fk := range []string{"file_path", "filePath", "path", "targetFile", "target_file"} {
							if s := lookupCaseInsensitiveString(v, fk); s != "" {
								add(s)
							}
						}
					}
				}
			}
		}
		if patch := lookupCaseInsensitiveString(obj, "patch"); patch != "" {
			pPaths, pFound := extractDiffOrPatchPaths(patch, worktree)
			if pFound {
				foundAnyRaw = true
			}
			for _, p := range pPaths {
				add(p)
			}
		}
	} else if trimmed := strings.TrimSpace(raw); strings.HasPrefix(trimmed, "{") {
		// Streaming partial JSON fallback (e.g. Claude `input_json_delta`).
		for _, k := range []string{"file_path", "filePath", "path", "targetFile", "target_file", "notebook_path"} {
			if v := extractPartialJSONStringVal(trimmed, k); v != "" {
				add(v)
			}
		}
	}

	if !foundAnyRaw && strings.TrimSpace(trailing) != "" {
		tPaths, tFound := extractDiffOrPatchPaths(trailing, worktree)
		if tFound {
			foundAnyRaw = true
		}
		for _, p := range tPaths {
			add(p)
		}
	}
	return out, foundAnyRaw
}

func extractDiffOrPatchPaths(raw, worktree string) ([]string, bool) {
	text := raw
	if obj, trailing := splitLeadingJSON(raw); obj != nil {
		var parts []string
		for _, k := range []string{"patch", "input", "diff"} {
			if v := lookupCaseInsensitiveString(obj, k); v != "" {
				parts = append(parts, v)
			}
		}
		if strings.TrimSpace(trailing) != "" {
			parts = append(parts, trailing)
		}
		if len(parts) > 0 {
			text = strings.Join(parts, "\n")
		}
	}

	var out []string
	foundAnyRaw := false
	seen := make(map[string]struct{}, 8)
	add := func(cand string) {
		trimmed := strings.TrimSpace(strings.Trim(cand, `"'`))
		if trimmed == "" || trimmed == "/dev/null" || trimmed == "NUL" {
			return
		}
		foundAnyRaw = true
		norm, ok := normalizeWorkspaceRelPath(worktree, trimmed)
		if !ok {
			return
		}
		k := workspaceRelKey(norm)
		if _, dup := seen[k]; dup {
			return
		}
		seen[k] = struct{}{}
		out = append(out, norm)
	}

	prevBlank := true
	inFileBody := false
	for _, rawLine := range strings.Split(text, "\n") {
		line := strings.TrimSuffix(rawLine, "\r")
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			prevBlank = true
			inFileBody = false
			continue
		}
		// Codex / OpenCode apply_patch headers
		for _, pfx := range []string{
			"*** Add File:", "*** Update File:", "*** Delete File:", "*** Move to:",
		} {
			if rest, ok := strings.CutPrefix(trimmed, pfx); ok {
				add(strings.TrimSpace(rest))
				prevBlank = false
				inFileBody = true
				goto nextLine
			}
		}
		if strings.HasPrefix(trimmed, "*** ") {
			prevBlank = false
			continue
		}
		// Standard unified git diff headers
		if rest, ok := strings.CutPrefix(line, "+++ "); ok {
			p := strings.TrimSpace(rest)
			p = strings.TrimPrefix(p, "b/")
			add(p)
			prevBlank = false
			inFileBody = true
			continue
		}
		if rest, ok := strings.CutPrefix(line, "--- "); ok {
			p := strings.TrimSpace(rest)
			p = strings.TrimPrefix(p, "a/")
			add(p)
			prevBlank = false
			inFileBody = true
			continue
		}
		if rest, ok := strings.CutPrefix(line, "rename from "); ok {
			add(strings.TrimSpace(rest))
			prevBlank = false
			continue
		}
		if rest, ok := strings.CutPrefix(line, "rename to "); ok {
			add(strings.TrimSpace(rest))
			prevBlank = false
			continue
		}
		if strings.HasPrefix(line, "diff --git ") {
			// `diff --git a/foo b/foo`
			fields := strings.Fields(line)
			if len(fields) >= 4 {
				add(strings.TrimPrefix(fields[2], "a/"))
				add(strings.TrimPrefix(fields[3], "b/"))
			}
			prevBlank = false
			inFileBody = true
			continue
		}
		if strings.HasPrefix(line, "@@") || strings.HasPrefix(line, "+") ||
			strings.HasPrefix(line, "-") || strings.HasPrefix(line, " ") ||
			strings.HasPrefix(line, "index ") || strings.HasPrefix(line, "new file mode") ||
			strings.HasPrefix(line, "deleted file mode") || strings.HasPrefix(line, "old mode") ||
			strings.HasPrefix(line, "new mode") || strings.HasPrefix(line, "similarity index ") ||
			strings.HasPrefix(line, "Binary files ") || strings.HasPrefix(line, `\ No newline`) {
			prevBlank = false
			inFileBody = true
			continue
		}
		// Codex `formatFileChanges`: bare path header line before unified diff hunks.
		if prevBlank || !inFileBody {
			if looksLikeFilePathHeader(trimmed) {
				add(trimmed)
				inFileBody = true
			}
		}
		prevBlank = false
	nextLine:
	}
	return out, foundAnyRaw
}

func looksLikeFilePathHeader(s string) bool {
	if s == "" || len(s) > 400 || strings.ContainsAny(s, "\t<>|") {
		return false
	}
	if strings.HasPrefix(s, "{") || strings.HasPrefix(s, "[") {
		return false
	}
	// Reject prose sentences while accepting filenames with slashes, dots, or standard names.
	if strings.Contains(s, "  ") {
		return false
	}
	return strings.ContainsAny(s, `/\.`) || (!strings.ContainsRune(s, ' ') && len(s) <= 64)
}

func splitLeadingJSON(raw string) (map[string]any, string) {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(trimmed, "{") {
		return nil, raw
	}
	dec := json.NewDecoder(strings.NewReader(trimmed))
	var obj map[string]any
	if err := dec.Decode(&obj); err != nil {
		return nil, raw
	}
	offset := int(dec.InputOffset())
	trailing := ""
	if offset > 0 && offset < len(trimmed) {
		trailing = strings.TrimSpace(trimmed[offset:])
	}
	return obj, trailing
}

func lookupCaseInsensitiveString(obj map[string]any, key string) string {
	if v, ok := obj[key]; ok {
		if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	low := strings.ToLower(key)
	for k, v := range obj {
		if strings.ToLower(k) == low {
			if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	return ""
}

func lookupCaseInsensitiveSlice(obj map[string]any, key string) ([]any, bool) {
	if v, ok := obj[key]; ok {
		if arr, ok := v.([]any); ok {
			return arr, true
		}
	}
	low := strings.ToLower(key)
	for k, v := range obj {
		if strings.ToLower(k) == low {
			if arr, ok := v.([]any); ok {
				return arr, true
			}
		}
	}
	return nil, false
}

func extractAttributionJSONString(raw string, keys ...string) string {
	obj, _ := splitLeadingJSON(raw)
	if obj != nil {
		for _, k := range keys {
			if s := lookupCaseInsensitiveString(obj, k); s != "" {
				return s
			}
		}
		return ""
	}
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(trimmed, "{") {
		return ""
	}
	for _, k := range keys {
		if s := extractPartialJSONStringVal(trimmed, k); s != "" {
			return s
		}
	}
	return ""
}

func extractPartialJSONStringVal(raw, key string) string {
	needle := `"` + strings.ToLower(key) + `"`
	idx := strings.Index(strings.ToLower(raw), needle)
	if idx < 0 {
		return ""
	}
	rest := raw[idx+len(needle):]
	colon := strings.IndexByte(rest, ':')
	if colon < 0 {
		return ""
	}
	rest = strings.TrimLeft(rest[colon+1:], " \t\r\n")
	if !strings.HasPrefix(rest, `"`) {
		return ""
	}
	var out strings.Builder
	escaped := false
	for i := 1; i < len(rest); i++ {
		ch := rest[i]
		if escaped {
			switch ch {
			case 'n':
				out.WriteByte('\n')
			case 'r':
				out.WriteByte('\r')
			case 't':
				out.WriteByte('\t')
			default:
				out.WriteByte(ch)
			}
			escaped = false
			continue
		}
		if ch == '\\' {
			escaped = true
			continue
		}
		if ch == '"' {
			break
		}
		out.WriteByte(ch)
	}
	return strings.TrimSpace(out.String())
}

// ============================================================================
// Conservative Shell Command Classifier (Read-Only vs Pure Verify vs Mutating)
// ============================================================================

var (
	attrQuotedShellLauncherRe = regexp.MustCompile(`(?i)^(?:"[^"]*(?:powershell|pwsh|cmd|bash|zsh|sh)(?:\.exe)?"|'[^']*(?:powershell|pwsh|cmd|bash|zsh|sh)(?:\.exe)?'|(?:[a-z]:[\\/]+|/)(?:[^\s]*[\\/]+)?(?:powershell|pwsh|cmd|bash|zsh|sh)(?:\.exe)?|(?:powershell|pwsh|cmd|bash|zsh|sh)(?:\.exe)?)\s+(?:(?:-NoProfile|-NoLogo|-NonInteractive|-ExecutionPolicy\s+\S+|-WindowStyle\s+\S+)\s+)*(?:-(?:l?c|Command)|/[cCkK])\s+`)
	attrPSBoilerplateRe       = regexp.MustCompile(`(?i)^(?:\[Console\]::(?:Output|Input)Encoding\s*=\s*[^;\n]+[;\s]*|\$OutputEncoding\s*=\s*[^;\n]+[;\s]*|\$ErrorActionPreference\s*=\s*[^;\n]+[;\s]*|chcp\s+65001(?:\s*(?:>\s*\$null|\|\s*Out-Null))?[;\s]*)+`)
)

func unwrapShellForAttribution(raw string) (string, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", false
	}
	low := strings.ToLower(s)
	if strings.Contains(low, "-encodedcommand") || strings.Contains(low, " -enc ") {
		return "", false
	}
	if strings.HasPrefix(s, `"`) && strings.Contains(s, `\\`) {
		if end := strings.IndexByte(s[1:], '"'); end > 0 {
			s = strings.ReplaceAll(s[:end+2], `\\`, `\`) + s[end+2:]
		}
	}
	if loc := attrQuotedShellLauncherRe.FindStringIndex(s); loc != nil {
		inner := strings.TrimSpace(s[loc[1]:])
		if len(inner) >= 2 {
			first, last := inner[0], inner[len(inner)-1]
			if first == '\'' && last == '\'' {
				inner = strings.ReplaceAll(inner[1:len(inner)-1], "''", "'")
			} else if first == '"' && last == '"' {
				inner = unescapeDoubleQuoted(inner[1 : len(inner)-1])
			}
		}
		s = inner
	}
	for {
		next := strings.TrimSpace(attrPSBoilerplateRe.ReplaceAllString(s, ""))
		if next == s {
			break
		}
		s = next
	}
	return strings.TrimSpace(s), strings.TrimSpace(s) != ""
}

func unescapeDoubleQuoted(s string) string {
	if !strings.ContainsRune(s, '\\') {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) {
			switch s[i+1] {
			case '"', '\\', '$', '`':
				b.WriteByte(s[i+1])
				i++
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

func classifyShellCommandForAttribution(rawCmd string) observedToolClass {
	cmd, ok := unwrapShellForAttribution(rawCmd)
	if !ok {
		return toolClassMutating
	}
	if hasUnsafeShellRedirOrSubshell(cmd) {
		return toolClassMutating
	}
	segments := splitAllShellSegments(cmd)
	if len(segments) == 0 {
		return toolClassMutating
	}
	worst := toolClassReadOnly
	for _, seg := range segments {
		cls := classifySingleShellSegment(seg)
		if cls == toolClassMutating {
			return toolClassMutating
		}
		if cls > worst {
			worst = cls
		}
	}
	return worst
}

func isHarmlessRedirAt(s string, gtIdx int) (endIdx int, ok bool) {
	// Reject `>>` append redirection unless targeting null.
	j := gtIdx + 1
	if j < len(s) && s[j] == '>' {
		j++
	}
	// fd-to-fd redirection like `2>&1` or `1>&2`
	if j < len(s) && s[j] == '&' {
		k := j + 1
		if k < len(s) && (s[k] == '1' || s[k] == '2') {
			next := k + 1
			if next == len(s) || isShellRedirBoundary(s[next]) {
				return next, true
			}
		}
		return 0, false
	}
	for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
		j++
	}
	rest := s[j:]
	for _, target := range []string{"/dev/null", "$null", "nul", "NUL"} {
		if len(rest) >= len(target) && strings.EqualFold(rest[:len(target)], target) {
			next := j + len(target)
			if next == len(s) || isShellRedirBoundary(s[next]) {
				return next, true
			}
		}
	}
	return 0, false
}

func isShellRedirBoundary(b byte) bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == ';' || b == '|' || b == '&'
}

func hasUnsafeShellRedirOrSubshell(cmd string) bool {
	var inSingle, inDouble, escaped bool
	for i := 0; i < len(cmd); i++ {
		ch := cmd[i]
		if escaped {
			escaped = false
			continue
		}
		if ch == '\\' && !inSingle {
			escaped = true
			continue
		}
		if ch == '\'' && !inDouble {
			inSingle = !inSingle
			continue
		}
		if ch == '"' && !inSingle {
			inDouble = !inDouble
			continue
		}
		if !inSingle {
			// Command substitution `$()` or backticks can execute arbitrary commands inside double quotes too.
			if ch == '`' || (ch == '$' && i+1 < len(cmd) && cmd[i+1] == '(') {
				return true
			}
		}
		if inSingle || inDouble {
			continue
		}
		if ch == '>' {
			if endIdx, ok := isHarmlessRedirAt(cmd, i); ok {
				i = endIdx - 1
				continue
			}
			return true
		}
		// Heredoc `<<` or PowerShell here-string `@'` / `@"` often feeds mutating inline scripts.
		if ch == '<' && i+1 < len(cmd) && cmd[i+1] == '<' {
			return true
		}
		if ch == '@' && i+1 < len(cmd) && (cmd[i+1] == '\'' || cmd[i+1] == '"') {
			return true
		}
	}
	return false
}

// splitAllShellSegments splits a shell command on unquoted `;`, `&&`, `||`, `|`, and `\n`
// so EVERY command in a chain or pipeline is inspected individually.
func splitAllShellSegments(cmd string) []string {
	var out []string
	var cur strings.Builder
	var inSingle, inDouble, escaped bool
	flush := func() {
		if s := strings.TrimSpace(cur.String()); s != "" {
			out = append(out, s)
		}
		cur.Reset()
	}
	for i := 0; i < len(cmd); i++ {
		ch := cmd[i]
		if escaped {
			cur.WriteByte(ch)
			escaped = false
			continue
		}
		if ch == '\\' && !inSingle {
			cur.WriteByte(ch)
			escaped = true
			continue
		}
		if ch == '\'' && !inDouble {
			inSingle = !inSingle
			cur.WriteByte(ch)
			continue
		}
		if ch == '"' && !inSingle {
			inDouble = !inDouble
			cur.WriteByte(ch)
			continue
		}
		if !inSingle && !inDouble {
			switch ch {
			case ';', '\n':
				flush()
				continue
			case '|':
				flush()
				if i+1 < len(cmd) && cmd[i+1] == '|' {
					i++
				}
				continue
			case '&':
				if i+1 < len(cmd) && cmd[i+1] == '&' {
					flush()
					i++
					continue
				}
			}
		}
		cur.WriteByte(ch)
	}
	flush()
	return out
}

func tokenizeShellSegment(seg string) []string {
	var tokens []string
	var cur strings.Builder
	var inSingle, inDouble, escaped bool
	flush := func() {
		if cur.Len() > 0 {
			tokens = append(tokens, cur.String())
			cur.Reset()
		}
	}
	for i := 0; i < len(seg); i++ {
		ch := seg[i]
		if escaped {
			cur.WriteByte(ch)
			escaped = false
			continue
		}
		if ch == '\\' && !inSingle {
			escaped = true
			continue
		}
		if ch == '\'' && !inDouble {
			inSingle = !inSingle
			continue
		}
		if ch == '"' && !inSingle {
			inDouble = !inDouble
			continue
		}
		if !inSingle && !inDouble && (ch == ' ' || ch == '\t' || ch == '\r') {
			flush()
			continue
		}
		cur.WriteByte(ch)
	}
	flush()
	// Strip leading KEY=VALUE env assignments (e.g. `CGO_ENABLED=0 go test ./...`).
	start := 0
	for start < len(tokens) && strings.Contains(tokens[start], "=") && !strings.HasPrefix(tokens[start], "-") {
		start++
	}
	if start > 0 && start < len(tokens) {
		tokens = tokens[start:]
	}
	return tokens
}

func classifySingleShellSegment(seg string) observedToolClass {
	tokens := tokenizeShellSegment(seg)
	if len(tokens) == 0 {
		return toolClassReadOnly
	}
	// PowerShell comment-only line
	if strings.HasPrefix(tokens[0], "#") {
		return toolClassReadOnly
	}
	rawBin := strings.ToLower(path.Base(strings.ReplaceAll(tokens[0], `\`, `/`)))
	bin := strings.TrimSuffix(rawBin, ".exe")
	args := tokens[1:]

	switch bin {
	case "cd", "pushd", "popd", "set-location", "sl", "pwd", "get-location", "gl",
		"cat", "head", "tail", "nl", "less", "more", "bat", "wc", "stat", "file",
		"ls", "dir", "tree", "echo", "printf", "which", "where", "type",
		"test", "[", "true", "false", "realpath", "readlink", "dirname", "basename",
		"env", "printenv", "uname", "whoami", "hostname", "date", "id",
		"diff", "cmp", "comm", "md5sum", "sha256sum", "shasum", "strings", "hexdump", "od", "xxd",
		"du", "df", "ps", "pgrep", "lsof",
		"rg", "grep", "egrep", "fgrep", "ag", "ack", "findstr", "uniq", "cut", "tr", "jq", "column", "rev", "tac",
		"get-content", "gc", "get-childitem", "gci", "select-string", "sls",
		"select-object", "select", "where-object", "?", "measure-object", "measure",
		"sort-object", "format-table", "ft", "format-list", "fl", "format-wide", "fw",
		"out-string", "out-null", "write-output", "write-host", "test-path", "resolve-path",
		"get-item", "gi", "get-itemproperty", "gp", "get-command", "gcm",
		"get-process", "gps", "get-service", "gsv", "get-date", "get-filehash",
		"convertfrom-json", "convertto-json", "group-object", "group":
		return toolClassReadOnly

	case "sort":
		for _, a := range args {
			low := strings.ToLower(a)
			if low == "-o" || strings.HasPrefix(low, "-o") || low == "--output" || strings.HasPrefix(low, "--output=") {
				return toolClassMutating
			}
		}
		return toolClassReadOnly

	case "sed", "yq":
		for _, a := range args {
			low := strings.ToLower(a)
			if low == "-i" || strings.HasPrefix(low, "-i") || low == "--in-place" || strings.HasPrefix(low, "--in-place=") || low == "--inplace" {
				return toolClassMutating
			}
		}
		return toolClassReadOnly

	case "find":
		for _, a := range args {
			switch strings.ToLower(a) {
			case "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls":
				return toolClassMutating
			}
		}
		return toolClassReadOnly

	case "fd":
		for _, a := range args {
			switch strings.ToLower(a) {
			case "-x", "--exec", "--exec-batch":
				return toolClassMutating
			}
			if a == "-X" {
				return toolClassMutating
			}
		}
		return toolClassReadOnly

	case "command":
		if len(args) > 0 && (args[0] == "-v" || args[0] == "-V") {
			return toolClassReadOnly
		}
		return toolClassMutating

	case "git":
		return classifyGitCommand(args)

	case "gh":
		return classifyGHCommand(args)

	case "go":
		return classifyGoCommand(args)

	case "gofmt":
		for _, a := range args {
			if a == "-w" {
				return toolClassMutating
			}
		}
		return toolClassReadOnly

	case "tsc":
		for _, a := range args {
			if strings.EqualFold(a, "--noemit") {
				return toolClassVerify
			}
		}
		return toolClassMutating

	case "npx":
		if len(args) > 0 {
			switch strings.ToLower(args[0]) {
			case "tsc", "eslint", "vitest", "jest":
				return classifySingleShellSegment(strings.Join(args, " "))
			}
		}
		return toolClassMutating

	case "python", "python3", "py":
		if len(args) >= 2 && args[0] == "-m" {
			mod := strings.ToLower(args[1])
			if mod == "pytest" || mod == "unittest" {
				for _, a := range args[2:] {
					low := strings.ToLower(a)
					if low == "-u" || low == "--update" || low == "--snapshot-update" {
						return toolClassMutating
					}
				}
				return toolClassVerify
			}
		}
		return toolClassMutating

	case "eslint", "golangci-lint":
		for _, a := range args {
			low := strings.ToLower(a)
			if low == "--fix" || low == "--fix-dry-run" || strings.HasPrefix(low, "--fix=") || low == "-o" {
				return toolClassMutating
			}
		}
		return toolClassVerify

	case "pytest", "vitest", "jest":
		for _, a := range args {
			low := strings.ToLower(a)
			if low == "-u" || low == "--update" || low == "--updatesnapshot" || low == "--update-snapshots" || low == "--snapshot-update" || low == "-w" {
				return toolClassMutating
			}
		}
		return toolClassVerify

	case "cargo":
		if len(args) == 0 {
			return toolClassReadOnly
		}
		sub := strings.ToLower(args[0])
		switch sub {
		case "check", "test":
			return toolClassVerify
		case "clippy":
			for _, a := range args[1:] {
				if strings.EqualFold(a, "--fix") {
					return toolClassMutating
				}
			}
			return toolClassVerify
		case "metadata", "tree", "version":
			return toolClassReadOnly
		default:
			return toolClassMutating
		}

	case "npm", "pnpm", "yarn":
		if len(args) == 0 {
			return toolClassReadOnly
		}
		sub := strings.ToLower(args[0])
		if sub == "test" || (sub == "run" && len(args) >= 2 && strings.ToLower(args[1]) == "test") {
			for _, a := range args {
				low := strings.ToLower(a)
				if low == "-u" || low == "--update" || low == "--updatesnapshot" || low == "--update-snapshots" {
					return toolClassMutating
				}
			}
			return toolClassVerify
		}
		if sub == "ls" || sub == "list" || sub == "view" || sub == "info" || sub == "outdated" || sub == "why" || sub == "version" {
			return toolClassReadOnly
		}
		return toolClassMutating
	}

	return toolClassMutating
}

func classifyGitCommand(args []string) observedToolClass {
	i := 0
	for i < len(args) {
		a := args[i]
		switch {
		case a == "-C" || a == "-c" || a == "--git-dir" || a == "--work-tree" || a == "--namespace":
			i += 2
		case strings.HasPrefix(a, "--git-dir=") || strings.HasPrefix(a, "--work-tree=") ||
			a == "--no-pager" || a == "-P" || a == "--bare" || a == "--no-replace-objects":
			i++
		default:
			goto foundSub
		}
	}
foundSub:
	if i >= len(args) {
		return toolClassReadOnly
	}
	sub := strings.ToLower(args[i])
	rest := args[i+1:]
	for _, a := range rest {
		if a == "--output" || strings.HasPrefix(a, "--output=") {
			return toolClassMutating
		}
	}
	switch sub {
	case "status", "diff", "log", "show", "rev-parse", "rev-list", "ls-files", "ls-tree",
		"cat-file", "describe", "shortlog", "blame", "grep", "merge-base", "name-rev",
		"for-each-ref", "check-ignore", "check-attr", "count-objects", "var", "version", "help":
		return toolClassReadOnly
	case "branch":
		listOnly := len(rest) == 0
		for _, a := range rest {
			switch a {
			case "-d", "-D", "-m", "-M", "-c", "-C", "-f", "--force", "-u", "--delete", "--move", "--copy", "--set-upstream-to", "--unset-upstream", "--edit-description":
				return toolClassMutating
			case "-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose", "-l", "--list", "--show-current", "--contains", "--no-contains", "--merged", "--no-merged", "--format":
				listOnly = true
			default:
				if !strings.HasPrefix(a, "-") && !listOnly {
					// `git branch <new-branch>` creates a branch.
					return toolClassMutating
				}
			}
		}
		return toolClassReadOnly
	case "tag":
		if len(rest) == 0 {
			return toolClassReadOnly
		}
		for _, a := range rest {
			if a == "-l" || a == "--list" || a == "-v" || a == "--verify" {
				return toolClassReadOnly
			}
		}
		return toolClassMutating
	case "remote":
		if len(rest) == 0 {
			return toolClassReadOnly
		}
		switch strings.ToLower(rest[0]) {
		case "-v", "--verbose", "show", "get-url":
			return toolClassReadOnly
		default:
			return toolClassMutating
		}
	case "reflog":
		if len(rest) == 0 || strings.ToLower(rest[0]) == "show" || strings.ToLower(rest[0]) == "exists" {
			return toolClassReadOnly
		}
		return toolClassMutating
	case "config":
		for _, a := range rest {
			if a == "--get" || a == "--get-all" || a == "--get-regexp" || a == "--list" || a == "-l" {
				return toolClassReadOnly
			}
		}
		return toolClassMutating
	case "stash":
		if len(rest) > 0 && (strings.ToLower(rest[0]) == "list" || strings.ToLower(rest[0]) == "show") {
			return toolClassReadOnly
		}
		return toolClassMutating
	default:
		return toolClassMutating
	}
}

func classifyGHCommand(args []string) observedToolClass {
	if len(args) == 0 {
		return toolClassReadOnly
	}
	sub := strings.ToLower(args[0])
	if sub == "status" || sub == "version" {
		return toolClassReadOnly
	}
	if len(args) >= 2 {
		act := strings.ToLower(args[1])
		switch sub {
		case "pr", "issue", "run", "workflow", "release", "repo":
			switch act {
			case "view", "list", "diff", "checks", "status":
				return toolClassReadOnly
			}
		case "auth":
			if act == "status" {
				return toolClassReadOnly
			}
		}
	}
	return toolClassMutating
}

func classifyGoCommand(args []string) observedToolClass {
	if len(args) == 0 {
		return toolClassReadOnly
	}
	sub := strings.ToLower(args[0])
	rest := args[1:]
	switch sub {
	case "list", "version", "env", "doc":
		return toolClassReadOnly
	case "vet":
		return toolClassVerify
	case "test":
		for _, a := range rest {
			low := strings.ToLower(a)
			if low == "-update" || low == "--update" || low == "-o" ||
				strings.HasPrefix(low, "-o=") ||
				strings.HasPrefix(low, "-cpuprofile") ||
				strings.HasPrefix(low, "-memprofile") ||
				strings.HasPrefix(low, "-blockprofile") ||
				strings.HasPrefix(low, "-mutexprofile") ||
				strings.HasPrefix(low, "-trace") ||
				strings.HasPrefix(low, "-coverprofile") {
				return toolClassMutating
			}
		}
		return toolClassVerify
	case "build":
		hasWildcard := false
		for _, a := range rest {
			low := strings.ToLower(a)
			if low == "-o" || strings.HasPrefix(low, "-o=") {
				return toolClassMutating
			}
			if a == "./..." || strings.HasSuffix(a, "/...") || a == "..." {
				hasWildcard = true
			}
		}
		if hasWildcard {
			return toolClassVerify
		}
		return toolClassMutating
	default:
		return toolClassMutating
	}
}
