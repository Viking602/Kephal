package extensions

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	"kephal/internal/pluginjs"
	agent "kephal/internal/runtime"
)

// SharedHookKey returns the canonical override key for an auto-discovered hook
// under ~/.agents/hooks.json or <repo>/.agents/hooks.json.
func SharedHookKey(origin domain.ExtensionOrigin, id string) string {
	s := strings.ToLower(strings.TrimSpace(id))
	if origin == domain.OriginProjectAgents {
		return "project-hook:" + s
	}
	return "shared-hook:" + s
}

// ProjectNativeHookKey returns the canonical override key for a hook imported
// from a project's own agent config file (e.g. .claude/settings.local.json).
func ProjectNativeHookKey(origin domain.ExtensionOrigin, id string) string {
	return "project-native-hook:" + string(origin) + ":" + strings.ToLower(strings.TrimSpace(id))
}

// projectNativeHookFiles lists, per runtime, the project-relative files whose
// hooks the runtime would normally load itself but which Kephal's isolated
// profile hides (Claude runs with --setting-sources=, Codex/Dim use a private
// home). Runtimes absent here have no project hook file Kephal knows how to read.
var projectNativeHookFiles = []struct {
	Runtime string
	Origin  domain.ExtensionOrigin
	Rel     []string
}{
	{"claude", domain.OriginProjectClaude, []string{".claude/settings.json", ".claude/settings.local.json"}},
	{"codex", domain.OriginProjectCodex, []string{".codex/hooks.json"}},
	{"dim", domain.OriginProjectDim, []string{".dimcode/hooks.json"}},
}

// ProjectNativeHookRuntimes reports which runtimes Kephal can import project-native hooks for.
func ProjectNativeHookRuntimes() []string {
	out := make([]string, 0, len(projectNativeHookFiles))
	for _, f := range projectNativeHookFiles {
		out = append(out, f.Runtime)
	}
	return out
}

// fileDisablesAllHooks reports whether a Claude-style settings document sets
// "disableAllHooks": true; the project explicitly turned its own hooks off.
func fileDisablesAllHooks(raw []byte) bool {
	var doc struct {
		DisableAllHooks bool `json:"disableAllHooks"`
	}
	return json.Unmarshal(raw, &doc) == nil && doc.DisableAllHooks
}

// DiscoverProjectNativeHooks reads hooks a project declares in its own agent
// config files (see projectNativeHookFiles). Each hook is bound to the runtime
// whose file declared it (its payload contract is that runtime's), runs through
// the unified shim (so it receives the DAG "extra" payload field), and can be
// disabled through SharedHookOverrides.
func DiscoverProjectNativeHooks(settings domain.ExtensionSettings, worktree string) []domain.HookItem {
	root := strings.TrimSpace(worktree)
	if root == "" || !settings.IsProjectNativeHooksEnabled() {
		return nil
	}
	var out []domain.HookItem
	for _, f := range projectNativeHookFiles {
		for _, rel := range f.Rel {
			path := filepath.Join(root, filepath.FromSlash(rel))
			raw, err := os.ReadFile(path)
			if err != nil || fileDisablesAllHooks(raw) {
				continue
			}
			for _, hk := range ParseHooksJSON(raw, f.Origin, path, "") {
				hk.ID = Slugify(filepath.Base(rel) + "-" + hk.ID)
				hk.Name = fmt.Sprintf("%s · %s", hk.Event, rel)
				// Run through `kephal hook-shim --runtime <rt>`: for Claude/Codex/Dim
				// the shim passes stdout, stderr and the exit code straight through
				// (exit 2 = block) and adds the DAG "extra" object to the payload.
				hk.Mode = domain.HookModeUnified
				hk.Runtimes = []string{f.Runtime}
				key := ProjectNativeHookKey(f.Origin, hk.ID)
				if settings.SharedHookOverrides[key].Disabled {
					hk.Enabled = false
				}
				out = append(out, domain.HookItem{Key: key, Config: hk.Clone()})
			}
		}
	}
	return out
}

