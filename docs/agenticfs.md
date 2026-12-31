# 在 Kephal 中使用 agenticFS

**agenticFS 只有一个总开关，默认开启，适用于当前 Kephal 的所有现有项目和以后打开的项目。** 主目录就是 Kephal 打开的本地项目。第一次创建时保存一份可恢复的基线，此后同一基线上的工作区共享目录树和未变化的内容。需要执行命令时才准备真实的工作目录。关闭开关保留已有数据和运行中的任务。

## 从对话开始

使用包含这项改动的同版本 daemon 和 GUI。在 **设置 → 数据与存储 → 工作区** 中可关闭或重新开启 **agenticFS**，无需先添加项目。也可以在有写权限的对话中说「关闭 agenticFS」或「开启 agenticFS」。切换立即生效，重启后保留。使用不同数据目录的正式版和开发版各自独立。

项目仍可选择在本地目录工作或新建隔离工作区。所有项目的隔离工作区共用一个后端开关。早期保存的项目默认值 `worktree`、`agenticfs` 统一按“隔离”处理。现有对话保持实际后端。切换总开关不会迁移已有目录、改变检出位置、停止任务或清理缓存。已有的全局开关设置在升级后保留，包括手动关闭的选择。未保存全局设置时默认开启，忽略早期实验版的项目启用标记。

| 你说的话 | Kephal 和 Agent 的操作 |
| --- | --- |
| 创建一个新的工作区 | Agent 调一次 `workspace_new({})`。总开关打开时使用 agenticFS，关闭时使用原生 Git worktree。 |
| 从现在的改动再试一个方案 | 从当前工作区分叉。新增且未跟踪的源码需要点名。未知文件、私有配置和缓存留在原工作区。 |
| 切回上一个工作区 | 按绑定历史重新选择。原终端还活着且租约未换时，可以接回原分屏。 |
| 在这里构建，跑测试，尽量复用缓存 | Agent 读取项目的构建说明，选择对应工具支持的缓存参数，检查新程序、实际执行的测试和构建日志。 |
| 只预览合并 | 生成三方合并候选。子工作区默认合回父工作区，根工作区默认合回创建它的本地检出。 |
| 把验证通过的修改合回来 | 分别验证源与合并后的结果，检查冲突和目标变化。只有满足要求并获得写回授权才应用。 |
| 关掉 agenticFS | 所有项目的新隔离工作区恢复使用原生 worktree。已有工作区仍可选择、保存和导出。 |

用户无需记工具名。Kephal 向 Agent 提供意图说明和结构化操作，具体调用取决于所用模型及其权限。讨论功能不会触发客户端的关键词匹配。明确要求原生 worktree 时仍可指定。正在运行的 Agent 已持有旧目录，收到 `pending_next_turn` 后应停止在旧目录执行操作，下一轮在新工作区继续。GUI 的工作区菜单也可以创建、切换、生成目录和预览合并。

## 来源与隔离

