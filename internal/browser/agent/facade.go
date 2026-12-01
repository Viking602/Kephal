package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"sync"

	"kephal/internal/browser"
	"kephal/internal/browser/policy"
)

// ToolDef describes one progressive-disclosure browser tool exposed via the built-in browser MCP.
type ToolDef struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	ReadOnly    bool           `json:"read_only,omitempty"`
	InputSchema map[string]any `json:"input_schema"`
}

// CallContext scopes a browser tool call to the calling Vortex thread.
type CallContext struct {
	ThreadID string
	Worktree string
}

// CallResult is the structured JSON outcome returned by Facade.CallTool.
type CallResult struct {
	IsError bool           `json:"is_error,omitempty"`
	Payload map[string]any `json:"payload"`
}

// Facade executes guarded AI Agent browser automation tools over browser.Manager.
// It enforces per-thread tab ownership, allow-listed CDP calls, sensitive-field redaction,
// and caches per-tab accessibility element refs (e1, e2, ...) between snapshot and click/type.
type Facade struct {
	mgr *browser.Manager

	mu   sync.Mutex
	refs map[uint64]map[string]ElementRef
}

func NewFacade(mgr *browser.Manager) *Facade {
	return &Facade{
		mgr:  mgr,
		refs: make(map[uint64]map[string]ElementRef),
	}
}

const (
	ListToolsDescription = "List available built-in Chromium browser tools (open, navigate, snapshot, click, type, screenshot, diagnostics) and their parameter schemas."
	CallToolDescription  = "Execute a built-in Chromium browser tool from list_tools inside the current session's isolated browser tabs."
)

var toolCatalog = []ToolDef{
	{
		Name:        "browser_status",
		Description: "Check whether the built-in CEF browser engine is installed/ready and list open tabs in this session.",
		ReadOnly:    true,
		InputSchema: map[string]any{"type": "object", "properties": map[string]any{}},
	},
	{
		Name:        "browser_open",
		Description: "Open a new managed browser tab for this session and navigate to an HTTP(S) or loopback URL.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"url":     map[string]any{"type": "string", "description": "HTTP/HTTPS URL or :port shorthand"},
				"private": map[string]any{"type": "boolean", "description": "Use an isolated ephemeral private context"},
			},
			"required": []string{"url"},
		},
	},
	{
		Name:        "browser_navigate",
		Description: "Navigate an existing tab owned by this session to a new URL.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tab_id": map[string]any{"type": "integer"},
				"url":    map[string]any{"type": "string"},
			},
			"required": []string{"tab_id", "url"},
		},
	},
	{
		Name:        "browser_snapshot",
		Description: "Capture a compact accessibility tree with interactive element refs (e1, e2, ...) and automatic secret/password redaction.",
		ReadOnly:    true,
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tab_id": map[string]any{"type": "integer"},
			},
			"required": []string{"tab_id"},
		},
	},
	{
		Name:        "browser_click",
		Description: "Click an interactive element by its snapshot ref (e.g. 'e3') or viewport coordinates (x, y).",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tab_id": map[string]any{"type": "integer"},
				"ref":    map[string]any{"type": "string", "description": "Element ref from browser_snapshot"},
				"x":      map[string]any{"type": "number"},
				"y":      map[string]any{"type": "number"},
			},
			"required": []string{"tab_id"},
		},
	},
	{
		Name:        "browser_type",
		Description: "Focus an element ref (optional) and type text into the page.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tab_id": map[string]any{"type": "integer"},
				"ref":    map[string]any{"type": "string"},
				"text":   map[string]any{"type": "string"},
				"submit": map[string]any{"type": "boolean", "description": "Press Enter after typing"},
			},
			"required": []string{"tab_id", "text"},
		},
	},
	{
		Name:        "browser_screenshot",
		Description: "Capture a base64 PNG screenshot of a managed browser tab via CDP Page.captureScreenshot.",
		ReadOnly:    true,
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tab_id": map[string]any{"type": "integer"},
			},
			"required": []string{"tab_id"},
		},
	},
	{
		Name:        "browser_diagnostics",
		Description: "Read recent console warnings, uncaught JS exceptions, and failed network requests captured for a tab.",
		ReadOnly:    true,
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tab_id": map[string]any{"type": "integer"},
			},
			"required": []string{"tab_id"},
		},
	},
	{
		Name:        "browser_close",
		Description: "Close a managed browser tab owned by this session.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tab_id": map[string]any{"type": "integer"},
			},
			"required": []string{"tab_id"},
		},
	},
}

func (f *Facade) ListTools(names []string) []ToolDef {
	if len(names) == 0 {
		return append([]ToolDef(nil), toolCatalog...)
	}
	want := make(map[string]bool, len(names))
	for _, n := range names {
		want[strings.TrimSpace(n)] = true
	}
	var out []ToolDef
	for _, d := range toolCatalog {
		if want[d.Name] {
			out = append(out, d)
		}
	}
	return out
}

