package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/ui/kubai"
)

func wallpaperPreviewContent(frame ui.Element, track func(), draw func(*ui.Painter, ui.Rect), content func()) ui.Element {
	frame.Style(style.Overflow(style.Clip))
	return frame.Children(func() {
		inner := ui.Box().Key("preview-content").Style(
			style.Width(style.Fill), style.Height(style.Fill),
			style.Align(style.Center), style.Justify(style.Center),
		).Cache()
		if track != nil {
			ui.Effect(func() {
				track()
				inner.Repaint()
			})
		}
		inner.Draw(draw).Children(content)
	})
}

func (s *desktop) settingsWallpaperSection(p palette, narrow bool) {
	rx := s.rxInit()
	if !p.Text.IsSet() {
		p = s.palPeek()
	}

	activeRef := func() string { return strings.TrimSpace(rx.wallpaper.Get()) }
	hasWP := func() bool { return activeRef() != "" }

	selTileColors := func(cp palette) (borderW float32, borderCol, checkBg, checkFg style.Color) {
		borderW = 1.5
		borderCol = cp.Accent.Alpha(0.84)
		checkBg = cp.PrimaryFill
		checkFg = cp.PrimaryFg
		if cp.Mono {
			if cp.Dark {
				borderCol = style.RGBA(255, 255, 255, 0.56)
			} else {
				borderCol = style.RGBA(28, 32, 40, 0.58)
			}
		} else if !cp.Nebula {
			borderW = 2
			borderCol = cp.Accent
			checkBg = cp.AccentFill
			checkFg = style.RGB(255, 255, 255)
		}
		return borderW, borderCol, checkBg, checkFg
	}

	renderSelCheck := func() {
		ui.Box().Style(
			style.Position(style.Absolute), style.Top(4), style.Right(4),
			style.Width(15), style.Height(15), style.Radius(7.5),
			style.Align(style.Center), style.Justify(style.Center),
			style.Background(func() style.Color {
				_, _, bg, _ := selTileColors(s.pal())
				return bg
			}),
		).Children(func() {
			ui.Icon(kubai.Check()).Style(
				style.FontSize(9.5),
				style.TextColor(func() style.Color {
					_, _, _, fg := selTileColors(s.pal())
					return fg
				}),
			)
		})
	}

	s.settingsFlatGroup(p, s.tr("Wallpaper"), func() {
		// ── Row 1: Live Miniature Workbench Preview + Custom Image Actions (Drag & Drop enabled) ──
		heroWrap := ui.Column().Key("wallpaper-drop-zone").Style(
			style.Width(style.Fill), style.Padding(14, 16), style.Gap(12),
		)
		dragOver := s.handleWallpaperDrop(heroWrap)
		heroWrap.Style(style.Dynamic(func() style.Attr {
			if dragOver() {
				return style.Background(s.pal().Accent.Alpha(0.08))
			}
			return style.Attr{}
		}))

		renderPreviewCard := func(w, h float32) {
			card := ui.Box().Key("wallpaper-live-preview").Style(
				style.Width(w), style.Height(h), style.Radius(radiusCard), style.NoShrink(true),
				style.Dynamic(func() style.Attr {
					cp := s.pal()
					if dragOver() {
						return style.Of(style.BorderWidth(1.5), style.BorderColor(cp.Accent))
					}
					if hasWP() {
						return style.Of(style.BorderWidth(1), style.BorderColor(liquidGlassBorder(cp)))
					}
					return style.Of(style.BorderWidth(1), style.BorderColor(cp.Border))
				}),
			)
			wallpaperPreviewContent(card, func() {
				_ = s.pal()
			}, func(pt *ui.Painter, r ui.Rect) {
				drawThemeBackdropRounded(pt, r, s.palPeek(), 0)
			}, func() {
				// Mini workbench overlay (topbar + sidebar + main frosted island) mirroring real clarity live
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill)).Children(func() {
					// Mini topbar
					ui.Row().Style(
						style.Width(style.Fill), style.Height(14), style.Padding(0, 6), style.Gap(3),
						style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
						style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).TopbarBorder }),
					).MaterialFunc(func() ui.Material {
						cp := s.pal()
						chrome := resolveAtelierChrome(cp)
						return wallpaperShellGlassMaterial(cp, chrome.TopbarBg, 0.72, 0.70, true)
					}).Children(func() {
						ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(s.palColor(func(cp palette) style.Color { return cp.TextSubtle.Alpha(0.55) })))
						ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(s.palColor(func(cp palette) style.Color { return cp.TextSubtle.Alpha(0.42) })))
						ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(s.palColor(func(cp palette) style.Color { return cp.TextSubtle.Alpha(0.32) })))
					})
					// Mini body: sidebar + frosted main stage island
					ui.Row().Style(style.Grow(1), style.Width(style.Fill), style.Padding(5), style.Gap(5)).Children(func() {
						ui.Column().Style(
							style.Width(38), style.Height(style.Fill), style.Radius(radiusBadge),
							style.Overflow(style.Clip), style.Padding(5, 4), style.Gap(3.5),
							style.BorderWidth(1),
							style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).SidebarBorder }),
						).MaterialFunc(func() ui.Material {
							cp := s.pal()
							chrome := resolveAtelierChrome(cp)
							return wallpaperShellGlassMaterial(cp, chrome.SidebarBg, 0.76, 0.76, true)
						}).Children(func() {
							ui.Box().Style(style.Width(style.Fill), style.Height(5), style.Radius(2.5), style.Background(s.palColor(func(cp palette) style.Color { return cp.Accent.Alpha(0.75) })))
							ui.Box().Style(style.Width(style.Fill), style.Height(3.5), style.Radius(2), style.Background(s.palColor(func(cp palette) style.Color { return cp.TextMuted.Alpha(0.28) })))
							ui.Box().Style(style.Width(18), style.Height(3.5), style.Radius(2), style.Background(s.palColor(func(cp palette) style.Color { return cp.TextMuted.Alpha(0.20) })))
						})

						miniIsland := ui.Column().Style(
							style.Grow(1), style.Height(style.Fill), style.Radius(radiusBadge),
							style.Overflow(style.Clip), style.BorderWidth(1),
							style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).IslandBorder }),
							style.Padding(6, 7), style.Gap(4),
						)
						ui.Effect(func() {
							_ = s.pal()
							miniIsland.Repaint()
						})
						miniIsland.Draw(func(pt *ui.Painter, r ui.Rect) {
							drawAtelierIslandBgWithBypass(pt, r, s.palPeek(), radiusBadge, true)
						})
						miniIsland.Children(func() {
							ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
								ui.Box().Style(style.Width(36), style.Height(7), style.Radius(3.5), style.Background(s.palColor(func(cp palette) style.Color { return cp.MessageSurface })))
							})
							ui.Column().Style(style.Width(style.Fill), style.Gap(3.5)).Children(func() {
								ui.Box().Style(style.Width(style.Fill), style.Height(3.5), style.Radius(2), style.Background(s.palColor(func(cp palette) style.Color {
									inkK := wallpaperTextContrastFactor(cp.WallpaperTextClarity)
									return cp.Text.Alpha(clampF32(0.46+0.54*inkK, 0, 1))
								})))
								ui.Box().Style(style.Width(56), style.Height(3.5), style.Radius(2), style.Background(s.palColor(func(cp palette) style.Color {
									inkK := wallpaperTextContrastFactor(cp.WallpaperTextClarity)
									return cp.TextSubtle.Alpha(clampF32(0.36+0.58*inkK, 0, 0.96))
								})))
							})
							ui.Spacer()
							ui.Row().Style(
								style.Width(style.Fill), style.Height(14), style.Radius(radiusBadge),
								style.Padding(0, 4), style.Align(style.Center), style.Justify(style.End),
								style.BorderWidth(1),
								style.BorderColor(s.palColor(floatingDockGlassBorder)),
							).MaterialFunc(func() ui.Material {
								cp := s.pal()
								tint := floatingDockGlassTint(cp, false)
								return liquidDockMaterial(cp, tint, frostedOpaqueFallback(tint), 0.46, true)
							}).Children(func() {
								ui.Box().Style(style.Width(6.5), style.Height(6.5), style.Radius(3.5), style.Background(s.palColor(func(cp palette) style.Color { return cp.Accent })))
							})
						})
					})
				})

				ui.Show(dragOver, func() {
					ui.Column().Style(
						style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0), style.Bottom(0),
						style.Align(style.Center), style.Justify(style.Center), style.Gap(4),
						style.Background(s.palColor(func(cp palette) style.Color { return cp.Accent.Alpha(0.24) })),
					).Children(func() {
						ui.Icon(kubai.Upload()).Style(style.FontSize(16), style.TextColor(style.RGB(255, 255, 255)))
						ui.Text(s.trSig("Drop image to apply")).Style(style.FontSize(10.5), style.FontWeight(620), style.TextColor(style.RGB(255, 255, 255)))
					})
				})
			})
		}

		renderHeroCopy := func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(8)).Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(3)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
						ui.Text(s.trSig("Custom wallpaper")).Style(
							style.FontSize(13.5), style.FontWeight(580),
							style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
							style.SingleLine(true),
						)
						ui.Row().Style(
							style.Height(20), style.Padding(0, 7), style.Radius(999),
							style.Align(style.Center), style.BorderWidth(1), style.NoShrink(true),
							style.Dynamic(func() style.Attr {
								cp := s.pal()
								if hasWP() {
									return style.Of(style.Background(cp.AccentSurface), style.BorderColor(cp.Accent.Alpha(0.32)))
								}
								return style.Of(style.Background(settingsGlassTint(cp, 0.52, 0.44)), style.BorderColor(cp.BorderSubtle))
							}),
						).Children(func() {
							ui.Text(func() string {
								_ = rx.language.Get()
								return s.wallpaperDisplayName(activeRef())
							}).Style(
								style.FontSize(10.5), style.FontWeight(580),
								style.TextColor(func() style.Color {
									cp := s.pal()
									if hasWP() {
										return cp.Accent
									}
									return cp.TextMuted
								}),
								style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(180),
							)
						})
					})
					ui.Text(s.trSig("Import a local image, paste from clipboard, or drop an image here. Theme gradients and all frosted glass effects are preserved.")).
						Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextMuted })))
				})

				ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
					settingsGlassButton(p, "wallpaper-choose-btn", s.tr("Choose image…"), kubai.Image(), true, false, false, func() {
						s.openWallpaperPicker()
					})
					settingsGlassButton(p, "wallpaper-paste-btn", s.tr("Paste image"), kubai.Upload(), true, false, false, func() {
						s.pasteWallpaperFromClipboard()
					})
					ui.Show(hasWP, func() {
						settingsGlassButton(s.palPeek(), "wallpaper-clear-btn", s.tr("Clear wallpaper"), kubai.X(), true, false, false, func() {
							s.setWallpaperPref("")
							s.pushPrefSavedToast(s.tr("Wallpaper"), s.tr("Default theme"))
						})
					})
				})
			})
		}

		heroWrap.Children(func() {
			if narrow {
				ui.Column().Style(style.Width(style.Fill), style.Gap(12)).Children(func() {
					renderPreviewCard(220, 112)
					renderHeroCopy()
				})
			} else {
				ui.Row().Style(style.Width(style.Fill), style.Gap(16), style.Align(style.Center)).Children(func() {
					renderPreviewCard(180, 104)
					renderHeroCopy()
				})
			}

			// ── Wallpaper Gallery Strip: None | Custom Wallpapers | Built-in Presets | + Add ──
			ui.Row().Key("wallpaper-gallery").Style(style.Width(style.Fill), style.Gap(8), style.Wrap(true)).Children(func() {
				const tileW, tileH float32 = 82, 50

				tileBorderStyle := func(selected func() bool) style.Attr {
					return style.Dynamic(func() style.Attr {
						cp := s.pal()
						if selected() {
							bw, bc, _, _ := selTileColors(cp)
							return style.Of(style.BorderWidth(bw), style.BorderColor(bc), cp.TransitionAttr)
						}
						return style.Of(
							style.BorderWidth(1), style.BorderColor(cp.Border),
							style.Hover(style.BorderColor(cp.BorderStrong)),
							cp.TransitionAttr,
						)
					})
				}

				// 1. Default (No Wallpaper / Pure Theme Gradients)
				noneSelected := func() bool { return activeRef() == "" }
				noneTile := ui.ButtonBase().Key("wallpaper-tile-none").Label(s.trSig("Default theme")).Style(
					style.Width(tileW), style.Height(tileH), style.Radius(radiusControl),
					style.NoShrink(true), style.Cursor(style.CursorPointer),
					tileBorderStyle(noneSelected),
				)
				wallpaperPreviewContent(noneTile, func() {
					_ = s.pal()
				}, func(pt *ui.Painter, r ui.Rect) {
					purePal := s.palPeek()
					purePal.Wallpaper = nil
					drawThemeBackdropRounded(pt, r, purePal, 0)
				}, func() {
					ui.Row().Style(
						style.Position(style.Absolute), style.Bottom(0), style.Left(0), style.Right(0),
						style.Height(18), style.Padding(0, 6), style.Align(style.Center), style.Justify(style.Start),
						style.Background(style.RGBA(10, 14, 24, 0.44)),
					).Children(func() {
						ui.Text(s.trSig("None")).Style(style.FontSize(10), style.FontWeight(600), style.TextColor(style.RGB(255, 255, 255)), style.SingleLine(true))
					})
					ui.Show(noneSelected, renderSelCheck)
				}).OnClick(func() {
					if s.prefs.Wallpaper != "" {
						s.setWallpaperPref("")
						s.pushPrefSavedToast(s.tr("Wallpaper"), s.tr("Default theme"))
					}
				})
				overlay.Tooltip(noneTile, s.tr("Default theme"), overlay.TooltipProps{})

				// 2. Imported Custom Wallpapers
				customPaths := func() []string {
					_ = rx.prefsRev.Get()
					_ = rx.wallpaper.Get()
					out := make([]string, 0, len(s.prefs.CustomWallpapers))
					for _, wpPath := range s.prefs.CustomWallpapers {
						if strings.TrimSpace(wpPath) != "" {
							out = append(out, wpPath)
						}
					}
					return out
				}
				ui.For(customPaths, func(path string) string { return path }, func(path string) {
					sel := func() bool { return activeRef() == path }
					tileHovered := ui.NewSignal(false)
					nameSig := func() string {
						_ = rx.language.Get()
						return s.wallpaperDisplayName(path)
					}

					wrap := ui.Box().Key("wallpaper-custom-wrap-"+path).Style(
						style.Width(tileW), style.Height(tileH), style.NoShrink(true),
					)
					wrap.OnHover(func(in bool) { tileHovered.Set(in) })
					wrap.Children(func() {
						tile := ui.ButtonBase().Key("wallpaper-custom-"+path).Label(nameSig).Style(
							style.Width(style.Fill), style.Height(style.Fill), style.Radius(radiusControl),
							style.Cursor(style.CursorPointer),
							tileBorderStyle(sel),
						)
						wallpaperPreviewContent(tile, func() {
							_ = s.pal()
							_ = rx.wallpaperLoadedRev.Get()
						}, func(pt *ui.Painter, r ui.Rect) {
							thumbPal := s.palPeek()
							thumbPal.Wallpaper = s.resolveWallpaperSource(path, true)
							thumbPal.WallpaperFit = ui.Cover
							thumbPal.WallpaperBlur = 0
							thumbPal.GlassLevel = 0.85
							drawThemeBackdropRounded(pt, r, thumbPal, 0)
						}, func() {
							ui.Row().Style(
								style.Position(style.Absolute), style.Bottom(0), style.Left(0), style.Right(0),
								style.Height(18), style.Padding(0, 5), style.Align(style.Center),
								style.Background(style.RGBA(10, 14, 24, 0.52)),
							).Children(func() {
								ui.Text(nameSig).Style(
									style.FontSize(9.5), style.FontWeight(560), style.TextColor(style.RGB(255, 255, 255)),
									style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
								)
							})
							ui.Show(func() bool { return sel() && !tileHovered.Get() }, renderSelCheck)
						}).OnClick(func() {
							s.setWallpaperPref(path)
							s.pushPrefSavedToast(s.tr("Wallpaper"), s.wallpaperDisplayName(path))
						})
						overlay.Tooltip(tile, s.wallpaperDisplayName(path), overlay.TooltipProps{})

						ui.Show(tileHovered.Get, func() {
							rm := ui.ButtonBase().Key("wallpaper-custom-rm-"+path).
								Label(s.trSig("Remove wallpaper")).
								Style(
									style.Position(style.Absolute), style.Top(3), style.Right(3),
									style.Width(16), style.Height(16), style.Radius(8),
									style.Align(style.Center), style.Justify(style.Center),
									style.Background(style.RGBA(15, 23, 42, 0.78)),
									style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										cp := s.pal()
										return style.Of(style.Hover(style.Background(cp.Danger)), cp.TransitionAttr)
									}),
								)
							rm.Children(func() {
								ui.Icon(kubai.X()).Style(style.FontSize(9.5), style.TextColor(style.RGB(255, 255, 255)))
							}).OnClick(func() {
								s.removeCustomWallpaper(path)
							})
						})
					})
				})

				// 3. Built-in Curated Artistic Presets
				for _, preset := range wallpaperPresets {
					pr := preset
					ref := wallpaperPresetRef(pr.ID)
					sel := func() bool { return activeRef() == ref }
					labelSig := s.trSig(pr.NameKey)

					tile := ui.ButtonBase().Key("wallpaper-preset-"+pr.ID).Label(labelSig).Style(
						style.Width(tileW), style.Height(tileH), style.Radius(radiusControl),
						style.NoShrink(true), style.Cursor(style.CursorPointer),
						tileBorderStyle(sel),
					)
					wallpaperPreviewContent(tile, func() {
						_ = s.pal()
						_ = rx.wallpaperLoadedRev.Get()
					}, func(pt *ui.Painter, r ui.Rect) {
						thumbPal := s.palPeek()
						thumbPal.Wallpaper = s.resolveWallpaperSource(ref, true)
						thumbPal.WallpaperFit = ui.Cover
						thumbPal.WallpaperBlur = 0
						thumbPal.GlassLevel = 0.85
						drawThemeBackdropRounded(pt, r, thumbPal, 0)
					}, func() {
						ui.Row().Style(
							style.Position(style.Absolute), style.Bottom(0), style.Left(0), style.Right(0),
							style.Height(18), style.Padding(0, 5), style.Align(style.Center),
							style.Background(style.RGBA(10, 14, 24, 0.48)),
						).Children(func() {
							ui.Text(labelSig).Style(
								style.FontSize(9.5), style.FontWeight(580), style.TextColor(style.RGB(255, 255, 255)),
								style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
							)
						})
						ui.Show(sel, renderSelCheck)
					}).OnClick(func() {
						if s.prefs.Wallpaper != ref {
							s.setWallpaperPref(ref)
							s.pushPrefSavedToast(s.tr("Wallpaper"), s.tr(pr.NameKey))
						}
					})
					overlay.Tooltip(tile, s.tr(pr.NameKey), overlay.TooltipProps{})
				}

				// 4. Quick "+ Add" dashed tile
				addHovered := ui.NewSignal(false)
				addTile := ui.ButtonBase().Key("wallpaper-tile-add").Label(s.trSig("Add custom wallpaper")).Style(
					style.Width(tileW), style.Height(tileH), style.Radius(radiusControl),
					style.Align(style.Center), style.Justify(style.Center), style.Direction(style.Vertical),
					style.Gap(3), style.NoShrink(true),
					style.BorderWidth(1), style.BorderStyle(style.Dashed),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						cp := s.pal()
						return style.Of(
							style.Background(settingsGlassTint(cp, 0.34, 0.28)),
							style.BorderColor(cp.BorderStrong),
							style.Hover(style.Background(settingsGlassControlBg(cp, true)), style.BorderColor(cp.Accent)),
							cp.TransitionAttr,
						)
					}),
				)
				addTile.OnHover(func(in bool) { addHovered.Set(in) })
				addTile.Children(func() {
					ui.Icon(kubai.Plus()).Style(
						style.FontSize(14),
						style.TextColor(func() style.Color {
							cp := s.pal()
							if addHovered.Get() {
								return cp.Accent
							}
							return cp.IconMuted
						}),
					)
					ui.Text(s.trSig("Add")).Style(
						style.FontSize(10), style.FontWeight(560),
						style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextMuted })),
						style.SingleLine(true),
					)
				}).OnClick(func() {
					s.openWallpaperPicker()
				})
				overlay.Tooltip(addTile, s.tr("Choose custom wallpaper"), overlay.TooltipProps{})
			})
		})

		ui.Show(hasWP, func() {
			divider := func() {
				ui.Box().Style(
					style.Width(style.Fill), style.Height(1),
					style.Background(s.palColor(func(cp palette) style.Color { return cp.BorderSubtle })),
				)
			}

			// ── Row 2: Independent Wallpaper Background Blur Slider (0% sharp .. 100% bokeh, default 25%) ──
			divider()
			s.settingsWallpaperBlurRow(narrow)

			// ── Row 3: Foreground Text Clarity Slider (0% original .. 50% contrast+halo .. 100% + reading veil) ──
			divider()
			s.settingsWallpaperTextClarityRow(narrow)

			// ── Row 4: Wallpaper Fit Mode (Cover / Contain) ──
			divider()
			s.settingsFlatRow(s.palPeek(), s.tr("Wallpaper fit"),
				s.tr("Choose whether the wallpaper fills the entire window or fits completely inside."), false, func() {
					settingsGlassSegmented(
						s.pal,
						"wallpaper-fit-seg",
						[]string{s.tr("Fill (Cover)"), s.tr("Fit (Contain)")},
						func() int {
							if normalizeWallpaperFit(rx.wallpaperFit.Get()) == "contain" {
								return 1
							}
							return 0
						},
						func(idx int) {
							if idx == 1 {
								s.setWallpaperFitPref("contain")
								s.pushPrefSavedToast(s.tr("Wallpaper fit"), s.tr("Fit (Contain)"))
							} else {
								s.setWallpaperFitPref("cover")
								s.pushPrefSavedToast(s.tr("Wallpaper fit"), s.tr("Fill (Cover)"))
							}
						},
					)
				})
		})
	})
}

