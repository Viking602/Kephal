package pluginjs

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/MoeForge/moejs"
	"github.com/MoeForge/moejs/eventloop"
	"github.com/MoeForge/moejs/node"
	"github.com/MoeForge/moejs/webapi"

	"kephal/internal/domain"
)

const maxRingLogsPerPlugin = 120

// InvokeOptions carries per-call execution context from the Kephal host.
type InvokeOptions struct {
	Worktree    string
	ProjectPath string
	ThreadID    string
	ThreadTitle string
	Runtime     string
	Event       string
	Timeout     time.Duration
}

// HookRunOutcome translates a moejs script hook return value into Kephal's unified
// exit-code & stdout/stderr protocol (0 = allow, 2 = intentional block).
type HookRunOutcome struct {
	Allowed   bool
	Blocked   bool
	ExitCode  int
	Reason    string
	Stdout    string
	Stderr    string
	Logs      []domain.PluginLogEntry
	LatencyMs int64
}

// Manager compiles, caches, sandboxes, and executes moejs JavaScript/TypeScript plugins.
// All methods are safe for concurrent use from background goroutines.
type Manager struct {
	dataDir string
	kv      *kvStore

	mu      sync.RWMutex
	bundles map[string]*compiledBundle
	logs    map[string][]domain.PluginLogEntry
}

// NewManager creates a moejs plugin runtime manager backed by dataDir for plugin KV and data isolation.
func NewManager(dataDir string) *Manager {
	return &Manager{
		dataDir: strings.TrimSpace(dataDir),
		kv:      newKVStore(dataDir),
		bundles: make(map[string]*compiledBundle),
		logs:    make(map[string][]domain.PluginLogEntry),
	}
}

func (m *Manager) loadBundle(pluginDir string) (*compiledBundle, error) {
	cleanDir := filepath.Clean(strings.TrimSpace(pluginDir))
	if cleanDir == "" {
		return nil, errors.New("plugin directory is required")
	}
	stamp := computeBundleStamp(cleanDir)

	m.mu.RLock()
	cached := m.bundles[cleanDir]
	m.mu.RUnlock()
	if cached != nil && cached.stamp == stamp {
		return cached, nil
	}

	built, err := buildBundle(cleanDir)
	if err != nil {
		return nil, err
	}
	m.mu.Lock()
	m.bundles[cleanDir] = built
	m.mu.Unlock()
	return built, nil
}

// Invalidate drops cached compiled modules for pluginDir (or all plugins when empty).
func (m *Manager) Invalidate(pluginDir string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	clean := filepath.Clean(strings.TrimSpace(pluginDir))
	if clean == "" || clean == "." {
		clear(m.bundles)
		return
	}
	delete(m.bundles, clean)
}

// Validate compiles and links a script plugin bundle without executing any handlers.
func (m *Manager) Validate(pluginDir string) (*Manifest, error) {
	b, err := m.loadBundle(pluginDir)
	if err != nil {
		return nil, err
	}
	return b.manifest, nil
}

// Logs returns a copy of recent console.* entries captured for pluginID.
func (m *Manager) Logs(pluginID string) []domain.PluginLogEntry {
	m.mu.RLock()
	defer m.mu.RUnlock()
	src := m.logs[strings.ToLower(strings.TrimSpace(pluginID))]
	out := make([]domain.PluginLogEntry, len(src))
	copy(out, src)
	return out
}

// ClearLogs clears captured console logs for pluginID.
func (m *Manager) ClearLogs(pluginID string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.logs, strings.ToLower(strings.TrimSpace(pluginID)))
}

func (m *Manager) appendLogs(pluginID string, entries []domain.PluginLogEntry) {
	if len(entries) == 0 {
		return
	}
	key := strings.ToLower(strings.TrimSpace(pluginID))
	m.mu.Lock()
	defer m.mu.Unlock()
	cur := append(m.logs[key], entries...)
	if len(cur) > maxRingLogsPerPlugin {
		cur = cur[len(cur)-maxRingLogsPerPlugin:]
	}
	m.logs[key] = cur
}

