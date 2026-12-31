//! Adapted from Zig 0.17.1 lib/std/crypto/aes_gcm.zig (MIT, Zig contributors).
//! See shared/src/http/THIRD_PARTY.md. Only the immutable standard library
//! AES schedule and the empty GHASH context are shared between packets.
const std = @import("std");
const crypto = std.crypto;
const mem = std.mem;
const Ghash = crypto.onetimeauth.Ghash;

// Adapted from Zig 0.17.1 lib/std/crypto/ghash_polyval.zig, MIT.
// Run its 16-block aggregated GHASH update in independent 128-bit
// lanes. The standard library still owns initialization, the powers
// of H, padding, all partial groups, lengths and finalization.
const builtin = @import("builtin");
const Blocks = struct {
    const lanes = if (builtin.cpu.has(.x86, .avx512f) and builtin.cpu.has(.x86, .avx512bw)) 4 else 2;
    const enabled = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
        builtin.mode != .small and builtin.cpu.has(.x86, .avx2) and builtin.cpu.has(.x86, .vpclmulqdq);
    const batch = 16 * 16;
    const bytes = lanes * 16;

    fn V(comptime n: usize) type {
        return @Vector(n * 2, u64);
    }

    inline fn clmul(comptime which: enum { low, high, cross }, x: anytype, y: @TypeOf(x)) @TypeOf(x) {
        const op = switch (which) {
            .low => "vpclmulqdq $0x00, %[x], %[y], %[out]",
            .high => "vpclmulqdq $0x11, %[x], %[y], %[out]",
            .cross => "vpclmulqdq $0x10, %[x], %[y], %[out]",
        };
        return asm (op
            : [out] "=x" (-> @TypeOf(x)),
            : [x] "x" (x),
              [y] "x" (y),
        );
    }

    inline fn fold(v: V(lanes)) V(1) {
        const words: @Vector(lanes, u128) = @bitCast(v);
        return @bitCast(@reduce(.Xor, words));
    }

    inline fn swap(a: V(1)) V(1) {
        return @shuffle(u64, a, undefined, @Vector(2, i32){ 1, 0 });
    }

    inline fn reduce(high: V(lanes), low: V(lanes), cross: V(lanes)) V(1) {
        const m = fold(cross);
        const hi = fold(high) ^ @shuffle(u64, m, @as(V(1), @splat(0)), @Vector(2, i32){ 1, -1 });
        const lo = fold(low) ^ @shuffle(u64, m, @as(V(1), @splat(0)), @Vector(2, i32){ -1, 0 });
        const p: V(1) = .{ 0xc200000000000000, 0 };
        const b = swap(lo) ^ clmul(.low, lo, p);
        return hi ^ swap(b) ^ clmul(.low, b, p);
    }

    inline fn load(data: *const [bytes]u8) V(lanes) {
        const mask = comptime blk: {
            var m: [bytes]i32 = undefined;
            for (0..bytes) |i| m[i] = i ^ 15;
            break :blk m;
        };
        return @bitCast(@shuffle(u8, @as(@Vector(bytes, u8), data.*), undefined, @as(@Vector(bytes, i32), mask)));
    }

    fn update(mac: *Ghash, data: []const u8) void {
        std.debug.assert(mac.leftover == 0 and data.len % batch == 0);
        var keys: [batch / bytes]V(lanes) = undefined;
        inline for (0..keys.len) |i| {
            var hx: [lanes]u128 = undefined;
            inline for (0..lanes) |j| hx[j] = mac.hx[15 - i * lanes - j];
            keys[i] = @bitCast(hx);
        }
        var acc: V(1) = @bitCast(mac.acc);
        var offset: usize = 0;
        while (offset < data.len) : (offset += batch) {
            var low: V(lanes) = @splat(0);
            var high: V(lanes) = @splat(0);
            var cross: V(lanes) = @splat(0);
            inline for (keys, 0..) |h, i| {
                var x = load(data[offset + i * bytes ..][0..bytes]);
                if (i == 0) {
                    var prev: V(lanes) = @splat(0);
                    prev[0] = acc[0];
                    prev[1] = acc[1];
                    x ^= prev;
                }
                low ^= clmul(.low, x, h);
                high ^= clmul(.high, x, h);
                cross ^= clmul(.cross, x, h) ^ clmul(.cross, h, x);
            }
            acc = reduce(high, low, cross);
        }
        mac.acc = @bitCast(acc);
    }
};

