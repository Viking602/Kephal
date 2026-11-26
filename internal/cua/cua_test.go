package cua

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"vortex/internal/domain"
)

func TestIsShellDesktopInputCommand(t *testing.T) {
	blocked := []string{
		`osascript -e 'tell application "System Events" to keystroke "hello"'`,
		`osascript -e 'tell application "System Events" to click button 1 of window 1'`,
		`/usr/local/bin/cliclick c:100,200`,
		`python3 -c 'import Quartz; Quartz.CGEventPost(0, ev)'`,
		`xdotool key ctrl+c`,
		`python3 -c 'import pyautogui; pyautogui.click()'`,
		`cua-driver click --pid 123`,
		`~/.local/bin/cua-driver type-text "hi"`,
		`rg "foo" . && osascript -e 'tell application "System Events" to key code 36'`,
		`echo $(cliclick c:10,20)`,
		`rg "$(cua-driver click --pid 1)" README.md`,
		`cat <<EOF > run.sh` + "\n" + `cliclick c:10,10` + "\nEOF",
	}
	for _, cmd := range blocked {
		if !IsShellDesktopInputCommand(cmd) {
			t.Errorf("expected shell desktop input command to be BLOCKED: %q", cmd)
		}
	}

	allowed := []string{
		`go test ./...`,
		`rg "cliclick|CGEventPost|System Events" internal/`,
		`grep -rn "pyautogui" .`,
		`git log -S "CGEventPost" -p`,
		`git diff HEAD~1`,
		`cat internal/cua/guard.go`,
		`sed -n '1,40p' internal/cua/guard.go`,
		`cua-driver --version`,
		`cua-driver status`,
		`cua-driver health`,
		`brew install cliclick`,
		`pip install pyautogui`,
		`osascript -e 'tell application "Finder" to get name of front window'`,
	}
	for _, cmd := range allowed {
		if IsShellDesktopInputCommand(cmd) {
			t.Errorf("expected benign command to be ALLOWED: %q", cmd)
		}
	}
}

func TestRunShellGuardHookAllRuntimes(t *testing.T) {
	claudePayload := `{"tool_name":"Bash","tool_input":{"command":"osascript -e 'tell application \"System Events\" to keystroke \"x\"'"}}`
	var out, errBuf bytes.Buffer
	code := RunShellGuardHook("claude", true, strings.NewReader(claudePayload), &out, &errBuf)
	if code != 2 || !strings.Contains(errBuf.String(), ShellDesktopInputDenialCode) {
		t.Fatalf("claude block mismatch: code=%d stderr=%q", code, errBuf.String())
	}

	agyPayload := `{"toolCall":{"name":"run_command","args":{"CommandLine":"cua-driver click --pid 10"}}}`
	out.Reset()
	errBuf.Reset()
	code = RunShellGuardHook("agy", true, strings.NewReader(agyPayload), &out, &errBuf)
	if code != 0 {
		t.Fatalf("agy block expected exit 0 JSON deny, got %d", code)
	}
	var resp map[string]any
	if err := json.Unmarshal(out.Bytes(), &resp); err != nil || resp["decision"] != "deny" {
		t.Fatalf("agy deny JSON mismatch: %s (err=%v)", out.String(), err)
	}

	// Safe command on AGY -> allow
	out.Reset()
	errBuf.Reset()
	safePayload := `{"toolCall":{"name":"run_command","args":{"CommandLine":"cua-driver status"}}}`
	code = RunShellGuardHook("agy", true, strings.NewReader(safePayload), &out, &errBuf)
	if code != 0 || !strings.Contains(out.String(), `"allow"`) {
		t.Fatalf("agy allow mismatch: code=%d out=%q", code, out.String())
	}
}

func TestBlockedSessionHotkey(t *testing.T) {
	blockedCases := []struct {
		tool string
		args map[string]any
	}{
		{"hotkey", map[string]any{"keys": []any{"Command", "Control", "Q"}}},
		{"hotkey", map[string]any{"keys": []any{"cmd", "shift", "q"}}},
		{"hotkey", map[string]any{"keys": []any{"super", "l"}}},
		{"hotkey", map[string]any{"keys": []any{"ctrl", "alt", "del"}}},
		{"press_key", map[string]any{"key": "q", "modifiers": []any{"cmd", "ctrl"}}},
		{"press_key", map[string]any{"key": "Power", "modifiers": []any{"ctrl"}}},
	}
	for _, tc := range blockedCases {
		if _, blocked := BlockedSessionHotkey(tc.tool, tc.args); !blocked {
			t.Errorf("expected %s %+v to be blocked", tc.tool, tc.args)
		}
	}

	if _, blocked := BlockedSessionHotkey("hotkey", map[string]any{"keys": []any{"cmd", "c"}}); blocked {
		t.Fatal("cmd+c should be allowed")
	}
	if _, blocked := BlockedSessionHotkey("press_key", map[string]any{"key": "Return"}); blocked {
		t.Fatal("Return should be allowed")
	}
}

