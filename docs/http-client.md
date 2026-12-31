# 共享 HTTP 客户端

`shared.HttpClient` 是守护进程和 GUI 共用的 Zig 客户端。它管理连接、握手合并、多路复用、时间限制和流量控制。应用内发送请求无需 WinHTTP、libcurl 或 curl 子进程。TCP、UDP、DNS、随机源和证书库仍使用系统设施。TLS 客户端基于 Zig 0.17.1，HTTP/2、HTTP/3 和 QUIC 使用固定版本的纯 Zig 协议库，详见[依赖和许可](../shared/src/http/THIRD_PARTY.md)。

## 选择协议

| 用法 | 连接和限制 |
|---|---|
| `.auto`（默认） | HTTPS 通过 ALPN 协商 h2 或 HTTP/1.1。明文 HTTP 使用 HTTP/1.1。 |
| `.http1` | 强制 HTTP/1.1。支持持续连接、分块上传和拉取式下载。 |
| `.http2` | HTTPS 要求协商 h2，明文使用 h2c prior knowledge。支持并发流、HPACK、流量控制、RST_STREAM 和 GOAWAY。 |
| `.http3` | 通过 UDP 直连 HTTPS，使用 QUIC v1、TLS 1.3 和 QPACK 静态表。需显式选择，失败时返回错误。没有 Alt-Svc 自动发现、0-RTT 或代理隧道。 |
| `quic` | 直连 QUIC v1，自定义 ALPN，支持客户端与服务端发起的双向流和单向流。 |
| `webSocket` | ws/wss 默认使用 HTTP/1.1 Upgrade，也可使用 HTTP/2 或 HTTP/3 的扩展 CONNECT。支持子协议、文本、二进制、分片、Ping/Pong 和 Close。 |

显式协议不会静默改用其他版本。HTTP/1.1、HTTP/2 和 HTTP/3 都支持分段上传和流式响应。多路协议允许同时收发正文。当前只接受 identity 编码的响应正文。WebSocket 与普通请求共享拨号、认证和代理逻辑。暂不支持 WebTransport 和 permessage-deflate。

## 生命周期和异步请求

```zig
const std = @import("std");
const HttpClient = @import("shared").HttpClient;

fn getSize(client: *HttpClient, a: std.mem.Allocator, url: []const u8) !usize {
    var future = try client.start(a, .{
        .url = url,
        .timeout_ms = 5_000,
        .max_body_bytes = 512 * 1024,
    });
    // 可在等待前提交其他请求。
    const response = try future.await(client.io);
    defer response.deinit(a);
    if (response.status != 200) return error.UnexpectedStatus;
    return response.body.len;
}
```

用 `var client = HttpClient.init(allocator, io, .{})` 为每个信任域创建长期实例。首次使用后保持地址稳定。所有请求、下载和 WebSocket 都结束后再调用 `client.deinit()`。跨任务共享的分配器必须支持并发访问，单个请求可用独占 arena。

