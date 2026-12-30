# Kephal Liquid Glass UI Kit

Kephal 的桌面控件使用 Zig 和原生绘制列表。交互样册完整对齐 [Liquid Glass UI](https://liquidglass.onemorethink.dev/docs)（参考版本：[bilalgursen/liquid-glass 的 38ed8b9](https://github.com/bilalgursen/liquid-glass/tree/38ed8b9)），覆盖所有核心控件的光学材质、物理弹簧、拖拽形变、按压内光与弹层动效。

## 选择表面

- 静态外壳使用 `paintIslandGlass`，设置预览复用 `staticPanel`。同一壁纸在相邻面板之间连续，面板按各自覆盖区域计算阅读保护。
- 内容层优先用对齐、留白和细分隔线分组。看板列、菜单轨道、键帽和说明区通过 `theme.surfaceFor` 取色。需要整体淡出时使用 `theme.fade`。
- 菜单、输入、标题与临时浮层共用 `overlayPalette` 控制透明上限。嵌套弹层复用父层的全窗模糊。控制项与静态指标不再单独追加折射层。
- 详见[外观与性能规范](../design.md)。三个后端消费同一份绘制参数。单元测试覆盖颜色和绘制指令，原生字体、焦点、缩放与帧耗时需要逐平台验证。

## 接入桌面端

| 使用场景 | 原生入口 | 交互与动效 |
|---|---|---|
| 二选一开关 | `ui.widgets.switchToggleEnabled` | 按住或滑移时按 `[-0.12, 1.15]` 弹簧过冲抬升至 `1.55×` 清澈透镜（`refract=26/120`），边缘折射轨道与填充，支持快拨与移出取消 |
| 复选框 | `ui.widgets.checkbox` | 凹陷底槽 + `ω=18, ζ=1` 强调色填充 + 路径渐进绘制勾号 + 外探 `1.2×` 清澈玻璃盖（按压 `1.18×` 膨胀并实时折射底槽与勾号） |
| 连续值滑块 | `ui.widgets.slider` / `paintRange` | 抓握滑钮支持相对拖拽、点击轨道瞬跳；平滑速度拉伸（`dt*18`）+ 过冲玻璃透镜（`refract=37/120`）+ 指针偏向边缘光与按压内光 |
| 思考深度 | `ui.effort_slider` | 复用滑钮透镜折射、指针边缘光与按压内光，保留离散吸附和运行时标记 |
| 文本分段选择 | `ui.widgets.segmentedControl` | 独立抬升/清澈弹簧、加速度弹性形变、长按未选项 `100ms` 局部“萌芽”出透明透镜（`bud`）、落位 `GLOW_BRIEF` 轻闪与双层轨道/文字折射 |
| 带图标或徽标的标签栏 | `ui.widgets.tabs` | 横向/纵向、按压轨道微胀与橡皮筋拖拽回弹、标签随轨道跟手、双层轨道+标签 7 采样色散与暗色墨水提亮 |
| 自定义选项组 | `ui.liquid.choose` | 可传原有选项 ID 和交互状态数组，支持换行选项组与 `bar` 模式 |
| 独立模式按钮 | `ui.liquid.latch` | 单个控件启用态过渡抬升与回落 |
| 列表、侧栏、可滚动标签栏 | `c.liquidPill` 和 `Pose.paint` | 对逻辑选中项建模，滚动偏移在采样后叠加 |
| 按钮与按钮组 | `ui.widgets.button`、`iconButton`、`buttonGroup`、`selectableCard` | 七套主题共用透明玻璃按钮，亮色深字，暗色浅字。主操作的玻璃层更实，上沿高光更强，带短投影。次操作更透，选中态加强边缘。危险操作只将文字与图标标红。图标工具静止时无底。普通按压目标 `1.018×`，字形保持原尺寸。 |
| 自绘操作和发送按钮 | `ui.glass.paintLiquidButtonEx`、`buttonInk`、`paintPrimaryTransition` | 前景和材质使用同一按钮角色。发送和确认操作使用过渡函数返回的前景色。键盘焦点使用独立的中性外环。高对比度和减少透明度下用实色，禁用时关闭追光与投影。 |
| 徽标 | `ui.widgets.badge` | 轻染色液态玻璃胶囊边缘与高光（低透明度/高对比度回退实心底） |
| 输入框与清除水滴 | `ui.widgets.textInput`、`searchClear` | 非法状态触发 `200ms` 五段水平抖动（`[0,-2,2,-2,2,0]` px），点击注入柔和 `LIGHT`；清除按钮以 `dropletOut`/`dropletIn` 弹簧和 `melt` 粘连桥分离/融回 |
| 下拉 / 弹泡 / 右键菜单 | `ui.widgets.dropdown`、`popover`、`contextMenu`、`richContextMenu` | 区分三种打开物理：`stretch`（下拉/选择，带 `melt` 粘连颈桥与断裂微回弹，触发器完整按钮按压手感）、`morph`（弹泡，双轴异相展开+轻柔收起）、`grow`（右键菜单，前沿/跨轴双弹簧+中途可逆），选中条目点亮面板 `GLOW.select` |
| 对话框 | `ui.widgets.glassModal` | `.dialog` 按 `ω=16, ζ=0.60` 从 `0.92×` 弹性微过冲展开（`200ms` 淡入、零纵跳），`150ms cubic-bezier(0.23,1,0.32,1)` 退至 `0.97×`，面板内点击点亮 `LIGHT` |
| 通知浮条 | `ui.widgets.toastOverlay` | 真正半透明液态玻璃胶囊、`ω=16, ζ=0.60` 从 `0.80×` 弹性入场、退场淡出微胀至 `1.03×`，并支持水平拖拽滑动关闭（Swipe-to-dismiss） |

普通分段组直接交给共享控件。视图只保存已提交的选中值。

```zig
const result = try ui.widgets.segmentedControl(c, group_id, area, labels, selected);
if (result.changed) selected = result.index;
```

自定义标签栏先排版，随后处理输入、绘制轨道与透镜，最后绘制文字图标。以下示例的 tiles 非空，坐标单位为 DIP。

```zig
const choice = try ui.liquid.choose(c, group_id, tiles, selected, .{ .bar = true });
try choice.paintTrack(c, area, area.h / 2);
const lens = choice.lens;
try lens.paint(c, lens.bounds, lens.bounds.h / 2, 1);
for (tiles, labels) |tile, label| {
    const first = c.scene.items.items.len;
    const clip = c.scene.clips.items.len;
    const ink = ui.theme.mix(c.palette.text_muted, c.palette.text, lens.coverage(tile));
    try c.label(tile, label, 12, ink, true);
    lens.magnify(c, tile, first, clip);
}
if (choice.changed) selected = choice.index;
```

- 每组提供一个稳定的 ID。默认子项 ID 为 `childId(group_id, i)`。有快捷键或自动化依赖时通过 `.ids` 传入现有 ID，长度须与选项数相同。每个控件只注册一次命中区。
- 使用 `.activated` 处理重复激活当前项的动作，使用 `.changed` 处理值变化。预览不会在越过邻项时重复提交。
- 网页样册使用 WebGL2，桌面控件使用纯 Zig 局部重采样与原生 GPU 图元绘制，保留 L1 静态壳体材质，无需整屏回读或常驻模糊通道；所有临时折射纹理在第一帧静止后自动释放，静息态严格维持 `0 FPS`。

## 局部折射与融合着色

`gui/src/ui/refraction.zig` 完整移植了 `engine.ts` 与 `physics.ts` 的核心光学着色方程，并按桌面控件尺寸缩放：

- **统一透镜光影模型（`Face.shade`）**：包含曲面高度场法线（`height(depth, bevel)`）、顶部反光压暗（`(1, 1, 0.72)` 系数）、三层内阴影带（`innerBand` / `deepBand` / `ring`）、摄影棚+指针偏向边缘光（`studio`/`aimed` 混合）与 Fresnel 辉光、按压点 `GLOW` 亮度提拉与 `LIGHT` 内白光、以及底部暖色焦散（`(1.0, 0.92, 0.86)`）。
- **轨道透镜（`Rail`）**：Switch（`refract=26/120`）、RangeSlider（`refract=37/120`）与 EffortSlider 共用，支持静息磨砂白胶囊到清澈折射透镜的平滑交叉渐变（`frost = 1 - pc`）与色散（`0.12`）。
- **复选框清澈玻璃盖（`Cap`）**：悬停/按压/切换时通过局部折射呈现凹陷底槽、对角渐变填充与按路径进度绘制的勾号；静息时退回零纹理矢量清澈玻璃盖，保证静态岛可缓存。
- **双层标签透镜（`Tab` / `tabLens`）**：背景层（`back`）绘制真实圆角轨道与边线并沿边缘向外弯曲，前景层（`front`）提取字形与彩色图标按 `zoom`（标签栏 `1.16×`、分段 `1.12×`）向内卷曲并做 7 采样光谱色散，暗色模式叠加底色反光提亮墨水。
- **粘连融合桥（`gooeyNeck` / `droplet`）**：基于 `melt(a, b, k)` 平滑并集与 `blobSoft` 细颈衰减，仅在下拉菜单打开/关闭与搜索清除水滴分离/融回期间渲染，收敛后立即释放纹理槽。
- 每个窗口最多 8 张临时纹理，单张 ≤ `1024 × 256` 物理像素且 ≤ `98,304` 像素，静止首帧即刻回收。

## 运动参数

下表的 ω 是角频率，ζ 是阻尼比。所有动态状态存储于 `UiContext.liquid_fx` 并在静止后自动回收，保证静息零帧与零常驻开销。

| 动作 | ω (rad/s) 或周期 | ζ |
|---|---:|---:|
| 按压膨胀 / 复选膨胀 / 对话框与 Toast 入场（`press`） | ω = 16 | 0.60 |
| 横向悬停液滴晃动（`hover_x`） | ω = 17 | 0.42 |
| 纵向悬停液滴晃动（`hover_y`） | ω = 12 | 0.34 |
| 清除水滴分离 / 融回（`droplet_out` / `droplet_in`） | ω = 5 / 13 | 0.72 / 0.70 |
| 橡皮筋拖拽释放回弹（`pull_release`） | 0.50s | 0.58 |
| 按压内光上升 / 消退（`light_rise` / `light_fade`） | 0.24s / 0.42s | 0.80 / 1.00 |
| 选项滑移 / 拖选跟随（`slide` / `follow`） | ω = 14 / 40 | 0.75 / 1.00 |
| 标签栏落位 / 跟随 / 抬升 / 磨砂回落 / 加速度弹性 | 0.40s / 0.20s / 0.25s / 0.26s / 0.38s | 0.85 / 0.85 / 1.0 / 1.0 / 0.72 |
| 开关 / 滑块 / 复选填充（`toggle` / `range` / `fill`） | ω = 15 / 30 / 18 | 0.70 / 1.00 / 1.00 |
| 下拉粘连（`stretch` Quick Tempo） | ω = 23.3 开 / 29.1 关 | 0.88 / 1.00 |
| 弹泡形变（`morph` Quick Tempo） | 主轴 ω = 25.5 / 跨轴 ω = 20.5 | 0.96 / 0.64 |
| 菜单生长（`grow` Quick Tempo） | 前沿 0.25s (b=0.24) / 关 0.20s (b=0.06) | 0.76 / 0.94 |

所有控件在开启“减少动态效果”时直接落位或纯淡入淡出，在“高对比度”或“关闭透明度”（`glass_level <= 0.005`）下回退实色语义外观并关闭透镜高光。

## 验证

执行 `make test` 可运行完整测试。重点回归用例位于 `gui/src/ui/refraction.zig`、`gui/src/ui/liquid.zig`、`gui/src/ui/widgets.zig`、`gui/src/ui/widget_overlays.zig`、`gui/src/ui/widget_editor.zig`、`gui/src/ui/toast.zig`、`gui/src/ui/widget_context.zig`、`gui/src/views/settings/usage_tab.zig` 和 `gui/src/desktop/desktop.zig`。

## 参考项目许可

```text
MIT License

Copyright (c) 2026 Bilal Abdullah Gürşen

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

MIT License
Copyright (c) 2026 Glass HQ
Copyright (c) 2026 unzoid
Copyright (c) 2026 ktiays (UiUi)
Copyright (c) 2025-2026 ktiays (IPR)
Copyright (c) 2024-Present ktiays (Respring)
Permission is hereby granted, free of charge, to any person obtaining a copy of this software
and associated documentation files (the "Software"), to deal in the Software without restriction,
including without limitation the rights to use, copy, modify, merge, publish, distribute,
sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:
The above copyright notice and this permission notice shall be included in all copies or
substantial portions of the Software.
THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING
BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```
