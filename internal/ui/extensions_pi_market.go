package ui

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/extensions"
	"vortex/internal/ui/kubai"
)

// --- Pi Plugin Marketplace & Compatibility Actions ---

// openPiPluginsPage jumps straight to Settings -> Agent Providers -> Pi and selects
// the requested sub-tab (0=Overview, 1=Plugins management, 2=Plugin marketplace).
func (s *desktop) openPiPluginsPage(subTab int) {
	s.openSettings(1, "pi")
	s.ext.piRuntimeSubTab = subTab
	s.ensureExtensionsInit()
	if subTab == 2 {
		s.ensurePiMarketplaceLoaded()
	}
}

func (s *desktop) ensurePiMarketplaceLoaded() {
	if s.ext.piMarketLoaded || s.ext.piMarketLoading {
		return
	}
	s.loadPiMarketplace(false, false)
}

func (s *desktop) loadPiMarketplace(force, appendMore bool) {
	if s.ctx == nil {
		return
	}
	if appendMore {
		if s.ext.piMarketLoadingMore || s.ext.piMarketLoading || !s.ext.piMarketHasMore {
			return
		}
		s.ext.piMarketLoadingMore = true
	} else {
		if s.ext.piMarketLoading {
			return
		}
		s.ext.piMarketLoading = true
		s.ext.piMarketErr = ""
	}
	offset := 0
	if appendMore {
		offset = len(s.ext.piMarketPackages)
	}
	params := app.PiMarketplaceSearchParams{
		Query:    strings.TrimSpace(s.ext.piMarketQuery),
		Category: s.ext.piMarketCategory,
		Sort:     s.ext.piMarketSort,
		Offset:   offset,
		Limit:    24,
		Force:    force,
	}
	go func() {
		var res domain.PiMarketplaceSearchResult
		err := s.client.Call(s.ctx, "extensions.pi_market.search", "", params, &res)
		s.post(func() {
			if appendMore {
				s.ext.piMarketLoadingMore = false
			} else {
				s.ext.piMarketLoading = false
			}
			if err != nil {
				s.ext.piMarketErr = err.Error()
				return
			}
			s.ext.piMarketErr = ""
			s.ext.piMarketLoaded = true
			s.ext.piMarketTotal = res.Total
			s.ext.piMarketHasMore = res.HasMore
			if appendMore {
				seen := make(map[string]bool, len(s.ext.piMarketPackages))
				for _, p := range s.ext.piMarketPackages {
					seen[strings.ToLower(p.Name)] = true
				}
				for _, p := range res.Packages {
					if !seen[strings.ToLower(p.Name)] {
						s.ext.piMarketPackages = append(s.ext.piMarketPackages, p)
					}
				}
			} else {
				s.ext.piMarketPackages = res.Packages
			}
			s.syncPiMarketplaceInstalledFlags()
		})
	}()
}

func (s *desktop) inspectPiMarketplacePackage(pkg domain.PiMarketplacePackage, force bool) {
	name := strings.TrimSpace(pkg.Name)
	if name == "" {
		return
	}
	s.ext.piMarketExpandedPkg = name
	if s.ext.piMarketChecking == nil {
		s.ext.piMarketChecking = map[string]bool{}
	}
	if s.ext.piMarketCompatCache == nil {
		s.ext.piMarketCompatCache = map[string]domain.PiCompatCheckResult{}
	}
	if s.ext.piMarketCompatErr == nil {
		s.ext.piMarketCompatErr = map[string]string{}
	}
	if !force {
		if _, cached := s.ext.piMarketCompatCache[name]; cached {
			return
		}
	}
	if s.ctx == nil || s.ext.piMarketChecking[name] {
		return
	}
	s.ext.piMarketChecking[name] = true
	delete(s.ext.piMarketCompatErr, name)
	src := pkg.Source
	if src == "" {
		src = "npm:" + name
	}
	go func() {
		var res domain.PiCompatCheckResult
		err := s.client.Call(s.ctx, "extensions.pi_market.check_compat", "", app.PiCompatCheckParams{Source: src}, &res)
		s.post(func() {
			delete(s.ext.piMarketChecking, name)
			if err != nil {
				s.ext.piMarketCompatErr[name] = err.Error()
				return
			}
			s.ext.piMarketCompatCache[name] = res
			for i := range s.ext.piMarketPackages {
				if strings.EqualFold(s.ext.piMarketPackages[i].Name, name) {
					s.ext.piMarketPackages[i].Compat = res.Compat
					if res.AlreadyInstalled {
						s.ext.piMarketPackages[i].Installed = true
						s.ext.piMarketPackages[i].InstalledKey = res.InstalledKey
						s.ext.piMarketPackages[i].InstalledVersion = res.InstalledVersion
					}
					break
				}
			}
		})
	}()
}

func (s *desktop) installPiMarketplacePackage(pkg domain.PiMarketplacePackage) {
	if s.writes == nil {
		return
	}
	name := strings.TrimSpace(pkg.Name)
	if name == "" {
		return
	}
	if s.ext.piMarketInstalling == nil {
		s.ext.piMarketInstalling = map[string]bool{}
	}
	if s.ext.piMarketInstalling[name] {
		return
	}
	s.ext.piMarketInstalling[name] = true
	src := pkg.Source
	if src == "" {
		src = "npm:" + name
	}
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.install_pi", app.InstallPiPluginParams{
		Source:      src,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		delete(s.ext.piMarketInstalling, name)
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.syncPiMarketplaceInstalledFlags()
		if cached, ok := s.ext.piMarketCompatCache[name]; ok {
			cached.AlreadyInstalled = true
			cached.InstalledVersion = pkg.Version
			for _, pl := range st.Plugins {
				if strings.EqualFold(pl.Name, name) || strings.EqualFold(pl.Source, src) {
					cached.InstalledKey = pl.Key
					cached.InstalledVersion = pl.Version
					if pl.PiCompat != nil {
						cached.Compat = *pl.PiCompat
					}
					break
				}
			}
			s.ext.piMarketCompatCache[name] = cached
		}
		s.pushPiInstallSuccessToast(st, name, src)
		s.invalidateComposerCommands()
	})
}

