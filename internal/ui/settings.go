package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"
)

const (
	settingsContentMaxW   float32 = 760
	settingsPageRevealDur         = 220 * time.Millisecond
	settingsSubRevealDur          = 210 * time.Millisecond
)

// settingsRevealAnim retains legacy reveal animation state fields referenced by
// struct definitions and remaining workbench callers during migration.
type settingsRevealAnim struct {
	key       string
	lastOrder int
	dir       float32
	startedAt time.Time
	active    bool
}

func (a *settingsRevealAnim) eval(now time.Time, key string, order int, dur time.Duration, reduceMotion, bypass bool) (float32, float32, time.Time) {
	if reduceMotion || bypass || now.IsZero() {
		a.key = key
		a.lastOrder = order
		a.dir = 0
		a.startedAt = time.Time{}
		a.active = false
		return 1, 0, time.Time{}
	}
	if a.key != key {
		dir := float32(1)
		if a.key != "" && order < a.lastOrder {
			dir = -1
		}
		a.key = key
		a.lastOrder = order
		a.dir = dir
		a.startedAt = now
		a.active = false
		return 1, 0, now
	}
	if !a.active {
		return 1, 0, a.startedAt
	}
	elapsed := now.Sub(a.startedAt)
	if elapsed >= dur {
		a.active = false
		return 1, 0, a.startedAt
	}
	frac := clamp01(float32(elapsed) / float32(dur))
	inv := 1 - frac
	eased := 1 - inv*inv*inv
	return eased, a.dir, a.startedAt
}

// settingsTabNavOrder returns the visual top-to-bottom order of tabs in the left Settings rail
// so switching tabs glides naturally in the direction of navigation.
func settingsTabNavOrder(tab int) int {
	switch tab {
	case 0: // Appearance
		return 0
	case 5: // Projects
		return 1
	case 11: // Archived sessions
		return 2
	case 2: // Shortcuts
		return 3
	case 1: // Agents
		return 4
	case 10: // Model Providers
		return 5
	case 9: // CLI Terminal
		return 6
	case settingsTabSandbox: // Sandbox
		return 7
	case 6: // Extensions
		return 8
	case 7: // Automation
		return 9
	case 8: // Remote Access (Relay)
		return 10
	case 4: // Usage & stats
		return 11
	case 3: // Storage
		return 12
	default: // About (settingsTabUpdates)
		return 13
	}
}

func (s *desktop) hasSettingsChildOverlay() bool {
	return s.needsConfirm ||
		s.codexQuotaResetPicker.open ||
		s.picker.open ||
		s.paletteOpen ||
		s.imageViewer.open ||
		s.handoff.open ||
		s.reviewOpen ||
		s.quotaCockpitOpen ||
		s.settingsModelPopOpen ||
		s.settingsProjectPopOpen ||
		s.settingsProjectIconPopOpen ||
		s.settingsTitleModelPopOpen ||
		s.settingsUIFontPopOpen ||
		s.settingsCodeFontPopOpen ||
		s.installMethodMenu ||
		s.settingsRuntimePopOpen ||
		s.ext.agentScopePopOpen ||
		s.mp.modelAgentPopOpen
}

func (s *desktop) settingsTabTitle() string {
	switch s.settingsTab {
	case 0:
		return s.tr("General & Appearance")
	case 1:
		return s.tr("Agent providers")
	case 2:
		return s.tr("Shortcuts")
	case 4:
		return s.tr("Usage & stats")
	case 5:
		return s.tr("Projects")
	case 6:
		return s.tr("Extensions")
	case 7:
		return s.tr("Automation")
	case 8:
		return s.tr("Remote Access")
	case 9:
		if s.isZH() {
			return "CLI 终端与 Shell"
		}
		return "CLI Terminal"
	case 10:
		return s.modelProvidersTabTitle()
	case 11:
		return s.tr("Archived sessions")
	case settingsTabSandbox:
		return s.tr("Sandbox")
	case settingsTabUpdates:
		return s.tr("About")
	default:
		return s.tr("Data & Storage")
	}
}

func (s *desktop) selectSettingsTab(idx int) {
	s.setSettingsTab(idx)
	switch idx {
	case 4:
		s.loadUsageStats()
		s.hydrateCachedQuota("")
		s.loadProviderQuotas(false)
	case 6:
		s.loadExtensions(true)
	case 7:
		s.loadComputerStatus(false)
	case 8:
		s.loadRelayStatus()
	case 9:
		s.loadCLITerminalConfig(false)
	case 10:
		s.loadProviderOAuthStatus("")
	case settingsTabSandbox:
		s.loadSandboxConfig(false)
	case settingsTabUpdates:
		s.loadUpdaterStatus()
	}
}

var settingsModalPanelAttr = style.Of(
	ui.Animate(&ui.Transition{
		Animation:    ui.Animation{Duration: 180 * time.Millisecond, Ease: motion.SoftEase},
		ExitDuration: 130 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Position:     true,
		Opacity:      true,
		Pose:         true,
	}),
	style.Enter(style.Opacity(1), style.Y(10)),
	style.Exit(style.Opacity(0), style.Y(12)),
)

func settingsModalTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return settingsModalPanelAttr
}

