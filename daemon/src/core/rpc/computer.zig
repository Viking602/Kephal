//! computer.* RPC methods behind the computer-use MCP bridge (`kephal computer-mcp`).
//! `computer.list_tools` stays in `actor.zig`. `computer.call_tool` implements Kephal's
//! guarded CUA facade (referencing Cindy's `packages/lizi-mcps/src/computer/server.ts`
//! and `apps/desktop/src/main/mcp-integrations/computer-contract.ts`):
//! - Compatibility alias normalization (`app` -> `process_name`, key names, `screenshot`)
//! - Session-level hotkey blocklist (`HOTKEY_BLOCKED`)
//! - Meta-control handling (`session_goal`, `observe` auto-readback, `postcondition` verification)
//! - Host-only filter stripping + post-filtering (`list_windows`, `list_apps`)
//! - Driver schema-aware argument adaptation (`additionalProperties: false` safety)
//! - Persistent per-thread `cua-driver mcp` session pool (no write-tool blind replay)
const std = @import("std");
const shared = @import("shared");
const rpc = @import("registry.zig");
const cua = @import("../../cua/cua.zig");
const driver_mcp = @import("../../cua/driver_mcp.zig");
const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;

pub const methods = [_]rpc.Method{
    .{ .method = "computer.call_tool", .handle = callTool, .blocking = true },
    .{ .method = "computer.displays", .handle = displays },
};

fn previewEpochLocked(ctx: *const rpc.Ctx, thread: []const u8) u64 {
    const lease = ctx.daemon.thread_leases.get(thread) orelse return 0;
    return if (lease.cancelling) 0 else lease.epoch;
}

fn displays(ctx: *const rpc.Ctx) ![]u8 {
    const params = try ctx.parse(shared.protocol.ThreadParams);
    defer params.deinit();
    const thread = params.value.ThreadID;
    const epoch = previewEpochLocked(ctx, thread);
    var windows: std.ArrayList(u32) = .empty;
    defer windows.deinit(ctx.a);
    const ids = try driver_mcp.displayIdsAlloc(ctx.a, thread, epoch, &windows);
    defer ctx.a.free(ids);
    return std.json.Stringify.valueAlloc(ctx.a, shared.protocol.ComputerDisplays{
        .epoch = epoch,
        .display_ids = ids,
        .window_ids = windows.items,
    }, .{});
}

/// Share one budget across the action, reconnect and readback. IPC times out at 120 s.
const driver_timeout_ms: i64 = 90_000;

/// A tool failure that the agent can read and act on (not an RPC error).
fn failAlloc(a: Allocator, tool: []const u8, code: []const u8, message: []const u8, hint: ?[]const u8) ![]u8 {
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "ok", false);
    try rb.fieldString(a, &f, "tool", tool);
    try rb.fieldString(a, &f, "errorCode", code);
    try rb.fieldString(a, &f, "message", message);
    if (hint) |h| try rb.fieldString(a, &f, "hint", h);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn responseAlloc(a: Allocator, ok: bool, tool: []const u8, key: []const u8, raw: []const u8) ![]u8 {
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "ok", ok);
    try rb.fieldString(a, &f, "tool", tool);
    try rb.fieldRaw(a, &f, key, raw);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn isPostcheckActionTool(name: []const u8) bool {
    const allowed = [_][]const u8{
        "click",     "double_click", "right_click",    "drag",
        "type_text", "set_value",    "press_key",      "hotkey",
        "scroll",    "invoke_menu",  "bring_to_front", "set_window_frame",
    };
    for (allowed) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

// ── Compatibility Alias Normalization & Session Hotkey Blocklist ─────────────

fn normalizeDriverKey(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, " ")) return "space";
    const t = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(t, "arrowdown")) return "down";
    if (std.ascii.eqlIgnoreCase(t, "arrowup")) return "up";
    if (std.ascii.eqlIgnoreCase(t, "arrowleft")) return "left";
    if (std.ascii.eqlIgnoreCase(t, "arrowright")) return "right";
    if (std.ascii.eqlIgnoreCase(t, "spacebar")) return "space";
    return raw;
}

fn canonicalHotkeyToken(a: Allocator, raw: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "command") or std.ascii.eqlIgnoreCase(t, "meta")) return "cmd";
    if (std.ascii.eqlIgnoreCase(t, "super") or std.ascii.eqlIgnoreCase(t, "windows")) return "win";
    if (std.ascii.eqlIgnoreCase(t, "control")) return "ctrl";
    if (std.ascii.eqlIgnoreCase(t, "option") or std.ascii.eqlIgnoreCase(t, "opt")) return "alt";
    if (std.ascii.eqlIgnoreCase(t, "del")) return "delete";
    if (std.ascii.eqlIgnoreCase(t, "escape")) return "esc";
    const lower = try a.alloc(u8, t.len);
    for (t, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    return lower;
}

