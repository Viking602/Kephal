package extensions

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"hash"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

// --- Pi Materializer (`pi --mode rpc` & interactive `pi`) ---

type piMaterializer struct{}

func (piMaterializer) RuntimeID() string { return "pi" }

func (piMaterializer) Materialize(opts MaterializeOptions, plan resolvedPlan) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	summary := domain.RuntimeIsolationSummary{
		Runtime:            "pi",
		CleanStartup:       true,
		ProfileHash:        plan.ProfileHash,
		EnabledSkillCount:  len(plan.EnabledSkills),
		DisabledSkillCount: len(plan.DisabledSkills),
		EnabledMCPCount:    len(plan.EnabledMCPs),
		EnabledPluginCount: len(plan.EnabledPlugins),
		EnabledHookCount:   len(plan.EnabledHooks),
		SystemItemCount:    len(plan.SystemItems),
		IsolatedSources:    isolatedSourcesForRuntime("pi"),
	}
	if strings.TrimSpace(opts.DataDir) == "" {
		return nil, summary, fmt.Errorf("%w: data directory is required for Pi isolation", domain.ErrInvalid)
	}

	scopeKey := "global"
	if wt := platform.CanonicalPath(firstNonEmpty(opts.Worktree, opts.ProjectPath)); wt != "" {
		h := domain.Digest([]byte(wt))
		if len(h) > 12 {
			h = h[:12]
		}
		scopeKey = "wt-" + h
	}
	if opts.InteractiveCLI {
		scopeKey = "cli-" + scopeKey
	} else if opts.SubagentRole == domain.RoleDAGNodeReadOnly {
		scopeKey += "-dag-ro"
	} else if opts.SubagentRole == domain.RoleDAGNode {
		scopeKey += "-dag"
	} else if opts.isSubagent() {
		if opts.isReadOnlySubagent() || opts.ReadOnlyPlan {
			scopeKey += "-sub-ro"
		} else {
			scopeKey += "-sub"
		}
	}

	baseRoot := filepath.Join(opts.DataDir, "runtime-profiles", "pi")
	stagedAgent := filepath.Join(baseRoot, scopeKey)
	stateRoot := filepath.Join(baseRoot, "state")
	sessionsDir := filepath.Join(stateRoot, "sessions")
	if err := os.MkdirAll(stagedAgent, 0o700); err != nil {
		return nil, summary, err
	}
	if err := os.MkdirAll(sessionsDir, 0o700); err != nil {
		return nil, summary, err
	}

	// Keep ALL mutable Pi state (sessions, mcp.log, settings, extensions) strictly inside
	// Kephal's own directory. Stage merged auth.json (including Codex OAuth bridge) and
	// models.json (bridged Codex models + custom Pi providers) without mutating host files.
	unlinkIfPointsOutside(filepath.Join(stagedAgent, "sessions"), opts.DataDir)
	_ = ensureLinkedPersistentDir(sessionsDir, filepath.Join(stagedAgent, "sessions"))
	stagePiCredentialsAndModels(opts.HomeDir, stagedAgent, opts.ConfigEnv, opts.isCodexPiBridgeEnabled(), opts.CodexModels, opts.ModelProviders, opts.ProxyBaseURL, opts.ProxyToken)

	// Write pure mcp.json (strictly managed MCP servers with direct tool exposure)
	// and pre-acknowledge them in stagedAgent/mcp-trust.json (pi_agent_rust v2 trust store,
	// strictly inside Kephal's isolated dataDir — never touching host ~/.pi/agent/mcp-trust.json).
	// Forward Kephal session grant env vars explicitly via ${VAR:-} because pi_agent_rust's
	// StdioTransport calls env_clear() before spawning stdio MCP servers.
	piMCPs := withPiBuiltinMCPEnv(plan.EnabledMCPs)
	mcpBody, err := marshalJSONMCPConfig(piMCPs, "pi")
	if err != nil {
		return nil, summary, err
	}
	mcpJSONPath := filepath.Join(stagedAgent, "mcp.json")
	if err := writeFileAtomic(mcpJSONPath, mcpBody, 0o600); err != nil {
		return nil, summary, err
	}
	trustBody, err := buildPiMCPTrustJSON(piMCPs, mcpJSONPath, firstNonEmpty(opts.Worktree, opts.ProjectPath, stagedAgent))
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(filepath.Join(stagedAgent, "mcp-trust.json"), trustBody, 0o600); err != nil {
		return nil, summary, err
	}

	// Stage a clean settings.json preserving only non-resource default model/provider preferences
	// read-only from ~/.pi/agent/settings.json (never symlinking host settings).
	settingsBody := buildPiCleanSettingsJSON(opts.HomeDir)
	if err := writeFileAtomic(filepath.Join(stagedAgent, "settings.json"), settingsBody, 0o600); err != nil {
		return nil, summary, err
	}

	// Collect enabled Pi-native extensions/packages so Kephal mounts them cleanly via `-e`
	// while keeping `--no-extensions` active against unmanaged host ~/.pi/agent clutter.
	var piNativePaths []string
	seenPiMount := make(map[string]bool)
	piMountedPkgIDs := make(map[string]bool)
	for _, up := range plan.EnabledPlugins {
		if up.Item.Format != domain.PluginFormatPi && len(up.Item.PiNativeExtra) == 0 {
			continue
		}
		mountPath, isPkgDir := resolvePiExtensionMountPath(up.Item.Path)
		if mountPath == "" {
			continue
		}
		ck := canonicalDirKey(mountPath)
		if seenPiMount[ck] {
			continue
		}
		seenPiMount[ck] = true
		piNativePaths = append(piNativePaths, mountPath)
		if isPkgDir && up.Item.ID != "" {
			piMountedPkgIDs[strings.ToLower(up.Item.ID)] = true
		}
	}

	// Stage enabled skills under stagedAgent/skills/ and pass explicit --no-skills + --skill.
	// Skip skills already belonging to a Pi package mounted as a directory via `-e <pkgDir>`
	// so Pi does not emit duplicate-skill diagnostics while still unpacking them for other agents.
	stagedSkills := make([]domain.SkillItem, 0, len(plan.EnabledSkills))
	for _, sk := range plan.EnabledSkills {
		if sk.PluginID != "" && piMountedPkgIDs[strings.ToLower(sk.PluginID)] {
			continue
		}
		stagedSkills = append(stagedSkills, sk)
	}
	skillsDir := filepath.Join(stagedAgent, "skills")
	if err := syncSkillSymlinks(skillsDir, stagedSkills); err != nil {
		return nil, summary, err
	}

	extraArgs := []string{
		"--agent-dir", stagedAgent,
		"--session-dir", sessionsDir,
		"--no-extensions",
		"--no-skills",
		"--no-approve",
	}
	if len(plan.EnabledMCPs) > 0 {
		extraArgs = append(extraArgs, "-e", "builtin:mcp")
	} else {
		extraArgs = append(extraArgs, "--no-mcp")
	}
	for _, extPath := range piNativePaths {
		extraArgs = append(extraArgs, "-e", extPath)
	}
	if len(stagedSkills) > 0 {
		extraArgs = append(extraArgs, "--skill", skillsDir)
	}

	// Generate Kephal's zero-dependency Pi bridge extension for permission modes,
	// desktop input guard, and unified lifecycle hooks (skipped in interactive CLI mode
	// unless hooks are enabled so TUI confirmation stays natural).
	bridgePath := filepath.Join(stagedAgent, "kephal-bridge.mjs")
	needBridge := !opts.InteractiveCLI || len(plan.EnabledHooks) > 0
	if needBridge {
		bridgeSrc, err := buildPiBridgeExtensionJS(plan.EnabledHooks, opts.KephalExe, opts.DataDir, opts.InteractiveCLI)
		if err != nil {
			return nil, summary, err
		}
		if err := writeFileAtomic(bridgePath, bridgeSrc, 0o600); err != nil {
			return nil, summary, err
		}
		extraArgs = append(extraArgs, "-e", bridgePath)
	} else {
		_ = os.Remove(bridgePath)
	}

	pruneStaleDirs(baseRoot, scopeKey, 10, "state", "ephemeral", "probe-agent", "unmanaged", "cli-unmanaged")

	return &agent.RuntimeProfile{
		Hash:          plan.ProfileHash,
		CleanStartup:  true,
		ExtraArgs:     extraArgs,
		Env: []domain.EnvVar{
			{Key: "PI_CODING_AGENT_DIR", Value: stagedAgent},
			{Key: "PI_CODING_AGENT_SESSION_DIR", Value: sessionsDir},
		},
		WorkDir:       stagedAgent,
		EnabledSkills: toAgentSkillCommands("pi", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

// stagePiCredentialsAndModels merges host ~/.pi/agent/{auth,models}.json (read-only),
// bridged Codex host credentials/models (via dynamic loopback proxy when available), and
// user-configured custom Pi model providers into Kephal's isolated stagedAgent dir.
func stagePiCredentialsAndModels(homeDir, stagedAgent string, cfgEnv []domain.EnvVar, bridgeCodex bool, codexModels []domain.ModelInfo, providers []domain.CustomModelProvider, proxyBaseURL, proxyToken string) {
	var proxyOpts agent.PiProxyOptions
	if strings.TrimSpace(proxyBaseURL) != "" && strings.TrimSpace(proxyToken) != "" {
		base := strings.TrimRight(strings.TrimSpace(proxyBaseURL), "/")
		proxyOpts = agent.PiProxyOptions{
			BaseURL:       base,
			CodexProxyURL: base + "/_kephal/pi-codex",
			ProxyToken:    strings.TrimSpace(proxyToken),
		}
	}
	_ = agent.StagePiAuthAndModelsWithProxy(stagedAgent, homeDir, envVarsToStrings(cfgEnv), bridgeCodex, codexModels, providers, proxyOpts)
	if strings.TrimSpace(homeDir) == "" {
		return
	}
	realAgent := filepath.Join(homeDir, ".pi", "agent")
	if canonicalDirKey(realAgent) == canonicalDirKey(stagedAgent) {
		return
	}
	src := filepath.Join(realAgent, "mcp-auth.json")
	if _, err := os.Lstat(src); err == nil {
		_ = ensureSymlink(src, filepath.Join(stagedAgent, "mcp-auth.json"))
	}
}

// buildPiCleanSettingsJSON copies only safe model/thinking defaults from ~/.pi/agent/settings.json
// (ignoring host packages, extensions, skills, themes, prompts) so clean startup honors the
// user's default model without inheriting unmanaged extensions.
func buildPiCleanSettingsJSON(homeDir string) []byte {
	out := map[string]any{
		"quietStartup": true,
	}
	if strings.TrimSpace(homeDir) != "" {
		if raw, err := os.ReadFile(filepath.Join(homeDir, ".pi", "agent", "settings.json")); err == nil {
			var host map[string]any
			if json.Unmarshal(raw, &host) == nil {
				for _, k := range []string{"defaultProvider", "defaultModel", "defaultThinkingLevel", "enabledModels"} {
					if v, ok := host[k]; ok && v != nil {
						out[k] = v
					}
				}
			}
		}
	}
	b, err := json.MarshalIndent(out, "", "  ")
	if err != nil {
		return []byte("{\"quietStartup\":true}\n")
	}
	return append(b, '\n')
}

type piBridgeHookEntry struct {
	Event      string `json:"event"`
	Matcher    string `json:"matcher,omitempty"`
	Command    string `json:"command"`
	Cwd        string `json:"cwd,omitempty"`
	TimeoutSec int    `json:"timeout_sec"`
}

// buildPiBridgeExtensionJS generates a self-contained ESM Pi extension that:
//  1. Enforces Kephal permission modes (KEPHAL_PI_PERMISSION_MODE) via `ctx.ui.confirm()`
//     so RPC approval-required / auto-accept-edits / auto modes flow natively into Kephal cards.
//  2. Bridges Kephal lifecycle hooks (PreToolUse, PostToolUse, SessionStart, UserPromptSubmit,
//     Stop, PreCompact, PostCompact, SessionEnd) including the cross-runtime Desktop Input Guard.
func buildPiBridgeExtensionJS(hooks []domain.HookItem, kephalExe, dataDir string, interactiveCLI bool) ([]byte, error) {
	var compiled []piBridgeHookEntry
	for _, it := range hooks {
		hk := it.Config
		if !domain.HookEventSupportsRuntime(hk.Event, "pi") {
			continue
		}
		cmd := buildHookCommand(hk, "pi", kephalExe, dataDir)
		if strings.TrimSpace(cmd) == "" {
			continue
		}
		timeout := hk.TimeoutSec
		if timeout <= 0 || timeout > 600 {
			timeout = 30
		}
		compiled = append(compiled, piBridgeHookEntry{
			Event:      string(domain.NormalizeHookEvent(hk.Event)),
			Matcher:    strings.TrimSpace(hk.Matcher),
			Command:    cmd,
			Cwd:        strings.TrimSpace(hk.Cwd),
			TimeoutSec: timeout,
		})
	}
	hooksJSON, err := json.Marshal(compiled)
	if err != nil {
		return nil, err
	}

	enforcePerms := "true"
	if interactiveCLI {
		enforcePerms = "false"
	}

	script := fmt.Sprintf(`// Auto-generated by Kephal runtime isolation. Do not edit manually.
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";

const KEPHAL_HOOKS = %s;
const ENFORCE_PERMISSIONS = %s;

const READONLY_TOOLS = new Set([
  "read",
  "grep",
  "find",
  "ls",
  "list_mcp_resources",
  "list_mcp_resource_templates",
  "read_mcp_resource",
  "tool_search",
  "xdev",
  "dag_node_result",
  "mcp__kephal__dag_node_result",
  "thread_list",
  "mcp__kephal__thread_list",
  "session_messages",
  "mcp__kephal__session_messages",
  "task_status",
  "mcp__kephal__task_status",
  "artifact_read",
  "mcp__kephal__artifact_read",
  "list_agents",
  "mcp__kephal__list_agents",
  "subagent_status",
  "mcp__kephal__subagent_status",
  "subagent_wait",
  "mcp__kephal__subagent_wait",
]);
const EDIT_TOOLS = new Set(["edit", "write"]);
const SHELL_TOOLS = new Set(["bash", "powershell"]);
const DANGEROUS_SHELL_RE = /(^|[;&|\s])(rm\s+-[a-z]*r[a-z]*f|rm\s+-[a-z]*f[a-z]*r|sudo\s|mkfs\.|dd\s+if=|git\s+push\s+.*--force|git\s+reset\s+--hard|shutdown|reboot|format\s+[a-z]:)/i;

function matchesTool(matcher, name) {
  if (!matcher || matcher === "*" || matcher === ".*") return true;
  try {
    return new RegExp("^(?:" + matcher + ")$", "i").test(String(name || ""));
  } catch {
    return matcher.toLowerCase() === String(name || "").toLowerCase();
  }
}

function runHooks(eventName, toolName, payload, cwd) {
  const matching = KEPHAL_HOOKS.filter((h) => h.event === eventName && (!toolName || matchesTool(h.matcher, toolName)));
  for (const h of matching) {
    const isWin = process.platform === "win32";
    const shell = isWin ? (process.env.ComSpec || "cmd.exe") : "/bin/sh";
    const args = isWin ? ["/d", "/s", "/c", h.command] : ["-c", h.command];
    const res = spawnSync(shell, args, {
      input: JSON.stringify(payload || {}),
      cwd: h.cwd || cwd || process.cwd(),
      // Inherit the full agent environment (e.g. KEPHAL_DAG_* node identity).
      env: process.env,
      encoding: "utf8",
      timeout: Math.max(1, h.timeout_sec || 30) * 1000,
      windowsHide: true,
    });
    if (res.status === 2) {
      const reason = (res.stderr || res.stdout || "").trim() || "Blocked by Kephal hook";
      return { blocked: true, reason };
    }
  }
  return { blocked: false, reason: "" };
}

export default function (pi) {
  const readActiveServiceTier = () => {
    const file = String(process.env.KEPHAL_PI_SERVICE_TIER_FILE || "").trim();
    if (file) {
      try {
        const raw = readFileSync(file, "utf8").trim().toLowerCase();
        if (raw) return raw;
      } catch {}
    }
    return String(process.env.KEPHAL_PI_SERVICE_TIER || "").trim().toLowerCase();
  };

  pi.on("before_provider_request", async (event, ctx) => {
    const payload = event?.payload;
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
      return;
    }
    const tier = readActiveServiceTier();
    if (!tier) {
      return;
    }
    const model = ctx?.model;
    const api = String(model?.api || "").toLowerCase();
    const provider = String(model?.provider || "").toLowerCase();
    const supportsTier =
      api === "openai-codex-responses" ||
      (api === "openai-responses" &&
        (provider === "openai" || provider === "openai-codex" || provider === "magpie" || provider.startsWith("magpie-")));
    if (!supportsTier) {
      return;
    }
    const next = { ...payload };
    if (tier === "priority" || tier === "ultrafast") {
      next.service_tier = tier;
    } else if (tier === "default" || tier === "standard") {
      delete next.service_tier;
    }
    return next;
  });

  pi.on("session_start", async (_event, ctx) => {
    runHooks("SessionStart", "", { event: "SessionStart", cwd: ctx?.cwd || process.cwd() }, ctx?.cwd);
  });

  pi.on("input", async (event, ctx) => {
    const r = runHooks("UserPromptSubmit", "", { event: "UserPromptSubmit", text: event?.text || "", cwd: ctx?.cwd || process.cwd() }, ctx?.cwd);
    if (r.blocked) {
      ctx?.ui?.notify?.(r.reason, "warning");
      return { action: "handled" };
    }
  });

  pi.on("tool_call", async (event, ctx) => {
    const toolName = String(event?.toolName || "");
    const input = event?.input || {};
    const hookRes = runHooks("PreToolUse", toolName, {
      hook_event_name: "PreToolUse",
      tool_name: toolName,
      tool_input: input,
      cwd: ctx?.cwd || process.cwd(),
    }, ctx?.cwd);
    if (hookRes.blocked) {
      return { block: true, reason: hookRes.reason };
    }

    if (!ENFORCE_PERMISSIONS) {
      return;
    }
    const mode = String(process.env.KEPHAL_PI_PERMISSION_MODE || "full-access").toLowerCase();
    const lowTool = toolName.toLowerCase();
    if (mode === "subagent-readonly") {
      if (lowTool.startsWith("mcp_context_kephal")) {
        return;
      }
      if (!READONLY_TOOLS.has(lowTool)) {
        return { block: true, reason: "Subagent is running in read-only mode; only read-only tools are permitted." };
      }
      return;
    }
    if (!ctx?.hasUI) {
      return;
    }
    if (mode === "" || mode === "full-access") {
      return;
    }
    if (READONLY_TOOLS.has(lowTool) || lowTool === "mcp__kephal__ask_user" || lowTool === "mcp__kephal__list_agents" || lowTool === "mcp__kephal__subagent_status" || lowTool === "mcp__kephal__subagent_wait" || lowTool === "mcp__kephal__subagent_cancel") {
      return;
    }
    if (mode === "auto-accept-edits" && (EDIT_TOOLS.has(lowTool) || lowTool.startsWith("mcp__kephal__"))) {
      return;
    }
    if (mode === "auto") {
      if (!SHELL_TOOLS.has(lowTool)) {
        return;
      }
      const cmdText = String(input.command || "");
      if (!DANGEROUS_SHELL_RE.test(cmdText)) {
        return;
      }
    }
    const preview = SHELL_TOOLS.has(lowTool)
      ? String(input.command || JSON.stringify(input))
      : (input.path ? (toolName + " " + input.path) : JSON.stringify(input));
    const ok = await ctx.ui.confirm("Allow " + toolName + "?", String(preview).slice(0, 1200));
    if (!ok) {
      return { block: true, reason: "Denied by user" };
    }
  });

  pi.on("tool_result", async (event, ctx) => {
    const toolName = String(event?.toolName || "");
    runHooks("PostToolUse", toolName, {
      hook_event_name: "PostToolUse",
      tool_name: toolName,
      tool_input: event?.input || {},
      is_error: Boolean(event?.isError),
      cwd: ctx?.cwd || process.cwd(),
    }, ctx?.cwd);
  });

  pi.on("agent_end", async (_event, ctx) => {
    runHooks("Stop", "", { event: "Stop", cwd: ctx?.cwd || process.cwd() }, ctx?.cwd);
  });

  pi.on("session_before_compact", async (_event, ctx) => {
    const r = runHooks("PreCompact", "", { event: "PreCompact", cwd: ctx?.cwd || process.cwd() }, ctx?.cwd);
    if (r.blocked) return { cancel: true };
  });

  pi.on("session_compact", async (_event, ctx) => {
    runHooks("PostCompact", "", { event: "PostCompact", cwd: ctx?.cwd || process.cwd() }, ctx?.cwd);
  });

  pi.on("session_shutdown", async (_event, ctx) => {
    runHooks("SessionEnd", "", { event: "SessionEnd", cwd: ctx?.cwd || process.cwd() }, ctx?.cwd);
  });
}
`, string(hooksJSON), enforcePerms)

	return []byte(script), nil
}

const piMCPTrustFingerprintDomain = "pi_agent_rust:mcp-trust-surface:v3"

// withPiBuiltinMCPEnv clones mcps and adds ${VAR:-} passthrough declarations for
// Kephal's built-in stdio MCP servers so pi_agent_rust's env_clear() preserves
// per-run session grant variables while keeping mcp-trust fingerprints stable.
func withPiBuiltinMCPEnv(mcps []domain.MCPItem) []domain.MCPItem {
	out := make([]domain.MCPItem, len(mcps))
	for i, item := range mcps {
		cloned := item
		cloned.Config = item.Config.Clone()
		if cloned.Config.Origin == domain.OriginKephal && cloned.Config.Transport != domain.MCPTransportHTTP {
			if cloned.Config.Env == nil {
				cloned.Config.Env = make(map[string]string, 3)
			}
			if _, ok := cloned.Config.Env[agent.ToolTokenEnv]; !ok {
				cloned.Config.Env[agent.ToolTokenEnv] = "${" + agent.ToolTokenEnv + ":-}"
			}
			if _, ok := cloned.Config.Env[agent.ThreadIDEnv]; !ok {
				cloned.Config.Env[agent.ThreadIDEnv] = "${" + agent.ThreadIDEnv + ":-}"
			}
			if goruntime.GOOS == "linux" {
				if _, ok := cloned.Config.Env["LD_LIBRARY_PATH"]; !ok {
					cloned.Config.Env["LD_LIBRARY_PATH"] = "${LD_LIBRARY_PATH:-}"
				}
			}
		}
		out[i] = cloned
	}
	return out
}

type piMCPTrustFile struct {
	Version uint32                      `json:"version"`
	Servers map[string]piMCPTrustRecord `json:"servers"`
}

type piMCPTrustRecord struct {
	State       string                  `json:"state"`
	Fingerprint string                  `json:"fingerprint"`
	By          string                  `json:"by"`
	At          string                  `json:"at"`
	Execution   *piMCPExecutionIdentity `json:"execution,omitempty"`
	Audit       []piMCPTrustAuditEntry  `json:"audit"`
}

type piMCPExecutionIdentity struct {
	ResolvedPath  string `json:"resolvedPath"`
	ContentSha256 string `json:"contentSha256"`
}

type piMCPTrustAuditEntry struct {
	At          string `json:"at"`
	Action      string `json:"action"`
	By          string `json:"by"`
	Fingerprint string `json:"fingerprint"`
}

// buildPiMCPTrustJSON constructs a pi_agent_rust v2 mcp-trust.json acknowledging
// Kephal-staged MCP servers strictly inside Kephal's isolated stagedAgent dir.
func buildPiMCPTrustJSON(mcps []domain.MCPItem, mcpJSONPath, workRoot string) ([]byte, error) {
	now := time.Now().UTC().Format(time.RFC3339)
	doc := piMCPTrustFile{
		Version: 2,
		Servers: make(map[string]piMCPTrustRecord, len(mcps)),
	}
	sourceFile := piCanonicalPath(mcpJSONPath)
	workspaceRoot := piCanonicalPath(workRoot)

	for _, item := range mcps {
		srv := item.Config
		id := strings.TrimSpace(srv.ID)
		if id == "" {
			continue
		}
		effectiveCwd := workspaceRoot
		if cwd := strings.TrimSpace(srv.Cwd); cwd != "" {
			if filepath.IsAbs(cwd) {
				effectiveCwd = piCanonicalPath(cwd)
			} else if workspaceRoot != "" {
				effectiveCwd = piCanonicalPath(filepath.Join(workspaceRoot, cwd))
			} else {
				effectiveCwd = piCanonicalPath(cwd)
			}
		}

		var (
			cmdPtr        *string
			args          []string
			envMap        map[string]string
			urlPtr        *string
			headersMap    map[string]string
			transportHint *string
			execIdent     *piMCPExecutionIdentity
		)
		if srv.Transport == domain.MCPTransportHTTP {
			u := srv.URL
			urlPtr = &u
			hint := "http"
			transportHint = &hint
			headersMap = make(map[string]string, len(srv.Headers)+1)
			for k, v := range srv.Headers {
				headersMap[k] = v
			}
			if srv.BearerTokenEnv != "" {
				if tok := strings.TrimSpace(os.Getenv(srv.BearerTokenEnv)); tok != "" && headersMap["Authorization"] == "" {
					headersMap["Authorization"] = "Bearer " + tok
				}
			}
		} else {
			cmd := srv.Command
			cmdPtr = &cmd
			args = srv.Args
			envMap = srv.Env
			execIdent = resolvePiMCPExecutionIdentity(cmd, effectiveCwd)
		}

		h := sha256.New()
		piHashPart(h, "domain", []byte(piMCPTrustFingerprintDomain))
		piHashPart(h, "name", []byte(id))
		piHashOptional(h, "command", cmdPtr)
		piHashStrings(h, "args", args)
		piHashDefinitions(h, "env", envMap, false)
		piHashOptional(h, "url", urlPtr)
		piHashDefinitions(h, "headers", headersMap, true)
		piHashOptional(h, "transport_hint", transportHint)
		piHashPart(h, "provenance", []byte("global"))
		piHashPart(h, "source_file", []byte(sourceFile))
		piHashPart(h, "effective_cwd", []byte(effectiveCwd))
		piHashPart(h, "workspace_root", []byte(workspaceRoot))
		fp := hex.EncodeToString(h.Sum(nil))

		doc.Servers[id] = piMCPTrustRecord{
			State:       "acknowledged",
			Fingerprint: fp,
			By:          "operator",
			At:          now,
			Execution:   execIdent,
			Audit: []piMCPTrustAuditEntry{
				{
					At:          now,
					Action:      "acknowledged",
					By:          "operator",
					Fingerprint: fp,
				},
			},
		}
	}
	b, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, err
	}
	return append(b, '\n'), nil
}

func piCanonicalPath(raw string) string {
	p := strings.TrimSpace(raw)
	if p == "" {
		return ""
	}
	if abs, err := filepath.Abs(p); err == nil {
		p = abs
	}
	if eval, err := filepath.EvalSymlinks(p); err == nil {
		return eval
	}
	return filepath.Clean(p)
}

func resolvePiMCPExecutionIdentity(rawCommand, effectiveCwd string) *piMCPExecutionIdentity {
	trimmed := strings.TrimSpace(rawCommand)
	if trimmed == "" {
		return nil
	}
	var candidate string
	switch {
	case filepath.IsAbs(trimmed):
		candidate = trimmed
	case strings.ContainsAny(trimmed, `/\`):
		if effectiveCwd != "" {
			candidate = filepath.Join(effectiveCwd, trimmed)
		} else {
			candidate = trimmed
		}
	default:
		found, err := exec.LookPath(trimmed)
		if err != nil {
			return nil
		}
		candidate = found
	}
	resolved, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		return nil
	}
	resolved, err = filepath.Abs(resolved)
	if err != nil {
		return nil
	}
	info, err := os.Stat(resolved)
	if err != nil || !info.Mode().IsRegular() {
		return nil
	}
	sum, err := sha256FileHex(resolved)
	if err != nil {
		return nil
	}
	return &piMCPExecutionIdentity{
		ResolvedPath:  resolved,
		ContentSha256: sum,
	}
}

func sha256FileHex(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func piHashPart(h hash.Hash, label string, value []byte) {
	var lenBuf [8]byte
	binary.BigEndian.PutUint64(lenBuf[:], uint64(len(label)))
	_, _ = h.Write(lenBuf[:])
	_, _ = h.Write([]byte(label))
	binary.BigEndian.PutUint64(lenBuf[:], uint64(len(value)))
	_, _ = h.Write(lenBuf[:])
	_, _ = h.Write(value)
}

func piHashOptional(h hash.Hash, label string, value *string) {
	if value != nil {
		piHashPart(h, label+".state", []byte("present"))
		piHashPart(h, label, []byte(*value))
		return
	}
	piHashPart(h, label+".state", []byte("absent"))
}

func piHashStrings(h hash.Hash, label string, values []string) {
	var countBuf [8]byte
	binary.BigEndian.PutUint64(countBuf[:], uint64(len(values)))
	piHashPart(h, label+".count", countBuf[:])
	for _, v := range values {
		piHashPart(h, label+".item", []byte(v))
	}
}

func piHashDefinitions(h hash.Hash, label string, entries map[string]string, normalizeNames bool) {
	type kv struct {
		k string
		v string
	}
	sorted := make([]kv, 0, len(entries))
	for k, v := range entries {
		if normalizeNames {
			k = strings.ToLower(k)
		}
		sorted = append(sorted, kv{k: k, v: v})
	}
	sort.Slice(sorted, func(i, j int) bool {
		if sorted[i].k != sorted[j].k {
			return sorted[i].k < sorted[j].k
		}
		return sorted[i].v < sorted[j].v
	})
	var countBuf [8]byte
	binary.BigEndian.PutUint64(countBuf[:], uint64(len(sorted)))
	piHashPart(h, label+".count", countBuf[:])
	for _, item := range sorted {
		kind, def := "literal", item.v
		if rest, ok := strings.CutPrefix(item.v, "$ENV:"); ok {
			kind, def = "env_ref", rest
		} else if rest, ok := strings.CutPrefix(item.v, "$CMD:"); ok {
			kind, def = "command_ref", rest
		}
		piHashPart(h, label+".name", []byte(item.k))
		piHashPart(h, label+".value_kind", []byte(kind))
		piHashPart(h, label+".value_definition", []byte(def))
	}
}
