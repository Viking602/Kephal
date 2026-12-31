//! The baseline and optional objects share an ABI of pointers and counts.
//! Only the desktop and daemon entry points need to link the extra objects.
const std = @import("std");
const builtin = @import("builtin");

pub const Level = enum { avx2, vbmi };

pub fn features(comptime level: Level) std.Target.Cpu.Feature.Set {
    const common = [_]std.Target.x86.Feature{ .avx2, .bmi, .bmi2, .popcnt, .lzcnt };
    return std.Target.x86.featureSet(switch (level) {
        .avx2 => &common,
        .vbmi => &(common ++ [_]std.Target.x86.Feature{ .avx512vbmi, .avx512vbmi2, .avx512vl, .avx512dq }),
    });
}

pub fn supports(cpu: std.Target.Cpu, comptime level: Level) bool {
    if (cpu.arch != .x86_64) return false;
    const required = comptime blk: {
        var set = features(level);
        set.populateDependencies(&std.Target.x86.all_features);
        break :blk set;
    };
    return cpu.features.isSuperSetOf(required);
}

// A native or explicitly optimized build uses its own inline implementation.
// This also prevents redispatch from inside either specialized object.
pub fn generic(target: std.Target, mode: std.lang.Optimize) bool {
    return target.cpu.arch == .x86_64 and !target.cpu.has(.x86, .avx2) and
        (target.os.tag == .windows or target.os.tag == .linux) and
        (mode == .fast or mode == .safe);
}

pub const Progress = extern struct { read: usize, written: usize };
pub const Status = enum(u8) { ok, truncated, invalid };
pub const Kernels = extern struct {
    scan: *const fn ([*]const u8, usize, ?[*]u8, *Progress) callconv(.c) Status,
    unescape: *const fn ([*]const u8, usize, [*]u8, usize) callconv(.c) void,
    skip: *const fn ([*]const u8, usize, *usize) callconv(.c) Status,
    fractions: ?*const fn ([*]const u8, usize, [*]f64, usize, *Progress) callconv(.c) void,
};
extern const kephal_json_avx2: Kernels;
extern const kephal_json_vbmi: Kernels;
var selected = std.atomic.Value(?*const Kernels).init(null);

/// Call on startup. Zig's native CPU probe checks both CPUID and OS support
/// for saving vector registers. If detection fails, keep using the baseline.
pub fn enable(io: std.Io) void {
    if (comptime !generic(builtin.target, builtin.mode)) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var diags: std.zig.system.ResolveTargetDiagnostics = .none;
    const actual = std.zig.system.resolveTargetQuery(io, arena.allocator(), .{
        .cpu_model = .native,
        .os_tag = builtin.os.tag,
        .abi = builtin.abi,
    }, &diags) catch return;
    if (supports(actual.cpu, .vbmi)) {
        selected.store(&kephal_json_vbmi, .release);
    } else if (supports(actual.cpu, .avx2)) {
        selected.store(&kephal_json_avx2, .release);
    }
}

pub inline fn get() ?*const Kernels {
    return if (comptime generic(builtin.target, builtin.mode)) selected.load(.acquire) else null;
}

test "dispatch requires every CPU feature used by the specialized object" {
    const t = std.testing;
    var model = builtin.cpu;
    model.arch = .x86_64;
    inline for (.{ Level.avx2, Level.vbmi }) |level| {
        model.features = features(level);
        model.features.populateDependencies(&std.Target.x86.all_features);
        try t.expect(supports(model, level));
        try t.expectEqual(level == .vbmi, supports(model, .vbmi));
        try t.expect(supports(model, .avx2));
        for (std.Target.x86.all_features, 0..) |_, i| {
            const idx: std.Target.Cpu.Feature.Set.Index = @intCast(i);
            if (!model.features.isEnabled(idx)) continue;
            var masked = model;
            masked.features.removeFeature(idx);
            try t.expect(!supports(masked, level));
        }
    }
    model.arch = .aarch64;
    try t.expect(!supports(model, .avx2));
}