func (s *desktop) settingsView(narrow func() bool) {
	rx := s.rxInit()
	s.ensureSettingsInit()
	isNarrowFn := func() bool {
		return narrow != nil && narrow()
	}

	ui.Show(rx.settings.Get, func() {
		c := ui.Current()
		winSize := c.Size()
		titleBar := c.TitleBar()

		ui.Watch(rx.notice.Get, func(msg, _ string) {
			if strings.TrimSpace(msg) != "" {
				s.drainLegacyNotice()
			}
		})

		type sheetGeom struct {
			left, top, modalW, modalH, navW float32
		}
		geomMemo := ui.NewMemo(func() sheetGeom {
			sz := winSize.Get()
			bar := titleBar.Get()
			isN := isNarrowFn()
			winW, winH := sz.Width, sz.Height
			sideInset := clampF32(winW*0.038, 24, 56)
			topInset := clampF32(winH*0.036, 28, 44)
			if bar.Left > 0 {
				// Keep modal cleanly below macOS traffic lights (y = 15..27) while expanding smoothly with window size.
				topInset = max(topInset, bar.Height-8)
			}
			bottomInset := clampF32(winH*0.032, 20, 40)
			modalW := max(winW-2*sideInset, 720)
			modalH := max(winH-topInset-bottomInset, 500)
			if isN {
				topInset = max(bar.Height, 14)
				sideInset = 10
				bottomInset = 14
				modalW = max(winW-2*sideInset, 320)
				modalH = max(winH-topInset-bottomInset, 420)
			}
			navW := clampF32(modalW*0.18, 212, 256)
			return sheetGeom{
				left:   (winW - modalW) / 2,
				top:    topInset + (winH-topInset-bottomInset-modalH)/2,
				modalW: modalW,
				modalH: modalH,
				navW:   navW,
			}
		})

		ui.Overlay(func() {
			// Direct overlay children keep their transitions when Settings closes.
			ui.Box().Key("settings-dim").Style(
				style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0), style.Right(0),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					rm := s.reduceMotion()
					scrimBg := style.RGBA(24, 30, 44, 0.055)
					if p.Dark {
						scrimBg = style.RGBA(4, 6, 14, 0.30)
					}
					if glassIsSolid(p.GlassLevel) {
						if p.Nebula {
							scrimBg = nebulaModalBackdropColor(p.Dark)
						} else if p.Dark {
							scrimBg = style.RGBA(0, 0, 0, 0.56)
						} else {
							scrimBg = style.RGBA(0, 0, 0, 0.24)
						}
					}
					dim := modalScrimGlassMaterial(p, scrimBg, 0).Tint
					dimMotion := overlayFadeTransition(p, rm)
					emitModalA11ySnapshot("settings-dim", dimMotion, rm)
					return style.Of(style.Background(dim), dimMotion)
				}),
			)

			sheet := ui.Box().Key("settings-workspace").Role(ui.RoleDialog).Label(s.trSig("Settings")).Modal().
				Style(
					style.Position(style.Absolute),
					style.Radius(radiusShell),
					style.Overflow(style.Clip),
					style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						rm := s.reduceMotion()
						g := geomMemo.Get()
						sheetMotion := settingsModalTransition(p, rm)
						emitModalA11ySnapshot("settings-workspace", sheetMotion, rm)
						return style.Of(
							style.Left(g.left),
							style.Top(g.top),
							style.Width(g.modalW),
							style.Height(g.modalH),
							style.MaxWidth(g.modalW),
							style.MaxHeight(g.modalH),
							style.BorderColor(liquidGlassBorder(p)),
							style.Shadow(style.BoxShadow{X: 0, Y: 28, Blur: 84, Spread: 0, Color: liquidGlassShadow(p)}),
							sheetMotion,
						)
					}),
				).
				MaterialFunc(func() ui.Material {
					p := s.pal()
					sheetBg := p.Canvas
					if p.Dark {
						sheetBg = p.PanelOpaque
					} else if p.Mono {
						sheetBg = style.Hex("#F8F9FB")
					}
					return liquidSettingsSheetMaterial(p, sheetBg, false)
				})

			sheet.OverlayShortcut(0, ui.KeyEscape, func() {
				if !s.hasSettingsChildOverlay() {
					s.setSettingsOpen(false)
				}
			})
			sheet.OverlayShortcut(ui.Cmd, ui.KeyComma, func() {
				if !s.hasSettingsChildOverlay() {
					s.setSettingsOpen(false)
				}
			})
			sheet.OnPressOutside(func() {
				if !s.hasSettingsChildOverlay() {
					if s.hasVisibleTopNotification() {
						s.settingsOutsidePressed = true
						c.Post(func() {
							if s.settingsOutsidePressed {
								s.settingsOutsidePressed = false
								s.setSettingsOpen(false)
							}
						})
					} else {
						s.setSettingsOpen(false)
					}
				}
			})

			sheet.Children(func() {
				ui.Show(isNarrowFn, func() {
					ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0)).Children(func() {
						ui.Row().Style(
							style.Height(44), style.Padding(0, 12, 0, 16), style.Gap(8),
							style.Align(style.Center), style.NoShrink(true),
							style.BorderWidth(0, 0, 1, 0),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						).Children(func() {
							kephalBrandMarkReactive(s.pal, 15)
							ui.Text(s.trSig("Settings")).Style(
								style.FontSize(14.5), style.FontWeight(650),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true),
							)
							ui.Spacer()
							ui.Show(func() bool { return rx.settingsTab.Get() == 1 }, func() {
								lobeBtn(s.pal, "settings-probe-top", s.trSig("Refresh status"), btnOpts{
									Variant: action.Default,
									Size:    ltheme.Small,
									Icon:    kubai.RefreshCw(),
									LoadingFn: func() bool {
										_ = rx.probesRev.Get()
										return s.probing
									},
								}).OnClick(func() {
									s.refreshRuntimeStatusFromSettings(s.settingsRuntime)
								})
							})
							s.settingsCloseButton()
						})

						narrowTabs := []struct {
							idx   int
							label func() string
						}{
							{0, s.trSig("Appearance")},
							{1, s.trSig("Agents")},
							{10, func() string { _ = rx.language.Get(); return s.modelProvidersTabTitle() }},
							{9, s.trPairSig("CLI Terminal", "CLI 终端")},
							{settingsTabSandbox, s.trSig("Sandbox")},
							{6, s.trSig("Extensions")},
							{7, s.trSig("Automation")},
							{8, s.trSig("Remote Access")},
							{5, s.trSig("Projects")},
							{11, s.trSig("Archived sessions")},
							{2, s.trSig("Shortcuts")},
							{4, s.trSig("Usage & stats")},
							{3, s.trSig("Data & Storage")},
							{settingsTabUpdates, s.trSig("About")},
						}

						narrowTrack := ui.ScrollView().Key("settings-narrow-tab-track").Scrollbars(false).Style(
							style.Direction(style.Horizontal), style.Overflow(style.ScrollX),
							style.Width(style.Fill), style.Padding(0, 14), style.Gap(14),
							style.Align(style.Center), style.NoShrink(true),
							style.BorderWidth(0, 0, 1, 0),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						)
						var narrowItems []elasticPillItem
						narrowGlide := ui.NewSignal(false)
						paintNarrowBar := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
							if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
								return
							}
							pt.Fill(pr, scaleColorAlpha(s.palPeek().Accent, alpha), 0)
						}
						narrowTrack.Children(func() {
							for _, tab := range narrowTabs {
								tb := tab
								isActive := func() bool { return rx.settingsTab.Get() == tb.idx }
								btn := ui.ButtonBase().Key(fmt.Sprintf("settings-narrow-tab-%d", tb.idx)).Label(tb.label).Style(
									style.Height(34), style.Padding(0, 2), style.Align(style.Center),
									style.NoShrink(true), style.Cursor(style.CursorPointer),
									style.BorderColor(style.Transparent), style.BorderWidth(0, 0, 2, 0),
								)
								narrowItems = append(narrowItems, elasticPillItem{Key: fmt.Sprintf("%d", tb.idx), El: btn})
								paintElasticPillFallbackReactive(btn, isActive, narrowGlide.Get, 2, paintNarrowBar)
								btn.Children(func() {
									ui.Text(tb.label).Style(
										style.FontSize(12.5), style.FontWeight(500), style.SingleLine(true),
										style.TextColor(func() style.Color {
											p := s.pal()
											if isActive() {
												return p.Text
											}
											return p.TextMuted
										}),
									)
								}).OnClick(func() {
									s.selectSettingsTab(tb.idx)
								})
							}
						})
						attachElasticPillReactive(
							narrowTrack,
							"settings-narrow-tab",
							func() string { return fmt.Sprintf("%d", rx.settingsTab.Get()) },
							narrowItems,
							func() elasticPillOpts {
								p := s.pal()
								return elasticPillOpts{
									Axis:            elasticPillHorizontal,
									UnderlineHeight: 2,
									ReduceMotion:    s.reduceMotion(),
									Instant:         p.InstantTransition || s.themeWaveActive(),
								}
							},
							narrowGlide,
							paintNarrowBar,
						)
						s.settingsContent(isNarrowFn, func() float32 { return geomMemo.Get().modalW })
					})
				}, func() {
					// Desktop centered Nebula Glass modal sheet:
					// fluid left nav rail + spacious right content pane scaling with window size.
					ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Align(style.Stretch)).Children(func() {
						s.settingsNavRail(func() float32 { return geomMemo.Get().navW })

						ui.Column().Style(style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0)).Children(func() {
							// Quiet modal top strip: subtle breadcrumb + Esc close
							ui.Row().Style(style.Height(40), style.Padding(0, 12, 0, 26), style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
								ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
									ui.Text(s.trSig("Settings")).Style(
										style.FontSize(12), style.FontWeight(520),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
									ui.Icon(kubai.ChevronRight()).Style(
										style.FontSize(11.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.7) })),
										style.NoShrink(true),
									)
									ui.Text(func() string {
										_ = rx.settingsTab.Get()
										_ = rx.language.Get()
										return s.settingsTabTitle()
									}).Style(
										style.FontSize(12), style.FontWeight(580),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true),
									)
								})
								ui.Spacer()
								s.settingsCloseButton()
							})

							s.settingsContent(isNarrowFn, func() float32 {
								g := geomMemo.Get()
								return g.modalW - g.navW
							})
						})
					})
				})
			})
		})
	})
}

