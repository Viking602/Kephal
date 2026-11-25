package ui

import (
	"fmt"
	"math"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"vortex/internal/app"
	"vortex/internal/domain"
	agent "vortex/internal/runtime"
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
	case 6: // Extensions
		return 4
	case 4: // Usage & stats
		return 5
	default: // Storage (3)
		return 6
	}
}

func (s *desktop) hasSettingsChildOverlay() bool {
	return s.needsConfirm ||
		s.picker.open ||
		s.paletteOpen ||
		s.imageViewer.open ||
		s.handoff.open ||
		s.reviewOpen ||
		s.quotaCockpitOpen ||
		s.settingsModelPopOpen ||
		s.settingsProjectPopOpen ||
		s.settingsProjectIconPopOpen ||
		s.installMethodMenu ||
		s.settingsRuntimePopOpen ||
		s.ext.agentScopePopOpen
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
	default:
		return s.tr("Data & Storage")
	}
}

func settingsModalTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration:     180 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 130 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Enter:        &ui.Motion{Opacity: 0, Y: 10, Scale: 0.985},
		Exit:         &ui.Motion{Opacity: 0, Y: 6, Scale: 0.99},
	}
}

func settingsScrimTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion {
		return ui.ElementTransition{Duration: -1}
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
	bar := c.TitleBar()
	winW, winH := c.Size()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	scrimBg := ui.RGBA(24, 28, 42, 0.14)
	scrimBlur := float32(4)
	if p.Dark {
		scrimBg = ui.RGBA(4, 6, 14, 0.30)
	}
	if glassIsSolid(p.GlassLevel) {
		scrimBlur = 0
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
		ov := ui.Column(c.Key("settings-modal-scrim")).Fill().Modal().
			Material(modalScrimGlassMaterial(p, scrimBg, scrimBlur)).
			Padding(topInset, sideInset, bottomInset, sideInset).
			AlignItems(ui.Center).Justify(ui.Center).
			Transition(settingsScrimTransition(p, reduceMotion))

		if !s.hasSettingsChildOverlay() && (ov.OverlayShortcut(0, ui.KeyEscape) || ov.OverlayShortcut(ui.Cmd, ui.KeyComma)) {
			s.settings = false
		}

		ov.Children(func() {
			sheet := ui.Box(c.Key("settings-workspace")).Role(ui.RoleDialog).Label(s.tr("Settings")).
				Width(modalW).Height(modalH).MaxWidth(modalW).MaxHeight(modalH).
				Radius(sheetRadius).Clip().
				Material(liquidSettingsSheetMaterial(p, sheetBg, s.themeWave.active)).
				Border(1, sheetBorder).
				Shadow(0, 28, 84, 0, liquidGlassShadow(p)).
				Transition(settingsModalTransition(p, reduceMotion))
			if !s.hasSettingsChildOverlay() && sheet.PressedOutside() {
				s.settings = false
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
									Icon:    lucide.RefreshCw(),
									Loading: s.probing,
								}).OnClick(s.probeForce)
							}
							s.settingsCloseButton(c, p)
						})
						s.noticeBar(c, p)
						narrowTabs := []struct {
							idx   int
							label string
						}{
							{0, s.tr("Appearance")},
							{1, s.tr("Agents")},
							{6, s.tr("Extensions")},
							{5, s.tr("Projects")},
							{2, s.tr("Shortcuts")},
							{4, s.tr("Usage & stats")},
							{3, s.tr("Data & Storage")},
						}
						ui.Row(c).FillWidth().Padding(0, 14).Gap(14).AlignItems(ui.Center).Shrink(0).
							BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
							for _, tab := range narrowTabs {
								tb := tab
								active := s.settingsTab == tb.idx
								btn := ui.ButtonBase(c.Key(fmt.Sprintf("settings-narrow-tab-%d", tb.idx))).Label(tb.label).
									Height(34).Padding(0, 2).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer)
								if active {
									btn.BorderWidth(0, 0, 2, 0).BorderColor(p.Accent)
								} else {
									btn.BorderWidth(0, 0, 2, 0).BorderColor(ui.Transparent)
								}
								txtCol, weight := p.TextMuted, 500
								if active {
									txtCol, weight = p.Text, 600
								}
								btn.Children(func() {
									ui.Text(c, tb.label).FontSize(12.5).FontWeight(weight).TextColor(txtCol).SingleLine()
								}).OnClick(func() {
									s.settingsTab = tb.idx
									if tb.idx == 4 {
										s.loadUsageStats()
										s.probe()
									} else if tb.idx == 6 {
										s.loadExtensions(true)
									}
								})
							}
						})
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
								ui.Icon(c, lucide.ChevronRight()).FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.7)).Shrink(0)
								ui.Text(c, s.settingsTabTitle()).FontSize(12).FontWeight(580).TextColor(p.TextMuted).SingleLine()
							})
							ui.Spacer(c)
							s.settingsCloseButton(c, p)
						})

						s.noticeBar(c, p)
						s.settingsContent(c, p, false, modalW-navW)
					})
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
		ui.Icon(c, lucide.ArrowLeft()).FontSize(15).TextColor(p.TextMuted).Shrink(0)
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
		ui.Icon(c, lucide.X()).FontSize(14).TextColor(p.TextMuted).Shrink(0)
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
	reduceMotion := c.Preferences().ReduceMotion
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
			sp := ui.Icon(c, lucide.LoaderCircle()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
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
// Usage analytics charts and Settings controls.
func settingsGlassSegmented(c *ui.Context, p palette, keyPrefix string, labels []string, activeIdx int, onChange func(int)) {
	ui.Row(c).Padding(2.5).Gap(2).Radius(999).Shrink(0).
		Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
		for idx, lbl := range labels {
			mIdx := idx
			active := activeIdx == mIdx
			btn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-%d", keyPrefix, mIdx))).Label(lbl).
				Height(22).Padding(0, 9).Radius(999).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
			if active {
				btn.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
				if !p.Dark {
					btn.Shadow(0, 1, 4, 0, p.PrimaryFill.Alpha(0.08))
				}
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p)).Border(1, ui.Transparent)
			} else {
				btn.Border(1, ui.Transparent)
			}
			btn.Children(func() {
				col, fw := p.TextMuted, 500
				if active {
					col, fw = p.Accent, 620
					if !p.Nebula {
						col = p.Text
					}
				}
				ui.Text(c, lbl).FontSize(11).FontWeight(fw).TextColor(col).SingleLine()
			}).OnClick(func() {
				if onChange != nil {
					onChange(mIdx)
				}
			})
		}
	})
}

