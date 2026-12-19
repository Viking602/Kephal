//! Linux desktop system tray via Freedesktop/KDE StatusNotifierItem (`org.kde.StatusNotifierItem`)
//! and Canonical D-Bus Menu (`com.canonical.dbusmenu`), dynamically loaded from `libdbus-1.so.3`
//! with zero link-time dependencies.
//!
//! Safety guarantees:
//! - Uses one private session-bus connection on a background thread (`poll` over wake fd + D-Bus fd, 0% CPU at rest).
//! - Reports `isAvailable() == true` ONLY when `org.kde.StatusNotifierWatcher` confirms a live host
//!   (`IsStatusNotifierHostRegistered == true`) AND `RegisterStatusNotifierItem` succeeded.
//! - Monitors `StatusNotifierHostRegistered`, `StatusNotifierHostUnregistered`, and `NameOwnerChanged`
//!   so tray restarts auto-re-register and host loss immediately invokes `on_host_lost` (preventing
//!   an unrecoverable hidden window).
const std = @import("std");
const builtin = @import("builtin");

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

/// Convert RGBA8 pixels (`src_w * src_h * 4`) to StatusNotifierItem `IconPixmap` format:
/// network byte-order (big-endian) ARGB32 (`[A, R, G, B]`), box-downscaled to `dst_size x dst_size`.
pub fn rgbaToArgb32BeAlloc(
    a: std.mem.Allocator,
    rgba: []const u8,
    src_w: u32,
    src_h: u32,
    dst_size: u32,
) ![]u8 {
    if (src_w == 0 or src_h == 0 or dst_size == 0) return error.InvalidDimensions;
    const expected_len = @as(usize, src_w) * @as(usize, src_h) * 4;
    if (rgba.len < expected_len) return error.InvalidDimensions;

    const out = try a.alloc(u8, @as(usize, dst_size) * @as(usize, dst_size) * 4);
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
            if (count == 0) {
                out[di + 0] = 0;
                out[di + 1] = 0;
                out[di + 2] = 0;
                out[di + 3] = 0;
            } else {
                // StatusNotifierItem IconPixmap uses network byte-order ARGB32: [A, R, G, B].
                out[di + 0] = @intCast(sum_a / count);
                out[di + 1] = @intCast(sum_r / count);
                out[di + 2] = @intCast(sum_g / count);
                out[di + 3] = @intCast(sum_b / count);
            }
        }
    }
    return out;
}

/// Build a crisp built-in 24x24 ARGB32-BE Kephal fallback icon so the tray icon
/// always renders even on icon-themeless environments (e.g. minimal NixOS/Wayland bars).
pub fn buildFallbackIconArgb32BeAlloc(a: std.mem.Allocator) ![]u8 {
    const size: usize = 24;
    const out = try a.alloc(u8, size * size * 4);
    @memset(out, 0);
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
            out[idx + 0] = @intFromFloat(@round(edge_alpha * 255.0));
            out[idx + 1] = @intFromFloat(@round(r));
            out[idx + 2] = @intFromFloat(@round(g));
            out[idx + 3] = @intFromFloat(@round(b));
        }
    }
    return out;
}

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

// ── D-Bus C ABI definitions (loaded dynamically from libdbus-1.so.3 on Linux) ─

const DBusConnection = opaque {};
const DBusMessage = opaque {};

const DBusError = extern struct {
    name: ?[*:0]const u8 = null,
    message: ?[*:0]const u8 = null,
    flags: c_uint = 0,
    padding1: ?*anyopaque = null,
};

const DBusMessageIter = extern struct {
    dummy1: ?*anyopaque = null,
    dummy2: ?*anyopaque = null,
    dummy3: u32 = 0,
    dummy4: c_int = 0,
    dummy5: c_int = 0,
    dummy6: c_int = 0,
    dummy7: c_int = 0,
    dummy8: c_int = 0,
    dummy9: c_int = 0,
    dummy10: c_int = 0,
    dummy11: c_int = 0,
    pad1: c_int = 0,
    pad2: ?*anyopaque = null,
    pad3: ?*anyopaque = null,
};

const dbus_type_byte: c_int = 'y';
const dbus_type_boolean: c_int = 'b';
const dbus_type_int32: c_int = 'i';
const dbus_type_uint32: c_int = 'u';
const dbus_type_string: c_int = 's';
const dbus_type_object_path: c_int = 'o';
const dbus_type_array: c_int = 'a';
const dbus_type_variant: c_int = 'v';
const dbus_type_struct: c_int = 'r';
const dbus_type_dict_entry: c_int = 'e';

const dbus_message_type_method_call: c_int = 1;
const dbus_message_type_method_return: c_int = 2;
const dbus_message_type_error: c_int = 3;
const dbus_message_type_signal: c_int = 4;

const dbus_name_flag_do_not_queue: c_uint = 0x4;

