//! Focused storage tests without building or launching a daemon.
test {
    _ = @import("agenticfs/mod.zig");
    _ = @import("pty/bindings.zig");
}