func (s *desktop) settingsNavRail(c *ui.Context, p palette, navW float32, reduceMotion bool) {
	readyCount := len(s.availableRuntimes())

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
				{idx: 0, label: s.tr("General & Appearance"), icon: lucide.Palette()},
				{idx: 5, label: s.tr("Projects"), icon: lucide.PanelsTopLeft(), meta: func() string {
					if n := len(s.sortedVisibleProjects()); n > 0 {
						return fmt.Sprint(n)
					}
					return ""
				}()},
				{idx: 2, label: s.tr("Shortcuts"), icon: lucide.Keyboard()},
			},
		},
		{
			title: s.tr("Agents"),
			items: []navEntry{
				{idx: 1, label: s.tr("Agent providers"), icon: lucide.Bot(), meta: fmt.Sprintf("%d/%d", readyCount, len(domain.RegisteredRuntimes()))},
				{idx: 6, label: s.tr("Extensions"), icon: lucide.Blocks(), meta: s.extensionsEnabledBadge()},
				{idx: 4, label: s.tr("Usage & stats"), icon: lucide.BarChart()},
				{idx: 3, label: s.tr("Data & Storage"), icon: lucide.HardDrive()},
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

		// Grouped navigation list (compact 2 groups, zero visual clutter)
		ui.Column(c).Grow(1).MinHeight(0).Padding(4, 10, 14, 10).Gap(16).Children(func() {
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
						switch {
						case active && p.Nebula && !p.Dark:
							btn.Background(ui.Hex("#FFFFFF").Alpha(scaleGlassTint(0.76, p.GlassLevel))).Border(1, p.Accent.Alpha(0.28)).
								Shadow(0, 2, 8, 0, p.PrimaryFill.Alpha(0.10))
						case active && p.Nebula:
							btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28))
						case active:
							btn.Background(p.SidebarRowSelected).Border(1, ui.Transparent)
						case btn.Hovered():
							btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
						default:
							btn.Background(ui.Transparent).Border(1, ui.Transparent)
						}
						btn.Children(func() {
							iconColor := p.IconMuted
							textColor := p.TextMuted
							weight := 500
							if active {
								if p.Nebula {
									iconColor = p.Accent
								} else {
									iconColor = p.Text
								}
								textColor = p.Text
								weight = 620
							}
							ui.Icon(c, entry.icon).FontSize(15).TextColor(iconColor).Shrink(0)
							ui.Text(c, entry.label).FontSize(13).FontWeight(weight).TextColor(textColor).SingleLine().Grow(1).MinWidth(0)
							if entry.meta != "" {
								metaCol := p.TextSubtle
								if active && p.Nebula {
									metaCol = p.Accent
								}
								ui.Text(c, entry.meta).Font(defaultAppFont).FontFeatures("tnum").FontSize(11).
									TextColor(metaCol).SingleLine().Shrink(0)
							}
						}).OnClick(func() {
							s.settingsTab = entry.idx
							if entry.idx == 4 {
								s.loadUsageStats()
								s.probe()
							} else if entry.idx == 6 {
								s.loadExtensions(true)
							}
						})
					}
				})
			}
		})

		// Quiet modal footer mirroring main sidebar appearance toggle
		ui.Row(c).Shrink(0).Height(44).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).
			Padding(0, 10).Gap(4).AlignItems(ui.Center).Children(func() {
			s.settingsBackButton(c, p, true)
			ui.Spacer(c)
			themeTip := s.tr("Switch to dark mode")
			if p.Dark {
				themeTip = s.tr("Switch to light mode")
			}
			sidebarIconBtn(c, p, "settings-toggle-appearance", themeTip, "", lucide.Contrast(), false, false).
				OnClick(func() {
					if p.Dark {
						s.prefs.Appearance = "light"
					} else {
						s.prefs.Appearance = "dark"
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
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	pageKey := fmt.Sprintf("tab:%d", s.settingsTab)
	pageProg, pageDir, pageEntered := s.settingsPageAnim.eval(c, pageKey, settingsTabNavOrder(s.settingsTab), settingsPageRevealDur, reduceMotion, s.themeWave.active)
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
	} else if s.settingsTab == 1 || s.settingsTab == 6 {
		maxW = min(innerW, float32(1040))
	}
	topPad := float32(2)
	sectionGap := float32(16)
	ui.Column(c).Grow(1).FillHeight().MinHeight(0).MinWidth(0).Clip().Children(func() {
		ui.Scroll(c.Key(fmt.Sprintf("settings-scroll-%d", s.settingsTab))).Grow(1).FillHeight().MinHeight(0).MinWidth(0).FillWidth().Children(func() {
			ui.Column(c).FillWidth().AlignItems(ui.Center).Padding(topPad, padX, 24, padX).Children(func() {
				stage := ui.Column(c.Key(fmt.Sprintf("settings-stage-%d", s.settingsTab))).
					FillWidth().MaxWidth(maxW).MinWidth(0).Gap(sectionGap)
				if pageProg < 0.999 {
					if narrow {
						stage.Translate((1-pageProg)*16*pageDir, 0).Opacity(0.18 + 0.82*pageProg)
					} else {
						stage.Translate(0, (1-pageProg)*14*pageDir).Opacity(0.18 + 0.82*pageProg)
					}
				}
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
					default:
						s.settingsStoragePage(c, p)
					}
				})
			})
		})
		if s.settingsTab == 1 {
			s.settingsRuntimesFooter(c, p, padX, maxW)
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

// Tab 0: General & Appearance (miniature window previews + flat theme swatches + flat hairline rows)
func (s *desktop) settingsAppearancePage(c *ui.Context, p palette, narrow bool) {
	s.settingsPageHeader(c, p, s.tr("General & Appearance"),
		s.tr("Customize visual theme presets, light or dark mode, language, and default workspace behavior."), nil)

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
					frame := ui.Row(c).FillWidth().Height(84).Radius(10).Clip()
					if selected {
						frame.Border(2, p.Accent)
						if p.Nebula {
							frame.Shadow(0, 0, 12, 0, p.Accent.Alpha(0.28))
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

					lblCol, weight := p.TextMuted, 500
					if selected {
						lblCol, weight = p.Text, 600
					}
					ui.Text(c, m.label).FontSize(12).FontWeight(weight).TextColor(lblCol).SingleLine()
				}).OnClick(func() { s.prefs.Appearance = m.id })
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
					Height(36).Padding(0, 12).Gap(7).Radius(9).AlignItems(ui.Center).
					Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				switch {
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
					weight := 500
					if active {
						weight = 600
					}
					ui.Text(c, pr.Name).FontSize(12.5).FontWeight(weight).TextColor(p.Text).SingleLine()
				}).OnClick(func() { s.prefs.Theme = pr.ID })
			}
		})
	})

	// Interface section (flat hairline rows)
	s.settingsFlatGroup(c, p, s.tr("Interface"), func() {
		s.settingsFlatRow(c, p, s.tr("Language"), s.tr("Display language for workbench labels and dialogs."), true, func() {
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

		s.settingsGlassTransparencyRow(c, p, narrow)

		s.settingsFlatRow(c, p, s.tr("Reduce motion"), s.tr("Disable shimmer, particle orb, and spring animations (follows system Reduce Motion)."), false, func() {
			nebulaToggleSwitch(c, p, "reduce-motion-switch", s.tr("Reduce motion"), s.prefs.ReduceMotion, false, func(next bool) {
				s.prefs.ReduceMotion = next
			})
		})
	})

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
							ui.Icon(c, lucide.RotateCcw()).FontSize(11).TextColor(p.TextMuted).Shrink(0)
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
				Size(68, 30).Radius(9).Clip().Border(1, p.Border).Shrink(0).Center()
			preview.Draw(func(pt *ui.Painter, r ui.Rect) {
				if p.Dark {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 135,
						Stops: []ui.GradientStop{
							{Color: ui.Hex("#1A3F4A"), At: 0},
							{Color: ui.Hex("#392964"), At: 0.52},
							{Color: ui.Hex("#6B2F52"), At: 1},
						},
					}, 9)
					pt.Fill(ui.Rect{X: r.X + 8, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(74, 212, 194, 0.65), 8)
					pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(182, 134, 255, 0.58), 8)
				} else {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 135,
						Stops: []ui.GradientStop{
							{Color: ui.Hex("#78D9C5"), At: 0},
							{Color: ui.Hex("#95B6F8"), At: 0.52},
							{Color: ui.Hex("#F3B4D8"), At: 1},
						},
					}, 9)
					pt.Fill(ui.Rect{X: r.X + 8, Y: r.Y + 4, W: 16, H: 16}, ui.RGBA(255, 232, 152, 0.85), 8)
					pt.Fill(ui.Rect{X: r.X + r.W - 22, Y: r.Y + r.H - 17, W: 16, H: 16}, ui.RGBA(96, 174, 255, 0.72), 8)
				}
			})
			preview.Children(func() {
				ui.Box(c.Key("glass-transparency-preview-chip")).
					Size(48, 19).Radius(6.5).Center().Clip().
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
			if dragging || sl.Changed() || s.glassSliderDragging {
				snapped := clampGlassTransparency(int(math.Round(s.glassSliderVal/5.0)) * 5)
				if !dragging {
					s.glassSliderVal = float64(snapped)
				}
				if snapped != curPct {
					s.prefs.setGlassTransparency(snapped)
					curPct = snapped
				}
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
				ui.Icon(c, lucide.RotateCcw()).FontSize(12).TextColor(p.IconMuted)
			}).OnClick(func() {
				s.prefs.setGlassTransparency(defaultGlassTransparency)
				s.glassSliderVal = float64(defaultGlassTransparency)
			})
		})
	}

	ui.Column(c).FillWidth().Children(func() {
		if narrow {
			ui.Column(c).FillWidth().Padding(padY, padX).Gap(10).Children(func() {
				ui.Column(c).FillWidth().Gap(3).Children(func() {
					ui.Text(c, s.tr("Glass transparency")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
					ui.Text(c, s.tr("Adjust translucency and clarity of frosted bars, docks, popovers, and dropdowns (0% solid, 60% default).")).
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
					ui.Text(c, s.tr("Adjust translucency and clarity of frosted bars, docks, popovers, and dropdowns (0% solid, 60% default).")).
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

func renderMiniWindow(c *ui.Context, pp palette) {
	w := ui.Row(c).Fill()
	if pp.Nebula {
		w.Draw(func(pt *ui.Painter, r ui.Rect) {
			drawNebulaBackdrop(pt, r, pp.Dark)
		})
	} else {
		w.Background(pp.Canvas)
	}
	w.Children(func() {
		// Mini sidebar
		ui.Column(c).Width(38).FillHeight().Background(pp.Sidebar).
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
	if pp.Nebula {
		w.Draw(func(pt *ui.Painter, r ui.Rect) {
			drawNebulaBackdrop(pt, r, pp.Dark)
		})
	} else {
		w.Background(pp.Canvas)
	}
	w.Children(func() {
		ui.Column(c).Width(34).FillHeight().Background(pp.Sidebar).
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
	ui.Column(c).Fill().Background(pp.Canvas).Padding(9, 8, 9, 0).Gap(6).Children(func() {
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

// Tab 1: Agent Providers — Sleek inline provider card strip inside the modal sheet
// (no jarring 3rd column) with automatic search filter when >5 agents are registered.
func (s *desktop) settingsRuntimesPage(c *ui.Context, p palette, narrow bool) {
	rt := s.settingsRuntime
	if rt == "" {
		rt = "codex"
	}

	s.settingsPageHeader(c, p, s.tr("Agent providers"),
		s.tr("Configure local Agent CLIs, installation, default permissions, models, and thinking levels."),
		func() {
			if !narrow {
				settingsGlassButton(c, p, "settings-probe-top", s.tr("Refresh status"), lucide.RefreshCw(), true, s.probing, false, s.probeForce)
			}
		})

	regRTs := domain.RegisteredRuntimes()
	if len(regRTs) > 5 {
		ui.Row(c).FillWidth().Height(34).Padding(0, 10, 0, 12).Gap(7).Radius(9).AlignItems(ui.Center).
			Background(p.Surface).Border(1, p.Border).Children(func() {
			ui.Icon(c, lucide.Search()).FontSize(13).TextColor(p.TextSubtle).Shrink(0)
			ui.TextInputBase(c.Key("settings-agent-search"), &s.settingsRuntimeQuery).
				Placeholder(s.tr("Search agents…")).PlaceholderColor(p.TextSubtle).
				Label(s.tr("Search agents…")).FontSize(12.5).TextColor(p.Text).FocusRing(false).
				Grow(1).MinWidth(0)
			if strings.TrimSpace(s.settingsRuntimeQuery) != "" {
				clr := ui.ButtonBase(c.Key("clear-agent-search")).Label(s.tr("Dismiss")).
					Size(20, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
				if clr.Hovered() {
					clr.Background(p.SurfaceHover)
				}
				clr.Children(func() {
					ui.Icon(c, lucide.X()).FontSize(11.5).TextColor(p.TextSubtle)
				}).OnClick(func() { s.settingsRuntimeQuery = "" })
			}
		})
	}

	query := strings.ToLower(strings.TrimSpace(s.settingsRuntimeQuery))
	ui.Row(c.Key("settings-provider-strip")).FillWidth().Wrap().Gap(8).Children(func() {
		matched := 0
		for _, rtDesc := range regRTs {
			itemRT := rtDesc.ID
			name := runtimeName(itemRT)
			info := s.probes[itemRT]
			if query != "" &&
				!strings.Contains(strings.ToLower(name), query) &&
				!strings.Contains(strings.ToLower(itemRT), query) &&
				!strings.Contains(strings.ToLower(info.Path), query) {
				continue
			}
			matched++
			selected := rt == itemRT
			cfg := s.settingsDraft.ConfigFor(itemRT)
			job := s.installJobs[itemRT]

			card := ui.ButtonBase(c.Key("settings-rt-row-"+itemRT)).Label(name).
				Padding(9, 12).Gap(10).Radius(11).AlignItems(ui.Center).
				Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
			if !narrow && len(regRTs) <= 4 {
				card.Grow(1).Basis(0).MinWidth(160)
			} else {
				card.Shrink(0)
			}
			switch {
			case selected && p.Nebula:
				card.Background(p.AccentSurface).Border(1.5, p.Accent)
				card.Shadow(0, 4, 14, 0, p.Accent.Alpha(0.14))
			case selected:
				card.Background(p.SidebarRowSelected).Border(1.5, p.Accent)
			case card.Hovered():
				card.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
			default:
				card.Background(settingsGlassTint(p, 0.58, 0.52)).Border(1, p.Border)
			}
			card.Children(func() {
				if p.Nebula {
					agentTileBadge(c, itemRT, p.Dark, 26, selected)
				} else {
					runtimeLogo(c, itemRT, 18)
				}
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						weight := 540
						txtCol := p.TextMuted
						if selected {
							weight = 640
							txtCol = p.Text
						} else if card.Hovered() {
							txtCol = p.Text
						}
						ui.Text(c, name).FontSize(13).FontWeight(weight).TextColor(txtCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						switch {
						case job.State == app.InstallRunning:
							ui.Box(c).Size(6, 6).Radius(3).Background(p.Accent).Shrink(0)
						case info.Available && info.UpdateAvailable && info.LatestVersion != "":
							ui.Row(c).Height(16).Padding(0, 5).Gap(2).Radius(999).AlignItems(ui.Center).Shrink(0).
								Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
								ui.Icon(c, lucide.ArrowUp()).FontSize(9.5).TextColor(p.Accent)
							})
						case info.Available:
							ui.Box(c).Size(6, 6).Radius(3).Background(p.Success).Shrink(0)
						default:
							ui.Box(c).Size(6, 6).Radius(3).Background(p.TextSubtle.Alpha(0.42)).Shrink(0)
						}
					})
					var sub string
					switch {
					case job.State == app.InstallRunning:
						if job.Action == "update" {
							sub = s.tr("Updating…")
						} else {
							sub = s.tr("Installing…")
						}
					case info.Available:
						ver := shortVersionLabel(info.Version)
						meta := s.permissionModeLabel(cfg.Mode)
						if info.Account != nil && info.Account.Plan != "" {
							meta = info.Account.Plan
						}
						if ver != "" {
							sub = ver + " · " + meta
						} else {
							sub = meta
						}
					default:
						sub = s.tr("Not installed")
					}
					subCol := p.TextSubtle
					if job.State == app.InstallRunning {
						subCol = p.Accent
					}
					ui.Text(c, sub).FontSize(11).TextColor(subCol).SingleLine().Ellipsis("…")
				})
			}).OnClick(func() {
				s.settingsRuntime = itemRT
				s.settingsModelPopOpen = false
				s.installMethodMenu = false
				s.settingsErr = ""
			})
		}
		if matched == 0 {
			ui.Text(c, s.tr("No matching agents")).FontSize(12).TextColor(p.TextSubtle).Padding(12, 6)
		}
	})

	// Provider detail form with directional horizontal slide/fade on provider switch
	rtOrder := 0
	for i, rtDesc := range regRTs {
		if rtDesc.ID == rt {
			rtOrder = i
			break
		}
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	subProg, subDir, subEntered := s.settingsSubAnim.eval(c, "rt:"+rt, rtOrder, settingsSubRevealDur, reduceMotion, s.themeWave.active)
	if !subEntered.IsZero() && subEntered.After(s.settingsQuotaEntered) {
		s.settingsQuotaEntered = subEntered
	}
	detailWrap := ui.Column(c.Key("rt-editor-" + rt)).FillWidth()
	if subProg < 0.999 {
		detailWrap.Translate((1-subProg)*16*subDir, 0).Opacity(0.18 + 0.82*subProg)
	}
	detailWrap.Children(func() {
		s.settingsProviderDetail(c, p, rt, narrow)
	})
}

func shortVersionLabel(v string) string {
	if sv := agent.ExtractSemver(v); sv != "" {
		return sv
	}
	v = strings.TrimSpace(v)
	if idx := strings.IndexByte(v, ' '); idx > 0 {
		v = v[:idx]
	}
	return v
}

func (s *desktop) authMethodDisplay(rt, method string) string {
	switch strings.ToLower(strings.TrimSpace(method)) {
	case "chatgpt":
		return s.tr("ChatGPT account")
	case "google", "oauth-personal", "oauth-business":
		return s.tr("Google account")
	case "oauth", "oauth_token", "claudeai":
		return s.tr("Anthropic OAuth")
	case "auth_token":
		return s.tr("Auth Token")
	case "api_key", "apikey", "gemini-api-key":
		return s.tr("API Key")
	case "none", "unknown":
		return ""
	case "":
		switch rt {
		case "codex":
			return s.tr("ChatGPT account")
		case "agy":
			return s.tr("Google account")
		default:
			return s.tr("Signed in")
		}
	default:
		return method
	}
}

func (s *desktop) quotaWindowLabel(b agent.QuotaBucket) string {
	switch strings.ToLower(strings.TrimSpace(b.Label)) {
	case "5h":
		return s.tr("5-hour limit")
	case "7d", "weekly":
		return s.tr("Weekly limit")
	case "24h", "daily":
		return s.tr("Daily limit")
	default:
		if strings.TrimSpace(b.Label) != "" {
			return s.tr(b.Label)
		}
		return s.tr("Quota")
	}
}

func (s *desktop) formatQuotaReset(resetsAt int64) string {
	if resetsAt <= 0 {
		return ""
	}
	if resetsAt > 1_000_000_000_000 {
		resetsAt /= 1000
	}
	tm := time.Unix(resetsAt, 0).Local()
	now := time.Now()
	d := tm.Sub(now)
	if d <= 0 {
		return ""
	}
	zh := s.isZH()
	if d < time.Hour {
		mins := max(1, int(math.Round(d.Minutes())))
		if zh {
			return fmt.Sprintf("%d 分钟后重置", mins)
		}
		return fmt.Sprintf("Resets in %dm", mins)
	}
	sameDay := tm.Year() == now.Year() && tm.YearDay() == now.YearDay()
	if sameDay {
		if zh {
			return tm.Format("15:04") + " 重置"
		}
		return "Resets " + tm.Format("15:04")
	}
	tomorrow := now.AddDate(0, 0, 1)
	if tm.Year() == tomorrow.Year() && tm.YearDay() == tomorrow.YearDay() {
		if zh {
			return "明天 " + tm.Format("15:04") + " 重置"
		}
		return "Tomorrow " + tm.Format("15:04")
	}
	if zh {
		return tm.Format("01-02 15:04") + " 重置"
	}
	return "Resets " + tm.Format("Jan 2 15:04")
}

func (s *desktop) settingsProviderDetail(c *ui.Context, p palette, rt string, narrow bool) {
	info := s.probes[rt]
	cfg := s.settingsDraft.ConfigFor(rt)
	job := s.installJobs[rt]
	installOpts := s.installOptions[rt]
	envText := s.settingsEnvText[rt]
	parsedEnv, envErr := agent.ParseEnvLines(envText)
	_, extraErr := agent.SplitArgs(cfg.ExtraArgs)

	ui.Column(c).FillWidth().Padding(16, 0, 24, 0).Gap(18).Children(func() {
		// 1. Hero Provider Card
		hero := ui.Column(c).FillWidth().Padding(16, 18).Gap(12).Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Transition(p.Transition)
		hero.Children(func() {
			topRow := ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(14)
			if narrow {
				topRow.Column().AlignItems(ui.Stretch)
			}
			topRow.Children(func() {
				ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(13).Children(func() {
					if p.Nebula {
						agentTileBadge(c, rt, p.Dark, 40, info.Available)
					} else {
						ui.Box(c).Size(42, 42).Radius(10).Center().Shrink(0).
							Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition).Children(func() {
							runtimeLogo(c, rt, 24)
						})
					}
					ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
						ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
							ui.Text(c, runtimeName(rt)).FontSize(16.5).FontWeight(660).TextColor(p.Text).SingleLine()
							if ver := shortVersionLabel(info.Version); ver != "" {
								ui.Row(c).Height(20).Padding(0, 7).Radius(6).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Text(c, "v"+ver).Font(defaultAppFont).FontFeatures("tnum").FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
								})
							}
							switch {
							case info.Available:
								ui.Row(c).Height(20).Padding(0, 7).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
									Background(p.SuccessSurface).Children(func() {
									ui.Box(c).Size(6, 6).Radius(3).Background(p.Success).Shrink(0)
									ui.Text(c, s.tr("Ready")).FontSize(11).FontWeight(580).TextColor(p.Success).SingleLine()
								})
							case job.State != app.InstallRunning:
								ui.Row(c).Height(20).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Text(c, s.tr("Not installed")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
								})
							}
							// Show a quiet "Up to date" badge only when upstream version was checked and matches.
							if info.Available && info.LatestVersion != "" && !info.UpdateAvailable && job.State != app.InstallRunning {
								ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Children(func() {
									ui.Icon(c, lucide.Check()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
									ui.Text(c, s.tr("Up to date")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
								})
							}
						})
						ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
							pathText := info.Path
							if pathText == "" {
								pathText = s.tr("Not detected on PATH — install directly inside Vortex or pick an executable below.")
							}
							ui.Text(c, pathText).Font(defaultAppFont).FontSize(11.5).TextColor(p.TextSubtle).
								SingleLine().Ellipsis("…").Selectable().Grow(1).MinWidth(0)
							if info.Path != "" {
								action.CopyButton(c.Key("copy-rt-path-"+rt), info.Path, action.CopyButtonProps{Size: ltheme.Small})
							}
						})
					})
				})

				// Only show install button when missing, or Update button when a newer version is actually available.
				switch {
				case job.State == app.InstallRunning:
					cancelLbl := s.tr("Cancel install")
					if job.Action == "update" {
						cancelLbl = s.tr("Cancel update")
					}
					lobeBtn(c, p, "cancel-install-"+rt, cancelLbl, btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    lucide.X(),
						Danger:  true,
					}).OnClick(func() { s.cancelInstall(rt) })
				case !info.Available:
					s.installActionButtons(c, p, rt, installOpts, false, "")
				case info.UpdateAvailable && info.LatestVersion != "":
					s.installActionButtons(c, p, rt, installOpts, true, info.LatestVersion)
				}
			})

			if job.State != "" && job.State != app.InstallIdle {
				s.installJobPanel(c, p, rt, job)
			}
		})

		// 2. Account & Quota Card (shown when CLI is ready and account or quota data is present)
		if info.Available && (info.Account != nil || info.Quota != nil) {
			s.settingsProviderAccountQuotaCard(c, p, rt, info, narrow)
		}

		// 3. Default Behavior Card
		modeOptions := s.runtimeModeSpecs(rt)
		var activeModeSpec modeOptionSpec
		for _, opt := range modeOptions {
			if opt.mode == domain.NormalizePermissionMode(cfg.Mode) {
				activeModeSpec = opt
				break
			}
		}

		s.settingsBoxGroup(c, p, s.tr("Default behavior"), func() {
			// Row A: Default permissions
			ui.Column(c).FillWidth().Padding(14, 18).Gap(8).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				topRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center)
				if narrow {
					topRow.Column().AlignItems(ui.Stretch)
				}
				topRow.Children(func() {
					ui.Text(c, s.tr("Default permissions")).FontSize(13.5).FontWeight(580).TextColor(p.Text).Grow(1).MinWidth(0)

					ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
						Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
						for _, opt := range modeOptions {
							m := opt
							active := domain.NormalizePermissionMode(cfg.Mode) == m.mode
							pill := ui.ButtonBase(c.Key("mode-"+rt+"-"+string(m.mode))).Label(m.title).
								Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							switch {
							case active:
								pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
							case pill.Hovered():
								pill.Background(settingsGlassHoverBg(p)).Border(1, ui.Transparent)
							default:
								pill.Background(ui.Transparent).Border(1, ui.Transparent)
							}
							pill.Children(func() {
								icCol, txtCol, weight := p.IconMuted, p.TextMuted, 500
								if active {
									icCol, txtCol, weight = p.Text, p.Text, 600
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
				ui.Text(c, activeModeSpec.desc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			})

			// Row B: Default model
			modelRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
			if narrow {
				modelRow.Column().AlignItems(ui.Stretch)
			}
			modelRow.Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
					ui.Text(c, s.tr("Default model")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
					ui.Text(c, s.tr("Applied when a session leaves the model blank.")).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				})
				box := ui.Column(c).Shrink(0)
				if narrow {
					box.FillWidth()
				} else {
					box.Width(240)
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

			// Row B2: Codex Speed Tier
			if rt == "codex" {
				speedSpecs := s.serviceTiersForModel(rt, cfg.Model)
				if len(speedSpecs) == 0 {
					speedSpecs = s.codexSpeedSpecs()
				}
				effTier := s.resolvedServiceTier(rt, cfg.Model, cfg.ServiceTier)
				var activeSpeed speedTierSpec
				for _, sp := range speedSpecs {
					if sp.tier == effTier {
						activeSpeed = sp
						break
					}
				}
				speedRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
				if narrow {
					speedRow.Column().AlignItems(ui.Stretch)
				}
				speedRow.Children(func() {
					ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
						ui.Text(c, s.tr("Speed tier")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
						ui.Text(c, activeSpeed.desc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
					})
					ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
						Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
						for _, sp := range speedSpecs {
							opt := sp
							active := effTier == opt.tier
							optBg, optBorder, optFg, optIcon := speedTierColors(p, opt.tier)
							pill := ui.ButtonBase(c.Key("speed-codex-"+string(opt.tier))).Label(opt.label).
								Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							switch {
							case active && opt.tier != domain.TierStandard:
								pill.Background(optBg).Border(1, optBorder)
							case active:
								pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
							case pill.Hovered():
								pill.Background(settingsGlassHoverBg(p)).Border(1, ui.Transparent)
							default:
								pill.Background(ui.Transparent).Border(1, ui.Transparent)
							}
							pill.Children(func() {
								icCol, txtCol, weight := p.IconMuted, p.TextMuted, 500
								if active && opt.tier != domain.TierStandard {
									icCol, txtCol, weight = optFg, optFg, 620
								} else if active {
									icCol, txtCol, weight = p.Text, p.Text, 600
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
			}

			// Row C: Default Thinking Level (or AGY Orchestrator Planner & Executor rows)
			if s.isAGYOrchestrator(rt, cfg.Model) {
				s.settingsOrchestratorRows(c, p, rt, cfg, narrow)
			} else {
				effortLevels := s.effortsForModel(rt, cfg.Model)
				activeEffort := effortLevels[effortIndex(effortLevels, cfg.Effort)]
				effortDesc := s.effortDescription(activeEffort)
				if activeEffort == domain.EffortDefault {
					if def := s.defaultEffortForModel(rt, cfg.Model); def != domain.EffortDefault {
						effortDesc += " (" + s.effortLabel(def) + ")"
					}
				}
				ui.Column(c).FillWidth().Padding(14, 18).Gap(8).Children(func() {
					effTop := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center)
					if narrow {
						effTop.Column().AlignItems(ui.Stretch)
					}
					effTop.Children(func() {
						ui.Text(c, s.tr("Thinking level")).FontSize(13.5).FontWeight(580).TextColor(p.Text).Grow(1).MinWidth(0)

						ui.Row(c).Padding(3).Gap(2).Radius(9).Shrink(0).AlignItems(ui.Center).
							Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
							for _, lvl := range effortLevels {
								stepLvl := lvl
								active := activeEffort == stepLvl
								lbl := s.effortLabel(stepLvl)
								pill := ui.ButtonBase(c.Key("settings-effort-"+rt+"-"+string(stepLvl))).Label(lbl).
									Height(28).Padding(0, 9).Radius(7).AlignItems(ui.Center).Shrink(0).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								switch {
								case active && stepLvl == domain.EffortUltra:
									uc := ultraAccentColor(p.Dark)
									pill.Background(uc.Alpha(0.14)).Border(1, uc.Alpha(0.38))
								case active:
									pill.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
								case pill.Hovered():
									pill.Background(p.SurfaceHover).Border(1, ui.Transparent)
								default:
									pill.Background(ui.Transparent).Border(1, ui.Transparent)
								}
								pill.Children(func() {
									txtCol, weight := p.TextMuted, 500
									if active {
										txtCol, weight = p.Text, 600
										if stepLvl == domain.EffortUltra {
											txtCol = ultraAccentColor(p.Dark)
										}
									}
									ui.Text(c, lbl).FontSize(12).FontWeight(weight).TextColor(txtCol).SingleLine()
								}).OnClick(func() {
									updated := s.settingsDraft.ConfigFor(rt)
									updated.Effort = stepLvl
									s.settingsDraft.Runtimes[rt] = updated
									s.settingsSaved = false
								})
							}
						})
					})
					ui.Text(c, effortDesc).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				})
			}
		})

		// 4. Runtime & CLI Card
		s.settingsBoxGroup(c, p, s.tr("Runtime"), func() {
			// Executable Path
			ui.Column(c).FillWidth().Padding(14, 18).Gap(8).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Text(c, s.tr("Executable path")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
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
						}).Font(defaultAppFont).FontSize(12).Label(s.tr("Executable path"))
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

			// Extra CLI Arguments
			extraVal := cfg.ExtraArgs
			extraRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
			if narrow {
				extraRow.Column().AlignItems(ui.Stretch)
			}
			extraRow.Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
					ui.Text(c, s.tr("Extra CLI arguments")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
					if extraErr != nil {
						ui.Text(c, extraErr.Error()).FontSize(12).TextColor(p.Danger)
					} else {
						ui.Text(c, s.tr("Parsed safely into argv tokens without a shell.")).FontSize(12).TextColor(p.TextMuted)
					}
				})
				inWrap := ui.Column(c).Shrink(0)
				if narrow {
					inWrap.FillWidth()
				} else {
					inWrap.Width(260)
				}
				inWrap.Children(func() {
					in := field.Input(c.Key("extra-"+rt), &extraVal, field.InputProps{
						Placeholder: runtimeExtraArgsPlaceholder(rt),
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
						Invalid:     extraErr != nil,
					}).Font(defaultAppFont).FontSize(12).Label(s.tr("Extra CLI arguments"))
					if in.Changed() {
						updated := s.settingsDraft.ConfigFor(rt)
						updated.ExtraArgs = extraVal
						s.settingsDraft.Runtimes[rt] = updated
						s.settingsSaved = false
					}
				})
			})

			// Custom Environment Variables
			envOpen := s.settingsEnvOpen || strings.TrimSpace(envText) != "" || envErr != nil
			ui.Column(c).FillWidth().Padding(10, 18, 12, 18).Gap(10).Children(func() {
				hdr := ui.ButtonBase(c.Key("toggle-env-" + rt)).Label(s.tr("Custom environment variables")).
					FillWidth().Height(30).Gap(7).Justify(ui.Start).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				hdr.Children(func() {
					chev := lucide.ChevronRight()
					if envOpen {
						chev = lucide.ChevronDown()
					}
					ui.Icon(c, chev).FontSize(14).TextColor(p.IconMuted).Shrink(0)
					ui.Text(c, s.tr("Custom environment variables")).FontSize(13.5).FontWeight(580).TextColor(p.Text).Grow(1)
					if len(parsedEnv) > 0 {
						ui.Text(c, fmt.Sprintf("%d", len(parsedEnv))).Font(defaultAppFont).FontFeatures("tnum").
							FontSize(12).TextColor(p.Accent).SingleLine()
					} else {
						ui.Text(c, s.tr("Optional")).FontSize(12).TextColor(p.TextSubtle).SingleLine()
					}
				}).OnClick(func() { s.settingsEnvOpen = !envOpen })

				if envOpen {
					ui.Column(c).FillWidth().Padding(0, 0, 0, 21).Gap(6).Children(func() {
						envBuf := s.settingsEnvText[rt]
						ta := field.TextArea(c.Key("env-"+rt), &envBuf, field.TextAreaProps{
							Placeholder: runtimeEnvPlaceholder(rt),
							Variant:     field.InputOutlined,
							MinRows:     2,
							MaxRows:     4,
							Invalid:     envErr != nil,
						}).Font(defaultAppFont).FontSize(12).Label(s.tr("Custom environment variables"))
						if ta.Changed() {
							s.settingsEnvText[rt] = envBuf
							s.settingsSaved = false
						}
						if envErr != nil {
							ui.Text(c, envErr.Error()).FontSize(12).TextColor(p.Danger)
						} else {
							ui.Text(c, s.tr("One KEY=VALUE per line (lines starting with # are ignored).")).FontSize(12).TextColor(p.TextSubtle)
						}
					})
				}
			})
		})
	})
}

func (s *desktop) settingsProviderAccountQuotaCard(c *ui.Context, p palette, rt string, info agent.Info, narrow bool) {
	acc := info.Account
	quota := info.Quota
	hasBuckets := quota != nil && len(quota.Buckets) > 0
	hasQuotaNote := quota != nil && quota.Note != ""
	if acc == nil && hasBuckets {
		// Defensive fallback: if live quota buckets are available while account/read timed out,
		// still render an account header row instead of showing orphan quota bars.
		acc = &agent.AccountInfo{LoggedIn: true}
	}
	showTokenNote := acc != nil && acc.LoggedIn && !hasBuckets && (acc.Endpoint != "" || acc.AuthMethod == "auth_token" || acc.AuthMethod == "api_key")

	s.settingsBoxGroup(c, p, s.tr("Account & quota"), func() {
		// Top row: Logged-in account identity + credits/resets chips
		if acc != nil {
			accRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(12).AlignItems(ui.Center)
			if hasBuckets || hasQuotaNote || showTokenNote {
				accRow.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
			}
			if narrow {
				accRow.Column().AlignItems(ui.Stretch)
			}
			accRow.Children(func() {
				ui.Row(c).Grow(1).MinWidth(0).Gap(11).AlignItems(ui.Center).Children(func() {
					tileBg, tileBd, tileFg, ic := p.SuccessSurface, p.Success.Alpha(0.24), p.Success, lucide.UserCheck()
					if !acc.LoggedIn {
						tileBg, tileBd, tileFg, ic = p.WarningSurface, p.Warning.Alpha(0.24), p.Warning, lucide.UserX()
					}
					ui.Box(c).Size(32, 32).Radius(8).Center().Shrink(0).
						Background(tileBg).Border(1, tileBd).Children(func() {
						ui.Icon(c, ic).FontSize(15).TextColor(tileFg)
					})
					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
							primary := s.tr("Not signed in")
							if acc.Email != "" {
								primary = acc.Email
							} else if acc.LoggedIn {
								primary = s.tr("Signed in")
								if m := s.authMethodDisplay(rt, acc.AuthMethod); m != "" && m != primary {
									primary += " · " + m
								}
							}
							ui.Text(c, primary).FontSize(13.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…")
							if acc.Plan != "" {
								ui.Row(c).Height(19).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
									Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
									ui.Text(c, acc.Plan).FontSize(11).FontWeight(620).TextColor(p.Accent).SingleLine()
								})
							}
							if acc.Workspace != "" {
								ui.Row(c).Height(19).Padding(0, 7).Radius(6).AlignItems(ui.Center).Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Text(c, acc.Workspace).FontSize(11).TextColor(p.TextMuted).SingleLine()
								})
							}
						})
						var subParts []string
						if !acc.LoggedIn {
							subParts = append(subParts, s.tr("Sign in with the official CLI to view account details and live quota."))
						} else {
							if acc.Email != "" {
								subParts = append(subParts, s.authMethodDisplay(rt, acc.AuthMethod))
							}
							if acc.Endpoint != "" {
								subParts = append(subParts, acc.Endpoint)
							}
							if len(subParts) == 0 {
								subParts = append(subParts, s.tr("Signed in via local CLI credentials."))
							}
						}
						ui.Text(c, strings.Join(subParts, " · ")).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
					})
				})

				if quota != nil && (quota.Unlimited || quota.Credits != "" || quota.ResetCredits > 0) {
					ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
						if quota.Unlimited {
							ui.Row(c).Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Background(p.SuccessSurface).Children(func() {
								ui.Icon(c, lucide.Sparkles()).FontSize(12).TextColor(p.Success).Shrink(0)
								ui.Text(c, s.tr("Unlimited")).FontSize(11.5).FontWeight(580).TextColor(p.Success).SingleLine()
							})
						} else if quota.Credits != "" {
							ui.Row(c).Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
								ui.Icon(c, lucide.Coins()).FontSize(12).TextColor(p.Accent).Shrink(0)
								ui.Text(c, s.tr("Credits")).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
								ui.Text(c, quota.Credits).Font(defaultAppFont).FontFeatures("tnum").FontSize(12).FontWeight(640).TextColor(p.Text).SingleLine()
							})
						}
						if quota.ResetCredits > 0 {
							ui.Row(c).Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
								ui.Icon(c, lucide.RotateCcw()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, fmt.Sprintf("%s ×%d", s.tr("Quota resets"), quota.ResetCredits)).
									Font(defaultAppFont).FontFeatures("tnum").FontSize(11.5).TextColor(p.TextMuted).SingleLine()
							})
						}
					})
				}
			})
		}

		if hasQuotaNote {
			note := s.tr(quota.Note)
			if hasBuckets {
				note += " · " + s.tr("Last fetched quota")
			}
			ui.Row(c).FillWidth().Padding(10, 18).Children(func() {
				ui.Text(c, note).FontSize(12).TextColor(p.Warning)
			})
		}

		// Quota Buckets grouped cleanly by model family / bucket group
		if hasBuckets {
			type bucketGroup struct {
				name    string
				buckets []agent.QuotaBucket
			}
			var groups []bucketGroup
			groupIdx := map[string]int{}
			for _, b := range quota.Buckets {
				gName := strings.TrimSpace(b.Group)
				idx, ok := groupIdx[gName]
				if !ok {
					idx = len(groups)
					groupIdx[gName] = idx
					groups = append(groups, bucketGroup{name: gName})
				}
				groups[idx].buckets = append(groups[idx].buckets, b)
			}
			showGroupHeaders := len(groups) > 1

			ui.Column(c).FillWidth().Padding(14, 18, 16, 18).Gap(14).Children(func() {
				tileSeq := 0
				for gi, grp := range groups {
					ui.Column(c.Key(fmt.Sprintf("quota-grp-%s-%d", rt, gi))).FillWidth().Gap(8).Children(func() {
						if showGroupHeaders && grp.name != "" {
							ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Icon(c, lucide.Layers()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, s.tr(grp.name)).FontSize(12).FontWeight(600).TextColor(p.TextMuted).SingleLine()
							})
						}
						// Render buckets in rows of 2 on desktop, stacked on narrow viewports
						perRow := 2
						if narrow || len(grp.buckets) == 1 {
							perRow = 1
						}
						for start := 0; start < len(grp.buckets); start += perRow {
							end := min(start+perRow, len(grp.buckets))
							ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
								for bi := start; bi < end; bi++ {
									s.quotaBucketTile(c, p, fmt.Sprintf("qb-%s-%d-%d", rt, gi, bi), grp.buckets[bi], tileSeq)
									tileSeq++
								}
							})
						}
					})
				}
			})
		} else if showTokenNote {
			ui.Row(c).FillWidth().Padding(11, 18).Gap(7).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, lucide.Info()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
				ui.Text(c, s.tr("No fixed quota window reported for custom endpoint / token auth.")).
					FontSize(12).TextColor(p.TextSubtle).Grow(1).MinWidth(0)
			})
		}
	})
}