- 新建对话或交接任务自动选择隔离后端时，Git 子目录、包含子模块或超过默认基线容量的仓库可改用原生 Git worktree。显式指定 `agenticfs`、已有父工作区绑定、已选定文件范围或自定义存储策略时会保留原有限制。存储和权限错误会直接返回。
- 没有提交的文件夹若沿用项目的隔离偏好，仍按旧版行为在原目录创建普通对话。显式要求隔离时不会静默改用原目录。需要隔离这类项目时，请先通过 `import_files` 指定允许使用的源码。
- 开启总开关后，未指定存储策略的新项目使用 `native`。AgenticFS 直接管理不可变目录树、分支和三方合并。`WorkspaceFormat=native_v2` 的运行目录没有 `.git`。项目如依赖 Git 生成版本号，可显式传版本参数。必须在隔离目录中操作 Git 时可显式选用 `copy`。
- Git 项目默认只读导入本地 HEAD。相同提交复用一次基线。普通文件夹使用 `import_files` 指定允许导入的相对路径，再从同一主目录创建时复用路径清单，重新核对磁盘内容。后续可直接从已有快照分叉。原生分支的创建、编辑和合并不创建 Git 分支或临时提交。
- 已保存的 `copy`、`borrow` 策略和 `git_v1` 工作区保持兼容。`copy` 使用独立浅层 Git 基线及私有仓库。要让新建的主目录分支使用原生存储，可运行 `kephal workspace configure '{"protection":"native"}' --project-id "$P"`。从旧工作区分叉会沿用原格式。
- 选用 `include_local_changes` 时分别记录暂存区与工作文件。传入 `new_files` 可单独选取允许加入的未跟踪源码。默认不扫描导入整个未跟踪目录。非 Git 项目或未产生提交的仓库需用 `import_files` 明确列出可用源码。
- `borrow` 会在源仓库创建专用保留引用，需要用户明确授权。它依赖原仓库，原项目离线时不能保证读取。仍有借用依赖时保留运行目录。解除借用可先用 `detach` 建立独立副本再移除该条引用。
- 默认拦截部分常见凭据和私有文件名，包括 `.env.*`、`private-config.json` 和 `local.db`。这只是名称防护，不能识别所有秘密。确需版本化的示例文件可以由宿主配置精确路径 `{"approved_sources":["config/.env.example"]}`。设置空数组撤销。不要批准真实凭据。
- 快照权限由宿主和原有沙箱共同约束。使用同一操作系统身份运行的全权限进程仍可能直接访问其他目录。工作区分离本身不提供对恶意进程的安全边界。

## 使用 CLI 检查

以下命令使用支持该功能的 `kephal` 二进制。`T` 为对话 ID，`P` 为项目 ID。示例按需选用。宿主 CLI 会解析一次当前绑定，脚本可以用 `--binding` 固定上次读取的令牌。重试同一次操作使用相同参数和 `--command-id`。

```sh
kephal workspace status
kephal workspace enable
kephal workspace new --thread-id "$T"
kephal workspace status --thread-id "$T"
kephal workspace files '{"action":"list"}' --thread-id "$T"
kephal workspace files '{"action":"read","path":"src/main.zig"}' --thread-id "$T"
kephal workspace files '{"action":"changes"}' --thread-id "$T"
kephal workspace activate --thread-id "$T"
kephal workspace checkpoint '{"name":"编译通过"}' --thread-id "$T"
kephal workspace switch previous --thread-id "$T"
kephal workspace switch local --thread-id "$T"
kephal workspace disable
```

`status` 返回总开关 `control.enabled` 和修订号 `control.revision`。指定项目或对话后，还能看到工作区和项目的存储选项 `policy`。`enable` 与 `disable` 都作用于全部项目。通过对话发起时，Kephal 仍检查调用者的权限和当前绑定。切换开关与修改项目存储选项要分开调用。

`new` 每次都会创建或选择工作区，可按需指定下列参数。

| 参数 | 效果 |
| --- | --- |
| `{"name":"变体 B","enter":false}` | 只建立分支，保持当前选择 |
| `{"mode":"agenticfs"}` | 要求使用 agenticFS。总开关关闭时返回 `AgenticDisabled`，不能临时绕过 |
| `{"mode":"worktree"}` | 仅本次使用原生 Git worktree |
| `{"source_id":"","include_local_changes":true,"new_files":["src/new.zig"]}` | 从主目录继承已跟踪修改和指定的新增文件 |
| `{"checkpoint_id":"…"}` | 从已保存的检查点分叉 |
| `{"import_files":["src/main.zig","build.zig"]}` | 为非 Git 或尚无提交的项目选择源码 |

`files` 支持按路径列出、搜索、读取、比较和批量修改。编辑时填写刚读到的 `revision` 和每个路径的 `expected_digest`。只有已经确认不存在的路径使用空摘要。一次操作的任何前提过期都会阻止发布。对磁盘上用 Shell 新增的源码，可以在检查点、挂起或预览时显式传入 `new_files`。同时运行的终端或无法协调的外部编辑器可能阻止分叉，此时可以使用已保存的检查点。

## 大文件存储

