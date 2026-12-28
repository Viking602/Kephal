const std = @import("std");
const t = std.testing;
const shared = @import("shared");
const net = @import("tailnet");
const wire = shared.protocol.Tailnet;
const Daemon = @import("../core/actor.zig").Daemon;
const gateway = @import("../core/rpc/tailnet.zig");
const executor = @import("../runtime/executor.zig");
const A = std.mem.Allocator;
const Str = []const u8;

fn seed(d: *Daemon, a: A, dir: Str) !void {
    try d.store.upsertProject("p", dir, "{\"ID\":\"p\",\"Name\":\"Board\",\"Path\":\"private-worktree\"}");
    for ([_]Str{ "one", "two" }, 1..) |id, i| {
        const raw = try json(a, .{ .ID = id, .Title = id, .ProjectID = "p", .Runtime = "codex", .Worktree = dir, .Draft = "private-draft", .RuntimeSessions = .{ .codex = "private-session" } });
        try d.store.upsertThread(id, "p", dir, @intCast(i), "hot", "", raw, raw);
    }
    try entry(d, a, 1, "hello");
}

fn entry(d: *Daemon, a: A, seq: i64, text: Str) !void {
    const id = try std.fmt.allocPrint(a, "entry-{d}", .{seq});
    const raw = try json(a, .{ .ID = id, .ThreadID = "one", .RunID = "", .Seq = seq, .Kind = "assistant", .Text = text });
    _ = try d.store.upsertTimelineEntryWithEvent(id, "one", "", seq, raw, "TimelineEntryUpserted", "runtime", 1);
}

fn json(a: A, value: anytype) !Str {
    return std.json.Stringify.valueAlloc(a, value, .{});
}
fn parse(comptime T: type, a: A, bytes: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, bytes, .{ .ignore_unknown_fields = true });
}
fn rpc(d: *Daemon, a: A, name: Str, params: anytype) !Str {
    const reply = try d.dispatchRpc(name, "", try json(a, params), false);
    defer reply.deinit(d.allocator);
    return a.dupe(u8, reply.body);
}
fn invoke(d: *Daemon, a: A, peer: Str, method: Str, command: Str, p: anytype) !Str {
    const params = if (@TypeOf(p) == @TypeOf(.{})) struct {}{} else p;
    return rpc(d, a, "tailnet.call", .{ .peer_id = peer, .method = method, .command_id = command, .params = params });
}

test "tailnet scoped sync isolates threads and drafts, repairs cursor mixups and tracks edits" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "test", "test", "");
    defer d.deinit();
    try seed(d, a, "/tmp");
    const auth = gateway.Access{ .host = "host", .peer_id = "reader", .thread_id = "one", .control = false, .approve = false };
    const initial = try gateway.dispatch(d, a, auth, "sync", "", "{}");
    try t.expect(std.mem.indexOf(u8, initial, "private-") == null);
    const snap = try parse(wire.Snapshot, a, initial);
    try t.expectEqual(1, snap.Threads.len);
    try t.expectEqual(1, snap.Timeline.len);
    try t.expectEqualStrings("hello", snap.Timeline[0].Text);
    const cursor = wire.SyncParams{ .ThreadID = "one", .CursorNodeID = "host", .CursorPeerID = "reader", .CursorThreadID = "one", .Cursor = snap.CutoffSeq };
    const same = try gateway.dispatch(d, a, auth, "sync", "", try json(a, cursor));
    try t.expect((try parse(wire.Snapshot, a, same)).Unchanged);
    try entry(d, a, 1, "stream updated");
    const changed = try gateway.dispatch(d, a, auth, "sync", "", try json(a, cursor));
    const delta = try parse(wire.Snapshot, a, changed);
    try t.expect(delta.TimelineDelta and delta.CutoffSeq > cursor.Cursor);
    try t.expectEqual(1, delta.Timeline.len);
    try t.expectEqualStrings("stream updated", delta.Timeline[0].Text);
    var ahead = cursor;
    ahead.Cursor = std.math.maxInt(i64);
    const restored = try parse(wire.Snapshot, a, try gateway.dispatch(d, a, auth, "sync", "", try json(a, ahead)));
    try t.expect(!restored.TimelineDelta and !restored.Unchanged);
    try t.expectEqualStrings("stream updated", restored.Timeline[0].Text);
    try t.expectEqual(delta.CutoffSeq, restored.CutoffSeq);
    var stale = cursor;
    stale.CursorPeerID = "unrelated";
    const reset = try gateway.dispatch(d, a, auth, "sync", "", try json(a, stale));
    try t.expect(!(try parse(wire.Snapshot, a, reset)).TimelineDelta);
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "history", "", "{\"ThreadID\":\"two\"}"));
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "snapshot", "", "{\"ThreadID\":\"two\"}"));
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "run.send", "cmd", "{\"ThreadID\":\"one\",\"Text\":\"denied\"}"));
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "settings.get", "", "{}"));
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "tailnet.call", "", "{}"));
}

test "tailnet atomic run receipt binds command to payload and survives cancellation" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "test", "test", "");
    defer d.deinit();
    try seed(d, a, "/tmp");
    var auth = gateway.Access{ .host = "host", .peer_id = "writer", .thread_id = "one", .control = true, .approve = false };
    const body = try json(a, .{ .ThreadID = "one", .Text = "from another device" });
    const creation = try json(a, wire.CreateParams{ .ProjectID = "p", .Text = "First message" });
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "thread.create", "create", creation));
    var all = auth;
    all.thread_id = "";
    all.control = false;
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, all, "thread.create", "create", creation));
    all.control = true;
    try t.expectError(error.InvalidParams, gateway.dispatch(d, a, all, "thread.create", "create", "{\"ProjectID\":\"p\",\"Text\":\"ignored\",\"Path\":\"/\"}"));
    try t.expectError(error.NotFound, gateway.dispatch(d, a, all, "thread.create", "create", "{\"ProjectID\":\"missing\",\"Text\":\"ignored\"}"));
    const sent = try gateway.dispatch(d, a, auth, "run.send", "cmd-1", body);
    try t.expectEqualStrings(sent, try gateway.dispatch(d, a, auth, "run.send", "cmd-1", body));
    try t.expectError(error.CommandConflict, gateway.dispatch(d, a, auth, "run.send", "cmd-1", "{\"ThreadID\":\"one\",\"Text\":\"changed\"}"));
    try t.expectError(error.InvalidParams, gateway.dispatch(d, a, auth, "run.send", "cmd-3", "{\"ThreadID\":\"one\",\"Text\":\"bad\",\"Attachments\":[{\"Path\":\"file\"}]}"));
    const raw = (try d.store.getThreadJsonAlloc("one")).?;
    defer t.allocator.free(raw);
    try t.expect(std.mem.indexOf(u8, raw, "private-draft") != null);
    const receipt = try parse(wire.Receipt, a, sent);
    try t.expect(receipt.run_id.len > 0);
    try t.expectEqualStrings(sent, try gateway.dispatch(d, a, auth, "command.receipt", "", "{\"CommandID\":\"cmd-1\"}"));
    try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "approval.decide", "approve-1", "{}"));
    const canceled = try gateway.dispatch(d, a, auth, "run.cancel", "stop-1", try json(a, .{ .ThreadID = "one", .RunID = receipt.run_id }));
    try t.expectEqualStrings("applied", (try parse(wire.Receipt, a, canceled)).state);
    auth.peer_id = "other-device";
    const absent = try gateway.dispatch(d, a, auth, "command.receipt", "", "{\"CommandID\":\"cmd-1\"}");
    try t.expectEqualStrings("missing", (try parse(wire.Receipt, a, absent)).state);
}

