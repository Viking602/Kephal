package app

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func TestAppScriptPluginRPCsAndMCPTools(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	dataDir := t.TempDir()
	worktree := t.TempDir()

	db, err := store.Open(ctx, dataDir)
	if err != nil {
		cancel()
		t.Fatalf("store.Open: %v", err)
	}
	defer db.Close()

	rt := &askHoldRuntime{
		started: make(chan agent.Spec, 2),
		release: make(chan struct{}),
	}
	a, err := New(ctx, dataDir, db, map[string]agent.Adapter{"codex": rt}, cancel)
	if err != nil {
		cancel()
		t.Fatalf("app.New: %v", err)
	}
	defer func() {
		close(rt.release)
		cancel()
		a.Wait()
	}()

	// 1. Create starter TS script plugin via RPC mutation `extensions.plugin.create_script`.
	createParams, _ := json.Marshal(CreateScriptPluginParams{
		Name:        "Ops Assistant",
		Description: "App RPC + MCP integration test plugin",
		Worktree:    worktree,
		ProjectPath: worktree,
	})
	rawState, err := a.Handle(ctx, ipc.Request{
		Method:    "extensions.plugin.create_script",
		CommandID: "cmd-create-script-plugin-01",
		Params:    createParams,
	})
	if err != nil {
		t.Fatalf("extensions.plugin.create_script: %v", err)
	}
	st, ok := rawState.(domain.ExtensionsState)
	if !ok || len(st.Plugins) != 1 || st.Plugins[0].ID != "ops-assistant" || st.Plugins[0].Script == nil {
		t.Fatalf("unexpected extensions state after create_script: %+v", rawState)
	}
	if st.Plugins[0].ScriptError != "" {
		t.Fatalf("expected starter plugin to validate cleanly, got script_error=%q", st.Plugins[0].ScriptError)
	}

	// 2. Invoke plugin command via RPC `extensions.plugin.invoke`.
	invParams, _ := json.Marshal(InvokePluginParams{
		PluginID:    "ops-assistant",
		Command:     "ops-assistant",
		Arg:         "deploy",
		Worktree:    worktree,
		ProjectPath: worktree,
	})
	rawRes, err := a.Handle(ctx, ipc.Request{
		Method: "extensions.plugin.invoke",
		Params: invParams,
	})
	if err != nil {
		t.Fatalf("extensions.plugin.invoke: %v", err)
	}
	res, ok := rawRes.(domain.PluginInvokeResult)
	if !ok || !res.OK || !strings.Contains(res.Text, "#1") || !strings.Contains(res.Toast, "deploy") {
		t.Fatalf("unexpected invoke result: %+v", rawRes)
	}

	// 3. Evaluate declarative topbar badges via `extensions.plugin.badges`.
	badgeParams, _ := json.Marshal(PluginBadgesParams{Worktree: worktree, ProjectPath: worktree})
	rawBadges, err := a.Handle(ctx, ipc.Request{
		Method: "extensions.plugin.badges",
		Params: badgeParams,
	})
	if err != nil {
		t.Fatalf("extensions.plugin.badges: %v", err)
	}
	badges, _ := rawBadges.([]domain.PluginBadge)
	if len(badges) != 1 || badges[0].Value != "1" {
		t.Fatalf("expected 1 topbar badge with value 1, got %+v", badges)
	}

	// 4. Inspect captured console logs via `extensions.plugin.logs`.
	logParams, _ := json.Marshal(PluginLogsParams{PluginID: "ops-assistant"})
	rawLogs, err := a.Handle(ctx, ipc.Request{Method: "extensions.plugin.logs", Params: logParams})
	if err != nil {
		t.Fatalf("extensions.plugin.logs: %v", err)
	}
	logs, _ := rawLogs.([]domain.PluginLogEntry)
	if len(logs) == 0 {
		t.Fatal("expected captured console logs for ops-assistant")
	}

	// 5. Verify dynamic MCP tool listing & execution (`tool.plugin_tools` + `tool.plugin_call`).
	decodeInto := func(raw any, dst any) {
		t.Helper()
		b, merr := json.Marshal(raw)
		if merr != nil {
			t.Fatalf("marshal %T: %v", raw, merr)
		}
		if uerr := json.Unmarshal(b, dst); uerr != nil {
			t.Fatalf("unmarshal into %T: %v (raw=%s)", dst, uerr, string(b))
		}
	}
	projRaw, err := a.Handle(ctx, ipc.Request{
		Method:    "project.import",
		CommandID: "cmd-add-proj-plugin-01",
		Params:    json.RawMessage(`{"Path":` + mustQuoteJSON(worktree) + `}`),
	})
	if err != nil {
		t.Fatalf("project.import: %v", err)
	}
	var proj domain.Project
	decodeInto(projRaw, &proj)
	thRaw, err := a.Handle(ctx, ipc.Request{
		Method:    "thread.create",
		CommandID: "cmd-create-th-plugin-01",
		Params:    json.RawMessage(`{"ProjectID":` + mustQuoteJSON(proj.ID) + `,"Title":"Plugin Session","Runtime":"codex"}`),
	})
	if err != nil {
		t.Fatalf("thread.create: %v", err)
	}
	var th domain.Thread
	decodeInto(thRaw, &th)

	// Send a run so the real scheduler issues a live tool grant (spec.Tools.Token).
	if _, err := a.Handle(ctx, ipc.Request{
		Method:    "run.send",
		CommandID: "cmd-enq-plugin-01",
		Params:    json.RawMessage(`{"ThreadID":` + mustQuoteJSON(th.ID) + `,"Text":"test plugin tool"}`),
	}); err != nil {
		t.Fatalf("run.send: %v", err)
	}
	var spec agent.Spec
	select {
	case spec = <-rt.started:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for fake runtime to start")
	}
	if spec.Tools == nil || spec.Tools.Token == "" {
		t.Fatal("expected live tool grant token on started run")
	}

	toolsRaw, err := a.Handle(ctx, ipc.Request{
		Method: "tool.plugin_tools",
		Params: json.RawMessage(`{"Token":` + mustQuoteJSON(spec.Tools.Token) + `}`),
	})
	if err != nil {
		t.Fatalf("tool.plugin_tools: %v", err)
	}
	specs, _ := toolsRaw.([]domain.PluginToolSpec)
	if len(specs) != 1 || specs[0].Name != "ops_assistant_note" {
		t.Fatalf("expected tool ops_assistant_note, got %+v", specs)
	}

	callRaw, err := a.Handle(ctx, ipc.Request{
		Method: "tool.plugin_call",
		Params: json.RawMessage(`{"Token":` + mustQuoteJSON(spec.Tools.Token) + `,"Target":"ops-assistant","Name":"ops_assistant_note","ToolArgs":{"action":"set","key":"k1","value":"hello-mcp"}}`),
	})
	if err != nil {
		t.Fatalf("tool.plugin_call: %v", err)
	}
	outBytes, _ := json.Marshal(callRaw)
	if !strings.Contains(string(outBytes), "k1") {
		t.Fatalf("unexpected tool.plugin_call output: %s", string(outBytes))
	}

	// 6. Hot-reload via `extensions.plugin.reload`.
	reloadParams, _ := json.Marshal(PluginReloadParams{PluginID: "ops-assistant", Worktree: worktree, ProjectPath: worktree})
	if _, err := a.Handle(ctx, ipc.Request{Method: "extensions.plugin.reload", Params: reloadParams}); err != nil {
		t.Fatalf("extensions.plugin.reload: %v", err)
	}
}

func mustQuoteJSON(s string) string {
	b, _ := json.Marshal(s)
	return string(b)
}
