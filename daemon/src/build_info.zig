//! Build-time metadata. `zig build -Dversion=<semver>` sets it; release scripts
//! pass the git tag or KEPHAL_VERSION. This is the only file that reads build_options.
pub const version: []const u8 = @import("build_options").version;
