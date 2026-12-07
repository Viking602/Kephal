package ui

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/extensions"
	"kephal/internal/ui/kubai"
)

// --- Pi Plugin Marketplace & Compatibility Actions ---

// openPiPluginsPage jumps straight to Settings -> Agent Providers -> Pi and selects
// the requested sub-tab (0=Overview, 1=Plugins management, 2=Plugin marketplace).
func (s *desktop) openPiPluginsPage(subTab int) {
	s.openSettings(1, "pi")
	s.ensureExtensionsInit()
	s.setPiPluginsSubTab(subTab)
}

func (s *desktop) setPiPluginsSubTab(subTab int) {
	s.ext.piRuntimeSubTab = subTab
	s.bumpExt()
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
	if s.ext.piMarketLoading || s.ext.piMarketLoadingMore {
		return
	}
	if appendMore {
		if !s.ext.piMarketHasMore {
			return
		}
		s.ext.piMarketLoadingMore = true
	} else {
		s.ext.piMarketQuery = s.extRx().piMarketQuery.Peek()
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
	s.bumpExt()
	go func() {
		var res domain.PiMarketplaceSearchResult
		err := s.client.Call(s.ctx, "extensions.pi_market.search", "", params, &res)
		s.post(func() {
			defer s.bumpExt()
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
					key := strings.ToLower(p.Name)
					if !seen[key] {
						s.ext.piMarketPackages = append(s.ext.piMarketPackages, p)
						seen[key] = true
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
	defer s.bumpExt()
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
			defer s.bumpExt()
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
	s.bumpExt()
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
		defer s.bumpExt()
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
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.update_pi", app.UpdatePiPluginParams{
		Key:         pkg.InstalledKey,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		defer s.bumpExt()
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
	source := s.extRx().installPiPluginSource
	raw := source.Peek()
	src := strings.TrimSpace(raw)
	if src == "" {
		s.pushWarningToast(s.trPair("Enter a Pi package source or local path first", "请先输入 Pi 插件源（npm:/git:/URL）或本地路径"))
		return
	}
	if s.ctx == nil || s.ext.installPiCheckLoading {
		return
	}
	s.ext.installPiPluginSource = raw
	s.ext.installPiCheckLoading = true
	s.ext.installPiCheckSource = src
	s.ext.installPiCheckResult = nil
	s.ext.installPiCheckErr = ""
	s.bumpExt()
	go func() {
		var res domain.PiCompatCheckResult
		err := s.client.Call(s.ctx, "extensions.pi_market.check_compat", "", app.PiCompatCheckParams{Source: src}, &res)
		s.post(func() {
			defer s.bumpExt()
			s.ext.installPiCheckLoading = false
			if strings.TrimSpace(source.Peek()) != src {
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

func (s *desktop) piCompatBadge(p palette, rep domain.PiCompatReport) {
	var (
		bg    style.Color
		fg    style.Color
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
	ui.Row().Style(style.Padding(1.5, 6.5), style.Gap(4), style.Radius(999), style.Align(style.Center), style.Background(bg), style.BorderWidth(1), style.BorderColor(fg.Alpha(0.28)), style.NoShrink(true)).Children(func() {
		ui.Icon(ic).Style(style.FontSize(10.5), style.TextColor(fg), style.NoShrink(true))
		ui.Text(label).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(fg), style.SingleLine(true))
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

func (s *desktop) piCompatReportPanel(p palette, key string, rep domain.PiCompatReport, meta *domain.PiCompatCheckResult) {
	var (
		bg     style.Color
		border style.Color
		accent style.Color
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
	ui.Column().Key("pi-compat-panel-"+key).Style(style.Width(style.Fill), style.Padding(10, 12), style.Gap(8), style.Radius(10), style.Background(bg), style.BorderWidth(1), style.BorderColor(border)).Children(func() {
		// Verdict Header
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(7), style.Wrap(true)).Children(func() {
			ui.Icon(ic).Style(style.FontSize(14), style.TextColor(accent), style.NoShrink(true))
			ui.Text(summary).Style(style.FontSize(12), style.FontWeight(620), style.TextColor(accent))
			ui.Spacer()
			tag := s.trPair("Pre-check", "预检")
			if rep.Inspected {
				tag = s.trPair("Manifest & API checked", "深度兼容已检")
			}
			ui.Row().Style(style.Padding(1.5, 6), style.Radius(999), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.55, 0.42) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
				ui.Text(tag).Style(style.FontSize(10), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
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
			ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Wrap(true), style.Align(style.Center)).Children(func() {
				for _, txt := range pills {
					ui.Row().Style(style.Padding(1.5, 7), style.Radius(6), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.54, 0.42) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
						ui.Text(txt).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
					})
				}
			})
		}

		// Detailed Findings
		if len(rep.Issues) == 0 && rep.Level == domain.PiCompatCompatible {
			ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.CheckCircle2()).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().Success }), style.NoShrink(true))
				ui.Text(s.trPairSig(
					"No platform restrictions, Anthropic policy conflicts, or TUI blockers detected. Safe to run privately in Kephal.",
					"未检测到系统平台限制、Anthropic 策略冲突或 TUI 阻塞依赖，可在 Kephal 0 侵入隔离环境中正常运行。",
				)).Style(style.FontSize(11.5), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.Grow(1), style.MinWidth(0))
			})
		} else {
			ui.Column().Style(style.Width(style.Fill), style.Gap(6)).Children(func() {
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
					ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Start)).Children(func() {
						ui.Icon(iIcon).Style(style.FontSize(12.5), style.TextColor(iCol), style.Margin(2, 0, 0, 0), style.NoShrink(true))
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1.5)).Children(func() {
							ui.Text(title).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Text }))
							if detail != "" {
								ui.Text(detail).Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.MaxLines(3))
							}
						})
					})
				}
			})
		}
	})
}