func (s *desktop) settingsBackButton(withLabel bool) {
	back := ui.ButtonBase().Key("close-settings").Label(s.trSig("Back to workbench")).Style(
		style.Height(28), style.Radius(radiusControl), style.Align(style.Center),
		style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			var layoutAttr style.Attr
			if withLabel {
				layoutAttr = style.Of(style.Padding(0, 8, 0, 6), style.Gap(6))
			} else {
				layoutAttr = style.Of(style.Width(28), style.Justify(style.Center))
			}
			return style.Of(
				layoutAttr,
				style.Hover(style.Background(p.SidebarRowHover)),
				p.TransitionAttr,
			)
		}),
	)
	back.Children(func() {
		ui.Icon(kubai.ArrowLeft()).Style(
			style.FontSize(15),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			style.NoShrink(true),
		)
		if withLabel {
			ui.Text(s.trSig("Back")).Style(
				style.FontSize(13), style.FontWeight(550),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				style.SingleLine(true),
			)
		}
	}).OnClick(func() { s.setSettingsOpen(false) })
}

func (s *desktop) settingsCloseButton() {
	closeBtn := ui.ButtonBase().Key("close-settings-x").Label(s.trSig("Back to workbench")).Style(
		style.Height(28), style.Padding(0, 8), style.Gap(5), style.Radius(radiusControl),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			return style.Of(
				style.Hover(style.Background(settingsGlassHoverBg(p))),
				p.TransitionAttr,
			)
		}),
	)
	closeBtn.Children(func() {
		display.Hotkey("esc", display.HotkeyProps{Compact: true, Size: ltheme.Small, Variant: display.HotkeyBorderless})
		ui.Icon(kubai.X()).Style(
			style.FontSize(14),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			style.NoShrink(true),
		)
	}).OnClick(func() { s.setSettingsOpen(false) })
}

