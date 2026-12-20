//! Use the build's direct Zig implementation when CPU features are known.
//! Portable x86-64 executables also contain isolated optimized objects.
//! Only the selected object ever interprets the private key schedules.
const std = @import("std");
const aes = std.crypto.core.aes;
const local = @import("CachedGcm.zig");
const dynamic = @import("build_options").dispatch_gcm;
pub const available = dynamic or aes.has_hardware_support;

const Mode = enum(u8) { unknown, portable, aesni, vaes, wide };
var selected = std.atomic.Value(Mode).init(.unknown);

const Leaf = struct { a: u32, b: u32, c: u32, d: u32 };

// Adapted from Zig 0.17.1 lib/std/zig/system/x86.zig (MIT).
fn cpuid(id: u32) Leaf {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (a),
          [_] "={ebx}" (b),
          [_] "={ecx}" (c),
          [_] "={edx}" (d),
        : [_] "{eax}" (id),
          [_] "{ecx}" (@as(u32, 0)),
    );
    return .{ .a = a, .b = b, .c = c, .d = d };
}

fn all(value: u32, comptime bits: []const u5) bool {
    const mask = comptime blk: {
        var m: u32 = 0;
        for (bits) |bit| m |= @as(u32, 1) << bit;
        break :blk m;
    };
    return value & mask == mask;
}

fn supportsAvx(c: u32) bool {
    // SSE3, PCLMUL, SSSE3, SSE4.1/2, AES, XSAVE, OSXSAVE and AVX.
    return all(c, &.{ 0, 1, 9, 19, 20, 25, 26, 27, 28 });
}

fn supported(c: u32, xcr0: u32, extra: Leaf) Mode {
    if (!supportsAvx(c) or !all(xcr0, &.{ 1, 2 })) return .portable;
    if (!all(extra.b, &.{5}) or !all(extra.c, &.{ 9, 10 })) return .aesni;
    // AVX512F and BW also require FMA, F16C and OS save/restore of
    // opmask and every ZMM register. Hypervisors can mask any of these.
    if (!all(c, &.{ 12, 29 }) or !all(extra.b, &.{ 16, 30 }) or
        !all(xcr0, &.{ 5, 6, 7 })) return .vaes;
    return .wide;
}

fn detect() Mode {
    const current = selected.load(.monotonic);
    if (current != .unknown) return current;
    const last = cpuid(0).a;
    const c = cpuid(1).c;
    const mode: Mode = if (!supportsAvx(c)) .portable else blk: {
        const xcr0 = asm volatile ("xgetbv"
            : [_] "={eax}" (-> u32),
            : [_] "{ecx}" (@as(u32, 0)),
            : .{ .edx = true });
        break :blk supported(c, xcr0, if (last >= 7) cpuid(7) else std.mem.zeroes(Leaf));
    };
    selected.store(mode, .monotonic);
    return mode;
}

pub fn hardware() bool {
    return if (dynamic) detect() != .portable else aes.has_hardware_support;
}

pub const Payload = [544]u8;
pub const Mask = [240]u8;
pub const Kernel = extern struct {
    init: *const fn (*align(16) Payload, [*]const u8) callconv(.c) void,
    encrypt: *const fn (*align(16) const Payload, [*]u8, *[16]u8, [*]const u8, usize, [*]const u8, usize, *const [12]u8) callconv(.c) void,
    decrypt: *const fn (*align(16) const Payload, [*]u8, [*]const u8, usize, *const [16]u8, [*]const u8, usize, *const [12]u8) callconv(.c) bool,
    init_header: *const fn (*align(16) Mask, [*]const u8) callconv(.c) void,
    block: *const fn (*align(16) const Mask, *[16]u8, *const [16]u8) callconv(.c) void,
};

pub const Table = extern struct { small: Kernel, large: Kernel };

fn table(comptime mode: Mode) *const Table {
    return @extern(*const Table, .{ .name = "kephal_aes_" ++ @tagName(mode) });
}

fn kernel(comptime Aes: type) *const Kernel {
    const ops = switch (detect()) {
        inline .aesni, .vaes, .wide => |mode| table(mode),
        .portable, .unknown => unreachable, // caller checks hardware()
    };
    return if (Aes.key_bits == 128) &ops.small else &ops.large;
}

pub fn Header(comptime Aes: type) type {
    if (!dynamic) return aes.AesEncryptCtx(Aes);
    return struct {
        ops: *const Kernel,
        storage: Mask align(16) = undefined,

        pub fn encrypt(self: *const @This(), out: *[16]u8, sample: *const [16]u8) void {
            self.ops.block(&self.storage, out, sample);
        }
    };
}

pub fn header(comptime Aes: type, key: [Aes.key_bits / 8]u8) Header(Aes) {
    if (!dynamic) return Aes.initEnc(key);
    var state: Header(Aes) = .{ .ops = kernel(Aes) };
    state.ops.init_header(&state.storage, &key);
    return state;
}

