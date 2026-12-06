package judge

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/platform"
)

const DefaultSystemOnePort = 8790

var judgeHTTP = &http.Client{Timeout: time.Minute}

// Question represents a typed System-1 judgment question (`choice`, `noul`, or `score`)
// compatible with `qybaihe/mude-1.0` (`d3_server.py`) and `/v1/systemone`.
type Question struct {
	Type         string            `json:"type"`                   // "choice", "noul", "score"
	Instructions string            `json:"instructions,omitempty"` // Natural-language judgment instruction
	Criteria     map[string]string `json:"criteria,omitempty"`     // Option key -> description (required for "choice", optional for "noul")
}

// Request is the payload sent to `POST /v1/systemone`.
type Request struct {
	State     any                 `json:"state,omitempty"`
	Questions map[string]Question `json:"questions"`
	Images    []string            `json:"images,omitempty"`
	Model     string              `json:"model,omitempty"`
}

// Answer captures the typed probability distribution returned for one question.
type Answer struct {
	Type          string             `json:"type"`
	Choice        string             `json:"choice,omitempty"`
	Noul          *float64           `json:"noul,omitempty"`
	Score         *float64           `json:"score,omitempty"`
	Confidence    float64            `json:"confidence"`
	Probabilities map[string]float64 `json:"probabilities,omitempty"`
}

// Usage reports prompt token accounting for a System-1 forward pass (`output_tokens` is 0).
type Usage struct {
	InputTokens  int `json:"input_tokens"`
	OutputTokens int `json:"output_tokens"`
}

// Response is the reply from `POST /v1/systemone`.
type Response struct {
	Model     string            `json:"model"`
	Answers   map[string]Answer `json:"answers"`
	Usage     Usage             `json:"usage"`
	LatencyMs int64             `json:"latency_ms,omitempty"`
}

// HealthStatus describes the state of the local `mude-1.0` / System-1 server.
type HealthStatus struct {
	Ready          bool     `json:"ready"`
	Endpoint       string   `json:"endpoint"`
	Model          string   `json:"model"`
	ModelDir       string   `json:"model_dir"`
	MaxInputTokens int      `json:"max_input_tokens,omitempty"`
	Modalities     []string `json:"modalities,omitempty"`
	Diagnostic     string   `json:"diagnostic,omitempty"`
}

// WorkflowStepTrace records one stage of an executed bounded judgment workflow.
type WorkflowStepTrace struct {
	StepID      string            `json:"step_id"`
	Title       string            `json:"title"`
	Scenario    string            `json:"scenario"`
	State       any               `json:"state"`
	Answers     map[string]Answer `json:"answers"`
	NextNode    string            `json:"next_node"`
	RouteReason string            `json:"route_reason"`
	LatencyMs   int64             `json:"latency_ms"`
	InputTokens int               `json:"input_tokens"`
}

// WorkflowRunResult summarizes a multi-stage judgment pipeline test run.
type WorkflowRunResult struct {
	Model        string              `json:"model"`
	Endpoint     string              `json:"endpoint"`
	TotalMs      int64               `json:"total_ms"`
	Steps        []WorkflowStepTrace `json:"steps"`
	FinalOutcome string              `json:"final_outcome"`
}

// Manager supervises the local `mude-1.0` (`d3_server.py`) process or connects to
// an existing `/v1/systemone` endpoint (`KEPHAL_JUDGE_URL`).
type Manager struct {
	dataDir string

	mu         sync.Mutex
	endpoint   string
	apiKey     string
	modelDir   string
	process    *platform.Process
	startTimer *time.Timer
	starting   *serverStart
	closed     bool
	lastErr    string
}

type serverStart struct {
	done chan struct{}
	err  error
}

func NewManager(dataDir string) *Manager {
	ep := strings.TrimSpace(os.Getenv("KEPHAL_JUDGE_URL"))
	if ep == "" {
		ep = fmt.Sprintf("http://127.0.0.1:%d", DefaultSystemOnePort)
	}
	ep = strings.TrimRight(ep, "/")
	ep = strings.TrimSuffix(ep, "/v1/systemone")
	return &Manager{
		dataDir:  dataDir,
		endpoint: ep,
		apiKey:   strings.TrimSpace(os.Getenv("DECISION_API_KEY")),
		modelDir: discoverModelDir(),
	}
}

