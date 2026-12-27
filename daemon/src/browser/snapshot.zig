//! Project the main document's accessibility tree and DOM metadata into the
//! browser MCP snapshot. Both CDP replies use the same backend DOM node ids.
//! Values need explicit opt-in. Never expose credentials or raw DOM attributes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const S = []const u8;

fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

test "browser row extraction respects ARIA columns and never promotes hidden or editable labels into results" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Visible row: [East, empty, price with a rating]. The hidden link and
    // private field must be skipped even when searching by their labels.
    const dom = try std.json.parseFromSliceLeaky(DOM, a,
        \\{"strings":["DIV","role","row","gridcell","#text","East","A","href","/hidden","aria-hidden","true",
        \\"aria-label","secret","INPUT","/detail","4.5 stars","$38","visible","hidden","title","alt","IMG"],
        \\"documents":[{"documentURL":-1,"title":-1,"nodes":{
        \\"backendNodeId":[1,2,3,4,5,6,7,8,9,10,11],"parentIndex":[-1,0,1,0,0,4,4,4,4,8,4],
        \\"nodeName":[0,0,4,0,0,6,13,0,6,4,21],
        \\"attributes":[[1,2],[1,3],[],[1,3],[1,3],[7,8,9,10,11,12],[11,12],[19,12],[7,14,11,15],[],[20,15]]},
        \\"layout":{"nodeIndex":[0,1,2,3,4,5,6,7,8,9,10],"text":[-1,-1,5,-1,-1,-1,-1,-1,-1,16,-1],
        \\"styles":[[17],[17],[17],[17],[17],[17],[17],[18],[17],[17],[17]]}}]}
    , .{});
    var opts = Rows{ .cells = true, .labels = true, .links = true, .query = "stars" };
    const results = try extract(a, dom, &.{1}, 8, 10, opts);
    try t.expectEqual(9, results.data.next_offset.?);
    try t.expectEqual(1, results.data.rows.len);
    try t.expectEqual(1, results.anchors.len);
    try t.expectEqual(9, results.anchors[0].id);
    const row = results.data.rows[0];
    try t.expectEqualStrings("/detail", row.href.?);
    try t.expectEqual(1, row.labels.?.len);
    try t.expectEqualStrings("4.5 stars", row.labels.?[0]);
    try t.expectEqual(3, row.cells.?.len);
    try t.expectEqualStrings("East", row.cells.?[0]);
    try t.expectEqualStrings("", row.cells.?[1]);
    try t.expectEqualStrings("$38", row.cells.?[2]);
    opts.query = "secret";
    const filtered = try extract(a, dom, &.{1}, 0, 1, opts);
    try t.expectEqual(0, filtered.data.rows.len);
    try t.expectEqual(0, filtered.anchors.len);
    const plain = (try extract(a, dom, &.{1}, 0, 1, .{})).data.rows[0];
    try t.expect(plain.cells == null and plain.labels == null and plain.href == null);
    try t.expectEqualStrings("East\n$38", plain.text);
}

pub const AXValue = struct {
    value: std.json.Value = .null,

    pub fn str(self: AXValue) S {
        return if (self.value == .string) self.value.string else "";
    }
};

pub const AXNode = struct {
    backendDOMNodeId: ?u32 = null,
    ignored: bool = false,
    role: AXValue = .{},
    name: AXValue = .{},
    value: AXValue = .{},
    properties: []const struct { name: S, value: AXValue } = &.{},

    pub fn has(self: AXNode, key: S) bool {
        for (self.properties) |p| {
            if (eq(p.name, key)) return p.value.value == .bool and p.value.value.bool;
        }
        return false;
    }

    pub fn editable(self: AXNode) bool {
        for (self.properties) |p| {
            if (eq(p.name, "editable")) return p.value.str().len != 0;
        }
        return false;
    }

    pub fn stringProperty(self: AXNode, key: S) ?S {
        for (self.properties) |p| {
            if (!eq(p.name, key)) continue;
            return switch (p.value.value) {
                .string => |value| value,
                .bool => |value| if (value) "true" else "false",
                else => null,
            };
        }
        return null;
    }

    pub fn flag(self: AXNode, key: S) ?bool {
        const state = self.stringProperty(key) orelse return null;
        return if (eq(state, "true")) true else if (eq(state, "false")) false else null;
    }

    fn active(self: AXNode) bool {
        return (self.flag("checked") orelse false) or (self.flag("pressed") orelse false) or (self.flag("selected") orelse false);
    }

    pub fn valueText(self: AXNode, a: Allocator) !?S {
        return switch (self.value.value) {
            .string => |s| s,
            .integer => |v| try std.fmt.allocPrint(a, "{d}", .{v}),
            .float => |v| try std.fmt.allocPrint(a, "{d}", .{v}),
            // Blink omits AXValue on cleared native text controls. Password
            // and payment fields are screened by the caller before readback.
            .null => if (self.editable() and (eq(self.role.str(), "textbox") or eq(self.role.str(), "searchbox") or eq(self.role.str(), "spinbutton"))) "" else null,
            else => null,
        };
    }

    fn interactive(self: AXNode) bool {
        const roles = [_]S{
            "button",        "link",        "textbox",      "searchbox",          "checkbox",   "radio",    "switch",
            "combobox",      "listbox",     "option",       "slider",             "spinbutton", "menuitem", "menuitemcheckbox",
            "menuitemradio", "tab",         "treeitem",     "DisclosureTriangle", "Date",       "DateTime", "InputTime",
            "ColorWell",     "PopUpButton", "toggleButton",
        };
        for (roles) |role| if (eq(self.role.str(), role)) return true;
        return self.has("focusable") or self.editable();
    }
};

