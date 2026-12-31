//! Kit owns the SNI item, menu protocol, D-Bus connection and blocking event
//! loop. Only Kephal can decide whether hiding the last window is safe.
const std = @import("std");
const kit = @import("zui_kit");
const dbus = @import("kit_dbus");
const native = kit.tray;
const Allocator = std.mem.Allocator;

pub const Callback = *const fn (?*anyopaque) void;

pub const Handlers = struct {
    ctx: ?*anyopaque = null,
    on_show: ?Callback = null,
    on_quit: ?Callback = null,
    on_host_lost: ?Callback = null,
};

pub const MenuItemId = struct {
    pub const root: i32 = 0;
    pub const show: i32 = 1;
    pub const quit: i32 = 2;
};

pub fn menuLabelFor(item_id: i32, zh: bool) [:0]const u8 {
    return switch (item_id) {
        MenuItemId.show => if (zh) "显示窗口" else "Show window",
        MenuItemId.quit => if (zh) "退出" else "Quit",
        else => "",
    };
}

pub const AvailabilityState = struct {
    connected: bool = false,
    host_registered: bool = false,
    item_registered: bool = false,

    pub fn isAvailable(self: AvailabilityState) bool {
        return self.connected and self.host_registered and self.item_registered;
    }
};

// Kit requests RGBA at two icon scales, then packs network-order ARGB itself.
// Prepare both on theme changes, never resample in a D-Bus property request.
const Icon = struct {
    small: [22 * 22 * 4]u8,
    large: [44 * 44 * 4]u8,

    fn init(rgba: []const u8, width: u32, height: u32) ?Icon {
        const pixels = @as(u64, width) * height;
        if (pixels == 0 or pixels > rgba.len / 4) return null;
        var icon: Icon = undefined;
        scaleInto(&icon.large, 44, rgba, width, height);
        scaleInto(&icon.small, 22, &icon.large, 44, 44);
        return icon;
    }

    fn scaleInto(out: []u8, comptime dst_size: u32, rgba: []const u8, src_w: u32, src_h: u32) void {
        var dy: u32 = 0;
        while (dy < dst_size) : (dy += 1) {
            const y0: u32 = @intCast((@as(u64, dy) * src_h) / dst_size);
            const y1: u32 = @max(y0 + 1, @as(u32, @intCast((@as(u64, dy + 1) * src_h) / dst_size)));
            var dx: u32 = 0;
            while (dx < dst_size) : (dx += 1) {
                const x0: u32 = @intCast((@as(u64, dx) * src_w) / dst_size);
                const x1: u32 = @max(x0 + 1, @as(u32, @intCast((@as(u64, dx + 1) * src_w) / dst_size)));
                var sum_r: u64 = 0;
                var sum_g: u64 = 0;
                var sum_b: u64 = 0;
                var sum_a: u64 = 0;
                var count: u64 = 0;
                var sy: u32 = y0;
                while (sy < y1 and sy < src_h) : (sy += 1) {
                    var sx: u32 = x0;
                    while (sx < x1 and sx < src_w) : (sx += 1) {
                        const si = (@as(usize, sy) * src_w + sx) * 4;
                        sum_r += rgba[si + 0];
                        sum_g += rgba[si + 1];
                        sum_b += rgba[si + 2];
                        sum_a += rgba[si + 3];
                        count += 1;
                    }
                }
                const di = (@as(usize, dy) * dst_size + dx) * 4;
                out[di + 0] = @intCast(sum_r / count);
                out[di + 1] = @intCast(sum_g / count);
                out[di + 2] = @intCast(sum_b / count);
                out[di + 3] = @intCast(sum_a / count);
            }
        }
    }

    fn fallback() Icon {
        const size = 24;
        var out: [size * size * 4]u8 = @splat(0);
        const center: f32 = 11.5;
        const radius: f32 = 10.5;
        for (0..size) |y| {
            for (0..size) |x| {
                const fx: f32 = @as(f32, @floatFromInt(x)) - center;
                const fy: f32 = @as(f32, @floatFromInt(y)) - center;
                const ax = @abs(fx);
                const ay = @abs(fy);
                // Rounded-square SDF (half-size 9.5, corner radius 4.5)
                const qx = @max(ax - 5.0, 0.0);
                const qy = @max(ay - 5.0, 0.0);
                const dist = @sqrt(qx * qx + qy * qy) - 4.5;
                if (dist > 0.75) continue;
                const edge_alpha = std.math.clamp(0.75 - dist, 0.0, 1.0);
                // Subtle vertical emerald/teal gradient
                const t = std.math.clamp(@as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(size - 1)), 0.0, 1.0);
                var r: f32 = 34.0 + (22.0 - 34.0) * t;
                var g: f32 = 178.0 + (128.0 - 178.0) * t;
                var b: f32 = 158.0 + (124.0 - 158.0) * t;
                // Bright centered 4-point star
                const star = (@sqrt(ax) + @sqrt(ay));
                if (star < 2.95 and (ax * ax + ay * ay) < radius * radius) {
                    const s_mix = std.math.clamp((2.95 - star) / 0.55, 0.0, 1.0);
                    r = r + (250.0 - r) * s_mix;
                    g = g + (254.0 - g) * s_mix;
                    b = b + (253.0 - b) * s_mix;
                }
                const idx = (y * size + x) * 4;
                out[idx + 0] = @intFromFloat(@round(r));
                out[idx + 1] = @intFromFloat(@round(g));
                out[idx + 2] = @intFromFloat(@round(b));
                out[idx + 3] = @intFromFloat(@round(edge_alpha * 255.0));
            }
        }
        return init(&out, size, size).?;
    }
};