func TestInterpretPermissions(t *testing.T) {
	// Granted macOS with driver-daemon attribution
	granted := InterpretPermissions("darwin", map[string]any{
		"accessibility":               true,
		"screen_recording":            true,
		"screen_recording_capturable": true,
		"source":                      map[string]any{"attribution": "driver-daemon"},
	})
	if granted.Status != domain.PermGranted || granted.StaleScreenRecordingGrant {
		t.Fatalf("expected granted without stale warning: %+v", granted)
	}

	// Stale Screen Recording grant (toggled on in Settings, but not capturable!)
	stale := InterpretPermissions("darwin", map[string]any{
		"accessibility":               true,
		"screen_recording":            true,
		"screen_recording_capturable": false,
		"source":                      map[string]any{"attribution": "driver-daemon"},
	})
	if stale.Status == domain.PermGranted || !stale.StaleScreenRecordingGrant {
		t.Fatalf("expected missing with stale warning: %+v", stale)
	}

	// Wrong TCC attribution (not driver-daemon)
	wrongAttr := InterpretPermissions("darwin", map[string]any{
		"accessibility":               true,
		"screen_recording":            true,
		"screen_recording_capturable": true,
		"source":                      map[string]any{"attribution": "parent-shell"},
	})
	if wrongAttr.Status == domain.PermGranted {
		t.Fatalf("expected non-driver-daemon attribution to NOT report granted: %+v", wrongAttr)
	}

	// Non-macOS
	lin := InterpretPermissions("linux", nil)
	if lin.Required || lin.Status != domain.PermNotRequired {
		t.Fatalf("expected linux permissions not_required: %+v", lin)
	}
}