pub const AXTree = struct { nodes: []const AXNode };

// Do not deserialize DOM inputValue or store private attributes in refs.
const Nodes = struct {
    backendNodeId: []const u32,
    nodeName: []const i32,
    attributes: []const []const i32,
    parentIndex: []const i32 = &.{},
    isClickable: struct { index: []const u32 = &.{} } = .{},

    fn parent(self: Nodes, i: usize) ?usize {
        if (i >= self.parentIndex.len) return null;
        const p = self.parentIndex[i];
        if (p < 0 or p >= i) return null;
        return @intCast(p);
    }
};

pub const Rect = struct { x: f64, y: f64, width: f64, height: f64 };
const Layout = struct {
    nodeIndex: []const u32 = &.{},
    bounds: []const [4]f64 = &.{},
    text: []const i32 = &.{},
    styles: []const []const i32 = &.{},
};

pub const DOM = struct {
    strings: []const S,
    documents: []const struct { documentURL: i32, title: i32, nodes: Nodes, layout: Layout = .{}, frameId: i32 = -1, scrollOffsetX: f64 = 0, scrollOffsetY: f64 = 0 },

    pub fn str(self: DOM, i: i32) S {
        // CDP encodes an empty string (including boolean attribute values) as -1.
        return if (i >= 0 and i < self.strings.len) self.strings[@intCast(i)] else "";
    }

    /// The first computed style must be visibility. A rendered element need
    /// not intersect the viewport, matching the contract for name/ref waits.
    pub fn rendered(self: DOM, backend_id: u32) !bool {
        if (self.documents.len == 0) return error.PageNotReady;
        const main = self.documents[0];
        const index = std.mem.indexOfScalar(u32, main.nodes.backendNodeId, backend_id) orelse return error.StaleRef;
        const layout = main.layout;
        for (layout.nodeIndex, 0..) |i, j| {
            if (i != index) continue;
            if (j >= layout.bounds.len or j >= layout.styles.len or layout.styles[j].len == 0) return error.InvalidCdpReply;
            const bounds = layout.bounds[j];
            if (bounds[2] > 0 and bounds[3] > 0 and eq(self.str(layout.styles[j][0]), "visible")) return true;
        }
        return false;
    }

    // Some custom checkboxes expose a one-pixel native input. Only allow
    // its own HTML label, with no other action or ambiguous association.
    pub fn checkLabel(self: DOM, backend_id: u32) !?u32 {
        if (self.documents.len == 0) return error.PageNotReady;
        const nodes = self.documents[0].nodes;
        const n = nodes.backendNodeId.len;
        if (n != nodes.nodeName.len or n != nodes.attributes.len or n != nodes.parentIndex.len) return error.InvalidCdpReply;
        const target = std.mem.indexOfScalar(u32, nodes.backendNodeId, backend_id) orelse return null;
        if (!eq(self.str(nodes.nodeName[target]), "INPUT")) return null;
        const attrs = nodes.attributes[target];
        const kind = self.attribute(attrs, "type") orelse return null;
        if (!std.ascii.eqlIgnoreCase(kind, "checkbox") and !std.ascii.eqlIgnoreCase(kind, "radio")) return null;
        const id: S = self.attribute(attrs, "id") orelse "";
        var label: ?usize = null;
        var ancestor = nodes.parent(target);
        while (ancestor) |p| : (ancestor = nodes.parent(p)) {
            if (!eq(self.str(nodes.nodeName[p]), "LABEL")) continue;
            if (self.attribute(nodes.attributes[p], "for")) |key| {
                if (id.len == 0 or !eq(key, id)) return null;
            }
            label = p;
            break;
        }
        if (id.len != 0) for (nodes.attributes, 0..) |other, i| {
            if (i != target and eq(self.attribute(other, "id") orelse "", id)) return null;
            if (!eq(self.str(nodes.nodeName[i]), "LABEL") or !eq(self.attribute(other, "for") orelse "", id)) continue;
            if (label != null and label.? != i) return null;
            label = i;
        };
        const index = label orelse return null;
        var j = index;
        while (j < n) : (j += 1) {
            if (j > index and (nodes.parent(j) orelse break) < index) break;
            if (j == target) continue;
            if (j != index) {
                const tag = self.str(nodes.nodeName[j]);
                for ([_]S{ "#text", "#comment", "SPAN", "DIV", "B", "I", "STRONG", "EM", "SMALL", "BR", "svg", "path" }) |safe| {
                    if (eq(tag, safe)) break;
                } else return null;
                if (std.mem.indexOfScalar(u32, nodes.isClickable.index, @intCast(j)) != null) return null;
            }
            for ([_]S{ "onclick", "href", "tabindex", "contenteditable", "role" }) |key| {
                if (self.attribute(nodes.attributes[j], key) != null) return null;
            }
        }
        const label_id = nodes.backendNodeId[index];
        return if (try self.rendered(label_id)) label_id else null;
    }

    fn attribute(self: DOM, attrs: []const i32, name: S) ?S {
        var i: usize = 0;
        while (i + 1 < attrs.len) : (i += 2) {
            if (eq(self.str(attrs[i]), name)) return self.str(attrs[i + 1]);
        }
        return null;
    }
};

