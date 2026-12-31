//! Native modal file selection. Only this module needs to know that the
//! picker owns its UTF-8 strings until the completion callback returns.
const std = @import("std");
const platform = @import("mod.zig");
const dialog = @import("zui_kit").dialog;
const events = @import("zui_kit").loop;
const Allocator = std.mem.Allocator;

pub fn selectPath(a: Allocator, window: ?*platform.Window, kind: platform.PathKind) !?[]u8 {
    return Picker(false).run(a, window, switch (kind) {
        .file => .{ .mode = .file },
        .directory => .{ .mode = .directory },
        .new_directory => |title| .{ .mode = .save, .title = title },
    });
}

pub fn selectFiles(a: Allocator, window: ?*platform.Window) ![][]u8 {
    return Picker(true).run(a, window, .{ .mode = .files });
}

fn Picker(comptime many: bool) type {
    return struct {
        const Self = @This();
        const Output = if (many) [][]u8 else ?[]u8;

        allocator: Allocator,
        result: Allocator.Error!Output = if (many) &.{} else null,

        fn run(a: Allocator, window: ?*platform.Window, request: dialog.Request) !Output {
            var selection: Self = .{ .allocator = a };
            // Neither native dialog schedules timers or registers sources.
            var loop = try events.Loop.init(a, .{ .max_sources = 0, .max_timers = 0 });
            defer loop.deinit();
            var picker = dialog.Dialog.init(a, .from(&loop));
            defer picker.deinit();
            picker.open(window, request, .{ .context = &selection, .done = receive });
            return selection.result;
        }

        fn receive(ptr: *anyopaque, paths: []const []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.result = self.copy(paths);
        }

        fn copy(self: Self, paths: []const []const u8) Allocator.Error!Output {
            const a = self.allocator;
            if (!many) return if (paths.len == 0) null else try a.dupe(u8, paths[0]);
            const owned = try a.alloc([]u8, paths.len);
            errdefer a.free(owned);
            var count: usize = 0;
            errdefer for (owned[0..count]) |path| a.free(path);
            for (paths) |path| {
                owned[count] = try a.dupe(u8, path);
                count += 1;
            }
            return owned;
        }
    };
}

fn copySelections(a: Allocator) !void {
    var results: Picker(true) = .{ .allocator = a };
    var file = "图像.png".*;
    Picker(true).receive(&results, &.{ &file, "line\nbreak.txt" });
    const owned = try results.result;
    defer {
        for (owned) |path| a.free(path);
        a.free(owned);
    }
    @memset(&file, 0);
    try std.testing.expectEqual(@as(usize, 2), owned.len);
    try std.testing.expectEqualStrings("图像.png", owned[0]);
    try std.testing.expectEqualStrings("line\nbreak.txt", owned[1]);
}

test "file picker copies each path before the dialog releases its storage" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, copySelections, .{});
    var selection: Picker(false) = .{ .allocator = std.testing.allocator };
    Picker(false).receive(&selection, &.{});
    try std.testing.expect((try selection.result) == null);
    Picker(false).receive(&selection, &.{"folder"});
    const owned = (try selection.result).?;
    defer std.testing.allocator.free(owned);
    try std.testing.expectEqualStrings("folder", owned);
}
