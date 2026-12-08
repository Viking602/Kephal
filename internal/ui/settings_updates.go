package ui

import (
	"fmt"
	"strings"
	"time"

	mmd "github.com/egoist/mygo/kephalimage/markdown"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/buildinfo"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// settingsTabUpdates is the Settings tab index of the About page.
const settingsTabUpdates = 13

func formatUpdateBytes(n int64) string {
	if n <= 0 {
		return "0 B"
	}
	const (
		kb = 1024.0
		mb = kb * 1024.0
		gb = mb * 1024.0
	)
	v := float64(n)
	switch {
	case v >= gb:
		return fmt.Sprintf("%.2f GB", v/gb)
	case v >= mb:
		return fmt.Sprintf("%.1f MB", v/mb)
	case v >= kb:
		return fmt.Sprintf("%.0f KB", v/kb)
	default:
		return fmt.Sprintf("%d B", n)
	}
}

func formatReleaseDate(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if t, err := time.Parse(time.RFC3339, s); err == nil {
		return t.Local().Format("2006-01-02")
	}
	return s
}

func formatCheckedClock(raw string, zh bool) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	t, err := time.Parse(time.RFC3339, s)
	if err != nil {
		return ""
	}
	age := time.Since(t)
	if age < time.Minute {
		if zh {
			return "刚刚检查"
		}
		return "Checked just now"
	}
	clock := t.Local().Format("15:04")
	if zh {
		return "上次检查 " + clock
	}
	return "Checked " + clock
}

