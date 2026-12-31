//! Responses groups functions by namespace. Chat and Messages address a
//! function by one name. Keep only this request's reverse map while streaming.
const std = @import("std");
const shared = @import("shared");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const str = shared.fields.string;

pub const Names = struct {
    const Function = struct { namespace: []const u8, name: []const u8 };
    arena: std.heap.ArenaAllocator,
    aliases: std.StringHashMapUnmanaged(Function) = .empty,
    reserved: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(a: Allocator) Names {
        return .{ .arena = std.heap.ArenaAllocator.init(a) };
    }

    pub fn deinit(self: *Names) void {
        self.arena.deinit();
    }

    pub fn lookup(self: *const Names, alias: []const u8) ?Function {
        return self.aliases.get(alias);
    }

    // Keep the same spelling for definitions, tool_choice and earlier calls.
    // Never infer a namespace by splitting an ordinary name containing "__".
    fn aliasFor(self: *const Names, ar: Allocator, ns: []const u8, name: []const u8) ![]const u8 {
        const flat = try std.fmt.allocPrint(ar, "{s}__{s}", .{ ns, name });
        if (flat.len <= 64 and !self.reserved.contains(flat)) return flat;
        const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, ns), name);
        return std.fmt.allocPrint(ar, "{s}_{x:0>16}", .{ flat[0..@min(47, flat.len)], hash });
    }

    fn rename(self: *const Names, ar: Allocator, item: *Value) !void {
        if (item.* != .object) return;
        const ns = str(item.object, "namespace");
        const name = str(item.object, "name");
        if (ns.len == 0 or name.len == 0) return;
        try item.object.put(ar, "name", .{ .string = try self.aliasFor(ar, ns, name) });
    }

    pub fn flatten(self: *Names, ar: Allocator, obj: *std.json.ObjectMap) !void {
        const a = self.arena.allocator();
        if (obj.getPtr("tools")) |tools| if (tools.* == .array) {
            var grouped = false;
            for (tools.array.items) |tool| {
                if (tool != .object) continue;
                if (std.mem.eql(u8, str(tool.object, "type"), "namespace")) {
                    grouped = true;
                    continue;
                }
                const f = tool.object.get("function") orelse tool;
                if (f != .object) continue;
                const name = str(f.object, "name");
                if (std.mem.indexOf(u8, name, "__") != null) try self.reserved.put(a, try a.dupe(u8, name), {});
            }
            if (grouped) {
                var flat: std.json.Array = .empty;
                for (tools.array.items) |tool| {
                    if (tool != .object) continue;
                    if (!std.mem.eql(u8, str(tool.object, "type"), "namespace")) {
                        try flat.append(ar, tool);
                        continue;
                    }
                    const ns = str(tool.object, "name");
                    const members = tool.object.get("tools") orelse continue;
                    if (members != .array or ns.len == 0) continue;
                    for (members.array.items) |member| {
                        if (member != .object or !std.mem.eql(u8, str(member.object, "type"), "function")) continue;
                        const name = str(member.object, "name");
                        if (name.len == 0) continue;
                        const alias = try self.aliasFor(ar, ns, name);
                        if (self.reserved.contains(alias) or self.aliases.contains(alias)) return error.AmbiguousToolName;
                        try self.aliases.put(a, try a.dupe(u8, alias), .{ .namespace = try a.dupe(u8, ns), .name = try a.dupe(u8, name) });
                        var f = member;
                        try f.object.put(ar, "name", .{ .string = alias });
                        try flat.append(ar, f);
                    }
                }
                tools.* = .{ .array = flat };
            }
        };
        if (obj.getPtr("tool_choice")) |choice| try self.rename(ar, choice);
        if (obj.get("input")) |input| if (input == .array) {
            for (input.array.items) |*item| {
                if (item.* == .object and std.mem.eql(u8, str(item.object, "type"), "function_call")) try self.rename(ar, item);
            }
        };
    }
};
