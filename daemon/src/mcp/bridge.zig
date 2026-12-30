//! Ultralight pure-Zig MCP stdio <-> local IPC bridge (`kephal mcp`, `browser-mcp`, `computer-mcp`).
//! Replaces the 35-48 MB RSS Go MCP bridge processes with a ~2-4 MB RSS Zig bridge,
//! Each worker owns a persistent IPC v2 connection with legacy v1 fallback.
const std = @import("std");
const is_macos = @import("builtin").os.tag == .macos;
const shared = @import("shared");
const cua = @import("../cua/cua.zig");
const build_info = @import("../build_info.zig");
const Allocator = std.mem.Allocator;
const tool_files = @import("tools/registry.zig");

pub const Mode = enum {
    workspace,
    browser,
    computer,

    pub fn serverName(self: Mode) []const u8 {
        return switch (self) {
            .workspace => "kephal",
            .browser => "kephal_browser",
            .computer => "kephal_computer",
        };
    }
};

const workspace_instructions =
    \\Kephal workspace, cross-agent subagent delegation & interactive user-prompt tools
    \\- When the user asks for a new workspace (for example, “创建一个新的工作区”), call workspace_new({}) once. Kephal’s global switch selects agenticFS or a native worktree. Only change it when the user explicitly requests a change for all projects. Discussion alone never creates a workspace. Use workspace_status for details. On a pending switch stop issuing commands in the old process and tell the user the new binding applies to the next turn.
    \\- Follow the project's build instructions. Choose native cache options per tool, target and dependency inputs. KEPHAL_BUILD_CACHE is an exclusive disposable directory when present. Use workspace_cache for separate profiles when helpful. Keep outputs private. Never change global settings, clear user caches or skip requested tests. Report only verified reuse and actual test execution.
    \\- On a merge request use workspace_preview, workspace_verify for the requested checks, then workspace_apply only with authorization. Treat source checks, conflicts and candidate checks independently.
    \\- Use ask_user whenever you need to ask the user clarifying questions, confirm design decisions, or present single-select / multi-select choices. Kephal renders ask_user as its native interactive question card and returns the user's structured answers. Prefer ask_user over printing plain-text numbered [1]/[2]/[3] or bulleted option lists whenever a runtime-native ask tool is unavailable or fails in headless mode.
    \\- Use list_agents, delegate_task, subagent_wait, subagent_status, subagent_followup, subagent_cancel, and subagent_close for cross-agent delegation. Proactively close finished subagents with subagent_close (or your runtime's native close_agent / manage_subagents kill tool) immediately after integrating their results so idle subagents never accumulate or trigger concurrent-agent limit errors.
    \\- Use thread_list, session_claim_files, session_release_files, message_send, and session_messages for sibling session coordination.
    \\- Before using a shared, project or Kephal-managed skill, check skill_catalog for this session. Settings can change mid-turn. Use only entries returned now, even when a previous message or native list mentions other skills.
    \\- Use thread_history_search and thread_history_read only when a session handoff omitted an earlier detail you specifically need (never dump full history).
    \\- When desktop GUI inspection/control or embedded web browsing is needed, use the sibling `kephal_computer` or `kephal_browser` MCP servers proactively rather than asking the user to click manually or synthesizing desktop keystrokes from the shell.
;

const browser_instructions =
    \\Kephal built-in isolated Chromium browser (`kephal_browser`):
    \\- Use this server proactively for web pages, local dev servers, DOM inspection, clicking/typing, and screenshot verification inside isolated session tabs.
    \\- Start with list_tools for the compact index. Pass names for full schemas, then use call_tool. Prefer browser_snapshot refs and browser_inspect for live field values. Follow next_offset and next_text_offset when needed.
    \\- Use browser_fill to replace text, browser_type to insert, browser_select for native selects, browser_press for keys, browser_scroll or browser_drag for pointers. Group known steps with browser_batch. Use browser_wait for state changes.
    \\- For table rows use browser_extract with cells:true to keep empty columns. Use labels:true for accessible ratings or dates and links:true to open a row's link_ref. Use interval_ms on browser_fill for key-driven suggestions.
    \\- Before ranking results, verify all requested filters and the sort order. Use browser_check for checkboxes and pressed buttons. Use active_only:true,text_limit:0 in browser_snapshot or observe to list checked, pressed and selected controls.
    \\- For a time-sensitive click that the user authorized, call browser_click directly on the disabled ref with timeout_ms up to 45000. It waits for readiness and clicks once without a model round trip.
    \\- Refresh refs after navigation. Use expect for confirmation. Stop on uncertain input and check the page before any retry. Use browser_screenshot for canvas or visual inspection.
    \\- For login, MFA or another human step use browser_handoff(tab_id, reason). Wait for the person to return control in Kephal. Never use another tool to operate their browser or return it yourself. After interruption use browser_wait_for_control. Snapshot the returned tab_id before resuming.
    \\- BROWSER_TASK_STOPPED ends the browser task only. Do not retry, wait for control, reopen tabs or switch tools to keep browsing. Continue the conversation and any non-browser work.
;

const computer_instructions =
    \\Kephal host-managed desktop Computer Use (`kephal_computer`):
    \\- This is the ONLY entry for inspecting and operating local desktop applications, windows, menus, UI elements, screenshots, keyboard, and mouse. Do NOT substitute `cua-driver` CLI/MCP, `osascript` System Events keystrokes/clicks, `cliclick`, `CGEvent`, `xdotool`, `SendKeys`, or clipboard paste.
    \\- Use `kephal_computer` proactively whenever a task involves checking or verifying a native/desktop GUI app, locating running windows, reading accessibility trees or window screenshots, launching desktop apps, or performing UI steps—instead of asking the user to inspect or click manually.
    \\- Workflow: call `list_tools` (pass `names` such as `["status","list_windows","get_window_state","click","set_value"]` for exact schemas, or omit `names` for the compact tool index and workflow guide), then invoke tools via `call_tool`.
    \\- Start read-only (`status` / `check_permissions` → `list_windows` or `list_apps` → `get_window_state`), then act with `observe:{}` (or `observe:{include_screenshot:true}`) to get the post-action snapshot in the same call. Prefer background delivery, `element_token`, `set_value` (for text fields), and `invoke_menu` over stealing foreground focus.
    \\- On macOS use strict background input. Never promote a failed action to foreground. Only request foreground control when essential. Kephal asks the user to approve each such action. If refused or busy, stop that action.
;

const browser_catalog = @import("../browser/tools.zig");
const browser_tool_names_enum = browser_catalog.names_enum;

const computer_tool_names_enum =
    \\"status","check_permissions","get_accessibility_tree","launch_app","list_apps","list_windows","get_window_state","bring_to_front","invoke_menu","set_window_frame","get_desktop_state","verify_state","click","double_click","right_click","drag","type_text","set_value","press_key","hotkey","scroll","zoom","get_screen_size","get_cursor_position","move_cursor","get_agent_cursor_state","start_recording","stop_recording","replay_trajectory"
;

const ToolSpec = tool_files.ToolSpec;

const browser_tools = [_]ToolSpec{
    .{
        .name = "list_tools",
        .ipc_method = "browser.list_tools",
        .description = "Get a compact index and workflow for the built-in Chromium browser. Pass names to retrieve full parameter schemas for specific tools.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"names\":{\"type\":\"array\",\"description\":\"Optional browser tool names to retrieve schemas for\",\"items\":{\"type\":\"string\",\"enum\":[" ++ browser_tool_names_enum ++ "]}}}}",
        .read_only = true,
    },
    .{
        .name = "call_tool",
        .ipc_method = "browser.call_tool",
        .description = "Execute a built-in Chromium browser tool from list_tools inside the current session's isolated browser tabs.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Browser tool name from list_tools\",\"enum\":[" ++ browser_tool_names_enum ++ "]},\"args\":{\"type\":\"object\",\"description\":\"Arguments object for the selected browser tool\"}},\"required\":[\"name\"]}",
    },
};

const computer_tools = [_]ToolSpec{
    .{
        .name = "list_tools",
        .ipc_method = "computer.list_tools",
        .description = "Discover local desktop computer-use tools (apps, windows, accessibility tree, screenshots, click, type_text, set_value, hotkey, invoke_menu, scroll, etc.). This is the only entry for desktop keyboard, mouse and window operations: do not use the cua-driver CLI/MCP, osascript keystrokes, cliclick, CGEvent scripts or clipboard paste as a substitute. Omit names for a compact index + workflow guide, or pass names to retrieve full schemas for specific tools; reuse them instead of guessing CLI flags. Use read-only status/list_windows/get_window_state before input.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"names\":{\"type\":\"array\",\"description\":\"Optional list of tool names to retrieve full parameter schemas for; omit for a compact tool index and workflow guide\",\"items\":{\"type\":\"string\",\"enum\":[" ++ computer_tool_names_enum ++ "]}}}}",
        .read_only = true,
    },
    .{
        .name = "call_tool",
        .ipc_method = "computer.call_tool",
        .timeout_ms = @import("../cua/driver_mcp.zig").ipc_timeout_ms,
        .description = "Invoke a local desktop computer-use tool (status, check_permissions, list_windows, list_apps, launch_app, get_window_state, click, set_value, type_text, press_key, hotkey, scroll, invoke_menu, etc.). After status/permission checks, include session_goal in the first call's args as a short English name for the overall objective (not the current step); omit it thereafter. Arguments are validated and adapted before dispatching to the host driver. A refused or undelivered input is a result to report, not to work around with shell-simulated keys.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Tool name from list_tools\",\"enum\":[" ++ computer_tool_names_enum ++ "]},\"args\":{\"type\":\"object\",\"description\":\"Arguments object for the selected computer-use tool\"}},\"required\":[\"name\"]}",
    },
};

const workspace_tools = [_]ToolSpec{
    .{
        .name = "skill_catalog",
        .ipc_method = "tool.skill_catalog",
        .description = "Get currently enabled shared, project and managed skills for this thread. Omit key to list them. Pass a returned key before loading a SKILL.md to recheck its current path. An empty list means the skill is unavailable. Never load it from an older path.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"key\":{\"type\":\"string\"}},\"additionalProperties\":false}",
        .read_only = true,
    },
    .{
        .name = "ask_user",
        .ipc_method = "tool.ask_user",
        .description = "Ask the user one or more structured clarifying questions in Kephal's native interactive question card (supports single-select, multi-select, and custom free-text answers) and wait for their reply up to timeout_seconds (default and maximum 600). Use this instead of printing plain-text numbered or bulleted option lists.",
        .input_schema =
        \\{"type":"object","properties":{"questions":{"type":"array","description":"One to six structured questions to present in Kephal's interactive question card","items":{"type":"object","properties":{"id":{"type":"string","description":"Optional stable question identifier (defaults to q1, q2, ...)"},"header":{"type":"string","description":"Optional short category badge (e.g. 'Auth', 'Scope', 'Target')"},"question":{"type":"string","description":"The question text to present to the user"},"options":{"type":"array","description":"Selectable choices; omit for a free-text input question","items":{"type":"object","properties":{"label":{"type":"string","description":"Concise choice label displayed on the selectable option button"},"description":{"type":"string","description":"Optional brief explanation or trade-off shown beneath the label"}},"required":["label"]}},"multi_select":{"type":"boolean","description":"Set true to allow selecting multiple options"},"allow_custom":{"type":"boolean","description":"Allow typing a custom free-text answer in addition to options (default true)"},"secret":{"type":"boolean","description":"Mask custom text input (for tokens or passwords)"}},"required":["question"]}},"timeout_seconds":{"type":"integer","description":"Maximum seconds to wait for a user answer (default and maximum 600)"}},"required":["questions"]}
        ,
        .read_only = true,
        .timeout_ms = 630_000,
    },
    .{ .name = "list_agents", .ipc_method = "tool.list_agents", .description = "List available agent runtimes, models, and thinking effort levels.", .input_schema = "{\"type\":\"object\",\"properties\":{}}", .read_only = true },
    .{ .name = "delegate_task", .ipc_method = "tool.subagent_start", .description = "Delegate a subtask to a specific coding agent, model, and effort.", .input_schema = "{\"type\":\"object\",\"properties\":{\"agent\":{\"type\":\"string\"},\"model\":{\"type\":\"string\"},\"effort\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"prompt\":{\"type\":\"string\"},\"read_only\":{\"type\":\"boolean\"},\"background\":{\"type\":\"boolean\"},\"timeout_seconds\":{\"type\":\"integer\"}},\"required\":[\"agent\",\"prompt\"]}", .timeout_ms = 630_000 },
    .{ .name = "subagent_wait", .ipc_method = "tool.subagent_wait", .description = "Wait for delegated background subagents to complete.", .input_schema = "{\"type\":\"object\",\"properties\":{\"ids\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"timeout_seconds\":{\"type\":\"integer\"}}}", .read_only = true, .timeout_ms = 630_000 },
    .{ .name = "subagent_status", .ipc_method = "tool.subagent_status", .description = "Inspect status of delegated subagents.", .input_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}", .read_only = true },
    .{ .name = "subagent_followup", .ipc_method = "tool.subagent_followup", .description = "Send a follow-up prompt to a delegated subagent.", .input_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\"prompt\":{\"type\":\"string\"}},\"required\":[\"id\",\"prompt\"]}" },
    .{ .name = "subagent_cancel", .ipc_method = "tool.subagent_cancel", .description = "Cancel a running delegated subagent.", .input_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}},\"required\":[\"id\"]}" },
    .{ .name = "subagent_close", .ipc_method = "tool.subagent_close", .description = "Close one or more delegated subagents (or all completed subagents when id/ids are omitted) to release their runtime slots and file claims after collecting their results.", .input_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Optional single subagent ID to close\"},\"ids\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Optional list of subagent IDs to close\"}}}" },
    .{ .name = "thread_list", .ipc_method = "tool.thread_list", .description = "List this session, sibling sessions in the same project, and claimed files.", .input_schema = "{\"type\":\"object\",\"properties\":{}}", .read_only = true },
    .{
        .name = "thread_history_search",
        .ipc_method = "tool.thread_history_search",
        .description = "Search omitted earlier messages or tool outputs in the current thread by keyword (returns matching seq numbers and short snippets).",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"Keywords or identifier to search in this thread's history\"},\"kinds\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"input\",\"assistant\",\"tool\",\"steer\",\"plan\",\"changes\",\"task\"]}},\"limit\":{\"type\":\"integer\",\"description\":\"Max matches to return (default 8, max 20)\"}},\"required\":[\"query\"]}",
        .read_only = true,
    },
    .{
        .name = "thread_history_read",
        .ipc_method = "tool.thread_history_read",
        .description = "Read specific historical entries from the current thread by seq list or seq range with per-item truncation and offset paging.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"seqs\":{\"type\":\"array\",\"items\":{\"type\":\"integer\"},\"description\":\"Specific timeline seq numbers to read\"},\"seq_start\":{\"type\":\"integer\",\"description\":\"Inclusive start seq (used when seqs is omitted)\"},\"seq_end\":{\"type\":\"integer\",\"description\":\"Inclusive end seq (used when seqs is omitted)\"},\"max_chars_per_item\":{\"type\":\"integer\",\"description\":\"Max bytes per entry (default 3000, max 8000)\"},\"offset\":{\"type\":\"integer\",\"description\":\"Byte offset within each entry for paging long outputs (default 0)\"}}}",
        .read_only = true,
    },
    .{ .name = "session_claim_files", .ipc_method = "tool.session_claim_files", .description = "Reserve project-relative file or directory paths before editing in a shared project.", .input_schema = "{\"type\":\"object\",\"properties\":{\"paths\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"note\":{\"type\":\"string\"}},\"required\":[\"paths\"]}" },
    .{ .name = "session_release_files", .ipc_method = "tool.session_release_files", .description = "Release previously claimed file or directory paths.", .input_schema = "{\"type\":\"object\",\"properties\":{\"paths\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}" },
    .{ .name = "message_send", .ipc_method = "tool.message_send", .description = "Send a direct message to a sibling session or task handoff participant.", .input_schema = "{\"type\":\"object\",\"properties\":{\"task_id\":{\"type\":\"string\"},\"target\":{\"type\":\"string\"},\"key\":{\"type\":\"string\"},\"text\":{\"type\":\"string\"},\"wake\":{\"type\":\"boolean\"}},\"required\":[\"text\"]}" },
    .{ .name = "session_messages", .ipc_method = "tool.session_messages", .description = "Read messages from sibling sessions in the same project.", .input_schema = "{\"type\":\"object\",\"properties\":{\"peer_thread_id\":{\"type\":\"string\"},\"unread_only\":{\"type\":\"boolean\"},\"wait_seconds\":{\"type\":\"integer\"}}}", .read_only = true },
    .{ .name = "task_status", .ipc_method = "tool.task_status", .description = "Read a handoff task status, contract, and evidence IDs.", .input_schema = "{\"type\":\"object\",\"properties\":{\"task_id\":{\"type\":\"string\"}},\"required\":[\"task_id\"]}", .read_only = true },
    .{ .name = "artifact_publish", .ipc_method = "tool.artifact_publish", .description = "Publish a named artifact revision for sibling sessions.", .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"},\"kind\":{\"type\":\"string\"}},\"required\":[\"name\",\"content\"]}" },
    .{ .name = "artifact_read", .ipc_method = "tool.artifact_read", .description = "Read a published artifact by ID or owner/name/revision.", .input_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\"owner\":{\"type\":\"string\"},\"name\":{\"type\":\"string\"},\"revision\":{\"type\":\"integer\"}}}", .read_only = true },
    .{ .name = "dag_node_result", .ipc_method = "tool.dag_node_result", .description = "Report the final selected output port(s), concise summary (<= 1000 chars), and optional artifact file paths for the current workflow node. Call it once before you finish a DAG node turn; ports must be among the node's declared outputs.", .input_schema = "{\"type\":\"object\",\"properties\":{\"ports\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"summary\":{\"type\":\"string\"},\"artifacts\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"ports\",\"summary\"]}" },
    .{ .name = "flow_list", .ipc_method = "dag.catalog", .description = "List available workflow templates.", .input_schema = "{\"type\":\"object\",\"properties\":{}}", .read_only = true },
    .{ .name = "flow_run", .ipc_method = "dag.run.start", .description = "Start a workflow DAG run.", .input_schema = "{\"type\":\"object\",\"properties\":{\"workflow_id\":{\"type\":\"string\"},\"goal\":{\"type\":\"string\"}},\"required\":[\"workflow_id\"]}" },
    .{ .name = "flow_status", .ipc_method = "dag.run.get", .description = "Inspect a workflow DAG run status. A top-level \"attention\" field means an agent node ran past its soft timeout and waits for flow_confirm_timeout.", .input_schema = "{\"type\":\"object\",\"properties\":{\"run_id\":{\"type\":\"string\"}},\"required\":[\"run_id\"]}", .read_only = true },
    .{ .name = "flow_wait", .ipc_method = "dag.run.wait", .description = "Wait for a workflow DAG run to reach completion or human review. It also returns early with a top-level \"attention\" object (kind possible_timeout) when an agent node runs longer than its soft timeout (default 30 min); the turn keeps running until you call flow_confirm_timeout with action continue or cancel.", .input_schema = "{\"type\":\"object\",\"properties\":{\"run_id\":{\"type\":\"string\"},\"timeout_seconds\":{\"type\":\"integer\"}},\"required\":[\"run_id\"]}", .read_only = true },
    .{ .name = "flow_confirm_timeout", .ipc_method = "dag.node.confirm_timeout", .description = "Answer a possible_timeout attention from flow_wait or flow_status: action \"continue\" waits another soft timeout window, \"cancel\" stops the agent node's turn (the node fails).", .input_schema = "{\"type\":\"object\",\"properties\":{\"run_id\":{\"type\":\"string\"},\"node_id\":{\"type\":\"string\"},\"action\":{\"type\":\"string\",\"enum\":[\"continue\",\"cancel\"]}},\"required\":[\"run_id\",\"node_id\",\"action\"]}" },
    .{ .name = "flow_resolve", .ipc_method = "dag.run.resolve", .description = "Resolve a human gate on a waiting DAG run.", .input_schema = "{\"type\":\"object\",\"properties\":{\"run_id\":{\"type\":\"string\"},\"node_id\":{\"type\":\"string\"},\"decision\":{\"type\":\"string\"}},\"required\":[\"run_id\",\"node_id\",\"decision\"]}" },
};