新文件正文与分块写入项目的 `objects-v2/`。首次导入时，多个文件的独立 Zstd 帧可以共享一个对象文件。支持同卷写时复制时，默认优先为至少 128 KiB 的普通文件保留独立 inode 的只读克隆。后续修改按内容去重，未改动的目录节点共享。反复对大文件做小改动时，可以给项目单独配置分块压缩。此项仅影响新内容的存储方式，不改变总开关。

```sh
kephal workspace configure '{"chunk_large_files":true}' --project-id "$P"
```

开启后，新写入的至少 128 KiB 的文件可按内容切成大小约 8–32 KiB 的块，尾块可以更短。相同块在项目内只保留一份。整文件压缩已经足够小时会保留整文件。清单按顺序保存长度和内容摘要，每块独立压缩，读取和清理前会验证块与完整文件。切回 `false` 只影响新写入。旧对象无须转换，继续可读。初次分块可能增加开销，适合先用下方基准比较。此开关不会对编译器正在使用的文件做分块。

## 构建和空间管理

使用项目已有的构建与测试命令。Agent 根据工具、版本、编译目标、模式、锁文件和参数决定能否复用。Kephal 给运行时提供工作区独占的 `KEPHAL_BUILD_CACHE`，也可通过 `workspace_cache` 申请更细粒度的目录。工具需要实际使用该目录才会受 Kephal 的缓存预算管理。工具原有的下载缓存和全局设置保持原样。

```sh
kephal workspace cache '{"profile":{"tool":"zig","version":"0.18.0-dev.2038+a539e62dd","target":"aarch64-macos","mode":"Debug","inputs":"example-v1"}}' --thread-id "$T"
kephal workspace maintain --project-id "$P"
```

将示例的 `inputs` 替换为构建相关输入的非敏感指纹。返回的 `path` 是已分配的私有目录。`existing` 只表示目录已经存在。需要干净对照时可在同一 profile 传入 `"fresh":true`。实际命中以工具输出、新程序与测试结果为准。

- [Zig 0.18-dev](../.zigversion) 可以按项目情况传 `--cache-dir "$CACHE/compile" --pkg-dir "$CACHE/packages" --prefix "$OUTPUT"`。Cargo 可以对单次命令设置 `CARGO_TARGET_DIR="$CACHE/target"`。CMake 项目可通过 `-B "$CACHE/build"` 使用独立构建目录。这里的 `CACHE` 是上一步的路径，`OUTPUT` 是独立输出目录。其他工具遵从各自的规则，尤其要分别处理下载缓存、增量产物和最终输出。
- 各工作区的可写构建目录分开。切回原工作区可复用原路径。跨工作区、换工具链、改目标、重建文件或更换依赖后都可能重新编译。不要强行回填旧时间戳。
- 工作树里的 `.zig-cache`、`target`、`zig-out` 或其他未知输出不会因为名称像缓存就被自动删除。若需要回收这些空间，请预先使用受管的目录或显式保留产物。

### 挂起与恢复

只有在确认所有外部写入者已经停止后，宿主才可添加 `--exclusive`。系统仍会检查已知的 Shell、后台任务和运行租约。下面四种方式按需选择。

```sh
kephal workspace suspend --thread-id "$T"
kephal workspace suspend --exclusive --thread-id "$T"
kephal workspace suspend '{"keep_sources":true}' --exclusive --thread-id "$T"
kephal workspace suspend '{"private_files":[".env.local","config/local.json"]}' --exclusive --thread-id "$T"
```

| 结果 | 磁盘与恢复行为 |
| --- | --- |
| `retained` | 已知或可能仍有使用者，存在未知项目，或无法安全迁移。保留原现场和使用权，查看 `retained_reason`。 |
| `suspended` | 默认优先节省空间。确认可恢复后释放受管源码文件，保留目录身份。旧工作区的私有 `.git` 也会保留。下一次激活会核对并恢复。 |
| `suspended` 且 `kept_sources=true` | 保留源码文件身份和时间戳，缓存同样可按预算回收。适合再次构建的工作区。挂起期间的快照修改在恢复时增量应用。 |

