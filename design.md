# Kephal UI 设计语言与工程规范（Design System & Requirements）

> **适用范围**：Kephal 原生桌面多 Agent 开发工作台（基于 Zig 0.17.1 + `zui` GPU UI 库 + 项目自研 Vulkan 渲染后端 `gui/src/gpu/` + `gui/src/rich/kubai.zig` 双色线框图标库）。
> **定位**：本文档是 `gui/src/`（`ui/`、`views/`、`core/`、`rich/`、`gpu/`）全部视觉设计语言、空间布局、色彩令牌、光学玻璃材质、动效连续性、无障碍交互及 GPU 渲染性能红线的唯一权威规范（Single Source of Truth）。所有新界面、组件重构与视觉修复必须严格遵循本规范。

---

## 1. 总览与核心设计哲学

Kephal 的界面定位为 **Atelier 悬浮岛屿工作台（Atelier Floating Island Workbench）**——一种融合建筑级几何秩序、物理光学玻璃质感（Liquid Glass）与原生桌面高帧率响应的现代 AI 工程 IDE 体验。

### 五大核心设计原则

1. **悬浮岛屿与统一壳层（Unified Atelier Shell）**
   - 无论切换何种主题（FireFly / Nebula Glass / Graphite）或明暗模式，全局始终共享同一套三区悬浮岛屿几何结构（顶部命令胶囊 + 左侧磁吸折叠侧栏 + 中央悬浮主舞台及按需浮现的右侧工作区/子 Agent 岛屿），**绝不为不同主题维护割裂的布局骨架**。
   - 所有主容器之间保持严格对称的 **`10 DIP`** 呼吸通道，通过底层环境画布/壁纸透出的连续光影建立空间层级，而非沉重的实心边框堆砌。
2. **光影玻璃与克制通透（Calibrated Optical Glass）**
   - 玻璃质感不是简单的半透明或重度模糊，而是由 **玻璃通透度（Glass Transparency）**、**壁纸模糊度（Wallpaper Blur）**、**前景文字清晰度（Text Clarity）** 三条严格正交的光学轴共同精密调控。
   - 前景文字依靠墨色深度与对比度校准自然立于画布之上，**禁止给文字叠加生硬的描边、阴影光晕或廉价底托块**。
3. **像素级空间防卫（Pixel-Floored Responsiveness）**
   - 任何窗口缩放、分屏拖拽或中英双语切换都不得挤压、裁切或省略核心交互控件（尤其是底部 Composer 工具栏与会话子顶栏）。
   - 当宽度不足以同时容纳多栏时，遵循清晰的降级阶梯：**侧栏磁吸折叠为 48px 图标轨 → 右侧面板自动降级为浮层抽屉 → 极窄视口切入紧凑单栏壳层**。
4. **桌面级连续动效与克制反馈（Desktop Continuity）**
   - 桌面端所有过渡时长严格压缩至移动端的 **~2/3（180–280ms）**，键盘触发比鼠标点击再缩短 **25%–30%**。
   - 同屏元素状态切换追求物理连续性（共享弹性选中胶囊、滑移高亮、径向明暗切换波纹），而**窗口缩放与明暗切换时的静态前景控件立即切变，不做多余插值抖动**。
5. **静息 0 FPS 与原生 GPU 性能红线（0 FPS at Rest & Zero-Waste GPU）**
   - **空闲态严格 0 FPS**：无运行中任务、无输入动画、无悬浮交互时，禁止任何后台定时器或无效重绘。
   - 视觉品质不得以牺牲 GPU 功耗为代价：静态壳层采用零 TBDR Render-Pass 拆分的光学透光丝绒玻璃；全屏明暗波纹采用单 Pass GPU 着色器 + 显式设备像素缓存，杜绝 CPU 逐帧光栅化与隐形全屏重绘。

---

## 2. 空间布局与响应式架构

### 2.1 三区悬浮壳层几何（`gui/src/desktop/desktop.zig`, `gui/src/views/workbench/mod.zig`, `gui/src/views/workbench/titlebar.zig`, `gui/src/views/workbench/sidebar.zig`）

```text
┌────────────────────────────────────────────────────────────────────────────┐
│  10px 外边距（macOS 与交通灯中心光学对齐）                                     │
│  ┌──────────────────────────────────────────────────────────────────────┐  │
│  │ Zone 1: 顶部悬浮命令胶囊 (H=40, R=14)                                   │  │
│  └──────────────────────────────────────────────────────────────────────┘  │
│  10px 通道                                                                  │
│  ┌──────────────┐ 10px ┌───────────────────────────────┐ 10px ┌─────────┐  │
│  │ Zone 2:      │ 拖拽 │ Zone 3A:                      │ 拖拽 │ Zone 3B │  │
│  │ 左侧悬浮侧栏  │ 通道 │ 中央主舞台岛屿 (R=14)          │ 通道 │ 右侧岛屿 │  │
│  │ W=216..380   │      │  ├─ 40px 均质玻璃会话子顶栏     │      │ Workspace│  │
│  │ (默认 264)   │      │  ├─ 对话时间线 / 看板 / DAG     │      │ / Subagent│  │
│  │ 磁吸折叠 →   │      │  ├─ 悬浮 Composer 输入坞        │      │ (按需停靠 │  │
│  │ 48px 图标轨   │      │  └─ 可折叠底部终端抽屉          │      │  或抽屉)  │  │
│  └──────────────┘      └───────────────────────────────┘      └─────────┘  │
│  10px 外边距                                                                │
└────────────────────────────────────────────────────────────────────────────┘
```

### 2.2 核心尺寸与保护下限常量表

> 下表的常量标识与「所属文件」沿用已移除的 Go/MyGo 实现。纯 Zig 实现中这些下限的归属为：窗口最小尺寸在 `gui/src/main.zig` 与 `gui/src/platform/`（win32 / linux 均为 `740 × 560`）；顶栏高度 `40` 与 `10px` 边距在 `gui/src/views/workbench/titlebar.zig`；侧栏 `48 / 216 / 264 / 380`、磁吸阈值 `148`、展开阈值 `108` 在 `gui/src/views/workbench/sidebar.zig`（紧凑判定已改为 `r.w < 590`）；主舞台与右侧面板的让渡在 `gui/src/views/workbench/mod.zig`。其余数值尚未在 Zig 实现中复测。

| 常量标识 | 数值（DIP） | 所属文件（Go/MyGo 时期） | 设计语义与硬性约束 |
| --- | --- | --- | --- |
| `windowMinW` / `windowMinH` | `740` / `560` | `window_size.go` | 窗口硬性最小尺寸；740px 宽时可完整呈现 `48px 图标轨 + 30px 通道 + 662px 主舞台` |
| `fallbackDefaultW` / `H` | `1600` / `1020` | `window_size.go` | 自适应默认窗口回退尺寸（运行时按屏幕工作区自适应缩放） |
| `atelierCompactShellThreshold` | `660` | `window_size.go` | 低于 660px 时降级为单栏紧凑标签页壳层 |
| 顶栏胶囊高度 / 外边距 | `H=40` / `margin=10` | `spring_layout.go` | 左右及顶底与主内容区保持严格 `10px` 对称留白 |
| `atelierBodyChromeWidth` | `30` | `window_size.go` | 主体区水平骨架开销：`10px 左边距 + 10px 右边距 + 10px 侧栏拖拽通道` |
| `atelierStageGapWidth` | `10` | `window_size.go` | 中央主舞台与右侧 Workspace / Subagent 岛屿之间的拖拽分割通道 |
| `sidebarDefaultWidth` | `264` | `ui.go` | 展开态左侧栏默认宽度 |
| `sidebarMinWidth` / `MaxWidth` | `216` / `380` | `ui.go` | 展开态左侧栏可调范围（且不超过窗口宽度的 `38%`） |
| `atelierRailWidth` | `48` | `ui.go` | 左侧栏折叠后的极简悬浮图标轨宽度（内含 36px 宽核心操作胶囊） |
| `sidebarSnapThreshold` | `148` | `ui.go` | 拖拽侧栏宽度小于 148px 时磁吸折叠为 48px 图标轨 |
| `sidebarExpandDragMin` | `108` | `ui.go` | 从图标轨向右拖出超过 108px 时展开回侧栏 |
| `minConversationPaneWidth` | `652` | `window_size.go` | **对话主舞台不可突破的最小宽度**，确保中/英双语下 Composer 工具栏与子顶栏零截断 |
| `minWorkspacePaneWidth` | `252` | `window_size.go` | 右侧 Workspace 停靠面板最小宽度 |
| `minSubagentPaneWidth` | `340` | `window_size.go` | 右侧 Subagent 面板最小停靠宽度 |
| `subagentPreferredWidth` | `412` | `window_size.go` | 右侧 Subagent 面板首选宽度（不足时自动转底部抽屉） |
| `minConversationPaneHeight` | `280` | `window_size.go` | 开启底部终端时对话区必须保留的最小高度 |
| `minTerminalPaneHeight` | `150` | `window_size.go` | 底部内嵌终端抽屉最小高度 |
| 对话阅读主道 `chatLane` | `MaxWidth(760)` | `chat.go` | 居中排布的最佳阅读行宽（新建会话英雄页居中卡片 `MaxWidth(660)`） |
| 设置内容阅读主道 | `settingsContentMaxW = 760` | `settings.go` | 设置页表单与卡片最大内容宽度；宽屏阈值 `840` |

