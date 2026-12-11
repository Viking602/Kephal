//! browser.* RPC methods for agents (the browser MCP bridge, `kephal browser-mcp`).
//! This file holds only browser.list_tools and browser.call_tool. The GUI browser
//! actions stay in router.zig. Agent tools drive the bundled engine through
//! BrowserManager: tab state for open/navigate/close and CDP for page access.
//! browser.call_tool is a blocking method (registry.zig): a CDP reply can take
//! seconds, so it runs without actor_mu. BrowserManager has its own lock.
const std = @import("std");
const shared = @import("shared");
const rpc = @import("registry.zig");
const BrowserManager = @import("../../browser/browser.zig").BrowserManager;
const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;

pub const methods = [_]rpc.Method{
    .{ .method = "browser.list_tools", .handle = listTools },
    .{ .method = "browser.call_tool", .handle = callTool, .blocking = true },
};

const cdp_timeout_ms: i64 = 20_000;

const Tool = struct { name: []const u8, description: []const u8, input_schema: []const u8 };

const tab_only =
    \\{"type":"object","properties":{"tab_id":{"type":"integer"}},"required":["tab_id"]}
;

/// The agent browser tools. A tab belongs to the session that opened it.
pub const tools = [_]Tool{
    .{ .name = "browser_status", .description = "Show the engine state and the open tabs.", .input_schema =
    \\{"type":"object","properties":{}}
    },
    .{ .name = "browser_open", .description = "Open a URL in a new tab. Returns tab_id.", .input_schema =
    \\{"type":"object","properties":{"url":{"type":"string","description":"HTTP/HTTPS URL"}},"required":["url"]}
    },
    .{ .name = "browser_navigate", .description = "Load a URL in an open tab.", .input_schema =
    \\{"type":"object","properties":{"tab_id":{"type":"integer"},"url":{"type":"string"}},"required":["tab_id","url"]}
    },
    .{ .name = "browser_snapshot", .description = "Read the page URL, title, visible text and the interactive elements. Each element has a ref for browser_click and browser_type.", .input_schema = tab_only },
    .{ .name = "browser_click", .description = "Click an element by ref from browser_snapshot, or click the point x,y (CSS pixels).", .input_schema =
    \\{"type":"object","properties":{"tab_id":{"type":"integer"},"ref":{"type":"string","description":"Element ref from browser_snapshot"},"x":{"type":"number"},"y":{"type":"number"}},"required":["tab_id"]}
    },
    .{ .name = "browser_type", .description = "Type text into the focused element, or into the element ref first. submit presses Enter after the text.", .input_schema =
    \\{"type":"object","properties":{"tab_id":{"type":"integer"},"ref":{"type":"string"},"text":{"type":"string"},"submit":{"type":"boolean","description":"Press Enter after typing"}},"required":["tab_id","text"]}
    },
    .{ .name = "browser_screenshot", .description = "Capture the visible page as PNG (base64).", .input_schema = tab_only },
    .{ .name = "browser_close", .description = "Close a tab.", .input_schema = tab_only },
};

