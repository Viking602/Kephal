//! Independent profiles never access tailscaled's state. Store one machine
//! and one node key per profile. A fresh discovery key is used on each start.
const std = @import("std");
const noise = @import("noise.zig");
const Key = noise.Key;
const Identity = @This();
const Io = std.Io;
const magic = "kts1";
const file_len = 4 + 32 * 3;

machine: Key,
node: Key,
disco: Key,

pub fn generate(io: Io) !Identity {
    return .{ .machine = try noise.secret(io), .node = try noise.secret(io), .disco = try noise.secret(io) };
}

pub fn nodeKey(id: *const Identity) [32]u8 {
    return noise.X.recoverPublicKey(id.node);
}

pub fn nodeText(id: *const Identity) [72]u8 {
    return "nodekey:".* ++ std.fmt.bytesToHex(id.nodeKey(), .lower);
}

pub fn discoText(id: *const Identity) [73]u8 {
    return "discokey:".* ++ std.fmt.bytesToHex(noise.X.recoverPublicKey(id.disco), .lower);
}

pub fn wipe(id: *Identity) void {
    std.crypto.secureZero(u8, std.mem.asBytes(id));
}

/// Bind state to its coordination origin. Corrupt state never causes
/// unprompted re-enrolment or a replacement of the user's existing keys.
pub fn load(io: Io, dir: Io.Dir, origin: []const u8) !Identity {
    const f = try dir.openFile(io, "device.key", .{ .follow_symlinks = false });
    defer f.close(io);
    var bytes: [file_len + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    const n = try f.readPositionalAll(io, &bytes, 0);
    if (n != file_len or !std.mem.eql(u8, bytes[0..4], magic) or
        !std.mem.eql(u8, bytes[4..36], &noise.hash(&.{origin}))) return error.InvalidProfile;
    const machine = bytes[36..68].*;
    const node = bytes[68..100].*;
    if (std.mem.allEqual(u8, &machine, 0) or std.mem.allEqual(u8, &node, 0) or
        std.mem.eql(u8, &machine, &node)) return error.InvalidProfile;
    return .{ .machine = machine, .node = node, .disco = try noise.secret(io) };
}

pub fn loadOrCreate(io: Io, dir: Io.Dir, origin: []const u8) !Identity {
    return load(io, dir, origin) catch |err| switch (err) {
        error.FileNotFound => {
            var id = try generate(io);
            errdefer id.wipe();
            var tmp = try dir.createFileAtomic(io, "device.key", .{
                .replace = false,
                .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
            });
            defer tmp.deinit(io);
            try tmp.file.writeStreamingAll(io, magic);
            try tmp.file.writeStreamingAll(io, &noise.hash(&.{origin}));
            try tmp.file.writeStreamingAll(io, &id.machine);
            try tmp.file.writeStreamingAll(io, &id.node);
            try tmp.file.sync(io);
            try tmp.link(io);
            return id;
        },
        else => return err,
    };
}

test "native keys survive restart, stay bound to the origin, fail closed on corruption" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var before = try loadOrCreate(t.io, tmp.dir, "https://test.example");
    defer before.wipe();
    var after = try loadOrCreate(t.io, tmp.dir, "https://test.example");
    defer after.wipe();
    try t.expectEqual(before.nodeKey(), after.nodeKey());
    try t.expectEqual(before.machine, after.machine);
    try t.expect(!std.mem.eql(u8, &before.disco, &after.disco));
    try t.expectError(error.InvalidProfile, loadOrCreate(t.io, tmp.dir, "https://other.example"));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "device.key", .data = "truncated" });
    try t.expectError(error.InvalidProfile, loadOrCreate(t.io, tmp.dir, "https://test.example"));
}