### 2.3 响应式让渡与降级阶梯

1. **三栏并行动态让渡（Medium Desktop，如 1160px 笔记本）**：
   - 当用户同时开启展开态侧栏与右侧 Workspace 时，若按默认侧栏宽无法满足 `652 + 252 + 10`，系统优先将左侧栏平滑让渡压缩（最低至 `sidebarMinWidth = 216`），以保住三栏同屏停靠。
2. **侧栏折叠与浮层抽屉（`!canDockExpanded`）**：
   - 当 `winW - 30 - 652 < 216`（即窗口宽度 `< 898px`）时，侧栏自动折叠为 `48px` 图标轨；用户主动点击展开时，以带半透明遮罩的浮层抽屉（宽 `clamp(Sidebar, 216, min(300, winW-120))`）滑出，点击外部或按 `Esc` 收起。
3. **Workspace / Subagent 停靠与抽屉切换**：
   - 当舞台可用宽度 `< 652 + 252 + 10`（`914px`）时，Workspace 切换为覆盖主舞台的右侧液态玻璃抽屉，附带可点击关闭的遮罩层（浅色 `rgba(12,16,28,0.16)` / 深色 `rgba(0,0,0,0.36)`）。
   - Subagent 面板同理，舞台不足以同时容纳左侧主栏 + `340px` 时自动切为底部停靠抽屉。
   - 若舞台激活了原生 WebView（内嵌浏览器），停靠切换时一次性提交布局尺寸（跳过逐帧插值），防止 OS 原生窗口句柄高频重绘抖动。

### 2.4 跨平台窗口标题栏与窗口控制规范（`gui/src/views/workbench/titlebar.zig`, `gui/src/platform/win32.zig`, `gui/src/platform/macos.zig`）

- **macOS 原生红黄绿交通灯对齐**：
  - 窗口配置固定 `TrafficLightPosition: {X: 24, Y: 23}`，对应系统标题栏高度 `bar.Height = 60`。
  - 40px 高悬浮顶栏通过 `padTop = (60 - 40) / 2 = 10px` 与交通灯水平中轴精准重合，上/左/右/下边距达成严格的 **`10px` 四周对称**。
  - 顶栏左侧内容内边距动态避让交通灯：`innerLeftPad = max(14, bar.Left + 12 - 10)`。
- **Windows 自定义 Fluent 同心窗口控制按钮**：
  - 启用 `HideWindowButtons = true`，在悬浮顶栏胶囊最右侧内置自绘最小化 / 最大化（还原）/ 关闭三键，确保按钮绝不溢出胶囊圆角。
  - 按钮尺寸 `32 × 28 DIP`，圆角 `Radius(8)`，距胶囊上/下/右侧边缘精确内缩 `6px`——严格满足同心几何方程：`R_outer(14) - inset(6) = R_inner(8)`。
  - 图标采用 `12×12 viewBox`、`1.15–1.2px` 描边 Fluent 比例矢量 SVG；最大化按钮绑定 `.MaximizeButton()` 以完整保留 Windows 11 原生 Snap Layouts 分屏菜单（模态弹窗覆盖顶栏时禁用 `allowSnap`，防止隐形 `HTMAXBUTTON` 劫持点击）。
  - 左侧以 `1×14px` 竖直细线（`BorderStrong.Alpha(0.36)`）与工作台切换键区隔；关闭按钮悬停红 `#C42B1C`（白前景），按下 `Alpha(0.84)`；失焦窗口前景柔和淡化为 `TextSubtle.Alpha(0.72)`。

---

## 3. 主题体系与色彩令牌（Color Tokens）

Kephal 当前仅保留并精雕 **3 套官方核心主题**（所有历史遗留 preset 均通过 `normalizeThemeName` 自动映射到 `spring-missive`）。每套主题均完整提供 **浅色（Light）** 与 **深色（Dark）** 两套经对比度校准的色板，全部运行于统一 Atelier 壳层（`p.Nebula = true`）。

### 3.1 官方主题目录（`gui/src/ui/theme.zig`）

| 主题 ID | 展示名称（EN / 中文） | 代表色标 | 美学定位与特征 |
| --- | --- | --- | --- |
| `spring-missive`（默认） | **FireFly** / **萤火** | `#24B3A2` | 浅色：温润羊皮纸象牙白 + 32px 淡古金格纹（Stationery Plaid）+ 翡翠青绿主色 + 古铜金辅色；深色：深邃夜幕靛青 + 萤火薄荷绿 + 香槟金 |
| `nebula` | **Nebula Glass** / **星云玻璃** | `#8B5CF6` | 浅色：极光薄雾（薰衣草紫 → 冰蓝渐变）+ 皇家紫主色 + 冰青辅色；深色：深空星云 + 霓虹紫罗兰 + 电光青 + 玫瑰粉 |
| `graphite`（`p.Mono=true`） | **Graphite** / **石墨** | `#2F2F2F` | 纯粹单色工业美学：浅色阳极氧化银灰 + 深墨碳主按钮；深色曜石黑灰 + 银白主按钮，极低色相干扰，专注代码与长文阅读 |

### 3.2 核心色彩令牌对照表

#### A. FireFly（`spring-missive`，默认）

| 语义令牌 | Light 模式 | Dark 模式 | 用途说明 |
| --- | --- | --- | --- |
| `Canvas` / `Bg2` | `#FCFBF8` / `#F3F1EA` | `#121626` / `#161D32` | 底层画布与次级渐变终点 |
| `PanelOpaque` | `#FAF8F2` | `#181E32` | 不透明浮层 / 高对比度 / 透明降级底色 |
| `Surface` / `SurfaceRaised` | `#F7F5EE` / `#FFFFFF` | `rgba(255,255,255,0.05)` / `0.08` | 卡片、控件默认与抬升表面 |
| `Sidebar` / `RowSelected` | `#F3F1EA` / `#FFFFFF` | `rgba(17,22,37,0.88)` / `rgba(36,143,131,0.12)` | 侧栏底色与当前选中会话行 |
| `Text` / `TextMuted` / `TextSubtle` | `#2B303A` / `#4D5666` / `#586273` | `#E1E1DC` / `#B1BACD` / `#A1ADC4` | 主正文 / 次级信息 / 辅助元数据 |
| `Border` / `BorderSubtle` / `BorderStrong` | `#DFDAD0` / `#ECE8DE` / `#C9C2B3` | `rgba(255,255,255,0.09)` / `0.055` / `rgba(203,178,125,0.18)` | 标准 / 弱化 / 强调边框 |
| `Primary` / `PrimaryFill` / `PrimaryFg` | `#117A6D` / `#25A999` / `#FFFFFF` | `#4AC2B2` / `#248F83` / `#FFFFFF` | 主文字强调 / 实心按钮底色 / 按钮文字 |
| `Accent2` / `Accent2Fill` | `#8B6320` / `#E2C385` | `#CBB27D` / `#BA9F68` | 古金 / 香槟金次级高亮 |
| `Success` / `Warning` / `Danger` / `Info` | `#0F7B5A` / `#94560A` / `#BC3658` / `#4A59C4` | `#4CC39B` / `#DFBA78` / `#DF7690` / `#8391E8` | 全局语义状态色 |
| `MessageSurface` / `MessageBorder` | `#E5FAF5` / `rgba(37,169,153,0.28)` | `rgba(36,143,131,0.14)` / `rgba(74,194,178,0.22)` | 用户消息气泡背景与边框 |
| `CodeBg` / `TerminalBg` / `TerminalFg` | `#FFFFFF` / `#FAF8F2` / `#242A35` | `rgba(11,14,24,0.72)` / `rgba(10,13,22,0.88)` / `#DFE5F2` | 代码块与终端默认配色 |
| `SendGrad` | `#22A494` → `#3CC7B5` | `#1E8C80` → `#34A99B` | 发送主按钮与品牌流光渐变 |

