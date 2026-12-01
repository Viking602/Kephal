package extensions

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"kephal/internal/domain"
	"kephal/internal/pluginjs"
)

func TestScriptPluginEndToEndDiscoveryMaterializeAndHookShim(t *testing.T) {
	dataDir := t.TempDir()
	homeDir := t.TempDir()
	worktree := t.TempDir()

	// 1. Scaffold a managed moejs TS plugin strictly inside dataDir.
	pl, err := CreateScriptPlugin(dataDir, "Guard Helper", "End-to-end moejs test plugin")
	if err != nil {
		t.Fatalf("CreateScriptPlugin: %v", err)
	}
	if pl.ID != "guard-helper" || pl.Format != domain.PluginFormatScript {
		t.Fatalf("unexpected ManagedPlugin: %+v", pl)
	}

	settings := domain.DefaultExtensionSettings()
	settings.ManagedPlugins = append(settings.ManagedPlugins, pl)

	// 2. DiscoverVisiblePlugins unpacks script config, commands, tools, hooks, and badge handler.
	visible := DiscoverVisiblePlugins(settings, homeDir, worktree)
	if len(visible) != 1 {
		t.Fatalf("expected 1 visible plugin, got %d", len(visible))
	}
	up := visible[0]
	if up.Item.Script == nil || up.Item.Script.Entry != "index.ts" {
		t.Fatalf("expected unpacked Script entry index.ts, got %+v", up.Item.Script)
	}
	if len(up.Item.ScriptCommands) != 1 || len(up.Item.ScriptTools) != 1 || len(up.Hooks) != 1 {
		t.Fatalf("expected 1 command, 1 tool, 1 unpacked script hook; got cmds=%d tools=%d hooks=%d",
			len(up.Item.ScriptCommands), len(up.Item.ScriptTools), len(up.Hooks))
	}
	if !up.Hooks[0].Config.IsScriptHook() {
		t.Fatalf("expected unpacked hook to be a script hook: %+v", up.Hooks[0].Config)
	}

	// 3. DiscoverManagedCommands surfaces plugin slash command with HostAction "plugin:<id>:<cmd>".
	cmds := DiscoverManagedCommands(settings, "codex", homeDir, worktree, worktree, nil)
	foundSlash := false
	for _, c := range cmds {
		if c.Name == "guard-helper" && c.HostAction == "plugin:guard-helper:guard-helper" && c.Scope == "plugin" {
			foundSlash = true
			break
		}
	}
	if !foundSlash {
		t.Fatalf("expected DiscoverManagedCommands to expose plugin slash command, got %+v", cmds)
	}

	// 4. buildHookCommand emits `vortex hook-shim --plugin-dir ... --handler onPreToolUse`.
	cmdStr := buildHookCommand(up.Hooks[0].Config, "codex", "/usr/local/bin/vortex", dataDir)
	if !strings.Contains(cmdStr, "hook-shim") || !strings.Contains(cmdStr, "--plugin-dir") || !strings.Contains(cmdStr, "onPreToolUse") {
		t.Fatalf("unexpected script hook command line: %s", cmdStr)
	}

	// 5. RunScriptHookShim executes the TypeScript hook in-process for Codex (exit 0/2) and AGY (JSON allow/deny).
	ctx := context.Background()
	var outBuf, errBuf bytes.Buffer
	allowCode := RunScriptHookShim(ctx, dataDir, "codex", "PreToolUse", up.Hooks[0].Config.ID, up.Item.Path, "onPreToolUse", worktree, 5,
		strings.NewReader(`{"tool_name":"Bash","cmd":"ls -la"}`), &outBuf, &errBuf)
	if allowCode != 0 {
		t.Fatalf("expected codex allow exit 0, got %d (stderr=%s)", allowCode, errBuf.String())
	}

	outBuf.Reset()
	errBuf.Reset()
	denyCode := RunScriptHookShim(ctx, dataDir, "codex", "PreToolUse", up.Hooks[0].Config.ID, up.Item.Path, "onPreToolUse", worktree, 5,
		strings.NewReader(`{"tool_name":"Bash","cmd":"rm -rf /"}`), &outBuf, &errBuf)
	if denyCode != 2 || !strings.Contains(errBuf.String(), "Blocked") {
		t.Fatalf("expected codex deny exit 2 with reason, got code=%d stderr=%q", denyCode, errBuf.String())
	}

	outBuf.Reset()
	errBuf.Reset()
	agyCode := RunScriptHookShim(ctx, dataDir, "agy", "PreToolUse", up.Hooks[0].Config.ID, up.Item.Path, "onPreToolUse", worktree, 5,
		strings.NewReader(`{"tool_name":"run_command","cmd":"rm -rf /"}`), &outBuf, &errBuf)
	if agyCode != 0 || !strings.Contains(outBuf.String(), `"decision":"deny"`) {
		t.Fatalf("expected AGY exit 0 with JSON deny decision, got code=%d stdout=%q", agyCode, outBuf.String())
	}

	// 6. TestHookWithManager dry-run passes on the unpacked script hook.
	res := TestHookWithManager(ctx, pluginjs.NewManager(dataDir), up.Hooks[0].Config, worktree)
	if !res.OK || res.ExitCode != 0 {
		t.Fatalf("TestHookWithManager failed: %+v", res)
	}
}
