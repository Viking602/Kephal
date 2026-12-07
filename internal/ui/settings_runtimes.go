package ui

import (
	"fmt"
	"math"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

func (s *desktop) activeSettingsRuntime() string {
	if rt := s.rxInit().settingsRuntime.Get(); rt != "" {
		return rt
	}
	return "codex"
}

func (s *desktop) settingsRuntimesPage(narrow func() bool) {
	if narrow == nil {
		narrow = func() bool { return false }
	}
	rx := s.rxInit()
	registered := domain.RegisteredRuntimes()
	rt := s.activeSettingsRuntime
	s.settingsPageHeaderReactive(s.trSig("Agent providers"),
		s.trSig("Configure local Agent CLIs, installation, default permissions, models, and thinking levels."),
		func() {
			ui.Show(func() bool { return !narrow() }, func() {
				settingsGlassButton(s.pal, "settings-probe-top", s.trSig("Refresh status"), kubai.RefreshCw(), true,
					func() bool { _ = rx.probesRev.Get(); return s.probing }, false,
					func() { s.refreshRuntimeStatusFromSettings(ui.Untrack(rt)) })
			})
		},
	)

	if len(registered) > 5 {
		ui.Watch(rx.settingsRuntimeQuery.Get, func(text, _ string) { s.settingsRuntimeQuery = text })
		s.glassSearchInput("settings-runtime-search", rx.settingsRuntimeQuery, s.trSig("Search agents…"), 34)
	}

	ids := ui.NewMemoFunc(func() []string {
		query := strings.ToLower(strings.TrimSpace(rx.settingsRuntimeQuery.Get()))
		if query != "" {
			_ = rx.probesRev.Get()
		}
		var visible []string
		for _, desc := range registered {
			id := desc.ID
			if query == "" || strings.Contains(strings.ToLower(runtimeName(id)), query) ||
				strings.Contains(strings.ToLower(id), query) || strings.Contains(strings.ToLower(s.probes[id].Path), query) {
				visible = append(visible, id)
			}
		}
		return visible
	}, slices.Equal)
	columns := func() int {
		if narrow() {
			return max(1, min(len(ids.Get()), 2))
		}
		if len(ids.Get()) > 5 {
			return 4
		}
		return max(1, len(ids.Get()))
	}
	strip := ui.Column().Key("settings-provider-strip-wrap").Style(style.Width(style.Fill))
	reflow := newGridReflow(strip, "settings-runtimes-grid", func() gridReflowSpec {
		return gridReflowSpec{
			ItemIDs: ids.Get(), Cols: columns(), CardH: 56, Gap: 8, Narrow: narrow(),
			ReduceMotion: s.reduceMotion(), Instant: s.themeWaveActive(),
		}
	})
	type runtimeRow struct {
		index, columns int
		items          []string
	}
	strip.Children(func() {
		ui.Show(func() bool { return len(ids.Get()) == 0 }, func() {
			ui.Text(s.trSig("No matching agents")).Key("settings-provider-empty").Style(
				style.FontSize(12), style.Padding(12, 6),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.TextColor(p.TextSubtle), searchEmptyStateTransition(p, s.reduceMotion(), s.themeWaveActive()))
				}),
			)
		}, func() {
			ui.Column().Key("settings-provider-strip").Role(ui.RoleTabList).FocusGroup(ui.Horizontal|ui.Vertical).
				Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
				rows := func() []runtimeRow {
					list, cols := ids.Get(), columns()
					result := make([]runtimeRow, 0, (len(list)+cols-1)/cols)
					for start := 0; start < len(list); start += cols {
						result = append(result, runtimeRow{start / cols, cols, list[start:min(start+cols, len(list))]})
					}
					return result
				}
				ui.For(rows, func(row runtimeRow) int { return row.index }, func(row runtimeRow) {
					ui.Row().Key(fmt.Sprintf("settings-provider-row-%d", row.index)).Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
						for col, id := range row.items {
							card := s.settingsRuntimeCard(id, rt)
							reflow.Bind(card, id, func() int { return row.index }, func() int { return col })
						}
						for pad := len(row.items); pad < row.columns; pad++ {
							ui.Box().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(56))
						}
					})
				})
			})
		})
	})

	order := func() int {
		return slices.IndexFunc(registered, func(desc domain.RuntimeDescriptor) bool { return desc.ID == rt() })
	}
	detail := ui.Column().Style(style.Width(style.Fill))
	s.applyTabContentReveal(detail, "rt-detail-reveal", rt, order, settingsSubRevealDur, 16, true, s.reduceMotion)
	ui.Watch(rt, func(current, prev string) {
		if current != prev {
			s.settingsQuotaEntered = ui.Current().Now()
		}
	})
	detail.Children(func() {
		ui.DynamicOn(rt, func(id string) {
			ui.Column().Key("rt-editor-" + id).Style(style.Width(style.Fill)).Children(func() {
				s.settingsProviderDetail(id, narrow)
			})
		})
	})
}

func (s *desktop) settingsRuntimeCard(id string, rt func() string) ui.Element {
	rx := s.rxInit()
	info := func() agent.Info { _ = rx.probesRev.Get(); return s.probes[id] }
	job := func() app.InstallJob { _ = rx.settingsRev.Get(); return s.installJobs[id] }
	selected := func() bool { return rt() == id }
	name := runtimeName(id)
	card := ui.ButtonBase().Key("settings-rt-row-"+id).Role(ui.RoleTab).Label(name).AccessSelected(selected).Style(
		style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(56), style.Padding(0, 11), style.Gap(9),
		style.Radius(radiusCard), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			if selected() {
				return style.Of(style.BorderColor(style.Transparent), style.Background(style.Transparent), style.TextColor(p.Text), p.TransitionAttr)
			}
			return style.Of(
				style.Background(settingsGlassControlBg(p, false)), style.BorderColor(settingsGlassCardBorder(p)), style.TextColor(p.TextMuted),
				style.Hover(style.Background(settingsGlassControlBg(p, true)), style.BorderColor(p.BorderStrong), style.TextColor(p.Text)),
				p.TransitionAttr,
			)
		}),
	)
	ui.Effect(func() { _ = s.pal(); _ = selected(); card.Repaint() })
	card.Draw(func(pt *ui.Painter, r ui.Rect) {
		if ui.Untrack(selected) {
			paintLiquidActivePill(pt, r, radiusCard, s.palPeek(), 1)
		}
	})
	card.Children(func() {
		s.settingsRuntimeLogo(id, 26, 18, selected)
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
				ui.Text(name).Style(style.FontSize(13), style.FontWeight(540), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
				ui.Show(func() bool {
					i := info()
					return job().State != app.InstallRunning && i.Available && i.UpdateAvailable && i.LatestVersion != ""
				}, func() {
					ui.Row().Style(
						style.Height(16), style.Padding(0, 5), style.Radius(999), style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.24)), style.TextColor(p.Accent))
						}),
					).Children(func() { ui.Icon(kubai.ArrowUp()).Style(style.FontSize(9.5)) })
				}, func() {
					ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.NoShrink(true),
						style.Background(s.palColor(func(p palette) style.Color {
							switch {
							case job().State == app.InstallRunning:
								return p.Accent
							case info().Available:
								return p.Success
							default:
								return p.TextSubtle.Alpha(0.42)
							}
						})))
				})
			})
			ui.Text(func() string {
				_ = rx.language.Get()
				if current := job(); current.State == app.InstallRunning {
					if current.Action == "update" {
						return s.tr("Updating…")
					}
					return s.tr("Installing…")
				}
				i := info()
				if !i.Available {
					return s.tr("Not installed")
				}
				_ = rx.settingsRev.Get()
				meta := s.permissionModeLabel(s.settingsDraft.ConfigFor(id).Mode)
				if domain.RuntimeSupportsSubscriptionQuota(id) {
					if i.Account != nil && i.Account.Plan != "" {
						meta = i.Account.Plan
					}
				} else if id != "pi" && i.Account != nil && i.Account.LoggedIn {
					if label := s.authMethodDisplay(id, i.Account.AuthMethod); label != "" {
						meta = label
					}
				}
				if version := shortVersionLabel(i.Version); version != "" {
					return version + " · " + meta
				}
				return meta
			}).Style(style.FontSize(11), style.SingleLine(true), style.Ellipsis("…"),
				style.TextColor(s.palColor(func(p palette) style.Color {
					if job().State == app.InstallRunning {
						return p.Accent
					}
					return p.TextSubtle
				})))
		})
	}).OnClick(func() {
		s.settingsRuntime = id
		rx.settingsRuntime.Set(id)
		s.settingsModelPopOpen = false
		rx.settingsModelPopOpen.Set(false)
		s.installMethodMenu = false
		rx.installMethodMenu.Set(false)
		s.settingsErr = ""
		s.bumpSettings()
	})
	return card
}