func (s *desktop) quotaBucketTile(c *ui.Context, p palette, key string, b agent.QuotaBucket, seq int) {
	used := b.UsedPercent
	if used < 0 {
		used = 0
	}
	if used > 100 {
		used = 100
	}
	rem := 100.0 - used
	remInt := int(math.Round(rem))
	usedInt := int(math.Round(used))

	barCol := p.Success
	if rem < 10 {
		barCol = p.Danger
	} else if rem < 30 {
		barCol = p.Warning
	}
	enterAt := s.settingsQuotaEntered
	if c.Preferences().ReduceMotion || s.prefs.ReduceMotion || s.themeWave.active {
		enterAt = time.Time{}
	}
	stagger := time.Duration(seq) * 55 * time.Millisecond

	ui.Column(c.Key(key)).Grow(1).MinWidth(0).Padding(11, 13).Gap(8).Radius(10).
		Background(settingsGlassTint(p, 0.42, 0.34)).Border(1, p.BorderSubtle).Transition(p.Transition).Children(func() {
		// Top row: window title + remaining percentage
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			ui.Text(c, s.quotaWindowLabel(b)).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
			remText := fmt.Sprintf("%s %d%%", s.tr("Remaining"), remInt)
			if remInt <= 0 {
				remText = s.tr("Credits depleted")
			}
			ui.Text(c, remText).Font(defaultAppFont).FontFeatures("tnum").FontSize(12).FontWeight(640).TextColor(barCol).SingleLine().Shrink(0)
		})

		// Fluid animated remaining-capacity progress bar (smooth sweep on tab/agent switch + live value updates, 0 FPS at rest)
		animatedFluidFuelBar(c, key+"-bar", 6, float32(rem), enterAt, stagger, barCol, p.TextSubtle.Alpha(0.16))

		// Bottom metadata: used % + reset time
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			usedLbl := fmt.Sprintf("%d%% used", usedInt)
			if s.isZH() {
				usedLbl = fmt.Sprintf("已使用 %d%%", usedInt)
			}
			ui.Text(c, usedLbl).Font(defaultAppFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			if resetStr := s.formatQuotaReset(b.ResetsAt); resetStr != "" {
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Icon(c, lucide.Clock()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, resetStr).Font(defaultAppFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted).SingleLine()
				})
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

func (s *desktop) installActionButtons(c *ui.Context, p palette, rt string, opts []app.InstallOption, installed bool, latestVer string) {
	label := s.tr("Install now")
	icon := lucide.Download()
	variant := action.Primary
	if installed {
		label = s.tr("Update")
		if latestVer != "" {
			label = s.tr("Update to") + " v" + latestVer
		}
		icon = lucide.ArrowUpCircle()
		variant = action.Primary
	}
	ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
		lobeBtn(c, p, "install-btn-"+rt, label, btnOpts{
			Variant:  variant,
			Size:     ltheme.Small,
			Icon:     icon,
			Disabled: !s.connected,
		}).OnClick(func() { s.startInstallAction(rt, "", installed) })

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
			chosen := liquidDropdownMenu(c, "install-method-menu-"+rt, &s.installMethodMenu, menuItems, p, s.themeWave.active, func(trigger ui.Element) {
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
				s.startInstallAction(rt, chosen, installed)
			}
		}
	})
}

