package tern

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/terminal"
)

// DAGNode represents a visual node instance placed on a workflow template canvas.
type DAGNode struct {
	ID         string            `json:"id"`
	PluginID   string            `json:"plugin_id,omitempty"`
	X          float32           `json:"x"`
	Y          float32           `json:"y"`
	Title      string            `json:"title"`
	Kind       string            `json:"kind"`
	Runner     string            `json:"runner"`
	Sandbox    string            `json:"sandbox,omitempty"`
	SandboxCfg *NodeSandbox      `json:"sandbox_cfg,omitempty"`
	Outputs    []string          `json:"outputs,omitempty"`
	Join       string            `json:"join,omitempty"`
	MaxLoops   int               `json:"max_loops,omitempty"`
	TimeoutSec int               `json:"timeout_sec,omitempty"`
	Desc       string            `json:"desc,omitempty"`
	Prompt     string            `json:"prompt,omitempty"`
	PropValues map[string]string `json:"prop_values,omitempty"`
	// Model and Effort pin the agent model / reasoning effort for agent runners
	// (empty = runtime default). They override the plugin's runner.model/effort.
	Model  string             `json:"model,omitempty"`
	Effort domain.EffortLevel `json:"effort,omitempty"`
	// Extra carries free-form node identity metadata (e.g. agent_type) exported to
	// node processes as KEPHAL_DAG_EXTRA_JSON. Keys override the plugin's extra.
	Extra map[string]string `json:"extra,omitempty"`
}

// DAGEdge represents a directed branch transition between two DAG nodes.
type DAGEdge struct {
	From     string `json:"from"`
	FromPort string `json:"fromPort,omitempty"`
	To       string `json:"to"`
	ToPort   string `json:"toPort,omitempty"`
	Label    string `json:"label,omitempty"`
	BackEdge bool   `json:"backEdge,omitempty"`
}

// DAGWorkflow represents a persisted or built-in bounded DAG orchestration template.
type DAGWorkflow struct {
	ID              string         `json:"id"`
	Name            string         `json:"name"`
	Description     string         `json:"description,omitempty"`
	Properties      []NodeProperty `json:"properties,omitempty"`
	HumanTimeoutSec int            `json:"human_timeout_sec,omitempty"`
	SuccessPorts    []string       `json:"success_ports,omitempty"`
	Nodes           []DAGNode      `json:"nodes"`
	Edges           []DAGEdge      `json:"edges"`
}

// LaunchNodeParams configures running a single DAG node or plugin prototype in a CLI terminal tab.
type LaunchNodeParams struct {
	Title   string                 `json:"title"`
	Colors  terminal.DefaultColors `json:"colors,omitzero"`
	Cwd     string                 `json:"cwd,omitempty"`
	Kind    string                 `json:"kind"`
	Runner  string                 `json:"runner"`
	Sandbox string                 `json:"sandbox"`
	Desc    string                 `json:"desc"`
	Prompt  string                 `json:"prompt"`
}

// LaunchNodeResult reports the spawned terminal tab or diagnostic status for a single DAG node launch.
type LaunchNodeResult struct {
	OK      bool   `json:"ok"`
	BlockID string `json:"block_id,omitempty"`
	Title   string `json:"title,omitempty"`
	Message string `json:"message,omitempty"`
}

