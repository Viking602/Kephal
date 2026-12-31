const std = @import("std");
const root = @import("desktop.zig");
const D = root.Desktop;
const wb = root.wb;
const st = root.settings;
const p = root.app.protocol;
const data = @import("data.zig");
const provider_sync = @import("provider_sync.zig");
const bots = @import("bot.zig");
const platform = root.ui.platform;
const Str = root.Str;
const same = wb.same;
const inferAttachmentMime = root.app.attachment.inferMimeType;
const videoMimeType = root.app.attachment.videoMimeType;

fn attachmentSizeBytes(io: std.Io, path: Str) !i64 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.IsDir => return 0,
        else => return err,
    };
    return if (stat.kind == .directory) 0 else @intCast(stat.size);
}

pub fn attach(d: *D, path: Str) !void {
    if (d.work.timeline.queue_edit.isActive()) {
        return attachToQueueEdit(d, path);
    }
    return attachToComposer(d, path);
}

pub fn attachFilePaths(d: *D, paths: []const []const u8, to_queue: bool) !void {
    var attached: usize = 0;
    var first_err: ?anyerror = null;
    for (paths) |path| {
        if (path.len == 0) continue;
        const res = if (to_queue) attachToQueueEdit(d, path) else attachToComposer(d, path);
        res catch |err| {
            if (first_err == null) first_err = err;
            continue;
        };
        attached += 1;
    }
    if (attached == 0) {
        if (first_err) |err| return err;
    }
}

pub fn attachToComposer(d: *D, path: Str) !void {
    return attachToComposerNamed(d, path, std.fs.path.basename(path));
}

pub fn attachToComposerNamed(d: *D, path: Str, name: Str) !void {
    if (d.work.compose.current == null) return error.NoActiveComposer;
    const size_bytes = try attachmentSizeBytes(d.io, path);
    try d.work.compose.addAttachment(.{
        .path = path,
        .name = name,
        .mimeType = inferAttachmentMime(path),
        .sizeBytes = size_bytes,
    });
    d.c.requestFrame();
}

pub fn attachToQueueEdit(d: *D, path: Str) !void {
    return attachToQueueEditNamed(d, path, std.fs.path.basename(path));
}

pub fn attachToQueueEditNamed(d: *D, path: Str, name: Str) !void {
    if (!d.work.timeline.queue_edit.isActive()) return;
    const size_bytes = try attachmentSizeBytes(d.io, path);
    try d.work.timeline.queue_edit.addAttachment(.{
        .path = path,
        .name = name,
        .mimeType = inferAttachmentMime(path),
        .sizeBytes = size_bytes,
    });
    d.c.requestFrame();
}
/// Select the first visible project thread, or a new blank session.
pub fn projectSelect(d: *D, id: Str) !void {
    if (d.store.snapshot) |snap| for (snap.value.Threads orelse &.{}) |thread| if (same(thread.ProjectID, id) and thread.inSessionList()) return d.select(id, thread.ID);
    try d.select(id, "");
}
fn restart(d: *D) !void {
    if (d.restart_phase != .idle) return;
    d.restart_phase = .shutdown;
    // A missing ping is different from an old Windows daemon reporting zero.
    d.restart_pid = if (d.store.daemon) |info| info.value.PID else -1;
    if (d.restart_pid <= 0) {
        if (d.store.daemon_pid) |pid| d.restart_pid = pid;
    }
    d.rpc("shutdown", null) catch |err| {
        d.restart_phase = .idle;
        d.c.requestFrame();
        return err;
    };
    d.c.requestFrame();
}
fn appearance(d: *D, preset: ?root.ui.theme.Preset, dark: ?bool, origin: ?wb.Point) void {
    if (preset) |v| d.prefs.value.Theme = v.id();
    if (dark) |v| d.prefs.value.Appearance = if (v) "dark" else "light";
    if (origin == null) d.clearWave();
    d.wave_origin = origin;
    d.changed();
}
pub fn setAppearance(d: *D, mode: root.app.prefs.AppearanceMode) void {
    d.prefs.value.Appearance = @tagName(mode);
    d.refreshSystemAppearance();
    d.wave_origin = null;
    d.clearWave();
    d.changed();
}

fn runtimeId(name: Str) !Str {
    const id = p.canonicalRuntimeId(name);
    return if (id.len != 0) id else error.UnknownRuntime;
}
fn setProjectCollapsed(d: *D, project_id: Str, collapsed: bool) !void {
    if (project_id.len == 0) return;
    const a = d.prefs.arena.allocator();
    if (d.prefs.value.CollapsedProjects == null) d.prefs.value.CollapsedProjects = .{};
    const map = &d.prefs.value.CollapsedProjects.?.map;
    const was = map.get(project_id) orelse false;
    if (was == collapsed) return;
    if (collapsed) {
        try map.put(a, try a.dupe(u8, project_id), true);
    } else {
        _ = map.swapRemove(project_id);
        if (map.count() == 0) d.prefs.value.CollapsedProjects = null;
    }
    try d.work.side.setProjectCollapsed(d.a, project_id, collapsed);
    d.changed();
}
fn favorite(d: *D, m: wb.Model, enabled: ?bool) !void {
    const a = d.prefs.arena.allocator();
    if (d.prefs.value.FavoriteModels == null) d.prefs.value.FavoriteModels = .{};
    const map = &d.prefs.value.FavoriteModels.?.map;
    const key = try std.json.Stringify.valueAlloc(d.c.temp(), m, .{});
    const was_set = map.get(key) orelse false;
    const set = enabled orelse !was_set;
    if (was_set == set) return;
    d.catalog.favorites_dirty = true;
    if (set) {
        try map.put(a, try a.dupe(u8, key), true);
        try d.work.compose.favorites.put(d.a, wb.composer.modelKey(m), {});
    } else {
        _ = map.swapRemove(key);
        _ = d.work.compose.favorites.remove(wb.composer.modelKey(m));
    }
    d.changed();
}
fn activeProject(d: *D) ?p.Project {
    const snap = (d.store.snapshot orelse return null).value;
    for (snap.Projects orelse &.{}) |project| {
        if (same(project.ID, d.store.active_project)) return project;
    }
    return null;
}

fn workspaceRoot(d: *D) !Str {
    const snap = (d.store.snapshot orelse return error.NoActiveProject).value;
    for (snap.Threads orelse &.{}) |thread| {
        if (!same(thread.ID, d.store.active_thread)) continue;
        if (thread.Worktree.len != 0) return thread.Worktree;
        if (same(thread.WorkspaceMode, "agenticfs")) return error.WorkspaceNeedsActivation;
    }
    if (activeProject(d)) |project| {
        if (project.Path.len != 0) return project.Path;
    }
    return error.NoActiveProject;
}

/// Go browserAnswerFilePicker: the system dialog for the page file chooser,
/// then browser.file_picker with the chosen absolute paths. Cancel, a closed
/// dialog or a dialog error sends no paths, which cancels the page chooser.
/// The dialog has no save mode here: "save" asks for a folder and keeps the
/// suggested file name.
fn answerFilePicker(d: *D, v: root.workspace.BrowserFilePickerReply) !void {
    var arena = std.heap.ArenaAllocator.init(d.a);
    defer arena.deinit();
    const a = arena.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    if (v.choose) choose: {
        const rec = d.pane.browser.record(v.tab_id) orelse break :choose;
        const fp = rec.file_picker orelse break :choose;
        if (fp.id != v.picker_id) break :choose;
        if (same(fp.mode, "multiple")) {
            const files = platform.selectFiles(d.a, d.window) catch break :choose;
            defer {
                for (files) |f| d.a.free(f);
                if (files.len > 0) d.a.free(files);
            }
            for (files) |f| try paths.append(a, try a.dupe(u8, f));
        } else if (same(fp.mode, "folder") or same(fp.mode, "save")) {
            const dir = (platform.selectPath(d.a, d.window, .directory) catch break :choose) orelse break :choose;
            defer d.a.free(dir);
            if (same(fp.mode, "folder")) {
                try paths.append(a, try a.dupe(u8, dir));
            } else {
                const base = std.fs.path.basename(fp.name);
                const name = if (base.len == 0 or same(base, ".") or same(base, "..")) "download" else base;
                try paths.append(a, try std.fs.path.join(a, &.{ dir, name }));
            }
        } else {
            const file = (platform.selectPath(d.a, d.window, .file) catch break :choose) orelse break :choose;
            defer d.a.free(file);
            try paths.append(a, try a.dupe(u8, file));
        }
    }
    try d.rpc("browser.file_picker", .{ .tab_id = v.tab_id, .id = v.picker_id, .paths = paths.items });
}

fn resolveWorkspaceDiskPath(a: std.mem.Allocator, root_dir: Str, folders: []const p.WorkspaceFolder, path: Str) !Str {
    if (std.fs.path.isAbsolute(path) or root_dir.len == 0) return path;
    for (folders) |folder| {
        if (folder.Alias.len == 0 or folder.Path.len == 0) continue;
        if (path.len > folder.Alias.len + 1 and
            std.mem.startsWith(u8, path, folder.Alias) and
            path[folder.Alias.len] == '/')
        {
            return std.fs.path.resolveAlloc(a, &.{ folder.Path, path[folder.Alias.len + 1 ..] });
        }
    }
    return std.fs.path.resolveAlloc(a, &.{ root_dir, path });
}

const fileUrlFromPath = root.workspace.browser_view.fileUrlFromPath;

const LocalLink = struct { absolute: Str, relative: ?Str = null };

fn resolveLocalLink(a: std.mem.Allocator, root_dir: Str, folders: []const p.WorkspaceFolder, url: Str) !LocalLink {
    const rel = wb.markdown_view.workspaceFileWithFolders(a, root_dir, folders, url) catch |err| switch (err) {
        error.FileOutsideWorkspace, error.NoActiveProject => return .{ .absolute = try wb.markdown_view.clickedFile(a, root_dir, url) },
        else => return err,
    };
    return .{ .absolute = try resolveWorkspaceDiskPath(a, root_dir, folders, rel), .relative = rel };
}

fn localWebUrl(a: std.mem.Allocator, root_dir: Str, folders: []const p.WorkspaceFolder, path: Str) !Str {
    const link = try resolveLocalLink(a, root_dir, folders, path);
    const url = try fileUrlFromPath(a, link.absolute);
    // Only the path went through the file resolver. Keep the URL suffix verbatim.
    const suffix = std.mem.findAny(u8, path, "?#") orelse return url;
    return std.mem.concat(a, u8, &.{ url, path[suffix..] });
}

test "local preview URLs preserve literal path characters after a single decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("file:///tmp/%252e%252e/a%20%23b.svg", try fileUrlFromPath(a, "/tmp/%2e%2e/a #b.svg"));
    try std.testing.expectEqualStrings("file:///C:/repo/a%20b.html", try fileUrlFromPath(a, "C:\\repo\\a b.html"));
}

test "HTML chat links preserve the query and fragment of a local report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = if (@import("builtin").os.tag == .windows) "C:/repo" else "/repo";
    const relative = "report%20%231/index.html?path=a%2Fb#settings";
    const expected = try std.mem.concat(a, u8, &.{ try fileUrlFromPath(a, dir), "/", relative });
    try std.testing.expectEqualStrings(expected, try localWebUrl(a, dir, &.{}, relative));
    try std.testing.expectEqualStrings(expected, try localWebUrl(a, "", &.{}, expected));
    try std.testing.expectError(error.FileOutsideWorkspace, localWebUrl(a, dir, &.{}, "file://server/share/index.html"));
}

fn showFiles(d: *D) !void {
    d.pane.launcher_open = false;
    d.pane.tab = .files;
    d.prefs.value.WorkspacePage = @backingInt(d.pane.tab);
    if (!d.work.workspace_open) try d.togglePane() else try data.loadPane(d);
    d.changed();
}

fn openWorkspaceCitation(d: *D, lines: wb.markdown_view.FileLocation, path: Str) !void {
    d.pane.closeExternalPreview();
    d.pane.files.clearLocate();
    try showFiles(d);
    try openDocument(d, path, lines.first, lines.last, false);
}

/// All editor entry points share this gate, including GitHub findings and citations.
pub fn openDocument(d: *D, path: Str, first: usize, last: usize, discard: bool) !void {
    const files = &d.pane.files;
    d.file_request = null;
    if (same(files.path, path)) {
        files.file_list_visible = false;
        files.clearPendingOpen();
        if (first > 0) files.revealLines(first, last);
        d.c.requestFrame();
        return;
    }
    if (!discard and files.dirty()) {
        files.file_list_visible = false;
        try files.setPendingOpen(path);
        files.pending_first = first;
        files.pending_last = last;
        d.c.requestFrame();
        return;
    }
    const ticket = try d.submit("file", p.FileParams{ .ThreadID = d.store.active_thread, .ProjectID = d.store.active_project, .Path = path });
    files.clearPendingOpen();
    d.file_request = .{ .ticket = ticket, .first = first, .last = last, .discard_version = if (discard) files.editor_version else null };
}

fn locateWorkspaceFile(d: *D, rel: Str) !void {
    d.pane.closeExternalPreview();
    try d.pane.files.locateInTree(rel);
    d.pane.launcher_open = false;
    d.pane.tab = .files;
    d.prefs.value.WorkspacePage = @backingInt(d.pane.tab);
    if (!d.work.workspace_open) {
        try d.togglePane();
    } else if (!d.files_loaded_live or d.pane.files.nodes.len == 0) {
        try data.loadPane(d);
    }
    const target = d.pane.files.locate_target orelse rel;
    const parent_dir = if (std.mem.lastIndexOfScalar(u8, target, '/')) |slash| target[0..slash] else "";
    if (parent_dir.len > 0) {
        const top_end = std.mem.indexOfScalar(u8, parent_dir, '/') orelse parent_dir.len;
        const top_dir = parent_dir[0..top_end];
        const has_top = for (d.pane.files.nodes) |node| {
            if (std.ascii.eqlIgnoreCase(node.Path, top_dir)) break true;
        } else false;
        if (!has_top and d.worker != null and d.files_refresh_ticket == 0) {
            try d.rpc("files", p.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread });
        }
        try data.openDirChain(d, parent_dir);
    } else {
        const has_root_file = for (d.pane.files.nodes) |node| {
            if (std.ascii.eqlIgnoreCase(node.Path, target)) break true;
        } else false;
        if (!has_root_file and d.worker != null and d.files_refresh_ticket == 0) {
            try d.rpc("files", p.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread });
        }
    }
    d.changed();
}

const page_bytes = 128 * 1024;

// Read only the requested page. A UTF-8 scalar crossing a page boundary
// belongs to the page containing its first byte.
fn previewFile(d: *D, path: Str, index: u64, force_hex: bool) !void {
    const cwd = std.Io.Dir.cwd();
    if ((try cwd.statFile(d.io, path, .{})).kind != .file) return error.InvalidFilePath;
    const file = try cwd.openFile(d.io, path, .{ .allow_directory = false });
    defer file.close(d.io);
    const stat = try file.stat(d.io);
    if (stat.kind != .file) return error.InvalidFilePath;
    const count = 1 + (stat.size -| 1) / page_bytes;
    if (index >= count) return error.InvalidFilePath;
    const offset = index * page_bytes;
    const temp = d.c.temp();
    const buf = try temp.alloc(u8, @intCast(@min(stat.size - offset, page_bytes + 3)));
    const raw = buf[0..try file.readPositionalAll(d.io, buf, offset)];
    var start: usize = 0;
    if (index != 0) while (start < @min(3, raw.len) and raw[start] & 0xc0 == 0x80) {
        start += 1;
    };
    var end = @min(page_bytes, raw.len);
    while (end < raw.len and raw[end] & 0xc0 == 0x80) end += 1;
    var text = raw[start..end];
    const hex = force_hex or std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text);
    if (hex) {
        var out: std.Io.Writer.Allocating = .init(temp);
        const bytes = raw[0..@min(page_bytes, raw.len)];
        var pos: usize = 0;
        while (pos < bytes.len) : (pos += 16) {
            try out.writer.print("{x:0>8}  ", .{offset + pos});
            for (bytes[pos..@min(pos + 16, bytes.len)]) |byte| try out.writer.print("{x:0>2} ", .{byte});
            try out.writer.writeByte('\n');
        }
        text = out.written();
    }

    var preview = try root.workspace.files_diff.State.init(d.a);
    errdefer preview.deinit();
    try preview.loadDocument(.{ .Path = path, .Text = text });
    preview.preview_page = .{ .index = index, .count = if (!hex and offset + end == stat.size) index + 1 else count, .hex = hex };
    if (hex) preview.markdown_preview = false;
    d.pane.closeExternalPreview();
    d.pane.external_preview = preview;
    d.c.requestFrame();
}