func (s *desktop) installJobPanel(c *ui.Context, p palette, rt string, job app.InstallJob) {
	isUpdate := job.Action == "update"
	bg, border, iconColor := p.AccentSurface.Alpha(0.6), p.Accent.Alpha(0.28), p.Accent
	verbRunning := s.tr("Installing")
	verbOK := s.tr("installed successfully")
	verbFail := s.tr("installation failed")
	verbCancel := s.tr("installation cancelled")
	if isUpdate {
		verbRunning = s.tr("Updating")
		verbOK = s.tr("updated successfully")
		verbFail = s.tr("update failed")
		verbCancel = s.tr("update cancelled")
	}
	headline := fmt.Sprintf("%s %s (%s)…", verbRunning, runtimeName(rt), s.installMethodLabel(job.Method))
	switch job.State {
	case app.InstallSucceeded:
		bg, border, iconColor = p.SuccessSurface, p.Success.Alpha(0.32), p.Success
		headline = fmt.Sprintf("%s %s", runtimeName(rt), verbOK)
		if job.Version != "" {
			headline += " · " + job.Version
		}
	case app.InstallFailed:
		bg, border, iconColor = p.DangerSurface.Alpha(0.65), p.Danger.Alpha(0.32), p.Danger
		headline = fmt.Sprintf("%s %s", runtimeName(rt), verbFail)
	case app.InstallCancelled:
		bg, border, iconColor = p.WarningSurface, p.Warning.Alpha(0.32), p.Warning
		headline = fmt.Sprintf("%s %s", runtimeName(rt), verbCancel)
	}

	ui.Column(c.Key("install-panel-"+rt)).FillWidth().Padding(10, 12).Gap(8).Radius(8).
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
			ui.Text(c, headline).FontSize(12.5).FontWeight(560).TextColor(p.Text).Grow(1).MinWidth(0)

			if job.State == app.InstallFailed || job.State == app.InstallCancelled {
				lobeBtn(c, p, "retry-install-"+rt, s.tr("Retry"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    lucide.RefreshCw(),
				}).OnClick(func() { s.startInstallAction(rt, job.Method, isUpdate) })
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
			ui.Text(c, job.BinaryPath).Font(defaultAppFont).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Selectable()
		}
		if strings.TrimSpace(job.Output) != "" && (job.State == app.InstallRunning || job.State == app.InstallFailed) {
			ui.Scroll(c.Key("install-log-" + rt)).MaxHeight(120).FillWidth().Radius(6).
				Background(p.CodeBg).Children(func() {
				ui.Column(c).FillWidth().Padding(8, 10).Children(func() {
					ui.Text(c, strings.TrimSpace(job.Output)).Font(defaultAppFont).FontSize(11).LineHeight(1.45).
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
		Padding(12, padX).Material(translucentGlassMaterial(p, settingsRailBase(p), 0.56, 0.50)).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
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

			if p.Nebula {
				nebulaSecondaryButton(c, p, "reset-rt-"+rt, s.tr("Reset"), lucide.RotateCcw(), 28, false, func() {
					s.resetRuntimeDraft(rt)
				})
				nebulaGradientButton(c, p, "save-runtime-settings", s.tr("Save & apply"), lucide.Save(), 28,
					hasErr || s.settingsSaving || (!dirty && !s.settingsSaved && s.settingsLoaded), s.saveRuntimeSettings)
			} else {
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
			}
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
				mode:  domain.ModeApprovalRequired,
				title: s.tr("Supervised"),
				desc:  s.tr("Read-only sandbox: Codex asks before editing files or running commands."),
				icon:  lucide.Lock(),
			},
			{
				mode:  domain.ModeAutoAcceptEdits,
				title: s.tr("Auto-accept edits"),
				desc:  s.tr("Workspace-write sandbox: auto-approves edits inside project; asks before commands or outside access."),
				icon:  lucide.PenLine(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto"),
				desc:  s.tr("Workspace-write sandbox: Codex auto-review approves routine actions and asks when unsure."),
				icon:  lucide.ShieldCheck(),
			},
			{
				mode:  domain.ModeFullAccess,
				title: s.tr("Full access"),
				desc:  s.tr("No sandbox: Codex runs commands and file edits without asking."),
				icon:  lucide.ShieldOff(),
			},
		}
	case "claude":
		return []modeOptionSpec{
			{
				mode:  domain.ModeApprovalRequired,
				title: s.tr("Supervised"),
				desc:  s.tr("Read-only plan mode: inspects code with Read, Glob, and Grep without editing files."),
				icon:  lucide.Lock(),
			},
			{
				mode:  domain.ModeAutoAcceptEdits,
				title: s.tr("Auto-accept edits"),
				desc:  s.tr("Auto-approves workspace file edits (acceptEdits); other actions remain restricted."),
				icon:  lucide.PenLine(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto"),
				desc:  s.tr("Claude auto mode: a classifier approves routine actions automatically."),
				icon:  lucide.ShieldCheck(),
			},
			{
				mode:  domain.ModeFullAccess,
				title: s.tr("Full access"),
				desc:  s.tr("Runs commands and edits without prompts. Independent Claude code reviewers always stay read-only."),
				icon:  lucide.ShieldOff(),
			},
		}
	default: // agy
		return []modeOptionSpec{
			{
				mode:  domain.ModeApprovalRequired,
				title: s.tr("Supervised"),
				desc:  s.tr("Follows CLI default policy without auto-approval."),
				icon:  lucide.Lock(),
			},
			{
				mode:  domain.ModeAutoAcceptEdits,
				title: s.tr("Auto-accept edits"),
				desc:  s.tr("Auto-approves file edits (accept-edits); other actions follow policy."),
				icon:  lucide.PenLine(),
			},
			{
				mode:  domain.ModeAuto,
				title: s.tr("Auto"),
				desc:  s.tr("AGY auto mode: approves routine workspace edits and safe commands."),
				icon:  lucide.ShieldCheck(),
			},
			{
				mode:  domain.ModeFullAccess,
				title: s.tr("Full access"),
				desc:  s.tr("Allows commands and edits without confirmation prompts."),
				icon:  lucide.ShieldOff(),
			},
		}
	}
}

func (s *desktop) permissionModeLabel(mode domain.PermissionMode) string {
	return s.permissionModeFullLabel(mode)
}

func (s *desktop) permissionModeBadge(c *ui.Context, p palette, mode domain.PermissionMode) {
	m := domain.NormalizePermissionMode(mode)
	label := s.permissionModeFullLabel(m)
	icon := permissionModeIcon(m)
	switch m {
	case domain.ModeAuto, domain.ModeAutoAcceptEdits:
		ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
			ui.Icon(c, icon).FontSize(11).TextColor(p.Accent).Shrink(0)
			ui.Text(c, label).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
		})
	default:
		ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
			Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
			ui.Icon(c, icon).FontSize(11).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, label).FontSize(10.5).FontWeight(550).TextColor(p.TextMuted).SingleLine()
		})
	}
}