pub const Options = struct {
    offset: usize = 0,
    limit: usize = 100,
    role: S = "",
    name: S = "",
    query: S = "",
    text_offset: usize = 0,
    text_limit: usize = 6000,
    values: bool = false,
    links: bool = false,
    bounds: bool = false,
    viewport_only: bool = false,
    active_only: bool = false,
    viewport: ?Rect = null,
    layout_scale: f64 = 1,
    frame_rect: ?Rect = null,
    frame_id: S = "",
    scope_ref: S = "",
    selector: S = "",
    root_id: ?u32 = null,
};

pub const Element = struct {
    ref: S = "",
    tag: S,
    type: S,
    label: S,
    role: S,
    disabled: bool = false,
    readonly: ?bool = null,
    required: ?bool = null,
    focused: ?bool = null,
    checked: ?S = null,
    pressed: ?S = null,
    expanded: ?bool = null,
    selected: ?bool = null,
    value: ?S = null,
    href: ?S = null,
    bounds: ?Rect = null,
};

pub const Snapshot = struct {
    url: S,
    title: S,
    text: S,
    text_truncated: bool,
    refs: []Element,
    total_refs: usize,
    offset: usize,
    next_offset: ?usize,
    next_text_offset: ?usize = null,
    text_offset: usize = 0,
    viewport: ?Rect = null,
    frame_id: ?S = null,
    partial: ?S = null,
};

pub const Projection = struct { snapshot: Snapshot, ids: []const u32 };

pub fn clip(s: S, max: usize) S {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xc0) == 0x80) n -= 1;
    return s[0..n];
}

pub fn sensitive(kind: S, autocomplete: S, field_name: S) bool {
    for ([_]S{ "password", "hidden", "file" }) |v| if (std.ascii.eqlIgnoreCase(kind, v)) return true;
    for ([_]S{ "password", "one-time-code", "cc-", "webauthn" }) |v| {
        if (std.ascii.findIgnoreCase(autocomplete, v) != null) return true;
    }
    for ([_]S{ "password", "passcode", "passwd", "secret", "cvv", "cvc", "cardnumber", "card-number", "otp", "token" }) |v| {
        if (std.ascii.findIgnoreCase(field_name, v) != null) return true;
    }
    return std.ascii.eqlIgnoreCase(field_name, "pin");
}

pub fn isField(tag: S, role: S) bool {
    for ([_]S{ "input", "textarea", "select" }) |v| if (std.ascii.eqlIgnoreCase(tag, v)) return true;
    for ([_]S{ "textbox", "searchbox", "combobox", "spinbutton", "slider" }) |v| if (eq(role, v)) return true;
    return false;
}

pub fn safeLink(href: ?S) ?S {
    const s = std.mem.trim(u8, href orelse return null, " \t\r\n");
    if (s.len == 0 or s.len > 1024) return null;
    if (std.mem.indexOfScalar(u8, s, ':') != null and !std.ascii.startsWithIgnoreCase(s, "https:") and
        !std.ascii.startsWithIgnoreCase(s, "http:")) return null;
    return s;
}

// Keep offsets in bytes of the filtered UTF-8 stream. Account for the newline
// between runs even when that newline falls exactly on a page boundary.
const Text = struct {
    bytes: std.ArrayList(u8) = .empty,
    seen: usize = 0,
    done: bool = false,

    fn put(self: *Text, a: Allocator, s: S, options: Options) !void {
        if (self.done or options.text_limit == 0) return;
        const skip = options.text_offset -| self.seen;
        self.seen += s.len;
        if (skip >= s.len) return;
        if (s[skip] & 0xc0 == 0x80) return error.InvalidTextOffset;
        const part = clip(s[skip..], options.text_limit -| self.bytes.items.len);
        try self.bytes.appendSlice(a, part);
        self.done = part.len < s.len - skip;
    }

    fn add(self: *Text, a: Allocator, s: S, options: Options) !void {
        if (s.len == 0 or self.done or options.text_limit == 0 or !matches(s, options.query)) return;
        if (self.seen > 0) try self.put(a, "\n", options);
        try self.put(a, s, options);
    }
};

fn matches(value: S, query: S) bool {
    return query.len == 0 or std.ascii.findIgnoreCase(value, query) != null;
}

fn overlaps(box: Rect, clip_rect: Rect) bool {
    return box.x < clip_rect.x + clip_rect.width and box.y < clip_rect.y + clip_rect.height and
        box.x + box.width > clip_rect.x and box.y + box.height > clip_rect.y;
}

fn inView(box: Rect, viewport: Rect) bool {
    return box.width > 0 and box.height > 0 and box.x < viewport.width and box.y < viewport.height and
        box.x + box.width > 0 and box.y + box.height > 0;
}

// A single MCP text item must still fit clients which clip large tool results.
// Budget against escaped JSON, not the number of nodes. ID space is reserved
// before publication so a ref never points at an item that got dropped.
pub fn bound(a: Allocator, projection: *Projection) !void {
    const out = &projection.snapshot;
    const refs = out.refs;
    out.refs = &.{};
    var size: usize = 256; // envelope, pagination metadata and optional fields
    const text = out.text;
    out.text = "";
    const meta = try std.json.Stringify.valueAlloc(a, out.*, .{ .emit_null_optional_fields = false });
    size += meta.len;
    const max_bytes = 15_000;
    var keep = text.len;
    while (true) {
        const prefix = clip(text, keep);
        const json = try std.json.Stringify.valueAlloc(a, prefix, .{});
        if (size + json.len <= max_bytes - 3500 or keep == 0) {
            if (prefix.len < text.len) {
                out.text_truncated = true;
                out.next_text_offset = out.text_offset + prefix.len;
            }
            out.text = prefix;
            size += json.len;
            break;
        }
        keep = keep * 3 / 4;
    }
    var n: usize = 0;
    for (refs) |item| {
        const serialized = try std.json.Stringify.valueAlloc(a, item, .{ .emit_null_optional_fields = false });
        size += serialized.len + 18;
        if (n > 0 and size > max_bytes) break;
        n += 1;
    }
    out.refs = refs[0..n];
    projection.ids = projection.ids[0..n];
    if (n < refs.len) out.next_offset = out.offset + n;
}

