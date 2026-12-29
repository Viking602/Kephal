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
const automation = @import("../../browser/automation.zig");
const handoff = @import("../../browser/handoff.zig");
const Daemon = @import("../actor.zig").Daemon;
const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;

pub const methods = [_]rpc.Method{
    .{ .method = "browser.list_tools", .handle = listTools },
    .{ .method = "browser.call_tool", .handle = callTool, .blocking = true },
    .{ .method = "browser.return_control", .handle = returnControl },
    .{ .method = "browser.take_control", .handle = takeControl },
    .{ .method = "browser.stop_task", .handle = stopTask },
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

/// The caller holds actor_mu. This lease scopes browser access to a single
/// run. Browser controls never change the lease or cancel its owner.
fn ownerRunLocked(d: *Daemon, thread: []const u8) []const u8 {
    const lease = d.thread_leases.get(thread) orelse return "";
    return if (lease.has_live_worker and !lease.cancelling) lease.run_id else "";
}

fn announceHandoffLocked(d: *Daemon, thread: []const u8) void {
    _ = d.store.emitEvent("browser.handoff", "browser", thread, "", 0, null) catch {};
    d.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
}

fn takeControl(ctx: *const rpc.Ctx) ![]u8 {
    const p = try ctx.parse(shared.protocol.BrowserTakeControl);
    defer p.deinit();
    try handoff.takeControl(&ctx.subs.browser, p.value, ownerRunLocked(ctx.daemon, p.value.thread_id));
    announceHandoffLocked(ctx.daemon, p.value.thread_id);
    return stateReply(ctx);
}

/// Only the desktop RPC has this operation. No agent tool grants control.
fn returnControl(ctx: *const rpc.Ctx) ![]u8 {
    const p = try ctx.parse(shared.protocol.BrowserReturnControl);
    defer p.deinit();
    try handoff.returnControl(&ctx.subs.browser, p.value);
    return transferUpdate(ctx, p.value.thread_id);
}

fn stopTask(ctx: *const rpc.Ctx) ![]u8 {
    const p = try ctx.parse(shared.protocol.BrowserStopTask);
    defer p.deinit();
    try handoff.stopTask(&ctx.subs.browser, p.value, ownerRunLocked(ctx.daemon, p.value.thread_id));
    return transferUpdate(ctx, p.value.thread_id);
}

fn transferUpdate(ctx: *const rpc.Ctx, thread: []const u8) ![]u8 {
    _ = ctx.daemon.store.emitEvent("browser.updated", "browser", thread, "", 0, null) catch {};
    ctx.daemon.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
    return stateReply(ctx);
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
    const p = try ctx.parse(shared.protocol.BrowserVisibleParams);
    defer p.deinit();
    try ctx.subs.browser.setVisibleTabs(p.value);
    if (p.value.watch_thread_id != null) {
        const io = std.Io.Threaded.global_single_threaded.io();
        ctx.daemon.last_gui_poll_ms.store(@intCast(std.Io.Clock.awake.now(io).toMilliseconds()), .monotonic);
    }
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

const attachments = @import("../../browser/attachments.zig");
const catalog = @import("../../browser/tools.zig");
pub const tools = catalog.tools;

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
        try rb.fieldString(a, &f, "workflow", catalog.workflow);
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

const Observation = struct {
    screenshot: bool = false,
    delay_ms: u32 = 0,
    values: bool = false,
    links: bool = false,
    viewport_only: bool = false,
    active_only: bool = false,
    query: []const u8 = "",
    selector: []const u8 = "",
    role: []const u8 = "",
    name: []const u8 = "",
    limit: usize = 40,
    text_limit: usize = 3000,

    fn validate(self: Observation) !void {
        if (self.delay_ms > 3000 or self.selector.len > 1024 or self.limit > 100 or self.text_limit > 6000) return error.InvalidArgs;
        if (self.screenshot and (self.values or self.links or self.viewport_only or self.active_only or self.query.len > 0 or self.selector.len > 0 or self.role.len > 0 or self.name.len > 0 or self.limit != 40 or self.text_limit != 3000)) return error.InvalidArgs;
    }
};

const Args = struct {
    tab_id: u64 = 0,
    reason: []const u8 = "",
    action: []const u8 = "",
    url: []const u8 = "",
    ref: []const u8 = "",
    x: ?f64 = null,
    y: ?f64 = null,
    to_x: ?f64 = null,
    to_y: ?f64 = null,
    to_ref: []const u8 = "",
    delta_x: f64 = 0,
    delta_y: f64 = 0,
    count: u8 = 1,
    button: []const u8 = "left",
    key: []const u8 = "",
    keys: []const []const u8 = &.{},
    interval_ms: u32 = 0,
    delay_ms: u32 = 0,
    stop_when: ?automation.Expect = null,
    repeat: u8 = 1,
    steps: ?std.json.Value = null,
    state: []const u8 = "visible",
    url_contains: []const u8 = "",
    event: ?automation.Event = null,
    kind: []const u8 = "dialog",
    picker_id: ?u64 = null,
    id: u64 = 0,
    accept: ?bool = null,
    checked: ?bool = null,
    label: ?[]const u8 = null,
    value: ?[]const u8 = null,
    index: ?usize = null,
    mode: automation.SelectMode = .replace,
    text: ?[]const u8 = null,
    submit: bool = false,
    offset: usize = 0,
    limit: usize = 100,
    text_offset: usize = 0,
    text_limit: usize = 6000,
    query: []const u8 = "",
    values: bool = false,
    bounds: bool = false,
    viewport_only: bool = false,
    active_only: bool = false,
    links: bool = false,
    labels: bool = false,
    cells: bool = false,
    frame_id: []const u8 = "",
    selector: []const u8 = "",
    scope_ref: []const u8 = "",
    origin: []const u8 = "",
    attachment_id: []const u8 = "",
    role: []const u8 = "",
    name: []const u8 = "",
    timeout_ms: u32 = 2000,
    expect: ?automation.Expect = null,
    observe: ?Observation = null,

    fn keySpec(self: Args) automation.Page.Keys {
        return .{ .key = self.key, .keys = self.keys, .repeat = self.repeat, .interval_ms = self.interval_ms, .stop_when = self.stop_when };
    }
};

const Failure = struct { []const u8, []const u8 };

fn actionError(err: anyerror) Failure {
    return switch (err) {
        error.TabNotFound => .{ "TAB_NOT_FOUND", "No open tab with this tab_id in this session." },
        error.TabBusy => .{ "TAB_BUSY", "Another browser tool is running on this tab." },
        error.BrowserNotVisible => .{ "BROWSER_NOT_VISIBLE", "The desktop did not show the target tab. Check browser_status before continuing. Do not replay input." },
        error.UserInControl => .{ "USER_IN_CONTROL", "The user controls this session. Wait with browser_wait_for_control. Only the user can return it." },
        error.BrowserTaskStopped => .{ "BROWSER_TASK_STOPPED", "The user ended this browser task. Stop using the browser. Do not retry, reopen tabs, or wait for control. Continue the conversation and other work." },
        error.NoHandoff => .{ "NO_HANDOFF", "No browser handoff exists in this session." },
        error.HandoffEnded => .{ "HANDOFF_ENDED", "This handoff ended without a returned tab. Stop and check ownership with browser_status." },
        error.InvalidArgs => .{ "INVALID_ARGS", "Check the tool schema. Use one target, either a ref or a complete pair of CSS coordinates." },
        error.InvalidPoint => .{ "INVALID_COORDINATES", "Use viewport CSS pixels within the viewport bounds, not raw image pixels." },
        error.InvalidTextOffset => .{ "INVALID_ARGS", "Use the next_text_offset from a previous snapshot with the same filters." },
        error.AttachmentNotAvailable => .{ "ATTACHMENT_NOT_AVAILABLE", "Use an attachment id listed for this active request by browser_attachments." },
        error.FileInputRequired => .{ "FILE_INPUT_REQUIRED", "The selector must match exactly one native file input in the main document." },
        error.OriginChanged => .{ "ORIGIN_CHANGED", "Check the destination origin. For a cross-origin data link, supply its exact HTTP(S) origin. No file transfer was initiated." },
        error.DataLinkRequired => .{ "DATA_LINK_REQUIRED", "Use a snapshot link ref for a public .txt, .csv, .tsv, .json or .jsonl dataset." },
        error.LinkRequired => .{ "LINK_REQUIRED", "Use a current HTTP(S) link ref from this tab." },
        error.DataUnavailable => .{ "DATA_UNAVAILABLE", "The linked resource could not be loaded without credentials." },
        error.DataLimit => .{ "DATA_LIMIT", "The file or a matching line exceeds the text data limits. Try a more specific data source." },
        error.UnsupportedText => .{ "UNSUPPORTED_TEXT", "Only UTF-8 plain text, CSV, TSV, JSON or JSONL is supported." },
        error.InvalidSelector => .{ "INVALID_SELECTOR", "Invalid CSS selector. Use a selector available in the main document." },
        error.SelectorNotFound => .{ "SELECTOR_NOT_FOUND", "No element matches that CSS selector in the main document." },
        error.InvalidKey => .{ "INVALID_KEY", "Give a key such as ArrowLeft, Enter, Tab, Escape, Space or ControlOrMeta+A." },
        error.ClipboardShortcut => .{ "CLIPBOARD_UNAVAILABLE", "Use browser_type or browser_fill with explicit text instead of the system clipboard." },
        error.FrameNotFound => .{ "FRAME_NOT_FOUND", "Refresh browser_frames. Only frames available to this Chromium target can be inspected." },
        error.OptionNotFound => .{ "OPTION_NOT_FOUND", "No such option. Use browser_inspect to see available labels, values and indices." },
        error.AmbiguousOption => .{ "AMBIGUOUS_OPTION", "More than one option has that label or value. Inspect the options first." },
        error.NotCheckable => .{ "NOT_CHECKABLE", "Use a checkbox, switch, button with a pressed state, or set a radio to true." },
        error.NotSelect => .{ "NOT_SELECT", "Use browser_select with a native select. For a custom list click the trigger and then its option." },
        error.MultiSelectRequired => .{ "MULTI_SELECT_REQUIRED", "The add and remove modes require a native select with multiple selection enabled." },
        error.OptionTooFar => .{ "OPTION_TOO_FAR", "The option is too far from the current selection for one key sequence." },
        error.ValueUnavailable => .{ "VALUE_UNAVAILABLE", "The field does not expose a current value." },
        error.SequenceInterrupted => .{ "SEQUENCE_INTERRUPTED", "The page or focus changed. Some keys may have been sent. Inspect the page before continuing." },
        error.SubmitValueChanged, error.ValueMismatch => .{ "VALUE_MISMATCH", "The edited field did not retain the requested text. No submit or subsequent steps were sent. Inspect its value." },
        error.DialogNotPending => .{ "DIALOG_NOT_PENDING", "The requested JavaScript dialog is no longer pending." },
        error.DialogOpen => .{ "DIALOG_OPEN", "A page dialog interrupted this action. Input may already have been delivered. Check browser_status and handle the dialog before continuing. Do not repeat the action." },
        error.FilePickerClosed => .{ "FILE_PICKER_CLOSED", "The file picker is no longer pending. Check browser_status for its current id." },
        error.WaitTimeout => .{ "WAIT_TIMEOUT", "The requested state was not observed before timeout." },
        error.StaleRef => .{ "REF_NOT_FOUND", "This ref is stale or belongs to another tab. Call browser_snapshot again." },
        error.Disabled => .{ "ELEMENT_DISABLED", "The target is disabled. Check the form requirements." },
        error.Obscured => .{ "ELEMENT_OBSCURED", "Another element covers the target. Check for dialogs or overlays." },
        error.Unstable => .{ "ELEMENT_UNSTABLE", "The target moved during hit testing." },
        error.NotVisible => .{ "ELEMENT_NOT_VISIBLE", "The target has no visible hit point." },
        error.ReadOnly, error.NotEditable => .{ "NOT_EDITABLE", "The target is not an editable field." },
        error.FocusLost => .{ "FOCUS_LOST", "Could not confirm focus. No text was sent." },
        error.SubmitSkipped => .{ "SUBMIT_SKIPPED", "Text was sent but focus could not be confirmed. Enter was skipped." },
        error.ActionOutcomeUnknown => .{ "ACTION_OUTCOME_UNKNOWN", "Input may have been delivered. Check the page before retrying." },
        error.PostconditionNotMet => .{ "POSTCONDITION_NOT_MET", "Input was sent but the expected result was not observed. Check the page before retrying." },
        error.SnapshotTooLarge => .{ "SNAPSHOT_TOO_LARGE", "The page exceeded the browser response size limit." },
        error.BrowserEngineNotRunning => .{ "ENGINE_NOT_RUNNING", "The browser engine is not running. Check browser_status. Use browser_open for a fresh page." },
        error.EngineInterrupted => .{ "ENGINE_INTERRUPTED", "The browser connection changed. Stop the sequence and inspect browser_status. Do not replay earlier input." },
        error.TabNeedsReload => .{ "TAB_NEEDS_RELOAD", "The renderer was lost. This tab has no live page. If a fresh load is appropriate use browser_navigate with an explicit URL or action reload, then get new refs. Do not replay input." },
        error.BrowserCdpTimeout => .{ "BROWSER_TIMEOUT", "Chromium did not respond. For large text datasets, use browser_read_data on a link ref from the source page." },
        error.CdpError => .{ "CDP_ERROR", "Chromium could not inspect the current page or element. Refresh the snapshot." },
        else => .{ "CDP_FAILED", @errorName(err) },
    };
}

fn actionFailure(a: Allocator, name: []const u8, err: anyerror) ![]u8 {
    const failure = actionError(err);
    if (err == error.BrowserTaskStopped) return std.json.Stringify.valueAlloc(a, .{
        .ok = false,
        .tool = name,
        .errorCode = failure[0],
        .message = failure[1],
        .browser_task_stopped = true,
        .retryable = false,
        .next = "continue_without_browser",
    }, .{});
    return failAlloc(a, name, failure[0], failure[1]);
}

const Action = enum { focus, check, fill, type, select, press, click, hover, drag, scroll, wait };

const Receipt = struct {
    dispatched: bool = true,
    verified: bool = false,
    value: ?[]const u8 = null,
    redacted: ?bool = null,
    matched: ?bool = null,
    selected: ?automation.Choice = null,
    deselected: ?automation.Choice = null,
    pressed: ?usize = null,
    stopped: ?bool = null,
};

fn coords(x: ?f64, y: ?f64) !?automation.Point {
    if (x == null and y == null) return null;
    return .{ .x = x orelse return error.InvalidArgs, .y = y orelse return error.InvalidArgs };
}

fn checkStep(a: Allocator, action: Action, args: Args) !void {
    if (args.timeout_ms > 45_000 or (args.expect != null and args.expect.?.name.len == 0)) return error.InvalidArgs;
    const point = try coords(args.x, args.y);
    if (point != null and args.ref.len != 0) return error.InvalidArgs;
    if (point != null and action != .click and action != .drag and action != .hover and action != .scroll) return error.InvalidArgs;
    switch (action) {
        .focus, .check => if (args.ref.len == 0 or (action == .check and args.checked == null)) return error.InvalidArgs,
        .fill, .type => try automation.Page.validateTyping(args.text orelse return error.InvalidArgs, args.interval_ms),
        .press => try args.keySpec().validate(a),
        .select => {
            const fields: u8 = @as(u8, @intFromBool(args.label != null)) + @as(u8, @intFromBool(args.value != null)) + @as(u8, @intFromBool(args.index != null));
            if (args.ref.len == 0 or fields != 1) return error.InvalidArgs;
        },
        .click, .hover, .drag => {
            if (point == null and args.ref.len == 0) return error.InvalidArgs;
            if (action == .click and (args.count < 1 or args.count > 2 or
                (!std.mem.eql(u8, args.button, "left") and !std.mem.eql(u8, args.button, "middle") and !std.mem.eql(u8, args.button, "right")))) return error.InvalidArgs;
            if (action == .drag) {
                if (((try coords(args.to_x, args.to_y)) != null) == (args.to_ref.len > 0)) return error.InvalidArgs;
                if (args.steps) |v| if (v != .integer or v.integer < 1 or v.integer > 60) return error.InvalidArgs;
            }
        },
        .wait => {
            if (args.delay_ms > 10_000 or args.selector.len > 1024) return error.InvalidArgs;
            const by_label = args.role.len > 0 or args.name.len > 0;
            const by_target = args.ref.len > 0 or args.selector.len > 0;
            if (args.event != null and (by_target or by_label or args.url_contains.len != 0)) return error.InvalidArgs;
            if (!std.mem.eql(u8, args.state, "visible") and !std.mem.eql(u8, args.state, "hidden") and !std.mem.eql(u8, args.state, "enabled")) return error.InvalidArgs;
            if ((by_target and by_label) or (args.ref.len > 0 and args.selector.len > 0)) return error.InvalidArgs;
            if (!by_target and !by_label and !std.mem.eql(u8, args.state, "visible")) return error.InvalidArgs;
        },
        .scroll => {
            if ((args.delta_x == 0 and args.delta_y == 0 and args.ref.len == 0) or
                !std.math.isFinite(args.delta_x) or !std.math.isFinite(args.delta_y) or
                @abs(args.delta_x) > 100_000 or @abs(args.delta_y) > 100_000) return error.InvalidArgs;
        },
    }
}

fn step(page: automation.Page, action: Action, args: Args) !Receipt {
    var result: Receipt = .{};
    const point = try coords(args.x, args.y);
    switch (action) {
        .focus => {
            try page.focusControl(args.ref);
            result.verified = true;
        },
        .check => {
            result.dispatched = try page.check(args.ref, args.checked.?);
            result.verified = true;
        },
        .click => try page.click(args.ref, point, args.count, args.button),
        .hover => try page.hover(args.ref, point),
        .drag => try page.drag(args.ref, point, args.to_ref, try coords(args.to_x, args.to_y), if (args.steps) |v| @intCast(v.integer) else 12),
        .scroll => try page.scroll(args.ref, point, args.delta_x, args.delta_y),
        .press => {
            const keys = try page.press(args.ref, args.keySpec());
            result.pressed = keys.count;
            result.dispatched = keys.count > 0;
            if (args.stop_when != null) {
                result.stopped = keys.stopped;
                result.verified = keys.stopped;
            }
        },
        .fill, .type => {
            const edit = try page.typeText(args.ref, args.text.?, args.submit, action == .fill, args.interval_ms);
            result.value = edit.value;
            result.matched = edit.matched;
            result.redacted = edit.redacted;
            result.verified = edit.matched orelse false;
        },
        .select => {
            const selection = try page.select(args.ref, .{ .label = args.label, .value = args.value, .index = args.index, .mode = args.mode });
            if (args.mode == .remove) result.deselected = selection.choice else result.selected = selection.choice;
            result.dispatched = selection.dispatched;
            result.verified = true;
        },
        .wait => {
            try page.delay(args.delay_ms);
            if (args.event) |event| {
                try page.waitEvent(event);
            } else if (args.delay_ms == 0 or args.name.len > 0 or args.role.len > 0 or args.ref.len > 0 or args.selector.len > 0 or args.url_contains.len > 0) {
                try page.wait(.{ .ref = args.ref, .role = args.role, .name = args.name, .selector = args.selector, .state = args.state, .url_contains = args.url_contains });
            }
            result = .{ .dispatched = false, .verified = true };
        },
    }
    if (args.expect) |expected| {
        try page.verify(expected);
        result.verified = true;
    }
    return result;
}

const Shot = struct {
    css_width: f64,
    css_height: f64,
    pixel_width: u32,
    pixel_height: u32,
    png_b64: []const u8,
};

fn screenshot(page: automation.Page) !Shot {
    const capture = try page.screenshot();
    const data = capture.data;
    if (data.len < 32) return error.InvalidCdpReply;
    var header: [24]u8 = undefined;
    std.base64.standard.Decoder.decode(&header, data[0..32]) catch return error.InvalidCdpReply;
    if (!std.mem.startsWith(u8, &header, "\x89PNG\r\n\x1a\n")) return error.InvalidCdpReply;
    return .{
        .css_width = capture.viewport.width,
        .css_height = capture.viewport.height,
        .pixel_width = std.mem.readInt(u32, header[16..20], .big),
        .pixel_height = std.mem.readInt(u32, header[20..24], .big),
        .png_b64 = data,
    };
}

const Observed = struct {
    snapshot: ?@import("../../browser/snapshot.zig").Snapshot = null,
    image: ?Shot = null,
    errorCode: ?[]const u8 = null,
};

fn readAfter(page: automation.Page, opts: Observation) !Observed {
    try page.delay(opts.delay_ms);
    if (opts.screenshot) return .{ .image = try screenshot(page) };
    return .{ .snapshot = try page.snapshot(.{
        .limit = opts.limit,
        .text_limit = opts.text_limit,
        .role = opts.role,
        .name = opts.name,
        .values = opts.values,
        .links = opts.links,
        .viewport_only = opts.viewport_only,
        .active_only = opts.active_only,
        .query = opts.query,
        .selector = opts.selector,
    }) };
}

// A read failure cannot invalidate the action receipt or justify replay.
fn observe(page: automation.Page, request: ?Observation) ?Observed {
    const opts = request orelse return null;
    return readAfter(page, opts) catch |err| .{ .errorCode = actionError(err)[0] };
}

// An action can fail after some input was delivered. If the caller asked for
// an observation, read once without re-dispatching any part of the action.
// Do not read after losing control, a disconnect or an invalid request.
fn observeFailure(page: automation.Page, opts: ?Observation, err: anyerror) ?Observed {
    const request = opts orelse return null;
    switch (err) {
        error.Obscured, error.Disabled, error.Unstable, error.NotVisible, error.FocusLost, error.StaleRef, error.SequenceInterrupted, error.SubmitSkipped, error.SubmitValueChanged, error.PostconditionNotMet, error.ValueMismatch, error.WaitTimeout => return observe(page, request),
        else => return null,
    }
}

fn stepFailure(a: Allocator, page: automation.Page, name: []const u8, opts: ?Observation, err: anyerror) ![]u8 {
    const after = observeFailure(page, opts, err) orelse return actionFailure(a, name, err);
    const reason = actionError(err);
    return std.json.Stringify.valueAlloc(a, .{
        .ok = false,
        .tool = name,
        .tab_id = page.tab_id,
        .errorCode = reason[0],
        .message = reason[1],
        .observation = after,
    }, .{ .emit_null_optional_fields = false });
}

fn navigationReply(a: Allocator, name: []const u8, page: automation.Page, args: Args, previous: ?u64) ![]u8 {
    const obs: ?Observed = if (args.observe != null) blk: {
        if (!std.mem.eql(u8, args.action, "stop")) {
            page.awaitNavigation(previous, std.mem.eql(u8, args.url, "about:blank") or args.action.len != 0) catch |err|
                break :blk Observed{ .errorCode = actionError(err)[0] };
        }
        break :blk observe(page, args.observe);
    } else null;
    return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = page.tab_id, .observation = obs }, .{ .emit_null_optional_fields = false });
}