#### B. Nebula Glass（`nebula`）

| 语义令牌 | Light 模式 | Dark 模式 |
| --- | --- | --- |
| `Canvas` / `Bg2` | `#F4F1FF` / `#EEF5FB` | `#110E24` / `#0C1426` |
| `PanelOpaque` | `#F3F2F8` | `rgb(20, 16, 44)` (`#14102C`) |
| `Surface` / `SurfaceRaised` | `rgba(255,255,255,0.72)` / `0.90` | `rgba(255,255,255,0.06)` / `0.09` |
| `Text` / `TextMuted` / `TextSubtle` | `#2A2541` / `#504864` / `#5F5675` | `#E5E1F2` / `#BBB3D4` / `#A59CBF` |
| `Primary` / `PrimaryFill` | `#6D28D9` / `#7C3AED` | `#8B5CF6` / `#8B5CF6` |
| `Accent` / `AccentFill` / `Accent2` | `#0E7490` / `#0891B2` / `#BE185D` | `#22D3EE` / `#22D3EE` / `#F472B6` |
| `Success` / `Warning` / `Danger` / `Info` | `#047857` / `#9A4A06` / `#BE123C` / `#0E7490` | `#34D399` / `#FBBF24` / `#FB7185` / `#22D3EE` |
| `MessageSurface` / `CodeBg` / `TerminalBg` | `rgba(124,58,237,0.22)` / `rgba(34,26,82,0.05)` / `rgba(250,249,255,0.92)` | `rgba(139,92,246,0.28)` / `rgba(8,6,20,0.55)` / `rgba(6,5,16,0.78)` |
| `SendGrad` | `#7C3AED` → `#0891B2` | `#8B5CF6` → `#22D3EE` |

#### C. Graphite（`graphite`，单色工作室风格）

| 语义令牌 | Light 模式 | Dark 模式 |
| --- | --- | --- |
| `Canvas` / `Bg2` | `#F6F7F9` / `#E4E7EC` | `#1E2026` / `#111317` |
| `PanelOpaque` | `#F5F6F9` | `#22252C` |
| `Surface` / `SurfaceRaised` | `#EEF0F4` / `#FFFFFF` | `#24272F` / `#2C2F38` |
| `Text` / `TextMuted` / `TextSubtle` | `#181A1F` / `#383D46` / `#474C56` | `#EFF1F5` / `#B6BCC7` / `#A2A8B5` |
| `Primary` / `PrimaryFill` / `PrimaryFg` | `#1B1D22` / `#23262D` / `#F5F7FA` | `#EFF1F5` / `#E6E9EF` / `#16181D` |
| `Accent` / `AccentFill` / `Accent2` | `#242830` / `#343944` / `#484E58` | `#D8DCE4` / `#BCC2CE` / `#A5ACB8` |
| `Success` / `Warning` / `Danger` / `Info` | `#225F48` / `#6D551F` / `#8B3F3C` / `#344152` | `#6EC6A2` / `#D6B66F` / `#DB8D89` / `#A6B7CC` |
| `CodeBg` / `TerminalBg` / `TerminalFg` | `#F3F5F8` / `#1D1F24` / `#E7EAEF` | `#16181D` / `#13151A` / `#E7EAEF` |
| `SendGrad` | `#202227` → `#333740` | `#383C46` → `#4F5563` |

### 3.3 派生语义表面与 V1 Breathing Trace 状态色

- **语义浅底派生产生公式**：`AccentSurface / SuccessSurface / WarningSurface / DangerSurface / InfoSurface` 统一由 `Canvas.Mix(SemanticColor, mixRatio)` 派生（浅色 `mixRatio = 0.10`，深色 `mixRatio = 0.14`），保证所有徽章和提示条与当前画布色温浑然一体。
- **焦点环色**：`Focus = Accent.Alpha(0.75)`（高对比度模式下自动切为 `p.Text`）。
- **V1 Breathing Trace 状态令牌**（工具执行与 Diff 专用）：

| 主题 | `RunAccent` | `OkText` / `DiffAdd` | `FailAccent` / `DiffDel` | `WaitAccent` | `HighlightBg` |
| --- | --- | --- | --- | --- | --- |
| FireFly Light | `#117A6D` | `#0F7B5A` | `#BC3658` | `#94560A` | `rgba(36,179,162,0.11)` |
| FireFly Dark | `#4AC2B2` | `#4CC39B` | `#DF7690` | `#DFBA78` | `rgba(74,194,178,0.13)` |
| Nebula Light | `#2563EB` | `#047857` | `#BE123C` | `#9A4A06` | `rgba(37,99,235,0.10)` |
| Nebula Dark | `#60A5FA` | `#34D399` | `#F87171` / `#FB7185` | `#FBBF24` | `rgba(96,165,250,0.16)` |
| Graphite Light | `#3B4554` | `#306A4F` | `#944743` | `#765D24` | `rgba(47,47,47,0.09)` |
| Graphite Dark | `#A5B4C8` | `#6FBF9A` | `#D88A86` | `#D4B46A` | `rgba(255,255,255,0.09)` |

- **高对比度覆写（`HighContrast`）**：
  - `Border` 向 `Text` 混合 `40%`，`BorderSubtle` 向 `Text` 混合 `30%`；
  - `TextMuted` 向 `Text` 混合 `35%`，`TextSubtle` 与 `MultiplierText` 向 `Text` 混合 `24%`；
  - `Focus` 直接置为纯 `Text`。

---

## 4. 材质层级、壁纸与三轴光学玻璃引擎（Liquid Glass）

### 4.1 三正交光学调控轴（`gui/src/desktop/wallpapers.zig`, `gui/src/ui/glass.zig`）

用户可以完全独立地调节三条互不干扰的视觉轴：

| 轴名称 | 偏好键与范围 | 默认值 | 核心行为与光学公式 |
| --- | --- | --- | --- |
| **Axis 1：玻璃通透度** | `GlassTransparency` (`0..100%`) | `60%` | `0%` = 100% 实心磨砂（隐藏壁纸、关闭实时模糊）；`60%` = 校准黄金甜点（平衡通透与高可读性）；`100%` = 极清透玻璃（仍保留最低底色蒙版：浅色 `minWash=0.18` / 深色 `minWash=0.24`，且**始终保留主题线性与径向渐变，不退化为灰白无色玻璃**） |
| **Axis 2：壁纸模糊度** | `WallpaperBlur` (`0..100%`) | `25%` | `0%` = 锐利原图无模糊；`100%` = 丝滑 26 DIP 散景柔焦。底层模糊半径 $\sigma_0 = 26 \cdot b^{1.15}$（$b \in [0,1]$），岛屿层等效模糊 $\sigma_1 = 10 \cdot b$ |
| **Axis 3：前景文字清晰度** | `WallpaperTextClarity` (`0..100%`) | `50%` | 仅在开启壁纸且玻璃非不透明时介入，直接加深前景墨色对比度（`enhancePaletteTextClarity`）；**严格禁止使用文字描边、发光或底托块** |

> **数学预折叠高斯模糊法则（Zero-Split Pre-Folded Bokeh）**：
> 两次级联高斯模糊等价于单次高斯模糊 $\sigma_{\text{eff}} = \sqrt{\sigma_0^2 + \sigma_1^2}$。Kephal 将 L0 壁纸模糊与 L1 壳层岛屿模糊在 `ensureBackdropCanvas` 中一次性折叠绘制进设备像素级 `ui.Canvas` 缓存纹理中，使 L1 壳层岛屿本身无需触发耗时的 实时背景重采样模糊（`Radius = 0`），既保留完全一致的物理光学景深，又将每帧渲染耗时压至极低。

### 4.2 四级材质分层（L0 – L3）