func (s *desktop) settingsUpdatesPage(narrow func() bool) {
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	curState := func() domain.AppUpdateState {
		_ = rx.updaterRev.Get()
		return s.updaterState()
	}

	s.settingsPageHeaderReactive(
		s.trSig("About"),
		nil,
		func() {
			settingsGlassButton(
				s.pal,
				"updater-open-releases",
				s.trSig("GitHub Releases"),
				kubai.ExternalLink(),
				true,
				false,
				false,
				func() {
					openExternalURL(s.updaterState().Check.ReleasesURL)
				},
			)
		},
	)

	// 1. Current version, status summary, action buttons, and live download progress
	s.settingsFlatGroupReactive(s.trSig("Application"), func() {
		statusSummaryFn := func() string {
			_ = rx.language.Get()
			st := curState()
			if s.updater.checking {
				return s.tr("Checking GitHub Releases…")
			}
			switch st.Job.Status {
			case "downloading":
				if st.Job.AssetName != "" {
					return fmt.Sprintf("%s %s…", s.tr("Downloading"), st.Job.AssetName)
				}
				return s.tr("Downloading update…")
			case "verifying":
				return s.tr("Verifying SHA-256 checksum…")
			case "installing":
				return s.tr("Installing update package…")
			case "ready_to_restart":
				return fmt.Sprintf(s.tr("v%s installed — restart Kephal to switch to the new version."), st.Job.TargetVersion)
			case "downloaded":
				return fmt.Sprintf(s.tr("v%s package downloaded — open the installer to finish updating."), st.Job.TargetVersion)
			}
			if s.updater.unsupported {
				return s.tr("Restart the background daemon once to enable the built-in GitHub updater.")
			}
			checked := formatCheckedClock(st.Check.CheckedAt, s.isZH())
			joinChecked := func(msg string) string {
				if checked == "" {
					return msg
				}
				return msg + " · " + checked
			}
			switch st.Check.Status {
			case "available":
				if st.Check.Latest != nil {
					return joinChecked(fmt.Sprintf(s.tr("New version v%s available"), st.Check.Latest.Version))
				}
				return joinChecked(s.tr("A new version is available"))
			case "up_to_date":
				return joinChecked(s.tr("You are on the latest version"))
			case "no_releases":
				return joinChecked(s.tr("No GitHub releases published yet"))
			case "error":
				return s.tr("Could not check GitHub Releases")
			default:
				return s.tr("Check GitHub Releases for newer versions of Kephal.")
			}
		}

		statusColorFn := func() style.Color {
			p := s.pal()
			st := curState()
			if s.updater.checking {
				return p.TextMuted
			}
			switch st.Job.Status {
			case "ready_to_restart":
				return p.Success
			case "downloading", "verifying", "installing", "downloaded":
				return p.Accent
			case "failed":
				return p.Danger
			}
			switch st.Check.Status {
			case "available":
				return p.Accent
			case "up_to_date":
				return p.Success
			case "error":
				return p.Danger
			default:
				return p.TextMuted
			}
		}

		ui.Row().Style(
			style.Width(style.Fill), style.Padding(16, 16), style.Gap(16),
			style.Align(style.Center), style.Wrap(isNarrow),
		).Children(func() {
			// Real app icon + version + status summary
			ui.Row().Style(style.Grow(1), style.MinWidth(220), style.Gap(14), style.Align(style.Center)).Children(func() {
				kephalAppIconReactive(s.pal, 46).Key("about-app-icon")

				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(5)).Children(func() {
					ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
						ui.Text(buildinfo.AppTitle()).Style(
							style.FontSize(15), style.FontWeight(650),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true),
						)
						// Version pill
						ui.Row().Style(
							style.Height(20), style.Padding(0, 7), style.Radius(6), style.Align(style.Center),
							style.BorderWidth(1),
							style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.58, 0.44) })),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						).Children(func() {
							ui.Text(func() string {
								return "v" + curState().Check.CurrentVersion
							}).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontFeatures("tnum"), style.FontSize(11.5), style.FontWeight(560),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true),
							)
						})
						// Channel + platform quiet pill
						ui.Text(func() string {
							st := curState()
							ch := "Release"
							if st.Check.Channel == buildinfo.ChannelDev {
								ch = "Dev"
							}
							return ch + " · " + st.Check.Platform
						}).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true),
						)
					})
					ui.Text(statusSummaryFn).Style(
						style.FontSize(12.5), style.LineHeight(1.45),
						style.TextColor(statusColorFn),
					)
				})
			})

			// Contextual action buttons
			type updateActionKey struct {
				jobStatus   string
				canRestart  bool
				hasDownload bool
				hasUpdate   bool
				hasAsset    bool
				latestVer   string
				releaseURL  string
				unsupported bool
			}
			actionMemo := ui.NewMemoFunc(func() updateActionKey {
				st := curState()
				ak := updateActionKey{
					jobStatus:   st.Job.Status,
					canRestart:  st.Job.CanRestart,
					hasDownload: st.Job.DownloadedPath != "",
					hasUpdate:   st.Check.UpdateAvailable && st.Check.Latest != nil,
					unsupported: s.updater.unsupported,
					releaseURL:  st.Check.ReleasesURL,
				}
				if st.Check.Latest != nil {
					ak.latestVer = st.Check.Latest.Version
					ak.hasAsset = st.Check.Latest.Asset != nil && st.Check.Latest.Asset.DownloadURL != ""
					if st.Check.Latest.HTMLURL != "" {
						ak.releaseURL = st.Check.Latest.HTMLURL
					}
				}
				return ak
			}, nil)

			ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				ui.Dynamic(func() {
					ak := actionMemo.Get()
					if ak.unsupported {
						s.daemonRestartButton("updater-restart-daemon")
						return
					}
					switch ak.jobStatus {
					case "downloading", "verifying", "installing":
						lobeBtn(s.pal, "updater-cancel-btn", s.trSig("Cancel"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.X(),
						}).OnClick(s.cancelAppUpdateDownload)
						return
					case "ready_to_restart":
						lobeBtn(s.pal, "updater-restart-apply-btn", s.trSig("Restart to apply"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.RotateCw(),
							LoadingFn: func() bool {
								_ = rx.updaterRev.Get()
								return s.updater.restarting
							},
						}).OnClick(s.restartToApplyAppUpdate)
						return
					case "downloaded":
						if ak.hasDownload {
							lobeBtn(s.pal, "updater-open-installer-btn", s.trSig("Open installer"), btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.ExternalLink(),
							}).OnClick(func() { s.openDownloadedAppUpdate(false) })
							settingsGlassButton(s.pal, "updater-reveal-installer-btn", s.trSig("Reveal in folder"), kubai.Folder(), false, false, false, func() {
								s.openDownloadedAppUpdate(true)
							})
							return
						}
					}
					if ak.hasUpdate {
						ver := ak.latestVer
						if ak.hasAsset {
							lobeBtn(s.pal, "updater-download-btn", func() string {
								_ = rx.language.Get()
								return fmt.Sprintf("%s v%s", s.tr("Download & install"), ver)
							}, btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.Download(),
							}).OnClick(s.startAppUpdateDownload)
						} else {
							relURL := ak.releaseURL
							lobeBtn(s.pal, "updater-download-web-btn", func() string {
								_ = rx.language.Get()
								return fmt.Sprintf("%s v%s", s.tr("Download"), ver)
							}, btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.ExternalLink(),
							}).OnClick(func() { openExternalURL(relURL) })
						}
					}
					settingsGlassButton(
						s.pal,
						"updater-check-btn",
						s.trSig("Check for updates"),
						kubai.RefreshCw(),
						false,
						func() bool {
							_ = rx.updaterRev.Get()
							return s.updater.checking
						},
						false,
						func() { s.checkAppUpdates(true, false) },
					)
				})
			})
		})

		// Active download/verification/install progress strip
		showProgressFn := func() bool {
			return s.isUpdaterJobActive(curState())
		}
		s.animatedDisclosure("updater-progress-strip", showProgressFn, s.reduceMotion, func() {
			ui.Column().Style(
				style.Width(style.Fill), style.Padding(10, 16, 14, 16), style.Gap(8),
				style.BorderWidth(1, 0, 0, 0),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10)).Children(func() {
					ui.Text(func() string {
						_ = rx.language.Get()
						job := curState().Job
						switch job.Status {
						case "verifying":
							return s.tr("Verifying SHA-256 checksum…")
						case "installing":
							return s.tr("Installing update package…")
						default:
							if job.AssetName != "" {
								return job.AssetName
							}
							return s.tr("Downloading update…")
						}
					}).Style(
						style.FontSize(12), style.FontWeight(520),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
					)
					ui.Text(func() string {
						job := curState().Job
						pct := int(job.Progress*100 + 0.5)
						if pct < 0 {
							pct = 0
						}
						if pct > 100 {
							pct = 100
						}
						if job.TotalBytes > 0 {
							return fmt.Sprintf("%s / %s · %d%%", formatUpdateBytes(job.DownloadedBytes), formatUpdateBytes(job.TotalBytes), pct)
						}
						if job.DownloadedBytes > 0 {
							return formatUpdateBytes(job.DownloadedBytes)
						}
						return fmt.Sprintf("%d%%", pct)
					}).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontFeatures("tnum"), style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true), style.NoShrink(true),
					)
				})

				// Smooth GPU-painted progress bar
				bar := ui.Box().Key("updater-progress-bar").Style(
					style.Width(style.Fill), style.Height(6), style.Radius(3),
					style.Overflow(style.Clip),
				)
				bar.Draw(func(pt *ui.Painter, r ui.Rect) {
					p := s.pal()
					job := curState().Job
					pt.Fill(r, settingsGlassTrackBg(p), 3)
					frac := float32(job.Progress)
					if job.Status == "verifying" || job.Status == "installing" {
						frac = 1
					}
					if frac < 0.02 && job.Status == "downloading" {
						frac = 0.02
					}
					if frac > 1 {
						frac = 1
					}
					fillW := r.W * frac
					if fillW > 0 {
						pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: fillW, H: r.H}, p.Accent, 3)
					}
				})
			})
		})

		// Inline error notice (when check or download failed)
		errMsgFn := func() string {
			st := curState()
			if s.updater.err != "" {
				return s.updater.err
			}
			if st.Job.Status == "failed" && st.Job.Error != "" {
				return st.Job.Error
			}
			if st.Check.Error != "" {
				return st.Check.Error
			}
			return ""
		}
		s.animatedDisclosure("updater-error-strip", func() bool { return errMsgFn() != "" }, s.reduceMotion, func() {
			ui.Row().Style(
				style.Width(style.Fill), style.Padding(10, 16, 12, 16), style.Gap(8),
				style.Align(style.Center),
				style.BorderWidth(1, 0, 0, 0),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.Background(s.palColor(func(p palette) style.Color { return p.Danger.Alpha(0.07) })),
			).Children(func() {
				ui.Icon(kubai.CircleAlert()).Style(
					style.FontSize(14), style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })),
				)
				ui.Text(errMsgFn).Style(
					style.FontSize(12), style.LineHeight(1.45),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })),
					style.Grow(1), style.MinWidth(0),
				).Selectable()
			})
		})
	})

	// 2. Parsed GitHub Release details & release notes
	ui.Show(func() bool { return curState().Check.Latest != nil }, func() {
		groupTitleFn := func() string {
			_ = rx.language.Get()
			if curState().Check.UpdateAvailable {
				return s.tr("Available update")
			}
			return s.tr("Latest GitHub Release")
		}
		s.settingsFlatGroupReactive(groupTitleFn, func() {
			// Release header row
			ui.Row().Style(
				style.Width(style.Fill), style.Padding(13, 16), style.Gap(12),
				style.Align(style.Center), style.Wrap(isNarrow),
			).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
					ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
						ui.Text(func() string {
							rel := curState().Check.Latest
							if rel == nil {
								return ""
							}
							if rel.Name != "" {
								return rel.Name
							}
							return rel.TagName
						}).Style(
							style.FontSize(14), style.FontWeight(620),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						ui.Row().Style(
							style.Height(19), style.Padding(0, 6), style.Radius(5), style.Align(style.Center),
							style.Background(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.14) })),
						).Children(func() {
							ui.Text(func() string {
								rel := curState().Check.Latest
								if rel == nil {
									return ""
								}
								if rel.TagName != "" {
									return rel.TagName
								}
								return "v" + rel.Version
							}).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(11), style.FontWeight(580),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
								style.SingleLine(true),
							)
						})
						ui.Show(func() bool {
							rel := curState().Check.Latest
							return rel != nil && rel.Prerelease
						}, func() {
							ui.Row().Style(
								style.Height(19), style.Padding(0, 6), style.Radius(5), style.Align(style.Center),
								style.Background(s.palColor(func(p palette) style.Color { return p.Warning.Alpha(0.16) })),
							).Children(func() {
								ui.Text(s.trSig("Pre-release")).Style(
									style.FontSize(10.5), style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
									style.SingleLine(true),
								)
							})
						})
					})

					ui.Show(func() bool {
						rel := curState().Check.Latest
						return rel != nil && (rel.PublishedAt != "" || rel.Asset != nil)
					}, func() {
						ui.Text(func() string {
							_ = rx.language.Get()
							rel := curState().Check.Latest
							if rel == nil {
								return ""
							}
							var parts []string
							if d := formatReleaseDate(rel.PublishedAt); d != "" {
								parts = append(parts, fmt.Sprintf("%s %s", s.tr("Published"), d))
							}
							if rel.Asset != nil {
								assetDesc := rel.Asset.Name
								if rel.Asset.Size > 0 {
									assetDesc += " (" + formatUpdateBytes(rel.Asset.Size) + ")"
								}
								parts = append(parts, assetDesc)
								if rel.Asset.SHA256 != "" {
									parts = append(parts, "SHA-256")
								}
							} else {
								parts = append(parts, s.tr("No prebuilt asset matched for this platform"))
							}
							return strings.Join(parts, " · ")
						}).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					})
				})

				settingsGlassButton(
					s.pal,
					"updater-open-release-page",
					s.trSig("Release notes"),
					kubai.ExternalLink(),
					false,
					false,
					false,
					func() {
						st := s.updaterState()
						if st.Check.Latest != nil && st.Check.Latest.HTMLURL != "" {
							openExternalURL(st.Check.Latest.HTMLURL)
						} else {
							openExternalURL(st.Check.ReleasesURL)
						}
					},
				)
			})

			// Markdown release notes body
			ui.Show(func() bool {
				rel := curState().Check.Latest
				return rel != nil && strings.TrimSpace(rel.Body) != ""
			}, func() {
				ui.Box().Style(
					style.Width(style.Fill), style.Padding(12, 16, 14, 16),
					style.BorderWidth(1, 0, 0, 0),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				).Children(func() {
					type releaseNotesStyle struct {
						body             string
						preset           string
						dark, spring     bool
						uiFont, codeFont string
						clarity          float32
					}
					ui.DynamicOn(func() releaseNotesStyle {
						_ = rx.wallpaperTextClarity.Get()
						p := s.pal()
						body := ""
						if rel := curState().Check.Latest; rel != nil {
							body = strings.TrimSpace(rel.Body)
						}
						return releaseNotesStyle{
							body:     body,
							preset:   rx.theme.Get(),
							dark:     p.Dark,
							spring:   p.Spring,
							uiFont:   p.UIFont,
							codeFont: p.CodeFont,
							clarity:  s.activeWallpaperTextClarity(),
						}
					}, func(st releaseNotesStyle) {
						if st.body == "" {
							return
						}
						mmd.View(st.body, &mmd.Options{
							Theme:     chatMarkdownThemeForClarity(ltheme.TokensOf(), st.spring, false, 12.5, 1.55, st.uiFont, st.codeFont, st.clarity),
							OnLink:    func(dest string) { openExternalURL(dest) },
							StyleMenu: func(menu *ui.Menu) { styleGlassMenu(menu, s.palPeek()) },
						}).Key("updater-release-notes-md")
					})
				})
			})
		})
	})

	// 3. Update preferences
	s.settingsFlatGroupReactive(s.trSig("Update preferences"), func() {
		curCfg := func() domain.UpdaterConfig {
			_ = rx.settingsRev.Get()
			return domain.NormalizeUpdaterConfig(s.runtimeSettings.Updater)
		}

		s.settingsFlatRowReactive(
			s.trSig("Check for updates automatically"),
			nil,
			func() bool { return true },
			func() {
				nebulaToggleSwitch(
					s.pal,
					"updater-auto-check-switch",
					s.trSig("Check for updates automatically"),
					func() bool { return curCfg().IsAutoCheckEnabled() },
					false,
					func(next bool) {
						cfg := ui.Untrack(curCfg)
						cfg.DisableAutoCheck = !next
						s.saveUpdaterSettings(cfg)
					},
				)
			},
		)

		s.settingsFlatRowReactive(
			s.trSig("Include pre-release versions"),
			nil,
			func() bool { return true },
			func() {
				nebulaToggleSwitch(
					s.pal,
					"updater-prerelease-switch",
					s.trSig("Include pre-release versions"),
					func() bool { return curCfg().IncludePrerelease || buildinfo.IsDev() },
					buildinfo.IsDev(),
					func(next bool) {
						cfg := ui.Untrack(curCfg)
						cfg.IncludePrerelease = next
						s.saveUpdaterSettings(cfg)
					},
				)
			},
		)

		s.settingsFlatRowReactive(
			s.trSig("Release source"),
			nil,
			func() bool { return false },
			func() {
				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					repoURLFn := func() string { return "github.com/" + curState().Check.Repo }
					ui.Text(repoURLFn).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(12),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true),
					).Selectable()
					ui.Dynamic(func() {
						u := curState().Check.ReleasesURL
						if u != "" {
							action.CopyButton(u, action.CopyButtonProps{Size: ltheme.Small}).Key("updater-copy-repo-url")
						}
					})
				})
			},
		)
	})
}