fn listTools(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { names: []const []const u8 = &.{} };
    const p = try ctx.parse(P);
    defer p.deinit();
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var first = true;
    for (tools) |t| {
        if (p.value.names.len > 0) {
            var want = false;
            for (p.value.names) |n| want = want or std.mem.eql(u8, n, t.name);
            if (!want) continue;
        }
        if (!first) try rb.appendByte(a, ',');
        first = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "name", t.name);
        try rb.fieldString(a, &f, "description", t.description);
        try rb.fieldRaw(a, &f, "inputSchema", t.input_schema);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

fn failAlloc(a: Allocator, tool: []const u8, code: []const u8, message: []const u8) ![]u8 {
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "ok", false);
    try rb.fieldString(a, &f, "tool", tool);
    try rb.fieldString(a, &f, "errorCode", code);
    try rb.fieldString(a, &f, "message", message);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// {"ok":true,"tool":name,<fields>}: `fields` is raw JSON members without braces.
fn okAlloc(a: Allocator, tool: []const u8, fields: []const u8) ![]u8 {
    const name_json = try std.json.Stringify.valueAlloc(a, tool, .{});
    defer a.free(name_json);
    return std.fmt.allocPrint(a, "{{\"ok\":true,\"tool\":{s}{s}{s}}}", .{ name_json, if (fields.len > 0) "," else "", fields });
}

const Args = struct {
    tab_id: u64 = 0,
    url: []const u8 = "",
    ref: []const u8 = "",
    x: ?f64 = null,
    y: ?f64 = null,
    text: []const u8 = "",
    submit: bool = false,
};

/// True when tab `tab_id` is open and belongs to `thread_id`.
fn ownsTab(bm: *BrowserManager, thread_id: []const u8, tab_id: u64) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    bm.mu.lockUncancelable(io);
    defer bm.mu.unlock(io);
    for (bm.tabs.items) |t| {
        if (t.tab_id == tab_id) return std.mem.eql(u8, t.thread_id, thread_id);
    }
    return false;
}

const CdpOutcome = union(enum) { ok: []u8, fail: []u8 };

/// Run one CDP command. `fail` holds a finished tool failure reply.
fn cdp(a: Allocator, bm: *BrowserManager, tool: []const u8, tab_id: u64, method: []const u8, params: []const u8) !CdpOutcome {
    const reply = bm.cdpCallAlloc(tab_id, method, params, cdp_timeout_ms) catch |err| {
        const code = if (err == error.BrowserEngineNotRunning) "ENGINE_NOT_RUNNING" else "CDP_FAILED";
        return .{ .fail = try failAlloc(a, tool, code, @errorName(err)) };
    };
    defer bm.allocator.free(reply.result);
    if (!reply.ok) return .{ .fail = try failAlloc(a, tool, "CDP_ERROR", reply.result) };
    return .{ .ok = try a.dupe(u8, reply.result) };
}

/// Runtime.evaluate of `expression`; returns the JSON value of the result.
fn evaluate(a: Allocator, bm: *BrowserManager, tool: []const u8, tab_id: u64, expression: []const u8) !CdpOutcome {
    const expr_json = try std.json.Stringify.valueAlloc(a, expression, .{});
    defer a.free(expr_json);
    const params = try std.fmt.allocPrint(a, "{{\"expression\":{s},\"returnByValue\":true}}", .{expr_json});
    defer a.free(params);
    const out = try cdp(a, bm, tool, tab_id, "Runtime.evaluate", params);
    const raw = switch (out) {
        .fail => return out,
        .ok => |r| r,
    };
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value == .object) {
        if (parsed.value.object.get("exceptionDetails")) |_| return .{ .fail = try failAlloc(a, tool, "SCRIPT_ERROR", raw) };
        if (parsed.value.object.get("result")) |res| if (res == .object) if (res.object.get("value")) |v| {
            return .{ .ok = try std.json.Stringify.valueAlloc(a, v, .{}) };
        };
    }
    return .{ .ok = try a.dupe(u8, "null") };
}

