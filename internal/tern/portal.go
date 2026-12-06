package tern

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
)

func (m *Manager) checkToken(r *http.Request) bool {
	given := r.URL.Query().Get("token")
	if given == "" {
		given = strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	}
	if len(given) != len(m.portalToken) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(given), []byte(m.portalToken)) == 1
}

// EnsurePortal starts the portal used by the DAG and terminal views.
func (m *Manager) EnsurePortal() error {
	m.mu.Lock()
	closed, running := m.closed, m.portalSrv != nil
	m.mu.Unlock()
	if closed {
		return errors.New("tern manager is closed")
	}
	if running {
		return nil
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	_, port, err := net.SplitHostPort(ln.Addr().String())
	if err != nil {
		_ = ln.Close()
		return err
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/", m.handlePortalPage)
	mux.HandleFunc("/api/frame", m.handlePortalFrame)
	mux.HandleFunc("/api/input", m.handlePortalInput)
	mux.HandleFunc("/dag", m.handleDAGPage)
	mux.HandleFunc("/api/dag", m.handleDAGState)
	mux.HandleFunc("/api/dag/workflows", m.handleDAGWorkflows)
	mux.HandleFunc("/api/dag/launch-node", m.handleDAGLaunchNode)
	mux.HandleFunc("/api/nodes", m.handleNodesAPI)

	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      45 * time.Second,
		IdleTimeout:       time.Minute,
	}
	m.mu.Lock()
	if m.closed || m.portalSrv != nil {
		closed := m.closed
		m.mu.Unlock()
		_ = ln.Close()
		if closed {
			return errors.New("tern manager is closed")
		}
		return nil
	}
	m.portalAddr = "localhost:" + port
	m.portalSrv = srv
	m.mu.Unlock()
	go func() {
		_ = srv.Serve(ln)
	}()
	return nil
}

func (m *Manager) handlePortalFrame(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	block := strings.TrimSpace(r.URL.Query().Get("block"))
	if block == "" {
		st, err := m.Status(r.Context())
		if err == nil && len(st.Tabs) > 0 {
			block = st.Tabs[0].BlockID
			for _, t := range st.Tabs {
				if t.Shown {
					block = t.BlockID
					break
				}
			}
		}
	}
	if block == "" {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"block": "",
			"html":  "<pre style=\"color:#9aa0b4\">当前暂无活跃 Tern 标签页，点击上方「+ Claude / Codex / AGY」新建 Agent 终端。</pre>",
		})
		return
	}
	html, err := m.CaptureHTML(r.Context(), block, true)
	if err != nil {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"block": block,
			"error": err.Error(),
		})
		return
	}
	sum := sha256.Sum256([]byte(html))
	etag := `"` + hex.EncodeToString(sum[:12]) + `"`
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("ETag", etag)
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"block": block,
		"html":  html,
	})
}

func (m *Manager) handlePortalInput(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req SendParams
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	if err := m.SendInput(r.Context(), req); err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_, _ = w.Write([]byte(`{"ok":true}`))
}

func (m *Manager) handlePortalPage(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	m.mu.Lock()
	webGPUURL := m.webGPUURL
	m.mu.Unlock()

	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	page := strings.ReplaceAll(portalPageHTML, "__WEBGPU_ORIGIN_URL__", fmt.Sprintf("%q", webGPUURL))
	_, _ = w.Write([]byte(page))
}