fn playVideo(d: *D, file: wb.markdown_view.ExternalFile, title: Str) !void {
    const temp = d.c.temp();
    const path = try file.checkedPath(temp, d.io);
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidFilePath;
    const stat = try std.Io.Dir.cwd().statFile(d.io, path, .{});
    if (stat.kind != .file) return error.InvalidFilePath;
    const failure = d.work.tr("Unable to play this video. Check the file or codec.", "无法播放此视频，请检查文件或编码格式。");
    platform.playVideo(d.window, path, wb.fallback(title, std.fs.path.basename(path)), failure) catch |err| {
        if (err != error.UnsupportedPlatform) return d.notice(failure);
        // A display name or MIME hint alone must never launch an application.
        const real = try std.Io.Dir.cwd().realPathFileAlloc(d.io, path, temp);
        if (videoMimeType(real).len == 0 or videoMimeType(path).len == 0 or
            (std.Io.File.Permissions.has_executable_bit and stat.permissions.toMode() & 0o111 != 0)) return error.InvalidFilePath;
        try ExternalOpener.submit(d, .{ .action = .open, .path = real });
    };
}

fn preferSystemViewer(path: Str) bool {
    const ext = std.fs.path.extension(path);
    for ([_]Str{ ".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".odt", ".ods", ".odp", ".mp3", ".wav", ".m4a", ".flac" }) |suffix| {
        if (std.ascii.eqlIgnoreCase(ext, suffix)) return true;
    }
    return false;
}

const max_editor_file_bytes: u64 = 16 << 20;

fn isBuildArtifactPath(path: Str) bool {
    const ext = std.fs.path.extension(path);
    if (ext.len == 0) return false;
    for ([_]Str{
        ".exe", ".msi",   ".msix",    ".appx",     ".cab",
        ".dmg", ".pkg",   ".app",     ".appimage", ".deb",
        ".rpm", ".snap",  ".flatpak", ".dll",      ".sys",
        ".so",  ".dylib", ".bin",     ".elf",      ".o",
        ".obj", ".a",     ".lib",     ".pdb",      ".wasm",
        ".apk", ".ipa",   ".aab",     ".zip",      ".7z",
        ".rar", ".tar",   ".gz",      ".tgz",      ".xz",
        ".zst", ".bz2",   ".iso",     ".img",      ".whl",
        ".jar", ".war",   ".nupkg",   ".vsix",     ".karc",
    }) |suffix| {
        if (std.ascii.eqlIgnoreCase(ext, suffix)) return true;
    }
    return false;
}

const ChatLinkMode = enum { normal, external, reveal };
const ChatFileTarget = union(enum) {
    video: Str,
    workspace: Str,
    locate_workspace: Str,
    reveal: Str,
    external: Str,
    preview: struct { path: Str, permissions: std.Io.File.Permissions },
};

fn chatFileTarget(io: std.Io, link: LocalLink, mode: ChatLinkMode) !ChatFileTarget {
    const path = link.absolute;
    const ext = std.fs.path.extension(path);
    const bundle = std.ascii.eqlIgnoreCase(ext, ".app");
    const artifact = isBuildArtifactPath(path);
    // A normal chat click should neither launch an installer/application nor try
    // to stream a huge binary into the text editor. Built artifacts inside the
    // workspace locate themselves in the right-side file tree; external ones reveal
    // in the OS file manager.
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        if (err == error.IsDir) {
            if (mode == .normal) {
                if (link.relative) |rel| return .{ .locate_workspace = rel };
            }
            return .{ .reveal = path };
        }
        // The daemon owns workspace reads, including paths only it can resolve.
        if (mode == .normal and !bundle and !artifact) {
            if (link.relative) |rel| return .{ .workspace = rel };
        }
        return err;
    };
    if (mode == .reveal) return .{ .reveal = path };
    if (stat.kind == .directory) {
        if (mode == .external and (bundle or link.relative != null)) return .{ .external = path };
        if (link.relative) |rel| return .{ .locate_workspace = rel };
        return .{ .reveal = path };
    }
    if (stat.kind != .file) return error.InvalidFilePath;
    if (mode == .external) return .{ .external = path };
    if (videoMimeType(path).len != 0) return .{ .video = path };
    const too_large = stat.size > max_editor_file_bytes and !wb.markdown_view.isLocalImagePath(path);
    if (artifact or too_large) {
        if (link.relative) |rel| return .{ .locate_workspace = rel };
        return .{ .reveal = path };
    }
    if (link.relative) |rel| return .{ .workspace = rel };
    return .{ .preview = .{ .path = path, .permissions = stat.permissions } };
}

/// Shell handlers can block on file inspection, application startup or a
/// system dialog. Only explicit external actions use this path. A normal
/// click still needs the synchronous result for its read-only preview fallback.
pub const ExternalOpener = struct {
    jobs: std.Io.Group = .init,
    failure: std.atomic.Value(@Int(.unsigned, @bitSizeOf(anyerror))) = .init(0),

    const Request = struct {
        action: union(enum) { url, open, reveal, chat: ChatLinkMode },
        path: Str,
        relative: ?Str = null,

        fn run(req: Request, io: std.Io, a: std.mem.Allocator) !void {
            switch (req.action) {
                .url => try platform.openUrl(a, req.path),
                .open => try platform.openPath(a, req.path),
                .reveal => try platform.revealPath(a, req.path),
                .chat => |mode| switch (try chatFileTarget(io, .{ .absolute = req.path, .relative = req.relative }, mode)) {
                    .external => |path| try platform.openPath(a, path),
                    .reveal => |path| try platform.revealPath(a, path),
                    else => unreachable,
                },
            }
        }
    };

    fn submit(d: *D, req: Request) !void {
        if (@import("builtin").os.tag != .windows) return req.run(d.io, d.a);
        // Links and folder aliases can point into the current frame's arena.
        const a = std.heap.c_allocator;
        var owned = req;
        owned.path = try a.dupe(u8, req.path);
        errdefer a.free(owned.path);
        if (req.relative) |rel| owned.relative = try a.dupe(u8, rel);
        errdefer if (owned.relative) |rel| a.free(rel);
        const self = &d.external_opener;
        try self.jobs.concurrent(d.io, worker, .{ self, d.io, d.window, owned });
    }

    fn worker(self: *ExternalOpener, io: std.Io, window: ?*platform.Window, req: Request) void {
        const a = std.heap.c_allocator;
        defer a.free(req.path);
        defer if (req.relative) |rel| a.free(rel);
        var thread = platform.initThread();
        defer thread.deinit();
        req.run(io, a) catch |err| {
            self.failure.store(@intFromError(err), .release);
            D.wake(window);
        };
    }

    pub fn takeError(self: *ExternalOpener) ?anyerror {
        if (self.failure.load(.acquire) == 0) return null;
        return @errorFromInt(self.failure.swap(0, .acquire));
    }
};

fn openChatLink(d: *D, url: Str, mode: ChatLinkMode) !void {
    const lines = wb.markdown_view.fileLocation(url) orelse {
        if (mode == .reveal) return error.InvalidFilePath;
        if (mode == .normal) return data.openWebLink(d, url);
        return ExternalOpener.submit(d, .{ .action = .url, .path = url });
    };
    const temp = d.c.temp();
    const root_dir = workspaceRoot(d) catch "";
    const folders: []const p.WorkspaceFolder = if (activeProject(d)) |pr| (pr.Folders orelse &.{}) else &.{};
    const link = try resolveLocalLink(temp, root_dir, folders, url);
    if (mode != .normal) return ExternalOpener.submit(d, .{
        .action = .{ .chat = mode },
        .path = link.absolute,
        .relative = link.relative,
    });
    const file = switch (try chatFileTarget(d.io, link, mode)) {
        .video => |path| return playVideo(d, .{ .path = path }, ""),
        .workspace => |rel| return openWorkspaceCitation(d, lines, rel),
        .locate_workspace => |rel| return locateWorkspaceFile(d, rel),
        .reveal => |full| return platform.revealPath(d.a, full),
        .external => unreachable,
        .preview => |file| file,
    };
    const path = file.path;
    if (wb.markdown_view.isLocalImagePath(path)) {
        d.work.lightbox.openImage(path, std.fs.path.basename(path));
        d.c.requestFrame();
        return;
    }
    // Only hand passive document/media formats to an associated application
    // on a normal click. Scripts and unknown formats use the read-only pane.
    if (preferSystemViewer(path) and !(std.Io.File.Permissions.has_executable_bit and file.permissions.toMode() & 0o111 != 0)) {
        const real = try std.Io.Dir.cwd().realPathFileAlloc(d.io, path, temp);
        if (preferSystemViewer(real)) {
            if (platform.openPath(d.a, real)) |_| return else |_| {}
        }
    }
    try previewFile(d, path, 0, false);
    const preview = &d.pane.external_preview.?;
    if (!preview.preview_page.?.hex and lines.first > 0) {
        preview.revealLines(lines.first, lines.last);
    }
    try showFiles(d);
}

test "default app action lets the next frame render while file inspection waits and reports failure on the UI thread" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const Probe = struct {
        var ui_thread: std.Thread.Id = undefined;
        var gate: std.Io.Event = .unset;
        fn stat(_: ?*anyopaque, _: std.Io.Dir, path: Str, _: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
            if (std.Thread.getCurrentId() == ui_thread) return error.AccessDenied;
            gate.waitUncancelable(t.io);
            if (!same(path, "C:\\repo\\测试 #1.exe")) return error.AccessDenied;
            return error.FileNotFound;
        }
    };
    var vtable = t.io.vtable.*;
    vtable.dirStatFile = Probe.stat;
    Probe.ui_thread = std.Thread.getCurrentId();
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    defer Probe.gate.set(t.io);
    d.io.vtable = &vtable;
    try d.c.beginFrame(800, 600, 1, 0);
    try workAction(&d, .{ .open_external_link = "file:///C:/repo/测试%20%231.exe" });
    _ = try d.c.finishFrame(false);
    try d.c.beginFrame(800, 600, 1, 0.016);
    @memset(try d.c.temp().alloc(u8, 1024), 'x');
    _ = try d.c.finishFrame(false);
    try t.expect(!d.toast_active and d.pane.external_preview == null);
    Probe.gate.set(t.io);
    try d.external_opener.jobs.await(d.io);
    d.io = t.io;
    try d.drain();
    try t.expectEqualStrings(d.work.tr("File not found", "文件不存在"), d.toast[0..d.toast_len]);
    try t.expect(d.external_opener.takeError() == null);
}

test "local video links use the player even above the editor limit and keep explicit file actions" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const name = "screen #1.MP4";
    const file = try tmp.dir.createFile(t.io, name, .{});
    defer file.close(t.io);
    try file.setLength(t.io, max_editor_file_bytes + 1);
    const path = try tmp.dir.realPathFileAlloc(t.io, name, t.allocator);
    defer t.allocator.free(path);
    const local = LocalLink{ .absolute = path, .relative = name };
    try t.expectEqualStrings(path, (try chatFileTarget(t.io, local, .normal)).video);
    try t.expectEqualStrings(path, (try chatFileTarget(t.io, local, .external)).external);
    try t.expectEqualStrings(path, (try chatFileTarget(t.io, local, .reveal)).reveal);
}

test "chat locates workspace build artifacts in file tree and reveals external ones without editing or executing them" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "repo/bin/Kephal.app/Contents");
    try tmp.dir.createDirPath(t.io, "repo/dist");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/dist/Kephal-ea11332-darwin-arm64.dmg", .data = "\x00\xff" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/dist/Kephal-Setup-windows-amd64.exe", .data = "MZ\x90\x00" });
    try tmp.dir.createDirPath(t.io, "builds");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "builds/测试 #1.DMG", .data = "" });
    const repo = try tmp.dir.realPathFileAlloc(t.io, "repo", a);
    const builds = try tmp.dir.realPathFileAlloc(t.io, "builds", a);
    const folders = [_]p.WorkspaceFolder{.{ .Alias = "packages", .Path = builds }};
    const Case = struct { url: Str, path: Str, rel: Str };
    for ([_]Case{
        .{ .url = "./bin/Kephal.app", .path = "repo/bin/Kephal.app", .rel = "bin/Kephal.app" },
        .{ .url = "./dist/Kephal-ea11332-darwin-arm64.dmg", .path = "repo/dist/Kephal-ea11332-darwin-arm64.dmg", .rel = "dist/Kephal-ea11332-darwin-arm64.dmg" },
        .{ .url = "./dist/Kephal-Setup-windows-amd64.exe", .path = "repo/dist/Kephal-Setup-windows-amd64.exe", .rel = "dist/Kephal-Setup-windows-amd64.exe" },
        .{ .url = "packages/测试%20%231.DMG?download#latest", .path = "builds/测试 #1.DMG", .rel = "packages/测试 #1.DMG" },
    }) |case| {
        const full = try tmp.dir.realPathFileAlloc(t.io, case.path, a);
        const url = try fileUrlFromPath(a, full);
        // Workspace-relative links locate the artifact inside the right-side file tree on normal click.
        for ([_]LocalLink{
            try resolveLocalLink(a, repo, &folders, case.url),
            try resolveLocalLink(a, repo, &folders, url),
        }) |link| {
            try t.expectEqualStrings(case.rel, (try chatFileTarget(t.io, link, .normal)).locate_workspace);
            try t.expectEqualStrings(full, (try chatFileTarget(t.io, link, .reveal)).reveal);
            try t.expectEqualStrings(full, (try chatFileTarget(t.io, link, .external)).external);
        }
        // Outside-workspace links fall back to OS folder reveal (never executing or streaming into editor).
        const external_link = try resolveLocalLink(a, "", &.{}, url);
        try t.expectEqualStrings(full, (try chatFileTarget(t.io, external_link, .normal)).reveal);
        try t.expectEqualStrings(full, (try chatFileTarget(t.io, external_link, .reveal)).reveal);
        try t.expectEqualStrings(full, (try chatFileTarget(t.io, external_link, .external)).external);
    }
    const dir = try resolveLocalLink(a, repo, &.{}, "./dist/");
    try t.expectEqualStrings("dist", (try chatFileTarget(t.io, dir, .normal)).locate_workspace);
    const missing = try resolveLocalLink(a, repo, &.{}, "./dist/missing.exe");
    try t.expectError(error.FileNotFound, chatFileTarget(t.io, missing, .normal));

    // End-to-end openChatLink on a workspace installer opens the right-side file tree and highlights it.
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.c.beginFrame(800, 600, 1, 0);
    const exe_full = try tmp.dir.realPathFileAlloc(t.io, "repo/dist/Kephal-Setup-windows-amd64.exe", a);
    const exe_url = try fileUrlFromPath(a, exe_full);
    const snap = try std.json.Stringify.valueAlloc(a, p.Snapshot{
        .Projects = &.{.{ .ID = "p", .Path = repo }},
        .Threads = &.{.{ .ID = "t", .ProjectID = "p", .Worktree = repo }},
    }, .{});
    try d.store.select("p", "t");
    try d.store.applySnapshot(try p.parse(p.Snapshot, t.allocator, snap), "t");
    try openChatLink(&d, exe_url, .normal);
    try t.expect(d.work.workspace_open and d.pane.tab == .files);
    try t.expect(d.pane.files.file_list_visible);
    try t.expect(d.pane.files.isDirExpanded("dist"));
    try t.expectEqualStrings("dist/Kephal-Setup-windows-amd64.exe", d.pane.files.locate_target.?);
    try t.expect(d.pane.external_preview == null);
}

test "clicked image links resolve from the worktree but passive loads remain confined" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "repos/api");
    try tmp.dir.createDirPath(t.io, "repos/web");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repos/web/screen 1.png", .data = "test" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "private.png", .data = "test" });
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.c.beginFrame(800, 600, 1, 0);
    const a = d.c.temp();
    const repos = try tmp.dir.realPathFileAlloc(t.io, "repos", a);
    const worktree = try tmp.dir.realPathFileAlloc(t.io, "repos/api", a);
    const snap = try std.json.Stringify.valueAlloc(a, p.Snapshot{
        .Projects = &.{.{ .ID = "p", .Path = repos }},
        .Threads = &.{.{ .ID = "t", .ProjectID = "p", .Worktree = worktree }},
    }, .{});
    try d.store.select("p", "t");
    try d.store.applySnapshot(try p.parse(p.Snapshot, t.allocator, snap), "t");
    try openChatLink(&d, "../web/screen%201.png#preview", .normal);
    const lightbox = &d.work.lightbox;
    try t.expect(lightbox.open);
    try t.expectEqualStrings(try tmp.dir.realPathFileAlloc(t.io, "repos/web/screen 1.png", a), lightbox.path_buf[0..lightbox.path_len]);
    try t.expectError(error.FileNotFound, openChatLink(&d, "../web/missing.png", .normal));
    const projects = d.store.snapshot.?.value.Projects.?;
    try t.expectError(error.FileOutsideWorkspace, wb.markdown_view.externalFile(a, worktree, projects, "../../private.png"));
    try openChatLink(&d, "../../private.png", .normal);
    try t.expectEqualStrings(try tmp.dir.realPathFileAlloc(t.io, "private.png", a), lightbox.path_buf[0..lightbox.path_len]);
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(t.io, "../../private.png", "repos/web/link.png", .{});
        const automatic = try wb.markdown_view.externalFile(a, worktree, projects, "../web/link.png");
        try t.expectError(error.FileOutsideWorkspace, automatic.checkedPath(a, t.io));
    }
}

