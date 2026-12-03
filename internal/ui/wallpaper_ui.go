package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"
)

func (s *desktop) settingsWallpaperSection(c *ui.Context, p palette, narrow bool) {
	hasWP := s.prefs.hasWallpaper()
	activeRef := strings.TrimSpace(s.prefs.Wallpaper)
	curBlur := s.prefs.wallpaperBlur()
	curClarity := s.prefs.wallpaperTextClarity()
	sysOpaque := c.Preferences().ReduceTransparency
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	if !s.wallpaperBlurDragging {
		s.wallpaperBlurVal = float64(curBlur)
	}
	if !s.wallpaperTextClarityDragging {
		s.wallpaperTextClarityVal = float64(curClarity)
	}

	s.settingsFlatGroup(c, p, s.tr("Wallpaper"), func() {
		// ── Row 1: Live Miniature Workbench Preview + Custom Image Actions (Drag & Drop enabled) ──
		heroWrap := ui.Column(c.Key("wallpaper-drop-zone")).FillWidth().Padding(14, 16).Gap(12)
		dragOver := s.handleWallpaperDrop(heroWrap)
		if dragOver {
			heroWrap.Background(p.Accent.Alpha(0.08))
		}

		renderPreviewCard := func(w, h float32) {
			card := ui.Box(c.Key("wallpaper-live-preview")).Size(w, h).Radius(radiusCard).Clip().Shrink(0)
			if dragOver {
				card.Border(1.5, p.Accent)
			} else if hasWP {
				card.Border(1, liquidGlassBorder(p))
			} else {
				card.Border(1, p.Border)
			}
			card.Draw(func(pt *ui.Painter, r ui.Rect) {
				drawThemeBackdropRounded(pt, r, p, radiusCard)
			})
			card.Children(func() {
				// Mini workbench overlay (topbar + sidebar + main frosted island) mirroring real clarity live
				chrome := resolveAtelierChrome(p)
				ui.Column(c).Fill().Children(func() {
					// Mini topbar
					ui.Row(c).FillWidth().Height(14).Padding(0, 6).Gap(3).AlignItems(ui.Center).
						Material(wallpaperShellGlassMaterial(p, chrome.TopbarBg, 0.72, 0.70, true)).
						BorderWidth(0, 0, 1, 0).BorderColor(chrome.TopbarBorder).Children(func() {
						ui.Box(c).Size(4, 4).Radius(2).Background(p.TextSubtle.Alpha(0.55))
						ui.Box(c).Size(4, 4).Radius(2).Background(p.TextSubtle.Alpha(0.42))
						ui.Box(c).Size(4, 4).Radius(2).Background(p.TextSubtle.Alpha(0.32))
					})
					// Mini body: sidebar + frosted main stage island
					ui.Row(c).Grow(1).FillWidth().Padding(5).Gap(5).Children(func() {
						ui.Column(c).Width(38).FillHeight().Radius(5).Clip().Padding(5, 4).Gap(3.5).
							Material(wallpaperShellGlassMaterial(p, chrome.SidebarBg, 0.76, 0.76, true)).
							Border(1, chrome.SidebarBorder).Children(func() {
							ui.Box(c).FillWidth().Height(5).Radius(2.5).Background(p.Accent.Alpha(0.75))
							ui.Box(c).FillWidth().Height(3.5).Radius(2).Background(p.TextMuted.Alpha(0.28))
							ui.Box(c).Width(18).Height(3.5).Radius(2).Background(p.TextMuted.Alpha(0.20))
						})
						miniIsland := ui.Column(c).Grow(1).FillHeight().Radius(5.5).Clip().
							Border(1, chrome.IslandBorder).Padding(6, 7).Gap(4)
						miniIsland.Draw(func(pt *ui.Painter, r ui.Rect) {
							drawAtelierIslandBgWithBypass(pt, r, p, 5.5, true)
						})
						miniIsland.Children(func() {
							ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
								ui.Box(c).Width(36).Height(7).Radius(3.5).Background(p.MessageSurface)
							})
							inkK := wallpaperTextContrastFactor(p.WallpaperTextClarity)
							lineA1 := float32(0.46) + 0.54*inkK
							lineA2 := float32(0.36) + 0.58*inkK
							ui.Column(c).FillWidth().Gap(3.5).Children(func() {
								ui.Box(c).FillWidth().Height(3.5).Radius(2).Background(p.Text.Alpha(clampF32(lineA1, 0, 1)))
								ui.Box(c).Width(56).Height(3.5).Radius(2).Background(p.TextSubtle.Alpha(clampF32(lineA2, 0, 0.96)))
							})
							ui.Spacer(c)
							ui.Row(c).FillWidth().Height(14).Radius(5).Padding(0, 4).AlignItems(ui.Center).Justify(ui.End).
								Material(liquidDockMaterial(p, floatingDockGlassTint(p, false), frostedOpaqueFallback(floatingDockGlassTint(p, false)), 0.46, true)).
								Border(1, floatingDockGlassBorder(p)).Children(func() {
								ui.Box(c).Size(6.5, 6.5).Radius(3.5).Background(p.Accent)
							})
						})
					})
				})

				if dragOver {
					ui.Column(c).Absolute().Top(0).Left(0).Right(0).Bottom(0).Center().Gap(4).
						Background(p.Accent.Alpha(0.24)).Children(func() {
						ui.Icon(c, kubai.Upload()).FontSize(16).TextColor(ui.RGB(255, 255, 255))
						ui.Text(c, s.tr("Drop image to apply")).FontSize(10.5).FontWeight(620).TextColor(ui.RGB(255, 255, 255))
					})
				}
			})
		}

		renderHeroCopy := func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(8).Children(func() {
				ui.Column(c).FillWidth().Gap(3).Children(func() {
					ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
						ui.Text(c, s.tr("Custom wallpaper")).FontSize(13.5).FontWeight(580).TextColor(p.Text).SingleLine()
						badgeText := s.wallpaperDisplayName(activeRef)
						badgeBg := settingsGlassTint(p, 0.52, 0.44)
						badgeFg := p.TextMuted
						badgeBd := p.BorderSubtle
						if hasWP {
							badgeBg = p.AccentSurface
							badgeFg = p.Accent
							badgeBd = p.Accent.Alpha(0.32)
						}
						ui.Row(c).Height(20).Padding(0, 7).Radius(999).AlignItems(ui.Center).
							Background(badgeBg).Border(1, badgeBd).Shrink(0).Children(func() {
							ui.Text(c, badgeText).FontSize(10.5).FontWeight(580).TextColor(badgeFg).
								SingleLine().Ellipsis("…").MaxWidth(180)
						})
					})
					ui.Text(c, s.tr("Import a local image, paste from clipboard, or drop an image here. Theme gradients and all frosted glass effects are preserved.")).
						FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				})

				ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					settingsGlassButton(c, p, "wallpaper-choose-btn", s.tr("Choose image…"), kubai.Image(), true, false, false, func() {
						s.openWallpaperPicker()
					})
					settingsGlassButton(c, p, "wallpaper-paste-btn", s.tr("Paste image"), kubai.Upload(), true, false, false, func() {
						s.pasteWallpaperFromClipboard(c)
					})
					if hasWP {
						settingsGlassButton(c, p, "wallpaper-clear-btn", s.tr("Clear wallpaper"), kubai.X(), true, false, false, func() {
							s.prefs.Wallpaper = ""
							s.pushPrefSavedToast(s.tr("Wallpaper"), s.tr("Default theme"))
						})
					}
				})
			})
		}

		heroWrap.Children(func() {
			if narrow {
				ui.Column(c).FillWidth().Gap(12).Children(func() {
					renderPreviewCard(220, 112)
					renderHeroCopy()
				})
			} else {
				ui.Row(c).FillWidth().Gap(16).AlignItems(ui.Center).Children(func() {
					renderPreviewCard(180, 104)
					renderHeroCopy()
				})
			}

			// ── Wallpaper Gallery Strip: None | Custom Wallpapers | Built-in Presets | + Add ──
			ui.Row(c.Key("wallpaper-gallery")).FillWidth().Gap(8).Wrap().Children(func() {
				const tileW, tileH float32 = 82, 50

				selTileBorderW := float32(1.5)
				selTileBorderCol := p.Accent.Alpha(0.84)
				selCheckBg := p.PrimaryFill
				selCheckFg := p.PrimaryFg
				if p.Mono {
					if p.Dark {
						selTileBorderCol = ui.RGBA(255, 255, 255, 0.56)
					} else {
						selTileBorderCol = ui.RGBA(28, 32, 40, 0.58)
					}
				} else if !p.Nebula {
					selTileBorderW = 2
					selTileBorderCol = p.Accent
					selCheckBg = p.AccentFill
					selCheckFg = ui.RGB(255, 255, 255)
				}

				// 1. Default (No Wallpaper / Pure Theme Gradients)
				noneSelected := activeRef == ""
				noneTile := ui.ButtonBase(c.Key("wallpaper-tile-none")).Label(s.tr("Default theme")).
					Size(tileW, tileH).Radius(radiusControl).Clip().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				if noneSelected {
					noneTile.Border(selTileBorderW, selTileBorderCol)
				} else if noneTile.Hovered() {
					noneTile.Border(1, p.BorderStrong)
				} else {
					noneTile.Border(1, p.Border)
				}
				purePal := p
				purePal.Wallpaper = nil
				noneTile.Draw(func(pt *ui.Painter, r ui.Rect) {
					drawThemeBackdropRounded(pt, r, purePal, radiusControl)
				})
				noneTile.Children(func() {
					ui.Row(c).Absolute().Bottom(0).Left(0).Right(0).Height(18).Padding(0, 6).
						AlignItems(ui.Center).Justify(ui.Start).Background(ui.RGBA(10, 14, 24, 0.44)).Children(func() {
						ui.Text(c, s.tr("None")).FontSize(10).FontWeight(600).TextColor(ui.RGB(255, 255, 255)).SingleLine()
					})
					if noneSelected {
						ui.Box(c).Absolute().Top(4).Right(4).Size(15, 15).Radius(7.5).Center().
							Background(selCheckBg).Children(func() {
							ui.Icon(c, kubai.Check()).FontSize(9.5).TextColor(selCheckFg)
						})
					}
				}).OnClick(func() {
					if s.prefs.Wallpaper != "" {
						s.prefs.Wallpaper = ""
						s.pushPrefSavedToast(s.tr("Wallpaper"), s.tr("Default theme"))
					}
				})
				overlay.Tooltip(c, noneTile, s.tr("Default theme"), overlay.TooltipProps{})

				// 2. Imported Custom Wallpapers
				for idx, wpPath := range s.prefs.CustomWallpapers {
					path := wpPath
					if strings.TrimSpace(path) == "" {
						continue
					}
					sel := activeRef == path
					thumbSrc := s.resolveWallpaperSource(path, true)
					thumbPal := p
					thumbPal.Wallpaper = thumbSrc
					thumbPal.WallpaperFit = ui.Cover
					thumbPal.WallpaperBlur = 0
					thumbPal.GlassLevel = 0.85

					rmClicked := false
					name := s.wallpaperDisplayName(path)
					tile := ui.ButtonBase(c.Key(fmt.Sprintf("wallpaper-custom-%d", idx))).Label(name).
						Size(tileW, tileH).Radius(radiusControl).Clip().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
					if sel {
						tile.Border(selTileBorderW, selTileBorderCol)
					} else if tile.Hovered() {
						tile.Border(1, p.BorderStrong)
					} else {
						tile.Border(1, p.Border)
					}
					tile.Draw(func(pt *ui.Painter, r ui.Rect) {
						drawThemeBackdropRounded(pt, r, thumbPal, radiusControl)
					})
					hovered := tile.Hovered()
					tile.Children(func() {
						ui.Row(c).Absolute().Bottom(0).Left(0).Right(0).Height(18).Padding(0, 5).
							AlignItems(ui.Center).Background(ui.RGBA(10, 14, 24, 0.52)).Children(func() {
							ui.Text(c, name).FontSize(9.5).FontWeight(560).TextColor(ui.RGB(255, 255, 255)).
								SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						})
						if sel && !hovered {
							ui.Box(c).Absolute().Top(4).Right(4).Size(15, 15).Radius(7.5).Center().
								Background(selCheckBg).Children(func() {
								ui.Icon(c, kubai.Check()).FontSize(9.5).TextColor(selCheckFg)
							})
						}
						if hovered {
							rm := ui.ButtonBase(c.Key(fmt.Sprintf("wallpaper-custom-rm-%d", idx))).
								Label(s.tr("Remove wallpaper")).
								Absolute().Top(3).Right(3).Size(16, 16).Radius(8).Center().
								Background(ui.RGBA(15, 23, 42, 0.78)).Cursor(ui.CursorPointer).Transition(p.Transition)
							if rm.Hovered() {
								rm.Background(p.Danger)
							}
							rm.Children(func() {
								ui.Icon(c, kubai.X()).FontSize(9.5).TextColor(ui.RGB(255, 255, 255))
							})
							if rm.Clicked() {
								rmClicked = true
								s.removeCustomWallpaper(path)
							}
						}
					})
					if tile.Clicked() && !rmClicked {
						s.prefs.Wallpaper = path
						s.pushPrefSavedToast(s.tr("Wallpaper"), name)
					}
					overlay.Tooltip(c, tile, name, overlay.TooltipProps{})
				}

				// 3. Built-in Curated Artistic Presets
				for _, preset := range wallpaperPresets {
					pr := preset
					ref := wallpaperPresetRef(pr.ID)
					sel := activeRef == ref
					thumbSrc := s.resolveWallpaperSource(ref, true)
					thumbPal := p
					thumbPal.Wallpaper = thumbSrc
					thumbPal.WallpaperFit = ui.Cover
					thumbPal.WallpaperBlur = 0
					thumbPal.GlassLevel = 0.85

					label := s.tr(pr.NameKey)
					tile := ui.ButtonBase(c.Key("wallpaper-preset-" + pr.ID)).Label(label).
						Size(tileW, tileH).Radius(radiusControl).Clip().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
					if sel {
						tile.Border(selTileBorderW, selTileBorderCol)
					} else if tile.Hovered() {
						tile.Border(1, p.BorderStrong)
					} else {
						tile.Border(1, p.Border)
					}
					tile.Draw(func(pt *ui.Painter, r ui.Rect) {
						drawThemeBackdropRounded(pt, r, thumbPal, radiusControl)
					})
					tile.Children(func() {
						ui.Row(c).Absolute().Bottom(0).Left(0).Right(0).Height(18).Padding(0, 5).
							AlignItems(ui.Center).Background(ui.RGBA(10, 14, 24, 0.48)).Children(func() {
							ui.Text(c, label).FontSize(9.5).FontWeight(580).TextColor(ui.RGB(255, 255, 255)).
								SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						})
						if sel {
							ui.Box(c).Absolute().Top(4).Right(4).Size(15, 15).Radius(7.5).Center().
								Background(selCheckBg).Children(func() {
								ui.Icon(c, kubai.Check()).FontSize(9.5).TextColor(selCheckFg)
							})
						}
					}).OnClick(func() {
						if s.prefs.Wallpaper != ref {
							s.prefs.Wallpaper = ref
							s.pushPrefSavedToast(s.tr("Wallpaper"), label)
						}
					})
					overlay.Tooltip(c, tile, label, overlay.TooltipProps{})
				}

				// 4. Quick "+ Add" dashed tile
				addTile := ui.ButtonBase(c.Key("wallpaper-tile-add")).Label(s.tr("Add custom wallpaper")).
					Size(tileW, tileH).Radius(radiusControl).Center().Column().Gap(3).Shrink(0).
					Border(1, p.BorderStrong).BorderStyle(ui.BorderDashed).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if addTile.Hovered() {
					addTile.Background(settingsGlassControlBg(p, true)).BorderColor(p.Accent)
				} else {
					addTile.Background(settingsGlassTint(p, 0.34, 0.28))
				}
				addTile.Children(func() {
					icCol := p.IconMuted
					if addTile.Hovered() {
						icCol = p.Accent
					}
					ui.Icon(c, kubai.Plus()).FontSize(14).TextColor(icCol)
					ui.Text(c, s.tr("Add")).FontSize(10).FontWeight(560).TextColor(p.TextMuted).SingleLine()
				}).OnClick(func() {
					s.openWallpaperPicker()
				})
				overlay.Tooltip(c, addTile, s.tr("Choose custom wallpaper"), overlay.TooltipProps{})
			})
		})

		if !hasWP {
			return
		}

		// ── Row 2: Independent Wallpaper Background Blur Slider (0% sharp .. 100% bokeh, default 25%) ──
		ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		s.settingsWallpaperBlurRow(c, p, narrow, curBlur, sysOpaque, reduceMotion)

		// ── Row 3: Foreground Text Clarity Slider (0% original .. 50% contrast+halo .. 100% + reading veil) ──
		ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		s.settingsWallpaperTextClarityRow(c, p, narrow, curClarity, reduceMotion)

		// ── Row 4: Wallpaper Fit Mode (Cover / Contain) ──
		ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		s.settingsFlatRow(c, p, s.tr("Wallpaper fit"),
			s.tr("Choose whether the wallpaper fills the entire window or fits completely inside."), false, func() {
				fitIdx := 0
				if s.prefs.wallpaperFit() == "contain" {
					fitIdx = 1
				}
				seg := action.Segmented(c.Key("wallpaper-fit-seg"), &fitIdx, []string{
					s.tr("Fill (Cover)"), s.tr("Fit (Contain)"),
				}, action.SegmentedProps{Size: ltheme.Small})
				if seg.Changed() {
					if fitIdx == 1 {
						s.prefs.WallpaperFit = "contain"
						s.pushPrefSavedToast(s.tr("Wallpaper fit"), s.tr("Fit (Contain)"))
					} else {
						s.prefs.WallpaperFit = "cover"
						s.pushPrefSavedToast(s.tr("Wallpaper fit"), s.tr("Fill (Cover)"))
					}
				}
			})
	})
}

