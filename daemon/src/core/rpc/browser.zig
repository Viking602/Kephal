//! browser.* RPC methods.
//! - For agents (the browser MCP bridge, `kephal browser-mcp`): browser.list_tools and
//!   browser.call_tool. Agent tools drive the bundled engine through BrowserManager:
//!   tab state for open/navigate/close and CDP for page access.
//! - For the GUI browser pane: the library (bookmarks, history, downloads), tab
//!   commands (pin, zoom, find, prompts, page commands, downloads), engine start,
//!   save as PDF, and clear site data. browser.status/open/navigate/close/action/ensure
//!   stay in router.zig. A tab command replies with the browser state (the reply of
//!   browser.status); a library method replies with its updated list.
//! Methods that wait for a CDP reply (browser.call_tool, browser.save_pdf,
//! browser.clear_site_data) are blocking (registry.zig): they run without actor_mu.
//! BrowserManager has its own lock.
const std = @import("std");
const shared = @import("shared");
const rpc = @import("registry.zig");
const BrowserManager = @import("../../browser/browser.zig").BrowserManager;
const Daemon = @import("../actor.zig").Daemon;
const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;

pub const methods = [_]rpc.Method{
    .{ .method = "browser.list_tools", .handle = listTools },
    .{ .method = "browser.call_tool", .handle = callTool, .blocking = true },
    .{ .method = "browser.bookmarks", .handle = bookmarks },
    .{ .method = "browser.history", .handle = history },
    .{ .method = "browser.downloads", .handle = downloads },
    .{ .method = "browser.set_bookmark", .handle = setBookmark },
    .{ .method = "browser.remove_history", .handle = removeHistory },
    .{ .method = "browser.pin_tab", .handle = pinTab },
    .{ .method = "browser.zoom", .handle = zoom },
    .{ .method = "browser.find", .handle = find },
    .{ .method = "browser.dialog", .handle = dialog },
    .{ .method = "browser.permission", .handle = permission },
    .{ .method = "browser.native_action", .handle = nativeAction },
    .{ .method = "browser.download_action", .handle = downloadAction },
    .{ .method = "browser.install", .handle = install },
    .{ .method = "browser.save_pdf", .handle = savePdf, .blocking = true },
    .{ .method = "browser.clear_site_data", .handle = clearSiteData, .blocking = true },
    .{ .method = "browser.site_data", .handle = siteData, .blocking = true },
    .{ .method = "browser.reset_site_permissions", .handle = resetSitePermissions, .blocking = true },
    .{ .method = "browser.context_menu", .handle = contextMenu },
    .{ .method = "browser.file_picker", .handle = filePicker },
    .{ .method = "browser.sync_language", .handle = syncLanguage },
    .{ .method = "browser.reopen_tab", .handle = reopenTab },
    .{ .method = "browser.visible", .handle = visibleTabs },
};

// ── GUI browser pane ─────────────────────────────────────────────────────────

/// BrowserManager notify hook (set by Subsystems.attach). Runs on the engine reader
/// thread after an engine event changed the browser state: the GUI reloads
/// browser.status on "browser.updated" (gui/src/desktop/data.zig).
pub fn notifyGui(ctx: *anyopaque) void {
    const d: *Daemon = @ptrCast(@alignCast(ctx));
    if (d.stopping.load(.acquire)) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    if (d.stopping.load(.acquire)) return;
    _ = d.store.emitEvent("browser.updated", "browser", "", "", 0, null) catch return;
    d.event_cv.broadcast(io);
}

fn stateReply(ctx: *const rpc.Ctx) ![]u8 {
    const st = try ctx.subs.browser.stateJsonAlloc();
    defer ctx.subs.browser.allocator.free(st);
    return ctx.a.dupe(u8, st);
}

fn bookmarks(ctx: *const rpc.Ctx) ![]u8 {
    return ctx.subs.browser.bookmarksJsonAlloc(ctx.a);
}

fn history(ctx: *const rpc.Ctx) ![]u8 {
    return ctx.subs.browser.historyJsonAlloc(ctx.a);
}

fn downloads(ctx: *const rpc.Ctx) ![]u8 {
    return ctx.subs.browser.downloadsJsonAlloc(ctx.a);
}

fn setBookmark(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { url: []const u8 = "", title: []const u8 = "", saved: bool = true };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.setBookmark(p.value.url, p.value.title, p.value.saved);
    return ctx.subs.browser.bookmarksJsonAlloc(ctx.a);
}

fn removeHistory(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { url: []const u8 = "", all: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    if (!p.value.all and p.value.url.len == 0) return error.InvalidParams;
    _ = ctx.subs.browser.removeHistory(p.value.url, p.value.all);
    return ctx.subs.browser.historyJsonAlloc(ctx.a);
}

fn pinTab(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, pinned: bool = true };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.setPinned(p.value.tab_id, p.value.pinned);
    return stateReply(ctx);
}

fn zoom(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, dir: i32 = 0 };
    const p = try ctx.parse(P);
    defer p.deinit();
    _ = try ctx.subs.browser.zoomTab(p.value.tab_id, p.value.dir);
    return stateReply(ctx);
}