// --- Pi Dedicated Plugin Management Sub-Tab (Agent Providers -> Pi -> Plugins) ---

func (s *desktop) settingsPiPluginsManageSection(_ palette, _ ui.Element, narrow bool) {
	rx := s.rxInit()
	s.settingsPiInstallDrawer()

	// 0-Intrusion isolation summary banner + quick jump to Pi Plugin Marketplace
	ui.Row().Style(style.Width(style.Fill), style.Padding(11, 14), style.Gap(10), style.Radius(11), style.Align(style.Center), style.Wrap(true), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.50, 0.40) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return settingsGlassCardBorder(s.pal()) })).Children(func() {
		ui.Icon(kubai.ShieldCheck()).Style(style.FontSize(16), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
		ui.Column().Style(style.Grow(1), style.MinWidth(200), style.Gap(2)).Children(func() {
			ui.Text(s.trPairSig(
				"Pi Plugins · 0-Intrusion Isolated Management",
				"Pi 插件管理 · 私有化 0 侵入隔离",
			)).Style(style.FontSize(12.5), style.FontWeight(620), style.TextColor(func() style.Color { return s.pal().Text }))
			ui.Text(s.trPairSig(
				"Installed Pi packages live strictly inside Kephal's private pi-store and mount cleanly via -e per session without touching host ~/.pi/agent. Skills bundled in Pi packages can also be shared with other agents.",
				"所有 Pi 插件严格安装于 Kephal 私有 pi-store，按会话通过 -e 精准挂载，0 侵入不污染宿主 ~/.pi/agent；插件内附带的 Skill 还可跨 Agent 复用。",
			)).Style(style.FontSize(11.5), style.LineHeight(1.42), style.TextColor(func() style.Color { return s.pal().TextMuted }))
		})
		nebulaGradientButton(s.pal, "pi-manage-go-market", s.trPairSig("Browse market", "前往插件市场"), kubai.Sparkles(), 28, false, func() {
			s.setPiPluginsSubTab(2)
		})
	})

	ui.Dynamic(func() {
		_ = rx.extRev.Get()
		_ = rx.language.Get()
		s.renderPiPluginLists(s.pal(), narrow)
	})
}