const DbusApi = struct {
    lib: std.DynLib,
    threads_init_default: ?*const fn () callconv(.c) u32,
    error_init: *const fn (*DBusError) callconv(.c) void,
    error_free: *const fn (*DBusError) callconv(.c) void,
    error_is_set: *const fn (*const DBusError) callconv(.c) u32,
    connection_open_private: *const fn ([*:0]const u8, *DBusError) callconv(.c) ?*DBusConnection,
    connection_set_exit_on_disconnect: *const fn (*DBusConnection, u32) callconv(.c) void,
    connection_close: *const fn (*DBusConnection) callconv(.c) void,
    connection_unref: *const fn (*DBusConnection) callconv(.c) void,
    connection_get_is_connected: *const fn (*DBusConnection) callconv(.c) u32,
    connection_get_unix_fd: *const fn (*DBusConnection, *c_int) callconv(.c) u32,
    connection_flush: *const fn (*DBusConnection) callconv(.c) void,
    connection_read_write: *const fn (*DBusConnection, c_int) callconv(.c) u32,
    connection_pop_message: *const fn (*DBusConnection) callconv(.c) ?*DBusMessage,
    connection_send: *const fn (*DBusConnection, *DBusMessage, ?*u32) callconv(.c) u32,
    bus_register: *const fn (*DBusConnection, *DBusError) callconv(.c) u32,
    bus_request_name: *const fn (*DBusConnection, [*:0]const u8, c_uint, *DBusError) callconv(.c) c_int,
    bus_add_match: *const fn (*DBusConnection, [*:0]const u8, ?*DBusError) callconv(.c) void,
    message_new_method_call: *const fn (?[*:0]const u8, [*:0]const u8, ?[*:0]const u8, [*:0]const u8) callconv(.c) ?*DBusMessage,
    message_new_method_return: *const fn (*DBusMessage) callconv(.c) ?*DBusMessage,
    message_new_error: *const fn (*DBusMessage, [*:0]const u8, ?[*:0]const u8) callconv(.c) ?*DBusMessage,
    message_new_signal: *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) ?*DBusMessage,
    message_unref: *const fn (*DBusMessage) callconv(.c) void,
    message_get_type: *const fn (*DBusMessage) callconv(.c) c_int,
    message_get_reply_serial: *const fn (*DBusMessage) callconv(.c) u32,
    message_get_path: *const fn (*DBusMessage) callconv(.c) ?[*:0]const u8,
    message_get_interface: *const fn (*DBusMessage) callconv(.c) ?[*:0]const u8,
    message_get_member: *const fn (*DBusMessage) callconv(.c) ?[*:0]const u8,
    message_is_signal: *const fn (*DBusMessage, [*:0]const u8, [*:0]const u8) callconv(.c) u32,
    message_iter_init: *const fn (*DBusMessage, *DBusMessageIter) callconv(.c) u32,
    message_iter_get_arg_type: *const fn (*DBusMessageIter) callconv(.c) c_int,
    message_iter_get_basic: *const fn (*DBusMessageIter, *anyopaque) callconv(.c) void,
    message_iter_recurse: *const fn (*DBusMessageIter, *DBusMessageIter) callconv(.c) void,
    message_iter_next: *const fn (*DBusMessageIter) callconv(.c) u32,
    message_iter_init_append: *const fn (*DBusMessage, *DBusMessageIter) callconv(.c) void,
    message_iter_append_basic: *const fn (*DBusMessageIter, c_int, *const anyopaque) callconv(.c) u32,
    message_iter_append_fixed_array: *const fn (*DBusMessageIter, c_int, *const anyopaque, c_int) callconv(.c) u32,
    message_iter_open_container: *const fn (*DBusMessageIter, c_int, ?[*:0]const u8, *DBusMessageIter) callconv(.c) u32,
    message_iter_close_container: *const fn (*DBusMessageIter, *DBusMessageIter) callconv(.c) u32,
    message_iter_abandon_container: *const fn (*DBusMessageIter, *DBusMessageIter) callconv(.c) void,

    fn open() ?DbusApi {
        var lib = std.DynLib.open("libdbus-1.so.3") catch
            std.DynLib.open("libdbus-1.so") catch
            return null;
        errdefer lib.close();
        const api = DbusApi{
            .lib = lib,
            .threads_init_default = lib.lookup(*const fn () callconv(.c) u32, "dbus_threads_init_default"),
            .error_init = lib.lookup(*const fn (*DBusError) callconv(.c) void, "dbus_error_init") orelse return null,
            .error_free = lib.lookup(*const fn (*DBusError) callconv(.c) void, "dbus_error_free") orelse return null,
            .error_is_set = lib.lookup(*const fn (*const DBusError) callconv(.c) u32, "dbus_error_is_set") orelse return null,
            .connection_open_private = lib.lookup(*const fn ([*:0]const u8, *DBusError) callconv(.c) ?*DBusConnection, "dbus_connection_open_private") orelse return null,
            .connection_set_exit_on_disconnect = lib.lookup(*const fn (*DBusConnection, u32) callconv(.c) void, "dbus_connection_set_exit_on_disconnect") orelse return null,
            .connection_close = lib.lookup(*const fn (*DBusConnection) callconv(.c) void, "dbus_connection_close") orelse return null,
            .connection_unref = lib.lookup(*const fn (*DBusConnection) callconv(.c) void, "dbus_connection_unref") orelse return null,
            .connection_get_is_connected = lib.lookup(*const fn (*DBusConnection) callconv(.c) u32, "dbus_connection_get_is_connected") orelse return null,
            .connection_get_unix_fd = lib.lookup(*const fn (*DBusConnection, *c_int) callconv(.c) u32, "dbus_connection_get_unix_fd") orelse return null,
            .connection_flush = lib.lookup(*const fn (*DBusConnection) callconv(.c) void, "dbus_connection_flush") orelse return null,
            .connection_read_write = lib.lookup(*const fn (*DBusConnection, c_int) callconv(.c) u32, "dbus_connection_read_write") orelse return null,
            .connection_pop_message = lib.lookup(*const fn (*DBusConnection) callconv(.c) ?*DBusMessage, "dbus_connection_pop_message") orelse return null,
            .connection_send = lib.lookup(*const fn (*DBusConnection, *DBusMessage, ?*u32) callconv(.c) u32, "dbus_connection_send") orelse return null,
            .bus_register = lib.lookup(*const fn (*DBusConnection, *DBusError) callconv(.c) u32, "dbus_bus_register") orelse return null,
            .bus_request_name = lib.lookup(*const fn (*DBusConnection, [*:0]const u8, c_uint, *DBusError) callconv(.c) c_int, "dbus_bus_request_name") orelse return null,
            .bus_add_match = lib.lookup(*const fn (*DBusConnection, [*:0]const u8, ?*DBusError) callconv(.c) void, "dbus_bus_add_match") orelse return null,
            .message_new_method_call = lib.lookup(*const fn (?[*:0]const u8, [*:0]const u8, ?[*:0]const u8, [*:0]const u8) callconv(.c) ?*DBusMessage, "dbus_message_new_method_call") orelse return null,
            .message_new_method_return = lib.lookup(*const fn (*DBusMessage) callconv(.c) ?*DBusMessage, "dbus_message_new_method_return") orelse return null,
            .message_new_error = lib.lookup(*const fn (*DBusMessage, [*:0]const u8, ?[*:0]const u8) callconv(.c) ?*DBusMessage, "dbus_message_new_error") orelse return null,
            .message_new_signal = lib.lookup(*const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) ?*DBusMessage, "dbus_message_new_signal") orelse return null,
            .message_unref = lib.lookup(*const fn (*DBusMessage) callconv(.c) void, "dbus_message_unref") orelse return null,
            .message_get_type = lib.lookup(*const fn (*DBusMessage) callconv(.c) c_int, "dbus_message_get_type") orelse return null,
            .message_get_reply_serial = lib.lookup(*const fn (*DBusMessage) callconv(.c) u32, "dbus_message_get_reply_serial") orelse return null,
            .message_get_path = lib.lookup(*const fn (*DBusMessage) callconv(.c) ?[*:0]const u8, "dbus_message_get_path") orelse return null,
            .message_get_interface = lib.lookup(*const fn (*DBusMessage) callconv(.c) ?[*:0]const u8, "dbus_message_get_interface") orelse return null,
            .message_get_member = lib.lookup(*const fn (*DBusMessage) callconv(.c) ?[*:0]const u8, "dbus_message_get_member") orelse return null,
            .message_is_signal = lib.lookup(*const fn (*DBusMessage, [*:0]const u8, [*:0]const u8) callconv(.c) u32, "dbus_message_is_signal") orelse return null,
            .message_iter_init = lib.lookup(*const fn (*DBusMessage, *DBusMessageIter) callconv(.c) u32, "dbus_message_iter_init") orelse return null,
            .message_iter_get_arg_type = lib.lookup(*const fn (*DBusMessageIter) callconv(.c) c_int, "dbus_message_iter_get_arg_type") orelse return null,
            .message_iter_get_basic = lib.lookup(*const fn (*DBusMessageIter, *anyopaque) callconv(.c) void, "dbus_message_iter_get_basic") orelse return null,
            .message_iter_recurse = lib.lookup(*const fn (*DBusMessageIter, *DBusMessageIter) callconv(.c) void, "dbus_message_iter_recurse") orelse return null,
            .message_iter_next = lib.lookup(*const fn (*DBusMessageIter) callconv(.c) u32, "dbus_message_iter_next") orelse return null,
            .message_iter_init_append = lib.lookup(*const fn (*DBusMessage, *DBusMessageIter) callconv(.c) void, "dbus_message_iter_init_append") orelse return null,
            .message_iter_append_basic = lib.lookup(*const fn (*DBusMessageIter, c_int, *const anyopaque) callconv(.c) u32, "dbus_message_iter_append_basic") orelse return null,
            .message_iter_append_fixed_array = lib.lookup(*const fn (*DBusMessageIter, c_int, *const anyopaque, c_int) callconv(.c) u32, "dbus_message_iter_append_fixed_array") orelse return null,
            .message_iter_open_container = lib.lookup(*const fn (*DBusMessageIter, c_int, ?[*:0]const u8, *DBusMessageIter) callconv(.c) u32, "dbus_message_iter_open_container") orelse return null,
            .message_iter_close_container = lib.lookup(*const fn (*DBusMessageIter, *DBusMessageIter) callconv(.c) u32, "dbus_message_iter_close_container") orelse return null,
            .message_iter_abandon_container = lib.lookup(*const fn (*DBusMessageIter, *DBusMessageIter) callconv(.c) void, "dbus_message_iter_abandon_container") orelse return null,
        };
        if (api.threads_init_default) |init_fn| _ = init_fn();
        return api;
    }

    fn close(self: *DbusApi) void {
        self.lib.close();
    }
};