pub fn Context(comptime Aes: type) type {
    return struct {
        const Self = @This();
        const Cipher = crypto.core.aes.AesEncryptCtx(Aes);
        const key_len = Aes.key_bits / 8;

        aes: Cipher,
        initial: Ghash,

        pub fn init(key: [key_len]u8) Self {
            const aes = Aes.initEnc(key);
            var h: [16]u8 = undefined;
            aes.encrypt(&h, &@splat(0));
            return .{ .aes = aes, .initial = Ghash.init(&h) };
        }

        fn counter(nonce: *const [12]u8, start: u32) [16]u8 {
            var j: [16]u8 = undefined;
            j[0..12].* = nonce.*;
            mem.writeInt(u32, j[12..], start, .big);
            return j;
        }

        fn auth(self: *const Self, ciphertext: []const u8, ad: []const u8, nonce: *const [12]u8) [16]u8 {
            var mask: [16]u8 = undefined;
            self.aes.encrypt(&mask, &counter(nonce, 1));
            var mac = self.initial;
            mac.update(ad);
            mac.pad();
            if (Blocks.enabled and ciphertext.len >= Blocks.batch) {
                const n = ciphertext.len - ciphertext.len % Blocks.batch;
                Blocks.update(&mac, ciphertext[0..n]);
                mac.update(ciphertext[n..]);
            } else mac.update(ciphertext);
            mac.pad();
            var lengths: [16]u8 = undefined;
            mem.writeInt(u64, lengths[0..8], @as(u64, ad.len) * 8, .big);
            mem.writeInt(u64, lengths[8..], @as(u64, ciphertext.len) * 8, .big);
            mac.update(&lengths);
            var tag: [16]u8 = undefined;
            mac.final(&tag);
            for (mask, 0..) |x, i| tag[i] ^= x;
            return tag;
        }

        const vectors = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
            builtin.cpu.has(.x86, .vaes) and builtin.cpu.has(.x86, .avx2) and crypto.core.aes.has_hardware_support;

        // Adapter for std.crypto's CTR mode. Use its counter generation and
        // tail handling, but broadcast each round key across a BlockVec so
        // the standard library can use VAES on multiple lanes at once.
        const Wide = struct {
            const blocks = if (builtin.cpu.has(.x86, .avx512f)) 16 else 8;
            pub const block_length = Cipher.block_length;
            pub const block = struct {
                pub const parallel = struct {
                    pub const optimal_parallel_blocks = blocks;
                };
            };
            const Vec = crypto.core.aes.BlockVec(blocks);
            const bytes = blocks * block_length;
            cipher: *const Cipher,

            inline fn broadcast(rk: crypto.core.aes.Block) Vec {
                const keys: [blocks][16]u8 = @splat(rk.toBytes());
                return Vec.fromBytes(@ptrCast(&keys));
            }

            inline fn batch(self: Wide, counters: *const [bytes]u8) Vec {
                const keys = &self.cipher.key_schedule.round_keys;
                var v = Vec.fromBytes(counters).xorBlocks(broadcast(keys[0]));
                inline for (1..Aes.rounds) |i| v = v.encrypt(broadcast(keys[i]));
                return v.encryptLast(broadcast(keys[Aes.rounds]));
            }

            pub inline fn xorWide(self: Wide, comptime count: usize, dst: *[16 * count]u8, src: *const [16 * count]u8, counters: [16 * count]u8) void {
                dst.* = self.batch(&counters).xorBytes(src);
            }

            pub inline fn encryptWide(self: Wide, comptime count: usize, dst: *[16 * count]u8, counters: *const [16 * count]u8) void {
                dst.* = self.batch(counters).toBytes();
            }
        };

        fn crypt(self: *const Self, data: []u8, src: []const u8, nonce: *const [12]u8) void {
            std.debug.assert(data.len == src.len);
            std.debug.assert(data.len <= 16 * ((1 << 32) - 2));
            if (vectors and data.len >= Wide.bytes) {
                return crypto.core.modes.ctrSlice(Wide, .{ .cipher = &self.aes }, data, src, counter(nonce, 2), .big, 12, 4);
            }
            crypto.core.modes.ctrSlice(Cipher, self.aes, data, src, counter(nonce, 2), .big, 12, 4);
        }

        pub fn seal(self: *const Self, data: []u8, tag: *[16]u8, ad: []const u8, nonce: *const [12]u8) void {
            self.encrypt(data, tag, data, ad, nonce);
        }

        pub fn encrypt(self: *const Self, data: []u8, tag: *[16]u8, src: []const u8, ad: []const u8, nonce: *const [12]u8) void {
            self.crypt(data, src, nonce);
            tag.* = self.auth(data, ad, nonce);
        }

        pub fn open(self: *const Self, data: []u8, tag: *const [16]u8, ad: []const u8, nonce: *const [12]u8) error{AuthenticationFailed}!void {
            return self.decrypt(data, data, tag, ad, nonce);
        }

        pub fn decrypt(self: *const Self, data: []u8, src: []const u8, tag: *const [16]u8, ad: []const u8, nonce: *const [12]u8) error{AuthenticationFailed}!void {
            var computed = self.auth(src, ad, nonce);
            if (!crypto.timing_safe.eql([16]u8, computed, tag.*)) {
                crypto.secureZero(u8, &computed);
                @memset(data, undefined);
                return error.AuthenticationFailed;
            }
            self.crypt(data, src, nonce);
        }
    };
}