const portalPageHTML = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Kephal · Tern Agent Viewport</title>
<style>
  :root {
    --bg: #0f111a;
    --fg: #e4e7f2;
    --muted: #7f879e;
    --border: rgba(255,255,255,0.09);
    --pill: rgba(24,28,42,0.86);
    --accent: #6366f1;
  }
  html[data-theme="light"] {
    --bg: #161925;
    --fg: #edf0f7;
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100%;
    background: var(--bg); color: var(--fg);
    font-family: ui-monospace, "JetBrains Mono", "SF Mono", Menlo, Consolas, monospace;
    overflow: hidden;
  }
  #term-scroll {
    width: 100%; height: 100%;
    overflow-y: auto; overflow-x: auto;
    padding: 14px 16px 28px 16px;
    outline: none;
    cursor: text;
  }
  #term-scroll pre {
    margin: 0;
    padding: 0 !important;
    background: transparent !important;
    font-family: inherit;
    font-size: 13px;
    line-height: 1.46;
    white-space: pre-wrap;
    word-break: break-word;
    transition: opacity 180ms cubic-bezier(0.22, 1, 0.36, 1), transform 180ms cubic-bezier(0.22, 1, 0.36, 1);
  }
  #term-scroll pre.entering {
    opacity: 0;
    transform: translateY(5px);
  }
  #hud {
    position: fixed; right: 12px; bottom: 10px;
    display: flex; align-items: center; gap: 8px;
    padding: 4px 10px; border-radius: 999px;
    background: var(--pill); border: 1px solid var(--border);
    backdrop-filter: blur(8px);
    font-family: system-ui, -apple-system, sans-serif;
    font-size: 11px; color: var(--muted);
    user-select: none; z-index: 10;
    transition: border-color 180ms ease, box-shadow 180ms ease, opacity 180ms ease;
  }
  #hud .dot {
    width: 6px; height: 6px; border-radius: 50%; background: #22c55e;
    transition: box-shadow 180ms ease, background 180ms ease;
  }
  #hud.focused .dot { box-shadow: 0 0 0 3px rgba(34,197,94,0.25); }
  #hud button {
    background: rgba(99,102,241,0.18); color: #c7d2fe;
    border: 1px solid rgba(99,102,241,0.38); border-radius: 6px;
    padding: 2px 7px; font-size: 11px; cursor: pointer;
    transition: background 150ms ease, transform 150ms ease;
  }
  #hud button:hover { background: rgba(99,102,241,0.32); }
  #ime-input {
    position: fixed; left: 8px; bottom: 8px; width: 1px; height: 1px;
    opacity: 0; border: 0; padding: 0; margin: 0; resize: none; outline: none;
    background: transparent; color: transparent; z-index: -1;
  }
  #webgpu-frame {
    display: none; position: fixed; inset: 0; width: 100%; height: 100%; border: 0;
  }
</style>
</head>
<body>
<div id="term-scroll" tabindex="0" aria-label="Tern Agent Terminal">
  <pre id="screen">正在连接宿主机 Tern 会话守护进程…</pre>
</div>
<textarea id="ime-input" autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false" aria-hidden="true"></textarea>
<iframe id="webgpu-frame"></iframe>
<div id="hud">
  <span class="dot"></span>
  <span id="status-text">点击画面可直接输入对话（支持中文输入法 / 粘贴）</span>
  <button id="toggle-webgpu" style="display:none" type="button">切换原生 WebGPU</button>