func runtimeExtraArgsPlaceholder(rt string) string {
	switch rt {
	case "codex":
		return `--enable web_search_request`
	case "claude":
		return `--max-budget-usd 5`
	default:
		return `--verbose`
	}
}

func runtimeEnvPlaceholder(rt string) string {
	switch rt {
	case "codex":
		return "OPENAI_BASE_URL=https://...\nHTTPS_PROXY=http://127.0.0.1:7890"
	case "claude":
		return "ANTHROPIC_BASE_URL=https://...\nHTTPS_PROXY=http://127.0.0.1:7890"
	default:
		return "HTTPS_PROXY=http://127.0.0.1:7890"
	}
}

// Tab 2: Shortcuts (flat hairline table directly on canvas)
func (s *desktop) settingsShortcutsPage(c *ui.Context, p palette) {
	s.settingsPageHeader(c, p, s.tr("Shortcuts"),
		s.tr("Keyboard shortcuts for fast navigation across sessions, panels, and commands."), nil)

	type hkItem struct {
		label string
		desc  string
		keys  string
	}
	navKeys := []hkItem{
		{s.tr("Command palette"), s.tr("Jump to any session or run quick commands"), "mod+k"},
		{s.tr("New session"), s.tr("Create a new session in the current project"), "mod+n"},
		{s.tr("Toggle sidebar"), s.tr("Show or hide the left session list"), "mod+b"},
		{s.tr("Settings"), s.tr("Open or close this settings page"), "mod+comma"},
	}
	workKeys := []hkItem{
		{s.tr("Send"), s.tr("Send or queue the current message in composer"), "mod+enter"},
		{s.tr("Model picker"), s.tr("Open or close the agent and model picker"), "mod+m"},
		{s.tr("Toggle workspace panel"), s.tr("Show or hide Files, Changes, and Handoffs"), "mod+backslash"},
		{s.tr("Toggle terminal drawer"), s.tr("Open or collapse the persistent session terminal"), "mod+j"},
		{s.tr("Settle session"), s.tr("Move active session into or out of Settled"), "mod+e"},
	}

	renderGroup := func(title string, items []hkItem) {
		s.settingsFlatGroup(c, p, title, func() {
			for i, item := range items {
				hk := item
				s.settingsFlatRow(c, p, hk.label, hk.desc, i < len(items)-1, func() {
					display.Hotkey(c, hk.keys, display.HotkeyProps{Size: ltheme.Middle})
				})
			}
		})
	}
	renderGroup(s.tr("Navigation"), navKeys)
	renderGroup(s.tr("Conversation & Workspace"), workKeys)
}

