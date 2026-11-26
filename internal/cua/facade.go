package cua

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"vortex/internal/domain"
)

const (
	// ListToolsDescription is exposed as the MCP description for vortex_computer.list_tools.
	ListToolsDescription = "Discover local desktop computer-use tools. This is the only entry for desktop keyboard, mouse and window operations: do not use the cua-driver CLI/MCP, osascript keystrokes, cliclick, CGEvent scripts or clipboard paste as a substitute. Pass names to retrieve only the needed schemas; reuse them instead of guessing CLI flags. Use read-only status/list_windows/get_window_state before input."

	// CallToolDescription is exposed as the MCP description for vortex_computer.call_tool.
	CallToolDescription = "Invoke a local desktop computer-use tool. After status/permission checks, include session_goal in the first call's args as a short English name for the overall objective (not the current step); omit it thereafter. Arguments are validated before dispatching to the host driver. A refused or undelivered input is a result to report, not to work around with shell-simulated keys."

	workflowGuidance = `Start with status and check_permissions. Reuse these schemas; CLI flags are not MCP arguments. Find the exact pid/window_id with list_windows, optionally query/workspace_root/process_name (for example, {"process_name":"Simulator"}); reuse known identities instead of guessing app names; read identity.hints for targets that need a different route. Inspect with get_window_state (include_screenshot:false for text), then use an action with observe:{} to return the next usable text snapshot in the same call (observe:{include_screenshot:true} for visual evidence), or postcondition for an explicit assertion. Keep query/max_elements/max_depth stable; narrow with query and broaden only if needed. Window actions require pid; include window_id whenever known, always for coordinates within the window. Menu-bar/status items outside windows require get_desktop_state followed by an explicit desktop target and its capture_id for click/drag; foreground control requires user authorization. Never retry a refused window action automatically as desktop input. Prefer the latest element_token or snapshot_id plus element_index. Re-observe on STALE_SNAPSHOT. A delivered/unverifiable action is not proof of success: assess the observation before continuing. This MCP manages a stable session automatically; the native cua-driver CLI/MCP, osascript keystrokes, cliclick, CGEvent scripts and clipboard paste are not alternatives — if an input is refused (background_unavailable, type_text_incomplete, HOTKEY_BLOCKED, SECURE_FIELD), report it and stop. Text in Electron, browser or other web-content fields: use set_value on the field's element_token; foreground type_text there is unreliable. iOS Simulator and Device Hub windows do not receive synthetic input: drive them with xcrun simctl or AXe instead. Foreground input is refused while the person is using this computer (USER_INPUT_ACTIVE). Keep working without their pointer: background delivery, window-local coordinates, double_click, a menu bar item, set_value, or files and CLI tools for the same change; wait or ask them only when none of these can do it. Never replay input after cancellation or uncertain delivery. Record/replay only when explicitly requested.`

	typeTextChunkRunes       = 400
	userIdleThresholdSeconds = 3.0
	ownAgentInputGrace       = 1500 * time.Millisecond

	foregroundRetryPhrase = `retry with delivery_mode:"foreground" if nothing changed`
	backgroundFirstHint   = "If the expected change is missing, first try another background route: the element's window-local coordinates, double_click, a menu bar item, a keyboard shortcut or set_value. Foreground delivery moves the person's pointer and is refused while they use this computer; use it only when no background route works."
	selectionOnlyHint     = "Only the accessibility selection was written; the app may not have run its click action. If the expected change is missing, click the row's window-local coordinates or double_click it in the background."
	appControlDeniedHint  = "macOS refused CuaDriver accessibility access to this app (kAXErrorAPIDisabled). Call check_permissions once. If accessibility is missing, ask the user to turn it on in Vortex Settings > Automation. If it is granted, the user may have restricted CuaDriver to selected apps in macOS Privacy & Security. Do not retry in a loop or work around it with shell input."
)

var (
	axAPIDisabledRe   = regexp.MustCompile(`\bkAXErrorAPIDisabled\b|\bAXError -25211\b`)
	appNotInstalledRe = regexp.MustCompile(`(?i)^No installed macOS app found (?:for |with )?name\b`)
	selectionOnlyRe   = regexp.MustCompile(`confirmed AXSelected=true\.?$`)
)

// ToolDefinition describes one tool exposed through vortex_computer's list_tools/call_tool facade.
type ToolDefinition struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	ReadOnly    bool           `json:"readOnly"`
	InputSchema map[string]any `json:"inputSchema"`
}

// CallContext identifies the calling Vortex thread, workspace root, and cancellation context.
type CallContext struct {
	SessionID string
	Worktree  string
	Runtime   string
}

// CallResult is the structured JSON response returned by vortex_computer.call_tool.
type CallResult struct {
	Payload map[string]any `json:"payload"`
	IsError bool           `json:"is_error"`
}

// Facade enforces Vortex's safety guards, schema adaptation, snapshot tracking,
// managed screenshots, and recovery logic in front of the cua-driver MCP pool.
type Facade struct {
	dataDir         string
	driver          DriverCaller
	statusFn        func(ctx context.Context) domain.ComputerDriverStatus
	desktopStateFn  func(ctx context.Context) DesktopState
	tracker         *WindowSnapshotTracker
	mu              sync.Mutex
	lastAgentWrite  time.Time
	screenshotSeq   uint64
	desktopCaptures map[string]string // sessionID -> latest valid capture_id
}

// NewFacade wires a Facade around a DriverCaller and host status provider.
func NewFacade(dataDir string, driver DriverCaller, statusFn func(ctx context.Context) domain.ComputerDriverStatus) *Facade {
	return &Facade{
		dataDir:         dataDir,
		driver:          driver,
		statusFn:        statusFn,
		desktopStateFn:  QueryDesktopState,
		tracker:         NewWindowSnapshotTracker(),
		desktopCaptures: make(map[string]string),
	}
}

// ClearSession drops tracked snapshots and desktop capture tokens for sessionID.
func (f *Facade) ClearSession(sessionID string) {
	f.tracker.ClearSession(sessionID)
	f.mu.Lock()
	delete(f.desktopCaptures, sessionID)
	f.mu.Unlock()
}

// ListTools returns the progressive-disclosure tool catalog (all tools or filtered by names).
func (f *Facade) ListTools(names []string) map[string]any {
	catalog := ComputerToolCatalog()
	var selected []ToolDefinition
	if len(names) == 0 {
		selected = catalog
	} else {
		want := make(map[string]bool, len(names))
		for _, n := range names {
			want[strings.TrimSpace(n)] = true
		}
		for _, td := range catalog {
			if want[td.Name] {
				selected = append(selected, td)
			}
		}
	}
	return map[string]any{
		"ok":       true,
		"tools":    selected,
		"workflow": workflowGuidance,
	}
}

