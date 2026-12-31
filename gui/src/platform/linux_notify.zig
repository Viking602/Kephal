//! Linux desktop notifications with click activation (`org.freedesktop.Notifications`).
//! Primary path: one persistent private `libdbus-1.so.3` session-bus connection so
//! Kephal keeps a stable unique bus name and receives both broadcast and unicast
//! `ActivationToken` (Wayland `xdg_activation_v1` focus token), `ActionInvoked`,
//! and `NotificationClosed` signals from mako, swaync, dunst, GNOME, KDE, fnott, etc.
//! Fallback path: `notify-send -A default=<label>` (libnotify >= 0.8), then legacy
//! `notify-send`, then `gdbus call` with the `default` open action.
const std = @import("std");
const ui = @import("mod.zig");
const linux = @import("linux.zig");

pub const open_action_key = "default";
const max_tracked_notifications: usize = 128;
const closed_grace_ms: u64 = 5_000;
const dbus_reply_timeout_ms: u64 = 3_000;
const notify_send_max_wait_ms: u64 = 15 * 60 * 1000;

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
const dbus_type_array: c_int = 'a';
const dbus_type_variant: c_int = 'v';
const dbus_type_dict_entry: c_int = 'e';

const dbus_message_type_method_return: c_int = 2;
const dbus_message_type_error: c_int = 3;
const dbus_message_type_signal: c_int = 4;
const dbus_dispatch_data_remains: c_int = 0;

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
    connection_get_dispatch_status: *const fn (*DBusConnection) callconv(.c) c_int,
    connection_send: *const fn (*DBusConnection, *DBusMessage, ?*u32) callconv(.c) u32,
    bus_register: *const fn (*DBusConnection, *DBusError) callconv(.c) u32,
    bus_add_match: *const fn (*DBusConnection, [*:0]const u8, ?*DBusError) callconv(.c) void,
    message_new_method_call: *const fn (?[*:0]const u8, [*:0]const u8, ?[*:0]const u8, [*:0]const u8) callconv(.c) ?*DBusMessage,
    message_unref: *const fn (*DBusMessage) callconv(.c) void,
    message_get_type: *const fn (*DBusMessage) callconv(.c) c_int,
    message_get_reply_serial: *const fn (*DBusMessage) callconv(.c) u32,
    message_get_error_name: *const fn (*DBusMessage) callconv(.c) ?[*:0]const u8,
    message_is_signal: *const fn (*DBusMessage, [*:0]const u8, [*:0]const u8) callconv(.c) u32,
    message_iter_init: *const fn (*DBusMessage, *DBusMessageIter) callconv(.c) u32,
    message_iter_get_arg_type: *const fn (*DBusMessageIter) callconv(.c) c_int,
    message_iter_get_basic: *const fn (*DBusMessageIter, *anyopaque) callconv(.c) void,
    message_iter_next: *const fn (*DBusMessageIter) callconv(.c) u32,
    message_iter_init_append: *const fn (*DBusMessage, *DBusMessageIter) callconv(.c) void,
    message_iter_append_basic: *const fn (*DBusMessageIter, c_int, *const anyopaque) callconv(.c) u32,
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
            .connection_get_dispatch_status = lib.lookup(*const fn (*DBusConnection) callconv(.c) c_int, "dbus_connection_get_dispatch_status") orelse return null,
            .connection_send = lib.lookup(*const fn (*DBusConnection, *DBusMessage, ?*u32) callconv(.c) u32, "dbus_connection_send") orelse return null,
            .bus_register = lib.lookup(*const fn (*DBusConnection, *DBusError) callconv(.c) u32, "dbus_bus_register") orelse return null,
            .bus_add_match = lib.lookup(*const fn (*DBusConnection, [*:0]const u8, ?*DBusError) callconv(.c) void, "dbus_bus_add_match") orelse return null,
            .message_new_method_call = lib.lookup(*const fn (?[*:0]const u8, [*:0]const u8, ?[*:0]const u8, [*:0]const u8) callconv(.c) ?*DBusMessage, "dbus_message_new_method_call") orelse return null,
            .message_unref = lib.lookup(*const fn (*DBusMessage) callconv(.c) void, "dbus_message_unref") orelse return null,
            .message_get_type = lib.lookup(*const fn (*DBusMessage) callconv(.c) c_int, "dbus_message_get_type") orelse return null,
            .message_get_reply_serial = lib.lookup(*const fn (*DBusMessage) callconv(.c) u32, "dbus_message_get_reply_serial") orelse return null,
            .message_get_error_name = lib.lookup(*const fn (*DBusMessage) callconv(.c) ?[*:0]const u8, "dbus_message_get_error_name") orelse return null,
            .message_is_signal = lib.lookup(*const fn (*DBusMessage, [*:0]const u8, [*:0]const u8) callconv(.c) u32, "dbus_message_is_signal") orelse return null,
            .message_iter_init = lib.lookup(*const fn (*DBusMessage, *DBusMessageIter) callconv(.c) u32, "dbus_message_iter_init") orelse return null,
            .message_iter_get_arg_type = lib.lookup(*const fn (*DBusMessageIter) callconv(.c) c_int, "dbus_message_iter_get_arg_type") orelse return null,
            .message_iter_get_basic = lib.lookup(*const fn (*DBusMessageIter, *anyopaque) callconv(.c) void, "dbus_message_iter_get_basic") orelse return null,
            .message_iter_next = lib.lookup(*const fn (*DBusMessageIter) callconv(.c) u32, "dbus_message_iter_next") orelse return null,
            .message_iter_init_append = lib.lookup(*const fn (*DBusMessage, *DBusMessageIter) callconv(.c) void, "dbus_message_iter_init_append") orelse return null,
            .message_iter_append_basic = lib.lookup(*const fn (*DBusMessageIter, c_int, *const anyopaque) callconv(.c) u32, "dbus_message_iter_append_basic") orelse return null,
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

pub fn resolveActionLabel(spec_label: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, spec_label, " \t\r\n");
    if (trimmed.len > 0) return trimmed;
    for ([_][:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| {
        if (std.c.getenv(key)) |val| {
            const locale = std.mem.span(val);
            if (locale.len > 0) {
                return if (std.ascii.startsWithIgnoreCase(locale, "zh")) "打开" else "Open";
            }
        }
    }
    return "Open";
}

pub fn isOpenAction(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.mem.eql(u8, trimmed, open_action_key) or std.mem.eql(u8, trimmed, "open");
}

/// Sanitize a string for libdbus (must be valid UTF-8 with no embedded NUL bytes;
/// libdbus aborts the process on invalid UTF-8 strings).
pub fn sanitizeDbusStringZ(a: std.mem.Allocator, raw: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, raw, 0) == null and std.unicode.utf8ValidateSlice(raw)) {
        return try a.dupeSentinel(u8, raw, 0);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == 0) {
            try out.append(a, ' ');
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
        if (seq_len > 0 and i + seq_len <= raw.len) {
            if (std.unicode.utf8Decode(raw[i .. i + seq_len])) |_| {
                try out.appendSlice(a, raw[i .. i + seq_len]);
                i += seq_len;
                continue;
            } else |_| {}
        }
        try out.appendSlice(a, "\xef\xbf\xbd");
        i += 1;
    }
    return try out.toOwnedSliceSentinel(a, 0);
}

