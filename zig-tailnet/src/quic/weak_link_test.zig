//! A simulated clock keeps this test independent of Wi-Fi and scheduler load.
//! Both directions use real QUIC packets. The link changes only their
//! delivery order, timing and multiplicity, never their contents.
const std = @import("std");
const t = std.testing;
const Session = @import("session.zig");
const ms = std.time.ns_per_ms;
const Packet = struct {
    at: u64,
    serial: u64,
    bytes: [Session.mtu]u8 = undefined,
    len: usize,
};

const Link = struct {
    pending: std.ArrayList(Packet) = .empty,
    serial: u64 = 0,
    highest: u64 = 0,
    lost: usize = 0,
    reordered: usize = 0,
    duplicates: usize = 0,
    outage: usize = 0,

    fn add(l: *Link, at: u64, packet: []const u8) !void {
        const slot = try l.pending.addOne(t.allocator);
        slot.* = .{ .at = at, .serial = l.serial, .len = packet.len };
        @memcpy(slot.bytes[0..packet.len], packet);
    }

    fn transfer(l: *Link, from: *Session, to: *Session, now: u64) !void {
        var buf: [Session.mtu]u8 = undefined;
        // At most one fresh datagram every 5ms, 40–125ms one-way delay.
        const datagram = try from.send(&buf, now);
        if (datagram.len != 0) {
            l.serial += 1;
            if (now >= 1100 * ms and now < 2250 * ms) {
                l.outage += 1;
            } else if (l.serial % 13 == 0) {
                l.lost += 1;
            } else {
                try l.add(now + (40 + (l.serial * 31) % 86) * ms, datagram);
                if (l.serial % 19 == 0) {
                    try l.add(now + 145 * ms, datagram);
                    l.duplicates += 1;
                }
            }
        }
        var i: usize = 0;
        while (i < l.pending.items.len) {
            const packet = &l.pending.items[i];
            if (packet.at > now) {
                i += 1;
                continue;
            }
            if (l.highest > packet.serial) l.reordered += 1;
            l.highest = @max(l.highest, packet.serial);
            try to.receive(packet.bytes[0..packet.len], now);
            _ = l.pending.swapRemove(i);
        }
    }
};

fn consume(s: *Session, lane: Session.Lane, expected: []const u8, pos: *usize) !void {
    while (true) {
        const data = s.readableOn(lane);
        if (data.len == 0) return;
        try t.expect(pos.* + data.len <= expected.len);
        try t.expectEqualSlices(u8, expected[pos.*..][0..data.len], data);
        pos.* += data.len;
        try s.consumeOn(lane, data.len);
    }
}

test "bidirectional messages and history survive jitter, duplicates, packet loss and a blacked-out link" {
    const key: [32]u8 = @splat(13);
    const client = try Session.create(t.allocator, t.io, key, null, 0);
    defer client.destroy(t.allocator);
    const server = try Session.create(t.allocator, t.io, key, client.initial, 0);
    defer server.destroy(t.allocator);
    const history = try t.allocator.alloc(u8, 384 << 10);
    defer t.allocator.free(history);
    for (history, 0..) |*b, i| b.* = @truncate(i * 73 + i / 677);
    const text = history[7 .. 7 + (36 << 10)];
    const reply = "accepted";
    var up: Link = .{};
    defer up.pending.deinit(t.allocator);
    var down: Link = .{ .serial = 5 };
    defer down.pending.deinit(t.allocator);
    var text_sent: usize = 0;
    var text_got: usize = 0;
    var data_sent: usize = 0;
    var data_got: usize = 0;
    var ack_sent: usize = 0;
    var ack_got: usize = 0;
    var requested: usize = 0;
    var request_read: usize = 0;
    var receipt_first = false;
    // Exercise the daemon's real limits. Progress counts only while
    // bytes from this request are being delivered on the proper stream.
    var last_history: u64 = 0;
    var last_upload: u64 = 0;
    var receipt_at: u64 = 0;
    for (1..24_001) |i| {
        const now = i * (5 * ms);
        const received = data_got;
        const confirmed = client.acknowledged(.command);
        try client.tick(now);
        try server.tick(now);
        if (requested == 0) requested = try client.writeOn(.bulk, "s");
        if (text_sent < text.len) text_sent += try client.write(text[text_sent..]);
        try up.transfer(client, server, now);
        try consume(server, .bulk, "s", &request_read);
        try consume(server, .command, text, &text_got);
        if (text_got == text.len and ack_sent != reply.len) ack_sent += try server.write(reply[ack_sent..]);
        if (request_read != 0 and data_sent < history.len) data_sent += try server.writeOn(.bulk, history[data_sent..]);
        try down.transfer(server, client, now);
        try consume(client, .command, reply, &ack_got);
        try consume(client, .bulk, history, &data_got);
        if (ack_got == reply.len and receipt_at == 0) {
            receipt_at = now;
            receipt_first = data_got < history.len;
        }
        try t.expect(now - last_history <= 12_000 * ms);
        if (data_got > received) last_history = now;
        if (receipt_at == 0) {
            try t.expect(now - last_upload <= 10_000 * ms);
            if (client.acknowledged(.command) > confirmed) last_upload = now;
        }
        if (ack_got == reply.len and data_got == history.len) break;
    }
    try t.expect(up.lost > 0 and down.lost > 0);
    try t.expect(up.duplicates > 0 and down.duplicates > 0);
    try t.expect(up.reordered > 0 and down.reordered > 0);
    try t.expect(up.outage + down.outage > 0);
    try t.expectEqual(text.len, text_got);
    try t.expectEqual(reply.len, ack_got);
    try t.expectEqual(history.len, data_got);
    try t.expect(receipt_first);
}