| 层级 | 代表区域 | 使用材质构造器 | 光学特征与性能契约 |
| --- | --- | --- | --- |
| **L0 环境基底** | `workbench-backdrop` | 显式设备像素 `ui.Canvas`（`backdropCur` / `backdropOld` 双缓冲） | 主题线性/径向极光渐变 + FireFly 32px 古金格纹（浅色）或用户壁纸（叠加预折叠高斯模糊）。**100% 不透明覆盖全窗** |
| **L1 静态悬浮壳层** | 顶部命令栏、左侧栏、中央主岛屿、右侧 Workspace/Subagent 岛屿、40px 会话子顶栏 | `translucentGlassMaterial` / `wallpaperShellGlassMaterial` / `wallpaperRightIslandMaterial` | **零 TBDR Pass 拆分（`Radius = 0`）**；叠加顶部斜向柔光镜面（`paintGlassOpticalSheen`）与 1px 上缘 Catchlight 高光倒角（`paintLiquidGlassBevel`）；外阴影 + 氛围径向光晕 + 玻璃着色 + 1px 边框全部融合进 `.Cache()`。**子顶栏禁堆叠第二层顶部高光，与主岛顶边浑然一体** |
| **L2 交互悬浮坞与胶囊** | 底部悬浮 Composer 输入坞、顶部任务进度胶囊/拉帘、选中胶囊、滚动到底部胶囊 | Composer：`liquidDockMaterial`；任务进度拉手/拉帘：`liquidPillMaterial` / `liquidDropdownMaterial`；选中态：`paintLiquidActivePill`；回到底部：`translucentGlassMaterial` | Composer 与任务进度条在静止、滚动及 `themeWave` 明暗切换全周期保持实时 `glass.Glass` 折射与磨砂模糊（Composer 依赖 `MinHeight(115)` 锁定下采样 `down=2`/`down=4`），绝不在波纹结束帧切换材质引发二次重绘 |
| **L3 临时浮层与模态** | 下拉菜单、Popover、对话框、命令面板、设置液态玻璃大表（Settings Sheet） | `liquidPopoverMaterial` / `liquidDropdownMaterial` / `liquidDialogMaterial` / `liquidSettingsSheetMaterial` + `modalScrimGlassMaterial` | 高可读性实心感液态玻璃（浅色高光边 `liquidGlassBorder` + 大弥散柔影 `Shadow(0, 28, 84, 0, liquidGlassShadow)`），背景遮罩统一走 `modalScrimGlassMaterial` |

### 4.3 内置与自定义壁纸规范

- **3 套内置艺术壁纸**（程序化矢量/画布渲染，零大体积静态资源）：
  1. `alpine-dusk`（**Alpine Mist / 雪峰暮色**）
  2. `prism-waves`（**Silk Waves / 丝绸光波**）
  3. `celestial-bloom`（**Celestial Field / 星穹光域**）
- **自定义壁纸导入约束**：支持本地常见图片格式，单文件上限 **`32 MB`**，导入解码归一化最大长边 **`2560 px`**，最多保存 **`24`** 张历史自定义壁纸，支持裁剪模式（默认 `ui.Cover`）。
- **视觉一致性硬性禁令**：
  - **禁止在局部宽度的子盒子上使用 `scopedBlurFrostedMaterial`**（例如曾导致 804px 宽处产生明显垂直割裂线的局部模糊框）。跨宽栏位必须统一采用全宽均质透光材质。
  - **禁止在明暗切换（`themeWave`）期间将悬浮栏/输入坞/任务进度栏/弹层降级为实心 `Fallback` 或改切不同材质**，并禁止用临时外层 `atelier-shell-root.Cache()` 遮断实时玻璃对 `workbench-backdrop` 的采样，彻底杜绝波纹结束帧的额外二次渲染与跳变。

---

## 5. 圆角、分割线、滚动条与阴影规范

### 5.1 四级同心圆角阶梯（`gui/src/ui/widgets.zig`, `gui/src/ui/scene.zig`）

| 层级 | 常量名 | 数值（DIP） | 适用组件 |
| --- | --- | --- | --- |
| **L0 壳层与大浮窗** | `radiusShell` | **`14`** | 顶部悬浮命令栏、左右中悬浮岛屿、Settings 面板、完整模型选择器、悬浮 Composer 输入坞 |
| **L1 分组卡片** | `radiusCard` | **`12`** | 设置分组卡片、模型卡片、Provider 主卡片、文件变更摘要卡片、只读任务底栏 |
| **L2 常规交互控件** | `radiusControl` | **`8`** | 按钮、输入框、侧栏导航/会话行、过滤芯片、预览瓦片、Windows 窗口控制键 |
| **L3 微型徽章与图标格** | `radiusBadge` | **`6`** | 24×24 能力徽章格、页脚微型标签、状态小芯片 |
| **全圆胶囊** | `999` / `H/2` | 全圆 | “滚动到底部”胶囊、状态圆点、发送按钮（`Radius(15)` 对应 30×30 正圆）、标签药丸 |

> **同心圆角减 1 法则**：凡外层带 `1px` 边框且圆角为 `radiusShell (14)` 的容器（如主舞台岛屿、右侧岛屿），其内部紧贴边框的 `Clip()` 子容器**必须**内缩 `1px` 并使用 **`Radius(13)`**，彻底消除四角露底锯齿。同理，内部嵌于 40px（`R=14`）顶栏内边距 `6px` 处的 28px 按钮严格使用 `R = 14 - 6 = 8`。

### 5.2 分割线与滚动潜入渐变唇（`spring_layout.go`, `chat.go`）

- **结构性分割线颜色（`sidebarSectionDividerColor`）**：
  - Dark 模式统一 `rgba(255, 255, 255, 0.15)`；
  - Light 模式按主题校准：FireFly `rgba(42, 46, 54, 0.16)`、Nebula `rgba(34, 26, 82, 0.15)`、Graphite `rgba(22, 26, 34, 0.15)`。
- **2px 蚀刻玻璃分割线（`sidebarEtchedDivider`）**：
  - 侧栏固定头部与可滚动会话列表之间采用全宽 `2px` 双线蚀刻缝：上方 `1px` 清晰主线（`sidebarSectionDividerColor`）+ 下方 `1px` 镜面高光/暗刻倒角（浅色 `rgba(255,255,255,0.68)`，深色 `rgba(0,0,0,0.28)`），建立明确但不刺眼的视觉分界。
- **滚动潜入渐变唇（Scroll-Under Lip）**：
  - 当内容区向上滚动（`scrollY > 2`）时，在固定头部正下方渲染无交互拦截（`IgnoreInput(true)`）的向下线性衰减柔影，使列表项柔和“潜入”玻璃顶栏下方而非生硬截断：
    - 侧栏会话列表：`atelier-sb-scroll-lip`，高度 **`6px`**；
    - 对话时间线：`conv-scroll-lip`，高度 **`7px`**（浅色 `rgba(20,26,36,0.045) → 0`，深色 `rgba(0,0,0,0.22) → 0`）。

### 5.3 滚动条几何规范（`theme.go`）

| 属性 | 数值 | 规则要求 |
| --- | --- | --- |
| `ThumbWidth` / `TrackWidth` | `4 DIP` / `8 DIP` | 极简悬浮细条，轨道完全透明（`Track = Transparent`） |
| `Radius` / `MinLength` | `2 DIP` / `28 DIP` | 两端圆润，极长列表仍保证可拖拽抓取长度 |
| `scrollbarGutter` | `12 DIP` | 标准滚动容器右侧必须预留 `12px` 内边距，防止悬浮滑块遮盖控件文字或右侧边框 |
| `scrollbarCompactGutter` | `10 DIP` | 侧栏、窄抽屉、紧凑下拉菜单右侧预留 `10px` |

### 5.4 阴影分层规范

- **顶栏与悬浮岛屿（L1）**：轻柔落地扩散影，例如右侧岛屿 `Shadow(0, 6, 22, 0, RightIslandSh)`，顶栏浅色 `rgba(18,24,34,0.08)`，融合于缓存纹理避免逐帧重复计算。
- **悬浮交互胶囊（L2）**：如回到底部胶囊 `Shadow(0, 5, 16, 0, rgba(15,23,42,0.12) / rgba(0,0,0,0.40))`。
- **大型模态大表（L3）**：如 Settings 面板 `Shadow(0, 28, 84, 0, liquidGlassShadow(p))`，提供明确的纵深悬浮感。

---

## 6. 字体排印、数值排版与图标视觉体系

### 6.1 字体栈与阅读字号（`gui/src/ui/font_catalog.zig`, `gui/src/ui/text.zig`）

- **界面字体**默认跟随系统，中文、其他文字及表情缺字时按系统规则回退。
- **代码字体**默认使用系统等宽字体，终端可跟随代码字体或单独设置。界面和代码均可搜索、预览并选择已安装字体或内置的 `JetBrains Mono`、`OpenSI Mono`，也可分别恢复系统默认。
- **对话阅读字号（`ChatFontSize`）**：
  - 默认 **`14 DIP`**，可在 **`8–48 DIP`** 范围内拖动滑块、输入整数或按加减键逐级调整。对话正文、输入框和消息编辑框使用同一字号，支持单独恢复默认字号。
  - 实时预览同时展示一段正文和一个 Zig 函数。正文使用界面字体，示例使用代码字体和对话代码块的语法高亮配色。两者均随字号与可用宽度自动换行。
