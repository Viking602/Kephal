package ui

import (
	"os"
	"testing"

	"vortex/internal/domain"
	"vortex/internal/extensions"
	"github.com/egoist/mygo/ui"
)

func seedExtensionsDemoState(cleanOn bool) domain.ExtensionsState {
	return domain.ExtensionsState{
		Settings: domain.ExtensionSettings{
			Version:      2,
			CleanStartup: &cleanOn,
			ProjectOverrides: map[string]domain.ProjectExtensionOverride{
				extensions.ProjectOverrideKey("/workspace/akivli"): {
					Skills: map[string]bool{"shared:frontend-design": true},
				},
			},
		},
		Skills: []domain.SkillItem{
			{
				Key:         "shared:frontend-design",
				Name:        "frontend-design",
				Description: "Build refined frosted-glass UI layouts.",
				Path:        "/tmp/.agents/skills/frontend-design",
				Origin:      domain.OriginSharedAgents,
				Enabled:     true,
			},
			{
				Key:         "shared:claude-only-review",
				Name:        "claude-only-review",
				Description: "Targeted review workflow enabled only for Claude Code.",
				Path:        "/tmp/.agents/skills/claude-only-review",
				Origin:      domain.OriginSharedAgents,
				Enabled:     true,
				Runtimes:    []string{"claude"},
			},
			{
				Key:         "shared:dual-agent-lint",
				Name:        "dual-agent-lint",
				Description: "Lint helper enabled for Codex and AGY.",
				Path:        "/tmp/.agents/skills/dual-agent-lint",
				Origin:      domain.OriginSharedAgents,
				Enabled:     true,
				Runtimes:    []string{"codex", "agy"},
			},
			{
				Key:         "managed:release-check",
				Name:        "release-check",
				Description: "Pre-release checklist.",
				Path:        "/tmp/data/extensions/skills/release-check",
				Origin:      domain.OriginVortex,
				Enabled:     false,
			},
		},
		MCPs: []domain.MCPItem{
			{
				Key: "managed-mcp:context7",
				Config: domain.MCPServerConfig{
					ID:        "context7",
					Transport: domain.MCPTransportHTTP,
					URL:       "https://mcp.context7.com/mcp",
					Origin:    domain.OriginVortex,
					Enabled:   true,
				},
			},
		},
		Plugins: []domain.PluginItem{
			{
				Key:               "managed-plugin:design-kit",
				ID:                "design-kit",
				Name:              "design-kit",
				Version:           "1.2.0",
				Description:       "Cross-agent UI design kit with skills, MCP, and hooks.",
				Path:              "/tmp/data/extensions/plugins/design-kit",
				Format:            domain.PluginFormatClaude,
				Origin:            domain.OriginHostClaude,
				Enabled:           true,
				SkillNames:        []string{"color-system", "glass-tokens"},
				MCPIDs:            []string{"figma-bridge"},
				HookEvents:        []domain.HookEvent{domain.HookPreToolUse},
				ClaudeNativeExtra: []string{"commands"},
			},
		},
		Hooks: []domain.HookItem{
			{
				Key: "managed-hook:safety-guard",
				Config: domain.HookConfig{
					ID:         "safety-guard",
					Name:       "Safety guard",
					Event:      domain.HookPreToolUse,
					Matcher:    "Bash|run_command",
					Command:    "./scripts/safety.sh",
					TimeoutSec: 15,
					Mode:       domain.HookModeUnified,
					Origin:     domain.OriginVortex,
					Enabled:    true,
				},
			},
			{
				Key: "managed-hook:compact-audit",
				Config: domain.HookConfig{
					ID:         "compact-audit",
					Name:       "Compact audit",
					Event:      domain.HookPreCompact,
					Command:    "./scripts/compact.sh",
					TimeoutSec: 15,
					Mode:       domain.HookModeUnified,
					Origin:     domain.OriginVortex,
					Enabled:    true,
				},
			},
		},
		SystemSkills: map[string][]domain.AgentCommand{
			"codex":  {{Name: "skill-creator", Kind: domain.CommandKindSkill, Scope: "system"}},
			"claude": {{Name: "compact", Kind: domain.CommandKindSlash, Scope: "builtin"}},
			"agy":    {{Name: "plan", Kind: domain.CommandKindSlash, Scope: "builtin"}},
		},
		HostSkills: []domain.HostSkillCandidate{
			{
				Key:         "host-claude:sample",
				Name:        "sample-host-skill",
				Description: "Host Claude skill blocked by clean startup",
				Path:        "/tmp/.claude/skills/sample",
				Origin:      domain.OriginHostClaude,
			},
		},
		HostMCPs: []domain.HostMCPCandidate{
			{
				Key: "host-codex:exa",
				Config: domain.MCPServerConfig{
					ID:        "exa",
					Transport: domain.MCPTransportHTTP,
					URL:       "https://mcp.exa.ai/mcp",
					Origin:    domain.OriginHostCodex,
					Enabled:   true,
				},
			},
		},
		HostPlugins: []domain.HostPluginCandidate{
			{
				Key:         "host-claude:waza",
				ID:          "waza",
				Name:        "waza",
				Version:     "3.22.0",
				Description: "Claude plugin discoverable for selective import",
				Path:        "/tmp/.claude/plugins/waza",
				Format:      domain.PluginFormatClaude,
				Origin:      domain.OriginHostClaude,
				SkillCount:  4,
				MCPCount:    1,
				HookCount:   1,
			},
		},
		HostHooks: []domain.HostHookCandidate{
			{
				Key: "host-codex:vibe-stop",
				Config: domain.HookConfig{
					ID:      "vibe-stop",
					Name:    "vibe-stop",
					Event:   domain.HookStop,
					Command: "notify-send done",
					Mode:    domain.HookModeNative,
					Origin:  domain.OriginHostCodex,
				},
			},
		},
		Summaries: map[string]domain.RuntimeIsolationSummary{
			"codex":  {Runtime: "codex", CleanStartup: true, EnabledSkillCount: 3, EnabledMCPCount: 2, EnabledPluginCount: 1, EnabledHookCount: 2, SystemItemCount: 6},
			"claude": {Runtime: "claude", CleanStartup: true, EnabledSkillCount: 3, EnabledMCPCount: 2, EnabledPluginCount: 1, EnabledHookCount: 2, SystemItemCount: 10},
			"agy":    {Runtime: "agy", CleanStartup: true, EnabledSkillCount: 3, EnabledMCPCount: 2, EnabledPluginCount: 1, EnabledHookCount: 2, SystemItemCount: 9},
		},
	}
}

