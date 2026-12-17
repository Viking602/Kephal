const std = @import("std");
const files = @import("files.zig");
const string = @import("projects.zig").string;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;

fn fileName(a: Allocator, id: Str) !Str {
    if (id.len == 0 or id.len > 1024) return error.InvalidProviderId;
    if (files.safeId(id) and !std.ascii.startsWithIgnoreCase(id, "encoded-"))
        return std.fmt.allocPrint(a, "config/providers/{s}.json", .{id});
    // Older clients allowed free-form IDs. Keep the wire ID unchanged, but
    // never use it as a file name (including Windows device names).
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &digest, .{});
    return std.fmt.allocPrint(a, "config/providers/encoded-{s}.json", .{std.fmt.bytesToHex(digest, .lower)});
}

fn validate(a: Allocator, seen: *std.StringHashMapUnmanaged(Str), id: Str) !void {
    if (id.len == 0 or id.len > 1024) return error.InvalidProviderId;
    const entry = try seen.getOrPut(a, try std.ascii.allocLowerString(a, id));
    if (entry.found_existing) return error.DuplicateProviderId;
    entry.value_ptr.* = id;
}

pub fn expand(b: *files.Batch, ids: Value) !Value {
    if (ids == .null) return .null;
    if (ids != .array) return error.InvalidConfigFile;
    var list = std.json.Array.init(b.a);
    var seen: std.StringHashMapUnmanaged(Str) = .empty;
    for (ids.array.items) |id| {
        if (id != .string) return error.InvalidProviderId;
        try validate(b.a, &seen, id.string);
        const p = try b.required(try fileName(b.a, id.string));
        if (!std.mem.eql(u8, string(p, "id"), id.string)) return error.InvalidProviderId;
        try list.append(p);
    }
    return .{ .array = list };
}

/// Index order determines routing priority. On a targeted edit, don't even
/// open the other provider files.
pub fn split(b: *files.Batch, previous: ?Value, list: ?Value, target: ?Str) !?Value {
    var ids = std.json.Array.init(b.a);
    var seen: std.StringHashMapUnmanaged(Str) = .empty;
    if (list) |items| if (items != .null) {
        if (items != .array) return error.InvalidProviders;
        for (items.array.items) |p| {
            const id = string(p, "id");
            try validate(b.a, &seen, id);
            if (p.object.get("models")) |m| if (m != .null and m != .array) return error.InvalidModels;
            try ids.append(.{ .string = id });
            if (target == null or std.mem.eql(u8, target.?, id)) try b.put(try fileName(b.a, id), p);
        }
    };
    if (previous) |old| if (old == .array) {
        for (old.array.items) |id| {
            if (id != .string) return error.InvalidProviderId;
            if (seen.get(try std.ascii.allocLowerString(b.a, id.string))) |next| {
                // A case-only rename would orphan credentials on case-sensitive disks.
                if (!std.mem.eql(u8, next, id.string)) return error.DuplicateProviderId;
            } else try b.set(try fileName(b.a, id.string), null);
        }
    };
    if (list == null) return null;
    if (list.? == .null) return .null;
    return .{ .array = ids };
}

pub fn edit(a: Allocator, root: *Value, params: Value, remove: bool) !Str {
    const id = string(params, "id");
    if (id.len == 0) return error.InvalidProviderId;
    var list = root.object.get("model_providers") orelse .null;
    if (list == .null) list = .{ .array = std.json.Array.init(a) };
    if (list != .array) return error.InvalidProviders;
    for (list.array.items, 0..) |*v, i| {
        const current = string(v.*, "id");
        if (!std.ascii.eqlIgnoreCase(current, id)) continue;
        if (!std.mem.eql(u8, current, id)) return error.DuplicateProviderId;
        if (remove) {
            _ = list.array.orderedRemove(i);
        } else {
            var it = params.object.iterator();
            while (it.next()) |kv| try v.object.put(a, kv.key_ptr.*, kv.value_ptr.*);
        }
        break;
    } else {
        if (remove) return error.ProviderNotFound;
        try list.array.append(params);
    }
    try root.object.put(a, "model_providers", list);
    return id;
}