// settingsSurfaceBase returns a guaranteed opaque RGB surface base for glass cards
// inside Settings. In Dark Nebula/Spring themes p.Surface is a low-alpha white wash
// (e.g. rgba(255,255,255,0.05)), so using it directly with higher tint alpha would
// brighten cards toward white; lifting p.PanelOpaque slightly preserves dark contrast.
func settingsSurfaceBase(p palette) style.Color {
	if !p.Dark {
		if p.SurfaceRaised.A >= 200 {
			return p.SurfaceRaised
		}
		return style.Hex("#FFFFFF")
	}
	if p.Surface.A >= 200 {
		return p.Surface
	}
	return frostedOpaqueFallback(p.PanelOpaque).Mix(style.Hex("#FFFFFF"), 0.06)
}

func settingsRailBase(p palette) style.Color {
	if p.Sidebar.A >= 200 {
		return p.Sidebar
	}
	if p.Dark {
		return frostedOpaqueFallback(p.PanelOpaque).Mix(p.Canvas, 0.45)
	}
	return frostedOpaqueFallback(p.PanelOpaque)
}

func settingsGlassTint(p palette, lightAlpha, darkAlpha float32) style.Color {
	base := settingsSurfaceBase(p)
	a := lightAlpha
	if p.Dark {
		a = darkAlpha
	}
	return base.Alpha(scaleGlassTint(a, p.GlassLevel))
}

// settingsGlassCardMaterial returns the unified Tier-2 optical silk frosted glass surface
// shared by every card across Settings (Appearance, Agents, Shortcuts, Storage, Usage Cockpit,
// and Projects). Scales cleanly with GlassLevel and keeps scrolling locked at 120 FPS.
func settingsGlassCardMaterial(p palette) frostedMaterial {
	return translucentGlassMaterial(p, settingsSurfaceBase(p), 0.50, 0.44)
}

// settingsGlassCardBorder returns a crystalline glass hairline rim matching the Liquid Glass sheet.
func settingsGlassCardBorder(p palette) style.Color {
	if glassIsSolid(p.GlassLevel) {
		return p.Border
	}
	if p.Dark {
		return p.Border.Mix(style.RGBA(255, 255, 255, 0.24), 0.34)
	}
	return p.Border.Mix(style.RGBA(255, 255, 255, 0.78), 0.38)
}

func settingsGlassCardShadow(p palette) style.Color {
	if p.Dark {
		return style.RGBA(0, 0, 0, 0.26)
	}
	return style.RGBA(18, 28, 42, 0.045)
}

func settingsGlassControlBg(p palette, hovered bool) style.Color {
	if hovered {
		return settingsGlassTint(p, 0.84, 0.64)
	}
	return settingsGlassTint(p, 0.64, 0.48)
}

// settingsGlassHoverBg returns a luminous translucent glass highlight for hovered rows,
// pills, and icon buttons on frosted/Liquid Glass surfaces (avoiding muddy opaque fills).
func settingsGlassHoverBg(p palette) style.Color {
	if glassIsSolid(p.GlassLevel) {
		return p.SurfaceHover
	}
	if p.Dark {
		return style.RGBA(255, 255, 255, 0.085)
	}
	return style.Hex("#FFFFFF").Alpha(0.60)
}

// settingsGlassHoverBorder returns a crystalline specular rim paired with settingsGlassHoverBg.
func settingsGlassHoverBorder(p palette) style.Color {
	if glassIsSolid(p.GlassLevel) {
		return p.BorderSubtle
	}
	if p.Dark {
		return style.RGBA(255, 255, 255, 0.15)
	}
	return p.Border.Mix(style.Hex("#FFFFFF"), 0.52)
}

func settingsGlassTrackBg(p palette) style.Color {
	return settingsGlassTint(p, 0.34, 0.30)
}

func settingsGlassActivePillBg(p palette) style.Color {
	if p.Dark {
		if p.Mono {
			return style.RGBA(255, 255, 255, 0.13)
		}
		return p.AccentSurface
	}
	return style.RGBA(255, 255, 255, scaleGlassTint(0.76, p.GlassLevel))
}

