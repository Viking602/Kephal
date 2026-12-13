# 无界面有界 DAG 编排详细设计：Agents as CLI / Files + Daemon + MCP + OSC 7501

> **状态**：详细设计定稿（待评审后进入编码）· 已按 2026-12-06 评审修订，见第 12 节  
> **日期**：2026-12-06  
> **关联模块（纯 Zig 实现）**：`daemon/src/tern_dag` · `daemon/src/core` · `daemon/src/store` · `daemon/src/mcp` · `daemon/src/pty` · `daemon/src/browser` · `daemon/src/sandbox` · `gui/src/views/studio`  
> **说明**：本文其余 `internal/*` 与 `*.go` 路径指向已移除的 Go 实现，仅作历史对照。

---

## 1. 核心目标与设计哲学

### 1.1 我们真正要解决的问题：主 Agent 上下文窗口零污染

在复杂工程任务（PR 双盲验收、复现-修复-回归循环、双轨契约实现）中，如果让主 Agent 直接在自己的会话里逐步调度子任务、阅读编译报错、反复跑测试和审查，中间数十轮的工具输出、错误堆栈与大段 Diff 会迅速污染主 Agent 的上下文窗口，导致注意力退化与 Token 暴涨。

本方案将 **有界 DAG（Bounded Workflow）** 与 **单节点插件（Node Plugin）** 统一封装为**上下文隔离的黑盒执行单元**。对主 Agent（Claude Code、Codex、Pi、AGY 或人类开发者）而言，跑完一套包含 5 个异构 Agent、3 轮自动打回重修、消耗 20 万 Token 的工作流，**看起来只是一次普通的 CLI 命令调用（Agents as CLI）或一次原子的 MCP Tool 调用**。

### 1.2 四大核心机制与分工

| 维度 | 机制设计 | 解决的核心矛盾 |
|---|---|---|
| **Agents as CLI** | `kephal flow run <id>` 与 `kephal node run <id>` 跑完整个有界图后退出（推荐作为后台命令运行）；`stdout` 首行输出受理回执（`status: started` 与 `run_id`），结束时**只输出最终精炼摘要 + 出口端口 + 产物文件路径** | 主 Agent 像调 `git` / `make` 一样调用复杂工作流，中间过程 0 噪音进入管道 |
| **Agents as Files (`MD + JSON`)** | 每个工作流与节点插件都是目录包：`flow.json`/`node.json` 给 GUI 画布和引擎无损读写；`FLOW.md`/`NODE.md` 给主 Agent 提供 20 行自解释调用契约；运行期重负载全部落盘为文件 | Git 可随项目版本化、GUI 可视化编辑无损、主 Agent 发现能力与按需 `read_file` 极省上下文 |
| **Daemon + 双向 MCP** | **向内**：Daemon 唯一持有状态机，节点用 `adapter.Execute` 在独立临时子会话执行，通过内部 `dag_node_result` MCP 结构化上报端口；**向外**：`kephal mcp --external` 把工作流/节点暴露为 MCP Tool，调用采用“受理回执 + 完成通知”两段式（见第 9 节） | 既不依赖各 CLI 格式不一的 `--json-schema`，也不逼主 Agent 轮询 `start/wait/status` |
| **OSC 7501 + 系统通知** | CLI 将进度与阻塞态直接写向控制终端 `/dev/tty`（及内置终端 `KEPHAL_PANE_ID` 镜像），完全绕过 `stdout`/`stderr`；遇 `human` 门禁触发 XDG 系统级通知，超时未响应自动降级返回给主 Agent | 彻底解开「管道静默防污染」与「人类在终端实时看到节点跳动和审批提醒」的死结 |

---

## 2. 总体架构与数据流

```
┌───────────────────────────────────────────────────────────────────────────────┐
│ 调用方：主 Agent (Claude / Codex / Pi / AGY) 或 人类终端                      │
│                                                                               │
│   入口 1 (Agents as CLI):  kephal flow run pr_merge --goal "..."              │
│                            kephal node run readonly-code-review --goal "..."  │
│   入口 2 (Agents as Files): 读 .kephal/flows/pr_merge/FLOW.md 了解契约并调用  │
│   入口 3 (Atomic MCP Tool): kephal mcp --external -> 调 flow_pr_merge(...)    │
└───────────────┬───────────────────────────────────────────▲───────────────────┘
                │ IPC (Unix Socket 0700 / Win Named Pipe)   │
                │                                           ├─ stdout / Tool Return (给主 Agent):
                │                                           │    精炼结论 (<=500字) + 端口 + 文件路径
                │                                           │    exit 0(完成) / 2(等待交接) / 3(负面结论) / 1(失败)
                │                                           │
                │                                           └─ /dev/tty 带外通道 (给人 & 终端 UI):
                │                                                OSC 7501 分层进度 & blocked 徽章
                ▼                                                + XDG / 原生系统桌面通知
┌───────────────────────────────────────────────────────────────────────────────┐
│ Kephal 常驻 Daemon (与 GUI 生命周期解耦，持有唯一 DAG 状态机与 SQLite)        │
│                                                                               │
│   ┌───────────────────────────────────────────────────────────────────────┐   │
│   │ DAG 调度引擎 (internal/app/dag_engine.go)                             │   │
│   │  • 拓扑就绪计算 / Join 汇合 / 有界回环重置 (MaxLoops) / 崩溃恢复      │   │
│   │  • Run 产物目录管理 (.kephal/runs/<run_id>/...)                       │   │
│   └───┬──────────────────┬───────────────────┬────────────────────────┬───┘   │
│       │ Agent 节点       │ Shell/Exec 节点   │ System-1 门禁节点      │ Human │
│       ▼                  ▼                   ▼                        ▼       │
│  adapter.Execute    workspace.Verify    judge.Manager           挂起等待审批  │
│  (独立隐藏 Thread   (退出码 / JSON       (/v1/systemone          • XDG 通知   │
│   + 改动归属校验)    解析出口端口)        mude-1.0 概率路由)     • OSC 7501   │
│       │                                                          • 超时转 B   │
│       └──► 节点内 kephal mcp (Run Token 鉴权) ──► tool.dag_node_result        │
└───────────────▲───────────────────────────────────────────────────────────────┘
                │ IPC (events 长轮询 + dag.workflow.save / dag.run.resolve)
┌───────────────┴───────────────────────────────────────────────────────────────┐
│ Kephal GUI (纯客户端：编辑 MD+JSON 模板、实时给画布节点上色、点击放行门禁)    │
└───────────────────────────────────────────────────────────────────────────────┘
```

### 2.1 三条核心架构铁律

1. **Daemon 唯一持有编排状态**：拓扑推进、分支路由、`max_loops` 计数、人工门禁挂起全部在 Daemon 内存中推进并实时落库 SQLite。Agent 只负责完成单个节点的局部指令并汇报出口端口。
2. **单节点即一节点工作流（Unified 1-Node Graph）**：`kephal node run <plugin>` 在引擎内部直接构造一个仅含单节点的瞬态 `DAGWorkflow` 投入同一套调度器运行，100% 复用沙箱控制、产物落盘、OSC 7501 带外状态与超时恢复，不维护两套执行栈。
3. **GUI 退化为纯客户端**：关掉 GUI 窗口默认不停止 Daemon；GUI 通过同一组 `dag.*` RPC 和 `events` 流观测运行并处理人工门禁。

---

## 3. Agents as Files：`MD + JSON` 包规范与磁盘布局

现有代码（`internal/tern/nodes.go`）已采用 `<dataDir>/nodes/<id>/node.json` + `prompt.md` 的目录结构。本设计将该模式对称扩展到 **工作流（Flows）** 与 **项目级目录（`.kephal/`）**，形成统一的 `MD + JSON` 双文件规范。

### 3.1 搜索优先级（Resolution Order）

当 CLI 或引擎解析标识 `<target>` 时，按以下顺序查找：
1. **显式路径**：若包含 `/` 或以 `.` 开头（如 `./.kephal/flows/pr_merge` 或 `./my_flow.json`），直接按文件系统路径加载；
2. **当前项目级目录**：`<project_root>/.kephal/flows/<id>/`（单节点查 `<project_root>/.kephal/nodes/<id>/`）——**可提交进 Git 随仓库共享**；
3. **用户全局目录**：`<dataDir>/workflows/<id>/`（向下兼容现有单文件 `<dataDir>/workflows/<id>.json`；单节点查 `<dataDir>/nodes/<id>/`）；
4. **内置目录（Built-in）**：`pr_merge`、`bug_fix`、`feature` 及内置节点插件。

**项目级包的信任规则**：
- 项目级包来自仓库内容，可能包含 `host` 模式脚本。首次使用前，必须由人执行 `kephal flow trust <id|path>`。该命令只接受交互式终端（stdin 是 TTY）或 GUI 确认，主 Agent 不能通过管道调用它。
- Daemon 把受信任包的目录内容哈希记录在 `<dataDir>/trust.json`。包内容变化后信任失效，需要重新确认。
- 未受信任的项目级包不参与解析。CLI 在 stderr 提示一次，然后继续查找用户全局目录与内置目录。
- `kephal mcp --external` 只注册受信任的包。
- 信任规则防的是仓库内容在人不知情时被执行。它不防同一用户下主动绕过的本机进程，因为这类进程本来就能执行任意命令。

### 3.2 工作流包结构（`flows/<id>/`）

```text
.kephal/flows/pr_merge/
├── flow.json      # 机器真源：完整拓扑、节点属性、画布坐标、join 与 max_loops（GUI 无损读写）
└── FLOW.md        # 接口说明书：给主 Agent 与人类阅读的黑盒调用契约（约 20~40 行）
```

#### `FLOW.md` 规范示例
`FLOW.md` 只暴露**黑盒外部契约**（什么时候该调它、传什么参数、返回什么端口），**故意不写入内部各节点的长 Prompt**，避免主 Agent 扫描目录时预载入无关细节：

```markdown
---
id: pr_merge
name: PR Merge 双盲验收流
inputs:
  - name: base_branch
    type: string
    default: main
    description: 对比基准分支
terminal_ports: [merged, rejected, dispute]
success_ports: [merged]
---

# PR Merge 双盲验收流

对当前分支执行「契约冻结 → 黑盒回归测试 & 强模型只读审查 → System-1 门禁路由（自动打回白盒修复，最多 3 轮）→ 人工合入终审」完整闭环。

## 调用方式

```sh
kephal flow run pr_merge --goal "验收 session 分层存储改动" --prop base_branch=main
```

## 返回端口说明
- `merged` (exit 0)：全部测试与审查通过，且已完成人工终审放行。
- `rejected` / `dispute` (exit 3)：人工驳回或测试用例本身存在契约争议，详见返回路径下的 `review.md`。
```

- **双向同步规则**：GUI 画布在保存 `flow.json` 时，若 `FLOW.md` 不存在则自动生成；若已存在则仅更新 YAML Frontmatter 中的 `id`、`name`、`inputs`、`terminal_ports`、`success_ports` 元数据，保留正文手写说明与手写字段（如 `mcp_tool`，见 9.2）。
- **可选可执行脚本包装（Executable Shim）**：提供 `kephal flow shim <id> [--dir ./scripts]` 生成带 `+x` 权限的极薄脚本（`#!/usr/bin/env sh` → `exec kephal flow run pr_merge "$@"`），满足纯脚本化调用习惯。

### 3.3 单节点包结构（`nodes/<id>/`）

在现有 `nodes/<id>/` 基础上增加 `NODE.md` 对外契约文件，与内部执行体物理分离：

