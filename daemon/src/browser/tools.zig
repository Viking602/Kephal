//! One registry for progressive disclosure, MCP name enums and dispatch.
const std = @import("std");
const S = []const u8;

pub const Tool = struct { name: S, description: S, input_schema: S, read_only: bool = false };
const tab =
    \\"tab_id":{"type":"integer","minimum":1}
;
const target =
    \\,"ref":{"type":"string","description":"Opaque control ref from this tab's current document"}
;
const point = target ++
    \\,"x":{"type":"number"},"y":{"type":"number"}
;
const timeout =
    \\,"timeout_ms":{"type":"integer","minimum":0,"maximum":45000,"default":2000,"description":"Maximum wait per phase in milliseconds. All steps share a 50s deadline."}
;
const observe =
    \\,"observe":{"type":"object","additionalProperties":false,"description":"Read after an action, even if blocked by an overlay or a failed postcondition. Use {} for a short snapshot or {\"screenshot\":true,\"delay_ms\":200} for an image once motion settles. Only at the top level.","properties":{"screenshot":{"type":"boolean"},"delay_ms":{"type":"integer","minimum":0,"maximum":3000},"values":{"type":"boolean"},"links":{"type":"boolean"},"viewport_only":{"type":"boolean"},"active_only":{"type":"boolean","description":"Limit refs to checked, pressed or selected controls. Use text_limit:0 to confirm filters."},"role":{"type":"string","description":"Exact control role, e.g. option"},"name":{"type":"string"},"limit":{"type":"integer","minimum":0,"maximum":100,"default":40},"text_limit":{"type":"integer","minimum":0,"maximum":6000,"default":3000},"query":{"type":"string"},"selector":{"type":"string"}}}
;
const action = timeout ++ observe ++
    \\,"expect":{"type":"object","properties":{"name":{"type":"string","minLength":1},"role":{"type":"string"}},"required":["name"],"description":"Check an exact accessible name and optional role after dispatch. Never retries input."}
;
const page =
    \\,"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":0,"maximum":1000,"default":100}
;
const text =
    \\,"text":{"type":"string"},"interval_ms":{"type":"integer","minimum":0,"maximum":1000,"description":"Positive for key events on autocomplete inputs. Up to 256 printable characters, 40s total. Non-ASCII uses text insertion."},"submit":{"type":"boolean","description":"Press Enter once after input. Skip on lost focus or a mismatched fill."}
;
const label =
    \\,"role":{"type":"string","description":"Exact accessibility role"},"name":{"type":"string","description":"Exact accessible label"}
;

fn schema(comptime props: S, comptime required: S) S {
    return "{\"type\":\"object\",\"properties\":{" ++ props ++ "},\"required\":[" ++ required ++ "],\"additionalProperties\":false}";
}

fn inTab(comptime props: S) S {
    return schema(tab ++ props, "\"tab_id\"");
}

pub const workflow = "Open or reuse a tab, then snapshot. Filter by query or role/name. Confirm filters before ranking with active_only:true,text_limit:0. Use selector for a CSS subtree, extract for table rows with cells:true and ratings with labels:true. Use a row link_ref from links:true to open the exact destination. Prefer refs. Use fill to replace (interval_ms for key-driven suggestions), type to insert, inspect to read values/options, check to set checkboxes, select on native selects, press for keys. Batch known steps. For a brief enable window on an authorized action, use click(ref,timeout_ms:45000) directly. It waits and clicks once in the browser. Use observe:{} or observe:{screenshot:true,delay_ms:200} on actions to avoid a separate read. Refresh stale refs. Inspect before retrying any uncertain action. Screenshots are for visual content. For login or human verification, call browser_handoff and wait. Only the user can return control. Resume an interrupted wait with browser_wait_for_control. Snapshot the returned tab_id before continuing. On BROWSER_TASK_STOPPED, stop all browser use without retrying and continue other work.";

