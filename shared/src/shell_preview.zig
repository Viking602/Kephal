//! Derive the same command label for a folded history row and a live
//! workbench card. All slices borrow the input or the caller's scratch arena.
const std = @import("std");
const A = std.mem.Allocator;

pub const title_prefix = "Shell \u{b7} ";

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn firstLine(s: []const u8) []const u8 {
    const value = trim(s);
    return trim(value[0 .. std.mem.indexOfAny(u8, value, "\r\n") orelse value.len]);
}

pub fn nextWord(rest: *[]const u8) []const u8 {
    const s = trim(rest.*);
    if (s.len == 0) {
        rest.* = "";
        return "";
    }
    const quote = s[0] == '\'' or s[0] == '"';
    const start: usize = @intFromBool(quote);
    const end = if (quote) (std.mem.indexOfScalar(u8, s[1..], s[0]) orelse (s.len - 1)) + 1 else std.mem.indexOfAny(u8, s, " \t\r\n") orelse s.len;
    rest.* = trim(s[@min(end + start, s.len)..]);
    return s[start..end];
}

// Codex quotes a command as one shell word. A single PowerShell script can
// alternate '...' and "..." fragments (including literal quote characters).
// Decode the wrapper only, without expanding variables or evaluating the script.
fn unquoteScript(a: A, raw: []const u8) ![]const u8 {
    if (raw.len < 2 or (raw[0] != '\'' and raw[0] != '"')) return raw;
    const end = raw[raw.len - 1];
    if (end != '\'' and end != '"') return raw;
    const fallback = if (raw[0] == end) raw[1 .. raw.len - 1] else raw;
    if (std.mem.indexOf(u8, raw, "'\"") == null and std.mem.indexOf(u8, raw, "\"'") == null and
        std.mem.indexOf(u8, raw, "\\\"") == null) return fallback;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const quote = raw[i];
        if (quote != '\'' and quote != '"') return fallback;
        i += 1;
        while (i < raw.len and raw[i] != quote) : (i += 1) {
            if (quote == '"' and raw[i] == '\\' and i + 1 < raw.len and
                (raw[i + 1] == '"' or raw[i + 1] == '\\' or raw[i + 1] == '$')) i += 1;
            try out.append(a, raw[i]);
        }
        if (i == raw.len) return fallback;
        i += 1;
    }
    return out.items;
}

// Find a statement boundary outside quoted strings, e.g. $env:PATH="a;b".
pub fn statement(rest: *[]const u8, separator: u8) []const u8 {
    const src = rest.*;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const ch = src[i];
        if (quote != 0) {
            if (quote == '"' and ch == '\\' and i + 1 < src.len) {
                i += 1;
            } else if (ch == quote) {
                quote = 0;
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == separator or ch == '\n') {
            rest.* = trim(src[i + 1 ..]);
            return trim(src[0..i]);
        }
    }
    rest.* = "";
    return trim(src);
}

fn isPosixIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isPosixIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// True when `line` is solely a POSIX variable assignment (`NAME=VALUE`) with no
/// trailing command on the same statement (so `FOO=1 pytest` is NOT skipped).
fn isPosixAssignmentOnly(line: []const u8) bool {
    if (line.len < 2 or !isPosixIdentStart(line[0])) return false;
    var i: usize = 1;
    while (i < line.len and isPosixIdentChar(line[i])) : (i += 1) {}
    if (i >= line.len or line[i] != '=') return false;
    i += 1;
    var quote: u8 = 0;
    var parens: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (quote != 0) {
            if (quote == '"' and ch == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (ch == quote) {
                quote = 0;
            }
        } else if (ch == '\\' and i + 1 < line.len) {
            i += 1;
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
        } else if (ch == '(') {
            parens += 1;
        } else if (ch == ')' and parens > 0) {
            parens -= 1;
        } else if (parens == 0 and (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n')) {
            return false;
        }
    }
    return true;
}

fn startsWithWord(line: []const u8, word: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(line, word)) return false;
    return line.len == word.len or line[word.len] == ' ' or line[word.len] == '\t';
}