const blocked_session_chords = [_][]const u8{
    "alt+cmd+ctrl+eject",
    "alt+cmd+ctrl+power",
    "alt+cmd+eject",
    "alt+cmd+power",
    "alt+cmd+q+shift",
    "alt+ctrl+delete",
    "cmd+ctrl+eject",
    "cmd+ctrl+power",
    "cmd+ctrl+q",
    "cmd+q+shift",
    "ctrl+eject",
    "ctrl+eject+shift",
    "ctrl+power",
    "ctrl+power+shift",
    "l+win",
};

/// Returns the canonical blocked chord string if `hotkey` or `press_key` attempts a
/// lock/logout/sleep/shutdown session shortcut (matching Cindy's `SESSION_HOTKEY_BLOCKLIST`).
pub fn blockedSessionHotkeyAlloc(a: Allocator, name: []const u8, args: *const std.json.ObjectMap) !?[]u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, name, "hotkey")) {
        const kv = args.get("keys") orelse return null;
        if (kv != .array) return null;
        for (kv.array.items) |it| {
            if (it != .string) return null;
            var sp = std.mem.splitScalar(u8, it.string, '+');
            while (sp.next()) |part| {
                const tok = try canonicalHotkeyToken(a, part);
                if (tok.len > 0) try appendUniqueStr(a, &tokens, tok);
            }
        }
    } else if (std.mem.eql(u8, name, "press_key")) {
        const kv = args.get("key") orelse return null;
        if (kv != .string) return null;
        if (args.get("modifiers")) |mv| if (mv == .array) {
            for (mv.array.items) |it| {
                if (it != .string) return null;
                var sp = std.mem.splitScalar(u8, it.string, '+');
                while (sp.next()) |part| {
                    const tok = try canonicalHotkeyToken(a, part);
                    if (tok.len > 0) try appendUniqueStr(a, &tokens, tok);
                }
            }
        };
        var sp = std.mem.splitScalar(u8, kv.string, '+');
        while (sp.next()) |part| {
            const tok = try canonicalHotkeyToken(a, part);
            if (tok.len > 0) try appendUniqueStr(a, &tokens, tok);
        }
    } else {
        return null;
    }

    if (tokens.items.len == 0) return null;
    std.mem.sort([]const u8, tokens.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.lessThan);
    const chord = try std.mem.join(a, "+", tokens.items);
    for (blocked_session_chords) |b| {
        if (std.mem.eql(u8, chord, b)) return chord;
    }
    return null;
}

fn appendUniqueStr(a: Allocator, list: *std.ArrayList([]const u8), val: []const u8) !void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, val)) return;
    try list.append(a, val);
}

fn normalizeCompatibilityArgs(a: Allocator, name: []const u8, args: *std.json.ObjectMap) !?[]const u8 {
    if (std.mem.eql(u8, name, "list_windows")) {
        if (args.get("app")) |av| if (av == .string) {
            if (args.get("process_name")) |pv| {
                if (pv == .string and !std.mem.eql(u8, pv.string, av.string)) {
                    return "Conflicting arguments: both app and process_name were provided with different values.";
                }
            } else {
                try args.put(a, "process_name", av);
            }
            _ = args.swapRemove("app");
        };
    } else if (std.mem.eql(u8, name, "press_key")) {
        if (args.get("key")) |kv| if (kv == .string) {
            const norm = normalizeDriverKey(kv.string);
            if (!std.mem.eql(u8, norm, kv.string)) {
                try args.put(a, "key", .{ .string = norm });
            }
        };
    } else if (std.mem.eql(u8, name, "hotkey")) {
        if (args.getPtr("keys")) |kv| if (kv.* == .array) {
            for (kv.array.items) |*it| {
                if (it.* == .string) {
                    const norm = normalizeDriverKey(it.string);
                    if (!std.mem.eql(u8, norm, it.string)) it.* = .{ .string = norm };
                }
            }
        };
    } else if (std.mem.eql(u8, name, "get_window_state")) {
        if (args.get("screenshot")) |sv| if (sv == .bool) {
            if (args.get("capture_mode")) |cm| if (sv.bool and cm == .string and (std.mem.eql(u8, cm.string, "som") or std.mem.eql(u8, cm.string, "ax"))) {
                return "Conflicting arguments: screenshot:true conflicts with capture_mode.";
            };
            if (args.get("include_screenshot")) |v| {
                if (v != .bool or v.bool != sv.bool) return "Conflicting arguments: screenshot and include_screenshot differ.";
            } else try args.put(a, "include_screenshot", sv);
            _ = args.swapRemove("screenshot");
        };
    }
    return null;
}