fn testTurn(_: ?*anyopaque, d: *Daemon, spec: *executor.LiveTurnSpec) void {
    defer {
        spec.deinit(d.allocator);
        d.allocator.destroy(spec);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        const run = std.json.Stringify.valueAlloc(d.allocator, .{ .ID = spec.run_id, .ThreadID = spec.thread_id, .State = "completed" }, .{}) catch unreachable;
        defer d.allocator.free(run);
        d.store.updateRunJson(spec.run_id, "completed", run) catch unreachable;
        _ = d.store.emitEvent("RunFinished", "runtime", spec.thread_id, spec.run_id, 0, null) catch unreachable;
    }
    d.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
}

fn newDaemon(dir: Str) !*Daemon {
    return pairedDaemon(dir, null);
}

fn pairedDaemon(dir: Str, probe: ?*const fn (A) anyerror!net.NetMap) !*Daemon {
    const options = @import("test_options");
    const d = try Daemon.init(t.allocator, dir, "test", "test", "");
    errdefer d.deinit();
    d.turn_runner_hook = testTurn;
    const m = d.tailnet_mgr orelse return error.NoManager;
    m.lab = .{ .url = options.tailnet_lab, .port = options.tailnet_derp, .system = probe };
    m.startConfigured();
    return d;
}

fn awaitOnline(d: *Daemon, a: A, peer: Str) !wire.Status {
    return awaitNetwork(.embedded, d, a, peer);
}

fn awaitNetwork(comptime mode: wire.Mode, d: *Daemon, a: A, peer: Str) !wire.Status {
    for (0..160) |_| {
        var temp = std.heap.ArenaAllocator.init(t.allocator);
        defer temp.deinit();
        const body = try rpc(d, temp.allocator(), "tailnet.status", wire.StatusParams{});
        const status = try parse(wire.Status, temp.allocator(), body);
        const network = status.networks[@backingInt(mode)];
        if (std.mem.eql(u8, network.state, "online") and (mode == .system or network.relay_connected)) {
            if (peer.len == 0) return parse(wire.Status, a, try a.dupe(u8, body));
            for (network.peers) |device| if (std.mem.eql(u8, device.id, peer)) return parse(wire.Status, a, try a.dupe(u8, body));
        }
        try std.Io.sleep(t.io, .fromMilliseconds(50), .awake);
    }
    return error.NotConnected;
}

// Isolated loopback pair. Substitute only the two device maps. UDP,
// QUIC, the daemon dispatcher, the SQLite store and restart are real.
fn loopMap(a: A, host: bool) !net.NetMap {
    const loop = try net.ip.Ip.parse("127.0.0.1");
    const one = net.NetMap.Peer{ .id = 1, .stable_id = try .from("system-host"), .key = @splat(1), .ipv4 = loop };
    const two = net.NetMap.Peer{ .id = 2, .stable_id = try .from("system-viewer"), .key = @splat(2), .ipv4 = loop };
    var map = net.NetMap{ .local = if (host) one else two };
    errdefer map.deinit(a);
    const peer = if (host) two else one;
    try map.peers.put(a, peer.id, peer);
    return map;
}
fn hostMap(a: A) !net.NetMap {
    return loopMap(a, true);
}
fn viewerMap(a: A) !net.NetMap {
    return loopMap(a, false);
}

fn loopPort() !u16 {
    const loop = try net.ip.Ip.parse("127.0.0.1");
    const sock = try loop.netAddress(0).bind(t.io, .{ .mode = .dgram, .protocol = .udp });
    defer sock.close(t.io);
    return sock.address.getPort();
}

fn configure(d: *Daemon, a: A, comptime mode: wire.Mode, host: bool) !void {
    const cfg = if (mode == .system)
        wire.Config{ .mode = mode, .enabled = true, .port = try loopPort() }
    else
        wire.Config{ .mode = mode, .enabled = true, .hostname = if (host) "host" else "viewer", .port = if (host) 48080 else 48100, .direct = false };
    _ = try rpc(d, a, "tailnet.config", cfg);
}

test "tailnet one discovery switch enables LAN and system together, leaves independent login alone" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const host = try pairedDaemon(try dir.dir.realPathFileAlloc(t.io, ".", a), hostMap);
    defer host.deinit();
    const cfg = &host.tailnet_mgr.?.vault.data;
    try t.expect(!cfg.lan.enabled and !cfg.system.enabled and !cfg.embedded.enabled);
    try t.expectError(error.InvalidParams, rpc(host, a, "tailnet.config", .{ .mode = "embedded", .enabled = true, .include_system = true }));
    try t.expectError(error.InvalidParams, rpc(host, a, "tailnet.config", .{ .mode = "lan", .enabled = false, .include_system = true }));
    const port = try loopPort();
    _ = try rpc(host, a, "tailnet.config", .{ .mode = "system", .enabled = false, .port = port });
    _ = try rpc(host, a, "tailnet.config", .{ .mode = "lan", .enabled = true, .include_system = true, .port = try loopPort() });
    try t.expect(cfg.lan.enabled and cfg.system.enabled and !cfg.embedded.enabled);
    try t.expectEqual(port, cfg.system.port);
    _ = try rpc(host, a, "tailnet.config", .{ .mode = "system", .enabled = false });
    try t.expect(cfg.lan.enabled and !cfg.system.enabled and !cfg.embedded.enabled);
}

test "tailnet loopback system daemons pair, follow messages, send once, restore receipts and revoke" {
    try twoDaemons(.system);
}

test "tailnet embedded daemons pair, follow messages, send once, restore receipts and revoke" {
    if (@import("test_options").tailnet_lab.len == 0) return error.SkipZigTest;
    try twoDaemons(.embedded);
}

