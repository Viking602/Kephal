package ui

import (
	"fmt"
	"path/filepath"
	"strings"

	"akivli/internal/app"
	"akivli/internal/domain"
	"akivli/internal/ipc"
	agent "akivli/internal/runtime"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func (s *desktop) settingsView(c *ui.Context, p palette, narrow bool) {
	s.ensureSettingsInit()
	bar := c.TitleBar()
	headerH := max(bar.Height, 46)
	leftPad := float32(14)
	if bar.Left > 0 {
		leftPad = max(leftPad, bar.Left+10)
	}
	rightPad := float32(16)
	if bar.Right > 0 {
		rightPad = max(rightPad, bar.Right+10)
	}

	if narrow {
		ui.Column(c.Key("settings-workspace")).Fill().MinWidth(0).MinHeight(0).Background(p.Canvas).Children(func() {
			ui.Row(c).Height(headerH).Padding(0, rightPad, 0, leftPad).Gap(10).AlignItems(ui.Center).Shrink(0).
				Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).DragWindow().Children(func() {
				s.settingsBackButton(c, p)
				ui.Text(c, s.tr("Settings")).FontSize(14).FontWeight(620).TextColor(p.Text).SingleLine()
				ui.Spacer(c)
				if s.settingsTab == 1 {
					lobeBtn(c, p, "settings-probe-top", s.tr("Refresh status"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    lucide.RefreshCw(),
						Loading: s.probing,
					}).OnClick(s.probe)
				}
				display.Hotkey(c, "esc", display.HotkeyProps{Compact: true, Size: ltheme.Small, Variant: display.HotkeyBorderless})
			})
			s.noticeBar(c, p)
			ui.Row(c).Padding(10, 14).Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Shrink(0).Children(func() {
				action.Segmented(c.Key("settings-narrow-tabs"), &s.settingsTab, []string{
					s.tr("Appearance"),
					s.tr("Agents"),
					s.tr("Shortcuts"),
					s.tr("Daemon"),
				}, action.SegmentedProps{Block: true, Size: ltheme.Small})
			})
			s.settingsContent(c, p, true)
		})
		return
	}

	// Desktop two-column settings shell (T3 Code × Cindy × Synara):
	// full-height left navigation rail + frameless right breadcrumb/content column.
	ui.Row(c.Key("settings-workspace")).Fill().MinWidth(0).MinHeight(0).AlignItems(ui.Stretch).Background(p.Canvas).Children(func() {
		s.settingsNavRail(c, p, headerH, leftPad)

		ui.Column(c).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Background(p.Canvas).Children(func() {
			// Clean top breadcrumb header (T3 Code style) with drag region and contextual actions
			ui.Row(c).Height(headerH).Padding(0, rightPad, 0, 24).Gap(8).AlignItems(ui.Center).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).DragWindow().Children(func() {
				ui.Text(c, s.tr("Settings")).FontSize(12.5).TextColor(p.TextSubtle).SingleLine()
				ui.Text(c, "/").FontSize(12.5).TextColor(p.TextSubtle).SingleLine()
				ui.Text(c, s.settingsTabTitle(s.settingsTab)).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine()

				ui.Spacer(c)

				closeBtn := ui.ButtonBase(c.Key("close-settings-x")).Label(s.tr("Back to workbench")).
					Height(26).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(uiButtonTransition)
				if closeBtn.Hovered() {
					closeBtn.Background(p.SurfaceHover)
				}
				closeBtn.Children(func() {
					display.Hotkey(c, "esc", display.HotkeyProps{Compact: true, Size: ltheme.Small, Variant: display.HotkeyBorderless})
					ui.Icon(c, lucide.X()).FontSize(14).TextColor(p.TextMuted).Shrink(0)
				}).OnClick(func() { s.settings = false })
			})

			s.noticeBar(c, p)
			s.settingsContent(c, p, false)
		})
	})
}

func (s *desktop) settingsBackButton(c *ui.Context, p palette) {
	back := ui.ButtonBase(c.Key("close-settings")).Label(s.tr("Back to workbench")).Size(28, 28).
		Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
	if back.Hovered() {
		back.Background(p.SidebarRowHover)
	}
	back.Children(func() {
		ui.Icon(c, lucide.ArrowLeft()).FontSize(16).TextColor(p.TextMuted)
	}).OnClick(func() { s.settings = false })
}

func (s *desktop) settingsTabTitle(tab int) string {
	switch tab {
	case 0:
		return s.tr("General & Appearance")
	case 1:
		return s.tr("Agent providers")
	case 2:
		return s.tr("Shortcuts")
	default:
		return s.tr("Local & Storage")
	}
}

