# HTTP client dependencies

The following Zig packages share the MIT notice below.

- [zoxy-io/h2](https://github.com/zoxy-io/h2/tree/0bf1c5dae993a8cd81770606da72403395526621)
- [zoxy-io/h3](https://github.com/zoxy-io/h3/tree/631ffbd561e115ed332bc2f5ddf03b4ae55e7d24)
- [zoxy-io/hpack](https://github.com/zoxy-io/hpack/tree/2fd3820c199de0399f3b829eecc933f8b818d2dd)

The [vendored h3 source](../../vendor/h3) and its [MIT license](../../vendor/h3/LICENSE)
come from the revision above. The original Zig package hash is
`h3-0.0.0-RBkp8nhBGwCtJV7zP4tlhJ5aC2HKew8GlDssOjCQO3ig`. The local build
files expose the module and unit tests. Local changes are described below.

- [Connection.zig](../../vendor/h3/src/quic/Connection.zig) can pack consecutive
  complete client bidirectional streams in a single datagram. Packet rollback,
  loss and acknowledgement track the whole group. Delivery waits for the FIN
  and all earlier ranges. The send limit follows the path MTU, with separate
  storage for the peer's receive limit. Duplicate cancellation frames emit a
  single event per direction. Locally opened bidirectional streams support
  an initial receive window below the stream buffer size. The application
  can briefly defer its expansion while other streams receive their first
  response headers. Explicit expansions and lost grants remain eligible.
  The connection can cap new grants relative to bytes received on fast
  paths. The largest advertised MAX_DATA remains binding across loss and
  retransmission, including when application reads have freed buffer space.
  A cursor local to a send burst skips exhausted streams and redundant
  control scans. Packet rollback clears it. Each new burst starts fresh.
- [Streams.zig](../../vendor/h3/src/quic/Streams.zig) indexes live IDs, resets
  metadata when opening a stream, copies only occupied ranges during moves, and defers compaction after FIN.
  When a long-lived stream keeps the table from compacting, it can reclaim
  finished local bidirectional and unidirectional streams once all their
  data and FIN have been acknowledged. Separate counters for issued and live
  streams distinguish reclaimed IDs from unopened IDs.
  Late FIN and reset frames preserve terminal receive states. Simultaneous
  resets keep independent error codes for each direction. Connection and
  stream receive credit are tracked separately from the MAX_DATA and
  MAX_STREAM_DATA retransmission state. Receiving or releasing local
  buffers does not authorize the peer to send beyond the advertised limits.
  The send ring releases acknowledged ranges without moving unsent bytes.
  Streams and [Reassembler.zig](../../vendor/h3/src/quic/Reassembler.zig)
  support borrowed larger windows until transport retirement. Moving a
  stream preserves live payloads and any holes between received ranges.
- [Recovery.zig](../../vendor/h3/src/quic/Recovery.zig) retires ordered ACK
  ranges as groups. Acknowledging the oldest packets advances the start
  of the contiguous history. Compaction happens on demand when appending.
  The connection skips history scans for final send buffers that still
  have unacknowledged or unframed tail bytes.
- [protect.zig](../../vendor/h3/src/quic/crypto/protect.zig) reuses the Zig
  AES and empty GHASH contexts for the lifetime of each QUIC key on hardware
  AES targets with the standard backend. It keeps the header protection key
  across [key updates](https://www.rfc-editor.org/rfc/rfc9001#section-6.1).
  Other backends and ChaCha20 use their original entry points.

Run `zig build test-h3` in `shared/` after updating the dependency. It includes
the upstream library tests and local regression tests.

The [TLS client](tls/Client.zig) and [CachedGcm.zig](../../vendor/h3/src/quic/crypto/CachedGcm.zig)
are adapted from the Zig 0.17.1 standard library. The CPU and OS feature
checks in [dispatch.zig](../../vendor/h3/src/quic/crypto/dispatch.zig)
adapt code from `lib/std/zig/system/x86.zig`. [tls/LICENSE](tls/LICENSE)
contains the copyright and permission notice. The packet tests compare
tags and ciphertext against the standard library for both AES key sizes.
On compatible x86-64 LLVM builds the CTR adapter uses Zig's AES BlockVec.
The parallel GHASH loop adapts the 16-block update from Zig's
`lib/std/crypto/ghash_polyval.zig` to VPCLMULQDQ. The standard library
handles precomputation, residual blocks and finalization. Recheck those
assumptions with the differential tests on any compiler upgrade.

On portable x86-64 builds for Windows, Linux and macOS, the h3 build
compiles [accelerated.zig](../../vendor/h3/src/quic/crypto/accelerated.zig)
for three instruction sets. The TLS and QUIC implementations share the
same selection and standard-library fallback. Each context retains the
chosen operations alongside its aligned storage. Test both the portable
and native targets when changing CPU detection or the feature sets.

TLS application records use separate reusable read and write contexts.
The TLS client clears them on a key change and on connection teardown.
Additional tests exercise TLS 1.2 certificate selection and TLS 1.3 key updates.

```
MIT License

Copyright (c) 2026 Vsevolod Strukchinsky

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