const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),
    fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

// The icon callback has no user data. It runs synchronously on the loop
// thread, so separate windows can supply separate icon sets.
threadlocal var icon_source: ?*Tray = null;

pub const Tray = struct {
    handlers: Handlers,
    loop: kit.loop.Loop,
    available: std.atomic.Value(bool) = .init(false),
    zh: std.atomic.Value(bool),
    icon_lock: SpinLock = .{},
    icon: Icon,
    dirty: std.atomic.Value(bool) = .init(false),
    stop_requested: std.atomic.Value(bool) = .init(false),
    worker: std.Thread = undefined,

    pub fn create(handlers: Handlers) ?*Tray {
        const a = std.heap.c_allocator;
        const self = a.create(Tray) catch return null;
        self.* = .{
            .handlers = handlers,
            .zh = .init(detectLocaleZh()),
            .icon = Icon.fallback(),
            .loop = kit.loop.Loop.init(a, .{}) catch {
                a.destroy(self);
                return null;
            },
        };
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.loop.deinit();
            a.destroy(self);
            return null;
        };
        return self;
    }

    pub fn destroy(self: *Tray) void {
        self.stop_requested.store(true, .release);
        self.loop.waker().wake();
        self.worker.join();
        self.loop.deinit();
        std.heap.c_allocator.destroy(self);
    }

    pub fn isAvailable(self: *Tray) bool {
        return self.available.load(.acquire);
    }

    pub fn setLanguage(self: *Tray, zh: bool) void {
        if (self.zh.swap(zh, .acq_rel) != zh) self.changed();
    }

    pub fn setIconRgba(self: *Tray, rgba: []const u8, width: u32, height: u32) void {
        const icon = Icon.init(rgba, width, height) orelse return;
        self.icon_lock.lock();
        self.icon = icon;
        self.icon_lock.unlock();
        self.changed();
    }

    fn changed(self: *Tray) void {
        if (!self.dirty.swap(true, .acq_rel)) self.loop.waker().wake();
    }

    fn setAvailable(self: *Tray, value: bool) void {
        const was = self.available.swap(value, .acq_rel);
        if (was and !value and !self.stop_requested.load(.acquire)) {
            if (self.handlers.on_host_lost) |cb| cb(self.handlers.ctx);
        }
    }

    fn workerMain(self: *Tray) void {
        defer self.setAvailable(false);
        icon_source = self;
        defer icon_source = null;
        var buf: [96]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "org.kde.StatusNotifierItem-{d}-1", .{std.os.linux.getpid()}) catch return;
        var item: native.Tray = undefined;
        var guard: HostGuard = .{ .tray = self };
        const tip: native.Tip = .{ .title = "Kephal" };
        item.open(std.heap.c_allocator, &self.loop, .{
            .id = "kephal",
            .title = "Kephal",
            .tip = tip,
            .bus_name = name,
            .sink = .{ .context = self, .event = event },
            .source = .{ .context = self, .children = children },
            .render_icon = renderIcon,
        }) catch return;
        defer item.close();
        while (!self.stop_requested.load(.acquire)) {
            // Only registration deadlines and actual bus or UI traffic wake us.
            self.loop.turn(self.loop.waitMs()) catch return;
            if (self.stop_requested.load(.acquire)) break;
            guard.sync(&item) catch return;
            if (self.dirty.swap(false, .acq_rel)) item.update(tip) catch return;
        }
    }

    fn children(ctx: *anyopaque, arena: Allocator, parent: i32) Allocator.Error![]const native.MenuItem {
        if (parent != MenuItemId.root) return &.{};
        const self: *Tray = @ptrCast(@alignCast(ctx));
        const zh = self.zh.load(.acquire);
        return arena.dupe(native.MenuItem, &.{
            .{ .id = MenuItemId.show, .label = menuLabelFor(MenuItemId.show, zh) },
            .{ .id = MenuItemId.quit, .label = menuLabelFor(MenuItemId.quit, zh) },
        });
    }

    fn event(ctx: *anyopaque, action: native.Event) void {
        const self: *Tray = @ptrCast(@alignCast(ctx));
        const id = switch (action) {
            .activate, .popup, .middle => MenuItemId.show,
            .pick => |picked| picked,
            .out_of_memory => return self.setAvailable(false),
            .scroll => return,
        };
        switch (id) {
            MenuItemId.show => if (self.handlers.on_show) |cb| cb(self.handlers.ctx),
            MenuItemId.quit => if (self.handlers.on_quit) |cb| cb(self.handlers.ctx),
            else => {},
        }
    }

    fn renderIcon(width: u32, height: u32, pixels: []u8) void {
        const self = icon_source orelse return @memset(pixels, 0);
        self.icon_lock.lock();
        defer self.icon_lock.unlock();
        if (width != height) return @memset(pixels, 0);
        switch (width) {
            22 => @memcpy(pixels, &self.icon.small),
            44 => @memcpy(pixels, &self.icon.large),
            else => @memset(pixels, 0),
        }
    }
};