test "reusing a packet context matches std.crypto on full and partial blocks" {
    const t = std.testing;
    const aes = crypto.core.aes;
    const gcm = crypto.aead.aes_gcm;
    inline for (.{ aes.Aes128, aes.Aes256 }, .{ gcm.Aes128Gcm, gcm.Aes256Gcm }) |Aes, Ref| {
        const key: [Ref.key_length]u8 = @splat(0xb1);
        const ctx = Context(Aes).init(key);
        var plain: [16384]u8 = undefined;
        for (&plain, 0..) |*byte, i| byte.* = @truncate(i * 7);
        for ([_]usize{ 0, 1, 15, 16, 17, 319, 1024, 1200, 1359, 1420, 1452, 16384 }, 0..) |len, i| {
            var nonce: [12]u8 = @splat(0xa3);
            nonce[11] = @intCast(i);
            const ad = plain[0 .. 3 * i];
            var data: [plain.len]u8 = undefined;
            var expected: [plain.len]u8 = undefined;
            var tag: [16]u8 = undefined;
            var reference: [16]u8 = undefined;
            Ref.encrypt(expected[0..len], &reference, plain[0..len], ad, nonce, key);
            @memcpy(data[0..len], plain[0..len]);
            ctx.seal(data[0..len], &tag, ad, &nonce);
            try t.expectEqualSlices(u8, expected[0..len], data[0..len]);
            try t.expectEqualSlices(u8, &reference, &tag);
            try ctx.open(data[0..len], &reference, ad, &nonce);
            try t.expectEqualSlices(u8, plain[0..len], data[0..len]);
            tag[0] ^= 1;
            try t.expectError(error.AuthenticationFailed, ctx.open(expected[0..len], &tag, ad, &nonce));
        }
    }
}

test "independent record buffers and changing nonces match std.crypto at vector boundaries" {
    const t = std.testing;
    const aes = crypto.core.aes;
    const gcm = crypto.aead.aes_gcm;
    var prng = std.Random.DefaultPrng.init(0xafa521c4);
    const random = prng.random();
    inline for (.{ aes.Aes128, aes.Aes256 }, .{ gcm.Aes128Gcm, gcm.Aes256Gcm }) |Aes, Reference| {
        var source: [16384 + 32]u8 = undefined;
        var output: [source.len]u8 = undefined;
        var plain: [source.len]u8 = undefined;
        var expected: [source.len]u8 = undefined;
        var aad: [269]u8 = undefined;
        random.bytes(&source);
        random.bytes(&aad);
        var key: [Reference.key_length]u8 = undefined;
        random.bytes(&key);
        const context = Context(Aes).init(key);
        for (0..96) |i| {
            const offset = i % 17;
            const size = switch (i / 3) {
                0...30 => (i / 3 + 1) * 128 - 1 + i % 3,
                else => 16383 + i % 3,
            };
            var nonce: [12]u8 = undefined;
            random.bytes(&nonce);
            const ad = aad[0..((13 * i) % (aad.len + 1))];
            const ciphertext = output[offset..][0..size];
            const original = source[offset..][0..size];
            var reference_tag: [16]u8 = undefined;
            var tag: [16]u8 = undefined;
            Reference.encrypt(expected[0..size], &reference_tag, original, ad, nonce, key);
            context.encrypt(ciphertext, &tag, original, ad, &nonce);
            try t.expectEqualSlices(u8, expected[0..size], ciphertext);
            try t.expectEqualSlices(u8, &reference_tag, &tag);
            try context.decrypt(plain[0..size], ciphertext, &tag, ad, &nonce);
            try t.expectEqualSlices(u8, original, plain[0..size]);
            ciphertext[i % size] ^= 1;
            try t.expectError(error.AuthenticationFailed, context.decrypt(plain[0..size], ciphertext, &tag, ad, &nonce));
        }
    }
}