func (s *desktop) settingsRuntimeLogo(rt string, badgeSize, logoSize float32, highlight func() bool) {
	ui.Show(func() bool { return s.pal().Nebula }, func() {
		ui.Dynamic(func() {
			agentTileBadge(rt, s.pal().Dark, badgeSize, highlight())
		})
	}, func() {
		if badgeSize == 26 {
			runtimeLogo(rt, logoSize)
			return
		}
		ui.Box().Style(
			style.Width(42), style.Height(42), style.Radius(10), style.Align(style.Center), style.Justify(style.Center),
			style.NoShrink(true), style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle), p.TransitionAttr)
			}),
		).Children(func() { runtimeLogo(rt, logoSize) })
	})
}

func (s *desktop) settingsProviderDetail(rt string, narrow func() bool) {
	rx := s.rxInit()
	info := func() agent.Info { _ = rx.probesRev.Get(); return s.probes[rt] }
	ui.Column().Key("rt-detail-col-"+rt).Style(style.Width(style.Fill), style.Padding(16, 0, 24, 0), style.Gap(18)).Children(func() {
		s.settingsRuntimeHero(rt, narrow)
		subtab := func() int {
			if rt != "pi" {
				return 0
			}
			_ = rx.extRev.Get()
			return s.ext.piRuntimeSubTab
		}
		if rt == "pi" {
			s.settingsPiRuntimeTabs(subtab)
		}
		ui.Show(func() bool { return subtab() == 0 }, func() {
			s.animatedDisclosure("rt-acc-quota-card-"+rt, func() bool {
				i := info()
				return rt != "pi" && i.Available && (i.Account != nil || i.Quota != nil || app.RuntimeSupportsNativeOAuth(rt))
			}, s.reduceMotion, func() {
				ui.DynamicOn(narrow, func(compact bool) {
					s.settingsProviderAccountQuotaCard(s.palPeek(), rt, agent.Info{}, compact)
				})
			})
			s.settingsRuntimeDefaults(rt, narrow)
			s.settingsRuntimeFields(rt)
		}, func() {
			stage := ui.Column().Style(style.Width(style.Fill), style.Gap(14))
			s.applyTabContentReveal(stage, "pi-rt-sub-anim", func() string { return fmt.Sprintf("pi-sub:%d", subtab()) },
				subtab, 190*time.Millisecond, 14, true, s.reduceMotion)
			stage.Children(func() {
				ui.Dynamic(func() {
					switch subtab() {
					case 1:
						s.settingsPiPluginsManageSection(s.palPeek(), stage, narrow())
					case 2:
						s.settingsPiMarketplaceSection(s.palPeek(), stage, narrow())
					}
				})
			})
		})
	})
}

func (s *desktop) settingsRuntimeHero(rt string, narrow func() bool) {
	rx := s.rxInit()
	info := func() agent.Info { _ = rx.probesRev.Get(); return s.probes[rt] }
	job := func() app.InstallJob { _ = rx.settingsRev.Get(); return s.installJobs[rt] }
	running := func() bool { return job().State == app.InstallRunning }
	ink := s.palColor(func(p palette) style.Color { return p.Text })
	subtle := s.palColor(func(p palette) style.Color { return p.TextSubtle })
	muted := s.palColor(func(p palette) style.Color { return p.TextMuted })
	font := func() string { return s.pal().CodeFont }
	ui.Column().Key("rt-hero-"+rt).Style(
		style.Width(style.Fill), style.Padding(16, 18), style.Gap(12), style.Radius(radiusCard), style.Overflow(style.Clip),
		style.BorderWidth(1), style.BorderColor(s.palColor(settingsGlassCardBorder)),
		style.Shadow(func() style.BoxShadow {
			return style.BoxShadow{Y: 2, Blur: 10, Color: settingsGlassCardShadow(s.pal())}
		}),
	).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(14), runtimeSettingsCompactRow(narrow)).
			Children(func() {
				ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Align(style.Center), style.Gap(13)).Children(func() {
					s.settingsRuntimeLogo(rt, 40, 24, func() bool { return info().Available })
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
						ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
							ui.Text(runtimeName(rt)).Style(style.FontSize(16.5), style.FontWeight(660), style.TextColor(ink), style.SingleLine(true))
							ui.Show(func() bool { return shortVersionLabel(info().Version) != "" }, func() {
								ui.Text(func() string { return "v" + shortVersionLabel(info().Version) }).Style(
									style.Padding(2, 7), style.Radius(6), style.Font(font), style.FontFeatures("tnum"),
									style.FontSize(11), style.FontWeight(540), style.TextColor(muted), style.SingleLine(true),
									style.Background(s.palColor(func(p palette) style.Color { return p.Surface })),
								)
							})
							ui.Show(func() bool { return info().Available }, func() {
								ui.Text(s.trSig("Ready")).Style(style.Padding(2, 7), style.Radius(999), style.FontSize(11),
									style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })),
									style.Background(s.palColor(func(p palette) style.Color { return p.SuccessSurface })), style.SingleLine(true))
							}, func() {
								ui.Show(func() bool { return !running() }, func() {
									ui.Text(s.trSig("Not installed")).Style(style.Padding(2, 7), style.FontSize(11), style.TextColor(subtle))
								})
							})
							ui.Show(func() bool {
								i := info()
								return i.Available && !i.UpdateAvailable && i.LatestVersion != "" && !running()
							}, func() {
								ui.Row().Style(style.Gap(4), style.Align(style.Center), style.TextColor(subtle)).Children(func() {
									ui.Icon(kubai.Check()).Style(style.FontSize(10.5))
									ui.Text(s.trSig("Up to date")).Style(style.FontSize(11), style.SingleLine(true))
								})
							})
						})
						ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
							ui.Text(func() string {
								if path := info().Path; path != "" {
									return path
								}
								return s.trSig("Not detected on PATH — install directly inside Kephal or pick an executable below.")()
							}).Style(
								style.Font(font), style.FontSize(11.5), style.TextColor(subtle), style.SingleLine(true),
								style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
							).Selectable()
							ui.DynamicOn(func() string { return info().Path }, func(path string) {
								if path != "" {
									action.CopyButton(path, action.CopyButtonProps{Size: ltheme.Small}).Key("copy-rt-path-" + rt)
								}
							})
						})
					})
				})
				ui.Show(running, func() {
					lobeBtn(s.pal, "cancel-install-"+rt, func() string {
						if job().Action == "update" {
							return s.trSig("Cancel update")()
						}
						return s.trSig("Cancel install")()
					}, btnOpts{Size: ltheme.Small, Icon: kubai.X(), Danger: true}).OnClick(func() { s.cancelInstall(rt) })
				}, func() {
					type installTarget struct {
						installed bool
						latest    string
					}
					ui.DynamicOn(func() installTarget {
						i := info()
						if i.Available && i.UpdateAvailable {
							return installTarget{true, i.LatestVersion}
						}
						return installTarget{installed: i.Available}
					}, func(target installTarget) {
						if !target.installed || target.latest != "" {
							s.installActionButtons(rt, target.installed, target.latest)
						}
					})
				})
			})
		var lastVisible app.InstallJob
		visible := func() bool { state := job().State; return state != "" && state != app.InstallIdle }
		ui.Watch(job, func(current, _ app.InstallJob) {
			if current.State != "" && current.State != app.InstallIdle {
				lastVisible = current
			}
		})
		s.animatedDisclosure("rt-install-job-"+rt, visible, s.reduceMotion, func() {
			s.installJobPanel(rt, func() app.InstallJob {
				if current := job(); current.State != "" && current.State != app.InstallIdle {
					return current
				}
				return lastVisible
			})
		})
	})
}

