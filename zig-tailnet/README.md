# zig-tailnet

Kephal 进程内的局域网和 Tailscale 应用节点库。用 [Zig 0.18-dev](../.zigversion) 实现，同一进程可以同时使用局域网、系统 Tailscale 和独立登录。应用只收发自己的 UDP 数据包。独立模式没有 Go、tsnet 运行时、系统网卡或路由表依赖。系统模式读取已安装的 Tailscale CLI 的状态。

接入 Kephal 的用户可以直接阅读[远程连接和消息同步](../docs/tailnet.md)。下面的内容面向使用[库接口](src/root.zig)的开发者。

## 接入

当前包使用仓库相邻的 `../shared` 路径依赖。以 `daemon` 为例，在 `build.zig.zon` 的 `.dependencies` 下添加以下条目。

```zig
.tailnet = .{ .path = "../zig-tailnet" },
```

在 `build.zig` 中把 `tailnet` 模块交给使用它的模块。

```zig
const tailnet = b.dependency("tailnet", .{ .target = target, .optimize = optimize });
mod.addImport("tailnet", tailnet.module("tailnet"));
```

### 发现 Kephal 设备

启用 `Node.Options.service` 后，`Rpc.discover` 会在系统或独立 Tailscale 网络中按设备表分批查询服务。局域网模式 `.lan` 使用独立的 IPv4 UDP 套接字和广播，仅从私有或链路本地源地址学习短期路由。应用使用 `Device.service` 和 `Device.service_port` 展示可用服务。公告不携带会话或授权。配对请求通过 `Rpc.sendMatch` 和 `Handler.matching` 传递，由应用层确认并建立限权的 QUIC 授权。

### 应用节点

- 每个 [Node](src/node.zig) 管理一个网络身份。传入可并发、可取消的 `std.Io`、线程安全分配器、UDP 端口和 `Sink`。独立模式额外传入专用的 `std.Io.Dir` 和设备名。目录句柄与回调上下文应保留到 `stop` 完成。
- `Node.start` 异步启动。通过 `status(arena, false)` 获取当前状态，结果跟随调用方的 arena 生命周期。只有在用户需要打开独立登录页时才使用 `status(arena, true)`。授权链接属于敏感数据。`online` 后从 `peers` 中按稳定设备 ID 选取目标，保留本机 `local_id`。
- `resolveFor(local_id, device_id, port)` 和 `sendFor(local_id, target, payload, server)` 在使用时重新核对设备身份。服务器响应使用 `server = true`。地址、节点密钥或发现密钥改变后重新解析。最大 UDP 载荷为 `ip.max_payload`。`HandshakePending` 允许上层可靠传输随后重传数据包。
- `Sink.receive` 在网络线程中执行，数据只在回调内有效。复制到有界队列后尽快返回。禁止在该回调中同步调用节点或 RPC，以免重入互斥锁。原始 UDP 只提供网络层身份，应用还需要独立的授权校验。
- `stop` 结束工作线程并释放节点，保留设备身份。对独立模式执行 `Node.logout` 前先停止节点。两个模式使用同一个应用端口时仍拥有不同的会话、路由与设备表。

### 经配对的 RPC

[Rpc](src/quic/rpc.zig) 持有一个节点和对应的 QUIC 连接。`create` 后用 `start` 建立端点。`grant` 绑定本机与对端的稳定设备 ID、配对密钥、目标端口和方向。客户端使用 `call`，服务端的 `Handler.request` 负责入队，在工作线程上检查 `current`、校验权限，再调用 `reply`。每个请求必须独立验证应用层身份和资源范围。

`call` 默认使用命令流。`callOn` 可将历史记录等大响应放在 `.bulk` 流上，只有一条流的旧节点会自动回退到命令流。`callWithProgress` 分别指定无进展超时和总时限。只有本次响应收到新字节，或大命令的已确认范围向前推进时，才会刷新无进展计时。调用方负责处理数据格式与压缩。

`DeliveryUnknown` 表示请求可能已到达对端。写操作需要业务命令 ID、主机去重与回执查询。`revoke` 释放对应方向的授权。重配时执行 `disconnect`，退出时先断开并等待调用者结束，再 `destroy`。完整接入和测试可参考 [manager.zig](../daemon/src/tailnet/manager.zig)、[远程方法分发](../daemon/src/core/rpc/tailnet.zig)和[双端测试](../daemon/src/tailnet/tests.zig)。

## 验证

```sh
zig build test
zig build check -Dtarget=x86_64-linux-gnu
zig build check -Dtarget=aarch64-macos
```

默认测试离线运行。[弱网测试](src/quic/weak_link_test.zig) 使用模拟时钟和双向丢包、乱序、重复及短暂断流，检查命令回执时序与历史数据完整性。可选互通测试见 [interop.zig](src/interop.zig) 与[测试选项说明](../docs/tailnet.md#开发验证)。上游测试服务仅用作互通参照。内置节点覆盖 Kephal 使用的协议子集，不提供通用 TCP/IP 栈、TUN、子网路由、出口节点或 Tailnet Lock 支持。