fn twoDaemons(comptime mode: wire.Mode) !void {
    const index = @backingInt(mode);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    const left_dir = try left.dir.realPathFileAlloc(t.io, ".", a);
    const right_dir = try right.dir.realPathFileAlloc(t.io, ".", a);
    var hd: ?*Daemon = try pairedDaemon(left_dir, if (mode == .system) hostMap else null);
    defer if (hd) |d| d.deinit();
    const host = hd.?;
    const viewer = try pairedDaemon(right_dir, if (mode == .system) viewerMap else null);
    defer viewer.deinit();
    try seed(host, a, left_dir);
    try configure(host, a, mode, true);
    const home = try awaitNetwork(mode, host, a, "");
    try configure(viewer, a, mode, false);
    const guest = try awaitNetwork(mode, viewer, a, home.networks[index].local_id);
    _ = try awaitNetwork(mode, host, a, guest.networks[index].local_id);
    const target = guest.networks[index].local_id;
    try t.expectError(error.InvalidParams, rpc(host, a, "tailnet.invite", .{ .mode = mode, .device_id = target }));
    try t.expectError(error.InvalidParams, rpc(host, a, "tailnet.invite", .{ .mode = mode, .device_id = target, .thread_id = "one", .all_threads = true }));
    const invite = try parse(wire.Invite, a, try rpc(host, a, "tailnet.invite", .{
        .mode = mode,
        .device_id = target,
        .thread_id = "one",
        .control = true,
    }));
    const params = wire.PairParams{ .mode = mode, .code = invite.code };
    try t.expectError(error.WrongTarget, rpc(host, a, "tailnet.pair", params));
    const peer = try parse(wire.Peer, a, try rpc(viewer, a, "tailnet.pair", params));
    try t.expectEqualStrings(home.node_id, peer.node_id);
    const id = peer.peer_id;
    const status_raw = try rpc(host, a, "tailnet.status", wire.StatusParams{});
    try t.expect(std.mem.indexOf(u8, status_raw, "\"key\"") == null);
    try t.expect(std.mem.indexOf(u8, status_raw, invite.code) == null);
    try t.expectError(error.Forbidden, invoke(viewer, a, id, "runtime.auth.login", "", .{}));
    try t.expectError(error.Forbidden, invoke(viewer, a, id, "snapshot", "", .{ .ThreadID = "two" }));
    const before = try parse(wire.Snapshot, a, try invoke(viewer, a, id, "sync", "", .{ .ThreadID = "one" }));
    try t.expectEqualStrings("hello", before.Timeline[0].Text);
    const sent = try invoke(viewer, a, id, "run.send", "phone-1", .{ .ThreadID = "one", .Text = "remote message" });
    try t.expectEqualStrings(sent, try invoke(viewer, a, id, "run.send", "phone-1", .{ .ThreadID = "one", .Text = "remote message" }));
    try t.expectError(error.CommandConflict, invoke(viewer, a, id, "run.send", "phone-1", .{ .ThreadID = "one", .Text = "new" }));
    const cursor = wire.SyncParams{ .ThreadID = "one", .CursorNodeID = home.node_id, .CursorThreadID = "one", .CursorPeerID = id, .Cursor = before.CutoffSeq };
    const after = try parse(wire.Snapshot, a, try invoke(viewer, a, id, "sync", "", cursor));
    try t.expect(after.CutoffSeq > before.CutoffSeq);
    try t.expectEqual(1, after.Runs.len);
    try t.expectEqualStrings((try parse(wire.Receipt, a, sent)).run_id, after.Runs[0].ID);
    const history = try parse(wire.History, a, try invoke(viewer, a, id, "history", "", .{ .ThreadID = "one" }));
    try t.expect(history.Entries.len >= 2);
    const from = try invoke(viewer, a, id, "events", "", .{ .After = before.CutoffSeq, .WaitMillis = 0 });
    try t.expect(std.mem.indexOf(u8, from, "\"seq\"") != null);
    // Only restart the host. The viewer must notice the new transport
    // incarnation and query the durable receipt without redelivering the command.
    host.deinit();
    hd = null;
    hd = try pairedDaemon(left_dir, if (mode == .system) hostMap else null);
    _ = try awaitNetwork(mode, hd.?, a, "");
    _ = try awaitNetwork(mode, viewer, a, home.networks[index].local_id);
    _ = try awaitNetwork(mode, hd.?, a, guest.networks[index].local_id);
    try std.Io.sleep(t.io, .fromMilliseconds(250), .awake);
    try t.expectEqualStrings(sent, try invoke(viewer, a, id, "command.receipt", "", .{ .CommandID = "phone-1" }));
    try t.expectEqualStrings(sent, try invoke(viewer, a, id, "run.send", "phone-1", .{ .ThreadID = "one", .Text = "remote message" }));
    const mgr = viewer.tailnet_mgr.?;
    mgr.mu.lockUncancelable(mgr.io);
    mgr.lab.lost_ack = true;
    mgr.mu.unlock(mgr.io);
    const queued = wire.EnqueueParams{ .peer_id = id, .thread_id = "one", .command_id = "queued-2", .text = "after restart" };
    _ = try rpc(viewer, a, "tailnet.enqueue", queued);
    const delivery = try waitForDelivery(viewer, a, id, queued.command_id, .accepted);
    try t.expectEqual(1, delivery.attempts);
    const exact = try parse(wire.Receipt, a, try invoke(viewer, a, id, "command.receipt", "", .{ .CommandID = queued.command_id }));
    try t.expectEqualStrings(delivery.run_id, exact.run_id);
    try t.expectEqual(2, (try parse(wire.Snapshot, a, try invoke(viewer, a, id, "sync", "", .{ .ThreadID = "one" }))).Runs.len);
    const revoked = try parse(wire.Status, a, try rpc(hd.?, a, "tailnet.revoke", .{ .peer_id = id }));
    try t.expectEqual(0, revoked.peers.len);
    _ = try rpc(viewer, a, "tailnet.revoke", .{ .peer_id = id });
    try t.expectError(error.Unpaired, invoke(viewer, a, id, "sync", "", .{}));

    // A fresh read-only grant covers both threads but cannot recover either
    // the permissions or receipts of the previous scoped grant.
    const all = try parse(wire.Invite, a, try rpc(hd.?, a, "tailnet.invite", .{ .mode = mode, .device_id = target, .all_threads = true }));
    const reader = try parse(wire.Peer, a, try rpc(viewer, a, "tailnet.pair", wire.PairParams{ .mode = mode, .code = all.code }));
    try t.expect(!reader.control and !reader.approve and reader.thread_id.len == 0);
    try t.expectError(error.Forbidden, rpc(viewer, a, "tailnet.enqueue", .{ .peer_id = reader.peer_id, .thread_id = "one", .command_id = "viewer", .text = "cannot write" }));
    try t.expectError(error.Forbidden, invoke(viewer, a, reader.peer_id, "tailnet.outbox", "", .{}));
    const listing = try parse(wire.Snapshot, a, try invoke(viewer, a, reader.peer_id, "sync", "", .{}));
    try t.expectEqual(2, listing.Threads.len);
    try t.expectEqual(0, listing.Timeline.len);
    const missing = try parse(wire.Receipt, a, try invoke(viewer, a, reader.peer_id, "command.receipt", "", .{ .CommandID = "phone-1" }));
    try t.expectEqualStrings("missing", missing.state);
    try t.expectError(error.Forbidden, invoke(viewer, a, reader.peer_id, "run.send", "phone-1", .{ .ThreadID = "one", .Text = "remote message" }));
}

