package ui

import (
	"testing"

	"kephal/internal/domain"
	"kephal/internal/extensions"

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
				Origin:      domain.OriginKephal,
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
					Origin:    domain.OriginKephal,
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
			{
				Key:           "managed-plugin:pi-toolkit",
				ID:            "pi-toolkit",
				Name:          "@acme/pi-toolkit",
				Version:       "1.0.0",
				Description:   "Private 0-intrusion Pi extension bundle.",
				Path:          "/tmp/data/extensions/pi-store/npm/node_modules/@acme/pi-toolkit",
				Source:        "npm:@acme/pi-toolkit@1.0.0",
				Format:        domain.PluginFormatPi,
				Origin:        domain.OriginKephal,
				Enabled:       true,
				Runtimes:      []string{"pi"},
				PiNativeExtra: []string{"extensions", "prompts"},
				PiCompat: &domain.PiCompatReport{
					Level:        domain.PiCompatCompatible,
					Inspected:    true,
					Summary:      "Compatible with Kephal isolated Pi RPC runtime",
					SummaryZH:    "兼容 Kephal 0 侵入隔离运行环境",
					Capabilities: []string{"extensions", "tools", "commands"},
				},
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
					Origin:     domain.OriginKephal,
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
					Origin:     domain.OriginKephal,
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
			{
				Key:           "host-pi:guard",
				ID:            "guard",
				Name:          "guard",
				Path:          "/tmp/.pi/agent/extensions/guard.ts",
				Format:        domain.PluginFormatPi,
				Origin:        domain.OriginHostPi,
				PiNativeExtra: []string{"extensions"},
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
		for _, want := range []string{"全部 Agent", "仅 Claude", "2/5 Agent", "生效 Agent", "全部生效", "Pi", "DimAgent"} {
			if !tt.HasText(want) {
				t.Fatalf("expected scope UI text %q, got=%v", want, tt.Texts())
			}
		}
		if !s.hasSettingsChildOverlay() {
			t.Fatalf("expected hasSettingsChildOverlay() == true while agent scope popover is open")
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
	}

	// Verify Pi plugin install drawer (with pre-install compat report) + 0-intrusion Pi plugin card + Host Pi plugin candidate render cleanly
	{
		s := demoDesktop()
		s.prefs.Language = "zh-Hans"
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.openSettings(6, "")
		s.ext = extUIState{
			loaded:                true,
			subTab:                2,
			installPiPluginOpen:   true,
			installPiPluginSource: "npm:pi-mcp-adapter",
			installPiCheckSource:  "npm:pi-mcp-adapter",
			installPiCheckResult: &domain.PiCompatCheckResult{
				Source:  "npm:pi-mcp-adapter",
				Name:    "pi-mcp-adapter",
				Version: "7.0.1",
				License: "MIT",
				Compat: domain.PiCompatReport{
					Level:        domain.PiCompatPartial,
					Inspected:    true,
					Summary:      "Partially compatible — core features work with caveats",
					SummaryZH:    "部分兼容 · 核心能力可用，存在注意事项",
					Capabilities: []string{"extensions"},
					Issues: []domain.PiCompatIssue{{
						Code:     "mcp_overlap",
						Severity: "warning",
						Title:    "Overlaps with Kephal built-in MCP",
						TitleZH:  "与 Kephal 内置 MCP 管理重叠",
						Detail:   "Use Kephal MCP tab instead when possible.",
						DetailZH: "Kephal 已内置隔离 MCP 托管，避免重复注册工具。",
					}},
				},
			},
			state:          seedExtensionsDemoState(true),
			pluginExpanded: map[string]bool{"managed-plugin:pi-toolkit": true},
		}
		tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{
			"Pi 插件市场",
			"安装 Pi 插件",
			"安装 Pi 插件（私有化 0 侵入）",
			"检测兼容性",
			"与 Kephal 内置 MCP 管理重叠",
			"了解风险并安装",
			"@acme/pi-toolkit",
			"Pi 插件 · 0 侵入",
			"兼容",
			"更新",
			"Pi 原生隔离挂载:",
		} {
			if !tt.HasText(want) {
				t.Fatalf("Pi plugins UI missing %q; got=%v", want, tt.Texts())
			}
		}

		// Also verify Host Import -> Plugins surfaces host-pi candidate cleanly.
		viewContext.Post(func() {
			s.ext.subTab = 4
			s.ext.hostTab = 2
			s.bumpExt()
		})
		tt.Frame()
		for _, want := range []string{"guard", "Pi CLI", "Pi: extensions · 0 技能 · 0 MCP · 0 钩子"} {
			if !tt.HasText(want) {
				t.Fatalf("Host Pi plugins UI missing %q; got=%v", want, tt.Texts())
			}
		}
	}

	// Verify Pi Plugin Management (piRuntimeSubTab=1) & Pi Plugin Marketplace (piRuntimeSubTab=2)
	// live directly inside Settings -> Agent Providers -> Pi (settingsTab=1, rt="pi"), light & dark.
	for _, appearance := range []string{"light", "dark"} {
		s := demoDesktop()
		s.prefs.Language = "zh-Hans"
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = appearance
		s.openSettings(1, "pi")
		s.ext = extUIState{
			loaded:                true,
			piRuntimeSubTab:       1,
			installPiPluginOpen:   true,
			installPiPluginSource: "npm:pi-mcp-adapter",
			installPiCheckSource:  "npm:pi-mcp-adapter",
			installPiCheckResult: &domain.PiCompatCheckResult{
				Source:  "npm:pi-mcp-adapter",
				Name:    "pi-mcp-adapter",
				Version: "7.0.1",
				License: "MIT",
				Compat: domain.PiCompatReport{
					Level:        domain.PiCompatPartial,
					Inspected:    true,
					SummaryZH:    "部分兼容 · 核心能力可用，存在注意事项",
					Capabilities: []string{"extensions"},
					Issues: []domain.PiCompatIssue{{
						Code:     "mcp_overlap",
						Severity: "warning",
						TitleZH:  "与 Kephal 内置 MCP 管理重叠",
					}},
				},
			},
			state:          seedExtensionsDemoState(true),
			pluginExpanded: map[string]bool{"managed-plugin:pi-toolkit": true},
		}
		tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		for _, want := range []string{
			"Agent 供应商",
			"概览与配置",
			"插件管理 (1)",
			"插件市场",
			"Pi 插件管理 · 私有化 0 侵入隔离",
			"已安装 Pi 插件 (1)",
			"@acme/pi-toolkit",
			"Pi 插件 · 0 侵入",
			"检测兼容性",
			"与 Kephal 内置 MCP 管理重叠",
			"本机宿主 ~/.pi/agent 发现的插件 (1)",
			"私有化导入",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s Agent Providers -> Pi Plugins UI missing %q; got=%v", appearance, want, tt.Texts())
			}
		}

		// Switch to Pi Plugin Marketplace inside Agent Providers -> Pi
		packages := []domain.PiMarketplacePackage{
			{
				Name:             "pi-web-access",
				Version:          "0.48.0",
				Description:      "Web search, URL fetching, and PDF extraction for Pi.",
				Source:           "npm:pi-web-access",
				Author:           "nicopreme",
				License:          "MIT",
				Category:         "tools",
				MonthlyDownloads: 1194562,
				UpdatedAt:        "2026-11-25T10:00:00Z",
				Keywords:         []string{"web-search", "fetch"},
				NPMURL:           "https://www.npmjs.com/package/pi-web-access",
				RepositoryURL:    "https://github.com/nicobailon/pi-web-access",
				Compat: domain.PiCompatReport{
					Level:        domain.PiCompatCompatible,
					Inspected:    true,
					SummaryZH:    "兼容 Kephal 0 侵入隔离运行环境",
					Capabilities: []string{"extensions", "tools"},
					RequiredNode: ">=20",
				},
			},
			{
				Name:             "pi-claude-bridge",
				Version:          "0.13.1",
				Description:      "Claude Code provider bridge.",
				Source:           "npm:pi-claude-bridge",
				Category:         "tools",
				MonthlyDownloads: 159889,
				Compat: domain.PiCompatReport{
					Level:       domain.PiCompatIncompatible,
					HardBlocked: true,
					Inspected:   true,
					SummaryZH:   "与 Kephal 不兼容（平台或策略限制）",
					Issues: []domain.PiCompatIssue{{
						Code:     "anthropic_disallowed",
						Severity: "error",
						TitleZH:  "不支持 Anthropic / Claude 供应商桥接",
					}},
				},
			},
		}
		compatCache := map[string]domain.PiCompatCheckResult{
			"pi-web-access": {
				Source:        "npm:pi-web-access",
				Name:          "pi-web-access",
				Version:       "0.48.0",
				License:       "MIT",
				UnpackedBytes: 245760,
				Compat: domain.PiCompatReport{
					Level:        domain.PiCompatCompatible,
					Inspected:    true,
					SummaryZH:    "兼容 Kephal 0 侵入隔离运行环境",
					Capabilities: []string{"extensions", "tools"},
					RequiredNode: ">=20",
				},
			},
		}
		viewContext.Post(func() {
			s.ext.piMarketLoaded = true
			s.ext.piMarketCategory = "all"
			s.ext.piMarketSort = "popular"
			s.ext.piMarketTotal = 14474
			s.ext.piMarketHasMore = true
			s.ext.piMarketExpandedPkg = "pi-web-access"
			s.ext.piMarketPackages = packages
			s.ext.piMarketCompatCache = compatCache
			s.setPiPluginsSubTab(2)
		})
		tt.Frame()
		for _, want := range []string{
			"Agent 供应商",
			"插件市场",
			"Pi 插件市场 · 0 侵入私有安装与兼容预检",
			"pi-web-access",
			"1.2M/月",
			"兼容 Kephal 0 侵入隔离运行环境",
			"确认私有化安装（0 侵入）",
			"pi-claude-bridge",
			"不兼容·拦截",
			"仅看兼容",
			"加载更多插件",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s Agent Providers -> Pi Marketplace UI missing %q; got=%v", appearance, want, tt.Texts())
			}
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
	tt.Wheel(ui.Point{X: 800, Y: 500}, 0, 420, false, 0)
	tt.Frame()
	if !tt.HasText("项目扩展覆盖") {
		t.Fatalf("expected '项目扩展覆盖' card inside Projects settings tab, texts=%v", tt.Texts())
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

	// Toggling off one runtime from a PreCompact hook (which supports claude + codex + pi,
	// excluding agy) should leave only the remaining supported runtimes.
	mask := toggleRuntimeInMaskFor(nil, "codex", func(id string) bool {
		return domain.HookEventSupportsRuntime(domain.HookPreCompact, id)
	})
	if len(mask) != 2 || mask[0] != "claude" || mask[1] != "pi" {
		t.Fatalf("PreCompact mask after toggling codex off = %v, want [claude pi]", mask)
	}
	// Toggling codex back on restores canonical nil (all supported agents).
	mask = toggleRuntimeInMaskFor(mask, "codex", func(id string) bool {
		return domain.HookEventSupportsRuntime(domain.HookPreCompact, id)
	})
	if mask != nil {
		t.Fatalf("PreCompact mask after re-enabling codex = %v, want nil (all supported)", mask)
	}
}