// DOMSnapshot remains small on many pages where Blink's AX response has
// already crossed the transport limit. Use only rendered runs and simple
// native controls. Do not guess form values, disabled ancestors or focus.
fn nativeRole(tag: S, kind: S) S {
    if (eq(tag, "A")) return "link";
    if (eq(tag, "BUTTON") or eq(tag, "SUMMARY")) return "button";
    if (eq(tag, "SELECT")) return "combobox";
    if (eq(tag, "TEXTAREA")) return "textbox";
    if (eq(tag, "IFRAME")) return "Iframe";
    if (eq(tag, "CANVAS")) return "Canvas";
    if (eq(tag, "INPUT")) {
        for ([_]S{ "checkbox", "radio" }) |v| if (std.ascii.eqlIgnoreCase(kind, v)) return v;
        for ([_]S{ "button", "submit", "reset", "image", "file" }) |v| if (std.ascii.eqlIgnoreCase(kind, v)) return "button";
        if (std.ascii.eqlIgnoreCase(kind, "number")) return "spinbutton";
        if (std.ascii.eqlIgnoreCase(kind, "search")) return "searchbox";
        if (std.ascii.eqlIgnoreCase(kind, "range")) return "slider";
        return "textbox";
    }
    return "generic";
}

const Path = struct {
    scoped: bool = false,
    private_text: bool = false,
    hidden: bool = false,
};

fn paths(a: Allocator, dom: DOM, nodes: Nodes, scope: ?u32) ![]Path {
    const list = try a.alloc(Path, nodes.backendNodeId.len);
    var found = scope == null;
    for (list, 0..) |*path, i| {
        const parent = nodes.parent(i);
        const ancestor: Path = if (parent) |p| list[p] else .{ .scoped = scope == null };
        const root = scope == nodes.backendNodeId[i];
        found = found or root;
        const attrs = nodes.attributes[i];
        const tag = dom.str(nodes.nodeName[i]);
        path.* = .{
            .scoped = ancestor.scoped or root,
            .private_text = ancestor.private_text or eq(tag, "TEXTAREA") or eq(tag, "INPUT") or
                eq(tag, "SELECT") or eq(dom.attribute(attrs, "role") orelse "", "textbox") or
                (if (dom.attribute(attrs, "contenteditable")) |attr| !std.ascii.eqlIgnoreCase(attr, "false") else false),
            .hidden = ancestor.hidden or eq(dom.attribute(attrs, "aria-hidden") orelse "", "true"),
        };
    }
    if (!found) return error.StaleRef;
    return list;
}

fn fromLayout(a: Allocator, dom: DOM, nodes: Nodes, layout: Layout, ancestry: []const Path) !AXTree {
    if (layout.nodeIndex.len != layout.text.len) return error.InvalidCdpReply;
    const missing = std.math.maxInt(u32);
    const positions = try a.alloc(u32, nodes.backendNodeId.len);
    @memset(positions, missing);
    defer a.free(positions);
    var items: std.ArrayList(AXNode) = .empty;
    for (layout.nodeIndex, 0..) |i, j| {
        if (i >= positions.len) return error.InvalidCdpReply;
        if (!ancestry[i].scoped or ancestry[i].hidden) continue;
        if (j < layout.styles.len and layout.styles[j].len > 0 and
            !eq(dom.str(layout.styles[j][0]), "visible")) continue;
        const tag = dom.str(nodes.nodeName[i]);
        const attrs = nodes.attributes[i];
        const is_text = eq(tag, "#text");
        const role = if (is_text) "StaticText" else dom.attribute(attrs, "role") orelse nativeRole(tag, dom.attribute(attrs, "type") orelse "");
        const name = if (is_text) dom.str(layout.text[j]) else dom.attribute(attrs, "aria-label") orelse dom.attribute(attrs, "alt") orelse "";
        if (is_text) {
            if (ancestry[i].private_text or name.len == 0) continue;
            // Use the first rendered descendant as a short fallback name.
            var p = nodes.parent(i);
            var depth: usize = 0;
            while (p) |k| : (depth += 1) {
                if (depth >= 16 or !ancestry[k].scoped) break;
                const index = positions[k];
                if (index != missing) {
                    const candidate = &items.items[index];
                    if (candidate.interactive() and candidate.name.str().len == 0) {
                        candidate.name.value = .{ .string = name };
                        break;
                    }
                }
                p = nodes.parent(k);
            }
        }
        positions[i] = @intCast(items.items.len);
        try items.append(a, .{
            .backendDOMNodeId = nodes.backendNodeId[i],
            .role = .{ .value = .{ .string = role } },
            .name = .{ .value = .{ .string = name } },
        });
    }
    return .{ .nodes = items.items };
}