```text
.kephal/nodes/readonly-code-review/
├── node.json      # NodePlugin 声明（runner、sandbox、mounts、inputs、outputs、properties）
├── NODE.md        # 给主 Agent 看的 15 行黑盒调用说明（输入参数与出口端口）
└── prompt.md      # 给被调子 Agent 看的内部系统指令（或 entrypoint.sh / question.txt）
```

### 3.4 运行期黑板目录（Run Blackboard Layout）

每次运行（无论多节点 Flow 还是单节点 Node）分配独立目录，承接所有重负载输出：
- 默认位置：`<project_root>/.kephal/runs/<dag_run_id>/`（自动确保 `.kephal/runs/` 写入 `.kephal/.gitignore`）；若无关联项目或工作区只读，则落在 `<dataDir>/dag-runs/<dag_run_id>/`。

```text
.kephal/runs/dag-8f2a9c10/
├── run.json                          # 本次运行冻结的模板快照（含解析后的节点插件内容）、入参、最终状态与耗时
├── artifacts/                        # 节点显式产出的共享工件（契约文档、diff 快照、覆盖率等）
│   └── contract.md
└── nodes/
    ├── n1/
    │   └── attempt-1/
    │       ├── result.json           # 结构化汇报：{ports, summary, artifacts, duration_ms}
    │       └── output.md             # 该节点完整原始输出 / 终端全量日志
    └── n2/
        ├── attempt-1/
        │   ├── result.json
        │   └── output.md             # 第 1 轮失败的完整 `zig build test` 报错堆栈（不进主 Agent stdout）
        └── attempt-2/
            ├── result.json
            └── output.md
```

---

## 4. 有界图数据模型与确定性调度语义

### 4.1 模板结构演进（`internal/tern/dag.go`）

保持对现有 JSON 字段 100% 向后兼容，新增结构化调度字段：

```go
type DAGWorkflow struct {
    ID              string         `json:"id"`
    Name            string         `json:"name"`
    Description     string         `json:"description,omitempty"`
    Properties      []NodeProperty `json:"properties,omitempty"`       // 工作流级入参声明
    HumanTimeoutSec int            `json:"human_timeout_sec,omitempty"` // 默认 300 (5m)
    SuccessPorts    []string       `json:"success_ports,omitempty"`     // 视为成功的终态端口；未声明时全部终态端口都算成功
    Nodes           []DAGNode      `json:"nodes"`
    Edges           []DAGEdge      `json:"edges"`
}

type DAGNode struct {
    ID         string            `json:"id"`
    PluginID   string            `json:"plugin_id,omitempty"`
    X          float32           `json:"x"`
    Y          float32           `json:"y"`
    Title      string            `json:"title"`
    Kind       string            `json:"kind"`               // trigger, agent, exec, verification, jev, gate
    Runner     string            `json:"runner"`             // claude, codex, agy, pi, dim, shell, mude-1.0, openjev-9b, human, external(预留)
    Sandbox    string            `json:"sandbox,omitempty"`  // 兼容简写描述，优先读取 NodeSandbox
    SandboxCfg *NodeSandbox      `json:"sandbox_cfg,omitempty"`
    Outputs    []string          `json:"outputs,omitempty"`
    Join       string            `json:"join,omitempty"`     // "all"(默认) | "any"
    MaxLoops   int               `json:"max_loops,omitempty"`// 单节点在一次运行内的最大执行轮次，默认 1（环内节点必须显式设 2~10；重试不计入）
    TimeoutSec int               `json:"timeout_sec,omitempty"`
    Desc       string            `json:"desc,omitempty"`
    Prompt     string            `json:"prompt,omitempty"`
    PropValues map[string]string `json:"prop_values,omitempty"`
    Model      string             `json:"model,omitempty"`  // agent runner 的模型（空 = 运行时默认），如 claude-opus-5-5、magpie/devin/swe-2-1、gemini-4-neon
    Effort     domain.EffortLevel `json:"effort,omitempty"` // agent runner 的推理强度：low|medium|high|xhigh|max|ultra（空 = 运行时默认）
    Extra      map[string]string  `json:"extra,omitempty"`  // 节点身份元数据，如 {"agent_type": "blackbox-test-writer"}
}

type DAGEdge struct {
    From     string `json:"from"`
    FromPort string `json:"fromPort,omitempty"`
    To       string `json:"to"`
    ToPort   string `json:"toPort,omitempty"`   // 预留：目标节点输入槽位
    Label    string `json:"label,omitempty"`
    BackEdge bool   `json:"backEdge,omitempty"` // 回环边标记（必须显式标注；引擎不自动识别）
}
```

**节点解析规则**（实例字段与插件字段重复时）：
- 运行启动时，引擎按 `PluginID` 读取插件，生成“有效节点”并写入快照。运行期间不再读取插件目录，所以 `resume` 执行的内容与启动时一致。
- 实例字段非空时覆盖插件默认值（`Runner`、`Outputs`、`Prompt`、`SandboxCfg`、`PropValues`）。
- `Model` / `Effort` 同理：实例非空时覆盖插件 `runner.model` / `runner.effort`（`node.json` 中 `"runner": {"kind": "agent", "runtime": "pi", "model": "magpie/devin/swe-2-1", "effort": "medium"}`）。`Extra` 按键合并，实例键覆盖插件 `extra` 中的同名键。三者都写入运行快照中的有效节点。
- 模型 / 强度的解析与普通会话、子代理选择模型时相同（`resolveSubagentModel` / `resolveSubagentEffort`：按目录匹配 ID、别名与显示名，强度不被模型支持时向下钳制）。节点线程以解析后的模型与强度启动，因此 `claude --model … --effort …`、`pi --model … --thinking …` 等参数与普通会话一致；`run_usage` 记录该运行的 `runtime` 与 `model`。
- 保存校验：仅 agent 类 runner 可设置 `model` / `effort`；强度必须是合法枚举；若 Kephal 已缓存该运行时的模型目录，则模型必须能在目录中匹配、且强度必须被该模型支持，否则 `dag.workflow.save` 报 `invalid`。目录尚未缓存时不阻塞保存，运行时再解析。
- `exec` 节点的命令：实例 `Prompt` 非空时作为 shell 命令；否则使用插件的 `runner.command`。工作目录是 `--cwd`，脚本路径解析为插件目录内的绝对路径。
- 实例 `Runner` 与插件 `runner.kind` 的类别不一致时（例如实例是 `codex`，插件是 `exec`），保存校验报错。

### 4.2 图执行核心规则（消除全部二义性）

调度核心（就绪计算、skip 级联、循环重置）实现为不依赖 IO 的纯函数：输入是模板快照与节点状态，输出是下一批状态变更。边状态不单独落库，由源节点的状态与 `last_ports_json` 推导。

#### 规则 1：入口节点识别
没有**正向入边（Non-BackEdge Incoming Edge）**的所有节点在运行启动时立即置为 `ready`。

#### 规则 2：并行扇出与互斥分支统一（`ports: []string`）
节点单次执行完成后返回选中的出口集合 `selectedPorts []string`（非空，且必须是 `node.Outputs` 的子集）：
- **互斥分支节点**（如 `shell` 测试、`mude-1.0` 路由）：返回单元素切片，如 `["passed"]` 或 `["retry"]`；
- **并行扇出节点**（如 `pr_merge.n1` 产出契约与快照）：可同时返回多个出口 `["contract", "diff_snapshot"]`，也可将多条出边绑定在同一个 `fromPort` 上同时激活下游。
- 从 `selectedPorts` 发出的边标记为 `activated`；从该节点**未选中端口**发出的正向边标记为 `skipped`。
- `fromPort` 为空的边视为绑定该节点的全部出口：节点完成即激活。

#### 规则 3：多入边汇合（`Join: "all" | "any"`）与正向边/回边分离
回边必须在模板中显式标注（`BackEdge = true`），其余为**正向边（Forward Edge）**。保存与启动时校验：去掉全部回边后，图必须无环；否则拒绝，并列出环上的节点。引擎不做自动识别，因为 DFS 的结果依赖边的顺序（未标注的 `pr_merge` 会把 `n3 -> n4` 误判为回边）。GUI 在用户画出成环的边时提示标注。汇合规则：
- **`Join == "all"`（默认）**：仅考察所有**正向入边**：
  - 若所有正向入边均已结算（`activated` 或 `skipped`），且**至少有一条为 `activated`** → 节点置为 `ready`；
  - 若所有正向入边全部变为 `skipped` → 该节点自动置为 `skipped`，并将其所有正向出边级联置为 `skipped`（走不到的下游分支干净跳过，不阻塞汇合点）。
- **`Join == "any"`**：第一条正向入边变为 `activated` 时，节点置为 `ready`。同一轮内之后的激活被忽略，直到循环重置该节点。全部正向入边均为 `skipped` 时，节点置为 `skipped`。

#### 规则 4：有界循环（Bounded Loop）重入与状态重置

**计数规则**：每个节点有两类计数。
- `iterations`：节点的执行轮次。首次执行和每次循环重入各计 1。上限是 `limit = max(node.MaxLoops, 1)`，全局硬上限 `10`。
- 重试：崩溃恢复、沙箱违规打回、端口追问属于同一轮内的重试。每轮最多重试 1 次。重试不计入 `iterations`。
- 上限检查适用于**所有即将执行的节点**，不只是回边目标。保存时校验：环内每个节点的 `MaxLoops` 必须 `>= 2`。

**重置规则**：当一条回边 `u --port--> v`（`BackEdge == true`）被激活时：
1. 计算环体 $S$：从 `v` 沿正向边可达、并且沿正向边可到达 `u` 的节点集合（含 `v` 与 `u`）。$S$ 之外已完成的节点不重跑。
2. 同一端口同时激活多条回边时（如 `n6.done -> n2` 与 `n6.done -> n3`），先合并各自的 $S$，再统一重置。
3. 将 $S \setminus \{v\}$ 的节点重置为 `pending`，$S$ 内部的正向边状态清空重算；将 `v` 置为 `ready`。
4. 各节点的 `iterations` 与 `dag_node_attempts` 历史记录**严格保留、只增不减**。

**达到上限时**：节点 `w` 即将执行，且 `iterations(w) >= limit(w)`：
1. 引擎拒绝执行 `w`。设激活 `w` 的边来自节点 `p`（有多个上游时，按模板中边的顺序取第一个带升级端口的上游）。
2. 若 `p` 声明了 `human` / `escalate` 端口且有连线，`p` 的出口改为该端口（写入 `last_ports_json`）；否则本次运行终止并标记为 `failed`（错误码 `loop_limit_exceeded`）。
3. 检查发生在 `w` 执行之前，所以不会多跑一轮无用的修复。例：`pr_merge` 中 `n4` 第 4 次选择 `retry` 时，`n6` 已执行 3 次，`n4` 改走 `human`。

#### 规则 5：未连线端口（Unconnected Port）判定
- **终态端口（terminal port）= 任意节点上没有任何出边（正向边或回边）绑定的输出端口**，不论该节点是否还有其他已连线端口。例如分诊节点输出 `tasks / needs_human / no_defects`，只有 `tasks` 连线，则 `needs_human`、`no_defects` 都是终态端口。
- 节点选中终态端口时，该分支在此结束（下游按互斥分支规则级联 skip），端口名并入运行结果的 `terminal_ports`；所有分支结束后运行完成。
- `success_ports` 必须是终态端口的子集（保存校验）；运行结果中的终态端口全部属于 `success_ports` 时 `kephal flow run/wait` 以成功退出码返回，否则返回失败退出码。未声明 `success_ports` 时所有终态端口都算成功，因此有“异常出口”（如 `env_error`、`needs_human`）的工作流应显式声明 `success_ports`，以免未接线的异常端口被当成成功。
- `FLOW.md` frontmatter 的 `terminal_ports` 与 `kephal flow inspect` 按同一规则生成。