func (f *Facade) CallTool(ctx context.Context, cc CallContext, name string, args map[string]any) CallResult {
	if f == nil || f.mgr == nil {
		return errResult("UNAVAILABLE", "browser manager is unavailable")
	}
	switch strings.TrimSpace(name) {
	case "browser_status":
		return okResult(map[string]any{
			"engine": f.mgr.ConnectInfo(),
			"tabs":   f.mgr.ListTabs(cc.ThreadID),
		})

	case "browser_open":
		rawURL, _ := args["url"].(string)
		priv, _ := args["private"].(bool)
		rec, err := f.mgr.OpenTab(ctx, browser.OpenTabOptions{
			ThreadID:    cc.ThreadID,
			URL:         rawURL,
			Focused:     true,
			Private:     priv,
			AgentDriven: true,
		})
		if err != nil {
			return errResult("OPEN_FAILED", err.Error())
		}
		return okResult(map[string]any{"tab_id": rec.Snapshot.TabID, "tab": rec})

	case "browser_navigate":
		tabID, ok := parseTabID(args["tab_id"])
		if !ok {
			return errResult("INVALID_ARGS", "tab_id is required")
		}
		if err := f.ensureOwned(cc.ThreadID, tabID); err != nil {
			return errResult("FORBIDDEN", err.Error())
		}
		rawURL, _ := args["url"].(string)
		if err := f.mgr.Navigate(ctx, tabID, rawURL, true); err != nil {
			return errResult("NAVIGATE_FAILED", err.Error())
		}
		rec, _ := f.mgr.GetTab(tabID)
		return okResult(map[string]any{"tab_id": tabID, "tab": rec})

	case "browser_snapshot":
		tabID, ok := parseTabID(args["tab_id"])
		if !ok {
			return errResult("INVALID_ARGS", "tab_id is required")
		}
		if err := f.ensureOwned(cc.ThreadID, tabID); err != nil {
			return errResult("FORBIDDEN", err.Error())
		}
		raw, err := f.mgr.CallCDP(ctx, tabID, "Accessibility.getFullAXTree", map[string]any{})
		if err != nil {
			return errResult("CDP_ERROR", err.Error())
		}
		snap, err := BuildAXSnapshot(raw, 400)
		if err != nil {
			return errResult("SNAPSHOT_ERROR", err.Error())
		}
		f.mu.Lock()
		f.refs[tabID] = snap.Refs
		f.mu.Unlock()
		rec, _ := f.mgr.GetTab(tabID)
		return okResult(map[string]any{
			"tab_id":   tabID,
			"url":      tabURL(rec),
			"title":    tabTitle(rec),
			"snapshot": snap.Text,
			"ref_count": len(snap.Refs),
		})

	case "browser_click":
		tabID, ok := parseTabID(args["tab_id"])
		if !ok {
			return errResult("INVALID_ARGS", "tab_id is required")
		}
		if err := f.ensureOwned(cc.ThreadID, tabID); err != nil {
			return errResult("FORBIDDEN", err.Error())
		}
		x, y, hasXY := parseXY(args)
		if ref, _ := args["ref"].(string); strings.TrimSpace(ref) != "" {
			rx, ry, err := f.resolveRefCenter(ctx, tabID, strings.TrimSpace(ref))
			if err != nil {
				return errResult("REF_ERROR", err.Error())
			}
			x, y, hasXY = rx, ry, true
		}
		if !hasXY {
			return errResult("INVALID_ARGS", "either ref or (x, y) is required")
		}
		for _, kind := range []string{"mouseMoved", "mousePressed", "mouseReleased"} {
			params := map[string]any{"type": kind, "x": x, "y": y}
			if kind != "mouseMoved" {
				params["button"] = "left"
				params["clickCount"] = 1
			}
			if _, err := f.mgr.CallCDP(ctx, tabID, "Input.dispatchMouseEvent", params); err != nil {
				return errResult("CLICK_FAILED", err.Error())
			}
		}
		return okResult(map[string]any{"clicked": true, "x": x, "y": y})

	case "browser_type":
		tabID, ok := parseTabID(args["tab_id"])
		if !ok {
			return errResult("INVALID_ARGS", "tab_id is required")
		}
		if err := f.ensureOwned(cc.ThreadID, tabID); err != nil {
			return errResult("FORBIDDEN", err.Error())
		}
		text, _ := args["text"].(string)
		if ref, _ := args["ref"].(string); strings.TrimSpace(ref) != "" {
			if nodeID, err := f.lookupBackendNode(tabID, strings.TrimSpace(ref)); err == nil {
				_, _ = f.mgr.CallCDP(ctx, tabID, "DOM.focus", map[string]any{"backendNodeId": nodeID})
			}
		}
		if _, err := f.mgr.CallCDP(ctx, tabID, "Input.insertText", map[string]any{"text": text}); err != nil {
			return errResult("TYPE_FAILED", err.Error())
		}
		if submit, _ := args["submit"].(bool); submit {
			for _, kind := range []string{"keyDown", "keyUp"} {
				_, _ = f.mgr.CallCDP(ctx, tabID, "Input.dispatchKeyEvent", map[string]any{
					"type": kind, "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13,
				})
			}
		}
		return okResult(map[string]any{"typed": len(text)})

	case "browser_screenshot":
		tabID, ok := parseTabID(args["tab_id"])
		if !ok {
			return errResult("INVALID_ARGS", "tab_id is required")
		}
		if err := f.ensureOwned(cc.ThreadID, tabID); err != nil {
			return errResult("FORBIDDEN", err.Error())
		}
		raw, err := f.mgr.CallCDP(ctx, tabID, "Page.captureScreenshot", map[string]any{"format": "png"})
		if err != nil {
			return errResult("SCREENSHOT_FAILED", err.Error())
		}
		var out map[string]any
		_ = json.Unmarshal(raw, &out)
		return okResult(map[string]any{"tab_id": tabID, "png_b64": out["data"]})

	case "browser_diagnostics":
		tabID, ok := parseTabID(args["tab_id"])
		if !ok {
			return errResult("INVALID_ARGS", "tab_id is required")
		}
		if err := f.ensureOwned(cc.ThreadID, tabID); err != nil {
			return errResult("FORBIDDEN", err.Error())
		}
		return okResult(map[string]any{"tab_id": tabID, "entries": f.mgr.Diagnostics(tabID)})

	case "browser_close":
		tabID, ok := parseTabID(args["tab_id"])
		if !ok {
			return errResult("INVALID_ARGS", "tab_id is required")
		}
		if err := f.ensureOwned(cc.ThreadID, tabID); err != nil {
			return errResult("FORBIDDEN", err.Error())
		}
		_ = f.mgr.CloseTab(tabID)
		f.mu.Lock()
		delete(f.refs, tabID)
		f.mu.Unlock()
		return okResult(map[string]any{"closed": tabID})

	default:
		return errResult("UNKNOWN_TOOL", fmt.Sprintf("unknown browser tool %q", name))
	}
}