- `start` 提交后返回 Future。由一个调用方通过 `await` 或 `cancel` 收尾，结果只释放一次。URL、请求头、请求体、取消标志和回调上下文须保持有效。取消与完成竞争时仍可能得到成功响应。
- `fetch` 同步等待。GUI 绘制线程和守护进程主循环应避免阻塞。已有多路连接的缓冲异步请求共享读写任务。新建连接、HTTP/1.1 和可能阻塞的回调仍可占用单独的 `Io.Threaded` 工作线程。`start` 默认保留最多 8 个休眠任务供后续请求复用，取消的任务直接退出。共享的 `Io` 并发配额较小时，可将 `max_idle_workers` 设为 0。
- `fetchBatch` 和 `startBatch` 将结果按输入顺序返回。两个切片必须等长。成功后逐个调用 `deinit`，失败时由客户端清理。满足条件的同源组可以一次写入，多源请求、独立截止时间或流式回调使用普通异步路径。
- 默认最多 32 个在途请求、16 条空闲连接和 8 MiB 响应体。超过并发上限返回 `error.ClientBusy`，空闲超过 30 秒的连接在取用时淘汰。`stats()` 返回在途、空闲、新建和复用计数，还会记录 HTTP/1.1 对端关闭、响应边界、空闲回收和重试原因。只在复用的 GET 或 HEAD 写入失败、无响应即断开或 TCP 重置时重连一次。收到部分响应头或临时响应后不重发。同一 HTTP/3 连接最多复用 32 个在途流。早期请求或隧道长时间未结束时，客户端可先回收后面已经完成接收且发送已获确认的流。回收保留已用编号的记录，迟到的数据不会再次开流。超出并发限制时可按需开新连接。
- `timeout_ms` 是总时限，默认 null。`idle_timeout_ms` 向传输层写入请求体分段、收到最终响应头或响应正文后重置，默认 0 表示关闭。等待外部 `cancel` 标志时每次最多等待 50 ms。回调内的阻塞操作也要能响应取消。
- 传入独占的 `response_buffer` 可避免响应体分配。长度上限取该缓冲区与 `max_body_bytes` 的较小值。缓冲区应保持有效直到用完 `Response.body`，仍需调用 `Response.deinit` 释放可能捕获的响应头。每个并发请求使用独立缓冲区。
- `capture_headers` 保留响应头。`headers_at` 可记录最终响应头的单调时钟时间戳。HTTP/2 和 HTTP/3 的头部回调使用标准化的 HTTP/1 格式视图，实际协议读 `Response.protocol`。
- `burst_wait_us` 默认 120 微秒，是每次主动等待的上限。设为 0 可关闭主动等待，降低 CPU 占用。空闲连接不轮询。Linux HTTP/2 和使用大缓冲的 HTTP/1.1 单次最多等 40 微秒。异步工作线程在完成后可短暂等待下一项任务，Linux 最多 20 微秒，Windows 最多 12 微秒。
- Linux 的 HTTP/3 在已建立连接上可以短暂合并独立的异步请求。默认 `coalesce_us = 12`，用一次性 `timerfd` 唤醒写任务。等待结果的调用方可以提前发送，带取消标志或空闲时限的请求不主动延后。设为 0 或系统不支持定时器时，直接通知写任务。短路径上的一组无正文请求超过 16 条时，客户端可以先发出前 16 条。
- Linux HTTP/3 首次等待时休眠。最近 750 微秒收到过数据且仍在等响应头时，可以短暂轮询。并发请求体不超过 8 KiB 且上次缓冲响应小于 16 KiB 时不轮询。单路无正文请求合计最多等 120 微秒。上次缓冲响应达到 16 KiB 时降至 8 微秒。收到最终响应头后，缓冲正文的前 16 KiB 可继续使用剩余额度，每次最多 64 微秒。其余请求每次最多 16 微秒，上传超过 64 KiB 时不轮询。通常每批最多尝试 5 次，合计不超过单次额度。共享初始窗口时最多尝试 32 次，合计不超过两次额度。独立 QUIC 在 Linux 和 Windows 上也使用最近 750 微秒内的接收记录，Windows 单次上限 55 微秒。
- Linux 的 HTTP/2 和 HTTP/3 始终只允许一个任务读取同一连接。等待缓冲响应的线程可以接手最多 2 毫秒，处理所有流收到的数据。`fetchBatch` 可直接等整组完成。到期、取消或仍有其他流时，后台任务继续处理。写任务被唤醒后如果发现调用方已发送队列中的请求，可以直接休眠。带取消标志或空闲时限的请求仍由后台监控。
- Windows 已建立的 TCP 连接为收发分别复用完成事件，QUIC 连接复用套接字的可读事件。二者都先请求一次不超过 1 毫秒的内核等待，较长的等待通过 [Windows 线程池等待](https://learn.microsoft.com/en-us/windows/win32/api/threadpoolapiset/nf-threadpoolapiset-setthreadpoolwait) 唤醒可取消的 Zig 任务。取消时只停止本次操作，等待系统归还缓冲区。空闲时没有周期性唤醒。
- HTTP/2 接收帧上限初始为 64 KiB。Windows 上同一连接达到 16 条并发流或遇到超过 256 KiB 的上传时，客户端通知对端将上限降至 40 KiB，缩短响应头和流控帧等待前一个帧传完的时间。收到 [SETTINGS 确认](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.5.3) 后才应用新限制。发送方向遵守对端的设置。Windows 的 HTTP/2 连接还会尝试把套接字接收窗口设为 2 MiB，首次遇到至少 64 KiB 的上传时再把发送窗口设为 2 MiB。连接级协议窗口保持 16 MiB，累计消耗至少 32 KiB 后用 [WINDOW_UPDATE](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9) 归还额度，避免双向传输长时间没有反馈。各个流单独处理背压。等待大上传的响应头期间，客户端可根据对端补充的发送额度，分批扩大本流的接收窗口。每次至少增加 128 KiB，每条流最多增加 1 MiB。仅对缓冲响应启用，流式正文和扩展 CONNECT 不增加额度。
- Linux 的 HTTP/2 后台写任务在同一连接上有 16 个正在等待缓冲响应的上传时，允许读任务先处理早到的回包。新提交的请求、先前上传的完成或最长 480 微秒的等待都会触发后续发送。即使对端等全部上传到齐才回复，也可以继续提交。Windows 和 Linux 的多路写缓冲区可容纳 2 条 TLS 记录。
- Linux HTTP/3 为本地发起的双向流提供 8,704 字节的初始接收额度。单路、较长往返时延、流式回调和扩展 CONNECT 在发出请求时就授予常规窗口。短路径上的并发小响应可以先用初始额度，收到一半后即可扩窗。
- 当平滑往返时延不超过 2 毫秒且同一连接超过 12 条流时，为了让更多响应头先到达，客户端可在收到第一个响应头后短暂推迟扩窗。收到 12 个响应头、剩余流数降到 12 或经过 160 微秒后解除等待，通过 [MAX_STREAM_DATA](https://www.rfc-editor.org/rfc/rfc9000.html#section-19.10) 扩至 80 KiB。大正文可能多等一次往返。启用 Linux UDP GRO 时，同一批接收的数据报共用时间戳。仅需完整正文的 HTTP/3 响应可以按 16 KiB 合并处理，响应头、流式回调、WebSocket 和结束标记仍即时交付。

### 持续并发

多个异步请求的耗时差异较大时，用 `client.completions()` 取得先完成的结果，在空出的名额里立刻提交下一条。以下代码保持最多 8 条在途请求。调用方用 `tag` 对应输入，按完成顺序释放正文。

```zig
fn getAll(client: *HttpClient, a: std.mem.Allocator, urls: []const []const u8, sizes: []usize) !void {
    if (urls.len != sizes.len) return error.InvalidBatchSize;
    var q = client.completions();
    defer q.deinit();
    const width = @min(8, client.options.max_in_flight);
    if (width == 0) return error.ClientBusy;
    var submitted: usize = 0;
    while (submitted < urls.len or q.count != 0) {
        while (submitted < urls.len and q.count < width) : (submitted += 1) {
            try q.submit(a, .{ .url = urls[submitted], .timeout_ms = 5000 }, submitted);
        }
        const item = (try q.next()).?;
        const reply = try item.response;
        defer reply.deinit(a);
        if (reply.status != 200) return error.UnexpectedStatus;
        sizes[item.tag] = reply.body.len;
    }
}
```

队列由单个调用方管理，首次提交后保持地址稳定。`q.count` 包含已完成但还未领取的结果。每个队列最多持有 `max_in_flight` 条，客户端的总在途限制依然有效。用不同的标记提交请求，`q.cancel(tag)` 会取消第一条仍在执行的匹配请求。取消后的结果也要通过 `next` 领取。队列为空时 `next` 返回 null。取消正在等待的 `next` 保留其余请求。`deinit` 取消并等待剩余请求，释放未领取的成功响应。已领取的响应由调用方释放。

在 Linux 上，等待结果的调用方可以短暂接手 HTTP/3 收包。此时该连接的所有请求都属于这一个队列，请求没有正文、回调、外部取消标志或空闲时限。每次接手最多 2 毫秒。拿到结果后，即使调用方暂停领取，后台任务也会恢复读取。其他连接的进度独立。

### 大请求的内存和流量控制

- 在 Linux 上，单路请求设置总时限且当前调用方接手读取时，HTTP/2 可以直接尝试发送不超过 256 KiB 的请求体，HTTP/3 为 64 KiB。超过 256 KiB 的单路 HTTP/2 上传会分批加密，避免长时间占用连接锁。
- HTTP/2 上传遇到写阻塞时，连接可以把待写入的数据交给一个独立的写任务。写任务只持有连接自己的缓冲区，在锁外等待套接字。调用者等待超时或取消完成后可以释放请求体。排队的数据仍可能发到对端，取消操作不能撤回已经提交的请求。
- Linux 直连和非嵌套 TLS 的 HTTP/2 连接优先尝试非阻塞发送。套接字可写时不必复制到队列。上传达到 64 KiB 时，Linux 可按需扩大非嵌套 HTTP/2 的 TLS 发送缓冲区，一次最多容纳 8 条 TLS 记录。遇到背压或连续发送量达到阈值时才分配两块发送队列缓冲区，每批以 128 KiB 为目标。每块预留另外 128 KiB 处理剩余帧和控制帧，Linux 再预留 8 条 TLS 记录。嵌套 TLS 和其他系统按帧排队。客户端也会限制单次持锁处理的大块请求量，让取消和其他流可以继续推进。
- HTTP/1.1 的 TLS 连接遇到超过 64 KiB 的请求体时才扩展读写缓冲。Windows 的接收和发送窗口各请求 1 MiB。读缓冲可容纳 8 条 TLS 记录，写缓冲通常为 8 条，请求体达到 512 KiB 时扩至 32 条。其他平台各为 4 条。复用连接时保留已分配的内存，按本次上传大小选择写缓冲的有效长度。
- HTTP/2 和 HTTP/3 收到带有 Content-Length 的响应时，最多按声明的长度预留 64 KiB。实际接收超过 64 KiB 后，缓冲模式最多按长度预留 1 MiB。正文总上限仍由请求设置决定。
- Linux HTTP/3 在往返时延不超过 2 毫秒、未确认的数据达到 208 KiB 时，可在批量发送之间先处理回包。下一个数据包到达即可恢复，定时器提供 1 毫秒的兜底唤醒。握手、超时探测和独立 QUIC 的显式发送不经过这项调度。参见 [RFC 9002 第 7.7 节](https://www.rfc-editor.org/rfc/rfc9002.html#section-7.7)。
- Linux HTTP/3 在上述低时延、高并发条件下尝试参考 [SO_RCVBUF](https://man7.org/linux/man-pages/man7/socket.7.html) 的实际值控制新增连接额度。例如，内核返回 416 KiB 时，目标是将尚未收到的新增额度控制在 384 KiB。初始连接窗口仍为 8 MiB，只有初始额度逐渐耗尽后才会体现限制。按 [QUIC 流量控制规则](https://www.rfc-editor.org/rfc/rfc9000.html#section-4.2)，已给出的额度不会缩回，重发不会多算数据。未启用 GRO、读取缓冲区大小失败或使用独立 QUIC 时，沿用常规窗口。
- QUIC 按区间处理确认。连续确认最早一批数据包时只前移记录起点，追加新记录时才按需整理。后续数据包先得到确认时，保留仍需重传的内容。
- QUIC 发送端使用环形缓冲区，确认后前移起点，重传仍按原始字节偏移取数。每条 HTTP/3 连接可额外借出一个 512 KiB 发送窗口和一个 512 KiB 接收窗口。只有长传输才会触发分配，分配失败时沿用常规容量。缓冲区保留到传输层回收对应流后才可重新借出。
- 完整缓冲的 HTTP/3 请求在上传超过 64 KiB 且允许大响应时，可以提前扩大接收窗口。也可依据响应头的长度或实际收到的数据量扩窗。流式回调与扩展 CONNECT 保留原来的背压边界。

## 流式传输

- `receiver.on_head` 选择缓冲、流式或跳过，不能同时使用 `response_buffer`。回调中的字节仅在本次回调内有效。流式回调在会话锁外执行。消费者暂停时停止扩展该流的接收窗口，其他流可继续收发。`error.PrefixComplete` 可提前结束前缀读取。未读完的 HTTP/1.1 连接会关闭，多路连接只取消对应流。
- 仅当回调只做本地工作时设置 `receiver.nonblocking = true`。这允许复用连接上的带时限请求直接在调用方执行回调。
- `.upload` 支持所有 HTTP 模式。HTTP/1.1 使用分块传输，HTTP/2 和 HTTP/3 使用 DATA 帧，不预先声明总长度。提供 `next(ctx, io)` 返回借用的块，下一次调用前保持有效，null 表示结束。不可与 `.body` 混用，不能自动重放。空块跳过。流控暂停时不会继续读取数据源。
- 多路连接使用单独的上传任务，收到完整的提前响应、超时或取消后会停止并等待该任务退出。等待输入时要用传入的可取消 `Io`，否则中断后仍需等回调自行返回。上传源和响应回调可能并行执行，共享可变状态需要同步。中继上传同样支持 HTTPS 的 h2 协商，禁用自动重定向。
- `openDownload` 返回独占的 GET 下载，先用完头部，再调用 `bodyReader`，最后 `deinit`。调用方管理下载的取消和截止时间。

## WebSocket

```zig
const ws = try client.webSocket(.{
    .url = "wss://example.org/echo",
    .protocol = .http2,
});
defer ws.destroy();
try ws.sendText("hello");
const message = try ws.recvAlloc(allocator, 1 << 20);
defer message.deinit(allocator);
```

- 用 `client.webSocket(options)` 或 `HttpClient.WebSocket.connectAsync(client, options)` 建立连接。支持多个发送者和一个接收者。`sendBatch` 仍为每条消息写入独立帧。Windows 独占连接单次发送或一批累计达到 128 KiB 时才调整套接字窗口，直接 TLS 连接额外保留两条记录的发送缓冲区。`sendAsync` 的输入须保持有效直到任务结束。`recvInto` 借用调用方缓冲区，`recvAlloc` 和 `recvAsync` 返回的消息需要释放。`recvTimeout` 超时后保留未读完的帧。结束时先停止读写并等待异步操作，最后调用 `destroy`。
- `.http1` 独占升级后的 TCP 连接。`.http2` 用 [RFC 8441 扩展 CONNECT](https://www.rfc-editor.org/rfc/rfc8441.html#section-5)，`.http3` 用 [RFC 9220 扩展 CONNECT](https://www.rfc-editor.org/rfc/rfc9220.html#section-3)，后者要求 wss。两者都可以在同一连接上并发普通 HTTP 请求和多条独立的 WebSocket。服务器须声明 `SETTINGS_ENABLE_CONNECT_PROTOCOL`，否则显式请求返回 `error.ExtendedConnectUnsupported`。
- `.auto` 允许 wss 协商 h2。当对端未启用扩展 CONNECT 时，客户端会在发送 CONNECT 前改用 HTTP/1.1。收到拒绝响应后不会自动重发握手。`ws.httpVersion()` 返回实际传输版本，`ws.protocol` 表示双方选定的 WebSocket 子协议。`signalClose` 可唤醒被流量控制阻塞的读写，多路连接只中止对应流。

## 直接使用 QUIC 流

通信双方约定应用协议名后，可通过 `client.quic(.{ .host = host, .port = port, .alpn = "echo-test" })` 或 `HttpClient.Quic.connectAsync` 建立独立的 QUIC v1 连接。服务端必须选中指定 ALPN 并通过证书校验。可用 `address` 固定目标 IP，端口须一致。默认握手时限为 15 秒，从创建套接字开始计算。域名解析和加载信任库在此之前。请求 HTTP/3 资源直接用 `protocol = .http3`，无需手动管理流。

- UDP 数据报的大小取决于路径和对端的上限。Windows 和 Linux 会查询已连接套接字的路径 MTU，预留 IP 和 UDP 头部后将 UDP 负载上限设为 1420 字节以内。缺少可靠信息时从 1200 字节开始，遇到超长报文错误或连续探测超时会回到 1200 字节。参见 [RFC 9000 §14](https://www.rfc-editor.org/rfc/rfc9000.html#section-14)。
- 连接由单一调用方驱动。用 `openStream(.bidirectional)` 或 `openStream(.unidirectional)` 开流。也能收取对端主动开启的流。物理存储为本端保留 35 个流槽位，对端最多各开 8 条双向和单向流。实际可用数还受对端额度和未回收的流约束。表满时可先回收已完成的双向流和单向流，较早打开的流无需先结束。发送 FIN 得到确认后仍要等待所有数据确认。
- `write(id, data, fin)` 返回已接收的字节数。只有全部数据都能写入时才排入 FIN。可先向多条流写入，再用 `flush()` 提交。遇到部分写入时保存剩余切片，继续处理接收和流控事件后再写。
- `step(timeout_ms)` 发送待发数据并处理入站报文及重传计时器。零超时只处理已就绪的工作。返回 false 表示调用方的等待时间已到。异步使用 `stepAsync` 时，先等待或取消该任务再操作同一连接。没有常驻收发线程，使用期间应持续调用 `step`。
- 每步用 `poll()` 取完事件。收到 `stream_readable` 后调用 `read(id, buf)`，读到 `fin` 或长度为零为止，空 FIN 也会单独通知。处理 `stream_reset`、`stream_stopped`、`closed` 和 `overflowed`。可用 `reset` 和 `stopSending` 分别停止发送或接收。结束时调用 `destroy(应用错误码)`。完整的多流例子见 [rawQuic](../scripts/http-test.zig)。

## 跨平台构建

TLS 和 QUIC 共用 AES-GCM 实现。通用 x86-64 构建将加速代码放在独立目标文件中，运行时检查 CPU 指令集和操作系统的向量寄存器支持。原生目标可以直接使用编译期选定的路径。缺少相应能力时使用 Zig 标准库的通用实现。证书、主机名和记录认证检查在所有路径都启用。

在 `shared/` 目录执行 `zig build test test-h3`。在 Windows x64 上增加 `-Dtarget=x86_64-windows-gnu`，在 Linux x64 上增加 `-Dtarget=x86_64-linux-gnu`，可复测通用构建。测试与 Zig 标准库逐字节对照，并检查错误认证标签、密钥更新和当前机器支持的每组加速指令。

## 应用接入

- 守护进程的 [net/http.zig](../daemon/src/net/http.zig) 使用进程级客户端，最多允许 128 个在途请求。封装层负责应用和环境代理、重定向、响应前缀及状态回调。最多跟随 10 次跳转，跨源移除敏感头，禁止 HTTPS 降级。一次性上传不允许自动重定向。
- 守护进程与 Bot 按目标主机选择代理，只保留本次用到的代理地址。设置更新仅影响后续选择，已经发出的请求继续使用原地址。
- Bot 的 OAuth 刷新通过 `ClientLease` 使用同一进程级连接池。JSON、SSE 传输保留独立的代理、错误体和禁止重定向等业务约束。OpenCode 使用同一接口请求模型、提交提示并先建立事件订阅。Relay 复用响应头、流式下载和分块上传。GUI 的下载适配层复用同一连接管理和前缀读取逻辑。
- `proxy_url` 可指定 HTTP、HTTPS、SOCKS5 或 SOCKS5h。留空直连。SOCKS5 在本地解析，SOCKS5h 由代理解析。TLS 的证书和主机名仍按 URL 校验。需绑定已检查的目标 IP 时传入 `address`，不能与代理并用。调用方应校验每次重定向的目的地址。
- CEF、外部运行时和桌面驱动的外部安装命令不经过应用内连接池。WinHTTP、libcurl 和 OpenSSL 仅用于对照测试。

## 回归和复测

使用[仓库锁定的 Zig 版本](../.zigversion)。先在 `shared` 目录运行 `zig build test` 拉取锁定的依赖。以下命令从仓库根目录运行。互通与加密基准用独立的 Python 环境，本次使用 Python 3.14、aioquic 1.10.0、h2 4.4.1、websockets 17.4、cryptography 51.0.1。脚本生成临时 CA 和证书，只监听回环地址，不写入系统信任库。

```sh
python -m pip install aioquic==1.10.0 h2==4.4.1 websockets==17.4 cryptography==51.0.1
python scripts/http-test.py
python scripts/bench-http.py --check --csv original.csv
python scripts/bench-http.py --https --check --csv provider-tls.csv
```

互通覆盖 h2c、h2、HTTP/3、QUIC 丢包、乱序、10 毫秒延迟下的扩窗与 MTU 回退、HTTPS/1.1、TLS 1.2 证书类型、ws、wss、扩展 CONNECT、HTTP CONNECT、HTTPS 代理、SOCKS5、SOCKS5h 和 WSS 代理。断言包括逆序完成、两个调用者并发等待拆分的响应、流量控制、慢回调、独立取消、套接字写阻塞时的上传超时与取消、分离的 FIN、证书拒绝、WebSocket 分片和控制帧、扩展 CONNECT 回退、同连接多路回显和受阻发送取消。丢包测试还覆盖服务端提前回复且调用方立刻覆盖上传缓冲区的情况。第二条流从服务端取回经过重传的正文，逐字节验证。可以用 `python scripts/http-test.py http3 loss mtu delayed ws-h2c ws-h2 ws-h3 ws-fallback` 单跑其中一部分。

`bench-http.py` 需要 Git 历史。它从 `ec1090c` 提取 Bot 和 OpenCode 的旧逻辑，在临时目录用 [补丁](../scripts/bench-http-pooled.patch) 还原之前已有池化的 WinHTTP/libcurl 适配层。异步基线通过 `io.concurrent` 调用同步接口，新实现调用 `start`。普通 HTTP 由 Zig 回环服务校验，HTTPS 用 Python TLS 服务逐条检查 POST 路径和请求体。HTTPS 的 system 组包含原来的根证书扫描，fixture 组只用相同的临时根证书。两种实现每轮都从冷连接开始。

### 与项目旧版本比较

每个系统包含 10 组 HTTP、4 组 HTTPS。HTTP 每轮 256 次，HTTPS 每轮 128 次，均使用单并发与 8 并发。从预热后的 7 轮分别取中位数。下表的倍数是 14 组等权几何平均，耗时用旧版除以新版。

| 平台及逐轮数据 | 吞吐 | P50 | P95 | 吞吐与 P50/P95 同时通过 |
| --- | ---: | ---: | ---: | ---: |
| Windows [HTTP](http-client-windows-x64.csv) · [HTTPS](http-provider-https-windows-x64.csv) | 8.65× | 14.17× | 5.51× | 14/14 |
| Linux [HTTP](http-client-linux-x64.csv) · [HTTPS](http-provider-https-linux-x64.csv) | 5.12× | 6.24× | 3.86× | 14/14 |

单并发 HTTPS 使用系统证书时，Windows 从 369 提升到 11,031 请求/秒，P50 从 2,661 降至 46 微秒。Linux 从 488 提升到 9,435 请求/秒，P50 从 2,005 降至 86 微秒。这两组每轮的 TCP 建连数从 128 降到 1。以原先已复用连接的单并发 POST 为基线，吞吐提升分别为 3.98× 和 2.18×。连接复用和证书加载策略对结果影响很大。

### 与原生库比较

比较端使用 Caddy 2.11.9 和 websockets 17.4。需要启用 HTTP/2、HTTP/3、ws、wss 的 libcurl。Windows 使用同一份发行包中的导入库和 DLL，`curl.exe -V` 可以确认协议。以解压至当前目录的 curl 8.24.0_2 为例，在 PowerShell 中运行以下命令。

```powershell
$curlDir = (Resolve-Path ./curl-8.24.0_2-win64-mingw).Path
$common = @("--caddy", "./caddy.exe", "--curl-lib", "$curlDir/lib/libcurl.dll.a", "--curl-bin", "$curlDir/bin", "--rounds", "7")
python scripts/bench-protocols.py @common --samples 3072 --csv protocols.csv --check
python scripts/bench-protocols.py @common --dispatch window --protocols http2 --width 8 32 --payload small 4k 64k --timeout-ms 5000 --samples 4096 --csv window.csv --check
python scripts/bench-protocols.py @common --samples 1536 --payload 64k --csv bulk.csv --check
python scripts/bench-protocols.py @common --protocols http2 http3 --timeout-ms 5000 --samples 3072 --payload small 4k 64k --csv deadlines.csv --check
python scripts/bench-protocols.py @common --protocols http1 http2 http3 --dispatch post --timeout-ms 5000 --samples 1536 --payload small 4k 64k --csv post.csv --check
python scripts/bench-protocols.py @common --protocols http1 http2 http3 --dispatch post --timeout-ms 10000 --samples 320 --width 1 8 --payload 256k 1m --csv uploads.csv --check
python scripts/bench-protocols.py @common --protocols quic --openssl-dir "C:\Program Files\Git\mingw64\bin" --samples 1792 --payload small 4k 64k --csv quic.csv --check
```

Linux 配置好原生 libcurl 开发库，将 Caddy 放在 PATH 中，然后运行以下命令。

```sh
python scripts/bench-protocols.py --samples 3072 --rounds 7 --csv protocols.csv --check
python scripts/bench-protocols.py --dispatch window --protocols http2 http3 --width 8 32 --payload small 4k 64k --timeout-ms 5000 --samples 4096 --rounds 7 --csv window.csv --check
python scripts/bench-protocols.py --samples 4096 --rounds 7 --payload 64k --csv bulk.csv --check
python scripts/bench-protocols.py --protocols http2 http3 --timeout-ms 5000 --samples 3072 --rounds 7 --payload small 4k 64k --csv deadlines.csv --check
python scripts/bench-protocols.py --protocols http1 http2 http3 --dispatch post --timeout-ms 5000 --samples 2048 --rounds 7 --payload small 4k 64k --csv post.csv --check
python scripts/bench-protocols.py --protocols http1 http2 http3 --dispatch post --timeout-ms 10000 --samples 320 --rounds 7 --width 1 8 --payload 256k 1m --csv uploads.csv --check
python scripts/bench-protocols.py --protocols quic --samples 1792 --rounds 7 --payload small 4k 64k --csv quic.csv --check
```

- 使用 ReleaseFast。双方均校验证书、主机名、实际协议、状态、响应长度及正文内容。HTTP 只用一条已预热的 TLS 或 QUIC 连接，固定目标 IP。GET 两端都按请求复用独立的响应缓冲区。Caddy 在内存中提供 2 字节、4 KiB、64 KiB 正文。
- 另测 21 组 POST，时限为 5 秒。大包 POST 增加 10 组，时限为 10 秒，覆盖 256 KiB 和 1 MiB。HTTP/1.1 为单并发，HTTP/2 和 HTTP/3 各测 1 和 8 并发。两端都直接引用完整的请求体，对端用 Caddy 的 `{http.request.body}` 回显收到的数据。libcurl 用 [CURLOPT_POSTFIELDS](https://curl.se/libcurl/c/CURLOPT_POSTFIELDS.html) 发送，继续复用预分配接收区。共享客户端走与 daemon 一致的本地响应头回调，检查状态后分配并返回正文。计时包含分配、校验和释放。POST 使用固定种子的伪随机可打印字节，双方都逐字节比较完整回包。请求体大小是单向字节数，MiB/s 按单向有效载荷计算。
- 原生端复用 libcurl multi 和 easy handles。共享客户端单路用 `fetch`，并发组用独立 `start` 和 `await`，每批全部收完再发送下一批。另可用 `--dispatch batch` 测 `fetchBatch`。用 `--protocols http2 http3 --timeout-ms 5000` 同时启用两端的请求超时。
- 加上 `--dispatch window` 可测持续并发。双方先提交同样数量的请求，每完成并校验一条就补发一条。共享客户端使用完成队列，libcurl 用 multi 的完成消息。响应头与完整请求耗时从每条请求提交前分别计时。此模式的 CSV 沿用 `batch_*` 列记录每条完整请求的耗时。
- WS 和 WSS 在已升级的单条连接上双向回显。每批先发 1、8 或 32 个独立二进制帧，再接收全部响应。libcurl 逐帧调用 `curl_ws_send`，共享客户端同批的帧可合并写入。双方都关闭压缩。
- 独立 QUIC 流在一条已验证证书的 QUIC v1 连接上，以 OpenSSL 3.5+ 的原生多流 API 为基线。双方使用相同的 ALPN 和回显服务。每条请求新开一条双向流，上传全部数据并发送 FIN，读回应答直到 FIN 并逐字节检查。默认回显进程用 [SSL_poll](https://docs.openssl.org/3.5/man3/SSL_poll/) 主动检查就绪流，测试期间会占用单独的 CPU 核。可用 `--quic-peer aioquic` 换成第二种实现。Windows 需将 `--openssl-dir` 指向一对同版本的 x64 libssl 和 libcrypto 动态库。
- 第 0 轮预热，后续 7 轮交替先后顺序，报告各指标的轮次中位数。吞吐以请求或消息数计。整批延迟从开始提交到这一批全部接收并验证，响应头延迟从同一起点到每个请求获得最终响应头。WebSocket 用同一起点算到逐条收完并校验回显帧，独立 QUIC 算到逐流收完回显并读到 FIN。CSV 分别使用 `headers_*` 与 `echo_*` 列，不适用的列填 0。批量发送时，这些时间包括同批前序请求的排队时间。
- `--check` 对每个场景检查吞吐、整批 P50/P95 和逐条响应头或回显 P50/P95。任一项回退会在写入 CSV 后返回非零。加上 `--strict` 会同时检查吞吐、整批和逐条 P50/P95/P99、每操作 CPU 开销。历史 HTTP 对照只有吞吐和 P50/P95，使用 `--check`。Windows 的 CPU 计时分辨率有限，短轮次可能读到 0。另记录 [QueryProcessCycleTime](https://learn.microsoft.com/en-us/windows/win32/api/realtimeapiset/nf-realtimeapiset-queryprocesscycletime) 读取的每操作进程周期，不用频率推算时间。CPU 计数只覆盖客户端进程。

### 原生库对照结果

Windows 与 Linux 各 97 组，含 48 组 GET 与回显、21 组 POST、10 组大包 POST 和 18 组限时 GET。两平台各组的吞吐中位数均高于原生库。等权几何平均下来，Windows 吞吐提高约 67%，整批 P95 降低约 49%。Linux 吞吐提高约 78%，整批 P95 降低约 40%。性能增益因协议和负载而异。

下表列出各测试集，再单列 GET 与回显的协议分项。通过数按每组同时满足的指标统计。逐条延迟衡量收到 HTTP 响应头或完整回显的时间。CPU 按 Windows 进程周期或 Linux 进程 CPU 时间计算。所有倍数大于 1 均表示改善。

| 平台与场景 | 常规通过 | 严格通过 | 吞吐 | 整批 P50 | 整批 P95 | 整批 P99 | 逐条 P50 | 逐条 P95 | 逐条 P99 | CPU |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Windows 全部 | 97/97 | 95/97 | 1.669 | 1.413 | 1.963 | 2.045 | 1.499 | 1.478 | 1.687 | 2.035 |
| Windows GET 与回显 | 48/48 | 47/48 | 1.539 | 1.337 | 1.829 | 1.980 | 1.416 | 1.511 | 1.741 | 2.073 |
| Windows POST | 21/21 | 21/21 | 1.711 | 1.499 | 1.741 | 1.731 | 1.563 | 1.440 | 1.503 | 2.086 |
| Windows 大包 POST | 10/10 | 10/10 | 2.520 | 1.702 | 3.673 | 3.417 | 1.972 | 1.669 | 2.808 | 1.837 |
| Windows 限时 GET | 18/18 | 17/18 | 1.604 | 1.379 | 1.923 | 2.034 | 1.424 | 1.341 | 1.336 | 1.992 |
| Linux 全部 | 95/97 | 85/97 | 1.775 | 1.832 | 1.653 | 1.494 | 1.794 | 1.634 | 1.477 | 1.572 |
| Linux GET 与回显 | 47/48 | 45/48 | 2.410 | 2.535 | 2.175 | 1.846 | 2.562 | 2.191 | 1.865 | 1.948 |
| Linux POST | 21/21 | 17/21 | 1.276 | 1.301 | 1.199 | 1.158 | 1.274 | 1.198 | 1.138 | 1.229 |
| Linux 大包 POST | 10/10 | 8/10 | 1.462 | 1.481 | 1.456 | 1.455 | 1.415 | 1.329 | 1.303 | 1.175 |
| Linux 限时 GET | 17/18 | 15/18 | 1.285 | 1.295 | 1.243 | 1.159 | 1.179 | 1.204 | 1.153 | 1.388 |

| 平台与场景 | 常规通过 | 严格通过 | 吞吐 | 整批 P50 | 整批 P95 | 整批 P99 | 逐条 P50 | 逐条 P95 | 逐条 P99 | CPU |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Windows HTTP/1.1 | 3/3 | 3/3 | 1.360 | 1.522 | 1.310 | 1.216 | 1.604 | 1.391 | 1.234 | 2.367 |
| Windows HTTP/2 | 9/9 | 9/9 | 1.754 | 1.321 | 2.570 | 2.114 | 1.422 | 1.273 | 1.207 | 2.610 |
| Windows HTTP/3 | 9/9 | 9/9 | 1.510 | 1.494 | 1.435 | 1.601 | 1.471 | 1.463 | 1.562 | 1.599 |
| Windows QUIC | 9/9 | 8/9 | 1.230 | 1.179 | 1.408 | 1.317 | 1.399 | 1.457 | 1.360 | 1.233 |
| Windows WS | 9/9 | 9/9 | 1.761 | 1.327 | 2.453 | 3.062 | 1.353 | 2.030 | 2.789 | 2.568 |
| Windows WSS | 9/9 | 9/9 | 1.566 | 1.324 | 1.794 | 2.619 | 1.381 | 1.472 | 2.508 | 2.773 |
| Linux HTTP/1.1 | 3/3 | 3/3 | 2.777 | 3.393 | 1.808 | 1.403 | 3.667 | 1.882 | 1.386 | 1.280 |
| Linux HTTP/2 | 9/9 | 9/9 | 1.510 | 1.533 | 1.471 | 1.332 | 1.319 | 1.290 | 1.238 | 1.425 |
| Linux HTTP/3 | 8/9 | 6/9 | 1.127 | 1.119 | 1.099 | 1.098 | 1.099 | 1.142 | 1.133 | 1.300 |
| Linux QUIC | 9/9 | 9/9 | 1.423 | 1.350 | 1.661 | 1.528 | 1.555 | 1.764 | 1.651 | 1.422 |
| Linux WS | 9/9 | 9/9 | 6.662 | 7.644 | 5.301 | 3.585 | 7.926 | 5.426 | 3.665 | 4.135 |
| Linux WSS | 9/9 | 9/9 | 4.802 | 5.362 | 3.634 | 2.933 | 5.487 | 3.765 | 2.937 | 2.963 |

**仍有延迟和 CPU 回退。** Linux 的 HTTP/3 在 32 路、64 KiB 时整批 P50 慢约 0.7%，32 路、4 KiB 且有时限时响应头 P50 慢约 0.2%。这些小差异可能处于测量波动范围内。加上 P99 和 CPU 指标后，Windows 通过 95/97 组，Linux 通过 85/97 组。

这些数据来自开发过程中各测试集最近一次完整的 7 轮对照，版本之间有过修改。Windows 的 2 字节与 4 KiB 组在一次复测时发现 HTTP/1.1 重连，触发单连接断言，未形成完整数据，保留上一轮完整结果。随后单独复测 HTTP/1.1，两种大小均保持单连接。连接重置的处理另有回归测试。以上汇总不能视为最终构建在同一次运行中得到的数字。

- Windows 的 [2 字节与 4 KiB](http-protocols-windows-x64.csv)、[64 KiB](http-bulk-windows-x64.csv)、[独立 QUIC](http-quic-windows-x64.csv)、[带时限](http-deadlines-windows-x64.csv)、[POST](http-post-windows-x64.csv)、[大包 POST](http-uploads-windows-x64.csv)。
- Linux 的 [2 字节与 4 KiB](http-protocols-linux-x64.csv)、[64 KiB](http-bulk-linux-x64.csv)、[独立 QUIC](http-quic-linux-x64.csv)、[带时限](http-deadlines-linux-x64.csv)、[POST](http-post-linux-x64.csv)、[大包 POST](http-uploads-linux-x64.csv)。

#### 持续并发补测

最终构建另测持续补发请求。每组 4096 次，时限 5 秒，使用 8 路和 32 路并发。这些数据按单个请求计时，单独列出。Windows 只统计 [HTTP/2](http-window-windows-x64.csv)，Linux 统计 [HTTP/2 和 HTTP/3](http-window-linux-x64.csv)。

| 平台与场景 | 常规通过 | 严格通过 | 吞吐 | 请求 P50 | 请求 P95 | 请求 P99 | 响应头 P50 | 响应头 P95 | 响应头 P99 | CPU |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Windows HTTP/2 | 5/6 | 5/6 | 1.362 | 1.288 | 1.197 | 1.732 | 1.137 | 1.171 | 1.146 | 1.908 |
| Linux HTTP/2 与 HTTP/3 | 10/12 | 9/12 | 1.307 | 1.328 | 1.277 | 1.201 | 1.144 | 1.166 | 1.122 | 1.467 |

18 组吞吐均领先。32 路并发时有三组响应头延迟未通过常规检查。Windows HTTP/2 的 2 字节响应 P95 慢约 9.6%。Linux HTTP/2 的 64 KiB 响应 P50 慢约 8.5%，P95 慢约 3.6%。Linux HTTP/3 的 2 字节响应 P50 慢约 6.2%。

### 如何读这些结果

数据来自同一台 AMD Ryzen 7 9800X3D 主机（8 核 16 线程），Zig 0.17.1 ReleaseFast。各组交替运行，测量期间没有同时运行其他基准。测试环境如下。

- Windows 11 Pro x64，版本 10.0.26300。libcurl 8.24.0_2（mingw、LibreSSL 4.4.1、nghttp2 1.71.0、ngtcp2 1.26.0、nghttp3 1.19.0）。独立 QUIC 使用 OpenSSL 3.5.5。
- Linux x64，WSL2 Arch，内核 6.6.87.2。由 Windows 交叉编译并指定 `-Dcpu=znver5`，在 WSL 内使用本地回环和 Linux 原生库执行。libcurl 8.19.0（nghttp2 1.68.1、ngtcp2 1.21.0、nghttp3 1.15.0），OpenSSL 3.6.1。
- 两个平台的 HTTP 对端都是 Caddy，WS/WSS 是 Python websockets，QUIC 使用 OpenSSL 回显。这里的 WS/WSS 性能指 HTTP/1.1 升级后的帧往返。WebSocket 在 HTTP/2 和 HTTP/3 上的扩展 CONNECT 另有互操作测试。
- 吞吐倍数为共享客户端除以基线。延迟和 CPU 倍数为基线除以共享客户端，均以大于 1 为改善。先取每项指标的 7 轮中位数，再按场景等权计算倍数的几何平均。举例来说，延迟 1.5 倍对应时间减少约 33%。不把回环结果外推到公网、不同 CPU、DNS、代理或第三方服务。
- CSV 每行是某个客户端一轮内的吞吐和分位数，包含预热轮。用以下命令可离线复算，无需安装 Python 扩展。省略 `--summary` 能看到逐场景的绝对值、P99 和 CPU 成本。`--details` 会在汇总前列出所有慢于基线的中位数，包含没有纳入常规门槛的 P99 和 CPU 指标。

```sh
python scripts/http_results.py --details --check --rounds 7 docs/http-protocols-windows-x64.csv docs/http-bulk-windows-x64.csv docs/http-quic-windows-x64.csv docs/http-deadlines-windows-x64.csv docs/http-post-windows-x64.csv docs/http-uploads-windows-x64.csv
python scripts/http_results.py --details --check --rounds 7 docs/http-protocols-linux-x64.csv docs/http-bulk-linux-x64.csv docs/http-quic-linux-x64.csv docs/http-deadlines-linux-x64.csv docs/http-post-linux-x64.csv docs/http-uploads-linux-x64.csv
python scripts/http_results.py --details --check --rounds 7 docs/http-window-windows-x64.csv
python scripts/http_results.py --details --check --rounds 7 docs/http-window-linux-x64.csv
python scripts/http_results.py --summary --check docs/http-client-windows-x64.csv docs/http-provider-https-windows-x64.csv
python scripts/http_results.py --summary --check docs/http-client-linux-x64.csv docs/http-provider-https-linux-x64.csv
```