func (s *desktop) settingsNavRail(c *ui.Context, p palette, headerH, leftPad float32) {
	readyCount := len(s.availableRuntimes())

	type navEntry struct {
		idx       int
		label     string
		icon      *ui.SVG
		badge     string
		statusDot bool
	}
	type navGroup struct {
		title string
		items []navEntry
	}
	groups := []navGroup{
		{
			title: s.tr("App"),
			items: []navEntry{
				{idx: 0, label: s.tr("General & Appearance"), icon: lucide.Palette()},
				{idx: 2, label: s.tr("Shortcuts"), icon: lucide.Keyboard()},
			},
		},
		{
			title: s.tr("Agents"),
			items: []navEntry{
				{idx: 1, label: s.tr("Agent providers"), icon: lucide.Bot(), badge: fmt.Sprintf("%d/3", readyCount)},
			},
		},
		{
			title: s.tr("Local & System"),
			items: []navEntry{
				{idx: 3, label: s.tr("Local & Storage"), icon: lucide.Server(), statusDot: true},
			},
		},
	}

	ui.Column(c.Key("settings-nav-rail")).Width(232).Shrink(0).FillHeight().
		Background(p.Sidebar).BorderWidth(0, 1, 0, 0).BorderColor(p.SidebarBorder).Children(func() {
		// Top integrated header inside rail (Cindy style: back arrow + Settings title)
		ui.Row(c).Height(headerH).Padding(0, 12, 0, leftPad).Gap(8).AlignItems(ui.Center).Shrink(0).
			DragWindow().Children(func() {
			s.settingsBackButton(c, p)
			ui.Text(c, s.tr("Settings")).FontSize(15).FontWeight(630).TextColor(p.Text).SingleLine()
		})

		// Grouped navigation sections (Synara / T3 Code style)
		ui.Column(c).Grow(1).MinHeight(0).Padding(8, 10, 10, 10).Gap(14).Children(func() {
			for _, g := range groups {
				grp := g
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					ui.Text(c, grp.title).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 10, 4, 10)
					for _, it := range grp.items {
						entry := it
						active := s.settingsTab == entry.idx
						btn := ui.ButtonBase(c.Key(fmt.Sprintf("settings-nav-%d", entry.idx))).Label(entry.label).
							FillWidth().Height(33).Padding(0, 10).Gap(9).Radius(8).
							Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
						switch {
						case active:
							btn.Background(p.SidebarRowSelected)
						case btn.Hovered():
							btn.Background(p.SidebarRowHover)
						default:
							btn.Background(ui.Transparent)
						}
						btn.Children(func() {
							iconColor := p.IconMuted
							textColor := p.TextMuted
							weight := 500
							if active {
								iconColor = p.Text
								textColor = p.Text
								weight = 600
							}
							ui.Icon(c, entry.icon).FontSize(15).TextColor(iconColor).Shrink(0)
							ui.Text(c, entry.label).FontSize(13).FontWeight(weight).TextColor(textColor).SingleLine().Grow(1).MinWidth(0)
							if entry.badge != "" {
								ui.Text(c, entry.badge).Font("monospace").FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).
									Padding(1, 5).Radius(5).Background(p.Surface).SingleLine().Shrink(0)
							}
							if entry.statusDot {
								dotCol := p.Danger
								if s.starting {
									dotCol = p.Warning
								} else if s.connected {
									dotCol = p.Success
								}
								ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
							}
						}).OnClick(func() { s.settingsTab = entry.idx })
					}
				})
			}
		})

		// Quiet frameless local daemon status strip at bottom of Settings nav (lives in Settings, never the main sidebar)
		foot := ui.ButtonBase(c.Key("settings-nav-daemon-foot")).Label(s.tr("Local & Storage")).
			FillWidth().Height(36).Padding(0, 14).Gap(7).AlignItems(ui.Center).Shrink(0).
			BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if foot.Hovered() {
			foot.Background(p.SidebarRowHover)
		}
		foot.Children(func() {
			dotCol := p.Danger
			statusTxt := s.tr("Disconnected")
			if s.starting {
				dotCol = p.Warning
				statusTxt = s.tr("Connecting")
			} else if s.connected {
				dotCol = p.Success
				statusTxt = s.tr("Local connected")
			}
			ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
			ui.Text(c, statusTxt).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Grow(1).MinWidth(0)
			ui.Text(c, "v0.1.0").Font("monospace").FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}).OnClick(func() { s.settingsTab = 3 })
	})
}

func (s *desktop) settingsContent(c *ui.Context, p palette, narrow bool) {
	padX := float32(32)
	if narrow {
		padX = 16
	}
	maxW := float32(720)
	if s.settingsTab == 1 {
		maxW = 920
	}
	ui.Column(c).Grow(1).FillHeight().MinHeight(0).MinWidth(0).Children(func() {
		ui.Scroll(c.Key("settings-scroll")).Grow(1).FillHeight().MinHeight(0).MinWidth(0).FillWidth().Children(func() {
			ui.Column(c).FillWidth().AlignItems(ui.Center).Padding(24, padX, 32, padX).Children(func() {
				ui.Column(c).FillWidth().MaxWidth(maxW).MinWidth(0).Gap(20).Children(func() {
					switch s.settingsTab {
					case 0:
						s.settingsAppearancePage(c, p, narrow)
					case 1:
						s.settingsRuntimesPage(c, p, narrow)
					case 2:
						s.settingsShortcutsPage(c, p)
					default:
						s.settingsDaemonPage(c, p)
					}
				})
			})
		})
		if s.settingsTab == 1 {
			s.settingsRuntimesFooter(c, p, padX, maxW)
		}
	})
}

func (s *desktop) settingsPageHeading(c *ui.Context, p palette, title, subtitle string) {
	ui.Column(c).Gap(4).Children(func() {
		ui.Text(c, title).FontSize(20).FontWeight(650).TextColor(p.Text)
		if subtitle != "" {
			ui.Text(c, subtitle).FontSize(13).LineHeight(1.5).TextColor(p.TextMuted)
		}
	})
}

// settingsSectionCard mirrors Synara/Cindy/T3 Code's grouped settings card:
// section label sits outside the card; rows inside stack with 1px inset hairlines.
func (s *desktop) settingsSectionCard(c *ui.Context, p palette, title string, build func()) {
	ui.Column(c).FillWidth().Gap(8).Children(func() {
		if title != "" {
			ui.Text(c, title).FontSize(12).FontWeight(600).TextColor(p.TextMuted).Padding(0, 2)
		}
		ui.Column(c).FillWidth().Radius(12).Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Clip().Children(build)
	})
}

func (s *desktop) settingsRow(c *ui.Context, p palette, title, desc string, divider bool, control func()) {
	ui.Column(c).FillWidth().Children(func() {
		ui.Row(c).FillWidth().Padding(14, 16).Gap(16).AlignItems(ui.Center).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, title).FontSize(13.5).FontWeight(550).TextColor(p.Text)
				if desc != "" {
					ui.Text(c, desc).FontSize(12).LineHeight(1.42).TextColor(p.TextMuted)
				}
			})
			if control != nil {
				control()
			}
		})
		if divider {
			ui.Row(c).FillWidth().Padding(0, 16).Children(func() {
				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
			})
		}
	})
}