// HookScopeAllows reports whether a hook's project scope matches the session's
// repository (projectPath) or checkout (worktree). Unscoped hooks always match.
func HookScopeAllows(hk domain.HookConfig, projectPath, worktree string) bool {
	scope := canonicalDirKey(hk.ProjectPath)
	if scope == "" {
		return true
	}
	for _, candidate := range []string{projectPath, worktree} {
		if k := canonicalDirKey(candidate); k != "" && k == scope {
			return true
		}
	}
	return false
}

// HookSourceOf classifies where a resolved hook item came from.
func HookSourceOf(item domain.HookItem) domain.HookSource {
	switch {
	case item.PluginID != "" || strings.HasPrefix(item.Key, "plugin:"):
		return domain.HookSourcePlugin
	case strings.HasPrefix(item.Key, "builtin-hook:"):
		return domain.HookSourceBuiltin
	case domain.RuntimeIDFromHostOrigin(item.Config.Origin) != "":
		return domain.HookSourceHost
	case item.Config.Origin == domain.OriginSharedAgents:
		return domain.HookSourceShared
	case item.Config.Origin == domain.OriginProjectAgents || domain.RuntimeIDFromProjectOrigin(item.Config.Origin) != "":
		return domain.HookSourceProject
	default:
		return domain.HookSourceKephal
	}
}

// ActiveHooksSummary converts resolved hook items into the per-runtime summary
// shown in Settings ("which hooks does this session get, and from where").
func ActiveHooksSummary(items []domain.HookItem) []domain.ActiveHook {
	if len(items) == 0 {
		return nil
	}
	out := make([]domain.ActiveHook, 0, len(items))
	for _, it := range items {
		name := it.Config.Name
		if name == "" {
			name = it.Config.ID
		}
		out = append(out, domain.ActiveHook{
			Key:        it.Key,
			Name:       name,
			Event:      it.Config.Event,
			Matcher:    it.Config.Matcher,
			Source:     HookSourceOf(it),
			Origin:     it.Config.Origin,
			SourcePath: it.Config.SourcePath,
			PluginID:   it.PluginID,
		})
	}
	return out
}

// ManagedHookKey returns the canonical key for a Kephal-managed hook.
func ManagedHookKey(id string) string {
	return "managed-hook:" + strings.ToLower(strings.TrimSpace(id))
}

type rawHookHandler struct {
	Type    string `json:"type"`
	Command string `json:"command"`
	Timeout int    `json:"timeout"`
}

type rawHookGroup struct {
	Matcher string           `json:"matcher"`
	Hooks   []rawHookHandler `json:"hooks"`
	// Flat AGY handler format (no nested hooks array)
	Type    string `json:"type"`
	Command string `json:"command"`
	Timeout int    `json:"timeout"`
}

// ParseHooksJSONFile reads either Claude/Codex format (`{"hooks": {"PreToolUse": [...]}}`)
// or AGY named-hook format (`{"lint-checker": {"enabled": true, "PreToolUse": [...]}}`)
// and returns normalized HookConfig entries.
func ParseHooksJSONFile(path string, origin domain.ExtensionOrigin, pluginRoot string) []domain.HookConfig {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	return ParseHooksJSON(raw, origin, path, pluginRoot)
}