// BuiltinDAGWorkflow returns a fresh deep copy of a starter bounded DAG template.
func BuiltinDAGWorkflow(id string) (DAGWorkflow, bool) {
	switch strings.ToLower(strings.TrimSpace(id)) {
	case "pr_merge", "":
		return DAGWorkflow{
			ID:           "pr_merge",
			Name:         "PR Merge 双盲验收流",
			Description:  "契约冻结、黑盒测试与只读审查、System-1 门禁路由、有界打回重修与人工合入终审闭环",
			SuccessPorts: []string{"merged"},
			Nodes: []DAGNode{
				{
					ID: "n1", PluginID: "supervisor-trigger", X: 40, Y: 185,
					Title: "主管发起 PR 验收", Kind: "trigger", Runner: "agy",
					Sandbox: "readonly: . (ro)", Outputs: []string{"contract", "diff_snapshot"},
					Desc:   "冻结 Base/PR 双产物与交互契约",
					Prompt: "对比 main 分支梳理改动并冻结验收契约。",
				},
				{
					ID: "n2", PluginID: "gui-ab-pixel-bench", X: 380, Y: 60,
					Title: "GUI/行为黑盒测试", Kind: "verification", Runner: "shell",
					Sandbox: "container: src=deny, tests=rw", Outputs: []string{"passed", "regression"},
					MaxLoops: 4,
					Desc:     "物理屏蔽业务源码，测点击首帧与像素差分",
					Prompt:   "python3 entrypoint.py",
				},
				{
					ID: "n3", PluginID: "readonly-code-review", X: 380, Y: 295,
					Title: "强模型只读代码审查", Kind: "agent", Runner: "claude",
					Sandbox: "readonly: . (ro)", Outputs: []string{"approved", "revision"},
					MaxLoops: 4,
					Desc:     "审查架构边界、并发安全与测试覆盖",
					Prompt:   "执行全仓只读审查并输出结构化结论。",
				},
				{
					ID: "n4", PluginID: "mude-system1-gate", X: 725, Y: 175,
					Title: "Mu / Jev 门禁路由", Kind: "jev", Runner: "mude-1.0",
					Sandbox: "blackboard", Outputs: []string{"accepted", "retry", "human"},
					Join: "all", MaxLoops: 4,
					Desc:   "毫秒级分支路由 · max_loops=3",
					Prompt: "Should this PR be accepted, retried, or escalated to human?",
				},
				{
					ID: "n5", PluginID: "human-merge-gate", X: 1065, Y: 72,
					Title: "人工终审 & Merge", Kind: "gate", Runner: "human",
					Sandbox: "readonly: . (ro)", Outputs: []string{"merged", "rejected"},
					Desc:   "全部证据达标，确认合入",
					Prompt: "汇总黑盒报告与审查结论等待人工确认。",
				},
				{
					ID: "n6", PluginID: "whitebox-coder", X: 1065, Y: 278,
					Title: "白盒修复 (禁改测试)", Kind: "agent", Runner: "codex",
					Sandbox: "worktree: src=rw, tests=ro", Outputs: []string{"done", "dispute"},
					MaxLoops: 3,
					Desc:     "修复业务源码，只读挂载 tests/",
					Prompt:   "根据门禁失败原因修复业务代码（严禁改动测试目录）。",
				},
			},
			Edges: []DAGEdge{
				{From: "n1", FromPort: "contract", To: "n2", Label: "contract"},
				{From: "n1", FromPort: "diff_snapshot", To: "n3", Label: "diff_snapshot"},
				{From: "n2", FromPort: "passed", To: "n4", Label: "黑盒证据"},
				{From: "n2", FromPort: "regression", To: "n4", Label: "回归证据"},
				{From: "n3", FromPort: "approved", To: "n4", Label: "审查结论"},
				{From: "n3", FromPort: "revision", To: "n4", Label: "修改建议"},
				{From: "n4", FromPort: "accepted", To: "n5", Label: "accepted"},
				{From: "n4", FromPort: "human", To: "n5", Label: "human"},
				{From: "n4", FromPort: "retry", To: "n6", Label: "retry < 3"},
				{From: "n6", FromPort: "done", To: "n2", Label: "重测", BackEdge: true},
				{From: "n6", FromPort: "done", To: "n3", Label: "重审", BackEdge: true},
				{From: "n6", FromPort: "dispute", To: "n5", Label: "dispute"},
			},
		}, true

	case "bug_fix":
		return DAGWorkflow{
			ID:           "bug_fix",
			Name:         "Bug 复现与修复流",
			Description:  "提取复现条件、编写失败复现测试、System-1 校验、白盒修复源码与确定性回归验证闭环",
			SuccessPorts: []string{"passed"},
			Nodes: []DAGNode{
				{
					ID: "b1", PluginID: "supervisor-trigger", X: 45, Y: 185,
					Title: "解析 Bug / Issue", Kind: "trigger", Runner: "agy",
					Sandbox: "readonly: . (ro)", Outputs: []string{"repro_spec"},
					Desc:   "提取复现条件与期望行为",
					Prompt: "提取 Issue 中的复现步骤。",
				},
				{
					ID: "b2", X: 375, Y: 185,
					Title: "黑盒复现测试", Kind: "verification", Runner: "codex",
					Sandbox: "container: src=deny, tests=rw",
					SandboxCfg: &NodeSandbox{
						Mode: "container",
						Mounts: []NodeMount{
							{Path: "src", Access: "deny"},
							{Path: "tests", Access: "rw"},
						},
					},
					Outputs:  []string{"reproduced", "cannot_repro"},
					MaxLoops: 3,
					Desc:     "在无源码容器中编写失败复现用例",
					Prompt:   "编写稳定触发该 Bug 的黑盒测试。",
				},
				{
					ID: "b3", PluginID: "mude-system1-gate", X: 705, Y: 185,
					Title: "Mu 校验复现有效性", Kind: "jev", Runner: "mude-1.0",
					Sandbox: "blackboard", Outputs: []string{"matched", "retry"},
					MaxLoops: 3,
					Desc:     "判断报错特征是否命中 Issue",
					Prompt:   "Does the failing test accurately reproduce the bug?",
				},
				{
					ID: "b4", PluginID: "whitebox-coder", X: 1035, Y: 185,
					Title: "白盒修复源码", Kind: "agent", Runner: "claude",
					Sandbox: "worktree: src=rw, tests=ro", Outputs: []string{"done", "dispute"},
					MaxLoops: 3,
					Desc:     "只读挂载复现用例修复源码",
					Prompt:   "不修改测试的前提下修复源码使测试通过。",
				},
				{
					ID: "b5", PluginID: "shell-build-verify", X: 1365, Y: 185,
					Title: "复现回归验证", Kind: "exec", Runner: "shell",
					Sandbox: "host: . (rw)", Outputs: []string{"passed", "failed"},
					MaxLoops: 3,
					Desc:     "确定性运行复现测试验证修复",
					Prompt:   "go test ./...",
				},
			},
			Edges: []DAGEdge{
				{From: "b1", FromPort: "repro_spec", To: "b2", Label: "repro_spec"},
				{From: "b2", FromPort: "reproduced", To: "b3", Label: "失败日志"},
				{From: "b3", FromPort: "retry", To: "b2", Label: "retry", BackEdge: true},
				{From: "b3", FromPort: "matched", To: "b4", Label: "matched"},
				{From: "b4", FromPort: "done", To: "b5", Label: "done"},
				{From: "b5", FromPort: "failed", To: "b4", Label: "failed", BackEdge: true},
			},
		}, true

	case "feature":
		return DAGWorkflow{
			ID:           "feature",
			Name:         "新功能双轨契约流",
			Description:  "冻结接口契约后并行实现业务源码与独立黑盒测试，最后确定性构建并运行测试套件",
			SuccessPorts: []string{"ok"},
			Nodes: []DAGNode{
				{
					ID: "f1", PluginID: "supervisor-trigger", X: 45, Y: 185,
					Title: "冻结接口与交互契约", Kind: "trigger", Runner: "claude",
					Sandbox: "readonly: . (ro)", Outputs: []string{"track_src", "track_test"},
					Desc:   "输出接口 Schema 与行为规范",
					Prompt: "定义清晰的接口契约供双轨并行实现。",
				},
				{
					ID: "f2", PluginID: "whitebox-coder", X: 385, Y: 72,
					Title: "白盒功能实现", Kind: "agent", Runner: "claude",
					Sandbox: "worktree: src=rw, tests=ro", Outputs: []string{"done"},
					Desc:   "按契约实现业务源码",
					Prompt: "按契约实现核心业务源码。",
				},
				{
					ID: "f3", X: 385, Y: 285,
					Title: "独立黑盒测试编写", Kind: "verification", Runner: "codex",
					Sandbox: "container: src=deny, tests=rw",
					SandboxCfg: &NodeSandbox{
						Mode: "container",
						Mounts: []NodeMount{
							{Path: "src", Access: "deny"},
							{Path: "tests", Access: "rw"},
						},
					},
					Outputs: []string{"ready"},
					Desc:    "仅凭契约独立编写验收测试",
					Prompt:  "仅凭契约编写黑盒集成验收测试。",
				},
				{
					ID: "f4", PluginID: "shell-build-verify", X: 730, Y: 185,
					Title: "确定性构建与测试脚本", Kind: "exec", Runner: "shell",
					Sandbox: "host: . (rw)", Outputs: []string{"ok", "failed"},
					Join:   "all",
					Desc:   "运行编译与全量测试命令",
					Prompt: "go vet ./... && go test ./...",
				},
			},
			Edges: []DAGEdge{
				{From: "f1", FromPort: "track_src", To: "f2", Label: "契约"},
				{From: "f1", FromPort: "track_test", To: "f3", Label: "契约"},
				{From: "f2", FromPort: "done", To: "f4", Label: "源码"},
				{From: "f3", FromPort: "ready", To: "f4", Label: "验收套件"},
			},
		}, true
	}
	return DAGWorkflow{}, false
}