const sni_object_path: [:0]const u8 = "/StatusNotifierItem";
const menu_object_path: [:0]const u8 = "/MenuBar";
const sni_iface: [:0]const u8 = "org.kde.StatusNotifierItem";
const watcher_bus: [:0]const u8 = "org.kde.StatusNotifierWatcher";
const watcher_path: [:0]const u8 = "/StatusNotifierWatcher";
const dbusmenu_iface: [:0]const u8 = "com.canonical.dbusmenu";
const props_iface: [:0]const u8 = "org.freedesktop.DBus.Properties";
const introspect_iface: [:0]const u8 = "org.freedesktop.DBus.Introspectable";
const peer_iface: [:0]const u8 = "org.freedesktop.DBus.Peer";

const sni_introspect_xml: [:0]const u8 =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\  <interface name="org.freedesktop.DBus.Introspectable">
    \\    <method name="Introspect"><arg name="data" type="s" direction="out"/></method>
    \\  </interface>
    \\  <interface name="org.freedesktop.DBus.Properties">
    \\    <method name="Get">
    \\      <arg name="interface" type="s" direction="in"/>
    \\      <arg name="property" type="s" direction="in"/>
    \\      <arg name="value" type="v" direction="out"/>
    \\    </method>
    \\    <method name="GetAll">
    \\      <arg name="interface" type="s" direction="in"/>
    \\      <arg name="properties" type="a{sv}" direction="out"/>
    \\    </method>
    \\    <method name="Set">
    \\      <arg name="interface" type="s" direction="in"/>
    \\      <arg name="property" type="s" direction="in"/>
    \\      <arg name="value" type="v" direction="in"/>
    \\    </method>
    \\  </interface>
    \\  <interface name="org.kde.StatusNotifierItem">
    \\    <property name="Category" type="s" access="read"/>
    \\    <property name="Id" type="s" access="read"/>
    \\    <property name="Title" type="s" access="read"/>
    \\    <property name="Status" type="s" access="read"/>
    \\    <property name="WindowId" type="u" access="read"/>
    \\    <property name="IconName" type="s" access="read"/>
    \\    <property name="IconThemePath" type="s" access="read"/>
    \\    <property name="IconPixmap" type="a(iiay)" access="read"/>
    \\    <property name="OverlayIconName" type="s" access="read"/>
    \\    <property name="AttentionIconName" type="s" access="read"/>
    \\    <property name="ItemIsMenu" type="b" access="read"/>
    \\    <property name="Menu" type="o" access="read"/>
    \\    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    \\    <method name="Activate">
    \\      <arg name="x" type="i" direction="in"/>
    \\      <arg name="y" type="i" direction="in"/>
    \\    </method>
    \\    <method name="SecondaryActivate">
    \\      <arg name="x" type="i" direction="in"/>
    \\      <arg name="y" type="i" direction="in"/>
    \\    </method>
    \\    <method name="ContextMenu">
    \\      <arg name="x" type="i" direction="in"/>
    \\      <arg name="y" type="i" direction="in"/>
    \\    </method>
    \\    <method name="Scroll">
    \\      <arg name="delta" type="i" direction="in"/>
    \\      <arg name="orientation" type="s" direction="in"/>
    \\    </method>
    \\    <signal name="NewTitle"/>
    \\    <signal name="NewIcon"/>
    \\    <signal name="NewStatus"><arg name="status" type="s"/></signal>
    \\  </interface>
    \\</node>
;

const menu_introspect_xml: [:0]const u8 =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\  <interface name="org.freedesktop.DBus.Introspectable">
    \\    <method name="Introspect"><arg name="data" type="s" direction="out"/></method>
    \\  </interface>
    \\  <interface name="org.freedesktop.DBus.Properties">
    \\    <method name="Get">
    \\      <arg name="interface" type="s" direction="in"/>
    \\      <arg name="property" type="s" direction="in"/>
    \\      <arg name="value" type="v" direction="out"/>
    \\    </method>
    \\    <method name="GetAll">
    \\      <arg name="interface" type="s" direction="in"/>
    \\      <arg name="properties" type="a{sv}" direction="out"/>
    \\    </method>
    \\  </interface>
    \\  <interface name="com.canonical.dbusmenu">
    \\    <property name="Version" type="u" access="read"/>
    \\    <property name="TextDirection" type="s" access="read"/>
    \\    <property name="Status" type="s" access="read"/>
    \\    <property name="IconThemePath" type="as" access="read"/>
    \\    <method name="GetLayout">
    \\      <arg name="parentId" type="i" direction="in"/>
    \\      <arg name="recursionDepth" type="i" direction="in"/>
    \\      <arg name="propertyNames" type="as" direction="in"/>
    \\      <arg name="revision" type="u" direction="out"/>
    \\      <arg name="layout" type="(ia{sv}av)" direction="out"/>
    \\    </method>
    \\    <method name="GetGroupProperties">
    \\      <arg name="ids" type="ai" direction="in"/>
    \\      <arg name="propertyNames" type="as" direction="in"/>
    \\      <arg name="properties" type="a(ia{sv})" direction="out"/>
    \\    </method>
    \\    <method name="GetProperty">
    \\      <arg name="id" type="i" direction="in"/>
    \\      <arg name="name" type="s" direction="in"/>
    \\      <arg name="value" type="v" direction="out"/>
    \\    </method>
    \\    <method name="AboutToShow">
    \\      <arg name="id" type="i" direction="in"/>
    \\      <arg name="needUpdate" type="b" direction="out"/>
    \\    </method>
    \\    <method name="AboutToShowGroup">
    \\      <arg name="ids" type="ai" direction="in"/>
    \\      <arg name="updatesNeeded" type="ai" direction="out"/>
    \\      <arg name="idErrors" type="ai" direction="out"/>
    \\    </method>
    \\    <method name="Event">
    \\      <arg name="id" type="i" direction="in"/>
    \\      <arg name="eventId" type="s" direction="in"/>
    \\      <arg name="data" type="v" direction="in"/>
    \\      <arg name="timestamp" type="u" direction="in"/>
    \\    </method>
    \\    <method name="EventGroup">
    \\      <arg name="events" type="a(isvu)" direction="in"/>
    \\      <arg name="idErrors" type="ai" direction="out"/>
    \\    </method>
    \\    <signal name="LayoutUpdated">
    \\      <arg name="revision" type="u"/>
    \\      <arg name="parent" type="i"/>
    \\    </signal>
    \\  </interface>
    \\</node>
;

