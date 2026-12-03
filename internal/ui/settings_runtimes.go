package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

// Tab 1: Agent Providers — Sleek inline provider card strip inside the modal sheet
// (no jarring 3rd column) with automatic search filter when >5 agents are registered.
func (s *desktop) settingsRuntimesPage(c *ui.Context, p palette, narrow bool) {
	rt := s.settingsRuntime
	if rt == "" {
		rt = "codex"
	}

	s.settingsPageHeader(c, p, s.tr("Agent providers"),
		s.tr("Configure local Agent CLIs, installation, default permissions, models, and thinking levels."),
		func() {
			if !narrow {
				settingsGlassButton(c, p, "settings-probe-top", s.tr("Refresh status"), kubai.RefreshCw(), true, s.probing, false, func() {
					s.refreshRuntimeStatusFromSettings(rt)
				})
			}
		})

	regRTs := domain.RegisteredRuntimes()
	if len(regRTs) > 5 {
		ui.Row(c).FillWidth().Height(34).Padding(0, 10, 0, 12).Gap(7).Radius(9).AlignItems(ui.Center).
			Background(p.Surface).Border(1, p.Border).Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.TextSubtle).Shrink(0)
			glassTextInput(c.Key("settings-agent-search"), p, &s.settingsRuntimeQuery).
				Placeholder(s.tr("Search agents…")).PlaceholderColor(p.TextSubtle).
				Label(s.tr("Search agents…")).FontSize(12.5).TextColor(p.Text).FocusRing(false).
				Grow(1).MinWidth(0)
			if strings.TrimSpace(s.settingsRuntimeQuery) != "" {
				clr := ui.ButtonBase(c.Key("clear-agent-search")).Label(s.tr("Dismiss")).
					Size(20, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
				if clr.Hovered() {
					clr.Background(p.SurfaceHover)
				}
				clr.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextSubtle)
				}).OnClick(func() { s.settingsRuntimeQuery = "" })
			}
		})
	}

	query := strings.ToLower(strings.TrimSpace(s.settingsRuntimeQuery))
	var visibleRTs []domain.RuntimeDescriptor
	for _, rtDesc := range regRTs {
		itemRT := rtDesc.ID
		name := runtimeName(itemRT)
		info := s.probes[itemRT]
		if query != "" &&
			!strings.Contains(strings.ToLower(name), query) &&
			!strings.Contains(strings.ToLower(itemRT), query) &&
			!strings.Contains(strings.ToLower(info.Path), query) {
			continue
		}
		visibleRTs = append(visibleRTs, rtDesc)
	}
	reduceMotion := s.reduceMotion(c)
	stripWrap := ui.Column(c.Key("settings-provider-strip-wrap")).FillWidth()
	stripWrap.Children(func() {
		if len(visibleRTs) == 0 {
			beginGridReflow(c, stripWrap, "settings-runtimes-grid", nil, 0, 56, 8, narrow, reduceMotion, s.themeWave.active)
			ui.Text(c.Key("settings-provider-empty"), s.tr("No matching agents")).
				FontSize(12).TextColor(p.TextSubtle).Padding(12, 6).
				Transition(searchEmptyStateTransition(p, reduceMotion, s.themeWave.active))
			return
		}
		cols := len(visibleRTs)
		if narrow {
			cols = min(len(visibleRTs), 2)
		} else if cols > 5 {
			cols = 4
		}
		visibleIDs := make([]string, len(visibleRTs))
		for i, rtDesc := range visibleRTs {
			visibleIDs[i] = rtDesc.ID
		}
		reflow := beginGridReflow(c, stripWrap, "settings-runtimes-grid", visibleIDs, cols, 56, 8, narrow, reduceMotion, s.themeWave.active)

		ui.Column(c.Key("settings-provider-strip")).FillWidth().Gap(8).Children(func() {
			for rowStart := 0; rowStart < len(visibleRTs); rowStart += cols {
				rowEnd := min(rowStart+cols, len(visibleRTs))
				rowIdx := rowStart / cols
				ui.Row(c.Key(fmt.Sprintf("settings-provider-row-%d", rowIdx))).FillWidth().Gap(8).Children(func() {
					for colIdx, rtDesc := range visibleRTs[rowStart:rowEnd] {
						itemRT := rtDesc.ID
						name := runtimeName(itemRT)
						info := s.probes[itemRT]
						selected := rt == itemRT
						cfg := s.settingsDraft.ConfigFor(itemRT)
						job := s.installJobs[itemRT]

						card := ui.ButtonBase(c.Key("settings-rt-row-"+itemRT)).Label(name).
							Grow(1).Basis(0).MinWidth(0).Height(56).
							Padding(0, 11).Gap(9).Radius(11).AlignItems(ui.Center).
							Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
						reflow.apply(card, itemRT, rowIdx, colIdx)
						switch {
						case selected && p.Nebula:
							card.Background(p.AccentSurface).Border(1.5, p.Accent)
							card.Shadow(0, 4, 14, 0, p.Accent.Alpha(0.14))
						case selected:
							card.Background(p.SidebarRowSelected).Border(1.5, p.Accent)
						case card.Hovered():
							card.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
						default:
							card.Background(settingsGlassTint(p, 0.58, 0.52)).Border(1, p.Border)
						}
						card.Children(func() {
							if p.Nebula {
								agentTileBadge(c, itemRT, p.Dark, 26, selected)
							} else {
								runtimeLogo(c, itemRT, 18)
							}
							ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
								ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
									txtCol := p.TextMuted
									if selected {
										txtCol = p.Text
									} else if card.Hovered() {
										txtCol = p.Text
									}
									ui.Text(c, name).FontSize(13).FontWeight(540).TextColor(txtCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									switch {
									case job.State == app.InstallRunning:
										ui.Box(c).Size(6, 6).Radius(3).Background(p.Accent).Shrink(0)
									case info.Available && info.UpdateAvailable && info.LatestVersion != "":
										ui.Row(c).Height(16).Padding(0, 5).Gap(2).Radius(999).AlignItems(ui.Center).Shrink(0).
											Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
											ui.Icon(c, kubai.ArrowUp()).FontSize(9.5).TextColor(p.Accent)
										})
									case info.Available:
										ui.Box(c).Size(6, 6).Radius(3).Background(p.Success).Shrink(0)
									default:
										ui.Box(c).Size(6, 6).Radius(3).Background(p.TextSubtle.Alpha(0.42)).Shrink(0)
									}
								})
								var sub string
								switch {
								case job.State == app.InstallRunning:
									if job.Action == "update" {
										sub = s.tr("Updating…")
									} else {
										sub = s.tr("Installing…")
									}
								case info.Available:
									ver := shortVersionLabel(info.Version)
									meta := s.permissionModeLabel(cfg.Mode)
									if domain.RuntimeSupportsSubscriptionQuota(itemRT) {
										if info.Account != nil && info.Account.Plan != "" {
											meta = info.Account.Plan
										}
									} else if info.Account != nil && info.Account.LoggedIn {
										if lbl := s.authMethodDisplay(itemRT, info.Account.AuthMethod); lbl != "" {
											meta = lbl
										}
									}
									if ver != "" {
										sub = ver + " · " + meta
									} else {
										sub = meta
									}
								default:
									sub = s.tr("Not installed")
								}
								subCol := p.TextSubtle
								if job.State == app.InstallRunning {
									subCol = p.Accent
								}
								ui.Text(c, sub).FontSize(11).TextColor(subCol).SingleLine().Ellipsis("…")
							})
						}).OnClick(func() {
							s.settingsRuntime = itemRT
							s.settingsModelPopOpen = false
							s.installMethodMenu = false
							s.settingsErr = ""
						})
					}
					for pad := rowEnd - rowStart; pad < cols; pad++ {
						ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(56)
					}
				})
			}
		})
	})

	// Provider detail form with directional horizontal slide/fade on provider switch
	rtOrder := 0
	for i, rtDesc := range regRTs {
		if rtDesc.ID == rt {
			rtOrder = i
			break
		}
	}
	subProg, subDir, subEntered := s.settingsSubAnim.eval(c, "rt:"+rt, rtOrder, settingsSubRevealDur, reduceMotion, s.themeWave.active)
	if !subEntered.IsZero() && subEntered.After(s.settingsQuotaEntered) {
		s.settingsQuotaEntered = subEntered
	}
	detailWrap := ui.Column(c.Key("rt-editor-" + rt)).FillWidth()
	if subProg < 0.999 {
		detailWrap.Translate((1-subProg)*16*subDir, 0).Opacity(0.18 + 0.82*subProg)
	}
	detailWrap.Children(func() {
		s.settingsProviderDetail(c, p, rt, narrow)
	})
}

