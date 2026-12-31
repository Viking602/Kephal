# Kephal Bot

## 使用

1. 在工作台原侧栏的项目列表上方点「新建 Bot」。有了第一个 Bot 后，从「助手」旁的加号继续添加。填写名称，选择「全部项目」或一个固定项目。
2. 在「决策模型」里打开通用模型选择器。可以按模型或供应商搜索、收藏、选择支持的推理强度，并在保存前测试连接。留空或点模型右侧的 × 清除选择后，仅能手动派单。
3. 点助手头像或名称进入主聊天区。输入问题可以直接对话，也可以指定要读的文件、要回顾的线程或希望使用的 Agent。输入框左侧的加号可直接指定项目、线程和 Agent。
4. 点聊天区顶部的 Bot 名称展开或收起详情。齿轮打开这个 Bot 的设置。「动态」按任务显示进展和结果，点一条记录可跳回对应对话。「资料库」列出范围内的项目线程。进入线程后可查看执行细节、处理 Agent 的审批。

新建或编辑时，点标题左侧的头像可选择内置图标或本地图片（最大 12 MiB）。第一个机器人图标可恢复默认头像。保存时图片会复制到本机数据目录的 `bot-avatars/` 下，之后移动原图不影响显示。取消编辑不会复制图片。

每个 Bot 保留一条独立对话。切换项目线程或其他 Bot 时保留当前草稿。修改管理范围会生成新的对话标识，旧范围的历史不会带入新范围。移除绑定项目会使绑定失效，需要重新选择项目。

## 对话与项目线程

| 想做的事 | 在 Bot 聊天里的操作 |
| --- | --- |
| 随时发消息 | 点发送或用平时的发送快捷键。Bot 在工作时也可以继续问「现在查到哪里了？」或补充「只检查 Windows，先别修改文件」。 |
| 核对项目进度 | 发送「回顾 Alpha 项目里有关发布的线程，总结已经完成的工作」。Bot 可以按标题、线程 ID 或 Agent 查找，每次返回 40 条。回顾会从最近 64 条时间线记录中提取用户消息、追加指令和助手回复，正文最多 16 KiB。截断时会告知模型。 |
| 修改项目文件 | 发送「读取 Alpha 的 README.md，把安装步骤中的旧命令替换成新命令」。确认具体路径和差异后点「允许一次」。点「拒绝」会结束这项请求。 |
| 让特定 Agent 接手 | 在输入框左边点加号，选项目和现有线程，或选新线程并指定 Agent。派单完成后，聊天展示该次运行的最终回复，最多 4096 个字符。完整内容可从任务列表进入原线程查看。 |
| 查看或停止执行 | 在「动态」里检查最近任务和审批状态。Bot 工作时，输入框为空就会显示停止按钮。点它停止 Bot 的工作。已提交给 Agent 的任务可从「派单记录」单独取消。 |

## 插话怎样影响当前任务

每个 Bot 只有一条持续的对话。消息一经接收就显示在对话中，连续发送的内容按顺序交给模型。Bot 正在生成回复时，会取消旧模型请求，带上新消息和已取得的工具结果重新请求。已经发出的气泡会保留。同一批中还没开始的步骤会跳过，交给模型根据新消息重新判断。如果发送时 Bot 刚好答完，它会带着对话历史继续回答。

等待文件修改确认时，插话会撤回旧的确认卡。再次提出修改时会重新检查。已经开始写入的操作会完成。正在运行的命令和已派发的 Agent 会继续执行，Bot 可以先回应插话，随后接收执行结果。插话只发给 Bot。要停止已派发的任务，请在「派单记录」里取消。

每条消息最多 32 KiB。单项工作期间的补充消息最多 32 条，合计最多 64 KiB。超限时输入框会保留草稿，Bot 不会在稍后自动执行未接受的消息。

## 动态与例行任务

「最近动态」按任务合并相关的工具步骤和回复。标题来自任务名称或用户请求，摘要显示当前正在做什么、需要确认的文件、最终答复或失败原因。成功的普通闲聊留在对话里。每次自动执行会在聊天中留下带时钟的任务名和时间，手动触发会注明「手动运行」。