func (s *desktop) renderPiPluginLists(p palette, narrow bool) {
	var piPlugins []domain.PluginItem
	for _, pl := range s.ext.state.Plugins {
		if pl.Format == domain.PluginFormatPi || len(pl.PiNativeExtra) > 0 {
			piPlugins = append(piPlugins, pl)
		}
	}

	s.settingsFlatGroup(p, fmt.Sprintf(s.trPair("Installed Pi plugins (%d)", "已安装 Pi 插件 (%d)"), len(piPlugins)), func() {
		if len(piPlugins) == 0 {
			ui.Column().Style(style.Width(style.Fill), style.Padding(28, 18), style.Align(style.Center), style.Gap(8)).Children(func() {
				ui.Icon(kubai.Puzzle()).Style(style.FontSize(20), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				ui.Text(s.trPairSig("No Pi plugins installed yet", "暂未安装任何 Pi 插件")).
					Style(style.FontSize(13), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				ui.Text(s.trPairSig(
					"Explore the Pi Plugin Marketplace with pre-install compatibility checks, or install directly from npm:/git: or a local .ts/.js file.",
					"可前往 Pi 插件市场按兼容状态一键私有化安装，或手动输入 npm:/git: 地址及本地 .ts/.js 文件安装。",
				)).Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
					nebulaGradientButton(s.pal, "pi-empty-open-market", s.trPairSig("Open Pi Marketplace", "浏览 Pi 插件市场"), kubai.Sparkles(), 28, false, func() {
						s.setPiPluginsSubTab(2)
					})
					settingsGlassButton(s.pal, "pi-empty-custom-install", s.trPair("Install by source", "手动源安装"), kubai.Plus(), false, false, false, func() {
						s.ext.installPiPluginOpen = true
						s.bumpExt()
					})
				})
			})
			return
		}
		for idx, pl := range piPlugins {
			s.settingsPluginRow(p, pl, idx < len(piPlugins)-1, func() bool { return narrow })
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
		s.settingsFlatGroup(p, fmt.Sprintf(s.trPair("Detected in host ~/.pi/agent (%d)", "本机宿主 ~/.pi/agent 发现的插件 (%d)"), len(hostPi)), func() {
			for idx, cand := range hostPi {
				item := cand
				ui.Column().Key("pi-rt-host-pl-" + item.Key).Style(style.Width(style.Fill)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Gap(12), style.Align(style.Center)).Children(func() {
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
							ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
								ui.Text(item.Name).Style(style.FontSize(13), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
								if item.Version != "" {
									ui.Text("v"+strings.TrimPrefix(item.Version, "v")).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
								}
								s.extensionOriginBadge(p, item.Origin)
							})
							if item.Description != "" {
								ui.Text(item.Description).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.MaxLines(2))
							}
							metaLine := fmt.Sprintf(s.tr("%d skills · %d MCP · %d hooks"), item.SkillCount, item.MCPCount, item.HookCount)
							if len(item.PiNativeExtra) > 0 {
								metaLine = "Pi: " + strings.Join(item.PiNativeExtra, ", ") + " · " + metaLine
							}
							if item.Source != "" {
								metaLine += " · " + item.Source
							}
							ui.Text(metaLine).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
						})
						if item.Imported {
							ui.Row().Style(style.Padding(4, 10), style.Gap(4), style.Radius(999), style.Background(func() style.Color { return s.pal().SuccessSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Success.Alpha(0.25) })).Children(func() {
								ui.Icon(kubai.Check()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Success }))
								ui.Text(s.trSig("Imported")).Style(style.FontSize(11), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().Success }), style.SingleLine(true))
							})
						} else {
							settingsGlassButton(s.pal, "pi-rt-imp-host-"+item.Key, s.trPair("Privatize & import", "私有化导入"), kubai.Download(), true, s.ext.hostImporting[item.Key], false, func() {
								s.importHostPluginCandidate(item)
							})
						}
					})
					if idx < len(hostPi)-1 {
						ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
					}
				})
			}
		})
	}
}

// --- Pi Plugin Marketplace Sub-Tab UI (Agent Providers -> Pi -> Plugin Market) ---