pub fn toolsForMode(mode: Mode) []const ToolSpec {
    return switch (mode) {
        .workspace => &(workspace_tools ++ tool_files.workspace),
        .browser => &(browser_tools ++ tool_files.browser),
        .computer => &(computer_tools ++ tool_files.computer),
    };
}

pub const Bridge = struct {
    allocator: Allocator,
    mode: Mode,
    data_dir: []const u8,
    token: []const u8,
    thread_id: []const u8,
    workspace_token: []const u8 = "",
    bridge_id: []const u8 = "",
    v2_client: ?shared.transport.V2Client = null,
    prefer_v2: bool = true,
    /// DAG node context of this session, loaded on first use (workspace mode only).
    dag: DagContext = .{},
    /// A blocking question, foreground approval or browser handoff. The stdio
    /// reader can cancel the active request while the worker waits.
    ask: AskFlight = .{},
    /// Only the dedicated handoff worker sends MCP progress notifications.
    progress_writer: ?*std.Io.Mutex = null,

    pub fn deinit(self: *Bridge) void {
        if (self.v2_client) |*c| c.close();
        self.v2_client = null;
        if (self.dag.ports_note.len > 0) self.allocator.free(self.dag.ports_note);
        self.dag.ports_note = &.{};
    }

    /// Go fetchDAGNodeToolContext: ask the daemon once whether this session runs a DAG
    /// node attempt. A failed call counts as "not bound", as in Go.
    fn dagContext(self: *Bridge) *const DagContext {
        if (self.dag.loaded) return &self.dag;
        self.dag.loaded = true;
        if (self.mode != .workspace or self.thread_id.len == 0) return &self.dag;
        const a = self.allocator;
        var pb: shared.json_raw.RawBuilder = .{};
        defer pb.deinit(a);
        var f = true;
        pb.beginObject(a) catch return &self.dag;
        pb.fieldString(a, &f, "Token", self.token) catch return &self.dag;
        pb.fieldString(a, &f, "ThreadID", self.thread_id) catch return &self.dag;
        pb.endObject(a) catch return &self.dag;
        const body = self.callDaemon("tool.dag_node_context", pb.bytes(), 3000) catch return &self.dag;
        defer a.free(body);
        const P = struct { bound: bool = false, outputs: []const []const u8 = &.{}, allow_subagents: bool = false, allow_ask_user: bool = false };
        const p = std.json.parseFromSlice(P, a, body, .{ .ignore_unknown_fields = true }) catch return &self.dag;
        defer p.deinit();
        self.dag.bound = p.value.bound;
        self.dag.allow_subagents = p.value.allow_subagents;
        self.dag.allow_ask_user = p.value.allow_ask_user;
        if (p.value.bound and p.value.outputs.len > 0) {
            const joined = std.mem.join(a, ", ", p.value.outputs) catch return &self.dag;
            defer a.free(joined);
            self.dag.ports_note = std.fmt.allocPrint(a, " Valid output ports: {s}.", .{joined}) catch &.{};
        }
        return &self.dag;
    }

    /// Go newWorkspaceMCPServer: dag_node_result only inside a DAG node attempt; there,
    /// ask_user and the subagent tools only when the node allows them.
    fn toolVisible(self: *Bridge, name: []const u8) bool {
        if (self.mode != .workspace) return true;
        const dc = self.dagContext();
        if (std.mem.eql(u8, name, "dag_node_result")) return dc.bound;
        if (!dc.bound) return true;
        if (std.mem.startsWith(u8, name, "workspace_")) return false;
        if (std.mem.eql(u8, name, "ask_user")) return dc.allow_ask_user;
        for (subagent_tool_names) |n| if (std.mem.eql(u8, name, n)) return dc.allow_subagents;
        return true;
    }

    fn workspaceError(self: *Bridge, code: []const u8, message: []const u8) ![]u8 {
        return std.json.Stringify.valueAlloc(self.allocator, .{ .ok = false, .errorCode = code, .message = message }, .{});
    }

    fn callDaemon(self: *Bridge, method: []const u8, params_json: []const u8, timeout_ms: u32) ![]u8 {
        const workspace = std.mem.startsWith(u8, method, "agenticfs.");
        if (self.prefer_v2) {
            if (self.v2_client == null) {
                self.v2_client = shared.transport.V2Client.connect(self.allocator, self.data_dir) catch null;
            }
            if (self.v2_client) |*c| {
                if (c.call(method, "", params_json, timeout_ms)) |reply| {
                    defer reply.deinit(self.allocator);
                    if (!reply.is_error) return self.allocator.dupe(u8, reply.body);
                    if (workspace) {
                        const remote = try shared.frame.V2Error.decode(reply.body);
                        return self.workspaceError(remote.code, remote.message);
                    }
                    return error.RemoteRpcError;
                } else |_| {
                    c.close();
                    self.v2_client = null;
                    // The daemon may already have dispatched the action before the reply was lost.
                    if ((workspace and !std.mem.eql(u8, method, "agenticfs.status")) or
                        std.mem.eql(u8, method, "tool.subagent_start") or std.mem.eql(u8, method, "tool.subagent_followup"))
                        return self.workspaceError("ACTION_OUTCOME_UNKNOWN", "Lost the daemon reply. Check workspace_status or subagent_status before continuing.");
                    const browser_call = std.mem.eql(u8, method, "browser.call_tool");
                    if (browser_call or std.mem.eql(u8, method, "computer.call_tool")) {
                        const Call = struct { name: []const u8 };
                        const call = try std.json.parseFromSlice(Call, self.allocator, params_json, .{ .ignore_unknown_fields = true });
                        defer call.deinit();
                        const name = std.mem.trim(u8, call.value.name, " \t\r\n");
                        const read_only = if (browser_call) browser_catalog.readOnly(name) else try cua.toolReadOnly(self.allocator, name) orelse false;
                        if (!read_only) {
                            return self.allocator.dupe(u8,
                                \\{"ok":false,"errorCode":"ACTION_OUTCOME_UNKNOWN","message":"Lost the daemon reply. The action was not replayed. Check the target state before continuing."}
                            );
                        }
                    }
                    // A legacy daemon may drop the v2 header.
                    self.prefer_v2 = false;
                }
            }
        }
        const parsed = try shared.transport.callV1(self.allocator, self.data_dir, method, "", params_json, timeout_ms);
        defer parsed.deinit();
        if (parsed.value.@"error") |remote| {
            if (workspace) return self.workspaceError(remote.code, remote.message);
            return error.RemoteRpcError;
        }
        return self.allocator.dupe(u8, parsed.value.result.bytes);
    }

    /// MCP notifications/cancelled: cancel the waiting ask_user call when
    /// `params.requestId` names it. Null params cancel any waiting call (stdin
    /// closed). Other threads may call it while handleJsonRpcLine waits: it
    /// uses only `ask` and its own daemon connection.
    pub fn cancelRequest(self: *Bridge, params: ?std.json.Value) void {
        var request_id: ?std.json.Value = null;
        if (params) |pv| {
            if (pv != .object) return;
            request_id = pv.object.get("requestId") orelse return;
        }
        const ask_id = self.ask.cancel(request_id) orelse return;
        // The browser waiter notices cancellation at the next bounded IPC
        // renewal. Cancelling an MCP request never releases the user's tabs.
        if (self.mode == .browser) return;
        self.cancelAsk(&ask_id);
    }

    /// Handles `line` when it is a notifications/cancelled message. Returns
    /// false for every other line. Thread-safe as cancelRequest.
    pub fn handleCancelLine(self: *Bridge, line: []const u8) bool {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (std.mem.indexOf(u8, trimmed, "notifications/cancelled") == null) return false;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const m = parsed.value.object.get("method") orelse return false;
        if (m != .string or !std.mem.eql(u8, m.string, "notifications/cancelled")) return false;
        self.cancelRequest(parsed.value.object.get("params"));
        return true;
    }

    /// Go toolAskUserCancel call. It uses a new connection: the shared one
    /// waits in tool.ask_user.
    fn cancelAsk(self: *Bridge, ask_id: []const u8) void {
        const a = self.allocator;
        var pb: shared.json_raw.RawBuilder = .{};
        defer pb.deinit(a);
        var f = true;
        pb.beginObject(a) catch return;
        pb.fieldString(a, &f, "Token", self.token) catch return;
        pb.fieldString(a, &f, "ThreadID", self.thread_id) catch return;
        pb.fieldString(a, &f, "ID", ask_id) catch return;
        pb.endObject(a) catch return;
        var once: Bridge = .{ .allocator = a, .mode = self.mode, .data_dir = self.data_dir, .token = self.token, .thread_id = self.thread_id };
        defer once.deinit();
        const body = once.callDaemon("tool.ask_user_cancel", pb.bytes(), 3000) catch return;
        a.free(body);
    }

    fn waitForControl(self: *Bridge, params: []const u8, token: ?std.json.Value) ![]u8 {
        const a = self.allocator;
        var key: [32]u8 = undefined;
        var started = false;
        var ticks: u64 = 0;
        while (!self.ask.isCancelled()) {
            // The first request initiates the transfer. All later requests
            // only wait for the same id, even across a daemon restart.
            var query: shared.json_raw.RawBuilder = .{};
            defer query.deinit(a);
            try query.appendRaw(a, params[0 .. params.len - 1]);
            var first = false;
            try query.fieldString(a, &first, "WaitSlice", if (started) &key else "");
            try query.endObject(a);
            const body = try self.callDaemon("browser.call_tool", query.bytes(), 10_000);
            if (!std.mem.startsWith(u8, body, "{\"handoff_pending\":")) return body;
            defer a.free(body);
            const pending = try std.json.parseFromSlice(struct { handoff_pending: []const u8 }, a, body, .{});
            defer pending.deinit();
            if (pending.value.handoff_pending.len != key.len) return error.InvalidHandoff;
            @memcpy(&key, pending.value.handoff_pending);
            started = true;
            // Pi and other MCP clients refresh the request timer on progress.
            // Report once early and then every ten two-second waits.
            if (ticks % 10 == 0 and !self.ask.isCancelled()) {
                if (self.progress_writer) |writer| if (token) |t| {
                    const msg = try std.json.Stringify.valueAlloc(a, .{
                        .jsonrpc = "2.0",
                        .method = "notifications/progress",
                        .params = .{ .progressToken = t, .progress = ticks + 1, .message = "Waiting for the user to return browser control in Kephal." },
                    }, .{});
                    defer a.free(msg);
                    try writeLine(writer, msg);
                };
            }
            ticks += 1;
        }
        return error.Canceled;
    }

    /// Handle a single JSON-RPC 2.0 MCP line and return optional JSON response line (null for notifications).
    pub fn handleJsonRpcLine(self: *Bridge, line: []const u8) !?[]u8 {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return null;

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch {
            return try self.allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}");
        };
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;
        const method_val = obj.get("method") orelse return null;
        if (method_val != .string) return null;
        const method = method_val.string;

        // Notifications omit "id" and expect no reply.
        // Go mcp-go cancels the request context; the ask_user tool then
        // calls tool.ask_user_cancel. Notifications get no reply.
        if (std.mem.eql(u8, method, "notifications/cancelled")) {
            self.cancelRequest(obj.get("params"));
            return null;
        }
        const id_val = obj.get("id") orelse return null;

        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.allocator);

        var first = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &first, "jsonrpc", "2.0");
        try rb.fieldKey(self.allocator, &first, "id");
        try writeJsonValue(self.allocator, &rb, id_val);

        if (std.mem.eql(u8, method, "initialize")) {
            try rb.fieldKey(self.allocator, &first, "result");
            var rf = true;
            try rb.beginObject(self.allocator);
            try rb.fieldString(self.allocator, &rf, "protocolVersion", "2025-03-26");
            try rb.fieldRaw(self.allocator, &rf, "capabilities", "{\"tools\":{}}");
            try rb.fieldKey(self.allocator, &rf, "serverInfo");
            var sf = true;
            try rb.beginObject(self.allocator);
            try rb.fieldString(self.allocator, &sf, "name", self.mode.serverName());
            try rb.fieldString(self.allocator, &sf, "version", build_info.version);
            try rb.endObject(self.allocator);
            const mode_instructions: []const u8 = switch (self.mode) {
                .workspace => workspace_instructions,
                .browser => browser_instructions,
                .computer => computer_instructions,
            };
            try rb.fieldString(self.allocator, &rf, "instructions", mode_instructions);
            try rb.endObject(self.allocator);
        } else if (std.mem.eql(u8, method, "ping")) {
            try rb.fieldRaw(self.allocator, &first, "result", "{}");
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try rb.fieldKey(self.allocator, &first, "result");
            try rb.appendRaw(self.allocator, "{\"tools\":[");
            var tf = true;
            for (toolsForMode(self.mode)) |tool| {
                if (!self.toolVisible(tool.name)) continue;
                if (!tf) try rb.appendByte(self.allocator, ',') else tf = false;
                var of = true;
                try rb.beginObject(self.allocator);
                try rb.fieldString(self.allocator, &of, "name", tool.name);
                const desc = if (std.mem.eql(u8, tool.name, "dag_node_result") and self.dag.ports_note.len > 0)
                    try std.mem.concat(self.allocator, u8, &.{ tool.description, self.dag.ports_note })
                else
                    null;
                defer if (desc) |s| self.allocator.free(s);
                try rb.fieldString(self.allocator, &of, "description", desc orelse tool.description);
                try rb.fieldRaw(self.allocator, &of, "inputSchema", tool.input_schema);
                if (tool.read_only) {
                    try rb.fieldRaw(self.allocator, &of, "annotations", "{\"readOnlyHint\":true}");
                }
                try rb.endObject(self.allocator);
            }
            try rb.appendRaw(self.allocator, "]}");
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const params_obj = if (obj.get("params")) |pv| (if (pv == .object) pv.object else null) else null;
            const tool_name = if (params_obj) |po| (if (po.get("name")) |nv| (if (nv == .string) nv.string else "") else "") else "";
            const spec = if (self.toolVisible(tool_name)) findTool(self.mode, tool_name) else null;
            if (spec == null) {
                try rb.fieldRaw(self.allocator, &first, "error", "{\"code\":-32602,\"message\":\"unknown tool\"}");
            } else {
                // Inject session Token & ThreadID alongside tool arguments.
                var pbuf: shared.json_raw.RawBuilder = .{};
                defer pbuf.deinit(self.allocator);
                var pf = true;
                try pbuf.beginObject(self.allocator);
                try pbuf.fieldString(self.allocator, &pf, "Token", self.token);
                if (self.thread_id.len > 0) try pbuf.fieldString(self.allocator, &pf, "ThreadID", self.thread_id);
                const workspace_call = std.mem.startsWith(u8, spec.?.ipc_method, "agenticfs.");
                const delegation = std.mem.eql(u8, spec.?.ipc_method, "tool.subagent_start") or std.mem.eql(u8, spec.?.ipc_method, "tool.subagent_followup");
                if (workspace_call or delegation) try pbuf.fieldString(self.allocator, &pf, "WorkspaceToken", self.workspace_token);
                if (workspace_call) {
                    const op = try @import("../agenticfs/path.zig").signature(self.allocator, .{ self.bridge_id, self.thread_id, id_val });
                    defer self.allocator.free(op);
                    try pbuf.fieldString(self.allocator, &pf, "RequestID", op);
                    try pbuf.fieldBool(self.allocator, &pf, "FromAgent", true);
                }
                const browser_index = self.mode == .browser and std.mem.eql(u8, tool_name, "list_tools");
                const browser_wait = std.mem.eql(u8, spec.?.ipc_method, "browser.call_tool") and isBrowserWait(params_obj.?);
                if (browser_index) try pbuf.fieldBool(self.allocator, &pf, "compact", true);
                // Both questions and foreground approvals can wait on an interactive card.
                const is_ask = std.mem.eql(u8, spec.?.name, "ask_user") or
                    (is_macos and std.mem.eql(u8, spec.?.ipc_method, "computer.call_tool"));
                // Without a random ID the daemon picks one; the call then
                // cannot be cancelled.
                const ask_id: ?[32]u8 = if (is_ask) randomAskId() else null;
                if (ask_id) |*aid| try pbuf.fieldString(self.allocator, &pf, "AskID", aid);
                if (params_obj) |po| {
                    if (po.get("arguments")) |args_val| {
                        if (args_val == .object) {
                            var it = args_val.object.iterator();
                            while (it.next()) |kv| {
                                // Keep bridge-owned fields out of the caller's arguments.
                                if (std.mem.eql(u8, kv.key_ptr.*, "Token") or std.mem.eql(u8, kv.key_ptr.*, "ThreadID")) continue;
                                if ((workspace_call or delegation) and std.mem.eql(u8, kv.key_ptr.*, "WorkspaceToken")) continue;
                                if (workspace_call and (std.mem.eql(u8, kv.key_ptr.*, "RequestID") or std.mem.eql(u8, kv.key_ptr.*, "ProjectID") or std.mem.eql(u8, kv.key_ptr.*, "FromAgent") or std.mem.eql(u8, kv.key_ptr.*, "exclusive"))) continue;
                                if (browser_index and std.mem.eql(u8, kv.key_ptr.*, "compact")) continue;
                                if (self.mode == .browser and std.mem.eql(u8, kv.key_ptr.*, "WaitSlice")) continue;
                                if (is_ask and std.mem.eql(u8, kv.key_ptr.*, "AskID")) continue;
                                try pbuf.fieldKey(self.allocator, &pf, kv.key_ptr.*);
                                try writeJsonValue(self.allocator, &pbuf, kv.value_ptr.*);
                            }
                        }
                    }
                }
                try pbuf.endObject(self.allocator);

                if (ask_id) |aid| self.ask.begin(id_val, aid);
                const call_res = if (browser_wait)
                    self.waitForControl(pbuf.bytes(), progressToken(params_obj.?))
                else
                    self.callDaemon(spec.?.ipc_method, pbuf.bytes(), spec.?.timeout_ms);
                // MCP: a request that the client cancelled gets no reply.
                if ((ask_id != null and self.ask.end()) or (browser_wait and self.ask.isCancelled())) {
                    if (call_res) |body| self.allocator.free(body) else |_| {}
                    return null;
                }
                if (call_res) |body| {
                    defer self.allocator.free(body);
                    try rb.fieldKey(self.allocator, &first, "result");
                    var rf = true;
                    try rb.beginObject(self.allocator);
                    if (responseIsToolError(body)) {
                        try rb.fieldBool(self.allocator, &rf, "isError", true);
                    }
                    try rb.fieldKey(self.allocator, &rf, "content");
                    if (self.mode != .browser or !try appendBrowserImage(self.allocator, &rb, body)) {
                        try rb.appendRaw(self.allocator, "[{\"type\":\"text\",\"text\":");
                        try rb.appendQuoted(self.allocator, body);
                        try rb.appendRaw(self.allocator, "}]");
                    }
                    try rb.endObject(self.allocator);
                } else |err| {
                    const err_text = try std.fmt.allocPrint(self.allocator, "{{\"ok\":false,\"errorCode\":\"IPC_ERROR\",\"message\":\"{s}\"}}", .{@errorName(err)});
                    defer self.allocator.free(err_text);
                    try rb.fieldKey(self.allocator, &first, "result");
                    var rf = true;
                    try rb.beginObject(self.allocator);
                    try rb.fieldBool(self.allocator, &rf, "isError", true);
                    try rb.fieldKey(self.allocator, &rf, "content");
                    try rb.appendRaw(self.allocator, "[{\"type\":\"text\",\"text\":");
                    try rb.appendQuoted(self.allocator, err_text);
                    try rb.appendRaw(self.allocator, "}]");
                    try rb.endObject(self.allocator);
                }
            }
        } else {
            try rb.fieldRaw(self.allocator, &first, "error", "{\"code\":-32601,\"message\":\"method not found\"}");
        }

        try rb.endObject(self.allocator);
        return try self.allocator.dupe(u8, rb.bytes());
    }
};