func shortVersionLabel(v string) string {
	if sv := agent.ExtractSemver(v); sv != "" {
		return sv
	}
	v = strings.TrimSpace(v)
	if idx := strings.IndexByte(v, ' '); idx > 0 {
		v = v[:idx]
	}
	return v
}

func (s *desktop) authMethodDisplay(rt, method string) string {
	switch strings.ToLower(strings.TrimSpace(method)) {
	case "codex_bridge":
		return s.tr("OpenAI account · Bridged via Codex")
	case "openai", "openai-codex":
		return s.tr("OpenAI account")
	case "openai_api_key":
		return s.tr("OpenAI API Key")
	case "chatgpt":
		if rt == "pi" {
			return s.tr("OpenAI account")
		}
		return s.tr("ChatGPT account")
	case "google", "oauth-personal", "oauth-business":
		return s.tr("Google account")
	case "oauth", "oauth_token", "claudeai":
		if rt == "claude" {
			return s.tr("Anthropic OAuth")
		}
		if rt == "pi" {
			return s.tr("OpenAI account")
		}
		return s.tr("OAuth account")
	case "oauth+api_key":
		return s.tr("OAuth & API Key")
	case "custom_providers":
		return s.tr("Custom model providers")
	case "auth_token":
		return s.tr("Auth Token")
	case "api_key", "apikey", "gemini-api-key":
		return s.tr("API Key")
	case "none", "unknown":
		return ""
	case "":
		switch rt {
		case "codex":
			return s.tr("ChatGPT account")
		case "agy":
			return s.tr("Google account")
		case "pi":
			return s.tr("Provider credentials")
		case "dim":
			return s.tr("DimAgent account / API")
		default:
			return s.tr("Signed in")
		}
	default:
		return method
	}
}

func (s *desktop) quotaWindowLabel(b agent.QuotaBucket) string {
	switch strings.ToLower(strings.TrimSpace(b.Label)) {
	case "5h":
		return s.tr("5-hour limit")
	case "7d", "weekly":
		return s.tr("Weekly limit")
	case "24h", "daily":
		return s.tr("Daily limit")
	default:
		if strings.TrimSpace(b.Label) != "" {
			return s.tr(b.Label)
		}
		return s.tr("Quota")
	}
}

func (s *desktop) formatQuotaReset(resetsAt int64) string {
	if resetsAt <= 0 {
		return ""
	}
	if resetsAt > 1_000_000_000_000 {
		resetsAt /= 1000
	}
	tm := time.Unix(resetsAt, 0).Local()
	now := time.Now()
	d := tm.Sub(now)
	if d <= 0 {
		return ""
	}
	zh := s.isZH()
	if d < time.Hour {
		mins := max(1, int(math.Round(d.Minutes())))
		if zh {
			return fmt.Sprintf("%d 分钟后重置", mins)
		}
		return fmt.Sprintf("Resets in %dm", mins)
	}
	sameDay := tm.Year() == now.Year() && tm.YearDay() == now.YearDay()
	if sameDay {
		if zh {
			return tm.Format("15:04") + " 重置"
		}
		return "Resets " + tm.Format("15:04")
	}
	tomorrow := now.AddDate(0, 0, 1)
	if tm.Year() == tomorrow.Year() && tm.YearDay() == tomorrow.YearDay() {
		if zh {
			return "明天 " + tm.Format("15:04") + " 重置"
		}
		return "Tomorrow " + tm.Format("15:04")
	}
	if zh {
		return tm.Format("01-02 15:04") + " 重置"
	}
	return "Resets " + tm.Format("Jan 2 15:04")
}