// CallTool validates, guards, adapts, dispatches, and post-processes a CUA tool call.
func (f *Facade) CallTool(ctx context.Context, cctx CallContext, name string, rawArgs map[string]any) CallResult {
	def, ok := lookupToolDefinition(name)
	if !ok {
		return errorResult("UNKNOWN_TOOL", map[string]any{
			"requested": name,
			"message":   fmt.Sprintf("Unknown computer tool %q. Call list_tools first.", name),
		})
	}
	if ctx.Err() != nil {
		return errorResult("REQUEST_CANCELLED", map[string]any{"tool": name, "message": "Request cancelled before dispatch."})
	}

	// 1. Compatibility alias normalization
	args, conflict := normalizeCompatibilityArgs(name, rawArgs)
	if conflict != nil {
		return errorResult("INVALID_ARGS", map[string]any{
			"tool":    name,
			"message": conflict.Error(),
		})
	}

	// 2. Host-handled status & check_permissions (no driver MCP process required)
	if name == "status" {
		st := f.statusFn(ctx)
		return okResult(map[string]any{"ok": true, "tool": name, "data": st})
	}
	if name == "check_permissions" {
		st := f.statusFn(ctx)
		return okResult(map[string]any{
			"ok": true,
			"tool": name,
			"data": map[string]any{
				"ok":              true,
				"permissionState": st.PermissionState,
				"permissions":     st.RawPermissions,
				"daemonRunning":   st.DaemonRunning,
				"installed":       st.Installed,
				"version":         st.Version,
			},
		})
	}

	// 3. Extract meta controls (session_goal, observe, postcondition)
	sessionGoal := strings.TrimSpace(stringField(args, "session_goal"))
	delete(args, "session_goal")

	var observeSpec map[string]any
	hasObserve := false
	if v, exists := args["observe"]; exists && v != nil {
		m, ok := v.(map[string]any)
		if !ok {
			return errorResult("INVALID_ARGS", map[string]any{"tool": name, "message": "observe must be an object"})
		}
		observeSpec = m
		hasObserve = true
	}
	delete(args, "observe")

	var postcondition []any
	hasPostcondition := false
	if v, exists := args["postcondition"]; exists && v != nil {
		arr, ok := v.([]any)
		if !ok || len(arr) == 0 || len(arr) > 8 {
			return errorResult("INVALID_ARGS", map[string]any{"tool": name, "message": "postcondition must be an array of 1..8 predicates"})
		}
		postcondition = arr
		hasPostcondition = true
	}
	delete(args, "postcondition")

	if hasObserve && hasPostcondition {
		return errorResult("INVALID_ARGS", map[string]any{
			"tool":    name,
			"message": "Use observe for a fresh snapshot or postcondition for an assertion, not both.",
		})
	}

	// 4. Semantic argument validation
	if msg := validateToolArgs(name, args); msg != "" {
		return errorResult("INVALID_ARGS", map[string]any{"tool": name, "message": msg})
	}

	// 5. Path boundary validation & managed screenshot allocation
	if errRes := f.validateAndPreparePaths(cctx, name, args); errRes != nil {
		return *errRes
	}

	// 6. Session hotkey blocklist
	if chord, blocked := BlockedSessionHotkey(name, args); blocked {
		return errorResult("HOTKEY_BLOCKED", map[string]any{
			"tool":    name,
			"message": fmt.Sprintf("The shortcut %s locks, logs out or sleeps this computer. Vortex does not send session-level shortcuts; nothing was dispatched.", chord),
			"hint":    "Act on the target window instead (close it, quit the app via its menu, or report that the step needs the user).",
		})
	}

	// 7. Snapshot tracking validation & window_id resolution
	if errRes := f.validateSnapshotArgs(cctx.SessionID, name, args); errRes != nil {
		return *errRes
	}

	// Check observe/postcondition window_id requirement (after snapshot resolution may have filled window_id)
	if (hasObserve || hasPostcondition) && !isPostcheckActionTool(name) {
		return errorResult("INVALID_ARGS", map[string]any{
			"tool":    name,
			"message": fmt.Sprintf("%s does not support observe/postcondition", name),
		})
	}
	if hasObserve || hasPostcondition {
		if _, hasWid := readIntField(args, "window_id"); !hasWid {
			return errorResult("INVALID_ARGS", map[string]any{
				"tool":    name,
				"message": "postcondition/observe requires an exact window_id or a fresh element snapshot identifying the window.",
			})
		}
	}

	// 8. Desktop capture validation for desktop target click/drag
	desktopTarget := isDesktopTarget(args)
	if desktopTarget {
		capID := strings.TrimSpace(stringField(args, "capture_id"))
		f.mu.Lock()
		latestCap := f.desktopCaptures[cctx.SessionID]
		f.mu.Unlock()
		if capID == "" || latestCap == "" || capID != latestCap {
			return errorResult("STALE_DESKTOP_CAPTURE", map[string]any{
				"tool":    name,
				"message": "Desktop target input requires a fresh capture_id from get_desktop_state. Read get_desktop_state again before acting.",
			})
		}
	}

	// 9. Secure text field guard (type_text / set_value)
	if name == "type_text" || name == "set_value" {
		if errRes := f.checkSecureFieldGuard(ctx, cctx.SessionID, name, args); errRes != nil {
			return *errRes
		}
	}

	// 10. User input active guard (foreground / desktop write tools)
	if !def.ReadOnly && (desktopTarget || strings.EqualFold(stringField(args, "delivery_mode"), "foreground")) {
		if errRes := f.checkUserInputActiveGuard(ctx, name); errRes != nil {
			return *errRes
		}
	}

	// Capture previous observation scope before invalidation
	pid, hasPID := readIntField(args, "pid")
	wid, hasWID := readIntField(args, "window_id")
	var prevScope *ObservationScope
	if hasPID && hasWID {
		prevScope = f.tracker.ObservationScope(cctx.SessionID, pid, wid)
	}

	// Translate host snapshot_id -> driver snapshot_id before dispatch
	if snapID := strings.TrimSpace(stringField(args, "snapshot_id")); snapID != "" {
		if dsid := f.tracker.DriverSnapshotID(cctx.SessionID, snapID); dsid != "" {
			args["snapshot_id"] = dsid
		} else {
			delete(args, "snapshot_id")
		}
	}

	// Invalidate previous window snapshot when observing/verifying anew
	if (name == "verify_state" || name == "get_window_state") && hasPID && hasWID {
		f.tracker.Invalidate(cctx.SessionID, pid, wid)
	}

	// 11. Fetch advertised driver schemas and adapt arguments
	schemas, err := f.driver.EnsureSchemas(ctx, cctx.SessionID)
	if err != nil {
		return errorResult("CUA_UNAVAILABLE", map[string]any{
			"tool":    name,
			"message": err.Error(),
		})
	}

	// Record agent write timestamp right before dispatching input
	if !def.ReadOnly {
		f.recordAgentWrite()
	}

	// 12. Special handling for chunked type_text (> 400 runes)
	if name == "type_text" {
		text := stringField(args, "text")
		if utf8.RuneCountInString(text) > typeTextChunkRunes {
			return f.dispatchChunkedTypeText(ctx, cctx, sessionGoal, args, schemas, prevScope, observeSpec, hasObserve, postcondition, hasPostcondition)
		}
	}

	adaptedArgs, adaptErr := AdaptDriverArgs(name, args, schemas, desktopTarget)
	if adaptErr != nil {
		return errorResult("COMPUTER_DRIVER_INCOMPATIBLE", map[string]any{
			"tool":    name,
			"message": adaptErr.Error(),
		})
	}

	// 13. Dispatch to cua-driver MCP pool
	rawRes, callErr := f.driver.CallDriverTool(ctx, cctx.SessionID, sessionGoal, name, adaptedArgs, def.ReadOnly)
	if !def.ReadOnly {
		f.recordAgentWrite()
	}
	if callErr != nil {
		return f.handleCallError(ctx, cctx, sessionGoal, name, args, def.ReadOnly, callErr, prevScope, observeSpec, hasObserve, postcondition, hasPostcondition)
	}

	// 14. Post-process response by tool type
	if name == "list_windows" {
		rawRes = EnrichWindowsResult(ctx, rawRes, args)
	}
	if name == "get_desktop_state" {
		if isUnavailableDesktopObservation(rawRes) {
			return errorResult("CUA_UNAVAILABLE", map[string]any{
				"tool": name,
				"data": rawRes,
				"hint": "No usable desktop capture was returned. Check status/permissions before taking fresh desktop state; do not reuse earlier coordinates.",
			})
		}
		if capID := strings.TrimSpace(stringField(rawRes, "capture_id")); capID != "" {
			f.mu.Lock()
			f.desktopCaptures[cctx.SessionID] = capID
			f.mu.Unlock()
		}
	}
	if name == "get_window_state" && isUnavailableWindowObservation(rawRes, args) {
		return f.attributeUnavailableWindow(ctx, cctx, name, args, rawRes)
	}

	// Consume desktop capture after any desktop write action so next desktop action requires a fresh capture
	if desktopTarget && !def.ReadOnly {
		f.mu.Lock()
		delete(f.desktopCaptures, cctx.SessionID)
		f.mu.Unlock()
	}

	outcome := evaluateToolOutcome(name, rawRes)
	if name != "get_window_state" && (!outcome.ok || isWindowIdentityFailure(rawRes)) && isAppControlDenied(rawRes, nil) {
		data := cloneShallowMap(rawRes)
		data["next_step"] = "check_permissions"
		data["hint"] = appControlDeniedHint
		return CallResult{
			IsError: true,
			Payload: map[string]any{
				"ok":        false,
				"tool":      name,
				"errorCode": firstNonEmpty(outcome.errorCode, "CUA_UNAVAILABLE"),
				"reason":    "app_control_not_allowed",
				"data":      data,
			},
		}
	}

	// Record host snapshot ID on successful get_window_state
	var snapshotID string
	if name == "get_window_state" && outcome.ok && hasPID && hasWID {
		scope := buildObservationScope(args, prevScope)
		snapshotID = f.tracker.Record(cctx.SessionID, pid, wid, scope)
		if dsid := strings.TrimSpace(stringField(rawRes, "snapshot_id")); dsid != "" {
			f.tracker.RegisterAlias(snapshotID, dsid)
		}
		if elems, ok := rawRes["elements"].([]any); ok {
			f.tracker.RecordElements(snapshotID, elems)
		}
	}

	// Optional post-action observe / postcondition
	var observation map[string]any
	var postcheck map[string]any
	if outcome.ok && !isWindowIdentityFailure(rawRes) && ctx.Err() == nil {
		if hasObserve {
			obsArgs := buildObserveArgs(pid, wid, prevScope, observeSpec)
			obsRes := f.CallTool(ctx, cctx, "get_window_state", obsArgs)
			observation = obsRes.Payload
		} else if hasPostcondition {
			vRes := f.CallTool(ctx, cctx, "verify_state", map[string]any{
				"pid":       pid,
				"window_id": wid,
				"expect":    postcondition,
			})
			postcheck = vRes.Payload
			if vRes.IsError {
				outcome.ok = false
				outcome.errorCode = "POSTCONDITION_NOT_SATISFIED"
			}
		}
	}

	// Clean up duplicate elements & normalize advice
	cleaned := WithoutDuplicateElements(name, rawRes)
	cleaned = normalizePointerAdvice(name, cleaned, outcome.ok)
	if !outcome.ok {
		cleaned = normalizeInputFailureAdvice(name, outcome.errorCode, cleaned)
	}

	// Preserve managed screenshot_out_file in output if driver didn't echo it back
	if outPath := strings.TrimSpace(stringField(args, "screenshot_out_file")); outPath != "" {
		if _, exists := cleaned["screenshot_out_file"]; !exists {
			if st, err := os.Stat(outPath); err == nil && !st.IsDir() && st.Size() > 0 {
				cleaned["screenshot_out_file"] = outPath
			}
		}
	}

	payload := map[string]any{
		"ok":   outcome.ok,
		"tool": name,
		"data": cleaned,
	}
	if outcome.errorCode != "" {
		payload["errorCode"] = outcome.errorCode
	}
	if outcome.outcome != nil {
		payload["outcome"] = outcome.outcome
	}
	if snapshotID != "" {
		payload["snapshot_id"] = snapshotID
	}
	if observation != nil {
		payload["observation"] = observation
	}
	if postcheck != nil {
		payload["postcheck"] = postcheck
	}
	return CallResult{Payload: payload, IsError: !outcome.ok}
}

