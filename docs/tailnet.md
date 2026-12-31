# 局域网和 Tailscale 远程会话

## 第一次连接

1. 在两台电脑的侧栏中点 **全部项目 → 自动发现**。Kephal 会查找局域网和系统 Tailscale 上的其他电脑。只想启用其中一种时，可在连接设置中单独开启。
2. 在 **进行中** 下方点目标电脑的名称。首次连接时，两边的列表中会显示同一组短码。在目标电脑核对短码并点 **允许**。请求两分钟后失效。
3. 点电脑名展开或收起它的项目。**本机** 默认展开。可以同时展开多台电脑，折叠列表时右侧仍显示正在阅读的会话。点会话标题就能继续对话。

点目标电脑下项目右侧的写作图标即可新建会话。也可以先打开该项目的会话，再点 **新建会话** 或按 ⌘N / Ctrl+N。首次发出消息时，目标电脑才会按该项目的默认配置创建会话并开始运行。这个操作需要联网，未收到确认时会保留草稿。

已有会话使用原来的输入框。运行中可排队发送，支持插话的运行时也可以用 **Alt+Enter** 引导当前回合。点停止按钮可取消运行。远程输入目前支持文本，模型和项目由目标电脑管理。点会话标题旁的 **…** 查看连接状态和发件箱。

**授权范围**　快速连接允许读取和控制本机所有当前及今后的会话，也允许在已有项目下新建会话。审批仍在目标机上处理。只向信任的设备授权，短码不一致时请拒绝。双方如需互相控制，应分别确认连接。

**收回访问**　在目标机点 **连接设置 → 设备与权限**，撤销对应授权。在操作端移除配对只清理该端的记录。关闭网络开关会暂停连接，保留已配对的授权。

## 设备在线但加载不出会话

系统 Tailscale 在线表示设备已接入网络。会话目录还需要目标电脑上的 Kephal 服务应答。若侧栏显示 **远端 Kephal 未响应**，请确认目标电脑已唤醒、Kephal 正在运行，且连接设置已启用对应的接入方式。点 **重试** 可以单独刷新这台设备，无需收起其他设备。发现服务恢复后，已展开的目录会提前重试。

两次尝试都收不到响应时，普通设备目录约 8 秒后提示未响应。只共享一个会话时，读取可能带有消息内容，沿用下方的弱网规则。展开多台设备时可并行读取，收起设备会取消本次目录请求。当前进程最多保留三份已收起的普通目录，每份最多 4 MiB。重新展开时可先查看标有 **已缓存** 的列表，配对、授权范围或接入方式失效后会清除对应缓存。

## 找不到机器时

| 接入方式 | 检查项 |
| --- | --- |
| 局域网 | 两端应处于同一个允许 IPv4 广播的私有网络，默认使用 UDP 48173。检查本地网络权限、防火墙和路由器的客户端隔离设置。 |
| 系统 Tailscale | 确认系统客户端已登录，`tailscale status --json` 可用。自动发现使用主机的默认 UDP 48172 端口，需允许对应的访问。 |
| 独立登录 | 打开 **连接设置**，启用 **独立登录** 后在浏览器完成授权。需要管理员批准设备时，批准后再刷新列表。可与同一网络的系统 Tailscale 节点连接。 |

所有接入方式默认关闭。局域网模式会广播设备名称、应用节点 ID 和临时公钥。请只在可信的网络中开启，切换到公共网络前将其关闭。发现信息仅用于列出机器，访问会话需要授权。主机更换 IP 后可重新发现，授权仍与设备身份绑定。

## 只读、单会话和手动配对

在 **连接设置 → 高级选项与邀请码** 选择网络和设备。要仅共享一个会话，先在主机工作台选中该会话，范围选择 **当前会话**。默认只读，按需单独开启运行控制或审批权限。要更换权限，先在两端移除原配对。

通过可信渠道私下传递邀请码，在操作端选择对应网络并粘贴配对。邀请码绑定设备，有效期 10 分钟，含有配对密钥。请勿将其放入工单、日志或命令行参数。Tailscale 主机使用自定义端口时也可用此方式。

主机负责运行任务并保存聊天记录，其他设备按需读取。各端的工作区、草稿、OAuth、运行时设置和命令回执相互独立。主机离线期间可以先把普通消息存入本机发件箱。要接收新消息或启动任务，两端需要恢复连接。

## 弱网和离线收发