pub const tools = [_]Tool{
    .{ .name = "browser_status", .description = "Show ownership, UTC time, engine, session tabs, popups, prompts and downloads. Tab details are hidden during human control.", .input_schema = schema("", ""), .read_only = true },
    .{ .name = "browser_handoff", .description = "Give the user all browser tabs in this session, reveal tab_id and wait until they explicitly return control. For sign-in, MFA or a manual step. Explain what to do without requesting secrets. Use a fresh snapshot of the returned tab_id, which may differ.", .input_schema = schema(tab ++
        \\,"reason":{"type":"string","minLength":1,"maxLength":256,"description":"A short, single-line instruction for the user in their language. Keep credentials and codes on the site."}
    , "\"tab_id\",\"reason\"") },
    .{ .name = "browser_wait_for_control", .description = "Resume an interrupted browser_handoff wait in this session. Blocks until the user explicitly returns control. Recovers their last returned tab_id if they have just finished.", .input_schema = schema("", ""), .read_only = true },
    .{ .name = "browser_attachments", .description = "List the current request's managed file attachments by id and name. Host paths are unavailable.", .input_schema = schema("", ""), .read_only = true },
    .{ .name = "browser_upload", .description = "Only with user authorization, attach one current-request file to a unique file input in the main document. The site may upload immediately. Requires exact page origin and attachment id. Never accepts a path.", .input_schema = schema(tab ++
        \\,"origin":{"type":"string","description":"Exact HTTP(S) scheme://host[:port] without path"},"attachment_id":{"type":"string"},"selector":{"type":"string","default":"input[type=file]","maxLength":1024},"picker_id":{"type":"integer","minimum":1,"description":"If a file picker is open, pass its id from status. It is dismissed before attaching to the specified main document input."}
    , "\"tab_id\",\"origin\",\"attachment_id\"") },
    .{ .name = "browser_open", .description = "Open a new session tab and return tab_id. Give either url or a source tab_id and link ref, useful for new-window links. Use observe:{} for a snapshot.", .input_schema = schema(tab ++ target ++ ",\"url\":{\"type\":\"string\"}" ++ timeout ++ observe, "") },
    .{ .name = "browser_navigate", .description = "Load a URL in an existing tab, or use action back, forward, reload or stop. After TAB_NEEDS_RELOAD, reload starts a fresh page at the saved address.", .input_schema = inTab(timeout ++ observe ++
        \\,"url":{"type":"string"},"action":{"type":"string","enum":["back","forward","reload","stop"]}
    ) },
    .{ .name = "browser_snapshot", .description = "Read accessible text and refs. Follow next_offset for controls, next_text_offset for text. Use query to narrow both, limit=0 for text only, text_limit=0 for controls only.", .read_only = true, .input_schema = inTab(page ++ label ++ timeout ++
        \\,"query":{"type":"string","description":"Substring of visible text runs or control labels, ignores ASCII case"},"text_limit":{"type":"integer","minimum":0,"maximum":20000,"default":6000},"text_offset":{"type":"integer","minimum":0},"values":{"type":"boolean","description":"Include live non-secret field values"},"bounds":{"type":"boolean","description":"Include viewport CSS rectangles"},"viewport_only":{"type":"boolean"},"active_only":{"type":"boolean","description":"Limit refs to checked, pressed or selected controls. Use text_limit:0 to confirm filters."},"links":{"type":"boolean","description":"Include non-script link addresses"},"frame_id":{"type":"string","description":"Frame id returned by browser_frames"},"selector":{"type":"string","maxLength":1024,"description":"Scope text and controls to the first matching main-document CSS subtree, e.g. main or table"},"scope_ref":{"type":"string","description":"Alternatively limit to the subtree of this ref"}
    ) },
    .{ .name = "browser_read_data", .description = "Stream a visible public TXT, CSV, TSV, JSON or JSONL link by ref without rendering a huge document. No cookies. Filter UTF-8 lines by substring. Use only for public dataset links.", .input_schema = schema(tab ++ target ++
        \\,"origin":{"type":"string","description":"Required when the data link is cross-origin. Supply the exact target scheme://host[:port]."},"query":{"type":"string","maxLength":256},"offset":{"type":"integer","minimum":0,"description":"Zero-based physical line to start scanning"},"limit":{"type":"integer","minimum":1,"maximum":100,"default":100}
    , "\"tab_id\",\"ref\"") },
    .{ .name = "browser_extract", .description = "Read visible CSS rows or cards in document order, e.g. table tr, article, li, a[href]. Use cells for table columns, labels for accessible metadata, links for href and link_ref. Query filters whole rows. Follow next_offset.", .read_only = true, .input_schema = schema(tab ++ timeout ++
        \\,"query":{"type":"string","maxLength":256,"description":"Substring of a rendered text run or included link, ignores ASCII case. Scan up to 4096 CSS matches per page."}
        \\,"selector":{"type":"string","maxLength":1024},"limit":{"type":"integer","minimum":1,"maximum":100,"default":30},"offset":{"type":"integer","minimum":0},"text_limit":{"type":"integer","minimum":4,"maximum":1500,"default":700,"description":"Bytes per row"},"links":{"type":"boolean","description":"First visible anchor href and link_ref. Use that ref with browser_open on the source tab."},"cells":{"type":"boolean","description":"Keep visible HTML and ARIA table cells in order, including blanks. Up to 64 per row."},"labels":{"type":"boolean","description":"Include and search visible aria-label, alt and title labels, e.g. star ratings or calendar dates. Up to 32 per row."}
    , "\"tab_id\",\"selector\"") },
    .{ .name = "browser_inspect", .description = "Read a ref or focused field, its live non-secret value, checked state, bounds, link or native select options. Filter long lists by query.", .input_schema = inTab(target ++ page ++
        \\,"query":{"type":"string","description":"Substring of option label or value, ignores ASCII case. Use returned original index for select."}
    ), .read_only = true },
    .{ .name = "browser_focus", .description = "Focus a visible control and verify focus without clicking or typing.", .input_schema = schema(tab ++ target ++ action, "\"tab_id\",\"ref\"") },
    .{ .name = "browser_check", .description = "Set a checkbox, switch, radio or toggle button with a pressed state. Verify the change and skip satisfied controls. Radios only accept true.", .input_schema = schema(tab ++ target ++ action ++
        \\,"checked":{"type":"boolean"}
    , "\"tab_id\",\"ref\",\"checked\"") },
    .{ .name = "browser_fill", .description = "Replace all text in a ref or focused field. Empty text clears. For key-driven suggestions set interval_ms:60 and observe with role option. Verify the chosen option.", .input_schema = schema(tab ++ target ++ text ++ action, "\"tab_id\",\"text\"") },
    .{ .name = "browser_type", .description = "Insert at the caret of the focused field or ref. Use browser_fill to replace text. interval_ms enables individual keys.", .input_schema = schema(tab ++ target ++ text ++ action, "\"tab_id\",\"text\"") },
    .{ .name = "browser_select", .description = "Choose an enabled native SELECT option by exact label, value or zero-based index. By default replace the selection. Use add or remove to preserve other choices on a multi-select.", .input_schema = schema(tab ++ target ++ action ++
        \\,"label":{"type":"string"},"value":{"type":"string"},"index":{"type":"integer","minimum":0}
        \\,"mode":{"type":"string","enum":["replace","add","remove"],"default":"replace"}
    , "\"tab_id\",\"ref\"") },
    .{ .name = "browser_click", .description = "Click a ref as soon as enabled and hit-tested. For a time-sensitive authorized action call this directly with timeout_ms up to 45000 while still disabled. Default is one click. Or supply x,y in viewport CSS pixels. count=2 double clicks.", .input_schema = inTab(point ++ action ++
        \\,"count":{"type":"integer","minimum":1,"maximum":2},"button":{"type":"string","enum":["left","middle","right"]}
    ) },
    .{ .name = "browser_press", .description = "Press a key or a sequence of keys. Optional ref focuses first. Use ArrowLeft, Enter, Space, ControlOrMeta+A etc. repeat cycles the whole sequence. Stop early on an exact accessible label. At most 256 keys total.", .input_schema = schema(tab ++ target ++ action ++
        \\,"key":{"type":"string"},"keys":{"type":"array","minItems":1,"maxItems":64,"items":{"type":"string"}},"repeat":{"type":"integer","minimum":1,"maximum":32,"default":1},"interval_ms":{"type":"integer","minimum":0,"maximum":1000},"stop_when":{"type":"object","properties":{"name":{"type":"string","minLength":1},"role":{"type":"string"}},"required":["name"]}
    , "\"tab_id\"") },
    .{ .name = "browser_hover", .description = "Move the pointer over a ref or x,y to reveal hover content.", .input_schema = inTab(point ++ action) },
    .{ .name = "browser_scroll", .description = "Wheel by delta_x,delta_y CSS pixels at ref, x,y or viewport centre. Positive scrolls down/right. A ref alone scrolls it into view.", .input_schema = inTab(point ++ action ++
        \\,"delta_x":{"type":"number"},"delta_y":{"type":"number"}
    ) },
    .{ .name = "browser_drag", .description = "Drag with the left button from ref or x,y to to_ref or to_x,to_y in viewport CSS pixels.", .input_schema = inTab(point ++ action ++
        \\,"to_ref":{"type":"string"},"to_x":{"type":"number"},"to_y":{"type":"number"},"steps":{"type":"integer","minimum":1,"maximum":60,"default":12}
    ) },
    .{ .name = "browser_wait", .description = "Wait for load completion, a URL substring, or a name, ref or CSS selector to be visible, enabled or hidden. No input is sent. For a short action window use browser_click with a ref and timeout_ms directly.", .read_only = true, .input_schema = inTab(target ++ label ++ timeout ++ observe ++
        \\,"selector":{"type":"string","maxLength":1024,"description":"First CSS match in the main frame. Use instead of ref, role or name. Hidden includes a missing match."}
        \\,"event":{"type":"string","enum":["dialog","file_picker","popup","download","download_complete"],"description":"Alternatively wait for this tab to have the requested event. Includes existing matches. Read browser_status for details."}
        \\,"state":{"type":"string","enum":["visible","hidden","enabled"]},"url_contains":{"type":"string"},"delay_ms":{"type":"integer","minimum":0,"maximum":10000,"description":"Pause before a condition. With no condition this only delays, even while some resources are still loading. Omit delay and condition to wait for load completion."}
    ) },
    .{ .name = "browser_frames", .description = "List frame ids and URLs for snapshots inside embedded documents.", .input_schema = inTab(""), .read_only = true },
    .{ .name = "browser_dialog", .description = "Accept or dismiss the pending JavaScript dialog by id from status. For a file picker use kind=file_picker and accept=false to cancel, or use browser_upload with picker_id.", .input_schema = schema(tab ++
        \\,"kind":{"type":"string","enum":["dialog","file_picker"],"default":"dialog"}
        \\,"id":{"type":"integer","minimum":1},"accept":{"type":"boolean"},"text":{"type":"string"}
    , "\"tab_id\",\"id\",\"accept\"") },
    .{ .name = "browser_batch", .description = "Run 1–64 ordered actions on one tab and stop on first failure or a press step matching stop_when. Each step uses action (without browser_ prefix) and its fields, e.g. {\"action\":\"fill\",\"ref\":\"...\",\"text\":\"abc\"}. Never retry the whole batch after a failure.", .input_schema = schema(tab ++ observe ++
        \\,"steps":{"type":"array","minItems":1,"maxItems":64,"items":{"type":"object","properties":{"action":{"type":"string","enum":["focus","check","fill","type","select","press","click","hover","drag","scroll","wait"]}},"required":["action"],"additionalProperties":true}}
    , "\"tab_id\",\"steps\"") },
    .{ .name = "browser_screenshot", .description = "Return a PNG image and CSS viewport dimensions for visual content, e.g. canvas. Use CSS coordinates for pointer actions.", .input_schema = inTab(""), .read_only = true },
    .{ .name = "browser_close", .description = "Close a tab in this session.", .input_schema = inTab("") },
};