### 4.3 内置模板可执行化修正

现有 `internal/tern/dag.go` 中的内置模板是给 L0 主管看的不完整示意图，升级为确定性状态机时同步补齐闭环连线：
1. **`pr_merge`**：
   - `n2`（黑盒测试，`MaxLoops: 4`）：`passed -> n4` 且 **`regression -> n4`**（无论过没过都把证据交给 `n4` 门禁汇合裁决）；
   - `n3`（只读审查，`MaxLoops: 4`）：`approved -> n4` 且 **`revision -> n4`**；
   - `n4`（`mude-1.0` 门禁，`Join: "all"`, `MaxLoops: 4`）：`accepted -> n5`（人工合入）、`retry -> n6`（白盒修复）、`human -> n5`；
   - `n6`（白盒修复，`MaxLoops: 3`）：新增回边 **`done -> n2` (`BackEdge: true`)** 与 **`done -> n3` (`BackEdge: true`)**，新增异常终态节点或将 `dispute -> n5` 交人工裁决。
2. **`bug_fix`**：
   - `b2`（编写失败复现，`MaxLoops: 3`）：`reproduced -> b3`；去掉与实例 `Runner` 冲突的 `PluginID: gui-ab-pixel-bench`；
   - `b3`（`mude-1.0` 校验复现，`MaxLoops: 3`）：`matched -> b4`，新增回边 **`retry -> b2` (`BackEdge: true`)**；
   - `b4`（白盒修复源码，`MaxLoops: 3`）：`done -> b5`（新增确定性 `shell` 验证节点跑复现测试：`passed` 结束，`failed -> b4` 回环重修，标注 `BackEdge: true`；`b5` 设 `MaxLoops: 3`）。
3. **`feature`**：`f1` 同时输出 `["track_src", "track_test"]` 并行触发 `f2` 与 `f3`，`f4`（`Join: "all"`）汇合执行 `zig build test`（Zig 引擎 `daemon/src/tern_dag/dag.zig` 尚未内置这些模板）。
4. **内置占位脚本**：`gui-ab-pixel-bench` 的 `entrypoint.py` 目前固定输出 `passed`（`internal/tern/nodes.go`）。在真实实现完成前，它必须以非 0 退出并输出 `env_error`。引擎把该节点判为 `failed`，所以 `pr_merge` 不会无条件放行。

---

## 5. SQLite 存储设计与崩溃恢复

新增迁移文件 `internal/store/migrations/010_dag_runs.sql`，新增三张表：

```sql
-- 1. 工作流/单节点运行主表
CREATE TABLE dag_runs (
    id                  TEXT PRIMARY KEY,
    kind                TEXT NOT NULL DEFAULT 'flow', -- 'flow' | 'node'
    workflow_id         TEXT NOT NULL,
    workflow_name       TEXT NOT NULL,
    project_id          TEXT NOT NULL DEFAULT '',
    cwd                 TEXT NOT NULL DEFAULT '',
    goal                TEXT NOT NULL DEFAULT '',
    props_json          TEXT NOT NULL DEFAULT '{}',
    snapshot_json       TEXT NOT NULL,                -- 启动时冻结的完整 DAGWorkflow JSON（含解析后的节点插件内容）
    state               TEXT NOT NULL,                -- 'running' | 'waiting_human' | 'completed' | 'failed' | 'cancelled' | 'interrupted'
    terminal_ports_json TEXT NOT NULL DEFAULT '[]',
    summary             TEXT NOT NULL DEFAULT '',
    run_dir             TEXT NOT NULL DEFAULT '',
    caller_kind         TEXT NOT NULL DEFAULT 'cli',  -- 'cli' | 'mcp' | 'gui'
    caller_pane_id      TEXT NOT NULL DEFAULT '',     -- 内置终端 Pane 标识（用于镜像 OSC 7501）
    human_timeout_sec   INTEGER NOT NULL DEFAULT 300,
    error               TEXT NOT NULL DEFAULT '',
    created_at          INTEGER NOT NULL,
    updated_at          INTEGER NOT NULL,
    ended_at            INTEGER
);
CREATE INDEX idx_dag_runs_state_updated ON dag_runs(state, updated_at DESC);
CREATE INDEX idx_dag_runs_project ON dag_runs(project_id, created_at DESC);

-- 2. 节点当前状态投影表（供调度器与 UI 画布 O(1) 读取）
CREATE TABLE dag_node_states (
    dag_run_id      TEXT NOT NULL REFERENCES dag_runs(id) ON DELETE CASCADE,
    node_id         TEXT NOT NULL,
    state           TEXT NOT NULL,                -- 'pending' | 'ready' | 'running' | 'waiting_human' | 'done' | 'skipped' | 'failed'
    attempts        INTEGER NOT NULL DEFAULT 0,
    iterations      INTEGER NOT NULL DEFAULT 0,   -- 计入 MaxLoops 的执行轮次（重试不计入）
    last_ports_json TEXT NOT NULL DEFAULT '[]',
    last_summary    TEXT NOT NULL DEFAULT '',
    last_run_id     TEXT NOT NULL DEFAULT '',     -- 关联 runs.id（可点开查看 Agent 时间线）
    last_output_rel TEXT NOT NULL DEFAULT '',     -- 相对 run_dir 的完整输出文件路径
    blocked_since   INTEGER,                      -- 进入 waiting_human 的时间戳
    notified_at     INTEGER,                      -- 已发送 XDG 系统通知的时间戳（防重复轰炸）
    updated_at      INTEGER NOT NULL,
    PRIMARY KEY (dag_run_id, node_id)
);

-- 3. 节点历次执行明细表（完整保留循环每一轮的上下文与产物）
CREATE TABLE dag_node_attempts (
    dag_run_id          TEXT NOT NULL REFERENCES dag_runs(id) ON DELETE CASCADE,
    node_id             TEXT NOT NULL,
    attempt             INTEGER NOT NULL,
    iteration           INTEGER NOT NULL DEFAULT 1,   -- 本次 attempt 所属的执行轮次
    thread_id           TEXT NOT NULL DEFAULT '',
    run_id              TEXT NOT NULL DEFAULT '',
    state               TEXT NOT NULL,
    selected_ports_json TEXT NOT NULL DEFAULT '[]',
    summary             TEXT NOT NULL DEFAULT '',
    output_rel          TEXT NOT NULL DEFAULT '',
    artifacts_json      TEXT NOT NULL DEFAULT '[]',
    error               TEXT NOT NULL DEFAULT '',
    started_at          INTEGER NOT NULL,
    ended_at            INTEGER,
    duration_ms         INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (dag_run_id, node_id, attempt)
);
```

### 5.1 Daemon 重启与崩溃恢复策略

Daemon 启动时扫描 `dag_runs WHERE state IN ('running', 'waiting_human')`：
- **`waiting_human`**：原样恢复内存调度协程，无需重跑已完成节点，继续等待 `dag.run.resolve`。
- **`running`**：检查中断瞬间处于 `running` 的节点：
  - 若节点为只读（`readonly` / `blackboard`）或确定性脚本（`shell`），且本轮尚未重试过：自动将该未完成 attempt 记为 `interrupted`，并作为同一轮的重试重新置为 `ready`（不计入 `iterations`）；
  - 若节点为可写 Agent（`worktree` / `host`）：为防止半途文件改动造成未知副作用，将节点与 `dag_run` 标为 `interrupted`，保留现场，允许用户或主 Agent 执行 `kephal flow resume <run_id> --retry-interrupted` 显式续跑。

**终态运行的续跑**：`completed`、`failed`、`cancelled` 是终态。`dag.run.resume` 对终态运行返回 `conflict` 错误（CLI `exit 1`），不再静默返回 `status: resumed`。唯一例外是 `failed` 运行加 `retry_failed=true`（CLI `--retry-failed`）：
- 只重跑失败的节点。一个节点失败会让整个运行失败，并取消同时在跑的兄弟节点；这些停在 `running` / `ready` 的节点也一并重跑，它们未结束的 attempt 记为 `interrupted`。
- 已 `done` 的节点不重跑，保留端口、摘要与产物，下游节点照常拿到 Upstream Context。
- 记账与 `--retry-interrupted` 相同：`attempts + 1`，新增一条 `dag_node_attempts` 记录，作为同一轮的重试（不计入 `iterations`，`MaxLoops` 上限不受影响）；运行回到 `running`，清空 `error` 与 `ended_at`。
- 这是用户显式发起的重试，不受“每轮自动重试最多 1 次”的限制；重跑后该轮的自动重试额度视为已用完。
- 失败运行的 `resume_cmd` 输出为 `kephal flow resume <run_id> --retry-failed --wait`。

---

## 6. 节点执行引擎与沙箱隔离

### 6.1 四类 Runner 的统一分发（`execNode`）

| Runner | 执行机制 | 出口端口确定方式 |
|---|---|---|
| `claude` / `codex` / `agy` / `pi` / `dim` | 创建归属该 `dag_run_id` 的隐藏临时 `Thread`（不在主侧边栏刷屏，可在 DAG 详情抽屉检视）与 `Run`，签发受限 MCP 令牌，调用 `adapter.Execute` | 优先取节点调用的内部 MCP 工具 `dag_node_result(ports, summary, artifacts)`；若退出未调且仅有唯一出口则自动兜底，多出口则补发 1 轮极短追问，仍无则判 `failed` |
| `shell` / `exec` | 调用受控子进程 / `workspace.Verify`，注入 `KEPHAL_NODE_PROPS_JSON` 与下方的节点身份变量 | 若 stdout 最后一行非空文本为合法 JSON 且含 `"port"`/`"ports"`（兼容现有 `nodes.go` 脚本约定）则采用；否则仅当出口数 `<= 2` 时按退出码映射：`exit 0` 选 `Outputs[0]`，非 0 选 `Outputs[1]`（只有 1 个出口则非 0 判 `failed`）。出口数 `> 2` 时必须输出 JSON。退出码 126/127、被信号终止、超时一律判 `failed`，不映射为业务端口 |
| `mude-1.0` / `openjev-9b` | 组装上游结构化摘要作为 `judge.Request.State`，以 `Outputs` 构造 `choice` 问题调用 `a.judge` (`/v1/systemone`) | 取 `Answer.Choice`；若 `Confidence < MinConfidence` 且 `Outputs` 含 `"human"`，自动路由至 `"human"`；`judge` 服务不可用时同样路由至 `"human"`，没有 `human` 出口则判 `failed` |
| `human` | 汇总上游所有摘要与产物清单，节点状态置为 `waiting_human`，触发第 7 节的三路通知与超时计时器 | 由人类通过 `kephal flow resolve` 或 GUI 审批按钮指定 `port` 与备注 |

#### 节点进程身份环境变量（agent 与 shell 节点一致）

每个节点进程（shell 命令，以及 claude / codex / pi / agy / dim 等 agent CLI 进程本身）都带有以下环境变量，CLI 派生的 hook 命令（如 Claude Code 的 `PreToolUse` hook）会继承它们，项目 hook 据此判断“哪个流程的哪个节点在操作”。普通（非 DAG）会话不设置这些变量。

