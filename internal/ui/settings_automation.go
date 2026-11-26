package ui

import (
	"fmt"
	"runtime"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"vortex/internal/domain"
)

const cuaGitHubURL = "https://github.com/trycua/cua"

// Tab 7: Automation — Cindy-style host-managed Computer Automation (cua-driver).
func (s *desktop) settingsAutomationPage(c *ui.Context, p palette, narrow bool) {
	if !s.computer.loaded && !s.computer.loading && s.connected {
		s.loadComputerStatus(false)
	}

	s.settingsPageHeader(c, p, s.tr("Automation"),
		s.tr("Let connected agents inspect and interact with desktop apps safely."), func() {
			settingsGlassButton(c, p, "cua-refresh-btn", s.tr("Refresh"), lucide.RefreshCw(), false, s.computer.loading, false, func() {
				s.loadComputerStatus(true)
			})
		})

	if s.computer.err != "" {
		s.computerInlineAlert(c, p, true, s.computer.err)
	} else if s.computer.info != "" {
		s.computerInlineAlert(c, p, false, s.computer.info)
	}

	st := s.computer.state
	drv := st.Status
	perm := drv.PermissionState
	job := st.Install
	upd := st.Update
	installing := job.Status == "running"
	enabled := st.Config.Enabled

	// --- Primary Card: Computer Automation ---
	s.settingsFlatGroup(c, p, s.tr("Computer automation"), func() {
		// 1. Master toggle row
		s.settingsFlatRow(c, p,
			s.tr("Enable desktop automation"),
			s.tr("Allow connected agents to view windows, click, type, and verify native desktop apps."),
			true,
			func() {
				ui.Row(c).Gap(10).AlignItems(ui.Center).Shrink(0).Children(func() {
					statusLbl, statusCol, statusBg := s.computerStatusBadge(p, enabled, installing, drv, perm)
					ui.Box(c).Height(22).Padding(0, 8).Radius(999).Center().Shrink(0).
						Background(statusBg).Border(1, statusCol.Alpha(0.28)).Children(func() {
						ui.Text(c, statusLbl).FontSize(11).FontWeight(580).TextColor(statusCol).SingleLine()
					})
					nebulaToggleSwitch(c, p, "cua-master-toggle", s.tr("Enable desktop automation"),
						enabled, s.computer.toggling || installing, func(next bool) {
							s.toggleComputerUse(next)
						})
				})
			})

		// 2. Driver installation & version row
		drvTitle := s.tr("Desktop automation driver")
		var drvDesc string
		switch {
		case installing:
			drvDesc = s.tr("Installing or updating desktop driver…")
		case drv.Installed:
			verLabel := drv.Version
			if verLabel == "" {
				verLabel = s.tr("installed")
			} else if !strings.HasPrefix(verLabel, "v") {
				verLabel = "v" + verLabel
			}
			daemonLabel := s.tr("Not running")
			if drv.DaemonRunning {
				daemonLabel = s.tr("Running")
			}
			drvDesc = fmt.Sprintf("%s · %s", verLabel, daemonLabel)
		default:
			drvDesc = s.tr("Not installed yet. Install the driver to enable OS permissions and background control.")
		}

		showPerms := runtime.GOOS == "darwin" || perm.Required
		showInstallLog := installing || (job.Status == "failed" && len(job.Logs) > 0)
		s.settingsFlatRow(c, p, drvTitle, drvDesc, showPerms || showInstallLog || true, func() {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
				if installing {
					lobeBtn(c, p, "cua-install-cancel", s.tr("Cancel"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    lucide.X(),
					}).OnClick(s.cancelComputerInstall)
					return
				}
				if !drv.Installed {
					lobeBtn(c, p, "cua-install-btn", s.tr("Install driver"), btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    lucide.Download(),
					}).OnClick(s.startComputerInstall)
					return
				}
				if upd.UpdateAvailable && upd.LatestVersion != "" {
					lobeBtn(c, p, "cua-update-btn", fmt.Sprintf("%s v%s", s.tr("Update to"), upd.LatestVersion), btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    lucide.ArrowUpCircle(),
					}).OnClick(func() {
						s.startComputerUpdate(upd.LatestVersion)
					})
				}
				settingsGlassButton(c, p, "cua-check-update-btn", s.tr("Check for updates"), lucide.RefreshCw(), false, s.computer.checkingUpdate, false, func() {
					s.checkComputerUpdate(true)
				})
			})
		})

		// 3. Install log output (while running or after failure)
		if showInstallLog {
			ui.Column(c).FillWidth().Padding(10, 16, 12, 16).Gap(6).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				start := 0
				if len(job.Logs) > 8 {
					start = len(job.Logs) - 8
				}
				logText := strings.Join(job.Logs[start:], "\n")
				ui.Box(c).FillWidth().Padding(10, 12).Radius(8).
					Background(settingsGlassTint(p, 0.36, 0.32)).Border(1, p.BorderSubtle).Children(func() {
					ui.Text(c, logText).Font(p.CodeFont).FontSize(11).LineHeight(1.5).TextColor(p.TextMuted).Selectable()
				})
			})
		}

		// 4. macOS Permissions section (Accessibility & Screen Recording)
		if showPerms {
			ui.Column(c).FillWidth().Padding(12, 16, 14, 16).Gap(10).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
					ui.Icon(c, lucide.ShieldCheck()).FontSize(14).TextColor(p.Accent).Shrink(0)
					ui.Text(c, s.tr("macOS permissions")).FontSize(13).FontWeight(600).TextColor(p.Text).Grow(1).MinWidth(0)
					if s.computer.waitingForPermissions || s.computer.permPolling {
						ui.Text(c, s.tr("Checking automatically…")).FontSize(11.5).TextColor(p.Accent).SingleLine().Shrink(0)
					}
				})

				permRow := func() {
					s.computerPermissionCard(c, p, "cua-perm-ax",
						s.tr("Accessibility"),
						s.tr("Read UI elements and perform clicks or typing."),
						perm.Accessibility, false,
						func() { s.openComputerPermissionsPane("accessibility") })

					srState := perm.ScreenRecordingCapturable
					if srState == "" || srState == domain.PermUnknown {
						srState = perm.ScreenRecording
					}
					s.computerPermissionCard(c, p, "cua-perm-sr",
						s.tr("Screen Recording"),
						s.tr("Capture window screenshots to locate controls and verify results."),
						srState, perm.StaleScreenRecordingGrant,
						func() { s.openComputerPermissionsPane("screen_recording") })
				}
				if narrow {
					ui.Column(c).FillWidth().Gap(8).Children(permRow)
				} else {
					ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(permRow)
				}

				if perm.StaleScreenRecordingGrant {
					ui.Row(c).FillWidth().Padding(9, 12).Gap(8).Radius(8).AlignItems(ui.Center).
						Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.32)).Children(func() {
						ui.Icon(c, lucide.TriangleAlert()).FontSize(13.5).TextColor(p.Warning).Shrink(0)
						ui.Text(c, s.tr("Screen Recording appears toggled on but capture failed (stale grant). Toggle CuaDriver off and back on in macOS Screen Recording settings, then click Recheck.")).
							FontSize(11.5).LineHeight(1.45).TextColor(p.Text).Grow(1).MinWidth(0)
					})
				} else if perm.Guidance != "" && perm.Status != domain.PermGranted && drv.Installed {
					ui.Text(c, perm.Guidance).FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted)
				}

				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
					settingsGlassButton(c, p, "cua-recheck-perms", s.tr("Recheck permissions"), lucide.RefreshCw(), false, s.computer.loading, !drv.Installed, func() {
						s.loadComputerStatus(true)
					})
					if drv.Installed && perm.Status != domain.PermGranted {
						settingsGlassButton(c, p, "cua-grant-prompt", s.tr("Open CuaDriver permission guide"), lucide.ExternalLink(), false, false, false, func() {
							s.openComputerPermissionsPane("")
						})
					}
				})
			})
		}

		// 5. Collapsible Technical Details (smooth height/opacity/chevron disclosure)
		reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
		detOpen := s.computer.detailsExpanded
		detRoot := ui.Column(c.Key("cua-details-root")).FillWidth().Padding(10, 16, 12, 16).Gap(0)
		var detProg float32
		if reduceMotion {
			detProg = detRoot.Jump("cua-det-fold", boolToF32(detOpen))
		} else {
			dur := 190 * time.Millisecond
			ease := ui.EaseInOut
			if detOpen {
				dur = 240 * time.Millisecond
				ease = ui.CubicBezier(0.22, 1.0, 0.36, 1.0)
			}
			detProg = detRoot.AnimateWith("cua-det-fold", boolToF32(detOpen), dur, ease)
		}

		detRoot.Children(func() {
			detBtn := ui.ButtonBase(c.Key("cua-details-toggle")).Label(s.tr("Technical details")).
				Expanded(detOpen).FillWidth().Height(24).Gap(6).Justify(ui.Start).AlignItems(ui.Center).
				Cursor(ui.CursorPointer)
			detBtn.Children(func() {
				ui.Icon(c, lucide.ChevronRight()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * detProg)
				ui.Text(c, s.tr("Technical details")).FontSize(12).FontWeight(560).TextColor(p.TextMuted).SingleLine()
				ui.Spacer(c)
				if drv.AppBundlePath != "" {
					ui.Text(c, "CuaDriver.app").Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
				}
			}).OnClick(func() {
				s.computer.detailsExpanded = !s.computer.detailsExpanded
			})

			if detOpen || detProg > 0.001 {
				clip := ui.Column(c.Key("cua-details-clip")).FillWidth().Shrink(0)
				var inner ui.Element
				clip.Children(func() {
					inner = ui.Column(c.Key("cua-details-inner")).FillWidth().Shrink(0).Padding(8, 0, 0, 0)
					if detProg < 0.999 {
						inner.Opacity(clamp01(detProg * 1.45)).Translate(0, -(1-detProg)*8)
					}
					inner.Children(func() {
						kv := func(k, v string) {
							if strings.TrimSpace(v) == "" {
								v = "—"
							}
							ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Center).Children(func() {
								ui.Text(c, k).FontSize(11.5).FontWeight(540).TextColor(p.TextSubtle).Width(138).SingleLine().Shrink(0)
								ui.Text(c, v).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).Grow(1).MinWidth(0).Selectable()
							})
						}
						ui.Column(c).FillWidth().Padding(8, 12).Gap(5).Radius(8).
							Background(settingsGlassTint(p, 0.34, 0.28)).Border(1, p.BorderSubtle).Children(func() {
							kv(s.tr("MCP server"), "vortex_computer")
							kv(s.tr("Driver binary"), drv.BinaryPath)
							if runtime.GOOS == "darwin" {
								kv(s.tr("App bundle"), drv.AppBundlePath)
								kv(s.tr("TCC attribution"), perm.Attribution)
							}
							if drv.DaemonRunning && drv.DaemonPID > 0 {
								kv(s.tr("Daemon PID"), fmt.Sprintf("%d", drv.DaemonPID))
							}
							ui.Row(c).Padding(4, 0, 0, 0).Gap(8).Children(func() {
								settingsGlassButton(c, p, "cua-open-github", s.tr("View trycua/cua on GitHub"), lucide.ExternalLink(), true, false, false, func() {
									openExternalURL(cuaGitHubURL)
								})
							})
						})
					})
				})
				measuredH := ui.Local(detRoot, "cua-det-h", func() *float32 { h := float32(0); return &h })
				if bh := inner.Bounds().H; bh > 0 {
					**measuredH = bh
				}
				if detProg < 0.999 {
					clip.ClipY().Height(detProg * **measuredH)
				}
			}
		})
	})

	// --- Safeguards Summary Card ---
	s.settingsFlatGroup(c, p, s.tr("Active safety guards"), func() {
		guards := []struct {
			title string
			desc  string
		}{
			{
				s.tr("Unified guarded gateway"),
				s.tr("All desktop actions pass through a single guarded channel, preventing duplicate tool conflicts."),
			},
			{
				s.tr("Bypass protection"),
				s.tr("Blocks agents from simulating mouse or keyboard input directly through shell scripts."),
			},
			{
				s.tr("Password & system shortcut protection"),
				s.tr("Refuses typing into password or secure fields and blocks lock-screen, logout, and sleep shortcuts."),
			},
			{
				s.tr("User-first control"),
				s.tr("Automatically yields whenever you are using the mouse or keyboard, preferring non-intrusive background actions."),
			},
		}
		for i, g := range guards {
			item := g
			s.settingsFlatRow(c, p, item.title, item.desc, i < len(guards)-1, func() {
				ui.Box(c).Height(20).Padding(0, 7).Radius(999).Center().Shrink(0).
					Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.26)).Children(func() {
					ui.Text(c, s.tr("Active")).FontSize(10.5).FontWeight(580).TextColor(p.Success).SingleLine()
				})
			})
		}
	})
}