pub fn project(a: Allocator, dom: DOM, tree: ?AXTree, options: Options) !Projection {
    if (dom.documents.len == 0) return error.PageNotReady;
    const doc = if (options.frame_id.len == 0) dom.documents[0] else for (dom.documents) |d| {
        if (eq(dom.str(d.frameId), options.frame_id)) break d;
    } else return error.FrameNotFound;
    const nodes = doc.nodes;
    if (nodes.backendNodeId.len != nodes.nodeName.len or nodes.attributes.len != nodes.nodeName.len)
        return error.InvalidCdpReply;

    const ancestry = try paths(a, dom, nodes, options.root_id);
    defer a.free(ancestry);
    const ax = tree orelse try fromLayout(a, dom, nodes, doc.layout, ancestry);
    var by_id: std.AutoHashMapUnmanaged(u32, *const AXNode) = .empty;
    defer by_id.deinit(a);
    for (ax.nodes) |*node| {
        if (node.ignored or eq(node.role.str(), "InlineTextBox")) continue;
        if (node.backendDOMNodeId) |id| try by_id.put(a, id, node);
    }

    const layout = doc.layout;
    var boxes: std.AutoHashMapUnmanaged(u32, Rect) = .empty;
    defer boxes.deinit(a);
    if (options.viewport) |viewport| {
        if (layout.nodeIndex.len != layout.bounds.len) return error.InvalidCdpReply;
        if (options.bounds or options.viewport_only) for (layout.nodeIndex, layout.bounds) |i, b| {
            // DOMSnapshot uses layout pixels. Pointer events and DOM.getBoxModel
            // use viewport CSS pixels, including on HiDPI displays.
            const scale = options.layout_scale;
            const x0 = if (options.frame_rect) |f| f.x - doc.scrollOffsetX / scale else -viewport.x;
            const y0 = if (options.frame_rect) |f| f.y - doc.scrollOffsetY / scale else -viewport.y;
            try boxes.put(a, i, .{ .x = b[0] / scale + x0, .y = b[1] / scale + y0, .width = b[2] / scale, .height = b[3] / scale });
        };
    }
    var text: Text = .{};
    var elements: std.ArrayList(Element) = .empty;
    var ids: std.ArrayList(u32) = .empty;
    var count: usize = 0;
    var clickables = nodes.isClickable.index;
    for (nodes.backendNodeId, 0..) |id, i| {
        while (clickables.len > 0 and clickables[0] < i) clickables = clickables[1..];
        if (!ancestry[i].scoped) continue;
        const node = by_id.get(id) orelse continue;
        const box = boxes.get(@intCast(i));
        if (options.viewport_only and !inView(box orelse continue, options.viewport orelse return error.InvalidArgs)) continue;
        if (options.viewport_only) if (options.frame_rect) |frame| {
            if (!overlaps(box orelse continue, frame)) continue;
        };
        const role = node.role.str();
        const name = std.mem.trim(u8, node.name.str(), " \r\n\t");
        if (eq(role, "StaticText")) {
            if (!ancestry[i].private_text) try text.add(a, name, options);
            continue;
        }
        const tag = dom.str(nodes.nodeName[i]);
        if (tag.len == 0 or tag[0] == '#') continue;
        if (!node.interactive() and !(clickables.len > 0 and clickables[0] == i) and
            !std.ascii.eqlIgnoreCase(tag, "canvas") and !std.ascii.eqlIgnoreCase(tag, "iframe")) continue;
        if (options.role.len != 0 and !eq(options.role, role)) continue;
        if (options.active_only and !node.active()) continue;
        const attrs = nodes.attributes[i];
        const label = if (name.len != 0) name else dom.attribute(attrs, "placeholder") orelse dom.attribute(attrs, "title") orelse "";
        if (options.name.len != 0 and !eq(options.name, label)) continue;
        if (!matches(label, options.query)) continue;
        count += 1;
        if (count <= options.offset or elements.items.len >= options.limit) continue;
        var item: Element = .{
            .tag = try std.ascii.allocLowerString(a, clip(tag, 64)),
            .type = clip(dom.attribute(attrs, "type") orelse "", 64),
            .label = clip(label, 256),
            .role = clip(role, 64),
            .disabled = node.has("disabled") or dom.attribute(attrs, "disabled") != null,
            .bounds = if (options.bounds) box else null,
            .href = if (options.links) safeLink(dom.attribute(attrs, "href")) else null,
        };
        if (options.values and isField(tag, role) and !sensitive(item.type, dom.attribute(attrs, "autocomplete") orelse "", dom.attribute(attrs, "name") orelse "") and
            !sensitive("", "", dom.attribute(attrs, "id") orelse "") and !sensitive("", "", name))
        {
            if (try node.valueText(a)) |s| item.value = clip(s, 256);
        }
        if (node.has("readonly")) item.readonly = true;
        if (node.has("required")) item.required = true;
        if (node.has("focused")) item.focused = true;
        item.checked = node.stringProperty("checked");
        item.pressed = node.stringProperty("pressed");
        item.expanded = node.flag("expanded");
        item.selected = node.flag("selected");
        try elements.append(a, item);
        try ids.append(a, id);
    }
    const end = options.offset +| elements.items.len;
    return .{
        .ids = ids.items,
        .snapshot = .{
            .url = clip(dom.str(doc.documentURL), 2048),
            .title = clip(dom.str(doc.title), 512),
            .text = text.bytes.items,
            .text_truncated = text.done,
            .text_offset = options.text_offset,
            .next_text_offset = if (text.done) options.text_offset + text.bytes.items.len else null,
            .refs = elements.items,
            .total_refs = count,
            .offset = options.offset,
            .next_offset = if (end < count and options.limit != 0) end else null,
            .viewport = options.viewport,
            .frame_id = if (options.frame_id.len == 0) null else options.frame_id,
            .partial = if (tree == null) "AX size limit reached. Using rendered text and approximate labels without field values." else null,
        },
    };
}