fn pairClient(a: A, host: *Daemon, client: *Daemon, host_id: Str, name: Str, control: bool) !wire.Peer {
    _ = try rpc(client, a, "tailnet.config", .{ .mode = "embedded", .enabled = true, .hostname = name, .direct = false });
    const remote = try awaitOnline(client, a, host_id);
    const target = remote.networks[1].local_id;
    _ = try awaitOnline(host, a, target);
    const invitation = try parse(wire.Invite, a, try rpc(host, a, "tailnet.invite", .{
        .mode = "embedded",
        .device_id = target,
        .thread_id = "one",
        .control = control,
    }));
    return parse(wire.Peer, a, try rpc(client, a, "tailnet.pair", wire.PairParams{ .mode = .embedded, .code = invitation.code }));
}

fn follow(d: *Daemon, a: A, before: wire.Snapshot) !wire.Snapshot {
    const cursor = wire.SyncParams{
        .ThreadID = before.ThreadID,
        .CursorThreadID = before.ThreadID,
        .CursorNodeID = before.NodeID,
        .CursorPeerID = before.PeerID,
        .Cursor = before.CutoffSeq,
        .WaitMillis = 3200,
    };
    return parse(wire.Snapshot, a, try invoke(d, a, before.PeerID, "sync", "", cursor));
}

test "tailnet one writer and one reader concurrently follow a single host without sharing cursors or authority" {
    if (@import("test_options").tailnet_lab.len == 0) return error.SkipZigTest;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var dirs = [_]std.testing.TmpDir{ t.tmpDir(.{}), t.tmpDir(.{}), t.tmpDir(.{}) };
    defer for (&dirs) |*dir| dir.cleanup();
    const path = try dirs[0].dir.realPathFileAlloc(t.io, ".", a);
    const host = try newDaemon(path);
    defer host.deinit();
    const writer = try newDaemon(try dirs[1].dir.realPathFileAlloc(t.io, ".", a));
    defer writer.deinit();
    const reader = try newDaemon(try dirs[2].dir.realPathFileAlloc(t.io, ".", a));
    defer reader.deinit();
    try seed(host, a, path);
    _ = try rpc(host, a, "tailnet.config", .{ .mode = "embedded", .enabled = true, .hostname = "owner", .direct = false });
    const home = try awaitOnline(host, a, "");
    const owner = home.networks[1].local_id;
    const write = try pairClient(a, host, writer, owner, "laptop", true);
    const read = try pairClient(a, host, reader, owner, "tablet", false);
    try t.expect(!std.mem.eql(u8, write.peer_id, read.peer_id));
    const first = try parse(wire.Snapshot, a, try invoke(writer, a, write.peer_id, "sync", "", .{}));
    const second = try parse(wire.Snapshot, a, try invoke(reader, a, read.peer_id, "sync", "", .{}));
    const body = wire.RunParams{ .ThreadID = "one", .Text = "sent from writer" };
    try t.expectError(error.Forbidden, invoke(reader, a, read.peer_id, "run.send", "same-id", body));
    var writer_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer writer_arena.deinit();
    var reader_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer reader_arena.deinit();
    var pending_w = try t.io.concurrent(follow, .{ writer, writer_arena.allocator(), first });
    defer _ = pending_w.cancel(t.io) catch {};
    var pending_r = try t.io.concurrent(follow, .{ reader, reader_arena.allocator(), second });
    defer _ = pending_r.cancel(t.io) catch {};
    try std.Io.sleep(t.io, .fromMilliseconds(130), .awake);
    const accepted = try parse(wire.Receipt, a, try invoke(writer, a, write.peer_id, "run.send", "same-id", body));
    const w = try pending_w.await(t.io);
    const r = try pending_r.await(t.io);
    for ([_]wire.Snapshot{ w, r }) |snap| {
        try t.expect(!snap.Unchanged and snap.CutoffSeq > first.CutoffSeq);
        try t.expectEqualStrings("one", snap.ThreadID);
        const found = for (snap.Timeline) |msg| {
            if (std.mem.eql(u8, msg.Text, body.Text)) break true;
        } else false;
        try t.expect(found);
    }
    try t.expectEqualStrings(write.peer_id, w.PeerID);
    try t.expectEqualStrings(read.peer_id, r.PeerID);
    try t.expectEqualStrings("accepted", accepted.state);
    const hidden = try parse(wire.Receipt, a, try invoke(reader, a, read.peer_id, "command.receipt", "", .{ .CommandID = "same-id" }));
    try t.expectEqualStrings("missing", hidden.state);
    // Cursor from another pairing forces a full snapshot even at the same cutoff.
    const crossed = try parse(wire.Snapshot, a, try invoke(reader, a, read.peer_id, "sync", "", wire.SyncParams{
        .ThreadID = "one",
        .CursorNodeID = w.NodeID,
        .CursorThreadID = "one",
        .Cursor = w.CutoffSeq,
        .CursorPeerID = write.peer_id,
    }));
    try t.expect(!crossed.Unchanged and !crossed.TimelineDelta);
    _ = try rpc(host, a, "tailnet.revoke", .{ .peer_id = write.peer_id });
    const after = try parse(wire.Snapshot, a, try invoke(reader, a, read.peer_id, "snapshot", "", .{}));
    try t.expectEqualStrings(read.peer_id, after.PeerID);
    try t.expect(after.Timeline.len >= 2);
}

