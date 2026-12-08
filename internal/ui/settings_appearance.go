package ui

import (
	"encoding/json"
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

func (a *terminalAppearancePrefs) UnmarshalJSON(data []byte) error {
	type storedAppearance terminalAppearancePrefs
	stored := storedAppearance(*a)
	if err := json.Unmarshal(data, &stored); err != nil {
		return err
	}
	// JSON retains the color channels, while MyGo's constructor restores its set flag.
	restoreColor := func(c style.Color) style.Color {
		if c.A == 0 {
			return c
		}
		return style.RGBA(c.R, c.G, c.B, float32(c.A)/255)
	}
	stored.Foreground = restoreColor(stored.Foreground)
	stored.Background = restoreColor(stored.Background)
	stored.CursorColor = restoreColor(stored.CursorColor)
	for i, c := range stored.ANSI {
		stored.ANSI[i] = restoreColor(c)
	}
	*a = terminalAppearancePrefs(stored)
	return nil
}

// Tab 0: General & Appearance (miniature window previews + flat theme swatches + flat hairline rows)
func (s *desktop) settingsAppearancePage(narrow func() bool) {
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	s.settingsPageHeaderReactive(
		s.trSig("General & Appearance"),
		s.trSig("Customize visual theme presets, light or dark mode, fonts, language, and default workspace behavior."),
		nil,
	)

	activeThemeID := func() string {
		id := rx.theme.Get()
		if !isValidThemePreset(id) {
			return "spring-missive"
		}
		return id
	}

	previewPalette := func(dark bool) func() palette {
		return func() palette {
			p := s.pal()
			pp := resolvePalette(activeThemeID(), dark, ui.Preferences{})
			pp.GlassLevel = p.GlassLevel
			pp.Wallpaper = p.Wallpaper
			pp.WallpaperFit = p.WallpaperFit
			pp.WallpaperBlur = p.WallpaperBlur
			pp.WallpaperTextClarity = p.WallpaperTextClarity
			return pp
		}
	}
	lightPalFn := previewPalette(false)
	darkPalFn := previewPalette(true)

	// Appearance Mode: 3 Cindy-style miniature window previews directly on canvas
	ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
		ui.Text(s.trSig("Appearance")).Style(
			style.FontSize(12), style.FontWeight(600),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
		)
		modes := []struct {
			id    string
			label func() string
		}{
			{"system", s.trSig("System")},
			{"light", s.trSig("Light")},
			{"dark", s.trSig("Dark")},
		}

		ui.Row().Style(
			style.Width(style.Fill), style.Gap(14),
			style.Wrap(isNarrow),
		).Children(func() {
			for _, item := range modes {
				m := item
				isSel := func() bool {
					cur := rx.appearance.Get()
					return cur == m.id || (cur == "" && m.id == "system")
				}
				tileHovered := ui.NewSignal(false)
				tile := ui.ButtonBase().Key("appearance-tile-"+m.id).Label(m.label).Style(
					style.Direction(style.Vertical), style.Align(style.Center), style.Gap(7),
					style.Cursor(style.CursorPointer),
					style.Width(func() float32 {
						if isNarrow() {
							return 132
						}
						return 152
					}),
					style.Dynamic(func() style.Attr { return s.pal().TransitionAttr }),
				)
				tile.OnHover(func(in bool) { tileHovered.Set(in) })
				tile.Children(func() {
					frame := ui.Row().Style(
						style.Width(style.Fill), style.Height(84), style.Radius(radiusControl), style.Overflow(style.Clip),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if isSel() {
								if p.Mono {
									if p.Dark {
										return style.Of(
											style.BorderWidth(1.5),
											style.BorderColor(style.RGBA(255, 255, 255, 0.55)),
											style.Shadow(style.BoxShadow{Y: 4, Blur: 16, Color: style.RGBA(0, 0, 0, 0.45)}),
										)
									}
									return style.Of(
										style.BorderWidth(1.5),
										style.BorderColor(style.RGBA(28, 32, 40, 0.58)),
										style.Shadow(style.BoxShadow{Y: 5, Blur: 16, Color: style.RGBA(18, 24, 34, 0.14)}),
									)
								}
								if p.Nebula {
									if p.Dark {
										return style.Of(
											style.BorderWidth(1.5),
											style.BorderColor(p.Accent.Alpha(0.82)),
											style.Shadow(style.BoxShadow{Y: 4, Blur: 16, Color: style.RGBA(0, 0, 0, 0.42)}),
										)
									}
									return style.Of(
										style.BorderWidth(1.5),
										style.BorderColor(p.Accent.Alpha(0.78)),
										style.Shadow(style.BoxShadow{Y: 5, Blur: 16, Color: p.Accent.Alpha(0.16)}),
									)
								}
								return style.Of(style.BorderWidth(2), style.BorderColor(p.Accent))
							}
							if tileHovered.Get() {
								return style.Of(style.BorderWidth(1), style.BorderColor(p.BorderStrong))
							}
							return style.Of(style.BorderWidth(1), style.BorderColor(p.Border))
						}),
					)
					frame.Children(func() {
						switch m.id {
						case "light":
							renderMiniWindow(lightPalFn)
						case "dark":
							renderMiniWindow(darkPalFn)
						default:
							// System: single unified split window — Light left half | Dark right half
							ui.Row().Style(
								style.Grow(1), style.Basis(0), style.Height(style.Fill), style.Overflow(style.Clip),
								style.BorderColor(s.palColor(func(p palette) style.Color { return p.Border })),
								style.BorderWidth(0, 1, 0, 0),
							).Children(func() {
								renderMiniWindowLeftHalf(lightPalFn)
							})
							ui.Row().Style(style.Grow(1), style.Basis(0), style.Height(style.Fill), style.Overflow(style.Clip)).Children(func() {
								renderMiniWindowRightHalf(darkPalFn)
							})
						}
					})

					ui.Text(m.label).Style(
						style.FontSize(12), style.FontWeight(500), style.SingleLine(true),
						style.TextColor(func() style.Color {
							p := s.pal()
							if isSel() {
								return p.Text
							}
							return p.TextMuted
						}),
					)
				}).OnClick(func() {
					if s.prefs.Appearance != m.id {
						s.setAppearancePref(m.id)
						s.pushPrefSavedToast(s.tr("Appearance"), ui.Untrack(m.label))
					}
				})
			}
		})
	})

	// Color Theme: flat single-layer swatch strip directly on canvas (no nested cards)
	ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
		ui.Text(s.trSig("Theme")).Style(
			style.FontSize(12), style.FontWeight(600),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
		)
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Wrap(true)).Children(func() {
			for _, preset := range themePresets {
				pr := preset
				isActive := func() bool { return activeThemeID() == pr.ID }
				swatchPal := func() palette { return resolvePalette(pr.ID, s.pal().Dark, ui.Preferences{}) }

				chip := ui.ButtonBase().Key("theme-"+pr.ID).Label(pr.Name).Style(
					style.Height(36), style.Padding(0, 12), style.Gap(7), style.Radius(radiusControl),
					style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						if isActive() {
							if p.Nebula {
								return style.Of(
									style.Background(style.Transparent),
									style.BorderWidth(1),
									style.BorderColor(style.Transparent),
									p.TransitionAttr,
								)
							}
							return style.Of(
								style.Background(p.AccentSurface),
								style.BorderWidth(1.5),
								style.BorderColor(p.Accent),
								p.TransitionAttr,
							)
						}
						return style.Of(
							style.Background(settingsGlassTint(p, 0.58, 0.52)),
							style.BorderWidth(1),
							style.BorderColor(p.BorderSubtle),
							style.Hover(
								style.Background(settingsGlassControlBg(p, true)),
								style.BorderColor(p.BorderStrong),
							),
							p.TransitionAttr,
						)
					}),
				)
				ui.Effect(func() {
					_ = s.pal()
					_ = isActive()
					chip.Repaint()
				})
				chip.Draw(func(pt *ui.Painter, r ui.Rect) {
					p := s.palPeek()
					if ui.Untrack(isActive) && p.Nebula {
						paintLiquidActivePill(pt, r, radiusControl, p, 1)
					}
				})
				chip.Children(func() {
					// Split dual-tone swatch dot (canvas tone + accent tone)
					ui.Row().Style(
						style.Width(14), style.Height(14), style.Radius(7), style.Overflow(style.Clip),
						style.BorderWidth(1),
						style.BorderColor(func() style.Color { return swatchPal().BorderStrong }),
						style.NoShrink(true),
					).Children(func() {
						ui.Box().Style(style.Grow(1), style.Height(style.Fill), style.Background(func() style.Color { return swatchPal().Sidebar }))
						ui.Box().Style(style.Grow(1), style.Height(style.Fill), style.Background(style.Hex(pr.Swatch)))
					})
					ui.Text(pr.Name).Style(
						style.FontSize(12.5), style.FontWeight(500),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
				}).OnClick(func() {
					if s.prefs.Theme != pr.ID {
						s.setThemePref(pr.ID)
						s.pushPrefSavedToast(s.tr("Theme"), pr.Name)
					}
				})
			}
		})
	})

	// Interface section (flat hairline rows)
	s.settingsFlatGroupReactive(s.trSig("Interface"), func() {
		s.settingsFlatRowReactive(
			s.trSig("Language"),
			s.trSig("Display language for the workbench and preferred language for websites."),
			func() bool { return true },
			func() {
				langs := []string{"zh-Hans", "en"}
				settingsGlassSegmented(
					s.pal,
					"language-seg",
					[]string{"简体中文", "English"},
					func() int {
						if rx.language.Get() == "en" {
							return 1
						}
						return 0
					},
					func(idx int) {
						if idx < 0 || idx >= len(langs) {
							return
						}
						lang := langs[idx]
						s.setLanguagePref(lang)
						if s.win != nil {
							mygo.App.SetLocale(lang)
						}
						lbl := "简体中文"
						if lang == "en" {
							lbl = "English"
						}
						s.pushPrefSavedToast(s.tr("Language"), lbl)
					},
				)
			},
		)

		s.settingsGlassTransparencyRow(narrow)

		s.settingsFlatRowReactive(
			s.trSig("Reduce motion"),
			s.trSig("Disable shimmer, animated status icons, and spring animations (follows system Reduce Motion)."),
			func() bool { return false },
			func() {
				nebulaToggleSwitch(s.pal, "reduce-motion-switch", s.trSig("Reduce motion"), rx.reduceMotion.Get, false, func(next bool) {
					s.setReduceMotionPref(next)
					stateLbl := s.tr("Off")
					if next {
						stateLbl = s.tr("On")
					}
					s.pushPrefSavedToast(s.tr("Reduce motion"), stateLbl)
				})
			},
		)
	})

	// Wallpaper & frosted glass reveal section
	ui.Dynamic(func() {
		s.settingsWallpaperSection(s.palPeek(), isNarrow())
	})

	// Typography & Fonts section (system-first, ChatGPT desktop client parity)
	s.settingsTypographySection(narrow)

	// Session title generation section (flat hairline rows)
	s.settingsFlatGroupReactive(s.trSig("Session title generation"), func() {
		curTG := func() domain.TitleGeneratorConfig {
			_ = rx.settingsRev.Get()
			return domain.NormalizeTitleGeneratorConfig(s.runtimeSettings.TitleGenerator)
		}

		s.settingsFlatRowReactive(
			s.trSig("Auto-generate session title"),
			s.trSig("Automatically summarize the first message into a concise session title."),
			func() bool { return true },
			func() {
				nebulaToggleSwitch(s.pal, "auto-title-switch", s.trSig("Auto-generate session title"), func() bool {
					return curTG().IsEnabled()
				}, false, func(next bool) {
					updated := ui.Untrack(curTG)
					updated.Disabled = !next
					s.saveTitleGeneratorSettings(updated)
				})
			},
		)

		s.settingsFlatRowReactive(
			s.trSig("Title generation model"),
			s.trSig("Choose which agent and model generate session titles. Defaults to a fast lightweight model."),
			func() bool { return false },
			func() {
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Show(func() bool {
						tg := curTG()
						return tg.Runtime != "" || tg.Model != ""
					}, func() {
						resetBtn := ui.ButtonBase().Key("title-model-reset").Label(s.trSig("Reset to auto selection")).Style(
							style.Height(26), style.Padding(0, 9), style.Gap(4), style.Radius(radiusControl),
							style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.Background(settingsGlassControlBg(p, false)),
									style.BorderColor(settingsGlassCardBorder(p)),
									style.Hover(
										style.Background(settingsGlassControlBg(p, true)),
										style.BorderColor(p.BorderStrong),
									),
									p.TransitionAttr,
								)
							}),
						)
						resetBtn.Children(func() {
							ui.Icon(kubai.RotateCcw()).Style(
								style.FontSize(11),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.NoShrink(true),
							)
							ui.Text(s.trSig("Reset to auto selection")).Style(
								style.FontSize(11), style.FontWeight(520),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							updated := ui.Untrack(curTG)
							updated.Runtime = ""
							updated.Model = ""
							s.saveTitleGeneratorSettings(updated)
						})
					})

					s.composerModelPopoverReactive(func() composerPickerOpts {
						_ = rx.language.Get()
						tg := curTG()
						hasCustom := tg.Runtime != "" || tg.Model != ""
						triggerLabel := ""
						if !hasCustom {
							triggerLabel = s.tr("Auto (fast model)")
						}
						return composerPickerOpts{
							Key:                 "settings-title-model",
							AllowSwitchRT:       true,
							ModelOnly:           true,
							TriggerLabel:        triggerLabel,
							ExcludeOrchestrator: true,
							RuntimeID:           tg.Runtime,
							Model:               tg.Model,
							FullOpen:            &s.settingsTitleModelPopOpen,
							StartFull:           true,
							OnSelectModel: func(rt, model string) {
								updated := ui.Untrack(curTG)
								updated.Runtime = rt
								updated.Model = model
								s.saveTitleGeneratorSettings(updated)
							},
						}
					})
				})
			},
		)
	})

	// Desktop notifications section (flat hairline rows)
	s.settingsDesktopNotificationsSection()

	// Workspace defaults section (flat hairline rows)
	s.settingsFlatGroupReactive(s.trSig("Workspace defaults"), func() {
		s.settingsFlatRowReactive(
			s.trSig("Diff view layout"),
			s.trSig("Choose unified inline diffs or side-by-side split diffs."),
			func() bool { return false },
			func() {
				ui.Dynamic(func() {
					_ = rx.language.Get()
					settingsGlassSegmented(
						s.pal,
						"diff-layout-seg",
						[]string{s.tr("Unified diff"), s.tr("Split diff")},
						func() int {
							if rx.diffSplit.Get() {
								return 1
							}
							return 0
						},
						func(idx int) {
							split := idx == 1
							s.setDiffSplit(split)
							lbl := s.tr("Unified diff")
							if split {
								lbl = s.tr("Split diff")
							}
							s.pushPrefSavedToast(s.tr("Diff view layout"), lbl)
						},
					)
				})
			},
		)
	})
}