/// A watcher accepting an item does not imply a panel can display it. Share
/// Kit's own connection, including its lifetime and reconnect handling.
const HostGuard = struct {
    const watcher = "org.kde.StatusNotifierWatcher";
    const path = "/StatusNotifierWatcher";
    tray: *Tray,
    connection: ?*dbus.Connection = null,
    subscribed: u8 = 0,
    pending: ?dbus.Pending = null,
    registered: bool = false,

    fn sync(self: *HostGuard, item: *native.Tray) !void {
        if (item.host == null or item.host.?.closed) {
            // The kit tears down subscriptions and outstanding calls on close.
            self.* = .{ .tray = self.tray };
            self.tray.setAvailable(false);
            return;
        }
        const host = item.host.?;
        const c = host.connection;
        if (self.connection != c) {
            self.* = .{ .tray = self.tray, .connection = c };
            _ = try c.subscribe(dbus.bus_name, dbus.bus_path, dbus.bus_name, "NameOwnerChanged", .init(self, ownerChanged), .init(self, added));
            inline for (.{ "StatusNotifierHostRegistered", "StatusNotifierHostUnregistered" }) |signal| {
                _ = try c.subscribe(watcher, path, watcher, signal, .init(self, hostChanged), .init(self, added));
            }
        }
        const status = item.status();
        const state = AvailabilityState{
            .connected = status.connected,
            .host_registered = self.registered,
            .item_registered = status.shown and host.registering == null,
        };
        self.tray.setAvailable(state.isAvailable());
    }

    fn added(self: *HostGuard, result: dbus.Outcome(void)) void {
        if (result != .ok) return;
        self.subscribed += 1;
        if (self.subscribed == 3) self.query();
    }

    fn ownerChanged(self: *HostGuard, message: dbus.Message) void {
        const body = message.body;
        if (body.len != 3 or body[0] != .string or body[2] != .string) return;
        if (!std.mem.eql(u8, body[0].string, watcher)) return;
        self.invalidate();
        if (body[2].string.len != 0) self.query();
    }

    fn hostChanged(self: *HostGuard, message: dbus.Message) void {
        if (std.mem.eql(u8, message.member, "StatusNotifierHostUnregistered")) self.invalidate();
        self.query();
    }

    fn invalidate(self: *HostGuard) void {
        if (self.pending) |old| self.connection.?.cancel(old);
        self.pending = null;
        self.registered = false;
        self.tray.setAvailable(false);
    }

    fn query(self: *HostGuard) void {
        if (self.subscribed != 3) return;
        const c = self.connection.?;
        if (self.pending) |old| c.cancel(old);
        var failure: dbus.Failure = undefined;
        self.pending = c.property(watcher, path, watcher, "IsStatusNotifierHostRegistered", .init(self, reply), &failure) catch {
            self.pending = null;
            self.registered = false;
            return;
        };
    }

    fn reply(self: *HostGuard, result: dbus.Outcome(dbus.Value)) void {
        self.pending = null;
        self.registered = result == .ok and result.ok == .boolean and result.ok.boolean;
    }
};

