//! Mutations run under actor_mu. Every patch starts from the latest committed
//! settings, so an older GUI cannot roll back unrelated edits or Magpie sync.
const std = @import("std");
const shared = @import("shared");
const config = @import("mod.zig");
const projects = config.projects;
const providers = @import("../providers/providers.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const launch = @import("../sandbox/launch.zig");
const proxy = @import("../net/proxy.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const empty: Value = .{ .object = .empty };
const Change = shared.protocol.SettingsChange;
const wire = shared.protocol;

/// Validate the desktop-visible fields without dropping unknown metadata.
fn validate(a: Allocator, comptime T: type, v: Value) !void {
    _ = std.json.parseFromValueLeaky(T, a, v, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidParams,
    };
}

fn same(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

fn section(obj: Value, key: Str) !Value {
    const v = obj.object.get(key) orelse return empty;
    if (v == .null) return empty;
    if (v != .object) return error.InvalidConfigSection;
    return v;
}

fn merge(a: Allocator, obj: *Value, key: Str, patch: Value) !void {
    if (patch != .object) return error.InvalidConfigSection;
    var v = try section(obj.*, key);
    var it = patch.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* == .null) {
            _ = v.object.orderedRemove(kv.key_ptr.*);
        } else try v.object.put(a, kv.key_ptr.*, kv.value_ptr.*);
    }
    try obj.object.put(a, key, v);
}

fn current(a: Allocator, wrapper: Str) !Value {
    const root = try config.files.parse(a, wrapper);
    if (root.object.contains("settings")) return section(root, "settings");
    return root;
}

/// Prepare all new owned buffers before the commit. No state or change event
/// may escape when writing a file fails.
fn commit(d: anytype, root: Value, scope: config.Scope, extensions: ?Value, changes: Change) !void {
    const out = d.allocator;
    const state = try config.wrapper(out, d.data_dir, root);
    var installed = false;
    errdefer if (!installed) out.free(state);
    const ext = if (extensions) |v| try std.json.Stringify.valueAlloc(out, v, .{}) else null;
    errdefer if (!installed) {
        if (ext) |raw| out.free(raw);
    };
    try config.save(out, d.data_dir, root, scope, try d.store.cachedProjects(), ext);
    out.free(d.settings_json);
    d.settings_json = state;
    if (ext) |bytes| {
        if (d.extensions_settings_json) |old| out.free(old);
        d.extensions_settings_json = bytes;
    }
    installed = true;
    if (changes.probe) d.last_full_probe_ms = null;
    // Persistence has succeeded. A failed notification must not abort a
    // caller's matching in-memory relay, terminal or proxy update.
    _ = d.store.emitEvent("SettingsUpdated", "core", "", "", 0, null) catch |err| {
        std.log.warn("could not notify settings change: {s}", .{@errorName(err)});
        return;
    };
    d.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
}

/// Specialised handlers validate/sanitize their own section first.
pub fn replaceSection(d: anytype, name: Str, raw: Str) !void {
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try current(a, d.settings_json);
    try root.object.put(a, name, try config.files.parse(a, raw));
    try commit(d, root, if (same(name, "sandbox")) .sandbox else .global, null, .{});
}

pub fn isMutation(method: Str) bool {
    return same(method, "settings.patch") or same(method, "runtimes.save") or
        same(method, "providers.save") or same(method, "providers.delete");
}

pub fn save(d: anytype, method: Str, raw: Str) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = same(method, "settings.save");
    var scope: config.Scope = .global;
    var changes: Change = .{};
    var apply_proxy = false;
    var root = if (full) empty else try current(a, d.settings_json);
    if (full) {
        root = try config.files.parse(a, (try providers.sanitizeModelProvidersSettingsAlloc(a, raw)) orelse raw);
        // A settings.get envelope is not a replacement settings document.
        if (root.object.contains("settings") or root.object.contains("settings_api")) return error.InvalidParams;
        scope = .full;
        changes = .{ .probe = true, .quotas = true };
        apply_proxy = true;
    } else if (same(method, "settings.patch")) {
        const patch = try config.files.parse(a, raw);
        if (patch.object.count() == 0) return error.InvalidParams;
        var it = patch.object.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const value = kv.value_ptr.*;
            if (same(key, "bridge_codex_to_pi") or same(key, "auto_sync_local_magpie")) {
                if (value != .bool) return error.InvalidParams;
                try root.object.put(a, key, value);
                changes.probe = true;
                continue;
            }
            inline for (.{
                .{ "title_generator", wire.TitleGeneratorConfig },
                .{ "notifications", wire.NotificationConfig },
                .{ "updater", wire.UpdaterConfig },
                .{ "storage", wire.StorageConfig },
                .{ "proxy", wire.ProxyConfig },
                .{ "jev", wire.JevConfig },
            }) |pair| {
                if (same(key, pair[0])) {
                    try merge(a, &root, key, value);
                    try validate(a, pair[1], root.object.get(key).?);
                    if (same(key, "proxy")) {
                        apply_proxy = true;
                        changes = .{ .probe = true, .quotas = true };
                    }
                    break;
                }
            } else return error.InvalidConfigSection;
        }
    } else if (same(method, "runtimes.save")) {
        const params = try config.files.parse(a, raw);
        const id = try std.ascii.allocLowerString(a, projects.string(params, "id"));
        if (!@import("../runtime/title.zig").isKnownRuntime(id)) return error.InvalidRuntimeId;
        var rts = try section(root, "runtimes");
        const cfg = params.object.get("config") orelse return error.InvalidParams;
        try merge(a, &rts, id, cfg);
        try validate(a, wire.RuntimeConfig, rts.object.get(id).?);
        try root.object.put(a, "runtimes", rts);
        scope = .runtimes;
        changes.probe = true;
    } else {
        // Restrict sanitization to the edited provider. Existing providers are
        // intentionally not changed by a targeted update.
        const remove = same(method, "providers.delete");
        var p = try config.files.parse(a, raw);
        if (!remove) {
            try validate(a, wire.ProviderConfig, p);
            const one = try std.json.Stringify.valueAlloc(a, .{ .model_providers = &[_]Value{p} }, .{});
            if (try providers.sanitizeModelProvidersSettingsAlloc(a, one)) |clean| {
                const obj = try config.files.parse(a, clean);
                p = obj.object.get("model_providers").?.array.items[0];
            }
        }
        scope = .{ .provider = try config.providers.edit(a, &root, p, remove) };
        changes = .{ .probe = true, .quotas = true };
    }
    try commit(d, root, scope, null, changes);
    if (apply_proxy) proxy.installFromSettings(d.settings_json) catch {};
    if (full) d.pty.applySettingsJson(a, d.settings_json) catch {};
    return std.json.Stringify.valueAlloc(d.allocator, changes, .{});
}

