//! Shell desktop-input guard. It finds shell commands that synthesize keyboard or mouse
//! input (osascript System Events, cliclick, CGEvent, xdotool, SendKeys, cua-driver CLI),
//! and it runs as the PreToolUse hook `kephal guard-desktop-input` for Claude Code,
//! Codex and AGY. Desktop input must go through the kephal_computer tools instead.
//! Go reference: internal/cua/guard.go. Go uses RE2 regular expressions. This file
//! matches the same patterns by hand: (?i) is ASCII case folding, \b is an ASCII word
//! boundary and \s is [\t\n\f\r ], as in RE2.
const std = @import("std");
const gojson = @import("../cli/gojson.zig");
const Allocator = std.mem.Allocator;

/// Error code at the start of every refusal message.
pub const denial_code = "SHELL_DESKTOP_INPUT_NOT_ALLOWED";

/// The refusal message for the agent (Go ShellDesktopInputDenialReason).
pub fn denialReason(computer_use_enabled: bool) []const u8 {
    if (computer_use_enabled) return denial_code ++ ": desktop keyboard and mouse input goes only through the kephal_computer tools (set_value, type_text, click, press_key, hotkey). Shell-synthesized input (osascript System Events keystroke/click, clipboard paste via keystroke, cliclick, CGEvent scripts, or the cua-driver CLI) is not allowed: it ignores the target window, secure fields, and the user actively using this computer. If kephal_computer refused or could not deliver the input, report that result and stop instead of simulating keys.";
    return denial_code ++ ": desktop automation is currently disabled in Kephal Settings > Automation, and shell-synthesized desktop keyboard/mouse input (osascript System Events, cliclick, CGEvent, cua-driver CLI, xdotool, SendKeys) is not allowed. Ask the user to enable Computer Automation in Kephal Settings > Automation or perform the UI step themselves.";
}

/// Go RunShellGuardHook: reads a PreToolUse payload and blocks shell desktop input.
/// Claude Code and Codex: exit 2 with the reason on stderr. AGY: a JSON decision and exit 0.
pub fn runHook(a: Allocator, runtime: []const u8, computer_use_enabled: bool, payload: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const cmd = extractShellCommand(a, payload);
    const blocked = try isShellDesktopInputCommand(a, cmd);
    const agy = std.ascii.eqlIgnoreCase(std.mem.trim(u8, runtime, " \t\r\n"), "agy");
    if (!blocked) {
        if (agy) try out.writeAll("{\"decision\":\"allow\"}\n");
        return 0;
    }
    const reason = denialReason(computer_use_enabled);
    if (agy) {
        try out.writeAll("{\"decision\":\"deny\",\"reason\":");
        try gojson.writeString(out, reason);
        try out.writeAll("}\n");
        return 0;
    }
    try err.print("{s}\n", .{reason});
    return 2;
}

/// The shell command of a PreToolUse payload from Claude Code, Codex or AGY, or "".
pub fn extractShellCommand(a: Allocator, raw: []const u8) []const u8 {
    if (raw.len == 0) return "";
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .duplicate_field_behavior = .use_last }) catch return "";
    if (v != .object) return "";
    var candidates: [12]std.json.ObjectMap = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "tool_input", "toolInput", "input", "arguments", "args" }) |k| {
        if (v.object.get(k)) |m| if (m == .object) {
            candidates[n] = m.object;
            n += 1;
        };
    }
    if (v.object.get("toolCall")) |tc| if (tc == .object) {
        candidates[n] = tc.object;
        n += 1;
        for ([_][]const u8{ "args", "arguments", "input", "tool_input" }) |k| {
            if (tc.object.get(k)) |m| if (m == .object) {
                candidates[n] = m.object;
                n += 1;
            };
        }
    };
    candidates[n] = v.object;
    n += 1;
    for (candidates[0..n]) |m| {
        for ([_][]const u8{ "command", "CommandLine", "cmd", "script", "shell_command" }) |field| {
            if (m.get(field)) |s| if (s == .string and std.mem.trim(u8, s.string, " \t\r\n").len > 0) return s.string;
        }
    }
    return "";
}

