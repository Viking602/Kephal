package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// Tab 0: General & Appearance (miniature window previews + flat theme swatches + flat hairline rows)
func (s *desktop) settingsAppearancePage(c *ui.Context, p palette, narrow bool) {
	s.settingsPageHeader(c, p, s.tr("General & Appearance"),
		s.tr("Customize visual theme presets, light or dark mode, fonts, language, and default workspace behavior."), nil)

	activeThemeID := s.prefs.Theme
	if !isValidThemePreset(activeThemeID) {
		activeThemeID = "spring-missive"
	}

	// Appearance Mode: 3 Cindy-style miniature window previews directly on canvas
	ui.Column(c).FillWidth().Gap(10).Children(func() {
		ui.Text(c, s.tr("Appearance")).FontSize(12).FontWeight(600).TextColor(p.TextSubtle)
		modes := []struct {
			id    string
			label string
		}{
			{"system", s.tr("System")},
			{"light", s.tr("Light")},
			{"dark", s.tr("Dark")},
		}
		lightPal := resolvePalette(activeThemeID, false, ui.Preferences{})
		darkPal := resolvePalette(activeThemeID, true, ui.Preferences{})
		lightPal.GlassLevel, darkPal.GlassLevel = p.GlassLevel, p.GlassLevel
		lightPal.Wallpaper, darkPal.Wallpaper = p.Wallpaper, p.Wallpaper
		lightPal.WallpaperFit, darkPal.WallpaperFit = p.WallpaperFit, p.WallpaperFit
		lightPal.WallpaperBlur, darkPal.WallpaperBlur = p.WallpaperBlur, p.WallpaperBlur
		lightPal.WallpaperTextClarity, darkPal.WallpaperTextClarity = p.WallpaperTextClarity, p.WallpaperTextClarity

		row := ui.Row(c).FillWidth().Gap(14)
		if narrow {
			row.Wrap()
		}
		row.Children(func() {
			for _, item := range modes {
				m := item
				selected := s.prefs.Appearance == m.id || (s.prefs.Appearance == "" && m.id == "system")
				tile := ui.ButtonBase(c.Key("appearance-tile-" + m.id)).Label(m.label).
					Column().AlignItems(ui.Center).Gap(7).Cursor(ui.CursorPointer).Transition(p.Transition)
				if narrow {
					tile.Width(132)
				} else {
					tile.Width(152)
				}
				tile.Children(func() {
					frame := ui.Row(c).FillWidth().Height(84).Radius(radiusControl).Clip()
					if selected {
						if p.Mono {
							if p.Dark {
								frame.Border(1.5, ui.RGBA(255, 255, 255, 0.55)).Shadow(0, 4, 16, 0, ui.RGBA(0, 0, 0, 0.45))
							} else {
								frame.Border(1.5, ui.RGBA(28, 32, 40, 0.58)).Shadow(0, 5, 16, 0, ui.RGBA(18, 24, 34, 0.14))
							}
						} else if p.Nebula {
							if p.Dark {
								frame.Border(1.5, p.Accent.Alpha(0.82)).Shadow(0, 4, 16, 0, ui.RGBA(0, 0, 0, 0.42))
							} else {
								frame.Border(1.5, p.Accent.Alpha(0.78)).Shadow(0, 5, 16, 0, p.Accent.Alpha(0.16))
							}
						} else {
							frame.Border(2, p.Accent)
						}
					} else if tile.Hovered() {
						frame.Border(1, p.BorderStrong)
					} else {
						frame.Border(1, p.Border)
					}
					frame.Children(func() {
						switch m.id {
						case "light":
							renderMiniWindow(c, lightPal)
						case "dark":
							renderMiniWindow(c, darkPal)
						default:
							// System: single unified split window — Light left half (sidebar + chat start) | Dark right half (chat + send dot)
							ui.Row(c).Grow(1).Basis(0).FillHeight().Clip().BorderWidth(0, 1, 0, 0).BorderColor(p.Border).Children(func() {
								renderMiniWindowLeftHalf(c, lightPal)
							})
							ui.Row(c).Grow(1).Basis(0).FillHeight().Clip().Children(func() {
								renderMiniWindowRightHalf(c, darkPal)
							})
						}
					})

					lblCol := p.TextMuted
					if selected {
						lblCol = p.Text
					}
					ui.Text(c, m.label).FontSize(12).FontWeight(500).TextColor(lblCol).SingleLine()
				}).OnClick(func() {
					if s.prefs.Appearance != m.id {
						s.prefs.Appearance = m.id
						s.pushPrefSavedToast(s.tr("Appearance"), m.label)
					}
				})
			}
		})
	})

	// Color Theme: flat single-layer swatch strip directly on canvas (no nested cards)
	ui.Column(c).FillWidth().Gap(10).Children(func() {
		ui.Text(c, s.tr("Theme")).FontSize(12).FontWeight(600).TextColor(p.TextSubtle)
		row := ui.Row(c).FillWidth().Gap(8).Wrap()
		row.Children(func() {
			for _, preset := range themePresets {
				pr := preset
				active := activeThemeID == pr.ID
				pp := resolvePalette(pr.ID, p.Dark, ui.Preferences{})

				chip := ui.ButtonBase(c.Key("theme-"+pr.ID)).Label(pr.Name).
					Height(36).Padding(0, 12).Gap(7).Radius(radiusControl).AlignItems(ui.Center).
					Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				switch {
				case active && p.Nebula:
					chip.Border(1, ui.Transparent).Draw(func(pt *ui.Painter, r ui.Rect) {
						paintLiquidActivePill(pt, r, radiusControl, p, 1)
					})
				case active:
					chip.Background(p.AccentSurface).Border(1.5, p.Accent)
				case chip.Hovered():
					chip.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
				default:
					chip.Background(settingsGlassTint(p, 0.58, 0.52)).Border(1, p.BorderSubtle)
				}
				chip.Children(func() {
					// Split dual-tone swatch dot (canvas tone + accent tone)
					ui.Row(c).Size(14, 14).Radius(7).Clip().Border(1, pp.BorderStrong).Shrink(0).Children(func() {
						ui.Box(c).Grow(1).FillHeight().Background(pp.Sidebar)
						ui.Box(c).Grow(1).FillHeight().Background(ui.Hex(pr.Swatch))
					})
					ui.Text(c, pr.Name).FontSize(12.5).FontWeight(500).TextColor(p.Text).SingleLine()
				}).OnClick(func() {
					if s.prefs.Theme != pr.ID {
						s.prefs.Theme = pr.ID
						s.pushPrefSavedToast(s.tr("Theme"), pr.Name)
					}
				})
			}
		})
	})

	// Interface section (flat hairline rows)
	s.settingsFlatGroup(c, p, s.tr("Interface"), func() {
		s.settingsFlatRow(c, p, s.tr("Language"), s.tr("Display language for the workbench and preferred language for websites."), true, func() {
			langs := []string{"zh-Hans", "en"}
			langIdx := 0
			if s.prefs.Language == "en" {
				langIdx = 1
			}
			seg := action.Segmented(c.Key("language-seg"), &langIdx, []string{"简体中文", "English"}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() {
				s.prefs.Language = langs[langIdx]
				if s.win != nil {
					mygo.App.SetLocale(s.prefs.Language)
				}
				lbl := "简体中文"
				if langs[langIdx] == "en" {
					lbl = "English"
				}
				s.pushPrefSavedToast(s.tr("Language"), lbl)
			}
		})

		s.settingsGlassTransparencyRow(c, p, narrow)

		s.settingsFlatRow(c, p, s.tr("Reduce motion"), s.tr("Disable shimmer, animated status icons, and spring animations (follows system Reduce Motion)."), false, func() {
			nebulaToggleSwitch(c, p, "reduce-motion-switch", s.tr("Reduce motion"), s.prefs.ReduceMotion, false, func(next bool) {
				s.prefs.ReduceMotion = next
				stateLbl := s.tr("Off")
				if next {
					stateLbl = s.tr("On")
				}
				s.pushPrefSavedToast(s.tr("Reduce motion"), stateLbl)
			})
		})
	})

	// Wallpaper & frosted glass reveal section
	s.settingsWallpaperSection(c, p, narrow)

	// Typography & Fonts section (system-first, ChatGPT desktop client parity)
	s.settingsTypographySection(c, p, narrow)

	// Session title generation section (flat hairline rows)
	s.settingsFlatGroup(c, p, s.tr("Session title generation"), func() {
		tg := domain.NormalizeTitleGeneratorConfig(s.runtimeSettings.TitleGenerator)
		autoEnabled := tg.IsEnabled()

		s.settingsFlatRow(c, p, s.tr("Auto-generate session title"),
			s.tr("Automatically summarize the first message into a concise session title."), true, func() {
				nebulaToggleSwitch(c, p, "auto-title-switch", s.tr("Auto-generate session title"), autoEnabled, false, func(next bool) {
					updated := tg
					updated.Disabled = !next
					s.saveTitleGeneratorSettings(updated)
				})
			})

		s.settingsFlatRow(c, p, s.tr("Title generation model"),
			s.tr("Choose which agent and model generate session titles. Defaults to a fast lightweight model."), false, func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					hasCustom := tg.Runtime != "" || tg.Model != ""
					if hasCustom {
						resetBtn := ui.ButtonBase(c.Key("title-model-reset")).Label(s.tr("Reset to auto selection")).
							Height(26).Padding(0, 9).Gap(4).Radius(13).AlignItems(ui.Center).
							Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition).
							Background(settingsGlassControlBg(p, false)).Border(1, settingsGlassCardBorder(p))
						if resetBtn.Hovered() {
							resetBtn.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
						}
						resetBtn.Children(func() {
							ui.Icon(c, kubai.RotateCcw()).FontSize(11).TextColor(p.TextMuted).Shrink(0)
							ui.Text(c, s.tr("Reset to auto selection")).FontSize(11).FontWeight(520).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							updated := tg
							updated.Runtime = ""
							updated.Model = ""
							s.saveTitleGeneratorSettings(updated)
						})
					}

					triggerLabel := ""
					if !hasCustom {
						triggerLabel = s.tr("Auto (fast model)")
					}
					s.composerModelPopover(c, p, composerPickerOpts{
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
							updated := tg
							updated.Runtime = rt
							updated.Model = model
							s.saveTitleGeneratorSettings(updated)
						},
					})
				})
			})
	})

	// Workspace defaults section (flat hairline rows)
	s.settingsFlatGroup(c, p, s.tr("Workspace defaults"), func() {
		s.settingsFlatRow(c, p, s.tr("Diff view layout"), s.tr("Choose unified inline diffs or side-by-side split diffs."), true, func() {
			diffIdx := 0
			if s.prefs.DiffSplit {
				diffIdx = 1
			}
			seg := action.Segmented(c.Key("diff-layout-seg"), &diffIdx, []string{
				s.tr("Unified diff"), s.tr("Split diff"),
			}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() {
				s.prefs.DiffSplit = diffIdx == 1
				lbl := s.tr("Unified diff")
				if s.prefs.DiffSplit {
					lbl = s.tr("Split diff")
				}
				s.pushPrefSavedToast(s.tr("Diff view layout"), lbl)
			}
		})

		s.settingsFlatRow(c, p, s.tr("Settled sessions section"), s.tr("Control whether the Settled group in the sidebar starts expanded or collapsed."), false, func() {
			colIdx := 0
			if s.prefs.SettledCollapsed {
				colIdx = 1
			}
			seg := action.Segmented(c.Key("settled-default-seg"), &colIdx, []string{
				s.tr("Expanded"), s.tr("Collapsed"),
			}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() {
				s.prefs.SettledCollapsed = colIdx == 1
				lbl := s.tr("Expanded")
				if s.prefs.SettledCollapsed {
					lbl = s.tr("Collapsed")
				}
				s.pushPrefSavedToast(s.tr("Settled sessions section"), lbl)
			}
		})
	})
}

func (s *desktop) settingsGlassTransparencyRow(c *ui.Context, p palette, narrow bool) {
	padY, padX := float32(15), float32(0)
	if p.Nebula {
		padY, padX = 13, 16
	}
	curPct := s.prefs.glassTransparency()
	sysOpaque := c.Preferences().ReduceTransparency
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	if !s.glassSliderDragging {
		s.glassSliderVal = float64(curPct)
	}

	renderControls := func() {
		ui.Row(c.Key("glass-transparency-controls")).AlignItems(ui.Center).Gap(10).Shrink(0).Children(func() {
			// Live miniature Liquid Glass optical preview swatch over a vibrant backdrop.
			preview := ui.Box(c.Key("glass-transparency-preview")).
				Size(68, 30).Radius(radiusControl).Clip().Border(1, p.Border).Shrink(0).Center()
			preview.Draw(func(pt *ui.Painter, r ui.Rect) {
				if p.hasWallpaper() && !pt.Preferences().ReduceTransparency && !glassIsSolid(p.GlassLevel) {
					drawThemeBackdropRounded(pt, r, p, radiusControl)
					return
				}
				if p.Mono {
					if p.Dark {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: ui.Hex("#1A1D24"), At: 0},
								{Color: ui.Hex("#2F3542"), At: 0.52},
								{Color: ui.Hex("#14171D"), At: 1},
							},
						}, radiusControl)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(228, 234, 242, 0.52), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(110, 198, 162, 0.36), 8)
					} else {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: ui.Hex("#D2D7E0"), At: 0},
								{Color: ui.Hex("#EFF2F7"), At: 0.50},
								{Color: ui.Hex("#C6CDD8"), At: 1},
							},
						}, radiusControl)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(28, 32, 40, 0.48), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(255, 255, 255, 0.92), 8)
					}
					return
				}
				if p.Spring {
					if p.Dark {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: ui.Hex("#132F34"), At: 0},
								{Color: ui.Hex("#1E4745"), At: 0.52},
								{Color: ui.Hex("#393424"), At: 1},
							},
						}, radiusControl)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(74, 212, 194, 0.58), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(224, 196, 134, 0.52), 8)
					} else {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: ui.Hex("#88DCCB"), At: 0},
								{Color: ui.Hex("#D9ECE3"), At: 0.50},
								{Color: ui.Hex("#EBD29E"), At: 1},
							},
						}, radiusControl)
						pt.Fill(ui.Rect{X: r.X + 7, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(32, 158, 144, 0.56), 8)
						pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(255, 240, 196, 0.85), 8)
					}
					return
				}
				if p.Dark {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 135,
						Stops: []ui.GradientStop{
							{Color: ui.Hex("#1E1A48"), At: 0},
							{Color: ui.Hex("#43247A"), At: 0.52},
							{Color: ui.Hex("#163E5C"), At: 1},
						},
					}, radiusControl)
					pt.Fill(ui.Rect{X: r.X + 8, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(167, 139, 250, 0.65), 8)
					pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(56, 189, 248, 0.58), 8)
				} else {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 135,
						Stops: []ui.GradientStop{
							{Color: ui.Hex("#B89DFB"), At: 0},
							{Color: ui.Hex("#D9D4F8"), At: 0.52},
							{Color: ui.Hex("#95D5FA"), At: 1},
						},
					}, radiusControl)
					pt.Fill(ui.Rect{X: r.X + 8, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(124, 58, 237, 0.48), 8)
					pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(96, 184, 255, 0.72), 8)
				}
			})
			preview.Children(func() {
				ui.Box(c.Key("glass-transparency-preview-chip")).
					Size(48, 19).Radius(radiusBadge).Center().Clip().
					Material(liquidPopoverMaterial(p, false)).
					Border(1, liquidGlassBorder(p)).
					Children(func() {
						ui.Text(c, "Aa").FontSize(10.5).FontWeight(650).TextColor(p.Text).SingleLine()
					})
			})

			// Smooth 0%..100% tactile slider with default 60% reference notch.
			sliderW := float32(156)
			if narrow {
				sliderW = 136
			}
			const padSliderX = float32(8)
			sl := ui.SliderBase(c.Key("glass-transparency-slider"), &s.glassSliderVal, 0, 100).
				Step(5).Width(sliderW).Height(26).PaddingX(padSliderX).
				Label(s.tr("Glass transparency")).FocusRing(false).Cursor(ui.CursorGrab)

			btn, isHeld := sl.PressedButton()
			dragging := isHeld && btn == 0
			hovered := sl.Hovered() || dragging || sl.Focused()
			if dragging {
				sl.Cursor(ui.CursorGrabbing)
			}
			wasDragging := s.glassSliderDragging
			if dragging || sl.Changed() || wasDragging {
				snapped := clampGlassTransparency(int(math.Round(s.glassSliderVal/5.0)) * 5)
				if !dragging {
					s.glassSliderVal = float64(snapped)
				}
				if snapped != curPct {
					s.prefs.setGlassTransparency(snapped)
					curPct = snapped
				}
			}
			if wasDragging && !dragging {
				s.pushPrefSavedToast(s.tr("Glass transparency"), fmt.Sprintf("%d%%", curPct))
			}
			s.glassSliderDragging = dragging

			targetFrac := clampF32(float32(s.glassSliderVal)/100.0, 0, 1)
			animFrac := targetFrac
			if !dragging && !reduceMotion {
				animFrac = clampF32(sl.AnimateTo("glass-slider-pos", targetFrac, ui.Animation{
					Spring: ui.SpringOptions{Duration: 140 * time.Millisecond, Bounce: 0.05, Precision: 0.001},
				}), 0, 1)
			}
			thumbScale := float32(1)
			if dragging {
				thumbScale = 1.12
			} else if hovered {
				thumbScale = 1.06
			}

			sl.Draw(func(pt *ui.Painter, r ui.Rect) {
				trackX := r.X + padSliderX
				trackW := max(r.W-padSliderX*2, 1)
				trackH := float32(5)
				trackY := r.Y + (r.H-trackH)*0.5

				trackBg := p.BorderStrong.Alpha(0.50)
				if p.Dark {
					trackBg = ui.RGBA(255, 255, 255, 0.14)
				}
				pt.Fill(ui.Rect{X: trackX, Y: trackY, W: trackW, H: trackH}, trackBg, trackH*0.5)

				// Calibrated default (60%) detent tick mark.
				defX := trackX + trackW*defaultGlassLevel
				tickCol := p.TextSubtle.Alpha(0.55)
				pt.Fill(ui.Rect{X: defX - 0.75, Y: trackY - 2.5, W: 1.5, H: trackH + 5}, tickCol, 0.75)

				// Active filled portion in theme accent.
				fillW := trackW * animFrac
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
				shadowCol := ui.RGBA(15, 23, 42, 0.18)
				if p.Dark {
					shadowCol = ui.RGBA(0, 0, 0, 0.45)
				}
				pt.Fill(ui.Rect{X: thumbR.X, Y: thumbR.Y + 1, W: thumbR.W, H: thumbR.H}, shadowCol, thumbD*0.5)
				thumbFill := ui.Hex("#FFFFFF")
				if p.Dark {
					thumbFill = ui.Hex("#F3F6FA")
				}
				pt.Fill(thumbR, thumbFill, thumbD*0.5)
				ringCol := p.Accent.Alpha(0.45)
				if hovered {
					ringCol = p.Accent.Alpha(0.85)
				}
				pt.Stroke(thumbR, ringCol, thumbD*0.5, 1.25)
			})

			// Right-aligned tabular percentage readout (never truncates "100%").
			ui.Text(c, fmt.Sprintf("%d%%", curPct)).
				FontSize(12.5).FontWeight(600).TextColor(p.Text).
				FontFeatures("tnum").MinWidth(40).TextAlign(ui.End).SingleLine().Shrink(0)

			// Stable-width reset button (interactive whenever value != default 60%).
			isDefault := curPct == defaultGlassTransparency
			resetBtn := ui.ButtonBase(c.Key("glass-transparency-reset")).
				Label(s.tr("Reset glass transparency")).
				Size(24, 24).Radius(7).Center().Shrink(0).
				Disabled(isDefault).Transition(p.Transition)
			if isDefault {
				resetBtn.Opacity(0.32).Cursor(ui.CursorDefault)
			} else {
				resetBtn.Cursor(ui.CursorPointer)
				if resetBtn.Hovered() {
					resetBtn.Background(p.SurfaceHover).Border(1, p.BorderStrong)
				} else {
					resetBtn.Background(p.Surface).Border(1, p.BorderSubtle)
				}
			}
			resetBtn.Children(func() {
				ui.Icon(c, kubai.RotateCcw()).FontSize(12).TextColor(p.IconMuted)
			}).OnClick(func() {
				s.prefs.setGlassTransparency(defaultGlassTransparency)
				s.glassSliderVal = float64(defaultGlassTransparency)
				s.pushPrefSavedToast(s.tr("Glass transparency"), fmt.Sprintf("%d%%", defaultGlassTransparency))
			})
		})
	}

	ui.Column(c).FillWidth().Children(func() {
		if narrow {
			ui.Column(c).FillWidth().Padding(padY, padX).Gap(10).Children(func() {
				ui.Column(c).FillWidth().Gap(3).Children(func() {
					ui.Text(c, s.tr("Glass transparency")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
					ui.Text(c, s.tr("Adjust translucency of frosted panels, main canvas, docks, popovers, and wallpaper reveal (0% solid, 60% default).")).
						FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
					if sysOpaque {
						ui.Text(c, s.tr("System Reduce Transparency is active and currently overrides glass effects.")).
							FontSize(11.5).LineHeight(1.4).TextColor(p.Warning)
					}
				})
				renderControls()
			})
		} else {
			ui.Row(c).FillWidth().Padding(padY, padX).Gap(18).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
					ui.Text(c, s.tr("Glass transparency")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
					ui.Text(c, s.tr("Adjust translucency of frosted panels, main canvas, docks, popovers, and wallpaper reveal (0% solid, 60% default).")).
						FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
					if sysOpaque {
						ui.Text(c, s.tr("System Reduce Transparency is active and currently overrides glass effects.")).
							FontSize(11.5).LineHeight(1.4).TextColor(p.Warning)
					}
				})
				renderControls()
			})
		}
		ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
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

