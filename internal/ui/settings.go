package ui

import (
	"fmt"
	"time"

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

// settingsRevealAnim drives deterministic directional 0->1 cubic ease-out transitions
// for Settings pages and sub-views (provider tabs, project selector, extension tabs),
// settling strictly to 0 FPS once complete or under ReduceMotion / theme waves.
type settingsRevealAnim struct {
	key       string
	lastOrder int
	dir       float32
	startedAt time.Time
	active    bool
}

func (a *settingsRevealAnim) eval(c *ui.Context, key string, order int, dur time.Duration, reduceMotion, bypass bool) (float32, float32, time.Time) {
	if reduceMotion || bypass {
		a.key = key
		a.lastOrder = order
		a.dir = 0
		a.startedAt = time.Time{}
		a.active = false
		return 1, 0, time.Time{}
	}
	now := c.Now()
	if a.key != key {
		dir := float32(1)
		if a.key != "" && order < a.lastOrder {
			dir = -1
		}
		a.key = key
		a.lastOrder = order
		a.dir = dir
		a.startedAt = now
		a.active = true
		c.AnimationFrame()
		return 0, dir, now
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
	c.AnimationFrame()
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
	case 2: // Shortcuts
		return 2
	case 1: // Agents
		return 3
	case 10: // Model Providers
		return 4
	case 9: // CLI Terminal
		return 5
	case 6: // Extensions
		return 6
	case 7: // Automation
		return 7
	case 8: // Remote Access (Relay)
		return 8
	case 4: // Usage & stats
		return 9
	default: // Storage (3)
		return 10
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
	default:
		return s.tr("Data & Storage")
	}
}

func settingsModalTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return ui.ElementTransition{
		Duration:     180 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 130 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Position:     true,
		Enter:        &ui.Motion{Opacity: 1, Y: 10},
		Exit:         &ui.Motion{Opacity: 1, Y: 6},
	}
}

func overlayFadeTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return ui.ElementTransition{
		Duration:     160 * time.Millisecond,
		Ease:         ui.EaseOut,
		ExitDuration: 120 * time.Millisecond,
		ExitEase:     ui.EaseIn,
		Enter:        &ui.Motion{Opacity: 0},
		Exit:         &ui.Motion{Opacity: 0},
	}
}