func (s *desktop) settingsWallpaperBlurRow(narrow bool) {
	c := ui.Current()
	rx := s.rxInit()

	padAttr := style.Dynamic(func() style.Attr {
		if !s.pal().Nebula {
			return style.Padding(15, 0)
		}
		return style.Padding(13, 16)
	})

	renderControls := func() {
		ui.Row().Key("wallpaper-blur-controls").Style(style.Align(style.Center), style.Gap(10), style.NoShrink(true)).Children(func() {
			sliderW := float32(168)
			if narrow {
				sliderW = 142
			}
			const padSliderX = float32(8)

			sliderSig := ui.NewSignal(float64(rx.wallpaperBlur.Peek()))
			dragging := ui.NewSignal(false)
			hovered := ui.NewSignal(false)

			ui.Watch(func() int { return rx.wallpaperBlur.Get() }, func(v, _ int) {
				if !dragging.Peek() {
					fv := float64(v)
					s.wallpaperBlurVal = fv
					if sliderSig.Peek() != fv {
						sliderSig.Set(fv)
					}
				}
			})

			applySliderVal := func(v float64, toast bool) {
				snapped := clampWallpaperBlur(int(math.Round(v/5.0)) * 5)
				s.wallpaperBlurVal = float64(snapped)
				if snapped != rx.wallpaperBlur.Peek() {
					s.setWallpaperBlurPref(snapped)
				}
				if toast {
					s.pushPrefSavedToast(s.tr("Wallpaper blur"), fmt.Sprintf("%d%%", snapped))
				}
			}

			sl := ui.SliderBase(sliderSig, 0, 100, ui.SliderOptions{Step: 5}).
				Key("wallpaper-blur-slider").
				Label(s.trSig("Wallpaper blur")).
				FocusRing(false).
				Style(
					style.Width(sliderW), style.Height(26),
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
				s.wallpaperBlurDragging = down
				if wasDragging && !down {
					snapped := clampWallpaperBlur(int(math.Round(sliderSig.Peek()/5.0)) * 5)
					sliderSig.Set(float64(snapped))
					applySliderVal(float64(snapped), true)
				}
			})
			sl.OnChange(func() {
				v := sliderSig.Peek()
				s.wallpaperBlurVal = v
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
				cp := s.palPeek()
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

				trackBg := cp.BorderStrong.Alpha(0.50)
				if cp.Dark {
					trackBg = style.RGBA(255, 255, 255, 0.14)
				}
				pt.Fill(ui.Rect{X: trackX, Y: trackY, W: trackW, H: trackH}, trackBg, trackH*0.5)

				// Calibrated default (25%) detent tick mark.
				defX := trackX + trackW*(float32(defaultWallpaperBlur)/100.0)
				tickCol := cp.TextSubtle.Alpha(0.55)
				pt.Fill(ui.Rect{X: defX - 0.75, Y: trackY - 2.5, W: 1.5, H: trackH + 5}, tickCol, 0.75)

				// Active filled portion in theme accent.
				fillW := trackW * frac
				if fillW > 1 {
					fillCol := cp.Accent
					if cp.AccentFill.A > 0 {
						fillCol = cp.AccentFill
					}
					pt.Fill(ui.Rect{X: trackX, Y: trackY, W: fillW, H: trackH}, fillCol, trackH*0.5)
				}

				// Tactile circular thumb.
				thumbD := float32(14) * thumbScale
				cx := trackX + fillW
				cy := r.Y + r.H*0.5
				thumbR := ui.Rect{X: cx - thumbD*0.5, Y: cy - thumbD*0.5, W: thumbD, H: thumbD}
				shadowCol := style.RGBA(15, 23, 42, 0.18)
				if cp.Dark {
					shadowCol = style.RGBA(0, 0, 0, 0.45)
				}
				pt.Fill(ui.Rect{X: thumbR.X, Y: thumbR.Y + 1, W: thumbR.W, H: thumbR.H}, shadowCol, thumbD*0.5)
				thumbFill := style.Hex("#FFFFFF")
				if cp.Dark {
					thumbFill = style.Hex("#F3F6FA")
				}
				pt.Fill(thumbR, thumbFill, thumbD*0.5)
				ringCol := cp.Accent.Alpha(0.45)
				if hov {
					ringCol = cp.Accent.Alpha(0.85)
				}
				pt.Border(thumbR, ringCol, 1.25, thumbD*0.5)
			})

			ui.Textf("%d%%", rx.wallpaperBlur).Style(
				style.FontSize(12.5), style.FontWeight(600),
				style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
				style.FontFeatures("tnum"), style.MinWidth(40), style.TextAlign(style.End),
				style.SingleLine(true), style.NoShrink(true),
			)

			isDefault := func() bool { return rx.wallpaperBlur.Get() == defaultWallpaperBlur }
			resetBtn := ui.ButtonBase().Key("wallpaper-blur-reset").
				Label(s.trSig("Reset wallpaper blur")).
				Disabled(isDefault).
				Style(
					style.Width(24), style.Height(24), style.Radius(radiusControl),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Dynamic(func() style.Attr {
						cp := s.pal()
						if isDefault() {
							return style.Of(style.Opacity(0.32), style.Cursor(style.CursorDefault), cp.TransitionAttr)
						}
						return style.Of(
							style.Cursor(style.CursorPointer),
							style.Background(cp.Surface),
							style.BorderWidth(1), style.BorderColor(cp.BorderSubtle),
							style.Hover(style.Background(cp.SurfaceHover), style.BorderColor(cp.BorderStrong)),
							cp.TransitionAttr,
						)
					}),
				)
			resetBtn.Children(func() {
				ui.Icon(kubai.RotateCcw()).Style(
					style.FontSize(12),
					style.TextColor(s.palColor(func(cp palette) style.Color { return cp.IconMuted })),
				)
			}).OnClick(func() {
				s.setWallpaperBlurPref(defaultWallpaperBlur)
				s.wallpaperBlurVal = float64(defaultWallpaperBlur)
				sliderSig.Set(float64(defaultWallpaperBlur))
				s.pushPrefSavedToast(s.tr("Wallpaper blur"), fmt.Sprintf("%d%%", defaultWallpaperBlur))
			})
		})
	}

	renderLabels := func() {
		colAttrs := []style.Attr{style.Gap(4)}
		if narrow {
			colAttrs = append(colAttrs, style.Width(style.Fill))
		} else {
			colAttrs = append(colAttrs, style.Grow(1), style.MinWidth(0))
		}
		ui.Column().Style(colAttrs...).Children(func() {
			ui.Text(s.trSig("Wallpaper blur")).Style(
				style.FontSize(13.5), style.FontWeight(560),
				style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
			)
			ui.Text(s.trSig("Adjust only the background wallpaper's soft-focus blur (0% sharp original, 25% default, 100% dreamy bokeh). Panel translucency is controlled by Glass transparency above.")).
				Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextMuted })))

			sysOpaque := func() bool { return c.Preferences().ReduceTransparency }
			solidGlass := func() bool { return glassIsSolid(s.pal().GlassLevel) }
			ui.Show(sysOpaque, func() {
				ui.Text(s.trSig("System Reduce Transparency is active and currently overrides glass effects.")).
					Style(style.FontSize(11.5), style.LineHeight(1.4), style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Warning })))
			}, func() {
				ui.Show(solidGlass, func() {
					ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
						ui.Text(s.trSig("Global glass transparency is at 0% (solid), hiding the wallpaper.")).
							Style(style.FontSize(11.5), style.LineHeight(1.4), style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Warning })))
						restoreBtn := ui.ButtonBase().Key("wallpaper-restore-glass").Label(s.trSig("Restore 60% glass")).Style(
							style.Height(22), style.Padding(0, 8), style.Radius(999), style.Align(style.Center),
							style.BorderWidth(1), style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								cp := s.pal()
								return style.Of(
									style.Background(cp.AccentSurface),
									style.BorderColor(cp.Accent.Alpha(0.38)),
									style.Hover(style.BorderColor(cp.Accent)),
									cp.TransitionAttr,
								)
							}),
						)
						restoreBtn.Children(func() {
							ui.Text(s.trSig("Restore 60% glass")).Style(
								style.FontSize(11), style.FontWeight(580),
								style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Accent })),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							s.setGlassTransparencyPref(defaultGlassTransparency)
							s.glassSliderVal = float64(defaultGlassTransparency)
							s.pushPrefSavedToast(s.tr("Glass transparency"), fmt.Sprintf("%d%%", defaultGlassTransparency))
						})
					})
				})
			})
		})
	}

	if narrow {
		ui.Column().Style(style.Width(style.Fill), padAttr, style.Gap(10)).Children(func() {
			renderLabels()
			renderControls()
		})
	} else {
		ui.Row().Style(style.Width(style.Fill), padAttr, style.Gap(18), style.Align(style.Center)).Children(func() {
			renderLabels()
			renderControls()
		})
	}
}

