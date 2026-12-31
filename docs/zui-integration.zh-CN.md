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
| 静态 Markdown | Kit `markdown.parse` 和 `markdown.view.inlinesToSpans` | [发布说明](../gui/src/views/settings/release_notes.zig) 一次解析后只保留[显示行、文本样式和链接](../gui/src/ui/static_markdown.zig)，按当前主题绘制。遇到引用链接、裸 URL、实体、图片、带标题或嵌套括号的链接、转义符、跨行代码、易混淆的强调符或对空格敏感的语法时直接走内容包，避免两次解析。两条路径分别保留一份原文，未变换的文本和链接都指向这份副本。仅允许打开 HTTP(S) 链接 |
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
| 字形命中和选区坐标 | Kit `rich.Layout.byteOffsetAt` 用 [`displayWidth` 列数](https://github.com/bintis/zui-kit/blob/v0.1.4/src/text/rich.zig#L269-L303) 估计片段内的光标位置。比例字体中的 `i` 和 `W` 同占一列，像素宽度却不同。[文本引擎](../gui/src/ui/text.zig) 继续用 Kit 划分字素、计算换行和双向层级，用排版后的字形位置处理连字、双向文本和鼠标命中 |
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

性能数据包含三组 Windows 构建。主分支 `d5c995ce` 使用 Zig 0.17.1 和 ZUI 0.1.2。迁移基线 `53e2d50c` 已切换到仓库固定的 Zig 0.18 开发版，更新了依赖并拆分包。接入版 `4ecb3786` 加入后续的能力迁移与优化。三组均为 ReleaseFast，发布说明使用相同的[输入](../gui/src/bench_notes.zig)。比较后两组可以隔离接入和优化的影响。首尾两组反映完整升级。本机数据会受驱动、字体与 CPU 频率影响。

```bash
make test-kits
(cd gui && zig build test-notes)
(cd gui && zig build kit-bench -Doptimize=ReleaseFast)
# 下面两项需要按 README 配置本机 GUI 构建依赖
(cd gui && zig build perf-bench -Doptimize=ReleaseFast)
(cd gui && zig build memory-bench -Doptimize=ReleaseFast)
# 离屏 GPU 测试逐个执行，避免多个进程同时争用显卡
(cd gui && zig build memory-gpu -Doptimize=ReleaseFast)
(cd gui && zig build memory-stream -Doptimize=ReleaseFast)
(cd gui && zig build memory-soak -Doptimize=ReleaseFast)
```

复测时，分别检出上述版本，使用对应的 Zig。Windows 的分段计时使用系统计数器频率，整帧计时使用 Zig 单调时钟。前两版需要补齐以下测试入口，业务代码和渲染实现保持原样。

1. 按 `8ff9637e` 在 `gui/src/platform/{mod,win32}.zig` 加入 `tickFrequency`，并在 `gui/src/ui/widget_context.zig` 无窗口计时分支使用它。
2. 复制接入版的 `gui/src/perf_bench.zig` 和 `gui/src/bench_notes.zig`。给 `perf-bench` 的导入列表补上 `settings`，在 `gui/src/views/settings/mod.zig` 导出 `pub const release_notes = @import("release_notes.zig");`。
3. 对齐字体、构建参数和预热次数。原有 `memory-bench` 无需替换。

`test-notes` 在无窗口环境下验证[发布说明](../gui/src/ui/static_markdown.zig)的链接、代码、空格、转义与内存生命周期。Linux 和 macOS CI 都运行这组测试。

[kit-bench](../gui/src/kit_bench.zig) 也可以无窗口运行。它在计时区间外逐一校验 50,012 个定高区间的首尾边界和每个标题的匹配结果，另检查输入的最终文本与文档原文。CI 检查结果正确性并记录耗时，不用共享机器上的绝对时间判定成败。

### 计算和分配

Windows x64、Ryzen 7 9800X3D。单项基准每次取 13 个批次的中位数。`kit-bench` 再取 13 次运行的中位数。曲线、图标和命令评分的对照代码取自 `d5c995ce`。定高列表的旧实现取自拆包基线。搜索仅比较语义相同的单词匹配，未把新增的乱序多词搜索算作等价加速。

| 操作 | 原实现 | 当前实现 |
| --- | ---: | ---: |
| 10 万行定高列表，设滚动偏移并查窗口 | 178.65 ns | 10.16 ns |
| 命令面板匹配 | 60.45 ns | 19.18 ns |
| 三次贝塞尔缓出 | 237.12 ns | 60.76 ns |
| 图标名小写，ASCII / 多语言 | 14.32 / 51.30 ns | 7.71 / 49.72 ns |
| 过滤 `zig` / `渲染`，查询已准备好 | 21.41 / 21.95 ns | 15.99 / 4.47 ns |

### 绘制与交互

[perf-bench](../gui/src/perf_bench.zig) 和 [memory-bench](../gui/src/memory_bench.zig) 在 Windows x64、D3D11、RTX 5070 上分别运行 84 轮耗时和 18 轮内存测试。每轮运行三个版本，每六轮覆盖全部六种执行顺序。先取各轮 p50，再对轮次取中位数。列表列出每轮平均查询时间的中位数。

最后两列是配对耗时差中位数的 95% 区间，每项有放回重采样 3,000 次，负数表示耗时减少。接入差值以迁移基线为对照，整体差值以主分支为对照。每行的时间单位同时适用于五列。

| 项目 | 主分支 | 迁移基线 | 接入版 | 接入差值区间 | 整体差值区间 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 20 万行编辑器，行首输入与读取，µs | 0.2 | 0.2 | 0.1 | [0, 0] | [−0.1, −0.1] |
| 10 万行变高列表查询，ns | 166 | 168 | 156 | [−14, −11] | [−11.5, −10] |
| 400 行代码块流式更新，µs | 48.5 | 50.6 | 39.5 | [−11.35, −11.15] | [−9.4, −9] |
| 300 块 Markdown 暖缓存滚动，µs | 80.5 | 83.7 | 73.1 | [−11.2, −10] | [−7.65, −6.95] |
| 100 文件 Diff 的可见区域绘制，µs | 29.7 | 31.5 | 22.7 | [−8.8, −8.5] | [−7.1, −6.9] |
| 静态侧栏回放，µs | 47.85 | 48.3 | 47.05 | [−1.7, +0.55] | [−1.8, −0.05] |
| 6 KiB 单段连续流式排版与绘制，µs | 294.35 | 304.1 | 289.4 | [−14.6, −10] | [−6.7, −1.1] |
| 31 KiB 流式节奏计算，µs | 8.9 | 8.8 | 2.7 | [−6.2, −6.1] | [−6.3, −6.2] |
| 31 KiB 重度流式，默认效果整帧 CPU，µs | 443.85 | 444.5 | 427.3 | [−23.9, −12.7] | [−25.1, −12.9] |
| 31 KiB 重度流式，像素轨迹整帧 CPU，µs | 437.15 | 438.8 | 416.15 | [−26.5, −17.9] | [−26.1, −14.85] |
| 默认效果 GPU 渲染，µs | 43.3 | 43.35 | 43.4 | [−0.1, +0.1] | [−0.1, +0.1] |
| 像素轨迹 GPU 渲染，µs | 42.9 | 42.9 | 42.9 | [−0.05, +0.1] | [0, +0.1] |
| 3 万条历史记录切换，ms | 9.2735 | 9.395 | 9.2575 | [−0.1765, +0.015] | [−0.191, +0.237] |

[场景队列](../gui/src/ui/scene.zig) 直接在目标槽位初始化绘制项，避免为每个字形复制整个临时结构。复用队列时会重置所有字段，测试覆盖了从带裁剪的蒙版字形切换到无裁剪的彩色字形。

按表中版本顺序，默认效果与像素轨迹的对话区 CPU 中位数分别为 136.7 → 136.8 → 121.2 和 131.3 → 136.4 → 115.3 µs。整帧 CPU 的 p95 分别为 755 → 761 → 720.85 和 681.15 → 683.65 → 646.25 µs。场景编译中位数分别为 20.9 → 20.65 → 20.55 和 20.7 → 20.4 → 20.2 µs。两种效果的 GPU 渲染和提交阶段配对区间都包含零。6 KiB 长段落的 p95 为 409.6 → 426 → 413.6 µs，接入版与主分支的配对差值区间为 [−6.4, +6.7] µs。编辑器单次读数接近计时分辨率，不能据此推算加速倍数。

三个版本都显示了 2,799 / 31,880 字节，绘制项和 GPU 实例计数一致。每轮静态侧栏命中 120/120 帧，流式滚动复用 60/60 帧。对比迁移基线，接入后的 39 项内存读数逐项相同。对比主分支，31 项相同，8 项各少 16 字节。各项是独立的采样点，不能相加。

### Windows 离屏渲染内存

使用同一组 ReleaseFast 构建，分别运行 GUI 的 `memory-gpu`、`memory-stream` 和 `memory-soak`。三个版本各跑六轮，每轮变换执行顺序。下表单位为 MiB，依次为主分支 → 迁移基线 → 接入版。三者取两位小数后相同时只列一个值。

| 场景 | 进程工作集 | 工作集采样峰值 | 末帧存活分配 | 专用显存 |
| --- | ---: | ---: | ---: | ---: |
| 4K 滚动，97 帧 | 74.60 → 74.48 → 74.59 | 76.14 → 76.29 → 76.07 | 12.58 | 100.98 |
| 工具输出，8,192 次 × 128 KiB | 69.64 → 69.51 → 69.33 | 69.64 → 69.51 → 69.33 | 5.42 | 38.52 |
| 工具输出，51,200 次 × 16 KiB | 70.28 → 69.88 → 70.04 | 70.28 → 69.88 → 70.04 | 5.09 | 38.53 |

4K 滚动每 8 帧记录一次工作集，取 13 次采样的中位数。两项工具输出测试记录最后一次更新后的工作集。存活分配由基准分配器统计，所有进程在结束时均通过分配释放检查。专用显存单独采样，按基准进程 PID 汇总 Windows `Win32_PerfRawData_GPUPerformanceCounters_GPUProcessMemory` 的 `DedicatedUsage`，取各次运行的中位数。三项测试的采样等待间隔依次为 15、180、500 ms。各列最终取六轮中位数，采样峰值可能低于瞬时峰值。三个版本在 4K 滚动六轮里采到的最高专用显存均为 114.73 MiB。

### 发布说明

发布说明只在设置面板创建一次显示模型。下表单独测量解析、构建和销毁，用时以微秒计。原版保存完整的内容模型，新版只保存显示所需数据。常驻字节数在释放临时内存后记录。

| 样本 | 原始解析 | 复用临时内存 | 释放临时内存 | 常驻字节数变化 |
| --- | ---: | ---: | ---: | ---: |
| 中英文混排 1,808 B | 8.753 | 7.831 | 7.782 | 14,393 → 8,400 |
| 短文 79 B | 0.711 | 0.631 | 0.614 | 886 → 423 |
| 含引用链接 290 B | 3.298 | 3.054 | 3.039 | 3,189 → 1,314 |
| 长段落 6,048 B | 19.514 | 12.783 | 12.749 | 9,552 → 6,184 |
| 围栏代码 6,057 B | 1.558 | 1.81 | 1.806 | 9,405 → 6,193 |
| 120 项列表 840 B | 7.6 | 10.646 | 11.415 | 21,996 → 9,544 |
| 密集链接 2,496 B | 13.869 | 10.195 | 21.762 | 12,384 → 11,818 |
| 长文档 12,656 B | 50.623 | 65.261 | 92.253 | 91,081 → 58,800 |

单独准备文档时，围栏代码、密集列表和长文档的样式与显示行转换会增加耗时。密集链接在每次释放临时内存时也更慢。流式聊天、源码预览和只需要解析结果的调用继续使用内容包。

下表包含解析、布局与绘制指令生成。预热 5 轮后，每轮测 150 对首绘和重绘，首绘清除文档缓存，保留字体和布局缓存。Windows 取上述 84 轮，Linux 在 WSL2 下交替运行 48 轮。表格统一比较迁移基线和接入版，单位为微秒。

Windows 清缓存列另测 48 对。仅运行 `benchReleaseNotes`，每次将 `state.release_document` 置空后、进入下一帧前，依次调用 `ctx.releaseFrameArenas()` 和 `ctx.text.trimShapeCache()`。这会释放帧内存、清空布局与整形缓存。计时从绘制面板开始，不包括清理本身或进程启动。

| 样本 | Windows 清缓存 | Windows 首绘 | Windows 重绘 | Linux 首绘 | Linux 重绘 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 中英文混排 | 58.35 → 53.3 | 17.6 → 12.7 | 9.2 → 4.9 | 16.5 → 12.855 | 8.895 → 5.38 |
| 短文 | 16.7 → 15.8 | 2.2 → 1.7 | 1.5 → 1 | 2.01 → 1.67 | 1.43 → 0.98 |
| 含引用链接 | 52.7 → 50.7 | 7 → 5.2 | 3.9 → 2.2 | 6.565 → 5.285 | 3.83 → 2.37 |
| 长段落 | 2489.65 → 2376.6 | 141.5 → 26 | 122.15 → 13.3 | 47.53 → 27.335 | 28.215 → 13.38 |
| 围栏代码 | 3000.4 → 2838.55 | 172.65 → 54.1 | 170.9 → 52.1 | 84.12 → 62.24 | 81.99 → 59.99 |
| 120 项列表 | 20.7 → 19.9 | 18.4 → 16.7 | 10.8 → 5.7 | 16.58 → 16.52 | 9.785 → 6.3 |
| 密集链接 | 292.25 → 251.1 | 38.9 → 27.9 | 23.1 → 17.8 | 35.9 → 28.46 | 23.185 → 18.43 |
| 长文档 | 146.15 → 134.4 | 96 → 88.7 | 45.6 → 23.65 | 91.79 → 84.495 | 44.08 → 26.31 |

八组样本的绘制项数和内容高度在同一系统内一致。混合样本在两端都是 112 项、1,807 DIP。长段落受字体影响，不跨系统比较高度。另核对了中、英、阿拉伯文单行在 1、1.25、2 倍缩放下的字形与绘制指令。

在独立的 Windows 验证构建中，从流式代码、Markdown 滚动、连续长段和八组发布说明抽取 23 帧。三个版本的高度位值、按绘制顺序计算的图元、裁剪和边界校验值逐帧相同。引用链接样本的高度是 258.25 DIP，两个 Zig 版本在只打印一位小数时分别显示为 258.3 和 258.2。

### 桌面行为

Linux 另用独立会话总线与模拟的 StatusNotifierWatcher 检查注册、中英文菜单、图标、激活、退出、宿主失联与重新注册。预热后多轮读取菜单布局，每次调用约从 203 µs 降至 183 µs，空闲采样期间 CPU 计数未增长。Windows 通过原生对话框验证取消目录选择和多选中英文文件。macOS 通过发布流水线进行原生编译和自动化测试。上述本地性能数据不覆盖 macOS、所有图形驱动或全部 Linux 桌面环境。

macOS 的桌面内存可用 [CI 的 `run_macos_memory_benchmark` 选项](../.github/workflows/ci.yml) 单独复测。它在同一台 ARM64 运行器上使用各自的 Zig 编译主分支与待测分支，先跑离屏工作台，再用两个隔离的 ReleaseSafe 窗口各回放 8,192 次更新。比较时使用 [`physical_footprint` 的末 12 次采样中位数](gui-memory.md)，不要和 Windows 的工作集直接换算。

## 升级时复核

- 同步 GUI、两个包的清单以及 [Nix 归档校验值](../packaging/nix/kephal.nix)。先独立构建两个包，再构建完整 GUI。
- [核心包构建](../kits/kephal-core/build.zig) 和 [GUI 构建](../gui/build.zig) 共享同一个 ZUI 类型和 Kit 的 Unicode 模块。升级时核对 Kit 内部的 Unicode 表、`kit_options`、`window.zig` 绑定、对话框的同步回调与路径生命周期。
- 检查托盘宿主与 D-Bus 注册字段、Vulkan 目标、颜色及矩形布局。复测换行、链接、选区、超长滚动、编辑失败恢复和静止停帧。再用同一负载重跑上述对照，确认性能与行为后扩大接入范围。
