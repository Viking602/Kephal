//! Bounded photo cache for the authors currently painted in GitHub views.
const std = @import("std");
const ui = @import("ui");
const decode = @import("rich").image_decode;
const Io = std.Io;
const allocator = std.heap.smp_allocator;

pub fn normalized(login: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, login, " \t\r\n"), "@"), " \t\r\n");
}
pub fn validLogin(login: []const u8) bool {
    if (login.len == 0 or login.len > 39 or !std.ascii.isAlphanumeric(login[0]) or !std.ascii.isAlphanumeric(login[login.len - 1]) or std.ascii.eqlIgnoreCase(login, "you") or std.ascii.eqlIgnoreCase(login, "ghost")) return false;
    for (login) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return true;
}
fn download(io: Io, login: []const u8) anyerror!decode.DecodedImage {
    const limit = 512 << 10;
    var address: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&address, "https://avatars.githubusercontent.com/{s}?s=96", .{login});
    var uri = try std.Uri.parse(path);
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    client.now = Io.Clock.real.now(io);
    try client.ca_bundle.rescan(allocator, io, client.now.?);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (0..4) |_| {
        var host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const host = (try Io.net.HostName.fromUri(uri, &host_buf)).bytes;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or (uri.port orelse 443) != 443 or uri.user != null or uri.password != null or !(std.ascii.eqlIgnoreCase(host, "github.com") or std.ascii.endsWithIgnoreCase(host, ".githubusercontent.com"))) return error.InvalidAvatarHost;
        var request = try client.request(.GET, uri, .{ .redirect_behavior = .unhandled, .headers = .{ .accept_encoding = .{ .override = "identity" } } });
        defer request.deinit();
        try request.sendBodiless();
        var response = try request.receiveHead(&.{});
        const status = @backingInt(response.head.status);
        if (status >= 300 and status < 400) {
            const location = response.head.location orelse return error.InvalidAvatar;
            if (location.len > 8192) return error.InvalidAvatar;
            var storage = try arena.allocator().alloc(u8, location.len + 16384);
            @memcpy(storage[0..location.len], location);
            uri = try uri.resolveInPlace(location.len, &storage);
            continue;
        }
        if (status != 200 or (response.head.content_length orelse 0) > limit) return error.InvalidAvatar;
        var transfer: [4096]u8 = undefined;
        const bytes = try response.reader(&transfer).allocRemaining(allocator, .limited(limit));
        defer allocator.free(bytes);
        var image = try decode.decode(allocator, bytes);
        errdefer image.deinit(allocator);
        try decode.downscaleToFit(allocator, &image, 96, 96);
        return image;
    }
    return error.TooManyRedirects;
}

pub const Photo = struct { texture: u64, width: u32, height: u32 };
const Entry = struct {
    name: [39]u8 = undefined,
    len: u8 = 0,
    used: u64 = 0,
    loading: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    bitmap: ?decode.DecodedImage = null,
    photo: ?Photo = null,
    fn release(e: *Entry, renderer: *ui.vk_renderer.Renderer) void {
        if (e.bitmap) |*img| img.deinit(allocator);
        if (e.photo) |p| renderer.resources.drop(p.texture) catch {};
        e.* = .{};
    }
};
fn fetch(io: Io, e: *Entry) void {
    defer e.done.store(true, .release);
    const Result = union(enum) { photo: anyerror!decode.DecodedImage, deadline: Io.Cancelable!void };
    var storage: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &storage);
    defer while (select.cancel()) |v| {
        if (v == .photo) if (v.photo) |img| {
            var discarded = img;
            discarded.deinit(allocator);
        } else |_| {};
    };
    select.concurrent(.deadline, Io.sleep, .{ io, .fromSeconds(8), .awake }) catch return;
    select.concurrent(.photo, download, .{ io, e.name[0..e.len] }) catch return;
    const result = select.await() catch return;
    if (result == .photo) e.bitmap = result.photo catch null;
}

pub const Cache = struct {
    threads: Io.Threaded,
    group: Io.Group = .init,
    entries: [128]Entry = @splat(.{}),
    upload_version: u64 = 0,
    renderer: *ui.vk_renderer.Renderer,
    pub fn create(a: std.mem.Allocator, r: *ui.vk_renderer.Renderer) !*Cache {
        const self = try a.create(Cache);
        self.* = .{ .threads = Io.Threaded.init(allocator, .{ .concurrent_limit = .limited(16) }), .renderer = r };
        return self;
    }
    pub fn destroy(self: *Cache, a: std.mem.Allocator) void {
        self.group.cancel(self.threads.io());
        for (&self.entries) |*e| e.release(self.renderer);
        self.threads.deinit();
        a.destroy(self);
    }
    fn pollVisible(c: *ui.widgets.UiContext) void {
        // Worker completions are consumed on the UI thread. Only visible, outstanding
        // requests arm a timer. No GPU upload occurs until new pixels are available.
        if (!c.scheduler.window_visible or c.scheduler.modal_occludes_workbench) return;
        const deadline = c.now + 0.25;
        if (c.next_wake_at == 0 or deadline < c.next_wake_at) c.next_wake_at = deadline;
    }
    pub fn get(self: *Cache, c: *ui.widgets.UiContext, login: []const u8) !?Photo {
        if (!validLogin(login)) return null;
        var slot: ?*Entry = null;
        var running: usize = 0;
        for (&self.entries) |*e| {
            if (e.loading and e.done.load(.acquire)) e.loading = false;
            if (e.loading) running += 1;
            if (e.len != 0 and std.ascii.eqlIgnoreCase(e.name[0..e.len], login)) {
                e.used = c.serial;
                if (e.loading) {
                    pollVisible(c);
                    return null;
                }
                if (e.bitmap) |*img| {
                    const r = self.renderer;
                    if (r.cb == null) try r.begin();
                    const handle = try r.uploadImage(0, img.width, img.height, 2, .{ .x = 0, .y = 0, .w = img.width, .h = img.height }, img.pixels, @as(usize, img.width) * 4);
                    e.photo = .{ .texture = handle, .width = img.width, .height = img.height };
                    self.upload_version +%= 1;
                    img.deinit(allocator);
                    e.bitmap = null;
                }
                return e.photo;
            }
            if (!e.loading and (slot == null or e.used < slot.?.used)) slot = e;
        }
        if (running >= 4) {
            pollVisible(c);
            return null;
        }
        const e = slot orelse return null;
        if (e.len != 0 and e.used == c.serial) return null;
        e.release(self.renderer);
        e.len = @intCast(login.len);
        @memcpy(e.name[0..login.len], login);
        e.used = c.serial;
        const io = self.threads.io();
        self.group.concurrent(io, fetch, .{ io, e }) catch return null;
        e.loading = true;
        pollVisible(c);
        return null;
    }
};