func runtimeSettingsCompactRow(narrow func() bool) style.Attr {
	return style.Dynamic(func() style.Attr {
		if narrow() {
			return style.Of(style.Direction(style.Vertical), style.Align(style.Stretch))
		}
		return style.Attr{}
	})
}

func (s *desktop) settingsPiRuntimeTabs(subtab func() int) {
	rx := s.rxInit()
	ui.Watch(rx.connected.Get, func(connected, _ bool) {
		if connected {
			s.ensureExtensionsInit()
		}
	})
	selectTab := func(index int) {
		s.ext.agentScopePopOpen = false
		s.setPiPluginsSubTab(index)
		if index == 1 && !s.ext.loaded && !s.ext.loading {
			s.loadExtensions(true)
		}
	}
	pluginCount := ui.NewMemo(func() int {
		_ = rx.extRev.Get()
		count := 0
		for _, plugin := range s.ext.state.Plugins {
			if plugin.Format == domain.PluginFormatPi || len(plugin.PiNativeExtra) > 0 {
				count++
			}
		}
		return count
	})
	ui.Row().Key("pi-rt-subtab-bar").Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10), style.Wrap(true)).Children(func() {
		ui.Dynamic(func() {
			_ = rx.language.Get()
			settingsGlassSegmented(s.pal, "pi-rt-subtab", []string{
				s.trPair("Overview & config", "概览与配置"),
				fmt.Sprintf("%s (%d)", s.trPair("Plugins", "插件管理"), pluginCount.Get()),
				s.trPair("Plugin Market", "插件市场"),
			}, subtab, selectTab)
		})
		ui.Spacer()
		ui.DynamicOn(subtab, func(tab int) {
			switch tab {
			case 1:
				settingsGlassButton(s.pal, "pi-rt-install-plugin-btn", s.trPairSig("Install Pi plugin", "手动源安装"), kubai.Plus(), true, false, false, func() {
					s.ext.installPiPluginOpen = !s.ext.installPiPluginOpen
					s.bumpExt()
				})
				settingsGlassButton(s.pal, "pi-rt-refresh-plugins-btn", s.trSig("Refresh"), kubai.RefreshCw(), false,
					func() bool { _ = rx.extRev.Get(); return s.ext.loading }, false, func() { s.loadExtensionsWithToast(true, true) })
			case 2:
				settingsGlassButton(s.pal, "pi-rt-market-custom-btn", s.trPairSig("Custom source", "手动源安装"), kubai.Puzzle(), false, false, false, func() {
					s.ext.installPiPluginOpen = true
					selectTab(1)
				})
				settingsGlassButton(s.pal, "pi-rt-market-refresh-btn", s.trPairSig("Refresh market", "刷新市场"), kubai.RefreshCw(), false,
					func() bool { _ = rx.extRev.Get(); return s.ext.piMarketLoading }, false, func() { s.loadPiMarketplace(true, false) })
			}
		})
	})
}

func (s *desktop) updateRuntimeDraft(rt string, change func(*domain.RuntimeConfig)) {
	s.ensureSettingsInit()
	cfg := s.settingsDraft.ConfigFor(rt)
	change(&cfg)
	s.settingsDraft.Runtimes[rt] = cfg
	s.settingsSaved = false
	s.settingsErr = ""
	s.bumpSettings()
}