func (s *desktop) settingsPiMarketplaceSection(_ palette, _ ui.Element, narrow bool) {
	rx := s.rxInit()
	query := s.extRx().piMarketQuery
	busy := func() bool {
		_ = rx.extRev.Get()
		return s.ext.piMarketLoading || s.ext.piMarketLoadingMore
	}
	ui.Watch(func() bool {
		return rx.connected.Get() && !busy() &&
			((!s.ext.piMarketLoaded && s.ext.piMarketErr == "") ||
				(query.Get() == "" && s.ext.piMarketQuery != ""))
	}, func(load, _ bool) {
		if load {
			s.loadPiMarketplace(false, false)
		}
	})

	// Top 0-Intrusion + Compatibility Overview Banner
	ui.Row().Style(style.Width(style.Fill), style.Padding(11, 14), style.Gap(10), style.Radius(11), style.Align(style.Center), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.50, 0.40) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return settingsGlassCardBorder(s.pal()) })).Children(func() {
		runtimeLogo("pi", 18)
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
			ui.Text(s.trPairSig(
				"Pi Plugin Marketplace · 0-Intrusion Private Store",
				"Pi 插件市场 · 0 侵入私有安装与兼容预检",
			)).Style(style.FontSize(12.5), style.FontWeight(620), style.TextColor(func() style.Color { return s.pal().Text }))
			ui.Text(s.trPairSig(
				"Browse official npm Pi packages (keywords:pi-package). Click any plugin to inspect Kephal compatibility (OS/CPU, headless RPC, MCP overlap, no-Anthropic policy) before installing privately into Kephal's isolated pi-store.",
				"实时检索 npm 官方 Pi 插件生态（keywords:pi-package）。安装前自动检测系统架构、无头 RPC 适配、MCP 重叠与禁用策略，所有插件均隔离安装于 Kephal 私有 pi-store，0 侵入宿主 ~/.pi。",
			)).Style(style.FontSize(11.5), style.LineHeight(1.42), style.TextColor(func() style.Color { return s.pal().TextMuted }))
		})
	})

	// Search Bar + Sort Control
	ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(220)).Children(func() {
			s.glassSearchInput("ext-pi-market-search", query,
				s.trPairSig("Search Pi plugins (e.g. web, subagent, safety, skills)…", "搜索 Pi 插件（如 web、subagent、safety、skills）…"), 34).
				OnSubmit(func() { s.loadPiMarketplace(false, false) })
		})
		nebulaGradientButton(s.pal, "ext-pi-market-search-go", s.trPairSig("Search", "搜索"), kubai.Search(), 28, busy, func() {
			s.loadPiMarketplace(false, false)
		})

		sortOpen := ui.NewSignal(false)
		sortItems := func() []overlay.MenuItem {
			_ = rx.language.Get()
			return []overlay.MenuItem{
				{Key: "popular", Label: s.trPair("Popular", "热门")},
				{Key: "updated", Label: s.trPair("Updated", "最新")},
				{Key: "relevance", Label: s.trPair("Relevance", "相关")},
			}
		}
		sortLabel := func() string {
			_ = rx.extRev.Get()
			items := sortItems()
			for _, item := range items {
				if item.Key == s.ext.piMarketSort {
					return item.Label
				}
			}
			return items[0].Label
		}
		liquidDropdownMenu("ext-pi-market-sort", sortOpen, sortItems, s.pal, s.themeWaveActive, func(trigger ui.Element) {
			trigger.Label(sortLabel).Expanded(sortOpen).Disabled(busy).Style(
				style.Height(28), style.Padding(0, 9), style.Gap(5), style.Align(style.Center),
				style.Radius(8), style.Cursor(style.CursorPointer), glassFieldStyle(s.pal, nil),
			).Children(func() {
				ui.Text(sortLabel).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				ui.Icon(kubai.ChevronDown()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().IconMuted }))
			})
		}, func(key string) {
			if !ui.Untrack(busy) && key != s.ext.piMarketSort {
				s.ext.piMarketSort = key
				s.bumpExt()
				s.loadPiMarketplace(false, false)
			}
		})
	})

	// Category Pills + Compatible-Only Filter
	type catOpt struct {
		id    string
		label func() string
	}
	cats := []catOpt{
		{"all", s.trPairSig("All", "全部")},
		{"tools", s.trPairSig("Tools & Search", "工具与检索")},
		{"skills", s.trPairSig("Skills & Guides", "技能与规范")},
		{"workflow", s.trPairSig("Workflow & Agents", "工作流与安全")},
		{"ui", s.trPairSig("UI & Themes", "界面与主题")},
	}
	ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
		for _, cat := range cats {
			active := func() bool {
				_ = rx.extRev.Get()
				return firstNonEmptyUI(s.ext.piMarketCategory, "all") == cat.id
			}
			ui.ButtonBase().Key("ext-pi-cat-"+cat.id).Label(cat.label).Disabled(busy).Style(
				style.Height(26), style.Padding(0, 10), style.Align(style.Center), style.Radius(8),
				style.Cursor(style.CursorPointer), glassOptionRowStyle(s.pal, active),
			).Children(func() {
				ui.Text(cat.label).Style(style.FontSize(11.5), style.FontWeight(520), style.SingleLine(true),
					style.TextColor(func() style.Color {
						p := s.pal()
						if active() {
							return p.Accent
						}
						return p.TextMuted
					}),
				)
			}).OnClick(func() {
				if !ui.Untrack(active) {
					s.ext.piMarketCategory = cat.id
					s.bumpExt()
					s.loadPiMarketplace(false, false)
				}
			})
		}

		ui.Spacer()

		ui.Row().Style(style.Align(style.Center), style.Gap(6)).Children(func() {
			label := s.trPairSig("Compatible only", "仅看兼容")
			ui.Text(label).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextMuted }))
			nebulaToggleSwitch(s.pal, "ext-pi-compat-only", label, func() bool {
				_ = rx.extRev.Get()
				return s.ext.piMarketCompatOnly
			}, false, func(checked bool) {
				s.ext.piMarketCompatOnly = checked
				s.bumpExt()
			})
		})
	})
	s.renderPiMarketplaceResults(narrow, busy)
}