const WakePipe = struct {
    read_fd: std.c.fd_t = -1,
    write_fd: std.c.fd_t = -1,

    fn open() !WakePipe {
        if (builtin.os.tag != .linux) return .{};
        var fds: [2]std.c.fd_t = .{ -1, -1 };
        const rc = std.os.linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WakePipeFailed;
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    fn signal(self: *const WakePipe) void {
        if (builtin.os.tag != .linux or self.write_fd < 0) return;
        const b = [1]u8{1};
        _ = std.c.write(self.write_fd, &b, 1);
    }

    fn drain(self: *const WakePipe) void {
        if (builtin.os.tag != .linux or self.read_fd < 0) return;
        var buf: [64]u8 = undefined;
        while (std.c.read(self.read_fd, &buf, buf.len) > 0) {}
    }

    fn close(self: *WakePipe) void {
        if (builtin.os.tag != .linux) return;
        if (self.read_fd >= 0) _ = std.c.close(self.read_fd);
        if (self.write_fd >= 0) _ = std.c.close(self.write_fd);
        self.read_fd = -1;
        self.write_fd = -1;
    }
};

pub const Tray = struct {
    handlers: Handlers = .{},
    state_mu: SpinLock = .{},
    avail: AvailabilityState = .{},
    zh: bool = false,
    menu_revision: u32 = 1,
    menu_dirty: bool = false,
    icon_dirty: bool = false,
    icon_w: i32 = 24,
    icon_h: i32 = 24,
    icon_argb: []u8 = &.{},
    wake: WakePipe = .{},
    stop_requested: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,

    pub fn create(handlers: Handlers) ?*Tray {
        if (builtin.os.tag != .linux) return null;
        const a = std.heap.c_allocator;
        const self = a.create(Tray) catch return null;
        self.* = .{
            .handlers = handlers,
            .zh = detectLocaleZh(),
        };
        self.icon_argb = buildFallbackIconArgb32BeAlloc(a) catch &.{};
        self.wake = WakePipe.open() catch {
            if (self.icon_argb.len > 0) a.free(self.icon_argb);
            a.destroy(self);
            return null;
        };
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.wake.close();
            if (self.icon_argb.len > 0) a.free(self.icon_argb);
            a.destroy(self);
            return null;
        };
        return self;
    }

    pub fn destroy(self: *Tray) void {
        self.stop_requested.store(true, .release);
        self.wake.signal();
        if (self.worker) |t| {
            t.join();
            self.worker = null;
        }
        self.wake.close();
        const a = std.heap.c_allocator;
        if (self.icon_argb.len > 0) a.free(self.icon_argb);
        self.icon_argb = &.{};
        a.destroy(self);
    }

    pub fn isAvailable(self: *Tray) bool {
        self.state_mu.lock();
        defer self.state_mu.unlock();
        return self.avail.isAvailable();
    }

    pub fn setLanguage(self: *Tray, zh: bool) void {
        var changed = false;
        {
            self.state_mu.lock();
            defer self.state_mu.unlock();
            if (self.zh != zh) {
                self.zh = zh;
                self.menu_revision +%= 1;
                if (self.menu_revision == 0) self.menu_revision = 1;
                self.menu_dirty = true;
                changed = true;
            }
        }
        if (changed) self.wake.signal();
    }

    pub fn setIconRgba(self: *Tray, rgba: []const u8, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        const a = std.heap.c_allocator;
        const target: u32 = 32;
        const next = rgbaToArgb32BeAlloc(a, rgba, width, height, target) catch return;
        {
            self.state_mu.lock();
            defer self.state_mu.unlock();
            if (self.icon_argb.len > 0) a.free(self.icon_argb);
            self.icon_argb = next;
            self.icon_w = @intCast(target);
            self.icon_h = @intCast(target);
            self.icon_dirty = true;
        }
        self.wake.signal();
    }

    fn setAvail(self: *Tray, connected: bool, host: bool, item: bool) void {
        var lost = false;
        {
            self.state_mu.lock();
            defer self.state_mu.unlock();
            const was = self.avail.isAvailable();
            self.avail = .{
                .connected = connected,
                .host_registered = host,
                .item_registered = item,
            };
            const now_avail = self.avail.isAvailable();
            if (was and !now_avail) lost = true;
        }
        if (lost) {
            if (self.handlers.on_host_lost) |cb| cb(self.handlers.ctx);
        }
    }

    fn workerMain(self: *Tray) void {
        if (builtin.os.tag != .linux) return;
        const a = std.heap.c_allocator;
        var dbus = DbusApi.open() orelse return;
        defer dbus.close();

        const addr_z = resolveSessionBusAddressAllocZ(a) orelse return;
        defer a.free(addr_z);

        var derr: DBusError = .{};
        dbus.error_init(&derr);
        defer dbus.error_free(&derr);

        const conn = dbus.connection_open_private(addr_z.ptr, &derr) orelse return;
        defer {
            self.setAvail(false, false, false);
            dbus.connection_close(conn);
            dbus.connection_unref(conn);
        }
        dbus.connection_set_exit_on_disconnect(conn, 0);
        if (dbus.bus_register(conn, &derr) == 0 or dbus.error_is_set(&derr) != 0) return;

        var bus_name_buf: [96]u8 = undefined;
        const pid: i32 = @intCast(std.os.linux.getpid());
        const bus_name_s = std.fmt.bufPrint(bus_name_buf[0 .. bus_name_buf.len - 1], "org.kde.StatusNotifierItem-{d}-1", .{pid}) catch return;
        bus_name_buf[bus_name_s.len] = 0;
        const bus_name_z: [:0]const u8 = bus_name_buf[0..bus_name_s.len :0];
        _ = dbus.bus_request_name(conn, bus_name_z.ptr, dbus_name_flag_do_not_queue, &derr);
        dbus.error_free(&derr);
        dbus.error_init(&derr);

        dbus.bus_add_match(conn, "type='signal',interface='org.kde.StatusNotifierWatcher',member='StatusNotifierHostRegistered'", &derr);
        dbus.error_free(&derr);
        dbus.error_init(&derr);
        dbus.bus_add_match(conn, "type='signal',interface='org.kde.StatusNotifierWatcher',member='StatusNotifierHostUnregistered'", &derr);
        dbus.error_free(&derr);
        dbus.error_init(&derr);
        dbus.bus_add_match(conn, "type='signal',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'", &derr);
        dbus.error_free(&derr);
        dbus.error_init(&derr);

        var host_reg_serial: u32 = 0;
        var item_reg_serial: u32 = 0;
        var host_registered = false;
        var item_registered = false;

        self.setAvail(true, false, false);
        host_reg_serial = queryHostRegistered(&dbus, conn);
        item_reg_serial = registerWithWatcher(&dbus, conn, bus_name_z);
        dbus.connection_flush(conn);

        while (!self.stop_requested.load(.acquire)) {
            self.wake.drain();

            // Emit queued menu/icon update signals when tray state changes.
            var emit_menu_rev: ?u32 = null;
            var emit_icon = false;
            {
                self.state_mu.lock();
                defer self.state_mu.unlock();
                if (self.menu_dirty) {
                    self.menu_dirty = false;
                    emit_menu_rev = self.menu_revision;
                }
                if (self.icon_dirty) {
                    self.icon_dirty = false;
                    emit_icon = true;
                }
            }
            if (emit_menu_rev) |rev| emitMenuLayoutUpdated(&dbus, conn, rev);
            if (emit_icon) emitSimpleSniSignal(&dbus, conn, "NewIcon");

            _ = dbus.connection_read_write(conn, 0);
            while (dbus.connection_pop_message(conn)) |msg| {
                defer dbus.message_unref(msg);
                const mtype = dbus.message_get_type(msg);
                if (mtype == dbus_message_type_method_return or mtype == dbus_message_type_error) {
                    const rserial = dbus.message_get_reply_serial(msg);
                    if (host_reg_serial != 0 and rserial == host_reg_serial) {
                        host_reg_serial = 0;
                        host_registered = (mtype == dbus_message_type_method_return) and readVariantBool(&dbus, msg);
                        self.setAvail(true, host_registered, item_registered);
                    } else if (item_reg_serial != 0 and rserial == item_reg_serial) {
                        item_reg_serial = 0;
                        item_registered = (mtype == dbus_message_type_method_return);
                        self.setAvail(true, host_registered, item_registered);
                    }
                    continue;
                }
                if (mtype == dbus_message_type_signal) {
                    if (dbus.message_is_signal(msg, watcher_bus.ptr, "StatusNotifierHostRegistered") != 0) {
                        host_registered = true;
                        if (!item_registered and item_reg_serial == 0) {
                            item_reg_serial = registerWithWatcher(&dbus, conn, bus_name_z);
                        }
                        self.setAvail(true, host_registered, item_registered);
                    } else if (dbus.message_is_signal(msg, watcher_bus.ptr, "StatusNotifierHostUnregistered") != 0) {
                        host_registered = false;
                        self.setAvail(true, false, item_registered);
                    } else if (dbus.message_is_signal(msg, "org.freedesktop.DBus", "NameOwnerChanged") != 0) {
                        var name: []const u8 = "";
                        var old_owner: []const u8 = "";
                        var new_owner: []const u8 = "";
                        if (readThreeStrings(&dbus, msg, &name, &old_owner, &new_owner) and std.mem.eql(u8, name, watcher_bus)) {
                            if (new_owner.len == 0) {
                                host_registered = false;
                                item_registered = false;
                                host_reg_serial = 0;
                                item_reg_serial = 0;
                                self.setAvail(true, false, false);
                            } else {
                                host_registered = false;
                                item_registered = false;
                                self.setAvail(true, false, false);
                                host_reg_serial = queryHostRegistered(&dbus, conn);
                                item_reg_serial = registerWithWatcher(&dbus, conn, bus_name_z);
                            }
                        }
                    }
                    continue;
                }
                if (mtype == dbus_message_type_method_call) {
                    self.handleMethodCall(&dbus, conn, msg);
                }
            }

            if (dbus.connection_get_is_connected(conn) == 0) {
                self.setAvail(false, false, false);
                break;
            }
            dbus.connection_flush(conn);
            if (self.stop_requested.load(.acquire)) break;

            var fds: [2]std.c.pollfd = undefined;
            var nfds: usize = 0;
            if (self.wake.read_fd >= 0) {
                fds[nfds] = .{ .fd = self.wake.read_fd, .events = std.c.POLL.IN, .revents = 0 };
                nfds += 1;
            }
            var dbus_fd: c_int = -1;
            if (dbus.connection_get_unix_fd(conn, &dbus_fd) != 0 and dbus_fd >= 0) {
                fds[nfds] = .{ .fd = dbus_fd, .events = std.c.POLL.IN, .revents = 0 };
                nfds += 1;
            }
            if (nfds == 0) break;
            _ = std.c.poll(&fds, @intCast(nfds), -1);
        }
    }

    fn handleMethodCall(self: *Tray, dbus: *const DbusApi, conn: *DBusConnection, msg: *DBusMessage) void {
        const path = if (dbus.message_get_path(msg)) |p| std.mem.span(p) else "";
        const iface = if (dbus.message_get_interface(msg)) |p| std.mem.span(p) else "";
        const member = if (dbus.message_get_member(msg)) |p| std.mem.span(p) else "";

        if (std.mem.eql(u8, iface, peer_iface)) {
            if (std.mem.eql(u8, member, "Ping")) {
                sendEmptyReply(dbus, conn, msg);
                return;
            }
            sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unsupported Peer method");
            return;
        }

        if (std.mem.eql(u8, iface, introspect_iface) and std.mem.eql(u8, member, "Introspect")) {
            const xml = if (std.mem.eql(u8, path, menu_object_path)) menu_introspect_xml else sni_introspect_xml;
            sendStringReply(dbus, conn, msg, xml);
            return;
        }

        if (std.mem.eql(u8, path, sni_object_path)) {
            if (std.mem.eql(u8, iface, props_iface)) {
                self.handleSniPropertyCall(dbus, conn, msg, member);
                return;
            }
            if (std.mem.eql(u8, iface, sni_iface) or iface.len == 0) {
                if (std.mem.eql(u8, member, "Activate") or std.mem.eql(u8, member, "SecondaryActivate")) {
                    sendEmptyReply(dbus, conn, msg);
                    if (self.handlers.on_show) |cb| cb(self.handlers.ctx);
                    return;
                }
                if (std.mem.eql(u8, member, "ContextMenu") or std.mem.eql(u8, member, "Scroll")) {
                    sendEmptyReply(dbus, conn, msg);
                    return;
                }
            }
            sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown SNI method");
            return;
        }

        if (std.mem.eql(u8, path, menu_object_path)) {
            if (std.mem.eql(u8, iface, props_iface)) {
                self.handleMenuPropertyCall(dbus, conn, msg, member);
                return;
            }
            if (std.mem.eql(u8, iface, dbusmenu_iface) or iface.len == 0) {
                self.handleMenuMethodCall(dbus, conn, msg, member);
                return;
            }
            sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown DBusMenu method");
            return;
        }

        sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownObject", "Unknown object path");
    }

    fn handleSniPropertyCall(self: *Tray, dbus: *const DbusApi, conn: *DBusConnection, msg: *DBusMessage, member: []const u8) void {
        if (std.mem.eql(u8, member, "Set")) {
            sendEmptyReply(dbus, conn, msg);
            return;
        }
        if (std.mem.eql(u8, member, "Get")) {
            var it: DBusMessageIter = .{};
            if (dbus.message_iter_init(msg, &it) == 0) {
                sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.InvalidArgs", "Missing interface");
                return;
            }
            _ = readIterString(dbus, &it);
            if (dbus.message_iter_next(&it) == 0) {
                sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.InvalidArgs", "Missing property");
                return;
            }
            const prop = readIterString(dbus, &it) orelse "";
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            if (!self.appendSniPropertyVariant(dbus, &out, prop)) {
                sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown SNI property");
                return;
            }
            _ = dbus.connection_send(conn, reply, null);
            return;
        }
        if (std.mem.eql(u8, member, "GetAll")) {
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            var dict: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&out, dbus_type_array, "{sv}", &dict) == 0) return;
            const names = [_][:0]const u8{
                "Category",
                "Id",
                "Title",
                "Status",
                "WindowId",
                "ItemIsMenu",
                "Menu",
                "IconName",
                "IconThemePath",
                "IconPixmap",
                "OverlayIconName",
                "AttentionIconName",
                "ToolTip",
            };
            for (names) |name| {
                var entry: DBusMessageIter = .{};
                if (dbus.message_iter_open_container(&dict, dbus_type_dict_entry, null, &entry) == 0) continue;
                const kptr: [*:0]const u8 = name.ptr;
                _ = dbus.message_iter_append_basic(&entry, dbus_type_string, @ptrCast(&kptr));
                _ = self.appendSniPropertyVariant(dbus, &entry, name);
                _ = dbus.message_iter_close_container(&dict, &entry);
            }
            _ = dbus.message_iter_close_container(&out, &dict);
            _ = dbus.connection_send(conn, reply, null);
            return;
        }
        sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown Properties method");
    }

    fn appendSniPropertyVariant(self: *Tray, dbus: *const DbusApi, parent: *DBusMessageIter, prop: []const u8) bool {
        if (std.mem.eql(u8, prop, "Category")) return appendVariantString(dbus, parent, "ApplicationStatus");
        if (std.mem.eql(u8, prop, "Id")) return appendVariantString(dbus, parent, "kephal");
        if (std.mem.eql(u8, prop, "Title")) return appendVariantString(dbus, parent, "Kephal");
        if (std.mem.eql(u8, prop, "Status")) return appendVariantString(dbus, parent, "Active");
        if (std.mem.eql(u8, prop, "WindowId")) return appendVariantU32(dbus, parent, 0);
        if (std.mem.eql(u8, prop, "ItemIsMenu")) return appendVariantBool(dbus, parent, false);
        if (std.mem.eql(u8, prop, "Menu")) return appendVariantObjectPath(dbus, parent, menu_object_path);
        if (std.mem.eql(u8, prop, "IconName")) return appendVariantString(dbus, parent, "");
        if (std.mem.eql(u8, prop, "IconThemePath")) return appendVariantString(dbus, parent, "");
        if (std.mem.eql(u8, prop, "OverlayIconName")) return appendVariantString(dbus, parent, "");
        if (std.mem.eql(u8, prop, "AttentionIconName")) return appendVariantString(dbus, parent, "");
        if (std.mem.eql(u8, prop, "AttentionMovieName")) return appendVariantString(dbus, parent, "");
        if (std.mem.eql(u8, prop, "IconPixmap")) {
            var variant: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(parent, dbus_type_variant, "a(iiay)", &variant) == 0) return false;
            var arr: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&variant, dbus_type_array, "(iiay)", &arr) == 0) {
                dbus.message_iter_abandon_container(parent, &variant);
                return false;
            }
            self.state_mu.lock();
            const w_val = self.icon_w;
            const h_val = self.icon_h;
            const pixels = self.icon_argb;
            if (pixels.len > 0 and w_val > 0 and h_val > 0) {
                var st: DBusMessageIter = .{};
                if (dbus.message_iter_open_container(&arr, dbus_type_struct, null, &st) != 0) {
                    _ = dbus.message_iter_append_basic(&st, dbus_type_int32, &w_val);
                    _ = dbus.message_iter_append_basic(&st, dbus_type_int32, &h_val);
                    var bytes_iter: DBusMessageIter = .{};
                    if (dbus.message_iter_open_container(&st, dbus_type_array, "y", &bytes_iter) != 0) {
                        const ptr: [*]const u8 = pixels.ptr;
                        _ = dbus.message_iter_append_fixed_array(&bytes_iter, dbus_type_byte, @ptrCast(&ptr), @intCast(pixels.len));
                        _ = dbus.message_iter_close_container(&st, &bytes_iter);
                    }
                    _ = dbus.message_iter_close_container(&arr, &st);
                }
            }
            self.state_mu.unlock();
            _ = dbus.message_iter_close_container(&variant, &arr);
            _ = dbus.message_iter_close_container(parent, &variant);
            return true;
        }
        if (std.mem.eql(u8, prop, "OverlayIconPixmap") or std.mem.eql(u8, prop, "AttentionIconPixmap")) {
            var variant: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(parent, dbus_type_variant, "a(iiay)", &variant) == 0) return false;
            var arr: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&variant, dbus_type_array, "(iiay)", &arr) == 0) {
                dbus.message_iter_abandon_container(parent, &variant);
                return false;
            }
            _ = dbus.message_iter_close_container(&variant, &arr);
            _ = dbus.message_iter_close_container(parent, &variant);
            return true;
        }
        if (std.mem.eql(u8, prop, "ToolTip")) {
            var variant: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(parent, dbus_type_variant, "(sa(iiay)ss)", &variant) == 0) return false;
            var st: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&variant, dbus_type_struct, null, &st) == 0) {
                dbus.message_iter_abandon_container(parent, &variant);
                return false;
            }
            const icon_s: [*:0]const u8 = "kephal";
            const title_s: [*:0]const u8 = "Kephal";
            const desc_s: [*:0]const u8 = "";
            _ = dbus.message_iter_append_basic(&st, dbus_type_string, @ptrCast(&icon_s));
            var empty_pix: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&st, dbus_type_array, "(iiay)", &empty_pix) != 0) {
                _ = dbus.message_iter_close_container(&st, &empty_pix);
            }
            _ = dbus.message_iter_append_basic(&st, dbus_type_string, @ptrCast(&title_s));
            _ = dbus.message_iter_append_basic(&st, dbus_type_string, @ptrCast(&desc_s));
            _ = dbus.message_iter_close_container(&variant, &st);
            _ = dbus.message_iter_close_container(parent, &variant);
            return true;
        }
        return false;
    }

    fn handleMenuPropertyCall(_: *Tray, dbus: *const DbusApi, conn: *DBusConnection, msg: *DBusMessage, member: []const u8) void {
        if (std.mem.eql(u8, member, "Get")) {
            var it: DBusMessageIter = .{};
            if (dbus.message_iter_init(msg, &it) == 0) return;
            _ = readIterString(dbus, &it);
            if (dbus.message_iter_next(&it) == 0) return;
            const prop = readIterString(dbus, &it) orelse "";
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            if (!appendMenuPropertyVariant(dbus, &out, prop)) {
                sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown DBusMenu property");
                return;
            }
            _ = dbus.connection_send(conn, reply, null);
            return;
        }
        if (std.mem.eql(u8, member, "GetAll")) {
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            var dict: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&out, dbus_type_array, "{sv}", &dict) == 0) return;
            for ([_][:0]const u8{ "Version", "TextDirection", "Status", "IconThemePath" }) |name| {
                var entry: DBusMessageIter = .{};
                if (dbus.message_iter_open_container(&dict, dbus_type_dict_entry, null, &entry) == 0) continue;
                const kptr: [*:0]const u8 = name.ptr;
                _ = dbus.message_iter_append_basic(&entry, dbus_type_string, @ptrCast(&kptr));
                _ = appendMenuPropertyVariant(dbus, &entry, name);
                _ = dbus.message_iter_close_container(&dict, &entry);
            }
            _ = dbus.message_iter_close_container(&out, &dict);
            _ = dbus.connection_send(conn, reply, null);
            return;
        }
        sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown Properties method");
    }

    fn appendMenuPropertyVariant(dbus: *const DbusApi, parent: *DBusMessageIter, prop: []const u8) bool {
        if (std.mem.eql(u8, prop, "Version")) return appendVariantU32(dbus, parent, 3);
        if (std.mem.eql(u8, prop, "TextDirection")) return appendVariantString(dbus, parent, "ltr");
        if (std.mem.eql(u8, prop, "Status")) return appendVariantString(dbus, parent, "normal");
        if (std.mem.eql(u8, prop, "IconThemePath")) {
            var variant: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(parent, dbus_type_variant, "as", &variant) == 0) return false;
            var arr: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&variant, dbus_type_array, "s", &arr) == 0) {
                dbus.message_iter_abandon_container(parent, &variant);
                return false;
            }
            _ = dbus.message_iter_close_container(&variant, &arr);
            _ = dbus.message_iter_close_container(parent, &variant);
            return true;
        }
        return false;
    }

    fn handleMenuMethodCall(self: *Tray, dbus: *const DbusApi, conn: *DBusConnection, msg: *DBusMessage, member: []const u8) void {
        self.state_mu.lock();
        const zh = self.zh;
        const rev = self.menu_revision;
        self.state_mu.unlock();

        if (std.mem.eql(u8, member, "GetLayout")) {
            var parent_id: i32 = 0;
            var it: DBusMessageIter = .{};
            if (dbus.message_iter_init(msg, &it) != 0 and dbus.message_iter_get_arg_type(&it) == dbus_type_int32) {
                dbus.message_iter_get_basic(&it, &parent_id);
            }
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            _ = dbus.message_iter_append_basic(&out, dbus_type_uint32, &rev);
            appendMenuNode(dbus, &out, parent_id, zh);
            _ = dbus.connection_send(conn, reply, null);
            return;
        }

        if (std.mem.eql(u8, member, "GetGroupProperties")) {
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            var arr: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&out, dbus_type_array, "(ia{sv})", &arr) != 0) {
                for ([_]i32{ MenuItemId.show, MenuItemId.quit }) |id_val| {
                    var st: DBusMessageIter = .{};
                    if (dbus.message_iter_open_container(&arr, dbus_type_struct, null, &st) != 0) {
                        _ = dbus.message_iter_append_basic(&st, dbus_type_int32, &id_val);
                        appendMenuItemProps(dbus, &st, id_val, zh);
                        _ = dbus.message_iter_close_container(&arr, &st);
                    }
                }
                _ = dbus.message_iter_close_container(&out, &arr);
            }
            _ = dbus.connection_send(conn, reply, null);
            return;
        }

        if (std.mem.eql(u8, member, "GetProperty")) {
            var item_id: i32 = 0;
            var prop_name: []const u8 = "";
            var it: DBusMessageIter = .{};
            if (dbus.message_iter_init(msg, &it) != 0 and dbus.message_iter_get_arg_type(&it) == dbus_type_int32) {
                dbus.message_iter_get_basic(&it, &item_id);
                if (dbus.message_iter_next(&it) != 0) prop_name = readIterString(dbus, &it) orelse "";
            }
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            if (std.mem.eql(u8, prop_name, "label")) {
                _ = appendVariantString(dbus, &out, menuLabelFor(item_id, zh));
            } else if (std.mem.eql(u8, prop_name, "enabled") or std.mem.eql(u8, prop_name, "visible")) {
                _ = appendVariantBool(dbus, &out, true);
            } else {
                _ = appendVariantString(dbus, &out, "");
            }
            _ = dbus.connection_send(conn, reply, null);
            return;
        }

        if (std.mem.eql(u8, member, "AboutToShow")) {
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            const need_update: u32 = 0;
            _ = dbus.message_iter_append_basic(&out, dbus_type_boolean, &need_update);
            _ = dbus.connection_send(conn, reply, null);
            return;
        }

        if (std.mem.eql(u8, member, "AboutToShowGroup")) {
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            var a1: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&out, dbus_type_array, "i", &a1) != 0) _ = dbus.message_iter_close_container(&out, &a1);
            var a2: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&out, dbus_type_array, "i", &a2) != 0) _ = dbus.message_iter_close_container(&out, &a2);
            _ = dbus.connection_send(conn, reply, null);
            return;
        }

        if (std.mem.eql(u8, member, "Event")) {
            var item_id: i32 = 0;
            var ev_id: []const u8 = "";
            var it: DBusMessageIter = .{};
            if (dbus.message_iter_init(msg, &it) != 0 and dbus.message_iter_get_arg_type(&it) == dbus_type_int32) {
                dbus.message_iter_get_basic(&it, &item_id);
                if (dbus.message_iter_next(&it) != 0) ev_id = readIterString(dbus, &it) orelse "";
            }
            sendEmptyReply(dbus, conn, msg);
            if (std.mem.eql(u8, ev_id, "clicked")) self.dispatchMenuAction(item_id);
            return;
        }

        if (std.mem.eql(u8, member, "EventGroup")) {
            var it: DBusMessageIter = .{};
            var action_id: i32 = 0;
            if (dbus.message_iter_init(msg, &it) != 0 and dbus.message_iter_get_arg_type(&it) == dbus_type_array) {
                var arr: DBusMessageIter = .{};
                dbus.message_iter_recurse(&it, &arr);
                while (dbus.message_iter_get_arg_type(&arr) == dbus_type_struct) {
                    var st: DBusMessageIter = .{};
                    dbus.message_iter_recurse(&arr, &st);
                    var item_id: i32 = 0;
                    if (dbus.message_iter_get_arg_type(&st) == dbus_type_int32) {
                        dbus.message_iter_get_basic(&st, &item_id);
                        if (dbus.message_iter_next(&st) != 0) {
                            const ev_id = readIterString(dbus, &st) orelse "";
                            if (std.mem.eql(u8, ev_id, "clicked")) action_id = item_id;
                        }
                    }
                    if (dbus.message_iter_next(&arr) == 0) break;
                }
            }
            const reply = dbus.message_new_method_return(msg) orelse return;
            defer dbus.message_unref(reply);
            var out: DBusMessageIter = .{};
            dbus.message_iter_init_append(reply, &out);
            var errs: DBusMessageIter = .{};
            if (dbus.message_iter_open_container(&out, dbus_type_array, "i", &errs) != 0) _ = dbus.message_iter_close_container(&out, &errs);
            _ = dbus.connection_send(conn, reply, null);
            if (action_id != 0) self.dispatchMenuAction(action_id);
            return;
        }

        sendErrorReply(dbus, conn, msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown DBusMenu method");
    }

    fn dispatchMenuAction(self: *Tray, item_id: i32) void {
        switch (item_id) {
            MenuItemId.show => if (self.handlers.on_show) |cb| cb(self.handlers.ctx),
            MenuItemId.quit => if (self.handlers.on_quit) |cb| cb(self.handlers.ctx),
            else => {},
        }
    }
};