func (s *desktop) settingsProviderDetail(c *ui.Context, p palette, rt string, narrow bool) {
	info := s.probes[rt]
	cfg := s.settingsDraft.ConfigFor(rt)
	job := s.installJobs[rt]
	installOpts := s.installOptions[rt]
	envText := s.settingsEnvText[rt]
	parsedEnv, envErr := agent.ParseEnvLines(envText)
	_, extraErr := agent.SplitArgs(cfg.ExtraArgs)
	reduceMotion := s.reduceMotion(c)

	detailCol := ui.Column(c.Key("rt-detail-col-"+rt)).FillWidth().Padding(16, 0, 24, 0).Gap(18)
	detailCol.Children(func() {
		// 1. Hero Provider Card
		hero := ui.Column(c.Key("rt-hero-"+rt)).FillWidth().Padding(16, 18).Gap(12).Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Transition(p.Transition)
		lastJob := ui.Local(hero, "rt-last-job-"+rt, func() *app.InstallJob { return &app.InstallJob{} })
		jobVisible := job.State != "" && job.State != app.InstallIdle
		if jobVisible {
			**lastJob = job
		}
		hero.Children(func() {
			topRow := ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(14)
			if narrow {
				topRow.Column().AlignItems(ui.Stretch)
			}
			topRow.Children(func() {
				ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(13).Children(func() {
					if p.Nebula {
						agentTileBadge(c, rt, p.Dark, 40, info.Available)
					} else {
						ui.Box(c).Size(42, 42).Radius(10).Center().Shrink(0).
							Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition).Children(func() {
							runtimeLogo(c, rt, 24)
						})
					}
					ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
						ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
							ui.Text(c, runtimeName(rt)).FontSize(16.5).FontWeight(660).TextColor(p.Text).SingleLine()
							if ver := shortVersionLabel(info.Version); ver != "" {
								ui.Row(c).Height(20).Padding(0, 7).Radius(6).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Text(c, "v"+ver).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
								})
							}
							switch {
							case info.Available:
								ui.Row(c).Height(20).Padding(0, 7).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
									Background(p.SuccessSurface).Children(func() {
									ui.Box(c).Size(6, 6).Radius(3).Background(p.Success).Shrink(0)
									ui.Text(c, s.tr("Ready")).FontSize(11).FontWeight(580).TextColor(p.Success).SingleLine()
								})
							case job.State != app.InstallRunning:
								ui.Row(c).Height(20).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Text(c, s.tr("Not installed")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
								})
							}
							// Show a quiet "Up to date" badge only when upstream version was checked and matches.
							if info.Available && info.LatestVersion != "" && !info.UpdateAvailable && job.State != app.InstallRunning {
								ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Children(func() {
									ui.Icon(c, kubai.Check()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
									ui.Text(c, s.tr("Up to date")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
								})
							}
						})
						ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
							pathText := info.Path
							if pathText == "" {
								pathText = s.tr("Not detected on PATH — install directly inside Kephal or pick an executable below.")
							}
							ui.Text(c, pathText).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextSubtle).
								SingleLine().Ellipsis("…").Selectable().Grow(1).MinWidth(0)
							if info.Path != "" {
								action.CopyButton(c.Key("copy-rt-path-"+rt), info.Path, action.CopyButtonProps{Size: ltheme.Small})
							}
						})
					})
				})

				// Only show install button when missing, or Update button when a newer version is actually available.
				switch {
				case job.State == app.InstallRunning:
					cancelLbl := s.tr("Cancel install")
					if job.Action == "update" {
						cancelLbl = s.tr("Cancel update")
					}
					lobeBtn(c, p, "cancel-install-"+rt, cancelLbl, btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.X(),
						Danger:  true,
					}).OnClick(func() { s.cancelInstall(rt) })
				case !info.Available:
					s.installActionButtons(c, p, rt, installOpts, false, "")
				case info.UpdateAvailable && info.LatestVersion != "":
					s.installActionButtons(c, p, rt, installOpts, true, info.LatestVersion)
				}
			})

			s.animatedDisclosureOn(c, hero, "rt-install-job-"+rt, jobVisible, reduceMotion, func() {
				showJob := job
				if !jobVisible {
					showJob = **lastJob
				}
				if showJob.State != "" && showJob.State != app.InstallIdle {
					s.installJobPanel(c, p, rt, showJob)
				}
			})
		})

		// For Pi runtime, surface dedicated sub-tabs right below the hero card:
		// 0=Overview & config, 1=Plugin Management, 2=Plugin Marketplace.
		if rt == "pi" {
			s.ensureExtensionsInit()
			piInstalledCount := 0
			for _, pl := range s.ext.state.Plugins {
				if pl.Format == domain.PluginFormatPi || len(pl.PiNativeExtra) > 0 {
					piInstalledCount++
				}
			}
			ui.Row(c.Key("pi-rt-subtab-bar")).FillWidth().AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
				settingsGlassSegmented(c, p, "pi-rt-subtab", []string{
					s.trPair("Overview & config", "概览与配置"),
					fmt.Sprintf("%s (%d)", s.trPair("Plugins", "插件管理"), piInstalledCount),
					s.trPair("Plugin Market", "插件市场"),
				}, s.ext.piRuntimeSubTab, func(idx int) {
					s.ext.piRuntimeSubTab = idx
					s.ext.agentScopePopOpen = false
					if idx == 1 && !s.ext.loaded {
						s.loadExtensions(true)
					}
					if idx == 2 {
						s.ensurePiMarketplaceLoaded()
					}
				})
				ui.Spacer(c)
				switch s.ext.piRuntimeSubTab {
				case 1:
					ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
						settingsGlassButton(c, p, "pi-rt-install-plugin-btn", s.trPair("Install Pi plugin", "手动源安装"), kubai.Plus(), true, false, false, func() {
							s.ext.installPiPluginOpen = !s.ext.installPiPluginOpen
						})
						settingsGlassButton(c, p, "pi-rt-refresh-plugins-btn", s.tr("Refresh"), kubai.RefreshCw(), false, s.ext.loading, false, func() {
							s.loadExtensionsWithToast(true, true)
						})
					})
				case 2:
					ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
						settingsGlassButton(c, p, "pi-rt-market-custom-btn", s.trPair("Custom source", "手动源安装"), kubai.Puzzle(), false, false, false, func() {
							s.ext.piRuntimeSubTab = 1
							s.ext.installPiPluginOpen = true
						})
						settingsGlassButton(c, p, "pi-rt-market-refresh-btn", s.trPair("Refresh market", "刷新市场"), kubai.RefreshCw(), false, s.ext.piMarketLoading, false, func() {
							s.loadPiMarketplace(true, false)
						})
					})
				}
			})

			if s.ext.piRuntimeSubTab == 1 || s.ext.piRuntimeSubTab == 2 {
				subProg, subDir := s.localRevealAnim(c, detailCol, "pi-rt-sub-anim", fmt.Sprintf("pi-sub:%d", s.ext.piRuntimeSubTab), s.ext.piRuntimeSubTab, 190*time.Millisecond, reduceMotion)
				piSubStage := ui.Column(c.Key(fmt.Sprintf("pi-rt-substage-%d", s.ext.piRuntimeSubTab))).FillWidth().Gap(14)
				if subProg < 0.999 {
					piSubStage.Translate((1-subProg)*14*subDir, 0).Opacity(0.20 + 0.80*subProg)
				}
				piSubStage.Children(func() {
					if s.ext.piRuntimeSubTab == 1 {
						s.settingsPiPluginsManageSection(c, p, piSubStage, narrow)
					} else {
						s.settingsPiMarketplaceSection(c, p, piSubStage, narrow)
					}
				})
				return
			}
		}

		// 2. Account & Quota Card (smooth disclosure when CLI becomes ready or account/quota arrives)
		showAccQuota := info.Available && (info.Account != nil || info.Quota != nil || app.RuntimeSupportsNativeOAuth(rt))
		s.animatedDisclosureOn(c, detailCol, "rt-acc-quota-card-"+rt, showAccQuota, reduceMotion, func() {
			s.settingsProviderAccountQuotaCard(c, p, rt, info, narrow)
		})

		// 3. Default Behavior Card
		modeOptions := s.runtimeModeSpecs(rt)
		var activeModeSpec modeOptionSpec
		for _, opt := range modeOptions {
			if opt.mode == domain.NormalizePermissionMode(cfg.Mode) {
				activeModeSpec = opt
				break
			}
		}

		s.settingsBoxGroup(c, p, s.tr("Default behavior"), func() {
			// Row A: Default permissions
			ui.Column(c).FillWidth().Padding(14, 18).Gap(8).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				topRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center)
				if narrow {
					topRow.Column().AlignItems(ui.Stretch)
				}
				topRow.Children(func() {
					ui.Text(c, s.tr("Default permissions")).FontSize(13.5).FontWeight(580).TextColor(p.Text).Grow(1).MinWidth(0)

					ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
						Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
						for _, opt := range modeOptions {
							m := opt
							active := domain.NormalizePermissionMode(cfg.Mode) == m.mode
							pill := ui.ButtonBase(c.Key("mode-"+rt+"-"+string(m.mode))).Label(m.title).
								Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							switch {
							case active:
								pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
							case pill.Hovered():
								pill.Background(settingsGlassHoverBg(p)).Border(1, ui.Transparent)
							default:
								pill.Background(ui.Transparent).Border(1, ui.Transparent)
							}
							pill.Children(func() {
								icCol, txtCol := p.IconMuted, p.TextMuted
								if active {
									icCol, txtCol = p.Text, p.Text
								}
								ui.Icon(c, m.icon).FontSize(12.5).TextColor(icCol).Shrink(0)
								ui.Text(c, m.title).FontSize(12).FontWeight(500).TextColor(txtCol).SingleLine()
							}).OnClick(func() {
								updated := s.settingsDraft.ConfigFor(rt)
								updated.Mode = m.mode
								s.settingsDraft.Runtimes[rt] = updated
								s.settingsSaved = false
								s.settingsErr = ""
							})
						}
					})
				})
				ui.Text(c, activeModeSpec.desc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			})

			// Row B: Default model
			modelRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
			if narrow {
				modelRow.Column().AlignItems(ui.Stretch)
			}
			modelRow.Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
					ui.Text(c, s.tr("Default model")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
					ui.Text(c, s.tr("Applied when a session leaves the model blank.")).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				})
				box := ui.Column(c).Shrink(0)
				if narrow {
					box.FillWidth()
				} else {
					box.Width(240)
				}
				box.Children(func() {
					s.modelSelectorPill(
						c, p,
						"settings-model-"+rt,
						rt,
						cfg.Model,
						"",
						&s.settingsModelPopOpen,
						false,
						true,
						overlay.Bottom,
						func(chosen string) {
							updated := s.settingsDraft.ConfigFor(rt)
							updated.Model = chosen
							s.settingsDraft.Runtimes[rt] = updated
							s.settingsSaved = false
						},
					)
				})
			})

			// Row B2: Speed Tier (Codex & Pi ChatGPT/Codex models)
			if domain.RuntimeSupportsSpeed(rt) {
				speedSpecs := s.serviceTiersForModel(rt, cfg.Model)
				if len(speedSpecs) == 0 {
					speedSpecs = s.codexSpeedSpecs()
				}
				effTier := s.resolvedServiceTier(rt, cfg.Model, cfg.ServiceTier)
				if effTier == domain.TierStandard && cfg.ServiceTier != domain.TierDefault {
					effTier = domain.NormalizeServiceTier(cfg.ServiceTier)
				}
				var activeSpeed speedTierSpec
				for _, sp := range speedSpecs {
					if sp.tier == effTier {
						activeSpeed = sp
						break
					}
				}
				speedRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
				if narrow {
					speedRow.Column().AlignItems(ui.Stretch)
				}
				speedRow.Children(func() {
					ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
						ui.Text(c, s.tr("Speed tier")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
						ui.Text(c, activeSpeed.desc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
					})
					ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
						Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
						for _, sp := range speedSpecs {
							opt := sp
							active := effTier == opt.tier
							optBg, optBorder, optFg, optIcon := speedTierColors(p, opt.tier)
							pill := ui.ButtonBase(c.Key("speed-"+rt+"-"+string(opt.tier))).Label(opt.label).
								Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							switch {
							case active && opt.tier != domain.TierStandard:
								pill.Background(optBg).Border(1, optBorder)
							case active:
								pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
							case pill.Hovered():
								pill.Background(settingsGlassHoverBg(p)).Border(1, ui.Transparent)
							default:
								pill.Background(ui.Transparent).Border(1, ui.Transparent)
							}
							pill.Children(func() {
								icCol, txtCol := p.IconMuted, p.TextMuted
								if active && opt.tier != domain.TierStandard {
									icCol, txtCol = optFg, optFg
								} else if active {
									icCol, txtCol = p.Text, p.Text
								} else if opt.tier != domain.TierStandard {
									icCol = optFg.Alpha(0.75)
								}
								ui.Icon(c, optIcon).FontSize(12.5).TextColor(icCol).Shrink(0)
								ui.Text(c, opt.label).FontSize(12).FontWeight(500).TextColor(txtCol).SingleLine()
							}).OnClick(func() {
								updated := s.settingsDraft.ConfigFor(rt)
								updated.ServiceTier = opt.tier
								s.settingsDraft.Runtimes[rt] = updated
								s.settingsSaved = false
								s.settingsErr = ""
							})
						}
					})
				})
			}

			// Row C: Default Thinking Level (or AGY Orchestrator Planner & Executor rows) with smooth mode reveal
			isOrch := s.isAGYOrchestrator(rt, cfg.Model)
			orchHost := ui.Column(c.Key("rt-effort-orch-host-" + rt)).FillWidth()
			orchKey := "effort"
			orchOrder := 0
			if isOrch {
				orchKey = "orch"
				orchOrder = 1
			}
			orchProg, orchDir := s.localRevealAnim(c, orchHost, "rt-effort-orch-anim", orchKey, orchOrder, 200*time.Millisecond, reduceMotion)
			orchHost.Children(func() {
				stage := ui.Column(c.Key("rt-effort-orch-stage-" + rt + "-" + orchKey)).FillWidth()
				if orchProg < 0.999 {
					stage.Translate(0, (1-orchProg)*8*orchDir).Opacity(0.20 + 0.80*orchProg)
				}
				stage.Children(func() {
					if isOrch {
						s.settingsOrchestratorRows(c, p, rt, cfg, narrow)
					} else {
						effortLevels := s.effortsForModel(rt, cfg.Model)
						activeEffort := effortLevels[effortIndex(effortLevels, cfg.Effort)]
						effortDesc := s.effortDescription(activeEffort)
						if activeEffort == domain.EffortDefault {
							if def := s.defaultEffortForModel(rt, cfg.Model); def != domain.EffortDefault {
								effortDesc += " (" + s.effortLabel(def) + ")"
							}
						}
						ui.Column(c).FillWidth().Padding(14, 18).Gap(8).Children(func() {
							effTop := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center)
							if narrow {
								effTop.Column().AlignItems(ui.Stretch)
							}
							effTop.Children(func() {
								ui.Text(c, s.tr("Thinking level")).FontSize(13.5).FontWeight(580).TextColor(p.Text).Grow(1).MinWidth(0)

								ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
									Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
									for _, lvl := range effortLevels {
										stepLvl := lvl
										active := activeEffort == stepLvl
										lbl := s.effortLabel(stepLvl)
										pill := ui.ButtonBase(c.Key("settings-effort-"+rt+"-"+string(stepLvl))).Label(lbl).
											Height(28).Padding(0, 9).Radius(7).AlignItems(ui.Center).Shrink(0).
											Cursor(ui.CursorPointer).Transition(p.Transition)
										switch {
										case active && stepLvl == domain.EffortUltra:
											uc := ultraAccentColor(p.Dark)
											pill.Background(uc.Alpha(0.14)).Border(1, uc.Alpha(0.38))
										case active:
											pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
										case pill.Hovered():
											pill.Background(p.SurfaceHover).Border(1, ui.Transparent)
										default:
											pill.Background(ui.Transparent).Border(1, ui.Transparent)
										}
										pill.Children(func() {
											txtCol := p.TextMuted
											if active {
												txtCol = p.Text
												if stepLvl == domain.EffortUltra {
													txtCol = ultraAccentColor(p.Dark)
												}
											}
											ui.Text(c, lbl).FontSize(12).FontWeight(500).TextColor(txtCol).SingleLine()
										}).OnClick(func() {
											updated := s.settingsDraft.ConfigFor(rt)
											updated.Effort = stepLvl
											s.settingsDraft.Runtimes[rt] = updated
											s.settingsSaved = false
										})
									}
								})
							})
							ui.Text(c, effortDesc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
						})
					}
				})
			})
		})

		// 4. Runtime & CLI Card
		s.settingsBoxGroup(c, p, s.tr("Runtime"), func() {
			// Executable Path
			ui.Column(c).FillWidth().Padding(14, 18).Gap(8).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Text(c, s.tr("Executable path")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
				exeVal := cfg.Executable
				exePlaceholder := s.tr("Auto-detect from PATH") + " (" + rt + ")"
				if info.Path != "" {
					exePlaceholder = s.tr("Auto-detected") + ": " + info.Path
				}
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Column(c).Grow(1).MinWidth(0).Children(func() {
						in := glassFieldInput(c.Key("exe-"+rt), p, &exeVal, field.InputProps{
							Placeholder: exePlaceholder,
							Variant:     field.InputOutlined,
							Size:        ltheme.Small,
						}).Font(p.CodeFont).FontSize(12).Label(s.tr("Executable path"))
						if in.Changed() {
							updated := s.settingsDraft.ConfigFor(rt)
							updated.Executable = exeVal
							s.settingsDraft.Runtimes[rt] = updated
							s.settingsSaved = false
						}
					})
					lobeBtn(c, p, "browse-exe-"+rt, s.tr("Browse…"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.FolderOpen(),
					}).OnClick(func() { s.pickExecutable(rt) })
					if strings.TrimSpace(exeVal) != "" {
						lobeBtn(c, p, "clear-exe-"+rt, "", btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.RotateCcw(),
						}).OnClick(func() {
							updated := s.settingsDraft.ConfigFor(rt)
							updated.Executable = ""
							s.settingsDraft.Runtimes[rt] = updated
							s.settingsSaved = false
						})
					}
				})
			})

			// Extra CLI Arguments
			extraVal := cfg.ExtraArgs
			extraRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
			if narrow {
				extraRow.Column().AlignItems(ui.Stretch)
			}
			extraRow.Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
					ui.Text(c, s.tr("Extra CLI arguments")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
					if extraErr != nil {
						ui.Text(c, extraErr.Error()).FontSize(12).TextColor(p.Danger)
					} else {
						ui.Text(c, s.tr("Parsed safely into argv tokens without a shell.")).FontSize(12).TextColor(p.TextMuted)
					}
				})
				inWrap := ui.Column(c).Shrink(0)
				if narrow {
					inWrap.FillWidth()
				} else {
					inWrap.Width(260)
				}
				inWrap.Children(func() {
					in := glassFieldInput(c.Key("extra-"+rt), p, &extraVal, field.InputProps{
						Placeholder: runtimeExtraArgsPlaceholder(rt),
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
						Invalid:     extraErr != nil,
					}).Font(p.CodeFont).FontSize(12).Label(s.tr("Extra CLI arguments"))
					if in.Changed() {
						updated := s.settingsDraft.ConfigFor(rt)
						updated.ExtraArgs = extraVal
						s.settingsDraft.Runtimes[rt] = updated
						s.settingsSaved = false
					}
				})
			})

			// Custom Environment Variables (smooth rotating chevron + height/opacity/Y-glide disclosure)
			envOpen := s.settingsEnvOpen || strings.TrimSpace(envText) != "" || envErr != nil
			envRoot := ui.Column(c.Key("rt-env-root-"+rt)).FillWidth().Padding(10, 18, 12, 18).Gap(0)
			envProg := s.animatedDisclosureProgress(envRoot, "rt-env-fold-"+rt, envOpen, reduceMotion)
			envRoot.Children(func() {
				hdr := ui.ButtonBase(c.Key("toggle-env-" + rt)).Label(s.tr("Custom environment variables")).
					Expanded(envOpen).FillWidth().Height(30).Gap(7).Justify(ui.Start).AlignItems(ui.Center).
					Cursor(ui.CursorPointer)
				hdr.Children(func() {
					ui.Icon(c, kubai.ChevronRight()).FontSize(14).TextColor(p.IconMuted).Shrink(0).Rotate(90 * envProg)
					ui.Text(c, s.tr("Custom environment variables")).FontSize(13.5).FontWeight(580).TextColor(p.Text).Grow(1)
					if len(parsedEnv) > 0 {
						ui.Text(c, fmt.Sprintf("%d", len(parsedEnv))).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(12).TextColor(p.Accent).SingleLine()
					} else {
						ui.Text(c, s.tr("Optional")).FontSize(12).TextColor(p.TextSubtle).SingleLine()
					}
				}).OnClick(func() { s.settingsEnvOpen = !envOpen })

				s.animatedDisclosureBody(c, envRoot, "rt-env-body-"+rt, envOpen, envProg, func() {
					ui.Column(c).FillWidth().Padding(10, 0, 0, 21).Gap(6).Children(func() {
						envBuf := s.settingsEnvText[rt]
						ta := glassFieldTextArea(c.Key("env-"+rt), p, &envBuf, field.TextAreaProps{
							Placeholder: runtimeEnvPlaceholder(rt),
							Variant:     field.InputOutlined,
							MinRows:     2,
							MaxRows:     4,
							Invalid:     envErr != nil,
						}).Font(p.CodeFont).FontSize(12).Label(s.tr("Custom environment variables"))
						if ta.Changed() {
							s.settingsEnvText[rt] = envBuf
							s.settingsSaved = false
						}
						if envErr != nil {
							ui.Text(c, envErr.Error()).FontSize(12).TextColor(p.Danger)
						} else {
							ui.Text(c, s.tr("One KEY=VALUE per line (lines starting with # are ignored).")).FontSize(12).TextColor(p.TextSubtle)
						}
					})
				})
			})
		})
	})
}

