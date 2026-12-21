//! macOS input policy for the daemon's desktop bridge. No event taps or idle timers.
const std = @import("std");
const builtin = @import("builtin");
const str = @import("shared").fields.string;
const eql = std.mem.eql;

pub const Delivery = enum { none, window, foreground };
pub const approval_timeout_s = 60;
pub const idle_timeout_ms = 3000;

/// Desktop targets use the physical pointer even if the caller never names a
/// delivery mode. Window input must explicitly opt out of driver escalation.
pub fn prepare(a: std.mem.Allocator, name: []const u8, args: *std.json.ObjectMap, has_mode: bool) !Delivery {
    const mode = str(args.*, "delivery_mode");
    const front = eql(u8, mode, "foreground");
    const background = eql(u8, mode, "background");
    if (args.contains("delivery_mode") and !front and !background) return error.InvalidTarget;
    const scope = str(args.*, "scope");
    if (args.contains("scope") and !eql(u8, scope, "desktop") and !eql(u8, scope, "window")) return error.InvalidTarget;
    const desktop = if (args.get("target")) |target| blk: {
        if (target != .object or !eql(u8, str(target.object, "kind"), "desktop")) return error.InvalidTarget;
        break :blk true;
    } else eql(u8, scope, "desktop");
    if (desktop) {
        // An approval changes the frontmost app. Never send unaddressed
        // keyboard input to whichever application owns focus after it.
        if (!(eql(u8, name, "click") or eql(u8, name, "drag")) or args.contains("pid") or
            args.contains("window_id") or !args.contains("capture_id")) return error.InvalidTarget;
    }
    if (eql(u8, name, "bring_to_front") and pid(args.*) == null) return error.InvalidTarget;
    if (desktop or eql(u8, name, "bring_to_front") or eql(u8, name, "replay_trajectory")) {
        if (background) return error.BackgroundUnavailable;
        return .foreground;
    }
    if (args.contains("capture_id")) return error.InvalidTarget;
    const input = for ([_][]const u8{ "click", "double_click", "right_click", "drag", "type_text", "press_key", "hotkey", "scroll" }) |tool| {
        if (eql(u8, name, tool)) break true;
    } else false;
    if (input and !has_mode) return error.BackgroundUnavailable;
    if (front) {
        const window = args.get("window_id") orelse return error.InvalidTarget;
        if (!has_mode or window != .integer or window.integer <= 0 or pid(args.*) == null) return error.InvalidTarget;
        return .foreground;
    }
    if (has_mode) try args.put(a, "delivery_mode", .{ .string = "background" });
    if (input or eql(u8, name, "invoke_menu") or eql(u8, name, "set_value") or eql(u8, name, "set_window_frame")) {
        if (pid(args.*) == null) return error.InvalidTarget;
        return .window;
    }
    return .none;
}

fn pid(args: std.json.ObjectMap) ?i32 {
    const v = args.get("pid") orelse return null;
    if (v != .integer or v.integer <= 0) return null;
    return std.math.cast(i32, v.integer);
}

extern "c" fn proc_name(process: i32, buffer: [*]u8, size: u32) c_int;

/// Never put text, clipboard contents or caller-provided descriptions in a saved approval.
pub fn summary(a: std.mem.Allocator, name: []const u8, args: std.json.ObjectMap) ![]const u8 {
    const action = if (args.get("x")) |x| blk: {
        const y = args.get("y") orelse break :blk name;
        if (x != .integer or y != .integer) break :blk name;
        break :blk try std.fmt.allocPrint(a, "{s} ({d}, {d})", .{ name, x.integer, y.integer });
    } else name;
    const process = pid(args) orelse return action;
    var buf: [256]u8 = undefined;
    const n = proc_name(process, &buf, buf.len);
    const app = if (n > 0 and n < buf.len and std.unicode.utf8ValidateSlice(buf[0..@intCast(n)])) buf[0..@intCast(n)] else "";
    const window = if (args.get("window_id")) |w| if (w == .integer) try std.fmt.allocPrint(a, "  ·  #{d}", .{w.integer}) else "" else "";
    return std.fmt.allocPrint(a, "{s}  ·  {s} (PID {d}){s}", .{ action, app, process, window });
}

extern fn CGEventSourceSecondsSinceLastEventType(state: i32, event: u32) f64;
extern fn CGEventSourceButtonState(state: i32, button: u32) bool;
extern fn CGEventSourceFlagsState(state: i32) u64;
extern fn GetFrontProcess(serial: *[2]u32) i32;
extern fn GetProcessPID(serial: *const [2]u32, process: *i32) i32;