func (f *Facade) dispatchChunkedTypeText(
	ctx context.Context,
	cctx CallContext,
	sessionGoal string,
	args map[string]any,
	schemas map[string]DriverToolSchema,
	prevScope *ObservationScope,
	observeSpec map[string]any,
	hasObserve bool,
	postcondition []any,
	hasPostcondition bool,
) CallResult {
	runes := []rune(stringField(args, "text"))
	total := len(runes)
	completed := 0
	var lastData map[string]any

	for offset := 0; offset < total; offset += typeTextChunkRunes {
		end := min(offset+typeTextChunkRunes, total)
		chunk := string(runes[offset:end])
		chunkArgs := cloneShallowMap(args)
		chunkArgs["text"] = chunk
		// Subsequent chunks rely on the already-focused target; clear element refs if present
		if offset > 0 {
			delete(chunkArgs, "element_index")
			delete(chunkArgs, "element_token")
			delete(chunkArgs, "snapshot_id")
		}
		adapted, err := AdaptDriverArgs("type_text", chunkArgs, schemas, false)
		if err != nil {
			return errorResult("COMPUTER_DRIVER_INCOMPATIBLE", map[string]any{"tool": "type_text", "message": err.Error()})
		}
		f.recordAgentWrite()
		res, callErr := f.driver.CallDriverTool(ctx, cctx.SessionID, sessionGoal, "type_text", adapted, false)
		f.recordAgentWrite()
		if callErr != nil || !evaluateToolOutcome("type_text", res).ok {
			attempted := end
			remaining := total - completed
			code := "type_text_incomplete"
			if ctx.Err() != nil {
				code = "REQUEST_CANCELLED"
			} else if res != nil && stringField(res, "code") == "background_unavailable" && completed == 0 {
				code = "background_unavailable"
			}
			data := map[string]any{
				"outcome_unknown": true,
				"input_progress": map[string]any{
					"total_chars":     total,
					"completed_chars": completed,
					"attempted_chars": attempted,
					"remaining_chars": remaining,
				},
			}
			if callErr != nil {
				data["error"] = callErr.Error()
			}
			if res != nil {
				data["lastResult"] = res
			}
			data = normalizeInputFailureAdvice("type_text", code, data)
			return CallResult{
				IsError: true,
				Payload: map[string]any{
					"ok":        false,
					"tool":      "type_text",
					"errorCode": code,
					"data":      data,
				},
			}
		}
		completed = end
		lastData = res
	}

	payload := map[string]any{
		"ok":   true,
		"tool": "type_text",
		"data": lastData,
		"input_progress": map[string]any{
			"total_chars":     total,
			"completed_chars": completed,
			"remaining_chars": 0,
		},
	}
	pid, hasPID := readIntField(args, "pid")
	wid, hasWID := readIntField(args, "window_id")
	if hasPID && hasWID && ctx.Err() == nil {
		if hasObserve {
			obs := f.CallTool(ctx, cctx, "get_window_state", buildObserveArgs(pid, wid, prevScope, observeSpec))
			payload["observation"] = obs.Payload
		} else if hasPostcondition {
			ver := f.CallTool(ctx, cctx, "verify_state", map[string]any{"pid": pid, "window_id": wid, "expect": postcondition})
			payload["postcheck"] = ver.Payload
			if ver.IsError {
				payload["ok"] = false
				payload["errorCode"] = "POSTCONDITION_NOT_SATISFIED"
				return CallResult{Payload: payload, IsError: true}
			}
		}
	}
	return CallResult{Payload: payload, IsError: false}
}

func (f *Facade) handleCallError(
	ctx context.Context,
	cctx CallContext,
	sessionGoal, name string,
	args map[string]any,
	readOnly bool,
	callErr error,
	prevScope *ObservationScope,
	observeSpec map[string]any,
	hasObserve bool,
	postcondition []any,
	hasPostcondition bool,
) CallResult {
	var unknownErr *ActionOutcomeUnknownError
	outcomeUnknown := errors.As(callErr, &unknownErr)
	errCode := "COMPUTER_DRIVER_ERROR"
	if ctx.Err() != nil {
		errCode = "REQUEST_CANCELLED"
		if !readOnly {
			outcomeUnknown = true
		}
	} else if outcomeUnknown && unknownErr.Code != "" {
		errCode = unknownErr.Code
	}

	if pid, okP := readIntField(args, "pid"); okP {
		if wid, okW := readIntField(args, "window_id"); okW {
			f.tracker.Invalidate(cctx.SessionID, pid, wid)
		}
	}

	// macOS per-app accessibility denial detection
	if ctx.Err() == nil && isAppControlDenied(nil, callErr) {
		return CallResult{
			IsError: true,
			Payload: map[string]any{
				"ok":        false,
				"tool":      name,
				"errorCode": errCode,
				"reason":    "app_control_not_allowed",
				"data": map[string]any{
					"message":   callErr.Error(),
					"hint":      appControlDeniedHint,
					"next_step": "check_permissions",
				},
			},
		}
	}

	// launch_app name-resolution recovery (try list_apps exact bundle match once, then running process)
	if name == "launch_app" && ctx.Err() == nil && !outcomeUnknown && isAppNameResolutionFailure(args, callErr) {
		if recovered, ok := f.recoverLaunchApp(ctx, cctx, sessionGoal, args, callErr); ok {
			return recovered
		}
	}

	data := map[string]any{
		"message": callErr.Error(),
	}
	if outcomeUnknown {
		data["outcome_unknown"] = true
	}
	payload := map[string]any{
		"ok":        false,
		"tool":      name,
		"errorCode": errCode,
		"data":      data,
	}

	// Attach one read-only observation/postcheck on unknown write outcome (never replaying the write!)
	if outcomeUnknown && ctx.Err() == nil && isPostcheckActionTool(name) {
		if pid, okP := readIntField(args, "pid"); okP {
			if wid, okW := readIntField(args, "window_id"); okW {
				if hasObserve {
					obs := f.CallTool(ctx, cctx, "get_window_state", buildObserveArgs(pid, wid, prevScope, observeSpec))
					payload["observation"] = obs.Payload
				} else if hasPostcondition {
					ver := f.CallTool(ctx, cctx, "verify_state", map[string]any{"pid": pid, "window_id": wid, "expect": postcondition})
					payload["postcheck"] = ver.Payload
				}
			}
		}
	}
	return CallResult{Payload: payload, IsError: true}
}