func (s *desktop) settingsDesktopNotificationsSection() {
	rx := s.rxInit()
	curCfg := func() domain.NotificationConfig {
		_ = rx.settingsRev.Get()
		return s.notificationConfig()
	}
	enabledFn := func() bool { return curCfg().IsEnabled() }
	osDeniedFn := func() bool {
		_ = rx.desktopNotifyRev.Get()
		return s.desktopNotify.osDenied
	}

	s.settingsFlatGroupReactive(s.trSig("Desktop notifications"), func() {
		s.settingsFlatRowReactive(
			s.trSig("Enable desktop notifications"),
			s.trSig("Notify via system notifications when Agent tasks complete, wait for input, or hit errors while Kephal is in the background or on another session."),
			func() bool { return enabledFn() || osDeniedFn() },
			func() {
				ui.Row().Style(style.Gap(10), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Show(enabledFn, func() {
						settingsGlassButton(
							s.pal,
							"notify-send-test",
							s.trSig("Send test"),
							kubai.BellRing(),
							false,
							false,
							false,
							func() { s.sendTestDesktopNotification() },
						)
					})
					nebulaToggleSwitch(s.pal, "desktop-notify-master-switch", s.trSig("Enable desktop notifications"), enabledFn, false, func(next bool) {
						updated := ui.Untrack(curCfg)
						updated.DisableAll = !next
						s.saveNotificationSettings(updated)
					})
				})
			},
		)

		s.animatedDisclosure("desktop-notify-events", enabledFn, s.reduceMotion, func() {
			s.settingsFlatRowReactive(
				s.trSig("Task completed"),
				s.trSig("Notify when an Agent turn or delegated task finishes."),
				func() bool { return true },
				func() {
					nebulaToggleSwitch(s.pal, "desktop-notify-completed-switch", s.trSig("Task completed"), func() bool {
						return curCfg().AllowsCompleted()
					}, false, func(next bool) {
						updated := ui.Untrack(curCfg)
						updated.DisableCompleted = !next
						s.saveNotificationSettings(updated)
					})
				},
			)

			s.settingsFlatRowReactive(
				s.trSig("Waiting for input"),
				s.trSig("Notify when an Agent pauses for approval, confirmation, or additional input."),
				func() bool { return true },
				func() {
					nebulaToggleSwitch(s.pal, "desktop-notify-waiting-switch", s.trSig("Waiting for input"), func() bool {
						return curCfg().AllowsWaitingInput()
					}, false, func(next bool) {
						updated := ui.Untrack(curCfg)
						updated.DisableWaitingInput = !next
						s.saveNotificationSettings(updated)
					})
				},
			)

			s.settingsFlatRowReactive(
				s.trSig("Errors and failures"),
				s.trSig("Notify when an Agent run fails, is blocked, or needs attention."),
				func() bool { return true },
				func() {
					nebulaToggleSwitch(s.pal, "desktop-notify-error-switch", s.trSig("Errors and failures"), func() bool {
						return curCfg().AllowsError()
					}, false, func(next bool) {
						updated := ui.Untrack(curCfg)
						updated.DisableError = !next
						s.saveNotificationSettings(updated)
					})
				},
			)

			s.settingsFlatRowReactive(
				s.trSig("Notification sound"),
				s.trSig("Play the system alert sound when a desktop notification arrives."),
				osDeniedFn,
				func() {
					nebulaToggleSwitch(s.pal, "desktop-notify-sound-switch", s.trSig("Notification sound"), func() bool {
						return curCfg().IsSoundEnabled()
					}, false, func(next bool) {
						updated := ui.Untrack(curCfg)
						updated.MuteSound = !next
						s.saveNotificationSettings(updated)
					})
				},
			)
		})

		s.animatedDisclosure("desktop-notify-os-denied", osDeniedFn, s.reduceMotion, func() {
			ui.Row().Style(
				style.Width(style.Fill), style.Padding(10, 16, 12, 16), style.Gap(8),
				style.Align(style.Center),
				style.BorderWidth(1, 0, 0, 0),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.Background(s.palColor(func(p palette) style.Color { return p.Warning.Alpha(0.08) })),
			).Children(func() {
				ui.Icon(kubai.TriangleAlert()).Style(
					style.FontSize(14), style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
				)
				ui.Text(s.trSig("System notifications are disabled for Kephal in OS settings. Task status still displays normally inside Kephal.")).Style(
					style.FontSize(12), style.LineHeight(1.45),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.Grow(1), style.MinWidth(0),
				)
			})
		})
	})
}