pub const names_enum = blk: {
    @setEvalBranchQuota(10000);
    var all: S = "";
    for (tools, 0..) |tool, i| all = all ++ (if (i == 0) "" else ",") ++ "\"" ++ tool.name ++ "\"";
    break :blk all;
};

/// Match the outer fields to the same schema advertised to the agent. A
/// misspelled key in a later batch step must fail before any input is sent.
pub fn validateFields(a: std.mem.Allocator, name: S, args: std.json.Value, step: bool) !void {
    if (args != .object) return error.InvalidArgs;
    const schema_json = for (tools) |tool| {
        const key = if (step) tool.name["browser_".len..] else tool.name;
        if (std.mem.eql(u8, key, name)) break tool.input_schema;
    } else return error.InvalidArgs;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, schema_json, .{});
    defer parsed.deinit();
    const fields = parsed.value.object.get("properties").?.object;
    for (args.object.keys(), args.object.values()) |k, v| {
        if (step and std.mem.eql(u8, k, "action")) continue;
        if (step and (std.mem.eql(u8, k, "tab_id") or std.mem.eql(u8, k, "observe"))) return error.InvalidArgs;
        if (!fields.contains(k) or v == .null) return error.InvalidArgs;
    }
    for (parsed.value.object.get("required").?.array.items) |key| {
        if (step and std.mem.eql(u8, key.string, "tab_id")) continue;
        if (!args.object.contains(key.string)) return error.InvalidArgs;
    }
}

pub fn waitsForUser(name: S) bool {
    const key = std.mem.trim(u8, name, " \t\r\n");
    return std.mem.eql(u8, key, "browser_handoff") or std.mem.eql(u8, key, "browser_wait_for_control");
}

pub fn readOnly(name: S) bool {
    for (tools) |tool| if (std.mem.eql(u8, name, tool.name)) return tool.read_only;
    return false;
}

test "browser tool schemas parse, enumerate unique names and fail closed on unknown mutators" {
    const a = std.testing.allocator;
    for (tools, 0..) |tool, i| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, tool.input_schema, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.contains("properties"));
        for (tools[0..i]) |prev| try std.testing.expect(!std.mem.eql(u8, prev.name, tool.name));
    }
    try std.testing.expect(readOnly("browser_snapshot"));
    try std.testing.expect(!readOnly("browser_fill") and !readOnly("browser_batch") and !readOnly("unknown"));
}