func (s *desktop) settingsProviderAccountQuotaCard(c *ui.Context, p palette, rt string, info agent.Info, narrow bool) {
	acc := info.Account
	quota := info.Quota
	hasBuckets := quota != nil && len(quota.Buckets) > 0
	hasQuotaNote := quota != nil && quota.Note != ""
	probingRT := s.isProbingRuntime(rt)
	reduceMotion := s.reduceMotion(c)
	if acc == nil && hasBuckets {
		// Defensive fallback: if live quota buckets are available while account/read timed out,
		// still render an account header row instead of showing orphan quota bars.
		acc = &agent.AccountInfo{LoggedIn: true}
	}
	if acc == nil && app.RuntimeSupportsNativeOAuth(rt) {
		acc = &agent.AccountInfo{LoggedIn: false}
	}
	officialLoggedIn := s.isLoginAccountConnected(rt)
	hasAuthBanner := s.authJobs != nil && s.authJobs[rt].State != "" && s.authJobs[rt].State != app.AuthIdle
	hasResetCredits := quota != nil && quota.ResetCredits > 0
	showCodexReset := rt == "codex" && (hasResetCredits || s.codexQuotaReset.request.MatchesAccount(acc))
	showTokenNote := acc != nil && acc.LoggedIn && !hasBuckets && (acc.Endpoint != "" || acc.AuthMethod == "auth_token" || acc.AuthMethod == "api_key" || acc.AuthMethod == "openai_api_key")
	manualQuotaCap := domain.RuntimeSupportsManualQuotaRefresh(rt)
	showManualQuota := manualQuotaCap && acc != nil && acc.LoggedIn && !isNonSubscriptionAuthMethod(acc.AuthMethod)
	_, hasRTCap := domain.RuntimeCustomProviderCap(rt)
	hasBridgedCodexModels := false
	if domain.RuntimeSupportsCodexSync(rt) && s.runtimeSettings.IsCodexPiBridgeEnabled() {
		for _, m := range info.Models {
			if s.isBridgedCodexModel(rt, m) {
				hasBridgedCodexModels = true
				break
			}
		}
	}
	codexSyncActive := domain.RuntimeSupportsCodexSync(rt) && s.runtimeSettings.IsCodexPiBridgeEnabled() &&
		(hasBridgedCodexModels || (acc != nil && acc.LoggedIn && (acc.AuthMethod == "codex_bridge" || acc.AuthMethod == "openai" || acc.AuthMethod == "openai_api_key")))
	hasCustomSources := false
	if hasRTCap {
		if codexSyncActive {
			hasCustomSources = true
		} else if acc != nil && acc.LoggedIn {
			for _, prov := range s.runtimeSettings.ModelProviders {
				if !domain.IsUnsupportedProviderAPI(prov.API) && len(prov.Clone().EnabledModelsForRuntime(rt)) > 0 {
					hasCustomSources = true
					break
				}
			}
		}
	}
	showActiveSources := hasCustomSources

	s.settingsBoxGroup(c, p, s.tr("Account & quota"), func() {
		cardHost := ui.Column(c.Key("rt-acc-quota-host-" + rt)).FillWidth()
		enterAt, revProg := s.trackQuotaReveal(c, cardHost, "rt-quota-rev-"+rt, hasBuckets, probingRT, reduceMotion, s.settingsQuotaEntered)
		cardHost.Children(func() {
			// Top row: Logged-in account identity + credits/resets chips
			if acc != nil {
				accRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(12).AlignItems(ui.Center)
				if hasBuckets || hasQuotaNote || showTokenNote || showActiveSources || showManualQuota || probingRT || hasAuthBanner {
					accRow.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
				}
				if narrow {
					accRow.Column().AlignItems(ui.Stretch)
				}
				accRow.Children(func() {
					ui.Row(c).Grow(1).MinWidth(0).Gap(11).AlignItems(ui.Center).Children(func() {
						tileBg, tileBd, tileFg, ic := p.SuccessSurface, p.Success.Alpha(0.24), p.Success, kubai.UserCheck()
						if !acc.LoggedIn {
							tileBg, tileBd, tileFg, ic = p.WarningSurface, p.Warning.Alpha(0.24), p.Warning, kubai.UserX()
						}
						ui.Box(c).Size(32, 32).Radius(8).Center().Shrink(0).
							Background(tileBg).Border(1, tileBd).Children(func() {
							if rt == "pi" && acc.LoggedIn && (acc.AuthMethod == "codex_bridge" || acc.AuthMethod == "openai" || acc.AuthMethod == "openai_api_key") {
								runtimeLogoTinted(c, "openai", 16, tileFg)
							} else {
								ui.Icon(c, ic).FontSize(15).TextColor(tileFg)
							}
						})
						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
								primary := s.formatAccountPrimaryLabel(rt, acc)
								ui.Text(c, primary).FontSize(13.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…")
								planBadge := ""
								if domain.RuntimeSupportsSubscriptionQuota(rt) {
									planBadge = strings.TrimSpace(acc.Plan)
								}
								if planBadge != "" {
									ui.Row(c).Height(19).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
										Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
										ui.Text(c, planBadge).FontSize(11).FontWeight(620).TextColor(p.Accent).SingleLine()
									})
								}
								if rt == "pi" && acc.LoggedIn && acc.AuthMethod == "codex_bridge" {
									ui.Row(c).Height(19).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
										Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.28)).Children(func() {
										ui.Icon(c, kubai.Link2()).FontSize(10).TextColor(p.Success).Shrink(0)
										ui.Text(c, s.tr("Codex Bridge")).FontSize(10.5).FontWeight(600).TextColor(p.Success).SingleLine()
									})
								}
								if acc.Workspace != "" && !strings.EqualFold(acc.Workspace, primary) {
									ui.Row(c).Height(19).Padding(0, 7).Radius(6).AlignItems(ui.Center).Shrink(0).
										Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
										ui.Text(c, acc.Workspace).FontSize(11).TextColor(p.TextMuted).SingleLine()
									})
								}
							})
							var subParts []string
							if !acc.LoggedIn {
								subParts = append(subParts, s.nativeOAuthSignInHint(rt))
							} else {
								if acc.Email != "" || acc.Workspace != "" {
									if m := s.authMethodDisplay(rt, acc.AuthMethod); m != "" {
										subParts = append(subParts, m)
									}
								}
								if acc.Endpoint != "" {
									subParts = append(subParts, acc.Endpoint)
								}
								if len(subParts) == 0 {
									subParts = append(subParts, s.tr("Signed in via local CLI credentials."))
								}
							}
							ui.Text(c, strings.Join(subParts, " · ")).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
						})
					})

					if app.RuntimeSupportsNativeOAuth(rt) {
						s.renderNativeOAuthActionButtons(c, p, "rt-oauth-"+rt, rt, officialLoggedIn, info.Available)
					}

					if domain.IsCustomProviderEligibleRuntime(rt) {
						settingsGlassButton(c, p, "rt-open-mp-"+rt, s.tr("Model Providers"), kubai.Layers(), true, false, false, func() {
							s.openSettings(10, "")
						})
					}

					if (quota != nil && (quota.Unlimited || quota.Credits != "")) || hasResetCredits || showCodexReset || (showManualQuota && hasBuckets) {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							if quota != nil && quota.Unlimited {
								ui.Row(c).Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
									Background(p.SuccessSurface).Children(func() {
									ui.Icon(c, kubai.Sparkles()).FontSize(12).TextColor(p.Success).Shrink(0)
									ui.Text(c, s.tr("Unlimited")).FontSize(11.5).FontWeight(580).TextColor(p.Success).SingleLine()
								})
							} else if quota != nil && quota.Credits != "" {
								ui.Row(c).Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Icon(c, kubai.Coins()).FontSize(12).TextColor(p.Accent).Shrink(0)
									ui.Text(c, s.tr("Credits")).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
									ui.Text(c, quota.Credits).Font(p.CodeFont).FontFeatures("tnum").FontSize(12).FontWeight(640).TextColor(p.Text).SingleLine()
								})
							}
							if showCodexReset {
								s.codexQuotaResetButton(c, p, acc, quota)
							} else if hasResetCredits {
								ui.Row(c).Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Icon(c, kubai.RotateCcw()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
									ui.Text(c, fmt.Sprintf("%s ×%d", s.tr("Quota resets"), quota.ResetCredits)).
										Font(p.CodeFont).FontFeatures("tnum").FontSize(11.5).TextColor(p.TextMuted).SingleLine()
								})
							}
							if showManualQuota && hasBuckets {
								refLbl := s.tr("Refresh quota")
								if probingRT {
									refLbl = s.queryingShortLabel()
								}
								settingsGlassButton(c, p, "settings-refresh-quota-"+rt, refLbl, kubai.RefreshCw(), true, probingRT, false, func() {
									s.probeManualQuota(rt)
								})
							}
						})
					}
				})
			}

			// Live native OAuth login/logout progress & browser link strip
			s.renderNativeOAuthJobBanner(c, p, "rt-oauth-banner-"+rt, rt)

			// Smooth querying shimmer strip while probing this runtime's quota
			s.quotaQueryShimmerBarOn(c, cardHost, p, "rt-quota-shimmer-"+rt, probingRT, reduceMotion, 0, 0)

			// Active credential & custom model source summary strip for eligible runtimes
			if showActiveSources {
				ui.Row(c).FillWidth().Padding(10, 18).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
					ui.Text(c, s.tr("Active sources")).FontSize(11.5).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
					if codexSyncActive {
						codexCount := 0
						for _, m := range info.Models {
							if strings.HasPrefix(strings.ToLower(m.ID), "openai-codex/") || strings.HasPrefix(strings.ToLower(m.ID), "openai/") {
								codexCount++
							}
						}
						lbl := "OpenAI (Codex)"
						if codexCount > 0 {
							lbl = fmt.Sprintf("OpenAI (Codex) · "+s.tr("%d models"), codexCount)
						}
						ui.Row(c).Height(22).Padding(0, 8).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
							Background(settingsGlassTint(p, 0.52, 0.44)).Border(1, p.Border).Children(func() {
							runtimeLogoTinted(c, "openai", 11, p.Text)
							ui.Text(c, lbl).FontSize(11).FontWeight(540).TextColor(p.Text).SingleLine()
						})
					}
					for _, prov := range s.runtimeSettings.ModelProviders {
						if domain.IsUnsupportedProviderAPI(prov.API) {
							continue
						}
						enabled := prov.Clone().EnabledModelsForRuntime(rt)
						if len(enabled) == 0 {
							continue
						}
						ui.Row(c).Height(22).Padding(0, 8).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
							Background(settingsGlassTint(p, 0.52, 0.44)).Border(1, p.Border).Children(func() {
							brandMark(c, aiBrandSlug(prov.ID), 11)
							ui.Text(c, fmt.Sprintf("%s · "+s.tr("%d models"), prov.Name, len(enabled))).
								FontSize(11).FontWeight(540).TextColor(p.Text).SingleLine()
						})
					}
				})
			}

			s.animatedDisclosureOn(c, cardHost, "rt-quota-note-"+rt, hasQuotaNote, reduceMotion, func() {
				if quota == nil {
					return
				}
				note := s.tr(quota.Note)
				if hasBuckets {
					note += " · " + s.tr("Last fetched quota")
				}
				ui.Row(c).FillWidth().Padding(10, 18).Children(func() {
					ui.Text(c, note).FontSize(12).TextColor(p.Warning)
				})
			})

			// Quota Buckets grouped cleanly by model family / bucket group (smooth reveal on arrival)
			s.animatedDisclosureOn(c, cardHost, "rt-quota-buckets-"+rt, hasBuckets, reduceMotion, func() {
				if quota == nil || len(quota.Buckets) == 0 {
					return
				}
				type bucketGroup struct {
					name    string
					buckets []agent.QuotaBucket
				}
				var groups []bucketGroup
				groupIdx := map[string]int{}
				for _, b := range quota.Buckets {
					gName := strings.TrimSpace(b.Group)
					idx, ok := groupIdx[gName]
					if !ok {
						idx = len(groups)
						groupIdx[gName] = idx
						groups = append(groups, bucketGroup{name: gName})
					}
					groups[idx].buckets = append(groups[idx].buckets, b)
				}
				showGroupHeaders := len(groups) > 1

				bucketsCol := ui.Column(c.Key("rt-quota-buckets-inner-"+rt)).FillWidth().Padding(14, 18, 16, 18).Gap(14)
				if revProg < 0.999 {
					bucketsCol.Opacity(0.18+0.82*revProg).Translate(0, (1-revProg)*8)
				}
				bucketsCol.Children(func() {
					tileSeq := 0
					for gi, grp := range groups {
						ui.Column(c.Key(fmt.Sprintf("quota-grp-%s-%d", rt, gi))).FillWidth().Gap(8).Children(func() {
							if showGroupHeaders && grp.name != "" {
								ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
									ui.Icon(c, kubai.Layers()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
									ui.Text(c, s.tr(grp.name)).FontSize(12).FontWeight(600).TextColor(p.TextMuted).SingleLine()
								})
							}
							// Render buckets in rows of 2 on desktop, stacked on narrow viewports
							perRow := 2
							if narrow || len(grp.buckets) == 1 {
								perRow = 1
							}
							for start := 0; start < len(grp.buckets); start += perRow {
								end := min(start+perRow, len(grp.buckets))
								ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
									for bi := start; bi < end; bi++ {
										s.quotaBucketTile(c, p, fmt.Sprintf("qb-%s-%d-%d", rt, gi, bi), grp.buckets[bi], tileSeq, enterAt)
										tileSeq++
									}
								})
							}
						})
					}
				})
			})

			if showTokenNote {
				ui.Row(c).FillWidth().Padding(11, 18).Gap(7).AlignItems(ui.Center).Children(func() {
					ui.Icon(c, kubai.Info()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, s.tr("No fixed quota window reported for custom endpoint / token auth.")).
						FontSize(12).TextColor(p.TextSubtle).Grow(1).MinWidth(0)
				})
			} else if showManualQuota {
				s.animatedDisclosureOn(c, cardHost, "rt-manual-empty-"+rt, !hasBuckets, reduceMotion, func() {
					row := ui.Row(c).FillWidth().Padding(12, 18).Gap(10).AlignItems(ui.Center)
					if narrow {
						row.Column().AlignItems(ui.Stretch)
					}
					row.Children(func() {
						ui.Row(c).Grow(1).MinWidth(0).Gap(8).AlignItems(ui.Center).Children(func() {
							icCol := p.TextSubtle
							if probingRT {
								icCol = p.Accent
							}
							s.quotaSpinnerIcon(c, cardHost, "rt-manual-prompt-spin-"+rt, 13, icCol, probingRT, kubai.Gauge(), reduceMotion)
							promptTxt := s.tr("Quota syncs on startup and randomly as tasks progress.")
							txtCol := p.TextMuted
							if probingRT {
								promptTxt = s.queryingQuotaLabel()
								txtCol = p.Accent
							}
							ui.Text(c, promptTxt).FontSize(12).TextColor(txtCol).Grow(1).MinWidth(0)
						})
						chkLbl := s.tr("Check quota")
						if probingRT {
							chkLbl = s.queryingShortLabel()
						}
						settingsGlassButton(c, p, "settings-check-quota-"+rt, chkLbl, kubai.RefreshCw(), true, probingRT, false, func() {
							s.probeManualQuota(rt)
						})
					})
				})
			} else {
				// Smooth querying status row while fetching initial quota for auto-polled providers
				s.animatedDisclosureOn(c, cardHost, "rt-other-probing-"+rt, !hasBuckets && probingRT, reduceMotion, func() {
					ui.Row(c).FillWidth().Padding(12, 18).Gap(8).AlignItems(ui.Center).Children(func() {
						s.quotaSpinnerIcon(c, cardHost, "rt-other-probe-spin-"+rt, 13, p.Accent, true, kubai.Gauge(), reduceMotion)
						ui.Text(c, s.queryingQuotaLabel()).FontSize(12).TextColor(p.Accent).Grow(1).MinWidth(0)
					})
				})
			}
		})
	})
}