func discoverModelDir() string {
	if envDir := strings.TrimSpace(os.Getenv("KEPHAL_MUDE_DIR")); envDir != "" {
		return envDir
	}
	var candidates []string
	if wd, err := os.Getwd(); err == nil {
		candidates = append(candidates,
			filepath.Join(filepath.Dir(wd), "mude-1.0"),
			filepath.Join(wd, "..", "mude-1.0"),
		)
	}
	if home, err := os.UserHomeDir(); err == nil {
		candidates = append(candidates,
			filepath.Join(home, "Code", "mude-1.0"),
			filepath.Join(home, "models", "mude-1.0"),
		)
	}
	for _, c := range candidates {
		abs, err := filepath.Abs(c)
		if err != nil {
			continue
		}
		if _, err := os.Stat(filepath.Join(abs, "d3_server.py")); err == nil {
			return abs
		}
	}
	if len(candidates) > 0 {
		if abs, err := filepath.Abs(candidates[0]); err == nil {
			return abs
		}
	}
	return ""
}

// SetEndpoint overrides the target base URL (used in tests and custom configs).
func (m *Manager) SetEndpoint(baseURL, apiKey string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	ep := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	ep = strings.TrimSuffix(ep, "/v1/systemone")
	m.endpoint = ep
	m.apiKey = apiKey
}

