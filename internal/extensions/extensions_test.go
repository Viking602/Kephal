package extensions

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
)

func writeSkillFixture(t *testing.T, root, slug, desc string) string {
	t.Helper()
	dir := filepath.Join(root, slug)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	doc := "---\nname: " + slug + "\ndescription: " + desc + "\n---\n\n# " + slug + "\nBody.\n"
	if err := os.WriteFile(filepath.Join(dir, "SKILL.md"), []byte(doc), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestStoreSaveLoadAndValidate(t *testing.T) {
	dir := t.TempDir()
	def, err := LoadSettings(dir)
	if err != nil {
		t.Fatalf("LoadSettings empty: %v", err)
	}
	if !def.IsCleanStartupEnabled() {
		t.Fatal("expected clean startup enabled by default")
	}

	cfg := domain.DefaultExtensionSettings()
	cfg.MCPServers = []domain.MCPServerConfig{
		{
			ID:        "context7",
			Transport: domain.MCPTransportHTTP,
			URL:       "https://mcp.context7.com/mcp",
			Headers:   map[string]string{"X-Key": "abc"},
			Enabled:   true,
			Runtimes:  []string{"claude", "codex"},
		},
		{
			ID:        "fs-local",
			Transport: domain.MCPTransportStdio,
			Command:   "npx",
			Args:      []string{"-y", "@modelcontextprotocol/server-filesystem", "/tmp"},
			Enabled:   true,
		},
	}
	clean, err := ValidateSettings(cfg)
	if err != nil {
		t.Fatalf("ValidateSettings: %v", err)
	}
	if err := SaveSettings(dir, clean); err != nil {
		t.Fatalf("SaveSettings: %v", err)
	}
	loaded, err := LoadSettings(dir)
	if err != nil {
		t.Fatalf("LoadSettings saved: %v", err)
	}
	if len(loaded.MCPServers) != 2 || loaded.MCPServers[0].ID != "context7" {
		t.Fatalf("unexpected loaded MCPs: %+v", loaded.MCPServers)
	}

	// Reserved ID rejected
	bad := domain.DefaultExtensionSettings()
	bad.MCPServers = []domain.MCPServerConfig{{ID: "vortex", Transport: domain.MCPTransportStdio, Command: "echo"}}
	if _, err := ValidateSettings(bad); err == nil {
		t.Fatal("expected reserved MCP ID 'vortex' to fail validation")
	}
}

func TestDiscoveryUniversalAgentsAndHostCandidates(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	work := filepath.Join(tmp, "repo")
	dataDir := filepath.Join(tmp, "data")

	// Universal ~/.agents skills + MCP
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "shared-alpha", "Universal skill alpha")
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "shared-beta", "Universal skill beta")
	if err := os.WriteFile(filepath.Join(home, ".agents", "mcp.json"), []byte(`{
		"mcpServers": {
			"shared-docs": {"url": "https://docs.example.com/mcp"}
		}
	}`), 0o644); err != nil {
		t.Fatal(err)
	}

	// Project .agents skill
	writeSkillFixture(t, filepath.Join(work, ".agents", "skills"), "repo-helper", "Repo helper")

	// Private host CLI clutter (must NOT appear in visible list, only in HostCandidates!)
	writeSkillFixture(t, filepath.Join(home, ".claude", "skills"), "host-claude-only", "Private Claude skill")
	writeSkillFixture(t, filepath.Join(home, ".codex", "skills"), "host-codex-only", "Private Codex skill")
	writeSkillFixture(t, filepath.Join(home, ".codex", "skills", ".system"), "skill-creator", "Codex built-in system skill")
	writeSkillFixture(t, filepath.Join(home, ".gemini", "config", "skills"), "host-agy-only", "Private AGY skill")

	if err := os.MkdirAll(filepath.Join(home, ".codex"), 0o755); err != nil {
		t.Fatal(err)
	}
	codexTOML := `
model = "gpt-5"

[mcp_servers.exa]
url = "https://mcp.exa.ai/mcp"

[mcp_servers.exa.http_headers]
X-Token = "secret"

[mcp_servers.local_runner]
command = "node"
args = ["server.js", "--stdio"]
startup_timeout_sec = 15

[mcp_servers.local_runner.env]
NODE_ENV = "production"
`
	if err := os.WriteFile(filepath.Join(home, ".codex", "config.toml"), []byte(codexTOML), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".claude.json"), []byte(`{
		"mcpServers": {
			"claude-mcp": {"command": "uvx", "args": ["mcp-server-git"]}
		}
	}`), 0o644); err != nil {
		t.Fatal(err)
	}

	settings := domain.DefaultExtensionSettings()
	// Disable shared-beta via override without touching ~/.agents/skills/shared-beta!
	settings.SharedSkillOverrides[SharedSkillKey(domain.OriginSharedAgents, "shared-beta")] = domain.ExtensionOverride{
		Disabled: true,
	}

	visSkills := DiscoverVisibleSkills(settings, home, work)
	if len(visSkills) != 3 {
		t.Fatalf("expected 3 visible skills (repo-helper, shared-alpha, shared-beta), got %d: %+v", len(visSkills), visSkills)
	}
	for _, sk := range visSkills {
		if strings.HasPrefix(sk.Name, "host-") {
			t.Fatalf("private host skill leaked into visible skills: %s", sk.Name)
		}
		if sk.Name == "shared-beta" && sk.Enabled {
			t.Fatal("expected shared-beta to be disabled by override")
		}
		if sk.Name == "shared-alpha" && !sk.Enabled {
			t.Fatal("expected shared-alpha to be enabled by default")
		}
	}

	visMCPs := DiscoverVisibleMCPs(settings, home, work)
	if len(visMCPs) != 1 || visMCPs[0].Config.ID != "shared-docs" || !visMCPs[0].Config.Enabled {
		t.Fatalf("expected 1 visible shared MCP 'shared-docs', got %+v", visMCPs)
	}

	// Host candidates should discover all 3 private host skills (and NOT .system) + 3 private host MCPs
	hostSkills, hostMCPs := ScanHostCandidates(home, visSkills, visMCPs)
	if len(hostSkills) != 3 {
		t.Fatalf("expected 3 host candidate skills (excluding .system), got %d: %+v", len(hostSkills), hostSkills)
	}
	if len(hostMCPs) != 3 {
		t.Fatalf("expected 3 host candidate MCPs (claude-mcp, exa, local_runner), got %d: %+v", len(hostMCPs), hostMCPs)
	}

	// System skills preserve Codex .system skill
	sys := DiscoverSystemSkills(home)
	foundSys := false
	for _, c := range sys["codex"] {
		if c.Name == "skill-creator" && c.Scope == "system" {
			foundSys = true
		}
	}
	if !foundSys {
		t.Fatalf("expected Codex .system skill-creator to be preserved in system skills: %+v", sys["codex"])
	}

	// Test importing a private Claude skill into Akivili-managed directory
	imported, destDir, err := ImportSkill(dataDir, home, filepath.Join(home, ".claude", "skills", "host-claude-only"), domain.OriginHostClaude, false)
	if err != nil {
		t.Fatalf("ImportSkill: %v", err)
	}
	if _, err := os.Stat(filepath.Join(destDir, "SKILL.md")); err != nil {
		t.Fatalf("imported SKILL.md missing: %v", err)
	}
	if imported.ID != "host-claude-only" || !imported.Enabled {
		t.Fatalf("unexpected imported skill metadata: %+v", imported)
	}
}