// ParseHooksJSON parses a JSON hooks payload in either Claude/Codex or AGY format.
func ParseHooksJSON(raw []byte, origin domain.ExtensionOrigin, sourcePath, pluginRoot string) []domain.HookConfig {
	var top map[string]json.RawMessage
	if err := json.Unmarshal(raw, &top); err != nil || len(top) == 0 {
		return nil
	}

	var out []domain.HookConfig
	seq := 0

	appendEventGroups := func(groupName string, enabled bool, evRaw string, rawGroups json.RawMessage) {
		ev := domain.NormalizeHookEvent(domain.HookEvent(evRaw))
		if ev == "" {
			return
		}
		var groups []rawHookGroup
		if err := json.Unmarshal(rawGroups, &groups); err != nil {
			return
		}
		for _, g := range groups {
			// Flat handler object (AGY SessionStart / PreInvocation / Stop)
			if strings.TrimSpace(g.Command) != "" && len(g.Hooks) == 0 {
				g.Hooks = []rawHookHandler{{Type: g.Type, Command: g.Command, Timeout: g.Timeout}}
			}
			for _, h := range g.Hooks {
				if h.Type != "" && !strings.EqualFold(h.Type, "command") {
					continue
				}
				cmd := strings.TrimSpace(expandPluginVars(h.Command, pluginRoot))
				if cmd == "" {
					continue
				}
				seq++
				baseName := groupName
				if baseName == "" {
					baseName = string(ev)
				}
				id := Slugify(fmt.Sprintf("%s-%s-%d", baseName, ev, seq))
				mode := domain.HookModeNative
				if origin == domain.OriginSharedAgents || origin == domain.OriginProjectAgents || origin == domain.OriginKephal {
					mode = domain.HookModeUnified
				}
				out = append(out, domain.HookConfig{
					ID:         id,
					Name:       baseName,
					Event:      ev,
					Matcher:    strings.TrimSpace(g.Matcher),
					Command:    cmd,
					Cwd:        pluginRoot,
					TimeoutSec: h.Timeout,
					Mode:       mode,
					Origin:     origin,
					SourcePath: sourcePath,
					Enabled:    enabled,
				})
			}
		}
	}

	// Format 1: Claude / Codex {"hooks": { "<Event>": [...] }}
	if hooksBlob, ok := top["hooks"]; ok {
		var byEvent map[string]json.RawMessage
		if json.Unmarshal(hooksBlob, &byEvent) == nil {
			evKeys := make([]string, 0, len(byEvent))
			for k := range byEvent {
				evKeys = append(evKeys, k)
			}
			sort.Strings(evKeys)
			for _, evName := range evKeys {
				appendEventGroups("", true, evName, byEvent[evName])
			}
			return out
		}
	}

	// Format 2: AGY {"hook-name": {"enabled": true, "PreToolUse": [...], "Stop": [...]}}
	names := make([]string, 0, len(top))
	for k := range top {
		names = append(names, k)
	}
	sort.Strings(names)
	for _, name := range names {
		var spec map[string]json.RawMessage
		if json.Unmarshal(top[name], &spec) != nil {
			continue
		}
		enabled := true
		if enRaw, ok := spec["enabled"]; ok {
			var b bool
			if json.Unmarshal(enRaw, &b) == nil {
				enabled = b
			}
		}
		evKeys := make([]string, 0, len(spec))
		for k := range spec {
			if k == "enabled" {
				continue
			}
			evKeys = append(evKeys, k)
		}
		sort.Strings(evKeys)
		for _, evName := range evKeys {
			appendEventGroups(name, enabled, evName, spec[evName])
		}
	}
	return out
}