// ── Driver Schema Adaptation (Cindy `computer-contract.ts`) ──────────────────

const DriverSchema = struct {
    found: bool = false,
    additional_properties_false: bool = false,
    props: ?std.json.ObjectMap = null,

    fn hasProp(self: DriverSchema, key: []const u8) bool {
        if (self.props) |p| return p.get(key) != null;
        return false;
    }
};

fn parseDriverToolSchema(a: Allocator, tools_list_json: []const u8, tool_name: []const u8) DriverSchema {
    if (tools_list_json.len == 0) return .{};
    const parsed = std.json.parseFromSlice(std.json.Value, a, tools_list_json, .{}) catch return .{};
    if (parsed.value != .object) return .{};
    const tools_v = parsed.value.object.get("tools") orelse return .{};
    if (tools_v != .array) return .{};
    for (tools_v.array.items) |it| {
        if (it != .object) continue;
        const nv = it.object.get("name") orelse continue;
        if (nv != .string or !std.mem.eql(u8, nv.string, tool_name)) continue;
        const schema_v = it.object.get("inputSchema") orelse return .{ .found = true };
        if (schema_v != .object) return .{ .found = true };
        const ap_false = if (schema_v.object.get("additionalProperties")) |ap| (ap == .bool and !ap.bool) else false;
        const props = if (schema_v.object.get("properties")) |pv| (if (pv == .object) pv.object else null) else null;
        return .{
            .found = true,
            .additional_properties_false = ap_false,
            .props = props,
        };
    }
    return .{};
}

const compat_optional_fields = [_][]const u8{
    "delivery_mode",
    "electron_debugging_port",
    "webkit_inspector_port",
    "creates_new_application_instance",
    "debug_image_out",
    "start_minimized",
    "session_goal",
    "session",
};

fn adaptDriverArgs(a: Allocator, name: []const u8, args: *std.json.ObjectMap, schema: DriverSchema) !void {
    if (std.mem.eql(u8, name, "get_window_state") and schema.found) {
        const want_shot: bool = blk: {
            if (args.get("include_screenshot")) |v| if (v == .bool) break :blk v.bool;
            if (args.get("capture_mode")) |v| if (v == .string and std.mem.eql(u8, v.string, "ax")) break :blk false;
            break :blk true;
        };
        if (schema.hasProp("include_screenshot")) {
            try args.put(a, "include_screenshot", .{ .bool = want_shot });
            _ = args.swapRemove("capture_mode");
        } else if (schema.hasProp("capture_mode")) {
            _ = args.swapRemove("include_screenshot");
            if (args.get("capture_mode") == null) {
                try args.put(a, "capture_mode", .{ .string = if (want_shot) "vision" else "ax" });
            }
        }
        if (schema.hasProp("max_elements") and args.get("max_elements") == null) {
            try args.put(a, "max_elements", .{ .integer = 200 });
        }
        if (schema.hasProp("max_depth") and args.get("max_depth") == null) {
            try args.put(a, "max_depth", .{ .integer = 15 });
        }
        if (schema.hasProp("tree_format")) {
            if (args.get("tree_format") == null) try args.put(a, "tree_format", .{ .string = "both" });
        } else {
            _ = args.swapRemove("tree_format");
        }
        if (!schema.hasProp("since")) _ = args.swapRemove("since");
    }

    if (schema.found) {
        if (args.get("element_index")) |ei| {
            if (!schema.hasProp("element_index") and schema.hasProp("element_token")) {
                if (args.get("element_token") == null) {
                    if (args.get("snapshot_id")) |sid| if (sid == .string and sid.string.len > 0 and ei == .integer) {
                        const tok = try std.fmt.allocPrint(a, "{s}:{d}", .{ sid.string, ei.integer });
                        try args.put(a, "element_token", .{ .string = tok });
                    };
                }
                _ = args.swapRemove("element_index");
            }
        }
        if (!schema.hasProp("snapshot_id")) _ = args.swapRemove("snapshot_id");

        if (schema.additional_properties_false or schema.props != null) {
            for (compat_optional_fields) |field| {
                if (args.get(field) != null and !schema.hasProp(field)) {
                    _ = args.swapRemove(field);
                }
            }
        }
    }
}