func TestMaterializeAllThreeRuntimesIsolation(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	work := filepath.Join(tmp, "repo")
	dataDir := filepath.Join(tmp, "data")

	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "shared-on", "Enabled shared skill")
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "shared-off", "Disabled shared skill")
	writeSkillFixture(t, filepath.Join(work, ".agents", "skills"), "proj-on", "Enabled project skill")

	// Real ~/.codex auth + sessions + unmanaged config.toml & sqlite
	if err := os.MkdirAll(filepath.Join(home, ".codex", "sessions"), 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(home, ".codex", "auth.json"), []byte(`{"token":"ok"}`), 0o600)
	_ = os.WriteFile(filepath.Join(home, ".codex", "state_5.sqlite"), []byte("sqlite"), 0o600)

	// Real ~/.gemini/antigravity-cli brain + unmanaged skills
	if err := os.MkdirAll(filepath.Join(home, ".gemini", "antigravity-cli", "brain"), 0o755); err != nil {
		t.Fatal(err)
	}
	writeSkillFixture(t, filepath.Join(home, ".gemini", "antigravity-cli", "skills"), "unmanaged-agy", "Must not leak")

	settings := domain.DefaultExtensionSettings()
	settings.SharedSkillOverrides[SharedSkillKey(domain.OriginSharedAgents, "shared-off")] = domain.ExtensionOverride{
		Disabled: true,
	}
	settings.MCPServers = []domain.MCPServerConfig{
		{
			ID:        "docs",
			Transport: domain.MCPTransportHTTP,
			URL:       "https://docs.example.com/mcp",
			Enabled:   true,
		},
		{
			ID:        "disabled-mcp",
			Transport: domain.MCPTransportStdio,
			Command:   "echo",
			Enabled:   false,
		},
	}

	// 1. Claude materialization
	clProf, clSum, err := Materialize(MaterializeOptions{
		DataDir: dataDir, HomeDir: home, Worktree: work, Runtime: "claude", Settings: settings,
	})
	if err != nil {
		t.Fatalf("Materialize claude: %v", err)
	}
	if !clProf.CleanStartup || clSum.EnabledSkillCount != 2 || clSum.EnabledMCPCount != 1 {
		t.Fatalf("unexpected claude summary: %+v", clSum)
	}
	joined := strings.Join(clProf.ExtraArgs, " ")
	for _, want := range []string{"--setting-sources", "--strict-mcp-config", "--mcp-config", "--settings", "--plugin-dir"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("claude ExtraArgs missing %q: %v", want, clProf.ExtraArgs)
		}
	}
	// Verify skills-plugin has shared-on and proj-on, NOT shared-off
	if _, err := os.Stat(filepath.Join(clProf.WorkDir, "skills-plugin", "skills", "shared-on", "SKILL.md")); err != nil {
		t.Fatalf("claude staged shared-on missing: %v", err)
	}
	if _, err := os.Stat(filepath.Join(clProf.WorkDir, "skills-plugin", "skills", "shared-off")); err == nil {
		t.Fatal("claude staged plugin should NOT include disabled shared-off")
	}
	mcpBytes, err := os.ReadFile(filepath.Join(clProf.WorkDir, "mcp.json"))
	if err != nil {
		t.Fatal(err)
	}
	var parsedMCP map[string]map[string]any
	if err := json.Unmarshal(mcpBytes, &parsedMCP); err != nil {
		t.Fatal(err)
	}
	if _, ok := parsedMCP["mcpServers"]["docs"]; !ok {
		t.Fatalf("claude mcp.json missing enabled 'docs': %s", string(mcpBytes))
	}
	if _, ok := parsedMCP["mcpServers"]["disabled-mcp"]; ok {
		t.Fatalf("claude mcp.json leaked disabled MCP: %s", string(mcpBytes))
	}

	// 2. Codex materialization
	cxProf, cxSum, err := Materialize(MaterializeOptions{
		DataDir: dataDir, HomeDir: home, Worktree: work, Runtime: "codex", Settings: settings,
	})
	if err != nil {
		t.Fatalf("Materialize codex: %v", err)
	}
	if cxSum.EnabledSkillCount != 2 || cxSum.DisabledSkillCount != 1 || cxSum.EnabledMCPCount != 1 {
		t.Fatalf("unexpected codex summary: %+v", cxSum)
	}
	if len(cxProf.Env) < 2 || cxProf.Env[0].Key != "CODEX_HOME" || cxProf.Env[1].Key != "CODEX_SQLITE_HOME" || cxProf.Env[1].Value != filepath.Join(home, ".codex") {
		t.Fatalf("expected CODEX_HOME and CODEX_SQLITE_HOME env overrides, got %+v", cxProf.Env)
	}
	// Auth & sessions symlinked, SQLite NOT symlinked (WAL safe via CODEX_SQLITE_HOME)
	if _, err := os.Lstat(filepath.Join(cxProf.WorkDir, "auth.json")); err != nil {
		t.Fatalf("codex staged home missing auth.json symlink: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(cxProf.WorkDir, "state_5.sqlite")); err == nil {
		t.Fatal("codex staged home must NOT symlink host state_5.sqlite")
	}
	tomlBytes, err := os.ReadFile(filepath.Join(cxProf.WorkDir, "config.toml"))
	if err != nil {
		t.Fatal(err)
	}
	tomlStr := string(tomlBytes)
	for _, want := range []string{"apps = false", "plugins = false", "hooks = false", "shared-off", "enabled = false", "[mcp_servers.docs]"} {
		if !strings.Contains(tomlStr, want) {
			t.Fatalf("codex config.toml missing %q:\n%s", want, tomlStr)
		}
	}
	if strings.Contains(tomlStr, "disabled-mcp") {
		t.Fatalf("codex config.toml leaked disabled-mcp:\n%s", tomlStr)
	}

	// 3. AGY materialization
	agyProf, agySum, err := Materialize(MaterializeOptions{
		DataDir: dataDir, HomeDir: home, Worktree: work, Runtime: "agy", Settings: settings,
	})
	if err != nil {
		t.Fatalf("Materialize agy: %v", err)
	}
	if agySum.EnabledSkillCount != 2 || agySum.EnabledMCPCount != 1 {
		t.Fatalf("unexpected agy summary: %+v", agySum)
	}
	agyJoined := strings.Join(agyProf.ExtraArgs, " ")
	if !strings.Contains(agyJoined, "--gemini-dir") || !strings.Contains(agyJoined, "--include-default-customizations=false") {
		t.Fatalf("unexpected agy ExtraArgs: %v", agyProf.ExtraArgs)
	}
	if _, err := os.Lstat(filepath.Join(agyProf.WorkDir, "antigravity-cli", "brain")); err != nil {
		t.Fatalf("agy staged dir missing brain symlink: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(agyProf.WorkDir, "antigravity-cli", "skills")); err == nil {
		t.Fatal("agy staged dir must NOT symlink unmanaged antigravity-cli/skills")
	}
	if _, err := os.Stat(filepath.Join(agyProf.WorkDir, "config", "skills", "shared-on", "SKILL.md")); err != nil {
		t.Fatalf("agy config/skills missing enabled shared-on: %v", err)
	}
	if _, err := os.Stat(filepath.Join(agyProf.WorkDir, "config", "skills", "shared-off")); err == nil {
		t.Fatal("agy config/skills should NOT contain disabled shared-off")
	}

	// 4. Hash changes when toggling a skill (drives warm-pool invalidation)
	settings2 := settings.Clone()
	settings2.SharedSkillOverrides[SharedSkillKey(domain.OriginSharedAgents, "shared-on")] = domain.ExtensionOverride{Disabled: true}
	cxProf2, _, err := Materialize(MaterializeOptions{
		DataDir: dataDir, HomeDir: home, Worktree: work, Runtime: "codex", Settings: settings2,
	})
	if err != nil {
		t.Fatal(err)
	}
	if cxProf2.Hash == cxProf.Hash {
		t.Fatal("expected Profile.Hash to change when toggling a skill")
	}
}

func TestPluginUnpackingHooksAndProjectOverrides(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	repo := filepath.Join(tmp, "repo")
	wt := filepath.Join(tmp, "worktrees", "wt-42")
	dataDir := filepath.Join(tmp, "data")
	_ = os.MkdirAll(repo, 0o755)
	_ = os.MkdirAll(wt, 0o755)

	// Shared universal skills
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "global-on", "Enabled globally")
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "global-off", "Disabled globally")

	// Create a Claude-format plugin bundle containing Skill + MCP (${CLAUDE_PLUGIN_ROOT}) + Hook + Claude native command
	plugDir := filepath.Join(tmp, "sample-plugin")
	_ = os.MkdirAll(filepath.Join(plugDir, ".claude-plugin"), 0o755)
	_ = os.MkdirAll(filepath.Join(plugDir, "commands"), 0o755)
	_ = os.MkdirAll(filepath.Join(plugDir, "hooks"), 0o755)
	_ = os.WriteFile(filepath.Join(plugDir, ".claude-plugin", "plugin.json"), []byte(`{
		"name": "mega-kit",
		"version": "1.2.3",
		"description": "Cross-agent plugin bundle"
	}`), 0o644)
	_ = os.WriteFile(filepath.Join(plugDir, "commands", "audit.md"), []byte("# Audit\n"), 0o644)
	writeSkillFixture(t, filepath.Join(plugDir, "skills"), "kit-skill", "Bundled skill")
	_ = os.WriteFile(filepath.Join(plugDir, ".mcp.json"), []byte(`{
		"mcpServers": {
			"kit-mcp": {
				"command": "node",
				"args": ["${CLAUDE_PLUGIN_ROOT}/server.js"]
			}
		}
	}`), 0o644)
	_ = os.WriteFile(filepath.Join(plugDir, "hooks", "hooks.json"), []byte(`{
		"hooks": {
			"PreToolUse": [{
				"matcher": "Bash|run_command",
				"hooks": [{"type": "command", "command": "echo plugin-guard", "timeout": 10}]
			}]
		}
	}`), 0o644)

	up, ok := InspectPluginDir(plugDir, domain.OriginHostClaude)
	if !ok {
		t.Fatal("InspectPluginDir failed")
	}
	if len(up.Skills) != 1 || len(up.MCPs) != 1 || len(up.Hooks) != 1 {
		t.Fatalf("unexpected unpacked counts: skills=%d mcps=%d hooks=%d", len(up.Skills), len(up.MCPs), len(up.Hooks))
	}
	if !strings.Contains(up.MCPs[0].Config.Args[0], plugDir) {
		t.Fatalf("expected ${CLAUDE_PLUGIN_ROOT} expansion, got %v", up.MCPs[0].Config.Args)
	}
	if len(up.Item.ClaudeNativeExtra) != 1 || up.Item.ClaudeNativeExtra[0] != "commands" {
		t.Fatalf("expected Claude native commands extra, got %v", up.Item.ClaudeNativeExtra)
	}

	importedPlug, err := ImportPlugin(dataDir, home, plugDir, domain.OriginHostClaude, false)
	if err != nil {
		t.Fatalf("ImportPlugin: %v", err)
	}

	settings := domain.DefaultExtensionSettings()
	settings.SharedSkillOverrides[SharedSkillKey(domain.OriginSharedAgents, "global-off")] = domain.ExtensionOverride{Disabled: true}
	settings.ManagedPlugins = []domain.ManagedPlugin{importedPlug}
	settings.Hooks = []domain.HookConfig{
		{
			ID:         "stop-notify",
			Name:       "Stop notify",
			Event:      domain.HookStop,
			Command:    "echo done",
			TimeoutSec: 5,
			Mode:       domain.HookModeUnified,
			Enabled:    true,
		},
	}
	// Project override on canonical repo path: flip global-off -> ON, global-on -> OFF!
	settings.ProjectOverrides[ProjectOverrideKey(repo)] = domain.ProjectExtensionOverride{
		Skills: map[string]bool{
			SharedSkillKey(domain.OriginSharedAgents, "global-off"): true,
			SharedSkillKey(domain.OriginSharedAgents, "global-on"):  false,
		},
	}

	for _, rt := range []string{"claude", "codex", "agy"} {
		prof, sum, err := Materialize(MaterializeOptions{
			DataDir:      dataDir,
			HomeDir:      home,
			Worktree:     wt,   // Isolated worktree path
			ProjectPath:  repo, // Canonical project root triggers ProjectOverrides!
			Runtime:      rt,
			Settings:     settings,
			VortexExe:    "/usr/local/bin/vortex",
			SkipTrustRPC: true,
		})
		if err != nil {
			t.Fatalf("Materialize %s: %v", rt, err)
		}
		if sum.EnabledPluginCount != 1 || sum.EnabledMCPCount != 1 || sum.EnabledHookCount != 2 {
			t.Fatalf("%s unexpected counts: %+v", rt, sum)
		}
		// Enabled skills should be: global-off (forced ON by project override!) + kit-skill (unpacked from plugin!), NOT global-on!
		names := map[string]bool{}
		for _, sk := range prof.EnabledSkills {
			names[sk.Name] = true
		}
		if !names["global-off"] || !names["kit-skill"] || names["global-on"] {
			t.Fatalf("%s project override + plugin skill unpacking mismatch: %+v", rt, names)
		}

		switch rt {
		case "claude":
			joined := strings.Join(prof.ExtraArgs, " ")
			if !strings.Contains(joined, importedPlug.Path) {
				t.Fatalf("claude should pass native plugin dir via --plugin-dir: %v", prof.ExtraArgs)
			}
			sb, _ := os.ReadFile(filepath.Join(prof.WorkDir, "settings.json"))
			if !strings.Contains(string(sb), "PreToolUse") || !strings.Contains(string(sb), "hook-shim") {
				t.Fatalf("claude settings.json missing materialized hooks: %s", string(sb))
			}
		case "codex":
			hb, err := os.ReadFile(filepath.Join(prof.WorkDir, "hooks.json"))
			if err != nil || !strings.Contains(string(hb), "PreToolUse") || !strings.Contains(string(hb), "Stop") {
				t.Fatalf("codex hooks.json missing hooks: err=%v body=%s", err, string(hb))
			}
			tb, _ := os.ReadFile(filepath.Join(prof.WorkDir, "config.toml"))
			if !strings.Contains(string(tb), "hooks = true") || !strings.Contains(string(tb), "[mcp_servers.kit-mcp]") {
				t.Fatalf("codex config.toml missing hooks=true or kit-mcp:\n%s", string(tb))
			}
		case "agy":
			hb, err := os.ReadFile(filepath.Join(prof.WorkDir, "config", "hooks.json"))
			if err != nil || !strings.Contains(string(hb), "PreToolUse") || !strings.Contains(string(hb), "Stop") {
				t.Fatalf("agy hooks.json missing named hooks: err=%v body=%s", err, string(hb))
			}
		}
	}
}

