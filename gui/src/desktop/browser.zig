//! A surface connection gets its own SHM slots. The daemon retains browser control.
const std = @import("std");
const root = @import("desktop.zig");
const shm = @import("rich").browser_shm;
const D = root.Desktop;
const Str = root.Str;
const Stream = std.Io.net.Stream;
pub const Surface = struct {
    a: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    window: ?*root.ui.platform.Window,
    mutex: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    outgoing: std.ArrayList([]u8) = .empty,
    incoming: std.ArrayList(std.json.Parsed(shm.EngineMsg)) = .empty,
    thread: std.Thread,
    stream: ?Stream = null,
    stopping: bool = false,
    failed: ?anyerror = null,
    readers: std.AutoHashMapUnmanaged(u64, shm.Reader) = .empty,
    pub fn open(d: *D, path: Str) !*Surface {
        const s = try d.a.create(Surface);
        errdefer d.a.destroy(s);
        s.* = .{ .a = d.a, .io = d.io, .window = d.window, .path = try d.a.dupe(u8, path), .thread = undefined };
        errdefer d.a.free(s.path);
        const pid: u32 = root.ui.platform.currentPid();
        try s.send(shm.HostMsg{ .type = "hello", .pid = pid, .role = "surface", .shm_frames = true });
        errdefer s.clear();
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }
    fn clear(s: *Surface) void {
        for (s.outgoing.items) |line| s.a.free(line);
        s.outgoing.deinit(s.a);
        for (s.incoming.items) |msg| msg.deinit();
        s.incoming.deinit(s.a);
        var it = s.readers.valueIterator();
        while (it.next()) |r| r.close();
        s.readers.deinit(s.a);
    }
    pub fn close(s: *Surface) void {
        s.mutex.lockUncancelable(s.io);
        s.stopping = true;
        if (s.stream) |conn| conn.shutdown(s.io, .both) catch {};
        s.cv.broadcast(s.io);
        s.mutex.unlock(s.io);
        s.thread.join();
        s.clear();
        s.a.free(s.path);
        s.a.destroy(s);
    }
    pub fn send(s: *Surface, msg: anytype) !void {
        const line = try std.json.Stringify.valueAlloc(s.a, msg, .{ .emit_null_optional_fields = false });
        errdefer s.a.free(line);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.stopping or s.failed != null) return error.BrowserDisconnected;
        try s.outgoing.append(s.a, line);
        s.cv.broadcast(s.io);
    }
    fn run(s: *Surface) void {
        s.readLoop() catch |err| {
            s.mutex.lockUncancelable(s.io);
            s.failed = err;
            s.mutex.unlock(s.io);
            root.Desktop.wake(s.window);
        };
    }
    fn readLoop(s: *Surface) !void {
        const address = try std.Io.net.UnixAddress.init(s.path);
        const conn = try address.connect(s.io);
        defer conn.close(s.io);
        s.mutex.lockUncancelable(s.io);
        if (s.stopping) {
            s.mutex.unlock(s.io);
            return;
        }
        s.stream = conn;
        s.mutex.unlock(s.io);
        const writer = try std.Thread.spawn(.{}, writeLoop, .{ s, conn });
        defer {
            s.mutex.lockUncancelable(s.io);
            s.stopping = true;
            s.stream = null;
            s.cv.broadcast(s.io);
            s.mutex.unlock(s.io);
            conn.shutdown(s.io, .both) catch {};
            writer.join();
        }
        const buffer = try s.a.alloc(u8, 4 << 20);
        defer s.a.free(buffer);
        var reader = conn.reader(s.io, buffer);
        while (try reader.interface.takeDelimiter('\n')) |line| {
            const msg = try shm.parseJson(shm.EngineMsg, s.a, line);
            errdefer msg.deinit();
            s.mutex.lockUncancelable(s.io);
            while (!s.stopping and s.incoming.items.len >= 32) s.cv.waitUncancelable(s.io, &s.mutex);
            if (s.stopping) {
                s.mutex.unlock(s.io);
                msg.deinit();
                return;
            }
            s.incoming.append(s.a, msg) catch |err| {
                s.mutex.unlock(s.io);
                return err;
            };
            s.mutex.unlock(s.io);
            root.Desktop.wake(s.window);
        }
        return error.BrowserDisconnected;
    }
    fn writeLoop(s: *Surface, conn: Stream) void {
        var buffer: [4096]u8 = undefined;
        var writer = conn.writer(s.io, &buffer);
        defer conn.shutdown(s.io, .both) catch {};
        while (true) {
            s.mutex.lockUncancelable(s.io);
            while (!s.stopping and s.outgoing.items.len == 0) s.cv.waitUncancelable(s.io, &s.mutex);
            if (s.stopping) {
                s.mutex.unlock(s.io);
                return;
            }
            var batch = s.outgoing;
            s.outgoing = .empty;
            s.mutex.unlock(s.io);
            defer {
                for (batch.items) |line| s.a.free(line);
                batch.deinit(s.a);
            }
            for (batch.items) |line| {
                writer.interface.writeAll(line) catch return;
                writer.interface.writeByte('\n') catch return;
            }
            writer.interface.flush() catch return;
        }
    }
    pub fn drain(s: *Surface, d: *D) !void {
        s.mutex.lockUncancelable(s.io);
        var batch = s.incoming;
        s.incoming = .empty;
        const failure = s.failed;
        s.cv.broadcast(s.io);
        s.mutex.unlock(s.io);
        defer {
            for (batch.items) |msg| msg.deinit();
            batch.deinit(s.a);
        }
        for (batch.items) |msg| {
            const v = msg.value;
            if (root.wb.same(v.type, "shm_pool")) {
                var next = try shm.Reader.open(s.a, v);
                errdefer next.close();
                const slot = try s.readers.getOrPut(s.a, v.tab_id);
                if (slot.found_existing) slot.value_ptr.close();
                slot.value_ptr.* = next;
            } else if (root.wb.same(v.type, "shm_frame")) {
                if (s.readers.getPtr(v.tab_id)) |reader| try d.pane.browser.publish(d.c, reader, v, d.pane.sink) else try s.send(v.frameRead());
            }
        }
        if (failure) |err| return err;
    }
};
pub fn action(d: *D, a: root.workspace.WorkspaceAction) !void {
    const s = d.catalog.surface orelse return;
    const msg: shm.HostMsg = switch (a) {
        .browser_pointer => |v| .{ .type = if (v.kind == .move or v.kind == .leave) "mouse_move" else "mouse_button", .tab_id = v.tab_id, .x = v.x, .y = v.y, .button = switch (v.button) {
            .right => "secondary",
            .middle => "middle",
            else => "primary",
        }, .leave = v.kind == .leave, .up = v.kind == .up, .clicks = 1 },
        .browser_wheel => |v| .{ .type = "wheel", .tab_id = v.tab_id, .x = v.x, .y = v.y, .dx = v.dx, .dy = v.dy, .precise = v.precise },
        .browser_resize => |v| .{ .type = "resize", .tab_id = v.tab_id, .width_pt = v.width, .height_pt = v.height, .scale = v.scale },
        .browser_key => |v| switch (v.kind) {
            .down, .up => .{
                .type = "key",
                .tab_id = v.tab_id,
                .down = v.kind == .down,
                .physical = physicalKey(v.code),
                .named = keyName(v.code),
                .repeat = v.repeated,
                .mods = @as(u8, @intFromBool(v.mods.shift)) |
                    (@as(u8, @intFromBool(v.mods.ctrl)) << 1) |
                    (@as(u8, @intFromBool(v.mods.alt)) << 2) |
                    (@as(u8, @intFromBool(v.mods.super)) << 3),
            },
            .text, .commit => .{ .type = "ime", .tab_id = v.tab_id, .commit = v.text },
            .preedit, .cancel_ime => .{ .type = "ime", .tab_id = v.tab_id, .preedit = v.text, .caret = utf8RuneOffset(v.text, v.caret) },
            .blur => .{ .type = "focus_tab", .tab_id = v.tab_id, .focused = false },
        },
        .browser_frame_read => |v| return s.send(v),
        else => unreachable,
    };
    try s.send(msg);
}
fn utf8RuneOffset(bytes: []const u8, byte_off: usize) i64 {
    const end = @min(byte_off, bytes.len);
    var count: i64 = 0;
    var i: usize = 0;
    while (i < end) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (i + n > end) break;
        i += n;
        count += 1;
    }
    return count;
}
fn keyName(code: u32) Str {
    return switch (code) {
        8 => "Backspace",
        9 => "Tab",
        13 => "Enter",
        27 => "Escape",
        32 => "Space",
        33 => "PageUp",
        34 => "PageDown",
        35 => "End",
        36 => "Home",
        37 => "ArrowLeft",
        38 => "ArrowUp",
        39 => "ArrowRight",
        40 => "ArrowDown",
        45 => "Insert",
        46 => "Delete",
        'A' => "a",
        'B' => "b",
        'C' => "c",
        'D' => "d",
        'E' => "e",
        'F' => "f",
        'G' => "g",
        'H' => "h",
        'I' => "i",
        'J' => "j",
        'K' => "k",
        'L' => "l",
        'M' => "m",
        'N' => "n",
        'O' => "o",
        'P' => "p",
        'Q' => "q",
        'R' => "r",
        'S' => "s",
        'T' => "t",
        'U' => "u",
        'V' => "v",
        'W' => "w",
        'X' => "x",
        'Y' => "y",
        'Z' => "z",
        '0' => "0",
        '1' => "1",
        '2' => "2",
        '3' => "3",
        '4' => "4",
        '5' => "5",
        '6' => "6",
        '7' => "7",
        '8' => "8",
        '9' => "9",
        112 => "F1",
        113 => "F2",
        114 => "F3",
        115 => "F4",
        116 => "F5",
        117 => "F6",
        118 => "F7",
        119 => "F8",
        120 => "F9",
        121 => "F10",
        122 => "F11",
        123 => "F12",
        0xBA => ";",
        0xBB => "=",
        0xBC => ",",
        0xBD => "-",
        0xBE => ".",
        0xBF => "/",
        0xC0 => "`",
        0xDB => "[",
        0xDC => "\\",
        0xDD => "]",
        0xDE => "'",
        else => "",
    };
}

