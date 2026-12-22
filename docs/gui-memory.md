# GUI 运行内存复测

优先对比同一台机器、同一版本 Zig 0.17.1、同一缩放比例和同一负载。单位为 MiB，倍数为优化前的值除以优化后的值。以 1 GiB 为起点，降到约 341、205、102 MiB 分别对应 3、5、10 倍。

## 持续运行与滚动

在 `gui/` 下运行。macOS 使用原生 Metal，并沿用 GUI 构建时的 Homebrew 搜索前缀。

```sh
zig build memory-soak -Doptimize=ReleaseSmall --search-prefix "$(brew --prefix)"
zig build memory-stream -Doptimize=ReleaseSmall --search-prefix "$(brew --prefix)"
zig build memory-gpu -Doptimize=ReleaseSmall --search-prefix "$(brew --prefix)"
zig build memory-bench -Doptimize=ReleaseSmall --search-prefix "$(brew --prefix)"
```

Linux 去掉 `--search-prefix`，Windows 使用与 GUI 构建相同的 FreeType 和 HarfBuzz 路径。终端测试需要项目固定版本的 libghostty-vt。对比旧版时只把新版的 `gui/build.zig` 和 `gui/src/memory_bench.zig` 放进旧版的独立测试副本，保持旧版运行代码不变。

每项使用独立进程。前三项在离屏渲染器中运行真实工作台，等待 GPU 提交完成后按运行监视器的口径读取当前进程。测量包含渲染器和驱动在该进程内的开销，不含桌面窗口、窗口合成器、守护进程和外部运行时。Windows 记录工作集，Linux 记录 RSS，macOS 优先记录 physical footprint。

| ReleaseSmall 测试 | Windows D3D11 | Linux Vulkan | macOS Metal |
| --- | ---: | ---: | ---: |
| 展开工具预览，第 51,200 帧 | 1,767.0 → 76.8，23.0 倍 | 1,919.9 → 285.4，6.7 倍 | — |
| 展开 128 KiB 工具预览，第 8,192 帧 | 1,974.6 → 76.4，25.9 倍 | 2,150.6 → 285.7，7.5 倍 | 2,000.2 → 40.1，49.9 倍 |
| 4K 滚动，13 次进程采样的中位数 | 506.7 → 87.6，5.8 倍 | 724.4 → 351.3，2.1 倍 | — |
| 4K 滚动，13 次进程采样的最大值 | 646.4 → 175.8 | 847.5 → 366.2 | — |

使用发布配置 `-Doptimize=ReleaseFast` 在 Windows 上复测同一项 `memory-soak`，第 51,200 帧的进程工作集从 1,769.4 降到 79.0 MiB，约 22.4 倍。