func (s *desktop) settingsRuntimeDefaults(rt string, narrow func() bool) {
	rx := s.rxInit()
	config := func() domain.RuntimeConfig { _ = rx.settingsRev.Get(); return s.settingsDraft.ConfigFor(rt) }
	model := ui.NewMemo(func() string { return config().Model })
	modeOptions := ui.NewMemoFunc(func() []modeOptionSpec {
		_ = rx.language.Get()
		return s.runtimeModeSpecs(rt)
	}, slices.Equal)
	isOrchestrator := func() bool {
		_ = rx.probesRev.Get()
		return s.isAGYOrchestrator(rt, model.Get())
	}
	muted := s.palColor(func(p palette) style.Color { return p.TextMuted })
	s.settingsFlatGroupReactive(s.trSig("Default behavior"), func() {
		modeIndex := func() int {
			mode := config().Mode
			return max(0, slices.IndexFunc(modeOptions.Get(), func(opt modeOptionSpec) bool { return opt.mode == mode }))
		}
		s.settingsFlatRowReactive(s.trSig("Default permissions"), func() string {
			return modeOptions.Get()[modeIndex()].desc
		}, func() bool { return true }, func() {
			ui.DynamicOn(func() string { return rx.language.Get() }, func(_ string) {
				opts := modeOptions.Peek()
				choices := make([]glassChoice, len(opts))
				for i, opt := range opts {
					choices[i] = glassChoice{id: string(opt.mode), label: opt.title, icon: opt.icon}
				}
				current := ui.NewSignal(ui.Untrack(modeIndex))
				ui.Watch(modeIndex, func(index, _ int) { current.Set(index) })
				glassSegmentedChoices(s.pal, "mode-"+rt, current, choices).Label(s.trSig("Default permissions")).OnChange(func() {
					s.updateRuntimeDraft(rt, func(cfg *domain.RuntimeConfig) { cfg.Mode = opts[current.Peek()].mode })
				})
			})
		})

		s.settingsFlatRowReactive(s.trSig("Default model"), s.trSig("Applied when a session leaves the model blank."),
			func() bool { return true }, func() {
				ui.Column().Style(style.Width(240), style.MinWidth(120), style.Shrink(1)).Children(func() {
					s.modelSelectorPill("settings-model-"+rt, rt, model.Get, "", s.bindPickerOpen(&s.settingsModelPopOpen), false, true, overlay.Bottom, func(chosen string) {
						s.updateRuntimeDraft(rt, func(cfg *domain.RuntimeConfig) { cfg.Model = chosen })
					})
				})
			},
		)

		if domain.RuntimeSupportsSpeed(rt) {
			speeds := ui.NewMemoFunc(func() []speedTierSpec {
				_ = rx.probesRev.Get()
				_ = rx.language.Get()
				if specs := s.serviceTiersForModel(rt, model.Get()); len(specs) != 0 {
					return specs
				}
				return s.codexSpeedSpecs()
			}, slices.Equal)
			ui.Dynamic(func() {
				specs := speeds.Get()
				p := s.pal()
				choices := make([]glassChoice, len(specs))
				for i, spec := range specs {
					bg, border, fg, icon := speedTierColors(p, spec.tier)
					choices[i] = glassChoice{id: string(spec.tier), label: spec.label, icon: icon}
					if spec.tier != domain.TierStandard {
						choices[i].fill, choices[i].rim, choices[i].ink = bg, border, fg
					}
				}
				index := func() int {
					_ = rx.probesRev.Get()
					cfg := config()
					tier := s.resolvedServiceTier(rt, cfg.Model, cfg.ServiceTier)
					if tier == domain.TierStandard && cfg.ServiceTier != domain.TierDefault {
						tier = cfg.ServiceTier
					}
					return max(0, slices.IndexFunc(specs, func(spec speedTierSpec) bool { return spec.tier == tier }))
				}
				s.settingsFlatRowReactive(s.trSig("Speed tier"), func() string { return specs[index()].desc },
					func() bool { return true }, func() {
						current := ui.NewSignal(ui.Untrack(index))
						ui.Watch(index, func(next, _ int) { current.Set(next) })
						glassSegmentedChoices(s.pal, "speed-"+rt, current, choices).Label(s.trSig("Speed tier")).OnChange(func() {
							s.updateRuntimeDraft(rt, func(cfg *domain.RuntimeConfig) { cfg.ServiceTier = specs[current.Peek()].tier })
						})
					},
				)
			})
		}

		orchKey := func() string {
			if isOrchestrator() {
				return "orchestrator"
			}
			return "effort"
		}
		stage := ui.Column().Key("rt-effort-orch-host-" + rt).Style(style.Width(style.Fill))
		s.applyTabContentReveal(stage, "rt-effort-orch-anim-"+rt, orchKey, func() int {
			if isOrchestrator() {
				return 1
			}
			return 0
		}, 200*time.Millisecond, 8, false, s.reduceMotion)
		stage.Children(func() {
			ui.Show(isOrchestrator, func() {
				type roles struct {
					model  string
					config domain.OrchestratorConfig
				}
				ui.DynamicOn(func() roles {
					cfg := config()
					key := roles{model: cfg.Model}
					if cfg.Orchestrator != nil {
						key.config = *cfg.Orchestrator
					}
					return key
				}, func(_ roles) {
					ui.DynamicOn(narrow, func(compact bool) {
						s.settingsOrchestratorRows(s.palPeek(), rt, ui.Untrack(config), compact)
					})
				})
			}, func() {
				available := ui.NewMemoFunc(func() []domain.EffortLevel {
					_ = rx.probesRev.Get()
					return s.effortsForModel(rt, model.Get())
				}, slices.Equal)
				dark := ui.NewMemo(func() bool { return s.pal().Dark })
				ui.Dynamic(func() {
					_ = rx.language.Get()
					levels := available.Get()
					if len(levels) == 0 {
						return
					}
					choices := make([]glassChoice, len(levels))
					for i, level := range levels {
						choices[i] = glassChoice{id: string(level), label: s.effortLabel(level)}
						if level == domain.EffortUltra {
							accent := ultraAccentColor(dark.Get())
							choices[i].fill, choices[i].rim, choices[i].ink = accent.Alpha(0.14), accent.Alpha(0.38), accent
						}
					}
					index := func() int { return effortIndex(levels, config().Effort) }
					desc := func() string {
						_ = rx.language.Get()
						_ = rx.probesRev.Get()
						level := levels[index()]
						text := s.effortDescription(level)
						if level == domain.EffortDefault {
							if def := s.defaultEffortForModel(rt, model.Get()); def != domain.EffortDefault {
								text += " (" + s.effortLabel(def) + ")"
							}
						}
						return text
					}
					ui.Column().Style(style.Width(style.Fill), style.Padding(14, 18), style.Gap(8)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Gap(12), style.Align(style.Center), runtimeSettingsCompactRow(narrow)).Children(func() {
							ui.Text(s.trSig("Thinking level")).Style(style.FontSize(13.5), style.FontWeight(580), style.Grow(1), style.MinWidth(0),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
							current := ui.NewSignal(ui.Untrack(index))
							ui.Watch(index, func(i, _ int) { current.Set(i) })
							glassSegmentedChoices(s.pal, "settings-effort-"+rt, current, choices).Label(s.trSig("Thinking level")).OnChange(func() {
								s.updateRuntimeDraft(rt, func(cfg *domain.RuntimeConfig) { cfg.Effort = levels[current.Peek()] })
							})
						})
						ui.Text(desc).Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(muted))
					})
				})
			})
		})
	})
}

func (s *desktop) settingsRuntimeFields(rt string) {
	rx := s.rxInit()
	cfg := s.settingsDraft.ConfigFor(rt)
	executable := ui.NewSignal(cfg.Executable)
	args := ui.NewSignal(cfg.ExtraArgs)
	env := ui.NewSignal(s.settingsEnvText[rt])
	ui.Watch(func() string {
		_ = rx.settingsRev.Get()
		return s.settingsDraft.ConfigFor(rt).Executable
	}, func(next, _ string) { executable.Set(next) })
	ui.Watch(func() string {
		_ = rx.settingsRev.Get()
		return s.settingsDraft.ConfigFor(rt).ExtraArgs
	}, func(next, _ string) { args.Set(next) })
	ui.Watch(func() string { _ = rx.settingsRev.Get(); return s.settingsEnvText[rt] },
		func(next, _ string) { env.Set(next) })

	exePlaceholder := func() string {
		_ = rx.probesRev.Get()
		if path := s.probes[rt].Path; path != "" {
			return s.trSig("Auto-detected")() + ": " + path
		}
		return s.trSig("Auto-detect from PATH")() + " (" + rt + ")"
	}
	extraError := ui.NewMemo(func() string {
		_, err := agent.SplitArgs(args.Get())
		if err != nil {
			return err.Error()
		}
		return ""
	})
	type envParse struct {
		count   int
		problem string
	}
	parsedEnv := ui.NewMemo(func() envParse {
		items, err := agent.ParseEnvLines(env.Get())
		if err != nil {
			return envParse{problem: err.Error()}
		}
		return envParse{count: len(items)}
	})
	font := func() string { return s.pal().CodeFont }

	s.settingsFlatGroupReactive(s.trSig("Runtime"), func() {
		s.settingsFlatRowReactive(s.trSig("Executable path"), nil, func() bool { return true }, func() {
			ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Width(370), style.MinWidth(150), style.Shrink(1)).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
					in := glassFieldInput(s.pal, executable, field.InputProps{Variant: field.InputOutlined, Size: ltheme.Small})
					in.Placeholder(exePlaceholder).OnChange(func() {
						s.updateRuntimeDraft(rt, func(cfg *domain.RuntimeConfig) { cfg.Executable = executable.Peek() })
					}).Key("rt-executable-"+rt).Label(s.trSig("Executable path")).Style(style.Font(font), style.FontSize(12))
				})
				settingsGlassButton(s.pal, "browse-exe-"+rt, s.trSig("Browse…"), kubai.FolderOpen(), false, false, false, func() { s.pickExecutable(rt) })
				ui.Show(func() bool { return strings.TrimSpace(executable.Get()) != "" }, func() {
					s.settingsResetIconButtonReactive("clear-exe-"+rt, s.trSig("Reset"), func() {
						s.updateRuntimeDraft(rt, func(cfg *domain.RuntimeConfig) { cfg.Executable = "" })
					})
				})
			})
		})
		s.settingsFlatRowReactive(s.trSig("Extra CLI arguments"), func() string {
			if problem := extraError.Get(); problem != "" {
				return problem
			}
			return s.trSig("Parsed safely into argv tokens without a shell.")()
		}, func() bool { return true }, func() {
			ui.Column().Style(style.Width(260), style.MinWidth(120), style.Shrink(1)).Children(func() {
				in := glassFieldInput(s.pal, args, field.InputProps{
					Placeholder: runtimeExtraArgsPlaceholder(rt), Variant: field.InputBorderless, Size: ltheme.Small,
				})
				in.Invalid(func() bool { return extraError.Get() != "" }).OnChange(func() {
					s.updateRuntimeDraft(rt, func(cfg *domain.RuntimeConfig) { cfg.ExtraArgs = args.Peek() })
				}).Key("rt-extra-"+rt).Label(s.trSig("Extra CLI arguments")).Style(
					style.Font(font), style.FontSize(12), style.Padding(0, 8), style.MinHeight(28),
					glassFieldStyle(s.pal, func() bool { return extraError.Get() != "" }),
				)
			})
		})

		explicit := ui.NewSignal(false)
		expanded := func() bool {
			open := rx.settingsEnvOpen.Get()
			return open || !explicit.Get() && strings.TrimSpace(env.Get()) != ""
		}
		s.settingsFlatRowReactive(s.trSig("Custom environment variables"), func() string {
			if count := parsedEnv.Get().count; count > 0 {
				return fmt.Sprintf("%d", count)
			}
			return s.trSig("Optional")()
		}, nil, func() {
			nebulaToggleSwitch(s.pal, "toggle-env-"+rt, s.trSig("Custom environment variables"), expanded, false, func(next bool) {
				explicit.Set(true)
				s.settingsEnvOpen = next
				rx.settingsEnvOpen.Set(next)
				s.bumpSettings()
			})
		})
		s.animatedDisclosure("rt-env-body-"+rt, expanded, s.reduceMotion, func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(0, 16, 14, 16), style.Gap(6)).Children(func() {
				ta := glassFieldTextArea(s.pal, env, field.TextAreaProps{
					Placeholder: runtimeEnvPlaceholder(rt), Variant: field.InputBorderless, MinRows: 2, MaxRows: 4,
				})
				ta.Invalid(func() bool { return parsedEnv.Get().problem != "" }).OnChange(func() {
					s.ensureSettingsInit()
					s.settingsEnvText[rt] = env.Peek()
					s.settingsSaved = false
					s.settingsErr = ""
					s.bumpSettings()
				}).Key("rt-env-"+rt).Label(s.trSig("Custom environment variables")).Style(
					style.Font(font), style.FontSize(12), style.Padding(6, 8),
					glassFieldStyle(s.pal, func() bool { return parsedEnv.Get().problem != "" }),
				)
				ui.Text(func() string {
					if problem := parsedEnv.Get().problem; problem != "" {
						return problem
					}
					return s.trSig("One KEY=VALUE per line (lines starting with # are ignored).")()
				}).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color {
					if parsedEnv.Get().problem != "" {
						return p.Danger
					}
					return p.TextSubtle
				})))
			})
		})
	})
}