func (s *desktop) settingsGlassTransparencyRow(narrow func() bool) {
	c := ui.Current()
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	padAttr := style.Dynamic(func() style.Attr {
		if !s.pal().Nebula {
			return style.Padding(15, 0)
		}
		return style.Padding(13, 16)
	})

	sysOpaque := func() bool {
		_ = s.pal()
		return c.Preferences().ReduceTransparency
	}

	renderControls := func() {
		ui.Row().Key("glass-transparency-controls").Style(style.Align(style.Center), style.Gap(10), style.NoShrink(true)).Children(func() {
			settingsSliderPreview(s.pal, "glass-transparency-preview", func(pt *ui.Painter, r ui.Rect) {
				p := s.palPeek()
				if p.hasWallpaper() && !pt.Preferences().ReduceTransparency && !glassIsSolid(p.GlassLevel) {
					drawThemeBackdropRounded(pt, r, p, 0)
					return
				}
				if p.Mono {
					if p.Dark {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: style.Hex("#1A1D24"), At: 0},
								{Color: style.Hex("#2F3542"), At: 0.52},
								{Color: style.Hex("#14171D"), At: 1},
							},
						}, 0)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, style.RGBA(228, 234, 242, 0.52), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, style.RGBA(110, 198, 162, 0.36), 8)
					} else {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: style.Hex("#D2D7E0"), At: 0},
								{Color: style.Hex("#EFF2F7"), At: 0.50},
								{Color: style.Hex("#C6CDD8"), At: 1},
							},
						}, 0)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, style.RGBA(28, 32, 40, 0.48), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, style.RGBA(255, 255, 255, 0.92), 8)
					}
					return
				}
				if p.Spring {
					if p.Dark {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: style.Hex("#132F34"), At: 0},
								{Color: style.Hex("#1E4745"), At: 0.52},
								{Color: style.Hex("#393424"), At: 1},
							},
						}, 0)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, style.RGBA(74, 212, 194, 0.58), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, style.RGBA(224, 196, 134, 0.52), 8)
					} else {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: style.Hex("#88DCCB"), At: 0},
								{Color: style.Hex("#D9ECE3"), At: 0.50},
								{Color: style.Hex("#EBD29E"), At: 1},
							},
						}, 0)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, style.RGBA(32, 158, 144, 0.56), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, style.RGBA(255, 240, 196, 0.85), 8)
					}
					return
				}
				if p.Dark {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 135,
						Stops: []ui.GradientStop{
							{Color: style.Hex("#1E1A48"), At: 0},
							{Color: style.Hex("#43247A"), At: 0.52},
							{Color: style.Hex("#163E5C"), At: 1},
						},
					}, 0)
					pt.Fill(ui.Rect{X: r.X + 8, Y: r.Y + 4, W: 16, H: 16}, style.RGBA(167, 139, 250, 0.65), 8)
					pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, style.RGBA(56, 189, 248, 0.58), 8)
				} else {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 135,
						Stops: []ui.GradientStop{
							{Color: style.Hex("#B89DFB"), At: 0},
							{Color: style.Hex("#D9D4F8"), At: 0.52},
							{Color: style.Hex("#95D5FA"), At: 1},
						},
					}, 0)
					pt.Fill(ui.Rect{X: r.X + 8, Y: r.Y + 4, W: 16, H: 16}, style.RGBA(124, 58, 237, 0.48), 8)
					pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, style.RGBA(96, 184, 255, 0.72), 8)
				}
			}, func() {
				ui.Box().Key("glass-transparency-preview-chip").Style(
					style.Width(48), style.Height(20), style.Radius(radiusBadge),
					style.Align(style.Center), style.Justify(style.Center), style.Overflow(style.Clip),
					style.BorderWidth(1),
					style.BorderColor(s.palColor(liquidGlassBorder)),
				).MaterialFunc(func() ui.Material {
					return liquidPopoverMaterial(s.pal(), false)
				}).Children(func() {
					ui.Text("Aa").Style(
						style.FontSize(10.5), style.FontWeight(650),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
				})
			})

			// Smooth 0%..100% tactile slider with default 60% reference notch.
			const padSliderX = float32(8)
			sliderSig := ui.NewSignal(float64(rx.glassTransparency.Peek()))
			dragging := ui.NewSignal(false)
			hovered := ui.NewSignal(false)

			ui.Watch(rx.glassTransparency.Get, func(v, _ int) {
				if !dragging.Peek() {
					fv := float64(v)
					s.glassSliderVal = fv
					if sliderSig.Peek() != fv {
						sliderSig.Set(fv)
					}
				}
			})

			applySliderVal := func(v float64, toast bool) {
				snapped := clampGlassTransparency(int(math.Round(v/5.0)) * 5)
				s.glassSliderVal = float64(snapped)
				if snapped != rx.glassTransparency.Peek() {
					s.setGlassTransparencyPref(snapped)
				}
				if toast {
					s.pushPrefSavedToast(s.tr("Glass transparency"), fmt.Sprintf("%d%%", snapped))
				}
			}

			sl := ui.SliderBase(sliderSig, 0, 100, ui.SliderOptions{Step: 5}).
				Key("glass-transparency-slider").
				Label(s.trSig("Glass transparency")).
				FocusRing(false).
				Style(
					style.Width(func() float32 {
						if isNarrow() {
							return 136
						}
						return 156
					}),
					style.Height(26),
					style.Padding(0, padSliderX, 0, padSliderX),
					style.Dynamic(func() style.Attr {
						if dragging.Get() {
							return style.Cursor(style.CursorGrabbing)
						}
						return style.Cursor(style.CursorGrab)
					}),
				)

			sl.OnHover(func(in bool) { hovered.Set(in) })
			sl.OnPress(func(down bool) {
				wasDragging := dragging.Peek()
				dragging.Set(down)
				s.glassSliderDragging = down
				if wasDragging && !down {
					snapped := clampGlassTransparency(int(math.Round(sliderSig.Peek()/5.0)) * 5)
					sliderSig.Set(float64(snapped))
					applySliderVal(float64(snapped), true)
				}
			})
			sl.OnChange(func() {
				v := sliderSig.Peek()
				s.glassSliderVal = v
				applySliderVal(v, !dragging.Peek())
			})

			animFrac := animateControlValue(func() float32 {
				return clampF32(float32(sliderSig.Get())/100.0, 0, 1)
			}, func() bool {
				p := s.pal()
				return dragging.Get() || p.ReduceMotion || p.InstantTransition
			}, ui.Animation{
				Spring: ui.SpringOptions{Duration: 140 * time.Millisecond, Bounce: 0.05, Precision: 0.001},
			})

			ui.Effect(func() {
				_ = s.pal()
				_ = dragging.Get()
				_ = hovered.Get()
				_ = sl.Focused()
				_ = animFrac.Get()
				sl.Repaint()
			})

			sl.Draw(func(pt *ui.Painter, r ui.Rect) {
				p := s.palPeek()
				drag := dragging.Peek()
				hov := hovered.Peek() || drag || ui.Untrack(sl.Focused)
				frac := clampF32(animFrac.Peek(), 0, 1)
				thumbScale := float32(1)
				if drag {
					thumbScale = 1.12
				} else if hov {
					thumbScale = 1.06
				}

				trackX := r.X + padSliderX
				trackW := max(r.W-padSliderX*2, 1)
				trackH := float32(5)
				trackY := r.Y + (r.H-trackH)*0.5

				trackBg := p.BorderStrong.Alpha(0.50)
				if p.Dark {
					trackBg = style.RGBA(255, 255, 255, 0.14)
				}
				pt.Fill(ui.Rect{X: trackX, Y: trackY, W: trackW, H: trackH}, trackBg, trackH*0.5)

				// Calibrated default (60%) detent tick mark.
				defX := trackX + trackW*defaultGlassLevel
				tickCol := p.TextSubtle.Alpha(0.55)
				pt.Fill(ui.Rect{X: defX - 0.75, Y: trackY - 2.5, W: 1.5, H: trackH + 5}, tickCol, 0.75)

				// Active filled portion in theme accent.
				fillW := trackW * frac
				if fillW > 1 {
					fillCol := p.Accent
					if p.AccentFill.A > 0 {
						fillCol = p.AccentFill
					}
					pt.Fill(ui.Rect{X: trackX, Y: trackY, W: fillW, H: trackH}, fillCol, trackH*0.5)
				}

				// Tactile circular thumb.
				thumbD := float32(14) * thumbScale
				cx := trackX + fillW
				cy := r.Y + r.H*0.5
				thumbR := ui.Rect{X: cx - thumbD*0.5, Y: cy - thumbD*0.5, W: thumbD, H: thumbD}
				shadowCol := style.RGBA(15, 23, 42, 0.18)
				if p.Dark {
					shadowCol = style.RGBA(0, 0, 0, 0.45)
				}
				pt.Fill(ui.Rect{X: thumbR.X, Y: thumbR.Y + 1, W: thumbR.W, H: thumbR.H}, shadowCol, thumbD*0.5)
				thumbFill := style.Hex("#FFFFFF")
				if p.Dark {
					thumbFill = style.Hex("#F3F6FA")
				}
				pt.Fill(thumbR, thumbFill, thumbD*0.5)
				ringCol := p.Accent.Alpha(0.45)
				if hov {
					ringCol = p.Accent.Alpha(0.85)
				}
				pt.Border(thumbR, ringCol, 1.25, thumbD*0.5)
			})

			// Right-aligned tabular percentage readout (never truncates "100%").
			ui.Textf("%d%%", rx.glassTransparency).Style(
				style.FontSize(12.5), style.FontWeight(600),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.FontFeatures("tnum"), style.MinWidth(40), style.TextAlign(style.End),
				style.SingleLine(true), style.NoShrink(true),
			)

			// Stable-width reset button (interactive whenever value != default 60%).
			isDefault := func() bool { return rx.glassTransparency.Get() == defaultGlassTransparency }
			resetBtn := ui.ButtonBase().Key("glass-transparency-reset").
				Label(s.trSig("Reset glass transparency")).
				Disabled(isDefault).
				Style(
					style.Width(24), style.Height(24), style.Radius(radiusControl),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						if isDefault() {
							return style.Of(
								style.Opacity(0.32),
								style.Cursor(style.CursorDefault),
								p.TransitionAttr,
							)
						}
						return style.Of(
							style.Cursor(style.CursorPointer),
							style.Background(p.Surface),
							style.BorderWidth(1),
							style.BorderColor(p.BorderSubtle),
							style.Hover(
								style.Background(p.SurfaceHover),
								style.BorderColor(p.BorderStrong),
							),
							p.TransitionAttr,
						)
					}),
				)
			resetBtn.Children(func() {
				ui.Icon(kubai.RotateCcw()).Style(
					style.FontSize(12),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
				)
			}).OnClick(func() {
				s.setGlassTransparencyPref(defaultGlassTransparency)
				s.glassSliderVal = float64(defaultGlassTransparency)
				sliderSig.Set(float64(defaultGlassTransparency))
				s.pushPrefSavedToast(s.tr("Glass transparency"), fmt.Sprintf("%d%%", defaultGlassTransparency))
			})
		})
	}

	renderCopy := func() {
		ui.Text(s.trSig("Glass transparency")).Style(
			style.FontSize(13.5), style.FontWeight(560),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
		)
		ui.Text(s.trSig("Adjust translucency of frosted panels, main canvas, docks, popovers, and wallpaper reveal (0% solid, 60% default).")).
			Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
		ui.Show(sysOpaque, func() {
			ui.Text(s.trSig("System Reduce Transparency is active and currently overrides glass effects.")).
				Style(style.FontSize(11.5), style.LineHeight(1.4), style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })))
		})
	}

	ui.Column().Style(style.Width(style.Fill)).Children(func() {
		ui.Show(isNarrow, func() {
			ui.Column().Style(style.Width(style.Fill), padAttr, style.Gap(10)).Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(3)).Children(renderCopy)
				renderControls()
			})
		}, func() {
			ui.Row().Style(style.Width(style.Fill), padAttr, style.Gap(18), style.Align(style.Center)).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(renderCopy)
				renderControls()
			})
		})
		ui.Box().Style(
			style.Width(style.Fill), style.Height(1),
			style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
		)
	})
}