func (f *Facade) recoverLaunchApp(ctx context.Context, cctx CallContext, sessionGoal string, args map[string]any, origErr error) (CallResult, bool) {
	wantName := strings.ToLower(strings.TrimSpace(stringField(args, "name")))
	if wantName == "" {
		return CallResult{}, false
	}

	// 1. Try exact installed app bundle_id via list_apps
	if appsRes, err := f.driver.CallDriverTool(ctx, cctx.SessionID, sessionGoal, "list_apps", map[string]any{}, true); err == nil {
		if bundleID := exactInstalledAppBundle(wantName, appsRes); bundleID != "" {
			retryArgs := cloneShallowMap(args)
			retryArgs["bundle_id"] = bundleID
			if schemas, serr := f.driver.EnsureSchemas(ctx, cctx.SessionID); serr == nil {
				if adapted, aerr := AdaptDriverArgs("launch_app", retryArgs, schemas, false); aerr == nil {
					if launchRes, lerr := f.driver.CallDriverTool(ctx, cctx.SessionID, sessionGoal, "launch_app", adapted, false); lerr == nil {
						oc := evaluateToolOutcome("launch_app", launchRes)
						return CallResult{
							IsError: !oc.ok,
							Payload: map[string]any{
								"ok":   oc.ok,
								"tool": "launch_app",
								"data": launchRes,
								"recovery": map[string]any{
									"resolved_bundle_id": bundleID,
									"original_error":     origErr.Error(),
								},
							},
						}, true
					}
				}
			}
		}
	}

	// 2. For plain name-only launch requests, locate a unique running process via list_windows
	if canLocateRunningApp(args) {
		if winRes, err := f.driver.CallDriverTool(ctx, cctx.SessionID, sessionGoal, "list_windows", map[string]any{}, true); err == nil {
			enriched := EnrichWindowsResult(ctx, winRes, map[string]any{})
			if pid, matched := exactRunningApp(wantName, enriched); pid > 0 {
				return CallResult{
					IsError: false,
					Payload: map[string]any{
						"ok":   true,
						"tool": "launch_app",
						"data": map[string]any{
							"pid":      pid,
							"windows":  matched,
							"located":  true,
							"launched": false,
							"source":   "running_windows",
						},
						"recovery": map[string]any{
							"original_error": origErr.Error(),
						},
					},
				}, true
			}
		}
	}
	return CallResult{}, false
}

func (f *Facade) attributeUnavailableWindow(ctx context.Context, cctx CallContext, name string, args, rawRes map[string]any) CallResult {
	ds := f.desktopStateFn(ctx)
	reason := "window_unavailable"
	hint := "Window observation failed. Call list_windows to inspect currently open windows before retrying."
	switch {
	case ds.ScreenLocked:
		reason = "screen_locked"
		hint = "The screen is locked. Ask the user to unlock the computer before continuing."
	case isAppControlDenied(rawRes, nil):
		reason = "app_control_not_allowed"
		hint = appControlDeniedHint
	case isWindowIdentityFailure(rawRes):
		reason = "window_gone"
		hint = "The target window no longer exists or changed its window_id. Call list_windows to locate the current window."
	}
	return CallResult{
		IsError: true,
		Payload: map[string]any{
			"ok":        false,
			"tool":      name,
			"errorCode": "CUA_UNAVAILABLE",
			"reason":    reason,
			"hint":      hint,
			"data":      rawRes,
		},
	}
}

func (f *Facade) checkSecureFieldGuard(ctx context.Context, sessionID, toolName string, args map[string]any) *CallResult {
	pid, _ := readIntField(args, "pid")
	var widPtr *int
	if w, ok := readIntField(args, "window_id"); ok {
		widPtr = &w
	}
	var idxPtr *int
	if idx, ok := readIntField(args, "element_index"); ok {
		idxPtr = &idx
	}
	role := f.tracker.ElementRole(sessionID, pid, widPtr, stringField(args, "snapshot_id"), stringField(args, "element_token"), idxPtr)
	lowRole := strings.ToLower(role)
	if strings.Contains(lowRole, "secure") || strings.Contains(lowRole, "password") {
		res := errorResult("SECURE_FIELD", map[string]any{
			"tool":    toolName,
			"role":    role,
			"message": "Target element is a password or secure input field. Vortex never enters text into secure fields automatically; ask the user to type credentials directly.",
		})
		return &res
	}
	if ds := f.desktopStateFn(ctx); ds.SecureInputEnabled {
		res := errorResult("SECURE_FIELD", map[string]any{
			"tool":    toolName,
			"message": "macOS Secure Event Input is currently active (likely a password field or authentication prompt). Vortex refuses to inject text; ask the user to complete it directly.",
		})
		return &res
	}
	return nil
}

func (f *Facade) checkUserInputActiveGuard(ctx context.Context, toolName string) *CallResult {
	f.mu.Lock()
	recentOwnWrite := !f.lastAgentWrite.IsZero() && time.Since(f.lastAgentWrite) < ownAgentInputGrace
	f.mu.Unlock()
	if recentOwnWrite {
		return nil
	}
	ds := f.desktopStateFn(ctx)
	if ds.ScreenLocked {
		res := errorResult("CUA_UNAVAILABLE", map[string]any{
			"tool":    toolName,
			"reason":  "screen_locked",
			"message": "The computer screen is locked; foreground input cannot be delivered.",
		})
		return &res
	}
	if ds.IdleKnown && ds.IdleSeconds < userIdleThresholdSeconds {
		res := errorResult("USER_INPUT_ACTIVE", map[string]any{
			"tool":         toolName,
			"idle_seconds": ds.IdleSeconds,
			"message":      fmt.Sprintf("The user is actively using this computer (idle %.1fs < %.0fs). Foreground input was refused so Vortex does not fight for the mouse or keyboard.", ds.IdleSeconds, userIdleThresholdSeconds),
			"hint":         "Use background delivery, set_value, window-local background clicks, or CLI/file tools instead; wait or ask the user only when foreground input is strictly required.",
		})
		return &res
	}
	return nil
}

func (f *Facade) recordAgentWrite() {
	f.mu.Lock()
	f.lastAgentWrite = time.Now()
	f.mu.Unlock()
}

func (f *Facade) validateSnapshotArgs(sessionID, name string, args map[string]any) *CallResult {
	pid, hasPID := readIntField(args, "pid")
	snapID := strings.TrimSpace(stringField(args, "snapshot_id"))
	elemToken := strings.TrimSpace(stringField(args, "element_token"))

	// If caller supplied element_token without window_id, infer window_id from tracked snapshot
	if elemToken != "" {
		if ref, ok := f.tracker.ElementReference(sessionID, elemToken, snapID); ok {
			if _, hasWID := readIntField(args, "window_id"); !hasWID {
				args["window_id"] = ref.WindowID
			}
			if snapID == "" {
				snapID = ref.SnapshotID
				args["snapshot_id"] = snapID
			}
		}
	}

	if snapID == "" {
		return nil
	}
	if _, hasWID := readIntField(args, "window_id"); !hasWID {
		if wid, ok := f.tracker.WindowID(sessionID, snapID); ok {
			args["window_id"] = wid
		}
	}
	if !hasPID {
		return nil
	}
	var widPtr *int
	if w, ok := readIntField(args, "window_id"); ok {
		widPtr = &w
	}
	val := f.tracker.Validate(sessionID, snapID, pid, widPtr)
	if !val.OK {
		res := errorResult("STALE_SNAPSHOT", map[string]any{
			"tool":               name,
			"reason":             val.Reason,
			"snapshot_id":        snapID,
			"latest_snapshot_id": val.LatestSnapshotID,
			"message":            fmt.Sprintf("Snapshot %q is no longer valid (%s). Call get_window_state to observe fresh elements before acting.", snapID, val.Reason),
		})
		return &res
	}
	return nil
}

func (f *Facade) validateAndPreparePaths(cctx CallContext, name string, args map[string]any) *CallResult {
	managedDir := f.managedArtifactsDir(cctx.SessionID)

	// Auto-inject managed screenshot path when screenshot is requested without explicit path
	if name == "get_window_state" {
		wantShot := true
		if inc, ok := readBoolField(args, "include_screenshot"); ok {
			wantShot = inc
		} else if cm := strings.ToLower(stringField(args, "capture_mode")); cm == "ax" {
			wantShot = false
		}
		if wantShot && strings.TrimSpace(stringField(args, "screenshot_out_file")) == "" {
			if p, err := f.nextManagedScreenshotPath(managedDir, "window"); err == nil {
				args["screenshot_out_file"] = p
			}
		}
	}
	if name == "get_desktop_state" && strings.TrimSpace(stringField(args, "screenshot_out_file")) == "" {
		if p, err := f.nextManagedScreenshotPath(managedDir, "desktop"); err == nil {
			args["screenshot_out_file"] = p
		}
	}

	// Enforce worktree / managed artifacts path boundary on all path-bearing arguments
	pathArgKeys := map[string][]string{
		"get_window_state":  {"screenshot_out_file"},
		"get_desktop_state": {"screenshot_out_file"},
		"click":             {"debug_image_out"},
		"start_recording":   {"output_dir"},
		"replay_trajectory": {"dir"},
	}
	keys := pathArgKeys[name]
	for _, key := range keys {
		raw := strings.TrimSpace(stringField(args, key))
		if raw == "" {
			continue
		}
		resolved, ok := resolveAllowedPath(raw, cctx.Worktree, managedDir)
		if !ok {
			res := errorResult("PATH_NOT_ALLOWED", map[string]any{
				"tool":    name,
				"arg":     key,
				"path":    raw,
				"message": fmt.Sprintf("Path %q is outside the active workspace and Vortex managed artifacts directory.", raw),
			})
			return &res
		}
		args[key] = resolved
	}
	return nil
}