/// Go IsShellDesktopInputCommand: true when the command synthesizes desktop input or
/// calls a cua-driver subcommand other than version, status, health or help. Read-only
/// segments (rg, grep, git log, cat, sed -n, package installs) are checked only inside
/// their command substitutions.
pub fn isShellDesktopInputCommand(a: Allocator, command: []const u8) !bool {
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return false;
    const cleaned = try removeLineContinuations(a, command);
    var active: std.ArrayList([]const u8) = .empty;
    for (try splitShellSegments(a, cleaned)) |seg| {
        if (try isReadOnlyShellSegment(a, seg)) {
            try extractSubstitutionBodies(a, seg, &active);
        } else try active.append(a, seg);
    }
    if (active.items.len == 0) return false;
    const joined = try std.mem.join(a, " ; ", active.items);
    return matchesDesktopInput(joined) or cuaDriverBlocked(joined);
}

// ── Pattern matching (Go shellDesktopInputPatterns) ─────────────────────────

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// RE2 \s.
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

fn litAt(s: []const u8, i: usize, w: []const u8) bool {
    return i + w.len <= s.len and std.ascii.eqlIgnoreCase(s[i .. i + w.len], w);
}

/// RE2 \b at position i.
fn boundary(s: []const u8, i: usize) bool {
    const left = i > 0 and isWord(s[i - 1]);
    const right = i < s.len and isWord(s[i]);
    return left != right;
}

/// \bw\b at i: the end index, or null.
fn wordAt(s: []const u8, i: usize, w: []const u8) ?usize {
    if (!litAt(s, i, w) or !boundary(s, i) or !boundary(s, i + w.len)) return null;
    return i + w.len;
}

/// \s+ at i: the index after the spaces, or null when s[i] is not a space.
fn spaces1(s: []const u8, i: usize) ?usize {
    if (i >= s.len or !isSpace(s[i])) return null;
    var j = i;
    while (j < s.len and isSpace(s[j])) j += 1;
    return j;
}

fn spaces0(s: []const u8, i: usize) usize {
    return spaces1(s, i) orelse i;
}

/// Go command delimiters before a program name: [\s|&;(`$'"=].
fn isDelimiter(c: u8) bool {
    return isSpace(c) or std.mem.indexOfScalar(u8, "|&;(`$'\"=", c) != null;
}

/// (?:^|[\s|&;(`$'"=])(?:\S*/)? before position p. The optional path part makes a
/// slash before p enough: the run of non-space bytes before it starts after a space or at 0.
fn commandHead(s: []const u8, p: usize) bool {
    return p == 0 or isDelimiter(s[p - 1]) or s[p - 1] == '/';
}

/// (?:[\s'"]|$) at position e.
fn commandTail(s: []const u8, e: usize) bool {
    return e == s.len or isSpace(s[e]) or s[e] == '\'' or s[e] == '"';
}

/// Go patterns 1 to 8. Pattern 9 (cua-driver) is cuaDriverBlocked.
fn matchesDesktopInput(s: []const u8) bool {
    return headThenAction(s, &.{ "System Events", "com.apple.systemevents" }, true) or
        headThenAction(s, &.{"osascript"}, false) or
        cliclick(s) or cgEvent(s) or xdotool(s) or
        anyWord(s, &.{ "SendKeys", "SendInput", "mouse_event", "keybd_event" }) or
        anyWord(s, &.{ "pyautogui", "pynput", "pydirectinput", "robotjs", "nut-js", "autohotkey" }) or nutTree(s) or
        keyTool(s);
}

/// \b(?:heads)\b[\s\S]*?\b(?:actions)\b. all_actions adds click, set value, perform action,
/// set selected, increment and decrement to the key actions.
fn headThenAction(s: []const u8, heads: []const []const u8, all_actions: bool) bool {
    var first_end: ?usize = null;
    for (0..s.len) |p| {
        for (heads) |h| if (wordAt(s, p, h)) |e| {
            if (first_end == null or e < first_end.?) first_end = e;
        };
    }
    var q = first_end orelse return false;
    while (q <= s.len) : (q += 1) if (actionAt(s, q, all_actions)) return true;
    return false;
}