func TestClearStaleInstallLockAt(t *testing.T) {
	dir := t.TempDir()
	lockDir := filepath.Join(dir, ".install.lock.d")
	if err := os.MkdirAll(lockDir, 0o755); err != nil {
		t.Fatal(err)
	}
	// Dead PID 999999 should be cleared
	if err := os.WriteFile(filepath.Join(lockDir, "info"), []byte("pid=999999\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if !clearStaleInstallLockAt(lockDir) {
		t.Fatal("expected dead PID lock dir to be cleared")
	}
	if _, err := os.Stat(lockDir); !os.IsNotExist(err) {
		t.Fatal("lock dir should have been removed")
	}

	// Alive current process PID must NOT be cleared
	if err := os.MkdirAll(lockDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(lockDir, "info"), []byte("pid="+strconvItoa(os.Getpid())+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if clearStaleInstallLockAt(lockDir) {
		t.Fatal("live PID lock dir must NOT be cleared")
	}
}

func strconvItoa(n int) string {
	b, _ := json.Marshal(n)
	return string(b)
}

func TestWindowSnapshotTrackerAndWithoutDuplicateElements(t *testing.T) {
	tr := NewWindowSnapshotTracker()
	s1 := tr.Record("thread-1", 42, 100, &ObservationScope{Query: "AXButton", HasQuery: true, MaxElements: 100})
	tr.RegisterAlias(s1, "drv-snap-1")
	tr.RecordElements(s1, []any{
		map[string]any{
			"element_index": 3,
			"element_token": "tok-3",
			"role":          "AXSecureTextField",
			"frame":         map[string]any{"x": 10.0, "y": 20.0, "w": 120.0, "h": 30.0},
		},
	})

	if v := tr.Validate("thread-1", s1, 42, intPtr(100)); !v.OK {
		t.Fatalf("expected s1 valid, got %+v", v)
	}
	if tr.DriverSnapshotID("thread-1", s1) != "drv-snap-1" {
		t.Fatalf("driver alias lookup failed")
	}
	if role := tr.ElementRole("thread-1", 42, intPtr(100), s1, "tok-3", nil); role != "AXSecureTextField" {
		t.Fatalf("expected AXSecureTextField role, got %q", role)
	}

	// Supersede with s2
	s2 := tr.Record("thread-1", 42, 100, nil)
	if v := tr.Validate("thread-1", s1, 42, intPtr(100)); v.OK || v.Reason != "superseded" || v.LatestSnapshotID != s2 {
		t.Fatalf("expected s1 superseded by s2, got %+v", v)
	}

	// WithoutDuplicateElements removes elements when tree_markdown is non-empty
	stripped := WithoutDuplicateElements("get_window_state", map[string]any{
		"tree_markdown": "[0] AXButton Submit",
		"elements":      []any{map[string]any{"element_index": 0}},
	})
	if _, has := stripped["elements"]; has {
		t.Fatal("expected elements array to be stripped when tree_markdown is present")
	}
}

type mockDriverCaller struct {
	schemas map[string]DriverToolSchema
	calls   []mockDriverCall
	handler func(tool string, args map[string]any) (map[string]any, error)
}

type mockDriverCall struct {
	tool string
	args map[string]any
}

func (m *mockDriverCaller) EnsureSchemas(_ context.Context, _ string) (map[string]DriverToolSchema, error) {
	return m.schemas, nil
}
func (m *mockDriverCaller) CallDriverTool(_ context.Context, _, _, toolName string, args map[string]any, _ bool) (map[string]any, error) {
	m.calls = append(m.calls, mockDriverCall{tool: toolName, args: cloneShallowMap(args)})
	if m.handler != nil {
		return m.handler(toolName, args)
	}
	return map[string]any{"ok": true}, nil
}
func (m *mockDriverCaller) DriverSessionID(string) string { return "mock-session" }
func (m *mockDriverCaller) HasActiveSessions() bool       { return false }
func (m *mockDriverCaller) CloseSession(string)           {}
func (m *mockDriverCaller) CloseAll()                     {}

func TestFacadeGuardsAndChunkedTypeText(t *testing.T) {
	boolFalse := false
	mock := &mockDriverCaller{
		schemas: map[string]DriverToolSchema{
			"get_window_state": {
				Name: "get_window_state",
				Properties: map[string]any{
					"pid": map[string]any{}, "window_id": map[string]any{},
					"include_screenshot": map[string]any{}, "max_elements": map[string]any{},
					"max_depth": map[string]any{}, "tree_format": map[string]any{},
					"screenshot_out_file": map[string]any{},
				},
				Required:             []string{"pid", "window_id"},
				AdditionalProperties: &boolFalse,
			},
			"set_value": {
				Name: "set_value",
				Properties: map[string]any{
					"pid": map[string]any{}, "window_id": map[string]any{},
					"element_token": map[string]any{}, "value": map[string]any{},
				},
				Required:             []string{"pid", "window_id", "value"},
				AdditionalProperties: &boolFalse,
			},
			"type_text": {
				Name: "type_text",
				Properties: map[string]any{
					"pid": map[string]any{}, "window_id": map[string]any{},
					"text": map[string]any{},
				},
				Required:             []string{"pid", "text"},
				AdditionalProperties: &boolFalse,
			},
			"click": {
				Name: "click",
				Properties: map[string]any{
					"pid": map[string]any{}, "window_id": map[string]any{},
					"element_token": map[string]any{}, "delivery_mode": map[string]any{},
				},
				Required:             []string{"pid"},
				AdditionalProperties: &boolFalse,
			},
		},
		handler: func(tool string, args map[string]any) (map[string]any, error) {
			if tool == "get_window_state" {
				return map[string]any{
					"ok":            true,
					"snapshot_id":   "drv-1",
					"tree_markdown": "[0] AXSecureTextField Password\n[1] AXButton Sign In",
					"elements": []any{
						map[string]any{"element_index": 0, "element_token": "tok-pw", "role": "AXSecureTextField"},
						map[string]any{"element_index": 1, "element_token": "tok-btn", "role": "AXButton"},
					},
				}, nil
			}
			return map[string]any{"ok": true, "effect": "confirmed"}, nil
		},
	}

	tmp := t.TempDir()
	worktree := filepath.Join(tmp, "repo")
	_ = os.MkdirAll(worktree, 0o755)
	facade := NewFacade(filepath.Join(tmp, "data"), mock, func(context.Context) domain.ComputerDriverStatus {
		return domain.ComputerDriverStatus{Installed: true, DaemonRunning: true}
	})
	// Simulate idle desktop (not locked, no secure input)
	idleState := DesktopState{IdleSeconds: 10, IdleKnown: true}
	facade.desktopStateFn = func(context.Context) DesktopState { return idleState }
	cctx := CallContext{SessionID: "t1", Worktree: worktree}

	// 1. list_tools progressive disclosure
	lt := facade.ListTools([]string{"status", "click"})
	toolsList := lt["tools"].([]ToolDefinition)
	if len(toolsList) != 2 {
		t.Fatalf("expected 2 filtered tools, got %d", len(toolsList))
	}

	// 2. get_window_state injects managed screenshot path & returns host snapshot_id
	obs := facade.CallTool(context.Background(), cctx, "get_window_state", map[string]any{"pid": 99, "window_id": 7})
	if obs.IsError {
		t.Fatalf("get_window_state failed: %+v", obs.Payload)
	}
	snapID, _ := obs.Payload["snapshot_id"].(string)
	if !strings.HasPrefix(snapID, "ws-") {
		t.Fatalf("expected host snapshot_id ws-*, got %q", snapID)
	}

	// 3. SECURE_FIELD blocks set_value on AXSecureTextField
	secRes := facade.CallTool(context.Background(), cctx, "set_value", map[string]any{
		"pid": 99, "window_id": 7, "element_token": "tok-pw", "value": "secret123",
	})
	if !secRes.IsError || secRes.Payload["errorCode"] != "SECURE_FIELD" {
		t.Fatalf("expected SECURE_FIELD block, got %+v", secRes.Payload)
	}

	// 4. Path outside workspace blocked with PATH_NOT_ALLOWED
	pathRes := facade.CallTool(context.Background(), cctx, "get_window_state", map[string]any{
		"pid": 99, "window_id": 7, "screenshot_out_file": "/etc/passwd.png",
	})
	if !pathRes.IsError || pathRes.Payload["errorCode"] != "PATH_NOT_ALLOWED" {
		t.Fatalf("expected PATH_NOT_ALLOWED, got %+v", pathRes.Payload)
	}

	// 5. USER_INPUT_ACTIVE blocks foreground click when idle < 3s
	idleState = DesktopState{IdleSeconds: 0.4, IdleKnown: true}
	userRes := facade.CallTool(context.Background(), cctx, "click", map[string]any{
		"pid": 99, "window_id": 7, "element_token": "tok-btn", "delivery_mode": "foreground",
	})
	if !userRes.IsError || userRes.Payload["errorCode"] != "USER_INPUT_ACTIVE" {
		t.Fatalf("expected USER_INPUT_ACTIVE, got %+v", userRes.Payload)
	}

	// 6. type_text chunks > 400 runes cleanly into 3 chunks (950 runes)
	idleState = DesktopState{IdleSeconds: 10, IdleKnown: true}
	mock.calls = nil
	longText := strings.Repeat("a", 950)
	ttRes := facade.CallTool(context.Background(), cctx, "type_text", map[string]any{
		"pid": 99, "window_id": 7, "text": longText,
	})
	if ttRes.IsError {
		t.Fatalf("chunked type_text failed: %+v", ttRes.Payload)
	}
	if len(mock.calls) != 3 {
		t.Fatalf("expected 3 chunked type_text driver calls for 950 runes, got %d", len(mock.calls))
	}

	// 7. HOTKEY_BLOCKED refuses Cmd+Ctrl+Q
	hkRes := facade.CallTool(context.Background(), cctx, "hotkey", map[string]any{
		"pid": 99, "keys": []any{"cmd", "ctrl", "q"},
	})
	if !hkRes.IsError || hkRes.Payload["errorCode"] != "HOTKEY_BLOCKED" {
		t.Fatalf("expected HOTKEY_BLOCKED, got %+v", hkRes.Payload)
	}
}

func TestDecodeDriverCallResultPreservesContentMessage(t *testing.T) {
	res := &mcp.CallToolResult{
		IsError: true,
		StructuredContent: map[string]any{
			"code": "tool_invocation_failed",
		},
		Content: []mcp.Content{
			&mcp.TextContent{Text: `App "Chrome" was not found in shell:AppsFolder or by Windows PATH/association lookup: 0x80070002`},
		},
	}
	got := decodeDriverCallResult(res)
	if okVal, _ := got["ok"].(bool); okVal {
		t.Fatalf("expected ok=false, got %+v", got)
	}
	if msg := stringField(got, "message"); !strings.Contains(msg, "shell:AppsFolder") {
		t.Fatalf("expected content text preserved in message, got %+v", got)
	}
	if code := stringField(got, "code"); code != "tool_invocation_failed" {
		t.Fatalf("expected code preserved, got %q", code)
	}
}

func TestFacadeListWindowsAndAppsHostFilteringWithStrictDriverSchema(t *testing.T) {
	boolFalse := false
	mock := &mockDriverCaller{
		schemas: map[string]DriverToolSchema{
			"list_windows": {
				Name: "list_windows",
				Properties: map[string]any{
					"app": map[string]any{}, "on_screen_only": map[string]any{},
					"pid": map[string]any{}, "session": map[string]any{},
				},
				AdditionalProperties: &boolFalse,
			},
			"list_apps": {
				Name:                 "list_apps",
				Properties:           map[string]any{"session": map[string]any{}},
				AdditionalProperties: &boolFalse,
			},
			"get_agent_cursor_state": {
				Name:                 "get_agent_cursor_state",
				Properties:           map[string]any{"session": map[string]any{}},
				Required:             []string{"session"},
				AdditionalProperties: &boolFalse,
			},
		},
		handler: func(tool string, args map[string]any) (map[string]any, error) {
			switch tool {
			case "list_windows":
				return map[string]any{
					"current_space_id": nil,
					"_legacy_windows":  []any{map[string]any{"pid": 100}},
					"windows": []any{
						map[string]any{"pid": 100, "window_id": 1001, "app_name": "chrome.exe", "title": "Google Search - Google Chrome", "is_on_screen": true, "minimized": false},
						map[string]any{"pid": 200, "window_id": 2002, "app_name": "StarRail.exe", "title": "崩坏：星穹铁道", "is_on_screen": true, "minimized": false},
						map[string]any{"pid": 300, "window_id": 3003, "app_name": "vortex.exe", "title": "Vortex - D:\\code\\Akivili", "is_on_screen": false, "minimized": true},
					},
				}, nil
			case "list_apps":
				return map[string]any{
					"apps": []any{
						map[string]any{"name": "chrome.exe", "kind": "desktop", "running": true, "pid": 100, "bundle_id": nil, "launch_path": nil, "windows": []any{}},
						map[string]any{"name": "Google Chrome", "kind": "desktop", "running": false, "pid": 0, "bundle_id": `C:\Program Files\Google\Chrome\Application\chrome.exe`, "launch_path": `"C:\Program Files\Google\Chrome\Application\chrome.exe" --source-shortcut-location=start-menu`, "windows": []any{}},
						map[string]any{"name": "Windows 记事本", "kind": "uwp", "running": false, "pid": 0, "bundle_id": "Microsoft.WindowsNotepad_8wekyb3d8bbwe", "launch_path": `shell:appsFolder\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App`, "windows": []any{}},
						map[string]any{"name": "微信", "kind": "desktop", "running": false, "pid": 0, "bundle_id": `C:\Program Files\Tencent\Weixin\Weixin.exe`, "launch_path": `C:\Program Files\Tencent\Weixin\Weixin.exe`, "windows": []any{}},
						map[string]any{"name": "卸载微信", "kind": "desktop", "running": false, "pid": 0, "bundle_id": `C:\Program Files\Tencent\Weixin\Uninstall.exe`, "launch_path": `C:\Program Files\Tencent\Weixin\Uninstall.exe`, "windows": []any{}},
						map[string]any{"name": "WebP 映像扩展", "kind": "uwp", "running": false, "pid": 0, "bundle_id": "Microsoft.WebpImageExtension_8wekyb3d8bbwe", "launch_path": `shell:appsFolder\Microsoft.WebpImageExtension_8wekyb3d8bbwe!App`, "windows": []any{}},
					},
				}, nil
			case "get_agent_cursor_state":
				return map[string]any{"ok": true, "session": args["session"]}, nil
			default:
				return map[string]any{"ok": true}, nil
			}
		},
	}

	facade := NewFacade(t.TempDir(), mock, func(context.Context) domain.ComputerDriverStatus {
		return domain.ComputerDriverStatus{Installed: true, DaemonRunning: true}
	})
	cctx := CallContext{SessionID: "t-filter", Worktree: t.TempDir()}

	// 1. list_windows with query / process_name / app alias / workspace_root must NOT fail additionalProperties:false
	resQ := facade.CallTool(context.Background(), cctx, "list_windows", map[string]any{"query": "星穹"})
	if resQ.IsError {
		t.Fatalf("list_windows query failed: %+v", resQ.Payload)
	}
	dataQ := resQ.Payload["data"].(map[string]any)
	if _, hasLegacy := dataQ["_legacy_windows"]; hasLegacy {
		t.Fatal("expected _legacy_windows to be stripped")
	}
	winsQ := dataQ["windows"].([]any)
	if len(winsQ) != 1 || winsQ[0].(map[string]any)["app_name"] != "StarRail.exe" {
		t.Fatalf("unexpected query result: %+v", winsQ)
	}

	resProc := facade.CallTool(context.Background(), cctx, "list_windows", map[string]any{"process_name": "chrome"})
	if resProc.IsError || len(resProc.Payload["data"].(map[string]any)["windows"].([]any)) != 1 {
		t.Fatalf("expected process_name=chrome to match chrome.exe: %+v", resProc.Payload)
	}

	resAlias := facade.CallTool(context.Background(), cctx, "list_windows", map[string]any{"app": "vortex"})
	if resAlias.IsError || len(resAlias.Payload["data"].(map[string]any)["windows"].([]any)) != 1 {
		t.Fatalf("expected app=vortex alias to match vortex.exe: %+v", resAlias.Payload)
	}

	// Verify driver never received host-only filter keys
	for _, c := range mock.calls {
		if c.tool == "list_windows" {
			for _, bad := range []string{"query", "process_name", "workspace_root"} {
				if _, exists := c.args[bad]; exists {
					t.Fatalf("host-only key %q leaked to driver: %+v", bad, c.args)
				}
			}
		}
	}

	// 2. list_apps folds chrome.exe into Google Chrome, extracts AUMID, hides uninstallers/codecs, and filters by alias
	resApps := facade.CallTool(context.Background(), cctx, "list_apps", map[string]any{})
	if resApps.IsError {
		t.Fatalf("list_apps failed: %+v", resApps.Payload)
	}
	allApps := resApps.Payload["data"].(map[string]any)["apps"].([]any)
	if len(allApps) != 3 {
		t.Fatalf("expected 3 clean folded apps (Google Chrome, Windows 记事本, 微信), got %d: %+v", len(allApps), allApps)
	}
	firstApp := allApps[0].(map[string]any)
	if firstApp["name"] != "Google Chrome" || firstApp["running"] != true {
		t.Fatalf("expected folded running Google Chrome sorted first, got %+v", firstApp)
	}

	resNotepad := facade.CallTool(context.Background(), cctx, "list_apps", map[string]any{"query": "notepad"})
	notepadApps := resNotepad.Payload["data"].(map[string]any)["apps"].([]any)
	if len(notepadApps) != 1 || notepadApps[0].(map[string]any)["aumid"] != `Microsoft.WindowsNotepad_8wekyb3d8bbwe!App` {
		t.Fatalf("expected notepad query to find Windows 记事本 with extracted aumid, got %+v", notepadApps)
	}

	resWechat := facade.CallTool(context.Background(), cctx, "list_apps", map[string]any{"query": "wechat"})
	wechatApps := resWechat.Payload["data"].(map[string]any)["apps"].([]any)
	if len(wechatApps) != 1 || wechatApps[0].(map[string]any)["name"] != "微信" {
		t.Fatalf("expected wechat query to match 微信 without 卸载微信, got %+v", wechatApps)
	}

	// 3. get_agent_cursor_state injects required session before AdaptDriverArgs
	curRes := facade.CallTool(context.Background(), cctx, "get_agent_cursor_state", map[string]any{})
	if curRes.IsError {
		t.Fatalf("expected get_agent_cursor_state to inject required session and succeed, got %+v", curRes.Payload)
	}
}

func TestFacadeLaunchAppWindowsRecovery(t *testing.T) {
	boolFalse := false
	var lastLaunchArgs map[string]any
	mock := &mockDriverCaller{
		schemas: map[string]DriverToolSchema{
			"launch_app": {
				Name: "launch_app",
				Properties: map[string]any{
					"name": map[string]any{}, "aumid": map[string]any{},
					"launch_path": map[string]any{}, "path": map[string]any{},
					"bundle_id": map[string]any{}, "session": map[string]any{},
				},
				AdditionalProperties: &boolFalse,
			},
			"list_apps": {
				Name:                 "list_apps",
				Properties:           map[string]any{"session": map[string]any{}},
				AdditionalProperties: &boolFalse,
			},
			"list_windows": {
				Name: "list_windows",
				Properties: map[string]any{
					"pid": map[string]any{}, "session": map[string]any{},
				},
				AdditionalProperties: &boolFalse,
			},
		},
		handler: func(tool string, args map[string]any) (map[string]any, error) {
			switch tool {
			case "launch_app":
				lastLaunchArgs = cloneShallowMap(args)
				if aumid := stringField(args, "aumid"); aumid == "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App" {
					return map[string]any{"ok": true, "pid": 8888, "windows": []any{map[string]any{"window_id": 88881, "pid": 8888}}}, nil
				}
				if p := stringField(args, "path"); p == `C:\Program Files\Tencent\Weixin\Weixin.exe` {
					return map[string]any{"ok": true, "pid": 7777, "windows": []any{map[string]any{"window_id": 77771, "pid": 7777}}}, nil
				}
				if lp := stringField(args, "launch_path"); lp == `C:\Program Files\Tencent\Weixin\Weixin.exe` {
					return map[string]any{"ok": true, "pid": 7777, "windows": []any{map[string]any{"window_id": 77771, "pid": 7777}}}, nil
				}
				// Simulate real cua-driver MCP isError:true response (callErr == nil)
				return map[string]any{
					"ok":      false,
					"isError": true,
					"code":    "tool_invocation_failed",
					"message": `App "` + firstNonEmpty(stringField(args, "name"), stringField(args, "bundle_id")) + `" was not found in shell:AppsFolder or by Windows PATH/association lookup: 0x80070002`,
				}, nil
			case "list_apps":
				return map[string]any{
					"apps": []any{
						map[string]any{"name": "Windows 记事本", "kind": "uwp", "running": false, "bundle_id": "Microsoft.WindowsNotepad_8wekyb3d8bbwe", "launch_path": `shell:appsFolder\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App`},
						map[string]any{"name": "Weixin", "kind": "uwp", "running": false, "bundle_id": "WeixinShare_fv0hcek9q9tbw", "launch_path": `shell:appsFolder\WeixinShare_fv0hcek9q9tbw!App`},
						map[string]any{"name": "微信", "kind": "desktop", "running": false, "bundle_id": `C:\Program Files\Tencent\Weixin\Weixin.exe`, "launch_path": `C:\Program Files\Tencent\Weixin\Weixin.exe`},
						map[string]any{"name": "卸载微信", "kind": "desktop", "running": false, "bundle_id": `C:\Program Files\Tencent\Weixin\Uninstall.exe`, "launch_path": `C:\Program Files\Tencent\Weixin\Uninstall.exe`},
					},
				}, nil
			case "list_windows":
				return map[string]any{
					"windows": []any{
						map[string]any{"pid": 60596, "window_id": 400816, "app_name": "vortex.exe", "title": "Vortex", "is_on_screen": true},
					},
				}, nil
			default:
				return map[string]any{"ok": true}, nil
			}
		},
	}

	facade := NewFacade(t.TempDir(), mock, func(context.Context) domain.ComputerDriverStatus {
		return domain.ComputerDriverStatus{Installed: true, DaemonRunning: true}
	})
	cctx := CallContext{SessionID: "t-launch", Worktree: t.TempDir()}

	// 1. English alias "Notepad" recovers to Windows UWP AUMID on Chinese Windows
	res1 := facade.CallTool(context.Background(), cctx, "launch_app", map[string]any{"name": "Notepad"})
	if res1.IsError || stringField(lastLaunchArgs, "aumid") != "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App" {
		t.Fatalf("expected Notepad recovery via AUMID, res=%+v lastArgs=%+v", res1.Payload, lastLaunchArgs)
	}

	// 2. Non-AUMID bundle_id copied from list_apps recovers to full AUMID with !App
	res2 := facade.CallTool(context.Background(), cctx, "launch_app", map[string]any{"bundle_id": "Microsoft.WindowsNotepad_8wekyb3d8bbwe"})
	if res2.IsError || stringField(lastLaunchArgs, "aumid") != "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App" {
		t.Fatalf("expected non-AUMID bundle_id recovery via AUMID, res=%+v lastArgs=%+v", res2.Payload, lastLaunchArgs)
	}

	// 3. "WeChat" resolves to 微信 clean executable path and NEVER picks 卸载微信 or WeixinShare extension
	res3 := facade.CallTool(context.Background(), cctx, "launch_app", map[string]any{"name": "WeChat"})
	if res3.IsError || stringField(lastLaunchArgs, "path") != `C:\Program Files\Tencent\Weixin\Weixin.exe` {
		t.Fatalf("expected WeChat recovery via clean desktop path, res=%+v lastArgs=%+v", res3.Payload, lastLaunchArgs)
	}

	// 4. Running app "vortex" (not in list_apps) locates vortex.exe via list_windows
	res4 := facade.CallTool(context.Background(), cctx, "launch_app", map[string]any{"name": "vortex"})
	if res4.IsError {
		t.Fatalf("expected running vortex.exe to be located, got %+v", res4.Payload)
	}
	data4 := res4.Payload["data"].(map[string]any)
	if data4["located"] != true || data4["pid"] != 60596 {
		t.Fatalf("unexpected running locate data: %+v", data4)
	}

	// 5. Truly missing app returns structured recovery with target_selected=false
	res5 := facade.CallTool(context.Background(), cctx, "launch_app", map[string]any{"name": "DefinitelyMissingApp999"})
	if !res5.IsError {
		t.Fatalf("expected missing app to return error, got %+v", res5.Payload)
	}
	rec5, _ := res5.Payload["recovery"].(map[string]any)
	if rec5 == nil || rec5["target_selected"] != false || rec5["next_step"] != "choose_application" {
		t.Fatalf("expected structured recovery on unresolved launch_app, got %+v", res5.Payload)
	}
}

func TestFacadeHostTokenTranslationAndMinimizedWindow(t *testing.T) {
	boolFalse := false
	var clickedToken string
	mock := &mockDriverCaller{
		schemas: map[string]DriverToolSchema{
			"get_window_state": {
				Name: "get_window_state",
				Properties: map[string]any{
					"pid": map[string]any{}, "window_id": map[string]any{},
					"include_screenshot": map[string]any{}, "max_elements": map[string]any{},
					"max_depth": map[string]any{}, "tree_format": map[string]any{},
					"screenshot_out_file": map[string]any{}, "session": map[string]any{},
				},
				Required:             []string{"pid", "window_id"},
				AdditionalProperties: &boolFalse,
			},
			"list_windows": {
				Name:                 "list_windows",
				Properties:           map[string]any{"session": map[string]any{}},
				AdditionalProperties: &boolFalse,
			},
			"click": {
				Name: "click",
				Properties: map[string]any{
					"pid": map[string]any{}, "window_id": map[string]any{},
					"element_token": map[string]any{}, "session": map[string]any{},
				},
				Required:             []string{"pid"},
				AdditionalProperties: &boolFalse,
			},
			"bring_to_front": {
				Name: "bring_to_front",
				Properties: map[string]any{
					"pid": map[string]any{}, "window_id": map[string]any{}, "session": map[string]any{},
				},
				Required:             []string{"pid"},
				AdditionalProperties: &boolFalse,
			},
		},
		handler: func(tool string, args map[string]any) (map[string]any, error) {
			switch tool {
			case "get_window_state":
				return map[string]any{
					"snapshot_id":      "s0000000a",
					"screenshot_error": "cannot capture minimized window: Call bring_to_front",
					"tree_markdown":    "- [0] Button \"Restore\"",
					"elements": []any{
						map[string]any{"element_index": 0, "element_token": "s0000000a:0", "role": "Button"},
					},
				}, nil
			case "list_windows":
				return map[string]any{
					"windows": []any{
						map[string]any{"pid": 55, "window_id": 5501, "app_name": "app.exe", "title": "Minimized App", "is_on_screen": false, "minimized": true},
					},
				}, nil
			case "click":
				clickedToken = stringField(args, "element_token")
				return map[string]any{"ok": true, "effect": "confirmed"}, nil
			default:
				return map[string]any{"ok": true}, nil
			}
		},
	}

	facade := NewFacade(t.TempDir(), mock, func(context.Context) domain.ComputerDriverStatus {
		return domain.ComputerDriverStatus{Installed: true, DaemonRunning: true}
	})
	facade.desktopStateFn = func(context.Context) DesktopState {
		return DesktopState{IdleSeconds: 10, IdleKnown: true}
	}
	cctx := CallContext{SessionID: "t-min", Worktree: t.TempDir()}

	// 1. Default get_window_state on minimized window preserves valid UIA tree instead of failing CUA_UNAVAILABLE
	obs := facade.CallTool(context.Background(), cctx, "get_window_state", map[string]any{"pid": 55, "window_id": 5501})
	if obs.IsError {
		t.Fatalf("expected minimized window with valid UIA tree to succeed when include_screenshot omitted, got %+v", obs.Payload)
	}
	hostSnapID := stringField(obs.Payload, "snapshot_id")
	if !strings.HasPrefix(hostSnapID, "ws-") {
		t.Fatalf("expected host ws-* snapshot_id, got %q", hostSnapID)
	}

	// 2. Constructing element_token using top-level host snapshot_id (ws-*:0) auto-translates to s0000000a:0
	clk := facade.CallTool(context.Background(), cctx, "click", map[string]any{
		"pid": 55, "window_id": 5501, "element_token": hostSnapID + ":0",
	})
	if clk.IsError || clickedToken != "s0000000a:0" {
		t.Fatalf("expected host token translated to driver token s0000000a:0, got clk=%+v token=%q", clk.Payload, clickedToken)
	}

	// 3. Explicit include_screenshot:true on minimized window reports window_not_on_screen + recovery discovery
	obsShot := facade.CallTool(context.Background(), cctx, "get_window_state", map[string]any{
		"pid": 55, "window_id": 5501, "include_screenshot": true,
	})
	if !obsShot.IsError || obsShot.Payload["reason"] != "window_not_on_screen" || obsShot.Payload["recovery"] == nil {
		t.Fatalf("expected window_not_on_screen with recovery discovery, got %+v", obsShot.Payload)
	}

	// 4. bring_to_front enforces USER_INPUT_ACTIVE guard when user is active
	facade.lastAgentWrite = time.Time{}
	facade.desktopStateFn = func(context.Context) DesktopState {
		return DesktopState{IdleSeconds: 0.2, IdleKnown: true}
	}
	btf := facade.CallTool(context.Background(), cctx, "bring_to_front", map[string]any{"pid": 55, "window_id": 5501})
	if !btf.IsError || btf.Payload["errorCode"] != "USER_INPUT_ACTIVE" {
		t.Fatalf("expected USER_INPUT_ACTIVE on bring_to_front while user active, got %+v", btf.Payload)
	}

	// 5. evaluateToolOutcome detects structured status="refused"
	oc := evaluateToolOutcome("list_windows", map[string]any{
		"status":  "refused",
		"refusal": map[string]any{"code": "invalid_arguments", "message": "unknown arg"},
	})
	if oc.ok || oc.errorCode != "invalid_arguments" {
		t.Fatalf("expected status=refused to fail with invalid_arguments, got %+v", oc)
	}
}

func intPtr(v int) *int { return &v }

func TestLiveCuaSmoke(t *testing.T) {
	if os.Getenv("VORTEX_CUA_LIVE_SMOKE") != "1" {
		t.Skip("set VORTEX_CUA_LIVE_SMOKE=1 to run read-only live driver smoke test")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()

	mgr := NewManager(t.TempDir(), domain.ComputerUseConfig{Enabled: true})
	defer mgr.Shutdown()

	wd, _ := os.Getwd()
	cctx := CallContext{SessionID: "live-smoke-1", Worktree: wd}

	logResult := func(label string, res CallResult) {
		b, _ := json.Marshal(res.Payload)
		preview := string(b)
		if len(preview) > 600 {
			preview = preview[:600] + "..."
		}
		t.Logf("[%s] isError=%v len=%d payload=%s", label, res.IsError, len(b), preview)
	}

	st := mgr.CallTool(ctx, cctx, "status", map[string]any{})
	logResult("status", st)
	if st.IsError {
		t.Fatalf("status failed: %+v", st.Payload)
	}

	// 1. Filtered list_windows with session_goal, query, process_name, app alias
	allWin := mgr.CallTool(ctx, cctx, "list_windows", map[string]any{"session_goal": "Read-only live smoke"})
	logResult("list_windows(all)", allWin)
	if allWin.IsError {
		t.Fatalf("list_windows(all) failed: %+v", allWin.Payload)
	}
	allData, _ := allWin.Payload["data"].(map[string]any)
	if _, hasLegacy := allData["_legacy_windows"]; hasLegacy {
		t.Fatalf("expected _legacy_windows stripped from list_windows")
	}
	allWins, _ := allData["windows"].([]any)
	if len(allWins) == 0 {
		t.Fatalf("expected live daemon to report >0 windows, got 0")
	}
	firstWin, _ := allWins[0].(map[string]any)
	if proc, ok := firstWin["process"].(map[string]any); !ok || stringField(proc, "name") == "" || stringField(proc, "executable") == "" {
		t.Fatalf("expected enriched process metadata on live window, got %+v", firstWin)
	}

	qWin := mgr.CallTool(ctx, cctx, "list_windows", map[string]any{"query": stringField(firstWin, "app_name")})
	logResult("list_windows(query)", qWin)
	if qWin.IsError {
		t.Fatalf("list_windows(query) failed: %+v", qWin.Payload)
	}
	appAliasWin := mgr.CallTool(ctx, cctx, "list_windows", map[string]any{"app": strings.TrimSuffix(stringField(firstWin, "app_name"), ".exe")})
	logResult("list_windows(app alias)", appAliasWin)
	if appAliasWin.IsError {
		t.Fatalf("list_windows(app alias) failed: %+v", appAliasWin.Payload)
	}

	// 2. list_apps host filtering + AUMID extraction + noise filtering
	for _, q := range []string{"notepad", "chrome", "wechat"} {
		appsRes := mgr.CallTool(ctx, cctx, "list_apps", map[string]any{"query": q})
		logResult("list_apps("+q+")", appsRes)
		if appsRes.IsError {
			t.Fatalf("list_apps(%s) failed: %+v", q, appsRes.Payload)
		}
	}

	// 3. get_agent_cursor_state (validates pre-adapt session injection)
	cursorRes := mgr.CallTool(ctx, cctx, "get_agent_cursor_state", map[string]any{})
	logResult("get_agent_cursor_state", cursorRes)
	if cursorRes.IsError {
		t.Fatalf("get_agent_cursor_state failed: %+v", cursorRes.Payload)
	}

	// 4. launch_app recovery on nonexistent app (read-only: launches nothing)
	missRes := mgr.CallTool(ctx, cctx, "launch_app", map[string]any{"name": "__nonexistent_probe_xyz__"})
	logResult("launch_app(nonexistent)", missRes)
	if !missRes.IsError {
		t.Fatalf("expected nonexistent launch_app to fail with recovery payload")
	}
	if strings.TrimSpace(stringField(missRes.Payload, "message")) == "" {
		t.Fatalf("expected real error message preserved on launch_app failure: %+v", missRes.Payload)
	}
	rec, _ := missRes.Payload["recovery"].(map[string]any)
	if rec == nil || rec["next_step"] != "choose_application" {
		t.Fatalf("expected structured recovery on launch_app failure, got %+v", missRes.Payload)
	}

	// 5. Read-only get_window_state on a minimized window if present (otherwise first window)
	target := firstWin
	for _, item := range allWins {
		if m, ok := item.(map[string]any); ok {
			if min, ok := readBoolField(m, "minimized"); ok && min {
				target = m
				break
			}
		}
	}
	obsRes := mgr.CallTool(ctx, cctx, "get_window_state", map[string]any{
		"pid":       target["pid"],
		"window_id": target["window_id"],
	})
	logResult("get_window_state(target)", obsRes)
	if obsRes.IsError {
		t.Fatalf("get_window_state failed on target window %+v: %+v", target, obsRes.Payload)
	}
}