// Tab 0: General & Appearance
func (s *desktop) settingsAppearancePage(c *ui.Context, p palette, narrow bool) {
	s.settingsPageHeading(c, p, s.tr("General & Appearance"),
		s.tr("Customize visual theme presets, light or dark mode, language, and default workspace behavior."))

	// Theme Presets with mini workbench visual previews
	ui.Column(c).FillWidth().Gap(8).Children(func() {
		ui.Text(c, s.tr("Theme")).FontSize(12).FontWeight(600).TextColor(p.TextMuted).Padding(0, 2)
		row := ui.Row(c).FillWidth().Gap(10)
		if narrow {
			row.Wrap()
		}
		row.Children(func() {
			for _, preset := range themePresets {
				pr := preset
				active := s.prefs.Theme == pr.ID || (s.prefs.Theme == "" && pr.ID == "t3-code")
				pp := resolvePalette(pr.ID, p.Dark, ui.Preferences{})

				card := ui.ButtonBase(c.Key("theme-"+pr.ID)).Label(pr.Name).
					Column().AlignItems(ui.Stretch).Padding(8).Gap(8).Radius(12).
					Cursor(ui.CursorPointer).Transition(uiButtonTransition)
				if narrow {
					card.Width(132)
				} else {
					card.Grow(1).Basis(0)
				}
				switch {
				case active:
					card.Background(p.AccentSurface).Border(1.5, p.Accent)
				case card.Hovered():
					card.Background(p.SurfaceHover).Border(1, p.BorderStrong)
				default:
					card.Background(p.SurfaceRaised).Border(1, p.BorderSubtle)
				}
				card.Children(func() {
					ui.Row(c).FillWidth().Height(48).Radius(7).Background(pp.Canvas).
						Border(1, pp.Border).Clip().Children(func() {
						ui.Column(c).Width(30).FillHeight().Background(pp.Sidebar).
							BorderWidth(0, 1, 0, 0).BorderColor(pp.SidebarBorder).Padding(6, 5).Gap(4).Children(func() {
							ui.Box(c).FillWidth().Height(5).Radius(2).Background(pp.Accent.Alpha(0.75))
							ui.Box(c).FillWidth().Height(4).Radius(2).Background(pp.Border)
							ui.Box(c).Width(14).Height(4).Radius(2).Background(pp.BorderSubtle)
						})
						ui.Column(c).Grow(1).FillHeight().Padding(7, 7).Gap(5).Children(func() {
							ui.Box(c).Width(34).Height(5).Radius(2.5).Background(pp.TextMuted.Alpha(0.35))
							ui.Box(c).FillWidth().Height(5).Radius(2.5).Background(pp.Border)
							ui.Spacer(c)
							ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
								ui.Box(c).Width(16).Height(6).Radius(3).Background(ui.Hex(pr.Swatch))
							})
						})
					})

					ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(0, 2).Children(func() {
						ui.Box(c).Size(9, 9).Radius(5).Background(ui.Hex(pr.Swatch)).Shrink(0)
						ui.Text(c, pr.Name).FontSize(12).FontWeight(560).TextColor(p.Text).SingleLine().Grow(1)
						if active {
							ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
						}
					})
				}).OnClick(func() { s.prefs.Theme = pr.ID })
			}
		})
	})

	// Interface card
	s.settingsSectionCard(c, p, s.tr("Interface"), func() {
		s.settingsRow(c, p, s.tr("Appearance"), s.tr("Choose light, dark, or follow your OS appearance."), true, func() {
			modes := []string{"system", "light", "dark"}
			modeIdx := 0
			for i, m := range modes {
				if s.prefs.Appearance == m {
					modeIdx = i
				}
			}
			seg := action.Segmented(c.Key("appearance-seg"), &modeIdx, []string{
				s.tr("System"), s.tr("Light"), s.tr("Dark"),
			}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() {
				s.prefs.Appearance = modes[modeIdx]
			}
		})

		s.settingsRow(c, p, s.tr("Language"), s.tr("Display language for workbench labels and dialogs."), false, func() {
			langs := []string{"zh-Hans", "en"}
			langIdx := 0
			if s.prefs.Language == "en" {
				langIdx = 1
			}
			seg := action.Segmented(c.Key("language-seg"), &langIdx, []string{"简体中文", "English"}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() {
				s.prefs.Language = langs[langIdx]
			}
		})
	})

	// Workspace defaults card
	s.settingsSectionCard(c, p, s.tr("Workspace defaults"), func() {
		s.settingsRow(c, p, s.tr("Diff view layout"), s.tr("Choose unified inline diffs or side-by-side split diffs."), true, func() {
			diffIdx := 0
			if s.prefs.DiffSplit {
				diffIdx = 1
			}
			seg := action.Segmented(c.Key("diff-layout-seg"), &diffIdx, []string{
				s.tr("Unified diff"), s.tr("Split diff"),
			}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() {
				s.prefs.DiffSplit = diffIdx == 1
			}
		})

		s.settingsRow(c, p, s.tr("Settled sessions section"), s.tr("Control whether the Settled group in the sidebar starts expanded or collapsed."), false, func() {
			colIdx := 0
			if s.prefs.SettledCollapsed {
				colIdx = 1
			}
			seg := action.Segmented(c.Key("settled-default-seg"), &colIdx, []string{
				s.tr("Expanded"), s.tr("Collapsed"),
			}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() {
				s.prefs.SettledCollapsed = colIdx == 1
			}
		})
	})
}

// Tab 1: Agent Providers — T3 Code & Cindy Master-Detail Split Card
func (s *desktop) settingsRuntimesPage(c *ui.Context, p palette, narrow bool) {
	ui.Row(c).FillWidth().AlignItems(ui.End).Gap(16).Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
			ui.Text(c, s.tr("Agent providers")).FontSize(20).FontWeight(650).TextColor(p.Text)
			ui.Text(c, s.tr("Configure local Agent CLIs, installation, default permissions (including Bypass), models, and thinking levels.")).
				FontSize(13).LineHeight(1.5).TextColor(p.TextMuted)
		})
		if !narrow {
			lobeBtn(c, p, "settings-probe-top", s.tr("Refresh status"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    lucide.RefreshCw(),
				Loading: s.probing,
			}).OnClick(s.probe)
		}
	})

	rt := s.settingsRuntime
	if rt == "" {
		rt = "codex"
	}

	if narrow {
		// Compact horizontal provider switcher on narrow windows
		ui.Row(c).FillWidth().Gap(8).Children(func() {
			for _, id := range domain.KnownRuntimes {
				itemRT := id
				selected := rt == itemRT
				info := s.probes[itemRT]
				btn := ui.ButtonBase(c.Key("settings-rt-tab-"+itemRT)).Label(runtimeName(itemRT)).
					Grow(1).Basis(0).Height(38).Padding(0, 10).Gap(7).Radius(10).
					AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
				if selected {
					btn.Background(p.SurfaceRaised).Border(1.5, p.Accent)
				} else {
					btn.Background(p.Surface).Border(1, p.BorderSubtle)
				}
				btn.Children(func() {
					runtimeLogo(c, itemRT, 15)
					ui.Text(c, runtimeName(itemRT)).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
					dot := p.TextSubtle.Alpha(0.45)
					if info.Available {
						dot = p.Success
					}
					ui.Box(c).Size(6, 6).Radius(3).Background(dot).Shrink(0)
				}).OnClick(func() {
					s.settingsRuntime = itemRT
					s.settingsModelPopOpen = false
					s.installMethodMenu = false
					s.settingsErr = ""
				})
			}
		})

		ui.Column(c.Key("rt-editor-"+rt)).FillWidth().Radius(12).
			Background(p.SurfaceRaised).Border(1, p.Border).Clip().Children(func() {
			s.settingsProviderDetail(c, p, rt, true)
		})
		return
	}

	// Desktop two-column Master-Detail card (T3 Code ProviderSettingsPanel × Cindy ProvidersSection)
	ui.Row(c.Key("providers-master-detail")).FillWidth().AlignItems(ui.Stretch).Radius(12).
		Background(p.SurfaceRaised).Border(1, p.Border).Clip().Children(func() {
		// Left Master List: flat stacked provider rows with 1px hairline dividers
		ui.Column(c.Key("providers-master-list")).Width(226).Shrink(0).
			Background(p.Surface).BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
			for _, id := range domain.KnownRuntimes {
				itemRT := id
				info := s.probes[itemRT]
				cfg := s.settingsDraft.ConfigFor(itemRT)
				job := s.installJobs[itemRT]
				selected := rt == itemRT

				row := ui.ButtonBase(c.Key("settings-rt-tab-"+itemRT)).Label(runtimeName(itemRT)).
					FillWidth().Padding(13, 14, 13, 12).Gap(10).AlignItems(ui.Center).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).
					Cursor(ui.CursorPointer).Transition(uiButtonTransition)
				switch {
				case selected:
					row.Background(p.SurfaceRaised)
				case row.Hovered():
					row.Background(p.SurfaceHover)
				default:
					row.Background(ui.Transparent)
				}
				row.Children(func() {
					// Subtle left active indicator bar
					barCol := ui.Transparent
					if selected {
						barCol = p.Accent
					}
					ui.Box(c).Width(2.5).Height(26).Radius(2).Background(barCol).Shrink(0)

					ui.Box(c).Size(28, 28).Radius(7).Center().Shrink(0).
						Background(p.Canvas).Border(1, p.BorderSubtle).Children(func() {
						runtimeLogo(c, itemRT, 16)
					})

					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
							weight := 540
							if selected {
								weight = 630
							}
							ui.Text(c, runtimeName(itemRT)).FontSize(13.5).FontWeight(weight).TextColor(p.Text).SingleLine().Ellipsis("…")
							if info.Version != "" {
								ui.Text(c, shortVersionLabel(info.Version)).Font("monospace").FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(64)
							}
						})

						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
							switch {
							case job.State == app.InstallRunning:
								feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
								ui.Text(c, s.tr("Installing…")).FontSize(11.5).TextColor(p.Accent).SingleLine()
							case info.Available:
								ui.Box(c).Size(6, 6).Radius(3).Background(p.Success).Shrink(0)
								sub := s.tr("Ready") + " · " + s.permissionModeLabel(cfg.Mode)
								subCol := p.TextMuted
								if cfg.Mode == domain.ModeBypass {
									subCol = p.Warning
								}
								ui.Text(c, sub).FontSize(11.5).TextColor(subCol).SingleLine().Ellipsis("…")
							default:
								ui.Box(c).Size(6, 6).Radius(3).Background(p.TextSubtle.Alpha(0.45)).Shrink(0)
								ui.Text(c, s.tr("Not installed")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
							}
						})
					})
				}).OnClick(func() {
					s.settingsRuntime = itemRT
					s.settingsModelPopOpen = false
					s.installMethodMenu = false
					s.settingsErr = ""
				})
			}

			ui.Spacer(c)
		})

		// Right Detail Editor Column
		ui.Column(c.Key("rt-editor-"+rt)).Grow(1).MinWidth(0).Background(p.SurfaceRaised).Children(func() {
			s.settingsProviderDetail(c, p, rt, false)
		})
	})
}