| 变量 | 含义 |
|---|---|
| `KEPHAL_DAG_RUN_ID` | 运行 ID，如 `dag-2754f955` |
| `KEPHAL_DAG_FLOW_ID` | 工作流 ID，如 `ryn_blackbox_change` |
| `KEPHAL_DAG_NODE_ID` | 节点 ID |
| `KEPHAL_DAG_ATTEMPT` | 本节点的尝试序号（从 1 开始，重试递增） |
| `KEPHAL_DAG_ITERATION` | 本节点在有界循环中的轮次（从 1 开始） |
| `KEPHAL_DAG_EXTRA_JSON` | 节点 `extra` 的紧凑 JSON 对象，为空时是 `{}`；`extra.agent_type` 表示该节点的角色（语义同 Claude Code subagent 的 `agent_type`） |
| `KEPHAL_RUN_DIR` / `KEPHAL_ARTIFACTS_DIR` | 运行黑板目录与产物目录 |
| `KEPHAL_DAG_DEPTH` | 嵌套深度 |

shell 节点另有 `KEPHAL_NODE_PROPS_JSON`。

### 6.2 上下文传递契约（节点间也不污染）

节点 $B$ 启动时，Daemon 自动拼装的输入上下文只包含：
1. 本次工作流全局 `Goal` 与渲染后的节点 `Prompt`（替换 `{{goal}}`、`{{prop}}`）；
2. **直接上游节点的精炼 `summary`（每节点硬限 `<= 1000` 字符）** + **上游落盘文件的相对路径列表**（如 `.kephal/runs/dag-8f2a/nodes/n2/attempt-1/output.md`）；
3. 出口契约提示：列出当前节点合法的 `Outputs` 枚举，要求结束前调用 `dag_node_result` 提交端口与精炼结论。

### 6.3 沙箱约束与并行写保护

1. **只读节点（`mode: readonly`）**：直接映射为现有的只读权限策略（与 `subagent-readonly` 一致），在 Adapter 层禁用文件写入/编辑与破坏性命令。
2. **局部受限写入（如 `whitebox-coder` 的 `src=rw, tests=ro`）**：
   - **事前**：在系统指令中注入硬性路径边界。
   - **并行写入**：多个可写节点（`worktree` / `host`）可以在同一 `cwd` 并行执行，条件是它们的 `rw` 路径两两不相交。保存与启动时做静态校验。`rw` 路径相交的可写节点由调度器串行执行。例：`feature` 流的 `f2`（`src=rw`）与 `f3`（`tests=rw`）并行。
   - **改动归属**：复用现有的 `turnAttributionTracker`（`internal/app/turn_attribution.go`）。它已经记录每个 Run 观察到的编辑工具路径和同目录的重叠运行，并把改动归属到实际写入的会话。节点线程取得租约后，Daemon 用 `a.collab` 为它认领 `rw` 路径（租约之前的认领会被 `pruneLocked` 清除）。
   - **事后物理校验（Git Worktree Guard）**：节点结束时按下面的顺序判定违规：
     1. 本节点观察到的编辑路径落在自己的 `ro` / `deny` 路径内：违规。
     2. 没有并行的可写节点时：`ro` 路径的前后快照（文件哈希或 `git status`）有差异：违规。
     3. 有并行的可写节点时：`ro` 路径的差异如果落在并行节点的 `rw` 路径内，并且不属于第 1 条，归属于那个并行节点（合法改动）；其余差异：违规。
   - **违规处理**：Daemon 先把违规改动保存为 `<run_dir>/nodes/<node>/attempt-N/violation.patch`（未跟踪文件复制到同目录的 `quarantine/`），再恢复这些路径，并将本次尝试判为 `failed`（附违规报告，作为同一轮的重试打回）。恢复操作只涉及判定为违规的路径，不删除任何没有备份的文件。
   - **已知限制**：并行期间，节点用不透明的 shell 命令改写另一个节点的 `rw` 路径时，第 3 条无法识别。需要严格保证的模板应让这两个节点串行（用边连接）。每个节点使用独立 git worktree 的强隔离方案是后续工作项。
3. **`container` 模式与 `deny` 挂载（v1 限制）**：当前代码没有容器或沙箱运行时，无法强制“禁止读取”。v1 的处理：
   - 这类节点在宿主机执行，`deny` 只写入系统指令。`run.json` 标记 `isolation: degraded`，stdout 摘要增加一行 `warnings`。
   - 调用方传 `--require-isolation` 时，含这类节点的运行在启动前失败（错误码 `sandbox_unsupported`）。
   - 强制隔离（如 Linux `bwrap`）是后续的独立工作项，不在本计划范围内。

### 6.4 内部节点结果上报工具：`dag_node_result`

在 `internal/tools/mcp.go` 中，仅当当前 `Run` 绑定了活跃的 `dag_node_attempts` 记录时，向该子会话暴露 `dag_node_result`（并默认隐藏 `delegate_task` 与 `ask_user`，除非节点显式开启）：

```json
{
  "name": "dag_node_result",
  "description": "Report the final selected output port(s), concise summary (<= 1000 chars), and optional artifact file paths for the current workflow node.",
  "inputSchema": {
    "type": "object",
    "required": ["ports", "summary"],
    "properties": {
      "ports": { "type": "array", "items": { "type": "string" } },
      "summary": { "type": "string" },
      "artifacts": { "type": "array", "items": { "type": "string" } }
    }
  }
}
```

- 同一 attempt 多次调用时，以最后一次为准。
- `ports` 不在节点 `Outputs` 内时，工具返回错误，Agent 可以立即改正。

### 6.5 节点内的审批、提问与嵌套（无界面策略）

- **权限模式**：只读节点使用 `subagent-readonly` 角色。可写节点的线程固定使用不需要人工审批的权限模式（`auto` 或 `full-access`）。
- **审批请求**：运行时仍发出 `Sink.Approval` 时，Daemon 自动拒绝，并把请求内容写入 `output.md`。节点不会因为等待审批而挂起。
- **提问**：节点会话不暴露 `ask_user`。需要人工决策的位置用 `human` 节点表达。
- **嵌套深度**：Daemon 向节点进程注入 `KEPHAL_DAG_DEPTH`。节点内再次调用 `kephal flow run` 时，CLI 把该值加 1 传给 `dag.run.start`；深度大于 2 时拒绝启动。

---

## 7. 人工门禁（Human Gate）：方案 A + 系统通知 + 超时自动转方案 B

当工作流推进到 `runner == "human"` 节点时，采用**「默认透明挂起（方案 A）+ 超时无损交接给主 Agent（方案 B）」**的双阶段机制：

```
进入 human 节点 (state = waiting_human)
  │
  ├── 1. 立即并发触发三路提醒（方案 A，CLI/MCP 保持阻塞等待）：
  │     ├─ [终端带外] 向 /dev/tty 及 KEPHAL_PANE_ID 发送 OSC 7501:
  │     │    state=blocked : kind=permission : id=dag-8f2a/n5 : title="等待人工终审"
  │     ├─ [系统桌面] 调用 internal/platform/notify 拉起 XDG / OS 系统级通知（带紧急度与放行命令）
  │     └─ [GUI 面板] 若 GUI 打开中，画布 n5 节点高亮闪烁并弹出「准予合入 / 驳回」卡片
  │
  ├── 情况 1：人类在 --human-timeout (默认 5m) 内响应
  │     （在另一终端执行 `kephal flow resolve <run> --port merged` 或在 GUI 点击放行）
  │     ──► 节点完成，OSC 7501 恢复 working，继续跑完后续节点
  │     ──► 主 Agent 全程无感，最终一次性收到 exit 0 与终态摘要！
  │
  └── 情况 2：超过 --human-timeout 人类仍未响应（自动降级为方案 B）
        ──► Daemon 内 dag_run **保持 waiting_human 不销毁现场**！
        ──► 当前阻塞的 CLI 以 **exit 2** 返回（MCP Tool 返回 status="waiting_human"）
        ──► stdout 输出精炼交接报文（含 run_id、待审摘要、可选端口、续跑命令）
        ──► 主 Agent 在自己的对话轮次中主动提醒人类，人类答复后主 Agent 执行：
            `kephal flow resolve <run_id> --port merged --wait` 零开销续跑剩余图！
```

- **等待上限**：`waiting_human` 最长保留 7 天。超过后 Daemon 自动取消该运行（错误码 `human_gate_expired`），并释放隐藏线程与认领。
- **与 `--wait-timeout` 的关系**：CLI 的总阻塞时间还受 `--wait-timeout` 限制。两个超时先到者生效，都以 `exit 2` 返回，`status` 反映运行的实际状态。默认值的对齐见 9.1 的表。
- **MCP Tasks 调用面**：方案 A 期间任务保持 `working`。方案 B 的交接报文作为任务的 `completed` 结果交付（见 9.2）。

### 7.1 系统级桌面通知实现（`internal/platform/notify_*.go`）

- **Linux（XDG / Freedesktop）**：
  - 优先通过 `gdbus call --session --dest org.freedesktop.Notifications --object-path /org/freedesktop/Notifications --method org.freedesktop.Notifications.Notify` 或 `notify-send -a "Kephal" -u critical` 发送桌面通知（零额外 CGo 依赖，完美兼容 Calico / Dunst / Mako / GNOME / KDE 通知守护进程）；
  - 通知内容包含：`[Kephal 审批门禁] <工作流名> · <节点名>`、一句话上游结论摘要、以及快捷放行提示 `kephal flow resolve <short_id> --port <default_port>`。
- **macOS / Windows**：分别使用原生通知命令兜底，失败静默降级不阻塞引擎。
- **幂等防骚扰**：通过 `dag_node_states.notified_at` 保证同一阻塞周期只弹一次系统通知。

### 7.2 Agent 节点软超时（possible_timeout）

Agent 节点与 judge 节点有一个软超时。软超时不结束 turn。软超时只请等待运行的调用方确认。

- **时长**：节点字段 `agent_soft_timeout_sec` 优先。节点值为 0 时，使用工作流字段 `agent_soft_timeout_sec`。两者都为 0 时，默认值是 1800 秒（30 分钟）。负值关闭软超时。
- **硬超时不变**：节点字段 `timeout_sec` 仍是硬上限。到达硬上限时，引擎取消 turn，节点失败（`agent turn timed out after <n>s`）。硬上限与待确认的软超时无关。
- **触发**：turn 运行超过一个软超时窗口后，引擎在当前节点尝试上记录一个待确认事项（attention），种类是 `possible_timeout`。turn 继续运行。
- **持久化**：待确认事项保存在 `dag_node_states.attention_json`。第二个等待方读到同一个事项。Daemon 重启后，记录仍在，但运行按 5.1 停为 `interrupted`，所以等待方不再因它返回。
- **等待方**：`dag.run.wait` 发现待确认事项时立即返回（与人工门禁相同）。每个运行快照（`dag.run.wait`、`dag.run.get`、MCP `flow_wait`、`flow_status`）在最前面带顶层字段：

  ```json
  {"attention":{"kind":"possible_timeout","node_id":"a","attempt":1,"elapsed_sec":1805,"soft_timeout_sec":1800,"hint":"..."}, "run":{...}}
  ```

  `hint` 是一行说明，告诉调用方怎样确认。