`private_files` 与 `keep_sources` 可同时使用。只支持由宿主点名的普通、未跟踪 UTF-8 文本文件，最多 128 个，每个最多 4 MiB。原文件通过同卷改名进入该工作区的私有目录，保留 inode 和权限。私有文件内容不进入 Git、可共享源码对象、导出或子分支。未知文件、数据库、WAL、特殊文件、无法确认的权限与扩展属性会阻止释放。恢复遇到新出现的同名文件会停止，保留两边。未核实的系统保守保留目录。

恢复使用 `kephal workspace activate --thread-id "$T"`。激活会发放新租约。之后按工作区 ID 切换或继续对话。关闭开关不要求先挂起。

## 合并、冲突和恢复

`target` 默认为 `origin`，子分支合回父工作区，顶层分支合回主目录。传 `{"target":"main"}` 可让子分支直接合回主目录。默认只取子分支自己的增量。如果同一路径依赖尚未合入的父分支修改，会返回 `ParentChangesRequired`。明确需要一起合入时，使用 `{"target":"main","include_parent":true}`。这几个目标和范围各自保存合并进度。

原生主目录预览先检查实际改动的路径。`partial=true` 表示只读取了相关路径，不能据此证明整个项目可以编译。验证时再冻结完整授权文件树，重新比对预览中的写入范围。同一文本的不同区段可自动合并。行级算法有大小和编辑距离上限，冲突、二进制分歧或超过上限时保留各版本供核对。

预览、验证、写回是独立操作。任何一步发现输入过期，先重新获取状态和预览。下面以只合入两个文件为例。若需要包含所有源码变化，省略 `paths`。明确选择时 `paths` 必须是非空数组，传 `path`、`null` 或未知参数会被拒绝。若要包含在运行目录新增且未跟踪的文件，还需填写 `new_files`。

```sh
kephal workspace preview '{"paths":["src/a.zig","src/b.zig"]}' --thread-id "$T"
kephal workspace files '{"action":"inspect","candidate_id":"候选ID","path":"src/a.zig"}' --thread-id "$T"
```

`inspect` 仅返回该候选涉及的路径。可核对 `base`、`source`、`target`、`merged` 四个版本。二进制和超过 1 MiB 的文件省略正文。若存在冲突，为每个冲突路径指定一次处理决定，生成新候选。

```sh
kephal workspace preview '{"candidate_id":"冲突候选ID","resolutions":[{"path":"src/a.zig","take":"text","content":"处理后的完整文件内容\n"}]}' --thread-id "$T"
```

`take` 支持 `source`、`target`、`base`、`delete` 和 `text`。选用前 3 种时该版本须存在。手动解决冲突必须重新验证。重命名引起候选越过授权路径时，系统会拒绝该范围。先核实新旧路径，再重新确定范围。

将 `C` 设为最终候选 ID，并提供该项目实际的验证命令。命令以参数数组传入，工作目录是各自的临时项目根。示例适用于根目录有测试入口的 Zig 项目。查看源验证、冲突与候选验证三项结果，用户授权写回后再执行最后一条。

```sh
kephal workspace verify "$C" '{"argv":["zig","build","test"]}' --thread-id "$T"
kephal workspace apply "$C" --confirm --thread-id "$T"
```

源验证使用选定范围组成的源码树，候选验证使用合入目标当前内容后的完整结果。两份临时目录相互独立，不附带工作区私有文件或原来的可写构建缓存。需要私有服务、凭据或未声明输入的检查可能无法通过。只有用户没有要求验证时才可显式选择 `require_validation:false`。相同输入上实际执行失败的命令必须分别重跑通过。换一个过滤条件、只跑构建或重做预览，都不会清除其他失败。`validation_blocked` 表示仍有阻止写回的验证。系统只保存命令摘要和可执行程序名，记下需要重跑的命令时避免写入凭据。

写回只处理目标与候选的差异，不自动提交、推送、暂存或重置。成功后仅更新已经整合的来源基点，其余修改留待下次处理。预览状态反映上次观察，外部程序修改磁盘文件后可能尚未刷新。应用前会重新核查实际目录、分支、索引和涉及的文件。外部不受管写入者仍有竞态窗口，应先停下这类写入。