func (s *desktop) quotaBucketTile(c *ui.Context, p palette, key string, b agent.QuotaBucket, seq int, enterAt time.Time) {
	used := b.UsedPercent
	if used < 0 {
		used = 0
	}
	if used > 100 {
		used = 100
	}
	rem := 100.0 - used
	remInt := int(math.Round(rem))
	usedInt := int(math.Round(used))

	barCol := p.Success
	if rem < 10 {
		barCol = p.Danger
	} else if rem < 30 {
		barCol = p.Warning
	}
	reduceMotion := s.reduceMotion(c) || s.themeWave.active
	if reduceMotion {
		enterAt = time.Time{}
	}
	stagger := time.Duration(seq) * 55 * time.Millisecond

	ui.Column(c.Key(key)).Grow(1).MinWidth(0).Padding(11, 13).Gap(8).Radius(10).
		Background(settingsGlassTint(p, 0.42, 0.34)).Border(1, p.BorderSubtle).Transition(p.Transition).Children(func() {
		// Top row: window title + remaining percentage
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			ui.Text(c, s.quotaWindowLabel(b)).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
			remText := fmt.Sprintf("%s %d%%", s.tr("Remaining"), remInt)
			if remInt <= 0 {
				remText = s.tr("Credits depleted")
			}
			ui.Text(c, remText).Font(p.CodeFont).FontFeatures("tnum").FontSize(12).FontWeight(640).TextColor(barCol).SingleLine().Shrink(0)
		})

		// Fluid animated remaining-capacity progress bar (smooth sweep on tab/agent switch + live value updates, 0 FPS at rest)
		animatedFluidFuelBar(c, key+"-bar", 6, float32(rem), enterAt, stagger, barCol, p.TextSubtle.Alpha(0.16), reduceMotion)

		// Bottom metadata: used % + reset time
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			usedLbl := fmt.Sprintf("%d%% used", usedInt)
			if s.isZH() {
				usedLbl = fmt.Sprintf("已使用 %d%%", usedInt)
			}
			ui.Text(c, usedLbl).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			if resetStr := s.formatQuotaReset(b.ResetsAt); resetStr != "" {
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Icon(c, kubai.Clock()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, resetStr).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted).SingleLine()
				})
			}
		})
	})
}