func (s *desktop) settingsView(c *ui.Context, p palette, narrow bool) {
	s.ensureSettingsInit()
	s.drainLegacyNotice()
	bar := c.TitleBar()
	winW, winH := c.Size()
	reduceMotion := p.ReduceMotion || c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	scrimBg := ui.RGBA(24, 28, 42, 0.14)
	if p.Dark {
		scrimBg = ui.RGBA(4, 6, 14, 0.30)
	}
	if glassIsSolid(p.GlassLevel) {
		if p.Nebula {
			scrimBg = nebulaModalBackdropColor(p.Dark)
		} else if p.Dark {
			scrimBg = ui.RGBA(0, 0, 0, 0.56)
		} else {
			scrimBg = ui.RGBA(0, 0, 0, 0.36)
		}
	}

	sheetBg := p.Canvas
	if p.Dark {
		sheetBg = p.PanelOpaque
	}
	sheetBorder := liquidGlassBorder(p)

	sideInset := clampF32(winW*0.038, 24, 56)
	topInset := clampF32(winH*0.036, 28, 44)
	if bar.Left > 0 {
		// Keep modal cleanly below macOS traffic lights (y = 15..27) while expanding smoothly with window size.
		topInset = max(topInset, bar.Height-8)
	}
	bottomInset := clampF32(winH*0.032, 20, 40)
	modalW := max(winW-2*sideInset, 720)
	modalH := max(winH-topInset-bottomInset, 500)
	sheetRadius := float32(18)
	if narrow {
		topInset = max(bar.Height, 14)
		sideInset = 10
		bottomInset = 14
		modalW = max(winW-2*sideInset, 320)
		modalH = max(winH-topInset-bottomInset, 420)
		sheetRadius = 16
	}
	navW := clampF32(modalW*0.18, 212, 256)

	ui.Overlay(c.Key("settings-modal"), func() {
		// Direct overlay children keep their transitions when Settings closes.
		dim := modalScrimGlassMaterial(p, scrimBg, 0).Tint
		dimMotion := overlayFadeTransition(p, reduceMotion)
		emitModalA11ySnapshot("settings-dim", dimMotion, reduceMotion)
		ui.Box(c.Key("settings-dim")).Absolute().Top(0).Bottom(0).Left(0).Right(0).
			Background(dim).
			Transition(dimMotion)
		sheetMotion := settingsModalTransition(p, reduceMotion)
		if !reduceMotion && sheetMotion.Exit != nil {
			sheetMotion.Exit = &ui.Motion{Opacity: 0, Y: 12}
		}
		emitModalA11ySnapshot("settings-workspace", sheetMotion, reduceMotion)
		sheet := ui.Box(c.Key("settings-workspace")).Role(ui.RoleDialog).Label(s.tr("Settings")).
			Absolute().Left((winW-modalW)/2).Top(topInset+(winH-topInset-bottomInset-modalH)/2).Modal().
			Width(modalW).Height(modalH).MaxWidth(modalW).MaxHeight(modalH).
			Radius(sheetRadius).Clip().
			Material(liquidSettingsSheetMaterial(p, sheetBg, s.themeWave.active)).
			Border(1, sheetBorder).
			Shadow(0, 28, 84, 0, liquidGlassShadow(p)).
			Transition(sheetMotion)
		if !s.hasSettingsChildOverlay() && (sheet.OverlayShortcut(0, ui.KeyEscape) || sheet.OverlayShortcut(ui.Cmd, ui.KeyComma)) {
			s.settings = false
		}
		if !s.hasSettingsChildOverlay() && sheet.PressedOutside() {
			if s.hasVisibleTopNotification() {
				s.settingsOutsidePressed = true
			} else {
				s.settings = false
			}
		}

		sheet.Children(func() {
			if narrow {
				ui.Column(c).Fill().MinWidth(0).MinHeight(0).Children(func() {
					ui.Row(c).Height(44).Padding(0, 12, 0, 16).Gap(8).AlignItems(ui.Center).Shrink(0).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
						vortexBrandMark(c, p, 15)
						ui.Text(c, s.tr("Settings")).FontSize(14.5).FontWeight(650).TextColor(p.Text).SingleLine()
						ui.Spacer(c)
						if s.settingsTab == 1 {
							lobeBtn(c, p, "settings-probe-top", s.tr("Refresh status"), btnOpts{
								Variant: action.Default,
								Size:    ltheme.Small,
								Icon:    kubai.RefreshCw(),
								Loading: s.probing,
							}).OnClick(func() {
								s.refreshRuntimeStatusFromSettings(s.settingsRuntime)
							})
						}
						s.settingsCloseButton(c, p)
					})
					narrowTabs := []struct {
						idx   int
						label string
					}{
						{0, s.tr("Appearance")},
						{1, s.tr("Agents")},
						{10, s.modelProvidersTabTitle()},
						{9, func() string {
							if s.isZH() {
								return "CLI 终端"
							}
							return "CLI Terminal"
						}()},
						{6, s.tr("Extensions")},
						{7, s.tr("Automation")},
						{8, s.tr("Remote Access")},
						{5, s.tr("Projects")},
						{2, s.tr("Shortcuts")},
						{4, s.tr("Usage & stats")},
						{3, s.tr("Data & Storage")},
					}
					narrowTrack := ui.Row(c.Key("settings-narrow-tab-track")).FillWidth().Padding(0, 14).Gap(14).AlignItems(ui.Center).Shrink(0).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
					var narrowItems []elasticPillItem
					var narrowGlide bool
					paintNarrowBar := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
						if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
							return
						}
						pt.Fill(pr, scaleColorAlpha(p.Accent, alpha), 0)
					}
					narrowTrack.Children(func() {
						for _, tab := range narrowTabs {
							tb := tab
							active := s.settingsTab == tb.idx
							btn := ui.ButtonBase(c.Key(fmt.Sprintf("settings-narrow-tab-%d", tb.idx))).Label(tb.label).
								Height(34).Padding(0, 2).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).
								BorderWidth(0, 0, 2, 0).BorderColor(ui.Transparent)
							narrowItems = append(narrowItems, elasticPillItem{Key: fmt.Sprintf("%d", tb.idx), El: btn})
							if active {
								paintElasticPillFallback(btn, &narrowGlide, 2, paintNarrowBar)
							}
							txtCol := p.TextMuted
							if active {
								txtCol = p.Text
							}
							btn.Children(func() {
								ui.Text(c, tb.label).FontSize(12.5).FontWeight(500).TextColor(txtCol).SingleLine()
							}).OnClick(func() {
								s.settingsTab = tb.idx
								if tb.idx == 4 {
									s.loadUsageStats()
									s.probe()
								} else if tb.idx == 6 {
									s.loadExtensions(true)
								} else if tb.idx == 7 {
									s.loadComputerStatus(false)
								} else if tb.idx == 8 {
									s.loadRelayStatus()
								} else if tb.idx == 9 {
									s.loadCLITerminalConfig(false)
								}
							})
						}
					})
					narrowSnap := attachElasticPill(narrowTrack, "settings-narrow-tab", fmt.Sprintf("%d", s.settingsTab), narrowItems, elasticPillOpts{
						Axis:            elasticPillHorizontal,
						UnderlineHeight: 2,
						ReduceMotion:    reduceMotion,
						Instant:         p.Transition.Duration < 0 || s.themeWave.active,
					}, paintNarrowBar)
					narrowGlide = narrowSnap.Active
					s.settingsContent(c, p, true, modalW)
				})
				return
			}

			// Desktop centered Nebula Glass modal sheet:
			// fluid left nav rail + spacious right content pane scaling with window size.
			ui.Row(c).Fill().MinWidth(0).MinHeight(0).AlignItems(ui.Stretch).Children(func() {
				s.settingsNavRail(c, p, navW, reduceMotion)

				ui.Column(c).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(func() {
					// Quiet modal top strip: subtle breadcrumb + Esc close
					ui.Row(c).Height(40).Padding(0, 12, 0, 26).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Text(c, s.tr("Settings")).FontSize(12).FontWeight(520).TextColor(p.TextSubtle).SingleLine()
							ui.Icon(c, kubai.ChevronRight()).FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.7)).Shrink(0)
							ui.Text(c, s.settingsTabTitle()).FontSize(12).FontWeight(580).TextColor(p.TextMuted).SingleLine()
						})
						ui.Spacer(c)
						s.settingsCloseButton(c, p)
					})

					s.settingsContent(c, p, false, modalW-navW)
				})
			})
		})
	})
}

