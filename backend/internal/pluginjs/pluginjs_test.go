package pluginjs

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatalf("mkdir %s: %v", path, err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func TestStarterPluginScaffoldAndExecution(t *testing.T) {
	dataDir := t.TempDir()
	worktree := t.TempDir()
	writeFile(t, filepath.Join(worktree, "README.md"), "# Hello Workspace\n")

	pluginDir, pluginID, err := ScaffoldStarterPlugin(dataDir, "Quick Guard", "My TS plugin")
	if err != nil {
		t.Fatalf("ScaffoldStarterPlugin: %v", err)
	}
	if pluginID != "quick-guard" {
		t.Fatalf("pluginID = %q, want quick-guard", pluginID)
	}

	mgr := NewManager(dataDir)
	man, err := mgr.Validate(pluginDir)
	if err != nil {
		t.Fatalf("Validate starter plugin: %v", err)
	}
	if len(man.Commands) != 1 || len(man.Tools) != 1 || len(man.Hooks) != 1 || man.BadgeHandler != "getBadges" {
		t.Fatalf("unexpected manifest contributes: cmds=%d tools=%d hooks=%d badge=%q",
			len(man.Commands), len(man.Tools), len(man.Hooks), man.BadgeHandler)
	}

	// 1. Run slash command twice and verify persistent KV counter + toast + badge + console logs.
	ctx := context.Background()
	res1, err := mgr.Invoke(ctx, pluginDir, "onCommand", map[string]any{"command": "quick-guard", "arg": "alpha"}, InvokeOptions{Worktree: worktree})
	if err != nil || !res1.OK {
		t.Fatalf("Invoke onCommand #1 failed: err=%v res=%+v", err, res1)
	}
	if !strings.Contains(res1.Text, "#1") || !strings.Contains(res1.Toast, "alpha") {
		t.Fatalf("unexpected onCommand #1 output: text=%q toast=%q", res1.Text, res1.Toast)
	}
	if len(res1.Badges) != 1 || res1.Badges[0].Value != "1" {
		t.Fatalf("expected badge value 1, got %+v", res1.Badges)
	}
	if len(mgr.Logs(pluginID)) == 0 {
		t.Fatal("expected console.log output to be captured in Manager ring buffer")
	}

	res2, err := mgr.Invoke(ctx, pluginDir, "onCommand", map[string]any{"command": "quick-guard", "arg": "beta"}, InvokeOptions{Worktree: worktree})
	if err != nil || !res2.OK || !strings.Contains(res2.Text, "#2") {
		t.Fatalf("Invoke onCommand #2 failed: err=%v text=%q", err, res2.Text)
	}

	// 2. Run MCP tool (set + get + list).
	if _, err := mgr.Invoke(ctx, pluginDir, "onTool", map[string]any{
		"tool": "quick_guard_note",
		"args": map[string]any{"action": "set", "key": "todo", "value": "ship moejs"},
	}, InvokeOptions{Worktree: worktree}); err != nil {
		t.Fatalf("onTool set: %v", err)
	}
	getRes, err := mgr.Invoke(ctx, pluginDir, "onTool", map[string]any{
		"tool": "quick_guard_note",
		"args": map[string]any{"action": "get", "key": "todo"},
	}, InvokeOptions{Worktree: worktree})
	if err != nil || !strings.Contains(getRes.ValueJSON, "ship moejs") {
		t.Fatalf("onTool get: err=%v json=%s", err, getRes.ValueJSON)
	}

	// 3. Run PreToolUse safety hook: allow safe command, block destructive rm -rf /.
	allowOut, err := mgr.InvokeHook(ctx, pluginDir, "PreToolUse", "onPreToolUse", []byte(`{"tool_name":"run_command","cmd":"git status"}`), InvokeOptions{Worktree: worktree})
	if err != nil || !allowOut.Allowed || allowOut.ExitCode != 0 {
		t.Fatalf("expected safe hook allow: err=%v out=%+v", err, allowOut)
	}
	denyOut, err := mgr.InvokeHook(ctx, pluginDir, "PreToolUse", "onPreToolUse", []byte(`{"tool_name":"run_command","cmd":"rm -rf /"}`), InvokeOptions{Worktree: worktree})
	if err != nil || !denyOut.Blocked || denyOut.ExitCode != 2 {
		t.Fatalf("expected destructive hook block (exit 2): err=%v out=%+v", err, denyOut)
	}
}

func TestSandboxAsyncFetchFSAndSecurityGuards(t *testing.T) {
	dataDir := t.TempDir()
	worktree := t.TempDir()
	outsideFile := filepath.Join(t.TempDir(), "secret.txt")
	writeFile(t, outsideFile, "top-secret")
	writeFile(t, filepath.Join(worktree, "hello.txt"), "workspace-content")

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true,"greeting":"from-http"}`))
	}))
	defer srv.Close()

	pluginDir := filepath.Join(t.TempDir(), "sandbox-test")
	writeFile(t, filepath.Join(pluginDir, "plugin.json"), `{
  "name": "Sandbox Test",
  "script": {
    "entry": "index.ts",
    "timeout_ms": 1500,
    "memory_limit_mb": 16,
    "permissions": ["fs:workspace:read", "net:127.0.0.1"]
  }
}`)
	writeFile(t, filepath.Join(pluginDir, "index.ts"), `
import fs from "node:fs/promises";

export async function readWorkspace(): Promise<{ content: string }> {
  const txt: string = await fs.readFile("/workspace/hello.txt", "utf8");
  return { content: txt };
}

export async function tryEscapeFS() {
  return await fs.readFile("/workspace/../secret.txt", "utf8");
}

export async function tryWriteReadOnly() {
  await fs.writeFile("/workspace/nope.txt", "bad");
  return "written";
}

export async function asyncFetch(req: { url: string }) {
  const resp = await fetch(req.url);
  return await resp.json();
}

export async function blockedFetch() {
  const resp = await fetch("https://example.com/");
  return await resp.text();
}

export function tryEval() {
  return eval("1 + 1");
}

export function infiniteLoop() {
  while (true) {}
}
`)

	mgr := NewManager(dataDir)
	ctx := context.Background()

	// 1. Permitted read inside /workspace succeeds via async node:fs/promises.
	rdRes, err := mgr.Invoke(ctx, pluginDir, "readWorkspace", nil, InvokeOptions{Worktree: worktree})
	if err != nil || !strings.Contains(rdRes.ValueJSON, "workspace-content") {
		t.Fatalf("readWorkspace failed: err=%v res=%+v", err, rdRes)
	}

	// 2. Path traversal outside /workspace MUST fail.
	if _, err := mgr.Invoke(ctx, pluginDir, "tryEscapeFS", nil, InvokeOptions{Worktree: worktree}); err == nil {
		t.Fatal("expected path traversal escape to be rejected")
	}

	// 3. Write on read-only workspace mount MUST fail (EROFS).
	if _, err := mgr.Invoke(ctx, pluginDir, "tryWriteReadOnly", nil, InvokeOptions{Worktree: worktree}); err == nil {
		t.Fatal("expected write on fs:workspace:read mount to fail")
	}

	// 4. Permitted async fetch succeeds through moejs/eventloop + webapi.
	fRes, err := mgr.Invoke(ctx, pluginDir, "asyncFetch", map[string]any{"url": srv.URL}, InvokeOptions{Worktree: worktree})
	if err != nil || !strings.Contains(fRes.ValueJSON, "from-http") {
		t.Fatalf("asyncFetch failed: err=%v res=%+v", err, fRes)
	}

	// 5. Unlisted host fetch MUST be blocked by net:<host> allowlist.
	if _, err := mgr.Invoke(ctx, pluginDir, "blockedFetch", nil, InvokeOptions{Worktree: worktree}); err == nil {
		t.Fatal("expected fetch to unlisted host to be blocked")
	}

	// 6. Dynamic code eval() MUST be blocked (DisableDynamicCode=true).
	if _, err := mgr.Invoke(ctx, pluginDir, "tryEval", nil, InvokeOptions{Worktree: worktree}); err == nil {
		t.Fatal("expected eval() to be rejected by DisableDynamicCode")
	}

	// 7. Infinite loop MUST be cleanly interrupted within timeout.
	start := time.Now()
	if _, err := mgr.Invoke(ctx, pluginDir, "infiniteLoop", nil, InvokeOptions{Worktree: worktree, Timeout: 250 * time.Millisecond}); err == nil {
		t.Fatal("expected infinite loop to time out")
	} else if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("expected prompt timeout interrupt, took %v", elapsed)
	}
}