test "chat links open source lines in the workspace editor and external preview" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "repo");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other file.md", .data = "first\nsecond\nthird" });
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.c.beginFrame(800, 600, 1, 0);
    const a = d.c.temp();
    const repo = try tmp.dir.realPathFileAlloc(t.io, "repo", a);
    const snap = try std.json.Stringify.valueAlloc(a, p.Snapshot{
        .Projects = &.{.{ .ID = "p", .Path = repo }},
        .Threads = &.{.{ .ID = "t", .ProjectID = "p", .Worktree = repo }},
    }, .{});
    try d.store.select("p", "t");
    try d.store.applySnapshot(try p.parse(p.Snapshot, t.allocator, snap), "t");
    const path = "daemon/src/runtime/executor.zig";
    const blank: [1751]u8 = @splat('\n');
    try d.pane.files.loadDocument(.{ .Path = path, .Text = &blank ++ "target\nnext\nlast" });
    try openChatLink(&d, try std.mem.concat(a, u8, &.{ repo, "/", path, ":1752" }), .normal);
    try t.expect(d.work.workspace_open and d.pane.tab == .files);
    try t.expectEqualStrings("target", d.pane.files.editor.selectedText());
    try openChatLink(&d, path ++ ":1753:2", .normal);
    try t.expectEqualStrings("next", d.pane.files.editor.selectedText());
    try openChatLink(&d, path ++ "#L1752-L1753", .normal);
    try t.expectEqualStrings("target\nnext", d.pane.files.editor.selectedText());
    try openChatLink(&d, "../other%20file.md:2", .normal);
    try t.expectEqualStrings("second", d.pane.external_preview.?.editor.selectedText());
    try t.expect(!d.pane.external_preview.?.markdown_preview);
}

test "chat opens any external file without replacing the workspace editor or making a file RPC" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "repo");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "设计 #1.md", .data = "# 开发记录\n第二行" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "README", .data = "external" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "script.command", .data = "#!/bin/sh\nexit 42" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "unknown.外部", .data = "\x00\xff\x01" });
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.c.beginFrame(800, 600, 1, 0);
    const a = d.c.temp();
    const repo = try tmp.dir.realPathFileAlloc(t.io, "repo", a);
    const doc = try tmp.dir.realPathFileAlloc(t.io, "设计 #1.md", a);
    const url = try fileUrlFromPath(a, doc);
    try openChatLink(&d, url, .normal);
    try t.expectEqualStrings(doc, d.pane.external_preview.?.path);
    const snap = try std.json.Stringify.valueAlloc(a, p.Snapshot{
        .Projects = &.{.{ .ID = "p", .Path = repo }},
        .Threads = &.{.{ .ID = "t", .ProjectID = "p", .Worktree = repo }},
    }, .{});
    try d.store.select("p", "t");
    try d.store.applySnapshot(try p.parse(p.Snapshot, t.allocator, snap), "t");
    try d.pane.files.loadDocument(.{ .Path = "README", .Text = "saved" });
    try d.pane.files.editor.setText("unsaved");
    try openChatLink(&d, url, .normal);
    try t.expect(d.work.workspace_open and d.pane.tab == .files);
    try t.expect(d.pane.external_preview.?.markdown_preview);
    try t.expectEqualStrings("# 开发记录\n第二行", d.pane.external_preview.?.editor.text());
    try openChatLink(&d, try std.mem.concat(a, u8, &.{ url, "#L2-L2" }), .normal);
    try t.expect(!d.pane.external_preview.?.markdown_preview);
    try t.expectEqualStrings("第二行", d.pane.external_preview.?.editor.selectedText());
    try openChatLink(&d, "../README", .normal);
    try t.expectEqualStrings("external", d.pane.external_preview.?.editor.text());
    try openChatLink(&d, "../script.command", .normal);
    try t.expectEqualStrings("#!/bin/sh\nexit 42", d.pane.external_preview.?.editor.text());
    try openChatLink(&d, "../unknown.外部", .normal);
    try t.expect(d.pane.external_preview.?.preview_page.?.hex);
    try t.expect(std.mem.indexOf(u8, d.pane.external_preview.?.editor.text(), "00 ff 01") != null);
    try t.expectError(error.FileNotFound, openChatLink(&d, "../missing.txt", .normal));
    try t.expectError(error.FileOutsideWorkspace, openChatLink(&d, "file://server/secret.md", .normal));
    try t.expectError(error.InvalidFilePath, openChatLink(&d, "../bad%00.txt", .normal));
    try openChatLink(&d, "README", .normal);
    try t.expect(d.pane.external_preview == null);
    try t.expect(d.pane.files.dirty());
    try t.expectEqualStrings("unsaved", d.pane.files.editor.text());
    try openChatLink(&d, "other.zig:1752", .normal);
    try t.expectEqual(1752, d.pane.files.pending_first);
    try t.expectEqualStrings("other.zig", d.pane.files.pending_open_path.?);
}

test "external preview pages do not split UTF-8 or discard data at the boundary" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.c.beginFrame(800, 600, 1, 0);
    const a = d.c.temp();
    const content = try a.alloc(u8, page_bytes + 5);
    @memset(content[0 .. page_bytes - 1], 'a');
    @memcpy(content[page_bytes - 1 ..], "中文");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "large", .data = content });
    try openChatLink(&d, try tmp.dir.realPathFileAlloc(t.io, "large", a), .normal);
    try t.expectEqualStrings(content[0 .. page_bytes + 2], d.pane.external_preview.?.editor.text());
    try workspaceAction(&d, .{ .preview_page = 1 });
    try t.expectEqualStrings("文", d.pane.external_preview.?.editor.text());
    try workspaceAction(&d, .{ .preview_page = 0 });
    try t.expectEqualStrings(content[0 .. page_bytes + 2], d.pane.external_preview.?.editor.text());
    content[0] = 0;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "binary", .data = content });
    try openChatLink(&d, try tmp.dir.realPathFileAlloc(t.io, "binary", a), .normal);
    try workspaceAction(&d, .{ .preview_page = 1 });
    try t.expectEqualStrings("00020000  b8 ad e6 96 87 \n", d.pane.external_preview.?.editor.text());
}

test "change summary opens the Changes list from the launcher or a file diff and stays open" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.pane.files.changes = &.{ .{ .Path = "a.txt" }, .{ .Path = "b.txt" } };
    d.pane.launcher_open = true;
    try workAction(&d, .{ .open_changes = "" });
    try t.expect(d.work.workspace_open and !d.pane.launcher_open and d.pane.tab == .changes);
    try t.expectEqual(@backingInt(d.pane.tab), d.prefs.value.WorkspacePage);

    const patch = "--- a/b.txt\n+++ b/b.txt\n@@ -1 +1 @@\n-old\n+new\n";
    try d.catalog.diffs.put(d.a, try d.a.dupe(u8, "b.txt"), try d.a.dupe(u8, patch));
    d.pane.launcher_open = true;
    try workAction(&d, .{ .open_changes = "b.txt" });
    try t.expect(!d.pane.launcher_open and d.pane.files.change_detail == true);
    try t.expectEqual(1, d.pane.files.selected_change);
    try t.expectEqualStrings(patch, d.pane.files.diff.raw);

    for (0..2) |_| {
        try workAction(&d, .{ .open_changes = "" });
        try t.expect(d.work.workspace_open and d.pane.tab == .changes);
        try t.expect(d.pane.files.change_detail == false);
    }
}