// settingsGlassButton renders a cohesive translucent frosted-glass button or capsule
// inside Settings headers and cards (replacing flat opaque white controls).
func settingsGlassButton[P paletteValue, S ui.StringValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal P,
	key string,
	label S,
	icon *ui.SVG,
	pill bool,
	loading B1,
	disabled B2,
	onClick func(),
) ui.Element {
	c := ui.Current()
	rad := radiusControl
	padX := float32(10)
	if pill {
		padX = 11
	}
	isLoading := func() bool { return readBool(loading) }
	isDisabled := func() bool { return readBool(disabled) }
	isInert := func() bool { return isDisabled() || isLoading() }
	hovered := ui.NewSignal(false)

	btn := ui.ButtonBase().Key(key).Label(label).Disabled(isInert).Style(
		style.Height(28), style.Padding(0, padX), style.Gap(5.5), style.Radius(rad),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := readPalette(pal)
			dis := isDisabled()
			load := isLoading()
			if dis {
				return style.Of(
					style.Opacity(0.45),
					style.Cursor(style.CursorNotAllowed),
					style.Background(settingsGlassTint(p, 0.44, 0.36)),
					style.BorderColor(p.BorderSubtle),
					p.TransitionAttr,
				)
			}
			var sh style.Attr
			if !glassIsSolid(p.GlassLevel) {
				sh = style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 4, Spread: 0, Color: settingsGlassCardShadow(p)})
			}
			if load {
				return style.Of(
					style.Cursor(style.CursorDefault),
					style.Background(settingsGlassControlBg(p, false)),
					style.BorderColor(settingsGlassCardBorder(p)),
					sh,
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Cursor(style.CursorPointer),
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
	btn.OnHover(func(in bool) { hovered.Set(in) })
	btn.Children(func() {
		ui.Show(isLoading, func() {
			paintSpinningIcon(
				key+"-spin",
				kubai.LoaderCircle(),
				12.5, 12.5,
				func() style.Color { return readPalette(pal).Accent },
				850*time.Millisecond,
				func() bool {
					p := readPalette(pal)
					return p.ReduceMotion || c.Preferences().ReduceMotion
				},
			)
		}, func() {
			if icon != nil {
				ui.Icon(icon).Style(
					style.FontSize(12.5),
					style.NoShrink(true),
					style.TextColor(func() style.Color {
						p := readPalette(pal)
						if hovered.Get() && !isInert() {
							return p.Accent
						}
						return p.IconMuted
					}),
				)
			}
		})
		ui.Text(label).Style(
			style.FontSize(12), style.FontWeight(540), style.SingleLine(true),
			style.TextColor(func() style.Color {
				p := readPalette(pal)
				if hovered.Get() || isLoading() {
					return p.Text
				}
				return p.Text.Mix(p.TextMuted, 0.20)
			}),
		)
	})
	if onClick != nil {
		btn.OnClick(func() {
			if !ui.Untrack(isInert) {
				onClick()
			}
		})
	}
	return btn
}

func (s *desktop) settingsNavRail(navW func() float32) {
	rx := s.rxInit()
	type navEntry struct {
		idx   int
		label func() string
		icon  *ui.SVG
		meta  func() string
	}
	type navGroup struct {
		title func() string
		items []navEntry
	}
	groups := []navGroup{
		{
			title: s.trSig("App"),
			items: []navEntry{
				{idx: 0, label: s.trSig("General & Appearance"), icon: kubai.Palette()},
				{idx: 5, label: s.trSig("Projects"), icon: kubai.PanelsTopLeft()},
				{idx: 11, label: s.trSig("Archived sessions"), icon: kubai.Archive(), meta: func() string {
					_ = rx.archivedRev.Get()
					_ = rx.threads.Get()
					_ = rx.prefsRev.Get()
					return s.archivedNavBadge()
				}},
				{idx: 2, label: s.trSig("Shortcuts"), icon: kubai.Keyboard()},
			},
		},
		{
			title: s.trSig("Agents"),
			items: []navEntry{
				{idx: 1, label: s.trSig("Agent providers"), icon: kubai.Bot()},
				{idx: 10, label: func() string { _ = rx.language.Get(); return s.modelProvidersTabTitle() }, icon: kubai.Layers(), meta: func() string {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					return s.modelProvidersNavBadge()
				}},
				{idx: 9, label: s.trPairSig("CLI Terminal", "CLI 终端"), icon: kubai.Terminal()},
				{idx: settingsTabSandbox, label: s.trSig("Sandbox"), icon: kubai.ShieldCheck(), meta: s.sandboxNavBadge},
				{idx: 6, label: s.trSig("Extensions"), icon: kubai.Blocks()},
				{idx: 7, label: s.trSig("Automation"), icon: kubai.Monitor(), meta: func() string {
					_ = rx.computerRev.Get()
					_ = rx.settingsRev.Get()
					_ = rx.language.Get()
					return s.computerNavBadge()
				}},
				{idx: 8, label: s.trSig("Remote Access"), icon: kubai.Wifi(), meta: func() string {
					_ = rx.relayRev.Get()
					_ = rx.settingsRev.Get()
					_ = rx.language.Get()
					return s.relayNavBadge()
				}},
				{idx: 4, label: s.trSig("Usage & stats"), icon: kubai.BarChart()},
				{idx: 3, label: s.trSig("Data & Storage"), icon: kubai.HardDrive()},
				{idx: settingsTabUpdates, label: s.trSig("About"), icon: kubai.Info(), meta: s.updaterNavBadge},
			},
		},
	}

	ui.Column().Key("settings-nav-rail").Style(
		style.Width(navW), style.NoShrink(true), style.Height(style.Fill),
		style.BorderWidth(0, 1, 0, 0),
		style.BorderColor(func() style.Color {
			p := s.pal()
			if !p.Nebula {
				return p.BorderSubtle
			}
			return p.SidebarBorder
		}),
	).MaterialFunc(func() ui.Material {
		p := s.pal()
		return translucentGlassMaterial(p, settingsRailBase(p), 0.48, 0.46)
	}).Children(func() {
		// Modal sheet title header
		ui.Row().Style(style.Height(50), style.Padding(0, 14, 0, 16), style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			kephalBrandMarkReactive(s.pal, 16)
			ui.Text(s.trSig("Settings")).Style(
				style.FontSize(14.5), style.FontWeight(650),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true),
			)
		})

		// Grouped navigation list (compact 2 groups, shared vertical elastic selection pill)
		ui.ScrollView().Key("settings-nav-scroll").Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill)).ScrollbarInsets(style.Pad(2, 2, 2, 0)).Children(func() {
			navTrack := ui.Column().Key("settings-nav-track").Style(style.Width(style.Fill), style.Padding(4, 10, 14, 10), style.Gap(14))
			var navItems []elasticPillItem
			navGlide := ui.NewSignal(false)
			paintNavPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
				if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
					return
				}
				p := s.palPeek()
				rad := min(radiusControl, min(pr.W, pr.H)*0.5)
				if p.Nebula {
					paintLiquidActivePill(pt, pr, rad, p, alpha)
					return
				}
				pt.Fill(pr, scaleColorAlpha(p.SidebarRowSelected, alpha), rad)
			}
			navTrack.Children(func() {
				for _, g := range groups {
					grp := g
					ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
						ui.Text(grp.title).Style(
							style.FontSize(11), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.Padding(0, 10, 5, 10),
						)
						for _, it := range grp.items {
							entry := it
							isActive := func() bool { return rx.settingsTab.Get() == entry.idx }
							btn := ui.ButtonBase().Key(fmt.Sprintf("settings-nav-%d", entry.idx)).Label(entry.label).Style(
								style.Width(style.Fill), style.Height(34), style.Padding(0, 10), style.Gap(9),
								style.Radius(radiusControl), style.Justify(style.Start), style.Align(style.Center),
								style.Cursor(style.CursorPointer), style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									tr := p.TransitionAttr
									if s.reduceMotion() {
										tr = style.Attr{}
									}
									if isActive() {
										return style.Of(
											style.Background(style.Transparent),
											style.BorderColor(style.Transparent),
											tr,
										)
									}
									return style.Of(
										style.Background(style.Transparent),
										style.BorderColor(style.Transparent),
										style.Hover(
											style.Background(settingsGlassHoverBg(p)),
											style.BorderColor(settingsGlassHoverBorder(p)),
										),
										tr,
									)
								}),
							)
							navItems = append(navItems, elasticPillItem{Key: fmt.Sprintf("%d", entry.idx), El: btn})
							paintElasticPillFallbackReactive(btn, isActive, navGlide.Get, 0, paintNavPill)
							btn.Children(func() {
								ui.Icon(entry.icon).Style(
									style.FontSize(15), style.NoShrink(true),
									style.TextColor(func() style.Color {
										p := s.pal()
										if isActive() {
											if p.Nebula {
												return p.Accent
											}
											return p.Text
										}
										return p.IconMuted
									}),
								)
								ui.Text(entry.label).Style(
									style.FontSize(13), style.FontWeight(500),
									style.SingleLine(true), style.Grow(1), style.MinWidth(0),
									style.TextColor(func() style.Color {
										p := s.pal()
										if isActive() {
											return p.Text
										}
										return p.TextMuted
									}),
								)
								if entry.meta != nil {
									ui.Show(func() bool { return entry.meta() != "" }, func() {
										ui.Text(entry.meta).Style(
											style.Font(func() string { return s.pal().CodeFont }),
											style.FontFeatures("tnum"),
											style.FontSize(11),
											style.TextColor(func() style.Color {
												p := s.pal()
												if isActive() && p.Nebula {
													return p.Accent
												}
												return p.TextSubtle
											}),
											style.SingleLine(true),
											style.NoShrink(true),
										)
									})
								}
							}).OnClick(func() {
								s.selectSettingsTab(entry.idx)
							})
						}
					})
				}
			})
			attachElasticPillReactive(
				navTrack,
				"settings-nav",
				func() string { return fmt.Sprintf("%d", rx.settingsTab.Get()) },
				navItems,
				func() elasticPillOpts {
					p := s.pal()
					return elasticPillOpts{
						Axis:            elasticPillVertical,
						MaxCrossSqueeze: 0.05,
						ReduceMotion:    s.reduceMotion(),
						Instant:         p.InstantTransition || s.themeWaveActive(),
					}
				},
				navGlide,
				paintNavPill,
			)
		})

		// Quiet modal footer mirroring main sidebar appearance toggle
		ui.Row().Style(
			style.NoShrink(true), style.Height(44),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.Padding(0, 10), style.Gap(4), style.Align(style.Center),
			style.BorderWidth(1, 0, 0, 0),
		).Children(func() {
			s.settingsBackButton(true)
			ui.Spacer()
			themeTip := func() string {
				_ = rx.language.Get()
				if s.pal().Dark {
					return s.tr("Switch to light mode")
				}
				return s.tr("Switch to dark mode")
			}
			sidebarIconBtn(s.pal, "settings-toggle-appearance", themeTip, "", kubai.Contrast(), false, false).
				OnClick(func() {
					if s.palPeek().Dark {
						s.setAppearancePref("light")
						s.pushPrefSavedToast(s.tr("Appearance"), s.tr("Light"))
					} else {
						s.setAppearancePref("dark")
						s.pushPrefSavedToast(s.tr("Appearance"), s.tr("Dark"))
					}
				})
		})
	})
}