func (s *desktop) settingsBackButton(c *ui.Context, p palette, withLabel bool) {
	back := ui.ButtonBase(c.Key("close-settings")).Label(s.tr("Back to workbench")).
		Height(28).Radius(7).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if withLabel {
		back.Padding(0, 8, 0, 6).Gap(6)
	} else {
		back.Width(28).Center()
	}
	if back.Hovered() {
		back.Background(p.SidebarRowHover)
	}
	back.Children(func() {
		ui.Icon(c, kubai.ArrowLeft()).FontSize(15).TextColor(p.TextMuted).Shrink(0)
		if withLabel {
			ui.Text(c, s.tr("Back")).FontSize(13).FontWeight(550).TextColor(p.TextMuted).SingleLine()
		}
	}).OnClick(func() { s.settings = false })
}

func (s *desktop) settingsCloseButton(c *ui.Context, p palette) {
	closeBtn := ui.ButtonBase(c.Key("close-settings-x")).Label(s.tr("Back to workbench")).
		Height(28).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	if closeBtn.Hovered() {
		closeBtn.Background(settingsGlassHoverBg(p))
	}
	closeBtn.Children(func() {
		display.Hotkey(c, "esc", display.HotkeyProps{Compact: true, Size: ltheme.Small, Variant: display.HotkeyBorderless})
		ui.Icon(c, kubai.X()).FontSize(14).TextColor(p.TextMuted).Shrink(0)
	}).OnClick(func() { s.settings = false })
}

// settingsSurfaceBase returns a guaranteed opaque RGB surface base for glass cards
// inside Settings. In Dark Nebula/Spring themes p.Surface is a low-alpha white wash
// (e.g. rgba(255,255,255,0.05)), so using it directly with higher tint alpha would
// brighten cards toward white; lifting p.PanelOpaque slightly preserves dark contrast.
func settingsSurfaceBase(p palette) ui.Color {
	if p.Surface.A >= 200 {
		return p.Surface
	}
	if p.Dark {
		return frostedOpaqueFallback(p.PanelOpaque).Mix(ui.Hex("#FFFFFF"), 0.06)
	}
	return frostedOpaqueFallback(p.PanelOpaque)
}