/// DAG node tool context (Go app.DAGNodeToolContext) as the bridge keeps it.
const DagContext = struct {
    loaded: bool = false,
    bound: bool = false,
    allow_subagents: bool = false,
    allow_ask_user: bool = false,
    /// " Valid output ports: a, b." for the dag_node_result description, or "". Owned.
    ports_note: []u8 = &.{},
};

/// Go addSubagentTools: the tools a DAG node gets only with allow_subagents.
const subagent_tool_names = [_][]const u8{ "list_agents", "delegate_task", "subagent_wait", "subagent_status", "subagent_followup", "subagent_cancel", "subagent_close" };

/// Keep the daemon's JSON contract intact. MCP clients need an actual image
/// block; sending base64 as tool text gets clipped by the client's text budget.
fn appendBrowserImage(a: Allocator, rb: *shared.json_raw.RawBuilder, body: []const u8) !bool {
    if (std.mem.indexOf(u8, body, "\"png_b64\":") == null) return false;
    if (!std.mem.startsWith(u8, body, "{\"ok\":true,\"tool\":\"browser_") and
        !std.mem.startsWith(u8, body, "{\"ok\":false,\"tool\":\"browser_")) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return false;
    defer parsed.deinit();
    const result = &parsed.value.object;
    const shot = if (result.getPtr("observation")) |obs| blk: {
        if (obs.* != .object) return false;
        const img = obs.object.getPtr("image") orelse return false;
        if (img.* != .object) return false;
        break :blk &img.object;
    } else result;
    const data = shot.get("png_b64") orelse return false;
    if (data != .string or data.string.len == 0) return false;
    _ = shot.orderedRemove("png_b64");
    const metadata = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
    defer a.free(metadata);
    try rb.appendRaw(a, "[{\"type\":\"text\",\"text\":");
    try rb.appendQuoted(a, metadata);
    try rb.appendRaw(a, "},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":");
    try rb.appendQuoted(a, data.string);
    try rb.appendRaw(a, "}]");
    return true;
}

fn responseIsToolError(body: []const u8) bool {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    return std.mem.startsWith(u8, trimmed, "{\"ok\":false,") or
        std.mem.startsWith(u8, trimmed, "{\"ok\":false}");
}

fn findTool(mode: Mode, name: []const u8) ?ToolSpec {
    for (toolsForMode(mode)) |t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

fn writeJsonValue(a: Allocator, rb: *shared.json_raw.RawBuilder, val: std.json.Value) !void {
    const s = try std.json.Stringify.valueAlloc(a, val, .{});
    defer a.free(s);
    try rb.appendRaw(a, s);
}

/// Serve MCP JSON-RPC 2.0 over stdin/stdout until EOF. This thread reads
/// stdin. A worker thread handles the requests in order and writes the
/// replies. This thread handles notifications/cancelled at once, so it can
/// cancel the ask_user call that the worker waits on (Go mcp-go cancels the
/// request context). At EOF the client is gone: a waiting ask_user call is
/// cancelled, then the worker ends after the queued requests.
// Preserve submission order for a tab. A slow renderer must not block every
// other tab or a session status request behind a long wait. Only create the
// extra connections/threads on demand, with a small bound per MCP session.
const browser_workers = 6;
const handoff_worker = browser_workers + 1;

fn isBrowserWait(params: std.json.ObjectMap) bool {
    const args = params.get("arguments") orelse return false;
    if (args != .object) return false;
    const name = args.object.get("name") orelse return false;
    return name == .string and browser_catalog.waitsForUser(name.string);
}

fn progressToken(params: std.json.ObjectMap) ?std.json.Value {
    const meta = params.get("_meta") orelse return null;
    if (meta != .object) return null;
    const token = meta.object.get("progressToken") orelse return null;
    return if (token == .integer or token == .string) token else null;
}

fn workerIndex(a: Allocator, mode: Mode, line: []const u8) usize {
    if (mode != .browser) return 0;
    const Call = struct {
        method: []const u8,
        params: struct {
            name: []const u8,
            arguments: struct { name: []const u8 = "", args: struct { tab_id: u64 = 0 } = .{} },
        },
    };
    const request = std.json.parseFromSlice(Call, a, line, .{ .ignore_unknown_fields = true }) catch return 0;
    defer request.deinit();
    const call = request.value;
    if (!std.mem.eql(u8, call.method, "tools/call") or !std.mem.eql(u8, call.params.name, "call_tool")) return 0;
    // Keep same-tab requests off this queue so a click during a handoff is
    // rejected now and cannot be replayed after the user's return.
    if (browser_catalog.waitsForUser(call.params.arguments.name)) return handoff_worker;
    const tab_id = call.params.arguments.args.tab_id;
    if (tab_id == 0) return 0;
    return 1 + @as(usize, @intCast(tab_id % browser_workers));
}

const StdioWorker = struct {
    bridge: Bridge,
    queue: LineQueue,
    thread: ?std.Thread = null,
};

pub fn serveStdio(a: Allocator, mode: Mode, data_dir: []const u8, token: []const u8, thread_id: []const u8) !void {
    if (token.len < 40 or token.len > 128) return error.MissingSessionGrant;
    const workspace_token = if (std.c.getenv("KEPHAL_WORKSPACE_BINDING")) |v| std.mem.span(v) else "";
    const bridge_id = randomAskId() orelse return error.MissingSessionGrant;
    var workers: [handoff_worker + 1]StdioWorker = undefined;
    var writer_mu: std.Io.Mutex = .init;
    for (&workers) |*worker| worker.* = .{
        .bridge = .{ .allocator = a, .mode = mode, .data_dir = data_dir, .token = token, .thread_id = thread_id, .workspace_token = workspace_token, .bridge_id = &bridge_id },
        .queue = .{ .a = a },
    };
    const cancel = if (mode == .browser) &workers[handoff_worker].bridge else &workers[0].bridge;
    workers[handoff_worker].bridge.progress_writer = &writer_mu;
    defer {
        cancel.cancelRequest(null);
        for (&workers) |*worker| worker.queue.close();
        for (&workers) |*worker| {
            if (worker.thread) |th| th.join();
            worker.queue.deinit();
            worker.bridge.deinit();
        }
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    const stdin_file = std.Io.File.stdin();
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);
    var chunk: [4096]u8 = undefined;

    while (true) {
        const n = stdin_file.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) break;
        const data = chunk[0..n];
        var start: usize = 0;
        for (data, 0..) |c, i| {
            if (c == '\n') {
                try line_buf.appendSlice(a, data[start..i]);
                if (!cancel.handleCancelLine(line_buf.items)) {
                    const index = workerIndex(a, mode, line_buf.items);
                    const worker = &workers[index];
                    if (index == handoff_worker and !try reserveWait(&worker.bridge, line_buf.items, &writer_mu)) {
                        line_buf.clearRetainingCapacity();
                        start = i + 1;
                        continue;
                    }
                    if (worker.thread == null) {
                        worker.thread = try std.Thread.spawn(shared.worker_thread, serveQueue, .{ &worker.bridge, &worker.queue, &writer_mu });
                    }
                    try worker.queue.push(line_buf.items);
                }
                line_buf.clearRetainingCapacity();
                start = i + 1;
            }
        }
        if (start < data.len) try line_buf.appendSlice(a, data[start..]);
    }
}

/// Reserve on the reader before enqueuing. Immediate cancellation and EOF
/// therefore reach even a worker that has not yet started executing the call.
fn reserveWait(bridge: *Bridge, line: []const u8, writer_mu: *std.Io.Mutex) !bool {
    const a = bridge.allocator;
    const request = std.json.parseFromSlice(struct { id: std.json.Value }, a, line, .{ .ignore_unknown_fields = true }) catch return false;
    defer request.deinit();
    const id = request.value.id;
    if (bridge.ask.tryBegin(id, @splat(0))) return true;
    const body =
        \\{"ok":false,"errorCode":"HANDOFF_WAIT_ACTIVE","message":"A browser control wait is already active. Wait for its result."}
    ;
    const reply = try std.json.Stringify.valueAlloc(a, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = .{ .isError = true, .content = .{.{ .type = "text", .text = body }} },
    }, .{});
    defer a.free(reply);
    try writeLine(writer_mu, reply);
    return false;
}