pub fn Context(comptime Aes: type) type {
    if (!dynamic) return local.Context(Aes);
    return struct {
        const Self = @This();
        ops: *const Kernel,
        storage: Payload align(16) = undefined,

        pub fn init(key: [Aes.key_bits / 8]u8) Self {
            var state: Self = .{ .ops = kernel(Aes) };
            state.ops.init(&state.storage, &key);
            return state;
        }

        pub fn encrypt(self: *const Self, data: []u8, tag: *[16]u8, src: []const u8, ad: []const u8, nonce: *const [12]u8) void {
            std.debug.assert(data.len == src.len);
            self.ops.encrypt(&self.storage, data.ptr, tag, src.ptr, src.len, ad.ptr, ad.len, nonce);
        }

        pub fn decrypt(self: *const Self, data: []u8, src: []const u8, tag: *const [16]u8, ad: []const u8, nonce: *const [12]u8) error{AuthenticationFailed}!void {
            std.debug.assert(data.len == src.len);
            if (!self.ops.decrypt(&self.storage, data.ptr, src.ptr, src.len, tag, ad.ptr, ad.len, nonce))
                return error.AuthenticationFailed;
        }

        pub fn seal(self: *const Self, data: []u8, tag: *[16]u8, ad: []const u8, nonce: *const [12]u8) void {
            self.encrypt(data, tag, data, ad, nonce);
        }

        pub fn open(self: *const Self, data: []u8, tag: *const [16]u8, ad: []const u8, nonce: *const [12]u8) error{AuthenticationFailed}!void {
            return self.decrypt(data, data, tag, ad, nonce);
        }
    };
}

test {
    // The portable build links the accelerated functions from separate
    // objects. Also run the direct implementation's differential tests.
    _ = local;
}

test "CPUID alone cannot select vector code without OS support" {
    const expect = std.testing.expectEqual;
    const bits = std.math.maxInt(u32);
    const full: Leaf = .{ .a = 0, .b = bits, .c = bits, .d = 0 };
    try expect(Mode.portable, supported(0, bits, full));
    try expect(Mode.portable, supported(bits, 2, full));
    try expect(Mode.aesni, supported(bits, 6, std.mem.zeroes(Leaf)));
    try expect(Mode.vaes, supported(bits, 6, full));
    try expect(Mode.wide, supported(bits, 0xe6, full));
}

test "every supported accelerated object matches portable AES and GCM" {
    if (!dynamic) return;
    const mode = detect();
    const t = std.testing;
    const gcm = std.crypto.aead.aes_gcm;
    var random = std.Random.DefaultPrng.init(1905);
    var plain: [1453]u8 = undefined;
    random.random().bytes(&plain);
    inline for (.{ Mode.aesni, Mode.vaes, Mode.wide }) |tier| {
        if (@backingInt(mode) >= @backingInt(tier)) {
            const engine = table(tier);
            inline for (.{ aes.Aes128, aes.Aes256 }, .{ gcm.Aes128Gcm, gcm.Aes256Gcm }) |Aes, Ref| {
                const ops = if (Aes.key_bits == 128) &engine.small else &engine.large;
                var key: [Ref.key_length]u8 = undefined;
                random.random().bytes(&key);
                var ctx: Context(Aes) = .{ .ops = ops };
                ops.init(&ctx.storage, &key);
                var hp: Header(Aes) = .{ .ops = ops };
                ops.init_header(&hp.storage, &key);
                var expected: [plain.len]u8 = undefined;
                var actual: [plain.len]u8 = undefined;
                const sample = plain[91..107];
                Aes.initEnc(key).encrypt(expected[0..16], sample);
                hp.encrypt(actual[0..16], sample);
                try t.expectEqualSlices(u8, expected[0..16], actual[0..16]);
                for ([_]usize{ 0, 15, 16, 255, 256, 257, plain.len }) |n| {
                    var nonce: [12]u8 = undefined;
                    random.random().bytes(&nonce);
                    const ad = plain[0..19];
                    var tag: [16]u8 = undefined;
                    var expected_tag: [16]u8 = undefined;
                    Ref.encrypt(expected[0..n], &expected_tag, plain[0..n], ad, nonce, key);
                    @memcpy(actual[0..n], plain[0..n]);
                    ctx.seal(actual[0..n], &tag, ad, &nonce);
                    try t.expectEqualSlices(u8, expected[0..n], actual[0..n]);
                    try t.expectEqualSlices(u8, &expected_tag, &tag);
                    try ctx.open(actual[0..n], &tag, ad, &nonce);
                    try t.expectEqualSlices(u8, plain[0..n], actual[0..n]);
                    tag[0] ^= 1;
                    try t.expectError(error.AuthenticationFailed, ctx.open(expected[0..n], &tag, ad, &nonce));
                }
            }
        }
    }
}