func (f *Facade) ensureOwned(threadID string, tabID uint64) error {
	rec, ok := f.mgr.GetTab(tabID)
	if !ok {
		return fmt.Errorf("browser tab %d not found", tabID)
	}
	if threadID != "" && rec.ThreadID != "" && rec.ThreadID != threadID {
		return fmt.Errorf("browser tab %d belongs to another session", tabID)
	}
	if rec.Snapshot.URL != "" {
		if code := policy.CheckNavigation(rec.Snapshot.URL, true, true); code != policy.RefusalNone {
			return fmt.Errorf("tab URL refused by policy: %s", code)
		}
	}
	return nil
}

func (f *Facade) lookupBackendNode(tabID uint64, ref string) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	m := f.refs[tabID]
	if m == nil {
		return 0, fmt.Errorf("no snapshot refs cached for tab %d; call browser_snapshot first", tabID)
	}
	el, ok := m[ref]
	if !ok {
		return 0, fmt.Errorf("unknown element ref %q; run browser_snapshot again", ref)
	}
	return el.BackendDOMNodeID, nil
}

func (f *Facade) resolveRefCenter(ctx context.Context, tabID uint64, ref string) (float64, float64, error) {
	nodeID, err := f.lookupBackendNode(tabID, ref)
	if err != nil {
		return 0, 0, err
	}
	_, _ = f.mgr.CallCDP(ctx, tabID, "DOM.scrollIntoViewIfNeeded", map[string]any{"backendNodeId": nodeID})
	raw, err := f.mgr.CallCDP(ctx, tabID, "DOM.getBoxModel", map[string]any{"backendNodeId": nodeID})
	if err != nil {
		return 0, 0, err
	}
	var box struct {
		Model struct {
			Content []float64 `json:"content"`
		} `json:"model"`
	}
	if err := json.Unmarshal(raw, &box); err != nil || len(box.Model.Content) < 8 {
		return 0, 0, fmt.Errorf("element %q has no visible bounding box", ref)
	}
	c := box.Model.Content
	cx := (c[0] + c[2] + c[4] + c[6]) / 4
	cy := (c[1] + c[3] + c[5] + c[7]) / 4
	return cx, cy, nil
}

func parseTabID(v any) (uint64, bool) {
	switch x := v.(type) {
	case float64:
		return uint64(x), x > 0
	case int:
		return uint64(x), x > 0
	case int64:
		return uint64(x), x > 0
	case uint64:
		return x, x > 0
	case string:
		n, err := strconv.ParseUint(strings.TrimSpace(x), 10, 64)
		return n, err == nil && n > 0
	default:
		return 0, false
	}
}

func parseXY(args map[string]any) (float64, float64, bool) {
	x, okX := args["x"].(float64)
	y, okY := args["y"].(float64)
	return x, y, okX && okY
}

func tabURL(r *browser.TabRecord) string {
	if r == nil {
		return ""
	}
	return r.Snapshot.URL
}

func tabTitle(r *browser.TabRecord) string {
	if r == nil {
		return ""
	}
	return r.Snapshot.Title
}

func okResult(payload map[string]any) CallResult {
	payload["ok"] = true
	return CallResult{Payload: payload}
}

func errResult(code, msg string) CallResult {
	return CallResult{
		IsError: true,
		Payload: map[string]any{"ok": false, "errorCode": code, "message": msg},
	}
}