/// If DOM metadata alone was oversized, retain the available AX order and
/// backend ids. Without attributes we cannot positively identify safe input
/// values or hrefs and therefore omit them, even under explicit opt-in.
pub fn projectAccessible(a: Allocator, ax: AXTree, options: Options) !Projection {
    if (options.viewport_only) return error.SnapshotTooLarge;
    var elements: std.ArrayList(Element) = .empty;
    var ids: std.ArrayList(u32) = .empty;
    var text: Text = .{};
    var count: usize = 0;
    var title: S = "";
    var url: S = "";
    for (ax.nodes) |node| {
        if (node.ignored) continue;
        const role = node.role.str();
        const name = std.mem.trim(u8, node.name.str(), " \t\r\n");
        if (eq(role, "RootWebArea")) {
            title = clip(name, 512);
            url = clip(node.stringProperty("url") orelse "", 2048);
            continue;
        }
        if (eq(role, "StaticText")) {
            if (!node.editable()) try text.add(a, name, options);
            continue;
        }
        const id = node.backendDOMNodeId orelse continue;
        if (!node.interactive() and !eq(role, "Canvas") and !eq(role, "Iframe")) continue;
        if (options.role.len > 0 and !eq(options.role, role)) continue;
        if (options.active_only and !node.active()) continue;
        if (options.name.len > 0 and !eq(options.name, name)) continue;
        if (!matches(name, options.query)) continue;
        count += 1;
        if (count <= options.offset or elements.items.len >= options.limit) continue;
        try elements.append(a, .{
            .tag = "",
            .type = "",
            .label = clip(name, 256),
            .role = clip(role, 64),
            .disabled = node.has("disabled"),
            .checked = node.stringProperty("checked"),
            .pressed = node.stringProperty("pressed"),
            .expanded = node.flag("expanded"),
            .selected = node.flag("selected"),
            .focused = if (node.has("focused")) true else null,
        });
        try ids.append(a, id);
    }
    const end = options.offset +| elements.items.len;
    return .{ .ids = ids.items, .snapshot = .{
        .url = url,
        .title = title,
        .text = text.bytes.items,
        .text_truncated = text.done,
        .text_offset = options.text_offset,
        .next_text_offset = if (text.done) options.text_offset + text.bytes.items.len else null,
        .refs = elements.items,
        .total_refs = count,
        .offset = options.offset,
        .next_offset = if (end < count and options.limit != 0) end else null,
        .viewport = options.viewport,
        .frame_id = if (options.frame_id.len > 0) options.frame_id else null,
        .partial = "DOM size limit reached. Accessibility order only. Layout, attributes and values omitted.",
    } };
}

pub const Row = struct {
    index: usize,
    tag: S,
    text: S,
    truncated: bool,
    href: ?S = null,
    link_ref: ?S = null,
    labels: ?[]const S = null,
    cells: ?[]const S = null,
};

pub const Extraction = struct {
    url: S,
    title: S,
    total_matches: usize,
    next_offset: ?usize,
    rows: []Row,
};

pub const Rows = struct {
    limit: usize = 30,
    text_limit: usize = 700,
    query: S = "",
    links: bool = false,
    cells: bool = false,
    labels: bool = false,
};

pub const Extracted = struct {
    data: Extraction,
    // Backend ids never cross the tool boundary. Only retained, visible
    // anchors can receive a ref, even when many matches were filtered out.
    anchors: []const Anchor,
    pub const Anchor = struct { row: usize, id: u32 };
};

const RowDetails = struct {
    cells: std.ArrayList(S) = .empty,
    labels: std.ArrayList(S) = .empty,
    label_bytes: usize = 0,
    current: ?usize = null,
    start: usize = 0,
    truncated: bool = false,

    fn beginCell(self: *RowDetails, tag: S, role: S, i: usize, start: usize) void {
        if (self.current != null) return;
        if (eq(tag, "TD") or eq(tag, "TH") or eq(role, "cell") or eq(role, "gridcell") or eq(role, "columnheader") or eq(role, "rowheader")) {
            self.current = i;
            self.start = start;
        }
    }

    fn endCell(self: *RowDetails, a: Allocator, text: S) !void {
        if (self.current == null) return;
        self.current = null;
        if (self.cells.items.len >= 64) {
            self.truncated = true;
            return;
        }
        // Preserve an empty column. A cell with nested spans is one item.
        const value = std.mem.trim(u8, text[self.start..], " \n");
        const cell = try a.dupe(u8, value);
        std.mem.replaceScalar(u8, cell, '\n', ' ');
        try self.cells.append(a, cell);
    }

    fn addLabel(self: *RowDetails, a: Allocator, raw: S, max: usize) !void {
        const label = std.mem.trim(u8, raw, " \t\r\n");
        if (label.len == 0) return;
        for (self.labels.items) |other| if (eq(other, label)) return;
        const part = clip(label, @min(256, max -| self.label_bytes));
        if (label.len != part.len or self.labels.items.len == 32) self.truncated = true;
        if (part.len == 0 or self.labels.items.len == 32) return;
        self.label_bytes += part.len;
        try self.labels.append(a, part);
    }
};