fn appendMenuNode(dbus: *const DbusApi, parent: *DBusMessageIter, item_id: i32, zh: bool) void {
    var st: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(parent, dbus_type_struct, null, &st) == 0) return;
    _ = dbus.message_iter_append_basic(&st, dbus_type_int32, &item_id);
    appendMenuItemProps(dbus, &st, item_id, zh);
    var children: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(&st, dbus_type_array, "v", &children) != 0) {
        if (item_id == MenuItemId.root) {
            for ([_]i32{ MenuItemId.show, MenuItemId.quit }) |child_id| {
                var cv: DBusMessageIter = .{};
                if (dbus.message_iter_open_container(&children, dbus_type_variant, "(ia{sv}av)", &cv) != 0) {
                    appendMenuNode(dbus, &cv, child_id, zh);
                    _ = dbus.message_iter_close_container(&children, &cv);
                }
            }
        }
        _ = dbus.message_iter_close_container(&st, &children);
    }
    _ = dbus.message_iter_close_container(parent, &st);
}

fn appendMenuItemProps(dbus: *const DbusApi, parent: *DBusMessageIter, item_id: i32, zh: bool) void {
    var dict: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(parent, dbus_type_array, "{sv}", &dict) == 0) return;
    if (item_id == MenuItemId.root) {
        appendDictString(dbus, &dict, "children-display", "submenu");
    } else if (item_id == MenuItemId.show or item_id == MenuItemId.quit) {
        appendDictString(dbus, &dict, "label", menuLabelFor(item_id, zh));
        appendDictBool(dbus, &dict, "enabled", true);
        appendDictBool(dbus, &dict, "visible", true);
    }
    _ = dbus.message_iter_close_container(parent, &dict);
}