func settingsRailBase(p palette) ui.Color {
	if p.Sidebar.A >= 200 {
		return p.Sidebar
	}
	if p.Dark {
		return frostedOpaqueFallback(p.PanelOpaque).Mix(p.Canvas, 0.45)
	}
	return frostedOpaqueFallback(p.PanelOpaque)
}

func settingsGlassTint(p palette, lightAlpha, darkAlpha float32) ui.Color {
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
func settingsGlassCardBorder(p palette) ui.Color {
	if glassIsSolid(p.GlassLevel) {
		return p.Border
	}
	if p.Dark {
		return p.Border.Mix(ui.RGBA(255, 255, 255, 0.24), 0.34)
	}
	return p.Border.Mix(ui.RGBA(255, 255, 255, 0.78), 0.38)
}

func settingsGlassCardShadow(p palette) ui.Color {
	if p.Dark {
		return ui.RGBA(0, 0, 0, 0.26)
	}
	return ui.RGBA(18, 28, 42, 0.045)
}

func settingsGlassControlBg(p palette, hovered bool) ui.Color {
	if hovered {
		return settingsGlassTint(p, 0.84, 0.64)
	}
	return settingsGlassTint(p, 0.64, 0.48)
}

// settingsGlassHoverBg returns a luminous translucent glass highlight for hovered rows,
// pills, and icon buttons on frosted/Liquid Glass surfaces (avoiding muddy opaque fills).
func settingsGlassHoverBg(p palette) ui.Color {
	if glassIsSolid(p.GlassLevel) {
		return p.SurfaceHover
	}
	if p.Dark {
		return ui.RGBA(255, 255, 255, 0.085)
	}
	return ui.Hex("#FFFFFF").Alpha(0.60)
}

// settingsGlassHoverBorder returns a crystalline specular rim paired with settingsGlassHoverBg.
func settingsGlassHoverBorder(p palette) ui.Color {
	if glassIsSolid(p.GlassLevel) {
		return p.BorderSubtle
	}
	if p.Dark {
		return ui.RGBA(255, 255, 255, 0.15)
	}
	return p.Border.Mix(ui.Hex("#FFFFFF"), 0.52)
}

func settingsGlassTrackBg(p palette) ui.Color {
	return settingsGlassTint(p, 0.34, 0.30)
}

func settingsGlassActivePillBg(p palette) ui.Color {
	if p.Dark {
		return p.AccentSurface
	}
	return ui.Hex("#FFFFFF").Alpha(scaleGlassTint(0.84, p.GlassLevel))
}

// settingsGlassButton renders a cohesive translucent frosted-glass button or capsule
// inside Settings headers and cards (replacing flat opaque white controls).
func settingsGlassButton(
	c *ui.Context,
	p palette,
	key, label string,
	icon *ui.SVG,
	pill, loading, disabled bool,
	onClick func(),
) ui.Element {
	rad := float32(8)
	padX := float32(10)
	if pill {
		rad = 999
		padX = 12
	}
	reduceMotion := p.ReduceMotion || c.Preferences().ReduceMotion
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(28).Padding(0, padX).Gap(5.5).Radius(rad).
		AlignItems(ui.Center).Justify(ui.Center).Shrink(0).
		Disabled(disabled || loading).Transition(p.Transition)
	hovered := btn.Hovered() && !disabled && !loading
	switch {
	case disabled:
		btn.Opacity(0.45).Cursor(ui.CursorNotAllowed).Background(settingsGlassTint(p, 0.44, 0.36)).Border(1, p.BorderSubtle)
	case hovered:
		btn.Cursor(ui.CursorPointer).Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
	default:
		btn.Cursor(ui.CursorPointer).Background(settingsGlassControlBg(p, false)).Border(1, settingsGlassCardBorder(p))
	}
	if !disabled && !glassIsSolid(p.GlassLevel) {
		btn.Shadow(0, 1, 4, 0, settingsGlassCardShadow(p))
	}
	btn.Children(func() {
		if loading {
			sp := ui.Icon(c, kubai.LoaderCircle()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
			if !reduceMotion {
				sp.Rotate(sp.Loop(key+"-spin", 850*time.Millisecond, ui.Linear) * 360)
			}
		} else if icon != nil {
			icCol := p.IconMuted
			if hovered {
				icCol = p.Accent
			}
			ui.Icon(c, icon).FontSize(12.5).TextColor(icCol).Shrink(0)
		}
		txtCol := p.Text
		if !hovered && !loading {
			txtCol = p.Text.Mix(p.TextMuted, 0.20)
		}
		ui.Text(c, label).FontSize(12).FontWeight(540).TextColor(txtCol).SingleLine()
	})
	if onClick != nil && !disabled && !loading {
		btn.OnClick(onClick)
	}
	return btn
}

// settingsGlassSegmented renders a frosted-glass capsule segmented toggle shared by
// Usage analytics charts and Settings controls, using a single shared elastic pill.
func settingsGlassSegmented(c *ui.Context, p palette, keyPrefix string, labels []string, activeIdx int, onChange func(int)) {
	track := ui.Row(c.Key(keyPrefix+"-track")).Padding(2.5).Gap(2).Radius(999).Shrink(0).
		Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle)
	var items []elasticPillItem
	var glideActive bool
	paintPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
		if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
			return
		}
		rad := min(pr.W, pr.H) * 0.5
		if !p.Dark {
			pt.Shadow(pr, rad, 0, 1, 4, 0, scaleColorAlpha(p.PrimaryFill.Alpha(0.08), alpha))
		}
		pt.Fill(pr, scaleColorAlpha(settingsGlassActivePillBg(p), alpha), rad)
		pt.Stroke(pr, scaleColorAlpha(p.Accent.Alpha(0.32), alpha), rad, 1)
	}
	track.Children(func() {
		for idx, lbl := range labels {
			mIdx := idx
			active := activeIdx == mIdx
			btn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-%d", keyPrefix, mIdx))).Label(lbl).
				Height(22).Padding(0, 9).Radius(999).AlignItems(ui.Center).Cursor(ui.CursorPointer).
				Border(1, ui.Transparent).Transition(p.Transition)
			items = append(items, elasticPillItem{Key: fmt.Sprintf("%d", mIdx), El: btn})
			if active {
				paintElasticPillFallback(btn, &glideActive, 0, paintPill)
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p))
			}
			btn.Children(func() {
				col := p.TextMuted
				if active {
					col = p.Accent
					if !p.Nebula {
						col = p.Text
					}
				}
				ui.Text(c, lbl).FontSize(11).FontWeight(500).TextColor(col).SingleLine()
			}).OnClick(func() {
				if onChange != nil {
					onChange(mIdx)
				}
			})
		}
	})
	activeKey := ""
	if activeIdx >= 0 && activeIdx < len(labels) {
		activeKey = fmt.Sprintf("%d", activeIdx)
	}
	snap := attachElasticPill(track, keyPrefix, activeKey, items, elasticPillOpts{
		Axis:            elasticPillHorizontal,
		MaxCrossSqueeze: 0.15,
		ReduceMotion:    p.ReduceMotion || c.Preferences().ReduceMotion,
		Instant:         p.Transition.Duration < 0,
	}, paintPill)
	glideActive = snap.Active
}