/// Format a GVariant string-array literal `['default', '<label>']` for `gdbus call`.
pub fn formatGdbusActionsAlloc(a: std.mem.Allocator, label: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "['" ++ open_action_key ++ "', '");
    for (label) |ch| {
        switch (ch) {
            '\\', '\'' => {
                try out.append(a, '\\');
                try out.append(a, ch);
            },
            '\r', '\n', 0 => try out.append(a, ' '),
            else => try out.append(a, ch),
        }
    }
    try out.appendSlice(a, "']");
    return try out.toOwnedSlice(a);
}

fn formatGdbusHintsAlloc(a: std.mem.Allocator, urgency: ui.NotifyUrgency, silent: bool) ![]u8 {
    const urg: u8 = if (urgency == .critical) 2 else 1;
    if (silent) {
        return std.fmt.allocPrint(a, "{{'urgency': <byte {d}>, 'desktop-entry': <'kephal'>, 'suppress-sound': <true>}}", .{urg});
    }
    return std.fmt.allocPrint(a, "{{'urgency': <byte {d}>, 'desktop-entry': <'kephal'>}}", .{urg});
}

fn notifyEnvironment(a: std.mem.Allocator, dbus_override: ?[]const u8) !std.process.Environ.Map {
    var env = try linux.desktopHelperEnvironment(a);
    errdefer env.deinit();
    if (dbus_override) |addr| {
        if (addr.len > 0) try env.put("DBUS_SESSION_BUS_ADDRESS", addr);
    }
    return env;
}

const NotifyJob = struct {
    notif_id: []u8,
    title: [:0]u8,
    body: [:0]u8,
    action_label: [:0]u8,
    urgency: ui.NotifyUrgency,
    silent: bool,
    tag: u64,

    fn create(a: std.mem.Allocator, spec: ui.NotifySpec, tag: u64) !*NotifyJob {
        const job = try a.create(NotifyJob);
        errdefer a.destroy(job);
        const title_src = if (spec.title.len > 0) spec.title else "Kephal";
        const raw_body = if (spec.subtitle.len > 0 and spec.body.len > 0)
            try std.fmt.allocPrint(a, "{s} — {s}", .{ spec.subtitle, spec.body })
        else if (spec.subtitle.len > 0)
            try a.dupe(u8, spec.subtitle)
        else
            try a.dupe(u8, spec.body);
        defer a.free(raw_body);

        const notif_id = try a.dupe(u8, spec.id);
        errdefer a.free(notif_id);
        const title = try sanitizeDbusStringZ(a, title_src);
        errdefer a.free(title);
        const body = try sanitizeDbusStringZ(a, raw_body);
        errdefer a.free(body);
        const action_label = try sanitizeDbusStringZ(a, resolveActionLabel(spec.action_label));
        errdefer a.free(action_label);
        for (action_label) |*ch| {
            if (ch.* == '\r' or ch.* == '\n') ch.* = ' ';
        }

        job.* = .{
            .notif_id = notif_id,
            .title = title,
            .body = body,
            .action_label = action_label,
            .urgency = spec.urgency,
            .silent = spec.silent,
            .tag = tag,
        };
        return job;
    }

    fn destroy(self: *NotifyJob, a: std.mem.Allocator) void {
        a.free(self.notif_id);
        a.free(self.title);
        a.free(self.body);
        a.free(self.action_label);
        a.destroy(self);
    }
};

const PendingCall = struct {
    serial: u32,
    sent_ms: u64,
    job: *NotifyJob,
};

const TrackedNotification = struct {
    dbus_id: u32,
    notif_id: []u8,
    activation_token: ?[]u8 = null,
    closed_at_ms: ?u64 = null,

    fn deinit(self: *TrackedNotification, a: std.mem.Allocator) void {
        a.free(self.notif_id);
        if (self.activation_token) |tok| a.free(tok);
    }
};

