package extensions

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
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
	for _, id := range []string{"kephal", "kephal_computer", "kephal_browser", "kephal"} {
		bad.MCPServers = []domain.MCPServerConfig{{ID: id, Transport: domain.MCPTransportStdio, Command: "echo"}}
		if _, err := ValidateSettings(bad); err == nil {
			t.Fatalf("expected reserved MCP ID %q to fail validation", id)
		}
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
	// This test covers host isolation with user-level import switched off;
	// the default-on import is covered by user_import_test.go.
	userImportOff := false
	settings.UserLevelImport = &userImportOff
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

	// 2. Codex materialization (strict 0-intrusion: ONLY auth.json login reused; ZERO host state/SQLite links)
	cxProf, cxSum, err := Materialize(MaterializeOptions{
		DataDir: dataDir, HomeDir: home, Worktree: work, Runtime: "codex", Settings: settings,
	})
	if err != nil {
		t.Fatalf("Materialize codex: %v", err)
	}
	if cxSum.EnabledSkillCount != 2 || cxSum.DisabledSkillCount != 1 || cxSum.EnabledMCPCount != 1 {
		t.Fatalf("unexpected codex summary: %+v", cxSum)
	}
	if len(cxProf.Env) != 1 || cxProf.Env[0].Key != "CODEX_HOME" || !strings.HasPrefix(cxProf.Env[0].Value, dataDir) {
		t.Fatalf("expected ONLY CODEX_HOME inside dataDir (never CODEX_SQLITE_HOME), got %+v", cxProf.Env)
	}
	// ONLY auth.json symlinked; sessions is a local Kephal dir, SQLite/models_cache NOT linked to host.
	if _, err := os.Lstat(filepath.Join(cxProf.WorkDir, "auth.json")); err != nil {
		t.Fatalf("codex staged home missing auth.json symlink: %v", err)
	}
	if isLink, info, err := isReparseOrSymlink(filepath.Join(cxProf.WorkDir, "sessions")); err != nil || isLink || !info.IsDir() {
		t.Fatalf("codex sessions must be a Kephal-local directory (not a symlink to ~/.codex), isLink=%v err=%v", isLink, err)
	}
	for _, forbidden := range []string{"state_5.sqlite", "models_cache.json", "session_index.jsonl"} {
		if _, err := os.Lstat(filepath.Join(cxProf.WorkDir, forbidden)); err == nil {
			t.Fatalf("codex staged home must NOT symlink host %s", forbidden)
		}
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

	// 3. AGY materialization (strict 0-intrusion: state lives under dataDir/runtime-profiles/agy/state, NEVER ~/.gemini)
	_ = os.WriteFile(filepath.Join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token"), []byte("tok"), 0o600)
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
	if _, err := os.Lstat(filepath.Join(agyProf.WorkDir, "antigravity-cli", "antigravity-oauth-token")); err != nil {
		t.Fatalf("agy staged dir missing login token symlink: %v", err)
	}
	brain := filepath.Join(dataDir, "runtime-profiles", "agy", "state", "brain")
	if err := os.WriteFile(filepath.Join(brain, "sentinel"), []byte("kephal"), 0o600); err != nil {
		t.Fatal(err)
	}
	if raw, err := os.ReadFile(filepath.Join(agyProf.WorkDir, "antigravity-cli", "brain", "sentinel")); err != nil || string(raw) != "kephal" {
		t.Fatalf("staged brain must use Kephal's state directory: body=%q err=%v", raw, err)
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
			KephalExe:    "/usr/local/bin/kephal",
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
	allowCmd := `test "$KEPHAL_RUNTIME" = "agy" && test "$KEPHAL_TOOL_NAME" = "run_command"`
	codexBlockCmd := `echo "blocked-$KEPHAL_RUNTIME-$KEPHAL_HOOK_EVENT" >&2; exit 2`
	dryCmd := "echo ok-$KEPHAL_TOOL_NAME"
	if runtime.GOOS == "windows" {
		denyCmd = `echo no rm -rf 1>&2 & exit /b 2`
		allowCmd = `if "%KEPHAL_RUNTIME%"=="agy" if "%KEPHAL_TOOL_NAME%"=="run_command" exit /b 0`
		codexBlockCmd = `echo blocked-%KEPHAL_RUNTIME%-%KEPHAL_HOOK_EVENT% 1>&2 & exit /b 2`
		dryCmd = `echo ok-%KEPHAL_TOOL_NAME%`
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

func TestCodexMaterializeZeroIntrusionDetachesLegacyLinks(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	work := filepath.Join(tmp, "repo")
	dataDir := filepath.Join(tmp, "data")
	realCodex := filepath.Join(home, ".codex")
	realSessions := filepath.Join(realCodex, "sessions")
	if err := os.MkdirAll(realSessions, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(work, 0o755); err != nil {
		t.Fatal(err)
	}
	sentinel := filepath.Join(realSessions, "standalone-session.jsonl")
	_ = os.WriteFile(sentinel, []byte(`{"standalone":true}`), 0o600)
	_ = os.WriteFile(filepath.Join(realCodex, "auth.json"), []byte(`{"token":"user-login"}`), 0o600)
	_ = os.WriteFile(filepath.Join(realCodex, "models_cache.json"), []byte(`{"host":true}`), 0o600)

	// Simulate an older Kephal install that had outgoing symlinks into ~/.codex.
	stagedHome := filepath.Join(dataDir, "runtime-profiles", "codex", "home")
	_ = os.MkdirAll(stagedHome, 0o700)
	_ = ensureSymlink(realSessions, filepath.Join(stagedHome, "sessions"))
	_ = ensureSymlink(filepath.Join(realCodex, "models_cache.json"), filepath.Join(stagedHome, "models_cache.json"))

	prof, _, err := Materialize(MaterializeOptions{
		DataDir:      dataDir,
		HomeDir:      home,
		Worktree:     work,
		Runtime:      "codex",
		Settings:     domain.DefaultExtensionSettings(),
		SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatalf("Materialize codex: %v", err)
	}
	if len(prof.Env) != 1 || prof.Env[0].Key != "CODEX_HOME" || prof.Env[0].Value != stagedHome {
		t.Fatalf("expected ONLY CODEX_HOME=%q (never CODEX_SQLITE_HOME), got %+v", stagedHome, prof.Env)
	}
	// Legacy outgoing links must be detached and replaced with Kephal-local sessions dir.
	if isLink, info, err := isReparseOrSymlink(filepath.Join(stagedHome, "sessions")); err != nil || isLink || !info.IsDir() {
		t.Fatalf("expected legacy sessions symlink detached and replaced with local dir, isLink=%v err=%v", isLink, err)
	}
	if _, err := os.Lstat(filepath.Join(stagedHome, "models_cache.json")); !os.IsNotExist(err) {
		t.Fatalf("expected legacy models_cache.json symlink detached, err=%v", err)
	}
	// Login auth.json MUST still be reused.
	if raw, err := os.ReadFile(filepath.Join(stagedHome, "auth.json")); err != nil || string(raw) != `{"token":"user-login"}` {
		t.Fatalf("expected staged auth.json for login reuse, body=%q err=%v", raw, err)
	}
	// Host standalone session must remain 100% untouched.
	if raw, err := os.ReadFile(sentinel); err != nil || string(raw) != `{"standalone":true}` {
		t.Fatalf("host ~/.codex/sessions was modified: err=%v body=%q", err, string(raw))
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

	// Reserved ID kephal_computer must fail validation for user configs
	bad := domain.DefaultExtensionSettings()
	bad.MCPServers = []domain.MCPServerConfig{{ID: "kephal_computer", Transport: domain.MCPTransportStdio, Command: "echo", Enabled: true}}
	if _, err := ValidateSettings(bad); err == nil {
		t.Fatal("expected reserved MCP ID 'kephal_computer' to fail validation")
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
			KephalExe:          "/usr/local/bin/kephal",
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s Materialize with ComputerUseEnabled: %v", rt, err)
		}
		// Raw cua-driver skill and MCP are suppressed when the built-in computer MCP is enabled.
		for _, sk := range profOn.EnabledSkills {
			if sk.Name == "cua-driver" {
				t.Fatalf("%s failed to suppress raw cua-driver skill", rt)
			}
		}
		hasKephalCUA, hasDocs := false, false
		for _, id := range profOn.EnabledMCPs {
			if id == "cua-driver" {
				t.Fatalf("%s failed to suppress raw cua-driver MCP", rt)
			}
			if id == "kephal_computer" {
				hasKephalCUA = true
			}
			if id == "docs" {
				hasDocs = true
			}
		}
		if !hasKephalCUA || !hasDocs {
			t.Fatalf("%s expected kephal_computer and docs MCPs, got %v", rt, profOn.EnabledMCPs)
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
			KephalExe:          "/usr/local/bin/kephal",
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s Materialize off: %v", rt, err)
		}
		if profOff.Hash == profOn.Hash {
			t.Fatalf("%s ProfileHash did not change when toggling ComputerUseEnabled", rt)
		}

		if rt == "codex" {
			// Re-materialize ON to verify the Codex hook, MCP config and rules.
			kephalExe := filepath.Join(tmp, "Kephal's Install", "kephal.exe")
			_, _, err := Materialize(MaterializeOptions{
				DataDir:            dataDir,
				HomeDir:            home,
				Worktree:           work,
				Runtime:            "codex",
				Settings:           settings,
				ComputerUseEnabled: true,
				EnableDesktopGuard: true,
				KephalExe:          kephalExe,
				SkipTrustRPC:       true,
			})
			if err != nil {
				t.Fatal(err)
			}
			hooksBytes, err := os.ReadFile(filepath.Join(profOn.WorkDir, "hooks.json"))
			if err != nil {
				t.Fatal(err)
			}
			hooks := ParseHooksJSON(hooksBytes, domain.OriginKephal, "", "")
			if len(hooks) != 1 || hooks[0].Event != domain.HookPreToolUse || hooks[0].Matcher != "Bash" {
				t.Fatalf("expected one Codex pre-tool shell guard, got %+v", hooks)
			}
			if runtime.GOOS == "windows" {
				wantPath := "& '" + filepath.Join(tmp, "Kephal''s Install", "kephal.exe") + "' guard-desktop-input"
				if !strings.Contains(hooks[0].Command, wantPath) || !strings.HasSuffix(hooks[0].Command, "| Write-Output; exit $LASTEXITCODE") {
					t.Fatalf("expected a PowerShell invocation preserving the guard's exit code, got %q", hooks[0].Command)
				}
			}
			tomlStrBytes, err := os.ReadFile(filepath.Join(profOn.WorkDir, "config.toml"))
			if err != nil {
				t.Fatal(err)
			}
			tomlStr := string(tomlStrBytes)
			for _, want := range []string{"[mcp_servers.kephal_computer]", `env_vars = ["KEPHAL_WORKSPACE_TOKEN", "KEPHAL_THREAD_ID"]`, "computer-mcp"} {
				if !strings.Contains(tomlStr, want) {
					t.Fatalf("codex config.toml missing %q:\n%s", want, tomlStr)
				}
			}
			rulesBytes, err := os.ReadFile(filepath.Join(profOn.WorkDir, "rules", "kephal-computer-use.rules"))
			if err != nil || !strings.Contains(string(rulesBytes), `decision = "forbidden"`) {
				t.Fatalf("codex rules missing forbidden rule: err=%v body=%s", err, string(rulesBytes))
			}
		}
	}
}

func TestMaterializeRegistersKephalMCPServers(t *testing.T) {
	dataDir := t.TempDir()
	home := t.TempDir()
	work := t.TempDir()
	settings := domain.DefaultExtensionSettings()

	wantIDs := []string{"kephal", "kephal_computer", "kephal_browser"}
	configPaths := map[string]string{"claude": "mcp.json", "agy": "config/mcp_config.json", "pi": "mcp.json"}
	for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
		prof, _, err := Materialize(MaterializeOptions{
			DataDir:            dataDir,
			HomeDir:            home,
			Worktree:           work,
			Runtime:            rt,
			Settings:           settings,
			EnableWorkspaceMCP: true,
			ComputerUseEnabled: true,
			BrowserMCPEnabled:  true,
			KephalExe:          "/usr/local/bin/kephal",
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s Materialize with EnableWorkspaceMCP: %v", rt, err)
		}
		if len(prof.EnabledMCPs) != len(wantIDs) {
			t.Fatalf("%s expected %v, got %v", rt, wantIDs, prof.EnabledMCPs)
		}
		for _, id := range wantIDs {
			if !slices.Contains(prof.EnabledMCPs, id) {
				t.Fatalf("%s expected built-in MCP %q, got %v", rt, id, prof.EnabledMCPs)
			}
		}
		if rt == "codex" {
			tomlBytes, err := os.ReadFile(filepath.Join(prof.WorkDir, "config.toml"))
			if err != nil {
				t.Fatal(err)
			}
			tomlStr := string(tomlBytes)
			for _, want := range []string{"[mcp_servers.kephal]", "[mcp_servers.kephal_computer]", "[mcp_servers.kephal_browser]", `env_vars = ["KEPHAL_WORKSPACE_TOKEN", "KEPHAL_THREAD_ID"]`, `"mcp"`} {
				if !strings.Contains(tomlStr, want) {
					t.Fatalf("codex config.toml missing %q:\n%s", want, tomlStr)
				}
			}
		}
		if configPath := configPaths[rt]; configPath != "" {
			raw, err := os.ReadFile(filepath.Join(prof.WorkDir, configPath))
			if err != nil {
				t.Fatalf("%s MCP config: %v", rt, err)
			}
			var config struct {
				MCPServers map[string]json.RawMessage `json:"mcpServers"`
			}
			if err := json.Unmarshal(raw, &config); err != nil {
				t.Fatalf("%s MCP config: %v", rt, err)
			}
			if len(config.MCPServers) != len(wantIDs) {
				t.Fatalf("%s expected %d registered MCPs, got %d", rt, len(wantIDs), len(config.MCPServers))
			}
			for _, id := range wantIDs {
				if _, ok := config.MCPServers[id]; !ok {
					t.Fatalf("%s did not register %s", rt, id)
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

func TestAGYMaterializeZeroIntrusionAndWindowsHookQuoting(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	dataDir := filepath.Join(tmp, "data")
	work := filepath.Join(tmp, "work")
	realAGY := filepath.Join(home, ".gemini", "antigravity-cli")
	convDir := filepath.Join(realAGY, "conversations")
	if err := os.MkdirAll(convDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(work, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(convDir, "standalone-conv.db"), []byte("standalone"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realAGY, "antigravity-oauth-token"), []byte("oauth-tok"), 0o600); err != nil {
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
		KephalExe:          filepath.Join(tmp, "kephal.exe"),
		SkipTrustRPC:       true,
	})
	if err != nil {
		t.Fatalf("AGY Materialize: %v", err)
	}
	// Host standalone conversation MUST NOT appear in Kephal's isolated AGY conversations dir.
	if _, err := os.Stat(filepath.Join(prof.WorkDir, "antigravity-cli", "conversations", "standalone-conv.db")); !os.IsNotExist(err) {
		t.Fatalf("expected AGY conversations isolated inside Kephal dataDir (not linked to host ~/.gemini), err=%v", err)
	}
	// Login token MUST be reused.
	if _, err := os.Lstat(filepath.Join(prof.WorkDir, "antigravity-cli", "antigravity-oauth-token")); err != nil {
		t.Fatalf("expected AGY login token linked: %v", err)
	}
	hooksBytes, err := os.ReadFile(filepath.Join(prof.WorkDir, "config", "hooks.json"))
	if err != nil {
		t.Fatalf("read agy hooks.json: %v", err)
	}
	if runtime.GOOS == "windows" && strings.Contains(string(hooksBytes), "'"+filepath.Join(tmp, "kephal.exe")+"'") {
		t.Fatalf("Windows hooks.json must not single-quote executable for cmd /c:\n%s", string(hooksBytes))
	}
	// Verify Unmanaged (CleanStartup=false) STILL stays isolated inside dataDir while exposing built-in MCP servers for ACP fallback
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
		KephalExe:          filepath.Join(tmp, "kephal.exe"),
		SkipTrustRPC:       true,
	})
	if err != nil {
		t.Fatalf("AGY Materialize unmanaged: %v", err)
	}
	if len(profOff.MCPServers) < 2 {
		t.Fatalf("expected workspace and computer MCPs in unmanaged AGY profile, got %+v", profOff.MCPServers)
	}
	if !strings.Contains(strings.Join(profOff.ExtraArgs, " "), "--gemini-dir") || !strings.HasPrefix(profOff.WorkDir, dataDir) {
		t.Fatalf("expected unmanaged AGY to still isolate --gemini-dir inside dataDir, args=%v workdir=%q", profOff.ExtraArgs, profOff.WorkDir)
	}
}

func TestAGYMaterializeMigratesLegacyStagedConversationsIntoKephalStateWithoutTouchingHost(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	dataDir := filepath.Join(tmp, "data")
	work := filepath.Join(tmp, "work")
	if err := os.MkdirAll(work, 0o755); err != nil {
		t.Fatal(err)
	}

	realAppData := filepath.Join(home, ".gemini", "antigravity-cli")
	realConvs := filepath.Join(realAppData, "conversations")
	if err := os.MkdirAll(realConvs, 0o755); err != nil {
		t.Fatal(err)
	}
	hostSentinel := filepath.Join(realConvs, "host-only.db")
	if err := os.WriteFile(hostSentinel, []byte("host-untouched"), 0o600); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(realAppData, "jetski_state.pbtxt"), []byte("host-jetski"), 0o600)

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
	if err := os.MkdirAll(stagedConvs, 0o755); err != nil {
		t.Fatal(err)
	}
	newerTime := time.Now().Add(-10 * time.Minute)
	if err := os.WriteFile(filepath.Join(stagedConvs, "kephal-legacy.db"), []byte("kephal-db-bytes"), 0o600); err != nil {
		t.Fatal(err)
	}
	_ = os.Chtimes(filepath.Join(stagedConvs, "kephal-legacy.db"), newerTime, newerTime)
	// Also plant a legacy outgoing symlink to host brain & jetski_state.pbtxt to verify safe detachment.
	_ = ensureSymlink(filepath.Join(realAppData, "jetski_state.pbtxt"), filepath.Join(stagedAppData, "jetski_state.pbtxt"))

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

	// Verify Kephal-local conversations migrated into dataDir/runtime-profiles/agy/state/conversations.
	stateConvs := filepath.Join(dataDir, "runtime-profiles", "agy", "state", "conversations")
	if raw, err := os.ReadFile(filepath.Join(stateConvs, "kephal-legacy.db")); err != nil || string(raw) != "kephal-db-bytes" {
		t.Fatalf("expected legacy Kephal conversation migrated into Kephal state dir, err=%v body=%q", err, string(raw))
	}
	// Verify legacy jetski_state.pbtxt symlink was detached.
	if _, err := os.Lstat(filepath.Join(prof.WorkDir, "antigravity-cli", "jetski_state.pbtxt")); !os.IsNotExist(err) {
		t.Fatalf("expected legacy host jetski_state.pbtxt symlink detached, err=%v", err)
	}
	// Verify host ~/.gemini/antigravity-cli/conversations was NEVER written to!
	if _, err := os.Stat(filepath.Join(realConvs, "kephal-legacy.db")); !os.IsNotExist(err) {
		t.Fatalf("Kephal must NEVER migrate or write files into host ~/.gemini/antigravity-cli/conversations")
	}
	if raw, err := os.ReadFile(hostSentinel); err != nil || string(raw) != "host-untouched" {
		t.Fatalf("host sentinel modified: err=%v body=%q", err, string(raw))
	}
}

func TestMaterializeZeroIntrusionCreatesNothingInHostAgentDirsAndEphemeral(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	dataDir := filepath.Join(tmp, "data")
	work := filepath.Join(tmp, "work")
	realAGY := filepath.Join(home, ".gemini", "antigravity-cli")
	realCodex := filepath.Join(home, ".codex")
	realClaude := filepath.Join(home, ".claude")
	for _, d := range []string{work, realAGY, realCodex, realClaude} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	_ = os.WriteFile(filepath.Join(realCodex, "auth.json"), []byte(`{"token":"cx"}`), 0o600)
	_ = os.WriteFile(filepath.Join(realAGY, "antigravity-oauth-token"), []byte("agy-tok"), 0o600)
	_ = os.WriteFile(filepath.Join(realClaude, ".credentials.json"), []byte(`{"token":"cc"}`), 0o600)

	snapshotDir := func(dir string) []string {
		entries, _ := os.ReadDir(dir)
		var out []string
		for _, e := range entries {
			out = append(out, e.Name())
		}
		return out
	}
	beforeAGY := snapshotDir(realAGY)
	beforeCodex := snapshotDir(realCodex)
	beforeClaude := snapshotDir(realClaude)

	for _, rt := range []string{"claude", "codex", "agy"} {
		if _, _, err := Materialize(MaterializeOptions{
			DataDir:            dataDir,
			HomeDir:            home,
			Worktree:           work,
			Runtime:            rt,
			Settings:           domain.DefaultExtensionSettings(),
			EnableWorkspaceMCP: true,
			EnableDesktopGuard: true,
			KephalExe:          "/usr/local/bin/kephal",
			SkipTrustRPC:       true,
		}); err != nil {
			t.Fatalf("Materialize %s: %v", rt, err)
		}
		epProf, err := MaterializeEphemeral(dataDir, home, rt, nil, true)
		if err != nil || epProf == nil || !strings.HasPrefix(epProf.WorkDir, dataDir) {
			t.Fatalf("MaterializeEphemeral %s: prof=%+v err=%v", rt, epProf, err)
		}
		if rt == "claude" && !strings.Contains(strings.Join(epProf.ExtraArgs, " "), "--no-session-persistence") {
			t.Fatalf("expected Claude ephemeral profile to include --no-session-persistence: %v", epProf.ExtraArgs)
		}
	}

	if strings.Join(snapshotDir(realAGY), ",") != strings.Join(beforeAGY, ",") {
		t.Fatalf("host ~/.gemini/antigravity-cli was mutated: before=%v after=%v", beforeAGY, snapshotDir(realAGY))
	}
	if strings.Join(snapshotDir(realCodex), ",") != strings.Join(beforeCodex, ",") {
		t.Fatalf("host ~/.codex was mutated: before=%v after=%v", beforeCodex, snapshotDir(realCodex))
	}
	if strings.Join(snapshotDir(realClaude), ",") != strings.Join(beforeClaude, ",") {
		t.Fatalf("host ~/.claude was mutated: before=%v after=%v", beforeClaude, snapshotDir(realClaude))
	}
}

func TestMaterializeInteractiveCLIZeroIntrusionAcrossRuntimes(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	dataDir := filepath.Join(tmp, "data")
	work := filepath.Join(tmp, "work")
	realAGY := filepath.Join(home, ".gemini", "antigravity-cli")
	realCodex := filepath.Join(home, ".codex")
	realClaude := filepath.Join(home, ".claude")
	for _, d := range []string{work, realAGY, realCodex, realClaude} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	_ = os.WriteFile(filepath.Join(realCodex, "auth.json"), []byte(`{"token":"cx"}`), 0o600)
	_ = os.WriteFile(filepath.Join(realAGY, "antigravity-oauth-token"), []byte("agy-tok"), 0o600)
	_ = os.WriteFile(filepath.Join(realClaude, ".credentials.json"), []byte(`{"token":"cc"}`), 0o600)

	snapshotDir := func(dir string) string {
		entries, _ := os.ReadDir(dir)
		names := make([]string, 0, len(entries))
		for _, e := range entries {
			names = append(names, e.Name())
		}
		return strings.Join(names, ",")
	}
	beforeAGY := snapshotDir(realAGY)
	beforeCodex := snapshotDir(realCodex)
	beforeClaude := snapshotDir(realClaude)

	// 1. CleanStartup=true (default)
	cxProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       work,
		ProjectPath:    work,
		Runtime:        "codex",
		Settings:       domain.DefaultExtensionSettings(),
		InteractiveCLI: true,
		SkipTrustRPC:   true,
	})
	if err != nil {
		t.Fatalf("Materialize codex CLI: %v", err)
	}
	wantCodexCLI := filepath.Join(dataDir, "runtime-profiles", "codex", "cli")
	if cxProf.WorkDir != wantCodexCLI || len(cxProf.Env) == 0 || cxProf.Env[0].Key != "CODEX_HOME" || cxProf.Env[0].Value != wantCodexCLI {
		t.Fatalf("expected CODEX_HOME=%q for CLI mode, got prof=%+v", wantCodexCLI, cxProf)
	}
	if _, err := os.Lstat(filepath.Join(wantCodexCLI, "auth.json")); err != nil {
		t.Fatalf("expected Codex CLI profile to link auth.json: %v", err)
	}
	if cfgBytes, err := os.ReadFile(filepath.Join(wantCodexCLI, "config.toml")); err != nil || strings.Contains(string(cfgBytes), "[mcp_servers.kephal]") || strings.Contains(string(cfgBytes), "[mcp_servers.kephal]") {
		t.Fatalf("expected Codex CLI config.toml without the GUI-only workspace MCP, err=%v body=%s", err, string(cfgBytes))
	}

	agyProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       work,
		ProjectPath:    work,
		Runtime:        "agy",
		Settings:       domain.DefaultExtensionSettings(),
		InteractiveCLI: true,
		SkipTrustRPC:   true,
	})
	if err != nil {
		t.Fatalf("Materialize agy CLI: %v", err)
	}
	if len(agyProf.ExtraArgs) != 2 || agyProf.ExtraArgs[0] != "--gemini_dir" || !strings.HasPrefix(agyProf.ExtraArgs[1], filepath.Join(dataDir, "runtime-profiles", "agy", "cli-")) {
		t.Fatalf("expected AGY CLI profile to pass --gemini_dir <dataDir>/runtime-profiles/agy/cli-*, got %v", agyProf.ExtraArgs)
	}
	for _, a := range agyProf.ExtraArgs {
		if a == "--gemini-dir" || strings.HasPrefix(a, "--include-default-customizations") {
			t.Fatalf("AGY interactive CLI must NOT receive ACP-only flag %q: %v", a, agyProf.ExtraArgs)
		}
	}

	ccProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       work,
		ProjectPath:    work,
		Runtime:        "claude",
		Settings:       domain.DefaultExtensionSettings(),
		InteractiveCLI: true,
		SkipTrustRPC:   true,
	})
	if err != nil {
		t.Fatalf("Materialize claude CLI: %v", err)
	}
	wantClaudeCLI := filepath.Join(dataDir, "runtime-profiles", "claude", "cli")
	if len(ccProf.Env) == 0 || ccProf.Env[0].Key != "CLAUDE_CONFIG_DIR" || ccProf.Env[0].Value != wantClaudeCLI {
		t.Fatalf("expected CLAUDE_CONFIG_DIR=%q for CLI mode with .credentials.json, got env=%+v", wantClaudeCLI, ccProf.Env)
	}
	joinedCC := strings.Join(ccProf.ExtraArgs, " ")
	for _, want := range []string{"--setting-sources=", "--strict-mcp-config", "--mcp-config", "--settings"} {
		if !strings.Contains(joinedCC, want) {
			t.Fatalf("expected Claude CLI ExtraArgs to include %q, got %v", want, ccProf.ExtraArgs)
		}
	}

	// 2. CleanStartup=false (unmanaged) still isolates CLI mode strictly inside dataDir
	off := false
	unmanaged := domain.DefaultExtensionSettings()
	unmanaged.CleanStartup = &off
	agyUnm, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       work,
		Runtime:        "agy",
		Settings:       unmanaged,
		InteractiveCLI: true,
		SkipTrustRPC:   true,
	})
	if err != nil {
		t.Fatalf("Materialize agy CLI unmanaged: %v", err)
	}
	if len(agyUnm.ExtraArgs) != 2 || agyUnm.ExtraArgs[0] != "--gemini_dir" || agyUnm.ExtraArgs[1] != filepath.Join(dataDir, "runtime-profiles", "agy", "cli-unmanaged") {
		t.Fatalf("expected unmanaged AGY CLI to pass --gemini_dir cli-unmanaged, got %v", agyUnm.ExtraArgs)
	}
	cxUnm, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       work,
		Runtime:        "codex",
		Settings:       unmanaged,
		InteractiveCLI: true,
		SkipTrustRPC:   true,
	})
	if err != nil || len(cxUnm.Env) == 0 || cxUnm.Env[0].Value != filepath.Join(dataDir, "runtime-profiles", "codex", "cli-unmanaged") {
		t.Fatalf("expected unmanaged Codex CLI to isolate CODEX_HOME under cli-unmanaged, got prof=%+v err=%v", cxUnm, err)
	}

	// Verify host directories remain 100% untouched
	if snapshotDir(realAGY) != beforeAGY {
		t.Fatalf("host ~/.gemini/antigravity-cli was mutated: before=%s after=%s", beforeAGY, snapshotDir(realAGY))
	}
	if snapshotDir(realCodex) != beforeCodex {
		t.Fatalf("host ~/.codex was mutated: before=%s after=%s", beforeCodex, snapshotDir(realCodex))
	}
	if snapshotDir(realClaude) != beforeClaude {
		t.Fatalf("host ~/.claude was mutated: before=%s after=%s", beforeClaude, snapshotDir(realClaude))
	}
}
