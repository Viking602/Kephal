# ZUI 接入范围与 Kephal 独立包

[GUI 清单](../gui/build.zig.zon) 直接引用 [ZUI 0.1.7](https://github.com/bintis/zui/releases/tag/v0.1.7) 和 [ZUI Kit 0.1.4](https://github.com/bintis/zui-kit/releases/tag/v0.1.4) 的发布归档，Zig 按哈希校验。仓库、CI 和打包统一使用 [.zigversion](../.zigversion) 指定的 Zig 0.18 开发版。GUI 不再维护 ZUI Kit 源码副本。

接入时以同一份输入、相同的可见内容和操作结果为前提。通用几何、文本规则、控件计算和系统协议优先使用上游。会丢失精度、增加内存或让交互变慢的路径留在 Kephal，升级时再跑下文的对照测试。

## 已交给上游的工作

| 能力 | 直接使用的上游接口 | Kephal 负责的边界 |
| --- | --- | --- |
| 几何、裁剪与颜色 | ZUI `Rect.overlap`、`meets`、`join` 和 `Color` | [逻辑矩形](../kits/kephal-core/src/geometry.zig) 处理空选区、半开命中和 DIP。[流式布局](../gui/src/views/workbench/inline_flow.zig) 在追加代码行时合并已有内容的边界，绘制时只检查可能越界的可见片段。着色器和整数裁剪框仍遵守[绘制 ABI](../gui/src/gpu/draw_types.zig) |
| 缓动与调度 | ZUI `sample(.cubic)` 计算常规三次贝塞尔曲线 | [motion.zig](../kits/kephal-core/src/motion.zig) 保留端点、退化曲线、解析弹簧和停帧条件。宿主控制帧率、遮挡和减少动态效果 |
| 文本与图标 | Kit `nextScalar`、`graphemes`、`wordBounds`、`line.next`、`bidi.levels`、`displayWidth`、空白与大小写数据 | [编辑器](../kits/kephal-core/src/editor_core.zig) 保留 UTF-8 字节偏移和输入法事务。[流式文本](../gui/src/ui/stream_text.zig) 用 Kit 解码完整字符，按 16 字节批量统计 ASCII，保留到达一半的字符和中日韩文字权重。[图标](../gui/src/rich/icon_names.zig) 从 Kit 表在编译期生成稀疏索引，保留简单小写 `İ → i`、坏字节替换和已规范化名称零拷贝。测试逐项检查 Kit 的映射 |
| 搜索与命令面板 | Kit `trim`、`Words`、`lower`、`writeLowercase`、`allWords` 和 `overlays_extra.palette.fuzzyScore` | [搜索](../kits/kephal-core/src/search.zig) 每次过滤准备一次查询，复用于模型、项目、扩展、插件、任务、看板、浏览器和 GitHub 列表。显示名称支持乱序多词，希腊字母 σ 和词尾 ς 可相互匹配。路径、协议键、供应商 ID 和代码正文保留字面匹配。短 ASCII 查询用 Kit 评分，非 ASCII 查询按完整字符匹配，长标题限制为一次遍历 |
| 文本选择与浮层 | Kit `selection.Selection` 和 `overlays_extra.popover` | [选择](../kits/kephal-core/src/selection.zig) 连接稳定块 ID、离屏内容、流式更新和命中回调。[浮层](../kits/kephal-core/src/popover.zig) 转换锚点、翻转方向、视口与间距。业务视图管理焦点和动画 |
| 列表与光标 | Kit `list.visible` 和 `controls.caretScrollY` | [虚拟列表](../kits/kephal-core/src/virtual_list.zig) 提供半开区间、前后预绘行和按键滚动。菜单、文件夹选择器、自动化、看板、插件、Markdown 预览与行内排版共用。时间线只在行高一致且两端通过 `f64` 检查时走定高计算 |
| 控件与图表 | Kit `Progress.span`、`Meter.fraction`、`Spinner.angle` 和 `charts.LinearScale` | [进度与配额](../gui/src/ui/widgets.zig)、[侧栏指示器](../gui/src/views/workbench/sidebar.zig) 和 [用量趋势](../gui/src/views/settings/usage_tab.zig) 沿用 Atelier 的主题、交互、无障碍和脏区调度，不创建第二套场景树 |
| 静态 Markdown | Kit `markdown.parse` 和 `markdown.view.inlinesToSpans` | [发布说明](../gui/src/views/settings/release_notes.zig) 一次解析后只保留[显示行、文本样式和链接](../gui/src/ui/static_markdown.zig)，按当前主题绘制。遇到引用链接、裸 URL、实体、图片、带标题或转义的链接、下划线式标题、缩进代码或前置元数据时直接走内容包，避免两次解析。仅允许打开 HTTP(S) 链接 |
| 外观、对话框与 COM | Kit `appearance.detect`、`dialog.Dialog`、COM 调用和资源释放 | [平台层](../gui/src/platform/mod.zig) 负责外观变化通知和 AppKit 启动前的明暗读取。[Windows 和 macOS 文件选择](../gui/src/platform/file_picker.zig) 在 Kit 回调返回前复制路径，记录分配失败，避免将部分路径误报为完整选择。Windows 直接传入所属窗口的表面 |
| Linux 托盘 | Kit `tray.Tray`、`loop` 和 `dbus` 处理 StatusNotifierItem、菜单、图标封包和 D-Bus 通信 | [托盘](../gui/src/platform/linux_tray.zig) 保留应用图标、中英文标签和显示、退出事件。沿用 Kit 连接核实面板、宿主和注册状态，宿主失联只通知一次。空闲时阻塞等待事件 |
| 表面与 Vulkan | 三端共享 ZUI `Surface`，Linux 有窗口时通过 `Canvas.open` 获取设备与目标 | [vk_ext.zig](../gui/src/gpu/vk_ext.zig) 管理无窗口目标、附加入口和队列检查。Windows 保留 D3D11，macOS 保留 AppKit、Core Animation 与 IOSurface |

## 仍由 Kephal 承担的部分

| 候选能力 | 对照结果与保留原因 |
| --- | --- |
| Kit `HeightCache` | 定高列表用无需分配的 `list.visible`。`HeightCache` 需要额外数组，索引比较前将偏移转为 `f32`，在刚好落于行边界时多取下一行。变高时间线继续用 `f64` 的树状数组，支持折叠、顶部插入、重测锚点和跟随底部。缓存总高并复用查询得到的首行偏移 |
| Kit `History` | 连续输入 104 个字母，原编辑器连同历史累计申请 725 字节，Kit 快照单独申请 5,604 字节。撤销后注入一次分配失败，Kit 丢失了原有重做分支。继续由编辑器维护增量撤销和输入法提交 |
| ZUI 弹簧 | 同一初始状态和目标下，原解析实现与适配后的 `zui.sample` 在固定帧间隔约为 4.0 和 10.3 纳秒，变化帧间隔约为 7.2 和 19.2 纳秒。保留原解析实现及各动效的停止精度 |
| Linux 文件选择器 | Kit 0.1.4 的 [Linux 对话框](https://github.com/bintis/zui-kit/blob/v0.1.4/src/window/dialog.zig) 直接从进程环境启动外部工具，仅移除 `LD_LIBRARY_PATH`。Kephal 需要通过 [desktopHelperEnvironment](../gui/src/platform/linux.zig) 限制传给桌面助手的环境变量，避免泄露凭据。待上游允许注入环境后再替换 |
| 流式文档和源码预览 | 聊天的 `Document.feed` 处理分段 UTF-8、未闭合围栏和持续变化的选区。工作区需要源码偏移、复制、折叠和 Diff。两者使用内容包，保留原文与显示位置的对应关系 |
| 原生窗口与渲染 | 仍由平台层协调窗口生命周期、输入法、通知和激活。保留静止 0 FPS、局部绘制、滚动复用、玻璃层级、主题和辅助功能，详见[设计规范](../design.md)。浏览器共享内存、终端 VT、图标资源、IPC、审批和会话切换归宿主管理 |

## Kephal 自研包

| 包 | 对外提供 | 宿主接入 |
| --- | --- | --- |
| [kephal-core](../kits/kephal-core/src/mod.zig) | `geometry`、`layout`、`virtual_list`、`editor_core`、`motion`、`profiler`、`search`、`selection`、`popover` | GUI 按 `core` 导入，传入同一个 ZUI 实例。宿主提供测量函数、输入事件、帧时间与绘制 |
| [kephal-content](../kits/kephal-content/src/mod.zig) | 流式 Markdown 与静态索引、HTML 图片属性、按行语法着色、统一与分栏 Diff、行内变化 | [rich/mod.zig](../gui/src/rich/mod.zig) 转出 `markdown`、`html`、`syntax`、`diff`。原有视图继续使用 `rich` 接口 |

两个包各有 `build.zig`、`build.zig.zon`、包指纹和测试。当前通过仓库内的相对路径依赖引入，尚未单独发布。它们不依赖 GUI、守护进程、窗口系统、GPU 头文件或 `libghostty-vt`，可以分别复制到其他 Zig 工程。

以下示例适用于与 `kits/` 同级的消费目录。先在 `build.zig.zon` 中声明依赖。若清单已有 `.dependencies`，将条目合并进去。

```zig
.dependencies = .{
    .kephal_core = .{ .path = "../kits/kephal-core" },
    .kephal_content = .{ .path = "../kits/kephal-content" },
},
```

在 `build.zig` 中把模块添加到已有的 `app`。只用内容模型时可单独引入 `kephal_content`。

```zig
const options = .{ .target = target, .optimize = optimize };
const core_pkg = b.dependency("kephal_core", options);
app.addImport("core", core_pkg.module("kephal_core"));
app.addImport("content", b.dependency("kephal_content", options).module("kephal_content"));
```

已有 ZUI 渲染器的宿主将上面注册 `core` 的一行替换为下行。`zui` 是宿主的 `*std.Build.Module`，`kit` 是对应的 ZUI Kit 依赖。这样控件、选区和渲染器使用同一组 Zig 类型。

```zig
app.addImport("core", @import("kephal_core").withZui(b, core_pkg, zui, kit).core);
```

## 性能对照与复测

固定 [.zigversion](../.zigversion)，用 ReleaseFast 构建。基础对照取这次迁移中刚完成工具链和拆包的 `53e2d50c`，给两边加上相同的发布说明测试入口和[输入](../gui/src/bench_notes.zig)。Windows 无窗口测试的分段计时使用系统计数器频率，整帧计时使用 Zig 单调时钟。这样可以隔离后续接入的开销。该对照不衡量 Zig 编译器版本变化带来的影响。以下耗时都是本机数据，跨机器比较时需重新测量。

```bash
make test-kits
(cd gui && zig build kit-bench -Doptimize=ReleaseFast)
# 下面两项需要按 README 配置本机 GUI 构建依赖
(cd gui && zig build perf-bench -Doptimize=ReleaseFast)
(cd gui && zig build memory-bench -Doptimize=ReleaseFast)
```

复刻 Windows 对照时，在单独工作目录检出 `53e2d50c`。取 `8ff9637e` 对 `platform/mod.zig`、`platform/win32.zig` 和 `ui/widget_context.zig` 的计时修正，再将 `82f74262` 的 `gui/src/perf_bench.zig` 与 `gui/src/bench_notes.zig` 放到对应目录。给基线的 `perf-bench` 导入列表补上 `settings`，在 `gui/src/views/settings/mod.zig` 导出 `pub const release_notes = @import("release_notes.zig");`。保留基线原有的发布说明实现和解析器。两边使用相同的字体、构建参数和缓存预热次数。

[kit-bench](../gui/src/kit_bench.zig) 可以无窗口运行。它在计时区间外逐一校验 50,012 个定高区间的首尾边界和每个标题的匹配结果，另检查输入的最终文本与文档原文。CI 检查结果正确性并记录耗时，不用共享机器上的绝对时间判定成败。

### 计算和分配

Windows x64、Ryzen 7 9800X3D。单项基准每次取 13 个批次的中位数。`kit-bench` 再取 13 次运行的中位数。曲线、图标和命令评分的对照代码取自 `d5c995ce`。定高列表的旧实现取自拆包基线。搜索仅比较语义相同的单词匹配，未把新增的乱序多词搜索算作等价加速。

| 操作 | 原实现 | 当前实现 |
| --- | ---: | ---: |
| 10 万行定高列表，设滚动偏移并查窗口 | 178.65 ns | 12.31 ns |
| 命令面板匹配 | 60.45 ns | 19.18 ns |
| 三次贝塞尔缓出 | 237.12 ns | 60.76 ns |
| 图标名小写，ASCII / 多语言 | 14.32 / 51.30 ns | 7.71 / 49.72 ns |
| 过滤 `zig` / `渲染`，查询已准备好 | 24.07 / 19.82 ns | 15.92 / 4.42 ns |

### 绘制与交互

[perf-bench](../gui/src/perf_bench.zig) 和 [memory-bench](../gui/src/memory_bench.zig) 在 Windows x64、D3D11、RTX 5070 上对基线和 `82f74262` 分别测量 80 轮耗时和 18 轮内存用量。每轮交换先后顺序，比较同一项的轮内 p50，再对各轮取中位数。列表列出每轮平均查询时间的中位数。对每轮新旧耗时差的中位数做 3,000 次配对重采样，表中最后一列是 95% 区间，负数表示用时减少。

| 测量项目 | 对照 | 接入后 | 配对差值区间 |
| --- | ---: | ---: | ---: |
| 10 万行变高列表查询 | 168 ns | 156 ns | [−12, −10] ns |
| 400 行代码块流式更新 | 50.9 µs | 49.85 µs | [−1.4, −0.7] µs |
| 300 块 Markdown 暖缓存滚动 | 83.7 µs | 83.35 µs | [−1.2, +0.1] µs |
| 静态侧栏回放 | 48.1 µs | 47.15 µs | [−1.9, +0.9] µs |
| 6 KiB 单段连续流式排版与绘制 | 301.9 µs | 303.25 µs | [−0.9, +2.4] µs |
| 31 KiB 流式节奏计算 | 8.8 µs | 2.6 µs | [−6.2, −6.2] µs |
| 31 KiB 重度流式，默认效果整帧 CPU | 452 µs | 441.9 µs | [−15.95, −5.5] µs |
| 31 KiB 重度流式，像素轨迹整帧 CPU | 439.1 µs | 431.65 µs | [−10.15, −0.6] µs |
| 3 万条历史记录切换 | 9.4015 ms | 9.2895 ms | [−0.222, +0.110] ms |

默认效果和像素轨迹的对话区 CPU 用时分别从 140.5 / 135.5 µs 降至 130.15 / 127.95 µs。场景编译阶段从 20.7 / 20.4 µs 增至 21.0 / 20.7 µs，整帧 CPU 中位数仍有改善。GPU 渲染中位数从 43.4 / 42.85 µs 变为 43.3 / 42.9 µs。两边输出进度都是 2,799 / 31,880 字节，绘制项和 GPU 实例数量一致。每轮静态侧栏命中 120/120 帧，流式滚动复用 60/60 帧。内存基准的 39 项读数逐项一致。

滚动、侧栏回放、单段排版和历史切换的区间均跨过零，未测出稳定变化。此前还在 `90610135` 上将滚动和侧栏两项单独跑了 60 对，每轮采样 1,200 帧。滚动 p50 为 38.8 → 38.9 µs，回放为 44.5 → 44.9 µs，回放命中 1,200/1,200 帧，配对差值的 95% 区间为 [−0.2, +0.4] 和 [−0.4, +0.7] µs。

### 发布说明

此处的接入条件是完整绘制路径耗时和跨帧内存用量。以下两表按相同的八组输入排列，便于区分准备文档和绘制界面的成本。

旧版持有完整内容模型，新版持有显示数据。下表仅测构建与销毁，单位为微秒。新版分别测试了临时内存复用和每次释放，常驻字节数在释放临时内存后记录。

| 样本 | 原始解析 | 复用临时内存 | 释放临时内存 | 常驻字节数变化 |
| --- | ---: | ---: | ---: | ---: |
| 中英文混排 1,808 B | 9.258 | 7.515 | 7.443 | 14,393 → 8,400 |
| 短文 79 B | 0.752 | 0.557 | 0.552 | 886 → 423 |
| 含引用链接 290 B | 3.343 | 3.146 | 3.13 | 3,189 → 1,530 |
| 长段落 6,048 B | 18.899 | 12.484 | 12.464 | 9,552 → 6,184 |
| 围栏代码 6,057 B | 1.563 | 2.059 | 2.051 | 9,405 → 6,193 |
| 120 项列表 840 B | 7.671 | 10.651 | 11.86 | 21,996 → 9,544 |
| 密集链接 2,496 B | 19.177 | 9.57 | 18.837 | 12,384 → 11,848 |
| 长文档 12,656 B | 51.036 | 63.482 | 87.595 | 91,081 → 58,800 |

只测文档构建时，代码块、密集列表和长文档耗时增加，主要涉及额外的显示行和样式转换。这套实现仅供静态面板复用。流式聊天和只需要解析结果的调用仍使用内容包。

下表包含解析、布局和绘制指令生成。预热 5 轮后，每轮测 150 对首绘和重绘，首绘清除文档缓存，保留字体和布局缓存。Windows 取上述 80 轮，Linux 在 WSL2 下单独交替运行 48 轮。每格为对照 → 接入后的中位数，单位为微秒。

清缓存列另测 48 对。两边都只跑 `benchReleaseNotes`，每次将 `state.release_document` 置空后、进入下一帧前，依次调用 `ctx.releaseFrameArenas()` 和 `ctx.text.trimShapeCache()`。这会释放帧内存、清空布局与整形缓存。计时从绘制面板开始，不包括清理本身或进程启动。

| 样本 | Windows 清缓存 | Windows 首绘 | Windows 重绘 | Linux 首绘 | Linux 重绘 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 中英文混排 | 58.85 → 53.3 | 17.6 → 12.8 | 9.2 → 5.2 | 16.475 → 13.06 | 8.885 → 5.62 |
| 短文 | 16.85 → 16.1 | 2.2 → 1.8 | 1.5 → 1.1 | 2.01 → 1.75 | 1.43 → 1.13 |
| 含引用链接 | 53.3 → 51.1 | 7 → 5.6 | 3.9 → 2.5 | 6.56 → 5.72 | 3.835 → 2.71 |
| 长段落 | 2506.25 → 2381.4 | 142.05 → 30 | 122.5 → 18.1 | 47.415 → 29.77 | 28.075 → 16.845 |
| 围栏代码 | 2984.05 → 2862.55 | 174.5 → 66.1 | 173 → 63.85 | 82.81 → 74.21 | 81.09 → 71.025 |
| 120 项列表 | 20.7 → 19.9 | 18.4 → 16.7 | 10.8 → 6 | 16.51 → 16.305 | 9.735 → 6.385 |
| 密集链接 | 288.6 → 254.3 | 38.95 → 31.4 | 23.2 → 22.1 | 35.77 → 31.005 | 23.12 → 21.835 |
| 长文档 | 143.95 → 132.75 | 95.9 → 85.8 | 45.55 → 23.6 | 91.56 → 85.255 | 44.055 → 26.01 |

两端各自的八组样本在切换前后的绘制项数与内容高度均一致。混合样本在两端都是 112 项、1,807 DIP。长段落的换行受平台字体影响，跨系统不直接比较高度。测试还核对了中、英、阿拉伯文单行在 1、1.25、2 倍缩放下的字形与绘制指令。

### 桌面行为

Linux 另用独立会话总线与模拟的 StatusNotifierWatcher 检查注册、中英文菜单、图标、激活、退出、宿主失联与重新注册。预热后多轮读取菜单布局，每次调用约从 203 µs 降至 183 µs，空闲采样期间 CPU 计数未增长。Windows 通过原生对话框验证取消目录选择和多选中英文文件。macOS 通过发布流水线进行原生编译和自动化测试。上述本地性能数据不覆盖 macOS、所有图形驱动或全部 Linux 桌面环境。

## 升级时复核

- 同步 GUI、两个包的清单以及 [Nix 归档校验值](../packaging/nix/kephal.nix)。先独立构建两个包，再构建完整 GUI。
- [核心包构建](../kits/kephal-core/build.zig) 和 [GUI 构建](../gui/build.zig) 共享同一个 ZUI 类型和 Kit 的 Unicode 模块。升级时核对 Kit 内部的 Unicode 表、`kit_options`、`window.zig` 绑定、对话框的同步回调与路径生命周期。
- 检查托盘宿主与 D-Bus 注册字段、Vulkan 目标、颜色及矩形布局。复测换行、链接、选区、超长滚动、编辑失败恢复和静止停帧。再用同一负载重跑上述对照，确认性能与行为后扩大接入范围。