type fontPickerRowKind int

const (
	fontRowSystem fontPickerRowKind = iota
	fontRowSection
	fontRowOption
)

type fontPickerRow struct {
	kind  fontPickerRowKind
	title string
	opt   fontPickerOption
}

func (s *desktop) settingsTypographySection(_ func() bool) {
	rx := s.rxInit()
	hasAnyCustom := func() bool {
		return normalizeFontPref(rx.uiFont.Get()) != "" ||
			normalizeFontPref(rx.codeFont.Get()) != "" ||
			normalizeChatFontSize(rx.chatFontSize.Get()) != defaultChatFontSize
	}

	s.settingsFlatGroupReactive(s.trSig("Typography"), func() {
		s.settingsFlatRowReactive(
			s.trSig("Interface font"),
			s.trSig("Used for chat messages, headings, and interface controls. Defaults to the system font."),
			func() bool { return true },
			func() {
				s.settingsFontPickerControl(s.palPeek(), interfaceFontPicker)
			},
		)

		s.settingsFlatRowReactive(
			s.trSig("Code font"),
			s.trSig("Used for code blocks, inline code, terminal, editor, and file paths. Defaults to system monospace."),
			func() bool { return true },
			func() {
				s.settingsFontPickerControl(s.palPeek(), codeFontPicker)
			},
		)

		s.settingsFlatRowReactive(
			s.trSig("Message font size"),
			s.trSig("Adjust reading size for chat messages and composer (default 14px)."),
			func() bool { return true },
			func() {
				labels := []string{"13px", "14px", "15px", "16px"}
				settingsGlassSegmented(
					s.pal,
					"chat-font-size-seg",
					labels,
					func() int {
						curSize := normalizeChatFontSize(rx.chatFontSize.Get())
						for i, preset := range chatFontSizePresets {
							if preset == curSize {
								return i
							}
						}
						return 1
					},
					func(szIdx int) {
						if szIdx < 0 || szIdx >= len(chatFontSizePresets) {
							return
						}
						picked := chatFontSizePresets[szIdx]
						if picked == defaultChatFontSize {
							s.setChatFontSizePref(0)
						} else {
							s.setChatFontSizePref(picked)
						}
						s.pushPrefSavedToast(s.tr("Message font size"), labels[szIdx])
					},
				)
			},
		)

		// Inline live typography specimen preview
		ui.Column().Style(style.Width(style.Fill), style.Padding(12, 16), style.Gap(8)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
				ui.Text(s.trSig("Font preview")).Style(
					style.FontSize(11.5), style.FontWeight(600),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
				ui.Spacer()
				ui.Show(hasAnyCustom, func() {
					resetAll := ui.ButtonBase().Key("fonts-reset-all").Label(s.trSig("Reset to system defaults")).Style(
						style.Height(24), style.Padding(0, 9), style.Gap(4), style.Radius(radiusControl),
						style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.Background(settingsGlassControlBg(p, false)),
								style.BorderColor(settingsGlassCardBorder(p)),
								style.Hover(
									style.Background(settingsGlassControlBg(p, true)),
									style.BorderColor(p.BorderStrong),
								),
								p.TransitionAttr,
							)
						}),
					)
					resetAll.Children(func() {
						ui.Icon(kubai.RotateCcw()).Style(
							style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.NoShrink(true),
						)
						ui.Text(s.trSig("Reset to system defaults")).Style(
							style.FontSize(11), style.FontWeight(520),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true),
						)
					}).OnClick(func() {
						s.setUIFontPref("")
						s.setCodeFontPref("")
						s.setChatFontSizePref(0)
						s.pushPrefSavedToast(s.tr("Typography"), s.tr("System default"))
					})
				})
			})

			proseSample := func() string {
				_ = rx.language.Get()
				if s.isZH() {
					return "默认使用系统原生字体，中英文混排、标点与 123456 数字清晰自然。"
				}
				return "Native system typography keeps headings, prose, and 123456 figures crisp."
			}
			codeSample := `func resolveFont(name string) string { return "0O1l != =>" }`

			ui.Column().Style(
				style.Width(style.Fill), style.Padding(11, 13), style.Gap(6), style.Radius(radiusCard),
				style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })),
				style.BorderWidth(1),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			).Children(func() {
				ui.Text(proseSample).Style(
					style.Font(func() string { return s.pal().UIFont }),
					style.FontFeatures("tnum"),
					style.FontSize(func() float32 { return s.pal().ChatFontSize }),
					style.LineHeight(1.58),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
				ui.Text(codeSample).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(func() float32 { return max(11.5, s.pal().ChatFontSize-1.5) }),
					style.LineHeight(1.48),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true), style.Ellipsis("…"),
				)
			})
		})
	})
}