pub fn workAction(d: *D, action: wb.WorkbenchAction) anyerror!void {
    switch (action) {
        .nav_back, .nav_forward => return,
        .request_mermaid_bitmap, .set_favorite_model, .toggle_project_collapsed, .restart_daemon, .pick_attachments, .pick_queue_edit_attachments, .copy_text => {},
        .rename_thread, .archive_thread, .delete_thread, .unarchive_thread, .generate_thread_title, .cancel_run => {},
        .decide_approval, .answer_ask_user, .answer_async_ask, .refresh_quotas, .checkout_branch, .create_branch => {},
        .set_permission_mode, .set_service_tier, .set_orchestrator, .save_draft, .edit_queued_run, .promote_queued_run, .reorder_queued_runs => {},
        .cancel_dag_run, .close_dag_run, .clear_dag_history, .cli_reopen_tab => {},
        else => d.c.requestFrame(),
    }
    const pref = &d.prefs.value;
    switch (action) {
        .machine => |action_intent| try @import("tailnet.zig").machine(d, action_intent),
        .select_bot => |id| try bots.handle(d, .{ .select = id }),
        .bot_panel => |page| try bots.show(d, page),
        .bot_send => |msg| try bots.send(d, msg.id, msg.conversation, msg.text),
        .select_project => |id| try projectSelect(d, id),
        .toggle_project_collapsed => |v| try setProjectCollapsed(d, v.project_id, v.collapsed),
        .select_thread => |v| {
            try d.switchMode(.chat);
            try d.select(v.project, v.thread);
        },
        .new_thread => |id| {
            // Matches Go MyGo UI (`openNewSession`/`openNewFor`): enter blank new-session
            // composer (`active_thread = ""`) without creating a ghost session in SQLite;
            // `thread.create` is only dispatched when the user sends their first message.
            try d.switchMode(.chat);
            var target = id;
            if (target.len == 0) target = d.store.active_project;
            if (target.len == 0) {
                if (d.store.snapshot) |snap| {
                    const projs = snap.value.Projects orelse &.{};
                    for (projs) |proj| {
                        if (!proj.Archived) {
                            target = proj.ID;
                            break;
                        }
                    }
                    if (target.len == 0 and projs.len > 0) target = projs[0].ID;
                }
            }
            if (target.len == 0) {
                try d.modal.showProjectPicker();
            } else {
                d.new_perm_mode = "";
                d.new_service_tier = "";
                d.new_orchestrator = null;
                d.work.compose.clearNewSessionOptions(target);
                d.work.compose.has_resolved = false;
                if (d.store.snapshot) |snap| {
                    for (snap.value.Projects orelse &.{}) |proj| {
                        if (same(proj.ID, target)) {
                            d.work.workspace_mode = try d.own(p.projectWorkspaceMode(proj.WorkspaceMode));
                            break;
                        }
                    }
                }
                try d.select(target, "");
            }
        },
        .rename_thread => |v| try d.rpc("thread.rename", v),
        .archive_thread => |v| try d.rpc("thread.archive", v),
        .delete_thread => |v| try d.rpc("thread.delete", v),
        .send_message => |v| try d.send(d.store.active_project, v, false),
        .send_subagent_followup => |v| {
            const body = std.mem.trim(u8, v.text, " \t\r\n");
            if (v.thread_id.len > 0 and body.len > 0) {
                try d.rpc("run.send", p.TextParams{ .ThreadID = v.thread_id, .Text = body });
                d.catalog.subagent_timeline_dirty = true;
                d.store.refresh_snapshot = true;
            }
        },
        .steer_run => |v| try d.send(d.store.active_project, v, true),
        .cancel_run => |v| if (d.work.bot_active and same(v.RunID, d.bots.chatView().state.active_message))
            try bots.handle(d, .stop)
        else
            try d.rpc("run.cancel", v),
        .select_model => |v| {
            const rt = try runtimeId(v.runtime);
            if (d.store.active_thread.len != 0) try d.rpc("thread.config", .{ .ThreadID = d.store.active_thread, .Runtime = rt, .Model = v.model });
            pref.LastRuntime = rt;
            pref.LastModel = try d.own(v.model);
            pref.LastProvider = try d.own(v.provider);
            d.work.compose.has_resolved = false;
            d.changed();
        },
        .set_favorite_model => |v| try favorite(d, v.model, v.favorite),
        .select_effort => |v| {
            if (d.store.active_thread.len != 0) try d.rpc("thread.config", p.ThreadConfigParams{ .ThreadID = d.store.active_thread, .Effort = v });
            pref.LastEffort = try d.own(v);
            d.work.compose.has_resolved = false;
            d.changed();
        },
        .decide_approval, .answer_ask_user => |v| {
            const approval = d.bots.chatView().state.approval;
            if (d.work.bot_active and approval != null and same(v.ID, approval.?.id))
                try bots.handle(d, .{ .decide = .{ .id = v.ID, .decision = v.Decision } })
            else
                try d.rpc("approval.decide", v);
        },
        .answer_async_ask => |v| try d.sendAsyncAskAnswer(v),
        .open_settings => try d.settingsTab(.appearance),
        .open_command_palette => try d.modal.showPalette(),
        .open_project_picker => try d.modal.showProjectPicker(),
        .open_workspace_modal => |proj_id_opt| {
            var found: ?p.Project = null;
            if (proj_id_opt) |pid| {
                if (d.store.snapshot) |snap| {
                    for (snap.value.Projects orelse &.{}) |pr| {
                        if (same(pr.ID, pid)) {
                            found = pr;
                            break;
                        }
                    }
                }
            }
            try d.modal.showWorkspaceModal(found);
        },
        .toggle_theme_dark => |pt| appearance(d, null, !d.c.palette.dark, pt),
        .switch_theme_preset => |v| appearance(d, v, null, null),
        .set_surface => |next| try d.setSurface(next),
        .cli_spawn => |v| {
            const known = data.hasKnownTerminalSize(d);
            const sz: data.TerminalSize = if (known) data.terminalSize(d) else .{ .Cols = 0, .Rows = 0 };
            d.terminal_focus_ticket = try d.submit("cli.spawn", .{
                .project_id = d.work.surface.spawnProject(v.project_id),
                .agent_kind = v.agent,
                .initial_prompt = if (v.prompt.len != 0) v.prompt else null,
                .cols = if (known) @as(?u16, sz.Cols) else null,
                .rows = if (known) @as(?u16, sz.Rows) else null,
            });
            d.work.cli_composing = false;
            d.work.cli_starting = true;
            d.cli_spawn_in_flight = true;
        },
        .cli_select_tab => |id| {
            d.work.cli_composing = false;
            try d.setActiveCliBlock(id);
            d.changed();
            if (d.worker != null) try d.rpc("cli.focus", .{ .block_id = id });
            try data.syncTerminal(d);
            d.focusTerminal();
        },
        .cli_close_tab => |id| {
            const closing_active = same(d.work.active_cli_block, id);
            const fallback = if (closing_active)
                for (d.work.cli_tabs) |tab| {
                    if (!same(tab.block_id, id)) break tab.block_id;
                } else ""
            else
                "";
            // Send `cli.close` to the daemon before switching tabs or re-syncing the
            // terminal so a fallback/sync failure can never orphan the closed tab.
            try d.rpc("cli.close", .{ .block_id = id });
            if (closing_active) {
                data.stopTerminal(d);
                try d.setActiveCliBlock(fallback);
                d.work.cli_composing = fallback.len == 0;
                if (fallback.len != 0) try data.syncTerminal(d);
            }
        },
        .cli_reopen_tab => |id| {
            const known = data.hasKnownTerminalSize(d);
            const sz: data.TerminalSize = if (known) data.terminalSize(d) else .{ .Cols = 0, .Rows = 0 };
            const ticket = try d.submit("cli.reopen", .{
                .block_id = id,
                .cols = if (known) @as(?u16, sz.Cols) else null,
                .rows = if (known) @as(?u16, sz.Rows) else null,
            });
            if (same(id, d.work.active_cli_block)) d.terminal_focus_ticket = ticket;
        },
        .open_terminal_settings => try d.settingsTab(.cli_terminal),
        .toggle_drawer => try d.toggleDrawer(),
        .open_changes => |file_path| {
            d.pane.launcher_open = false;
            d.pane.tab = .changes;
            d.pane.files.change_detail = file_path.len > 0;
            pref.WorkspacePage = @backingInt(d.pane.tab);
            if (!d.work.workspace_open) try d.togglePane() else try data.loadPane(d);
            if (file_path.len > 0) {
                for (d.pane.files.changes, 0..) |ch, idx| {
                    if (same(ch.Path, file_path)) {
                        d.pane.files.selected_change = idx;
                        break;
                    }
                }
                if (d.catalog.diffs.get(file_path)) |cached| {
                    try d.pane.files.diff.setPatch(cached);
                } else {
                    try d.rpc("diff", p.FileParams{ .ThreadID = d.store.active_thread, .ProjectID = d.store.active_project, .Path = file_path });
                }
            }
            d.changed();
        },
        .toggle_workspace_pane => try d.togglePane(),
        .toggle_file_explorer => {
            if (d.work.mode != .chat) try d.switchMode(.chat);
            if (d.work.surface.usesSessions()) try d.setSurface(.desktop);
            if (d.work.bot_active) d.work.bot_active = false;
            if (d.work.workspace_open and d.pane.tab == .files and !d.pane.launcher_open) {
                try d.togglePane();
            } else {
                d.pane.tab = .files;
                d.pane.launcher_open = false;
                pref.WorkspacePage = @backingInt(d.pane.tab);
                if (!d.work.workspace_open) try d.togglePane() else try data.loadPane(d);
            }
            d.changed();
        },
        .set_subagents_pane => |want_open| {
            if (want_open) {
                d.pane.tab = .subagents;
                d.pane.launcher_open = false;
                pref.WorkspacePage = @backingInt(d.pane.tab);
                if (!d.work.workspace_open) try d.togglePane() else try data.loadPane(d);
            } else if (d.work.workspace_open and d.pane.tab == .subagents) {
                try d.togglePane();
            }
            d.changed();
        },
        .switch_studio_mode => |v| try d.switchMode(v),
        .refresh_quotas => |force| {
            if (force) {
                if (d.worker == null) return;
                data.beginManualQuotaRefresh(d, 2);
                d.rpc("providers.quotas", p.ProviderQuotasParams{ .force = true }) catch |err| {
                    data.finishManualQuotaRequest(d, @errorName(err));
                };
                d.rpc("probe", p.ProbeParams{ .Force = true, .ManualQuota = true }) catch |err| {
                    data.finishManualQuotaRequest(d, @errorName(err));
                };
            } else {
                try d.rpc("providers.quotas", p.ProviderQuotasParams{ .cached_only = true });
            }
        },
        .set_context_window => |v| {
            const tid = wb.fallback(v.thread_id, d.store.active_thread);
            if (tid.len > 0) try d.rpc("thread.config", p.ThreadConfigParams{ .ThreadID = tid, .ContextWindow = .{ .Tokens = v.tokens } });
        },
        .restart_daemon => try restart(d),
        .minimize, .maximize, .close => if (d.window) |wnd| wnd.caption(switch (action) {
            .minimize => .minimize,
            .maximize => .maximize,
            else => .close,
        }),
        .copy_text => |s| if (d.c.clipboard) |cb| {
            try cb.write(cb.context, s);
            d.noticeKind(.success, d.work.tr("Copied", "已复制"));
        },
        .open_link => |s| try openChatLink(d, s, .normal),
        .play_video => |v| try playVideo(d, v.file, v.title),
        .open_external_link => |s| try openChatLink(d, s, .external),
        .reveal_link => |s| try openChatLink(d, s, .reveal),
        .pick_attachments => {
            const files = try platform.selectFiles(d.a, d.window);
            defer {
                for (files) |f| d.a.free(f);
                if (files.len > 0) d.a.free(files);
            }
            for (files) |path| try attachToComposer(d, path);
        },
        .pick_queue_edit_attachments => {
            const files = try platform.selectFiles(d.a, d.window);
            defer {
                for (files) |f| d.a.free(f);
                if (files.len > 0) d.a.free(files);
            }
            for (files) |path| try attachToQueueEdit(d, path);
        },
        .unarchive_thread => |v| try d.rpc("thread.unarchive", .{ .ThreadID = v.ThreadID }),
        .generate_thread_title => |tid| try d.generateTitle(tid, null),
        .open_project_settings => |pid| {
            if (pid.len > 0) try projectSelect(d, pid);
            try d.settingsTab(.projects);
        },
        .filter_by_project => {},
        .checkout_branch => |v| try d.rpc("git.checkout", .{ .ThreadID = wb.fallback(v.thread_id, d.store.active_thread), .ProjectID = wb.fallback(v.project_id, d.store.active_project), .Branch = v.branch, .Remote = v.remote }),
        .create_branch => |v| try d.rpc("git.checkout", .{ .ThreadID = wb.fallback(v.thread_id, d.store.active_thread), .ProjectID = wb.fallback(v.project_id, d.store.active_project), .Branch = v.branch, .Create = true, .Remote = false }),
        .refresh_branches => |v| try data.requestBranches(d, wb.fallback(v.project_id, d.store.active_project), wb.fallback(v.thread_id, d.store.active_thread)),
        .open_updater => {
            if (d.catalog.updater) |upd| {
                const status = upd.job.status;
                if (upd.job.can_restart or same(status, "ready_to_restart") or same(status, "ready")) {
                    d.noticeKindIcon(.info, d.work.tr("Applying update & restarting…", "正在应用更新并重启…"), .rotate_cw);
                    try d.rpc("updater.apply", .{});
                } else if (same(status, "downloaded")) {
                    try d.rpc("updater.open", .{ .reveal = false });
                } else if (upd.check.update_available and !same(status, "downloading") and !same(status, "verifying") and !same(status, "installing")) {
                    try d.rpc("updater.download", .{});
                } else {
                    try d.settingsTab(.about);
                }
            } else try d.settingsTab(.about);
        },
        .open_usage_settings, .open_provider_usage => {
            d.return_to_quota = true;
            d.modal.usage_filter = 0;
            d.modal.usage_target = switch (action) {
                .open_provider_usage => |target| target,
                else => null,
            };
            d.modal.usage_highlight = null;
            d.modal.pages[@backingInt(st.SettingsTab.usage)].offset = 0;
            try d.settingsTab(.usage);
        },
        .open_dag_run => |v| {
            try d.switchMode(.dag);
            d.studio.dag.run_id = try d.own(v.run_id);
            try d.rpc("dag.run.get", .{ .run_id = v.run_id });
        },
        .cancel_dag_run => |id| try d.rpc("dag.run.cancel", .{ .run_id = id }),
        .close_dag_run => |id| try d.rpc("dag.run.delete", .{ .run_id = id }),
        .clear_dag_history => {
            for (d.catalog.dag_runs) |run| {
                if (wb.sidebar_dag_tree.isFinishedState(run.state)) {
                    d.rpc("dag.run.delete", .{ .run_id = run.id }) catch {};
                }
            }
            try d.rpc("dag.run.list", .{ .limit = 20 });
        },
        .set_permission_mode => |v| {
            const tid = wb.fallback(v.thread_id, d.store.active_thread);
            if (tid.len > 0) {
                try d.rpc("thread.config", p.ThreadConfigParams{ .ThreadID = tid, .PermissionMode = v.mode });
            } else {
                d.new_perm_mode = try d.own(v.mode);
            }
        },
        .set_service_tier => |v| {
            const tid = wb.fallback(v.thread_id, d.store.active_thread);
            if (tid.len > 0) {
                try d.rpc("thread.config", p.ThreadConfigParams{ .ThreadID = tid, .ServiceTier = v.tier });
            } else {
                d.new_service_tier = try d.own(v.tier);
            }
        },
        .set_orchestrator => |v| {
            const tid = wb.fallback(v.thread_id, d.store.active_thread);
            if (tid.len > 0) {
                try d.rpc("thread.config", p.ThreadConfigParams{ .ThreadID = tid, .Orchestrator = v.config });
            } else {
                d.new_orchestrator = .{
                    .planner_model = try d.own(v.config.planner_model),
                    .planner_effort = try d.own(v.config.planner_effort),
                    .executor_model = try d.own(v.config.executor_model),
                    .executor_effort = try d.own(v.config.executor_effort),
                };
            }
        },
        .workspace_action => |v| {
            const thread = d.store.active_thread;
            if (thread.len == 0) return;
            switch (v.kind) {
                .status => try d.rpc("agenticfs.status", .{ .ThreadID = thread }),
                .create => {
                    const settings = d.store.settings orelse return;
                    const control = settings.value.agenticfs orelse return;
                    if (!control.enabled) return;
                    try d.rpc("agenticfs.new", .{ .ThreadID = thread, .mode = "agenticfs", .control_revision = control.revision });
                },
                .worktree => try d.rpc("agenticfs.new", .{ .ThreadID = thread, .mode = "worktree" }),
                .select => try d.rpc("agenticfs.switch", .{ .ThreadID = thread, .workspace_id = v.id }),
                .activate => _ = try d.agentic.activate(d),
                .preview_main => try d.rpc("agenticfs.preview", .{ .ThreadID = thread, .target = "main", .require_validation = true }),
                .preview => try d.rpc("agenticfs.preview", .{ .ThreadID = thread, .require_validation = true }),
                .retain => try d.rpc("agenticfs.suspend", .{ .ThreadID = thread }),
            }
        },
        .set_workspace_mode => |mode| {
            d.work.workspace_mode = try d.own(mode);
            if (d.store.active_project.len > 0) try d.rpc("project.update", p.ProjectUpdateParams{ .ProjectID = d.store.active_project, .WorkspaceMode = p.projectWorkspaceMode(mode) });
        },
        .save_draft => |v| {
            const tid = wb.fallback(v.thread_id, d.store.active_thread);
            if (tid.len > 0) try d.rpc("draft.save", .{ .ThreadID = tid, .Text = v.text });
        },
        .edit_queued_run => |v| try d.rpc("run.edit", p.EditRunParams{
            .RunID = v.run_id,
            .ThreadID = wb.fallback(v.thread_id, d.store.active_thread),
            .Text = v.text,
            .Attachments = v.attachments,
        }),
        .promote_queued_run => |v| try d.rpc("run.promote", v),
        .reorder_queued_runs => |v| try d.rpc("run.reorder", v),
        .branch_thread => |v| try d.branchThread(v.thread_id, v.entry_id, v.title, v.text, v.attachments),
        .retry_turn => |v| {
            const tid = wb.fallback(v.thread_id, d.store.active_thread);
            if (tid.len > 0) {
                var original: []const u8 = "";
                if (d.store.snapshot) |snap| {
                    for (snap.value.Runs orelse &.{}) |run| {
                        if ((v.run_id.len > 0 and same(run.ID, v.run_id)) or (v.run_id.len == 0 and same(run.ThreadID, tid))) {
                            if (run.Input.len > 0) {
                                original = run.Input;
                                break;
                            }
                        }
                    }
                }
                try d.send(d.store.active_project, .{ .ThreadID = tid, .Text = wb.fallback(original, "Please retry the last step.") }, false);
            }
        },
        .continue_turn => |v| {
            const tid = wb.fallback(v.thread_id, d.store.active_thread);
            if (tid.len > 0) try d.send(d.store.active_project, .{ .ThreadID = tid, .Text = "Continue." }, false);
        },
        .install_runtime => |rt| {
            d.modal.runtime_index = st.runtime_ops.index(rt) orelse return error.InvalidRuntime;
            try d.settingsTab(.agents);
            try data.agentRequest(d, rt, .install, "", .start, "runtime.install", .{ .Runtime = rt });
        },
        .paste_clipboard_files => |target| {
            const files = try platform.clipboardReadFiles(d.a, d.window);
            defer platform.freeStringList(d.a, files);
            const to_queue = target == .queue_edit and d.work.timeline.queue_edit.isActive();
            try attachFilePaths(d, files, to_queue);
        },
        .paste_clipboard_image => {
            if (try platform.clipboardReadImagePng(d.a, d.window)) |png| {
                defer d.a.free(png);
                const dir = if (d.config.dir.len > 0)
                    d.config.dir
                else if (@import("builtin").os.tag == .windows)
                    (if (std.c.getenv("TEMP")) |env| std.mem.span(env) else if (std.c.getenv("TMP")) |env| std.mem.span(env) else ".")
                else
                    "/tmp";
                const attach_dir = try std.fs.path.join(d.a, &.{ dir, "pasted-attachments" });
                defer d.a.free(attach_dir);
                std.Io.Dir.cwd().createDirPath(d.io, attach_dir) catch {};
                // Wall clock plus a random id: the tick clock restarts after a reboot.
                const now_s = std.Io.Clock.real.now(d.io).toSeconds();
                const stored = try wb.attachment_names.store(d.a, d.io, attach_dir, "paste-", ".png", png, now_s);
                defer stored.deinit(d.a);
                const shown = try wb.attachment_names.tempImageName(d.a, stored.id, ".png", now_s);
                defer d.a.free(shown);
                if (d.work.timeline.queue_edit.isActive() and d.c.layout.focused == wb.id("queued.edit.editor")) {
                    try attachToQueueEditNamed(d, stored.path, shown);
                } else {
                    try attachToComposerNamed(d, stored.path, shown);
                }
            }
        },
        .preview_local_web => |path| {
            const temp = d.c.temp();
            const url = if (std.ascii.startsWithIgnoreCase(path, "http://") or std.ascii.startsWithIgnoreCase(path, "https://"))
                path
            else blk: {
                const root_dir = workspaceRoot(d) catch "";
                const folders: []const p.WorkspaceFolder = if (activeProject(d)) |pr| (pr.Folders orelse &.{}) else &.{};
                break :blk try localWebUrl(temp, root_dir, folders, path);
            };
            d.pane.launcher_open = false;
            d.pane.tab = .browser;
            pref.WorkspacePage = @backingInt(d.pane.tab);
            if (!d.work.workspace_open) try d.togglePane() else try data.loadPane(d);
            try d.rpc("browser.open", .{ .thread_id = data.browserOwner(d), .url = url, .focused = true });
        },
        .load_runtime_commands => |rt| try data.loadRuntimeCommands(d, rt),
        .invoke_host_command => |v| {
            if (same(v.action, "settings")) try d.settingsTab(.appearance) else if (same(v.action, "refresh_runtimes")) try d.rpc("probe", .{}) else if (same(v.action, "clear") or same(v.action, "new")) try workAction(d, .{ .new_thread = d.store.active_project }) else if (same(v.action, "changes")) try workAction(d, .{ .open_changes = "" }) else if (same(v.action, "dag")) try d.switchMode(.dag) else if (same(v.action, "board")) try d.switchMode(.board) else if (same(v.action, "hud")) try d.switchMode(.hud) else d.noticeKind(.info, v.action);
        },
        .request_mermaid_bitmap => |v| {
            // Hybrid sidecar cache lookup: if already cached on disk, populate work.mermaid_bitmaps immediately.
            if (d.mermaid_cache.lookup(v.source, v.dark)) |cached_path| {
                const owned_path = try d.a.dupe(u8, cached_path);
                try d.work.mermaid_bitmaps.put(d.a, v.hash, owned_path);
                d.c.requestFrame();
            } else {
                _ = d.mermaid_cache.markPending(v.source, v.dark);
            }
        },
        .load_history_to_seq => |seq| try d.loadOlderHistoryToSeq(seq),
        .nav_back, .nav_forward => {},
    }
}
fn editableSettings(d: *D) !std.json.Value {
    const bytes = d.catalog.settings_json orelse return error.SettingsNotLoaded;
    const response = try std.json.parseFromSliceLeaky(struct { settings: std.json.Value }, d.c.temp(), bytes, p.parse_options);
    if (response.settings != .object) return error.InvalidSettings;
    return response.settings;
}
fn supportsPatches(d: *D) bool {
    return if (d.store.settings) |s| s.value.settings_api >= 2 else false;
}

fn submitPatch(d: *D, method: Str, params: anytype) !void {
    d.catalog.settings_ticket = try d.submit(method, params);
}

fn saveExtensions(d: *D, settings: p.ExtensionSettings) !void {
    // The reply replaces the whole extensions view, including project skills.
    const scope = data.extensionsQuery(d);
    const ticket = try d.submit("extensions.save", .{ .settings = settings, .worktree = scope.worktree, .project_path = scope.project_path, .include_host = scope.include_host });
    try data.previewExtensionSave(d, ticket, settings);
}

// Full snapshot fallback for a GUI still attached to a v1 daemon.
fn saveSettings(d: *D, settings: std.json.Value) !void {
    // Keep consecutive edits together while earlier saves are still on the worker.
    const copy = try std.json.Stringify.valueAlloc(d.a, .{ .settings = settings }, .{});
    errdefer d.a.free(copy);
    if (d.catalog.cli_save_ticket != null) {
        d.catalog.deferred_settings_save = true;
    } else {
        d.catalog.settings_ticket = try d.submit("settings.save", settings);
    }
    d.catalog.replaceSettingsJson(d.a, copy);
}

