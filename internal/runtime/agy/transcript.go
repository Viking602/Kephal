package agy

import (
	"bytes"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"
)

const maxAGYTranscriptOutputBytes = 64 * 1024

// agyTranscriptRootFn resolves the root directory where AGY CLI writes per-conversation
// transcripts (`<root>/<conversation_id>/.system_generated/logs/transcript_full.jsonl`).
// Overridden in tests.
var (
	agyTranscriptRootFn = defaultAGYTranscriptRoot
	agyIsolatedRootsMu  sync.RWMutex
	agyIsolatedRoots    []string
)

// RegisterIsolatedBrainRoot registers a Vortex-owned AGY brain root (e.g.
// <dataDir>/runtime-profiles/agy/state/brain) so legacy stream-json transcript
// syncing resolves conversations inside Vortex's isolated directory first.
func RegisterIsolatedBrainRoot(root string) {
	root = strings.TrimSpace(root)
	if root == "" {
		return
	}
	agyIsolatedRootsMu.Lock()
	defer agyIsolatedRootsMu.Unlock()
	for _, existing := range agyIsolatedRoots {
		if existing == root {
			return
		}
	}
	agyIsolatedRoots = append(agyIsolatedRoots, root)
}

func defaultAGYTranscriptRoot() string {
	if v := strings.TrimSpace(os.Getenv("VORTEX_AGY_BRAIN_DIR")); v != "" {
		return v
	}
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return ""
	}
	return filepath.Join(home, ".gemini", "antigravity-cli", "brain")
}

type agyTranscriptToolCall struct {
	PlannerStep int
	Name        string
	Path        string
	Args        json.RawMessage
	Used        bool
}

type agyTranscriptRecord struct {
	StepIndex int    `json:"step_index"`
	Type      string `json:"type"`
	Status    string `json:"status"`
	Thinking  string `json:"thinking"`
	Content   string `json:"content"`
	ToolCalls []struct {
		Name string          `json:"name"`
		Args json.RawMessage `json:"args"`
	} `json:"tool_calls"`
}

// agyTranscriptSync incrementally tails AGY's live `transcript_full.jsonl`
// (falling back to `transcript.jsonl`) to recover fields that `agy --output-format stream-json`
// omits on stdout: model thinking text, full edit_file/write_file arguments
// (Target, Replacement, Content, ReplacementChunks), and edit tool output summaries.
type agyTranscriptSync struct {
	convID           string
	path             string
	offset           int64
	partial          []byte
	thinkingByStep   map[int]string
	emittedThink     map[int]bool
	toolArgsByStep   map[int]*agyTranscriptToolCall
	plannerCalls     []*agyTranscriptToolCall
	toolOutputByStep map[int]string
}

func newAGYTranscriptSync() *agyTranscriptSync {
	return &agyTranscriptSync{
		thinkingByStep:   make(map[int]string, 8),
		emittedThink:     make(map[int]bool, 8),
		toolArgsByStep:   make(map[int]*agyTranscriptToolCall, 16),
		toolOutputByStep: make(map[int]string, 16),
	}
}