func (s *desktop) settingsNavRail(c *ui.Context, p palette, navW float32, reduceMotion bool) {
	type navEntry struct {
		idx   int
		label string
		icon  *ui.SVG
		meta  string
	}
	type navGroup struct {
		title string
		items []navEntry
	}
	groups := []navGroup{
		{
			title: s.tr("App"),
			items: []navEntry{
				{idx: 0, label: s.tr("General & Appearance"), icon: kubai.Palette()},
				{idx: 5, label: s.tr("Projects"), icon: kubai.PanelsTopLeft()},
				{idx: 2, label: s.tr("Shortcuts"), icon: kubai.Keyboard()},
			},
		},
		{
			title: s.tr("Agents"),
			items: []navEntry{
				{idx: 1, label: s.tr("Agent providers"), icon: kubai.Bot()},
				{idx: 10, label: s.modelProvidersTabTitle(), icon: kubai.Layers(), meta: s.modelProvidersNavBadge()},
				{idx: 9, label: func() string {
					if s.isZH() {
						return "CLI 终端"
					}
					return "CLI Terminal"
				}(), icon: kubai.Terminal()},
				{idx: 6, label: s.tr("Extensions"), icon: kubai.Blocks()},
				{idx: 7, label: s.tr("Automation"), icon: kubai.Monitor(), meta: s.computerNavBadge()},
				{idx: 8, label: s.tr("Remote Access"), icon: kubai.Wifi(), meta: s.relayNavBadge()},
				{idx: 4, label: s.tr("Usage & stats"), icon: kubai.BarChart()},
				{idx: 3, label: s.tr("Data & Storage"), icon: kubai.HardDrive()},
			},
		},
	}

	railBase := settingsRailBase(p)
	railBorder := p.SidebarBorder
	if !p.Nebula {
		railBorder = p.BorderSubtle
	}

	ui.Column(c.Key("settings-nav-rail")).Width(navW).Shrink(0).FillHeight().
		Material(translucentGlassMaterial(p, railBase, 0.48, 0.46)).
		BorderWidth(0, 1, 0, 0).BorderColor(railBorder).Children(func() {
		// Modal sheet title header
		ui.Row(c).Height(50).Padding(0, 14, 0, 16).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
			vortexBrandMark(c, p, 16)
			ui.Text(c, s.tr("Settings")).FontSize(14.5).FontWeight(650).TextColor(p.Text).SingleLine()
		})

		// Grouped navigation list (compact 2 groups, shared vertical elastic selection pill)
		navTrack := ui.Column(c.Key("settings-nav-track")).Grow(1).MinHeight(0).Padding(4, 10, 14, 10).Gap(16)
		var navItems []elasticPillItem
		var navGlide bool
		paintNavPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
			if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
				return
			}
			rad := min(float32(9), min(pr.W, pr.H)*0.5)
			switch {
			case p.Nebula && !p.Dark:
				pt.Shadow(pr, rad, 0, 2, 8, 0, scaleColorAlpha(p.PrimaryFill.Alpha(0.10), alpha))
				pt.Fill(pr, scaleColorAlpha(ui.Hex("#FFFFFF").Alpha(scaleGlassTint(0.76, p.GlassLevel)), alpha), rad)
				pt.Stroke(pr, scaleColorAlpha(p.Accent.Alpha(0.28), alpha), rad, 1)
			case p.Nebula:
				pt.Fill(pr, scaleColorAlpha(p.AccentSurface, alpha), rad)
				pt.Stroke(pr, scaleColorAlpha(p.Accent.Alpha(0.28), alpha), rad, 1)
			default:
				pt.Fill(pr, scaleColorAlpha(p.SidebarRowSelected, alpha), rad)
			}
		}
		navTrack.Children(func() {
			for _, g := range groups {
				grp := g
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					ui.Text(c, grp.title).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(0, 10, 5, 10)
					for _, it := range grp.items {
						entry := it
						active := s.settingsTab == entry.idx
						btn := ui.ButtonBase(c.Key(fmt.Sprintf("settings-nav-%d", entry.idx))).Label(entry.label).
							FillWidth().Height(34).Padding(0, 10).Gap(9).Radius(9).
							Justify(ui.Start).Cursor(ui.CursorPointer)
						if !reduceMotion {
							btn.Transition(p.Transition)
						}
						navItems = append(navItems, elasticPillItem{Key: fmt.Sprintf("%d", entry.idx), El: btn})
						switch {
						case active:
							btn.Background(ui.Transparent).Border(1, ui.Transparent)
							paintElasticPillFallback(btn, &navGlide, 0, paintNavPill)
						case btn.Hovered():
							btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
						default:
							btn.Background(ui.Transparent).Border(1, ui.Transparent)
						}
						btn.Children(func() {
							iconColor := p.IconMuted
							textColor := p.TextMuted
							if active {
								if p.Nebula {
									iconColor = p.Accent
								} else {
									iconColor = p.Text
								}
								textColor = p.Text
							}
							ui.Icon(c, entry.icon).FontSize(15).TextColor(iconColor).Shrink(0)
							ui.Text(c, entry.label).FontSize(13).FontWeight(500).TextColor(textColor).SingleLine().Grow(1).MinWidth(0)
							if entry.meta != "" {
								metaCol := p.TextSubtle
								if active && p.Nebula {
									metaCol = p.Accent
								}
								ui.Text(c, entry.meta).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).
									TextColor(metaCol).SingleLine().Shrink(0)
							}
						}).OnClick(func() {
							s.settingsTab = entry.idx
							if entry.idx == 4 {
								s.loadUsageStats()
								s.probe()
							} else if entry.idx == 6 {
								s.loadExtensions(true)
							} else if entry.idx == 7 {
								s.loadComputerStatus(false)
							} else if entry.idx == 8 {
								s.loadRelayStatus()
							} else if entry.idx == 9 {
								s.loadCLITerminalConfig(false)
							}
						})
					}
				})
			}
		})
		navSnap := attachElasticPill(navTrack, "settings-nav", fmt.Sprintf("%d", s.settingsTab), navItems, elasticPillOpts{
			Axis:            elasticPillVertical,
			MaxCrossSqueeze: 0.05,
			ReduceMotion:    reduceMotion,
			Instant:         p.Transition.Duration < 0 || s.themeWave.active,
		}, paintNavPill)
		navGlide = navSnap.Active

		// Quiet modal footer mirroring main sidebar appearance toggle
		ui.Row(c).Shrink(0).Height(44).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).
			Padding(0, 10).Gap(4).AlignItems(ui.Center).Children(func() {
			s.settingsBackButton(c, p, true)
			ui.Spacer(c)
			themeTip := s.tr("Switch to dark mode")
			if p.Dark {
				themeTip = s.tr("Switch to light mode")
			}
			sidebarIconBtn(c, p, "settings-toggle-appearance", themeTip, "", kubai.Contrast(), false, false).
				OnClick(func() {
					if p.Dark {
						s.prefs.Appearance = "light"
						s.pushPrefSavedToast(s.tr("Appearance"), s.tr("Light"))
					} else {
						s.prefs.Appearance = "dark"
						s.pushPrefSavedToast(s.tr("Appearance"), s.tr("Dark"))
					}
				})
		})
	})
}