/// Keep full JSON lines intact even when PNGs span multiple pipe writes.
fn writeLine(writer_mu: *std.Io.Mutex, line: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const stdout_file = std.Io.File.stdout();
    writer_mu.lockUncancelable(io);
    defer writer_mu.unlock(io);
    try stdout_file.writeStreamingAll(io, line);
    try stdout_file.writeStreamingAll(io, "\n");
}

fn serveQueue(bridge: *Bridge, queue: *LineQueue, writer_mu: *std.Io.Mutex) void {
    while (queue.pop()) |line| {
        defer queue.a.free(line);
        const result = bridge.handleJsonRpcLine(line) catch null;
        if (bridge.progress_writer != null and bridge.ask.end()) {
            if (result) |resp| bridge.allocator.free(resp);
            continue;
        }
        const resp = result orelse continue;
        defer bridge.allocator.free(resp);
        writeLine(writer_mu, resp) catch {};
    }
}

test "browser MCP handoff wait has its own cancellable queue even for calls with no args" {
    const a = std.testing.allocator;
    const line =
        \\{"id":"user","method":"tools/call","params":{"name":"call_tool","arguments":{"name":"browser_handoff","args":{"tab_id":1,"reason":"Sign in"}}}}
    ;
    const recovery =
        \\{"id":4,"method":"tools/call","params":{"name":"call_tool","arguments":{"name":"browser_wait_for_control"}}}
    ;
    try std.testing.expectEqual(handoff_worker, workerIndex(a, .browser, line));
    try std.testing.expectEqual(handoff_worker, workerIndex(a, .browser, recovery));
    var b = Bridge{ .allocator = a, .mode = .browser, .data_dir = "", .thread_id = "one", .token = "" };
    defer b.deinit();
    var mu: std.Io.Mutex = .init;
    try std.testing.expect(try reserveWait(&b, line, &mu));
    try std.testing.expect(b.handleCancelLine(
        \\{"method":"notifications/cancelled","params":{"requestId":"other"}}
    ));
    try std.testing.expect(!b.ask.isCancelled());
    try std.testing.expect(b.handleCancelLine(
        \\{"method":"notifications/cancelled","params":{"requestId":"user"}}
    ));
    try std.testing.expect((try b.handleJsonRpcLine(line)) == null);
    try std.testing.expect(b.ask.end());
    try std.testing.expect(try reserveWait(&b, recovery, &mu));
    b.cancelRequest(null);
    try std.testing.expect(b.ask.end());
}