func (s *desktop) renderPiMarketplaceResults(narrow bool, busy func() bool) {
	rx := s.rxInit()
	// Filter displayed packages when "Compatible only" is active
	type marketRow struct {
		pkg     domain.PiMarketplacePackage
		divider bool
	}
	rows := ui.NewMemoFunc(func() []marketRow {
		_ = rx.extRev.Get()
		visible := make([]marketRow, 0, len(s.ext.piMarketPackages))
		for _, pkg := range s.ext.piMarketPackages {
			if cached, ok := s.ext.piMarketCompatCache[pkg.Name]; ok {
				pkg.Compat = cached.Compat
			}
			if s.ext.piMarketCompatOnly && pkg.Compat.Level == domain.PiCompatIncompatible {
				continue
			}
			visible = append(visible, marketRow{pkg: pkg, divider: true})
		}
		if len(visible) > 0 && !s.ext.piMarketHasMore {
			visible[len(visible)-1].divider = false
		}
		return visible
	}, nil)

	groupTitle := func() string {
		_ = rx.language.Get()
		count := len(rows.Get())
		if s.ext.piMarketTotal > 0 {
			return fmt.Sprintf(s.trPair("Pi Plugin Marketplace (%d shown · %s total)", "Pi 插件市场（显示 %d · 共 %s 个插件）"),
				count, formatCompactInt(int64(s.ext.piMarketTotal)))
		}
		if count > 0 {
			return fmt.Sprintf(s.trPair("Pi Plugin Marketplace (%d)", "Pi 插件市场（%d）"), count)
		}
		return s.trPair("Pi Plugin Marketplace", "Pi 插件市场")
	}

	s.settingsFlatGroupReactive(groupTitle, func() {
		ui.For(rows.Get, func(row marketRow) string { return row.pkg.Name }, func(row marketRow) {
			s.settingsPiMarketplaceRow(row.pkg, row.divider, narrow)
		})
		ui.Show(func() bool { return len(rows.Get()) == 0 }, func() {
			ui.Dynamic(func() {
				_ = rx.extRev.Get()
				_ = rx.language.Get()
				s.renderPiMarketplaceEmpty(s.pal())
			})
		})
		ui.Show(func() bool {
			_ = rx.extRev.Get()
			return s.ext.piMarketHasMore
		}, func() {
			ui.Row().Style(style.Width(style.Fill), style.Padding(11, 16), style.Align(style.Center), style.Justify(style.Center), style.Gap(10)).Children(func() {
				nebulaSecondaryButton(s.pal, "ext-pi-market-more", s.trPairSig("Load more plugins", "加载更多插件"), kubai.ChevronDown(), 28, busy, func() {
					s.loadPiMarketplace(false, true)
				})
			})
		})
	})
}