func (s *desktop) installMethodLabel(method string) string {
	switch strings.ToLower(strings.TrimSpace(method)) {
	case "official":
		return s.tr("Official installer")
	case "winget":
		return "WinGet"
	case "brew":
		return "Homebrew"
	case "npm":
		return "npm"
	default:
		return method
	}
}

func (s *desktop) installActionButtons(c *ui.Context, p palette, rt string, opts []app.InstallOption, installed bool, latestVer string) {
	label := s.tr("Install now")
	icon := kubai.Download()
	variant := action.Primary
	if installed {
		label = s.tr("Update")
		if latestVer != "" {
			label = s.tr("Update to") + " v" + latestVer
		}
		icon = kubai.ArrowUpCircle()
		variant = action.Primary
	}
	ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
		lobeBtn(c, p, "install-btn-"+rt, label, btnOpts{
			Variant:  variant,
			Size:     ltheme.Small,
			Icon:     icon,
			Disabled: !s.connected,
		}).OnClick(func() { s.startInstallAction(rt, "", installed) })

		if len(opts) > 1 {
			menuItems := make([]overlay.MenuItem, 0, len(opts))
			for _, o := range opts {
				lbl := s.installMethodLabel(o.ID)
				if o.Recommended {
					lbl += " (" + s.tr("Recommended") + ")"
				}
				if !o.Available {
					lbl += " · " + s.tr("Unavailable")
				}
				menuItems = append(menuItems, overlay.MenuItem{
					Key:      o.ID,
					Label:    lbl,
					Icon:     kubai.Download(),
					Disabled: !o.Available,
				})
			}
			chosen := liquidDropdownMenu(c, "install-method-menu-"+rt, &s.installMethodMenu, func() []overlay.MenuItem { return menuItems }, p, s.themeWave.active, func(trigger ui.Element) {
				trigger.Size(28, 28).Radius(7).Center().Shrink(0).Disabled(!s.connected).
					Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
				if trigger.Hovered() || s.installMethodMenu {
					trigger.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
				}
				trigger.Children(func() {
					ui.Icon(c, kubai.ChevronDown()).FontSize(13).TextColor(p.TextMuted)
				})
			})
			if chosen != "" {
				s.startInstallAction(rt, chosen, installed)
			}
		}
	})
}