test "browser MCP worker assignment preserves per-tab order and isolates status and other bridges" {
    const a = std.testing.allocator;
    const click =
        \\{"method":"tools/call","params":{"name":"call_tool","arguments":{"name":"browser_click","args":{"tab_id":1,"ref":"e1"}}}}
    ;
    const read =
        \\{"method":"tools/call","params":{"name":"call_tool","arguments":{"name":"browser_snapshot","args":{"tab_id":1}}}}
    ;
    const second =
        \\{"method":"tools/call","params":{"name":"call_tool","arguments":{"name":"browser_snapshot","args":{"tab_id":2}}}}
    ;
    const status =
        \\{"method":"tools/call","params":{"name":"call_tool","arguments":{"name":"browser_status","args":{}}}}
    ;
    const one = workerIndex(a, .browser, click);
    try std.testing.expect(one > 0 and one <= browser_workers);
    try std.testing.expectEqual(one, workerIndex(a, .browser, read));
    try std.testing.expect(one != workerIndex(a, .browser, second));
    try std.testing.expectEqual(0, workerIndex(a, .browser, status));
    try std.testing.expectEqual(0, workerIndex(a, .workspace, read));
    try std.testing.expectEqual(0, workerIndex(a, .computer, click));
    try std.testing.expectEqual(0, workerIndex(a, .browser, "invalid"));
}