func (s *desktop) computerPermissionCard(
	c *ui.Context,
	p palette,
	key, title, desc string,
	state domain.ComputerPermissionDetail,
	stale bool,
	onOpen func(),
) {
	badgeText := s.tr("Unknown")
	badgeCol := p.TextMuted
	badgeBg := settingsGlassTint(p, 0.44, 0.34)
	switch {
	case stale:
		badgeText = s.tr("Stale grant")
		badgeCol = p.Warning
		badgeBg = p.WarningSurface
	case state == domain.PermGranted:
		badgeText = s.tr("Granted")
		badgeCol = p.Success
		badgeBg = p.SuccessSurface
	case state == domain.PermDenied:
		badgeText = s.tr("Missing")
		badgeCol = p.Danger
		badgeBg = p.DangerSurface
	case state == domain.PermNotRequired:
		badgeText = s.tr("Not required")
		badgeCol = p.TextSubtle
	}

	ui.Column(c.Key(key)).Grow(1).MinWidth(0).Padding(11, 13).Gap(8).Radius(10).
		Background(settingsGlassTint(p, 0.36, 0.30)).Border(1, p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			ui.Text(c, title).FontSize(12.5).FontWeight(600).TextColor(p.Text).Grow(1).MinWidth(0)
			ui.Box(c).Height(20).Padding(0, 7).Radius(999).Center().Shrink(0).
				Background(badgeBg).Border(1, badgeCol.Alpha(0.28)).Children(func() {
				ui.Text(c, badgeText).FontSize(10.5).FontWeight(580).TextColor(badgeCol).SingleLine()
			})
		})
		ui.Text(c, desc).FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted)
		if state != domain.PermGranted || stale {
			ui.Row(c).Padding(2, 0, 0, 0).Children(func() {
				settingsGlassButton(c, p, key+"-open", s.tr("Open System Settings"), lucide.ExternalLink(), false, false, false, onOpen)
			})
		}
	})
}