func shortVersionLabel(v string) string {
	v = strings.TrimSpace(v)
	if idx := strings.IndexByte(v, ' '); idx > 0 {
		v = v[:idx]
	}
	return v
}

func (s *desktop) settingsProviderDetail(c *ui.Context, p palette, rt string, narrow bool) {
	info := s.probes[rt]
	cfg := s.settingsDraft.ConfigFor(rt)
	job := s.installJobs[rt]
	installOpts := s.installOptions[rt]
	envText := s.settingsEnvText[rt]
	parsedEnv, envErr := agent.ParseEnvLines(envText)
	_, extraErr := agent.SplitArgs(cfg.ExtraArgs)

	// 1. Provider Header & Status + In-App Install / Update
	ui.Column(c).FillWidth().Padding(16, 20).Gap(10).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(12).Children(func() {
			ui.Box(c).Size(36, 36).Radius(9).Center().Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				runtimeLogo(c, rt, 20)
			})
			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Text(c, runtimeName(rt)).FontSize(15.5).FontWeight(650).TextColor(p.Text)
					if info.Version != "" {
						ui.Text(c, info.Version).Font("monospace").FontSize(11).TextColor(p.TextMuted).
							Padding(1, 6).Radius(5).Background(p.Surface)
					}
					if info.Available {
						display.Tag(c, s.tr("Ready"), display.TagProps{Color: display.TagSuccess, Round: true, Size: ltheme.Small})
					} else if job.State != app.InstallRunning {
						display.Tag(c, s.tr("Not installed"), display.TagProps{Color: display.TagGray, Round: true, Size: ltheme.Small})
					}
				})
				pathText := info.Path
				if pathText == "" {
					pathText = s.tr("Not detected on PATH — install directly inside Akivili or pick an executable below.")
				}
				ui.Text(c, pathText).Font("monospace").FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Selectable()
			})

			switch {
			case job.State == app.InstallRunning:
				lobeBtn(c, p, "cancel-install-"+rt, s.tr("Cancel install"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    lucide.X(),
					Danger:  true,
				}).OnClick(func() { s.cancelInstall(rt) })
			case !info.Available:
				s.installActionButtons(c, p, rt, installOpts, false)
			default:
				s.installActionButtons(c, p, rt, installOpts, true)
			}
		})

		if job.State != "" && job.State != app.InstallIdle {
			s.installJobPanel(c, p, rt, job)
		}
	})

	// 2. Launch & Defaults Section (horizontal Cindy/T3/Synara rows)
	modeOptions := s.runtimeModeSpecs(rt)
	var activeModeSpec modeOptionSpec
	for _, opt := range modeOptions {
		if opt.mode == domain.NormalizePermissionMode(cfg.Mode) {
			activeModeSpec = opt
			break
		}
	}

	// Row A: Default permission mode (compact inline 3-tier pill bar including Bypass)
	ui.Column(c).FillWidth().BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		permRow := ui.Row(c).FillWidth().Padding(14, 20).Gap(14).AlignItems(ui.Center)
		if narrow {
			permRow.Column().AlignItems(ui.Stretch)
		}
		permRow.Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, s.tr("Default permission mode")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
				desc := activeModeSpec.desc
				descCol := p.TextMuted
				if cfg.Mode == domain.ModeBypass {
					descCol = p.Warning
					if rt == "claude" {
						desc = s.tr("Bypass mode passes --dangerously-skip-permissions for normal sessions. Independent Claude code reviewers always remain strictly read-only.")
					}
				}
				ui.Text(c, desc).FontSize(12).LineHeight(1.4).TextColor(descCol)
			})

			// Crisp 3-option permission track
			ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				for _, opt := range modeOptions {
					m := opt
					active := domain.NormalizePermissionMode(cfg.Mode) == m.mode
					isBypass := m.mode == domain.ModeBypass
					pill := ui.ButtonBase(c.Key("mode-"+rt+"-"+string(m.mode))).Label(m.title).
						Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					switch {
					case active && isBypass:
						pill.Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.55))
					case active:
						pill.Background(p.SurfaceRaised).Border(1, p.Border)
					case pill.Hovered():
						pill.Background(p.SurfaceHover).Border(1, ui.Transparent)
					default:
						pill.Background(ui.Transparent).Border(1, ui.Transparent)
					}
					pill.Children(func() {
						icCol := p.IconMuted
						txtCol := p.TextMuted
						weight := 500
						if active && isBypass {
							icCol = p.Warning
							txtCol = p.Warning
							weight = 620
						} else if active {
							icCol = p.Accent
							txtCol = p.Text
							weight = 600
						} else if isBypass {
							icCol = p.Warning.Alpha(0.75)
						}
						ui.Icon(c, m.icon).FontSize(12.5).TextColor(icCol).Shrink(0)
						ui.Text(c, m.title).FontSize(12).FontWeight(weight).TextColor(txtCol).SingleLine()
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

		// Inset hairline divider
		ui.Row(c).FillWidth().Padding(0, 20).Children(func() {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		})

		// Row B: Default model (icon-tagged selector)
		modelRow := ui.Row(c).FillWidth().Padding(14, 20).Gap(16).AlignItems(ui.Center)
		if narrow {
			modelRow.Column().AlignItems(ui.Stretch)
		}
		modelRow.Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, s.tr("Default model")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
				ui.Text(c, s.tr("Applied when a session leaves the model blank.")).FontSize(12).LineHeight(1.4).TextColor(p.TextMuted)
			})
			box := ui.Column(c).Shrink(0)
			if narrow {
				box.FillWidth()
			} else {
				box.Width(220)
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

		// Inset hairline divider
		ui.Row(c).FillWidth().Padding(0, 20).Children(func() {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		})

		// Row B2: Codex Speed Tier (Standard / Fast / Ultrafast)
		if rt == "codex" {
			effTier := domain.EffectiveServiceTier(cfg.ServiceTier, domain.TierStandard)
			speedSpecs := s.codexSpeedSpecs()
			var activeSpeed speedTierSpec
			for _, sp := range speedSpecs {
				if sp.tier == effTier {
					activeSpeed = sp
					break
				}
			}
			speedRow := ui.Row(c).FillWidth().Padding(14, 20).Gap(14).AlignItems(ui.Center)
			if narrow {
				speedRow.Column().AlignItems(ui.Stretch)
			}
			speedRow.Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
					ui.Text(c, s.tr("Speed tier")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
					ui.Text(c, activeSpeed.desc).FontSize(12).LineHeight(1.4).TextColor(p.TextMuted)
				})
				ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					for _, sp := range speedSpecs {
						opt := sp
						active := effTier == opt.tier
						optBg, optBorder, optFg, optIcon := speedTierColors(p, opt.tier)
						pill := ui.ButtonBase(c.Key("speed-codex-"+string(opt.tier))).Label(opt.label).
							Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
							Cursor(ui.CursorPointer).Transition(uiButtonTransition)
						switch {
						case active && opt.tier != domain.TierStandard:
							pill.Background(optBg).Border(1, optBorder)
						case active:
							pill.Background(p.SurfaceRaised).Border(1, p.Border)
						case pill.Hovered():
							pill.Background(p.SurfaceHover).Border(1, ui.Transparent)
						default:
							pill.Background(ui.Transparent).Border(1, ui.Transparent)
						}
						pill.Children(func() {
							icCol, txtCol, weight := p.IconMuted, p.TextMuted, 500
							if active && opt.tier != domain.TierStandard {
								icCol, txtCol, weight = optFg, optFg, 620
							} else if active {
								icCol, txtCol, weight = p.Accent, p.Text, 600
							} else if opt.tier != domain.TierStandard {
								icCol = optFg.Alpha(0.75)
							}
							ui.Icon(c, optIcon).FontSize(12.5).TextColor(icCol).Shrink(0)
							ui.Text(c, opt.label).FontSize(12).FontWeight(weight).TextColor(txtCol).SingleLine()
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
			ui.Row(c).FillWidth().Padding(0, 20).Children(func() {
				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
			})
		}

		// Row C: Default Thinking Level (flat SettingsField with draggable slider, no nested card box)
		ui.Column(c).FillWidth().Padding(14, 20, 16, 20).Children(func() {
			s.effortSliderControl(c, p, "settings-effort-"+rt, rt, cfg.Effort, false, true, func(next domain.EffortLevel) {
				updated := s.settingsDraft.ConfigFor(rt)
				updated.Effort = next
				s.settingsDraft.Runtimes[rt] = updated
				s.settingsSaved = false
			})
		})
	})

	// 3. Runtime & CLI Section (Executable path, Extra CLI args, Collapsible Environment Variables)
	ui.Column(c).FillWidth().Children(func() {
		ui.Text(c, s.tr("Runtime")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(12, 20, 2, 20)

		// Row D: Executable Path
		ui.Column(c).FillWidth().Padding(10, 20, 14, 20).Gap(6).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Text(c, s.tr("Executable path")).FontSize(13).FontWeight(550).TextColor(p.Text).Grow(1)
			})
			exeVal := cfg.Executable
			exePlaceholder := s.tr("Auto-detect from PATH") + " (" + rt + ")"
			if info.Path != "" {
				exePlaceholder = s.tr("Auto-detected") + ": " + info.Path
			}
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Children(func() {
					in := field.Input(c.Key("exe-"+rt), &exeVal, field.InputProps{
						Placeholder: exePlaceholder,
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).Font("monospace").FontSize(12).Label(s.tr("Executable path"))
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
					Icon:    lucide.FolderOpen(),
				}).OnClick(func() { s.pickExecutable(rt) })
				if strings.TrimSpace(exeVal) != "" {
					lobeBtn(c, p, "clear-exe-"+rt, "", btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    lucide.RotateCcw(),
					}).OnClick(func() {
						updated := s.settingsDraft.ConfigFor(rt)
						updated.Executable = ""
						s.settingsDraft.Runtimes[rt] = updated
						s.settingsSaved = false
					})
				}
			})
		})

		ui.Row(c).FillWidth().Padding(0, 20).Children(func() {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		})

		// Row E: Extra CLI Arguments (horizontal row)
		extraVal := cfg.ExtraArgs
		extraRow := ui.Row(c).FillWidth().Padding(12, 20).Gap(16).AlignItems(ui.Center)
		if narrow {
			extraRow.Column().AlignItems(ui.Stretch)
		}
		extraRow.Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Text(c, s.tr("Extra CLI arguments")).FontSize(13).FontWeight(550).TextColor(p.Text)
				if extraErr != nil {
					ui.Text(c, extraErr.Error()).FontSize(11.5).TextColor(p.Danger)
				} else {
					ui.Text(c, s.tr("Parsed safely into argv tokens without a shell.")).FontSize(11.5).TextColor(p.TextMuted)
				}
			})
			inWrap := ui.Column(c).Shrink(0)
			if narrow {
				inWrap.FillWidth()
			} else {
				inWrap.Width(244)
			}
			inWrap.Children(func() {
				in := field.Input(c.Key("extra-"+rt), &extraVal, field.InputProps{
					Placeholder: runtimeExtraArgsPlaceholder(rt),
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
					Invalid:     extraErr != nil,
				}).Font("monospace").FontSize(12).Label(s.tr("Extra CLI arguments"))
				if in.Changed() {
					updated := s.settingsDraft.ConfigFor(rt)
					updated.ExtraArgs = extraVal
					s.settingsDraft.Runtimes[rt] = updated
					s.settingsSaved = false
				}
			})
		})

		ui.Row(c).FillWidth().Padding(0, 20).Children(func() {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		})

		// Row F: Collapsible Environment Variables (FoldedSettingsSection pattern)
		envOpen := s.settingsEnvOpen || strings.TrimSpace(envText) != "" || envErr != nil
		ui.Column(c).FillWidth().Padding(10, 20, 14, 20).Gap(8).Children(func() {
			hdr := ui.ButtonBase(c.Key("toggle-env-"+rt)).Label(s.tr("Custom environment variables")).
				FillWidth().Height(28).Padding(0, 4).Gap(6).Radius(6).Justify(ui.Start).Cursor(ui.CursorPointer)
			if hdr.Hovered() {
				hdr.Background(p.SurfaceHover)
			}
			hdr.Children(func() {
				chev := lucide.ChevronRight()
				if envOpen {
					chev = lucide.ChevronDown()
				}
				ui.Icon(c, chev).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, s.tr("Custom environment variables")).FontSize(13).FontWeight(550).TextColor(p.Text).Grow(1)
				if len(parsedEnv) > 0 {
					display.Tag(c, fmt.Sprintf("%d", len(parsedEnv)), display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
				} else {
					ui.Text(c, s.tr("Optional")).FontSize(11.5).TextColor(p.TextSubtle)
				}
			}).OnClick(func() { s.settingsEnvOpen = !envOpen })

			if envOpen {
				envBuf := s.settingsEnvText[rt]
				ta := field.TextArea(c.Key("env-"+rt), &envBuf, field.TextAreaProps{
					Placeholder: runtimeEnvPlaceholder(rt),
					Variant:     field.InputOutlined,
					MinRows:     2,
					MaxRows:     4,
					Invalid:     envErr != nil,
				}).Font("monospace").FontSize(12).Label(s.tr("Custom environment variables"))
				if ta.Changed() {
					s.settingsEnvText[rt] = envBuf
					s.settingsSaved = false
				}
				if envErr != nil {
					ui.Text(c, envErr.Error()).FontSize(11.5).TextColor(p.Danger)
				} else {
					ui.Text(c, s.tr("One KEY=VALUE per line (lines starting with # are ignored).")).FontSize(11.5).TextColor(p.TextSubtle)
				}
			}
		})
	})
}