func resolveAGYTranscriptPath(convID string) string {
	cid := strings.TrimSpace(convID)
	if cid == "" || strings.ContainsAny(cid, `/\`) || cid == "." || cid == ".." {
		return ""
	}
	checkRoot := func(root string) string {
		root = strings.TrimSpace(root)
		if root == "" {
			return ""
		}
		logsDir := filepath.Join(root, cid, ".system_generated", "logs")
		full := filepath.Join(logsDir, "transcript_full.jsonl")
		if info, err := os.Stat(full); err == nil && !info.IsDir() {
			return full
		}
		compact := filepath.Join(logsDir, "transcript.jsonl")
		if info, err := os.Stat(compact); err == nil && !info.IsDir() {
			return compact
		}
		return ""
	}
	if p := checkRoot(agyTranscriptRootFn()); p != "" {
		return p
	}
	agyIsolatedRootsMu.RLock()
	roots := append([]string(nil), agyIsolatedRoots...)
	agyIsolatedRootsMu.RUnlock()
	for _, root := range roots {
		if p := checkRoot(root); p != "" {
			return p
		}
	}
	return ""
}

func (ts *agyTranscriptSync) sync(convID string) {
	if ts == nil {
		return
	}
	cid := strings.TrimSpace(convID)
	if cid == "" {
		cid = ts.convID
	}
	if cid == "" {
		return
	}
	if ts.convID != "" && ts.convID != cid {
		ts.reset(cid)
	} else {
		ts.convID = cid
	}
	p := resolveAGYTranscriptPath(cid)
	if p == "" {
		return
	}
	if ts.path != p {
		ts.path = p
		ts.offset = 0
		ts.partial = nil
	}
	f, err := os.Open(p)
	if err != nil {
		return
	}
	defer func() { _ = f.Close() }()

	info, err := f.Stat()
	if err != nil {
		return
	}
	if info.Size() < ts.offset {
		ts.offset = 0
		ts.partial = nil
	}
	if info.Size() == ts.offset {
		return
	}
	if ts.offset > 0 {
		if _, err := f.Seek(ts.offset, io.SeekStart); err != nil {
			return
		}
	}
	chunk, err := io.ReadAll(f)
	if err != nil || len(chunk) == 0 {
		return
	}
	ts.offset += int64(len(chunk))
	buf := append(ts.partial, chunk...)
	ts.partial = nil

	for len(buf) > 0 {
		nl := bytes.IndexByte(buf, '\n')
		if nl < 0 {
			ts.partial = append([]byte(nil), buf...)
			break
		}
		line := bytes.TrimSpace(buf[:nl])
		buf = buf[nl+1:]
		if len(line) == 0 {
			continue
		}
		ts.ingestLine(line)
	}
}

// seedExisting ingests any already-flushed transcript history at turn start (on `init`)
// and marks prior turns' thinking and tool calls as already consumed so resumed
// conversations never re-emit earlier turns' reasoning or mismatch prior tool args.
func (ts *agyTranscriptSync) seedExisting(convID string) {
	if ts == nil || strings.TrimSpace(convID) == "" {
		return
	}
	ts.sync(convID)
	for stepIdx := range ts.thinkingByStep {
		ts.emittedThink[stepIdx] = true
	}
	for _, call := range ts.plannerCalls {
		call.Used = true
	}
}

func (ts *agyTranscriptSync) reset(convID string) {
	ts.convID = convID
	ts.path = ""
	ts.offset = 0
	ts.partial = nil
	clear(ts.thinkingByStep)
	clear(ts.emittedThink)
	clear(ts.toolArgsByStep)
	ts.plannerCalls = nil
	clear(ts.toolOutputByStep)
}

func (ts *agyTranscriptSync) ingestLine(line []byte) {
	var rec agyTranscriptRecord
	if err := json.Unmarshal(line, &rec); err != nil {
		return
	}
	switch strings.ToUpper(strings.TrimSpace(rec.Type)) {
	case "PLANNER_RESPONSE":
		if th := strings.TrimSpace(rec.Thinking); th != "" {
			ts.thinkingByStep[rec.StepIndex] = th
		}
		for k, tc := range rec.ToolCalls {
			normArgs := normalizeAGYTranscriptArgs(tc.Args)
			if len(normArgs) == 0 {
				continue
			}
			call := &agyTranscriptToolCall{
				PlannerStep: rec.StepIndex,
				Name:        strings.TrimSpace(tc.Name),
				Path:        extractAGYArgsPath(normArgs),
				Args:        normArgs,
			}
			ts.toolArgsByStep[rec.StepIndex+1+k] = call
			ts.plannerCalls = append(ts.plannerCalls, call)
		}
	case "GENERIC":
		if out := stripAGYTranscriptTimestamps(rec.Content); out != "" {
			ts.toolOutputByStep[rec.StepIndex] = out
		}
	}
}

// normalizeAGYTranscriptArgs normalizes tool call arguments from transcript_full.jsonl
// (native JSON values) as well as compact transcript.jsonl (where values may be
// double-encoded JSON strings like `"\"line2\""`).
func normalizeAGYTranscriptArgs(raw json.RawMessage) json.RawMessage {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	var obj map[string]any
	if err := json.Unmarshal(trimmed, &obj); err != nil || len(obj) == 0 {
		return trimmed
	}
	changed := false
	for k, v := range obj {
		s, ok := v.(string)
		if !ok || len(s) < 2 || s[0] != '"' || s[len(s)-1] != '"' {
			continue
		}
		var unquoted string
		if json.Unmarshal([]byte(s), &unquoted) == nil {
			obj[k] = unquoted
			changed = true
		}
	}
	if !changed {
		return trimmed
	}
	b, err := json.Marshal(obj)
	if err != nil {
		return trimmed
	}
	return b
}

func extractAGYArgsPath(raw json.RawMessage) string {
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return ""
	}
	for _, k := range []string{"Path", "path", "TargetFile", "target_file", "file_path", "filePath"} {
		if v, ok := obj[k]; ok {
			if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	return ""
}

func stripAGYTranscriptTimestamps(content string) string {
	norm := strings.ReplaceAll(content, "\r\n", "\n")
	lines := strings.Split(norm, "\n")
	start := 0
	for start < len(lines) {
		t := strings.TrimSpace(lines[start])
		if t == "" || strings.HasPrefix(t, "Created At:") || strings.HasPrefix(t, "Completed At:") {
			start++
			continue
		}
		break
	}
	out := strings.TrimSpace(strings.Join(lines[start:], "\n"))
	if len(out) > maxAGYTranscriptOutputBytes {
		cut := maxAGYTranscriptOutputBytes
		for cut > 0 && !utf8.RuneStart(out[cut]) {
			cut--
		}
		out = out[:cut]
	}
	return out
}

func (ts *agyTranscriptSync) markThinkingEmitted(stepIdx int) {
	if ts != nil {
		ts.emittedThink[stepIdx] = true
	}
}

func (ts *agyTranscriptSync) takeThinking(stepIdx int) string {
	if ts == nil || ts.emittedThink[stepIdx] {
		return ""
	}
	th := strings.TrimSpace(ts.thinkingByStep[stepIdx])
	if th == "" {
		return ""
	}
	ts.emittedThink[stepIdx] = true
	return th
}

func (ts *agyTranscriptSync) enrichToolParams(stepIdx int, toolName string, stdoutParams json.RawMessage) (json.RawMessage, int) {
	if ts == nil {
		return stdoutParams, -1
	}
	wantName := strings.TrimSpace(toolName)
	stdoutPath := extractAGYArgsPath(stdoutParams)
	var chosen *agyTranscriptToolCall

	if cand := ts.toolArgsByStep[stepIdx]; cand != nil && strings.EqualFold(cand.Name, wantName) {
		if stdoutPath == "" || cand.Path == "" || strings.EqualFold(cand.Path, stdoutPath) {
			chosen = cand
		}
	}
	if chosen == nil && wantName != "" {
		// Fallback if an intermediate system message shifted step_index relative to planner+1+k.
		// Scan forward so parallel calls to the same file bind in chronological order, and cache
		// the binding on stepIdx so the subsequent DONE frame reuses the exact same arguments.
		for i := 0; i < len(ts.plannerCalls); i++ {
			cand := ts.plannerCalls[i]
			if cand.Used || !strings.EqualFold(cand.Name, wantName) {
				continue
			}
			if stdoutPath != "" && cand.Path != "" && !strings.EqualFold(cand.Path, stdoutPath) {
				continue
			}
			chosen = cand
			ts.toolArgsByStep[stepIdx] = chosen
			break
		}
	}
	if chosen == nil || len(chosen.Args) == 0 {
		return stdoutParams, -1
	}
	chosen.Used = true
	return mergeJSONParams(stdoutParams, chosen.Args), chosen.PlannerStep
}

func mergeJSONParams(stdoutRaw, txRaw json.RawMessage) json.RawMessage {
	sTrim := bytes.TrimSpace(stdoutRaw)
	tTrim := bytes.TrimSpace(txRaw)
	if len(sTrim) == 0 || bytes.Equal(sTrim, []byte("null")) {
		return tTrim
	}
	if len(tTrim) == 0 || bytes.Equal(tTrim, []byte("null")) {
		return sTrim
	}
	var sObj, tObj map[string]any
	if json.Unmarshal(sTrim, &sObj) != nil || json.Unmarshal(tTrim, &tObj) != nil {
		if len(tTrim) > len(sTrim) {
			return tTrim
		}
		return sTrim
	}
	merged := make(map[string]any, len(sObj)+len(tObj))
	for k, v := range tObj {
		merged[k] = v
	}
	for k, v := range sObj {
		// Keep stdout's value only if transcript didn't provide it or stdout is richer.
		if _, exists := merged[k]; !exists {
			merged[k] = v
		}
	}
	b, err := json.Marshal(merged)
	if err != nil {
		return tTrim
	}
	return b
}

func (ts *agyTranscriptSync) toolOutput(stepIdx int) string {
	if ts == nil {
		return ""
	}
	return strings.TrimSpace(ts.toolOutputByStep[stepIdx])
}