/// Non-substantive shell setup / preamble statement that should be skipped in
/// previews whenever a real command follows it.
fn isShellSetup(line: []const u8) bool {
    if (line.len == 0) return true;
    if (line[0] == '#') return true;
    // Windows / PowerShell preamble
    if (std.ascii.startsWithIgnoreCase(line, "$env:")) {
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const name = trim(line[5..eq]);
            if (name.len > 0 and std.mem.indexOfAny(u8, name, " \t|()") == null) return true;
        }
    }
    if (std.ascii.startsWithIgnoreCase(line, "[Console]::OutputEncoding") or
        std.ascii.startsWithIgnoreCase(line, "[Console]::InputEncoding") or
        std.ascii.startsWithIgnoreCase(line, "chcp 65001") or
        std.ascii.startsWithIgnoreCase(line, "Get-Date -Format ") or
        std.ascii.startsWithIgnoreCase(line, "Push-Location ") or
        std.ascii.startsWithIgnoreCase(line, "Set-Location ")) return true;
    // POSIX / Bash / Zsh preamble (e.g. Codex `umask 077; set -o pipefail; export ...; cd ...; date; <cmd>`)
    if (startsWithWord(line, "umask") or
        startsWithWord(line, "export") or
        startsWithWord(line, "unset") or
        startsWithWord(line, "readonly") or
        startsWithWord(line, "typeset") or
        startsWithWord(line, "declare") or
        startsWithWord(line, "local") or
        startsWithWord(line, "setopt") or
        startsWithWord(line, "unsetopt") or
        startsWithWord(line, "shopt") or
        startsWithWord(line, "cd") or
        startsWithWord(line, "pushd") or
        startsWithWord(line, "popd") or
        startsWithWord(line, "date")) return true;
    if (std.mem.startsWith(u8, line, "set -") or std.mem.startsWith(u8, line, "set +")) return true;
    if (isPosixAssignmentOnly(line)) return true;
    return false;
}

/// Split `head && tail` at the first unquoted `&&` so leading setup chains like
/// `umask 077 && set -e && cd /repo && rg foo` skip to the real command.
fn splitAndPrefix(line: []const u8) ?struct { head: []const u8, tail: []const u8 } {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i + 1 < line.len) : (i += 1) {
        const ch = line[i];
        if (quote != 0) {
            if (quote == '"' and ch == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (ch == quote) {
                quote = 0;
            }
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
        } else if (ch == '&' and line[i + 1] == '&') {
            return .{ .head = trim(line[0..i]), .tail = trim(line[i + 2 ..]) };
        }
    }
    return null;
}

fn commandPreview(script: []const u8) []const u8 {
    var rest = trim(script);
    while (rest.len > 0) {
        // Quoted separators and apostrophes inside a comment are inert.
        if (rest[0] == '#') {
            const newline = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
            rest = trim(rest[newline + 1 ..]);
            continue;
        }
        // A PowerShell here-string is data. Use its pipeline consumer.
        if (rest.len >= 3 and rest[0] == '@' and (rest[1] == '\'' or rest[1] == '"') and (rest[2] == '\n' or rest[2] == '\r')) {
            const end = [_]u8{ '\n', rest[1], '@' };
            if (std.mem.indexOf(u8, rest, &end)) |stop| {
                rest = trim(rest[stop + end.len ..]);
                if (std.mem.startsWith(u8, rest, "|")) rest = trim(rest[1..]);
                continue;
            }
        }
        var line = statement(&rest, ';');
        if (line.len == 0) continue;
        while (splitAndPrefix(line)) |pair| {
            if (pair.tail.len == 0 or !isShellSetup(pair.head)) break;
            line = pair.tail;
        }
        if (rest.len > 0 and isShellSetup(line)) continue;
        if (line[0] == '$') {
            if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                const key = trim(line[1..eq]);
                if (std.mem.indexOfAny(u8, key, " \t|()") == null) {
                    const rhs = trim(line[eq + 1 ..]);
                    // Preserve the operation in "$lines = Get-Content ...".
                    if (std.ascii.startsWithIgnoreCase(rhs, "Get-") or std.ascii.startsWithIgnoreCase(rhs, "Select-String ") or
                        std.ascii.startsWithIgnoreCase(rhs, "rg ")) return firstLine(rhs);
                    if (rest.len > 0) continue;
                }
            }
        }
        if (std.ascii.startsWithIgnoreCase(line, "[void](") and line[line.len - 1] == ')') line = trim(line[7 .. line.len - 1]);
        if (std.ascii.startsWithIgnoreCase(line, "try {")) line = trim(line[5..]);
        if (std.mem.startsWith(u8, line, "& ")) line = trim(line[2..]);
        if (line.len > 0) return firstLine(line);
    }
    return firstLine(script);
}