/// Lines from stdin for the serveStdio worker, oldest first.
const LineQueue = struct {
    a: Allocator,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    lines: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    closed: bool = false,

    fn push(q: *LineQueue, line: []const u8) !void {
        const owned = try q.a.dupe(u8, line);
        errdefer q.a.free(owned);
        const io = std.Io.Threaded.global_single_threaded.io();
        q.mu.lockUncancelable(io);
        defer q.mu.unlock(io);
        try q.lines.append(q.a, owned);
        q.cv.signal(io);
    }

    /// No more lines come. pop returns null when the queue is empty.
    fn close(q: *LineQueue) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        q.mu.lockUncancelable(io);
        defer q.mu.unlock(io);
        q.closed = true;
        q.cv.broadcast(io);
    }

    /// The next line (the caller frees it with q.a), or null after close.
    fn pop(q: *LineQueue) ?[]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        q.mu.lockUncancelable(io);
        defer q.mu.unlock(io);
        while (true) {
            if (q.head < q.lines.items.len) {
                const line = q.lines.items[q.head];
                q.head += 1;
                if (q.head == q.lines.items.len) {
                    q.lines.clearRetainingCapacity();
                    q.head = 0;
                }
                return line;
            }
            if (q.closed) return null;
            q.cv.waitUncancelable(io, &q.mu);
        }
    }

    fn deinit(q: *LineQueue) void {
        for (q.lines.items[q.head..]) |line| q.a.free(line);
        q.lines.deinit(q.a);
    }
};