- **关键字阶参考**：
  - 新建会话英雄主标题：`26 DIP`, `FontWeight(700)`；
  - 模态页/设置大标题：`14.5–16 DIP`, `FontWeight(650)`；
  - 会话子顶栏标题 / 正文：`13–14 DIP`, `FontWeight(620)`（标题）/ `400`（正文）；
  - 元数据 / 标签 / 状态药丸：`11.5–12 DIP`, `FontWeight(520–560)`。
- **等宽数字强约束（Tabular Figures）**：
  - 所有动态变化的数值指标——耗时计时器、Token 计数、上下文占用百分比、配额进度、Diff 增删行数——**必须开启 `FontFeatures("tnum")`**，杜绝数字刷新时文本左右抖动。

### 6.2 图标系统与动态状态视觉（`gui/src/rich/kubai.zig`, `gui/src/ui/kubai_motion.zig`, `gui/src/views/workbench/thinking_orb.zig`）

1. **静态线框图标（`gui/src/rich/kubai.zig`）**：
   - 全站统一采用 MIT 授权的 **Kubai Line** `24×24` 矢量线框图标集，标准常规尺寸 `13–16 DIP`，继承前景文字或 `IconMuted` 语义色。
2. **主题自适应双色微动效图标（`gui/src/ui/kubai_motion.zig`）**：
   - 16 类状态图符（Sparkles / Brain / Terminal / Radar / PencilLine / Flask / Globe / Hurricane / BellRing / Hourglass / ListChecks / ListTodo / Loader / CircleCheck / CircleAlert / CirclePause），由 `Primary` 外描边、`Secondary` 内点亮描边、`Tint` 微透底色三层构成，直接映射当前主题配色（FireFly 翡翠青+金、Nebula 紫罗兰+青、Graphite 碳黑/银灰）及等待/完成/错误/中断语义色。
3. **Thinking Logos 3D 品牌粒子球（`gui/src/views/workbench/thinking_orb.zig`）**：
   - 最多 `340` 颗点云（`maxLogoDots = 340`），形态跨态渐变时长 `520ms`（`logoCrossMorphDur`），支持按推理强度（`EffortLevel` Low..Ultra）调节律动节拍：
     - 7 种运行形态：`orbWorking`（3D 环面结）、`orbThinking`（涌动球体+外环）、`orbSearching`（13 臂经线雷达球）、`orbSolving`（90° 旋转 3D 魔方）、`orbGenerating`（切面水晶）、`orbListening`（谐波场）、`orbWaiting`（9 层呼吸手风琴环）；
     - 1 种静息形态：`orbIdle`（**严格 0 FPS** 静止品牌点云穹顶，仅在鼠标悬停时触发轻量光标引力）。
   - 品牌专属辨识色（明/暗校准）：
     - OpenAI：`#0B785D` / `#7EE0C3`；Claude：`#C2522D` / `#E4825F`；Gemini：`#5B4CE6` / `#A58BF5`；Antigravity：`#2157E2` / `#68AEFF`；Pi：`#7E22CE` / `#C084FC`；Dim：`#15803D` / `#4ADE80`。

### 6.3 内嵌终端外观契约（`gui/src/views/settings/terminal_appearance.zig`, `gui/src/app/prefs.zig`）

- 继承代码字体栈，默认字号 **`13 DIP`**（可调范围 **`9..32 DIP`**）；
- 支持独立覆写前景色、背景色、背景透明度（`0..100%`，区分“未设置继承主题”与“显式 `0%`”）、16 色 ANSI 调色板、光标形状（跟随程序 / 方块 / 竖线 / 下划线）、光标颜色与透明度；
- **OSC 10/11 规范**：即使终端表面叠加于壁纸之上呈半透明显示，向 Shell 上报的 OSC 10/11 默认背景仍传递实心 RGB，避免 CLI 工具误判暗/亮背景。

---

## 7. 动效语言与连续性规范（Desktop Motion Continuity）

### 7.1 时长与缓动基线（`gui/src/core/motion.zig`, `gui/src/ui/theme.zig`）

桌面端标准过渡通常为 `180–280ms`，键盘触发（热键、方向键）再缩短 **25%–30%**。

- 三端共用 `widgets.ControlMetrics`。常规表单按钮高 `32 DIP`，紧凑工具栏高 `28 DIP`，输入坞按钮高 `30 DIP`，独立玻璃按钮间距 `8 DIP`。普通按钮圆角为 `8 DIP`，高度不超过 `26 DIP` 时取 `6 DIP`，高度达到 `40 DIP` 时取 `12 DIP`。胶囊圆角始终取高度的一半。
- 按钮、开关、滑块、复选框、按钮组、通知浮条和选中透镜共用 [Liquid Glass UI Kit](docs/liquid-glass-kit.md)。按钮悬停按双轴异相液滴晃动（`ω=17/ζ=0.42`、`ω=12/ζ=0.34`），按压按 `ω=16, ζ=0.60` 膨胀至 `1.08×`，按住拖拽橡皮筋跟随拉伸并以凝胶弹簧（`0.50s, ζ=0.58`）回弹，按压点注入 `LIGHT` + `GLOW` 内光；点击热区与菜单锚点保持固定。输入框非法态执行 `200ms` 五段水平抖动，搜索清除按钮以 `dropletOut`/`dropletIn` 弹簧和 `melt` 粘连桥分离与融回，隐去时立即停止响应点击。
- 滑块抓握滑钮相对拖拽、平滑速度拉伸（`dt*18`）并在 `[-0.12, 1.15]` 弹簧过冲下抬升折射轨道、填充端点和刻度；开关按住抬升 `1.55×` 清澈透镜（`refract=26/120`）；复选框带外探 `1.2×` 清澈折射玻璃盖与路径渐进绘制勾号。选中透镜具备独立抬升/清澈弹簧、加速度弹性形变、长按未选项 `100ms` 萌芽透明透镜、双层轨道+文字 7 采样色散与落位 `GLOW_BRIEF` 轻闪。
- 输入坞操作组展开用 `255ms`，收拢用 `195ms`，发送与停止共享可用宽度。切换会话立即重置。上下文变化仅影响圆环与数字。
- 弹层区分三种 Liquid Glass 动效：下拉/选择采用 `stretch`（带 `melt` 粘连颈桥与断裂微回弹），弹泡采用 `morph`（双轴异相展开+轻柔收起），右键菜单采用 `grow`（前沿/跨轴双弹簧+中途可逆），对话框按 `ω=16, ζ=0.60` 从 `0.92×` 居中过冲展开、`150ms cubic-bezier(0.23,1,0.32,1)` 退至 `0.97×`，Toast 采用液态玻璃胶囊、`0.80→1.0` 弹性入场、`1.03×` 淡出与水平滑动关闭。光学效果限于控件局部，无新增常驻背景模糊；高对比度和减少透明度下关闭透镜高光。
- 窗口空闲后，新触发的弹簧和交互补间首帧最多推进 `1/60s`，后续帧按实际时间推进。开启减少动态效果时，上述交互直接到达目标状态。动画收敛后停止请求刷新。