func (s *desktop) settingsContent(narrow func() bool, paneW func() float32) {
	c := ui.Current()
	rx := s.rxInit()

	ui.Watch(rx.settingsTab.Get, func(tab, _ int) {
		if tab != 4 && s.quotaCockpitOpen {
			// Allow Usage Cockpit gauges & 14-day bars to replay cleanly when re-entering Tab 4.
			s.setQuotaCockpitOpen(false)
		}
		if tab == 1 {
			if now := c.Now(); now.After(s.settingsQuotaEntered) {
				s.settingsQuotaEntered = now
			}
		}
	})

	padX := func() float32 {
		if narrow != nil && narrow() {
			return 16
		}
		return clampF32(paneW()*0.032, 24, 44)
	}
	maxW := func() float32 {
		innerW := max(paneW()-2*padX(), 480)
		switch rx.settingsTab.Get() {
		case 4:
			return min(innerW, float32(1280))
		case 10:
			return min(innerW, float32(980))
		case 1, 6:
			return min(innerW, float32(1080))
		default:
			return min(innerW, float32(980))
		}
	}

	const (
		topPad     float32 = 2
		sectionGap float32 = 16
	)

	isFullHeightMP := func() bool {
		_ = rx.mpRev.Get()
		if rx.settingsTab.Get() != 10 || (narrow != nil && narrow()) {
			return false
		}
		return !s.mp.wizardOpen || s.mp.wizardStep == 3
	}

	content := ui.Column().Style(style.Grow(1), style.Height(style.Fill), style.MinHeight(0), style.MinWidth(0), style.Overflow(style.Clip))
	content.Children(func() {
		// Desktop Model Providers split workbench uses a bounded full-height flex stage so
		// left provider rail and right virtualized model cards fill 100% of available height
		// without nested scrollbars or mid-screen clipping.
		ui.Show(isFullHeightMP, func() {
			ui.Column().Key("settings-stage-wrap-10").Style(
				style.Grow(1), style.Height(style.Fill), style.MinHeight(0), style.MinWidth(0),
				style.Width(style.Fill), style.Align(style.Center),
				style.Dynamic(func() style.Attr {
					px := padX()
					return style.Padding(topPad, px, 16, px)
				}),
			).Children(func() {
				stage := ui.Column().Key("settings-stage-10").Style(
					style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Gap(12),
					style.Dynamic(func() style.Attr {
						mw := maxW()
						return style.Of(style.Width(mw), style.MaxWidth(mw))
					}),
				)
				s.applyTabContentReveal(
					stage,
					"settings-page-10",
					func() string { return fmt.Sprintf("tab:%d", rx.settingsTab.Get()) },
					func() int { return settingsTabNavOrder(rx.settingsTab.Get()) },
					settingsPageRevealDur,
					14,
					false,
					s.reduceMotion,
				)
				stage.Children(func() {
					s.settingsModelProvidersPage(s.palPeek(), false)
				})
			})
			ui.Dynamic(func() {
				s.settingsModelProvidersFooter(s.palPeek(), padX(), maxW())
			})
		}, func() {
			scrollState := ui.NewScrollState()
			ui.Watch(rx.settingsTab.Get, func(tab, prev int) {
				if tab != prev {
					scrollState.ScrollTo(0, 0)
				}
			})
			ui.ScrollView().Key("settings-scroll").TrackScroll(scrollState).Style(
				style.Grow(1), style.Height(style.Fill), style.MinHeight(0), style.MinWidth(0), style.Width(style.Fill),
			).ScrollbarInsets(style.Pad(4, 2, 8, 0)).Children(func() {
				ui.Column().Style(
					style.Width(style.Fill), style.Align(style.Center),
					style.Dynamic(func() style.Attr {
						px := padX()
						return style.Padding(topPad, px, 24, px)
					}),
				).Children(func() {
					stage := ui.Column().Key("settings-stage").Style(
						style.Width(style.Fill), style.MinWidth(0), style.Gap(sectionGap),
						style.MaxWidth(maxW),
					)
					s.applyTabContentReveal(
						stage,
						"settings-page-reveal",
						func() string { return fmt.Sprintf("tab:%d", rx.settingsTab.Get()) },
						func() int { return settingsTabNavOrder(rx.settingsTab.Get()) },
						settingsPageRevealDur,
						14,
						narrow != nil && ui.Untrack(narrow),
						s.reduceMotion,
					)
					stage.Children(func() {
						ui.Dynamic(func() {
							tab := rx.settingsTab.Get()
							ui.Column().Key(fmt.Sprintf("settings-stage-%d", tab)).Style(
								style.Width(style.Fill), style.MinWidth(0), style.Gap(sectionGap),
							).Children(func() {
								switch tab {
								case 0:
									s.settingsAppearancePage(narrow)
								case 1:
									s.settingsRuntimesPage(narrow)
								case 2:
									s.settingsShortcutsPage()
								case 4:
									s.settingsUsagePage(narrow)
								case 5:
									s.settingsProjectsPage()
								case 6:
									s.settingsExtensionsPage(narrow)
								case 7:
									s.settingsAutomationPage(narrow)
								case 8:
									s.settingsRelayPage(narrow)
								case 9:
									s.settingsCLITerminalPage(narrow, maxW)
								case 10:
									ui.Dynamic(func() {
										s.settingsModelProvidersPage(s.palPeek(), narrow != nil && narrow())
									})
								case 11:
									s.settingsArchivedPage(narrow)
								case settingsTabSandbox:
									s.settingsSandboxPage(narrow)
								case settingsTabUpdates:
									s.settingsUpdatesPage(narrow)
								default:
									s.settingsStoragePage()
								}
							})
						})
					})
				})
			})
			ui.Show(func() bool {
				if rx.settingsTab.Get() != 1 {
					return false
				}
				_ = rx.extRev.Get()
				_ = rx.settingsRev.Get()
				rt := rx.settingsRuntime.Get()
				if rt == "" {
					rt = s.settingsRuntime
				}
				return !(rt == "pi" && s.ext.piRuntimeSubTab != 0 && !s.settingsDirty())
			}, func() {
				s.settingsRuntimesFooter(padX, maxW)
			})
			ui.Show(func() bool { return rx.settingsTab.Get() == 10 }, func() {
				ui.Dynamic(func() {
					s.settingsModelProvidersFooter(s.palPeek(), padX(), maxW())
				})
			})
		})
	})
}