在「动态」点「创建例行任务」。已有任务时点任务卡片或「管理」，可新增、编辑、暂停、恢复、立即运行或删除。每个 Bot 的当前对话最多保存 64 个计划。任务沿用这个 Bot 的模型、管理范围和审批要求，执行可能消耗模型额度。任务需要确认时，可以在聊天中允许一次或拒绝。

| 执行方式 | 规则 |
| --- | --- |
| 延时一次 | 从保存或恢复时开始等待，最短 1 秒，最长 366 天。 |
| 指定时间 | 按运行守护进程的电脑的本地时间执行一次。填写未来的日期和时间，格式为 `YYYY-MM-DD HH:MM`。 |
| 每隔 | 按固定间隔重复，最短 10 秒，最长 366 天。按计划时刻推进，执行耗时不累加到间隔里。 |
| 每天、每周 | 填写本地 24 小时制时间，每周还需选星期。跨日按当地日历计算，跳过夏令时切换时不存在的时刻。 |

[Zig 调度器](../daemon/src/bot/routines.zig)持久化下次执行时间。[Bot 执行层](../daemon/src/bot/engine.zig)按最早到期时间等待，空闲时不轮询。到期消息入队和推进下次时间在同一个 SQLite 事务里完成。关闭 GUI 后，有活动计划的守护进程会继续运行。关机或显式退出守护进程期间不会执行，重新启动时每个过期计划最多补一轮。已经开始又因异常中断的任务会显示中断，避免再次执行已产生副作用的步骤。

同一周期任务仍在排队、运行或等待确认时会跳过重叠的触发点。「立即运行」保留原计划。暂停和删除只阻止未来触发，已有记录保留。更改项目范围会停用旧对话的计划。移除模型或执行时发现授权失效，会暂停相关计划。修复模型后在「管理」里恢复。

## 一条消息怎样执行

| 阶段 | 实现与约束 |
| --- | --- |
| 收件 | [RPC](../daemon/src/core/rpc/bot.zig) 校验 Bot、对话标识、模型绑定和请求指纹。[存储层](../daemon/src/bot/store.zig) 按 Bot 和客户端消息 ID 去重。同一 ID 配不同内容会报冲突。 |
| 调度 | [执行器](../daemon/src/bot/engine.zig) 在核心锁内判断当前对话是否已有工作。新消息写入后立即唤醒对应的 Bot。网络请求期间释放核心锁。最多同时运行 16 个 Bot，等待空位的 Bot 会把这期间收到的消息一起交给模型。重启时标记已中断的工作，只自动处理尚未开始的请求。 |
| 推理 | [Bot Agent](../daemon/src/bot/agent.zig) 在 Zig 中构造项目列表、最近线程、最近 40 条对话消息（正文合计最多 24 KiB）和当前请求。[模型层](../daemon/src/bot/llm.zig) 直接请求供应商，解析文本和工具调用，再将观察结果与用户插话按角色送回选定模型。最多 12 轮工具交互、24 次工作工具调用。 |
| 本地操作 | Bot 可以列出项目、查找线程、读取近期对话、列目录、读取和编辑文件。读文件限项目根目录内的 UTF-8 文本，每次最多 16 KiB，单文件读取上限 1 MiB。[文件工具](../daemon/src/bot/files.zig) 检查路径、链接和部分敏感文件名。修改前展示目标与文本差异，每次单独确认，写入前复查内容摘要并原子替换。 |
| 派单 | 仅在手动派单或模型调用 `dispatch` 时进入[项目执行队列](../daemon/src/bot/dispatch.zig)。可新建线程，也可续用已有线程及其原 Agent。支持 Codex、Claude、AGY、OpenCode、Pi、DimAgent。按运行 ID 取回结果，避免混入同线程后续任务。手动派单的状态与结果直接回到聊天，模型派单则将结果交给 Bot 汇总。 |
| 展示 | [桌面控制器](../gui/src/desktop/bot.zig) 绑定当前对话，沿用[工作台对话视图](../gui/src/views/workbench/bot.zig)、Markdown、编辑器与审批控件。每页加载最多 50 组相关消息。Bot 的补充消息和回复在同一条时间线上显示。 |

