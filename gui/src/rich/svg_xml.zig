//! Slice-backed XML elements, presentation attributes and theme CSS declarations.
const std = @import("std");
const eq = @import("svg_path.zig").eq;
pub const trim_chars = " \t\r\n";
pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, trim_chars);
}
const Attr = struct { name: []const u8, value: []const u8 };
pub const Node = struct {
    name: []const u8,
    attrs: []const Attr,
    end: usize,
    parent: ?usize,
    pub fn attr(n: Node, key: []const u8) ?[]const u8 {
        for (n.attrs) |a| if (eq(a.name, key)) return a.value;
        return null;
    }
    pub fn prop(n: Node, key: []const u8) ?[]const u8 {
        if (n.attr("style")) |style| {
            var iter = std.mem.splitScalar(u8, style, ';');
            var value: ?[]const u8 = null;
            while (iter.next()) |decl| {
                const i = std.mem.findScalar(u8, decl, ':') orelse continue;
                if (eq(trim(decl[0..i]), key)) value = trim(decl[i + 1 ..]);
            }
            if (value != null) return value;
        }
        return n.attr(key);
    }
};
pub const Document = struct {
    nodes: std.ArrayList(Node) = .empty,
    ids: std.StringHashMapUnmanaged(usize) = .empty,
    variables: std.StringHashMapUnmanaged([]const u8) = .empty,
    fn css(d: *Document, a: std.mem.Allocator, raw: []const u8, dark: bool, depth: usize) !void {
        if (depth > 16) return error.InvalidStyle;
        var s = raw;
        while (std.mem.findScalar(u8, s, '{')) |open| {
            var level: usize = 1;
            var i = open + 1;
            while (i < s.len and level > 0) : (i += 1) {
                switch (s[i]) {
                    '{' => level += 1,
                    '}' => level -= 1,
                    else => {},
                }
            }
            if (level != 0) return;
            const sel = trim(s[0..open]);
            const body = s[open + 1 .. i - 1];
            s = s[i..];
            if (std.mem.startsWith(u8, sel, "@media")) {
                if (dark == (std.mem.find(u8, sel, "dark") != null)) try d.css(a, body, dark, depth + 1);
            } else if (eq(sel, ":root")) {
                var iter = std.mem.splitScalar(u8, body, ';');
                while (iter.next()) |decl| {
                    const colon = std.mem.findScalar(u8, decl, ':') orelse continue;
                    const key = trim(decl[0..colon]);
                    if (std.mem.startsWith(u8, key, "--")) try d.variables.put(a, key, trim(decl[colon + 1 ..]));
                }
            }
        }
    }
    /// All slices and tables live in the caller's document arena.
    pub fn parse(a: std.mem.Allocator, raw: []const u8, dark: bool) !Document {
        var d: Document = .{};
        var at: usize = 0;
        var parent: ?usize = null;
        while (std.mem.findScalarPos(u8, raw, at, '<')) |open| {
            if (parent) |i| {
                if (eq(d.nodes.items[i].name, "style")) try d.css(a, raw[at..open], dark, 0);
            }
            if (std.mem.startsWith(u8, raw[open..], "<!--")) {
                at = (std.mem.findPos(u8, raw, open + 4, "-->") orelse return error.InvalidXml) + 3;
                continue;
            }
            var end = open + 1;
            var quote: u8 = 0;
            while (end < raw.len) : (end += 1) {
                const c = raw[end];
                if (quote != 0) {
                    if (c == quote) quote = 0;
                } else if (c == '"' or c == '\'') quote = c else if (c == '>') break;
            }
            if (end >= raw.len) return error.InvalidXml;
            var tag = trim(raw[open + 1 .. end]);
            at = end + 1;
            if (tag.len == 0) return error.InvalidXml;
            if (tag[0] == '?' or tag[0] == '!') continue;
            if (tag[0] == '/') {
                const i = parent orelse return error.InvalidXml;
                if (!eq(d.nodes.items[i].name, trim(tag[1..]))) return error.InvalidXml;
                d.nodes.items[i].end = d.nodes.items.len;
                parent = d.nodes.items[i].parent;
                continue;
            }
            const closed = tag[tag.len - 1] == '/';
            if (closed) tag = trim(tag[0 .. tag.len - 1]);
            const split = std.mem.findAny(u8, tag, trim_chars) orelse tag.len;
            const name = tag[0..split];
            var rest = trim(tag[split..]);
            var attrs: std.ArrayList(Attr) = .empty;
            while (rest.len > 0) {
                const k = std.mem.findAny(u8, rest, "= \t\n\r") orelse return error.InvalidXml;
                const key = rest[0..k];
                rest = trim(rest[k..]);
                if (rest.len == 0 or rest[0] != '=') return error.InvalidXml;
                rest = trim(rest[1..]);
                if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) return error.InvalidXml;
                const j = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return error.InvalidXml;
                try attrs.append(a, .{ .name = key, .value = rest[1..j] });
                rest = trim(rest[j + 1 ..]);
            }
            const i = d.nodes.items.len;
            const node: Node = .{ .name = name, .attrs = attrs.items, .end = i + 1, .parent = parent };
            try d.nodes.append(a, node);
            if (node.attr("id")) |id| try d.ids.put(a, id, i);
            if (!closed) parent = i;
        }
        if (parent != null or d.nodes.items.len == 0 or !eq(d.nodes.items[0].name, "svg")) return error.InvalidXml;
        return d;
    }
    pub fn ref(d: Document, raw: []const u8) ?usize {
        if (!std.mem.startsWith(u8, raw, "url(") or !std.mem.endsWith(u8, raw, ")")) return null;
        const id = std.mem.trim(u8, raw[4 .. raw.len - 1], " \"'");
        if (id.len < 2 or id[0] != '#') return null;
        return d.ids.get(id[1..]);
    }
};