func (s *desktop) settingsProviderAccountQuotaCard(_ palette, rt string, initial agent.Info, narrow bool) {
	rx := s.rxInit()
	info := func() agent.Info {
		_ = rx.probesRev.Get()
		if live, ok := s.probes[rt]; ok {
			return live
		}
		return initial
	}
	quota := func() *agent.QuotaInfo { return info().Quota }
	hasBuckets := func() bool { q := quota(); return q != nil && len(q.Buckets) > 0 }
	note := func() string {
		if q := quota(); q != nil {
			return q.Note
		}
		return ""
	}
	probing := func() bool { _ = rx.probesRev.Get(); return s.isProbingRuntime(rt) }
	official := func() bool {
		_ = rx.probesRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.mpRev.Get()
		return s.isLoginAccountConnected(rt)
	}
	account := func() (agent.AccountInfo, bool) {
		if acc := info().Account; acc != nil {
			return *acc, true
		}
		if hasBuckets() {
			return agent.AccountInfo{LoggedIn: true}, true
		}
		return agent.AccountInfo{}, app.RuntimeSupportsNativeOAuth(rt)
	}
	manualQuota := func() bool { return domain.RuntimeSupportsManualQuotaRefresh(rt) && official() }
	tokenNote := func() bool {
		a, ok := account()
		if !ok || !a.LoggedIn || hasBuckets() || official() {
			return false
		}
		return a.Endpoint != "" || slices.Contains([]string{"auth_token", "api_key", "openai_api_key", "anthropic_api_key", "gemini-api-key"}, a.AuthMethod)
	}
	darkInk := s.palColor(func(p palette) style.Color { return p.Text })
	muted := s.palColor(func(p palette) style.Color { return p.TextMuted })
	subtle := s.palColor(func(p palette) style.Color { return p.TextSubtle })
	accent := s.palColor(func(p palette) style.Color { return p.Accent })
	font := func() string { return s.pal().CodeFont }
	reveal := s.trackQuotaReveal(hasBuckets, probing, s.reduceMotion, func() time.Time {
		return s.settingsQuotaEntered
	})

	s.settingsFlatGroupReactive(s.trSig("Account & quota"), func() {
		card := ui.Column().Key("rt-acc-quota-host-" + rt).Style(style.Width(style.Fill))
		card.Children(func() {
			ui.Show(func() bool { _, ok := account(); return ok }, func() {
				ui.Row().Style(
					style.Width(style.Fill), style.Padding(14, 18), style.Gap(12), style.Align(style.Center),
					runtimeSettingsCompactRow(func() bool { return narrow }),
					s.palStyle(func(p palette) style.Attr {
						_ = rx.settingsRev.Get()
						state := s.authJobs[rt].State
						if hasBuckets() || note() != "" || tokenNote() || manualQuota() || probing() || state != "" && state != app.AuthIdle {
							return style.Of(style.BorderWidth(0, 0, 1, 0), style.BorderColor(p.BorderSubtle))
						}
						return style.Attr{}
					}),
				).Children(func() {
					ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(11), style.Align(style.Center)).Children(func() {
						ui.Box().Style(
							style.Width(32), style.Height(32), style.Radius(8), style.Align(style.Center), style.Justify(style.Center),
							style.NoShrink(true), style.BorderWidth(1),
							s.palStyle(func(p palette) style.Attr {
								a, _ := account()
								if a.LoggedIn {
									return style.Of(style.Background(p.SuccessSurface), style.BorderColor(p.Success.Alpha(0.24)), style.TextColor(p.Success))
								}
								return style.Of(style.Background(p.WarningSurface), style.BorderColor(p.Warning.Alpha(0.24)), style.TextColor(p.Warning))
							}),
						).Children(func() {
							ui.Icon(func() *ui.SVG {
								a, _ := account()
								if a.LoggedIn {
									return kubai.UserCheck()
								}
								return kubai.UserX()
							}).Style(style.FontSize(15))
						})

						primary := func() string {
							_ = rx.language.Get()
							a, _ := account()
							return s.formatAccountPrimaryLabel(rt, &a)
						}
						plan := func() string {
							a, _ := account()
							return strings.TrimSpace(a.Plan)
						}
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
							ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
								ui.Text(primary).Style(style.FontSize(13.5), style.FontWeight(600), style.TextColor(darkInk), style.SingleLine(true), style.Ellipsis("…"))
								if domain.RuntimeSupportsSubscriptionQuota(rt) {
									ui.Show(func() bool { return plan() != "" }, func() {
										ui.Text(plan).Style(
											style.Padding(2, 7), style.Radius(999), style.FontSize(11), style.FontWeight(620),
											style.NoShrink(true), style.SingleLine(true), style.TextColor(accent),
											style.Background(s.palColor(func(p palette) style.Color { return p.AccentSurface })),
										)
									})
								}
								ui.Show(func() bool {
									a, _ := account()
									return a.Workspace != "" && !strings.EqualFold(a.Workspace, primary())
								}, func() {
									ui.Text(func() string { a, _ := account(); return a.Workspace }).
										Style(style.Padding(2, 7), style.Radius(6), style.FontSize(11), style.TextColor(muted), style.SingleLine(true))
								})
							})
							ui.Text(func() string {
								_ = rx.language.Get()
								a, _ := account()
								if !a.LoggedIn {
									return s.nativeOAuthSignInHint(rt)
								}
								var parts []string
								if a.Email != "" || a.Workspace != "" {
									if method := s.authMethodDisplay(rt, a.AuthMethod); method != "" {
										parts = append(parts, method)
									}
								}
								if a.Endpoint != "" {
									parts = append(parts, a.Endpoint)
								}
								if len(parts) == 0 {
									return s.tr("Signed in via local CLI credentials.")
								}
								return strings.Join(parts, " · ")
							}).Style(style.FontSize(12), style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"))
						})
					})

					s.renderNativeOAuthActionButtons(s.palPeek(), "rt-oauth-"+rt, rt, ui.Untrack(official), initial.Available)
					if domain.IsCustomProviderEligibleRuntime(rt) {
						settingsGlassButton(s.pal, "rt-open-mp-"+rt, s.trSig("Model Providers"), kubai.Layers(), true, false, false, func() {
							s.openSettings(10, "")
						})
					}
					ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						ui.Show(func() bool { q := quota(); return q != nil && q.Unlimited }, func() {
							ui.Row().Style(
								style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(7), style.Align(style.Center),
								s.palStyle(func(p palette) style.Attr {
									return style.Of(style.Background(p.SuccessSurface), style.TextColor(p.Success))
								}),
							).Children(func() {
								ui.Icon(kubai.Sparkles()).Style(style.FontSize(12))
								ui.Text(s.trSig("Unlimited")).Style(style.FontSize(11.5), style.FontWeight(580), style.SingleLine(true))
							})
						}, func() {
							ui.Show(func() bool { q := quota(); return q != nil && q.Credits != "" }, func() {
								ui.Row().Style(
									style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(7), style.Align(style.Center),
									style.Background(s.palColor(func(p palette) style.Color { return p.Surface })),
								).Children(func() {
									ui.Icon(kubai.Coins()).Style(style.FontSize(12), style.TextColor(accent))
									ui.Text(s.trSig("Credits")).Style(style.FontSize(11.5), style.TextColor(muted), style.SingleLine(true))
									ui.Text(func() string {
										if q := quota(); q != nil {
											return q.Credits
										}
										return ""
									}).Style(style.Font(font), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(640), style.TextColor(darkInk), style.SingleLine(true))
								})
							})
						})
						if rt == "codex" {
							ui.Show(func() bool {
								_ = rx.codexQuotaResetRev.Get()
								a, _ := account()
								q := quota()
								return q != nil && q.ResetCredits > 0 || s.codexQuotaReset.request.MatchesAccount(&a)
							}, func() {
								ui.Dynamic(func() {
									a, _ := account()
									s.codexQuotaResetButton(s.palPeek(), &a, quota())
								})
							})
						} else {
							ui.Show(func() bool { q := quota(); return q != nil && q.ResetCredits > 0 }, func() {
								ui.Text(func() string {
									if q := quota(); q != nil {
										return fmt.Sprintf("%s ×%d", s.trSig("Quota resets")(), q.ResetCredits)
									}
									return ""
								}).Style(style.Font(font), style.FontFeatures("tnum"), style.FontSize(11.5), style.TextColor(muted), style.SingleLine(true))
							})
						}
						ui.Show(func() bool { return manualQuota() && hasBuckets() }, func() {
							s.settingsQuotaRefreshButton("settings-refresh-quota-"+rt, "Refresh quota", rt, probing)
						})
					})
				})
			})

			s.renderNativeOAuthJobBanner(s.palPeek(), "rt-oauth-banner-"+rt, rt)
			s.quotaQueryShimmerBarOn(s.pal, "rt-quota-shimmer-"+rt, probing, s.reduceMotion, 0, 0)
			s.animatedDisclosure("rt-quota-note-"+rt, func() bool { return note() != "" }, s.reduceMotion, func() {
				ui.Text(func() string {
					text := s.trSig(note())()
					if text != "" && hasBuckets() {
						text += " · " + s.trSig("Last fetched quota")()
					}
					return text
				}).Style(
					style.Width(style.Fill), style.Padding(10, 18), style.FontSize(12),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
				)
			})

			s.animatedDisclosure("rt-quota-buckets-"+rt, hasBuckets, s.reduceMotion, func() {
				s.settingsQuotaBuckets(rt, quota, reveal, narrow)
			})
			ui.Show(tokenNote, func() {
				ui.Row().Style(style.Width(style.Fill), style.Padding(11, 18), style.Gap(7), style.Align(style.Center), style.TextColor(subtle)).Children(func() {
					ui.Icon(kubai.Info()).Style(style.FontSize(12.5), style.NoShrink(true))
					ui.Text(s.trSig("No fixed quota window reported for custom endpoint / token auth.")).
						Style(style.FontSize(12), style.Grow(1), style.MinWidth(0))
				})
			}, func() {
				s.animatedDisclosure("rt-manual-empty-"+rt, func() bool { return manualQuota() && !hasBuckets() }, s.reduceMotion, func() {
					ui.Row().Style(
						style.Width(style.Fill), style.Padding(12, 18), style.Gap(10), style.Align(style.Center),
						runtimeSettingsCompactRow(func() bool { return narrow }),
					).Children(func() {
						ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(8), style.Align(style.Center)).Children(func() {
							ink := s.palColor(func(p palette) style.Color {
								if probing() {
									return p.Accent
								}
								return p.TextMuted
							})
							s.quotaSpinnerIcon(13, ink, probing, kubai.Gauge(), s.reduceMotion)
							ui.Text(func() string {
								if probing() {
									_ = rx.language.Get()
									return s.queryingQuotaLabel()
								}
								return s.trSig("Quota syncs on startup and randomly as tasks progress.")()
							}).Style(style.FontSize(12), style.TextColor(ink), style.Grow(1), style.MinWidth(0))
						})
						s.settingsQuotaRefreshButton("settings-check-quota-"+rt, "Check quota", rt, probing)
					})
				})
				s.animatedDisclosure("rt-other-probing-"+rt, func() bool {
					return !manualQuota() && !hasBuckets() && probing()
				}, s.reduceMotion, func() {
					ui.Row().Style(style.Width(style.Fill), style.Padding(12, 18), style.Gap(8), style.Align(style.Center)).Children(func() {
						s.quotaSpinnerIcon(13, accent, probing, kubai.Gauge(), s.reduceMotion)
						ui.Text(func() string { _ = rx.language.Get(); return s.queryingQuotaLabel() }).
							Style(style.FontSize(12), style.TextColor(accent), style.Grow(1), style.MinWidth(0))
					})
				})
			})
		})
	})
}

