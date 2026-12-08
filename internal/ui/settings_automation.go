package ui

import (
	"fmt"
	"runtime"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

const cuaGitHubURL = "https://github.com/trycua/cua"

// Tab 7: Automation — Cindy-style host-managed Computer Automation (cua-driver).
func (s *desktop) settingsAutomationPage(narrow func() bool) {
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	ui.Watch(func() bool {
		_ = rx.computerRev.Get()
		return rx.connected.Get() && !s.computer.loaded && !s.computer.loading
	}, func(need, _ bool) {
		if need {
			s.loadComputerStatus(false)
		}
	})

	ui.Watch(func() string {
		_ = rx.computerRev.Get()
		return strings.TrimSpace(s.computer.err)
	}, func(msg, _ string) {
		if msg != "" {
			s.computer.err = ""
			s.pushErrorToast(msg)
		}
	})

	compState := func() domain.ComputerState {
		_ = rx.computerRev.Get()
		return s.computer.state
	}
	installingFn := func() bool { return compState().Install.Status == "running" }
	enabledFn := func() bool { return compState().Config.Enabled }
	showPermsFn := func() bool {
		return runtime.GOOS == "darwin" || compState().Status.PermissionState.Required
	}
	showInstallLogFn := func() bool {
		job := compState().Install
		return job.Status == "running" || (job.Status == "failed" && len(job.Logs) > 0)
	}

	s.settingsPageHeaderReactive(
		s.trSig("Automation"),
		s.trSig("Let connected agents inspect and interact with desktop apps safely."),
		func() {
			settingsGlassButton(
				s.pal,
				"cua-refresh-btn",
				s.trSig("Refresh"),
				kubai.RefreshCw(),
				false,
				func() bool {
					_ = rx.computerRev.Get()
					return s.computer.loading
				},
				false,
				func() { s.loadComputerStatus(true) },
			)
		},
	)

	// --- Primary Card: Computer Automation ---
	s.settingsFlatGroupReactive(s.trSig("Computer automation"), func() {
		// 1. Master toggle row
		s.settingsFlatRowReactive(
			s.trSig("Enable desktop automation"),
			s.trSig("Allow connected agents to view windows, click, type, and verify native desktop apps."),
			func() bool { return true },
			func() {
				ui.Row().Style(style.Gap(10), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					statusInfo := func() (string, style.Color, style.Color) {
						_ = rx.language.Get()
						p := s.pal()
						st := compState()
						return s.computerStatusBadge(p, st.Config.Enabled, st.Install.Status == "running", st.Status, st.Status.PermissionState)
					}
					ui.Box().Style(
						style.Height(22), style.Padding(0, 8), style.Radius(999),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							_, col, bg := statusInfo()
							return style.Of(
								style.Background(bg),
								style.BorderColor(col.Alpha(0.28)),
							)
						}),
					).Children(func() {
						ui.Text(func() string {
							lbl, _, _ := statusInfo()
							return lbl
						}).Style(
							style.FontSize(11), style.FontWeight(580),
							style.TextColor(func() style.Color {
								_, col, _ := statusInfo()
								return col
							}),
							style.SingleLine(true),
						)
					})
					nebulaToggleSwitch(
						s.pal,
						"cua-master-toggle",
						s.trSig("Enable desktop automation"),
						enabledFn,
						func() bool {
							_ = rx.computerRev.Get()
							return s.computer.toggling || installingFn()
						},
						func(next bool) { s.toggleComputerUse(next) },
					)
				})
			},
		)

		// 2. Driver installation & version row
		drvDescFn := func() string {
			_ = rx.language.Get()
			st := compState()
			drv := st.Status
			switch {
			case st.Install.Status == "running":
				return s.tr("Installing or updating desktop driver…")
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
				base := fmt.Sprintf("%s · %s", verLabel, daemonLabel)
				if st.Update.UpdateAvailable && st.Update.LatestVersion != "" {
					latest := strings.TrimPrefix(strings.TrimSpace(st.Update.LatestVersion), "v")
					return fmt.Sprintf("%s · %s", base, fmt.Sprintf(s.tr("New version v%s available"), latest))
				}
				if s.computer.checkingUpdate {
					return fmt.Sprintf("%s · %s", base, s.tr("Checking for updates…"))
				}
				return base
			default:
				return s.tr("Not installed yet. Install the driver to enable OS permissions and background control.")
			}
		}

		s.settingsFlatRowReactive(
			s.trSig("Desktop automation driver"),
			drvDescFn,
			func() bool { return true },
			func() {
				type drvActionKey struct {
					installing bool
					installed  bool
					hasUpdate  bool
					latestVer  string
				}
				actionKeyMemo := ui.NewMemoFunc(func() drvActionKey {
					st := compState()
					return drvActionKey{
						installing: st.Install.Status == "running",
						installed:  st.Status.Installed,
						hasUpdate:  st.Update.UpdateAvailable && st.Update.LatestVersion != "",
						latestVer:  st.Update.LatestVersion,
					}
				}, nil)
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Dynamic(func() {
						ak := actionKeyMemo.Get()
						if ak.installing {
							lobeBtn(s.pal, "cua-install-cancel", s.trSig("Cancel"), btnOpts{
								Variant: action.Default,
								Size:    ltheme.Small,
								Icon:    kubai.X(),
							}).OnClick(s.cancelComputerInstall)
							return
						}
						if !ak.installed {
							lobeBtn(s.pal, "cua-install-btn", s.trSig("Install driver"), btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.Download(),
							}).OnClick(s.startComputerInstall)
							return
						}
						if ak.hasUpdate {
							ver := strings.TrimPrefix(strings.TrimSpace(ak.latestVer), "v")
							lobeBtn(s.pal, "cua-update-btn", func() string {
								_ = rx.language.Get()
								return fmt.Sprintf("%s v%s", s.tr("Update to"), ver)
							}, btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.ArrowUpCircle(),
							}).OnClick(func() {
								s.startComputerUpdate(ak.latestVer)
							})
						}
						settingsGlassButton(
							s.pal,
							"cua-check-update-btn",
							s.trSig("Check for updates"),
							kubai.RefreshCw(),
							false,
							func() bool {
								_ = rx.computerRev.Get()
								return s.computer.checkingUpdate
							},
							false,
							func() { s.checkComputerUpdate(true, false) },
						)
					})
				})
			},
		)

		// 3. Install log output (while running or after failure)
		s.animatedDisclosure("cua-install-log", showInstallLogFn, s.reduceMotion, func() {
			ui.Column().Style(
				style.Width(style.Fill), style.Padding(10, 16, 12, 16), style.Gap(6),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.BorderWidth(0, 0, 1, 0),
			).Children(func() {
				ui.Box().Style(
					style.Width(style.Fill), style.Padding(10, 12), style.Radius(8),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.36, 0.32) })),
					style.BorderWidth(1),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				).Children(func() {
					ui.Text(func() string {
						logs := compState().Install.Logs
						start := 0
						if len(logs) > 8 {
							start = len(logs) - 8
						}
						return strings.Join(logs[start:], "\n")
					}).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11), style.LineHeight(1.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					).Selectable()
				})
			})
		})

		// 3.5. Automatic driver update check toggle
		s.settingsFlatRowReactive(
			s.trSig("Auto-check driver updates"),
			s.trSig("Automatically check GitHub for newer cua-driver releases at startup and when opening Automation."),
			func() bool { return true },
			func() {
				nebulaToggleSwitch(
					s.pal,
					"cua-auto-check-switch",
					s.trSig("Auto-check driver updates"),
					func() bool {
						_ = rx.computerRev.Get()
						_ = rx.settingsRev.Get()
						return s.computerEffectiveConfig().IsAutoCheckEnabled()
					},
					false,
					func(next bool) { s.setComputerAutoCheck(next) },
				)
			},
		)

		// 4. macOS Permissions section (Accessibility & Screen Recording)
		ui.Show(showPermsFn, func() {
			ui.Column().Style(
				style.Width(style.Fill), style.Padding(12, 16, 14, 16), style.Gap(10),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.BorderWidth(0, 0, 1, 0),
			).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
					ui.Icon(kubai.ShieldCheck()).Style(
						style.FontSize(14),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
						style.NoShrink(true),
					)
					ui.Text(s.trSig("macOS permissions")).Style(
						style.FontSize(13), style.FontWeight(600),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.Grow(1), style.MinWidth(0),
					)
					ui.Show(func() bool {
						_ = rx.computerRev.Get()
						return s.computer.waitingForPermissions || s.computer.permPolling
					}, func() {
						ui.Text(s.trSig("Checking automatically…")).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
							style.SingleLine(true), style.NoShrink(true),
						)
					})
				})

				permRow := func() {
					s.computerPermissionCard(
						"cua-perm-ax",
						s.trSig("Accessibility"),
						s.trSig("Read UI elements and perform clicks or typing."),
						func() domain.ComputerPermissionDetail {
							return compState().Status.PermissionState.Accessibility
						},
						func() bool { return false },
						func() { s.openComputerPermissionsPane("accessibility") },
					)
					s.computerPermissionCard(
						"cua-perm-sr",
						s.trSig("Screen Recording"),
						s.trSig("Capture window screenshots to locate controls and verify results."),
						func() domain.ComputerPermissionDetail {
							perm := compState().Status.PermissionState
							srState := perm.ScreenRecordingCapturable
							if srState == "" || srState == domain.PermUnknown {
								srState = perm.ScreenRecording
							}
							return srState
						},
						func() bool {
							return compState().Status.PermissionState.StaleScreenRecordingGrant
						},
						func() { s.openComputerPermissionsPane("screen_recording") },
					)
				}
				ui.Show(isNarrow, func() {
					ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(permRow)
				}, func() {
					ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(permRow)
				})

				s.animatedDisclosure(
					"cua-stale-sr-warn",
					func() bool { return compState().Status.PermissionState.StaleScreenRecordingGrant },
					s.reduceMotion,
					func() {
						ui.Row().Style(
							style.Width(style.Fill), style.Padding(9, 12), style.Gap(8), style.Radius(8),
							style.Align(style.Center),
							style.Background(s.palColor(func(p palette) style.Color { return p.WarningSurface })),
							style.BorderWidth(1),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.Warning.Alpha(0.32) })),
						).Children(func() {
							ui.Icon(kubai.TriangleAlert()).Style(
								style.FontSize(13.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
								style.NoShrink(true),
							)
							ui.Text(s.trSig("Screen Recording appears toggled on but capture failed (stale grant). Toggle CuaDriver off and back on in macOS Screen Recording settings, then click Recheck.")).Style(
								style.FontSize(11.5), style.LineHeight(1.45),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.Grow(1), style.MinWidth(0),
							)
						})
					},
				)

				ui.Show(func() bool {
					st := compState()
					perm := st.Status.PermissionState
					return !perm.StaleScreenRecordingGrant && perm.Guidance != "" && perm.Status != domain.PermGranted && st.Status.Installed
				}, func() {
					ui.Text(func() string { return compState().Status.PermissionState.Guidance }).Style(
						style.FontSize(11.5), style.LineHeight(1.45),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				})

				ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
					settingsGlassButton(
						s.pal,
						"cua-recheck-perms",
						s.trSig("Recheck permissions"),
						kubai.RefreshCw(),
						false,
						func() bool {
							_ = rx.computerRev.Get()
							return s.computer.loading
						},
						func() bool { return !compState().Status.Installed },
						func() { s.loadComputerStatus(true) },
					)
					ui.Show(func() bool {
						st := compState()
						return st.Status.Installed && st.Status.PermissionState.Status != domain.PermGranted
					}, func() {
						settingsGlassButton(s.pal, "cua-grant-prompt", s.trSig("Open CuaDriver permission guide"), kubai.ExternalLink(), false, false, false, func() {
							s.openComputerPermissionsPane("")
						})
					})
				})
			})
		})

		// 5. Collapsible Technical Details (smooth height/opacity/chevron disclosure)
		detOpen := ui.NewSignal(s.computer.detailsExpanded)
		detOpenFn := detOpen.Get
		detRoot := ui.Column().Key("cua-details-root").Style(style.Width(style.Fill), style.Padding(10, 16, 12, 16), style.Gap(0))
		detProg := s.animatedDisclosureProgress(detOpenFn, s.reduceMotion)

		detRoot.Children(func() {
			detBtn := ui.ButtonBase().Key("cua-details-toggle").Label(s.trSig("Technical details")).
				Expanded(detOpenFn).Style(
				style.Width(style.Fill), style.Height(24), style.Gap(6),
				style.Justify(style.Start), style.Align(style.Center), style.Cursor(style.CursorPointer),
			)
			detBtn.Children(func() {
				ui.Icon(kubai.ChevronRight()).Style(
					style.FontSize(12.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.NoShrink(true),
					ui.LivePose(func() style.Transform {
						return style.Transform{Rotate: 90 * detProg.Get()}
					}),
				)
				ui.Text(s.trSig("Technical details")).Style(
					style.FontSize(12), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
				)
				ui.Spacer()
				ui.Show(func() bool { return compState().Status.AppBundlePath != "" }, func() {
					ui.Text("CuaDriver.app").Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
					)
				})
			}).OnClick(func() {
				s.computer.detailsExpanded = !detOpen.Peek()
				detOpen.Set(s.computer.detailsExpanded)
			})

			s.animatedDisclosureBody("cua-details", detOpenFn, detProg, func() {
				ui.Box().Style(style.Width(style.Fill), style.Padding(8, 0, 0, 0)).Children(func() {
					kv := func(k, v func() string) {
						ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Center)).Children(func() {
							ui.Text(k).Style(
								style.FontSize(11.5), style.FontWeight(540),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.Width(138), style.SingleLine(true), style.NoShrink(true),
							)
							ui.Text(func() string {
								val := strings.TrimSpace(v())
								if val == "" {
									return "—"
								}
								return val
							}).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.Grow(1), style.MinWidth(0),
							).Selectable()
						})
					}
					ui.Column().Style(
						style.Width(style.Fill), style.Padding(8, 12), style.Gap(5), style.Radius(8),
						style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.34, 0.28) })),
						style.BorderWidth(1),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					).Children(func() {
						kv(s.trSig("MCP server"), func() string { return domain.BuiltinComputerMCPID })
						kv(s.trSig("Driver binary"), func() string { return compState().Status.BinaryPath })
						if runtime.GOOS == "darwin" {
							kv(s.trSig("App bundle"), func() string { return compState().Status.AppBundlePath })
							kv(s.trSig("TCC attribution"), func() string { return compState().Status.PermissionState.Attribution })
						}
						ui.Show(func() bool {
							drv := compState().Status
							return drv.DaemonRunning && drv.DaemonPID > 0
						}, func() {
							kv(s.trSig("Daemon PID"), func() string { return fmt.Sprintf("%d", compState().Status.DaemonPID) })
						})
						ui.Row().Style(style.Padding(4, 0, 0, 0), style.Gap(8)).Children(func() {
							settingsGlassButton(s.pal, "cua-open-github", s.trSig("View trycua/cua on GitHub"), kubai.ExternalLink(), true, false, false, func() {
								openExternalURL(cuaGitHubURL)
							})
						})
					})
				})
			})
		})
	})

	// --- Safeguards Summary Card ---
	s.settingsFlatGroupReactive(s.trSig("Active safety guards"), func() {
		guards := []struct {
			title func() string
			desc  func() string
		}{
			{
				s.trSig("Unified guarded gateway"),
				s.trSig("All desktop actions pass through a single guarded channel, preventing duplicate tool conflicts."),
			},
			{
				s.trSig("Bypass protection"),
				s.trSig("Blocks agents from simulating mouse or keyboard input directly through shell scripts."),
			},
			{
				s.trSig("Password & system shortcut protection"),
				s.trSig("Refuses typing into password or secure fields and blocks lock-screen, logout, and sleep shortcuts."),
			},
			{
				s.trSig("User-first control"),
				s.trSig("Automatically yields whenever you are using the mouse or keyboard, preferring non-intrusive background actions."),
			},
		}
		for i, g := range guards {
			item := g
			divider := i < len(guards)-1
			s.settingsFlatRowReactive(item.title, item.desc, func() bool { return divider }, func() {
				ui.Box().Style(
					style.Height(20), style.Padding(0, 7), style.Radius(999),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color { return p.SuccessSurface })),
					style.BorderWidth(1),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.Success.Alpha(0.26) })),
				).Children(func() {
					ui.Text(s.trSig("Active")).Style(
						style.FontSize(10.5), style.FontWeight(580),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })),
						style.SingleLine(true),
					)
				})
			})
		}
	})
}