- **确认**：调用方用 RPC `dag.node.confirm_timeout`（MCP 工具 `flow_confirm_timeout`，CLI `kephal flow confirm-timeout <run_id> <node_id> --action continue|cancel`）回答：
  - `continue`：清除待确认事项，开始一个新的软超时窗口。
  - `cancel`：取消该节点的 turn，与硬超时的取消方式相同。节点进入 `cancelled` 状态，不进入 `failed` 状态。错误文本是 `cancelled after possible timeout`。
    - 该节点不走失败路由（`on_failure` 边），也不重试。
    - 依赖该节点的节点不运行。这些节点也进入 `cancelled` 状态，没有尝试记录（与 `dag.run.cancel` 的约定相同）。`join: any` 的节点在另一个输入激活时仍运行。不依赖该节点的分支继续运行。
    - 没有其他节点失败时，运行的终态是 `cancelled`（与 `dag.run.cancel` 的值相同）。`dag.run.resume` 对该运行返回 `conflict`。
    - 另一个节点失败时，运行的终态是 `failed`。`--retry-failed` 只重试失败的节点。被取消的节点保持 `cancelled`，不产生新的尝试。
    - `attention_json` 保存标记 `{"kind":"timeout_cancelled"}`。Daemon 重启并续跑后，该节点仍是 `cancelled`。
    - `dag.run.wait`、`flow_wait` 和 `dag.run.get` 的快照中，该节点的 `state` 是 `cancelled`，运行的 `error` 是 `node <id>: cancelled after possible timeout`。`kephal flow wait` 打印 `cancelled_node: <节点>`，按 9.1 以 exit 1 退出（与取消的运行相同）。
    - GUI 用计划卡片的取消颜色显示该节点，标签是“已取消”。
  - 其他值返回 `InvalidParams`。没有待确认事项时返回 `InvalidState`。
- **CLI**：`kephal flow run/wait` 遇到待确认事项时，在 stderr 打印 hint 和确认命令，以 exit 2 交接。
- **运行列表**：`dag.run.list` 的每一行带该运行的第一个待确认事项（`attention`：`kind`、`node_id`、`attempt`、`elapsed_sec`、`soft_timeout_sec`，没有 `hint`）。只有 `running` 或 `waiting_human` 运行中 `running` 节点的事项进入列表。
- **GUI 与通知**：引擎发 `DAGRunAttention` 与 `DAGRunUpdated` 事件。Studio 重新读取运行快照，在运行摘要和该节点输出上显示 hint。画布左下角为每个有待确认事项的运行显示一条提示（最多 3 条），不只显示当前选中的运行。每条提示和该节点的运行页都有"继续等待"与"取消轮次"按钮。按钮发送 `dag.node.confirm_timeout`，然后 GUI 重新读取运行列表和选中的运行。重新读取运行列表时，选中的运行仍在列表中则保持选中。Linux 与 macOS 另发一条桌面通知（`KEPHAL_DAG_NOTIFY=0` 关闭）。
- **Studio 字段**：节点编辑页（agent 与 judge 节点）和未选中节点时的工作流设置都有"软超时（分钟）"输入框。空值表示默认 30 分钟（存为 0），`off` 或负数表示关闭（存为 -1），其他数字是分钟（存为秒）。

---

## 8. OSC 7501 带外状态通道设计

### 8.1 为什么用 `/dev/tty` 发 OSC 7501

当主 Agent 通过 Bash 工具执行 `kephal flow run pr_merge ...` 时，主 Agent 会用管道捕获子进程的 `stdout` 和 `stderr`。
- 往 `stdout`/`stderr` 打日志 = **污染主 Agent 上下文**；
- 什么都不打 = **人类看着终端标签页以为卡死了**。
- 直接打开控制终端 **`/dev/tty`**（Windows 为 `CONOUT$`）写入 **OSC 7501** 转义序列 = **终端模拟器原生渲染实时进度条与 `blocked` 徽章，而主 Agent 的 `stdout`/`stderr` 管道里一字节都不会收到**。
- 人直接在终端运行时（`stderr` 是 TTY），CLI 额外在 `stderr` 输出进度树；`stderr` 不是 TTY 时保持静默。
- OSC 7501 只有 Kephal 终端识别。CLI 同时发送 OSC 9;4 进度序列，供支持它的其他终端显示进度。

### 8.2 序列映射规范（严格对齐 `internal/terminal/status.go`）

复用 `internal/terminal/status.go` 已实现的分层 ID（`id=<root>/<node>`）与标准 Base64 编码：

1. **运行启动（根记录）**：
   `\x1b]7501;state=working:id=dag-8f2a:app=kephal:progress=0:title=<b64("PR Merge 双盲验收流")>\x1b\\`
2. **节点启动（子任务记录，支持并行多节点同时显示）**：
   `\x1b]7501;state=working:id=dag-8f2a/n2:app=shell:title=<b64("GUI/行为黑盒测试")>:msg=<b64("attempt 1/3")>\x1b\\`
3. **节点完成推进总进度**：
   - 清除或标记子节点完成：`state=clear:id=dag-8f2a/n2`
   - 更新根进度：`state=working:id=dag-8f2a:app=kephal:progress=50:title=...`
4. **进入人工门禁阻塞**：
   `\x1b]7501;state=blocked:kind=permission:id=dag-8f2a/n5:app=kephal:title=<b64("等待人工合入确认")>:msg=<b64("kephal flow resolve dag-8f2a --port merged")>\x1b\\`
5. **运行结束收尾**：
   - 清理所有残留子记录 `state=clear:id=dag-8f2a/<node>`；
   - 根记录发送 `state=done:id=dag-8f2a:...`（或失败时 `state=error:id=dag-8f2a:...`）。
   - 若检测到环境变量 `$TMUX` 非空，自动按 `status_test.go` 规范包裹 tmux DCS 透传序列。
   - 收尾序列全部写出之后，才向调用方交付完成结果（见第 9 节的调用模型）。
   - MCP 调用面没有 CLI 进程。OSC 7501 由 `kephal mcp --external` 进程写入它的 `/dev/tty`；不可写时走 `KEPHAL_PANE_ID` 镜像（见 8.3）。

### 8.3 沙箱剥离 `/dev/tty` 时的双保险：`KEPHAL_PANE_ID`

部分主 Agent（如开启强沙箱的 Codex）在派生子命令时会调用 `setsid()` 剥离控制终端，导致 `/dev/tty` 无法打开。为此增加内置终端直推兜底：
- Kephal 内置终端与 Tern 在启动 PTY Shell 时注入非敏感定位变量 `KEPHAL_PANE_ID=<session_id>:<pane_id>`；
- `kephal flow run` 发起 RPC 时附上 `os.Getenv("KEPHAL_PANE_ID")`；
- 若 `/dev/tty` 不可写但 `caller_pane_id` 存在，Daemon 直接在服务端将该 OSC 7501 `ProgramStatus` 注入对应终端 Pane 的状态存储中，标签页徽章依然实时跳动。

### 8.4 OSC 7577 程序恢复协议（补全设计）

OSC 7577（Program Resume Protocol，规范见 `https://www.superlogical.com/rex/docs/build/program-resume`）让终端里的程序上报一条经过认证的恢复命令。终端异常结束或重启后，可以用这条命令把程序带回来。仓库内目前没有任何实现。本节定义 Kephal 的三个角色。

**协议要点**（以规范为准）：
- 报文：`ESC ] 7577 ; <body> ST`。`body` 是用 `:` 分隔的 `key=value`。
- 必需的键：`pid`（拥有记录的进程）、`time`（Unix 秒）、`mac`（必须是最后一个键）。
- `argv` 与 `clear=1` 二选一。`argv` 的每个元素分别做 base64，用 `,` 连接；第一个元素是裸命令名或绝对路径。`cwd` 可选，是 base64 编码的绝对路径。`need` 列出终端必须实现的键。
- `mac` 是 SHA-256 的 64 位十六进制。哈希的输入依次是：`:mac=` 之前的 `body` 字节、一个 `:`、令牌。它不是 HMAC。
- 令牌：终端为每个伪终端生成一个随机令牌（22 到 64 个 `[A-Za-z0-9_-]` 字符），写入该伪终端第一个进程的 `OSC7577_TOKEN`。有这个变量就表示终端支持该协议。协议没有查询报文。

**角色 1：Kephal 终端作为宿主（`internal/terminal`）**
1. 每个 PTY 启动时用 `crypto/rand` 生成新令牌。`terminalEnv`（`internal/terminal/pty.go`）先去掉继承的 `OSC7577_TOKEN`，再写入新令牌。两个面板不共用令牌。Daemon 不转发自己环境里的令牌。
2. `internal/terminal/parser.go` 在 `7501` 分支旁增加 `7577` 分支。处理顺序：先校验 `mac`，再校验 `time`，然后才解码其他键。`time` 与本机时钟相差不超过 60 秒，并且不早于同一 `pid` 上一次被接受的报文。`mac` 或 `time` 不通过的报文被完全忽略，不改动任何记录。
3. 通过前两项校验后被拒绝的报文会删除该 `pid` 的全部记录。拒绝的情况：相对路径、`argv` 与 `clear` 同时出现、未知的 `need` 键、超过上限。上限：`argv` 最多 64 个元素，整条报文最多 2048 字节。
4. `pid` 校验：进程存在、属于同一用户、控制终端是该 PTY。`pid` 自行退出时清除它的记录。
5. 记录随面板状态落盘（`<dataDir>` 下，文件权限 `0600`）。用户主动关闭面板时丢弃记录。Daemon 退出、崩溃或被 10.2 的指纹握手替换时保留记录。
6. 恢复：Daemon 重启后重建面板，在用户默认 shell 的环境中执行恢复命令（shell 的启动文件在同一个 PTY 上运行）。`argv` 的每个元素原样作为一个参数传递，不拼接成 shell 源码。执行用户与接受报文时的用户不同时，丢弃记录。
7. 效果：Daemon 崩溃或升级重启后，面板里支持该协议的程序（例如 `pi`）可以回到原会话。

**角色 2：Kephal 作为进程启动者（环境净化）**
- 不在 Kephal PTY 上运行的子进程一律去掉 `OSC7577_TOKEN`：无界面的 Agent 运行（`internal/runtime/command.go` 的 `BuildEnv` 剥离列表）、DAG 的 shell 节点、MCP 子进程、git 辅助进程。
- 10.1 自动拉起 Daemon 时，把 `OSC7577_TOKEN` 加入剥离列表。否则 Daemon 会长期持有调用方面板的令牌。
- 在 PTY 内启动 Agent CLI 的包装命令（`internal/app/cli_terminal.go` 的 `UnsetEnv`）不去掉该变量。原因：面板自己的令牌必须传到 Agent CLI，Agent CLI 才能上报。外层继承的令牌已经在第 1 条被替换。
- Kephal 拉起外部 `tern daemon` 时，同样去掉继承的令牌。由 Tern 托管的标签页的令牌由 Tern 负责。

**角色 3：`kephal` CLI 作为上报方**
- 上报条件：环境里有 `OSC7577_TOKEN`，并且 CLI 是终端的前台程序（stdout 是 TTY）。主 Agent 通过管道调用时不上报。原因：那时面板的拥有者是主 Agent；上报会让终端在恢复时运行 `kephal`，而不是主 Agent。
- `kephal flow run` 取得 `run_id` 后上报：`argv = [<kephal 的绝对路径>, "flow", "wait", "<run_id>"]`，`cwd` 是当前目录，`pid` 是 CLI 自己。调用时带了 `--data-dir` 的，把它写进 `argv`。`flow wait` 与 `flow status -w` 同样上报。
- 这条命令可以安全地重复执行：`flow wait` 只读取 Daemon 里的运行状态。
- 运行到达终态或 CLI 正常退出时，发送 `clear=1`。
- CLI 不向任何地方输出令牌。报文与 OSC 7501 一样写入 `/dev/tty`。