func (s *desktop) settingsWallpaperTextClarityRow(narrow bool) {
	rx := s.rxInit()

	padAttr := style.Dynamic(func() style.Attr {
		if !s.pal().Nebula {
			return style.Padding(15, 0)
		}
		return style.Padding(13, 16)
	})

	renderControls := func() {
		ui.Row().Key("wallpaper-text-clarity-controls").Style(style.Align(style.Center), style.Gap(10), style.NoShrink(true)).Children(func() {
			previewFrame := ui.Box().Key("wallpaper-text-clarity-preview").Style(
				style.Width(68), style.Height(30), style.Radius(radiusControl),
				style.BorderWidth(1), style.BorderColor(s.palColor(func(cp palette) style.Color { return cp.Border })),
				style.NoShrink(true),
			)
			wallpaperPreviewContent(previewFrame, func() {
				_ = s.pal()
			}, func(pt *ui.Painter, r ui.Rect) {
				cp := s.palPeek()
				if cp.hasWallpaper() && !pt.Preferences().ReduceTransparency && !glassIsSolid(cp.GlassLevel) {
					drawThemeBackdropRounded(pt, r, cp, 0)
					wash := cp.Canvas.Alpha(wallpaperIslandTintAlpha(cp, cp.GlassLevel) * 0.65)
					pt.Fill(r, wash, 0)
				} else {
					pt.Fill(r, cp.Canvas, 0)
				}
			}, func() {
				ui.Row().Style(style.Align(style.Center), style.Gap(4)).Children(func() {
					ui.Text("Aa").Style(style.FontSize(12.5), style.FontWeight(600), style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })), style.SingleLine(true))
					ui.Text("Bb").Style(style.FontSize(11), style.FontWeight(500), style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextSubtle })), style.SingleLine(true))
				})
			})

			sliderW := float32(156)
			if narrow {
				sliderW = 132
			}
			const padSliderX = float32(8)

			sliderSig := ui.NewSignal(float64(rx.wallpaperTextClarity.Peek()))
			dragging := ui.NewSignal(false)
			hovered := ui.NewSignal(false)

			ui.Watch(func() int { return rx.wallpaperTextClarity.Get() }, func(v, _ int) {
				if !dragging.Peek() {
					fv := float64(v)
					s.wallpaperTextClarityVal = fv
					if sliderSig.Peek() != fv {
						sliderSig.Set(fv)
					}
				}
			})

			applySliderVal := func(v float64, toast bool) {
				snapped := clampWallpaperTextClarity(int(math.Round(v/5.0)) * 5)
				s.wallpaperTextClarityVal = float64(snapped)
				if snapped != rx.wallpaperTextClarity.Peek() {
					s.setWallpaperTextClarityPref(snapped)
				}
				if toast {
					s.pushPrefSavedToast(s.tr("Text clarity"), fmt.Sprintf("%d%%", snapped))
				}
			}

			sl := ui.SliderBase(sliderSig, 0, 100, ui.SliderOptions{Step: 5}).
				Key("wallpaper-text-clarity-slider").
				Label(s.trSig("Text clarity")).
				FocusRing(false).
				Style(
					style.Width(sliderW), style.Height(26),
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
				s.wallpaperTextClarityDragging = down
				if wasDragging && !down {
					snapped := clampWallpaperTextClarity(int(math.Round(sliderSig.Peek()/5.0)) * 5)
					sliderSig.Set(float64(snapped))
					applySliderVal(float64(snapped), true)
				}
			})
			sl.OnChange(func() {
				v := sliderSig.Peek()
				s.wallpaperTextClarityVal = v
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
				cp := s.palPeek()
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

				trackBg := cp.BorderStrong.Alpha(0.50)
				if cp.Dark {
					trackBg = style.RGBA(255, 255, 255, 0.14)
				}
				pt.Fill(ui.Rect{X: trackX, Y: trackY, W: trackW, H: trackH}, trackBg, trackH*0.5)

				// Calibrated default (50%) detent tick mark.
				defX := trackX + trackW*(float32(defaultWallpaperTextClarity)/100.0)
				tickCol := cp.TextSubtle.Alpha(0.55)
				pt.Fill(ui.Rect{X: defX - 0.75, Y: trackY - 2.5, W: 1.5, H: trackH + 5}, tickCol, 0.75)

				// Active filled portion in theme accent.
				fillW := trackW * frac
				if fillW > 1 {
					fillCol := cp.Accent
					if cp.AccentFill.A > 0 {
						fillCol = cp.AccentFill
					}
					pt.Fill(ui.Rect{X: trackX, Y: trackY, W: fillW, H: trackH}, fillCol, trackH*0.5)
				}

				// Tactile circular thumb.
				thumbD := float32(14) * thumbScale
				cx := trackX + fillW
				cy := r.Y + r.H*0.5
				thumbR := ui.Rect{X: cx - thumbD*0.5, Y: cy - thumbD*0.5, W: thumbD, H: thumbD}
				shadowCol := style.RGBA(15, 23, 42, 0.18)
				if cp.Dark {
					shadowCol = style.RGBA(0, 0, 0, 0.45)
				}
				pt.Fill(ui.Rect{X: thumbR.X, Y: thumbR.Y + 1, W: thumbR.W, H: thumbR.H}, shadowCol, thumbD*0.5)
				thumbFill := style.Hex("#FFFFFF")
				if cp.Dark {
					thumbFill = style.Hex("#F3F6FA")
				}
				pt.Fill(thumbR, thumbFill, thumbD*0.5)
				ringCol := cp.Accent.Alpha(0.45)
				if hov {
					ringCol = cp.Accent.Alpha(0.85)
				}
				pt.Border(thumbR, ringCol, 1.25, thumbD*0.5)
			})

			ui.Textf("%d%%", rx.wallpaperTextClarity).Style(
				style.FontSize(12.5), style.FontWeight(600),
				style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
				style.FontFeatures("tnum"), style.MinWidth(40), style.TextAlign(style.End),
				style.SingleLine(true), style.NoShrink(true),
			)

			isDefault := func() bool { return rx.wallpaperTextClarity.Get() == defaultWallpaperTextClarity }
			resetBtn := ui.ButtonBase().Key("wallpaper-text-clarity-reset").
				Label(s.trSig("Reset text clarity")).
				Disabled(isDefault).
				Style(
					style.Width(24), style.Height(24), style.Radius(radiusControl),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Dynamic(func() style.Attr {
						cp := s.pal()
						if isDefault() {
							return style.Of(style.Opacity(0.32), style.Cursor(style.CursorDefault), cp.TransitionAttr)
						}
						return style.Of(
							style.Cursor(style.CursorPointer),
							style.Background(cp.Surface),
							style.BorderWidth(1), style.BorderColor(cp.BorderSubtle),
							style.Hover(style.Background(cp.SurfaceHover), style.BorderColor(cp.BorderStrong)),
							cp.TransitionAttr,
						)
					}),
				)
			resetBtn.Children(func() {
				ui.Icon(kubai.RotateCcw()).Style(
					style.FontSize(12),
					style.TextColor(s.palColor(func(cp palette) style.Color { return cp.IconMuted })),
				)
			}).OnClick(func() {
				s.setWallpaperTextClarityPref(defaultWallpaperTextClarity)
				s.wallpaperTextClarityVal = float64(defaultWallpaperTextClarity)
				sliderSig.Set(float64(defaultWallpaperTextClarity))
				s.pushPrefSavedToast(s.tr("Text clarity"), fmt.Sprintf("%d%%", defaultWallpaperTextClarity))
			})
		})
	}

	renderLabels := func() {
		colAttrs := []style.Attr{style.Gap(4)}
		if narrow {
			colAttrs = append(colAttrs, style.Width(style.Fill))
		} else {
			colAttrs = append(colAttrs, style.Grow(1), style.MinWidth(0))
		}
		ui.Column().Style(colAttrs...).Children(func() {
			ui.Text(s.trSig("Text clarity")).Style(
				style.FontSize(13.5), style.FontWeight(560),
				style.TextColor(s.palColor(func(cp palette) style.Color { return cp.Text })),
			)
			ui.Text(s.trSig("Deepen foreground text, reasoning narration, and metadata ink contrast over clear wallpapers without adding background glass cards (0% original, 50% default, 100% deepest ink).")).
				Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(s.palColor(func(cp palette) style.Color { return cp.TextMuted })))
		})
	}

	if narrow {
		ui.Column().Style(style.Width(style.Fill), padAttr, style.Gap(10)).Children(func() {
			renderLabels()
			renderControls()
		})
	} else {
		ui.Row().Style(style.Width(style.Fill), padAttr, style.Gap(18), style.Align(style.Center)).Children(func() {
			renderLabels()
			renderControls()
		})
	}
}