/// Index a bounded page of CSS matches against one rendered DOM snapshot.
/// Match offsets include hidden/empty rows, but those rows return no data.
pub fn extract(a: Allocator, dom: DOM, ids: []const u32, offset: usize, total: usize, opts: Rows) !Extracted {
    if (dom.documents.len == 0) return error.PageNotReady;
    const doc = dom.documents[0];
    const nodes = doc.nodes;
    const n = nodes.backendNodeId.len;
    if (n != nodes.nodeName.len or n != nodes.attributes.len or n != nodes.parentIndex.len) return error.InvalidCdpReply;
    const view = try paths(a, dom, nodes, null);
    const layout = doc.layout;
    if (layout.nodeIndex.len != layout.text.len) return error.InvalidCdpReply;
    const runs = try a.alloc(?S, n);
    @memset(runs, null);
    for (layout.nodeIndex, 0..) |i, j| {
        if (i >= n) return error.InvalidCdpReply;
        if (view[i].hidden or view[i].private_text) continue;
        if (j < layout.styles.len and layout.styles[j].len > 0 and !eq(dom.str(layout.styles[j][0]), "visible")) continue;
        runs[i] = dom.str(layout.text[j]);
    }
    var positions: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (nodes.backendNodeId, 0..) |id, i| try positions.put(a, id, i);
    var rows: std.ArrayList(Row) = .empty;
    var anchors: std.ArrayList(Extracted.Anchor) = .empty;
    const url = clip(dom.str(doc.documentURL), 2048);
    const title = clip(dom.str(doc.title), 512);
    var bytes: usize = (try std.json.Stringify.valueAlloc(a, .{ .url = url, .title = title }, .{})).len;
    var next = offset;
    var visited: usize = 0;
    for (ids) |id| {
        if (rows.items.len == opts.limit or visited >= 500_000) break;
        const i = positions.get(id) orelse return error.StaleRef;
        var text: Text = .{};
        var href: ?S = null;
        var anchor: ?u32 = null;
        var details: RowDetails = .{};
        var matched = opts.query.len == 0;
        var j = i;
        while (j < n) : (j += 1) {
            // DOMSnapshot is in document preorder. A sibling or any ancestor's
            // sibling has a parent before the start of this subtree.
            const parent = nodes.parent(j);
            if (j > i and (parent orelse break) < i) break;
            if (details.current) |cell| {
                if (parent == null or parent.? < cell) try details.endCell(a, text.bytes.items);
            }
            visited += 1;
            const run = runs[j] orelse continue;
            const tag = dom.str(nodes.nodeName[j]);
            const attrs = nodes.attributes[j];
            if (opts.links and href == null and (eq(tag, "A") or eq(tag, "AREA"))) {
                href = safeLink(dom.attribute(attrs, "href"));
                if (href != null) anchor = nodes.backendNodeId[j];
            }
            if (eq(tag, "#text")) {
                if (!matched and matches(run, opts.query)) matched = true;
                try text.add(a, std.mem.trim(u8, run, " \t\r\n"), .{ .text_limit = opts.text_limit });
            } else {
                if (opts.cells and !text.done) details.beginCell(tag, dom.attribute(attrs, "role") orelse "", j, text.bytes.items.len);
                if (opts.labels) {
                    const label = dom.attribute(attrs, "aria-label") orelse dom.attribute(attrs, "alt") orelse dom.attribute(attrs, "title") orelse "";
                    if (!matched and matches(label, opts.query)) matched = true;
                    try details.addLabel(a, label, opts.text_limit);
                }
            }
            if (text.done and matched and (!opts.links or href != null) and !opts.labels) break;
        }
        try details.endCell(a, text.bytes.items);
        const has_content = text.bytes.items.len > 0 or href != null or details.cells.items.len > 0 or details.labels.items.len > 0;
        if (has_content and (matched or matches(text.bytes.items, opts.query) or matches(href orelse "", opts.query))) {
            var item = Row{
                .index = next,
                .tag = try std.ascii.allocLowerString(a, clip(dom.str(nodes.nodeName[i]), 64)),
                .text = text.bytes.items,
                .truncated = text.done or details.truncated,
                .href = href,
                .cells = if (details.cells.items.len > 0) details.cells.items else null,
                .labels = if (details.labels.items.len > 0) details.labels.items else null,
            };
            // Include escaped UTF-8 and reserve the link_ref field before publishing.
            const reserve: usize = if (anchor == null) 1 else 34;
            var len = (try std.json.Stringify.valueAlloc(a, item, .{ .emit_null_optional_fields = false })).len + reserve;
            if (bytes + len > 14000) {
                if (rows.items.len != 0) break;
                item.truncated = true;
                item.cells = null;
                item.labels = null;
                len = (try std.json.Stringify.valueAlloc(a, item, .{ .emit_null_optional_fields = false })).len + reserve;
            }
            if (anchor) |key| try anchors.append(a, .{ .row = rows.items.len, .id = key });
            try rows.append(a, item);
            bytes += len;
        }
        next += 1;
    }
    return .{
        .data = .{ .url = url, .title = title, .total_matches = total, .next_offset = if (next < total) next else null, .rows = rows.items },
        .anchors = anchors.items,
    };
}