---

## 9. 调用面详细接口设计（CLI · MCP · IPC RPC）

**调用模型：受理回执 + 完成通知（两段式）**

MCP 调用和 CLI 调用都会遇到调用方的工具超时。所以长时间阻塞不是主要模型。全部调用面统一为两段：

1. **受理回执**：调用方立即得到“任务已开始”的标记和 `run_id`。
2. **完成通知**：运行到达终态或需要交接时，调用方得到一次结果。顺序固定：终态落库 → OSC 7501 终态上报完毕（清理子记录；根记录置为 `done` / `error` / `blocked`）→ 向调用方交付结果。

| 调用面 | 受理回执 | 完成通知的交付方式 |
|---|---|---|
| MCP，客户端支持 Tasks 扩展（Claude Code v2.1.304 及以上） | 工具调用立即返回 `CreateTaskResult`（`status: working`） | 客户端自己轮询 `tasks/get`。运行结束后，主 Agent 收到最终结果；主 Agent 空闲时会自动继续处理 |
| MCP，客户端不支持 Tasks 扩展（如 Codex，工具超时 60 秒） | 工具立即返回 `status="started"` 与 `run_id` | 主 Agent 调 `flow_wait(run_id)`，每次最多等 50 秒 |
| CLI，后台命令（Claude Code 的 `run_in_background`） | stdout 首行 `status: started` 与 `run_id` | CLI 进程退出时，调用方的 harness 通知主 Agent；stdout 末尾是最终摘要 |
| CLI，前台调用 | 同上 | `--wait-timeout` 到时返回 `status: running`，主 Agent 再执行 `kephal flow wait` |

- 第一行是首选路径。轮询由客户端的 harness 完成，主 Agent 的模型不参与，所以不消耗上下文。
- 四种方式交付的结果内容相同（格式见 9.1）。
- 调用方退出不取消运行。任务标识由 `run_id` 派生，运行状态由 Daemon 持久保存。`kephal mcp --external` 进程重启后，仍然可以回答同一个任务的 `tasks/get`，所以 Claude Code 恢复会话后可以继续跟踪。

### 9.1 CLI 命令族（`kephal flow` 与 `kephal node`）

保留 `kephal dag` 作为 `kephal flow` 的同义别名，兼容直觉：

```sh
# 发现与自解释（主 Agent 可先看列表或契约）
kephal flow ls [--json]
kephal flow inspect <flow>                  # 直接输出 FLOW.md 接口契约
kephal node ls [--json]
kephal node inspect <node>                  # 直接输出 NODE.md 接口契约

# 同步黑盒执行（主入口）
kephal flow run <flow|path> \
  --goal "修复 session 归档竞态" \
  [--prop base_branch=main] \
  [--cwd .] \
  [--human-timeout 5m] \                    # 0s=立即按方案B返回, infinite=一直等
  [--wait-timeout 100s] \                   # CLI 总阻塞上限；到时返回 status: running（exit 2），0=不限
  [--require-isolation] \                   # 含无法强制隔离的节点时拒绝启动（见 6.3）
  [--json] \                                # 输出机器可读精简 JSON
  [--async]                                 # 仅异步启动并打印 run_id

# 单节点黑盒执行（Agent as CLI）
kephal node run <plugin|path> \
  --goal "审查 internal/store 并发锁顺序" \
  [--prop focus_areas="deadlock,leak"] \
  [--cwd .] \
  [--json]

# 人工门禁处理、观测与续接
kephal flow status [run_id] [-w]            # -w 在人工终端用长轮询渲染实时树状进度
kephal flow wait <run_id> [--human-timeout 5m] [--wait-timeout 100s]
kephal flow resolve <run_id> [node_id] --port <port> [--note "..."] [--wait]
kephal flow resume <run_id> [--retry-interrupted] [--retry-failed] [--wait]
kephal flow cancel <run_id>
kephal flow shim <flow> [--dir ./scripts]   # 生成可执行包装脚本
kephal flow trust <flow|path>               # 信任项目级包（仅限交互式终端，见 3.1）
```

#### 超时默认值（与调用方的工具超时对齐）

| 调用面 | 调用方的限制 | Kephal 默认值 |
|---|---|---|
| CLI 后台命令（推荐） | Claude Code：本地交互会话没有时间限制；无人值守会话默认 30 分钟，上限 2 小时 | 调用方传 `--wait-timeout 0` |
| CLI 前台，stdout 不是 TTY | Claude Code 的 Bash 工具默认 2 分钟，上限 10 分钟 | `--wait-timeout 100s`，`--human-timeout 5m` |
| CLI，stdout 是 TTY（人直接运行） | 无 | 两个超时都不限 |
| MCP Tasks 扩展 | 客户端轮询，没有单次调用超时 | `pollIntervalMs = 5000` |
| MCP `flow_wait`（没有 Tasks 扩展） | Codex 每次工具调用默认 60 秒（`tool_timeout_sec`） | `wait_timeout_sec = 50` |

- 推荐用法（Claude Code）：把 `kephal flow run ... --wait-timeout 0` 作为后台命令运行。命令退出时主 Agent 收到通知。`FLOW.md` 的调用说明写明这一点。
- 前台默认的 100s 低于最短的调用方默认值。主 Agent 不设置工具超时，CLI 也不会被杀掉。
- 两个超时先到者生效。`--human-timeout` 只在它小于剩余的 `--wait-timeout` 时起作用。
- 默认值可以用环境变量 `KEPHAL_WAIT_TIMEOUT` 与 `KEPHAL_HUMAN_TIMEOUT` 覆盖。

#### Stdout 输出格式（严格控长，面向主 Agent 零噪音）

- **启动时**：CLI 取得 `run_id` 后，立即在 stdout 输出受理回执，共两行：`status: started` 与 `run_id: dag-8f2a9c10`。调用方的工具超时杀掉 CLI 时，主 Agent 仍然可以用 `kephal flow wait <run_id>` 续等。
- **CLI 退出不等于取消**：CLI 收到 SIGINT / SIGTERM / SIGHUP 或被杀时，运行在 Daemon 内继续。只有 `kephal flow cancel` 取消运行。
- **退出码**：`0` 完成，且终态端口全部属于 `success_ports`；`3` 完成，但含其他终态端口（负面结论）；`2` 等待交接（`waiting_human` 或 `running`）；`1` 引擎失败或参数错误。Zig CLI 在 `daemon/src/cli/flow.zig`、`node.zig`、`dag.zig` 实现 `flow`、`dag`、`node` 命令与上述退出码（见 9.4）。
- **成功收敛（`exit 0`）**：
  ```text
  status: completed
  run_id: dag-8f2a9c10
  ports: merged
  duration: 2m14s (nodes: 5 executed, 1 retry)
  summary: |
    黑盒像素与首帧回归全部通过（settle=38ms）；只读审查在第 2 轮确认锁顺序问题已修复；人工终审已放行。
  artifacts:
    - .kephal/runs/dag-8f2a9c10/artifacts/contract.md
    - .kephal/runs/dag-8f2a9c10/nodes/n3/attempt-2/output.md
  ```
- **人工门禁等待超时转方案 B（`exit 2`）**：
  ```text
  status: waiting_human
  run_id: dag-8f2a9c10
  blocked_node: n5 (人工终审 & Merge)
  available_ports: [merged, rejected]
  summary: |
    前序自动化测试与代码审查均已通过，等待人工终审确认已超过 5m。请向用户确认决策后执行续跑命令。
  resume_cmd: kephal flow resolve dag-8f2a9c10 n5 --port <merged|rejected> --wait
  details: .kephal/runs/dag-8f2a9c10/run.json
  ```
- **等待超时，运行仍在进行（`exit 2`）**：
  ```text
  status: running
  run_id: dag-8f2a9c10
  active_nodes: n6 (白盒修复, iteration 2/3)
  resume_cmd: kephal flow wait dag-8f2a9c10
  ```
- **执行失败（`exit 1`）**：输出失败节点、最后一次报错摘要与对应的 `output.md` 路径。

### 9.2 外部动态 MCP（`kephal mcp --external`）

- **信任与鉴权**：与 `kephal ctl` 完全一致——依赖 `0700` 数据目录下的 Unix Socket Peer UID 校验（Windows 为当前用户 SID Named Pipe ACL），不额外发明繁琐的配对 Token。
- **暴露的工具集（面向主 Agent 原子化）**：
  1. **通用工具（始终注册，共 6 个）**：
     - `flow_list(cwd?)`：返回可见的 Flows 与 Nodes 及其一行摘要
     - `flow_run(id, goal, props?, cwd?)`：启动任意 Flow 或 Node，立即返回受理回执
     - `flow_wait(run_id, wait_timeout_sec?)`：取完成结果，默认最多等 50 秒；供不支持 Tasks 扩展的客户端使用
     - `flow_resolve(run_id, port, node_id?, note?)`：提交人工门禁的决定，立即返回受理回执
     - `flow_status(run_id)`
     - `flow_cancel(run_id)`
  2. **动态黑盒工具（可选）**：启动时向 Daemon 拉取当前可见且受信任的 Flows 与 Nodes。只有 Frontmatter 声明了 `mcp_tool: true` 的包才注册为独立工具 `flow_<id>(goal, props?, cwd?)` 或 `node_<id>(goal, props?, cwd?)`。原因：每个工具定义都会常驻主 Agent 的上下文，所以默认不注册。它们的行为与 `flow_run` 相同，描述取自 `FLOW.md` / `NODE.md` 摘要，参数 Schema 由 `Properties` 生成。
  3. **MCP Tasks 扩展（`io.modelcontextprotocol/tasks`）**：
     - 协商：客户端在请求里声明该扩展时，`flow_run`、`flow_resolve`、`flow_<id>`、`node_<id>` 返回 `CreateTaskResult`（`resultType: "task"`）。客户端没有声明时，返回普通结果 `status="started"`。
     - 映射：`taskId = <run_id>:<序号>`，每次受理产生一个新的序号。`tasks/get` 对应 `dag.run.get`，`tasks/cancel` 对应 `dag.run.cancel`。`pollIntervalMs = 5000`。`statusMessage` 写当前节点与进度（例：`n6 白盒修复 2/3 · 62%`）。
     - 状态：运行中是 `working`。运行到达终态（任何终态端口）是 `completed`，`result` 是 9.1 的最终摘要。引擎失败是 `failed`。取消是 `cancelled`。
     - 人工门禁：进入 `waiting_human` 后，任务保持 `working`，`statusMessage` 写明等待审批（方案 A）。超过 `human_timeout_sec`（默认 300）后，任务以 `completed` 结束，`result` 是 `status="waiting_human"` 的交接报文（方案 B）。主 Agent 向用户确认后调 `flow_resolve`，得到一个新的任务回执。
     - 可选增强（默认关闭）：把人工门禁映射为 `input_required`，并附带一个 elicitation，让客户端弹出审批对话框。默认关闭的原因：Claude Code 的 `claude -p` 与 Agent SDK 会话在任务提问时会要求服务端取消任务。
     - 实现：`go-sdk v1.8.0` 支持协议修订 2026-07-28 和自定义方法注册，但没有内置 Tasks 扩展。`tasks/get`、`tasks/update`、`tasks/cancel` 用自定义方法实现。
  4. **没有 Tasks 扩展时的保活**：`flow_wait` 等待期间，服务端每 10 秒发送一次 `notifications/progress`（当前节点名与百分比）。Claude Code 上可以传更大的 `wait_timeout_sec`：仍在运行的普通调用在 2 分钟后被自动转入后台，结果以通知形式到达。

