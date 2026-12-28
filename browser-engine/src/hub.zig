//! Multi-client AF_UNIX NDJSON event router.
//! Routes control-plane events (`ready`, `tab_update`, `cdp_response`, dialogs, etc.)
//! to Daemon (`control`) clients, and high-frequency frame/cursor events (`shm_pool`,
//! `shm_frame`, `tab_cursor`) directly to GUI (`surface`) clients.
const std = @import("std");
const shared = @import("shared");
const local_stream = shared.local_stream;
const Allocator = std.mem.Allocator;

pub const ConnHandle = struct {
    a: Allocator,
    conn: local_stream.Conn,
    refs: std.atomic.Value(u32) = .init(1),
    shut_down: std.atomic.Value(bool) = .init(false),

    pub fn create(a: Allocator, conn: local_stream.Conn) !*ConnHandle {
        const ch = try a.create(ConnHandle);
        ch.* = .{ .a = a, .conn = conn };
        return ch;
    }

    pub fn acquire(self: *ConnHandle) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn shutdown(self: *ConnHandle) void {
        if (!self.shut_down.swap(true, .acq_rel)) self.conn.shutdown();
    }

    pub fn release(self: *ConnHandle) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.conn.close();
            self.a.destroy(self);
        }
    }
};

pub const Role = enum(u8) {
    unknown = 0,
    control = 1,
    surface = 2,
};

const max_queue_items: usize = 512;
const max_batch_bytes: usize = 64 * 1024;

const ClientConn = struct {
    a: Allocator,
    io: std.Io,
    hub: *Hub,
    id: u64,
    role: Role = .unknown,
    ch: *ConnHandle,

    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    closed: bool = false,
    queue: std.ArrayList([]u8) = .empty,
    refs: std.atomic.Value(u32) = .init(2), // 1 = hub map, 1 = writer thread

    fn acquire(self: *ClientConn) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *ClientConn) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            for (self.queue.items) |line| self.a.free(line);
            self.queue.deinit(self.a);
            self.ch.release();
            self.a.destroy(self);
        }
    }

    fn enqueueOwned(self: *ClientConn, line: []u8) bool {
        self.mu.lockUncancelable(self.io);
        if (self.closed or self.queue.items.len >= max_queue_items) {
            const was_open = !self.closed;
            self.closed = true;
            self.cv.broadcast(self.io);
            self.mu.unlock(self.io);
            self.a.free(line);
            if (was_open) self.ch.shutdown();
            return false;
        }
        self.queue.append(self.a, line) catch {
            self.mu.unlock(self.io);
            self.a.free(line);
            return false;
        };
        self.cv.signal(self.io);
        self.mu.unlock(self.io);
        return true;
    }

    fn close(self: *ClientConn) void {
        self.mu.lockUncancelable(self.io);
        const was_open = !self.closed;
        self.closed = true;
        self.cv.broadcast(self.io);
        self.mu.unlock(self.io);
        if (was_open) self.ch.shutdown();
    }

    fn writeLoop(self: *ClientConn) void {
        const hub = self.hub;
        defer hub.writerDone();
        defer self.release();
        var batch: std.ArrayList(u8) = .empty;
        defer batch.deinit(self.a);

        while (true) {
            self.mu.lockUncancelable(self.io);
            while (!self.closed and self.queue.items.len == 0) {
                self.cv.waitUncancelable(self.io, &self.mu);
            }
            if (self.closed) {
                self.mu.unlock(self.io);
                return;
            }
            var drained = self.queue;
            self.queue = .empty;
            self.mu.unlock(self.io);

            defer {
                for (drained.items) |line| self.a.free(line);
                drained.deinit(self.a);
            }

            var idx: usize = 0;
            while (idx < drained.items.len) {
                batch.clearRetainingCapacity();
                while (idx < drained.items.len and (batch.items.len == 0 or batch.items.len + drained.items[idx].len <= max_batch_bytes)) : (idx += 1) {
                    batch.appendSlice(self.a, drained.items[idx]) catch {
                        hub.removePtr(self);
                        return;
                    };
                }
                self.ch.conn.writeAll(batch.items) catch {
                    self.hub.removePtr(self);
                    self.ch.shutdown();
                    return;
                };
            }
        }
    }
};

test "Hub.add preserves the caller's reference on map allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var hub = Hub.init(failing.allocator(), std.testing.io);
    defer hub.deinit();
    var ch: ConnHandle = .{ .a = std.testing.allocator, .conn = undefined };
    try std.testing.expectError(error.OutOfMemory, hub.add(1, &ch));
    try std.testing.expectEqual(@as(u32, 1), ch.refs.load(.acquire));
    try std.testing.expect(!ch.shut_down.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), hub.clients.count());
}