/// A full settings write must carry the daemon-validated CLI section, including
/// when the daemon rejected the immediately preceding host change.
pub fn resumeSettingsSave(d: *D, response: Str) !void {
    const a = d.c.temp();
    const confirmed = try std.json.parseFromSliceLeaky(struct { settings: std.json.Value }, a, response, p.parse_options);
    var staged = try editableSettings(d);
    if (confirmed.settings.object.get("cli_terminal")) |config| {
        try staged.object.put(a, "cli_terminal", config);
    } else _ = staged.object.orderedRemove("cli_terminal");
    const ticket = d.catalog.cli_save_ticket;
    d.catalog.cli_save_ticket = null;
    errdefer d.catalog.cli_save_ticket = ticket;
    try saveSettings(d, staged);
    provider_sync.resumeDeferred(d);
    d.catalog.deferred_settings_save = false;
}
fn runtimeForDefault(d: *D, choice: st.ModelChoice) !st.RuntimeDefault {
    // A custom catalog can advertise a qualified model through several agents.
    // Only an unambiguous binding is safe without an explicit runtime choice.
    var found: ?st.RuntimeDefault = null;
    for (d.catalog.runtimes) |rt| {
        for (rt.Models orelse &.{}) |model| {
            if (model.custom_provider_id.len == 0 or !std.ascii.eqlIgnoreCase(model.custom_provider_id, choice.provider)) continue;
            if (!same(model.id, choice.model) and !same(model.resolved_id, choice.model)) continue;
            const id = try runtimeId(wb.fallback(rt.ID, rt.Name));
            if (found) |prev| {
                if (!same(id, prev.runtime)) return error.SelectRuntimeForProvider;
            }
            found = .{ .runtime = id, .model = model.id, .effort = choice.effort };
        }
    }
    if (found) |selection| return selection;
    if (d.store.settings) |state| {
        for (state.value.settings.model_providers orelse &.{}) |provider| {
            if (std.ascii.eqlIgnoreCase(provider.id, choice.provider)) return error.SelectRuntimeForProvider;
        }
    }
    return .{ .runtime = try runtimeId(choice.provider), .model = choice.model, .effort = choice.effort };
}

pub fn saveRuntime(d: *D, v: st.RuntimeDefault) !void {
    const rt = try runtimeId(v.runtime);
    if (supportsPatches(d)) return submitPatch(d, "runtimes.save", .{
        .id = rt,
        .config = .{ .model = v.model, .effort = v.effort },
    });
    var snapshot = try editableSettings(d);
    const a = d.c.temp();
    var runtimes = snapshot.object.get("runtimes") orelse .null;
    if (runtimes == .null) runtimes = .{ .object = .empty };
    if (runtimes != .object) return error.InvalidSettings;
    var config = runtimes.object.get(rt) orelse std.json.Value{ .object = .empty };
    if (config != .object) return error.InvalidSettings;
    try config.object.put(a, "model", .{ .string = v.model });
    try config.object.put(a, "effort", .{ .string = v.effort });
    try runtimes.object.put(a, rt, config);
    try snapshot.object.put(a, "runtimes", runtimes);
    try saveSettings(d, snapshot);
}
fn jsonValue(a: std.mem.Allocator, value: anytype) !std.json.Value {
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, p.parse_options);
}

fn entryIndex(items: []const std.json.Value, id: Str) ?usize {
    for (items, 0..) |entry, i| {
        if (entry != .object) continue;
        const key = entry.object.get("id") orelse continue;
        if (key == .string and same(key.string, id)) return i;
    }
    return null;
}

fn mergeFields(a: std.mem.Allocator, entry: *std.json.Value, patch: std.json.Value) !void {
    var fields = patch.object.iterator();
    while (fields.next()) |field| try entry.object.put(a, field.key_ptr.*, field.value_ptr.*);
}

fn saveSettingsSection(d: *D, key: Str, value: anytype) !void {
    const a = d.c.temp();
    if (supportsPatches(d)) {
        var patch: std.json.Value = .{ .object = .empty };
        try patch.object.put(a, key, try jsonValue(a, value));
        return submitPatch(d, "settings.patch", patch);
    }
    var settings = try editableSettings(d);
    var section = settings.object.get(key) orelse .null;
    if (section == .null) section = .{ .object = .empty };
    if (section != .object) return error.InvalidSettings;
    try mergeFields(a, &section, try jsonValue(a, value));
    try settings.object.put(a, key, section);
    try saveSettings(d, settings);
}

fn providerList(settings: std.json.Value) !std.json.Value {
    const providers = settings.object.get("model_providers") orelse .null;
    return switch (providers) {
        .null => .{ .array = .empty },
        .array => providers,
        else => error.InvalidSettings,
    };
}

fn stripAgyAgents(a: std.mem.Allocator, obj: *std.json.ObjectMap) !void {
    const av = obj.getPtr("agents") orelse return;
    if (av.* != .array) return;
    var filtered: std.json.Array = .empty;
    var removed = false;
    for (av.array.items) |it| {
        if (it == .string and same(p.canonicalRuntimeId(it.string), "agy")) {
            removed = true;
            continue;
        }
        try filtered.append(a, it);
    }
    const empty_after_strip = removed and filtered.items.len == 0;
    av.* = .{ .array = filtered };
    if (empty_after_strip) {
        try obj.put(a, "enabled", .{ .bool = false });
    }
}

pub fn saveProvider(d: *D, v: p.ProviderConfig) !void {
    if (v.id.len == 0) return error.ProviderIdRequired;
    var snapshot = try editableSettings(d);
    const a = d.c.temp();
    var providers = try providerList(snapshot);
    var patch = try jsonValue(a, v);
    if (patch == .object) try stripAgyAgents(a, &patch.object);
    const index = entryIndex(providers.array.items, v.id);
    // A new provider is the only save that starts discovery. Subsequent
    // model edits and the catalog write itself must never start another fetch.
    if (index == null and provider_sync.busy(d, v.id)) return;
    const adding = if (index == null) try provider_sync.prepare(d, v.id) else null;
    errdefer if (adding) |job| {
        job.* = .{ .phase = .save_failed };
    };
    var entry: std.json.Value = if (index) |i| providers.array.items[i] else .{ .object = .empty };
    const staged = if (same(d.catalog.fetched_provider, v.id)) d.catalog.fetched_json else null;
    if (patch.object.get("models") orelse staged) |models| {
        if (models != .array) return error.InvalidModels;
        var merged: std.json.Array = .empty;
        for (models.array.items) |model| {
            if (model != .object) continue;
            const key_val = model.object.get("id") orelse continue;
            if (key_val != .string) continue;
            const key = key_val.string;
            var row: std.json.Value = .{ .object = .empty };
            // Preserve saved extensions first, then let fresh upstream staged metadata win over stale saved fields.
            for ([_]?std.json.Value{ entry.object.get("models"), staged }) |source| {
                if (source) |list| {
                    if (list == .array) {
                        if (entryIndex(list.array.items, key)) |i| try mergeFields(a, &row, list.array.items[i]);
                    }
                }
            }
            try mergeFields(a, &row, model);
            if (row == .object) try stripAgyAgents(a, &row.object);
            try merged.append(a, row);
        }
        try patch.object.put(a, "models", .{ .array = merged });
    }
    if (supportsPatches(d)) {
        try submitPatch(d, "providers.save", patch);
    } else {
        try mergeFields(a, &entry, patch);
        if (entry == .object) try stripAgyAgents(a, &entry.object);
        if (index) |i| providers.array.items[i] = entry else try providers.array.append(a, entry);
        try snapshot.object.put(a, "model_providers", providers);
        try saveSettings(d, snapshot);
    }
    if (adding) |job| {
        job.* = .{
            .phase = .saving,
            .added = true,
            .ticket = provider_sync.saveTicket(d),
            .wizard_defaults = if (d.modal.new_provider != null) d.modal.provider_wizard_defaults else null,
        };
    } else provider_sync.cancel(d, v.id);
    d.catalog.clearProviderDraft(v.id);
    d.c.requestFrame();
}

/// Apply only the new catalog. Never write a stale form or a different
/// provider's credentials back when an asynchronous fetch completes.
pub fn saveProviderModels(d: *D, id: Str, models: std.json.Value) !void {
    const a = d.c.temp();
    var snapshot = try editableSettings(d);
    const providers = try providerList(snapshot);
    const index = entryIndex(providers.array.items, id) orelse return error.ProviderNotFound;
    if (supportsPatches(d)) {
        try submitPatch(d, "providers.save", .{ .id = id, .models = models });
    } else {
        try providers.array.items[index].object.put(a, "models", models);
        try snapshot.object.put(a, "model_providers", providers);
        try saveSettings(d, snapshot);
    }
    d.catalog.clearProviderDraft(id);
}

pub fn deleteProvider(d: *D, id: Str) !void {
    provider_sync.cancel(d, id);
    if (supportsPatches(d)) {
        try submitPatch(d, "providers.delete", .{ .id = id });
        d.catalog.clearProviderDraft(id);
        return;
    }
    var snapshot = try editableSettings(d);
    var providers = try providerList(snapshot);
    const i = entryIndex(providers.array.items, id) orelse return error.ProviderNotFound;
    _ = providers.array.orderedRemove(i);
    try snapshot.object.put(d.c.temp(), "model_providers", providers);
    try saveSettings(d, snapshot);
    d.catalog.clearProviderDraft(id);
}

fn effectiveProviderAuthMode(d: *D, cfg: p.ProviderConfig) Str {
    if (cfg.auth_mode.len > 0) return cfg.auth_mode;
    if (cfg.api_key.len > 0) return "";
    for (d.catalog.provider_oauth) |oauth| {
        if (same(oauth.provider_id, cfg.id) and oauth.connected) return "oauth";
    }
    if (std.ascii.findIgnoreCase(cfg.id, "opencode") != null or std.ascii.findIgnoreCase(cfg.base_url, "opencode.ai") != null) {
        return "oauth";
    }
    return "";
}

pub fn testProviderConnection(d: *D, cfg: p.ProviderConfig, test_model: Str) !void {
    try d.rpc("providers.test_connection", p.TestProviderConnectionParams{
        .provider_id = cfg.id,
        .api = cfg.api,
        .base_url = cfg.base_url,
        .auth_mode = effectiveProviderAuthMode(d, cfg),
        .api_key = cfg.api_key,
        .headers = cfg.headers,
        .test_model = test_model,
    });
}

pub fn startProviderFingerprint(d: *D, req: root.settings.ProviderFingerprintRequest) !void {
    const cfg = req.provider;
    var native_endpoints: ?[]const Str = null;
    if (cfg.models) |models| {
        for (models) |m_entry| {
            if (same(m_entry.id, req.model)) {
                native_endpoints = m_entry.native_endpoints;
                break;
            }
        }
    }
    const entry = try d.catalog.fingerprint_jobs.getOrPut(d.a, req.target());
    const job = entry.value_ptr;
    if (entry.found_existing) {
        if (!req.rerun or job.status.isRunning()) return;
        job.deinit();
    }
    job.* = .{};
    job.ticket = d.submit("providers.fingerprint.start", p.ProviderFingerprintStartParams{
        .provider_id = if (req.codex_oauth) "codex_oauth" else cfg.id,
        .api = if (req.codex_oauth) "openai-responses" else cfg.api,
        .base_url = if (req.codex_oauth) "" else cfg.base_url,
        .protocol_urls = if (req.codex_oauth) null else cfg.protocol_urls,
        .auth_mode = if (req.codex_oauth) "" else effectiveProviderAuthMode(d, cfg),
        .api_key = if (req.codex_oauth) "" else cfg.api_key,
        .headers = if (req.codex_oauth) null else cfg.headers,
        .model = req.model,
        .native_endpoints = native_endpoints,
        .effort = req.effort,
        .count = if (req.count == 0) 3 else req.count,
        .strict = req.strict,
    }) catch |err| {
        job.status = .{ .phase = "failed", .@"error" = @errorName(err) };
        return err;
    };
}

pub fn fetchProviderModels(d: *D, cfg: p.ProviderConfig) !void {
    try fetchProviderModelsEx(d, cfg, false);
}

pub fn submitProviderFetch(d: *D, cfg: p.ProviderConfig) !u64 {
    return d.submit("providers.fetch_models", p.FetchProviderModelsParams{
        .provider_id = cfg.id,
        .api = cfg.api,
        .base_url = cfg.base_url,
        .auth_mode = effectiveProviderAuthMode(d, cfg),
        .api_key = cfg.api_key,
        .headers = cfg.headers,
    });
}

pub fn fetchProviderModelsEx(d: *D, cfg: p.ProviderConfig, auto_save: bool) !void {
    if (auto_save) return provider_sync.refresh(d, cfg);
    const copy = try d.a.dupe(u8, cfg.id);
    errdefer d.a.free(copy);
    d.catalog.fetch_ticket = try submitProviderFetch(d, cfg);
    if (d.catalog.fetch_id) |old| d.a.free(old);
    d.catalog.fetch_id = copy;
}

pub fn refreshModels(d: *D) !void {
    const sel = d.modal.provider orelse root.settings.model_studio.providerId("codex", true);
    // 1. If a saved custom provider is selected, fetch its fresh upstream models and auto-save.
    if (root.settings.model_studio.selectedProvider(&d.modal.data, sel)) |cfg| {
        return fetchProviderModelsEx(d, cfg, true);
    }
    // 2. If a built-in runtime is selected, force-probe that runtime directly so it gets the full upstream budget.
    for ([_]Str{ "codex", "agy", "claude", "dim", "pi", "opencode" }) |rid| {
        if (root.settings.model_studio.providerId(rid, true) == sel) {
            d.catalog.model_refresh_ticket = try d.submit("probe", p.ProbeParams{ .Runtime = rid, .Force = true });
            try d.rpc("settings.get", null);
            return;
        }
    }
    d.catalog.model_refresh_ticket = try d.submit("probe", p.ProbeParams{ .Force = true });
    try d.rpc("settings.get", null);
}

pub fn refreshCliTerminal(d: *D) !void {
    try d.rpc("cli.config.get", .{ .force = true });
}

pub fn saveCliTerminal(d: *D, config: p.CliTerminal) !void {
    d.catalog.cli_save_ticket = try d.submit("cli.config.save", config);
}

/// Views can emit any of these tags on SettingsAction. Keep RPC construction
/// and preference writes in the desktop dispatch path.
pub const SettingsCommand = union(enum) {
    set_appearance: root.app.prefs.AppearanceMode,
    refresh_cli_terminal,
    save_cli_terminal: p.CliTerminal,
    provider_save: p.ProviderConfig,
    provider_delete: Str,
    provider_test_connection: p.ProviderConfig,
    provider_fetch_models: p.ProviderConfig,
};