func (s *desktop) computerPermissionCard(
	key string,
	title, desc func() string,
	stateFn func() domain.ComputerPermissionDetail,
	staleFn func() bool,
	onOpen func(),
) {
	rx := s.rxInit()
	badgeInfo := func() (string, style.Color, style.Color) {
		_ = rx.language.Get()
		p := s.pal()
		state := stateFn()
		stale := staleFn()
		switch {
		case stale:
			return s.tr("Stale grant"), p.Warning, p.WarningSurface
		case state == domain.PermGranted:
			return s.tr("Granted"), p.Success, p.SuccessSurface
		case state == domain.PermDenied:
			return s.tr("Missing"), p.Danger, p.DangerSurface
		case state == domain.PermNotRequired:
			return s.tr("Not required"), p.TextSubtle, settingsGlassTint(p, 0.44, 0.34)
		default:
			return s.tr("Unknown"), p.TextMuted, settingsGlassTint(p, 0.44, 0.34)
		}
	}

	ui.Column().Key(key).Style(
		style.Grow(1), style.MinWidth(0), style.Padding(11, 13), style.Gap(8), style.Radius(10),
		style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.36, 0.30) })),
		style.BorderWidth(1),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Text(title).Style(
				style.FontSize(12.5), style.FontWeight(600),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.Grow(1), style.MinWidth(0),
			)
			ui.Box().Style(
				style.Height(20), style.Padding(0, 7), style.Radius(999),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					_, col, bg := badgeInfo()
					return style.Of(
						style.Background(bg),
						style.BorderColor(col.Alpha(0.28)),
					)
				}),
			).Children(func() {
				ui.Text(func() string {
					lbl, _, _ := badgeInfo()
					return lbl
				}).Style(
					style.FontSize(10.5), style.FontWeight(580),
					style.TextColor(func() style.Color {
						_, col, _ := badgeInfo()
						return col
					}),
					style.SingleLine(true),
				)
			})
		})
		ui.Text(desc).Style(
			style.FontSize(11.5), style.LineHeight(1.45),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
		)
		ui.Show(func() bool { return stateFn() != domain.PermGranted || staleFn() }, func() {
			ui.Row().Style(style.Padding(2, 0, 0, 0)).Children(func() {
				settingsGlassButton(s.pal, key+"-open", s.trSig("Open System Settings"), kubai.ExternalLink(), false, false, false, onOpen)
			})
		})
	})
}

func (s *desktop) computerStatusBadge(p palette, enabled, installing bool, drv domain.ComputerDriverStatus, perm domain.ComputerPermissionState) (string, style.Color, style.Color) {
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