| 场景类别 | 鼠标触发时长 | 键盘触发 / 关闭时长 | 缓动曲线与说明 |
| --- | --- | --- | --- |
| **共享选中透镜**（`ui.liquid`） | 点击滑移 ω=14、ζ=0.75，拖动跟随 ω=40、ζ=1 | 标签栏与键盘落位周期 `400ms`，ζ=0.85 | 按压抬升，滑移时局部放大，靠近目标时回落。布局和滚动不重启动画 |
| **菜单 / 下拉 / Popover** | 展开 `240ms` | 收起 `175ms` | 从靠近锚点的条目开始，延迟 `46ms` 后每隔 `18ms` 滑入，单项 `110ms`，最多 `8` 个节拍，反向时延续当前进度；悬停高亮滑移 `140ms`（键盘 `110ms`） |
| **侧栏与抽屉（Sidebar / Drawer）** | 打开 `220ms` | 键盘打开 `175ms` / 关闭 `175ms` | `motion.SoftEase`（`cubic-bezier(0.32, 0.72, 0, 1)`） |
| **Workspace 右侧展开** | `280ms`（位移 `24px`） | — | `cubic-bezier(0.35, 0, 0.25, 1)` |
| **页面 / 设置标签导航** | 主舞台 `280ms`；设置页 `220ms`（子视图 `210ms`） | 键盘 `200ms` | 依导航顺序带方向滑入（`dir = ±1`），三次方缓出，完毕立即归零至 0 FPS |
| **搜索 / 命令面板与结果重排** | 打开 `220ms`；匹配项滑入 `180ms` | 键盘打开 `170ms` / 关闭 `150ms` | 非匹配项在前 ~35%（`65ms`）内快速淡出，匹配项沿 `EaseInOut` 滑入槽位 |
| **卡片展开与折叠（Disclosure）** | 卡片 `260ms`；折叠区 `240ms` | 键盘 `190ms` / 折叠收起 `190ms` | `disclosureOpenEase = cubic-bezier(0.22, 1.0, 0.36, 1.0)` |
| **看板 / 网格重排（Kanban / Grid）** | 看板转移 `240ms`；同行重排 `220ms`；跨行 `260ms` | 退出 `110ms` / 新入 `180ms` | **严禁跨行对角线穿越网格**，跨行移动必须从旧行边缘淡出、从新行边缘滑入 |
| **消息发送发射轨迹**（`chat_composer.go`） | 发射 `360ms`（淡入 `110ms` / 媒体 `140ms`） | 队列晋升 `360ms` | 临界阻尼零过冲曲线 `cubic-bezier(0.22, 1.0, 0.36, 1.0)`，从 Composer 槽位直接起飞落入消息位 |
| **数据 HUD 指标与图表** | 数值 `220ms` / 图表 `260ms` / 配额揭示 `280ms` | — | 配合 `tnum` 等宽数字平滑插值 |
| **顶部 Toast 通知**（`top_toast.go`） | 进场 `280ms` / 刷新 `170ms` / 停留 `2300ms`（告警 `3800ms`） | 退场 `220ms` | 鼠标悬停自动暂停倒计时，移出后延寿 `850ms`；断线重连提示总时长严格 `<= 2.4s` |

### 7.2 径向明暗切换波纹（`theme_wave.go`）

- 触发点：用户点击主题/明暗切换按钮的精确屏幕坐标 `(OriginX, OriginY)`。
- 时长与节拍：**`380ms`**，缓动 **`cubic-bezier(0.22, 0.85, 0.32, 1.0)`**，步进固定 **`16ms`（60 FPS 封顶）**——在 120Hz ProMotion 与 500Hz 高刷屏上大幅节省 GPU 功耗而视觉丝滑无断层。
- 渲染实现：由单 Pass 编译期 GPU `Fragment` 着色器直接合成新旧两张设备像素级 `ui.Canvas` 背景，外带 **`14 DIP` 羽化过渡带**与 **`32.5 DIP` 柔和光晕波前环**。
- **前景瞬切豁免**：在 `s.themeWave.active` 期间，将 `p.Transition = {Duration: -1, Colors: true}` 广播给全部子组件（含顶栏、工作区、浏览器栏、窗口控制键），并在 `view()` 起始即同步过期时钟（`syncThemeWaveClock`），确保文字/图标/边框在首帧一次性就位不拖尾。外层 `atelier-shell-root` 不额外包裹临时 `.Cache()`，直接复用各 L1 壳层已有的持久化 `.Cache()` 纹理，使稳态波纹帧与结束帧均保持 **0 次额外离屏画布重绘**，且 L2 液态玻璃组件始终采样真实动态波纹背景。

### 7.3 共享实时呼吸流光（`live_shimmer.go`）

- 全应用所有“运行中”流光与旋转指示共享同一套低功耗节奏：
  - **周期 `2400ms`**：前 `62%` 为升余弦柔光扫过，后 `38%` 为安静休止期，底层文字不透明度下限 **`0.55`**，任务完成时以 **`280ms`** 平滑沉降归零；
  - **帧率封顶**：流光与矢量旋转图标（`paintSpinningIcon`）严格锁定 **`33ms` 步进（~30 FPS）**，且旋转图标通过保留态 `Painter.Draw` 直接重绘，**0 次触发整个 `s.view()` UI 树重建**。

### 7.4 静态豁免与减少动态降级（`ReduceMotion`）

- **静态豁免场景**：窗口尺寸拖拽、主题/明暗切换瞬间、以及切换会话时的旧侧面板（`resetPanels = true`）一律立即跳转，禁止产生残影。
- **开启 `ReduceMotion`（系统偏好或应用内设置）**：
  - 一切位移、弹性缩放、抽屉滑移统一替换为 **`150ms` 纯不透明度淡入淡出**（`reduceMotionFadeDur`）；
  - 明暗切换禁用 `themeWave` 波纹，直接瞬间切换；
  - 关闭 `liveShimmer` 扫光与 `paintSpinningIcon` 旋转，呈现清晰静态标识。

---

## 8. 核心界面与组件设计规范

### 8.1 顶部悬浮命令胶囊（Zone 1：`atelierTopCommandBar`）

- 高度固定 `40px`，圆角 `14px`，采用零拆分透光丝绒玻璃（浅色 `0.74` / 深色 `0.76`，Nebula 下微降至 `0.70/0.72`）。
- 信息结构遵循“左主脉络 — 中视图导航 — 右状态与工作台开关”：
  - 左侧：品牌标识（`kephalBrandMark`）+ 当前项目/分支状态胶囊；
  - 中段：工作台模式切换（会话 Sessions / 看板 Board / DAG 编排等，带共享弹性胶囊）；
  - 右侧：配额与运行态势指示、明暗切换、右侧 Workspace 面板开关、Windows 自定义同心窗口控制键。

### 8.2 左侧悬浮侧栏与图标轨（Zone 2：`atelierExpandedSidebar` / 48px Rail）

- **1:1 控件对等**：折叠为 `48px` 图标轨后，所有高频动作（新建会话、命令面板搜索、项目/会话导航、设置入口）保持一对一映射与快捷键提示。
- **分区秩序**：
  1. 顶部固定操作区（`[✎ 新建会话]` + 折叠键 + 主导航），下方以全宽 **`2px` 蚀刻分割线（`sidebarEtchedDivider`）** 明确分隔；
  2. 中部可滚动会话列表（按运行中 Live → 项目分组展开），滚动时顶部浮现 `6px` 渐变唇（`atelier-sb-scroll-lip`）；
  3. 底部“已完结（Settled）”可折叠抽屉与固定页脚工具栏，上方均带清晰结构分割线（`sidebarSectionDividerColor`）。

### 8.3 中央主舞台与对话流（Zone 3A：`chat.go`, `chat_timeline.go`）

- **40px 均质玻璃会话子顶栏（`atelier-island-hdr`）**：
  - 全宽均质 `translucentGlassMaterial(p, hdrBase, 0.30, 0.30)`，清除自身顶部高光（`SheenTop/SpecEdge = Transparent`）以紧贴主岛上沿；底部 `1px` `BorderSubtle` 分割线 + 滚动后向下投射 `7px` `conv-scroll-lip`。
  - 左侧：7px 状态圆点（带 `2px` 柔和光晕）+ 单行截断标题（`13px / 620`）+ Worker 角色标签；
  - 右侧：对账提醒药丸（`NeedsReconcile`）+ 会话遥测胶囊 + 变更文件按钮（`H=24, R=8`，显示变更文件数与 +/- 行数）。
- **消息流与阅读主道**：
  - 居中 `MaxWidth(760)` 阅读主道，支持增量流式追加优化（`onlyStreamTextChangedSince` 避免整表重建）。
  - 滚动离开底部时，悬浮居中弹出全圆胶囊“滚动到底部（Scroll to bottom · N 排队）”，高度 `30px`、`Radius(999)`，采用零拆分透光丝绒玻璃，悬停微提亮至 `0.94/0.92`。
  - 底部审批队列区（`approvals`）叠加于输入坞上方，常规审批上限高 `340px`，交互式提问（`requestUserInput`）上限高 `440px`。

### 8.4 V1 Breathing Trace 与底部唯一 `NowLine`（`trace_bars.go`）