// DiscoverVisibleHooks discovers all lifecycle hooks visible and manageable in Kephal:
// project .agents/hooks.json, the project's native agent hook files (when
// ExtensionSettings.ProjectNativeHooks is on), global ~/.agents/hooks.json, and
// Kephal-managed hooks. Managed hooks scoped to another project are still listed
// here (so Settings can edit them); buildResolvedPlan applies the scope.
func DiscoverVisibleHooks(settings domain.ExtensionSettings, home, worktree string) []domain.HookItem {
	var out []domain.HookItem
	seenKey := make(map[string]struct{})

	for _, hk := range settings.Hooks {
		key := ManagedHookKey(hk.ID)
		if _, dup := seenKey[key]; dup {
			continue
		}
		seenKey[key] = struct{}{}
		out = append(out, domain.HookItem{
			Key:    key,
			Config: hk.Clone(),
		})
	}

	addShared := func(path string, origin domain.ExtensionOrigin) {
		for _, hk := range ParseHooksJSONFile(path, origin, "") {
			key := SharedHookKey(origin, hk.ID)
			if _, dup := seenKey[key]; dup {
				continue
			}
			seenKey[key] = struct{}{}
			ov := settings.SharedHookOverrides[key]
			hk.Enabled = hk.Enabled && !ov.Disabled
			hk.Runtimes = domain.NormalizeRuntimeFilter(ov.Runtimes)
			out = append(out, domain.HookItem{
				Key:    key,
				Config: hk.Clone(),
			})
		}
	}

	for _, root := range ProjectAgentsRoots(worktree) {
		addShared(filepath.Join(root, "hooks.json"), domain.OriginProjectAgents)
	}
	for _, it := range DiscoverProjectNativeHooks(settings, worktree) {
		if _, dup := seenKey[it.Key]; dup {
			continue
		}
		seenKey[it.Key] = struct{}{}
		out = append(out, it)
	}
	for _, root := range SharedAgentsRoots(home) {
		addShared(filepath.Join(root, "hooks.json"), domain.OriginSharedAgents)
	}

	sort.SliceStable(out, func(i, j int) bool {
		pi, pj := originRank(out[i].Config.Origin), originRank(out[j].Config.Origin)
		if pi != pj {
			return pi < pj
		}
		if out[i].Config.Event != out[j].Config.Event {
			return out[i].Config.Event < out[j].Config.Event
		}
		return strings.ToLower(out[i].Config.Name) < strings.ToLower(out[j].Config.Name)
	})
	return out
}

// hookSignature identifies "the same hook" across sources. The matcher is part
// of it: plugins such as context-mode register one script for several matchers.
func hookSignature(hk domain.HookConfig) string {
	return string(domain.NormalizeHookEvent(hk.Event)) + "\x00" + strings.TrimSpace(hk.Matcher) + "\x00" + strings.TrimSpace(hk.Command)
}

// hostHookFiles lists the host CLI hook files per runtime (relative to $HOME).
var hostHookFiles = []struct {
	Runtime string
	Rel     string
}{
	{"claude", ".claude/settings.json"},
	{"codex", ".codex/hooks.json"},
	{"agy", ".gemini/config/hooks.json"},
	{"dim", ".dimcode/hooks.json"},
}

// scanHostHookConfigs reads the host CLI hook files. Each candidate is bound to
// the runtime whose file declared it; Disabled reports a file that sets
// "disableAllHooks": true (the CLI itself would not run them).
func scanHostHookConfigs(h string) (out []domain.HostHookCandidate, disabledFiles map[string]bool) {
	disabledFiles = map[string]bool{}
	seen := make(map[string]struct{})
	for _, f := range hostHookFiles {
		path := filepath.Join(h, filepath.FromSlash(f.Rel))
		raw, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		if fileDisablesAllHooks(raw) {
			disabledFiles[path] = true
		}
		origin := domain.HostOriginForRuntime(f.Runtime)
		for _, hk := range ParseHooksJSON(raw, origin, path, "") {
			sig := string(origin) + "\x00" + hookSignature(hk)
			if _, dup := seen[sig]; dup {
				continue
			}
			seen[sig] = struct{}{}
			hk.Mode = domain.HookModeNative
			hk.Runtimes = []string{f.Runtime}
			out = append(out, domain.HostHookCandidate{
				Key:    string(origin) + ":" + hk.ID,
				Config: hk.Clone(),
			})
		}
	}
	return out, disabledFiles
}

