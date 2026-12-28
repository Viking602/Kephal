//! The HTTP transports and their wire codecs have no archive dependencies.
pub const HttpClient = @import("http_client.zig");
pub const http2_codec = @import("h2");
pub const quic_codec = @import("h3").quic;
pub const time = @import("time.zig");

test {
    _ = HttpClient;
    _ = time;
}