### 9.3 Daemon IPC RPC 清单（`internal/app/dag_rpc.go` 扩展）

在保留现有 `dag.studio.get`、`dag.workflow.save/delete`、`dag.plugin.save/delete` 的基础上新增：
- `dag.catalog.list`：汇总指定 `cwd` 下可见的合并后 Flows 与 Nodes（含 `FLOW.md`/`NODE.md` 元信息，供 CLI 与 `--external` MCP 构建动态工具表）
- `dag.run.start`：启动 Flow 或单 Node 运行，返回初始 `DAGRunSnapshot`
- `dag.run.get` / `dag.run.list`：查询单次或最近运行快照
- `dag.run.wait`：服务端长轮询等待运行到达终态或达到 `human_timeout_sec`（单次 chunk `<= 25s` 循环续等，复用 `events` 唤醒通道）
- `dag.run.resolve`：提交人工门禁端口选择并恢复调度
- `dag.node.confirm_timeout`：回答 Agent 节点的软超时待确认事项（`action`：`continue` 或 `cancel`），见 7.2
- `dag.run.resume`：恢复 `interrupted` 运行（`retry_interrupted`）；`retry_failed=true` 时只重跑 `failed` 运行中的失败节点，见 5.1。其他终态运行返回 `conflict`
- `dag.run.cancel`：取消正在执行的节点 Run 并终止 DAG
- **中继暴露面**：`isRemoteRPCAllowed`（`internal/app/relay.go`）目前只拦截 `shutdown` 与 `tool.*`，已配对设备已经可以远程启动 Agent 运行。因此 `dag.run.*` 与现有策略保持一致，全部开放：已配对设备可以远程启动工作流和审批人工门禁。新增拦截 `dag.trust.*`：项目级包的信任只能在本机确认。

### 9.4 Zig 版能力对照（Studio · CLI · Daemon）

本节记录 Zig 树的现状。Go 实现只作参考。单元格取值：`有`、`CLI 缺`、`Daemon 缺`、`UI 缺`、`不适用`。CLI 代码在 `daemon/src/cli/`（`flow.zig`、`node.zig`、`dag.zig`、`args.zig`、`dag_result.zig`），RPC 在 `daemon/src/core/rpc/dag.zig`。

| 能力 | Studio（GUI） | CLI | Daemon RPC |
|---|---|---|---|
| 列出工作流与节点插件 | 有（`dag.studio.get`） | 有（`flow ls`、`node ls`） | 有（`dag.catalog`、`dag.trust.list`） |
| 查看一个工作流或节点 | 有（选中工作流、插件表单） | 有（`flow inspect`、`node inspect`） | 有（`dag.studio.get`、`dag.catalog`） |
| 保存工作流 | 有 | 有（`flow save`） | 有（`dag.workflow.save`） |
| 删除工作流 | 有 | 有（`flow rm`） | 有（`dag.workflow.delete`） |
| 保存节点插件 | 有 | 有（`node save`） | 有（`dag.node.save`） |
| 删除节点插件 | 有 | 有（`node rm`） | 有（`dag.node.delete`） |
| 单节点运行 | 有（`dag.node.test`） | 有（`node run`） | 有（`dag.run.start`，kind=node） |
| 启动工作流运行 | 有（`dag.run.start`） | 有（`flow run`、`--async`） | 有 |
| 运行目标、属性、工作目录 | UI 缺 | 有（`--goal`、`--prop`、`--cwd`） | 有（`dag.run.start` 的 `goal`、`props`、`cwd`） |
| 等待运行结束 | 有（`DAGRunUpdated` 事件） | 有（`flow run`、`flow wait`、`flow status -w`） | 有（`dag.run.wait`，阻塞处理器） |
| 人工门禁超时交接 | 不适用（GUI 本身就是审批者） | 有（`--human-timeout`，exit 2） | 有（`dag.run.wait` 的 `human_timeout_sec`） |
| Agent 节点软超时确认 | 有（运行摘要、节点输出和画布提示显示 hint；"继续等待"/"取消轮次"按钮；节点与工作流软超时字段） | 有（`flow confirm-timeout`，等待时 exit 2） | 有（`dag.node.confirm_timeout`，快照顶层 `attention`） |
| 人工门禁桌面通知 | 有（Studio 显示门禁） | 不适用 | 有（引擎在门禁开始等待时发系统通知） |
| 运行列表与详情 | 有（`dag.run.list`、`dag.run.get`） | 有（`flow status`） | 有 |
| 审批人工门禁 | 有（`dag.run.resolve`） | 有（`flow resolve --port --note`） | 有（含 `note`） |
| 续接运行 | 有（`dag.run.resume`） | 有（`flow resume`） | 有 |
| 取消运行 | 有（`dag.run.cancel`） | 有（`flow cancel --reason`） | 有（含 `reason`） |
| 删除运行记录 | 有（`dag.run.delete`） | 有（`flow rm-run`） | 有 |
| 节点日志与跟随 | UI 缺 | 有（`flow logs`、`flow tail -f`） | 有（`dag.run.log`） |
| 在运行目录打开终端 | 有（`dag.node.open_terminal`） | 有（`flow open`，在 GUI 中打开终端块） | 有 |
| 交互式启动节点 | 有（`dag.node.launch`） | 有（`node launch`） | 有 |
| 信任项目级包 | UI 缺 | 有（`flow trust`，只限交互式终端） | 有（`dag.trust.set`、`dag.trust.list`） |
| 按 id 或路径运行项目级包 | UI 缺 | 有（`flow run <id|path>`） | 有（`dag.run.start` 检查信任记录） |
| 要求隔离 | UI 缺 | 有（`--require-isolation`） | 有（`dag.run.start` 的 `require_isolation`） |
| 嵌套深度上限 | 不适用 | 有（`KEPHAL_DAG_DEPTH` + 1） | 有（`depth`，上限 4） |
| 生成包装脚本 | 不适用 | 有（`flow shim`） | 不适用（本地文件） |

Zig 实现说明：

- 项目级包是 JSON 文件：`<cwd>/.kephal/flows/<id>.json` 或 `<cwd>/.kephal/flows/<id>/flow.json`；节点用 `nodes/` 与 `node.json`。Zig 树没有 `FLOW.md` / `NODE.md`。`flow inspect` 从 JSON 生成契约文本。
- 信任记录在 `<data_dir>/dag/trust.json`，保存包文件的 SHA-256。文件改动后，包回到未信任状态。
- shell 节点在 Settings > Sandbox 选定的后端中运行（见 `docs/sandboxing.md`）。`--require-isolation` 与 Go 版相同：只有节点声明了所选后端无法执行的 container 或 deny 隔离时，才拒绝启动（exit 1，`IsolationUnavailable`）。
- Ctrl+C、SIGTERM 或 SIGHUP 在 Linux 与 macOS 上结束等待，输出 `status: running` 交接（exit 2）。运行在 Daemon 内继续。Windows 上 Ctrl+C 结束 CLI 进程，运行同样继续。
- 系统通知：Linux 用 `notify-send`，macOS 用 `osascript`。Windows 不发通知，由 GUI 显示门禁。`KEPHAL_DAG_NOTIFY=0` 关闭通知。
- Windows 上 shell 节点通过 `pwsh`（没有时用 `powershell`）的 `-EncodedCommand` 运行，与 Go 版相同。取消时用 `taskkill /T /F` 结束进程树。

#### UI 缺项（留给后续 GUI 单元）

| UI 缺项 | GUI 可以调用的 RPC |
|---|---|
| 启动运行时填写目标、属性、工作目录 | `dag.run.start` 的 `goal`、`props`（字符串对象）、`cwd` |
| 节点日志视图与实时跟随 | `dag.run.log` 的 `run_id`、`node_id`、`attempt`、`offset`、`all`；用返回的 `offset` 轮询，`done` 为 true 时停止 |
| 项目级包列表与信任确认 | `dag.trust.list` 的 `cwd`；`dag.trust.set` 的 `path`、`cwd`、`kind`、`trusted` |
| 运行项目级包 | `dag.run.start` 的 `target`（id 或路径）与 `cwd` |
| 要求隔离开关 | `dag.run.start` 的 `require_isolation` |
| 取消原因、审批备注 | `dag.run.cancel` 的 `reason`；`dag.run.resolve` 的 `note` |

---

## 10. 前置基建：Daemon 常驻化与构建指纹握手

### 10.1 按需脱离拉起（Auto-Spawn Detached Daemon）

改造 `daemonSession.Ensure`（GUI 入口）并新增公共辅助函数 `cli.EnsureDaemon(ctx, client)`（供 `kephal flow`、`kephal node`、`kephal mcp --external` 共用）：
1. 先 `ping` 现有端点；若在线且版本匹配，直接复用。
2. 若未运行，使用当前可执行文件拉起独立后台进程 `kephal daemon --data-dir <dir>`：
   - Unix 设置 `SysProcAttr{Setsid: true}`，Windows 设置脱离控制台标志，标准输出/错误追加重定向至 `<dataDir>/logs/daemon.log`（启动时若日志超过 10MB 自动轮转为 `.1`）；
   - 轮询 `ping` 直至就绪（超时 8s）。
   - 环境净化：拉起时剥离调用方的会话变量（沿用 `internal/app/cli_terminal.go` 的 `UnsetEnv` 列表：`CLAUDECODE`、`CODEX_THREAD_ID`、工具令牌与线程 ID），并加上 `OSC7577_TOKEN`（见 8.4）。
   - 沙箱保护：拉起前检查 `dataDir` 可写。调用方处于受限沙箱时（例如无法写 `dataDir`），CLI 报错并提示先手动启动 `kephal daemon`，不自动拉起。原因：Daemon 会永久继承调用方的沙箱限制，之后所有节点都受影响。
3. **进程模型（多进程；Daemon 与 GUI、浏览器引擎解耦）**：

   | 进程 | 职责 | 生命周期 |
   |---|---|---|
   | `kephal daemon` | 状态机、SQLite、Agent Run、终端 PTY、DAG 引擎 | 独立后台进程；空闲 10 分钟后自动退出 |
   | `kephal gui` | 纯客户端 | 关窗即退出，不影响 Daemon |
   | `kephal browser-engine` | CEF 浏览器引擎（sidecar） | 第一次使用浏览器功能时由 Daemon 拉起；现有的 60 秒空闲退出保持不变 |

   - **GUI 不再在进程内托管 Daemon**：`daemonSession.Ensure` 改为调用 `cli.EnsureDaemon`，删除 GUI 内的 `runDaemonWithReady(..., true, ...)` 路径和 `ui.Run` 的 `localBackend` 参数。`daemonSession.Stop()` 不再发送 `shutdown`，只断开事件订阅。GUI 连接外部 Daemon 的路径现在已经存在（`external == true`），这一步把它变成唯一路径。
   - **浏览器引擎留在 Daemon 之外**：`browser.Manager.EnsureEngine` 的默认行为已经是按需拉起 sidecar，并通过 socket 连接。Daemon 不再调用 `cefentry.StartInProcess`，同时删除 `EnableInProcessBrowserEngine`。Windows 的进程内 CEF 选项（`KEPHAL_BROWSER_OUT_OF_PROCESS=0`）如果需要保留，改由 GUI 进程托管引擎并监听同一个 socket；`EnsureEngine` 会先尝试 `DialSidecar`，所以 Daemon 一侧不需要改动。
   - **Daemon 保持轻量**：没有 GUI 客户端连接时，Daemon 不运行只为界面服务的后台任务。`runDaemonWithReady` 里无条件启动的 `WarmProbes`、`RunQuotaPolling`、`EnableAutoMagpieSync` 改为在第一个 GUI 客户端连接时启动，在最后一个 GUI 客户端断开后停止。`judge` 服务、浏览器引擎、`cua` 连接池都按需启动。
   - **空闲自动退出**：空闲（定义见 10.2）持续 10 分钟后，Daemon 自行退出。下一次 CLI 或 GUI 调用重新拉起它。
   - **显式退出入口**：GUI 设置页保留 `Stop daemon and quit`。
   - **需要单独验证的平台事项**：Windows 安装器在替换可执行文件前必须先停止 Daemon；macOS 上从 App 包拉起的后台 Daemon 的权限归属（`internal/cua` 使用的屏幕录制与辅助功能权限）。