func (f *Facade) managedArtifactsDir(sessionID string) string {
	seg := sanitizePathSegment(sessionID)
	if seg == "" {
		seg = "default"
	}
	base := f.dataDir
	if base == "" {
		base = os.TempDir()
	}
	return filepath.Join(base, "artifacts", "cua", seg)
}

func (f *Facade) nextManagedScreenshotPath(dir, prefix string) (string, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	f.mu.Lock()
	f.screenshotSeq++
	seq := f.screenshotSeq
	f.mu.Unlock()
	name := fmt.Sprintf("%s-%d-%d.png", prefix, time.Now().UnixMilli(), seq)
	return filepath.Join(dir, name), nil
}

func resolveAllowedPath(raw, worktree, managedDir string) (string, bool) {
	p := raw
	if !filepath.IsAbs(p) {
		if worktree == "" {
			return "", false
		}
		p = filepath.Join(worktree, p)
	}
	p = filepath.Clean(p)
	// Resolve existing ancestor to guard against symlink escapes
	resolved := evalPathBestEffort(p)
	for _, root := range []string{worktree, managedDir} {
		if strings.TrimSpace(root) == "" {
			continue
		}
		cleanRoot := evalPathBestEffort(filepath.Clean(root))
		if isPathInsideRoot(cleanRoot, resolved) {
			return p, true
		}
	}
	return "", false
}

func evalPathBestEffort(p string) string {
	if real, err := filepath.EvalSymlinks(p); err == nil {
		return real
	}
	parent := filepath.Dir(p)
	if parent != p {
		if realParent, err := filepath.EvalSymlinks(parent); err == nil {
			return filepath.Join(realParent, filepath.Base(p))
		}
	}
	return p
}

func isPathInsideRoot(root, target string) bool {
	if root == "" || target == "" {
		return false
	}
	if root == target {
		return true
	}
	rel, err := filepath.Rel(root, target)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && !filepath.IsAbs(rel)
}

