//! Bounded photo cache for the authors currently painted in GitHub views.
const std = @import("std");
const ui = @import("ui");
const decode = @import("rich").image_decode;
const Io = std.Io;
const http = @import("app").http;
const allocator = std.heap.smp_allocator;

pub fn normalized(login: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, login, " \t\r\n"), "@"), " \t\r\n");
}
pub fn validLogin(login: []const u8) bool {
    if (login.len == 0 or login.len > 39 or !std.ascii.isAlphanumeric(login[0]) or !std.ascii.isAlphanumeric(login[login.len - 1]) or std.ascii.eqlIgnoreCase(login, "you") or std.ascii.eqlIgnoreCase(login, "ghost")) return false;
    for (login) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return true;
}
fn githubHost(_: Io, host: Io.net.HostName) !?Io.net.IpAddress {
    if (!std.ascii.eqlIgnoreCase(host.bytes, "github.com") and
        !std.ascii.endsWithIgnoreCase(host.bytes, ".githubusercontent.com")) return error.InvalidAvatarHost;
    return null;
}

fn download(client: *http.Client, login: []const u8) anyerror!decode.DecodedImage {
    var address: [128]u8 = undefined;
    const res = try http.download(client, allocator, .{
        .url = try std.fmt.bufPrint(&address, "https://avatars.githubusercontent.com/{s}?s=96", .{login}),
        .max_bytes = 512 << 10,
        .max_redirects = 3,
        .resolve = githubHost,
    });
    defer res.deinit(allocator);
    var image = try decode.decode(allocator, res.bytes);
    errdefer image.deinit(allocator);
    try decode.downscaleToFit(allocator, &image, 96, 96);
    return image;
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
    fn release(e: *Entry, renderer: *ui.gpu.Renderer) void {
        if (e.bitmap) |*img| img.deinit(allocator);
        if (e.photo) |p| renderer.resources.drop(p.texture) catch {};
        e.* = .{};
    }
};
fn fetch(client: *http.Client, e: *Entry) void {
    const io = client.io;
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
    select.concurrent(.photo, download, .{ client, e.name[0..e.len] }) catch return;
    const result = select.await() catch return;
    if (result == .photo) e.bitmap = result.photo catch null;
}

pub const Cache = struct {
    threads: Io.Threaded,
    client: http.Client = undefined,
    group: Io.Group = .init,
    entries: [128]Entry = @splat(.{}),
    upload_version: u64 = 0,
    renderer: *ui.gpu.Renderer,
    pub fn create(a: std.mem.Allocator, r: *ui.gpu.Renderer) !*Cache {
        const self = try a.create(Cache);
        self.* = .{ .threads = Io.Threaded.init(allocator, .{
            .concurrent_limit = .limited(16),
            .stack_size = @import("app").worker_thread.stack_size,
        }), .renderer = r };
        self.client = .init(allocator, self.threads.io(), .{ .max_idle = 4, .max_in_flight = 4 });
        return self;
    }
    pub fn destroy(self: *Cache, a: std.mem.Allocator) void {
        self.group.cancel(self.threads.io());
        for (&self.entries) |*e| e.release(self.renderer);
        self.client.deinit();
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
        self.group.concurrent(io, fetch, .{ &self.client, e }) catch return null;
        e.loading = true;
        pollVisible(c);
        return null;
    }
};