func (s *desktop) settingsQuotaRefreshButton(key, label, rt string, probing func() bool) {
	settingsGlassButton(s.pal, key, func() string {
		if probing() {
			_ = s.rxInit().language.Get()
			return s.queryingShortLabel()
		}
		return s.trSig(label)()
	}, kubai.RefreshCw(), true, probing, false, func() { s.probeManualQuota(rt) })
}

func (s *desktop) settingsQuotaBuckets(rt string, quota func() *agent.QuotaInfo, reveal *quotaRevealHandle, narrow bool) {
	type group struct {
		name  string
		index int
	}
	groups := ui.NewMemoFunc(func() []group {
		var result []group
		seen := make(map[string]bool)
		if q := quota(); q != nil {
			for _, b := range q.Buckets {
				name := strings.TrimSpace(b.Group)
				if !seen[name] {
					seen[name] = true
					result = append(result, group{name, len(result)})
				}
			}
		}
		return result
	}, slices.Equal)
	ui.Column().Key("rt-quota-buckets-inner-"+rt).Style(
		style.Width(style.Fill), style.Padding(14, 18, 16, 18), style.Gap(14),
		ui.LiveOpacity(func() float32 { return 0.18 + 0.82*reveal.RevealProg.Get() }),
		ui.LivePose(func() style.Transform { return style.Transform{Y: (1 - reveal.RevealProg.Get()) * 8} }),
	).Children(func() {
		ui.For(groups.Get, func(g group) string { return g.name }, func(g group) {
			bucketList := ui.NewMemoFunc(func() []agent.QuotaBucket {
				var result []agent.QuotaBucket
				if q := quota(); q != nil {
					for _, b := range q.Buckets {
						if strings.TrimSpace(b.Group) == g.name {
							result = append(result, b)
						}
					}
				}
				return result
			}, slices.Equal)
			buckets := bucketList.Get
			ui.Column().Key(fmt.Sprintf("quota-grp-%s-%d", rt, g.index)).Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
				if g.name != "" {
					ui.Show(func() bool { return len(groups.Get()) > 1 }, func() {
						ui.Row().Style(
							style.Gap(6), style.Align(style.Center),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						).Children(func() {
							ui.Icon(kubai.Layers()).Style(style.FontSize(12), style.NoShrink(true))
							ui.Text(s.trSig(g.name)).Style(style.FontSize(12), style.FontWeight(600), style.SingleLine(true))
						})
					})
				}
				cols := 2
				if narrow {
					cols = 1
				}
				ui.For(func() []int {
					list := buckets()
					rows := make([]int, (len(list)+cols-1)/cols)
					for i := range rows {
						rows[i] = i * cols
					}
					return rows
				}, func(start int) int { return start }, func(start int) {
					ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
						for idx := start; idx < start+cols; idx++ {
							ui.Show(func() bool { return idx < len(buckets()) }, func() {
								s.quotaBucketTile(func() agent.QuotaBucket {
									list := buckets()
									if idx < len(list) {
										return list[idx]
									}
									return agent.QuotaBucket{}
								}, fmt.Sprintf("qb-%s-%d-%d", rt, g.index, idx), idx, reveal.EnterAt.Get)
							})
						}
					})
				})
			})
		})
	})
}