// Invoke runs an exported JS/TS function inside a fresh memory- & timeout-bounded moejs sandbox,
// automatically awaiting returned Promises via moejs/eventloop.
func (m *Manager) Invoke(ctx context.Context, pluginDir, handler string, payload any, opts InvokeOptions) (domain.PluginInvokeResult, error) {
	start := time.Now()
	bundle, err := m.loadBundle(pluginDir)
	if err != nil {
		res := domain.PluginInvokeResult{
			OK:        false,
			Handler:   handler,
			LatencyMs: time.Since(start).Milliseconds(),
			Error:     err.Error(),
		}
		return res, err
	}
	man := bundle.manifest
	fnName := strings.TrimSpace(handler)
	if fnName == "" {
		fnName = "default"
	}

	hook, err := bundle.entryMod.Hook(fnName)
	if err != nil {
		err = fmt.Errorf("plugin %q has no exported function %q", man.ID, fnName)
		return domain.PluginInvokeResult{
			OK:        false,
			PluginID:  man.ID,
			Handler:   fnName,
			LatencyMs: time.Since(start).Milliseconds(),
			Error:     err.Error(),
		}, err
	}

	timeout := time.Duration(man.Config.TimeoutMs) * time.Millisecond
	if opts.Timeout > 0 && opts.Timeout < timeout {
		timeout = opts.Timeout
	}
	if timeout <= 0 || timeout > maxTimeoutMs*time.Millisecond {
		timeout = defaultTimeoutMs * time.Millisecond
	}
	execCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	ps := parsePermissions(man.Config.Permissions)
	rt := moejs.NewRuntime(moejs.Options{
		MemoryLimit:        int64(man.Config.MemoryLimitMB) << 20,
		DisableDynamicCode: true,
		Importer:           bundle.importer,
	})
	loop, err := eventloop.New(rt, eventloop.Options{})
	if err != nil {
		return domain.PluginInvokeResult{OK: false, PluginID: man.ID, Handler: fnName, Error: err.Error()}, err
	}

	// Install webapi (fetch, Headers, Request, Response, URL, AbortController, Streams).
	httpClient, allowReq := buildSafeNetClient(ps)
	if httpClient != nil {
		defer httpClient.CloseIdleConnections()
	}
	webAPI, err := webapi.Install(loop, webapi.Options{
		Client:  httpClient,
		Allow:   allowReq,
		Context: execCtx,
	})
	if err != nil {
		return domain.PluginInvokeResult{OK: false, PluginID: man.ID, Handler: fnName, Error: err.Error()}, err
	}
	defer webAPI.Close()

	// Install sandboxed node:fs / node:fs/promises / node:buffer when permitted.
	var fsOpts *node.FSOptions
	if ps.workspaceRead {
		wsRoot := strings.TrimSpace(opts.Worktree)
		if wsRoot == "" {
			wsRoot = strings.TrimSpace(opts.ProjectPath)
		}
		if wsRoot != "" {
			if st, serr := os.Stat(wsRoot); serr == nil && st.IsDir() {
				fsOpts = &node.FSOptions{
					Root:  wsRoot,
					Mount: "/workspace",
					Cwd:   "/workspace",
					Write: ps.workspaceWrite,
				}
			}
		}
	} else if ps.dataFS && m.dataDir != "" {
		dataRoot := filepath.Join(m.dataDir, "plugin-data", man.ID, "files")
		if os.MkdirAll(dataRoot, 0o700) == nil {
			fsOpts = &node.FSOptions{
				Root:  dataRoot,
				Mount: "/data",
				Cwd:   "/data",
				Write: true,
			}
		}
	}
	nodeAPI, err := node.InstallLoop(loop, node.Options{
		FS:     fsOpts,
		Buffer: true,
	})
	if err != nil {
		return domain.PluginInvokeResult{OK: false, PluginID: man.ID, Handler: fnName, Error: err.Error()}, err
	}
	defer func() { _ = nodeAPI.Close() }()

	col := &runCollector{pluginID: man.ID}
	if err := bindHostSDK(execCtx, rt, man, ps, m.kv, opts, col); err != nil {
		return domain.PluginInvokeResult{OK: false, PluginID: man.ID, Handler: fnName, Error: err.Error()}, err
	}

	// Hard deadline interrupt: stops infinite loops and stuck promises deterministically.
	stopWatch := context.AfterFunc(execCtx, func() {
		loop.Interrupt(context.Cause(execCtx))
	})
	defer stopWatch()

	var (
		rawPayload []byte
		settled    bool
		finalJSON  []byte
		finalStr   string
		finalErr   error
	)
	if payload != nil {
		rawPayload, err = json.Marshal(payload)
		if err != nil {
			return domain.PluginInvokeResult{OK: false, PluginID: man.ID, Handler: fnName, Error: err.Error()}, err
		}
	}

	captureValue := func(rt *moejs.Runtime, v moejs.Value) {
		settled = true
		if v.IsUndefined() || v.IsNull() {
			return
		}
		if v.IsString() {
			finalStr = v.String()
		}
		if encoded, aerr := rt.AppendJSON(nil, v); aerr == nil {
			finalJSON = encoded
		} else if finalStr == "" {
			finalStr = v.String()
		}
	}

	formatRejection := func(rt *moejs.Runtime, v moejs.Value) error {
		if !v.IsUndefined() && !v.IsNull() {
			if msgV, gerr := rt.Get(v, "message"); gerr == nil && msgV.IsString() && msgV.String() != "" {
				return errors.New(msgV.String())
			}
			return errors.New(v.String())
		}
		return errors.New("promise rejected")
	}

	runErr := loop.Run(func(rt *moejs.Runtime) error {
		if err := rt.Load(bundle.entryMod); err != nil {
			return err
		}
		var callArgs []moejs.Value
		if len(rawPayload) > 0 {
			arg, perr := rt.ParseJSON(rawPayload)
			if perr != nil {
				return perr
			}
			callArgs = []moejs.Value{arg}
		}
		res, cerr := rt.Call(hook, callArgs...)
		if cerr != nil {
			return cerr
		}

		state, pval, isPromise := moejs.PromiseResult(res)
		if !isPromise {
			captureValue(rt, res)
			return nil
		}
		switch state {
		case moejs.PromiseFulfilled:
			captureValue(rt, pval)
			return nil
		case moejs.PromiseRejected:
			finalErr = formatRejection(rt, pval)
			settled = true
			return nil
		default:
			// Pending Promise: attach .then(onFulfill, onReject); async work (timers/fetch/fs)
			// keeps eventloop.Loop alive until settled or interrupted at timeout.
			thenFn, gerr := rt.Get(res, "then")
			if gerr != nil {
				return gerr
			}
			onFulfill := rt.Function("onFulfill", 1, func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
				captureValue(rt, moejs.Arg(args, 0))
				return moejs.Undefined(), nil
			})
			onReject := rt.Function("onReject", 1, func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
				finalErr = formatRejection(rt, moejs.Arg(args, 0))
				settled = true
				return moejs.Undefined(), nil
			})
			_, terr := rt.CallFunction(thenFn, res, onFulfill, onReject)
			return terr
		}
	})
	rt.ClearInterrupt()

	if runErr != nil && finalErr == nil {
		if errors.Is(runErr, context.DeadlineExceeded) {
			finalErr = fmt.Errorf("plugin %q timed out after %dms", man.ID, timeout.Milliseconds())
		} else {
			var exc *moejs.Exception
			if errors.As(runErr, &exc) {
				if trace := strings.TrimSpace(rt.StackTrace(exc)); trace != "" {
					col.addLog("error", trace)
				}
			}
			finalErr = runErr
		}
	}
	if finalErr == nil && !settled {
		finalErr = fmt.Errorf("plugin %q.%s returned an unresolved promise", man.ID, fnName)
	}

	m.appendLogs(man.ID, col.logs)

	out := domain.PluginInvokeResult{
		OK:         finalErr == nil,
		PluginID:   man.ID,
		Handler:    fnName,
		ValueJSON:  strings.TrimSpace(string(finalJSON)),
		Text:       finalStr,
		Toast:      col.toast,
		ToastLevel: col.toastLevel,
		Badges:     col.badges,
		Logs:       col.logs,
		LatencyMs:  time.Since(start).Milliseconds(),
	}
	if finalErr != nil {
		out.Error = finalErr.Error()
		col.addLog("error", finalErr.Error())
		m.appendLogs(man.ID, []domain.PluginLogEntry{{
			Timestamp: time.Now().UTC().Format("15:04:05.000"),
			Level:     "error",
			Message:   truncateStr(finalErr.Error(), 600),
		}})
		return out, finalErr
	}

	// Extract optional structured host directives from returned JSON object / badge array.
	if len(finalJSON) > 0 {
		applyStructuredDirective(&out, man.ID, finalJSON)
	}
	return out, nil
}