pub const Service = struct {
    cb_mu: linux.LinuxSpinLock = .{},
    window: ?*linux.Window = null,
    ctx: ?*anyopaque = null,
    on_outcome: ?ui.NotifyOutcomeFn = null,
    on_click: ?ui.NotifyClickFn = null,

    queue_mu: linux.LinuxSpinLock = .{},
    queue: std.ArrayList(*NotifyJob) = .empty,
    worker: ?std.Thread = null,
    worker_wake: linux.WakeChannel = .{},
    stop_wake: linux.WakeChannel = .{},
    stop_requested: std.atomic.Value(bool) = .init(false),
    active_fallbacks: std.atomic.Value(usize) = .init(0),

    // Test / configuration hooks (defaults target the standard Linux desktop session).
    dbus_address_override: ?[]const u8 = null,
    force_skip_dbus: bool = false,
    notify_send_exe: []const u8 = "notify-send",
    gdbus_exe: []const u8 = "gdbus",
    notify_send_grace_ms: u32 = 250,

    pub fn setHandlers(
        self: *Service,
        window: ?*linux.Window,
        ctx: ?*anyopaque,
        on_outcome: ?ui.NotifyOutcomeFn,
        on_click: ?ui.NotifyClickFn,
    ) void {
        const clearing = window == null and ctx == null and on_outcome == null and on_click == null;
        {
            self.cb_mu.lock();
            defer self.cb_mu.unlock();
            self.window = window;
            self.ctx = ctx;
            self.on_outcome = on_outcome;
            self.on_click = on_click;
        }
        if (clearing) self.shutdown();
    }

    pub fn shutdown(self: *Service) void {
        self.stop_requested.store(true, .release);
        var worker_to_join: ?std.Thread = null;
        {
            self.queue_mu.lock();
            defer self.queue_mu.unlock();
            worker_to_join = self.worker;
            self.worker = null;
            self.worker_wake.signal();
            self.stop_wake.signal();
        }
        if (worker_to_join) |th| th.join();
        while (self.active_fallbacks.load(.acquire) > 0) {
            linux.sleepMs(5);
        }
        self.queue_mu.lock();
        defer self.queue_mu.unlock();
        const a = std.heap.c_allocator;
        for (self.queue.items) |job| job.destroy(a);
        self.queue.deinit(a);
        self.queue = .empty;
        self.worker_wake.close();
        self.stop_wake.close();
        self.stop_requested.store(false, .release);
    }

    fn reportOutcome(self: *Service, tag: u64, outcome: ui.NotifyOutcome) void {
        self.cb_mu.lock();
        defer self.cb_mu.unlock();
        if (self.on_outcome) |cb| cb(self.ctx, tag, outcome);
        if (self.window) |win| win.postWake();
    }

    fn reportClick(self: *Service, notif_id: []const u8, activation_token: ?[]const u8) void {
        self.cb_mu.lock();
        defer self.cb_mu.unlock();
        const has_click_route = self.on_click != null and notif_id.len > 0;
        if (self.window) |win| {
            win.queueNotificationActivation(activation_token, !has_click_route);
        }
        if (self.on_click) |cb| {
            if (notif_id.len > 0) cb(self.ctx, notif_id);
        }
        if (self.window) |win| win.postWake();
    }

    fn sessionBusAddress(self: *const Service) ?[]const u8 {
        if (self.dbus_address_override) |addr| {
            return if (addr.len > 0) addr else null;
        }
        const env = std.c.getenv("DBUS_SESSION_BUS_ADDRESS") orelse return null;
        const slice = std.mem.span(env);
        return if (slice.len > 0) slice else null;
    }

    pub fn notifyAsync(self: *Service, spec: ui.NotifySpec, tag: u64) void {
        if (!self.force_skip_dbus and self.sessionBusAddress() == null) {
            self.reportOutcome(tag, .unavailable);
            return;
        }
        const a = std.heap.c_allocator;
        const job = NotifyJob.create(a, spec, tag) catch {
            self.reportOutcome(tag, .unavailable);
            return;
        };

        self.queue_mu.lock();
        if (self.stop_wake.read_fd < 0) {
            self.stop_wake = linux.WakeChannel.open() catch .{};
        }
        if (self.worker == null) {
            if (self.worker_wake.read_fd < 0) {
                self.worker_wake = linux.WakeChannel.open() catch {
                    self.queue_mu.unlock();
                    job.destroy(a);
                    self.reportOutcome(tag, .unavailable);
                    return;
                };
            }
            self.stop_requested.store(false, .release);
            self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch {
                self.queue_mu.unlock();
                job.destroy(a);
                self.reportOutcome(tag, .unavailable);
                return;
            };
        }
        self.queue.append(a, job) catch {
            self.queue_mu.unlock();
            job.destroy(a);
            self.reportOutcome(tag, .unavailable);
            return;
        };
        self.worker_wake.signal();
        self.queue_mu.unlock();
    }

    fn workerMain(self: *Service) void {
        const a = std.heap.c_allocator;
        var dbus_opt = if (self.force_skip_dbus) null else DbusApi.open();
        defer if (dbus_opt) |*d| d.close();

        var conn: ?*DBusConnection = null;
        defer if (conn) |c| {
            if (dbus_opt) |*d| {
                d.connection_close(c);
                d.connection_unref(c);
            }
        };

        var pending: std.ArrayList(PendingCall) = .empty;
        defer {
            for (pending.items) |p| p.job.destroy(a);
            pending.deinit(a);
        }

        var tracked: std.ArrayList(TrackedNotification) = .empty;
        defer {
            for (tracked.items) |*tr| tr.deinit(a);
            tracked.deinit(a);
        }

        while (!self.stop_requested.load(.acquire)) {
            // 1. Drain newly queued notification jobs.
            var batch: std.ArrayList(*NotifyJob) = .empty;
            defer batch.deinit(a);
            {
                self.queue_mu.lock();
                defer self.queue_mu.unlock();
                _ = self.worker_wake.drain();
                std.mem.swap(std.ArrayList(*NotifyJob), &batch, &self.queue);
            }

            for (batch.items) |job| {
                if (self.stop_requested.load(.acquire)) {
                    job.destroy(a);
                    continue;
                }
                if (dbus_opt) |*dbus| {
                    if (conn == null or dbus.connection_get_is_connected(conn.?) == 0) {
                        if (conn) |old| {
                            dbus.connection_close(old);
                            dbus.connection_unref(old);
                            conn = null;
                        }
                        conn = self.connectDbus(a, dbus);
                    }
                    if (conn) |c| {
                        if (sendDbusNotify(dbus, c, job)) |serial| {
                            pending.append(a, .{
                                .serial = serial,
                                .sent_ms = linux.tickMs(),
                                .job = job,
                            }) catch {
                                self.launchFallback(job);
                            };
                            continue;
                        }
                    }
                }
                self.launchFallback(job);
            }

            // 2. Process all incoming D-Bus replies and signals.
            if (dbus_opt) |*dbus| {
                if (conn) |c| {
                    _ = dbus.connection_read_write(c, 0);
                    while (dbus.connection_pop_message(c)) |msg| {
                        defer dbus.message_unref(msg);
                        self.handleDbusMessage(a, dbus, msg, &pending, &tracked);
                    }
                    if (dbus.connection_get_is_connected(c) == 0) {
                        dbus.connection_close(c);
                        dbus.connection_unref(c);
                        conn = null;
                        for (pending.items) |p| self.launchFallback(p.job);
                        pending.clearRetainingCapacity();
                    }
                }
            }

            // 3. Expire timed-out Notify method calls and reap closed entries past the grace period.
            const now_ms = linux.tickMs();
            var i: usize = 0;
            while (i < pending.items.len) {
                if (now_ms -| pending.items[i].sent_ms >= dbus_reply_timeout_ms) {
                    const expired = pending.orderedRemove(i);
                    self.launchFallback(expired.job);
                } else {
                    i += 1;
                }
            }
            var ti: usize = 0;
            while (ti < tracked.items.len) {
                if (tracked.items[ti].closed_at_ms) |closed_ms| {
                    if (now_ms -| closed_ms >= closed_grace_ms) {
                        var stale = tracked.orderedRemove(ti);
                        stale.deinit(a);
                        continue;
                    }
                }
                ti += 1;
            }

            if (self.stop_requested.load(.acquire)) break;

            // 4. If libdbus still has buffered messages, drain them before polling.
            if (dbus_opt) |*dbus| {
                if (conn) |c| {
                    if (dbus.connection_get_dispatch_status(c) == dbus_dispatch_data_remains) continue;
                    dbus.connection_flush(c);
                }
            }

            // 5. Sleep at 0% CPU until a new notification, D-Bus signal, or shutdown arrives.
            var fds: [2]std.c.pollfd = undefined;
            var count: usize = 0;
            if (self.worker_wake.read_fd >= 0) {
                fds[count] = .{ .fd = self.worker_wake.read_fd, .events = std.c.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (dbus_opt) |*dbus| {
                if (conn) |c| {
                    var dbus_fd: c_int = -1;
                    if (dbus.connection_get_unix_fd(c, &dbus_fd) != 0 and dbus_fd >= 0) {
                        fds[count] = .{ .fd = dbus_fd, .events = std.c.POLL.IN, .revents = 0 };
                        count += 1;
                    }
                }
            }
            if (count == 0) {
                linux.sleepMs(50);
                continue;
            }
            var timeout_ms: c_int = -1;
            if (pending.items.len > 0) {
                var earliest_rem: u64 = dbus_reply_timeout_ms;
                for (pending.items) |p| {
                    const elapsed = now_ms -| p.sent_ms;
                    const rem = dbus_reply_timeout_ms -| elapsed;
                    if (rem < earliest_rem) earliest_rem = rem;
                }
                timeout_ms = @intCast(@max(@as(u64, 10), earliest_rem));
            }
            _ = std.c.poll(&fds, @intCast(count), timeout_ms);
        }
    }

    fn connectDbus(self: *const Service, a: std.mem.Allocator, dbus: *const DbusApi) ?*DBusConnection {
        const addr = self.sessionBusAddress() orelse return null;
        const addr_z = a.dupeSentinel(u8, addr, 0) catch return null;
        defer a.free(addr_z);

        var err: DBusError = .{};
        dbus.error_init(&err);
        defer dbus.error_free(&err);

        const conn = dbus.connection_open_private(addr_z.ptr, &err) orelse return null;
        dbus.connection_set_exit_on_disconnect(conn, 0);
        if (dbus.bus_register(conn, &err) == 0 or dbus.error_is_set(&err) != 0) {
            dbus.connection_close(conn);
            dbus.connection_unref(conn);
            return null;
        }
        dbus.bus_add_match(conn, "type='signal',interface='org.freedesktop.Notifications'", &err);
        dbus.error_free(&err);
        dbus.error_init(&err);
        dbus.connection_flush(conn);
        return conn;
    }

    fn handleDbusMessage(
        self: *Service,
        a: std.mem.Allocator,
        dbus: *const DbusApi,
        msg: *DBusMessage,
        pending: *std.ArrayList(PendingCall),
        tracked: *std.ArrayList(TrackedNotification),
    ) void {
        const msg_type = dbus.message_get_type(msg);
        if (msg_type == dbus_message_type_method_return or msg_type == dbus_message_type_error) {
            const reply_serial = dbus.message_get_reply_serial(msg);
            const idx: usize = for (pending.items, 0..) |p, i| {
                if (p.serial == reply_serial) break i;
            } else return;
            const call = pending.orderedRemove(idx);

            if (msg_type == dbus_message_type_error) {
                const err_name = if (dbus.message_get_error_name(msg)) |z| std.mem.span(z) else "";
                if (std.mem.indexOf(u8, err_name, "AccessDenied") != null or std.mem.indexOf(u8, err_name, "NotAllowed") != null) {
                    const tag = call.job.tag;
                    call.job.destroy(a);
                    self.reportOutcome(tag, .denied);
                } else {
                    self.launchFallback(call.job);
                }
                return;
            }

            var dbus_id: u32 = 0;
            var iter: DBusMessageIter = .{};
            if (dbus.message_iter_init(msg, &iter) != 0 and dbus.message_iter_get_arg_type(&iter) == dbus_type_uint32) {
                dbus.message_iter_get_basic(&iter, &dbus_id);
            }
            const tag = call.job.tag;
            if (dbus_id != 0) {
                rememberTracked(a, tracked, dbus_id, call.job.notif_id);
            }
            call.job.destroy(a);
            self.reportOutcome(tag, .ok);
            return;
        }

        if (msg_type != dbus_message_type_signal) return;

        if (dbus.message_is_signal(msg, "org.freedesktop.Notifications", "ActivationToken") != 0) {
            var dbus_id: u32 = 0;
            var token: []const u8 = "";
            if (!readSignalU32String(dbus, msg, &dbus_id, &token)) return;
            if (token.len == 0) return;
            for (tracked.items) |*tr| {
                if (tr.dbus_id != dbus_id) continue;
                if (tr.activation_token) |old| a.free(old);
                tr.activation_token = a.dupe(u8, token) catch null;
                return;
            }
            return;
        }

        if (dbus.message_is_signal(msg, "org.freedesktop.Notifications", "ActionInvoked") != 0) {
            var dbus_id: u32 = 0;
            var action_key: []const u8 = "";
            if (!readSignalU32String(dbus, msg, &dbus_id, &action_key)) return;
            if (!isOpenAction(action_key)) return;
            for (tracked.items) |*tr| {
                if (tr.dbus_id != dbus_id) continue;
                const tok = tr.activation_token;
                tr.activation_token = null;
                defer if (tok) |owned| a.free(owned);
                self.reportClick(tr.notif_id, tok);
                return;
            }
            return;
        }

        if (dbus.message_is_signal(msg, "org.freedesktop.Notifications", "NotificationClosed") != 0) {
            var iter: DBusMessageIter = .{};
            if (dbus.message_iter_init(msg, &iter) == 0) return;
            if (dbus.message_iter_get_arg_type(&iter) != dbus_type_uint32) return;
            var dbus_id: u32 = 0;
            dbus.message_iter_get_basic(&iter, &dbus_id);
            for (tracked.items) |*tr| {
                if (tr.dbus_id != dbus_id) continue;
                // Keep briefly in case the daemon emits NotificationClosed just before ActionInvoked.
                tr.closed_at_ms = linux.tickMs();
                return;
            }
        }
    }

    fn launchFallback(self: *Service, job: *NotifyJob) void {
        const a = std.heap.c_allocator;
        if (self.stop_requested.load(.acquire)) {
            job.destroy(a);
            return;
        }
        _ = self.active_fallbacks.fetchAdd(1, .acq_rel);
        const FallbackCtx = struct {
            service: *Service,
            job: *NotifyJob,
        };
        const ctx = a.create(FallbackCtx) catch {
            _ = self.active_fallbacks.fetchSub(1, .acq_rel);
            const tag = job.tag;
            job.destroy(a);
            self.reportOutcome(tag, .unavailable);
            return;
        };
        ctx.* = .{ .service = self, .job = job };
        const thread = std.Thread.spawn(.{}, runFallbackThread, .{ctx}) catch {
            a.destroy(ctx);
            _ = self.active_fallbacks.fetchSub(1, .acq_rel);
            const tag = job.tag;
            job.destroy(a);
            self.reportOutcome(tag, .unavailable);
            return;
        };
        thread.detach();
    }

    fn runFallbackThread(ctx: anytype) void {
        const a = std.heap.c_allocator;
        const self: *Service = ctx.service;
        const job: *NotifyJob = ctx.job;
        a.destroy(ctx);
        defer {
            job.destroy(a);
            _ = self.active_fallbacks.fetchSub(1, .acq_rel);
        }
        self.runSubprocessFallbacks(a, job);
    }

    fn runSubprocessFallbacks(self: *Service, a: std.mem.Allocator, job: *const NotifyJob) void {
        var env = notifyEnvironment(a, self.dbus_address_override) catch {
            self.reportOutcome(job.tag, .unavailable);
            return;
        };
        defer env.deinit();

        // 1. Modern notify-send (libnotify >= 0.8) with click action `-A default=<label>`.
        if (self.tryNotifySendWithAction(a, &env, job)) return;

        // 2. Legacy notify-send (without `-A` / boolean hints).
        const urg_str = if (job.urgency == .critical) "critical" else "normal";
        if (runCommandSuccess(a, &.{
            self.notify_send_exe,
            "-a",
            "Kephal",
            "-i",
            "kephal",
            "-u",
            urg_str,
            "-h",
            "string:desktop-entry:kephal",
            "--",
            job.title,
            job.body,
        }, &env)) {
            self.reportOutcome(job.tag, .ok);
            return;
        }

        // 3. Last-resort `gdbus call` with the `default` open action.
        const actions_gv = formatGdbusActionsAlloc(a, job.action_label) catch {
            self.reportOutcome(job.tag, .unavailable);
            return;
        };
        defer a.free(actions_gv);
        const hints_gv = formatGdbusHintsAlloc(a, job.urgency, job.silent) catch {
            self.reportOutcome(job.tag, .unavailable);
            return;
        };
        defer a.free(hints_gv);
        if (runCommandSuccess(a, &.{
            self.gdbus_exe,
            "call",
            "--session",
            "--dest",
            "org.freedesktop.Notifications",
            "--object-path",
            "/org/freedesktop/Notifications",
            "--method",
            "org.freedesktop.Notifications.Notify",
            "--",
            "Kephal",
            "0",
            "kephal",
            job.title,
            job.body,
            actions_gv,
            hints_gv,
            "-1",
        }, &env)) {
            self.reportOutcome(job.tag, .ok);
            return;
        }

        self.reportOutcome(job.tag, .unavailable);
    }

    fn tryNotifySendWithAction(
        self: *Service,
        a: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        job: *const NotifyJob,
    ) bool {
        const urg_str = if (job.urgency == .critical) "critical" else "normal";
        const action_arg = std.fmt.allocPrint(a, "{s}={s}", .{ open_action_key, job.action_label }) catch return false;
        defer a.free(action_arg);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        argv.appendSlice(a, &.{
            self.notify_send_exe,
            "-a",
            "Kephal",
            "-i",
            "kephal",
            "-u",
            urg_str,
            "-h",
            "string:desktop-entry:kephal",
        }) catch return false;
        if (job.silent) {
            argv.appendSlice(a, &.{ "-h", "boolean:suppress-sound:true" }) catch return false;
        }
        argv.appendSlice(a, &.{ "-A", action_arg, "--", job.title, job.body }) catch return false;

        var threaded = std.Io.Threaded.init(a, .{ .environ = linux.processEnviron() });
        defer threaded.deinit();
        const io = threaded.io();

        var child = std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch return false;

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(a);
        var out_open = child.stdout != null;
        var err_open = child.stderr != null;
        var reported_ok = false;
        const start_ms = linux.tickMs();
        const grace_ms: u64 = self.notify_send_grace_ms;

        while ((out_open or err_open) and !self.stop_requested.load(.acquire)) {
            const elapsed = linux.tickMs() -| start_ms;
            if (!reported_ok and elapsed >= grace_ms) {
                reported_ok = true;
                self.reportOutcome(job.tag, .ok);
            }
            if (elapsed >= notify_send_max_wait_ms) {
                child.kill(io);
                return reported_ok;
            }

            var pfds: [3]std.c.pollfd = undefined;
            var count: usize = 0;
            var out_idx: ?usize = null;
            var err_idx: ?usize = null;
            var stop_idx: ?usize = null;

            if (out_open) {
                out_idx = count;
                pfds[count] = .{ .fd = child.stdout.?.handle, .events = std.c.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (err_open) {
                err_idx = count;
                pfds[count] = .{ .fd = child.stderr.?.handle, .events = std.c.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (self.stop_wake.read_fd >= 0) {
                stop_idx = count;
                pfds[count] = .{ .fd = self.stop_wake.read_fd, .events = std.c.POLL.IN, .revents = 0 };
                count += 1;
            }

            const rem_ms: u64 = if (!reported_ok)
                @max(@as(u64, 1), grace_ms -| elapsed)
            else
                @min(@as(u64, 1000), notify_send_max_wait_ms -| elapsed);
            const rc = std.c.poll(&pfds, @intCast(count), @intCast(rem_ms));
            if (rc <= 0) continue;

            if (stop_idx) |idx| {
                if ((pfds[idx].revents & std.c.POLL.IN) != 0 and self.stop_requested.load(.acquire)) {
                    child.kill(io);
                    return reported_ok;
                }
            }
            if (out_idx) |idx| {
                if ((pfds[idx].revents & (std.c.POLL.IN | std.c.POLL.HUP | std.c.POLL.ERR)) != 0) {
                    var chunk: [256]u8 = undefined;
                    const n = std.c.read(child.stdout.?.handle, &chunk, chunk.len);
                    if (n > 0) {
                        const take: usize = @min(@as(usize, @intCast(n)), 1024 -| stdout_buf.items.len);
                        if (take > 0) stdout_buf.appendSlice(a, chunk[0..take]) catch {};
                    } else {
                        out_open = false;
                    }
                }
            }
            if (err_idx) |idx| {
                if ((pfds[idx].revents & (std.c.POLL.IN | std.c.POLL.HUP | std.c.POLL.ERR)) != 0) {
                    var discard: [256]u8 = undefined;
                    const n = std.c.read(child.stderr.?.handle, &discard, discard.len);
                    if (n <= 0) err_open = false;
                }
            }
        }

        if (self.stop_requested.load(.acquire)) {
            child.kill(io);
            return reported_ok;
        }

        const term = child.wait(io) catch return reported_ok;
        if (!term.eql(.success)) return reported_ok;
        if (!reported_ok) self.reportOutcome(job.tag, .ok);
        if (isOpenAction(stdout_buf.items)) {
            self.reportClick(job.notif_id, null);
        }
        return true;
    }
};

fn rememberTracked(
    a: std.mem.Allocator,
    tracked: *std.ArrayList(TrackedNotification),
    dbus_id: u32,
    notif_id: []const u8,
) void {
    const duped = a.dupe(u8, notif_id) catch return;
    for (tracked.items) |*tr| {
        if (tr.dbus_id != dbus_id) continue;
        a.free(tr.notif_id);
        tr.notif_id = duped;
        tr.closed_at_ms = null;
        if (tr.activation_token) |tok| {
            a.free(tok);
            tr.activation_token = null;
        }
        return;
    }
    if (tracked.items.len >= max_tracked_notifications) {
        var oldest = tracked.orderedRemove(0);
        oldest.deinit(a);
    }
    tracked.append(a, .{ .dbus_id = dbus_id, .notif_id = duped }) catch {
        a.free(duped);
    };
}

fn readSignalU32String(dbus: *const DbusApi, msg: *DBusMessage, out_id: *u32, out_str: *[]const u8) bool {
    var iter: DBusMessageIter = .{};
    if (dbus.message_iter_init(msg, &iter) == 0) return false;
    if (dbus.message_iter_get_arg_type(&iter) != dbus_type_uint32) return false;
    dbus.message_iter_get_basic(&iter, out_id);
    if (dbus.message_iter_next(&iter) == 0) return false;
    if (dbus.message_iter_get_arg_type(&iter) != dbus_type_string) return false;
    var ptr: ?[*:0]const u8 = null;
    dbus.message_iter_get_basic(&iter, @ptrCast(&ptr));
    out_str.* = if (ptr) |z| std.mem.span(z) else "";
    return true;
}

fn appendHintBasic(
    dbus: *const DbusApi,
    hints_iter: *DBusMessageIter,
    key: [*:0]const u8,
    variant_sig: [*:0]const u8,
    val_type: c_int,
    val_ptr: *const anyopaque,
) bool {
    var entry_iter: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(hints_iter, dbus_type_dict_entry, null, &entry_iter) == 0) return false;
    var key_ptr = key;
    if (dbus.message_iter_append_basic(&entry_iter, dbus_type_string, @ptrCast(&key_ptr)) == 0) {
        dbus.message_iter_abandon_container(hints_iter, &entry_iter);
        return false;
    }
    var var_iter: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(&entry_iter, dbus_type_variant, variant_sig, &var_iter) == 0) {
        dbus.message_iter_abandon_container(hints_iter, &entry_iter);
        return false;
    }
    if (dbus.message_iter_append_basic(&var_iter, val_type, val_ptr) == 0) {
        dbus.message_iter_abandon_container(&entry_iter, &var_iter);
        dbus.message_iter_abandon_container(hints_iter, &entry_iter);
        return false;
    }
    if (dbus.message_iter_close_container(&entry_iter, &var_iter) == 0) {
        dbus.message_iter_abandon_container(hints_iter, &entry_iter);
        return false;
    }
    return dbus.message_iter_close_container(hints_iter, &entry_iter) != 0;
}

fn sendDbusNotify(dbus: *const DbusApi, conn: *DBusConnection, job: *const NotifyJob) ?u32 {
    const msg = dbus.message_new_method_call(
        "org.freedesktop.Notifications",
        "/org/freedesktop/Notifications",
        "org.freedesktop.Notifications",
        "Notify",
    ) orelse return null;
    defer dbus.message_unref(msg);

    var iter: DBusMessageIter = .{};
    dbus.message_iter_init_append(msg, &iter);

    var app_name: [*:0]const u8 = "Kephal";
    var replaces_id: u32 = 0;
    var app_icon: [*:0]const u8 = "kephal";
    var summary: [*:0]const u8 = job.title.ptr;
    var body: [*:0]const u8 = job.body.ptr;

    if (dbus.message_iter_append_basic(&iter, dbus_type_string, @ptrCast(&app_name)) == 0) return null;
    if (dbus.message_iter_append_basic(&iter, dbus_type_uint32, &replaces_id) == 0) return null;
    if (dbus.message_iter_append_basic(&iter, dbus_type_string, @ptrCast(&app_icon)) == 0) return null;
    if (dbus.message_iter_append_basic(&iter, dbus_type_string, @ptrCast(&summary)) == 0) return null;
    if (dbus.message_iter_append_basic(&iter, dbus_type_string, @ptrCast(&body)) == 0) return null;

    var actions_iter: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(&iter, dbus_type_array, "s", &actions_iter) == 0) return null;
    var action_key: [*:0]const u8 = open_action_key;
    var action_label: [*:0]const u8 = job.action_label.ptr;
    if (dbus.message_iter_append_basic(&actions_iter, dbus_type_string, @ptrCast(&action_key)) == 0 or
        dbus.message_iter_append_basic(&actions_iter, dbus_type_string, @ptrCast(&action_label)) == 0)
    {
        dbus.message_iter_abandon_container(&iter, &actions_iter);
        return null;
    }
    if (dbus.message_iter_close_container(&iter, &actions_iter) == 0) return null;

    var hints_iter: DBusMessageIter = .{};
    if (dbus.message_iter_open_container(&iter, dbus_type_array, "{sv}", &hints_iter) == 0) return null;
    const urgency_byte: u8 = if (job.urgency == .critical) 2 else 1;
    var desktop_entry: [*:0]const u8 = "kephal";
    if (!appendHintBasic(dbus, &hints_iter, "urgency", "y", dbus_type_byte, &urgency_byte) or
        !appendHintBasic(dbus, &hints_iter, "desktop-entry", "s", dbus_type_string, @ptrCast(&desktop_entry)))
    {
        dbus.message_iter_abandon_container(&iter, &hints_iter);
        return null;
    }
    if (job.silent) {
        const suppress_sound: u32 = 1;
        if (!appendHintBasic(dbus, &hints_iter, "suppress-sound", "b", dbus_type_boolean, &suppress_sound)) {
            dbus.message_iter_abandon_container(&iter, &hints_iter);
            return null;
        }
    }
    if (dbus.message_iter_close_container(&iter, &hints_iter) == 0) return null;

    const expire_timeout: i32 = -1;
    if (dbus.message_iter_append_basic(&iter, dbus_type_int32, &expire_timeout) == 0) return null;

    var serial: u32 = 0;
    if (dbus.connection_send(conn, msg, &serial) == 0 or serial == 0) return null;
    dbus.connection_flush(conn);
    return serial;
}

fn runCommandSuccess(a: std.mem.Allocator, argv: []const []const u8, env: *const std.process.Environ.Map) bool {
    var threaded = std.Io.Threaded.init(a, .{ .environ = linux.processEnviron() });
    defer threaded.deinit();
    const res = std.process.run(a, threaded.io(), .{ .argv = argv, .environ_map = env }) catch return false;
    a.free(res.stdout);
    a.free(res.stderr);
    return res.term.eql(.success);
}

var default_service: Service = .{};

pub fn setNotificationHandlers(
    window: ?*linux.Window,
    ctx: ?*anyopaque,
    on_outcome: ?ui.NotifyOutcomeFn,
    on_click: ?ui.NotifyClickFn,
) void {
    default_service.setHandlers(window, ctx, on_outcome, on_click);
}

pub fn notifyAsync(_: std.mem.Allocator, spec: ui.NotifySpec, tag: u64) void {
    default_service.notifyAsync(spec, tag);
}

// ── Tests ───────────────────────────────────────────────────────────────────

test "Linux notification helpers sanitize UTF-8, escape gdbus actions, and match default open action" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("打开", resolveActionLabel(" 打开 \n"));
    try std.testing.expect(isOpenAction("default\n"));
    try std.testing.expect(isOpenAction("open"));
    try std.testing.expect(!isOpenAction(""));
    try std.testing.expect(!isOpenAction("dismiss"));

    const clean = try sanitizeDbusStringZ(a, "a\x00b\xffc");
    defer a.free(clean);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean));
    try std.testing.expect(std.mem.indexOfScalar(u8, clean, 0) == null);

    const actions_gv = try formatGdbusActionsAlloc(a, "打开 'Kephal'\\now");
    defer a.free(actions_gv);
    try std.testing.expectEqualStrings("['default', '打开 \\'Kephal\\'\\\\now']", actions_gv);
}