/// The interactive tools/call that waits now. The worker handles one request at
/// a time, so one slot is enough. `request_id` is the JSON text of the MCP
/// request id.
const AskFlight = struct {
    mu: std.Io.Mutex = .init,
    active: bool = false,
    cancelled: bool = false,
    request_id: [64]u8 = undefined,
    request_id_len: usize = 0,
    ask_id: [32]u8 = undefined,

    fn begin(self: *AskFlight, request_id: std.json.Value, ask_id: [32]u8) void {
        const started = self.tryBegin(request_id, ask_id);
        std.debug.assert(started);
    }

    fn tryBegin(self: *AskFlight, request_id: std.json.Value, ask_id: [32]u8) bool {
        var buf: [64]u8 = undefined;
        const text = idText(&buf, request_id);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.active) return false;
        self.active = true;
        self.cancelled = false;
        self.ask_id = ask_id;
        @memcpy(self.request_id[0..text.len], text);
        self.request_id_len = text.len;
        return true;
    }

    fn isCancelled(self: *AskFlight) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.active and self.cancelled;
    }

    /// Ends the call. True when the client cancelled it.
    fn end(self: *AskFlight) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.active = false;
        return self.cancelled;
    }

    /// Marks the call cancelled when `request_id` names it (null: any call)
    /// and returns its ask ID. Null when no call matches or it is already
    /// cancelled.
    fn cancel(self: *AskFlight, request_id: ?std.json.Value) ?[32]u8 {
        var buf: [64]u8 = undefined;
        const text: ?[]const u8 = if (request_id) |v| idText(&buf, v) else null;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (!self.active or self.cancelled) return null;
        if (text) |t| {
            if (t.len == 0 or !std.mem.eql(u8, t, self.request_id[0..self.request_id_len])) return null;
        }
        self.cancelled = true;
        return self.ask_id;
    }
};

/// The JSON text of an MCP request id (number or string), or "" when it is
/// longer than `buf`.
fn idText(buf: *[64]u8, v: std.json.Value) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    std.json.Stringify.value(v, .{}, &w) catch return "";
    return w.buffered();
}

/// A random ask ID (32 lowercase hex digits), or null without a random source.
fn randomAskId() ?[32]u8 {
    var raw: [16]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().randomSecure(&raw) catch return null;
    return std.fmt.bytesToHex(raw, .lower);
}

test "MCP bridge handles initialize, ping, tools/list, and tools/call over persistent v2 IPC" {
    const a = std.testing.allocator;
    const dir = @import("../test_tmp.zig").path("mcp-bridge-unit-test");
    var ln = try shared.transport.Listener.bind(a, dir);
    defer ln.close();

    const MockDaemon = struct {
        fn run(alloc: Allocator, listener: *shared.transport.Listener) void {
            var conn = listener.accept() catch return;
            defer conn.close(alloc);
            const sniff = conn.sniffPrefix() catch return;
            if (sniff.version != .v2) return;
            var first4: ?[4]u8 = sniff.first4;
            // Serve requests until the bridge closes the connection.
            while (true) {
                const f = conn.readV2FrameWithPrefix(alloc, first4) catch return;
                first4 = null;
                const req = shared.frame.V2Request.decode(f.body) catch return;
                const resp = if (std.mem.eql(u8, req.method, "tool.thread_list"))
                    "{\"threads\":[{\"id\":\"t1\"}]}"
                else if (std.mem.eql(u8, req.method, "tool.dag_node_context"))
                    "{\"bound\":true,\"dag_run_id\":\"r1\",\"node_id\":\"n1\",\"attempt\":1,\"outputs\":[\"pass\",\"fail\"],\"allow_subagents\":false,\"allow_ask_user\":true}"
                else
                    "{}";
                conn.writeV2Frame(alloc, .{ .kind = .res_ok, .codec = .json, .stream_id = f.header.stream_id, .body_len = 0 }, resp) catch return;
            }
        }
    };

    const t = try std.Thread.spawn(.{}, MockDaemon.run, .{ a, &ln });

    {
        var bridge: Bridge = .{
            .allocator = a,
            .mode = .workspace,
            .data_dir = dir,
            .token = "012345678901234567890123456789012345678901234",
            .thread_id = "t1",
        };
        defer bridge.deinit();

        const init_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
        defer a.free(init_resp);
        try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"protocolVersion\"") != null);

        const list_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
        defer a.free(list_resp);
        // A DAG node session: dag_node_result names the ports; subagents stay hidden
        // because the node does not allow them; ask_user stays because it does.
        try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"dag_node_result\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, list_resp, "Valid output ports: pass, fail.") != null);
        try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"ask_user\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"delegate_task\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"workspace_new\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"subagent_wait\"") == null);

        const hidden_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"delegate_task\",\"arguments\":{}}}")).?;
        defer a.free(hidden_resp);
        try std.testing.expect(std.mem.indexOf(u8, hidden_resp, "unknown tool") != null);

        const call_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"thread_list\",\"arguments\":{}}}")).?;
        defer a.free(call_resp);
        try std.testing.expect(std.mem.indexOf(u8, call_resp, "t1") != null);

        // Notification produces null reply
        try std.testing.expectEqual(@as(?[]u8, null), try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"));
    }
    t.join();
}

test "MCP flow tools pass the possible_timeout attention through and confirm it" {
    const a = std.testing.allocator;
    const dir = @import("../test_tmp.zig").path("mcp-bridge-attention-test");
    var ln = try shared.transport.Listener.bind(a, dir);
    defer ln.close();

    const MockDaemon = struct {
        var confirm_params: [512]u8 = undefined;
        var confirm_len: usize = 0;
        fn run(alloc: Allocator, listener: *shared.transport.Listener) void {
            var conn = listener.accept() catch return;
            defer conn.close(alloc);
            // 3 requests: tool.dag_node_context (thread t1), dag.run.wait, dag.node.confirm_timeout.
            var served: usize = 0;
            while (served < 3) : (served += 1) {
                const sniff = conn.sniffPrefix() catch return;
                if (sniff.version != .v2) return;
                const f = conn.readV2FrameWithPrefix(alloc, sniff.first4) catch return;
                const req = shared.frame.V2Request.decode(f.body) catch return;
                const resp = if (std.mem.eql(u8, req.method, "dag.run.wait"))
                    "{\"attention\":{\"kind\":\"possible_timeout\",\"node_id\":\"a\",\"attempt\":1,\"elapsed_sec\":1801,\"soft_timeout_sec\":1800,\"hint\":\"Confirm with flow_confirm_timeout\"},\"run\":{\"id\":\"r1\",\"state\":\"running\"}}"
                else if (std.mem.eql(u8, req.method, "dag.node.confirm_timeout")) blk: {
                    confirm_len = @min(req.params.len, confirm_params.len);
                    @memcpy(confirm_params[0..confirm_len], req.params[0..confirm_len]);
                    break :blk "{\"run\":{\"id\":\"r1\",\"state\":\"running\"}}";
                } else "{}";
                conn.writeV2Frame(alloc, .{ .kind = .res_ok, .codec = .json, .stream_id = f.header.stream_id, .body_len = 0 }, resp) catch return;
            }
        }
    };
    const t = try std.Thread.spawn(.{}, MockDaemon.run, .{ a, &ln });
    {
        var bridge: Bridge = .{ .allocator = a, .mode = .workspace, .data_dir = dir, .token = "012345678901234567890123456789012345678901234", .thread_id = "t1" };
        defer bridge.deinit();
        const list = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
        defer a.free(list);
        try std.testing.expect(std.mem.indexOf(u8, list, "\"flow_confirm_timeout\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, list, "possible_timeout") != null);
        const wait = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"flow_wait\",\"arguments\":{\"run_id\":\"r1\"}}}")).?;
        defer a.free(wait);
        try std.testing.expect(std.mem.indexOf(u8, wait, "possible_timeout") != null);
        try std.testing.expect(std.mem.indexOf(u8, wait, "flow_confirm_timeout") != null);
        const conf = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"flow_confirm_timeout\",\"arguments\":{\"run_id\":\"r1\",\"node_id\":\"a\",\"action\":\"continue\"}}}")).?;
        defer a.free(conf);
        try std.testing.expect(std.mem.indexOf(u8, conf, "isError") == null);
    }
    t.join();
    const sent = MockDaemon.confirm_params[0..MockDaemon.confirm_len];
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"action\":\"continue\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"node_id\":\"a\"") != null);
}