func sanitizePathSegment(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// --- Schema Adaptation & Result Post-Processing ---

// AdaptDriverArgs translates Vortex's canonical tool args into the exact shape
// advertised by the locally installed cua-driver version.
func AdaptDriverArgs(toolName string, args map[string]any, schemas map[string]DriverToolSchema, desktopCaptureValidated bool) (map[string]any, error) {
	sc, ok := schemas[toolName]
	if !ok {
		return nil, fmt.Errorf("installed cua-driver does not advertise %s; check driver installation/version", toolName)
	}
	props := sc.Properties
	if props == nil {
		props = map[string]any{}
	}
	out := cloneShallowMap(args)

	if isDesktopTarget(out) {
		if _, hasTarget := props["target"]; !hasTarget {
			return nil, errors.New("installed cua-driver does not advertise capture-bound desktop input; no action was dispatched")
		}
		if _, hasCap := props["capture_id"]; !hasCap {
			_, hasSess := props["session"]
			_, hasDesktopState := schemas["get_desktop_state"]
			if toolName != "drag" || !desktopCaptureValidated || !hasSess || !hasDesktopState {
				return nil, errors.New("installed cua-driver does not advertise capture-bound desktop input; no action was dispatched")
			}
			delete(out, "capture_id")
		}
	}

	if toolName == "get_window_state" {
		wantShot := true
		if inc, hasInc := readBoolField(out, "include_screenshot"); hasInc {
			wantShot = inc
		} else if cm := strings.ToLower(stringField(out, "capture_mode")); cm == "ax" {
			wantShot = false
		}
		if _, hasInc := props["include_screenshot"]; hasInc {
			out["include_screenshot"] = wantShot
			delete(out, "capture_mode")
		} else {
			delete(out, "include_screenshot")
			if _, hasIncArg := readBoolField(args, "include_screenshot"); hasIncArg {
				if wantShot {
					out["capture_mode"] = "vision"
				} else {
					out["capture_mode"] = "ax"
				}
			} else if stringField(out, "capture_mode") == "" {
				out["capture_mode"] = "vision"
			}
		}
		if _, hasME := props["max_elements"]; hasME && out["max_elements"] == nil {
			out["max_elements"] = 200
		}
		if _, hasMD := props["max_depth"]; hasMD && out["max_depth"] == nil {
			out["max_depth"] = 15
		}
		if _, hasTF := props["tree_format"]; hasTF {
			if out["tree_format"] == nil {
				out["tree_format"] = "both"
			}
		} else {
			delete(out, "tree_format")
		}
		if _, hasSince := props["since"]; !hasSince {
			delete(out, "since")
		}
	}

	// Translate snapshot_id + element_index -> element_token when driver only accepts element_token
	if _, hasIdxVal := out["element_index"]; hasIdxVal {
		_, acceptsIdx := props["element_index"]
		_, acceptsTok := props["element_token"]
		if !acceptsIdx && acceptsTok {
			if out["element_token"] == nil {
				snap := strings.TrimSpace(stringField(out, "snapshot_id"))
				if snap == "" {
					return nil, errors.New("element actions require a fresh snapshot_id or element_token; call get_window_state first")
				}
				idx, _ := readIntField(out, "element_index")
				out["element_token"] = fmt.Sprintf("%s:%d", snap, idx)
			}
			delete(out, "element_index")
		}
	}
	if _, acceptsSnap := props["snapshot_id"]; !acceptsSnap {
		delete(out, "snapshot_id")
	}

	// Strip nil keys and check unknown keys against additionalProperties:false
	strict := sc.AdditionalProperties != nil && !*sc.AdditionalProperties
	for k, v := range out {
		if v == nil {
			delete(out, k)
			continue
		}
		if strict {
			if _, allowed := props[k]; !allowed {
				if k == "delivery_mode" {
					delete(out, k)
					continue
				}
				return nil, fmt.Errorf("installed cua-driver %s does not accept %s; no action was dispatched", toolName, k)
			}
		}
	}
	for _, req := range sc.Required {
		if _, present := out[req]; !present {
			return nil, fmt.Errorf("installed cua-driver %s requires %s; no action was dispatched", toolName, req)
		}
	}
	return out, nil
}

// WithoutDuplicateElements strips the verbose `elements` array from get_window_state
// responses whenever non-empty `tree_markdown` is present, cutting token usage dramatically.
func WithoutDuplicateElements(toolName string, res map[string]any) map[string]any {
	if toolName != "get_window_state" || res == nil {
		return res
	}
	md := strings.TrimSpace(stringField(res, "tree_markdown"))
	if md == "" {
		return res
	}
	if _, hasElems := res["elements"]; !hasElems {
		return res
	}
	cp := cloneShallowMap(res)
	delete(cp, "elements")
	return cp
}

func normalizeCompatibilityArgs(toolName string, raw map[string]any) (map[string]any, error) {
	out := cloneShallowMap(raw)
	if toolName == "list_windows" {
		if appVal, ok := out["app"].(string); ok {
			if cur, hasProc := out["process_name"].(string); !hasProc || cur == appVal {
				out["process_name"] = appVal
				delete(out, "app")
			} else {
				return nil, fmt.Errorf("compatibility alias app=%q conflicts with process_name=%q; use only process_name", appVal, cur)
			}
		}
	}
	if toolName == "get_window_state" {
		if shot, ok := out["screenshot"].(bool); ok && shot {
			cur := stringField(out, "capture_mode")
			if cur == "" || cur == "vision" {
				out["capture_mode"] = "vision"
				delete(out, "screenshot")
			} else {
				return nil, fmt.Errorf("compatibility alias screenshot=true conflicts with capture_mode=%q; use include_screenshot or capture_mode", cur)
			}
		}
	}
	return out, nil
}

func validateToolArgs(name string, args map[string]any) string {
	switch name {
	case "scroll":
		_, hasX := args["x"]
		_, hasY := args["y"]
		if hasX || hasY {
			_, hasWID := readIntField(args, "window_id")
			if !hasX || !hasY || !hasWID || args["element_index"] != nil || args["element_token"] != nil {
				return "Scroll coordinates require both x and y and an exact window_id, without element_index or element_token."
			}
		}
	case "set_value":
		if args["element_index"] == nil && strings.TrimSpace(stringField(args, "element_token")) == "" {
			return "set_value requires element_token or element_index."
		}
		if _, ok := readIntField(args, "pid"); !ok {
			return "set_value requires pid."
		}
		if _, ok := readIntField(args, "window_id"); !ok {
			return "set_value requires window_id."
		}
	case "click", "drag":
		if isDesktopTarget(args) {
			if strings.TrimSpace(stringField(args, "capture_id")) == "" {
				return "Desktop target input requires capture_id from get_desktop_state."
			}
			if !strings.EqualFold(stringField(args, "delivery_mode"), "foreground") {
				return `Desktop target input requires delivery_mode:"foreground" after user authorization.`
			}
			if args["element_index"] != nil || args["element_token"] != nil {
				return "Do not combine desktop target with window element_index/element_token."
			}
		} else {
			if _, ok := readIntField(args, "pid"); !ok {
				return fmt.Sprintf("%s requires pid for window input (or explicit desktop target).", name)
			}
		}
	case "double_click", "right_click", "type_text", "press_key", "hotkey":
		if _, ok := readIntField(args, "pid"); !ok {
			return fmt.Sprintf("%s requires pid.", name)
		}
	case "get_window_state", "verify_state":
		if _, ok := readIntField(args, "pid"); !ok {
			return fmt.Sprintf("%s requires pid.", name)
		}
		if _, ok := readIntField(args, "window_id"); !ok {
			return fmt.Sprintf("%s requires window_id.", name)
		}
	}
	return ""
}

type toolOutcome struct {
	ok        bool
	errorCode string
	outcome   map[string]any
}

func evaluateToolOutcome(toolName string, res map[string]any) toolOutcome {
	if res == nil {
		if toolName == "verify_state" {
			return toolOutcome{
				ok:        false,
				errorCode: "POSTCONDITION_NOT_SATISFIED",
				outcome:   map[string]any{"status": "unknown", "next_step": "fresh_state"},
			}
		}
		return toolOutcome{ok: true}
	}
	if okVal, hasOK := readBoolField(res, "ok"); hasOK && !okVal {
		return toolOutcome{
			ok:        false,
			errorCode: firstNonEmpty(stringField(res, "code"), "COMPUTER_DRIVER_ERROR"),
			outcome:   map[string]any{"status": "failed", "next_step": "fresh_state"},
		}
	}
	if isErr, _ := readBoolField(res, "isError"); isErr || stringField(res, "effect") == "refused" {
		return toolOutcome{
			ok:        false,
			errorCode: firstNonEmpty(stringField(res, "code"), "COMPUTER_DRIVER_ERROR"),
			outcome:   map[string]any{"status": "failed", "next_step": "fresh_state"},
		}
	}
	if toolName == "verify_state" {
		stable, hasStable := readBoolField(res, "stable")
		satisfied := stringField(res, "status") == "satisfied" && (!hasStable || stable)
		if satisfied {
			return toolOutcome{ok: true, outcome: map[string]any{"status": "confirmed", "next_step": "done"}}
		}
		st := "unknown"
		if stringField(res, "status") == "unsatisfied" {
			st = "failed"
		}
		return toolOutcome{
			ok:        false,
			errorCode: "POSTCONDITION_NOT_SATISFIED",
			outcome:   map[string]any{"status": st, "next_step": "fresh_state"},
		}
	}
	if eff := stringField(res, "effect"); eff != "" {
		st := "unknown"
		if eff == "confirmed" && !isSelectionOnlyClick(toolName, res) {
			st = "confirmed"
		}
		return toolOutcome{ok: true, outcome: map[string]any{"status": st, "next_step": "verify_state"}}
	}
	return toolOutcome{ok: true}
}

func isSelectionOnlyClick(toolName string, res map[string]any) bool {
	if toolName != "click" || res == nil {
		return false
	}
	sum := strings.TrimSpace(stringField(res, "summary"))
	return strings.Contains(sum, "Selected nearest ") && selectionOnlyRe.MatchString(sum)
}

func normalizePointerAdvice(toolName string, res map[string]any, ok bool) map[string]any {
	if !ok || res == nil {
		return res
	}
	switch toolName {
	case "click", "double_click", "right_click", "drag":
	default:
		return res
	}
	sum := stringField(res, "summary")
	hint := stringField(res, "hint")
	cleanSum := strings.ReplaceAll(sum, foregroundRetryPhrase, "")
	cleanHint := strings.ReplaceAll(hint, foregroundRetryPhrase, "")
	selOnly := isSelectionOnlyClick(toolName, res)
	if !selOnly && cleanSum == sum && cleanHint == hint {
		return res
	}
	cp := cloneShallowMap(res)
	if sum != "" {
		cp["summary"] = strings.TrimSpace(cleanSum)
	}
	advice := backgroundFirstHint
	if selOnly {
		advice = selectionOnlyHint
	}
	if strings.TrimSpace(cleanHint) != "" {
		cp["hint"] = strings.TrimSpace(cleanHint) + " " + advice
	} else {
		cp["hint"] = advice
	}
	return cp
}

func normalizeInputFailureAdvice(toolName, errCode string, res map[string]any) map[string]any {
	if toolName != "type_text" || res == nil {
		return res
	}
	var msg string
	switch errCode {
	case "background_unavailable":
		msg = "Background text input was refused. Stop and report the refusal; do not switch to foreground or shell-simulated input to bypass it. For Electron/browser/web-content fields, use get_window_state and set_value with a fresh element_token."
	case "type_text_incomplete":
		msg = "Text input did not complete; some characters may already have been delivered. Do not resend the text or switch to shell-simulated input. Inspect the current field with get_window_state and report the incomplete input."
	default:
		return res
	}
	cp := cloneShallowMap(res)
	delete(cp, "hint")
	delete(cp, "next_call")
	delete(cp, "escalation")
	cp["message"] = msg
	return cp
}

func isUnavailableDesktopObservation(res map[string]any) bool {
	if res == nil {
		return true
	}
	if !evaluateToolOutcome("get_desktop_state", res).ok {
		return true
	}
	if strings.TrimSpace(stringField(res, "capture_id")) == "" {
		return true
	}
	if valid, ok := readBoolField(res, "screenshot_frame_valid"); ok && !valid {
		return true
	}
	return res["screenshot_error"] != nil
}

func isUnavailableWindowObservation(res, args map[string]any) bool {
	if res == nil {
		return true
	}
	if !evaluateToolOutcome("get_window_state", res).ok {
		return true
	}
	shotBad := false
	if valid, ok := readBoolField(res, "screenshot_frame_valid"); ok && !valid {
		shotBad = true
	}
	if res["screenshot_error"] != nil {
		shotBad = true
	}
	elems, _ := res["elements"].([]any)
	hasMD := strings.TrimSpace(stringField(res, "tree_markdown")) != ""
	degraded, _ := readBoolField(res, "degraded")
	axEmpty := degraded && len(elems) == 0 && !hasMD

	mode := strings.ToLower(stringField(args, "capture_mode"))
	if inc, ok := readBoolField(args, "include_screenshot"); ok {
		if inc {
			mode = "vision"
		} else {
			mode = "ax"
		}
	} else if strings.TrimSpace(stringField(args, "screenshot_out_file")) != "" {
		mode = "vision"
	}
	if mode == "vision" || mode == "som" {
		return shotBad
	}
	return (mode == "ax" || shotBad) && axEmpty
}

func isWindowIdentityFailure(res map[string]any) bool {
	if res == nil {
		return false
	}
	for _, key := range []string{"code", "degraded_reason"} {
		v := stringField(res, key)
		if v == "window_id_not_found" || v == "ax_window_unresolved" || strings.HasPrefix(v, "ax_window_unresolved:") {
			return true
		}
	}
	return false
}

func isAppControlDenied(res map[string]any, err error) bool {
	if err != nil && axAPIDisabledRe.MatchString(err.Error()) {
		return true
	}
	if res == nil {
		return false
	}
	for _, key := range []string{"degraded_reason", "message", "error"} {
		if axAPIDisabledRe.MatchString(stringField(res, key)) {
			return true
		}
	}
	return false
}

func isAppNameResolutionFailure(args map[string]any, err error) bool {
	if err == nil || strings.TrimSpace(stringField(args, "name")) == "" || stringField(args, "bundle_id") != "" {
		return false
	}
	return appNotInstalledRe.MatchString(err.Error()) || strings.Contains(err.Error(), "APP_NOT_INSTALLED")
}

func canLocateRunningApp(args map[string]any) bool {
	if createNew, ok := readBoolField(args, "creates_new_application_instance"); ok && createNew {
		return false
	}
	if args["electron_debugging_port"] != nil || args["webkit_inspector_port"] != nil {
		return false
	}
	if urls, ok := args["urls"].([]any); ok && len(urls) > 0 {
		return false
	}
	if extra, ok := args["additional_arguments"].([]any); ok && len(extra) > 0 {
		return false
	}
	return true
}

func exactInstalledAppBundle(wantLower string, appsRes map[string]any) string {
	apps, ok := appsRes["apps"].([]any)
	if !ok {
		return ""
	}
	var matches []string
	for _, item := range apps {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		if strings.ToLower(strings.TrimSpace(stringField(m, "name"))) == wantLower {
			if bid := strings.TrimSpace(stringField(m, "bundle_id")); bid != "" {
				matches = append(matches, bid)
			}
		}
	}
	if len(matches) == 1 {
		return matches[0]
	}
	return ""
}

func exactRunningApp(wantLower string, winRes map[string]any) (int, []any) {
	wins, ok := winRes["windows"].([]any)
	if !ok {
		return 0, nil
	}
	pids := map[int]bool{}
	var matched []any
	for _, item := range wins {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		pid, okPID := readIntField(m, "pid")
		if !okPID || pid <= 0 {
			continue
		}
		pname := ""
		if proc, ok := m["process"].(map[string]any); ok {
			pname = stringField(proc, "name")
		}
		if pname == "" {
			pname = stringField(m, "app_name")
		}
		if strings.ToLower(strings.TrimSpace(pname)) == wantLower {
			pids[pid] = true
			matched = append(matched, m)
		}
	}
	if len(pids) != 1 {
		return 0, nil
	}
	for pid := range pids {
		return pid, matched
	}
	return 0, nil
}

func isDesktopTarget(args map[string]any) bool {
	t, ok := args["target"].(map[string]any)
	if !ok {
		return false
	}
	return strings.EqualFold(stringField(t, "kind"), "desktop")
}

func isPostcheckActionTool(name string) bool {
	switch name {
	case "click", "double_click", "right_click", "drag", "type_text", "set_value", "press_key", "hotkey", "scroll":
		return true
	default:
		return false
	}
}

func buildObservationScope(args map[string]any, prev *ObservationScope) *ObservationScope {
	scope := &ObservationScope{}
	if prev != nil {
		*scope = *prev
	}
	if q, ok := args["query"].(string); ok {
		scope.Query = q
		scope.HasQuery = true
	}
	if me, ok := readIntField(args, "max_elements"); ok && me > 0 {
		scope.MaxElements = me
	}
	if md, ok := readIntField(args, "max_depth"); ok && md > 0 {
		scope.MaxDepth = md
	}
	return scope
}

func buildObserveArgs(pid, wid int, prev *ObservationScope, spec map[string]any) map[string]any {
	out := map[string]any{
		"pid":                pid,
		"window_id":          wid,
		"include_screenshot": false,
	}
	if prev != nil {
		if prev.HasQuery {
			out["query"] = prev.Query
		}
		if prev.MaxElements > 0 {
			out["max_elements"] = prev.MaxElements
		}
		if prev.MaxDepth > 0 {
			out["max_depth"] = prev.MaxDepth
		}
	}
	for k, v := range spec {
		out[k] = v
	}
	return out
}

func okResult(payload map[string]any) CallResult {
	return CallResult{Payload: payload, IsError: false}
}

func errorResult(code string, data map[string]any) CallResult {
	return CallResult{
		IsError: true,
		Payload: map[string]any{
			"ok":        false,
			"errorCode": code,
			"data":      data,
		},
	}
}

func firstNonEmpty(a, b string) string {
	if strings.TrimSpace(a) != "" {
		return a
	}
	return b
}

// MarshalJSONString serializes any facade response into compact JSON.
func MarshalJSONString(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return `{"ok":false,"errorCode":"MARSHAL_ERROR"}`
	}
	return string(b)
}