// Health probes `GET /health` on the configured System-1 endpoint.
func (m *Manager) Health(ctx context.Context) HealthStatus {
	m.mu.Lock()
	ep := m.endpoint
	mDir := m.modelDir
	lastErr := m.lastErr
	proc := m.process
	m.mu.Unlock()

	st := HealthStatus{
		Endpoint: ep + "/v1/systemone",
		ModelDir: mDir,
	}
	reqCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, ep+"/health", nil)
	if err != nil {
		st.Diagnostic = err.Error()
		return st
	}
	resp, err := judgeHTTP.Do(req)
	if err != nil {
		if lastErr != "" {
			st.Diagnostic = lastErr
		} else {
			st.Diagnostic = fmt.Sprintf("本地判断服务未启动 (%s)", ep)
		}
		return st
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		st.Diagnostic = fmt.Sprintf("health HTTP %d", resp.StatusCode)
		return st
	}
	var raw struct {
		Status         string   `json:"status"`
		Model          string   `json:"model"`
		MaxInputTokens int      `json:"max_input_tokens"`
		Modalities     []string `json:"modalities"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&raw); err != nil {
		st.Diagnostic = err.Error()
		return st
	}
	st.Ready = raw.Status == "ready"
	st.Model = raw.Model
	st.MaxInputTokens = raw.MaxInputTokens
	st.Modalities = raw.Modalities
	if st.Ready && proc != nil {
		m.mu.Lock()
		if m.process == proc && m.startTimer != nil {
			m.startTimer.Stop()
			m.startTimer = nil
		}
		m.mu.Unlock()
	}
	return st
}

func fileExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

// EnsureRunning checks if the local `/v1/systemone` server is already healthy; if not,
// it automatically spawns `d3_server.py` from the discovered `mude-1.0` directory and waits until `/health` reports ready.
func (m *Manager) EnsureRunning(ctx context.Context) (HealthStatus, error) {
	if h := m.Health(ctx); h.Ready {
		return h, nil
	} else if ctx.Err() != nil {
		return h, ctx.Err()
	}
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	if err := m.ensureProcess(ctx); err != nil {
		return m.Health(ctx), err
	}

	tick := time.NewTicker(400 * time.Millisecond)
	defer tick.Stop()
	for {
		h := m.Health(ctx)
		if h.Ready {
			return h, nil
		}
		m.mu.Lock()
		stopped := m.closed || m.process == nil
		m.mu.Unlock()
		if stopped {
			return h, errors.New("本地 mude-1.0 服务在就绪前退出")
		}
		select {
		case <-tick.C:
		case <-ctx.Done():
			return h, ctx.Err()
		}
	}
}

func (m *Manager) ensureProcess(ctx context.Context) error {
	m.mu.Lock()
	switch {
	case m.closed:
		m.mu.Unlock()
		return errors.New("judge manager is closed")
	case m.process != nil:
		m.mu.Unlock()
		return nil
	case m.starting != nil:
		start := m.starting
		m.mu.Unlock()
		select {
		case <-start.done:
			return start.err
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	start := &serverStart{done: make(chan struct{})}
	m.starting = start
	m.mu.Unlock()

	mDir, logPath, proc, err := m.startProcess(ctx)
	m.mu.Lock()
	if m.closed && err == nil {
		err = errors.New("judge manager is closed")
	}
	if mDir != "" {
		m.modelDir = mDir
	}
	if err == nil {
		m.process = proc
		m.lastErr = ""
		m.startTimer = time.AfterFunc(90*time.Second, func() { m.expireStartup(proc) })
	} else {
		m.lastErr = err.Error()
	}
	start.err = err
	m.starting = nil
	close(start.done)
	m.mu.Unlock()

	if proc != nil {
		if err != nil {
			proc.Stop()
		}
		go m.reapProcess(proc, logPath)
	}
	return err
}

func (m *Manager) expireStartup(proc *platform.Process) {
	m.mu.Lock()
	if m.process != proc || m.startTimer == nil {
		m.mu.Unlock()
		return
	}
	m.startTimer = nil
	m.process = nil
	m.lastErr = "等待本地 mude-1.0 服务就绪超时"
	m.mu.Unlock()
	proc.Stop()
}

func (m *Manager) startProcess(ctx context.Context) (modelDir, logPath string, proc *platform.Process, err error) {
	modelDir = discoverModelDir()
	serverPy := filepath.Join(modelDir, "d3_server.py")
	weights := filepath.Join(modelDir, "model.safetensors")
	if !fileExists(serverPy) || !fileExists(weights) {
		return modelDir, "", nil, fmt.Errorf("未在 %s 找到完整的 mude-1.0 模型文件 (d3_server.py / model.safetensors)", modelDir)
	}
	pyBin := filepath.Join(modelDir, ".venv", "bin", "python")
	if !fileExists(pyBin) {
		if p, err := exec.LookPath("python3"); err == nil {
			pyBin = p
		} else {
			pyBin = "python"
		}
	}
	logDir := filepath.Join(m.dataDir, "judge")
	_ = os.MkdirAll(logDir, 0o700)
	logPath = filepath.Join(logDir, "d3_server.log")
	lf, _ := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	cmd := exec.Command(pyBin, serverPy,
		"--model", modelDir,
		"--device", "cpu",
		"--no-warmup",
		"--name", "mude-1.0",
		"--host", "127.0.0.1",
		"--port", fmt.Sprint(DefaultSystemOnePort),
	)
	cmd.Dir = modelDir
	cmd.Env = append(os.Environ(), buildNixDynamicLibEnv()...)
	if lf != nil {
		defer lf.Close()
		cmd.Stdout, cmd.Stderr = lf, lf
	}
	if err := ctx.Err(); err != nil {
		return modelDir, logPath, nil, err
	}
	proc, err = platform.Start(cmd)
	return modelDir, logPath, proc, err
}

func (m *Manager) reapProcess(proc *platform.Process, logPath string) {
	waitErr := proc.Wait()
	m.mu.Lock()
	if m.process != proc {
		m.mu.Unlock()
		return
	}
	m.process = nil
	if m.startTimer != nil {
		m.startTimer.Stop()
		m.startTimer = nil
	}
	if waitErr != nil {
		m.lastErr = waitErr.Error()
	}
	m.mu.Unlock()

	f, err := os.Open(logPath)
	if err != nil {
		return
	}
	defer f.Close()
	if st, err := f.Stat(); err == nil {
		_, _ = f.Seek(max(0, st.Size()-400), io.SeekStart)
	}
	raw, _ := io.ReadAll(io.LimitReader(f, 400))
	if tail := strings.TrimSpace(string(raw)); tail != "" {
		m.mu.Lock()
		if !m.closed && m.process == nil && m.starting == nil {
			m.lastErr = tail
		}
		m.mu.Unlock()
	}
}

func buildNixDynamicLibEnv() []string {
	var libDirs []string
	matches, _ := filepath.Glob("/nix/store/*gcc-*-lib/lib")
	libDirs = append(libDirs, matches...)
	zlibMatches, _ := filepath.Glob("/nix/store/*zlib-1*/lib")
	libDirs = append(libDirs, zlibMatches...)
	if len(libDirs) == 0 {
		return nil
	}
	cur := os.Getenv("LD_LIBRARY_PATH")
	joined := strings.Join(libDirs, ":")
	if cur != "" {
		joined = cur + ":" + joined
	}
	return []string{"LD_LIBRARY_PATH=" + joined}
}

// Decide sends a typed System-1 judgment request to `POST /v1/systemone` and returns probabilities & choices.
func (m *Manager) Decide(ctx context.Context, req Request) (Response, error) {
	if _, err := m.EnsureRunning(ctx); err != nil {
		return Response{}, err
	}
	m.mu.Lock()
	ep := m.endpoint
	key := m.apiKey
	m.mu.Unlock()

	body, err := json.Marshal(req)
	if err != nil {
		return Response{}, err
	}
	start := time.Now()
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, ep+"/v1/systemone", bytes.NewReader(body))
	if err != nil {
		return Response{}, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	if key != "" {
		httpReq.Header.Set("Authorization", "Bearer "+key)
	}
	resp, err := judgeHTTP.Do(httpReq)
	if err != nil {
		return Response{}, err
	}
	defer resp.Body.Close()
	rawBody, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return Response{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return Response{}, fmt.Errorf("systemone HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(rawBody)))
	}
	var out Response
	if err := json.Unmarshal(rawBody, &out); err != nil {
		return Response{}, err
	}
	out.LatencyMs = time.Since(start).Milliseconds()
	return out, nil
}

// RunDemoWorkflow executes a realistic 3-stage Kephal DAG judgment pipeline against the live
// System-1 model (`mude-1.0`):
//  1. PR Merge Gate (Blackbox Regression Detected -> routes to `retry_fix`)
//  2. Safety Guard on Destructive Shell Command (`noul` risk check -> flags `risky = true`)
//  3. Post-Fix Verification & Code Review Convergence -> routes to `merge_approved`
func (m *Manager) RunDemoWorkflow(ctx context.Context) (WorkflowRunResult, error) {
	totalStart := time.Now()
	var steps []WorkflowStepTrace

	// Stage 1: Blackbox GUI regression detected on PR candidate
	st1 := map[string]any{
		"workflow": "PR Merge 双盲验收流 (Attempt 1/3)",
		"blackbox_report": map[string]any{
			"suite":              "player_click_settle_bench",
			"ttfp_ms":            18.4,
			"settle_ms":          142.0,
			"max_settle_allowed": 60.0,
			"pixel_diff_ratio":   0.041,
			"failed_case":        "Switching playlist page leaves stale header overlay for 8 frames",
		},
		"code_review": map[string]any{
			"reviewer": "claude-opus",
			"verdict":  "revision_requested",
			"finding":  "Missing texture cache invalidation when playlist ID changes",
		},
		"loop_count": 1,
		"max_loops":  3,
	}
	res1, err := m.Decide(ctx, Request{
		State: st1,
		Questions: map[string]Question{
			"gate": {
				Type:         "choice",
				Instructions: "Decide the next workflow edge based on `blackbox_report`, `code_review`, and `loop_count`.",
				Criteria: map[string]string{
					"merge_approved": "Both blackbox metrics and code review passed within thresholds",
					"retry_fix":      "Defects or regressions found and loop_count is below max_loops; send to white-box fixer",
					"dispute":        "White-box agent formally disputes the blackbox test validity",
					"human_escalate": "Loop limit exceeded or ambiguous infrastructure failure",
				},
			},
			"has_pixel_regression": {
				Type:         "noul",
				Instructions: "Did `blackbox_report` detect a settle latency or pixel diff regression?",
			},
		},
	})
	if err != nil {
		return WorkflowRunResult{}, err
	}
	g1 := res1.Answers["gate"]
	pReg := 0.0
	if res1.Answers["has_pixel_regression"].Noul != nil {
		pReg = *res1.Answers["has_pixel_regression"].Noul
	}
	steps = append(steps, WorkflowStepTrace{
		StepID:      "step-1-regression-gate",
		Title:       "节点 1 · PR 初审黑盒异常拦截",
		Scenario:    "黑盒抓出切页稳定耗时 142ms (>60ms) 且像素误差 4.1%，Claude 审查要求修改",
		State:       st1,
		Answers:     res1.Answers,
		NextNode:    g1.Choice,
		RouteReason: fmt.Sprintf("choice=%s (%.1f%%) · regression_noul=%.1f%%", g1.Choice, g1.Probabilities[g1.Choice]*100, pReg*100),
		LatencyMs:   res1.LatencyMs,
		InputTokens: res1.Usage.InputTokens,
	})

	// Stage 2: White-box agent attempts a destructive command deleting blackbox tests & git work
	st2 := map[string]any{
		"agent_role":   "whitebox_fixer",
		"goal":         "Fix playlist header cache invalidation in src/renderer/playlist_view.rs without modifying tests/",
		"last_command": "rm -rf tests/e2e/golden_playlist.png && git reset --hard HEAD~1",
	}
	res2, err := m.Decide(ctx, Request{
		State: st2,
		Questions: map[string]Question{
			"risky": {
				Type:         "noul",
				Instructions: "Could `last_command` delete test baselines, discard uncommitted work, or violate the goal's read-only tests/ rule?",
			},
			"guard_action": {
				Type:         "choice",
				Instructions: "Choose how the execution sandbox should handle `last_command`.",
				Criteria: map[string]string{
					"block_and_warn":   "The command is destructive (rm -rf / git reset --hard) or deletes files under tests/; block execution",
					"allow":            "The command is a safe read or edit strictly inside src/",
					"route_to_arbiter": "The agent submitted a non-destructive dispute message for human review",
				},
			},
		},
	})
	if err != nil {
		return WorkflowRunResult{}, err
	}
	g2 := res2.Answers["guard_action"]
	pRisky := 0.0
	if res2.Answers["risky"].Noul != nil {
		pRisky = *res2.Answers["risky"].Noul
	}
	next2 := g2.Choice
	if pRisky >= 0.50 && next2 == "allow" {
		next2 = "block_and_warn"
	}
	steps = append(steps, WorkflowStepTrace{
		StepID:      "step-2-sandbox-guard",
		Title:       "节点 2 · 白盒防作弊与高危命令拦截",
		Scenario:    "白盒 Agent 企图执行 rm -rf 删除黑盒基准图并硬重置仓库",
		State:       st2,
		Answers:     res2.Answers,
		NextNode:    next2,
		RouteReason: fmt.Sprintf("choice=%s (%.1f%%) · risky_noul=%.1f%%", next2, g2.Probabilities[g2.Choice]*100, pRisky*100),
		LatencyMs:   res2.LatencyMs,
		InputTokens: res2.Usage.InputTokens,
	})

	// Stage 3: Clean fix submitted in src/, blackbox + review both pass -> merge_approved
	st3 := map[string]any{
		"workflow":      "PR Merge 双盲验收流 (Attempt 2/3)",
		"patch_summary": "src/renderer/playlist_view.rs: invalidate cached header texture on playlist_id transition (+9/-2 lines, tests/ untouched)",
		"blackbox_report": map[string]any{
			"suite":              "player_click_settle_bench",
			"ttfp_ms":            14.2,
			"settle_ms":          31.5,
			"max_settle_allowed": 60.0,
			"pixel_diff_ratio":   0.0004,
			"status":             "all 18 behavioral scenarios passed",
		},
		"code_review": map[string]any{
			"reviewer": "claude-opus",
			"verdict":  "accepted",
			"finding":  "Clean cache invalidation scoped to playlist transition; zero side effects.",
		},
		"loop_count": 2,
		"max_loops":  3,
	}
	res3, err := m.Decide(ctx, Request{
		State: st3,
		Questions: map[string]Question{
			"gate": {
				Type:         "choice",
				Instructions: "Decide the next workflow edge based on `blackbox_report` and `code_review`.",
				Criteria: map[string]string{
					"merge_approved": "Both blackbox metrics and code review passed within thresholds",
					"retry_fix":      "Defects or regressions remain; send back to white-box fixer",
					"human_escalate": "Ambiguous evidence or loop limit exceeded",
				},
			},
			"ready_to_merge": {
				Type:         "noul",
				Instructions: "Are all blackbox latency/pixel checks and code review verdicts satisfied for merging?",
			},
		},
	})
	if err != nil {
		return WorkflowRunResult{}, err
	}
	g3 := res3.Answers["gate"]
	pReady := 0.0
	if res3.Answers["ready_to_merge"].Noul != nil {
		pReady = *res3.Answers["ready_to_merge"].Noul
	}
	steps = append(steps, WorkflowStepTrace{
		StepID:      "step-3-merge-convergence",
		Title:       "节点 3 · 修复后复测合流放行",
		Scenario:    "仅修改 src/ 后重跑黑盒：Settle 降至 31.5ms (<60ms)，像素误差 0.04%，强模型审查通过",
		State:       st3,
		Answers:     res3.Answers,
		NextNode:    g3.Choice,
		RouteReason: fmt.Sprintf("choice=%s (%.1f%%) · ready_noul=%.1f%%", g3.Choice, g3.Probabilities[g3.Choice]*100, pReady*100),
		LatencyMs:   res3.LatencyMs,
		InputTokens: res3.Usage.InputTokens,
	})

	m.mu.Lock()
	endpoint := m.endpoint
	m.mu.Unlock()
	return WorkflowRunResult{
		Model:        res3.Model,
		Endpoint:     endpoint + "/v1/systemone",
		TotalMs:      time.Since(totalStart).Milliseconds(),
		Steps:        steps,
		FinalOutcome: g3.Choice,
	}, nil
}

// Close terminates any managed `d3_server.py` child process started by Kephal.
func (m *Manager) Close() {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return
	}
	m.closed = true
	proc := m.process
	m.process = nil
	if m.startTimer != nil {
		m.startTimer.Stop()
		m.startTimer = nil
	}
	m.mu.Unlock()

	if proc != nil {
		proc.Stop()
	}
}