func (s *desktop) updatePiMarketplacePackage(pkg domain.PiMarketplacePackage) {
	if s.writes == nil || pkg.InstalledKey == "" {
		return
	}
	name := strings.TrimSpace(pkg.Name)
	if s.ext.piMarketInstalling == nil {
		s.ext.piMarketInstalling = map[string]bool{}
	}
	if s.ext.piMarketInstalling[name] {
		return
	}
	s.ext.piMarketInstalling[name] = true
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.update_pi", app.UpdatePiPluginParams{
		Key:         pkg.InstalledKey,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		delete(s.ext.piMarketInstalling, name)
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.syncPiMarketplaceInstalledFlags()
		s.pushSaveToast(fmt.Sprintf(s.trPair("Updated Pi plugin %s", "已更新 Pi 插件 %s"), name))
		s.invalidateComposerCommands()
	})
}

func (s *desktop) checkManualPiInstallCompat() {
	src := strings.TrimSpace(s.ext.installPiPluginSource)
	if src == "" {
		s.pushWarningToast(s.trPair("Enter a Pi package source or local path first", "请先输入 Pi 插件源（npm:/git:/URL）或本地路径"))
		return
	}
	if s.ctx == nil || s.ext.installPiCheckLoading {
		return
	}
	s.ext.installPiCheckLoading = true
	s.ext.installPiCheckSource = src
	s.ext.installPiCheckResult = nil
	s.ext.installPiCheckErr = ""
	go func() {
		var res domain.PiCompatCheckResult
		err := s.client.Call(s.ctx, "extensions.pi_market.check_compat", "", app.PiCompatCheckParams{Source: src}, &res)
		s.post(func() {
			s.ext.installPiCheckLoading = false
			if strings.TrimSpace(s.ext.installPiPluginSource) != src {
				return
			}
			if err != nil {
				s.ext.installPiCheckErr = err.Error()
				return
			}
			cp := res
			s.ext.installPiCheckResult = &cp
		})
	}()
}

func (s *desktop) syncPiMarketplaceInstalledFlags() {
	if len(s.ext.piMarketPackages) == 0 {
		return
	}
	bySrc := make(map[string]domain.PluginItem, len(s.ext.state.Plugins))
	byName := make(map[string]domain.PluginItem, len(s.ext.state.Plugins))
	byID := make(map[string]domain.PluginItem, len(s.ext.state.Plugins))
	for _, pl := range s.ext.state.Plugins {
		if pl.Source != "" {
			bySrc[strings.ToLower(strings.TrimSpace(pl.Source))] = pl
		}
		byName[strings.ToLower(strings.TrimSpace(pl.Name))] = pl
		byID[strings.ToLower(strings.TrimSpace(pl.ID))] = pl
	}
	for i := range s.ext.piMarketPackages {
		pkg := &s.ext.piMarketPackages[i]
		pl, ok := bySrc[strings.ToLower(strings.TrimSpace(pkg.Source))]
		if !ok {
			pl, ok = byName[strings.ToLower(strings.TrimSpace(pkg.Name))]
		}
		if !ok {
			pl, ok = byID[strings.ToLower(extensions.Slugify(pkg.Name))]
		}
		if ok {
			pkg.Installed = true
			pkg.InstalledKey = pl.Key
			pkg.InstalledVersion = pl.Version
			if pl.PiCompat != nil {
				pkg.Compat = *pl.PiCompat
			}
		} else {
			pkg.Installed = false
			pkg.InstalledKey = ""
			pkg.InstalledVersion = ""
		}
	}
}

func (s *desktop) pushPiInstallSuccessToast(st domain.ExtensionsState, name, src string) {
	var matched *domain.PluginItem
	for i := range st.Plugins {
		pl := &st.Plugins[i]
		if (src != "" && strings.EqualFold(strings.TrimSpace(pl.Source), strings.TrimSpace(src))) ||
			(name != "" && strings.EqualFold(strings.TrimSpace(pl.Name), strings.TrimSpace(name))) {
			matched = pl
			break
		}
	}
	if matched != nil && matched.PiCompat != nil {
		switch matched.PiCompat.Level {
		case domain.PiCompatPartial:
			s.pushWarningToast(s.trPair(
				fmt.Sprintf("Installed %s (partially compatible — expand plugin to review caveats)", matched.Name),
				fmt.Sprintf("已私有化安装 %s（部分兼容，可在插件详情中查看注意事项）", matched.Name),
			))
			return
		case domain.PiCompatIncompatible:
			s.pushWarningToast(s.trPair(
				fmt.Sprintf("Installed %s (incompatible with desktop RPC mode)", matched.Name),
				fmt.Sprintf("已安装 %s（检测到与桌面端无头 RPC 模式不兼容项）", matched.Name),
			))
			return
		}
	}
	s.pushSaveToast(s.trPair("Pi plugin installed privately (0-intrusion · compatible)", "Pi 插件已私有化安装（0 侵入 · 兼容 Kephal）"))
}

// --- Reusable Compatibility Display Components ---