func TestHookShimCrossAgentProtocol(t *testing.T) {
	payload := `{"toolCall":{"name":"run_command"},"cwd":"/tmp"}`

	denyCmd := `echo "no rm -rf" >&2; exit 2`
	allowCmd := `test "$VORTEX_RUNTIME" = "agy" && test "$VORTEX_TOOL_NAME" = "run_command"`
	codexBlockCmd := `echo "blocked-$VORTEX_RUNTIME-$VORTEX_HOOK_EVENT" >&2; exit 2`
	dryCmd := "echo ok-$VORTEX_TOOL_NAME"
	if runtime.GOOS == "windows" {
		denyCmd = `echo no rm -rf 1>&2 & exit /b 2`
		allowCmd = `if "%VORTEX_RUNTIME%"=="agy" if "%VORTEX_TOOL_NAME%"=="run_command" exit /b 0`
		codexBlockCmd = `echo blocked-%VORTEX_RUNTIME%-%VORTEX_HOOK_EVENT% 1>&2 & exit /b 2`
		dryCmd = `echo ok-%VORTEX_TOOL_NAME%`
	}

	// 1. AGY block (exit 2 -> exit 0 + JSON {"decision":"deny","reason":"no rm -rf"})
	var out, errBuf bytes.Buffer
	code := RunHookShim(context.Background(), "agy", "PreToolUse", "guard-1", "", 5,
		denyCmd, strings.NewReader(payload), &out, &errBuf)
	if code != 0 {
		t.Fatalf("AGY shim expected exit 0 with JSON deny, got %d", code)
	}
	var agyResp map[string]any
	if err := json.Unmarshal(out.Bytes(), &agyResp); err != nil {
		t.Fatalf("AGY shim invalid JSON %q: %v", out.String(), err)
	}
	if agyResp["decision"] != "deny" || agyResp["reason"] != "no rm -rf" {
		t.Fatalf("unexpected AGY deny payload: %+v", agyResp)
	}

	// 2. AGY allow on PreToolUse -> JSON {"decision":"allow"}
	out.Reset()
	errBuf.Reset()
	code = RunHookShim(context.Background(), "agy", "PreToolUse", "guard-1", "", 5,
		allowCmd, strings.NewReader(payload), &out, &errBuf)
	if code != 0 || !strings.Contains(out.String(), `"allow"`) {
		t.Fatalf("AGY shim allow failed: code=%d out=%q err=%q", code, out.String(), errBuf.String())
	}

	// 3. Claude / Codex block (exit 2 preserved + stderr reason)
	out.Reset()
	errBuf.Reset()
	code = RunHookShim(context.Background(), "codex", "PreToolUse", "guard-1", "", 5,
		codexBlockCmd, strings.NewReader(payload), &out, &errBuf)
	if code != 2 || !strings.Contains(errBuf.String(), "blocked-codex-PreToolUse") {
		t.Fatalf("Codex shim block mismatch: code=%d stderr=%q", code, errBuf.String())
	}

	// 4. TestHook dry-run helper
	res := TestHook(context.Background(), domain.HookConfig{
		ID: "dry", Event: domain.HookPreToolUse, Command: dryCmd,
	}, "")
	if !res.OK || !strings.Contains(res.Stdout, "ok-Bash") {
		t.Fatalf("TestHook dry-run unexpected result: %+v", res)
	}
}