// headerUpdatePill renders a compact quick-upgrade capsule in the home topbar
// immediately to the left of the Desktop | Terminal switch whenever an update
// is available, downloading/installing, downloaded, or ready to restart.
func (s *desktop) headerUpdatePill() {
	c := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(c) }
	pillMemo := ui.NewMemo(func() headerUpdatePillState {
		return s.headerUpdatePillInfo()
	})

	ui.Show(func() bool { return pillMemo.Get().visible }, func() {
		btn := ui.ButtonBase().Key("header-update-pill").Label(func() string {
			return pillMemo.Get().label
		}).Style(
			style.Height(28), style.Padding(0, 10, 0, 9), style.Gap(5), style.Radius(14),
			style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				rm := prefersReducedMotion()
				info := pillMemo.Get()
				accent := p.Accent
				if info.ready {
					accent = p.Success
				}
				enterTr := s.withEnterMotion(p.TransitionAttr, rm, style.Opacity(0), style.Scale(0.96), style.Y(-3))
				return style.Of(
					style.Background(accent.Alpha(0.13)),
					style.BorderColor(accent.Alpha(0.34)),
					style.Hover(
						style.Background(accent.Alpha(0.21)),
						style.BorderColor(accent.Alpha(0.50)),
					),
					enterTr,
				)
			}),
		)
		btn.Children(func() {
			ui.Icon(func() *ui.SVG {
				switch pillMemo.Get().iconKind {
				case "restart":
					return kubai.RotateCw()
				case "open":
					return kubai.ExternalLink()
				default:
					return kubai.ArrowUpCircle()
				}
			}).Style(
				style.FontSize(12.5), style.NoShrink(true),
				style.TextColor(func() style.Color {
					p := s.pal()
					if pillMemo.Get().ready {
						return p.Success
					}
					return p.Accent
				}),
			)
			ui.Text(func() string {
				return pillMemo.Get().label
			}).Style(
				style.FontFeatures("tnum"), style.FontSize(11.5), style.FontWeight(600),
				style.SingleLine(true),
				style.TextColor(func() style.Color {
					p := s.pal()
					if pillMemo.Get().ready {
						return p.Success
					}
					return p.Accent
				}),
			)
		}).OnClick(func() {
			s.triggerQuickAppUpdate()
		})
		ui.Show(func() bool { return !btn.Focused() }, func() {
			overlay.Tooltip(btn, func() string { return pillMemo.Get().tooltip }, overlay.TooltipProps{})
		})
	})
}
