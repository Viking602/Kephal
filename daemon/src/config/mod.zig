//! Settings v2. Only daemon startup migrates. All consumers, including doctor
//! and ephemeral runs, see the same bare settings object in the old wrapper.
const std = @import("std");
const legacy = @import("../providers/providers.zig");
pub const files = @import("files.zig");
pub const projects = @import("projects.zig");
pub const providers = @import("providers.zig");
pub const runtimes = @import("runtimes.zig");
pub const edits = @import("edits.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const main_file = "settings.json";
const extensions_file = "extensions.json";
const empty: Value = .{ .object = .empty };

pub const Scope = union(enum) { full, global, runtimes, sandbox, provider: Str, extensions };

fn isV2(root: Value) !bool {
    const version = root.object.get("schema_version") orelse return false;
    if (version != .integer or (version.integer != 1 and version.integer != 2)) return error.UnsupportedSettingsVersion;
    return version.integer == 2;
}

fn manifest(root: Value) !Value {
    const cfg = root.object.get("config") orelse return error.InvalidConfigManifest;
    if (cfg != .object) return error.InvalidConfigManifest;
    if (!std.mem.eql(u8, projects.string(cfg, "projects_dir"), "config/projects")) return error.InvalidConfigManifest;
    for ([_]Str{ "runtimes", "sandbox", "model_providers" }) |k| if (root.object.contains(k)) return error.InvalidConfigManifest;
    return cfg;
}

fn expand(b: *files.Batch, root: *Value) !void {
    const cfg = try manifest(root.*);
    _ = root.object.orderedRemove("config");
    _ = root.object.orderedRemove("schema_version");
    inline for (.{ "runtimes", "sandbox" }) |name| {
        if (cfg.object.get(name)) |ref| {
            const rel = "config/" ++ name ++ ".json";
            if (ref == .null) {
                try root.object.put(b.a, name, .null);
            } else {
                if (ref != .string or !std.mem.eql(u8, ref.string, rel)) return error.InvalidConfigManifest;
                const v = try b.required(rel);
                if (comptime std.mem.eql(u8, name, "sandbox")) try projects.expand(b, v, .sandbox);
                try root.object.put(b.a, name, v);
            }
        }
    }
    if (cfg.object.get("providers")) |ids| try root.object.put(b.a, "model_providers", try providers.expand(b, ids));
}

/// Use a disposable view here: extracting children mutates maps in place.
fn split(b: *files.Batch, root: *Value, scope: Scope, project_list: Str) !void {
    if (root.object.contains("config") or root.object.contains("schema_version")) return error.ReservedSettingsField;
    const disk = try b.document(main_file) orelse empty;
    const v2 = try isV2(disk);
    var cfg = if (v2) try manifest(disk) else empty;
    try cfg.object.put(b.a, "projects_dir", .{ .string = "config/projects" });
    inline for (.{ "runtimes", "sandbox" }) |name| {
        const is_sandbox = comptime std.mem.eql(u8, name, "sandbox");
        if (!v2 or scope == .full or (if (is_sandbox) scope == .sandbox else scope == .runtimes)) {
            const rel = "config/" ++ name ++ ".json";
            const section = root.object.get(name);
            if (section != null and section.? != .null and section.? != .object) return error.InvalidConfigSection;
            if (is_sandbox) {
                const previous = if (v2 and cfg.object.contains(name)) try b.document(rel) orelse empty else empty;
                try projects.split(b, previous, section orelse empty, .sandbox, project_list);
            }
            if (section != null and section.? != .null) {
                try b.put(rel, section.?);
                try cfg.object.put(b.a, name, .{ .string = rel });
            } else {
                if (cfg.object.contains(name)) try b.set(rel, null);
                if (section != null) try cfg.object.put(b.a, name, .null) else _ = cfg.object.orderedRemove(name);
            }
        }
        _ = root.object.orderedRemove(name);
    }
    if (!v2 or scope == .full or scope == .provider) {
        const ids = try providers.split(b, cfg.object.get("providers"), root.object.get("model_providers"), if (v2 and scope == .provider) scope.provider else null);
        if (ids) |list| try cfg.object.put(b.a, "providers", list) else _ = cfg.object.orderedRemove("providers");
    }
    _ = root.object.orderedRemove("model_providers");
    try root.object.put(b.a, "schema_version", .{ .integer = 2 });
    try root.object.put(b.a, "config", cfg);
    try b.put(main_file, root.*);
}

fn splitExtensions(b: *files.Batch, doc: Value, project_list: Str) !void {
    const old = try b.document(extensions_file) orelse empty;
    try projects.split(b, old, doc, .extensions, project_list);
    try b.put(extensions_file, doc);
}

pub fn loadExtensions(a: Allocator, dir: Str) !?Value {
    var batch: files.Batch = .{ .a = a, .dir = dir };
    const doc = try batch.document(extensions_file) orelse return null;
    try projects.expand(&batch, doc, .extensions);
    return doc;
}

pub fn saveExtensions(a: Allocator, dir: Str, raw: Str, project_list: Str) !void {
    return save(a, dir, empty, .extensions, project_list, raw);
}

/// One commit for both projections when a project changes sandbox and extensions.
pub fn save(out: Allocator, dir: Str, bare: Value, scope: Scope, project_list: Str, extensions: ?Str) !void {
    var arena = std.heap.ArenaAllocator.init(out);
    defer arena.deinit();
    const a = arena.allocator();
    var batch: files.Batch = .{ .a = a, .dir = dir };
    if (extensions) |raw| try splitExtensions(&batch, try files.parse(a, raw), project_list);
    if (scope != .extensions) {
        // Only the root and sandbox path map are mutated by split. Retain a
        // complete in-memory view without serializing unrelated catalogs.
        var root: Value = .{ .object = try bare.object.clone(a) };
        if (root.object.getPtr("sandbox")) |sb| {
            if (sb.* == .object and sb.object.contains("projects")) {
                sb.object = try sb.object.clone(a);
                const map = sb.object.getPtr("projects").?;
                if (map.* == .object) map.object = try map.object.clone(a);
            }
        }
        try split(&batch, &root, scope, project_list);
    }
    try batch.commit();
}

pub fn wrapper(a: Allocator, dir: Str, settings: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .settings = settings, .data_dir = dir, .settings_api = @as(u32, 2) }, .{});
}

