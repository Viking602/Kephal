//! Windows loader probe for Linux cross builds. The process exits after the check.
const std = @import("std");

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.MissingDllPaths;
    // LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32
    for (args[1..]) |path| {
        const name = try std.unicode.wtf8ToWtf16LeAllocZ(arena, path);
        if (LoadLibraryExW(name, null, 0x100 | 0x800) == null) {
            std.debug.print("Cannot load {s} (Win32 error {d})\n", .{ path, GetLastError() });
            return error.DllLoadFailed;
        }
    }
}