fn detectLocaleZh() bool {
    for ([_][:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| {
        if (std.c.getenv(key)) |val| {
            const s = std.mem.span(val);
            if (s.len > 0) return std.ascii.startsWithIgnoreCase(s, "zh");
        }
    }
    return false;
}

test "Kit receives RGBA, including alpha at both scales, and invalid images are ignored" {
    const pixel = [_]u8{ 0x11, 0x22, 0x33, 0xee };
    const icon = Icon.init(&pixel, 1, 1).?;
    try std.testing.expectEqualSlices(u8, &pixel, icon.small[0..4]);
    try std.testing.expectEqualSlices(u8, &pixel, icon.large[icon.large.len - 4 ..]);
    try std.testing.expect(Icon.init(&pixel, 128, 128) == null);
    try std.testing.expect(Icon.init(&pixel, 0, 1) == null);
}

test "AvailabilityState requires live connection, registered host, and registered item" {
    try std.testing.expect(!(AvailabilityState{}).isAvailable());
    try std.testing.expect(!(AvailabilityState{ .connected = true, .item_registered = true }).isAvailable());
    try std.testing.expect(!(AvailabilityState{ .connected = true, .host_registered = true }).isAvailable());
    try std.testing.expect((AvailabilityState{ .connected = true, .host_registered = true, .item_registered = true }).isAvailable());
}

test "menuLabelFor returns bilingual Show window and Quit labels" {
    try std.testing.expectEqualStrings("Show window", menuLabelFor(MenuItemId.show, false));
    try std.testing.expectEqualStrings("Quit", menuLabelFor(MenuItemId.quit, false));
    try std.testing.expectEqualStrings("显示窗口", menuLabelFor(MenuItemId.show, true));
    try std.testing.expectEqualStrings("退出", menuLabelFor(MenuItemId.quit, true));
}

test "Kit menu events and watcher loss preserve access to the window" {
    const t = std.testing;
    const Counts = struct {
        show: usize = 0,
        quit: usize = 0,
        lost: usize = 0,

        fn get(ctx: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn onShow(ctx: ?*anyopaque) void {
            get(ctx).show += 1;
        }
        fn onQuit(ctx: ?*anyopaque) void {
            get(ctx).quit += 1;
        }
        fn onLost(ctx: ?*anyopaque) void {
            get(ctx).lost += 1;
        }
    };
    var counts = Counts{};
    var tray: Tray = .{
        .handlers = .{ .ctx = &counts, .on_show = Counts.onShow, .on_quit = Counts.onQuit, .on_host_lost = Counts.onLost },
        .loop = try kit.loop.Loop.init(t.allocator, .{}),
        .zh = .init(false),
        .icon = Icon.fallback(),
    };
    defer tray.loop.deinit();
    tray.setLanguage(true);
    const menu = try Tray.children(&tray, t.allocator, MenuItemId.root);
    defer t.allocator.free(menu);
    try t.expectEqual(2, menu.len);
    try t.expectEqualStrings("显示窗口", menu[0].label);
    try t.expectEqualStrings("退出", menu[1].label);
    Tray.event(&tray, .{ .pick = menu[0].id });
    Tray.event(&tray, .middle);
    Tray.event(&tray, .{ .pick = menu[1].id });
    Tray.event(&tray, .{ .pick = 999 });
    try t.expectEqual(2, counts.show);
    try t.expectEqual(1, counts.quit);

    var guard: HostGuard = .{ .tray = &tray };
    guard.reply(.{ .ok = .{ .string = "not a boolean" } });
    try t.expect(!guard.registered);
    guard.reply(.{ .ok = .{ .boolean = true } });
    try t.expect(guard.registered);
    try t.expect(!tray.isAvailable());
    tray.setAvailable(true);

    var change: dbus.Message = .{
        .sender = dbus.bus_name,
        .path = dbus.bus_path,
        .interface = dbus.bus_name,
        .member = "NameOwnerChanged",
        .body = &.{ .{ .string = "unrelated" }, .{ .string = ":1.4" }, .{ .string = "" } },
    };
    guard.ownerChanged(change);
    try t.expect(tray.isAvailable());
    change.body = &.{ .{ .string = HostGuard.watcher }, .{ .string = ":1.5" }, .{ .string = "" } };
    guard.ownerChanged(change);
    guard.ownerChanged(change);
    try t.expect(!guard.registered and !tray.isAvailable());
    try t.expectEqual(1, counts.lost);
    tray.setAvailable(true);
    tray.stop_requested.store(true, .release);
    guard.invalidate();
    try t.expectEqual(1, counts.lost);
}