func (s *desktop) installJobPanel(c *ui.Context, p palette, rt string, job app.InstallJob) {
	isUpdate := job.Action == "update"
	bg, border, iconColor := p.AccentSurface.Alpha(0.6), p.Accent.Alpha(0.28), p.Accent
	verbRunning := s.tr("Installing")
	verbOK := s.tr("installed successfully")
	verbFail := s.tr("installation failed")
	verbCancel := s.tr("installation cancelled")
	if isUpdate {
		verbRunning = s.tr("Updating")
		verbOK = s.tr("updated successfully")
		verbFail = s.tr("update failed")
		verbCancel = s.tr("update cancelled")
	}
	headline := fmt.Sprintf("%s %s…", verbRunning, runtimeName(rt))
	if job.Method != "" {
		headline = fmt.Sprintf("%s %s (%s)…", verbRunning, runtimeName(rt), s.installMethodLabel(job.Method))
	}
	switch job.State {
	case app.InstallSucceeded:
		bg, border, iconColor = p.SuccessSurface, p.Success.Alpha(0.32), p.Success
		headline = fmt.Sprintf("%s %s", runtimeName(rt), verbOK)
		if job.Version != "" {
			headline += " · " + job.Version
		}
	case app.InstallFailed:
		bg, border, iconColor = p.DangerSurface.Alpha(0.65), p.Danger.Alpha(0.32), p.Danger
		headline = fmt.Sprintf("%s %s", runtimeName(rt), verbFail)
	case app.InstallCancelled:
		bg, border, iconColor = p.WarningSurface, p.Warning.Alpha(0.32), p.Warning
		headline = fmt.Sprintf("%s %s", runtimeName(rt), verbCancel)
	}

	ui.Column(c.Key("install-panel-"+rt)).FillWidth().Padding(10, 12).Gap(8).Radius(8).
		Background(bg).Border(1, border).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			switch job.State {
			case app.InstallRunning:
				feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
			case app.InstallSucceeded:
				ui.Icon(c, kubai.CircleCheck()).FontSize(15).TextColor(iconColor).Shrink(0)
			case app.InstallFailed:
				ui.Icon(c, kubai.TriangleAlert()).FontSize(15).TextColor(iconColor).Shrink(0)
			default:
				ui.Icon(c, kubai.Info()).FontSize(15).TextColor(iconColor).Shrink(0)
			}
			ui.Text(c, headline).FontSize(12.5).FontWeight(560).TextColor(p.Text).Grow(1).MinWidth(0)

			if job.State == app.InstallFailed || job.State == app.InstallCancelled {
				lobeBtn(c, p, "retry-install-"+rt, s.tr("Retry"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.RefreshCw(),
				}).OnClick(func() { s.startInstallAction(rt, job.Method, isUpdate) })
			}
			if job.State != app.InstallRunning {
				dismiss := ui.ButtonBase(c.Key("dismiss-install-"+rt)).Label(s.tr("Dismiss")).
					Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
				if dismiss.Hovered() {
					dismiss.Background(p.SurfaceHover)
				}
				dismiss.Children(func() { ui.Icon(c, kubai.X()).FontSize(12).TextColor(p.TextMuted) }).
					OnClick(func() { s.dismissInstallJob(rt) })
			}
		})

		if job.State == app.InstallFailed && job.Message != "" {
			ui.Text(c, job.Message).FontSize(11.5).TextColor(p.TextMuted).Selectable()
		}
		if job.State == app.InstallSucceeded && job.BinaryPath != "" {
			ui.Text(c, job.BinaryPath).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Selectable()
		}
		if strings.TrimSpace(job.Output) != "" && (job.State == app.InstallRunning || job.State == app.InstallFailed) {
			ui.Scroll(c.Key("install-log-" + rt)).MaxHeight(120).FillWidth().Radius(6).
				Background(p.CodeBg).ScrollbarInsets(2, 0, 2, 0).Children(func() {
				ui.Column(c).FillWidth().Padding(8, scrollbarGutter, 8, 10).Children(func() {
					ui.Text(c, strings.TrimSpace(job.Output)).Font(p.CodeFont).FontSize(11).LineHeight(1.45).
						TextColor(p.TextMuted).Selectable()
				})
			})
		}
	})
}