test "tailnet approval binds the reviewed permission to the pending card and cannot answer host-only questions" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "test", "test", "");
    defer d.deinit();
    const subs = try @import("../core/router.zig").Subsystems.init(t.allocator, "test", ":memory:", "", &d.store);
    defer subs.deinit();
    subs.attach(d);
    try seed(d, a, "/tmp");
    var auth = gateway.Access{ .host = "local", .peer_id = "reviewer", .thread_id = "one", .control = false, .approve = false };
    const gate = &@import("../runtime/warm_pool.zig").runtime_asks;
    const ga = std.heap.page_allocator;
    const id = "a100112233445566";
    try gate.open(ga, id);
    defer _ = gate.remove(ga, id);
    const card = wire.Approval{
        .ID = id,
        .ThreadID = "one",
        .RunID = "running",
        .State = "pending",
        .Method = "item/commandExecution/requestApproval",
        .Summary = "{\"command\":\"echo remote-review\"}",
        .Digest = "first-version",
    };
    const running = try json(a, wire.Run{ .ID = card.RunID, .ThreadID = card.ThreadID, .State = "running" });
    try d.store.upsertRun(card.RunID, card.ThreadID, "running", 1, running, running);
    try d.store.upsertApproval(id, card.RunID, "pending", try json(a, card));
    const hidden = try gateway.dispatch(d, a, auth, "snapshot", "", "{}");
    try t.expect(std.mem.indexOf(u8, hidden, "remote-review") == null);
    auth.approve = true;
    const visible = try parse(wire.Snapshot, a, try gateway.dispatch(d, a, auth, "snapshot", "", "{}"));
    try t.expectEqual(1, visible.Approvals.len);
    try t.expect(visible.Approvals[0].Reviewable);
    try t.expectEqualStrings(card.Summary, visible.Approvals[0].Summary);
    var action = wire.Decision{ .ID = id, .ThreadID = "one", .Digest = "outdated", .Decision = "allow_once" };
    try t.expectError(error.Conflict, gateway.dispatch(d, a, auth, "approval.decide", "check", try json(a, action)));
    action.Digest = card.Digest;
    for ([_]Str{ "item/tool/requestUserInput", "computer.foreground" }) |method| {
        var restricted = card;
        restricted.Method = method;
        try d.store.upsertApproval(id, card.RunID, "pending", try json(a, restricted));
        try t.expectError(error.Forbidden, gateway.dispatch(d, a, auth, "approval.decide", "check", try json(a, action)));
    }
    try d.store.upsertApproval(id, card.RunID, "pending", try json(a, card));
    const params = try json(a, action);
    const result = try gateway.dispatch(d, a, auth, "approval.decide", "check", params);
    try t.expectEqualStrings("applied", (try parse(wire.Receipt, a, result)).state);
    const actual = gate.take(ga, id, 0) orelse return error.DecisionNotDelivered;
    defer ga.free(actual);
    try t.expectEqualStrings("allow_once", actual);
    try t.expectEqualStrings(result, try gateway.dispatch(d, a, auth, "approval.decide", "check", params));
    d.draining.store(true, .release);
    auth.control = true;
    try t.expectError(error.DaemonRestarting, gateway.dispatch(d, a, auth, "run.send", "draining", "{\"ThreadID\":\"one\",\"Text\":\"wait\"}"));
}

test "tailnet local outbox serializes per thread, verifies on restart, expires safely and binds to the original route" {
    const Vault = @import("state.zig");
    const Box = @import("outbox.zig");
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "test", "test", "");
    defer d.deinit();
    var grants = [_]Vault.Grant{.{
        .peer = .{ .peer_id = "p", .outgoing = true, .control = true, .device_id = "host", .node_id = "server" },
        .local_id = "sender",
        .key = "",
        .port = 5000,
    }};
    var data = Vault.Data{ .node_id = "local", .system = .{ .enabled = true }, .grants = &grants };
    var box = Box{ .daemon = d };
    var p = wire.EnqueueParams{ .peer_id = "p", .thread_id = "one", .command_id = "m1", .text = "first" };
    const saved = try box.enqueue(a, data, p, 100);
    try t.expect(saved.cancelable());
    try t.expectEqual(100, (try box.enqueue(a, data, p, 101)).created_ms);
    p.text = "different";
    try t.expectError(error.CommandConflict, box.enqueue(a, data, p, 102));
    p.command_id = "m2";
    _ = try box.enqueue(a, data, p, 103);
    p.command_id = "m3";
    p.thread_id = "two";
    _ = try box.enqueue(a, data, p, 104);
    var wake: ?i64 = null;
    const first = (try box.take(a, data, 105, &wake)).?;
    try t.expectEqualStrings("m1", first.record.item.command_id);
    try t.expect(!first.check);
    const query = wire.OutboxParams{ .peer_id = "p", .thread_id = "one" };
    var cancel = query;
    cancel.action = .cancel;
    cancel.command_id = "m1";
    try t.expectError(error.DeliveryChanged, box.list(a, data, cancel, 105));
    try box.finish(first, .{ .retry = "NotConnected" }, 105);
    const third = (try box.take(a, data, 106, &wake)).?;
    try t.expectEqualStrings("m3", third.record.item.command_id);
    try box.finish(third, .{ .accepted = "r3" }, 107);
    try t.expect(try box.take(a, data, 108, &wake) == null);
    try t.expect(wake.? >= 605 and wake.? < 730);
    const redispatched = (try box.take(a, data, wake.?, &wake)).?;
    try t.expectEqualStrings("m1", redispatched.record.item.command_id);
    try t.expect(try box.take(a, data, 1000, &wake) == null);
    // Simulate death between the network write and persisting its receipt.
    box = .{ .daemon = d };
    const recovery = (try box.take(a, data, 1001, &wake)).?;
    try t.expect(recovery.check and recovery.record.item.uncertain);
    try t.expectEqualStrings("m1", recovery.record.item.command_id);
    grants[0].local_id = "new-account";
    try t.expectError(error.WrongTarget, Box.allowed(a, data, recovery));
    grants[0].local_id = "sender";
    try box.finish(recovery, .{ .retry = "NotDelivered" }, 1001);
    try t.expectError(error.DeliveryChanged, box.list(a, data, cancel, 1002));
    var retry = cancel;
    retry.action = .retry;
    _ = try box.list(a, data, retry, 1003);
    const same_id = (try box.take(a, data, 1004, &wake)).?;
    try t.expect(!same_id.check);
    try t.expectEqualStrings("m1", same_id.record.item.command_id);
    try box.finish(same_id, .{ .verify = "DeliveryUnknown" }, 1004);
    const check = (try box.take(a, data, 50000, &wake)).?;
    try t.expect(check.check);
    try box.finish(check, .{ .accepted = "r1" }, 50000);
    const after = try box.list(a, data, query, 50001);
    try t.expectEqual(2, after.items.len);
    try t.expectEqual(.accepted, after.items[0].state);
    try t.expectEqualStrings("", after.items[0].text);
    try t.expectEqual(3, after.items[0].attempts);
    try t.expect(after.items[1].cancelable());
    cancel.command_id = "m2";
    try t.expectEqual(1, (try box.list(a, data, cancel, 50002)).items.len);
    try t.expect(try box.take(a, data, 50002, &wake) == null);
    p.thread_id = "one";
    p.command_id = "m4";
    const expiring = try box.enqueue(a, data, p, 50003);
    p.command_id = "m5";
    _ = try box.enqueue(a, data, p, 50003);
    try box.finish((try box.take(a, data, 50003, &wake)).?, .{ .verify = "DeliveryUnknown" }, 50004);
    data.system.enabled = false;
    try t.expect(try box.take(a, data, 300000, &wake) == null);
    try t.expectError(error.Offline, box.enqueue(a, data, p, 50005));
    const ended = try box.list(a, data, query, expiring.expires_ms);
    try t.expectEqual(.unknown, ended.items[1].state);
    try t.expectEqual(.expired, ended.items[2].state);
    try t.expectEqualStrings("different", ended.items[2].text);
    try t.expectError(error.DeliveryChanged, box.list(a, data, .{ .peer_id = "p", .thread_id = "one", .command_id = "m5", .action = .retry }, expiring.expires_ms));
    try box.purge("p");
    try t.expectEqual(0, (try box.list(a, data, query, expiring.expires_ms)).items.len);
}