func (s *desktop) settingsWallpaperBlurRow(c *ui.Context, p palette, narrow bool, curPct int, sysOpaque, reduceMotion bool) {
	padY, padX := float32(13), float32(16)
	if !p.Nebula {
		padY, padX = 15, 0
	}
	solidGlass := glassIsSolid(p.GlassLevel)

	renderControls := func() {
		ui.Row(c.Key("wallpaper-blur-controls")).AlignItems(ui.Center).Gap(10).Shrink(0).Children(func() {
			sliderW := float32(168)
			if narrow {
				sliderW = 142
			}
			const padSliderX = float32(8)
			sl := ui.SliderBase(c.Key("wallpaper-blur-slider"), &s.wallpaperBlurVal, 0, 100).
				Step(5).Width(sliderW).Height(26).PaddingX(padSliderX).
				Label(s.tr("Wallpaper blur")).FocusRing(false).Cursor(ui.CursorGrab)

			btn, isHeld := sl.PressedButton()
			dragging := isHeld && btn == 0
			hovered := sl.Hovered() || dragging || sl.Focused()
			if dragging {
				sl.Cursor(ui.CursorGrabbing)
			}
			wasDragging := s.wallpaperBlurDragging
			if dragging || sl.Changed() || wasDragging {
				snapped := clampWallpaperBlur(int(math.Round(s.wallpaperBlurVal/5.0)) * 5)
				if !dragging {
					s.wallpaperBlurVal = float64(snapped)
				}
				if snapped != curPct {
					s.prefs.setWallpaperBlur(snapped)
					curPct = snapped
				}
			}
			if wasDragging && !dragging {
				s.pushPrefSavedToast(s.tr("Wallpaper blur"), fmt.Sprintf("%d%%", curPct))
			}
			s.wallpaperBlurDragging = dragging

			targetFrac := clampF32(float32(s.wallpaperBlurVal)/100.0, 0, 1)
			animFrac := targetFrac
			if !dragging && !reduceMotion {
				animFrac = clampF32(sl.AnimateTo("wp-blur-slider-pos", targetFrac, ui.Animation{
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

				// Calibrated default (25%) detent tick mark.
				defX := trackX + trackW*(float32(defaultWallpaperBlur)/100.0)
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

			ui.Text(c, fmt.Sprintf("%d%%", curPct)).
				FontSize(12.5).FontWeight(600).TextColor(p.Text).
				FontFeatures("tnum").MinWidth(40).TextAlign(ui.End).SingleLine().Shrink(0)

			isDefault := curPct == defaultWallpaperBlur
			resetBtn := ui.ButtonBase(c.Key("wallpaper-blur-reset")).
				Label(s.tr("Reset wallpaper blur")).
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
				s.prefs.setWallpaperBlur(defaultWallpaperBlur)
				s.wallpaperBlurVal = float64(defaultWallpaperBlur)
				s.pushPrefSavedToast(s.tr("Wallpaper blur"), fmt.Sprintf("%d%%", defaultWallpaperBlur))
			})
		})
	}

	renderLabels := func() {
		col := ui.Column(c).Gap(4)
		if narrow {
			col.FillWidth()
		} else {
			col.Grow(1).MinWidth(0)
		}
		col.Children(func() {
			ui.Text(c, s.tr("Wallpaper blur")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
			ui.Text(c, s.tr("Adjust only the background wallpaper's soft-focus blur (0% sharp original, 25% default, 100% dreamy bokeh). Panel translucency is controlled by Glass transparency above.")).
				FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			if sysOpaque {
				ui.Text(c, s.tr("System Reduce Transparency is active and currently overrides glass effects.")).
					FontSize(11.5).LineHeight(1.4).TextColor(p.Warning)
			} else if solidGlass {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, s.tr("Global glass transparency is at 0% (solid), hiding the wallpaper.")).
						FontSize(11.5).LineHeight(1.4).TextColor(p.Warning)
					restoreBtn := ui.ButtonBase(c.Key("wallpaper-restore-glass")).Label(s.tr("Restore 60% glass")).
						Height(22).Padding(0, 8).Radius(999).AlignItems(ui.Center).
						Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.38)).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if restoreBtn.Hovered() {
						restoreBtn.BorderColor(p.Accent)
					}
					restoreBtn.Children(func() {
						ui.Text(c, s.tr("Restore 60% glass")).FontSize(11).FontWeight(580).TextColor(p.Accent).SingleLine()
					}).OnClick(func() {
						s.prefs.setGlassTransparency(defaultGlassTransparency)
						s.glassSliderVal = float64(defaultGlassTransparency)
						s.pushPrefSavedToast(s.tr("Glass transparency"), fmt.Sprintf("%d%%", defaultGlassTransparency))
					})
				})
			}
		})
	}

	if narrow {
		ui.Column(c).FillWidth().Padding(padY, padX).Gap(10).Children(func() {
			renderLabels()
			renderControls()
		})
	} else {
		ui.Row(c).FillWidth().Padding(padY, padX).Gap(18).AlignItems(ui.Center).Children(func() {
			renderLabels()
			renderControls()
		})
	}
}