- 工具调用与思考过程统一收敛为紧凑可折叠的 **Breathing Trace** 时间线条目，遵循“运行中聚焦、完成后收敛”的信息密度原则。
- 整场运行在时间线最底部**仅维护唯一一条实时状态栏（`NowLine`）**，按严格优先级推演当前唯一核心状态：
  1. 待人工审批（`nowKindWait`，显示待批数量，进入 `phaseApproval`）；
  2. 正在拉起/派发运行时（`Dispatching` → 始终呈现思考/启动态，**绝不误标为“排队中”**）；
  3. 排队等待其他活动运行（`nowKindQueued`）；
  4. 执行中工具 / 子 Agent 协同 / 流式推理 / 文本输出（`nowKindExec` / `nowKindWaitSub` / `nowKindThink` / `nowKindWrite`）。

### 8.5 悬浮 Composer 输入坞（`chat_composer.go`）

- 圆角采用 `floatingDockRadius(p)`（`14px`），**硬性 `MinHeight(115)`**（兼顾多行书写舒适度与 GPU 下采样 `down=2` 性能契约）。
- 交互反馈层次：
  - 默认态：`liquidDockMaterial` 实时液态玻璃折射；
  - 聚焦时，两束相隔半圈的光沿圆角边框顺时针扫过一圈（`2.6s`），随后停在静态描边。三端按圆角路径弧长定位色标，macOS 在 Core Animation 层换算到单位坐标。开启“减少动态效果”时直接显示静态描边。
  - 拖拽文件悬停态（`dragOver`）：清晰高亮投放反馈；
  - 运行中态：占位符智能提示“输入消息以排队或实时引导（Steer）…”，并启动低成本 `1 Hz` 计时器（静息态严格 0 计时器）。
- 工具栏排版（保证在 `652px` 最小宽度下中/英文零截断）：
  - 左段：`[附件]` `[速度档]` `[权限模式]`；
  - 右段依次排列 `[上下文占用%]` `[模型与推理强度]` `[引导]` `[停止]` `[发送]`，后三项随执行和草稿状态切换。
  - 工具栏按钮统一高 `30 DIP`、圆角 `15 DIP`、间距 `8 DIP`。纯图标按钮宽 `30 DIP`，文字按钮按内容延展。背景、悬停、焦点框和裁切使用同一轮廓，图标与文字沿竖直方向居中。
  - 空间不足时先将速度、再将权限收为带提示的图标，保留点击区域和菜单锚点。
- 只读任务/审查员会话：替换为 `H=42, R=12` 实心底只读底栏，清晰标识“只读”及锁定模型。

### 8.6 右侧工作区与内嵌工具面（Workspace / Subagent / Browser）

- **右侧岛屿统一封装（`atelierFloatingRightIsland`）**：外层 `R=14` 边框+投影+三点径向环境光晕融合进 `.Cache()`，内层 `1px` 内缩 `R=13` 裁剪区承载内容。
- **多视图页签**：覆盖代码文件变更 Diff（支持分栏/统一视图切换）、文件浏览器、内嵌托管 Chrome 浏览器（完整地址栏、标签页、F11/Esc 全屏接管、人工接管提示）与子 Agent 实时监控器（支持 `Cmd+[` / `Cmd+]` 快速切换子 Agent 页签）。

### 8.7 液态玻璃设置面板（`settings.go`）

- 居中大模态表，边距自适应：`sideInset = clamp(3.8%W, 24, 56)`、`topInset = max(clamp(3.6%H, 28, 44), bar.Height-8)`（macOS 明确避让红黄绿交通灯）、`bottomInset = clamp(3.2%H, 20, 40)`；最小宽 `720px` / 最小高 `500px`，圆角 `radiusShell (14)`。
- 宽屏（`>= 840px`）：左侧导航轨 `navW = clamp(18%modalW, 212, 256)` + 右侧居中阅读区 `MaxWidth(760)`；
- 窄屏（`< 840px`）：切换为 44px 顶栏 + 顶部横向可滑移弹性标签条；
- 11 个标准导航页按固定视觉顺序排布（外观、项目、快捷键、Agent 提供商、模型供应商、CLI 终端、扩展、自动化、远程访问、用量统计、存储数据），切页沿上下导航顺序平滑滑入。

---

## 9. 交互、快捷键、无障碍与多语言要求

### 9.1 全局快捷键与 `Escape` 仲裁栈（`layout.go`）