fn actionAt(s: []const u8, q: usize, all_actions: bool) bool {
    if (!boundary(s, q)) return false;
    for ([_][]const u8{ "keystroke", "key code", "key down", "key up" }) |w| if (wordAt(s, q, w) != null) return true;
    if (!all_actions) return false;
    for ([_][]const u8{ "click", "increment", "decrement" }) |w| if (wordAt(s, q, w) != null) return true;
    if (litAt(s, q, "set")) if (spaces1(s, q + 3)) |j| {
        if (litAt(s, j, "value") and boundary(s, j + 5)) return true;
        if (litAt(s, j, "selected") and boundary(s, j + 8)) return true;
        if (litAt(s, j, "the")) if (spaces1(s, j + 3)) |k| {
            if (litAt(s, k, "value") and boundary(s, k + 5)) return true;
        };
    };
    if (litAt(s, q, "perform")) if (spaces1(s, q + 7)) |j| {
        if (litAt(s, j, "action") and boundary(s, j + 6)) return true;
    };
    return false;
}

fn anyWord(s: []const u8, words: []const []const u8) bool {
    for (0..s.len) |p| for (words) |w| if (wordAt(s, p, w) != null) return true;
    return false;
}

/// @nut-tree\b
fn nutTree(s: []const u8) bool {
    for (0..s.len) |p| if (litAt(s, p, "@nut-tree") and boundary(s, p + 9)) return true;
    return false;
}

/// head (?:\S*/)?cliclick(?:[\s'"]|$)
fn cliclick(s: []const u8) bool {
    for (0..s.len) |p| if (litAt(s, p, "cliclick") and commandHead(s, p) and commandTail(s, p + 8)) return true;
    return false;
}

/// \bCGEventPost\b | \bCGEventCreate(?:Mouse|Keyboard|ScrollWheel)Event\b |
/// \bCGEvent\s*\(\s*(?:mouseEventSource|keyboardEventSource|scrollWheelEvent2Source)
fn cgEvent(s: []const u8) bool {
    for (0..s.len) |p| {
        if (!litAt(s, p, "CGEvent") or !boundary(s, p)) continue;
        if (wordAt(s, p, "CGEventPost") != null) return true;
        if (litAt(s, p, "CGEventCreate")) for ([_][]const u8{ "Mouse", "Keyboard", "ScrollWheel" }) |mid| {
            const j = p + 13;
            if (litAt(s, j, mid) and litAt(s, j + mid.len, "Event") and boundary(s, j + mid.len + 5)) return true;
        };
        const j = spaces0(s, p + 7);
        if (j < s.len and s[j] == '(') {
            const k = spaces0(s, j + 1);
            for ([_][]const u8{ "mouseEventSource", "keyboardEventSource", "scrollWheelEvent2Source" }) |src| if (litAt(s, k, src)) return true;
        }
    }
    return false;
}

/// head (?:\S*/)?(?:xdotool|ydotool|xte)\s+(?:key|type|click|mousemove|mousedown|mouseup)\b
fn xdotool(s: []const u8) bool {
    for (0..s.len) |p| {
        if (!commandHead(s, p)) continue;
        for ([_][]const u8{ "xdotool", "ydotool", "xte" }) |tool| {
            if (!litAt(s, p, tool)) continue;
            const j = spaces1(s, p + tool.len) orelse continue;
            for ([_][]const u8{ "key", "type", "click", "mousemove", "mousedown", "mouseup" }) |sub| {
                if (litAt(s, j, sub) and boundary(s, j + sub.len)) return true;
            }
        }
    }
    return false;
}

/// head (?:\S*/)?(?:wtype|dotoolc?|xvkbd|nircmdc?)(?:\.exe)?(?:[\s'"]|$)
fn keyTool(s: []const u8) bool {
    for (0..s.len) |p| {
        if (!commandHead(s, p)) continue;
        for ([_][]const u8{ "wtype", "dotool", "dotoolc", "xvkbd", "nircmd", "nircmdc" }) |tool| {
            if (!litAt(s, p, tool)) continue;
            const e = p + tool.len;
            if (commandTail(s, e)) return true;
            if (litAt(s, e, ".exe") and commandTail(s, e + 4)) return true;
        }
    }
    return false;
}