fn batch(ctx: *const rpc.Ctx, thread: []const u8, page: automation.Page, name: []const u8, args: Args) ![]u8 {
    const a = ctx.a;
    const steps = args.steps orelse return error.InvalidArgs;
    if (steps != .array or steps.array.items.len == 0 or steps.array.items.len > 64) return error.InvalidArgs;
    const Plan = struct { action: Action, args: Args };
    var plans: [64]Plan = undefined;
    for (steps.array.items, 0..) |raw, i| {
        const item = std.json.parseFromValueLeaky(Args, page.a, raw, .{}) catch return error.InvalidArgs;
        const action = std.meta.stringToEnum(Action, item.action) orelse return error.InvalidArgs;
        try catalog.validateFields(a, item.action, raw, true);
        try checkStep(page.a, action, item);
        plans[i] = .{ .action = action, .args = item };
    }
    // Compact per-index receipts. Never retain intermediate page values in
    // a batch. Inspect the final state explicitly if it matters to the task.
    const Item = struct { dispatched: bool, verified: bool };
    var results: [64]Item = undefined;
    var completed: usize = 0;
    var stopped: ?bool = null;
    for (plans[0..steps.array.items.len], 0..) |plan, i| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var current = page;
        current.a = arena.allocator();
        current.wait_ms = plan.args.timeout_ms;
        const result = visibleStep(ctx, thread, current, plan.action, plan.args);
        if (result) |r| {
            if (r.matched != false) {
                results[i] = .{ .dispatched = r.dispatched, .verified = r.verified };
                completed = i + 1;
                if (r.stopped == true) {
                    stopped = true;
                    break;
                }
                continue;
            }
        } else |_| {}
        const failure: anyerror = if (result) |_| error.ValueMismatch else |err| err;
        const reason = actionError(failure);
        return std.json.Stringify.valueAlloc(a, .{
            .ok = false,
            .tool = name,
            .tab_id = page.tab_id,
            .completed = i,
            .failed_step = i + 1,
            .action = @tagName(plan.action),
            .errorCode = reason[0],
            .message = reason[1],
            .results = results[0..i],
            .observation = observeFailure(page, args.observe, failure),
        }, .{ .emit_null_optional_fields = false });
    }
    return std.json.Stringify.valueAlloc(a, .{
        .ok = true,
        .tool = name,
        .tab_id = page.tab_id,
        .completed = completed,
        .stopped = stopped,
        .results = results[0..completed],
        .observation = observe(page, args.observe),
    }, .{ .emit_null_optional_fields = false });
}