func (s *desktop) piCompatBadge(c *ui.Context, p palette, rep domain.PiCompatReport) {
	var (
		bg    ui.Color
		fg    ui.Color
		ic    *ui.SVG
		label string
	)
	switch rep.Level {
	case domain.PiCompatCompatible:
		bg, fg, ic = p.SuccessSurface, p.Success, kubai.ShieldCheck()
		if rep.Inspected {
			label = s.trPair("Compatible", "兼容")
		} else {
			label = s.trPair("Likely compatible", "预计兼容")
		}
	case domain.PiCompatPartial:
		bg, fg, ic = p.WarningSurface, p.Warning, kubai.TriangleAlert()
		label = s.trPair("Partial", "部分兼容")
	case domain.PiCompatIncompatible:
		bg, fg, ic = p.DangerSurface, p.Danger, kubai.CircleAlert()
		if rep.HardBlocked {
			label = s.trPair("Blocked", "不兼容·拦截")
		} else {
			label = s.trPair("Incompatible", "不兼容")
		}
	default:
		bg, fg, ic = settingsGlassTint(p, 0.48, 0.36), p.TextMuted, kubai.CircleHelp()
		label = s.trPair("Unchecked", "待检测")
	}
	ui.Row(c).Padding(1.5, 6.5).Gap(4).Radius(999).AlignItems(ui.Center).
		Background(bg).Border(1, fg.Alpha(0.28)).Shrink(0).Children(func() {
		ui.Icon(c, ic).FontSize(10.5).TextColor(fg).Shrink(0)
		ui.Text(c, label).FontSize(10.5).FontWeight(600).TextColor(fg).SingleLine()
	})
}

func (s *desktop) piCompatCapLabel(capID string) string {
	switch capID {
	case "extensions":
		return s.trPair("Pi extension", "Pi 扩展")
	case "tools":
		return s.trPair("Custom tools", "自定义工具")
	case "commands":
		return s.trPair("Slash commands", "斜杠指令")
	case "hooks":
		return s.trPair("Lifecycle hooks", "生命周期钩子")
	case "dialogs":
		return s.trPair("Interactive dialogs", "交互弹窗")
	case "notify":
		return s.trPair("Notifications", "通知反馈")
	case "skills":
		return s.trPair("Cross-agent skills", "跨 Agent Skill")
	case "prompts":
		return s.trPair("Prompt templates", "提示词模板")
	case "themes":
		return s.trPair("TUI themes", "终端主题")
	default:
		return capID
	}
}

func (s *desktop) piCompatReportPanel(c *ui.Context, p palette, key string, rep domain.PiCompatReport, meta *domain.PiCompatCheckResult) {
	var (
		bg     ui.Color
		border ui.Color
		accent ui.Color
		ic     *ui.SVG
	)
	switch rep.Level {
	case domain.PiCompatCompatible:
		bg, border, accent, ic = p.SuccessSurface.Alpha(0.55), p.Success.Alpha(0.30), p.Success, kubai.ShieldCheck()
	case domain.PiCompatPartial:
		bg, border, accent, ic = p.WarningSurface.Alpha(0.60), p.Warning.Alpha(0.32), p.Warning, kubai.TriangleAlert()
	case domain.PiCompatIncompatible:
		bg, border, accent, ic = p.DangerSurface.Alpha(0.60), p.Danger.Alpha(0.34), p.Danger, kubai.CircleAlert()
	default:
		bg, border, accent, ic = settingsGlassTint(p, 0.44, 0.36), p.BorderSubtle, p.TextMuted, kubai.CircleHelp()
	}

	summary := rep.Summary
	if s.isZH() && strings.TrimSpace(rep.SummaryZH) != "" {
		summary = rep.SummaryZH
	}

	ui.Column(c.Key("pi-compat-panel-"+key)).FillWidth().Padding(10, 12).Gap(8).Radius(10).
		Background(bg).Border(1, border).Children(func() {
		// Verdict Header
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Wrap().Children(func() {
			ui.Icon(c, ic).FontSize(14).TextColor(accent).Shrink(0)
			ui.Text(c, summary).FontSize(12).FontWeight(620).TextColor(accent)
			ui.Spacer(c)
			tag := s.trPair("Pre-check", "预检")
			if rep.Inspected {
				tag = s.trPair("Manifest & API checked", "深度兼容已检")
			}
			ui.Row(c).Padding(1.5, 6).Radius(999).Background(settingsGlassTint(p, 0.55, 0.42)).Border(1, p.BorderSubtle).Children(func() {
				ui.Text(c, tag).FontSize(10).FontWeight(560).TextColor(p.TextMuted).SingleLine()
			})
		})

		// Capabilities & Platform Metadata Pills
		var pills []string
		for _, capID := range rep.Capabilities {
			pills = append(pills, s.piCompatCapLabel(capID))
		}
		if rep.RequiredNode != "" {
			pills = append(pills, "Node "+rep.RequiredNode)
		}
		if len(rep.RequiredOS) > 0 {
			pills = append(pills, "OS: "+strings.Join(rep.RequiredOS, ", "))
		}
		if meta != nil && meta.UnpackedBytes > 0 {
			pills = append(pills, formatCompactBytes(meta.UnpackedBytes))
		}
		if meta != nil && meta.License != "" {
			pills = append(pills, meta.License)
		}
		if rep.HasPostinstall {
			pills = append(pills, s.trPair("Has install script", "含安装脚本"))
		}
		if len(pills) > 0 {
			ui.Row(c).FillWidth().Gap(5).Wrap().AlignItems(ui.Center).Children(func() {
				for _, txt := range pills {
					ui.Row(c).Padding(1.5, 7).Radius(6).Background(settingsGlassTint(p, 0.54, 0.42)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, txt).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
					})
				}
			})
		}

		// Detailed Findings
		if len(rep.Issues) == 0 && rep.Level == domain.PiCompatCompatible {
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.CheckCircle2()).FontSize(12.5).TextColor(p.Success).Shrink(0)
				ui.Text(c, s.trPair(
					"No platform restrictions, Anthropic policy conflicts, or TUI blockers detected. Safe to run privately in Kephal.",
					"未检测到系统平台限制、Anthropic 策略冲突或 TUI 阻塞依赖，可在 Kephal 0 侵入隔离环境中正常运行。",
				)).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted).Grow(1).MinWidth(0)
			})
		} else {
			ui.Column(c).FillWidth().Gap(6).Children(func() {
				for _, is := range rep.Issues {
					iCol := p.Accent
					iIcon := kubai.Info()
					switch is.Severity {
					case "error":
						iCol = p.Danger
						iIcon = kubai.CircleAlert()
					case "warning":
						iCol = p.Warning
						iIcon = kubai.TriangleAlert()
					}
					title := is.Title
					detail := is.Detail
					if s.isZH() {
						if is.TitleZH != "" {
							title = is.TitleZH
						}
						if is.DetailZH != "" {
							detail = is.DetailZH
						}
					}
					ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Start).Children(func() {
						ui.Icon(c, iIcon).FontSize(12.5).TextColor(iCol).Margin(2, 0, 0, 0).Shrink(0)
						ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
							ui.Text(c, title).FontSize(11.5).FontWeight(600).TextColor(p.Text)
							if detail != "" {
								ui.Text(c, detail).FontSize(11).LineHeight(1.4).TextColor(p.TextMuted).MaxLines(3)
							}
						})
					})
				}
			})
		}
	})
}