文件系统不支持整个多文件写回的一次原子替换。若中断，查看 `status.recovery`，回到发起合并的工作区，在确认要回退后执行以下命令。这里的 `J` 是日志 ID。

```sh
kephal workspace recover "$J" --confirm --thread-id "$T"
```

恢复只处理原值或本次计划写入的值。出现第三方内容、权限变化、检出被替换或索引变化时停止。保留冲突双方，先处理第三方修改。已成功发布的合并不能用这条命令撤销。

## 用量、清理与退出

缺省每个项目最多保留 2 GiB **空闲**托管构建缓存，保留 256 MiB 磁盘余量，初次基线默认上限为 1 GiB。活动缓存、独占运行目录、私有数据、Git 和导出都可能额外占用空间。预算不是项目总磁盘限额。快速状态中的 `unmeasured_active` 表示尚未遍历的活动目录数。完整 `maintain` 再测量占用。

```sh
kephal workspace configure '{"idle_cache_bytes":536870912,"reserve_bytes":268435456}' --project-id "$P"
kephal workspace maintain --project-id "$P"
kephal workspace maintain '{"collect":true,"compact":true}' --project-id "$P"
kephal workspace maintain '{"global_cache":{}}' --project-id "$P"
kephal workspace maintain '{"global_cache":{"idle_cache_bytes":2147483648},"collect":true}' --confirm --project-id "$P"
kephal workspace maintain '{"global_cache":{"reset":true},"collect":true}' --confirm --project-id "$P"
```

- 无参数 `maintain` 只检查。`collect` 回收未被引用的源码对象和超出策略的空闲缓存。加 `compact` 时会检查可用空间再压实 SQLite。清理缓存不会授权删除用户数据。
- `global_cache` 是整个 Kephal 数据目录的可选空闲预算。设置时先确认会影响同一数据根的其他项目。跳过忙碌或无法确认的目录，后续可重试。设为零代表不留空闲缓存，`reset` 撤销总预算。
- 需要退出时用 `kephal workspace export --thread-id "$T"` 将当前源码与暂存版本导出到返回的独立仓库。另行保留私有文件、业务数据库、引用和 stash。导出成功不会自动清空工作区。
- 宿主显式释放对象需要先预览。可选 `kind` 为 `workspace`、`candidate`、`checkpoint`、`base` 或 `detach`。第二次传同一对象和预览返回的 `proof`，再加 `--confirm`。任何依赖、版本或身份变化都可能阻止操作。

```sh
kephal workspace maintain '{"release":{"kind":"workspace","id":"工作区ID"}}' --project-id "$P"
kephal workspace maintain '{"release":{"kind":"workspace","id":"工作区ID","proof":"上一步的凭据"}}' --confirm --project-id "$P"
```

当前只支持释放未激活、已解除绑定且无引用的逻辑工作区。存在独有修改时需先完成可复核的导出。已经生成独立 Git 目录的工作区会保留该目录，挂起可释放可重建源码及符合预算策略的缓存。不能直接删除数据目录、SQLite WAL 或借用引用来代替退出流程。

## 宿主与格式边界