func (s *desktop) quotaBucketTile(bucket func() agent.QuotaBucket, key string, seq int, enterAt func() time.Time) {
	remaining := func() float32 { return 100 - clampF32(float32(bucket().UsedPercent), 0, 100) }
	fill := s.palColor(func(p palette) style.Color {
		switch pct := remaining(); {
		case pct < 10:
			return p.Danger
		case pct < 30:
			return p.Warning
		default:
			return p.Success
		}
	})
	font := func() string { return s.pal().CodeFont }
	subtle := s.palColor(func(p palette) style.Color { return p.TextSubtle })
	ui.Column().Key(key).Style(
		style.Grow(1), style.MinWidth(0), style.Padding(11, 13), style.Gap(8), style.Radius(radiusCard), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(settingsGlassTint(p, 0.42, 0.34)), style.BorderColor(p.BorderSubtle), p.TransitionAttr)
		}),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Text(func() string {
				_ = s.rxInit().language.Get()
				return s.quotaWindowLabel(bucket())
			}).Style(
				style.FontSize(12.5), style.FontWeight(580), style.SingleLine(true), style.Grow(1), style.MinWidth(0),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Text(func() string {
				if pct := int(math.Round(float64(remaining()))); pct > 0 {
					return fmt.Sprintf("%s %d%%", s.trSig("Remaining")(), pct)
				}
				return s.trSig("Credits depleted")()
			}).Style(
				style.Font(font), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(640),
				style.TextColor(fill), style.SingleLine(true), style.NoShrink(true),
			)
		})
		animatedFluidFuelBarReactive(key+"-bar", 6, remaining, enterAt, time.Duration(seq)*55*time.Millisecond, fill,
			s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.16) }),
			func() bool { return s.reduceMotion() || s.themeWaveActive() })
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Text(func() string {
				_ = s.rxInit().language.Get()
				return fmt.Sprintf(s.trPair("%d%% used", "已使用 %d%%"), int(math.Round(float64(100-remaining()))))
			}).Style(style.Font(font), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(subtle), style.SingleLine(true))
			ui.Spacer()
			reset := func() string {
				_ = s.rxInit().language.Get()
				return s.formatQuotaReset(bucket().ResetsAt)
			}
			ui.Show(func() bool { return reset() != "" }, func() {
				ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Icon(kubai.Clock()).Style(style.FontSize(10.5), style.TextColor(subtle), style.NoShrink(true))
					ui.Text(reset).Style(style.Font(font), style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
				})
			})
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

func (s *desktop) installActionButtons(rt string, installed bool, latest string) {
	rx := s.rxInit()
	label := s.trSig("Install now")
	icon := kubai.Download()
	if installed {
		label = func() string { return s.trSig("Update to")() + " v" + latest }
		icon = kubai.ArrowUpCircle()
	}
	disabled := func() bool { return !rx.connected.Get() }
	ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		lobeBtn(s.pal, "install-btn-"+rt, label, btnOpts{
			Variant: action.Primary, Size: ltheme.Small, Icon: icon, DisabledFn: disabled,
		}).OnClick(func() { s.startInstallAction(rt, "", installed) })
		ui.Show(func() bool {
			_ = rx.settingsRev.Get()
			return len(s.installOptions[rt]) > 1
		}, func() {
			method := ui.NewSignal("")
			ui.DynamicOn(func() string { return rx.language.Get() }, func(_ string) {
				label := s.tr("Install method")
				glassSelectField(s.pal, method, label, func() []field.SelectOption {
					_ = rx.settingsRev.Get()
					available := s.installOptions[rt]
					options := make([]field.SelectOption, 0, len(available))
					for _, option := range available {
						name := s.installMethodLabel(option.ID)
						if option.Recommended {
							name += " (" + s.tr("Recommended") + ")"
						}
						if !option.Available {
							name += " · " + s.tr("Unavailable")
						}
						options = append(options, field.SelectOption{Value: option.ID, Label: name, Icon: kubai.Download(), Disabled: !option.Available})
					}
					return options
				}).Key("install-method-menu-" + rt + "-trigger").Disabled(disabled).OnChange(func() {
					chosen := method.Peek()
					method.Set("")
					if chosen != "" {
						s.startInstallAction(rt, chosen, installed)
					}
				})
			})
		})
	})
}