// ScanHostHooks performs a read-only scan of private host CLI hook configs
// (~/.claude/settings.json, ~/.codex/hooks.json, ~/.gemini/config/hooks.json,
// ~/.dimcode/hooks.json). Imported marks candidates already present among the
// visible (Kephal-managed, project or shared) hooks.
func ScanHostHooks(home string, visible []domain.HookItem) []domain.HostHookCandidate {
	h := userHome(home)
	if h == "" {
		return nil
	}
	knownSigs := make(map[string]bool, len(visible))
	for _, it := range visible {
		knownSigs[hookSignature(it.Config)] = true
	}
	out, _ := scanHostHookConfigs(h)
	for i := range out {
		out[i].Imported = knownSigs[hookSignature(out[i].Config)]
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Config.Origin != out[j].Config.Origin {
			return out[i].Config.Origin < out[j].Config.Origin
		}
		return out[i].Config.Event < out[j].Config.Event
	})
	return out
}

// maxHookPayloadBytes bounds the hook stdin payload the shim reads. Claude's
// PostToolUse payloads carry whole tool results, so this stays generous: a
// truncated payload would hand the hook invalid JSON.
const maxHookPayloadBytes = 64 << 20

// DAG node identity variables exported to every DAG node's agent process.
const (
	envDAGExtraJSON = "KEPHAL_DAG_EXTRA_JSON"
	envDAGRunID     = "KEPHAL_DAG_RUN_ID"
	envDAGFlowID    = "KEPHAL_DAG_FLOW_ID"
	envDAGNodeID    = "KEPHAL_DAG_NODE_ID"
	envDAGAttempt   = "KEPHAL_DAG_ATTEMPT"
	envDAGIteration = "KEPHAL_DAG_ITERATION"
)

// AugmentHookPayloadExtra adds a top-level "extra" object to a hook's stdin JSON
// when the agent process runs as a DAG node:
//
//	"extra": { ...keys of KEPHAL_DAG_EXTRA_JSON...,
//	           "kephal_runtime": "<rt>",
//	           "kephal_dag": {"run_id", "flow_id", "node_id", "attempt", "iteration"} }
//
// Nothing changes when no KEPHAL_DAG_* variable is set, when the payload is not
// a JSON object, or when the payload already carries a non-object "extra". The
// payload's own fields are never modified; if the agent already sent an "extra"
// object, its keys win over Kephal's.
func AugmentHookPayloadExtra(raw []byte, rt string, getenv func(string) string) []byte {
	if getenv == nil {
		return raw
	}
	extra := map[string]any{}
	if ej := strings.TrimSpace(getenv(envDAGExtraJSON)); ej != "" {
		var fromNode map[string]any
		if json.Unmarshal([]byte(ej), &fromNode) == nil {
			for k, v := range fromNode {
				extra[k] = v
			}
		}
	}
	dag := map[string]any{}
	for _, kv := range []struct{ key, env string }{
		{"run_id", envDAGRunID}, {"flow_id", envDAGFlowID}, {"node_id", envDAGNodeID},
		{"attempt", envDAGAttempt}, {"iteration", envDAGIteration},
	} {
		v := strings.TrimSpace(getenv(kv.env))
		if v == "" {
			continue
		}
		if kv.key == "attempt" || kv.key == "iteration" {
			if n, err := strconv.Atoi(v); err == nil {
				dag[kv.key] = n
				continue
			}
		}
		dag[kv.key] = v
	}
	if len(extra) == 0 && len(dag) == 0 {
		return raw
	}
	if len(dag) > 0 {
		extra["kephal_dag"] = dag
	}
	if rt = strings.TrimSpace(rt); rt != "" {
		extra["kephal_runtime"] = rt
	}

	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		trimmed = []byte("{}")
	}
	var top map[string]json.RawMessage
	if trimmed[0] != '{' || json.Unmarshal(trimmed, &top) != nil {
		return raw
	}
	if existing, ok := top["extra"]; ok {
		var agentExtra map[string]json.RawMessage
		if json.Unmarshal(existing, &agentExtra) != nil || agentExtra == nil {
			return raw
		}
		merged := make(map[string]json.RawMessage, len(extra)+len(agentExtra))
		for k, v := range extra {
			b, err := json.Marshal(v)
			if err != nil {
				return raw
			}
			merged[k] = b
		}
		for k, v := range agentExtra {
			merged[k] = v
		}
		b, err := json.Marshal(merged)
		if err != nil {
			return raw
		}
		top["extra"] = b
		out, err := json.Marshal(top)
		if err != nil {
			return raw
		}
		return out
	}
	// Splice "extra" in before the closing brace so every original byte of the
	// payload (key order, number formatting) is preserved.
	extraJSON, err := json.Marshal(extra)
	if err != nil {
		return raw
	}
	body := bytes.TrimSpace(trimmed[1 : len(trimmed)-1])
	var buf bytes.Buffer
	buf.Grow(len(trimmed) + len(extraJSON) + 12)
	buf.WriteByte('{')
	if len(body) > 0 {
		buf.Write(body)
		buf.WriteByte(',')
	}
	buf.WriteString(`"extra":`)
	buf.Write(extraJSON)
	buf.WriteByte('}')
	return buf.Bytes()
}

