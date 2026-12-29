//! A surface connection gets its own SHM slots. The daemon retains browser control.
const std = @import("std");
const builtin = @import("builtin");
const root = @import("desktop.zig");
const shm = @import("rich").browser_shm;
const local_stream = root.app.local_stream;
const D = root.Desktop;
const Str = root.Str;

var debug_state: std.atomic.Value(u8) = .init(0); // 0=uninit, 1=off, 2=on

fn debugEnabled() bool {
    const cur = debug_state.load(.acquire);
    if (cur != 0) return cur == 2;
    var enabled = false;
    if (comptime builtin.os.tag == .windows) {
        const K32 = struct {
            extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, ?[*]u16, u32) callconv(.winapi) u32;
        };
        const key = std.unicode.utf8ToUtf16LeStringLiteral("KEPHAL_BROWSER_DEBUG");
        var buf: [16]u16 = undefined;
        const n = K32.GetEnvironmentVariableW(key, &buf, buf.len);
        if (n > 0 and n < buf.len) {
            enabled = !(n == 1 and buf[0] == '0');
        }
    } else if (std.c.getenv("KEPHAL_BROWSER_DEBUG")) |ptr| {
        const val = std.mem.trim(u8, std.mem.span(ptr), " \t\r\n");
        enabled = val.len > 0 and !std.mem.eql(u8, val, "0") and !std.ascii.eqlIgnoreCase(val, "false");
    }
    debug_state.store(if (enabled) 2 else 1, .release);
    return enabled;
}

fn debugLog(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    if (!debugEnabled()) return;
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[kephal-gui:browser] " ++ fmt ++ "\n", args) catch return;
    std.Io.File.stderr().writeStreamingAll(io, line) catch {};
}

fn modsBits(m: root.ui.widgets.Mods) u8 {
    return @as(u8, @intFromBool(m.shift)) |
        (@as(u8, @intFromBool(m.ctrl)) << 1) |
        (@as(u8, @intFromBool(m.alt)) << 2) |
        (@as(u8, @intFromBool(m.super)) << 3);
}