| 快捷键 | 动作 | 生效条件 |
| --- | --- | --- |
| `Cmd/Ctrl + K` | 打开 / 关闭全局命令面板 | 全局可用 |
| `Cmd/Ctrl + B` | 折叠 / 展开左侧栏（窄屏下切换浮层抽屉） | 非极窄单栏模式 |
| `Cmd/Ctrl + \` | 打开 / 关闭右侧 Workspace 面板 | 非极窄单栏且存在工作区目标 |
| `Cmd/Ctrl + J` | 打开 / 关闭底部内嵌终端 | 会话模式 |
| `Cmd/Ctrl + N` | 新建会话 / 新建 CLI 会话 | 后端已连接 |
| `Cmd/Ctrl + M` | 打开完整模型选择器 | 非运行中 / 非审查员会话 |
| `Cmd/Ctrl + E` | 标记 / 取消当前会话为已完结（Settled） | 非新建态 |
| `Cmd/Ctrl + ,` | 打开 / 关闭设置面板 | 全局可用 |
| `Cmd/Ctrl + [` / `]` | 切换 Subagent 监视器页签 | Subagent 面板开启时 |
| `Cmd+D` / `Cmd+Shift+D` / `Cmd+Shift+Enter`（macOS）<br>`Ctrl+Shift+D` / `Ctrl+Shift+E`（Win/Linux） | 内嵌 CLI 终端分屏 / 聚焦缩放 | 聚焦内嵌终端且无模态阻挡 |
| `Cmd/Ctrl + Enter` | 发送当前消息 | Composer 聚焦 |

- **`Escape` 严格分层关闭优先级**（每次只收起最顶层临时态，绝不误杀后台运行）：
  1. 浏览器全屏或浏览器内置浮层 →
  2. 设置子浮层 / 设置面板 / 命令面板 / 模型选择器 / 图片预览 / 确认对话框 →
  3. 窄屏侧栏抽屉 → 扩展放大的 Workspace → 看板/DAG 子弹窗与详情 →
  4. 新建会话草稿页 → 计划胶囊 → Subagent 面板 → 队列消息编辑态 →
  5. 最后才触发取消当前运行中任务（`run.cancel`）。

### 9.2 并发非阻塞交互要求

- **多 Agent 并发安装 / 更新 / 探测独立隔离**：
  - 安装、升级、认证探测与状态刷新必须按 Agent 运行时维度独立管理状态机（如独立 `installStartPending`、`probeGenRT` 世代号与 `pendingProbeRT`），**单个仍在更新中的 Agent 绝不得阻塞另一个已完成更新 Agent 的状态回显、版本号刷新或就绪认证**。
  - 状态回填遵循乐观非降级与世代防乱序原则，杜绝过期异步探测覆盖最新安装结果。

### 9.3 无障碍与系统偏好铁律

- **焦点回返**：弹窗、命令面板、选择器等模态层使用 `Role(ui.RoleDialog)` + `.Modal()`，关闭时通过 `syncModalTriggerFocus` 将键盘焦点精确归还触发按钮。
- **三大系统偏好无条件生效**：
  1. `ReduceMotion`：降级为 150ms 淡入淡出、关闭明暗波纹与循环流光；
  2. `ReduceTransparency`：立即隐藏壁纸并将所有玻璃表面切换为 `PanelOpaque` / `Fallback` 实心底色，移除模糊；
  3. `HighContrast`：按 §3.3 比例拉高边框与次级文本对比度，焦点环切换为纯 `p.Text`。

### 9.4 双语国际化规范（中 / 英）

- 所有用户可见文案必须通过 `s.tr(...)` / `s.isZH()` 提供自然地道的中文与英文表达，禁止硬编码单语文案。
- 所有胶囊按钮、状态栏与工具栏必须同时在**中文全角字符**与**较长英文单词**下通过 `minConversationPaneWidth = 652` 宽度防截断验证。

---

## 10. 渲染与性能硬性红线（Core Animation / D3D11 / Vulkan）

Kephal 是全天常驻的桌面开发工具，以下性能规范属于**不可妥协的工程红线（P0 Invariants）**：

### 10.1 帧率封顶矩阵

| 运行状态 | 允许帧率上限 | 实现手段 |
| --- | --- | --- |
| **静息空闲态（Idle）** | **`0 FPS`** | 严禁常驻 Ticker 或空转 `AnimationFrame`；静止 `orbIdle`、静态表单、已收敛动画均不请求下一帧 |
| **运行中计时器（Timer）** | **`1 Hz`** | 仅当 `running == true` 时调用 `c.After(time.Second)` |
| **流光 / 旋转加载 / 呼吸态** | **`≤ 30 FPS`**（`33ms` 步进） | `liveShimmer`、`paintSpinningIcon`（保留态 `Draw`，0 次 UI 树重建） |
| **全屏明暗切换波纹（`themeWave`）** | **`60 FPS`**（`16ms` 步进） | 避免在 120Hz–500Hz 高刷屏上空耗 2×–8× GPU 带宽 |
| **手势拖拽 / 瞬态平滑过渡** | 跟随 VSync，结束后归零 | `AnimateTo` / `eval` 收敛即停止请求帧 |

### 10.2 渲染管线七大硬性禁令与最佳实践

1. **消除隐藏全屏根节点覆盖（Zero Hidden Root Overdraw）**：
   - 只要 `workbench-backdrop` 已不透明铺满窗口，**必须调用 `c.Root().Background(ui.Transparent)`**，省去每帧一次隐藏的 5.18MP+（Retina 2880×1800）全窗实心填充 Pass。
2. **严禁对大区域 / 全屏使用 `MaskRadialGradient` 或动态渐变 `ClipMask`**：
   - 已移除的 Go/MyGo 管线中，`MaskRadialGradient` 会在 CPU 逐帧光栅化数十 MB 的 `raster.ClipMask` 并上传至 GPU（2880×1800 下高达 ~20.7 MB/帧、~388ms CPU 编码耗时）。
   - macOS 由 AppKit 管理窗口，Core Animation 合成保留的 CALayer。主题切换用图层蒙版动画。Windows 和 Linux 的全屏遮罩分别用 D3D11 和 Vulkan 片元着色器。三端共享 `gui/src/ui/scene.zig` 生成的绘制指令。
3. **严禁对含内部 `.Clip()` / `ui.Scroll` / `ui.List` 的浮层使用 `Scale` 进出场动画，大列表必须使用 `ui.List` 虚拟化**：
   - 已移除的 Go/MyGo 渲染管线中，任何非平移变换（如 `Scale: 0.92`）都会触发子级裁切 `c.moved = true`，绕过 GPU 解析裁切退回 CPU 逐像素蒙版光栅化（实测在 M3 Max 上使模型菜单掉至 ~22 FPS、`45–65ms/帧`）。Mac 上可单独移动的内容优先复用图层，其他平台通过 `Instance.transform0..2` 传递变换。
   - 浮层与下拉菜单（`panelCornerOpenTransition`）统一使用**纯平移 + 不透明度**（`Opacity: 0` + `Y: ±7`），并通过兄弟 `ZIndex(-1)` 玻璃背景与无外层圆角 `.Clip()` 分离内部 `ui.List` 滚动区；模型选择器等多条目目录必须使用 `ui.List` 虚拟化（仅构建当前可见行）。
   - **Apple M3 Max（`2880×1800` Retina 120Hz，75 模型）模型菜单展开基线**：`avgEnc = 0.28ms`（较旧方案 `16.71ms` 下降 **98.3%**）、`avgGPU = 0.97ms`、`maskedClips = 0`。
4. **按设备像素缓存底图**
   - 按窗口物理尺寸、缩放和主题标记底图有效性。macOS 保留底图和前景图层，滚动时通过位移复用正文，只补绘新露出或发生变化的区域。主题切换完成后释放旧图层，避免保留两份完整画面。
5. **限制背景模糊的重复采样和渲染通道拆分**：
   - L1 静态悬浮壳层（顶栏、侧栏、左右中岛屿、会话子顶栏）与小尺寸浮动胶囊（回到底部按钮）**严禁使用实时 `glass.Glass` 背景模糊**，统一使用零拆分 `translucentGlassMaterial` + 预折叠模糊底图。
   - L2 悬浮 Composer 保留真实实时玻璃模糊，通过 **`MinHeight(115)`** 确保 1x 缩放下模糊半径 `>= 4.025px`，使模糊走降采样通道（纯 Zig 管线由 `gui/src/gpu/vk_renderer.zig` 的 `VkBackdrop.down` 降采样加 `blur_h` / `blur_v` 两趟高斯实现；`7.7×` 采样削减与 `0.74M` taps 为 Go/MyGo 时期实测，尚未在 Zig 管线复测）；在 `themeWave` 期间保持同一 `liquidDockMaterial` 不降级切换，杜绝波纹结束时的二次渲染跳变。
6. **静态前景离屏缓存纪律（`.Cache()`）**：
   - 顶栏、侧栏、中央主岛屿与右侧岛屿的外阴影 + 径向光晕 + 丝绒底色 + 1px 边框在静止态合并至各自的持久化 `.Cache()` GPU 纹理；
   - `themeWave` 播放期间直接复用上述 L1 持久化缓存（不在 `atelier-shell-root` 叠加临时整窗 `.Cache()`），避免触发子画布坐标偏移重绘、20.7MB 瞬时显存峰值、Windows 字体灰阶抗锯齿切换以及对 L2 实时玻璃背景采样的遮断。
7. **实测性能基线与自动化回归防线**：
   - **RTX 5070（`2880×1800` Retina 2x）明暗切换基线**：
     - CPU 编码 + 上传：`0.00 ms`；`maskedClipOps`：`0`；
     - 稳态波纹帧与波纹结束帧的离屏画布重绘数：**`0`**（仅首帧按新主题重绘 4 张 L1 持久化壳层画布）；
     - 稳态 `steadyTapsAvg`：`0.59–0.74M`（仅单个 `down=4` 悬浮 Composer 液态玻璃通道）；
     - 总 GPU 耗时（完整 380ms 动画累计）：`~7.6–8.1 ms`（GPU 占空比 `~2.0%`）。
   - **核心回归测试套件**（每次改动玻璃、主题、动效或布局前必须通过）：
     - `gui/src/gpu/vk_tests.zig`（验证玻璃采样模糊底图、边缘折射与轮廓高光、1920×1080 离屏底图缓存命中跳过模糊、图像高斯模糊与增量呈现）
     - `gui/src/ui/tests.zig`（验证自动末次底图拆分、缓存命中 BGRA 一致与零提交、新旧画布纹理喂入 `theme_wave.spv`、GPU 时间戳）
     - `gui/src/ui/ui_kit_tests.zig`（验证四种壳层材质与六套色板的实时覆盖、下拉与右键菜单复用玻璃底图、Kubai 图标零热分配且在减少动效下静止）
     - `gui/src/desktop/tests.zig`（验证整窗底图每帧只绘制一次、Settings 模态 0 FPS 遮挡与 RTX 5070 底图命中、全局快捷键与 ThemeWave 切换）
     - 运行方式：`cd gui && zig build test`（GPU、core、rich、app、view、UI 与 desktop 全套）；单个视图用 `zig build view-test -Dview-test=src/<module>/mod.zig`

---

## 11. 设计评审与代码准入清单（Do / Don't Checklist）

在合入任何 UI 改动前，请逐项核对：

- [ ] **壳层统一**：未为特定主题分叉独立布局；所有岛屿与顶栏保持 `10px` 对称间距、`14px` 外圆角 + `13px` 内裁切圆角。
- [ ] **色板合规**：未硬编码孤立的明/暗色值，均从 `palette` 语义令牌或校准辅助函数派生；同时验证 **FireFly / Nebula / Graphite × Light / Dark** 全部 6 种组合。
- [ ] **三轴玻璃与边界**：未在局部宽栏位使用 `scopedBlurFrostedMaterial`；静态壳层不引入新的实时 TBDR 模糊；`themeWave` 期间无任何不透明 `Fallback` 闪白。
- [ ] **空间保护**：在 `740×560` 最小窗口、双栏/三栏拖拽极限及中/英双语下，Composer 工具栏、会话子顶栏与侧栏标题均无截断或错位；滚动容器已预留 `12px` / `10px` 右侧安全边距。
- [ ] **字体与数值**：动态计数、耗时、百分比与 Diff 行数均启用 `FontFeatures("tnum")`。
- [ ] **动效与无障碍**：桌面时长位于 `175–280ms` 区间（键盘更短）；完整响应 `ReduceMotion`、`ReduceTransparency`、`HighContrast`；弹窗关闭归还键盘焦点。
- [ ] **GPU 与 0 FPS**：静息态严格 0 FPS；循环动效 `<= 30 FPS`；无大面积 `MaskRadialGradient`；`go vet ./...` 与相关 UI / GPU 回归测试全部通过。