func (s *desktop) settingsContent(c *ui.Context, p palette, narrow bool, paneW float32) {
	if s.settingsTab != 4 {
		// Allow Usage Cockpit gauges & 14-day bars to replay cleanly when re-entering Tab 4.
		s.quotaCockpitOpen = false
	}
	reduceMotion := p.ReduceMotion || c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	pageKey := fmt.Sprintf("tab:%d", s.settingsTab)
	pageOrder := settingsTabNavOrder(s.settingsTab)
	if s.settingsPageAnim.key == "" {
		s.settingsPageAnim = settingsRevealAnim{key: pageKey, lastOrder: pageOrder, startedAt: c.Now()}
	}
	pageProg, pageDir, pageEntered := s.settingsPageAnim.eval(c, pageKey, pageOrder, settingsPageRevealDur, reduceMotion, s.themeWave.active)
	if s.settingsTab == 1 && !pageEntered.IsZero() && pageEntered.After(s.settingsQuotaEntered) {
		s.settingsQuotaEntered = pageEntered
	}

	padX := clampF32(paneW*0.032, 24, 44)
	if narrow {
		padX = 16
	}
	innerW := max(paneW-2*padX, 480)
	maxW := min(innerW, float32(980))
	if s.settingsTab == 4 {
		maxW = min(innerW, float32(1280))
	} else if s.settingsTab == 10 {
		maxW = min(innerW, float32(980))
	} else if s.settingsTab == 1 || s.settingsTab == 6 {
		maxW = min(innerW, float32(1080))
	}
	topPad := float32(2)
	sectionGap := float32(16)
	content := ui.Column(c).Grow(1).FillHeight().MinHeight(0).MinWidth(0).Clip()
	content.Children(func() {
		// Desktop Model Providers split workbench uses a bounded full-height flex stage so
		// left provider rail and right virtualized model cards fill 100% of available height
		// without nested scrollbars or mid-screen clipping.
		if s.settingsTab == 10 && !narrow && !s.mp.wizardOpen {
			ui.Column(c.Key("settings-stage-wrap-10")).Grow(1).FillHeight().MinHeight(0).MinWidth(0).FillWidth().
				AlignItems(ui.Center).Padding(topPad, padX, 16, padX).Children(func() {
				stage := ui.Column(c.Key("settings-stage-10")).
					Width(maxW).MaxWidth(maxW).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Gap(12)
				applyDirectionalReveal(stage, pageProg, pageDir, narrow, 14, 0)
				stage.Children(func() {
					s.settingsModelProvidersPage(c, p, false)
				})
			})
			s.settingsModelProvidersFooter(c, p, padX, maxW)
			return
		}
		ui.Scroll(c.Key(fmt.Sprintf("settings-scroll-%d", s.settingsTab))).Grow(1).FillHeight().MinHeight(0).MinWidth(0).FillWidth().Children(func() {
			ui.Column(c).FillWidth().AlignItems(ui.Center).Padding(topPad, padX, 24, padX).Children(func() {
				stage := ui.Column(c.Key(fmt.Sprintf("settings-stage-%d", s.settingsTab))).
					FillWidth().MaxWidth(maxW).MinWidth(0).Gap(sectionGap)
				applyDirectionalReveal(stage, pageProg, pageDir, narrow, 14, 0)
				stage.Children(func() {
					switch s.settingsTab {
					case 0:
						s.settingsAppearancePage(c, p, narrow)
					case 1:
						s.settingsRuntimesPage(c, p, narrow)
					case 2:
						s.settingsShortcutsPage(c, p)
					case 4:
						s.settingsUsagePage(c, p, narrow)
					case 5:
						s.settingsProjectsPage(c, p)
					case 6:
						s.settingsExtensionsPage(c, p, narrow)
					case 7:
						s.settingsAutomationPage(c, p, narrow)
					case 8:
						s.settingsRelayPage(c, p, narrow)
					case 9:
						s.settingsCLITerminalPage(c, p, narrow)
					case 10:
						s.settingsModelProvidersPage(c, p, narrow)
					default:
						s.settingsStoragePage(c, p)
					}
				})
			})
		})
		if s.settingsTab == 1 && !(s.settingsRuntime == "pi" && s.ext.piRuntimeSubTab != 0 && !s.settingsDirty()) {
			s.settingsRuntimesFooter(c, p, padX, maxW)
		} else if s.settingsTab == 10 {
			s.settingsModelProvidersFooter(c, p, padX, maxW)
		}
	})
}