// --- Pi Dedicated Plugin Management Sub-Tab (Agent Providers -> Pi -> Plugins) ---

func (s *desktop) settingsPiPluginsManageSection(c *ui.Context, p palette, host ui.Element, narrow bool) {
	reduceMotion := s.reduceMotion(c)
	s.settingsPiInstallDrawer(c, p, host, reduceMotion)

	// 0-Intrusion isolation summary banner + quick jump to Pi Plugin Marketplace
	ui.Row(c).FillWidth().Padding(11, 14).Gap(10).Radius(11).AlignItems(ui.Center).Wrap().
		Background(settingsGlassTint(p, 0.50, 0.40)).Border(1, settingsGlassCardBorder(p)).Children(func() {
		ui.Icon(c, kubai.ShieldCheck()).FontSize(16).TextColor(p.Accent).Shrink(0)
		ui.Column(c).Grow(1).MinWidth(200).Gap(2).Children(func() {
			ui.Text(c, s.trPair(
				"Pi Plugins · 0-Intrusion Isolated Management",
				"Pi 插件管理 · 私有化 0 侵入隔离",
			)).FontSize(12.5).FontWeight(620).TextColor(p.Text)
			ui.Text(c, s.trPair(
				"Installed Pi packages live strictly inside Kephal's private pi-store and mount cleanly via -e per session without touching host ~/.pi/agent. Skills bundled in Pi packages can also be shared with other agents.",
				"所有 Pi 插件严格安装于 Kephal 私有 pi-store，按会话通过 -e 精准挂载，0 侵入不污染宿主 ~/.pi/agent；插件内附带的 Skill 还可跨 Agent 复用。",
			)).FontSize(11.5).LineHeight(1.42).TextColor(p.TextMuted)
		})
		settingsGlassButton(c, p, "pi-manage-go-market", s.trPair("Browse market", "前往插件市场"), kubai.Sparkles(), true, false, false, func() {
			s.ext.piRuntimeSubTab = 2
			s.ensurePiMarketplaceLoaded()
		})
	})

	var piPlugins []domain.PluginItem
	for _, pl := range s.ext.state.Plugins {
		if pl.Format == domain.PluginFormatPi || len(pl.PiNativeExtra) > 0 {
			piPlugins = append(piPlugins, pl)
		}
	}

	s.settingsFlatGroup(c, p, fmt.Sprintf(s.trPair("Installed Pi plugins (%d)", "已安装 Pi 插件 (%d)"), len(piPlugins)), func() {
		if len(piPlugins) == 0 {
			ui.Column(c).FillWidth().Padding(28, 18).AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Icon(c, kubai.Puzzle()).FontSize(20).TextColor(p.TextSubtle)
				ui.Text(c, s.trPair("No Pi plugins installed yet", "暂未安装任何 Pi 插件")).
					FontSize(13).FontWeight(580).TextColor(p.TextMuted)
				ui.Text(c, s.trPair(
					"Explore the Pi Plugin Marketplace with pre-install compatibility checks, or install directly from npm:/git: or a local .ts/.js file.",
					"可前往 Pi 插件市场按兼容状态一键私有化安装，或手动输入 npm:/git: 地址及本地 .ts/.js 文件安装。",
				)).FontSize(12).TextColor(p.TextSubtle)
				ui.Row(c).Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
					settingsGlassButton(c, p, "pi-empty-open-market", s.trPair("Open Pi Marketplace", "浏览 Pi 插件市场"), kubai.Sparkles(), true, false, false, func() {
						s.ext.piRuntimeSubTab = 2
						s.ensurePiMarketplaceLoaded()
					})
					settingsGlassButton(c, p, "pi-empty-custom-install", s.trPair("Install by source", "手动源安装"), kubai.Plus(), false, false, false, func() {
						s.ext.installPiPluginOpen = true
					})
				})
			})
			return
		}
		for idx, pl := range piPlugins {
			s.settingsPluginRow(c, p, pl, idx < len(piPlugins)-1, narrow)
		}
	})

	// Host ~/.pi/agent read-only discovered candidates so users can 1-click privatize them right here
	var hostPi []domain.HostPluginCandidate
	for _, cand := range s.ext.state.HostPlugins {
		if cand.Origin == domain.OriginHostPi {
			hostPi = append(hostPi, cand)
		}
	}
	if len(hostPi) > 0 {
		s.settingsFlatGroup(c, p, fmt.Sprintf(s.trPair("Detected in host ~/.pi/agent (%d)", "本机宿主 ~/.pi/agent 发现的插件 (%d)"), len(hostPi)), func() {
			for idx, cand := range hostPi {
				item := cand
				ui.Column(c.Key("pi-rt-host-pl-" + item.Key)).FillWidth().Children(func() {
					ui.Row(c).FillWidth().Padding(10, 16).Gap(12).AlignItems(ui.Center).Children(func() {
						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
								ui.Text(c, item.Name).FontSize(13).FontWeight(580).TextColor(p.Text).SingleLine()
								if item.Version != "" {
									ui.Text(c, "v"+strings.TrimPrefix(item.Version, "v")).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
								}
								s.extensionOriginBadge(c, p, item.Origin)
							})
							if item.Description != "" {
								ui.Text(c, item.Description).FontSize(11.5).TextColor(p.TextMuted).MaxLines(2)
							}
							metaLine := fmt.Sprintf(s.tr("%d skills · %d MCP · %d hooks"), item.SkillCount, item.MCPCount, item.HookCount)
							if len(item.PiNativeExtra) > 0 {
								metaLine = "Pi: " + strings.Join(item.PiNativeExtra, ", ") + " · " + metaLine
							}
							if item.Source != "" {
								metaLine += " · " + item.Source
							}
							ui.Text(c, metaLine).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
						})
						if item.Imported {
							ui.Row(c).Padding(4, 10).Gap(4).Radius(999).Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.25)).Children(func() {
								ui.Icon(c, kubai.Check()).FontSize(11).TextColor(p.Success)
								ui.Text(c, s.tr("Imported")).FontSize(11).FontWeight(560).TextColor(p.Success).SingleLine()
							})
						} else {
							settingsGlassButton(c, p, "pi-rt-imp-host-"+item.Key, s.trPair("Privatize & import", "私有化导入"), kubai.Download(), true, s.ext.hostImporting[item.Key], false, func() {
								s.importHostPluginCandidate(item)
							})
						}
					})
					if idx < len(hostPi)-1 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					}
				})
			}
		})
	}
}

