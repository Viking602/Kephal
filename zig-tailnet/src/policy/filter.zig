//! Only permission to deliver UDP to this application. Capability grants
//! do not confer network access. Unsupported selectors cannot add an allow.
const std = @import("std");
const Endpoint = @import("../netstack/ip.zig").Endpoint;
const Policy = @This();
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Destination = struct {
    IP: Str,
    Bits: ?u8 = null,
    Ports: struct { First: u16, Last: u16 },
};
pub const Rule = struct {
    SrcIPs: ?[]const Str = null,
    SrcBits: ?[]const i32 = null,
    DstPorts: ?[]const Destination = null,
    IPProto: ?[]const i32 = null,

    fn allows(rule: Rule, src: Endpoint, dst: Endpoint) bool {
        if (rule.SrcBits != null) return false;
        if (rule.IPProto) |protos| {
            if (protos.len != 0 and std.mem.indexOfScalar(i32, protos, 17) == null) return false;
        }
        const dests = rule.DstPorts orelse return false;
        for (rule.SrcIPs orelse return false) |source| {
            if (!src.ip.matches(source)) continue;
            for (dests) |d| {
                if (d.Bits == null and d.Ports.First <= dst.port and dst.port <= d.Ports.Last and dst.ip.matches(d.IP)) return true;
            }
            return false;
        }
        return false;
    }
};

pub const Updates = std.json.ArrayHashMap(?[]const Rule);
const Part = struct { arena: std.heap.ArenaAllocator, rules: []const Rule };
parts: std.StringHashMapUnmanaged(Part) = .empty,

pub fn deinit(p: *Policy, a: Allocator) void {
    var it = p.parts.valueIterator();
    while (it.next()) |v| v.arena.deinit();
    p.parts.deinit(a);
    p.* = .{};
}

fn set(p: *Policy, a: Allocator, name: Str, rules: ?[]const Rule) !void {
    if (p.parts.fetchRemove(name)) |prev| prev.value.arena.deinit();
    const parts = rules orelse return;
    if (name.len > 256 or p.parts.count() >= 1024) return error.PolicyLimit;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const ar = arena.allocator();
    const bytes = try std.json.Stringify.valueAlloc(a, parts, .{});
    defer a.free(bytes);
    const copy = try std.json.parseFromSliceLeaky([]const Rule, ar, bytes, .{ .allocate = .alloc_always });
    try p.parts.put(a, try ar.dupe(u8, name), .{ .arena = arena, .rules = copy });
}

pub fn update(p: *Policy, a: Allocator, base: ?[]const Rule, changes: ?Updates) !void {
    errdefer p.deinit(a);
    if (base) |b| try p.set(a, "base", b);
    if (changes) |updates| {
        if (updates.map.get("*")) |reset| if (reset == null) p.deinit(a);
        var it = updates.map.iterator();
        while (it.next()) |kv| {
            if (!std.mem.eql(u8, kv.key_ptr.*, "*")) try p.set(a, kv.key_ptr.*, kv.value_ptr.*);
        }
    }
}

pub fn allows(p: *const Policy, src: Endpoint, dst: Endpoint) bool {
    if (src.port == 0 or dst.port == 0) return false;
    var it = p.parts.valueIterator();
    while (it.next()) |part| for (part.rules) |rule| {
        if (rule.allows(src, dst)) return true;
    };
    return false;
}

test "named policy allows only approved UDP and honors removal and reset" {
    const t = std.testing;
    const s = Endpoint{ .ip = try .parse("100.64.0.9"), .port = 54000 };
    var d = Endpoint{ .ip = try .parse("100.64.0.3"), .port = 4510 };
    var p = Policy{};
    defer p.deinit(t.allocator);
    try t.expect(!p.allows(s, d));
    const udp = [_]Rule{.{ .SrcIPs = &.{"100.64.0.0/24"}, .DstPorts = &.{.{ .IP = "100.64.0.3", .Ports = .{ .First = 4510, .Last = 4511 } }}, .IPProto = &.{17} }};
    var tcp = udp;
    tcp[0].IPProto = &.{6};
    try p.update(t.allocator, &tcp, null);
    try t.expect(!p.allows(s, d));
    var updates: Updates = .{};
    defer updates.map.deinit(t.allocator);
    try updates.map.put(t.allocator, "kephal", &udp);
    try p.update(t.allocator, null, updates);
    try t.expect(p.allows(s, d));
    d.port += 2;
    try t.expect(!p.allows(s, d));
    d.port -= 2;
    try updates.map.put(t.allocator, "kephal", null);
    try p.update(t.allocator, null, updates);
    try t.expect(!p.allows(s, d));
    try updates.map.put(t.allocator, "*", null);
    try p.update(t.allocator, &udp, updates);
    try t.expect(!p.allows(s, d));
}