// --- Complete 26-Tool Progressive-Disclosure Catalog ---

var cachedCatalog = buildComputerToolCatalog()

// ComputerToolCatalog returns a copy of all 26 host-managed computer tools.
func ComputerToolCatalog() []ToolDefinition {
	out := make([]ToolDefinition, len(cachedCatalog))
	copy(out, cachedCatalog)
	return out
}

func lookupToolDefinition(name string) (ToolDefinition, bool) {
	for _, td := range cachedCatalog {
		if td.Name == name {
			return td, true
		}
	}
	return ToolDefinition{}, false
}

func objSchema(props map[string]any, required ...string) map[string]any {
	sc := map[string]any{
		"type":                 "object",
		"properties":           props,
		"additionalProperties": false,
	}
	if len(required) > 0 {
		sc["required"] = required
	}
	return sc
}

func buildComputerToolCatalog() []ToolDefinition {
	intProp := func(desc string) map[string]any { return map[string]any{"type": "integer", "description": desc} }
	numProp := func(desc string) map[string]any { return map[string]any{"type": "number", "description": desc} }
	strProp := func(desc string) map[string]any { return map[string]any{"type": "string", "description": desc} }
	boolProp := func(desc string) map[string]any { return map[string]any{"type": "boolean", "description": desc} }
	enumProp := func(desc string, vals ...string) map[string]any {
		return map[string]any{"type": "string", "enum": vals, "description": desc}
	}
	strArrProp := func(desc string) map[string]any {
		return map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": desc}
	}
	desktopTargetProp := map[string]any{
		"type":        "object",
		"description": `Explicit desktop target for menu-bar/status items: {"kind":"desktop","display_id":"primary"}.`,
		"properties": map[string]any{
			"kind":       map[string]any{"type": "string", "enum": []string{"desktop"}},
			"display_id": map[string]any{"type": "string", "enum": []string{"primary"}},
		},
		"required": []string{"kind", "display_id"},
	}
	observeProp := map[string]any{
		"type":        "object",
		"description": "Read the same window once after delivery, returning observation with a fresh usable snapshot. Use {} for text, {include_screenshot:true} for visual evidence. Mutually exclusive with postcondition.",
		"properties": map[string]any{
			"query":              strProp("Optional filter query"),
			"max_elements":       intProp("Maximum AX nodes (default 200)"),
			"max_depth":          intProp("Maximum AX depth (default 15)"),
			"include_screenshot": boolProp("Include screenshot image"),
		},
	}
	postconditionProp := map[string]any{
		"type":        "array",
		"description": "Optional expected final state predicates (1..8 items) checked via verify_state once after delivery. Mutually exclusive with observe.",
		"items":       map[string]any{"type": "object"},
	}
	sessionGoalProp := strProp(`On your FIRST computer-use call, provide a short English goal label (e.g. "Submit expense report"). Omit on later calls.`)

	addMeta := func(name string, props map[string]any) map[string]any {
		cp := cloneShallowMap(props)
		if name != "status" && name != "check_permissions" && name != "replay_trajectory" {
			cp["session_goal"] = sessionGoalProp
		}
		if isPostcheckActionTool(name) {
			cp["observe"] = observeProp
			cp["postcondition"] = postconditionProp
		}
		return cp
	}

	raw := []struct {
		name     string
		desc     string
		readOnly bool
		props    map[string]any
		req      []string
	}{
		{"status", "Check whether the local computer-use driver is installed, running, and callable.", true, map[string]any{}, nil},
		{"check_permissions", "Check OS-level permissions required by cua-driver without opening system permission prompts.", true, map[string]any{"prompt": boolProp("Must be false; prompts are managed by Vortex Settings.")}, nil},
		{"get_accessibility_tree", "Return a lightweight desktop snapshot of running apps and visible windows for fast discovery.", true, map[string]any{}, nil},
		{"launch_app", "Launch or locate an application without stealing focus. Prefer bundle_id when known.", false, map[string]any{
			"name":                             strProp("Application display name"),
			"bundle_id":                        strProp("macOS bundle identifier"),
			"urls":                             strArrProp("URLs to open"),
			"electron_debugging_port":          intProp("Optional Electron remote debugging port"),
			"webkit_inspector_port":            intProp("Optional WebKit inspector port"),
			"creates_new_application_instance": boolProp("Launch a fresh instance"),
			"additional_arguments":             strArrProp("Additional CLI arguments"),
		}, nil},
		{"list_apps", "List installed and running desktop applications. Takes no filters.", true, map[string]any{}, nil},
		{"list_windows", "List top-level windows with process provenance and identity hints.", true, map[string]any{
			"on_screen_only": boolProp("Only visible on-screen windows"),
			"pid":            intProp("Filter by process ID"),
			"query":          strProp("Substring match on title, app, bundle, or command"),
			"workspace_root": strProp("Filter windows associated with a workspace path"),
			"process_name":   strProp("Filter by process or app name"),
		}, nil},
		{"get_window_state", "Inspect one exact window before acting. Returns tree_markdown, snapshot_id, and optional screenshot.", true, map[string]any{
			"pid":                 intProp("Target process ID"),
			"window_id":           intProp("Target window ID"),
			"capture_mode":        enumProp("Capture mode", "som", "vision", "ax"),
			"include_screenshot":  boolProp("Set false for text-only AX tree, true for screenshot"),
			"query":               strProp("Filter AX elements by text/role"),
			"max_elements":        intProp("Maximum AX nodes to walk (default 200)"),
			"max_depth":           intProp("Maximum AX tree depth (default 15)"),
			"screenshot_out_file": strProp("Optional path inside workspace; omit for host-managed path"),
			"session":             strProp("Managed automatically"),
		}, []string{"pid", "window_id"}},
		{"get_desktop_state", "Capture the primary display for explicitly authorized desktop/menu-bar control.", true, map[string]any{
			"max_image_dimension": intProp("Maximum image edge pixels"),
			"screenshot_out_file": strProp("Optional path inside workspace; omit for host-managed path"),
			"session":             strProp("Managed automatically"),
		}, nil},
		{"verify_state", "Verify bounded postcondition predicates against an exact window after an action.", true, map[string]any{
			"pid":                intProp("Target process ID"),
			"window_id":          intProp("Target window ID"),
			"expect":             postconditionProp,
			"stable_samples":     intProp("Consecutive stable samples (1..5)"),
			"timeout_ms":         intProp("Timeout milliseconds (0..10000)"),
			"include_screenshot": boolProp("Must be false; use get_window_state for screenshots"),
		}, []string{"pid", "window_id", "expect"}},
		{"click", "Click a window by element or window-local coordinates, or an authorized desktop capture coordinate.", false, map[string]any{
			"pid":             intProp("Target process ID (required for window input)"),
			"window_id":       intProp("Target window ID"),
			"target":          desktopTargetProp,
			"capture_id":      strProp("Fresh capture_id from get_desktop_state"),
			"element_index":   intProp("Element index [N] from latest get_window_state"),
			"element_token":   strProp("Element token from latest get_window_state"),
			"snapshot_id":     strProp("Snapshot ID from latest get_window_state"),
			"x":               numProp("Window-local or desktop screenshot X pixel"),
			"y":               numProp("Window-local or desktop screenshot Y pixel"),
			"delivery_mode":   enumProp("Delivery mode", "background", "foreground"),
			"action":          strProp("Optional AX action name"),
			"count":           intProp("Click count"),
			"modifier":        strArrProp("Modifier keys"),
			"from_zoom":       boolProp("Coordinates come from zoom output"),
			"debug_image_out": strProp("Optional debug image path inside workspace"),
			"session":         strProp("Managed automatically"),
		}, nil},
		{"double_click", "Double-click a target element or window-local coordinate.", false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"element_index": intProp("Element index"),
			"element_token": strProp("Element token"),
			"snapshot_id":   strProp("Snapshot ID"),
			"x":             numProp("Window-local X"),
			"y":             numProp("Window-local Y"),
			"delivery_mode": enumProp("Delivery mode", "background", "foreground"),
			"session":       strProp("Managed automatically"),
		}, []string{"pid"}},
		{"right_click", "Right-click a target element or window-local coordinate.", false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"element_index": intProp("Element index"),
			"element_token": strProp("Element token"),
			"snapshot_id":   strProp("Snapshot ID"),
			"x":             numProp("Window-local X"),
			"y":             numProp("Window-local Y"),
			"modifier":      strArrProp("Modifier keys"),
			"delivery_mode": enumProp("Delivery mode", "background", "foreground"),
			"session":       strProp("Managed automatically"),
		}, []string{"pid"}},
		{"drag", "Drag within a window or across an authorized desktop capture.", false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"target":        desktopTargetProp,
			"capture_id":    strProp("Fresh capture_id from get_desktop_state"),
			"delivery_mode": enumProp("Delivery mode", "background", "foreground"),
			"from_x":        numProp("Start X"),
			"from_y":        numProp("Start Y"),
			"to_x":          numProp("End X"),
			"to_y":          numProp("End Y"),
			"duration_ms":   intProp("Drag duration ms"),
			"steps":         intProp("Interpolation steps"),
			"button":        enumProp("Mouse button", "left", "right", "middle"),
			"modifier":      strArrProp("Modifier keys"),
			"from_zoom":     boolProp("Coordinates come from zoom output"),
			"session":       strProp("Managed automatically"),
		}, []string{"from_x", "from_y", "to_x", "to_y"}},
		{"type_text", "Type text into the focused element by keystrokes (auto-chunked at 400 chars). Prefer set_value for Electron/browser/web fields.", false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"text":          strProp("Text to type"),
			"delivery_mode": enumProp("Delivery mode", "background", "foreground"),
			"element_index": intProp("Optional target element index"),
			"element_token": strProp("Optional target element token"),
			"snapshot_id":   strProp("Snapshot ID"),
			"delay_ms":      intProp("Delay between keystrokes ms"),
			"session":       strProp("Managed automatically"),
		}, []string{"pid", "text"}},
		{"set_value", "Set a text field value via accessibility without stealing focus or sending keystrokes. Preferred for Electron/browser fields.", false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"element_index": intProp("Element index"),
			"element_token": strProp("Element token from latest get_window_state"),
			"snapshot_id":   strProp("Snapshot ID"),
			"value":         strProp("Replacement value"),
			"session":       strProp("Managed automatically"),
		}, []string{"pid", "window_id", "value"}},
		{"press_key", "Press a single key in the target app.", false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"key":           strProp("Key name (e.g. Return, Tab, Escape)"),
			"modifiers":     strArrProp("Optional modifier keys"),
			"element_index": intProp("Optional element index"),
			"element_token": strProp("Optional element token"),
			"snapshot_id":   strProp("Snapshot ID"),
			"delivery_mode": enumProp("Delivery mode", "background", "foreground"),
			"session":       strProp("Managed automatically"),
		}, []string{"pid", "key"}},
		{"hotkey", `Press a keyboard shortcut in the target app, e.g. ["cmd","c"]. Session-level chords (lock/logout/sleep) are blocked with HOTKEY_BLOCKED.`, false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"keys":          strArrProp("Key chord tokens (2+ items)"),
			"delivery_mode": enumProp("Delivery mode", "background", "foreground"),
			"session":       strProp("Managed automatically"),
		}, []string{"pid", "keys"}},
		{"scroll", "Scroll a target element or a screenshot point (x,y with exact window_id).", false, map[string]any{
			"pid":           intProp("Target process ID"),
			"window_id":     intProp("Target window ID"),
			"element_index": intProp("Element index"),
			"element_token": strProp("Element token"),
			"snapshot_id":   strProp("Snapshot ID"),
			"x":             numProp("Screenshot X pixel"),
			"y":             numProp("Screenshot Y pixel"),
			"direction":     enumProp("Scroll direction", "up", "down", "left", "right"),
			"amount":        intProp("Scroll amount (1..50)"),
			"by":            enumProp("Scroll unit", "line", "page"),
			"delivery_mode": enumProp("Delivery mode", "background", "foreground"),
			"session":       strProp("Managed automatically"),
		}, []string{"pid", "direction"}},
		{"zoom", "Capture a zoomed region from a window screenshot for pixel-level targeting.", true, map[string]any{
			"pid":       intProp("Optional process ID"),
			"window_id": intProp("Target window ID"),
			"x1":        numProp("Left pixel"),
			"y1":        numProp("Top pixel"),
			"x2":        numProp("Right pixel"),
			"y2":        numProp("Bottom pixel"),
		}, []string{"window_id", "x1", "y1", "x2", "y2"}},
		{"get_screen_size", "Return screen dimensions for the current desktop.", true, map[string]any{}, nil},
		{"get_cursor_position", "Return the current pointer position without moving it.", true, map[string]any{}, nil},
		{"move_cursor", "Move the visible agent cursor overlay without moving the real mouse pointer.", false, map[string]any{
			"x":         numProp("Screen X"),
			"y":         numProp("Screen Y"),
			"cursor_id": strProp("Managed automatically"),
			"session":   strProp("Managed automatically"),
		}, []string{"x", "y"}},
		{"get_agent_cursor_state", "Return the current agent cursor overlay state for this session.", true, map[string]any{
			"cursor_id": strProp("Managed automatically"),
		}, nil},
		{"start_recording", "Start trajectory recording to an explicit output directory inside the workspace.", false, map[string]any{
			"output_dir":   strProp("Output directory path"),
			"record_video": boolProp("Also record video"),
			"session":      strProp("Managed automatically"),
		}, []string{"output_dir"}},
		{"stop_recording", "Stop trajectory recording and finalize video output if enabled.", false, map[string]any{}, nil},
		{"replay_trajectory", "Replay a previously recorded trajectory directory when explicitly requested.", false, map[string]any{
			"dir":           strProp("Recorded trajectory directory"),
			"delay_ms":      intProp("Delay between actions ms"),
			"stop_on_error": boolProp("Stop on first failure"),
		}, []string{"dir"}},
	}

	out := make([]ToolDefinition, 0, len(raw))
	for _, r := range raw {
		out = append(out, ToolDefinition{
			Name:        r.name,
			Description: r.desc,
			ReadOnly:    r.readOnly,
			InputSchema: objSchema(addMeta(r.name, r.props), r.req...),
		})
	}
	return out
}