### 10.2 编译指纹自动握手（防止重编译后连上旧 Daemon）

版本号由 `daemon/src/build_info.zig` 提供（`zig build -Dversion=<semver>`，发布脚本传入 git tag 或 `KEPHAL_VERSION`）。本地重新 `zig build` 后旧 Daemon 仍可能在跑旧逻辑，握手方案如下（纯 Zig 实现已落地）：
1. 编译指纹由 `daemon/src/main.zig` 的 `computeBuildIdAlloc` 生成（格式 `release:<size>:<mtime_ns>`，与 `gui/src/desktop/desktop.zig` 的计算保持一致）：组合编译通道 + 当前可执行文件的大小与修改时间（纳秒）。只做一次 `stat`，**无需依赖链接期注入，本地重新 `zig build` 后指纹随之变化**。指纹必须在进程启动时立即计算并保存：懒计算会在文件被替换后读到新文件，使旧 Daemon 报出新指纹。不使用全文件 `sha256`：每次 CLI 调用都重算整个二进制的开销过大。
2. `ConnectInfo` 扩展为 `{Version, Backend, BuildID, ExePath, ActiveRuns, ActiveDAGRuns, ActiveTerminals, Clients}`。
3. 客户端 `EnsureDaemon` 发现 `daemon.BuildID != local.BuildID` 时：
   - 仅当 `ExePath` 相同（同一路径的二进制被重新编译）且 Daemon 空闲时：自动调 `shutdown` 停掉旧 Daemon 并拉起新二进制 Daemon。空闲的定义：`ActiveRuns`、`ActiveDAGRuns`（含 `waiting_human`）、`ActiveTerminals`、`Clients`（已连接的 GUI 与中继）全部为 0。Daemon 还持有终端 PTY，所以不能只看运行数；
   - `ExePath` 不同时（例如安装版与本地构建共用数据目录）：只提示，不自动替换。这样两个二进制不会反复替换对方的 Daemon；
   - 若有正在执行的任务：向 stderr / GUI Toast 输出明确提示（不强杀正在跑的任务），待空闲或用户执行 `kephal ctl restart` 时切换。

---

## 11. 分阶段实施计划与验收标准

严格按小步闭环推进，每一阶段均可独立编译与自动化测试验收：

| 阶段 | 核心交付内容 | 涉及主要文件 | 验收标准（DoD） |
|---|---|---|---|
| **Phase 1**<br>Daemon 常驻 + 指纹握手 + 环境变量净化 | 1. `BuildFingerprint` 与空闲旧 Daemon 自动热替换<br>2. `EnsureDaemon` 独立后台拉起（`Setsid` + 日志轮转）<br>3. GUI 改为纯客户端（不再进程内托管 Daemon），浏览器引擎只走 sidecar<br>4. Daemon 轻量化：界面后台任务按 GUI 连接启停，空闲 10 分钟自动退出<br>5. 非 PTY 子进程剥离 `OSC7577_TOKEN` | `daemon/src/build_info.zig`<br>`daemon/src/main.zig`<br>`gui/src/app/daemon.zig`<br>`daemon/src/runtime/`<br>`gui/src/desktop/desktop.zig`<br>`daemon/src/browser/browser.zig` | • 不开 GUI 执行 CLI 自动拉起后台 daemon<br>• 关闭 GUI 后 Daemon 与运行继续<br>• 没有 GUI 时，Daemon 不拉起浏览器引擎，也不运行配额轮询<br>• 空闲 10 分钟后 Daemon 自动退出，下一次调用重新拉起<br>• 重新编译二进制后空闲 daemon 自动平滑重启为新版 |
| **Phase 2**<br>`MD + JSON` 包加载器 + SQLite 存储层 | 1. `010_dag_runs.sql` 三张表与 Store CRUD<br>2. `.kephal/{flows,nodes}` 与全局目录解析、`FLOW.md`/`NODE.md` 生成与解析<br>3. 内置三模板闭环连线与 `BackEdge`/`Join`/`MaxLoops` 校验 | `internal/store/migrations/010_dag_runs.sql`<br>`internal/store/dag.go`<br>`internal/tern/dag.go`<br>`internal/tern/nodes.go` | • 单测覆盖正向汇合、不可达分支级联 skip、有界回环重置、超限拦截、未连线端口作为终态端口、未标注回边的成环图被拒绝<br>• Store 读写与崩溃恢复状态迁移单测通过 |
| **Phase 3**<br>DAG 执行引擎 + 节点内部 `dag_node_result` | 1. `internal/app/dag_engine.go` 调度协程与黑板目录落盘<br>2. 对接 `adapter.Execute`、`workspace.Verify`、`judge`、并行写入的改动归属与只读目录事后篡改拦截（违规改动先备份）<br>3. 内部 MCP 注入 `dag_node_result` | `internal/app/dag_engine.go`<br>`internal/app/dag_rpc.go`<br>`internal/app/tools.go`<br>`internal/tools/mcp.go` | • 三节点闭环（`claude 分析 -> shell 测试 <-> codex 修复`）在无 GUI 下完整跑通<br>• 故意篡改只读 `tests/` 能被自动还原并打回<br>• Daemon 模拟重启后能恢复未完运行<br>• `rw` 路径不相交的两个可写节点并行执行，改动归属正确 |
| **Phase 4**<br>Agents as CLI + OSC 7501 带外通道 + 人工门禁 (A→B) | 1. `kephal flow` 与 `kephal node` 全套子命令与极简 stdout 格式<br>2. `/dev/tty` + `KEPHAL_PANE_ID` 双路 OSC 7501 发射器<br>3. `internal/platform/notify_*.go` XDG 系统通知 + `--human-timeout` 转 `exit 2` 交接<br>4. OSC 7577 宿主支持与 CLI 上报（见 8.4） | `internal/cli/flow.go`<br>`internal/cli/osc7501.go`<br>`internal/platform/notify_*.go`<br>`internal/app/terminal.go`<br>`internal/terminal/` | • 管道捕获 `kephal flow run` 的 stdout/stderr 零进度杂音，而终端标签实时显示节点进度与 `blocked` 徽章<br>• 启动后首行输出 `run_id`；杀掉 CLI 后运行继续，`flow wait` 可续等<br>• `human` 节点拉起桌面通知；设 `--human-timeout 2s` 验证返回 `exit 2`，随后 `resolve --wait` 无损续跑完成<br>• 在 Kephal 终端中运行支持 OSC 7577 的程序（如 `pi`），重启 Daemon 后该面板恢复原会话；`mac` 错误的报文被忽略 |
| **Phase 5**<br>外部动态 MCP (`--external`) + GUI 画布运行态联动 | 1. `kephal mcp --external`：通用工具、MCP Tasks 扩展（受理回执 + 完成通知）与进度通知<br>2. GUI 画布订阅 `events` 实时渲染节点状态颜色与门禁一键放行卡片 | `daemon/src/mcp/bridge.zig`<br>`daemon/src/main.zig`<br>`daemon/src/tern_dag/dag.zig`<br>`gui/src/views/studio/` | • Claude Code 中 `flow_run` 立即返回任务回执，运行结束后主 Agent 收到结果<br>• Codex 中 `flow_run` 加 `flow_wait` 跑通同一个流程<br>• 重启 `kephal mcp --external` 后，同一个 `taskId` 仍可查询<br>• 中途打开 GUI 能实时看到画布节点跳动并点击放行人工门禁 |

**阶段依赖说明**：Phase 2 与 Phase 3 不依赖 Phase 1。测试时手动启动 `kephal daemon` 即可，所以这两个阶段可以先做。

---

## 12. 评审修订记录（2026-12-06）

| 修订点 | 章节 | 原因 |
|---|---|---|
| 回边必须显式标注，取消 DFS 自动识别 | 4.1、4.2 规则 3 | DFS 结果依赖边的顺序，会误判 `pr_merge` |
| 上限检查适用于所有节点；循环轮次与重试分开计数 | 4.2 规则 4、5 | 原规则下 `pr_merge` 第一次打回即超限 |
| 环体 $S$ 只保留一种定义；`any` 汇合与空 `fromPort` 有明确规则 | 4.2 | 原文存在两种解释 |
| 内置模板补 `MaxLoops`；占位脚本不再固定输出 `passed` | 4.3 | 与规则 4 对齐；避免无条件放行 |
| 首行输出 `run_id`；新增 `--wait-timeout`；CLI 退出不取消运行；超时默认值与调用方对齐（100s / 5m / 50s） | 7、9.1、9.2 | 调用方的工具超时短于工作流时长 |
| 调用模型改为“受理回执 + 完成通知”：MCP 使用 Tasks 扩展，CLI 推荐后台命令；完成通知在 OSC 7501 终态上报之后交付 | 8.2、9、9.1、9.2 | MCP 与 CLI 的阻塞调用都会遇到调用方超时 |
| 退出码增加 `3`（负面结论）；新增 `success_ports` | 3.2、4.1、9.1 | 负面结论与引擎失败原来都是 `exit 1` |
| 并行写入要求 `rw` 路径不相交，归属复用 `turnAttributionTracker`；违规改动先备份再恢复 | 6.3 | 保留并行能力；单靠前后快照无法归属 |
| `container` / `deny` 标记为降级，可用 `--require-isolation` 拒绝 | 6.3 | 代码没有沙箱运行时 |
| 节点内审批自动拒绝；隐藏 `ask_user`；限制嵌套深度 | 6.4、6.5 | 无界面时没有人响应 |
| 项目级包需要人工信任 | 3.1、9.2 | 仓库内容可以执行脚本并进入工具描述 |
| MCP 默认只注册通用工具 | 9.2 | 每个工具定义都常驻主 Agent 上下文 |
| 快照包含解析后的插件；实例与插件有合并规则 | 3.4、4.1、5 | `resume` 必须执行与启动时相同的内容 |
| shell 节点的基础设施错误不映射为业务端口 | 6.1 | 脚本崩溃会触发无意义的修复循环 |
| Daemon 独立为后台进程；GUI 改为纯客户端；浏览器引擎只走 sidecar；Daemon 空闲自动退出 | 10.1 | 没有 GUI 时 Daemon 保持轻量 |
| 指纹改用 `stat`；空闲判断包含终端与客户端 | 10.2 | 避免误杀终端与反复替换 |
| 补全 OSC 7577 设计：宿主、环境净化、CLI 上报 | 8.4 | 原文只有一句剥离说明，仓库内没有实现 |
| `waiting_human` 7 天过期；中继开放 `dag.run.*`，拦截 `dag.trust.*` | 7、9.3 | 避免运行长期残留；与现有中继策略一致 |