**阅读**　会话按时间顺序显示，向上滚动会自动读取更早的消息，每个会话最多保留最近 1024 条。断线后仍可阅读已收到的内容。重连间隔从约半秒逐步增加到最多 15 秒，可在连接状态中点 **重连**。切换会话时额外保留最多三份近期快照，每份不超过 4 MiB。缓存只在进程内保存，关闭应用后需要重新联网读取。切换会话时客户端会取消旧请求，迟到的响应不会覆盖新会话。

读取历史和接收新消息使用独立的本机请求。普通设备目录每次等待首批响应数据的时间为 4 秒。开始接收后与其他大响应一样，每 12 秒检查一次本次传输的进度，只有收到新数据才会继续等待，含重连在内最长 120 秒。短时断流可自动重试读取一次，查询历史失败时也能手动重试。其他会话的新事件只推进本地游标，不会重绘内容未变的会话。

**发送**　已启用连接且获授控制权限后，普通消息先写入本机守护进程的 SQLite 发件箱。保存成功才清空对应草稿。主机离线、切换会话或关闭面板不会丢掉已保存的消息。守护进程运行时会按会话顺序投递，重启后继续核对。两条发送线程可分别服务不同节点，同一配对只占用其中一条。等待时间从入箱开始计算，包含关机和暂停连接的时间。

| 发送状态 | 含义与操作 |
| --- | --- |
| 已存本机 | 尚未确认主机接收。明确没有送出的消息可以撤回，后续消息等待同一会话前一条处理完成。 |
| 正在发送 | 等待网络和主机处理。此时无法保证撤回，需等待结果。 |
| 核对回执 | 没收到确定的结果。先用原命令 ID 查询主机。仅在主机明确返回 `missing` 后才用同一 ID 和原文重发普通消息。 |
| 主机已接收 | 主机已在同一个事务中保存运行和回执。任务可能仍在排队。 |
| 已过期或未能发送 | 停止自动发送，保留原文供复制。需要重新发送时请显式提交。 |
| 送达未确认 | 可能已经执行。先核实主机记录或复制命令 ID 查询回执，避免重复启动。 |

自动投递最长 **30 分钟**。不确定状态到期后只保留记录，不再主动重发。手动重试不会延长时限，也不会绕过回执检查。引导、取消运行和审批需要有效的最新会话状态，永远不进入离线发件箱。它们遇到断线时，桌面端在当前进程内保留命令 ID，自动核对最多三次，还可以手动查询。

**数据保留**　发件箱最多保存 128 条带正文的记录，正文合计不超过 4 MiB，单条文本上限 256 KiB。转义后的请求还受 512 KiB 帧限制。发件箱满时请处理旧消息，未能保存的输入仍留在编辑框。主机确认、撤回或移除记录时会从发件箱清空对应正文。终态记录保留约 7 天，在后续访问发件箱时清理。撤销本机配对或成功退出独立登录会清理相应的本机记录。请保护本机数据库、WAL 及备份，其中可能含有未送达的消息。

## CLI

在各自设备上选用以下命令。独立登录会打印授权链接，普通 `status` 隐藏链接。浏览器授权完成后再次查看状态。

```sh
kephal tailnet enable lan
kephal tailnet enable system
kephal tailnet login --hostname kephal-laptop
kephal tailnet status
kephal tailnet status --include-login
```

主机从 `networks[].peers[].id` 选择设备。下例只共享一个会话，并允许对方发送、引导和取消运行。删除 `--control` 可限制为只读。`--approve` 另行授予处理审批的权限。必须指定 `--scope THREAD_ID`，或明确使用 `--all-threads` 授权全部会话，后者包含之后新建的会话。

```sh
kephal tailnet invite system DEVICE_ID --scope THREAD_ID --control --code-only
```

客户端通过标准输入提供邀请码，例如运行以下命令，粘贴后结束输入。也可将保存在受保护位置的文件重定向到标准输入。这里选用独立登录连接上面的系统主机。

```sh
kephal tailnet pair embedded
kephal tailnet status
kephal tailnet sync PEER_ID
kephal tailnet sync PEER_ID THREAD_ID
kephal tailnet send PEER_ID THREAD_ID "继续上一项任务" --command-id laptop-001
kephal tailnet receipt PEER_ID laptop-001
```

CLI 的 `send` 默认等待主机回执。添加 `--queue` 则以写入本机发件箱为准，返回查询所需的命令 ID。以下各操作按需选用。

