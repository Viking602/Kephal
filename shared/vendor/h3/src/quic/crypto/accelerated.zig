//! Compiled separately for each ISA. No code in this object is called
//! until the baseline build checks the CPU and OS in dispatch.zig.
const std = @import("std");
const aes = std.crypto.core.aes;
const gcm = @import("CachedGcm.zig");
const api = @import("dispatch.zig");

fn kernel(comptime Aes: type) api.Kernel {
    const Context = gcm.Context(Aes);
    const Cipher = aes.AesEncryptCtx(Aes);
    const key_len = Aes.key_bits / 8;
    if (!aes.has_hardware_support or @alignOf(Context) > 16 or @sizeOf(Context) > @sizeOf(api.Payload) or
        @alignOf(Cipher) > 16 or @sizeOf(Cipher) > @sizeOf(api.Mask))
        @compileError("AES dispatch storage does not match Zig's key schedules");
    const Impl = struct {
        fn init(p: *align(16) api.Payload, k: [*]const u8) callconv(.c) void {
            const context: *Context = @ptrCast(p);
            context.* = .init(k[0..key_len].*);
        }

        fn encrypt(p: *align(16) const api.Payload, out: [*]u8, tag: *[16]u8, src: [*]const u8, n: usize, ad: [*]const u8, ad_len: usize, nonce: *const [12]u8) callconv(.c) void {
            const context: *const Context = @ptrCast(p);
            context.encrypt(out[0..n], tag, src[0..n], ad[0..ad_len], nonce);
        }

        fn decrypt(p: *align(16) const api.Payload, out: [*]u8, src: [*]const u8, n: usize, tag: *const [16]u8, ad: [*]const u8, ad_len: usize, nonce: *const [12]u8) callconv(.c) bool {
            const context: *const Context = @ptrCast(p);
            context.decrypt(out[0..n], src[0..n], tag, ad[0..ad_len], nonce) catch return false;
            return true;
        }

        fn initHeader(p: *align(16) api.Mask, k: [*]const u8) callconv(.c) void {
            const cipher: *Cipher = @ptrCast(p);
            cipher.* = Aes.initEnc(k[0..key_len].*);
        }

        fn block(p: *align(16) const api.Mask, out: *[16]u8, sample: *const [16]u8) callconv(.c) void {
            const cipher: *const Cipher = @ptrCast(p);
            cipher.encrypt(out, sample);
        }
    };
    return .{ .init = Impl.init, .encrypt = Impl.encrypt, .decrypt = Impl.decrypt, .init_header = Impl.initHeader, .block = Impl.block };
}

const table: api.Table = .{ .small = kernel(aes.Aes128), .large = kernel(aes.Aes256) };
comptime {
    @export(&table, .{ .name = @import("build_options").symbol });
}