/// Go pattern 9, matched like FindAllStringSubmatch:
/// (?:^|[\s|&;(`$/'"=])cua-driver(?:\.exe)?\s+([a-z-][a-z0-9-]*).
/// True when one match names a subcommand outside version, status, health and help.
fn cuaDriverBlocked(s: []const u8) bool {
    const allowed = [_][]const u8{ "--version", "-v", "version", "status", "health", "--help", "-h", "help" };
    var next_free: usize = 0;
    var p: usize = 0;
    while (p < s.len) : (p += 1) {
        if (!litAt(s, p, "cua-driver")) continue;
        if (p > 0 and (p - 1 < next_free or !(isDelimiter(s[p - 1]) or s[p - 1] == '/'))) continue;
        const after = p + 10;
        const k = (if (litAt(s, after, ".exe")) spaces1(s, after + 4) else null) orelse spaces1(s, after) orelse continue;
        if (k >= s.len or !(std.ascii.isAlphabetic(s[k]) or s[k] == '-')) continue;
        var e = k + 1;
        while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '-')) e += 1;
        const sub = s[k..e];
        for (allowed) |w| {
            if (std.ascii.eqlIgnoreCase(sub, w)) break;
        } else return true;
        next_free = e;
        p = e - 1;
    }
    return false;
}

// ── Shell segments (Go splitShellSegments, shellWords, isReadOnlyShellSegment) ─

/// Removes backslash-newline line continuations (Go lineContinueRe \\\r?\n).
fn removeLineContinuations(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == '\n') {
            i += 2;
        } else if (s[i] == '\\' and i + 2 < s.len and s[i + 1] == '\r' and s[i + 2] == '\n') {
            i += 3;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

/// Splits at ; | & || && and newlines outside quotes, parentheses and backticks.
fn splitShellSegments(a: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var quote: u8 = 0;
    var paren_depth: usize = 0;
    var in_backtick = false;
    var seg_start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        const next: u8 = if (i + 1 < s.len) s[i + 1] else 0;
        if (ch == '\\' and quote != '\'') {
            if (i + 1 < s.len) i += 1;
            continue;
        }
        if (quote != 0) {
            if (ch == quote) {
                quote = 0;
            } else if (quote == '"' and ch == '$' and next == '(') {
                paren_depth += 1;
                i += 1;
            } else if (quote == '"' and ch == ')' and paren_depth > 0) {
                paren_depth -= 1;
            }
            continue;
        }
        if (ch == '\'' or ch == '"') {
            quote = ch;
            continue;
        }
        if (ch == '`') {
            in_backtick = !in_backtick;
            continue;
        }
        if (ch == '(' or (ch == '$' and next == '(')) {
            paren_depth += 1;
            if (ch == '$') i += 1;
            continue;
        }
        if (ch == ')' and paren_depth > 0) {
            paren_depth -= 1;
            continue;
        }
        if (paren_depth == 0 and !in_backtick and (ch == ';' or ch == '|' or ch == '&' or ch == '\n')) {
            const seg = s[seg_start..i];
            if ((ch == '|' or ch == '&') and next == ch) i += 1;
            if (std.mem.trim(u8, seg, " \t\r\n").len > 0) try out.append(a, seg);
            seg_start = i + 1;
        }
    }
    const last = s[@min(seg_start, s.len)..];
    if (std.mem.trim(u8, last, " \t\r\n").len > 0) try out.append(a, last);
    return out.items;
}

/// Shell words with quotes and backslashes removed.
fn shellWords(a: Allocator, s: []const u8) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var in_word = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (ch == '\\' and quote != '\'') {
            if (i + 1 < s.len) {
                try cur.append(a, s[i + 1]);
                i += 1;
            }
            in_word = true;
            continue;
        }
        if (quote != 0) {
            if (ch == quote) quote = 0 else try cur.append(a, ch);
            continue;
        }
        if (ch == '\'' or ch == '"') {
            quote = ch;
            in_word = true;
            continue;
        }
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (in_word) {
                try words.append(a, try cur.toOwnedSlice(a));
                in_word = false;
            }
            continue;
        }
        try cur.append(a, ch);
        in_word = true;
    }
    if (in_word) try words.append(a, try cur.toOwnedSlice(a));
    return words.items;
}