func (s *desktop) installMethodLabel(method string) string {
	switch strings.ToLower(strings.TrimSpace(method)) {
	case "official", "":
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

func (s *desktop) installActionButtons(c *ui.Context, p palette, rt string, opts []app.InstallOption, installed bool) {
	label := s.tr("Install now")
	icon := lucide.Download()
	variant := action.Primary
	if installed {
		label = s.tr("Update")
		icon = lucide.ArrowUpCircle()
		variant = action.Default
	}
	ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
		lobeBtn(c, p, "install-btn-"+rt, label, btnOpts{
			Variant:  variant,
			Size:     ltheme.Small,
			Icon:     icon,
			Disabled: !s.connected,
		}).OnClick(func() { s.startInstall(rt, "") })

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
					Icon:     lucide.Download(),
					Disabled: !o.Available,
				})
			}
			chosen := overlay.DropdownMenu(c.Key("install-method-menu-"+rt), &s.installMethodMenu, overlay.DropdownMenuProps{
				Items: menuItems,
			}, func(trigger ui.Element) {
				trigger.Size(28, 28).Radius(7).Center().Shrink(0).Disabled(!s.connected).
					Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
				if trigger.Hovered() || s.installMethodMenu {
					trigger.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
				}
				trigger.Children(func() {
					ui.Icon(c, lucide.ChevronDown()).FontSize(13).TextColor(p.TextMuted)
				})
			})
			if chosen != "" {
				s.startInstall(rt, chosen)
			}
		}
	})
}