fn conflicts(target: ?i32, active: ?i32, idle_s: f64, held: bool) bool {
    if (target != null and active != null and target != active) return false;
    return held or !(idle_s >= 1.0);
}

fn busy(target: ?i32) bool {
    // kCGEventSourceStateHIDSystemState reflects the user's physical input.
    const idle = CGEventSourceSecondsSinceLastEventType(1, 0xffffffff);
    const modifiers = 0x001e0000; // Shift, Control, Option, Command
    const held = CGEventSourceFlagsState(1) & modifiers != 0 or
        CGEventSourceButtonState(1, 0) or CGEventSourceButtonState(1, 1) or CGEventSourceButtonState(1, 2);
    if (!conflicts(target, null, idle, held)) return false;
    var serial: [2]u32 = undefined;
    var active: i32 = 0;
    if (target == null or GetFrontProcess(&serial) != 0 or GetProcessPID(&serial, &active) != 0) return true;
    return conflicts(target, active, idle, held);
}

pub var test_active_pid: if (builtin.is_test) ?i32 else void = if (builtin.is_test) null else {};

/// Leave room for the click that granted permission. Never queue an old
/// action indefinitely behind someone who is actively using the Mac.
pub fn waitForIdle(delivery: Delivery, args: std.json.ObjectMap) bool {
    if (delivery == .none) return true;
    const target = if (delivery == .foreground) null else pid(args);
    if (builtin.is_test) return test_active_pid == null or !conflicts(target, test_active_pid, 0, false);
    const io = std.Io.Threaded.global_single_threaded.io();
    const until = std.Io.Clock.awake.now(io).toMilliseconds() + idle_timeout_ms;
    while (busy(target)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= until) return false;
        io.sleep(.fromMilliseconds(100), .awake) catch return false;
    }
    return true;
}

test "physical input blocks foreground and same-app writes while other apps remain available" {
    try std.testing.expect(conflicts(null, 123, 0.2, false));
    try std.testing.expect(conflicts(123, 123, 0.2, false));
    try std.testing.expect(conflicts(123, null, 0.2, false));
    try std.testing.expect(!conflicts(456, 123, 0.2, false));
    try std.testing.expect(!conflicts(null, 123, 1, false));
    try std.testing.expect(conflicts(null, 123, 4, true));
}

test "macOS window delivery never silently falls back to foreground or desktop input" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var args: std.json.ObjectMap = .empty;
    try args.put(a, "pid", .{ .integer = 123 });
    try args.put(a, "window_id", .{ .integer = 456 });
    for ([_][]const u8{ "click", "double_click", "right_click", "type_text", "press_key", "hotkey", "scroll", "drag", "invoke_menu" }) |name| {
        _ = args.swapRemove("delivery_mode");
        try t.expectEqual(Delivery.window, try prepare(a, name, &args, true));
        try t.expectEqualStrings("background", str(args, "delivery_mode"));
    }
    try t.expectError(error.BackgroundUnavailable, prepare(a, "click", &args, false));
    try t.expectError(error.BackgroundUnavailable, prepare(a, "bring_to_front", &args, false));
    try args.put(a, "delivery_mode", .{ .string = "auto" });
    try t.expectError(error.InvalidTarget, prepare(a, "hotkey", &args, true));
    try args.put(a, "delivery_mode", .{ .string = "foreground" });
    try t.expectEqual(Delivery.foreground, try prepare(a, "type_text", &args, true));
    _ = args.swapRemove("delivery_mode");
    try t.expectEqual(Delivery.foreground, try prepare(a, "bring_to_front", &args, false));
    try t.expectEqual(Delivery.window, try prepare(a, "set_value", &args, false));
    args.clearRetainingCapacity();
    try t.expectEqual(Delivery.foreground, try prepare(a, "replay_trajectory", &args, false));
    try t.expectEqual(Delivery.none, try prepare(a, "move_cursor", &args, true));
    _ = args.swapRemove("delivery_mode");
    try args.put(a, "scope", .{ .string = "desktop" });
    try args.put(a, "capture_id", .{ .string = "cap" });
    try t.expectError(error.InvalidTarget, prepare(a, "hotkey", &args, true));
    try t.expectEqual(Delivery.foreground, try prepare(a, "drag", &args, true));
    _ = args.swapRemove("scope");
    try args.put(a, "target", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"kind\":\"desktop\"}", .{}));
    try t.expectEqual(Delivery.foreground, try prepare(a, "click", &args, true));
    try args.put(a, "delivery_mode", .{ .string = "background" });
    try t.expectError(error.BackgroundUnavailable, prepare(a, "click", &args, true));
}