type fontPickerTarget int

const (
	interfaceFontPicker fontPickerTarget = iota
	codeFontPicker
	terminalFontPicker
)

func (s *desktop) settingsFontPickerControl(_ palette, target fontPickerTarget) {
	rx := s.rxInit()
	codeOnly := target != interfaceFontPicker

	var (
		settingLabel func() string
		readPref     func() string
		writePref    func(string)
		openSig      *ui.Signal[bool]
		otherOpenSig *ui.Signal[bool]
		querySig     *ui.Signal[string]
		openField    *bool
		otherField   *bool
		queryField   *string
		scrollState  *ui.ScrollState
		keyPrefix    string
		sysLabel     func() string
		sysSub       func() string
		searchPh     func() string
	)

	if codeOnly {
		settingLabel = s.trSig("Code font")
		readPref = func() string { return normalizeFontPref(rx.codeFont.Get()) }
		writePref = s.setCodeFontPref
		openSig = rx.settingsCodeFontPopOpen
		otherOpenSig = rx.settingsUIFontPopOpen
		querySig = rx.settingsCodeFontQuery
		openField = &s.settingsCodeFontPopOpen
		otherField = &s.settingsUIFontPopOpen
		queryField = &s.settingsCodeFontQuery
		if s.settingsCodeFontScroll == nil {
			s.settingsCodeFontScroll = ui.NewScrollState()
		}
		scrollState = s.settingsCodeFontScroll
		keyPrefix = "settings-code-font"
		sysLabel = s.trSig("System monospace")
		sysSub = func() string {
			_ = rx.language.Get()
			return systemCodeFontSubtitle(s.isZH())
		}
		searchPh = s.trSig("Search monospace fonts…")
		if target == terminalFontPicker {
			settingLabel = s.trPairSig("Terminal font", "终端字体")
			readPref = func() string {
				_ = rx.prefsRev.Get()
				return normalizeFontPref(s.prefs.TerminalAppearance.FontFamily)
			}
			writePref = func(v string) {
				s.prefs.TerminalAppearance.FontFamily = v
				s.bumpPrefs()
				s.persistLayout()
			}
			keyPrefix = "settings-terminal-font"
			sysLabel = s.trPairSig("Use code font", "跟随代码字体")
			sysSub = func() string {
				_ = rx.language.Get()
				if name := normalizeFontPref(rx.codeFont.Get()); name != "" {
					return name
				}
				return systemCodeFontSubtitle(s.isZH())
			}
		}
	} else {
		settingLabel = s.trSig("Interface font")
		readPref = func() string { return normalizeFontPref(rx.uiFont.Get()) }
		writePref = s.setUIFontPref
		openSig = rx.settingsUIFontPopOpen
		otherOpenSig = rx.settingsCodeFontPopOpen
		querySig = rx.settingsUIFontQuery
		openField = &s.settingsUIFontPopOpen
		otherField = &s.settingsCodeFontPopOpen
		queryField = &s.settingsUIFontQuery
		if s.settingsUIFontScroll == nil {
			s.settingsUIFontScroll = ui.NewScrollState()
		}
		scrollState = s.settingsUIFontScroll
		keyPrefix = "settings-ui-font"
		sysLabel = s.trSig("System default")
		sysSub = func() string {
			_ = rx.language.Get()
			return systemUIFontSubtitle(s.isZH())
		}
		searchPh = s.trSig("Search installed fonts…")
	}

	// Keep plain desktop fields in lockstep with reactive popover signals (for hasSettingsChildOverlay & tests).
	ui.Watch(openSig.Get, func(v, _ bool) {
		*openField = v
	})
	ui.Watch(querySig.Get, func(q, _ string) {
		*queryField = q
	})

	triggerLabel := func() string {
		if cur := readPref(); cur != "" {
			return cur
		}
		return sysLabel()
	}
	triggerFont := func() string {
		p := s.pal()
		cur := readPref()
		if cur != "" && target == terminalFontPicker {
			return resolveCodeFontStack(cur)
		}
		if codeOnly {
			return p.CodeFont
		}
		return p.UIFont
	}

	ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.Show(func() bool { return readPref() != "" }, func() {
			resetBtn := ui.ButtonBase().Key(keyPrefix+"-reset").Label(s.trSig("Reset to system default")).Style(
				style.Width(26), style.Height(26), style.Radius(radiusControl),
				style.Align(style.Center), style.Justify(style.Center),
				style.NoShrink(true), style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.Background(settingsGlassControlBg(p, false)),
						style.BorderColor(settingsGlassCardBorder(p)),
						style.Hover(
							style.Background(settingsGlassControlBg(p, true)),
							style.BorderColor(p.BorderStrong),
						),
						p.TransitionAttr,
					)
				}),
			)
			resetBtn.Children(func() {
				ui.Icon(kubai.RotateCcw()).Style(
					style.FontSize(11.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
				)
			}).OnClick(func() {
				writePref("")
				*openField = false
				openSig.Set(false)
				s.pushPrefSavedToast(ui.Untrack(settingLabel), ui.Untrack(sysLabel))
			})
		})

		trigger := ui.ButtonBase().Key(keyPrefix+"-trigger").Label(triggerLabel).Style(
			style.Height(30), style.Padding(0, 10, 0, 11), style.Gap(7), style.Radius(radiusControl),
			style.Align(style.Center), style.Cursor(style.CursorPointer),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				isOpen := openSig.Get()
				var sh style.Attr
				if !glassIsSolid(p.GlassLevel) {
					sh = style.Shadow(style.BoxShadow{Y: 1, Blur: 4, Color: settingsGlassCardShadow(p)})
				}
				if isOpen {
					return style.Of(
						style.Background(settingsGlassControlBg(p, true)),
						style.BorderColor(p.BorderStrong),
						sh,
						p.TransitionAttr,
					)
				}
				return style.Of(
					style.Background(settingsGlassControlBg(p, false)),
					style.BorderColor(settingsGlassCardBorder(p)),
					style.Hover(
						style.Background(settingsGlassControlBg(p, true)),
						style.BorderColor(p.BorderStrong),
					),
					sh,
					p.TransitionAttr,
				)
			}),
		)
		trigger.Children(func() {
			ui.Text(triggerLabel).Style(
				style.Font(triggerFont), style.FontSize(12.5), style.FontWeight(540),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(176),
			)
			ui.Icon(kubai.ChevronDown()).Style(
				style.FontSize(13),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
				style.NoShrink(true),
			)
		}).OnClick(func() {
			next := !openSig.Peek()
			*openField = next
			openSig.Set(next)
			if next {
				*otherField = false
				otherOpenSig.Set(false)
				*queryField = ""
				querySig.Set("")
			}
		})

		ui.PopoverBase(trigger, openSig, func(panel ui.Element) {
			panel.Key(keyPrefix+"-pop").Style(
				style.Width(320), style.Radius(radiusShell), style.BorderWidth(1),
				style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{Y: 14, Blur: 34, Color: liquidGlassShadow(p)}),
						style.TextColor(p.Text),
						motion.Popup(),
					)
				}),
			).MaterialFunc(func() ui.Material {
				return liquidDropdownMaterial(s.pal(), false)
			})

			// Enumerate installed OS + bundled fonts lazily only when popover opens.
			fams := installedFontFamilies()
			rowsMemo := ui.NewMemoFunc(func() []fontPickerRow {
				_ = rx.language.Get()
				q := querySig.Get()
				rec, others := buildFontPickerOptions(fams, codeOnly, q)
				qLow := strings.ToLower(strings.TrimSpace(q))
				sl := sysLabel()
				ss := sysSub()
				rows := make([]fontPickerRow, 0, 3+len(rec)+len(others))
				showSystem := qLow == "" ||
					strings.Contains(strings.ToLower(sl+" "+ss+" system default 跟随系统 默认"), qLow)
				if showSystem {
					rows = append(rows, fontPickerRow{kind: fontRowSystem})
				}
				if len(rec) > 0 {
					hdr := s.tr("Recommended fonts")
					if codeOnly {
						hdr = s.tr("Recommended monospace")
					}
					rows = append(rows, fontPickerRow{kind: fontRowSection, title: hdr})
					for _, opt := range rec {
						rows = append(rows, fontPickerRow{kind: fontRowOption, opt: opt})
					}
				}
				if len(others) > 0 {
					hdr := s.tr("Installed system fonts")
					if codeOnly {
						hdr = s.tr("All monospace fonts")
					}
					rows = append(rows, fontPickerRow{kind: fontRowSection, title: hdr})
					for _, opt := range others {
						rows = append(rows, fontPickerRow{kind: fontRowOption, opt: opt})
					}
				}
				return rows
			}, nil)

			panel.Children(func() {
				ui.Column().Style(style.Width(style.Fill)).Children(func() {
					// Search input bar
					ui.Row().Style(
						style.Width(style.Fill), style.Height(36), style.Padding(0, 10), style.Gap(7),
						style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					).Children(func() {
						ui.Icon(kubai.Search()).Style(
							style.FontSize(13),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
							style.NoShrink(true),
						)
						in := glassTextInput(s.pal, querySig)
						in.Placeholder(searchPh).Key(keyPrefix+"-search").Label(searchPh).FocusRing(false).Style(
							style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.Grow(1), style.MinWidth(0), style.FontSize(12.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						ui.Show(func() bool { return strings.TrimSpace(querySig.Get()) != "" }, func() {
							clr := ui.ButtonBase().Key(keyPrefix+"-clear").Label(s.trSig("Clear")).Style(
								style.Width(20), style.Height(20), style.Radius(10),
								style.Align(style.Center), style.Justify(style.Center),
								style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									return style.Hover(style.Background(s.pal().SurfaceHover))
								}),
							)
							clr.Children(func() {
								ui.Icon(kubai.X()).Style(
									style.FontSize(11),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								)
							}).OnClick(func() {
								*queryField = ""
								querySig.Set("")
							})
						})
					})

					ui.Show(func() bool { return len(rowsMemo.Get()) == 0 }, func() {
						ui.Row().Style(style.Width(style.Fill), style.Padding(20, 12), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
							ui.Text(s.trSig("No matching fonts.")).Style(
								style.FontSize(12.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
						})
					}, func() {
						listH := func() float32 {
							var estH float32 = 10
							for _, rw := range rowsMemo.Get() {
								switch rw.kind {
								case fontRowSystem:
									estH += 46
								case fontRowSection:
									estH += 26
								default:
									estH += 34
								}
							}
							return min(max(estH, 80), 300)
						}
						rowKey := func(rw fontPickerRow) string {
							switch rw.kind {
							case fontRowSystem:
								return "sys"
							case fontRowSection:
								return "sec:" + rw.title
							default:
								return "opt:" + rw.opt.Name
							}
						}
						ui.List(rowsMemo.Get, rowKey, func(rw fontPickerRow, _ ui.ListRow) {
							switch rw.kind {
							case fontRowSystem:
								sel := func() bool { return readPref() == "" }
								ui.Box().Style(style.Width(style.Fill), style.Padding(4, 5, 2, 5)).Children(func() {
									row := ui.ButtonBase().Key(keyPrefix+"-opt-system").Label(sysLabel).Style(
										style.Width(style.Fill), style.Padding(7, 9), style.Gap(8),
										style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start),
										style.Cursor(style.CursorPointer),
									)
									styleGlassOptionRow(row, s.pal, sel)
									row.Children(func() {
										ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1.5)).Children(func() {
											ui.Text(sysLabel).Style(
												style.FontSize(12.5), style.FontWeight(520),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
												style.SingleLine(true),
											)
											ui.Text(sysSub).Style(
												style.FontSize(11),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true), style.Ellipsis("…"),
											)
										})
										ui.Show(sel, func() {
											ui.Icon(kubai.Check()).Style(
												style.FontSize(13.5),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
												style.NoShrink(true),
											)
										})
									}).OnClick(func() {
										writePref("")
										*openField = false
										openSig.Set(false)
										s.pushPrefSavedToast(ui.Untrack(settingLabel), ui.Untrack(sysLabel))
									})
								})

							case fontRowSection:
								ui.Row().Style(style.Width(style.Fill), style.Padding(8, 12, 3, 12), style.Align(style.Center)).Children(func() {
									ui.Text(rw.title).Style(
										style.FontSize(10.5), style.FontWeight(620),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})

							case fontRowOption:
								opt := rw.opt
								sel := func() bool { return strings.EqualFold(readPref(), opt.Name) }
								rowFont := resolveUIFontStack(opt.Name)
								sample := "Aa 汉"
								if codeOnly {
									rowFont = resolveCodeFontStack(opt.Name)
									sample = "0O1l"
								}
								ui.Box().Style(style.Width(style.Fill), style.Padding(1, 5)).Children(func() {
									row := ui.ButtonBase().Key(keyPrefix+"-opt-"+opt.Name).Label(opt.Name).Style(
										style.Width(style.Fill), style.Height(32), style.Padding(0, 9), style.Gap(8),
										style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start),
										style.Cursor(style.CursorPointer),
									)
									styleGlassOptionRow(row, s.pal, sel)
									row.Children(func() {
										ui.Text(opt.Name).Style(
											style.FontSize(12.5), style.FontWeight(480),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.Font(rowFont), style.SingleLine(true), style.Ellipsis("…"),
											style.Grow(1), style.MinWidth(0),
										)
										if opt.Bundled {
											ui.Text(s.trSig("Bundled")).Style(
												style.FontSize(10), style.FontWeight(540),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
												style.Padding(1, 5), style.Radius(4),
												style.Background(s.palColor(func(p palette) style.Color { return p.AccentSurface })),
												style.SingleLine(true), style.NoShrink(true),
											)
										}
										ui.Text(sample).Style(
											style.Font(rowFont), style.FontSize(11),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.SingleLine(true), style.NoShrink(true),
										)
										ui.Show(sel, func() {
											ui.Icon(kubai.Check()).Style(
												style.FontSize(13.5),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
												style.NoShrink(true),
											)
										})
									}).OnClick(func() {
										writePref(opt.Name)
										*openField = false
										openSig.Set(false)
										s.pushPrefSavedToast(ui.Untrack(settingLabel), opt.Name)
									})
								})
							}
						}).Key(keyPrefix+"-list").TrackScroll(scrollState).Style(
							style.Height(listH), style.Width(style.Fill), style.Padding(0, 8, 0, 0),
						).ScrollbarInsets(style.Pad(4, 0, 4, 0))
					})
				})
			})
		}, ui.Placement{Side: ui.SideBottom, Align: style.End, Offset: 6})
	})
}