func (s *desktop) installJobPanel(c *ui.Context, p palette, rt string, job app.InstallJob) {
	bg, border, iconColor := p.AccentSurface.Alpha(0.75), p.Accent.Alpha(0.32), p.Accent
	headline := fmt.Sprintf("%s %s (%s)…", s.tr("Installing"), runtimeName(rt), s.installMethodLabel(job.Method))
	switch job.State {
	case app.InstallSucceeded:
		bg, border, iconColor = p.SuccessSurface, p.Success.Alpha(0.35), p.Success
		headline = fmt.Sprintf("%s %s", runtimeName(rt), s.tr("installed successfully"))
		if job.Version != "" {
			headline += " · " + job.Version
		}
	case app.InstallFailed:
		bg, border, iconColor = p.DangerSurface.Alpha(0.7), p.Danger.Alpha(0.35), p.Danger
		headline = fmt.Sprintf("%s %s", runtimeName(rt), s.tr("installation failed"))
	case app.InstallCancelled:
		bg, border, iconColor = p.WarningSurface, p.Warning.Alpha(0.35), p.Warning
		headline = fmt.Sprintf("%s %s", runtimeName(rt), s.tr("installation cancelled"))
	}

	ui.Column(c.Key("install-panel-"+rt)).FillWidth().Padding(10, 12).Gap(8).Radius(9).
		Background(bg).Border(1, border).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			switch job.State {
			case app.InstallRunning:
				feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
			case app.InstallSucceeded:
				ui.Icon(c, lucide.CircleCheck()).FontSize(15).TextColor(iconColor).Shrink(0)
			case app.InstallFailed:
				ui.Icon(c, lucide.TriangleAlert()).FontSize(15).TextColor(iconColor).Shrink(0)
			default:
				ui.Icon(c, lucide.Info()).FontSize(15).TextColor(iconColor).Shrink(0)
			}
			ui.Text(c, headline).FontSize(12.5).FontWeight(580).TextColor(p.Text).Grow(1).MinWidth(0)

			if job.State == app.InstallFailed || job.State == app.InstallCancelled {
				lobeBtn(c, p, "retry-install-"+rt, s.tr("Retry"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    lucide.RefreshCw(),
				}).OnClick(func() { s.startInstall(rt, job.Method) })
			}
			if job.State != app.InstallRunning {
				dismiss := ui.ButtonBase(c.Key("dismiss-install-"+rt)).Label(s.tr("Dismiss")).
					Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
				if dismiss.Hovered() {
					dismiss.Background(p.SurfaceHover)
				}
				dismiss.Children(func() { ui.Icon(c, lucide.X()).FontSize(12).TextColor(p.TextMuted) }).
					OnClick(func() { s.dismissInstallJob(rt) })
			}
		})

		if job.State == app.InstallFailed && job.Message != "" {
			ui.Text(c, job.Message).FontSize(11.5).TextColor(p.TextMuted).Selectable()
		}
		if job.State == app.InstallSucceeded && job.BinaryPath != "" {
			ui.Text(c, job.BinaryPath).Font("monospace").FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Selectable()
		}
		if strings.TrimSpace(job.Output) != "" && (job.State == app.InstallRunning || job.State == app.InstallFailed) {
			ui.Scroll(c.Key("install-log-"+rt)).MaxHeight(120).FillWidth().Radius(7).
				Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
				ui.Column(c).FillWidth().Padding(8, 10).Children(func() {
					ui.Text(c, strings.TrimSpace(job.Output)).Font("monospace").FontSize(11).LineHeight(1.45).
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

	ui.Row(c.Key("settings-rt-footer")).FillWidth().Shrink(0).Justify(ui.Center).
		Padding(11, padX).Background(p.Canvas).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().MaxWidth(maxW).MinWidth(0).Gap(10).AlignItems(ui.Center).Children(func() {
			switch {
			case s.settingsErr != "":
				ui.Icon(c, lucide.TriangleAlert()).FontSize(14).TextColor(p.Danger).Shrink(0)
				ui.Text(c, s.settingsErr).FontSize(12).TextColor(p.Danger).Grow(1).MinWidth(0)
			case dirty:
				ui.Box(c).Size(7, 7).Radius(4).Background(p.Warning).Shrink(0)
				ui.Text(c, s.tr("Unsaved changes")).FontSize(12).FontWeight(540).TextColor(p.Warning).Grow(1)
			case s.settingsSaved:
				ui.Icon(c, lucide.CircleCheck()).FontSize(14).TextColor(p.Success).Shrink(0)
				ui.Text(c, s.tr("Saved and applied to daemon")).FontSize(12).TextColor(p.Success).Grow(1)
			default:
				ui.Text(c, s.tr("Changes apply immediately to new turns after saving.")).FontSize(12).TextColor(p.TextSubtle).Grow(1)
			}

			lobeBtn(c, p, "reset-rt-"+rt, s.tr("Reset"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    lucide.RotateCcw(),
			}).OnClick(func() { s.resetRuntimeDraft(rt) })

			lobeBtn(c, p, "save-runtime-settings", s.tr("Save & apply"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     lucide.Save(),
				Loading:  s.settingsSaving,
				Disabled: hasErr || (!dirty && !s.settingsSaved && s.settingsLoaded),
			}).OnClick(s.saveRuntimeSettings)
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
				mode:  domain.ModeDefault,
				title: s.tr("Safe default"),
				desc:  s.tr("Prompt in UI before running shell commands or edits."),
				icon:  lucide.ShieldCheck(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto review"),
				desc:  s.tr("Route approvals through Codex auto-review inside workspace."),
				icon:  lucide.Sparkles(),
			},
			{
				mode:  domain.ModeBypass,
				title: s.tr("Bypass"),
				desc:  s.tr("Bypass mode skips interactive permission prompts so the agent can edit files and run commands directly inside its isolated Git worktree."),
				icon:  lucide.Zap(),
			},
		}
	case "claude":
		return []modeOptionSpec{
			{
				mode:  domain.ModeDefault,
				title: s.tr("Safe plan"),
				desc:  s.tr("Read-only inspection using Read, Glob, and Grep tools."),
				icon:  lucide.ShieldCheck(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto edits"),
				desc:  s.tr("Enable built-in tools and automatically approve file edits."),
				icon:  lucide.Sparkles(),
			},
			{
				mode:  domain.ModeBypass,
				title: s.tr("Bypass"),
				desc:  s.tr("Bypass mode passes --dangerously-skip-permissions for normal sessions. Independent Claude code reviewers always remain strictly read-only."),
				icon:  lucide.Zap(),
			},
		}
	default: // agy
		return []modeOptionSpec{
			{
				mode:  domain.ModeDefault,
				title: s.tr("CLI policy"),
				desc:  s.tr("Follow your ~/.gemini/antigravity-cli/settings.json policy."),
				icon:  lucide.ShieldCheck(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto mode"),
				desc:  s.tr("Auto-approve workspace edits and safe reversible commands."),
				icon:  lucide.Sparkles(),
			},
			{
				mode:  domain.ModeBypass,
				title: s.tr("Bypass"),
				desc:  s.tr("Bypass mode skips interactive permission prompts so the agent can edit files and run commands directly inside its isolated Git worktree."),
				icon:  lucide.Zap(),
			},
		}
	}
}

func (s *desktop) permissionModeLabel(mode domain.PermissionMode) string {
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeBypass:
		return "Bypass"
	case domain.ModeAuto:
		return s.tr("Auto")
	default:
		return s.tr("Default")
	}
}

func (s *desktop) permissionModeBadge(c *ui.Context, p palette, mode domain.PermissionMode) {
	m := domain.NormalizePermissionMode(mode)
	switch m {
	case domain.ModeBypass:
		ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.38)).Children(func() {
			ui.Icon(c, lucide.Zap()).FontSize(11).TextColor(p.Warning).Shrink(0)
			ui.Text(c, "Bypass").FontSize(10.5).FontWeight(650).TextColor(p.Warning).SingleLine()
		})
	case domain.ModeAuto:
		ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
			ui.Icon(c, lucide.Sparkles()).FontSize(11).TextColor(p.Accent).Shrink(0)
			ui.Text(c, s.tr("Auto")).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
		})
	default:
		ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
			ui.Icon(c, lucide.ShieldCheck()).FontSize(11).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, s.tr("Default")).FontSize(10.5).FontWeight(550).TextColor(p.TextMuted).SingleLine()
		})
	}
}