fn waitForDelivery(d: *Daemon, a: A, id: Str, cmd: Str, state: wire.Delivery.State) !wire.Delivery {
    for (0..320) |_| {
        var temp = std.heap.ArenaAllocator.init(t.allocator);
        defer temp.deinit();
        const body = try rpc(d, temp.allocator(), "tailnet.outbox", wire.OutboxParams{ .peer_id = id, .thread_id = "one", .command_id = cmd });
        const box = try parse(wire.Outbox, temp.allocator(), body);
        if (box.items.len == 1 and box.items[0].state == state and box.items[0].attempts > 0)
            return (try parse(wire.Outbox, a, try a.dupe(u8, body))).items[0];
        try std.Io.sleep(t.io, .fromMilliseconds(25), .awake);
    }
    return error.DeliveryTimeout;
}

test "tailnet loopback offline send survives viewer restart and a lost acknowledgement without duplicating host runs" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    const left_dir = try left.dir.realPathFileAlloc(t.io, ".", a);
    const right_dir = try right.dir.realPathFileAlloc(t.io, ".", a);
    const host = try pairedDaemon(left_dir, hostMap);
    defer host.deinit();
    try seed(host, a, left_dir);
    try configure(host, a, .system, true);
    _ = try awaitNetwork(.system, host, a, "system-viewer");
    const invite = try parse(wire.Invite, a, try rpc(host, a, "tailnet.invite", .{ .mode = "system", .device_id = "system-viewer", .thread_id = "one", .control = true }));
    const id = invite.peer_id;
    var first = wire.EnqueueParams{ .peer_id = id, .thread_id = "one", .command_id = "offline-a", .text = "first offline message" };
    const second = wire.EnqueueParams{ .peer_id = id, .thread_id = "one", .command_id = "offline-b", .text = "second offline message" };
    {
        const viewer = try pairedDaemon(right_dir, viewerMap);
        defer viewer.deinit();
        try configure(viewer, a, .system, false);
        _ = try awaitNetwork(.system, viewer, a, "system-host");
        _ = try rpc(viewer, a, "tailnet.pair", wire.PairParams{ .mode = .system, .code = invite.code });
        const m = viewer.tailnet_mgr.?;
        m.mu.lockUncancelable(m.io);
        m.lab.offline = true;
        m.mu.unlock(m.io);
        first.thread_id = "two";
        try t.expectError(error.Forbidden, rpc(viewer, a, "tailnet.enqueue", first));
        first.thread_id = "one";
        try t.expectEqual(.queued, (try parse(wire.Delivery, a, try rpc(viewer, a, "tailnet.enqueue", first))).state);
        _ = try rpc(viewer, a, "tailnet.enqueue", second);
        const queued = try waitForDelivery(viewer, a, id, first.command_id, .queued);
        try t.expect(queued.cancelable());
        try t.expectEqualStrings("NotConnected", queued.detail);
        try t.expectError(error.NotConnected, invoke(viewer, a, id, "sync", "", .{ .ThreadID = "one" }));
    }
    // A new message arrived on the host while the viewer was offline.
    const repeated: [64000]u8 = @splat('a');
    try entry(host, a, 2, &repeated);
    const restored = try Daemon.init(t.allocator, right_dir, "test", "test", "");
    defer restored.deinit();
    restored.turn_runner_hook = testTurn;
    const m = restored.tailnet_mgr.?;
    m.lab = .{ .system = viewerMap, .lost_ack = true };
    m.startConfigured();
    _ = try awaitNetwork(.system, restored, a, "system-host");
    const unknown = try waitForDelivery(restored, a, id, first.command_id, .confirming);
    try t.expect(unknown.uncertain and !unknown.cancelable());
    try t.expectError(error.DeliveryChanged, rpc(restored, a, "tailnet.outbox", wire.OutboxParams{ .peer_id = id, .thread_id = "one", .command_id = first.command_id, .action = .cancel }));
    const read = try parse(wire.Snapshot, a, try invoke(restored, a, id, "sync", "", .{ .ThreadID = "one" }));
    try t.expectEqual(1, read.Runs.len);
    try t.expectEqualStrings(&repeated, read.Timeline[1].Text);
    const one = try waitForDelivery(restored, a, id, first.command_id, .accepted);
    try t.expectEqual(unknown.attempts, one.attempts);
    try t.expectEqualStrings(read.Runs[0].ID, one.run_id);
    const two = try waitForDelivery(restored, a, id, second.command_id, .accepted);
    try t.expect(!std.mem.eql(u8, one.run_id, two.run_id));
    const replay = try parse(wire.Delivery, a, try rpc(restored, a, "tailnet.enqueue", first));
    try t.expectEqualStrings(one.run_id, replay.run_id);
    const final = try parse(wire.Snapshot, a, try invoke(restored, a, id, "sync", "", .{ .ThreadID = "one" }));
    try t.expectEqual(2, final.Runs.len);
    _ = try rpc(restored, a, "tailnet.revoke", .{ .peer_id = id });
    try t.expectError(error.Unpaired, rpc(restored, a, "tailnet.outbox", wire.OutboxParams{ .peer_id = id, .thread_id = "one" }));
}