test "browser MCP snapshot uses DOM order, keeps hidden nodes and field values private, and pages accessible controls" {
    const DomFixture =
        \\{"strings":["https://example.com","INPUT","type","password","value","secret","BUTTON","disabled","#text"],
        \\"documents":[{"documentURL":0,"title":-1,"nodes":{"backendNodeId":[1,2,3,4,5],"nodeName":[8,1,6,6,8],
        \\"attributes":[[],[2,3,4,5],[7,-1],[],[]]}}]}
    ;
    const AxFixture =
        \\{"nodes":[
        \\{"backendDOMNodeId":5,"role":{"value":"StaticText"},"name":{"value":"World"}},
        \\{"backendDOMNodeId":4,"role":{"value":"button"},"name":{"value":"Hidden"},"ignored":true},
        \\{"backendDOMNodeId":3,"role":{"value":"button"},"name":{"value":"Save"}},
        \\{"backendDOMNodeId":2,"role":{"value":"textbox"},"name":{"value":"Passphrase"},"value":{"value":"secret"}},
        \\{"backendDOMNodeId":1,"role":{"value":"StaticText"},"name":{"value":"Hello"}}]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dom = try std.json.parseFromSliceLeaky(DOM, a, DomFixture, .{});
    const ax = try std.json.parseFromSliceLeaky(AXTree, a, AxFixture, .{ .ignore_unknown_fields = true });
    const first = (try project(a, dom, ax, .{ .limit = 1 })).snapshot;
    try std.testing.expectEqualStrings("", first.title);
    try std.testing.expectEqualStrings("Hello\nWorld", first.text);
    try std.testing.expectEqual(@as(usize, 2), first.total_refs);
    try std.testing.expectEqualStrings("password", first.refs[0].type);
    try std.testing.expect(std.mem.indexOf(u8, try std.json.Stringify.valueAlloc(a, first, .{}), "secret") == null);
    const second = try project(a, dom, ax, .{ .offset = first.next_offset.? });
    try std.testing.expectEqualSlices(u32, &.{3}, second.ids);
    try std.testing.expect(second.snapshot.refs[0].disabled and second.snapshot.next_offset == null);
    const filtered = try project(a, dom, ax, .{ .role = "button", .name = "Save" });
    try std.testing.expectEqualSlices(u32, &.{3}, filtered.ids);
    try std.testing.expectEqualStrings("提交", clip("提交表单", 8));
}

test "browser snapshot fallback keeps rendered controls in scope and protects fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dom = try std.json.parseFromSliceLeaky(DOM, a,
        \\{"strings":["https://example.com","MAIN","BUTTON","#text","Save","TEXTAREA","Private","Outside","visible","hidden"],
        \\"documents":[{"documentURL":0,"title":-1,"nodes":{"backendNodeId":[1,2,3,4,5,6,7],
        \\"nodeName":[3,1,2,3,5,3,3],"parentIndex":[-1,-1,1,2,1,4,1],"attributes":[[],[],[],[],[],[],[]]},
        \\"layout":{"nodeIndex":[0,1,2,3,4,5,6],"text":[7,-1,-1,4,-1,6,6],"styles":[[8],[8],[8],[8],[8],[8],[9]]}}]}
    , .{});
    const fallback = try project(a, dom, null, .{ .root_id = 2, .values = true });
    try std.testing.expect(fallback.snapshot.partial != null);
    try std.testing.expectEqualStrings("Save", fallback.snapshot.text);
    try std.testing.expectEqualStrings("Save", fallback.snapshot.refs[0].label);
    try std.testing.expectEqualSlices(u32, &.{ 3, 5 }, fallback.ids);
    try std.testing.expect(fallback.snapshot.refs[1].value == null);
    try std.testing.expectError(error.StaleRef, project(a, dom, null, .{ .root_id = 91 }));
    const ax = try std.json.parseFromSliceLeaky(AXTree, a,
        \\{"nodes":[{"role":{"value":"StaticText"},"name":{"value":"Result"}},{"backendDOMNodeId":8,"role":{"value":"textbox"},"name":{"value":"Login"},"value":{"value":"Private"}}]}
    , .{});
    const no_dom = try projectAccessible(a, ax, .{ .values = true });
    try std.testing.expect(no_dom.snapshot.partial != null);
    try std.testing.expectEqualStrings("Result", no_dom.snapshot.text);
    try std.testing.expectEqualSlices(u32, &.{8}, no_dom.ids);
    try std.testing.expect(no_dom.snapshot.refs[0].value == null);
}

test "browser snapshot pagination makes progress over escaped and multibyte lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = [_]AXNode{
        .{ .role = .{ .value = .{ .string = "StaticText" } }, .name = .{ .value = .{ .string = "猫🐱" } } },
        .{ .role = .{ .value = .{ .string = "StaticText" } }, .name = .{ .value = .{ .string = "天气☀" } } },
    };
    var offset: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        var result = try projectAccessible(a, .{ .nodes = &nodes }, .{ .text_limit = 4, .text_offset = offset });
        try bound(a, &result);
        try out.appendSlice(a, result.snapshot.text);
        const next = result.snapshot.next_text_offset orelse break;
        try std.testing.expect(next > offset);
        offset = next;
    }
    try std.testing.expectEqualStrings("猫🐱\n天气☀", out.items);
    try std.testing.expectError(error.InvalidTextOffset, projectAccessible(a, .{ .nodes = &nodes }, .{ .text_offset = 1 }));
    const escaped: [15000]u8 = @splat(1);
    const rows = [_]AXNode{.{ .role = .{ .value = .{ .string = "StaticText" } }, .name = .{ .value = .{ .string = &escaped } } }};
    var big = try projectAccessible(a, .{ .nodes = &rows }, .{ .text_limit = 20000 });
    try bound(a, &big);
    try std.testing.expect(big.snapshot.text_truncated and big.snapshot.next_text_offset.? > 0);
    try std.testing.expect((try std.json.Stringify.valueAlloc(a, big.snapshot, .{})).len < 15000);
}