func runtimeExtraArgsPlaceholder(rt string) string {
	switch rt {
	case "codex":
		return `--enable web_search_request`
	case "claude":
		return `--max-budget-usd 5`
	case "agy":
		return `--sandbox`
	default:
		return ""
	}
}

func runtimeEnvPlaceholder(rt string) string {
	switch rt {
	case "codex":
		return "OPENAI_BASE_URL=https://api.openai.com/v1\n# HTTP_PROXY=http://127.0.0.1:7890"
	case "claude":
		return "ANTHROPIC_BASE_URL=https://api.anthropic.com\n# HTTP_PROXY=http://127.0.0.1:7890"
	default:
		return "# HTTP_PROXY=http://127.0.0.1:7890"
	}
}

// Tab 2: Keyboard Shortcuts
func (s *desktop) settingsShortcutsPage(c *ui.Context, p palette) {
	s.settingsPageHeading(c, p, s.tr("Shortcuts"),
		s.tr("Keyboard shortcuts for fast navigation across sessions, panels, and commands."))

	type hkItem struct{ label, desc, keys string }
	navKeys := []hkItem{
		{s.tr("Command palette"), s.tr("Jump to any session or run quick commands"), "mod+k"},
		{s.tr("New session"), s.tr("Create a new isolated worktree session"), "mod+n"},
		{s.tr("Toggle sidebar"), s.tr("Show or hide the left session list"), "mod+b"},
		{s.tr("Settings"), s.tr("Open or close this settings page"), "mod+comma"},
	}
	workKeys := []hkItem{
		{s.tr("Send"), s.tr("Send or queue the current message in composer"), "mod+enter"},
		{s.tr("Toggle workspace panel"), s.tr("Show or hide Files, Changes, and Handoffs"), "mod+\\"},
		{s.tr("Toggle terminal drawer"), s.tr("Open or collapse the persistent worktree terminal"), "mod+j"},
		{s.tr("Settle session"), s.tr("Move active session into or out of Settled"), "mod+e"},
	}

	renderGroup := func(title string, items []hkItem) {
		s.settingsSectionCard(c, p, title, func() {
			for i, item := range items {
				hk := item
				s.settingsRow(c, p, hk.label, hk.desc, i < len(items)-1, func() {
					display.Hotkey(c, hk.keys, display.HotkeyProps{Size: ltheme.Middle})
				})
			}
		})
	}
	renderGroup(s.tr("Navigation"), navKeys)
	renderGroup(s.tr("Conversation & Workspace"), workKeys)
}