// Tab 3: Data & Storage (flat hairline rows + quiet destructive action row)
func (s *desktop) settingsStoragePage(c *ui.Context, p palette) {
	s.settingsPageHeader(c, p, s.tr("Data & Storage"),
		s.tr("Inspect storage paths, detected CLIs, and manage the background worker process."), nil)

	dataDir := s.settingsDataDir
	if dataDir == "" {
		dataDir = s.client.DataDir
	}
	settingsPath := ""
	if dataDir != "" {
		settingsPath = filepath.Join(dataDir, "settings.json")
	}

	s.settingsFlatGroup(c, p, s.tr("Storage & Environment"), func() {
		readyCount := len(s.availableRuntimes())
		totalCount := len(domain.RegisteredRuntimes())
		s.settingsFlatRow(c, p, s.tr("Detected agents"), s.tr("CLI availability and version detection for this machine."), true, func() {
			ui.Row(c).Gap(10).AlignItems(ui.Center).Shrink(0).Children(func() {
				ui.Text(c, fmt.Sprintf("%d / %d %s", readyCount, totalCount, s.tr("ready"))).
					Font(defaultAppFont).FontFeatures("tnum").FontSize(12.5).TextColor(p.TextMuted).SingleLine()
				manageBtn := ui.ButtonBase(c.Key("storage-manage-agents")).Label(s.tr("Manage")).
					Height(28).Padding(0, 8, 0, 10).Gap(4).Radius(8).AlignItems(ui.Center).
					Background(settingsGlassControlBg(p, false)).Border(1, settingsGlassCardBorder(p)).Cursor(ui.CursorPointer).Transition(p.Transition)
				if manageBtn.Hovered() {
					manageBtn.Background(settingsGlassControlBg(p, true)).BorderColor(p.BorderStrong)
				}
				manageBtn.Children(func() {
					ui.Text(c, s.tr("Manage")).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine()
					ui.Icon(c, lucide.ChevronRight()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
				}).OnClick(func() { s.openSettings(1, s.settingsRuntime) })
			})
		})

		s.settingsFlatRow(c, p, s.tr("Data directory"), s.tr("Stores SQLite state, isolated Git worktrees, logs, and settings."), settingsPath != "", func() {
			ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, dataDir).Font(defaultAppFont).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(280).Selectable()
				if dataDir != "" {
					action.CopyButton(c.Key("copy-data-dir"), dataDir, action.CopyButtonProps{Size: ltheme.Small})
				}
			})
		})

		if settingsPath != "" {
			s.settingsFlatRow(c, p, s.tr("Runtime settings file"), s.tr("Persisted JSON file for CLI executables, permissions, and extra args."), false, func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, settingsPath).Font(defaultAppFont).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(280).Selectable()
					action.CopyButton(c.Key("copy-settings-file"), settingsPath, action.CopyButtonProps{Size: ltheme.Small})
				})
			})
		}
	})

	// Quiet destructive action row (Cindy DESIGN.md §473: flat row + danger-outlined button, no red box)
	s.settingsFlatGroup(c, p, s.tr("Danger zone"), func() {
		s.settingsFlatRow(c, p, s.tr("Background daemon"),
			s.tr("Closing the window stops active runs and exits the background worker together."),
			false,
			func() {
				doShutdown := func() {
					s.settings = false
					s.ask(s.tr("Stop daemon and quit"), func() {
						s.flushDraft(s.selected)
						s.closing.Store(true)
						s.call("shutdown", nil, nil, func(err error) {
							if err == nil {
								s.shuttingDown = true
								s.win.Close()
							} else {
								s.closing.Store(false)
							}
						})
					})
				}
				if p.Nebula {
					nebulaDangerButton(c, p, "shutdown-daemon", s.tr("Stop daemon and quit"), lucide.Power(), 28, false, !s.connected, doShutdown)
				} else {
					lobeBtn(c, p, "shutdown-daemon", s.tr("Stop daemon and quit"), btnOpts{
						Variant:  action.Default,
						Size:     ltheme.Small,
						Icon:     lucide.Power(),
						Danger:   true,
						Disabled: !s.connected,
					}).OnClick(doShutdown)
				}
			})
	})
}

// Tab 4: Usage & stats (Vortex Horizontal Quota Deck + 7-Day Reset Schedule + Telemetry Bento)
func (s *desktop) settingsUsagePage(c *ui.Context, p palette, narrow bool) {
	s.settingsPageHeader(c, p, s.tr("Usage & stats"),
		s.tr("Overview of sessions, agent turns, token usage, and project activity on this machine."), func() {
			settingsGlassButton(c, p, "usage-header-refresh", s.tr("Refresh quota"), lucide.RefreshCw(), true, s.probing, false, func() {
				s.probeForce()
				s.loadUsageStats()
			})
		})

	s.settingsQuotaDashboard(c, p, narrow)
	s.settingsUsageTelemetryDeck(c, p, narrow)
}

// --- Tab 5: Project Settings (unified frosted glass section cards) ---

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
		ui.Icon(c, lucide.Undo2()).FontSize(13.5).TextColor(p.IconMuted)
	}).OnClick(onClick)
	overlay.Tooltip(c, btn, label, overlay.TooltipProps{})
}