```sh
kephal tailnet send PEER_ID THREAD_ID "恢复连接后继续" --queue --command-id laptop-002
kephal tailnet outbox PEER_ID THREAD_ID
kephal tailnet outbox PEER_ID THREAD_ID --find laptop-002
kephal tailnet outbox PEER_ID THREAD_ID --retry laptop-002
kephal tailnet outbox PEER_ID THREAD_ID --cancel laptop-002
kephal tailnet outbox PEER_ID THREAD_ID --dismiss laptop-002
```

`--retry` 提前执行下一次发送或核对，`--cancel` 只能撤回明确未送出的消息，`--dismiss` 只移除终态记录。默认列表展示需要处理的记录和最近一次成功回执。`--find` 可按 ID 查找保留期内的历史状态。

`PEER_ID` 为配对返回的 `peer_id`，与 Tailscale 设备 ID 不同。对敏感内容使用 `kephal tailnet send PEER_ID THREAD_ID -` 从标准输入读取。命令 ID 应由调用方按逻辑操作生成并保存。省略时 CLI 为写操作生成随机 ID，先输出到标准错误。中断后先查回执，避免重复提交。

```sh
kephal tailnet revoke PEER_ID
kephal tailnet disable lan
kephal tailnet disable system
kephal tailnet disable embedded
kephal tailnet logout
```

`disable` 停止对应连接和会话同步，保留身份和授权以便恢复。`logout` 只处理独立设备，成功后移除其身份文件和对应授权。`login --derp-only` 只用中继，`login --direct` 重新启用直连探测。修改主机监听端口之后需要更新配对。

## 跨端调用和恢复

通过 `kephal tailnet call PEER_ID METHOD 'JSON'` 调用。命令参数为 `-` 时从标准输入读 JSON。桌面端和 CLI 复用 [本地 IPC 契约](../protocol/README.md) 与[示例数据](../protocol/rpc-fixtures/tailnet.json)。

| 方法 | 授权 | 关键参数与语义 |
| --- | --- | --- |
| `ping` | 已配对 | 返回主机应用节点、配对 ID 和版本 |
| `snapshot`、`sync` | 读取 | `ThreadID` 为空时列出会话，单会话授权则自动选中它。`snapshot` 强制重新建立基线。 |
| `events` | 读取 | `After`、`WaitMillis`。只返回事件元数据，跳过未授权内容时仍推进扫描位置。 |
| `history` | 读取 | `ThreadID`、`Before`、`Limit`，按消息序号向前翻页，每页最多 240 条。 |
| `thread.create` | 所有会话的控制权 | `ProjectID`、`Text`，文本最多 256 KiB。仅允许未归档的已有项目。主机在同一事务中创建会话、排队首条消息并保存回执，返回 `thread_id` 和 `run_id`。 |
| `run.send` | 控制 | `ThreadID`、`Text`，文本最多 256 KiB。主机持久化排队后返回 `accepted`。 |
| `run.steer` | 控制 | `ThreadID`、`RunID`、`Text`，需要运行时支持。 |
| `run.cancel` | 控制 | `ThreadID`、`RunID`。只允许操作所属会话的运行。 |
| `approval.decide` | 审批 | `ThreadID`、`ID`、`Digest` 和 `Decision`。只接受仍待处理、标有 `Reviewable` 的权限卡，决定限 `allow_once` 和 `deny`。提问和桌面前台授权在主机处理。 |
| `command.receipt` | 已配对 | `CommandID`。只查当前配对提交的命令。 |

首次 `sync` 不传游标。接收结果时核对 `NodeID`、`PeerID` 和 `ThreadID`。用主机的 `CutoffSeq` 作为下次请求的 `Cursor`，同时传回对应的 `CursorNodeID`、`CursorPeerID`、`CursorThreadID`。等待新消息最多 3500 毫秒。收到 `Unchanged` 保留现状，`TimelineDelta` 为真时按消息 ID 更新并按 `Seq` 排序，否则用返回的最近一页替换旧基线。不同会话、主机、授权之间不复用游标。主机重启、流式编辑旧消息和缺失更新均由主机事件序列处理。

```json
{
  "ThreadID": "thread-1",
  "CursorNodeID": "host-node",
  "CursorPeerID": "grant-1",
  "CursorThreadID": "thread-1",
  "Cursor": 42,
  "WaitMillis": 3200
}
```