// RunHookShim is the entrypoint for `kephal hook-shim --runtime <rt> --event <ev> [--id <id>] [--cwd <dir>] [--timeout <sec>] -- <shellCmd>`.
// It normalizes Claude Code, Codex, and AGY hook stdin JSON into uniform KEPHAL_*
// environment variables and translates universal exit codes (0=allow, 2=block with
// stderr/stdout reason) into the exact protocol expected by the target CLI!
func RunHookShim(ctx context.Context, rt, eventName, hookID, cwd string, timeoutSec int, shellCmd string, stdin io.Reader, stdout, stderr io.Writer) int {
	rt = strings.ToLower(strings.TrimSpace(rt))
	ev := domain.NormalizeHookEvent(domain.HookEvent(eventName))
	if timeoutSec <= 0 || timeoutSec > 600 {
		timeoutSec = 30
	}

	rawInput, _ := io.ReadAll(io.LimitReader(stdin, maxHookPayloadBytes))
	rawInput = AugmentHookPayloadExtra(rawInput, rt, os.Getenv)
	toolName, payloadCwd := extractHookPayloadMeta(rawInput)
	effectiveCwd := strings.TrimSpace(cwd)
	if effectiveCwd == "" {
		effectiveCwd = payloadCwd
	}

	runCtx, cancel := context.WithTimeout(ctx, time.Duration(timeoutSec)*time.Second)
	defer cancel()

	var cmd *exec.Cmd
	if goruntime.GOOS == "windows" {
		cmd = exec.Command("cmd", "/c", shellCmd)
	} else {
		cmd = exec.Command("sh", "-c", shellCmd)
	}
	cmd.WaitDelay = 2 * time.Second
	if effectiveCwd != "" {
		if st, err := os.Stat(effectiveCwd); err == nil && st.IsDir() {
			cmd.Dir = effectiveCwd
		}
	}
	cmd.Stdin = bytes.NewReader(rawInput)
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf
	// Inherit the agent process environment unchanged (including any
	// KEPHAL_DAG_RUN_ID / KEPHAL_DAG_NODE_ID / KEPHAL_RUN_DIR ... set for DAG
	// nodes) and only add the shim's own KEPHAL_RUNTIME / KEPHAL_HOOK_* keys.
	cmd.Env = agent.BuildEnv(os.Environ(), nil, []domain.EnvVar{
		{Key: "KEPHAL_RUNTIME", Value: rt},
		{Key: "KEPHAL_HOOK_EVENT", Value: string(ev)},
		{Key: "KEPHAL_HOOK_ID", Value: hookID},
		{Key: "KEPHAL_TOOL_NAME", Value: toolName},
		{Key: "KEPHAL_CWD", Value: effectiveCwd},
		{Key: "KEPHAL_PAYLOAD_JSON", Value: strings.TrimSpace(string(rawInput))},
	})
	platform.Hide(cmd)

	proc, startErr := platform.Start(cmd)
	var err error
	if startErr != nil {
		err = startErr
	} else {
		stopHook := context.AfterFunc(runCtx, proc.Stop)
		err = proc.Wait()
		stopHook()
	}
	exitCode := 0
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			exitCode = exitErr.ExitCode()
		} else {
			exitCode = 1
			if errBuf.Len() == 0 {
				errBuf.WriteString(err.Error())
			}
		}
	}

	outStr := strings.TrimSpace(outBuf.String())
	errStr := strings.TrimSpace(errBuf.String())
	return writeHookShimResponse(rt, ev, hookID, exitCode, outStr, errStr, stdout, stderr)
}