test "D-Bus notifications register the Open action and route unicast ActivationToken + ActionInvoked to NotifyClickFn" {
    const a = std.testing.allocator;
    var dbus = DbusApi.open() orelse return error.SkipZigTest;
    defer dbus.close();

    // Look up extra libdbus symbols used only by the mock notification server in this test.
    const request_name = dbus.lib.lookup(
        *const fn (*DBusConnection, [*:0]const u8, u32, *DBusError) callconv(.c) c_int,
        "dbus_bus_request_name",
    ) orelse return error.SkipZigTest;
    const message_new_method_return = dbus.lib.lookup(
        *const fn (*DBusMessage) callconv(.c) ?*DBusMessage,
        "dbus_message_new_method_return",
    ) orelse return error.SkipZigTest;
    const message_new_signal = dbus.lib.lookup(
        *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) ?*DBusMessage,
        "dbus_message_new_signal",
    ) orelse return error.SkipZigTest;
    const message_set_destination = dbus.lib.lookup(
        *const fn (*DBusMessage, ?[*:0]const u8) callconv(.c) u32,
        "dbus_message_set_destination",
    ) orelse return error.SkipZigTest;
    const message_get_sender = dbus.lib.lookup(
        *const fn (*DBusMessage) callconv(.c) ?[*:0]const u8,
        "dbus_message_get_sender",
    ) orelse return error.SkipZigTest;
    const message_is_method_call = dbus.lib.lookup(
        *const fn (*DBusMessage, [*:0]const u8, [*:0]const u8) callconv(.c) u32,
        "dbus_message_is_method_call",
    ) orelse return error.SkipZigTest;
    const iter_recurse = dbus.lib.lookup(
        *const fn (*DBusMessageIter, *DBusMessageIter) callconv(.c) void,
        "dbus_message_iter_recurse",
    ) orelse return error.SkipZigTest;

    // Launch a private isolated dbus-daemon so the test never touches any host desktop bus.
    var threaded = std.Io.Threaded.init(a, .{ .environ = linux.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var daemon = std.process.spawn(io, .{
        .argv = &.{ "dbus-daemon", "--session", "--nofork", "--print-address=1" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    defer daemon.kill(io);

    var addr_buf: [512]u8 = undefined;
    var addr_len: usize = 0;
    const read_deadline = linux.tickMs() + 3000;
    while (addr_len < addr_buf.len and linux.tickMs() < read_deadline) {
        var pfd = [_]std.c.pollfd{.{ .fd = daemon.stdout.?.handle, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&pfd, 1, 100) <= 0) continue;
        const n = std.c.read(daemon.stdout.?.handle, addr_buf[addr_len..].ptr, addr_buf.len - addr_len);
        if (n <= 0) break;
        addr_len += @intCast(n);
        if (std.mem.indexOfScalar(u8, addr_buf[0..addr_len], '\n') != null) break;
    }
    const addr = std.mem.trim(u8, addr_buf[0..addr_len], " \t\r\n");
    if (addr.len == 0) return error.SkipZigTest;

    const ServerState = struct {
        dbus: *const DbusApi,
        request_name: @TypeOf(request_name),
        message_new_method_return: @TypeOf(message_new_method_return),
        message_new_signal: @TypeOf(message_new_signal),
        message_set_destination: @TypeOf(message_set_destination),
        message_get_sender: @TypeOf(message_get_sender),
        message_is_method_call: @TypeOf(message_is_method_call),
        iter_recurse: @TypeOf(iter_recurse),
        addr: [:0]u8,
        ready: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        saw_default_action: std.atomic.Value(bool) = .init(false),
        saw_open_label: std.atomic.Value(bool) = .init(false),

        fn run(st: *@This()) void {
            var err: DBusError = .{};
            st.dbus.error_init(&err);
            defer st.dbus.error_free(&err);
            const conn = st.dbus.connection_open_private(st.addr.ptr, &err) orelse return;
            defer {
                st.dbus.connection_close(conn);
                st.dbus.connection_unref(conn);
            }
            st.dbus.connection_set_exit_on_disconnect(conn, 0);
            if (st.dbus.bus_register(conn, &err) == 0) return;
            _ = st.request_name(conn, "org.freedesktop.Notifications", 0, &err);
            st.dbus.connection_flush(conn);
            st.ready.store(true, .release);

            while (!st.stop.load(.acquire)) {
                _ = st.dbus.connection_read_write(conn, 25);
                while (st.dbus.connection_pop_message(conn)) |msg| {
                    defer st.dbus.message_unref(msg);
                    if (st.message_is_method_call(msg, "org.freedesktop.Notifications", "Notify") == 0) continue;

                    // Inspect actions array (arg index 5: app_name, replaces_id, icon, summary, body, actions).
                    var iter: DBusMessageIter = .{};
                    if (st.dbus.message_iter_init(msg, &iter) != 0) {
                        var arg_i: usize = 0;
                        while (arg_i < 5) : (arg_i += 1) _ = st.dbus.message_iter_next(&iter);
                        if (st.dbus.message_iter_get_arg_type(&iter) == dbus_type_array) {
                            var sub: DBusMessageIter = .{};
                            st.iter_recurse(&iter, &sub);
                            var k_ptr: ?[*:0]const u8 = null;
                            var l_ptr: ?[*:0]const u8 = null;
                            if (st.dbus.message_iter_get_arg_type(&sub) == dbus_type_string) {
                                st.dbus.message_iter_get_basic(&sub, @ptrCast(&k_ptr));
                                if (st.dbus.message_iter_next(&sub) != 0 and st.dbus.message_iter_get_arg_type(&sub) == dbus_type_string) {
                                    st.dbus.message_iter_get_basic(&sub, @ptrCast(&l_ptr));
                                }
                            }
                            if (k_ptr) |z| if (std.mem.eql(u8, std.mem.span(z), "default")) st.saw_default_action.store(true, .release);
                            if (l_ptr) |z| if (std.mem.eql(u8, std.mem.span(z), "打开")) st.saw_open_label.store(true, .release);
                        }
                    }

                    const sender = st.message_get_sender(msg);
                    const reply = st.message_new_method_return(msg) orelse continue;
                    defer st.dbus.message_unref(reply);
                    var riter: DBusMessageIter = .{};
                    st.dbus.message_iter_init_append(reply, &riter);
                    var nid: u32 = 42;
                    _ = st.dbus.message_iter_append_basic(&riter, dbus_type_uint32, &nid);
                    _ = st.dbus.connection_send(conn, reply, null);

                    // Emit unicast ActivationToken + NotificationClosed + ActionInvoked (also verifies
                    // daemons that emit NotificationClosed just before ActionInvoked do not drop clicks).
                    if (st.message_new_signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActivationToken")) |sig| {
                        defer st.dbus.message_unref(sig);
                        if (sender) |dest| _ = st.message_set_destination(sig, dest);
                        var siter: DBusMessageIter = .{};
                        st.dbus.message_iter_init_append(sig, &siter);
                        var tok: [*:0]const u8 = "niri-activation-token-99";
                        _ = st.dbus.message_iter_append_basic(&siter, dbus_type_uint32, &nid);
                        _ = st.dbus.message_iter_append_basic(&siter, dbus_type_string, @ptrCast(&tok));
                        _ = st.dbus.connection_send(conn, sig, null);
                    }
                    if (st.message_new_signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "NotificationClosed")) |sig| {
                        defer st.dbus.message_unref(sig);
                        if (sender) |dest| _ = st.message_set_destination(sig, dest);
                        var siter: DBusMessageIter = .{};
                        st.dbus.message_iter_init_append(sig, &siter);
                        var reason: u32 = 2;
                        _ = st.dbus.message_iter_append_basic(&siter, dbus_type_uint32, &nid);
                        _ = st.dbus.message_iter_append_basic(&siter, dbus_type_uint32, &reason);
                        _ = st.dbus.connection_send(conn, sig, null);
                    }
                    if (st.message_new_signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActionInvoked")) |sig| {
                        defer st.dbus.message_unref(sig);
                        if (sender) |dest| _ = st.message_set_destination(sig, dest);
                        var siter: DBusMessageIter = .{};
                        st.dbus.message_iter_init_append(sig, &siter);
                        var act: [*:0]const u8 = "default";
                        _ = st.dbus.message_iter_append_basic(&siter, dbus_type_uint32, &nid);
                        _ = st.dbus.message_iter_append_basic(&siter, dbus_type_string, @ptrCast(&act));
                        _ = st.dbus.connection_send(conn, sig, null);
                    }
                    st.dbus.connection_flush(conn);
                }
            }
        }
    };

    const addr_z = try a.dupeSentinel(u8, addr, 0);
    defer a.free(addr_z);
    var srv = ServerState{
        .dbus = &dbus,
        .request_name = request_name,
        .message_new_method_return = message_new_method_return,
        .message_new_signal = message_new_signal,
        .message_set_destination = message_set_destination,
        .message_get_sender = message_get_sender,
        .message_is_method_call = message_is_method_call,
        .iter_recurse = iter_recurse,
        .addr = addr_z,
    };
    const srv_thread = try std.Thread.spawn(.{}, ServerState.run, .{&srv});
    defer {
        srv.stop.store(true, .release);
        srv_thread.join();
    }
    const ready_deadline = linux.tickMs() + 3000;
    while (!srv.ready.load(.acquire) and linux.tickMs() < ready_deadline) linux.sleepMs(5);
    try std.testing.expect(srv.ready.load(.acquire));

    const Capture = struct {
        mu: linux.LinuxSpinLock = .{},
        outcome: ?ui.NotifyOutcome = null,
        clicked_id: ?[]u8 = null,
        fn onOutcome(ptr: ?*anyopaque, _: u64, outcome: ui.NotifyOutcome) void {
            const c: *@This() = @ptrCast(@alignCast(ptr.?));
            c.mu.lock();
            defer c.mu.unlock();
            c.outcome = outcome;
        }
        fn onClick(ptr: ?*anyopaque, id: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ptr.?));
            c.mu.lock();
            defer c.mu.unlock();
            if (c.clicked_id) |old| std.testing.allocator.free(old);
            c.clicked_id = std.testing.allocator.dupe(u8, id) catch null;
        }
    };
    var cap = Capture{};
    defer if (cap.clicked_id) |id| a.free(id);

    var win: linux.Window = .{};
    defer win.close();
    win.wake = try linux.WakeChannel.open();

    var svc = Service{ .dbus_address_override = addr };
    defer svc.setHandlers(null, null, null, null);
    svc.setHandlers(&win, &cap, Capture.onOutcome, Capture.onClick);
    svc.notifyAsync(.{
        .id = "kephal-notify|thread-42|completed|run-9",
        .title = "Agent 任务已完成",
        .body = "点击返回会话查看结果。",
        .action_label = "打开",
    }, 7);

    const wait_deadline = linux.tickMs() + 3000;
    while (linux.tickMs() < wait_deadline) {
        cap.mu.lock();
        const done = cap.outcome != null and cap.clicked_id != null;
        cap.mu.unlock();
        if (done) break;
        linux.sleepMs(10);
    }

    try std.testing.expect(srv.saw_default_action.load(.acquire));
    try std.testing.expect(srv.saw_open_label.load(.acquire));
    try std.testing.expectEqual(@as(?ui.NotifyOutcome, .ok), cap.outcome);
    try std.testing.expectEqualStrings("kephal-notify|thread-42|completed|run-9", cap.clicked_id.?);
    try std.testing.expect(win.wake.drain());
    const tok = win.takePendingActivationToken() orelse return error.MissingActivationToken;
    defer std.heap.c_allocator.free(tok);
    try std.testing.expectEqualStrings("niri-activation-token-99", tok);
}

test "notify-send fallback registers -A default=Open and forwards clicked action to NotifyClickFn" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir_path);

    const script_path = try std.fs.path.join(a, &.{ dir_path, "mock-notify-send.sh" });
    defer a.free(script_path);
    const args_log = try std.fs.path.join(a, &.{ dir_path, "args.txt" });
    defer a.free(args_log);

    const script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\printf '%s\n' "$@" > "{s}"
        \\sleep 0.08
        \\printf 'default\n'
        \\
    , .{args_log});
    defer a.free(script);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mock-notify-send.sh", .data = script });
    const script_z = try a.dupeSentinel(u8, script_path, 0);
    defer a.free(script_z);
    _ = std.c.chmod(script_z.ptr, 0o755);

    const Capture = struct {
        mu: linux.LinuxSpinLock = .{},
        outcome: ?ui.NotifyOutcome = null,
        clicked_id: ?[]u8 = null,
        fn onOutcome(ptr: ?*anyopaque, _: u64, outcome: ui.NotifyOutcome) void {
            const c: *@This() = @ptrCast(@alignCast(ptr.?));
            c.mu.lock();
            defer c.mu.unlock();
            c.outcome = outcome;
        }
        fn onClick(ptr: ?*anyopaque, id: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ptr.?));
            c.mu.lock();
            defer c.mu.unlock();
            if (c.clicked_id) |old| std.testing.allocator.free(old);
            c.clicked_id = std.testing.allocator.dupe(u8, id) catch null;
        }
    };
    var cap = Capture{};
    defer if (cap.clicked_id) |id| a.free(id);

    var win: linux.Window = .{};
    defer win.close();
    win.wake = try linux.WakeChannel.open();

    var svc = Service{
        .force_skip_dbus = true,
        .notify_send_exe = script_path,
        .notify_send_grace_ms = 30,
    };
    defer svc.setHandlers(null, null, null, null);
    svc.setHandlers(&win, &cap, Capture.onOutcome, Capture.onClick);
    svc.notifyAsync(.{
        .id = "kephal-notify|task-thread-7|waiting_input|ap-1",
        .title = "Agent awaiting approval",
        .body = "Run tests?",
        .action_label = "打开",
    }, 11);

    const deadline = linux.tickMs() + 3000;
    while (linux.tickMs() < deadline) {
        cap.mu.lock();
        const done = cap.outcome != null and cap.clicked_id != null;
        cap.mu.unlock();
        if (done) break;
        linux.sleepMs(10);
    }

    try std.testing.expectEqual(@as(?ui.NotifyOutcome, .ok), cap.outcome);
    try std.testing.expectEqualStrings("kephal-notify|task-thread-7|waiting_input|ap-1", cap.clicked_id.?);
    try std.testing.expect(win.wake.drain());

    const recorded = try tmp.dir.readFileAlloc(std.testing.io, "args.txt", a, .limited(4096));
    defer a.free(recorded);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "-A\ndefault=打开\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "string:desktop-entry:kephal\n") != null);
}