fn appendDictString(dbus: *const DbusApi, dict: *DBusMessageIter, key: [:0]const u8, val: [:0]const u8) void {
    var entry: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(dict, dbus_type_dict_entry, null, &entry) == 0) return;
    const kptr: [*:0]const u8 = key.ptr;
    _ = dbus.message_iter_append_basic(&entry, dbus_type_string, @ptrCast(&kptr));
    _ = appendVariantString(dbus, &entry, val);
    _ = dbus.message_iter_close_container(dict, &entry);
}

fn appendDictBool(dbus: *const DbusApi, dict: *DBusMessageIter, key: [:0]const u8, val: bool) void {
    var entry: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(dict, dbus_type_dict_entry, null, &entry) == 0) return;
    const kptr: [*:0]const u8 = key.ptr;
    _ = dbus.message_iter_append_basic(&entry, dbus_type_string, @ptrCast(&kptr));
    _ = appendVariantBool(dbus, &entry, val);
    _ = dbus.message_iter_close_container(dict, &entry);
}

fn appendVariantString(dbus: *const DbusApi, parent: *DBusMessageIter, val: [:0]const u8) bool {
    var variant: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(parent, dbus_type_variant, "s", &variant) == 0) return false;
    const ptr: [*:0]const u8 = val.ptr;
    _ = dbus.message_iter_append_basic(&variant, dbus_type_string, @ptrCast(&ptr));
    return dbus.message_iter_close_container(parent, &variant) != 0;
}