func TestSettingsExtensionsPageRendersCleanly(t *testing.T) {
	snapDir := os.Getenv("AKIVLI_EXT_SNAP_DIR")

	for _, theme := range []struct {
		name string
		dark bool
	}{
		{"light", false},
		{"dark", true},
	} {
		for _, sub := range []struct {
			idx      int
			slug     string
			wantText string
		}{
			{0, "skills", "frontend-design"},
			{1, "mcp", "context7"},
			{2, "plugins", "design-kit"},
			{3, "hooks", "Safety guard"},
			{4, "host", "sample-host-skill"},
		} {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = theme.name
			s.openSettings(6, "")
			s.ext = extUIState{
				loaded:         true,
				subTab:         sub.idx,
				state:          seedExtensionsDemoState(true),
				pluginExpanded: map[string]bool{"managed-plugin:design-kit": true},
				mcpProbes: map[string]domain.MCPProbeResult{
					"context7": {OK: true, ToolCount: 2, LatencyMs: 120},
				},
				hookTests: map[string]domain.HookTestResult{
					"safety-guard": {OK: true, ExitCode: 0, Stdout: "passed", LatencyMs: 14},
				},
			}

			tt := ui.NewTester(s.view, 1280, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			if !tt.HasText("扩展能力") || !tt.HasText("纯净启动隔离") {
				t.Fatalf("theme=%s tab=%d missing header texts, got=%v", theme.name, sub.idx, tt.Texts())
			}
			if !tt.HasText(sub.wantText) {
				t.Fatalf("theme=%s tab=%d missing expected text %q, got=%v", theme.name, sub.idx, sub.wantText, tt.Texts())
			}
			if tt.HasText("各 Agent 内置系统能力（始终保留）") {
				t.Fatalf("theme=%s tab=%d should not render built-in system capabilities card", theme.name, sub.idx)
			}
			if sub.idx == 0 {
				if !tt.HasText("共享目录") || !tt.HasText("独立托管") {
					t.Fatalf("theme=%s skills filter should use 共享目录/独立托管, texts=%v", theme.name, tt.Texts())
				}
				if tt.HasText("通用 .agents") {
					t.Fatalf("theme=%s skills filter should not contain '通用 .agents'", theme.name)
				}
			}

			if snapDir != "" {
				saveSnapshot(t, snapDir, "ext3-"+theme.name+"-"+sub.slug, tt)
			}
		}
	}

	// Verify compact Agent Scope trigger labels (All agents / Only Claude / 2/3 agents) and open Popover
	{
		s := demoDesktop()
		s.prefs.Language = "zh-Hans"
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.openSettings(6, "")
		s.ext = extUIState{
			loaded:            true,
			subTab:            0,
			state:             seedExtensionsDemoState(true),
			agentScopePopKey:  "sk-shared:frontend-design",
			agentScopePopOpen: true,
		}
		tt := ui.NewTester(s.view, 1280, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{"全部 Agent", "仅 Claude", "2/3 Agent", "生效 Agent", "全部生效"} {
			if !tt.HasText(want) {
				t.Fatalf("expected scope UI text %q, got=%v", want, tt.Texts())
			}
		}
		if !s.hasSettingsChildOverlay() {
			t.Fatalf("expected hasSettingsChildOverlay() == true while agent scope popover is open")
		}
		if snapDir != "" {
			saveSnapshot(t, snapDir, "ext3-light-popover", tt)
		}
	}

	// Verify scalable Agent Lens filter (filtering down to Codex shows breakdown & hides Claude-only skill)
	{
		s := demoDesktop()
		s.prefs.Language = "zh-Hans"
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.openSettings(6, "")
		s.ext = extUIState{
			loaded:        true,
			subTab:        0,
			agentFilterRT: "codex",
			state:         seedExtensionsDemoState(true),
		}
		tt := ui.NewTester(s.view, 1280, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("Codex 实际生效") || !tt.HasText("frontend-design") || !tt.HasText("dual-agent-lint") {
			t.Fatalf("expected Codex lens breakdown and matching skills, got=%v", tt.Texts())
		}
		if tt.HasText("claude-only-review") {
			t.Fatalf("expected Claude-only skill to be filtered out when Codex lens is active")
		}
		if snapDir != "" {
			saveSnapshot(t, snapDir, "ext3-light-lens", tt)
		}
	}

	// Verify Project Extension Overrides inside Settings Tab 5 (Projects)
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.openSettings(5, "")
	s.ext = extUIState{
		loaded:          true,
		projExtExpanded: true,
		state:           seedExtensionsDemoState(true),
	}
	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Wheel(800, 500, 0, 420)
	tt.Frame()
	if !tt.HasText("项目扩展覆盖") {
		t.Fatalf("expected '项目扩展覆盖' card inside Projects settings tab, texts=%v", tt.Texts())
	}
	if snapDir != "" {
		saveSnapshot(t, snapDir, "ext3-light-project-overrides", tt)
	}
}

func TestAgentScopeHelpersScaleDynamically(t *testing.T) {
	if got := domain.HostOriginForRuntime("cursor"); got != domain.ExtensionOrigin("host-cursor") {
		t.Fatalf("HostOriginForRuntime(cursor) = %q, want host-cursor", got)
	}
	if got := domain.RuntimeIDFromHostOrigin("host-cursor"); got != "cursor" {
		t.Fatalf("RuntimeIDFromHostOrigin(host-cursor) = %q, want cursor", got)
	}
	if got := domain.RuntimeIDFromHostOrigin(domain.OriginSharedAgents); got != "" {
		t.Fatalf("RuntimeIDFromHostOrigin(shared) = %q, want empty", got)
	}

	// Toggling off one runtime from a PreCompact hook (which only supports claude + codex)
	// should leave only the remaining supported runtime (not include unsupported agy).
	mask := toggleRuntimeInMaskFor(nil, "codex", func(id string) bool {
		return domain.HookEventSupportsRuntime(domain.HookPreCompact, id)
	})
	if len(mask) != 1 || mask[0] != "claude" {
		t.Fatalf("PreCompact mask after toggling codex off = %v, want [claude]", mask)
	}
	// Toggling codex back on restores canonical nil (all supported agents).
	mask = toggleRuntimeInMaskFor(mask, "codex", func(id string) bool {
		return domain.HookEventSupportsRuntime(domain.HookPreCompact, id)
	})
	if mask != nil {
		t.Fatalf("PreCompact mask after re-enabling codex = %v, want nil (all supported)", mask)
	}
}