fn sandboxOverlay(v: Value) !Value {
    if (v != .object) return error.InvalidProjectSettings;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        if (same(kv.key_ptr.*, "backend")) {
            if (kv.value_ptr.* != .string) return error.InvalidProjectSettings;
            const backend = sandbox.normalizeBackend(kv.value_ptr.string);
            for ([_]Str{ "inherit", "none", "sandbox-exec", "bwrap", "firejail", "systemd-run", "nsjail", "landlock", "podman", "docker", "windows-sandbox", "wsl", "job_object" }) |name| {
                if (same(backend, name)) break;
            } else return error.UnsupportedSandboxBackend;
            kv.value_ptr.* = .{ .string = backend };
        } else if (same(kv.key_ptr.*, "project_read")) {
            if (kv.value_ptr.* != .bool) return error.InvalidProjectSettings;
        } else return error.InvalidProjectSettings;
    }
    return v;
}

pub fn project(d: anytype, method: Str, raw: Str) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const params = try config.files.parse(a, raw);
    const pid = projects.string(params, "project_id");
    if (!config.files.safeId(pid)) return error.InvalidProjectId;
    const record = (try d.store.getProjectJsonAlloc(pid)) orelse return error.NotFound;
    defer d.allocator.free(record);
    const pr = try config.files.parse(a, record);
    const path = projects.string(pr, "Path");
    if (path.len == 0) return error.InvalidProjectSettings;
    var root = try current(a, d.settings_json);
    var sb = try section(root, "sandbox");
    var ext = if (d.extensions_settings_json) |buf| try config.files.parse(a, buf) else (try config.loadExtensions(a, d.data_dir)) orelse empty;
    if (!same(method, "project.settings.get")) {
        const reset = same(method, "project.settings.reset");
        var fields = params.object.iterator();
        while (fields.next()) |field| {
            const key = field.key_ptr.*;
            if (same(key, "project_id")) continue;
            if (!same(key, "sandbox") and !same(key, "extensions")) return error.InvalidParams;
            if (reset and (field.value_ptr.* != .bool or !field.value_ptr.bool)) return error.InvalidParams;
        }
        const edit_sb = (reset and params.object.count() == 1) or params.object.contains("sandbox");
        const edit_ext = (reset and params.object.count() == 1) or params.object.contains("extensions");
        if (!edit_sb and !edit_ext) return error.InvalidParams;
        if (edit_sb) {
            const v = params.object.get("sandbox") orelse .null;
            const overlay = if (reset or v == .null) empty else try sandboxOverlay(v);
            try projects.replace(a, &sb, .sandbox, path, if (overlay.object.count() == 0) null else overlay);
            if (sb.object.count() > 0 or root.object.contains("sandbox")) try root.object.put(a, "sandbox", sb);
        }
        if (edit_ext) {
            const v = params.object.get("extensions") orelse .null;
            if (!reset and v != .null) try projects.validateExtensions(v);
            try projects.replace(a, &ext, .extensions, path, if (reset or v == .null or v.object.count() == 0) null else v);
        }
        try commit(d, root, if (edit_sb) .sandbox else .extensions, if (edit_ext) ext else null, .{});
    }
    const policy = try launch.Config.fromSettings(a, d.settings_json);
    const defaults = try config.runtimes.resolve(a, d.settings_json, pr, "");
    return std.json.Stringify.valueAlloc(d.allocator, .{
        .project_id = pid,
        .overrides = .{
            .sandbox = try projects.overlay(sb, .sandbox, path),
            .extensions = try projects.overlay(ext, .extensions, path),
        },
        .effective = .{
            .runtime = defaults.runtime,
            .model = defaults.model,
            .effort = try @import("../runtime/effort.zig").resolve(a, d.probe_json, defaults.runtime, defaults.model, defaults.effort),
            .service_tier = defaults.service_tier,
            .workspace_mode = defaults.workspace_mode,
            .sandbox = .{
                .backend = policy.effectiveBackend(path),
                .project_read = if (policy.override(path)) |ov| ov.project_read else false,
            },
        },
    }, .{});
}