// BlankDAGWorkflow creates a starter custom workflow with a single entry trigger node.
func BlankDAGWorkflow(id, name string) DAGWorkflow {
	clean := sanitizeWorkflowID(id)
	if clean == "" {
		clean = "custom_flow"
	}
	if strings.TrimSpace(name) == "" {
		name = "自定义编排模板"
	}
	return DAGWorkflow{
		ID:   clean,
		Name: name,
		Nodes: []DAGNode{
			{
				ID:      "n1",
				X:       140,
				Y:       190,
				Title:   "开始触发",
				Kind:    "trigger",
				Runner:  "claude",
				Sandbox: "worktree: rw",
				Outputs: []string{"next"},
				Desc:    "工作流入口节点",
				Prompt:  "在此编写第一步任务指令…",
			},
		},
		Edges: []DAGEdge{},
	}
}

// BuiltinNodePlugins returns a fresh copy of the starter built-in node plugin catalog.
func BuiltinNodePlugins() []NodePlugin {
	return builtinNodePlugins()
}

// LoadWorkflow returns a saved workflow from disk, falling back to built-in or blank template.
func (m *Manager) LoadWorkflow(id string) DAGWorkflow {
	clean := sanitizeWorkflowID(id)
	if clean == "" {
		clean = "pr_merge"
	}
	if raw := m.LoadWorkflowJSON(clean); len(raw) > 2 {
		var wf DAGWorkflow
		if json.Unmarshal(raw, &wf) == nil && len(wf.Nodes) > 0 {
			if wf.ID == "" {
				wf.ID = clean
			}
			if wf.Edges == nil {
				wf.Edges = []DAGEdge{}
			}
			return wf
		}
	}
	if wf, ok := BuiltinDAGWorkflow(clean); ok {
		return wf
	}
	return BlankDAGWorkflow(clean, "自定义编排模板")
}

