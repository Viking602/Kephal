package extensions

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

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
	// Vortex's own directory. Stage merged auth.json (including Codex OAuth bridge) and
	// models.json (bridged Codex models + custom Pi providers) without mutating host files.
	unlinkIfPointsOutside(filepath.Join(stagedAgent, "sessions"), opts.DataDir)
	_ = ensureLinkedPersistentDir(sessionsDir, filepath.Join(stagedAgent, "sessions"))
	stagePiCredentialsAndModels(opts.HomeDir, stagedAgent, opts.ConfigEnv, opts.isCodexPiBridgeEnabled(), opts.CodexModels, opts.ModelProviders, opts.ProxyBaseURL, opts.ProxyToken)

	// Write pure mcp.json (strictly managed MCP servers with direct tool exposure).
	mcpBody, err := marshalJSONMCPConfig(plan.EnabledMCPs, "pi")
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(filepath.Join(stagedAgent, "mcp.json"), mcpBody, 0o600); err != nil {
		return nil, summary, err
	}

	// Stage a clean settings.json preserving only non-resource default model/provider preferences
	// read-only from ~/.pi/agent/settings.json (never symlinking host settings).
	settingsBody := buildPiCleanSettingsJSON(opts.HomeDir)
	if err := writeFileAtomic(filepath.Join(stagedAgent, "settings.json"), settingsBody, 0o600); err != nil {
		return nil, summary, err
	}

	// Collect enabled Pi-native extensions/packages so Vortex mounts them cleanly via `-e`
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

	// Generate Vortex's zero-dependency Pi bridge extension for permission modes,
	// desktop input guard, and unified lifecycle hooks (skipped in interactive CLI mode
	// unless hooks are enabled so TUI confirmation stays natural).
	bridgePath := filepath.Join(stagedAgent, "vortex-bridge.mjs")
	needBridge := !opts.InteractiveCLI || len(plan.EnabledHooks) > 0
	if needBridge {
		bridgeSrc, err := buildPiBridgeExtensionJS(plan.EnabledHooks, opts.VortexExe, opts.DataDir, opts.InteractiveCLI)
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
// user-configured custom Pi model providers into Vortex's isolated stagedAgent dir.
func stagePiCredentialsAndModels(homeDir, stagedAgent string, cfgEnv []domain.EnvVar, bridgeCodex bool, codexModels []domain.ModelInfo, providers []domain.CustomModelProvider, proxyBaseURL, proxyToken string) {
	var proxyOpts agent.PiProxyOptions
	if strings.TrimSpace(proxyBaseURL) != "" && strings.TrimSpace(proxyToken) != "" {
		proxyOpts = agent.PiProxyOptions{
			CodexProxyURL: strings.TrimRight(strings.TrimSpace(proxyBaseURL), "/") + "/_vortex/pi-codex",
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
//  1. Enforces Vortex permission modes (VORTEX_PI_PERMISSION_MODE) via `ctx.ui.confirm()`
//     so RPC approval-required / auto-accept-edits / auto modes flow natively into Vortex cards.
//  2. Bridges Vortex lifecycle hooks (PreToolUse, PostToolUse, SessionStart, UserPromptSubmit,
//     Stop, PreCompact, PostCompact, SessionEnd) including the cross-runtime Desktop Input Guard.
func buildPiBridgeExtensionJS(hooks []domain.HookItem, vortexExe, dataDir string, interactiveCLI bool) ([]byte, error) {
	var compiled []piBridgeHookEntry
	for _, it := range hooks {
		hk := it.Config
		if !domain.HookEventSupportsRuntime(hk.Event, "pi") {
			continue
		}
		cmd := buildHookCommand(hk, "pi", vortexExe, dataDir)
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

	script := fmt.Sprintf(`// Auto-generated by Vortex runtime isolation. Do not edit manually.
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";

const VORTEX_HOOKS = %s;
const ENFORCE_PERMISSIONS = %s;

const READONLY_TOOLS = new Set(["read", "grep", "find", "ls", "list_mcp_resources", "list_mcp_resource_templates", "read_mcp_resource", "tool_search"]);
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
  const matching = VORTEX_HOOKS.filter((h) => h.event === eventName && (!toolName || matchesTool(h.matcher, toolName)));
  for (const h of matching) {
    const isWin = process.platform === "win32";
    const shell = isWin ? (process.env.ComSpec || "cmd.exe") : "/bin/sh";
    const args = isWin ? ["/d", "/s", "/c", h.command] : ["-c", h.command];
    const res = spawnSync(shell, args, {
      input: JSON.stringify(payload || {}),
      cwd: h.cwd || cwd || process.cwd(),
      encoding: "utf8",
      timeout: Math.max(1, h.timeout_sec || 30) * 1000,
      windowsHide: true,
    });
    if (res.status === 2) {
      const reason = (res.stderr || res.stdout || "").trim() || "Blocked by Vortex hook";
      return { blocked: true, reason };
    }
  }
  return { blocked: false, reason: "" };
}

export default function (pi) {
  const readActiveServiceTier = () => {
    const file = String(process.env.VORTEX_PI_SERVICE_TIER_FILE || "").trim();
    if (file) {
      try {
        const raw = readFileSync(file, "utf8").trim().toLowerCase();
        if (raw) return raw;
      } catch {}
    }
    return String(process.env.VORTEX_PI_SERVICE_TIER || "").trim().toLowerCase();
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
    const mode = String(process.env.VORTEX_PI_PERMISSION_MODE || "full-access").toLowerCase();
    const lowTool = toolName.toLowerCase();
    if (mode === "subagent-readonly") {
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