test "tailnet growing UTF-8 output reuses only matching state and message prefixes" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "test", "test", "");
    defer d.deinit();
    try seed(d, a, "/tmp");
    const auth = gateway.Access{ .host = "host", .peer_id = "reader", .thread_id = "one", .control = true, .approve = false };
    const body: [65536]u8 = @splat('a');
    const prefix = try std.mem.concat(a, u8, &.{ &body, "缓存" });
    try entry(d, a, 1, prefix);
    const first = try parse(wire.Snapshot, a, try gateway.dispatch(d, a, auth, "sync", "", "{}"));
    try t.expectEqual(64, first.StateID.len);
    const digest = wire.TextPrefix.digest(prefix);
    const tail = wire.TextPrefix{ .ID = first.Timeline[0].ID, .Bytes = @intCast(prefix.len), .SHA256 = &digest };
    const cursor = wire.SyncParams{ .ThreadID = "one", .CursorNodeID = "host", .CursorPeerID = "reader", .CursorThreadID = "one", .Cursor = first.CutoffSeq, .Reuse = .{ .StateID = first.StateID, .Tail = tail } };
    const grown = try std.mem.concat(a, u8, &.{ prefix, "已更新" });
    try entry(d, a, 1, grown);
    const compact = try gateway.dispatch(d, a, auth, "sync", "", try json(a, cursor));
    const result = try parse(wire.Snapshot, a, compact);
    try t.expect(result.SameState and result.Threads.len == 0 and result.Projects.len == 0);
    try t.expect(result.AppendTo.?.matches(first.Timeline[0]));
    try t.expectEqualStrings("已更新", result.Timeline[0].Text);
    try t.expect(compact.len < 1024);
    var legacy = cursor;
    legacy.Reuse = null;
    const unchanged_protocol = try gateway.dispatch(d, a, auth, "sync", "", try json(a, legacy));
    const full = try parse(wire.Snapshot, a, unchanged_protocol);
    try t.expect(!full.SameState and full.AppendTo == null and full.Threads.len == 1);
    try t.expectEqualStrings(grown, full.Timeline[0].Text);
    try t.expect(unchanged_protocol.len > 65536);
    var stale = cursor;
    stale.Reuse.?.StateID = "wrong-state";
    stale.Reuse.?.Tail.?.SHA256 = "wrong-prefix";
    const fallback = try parse(wire.Snapshot, a, try gateway.dispatch(d, a, auth, "sync", "", try json(a, stale)));
    try t.expect(!fallback.SameState and fallback.AppendTo == null and fallback.Projects.len == 1);
    try t.expectEqualStrings(grown, fallback.Timeline[0].Text);
    var cut = tail;
    cut.Bytes -= 1;
    const half_char = wire.TextPrefix.digest(prefix[0..cut.Bytes]);
    cut.SHA256 = &half_char;
    try t.expect(!cut.matches(first.Timeline[0]));
    try entry(d, a, 1, "改写");
    const edit = try parse(wire.Snapshot, a, try gateway.dispatch(d, a, auth, "sync", "", try json(a, cursor)));
    try t.expect(edit.AppendTo == null);
    try t.expectEqualStrings("改写", edit.Timeline[0].Text);
    const baseline = try parse(wire.Snapshot, a, try gateway.dispatch(d, a, auth, "snapshot", "", try json(a, cursor)));
    try t.expect(!baseline.SameState and !baseline.TimelineDelta and baseline.Threads.len == 1);
}

test "tailnet a stalled peer leaves a sender for a different host and verified reads wake only the matching grant" {
    const Vault = @import("state.zig");
    const Box = @import("outbox.zig");
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "test", "test", "");
    defer d.deinit();
    var grants = [_]Vault.Grant{
        .{ .peer = .{ .peer_id = "p", .outgoing = true, .control = true, .device_id = "host1", .node_id = "server1" }, .local_id = "sender", .key = "", .port = 5000 },
        .{ .peer = .{ .peer_id = "q", .outgoing = true, .control = true, .device_id = "host2", .node_id = "server2" }, .local_id = "sender", .key = "", .port = 5000 },
    };
    const data = Vault.Data{ .node_id = "local", .system = .{ .enabled = true }, .grants = &grants };
    var box = Box{ .daemon = d };
    _ = try box.enqueue(a, data, .{ .peer_id = "p", .thread_id = "one", .command_id = "m1", .text = "slow" }, 1);
    _ = try box.enqueue(a, data, .{ .peer_id = "p", .thread_id = "two", .command_id = "m2", .text = "also slow" }, 2);
    _ = try box.enqueue(a, data, .{ .peer_id = "q", .thread_id = "one", .command_id = "m3", .text = "other host" }, 3);
    var wake: ?i64 = null;
    const first = (try box.take(a, data, 4, &wake)).?;
    const other = (try box.take(a, data, 4, &wake)).?;
    try t.expectEqualStrings("m1", first.record.item.command_id);
    try t.expectEqualStrings("m3", other.record.item.command_id);
    try t.expect(try box.take(a, data, 5, &wake) == null);
    try box.finish(other, .{ .verify = "DeliveryUnknown" }, 7);
    try box.finish(first, .{ .retry = "NotConnected" }, 8);
    const second = (try box.take(a, data, 9, &wake)).?;
    try t.expectEqualStrings("m2", second.record.item.command_id);
    try box.finish(second, .{ .retry = "NotConnected" }, 10);
    try t.expect(!try box.reachable("unrelated", 11));
    try t.expect(try box.take(a, data, 12, &wake) == null);
    try t.expect(try box.reachable("q", 13));
    const check = (try box.take(a, data, 14, &wake)).?;
    try t.expect(check.check);
    try t.expectEqualStrings("m3", check.record.item.command_id);
    try t.expect(try box.take(a, data, 15, &wake) == null);
    try t.expect(try box.reachable("p", 16));
    const resumed = (try box.take(a, data, 17, &wake)).?;
    try t.expectEqualStrings("m1", resumed.record.item.command_id);
    try t.expect(!resumed.check);
    try t.expect(!try box.reachable("p", 18));
}

fn waitForMatch(d: *Daemon, a: A, comptime mode: wire.Mode, state: enum { found, waiting, denied, paired, cleared }) !wire.Status {
    for (0..180) |_| {
        var temp = std.heap.ArenaAllocator.init(t.allocator);
        defer temp.deinit();
        const bytes = try rpc(d, temp.allocator(), "tailnet.status", wire.StatusParams{ .discover = true });
        const st = try parse(wire.Status, temp.allocator(), bytes);
        const devices = st.networks[@backingInt(mode)].peers;
        try t.expect(std.mem.indexOf(u8, bytes, "\"key\"") == null);
        const ready = switch (state) {
            .cleared => st.matches.len == 0,
            .found => devices.len == 1 and devices[0].node_id.len == 32,
            .waiting => st.matches.len == 1 and !st.matches[0].denied,
            .denied => st.matches.len == 1 and st.matches[0].denied,
            .paired => st.peers.len == 1 and st.peers[0].outgoing and !st.peers[0].pending,
        };
        if (ready) return parse(wire.Status, a, try a.dupe(u8, bytes));
        try std.Io.sleep(t.io, .fromMilliseconds(35), .awake);
    }
    return error.MatchTimeout;
}