// --- Shared Section Primitives (unified Nebula glass cards / classic editorial rows) ---

func (s *desktop) settingsPageHeader(_ palette, title, subtitle string, trailing func()) {
	s.settingsPageHeaderReactive(func() string { return title }, func() string { return subtitle }, trailing)
}

func (s *desktop) settingsPageHeaderReactive(title, subtitle func() string, trailing func()) {
	align := style.End
	if subtitle == nil {
		align = style.Center
	}
	ui.Row().Style(style.Width(style.Fill), style.Align(align), style.Gap(16), style.NoShrink(true)).Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(5)).Children(func() {
			ui.Text(title).Style(
				style.FontSize(20), style.FontWeight(650),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			if subtitle != nil {
				ui.Show(func() bool { return subtitle() != "" }, func() {
					ui.Text(subtitle).Style(
						style.FontSize(12.5), style.LineHeight(1.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				})
			}
		})
		if trailing != nil {
			trailing()
		}
	})
}

// settingsFlatGroup renders a unified frosted-glass section group across all Settings tabs.
func (s *desktop) settingsFlatGroup(_ palette, title string, build func()) {
	if title == "" {
		s.settingsFlatGroupReactive(nil, build)
		return
	}
	s.settingsFlatGroupReactive(func() string { return title }, build)
}