fn availableAttachments(ctx: *const rpc.Ctx, a: Allocator, thread_id: []const u8) !attachments.Available {
    const daemon = ctx.daemon;
    const data = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        daemon.actor_mu.lockUncancelable(io);
        defer daemon.actor_mu.unlock(io);
        break :blk (try daemon.store.getActiveRunJsonForThreadAlloc(thread_id)) orelse return .{};
    };
    defer daemon.allocator.free(data);
    return attachments.resolve(a, daemon.data_dir, thread_id, data);
}

/// The stdio bridge holds the original MCP request open. On each internal IPC
/// renewal it supplies the same transfer id. No renewal can create a handoff.
fn waitForUser(ctx: *const rpc.Ctx, name: []const u8, thread: []const u8, args: Args, slice: ?[]const u8) ![]u8 {
    const bm = &ctx.subs.browser;
    const a = ctx.a;
    const id: handoff.Id = if (slice != null and slice.?.len != 0) blk: {
        if (slice.?.len != 32) return actionFailure(a, name, error.InvalidArgs);
        break :blk slice.?[0..32].*;
    } else if (std.mem.eql(u8, name, "browser_handoff")) blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        ctx.daemon.actor_mu.lockUncancelable(io);
        defer ctx.daemon.actor_mu.unlock(io);
        const id = handoff.beginForRun(bm, thread, args.tab_id, args.reason, ownerRunLocked(ctx.daemon, thread)) catch |err| switch (err) {
            error.InvalidArgs => return failAlloc(a, name, "INVALID_ARGS", "Supply a tab_id and a short, single-line reason of 1 to 256 characters."),
            else => return actionFailure(a, name, err),
        };
        announceHandoffLocked(ctx.daemon, thread);
        break :blk id;
    } else handoff.current(bm, thread) catch |err| return actionFailure(a, name, err);
    const result = handoff.wait(bm, thread, id, &ctx.daemon.stopping, slice != null) catch |err| return actionFailure(a, name, err);
    return switch (result) {
        .pending => |key| std.json.Stringify.valueAlloc(a, .{ .handoff_pending = &key }, .{}),
        .returned => |tab| std.json.Stringify.valueAlloc(a, .{
            .ok = true,
            .tool = name,
            .ownership = "agent",
            .control_returned = true,
            .tab_id = tab,
            .next = "browser_snapshot",
        }, .{}),
    };
}