Bot 本身无需安装外部 Agent。派单时才需要相应的运行时和它自己的模型授权。新线程默认要求审批，在已有线程执行也不会继承免审批权限。归档、工作流托管或目标不匹配的线程不能接受普通派单。

## 模型与数据边界

- [共享模型解析](../daemon/src/bot/models.zig) 按来源、供应商 ID、模型 ID 区分同名模型。读取启用的共享供应商模型及可用的 Codex OAuth 模型。支持 OpenAI Responses、Chat Completions、Anthropic Messages 和 Google 原生接口。具体工具能力取决于所选模型。
- 供应商密钥由现有设置和授权管理。Bot 保存模型引用和连接绑定摘要。账号或路由发生变更时，需在 Bot 设置核对模型并重新保存。不要把密钥写入工作指令。
- 模型会收到范围内的项目名、近期线程摘要、对话上下文和调用工具得到的内容。使用远端模型前，先核对数据是否适合发送给该供应商。文件名过滤不保证检测出所有敏感内容。
- 固定项目同时在工具入口、线程归属检查和出队时限制范围。全局 Bot 可访问所有已导入且未归档的普通项目。项目范围约束调度，对外部 Agent 的操作系统访问仍以其沙箱和审批策略为准。

## 参考和验证

对话参考 [Rakazo 的单 Bot 单对话设计](https://github.com/vnavani/Grokbot#readme)、开源 [GrokBot 的发送与停止按钮](https://github.com/nguyendkn/GrokBot/blob/main/web/src/components/Composer.tsx#L96-L137)和[新消息使旧审批失效的处理](https://github.com/nguyendkn/GrokBot/blob/main/server/src/agent/loop.ts#L216-L234)。Kephal 在守护进程接收新消息时中断过时的模型请求，并保留已开始的工具操作及结果。

动态参考 OpenBot 的[任务、等待和失败状态](https://github.com/openbot-hub/openbot/blob/main/src/renderer/src/features/agents/agent-activity.ts)及[例行任务卡片](https://github.com/openbot-hub/openbot/blob/main/src/renderer/src/features/conversation/RoutineChatCard.tsx)。定时执行参考 [OpenBot 的队列调度](https://github.com/openbot-hub/openbot/blob/main/src/backend/agent/routine-scheduler.ts)和 [nanobot 的定时服务](https://github.com/HKUDS/nanobot/blob/main/nanobot/cron/service.py)。

界面位置参考 Cindy 源码中的 `BotsFeatureLayout` 和 `BotSessionView`，对话按用户提供的 Grok Bot 截图组织，主题、尺寸和动效遵循 [design.md](../design.md)。执行层参考 [fx 的会话和工具事件](https://github.com/vercel-labs/fx/blob/main/sdk/README.md) 以及 OpenBot 的[收件队列](https://github.com/openbot-hub/openbot/blob/fc2c0d944e02a8957e8605121db2e7f19a3e72af/src/backend/agent/drain-scheduler.ts)和[启动恢复](https://github.com/openbot-hub/openbot/blob/fc2c0d944e02a8957e8605121db2e7f19a3e72af/src/backend/agent/boot-recovery.ts)。Kephal 的执行代码在本仓库的 Zig 模块内。

协议见 [Bot RPC 与样例](../protocol/README.md)。使用 [Zig 0.18-dev](../.zigversion)，测试时为 HOME 和数据目录指定隔离路径，GUI 指向同一次构建的守护进程。

```sh
(cd shared && zig build test --summary all)
(cd daemon && zig build test -Dlive-tests=true --test-timeout 90s --summary all)
(cd gui && zig build test-bot test-settings test-workbench test-app test-desktop \
    -Ddaemon-exe="$KEPHAL_TEST_DAEMON" --search-prefix "$(brew --prefix)" --summary all)
```

[集成测试](../daemon/src/bot/integration_test.zig) 使用本地模型服务验证连续插话、工具调用、派单回传、审批、并发上限、跨项目拒绝、重启恢复和翻页。GUI 测试覆盖各主题、窄屏、切换、草稿和迟到的回复。真实供应商连通性需要使用者在自己的 Bot 设置中测试。