func (s *desktop) settingsWallpaperTextClarityRow(c *ui.Context, p palette, narrow bool, curPct int, reduceMotion bool) {
	padY, padX := float32(13), float32(16)
	if !p.Nebula {
		padY, padX = 15, 0
	}

	renderControls := func() {
		ui.Row(c.Key("wallpaper-text-clarity-controls")).AlignItems(ui.Center).Gap(10).Shrink(0).Children(func() {
			// Live typography ink-depth swatch ("Aa" primary + "Bb" muted directly over the
			// translucent theme/wallpaper canvas with zero backing card) so users immediately
			// see foreground text deepen (Light) or brighten (Dark) as they drag.
			preview := ui.Row(c.Key("wallpaper-text-clarity-preview")).
				Size(54, 28).Radius(8).Clip().Border(1, p.Border).Shrink(0).
				AlignItems(ui.Center).Justify(ui.Center).Gap(4)
			preview.Draw(func(pt *ui.Painter, r ui.Rect) {
				if p.hasWallpaper() && !pt.Preferences().ReduceTransparency && !glassIsSolid(p.GlassLevel) {
					drawThemeBackdropRounded(pt, r, p, 8)
					wash := p.Canvas.Alpha(wallpaperIslandTintAlpha(p, p.GlassLevel) * 0.65)
					pt.Fill(r, wash, 8)
				} else {
					pt.Fill(r, p.Canvas, 8)
				}
			})
			preview.Children(func() {
				ui.Text(c, "Aa").FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine()
				ui.Text(c, "Bb").FontSize(11).FontWeight(500).TextColor(p.TextSubtle).SingleLine()
			})

			sliderW := float32(156)
			if narrow {
				sliderW = 132
			}
			const padSliderX = float32(8)
			sl := ui.SliderBase(c.Key("wallpaper-text-clarity-slider"), &s.wallpaperTextClarityVal, 0, 100).
				Step(5).Width(sliderW).Height(26).PaddingX(padSliderX).
				Label(s.tr("Text clarity")).FocusRing(false).Cursor(ui.CursorGrab)

			btn, isHeld := sl.PressedButton()
			dragging := isHeld && btn == 0
			hovered := sl.Hovered() || dragging || sl.Focused()
			if dragging {
				sl.Cursor(ui.CursorGrabbing)
			}
			wasDragging := s.wallpaperTextClarityDragging
			if dragging || sl.Changed() || wasDragging {
				snapped := clampWallpaperTextClarity(int(math.Round(s.wallpaperTextClarityVal/5.0)) * 5)
				if !dragging {
					s.wallpaperTextClarityVal = float64(snapped)
				}
				if snapped != curPct {
					s.prefs.setWallpaperTextClarity(snapped)
					curPct = snapped
				}
			}
			if wasDragging && !dragging {
				s.pushPrefSavedToast(s.tr("Text clarity"), fmt.Sprintf("%d%%", curPct))
			}
			s.wallpaperTextClarityDragging = dragging

			targetFrac := clampF32(float32(s.wallpaperTextClarityVal)/100.0, 0, 1)
			animFrac := targetFrac
			if !dragging && !reduceMotion {
				animFrac = clampF32(sl.AnimateTo("wp-text-clarity-slider-pos", targetFrac, ui.Animation{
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

				// Calibrated default (50%) detent tick mark.
				defX := trackX + trackW*(float32(defaultWallpaperTextClarity)/100.0)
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

			ui.Text(c, fmt.Sprintf("%d%%", curPct)).
				FontSize(12.5).FontWeight(600).TextColor(p.Text).
				FontFeatures("tnum").MinWidth(40).TextAlign(ui.End).SingleLine().Shrink(0)

			isDefault := curPct == defaultWallpaperTextClarity
			resetBtn := ui.ButtonBase(c.Key("wallpaper-text-clarity-reset")).
				Label(s.tr("Reset text clarity")).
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
				s.prefs.setWallpaperTextClarity(defaultWallpaperTextClarity)
				s.wallpaperTextClarityVal = float64(defaultWallpaperTextClarity)
				s.pushPrefSavedToast(s.tr("Text clarity"), fmt.Sprintf("%d%%", defaultWallpaperTextClarity))
			})
		})
	}

	renderLabels := func() {
		col := ui.Column(c).Gap(4)
		if narrow {
			col.FillWidth()
		} else {
			col.Grow(1).MinWidth(0)
		}
		col.Children(func() {
			ui.Text(c, s.tr("Text clarity")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
			ui.Text(c, s.tr("Deepen foreground text, reasoning narration, and metadata ink contrast over clear wallpapers without adding background glass cards (0% original, 50% default, 100% deepest ink).")).
				FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
		})
	}

	if narrow {
		ui.Column(c).FillWidth().Padding(padY, padX).Gap(10).Children(func() {
			renderLabels()
			renderControls()
		})
	} else {
		ui.Row(c).FillWidth().Padding(padY, padX).Gap(18).AlignItems(ui.Center).Children(func() {
			renderLabels()
			renderControls()
		})
	}
}