func TestCodexMaterializeSQLiteHomeEdgeCases(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "empty-home")
	work := filepath.Join(tmp, "repo")
	dataDir := filepath.Join(tmp, "data")
	if err := os.MkdirAll(home, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(work, 0o755); err != nil {
		t.Fatal(err)
	}

	// When ~/.codex does not exist, CODEX_SQLITE_HOME must not point to a nonexistent path.
	prof, _, err := Materialize(MaterializeOptions{
		DataDir: dataDir, HomeDir: home, Worktree: work, Runtime: "codex", Settings: domain.DefaultExtensionSettings(),
	})
	if err != nil {
		t.Fatalf("Materialize codex without host ~/.codex: %v", err)
	}
	if len(prof.Env) != 1 || prof.Env[0].Key != "CODEX_HOME" {
		t.Fatalf("expected only CODEX_HOME when ~/.codex is absent, got %+v", prof.Env)
	}

	// Once ~/.codex exists, CODEX_SQLITE_HOME points directly to it (WAL-safe, no sqlite symlink).
	realCodex := filepath.Join(home, ".codex")
	if err := os.MkdirAll(realCodex, 0o755); err != nil {
		t.Fatal(err)
	}
	prof2, _, err := Materialize(MaterializeOptions{
		DataDir: dataDir, HomeDir: home, Worktree: work, Runtime: "codex", Settings: domain.DefaultExtensionSettings(),
	})
	if err != nil {
		t.Fatalf("Materialize codex with host ~/.codex: %v", err)
	}
	if len(prof2.Env) != 2 || prof2.Env[1].Key != "CODEX_SQLITE_HOME" || prof2.Env[1].Value != realCodex {
		t.Fatalf("expected CODEX_SQLITE_HOME=%q, got %+v", realCodex, prof2.Env)
	}

	// Same-dir guard in codexIsolatedEnv prevents redundant CODEX_SQLITE_HOME.
	sameEnv := codexIsolatedEnv(realCodex, realCodex)
	if len(sameEnv) != 1 || sameEnv[0].Key != "CODEX_HOME" {
		t.Fatalf("expected CODEX_SQLITE_HOME omitted when equal to stagedHome, got %+v", sameEnv)
	}
}