func (s *desktop) installJobPanel(rt string, job func() app.InstallJob) {
	color := func(p palette) (bg, border, ink style.Color) {
		switch job().State {
		case app.InstallSucceeded:
			return p.SuccessSurface, p.Success.Alpha(0.32), p.Success
		case app.InstallFailed:
			return p.DangerSurface.Alpha(0.65), p.Danger.Alpha(0.32), p.Danger
		case app.InstallCancelled:
			return p.WarningSurface, p.Warning.Alpha(0.32), p.Warning
		default:
			return p.AccentSurface.Alpha(0.60), p.Accent.Alpha(0.28), p.Accent
		}
	}
	ink := s.palColor(func(p palette) style.Color { _, _, fg := color(p); return fg })
	muted := s.palColor(func(p palette) style.Color { return p.TextMuted })
	font := func() string { return s.pal().CodeFont }
	running := func() bool { return job().State == app.InstallRunning }
	headline := func() string {
		_ = s.rxInit().language.Get()
		current := job()
		isUpdate := current.Action == "update"
		verb := "Installing"
		if isUpdate {
			verb = "Updating"
		}
		switch current.State {
		case app.InstallSucceeded:
			verb = "installed successfully"
			if isUpdate {
				verb = "updated successfully"
			}
			text := runtimeName(rt) + " " + s.tr(verb)
			if current.Version != "" {
				text += " · " + current.Version
			}
			return text
		case app.InstallFailed:
			verb = "installation failed"
			if isUpdate {
				verb = "update failed"
			}
		case app.InstallCancelled:
			verb = "installation cancelled"
			if isUpdate {
				verb = "update cancelled"
			}
		default:
			text := s.tr(verb) + " " + runtimeName(rt)
			if current.Method != "" {
				text += " (" + s.installMethodLabel(current.Method) + ")"
			}
			return text + "…"
		}
		return runtimeName(rt) + " " + s.tr(verb)
	}

	ui.Column().Key("install-panel-"+rt).Style(
		style.Width(style.Fill), style.Padding(10, 12), style.Gap(8), style.Radius(radiusCard), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, border, _ := color(p)
			return style.Of(style.Background(bg), style.BorderColor(border))
		}),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Show(running, func() {
				paintSpinningIcon("install-spin-"+rt, kubai.LoaderCircle(), 15, 15, ink, time.Second, s.reduceMotion)
			}, func() {
				ui.Icon(func() *ui.SVG {
					switch job().State {
					case app.InstallSucceeded:
						return kubai.CircleCheck()
					case app.InstallFailed:
						return kubai.TriangleAlert()
					default:
						return kubai.Info()
					}
				}).Style(style.FontSize(15), style.TextColor(ink), style.NoShrink(true))
			})
			ui.Text(headline).Style(
				style.FontSize(12.5), style.FontWeight(560), style.Grow(1), style.MinWidth(0),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Show(func() bool {
				return job().State == app.InstallFailed || job().State == app.InstallCancelled
			}, func() {
				lobeBtn(s.pal, "retry-install-"+rt, s.trSig("Retry"), btnOpts{Size: ltheme.Small, Icon: kubai.RefreshCw()}).OnClick(func() {
					current := ui.Untrack(job)
					s.startInstallAction(rt, current.Method, current.Action == "update")
				})
			})
			ui.Show(func() bool { return !running() }, func() {
				ui.ButtonBase().Key("dismiss-install-"+rt).Label(s.trSig("Dismiss")).Style(
					style.Width(22), style.Height(22), style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
					style.NoShrink(true), style.Cursor(style.CursorPointer), style.TextColor(muted),
					s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }),
				).Children(func() {
					ui.Icon(kubai.X()).Style(style.FontSize(12))
				}).OnClick(func() { s.dismissInstallJob(rt) })
			})
		})
		ui.Show(func() bool { j := job(); return j.State == app.InstallFailed && j.Message != "" }, func() {
			ui.Text(func() string { return job().Message }).Style(style.FontSize(11.5), style.TextColor(muted)).Selectable()
		})
		ui.Show(func() bool { j := job(); return j.State == app.InstallSucceeded && j.BinaryPath != "" }, func() {
			ui.Text(func() string { return job().BinaryPath }).Style(
				style.Font(font), style.FontSize(11), style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"),
			).Selectable()
		})
		output := func() string { return strings.TrimSpace(job().Output) }
		ui.Show(func() bool {
			state := job().State
			return (state == app.InstallRunning || state == app.InstallFailed) && output() != ""
		}, func() {
			ui.ScrollView().Key("install-log-"+rt).Style(
				style.MaxHeight(120), style.Width(style.Fill), style.Radius(6),
				style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })),
			).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
				ui.Text(output).Style(
					style.Padding(8, scrollbarGutter, 8, 10), style.Font(font), style.FontSize(11), style.LineHeight(1.45), style.TextColor(muted),
				).Selectable()
			})
		})
	})
}

func (s *desktop) settingsRuntimesFooter(padX, maxW func() float32) {
	rx := s.rxInit()
	dirty := ui.NewMemo(func() bool {
		_ = rx.settingsRev.Get()
		return s.settingsDirty()
	})
	invalid := ui.NewMemo(func() bool {
		_ = rx.settingsRev.Get()
		rt := s.activeSettingsRuntime()
		_, envErr := agent.ParseEnvLines(s.settingsEnvText[rt])
		_, extraErr := agent.SplitArgs(s.settingsDraft.ConfigFor(rt).ExtraArgs)
		return envErr != nil || extraErr != nil
	})
	saving := func() bool { _ = rx.settingsRev.Get(); return s.settingsSaving }
	disabled := func() bool {
		_ = rx.settingsRev.Get()
		return invalid.Get() || saving() || (!dirty.Get() && !s.settingsSaved && s.settingsLoaded)
	}
	ui.Watch(func() string { _ = rx.settingsRev.Get(); return s.settingsErr }, func(err, _ string) {
		if err != "" {
			s.settingsErr = ""
			s.pushErrorToast(err)
		}
	})
	reset := func() { s.resetRuntimeDraft(ui.Untrack(s.activeSettingsRuntime)) }
	ui.Row().Key("settings-rt-footer").Style(
		style.Width(style.Fill), style.NoShrink(true), style.Justify(style.Center),
		style.Dynamic(func() style.Attr { return style.Padding(12, padX()) }),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })), style.BorderWidth(1, 0, 0, 0),
	).MaterialFunc(func() ui.Material {
		p := s.pal()
		return translucentGlassMaterial(p, settingsRailBase(p), 0.56, 0.50)
	}).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.MaxWidth(maxW), style.MinWidth(0), style.Gap(10), style.Align(style.Center)).Children(func() {
			ui.Show(dirty.Get, func() {
				warning := s.palColor(func(p palette) style.Color { return p.Warning })
				ui.Box().Style(style.Width(7), style.Height(7), style.Radius(4), style.Background(warning), style.NoShrink(true))
				ui.Text(s.trSig("Unsaved changes")).Style(style.FontSize(12), style.FontWeight(540), style.TextColor(warning), style.Grow(1))
			}, func() {
				ui.Text(s.trSig("Changes apply immediately to new turns after saving.")).Style(
					style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.Grow(1),
				)
			})
			ui.DynamicOn(s.activeSettingsRuntime, func(rt string) {
				ui.Show(func() bool { return s.pal().Nebula }, func() {
					nebulaSecondaryButton(s.pal, "reset-rt-"+rt, s.trSig("Reset"), kubai.RotateCcw(), 28, false, reset)
					nebulaGradientButton(s.pal, "save-runtime-settings", s.trSig("Save & apply"), kubai.Save(), 28, disabled, s.saveRuntimeSettings)
				}, func() {
					lobeBtn(s.pal, "reset-rt-"+rt, s.trSig("Reset"), btnOpts{Size: ltheme.Small, Icon: kubai.RotateCcw()}).OnClick(reset)
					lobeBtn(s.pal, "save-runtime-settings", s.trSig("Save & apply"), btnOpts{
						Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Save(), LoadingFn: saving, DisabledFn: disabled,
					}).OnClick(s.saveRuntimeSettings)
				})
			})
		})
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

func (s *desktop) permissionModeBadge(_ palette, mode domain.PermissionMode) {
	mode = domain.NormalizePermissionMode(mode)
	ui.Row().Style(
		style.Height(20), style.Padding(0, 7), style.Gap(4), style.Radius(999),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			if mode == domain.ModeAuto || mode == domain.ModeAutoAcceptEdits {
				return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.32)), style.TextColor(p.Accent))
			}
			return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle), style.TextColor(p.TextMuted))
		}),
	).Children(func() {
		ui.Icon(permissionModeIcon(mode)).Style(style.FontSize(11), style.NoShrink(true))
		ui.Text(func() string {
			_ = s.rxInit().language.Get()
			return s.permissionModeFullLabel(mode)
		}).Style(style.FontSize(10.5), style.FontWeight(550), style.SingleLine(true))
	})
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
