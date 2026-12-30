//! Exercise the same startup selection as the portable desktop build.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    @import("timeline_json.zig").enableAcceleration(init.io);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--print-isa")) {
        const selection = @import("timeline_json/cpu.zig").get();
        const isa = if (selection) |table|
            if (table.fractions != null) "avx512vbmi2" else "avx2"
        else
            "baseline";
        std.debug.print("{s}\n", .{isa});
        return;
    }
    return @import("zbench.zig").main(init);
}