主机将 `(peer_id, command_id)`、请求指纹和回执保存在 SQLite 中。相同请求返回原回执，复用 ID 更改内容会得到 `CommandConflict`。`run.send` 将入队和回执放在同一事务中。运行时引导、取消和审批可能涉及进程外操作，主机先记录 `unknown`，再执行和更新结果。`applied` 表示操作已处理，`rejected` 表示已拒绝。`accepted` 不代表模型已执行完毕。`missing` 表示尚未查到记录，请同时核实当前配对、会话和运行状态。发件箱只托管普通消息。使用 `tailnet call` 的调用方需自行保存 ID，在结果不明时查询回执。

支持增量复用的主机会返回 `StateID`。同一游标可带上 `Reuse.StateID` 和最后一条消息的 ID、原文 UTF-8 字节数及 SHA-256。只有匹配时才复用目录和消息前缀。客户端应先按 [IPC 契约](../protocol/README.md) 还原消息，再推进游标。遇到缺少基线、旧主机不支持或身份不符时，放弃本次增量并重新同步。

## 实现与边界

- [zig-tailnet 网络库与接入方式](../zig-tailnet/README.md) 基于 [Zig 0.18-dev](../.zigversion)，使用仓库的 `shared.network` HTTP 与 QUIC 代码及 Zig 标准库。独立节点实现 TS2021 注册和网络映射、WireGuard 数据包、DERP、STUN、端点发现和用户态 IPv4/IPv6 UDP。没有系统路由修改、子网转发、出口节点、任意 TCP 代理或通用 VPN 服务。要求 Tailnet Lock 的网络目前会拒绝独立模式，可使用支持该策略的系统客户端。
- 应用会话使用配对密钥建立 QUIC 连接。每条授权有明确方向，绑定本地和远端设备身份及应用节点。连接建立后只分发上表列出的方法。`tailnet.*` 管理接口、通用 IPC、终端、文件访问、账号、插件和设置写入不接受来自远程节点的直接调用。授权对方控制运行仍然意味着对方可以驱动主机上的代理，实际执行受该会话的运行时和沙箱策略约束。
- 默认状态目录为 `<dataDir>/tailnet/`。`device.key` 保存独立节点的设备和节点私钥，`access.json` 保存连接选项与配对密钥。文件原子写入，Unix 新建目录和文件分别使用 `0700` 和 `0600`，Windows 继承数据目录权限。请保护整个目录及备份，不要复制到另一台设备作为登录方式。
- 只在启用时启动网络工作线程。消息面板采用增量拉取，历史向前加载，内存保留有界。大体积工具输出可能是摘要。网络过滤器不支持的匹配项不会额外放行。遇到无效身份文件、过期授权或设备 ID 变化时，检查主机的设备状态并重新授权。
- 与上游互通的验证环境是隔离的 `testcontrol.Server`、DERP、STUN 和 `tsnet.Server`。尚未进行真实生产 tailnet 的跨公网验收或独立安全审计。建议先用非敏感会话验证环境的网络策略和系统防火墙。

## 开发验证

```sh
make test-tailnet
(cd shared && zig build test test-h3)
(cd daemon && zig build test-unit -Dtest-filter=tailnet)
(cd zig-tailnet && zig build check -Dtarget=aarch64-macos)
```

默认测试不读取系统登录。守护进程的双端测试在回环地址上模拟局域网与 Tailscale 设备表，实际运行 UDP、QUIC、发现、双端核对、拒绝、取消、重新配对、弱网入箱、发送端和主机重启恢复、回执丢失、消息去重和撤权。[传输测试](../zig-tailnet/src/quic/weak_link_test.zig) 用模拟时钟注入单程 40–125 毫秒延迟、乱序、每 19 包重复一包、每 13 包丢一包和 1.15 秒双向断流。测试逐字节核对 36 KiB 消息和 384 KiB 历史数据，检查收发进度满足超时限制，并要求回执先于整页历史到达。`-Dcheck-system=true` 显式开启只读状态查询和系统地址监听测试。上游互通测试需要隔离的本地测试服务，使用 `-Dlab-origin`、`-Dlab-derp`、`-Dlab-stun` 和可选的 `-Dlab-auth`、`-Dlab-auth-derp`。使用本地 TLS 测试服务时，另外提供 `-Dlab-tls-control`、`-Dlab-tls-derp` 两个端口和 `-Dlab-tls-ca` 的测试 CA 证书绝对路径。证书仅供该测试的 HTTP 客户端使用，不安装到系统。守护进程集成测试接收 `-Dtailnet-lab` 和 `-Dtailnet-derp`。测试服务的明文回环地址只允许用于测试构建，正常版本使用 HTTPS。