fn inList(w: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

const read_only_heads = [_][]const u8{ "rg", "grep", "egrep", "fgrep", "zgrep", "ag", "ack", "head", "tail", "less", "more", "bat", "wc", "nl", "cut", "sort", "uniq", "diff", "jq", "ls", "stat", "file", "xxd", "od", "strings" };
const package_manager_heads = [_][]const u8{ "pip", "pip3", "pipx", "uv", "brew", "npm", "pnpm", "yarn" };
const package_manager_safe = [_][]const u8{ "install", "add", "i", "info", "show", "view", "search", "list", "ls", "uninstall", "remove", "outdated" };
const read_only_git = [_][]const u8{ "grep", "log", "show", "diff", "blame", "commit", "tag" };
const command_wrappers = [_][]const u8{ "sudo", "command", "env", "time", "nohup", "nice", "exec" };
const executing_flags = [_][]const u8{ "pre", "pre-glob", "hostname-bin", "pager", "ext-diff", "textconv", "compress-program", "exec-path", "exec", "upload-pack", "receive-pack" };

/// Go envAssignRe ^\w+=\S*$ (the word has no spaces).
fn isEnvAssign(w: []const u8) bool {
    var i: usize = 0;
    while (i < w.len and isWord(w[i])) i += 1;
    return i > 0 and i < w.len and w[i] == '=';
}

/// Go executingFlagsRe ^--(?:names)(?:=|$).
fn isExecutingFlag(w: []const u8) bool {
    if (!std.mem.startsWith(u8, w, "--")) return false;
    const rest = w[2..];
    for (executing_flags) |f| {
        if (std.mem.startsWith(u8, rest, f) and (rest.len == f.len or rest[f.len] == '=')) return true;
    }
    return false;
}

fn isReadOnlyShellSegment(a: Allocator, seg: []const u8) !bool {
    const trimmed = std.mem.trimStart(u8, std.mem.trim(u8, seg, " \t\r\n"), "({\t\r\n ");
    if (trimmed.len == 0) return true;
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t\n\r\x0b\x0c");
    while (it.next()) |w| try words.append(a, w);
    const ws = words.items;
    if (ws.len == 0) return false;
    var idx: usize = 0;
    var has_env_assign = false;
    while (idx < ws.len and (isEnvAssign(ws[idx]) or inList(ws[idx], &command_wrappers))) : (idx += 1) {
        if (isEnvAssign(ws[idx])) has_env_assign = true;
    }
    if (has_env_assign or idx >= ws.len) return false;
    var head = ws[idx];
    if (std.mem.lastIndexOfScalar(u8, head, '/')) |slash| head = head[slash + 1 ..];
    const rest = ws[idx + 1 ..];
    const git = std.mem.eql(u8, head, "git");
    for (rest) |w| {
        if (isExecutingFlag(w)) return false;
        // Go gitConfigFlagRe ^-c(?:$|\S): "git -c key=value" can run commands.
        if (git and std.mem.startsWith(u8, w, "-c")) return false;
    }
    if (inList(head, &read_only_heads)) return true;
    if (std.mem.eql(u8, head, "cat")) return std.mem.indexOfScalar(u8, seg, '>') == null and std.mem.indexOf(u8, seg, "<<") == null;
    if (std.mem.eql(u8, head, "sed")) {
        const sw = try shellWords(a, trimmed);
        return sw.len > 1 and isPrintOnlySed(a, sw[1..]);
    }
    if (inList(head, &package_manager_heads)) {
        for (rest) |w| if (!std.mem.startsWith(u8, w, "-")) return inList(w, &package_manager_safe);
        return false;
    }
    if (git) {
        for (rest) |w| if (!std.mem.startsWith(u8, w, "-") and std.mem.indexOfScalar(u8, w, '/') == null) return inList(w, &read_only_git);
        return false;
    }
    return false;
}

/// sed with only -n/-E/-r flags (and at least one n) and a print-only script.
fn isPrintOnlySed(a: Allocator, words: []const []const u8) bool {
    var has_flag = false;
    var has_n = false;
    var script: ?[]const u8 = null;
    for (words) |w| {
        if (std.mem.startsWith(u8, w, "-") and w.len > 1) {
            has_flag = true;
            // Go sedFlagOnlyRe ^-[nEr]+$
            for (w[1..]) |c| if (c != 'n' and c != 'E' and c != 'r') return false;
            if (std.mem.indexOfScalar(u8, w, 'n') != null) has_n = true;
        } else if (script == null) script = w;
    }
    if (!has_flag or !has_n) return false;
    const stripped = stripSedRegexes(a, script orelse return false) catch return false;
    // Go sedSafeScriptRe ^[\s0-9,;$!{}pPdDqQnN=~+\-^]*$
    for (stripped) |c| {
        if (isSpace(c) or std.ascii.isDigit(c)) continue;
        if (std.mem.indexOfScalar(u8, ",;$!{}pPdDqQnN=~+-^", c) == null) return false;
    }
    return true;
}

/// Removes /regex/ parts (Go sedRegexStripRe /(?:\\.|[^/\\])*/). "." does not match a newline.
fn stripSedRegexes(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < s.len) {
        if (s[i] == '/') {
            var j = i + 1;
            while (j < s.len) {
                if (s[j] == '\\') {
                    if (j + 1 >= s.len or s[j + 1] == '\n') break;
                    j += 2;
                } else if (s[j] == '/') {
                    i = j + 1;
                    continue :outer;
                } else j += 1;
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

/// Bodies of $(...), backticks and <(...) / >(...) (Go substitutionRe). When the segment
/// has a substitution start but no full match, the whole segment counts.
fn extractSubstitutionBodies(a: Allocator, s: []const u8, out: *std.ArrayList([]const u8)) !void {
    var found = false;
    var i: usize = 0;
    while (i < s.len) {
        if (substitutionAt(s, i)) |m| {
            if (m.body.len > 0) {
                try out.append(a, m.body);
                found = true;
            }
            i = m.end;
        } else i += 1;
    }
    if (found) return;
    if (std.mem.indexOf(u8, s, "$(") != null or std.mem.indexOfScalar(u8, s, '`') != null or
        std.mem.indexOf(u8, s, "<(") != null or std.mem.indexOf(u8, s, ">(") != null)
        try out.append(a, s);
}

const Substitution = struct { body: []const u8, end: usize };

fn skipNonParen(s: []const u8, start: usize) usize {
    var j = start;
    while (j < s.len and s[j] != '(' and s[j] != ')') j += 1;
    return j;
}

fn substitutionAt(s: []const u8, i: usize) ?Substitution {
    if (s[i] == '$' and i + 1 < s.len and s[i + 1] == '(') {
        // \$\(([^()]*(?:\([^()]*\)[^()]*)*)\)
        var j = skipNonParen(s, i + 2);
        while (j < s.len and s[j] == '(') {
            const k = skipNonParen(s, j + 1);
            if (k >= s.len or s[k] != ')') return null;
            j = skipNonParen(s, k + 1);
        }
        if (j >= s.len or s[j] != ')') return null;
        return .{ .body = s[i + 2 .. j], .end = j + 1 };
    }
    if (s[i] == '`') {
        const k = std.mem.indexOfScalarPos(u8, s, i + 1, '`') orelse return null;
        return .{ .body = s[i + 1 .. k], .end = k + 1 };
    }
    if ((s[i] == '<' or s[i] == '>') and i + 1 < s.len and s[i + 1] == '(') {
        const k = skipNonParen(s, i + 2);
        if (k >= s.len or s[k] != ')') return null;
        return .{ .body = s[i + 2 .. k], .end = k + 1 };
    }
    return null;
}

// ── Tests (Go internal/cua/cua_test.go) ─────────────────────────────────────

test "guard blocks shell desktop input (Go TestIsShellDesktopInputCommand)" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocked = [_][]const u8{
        "osascript -e 'tell application \"System Events\" to keystroke \"hello\"'",
        "osascript -e 'tell application \"System Events\" to click button 1 of window 1'",
        "/usr/local/bin/cliclick c:100,200",
        "python3 -c 'import Quartz; Quartz.CGEventPost(0, ev)'",
        "xdotool key ctrl+c",
        "python3 -c 'import pyautogui; pyautogui.click()'",
        "cua-driver click --pid 123",
        "~/.local/bin/cua-driver type-text \"hi\"",
        "rg \"foo\" . && osascript -e 'tell application \"System Events\" to key code 36'",
        "echo $(cliclick c:10,20)",
        "rg \"$(cua-driver click --pid 1)\" README.md",
        "cat <<EOF > run.sh\ncliclick c:10,10\nEOF",
        // More shapes of the same Go patterns.
        "osascript -e 'tell app \"System Events\" to set the value of text field 1 to \"x\"'",
        "swift -e 'CGEventCreateKeyboardEvent(nil, 0, true)'",
        "python -c 'CGEvent ( keyboardEventSource: src)'",
        "nircmd.exe sendkeypress ctrl+v",
        "ydotool   type hello",
        "powershell -c \"[System.Windows.Forms.SendKeys]::SendWait('x')\"",
        "node -e \"require('@nut-tree/nut-js')\"",
        "cua-driver.exe   press-key enter",
        "echo a \\\n&& cliclick c:1,1",
    };
    for (blocked) |cmd| {
        if (!try isShellDesktopInputCommand(a, cmd)) {
            std.debug.print("expected BLOCKED: {s}\n", .{cmd});
            return error.TestExpectedBlocked;
        }
    }
    const allowed = [_][]const u8{
        "go test ./...",
        "rg \"cliclick|CGEventPost|System Events\" internal/",
        "grep -rn \"pyautogui\" .",
        "git log -S \"CGEventPost\" -p",
        "git diff HEAD~1",
        "cat internal/cua/guard.go",
        "sed -n '1,40p' internal/cua/guard.go",
        "cua-driver --version",
        "cua-driver status",
        "cua-driver health",
        "brew install cliclick",
        "pip install pyautogui",
        "osascript -e 'tell application \"Finder\" to get name of front window'",
        "",
        "sed -n '/cliclick/p' notes.md",
        "echo xdotoolkey",
        "ls mycliclick",
    };
    for (allowed) |cmd| {
        if (try isShellDesktopInputCommand(a, cmd)) {
            std.debug.print("expected ALLOWED: {s}\n", .{cmd});
            return error.TestExpectedAllowed;
        }
    }
}

test "guard read-only segments run their command substitutions through the patterns" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // An env assignment or an executing flag makes a read-only head active.
    try std.testing.expect(try isShellDesktopInputCommand(a, "FOO=1 rg cliclick x"));
    try std.testing.expect(try isShellDesktopInputCommand(a, "rg --pre=cliclick x"));
    try std.testing.expect(try isShellDesktopInputCommand(a, "git -c core.pager=cliclick log"));
    try std.testing.expect(try isShellDesktopInputCommand(a, "sed -i 's/a/b/' f; xdotool click 1"));
    try std.testing.expect(!try isShellDesktopInputCommand(a, "rg `echo cliclick-docs` ."));
    try std.testing.expect(try isShellDesktopInputCommand(a, "rg `cliclick c:1,1` ."));
}

test "guard hook answers Claude, Codex and AGY (Go TestRunShellGuardHookAllRuntimes)" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const payload = "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"osascript -e 'tell application \\\"System Events\\\" to keystroke \\\"x\\\"'\"}}";
        try std.testing.expectEqual(@as(u8, 2), try runHook(a, "claude", true, payload, &out.writer, &err.writer));
        try std.testing.expect(std.mem.startsWith(u8, err.written(), denial_code ++ ": desktop keyboard"));
        try std.testing.expectEqualStrings("", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const payload = "{\"toolCall\":{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"cua-driver click --pid 10\"}}}";
        try std.testing.expectEqual(@as(u8, 0), try runHook(a, "agy", false, payload, &out.writer, &err.writer));
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "{\"decision\":\"deny\",\"reason\":\"" ++ denial_code ++ ": desktop automation is currently disabled in Kephal Settings \\u003e Automation"));
        try std.testing.expect(std.mem.endsWith(u8, out.written(), "\"}\n"));
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const payload = "{\"toolCall\":{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"cua-driver status\"}}}";
        try std.testing.expectEqual(@as(u8, 0), try runHook(a, "agy", true, payload, &out.writer, &err.writer));
        try std.testing.expectEqualStrings("{\"decision\":\"allow\"}\n", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        try std.testing.expectEqual(@as(u8, 0), try runHook(a, "codex", true, "not json", &out.writer, &err.writer));
        try std.testing.expectEqualStrings("", out.written());
    }
}