// SaveWorkflow persists a DAG workflow to `<dataDir>/workflows/<id>.json` and updates in-memory state.
func (m *Manager) SaveWorkflow(wf DAGWorkflow) (DAGWorkflow, []WorkflowMeta, error) {
	id := sanitizeWorkflowID(wf.ID)
	if id == "" {
		return DAGWorkflow{}, nil, fmt.Errorf("workflow ID is required")
	}
	wf.ID = id
	if strings.TrimSpace(wf.Name) == "" {
		wf.Name = id
	}
	if wf.Nodes == nil {
		wf.Nodes = []DAGNode{}
	}
	if wf.Edges == nil {
		wf.Edges = []DAGEdge{}
	}
	raw, err := json.MarshalIndent(wf, "", "  ")
	if err != nil {
		return DAGWorkflow{}, nil, err
	}
	m.dagMu.Lock()
	m.dagState = raw
	m.dagMu.Unlock()

	if dir := m.workflowsDir(); dir != "" {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return DAGWorkflow{}, nil, err
		}
		legacyPath := filepath.Join(dir, id+".json")
		pkgDir := filepath.Join(dir, id)
		pkgFlowPath := filepath.Join(pkgDir, "flow.json")
		_, legacyErr := os.Stat(legacyPath)
		_, pkgErr := os.Stat(pkgFlowPath)
		if legacyErr == nil && pkgErr != nil {
			if err := os.WriteFile(legacyPath, raw, 0o600); err != nil {
				return DAGWorkflow{}, nil, err
			}
		} else {
			if err := os.MkdirAll(pkgDir, 0o700); err != nil {
				return DAGWorkflow{}, nil, err
			}
			if err := os.WriteFile(pkgFlowPath, raw, 0o600); err != nil {
				return DAGWorkflow{}, nil, err
			}
			if err := SyncFlowContractFile(pkgDir, wf); err != nil {
				return DAGWorkflow{}, nil, err
			}
		}
	}
	return wf, m.ListWorkflows(), nil
}

