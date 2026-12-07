package extensions

import (
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"testing"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

// writeUserHome lays out a $HOME resembling a real workstation: Claude user
// hooks (rtk + a SessionStart script), an enabled Claude plugin, user MCP
// servers for Claude/AGY/Pi/Codex, and an AGY user hook.
func writeUserHome(t *testing.T, home string) string {
	t.Helper()
	pluginDir := filepath.Join(home, ".claude", "plugins", "cache", "mkt", "ctx", "1.0.0")
	writeTestFile(t, filepath.Join(pluginDir, ".claude-plugin", "plugin.json"), `{
  "name": "ctx", "version": "1.0.0",
  "mcpServers": {"ctx-plugin-mcp": {"command": "node", "args": ["${CLAUDE_PLUGIN_ROOT}/start.mjs"]}}
}`)
	writeTestFile(t, filepath.Join(home, ".claude", "plugins", "installed_plugins.json"), `{
  "version": 2,
  "plugins": {"ctx@mkt": [{"installPath": "`+filepath.ToSlash(pluginDir)+`"}]}
}`)
	writeTestFile(t, filepath.Join(home, ".claude", "settings.json"), `{
  "hooks": {
    "SessionStart": [{"hooks": [{"type": "command", "command": "/home/u/.claude/hooks/cache-heal.mjs"}]}],
    "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook claude"}]}]
  },
  "enabledPlugins": {"ctx@mkt": true, "off@mkt": false, "missing@mkt": true}
}`)
	writeTestFile(t, filepath.Join(home, ".claude.json"), `{
  "numStartups": 3,
  "projects": {"/x": {"mcpServers": {"project-scoped": {"command": "nope"}}}},
  "mcpServers": {
    "context-mode": {"type": "stdio", "command": "bun", "args": ["server.bundle.mjs"], "env": {"CTX_TOKEN": "s3cret-value"}},
    "jcodemunch": {"command": "/home/u/.local/bin/jcodemunch-mcp"},
    "trilium": {"command": "trilium-mcp"}
  }
}`)
	writeTestFile(t, filepath.Join(home, ".gemini", "config", "mcp_config.json"), `{"mcpServers": {"context-mode": {"command": "bun", "args": ["agy-server.mjs"]}}}`)
	writeTestFile(t, filepath.Join(home, ".gemini", "config", "hooks.json"), `{"bash-guard": {"enabled": true, "PreToolUse": [{"matcher": "run_command", "hooks": [{"type": "command", "command": "agy-user-guard"}]}]}}`)
	writeTestFile(t, filepath.Join(home, ".pi", "agent", "mcp.json"), `{"mcpServers": {"context-mode": {"command": "bun", "args": ["pi-server.mjs"]}, "jcodemunch": {"command": "jcodemunch-mcp"}}}`)
	writeTestFile(t, filepath.Join(home, ".codex", "config.toml"), "[mcp_servers.codex-user]\ncommand = \"codex-user-mcp\"\n")
	return pluginDir
}

// userSelection switches off the MCP servers the user does not want under
// Kephal, using the Host Import candidate keys.
func userSelection() domain.ExtensionSettings {
	s := domain.DefaultExtensionSettings()
	for _, key := range []string{"host-claude:jcodemunch", "host-claude:trilium", "host-pi:jcodemunch"} {
		s.SharedMCPOverrides[key] = domain.ExtensionOverride{Disabled: true}
	}
	return s
}

func readProfileFile(t *testing.T, rt string, prof *agent.RuntimeProfile, name string) string {
	t.Helper()
	var path string
	switch rt {
	case "claude", "codex":
		path = filepath.Join(prof.WorkDir, name)
	case "agy":
		path = filepath.Join(prof.WorkDir, "config", name)
	case "pi":
		for _, kv := range prof.Env {
			if kv.Key == "PI_CODING_AGENT_DIR" {
				path = filepath.Join(kv.Value, name)
			}
		}
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("%s: read %s: %v", rt, path, err)
	}
	if goruntime.GOOS != "windows" && strings.Contains(string(raw), "s3cret-value") {
		if st, err := os.Stat(path); err == nil && st.Mode().Perm() != 0o600 {
			t.Fatalf("%s: %s carries MCP env secrets but has mode %v", rt, path, st.Mode().Perm())
		}
	}
	return string(raw)
}

func (f hookFixture) materializeRole(t *testing.T, rt, role string, settings domain.ExtensionSettings) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary) {
	t.Helper()
	prof, sum, err := Materialize(MaterializeOptions{
		DataDir: f.dataDir, HomeDir: f.home, Worktree: f.work, ProjectPath: f.work,
		Runtime: rt, Settings: settings, SubagentRole: role,
		KephalExe: filepath.Join(f.tmp, "kephal"), SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatalf("Materialize(%s, role=%q): %v", rt, role, err)
	}
	return prof, sum
}

func TestHostLiveFollowPerRuntime(t *testing.T) {
	f := newHookFixture(t)
	writeUserHome(t, f.home)
	settings := userSelection()

	// Chat sessions ("") and DAG nodes get the same user-level items.
	for _, role := range []string{"", domain.RoleDAGNode} {
		// Claude: user hooks via the shim, user MCPs merged into the strict
		// mcp.json (env carried as-is), the enabled plugin unpacked.
		prof, sum := f.materializeRole(t, "claude", role, settings)
		settingsBody := readProfileFile(t, "claude", prof, "settings.json")
		for _, want := range []string{"rtk hook claude", "/home/u/.claude/hooks/cache-heal.mjs"} {
			if !strings.Contains(settingsBody, want) {
				t.Fatalf("claude role=%q: missing user hook %q:\n%s", role, want, settingsBody)
			}
		}
		if strings.Count(settingsBody, "hook-shim") < 2 || !strings.Contains(settingsBody, "--runtime claude") {
			t.Fatalf("claude role=%q: user hooks must run through the shim:\n%s", role, settingsBody)
		}
		mcp := readProfileFile(t, "claude", prof, "mcp.json")
		for _, want := range []string{`"context-mode"`, "s3cret-value", `"ctx-plugin-mcp"`} {
			if !strings.Contains(mcp, want) {
				t.Fatalf("claude role=%q: mcp.json missing %s:\n%s", role, want, mcp)
			}
		}
		for _, unwanted := range []string{"jcodemunch", "trilium", "project-scoped", "agy-server", "pi-server"} {
			if strings.Contains(mcp, unwanted) {
				t.Fatalf("claude role=%q: mcp.json must not contain %s:\n%s", role, unwanted, mcp)
			}
		}
		var userHooks, userMCPs int
		for _, ah := range sum.ActiveHooks {
			if ah.Source == domain.HookSourceHost {
				userHooks++
			}
		}
		for _, am := range sum.ActiveMCPs {
			if am.Source == domain.HookSourceHost && am.ID == "context-mode" {
				userMCPs++
			}
		}
		if userHooks != 2 || userMCPs != 1 {
			t.Fatalf("claude role=%q: summary user hooks=%d user mcps=%d (%+v / %+v)", role, userHooks, userMCPs, sum.ActiveHooks, sum.ActiveMCPs)
		}

		// AGY: its own user MCP + hook; never Claude's hooks or Claude's MCP copy.
		prof, _ = f.materializeRole(t, "agy", role, settings)
		agyMCP := readProfileFile(t, "agy", prof, "mcp_config.json")
		if !strings.Contains(agyMCP, "agy-server.mjs") || strings.Contains(agyMCP, "s3cret-value") {
			t.Fatalf("agy role=%q: mcp_config.json:\n%s", role, agyMCP)
		}
		agyHooks := readProfileFile(t, "agy", prof, "hooks.json")
		if !strings.Contains(agyHooks, "agy-user-guard") || !strings.Contains(agyHooks, "--runtime agy") || strings.Contains(agyHooks, "rtk hook claude") {
			t.Fatalf("agy role=%q: hooks.json:\n%s", role, agyHooks)
		}

		// Pi: its own user MCPs, honoring the per-item switch.
		prof, _ = f.materializeRole(t, "pi", role, settings)
		piMCP := readProfileFile(t, "pi", prof, "mcp.json")
		if !strings.Contains(piMCP, "pi-server.mjs") || strings.Contains(piMCP, "jcodemunch") {
			t.Fatalf("pi role=%q: mcp.json:\n%s", role, piMCP)
		}

		// Codex: ~/.codex/config.toml mcp_servers.
		prof, _ = f.materializeRole(t, "codex", role, settings)
		if toml := readProfileFile(t, "codex", prof, "config.toml"); !strings.Contains(toml, "codex-user-mcp") {
			t.Fatalf("codex role=%q: config.toml missing user MCP:\n%s", role, toml)
		}
	}

	// Enabled plugins that cannot be carried are reported, disabled ones ignored.
	live := resolveHostLive(settings, f.home, nil, nil, nil)
	if len(live.MissingPlugins) != 1 || live.MissingPlugins[0].Name != "missing@mkt" {
		t.Fatalf("missing plugins = %+v", live.MissingPlugins)
	}

	// The global switch removes every user-level item.
	off := settings.Clone()
	no := false
	off.HostLive = &no
	prof, sum := f.materializeRole(t, "claude", "", off)
	body := readProfileFile(t, "claude", prof, "settings.json") + readProfileFile(t, "claude", prof, "mcp.json")
	for _, unwanted := range []string{"rtk hook claude", "cache-heal", "context-mode", "ctx-plugin-mcp"} {
		if strings.Contains(body, unwanted) {
			t.Fatalf("user import off: %q still present:\n%s", unwanted, body)
		}
	}
	if strings.Contains(body, "disableAllHooks") || len(sum.ActiveHooks) != 0 {
		t.Fatalf("user import off: unexpected hooks state %+v", sum.ActiveHooks)
	}

	// Per-item switches for hooks and plugins work the same way.
	perItem := settings.Clone()
	for _, cand := range ScanHostHooks(f.home, nil) {
		if strings.Contains(cand.Config.Command, "cache-heal") {
			perItem.SharedHookOverrides[cand.Key] = domain.ExtensionOverride{Disabled: true}
		}
	}
	perItem.SharedPluginOverrides["host-claude:ctx"] = domain.ExtensionOverride{Disabled: true}
	prof, _ = f.materializeRole(t, "claude", "", perItem)
	if s := readProfileFile(t, "claude", prof, "settings.json"); strings.Contains(s, "cache-heal") || !strings.Contains(s, "rtk hook claude") {
		t.Fatalf("per-item hook switch not honored:\n%s", s)
	}
	if m := readProfileFile(t, "claude", prof, "mcp.json"); strings.Contains(m, "ctx-plugin-mcp") || !strings.Contains(m, "context-mode") {
		t.Fatalf("per-item plugin switch not honored:\n%s", m)
	}
}

// Kephal-managed MCP servers win over a user-level server with the same name.
func TestManagedMCPWinsOverHostMCP(t *testing.T) {
	f := newHookFixture(t)
	writeUserHome(t, f.home)
	settings := userSelection()
	settings.MCPServers = []domain.MCPServerConfig{{ID: "context-mode", Transport: domain.MCPTransportStdio, Command: "kephal-managed-ctx", Enabled: true}}
	prof, sum := f.materializeRole(t, "claude", "", settings)
	mcp := readProfileFile(t, "claude", prof, "mcp.json")
	if !strings.Contains(mcp, "kephal-managed-ctx") || strings.Contains(mcp, "s3cret-value") {
		t.Fatalf("managed entry must win:\n%s", mcp)
	}
	for _, am := range sum.ActiveMCPs {
		if am.ID == "context-mode" && am.Source != domain.HookSourceKephal {
			t.Fatalf("context-mode source = %s", am.Source)
		}
	}
}

// Per-item choices and the global switch persist across a save/load (restart).
func TestHostLiveSelectionPersists(t *testing.T) {
	dataDir := t.TempDir()
	settings := userSelection()
	no := false
	settings.HostLive = &no
	clean, err := ValidateSettings(settings)
	if err != nil {
		t.Fatal(err)
	}
	if err := SaveSettings(dataDir, clean); err != nil {
		t.Fatal(err)
	}
	loaded, err := LoadSettings(dataDir)
	if err != nil {
		t.Fatal(err)
	}
	if loaded.IsHostLiveEnabled() {
		t.Fatal("host_live=false lost across save/load")
	}
	if !loaded.SharedMCPOverrides["host-claude:jcodemunch"].Disabled {
		t.Fatalf("per-item MCP override lost: %+v", loaded.SharedMCPOverrides)
	}
}

// Importing a host item as a Kephal copy (Host Import button) makes the copy
// win: the live item is not loaded in addition, and the list says so.
func TestHostLiveCopyWinsAndNoDuplicates(t *testing.T) {
	f := newHookFixture(t)
	writeUserHome(t, f.home)
	settings := userSelection()

	var rtk domain.HostHookCandidate
	for _, cand := range ScanHostHooks(f.home, nil) {
		if cand.Config.Command == "rtk hook claude" {
			rtk = cand
		}
	}
	if rtk.Key == "" {
		t.Fatal("rtk host hook not scanned")
	}
	copyHook := rtk.Config.Clone() // what importHostHookCandidate stores
	copyHook.Enabled = true
	settings.Hooks = append(settings.Hooks, copyHook)
	var ctx domain.HostMCPCandidate
	_, mcps := ScanHostCandidates(f.home, nil, nil)
	for _, c := range mcps {
		if c.Key == "host-claude:context-mode" {
			ctx = c
		}
	}
	settings.MCPServers = append(settings.MCPServers, ctx.Config.Clone())
	clean, err := ValidateSettings(settings)
	if err != nil {
		t.Fatal(err)
	}

	prof, _ := f.materializeRole(t, "claude", "", clean)
	body := readProfileFile(t, "claude", prof, "settings.json")
	if n := strings.Count(body, "rtk hook claude"); n != 1 {
		t.Fatalf("rtk hook must load once, got %d:\n%s", n, body)
	}
	mcp := readProfileFile(t, "claude", prof, "mcp.json")
	if n := strings.Count(mcp, `"context-mode"`); n != 1 {
		t.Fatalf("context-mode must load once, got %d:\n%s", n, mcp)
	}

	state := domain.ExtensionsState{
		Hooks: DiscoverVisibleHooks(clean, f.home, f.work),
		MCPs:  DiscoverVisibleMCPs(clean, f.home, f.work),
	}
	state.HostHooks = ScanHostHooks(f.home, state.Hooks)
	_, state.HostMCPs = ScanHostCandidates(f.home, nil, state.MCPs)
	state.HostPlugins = ScanHostPlugins(f.home, nil)
	AnnotateHostCandidates(clean, f.home, f.work, &state)
	want := map[string]domain.HostItemState{
		rtk.Key:                            domain.HostStateImported,
		"host-claude:context-mode":         domain.HostStateImported,
		"host-agy:bash-guard-pretooluse-1": domain.HostStateLive,
		"host-claude:jcodemunch":           domain.HostStateNotLoaded,
		"host-agy:context-mode":            domain.HostStateImported, // the copy applies to every runtime
		"host-claude:ctx":                  domain.HostStateLive,
		"host-claude:missing@mkt":          domain.HostStateNotLoaded,
	}
	got := map[string]domain.HostItemState{}
	for _, c := range state.HostHooks {
		got[c.Key] = c.State
	}
	for _, c := range state.HostMCPs {
		got[c.Key] = c.State
	}
	for _, c := range state.HostPlugins {
		got[c.Key] = c.State
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s: state %q, want %q (all=%v)", k, got[k], v, got)
		}
	}
}

// A hook declared both in the project's .claude settings and in the host
// ~/.claude/settings.json runs once.
func TestHostAndProjectHookLoadOnce(t *testing.T) {
	f := newHookFixture(t)
	writeUserHome(t, f.home)
	writeTestFile(t, filepath.Join(f.work, ".claude", "settings.local.json"), `{
  "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook claude"}]}]}
}`)
	prof, sum := f.materializeRole(t, "claude", "", userSelection())
	body := readProfileFile(t, "claude", prof, "settings.json")
	if n := strings.Count(body, "rtk hook claude"); n != 1 {
		t.Fatalf("rtk hook must load once, got %d:\n%s", n, body)
	}
	for _, ah := range sum.ActiveHooks {
		if ah.Event == domain.HookPreToolUse && ah.Matcher == "Bash" && ah.Source != domain.HookSourceProject {
			t.Fatalf("project copy should win over host: %+v", ah)
		}
	}
}
