//! Keep the original path keys and lookup rules (including non-project roots).
//! Only paths belonging to a known project are stored in its private sidecar.
const std = @import("std");
const files = @import("files.zig");
const Batch = files.Batch;
const Str = []const u8;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const marker = "$project";

pub const Domain = enum {
    sandbox,
    extensions,

    fn key(domain: Domain) Str {
        return switch (domain) {
            .sandbox => "projects",
            .extensions => "project_overrides",
        };
    }
};

pub fn string(obj: Value, name: Str) Str {
    if (obj != .object) return "";
    const v = obj.object.get(name) orelse return "";
    return if (v == .string) v.string else "";
}

fn rel(a: Allocator, id: Str) !Str {
    if (!files.safeId(id)) return error.UnsafeProjectId;
    return std.fmt.allocPrint(a, "config/projects/{s}.json", .{id});
}

fn check(obj: Value, id: Str, path: Str) !void {
    const version = obj.object.get("schema_version") orelse return error.InvalidProjectSettings;
    if (version != .integer or version.integer != 1) return error.UnsupportedSettingsVersion;
    if (!std.mem.eql(u8, string(obj, "project_id"), id) or
        !std.mem.eql(u8, string(obj, "project_path"), path)) return error.InvalidProjectSettings;
}

fn mapFor(doc: Value, domain: Domain) !std.json.ObjectMap {
    if (doc != .object) return .empty;
    const v = doc.object.get(domain.key()) orelse return .empty;
    if (v == .null) return .empty;
    if (v != .object) return error.InvalidProjectSettings;
    return v.object;
}

pub fn expand(b: *Batch, doc: Value, domain: Domain) !void {
    var map = try mapFor(doc, domain);
    var it = map.iterator();
    while (it.next()) |kv| {
        const id = string(kv.value_ptr.*, marker);
        if (id.len == 0) continue;
        const obj = try b.required(try rel(b.a, id));
        try check(obj, id, kv.key_ptr.*);
        const v = obj.object.get(@tagName(domain)) orelse return error.InvalidProjectSettings;
        if (v != .object) return error.InvalidProjectSettings;
        kv.value_ptr.* = v;
    }
}

const Project = struct { ID: Str = "", Path: Str = "" };

fn update(b: *Batch, id: Str, path: Str, domain: Domain, value: ?Value) !void {
    const name = try rel(b.a, id);
    var obj = try b.document(name) orelse blk: {
        var v: Value = .{ .object = .empty };
        try v.object.put(b.a, "schema_version", .{ .integer = 1 });
        try v.object.put(b.a, "project_id", .{ .string = id });
        try v.object.put(b.a, "project_path", .{ .string = path });
        break :blk v;
    };
    try check(obj, id, path);
    if (value) |v| {
        try obj.object.put(b.a, @tagName(domain), v);
    } else _ = obj.object.orderedRemove(@tagName(domain));
    if (obj.object.count() == 3) return b.set(name, null);
    try b.put(name, obj);
}

/// Mutates a disposable serialization view, never the public settings snapshot.
pub fn split(b: *Batch, previous: Value, doc: Value, domain: Domain, projects_json: Str) !void {
    const old = try mapFor(previous, domain);
    var map = try mapFor(doc, domain);
    if (old.count() == 0 and map.count() == 0) return;
    var ids: std.StringHashMapUnmanaged(Str) = .empty;
    const entries = try std.json.parseFromSliceLeaky([]const Project, b.a, projects_json, .{ .ignore_unknown_fields = true });
    for (entries) |p| if (p.Path.len != 0 and files.safeId(p.ID)) {
        try ids.put(b.a, p.Path, p.ID);
    };
    var it = old.iterator();
    while (it.next()) |kv| {
        const id = string(kv.value_ptr.*, marker);
        if (id.len == 0) continue;
        const path = kv.key_ptr.*;
        if (!map.contains(path)) try update(b, id, path, domain, null);
        try ids.put(b.a, path, id);
    }
    it = map.iterator();
    while (it.next()) |kv| {
        const v = kv.value_ptr.*;
        if (v != .object or v.object.contains(marker)) return error.InvalidProjectSettings;
        const path = kv.key_ptr.*;
        const id = ids.get(path) orelse continue;
        try update(b, id, path, domain, v);
        kv.value_ptr.* = .{ .object = .empty };
        try kv.value_ptr.object.put(b.a, marker, .{ .string = id });
    }
}

pub fn overlay(doc: Value, domain: Domain, path: Str) !?Value {
    return (try mapFor(doc, domain)).get(path);
}

pub fn replace(a: Allocator, doc: *Value, domain: Domain, path: Str, value: ?Value) !void {
    var map = try mapFor(doc.*, domain);
    if (value) |v| {
        try map.put(a, path, v);
    } else _ = map.orderedRemove(path);
    if (map.count() == 0) {
        _ = doc.object.orderedRemove(domain.key());
    } else try doc.object.put(a, domain.key(), .{ .object = map });
}

pub fn validateExtensions(v: Value) !void {
    if (v != .object) return error.InvalidProjectSettings;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (kv.value_ptr.* != .object or !(std.mem.eql(u8, key, "mcps") or std.mem.eql(u8, key, "plugins") or
            std.mem.eql(u8, key, "skills") or std.mem.eql(u8, key, "hooks"))) return error.InvalidProjectSettings;
        for (kv.value_ptr.object.values()) |flag| if (flag != .bool) return error.InvalidProjectSettings;
    }
}
