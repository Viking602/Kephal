package tern

import (
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// NodeProperty defines a configurable form field exposed by a Node Plugin in the Template Editor.
type NodeProperty struct {
	Name    string `json:"name"`
	Type    string `json:"type"` // "string", "number", "boolean", "file"
	Label   string `json:"label"`
	Default string `json:"default,omitempty"`
}

// NodeMount defines filesystem access rules inside the node's execution sandbox.
type NodeMount struct {
	Path   string `json:"path"`
	Access string `json:"access"` // "rw", "ro", "deny"
}

// NodeSandbox defines physical isolation & hardware passthrough for a Node Plugin.
type NodeSandbox struct {
	Mode       string      `json:"mode"` // "container", "worktree", "readonly", "host", "blackboard"
	Image      string      `json:"image,omitempty"`
	GPU        bool        `json:"gpu,omitempty"`
	DummyAudio bool        `json:"dummy_audio,omitempty"`
	Mounts     []NodeMount `json:"mounts,omitempty"`
}

// DegradesOnHost reports whether running on the host would weaken this sandbox
// ("container" mode or any "deny" mount).
func (s NodeSandbox) DegradesOnHost() bool {
	if strings.EqualFold(strings.TrimSpace(s.Mode), "container") {
		return true
	}
	for _, m := range s.Mounts {
		if strings.EqualFold(strings.TrimSpace(m.Access), "deny") {
			return true
		}
	}
	return false
}

// NodeRunner defines how Kephal executes the Node Plugin (`agent`, `exec`, `jev`, `human`).
type NodeRunner struct {
	Kind          string   `json:"kind"`              // "agent", "exec", "jev", "human"
	Runtime       string   `json:"runtime,omitempty"` // "claude", "codex", "agy", "mude-1.0", "openjev-9b", "shell"
	Command       []string `json:"command,omitempty"` // e.g. ["sh", "entrypoint.sh"] or ["python3", "entrypoint.py"]
	MinConfidence float64  `json:"min_confidence,omitempty"`
	// Model / Effort are the default agent model and reasoning effort for agent runners.
	Model  string             `json:"model,omitempty"`
	Effort domain.EffortLevel `json:"effort,omitempty"`
}

// NodePlugin represents a declarative reusable node package (`nodes/<id>/node.json` + script/prompt).
type NodePlugin struct {
	ID          string         `json:"id"`
	Name        string         `json:"name"`
	Version     string         `json:"version"`
	Category    string         `json:"category"` // "trigger", "agent", "exec", "verification", "judge", "gate"
	Description string         `json:"description"`
	Inputs      []string       `json:"inputs"`
	Outputs     []string       `json:"outputs"`
	Properties  []NodeProperty `json:"properties,omitempty"`
	Sandbox     NodeSandbox    `json:"sandbox"`
	Runner      NodeRunner     `json:"runner"`
	ScriptName  string         `json:"script_name,omitempty"`
	ScriptBody  string         `json:"script_body,omitempty"`
	// Extra is default node identity metadata (e.g. {"agent_type": "..."}).
	Extra     map[string]string `json:"extra,omitempty"`
	PluginDir string            `json:"-"`
	Builtin   bool              `json:"builtin,omitempty"`
}

func (m *Manager) nodesDir() string {
	if strings.TrimSpace(m.dataDir) == "" {
		return ""
	}
	return filepath.Join(m.dataDir, "nodes")
}

func builtinNodePlugins() []NodePlugin {
	return []NodePlugin{
		{
			ID:          "supervisor-trigger",
			Name:        "主管立项与契约冻结",
			Version:     "0.1.0",
			Category:    "trigger",
			Description: "解析输入需求或 PR Diff，冻结接口/UI 验收契约并分发给下游轨道",
			Inputs:      []string{},
			Outputs:     []string{"contract", "diff_snapshot"},
			Properties: []NodeProperty{
				{Name: "base_branch", Type: "string", Label: "对比基准分支", Default: "main"},
				{Name: "strict_contract", Type: "boolean", Label: "强制输出结构化契约", Default: "true"},
			},
			Sandbox: NodeSandbox{
				Mode:   "readonly",
				Mounts: []NodeMount{{Path: ".", Access: "ro"}},
			},
			Runner:     NodeRunner{Kind: "agent", Runtime: "agy"},
			ScriptName: "prompt.md",
			ScriptBody: "你是当前工作流的主管入口节点。\n1. 对比基准分支 `{{base_branch}}` 梳理变更范围或用户目标 `{{goal}}`；\n2. 生成明确的外部行为与接口验收契约，供下游黑盒测试与代码审查节点并行消费。",
			Builtin:    true,
		},
		{
			ID:          "gui-ab-pixel-bench",
			Name:        "GUI 行为与 A/B 像素测速黑盒",
			Version:     "0.1.0",
			Category:    "verification",
			Description: "物理屏蔽业务源码 (deny src)，对比 Base/PR 双产物点击首帧耗时与像素差分",
			Inputs:      []string{"main"},
			Outputs:     []string{"passed", "regression", "env_error"},
			Properties: []NodeProperty{
				{Name: "click_plan", Type: "file", Label: "交互脚本路径", Default: "tests/e2e/click_plan.json"},
				{Name: "max_settle_ms", Type: "number", Label: "页面稳定耗时阈值 (ms)", Default: "60"},
				{Name: "pixel_tolerance", Type: "number", Label: "允许像素误差比", Default: "0.002"},
			},
			Sandbox: NodeSandbox{
				Mode:       "container",
				Image:      "ghcr.io/kephal-nodes/gui-headless-bench:latest",
				GPU:        true,
				DummyAudio: true,
				Mounts: []NodeMount{
					{Path: "src", Access: "deny"},
					{Path: "tests", Access: "rw"},
				},
			},
			Runner:     NodeRunner{Kind: "exec", Runtime: "shell", Command: []string{"python3", "entrypoint.py"}},
			ScriptName: "entrypoint.py",
			ScriptBody: "#!/usr/bin/env python3\n# Placeholder script: gui-ab-pixel-bench is not yet implemented.\nimport json, sys\n\nprint(json.dumps({\"port\": \"env_error\", \"error\": \"gui-ab-pixel-bench is not yet implemented\"}))\nsys.exit(1)\n",
			Builtin:    true,
		},
		{
			ID:          "shell-build-verify",
			Name:        "确定性构建与单测脚本 (无 AI)",
			Version:     "0.1.0",
			Category:    "exec",
			Description: "纯人工确定性 Shell 脚本节点，直接执行编译、静态检查与测试套件",
			Inputs:      []string{"main"},
			Outputs:     []string{"ok", "failed"},
			Properties: []NodeProperty{
				{Name: "test_cmd", Type: "string", Label: "测试执行命令", Default: "go vet ./... && go test ./..."},
			},
			Sandbox: NodeSandbox{
				Mode:   "host",
				Mounts: []NodeMount{{Path: ".", Access: "rw"}},
			},
			Runner:     NodeRunner{Kind: "exec", Runtime: "shell", Command: []string{"sh", "entrypoint.sh"}},
			ScriptName: "entrypoint.sh",
			ScriptBody: "#!/usr/bin/env sh\nset -eu\necho \"[shell-build-verify] running deterministic checks...\"\ngo vet ./...\ngo test ./...\n",
			Builtin:    true,
		},
		{
			ID:          "readonly-code-review",
			Name:        "强模型只读代码审查",
			Version:     "0.1.0",
			Category:    "agent",
			Description: "全仓只读挂载 (ro all)，审查架构边界、并发安全、资源释放与错误处理",
			Inputs:      []string{"main"},
			Outputs:     []string{"approved", "revision"},
			Properties: []NodeProperty{
				{Name: "focus_areas", Type: "string", Label: "重点审查维度", Default: "并发竞态, 错误传播, 边界条件"},
			},
			Sandbox: NodeSandbox{
				Mode:   "readonly",
				Mounts: []NodeMount{{Path: ".", Access: "ro"}},
			},
			Runner:     NodeRunner{Kind: "agent", Runtime: "claude"},
			ScriptName: "prompt.md",
			ScriptBody: "你是一名严格的只读代码审查专家。\n重点关注：{{focus_areas}}。\n请对当前改动输出结构化审查证据，若无阻塞性问题走 `approved`，否则列出具体行号修复建议走 `revision`。",
			Builtin:    true,
		},
		{
			ID:          "whitebox-coder",
			Name:        "白盒源码修复/实现 (禁改测试)",
			Version:     "0.1.0",
			Category:    "agent",
			Description: "可读写业务源码 (rw src)，只读挂载测试目录 (ro tests) 防止篡改验收用例",
			Inputs:      []string{"main"},
			Outputs:     []string{"done", "dispute"},
			Properties: []NodeProperty{
				{Name: "allow_dispute", Type: "boolean", Label: "允许对错误测试用例发起仲裁", Default: "true"},
			},
			Sandbox: NodeSandbox{
				Mode: "worktree",
				Mounts: []NodeMount{
					{Path: "src", Access: "rw"},
					{Path: "tests", Access: "ro"},
				},
			},
			Runner:     NodeRunner{Kind: "agent", Runtime: "codex"},
			ScriptName: "prompt.md",
			ScriptBody: "请在白盒 Worktree 中完成业务源码实现或修复。\n硬性规则：严禁修改 `tests/` 目录下的黑盒验收用例；若确认测试用例本身与契约冲突，请提交 `dispute` 说明证据交由主管仲裁。",
			Builtin:    true,
		},
		{
			ID:          "mude-system1-gate",
			Name:        "Mu System-1 毫秒级门禁判断器",
			Version:     "0.1.0",
			Category:    "judge",
			Description: "调用本地 mude-1.0 (/v1/systemone) 对上游证据进行零幻觉概率分支路由",
			Inputs:      []string{"evidence"},
			Outputs:     []string{"accepted", "retry", "human"},
			Properties: []NodeProperty{
				{Name: "max_loops", Type: "number", Label: "最大打回重修次数 (TTL)", Default: "3"},
				{Name: "min_confidence", Type: "number", Label: "最低置信度阈值", Default: "0.80"},
			},
			Sandbox: NodeSandbox{
				Mode: "blackboard",
			},
			Runner:     NodeRunner{Kind: "jev", Runtime: "mude-1.0", MinConfidence: 0.80},
			ScriptName: "question.txt",
			ScriptBody: "Should this workflow run be accepted for merge, returned for retry, or escalated to human review based on test and review evidence?",
			Builtin:    true,
		},
		{
			ID:          "human-merge-gate",
			Name:        "人工终审与合入门禁",
			Version:     "0.1.0",
			Category:    "gate",
			Description: "汇总黑盒指标、审查报告与 Diff，挂起等待人类一键确认放行",
			Inputs:      []string{"main"},
			Outputs:     []string{"merged", "rejected"},
			Sandbox: NodeSandbox{
				Mode:   "readonly",
				Mounts: []NodeMount{{Path: ".", Access: "ro"}},
			},
			Runner:     NodeRunner{Kind: "human", Runtime: "human"},
			ScriptName: "prompt.md",
			ScriptBody: "请核对上游测试通过率与代码审查摘要，人工确认是否准予合入。",
			Builtin:    true,
		},
	}
}

// ListSavedNodePlugins returns only human-authored node plugins stored on disk under `<dataDir>/nodes/*/node.json`.
// On a fresh install with no custom plugins on disk, it returns an empty slice.
func (m *Manager) ListSavedNodePlugins() []NodePlugin {
	dir := m.nodesDir()
	if dir == "" {
		return []NodePlugin{}
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return []NodePlugin{}
	}
	var saved []NodePlugin
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		id := sanitizeWorkflowID(ent.Name())
		if id == "" {
			continue
		}
		manifestPath := filepath.Join(dir, ent.Name(), "node.json")
		raw, rerr := os.ReadFile(manifestPath)
		if rerr != nil {
			continue
		}
		var np NodePlugin
		if json.Unmarshal(raw, &np) != nil {
			continue
		}
		np.ID = id
		np.PluginDir = filepath.Join(dir, ent.Name())
		np.Builtin = false
		if np.ScriptName != "" && np.ScriptBody == "" {
			if scriptPath, serr := safePackageScriptPath(np.PluginDir, np.ScriptName); serr == nil {
				if sraw, rerr := os.ReadFile(scriptPath); rerr == nil {
					np.ScriptBody = string(sraw)
				}
			}
		}
		saved = append(saved, np)
	}
	sort.Slice(saved, func(i, j int) bool { return saved[i].Name < saved[j].Name })
	if saved == nil {
		return []NodePlugin{}
	}
	return saved
}