fn find(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, query: []const u8 = "", forward: bool = true, find_next: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.findInTab(p.value.tab_id, p.value.query, p.value.forward, p.value.find_next);
    return stateReply(ctx);
}

fn dialog(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, id: u64 = 0, accept: bool = false, text: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.answerDialog(p.value.tab_id, p.value.id, p.value.accept, p.value.text);
    return stateReply(ctx);
}

fn permission(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, id: u64 = 0, allow: bool = false, persist: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.answerPermission(p.value.tab_id, p.value.id, p.value.allow, p.value.persist);
    return stateReply(ctx);
}

fn nativeAction(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, action: []const u8 = "", muted: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.nativeAction(p.value.tab_id, p.value.action, p.value.muted);
    return stateReply(ctx);
}

fn downloadAction(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { id: []const u8 = "", action: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.downloadAction(p.value.id, p.value.action);
    return ctx.subs.browser.downloadsJsonAlloc(ctx.a);
}

/// The engine ships with the app, so "install" starts the bundled engine. A build
/// without the engine reports that, instead of a success.
fn install(ctx: *const rpc.Ctx) ![]u8 {
    const bm = &ctx.subs.browser;
    if (bm.engine_bin.len == 0) return error.BrowserEngineNotBundled;
    try bm.ensureRunning();
    return stateReply(ctx);
}

fn savePdf(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0 };
    const p = try ctx.parse(P);
    defer p.deinit();
    const bm = &ctx.subs.browser;
    const path = try bm.savePdf(p.value.tab_id);
    defer bm.allocator.free(path);
    var rb: RawBuilder = .{};
    errdefer rb.deinit(ctx.a);
    var f = true;
    try rb.beginObject(ctx.a);
    try rb.fieldString(ctx.a, &f, "path", path);
    try rb.endObject(ctx.a);
    return rb.buf.toOwnedSlice(ctx.a);
}

fn clearSiteData(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, origin: []const u8 = "", kind: []const u8 = "", cache: bool = false, cookies: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    const all = std.mem.eql(u8, p.value.kind, "all");
    try ctx.subs.browser.clearSiteData(p.value.tab_id, p.value.origin, all or p.value.cookies, all or p.value.cache);
    return ctx.a.dupe(u8, "{\"ok\":true}");
}

/// Cookie count and saved permission choices of the site in the tab
/// (Go "browser.site_data"). Waits for CDP replies.
fn siteData(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, origin: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    return ctx.subs.browser.siteDataJsonAlloc(ctx.a, p.value.tab_id, p.value.origin);
}

/// Reset the permission settings of the site in the tab
/// (Go "browser.reset_site_permissions"). Waits for a CDP reply.
fn resetSitePermissions(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, origin: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.resetSitePermissions(p.value.tab_id, p.value.origin);
    return ctx.a.dupe(u8, "{\"ok\":true}");
}

/// Run a command of the open page context menu (Go "browser.context_menu").
fn contextMenu(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, id: u64 = 0, action: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.contextMenuAction(p.value.tab_id, p.value.id, p.value.action);
    return stateReply(ctx);
}

/// Answer the open page file chooser (Go "browser.file_picker"). No paths cancel it.
fn filePicker(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_id: u64 = 0, id: u64 = 0, paths: ?[]const []const u8 = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.answerFilePicker(p.value.tab_id, p.value.id, p.value.paths orelse &.{});
    return stateReply(ctx);
}

/// Send the app language to the running engine (Go "browser.sync_language").
/// The GUI passes the new language because it saves its prefs later.
fn syncLanguage(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { language: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.syncLanguage(p.value.language);
    return ctx.a.dupe(u8, "{\"ok\":true}");
}

/// Only these tabs send frames to the GUI (Go "browser.visible").
fn visibleTabs(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { tab_ids: ?[]const u64 = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    try ctx.subs.browser.setVisibleTabs(p.value.tab_ids orelse &.{});
    return ctx.a.dupe(u8, "true");
}

/// Open the most recently closed tab of a session again (Go "browser.reopen_tab").
fn reopenTab(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { thread_id: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    _ = try ctx.subs.browser.reopenClosedTab(p.value.thread_id);
    return stateReply(ctx);
}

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
    const P = struct { names: []const []const u8 = &.{}, compact: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    const compact = p.value.compact and p.value.names.len == 0;
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    if (compact) {
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "workflow", "Pass names to list_tools for schemas. Use browser_status or browser_open, then browser_snapshot for current element refs. Refresh the snapshot after navigation or edits.");
        try rb.fieldKey(a, &f, "tools");
    }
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
        if (!compact) try rb.fieldRaw(a, &f, "inputSchema", t.input_schema);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    if (compact) try rb.endObject(a);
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

    // Only the desktop can initiate a local file navigation. Browser tools
    // retain their existing web URL scope, even on a user-opened tab.
    if ((std.mem.eql(u8, name, "browser_open") or std.mem.eql(u8, name, "browser_navigate")) and
        shared.origin.isLocalFileUrl(args.url))
        return failAlloc(a, name, "URL_BLOCKED", "Browser tools cannot open local files.");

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

test {
    _ = @import("browser_tests.zig");
}