func (s *desktop) settingsFlatGroupReactive(title func() string, build func()) {
	ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
		if title != nil {
			ui.Show(func() bool { return title() != "" }, func() {
				ui.Text(title).Style(
					style.FontSize(12), style.FontWeight(620),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.Padding(0, 4),
				)
			})
		}
		ui.Column().Style(
			style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
			style.BorderWidth(1),
			style.BorderColor(s.palColor(settingsGlassCardBorder)),
			style.Shadow(func() style.BoxShadow {
				return style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(s.pal())}
			}),
		).MaterialFunc(func() ui.Material {
			return settingsGlassCardMaterial(s.pal())
		}).Children(build)
	})
}

// settingsFlatRow renders a single horizontal setting row inside settingsFlatGroup.
func (s *desktop) settingsFlatRow(_ palette, title, desc string, dividerBelow bool, control func()) {
	var descFn func() string
	if desc != "" {
		descFn = func() string { return desc }
	}
	s.settingsFlatRowReactive(
		func() string { return title },
		descFn,
		func() bool { return dividerBelow },
		control,
	)
}

func (s *desktop) settingsFlatRowReactive(title, desc func() string, dividerBelow func() bool, control func()) {
	ui.Column().Style(style.Width(style.Fill)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Padding(13, 16), style.Gap(18), style.Align(style.Center)).Children(func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
				ui.Text(title).Style(
					style.FontSize(13.5), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
				if desc != nil {
					ui.Show(func() bool { return desc() != "" }, func() {
						ui.Text(desc).Style(
							style.FontSize(12), style.LineHeight(1.45),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					})
				}
			})
			if control != nil {
				control()
			}
		})
		if dividerBelow != nil {
			ui.Show(dividerBelow, func() {
				ui.Box().Style(
					style.Width(style.Fill), style.Height(1),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				)
			})
		}
	})
}

func (s *desktop) settingsBoxGroup(p palette, title string, fn func()) {
	s.settingsFlatGroup(p, title, fn)
}

func (s *desktop) settingsBoxRow(_ palette, title, desc string, divider bool, resetFn, control func()) {
	var descFn func() string
	if desc != "" {
		descFn = func() string { return desc }
	}
	s.settingsBoxRowReactive(
		func() string { return title },
		descFn,
		func() bool { return divider },
		resetFn,
		control,
	)
}

func (s *desktop) settingsBoxRowReactive(title, desc func() string, divider func() bool, resetFn, control func()) {
	row := ui.Row().Style(
		style.Width(style.Fill), style.Padding(11, 16), style.Gap(16), style.Align(style.Center),
		style.Dynamic(func() style.Attr {
			if divider != nil && divider() {
				return style.Of(
					style.BorderWidth(0, 0, 1, 0),
					style.BorderColor(s.pal().BorderSubtle),
				)
			}
			return style.Attr{}
		}),
	)
	row.Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
			ui.Text(title).Style(
				style.FontSize(13.5), style.FontWeight(580),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			if desc != nil {
				ui.Show(func() bool { return desc() != "" }, func() {
					ui.Text(desc).Style(
						style.FontSize(12), style.LineHeight(1.45),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				})
			}
		})
		ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			if resetFn != nil {
				resetFn()
			}
			if control != nil {
				control()
			}
		})
	})
}

func (s *desktop) settingsResetIconButton(_ palette, key, label string, onClick func()) {
	s.settingsResetIconButtonReactive(key, func() string { return label }, onClick)
}

func (s *desktop) settingsResetIconButtonReactive(key string, label func() string, onClick func()) {
	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Width(26), style.Height(26), style.Radius(radiusControl),
		style.Align(style.Center), style.Justify(style.Center),
		style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			return style.Of(
				style.Hover(style.Background(settingsGlassHoverBg(p))),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		ui.Icon(kubai.Undo2()).Style(
			style.FontSize(13.5),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
		)
	}).OnClick(onClick)
	overlay.Tooltip(btn, label, overlay.TooltipProps{})
}