fn callTool(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const P = struct { ThreadID: []const u8 = "", name: []const u8 = "", args: ?std.json.Value = null, WaitSlice: ?[]const u8 = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    const name = std.mem.trim(u8, p.value.name, " \t\r\n");
    var known = false;
    for (tools) |t| known = known or std.mem.eql(u8, t.name, name);
    if (!known) return failAlloc(a, name, "UNKNOWN_TOOL", "Unknown browser tool. Call list_tools first.");

    if (p.value.args) |raw| {
        catalog.validateFields(a, name, raw, false) catch return actionFailure(a, name, error.InvalidArgs);
    } else if (!std.mem.eql(u8, name, "browser_status") and !std.mem.eql(u8, name, "browser_attachments") and !std.mem.eql(u8, name, "browser_wait_for_control")) return actionFailure(a, name, error.InvalidArgs);
    const args_json = if (p.value.args) |v| try std.json.Stringify.valueAlloc(a, v, .{}) else try a.dupe(u8, "{}");
    defer a.free(args_json);
    const args_p = std.json.parseFromSlice(Args, a, args_json, .{}) catch
        return failAlloc(a, name, "INVALID_ARGS", "The arguments do not match the tool schema.");
    defer args_p.deinit();
    const args = args_p.value;
    if (args.observe) |opts| opts.validate() catch |err| return actionFailure(a, name, err);
    const bm = &ctx.subs.browser;
    const thread_id = p.value.ThreadID;
    // Only consult the actor for a stopped thread. Never wait for the actor
    // while holding the browser lock, or hold it across browser I/O.
    if (handoff.taskStopped(bm, thread_id)) {
        const io = std.Io.Threaded.global_single_threaded.io();
        ctx.daemon.actor_mu.lockUncancelable(io);
        defer ctx.daemon.actor_mu.unlock(io);
        const run = ownerRunLocked(ctx.daemon, thread_id);
        handoff.checkNewRun(bm, thread_id, run) catch |err| return actionFailure(a, name, err);
    }
    if (catalog.waitsForUser(name))
        return waitForUser(ctx, name, thread_id, args, p.value.WaitSlice);

    const reply = try browserAction(ctx, thread_id, name, args, p.value.args);
    // A stop can race an observation, an action receipt, or a batch. Suppress
    // the stale result so the agent always sees the terminal browser signal.
    if (!handoff.taskStopped(bm, thread_id)) return reply;
    a.free(reply);
    return actionFailure(a, name, error.BrowserTaskStopped);
}

/// A hidden pane still follows the foreground conversation. No renderer
/// handshake for a headless client, a different conversation or an old GUI.
fn desktopFollows(ctx: *const rpc.Ctx, thread: []const u8) bool {
    if (thread.len == 0) return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    const last = ctx.daemon.last_gui_poll_ms.load(.monotonic);
    // An idle GUI renews its events request at least every four seconds.
    if (last < 0 or std.Io.Clock.awake.now(io).toMilliseconds() - last > 12_000) return false;
    const bm = &ctx.subs.browser;
    bm.mu.lockUncancelable(io);
    defer bm.mu.unlock(io);
    return std.mem.eql(u8, bm.watch_thread_id, thread);
}

/// Serialize changes of foreground tab. Never hold the actor across a wait
/// or acquire it under the browser lock. The GUI needs both to acknowledge.
fn presentPage(ctx: *const rpc.Ctx, thread: []const u8, page: automation.Page, opening: bool) !void {
    // A new tab can become the dock's default before the event arrives.
    // It still needs an actual frame, even if already in the streaming set.
    if (!opening and !desktopFollows(ctx, thread)) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const d = ctx.daemon;
    const bm = page.bm;
    bm.reveal_mu.lockUncancelable(io);
    defer bm.reveal_mu.unlock(io);
    {
        bm.mu.lockUncancelable(io);
        defer bm.mu.unlock(io);
        if (!std.mem.eql(u8, bm.watch_thread_id, thread)) return error.BrowserNotVisible;
        const tab = bm.findTabLocked(page.tab_id) orelse return error.TabNotFound;
        try bm.checkAgentTabLocked(tab, page.control_epoch);
        if (!opening) if (bm.visible_tabs) |tabs| if (tabs.contains(page.tab_id)) return;
        bm.reveal = .{ .id = bm.next_reveal, .tab_id = page.tab_id };
        bm.next_reveal += 1;
    }
    const announced = blk: {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        _ = d.store.emitEvent("browser.reveal", "browser", thread, "", 0, null) catch break :blk false;
        d.event_cv.broadcast(io);
        break :blk true;
    };
    bm.mu.lockUncancelable(io);
    defer bm.mu.unlock(io);
    defer bm.reveal = null;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 4000;
    while (announced and !d.stopping.load(.acquire)) {
        const tab = bm.findTabLocked(page.tab_id) orelse return error.TabNotFound;
        try bm.checkAgentTabLocked(tab, page.control_epoch);
        if (page.generation != bm.engine_generation) return error.EngineInterrupted;
        if (!std.mem.eql(u8, bm.watch_thread_id, thread)) break;
        if (bm.reveal == null) {
            if (bm.visible_tabs) |tabs| if (tabs.contains(page.tab_id)) return;
            break;
        }
        const left = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (left <= 0) break;
        bm.cdp_cv.waitTimeout(io, &bm.mu, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
    }
    return error.BrowserNotVisible;
}

fn visibleStep(ctx: *const rpc.Ctx, thread: []const u8, page: automation.Page, action: Action, args: Args) !Receipt {
    if (action != .wait) try presentPage(ctx, thread, page, false);
    return step(page, action, args);
}

fn browserAction(ctx: *const rpc.Ctx, thread_id: []const u8, name: []const u8, args: Args, raw: ?std.json.Value) ![]u8 {
    const a = ctx.a;
    const bm = &ctx.subs.browser;
    // Only the desktop can initiate a local file navigation. Browser tools
    // retain their existing web URL scope, even on a user-opened tab.
    if ((std.mem.eql(u8, name, "browser_open") or std.mem.eql(u8, name, "browser_navigate")) and
        shared.origin.isLocalFileUrl(args.url))
        return failAlloc(a, name, "URL_BLOCKED", "Browser tools cannot open local files.");

    if (std.mem.eql(u8, name, "browser_attachments")) {
        if (handoff.userInControl(bm, thread_id)) return actionFailure(a, name, error.UserInControl);
        var mem = std.heap.ArenaAllocator.init(a);
        defer mem.deinit();
        const files = try availableAttachments(ctx, mem.allocator(), thread_id);
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .attachments = files.metadata }, .{});
    }
    if (std.mem.eql(u8, name, "browser_status")) {
        const st = try bm.stateJsonForThreadAlloc(thread_id);
        defer bm.allocator.free(st);
        var clock: [32]u8 = undefined;
        const utc = @import("../../runtime/executor.zig").formatIsoNowBuf(&clock);
        const fields = try std.fmt.allocPrint(a, "\"utc\":\"{s}\",\"state\":{s}", .{ utc, st });
        defer a.free(fields);
        return okAlloc(a, name, fields);
    }
    if (std.mem.eql(u8, name, "browser_open")) {
        if (args.timeout_ms > 45_000 or (args.url.len != 0 and (args.ref.len != 0 or args.tab_id != 0)) or
            (args.url.len == 0 and (args.ref.len == 0 or args.tab_id == 0))) return actionFailure(a, name, error.InvalidArgs);
        var mem = std.heap.ArenaAllocator.init(a);
        defer mem.deinit();
        var resolved = args;
        if (args.ref.len > 0) {
            const source = automation.Page.acquire(bm, thread_id, args.tab_id, mem.allocator(), args.timeout_ms) catch |err|
                return actionFailure(a, name, err);
            defer source.release();
            resolved.url = source.link(args.ref) catch |err| return actionFailure(a, name, err);
        }
        if (!@import("../../browser/browser.zig").isUrlAllowed(resolved.url) or shared.origin.isLocalFileUrl(resolved.url))
            return failAlloc(a, name, "OPEN_FAILED", "UrlBlockedByPolicy");
        const show = desktopFollows(ctx, thread_id);
        const tab_id = bm.openAgentTab(thread_id, if (show) "about:blank" else resolved.url) catch |err| switch (err) {
            error.UserInControl, error.BrowserTaskStopped => return actionFailure(a, name, err),
            else => return failAlloc(a, name, "OPEN_FAILED", @errorName(err)),
        };
        if (!show and args.observe == null) return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = tab_id }, .{});
        const opened = automation.Page.acquire(bm, thread_id, tab_id, mem.allocator(), args.timeout_ms) catch |err|
            return if (show) actionFailure(a, name, err) else std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = tab_id, .observation = .{ .errorCode = actionError(err)[0] } }, .{});
        defer opened.release();
        if (show) {
            presentPage(ctx, thread_id, opened, true) catch |err| return actionFailure(a, name, err);
            if (!std.mem.eql(u8, resolved.url, "about:blank"))
                bm.navigateAgentTab(tab_id, resolved.url, opened.control_epoch) catch |err| return actionFailure(a, name, err);
        }
        return navigationReply(a, name, opened, resolved, null);
    }

    // The other tools act on a tab of this session.
    if (args.timeout_ms > 45_000 or (args.expect != null and args.expect.?.name.len == 0))
        return failAlloc(a, name, "INVALID_ARGS", "Use timeout_ms from 0 to 45000 and a nonempty expect.name.");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const page = automation.Page.acquireMode(bm, thread_id, args.tab_id, arena.allocator(), args.timeout_ms, std.mem.eql(u8, name, "browser_screenshot")) catch |err|
        return actionFailure(a, name, err);
    defer page.release();
    const tab_field = try std.fmt.allocPrint(a, "\"tab_id\":{d}", .{args.tab_id});
    defer a.free(tab_field);

    if (std.mem.eql(u8, name, "browser_navigate")) {
        presentPage(ctx, thread_id, page, false) catch |err| return actionFailure(a, name, err);
        const previous: ?u64 = if (args.observe != null) page.navigationMarker() catch null else null;
        if (args.action.len > 0 and args.url.len == 0) {
            for ([_][]const u8{ "back", "forward", "stop", "reload" }) |action| {
                if (!std.mem.eql(u8, action, args.action)) continue;
                bm.actionAgentTab(page.tab_id, action, page.control_epoch) catch |err| return actionFailure(a, name, err);
                return navigationReply(a, name, page, args, previous);
            }
        }
        if (args.action.len != 0 or args.url.len == 0) return failAlloc(a, name, "INVALID_ARGS", "url is required.");
        bm.navigateAgentTab(args.tab_id, args.url, page.control_epoch) catch |err| switch (err) {
            error.BrowserTaskStopped, error.UserInControl => return actionFailure(a, name, err),
            else => return failAlloc(a, name, "NAVIGATE_FAILED", @errorName(err)),
        };
        return navigationReply(a, name, page, args, previous);
    }
    if (std.mem.eql(u8, name, "browser_close")) {
        _ = bm.closeAgentTab(args.tab_id, page.control_epoch) catch |err| return actionFailure(a, name, err);
        return okAlloc(a, name, tab_field);
    }
    if (std.mem.eql(u8, name, "browser_snapshot")) {
        if (args.limit > 1000 or args.text_limit > 20_000 or (args.text_limit != 0 and args.text_limit < 4))
            return failAlloc(a, name, "INVALID_ARGS", "Use limit from 0 to 1000 and text_limit of 0 or 4 to 20000.");
        const snapshot = page.snapshot(.{
            .offset = args.offset,
            .limit = args.limit,
            .role = args.role,
            .name = args.name,
            .query = args.query,
            .text_offset = args.text_offset,
            .text_limit = args.text_limit,
            .values = args.values,
            .links = args.links,
            .bounds = args.bounds,
            .viewport_only = args.viewport_only,
            .active_only = args.active_only,
            .frame_id = args.frame_id,
            .selector = args.selector,
            .scope_ref = args.scope_ref,
        }) catch |err| return actionFailure(a, name, err);
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = args.tab_id, .snapshot = snapshot }, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, name, "browser_read_data")) {
        const result = page.readData(args.ref, args.origin, args.query, args.offset, args.limit) catch |err| return actionFailure(a, name, err);
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = page.tab_id, .data = result }, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, name, "browser_extract")) {
        const fields = raw.?.object;
        const rows = page.extract(args.selector, args.offset, .{
            .limit = if (fields.contains("limit")) args.limit else 30,
            .text_limit = if (fields.contains("text_limit")) args.text_limit else 700,
            .query = args.query,
            .links = args.links,
            .cells = args.cells,
            .labels = args.labels,
        }) catch |err| return actionFailure(a, name, err);
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = page.tab_id, .extraction = rows }, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, name, "browser_upload")) {
        const files = try availableAttachments(ctx, page.a, thread_id);
        const path = files.path(args.attachment_id) catch |err| return actionFailure(a, name, err);
        presentPage(ctx, thread_id, page, false) catch |err| return actionFailure(a, name, err);
        page.upload(args.origin, args.selector, path, args.picker_id) catch |err| return actionFailure(a, name, err);
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = page.tab_id, .dispatched = true, .verified = false, .attachment_id = args.attachment_id }, .{});
    }
    if (std.mem.eql(u8, name, "browser_inspect")) {
        if (args.limit == 0 or args.limit > 1000) return actionFailure(a, name, error.InvalidArgs);
        const details = page.inspect(args.ref, args.offset, args.limit, args.query) catch |err| return actionFailure(a, name, err);
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = page.tab_id, .element = details }, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, name, "browser_frames")) {
        const frames = page.frames() catch |err| return actionFailure(a, name, err);
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = name, .tab_id = page.tab_id, .tree = frames }, .{});
    }
    if (std.mem.eql(u8, name, "browser_dialog")) {
        const accept = args.accept orelse return actionFailure(a, name, error.InvalidArgs);
        if (args.id == 0) return actionFailure(a, name, error.InvalidArgs);
        presentPage(ctx, thread_id, page, false) catch |err| return actionFailure(a, name, err);
        if (std.mem.eql(u8, args.kind, "file_picker")) {
            if (accept or args.text != null) return actionFailure(a, name, error.InvalidArgs);
            bm.answerAgentFilePicker(page.tab_id, args.id, &.{}, page.control_epoch) catch |err| return actionFailure(a, name, err);
        } else if (std.mem.eql(u8, args.kind, "dialog")) {
            bm.answerAgentDialog(page.tab_id, args.id, accept, args.text orelse "", page.control_epoch) catch |err| return actionFailure(a, name, err);
        } else return actionFailure(a, name, error.InvalidArgs);
        page.waitPromptClosed(args.id, std.mem.eql(u8, args.kind, "file_picker")) catch |err| return actionFailure(a, name, err);
        return okAlloc(a, name, tab_field);
    }
    if (std.mem.eql(u8, name, "browser_batch")) {
        return batch(ctx, thread_id, page, name, args) catch |err| return actionFailure(a, name, err);
    }
    if (std.meta.stringToEnum(Action, name["browser_".len..])) |action| {
        checkStep(page.a, action, args) catch |err| return actionFailure(a, name, err);
        const r = visibleStep(ctx, thread_id, page, action, args) catch |err| return stepFailure(a, page, name, args.observe, err);
        return std.json.Stringify.valueAlloc(a, .{
            .ok = true,
            .tool = name,
            .tab_id = args.tab_id,
            .dispatched = r.dispatched,
            .verified = r.verified,
            .value = r.value,
            .matched = r.matched,
            .redacted = r.redacted,
            .selected = r.selected,
            .deselected = r.deselected,
            .pressed = r.pressed,
            .stopped = r.stopped,
            .observation = observe(page, args.observe),
        }, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, name, "browser_screenshot")) {
        const pic = screenshot(page) catch |err| return actionFailure(a, name, err);
        return std.json.Stringify.valueAlloc(a, .{
            .ok = true,
            .tool = name,
            .tab_id = page.tab_id,
            .css_width = pic.css_width,
            .css_height = pic.css_height,
            .pixel_width = pic.pixel_width,
            .pixel_height = pic.pixel_height,
            .png_b64 = pic.png_b64,
        }, .{});
    }
    return failAlloc(a, name, "UNKNOWN_TOOL", "Unknown browser tool. Call list_tools first.");
}

test {
    _ = @import("browser_tests.zig");
}