pub const Surface = struct {
    a: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    engine_pid: u32,
    started_ms: i64,
    window: ?*root.ui.platform.Window,
    mutex: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    outgoing: std.ArrayList([]u8) = .empty,
    incoming: std.ArrayList(std.json.Parsed(shm.EngineMsg)) = .empty,
    thread: std.Thread,
    conn: ?local_stream.Conn = null,
    stopping: bool = false,
    failed: ?anyerror = null,
    readers: shm.Readers = .{},
    pub fn open(d: *D, path: Str) !*Surface {
        const s = try d.a.create(Surface);
        errdefer d.a.destroy(s);
        s.* = .{
            .a = d.a,
            .io = d.io,
            .window = d.window,
            .path = try d.a.dupe(u8, path),
            .engine_pid = d.pane.browser.engine.engine_pid,
            .started_ms = std.Io.Clock.awake.now(d.io).toMilliseconds(),
            .thread = undefined,
        };
        errdefer d.a.free(s.path);
        const pid: u32 = root.ui.platform.currentPid();
        debugLog(d.io, "surface open path={s} pid={d}", .{ path, pid });
        try s.send(shm.HostMsg{ .type = "hello", .pid = pid, .role = "surface", .shm_frames = true });
        errdefer s.clear();
        s.thread = try std.Thread.spawn(root.app.worker_thread, run, .{s});
        return s;
    }
    fn clear(s: *Surface) void {
        for (s.outgoing.items) |line| s.a.free(line);
        s.outgoing.deinit(s.a);
        for (s.incoming.items) |msg| msg.deinit();
        s.incoming.deinit(s.a);
        s.readers.deinit(s.a);
    }
    pub fn close(s: *Surface) void {
        s.mutex.lockUncancelable(s.io);
        s.stopping = true;
        if (s.conn) |*conn| conn.shutdown();
        s.cv.broadcast(s.io);
        s.mutex.unlock(s.io);
        s.thread.join();
        s.clear();
        s.a.free(s.path);
        s.a.destroy(s);
    }
    // The reader wakes the UI when a channel fails. Input and frame acks
    // belong to that channel only, including during the writer's shutdown.
    pub fn send(s: *Surface, msg: anytype) !void {
        s.enqueue(msg) catch |err| switch (err) {
            error.BrowserDisconnected => return,
            else => return err,
        };
    }
    fn enqueue(s: *Surface, msg: anytype) !void {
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
            debugLog(s.io, "surface readLoop failed err={s}", .{@errorName(err)});
            s.mutex.lockUncancelable(s.io);
            s.failed = err;
            s.mutex.unlock(s.io);
            root.Desktop.wake(s.window);
        };
    }
    fn readLoop(s: *Surface) !void {
        var conn = try local_stream.Conn.connect(s.a, s.path);
        debugLog(s.io, "surface connected path={s}", .{s.path});
        s.mutex.lockUncancelable(s.io);
        if (s.stopping) {
            s.mutex.unlock(s.io);
            conn.close();
            return;
        }
        s.conn = conn;
        const conn_ptr: *local_stream.Conn = &s.conn.?;
        s.mutex.unlock(s.io);
        const writer = std.Thread.spawn(root.app.worker_thread, writeLoop, .{ s, conn_ptr }) catch |err| {
            s.mutex.lockUncancelable(s.io);
            s.stopping = true;
            if (s.conn) |*c| c.close();
            s.conn = null;
            s.mutex.unlock(s.io);
            return err;
        };
        defer {
            s.mutex.lockUncancelable(s.io);
            s.stopping = true;
            if (s.conn) |*c| c.shutdown();
            s.cv.broadcast(s.io);
            s.mutex.unlock(s.io);
            writer.join();
            s.mutex.lockUncancelable(s.io);
            if (s.conn) |*c| c.close();
            s.conn = null;
            s.mutex.unlock(s.io);
        }
        var reader = local_stream.LineReader.init(s.a, conn_ptr, 4 << 20);
        defer reader.deinit();
        while (try reader.nextLine()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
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
    fn writeLoop(s: *Surface, conn: *local_stream.Conn) void {
        var wire_buf: std.ArrayList(u8) = .empty;
        defer wire_buf.deinit(s.a);
        defer conn.shutdown();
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
            wire_buf.clearRetainingCapacity();
            for (batch.items) |line| {
                wire_buf.appendSlice(s.a, line) catch return;
                wire_buf.append(s.a, '\n') catch return;
            }
            conn.writeAll(wire_buf.items) catch |err| {
                debugLog(s.io, "surface writeLoop failed err={s}", .{@errorName(err)});
                return;
            };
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
        // An exited engine may already have unlinked the whole SHM pool.
        if (failure) |err| return err;
        for (batch.items, 0..) |msg, i| {
            const v = msg.value;
            if (root.wb.same(v.type, "shm_pool")) {
                // A tab can close before we drain the announcement. Skip an
                // already unlinked pool and still acknowledge its frames.
                for (batch.items[i + 1 ..]) |later| {
                    const e = later.value;
                    if (e.tab_id == v.tab_id and e.pool == v.pool and root.wb.same(e.type, "shm_release")) break;
                } else try s.readers.announce(s.a, v);
            } else if (root.wb.same(v.type, "shm_release")) {
                s.readers.release(v);
            } else if (root.wb.same(v.type, "shm_frame")) {
                if (s.readers.find(v)) |reader| try d.pane.browser.publish(d.c, reader, v, d.pane.sink) else try s.send(v.frameRead());
            } else if (root.wb.same(v.type, "tab_cursor")) {
                try d.pane.browser.setCursor(d.c, v.tab_id, v.cursor);
            }
        }
    }
};

/// Only the GUI frame channel is disposable. The daemon retains control of
/// the tabs, so recovery uses a non-forcing ensure and never replays input.
pub const Recovery = struct {
    const delays = [_]f64{ 0.2, 0.7, 2.0 };
    failures: usize = 0,
    retry_at: ?f64 = null,
    ticket: ?u64 = null,

    fn failed(self: *Recovery, now: f64) void {
        self.ticket = null;
        self.failures +|= 1;
        self.retry_at = if (self.failures <= delays.len) now + delays[self.failures - 1] else null;
    }

    fn exhausted(self: Recovery) bool {
        return self.failures > delays.len;
    }
};

pub fn paneShown(d: *const D) bool {
    return d.work.workspace_open and d.work.surface.chrome().workspace_pane and
        d.work.mode == .chat and !d.work.bot_active and d.pane.tab == .browser and !d.pane.launcher_open;
}

fn wanted(d: *const D) bool {
    return paneShown(d) and d.pane.browser.tabs.len != 0 and d.store.connected and d.worker != null;
}

fn detach(d: *D) void {
    const s = d.catalog.surface orelse return;
    d.catalog.surface = null;
    s.close();
    d.pane.browser.detachSurface();
}

pub fn stop(d: *D) void {
    detach(d);
    d.catalog.browser_recovery = .{};
    d.pane.browser.surface_unavailable = false;
}

pub fn failed(d: *D, err: anyerror) void {
    if (!wanted(d)) return stop(d);
    const recovery = &d.catalog.browser_recovery;
    if (d.catalog.surface) |s| {
        // Do not carry failures across healthy sessions. A socket that
        // repeatedly accepts hello and then closes still exhausts its budget.
        if (std.Io.Clock.awake.now(d.io).toMilliseconds() - s.started_ms >= 10_000) recovery.* = .{};
    }
    detach(d);
    recovery.failed(d.c.now);
    debugLog(d.io, "surface disconnected err={s} failures={d}", .{ @errorName(err), recovery.failures });
    d.pane.browser.surface_unavailable = recovery.exhausted();
    d.c.requestFrame();
}

pub fn drain(d: *D) void {
    if (d.catalog.surface) |s| s.drain(d) catch |err| failed(d, err);
}

pub fn retry(d: *D) void {
    stop(d);
    d.catalog.browser_recovery.retry_at = d.c.now;
    d.c.requestFrame();
}

/// Called by the UI owner after projecting the current project's tabs.
/// The local start page has no renderer. Leave the engine free to go idle.
pub fn sync(d: *D) void {
    if (!wanted(d)) return stop(d);
    const b = &d.pane.browser;
    const engine = b.engine;
    const ready = root.wb.same(engine.status, "ready") and engine.socket_path.len != 0;
    if (d.catalog.surface) |s| {
        if (ready and engine.engine_pid == s.engine_pid and root.wb.same(s.path, engine.socket_path)) return;
        detach(d);
    }
    const recovery = &d.catalog.browser_recovery;
    if (recovery.ticket != null or recovery.exhausted()) return;
    if (recovery.retry_at) |due| {
        if (due > d.c.now) {
            d.c.scheduleRefresh(due - d.c.now);
            return;
        }
    }
    if (recovery.retry_at != null or root.wb.same(engine.status, "stopped")) {
        recovery.retry_at = null;
        recovery.ticket = d.submit("browser.ensure", .{}) catch |err| return failed(d, err);
        return;
    }
    if (!ready) return;
    d.catalog.surface = Surface.open(d, engine.socket_path) catch |err| return failed(d, err);
    b.last_size = null;
    b.sent_visible_tab = 0;
}

pub fn action(d: *D, a: root.workspace.WorkspaceAction) !void {
    const s = d.catalog.surface orelse {
        switch (a) {
            .browser_pointer => |v| if (v.kind == .down or v.kind == .up) {
                debugLog(d.io, "action DROPPED (surface == null) tab={d} kind={s} pos=({d:.1},{d:.1})", .{ v.tab_id, @tagName(v.kind), v.x, v.y });
            },
            else => {},
        }
        return;
    };
    const msg: shm.HostMsg = switch (a) {
        .browser_pointer => |v| blk: {
            if (v.kind == .down or v.kind == .up) {
                debugLog(d.io, "send mouse_button tab={d} kind={s} btn={s} clicks={d} pos=({d:.1},{d:.1}) mods=0x{x}", .{
                    v.tab_id, @tagName(v.kind), @tagName(v.button), v.clicks, v.x, v.y, modsBits(v.mods),
                });
            }
            break :blk .{
                .type = if (v.kind == .move or v.kind == .leave) "mouse_move" else "mouse_button",
                .tab_id = v.tab_id,
                .x = v.x,
                .y = v.y,
                .button = switch (v.button) {
                    .right => "secondary",
                    .middle => "middle",
                    else => "primary",
                },
                .leave = v.kind == .leave,
                .up = v.kind == .up,
                .clicks = if (v.kind == .down or v.kind == .up) @max(@as(u32, 1), v.clicks) else null,
                .mods = modsBits(v.mods),
            };
        },
        .browser_wheel => |v| .{ .type = "wheel", .tab_id = v.tab_id, .x = v.x, .y = v.y, .dx = v.dx, .dy = v.dy, .precise = v.precise, .mods = modsBits(v.mods) },
        .browser_resize => |v| .{ .type = "resize", .tab_id = v.tab_id, .width_pt = v.width, .height_pt = v.height, .scale = v.scale },
        .browser_key => |v| switch (v.kind) {
            .down, .up => .{
                .type = "key",
                .tab_id = v.tab_id,
                .down = v.kind == .down,
                .physical = physicalKey(v.code),
                .named = keyName(v.code),
                .repeat = v.repeated,
                .mods = modsBits(v.mods),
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