func (s *desktop) settingsTypographySection(c *ui.Context, p palette, narrow bool) {
	zh := s.isZH()
	hasAnyCustom := normalizeFontPref(s.prefs.UIFont) != "" ||
		normalizeFontPref(s.prefs.CodeFont) != "" ||
		normalizeChatFontSize(s.prefs.ChatFontSize) != defaultChatFontSize

	s.settingsFlatGroup(c, p, s.tr("Typography"), func() {
		s.settingsFlatRow(c, p, s.tr("Interface font"),
			s.tr("Used for chat messages, headings, and interface controls. Defaults to the system font."), true, func() {
				s.settingsFontPickerControl(c, p, interfaceFontPicker)
			})

		s.settingsFlatRow(c, p, s.tr("Code font"),
			s.tr("Used for code blocks, inline code, terminal, editor, and file paths. Defaults to system monospace."), true, func() {
				s.settingsFontPickerControl(c, p, codeFontPicker)
			})

		s.settingsFlatRow(c, p, s.tr("Message font size"),
			s.tr("Adjust reading size for chat messages and composer (default 14px)."), true, func() {
				curSize := normalizeChatFontSize(s.prefs.ChatFontSize)
				szIdx := 1 // 14px default
				for i, preset := range chatFontSizePresets {
					if preset == curSize {
						szIdx = i
						break
					}
				}
				labels := []string{"13px", "14px", "15px", "16px"}
				seg := action.Segmented(c.Key("chat-font-size-seg"), &szIdx, labels, action.SegmentedProps{Size: ltheme.Small})
				if seg.Changed() && szIdx >= 0 && szIdx < len(chatFontSizePresets) {
					picked := chatFontSizePresets[szIdx]
					if picked == defaultChatFontSize {
						s.prefs.ChatFontSize = 0
					} else {
						s.prefs.ChatFontSize = picked
					}
					s.pushPrefSavedToast(s.tr("Message font size"), labels[szIdx])
				}
			})

		// Inline live typography specimen preview
		ui.Column(c).FillWidth().Padding(12, 16).Gap(8).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Text(c, s.tr("Font preview")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine()
				ui.Spacer(c)
				if hasAnyCustom {
					resetAll := ui.ButtonBase(c.Key("fonts-reset-all")).Label(s.tr("Reset to system defaults")).
						Height(24).Padding(0, 9).Gap(4).Radius(12).AlignItems(ui.Center).
						Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition).
						Background(settingsGlassControlBg(p, false)).Border(1, settingsGlassCardBorder(p))
					if resetAll.Hovered() {
						resetAll.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
					}
					resetAll.Children(func() {
						ui.Icon(c, kubai.RotateCcw()).FontSize(11).TextColor(p.TextMuted).Shrink(0)
						ui.Text(c, s.tr("Reset to system defaults")).FontSize(11).FontWeight(520).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						s.prefs.UIFont = ""
						s.prefs.CodeFont = ""
						s.prefs.ChatFontSize = 0
						s.pushPrefSavedToast(s.tr("Typography"), s.tr("System default"))
					})
				}
			})

			proseSample := "Native system typography keeps headings, prose, and 123456 figures crisp."
			if zh {
				proseSample = "默认使用系统原生字体，中英文混排、标点与 123456 数字清晰自然。"
			}
			codeSample := `func resolveFont(name string) string { return "0O1l != =>" }`

			ui.Column(c).FillWidth().Padding(11, 13).Gap(6).Radius(10).
				Background(p.CodeBg).Border(1, p.BorderSubtle).Children(func() {
				ui.Text(c, proseSample).Font(p.UIFont).FontFeatures("tnum").
					FontSize(p.ChatFontSize).LineHeight(1.58).TextColor(p.Text)
				ui.Text(c, codeSample).Font(p.CodeFont).
					FontSize(max(11.5, p.ChatFontSize-1.5)).LineHeight(1.48).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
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

func (s *desktop) settingsFontPickerControl(c *ui.Context, p palette, target fontPickerTarget) {
	zh := s.isZH()
	codeOnly := target != interfaceFontPicker
	setting := s.tr("Interface font")
	var (
		pref      *string
		open      *bool
		otherOpen *bool
		query     *string
		listState *ui.ListState
		keyPrefix string
		sysLabel  string
		sysSub    string
		searchPh  string
	)
	if codeOnly {
		setting = s.tr("Code font")
		pref = &s.prefs.CodeFont
		open = &s.settingsCodeFontPopOpen
		otherOpen = &s.settingsUIFontPopOpen
		query = &s.settingsCodeFontQuery
		listState = &s.settingsCodeFontList
		keyPrefix = "settings-code-font"
		sysLabel = s.tr("System monospace")
		sysSub = systemCodeFontSubtitle(zh)
		searchPh = s.tr("Search monospace fonts…")
		if target == terminalFontPicker {
			pref = &s.prefs.TerminalAppearance.FontFamily
			setting = s.trPair("Terminal font", "终端字体")
			keyPrefix = "settings-terminal-font"
			sysLabel = s.trPair("Use code font", "跟随代码字体")
			if name := normalizeFontPref(s.prefs.CodeFont); name != "" {
				sysSub = name
			}
		}
	} else {
		pref = &s.prefs.UIFont
		open = &s.settingsUIFontPopOpen
		otherOpen = &s.settingsCodeFontPopOpen
		query = &s.settingsUIFontQuery
		listState = &s.settingsUIFontList
		keyPrefix = "settings-ui-font"
		sysLabel = s.tr("System default")
		sysSub = systemUIFontSubtitle(zh)
		searchPh = s.tr("Search installed fonts…")
	}

	curPref := normalizeFontPref(*pref)
	triggerLabel := sysLabel
	triggerFont := p.UIFont
	if codeOnly {
		triggerFont = p.CodeFont
	}
	if curPref != "" {
		triggerLabel = curPref
		if target == terminalFontPicker {
			triggerFont = resolveCodeFontStack(curPref)
		}
	}

	ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
		if curPref != "" {
			resetBtn := ui.ButtonBase(c.Key(keyPrefix+"-reset")).Label(s.tr("Reset to system default")).
				Size(26, 26).Radius(13).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition).
				Background(settingsGlassControlBg(p, false)).Border(1, settingsGlassCardBorder(p))
			if resetBtn.Hovered() {
				resetBtn.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
			}
			resetBtn.Children(func() {
				ui.Icon(c, kubai.RotateCcw()).FontSize(11.5).TextColor(p.IconMuted)
			}).OnClick(func() {
				*pref = ""
				*open = false
				s.pushPrefSavedToast(setting, sysLabel)
			})
		}

		trigger := ui.ButtonBase(c.Key(keyPrefix+"-trigger")).Label(triggerLabel).
			Height(30).Padding(0, 10, 0, 11).Gap(7).Radius(999).AlignItems(ui.Center).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		hovered := trigger.Hovered() || *open
		trigger.Background(settingsGlassControlBg(p, hovered)).Border(1, settingsGlassCardBorder(p))
		if hovered {
			trigger.BorderColor(p.BorderStrong)
		}
		if !glassIsSolid(p.GlassLevel) {
			trigger.Shadow(0, 1, 4, 0, settingsGlassCardShadow(p))
		}
		trigger.Children(func() {
			ui.Text(c, triggerLabel).Font(triggerFont).FontSize(12.5).FontWeight(540).
				TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(176)
			ui.Icon(c, kubai.ChevronDown()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
		})
		if trigger.Clicked() {
			next := !*open
			*open = next
			if next {
				*otherOpen = false
				*query = ""
			}
		}

		ui.PopoverBase(c.Key(keyPrefix+"-pop"), trigger, open, func(panel ui.Element) {
			panel.AttachTo(trigger, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
			panel.Width(320).Radius(14).Material(liquidDropdownMaterial(p, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
				Clip().TextColor(p.Text).Transition(motion.Popup())

			panel.Children(func() {
				ui.Column(c).FillWidth().Children(func() {
					// Search input bar
					ui.Row(c).FillWidth().Height(36).Padding(0, 10).Gap(7).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
						ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
						glassTextInput(c.Key(keyPrefix+"-search"), p, query).
							Placeholder(searchPh).PlaceholderColor(p.TextSubtle).
							Label(searchPh).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
						if strings.TrimSpace(*query) != "" {
							clr := ui.ButtonBase(c.Key(keyPrefix+"-clear")).Label(s.tr("Clear")).
								Size(20, 20).Radius(10).Center().Cursor(ui.CursorPointer)
							if clr.Hovered() {
								clr.Background(p.SurfaceHover)
							}
							clr.Children(func() {
								ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextSubtle)
							}).OnClick(func() { *query = "" })
						}
					})

					// Lazily enumerate installed OS + bundled fonts only when popover is open.
					fams := installedFontFamilies()
					rec, others := buildFontPickerOptions(fams, codeOnly, *query)
					qLow := strings.ToLower(strings.TrimSpace(*query))

					rows := make([]fontPickerRow, 0, 3+len(rec)+len(others))
					showSystem := qLow == "" ||
						strings.Contains(strings.ToLower(sysLabel+" "+sysSub+" system default 跟随系统 默认"), qLow)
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

					if len(rows) == 0 {
						ui.Row(c).FillWidth().Padding(20, 12).Center().Children(func() {
							ui.Text(c, s.tr("No matching fonts.")).FontSize(12.5).TextColor(p.TextMuted)
						})
						return
					}

					var estH float32 = 10
					for _, rw := range rows {
						switch rw.kind {
						case fontRowSystem:
							estH += 46
						case fontRowSection:
							estH += 26
						default:
							estH += 34
						}
					}
					listH := min(max(estH, 80), 300)

					ui.List(c.Key(keyPrefix+"-list"), listState, len(rows), func(i int) {
						rw := rows[i]
						switch rw.kind {
						case fontRowSystem:
							sel := curPref == ""
							ui.Box(c).FillWidth().Padding(4, 5, 2, 5).Children(func() {
								row := ui.ButtonBase(c.Key(keyPrefix+"-opt-system")).Label(sysLabel).
									FillWidth().Padding(7, 9).Gap(8).Radius(8).AlignItems(ui.Center).
									Justify(ui.Start).Cursor(ui.CursorPointer)
								styleGlassOptionRow(row, p, sel, row.Hovered())
								row.Children(func() {
									ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
										ui.Text(c, sysLabel).FontSize(12.5).FontWeight(520).TextColor(p.Text).SingleLine()
										ui.Text(c, sysSub).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
									})
									if sel {
										ui.Icon(c, kubai.Check()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
									}
								}).OnClick(func() {
									*pref = ""
									*open = false
									s.pushPrefSavedToast(setting, sysLabel)
								})
							})

						case fontRowSection:
							ui.Row(c).FillWidth().Padding(8, 12, 3, 12).AlignItems(ui.Center).Children(func() {
								ui.Text(c, rw.title).FontSize(10.5).FontWeight(620).TextColor(p.TextSubtle).SingleLine()
							})

						case fontRowOption:
							opt := rw.opt
							sel := strings.EqualFold(curPref, opt.Name)
							rowFont := resolveUIFontStack(opt.Name)
							sample := "Aa 汉"
							if codeOnly {
								rowFont = resolveCodeFontStack(opt.Name)
								sample = "0O1l"
							}
							ui.Box(c).FillWidth().Padding(1, 5).Children(func() {
								row := ui.ButtonBase(c.Key(keyPrefix+"-opt-"+opt.Name)).Label(opt.Name).
									FillWidth().Height(32).Padding(0, 9).Gap(8).Radius(8).AlignItems(ui.Center).
									Justify(ui.Start).Cursor(ui.CursorPointer)
								styleGlassOptionRow(row, p, sel, row.Hovered())
								row.Children(func() {
									ui.Text(c, opt.Name).FontSize(12.5).FontWeight(480).TextColor(p.Text).Font(rowFont).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									if opt.Bundled {
										ui.Text(c, s.tr("Bundled")).FontSize(10).FontWeight(540).TextColor(p.Accent).
											Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
									}
									ui.Text(c, sample).Font(rowFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
									if sel {
										ui.Icon(c, kubai.Check()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
									}
								}).OnClick(func() {
									*pref = opt.Name
									*open = false
									s.pushPrefSavedToast(setting, opt.Name)
								})
							})
						}
					}).Height(listH).FillWidth().Padding(0, 8, 0, 0).ScrollbarInsets(4, 0, 4, 0)
				})
			})
		})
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

func renderMiniWindow(c *ui.Context, pp palette) {
	w := ui.Row(c).Fill()
	w.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawThemeBackdropRounded(pt, r, pp, 0)
	})
	w.Children(func() {
		// Mini sidebar
		sbCol := pp.Sidebar
		if pp.hasWallpaper() && !glassIsSolid(pp.GlassLevel) {
			sbCol = pp.Sidebar.Alpha(scaleGlassTint(0.68, pp.GlassLevel))
		}
		ui.Column(c).Width(38).FillHeight().Background(sbCol).
			BorderWidth(0, 1, 0, 0).BorderColor(pp.SidebarBorder).Padding(8, 5).Gap(5).Children(func() {
			ui.Row(c).Gap(3).Children(func() {
				ui.Box(c).Size(4, 4).Radius(2).Background(pp.TextSubtle.Alpha(0.45))
				ui.Box(c).Size(4, 4).Radius(2).Background(pp.TextSubtle.Alpha(0.35))
			})
			ui.Box(c).FillWidth().Height(5).Radius(2.5).Background(pp.Accent.Alpha(0.65))
			ui.Box(c).FillWidth().Height(4).Radius(2).Background(pp.Border)
			ui.Box(c).Width(14).Height(4).Radius(2).Background(pp.BorderSubtle)
		})
		// Mini chat area
		ui.Column(c).Grow(1).FillHeight().Padding(9, 8).Gap(6).Children(func() {
			ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
				ui.Box(c).Width(36).Height(8).Radius(4).Background(pp.MessageSurface)
			})
			ui.Box(c).FillWidth().Height(4).Radius(2).Background(pp.TextMuted.Alpha(0.28))
			ui.Box(c).Width(46).Height(4).Radius(2).Background(pp.TextMuted.Alpha(0.18))
			ui.Spacer(c)
			ui.Row(c).FillWidth().Height(14).Radius(5).Background(pp.SurfaceRaised).Border(1, pp.Border).
				Padding(0, 4).AlignItems(ui.Center).Justify(ui.End).Children(func() {
				ui.Box(c).Size(7, 7).Radius(3.5).Background(pp.Accent)
			})
		})
	})
}

func renderMiniWindowLeftHalf(c *ui.Context, pp palette) {
	w := ui.Row(c).Fill()
	w.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawThemeBackdropRounded(pt, r, pp, 0)
	})
	w.Children(func() {
		sbCol := pp.Sidebar
		if pp.hasWallpaper() && !glassIsSolid(pp.GlassLevel) {
			sbCol = pp.Sidebar.Alpha(scaleGlassTint(0.68, pp.GlassLevel))
		}
		ui.Column(c).Width(34).FillHeight().Background(sbCol).
			BorderWidth(0, 1, 0, 0).BorderColor(pp.SidebarBorder).Padding(8, 5).Gap(5).Children(func() {
			ui.Row(c).Gap(3).Children(func() {
				ui.Box(c).Size(4, 4).Radius(2).Background(pp.TextSubtle.Alpha(0.45))
				ui.Box(c).Size(4, 4).Radius(2).Background(pp.TextSubtle.Alpha(0.35))
			})
			ui.Box(c).FillWidth().Height(5).Radius(2.5).Background(pp.Accent.Alpha(0.65))
			ui.Box(c).FillWidth().Height(4).Radius(2).Background(pp.Border)
			ui.Box(c).Width(12).Height(4).Radius(2).Background(pp.BorderSubtle)
		})
		ui.Column(c).Grow(1).FillHeight().Padding(21, 0, 9, 7).Gap(6).Children(func() {
			ui.Box(c).FillWidth().Height(4).Radius(2).Background(pp.TextMuted.Alpha(0.28))
			ui.Box(c).Width(24).Height(4).Radius(2).Background(pp.TextMuted.Alpha(0.18))
			ui.Spacer(c)
			ui.Box(c).FillWidth().Height(14).Radius(4).Background(pp.SurfaceRaised).BorderWidth(1, 0, 1, 1).BorderColor(pp.Border)
		})
	})
}

func renderMiniWindowRightHalf(c *ui.Context, pp palette) {
	w := ui.Column(c).Fill().Padding(9, 8, 9, 0).Gap(6)
	w.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawThemeBackdropRounded(pt, r, pp, 0)
	})
	w.Children(func() {
		ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
			ui.Box(c).Width(36).Height(8).Radius(4).Background(pp.MessageSurface)
		})
		ui.Box(c).Width(42).Height(4).Radius(2).Background(pp.TextMuted.Alpha(0.28))
		ui.Box(c).Width(28).Height(4).Radius(2).Background(pp.TextMuted.Alpha(0.18))
		ui.Spacer(c)
		ui.Row(c).FillWidth().Height(14).Radius(4).Background(pp.SurfaceRaised).BorderWidth(1, 1, 1, 0).BorderColor(pp.Border).
			Padding(0, 4).AlignItems(ui.Center).Justify(ui.End).Children(func() {
			ui.Box(c).Size(7, 7).Radius(3.5).Background(pp.Accent)
		})
	})
}