func (s *desktop) renderPiMarketplaceEmpty(p palette) {
	if s.ext.piMarketLoading {
		ui.Column().Style(style.Width(style.Fill), style.Padding(30, 18), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Icon(kubai.LoaderCircle()).Style(style.FontSize(20), style.TextColor(func() style.Color { return s.pal().Accent }))
			ui.Text(s.trPairSig("Loading Pi plugin marketplace from npm registry…", "正在从 npm 插件市场加载 Pi 插件列表…")).
				Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().TextMuted }))
		})
		return
	}
	if s.ext.piMarketErr != "" {
		ui.Column().Style(style.Width(style.Fill), style.Padding(26, 18), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Icon(kubai.WifiOff()).Style(style.FontSize(20), style.TextColor(func() style.Color { return s.pal().Danger }))
			ui.Text(s.trPairSig("Could not reach Pi plugin marketplace", "暂时无法连接 Pi 插件市场")).
				Style(style.FontSize(13), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Text }))
			ui.Text(s.ext.piMarketErr).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.MaxLines(3))
			ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				settingsGlassButton(s.pal, "ext-pi-market-retry", s.trPair("Retry", "重试"), kubai.RefreshCw(), true, s.ext.piMarketLoading, false, func() {
					s.loadPiMarketplace(true, false)
				})
				settingsGlassButton(s.pal, "ext-pi-market-manual-fb", s.trPair("Install by source", "手动输入源安装"), kubai.Puzzle(), false, false, false, func() {
					s.setPiPluginsSubTab(1)
					s.ext.installPiPluginOpen = true
					s.bumpExt()
				})
			})
		})
		return
	}
	ui.Column().Style(style.Width(style.Fill), style.Padding(28, 18), style.Align(style.Center), style.Gap(6)).Children(func() {
		ui.Icon(kubai.Puzzle()).Style(style.FontSize(20), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
		ui.Text(s.trPairSig("No matching Pi plugins found", "未找到匹配的 Pi 插件")).
			Style(style.FontSize(13), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().TextMuted }))
		ui.Text(s.trPairSig("Try another search term, clear filters, or install directly from npm:/git: source.", "请尝试更换关键词、放宽兼容筛选，或手动输入 npm:/git: 地址安装。")).
			Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
	})
}