func (s *desktop) settingsProjectsPage(c *ui.Context, p palette) {
	allProjects := s.sortedAllProjects()
	if len(allProjects) == 0 {
		s.settingsPageHeader(c, p, s.tr("Project"),
			s.tr("Add a project from the sidebar to configure it here."), nil)
		ui.Column(c).FillWidth().Padding(32, 24).Gap(12).Radius(14).Clip().AlignItems(ui.Center).
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
			ui.Box(c).Size(40, 40).Radius(10).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
				ui.Icon(c, lucide.FolderPlus()).FontSize(20).TextColor(p.Accent)
			})
			ui.Text(c, s.tr("No projects added yet.")).FontSize(14).FontWeight(600).TextColor(p.Text)
			ui.Text(c, s.tr("Add a project from the sidebar to configure it here.")).FontSize(12.5).TextColor(p.TextMuted)
			lobeBtn(c, p, "settings-proj-empty-add", s.tr("Add project"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Middle,
				Icon:     lucide.FolderPlus(),
				Disabled: !s.connected,
			}).OnClick(s.pickProject)
		})
		return
	}

	// Ensure a valid project is selected
	proj := s.projectFor(s.settingsProjectID)
	if proj.ID == "" {
		if cur := s.projectFor(s.project); cur.ID != "" {
			proj = cur
		} else {
			proj = allProjects[0]
		}
		s.settingsProjectID = proj.ID
	}

	// Keep inline Name input draft synced when switching projects or after external update
	if s.settingsProjectNameID != proj.ID {
		s.settingsProjectNameID = proj.ID
		s.settingsProjectNameDraft = proj.Name
		s.settingsProjectNameFocused = false
		if proj.Icon != nil {
			s.settingsProjectIconText = proj.Icon.Text
		} else {
			s.settingsProjectIconText = ""
		}
	}

	// 1. Top Scope Sentence Bar: 设置应用于 [AI Vortex ⌄] ... [+ 添加项目]
	ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Padding(0, 2).Children(func() {
		ui.Text(c, s.tr("Applying settings for")).FontSize(13.5).TextColor(p.TextMuted).SingleLine().Shrink(0)
		s.settingsProjectScopeSelector(c, p, proj, allProjects)
		ui.Spacer(c)
		settingsGlassButton(c, p, "settings-projects-add", s.tr("Add project"), lucide.FolderPlus(), true, false, !s.connected, s.pickProject)
	})

	// 2. Project detail sections with smooth reveal when switching selected project
	projOrder := 0
	for i, pr := range allProjects {
		if pr.ID == proj.ID {
			projOrder = i
			break
		}
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	projProg, projDir, _ := s.settingsSubAnim.eval(c, "proj:"+proj.ID, projOrder, settingsSubRevealDur, reduceMotion, s.themeWave.active)
	projBody := ui.Column(c.Key("settings-proj-body-" + proj.ID)).FillWidth().Gap(16)
	if projProg < 0.999 {
		projBody.Translate(0, (1-projProg)*10*projDir).Opacity(0.18 + 0.82*projProg)
	}
	projBody.Children(func() {
		// 2. Harmonized Frosted Info Callout Strip
		ui.Row(c).FillWidth().Padding(11, 14).Gap(9).Radius(12).Clip().AlignItems(ui.Center).
			Material(translucentGlassMaterial(p, settingsSurfaceBase(p), 0.42, 0.36)).
			Border(1, p.Accent.Alpha(0.24)).Children(func() {
			ui.Icon(c, lucide.Info()).FontSize(14.5).TextColor(p.Accent).Shrink(0)
			ui.Text(c, s.tr("Manage this project's name, icon, pin/archive status, default model, and workspace mode here.")).
				FontSize(12.5).LineHeight(1.4).TextColor(p.TextMuted).Grow(1).MinWidth(0)
		})

		// 3. Section 1: Project Overview (Name, Project Icon, Pin, Archive)
		commitName := func() {
			next := strings.TrimSpace(s.settingsProjectNameDraft)
			if next == "" {
				s.settingsProjectNameDraft = proj.Name
				return
			}
			if next == proj.Name {
				return
			}
			s.updateProject(app.ProjectUpdateParams{
				ProjectID: proj.ID,
				Name:      &next,
			})
		}
		baseFolderName := lastPathSegment(proj.Path)
		canResetName := baseFolderName != "" && proj.Name != baseFolderName

		s.settingsBoxGroup(c, p, "", func() {
			// Row: Name
			var nameReset func()
			if canResetName {
				nameReset = func() {
					s.settingsResetIconButton(c, p, "proj-name-reset-"+proj.ID, s.tr("Reset name"), func() {
						n := baseFolderName
						s.settingsProjectNameDraft = n
						s.updateProject(app.ProjectUpdateParams{ProjectID: proj.ID, Name: &n})
					})
				}
			}
			s.settingsBoxRow(c, p, s.tr("Name"),
				s.tr("The name for this project in the sidebar and session lists."),
				true, nameReset, func() {
					box := ui.Row(c).Width(240).Height(32).Padding(0, 10).Radius(9).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.58, 0.42)).Border(1, settingsGlassCardBorder(p)).Transition(p.Transition)
					if box.FocusWithin() {
						box.Background(settingsGlassTint(p, 0.80, 0.56)).BorderColor(p.Accent)
					}
					box.Children(func() {
						in := ui.TextInputBase(c.Key("proj-name-input-"+proj.ID), &s.settingsProjectNameDraft).
							Label(s.tr("Project name")).Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false)
						in.OnSubmit(commitName)
						focused := in.Focused()
						if s.settingsProjectNameFocused && !focused {
							commitName()
						}
						s.settingsProjectNameFocused = focused
					})
				})

			// Row: Project Icon
			iconDesc := s.tr("Automatic")
			if proj.Icon != nil && !proj.Icon.IsZero() {
				if proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
					iconDesc = proj.Icon.Name
					if proj.Icon.Color != "" {
						iconDesc += " · " + proj.Icon.Color
					}
				} else {
					lbl := strings.TrimSpace(proj.Icon.Text)
					if lbl == "" {
						lbl = monogramLetters(proj.Name)
					}
					iconDesc = strings.ToUpper(lbl)
					if proj.Icon.Color != "" {
						iconDesc += " · " + proj.Icon.Color
					}
				}
			}
			var iconReset func()
			if proj.Icon != nil && !proj.Icon.IsZero() {
				iconReset = func() {
					s.settingsResetIconButton(c, p, "proj-icon-reset-"+proj.ID, s.tr("Reset icon"), func() {
						s.settingsProjectIconText = ""
						s.updateProject(app.ProjectUpdateParams{ProjectID: proj.ID, ResetIcon: true})
					})
				}
			}
			s.settingsBoxRow(c, p, s.tr("Project icon"), iconDesc, true, iconReset, func() {
				s.settingsProjectIconControl(c, p, proj)
			})

			// Row: Pin
			s.settingsBoxRow(c, p, s.tr("Pin"),
				s.tr("Pinned projects come first in project pickers."),
				true, nil, func() {
					pinned := proj.Pinned
					if p.Nebula {
						nebulaToggleSwitch(c, p, "proj-pin-switch-"+proj.ID, s.tr("Pin project"), pinned, false, func(next bool) {
							v := next
							s.updateProject(app.ProjectUpdateParams{
								ProjectID: proj.ID,
								Pinned:    &v,
							})
						})
						return
					}
					sw := ui.SwitchBase(c.Key("proj-pin-switch-"+proj.ID), &pinned).Label(s.tr("Pin project")).
						Size(38, 22).Padding(2).Radius(999).AlignItems(ui.Center).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if pinned {
						sw.Background(p.Accent).Justify(ui.End)
					} else {
						offBg := ui.Hex("#d5d9e2")
						if p.Dark {
							offBg = ui.Hex("#323544")
						}
						if sw.Hovered() {
							offBg = offBg.Mix(p.Text, 0.08)
						}
						sw.Background(offBg).Justify(ui.Start)
					}
					sw.Children(func() {
						ui.Box(c).Size(18, 18).Radius(9).Background(ui.Hex("#FFFFFF")).
							Shadow(0, 1, 3, 0, ui.RGBA(0, 0, 0, 0.22))
					})
					if sw.Changed() || pinned != proj.Pinned {
						next := pinned
						s.updateProject(app.ProjectUpdateParams{
							ProjectID: proj.ID,
							Pinned:    &next,
						})
					}
				})

			// Row: Archive
			archiveDesc := s.tr("Hides the project from project pickers. Threads and files are kept.")
			archiveBtnLabel := s.tr("Archive")
			archiveAriaLabel := s.tr("Archive") + ": " + proj.Name
			if proj.Archived {
				archiveDesc = s.tr("Hidden from project pickers. Threads and files are kept.")
				archiveBtnLabel = s.tr("Unarchive")
				archiveAriaLabel = s.tr("Unarchive") + ": " + proj.Name
			}
			s.settingsBoxRow(c, p, s.tr("Archive"), archiveDesc, false, nil, func() {
				settingsGlassButton(c, p, "proj-archive-btn-"+proj.ID, archiveBtnLabel, nil, false, false, false, func() {
					next := !proj.Archived
					s.updateProject(app.ProjectUpdateParams{
						ProjectID: proj.ID,
						Archived:  &next,
					})
				}).Label(archiveAriaLabel)
			})
		})

		// 4. Section 2: New sessions (Default Model + Effort/Speed + Workspace mode)
		effRT := proj.DefaultRuntime
		if effRT == "" {
			if s.prefs.LastRuntime != "" && s.probes[s.prefs.LastRuntime].Available {
				effRT = s.prefs.LastRuntime
			} else if avail := s.availableRuntimes(); len(avail) > 0 {
				effRT = avail[0]
			} else {
				effRT = "codex"
			}
		}
		rtCfg := s.runtimeSettings.ConfigFor(effRT)
		hasModelOverride := proj.DefaultRuntime != "" || proj.DefaultModel != "" ||
			proj.DefaultEffort != domain.EffortDefault || proj.DefaultServiceTier != domain.TierDefault
		modelDesc := s.tr("Model for new sessions in this project.")
		if !hasModelOverride {
			modelDesc += " " + s.tr("Follow global default") + "."
		}

		s.settingsBoxGroup(c, p, s.tr("New sessions"), func() {
			var modelReset func()
			if hasModelOverride {
				modelReset = func() {
					s.settingsResetIconButton(c, p, "proj-model-reset-"+proj.ID, s.tr("Reset to global default"), func() {
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:          proj.ID,
							ResetModelDefaults: true,
						})
					})
				}
			}
			s.settingsBoxRow(c, p, s.tr("Model"), modelDesc, true, modelReset, func() {
				// Fused single capsule showing [Logo] Model Effort ⌄, opening full 3-pane picker directly
				s.composerModelPopover(c, p, composerPickerOpts{
					Key:            "proj-default-model-" + proj.ID,
					AllowSwitchRT:  true,
					RuntimeID:      effRT,
					Model:          proj.DefaultModel,
					FallbackModel:  rtCfg.Model,
					Effort:         proj.DefaultEffort,
					SpeedTier:      proj.DefaultServiceTier,
					PermissionMode: rtCfg.Mode,
					Disabled:       false,
					QuickOpen:      &s.settingsProjectEffortPopOpen,
					FullOpen:       &s.settingsProjectModelPopOpen,
					StartFull:      true,
					OnSelectModel: func(rt, model string) {
						r, m := rt, model
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:      proj.ID,
							DefaultRuntime: &r,
							DefaultModel:   &m,
						})
					},
					OnSelectEffort: func(next domain.EffortLevel) {
						r, e := effRT, next
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:      proj.ID,
							DefaultRuntime: &r,
							DefaultEffort:  &e,
						})
					},
					OnSelectSpeed: func(next domain.ServiceTier) {
						r, sp := effRT, next
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:          proj.ID,
							DefaultRuntime:     &r,
							DefaultServiceTier: &sp,
						})
					},
				})
			})

			// Row: Workspace mode
			s.settingsBoxRow(c, p, s.tr("Workspace"),
				s.tr("Where new sessions in this project start."),
				false, nil, func() {
					if !proj.HasGitBaseline() {
						ui.Row(c).Height(30).Padding(0, 10).Gap(6).Radius(8).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
							ui.Icon(c, lucide.Folder()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
							ui.Text(c, s.tr("Plain folder mode")).FontSize(12.5).TextColor(p.TextMuted).SingleLine()
						})
						return
					}

					effWS := proj.EffectiveWorkspaceMode()
					wsLabel := s.tr("Current checkout")
					if effWS == domain.WorkspaceWorktree {
						wsLabel = s.tr("Isolated worktree")
					}
					wsItems := []overlay.MenuItem{
						{
							Key:   string(domain.WorkspaceLocal),
							Label: s.tr("Current checkout"),
							Icon: func() *ui.SVG {
								if effWS == domain.WorkspaceLocal {
									return lucide.Check()
								}
								return nil
							}(),
						},
						{
							Key:   string(domain.WorkspaceWorktree),
							Label: s.tr("Isolated worktree"),
							Icon: func() *ui.SVG {
								if effWS == domain.WorkspaceWorktree {
									return lucide.Check()
								}
								return nil
							}(),
						},
					}
					chosenWS := liquidDropdownMenu(c, "proj-ws-mode-"+proj.ID, &s.settingsProjectWorkspaceMenu, wsItems, p, s.themeWave.active, func(trigger ui.Element) {
						hovered := trigger.Hovered() || s.settingsProjectWorkspaceMenu
						trigger.Label(s.tr("Workspace")+": "+wsLabel).
							Height(30).Padding(0, 10).Gap(8).Radius(8).AlignItems(ui.Center).
							Background(settingsGlassControlBg(p, hovered)).Border(1, settingsGlassCardBorder(p)).Cursor(ui.CursorPointer).Transition(p.Transition)
						if hovered {
							trigger.BorderColor(p.BorderStrong)
						}
						trigger.Children(func() {
							ui.Text(c, wsLabel).FontSize(12.5).FontWeight(500).TextColor(p.Text).SingleLine()
							ui.Icon(c, lucide.ChevronDown()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
						})
					})
					if chosenWS != "" {
						nextWS := domain.WorkspaceMode(chosenWS)
						if nextWS != effWS {
							s.updateProject(app.ProjectUpdateParams{
								ProjectID:     proj.ID,
								WorkspaceMode: &nextWS,
							})
						}
					}
				})
		})

		// 5. Section 3: Project Extension Overrides (Skills / MCP / Plugins / Hooks)
		s.settingsProjectExtensionsSection(c, p, proj)

		// 6. Section 4: Checkouts (Local folder & Git repository status)
		s.settingsBoxGroup(c, p, s.tr("Checkouts"), func() {
			ui.Row(c).FillWidth().Padding(11, 18).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Text(c, s.tr("Local checkout directory and Git status. Removing a project never touches files on disk.")).
					FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			})
			ui.Row(c).FillWidth().Padding(14, 18).Gap(14).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						ui.Text(c, s.displayHostName()).FontSize(13.5).FontWeight(580).TextColor(p.Text).SingleLine()
						if proj.HasGitBaseline() && proj.Branch != "" {
							ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).
								Background(settingsGlassTint(p, 0.54, 0.42)).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
								ui.Icon(c, lucide.GitBranch()).FontSize(10.5).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, proj.Branch).Font(defaultAppFont).FontSize(11).TextColor(p.TextMuted).SingleLine()
							})
						} else {
							ui.Text(c, s.tr("Plain folder mode")).FontSize(11).TextColor(p.TextSubtle).
								Padding(1, 7).Radius(999).Background(settingsGlassTint(p, 0.54, 0.42)).Border(1, p.BorderSubtle).SingleLine().Shrink(0)
						}
					})
					if proj.Path != "" {
						ui.Text(c, proj.Path).Font(defaultAppFont).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Selectable()
					}
				})

				ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
					if proj.Path != "" {
						action.CopyButton(c.Key("proj-copy-path-"+proj.ID), proj.Path, action.CopyButtonProps{Size: ltheme.Small})
						openLabel := s.tr("Open folder")
						if runtime.GOOS == "darwin" {
							openLabel = s.tr("Open in Finder")
						}
						settingsGlassButton(c, p, "proj-open-folder-"+proj.ID, openLabel, lucide.FolderOpen(), false, false, false, func() {
							s.openFolderInOS(proj.Path)
						})
					}
				})
			})
		})

		// 6. Section 4: Danger (Remove project without touching files on disk)
		s.settingsBoxGroup(c, p, s.tr("Danger"), func() {
			s.settingsBoxRow(c, p, s.tr("Remove project"),
				s.tr("Deletes the project entry and its sessions. Files on disk are not touched."),
				false, nil, func() {
					if p.Nebula {
						nebulaDangerButton(c, p, "settings-remove-proj-"+proj.ID, s.tr("Remove project"), lucide.Trash2(), 28, false, !s.connected, func() {
							s.confirmRemoveProject(proj)
						}).Label(s.tr("Remove project") + ": " + proj.Name)
					} else {
						lobeBtn(c, p, "settings-remove-proj-"+proj.ID, s.tr("Remove project"), btnOpts{
							Variant:  action.Default,
							Size:     ltheme.Small,
							Icon:     lucide.Trash2(),
							Danger:   true,
							Disabled: !s.connected,
						}).Label(s.tr("Remove project") + ": " + proj.Name).OnClick(func() {
							s.confirmRemoveProject(proj)
						})
					}
				})
		})
	})
}