func applyStructuredDirective(out *domain.PluginInvokeResult, pluginID string, raw []byte) {
	trimmed := strings.TrimSpace(string(raw))
	if strings.HasPrefix(trimmed, "[") {
		var badges []domain.PluginBadge
		if json.Unmarshal(raw, &badges) == nil {
			var valid []domain.PluginBadge
			for _, b := range badges {
				nb := normalizeBadge(pluginID, b)
				if nb.Label != "" {
					valid = append(valid, nb)
				}
			}
			if len(valid) > 0 {
				out.Badges = valid
			}
		}
		return
	}
	if !strings.HasPrefix(trimmed, "{") {
		return
	}
	var obj struct {
		Text       string               `json:"text"`
		Message    string               `json:"message"`
		InsertText string               `json:"insertText"`
		InsertSnk  string               `json:"insert_text"`
		Prompt     string               `json:"prompt"`
		Toast      string               `json:"toast"`
		ToastLevel string               `json:"toastLevel"`
		ToastLvlS  string               `json:"toast_level"`
		Badges     []domain.PluginBadge `json:"badges"`
	}
	if json.Unmarshal(raw, &obj) != nil {
		return
	}
	if out.Text == "" {
		if s := strings.TrimSpace(obj.Text); s != "" {
			out.Text = s
		} else if s := strings.TrimSpace(obj.Message); s != "" {
			out.Text = s
		}
	}
	if s := strings.TrimSpace(obj.InsertText); s != "" {
		out.InsertText = s
	} else if s := strings.TrimSpace(obj.InsertSnk); s != "" {
		out.InsertText = s
	}
	if s := strings.TrimSpace(obj.Prompt); s != "" {
		out.Prompt = s
	}
	if s := strings.TrimSpace(obj.Toast); s != "" && out.Toast == "" {
		out.Toast = truncateStr(s, 240)
		out.ToastLevel = strings.ToLower(strings.TrimSpace(obj.ToastLevel))
		if out.ToastLevel == "" {
			out.ToastLevel = strings.ToLower(strings.TrimSpace(obj.ToastLvlS))
		}
	}
	if len(obj.Badges) > 0 {
		var valid []domain.PluginBadge
		for _, b := range obj.Badges {
			nb := normalizeBadge(pluginID, b)
			if nb.Label != "" {
				valid = append(valid, nb)
			}
		}
		if len(valid) > 0 {
			out.Badges = valid
		}
	}
}