- `memory-soak` 在 1600×1000、125% 缩放下每帧更新 16 KiB 工具输出。工具后面已经有一条回复，覆盖容易积累旧内容的非末尾更新。工具组和预览均展开。测试使用模拟帧时钟，尽快执行 51,200 帧，不按实际墙钟等待。第 1,024 帧到第 51,200 帧，优化后的 Windows 工作集约从 76.1 到 76.8 MiB。
- `memory-stream` 在相同尺寸和缩放比例下展开工具预览，每帧更新 128 KiB，累计 8,192 帧。每帧校验工具输出和工作台绘制结果。它直接驱动工作台，每次更新都绘制一帧。下文的桌面测试通过 IPC 发送更新，窗口可以合并多次更新后再绘制。两组数据分别比较。
- 修改 `gui/src/memory_bench.zig` 的 PR 会在现有 macOS GUI 检查中用同一份基准、同一台运行器分别运行基线和 PR 版本的 `memory-stream`。可用设备显示在 `Workbench renderer` 行。如果运行器没有 Metal 设备，日志会标注 `CPU only`，此时测量不含 GPU 开销。`memory-soak` 和 `memory-gpu` 仍要求 GPU 可用。
- `memory-gpu` 用 3840×2160、200% 缩放绘制 24,576 段 Markdown。97 帧中持续合并工具输出，先连续滚动，再跳到文档不同位置，检查可见行、滚动距离和输出内容。每 8 帧采样一次，采样最大值可能低于瞬时峰值。
- [macOS 对照日志](https://github.com/Viking602/Kephal/actions/runs/50958358865/job/157314826311)使用 GitHub 托管的 Apple Paravirtual 设备。两版都在每帧提交 Metal 后等待完成。第 1,024 帧至第 8,192 帧，基线从 546.3 增到 2,000.2 MiB，新版采样值介于 40.0 和 40.2 MiB 之间。这里测的是离屏进程，不能据此推算用户的 Mac 桌面窗口占用。
- Linux 使用 WSL 中的 Arch Linux 和 Mesa Lavapipe 软件 Vulkan，驱动的内存也计入 RSS。各系统的数值只在同一平台、同一负载下比较。

## 带桌面窗口的持续更新

这里使用 GUI 的完整窗口和 IPC 客户端。独立的测试进程通过项目的命名管道或 Unix 套接字响应请求，不启动真实守护进程或模型。先载入 12,288 段历史记录，然后更新同一条正在运行的工具记录。工具后还有一条回复，工具组保持默认折叠状态。每条更新都替换 128 KiB 输出，累计传输 1 GiB 解码后的正文。服务端发出事件、收到快照请求并返回增量后，才发送下一条事件。

两端均使用 2368×1280 的可见窗口。Windows 使用 ReleaseFast 和 D3D11，旧版和新版分别在采样开始后 256.8 秒和 256.6 秒收到最后一批更新。Linux 使用 ReleaseSmall、WSLg Wayland 和 Mesa Lavapipe，分别耗时 155.7 秒和 155.2 秒。下表只统计 GUI 进程，单位为 MiB。

| 已发送的工具更新 | Windows 工作集 | Linux RSS |
| ---: | ---: | ---: |
| 512 | 196.5 → 87.5 | 795.9 → 411.2 |
| 1,024 | 260.1 → 87.8 | 860.3 → 411.5 |
| 2,048 | 387.9 → 88.4 | 988.9 → 412.7 |
| 4,096 | 646.0 → 89.9 | 1,244.9 → 414.1 |
| 6,144 | 903.1 → 90.9 | 1,500.3 → 414.5 |
| 8,192 | 1,160.2 → 91.5 | 1,755.8 → 414.8 |
| 末尾 12 次采样的中位数 | **1,160.4 → 91.5，12.7 倍** | **1,755.8 → 414.8，4.2 倍** |

旧版将非末尾工具记录的历次输出分配在整段对话共用的内存中。新版用独立的分配区保存当前更新的记录，替换时释放上一个版本。更新目标变更时保留最新内容，分批整理已经失效的数据。第 1,024 次到第 8,192 次之间，Windows 工作集增量从约 900 MiB 降至 3.6 MiB。

上表的 Windows 对照使用相同基线，只叠加内存改动。用完整构建的 ReleaseFast 再跑一次，工作集从第 1,024 次的 88.9 MiB 增长到第 8,192 次的 92.0 MiB。末尾中位数为 92.04 MiB，相对旧版改善 12.6 倍，进程生命周期峰值为 96.7 MiB。合入表格和图片缓存调整后，在提交 `73c73e7` 上重测，末尾中位数为 95.74 MiB，改善 12.1 倍，峰值为 98.0 MiB。

通过 GitHub Actions 手动触发 `CI` 工作流并开启 `run_macos_memory_benchmark` 时，还会在提供 Metal 设备的 macOS 运行器上比较两个 ReleaseSafe 桌面窗口。测试分别检查每个窗口的启动绘制日志和回放进度，并验证回放服务正常退出。基线 `4e9518c` 的 SVG 滤镜在 ReleaseSafe 图标预热期间会崩溃，因此桌面对照的两端都包含相同的 SVG 模糊修复。离屏对照使用原始基线。

Linux 在首次启动后持续忙碌时，还会利用一次没有输入和滚动的既有帧归还分配器的空闲页。关闭这一项时，优化后的同一场景稳定在约 524 MiB。开启后，进程生命周期峰值为 505.6 MiB，最终稳定在约 415 MiB。启动后若已进入空闲状态，则不会重复触发这次回收。独立复跑旧版的最终 RSS 为 1,754.7 MiB。

从仓库根目录执行以下命令。示例使用 macOS 原生构建。Windows 和 Linux 使用相应的 GUI 构建命令，回放工具只依赖 Zig 0.17.1 和仓库中的 `shared`。

```sh
OUT=$(mktemp -d)
sh scripts/build-gui-macos.sh --gui-only "$OUT"
zig build-exe -OReleaseFast -lc --dep shared \
  -Mroot=scripts/gui-memory-replay.zig -Mshared=shared/src/mod.zig \
  -femit-bin="$OUT/replay"
DATA=$(python3 scripts/gui-memory.py fixture live)
"$OUT/replay" "$DATA" &
REPLAY_PID=$!
until test -f "$DATA/memory-progress.txt"; do
  kill -0 "$REPLAY_PID" || exit 1
  sleep 0.1
done
"$OUT/kephal-gui" --data-dir "$DATA" --daemon-exe "$OUT/no-daemon" &
GUI_PID=$!
python3 scripts/gui-memory.py sample "$GUI_PID" --live "$DATA" > "$DATA/metrics.json"
echo "$DATA/metrics.json"
```

保持窗口可见，等待采样结束再关闭窗口。回放进程在 GUI 断开后退出。两版分别使用新建的测试目录，使用同一份回放程序。服务端每发送 64 次更新记录一次进度。脚本每 250 毫秒采样，`checkpoints_mib` 是首次读到各进度值时的进程指标。第 8,192 次更新后再观察 4 秒，`median_last_12_mib` 为末尾 12 次采样的中位数。

把两轮打印出的文件路径依次传给 `python3 scripts/gui-memory.py compare 旧版文件 新版文件`。它会检查平台和回放进度，按该平台的进程指标计算倍数和降幅。固定内容也可以保存并比较，需自行保证场景、构建参数和窗口尺寸相同。

## 带桌面窗口的固定内容

`scripts/gui-memory.py` 仅使用 Python 3 标准库。每次 `fixture` 都创建新的临时目录，写入布局和离线启动快照。此处运行中状态显示计时和活动标记，消息正文保持不变。

在仓库根目录，macOS 可以将测试构建放入独立目录并采样。

```sh
OUT=$(mktemp -d)
sh scripts/build-gui-macos.sh --gui-only "$OUT"
DATA=$(python3 scripts/gui-memory.py fixture running)
"$OUT/kephal-gui" --data-dir "$DATA" --no-daemon &
GUI_PID=$!
python3 scripts/gui-memory.py sample "$GUI_PID" --seconds 16
```

保持窗口可见。每轮结束后关闭该测试窗口，下一轮重新创建目录。另一个版本使用相同的测试脚本和显示器。外接屏需要记录窗口实际尺寸及系统缩放。若要测已有窗口，可直接对 GUI 的 PID 使用 `sample`，脚本只读取进程指标。

每 250 毫秒采样。表中常驻值取最后 12 次采样的中位数，峰值用 Windows 提供的进程生命周期峰值。macOS 应优先比较 `physical_footprint`，另列 `rss`。Windows 的 `private_commit` 是提交量，不与工作集相加。

| Windows ReleaseFast 场景 | 工作集 | 倍数 | 工作集峰值 |
| --- | ---: | ---: | ---: |
| `running` 运行中的 12,288 段对话 | 308.8 → 80.7 | 3.8 | 382.3 → 82.6 |
| `long` 已完成的 24,576 段对话 | 533.3 → 89.2 | 6.0 | 680.3 → 91.4 |
| `report` 45,056 段含格式的测试报告 | 338.0 → 101.8 | 3.3 | 578.2 → 103.7 |
| `generated` 45,056 行生成代码 | 335.7 → 83.9 | 4.0 | 852.3 → 86.1 |
| `large-table` 32,768 行、6 列的表格 | 454.9 → 98.2 | 4.6 | 659.2 → 100.1 |
| `table` 4,096 行、6 列的表格 | 114.0 → 78.3 | 1.5 | 145.1 → 83.5 |
| `medium` 4,096 段对话 | 159.6 → 71.8 | 2.2 | 185.3 → 73.8 |
| `code` 5,000 行代码 | 98.6 → 68.4 | 1.4 | 156.0 → 72.1 |

运行中、报告、表格和生成代码使用 2368×1280 的窗口，其余为 1440×900。每个版本每个场景采样一轮。旧版的大表格首次绘制超过 16 秒，因此该场景在两个版本的窗口可见后才开始采样。轻负载仍有应用、字体库和图形驱动的固定开销。

在 WSLg 的 2368×1280 窗口上复测同一份 `running` 固定内容，使用 ReleaseSmall 和 Mesa Lavapipe。Linux RSS 从 622.8 MiB 降到 336.8 MiB，改善 1.85 倍。这里使用软件 Vulkan，不能据此推算独立显卡或 Mac 的占用。

## 定位分配来源

`memory-bench` 跟踪指定 Zig 分配器上仍存活的字节和峰值，检查内容正确性和析构后的余额。排版、滚动和差异视图记录相对于输入已就绪时的增量。这里的结果不能加总，也不能当作整个进程的占用。

| Windows 测试 | 优化前 | 优化后 |
| --- | ---: | ---: |
| 512 份不同的 1 KiB 排版 | 214.86 | 5.03 |
| 1,024 段 Markdown 滚动 81 帧，帧末最大值 | 38.45 | 3.04 |
| 跨视口文本选择后 | 30.96 | 3.43 |
| 4,096 行代码滚动，帧末最大值 | 122.14 | 3.01 |
| 4,096 行、6 列表格滚动，帧末最大值 | 86.79 | 2.24 |
| 10,000 行新增代码的差异视图，帧末最大值 | 28.68 | 5.63 |
| 8 个 220×64 终端网格，不含 libghostty 内部 | 6.45 | 1.75 |
| 4K PNG 生成 256×144 缩略图，解码峰值 | 31.78 | 0.24 |

## 性能与正确性

同时运行 `zig build perf-bench -Doptimize=ReleaseFast` 和各平台 GUI 测试。Windows 同机复测中，400 行代码流每帧 CPU 中位耗时从 141.1 降到 59.5 微秒，默认工作台整帧从 0.88 降到 0.48 毫秒。两版在 60 个滚动帧中都使用了 60 次滚动重用。

手动复测时，重点检查跨页复制是否完整、表格追加和缩放后的行高、浏览器标签页休眠后恢复的首帧、原图打开后的清晰度，以及无操作时是否回到 0 FPS。浏览器共享内存的释放通知需要同时更新 GUI 和浏览器引擎。