// RunScriptHookShim executes an embedded moejs JS/TS plugin hook in-process (zero shell spawn)
// and emits the exact allow/deny protocol expected by Claude Code, Codex, or AGY.
func RunScriptHookShim(ctx context.Context, dataDir, rt, eventName, hookID, pluginDir, handler, cwd string, timeoutSec int, stdin io.Reader, stdout, stderr io.Writer) int {
	return RunScriptHookWithManager(ctx, pluginjs.NewManager(dataDir), rt, eventName, hookID, pluginDir, handler, cwd, timeoutSec, stdin, stdout, stderr)
}

// RunScriptHookWithManager runs an embedded moejs script hook using a shared pluginjs.Manager.
func RunScriptHookWithManager(ctx context.Context, mgr *pluginjs.Manager, rt, eventName, hookID, pluginDir, handler, cwd string, timeoutSec int, stdin io.Reader, stdout, stderr io.Writer) int {
	rt = strings.ToLower(strings.TrimSpace(rt))
	ev := domain.NormalizeHookEvent(domain.HookEvent(eventName))
	if timeoutSec <= 0 || timeoutSec > 60 {
		timeoutSec = 10
	}
	rawInput, _ := io.ReadAll(io.LimitReader(stdin, maxHookPayloadBytes))
	rawInput = AugmentHookPayloadExtra(rawInput, rt, os.Getenv)
	_, payloadCwd := extractHookPayloadMeta(rawInput)
	effectiveCwd := strings.TrimSpace(cwd)
	if effectiveCwd == "" {
		effectiveCwd = payloadCwd
	}

	outcome, err := mgr.InvokeHook(ctx, pluginDir, string(ev), handler, rawInput, pluginjs.InvokeOptions{
		Worktree: effectiveCwd,
		Runtime:  rt,
		Timeout:  time.Duration(timeoutSec) * time.Second,
	})
	if err != nil && outcome.ExitCode == 0 {
		outcome.ExitCode = 1
		if outcome.Stderr == "" {
			outcome.Stderr = err.Error()
		}
	}
	return writeHookShimResponse(rt, ev, hookID, outcome.ExitCode, strings.TrimSpace(outcome.Stdout), strings.TrimSpace(outcome.Stderr), stdout, stderr)
}

func writeHookShimResponse(rt string, ev domain.HookEvent, hookID string, exitCode int, outStr, errStr string, stdout, stderr io.Writer) int {
	// Translate unified exit-code protocol into each CLI's native expectation:
	// - Exit 2 = intentional block (with reason from stderr or stdout)
	// - Exit 0 = allow (if command already emitted valid JSON, pass through cleanly!)
	if rt == "agy" {
		// AGY expects JSON on stdout with exit code 0!
		if exitCode == 2 {
			reason := errStr
			if reason == "" {
				reason = outStr
			}
			if reason == "" {
				reason = fmt.Sprintf("Blocked by Kephal hook %s", hookID)
			}
			resp := map[string]any{"decision": "deny", "reason": reason}
			_ = json.NewEncoder(stdout).Encode(resp)
			return 0
		}
		if json.Valid([]byte(outStr)) && strings.HasPrefix(outStr, "{") {
			_, _ = io.WriteString(stdout, outStr+"\n")
			return 0
		}
		if ev == domain.HookPreToolUse {
			_, _ = io.WriteString(stdout, "{\"decision\":\"allow\"}\n")
			return 0
		}
		_, _ = io.WriteString(stdout, "{}\n")
		return 0
	}

	// Claude Code & Codex share the exit 0 = allow / exit 2 = block (+ stderr reason) contract!
	if outStr != "" {
		_, _ = io.WriteString(stdout, outStr+"\n")
	}
	if errStr != "" {
		_, _ = io.WriteString(stderr, errStr+"\n")
	}
	return exitCode
}

