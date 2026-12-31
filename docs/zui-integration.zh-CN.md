# ZUI 接入范围与 Kephal 独立包

适用于 [Zig 版本锁](../.zigversion)、[ZUI 0.1.7](https://github.com/bintis/zui/releases/tag/v0.1.7) 和 [ZUI Kit 0.1.4](https://github.com/bintis/zui-kit/releases/tag/v0.1.4)。以下结论以 [GUI 清单](../gui/build.zig.zon) 锁定的发布包和实际调用点为准。

**可以交给上游的部分包括矩形运算、动效采样、Unicode 数据和分段、跨块选择、弹窗定位，以及部分系统和 Vulkan 接口。** 新控件可以直接使用这些能力。流式文档、编辑事务和滚动锚点放在独立包里。平台窗口、渲染和应用状态仍由 GUI 协调。

## 已接入的能力

| 能力 | 上游承担的工作 | Kephal 保留的行为和代码入口 |
| --- | --- | --- |
| 矩形与颜色 | 本次接入 `zui.Rect.overlap`、`join` 和 `zui.Color`，删除选区的重复包围盒计算 | [geometry.zig](../kits/kephal-core/src/geometry.zig) 处理空矩形、半开命中边界和 DIP。[主题](../gui/src/ui/theme.zig) 决定颜色与透明度。GPU 的整数裁剪框和绘制 ABI 保持原样 |
| 弹簧与缓动 | 本次用 `zui.sample` 计算弹簧位置、速度和常规三次贝塞尔曲线，主题切换共用这个入口 | [motion.zig](../kits/kephal-core/src/motion.zig) 换算秒和毫秒，保留每个动画的停止精度、反向速度、端点和退化曲线的解析解。帧调度、静止停帧及减少动态效果由宿主控制 |
| Unicode 数据 | 本次用 `nextScalar`、`isWhitespace`、`lowercase` 替代图标名称的解码器、空白表和小写表，编辑器也复用空白判断 | [icon_names.zig](../gui/src/rich/icon_names.zig) 保留简单小写规则 `İ → i`、非法字节替换和已规范化字符串的零拷贝。迁移时核对了 1,488 个非恒等映射和 25 个空白字符 |
| 文本边界与排版 | 已使用 Kit 的 `graphemes`、`wordBounds`、`line.next`、`bidi.levels` 和 `displayWidth` | [编辑器](../kits/kephal-core/src/editor_core.zig) 保留 UTF-8 字节偏移、预编辑和补全边界。[文本排版](../gui/src/ui/text.zig) 和 [行内布局](../gui/src/views/workbench/inline_flow.zig) 负责测量、字体回退与绘制 |
| 跨块选择 | 已使用 Kit 的 `Selection` 管理锚点、拖选、按词选择、块范围和复制。本次将适配移入核心包 | [selection.zig](../kits/kephal-core/src/selection.zig) 将稳定 ID 关联到块，保存上帧选区、处理离屏块，在流式替换后校准偏移。宿主提供命中和选区矩形回调 |
| 弹窗定位 | 已使用 Kit 的 `placePopover` 做翻转和视口约束。本次统一到 [popover.zig](../kits/kephal-core/src/popover.zig) | 模型选择器、输入框和通用浮层传入锚点、期望尺寸、优先方向与间距，负责各自的交互和动画 |
| 系统外观与 COM | 已使用 Kit 的 `Appearance`，Windows、Linux 复用外观检测。Windows DirectWrite 复用 COM 调用和释放工具 | [平台层](../gui/src/platform/mod.zig) 保留 macOS 外观读取、系统事件与窗口生命周期。[DirectWrite](../gui/src/platform/directwrite.zig) 管理字体资源 |
| 窗口表面与 Vulkan | 三端都接收 `zui.Surface`。Linux 有窗口时用 `zui.Canvas.open` 获取 Vulkan 目标和设备 | [vk_ext.zig](../gui/src/gpu/vk_ext.zig) 仍负责无窗口目标、额外 Vulkan 入口和队列检查。Windows 的 D3D11 与 macOS 的 Core Animation 由原生后端绘制 |

### 升级时需检查的接口

- [ZUI 根模块](https://github.com/bintis/zui/blob/v0.1.7/src/root.zig) 导出 `Rect`、`Color`、`sample` 和 `Canvas`。当前 [弹簧采样](https://github.com/bintis/zui/blob/v0.1.7/src/motion.zig) 的最大静止速度阈值为 2。核心包按 `2 / epsilon` 同时缩放位移和速度，防止小位移提前结束。升级时运行小位移、反向、分帧和最终静止测试。
- [ZUI Kit 根模块](https://github.com/bintis/zui-kit/blob/v0.1.4/src/root.zig) 提供的 `unicode` 可作为独立 Zig 模块引入。选择和弹窗通过 [核心包构建脚本](../kits/kephal-core/build.zig) 按发布包内的文件路径加载，统一绑定到同一个 `zui.Rect`。外观和 COM 由 [GUI 构建脚本](../gui/build.zig) 接入。这些路径及 `vk_ext` 读取的目标字段可能随上游调整，升级时需要复核。
- GUI 与两个包各自锁定所需依赖，保证拿出单个包也能构建。升级时同步清单中的 URL、包哈希和 [Nix 依赖](../packaging/nix/kephal.nix) 的归档校验值。

## 还可以交给上游的部分

| 优先级与候选项 | 适用范围 | 可移除现有实现的条件 |
| --- | --- | --- |
| 优先试用 `unicode.lower`、`allWords` | 新增的多词过滤和大小写无关排序，行内 Diff 已使用 `lower` | 用中文、组合字符和大小写混排检查命中范围与排序。协议键、路径和供应商 ID 各有匹配规则，分别验证 |
| 优先试用 Kit `dialog`、`tray` | 新窗口中的普通文件选择或托盘菜单 | 验证三端窗口归属、取消、回调线程和退出时的资源释放。保留系统通知与激活路由 |
| 局部试用 `widgets`、`overlays`、`charts` | 独立的小型控件或静态图表 | 先验证 Kit 的 `Node`、`Paint` 能接入现有布局、命中和绘制列表，并通过七种主题、明暗模式和辅助功能测试 |
| 局部试用 `markdown.parse`、`buildView` | 一次性只读预览 | 用相同文档对照链接、表格、代码块、文本范围与复制内容。聊天仍需 `Document.feed` 处理未闭合代码块和分段到达的 UTF-8 |
| 单独评估 `HeightCache`、`History` | 简单定高列表、短文本输入框 | Kit 的高度值是 `f32`，累计索引为 `f64`。主时间线需要验证长列表小数偏移、顶部插入锚点、贴底和重测。编辑器需要验证输入法提交失败后的撤销与重做 |

## Kephal 自研包

| 包 | 对外提供 | 宿主接入 |
| --- | --- | --- |
| [kephal-core](../kits/kephal-core/src/mod.zig) | `geometry`、`layout`、`virtual_list`、`editor_core`、`motion`、`profiler`、`selection`、`popover` | GUI 按 `core` 导入，传入同一个 ZUI 实例。宿主提供测量函数、输入事件、帧时间与绘制 |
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
app.addImport("core", @import("kephal_core").addModule(b, "core", core_pkg, zui, kit));
```

## 继续留在 GUI 的能力

- 平台层维护 AppKit、Win32、Wayland、输入法桥接和窗口事件。保留 macOS 的 CALayer、IOSurface 与滚动复用，Windows 的 D3D11 局部呈现，以及三端共用的 [绘制 ABI](../gui/src/gpu/draw_types.zig)。
- Atelier 的静态玻璃、局部实时模糊、脏区、滚动缓存和静止 0 FPS 由 GUI 控制。采用上游 `Scene`、`Atlas` 或玻璃效果前，需要分别验证各平台的像素输出、帧时间、显存和静止行为，参见 [设计规范](../design.md)。
- 图标和品牌资源、SVG 和图像解码、浏览器共享内存、终端 VT、会话切换、IPC 与权限审批依赖宿主资源或业务状态。保持在原来的模块边界内。

## 验证

使用仓库锁定的 Zig，在仓库根目录运行 `make test-kits`，或分别进入两个包目录运行 `zig build test --summary all`。初次构建会按清单下载依赖。使用 Makefile 还需安装 Make 和 Bash。

GUI 中 `zig build test-core` 覆盖核心包，`zig build test-content` 单独验证内容包，`zig build test-rich` 同时验证内容包与图像、终端适配。运行 GUI 测试时沿用 [平台构建说明](../AGENTS.md) 中的字体库与守护进程配置。修改渲染入口时再运行原生 GPU 冒烟测试。