pub fn settingsCommand(d: *D, action: SettingsCommand) !void {
    switch (action) {
        .set_appearance => |mode| setAppearance(d, mode),
        .refresh_cli_terminal => try refreshCliTerminal(d),
        .save_cli_terminal => |config| try saveCliTerminal(d, config),
        .provider_save => |config| try saveProvider(d, config),
        .provider_delete => |id| try deleteProvider(d, id),
        .provider_test_connection => |config| try testProviderConnection(d, config, ""),
        .provider_fetch_models => |config| try fetchProviderModelsEx(d, config, d.modal.new_provider == null),
    }
}
fn command(d: *D, name: Str) !void {
    if (same(name, "search_threads")) {
        d.work.side.showSearch();
        d.c.requestFrame();
        return;
    }
    if (same(name, "new_session")) try workAction(d, .{ .new_thread = d.store.active_project }) else if (same(name, "open_project")) try d.modal.showProjectPicker() else if (same(name, "open_settings")) try d.settingsTab(.appearance) else if (same(name, "toggle_sidebar")) {
        d.work.side.toggle();
    } else if (same(name, "workspace_dock")) {
        d.work.workspace_bottom = !d.work.workspace_bottom;
        d.prefs.value.WorkspaceBottom = d.work.workspace_bottom;
        d.changed();
        if (!d.work.workspace_open) try d.togglePane();
    } else if (same(name, "new_bot")) try bots.show(d, .create) else if (std.meta.stringToEnum(wb.StudioMode, name)) |mode| try workAction(d, .{ .switch_studio_mode = mode });
}
pub fn settingsAction(d: *D, action: st.SettingsAction) anyerror!void {
    switch (action) {
        .close_settings => if (!d.modal.open) return,
        .close_palette => if (!d.modal.palette.open) return,
        .close_project_picker => if (!d.modal.picker.open) return,
        .set_glass_transparency => |v| if (d.prefs.value.GlassTransparency == v) return,
        else => {},
    }
    const pref = &d.prefs.value;
    switch (action) {
        .close_settings => d.modal.open = false,
        .close_palette => d.modal.palette.open = false,
        .close_project_picker => d.modal.picker.open = false,
        .workspace_create => |v| {
            d.modal.picker.open = false;
            try d.rpc("workspace.create", .{ .Name = v.name, .Folders = v.folders });
        },
        .workspace_update => |v| {
            d.modal.picker.open = false;
            try d.rpc("workspace.update", .{ .ProjectID = v.project_id, .Name = v.name, .Folders = v.folders });
        },
        .select_tab => |tab| try d.settingsTab(tab),
        .set_theme_preset => |v| appearance(d, v, null, null),
        .set_dark_mode => |v| appearance(d, null, v, null),
        .set_glass_transparency => |v| pref.GlassTransparency = v,
        .set_wallpaper => |s| {
            pref.Wallpaper = try d.own(s);
            d.wallpaper.invalidate();
        },
        .choose_wallpaper_file => if (try platform.selectPath(d.a, d.window, .file)) |s| {
            defer d.a.free(s);
            const stored = if (d.config.dir.len > 0)
                root.wallpapers.importFile(d.a, d.io, d.config.dir, s) catch try d.a.dupe(u8, s)
            else
                try d.a.dupe(u8, s);
            defer d.a.free(stored);
            pref.Wallpaper = try d.own(stored);
            d.refreshWallpapers();
        },
        .wallpaper_paste_image => {
            if (try platform.clipboardReadImagePng(d.a, d.window)) |png| {
                defer d.a.free(png);
                if (d.config.dir.len > 0) {
                    const stored = try root.wallpapers.savePastedPng(d.a, d.io, d.config.dir, png, std.Io.Clock.real.now(d.io).toSeconds());
                    defer d.a.free(stored);
                    pref.Wallpaper = try d.own(stored);
                    d.refreshWallpapers();
                    d.noticeKind(.success, d.modal.local("Wallpaper pasted", "壁纸已粘贴"));
                }
            } else {
                d.noticeKind(.info, d.modal.local("No image found in clipboard", "剪贴板中未检测到图片"));
            }
        },
        .wallpaper_delete => |path| {
            root.wallpapers.deleteSaved(d.io, path);
            if (same(pref.Wallpaper, path)) pref.Wallpaper = "";
            d.refreshWallpapers();
        },
        .set_wallpaper_fit => |s| pref.WallpaperFit = try d.own(s),
        .set_wallpaper_blur => |v| pref.WallpaperBlur = v,
        .set_wallpaper_clarity => |v| pref.WallpaperTextClarity = v,
        .set_language => |v| pref.Language = if (v == .en) "en" else "zh-Hans",
        .set_reduce_motion => |v| pref.ReduceMotion = v,
        .set_close_to_tray => |v| pref.CloseToTray = v,
        .set_reduce_transparency => |v| pref.ReduceTransparency = v,
        .set_chat_font_size => |v| pref.ChatFontSize = v,
        .set_auto_fold => |v| pref.AutoFoldSteps = v,
        .set_stream_config => |v| pref.applyStreamText(v),
        .set_ui_font => |v| pref.UIFont = try d.own(v),
        .set_code_font => |v| pref.CodeFont = try d.own(v),
        .set_diff_split => |v| {
            pref.DiffSplit = v;
            d.pane.files.split = v;
        },
        .open_url => |url| {
            try platform.openUrl(d.a, url);
            if (d.modal.tab == .agents) d.noticeKind(.info, d.modal.local("Opened in browser", "已在浏览器打开"));
        },
        .copy_text => |s| if (d.c.clipboard) |cb| {
            try cb.write(cb.context, s);
            d.noticeKind(.success, d.modal.local("Copied", "已复制"));
            return;
        },
        .set_title_generator => |v| return saveSettingsSection(d, "title_generator", v),
        .set_jev_config => |v| return saveSettingsSection(d, "jev", v),
        .set_notifications => |v| return saveSettingsSection(d, "notifications", v),
        .test_notification => {
            d.notifications.sendTest(d.modal.data.settings.notifications, d.modal.language() != .en, d.window != null);
            d.drainNotifications();
            return;
        },
        .refresh_runtimes => return data.refreshAgents(d),
        .refresh_models => return refreshModels(d),
        .open_releases => return platform.openUrl(d.a, "https://github.com/Viking602/Kephal/releases"),
        .check_updates => {
            if (editableSettings(d)) |settings_obj| {
                if ((settings_obj.object.get("updater") orelse .null) != .object) return data.showUpdateHint(d);
            } else |_| return data.showUpdateHint(d);
            d.rpc("updater.check", .{ .Force = true }) catch return data.showUpdateHint(d);
            return d.noticeKind(.info, d.modal.local("Checking GitHub Releases…", "正在检查 GitHub Releases…"));
        },
        .set_updater_config => |v| return saveSettingsSection(d, "updater", v),
        .set_proxy_config => |v| return saveSettingsSection(d, "proxy", v),
        .updater_download => |ver| return d.rpc("updater.download", .{ .Version = ver }),
        .updater_cancel => return d.rpc("updater.cancel", .{}),
        .updater_open_downloaded => |v| return d.rpc("updater.open_downloaded", .{ .Reveal = v.reveal }),
        .runtime_login => |s| return data.agentRequest(d, s, .login, "", .start, "runtime.auth.login", .{ .Runtime = s }),
        .runtime_logout => |s| return data.agentRequest(d, s, .logout, "", .start, "runtime.auth.logout", .{ .Runtime = s }),
        .runtime_check_status => |s| return data.agentRequest(d, s, .check, "", .start, "probe", p.ProbeParams{ .Runtime = s, .Force = true }),
        .runtime_oauth_login => |v| return data.agentRequest(d, v.runtime, .login, v.provider, .start, "runtime.auth.login", .{ .Runtime = v.runtime, .Provider = v.provider }),
        .runtime_oauth_logout => |v| return data.agentRequest(d, v.runtime, .logout, if (v.credential_id.len > 0) v.credential_id else v.provider, .start, "runtime.auth.logout", .{ .Runtime = v.runtime, .Provider = v.provider, .CredentialID = v.credential_id }),
        .runtime_install => |s| return data.agentRequest(d, s, .install, "", .start, "runtime.install", .{ .Runtime = s }),
        .runtime_install_method => |v| return data.agentRequest(d, v.runtime, if (v.upgrade) .upgrade else .install, "", .start, "runtime.install", .{ .Runtime = v.runtime, .Method = v.method, .Upgrade = v.upgrade }),
        .runtime_install_cancel => |s| return data.agentRequest(d, s, .install, "", .cancel, "runtime.install.cancel", .{ .Runtime = s }),
        .runtime_auth_input => |v| return data.agentRequest(d, v.runtime, .login, "", .input, "runtime.auth.input", .{ .Runtime = v.runtime, .Input = v.text }),
        .runtime_auth_cancel => |s| return data.agentRequest(d, s, .login, "", .cancel, "runtime.auth.cancel", .{ .Runtime = s }),
        .runtime_browse_executable => |rt| {
            if (try platform.selectPath(d.a, d.window, .file)) |exe_path| {
                defer d.a.free(exe_path);
                if (supportsPatches(d)) return submitPatch(d, "runtimes.save", .{ .id = rt, .config = .{ .executable = exe_path } });
                var snapshot = try editableSettings(d);
                const a = d.c.temp();
                var runtimes = snapshot.object.get("runtimes") orelse .null;
                if (runtimes == .null) runtimes = .{ .object = .empty };
                var cfg = runtimes.object.get(rt) orelse std.json.Value{ .object = .empty };
                try cfg.object.put(a, "executable", .{ .string = try a.dupe(u8, exe_path) });
                try runtimes.object.put(a, rt, cfg);
                try snapshot.object.put(a, "runtimes", runtimes);
                try saveSettings(d, snapshot);
            }
            return;
        },
        .runtime_save_config => |v| {
            const rt = try runtimeId(v.runtime);
            if (supportsPatches(d)) {
                // Null entries clear optional values (including environment overrides).
                const a = d.c.temp();
                const raw = try std.json.Stringify.valueAlloc(a, v.config, .{});
                const cfg = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, p.parse_options);
                return submitPatch(d, "runtimes.save", .{ .id = rt, .config = cfg });
            }
            var snapshot = try editableSettings(d);
            const a = d.c.temp();
            var runtimes = snapshot.object.get("runtimes") orelse .null;
            if (runtimes == .null) runtimes = .{ .object = .empty };
            if (runtimes != .object) return error.InvalidSettings;
            try runtimes.object.put(a, rt, try jsonValue(a, v.config));
            try snapshot.object.put(a, "runtimes", runtimes);
            return saveSettings(d, snapshot);
        },
        .runtime_set_default => |v| {
            try saveRuntime(d, v);
            if (!v.make_default) return;
            pref.LastRuntime = try runtimeId(v.runtime);
            pref.LastModel = try d.own(v.model);
            pref.LastEffort = try d.own(v.effort);
            d.work.compose.has_resolved = false;
        },
        .storage_maintain => {
            if (d.catalog.storage_maintaining) return;
            if (d.worker == null) {
                data.setStorageMaintainResult(d, false, d.modal.local("Backend is offline — unable to maintain database.", "后端未连接，无法维护数据库。"));
                return;
            }
            d.catalog.storage_maintaining = true;
            d.catalog.storage_maintain_status = "";
            d.catalog.storage_maintain_ok = null;
            d.c.requestFrame();
            d.rpc("storage.maintain", p.StorageMaintainParams{
                .PruneNonTaskSnapshots = true,
                .CompactLegacyTimelines = true,
                .RunAutoArchive = true,
                .RunNativeCacheGC = true,
                .Vacuum = true,
            }) catch |err| {
                d.catalog.storage_maintaining = false;
                data.setStorageMaintainResult(d, false, @errorName(err));
                return err;
            };
            return;
        },
        .reveal_data_dir => {
            const dir = wb.fallback(d.modal.data.data_dir, d.config.dir);
            if (dir.len > 0) try platform.revealPath(d.a, dir);
            return;
        },
        .restart_backend_daemon => return restart(d),
        .shutdown_daemon_and_quit => {
            d.daemon_shutdown_requested = true;
            d.rpc("shutdown", null) catch {};
            d.quit = true;
            return;
        },
        .refresh_usage => {
            if (d.worker == null) {
                data.setManualQuotaError(d, d.modal.local("Backend is offline — unable to refresh quota.", "后端未连接，无法刷新配额。"));
                return;
            }
            data.beginManualQuotaRefresh(d, 2);
            d.rpc("usage.stats", null) catch {};
            d.rpc("providers.quotas", .{ .force = true }) catch |err| {
                data.finishManualQuotaRequest(d, @errorName(err));
            };
            d.rpc("probe", p.ProbeParams{ .Force = true, .ManualQuota = true }) catch |err| {
                data.finishManualQuotaRequest(d, @errorName(err));
            };
            return;
        },
        .reset_codex_quota => {
            const state = d.store.settings orelse return error.SettingsNotLoaded;
            const account = state.value.codex_auth orelse return error.CodexLoginRequired;
            var token: [16]u8 = undefined;
            try d.io.randomSecure(&token);
            const key = std.fmt.bytesToHex(token, .lower);
            d.catalog.codex_reset_busy = true;
            d.catalog.codex_reset_error = "";
            return d.rpc("codex.quota.reset", .{ .email = account.email, .workspace = account.workspace, .idempotency_key = &key });
        },
        .reset_codex_quota_card => |v| {
            const state = d.store.settings orelse return error.SettingsNotLoaded;
            const account = state.value.codex_auth orelse return error.CodexLoginRequired;
            var token: [16]u8 = undefined;
            try d.io.randomSecure(&token);
            const fallback_key = std.fmt.bytesToHex(token, .lower);
            const key = if (v.idempotency_key.len > 0) v.idempotency_key else &fallback_key;
            d.catalog.codex_reset_busy = true;
            d.catalog.codex_reset_error = "";
            return d.rpc("codex.quota.reset", .{ .email = account.email, .workspace = account.workspace, .credit_id = v.credit_id, .idempotency_key = key });
        },
        .project_import, .project_create, .project_clone => {
            const kind: platform.PathKind = if (action == .project_create)
                .{ .new_directory = d.work.tr("New project folder", "新建项目文件夹") }
            else
                .directory;
            const path = try platform.selectPath(d.a, d.window, kind) orelse return;
            defer d.a.free(path);
            switch (action) {
                .project_import => try d.rpc("project.import", .{ .Path = path }),
                .project_create => try d.rpc("project.create", .{ .ParentDir = std.fs.path.dirname(path) orelse ".", .Name = std.fs.path.basename(path) }),
                else => {
                    const url = (try d.modal.editor(st.id("clone.url"), "", false)).text();
                    if (url.len == 0) return error.EnterRepositoryURL;
                    try d.rpc("project.clone", .{ .URL = url, .ParentDir = path });
                },
            }
            return;
        },
        .project_import_path => |v| return d.rpc("project.import", .{ .Path = v.path }),
        .project_create_named => |v| return d.rpc("project.create", .{ .ParentDir = v.parent_dir, .Name = v.name }),
        .project_clone_repo => |v| {
            if (v.url.len == 0) return error.EnterRepositoryURL;
            const dir = if (v.parent_dir.len > 0) v.parent_dir else (try platform.selectPath(d.a, d.window, .directory) orelse return);
            defer if (v.parent_dir.len == 0) d.a.free(dir);
            return d.rpc("project.clone", .{ .URL = v.url, .ParentDir = dir });
        },
        .project_browse_parent => |editor_key| {
            const path = try platform.selectPath(d.a, d.window, .directory) orelse return;
            defer d.a.free(path);
            const slash = try d.a.dupe(u8, path);
            defer d.a.free(slash);
            for (slash) |*ch| if (ch.* == '\\') {
                ch.* = '/';
            };
            const ed = try d.modal.editor(editor_key, "", false);
            try ed.setText(slash);
            ed.moveDocEnd(false);
            d.c.requestFrame();
            return;
        },
        .project_update => |v| return d.rpc("project.update", v),
        .set_agenticfs => |v| return d.rpc("agenticfs.configure", .{ .enabled = v.enabled, .control_revision = v.revision }),
        .project_pin => |v| return d.rpc("project.update", p.ProjectUpdateParams{ .ProjectID = v.id, .Pinned = v.enabled }),
        .project_archive => |v| return d.rpc("project.update", p.ProjectUpdateParams{ .ProjectID = v.id, .Archived = v.enabled }),
        .project_remove => |id| return d.rpc("project.remove", .{ .ProjectID = id }),
        .extension_reload => return d.rpc("extensions.get", data.extensionsQuery(d)),
        .extensions_save_settings => |v| return saveExtensions(d, v),
        .project_extensions_save => |v| {
            if (!supportsPatches(d)) return saveExtensions(d, v.legacy);
            data.invalidateRuntimeCommands(d);
            if (v.overrides) |overrides| return d.rpc("project.settings.save", .{ .project_id = v.project_id, .extensions = overrides });
            return d.rpc("project.settings.reset", .{ .project_id = v.project_id, .extensions = true });
        },
        .extension_create_skill => |v| return d.rpc("extensions.skill.create", .{ .name = v.name, .description = v.description, .content = v.content }),
        .extension_read_skill => |key| return d.rpc("extensions.skill.read", .{ .key = key }),
        .extension_save_skill => |v| return d.rpc("extensions.skill.save_content", .{ .key = v.key, .content = v.content }),
        .extension_delete_skill => |key| return d.rpc("extensions.skill.delete", .{ .key = key }),
        .extension_save_mcp => |v| {
            var ext = (d.catalog.extensions_preview orelse d.catalog.extensions).settings;
            var list: std.ArrayList(p.MCPServerConfig) = .empty;
            var replaced = false;
            for (ext.mcp_servers orelse &.{}) |item| {
                if (same(item.id, v.id)) {
                    try list.append(d.c.temp(), v);
                    replaced = true;
                } else try list.append(d.c.temp(), item);
            }
            if (!replaced) try list.append(d.c.temp(), v);
            ext.mcp_servers = list.items;
            return saveExtensions(d, ext);
        },
        .extension_import_mcp_json => |raw| return d.rpc("extensions.mcp.import_json", .{ .json = raw }),
        .extension_delete_mcp => |key| {
            var ext = (d.catalog.extensions_preview orelse d.catalog.extensions).settings;
            var list: std.ArrayList(p.MCPServerConfig) = .empty;
            for (ext.mcp_servers orelse &.{}) |item| if (!same(item.id, key) and !same(item.name, key)) try list.append(d.c.temp(), item);
            ext.mcp_servers = list.items;
            return saveExtensions(d, ext);
        },
        .extension_import_local_plugin => {
            if (try platform.selectPath(d.a, d.window, .directory)) |dir| {
                defer d.a.free(dir);
                try d.rpc("extensions.plugin.import", .{ .path = dir });
            }
            return;
        },
        .extension_plugin_reload => |id| return d.rpc("extensions.plugin.reload", .{ .plugin_id = id }),
        .extension_delete_plugin => |id| return d.rpc("extensions.plugin.delete", .{ .id = id }),
        .extension_search_market => |v| return d.rpc("extensions.pi_market.search", .{ .query = v }),
        .extension_pi_check_compat => |spec| return d.rpc("extensions.pi_market.check_compat", .{ .spec = spec }),
        .extension_pi_install => |spec| return d.rpc("extensions.plugin.install_pi", .{ .spec = spec }),
        .extension_pi_update => |id| return d.rpc("extensions.plugin.update_pi", .{ .id = id }),
        .extension_save_hook => |v| {
            var ext = (d.catalog.extensions_preview orelse d.catalog.extensions).settings;
            var list: std.ArrayList(p.HookConfig) = .empty;
            var replaced = false;
            for (ext.hooks orelse &.{}) |item| {
                if (same(item.id, v.id)) {
                    try list.append(d.c.temp(), v);
                    replaced = true;
                } else try list.append(d.c.temp(), item);
            }
            if (!replaced) try list.append(d.c.temp(), v);
            ext.hooks = list.items;
            return saveExtensions(d, ext);
        },
        .extension_delete_hook => |key| {
            var ext = (d.catalog.extensions_preview orelse d.catalog.extensions).settings;
            var list: std.ArrayList(p.HookConfig) = .empty;
            for (ext.hooks orelse &.{}) |item| if (!same(item.id, key)) try list.append(d.c.temp(), item);
            ext.hooks = list.items;
            return saveExtensions(d, ext);
        },
        .extension_import_host => |v| switch (v.kind) {
            .skill => return d.rpc("extensions.skill.import", .{ .key = v.key }),
            .plugin => return d.rpc("extensions.plugin.import", .{ .key = v.key }),
            .mcp, .hook => return d.rpc("extensions.get", data.extensionsQuery(d)),
        },
        .extension_probe => |key| {
            for (d.modal.data.extensions.mcps orelse &.{}) |item| if (same(key, item.key)) return d.rpc("extensions.probe_mcp", item.config);
            return error.ServerNotFound;
        },
        .extension_test_hook => |key| {
            for (d.modal.data.extensions.hooks orelse &.{}) |item| if (same(key, item.key)) return d.rpc("extensions.test_hook", .{ .config = item.config });
            return error.HookNotFound;
        },
        .computer_refresh => {
            try d.rpc("computer.status", null);
            try d.rpc("computer.check_update", .{ .force = false });
            return d.rpc("computer.list_tools", null);
        },
        .computer_set_enabled => |en| return d.rpc("computer.set_enabled", .{ .enabled = en }),
        .computer_set_config => |cfg| return d.rpc("computer.set_config", cfg),
        .computer_check_update => return d.rpc("computer.check_update", .{ .force = true }),
        .computer_install => return d.rpc("computer.install", .{ .progress_only = true }),
        .computer_update => return d.rpc("computer.update", .{ .progress_only = true, .target_version = if (d.catalog.computer) |comp| comp.update.latest_version else "" }),
        .computer_install_cancel => return d.rpc("computer.install.cancel", .{ .progress_only = true }),
        .computer_grant_permissions => return d.rpc("computer.grant_permissions", .{}),
        .computer_list_tools => return d.rpc("computer.list_tools", null),
        .automation_set_enabled => |v| {
            if (pref.AutomationEnabled == null) pref.AutomationEnabled = .{};
            try pref.AutomationEnabled.?.map.put(d.prefs.arena.allocator(), try d.own(v.id), v.enabled);
            d.catalog.rules_dirty = true;
        },
        .tailnet => |intent| return @import("tailnet.zig").act(d, intent),
        .relay_refresh => {
            try @import("tailnet.zig").refresh(d);
            return d.rpc("relay.status", .{});
        },
        .relay_save_config => |cfg| return d.rpc("relay.config", cfg),
        .relay_pair_start => return d.rpc("relay.pair.start", .{}),
        .relay_pair_cancel => return d.rpc("relay.pair.cancel", .{}),
        .relay_invite_create => return d.rpc("relay.invite.create", .{}),
        .relay_peer_revoke => |v| return d.rpc("relay.peer.revoke", .{ .peer_id = v }),
        .relay_client_connect => |id| return d.rpc("relay.client.connect", .{ .host_id = id }),
        .relay_client_disconnect => return d.rpc("relay.client.disconnect", .{}),
        .relay_client_ping => return d.rpc("relay.client.ping", .{}),
        .relay_client_remove => |id| return d.rpc("relay.client.remove", .{ .host_id = id }),
        .relay_client_pair => |v| return d.rpc("relay.client.pair", v),
        .provider_detect_magpie => return d.rpc("providers.detect_magpie", .{}),
        .set_provider_global_flags => |v| {
            if (supportsPatches(d)) return submitPatch(d, "settings.patch", v);
            var snapshot = try editableSettings(d);
            const a = d.c.temp();
            try snapshot.object.put(a, "auto_sync_local_magpie", .{ .bool = v.auto_sync_local_magpie });
            try snapshot.object.put(a, "bridge_codex_to_pi", .{ .bool = v.bridge_codex_to_pi });
            return saveSettings(d, snapshot);
        },
        .provider_oauth_start => |v| return d.rpc("providers.oauth.start", .{ .provider_id = v.provider_id, .base_url = v.base_url }),
        .provider_oauth_cancel => |id| return d.rpc("providers.oauth.cancel", .{ .provider_id = id }),
        .provider_oauth_logout => |id| return d.rpc("providers.oauth.logout", .{ .provider_id = id }),
        .provider_fingerprint_start => |req| return startProviderFingerprint(d, req),
        .provider_fingerprint_status => |job_id| return data.fingerprintAction(d, job_id, false),
        .provider_fingerprint_cancel => |job_id| return data.fingerprintAction(d, job_id, true),
        .set_terminal => |v| {
            try v.apply(pref, d.prefs.arena.allocator());
            d.pane.terminal.font_size = @floatFromInt(v.size);
        },
        .select_model_default => |v| {
            // Own strings BEFORE saveRuntime (which replaces settings_json and frees the old JSON buffer).
            const rt = try runtimeForDefault(d, v);
            const owned_provider = try d.own(v.provider);
            const owned_model = try d.own(rt.model);
            const owned_effort = try d.own(v.effort);
            try saveRuntime(d, .{ .runtime = rt.runtime, .model = owned_model, .effort = owned_effort });
            pref.LastRuntime = rt.runtime;
            pref.LastProvider = owned_provider;
            pref.LastModel = owned_model;
            d.work.compose.has_resolved = false;
            pref.LastEffort = owned_effort;
        },
        .toggle_favorite_model => |v| try favorite(d, .{ .model = v.model, .provider = v.provider, .runtime = pref.LastRuntime }, null),
        .thread_unarchive => |v| return d.rpc("thread.unarchive", .{ .ThreadID = v }),
        .thread_delete => |v| return d.rpc("thread.delete", .{ .ThreadID = v }),
        .sandbox_save => |v| return d.rpc("sandbox.config.save", v),
        .sandbox_test => |v| return d.rpc("sandbox.test", v),
        .pick_project => |id| {
            d.modal.picker.open = false;
            return projectSelect(d, id);
        },
        .palette_execute => |target| {
            d.modal.palette.open = false;
            switch (target) {
                .command => |cmd| try command(d, cmd),
                .theme => |v| appearance(d, v, null, null),
                .tab => |tab| try d.settingsTab(tab),
                .thread => |id| {
                    for (d.modal.data.threads) |t| if (same(id, t.ID)) return d.select(t.ProjectID, id);
                },
            }
            return;
        },
        inline else => |payload, tag| return settingsCommand(d, @unionInit(SettingsCommand, @tagName(tag), payload)),
    }
    d.changed();
}
pub fn workspaceAction(d: *D, a: root.workspace.WorkspaceAction) anyerror!void {
    const tid = d.store.active_thread;
    const pid = d.store.active_project;
    switch (a) {
        .open_file => |path| {
            if (videoMimeType(path).len != 0) {
                const folders: []const p.WorkspaceFolder = if (activeProject(d)) |pr| (pr.Folders orelse &.{}) else &.{};
                const full = try resolveWorkspaceDiskPath(d.c.temp(), try workspaceRoot(d), folders, path);
                return playVideo(d, .{ .path = full }, "");
            }
            d.pane.closeExternalPreview();
            try openDocument(d, path, 0, 0, false);
        },
        .discard_and_open => |v| {
            try openDocument(d, v.path, @intCast(@max(0, v.line)), @intCast(@max(0, v.last)), true);
        },
        .preview_page => |index| if (d.pane.external_preview) |*preview| {
            const markdown = preview.markdown_preview;
            try previewFile(d, preview.path, index, preview.preview_page.?.hex);
            if (!markdown) d.pane.external_preview.?.markdown_preview = false;
        },
        .open_dir => |path| try data.openDirChain(d, path),
        .refresh_files => try data.refreshFilesTree(d),
        .delete_file => |path| try d.rpc("file.delete", p.FileParams{ .ThreadID = tid, .ProjectID = pid, .Path = path }),
        .reveal_file, .open_external_file => |path| {
            const root_dir = workspaceRoot(d) catch "";
            const folders: []const p.WorkspaceFolder = if (activeProject(d)) |pr| (pr.Folders orelse &.{}) else &.{};
            const full = try resolveWorkspaceDiskPath(d.c.temp(), root_dir, folders, path);
            try ExternalOpener.submit(d, .{ .action = if (a == .reveal_file) .reveal else .open, .path = full });
        },
        .open_file_line => |v| {
            d.pane.closeExternalPreview();
            d.pane.tab = .files;
            d.prefs.value.WorkspacePage = @backingInt(d.pane.tab);
            if (!d.work.workspace_open) try d.togglePane();
            const line: usize = @intCast(@max(1, v.line));
            const last: usize = @intCast(@max(v.line, v.last));
            try openDocument(d, v.path, line, last, false);
        },
        .cancel_run => |run_id| try d.rpc("run.cancel", p.RunParams{ .RunID = run_id }),
        .inspect_run => |run_id| {
            if (d.store.snapshot) |snap| {
                for (snap.value.Runs orelse &.{}) |run| {
                    if (same(run.ID, run_id) and run.ThreadID.len > 0) {
                        try d.switchMode(.chat);
                        try d.select(pid, run.ThreadID);
                        break;
                    }
                }
            }
        },
        .task_accept => |task_id| try d.rpc("task.accept", .{ .ID = task_id }),
        .task_request_revision => |task_id| try d.rpc("task.delegate", .{ .ID = task_id, .Action = "request_revision" }),
        .task_cancel => |task_id| {
            var run_id: []const u8 = task_id;
            if (d.store.snapshot) |snap| for (snap.value.Tasks orelse &.{}) |task| {
                if (same(task.ID, task_id)) {
                    const rid = if (task.ReviewRunID.len > 0) task.ReviewRunID else if (task.CheckRunID.len > 0) task.CheckRunID else task.WorkerRunID;
                    if (rid.len > 0) {
                        run_id = rid;
                        break;
                    }
                }
            };
            try d.rpc("run.cancel", .{ .RunID = run_id });
        },
        .task_open_worker => |thread_id| {
            if (thread_id.len > 0) {
                try d.switchMode(.chat);
                try d.select(pid, thread_id);
            }
        },
        .task_open_review => |review_id| try d.rpc("review.get", .{ .ID = review_id }),
        .select_change => |path| {
            if (d.catalog.diffs.get(path)) |cached| {
                try d.pane.files.diff.setPatch(cached);
                d.c.requestFrame();
            } else {
                try d.rpc("diff", p.FileParams{ .ThreadID = tid, .ProjectID = pid, .Path = path });
            }
        },
        .save_file => |v| {
            const files = &d.pane.files;
            if (files.save_ticket != null) return;
            files.save_ticket = try d.submit("file.save", .{ .ThreadID = tid, .ProjectID = pid, .Path = v.path, .Text = v.text, .Digest = v.digest, .WorkspaceRevision = files.workspace_revision });
            files.switch_after_save = v.switch_after;
            d.c.requestFrame();
        },
        .toggle_diff_split => |v| {
            d.pane.files.split = v;
            d.prefs.value.DiffSplit = v;
            d.changed();
        },
        .git_checkout => |v| {
            try d.rpc("git.checkout", .{ .ThreadID = tid, .ProjectID = pid, .Branch = v.name, .Remote = v.remote });
            try d.rpc("git.log", p.GitLogParams{ .ThreadID = tid, .ProjectID = pid, .Dir = d.pane.git.activeRepoDir(), .IncludeBranches = true });
        },
        .git_sync => |v| {
            if (v == .pull) {
                try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "pull" });
            } else {
                try d.rpc("git.sync", .{ .ThreadID = tid, .ProjectID = pid, .Action = @tagName(v) });
            }
            try d.rpc("git.log", p.GitLogParams{ .ThreadID = tid, .ProjectID = pid, .Dir = d.pane.git.activeRepoDir(), .IncludeBranches = true });
        },
        .git_action => |v| try d.rpc("git.commit.detail", .{ .ThreadID = tid, .ProjectID = pid, .Dir = d.pane.git.activeRepoDir(), .Hash = v.inspect_commit }),
        .git_log_query => |v| try d.rpc("git.log", p.GitLogParams{ .ThreadID = tid, .ProjectID = pid, .Dir = d.pane.git.activeRepoDir(), .Branch = v.branch, .Query = v.query, .Skip = v.skip, .FirstParent = v.first_parent, .IncludeBranches = true }),
        .git_op => |v| {
            switch (v.op) {
                .create_branch => try d.rpc("git.checkout", .{ .ThreadID = tid, .ProjectID = pid, .Branch = v.name, .StartPoint = v.target, .Create = true, .Remote = false }),
                .rename_branch => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "rename_branch", .Target = v.target, .NewName = v.name }),
                .create_tag => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "create_tag", .Target = v.target, .NewName = v.name }),
                .delete_tag => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "delete_tag", .Target = wb.fallback(v.name, v.target) }),
                .reset_soft => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "reset", .Target = v.target, .Mode = "soft" }),
                .reset_mixed => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "reset", .Target = v.target, .Mode = "mixed" }),
                .reset_hard => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "reset", .Target = v.target, .Mode = "hard" }),
                .amend => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "amend", .Message = v.name }),
                .restore_file => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = "restore_file", .Target = v.target, .Path = v.name }),
                else => try d.rpc("git.action", .{ .ThreadID = tid, .ProjectID = pid, .Action = @tagName(v.op), .Target = v.target, .Name = v.name }),
            }
            const keep_branch = if (v.op == .delete_branch and std.mem.eql(u8, d.pane.git.log.branch_filter, v.target))
                ""
            else if (v.op == .rename_branch and std.mem.eql(u8, d.pane.git.log.branch_filter, v.target))
                v.name
            else
                d.pane.git.log.branch_filter;
            try d.rpc("git.log", p.GitLogParams{ .ThreadID = tid, .ProjectID = pid, .Dir = d.pane.git.activeRepoDir(), .Branch = keep_branch, .FirstParent = d.pane.git.first_parent, .IncludeBranches = true });
        },
        .github_query => |v| try d.rpc(if (v.kind == .issues) "github.issue.list" else "github.pr.list", .{ .ProjectID = pid, .ThreadID = tid, .State = v.state, .Query = v.query }),
        .github_refresh => |kind| try data.gitHubList(d, kind),
        .github_detail => |item| try data.gitHubDetail(d, item),
        .github_create_pr => |v| {
            try d.rpc("github.pr.create", .{ .ProjectID = pid, .ThreadID = tid, .Title = v.title, .Body = v.body, .Base = v.base, .Head = v.head, .Draft = v.draft });
            try d.rpc("github.pr.list", .{ .ProjectID = pid, .ThreadID = tid, .State = @tagName(d.pane.git.hub_state) });
        },
        .github_comment => |v| {
            try d.rpc(if (v.item.kind == .issues) "github.issue.comment" else "github.pr.comment", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.item.number, .Body = v.text });
            try d.rpc(if (v.item.kind == .issues) "github.issue.detail" else "github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.item.number });
        },
        .github_merge_pr => |n| {
            try d.rpc("github.pr.merge", .{ .ProjectID = pid, .ThreadID = tid, .Number = n, .Method = "merge" });
            try d.rpc("github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = n });
        },
        .github_merge_pr_opts => |v| {
            try d.rpc("github.pr.merge", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number, .Method = @tagName(v.method), .DeleteBranch = v.delete_branch });
            try d.rpc("github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number });
        },
        .github_approve_pr => |n| {
            try d.rpc("github.pr.review", .{ .ProjectID = pid, .ThreadID = tid, .Number = n, .Event = "APPROVE" });
            try d.rpc("github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = n });
        },
        .github_review_pr => |v| {
            try d.rpc("github.pr.review", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number, .Event = switch (v.event) {
                .approve => "APPROVE",
                .request_changes => "REQUEST_CHANGES",
                .comment => "COMMENT",
            }, .Body = v.body });
            try d.rpc("github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number });
        },
        .github_pr_action => |v| {
            try d.rpc("github.pr.action", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number, .Action = @tagName(v.action) });
            try d.rpc("github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number });
        },
        .github_reply_thread => |v| {
            try d.rpc("github.pr.comment", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number, .ReplyThreadID = v.thread_id, .Body = v.body });
            try d.rpc("github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number });
        },
        .github_resolve_thread => |v| {
            try d.rpc("github.pr.resolve_thread", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number, .ReviewThreadID = v.thread_id, .Resolve = v.resolved });
            try d.rpc("github.pr.detail", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number });
        },
        .github_check_log => |v| try d.rpc("github.pr.check_log", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.pr_number, .CheckName = v.name, .RunID = v.run_id }),
        .github_agent_fix => |v| {
            const prompt = try std.fmt.allocPrint(d.c.temp(), "Please investigate and fix GitHub PR #{d} ({s}: {s}).", .{ v.pr_number, @tagName(v.kind), wb.fallback(v.check_name, "PR feedback") });
            try d.switchMode(.chat);
            try d.send(pid, .{ .ThreadID = tid, .Text = prompt }, false);
        },
        .github_watch_pr => |v| d.noticeKind(.info, if (v.watch) d.work.tr("Watching PR updates", "已开启 PR 监听") else d.work.tr("Stopped watching PR", "已取消 PR 监听")),
        .github_close => |v| try d.rpc(if (v.kind == .issues) "github.issue.state" else "github.pr.action", .{ .ProjectID = pid, .ThreadID = tid, .Number = v.number, .Action = "close" }),
        .github_reopen_issue => |number| try d.rpc("github.issue.state", .{ .ProjectID = pid, .ThreadID = tid, .Number = number, .Action = "reopen" }),
        .terminal_input => |v| {
            if (!d.terminal_ready or !d.terminalVisible()) return;
            const enc = std.base64.standard.Encoder;
            const buf = try d.a.alloc(u8, enc.calcSize(v.len));
            defer d.a.free(buf);
            const input = enc.encode(buf, v);
            if (d.activeCliPtyBlock()) |id| {
                try d.rpc("cli.pty.input", .{ .block_id = id, .attachment = &d.attachment, .pane = d.terminal_pane, .input = input });
            } else try d.rpc("terminal.input", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment, .pane = d.terminal_pane, .input = input });
        },
        .terminal_resize => |v| {
            if (!d.terminal_ready or !d.terminalVisible()) return;
            const size = .{ .Cols = v.cols, .Rows = v.rows };
            // A split pane reports its own cell size; 0 means the active pane.
            const pane = if (v.pane != 0) v.pane else d.terminal_pane;
            if (d.activeCliPtyBlock()) |id| {
                try d.rpc("cli.pty.resize", .{ .block_id = id, .attachment = &d.attachment, .pane = pane, .size = size });
            } else try d.rpc("terminal.resize", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment, .pane = pane, .size = size });
        },
        .terminal_split_h, .terminal_split_v => {
            const vertical = a == .terminal_split_v;
            const dir = if (vertical) "vertical" else "horizontal";
            d.terminal_focus_ticket = if (d.activeCliPtyBlock()) |id|
                try d.submit("cli.pty.split", .{ .block_id = id, .attachment = &d.attachment, .pane = d.terminal_pane, .vertical = vertical, .Vertical = vertical, .direction = dir })
            else
                try d.submit("terminal.split", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment, .pane = d.terminal_pane, .Vertical = vertical, .direction = dir });
        },
        .terminal_close_pane => |pane_str| {
            const pane_num = std.fmt.parseInt(i32, pane_str, 10) catch d.terminal_pane;
            if (d.activeCliPtyBlock()) |id| {
                try d.rpc("cli.pty.closePane", .{ .block_id = id, .attachment = &d.attachment, .pane = pane_num });
            } else try d.rpc("terminal.closePane", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment, .pane = pane_num });
        },
        .terminal_focus_pane => |pane_str| {
            const pane_num = std.fmt.parseInt(i32, pane_str, 10) catch d.terminal_pane;
            // Keyboard input goes to the clicked pane before the daemon replies.
            if (pane_num > 0 and d.pane.terminal.hasPane(pane_num)) {
                d.terminal_pane = pane_num;
                d.pane.terminal.active_pane = pane_num;
            }
            if (d.activeCliPtyBlock()) |id| {
                try d.rpc("cli.pty.focus", .{ .block_id = id, .attachment = &d.attachment, .pane = pane_num });
            } else try d.rpc("terminal.focus", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment, .pane = pane_num });
        },
        .terminal_split_ratio => |v| {
            if (!d.terminal_ready or !d.terminalVisible()) return;
            if (d.activeCliPtyBlock()) |id| {
                try d.rpc("cli.pty.ratio", .{ .block_id = id, .attachment = &d.attachment, .split = v.split, .ratio = v.ratio });
            } else try d.rpc("terminal.ratio", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment, .split = v.split, .ratio = v.ratio });
        },
        .terminal_restart => {
            if (d.activeCliPtyBlock()) |id| {
                try workAction(d, .{ .cli_reopen_tab = id });
            } else if (d.terminalVisible() and d.terminal_ready) {
                d.terminal_focus_ticket = try d.submit("terminal.stop", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment });
            } else {
                try data.syncTerminal(d);
                d.focusTerminal();
            }
        },
        .terminal_close => {
            if (d.terminal_ready) {
                try d.rpc("terminal.stop", .{ .ThreadID = data.sessionTerminalTarget(d), .Attachment = &d.attachment });
            }
        },
        .terminal_open_settings => try d.settingsTab(.cli_terminal),
        .terminal_clear => if (d.pane.terminal.terminal != null) {
            try d.pane.terminal.feed("\x1b[3J\x1b[2J\x1b[H");
            d.c.requestFrame();
        },
        .browser_navigate => |v| try d.rpc("browser.navigate", v),
        .browser_reload_ignore_cache => |tab_id| {
            if (d.catalog.surface) |surface| {
                try surface.send(.{ .type = "reload", .tab_id = tab_id, .ignore_cache = true });
            } else try d.rpc("browser.action", .{ .tab_id = tab_id, .action = "reload" });
        },
        .browser_new_tab => try d.rpc("browser.open", .{ .thread_id = data.browserOwner(d), .url = "about:blank", .focused = true }),
        .browser_close_tab => |id| try d.rpc("browser.close", .{ .tab_id = id }),
        .browser_return_control => |v| try d.rpc("browser.return_control", v),
        .browser_take_control => |v| try d.rpc("browser.take_control", v),
        .browser_stop_task => |v| try d.rpc("browser.stop_task", v),
        .browser_select_tab, .browser_back, .browser_forward, .browser_stop, .browser_reload => |id| try d.rpc("browser.action", .{ .tab_id = id, .action = switch (a) {
            .browser_select_tab => "focus",
            .browser_back => "back",
            .browser_forward => "forward",
            .browser_reload => "reload",
            else => "stop",
        } }),
        .browser_find => |v| try d.rpc("browser.find", v),
        .browser_zoom => |v| {
            for (d.pane.browser.tabs) |rec| if (rec.snapshot.tab_id == v.tab_id) {
                const cur = if (std.math.isFinite(rec.snapshot.zoom) and rec.snapshot.zoom > 0) rec.snapshot.zoom else 1.0;
                try d.rpc("browser.zoom", .{ .tab_id = v.tab_id, .dir = @as(i32, if (v.factor == 1) 0 else if (v.factor > cur) 1 else -1) });
                break;
            };
        },
        .browser_bookmark => |id| {
            for (d.pane.browser.tabs) |rec| if (rec.snapshot.tab_id == id) {
                const saved = for (d.pane.browser.bookmarks) |b| {
                    if (same(b.url, rec.snapshot.url)) break true;
                } else false;
                try d.rpc("browser.set_bookmark", .{ .url = rec.snapshot.url, .title = rec.snapshot.title, .saved = !saved });
                break;
            };
        },
        .browser_engine_action => |act| switch (act) {
            .install => try d.rpc("browser.install", .{}),
            .retry => if (d.pane.browser.surface_unavailable) @import("browser.zig").retry(d) else try d.rpc("browser.ensure", .{ .force = true }),
            .restart => try d.rpc("browser.ensure", .{ .force = true }),
        },
        .browser_clear_data => |v| {
            const kind: Str = if (v.cache and v.cookies) "all" else if (v.cookies) "cookies" else "cache";
            const origin = if (d.pane.browser.record(v.tab_id)) |rec| rec.snapshot.url else "";
            try d.rpc("browser.clear_site_data", .{ .tab_id = v.tab_id, .origin = origin, .kind = kind, .cache = v.cache, .cookies = v.cookies });
        },
        .browser_command => |v| switch (v.command) {
            .open_external => if (v.url.len > 0) try platform.openUrl(d.a, v.url),
            .open_link_new_tab => try d.rpc("browser.open", .{ .thread_id = data.browserOwner(d), .url = wb.fallback(v.url, "about:blank"), .focused = true }),
            .incognito => try d.rpc("browser.open", .{ .thread_id = data.browserOwner(d), .url = "about:blank", .focused = true, .private = true }),
            .pin, .unpin => try d.rpc("browser.pin_tab", .{ .tab_id = v.tab_id, .pinned = v.command == .pin }),
            .save_pdf => try d.rpc("browser.save_pdf", .{ .tab_id = v.tab_id }),
            .open_download, .reveal_download, .cancel_download => try d.rpc("browser.download_action", .{ .id = v.extra, .action = @tagName(v.command) }),
            .save_bookmark => try d.rpc("browser.set_bookmark", .{ .url = v.url, .title = v.extra, .saved = true }),
            .delete_bookmark => try d.rpc("browser.set_bookmark", .{ .url = v.url, .saved = false }),
            .remove_history_item => try d.rpc("browser.remove_history", .{ .url = v.url, .all = false }),
            .clear_history => try d.rpc("browser.remove_history", .{ .all = true }),
            .reopen_tab => try d.rpc("browser.reopen_tab", .{ .thread_id = data.browserOwner(d) }),
            .devtools => try d.rpc("browser.native_action", .{ .tab_id = v.tab_id, .action = "dev_tools" }),
            .mute, .unmute => try d.rpc("browser.native_action", .{ .tab_id = v.tab_id, .action = "set_muted", .muted = v.command == .mute }),
            else => try d.rpc("browser.native_action", .{ .tab_id = v.tab_id, .action = @tagName(v.command) }),
        },
        .browser_dialog_reply => |v| try d.rpc("browser.dialog", .{ .tab_id = v.tab_id, .id = v.dialog_id, .accept = v.accept, .text = v.text }),
        .browser_permission_reply => |v| try d.rpc("browser.permission", .{ .tab_id = v.tab_id, .id = v.request_id, .allow = v.allow, .persist = v.persist }),
        .browser_context_menu => |v| try d.rpc("browser.context_menu", .{ .tab_id = v.tab_id, .id = v.menu_id, .action = v.action }),
        .browser_file_picker => |v| try answerFilePicker(d, v),
        .browser_site_data => |v| {
            const origin = if (d.pane.browser.record(v.tab_id)) |rec| rec.snapshot.url else "";
            if (v.reset_permissions) try d.rpc("browser.reset_site_permissions", .{ .tab_id = v.tab_id, .origin = origin });
            try d.rpc("browser.site_data", .{ .tab_id = v.tab_id, .origin = origin });
        },
        .browser_pointer, .browser_wheel, .browser_key, .browser_frame_read, .browser_resize => try data.surfaceAction(d, a),
    }
}
pub fn studioAction(d: *D, a: root.studio.StudioAction) anyerror!void {
    const pid = d.store.active_project;
    switch (a) {
        .dag_start_run => |v| try d.rpc("dag.run.start", .{ .project_id = root.dagProjectId(d), .target = v.id, .kind = "flow", .caller_thread_id = d.store.active_thread }),
        .dag_save_workflow => |v| try d.rpc("dag.workflow.save", v),
        .dag_select_workflow => |id| try d.rpc("dag.studio.get", .{ .template_id = id }),
        .dag_create_workflow => |name| try d.rpc("dag.workflow.save", p.DagWorkflow{ .id = name, .name = name }),
        .dag_delete_workflow => |id| try d.rpc("dag.workflow.delete", .{ .id = id }),
        .dag_select_run => |id| {
            d.studio.dag.run_id = try d.own(id);
            try d.rpc("dag.run.get", .{ .run_id = id });
        },
        .dag_resume_run => |id| try d.rpc("dag.run.resume", .{ .run_id = id }),
        .dag_delete_run => |id| try d.rpc("dag.run.delete", .{ .run_id = id }),
        .dag_cancel_run => |id| try d.rpc("dag.run.cancel", .{ .run_id = id }),
        .dag_resolve_gate => |v| try d.rpc("dag.run.resolve", .{ .run_id = v.target.run_id, .node_id = v.target.node_id, .port = v.port }),
        .dag_confirm_timeout => |v| try d.rpc("dag.node.confirm_timeout", .{ .run_id = v.target.run_id, .node_id = v.target.node_id, .action = if (v.cancel) "cancel" else "continue" }),
        .dag_launch_node => |v| try d.rpc("dag.node.launch", .{ .project_id = pid, .title = v.title, .kind = v.kind, .runner = v.runner, .sandbox = v.sandbox, .desc = v.desc }),
        .dag_open_node_terminal => |v| try d.rpc("dag.node.open_terminal", .{ .run_id = v.run_id, .node_id = v.node_id, .mode = "attach" }),
        .board_create_card => |v| {
            var item = v;
            item.project_id = pid;
            try d.rpc("board.create", item);
        },
        .board_update_card => |v| try d.rpc("board.update", .{
            .id = v.id,
            .project_id = wb.fallback(v.project_id, pid),
            .title = v.title,
            .description = v.description,
            .desc_set = true,
            .column = v.column,
            .assigned_agent = v.assigned_agent,
            .workflow = v.workflow,
            .labels = v.labels,
        }),
        .board_move_card => |v| try d.rpc("board.update", .{ .id = v.id, .column = @tagName(v.column) }),
        .board_delete_card => |id| try d.rpc("board.delete", .{ .id = id }),
        .board_sync_github => try d.rpc("board.sync_github", .{ .project_id = pid }),
        .board_generate => |v| try d.rpc("board.generate", .{ .project_id = wb.fallback(v.project_id, pid), .prompt = v.prompt, .runtime = wb.fallback(d.prefs.value.LastRuntime, "codex") }),
        .board_import_issue => |iss| try d.rpc("board.create", p.BoardItem{
            .project_id = pid,
            .title = iss.title,
            .description = iss.body,
            .source = "github",
            .issue_number = iss.number,
            .issue_url = iss.url,
            .column = "backlog",
            .assigned_agent = wb.fallback(d.prefs.value.LastRuntime, "codex"),
            .labels = iss.labels,
        }),
        .board_launch_dag => |id| {
            for (d.studio.board.cards.items) |card| if (same(card.item.id, id)) return d.rpc("board.launch_dag", .{ .project_id = pid, .template = card.item.workflow, .goal = card.item.title, .runtime = card.item.assigned_agent });
            return error.CardNotFound;
        },
        .board_launch_terminal => |id| try d.rpc("board.launch_terminal", .{ .id = id }),
        .handoff_accept => |id| try d.rpc("task.accept", .{ .ID = id }),
        .handoff_request_revision => |id| try d.rpc("task.delegate", .{ .ID = id, .Action = "request_revision" }),
        .handoff_cancel => |id| {
            const run_id = for (d.pane.tasks) |task| {
                if (same(task.ID, id)) {
                    const rid = if (task.ReviewRunID.len > 0) task.ReviewRunID else if (task.CheckRunID.len > 0) task.CheckRunID else task.WorkerRunID;
                    if (rid.len > 0) break rid;
                }
            } else id;
            try d.rpc("run.cancel", .{ .RunID = run_id });
        },
        .handoff_open_worker => |thread_id| {
            if (thread_id.len > 0) {
                try d.switchMode(.chat);
                try d.select(pid, thread_id);
            }
        },
        .handoff_open_finding => |v| try workspaceAction(d, .{ .open_file_line = .{ .path = v.file, .line = v.line } }),
        .cli_attach => |id| {
            try d.setSurface(if (d.work.surface.usesSessions()) d.work.surface else .cli);
            try d.setActiveCliBlock(id);
            try data.syncTerminal(d);
        },
        .hud_refresh_quotas => try settingsAction(d, .refresh_usage),
        .hud_open_settings_tab => |i| try d.settingsTab(@fromBackingInt(@min(i, @backingInt(st.SettingsTab.about)))),
    }
}