fn physicalKey(code: u32) Str {
    return switch (code) {
        'A' => "KeyA",
        'B' => "KeyB",
        'C' => "KeyC",
        'D' => "KeyD",
        'E' => "KeyE",
        'F' => "KeyF",
        'G' => "KeyG",
        'H' => "KeyH",
        'I' => "KeyI",
        'J' => "KeyJ",
        'K' => "KeyK",
        'L' => "KeyL",
        'M' => "KeyM",
        'N' => "KeyN",
        'O' => "KeyO",
        'P' => "KeyP",
        'Q' => "KeyQ",
        'R' => "KeyR",
        'S' => "KeyS",
        'T' => "KeyT",
        'U' => "KeyU",
        'V' => "KeyV",
        'W' => "KeyW",
        'X' => "KeyX",
        'Y' => "KeyY",
        'Z' => "KeyZ",
        '0' => "Digit0",
        '1' => "Digit1",
        '2' => "Digit2",
        '3' => "Digit3",
        '4' => "Digit4",
        '5' => "Digit5",
        '6' => "Digit6",
        '7' => "Digit7",
        '8' => "Digit8",
        '9' => "Digit9",
        0xBA => "Semicolon",
        0xBB => "Equal",
        0xBC => "Comma",
        0xBD => "Minus",
        0xBE => "Period",
        0xBF => "Slash",
        0xC0 => "Backquote",
        0xDB => "BracketLeft",
        0xDC => "Backslash",
        0xDD => "BracketRight",
        0xDE => "Quote",
        else => keyName(code),
    };
}