func (s *desktop) pushPrefSavedToast(settingName, value string) {
	if s.isZH() {
		if value != "" {
			s.pushSaveToast(fmt.Sprintf("已更新%s：%s", settingName, value))
		} else {
			s.pushSaveToast(fmt.Sprintf("已更新%s", settingName))
		}
		return
	}
	if value != "" {
		s.pushSaveToast(fmt.Sprintf("%s updated: %s", settingName, value))
	} else {
		s.pushSaveToast(fmt.Sprintf("%s updated", settingName))
	}
}

func renderMiniWindow(pal func() palette) {
	w := ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill)).Cache()
	ui.Effect(func() {
		_ = pal()
		w.Repaint()
	})
	w.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawThemeBackdropRounded(pt, r, ui.Untrack(pal), 0)
	})
	w.Children(func() {
		// Mini sidebar
		ui.Column().Style(
			style.Width(38), style.Height(style.Fill), style.Padding(8, 5), style.Gap(5),
			style.BorderWidth(0, 1, 0, 0),
			style.Background(func() style.Color {
				pp := pal()
				if pp.hasWallpaper() && !glassIsSolid(pp.GlassLevel) {
					return pp.Sidebar.Alpha(scaleGlassTint(0.68, pp.GlassLevel))
				}
				return pp.Sidebar
			}),
			style.BorderColor(func() style.Color { return pal().SidebarBorder }),
		).Children(func() {
			ui.Row().Style(style.Gap(3)).Children(func() {
				ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextSubtle.Alpha(0.45) }))
				ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextSubtle.Alpha(0.35) }))
			})
			ui.Box().Style(style.Width(style.Fill), style.Height(5), style.Radius(2.5), style.Background(func() style.Color { return pal().Accent.Alpha(0.65) }))
			ui.Box().Style(style.Width(style.Fill), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().Border }))
			ui.Box().Style(style.Width(14), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().BorderSubtle }))
		})
		// Mini chat area
		ui.Column().Style(style.Grow(1), style.Height(style.Fill), style.Padding(9, 8), style.Gap(6)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
				ui.Box().Style(style.Width(36), style.Height(8), style.Radius(4), style.Background(func() style.Color { return pal().MessageSurface }))
			})
			ui.Box().Style(style.Width(style.Fill), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextMuted.Alpha(0.28) }))
			ui.Box().Style(style.Width(46), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextMuted.Alpha(0.18) }))
			ui.Spacer()
			ui.Row().Style(
				style.Width(style.Fill), style.Height(14), style.Radius(5),
				style.Background(func() style.Color { return pal().SurfaceRaised }),
				style.BorderWidth(1),
				style.BorderColor(func() style.Color { return pal().Border }),
				style.Padding(0, 4), style.Align(style.Center), style.Justify(style.End),
			).Children(func() {
				ui.Box().Style(style.Width(7), style.Height(7), style.Radius(3.5), style.Background(func() style.Color { return pal().Accent }))
			})
		})
	})
}