</div>
<script>
(() => {
  const params = new URLSearchParams(location.search);
  const token = params.get("token") || "";
  let block = params.get("block") || "";
  const theme = params.get("theme") || "dark";
  document.documentElement.setAttribute("data-theme", theme);

  const webGPUOriginURL = __WEBGPU_ORIGIN_URL__;
  const scroller = document.getElementById("term-scroll");
  const imeInput = document.getElementById("ime-input");
  const screenEl = document.getElementById("screen");
  const hud = document.getElementById("hud");
  const statusText = document.getElementById("status-text");
  const toggleBtn = document.getElementById("toggle-webgpu");
  const iframe = document.getElementById("webgpu-frame");

  let etag = "";
  let firstFrameRendered = false;
  let stickBottom = true;
  let usingWebGPU = false;
  let composing = false;

  function focusTerminalInput() {
    if (usingWebGPU) return;
    if (window.getSelection && window.getSelection().toString()) return;
    imeInput.focus({ preventScroll: true });
  }

  if (webGPUOriginURL && navigator.gpu) {
    toggleBtn.style.display = "inline-block";
    toggleBtn.addEventListener("click", () => {
      usingWebGPU = !usingWebGPU;
      if (usingWebGPU) {
        iframe.src = webGPUOriginURL;
        iframe.style.display = "block";
        scroller.style.display = "none";
        toggleBtn.textContent = "切回单标签聚焦视图";
        statusText.textContent = "Tern WebGPU 模式";
      } else {
        iframe.style.display = "none";
        scroller.style.display = "block";
        toggleBtn.textContent = "切换原生 WebGPU";
        focusTerminalInput();
      }
    });
  }

  scroller.addEventListener("scroll", () => {
    const gap = scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight;
    stickBottom = gap < 36;
  });
  scroller.addEventListener("mouseup", () => focusTerminalInput());
  imeInput.addEventListener("focus", () => hud.classList.add("focused"));
  imeInput.addEventListener("blur", () => hud.classList.remove("focused"));

  async function pollFrame() {
    if (usingWebGPU) return;
    try {
      const headers = etag ? { "If-None-Match": etag } : {};
      const res = await fetch("/api/frame?token=" + encodeURIComponent(token) + "&block=" + encodeURIComponent(block), { headers });
      if (res.status === 304) return;
      if (!res.ok) return;
      etag = res.headers.get("ETag") || "";
      const data = await res.json();
      if (data.block && !block) block = data.block;
      if (data.html) {
        const wrap = document.createElement("div");
        wrap.innerHTML = data.html;
        const pre = wrap.querySelector("pre");
        if (pre) {
          screenEl.innerHTML = pre.innerHTML;
        } else {
          screenEl.textContent = data.html;
        }
        if (!firstFrameRendered) {
          firstFrameRendered = true;
          screenEl.classList.add("entering");
          requestAnimationFrame(() => screenEl.classList.remove("entering"));
        }
        if (stickBottom) scroller.scrollTop = scroller.scrollHeight;
        const focused = document.activeElement === imeInput || document.activeElement === scroller;
        statusText.textContent = "Block #" + (data.block || block) + (focused ? " · 键盘就绪（可直接打字对话）" : " · 点击画面激活输入");
      } else if (data.error) {
        statusText.textContent = data.error;
      }
    } catch (_) {}
  }

  async function sendInput(kind, value) {
    if (!block || !value) return;
    try {
      await fetch("/api/input?token=" + encodeURIComponent(token), {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ block_id: block, kind, value })
      });
      setTimeout(pollFrame, 35);
    } catch (_) {}
  }

  const keyMap = {
    Enter: "Enter", Backspace: "Backspace", Tab: "Tab", Escape: "Escape",
    ArrowUp: "Up", ArrowDown: "Down", ArrowLeft: "Left", ArrowRight: "Right",
    Home: "Home", End: "End", PageUp: "PageUp", PageDown: "PageDown", Delete: "Delete"
  };

  imeInput.addEventListener("compositionstart", () => { composing = true; });
  imeInput.addEventListener("compositionend", (e) => {
    composing = false;
    const committed = e.data || imeInput.value;
    imeInput.value = "";
    if (committed) sendInput("text", committed);
  });
  imeInput.addEventListener("input", () => {
    if (composing) return;
    const val = imeInput.value;
    imeInput.value = "";
    if (val) sendInput("text", val);
  });

  function handleSpecialKeys(e) {
    if (e.isComposing || composing) return;
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "c" && window.getSelection()?.toString()) {
      return; // Allow normal text copy when selection exists
    }
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "v") {
      return; // Let native paste event fire
    }
    if (e.ctrlKey && !e.altKey && !e.metaKey && e.key.length === 1) {
      e.preventDefault();
      sendInput("keys", "ctrl+" + e.key.toLowerCase());
      return;
    }
    if (keyMap[e.key]) {
      e.preventDefault();
      sendInput("keys", keyMap[e.key]);
      return;
    }
    if (e.currentTarget === scroller && !e.ctrlKey && !e.metaKey && e.key.length === 1) {
      e.preventDefault();
      imeInput.focus({ preventScroll: true });
      sendInput("text", e.key);
    }
  }

  imeInput.addEventListener("keydown", handleSpecialKeys);
  scroller.addEventListener("keydown", handleSpecialKeys);

  function handlePaste(e) {
    const txt = e.clipboardData?.getData("text/plain");
    if (txt) {
      e.preventDefault();
      sendInput("paste", txt);
    }
  }
  imeInput.addEventListener("paste", handlePaste);
  scroller.addEventListener("paste", handlePaste);

  pollFrame();
  setInterval(pollFrame, 160);
  setTimeout(focusTerminalInput, 60);
})();
</script>
</body>
</html>
`

func (m *Manager) workflowsDir() string {
	if strings.TrimSpace(m.dataDir) == "" {
		return ""
	}
	return filepath.Join(m.dataDir, "workflows")
}

func sanitizeWorkflowID(id string) string {
	id = strings.TrimSpace(id)
	if id == "" || len(id) > 64 {
		return ""
	}
	var b strings.Builder
	for _, r := range id {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// ListSavedWorkflows returns only human-authored workflows saved on disk under `<dataDir>/workflows/`.
// On a fresh install with no saved workflows, it returns an empty slice.
func (m *Manager) ListSavedWorkflows() []WorkflowMeta {
	dir := m.workflowsDir()
	if dir == "" {
		return []WorkflowMeta{}
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return []WorkflowMeta{}
	}
	var saved []WorkflowMeta
	idxByID := make(map[string]int)
	addEntry := func(id, name string) {
		if name == "" {
			name = id
		}
		if idx, exists := idxByID[id]; exists {
			saved[idx].Name = name
			return
		}
		idxByID[id] = len(saved)
		saved = append(saved, WorkflowMeta{ID: id, Name: name, Builtin: false})
	}
	for _, ent := range entries {
		if ent.IsDir() || !strings.HasSuffix(ent.Name(), ".json") {
			continue
		}
		id := sanitizeWorkflowID(strings.TrimSuffix(ent.Name(), ".json"))
		if id == "" {
			continue
		}
		raw, rerr := os.ReadFile(filepath.Join(dir, ent.Name()))
		if rerr != nil {
			continue
		}
		var doc struct {
			Name string `json:"name"`
		}
		_ = json.Unmarshal(raw, &doc)
		addEntry(id, strings.TrimSpace(doc.Name))
	}
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		id := sanitizeWorkflowID(ent.Name())
		if id == "" {
			continue
		}
		raw, rerr := os.ReadFile(filepath.Join(dir, ent.Name(), "flow.json"))
		if rerr != nil {
			continue
		}
		var doc struct {
			Name string `json:"name"`
		}
		_ = json.Unmarshal(raw, &doc)
		addEntry(id, strings.TrimSpace(doc.Name))
	}
	sort.Slice(saved, func(i, j int) bool { return saved[i].Name < saved[j].Name })
	if saved == nil {
		return []WorkflowMeta{}
	}
	return saved
}

// ListWorkflows returns built-in starter workflows plus any human-authored workflows saved on disk.
func (m *Manager) ListWorkflows() []WorkflowMeta {
	builtins := []WorkflowMeta{
		{ID: "pr_merge", Name: "PR Merge 双盲验收流", Builtin: true},
		{ID: "bug_fix", Name: "Bug 复现与修复流", Builtin: true},
		{ID: "feature", Name: "新功能双轨契约流", Builtin: true},
	}
	seen := map[string]int{
		"pr_merge": 0,
		"bug_fix":  1,
		"feature":  2,
	}
	dir := m.workflowsDir()
	if dir == "" {
		return builtins
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return builtins
	}
	var customs []WorkflowMeta
	customIdx := make(map[string]int)
	addEntry := func(id, name string) {
		if idx, isBuiltin := seen[id]; isBuiltin {
			if name != "" {
				builtins[idx].Name = name
			}
			return
		}
		if name == "" {
			name = id
		}
		if idx, exists := customIdx[id]; exists {
			customs[idx].Name = name
			return
		}
		customIdx[id] = len(customs)
		customs = append(customs, WorkflowMeta{ID: id, Name: name, Builtin: false})
	}
	// First load legacy single-file `<id>.json`, then let directory package `<id>/flow.json` take precedence.
	for _, ent := range entries {
		if ent.IsDir() || !strings.HasSuffix(ent.Name(), ".json") {
			continue
		}
		id := sanitizeWorkflowID(strings.TrimSuffix(ent.Name(), ".json"))
		if id == "" {
			continue
		}
		raw, rerr := os.ReadFile(filepath.Join(dir, ent.Name()))
		if rerr != nil {
			continue
		}
		var doc struct {
			Name string `json:"name"`
		}
		_ = json.Unmarshal(raw, &doc)
		addEntry(id, strings.TrimSpace(doc.Name))
	}
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		id := sanitizeWorkflowID(ent.Name())
		if id == "" {
			continue
		}
		raw, rerr := os.ReadFile(filepath.Join(dir, ent.Name(), "flow.json"))
		if rerr != nil {
			continue
		}
		var doc struct {
			Name string `json:"name"`
		}
		_ = json.Unmarshal(raw, &doc)
		addEntry(id, strings.TrimSpace(doc.Name))
	}
	sort.Slice(customs, func(i, j int) bool { return customs[i].Name < customs[j].Name })
	return append(builtins, customs...)
}

// LoadWorkflowJSON loads a saved workflow file by ID if present on disk.
// Supports both `<dataDir>/workflows/<id>/flow.json` (preferred) and legacy
// `<dataDir>/workflows/<id>.json`.
func (m *Manager) LoadWorkflowJSON(id string) json.RawMessage {
	clean := sanitizeWorkflowID(id)
	if clean == "" {
		return nil
	}
	dir := m.workflowsDir()
	if dir == "" {
		return nil
	}
	if raw, err := os.ReadFile(filepath.Join(dir, clean, "flow.json")); err == nil {
		return raw
	}
	raw, err := os.ReadFile(filepath.Join(dir, clean+".json"))
	if err != nil {
		return nil
	}
	return raw
}

func (m *Manager) handleDAGWorkflows(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"workflows": m.ListWorkflows(),
	})
}

func (m *Manager) handleDAGState(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	switch r.Method {
	case http.MethodGet:
		id := sanitizeWorkflowID(r.URL.Query().Get("id"))
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		if id != "" {
			if saved := m.LoadWorkflowJSON(id); len(saved) > 0 {
				_, _ = w.Write(saved)
				return
			}
		}
		m.dagMu.RLock()
		raw := m.dagState
		m.dagMu.RUnlock()
		if id == "" && len(raw) > 0 {
			_, _ = w.Write(raw)
			return
		}
		_, _ = w.Write([]byte(`{}`))
	case http.MethodPost:
		var raw json.RawMessage
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 512<<10)).Decode(&raw); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		var meta struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		}
		_ = json.Unmarshal(raw, &meta)
		m.dagMu.Lock()
		m.dagState = raw
		m.dagMu.Unlock()

		if id := sanitizeWorkflowID(meta.ID); id != "" && m.workflowsDir() != "" {
			_ = os.MkdirAll(m.workflowsDir(), 0o700)
			_ = os.WriteFile(filepath.Join(m.workflowsDir(), id+".json"), raw, 0o600)
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":        true,
			"workflows": m.ListWorkflows(),
		})
	case http.MethodDelete:
		id := sanitizeWorkflowID(r.URL.Query().Get("id"))
		if id != "" && m.workflowsDir() != "" {
			_ = os.Remove(filepath.Join(m.workflowsDir(), id+".json"))
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":        true,
			"workflows": m.ListWorkflows(),
		})
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func (m *Manager) handleDAGLaunchNode(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req LaunchNodeParams
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	res := m.LaunchDAGNode(r.Context(), req)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	resp, _ := json.Marshal(res)
	_, _ = w.Write(resp)
}

func (m *Manager) handleDAGPage(w http.ResponseWriter, r *http.Request) {
	if !m.checkToken(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	_, _ = w.Write([]byte(dagCanvasHTML))
}