func TestComputerUseMaterializationAndGuards(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	work := filepath.Join(tmp, "repo")
	dataDir := filepath.Join(tmp, "data")
	_ = os.MkdirAll(work, 0o755)

	// User has raw cua-driver skill + raw cua-driver MCP + normal docs MCP
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "cua-driver", "Raw CLI cua-driver skill")
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "regular-skill", "Regular skill")

	settings := domain.DefaultExtensionSettings()
	settings.MCPServers = []domain.MCPServerConfig{
		{ID: "cua-driver", Transport: domain.MCPTransportStdio, Command: "cua-driver", Args: []string{"mcp"}, Enabled: true},
		{ID: "docs", Transport: domain.MCPTransportHTTP, URL: "https://docs.example.com/mcp", Enabled: true},
	}

	// Reserved ID vortex_computer must fail validation for user configs
	bad := domain.DefaultExtensionSettings()
	bad.MCPServers = []domain.MCPServerConfig{{ID: "vortex_computer", Transport: domain.MCPTransportStdio, Command: "echo", Enabled: true}}
	if _, err := ValidateSettings(bad); err == nil {
		t.Fatal("expected reserved MCP ID 'vortex_computer' to fail validation")
	}

	for _, rt := range []string{"claude", "codex", "agy"} {
		profOn, sumOn, err := Materialize(MaterializeOptions{
			DataDir:            dataDir,
			HomeDir:            home,
			Worktree:           work,
			Runtime:            rt,
			Settings:           settings,
			ComputerUseEnabled: true,
			EnableDesktopGuard: true,
			VortexExe:          "/usr/local/bin/vortex",
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s Materialize with ComputerUseEnabled: %v", rt, err)
		}
		// Raw cua-driver skill & MCP must be suppressed; vortex_computer & docs must be present.
		for _, sk := range profOn.EnabledSkills {
			if sk.Name == "cua-driver" {
				t.Fatalf("%s failed to suppress raw cua-driver skill", rt)
			}
		}
		hasVortexCUA, hasDocs := false, false
		for _, id := range profOn.EnabledMCPs {
			if id == "cua-driver" {
				t.Fatalf("%s failed to suppress raw cua-driver MCP", rt)
			}
			if id == "vortex_computer" {
				hasVortexCUA = true
			}
			if id == "docs" {
				hasDocs = true
			}
		}
		if !hasVortexCUA || !hasDocs {
			t.Fatalf("%s expected vortex_computer + docs MCPs, got %v", rt, profOn.EnabledMCPs)
		}
		if sumOn.EnabledHookCount < 1 {
			t.Fatalf("%s expected built-in desktop input guard hook, got count=%d", rt, sumOn.EnabledHookCount)
		}

		// ProfileHash must change when ComputerUseEnabled flips off
		profOff, _, err := Materialize(MaterializeOptions{
			DataDir:            dataDir,
			HomeDir:            home,
			Worktree:           work,
			Runtime:            rt,
			Settings:           settings,
			ComputerUseEnabled: false,
			EnableDesktopGuard: true,
			VortexExe:          "/usr/local/bin/vortex",
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s Materialize off: %v", rt, err)
		}
		if profOff.Hash == profOn.Hash {
			t.Fatalf("%s ProfileHash did not change when toggling ComputerUseEnabled", rt)
		}

		if rt == "codex" {
			// Re-materialize ON to verify Codex config.toml env_vars and rules file
			_, _, err := Materialize(MaterializeOptions{
				DataDir:            dataDir,
				HomeDir:            home,
				Worktree:           work,
				Runtime:            "codex",
				Settings:           settings,
				ComputerUseEnabled: true,
				EnableDesktopGuard: true,
				VortexExe:          "/usr/local/bin/vortex",
				SkipTrustRPC:       true,
			})
			if err != nil {
				t.Fatal(err)
			}
			tomlStrBytes, err := os.ReadFile(filepath.Join(profOn.WorkDir, "config.toml"))
			if err != nil {
				t.Fatal(err)
			}
			tomlStr := string(tomlStrBytes)
			for _, want := range []string{"[mcp_servers.vortex_computer]", `env_vars = ["VORTEX_WORKSPACE_TOKEN", "VORTEX_THREAD_ID"]`, "computer-mcp"} {
				if !strings.Contains(tomlStr, want) {
					t.Fatalf("codex config.toml missing %q:\n%s", want, tomlStr)
				}
			}
			rulesBytes, err := os.ReadFile(filepath.Join(profOn.WorkDir, "rules", "vortex-computer-use.rules"))
			if err != nil || !strings.Contains(string(rulesBytes), `decision = "forbidden"`) {
				t.Fatalf("codex rules missing forbidden rule: err=%v body=%s", err, string(rulesBytes))
			}
		}
	}
}

func TestMaterializeInjectsBuiltInVortexWorkspaceMCPAcrossAllRuntimes(t *testing.T) {
	dataDir := t.TempDir()
	home := t.TempDir()
	work := t.TempDir()
	settings := domain.DefaultExtensionSettings()

	for _, rt := range []string{"claude", "codex", "agy"} {
		prof, _, err := Materialize(MaterializeOptions{
			DataDir:            dataDir,
			HomeDir:            home,
			Worktree:           work,
			Runtime:            rt,
			Settings:           settings,
			EnableWorkspaceMCP: true,
			VortexExe:          "/usr/local/bin/vortex",
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s Materialize with EnableWorkspaceMCP: %v", rt, err)
		}
		found := false
		for _, id := range prof.EnabledMCPs {
			if id == "vortex" {
				found = true
			}
		}
		if !found {
			t.Fatalf("%s expected built-in 'vortex' MCP in EnabledMCPs, got %v", rt, prof.EnabledMCPs)
		}
		if rt == "codex" {
			tomlBytes, err := os.ReadFile(filepath.Join(prof.WorkDir, "config.toml"))
			if err != nil {
				t.Fatal(err)
			}
			tomlStr := string(tomlBytes)
			for _, want := range []string{"[mcp_servers.vortex]", `env_vars = ["VORTEX_WORKSPACE_TOKEN", "VORTEX_THREAD_ID"]`, `"mcp"`} {
				if !strings.Contains(tomlStr, want) {
					t.Fatalf("codex config.toml missing %q:\n%s", want, tomlStr)
				}
			}
		}
	}
}

func TestEnsureSymlinkAndSafeRemovalPreservesTargetContents(t *testing.T) {
	tmp := t.TempDir()
	targetDir := filepath.Join(tmp, "real-skill")
	if err := os.MkdirAll(targetDir, 0o755); err != nil {
		t.Fatal(err)
	}
	sentinel := filepath.Join(targetDir, "SKILL.md")
	if err := os.WriteFile(sentinel, []byte("# sentinel"), 0o644); err != nil {
		t.Fatal(err)
	}

	stageDir := filepath.Join(tmp, "staged")
	linkPath := filepath.Join(stageDir, "real-skill")
	if err := ensureSymlink(targetDir, linkPath); err != nil {
		t.Fatalf("ensureSymlink(dir): %v", err)
	}
	// Idempotent second call must succeed without disturbing target
	if err := ensureSymlink(targetDir, linkPath); err != nil {
		t.Fatalf("ensureSymlink(dir) second call: %v", err)
	}
	got, err := os.ReadFile(filepath.Join(linkPath, "SKILL.md"))
	if err != nil || string(got) != "# sentinel" {
		t.Fatalf("read through linked dir failed: err=%v body=%q", err, string(got))
	}

	// Safe removal of parent stage dir must NOT delete files inside targetDir
	if err := removeStagedEntry(stageDir); err != nil {
		t.Fatalf("removeStagedEntry(stageDir): %v", err)
	}
	if _, err := os.Stat(linkPath); !os.IsNotExist(err) {
		t.Fatalf("expected linkPath removed, err=%v", err)
	}
	if data, err := os.ReadFile(sentinel); err != nil || string(data) != "# sentinel" {
		t.Fatalf("target sentinel file must remain intact after removing link, err=%v data=%q", err, string(data))
	}

	// File linking (symlink or NTFS hardlink) + safe removal
	targetFile := filepath.Join(tmp, "auth.json")
	if err := os.WriteFile(targetFile, []byte(`{"ok":true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	fileLink := filepath.Join(tmp, "staged-file", "auth.json")
	if err := ensureSymlink(targetFile, fileLink); err != nil {
		t.Fatalf("ensureSymlink(file): %v", err)
	}
	if err := ensureSymlink(targetFile, fileLink); err != nil {
		t.Fatalf("ensureSymlink(file) second call: %v", err)
	}
	if err := removeStagedEntry(filepath.Dir(fileLink)); err != nil {
		t.Fatalf("removeStagedEntry(staged-file): %v", err)
	}
	if data, err := os.ReadFile(targetFile); err != nil || string(data) != `{"ok":true}` {
		t.Fatalf("targetFile must remain intact, err=%v data=%q", err, string(data))
	}
}

func TestAGYMaterializePreservesConversationsAndWindowsHookQuoting(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	dataDir := filepath.Join(tmp, "data")
	work := filepath.Join(tmp, "work")
	convDir := filepath.Join(home, ".gemini", "antigravity-cli", "conversations")
	if err := os.MkdirAll(convDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(work, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(convDir, "conv-123.db"), []byte("sqlite"), 0o600); err != nil {
		t.Fatal(err)
	}
	writeSkillFixture(t, filepath.Join(home, ".agents", "skills"), "demo-skill", "Demo")

	prof, _, err := Materialize(MaterializeOptions{
		DataDir:            dataDir,
		HomeDir:            home,
		Worktree:           work,
		Runtime:            "agy",
		Settings:           domain.DefaultExtensionSettings(),
		EnableWorkspaceMCP: true,
		ComputerUseEnabled: true,
		EnableDesktopGuard: true,
		VortexExe:          filepath.Join(tmp, "vortex.exe"),
		SkipTrustRPC:       true,
	})
	if err != nil {
		t.Fatalf("AGY Materialize: %v", err)
	}
	if _, err := os.Stat(filepath.Join(prof.WorkDir, "antigravity-cli", "conversations", "conv-123.db")); err != nil {
		t.Fatalf("expected AGY conversations linked for session/resume: %v", err)
	}
	hooksBytes, err := os.ReadFile(filepath.Join(prof.WorkDir, "config", "hooks.json"))
	if err != nil {
		t.Fatalf("read agy hooks.json: %v", err)
	}
	if runtime.GOOS == "windows" && strings.Contains(string(hooksBytes), "'"+filepath.Join(tmp, "vortex.exe")+"'") {
		t.Fatalf("Windows hooks.json must not single-quote executable for cmd /c:\n%s", string(hooksBytes))
	}
	// Verify Unmanaged (CleanStartup=false) still exposes built-in MCP servers for ACP fallback
	offSettings := domain.DefaultExtensionSettings()
	f := false
	offSettings.CleanStartup = &f
	profOff, _, err := Materialize(MaterializeOptions{
		DataDir:            dataDir,
		HomeDir:            home,
		Worktree:           work,
		Runtime:            "agy",
		Settings:           offSettings,
		EnableWorkspaceMCP: true,
		ComputerUseEnabled: true,
		VortexExe:          filepath.Join(tmp, "vortex.exe"),
		SkipTrustRPC:       true,
	})
	if err != nil {
		t.Fatalf("AGY Materialize unmanaged: %v", err)
	}
	if len(profOff.MCPServers) < 2 {
		t.Fatalf("expected built-in vortex & vortex_computer in RuntimeProfile.MCPServers when CleanStartup=false, got %+v", profOff.MCPServers)
	}
}

func TestAGYMaterializeMigratesLegacyStagedConversationsBeforeLinking(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	dataDir := filepath.Join(tmp, "data")
	work := filepath.Join(tmp, "work")
	if err := os.MkdirAll(work, 0o755); err != nil {
		t.Fatal(err)
	}

	realAppData := filepath.Join(home, ".gemini", "antigravity-cli")
	realConvs := filepath.Join(realAppData, "conversations")
	realImplicit := filepath.Join(realAppData, "implicit")
	if err := os.MkdirAll(realConvs, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(realImplicit, 0o755); err != nil {
		t.Fatal(err)
	}

	// Pre-populate host conversations with one older copy (+ stale WAL) and one newer copy.
	olderTime := time.Now().Add(-2 * time.Hour)
	newerTime := time.Now().Add(-10 * time.Minute)
	mustWriteWithTime := func(path, body string, mod time.Time) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, mod, mod); err != nil {
			t.Fatal(err)
		}
	}
	mustWriteWithTime(filepath.Join(realConvs, "newer-staged.db"), "host-old-db", olderTime)
	mustWriteWithTime(filepath.Join(realConvs, "newer-staged.db-wal"), "host-stale-wal", olderTime)
	mustWriteWithTime(filepath.Join(realConvs, "older-staged.db"), "host-newer-db", newerTime)

	// Simulate pre-migration staged real directories under runtime-profiles/agy/wt-<hash>/antigravity-cli/.
	// Materialize once on an empty profile first? No — pre-create the exact scopeKey path directly.
	profProbe, _, err := Materialize(MaterializeOptions{
		DataDir:      t.TempDir(),
		HomeDir:      home,
		Worktree:     work,
		Runtime:      "agy",
		Settings:     domain.DefaultExtensionSettings(),
		SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	scopeKey := filepath.Base(profProbe.WorkDir)
	stagedAppData := filepath.Join(dataDir, "runtime-profiles", "agy", scopeKey, "antigravity-cli")
	stagedConvs := filepath.Join(stagedAppData, "conversations")
	stagedImplicit := filepath.Join(stagedAppData, "implicit")

	mustWriteWithTime(filepath.Join(stagedConvs, "legacy-only.db"), "legacy-db-bytes", newerTime)
	mustWriteWithTime(filepath.Join(stagedConvs, "legacy-only.db-wal"), "legacy-wal-bytes", newerTime)
	mustWriteWithTime(filepath.Join(stagedConvs, "newer-staged.db"), "staged-newer-db", newerTime)
	mustWriteWithTime(filepath.Join(stagedConvs, "older-staged.db"), "staged-older-db", olderTime)
	mustWriteWithTime(filepath.Join(stagedImplicit, "ctx-1.pb"), "implicit-bytes", newerTime)

	prof, _, err := Materialize(MaterializeOptions{
		DataDir:      dataDir,
		HomeDir:      home,
		Worktree:     work,
		Runtime:      "agy",
		Settings:     domain.DefaultExtensionSettings(),
		SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatalf("AGY Materialize with legacy staged dirs: %v", err)
	}

	// Verify conversations and implicit are now linked to realAppData AND every file was preserved.
	if isLink, _, err := isReparseOrSymlink(filepath.Join(prof.WorkDir, "antigravity-cli", "conversations")); err != nil || !isLink {
		t.Fatalf("expected conversations to be linked after migration, isLink=%v err=%v", isLink, err)
	}
	checkBody := func(path, want string) {
		t.Helper()
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("read %s: %v", path, err)
		}
		if string(b) != want {
			t.Fatalf("%s = %q, want %q", path, string(b), want)
		}
	}
	checkBody(filepath.Join(realConvs, "legacy-only.db"), "legacy-db-bytes")
	checkBody(filepath.Join(realConvs, "legacy-only.db-wal"), "legacy-wal-bytes")
	checkBody(filepath.Join(realConvs, "newer-staged.db"), "staged-newer-db")
	if _, err := os.Stat(filepath.Join(realConvs, "newer-staged.db-wal")); !os.IsNotExist(err) {
		t.Fatalf("expected stale host WAL removed when replaced by newer checkpointed DB, err=%v", err)
	}
	checkBody(filepath.Join(realConvs, "older-staged.db"), "host-newer-db")
	checkBody(filepath.Join(realImplicit, "ctx-1.pb"), "implicit-bytes")
}

func TestMaterializeCreatesMissingPersistentDirsAndMigratesCodexSessions(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	dataDir := filepath.Join(tmp, "data")
	work := filepath.Join(tmp, "work")
	if err := os.MkdirAll(work, 0o755); err != nil {
		t.Fatal(err)
	}

	// 1. Fresh AGY install: ~/.gemini/antigravity-cli exists, but conversations/ does NOT yet exist.
	realAGY := filepath.Join(home, ".gemini", "antigravity-cli")
	if err := os.MkdirAll(realAGY, 0o755); err != nil {
		t.Fatal(err)
	}
	agyProf, _, err := Materialize(MaterializeOptions{
		DataDir:      dataDir,
		HomeDir:      home,
		Worktree:     work,
		Runtime:      "agy",
		Settings:     domain.DefaultExtensionSettings(),
		SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatalf("Materialize fresh AGY: %v", err)
	}
	if _, err := os.Stat(filepath.Join(realAGY, "conversations")); err != nil {
		t.Fatalf("expected host AGY conversations dir created on fresh install: %v", err)
	}
	if isLink, _, err := isReparseOrSymlink(filepath.Join(agyProf.WorkDir, "antigravity-cli", "conversations")); err != nil || !isLink {
		t.Fatalf("expected staged AGY conversations linked on first run, isLink=%v err=%v", isLink, err)
	}

	// 2. Codex: staged sessions/ has nested rollout file before host ~/.codex/sessions/ was linked.
	realCodex := filepath.Join(home, ".codex")
	if err := os.MkdirAll(realCodex, 0o755); err != nil {
		t.Fatal(err)
	}
	stagedRollout := filepath.Join(dataDir, "runtime-profiles", "codex", "home", "sessions", "2026", "11", "rollout-1.jsonl")
	if err := os.MkdirAll(filepath.Dir(stagedRollout), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(stagedRollout, []byte(`{"id":"r1"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	cxProf, _, err := Materialize(MaterializeOptions{
		DataDir:      dataDir,
		HomeDir:      home,
		Worktree:     work,
		Runtime:      "codex",
		Settings:     domain.DefaultExtensionSettings(),
		SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatalf("Materialize codex migration: %v", err)
	}
	got, err := os.ReadFile(filepath.Join(realCodex, "sessions", "2026", "11", "rollout-1.jsonl"))
	if err != nil || string(got) != `{"id":"r1"}` {
		t.Fatalf("expected staged Codex rollout migrated to ~/.codex/sessions, err=%v body=%q", err, string(got))
	}
	if isLink, _, err := isReparseOrSymlink(filepath.Join(cxProf.WorkDir, "sessions")); err != nil || !isLink {
		t.Fatalf("expected staged Codex sessions linked after migration, isLink=%v err=%v", isLink, err)
	}
}