// InvokeHook executes a script plugin lifecycle hook handler and translates its return value
// ({action:"deny"|"block"|"allow", decision, reason, message, output}) into Kephal's
// unified hook exit code protocol (0 = allow, 2 = intentional block).
func (m *Manager) InvokeHook(ctx context.Context, pluginDir, eventName, handler string, rawPayload []byte, opts InvokeOptions) (HookRunOutcome, error) {
	opts.Event = eventName
	var parsedPayload any
	if len(strings.TrimSpace(string(rawPayload))) > 0 {
		_ = json.Unmarshal(rawPayload, &parsedPayload)
	}
	toolName := ""
	if pm, ok := parsedPayload.(map[string]any); ok {
		for _, k := range []string{"tool_name", "toolName"} {
			if s, ok := pm[k].(string); ok && strings.TrimSpace(s) != "" {
				toolName = strings.TrimSpace(s)
				break
			}
		}
		if toolName == "" {
			if tc, ok := pm["toolCall"].(map[string]any); ok {
				if s, ok := tc["name"].(string); ok {
					toolName = strings.TrimSpace(s)
				}
			}
		}
	}

	evPayload := map[string]any{
		"event":     eventName,
		"runtime":   opts.Runtime,
		"cwd":       opts.Worktree,
		"tool_name": toolName,
		"payload":   parsedPayload,
	}

	res, err := m.Invoke(ctx, pluginDir, handler, evPayload, opts)
	outcome := HookRunOutcome{
		Logs:      res.Logs,
		LatencyMs: res.LatencyMs,
	}
	if err != nil {
		outcome.ExitCode = 1
		outcome.Stderr = err.Error()
		return outcome, err
	}

	var dec struct {
		Action   string `json:"action"`
		Decision string `json:"decision"`
		Block    bool   `json:"block"`
		Reason   string `json:"reason"`
		Message  string `json:"message"`
		Output   string `json:"output"`
	}
	if strings.HasPrefix(strings.TrimSpace(res.ValueJSON), "{") {
		_ = json.Unmarshal([]byte(res.ValueJSON), &dec)
	}
	action := strings.ToLower(strings.TrimSpace(dec.Action))
	if action == "" {
		action = strings.ToLower(strings.TrimSpace(dec.Decision))
	}
	if dec.Block || action == "deny" || action == "block" {
		reason := strings.TrimSpace(dec.Reason)
		if reason == "" {
			reason = strings.TrimSpace(dec.Message)
		}
		if reason == "" {
			reason = fmt.Sprintf("Blocked by plugin %s (%s)", res.PluginID, handler)
		}
		outcome.Blocked = true
		outcome.ExitCode = 2
		outcome.Reason = reason
		outcome.Stderr = reason
		return outcome, nil
	}

	outcome.Allowed = true
	outcome.ExitCode = 0
	if s := strings.TrimSpace(dec.Output); s != "" {
		outcome.Stdout = s
	} else if s := strings.TrimSpace(dec.Message); s != "" {
		outcome.Stdout = s
	} else if res.ValueJSON != "" && res.ValueJSON != "null" && res.ValueJSON != "{}" {
		outcome.Stdout = res.ValueJSON
	}
	return outcome, nil
}