// --- Pi Plugin Marketplace Sub-Tab UI (Agent Providers -> Pi -> Plugin Market) ---

func (s *desktop) settingsPiMarketplaceSection(c *ui.Context, p palette, host ui.Element, narrow bool) {
	s.ensurePiMarketplaceLoaded()

	// Top 0-Intrusion + Compatibility Overview Banner
	ui.Row(c).FillWidth().Padding(11, 14).Gap(10).Radius(11).AlignItems(ui.Center).
		Background(settingsGlassTint(p, 0.50, 0.40)).Border(1, settingsGlassCardBorder(p)).Children(func() {
		runtimeLogo(c, "pi", 18)
		ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
			ui.Text(c, s.trPair(
				"Pi Plugin Marketplace · 0-Intrusion Private Store",
				"Pi 插件市场 · 0 侵入私有安装与兼容预检",
			)).FontSize(12.5).FontWeight(620).TextColor(p.Text)
			ui.Text(c, s.trPair(
				"Browse official npm Pi packages (keywords:pi-package). Click any plugin to inspect Kephal compatibility (OS/CPU, headless RPC, MCP overlap, no-Anthropic policy) before installing privately into Kephal's isolated pi-store.",
				"实时检索 npm 官方 Pi 插件生态（keywords:pi-package）。安装前自动检测系统架构、无头 RPC 适配、MCP 重叠与禁用策略，所有插件均隔离安装于 Kephal 私有 pi-store，0 侵入宿主 ~/.pi。",
			)).FontSize(11.5).LineHeight(1.42).TextColor(p.TextMuted)
		})
	})

	// Search Bar + Sort Control
	ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
		ui.Row(c).Grow(1).MinWidth(220).Height(34).Padding(0, 10).Gap(7).Radius(9).AlignItems(ui.Center).
			Background(settingsGlassTint(p, 0.56, 0.44)).Border(1, settingsGlassCardBorder(p)).Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
			ui.TextInputBase(c.Key("ext-pi-market-search"), &s.ext.piMarketQuery).
				Placeholder(s.trPair("Search Pi plugins (e.g. web, subagent, safety, skills)…", "搜索 Pi 插件（如 web、subagent、safety、skills）…")).
				PlaceholderColor(p.TextSubtle).
				Label(s.trPair("Search Pi plugins", "搜索 Pi 插件")).
				Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false).
				OnSubmit(func() {
					s.loadPiMarketplace(false, false)
				})
			if s.ext.piMarketQuery != "" {
				clr := ui.ButtonBase(c.Key("ext-pi-market-search-clr")).Label(s.tr("Clear search")).
					Size(18, 18).Radius(9).Center().Cursor(ui.CursorPointer)
				clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted) }).
					OnClick(func() {
						s.ext.piMarketQuery = ""
						s.loadPiMarketplace(false, false)
					})
			}
		})
		lobeBtn(c, p, "ext-pi-market-search-go", s.trPair("Search", "搜索"), btnOpts{
			Variant: action.Primary,
			Size:    ltheme.Small,
			Icon:    kubai.Search(),
			Loading: s.ext.piMarketLoading,
		}).OnClick(func() {
			s.loadPiMarketplace(false, false)
		})

		sortIdx := 0
		switch s.ext.piMarketSort {
		case "updated":
			sortIdx = 1
		case "relevance":
			sortIdx = 2
		}
		settingsGlassSegmented(c, p, "ext-pi-market-sort", []string{
			s.trPair("Popular", "热门"),
			s.trPair("Updated", "最新"),
			s.trPair("Relevance", "相关"),
		}, sortIdx, func(idx int) {
			switch idx {
			case 1:
				s.ext.piMarketSort = "updated"
			case 2:
				s.ext.piMarketSort = "relevance"
			default:
				s.ext.piMarketSort = "popular"
			}
			s.loadPiMarketplace(false, false)
		})
	})

	// Category Pills + Compatible-Only Filter
	type catOpt struct {
		id    string
		label string
	}
	cats := []catOpt{
		{"all", s.trPair("All", "全部")},
		{"tools", s.trPair("Tools & Search", "工具与检索")},
		{"skills", s.trPair("Skills & Guides", "技能与规范")},
		{"workflow", s.trPair("Workflow & Agents", "工作流与安全")},
		{"ui", s.trPair("UI & Themes", "界面与主题")},
	}
	ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
		for _, cat := range cats {
			cur := cat
			active := s.ext.piMarketCategory == cur.id || (s.ext.piMarketCategory == "" && cur.id == "all")
			btn := ui.ButtonBase(c.Key("ext-pi-cat-"+cur.id)).Label(cur.label).
				Height(26).Padding(0, 10).Radius(8).AlignItems(ui.Center).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if active {
				btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.38))
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
			} else {
				btn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
			}
			fg, wt := p.TextMuted, 520
			if active {
				fg, wt = p.Accent, 600
			}
			btn.Children(func() {
				ui.Text(c, cur.label).FontSize(11.5).FontWeight(wt).TextColor(fg).SingleLine()
			}).OnClick(func() {
				if s.ext.piMarketCategory != cur.id {
					s.ext.piMarketCategory = cur.id
					s.loadPiMarketplace(false, false)
				}
			})
		}

		ui.Spacer(c)

		compatBtn := ui.ButtonBase(c.Key("ext-pi-compat-only")).Label(s.trPair("Compatible only", "仅看兼容")).
			Height(26).Padding(0, 9).Gap(5).Radius(8).AlignItems(ui.Center).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		if s.ext.piMarketCompatOnly {
			compatBtn.Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.36))
		} else if compatBtn.Hovered() {
			compatBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
		} else {
			compatBtn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
		}
		cCol := p.TextMuted
		cWt := 520
		if s.ext.piMarketCompatOnly {
			cCol = p.Success
			cWt = 600
		}
		compatBtn.Children(func() {
			ui.Icon(c, kubai.ShieldCheck()).FontSize(12).TextColor(cCol).Shrink(0)
			ui.Text(c, s.trPair("Compatible only", "仅看兼容")).FontSize(11.5).FontWeight(cWt).TextColor(cCol).SingleLine()
		}).OnClick(func() {
			s.ext.piMarketCompatOnly = !s.ext.piMarketCompatOnly
		})
	})

	// Filter displayed packages when "Compatible only" is active
	visible := make([]domain.PiMarketplacePackage, 0, len(s.ext.piMarketPackages))
	for _, pkg := range s.ext.piMarketPackages {
		effCompat := pkg.Compat
		if cached, ok := s.ext.piMarketCompatCache[pkg.Name]; ok {
			effCompat = cached.Compat
		}
		if s.ext.piMarketCompatOnly && effCompat.Level == domain.PiCompatIncompatible {
			continue
		}
		visible = append(visible, pkg)
	}

	groupTitle := s.trPair("Pi Plugin Marketplace", "Pi 插件市场")
	if s.ext.piMarketTotal > 0 {
		groupTitle = fmt.Sprintf(
			s.trPair("Pi Plugin Marketplace (%d shown · %s total)", "Pi 插件市场（显示 %d · 共 %s 个插件）"),
			len(visible), formatCompactInt(int64(s.ext.piMarketTotal)),
		)
	} else if len(visible) > 0 {
		groupTitle = fmt.Sprintf(s.trPair("Pi Plugin Marketplace (%d)", "Pi 插件市场（%d）"), len(visible))
	}

	s.settingsFlatGroup(c, p, groupTitle, func() {
		if s.ext.piMarketLoading && len(visible) == 0 {
			ui.Column(c).FillWidth().Padding(30, 18).AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Icon(c, kubai.LoaderCircle()).FontSize(20).TextColor(p.Accent)
				ui.Text(c, s.trPair("Loading Pi plugin marketplace from npm registry…", "正在从 npm 插件市场加载 Pi 插件列表…")).
					FontSize(12.5).TextColor(p.TextMuted)
			})
			return
		}
		if s.ext.piMarketErr != "" && len(visible) == 0 {
			ui.Column(c).FillWidth().Padding(26, 18).AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Icon(c, kubai.WifiOff()).FontSize(20).TextColor(p.Danger)
				ui.Text(c, s.trPair("Could not reach Pi plugin marketplace", "暂时无法连接 Pi 插件市场")).
					FontSize(13).FontWeight(580).TextColor(p.Text)
				ui.Text(c, s.ext.piMarketErr).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).MaxLines(3)
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					settingsGlassButton(c, p, "ext-pi-market-retry", s.trPair("Retry", "重试"), kubai.RefreshCw(), true, s.ext.piMarketLoading, false, func() {
						s.loadPiMarketplace(true, false)
					})
					settingsGlassButton(c, p, "ext-pi-market-manual-fb", s.trPair("Install by source", "手动输入源安装"), kubai.Puzzle(), false, false, false, func() {
						s.ext.piRuntimeSubTab = 1
						s.ext.installPiPluginOpen = true
					})
				})
			})
			return
		}
		if len(visible) == 0 {
			ui.Column(c).FillWidth().Padding(28, 18).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, kubai.Puzzle()).FontSize(20).TextColor(p.TextSubtle)
				ui.Text(c, s.trPair("No matching Pi plugins found", "未找到匹配的 Pi 插件")).
					FontSize(13).FontWeight(560).TextColor(p.TextMuted)
				ui.Text(c, s.trPair("Try another search term, clear filters, or install directly from npm:/git: source.", "请尝试更换关键词、放宽兼容筛选，或手动输入 npm:/git: 地址安装。")).
					FontSize(12).TextColor(p.TextSubtle)
			})
			return
		}

		for idx, pkg := range visible {
			s.settingsPiMarketplaceRow(c, p, pkg, idx < len(visible)-1 || s.ext.piMarketHasMore, narrow)
		}

		if s.ext.piMarketHasMore {
			ui.Row(c).FillWidth().Padding(11, 16).AlignItems(ui.Center).Justify(ui.Center).Gap(10).Children(func() {
				settingsGlassButton(c, p, "ext-pi-market-more", s.trPair("Load more plugins", "加载更多插件"), kubai.ChevronDown(), false, s.ext.piMarketLoadingMore, false, func() {
					s.loadPiMarketplace(false, true)
				})
			})
		}
	})
}