func extractHookPayloadMeta(raw []byte) (toolName, cwd string) {
	if len(bytes.TrimSpace(raw)) == 0 {
		return "", ""
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) != nil {
		return "", ""
	}
	if v, ok := m["cwd"].(string); ok {
		cwd = strings.TrimSpace(v)
	}
	if cwd == "" {
		if arr, ok := m["workspacePaths"].([]any); ok && len(arr) > 0 {
			if first, ok := arr[0].(string); ok {
				cwd = strings.TrimSpace(first)
			}
		}
	}
	for _, k := range []string{"tool_name", "toolName"} {
		if v, ok := m[k].(string); ok && strings.TrimSpace(v) != "" {
			toolName = strings.TrimSpace(v)
			break
		}
	}
	if toolName == "" {
		if tc, ok := m["toolCall"].(map[string]any); ok {
			if v, ok := tc["name"].(string); ok {
				toolName = strings.TrimSpace(v)
			}
		}
	}
	return toolName, cwd
}

// TestHook performs a safe dry-run execution of a HookConfig against synthetic
// payload data so users can verify hook behavior directly from Settings.
func TestHook(ctx context.Context, raw domain.HookConfig, worktree string) domain.HookTestResult {
	return TestHookWithManager(ctx, nil, raw, worktree)
}

// TestHookWithManager executes a dry-run test of either a shell hook or an embedded moejs script hook.
func TestHookWithManager(ctx context.Context, mgr *pluginjs.Manager, raw domain.HookConfig, worktree string) domain.HookTestResult {
	hk := raw.Clone()
	if !hk.IsScriptHook() && strings.TrimSpace(hk.Command) == "" {
		return domain.HookTestResult{Error: "Hook command is required"}
	}
	timeout := hk.TimeoutSec
	if timeout <= 0 || timeout > 15 {
		timeout = 10
	}
	payload, _ := json.Marshal(map[string]any{
		"hook_event_name": string(hk.Event),
		"hookEventName":   string(hk.Event),
		"tool_name":       "Bash",
		"toolCall":        map[string]any{"name": "run_command", "args": map[string]any{"CommandLine": "echo kephal-hook-test"}},
		"cwd":             worktree,
		"dry_run":         true,
	})

	start := time.Now()
	var outBuf, errBuf bytes.Buffer
	var code int
	if hk.IsScriptHook() {
		if mgr == nil {
			mgr = pluginjs.NewManager("")
		}
		code = RunScriptHookWithManager(ctx, mgr, "codex", string(hk.Event), hk.ID, hk.ScriptDir, hk.ScriptHandler, firstNonEmpty(worktree, hk.Cwd), timeout, bytes.NewReader(payload), &outBuf, &errBuf)
	} else {
		code = RunHookShim(ctx, "codex", string(hk.Event), hk.ID, firstNonEmpty(hk.Cwd, worktree), timeout, hk.Command, bytes.NewReader(payload), &outBuf, &errBuf)
	}
	return domain.HookTestResult{
		OK:        code == 0,
		Blocked:   code == 2,
		ExitCode:  code,
		Stdout:    agent.SafeText(strings.TrimSpace(outBuf.String()), 600),
		Stderr:    agent.SafeText(strings.TrimSpace(errBuf.String()), 600),
		LatencyMs: time.Since(start).Milliseconds(),
	}
}