fn automatic(comptime mode: wire.Mode) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    const dir = try left.dir.realPathFileAlloc(t.io, ".", a);
    const host = try pairedDaemon(dir, if (mode == .system) hostMap else null);
    defer host.deinit();
    const client = try pairedDaemon(try right.dir.realPathFileAlloc(t.io, ".", a), if (mode == .system) viewerMap else null);
    defer client.deinit();
    try seed(host, a, dir);
    const port = try loopPort();
    const other = try loopPort();
    host.tailnet_mgr.?.lab.service_port = other;
    client.tailnet_mgr.?.lab.service_port = port;
    _ = try rpc(host, a, "tailnet.config", wire.Config{ .mode = mode, .enabled = true, .port = port });
    _ = try rpc(client, a, "tailnet.config", wire.Config{ .mode = mode, .enabled = true, .port = other });
    const st = try waitForMatch(client, a, mode, .found);
    const dev = st.networks[@backingInt(mode)].peers[0];
    try t.expect(!std.mem.eql(u8, dev.node_id, st.node_id));
    const request = wire.MatchParams{ .mode = mode, .device_id = dev.id, .node_id = dev.node_id };
    const outgoing = try parse(wire.Status, a, try rpc(client, a, "tailnet.match", request));
    const pending = try waitForMatch(host, a, mode, .waiting);
    try t.expectEqual(0, pending.peers.len);
    try t.expectEqual(0, outgoing.peers.len);
    try t.expectEqual(1, outgoing.matches.len);
    const incoming = pending.matches[0];
    try t.expect(!incoming.outgoing and outgoing.matches[0].outgoing);
    try t.expectEqualStrings(incoming.verification, outgoing.matches[0].verification);
    try t.expectError(error.Unpaired, invoke(client, a, incoming.request_id, "sync", "", .{}));
    var decision = wire.MatchParams{ .mode = mode, .device_id = incoming.device_id, .node_id = incoming.node_id, .request_id = "wrong", .action = .allow };
    try t.expectError(error.WrongTarget, rpc(host, a, "tailnet.match", decision));
    decision.request_id = incoming.request_id;
    if (mode == .system) {
        decision.action = .deny;
        _ = try rpc(host, a, "tailnet.match", decision);
        const denied = try waitForMatch(client, a, mode, .denied);
        try t.expectEqual(0, denied.peers.len);
        const retry = try parse(wire.Status, a, try rpc(client, a, "tailnet.match", request));
        _ = try waitForMatch(host, a, mode, .waiting);
        var cancel = request;
        cancel.action = .cancel;
        cancel.request_id = retry.matches[0].request_id;
        _ = try rpc(client, a, "tailnet.match", cancel);
        _ = try waitForMatch(host, a, mode, .cleared);
        _ = try rpc(client, a, "tailnet.match", request);
        const fresh = try waitForMatch(host, a, mode, .waiting);
        decision.action = .allow;
        try t.expectError(error.WrongTarget, rpc(host, a, "tailnet.match", decision));
        decision.request_id = fresh.matches[0].request_id;
    }
    _ = try rpc(host, a, "tailnet.match", decision);
    const paired = try waitForMatch(client, a, mode, .paired);
    const grant = paired.peers[0];
    try t.expect(grant.control and !grant.approve and grant.thread_id.len == 0);
    try t.expectEqualStrings(dev.node_id, grant.node_id);
    const snap = try parse(wire.Snapshot, a, try invoke(client, a, grant.peer_id, "sync", "", .{}));
    try t.expectEqual(2, snap.Threads.len);
    if (mode == .lan) {
        // Restart discovery with new ephemeral keys. Existing permission
        // remains tied to the two durable identities and requires no prompt.
        _ = try rpc(client, a, "tailnet.config", wire.Config{ .mode = mode, .enabled = false });
        _ = try rpc(client, a, "tailnet.config", wire.Config{ .mode = mode, .enabled = true });
        const resumed = try waitForMatch(client, a, mode, .found);
        try t.expectEqual(0, resumed.matches.len);
        try t.expectEqualStrings(grant.peer_id, resumed.peers[0].peer_id);
    }
    const creation = wire.CreateParams{ .ProjectID = "p", .Text = "First message" };
    const created = try parse(wire.Receipt, a, try invoke(client, a, grant.peer_id, "thread.create", "new-session", creation));
    try t.expectEqualStrings("accepted", created.state);
    try t.expect(created.thread_id.len != 0);
    const again = try parse(wire.Receipt, a, try invoke(client, a, grant.peer_id, "thread.create", "new-session", creation));
    try t.expectEqualStrings(created.thread_id, again.thread_id);
    try t.expectError(error.CommandConflict, invoke(client, a, grant.peer_id, "thread.create", "new-session", .{ .ProjectID = "other", .Text = "x" }));
    const catalog = try parse(wire.Snapshot, a, try invoke(client, a, grant.peer_id, "snapshot", "", .{}));
    try t.expectEqual(3, catalog.Threads.len);
    const first = try parse(wire.Snapshot, a, try invoke(client, a, grant.peer_id, "sync", "", .{ .ThreadID = created.thread_id }));
    try t.expectEqual(1, first.Runs.len);
    try t.expectEqualStrings(created.run_id, first.Runs[0].ID);
    const turn = try parse(wire.Receipt, a, try invoke(client, a, grant.peer_id, "run.send", "match-send", .{ .ThreadID = "one", .Text = "remote" }));
    try t.expectEqualStrings("accepted", turn.state);
    // The workbench normally sends via the local durable outbox.
    const send = wire.EnqueueParams{ .peer_id = grant.peer_id, .thread_id = "one", .command_id = "match-outbox", .text = "from sidebar" };
    _ = try rpc(client, a, "tailnet.enqueue", send);
    const delivery = try waitForDelivery(client, a, grant.peer_id, send.command_id, .accepted);
    try t.expect(delivery.run_id.len != 0);
    const after = try parse(wire.Snapshot, a, try invoke(client, a, grant.peer_id, "sync", "", .{ .ThreadID = "one" }));
    try t.expectEqual(2, after.Runs.len);
    _ = try rpc(host, a, "tailnet.revoke", wire.RevokeParams{ .peer_id = grant.peer_id });
    try t.expectError(error.InvitationExpired, rpc(host, a, "tailnet.match", decision));
}

test "tailnet LAN discovery requires matching confirmation before opening and controlling the host" {
    try automatic(.lan);
}

test "tailnet Tailscale discovery supports denial, cancellation, retry and remote control" {
    try automatic(.system);
}