// EvaluateBadges runs all enabled badge-providing script plugins concurrently with a strict
// short budget (1500ms) and collects declarative topbar badges in plugin order.
func (m *Manager) EvaluateBadges(ctx context.Context, items []domain.PluginItem, worktree, projectPath string) []domain.PluginBadge {
	type target struct {
		idx  int
		item domain.PluginItem
	}
	var targets []target
	for i, it := range items {
		if !it.Enabled || it.Script == nil || strings.TrimSpace(it.BadgeHandler) == "" {
			continue
		}
		targets = append(targets, target{idx: i, item: it})
	}
	if len(targets) == 0 {
		return nil
	}

	perPlugin := make([][]domain.PluginBadge, len(targets))
	var wg sync.WaitGroup
	for i, tg := range targets {
		slot, pl := i, tg.item
		wg.Go(func() {
			res, err := m.Invoke(ctx, pl.Path, pl.BadgeHandler, map[string]any{
				"worktree":    worktree,
				"projectPath": projectPath,
			}, InvokeOptions{
				Worktree:    worktree,
				ProjectPath: projectPath,
				Timeout:     1500 * time.Millisecond,
			})
			if err == nil && len(res.Badges) > 0 {
				perPlugin[slot] = res.Badges
			}
		})
	}
	wg.Wait()

	var out []domain.PluginBadge
	for _, list := range perPlugin {
		for _, b := range list {
			if len(out) >= 8 {
				return out
			}
			out = append(out, b)
		}
	}
	return out
}