- 总开关和操作回执保存在 `<dataDir>/agenticfs/control/agenticfs.sqlite`。只查询默认状态不会创建数据库。变更总开关时不遍历项目目录，也不需要打开源码仓库。
- 项目数据保存在 `<dataDir>/agenticfs/projects/<项目 ID 的 SHA-256>/` 下。每个项目以独立文件锁串行协调，`agenticfs.sqlite` 记录分支、目录树、摘要、定位信息、绑定、日志和恢复清单。每个新文件对象或分块的定位值为 76 字节，包括格式、对象文件名、偏移和长度，不含 SQLite 的键和页开销。先同步对象文件和父目录，再提交引用。失败时未引用的对象可由 `maintain` 核对和回收。只要对象文件内还有一个被引用的帧，就会保留整个文件。旧库中的内联正文继续兼容读取。备份须包含完整项目存储，不能单独复制数据库。关键事务使用 WAL、FULL 和外键检查，macOS 另检查 fullfsync。原对话数据库的同步配置保持不变。内置 SQLite 的补丁来源见 [SQLite 说明](../third_party/sqlite3/KEPHAL.md)。
- 使用 [Zig 0.18-dev](../.zigversion)。纯文件夹的原生操作可在无 Git 环境中完成。导入和写回 Git 项目仍需本机 Git 核对版本、检出身份及索引。可用 `configure '{"native_clone":false}'` 禁用克隆。macOS 与 Linux 支持在文件系统允许时使用写时复制，其他情况回退到压缩对象和独立副本。
- `export` 导出原生工作区时返回 `path`。导入过 Git 仓库且暂存版本不同于工作版时，另返回 `index_path`，两份目录均无 `.git`。释放工作区前会重新核对导出的版本。
- 单个文件内容最多 64 MiB，普通文本读取接口最多 4 MiB。拒绝越界链接、保留路径、部分不明确的 Unicode 名称、特殊索引状态、Git 子模块和会改变检出内容的过滤器。任意外部写入、平台 ACL 与链接语义仍需按平台验证。
- 本版不跨工作区转交使用过的可写目录，不挂载 LayerFS、FSKit、OverlayFS 或 ProjFS。挂载、跨分支构建缓存移交、冷缓存压缩和细粒度差量编码仍按[设计计划](agenticfs-plan.zh-CN.md)独立评估。


<a id="measurements"></a>

## 如何复现实测

在仓库根目录运行。使用已包含 agenticFS 的 daemon。以下例子把二进制安装到临时前缀，避免替换正在运行的应用。

```sh
prefix="$(mktemp -d)"
(cd daemon && zig build --prefix "$prefix")
kephal_bin="$prefix/bin/kephal"
python3 -B scripts/bench-agenticfs.py --kephal "$kephal_bin" --native-first-runs 30
python3 -B scripts/bench-agenticfs.py --kephal "$kephal_bin" --native-runs 30 --folder
python3 -B scripts/bench-agenticfs.py --kephal "$kephal_bin" --count 100
python3 -B scripts/bench-agenticfs.py --kephal "$kephal_bin" --count 100 --edits
python3 -B scripts/bench-agenticfs.py --kephal "$kephal_bin" --count 100 --edits --chunked
python3 -B scripts/bench-agenticfs.py --kephal "$kephal_bin" --count 100 --build
(cd daemon && zig build test-agenticfs --test-timeout 120s --summary all)
```

[脚本](../scripts/bench-agenticfs.py)支持 macOS 和 Linux。每次用 Git 归档当前 **已提交的 HEAD** 到隔离目录，创建新的 Git 仓库、HOME、数据目录和 daemon。不读取本地未提交工作，不需要模型服务。按行输出 JSON。默认只测创建，`--edits` 做独立修改和读回，`--build` 需要 [Zig 0.18-dev](../.zigversion) 和额外的临时编译空间。脚本会清理它的临时目录。示例中自行创建的 `prefix` 会保留编译好的测试程序。

`--native-first-runs` 每轮重建样本、存储和 daemon，测已连接 MCP 的首次创建与进入。`--native-runs` 在同一项目内重复分叉、预览和已明确关闭验证的写回，另测激活。`--folder` 在样本准备后移除 `.git` 并清空可执行路径。`--no-clone` 可复测禁用克隆的开销。[原生分支实测与边界](agenticfs-native-branches.zh-CN.md)单独记录新实现数据。

### 早期 Git 基线的分叉与存储

下列数字来自本机 macOS arm64、APFS、Kephal 源码 `ca032d4` 的单轮样本。此处及以下构建数据来自原生分支切换前的实验版本。该版归档有 840 个文件，约 39.12 MiB。默认浅副本策略下，第一个工作区及基线约 12.17 MiB。另建 99 个逻辑分支增加 **640 KiB**。两组都没有分配运行目录。

每个工作区给一份 394,359 字节的 `daemon/src/core/actor.zig` 追加不同的单行注释。以下增量从 100 个空分支都已建好时开始计算。时间包含调用 CLI、切换绑定和编辑。