func renderMiniWindowLeftHalf(pal func() palette) {
	w := ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill)).Cache()
	ui.Effect(func() {
		_ = pal()
		w.Repaint()
	})
	w.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawThemeBackdropRounded(pt, r, ui.Untrack(pal), 0)
	})
	w.Children(func() {
		ui.Column().Style(
			style.Width(34), style.Height(style.Fill), style.Padding(8, 5), style.Gap(5),
			style.BorderWidth(0, 1, 0, 0),
			style.Background(func() style.Color {
				pp := pal()
				if pp.hasWallpaper() && !glassIsSolid(pp.GlassLevel) {
					return pp.Sidebar.Alpha(scaleGlassTint(0.68, pp.GlassLevel))
				}
				return pp.Sidebar
			}),
			style.BorderColor(func() style.Color { return pal().SidebarBorder }),
		).Children(func() {
			ui.Row().Style(style.Gap(3)).Children(func() {
				ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextSubtle.Alpha(0.45) }))
				ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextSubtle.Alpha(0.35) }))
			})
			ui.Box().Style(style.Width(style.Fill), style.Height(5), style.Radius(2.5), style.Background(func() style.Color { return pal().Accent.Alpha(0.65) }))
			ui.Box().Style(style.Width(style.Fill), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().Border }))
			ui.Box().Style(style.Width(12), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().BorderSubtle }))
		})
		ui.Column().Style(style.Grow(1), style.Height(style.Fill), style.Padding(21, 0, 9, 7), style.Gap(6)).Children(func() {
			ui.Box().Style(style.Width(style.Fill), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextMuted.Alpha(0.28) }))
			ui.Box().Style(style.Width(24), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextMuted.Alpha(0.18) }))
			ui.Spacer()
			ui.Box().Style(
				style.Width(style.Fill), style.Height(14), style.Radius(4),
				style.Background(func() style.Color { return pal().SurfaceRaised }),
				style.BorderColor(func() style.Color { return pal().Border }),
				style.BorderWidth(1, 0, 1, 1),
			)
		})
	})
}