/// A non-null list authorizes recovery and migration by the daemon. Normal
/// read-only clients never run a migration or replace files.
pub fn load(out: Allocator, dir: Str, project_list: ?Str) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(out);
    defer arena.deinit();
    const a = arena.allocator();
    if (project_list != null) try files.recover(a, dir);
    var batch: files.Batch = .{ .a = a, .dir = dir, .repair = project_list != null };
    const saved = try batch.document(main_file);
    var root = saved orelse empty;
    const v2 = try isV2(root);
    if (v2) {
        try expand(&batch, &root);
    } else if (saved != null) {
        _ = root.object.orderedRemove("schema_version");
        const raw = try std.json.Stringify.valueAlloc(a, root, .{});
        if (try legacy.migrateSettingsOpenCodeAgentsAlloc(a, raw)) |m| root = try files.parse(a, m);
    }
    const state = try wrapper(out, dir, root);
    errdefer out.free(state);
    if (project_list) |list| {
        if (try batch.document(extensions_file)) |ext| {
            if (ext.object.get("project_overrides")) |overrides| if (overrides == .object and overrides.object.count() != 0) {
                const before = batch.changes.items.len;
                try projects.expand(&batch, ext, .extensions);
                try splitExtensions(&batch, ext, list);
                if (batch.changes.items.len != before) try batch.preserveLegacy(extensions_file);
            };
        }
        if (!v2 and saved != null) {
            try batch.preserveLegacy(main_file);
            try split(&batch, &root, .full, list);
        }
        try batch.commit();
    }
    return state;
}

test {
    _ = @import("tests.zig");
}