test "notify-send fallback retries without -A on legacy libnotify and reports ok without spurious clicks" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir_path);

    const script_path = try std.fs.path.join(a, &.{ dir_path, "legacy-notify-send.sh" });
    defer a.free(script_path);
    const calls_log = try std.fs.path.join(a, &.{ dir_path, "calls.txt" });
    defer a.free(calls_log);

    const script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\for arg in "$@"; do
        \\  if [ "$arg" = "-A" ]; then
        \\    printf 'with-action\n' >> "{s}"
        \\    exit 1
        \\  fi
        \\done
        \\printf 'legacy-ok\n' >> "{s}"
        \\exit 0
        \\
    , .{ calls_log, calls_log });
    defer a.free(script);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "legacy-notify-send.sh", .data = script });
    const script_z = try a.dupeSentinel(u8, script_path, 0);
    defer a.free(script_z);
    _ = std.c.chmod(script_z.ptr, 0o755);

    const Capture = struct {
        mu: linux.LinuxSpinLock = .{},
        outcome: ?ui.NotifyOutcome = null,
        clicks: usize = 0,
        fn onOutcome(ptr: ?*anyopaque, _: u64, outcome: ui.NotifyOutcome) void {
            const c: *@This() = @ptrCast(@alignCast(ptr.?));
            c.mu.lock();
            defer c.mu.unlock();
            c.outcome = outcome;
        }
        fn onClick(ptr: ?*anyopaque, _: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ptr.?));
            c.mu.lock();
            defer c.mu.unlock();
            c.clicks += 1;
        }
    };
    var cap = Capture{};

    var svc = Service{
        .force_skip_dbus = true,
        .notify_send_exe = script_path,
        .notify_send_grace_ms = 200,
    };
    defer svc.setHandlers(null, null, null, null);
    svc.setHandlers(null, &cap, Capture.onOutcome, Capture.onClick);
    svc.notifyAsync(.{
        .id = "kephal-notify|t-legacy|completed|r-1",
        .title = "Done",
        .body = "Legacy test",
        .action_label = "Open",
    }, 12);

    const deadline = linux.tickMs() + 3000;
    while (linux.tickMs() < deadline) {
        cap.mu.lock();
        const done = cap.outcome != null;
        cap.mu.unlock();
        if (done) break;
        linux.sleepMs(10);
    }

    try std.testing.expectEqual(@as(?ui.NotifyOutcome, .ok), cap.outcome);
    try std.testing.expectEqual(@as(usize, 0), cap.clicks);
    const log = try tmp.dir.readFileAlloc(std.testing.io, "calls.txt", a, .limited(1024));
    defer a.free(log);
    try std.testing.expectEqualStrings("with-action\nlegacy-ok\n", log);
}