| 存储 | 对象、清单和树净增 | SQLite 页净增 | 数据目录 `du` 净增 | 100 次修改 |
| --- | ---: | ---: | ---: | ---: |
| 整文件 Zstd | 8,175,598 B | 9,879,552 B | 10,813,440 B | 13.06 秒 |
| 内容定义分块 | 692,890 B | 2,273,280 B | 2,424,832 B | 14.52 秒 |

该负载下，分块减少了约 **77.6%** 的目录增量。表中三列是同一组数据的不同统计口径，不能相加。它们不含单独的对话库、激活后的 Git 和编译缓存。文件系统分配粒度与共享块会影响 `du`。这项结果不推断所有项目的压缩率。

另一次有 871 个文件的开发快照实测中，启用原生克隆后 870 个文件与本地源共享了 APFS 数据块，源码文件的私有数据从 43,438,080 B 降至 24,576 B。这里按 APFS 的私有数据属性计量，不含目录元数据。给克隆出的 SQLite 源文件追加内容后，本地源保持原样。

### 实际构建

`--build` 将每次安装放入空输出目录，并强制运行带 `workspace` 过滤条件的 daemon 测试。A 和 B 共用本轮的 Zig 全局缓存，专用编译目录互相独立。B 新增版本标记与一项测试。B2 再次修改标记和对应断言。两个 B2 对照使用同一快照根、工作路径和缓存路径。

| 场景 | 准备或恢复 | 构建及运行测试 | 测试数 | SQLite 编译 |
| --- | ---: | ---: | ---: | --- |
| A，全局及本地缓存均空 | 2.015 秒 | 110.481 秒 | 41 | 重新编译 |
| A，立即重建 | 已激活 | 1.064 秒 | 41 | 命中 |
| B，与 A 并行，首次构建 | 2.295 秒 | 48.648 秒 | 42 | 重新编译 |
| B，保留源码并重启 daemon | 0.538 秒 | 0.930 秒 | 42 | 命中 |
| B2，挂起时修改源码 | 1.035 秒 | 29.805 秒 | 42 | 命中 |
| B2，保留源码再恢复 | 0.553 秒 | **1.060 秒** | 42 | 命中 |
| B2，释放源码再恢复 | 2.220 秒 | **46.540 秒** | 42 | 重新编译 |
| 切回 A | 已激活 | 1.002 秒 | 41 | 命中 |

B2 两次挂起分别耗时 1.296 和 1.806 秒。释放源码移除了 41,016,629 个逻辑字节，实际释放量受共享数据块影响。两次恢复都得到了预期版本并实际运行了 42 项测试。保留源码重建时程序哈希与原程序一致。释放源码后重建时，二进制文件的整体哈希发生变化。此处验证的是行为与测试结果，不承诺逐字节可复现。

其他场景使用独立的临时样例验证。Rust/Cargo 1.97.1 在离线小项目中修改主程序后报告依赖 `Fresh`，运行得到新标记和两项通过的测试。CMake 4.1.2 与 Ninja 1.13.1 只重编变动的 C++ 源文件，保持源码后重启时无需重编，CTest 实际运行且程序输出与干净对照相同。不同语言的缓存兼容性仍由构建工具和项目决定。

### 验证边界

- 在本机测试了真实 daemon 的 CLI、MCP、Shell 分屏、切换、关闭后访问、双重验证、部分合并与中断回滚。暂停 Git 读取基线期间，分别执行全局关闭、关闭再开启，两个旧请求都返回 `AgenticPolicyChanged`，工作区和新绑定均未发布。模拟过 SQLite 写满、进程终止和共享块损坏。硬件断电仍需设备级验证。
- 在没有项目的情况下用 GUI 测试框架点击开关，覆盖 740×560 和 1180×820 两种窗口尺寸。macOS 隔离桌面实例验证了 CLI 与 MCP 切换后，GUI 接收的全局修订与 daemon 一致。Linux 和 Windows 仅做 daemon 交叉编译检查，未在对应设备运行。上述数据为本机单次观测，未做多平台分位数测量。