// DeleteWorkflow removes a saved workflow from disk and returns the next saved
// workflow (or an empty workflow when none remain on disk).
func (m *Manager) DeleteWorkflow(id string) (DAGWorkflow, []WorkflowMeta) {
	clean := sanitizeWorkflowID(id)
	if clean != "" && m.workflowsDir() != "" {
		_ = os.Remove(filepath.Join(m.workflowsDir(), clean+".json"))
		_ = os.RemoveAll(filepath.Join(m.workflowsDir(), clean))
	}
	saved := m.ListSavedWorkflows()
	if len(saved) > 0 {
		return m.LoadWorkflow(saved[0].ID), saved
	}
	return DAGWorkflow{Nodes: []DAGNode{}, Edges: []DAGEdge{}}, []WorkflowMeta{}
}

// DeleteNodePlugin removes a saved node plugin from disk and returns the remaining saved plugins.
func (m *Manager) DeleteNodePlugin(id string) []NodePlugin {
	clean := sanitizeWorkflowID(id)
	if clean != "" && m.nodesDir() != "" {
		_ = os.RemoveAll(filepath.Join(m.nodesDir(), clean))
	}
	return m.ListSavedNodePlugins()
}

// LaunchDAGNode executes a single DAG node or plugin prototype inside a CLI terminal tab.
func (m *Manager) LaunchDAGNode(ctx context.Context, req LaunchNodeParams) LaunchNodeResult {
	runner := strings.ToLower(strings.TrimSpace(req.Runner))
	if runner == "mude-1.0" || runner == "openjev-9b" {
		return LaunchNodeResult{
			OK:      false,
			Message: "System-1 判断节点由工作流自动路由（可点击右上角「试跑门禁」测试）",
		}
	}
	if runner == "human" {
		return LaunchNodeResult{
			OK:      false,
			Message: "人工门禁节点会在上游证据汇总后挂起等待人工确认",
		}
	}
	agentKind := runner
	switch agentKind {
	case "claude", "codex", "agy", "pi", "dim", "shell":
	case "container-exec":
		agentKind = "codex"
	default:
		if req.Kind == "shell" || req.Kind == "exec" {
			agentKind = "shell"
		} else {
			agentKind = "claude"
		}
	}
	title := strings.TrimSpace(req.Title)
	if title == "" {
		title = "DAG 节点"
	}
	bodyPrompt := strings.TrimSpace(req.Prompt)
	if bodyPrompt == "" {
		bodyPrompt = strings.TrimSpace(req.Desc)
	}
	var prompt string
	if agentKind == "shell" {
		prompt = bodyPrompt
	} else {
		prompt = fmt.Sprintf("[DAG 节点: %s]\n沙盒隔离要求: %s\n执行指令:\n%s", title, strings.TrimSpace(req.Sandbox), bodyPrompt)
	}
	spawnParams := SpawnParams{
		Name:          fmt.Sprintf("DAG · %s", title),
		AgentKind:     agentKind,
		Cwd:           strings.TrimSpace(req.Cwd),
		InitialPrompt: prompt,
		Colors:        req.Colors,
	}
	m.mu.Lock()
	hook := m.spawnHook
	m.mu.Unlock()
	var (
		tab AgentTab
		err error
	)
	if hook != nil {
		tab, err = hook(ctx, spawnParams)
	} else {
		tab, err = m.SpawnAgentTab(ctx, spawnParams)
	}
	if err != nil {
		return LaunchNodeResult{OK: false, Message: err.Error()}
	}
	return LaunchNodeResult{
		OK:      true,
		BlockID: tab.BlockID,
		Title:   tab.Title,
		Message: fmt.Sprintf("已启动 [%s] 终端标签，可在终端模式查看输出或交互", tab.Title),
	}
}