fn appendVariantObjectPath(dbus: *const DbusApi, parent: *DBusMessageIter, val: [:0]const u8) bool {
    var variant: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(parent, dbus_type_variant, "o", &variant) == 0) return false;
    const ptr: [*:0]const u8 = val.ptr;
    _ = dbus.message_iter_append_basic(&variant, dbus_type_object_path, @ptrCast(&ptr));
    return dbus.message_iter_close_container(parent, &variant) != 0;
}

fn appendVariantU32(dbus: *const DbusApi, parent: *DBusMessageIter, val: u32) bool {
    var variant: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(parent, dbus_type_variant, "u", &variant) == 0) return false;
    _ = dbus.message_iter_append_basic(&variant, dbus_type_uint32, &val);
    return dbus.message_iter_close_container(parent, &variant) != 0;
}

fn appendVariantBool(dbus: *const DbusApi, parent: *DBusMessageIter, val: bool) bool {
    var variant: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(parent, dbus_type_variant, "b", &variant) == 0) return false;
    const b: u32 = if (val) 1 else 0;
    _ = dbus.message_iter_append_basic(&variant, dbus_type_boolean, &b);
    return dbus.message_iter_close_container(parent, &variant) != 0;
}

fn sendEmptyReply(dbus: *const DbusApi, conn: *DBusConnection, call: *DBusMessage) void {
    const reply = dbus.message_new_method_return(call) orelse return;
    defer dbus.message_unref(reply);
    _ = dbus.connection_send(conn, reply, null);
}