// ── Host-Side Filtering (`list_windows`, `list_apps`) ────────────────────────

const WindowFilter = struct {
    query: []const u8 = "",
    process_name: []const u8 = "",
    workspace_root: []const u8 = "",

    fn active(self: WindowFilter) bool {
        return self.query.len > 0 or self.process_name.len > 0 or self.workspace_root.len > 0;
    }
};

const AppFilter = struct {
    query: []const u8 = "",
    running_only: bool = false,

    fn active(self: AppFilter) bool {
        return self.query.len > 0 or self.running_only;
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn objStrField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    if (obj.get(key)) |v| if (v == .string) return v.string;
    return "";
}

const DisplayAction = enum { create, list, remove };

fn displayId(obj: std.json.ObjectMap) ?u32 {
    const id = obj.get("display_id") orelse return null;
    if (id != .integer or id.integer <= 0) return null;
    return std.math.cast(u32, id.integer);
}

fn displayAction(args: std.json.ObjectMap) ?DisplayAction {
    const action = std.meta.stringToEnum(DisplayAction, objStrField(args, "action")) orelse return null;
    switch (action) {
        .list => if (args.count() != 1) return null,
        .remove => if (args.count() != 2 or displayId(args) == null) return null,
        .create => {
            var it = args.iterator();
            while (it.next()) |arg| {
                const key = arg.key_ptr.*;
                const val = arg.value_ptr.*;
                if (std.mem.eql(u8, key, "action")) continue;
                if (std.mem.eql(u8, key, "name") and val == .string) continue;
                if (!std.mem.eql(u8, key, "width") and !std.mem.eql(u8, key, "height")) return null;
                if (val != .integer or val.integer < 640 or val.integer > 7680) return null;
            }
        },
    }
    return action;
}

fn windowMatchesFilter(item: std.json.Value, flt: WindowFilter) bool {
    if (item != .object) return true;
    const o = item.object;
    const app = objStrField(o, "app_name");
    const app_alt = objStrField(o, "app");
    const proc = objStrField(o, "process_name");
    const title = objStrField(o, "title");
    const bundle = objStrField(o, "bundle_id");
    const exe = objStrField(o, "executable");
    const cmd = objStrField(o, "command");
    const ws = objStrField(o, "workspace_root");

    if (flt.process_name.len > 0) {
        const needle = if (std.ascii.endsWithIgnoreCase(flt.process_name, ".exe"))
            flt.process_name[0 .. flt.process_name.len - 4]
        else
            flt.process_name;
        const ok = containsIgnoreCase(app, needle) or
            containsIgnoreCase(app_alt, needle) or
            containsIgnoreCase(proc, needle) or
            containsIgnoreCase(exe, needle);
        if (!ok) return false;
    }
    if (flt.workspace_root.len > 0) {
        const ok = containsIgnoreCase(ws, flt.workspace_root) or
            containsIgnoreCase(title, flt.workspace_root) or
            containsIgnoreCase(cmd, flt.workspace_root);
        if (!ok) return false;
    }
    if (flt.query.len > 0) {
        var tokens = std.mem.tokenizeAny(u8, flt.query, " \t");
        while (tokens.next()) |tok| {
            const ok = containsIgnoreCase(title, tok) or
                containsIgnoreCase(app, tok) or
                containsIgnoreCase(app_alt, tok) or
                containsIgnoreCase(proc, tok) or
                containsIgnoreCase(bundle, tok) or
                containsIgnoreCase(exe, tok) or
                containsIgnoreCase(cmd, tok);
            if (!ok) return false;
        }
    }
    return true;
}

fn appMatchesFilter(item: std.json.Value, flt: AppFilter) bool {
    if (item != .object) return true;
    const o = item.object;
    if (flt.running_only) {
        const running = blk: {
            if (o.get("running")) |v| if (v == .bool) break :blk v.bool;
            if (o.get("is_running")) |v| if (v == .bool) break :blk v.bool;
            if (o.get("pid")) |v| if (v == .integer and v.integer > 0) break :blk true;
            break :blk false;
        };
        if (!running) return false;
    }
    if (flt.query.len > 0) {
        const name = objStrField(o, "name");
        const disp = objStrField(o, "display_name");
        const bundle = objStrField(o, "bundle_id");
        const aumid = objStrField(o, "aumid");
        const exe = objStrField(o, "executable");
        const path = objStrField(o, "path");
        const ok = containsIgnoreCase(name, flt.query) or
            containsIgnoreCase(disp, flt.query) or
            containsIgnoreCase(bundle, flt.query) or
            containsIgnoreCase(aumid, flt.query) or
            containsIgnoreCase(exe, flt.query) or
            containsIgnoreCase(path, flt.query) or
            containsIgnoreCase(objStrField(o, "launch_path"), flt.query);
        if (!ok) return false;
    }
    return true;
}

/// Filter a driver list and replace its unfiltered text summary.
fn applyHostFilterAlloc(
    a: Allocator,
    raw_result_json: []const u8,
    win_flt: WindowFilter,
    app_flt: AppFilter,
    display_session: ?*driver_mcp.DriverSession,
) !?[]u8 {
    if (!win_flt.active() and !app_flt.active() and display_session == null) return null;
    var result = std.json.parseFromSliceLeaky(std.json.Value, a, raw_result_json, .{}) catch return null;
    if (result != .object) return null;
    const key = if (display_session != null) "displays" else if (win_flt.active()) "windows" else "apps";
    // New drivers put the list in structuredContent and repeat unfiltered titles in prose.
    const structured = result.object.get("structuredContent");
    var data = structured orelse legacy: {
        const content = result.object.get("content") orelse return null;
        if (content != .array or content.array.items.len == 0) return null;
        const first = content.array.items[0];
        if (first != .object) return null;
        break :legacy std.json.parseFromSliceLeaky(std.json.Value, a, objStrField(first.object, "text"), .{}) catch return null;
    };
    if (data != .object) return null;
    const list = data.object.getPtr(key) orelse return null;
    if (list.* != .array) return null;
    var count: usize = 0;
    for (list.array.items) |item| {
        if (display_session) |sess| {
            if (item != .object) return null;
            if (!sess.display_ids.contains(displayId(item.object) orelse return null)) continue;
        } else if (win_flt.active()) {
            if (!windowMatchesFilter(item, win_flt)) continue;
        } else if (!appMatchesFilter(item, app_flt)) continue;
        list.array.items[count] = item;
        count += 1;
    }
    list.array.shrinkRetainingCapacity(count);
    // The driver can retire a display on idle while its MCP connection is still alive.
    if (display_session) |sess| {
        var missing: std.ArrayList(u32) = .empty;
        defer missing.deinit(a);
        var ids = sess.display_ids.keyIterator();
        while (ids.next()) |id| {
            for (list.array.items) |item| {
                if (displayId(item.object) == id.*) break;
            } else try missing.append(a, id.*);
        }
        for (missing.items) |id| sess.recordDisplay(id, null);
    }
    const summary = if (structured != null)
        try std.fmt.allocPrint(a, "{d} matching {s}. See structuredContent.", .{ count, key })
    else
        try std.json.Stringify.valueAlloc(a, data, .{});
    var block: std.json.Value = .{ .object = .empty };
    try block.object.put(a, "type", .{ .string = "text" });
    try block.object.put(a, "text", .{ .string = summary });
    var content = std.json.Array.init(a);
    try content.append(block);
    try result.object.put(a, "content", .{ .array = content });
    return try std.json.Stringify.valueAlloc(a, result, .{});
}

fn resultIsError(a: Allocator, raw_result_json: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw_result_json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    if (parsed.value.object.get("isError")) |v| if (v == .bool) return v.bool;
    return false;
}

// ── Main RPC Handler ─────────────────────────────────────────────────────────

/// Run one tool of the computer-use catalog (`computer.list_tools`).
/// `status` and `check_permissions` are answered by the daemon; all other tools go
/// through the facade (normalization, guards, schema adaptation, host filtering,
/// optional `observe`/`postcondition` readback) to the persistent driver session pool.
fn callTool(ctx: *const rpc.Ctx) ![]u8 {
    const out_a = ctx.a;
    const d = ctx.daemon;
    var arena = std.heap.ArenaAllocator.init(out_a);
    defer arena.deinit();
    const a = arena.allocator();

    const P = struct { ThreadID: []const u8 = "", name: []const u8 = "", args: ?std.json.Value = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    const name = std.mem.trim(u8, p.value.name, " \t\r\n");
    if (name.len == 0) return error.InvalidParams;
    const read_only = try cua.toolReadOnly(a, name, p.value.args) orelse return failAlloc(out_a, name, "UNKNOWN_TOOL", "Unknown computer tool. Call list_tools first.", null);

    var tool_epoch: u64 = 0;
    const settings = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        tool_epoch = previewEpochLocked(ctx, p.value.ThreadID);
        break :blk try a.dupe(u8, d.settings_json);
    };
    const ex = try cua.extractConfigAlloc(a, settings);

    if (std.mem.eql(u8, name, "status") or std.mem.eql(u8, name, "check_permissions")) {
        const st = try cua.stateJsonAlloc(a, ex.cfg);
        return responseAlloc(out_a, true, name, "data", st);
    }
    if (!ex.cfg.enabled) {
        return failAlloc(
            out_a,
            name,
            "DISABLED",
            "Computer use is turned off in Kephal settings.",
            "Ask the user to enable Computer Automation in Kephal Settings > Automation, then retry.",
        );
    }
    const bin = (try cua.resolveDriverBinaryAlloc(a, ex.cfg.driver_path)) orelse
        return failAlloc(
            out_a,
            name,
            "DRIVER_NOT_FOUND",
            "The computer-use driver is not installed.",
            "Ask the user to install cua-driver in Kephal Settings > Automation.",
        );

    // Clone incoming args object into arena-owned ObjectMap for mutation.
    var work_args: std.json.ObjectMap = .empty;
    if (p.value.args) |av| {
        if (av != .object) return failAlloc(out_a, name, "INVALID_ARGS", "args must be an object.", null);
        work_args = try av.object.clone(a);
    }

    // 1. Compatibility alias normalization
    if (try normalizeCompatibilityArgs(a, name, &work_args)) |conflict_msg| {
        return failAlloc(out_a, name, "INVALID_ARGS", conflict_msg, null);
    }

    // 2. Session hotkey blocklist
    if (try blockedSessionHotkeyAlloc(a, name, &work_args)) |chord| {
        const msg = try std.fmt.allocPrint(
            a,
            "The shortcut {s} locks, logs out or sleeps this computer. Kephal does not send session-level shortcuts; nothing was dispatched.",
            .{chord},
        );
        return failAlloc(
            out_a,
            name,
            "HOTKEY_BLOCKED",
            msg,
            "Act on the target window instead (close it, quit the app via its menu, or report that the step needs the user).",
        );
    }

    // 3. Extract meta controls (`session_goal`, `observe`, `postcondition`) before driver dispatch
    _ = work_args.swapRemove("session_goal");
    const display: ?DisplayAction = if (std.mem.eql(u8, name, "agent_display"))
        displayAction(work_args) orelse return failAlloc(out_a, name, "INVALID_ARGS", "Use create with optional name and 640–7680 pixel dimensions, list without options, or remove with a positive display_id.", null)
    else
        null;
    if (display != null and std.mem.trim(u8, p.value.ThreadID, " \t\r\n").len == 0) {
        return failAlloc(out_a, name, "THREAD_REQUIRED", "Virtual displays require a thread-bound computer session.", null);
    }

    var observe_obj: ?std.json.ObjectMap = null;
    if (work_args.get("observe")) |ov| {
        if (ov != .null) {
            if (ov != .object) return failAlloc(out_a, name, "INVALID_ARGS", "observe must be an object.", null);
            observe_obj = ov.object;
        }
        _ = work_args.swapRemove("observe");
    }

    var postcondition_arr: ?std.json.Value = null;
    if (work_args.get("postcondition")) |pv| {
        if (pv != .null) {
            if (pv != .array or pv.array.items.len == 0 or pv.array.items.len > 8) {
                return failAlloc(out_a, name, "INVALID_ARGS", "postcondition must be an array of 1..8 predicates.", null);
            }
            postcondition_arr = pv;
        }
        _ = work_args.swapRemove("postcondition");
    }

    if (observe_obj != null and postcondition_arr != null) {
        return failAlloc(out_a, name, "INVALID_ARGS", "Use observe for a fresh snapshot or postcondition for an assertion, not both.", null);
    }
    if (observe_obj != null or postcondition_arr != null) {
        if (!isPostcheckActionTool(name)) {
            const msg = try std.fmt.allocPrint(a, "{s} does not support observe/postcondition.", .{name});
            return failAlloc(out_a, name, "INVALID_ARGS", msg, null);
        }
        const has_pid = if (work_args.get("pid")) |v| (v == .integer) else false;
        const has_wid = if (work_args.get("window_id")) |v| (v == .integer) else false;
        if (!has_pid or !has_wid) {
            return failAlloc(out_a, name, "INVALID_ARGS", "observe/postcondition requires integer pid and window_id.", null);
        }
    }

    // Remember pid/window_id before adaptation for optional post-action readback.
    const saved_pid: ?i64 = if (work_args.get("pid")) |v| (if (v == .integer) v.integer else null) else null;
    const saved_wid: ?i64 = if (work_args.get("window_id")) |v| (if (v == .integer) v.integer else null) else null;

    // 4. Checkout persistent driver session (reuses live `cua-driver mcp` per thread!)
    const deadline = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds() + driver_timeout_ms;
    var sess = driver_mcp.checkoutSession(p.value.ThreadID, bin) catch |err|
        return failAlloc(out_a, name, "DRIVER_FAILED", @errorName(err), null);
    var healthy = true;
    defer if (healthy) driver_mcp.checkinSession(sess) else sess.destroy();

    const driver_schema = parseDriverToolSchema(a, sess.toolsListJson(), name);
    if (display) |action| {
        if (!driver_schema.found) return failAlloc(out_a, name, "UNSUPPORTED_TOOL", "The connected driver does not advertise agent_display.", "Check for a driver update in Settings > Automation.");
        if (action == .remove and !sess.display_ids.contains(displayId(work_args).?)) {
            return failAlloc(out_a, name, "DISPLAY_NOT_OWNED", "This driver session does not own that display.", "Use agent_display with action list to see this session's displays.");
        }
        if (action == .create) try sess.reserveDisplay();
    }

    // 5. Extract host-only filter fields (stripped if not advertised by driver)
    var win_flt: WindowFilter = .{};
    var app_flt: AppFilter = .{};
    if (std.mem.eql(u8, name, "list_windows")) {
        if (work_args.get("query")) |v| if (v == .string) {
            win_flt.query = std.mem.trim(u8, v.string, " \t\r\n");
        };
        if (work_args.get("process_name")) |v| if (v == .string) {
            win_flt.process_name = std.mem.trim(u8, v.string, " \t\r\n");
        };
        if (work_args.get("workspace_root")) |v| if (v == .string) {
            win_flt.workspace_root = std.mem.trim(u8, v.string, " \t\r\n");
        };
        for ([_][]const u8{ "query", "process_name", "workspace_root" }) |hk| {
            if (!driver_schema.hasProp(hk)) _ = work_args.swapRemove(hk);
        }
    } else if (std.mem.eql(u8, name, "list_apps")) {
        if (work_args.get("query")) |v| if (v == .string) {
            app_flt.query = std.mem.trim(u8, v.string, " \t\r\n");
        };
        if (work_args.get("running_only")) |v| if (v == .bool) {
            app_flt.running_only = v.bool;
        };
        for ([_][]const u8{ "query", "running_only", "include_system" }) |hk| {
            if (!driver_schema.hasProp(hk)) _ = work_args.swapRemove(hk);
        }
    }

    // 6. Adapt arguments to the installed driver's advertised schema
    try adaptDriverArgs(a, name, &work_args, driver_schema);
    const args_json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = work_args }, .{});

    // 7. Dispatch to pooled driver (read-only retries once on disconnect; write never replays)
    const raw_result = driver_mcp.callWithRetryAlloc(&sess, a, name, args_json, read_only, deadline) catch |err| {
        healthy = false;
        if (err == driver_mcp.Error.ActionOutcomeUnknown) {
            return failAlloc(
                out_a,
                name,
                "ACTION_OUTCOME_UNKNOWN",
                "cua-driver disconnected during write tool; action outcome is unknown and was NOT replayed.",
                if (display != null) "Check the display state before taking further action. Do not repeat the request automatically." else "Re-observe the target window with get_window_state before deciding whether to retry.",
            );
        }
        return failAlloc(out_a, name, "DRIVER_FAILED", @errorName(err), null);
    };

    // 8. Record successful display mutations before filtering driver-wide lists.
    if (resultIsError(a, raw_result)) return responseAlloc(out_a, false, name, "result", raw_result);
    const previous_count = sess.display_ids.count();
    if (display == .create) {
        const created = std.json.parseFromSliceLeaky(struct { structuredContent: struct { display_id: u32 } }, a, raw_result, .{ .ignore_unknown_fields = true }) catch null;
        if (created == null or created.?.structuredContent.display_id == 0) {
            healthy = false;
            return failAlloc(out_a, name, "ACTION_OUTCOME_UNKNOWN", "The driver did not return a display ID. Creation was not replayed.", null);
        }
        sess.recordDisplay(created.?.structuredContent.display_id, tool_epoch);
    } else if (display == .remove) {
        sess.recordDisplay(displayId(work_args).?, null);
    }
    const final_result = (try applyHostFilterAlloc(a, raw_result, win_flt, app_flt, if (display == .list) sess else null)) orelse
        if (display == .list) return failAlloc(out_a, name, "DRIVER_FAILED", "Cannot read the driver's display list.", null) else raw_result;
    const wid = saved_wid orelse 0;
    const new_target = wid > 0 and wid <= std.math.maxInt(u32) and sess.recordPreviewWindow(tool_epoch, @intCast(wid));
    if (previous_count != sess.display_ids.count() or new_target) {
        // Persist only an invalidation. Replaying events must never recapture an old ID.
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        _ = d.store.emitEvent("ComputerDisplaysChanged", "computer", sess.key, "", 0, null) catch |err| {
            std.log.warn("Could not notify the desktop of a display change: {s}", .{@errorName(err)});
        };
        d.event_cv.broadcast(io);
    }
    // 9. Optional post-action `observe` / `postcondition` readback on the same live session
    if (observe_obj != null or postcondition_arr != null) {
        const read_tool = if (observe_obj != null) "get_window_state" else "verify_state";
        var obs_args: std.json.ObjectMap = .empty;
        try obs_args.put(a, "pid", .{ .integer = saved_pid.? });
        try obs_args.put(a, "window_id", .{ .integer = saved_wid.? });
        if (observe_obj) |obs| {
            const inc_shot = if (obs.get("include_screenshot")) |v| (v == .bool and v.bool) else false;
            try obs_args.put(a, "include_screenshot", .{ .bool = inc_shot });
            if (obs.get("max_depth")) |v| if (v == .integer) try obs_args.put(a, "max_depth", v);
            if (obs.get("max_elements")) |v| if (v == .integer) try obs_args.put(a, "max_elements", v);
            if (obs.get("query")) |v| if (v == .string) try obs_args.put(a, "query", v);
            const gws_schema = parseDriverToolSchema(a, sess.toolsListJson(), "get_window_state");
            try adaptDriverArgs(a, "get_window_state", &obs_args, gws_schema);
        } else try obs_args.put(a, "expect", postcondition_arr.?);
        const obs_json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obs_args }, .{});
        const readback = driver_mcp.callWithRetryAlloc(&sess, a, read_tool, obs_json, true, deadline) catch |err| blk: {
            healthy = false;
            break :blk try std.json.Stringify.valueAlloc(a, .{ .isError = true, .message = @errorName(err) }, .{});
        };
        const failed = resultIsError(a, readback);
        var rb: RawBuilder = .{};
        errdefer rb.deinit(out_a);
        var f = true;
        try rb.beginObject(out_a);
        try rb.fieldBool(out_a, &f, "ok", !failed);
        try rb.fieldString(out_a, &f, "tool", name);
        try rb.fieldRaw(out_a, &f, "result", final_result);
        try rb.fieldRaw(out_a, &f, if (observe_obj != null) "observation" else "postcondition", readback);
        if (failed) try rb.fieldString(out_a, &f, "errorCode", "READBACK_FAILED");
        try rb.fieldString(out_a, &f, "hint", if (failed) "The action was sent. Inspect the target again without replaying the action." else "Use the attached post-action read and its snapshot_id.");
        try rb.endObject(out_a);
        return rb.buf.toOwnedSlice(out_a);
    }
    return responseAlloc(out_a, true, name, "result", final_result);
}

test "desktop list filters remove unrelated records from structured results and summaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = try applyHostFilterAlloc(a,
        \\{"content":[{"type":"text","text":"Found Kephal and Notes"}],"structuredContent":{"windows":[{"app_name":"Kephal","title":"Review"},{"app_name":"Notes"}]}}
    , .{ .query = "kephal review" }, .{}, null);
    try std.testing.expect(std.mem.indexOf(u8, windows.?, "Review") != null);
    try std.testing.expect(std.mem.indexOf(u8, windows.?, "Notes") == null);
    const apps = try applyHostFilterAlloc(a,
        \\{"structuredContent":{"apps":[{"name":"Editor","running":true},{"name":"Editor Beta","running":false},{"name":"Notes","pid":3}]}}
    , .{}, .{ .query = "editor", .running_only = true }, null);
    try std.testing.expect(std.mem.indexOf(u8, apps.?, "Editor") != null);
    try std.testing.expect(std.mem.indexOf(u8, apps.?, "Beta") == null);
    try std.testing.expect(std.mem.indexOf(u8, apps.?, "Notes") == null);
}