func renderMiniWindowRightHalf(pal func() palette) {
	w := ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(9, 8, 9, 0), style.Gap(6)).Cache()
	ui.Effect(func() {
		_ = pal()
		w.Repaint()
	})
	w.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawThemeBackdropRounded(pt, r, ui.Untrack(pal), 0)
	})
	w.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
			ui.Box().Style(style.Width(36), style.Height(8), style.Radius(4), style.Background(func() style.Color { return pal().MessageSurface }))
		})
		ui.Box().Style(style.Width(42), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextMuted.Alpha(0.28) }))
		ui.Box().Style(style.Width(28), style.Height(4), style.Radius(2), style.Background(func() style.Color { return pal().TextMuted.Alpha(0.18) }))
		ui.Spacer()
		ui.Row().Style(
			style.Width(style.Fill), style.Height(14), style.Radius(4),
			style.Background(func() style.Color { return pal().SurfaceRaised }),
			style.BorderColor(func() style.Color { return pal().Border }),
			style.Padding(0, 4), style.Align(style.Center), style.Justify(style.End),
			style.BorderWidth(1, 1, 1, 0),
		).Children(func() {
			ui.Box().Style(style.Width(7), style.Height(7), style.Radius(3.5), style.Background(func() style.Color { return pal().Accent }))
		})
	})
}