fn sendStringReply(dbus: *const DbusApi, conn: *DBusConnection, call: *DBusMessage, val: [:0]const u8) void {
    const reply = dbus.message_new_method_return(call) orelse return;
    defer dbus.message_unref(reply);
    var out: DBusMessageIter = .{};
    dbus.message_iter_init_append(reply, &out);
    const ptr: [*:0]const u8 = val.ptr;
    _ = dbus.message_iter_append_basic(&out, dbus_type_string, @ptrCast(&ptr));
    _ = dbus.connection_send(conn, reply, null);
}

fn sendErrorReply(dbus: *const DbusApi, conn: *DBusConnection, call: *DBusMessage, name: [:0]const u8, msg_text: [:0]const u8) void {
    const err_msg = dbus.message_new_error(call, name.ptr, msg_text.ptr) orelse return;
    defer dbus.message_unref(err_msg);
    _ = dbus.connection_send(conn, err_msg, null);
}

fn queryHostRegistered(dbus: *const DbusApi, conn: *DBusConnection) u32 {
    const call = dbus.message_new_method_call(watcher_bus.ptr, watcher_path.ptr, props_iface.ptr, "Get") orelse return 0;
    defer dbus.message_unref(call);
    var it: DBusMessageIter = .{};
    dbus.message_iter_init_append(call, &it);
    const iface_ptr: [*:0]const u8 = watcher_bus.ptr;
    const prop_ptr: [*:0]const u8 = "IsStatusNotifierHostRegistered";
    _ = dbus.message_iter_append_basic(&it, dbus_type_string, @ptrCast(&iface_ptr));
    _ = dbus.message_iter_append_basic(&it, dbus_type_string, @ptrCast(&prop_ptr));
    var serial: u32 = 0;
    if (dbus.connection_send(conn, call, &serial) == 0) return 0;
    return serial;
}

fn registerWithWatcher(dbus: *const DbusApi, conn: *DBusConnection, bus_name_z: [:0]const u8) u32 {
    const call = dbus.message_new_method_call(watcher_bus.ptr, watcher_path.ptr, watcher_bus.ptr, "RegisterStatusNotifierItem") orelse return 0;
    defer dbus.message_unref(call);
    var it: DBusMessageIter = .{};
    dbus.message_iter_init_append(call, &it);
    const svc_ptr: [*:0]const u8 = bus_name_z.ptr;
    _ = dbus.message_iter_append_basic(&it, dbus_type_string, @ptrCast(&svc_ptr));
    var serial: u32 = 0;
    if (dbus.connection_send(conn, call, &serial) == 0) return 0;
    return serial;
}

fn emitSimpleSniSignal(dbus: *const DbusApi, conn: *DBusConnection, name: [:0]const u8) void {
    const sig = dbus.message_new_signal(sni_object_path.ptr, sni_iface.ptr, name.ptr) orelse return;
    defer dbus.message_unref(sig);
    _ = dbus.connection_send(conn, sig, null);
}

fn emitMenuLayoutUpdated(dbus: *const DbusApi, conn: *DBusConnection, revision: u32) void {
    const sig = dbus.message_new_signal(menu_object_path.ptr, dbusmenu_iface.ptr, "LayoutUpdated") orelse return;
    defer dbus.message_unref(sig);
    var it: DBusMessageIter = .{};
    dbus.message_iter_init_append(sig, &it);
    const parent: i32 = 0;
    _ = dbus.message_iter_append_basic(&it, dbus_type_uint32, &revision);
    _ = dbus.message_iter_append_basic(&it, dbus_type_int32, &parent);
    _ = dbus.connection_send(conn, sig, null);
}

fn readIterString(dbus: *const DbusApi, it: *DBusMessageIter) ?[]const u8 {
    if (dbus.message_iter_get_arg_type(it) != dbus_type_string) return null;
    var ptr: ?[*:0]const u8 = null;
    dbus.message_iter_get_basic(it, @ptrCast(&ptr));
    return if (ptr) |z| std.mem.span(z) else null;
}

fn readVariantBool(dbus: *const DbusApi, msg: *DBusMessage) bool {
    var it: DBusMessageIter = .{};
    if (dbus.message_iter_init(msg, &it) == 0) return false;
    if (dbus.message_iter_get_arg_type(&it) == dbus_type_variant) {
        var sub: DBusMessageIter = .{};
        dbus.message_iter_recurse(&it, &sub);
        if (dbus.message_iter_get_arg_type(&sub) == dbus_type_boolean) {
            var val: u32 = 0;
            dbus.message_iter_get_basic(&sub, &val);
            return val != 0;
        }
        return false;
    }
    if (dbus.message_iter_get_arg_type(&it) == dbus_type_boolean) {
        var val: u32 = 0;
        dbus.message_iter_get_basic(&it, &val);
        return val != 0;
    }
    return false;
}

fn readThreeStrings(dbus: *const DbusApi, msg: *DBusMessage, s1: *[]const u8, s2: *[]const u8, s3: *[]const u8) bool {
    var it: DBusMessageIter = .{};
    if (dbus.message_iter_init(msg, &it) == 0) return false;
    s1.* = readIterString(dbus, &it) orelse return false;
    if (dbus.message_iter_next(&it) == 0) return false;
    s2.* = readIterString(dbus, &it) orelse return false;
    if (dbus.message_iter_next(&it) == 0) return false;
    s3.* = readIterString(dbus, &it) orelse return false;
    return true;
}

fn resolveSessionBusAddressAllocZ(a: std.mem.Allocator) ?[:0]u8 {
    if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS")) |val| {
        const s = std.mem.span(val);
        if (s.len > 0) return a.dupeSentinel(u8, s, 0) catch null;
    }
    if (std.c.getenv("XDG_RUNTIME_DIR")) |val| {
        const dir = std.mem.span(val);
        if (dir.len > 0) {
            return std.fmt.allocPrintSentinel(a, "unix:path={s}/bus", .{dir}, 0) catch null;
        }
    }
    return null;
}

fn detectLocaleZh() bool {
    for ([_][:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| {
        if (std.c.getenv(key)) |val| {
            const s = std.mem.span(val);
            if (s.len > 0) return std.ascii.startsWithIgnoreCase(s, "zh");
        }
    }
    return false;
}

test "rgbaToArgb32BeAlloc converts RGBA8 to network byte-order ARGB32 and downscales cleanly" {
    const a = std.testing.allocator;
    // 2x2 uniform RGBA pixel (R=0x11, G=0x22, B=0x33, A=0xEE)
    const src = [_]u8{
        0x11, 0x22, 0x33, 0xEE, 0x11, 0x22, 0x33, 0xEE,
        0x11, 0x22, 0x33, 0xEE, 0x11, 0x22, 0x33, 0xEE,
    };
    const out = try rgbaToArgb32BeAlloc(a, &src, 2, 2, 1);
    defer a.free(out);
    try std.testing.expectEqualSlices(u8, &.{ 0xEE, 0x11, 0x22, 0x33 }, out);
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