func (s *desktop) computerStatusBadge(p palette, enabled, installing bool, drv domain.ComputerDriverStatus, perm domain.ComputerPermissionState) (string, ui.Color, ui.Color) {
	switch {
	case installing:
		return s.tr("Installing…"), p.Accent, p.AccentSurface
	case !drv.Installed:
		return s.tr("Not installed"), p.TextMuted, settingsGlassTint(p, 0.44, 0.34)
	case perm.Required && perm.Status != domain.PermGranted:
		return s.tr("Permissions needed"), p.Warning, p.WarningSurface
	case enabled:
		return s.tr("Enabled"), p.Success, p.SuccessSurface
	default:
		return s.tr("Disabled"), p.TextMuted, settingsGlassTint(p, 0.44, 0.34)
	}
}

func (s *desktop) computerInlineAlert(c *ui.Context, p palette, isErr bool, msg string) {
	bg := p.SuccessSurface
	bd := p.Success.Alpha(0.28)
	fg := p.Success
	ic := lucide.CheckCircle2()
	if isErr {
		bg = p.DangerSurface
		bd = p.Danger.Alpha(0.32)
		fg = p.Danger
		ic = lucide.TriangleAlert()
	}
	ui.Row(c).FillWidth().Padding(9, 13).Gap(8).Radius(10).AlignItems(ui.Center).
		Background(bg).Border(1, bd).Children(func() {
		ui.Icon(c, ic).FontSize(14).TextColor(fg).Shrink(0)
		ui.Text(c, msg).FontSize(12).TextColor(p.Text).Grow(1).MinWidth(0)
		xBtn := ui.ButtonBase(c.Key("cua-alert-dismiss")).Label(s.tr("Dismiss")).
			Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
		if xBtn.Hovered() {
			xBtn.Background(settingsGlassHoverBg(p))
		}
		xBtn.Children(func() {
			ui.Icon(c, lucide.X()).FontSize(12).TextColor(p.TextMuted)
		}).OnClick(func() {
			s.computer.err = ""
			s.computer.info = ""
		})
	})
}