// ListNodePlugins returns built-in Node Plugins merged with human-authored plugins in `<dataDir>/nodes/*/node.json`.
func (m *Manager) ListNodePlugins() []NodePlugin {
	base := builtinNodePlugins()
	byID := make(map[string]int, len(base))
	for i, n := range base {
		byID[n.ID] = i
	}

	var customs []NodePlugin
	for _, np := range m.ListSavedNodePlugins() {
		if idx, exists := byID[np.ID]; exists {
			np.Builtin = true
			base[idx] = np
		} else {
			np.Builtin = false
			customs = append(customs, np)
		}
	}
	sort.Slice(customs, func(i, j int) bool { return customs[i].Name < customs[j].Name })
	return append(base, customs...)
}

// SaveNodePlugin writes `<dataDir>/nodes/<id>/node.json` plus its companion script/prompt file.
func (m *Manager) SaveNodePlugin(np NodePlugin) (NodePlugin, error) {
	id := sanitizeWorkflowID(np.ID)
	if id == "" {
		return NodePlugin{}, fmt.Errorf("节点 ID 不能为空（仅限字母、数字、连字符与下划线）")
	}
	np.ID = id
	if strings.TrimSpace(np.Name) == "" {
		np.Name = id
	}
	if strings.TrimSpace(np.Version) == "" {
		np.Version = "0.1.0"
	}
	if len(np.Outputs) == 0 {
		np.Outputs = []string{"next"}
	}
	if strings.TrimSpace(np.ScriptName) == "" {
		switch np.Runner.Kind {
		case "exec":
			np.ScriptName = "entrypoint.sh"
		case "jev":
			np.ScriptName = "question.txt"
		default:
			np.ScriptName = "prompt.md"
		}
	}
	np.ScriptName = filepath.Base(np.ScriptName)

	if m.nodesDir() != "" {
		nodeDir := filepath.Join(m.nodesDir(), id)
		if err := os.MkdirAll(nodeDir, 0o700); err != nil {
			return NodePlugin{}, err
		}
		scriptPath := filepath.Join(nodeDir, np.ScriptName)
		perm := os.FileMode(0o600)
		if np.Runner.Kind == "exec" {
			perm = 0o700
		}
		if err := os.WriteFile(scriptPath, []byte(np.ScriptBody), perm); err != nil {
			return NodePlugin{}, err
		}
		// Write clean `node.json` manifest alongside the script file.
		manifestCopy := np
		b, err := json.MarshalIndent(manifestCopy, "", "  ")
		if err != nil {
			return NodePlugin{}, err
		}
		if err := os.WriteFile(filepath.Join(nodeDir, "node.json"), b, 0o600); err != nil {
			return NodePlugin{}, err
		}
		if err := SyncNodeContractFile(nodeDir, np); err != nil {
			return NodePlugin{}, err
		}
	}
	return np, nil
}

func (m *Manager) handleNodesAPI(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	switch r.Method {
	case http.MethodGet:
		_ = json.NewEncoder(w).Encode(map[string]any{
			"nodes": m.ListNodePlugins(),
		})
	case http.MethodPost:
		var np NodePlugin
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 512<<10)).Decode(&np); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		saved, err := m.SaveNodePlugin(np)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "message": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":    true,
			"node":  saved,
			"nodes": m.ListNodePlugins(),
		})
	case http.MethodDelete:
		id := sanitizeWorkflowID(r.URL.Query().Get("id"))
		if id != "" && m.nodesDir() != "" {
			_ = os.RemoveAll(filepath.Join(m.nodesDir(), id))
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":    true,
			"nodes": m.ListNodePlugins(),
		})
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}