// --- Shared Section Primitives (unified Nebula glass cards / classic editorial rows) ---

func (s *desktop) settingsPageHeader(c *ui.Context, p palette, title, subtitle string, trailing func()) {
	ui.Row(c).FillWidth().AlignItems(ui.End).Gap(16).Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Gap(5).Children(func() {
			ui.Text(c, title).FontSize(20).FontWeight(650).TextColor(p.Text)
			if subtitle != "" {
				ui.Text(c, subtitle).FontSize(12.5).LineHeight(1.5).TextColor(p.TextMuted)
			}
		})
		if trailing != nil {
			trailing()
		}
	})
}

// settingsFlatGroup renders a unified frosted-glass section group across all Settings tabs.
func (s *desktop) settingsFlatGroup(c *ui.Context, p palette, title string, build func()) {
	ui.Column(c).FillWidth().Gap(8).Children(func() {
		if title != "" {
			ui.Text(c, title).FontSize(12).FontWeight(620).TextColor(p.TextSubtle).Padding(0, 4)
		}
		ui.Column(c).FillWidth().Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).
			Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(build)
	})
}

// settingsFlatRow renders a single horizontal setting row inside settingsFlatGroup.
func (s *desktop) settingsFlatRow(c *ui.Context, p palette, title, desc string, dividerBelow bool, control func()) {
	ui.Column(c).FillWidth().Children(func() {
		ui.Row(c).FillWidth().Padding(13, 16).Gap(18).AlignItems(ui.Center).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, title).FontSize(13.5).FontWeight(560).TextColor(p.Text)
				if desc != "" {
					ui.Text(c, desc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				}
			})
			if control != nil {
				control()
			}
		})
		if dividerBelow {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		}
	})
}

func (s *desktop) settingsBoxGroup(c *ui.Context, p palette, title string, fn func()) {
	s.settingsFlatGroup(c, p, title, fn)
}

func (s *desktop) settingsBoxRow(c *ui.Context, p palette, title, desc string, divider bool, resetFn, control func()) {
	row := ui.Row(c).FillWidth().Padding(11, 16).Gap(16).AlignItems(ui.Center)
	if divider {
		row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
	}
	row.Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
			ui.Text(c, title).FontSize(13.5).FontWeight(580).TextColor(p.Text)
			if desc != "" {
				ui.Text(c, desc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			}
		})
		ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
			if resetFn != nil {
				resetFn()
			}
			if control != nil {
				control()
			}
		})
	})
}

func (s *desktop) settingsResetIconButton(c *ui.Context, p palette, key, label string, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Size(26, 26).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if btn.Hovered() {
		btn.Background(settingsGlassHoverBg(p))
	}
	btn.Children(func() {
		ui.Icon(c, kubai.Undo2()).FontSize(13.5).TextColor(p.IconMuted)
	}).OnClick(onClick)
	overlay.Tooltip(c, btn, label, overlay.TooltipProps{})
}