// Tab 3: Local Service & Storage (hosts local daemon status + detected agents overview moved out of sidebar footer)
func (s *desktop) settingsDaemonPage(c *ui.Context, p palette) {
	s.settingsPageHeading(c, p, s.tr("Local service & storage"),
		s.tr("Inspect local daemon status, storage paths, and manage the background worker process."))

	dataDir := s.settingsDataDir
	if dataDir == "" {
		dataDir = s.client.DataDir
	}
	settingsPath := ""
	if dataDir != "" {
		settingsPath = filepath.Join(dataDir, "settings.json")
	}

	s.settingsSectionCard(c, p, s.tr("Local service"), func() {
		s.settingsRow(c, p, s.tr("Connection status"), s.tr("The desktop UI communicates with the local daemon over IPC."), true, func() {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
				switch {
				case s.starting:
					feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeProcessing, Text: s.tr("Connecting")}, nil).FontSize(12).AlignSelf(ui.Center)
				case s.connected:
					feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeSuccess, Text: s.tr("Local connected")}, nil).FontSize(12).AlignSelf(ui.Center)
				default:
					feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeError, Text: s.tr("Disconnected")}, nil).FontSize(12).AlignSelf(ui.Center)
				}
				ui.Text(c, fmt.Sprintf("IPC v%d", ipc.Version)).Font("monospace").FontSize(11).TextColor(p.TextSubtle).
					Padding(2, 7).Radius(5).Background(p.Surface).Border(1, p.BorderSubtle).SingleLine()
			})
		})

		s.settingsRow(c, p, s.tr("Detected agents"), s.tr("CLI availability and version detection for this machine."), true, func() {
			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				for _, id := range domain.KnownRuntimes {
					itemRT := id
					avail := s.probes[itemRT].Available
					pill := ui.ButtonBase(c.Key("daemon-rt-"+itemRT)).Label(runtimeName(itemRT)).
						Height(26).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).
						Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
					if pill.Hovered() {
						pill.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					if !avail {
						pill.Opacity(0.55)
					}
					pill.Children(func() {
						runtimeLogo(c, itemRT, 13)
						ui.Text(c, runtimeName(itemRT)).FontSize(11.5).FontWeight(520).TextColor(p.TextMuted).SingleLine()
						dot := p.TextSubtle.Alpha(0.5)
						if avail {
							dot = p.Success
						}
						ui.Box(c).Size(5.5, 5.5).Radius(3).Background(dot).Shrink(0)
					}).OnClick(func() { s.openSettings(1, itemRT) })
				}
			})
		})

		s.settingsRow(c, p, s.tr("Data directory"), s.tr("Stores SQLite state, isolated Git worktrees, logs, and settings."), settingsPath != "", func() {
			ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, dataDir).Font("monospace").FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(260).Selectable()
				if dataDir != "" {
					action.CopyButton(c.Key("copy-data-dir"), dataDir, action.CopyButtonProps{Size: ltheme.Small})
				}
			})
		})

		if settingsPath != "" {
			s.settingsRow(c, p, s.tr("Runtime settings file"), s.tr("Persisted JSON file for CLI executables, Bypass mode, and extra args."), false, func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, settingsPath).Font("monospace").FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(260).Selectable()
					action.CopyButton(c.Key("copy-settings-file"), settingsPath, action.CopyButtonProps{Size: ltheme.Small})
				})
			})
		}
	})

	// Danger Zone
	ui.Column(c).FillWidth().Gap(8).Children(func() {
		ui.Text(c, s.tr("Danger zone")).FontSize(12).FontWeight(600).TextColor(p.Danger).Padding(0, 2)
		ui.Row(c).FillWidth().Padding(16).Radius(12).AlignItems(ui.Center).Gap(14).
			Background(p.DangerSurface.Alpha(0.55)).Border(1, p.Danger.Alpha(0.28)).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, s.tr("Background daemon")).FontSize(13.5).FontWeight(600).TextColor(p.Text)
				ui.Text(c, s.tr("Closing the window keeps sessions running. Stop the daemon explicitly to shut down all tasks.")).
					FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			})
			lobeBtn(c, p, "shutdown-daemon", s.tr("Stop daemon and quit"), btnOpts{
				Variant:  action.Default,
				Size:     ltheme.Middle,
				Icon:     lucide.Power(),
				Danger:   true,
				Disabled: !s.connected,
			}).OnClick(func() {
				s.settings = false
				s.ask(s.tr("Stop daemon and quit"), func() {
					s.flushDraft(s.selected)
					s.call("shutdown", nil, nil, func(err error) {
						if err == nil {
							s.shuttingDown = true
							s.win.Close()
						}
					})
				})
			})
		})
	})
}