func lastPathSegment(raw string) string {
	clean := strings.TrimRight(strings.TrimSpace(raw), `/\`)
	if clean == "" {
		return ""
	}
	idx := strings.LastIndexAny(clean, `/\`)
	if idx >= 0 {
		clean = clean[idx+1:]
	}
	if clean == "." || clean == ".." {
		return ""
	}
	return clean
}

func (s *desktop) settingsProjectScopeSelector(c *ui.Context, p palette, current domain.Project, allProjects []domain.Project) {
	trigger := ui.ButtonBase(c.Key("settings-project-scope-trigger")).Label(s.tr("Project")+": "+current.Name).
		Height(30).Padding(0, 10, 0, 8).Gap(7).Radius(999).AlignItems(ui.Center).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	hovered := trigger.Hovered() || s.settingsProjectPopOpen
	trigger.Background(settingsGlassControlBg(p, hovered)).Border(1, settingsGlassCardBorder(p))
	if hovered {
		trigger.BorderColor(p.BorderStrong)
	}
	if !glassIsSolid(p.GlassLevel) {
		trigger.Shadow(0, 1, 4, 0, settingsGlassCardShadow(p))
	}
	trigger.Children(func() {
		projectBadge(c, current, p.Dark, 18)
		ui.Text(c, current.Name).FontSize(13).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(200)
		if current.Archived {
			ui.Text(c, s.tr("Archived")).FontSize(10.5).TextColor(p.TextSubtle).
				Padding(1, 5).Radius(4).Background(p.Surface).SingleLine().Shrink(0)
		}
		ui.Icon(c, lucide.ChevronDown()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
	})
	if trigger.Clicked() {
		s.settingsProjectPopOpen = !s.settingsProjectPopOpen
		if s.settingsProjectPopOpen {
			s.settingsProjectQuery = ""
		}
	}

	ui.PopoverBase(c.Key("settings-project-scope-pop"), trigger, &s.settingsProjectPopOpen, func(panel ui.Element) {
		panel.AttachTo(trigger, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
		panel.Width(296).Radius(14).Material(liquidDropdownMaterial(p, s.themeWave.active)).
			Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(motion.Popup())

		panel.Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				// Search bar when there are multiple projects
				if len(allProjects) > 3 {
					ui.Row(c).FillWidth().Height(36).Padding(0, 10).Gap(7).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
						ui.Icon(c, lucide.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
						ui.TextInputBase(c.Key("settings-proj-scope-search"), &s.settingsProjectQuery).
							Placeholder(s.tr("Search projects…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Search projects…")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					})
				}

				q := strings.ToLower(strings.TrimSpace(s.settingsProjectQuery))
				var activeList, archivedList []domain.Project
				for _, pr := range allProjects {
					if q != "" && !strings.Contains(strings.ToLower(pr.Name+" "+pr.Path), q) {
						continue
					}
					if pr.Archived {
						archivedList = append(archivedList, pr)
					} else {
						activeList = append(activeList, pr)
					}
				}

				ui.Scroll(c.Key("settings-proj-scope-list")).MaxHeight(280).FillWidth().Children(func() {
					ui.Column(c).FillWidth().Padding(5).Gap(1).Children(func() {
						if len(activeList) == 0 && len(archivedList) == 0 {
							ui.Row(c).FillWidth().Padding(16, 10).Center().Children(func() {
								ui.Text(c, s.tr("No matching projects.")).FontSize(12.5).TextColor(p.TextMuted)
							})
							return
						}

						renderItem := func(pr domain.Project) {
							item := pr
							sel := item.ID == current.ID
							row := ui.ButtonBase(c.Key("settings-scope-opt-"+item.ID)).Label(item.Name).
								FillWidth().Padding(7, 8).Gap(9).Radius(8).AlignItems(ui.Center).
								Justify(ui.Start).Cursor(ui.CursorPointer)
							styleGlassOptionRow(row, p, sel, row.Hovered())
							row.Children(func() {
								projectBadge(c, item, p.Dark, 18)
								ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
									weight := 490
									if sel {
										weight = 600
									}
									ui.Text(c, item.Name).FontSize(12.5).FontWeight(weight).TextColor(p.Text).SingleLine().Ellipsis("…")
									if item.Path != "" {
										ui.Text(c, item.Path).Font(defaultAppFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
									}
								})
								if item.Pinned && !item.Archived {
									ui.Icon(c, lucide.Pin()).FontSize(11.5).TextColor(p.Accent).Shrink(0)
								}
								if sel {
									ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
								}
							}).OnClick(func() {
								s.settingsProjectID = item.ID
								s.settingsProjectNameID = ""
								s.settingsProjectPopOpen = false
							})
						}

						for _, pr := range activeList {
							renderItem(pr)
						}
						if len(archivedList) > 0 {
							if len(activeList) > 0 {
								ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(4, 6)
							}
							ui.Text(c, s.tr("Archived")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(4, 8, 2, 8)
							for _, pr := range archivedList {
								renderItem(pr)
							}
						}
					})
				})
			})
		})
	})
}

func (s *desktop) settingsProjectIconControl(c *ui.Context, p palette, proj domain.Project) {
	ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
		projectBadge(c, proj, p.Dark, 24)

		btn := ui.ButtonBase(c.Key("proj-choose-icon-"+proj.ID)).Label(s.tr("Choose icon")).
			Height(30).Padding(0, 11).Radius(8).AlignItems(ui.Center).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		btnHov := btn.Hovered() || s.settingsProjectIconPopOpen
		btn.Background(settingsGlassControlBg(p, btnHov)).Border(1, settingsGlassCardBorder(p))
		if btnHov {
			btn.BorderColor(p.BorderStrong)
		}
		btn.Children(func() {
			ui.Text(c, s.tr("Choose icon")).FontSize(12.5).FontWeight(520).TextColor(p.Text).SingleLine()
		})
		if btn.Clicked() {
			s.settingsProjectIconPopOpen = !s.settingsProjectIconPopOpen
			if s.settingsProjectIconPopOpen {
				if proj.Icon != nil {
					s.settingsProjectIconText = proj.Icon.Text
				} else {
					s.settingsProjectIconText = ""
				}
			}
		}

		ui.PopoverBase(c.Key("proj-icon-pop-"+proj.ID), btn, &s.settingsProjectIconPopOpen, func(panel ui.Element) {
			panel.AttachTo(btn, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
			panel.Width(284).Padding(14).Radius(16).Material(liquidPopoverMaterial(p, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
				Clip().TextColor(p.Text).Transition(motion.Popup())

			curKind := "monogram"
			curColor := ""
			curSym := "folder"
			curText := ""
			if proj.Icon != nil {
				if proj.Icon.Kind == "lucide" {
					curKind = "lucide"
				}
				curColor = proj.Icon.Color
				if proj.Icon.Name != "" {
					curSym = proj.Icon.Name
				}
				curText = proj.Icon.Text
			}

			applyIcon := func(kind, color, name, text string) {
				ic := &domain.ProjectIcon{
					Kind:  kind,
					Color: color,
					Name:  name,
					Text:  strings.ToUpper(strings.TrimSpace(text)),
				}
				s.updateProject(app.ProjectUpdateParams{
					ProjectID: proj.ID,
					Icon:      ic,
				})
			}

			panel.Children(func() {
				ui.Column(c).FillWidth().Gap(12).Children(func() {
					// Style segmented tabs: Monogram vs Lucide Symbol
					ui.Row(c).FillWidth().Gap(4).Padding(3).Radius(9).
						Background(settingsGlassTint(p, 0.44, 0.30)).Border(1, settingsGlassCardBorder(p)).Children(func() {
						tabBtn := func(key, label string, active bool, onClick func()) {
							tb := ui.ButtonBase(c.Key("icon-tab-" + key)).Label(label).
								Grow(1).Basis(0).Height(26).Radius(6).Center().Cursor(ui.CursorPointer)
							styleGlassOptionRow(tb, p, active, tb.Hovered())
							fg, wt := p.TextMuted, 500
							if active {
								fg, wt = p.Accent, 600
							}
							tb.Children(func() {
								ui.Text(c, label).FontSize(12).FontWeight(wt).TextColor(fg).SingleLine()
							}).OnClick(onClick)
						}
						tabBtn("mono", s.tr("Monogram"), curKind != "lucide", func() {
							applyIcon("monogram", curColor, "", curText)
						})
						tabBtn("sym", s.tr("Symbol"), curKind == "lucide", func() {
							applyIcon("lucide", curColor, curSym, "")
						})
					})

					// Color swatches row (8 curated T3 colors)
					ui.Column(c).FillWidth().Gap(6).Children(func() {
						ui.Text(c, s.tr("Color")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle)
						ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
							for _, sw := range projectColorSwatches {
								swatch := sw
								sel := curColor == swatch.Key
								b := ui.ButtonBase(c.Key("icon-col-"+swatch.Key)).Label(swatch.Key).
									Size(24, 24).Radius(12).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
								if sel {
									b.Border(2, p.Text)
								}
								b.Children(func() {
									ui.Box(c).Size(16, 16).Radius(8).Background(ui.Hex(swatch.SwatchDot))
								}).OnClick(func() {
									applyIcon(curKind, swatch.Key, curSym, curText)
								})
							}
						})
					})

					if curKind == "lucide" {
						// 12 Lucide symbol grid (2 rows x 6 cols)
						ui.Column(c).FillWidth().Gap(6).Children(func() {
							ui.Text(c, s.tr("Symbol")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle)
							for rowIdx := 0; rowIdx < len(projectSymbols); rowIdx += 6 {
								end := min(rowIdx+6, len(projectSymbols))
								ui.Row(c).FillWidth().Justify(ui.SpaceBetween).Gap(4).Children(func() {
									for _, sym := range projectSymbols[rowIdx:end] {
										sp := sym
										sel := curSym == sp.Key
										sb := ui.ButtonBase(c.Key("icon-sym-"+sp.Key)).Label(sp.Key).
											Size(38, 34).Radius(8).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
										if sel {
											sb.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.45))
										} else if sb.Hovered() {
											sb.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
										} else {
											sb.Background(settingsGlassTint(p, 0.50, 0.34)).Border(1, settingsGlassCardBorder(p))
										}
										icCol := p.IconMuted
										if sel {
											icCol = p.Accent
										}
										sb.Children(func() {
											ui.Icon(c, sp.Icon()).FontSize(16).TextColor(icCol)
										}).OnClick(func() {
											applyIcon("lucide", curColor, sp.Key, "")
										})
									}
								})
							}
						})
					} else {
						// Custom 1-2 character monogram input
						ui.Column(c).FillWidth().Gap(6).Children(func() {
							ui.Text(c, s.tr("Custom text")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle)
							ui.Row(c).FillWidth().Height(32).Padding(0, 10).Radius(8).AlignItems(ui.Center).
								Background(settingsGlassTint(p, 0.56, 0.36)).Border(1, settingsGlassCardBorder(p)).Children(func() {
								in := ui.TextInputBase(c.Key("icon-mono-text-"+proj.ID), &s.settingsProjectIconText).
									Placeholder(monogramLetters(proj.Name)).PlaceholderColor(p.TextSubtle).
									Label(s.tr("Custom text")).Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false)
								if in.Changed() {
									runes := []rune(strings.ToUpper(strings.TrimSpace(s.settingsProjectIconText)))
									if len(runes) > 2 {
										runes = runes[:2]
										s.settingsProjectIconText = string(runes)
									}
									applyIcon("monogram", curColor, "", string(runes))
								}
							})
						})
					}

					// Footer: Reset to Automatic
					ui.Row(c).FillWidth().Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).
						AlignItems(ui.Center).Justify(ui.End).Children(func() {
						lobeBtn(c, p, "icon-reset-auto-"+proj.ID, s.tr("Reset icon"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    lucide.Undo2(),
						}).OnClick(func() {
							s.settingsProjectIconText = ""
							s.updateProject(app.ProjectUpdateParams{ProjectID: proj.ID, ResetIcon: true})
							s.settingsProjectIconPopOpen = false
						})
					})
				})
			})
		})
	})
}
