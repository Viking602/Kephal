//! AGY writes structured notifications inside transcript JSON strings.
//! Interpret their headers the same way for live tracking, history and cards.
const std = @import("std");
const Str = []const u8;
const trim = std.mem.trim;
const space = " \t\r\n";

pub const Message = struct { sender: Str, content: Str };

pub fn backgroundId(raw: Str) ?Str {
    const marker = "Tool is running as a background task with task id: ";
    const start = (std.mem.indexOf(u8, raw, marker) orelse return null) + marker.len;
    const end = std.mem.indexOfAnyPos(u8, raw, start, "\r\n") orelse raw.len;
    const id = trim(u8, raw[start..end], " \t");
    return if (id.len > 0) id else null;
}

pub fn notifiedId(raw: Str) ?Str {
    const marker = "Task id \"";
    const start = (std.mem.indexOf(u8, raw, marker) orelse return null) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, raw, start, '"') orelse return null;
    return if (end > start) raw[start..end] else null;
}

/// Only command notifications carry progress pings. Child summaries are
/// arbitrary prose and must not be classified using these keywords.
pub fn commandStatus(raw: Str) ?Str {
    if (std.ascii.findIgnoreCase(raw, "still running") != null) return "inProgress";
    if (std.ascii.findIgnoreCase(raw, "failed") != null) return "failed";
    for ([_]Str{ "cancelled", "canceled", "terminated" }) |word| {
        if (std.ascii.findIgnoreCase(raw, word) != null) return "interrupted";
    }
    for ([_]Str{ "finished", "exited", "completed" }) |word| {
        if (std.ascii.findIgnoreCase(raw, word) != null) return "completed";
    }
    return null;
}

pub fn message(raw: Str) ?Message {
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    while (lines.next()) |line| {
        const header = trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, header, "[Message] ")) continue;
        var tokens = std.mem.tokenizeAny(u8, header, " \t");
        var sender: ?Str = null;
        while (tokens.next()) |token| {
            if (std.mem.startsWith(u8, token, "content=")) {
                const start = @intFromPtr(token.ptr) - @intFromPtr(raw.ptr) + "content=".len;
                const end = std.mem.lastIndexOf(u8, raw, "</SYSTEM_MESSAGE>") orelse raw.len;
                if (end < start) return null;
                return .{ .sender = sender orelse return null, .content = trim(u8, raw[start..end], space) };
            }
            if (std.mem.startsWith(u8, token, "sender=")) {
                if (sender != null or token.len == "sender=".len) return null;
                sender = token["sender=".len..];
            }
        }
        return null;
    }
    return null;
}

pub fn stripTimestampHeader(raw: Str) Str {
    var s = raw;
    for ([_]Str{ "Created At: ", "Completed At: " }) |prefix| {
        if (std.mem.startsWith(u8, s, prefix)) {
            const nl = std.mem.indexOfScalar(u8, s, '\n') orelse return "";
            s = s[nl + 1 ..];
        }
    }
    return trim(u8, s, space);
}

/// AGY may wrap the result in timestamps and a fixed acknowledgement.
/// Never search for a JSON example inside ordinary assistant prose.
pub fn spawnBody(raw: Str) ?Str {
    const marker = "Created the following subagent:";
    const output = stripTimestampHeader(trim(u8, raw, space));
    const body = if (std.mem.startsWith(u8, output, marker)) trim(u8, output[marker.len..], space) else output;
    return if (body.len != 0 and body[0] == '{') body else null;
}

pub const Spawn = struct { conversationId: Str, logAbsoluteUri: Str = "" };

/// The caller pairs this result with an invoke_subagent call. Ordinary
/// command output or quoted conversation IDs do not establish ownership.
pub fn spawn(a: std.mem.Allocator, raw: Str) !?std.json.Parsed(Spawn) {
    const body = spawnBody(raw) orelse return null;
    var scanner = std.json.Scanner.initCompleteInput(a, body);
    defer scanner.deinit();
    scanner.skipValue() catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return std.json.parseFromSlice(Spawn, a, body[0..scanner.cursor], .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
}

test "AGY accepts bare and timestamped acknowledgements only at the start of a result" {
    const ack = "{\"conversationId\":\"a1\"}";
    for ([_]Str{
        ack,
        "Created the following subagent: " ++ ack,
        "\r\nCreated At: 10:00\r\nCompleted At: 10:01\r\nCreated the following subagent:\r\n" ++ ack ++ "\nextra",
    }) |raw| {
        const parsed = (try spawn(std.testing.allocator, raw)).?;
        defer parsed.deinit();
        try std.testing.expectEqualStrings("a1", parsed.value.conversationId);
    }
    try std.testing.expect(spawnBody("Example:\nCreated the following subagent:\n" ++ ack) == null);
    try std.testing.expect(spawnBody("Created At: 10:00\nExample " ++ ack) == null);
}
