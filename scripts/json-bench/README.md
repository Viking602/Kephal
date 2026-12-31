# JSON 解码复测

这组脚本测量输入已经在内存里时，一次完整的类型化 JSON 解码耗时。读取文件、生成数据、验证输出和统计分配均在计时区间外。每个测试都要把输入读完，包含忽略字段的语法检查。验收逐项计算，常规复制、GUI 页面复用、输入借用、Arena 池和历史页分别计分。

## 准备程序

使用 Python 3.10 以上、Git、[仓库锁定的 Zig 版本](../../.zigversion) 和 Go 1.27.4。Go 仅用于在临时目录编译对照程序。准备脚本关闭 Go 模块代理，请提前在本机准备好工具链和依赖。

仓库内的[基准夹具](fixtures/adapter/)包含三个 Go 对照程序输入和[旧版解码器](https://github.com/Viking602/Kephal/blob/874075f1f485d740a72412a4b5fe3b2e3aad8888/shared/src/timeline_json.zig)。`prepare.py` 统一换行后按 [corpus.json](corpus.json) 中的 SHA-256 校验四个文件。脚本只在工作目录的 `original.zig` 中补充 Zig 0.18 的诊断接口，并为旧测试中的除法加括号以明确原有运算顺序。基准使用的解码逻辑和仓库内的原始夹具保持不变，实际编译文件的哈希记录在 `build.json` 中。持有旧复测包的用户也可以用 `--adapter <目录>` 指向解压后的 `adapter` 目录，其中的文件应使用原名并通过同一组校验。

以下 PowerShell 示例在 Windows x64 上使用逻辑处理器 10。请按本机可用的逻辑处理器调整 `--cpu`。Linux 使用 `sched_setaffinity`。脚本要求能够设置并验证 CPU 亲和性。

```powershell
$scratch = Join-Path $env:TEMP ("kephal-json-" + [guid]::NewGuid())
$moego = Join-Path $scratch 'moego'
git clone --no-checkout https://github.com/MoeForge/moego.git $moego
git -C $moego checkout --detach 3242c34380924b06c6add198f7d38a1aa7f4245e
$work = Join-Path $scratch 'work'
$results = Join-Path $scratch 'results'
$env:PYTHONUTF8 = '1'
python -B scripts/json-bench/prepare.py $work --moego $moego --zig zig
python -B scripts/json-bench/run.py $work (Join-Path $scratch 'check') --verify-only --cpu 10
python -B scripts/json-bench/run.py $work $results --cpu 10
```

工作目录和结果目录必须是新路径，工作目录须位于两个仓库之外。使用绝对路径。首次构建从固定的 Go 请求类型生成 Zig 类型，从同一批官方生成器得到 16 个 W 样本，并从 Kephal 历史基准生成 K128。Zig 使用 `-O ReleaseFast -fllvm -mcpu=native -lc`。Go 使用 `GOAMD64=v1`、`GOMAXPROCS=1` 和 `CGO_ENABLED=0`。务必在同一机器上执行原生构建与测试。

支持 x86-64-v4 的机器还可以用 `--goamd64 v4` 在新目录里编译 MoeGo，作为额外对照。运行脚本会读取构建记录、核对二进制摘要，并将等级写入 `verified.json`。两个等级各自独立计分。

```powershell
$control = Join-Path $scratch 'control-v4'
python -B scripts/json-bench/prepare.py $control --moego $moego --zig zig --goamd64 v4
python -B scripts/json-bench/run.py $control (Join-Path $scratch 'results-v4') --cpu 10
```

在 Windows 和 Linux x86-64 上，`--profile portable-safe` 和 `--profile portable-fast` 可测通用编译目标。它们分别使用 ReleaseSafe 和 ReleaseFast，链接与桌面应用相同的 AVX2、AVX-512 两份专用代码，并在进程启动时选择指令集。缺少所需指令时使用基础实现。`build.json` 记录选择结果，运行前会在固定核心上重新核对。另有 `baseline-safe` 和 `baseline-fast` 可单独测量禁用运行时加速的通用代码。每次都在新目录执行完整矩阵。

```powershell
$profile = 'portable-safe'
$portable = Join-Path $scratch $profile
python -B scripts/json-bench/prepare.py $portable --moego $moego --zig zig --profile $profile
python -B scripts/json-bench/run.py $portable (Join-Path $scratch "results-$profile") --cpu 10
```

## 正确性和计分

- 先校验每个样本的大小和 SHA-256。MoeGo 的两种解码都与 Go 标准库按值深比较。Zig 新旧解码器与 `std.json` 对照。对输入中有定义的所有字段、数组和嵌套值检查语义。W1 的 `group` 是两边均未建模的未知字段，仍需读取并验证。K128 对缺省字段沿用 Kephal 的默认值。
- 三种拥有字符串的模式在校验时覆盖输入，再序列化结果，检测悬空借用。另生成 17 个变体，打乱键顺序，改变文本、转义、数组长度和数字。变体只用于正确性检查。
- 每轮对各模式各测至少 1 秒，轮换样本和实现顺序，连续 6 轮，共 708 条计时。每次在独立进程预热。输入、进程启动、校验和输出序列化都不计时。Zig 的单次结果释放或 arena 重置计时，Go 使用 `testing.Benchmark` 和正常 GC。
- `copy` 是 16 项主验收，调用 `parse` 并指定 `.alloc_always`，底层直接使用 `std.heap.c_allocator`，每次创建和释放结果 arena。`borrow` 对 W1、W1t、W2 共 11 项用 `parseLeaky` 和可复用 arena，对照 `UnmarshalNoCopy`。调用者要保持输入有效且不可变。`history` 是 K128 单独验收。
- `pages` 和 `pages-history` 对应桌面应用的后台解码。调用同一个 `parse`，每次创建并销毁独立结果和 arena。应用生命周期内的 `Pages` 分配器在 `std.heap.c_allocator` 上保留的空闲块总计小于 16 MiB。64 字节至 256 KiB 之间按二次幂分级，每级最多保留一个。512 KiB 至 15.5 MiB 之间按 64 KiB 对齐，共用一个空闲位置。测试包含申请、复制和释放。只复用内存，不保留解析结果或结构索引。
- `owned` 和 `owned-history` 是额外的完整复制模式。`Pool.parseOwned` 只保留一个已归还的 arena，基准上限 16 MiB。结果之间不能共享活跃 arena。`pages` 和 `owned` 各自使用一个新的进程。旧版对照为不池化的复制路径，这两种模式相对旧版的变化同时包含分配策略和解析器变化。
- 对每个样本计算六个同轮 `Kephal_ns / MoeGo_ns` 的中位数，再取倒数作为速度倍数。中位耗时比小于等于 0.5 通过两倍验收，小于等于 0.1 达到十倍目标。`target_ns`、`goal_ns` 分别为 MoeGo 单项中位耗时的二分之一和十分之一，仅用于显示预算。`passing_rounds`、`goal_rounds` 分别记录达到两倍和十倍的轮数。任一必测项失败，整组失败。
- `verified.json` 记录编译版本、源文件和可执行文件摘要。`timings.csv` 是逐轮原始记录，`scores.csv` 是逐项汇总。`memory.csv` 记录连续两次解码中，底层分配器成功分配、调整大小的次数，以及峰值和释放结果后的保留字节数。这些是请求字节，不能直接等同于进程 RSS 或 Go 的 B/op。`pages` 的空闲容量上限为 16 MiB。两种池销毁后活跃字节数必须回到零。

## 随机文档的差分测试

在完整仓库或复测包根目录运行。使用固定种子生成 10 万份文档，包含长短文本、Unicode 转义、重复键、浮点数组、动态值和未知子树。测试还会随机插入、删除、替换字节或截断输入。对照 Zig 标准库检查跳过整份文档、类型化解码、借用与复制后的内容，以及浮点位模式。只核对正确性，不计入成绩。

```powershell
zig run -fllvm -lc -O ReleaseSafe -mcpu=native --dep timeline_json "-Mroot=scripts/json-bench/stress.zig" -O ReleaseSafe -mcpu=native "-Mtimeline_json=shared/src/timeline_json.zig"
```

在 Windows 上还可使用上文生成的 `portable-safe` 目录，链接实际参与计时的两个对象文件，用应用启动时的指令选择逻辑运行同一批测试。Linux x86-64 请把两处目标改为 `x86_64-linux-gnu`，对象文件后缀改为 `.o`。

```powershell
zig test "$portable/avx2.obj" "$portable/vbmi.obj" -target x86_64-windows-gnu -fllvm -lc -O ReleaseSafe --dep timeline_json "-Mroot=scripts/json-bench/stress.zig" -target x86_64-windows-gnu -O ReleaseSafe "-Mtimeline_json=$portable/timeline_json.zig"
```

## 公开语法测试集

使用 [JSONTestSuite 1ef36fa0](https://github.com/nst/JSONTestSuite/tree/1ef36fa01286573e846ac449e8683f8833c5b26a)。样本包含故意损坏的 UTF-8 和换行，请保留原始字节，使用 Git 时关闭自动换行转换。

```powershell
$suite = Join-Path $env:TEMP ("kephal-suite-" + [guid]::NewGuid())
git -c core.autocrlf=false clone --no-checkout https://github.com/nst/JSONTestSuite.git $suite
git -C $suite -c core.autocrlf=false checkout --detach 1ef36fa01286573e846ac449e8683f8833c5b26a
zig run -fllvm -lc -O ReleaseSafe -mcpu=native --dep timeline_json "-Mroot=scripts/json-bench/conformance.zig" -O ReleaseSafe -mcpu=native "-Mtimeline_json=shared/src/timeline_json.zig" -- "$suite"
```

其中 95 份 `y_` 必须接受，188 份 `n_` 必须拒绝。35 份 `i_` 允许实现自行决定，另有 22 份转换样本。对所有文档都核对完整输入校验、跳过单个值后是否到达文末、独立复制与借用模式的结果，并按[仓库锁定的 Zig 版本](../../.zigversion)的标准库对照键顺序、值类型、字符串、数字原文和浮点位模式。重复键分别测试取第一个值和取最后一个值。对复制模式先改写输入再比较。此组只检查正确性。

## 只复核原始记录

在本机生成数据后，对 `$results` 中的 `timings.csv` 运行以下命令。不同配置应分别使用对应的结果目录。

```powershell
$timings = Join-Path $results 'timings.csv'
python -B scripts/json-bench/gate.py $timings --mode all
python -B scripts/json-bench/gate.py $timings --mode copy
python -B scripts/json-bench/gate.py $timings --mode pages
python -B scripts/json-bench/gate.py $timings --mode borrow
python -B scripts/json-bench/gate.py $timings --mode all --require 10
python -B -m unittest discover -s scripts/json-bench -p 'test_*.py' -v
```

`gate.py` 默认以 2 倍验收，`--require 10` 单独检查十倍目标。两种命令都输出两条线的成绩。退出码 0 表示所选组全部通过，1 表示结果有效且存在未达所选标准的项目，2 表示原始数据不完整或非法。离线计分校验样本、轮次、时长和 CPU 一致性。完整的编译来源、可执行文件和输出正确性检查由 `prepare.py` 与 `run.py` 完成。重复执行用新的结果目录。

## 历史页和本地传输

以下两步在完整 Kephal 仓库运行，使用全新的合成数据目录，不需要用户数据库。两者独立于单核 JSON 验收。Windows 需按项目构建说明设置 MSYS2 FreeType 和 HarfBuzz 参数。`$prefix` 和 `$daemon` 分别为本机 UCRT64 前缀和已构建的 Kephal 守护进程路径。

```powershell
$frames = Join-Path $scratch 'frames'
Push-Location daemon
zig build bench-history -Doptimize=ReleaseFast "-Dhistory-snapshot-dir=$frames" --summary all
Pop-Location
Push-Location gui
zig build bench-snapshot -Doptimize=ReleaseFast "-Dhistory-snapshot-dir=$frames" "-Ddaemon-exe=$daemon" --search-prefix $prefix "-Dharfbuzz-prefix=$prefix" "-Dfreetype-import-lib=$prefix/lib/libfreetype.dll.a" "-Dharfbuzz-import-lib=$prefix/lib/libharfbuzz.dll.a" --summary all
Pop-Location
```

`bench-history` 用 38,400 条合成记录生成 300 MiB JSONL 和 KARC，检查解码一致性、抽取页面、增量与无变化快照，并输出预先编码的二进制帧。`bench-snapshot` 在本地连接上回放这些帧，用与 GUI 相同的 `Pages` 分配器分别计量传输、GUI 后台解码、状态合并和总时间。回放无变化快照后会检查时间线、静态数据和修订号是否保持不变。结果不包含守护进程查询、编码或界面绘制。

## 本机原生 GUI 构建

Windows 的通用打包脚本使用 ReleaseSafe 和通用 x86-64 目标，启动时选择可用的解码指令。要在支持相应指令集的测试机上复现本次原生 ReleaseFast 构建，可在完整仓库中准备好 GUI 依赖，沿用上面的 `$prefix`、`$daemon` 和 `$scratch`，将输出写入临时目录。

```powershell
$out = Join-Path $scratch 'gui-native'
Push-Location gui
zig build gui -Doptimize=ReleaseFast -Dtarget=x86_64-windows-gnu -Dcpu=native -p $out "-Ddaemon-exe=$daemon" --search-prefix $prefix "-Dharfbuzz-prefix=$prefix" "-Dfreetype-import-lib=$prefix/lib/libfreetype.dll.a" "-Dharfbuzz-import-lib=$prefix/lib/libharfbuzz.dll.a" --summary all
Pop-Location
```

原生构建使用本机 CPU 的指令集。请在构建机上运行，不要分发到指令集不兼容的机器。本文中的 JSON 耗时来自独立解码基准。应用构建和离线冒烟测试另行验证集成情况。