func (s *desktop) settingsRuntimesFooter(c *ui.Context, p palette, padX, maxW float32) {
	rt := s.settingsRuntime
	if rt == "" {
		rt = "codex"
	}
	cfg := s.settingsDraft.ConfigFor(rt)
	_, envErr := agent.ParseEnvLines(s.settingsEnvText[rt])
	_, extraErr := agent.SplitArgs(cfg.ExtraArgs)
	dirty := s.settingsDirty()
	hasErr := envErr != nil || extraErr != nil

	if s.settingsErr != "" {
		s.pushErrorToast(s.settingsErr)
		s.settingsErr = ""
	}
	ui.Row(c.Key("settings-rt-footer")).FillWidth().Shrink(0).Justify(ui.Center).
		Padding(12, padX).Material(translucentGlassMaterial(p, settingsRailBase(p), 0.56, 0.50)).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().MaxWidth(maxW).MinWidth(0).Gap(10).AlignItems(ui.Center).Children(func() {
			switch {
			case dirty:
				ui.Box(c).Size(7, 7).Radius(4).Background(p.Warning).Shrink(0)
				ui.Text(c, s.tr("Unsaved changes")).FontSize(12).FontWeight(540).TextColor(p.Warning).Grow(1)
			default:
				ui.Text(c, s.tr("Changes apply immediately to new turns after saving.")).FontSize(12).TextColor(p.TextSubtle).Grow(1)
			}

			if p.Nebula {
				nebulaSecondaryButton(c, p, "reset-rt-"+rt, s.tr("Reset"), kubai.RotateCcw(), 28, false, func() {
					s.resetRuntimeDraft(rt)
				})
				nebulaGradientButton(c, p, "save-runtime-settings", s.tr("Save & apply"), kubai.Save(), 28,
					hasErr || s.settingsSaving || (!dirty && !s.settingsSaved && s.settingsLoaded), s.saveRuntimeSettings)
			} else {
				lobeBtn(c, p, "reset-rt-"+rt, s.tr("Reset"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.RotateCcw(),
				}).OnClick(func() { s.resetRuntimeDraft(rt) })

				lobeBtn(c, p, "save-runtime-settings", s.tr("Save & apply"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Icon:     kubai.Save(),
					Loading:  s.settingsSaving,
					Disabled: hasErr || (!dirty && !s.settingsSaved && s.settingsLoaded),
				}).OnClick(s.saveRuntimeSettings)
			}
		})
	})
}

type modeOptionSpec struct {
	mode  domain.PermissionMode
	title string
	desc  string
	icon  *ui.SVG
}

func (s *desktop) runtimeModeSpecs(rt string) []modeOptionSpec {
	switch rt {
	case "codex":
		return []modeOptionSpec{
			{
				mode:  domain.ModeApprovalRequired,
				title: s.tr("Supervised"),
				desc:  s.tr("Read-only sandbox: Codex asks before editing files or running commands."),
				icon:  kubai.Lock(),
			},
			{
				mode:  domain.ModeAutoAcceptEdits,
				title: s.tr("Auto-accept edits"),
				desc:  s.tr("Workspace-write sandbox: auto-approves edits inside project; asks before commands or outside access."),
				icon:  kubai.PenLine(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto"),
				desc:  s.tr("Workspace-write sandbox: Codex auto-review approves routine actions and asks when unsure."),
				icon:  kubai.ShieldCheck(),
			},
			{
				mode:  domain.ModeFullAccess,
				title: s.tr("Full access"),
				desc:  s.tr("No sandbox: Codex runs commands and file edits without asking."),
				icon:  kubai.ShieldOff(),
			},
		}
	case "claude":
		return []modeOptionSpec{
			{
				mode:  domain.ModeApprovalRequired,
				title: s.tr("Supervised"),
				desc:  s.tr("Read-only plan mode: inspects code with Read, Glob, and Grep without editing files."),
				icon:  kubai.Lock(),
			},
			{
				mode:  domain.ModeAutoAcceptEdits,
				title: s.tr("Auto-accept edits"),
				desc:  s.tr("Auto-approves workspace file edits (acceptEdits); other actions remain restricted."),
				icon:  kubai.PenLine(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto"),
				desc:  s.tr("Claude auto mode: a classifier approves routine actions automatically."),
				icon:  kubai.ShieldCheck(),
			},
			{
				mode:  domain.ModeFullAccess,
				title: s.tr("Full access"),
				desc:  s.tr("Runs commands and edits without prompts. Independent Claude code reviewers always stay read-only."),
				icon:  kubai.ShieldOff(),
			},
		}
	case "pi":
		return []modeOptionSpec{
			{
				mode:  domain.ModeApprovalRequired,
				title: s.tr("Supervised"),
				desc:  s.tr("Asks before file edits, shell commands, and external tool executions via Kephal approvals."),
				icon:  kubai.Lock(),
			},
			{
				mode:  domain.ModeAutoAcceptEdits,
				title: s.tr("Auto-accept edits"),
				desc:  s.tr("Auto-approves workspace file edits; asks before running bash/powershell commands."),
				icon:  kubai.PenLine(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto"),
				desc:  s.tr("Auto-approves routine workspace edits and safe commands; confirms destructive shell commands."),
				icon:  kubai.ShieldCheck(),
			},
			{
				mode:  domain.ModeFullAccess,
				title: s.tr("Full access"),
				desc:  s.tr("Runs Pi's full toolset (read, edit, write, bash/powershell) without confirmation prompts."),
				icon:  kubai.ShieldOff(),
			},
		}
	default: // agy
		return []modeOptionSpec{
			{
				mode:  domain.ModeApprovalRequired,
				title: s.tr("Supervised"),
				desc:  s.tr("Follows CLI default policy without auto-approval."),
				icon:  kubai.Lock(),
			},
			{
				mode:  domain.ModeAutoAcceptEdits,
				title: s.tr("Auto-accept edits"),
				desc:  s.tr("Auto-approves file edits (accept-edits); other actions follow policy."),
				icon:  kubai.PenLine(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto"),
				desc:  s.tr("AGY auto mode: approves routine workspace edits and safe commands."),
				icon:  kubai.ShieldCheck(),
			},
			{
				mode:  domain.ModeFullAccess,
				title: s.tr("Full access"),
				desc:  s.tr("Allows commands and edits without confirmation prompts."),
				icon:  kubai.ShieldOff(),
			},
		}
	}
}

func (s *desktop) permissionModeLabel(mode domain.PermissionMode) string {
	return s.permissionModeFullLabel(mode)
}

func (s *desktop) permissionModeBadge(c *ui.Context, p palette, mode domain.PermissionMode) {
	m := domain.NormalizePermissionMode(mode)
	label := s.permissionModeFullLabel(m)
	icon := permissionModeIcon(m)
	switch m {
	case domain.ModeAuto, domain.ModeAutoAcceptEdits:
		ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
			ui.Icon(c, icon).FontSize(11).TextColor(p.Accent).Shrink(0)
			ui.Text(c, label).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
		})
	default:
		ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
			ui.Icon(c, icon).FontSize(11).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, label).FontSize(10.5).FontWeight(550).TextColor(p.TextMuted).SingleLine()
		})
	}
}

func runtimeExtraArgsPlaceholder(rt string) string {
	switch rt {
	case "codex":
		return `--enable web_search_request`
	case "claude":
		return `--max-budget-usd 5`
	case "pi":
		return `--tools +codemode`
	case "dim":
		return `--model anthropic/claude-sonnet-4-6`
	default:
		return `--verbose`
	}
}

func runtimeEnvPlaceholder(rt string) string {
	switch rt {
	case "codex":
		return "OPENAI_BASE_URL=https://...\nHTTPS_PROXY=http://127.0.0.1:7890"
	case "claude":
		return "ANTHROPIC_BASE_URL=https://...\nHTTPS_PROXY=http://127.0.0.1:7890"
	case "pi":
		return "OPENAI_API_KEY=sk-...\nGEMINI_API_KEY=AIza...\nHTTPS_PROXY=http://127.0.0.1:7890"
	case "dim":
		return "ANTHROPIC_API_KEY=sk-ant-...\nOPENAI_API_KEY=sk-...\nHTTPS_PROXY=http://127.0.0.1:7890"
	default:
		return "HTTPS_PROXY=http://127.0.0.1:7890"
	}
}