const snapshot_js =
    \\(() => {
    \\  const refs = [];
    \\  let n = 0;
    \\  const sel = 'a[href],button,input,select,textarea,[role="button"],[role="link"],[contenteditable="true"],[onclick]';
    \\  for (const el of document.querySelectorAll(sel)) {
    \\    const r = el.getBoundingClientRect();
    \\    if (r.width === 0 && r.height === 0) continue;
    \\    n += 1;
    \\    el.setAttribute('data-kephal-ref', String(n));
    \\    const label = (el.innerText || el.value || el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title') || '').trim().replace(/\s+/g, ' ').slice(0, 80);
    \\    refs.push({ ref: String(n), tag: el.tagName.toLowerCase(), type: el.getAttribute('type') || '', label });
    \\    if (n >= 300) break;
    \\  }
    \\  const text = (document.body ? document.body.innerText : '').replace(/\n{3,}/g, '\n\n').slice(0, 20000);
    \\  return { url: location.href, title: document.title, text, refs };
    \\})()
;

/// JS that finds element `ref` and runs `action` on `el`; it returns false when absent.
fn refScriptAlloc(a: Allocator, ref: []const u8, action: []const u8) ![]u8 {
    const ref_json = try std.json.Stringify.valueAlloc(a, ref, .{});
    defer a.free(ref_json);
    return std.fmt.allocPrint(a, "(() => {{ const el = document.querySelector('[data-kephal-ref=' + JSON.stringify({s}) + ']'); if (!el) return false; el.scrollIntoView({{ block: 'center' }}); {s}; return true; }})()", .{ ref_json, action });
}

/// Run `script` (from refScriptAlloc). Returns a failure reply, or null when the element was found.
fn runRefScript(a: Allocator, bm: *BrowserManager, tool: []const u8, tab_id: u64, script: []const u8) !?[]u8 {
    switch (try evaluate(a, bm, tool, tab_id, script)) {
        .fail => |f| return f,
        .ok => |v| {
            defer a.free(v);
            if (!std.mem.eql(u8, v, "true")) return try failAlloc(a, tool, "REF_NOT_FOUND", "No element with this ref. Call browser_snapshot again.");
            return null;
        },
    }
}

fn callTool(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", name: []const u8 = "", args: ?std.json.Value = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    const name = std.mem.trim(u8, p.value.name, " \t\r\n");
    var known = false;
    for (tools) |t| known = known or std.mem.eql(u8, t.name, name);
    if (!known) return failAlloc(a, name, "UNKNOWN_TOOL", "Unknown browser tool. Call list_tools first.");

    const args_json = if (p.value.args) |v| try std.json.Stringify.valueAlloc(a, v, .{}) else try a.dupe(u8, "{}");
    defer a.free(args_json);
    const args_p = std.json.parseFromSlice(Args, a, args_json, .{ .ignore_unknown_fields = true }) catch
        return failAlloc(a, name, "INVALID_ARGS", "The arguments do not match the tool schema.");
    defer args_p.deinit();
    const args = args_p.value;
    const bm = &ctx.subs.browser;
    const thread_id = p.value.ThreadID;

    if (std.mem.eql(u8, name, "browser_status")) {
        const st = try bm.stateJsonAlloc();
        defer bm.allocator.free(st);
        const fields = try std.fmt.allocPrint(a, "\"state\":{s}", .{st});
        defer a.free(fields);
        return okAlloc(a, name, fields);
    }
    if (std.mem.eql(u8, name, "browser_open")) {
        if (args.url.len == 0) return failAlloc(a, name, "INVALID_ARGS", "url is required.");
        const tab_id = bm.openTab(thread_id, args.url) catch |err| return failAlloc(a, name, "OPEN_FAILED", @errorName(err));
        const fields = try std.fmt.allocPrint(a, "\"tab_id\":{d}", .{tab_id});
        defer a.free(fields);
        return okAlloc(a, name, fields);
    }

    // The other tools act on a tab of this session.
    if (!ownsTab(bm, thread_id, args.tab_id)) return failAlloc(a, name, "TAB_NOT_FOUND", "No open tab with this tab_id in this session.");
    const tab_field = try std.fmt.allocPrint(a, "\"tab_id\":{d}", .{args.tab_id});
    defer a.free(tab_field);

    if (std.mem.eql(u8, name, "browser_navigate")) {
        if (args.url.len == 0) return failAlloc(a, name, "INVALID_ARGS", "url is required.");
        bm.navigateTab(args.tab_id, args.url) catch |err| return failAlloc(a, name, "NAVIGATE_FAILED", @errorName(err));
        return okAlloc(a, name, tab_field);
    }
    if (std.mem.eql(u8, name, "browser_close")) {
        _ = bm.closeTab(args.tab_id);
        return okAlloc(a, name, tab_field);
    }
    if (std.mem.eql(u8, name, "browser_snapshot")) {
        switch (try evaluate(a, bm, name, args.tab_id, snapshot_js)) {
            .fail => |f| return f,
            .ok => |v| {
                defer a.free(v);
                const fields = try std.fmt.allocPrint(a, "{s},\"snapshot\":{s}", .{ tab_field, v });
                defer a.free(fields);
                return okAlloc(a, name, fields);
            },
        }
    }
    if (std.mem.eql(u8, name, "browser_click")) {
        if (args.ref.len > 0) {
            const script = try refScriptAlloc(a, args.ref, "el.click()");
            defer a.free(script);
            if (try runRefScript(a, bm, name, args.tab_id, script)) |f| return f;
            return okAlloc(a, name, tab_field);
        }
        const x = args.x orelse return failAlloc(a, name, "INVALID_ARGS", "Give ref, or x and y.");
        const y = args.y orelse return failAlloc(a, name, "INVALID_ARGS", "Give ref, or x and y.");
        for ([_][]const u8{ "mousePressed", "mouseReleased" }) |kind| {
            const params = try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"x\":{d},\"y\":{d},\"button\":\"left\",\"clickCount\":1}}", .{ kind, x, y });
            defer a.free(params);
            switch (try cdp(a, bm, name, args.tab_id, "Input.dispatchMouseEvent", params)) {
                .fail => |f| return f,
                .ok => |r| a.free(r),
            }
        }
        return okAlloc(a, name, tab_field);
    }
    if (std.mem.eql(u8, name, "browser_type")) {
        if (args.ref.len > 0) {
            const script = try refScriptAlloc(a, args.ref, "el.focus()");
            defer a.free(script);
            if (try runRefScript(a, bm, name, args.tab_id, script)) |f| return f;
        }
        const text_json = try std.json.Stringify.valueAlloc(a, args.text, .{});
        defer a.free(text_json);
        const params = try std.fmt.allocPrint(a, "{{\"text\":{s}}}", .{text_json});
        defer a.free(params);
        switch (try cdp(a, bm, name, args.tab_id, "Input.insertText", params)) {
            .fail => |f| return f,
            .ok => |r| a.free(r),
        }
        if (args.submit) for ([_][]const u8{ "keyDown", "keyUp" }) |kind| {
            const key = try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"key\":\"Enter\",\"code\":\"Enter\",\"windowsVirtualKeyCode\":13,\"text\":\"\\r\"}}", .{kind});
            defer a.free(key);
            switch (try cdp(a, bm, name, args.tab_id, "Input.dispatchKeyEvent", key)) {
                .fail => |f| return f,
                .ok => |r| a.free(r),
            }
        };
        return okAlloc(a, name, tab_field);
    }
    if (std.mem.eql(u8, name, "browser_screenshot")) {
        switch (try cdp(a, bm, name, args.tab_id, "Page.captureScreenshot", "{\"format\":\"png\"}")) {
            .fail => |f| return f,
            .ok => |r| {
                defer a.free(r);
                const parsed = try std.json.parseFromSlice(std.json.Value, a, r, .{});
                defer parsed.deinit();
                const data = if (parsed.value == .object) (parsed.value.object.get("data") orelse std.json.Value{ .string = "" }) else std.json.Value{ .string = "" };
                const data_json = try std.json.Stringify.valueAlloc(a, data, .{});
                defer a.free(data_json);
                const fields = try std.fmt.allocPrint(a, "{s},\"png_b64\":{s}", .{ tab_field, data_json });
                defer a.free(fields);
                return okAlloc(a, name, fields);
            },
        }
    }
    return failAlloc(a, name, "UNKNOWN_TOOL", "Unknown browser tool. Call list_tools first.");
}