pub fn executableName(word: []const u8) []const u8 {
    const exe = std.fs.path.basenameWindows(word);
    return if (std.ascii.endsWithIgnoreCase(exe, ".exe")) exe[0 .. exe.len - 4] else exe;
}

pub const Preview = struct { tool: []const u8 = "", command: []const u8, prefix: []const u8 = "" };

fn matches(word: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.ascii.eqlIgnoreCase(word, name)) return true;
    return false;
}

pub fn parse(a: A, raw: []const u8) !Preview {
    const script = trim(raw);
    var rest = script;
    const exe = executableName(nextWord(&rest));
    var tool: []const u8 = "";
    if (matches(exe, &.{ "powershell", "pwsh", "cmd", "bash", "sh", "zsh", "fish" })) {
        tool = if (std.ascii.eqlIgnoreCase(exe, "powershell")) "PowerShell" else exe;
        while (rest.len > 0) {
            const flag = nextWord(&rest);
            if (matches(flag, &.{ "-command", "-lc", "-c", "/c", "/k" })) {
                return .{
                    .tool = tool,
                    .prefix = script[0 .. script.len - rest.len],
                    .command = commandPreview(try unquoteScript(a, rest)),
                };
            }
        }
    }
    return .{ .tool = tool, .command = commandPreview(script) };
}

/// A stored title can omit the setup script only if rendering the shortened
/// invocation preserves both the interpreter label and the visible command.
pub fn compactTitle(a: A, title: []const u8, min_savings: usize) !?[]const u8 {
    if (!std.mem.startsWith(u8, title, title_prefix)) return null;
    const cmd = try parse(a, title[title_prefix.len..]);
    if (cmd.command.len == 0 or title.len -| min_savings < title_prefix.len + cmd.prefix.len + cmd.command.len) return null;
    const short = try std.mem.concat(a, u8, &.{ title_prefix, cmd.prefix, cmd.command });
    const check = try parse(a, short[title_prefix.len..]);
    if (!std.mem.eql(u8, cmd.command, check.command) or !std.mem.eql(u8, cmd.tool, check.tool)) return null;
    return short;
}

test "command preview handles interpreter flags, setup and quoted separators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = try parse(a, "powershell.exe -NoProfile -Command \"[Console]::OutputEncoding='utf8'; Get-Content 'a;b'\"");
    try std.testing.expectEqualStrings("PowerShell", cmd.tool);
    try std.testing.expectEqualStrings("Get-Content 'a;b'", cmd.command);
    try std.testing.expectEqualStrings("rg pattern", (try parse(a, "zsh -lc 'umask 077 && export X=1 && cd /src && rg pattern'")).command);
    try std.testing.expectEqualStrings("python -", (try parse(a, "@'\nline one\nline two\n'@ | python -")).command);
    try std.testing.expectEqualStrings("A=1 pytest", (try parse(a, "set -eu; A=1 pytest")).command);
    try std.testing.expectEqualStrings("rg pattern", (try parse(a, "# don't display ; this && that\nset -e; rg pattern")).command);
    try std.testing.expectEqualStrings("Get-Content x", (try parse(a, "$env:TEST='a;b' && Get-Content x")).command);
}

test "compacting a stored command preserves its live label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const title = title_prefix ++ "bash -lc 'umask 077 && export X=1 && rg foo'";
    const short = (try compactTitle(a, title, 8)).?;
    try std.testing.expectEqualStrings(title_prefix ++ "bash -lc rg foo", short);
    try std.testing.expect(try compactTitle(a, short, 1) == null);
    try std.testing.expect(try compactTitle(a, title, title.len) == null);
    try std.testing.expect(try compactTitle(a, "Plan · bash -lc 'cd /dir && rg foo'", 1) == null);
}