func (s *desktop) settingsPiMarketplaceRow(item domain.PiMarketplacePackage, dividerBelow, narrow bool) {
	rx := s.rxInit()
	expanded := func() bool {
		_ = rx.extRev.Get()
		return s.ext.piMarketExpandedPkg == item.Name
	}
	checking := func() bool {
		_ = rx.extRev.Get()
		return s.ext.piMarketChecking[item.Name]
	}
	installing := func() bool {
		_ = rx.extRev.Get()
		return s.ext.piMarketInstalling[item.Name]
	}
	toggleExpanded := func() {
		if ui.Untrack(expanded) {
			s.ext.piMarketExpandedPkg = ""
			s.bumpExt()
		} else {
			s.inspectPiMarketplacePackage(item, false)
		}
	}
	hasUpdate := item.Installed && item.InstalledVersion != "" && item.Version != "" && item.InstalledVersion != item.Version

	rowHost := ui.Column().Key("ext-pi-mkt-row-" + item.Name).Style(style.Width(style.Fill))
	expProg := s.animatedDisclosureProgress(expanded, s.reduceMotion)
	rowHost.Children(func() {
		row := ui.Row().Style(style.Width(style.Fill), style.Padding(12, 16), style.Gap(12), style.Align(style.Center), style.Wrap(narrow))
		row.Children(func() {
			ui.ButtonBase().Key("ext-pi-mkt-exp-"+item.Name).Label(item.Name).Expanded(expanded).Style(
				style.Width(24), style.Height(24), style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
				style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
					return style.Hover(style.Background(settingsGlassHoverBg(p)))
				}),
			).Children(func() {
				ui.Icon(kubai.ChevronRight()).Style(style.FontSize(13), style.TextColor(func() style.Color { return s.pal().IconMuted }), ui.LivePose(func() style.Transform {
					return style.Transform{Rotate: 90 * expProg.Get()}
				}))
			}).OnClick(toggleExpanded)

			ui.Column().Style(style.Grow(1), style.MinWidth(190), style.Gap(4)).Children(func() {
				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
					ui.Text(item.Name).Style(style.FontSize(13), style.FontWeight(620), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
					if item.Version != "" {
						ui.Text("v"+strings.TrimPrefix(item.Version, "v")).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					}
					ui.Dynamic(func() {
						_ = rx.language.Get()
						s.piCompatBadge(s.pal(), item.Compat)
					})
					if item.Category != "" {
						ui.Row().Style(style.Padding(1.5, 6), style.Radius(5), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.44, 0.34) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle }), style.NoShrink(true)).Children(func() {
							ui.Text(s.piMarketCategoryLabel(item.Category)).Style(style.FontSize(10), style.FontWeight(540), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
						})
					}
					if item.Installed {
						ui.Row().Style(style.Padding(1.5, 6.5), style.Gap(3.5), style.Radius(999), style.Align(style.Center), style.Background(func() style.Color { return s.pal().SuccessSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Success.Alpha(0.28) }), style.NoShrink(true)).Children(func() {
							ui.Icon(kubai.Check()).Style(style.FontSize(10), style.TextColor(func() style.Color { return s.pal().Success }), style.NoShrink(true))
							lbl := s.trPair("Installed", "已安装")
							if hasUpdate {
								lbl = fmt.Sprintf(s.trPair("Update v%s→v%s", "可更新 v%s→v%s"), strings.TrimPrefix(item.InstalledVersion, "v"), strings.TrimPrefix(item.Version, "v"))
							}
							ui.Text(lbl).Style(style.FontSize(10), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Success }), style.SingleLine(true))
						})
					}
				})

				if item.Description != "" {
					ui.Text(item.Description).Style(style.FontSize(11.5), style.LineHeight(1.42), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.MaxLines(2))
				}

				// Stats & keyword meta line
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
					if item.MonthlyDownloads > 0 {
						ui.Row().Style(style.Gap(3.5), style.Align(style.Center)).Children(func() {
							ui.Icon(kubai.Download()).Style(style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
							ui.Text(formatCompactInt(item.MonthlyDownloads)+s.trPair("/mo", "/月")).
								Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
						})
					}
					if item.Author != "" {
						ui.Text("@"+item.Author).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					}
					if item.License != "" {
						ui.Text(item.License).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					}
					if dateStr := formatShortISODate(item.UpdatedAt); dateStr != "" {
						ui.Text(dateStr).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					}
					maxKw := min(len(item.Keywords), 3)
					for i := 0; i < maxKw; i++ {
						ui.Row().Style(style.Padding(1, 5.5), style.Radius(4), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.38, 0.30) })).Children(func() {
							ui.Text(item.Keywords[i]).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
						})
					}
				})
			})

			// Right Action Strip
			ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				extLink := item.RepositoryURL
				if extLink == "" {
					extLink = item.HomepageURL
				}
				if extLink == "" {
					extLink = item.NPMURL
				}
				if extLink != "" {
					linkBtn := ui.ButtonBase().Key("ext-pi-mkt-link-"+item.Name).Label(s.trPairSig("Open package page", "打开主页")).Style(
						style.Width(26), style.Height(26), style.Radius(7), style.Align(style.Center), style.Justify(style.Center),
						style.Cursor(style.CursorPointer), glassOptionRowStyle(s.pal, nil),
					)
					linkBtn.Children(func() {
						ui.Icon(kubai.ExternalLink()).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().IconMuted }))
					}).OnClick(func() {
						openExternalURL(extLink)
					})
				}

				if item.Installed {
					if hasUpdate {
						settingsGlassButton(s.pal, "ext-pi-mkt-upd-"+item.Name, s.trPair("Update", "更新"), kubai.RefreshCw(), true, installing, false, func() {
							s.updatePiMarketplacePackage(item)
						})
					}
					settingsGlassButton(s.pal, "ext-pi-mkt-manage-"+item.Name, s.trPair("Manage", "管理"), kubai.Sliders(), false, false, false, func() {
						s.setPiPluginsSubTab(1)
						if item.InstalledKey != "" {
							if s.ext.pluginExpanded == nil {
								s.ext.pluginExpanded = map[string]bool{}
							}
							s.ext.pluginExpanded[item.InstalledKey] = true
							s.bumpExt()
						}
					})
				} else {
					btnLabel := func() string {
						_ = rx.language.Get()
						if expanded() {
							return s.trPair("Hide check", "收起检测")
						}
						return s.trPair("Check & Install", "检测并安装")
					}
					settingsGlassButton(s.pal, "ext-pi-mkt-check-"+item.Name, btnLabel, kubai.ShieldCheck(), true, checking, false, toggleExpanded)
				}
			})
		})

		// Expandable Pre-Install Compatibility Inspection Drawer (inline under this card!)
		s.animatedDisclosureBody("ext-pi-mkt-det-"+item.Name, expanded, expProg, func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(0, 16, 13, 52), style.Gap(8)).Children(func() {
				ui.Dynamic(func() {
					_ = rx.extRev.Get()
					_ = rx.language.Get()
					p := s.pal()
					if checking() {
						ui.Row().Style(style.Width(style.Fill), style.Padding(10, 12), style.Gap(8), style.Radius(10), style.Align(style.Center), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.44, 0.36) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
							ui.Icon(kubai.LoaderCircle()).Style(style.FontSize(14), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
							ui.Text(s.trPairSig(
								"Fetching package.json manifest & running Kephal compatibility check…",
								"正在拉取 package.json 清单并进行 Kephal 兼容性深度检测…",
							)).Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().TextMuted }))
						})
						return
					}
					if checkErr := s.ext.piMarketCompatErr[item.Name]; checkErr != "" {
						ui.Row().Style(style.Width(style.Fill), style.Padding(9, 12), style.Gap(8), style.Radius(10), style.Align(style.Center), style.Wrap(true), style.Background(func() style.Color { return s.pal().DangerSurface.Alpha(0.55) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Danger.Alpha(0.30) })).Children(func() {
							ui.Icon(kubai.CircleAlert()).Style(style.FontSize(13.5), style.TextColor(func() style.Color { return s.pal().Danger }), style.NoShrink(true))
							ui.Text(s.trPair("Compatibility check failed: ", "兼容性检测失败：")+checkErr).
								Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().Danger }), style.Grow(1), style.MinWidth(0))
							settingsGlassButton(s.pal, "ext-pi-mkt-recheck-"+item.Name, s.trPair("Retry", "重试"), kubai.RefreshCw(), false, false, false, func() {
								s.inspectPiMarketplacePackage(item, true)
							})
						})
					}

					var metaPtr *domain.PiCompatCheckResult
					effCompat := item.Compat
					if cached, ok := s.ext.piMarketCompatCache[item.Name]; ok {
						metaPtr = &cached
						effCompat = cached.Compat
					}
					s.piCompatReportPanel(p, "mkt-"+item.Name, effCompat, metaPtr)

					// Footer bar with install command preview, links, and explicit compatibility-aware install button
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Wrap(true)).Children(func() {
						ui.Row().Style(style.Padding(3, 8), style.Gap(5), style.Radius(6), style.Align(style.Center), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.46, 0.36) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
							ui.Icon(kubai.Terminal()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
							ui.Text(item.Source).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
						})
						if item.NPMURL != "" {
							settingsGlassButton(s.pal, "ext-pi-mkt-npm-"+item.Name, "npm", kubai.ExternalLink(), false, false, false, func() {
								openExternalURL(item.NPMURL)
							})
						}
						if item.RepositoryURL != "" {
							settingsGlassButton(s.pal, "ext-pi-mkt-repo-"+item.Name, "GitHub", kubai.ExternalLink(), false, false, false, func() {
								openExternalURL(item.RepositoryURL)
							})
						}
						ui.Spacer()

						switch {
						case item.Installed:
							ui.Row().Style(style.Padding(4, 10), style.Gap(4), style.Radius(999), style.Align(style.Center), style.Background(func() style.Color { return s.pal().SuccessSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Success.Alpha(0.28) })).Children(func() {
								ui.Icon(kubai.Check()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Success }))
								ui.Text(s.trPairSig("Installed privately", "已私有化安装")).Style(style.FontSize(11), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Success }), style.SingleLine(true))
							})
						case effCompat.HardBlocked:
							nebulaDangerButton(s.pal, "ext-pi-mkt-blocked-"+item.Name, s.trPairSig("Blocked · Incompatible", "不可安装（不兼容）"), kubai.Ban(), 28, false, true, nil)
						case effCompat.Level == domain.PiCompatIncompatible:
							nebulaDangerButton(s.pal, "ext-pi-mkt-force-"+item.Name, s.trPairSig("Install anyway (not recommended)", "仍要强制安装（不推荐）"), kubai.TriangleAlert(), 28, false, installing, func() {
								s.installPiMarketplacePackage(item)
							})
						case effCompat.Level == domain.PiCompatPartial:
							nebulaGradientButton(s.pal, "ext-pi-mkt-install-warn-"+item.Name, s.trPairSig("Install with caveats (0-intrusion)", "了解注意事项，私有安装"), kubai.Download(), 28, installing, func() {
								s.installPiMarketplacePackage(item)
							})
						default:
							nebulaGradientButton(s.pal, "ext-pi-mkt-install-"+item.Name, s.trPairSig("Install privately (0-intrusion)", "确认私有化安装（0 侵入）"), kubai.Download(), 28, installing, func() {
								s.installPiMarketplacePackage(item)
							})
						}
					})
				})
			})
		})

		if dividerBelow {
			ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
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
