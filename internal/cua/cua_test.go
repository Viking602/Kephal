package cua

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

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

func intPtr(v int) *int { return &v }