pub const Hub = struct {
    a: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    clients: std.AutoHashMapUnmanaged(u64, *ClientConn) = .empty,
    writers: usize = 0,
    drained: std.Io.Condition = .init,

    pub fn init(a: Allocator, io: std.Io) Hub {
        return .{ .a = a, .io = io };
    }

    fn writerDone(self: *Hub) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.writers -= 1;
        if (self.writers == 0) self.drained.signal(self.io);
    }

    pub fn deinit(self: *Hub) void {
        // Detach without allocating. A writer can still report an I/O error
        // through removePtr until its last reference has been dropped.
        self.mu.lockUncancelable(self.io);
        var clients = self.clients;
        self.clients = .empty;
        self.mu.unlock(self.io);
        var it = clients.valueIterator();
        while (it.next()) |cp| {
            cp.*.close();
            cp.*.release();
        }
        clients.deinit(self.a);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        while (self.writers != 0) self.drained.waitUncancelable(self.io, &self.mu);
    }

    /// Takes ownership of one reference on `ch` on success.
    pub fn add(self: *Hub, id: u64, ch: *ConnHandle) !void {
        const c = try self.a.create(ClientConn);
        errdefer self.a.destroy(c);
        c.* = .{ .a = self.a, .io = self.io, .hub = self, .id = id, .ch = ch };
        const prev = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            // Once the writer owns a reference, publishing the client must be infallible.
            try self.clients.ensureUnusedCapacity(self.a, 1);
            const th = try std.Thread.spawn(shared.worker_thread, ClientConn.writeLoop, .{c});
            self.writers += 1;
            th.detach();
            break :blk self.clients.fetchPutAssumeCapacity(id, c);
        };
        if (prev) |kv| {
            kv.value.close();
            kv.value.release();
        }
    }

    pub fn remove(self: *Hub, id: u64) void {
        self.mu.lockUncancelable(self.io);
        const removed = self.clients.fetchRemove(id);
        self.mu.unlock(self.io);
        if (removed) |kv| {
            kv.value.close();
            kv.value.release();
        }
    }

    fn removePtr(self: *Hub, target: *ClientConn) void {
        self.mu.lockUncancelable(self.io);
        var found = false;
        if (self.clients.get(target.id)) |cur| {
            if (cur == target) {
                _ = self.clients.remove(target.id);
                found = true;
            }
        }
        self.mu.unlock(self.io);
        target.close();
        if (found) target.release();
    }

    pub fn setRole(self: *Hub, id: u64, role: Role) void {
        self.mu.lockUncancelable(self.io);
        if (self.clients.get(id)) |c| c.role = role;
        self.mu.unlock(self.io);
    }

    pub fn hasRole(self: *Hub, id: u64, role: Role) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const client = self.clients.get(id) orelse return false;
        return client.role == role;
    }

    pub fn hasClients(self: *Hub) bool {
        self.mu.lockUncancelable(self.io);
        const n = self.clients.count();
        self.mu.unlock(self.io);
        return n > 0;
    }

    /// Send one NDJSON line (must end with '\n') to a single client ID.
    pub fn sendTo(self: *Hub, id: u64, line: []const u8) void {
        self.mu.lockUncancelable(self.io);
        const c = self.clients.get(id);
        if (c) |cc| cc.acquire();
        self.mu.unlock(self.io);
        if (c) |cc| {
            defer cc.release();
            const copy = self.a.dupe(u8, line) catch return;
            if (!cc.enqueueOwned(copy)) self.removePtr(cc);
        }
    }

    pub fn sendControl(self: *Hub, line: []const u8) void {
        _ = self.broadcast(line, false);
    }

    pub fn sendFrame(self: *Hub, line: []const u8) void {
        _ = self.trySendFrame(line);
    }

    /// A shared-memory slot only needs a lease if a reader can acknowledge it.
    pub fn trySendFrame(self: *Hub, line: []const u8) bool {
        return self.broadcast(line, true);
    }

    // Frames prefer GUI surfaces and fall back to the daemon if none exist.
    // Keep the common case on the stack, without capping the number of clients.
    fn broadcast(self: *Hub, line: []const u8, frame: bool) bool {
        var local: [16]*ClientConn = undefined;
        self.mu.lockUncancelable(self.io);
        const capacity = self.clients.count();
        const targets: []*ClientConn = if (capacity <= local.len) &local else self.a.alloc(*ClientConn, capacity) catch {
            self.mu.unlock(self.io);
            return false;
        };
        defer if (capacity > local.len) self.a.free(targets);
        var has_surface = false;
        if (frame) {
            var it = self.clients.valueIterator();
            while (it.next()) |cp| {
                if (cp.*.role == .surface) {
                    has_surface = true;
                    break;
                }
            }
        }
        var count: usize = 0;
        var it = self.clients.valueIterator();
        while (it.next()) |cp| {
            if ((cp.*.role == .surface) != has_surface) continue;
            cp.*.acquire();
            targets[count] = cp.*;
            count += 1;
        }
        self.mu.unlock(self.io);

        var delivered = false;
        for (targets[0..count]) |cc| {
            defer cc.release();
            const copy = self.a.dupe(u8, line) catch continue;
            if (cc.enqueueOwned(copy)) delivered = true else self.removePtr(cc);
        }
        return delivered;
    }
};

test "control and frame broadcasts include every matching client after the first sixteen" {
    const t = std.testing;
    var hub = Hub.init(t.allocator, t.io);
    defer hub.clients.deinit(t.allocator);
    try t.expect(!hub.trySendFrame("no readers\n"));
    var clients: [18]ClientConn = undefined;
    for (&clients, 0..) |*client, i| {
        client.* = .{ .a = t.allocator, .io = t.io, .hub = &hub, .id = i, .role = .control, .ch = undefined };
    }
    defer for (&clients) |*client| {
        for (client.queue.items) |line| t.allocator.free(line);
        client.queue.deinit(t.allocator);
    };
    for (&clients) |*client| try hub.clients.put(t.allocator, client.id, client);
    hub.sendControl("ready\n");
    try t.expect(hub.trySendFrame("fallback\n"));
    clients[0].role = .surface;
    try t.expect(hub.trySendFrame("surface\n"));
    for (&clients, 0..) |*client, i| {
        try t.expectEqual(@as(usize, if (i == 0) 3 else 2), client.queue.items.len);
        try t.expectEqualStrings("ready\n", client.queue.items[0]);
        try t.expectEqualStrings("fallback\n", client.queue.items[1]);
    }
}