test "MCP bridge outside a DAG node hides dag_node_result and keeps ask_user and subagents" {
    const a = std.testing.allocator;
    // No ThreadID: the bridge does not ask the daemon and treats the session as unbound.
    var bridge: Bridge = .{
        .allocator = a,
        .mode = .workspace,
        .data_dir = "/nonexistent-kephal-bridge-test",
        .token = "012345678901234567890123456789012345678901234",
        .thread_id = "",
    };
    defer bridge.deinit();
    const list_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer a.free(list_resp);
    try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"dag_node_result\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"ask_user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"delegate_task\"") != null);
    const call_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"dag_node_result\",\"arguments\":{}}}")).?;
    defer a.free(call_resp);
    try std.testing.expect(std.mem.indexOf(u8, call_resp, "unknown tool") != null);
}

test "MCP ask_user schema defines items on questions and options and advertises readOnlyHint" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{
        .allocator = a,
        .mode = .workspace,
        .data_dir = "/nonexistent-kephal-ask-schema-test",
        .token = "012345678901234567890123456789012345678901234",
        .thread_id = "",
    };
    defer bridge.deinit();

    const init_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
    defer a.free(init_resp);
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "ask_user") != null);

    const list_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    defer a.free(list_resp);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, list_resp, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("result").?.object.get("tools").?.array.items;
    var found = false;
    for (tools) |tool| {
        if (!std.mem.eql(u8, tool.object.get("name").?.string, "ask_user")) continue;
        found = true;
        const ann = tool.object.get("annotations").?.object;
        try std.testing.expect(ann.get("readOnlyHint").?.bool);
        const schema = tool.object.get("inputSchema").?.object;
        const q_items = schema.get("properties").?.object.get("questions").?.object.get("items").?.object;
        const opt_items = q_items.get("properties").?.object.get("options").?.object.get("items").?.object;
        try std.testing.expectEqualStrings("object", opt_items.get("type").?.string);
        try std.testing.expect(opt_items.get("properties").?.object.get("label") != null);
        break;
    }
    try std.testing.expect(found);
}

test "MCP lost click reply does not replay through v1" {
    if (!is_macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = @import("../test_tmp.zig").path("mcp-lost-click");
    var ln = try shared.transport.Listener.bind(a, dir);
    const DropReply = struct {
        fn run(listener: *shared.transport.Listener) void {
            var conn = listener.accept() catch return;
            defer conn.close(std.testing.allocator);
            defer listener.close();
            _ = conn.readV2Frame(std.testing.allocator) catch return;
        }
    };
    const server = try std.Thread.spawn(.{}, DropReply.run, .{&ln});
    defer server.join();
    var bridge: Bridge = .{ .allocator = a, .mode = .computer, .data_dir = dir, .token = "0123456789012345678901234567890123456789", .thread_id = "test-click" };
    defer bridge.deinit();
    const reply = (try bridge.handleJsonRpcLine(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"call_tool","arguments":{"name":"click","args":{"pid":123,"window_id":1,"x":30,"y":40}}}}
    )).?;
    defer a.free(reply);
    try std.testing.expect(bridge.prefer_v2);
    try std.testing.expect(std.mem.indexOf(u8, reply, "ACTION_OUTCOME_UNKNOWN") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"isError\":true") != null);
}

test "MCP computer and browser bridges emit initialize instructions and enum tool schemas" {
    const a = std.testing.allocator;
    {
        var comp: Bridge = .{
            .allocator = a,
            .mode = .computer,
            .data_dir = "/nonexistent-kephal-comp-schema-test",
            .token = "012345678901234567890123456789012345678901234",
            .thread_id = "",
        };
        defer comp.deinit();

        const init_resp = (try comp.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
        defer a.free(init_resp);
        try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"instructions\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, init_resp, "kephal_computer") != null);
        try std.testing.expect(std.mem.indexOf(u8, init_resp, "get_window_state") != null);
        try std.testing.expect(std.mem.indexOf(u8, init_resp, "agent_display") == null);

        const list_resp = (try comp.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
        defer a.free(list_resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, list_resp, .{});
        defer parsed.deinit();
        const tools = parsed.value.object.get("result").?.object.get("tools").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), tools.len);

        const list_schema = tools[0].object.get("inputSchema").?.object;
        const names_enum = list_schema.get("properties").?.object.get("names").?.object.get("items").?.object.get("enum").?.array.items;

        const call_schema = tools[1].object.get("inputSchema").?.object;
        const name_enum = call_schema.get("properties").?.object.get("name").?.object.get("enum").?.array.items;
        const catalog_json = try cua.listToolsSummaryJsonAlloc(a);
        defer a.free(catalog_json);
        const catalog = try std.json.parseFromSlice(std.json.Value, a, catalog_json, .{});
        defer catalog.deinit();
        const entries = catalog.value.array.items;
        try std.testing.expectEqual(entries.len, names_enum.len);
        try std.testing.expectEqual(entries.len, name_enum.len);
        for (entries, names_enum, name_enum) |entry, listed, callable| {
            try std.testing.expectEqualStrings(entry.object.get("name").?.string, listed.string);
            try std.testing.expectEqualStrings(listed.string, callable.string);
        }
        try std.testing.expect(std.mem.indexOf(u8, tools[0].object.get("description").?.string, "osascript") != null);
    }
    {
        var br: Bridge = .{
            .allocator = a,
            .mode = .browser,
            .data_dir = "/nonexistent-kephal-browser-schema-test",
            .token = "012345678901234567890123456789012345678901234",
            .thread_id = "",
        };
        defer br.deinit();

        const init_resp = (try br.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
        defer a.free(init_resp);
        try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"instructions\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, init_resp, "kephal_browser") != null);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, browser_tools[1].input_schema, .{});
        defer parsed.deinit();
        const names = parsed.value.object.get("properties").?.object.get("name").?.object.get("enum").?.array.items;
        try std.testing.expectEqual(browser_catalog.tools.len, names.len);
        for (names, browser_catalog.tools) |value, tool| try std.testing.expectEqualStrings(tool.name, value.string);
    }
}

test "browser screenshots are MCP image blocks with CSS metadata, not base64 text" {
    const a = std.testing.allocator;
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(a);
    try std.testing.expect(!try appendBrowserImage(a, &rb,
        \\{"ok":false,"tool":"browser_screenshot","errorCode":"TAB_NOT_FOUND"}
    ));
    try std.testing.expect(try appendBrowserImage(a, &rb,
        \\{"ok":true,"tool":"browser_screenshot","tab_id":22,"png_b64":"YWJj","css_width":400,"css_height":300,"pixel_width":800,"pixel_height":600}
    ));
    const parsed = try std.json.parseFromSlice(std.json.Value, a, rb.bytes(), .{});
    defer parsed.deinit();
    const blocks = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    const metadata = blocks[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, metadata, "YWJj") == null);
    try std.testing.expect(std.mem.indexOf(u8, metadata, "css_width") != null);
    try std.testing.expectEqualStrings("image", blocks[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("image/png", blocks[1].object.get("mimeType").?.string);
    try std.testing.expectEqualStrings("YWJj", blocks[1].object.get("data").?.string);
    var post: shared.json_raw.RawBuilder = .{};
    defer post.deinit(a);
    try std.testing.expect(try appendBrowserImage(a, &post,
        \\{"ok":true,"tool":"browser_batch","completed":3,"observation":{"image":{"css_width":800,"png_b64":"YWJj"}}}
    ));
    const sent = try std.json.parseFromSlice(std.json.Value, a, post.bytes(), .{});
    defer sent.deinit();
    const receipt = sent.value.array.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, receipt, "png_b64") == null);
    try std.testing.expect(std.mem.indexOf(u8, receipt, "\"completed\":3") != null);
    const blocked =
        \\{"ok":false,"tool":"browser_click","errorCode":"ELEMENT_OBSCURED","observation":{"image":{"css_width":800,"png_b64":"YWJj"}}}
    ;
    var failed: shared.json_raw.RawBuilder = .{};
    defer failed.deinit(a);
    try std.testing.expect(responseIsToolError(blocked));
    try std.testing.expect(try appendBrowserImage(a, &failed, blocked));
    try std.testing.expect(std.mem.indexOf(u8, failed.bytes(), "ELEMENT_OBSCURED") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed.bytes(), "png_b64") == null);
}