func (s *desktop) settingsPiMarketplaceRow(c *ui.Context, p palette, pkg domain.PiMarketplacePackage, dividerBelow, narrow bool) {
	item := pkg
	expanded := s.ext.piMarketExpandedPkg == item.Name
	checking := s.ext.piMarketChecking[item.Name]
	installing := s.ext.piMarketInstalling[item.Name]
	cachedCheck, hasCheck := s.ext.piMarketCompatCache[item.Name]
	checkErr := s.ext.piMarketCompatErr[item.Name]

	effCompat := item.Compat
	if hasCheck {
		effCompat = cachedCheck.Compat
	}
	hasUpdate := item.Installed && item.InstalledVersion != "" && item.Version != "" && item.InstalledVersion != item.Version

	reduceMotion := s.reduceMotion(c)
	rowHost := ui.Column(c.Key("ext-pi-mkt-row-" + item.Name)).FillWidth()
	expProg := s.animatedDisclosureProgress(rowHost, "ext-pi-mkt-fold-"+item.Name, expanded, reduceMotion)
	rowHost.Children(func() {
		row := ui.Row(c).FillWidth().Padding(12, 16).Gap(12).AlignItems(ui.Center)
		if narrow {
			row.Wrap()
		}
		row.Children(func() {
			expBtn := ui.ButtonBase(c.Key("ext-pi-mkt-exp-"+item.Name)).Label(item.Name).
				Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer)
			if expBtn.Hovered() {
				expBtn.Background(settingsGlassHoverBg(p))
			}
			expBtn.Children(func() {
				ui.Icon(c, kubai.ChevronRight()).FontSize(13).TextColor(p.IconMuted).Rotate(90 * expProg)
			}).OnClick(func() {
				if expanded {
					s.ext.piMarketExpandedPkg = ""
				} else {
					s.inspectPiMarketplacePackage(item, false)
				}
			})

			ui.Column(c).Grow(1).MinWidth(190).Gap(4).Children(func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, item.Name).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine()
					if item.Version != "" {
						ui.Text(c, "v"+strings.TrimPrefix(item.Version, "v")).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					}
					s.piCompatBadge(c, p, effCompat)
					if item.Category != "" {
						ui.Row(c).Padding(1.5, 6).Radius(5).Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
							ui.Text(c, s.piMarketCategoryLabel(item.Category)).FontSize(10).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						})
					}
					if item.Installed {
						ui.Row(c).Padding(1.5, 6.5).Gap(3.5).Radius(999).AlignItems(ui.Center).
							Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.28)).Shrink(0).Children(func() {
							ui.Icon(c, kubai.Check()).FontSize(10).TextColor(p.Success).Shrink(0)
							lbl := s.trPair("Installed", "已安装")
							if hasUpdate {
								lbl = fmt.Sprintf(s.trPair("Update v%s→v%s", "可更新 v%s→v%s"), strings.TrimPrefix(item.InstalledVersion, "v"), strings.TrimPrefix(item.Version, "v"))
							}
							ui.Text(c, lbl).FontSize(10).FontWeight(600).TextColor(p.Success).SingleLine()
						})
					}
				})

				if item.Description != "" {
					ui.Text(c, item.Description).FontSize(11.5).LineHeight(1.42).TextColor(p.TextMuted).MaxLines(2)
				}

				// Stats & keyword meta line
				ui.Row(c).Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
					if item.MonthlyDownloads > 0 {
						ui.Row(c).Gap(3.5).AlignItems(ui.Center).Children(func() {
							ui.Icon(c, kubai.Download()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, formatCompactInt(item.MonthlyDownloads)+s.trPair("/mo", "/月")).
								Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
					}
					if item.Author != "" {
						ui.Text(c, "@"+item.Author).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
					if item.License != "" {
						ui.Text(c, item.License).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
					if dateStr := formatShortISODate(item.UpdatedAt); dateStr != "" {
						ui.Text(c, dateStr).Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
					maxKw := min(len(item.Keywords), 3)
					for i := 0; i < maxKw; i++ {
						ui.Row(c).Padding(1, 5.5).Radius(4).Background(settingsGlassTint(p, 0.38, 0.30)).Children(func() {
							ui.Text(c, item.Keywords[i]).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine()
						})
					}
				})
			})

			// Right Action Strip
			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				extLink := item.RepositoryURL
				if extLink == "" {
					extLink = item.HomepageURL
				}
				if extLink == "" {
					extLink = item.NPMURL
				}
				if extLink != "" {
					linkBtn := ui.ButtonBase(c.Key("ext-pi-mkt-link-"+item.Name)).Label(s.trPair("Open package page", "打开主页")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if linkBtn.Hovered() {
						linkBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					} else {
						linkBtn.Border(1, ui.Transparent)
					}
					linkBtn.Children(func() {
						ui.Icon(c, kubai.ExternalLink()).FontSize(12.5).TextColor(p.IconMuted)
					}).OnClick(func() {
						openExternalURL(extLink)
					})
				}

				if item.Installed {
					if hasUpdate {
						settingsGlassButton(c, p, "ext-pi-mkt-upd-"+item.Name, s.trPair("Update", "更新"), kubai.RefreshCw(), true, installing, false, func() {
							s.updatePiMarketplacePackage(item)
						})
					}
					settingsGlassButton(c, p, "ext-pi-mkt-manage-"+item.Name, s.trPair("Manage", "管理"), kubai.Sliders(), false, false, false, func() {
						s.ext.piRuntimeSubTab = 1
						if item.InstalledKey != "" {
							if s.ext.pluginExpanded == nil {
								s.ext.pluginExpanded = map[string]bool{}
							}
							s.ext.pluginExpanded[item.InstalledKey] = true
						}
					})
				} else {
					btnLabel := s.trPair("Check & Install", "检测并安装")
					if expanded {
						btnLabel = s.trPair("Hide check", "收起检测")
					}
					settingsGlassButton(c, p, "ext-pi-mkt-check-"+item.Name, btnLabel, kubai.ShieldCheck(), !expanded && effCompat.Level != domain.PiCompatIncompatible, checking, false, func() {
						if expanded {
							s.ext.piMarketExpandedPkg = ""
						} else {
							s.inspectPiMarketplacePackage(item, false)
						}
					})
				}
			})
		})

		// Expandable Pre-Install Compatibility Inspection Drawer (inline under this card!)
		s.animatedDisclosureBody(c, rowHost, "ext-pi-mkt-det-"+item.Name, expanded, expProg, func() {
			ui.Column(c).FillWidth().Padding(0, 16, 13, 52).Gap(8).Children(func() {
				if checking {
					ui.Row(c).FillWidth().Padding(10, 12).Gap(8).Radius(10).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.44, 0.36)).Border(1, p.BorderSubtle).Children(func() {
						ui.Icon(c, kubai.LoaderCircle()).FontSize(14).TextColor(p.Accent).Shrink(0)
						ui.Text(c, s.trPair(
							"Fetching package.json manifest & running Kephal compatibility check…",
							"正在拉取 package.json 清单并进行 Kephal 兼容性深度检测…",
						)).FontSize(12).TextColor(p.TextMuted)
					})
					return
				}
				if checkErr != "" {
					ui.Row(c).FillWidth().Padding(9, 12).Gap(8).Radius(10).AlignItems(ui.Center).Wrap().
						Background(p.DangerSurface.Alpha(0.55)).Border(1, p.Danger.Alpha(0.30)).Children(func() {
						ui.Icon(c, kubai.CircleAlert()).FontSize(13.5).TextColor(p.Danger).Shrink(0)
						ui.Text(c, s.trPair("Compatibility check failed: ", "兼容性检测失败：")+checkErr).
							FontSize(11.5).TextColor(p.Danger).Grow(1).MinWidth(0)
						settingsGlassButton(c, p, "ext-pi-mkt-recheck-"+item.Name, s.trPair("Retry", "重试"), kubai.RefreshCw(), false, false, false, func() {
							s.inspectPiMarketplacePackage(item, true)
						})
					})
				}

				var metaPtr *domain.PiCompatCheckResult
				if hasCheck {
					cp := cachedCheck
					metaPtr = &cp
				}
				s.piCompatReportPanel(c, p, "mkt-"+item.Name, effCompat, metaPtr)

				// Footer bar with install command preview, links, and explicit compatibility-aware install button
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
					ui.Row(c).Padding(3, 8).Gap(5).Radius(6).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.46, 0.36)).Border(1, p.BorderSubtle).Children(func() {
						ui.Icon(c, kubai.Terminal()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
						ui.Text(c, item.Source).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine()
					})
					if item.NPMURL != "" {
						settingsGlassButton(c, p, "ext-pi-mkt-npm-"+item.Name, "npm", kubai.ExternalLink(), false, false, false, func() {
							openExternalURL(item.NPMURL)
						})
					}
					if item.RepositoryURL != "" {
						settingsGlassButton(c, p, "ext-pi-mkt-repo-"+item.Name, "GitHub", kubai.ExternalLink(), false, false, false, func() {
							openExternalURL(item.RepositoryURL)
						})
					}
					ui.Spacer(c)

					switch {
					case item.Installed:
						ui.Row(c).Padding(4, 10).Gap(4).Radius(999).AlignItems(ui.Center).
							Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.28)).Children(func() {
							ui.Icon(c, kubai.Check()).FontSize(11).TextColor(p.Success)
							ui.Text(c, s.trPair("Installed privately", "已私有化安装")).FontSize(11).FontWeight(580).TextColor(p.Success).SingleLine()
						})
					case effCompat.HardBlocked:
						lobeBtn(c, p, "ext-pi-mkt-blocked-"+item.Name, s.trPair("Blocked · Incompatible", "不可安装（不兼容）"), btnOpts{
							Variant:  action.Default,
							Size:     ltheme.Small,
							Icon:     kubai.Ban(),
							Danger:   true,
							Disabled: true,
						})
					case effCompat.Level == domain.PiCompatIncompatible:
						lobeBtn(c, p, "ext-pi-mkt-force-"+item.Name, s.trPair("Install anyway (not recommended)", "仍要强制安装（不推荐）"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.TriangleAlert(),
							Danger:  true,
							Loading: installing,
						}).OnClick(func() {
							s.installPiMarketplacePackage(item)
						})
					case effCompat.Level == domain.PiCompatPartial:
						lobeBtn(c, p, "ext-pi-mkt-install-warn-"+item.Name, s.trPair("Install with caveats (0-intrusion)", "了解注意事项，私有安装"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Download(),
							Loading: installing,
						}).OnClick(func() {
							s.installPiMarketplacePackage(item)
						})
					default:
						lobeBtn(c, p, "ext-pi-mkt-install-"+item.Name, s.trPair("Install privately (0-intrusion)", "确认私有化安装（0 侵入）"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Download(),
							Loading: installing,
						}).OnClick(func() {
							s.installPiMarketplacePackage(item)
						})
					}
				})
			})
		})

		if dividerBelow {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		}
	})
}

func (s *desktop) piMarketCategoryLabel(cat string) string {
	switch cat {
	case "tools":
		return s.trPair("Tools", "工具")
	case "skills":
		return s.trPair("Skills", "技能")
	case "workflow":
		return s.trPair("Workflow", "工作流")
	case "ui":
		return s.trPair("UI / TUI", "界面/主题")
	default:
		return cat
	}
}

func formatCompactInt(n int64) string {
	switch {
	case n >= 1_000_000:
		return fmt.Sprintf("%.1fM", float64(n)/1_000_000)
	case n >= 1_000:
		return fmt.Sprintf("%.1fK", float64(n)/1_000)
	default:
		return fmt.Sprintf("%d", n)
	}
}

func formatCompactBytes(b int64) string {
	switch {
	case b >= 1<<20:
		return fmt.Sprintf("%.1f MB", float64(b)/(1<<20))
	case b >= 1<<10:
		return fmt.Sprintf("%.0f KB", float64(b)/(1<<10))
	default:
		return fmt.Sprintf("%d B", b)
	}
}

func formatShortISODate(raw string) string {
	s := strings.TrimSpace(raw)
	if len(s) >= 10 && s[4] == '-' && s[7] == '-' {
		return s[:10]
	}
	return ""
}
