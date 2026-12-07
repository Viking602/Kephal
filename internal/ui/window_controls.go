package ui

import (
	"runtime"
	"sync"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type lazyCaptionSVG struct {
	once sync.Once
	svg  *ui.SVG
	raw  string
}

func (l *lazyCaptionSVG) get() *ui.SVG {
	l.once.Do(func() {
		l.svg = ui.MustParseSVG([]byte(l.raw))
	})
	return l.svg
}

// Crisp Windows 11 Fluent-proportioned vector glyphs (12x12 viewBox, 1.15-1.2px stroke)
// rendered inside the floating Liquid Glass topbar capsule so window controls never
// overflow the rounded capsule edges on Windows.
var (
	winCaptionMinimizeSVG = lazyCaptionSVG{raw: `<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12" fill="none"><path d="M1.5 6H10.5" fill="none" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/></svg>`}
	winCaptionMaximizeSVG = lazyCaptionSVG{raw: `<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12" fill="none"><path d="M3.25 1.75H8.75A1.5 1.5 0 0 1 10.25 3.25V8.75A1.5 1.5 0 0 1 8.75 10.25H3.25A1.5 1.5 0 0 1 1.75 8.75V3.25A1.5 1.5 0 0 1 3.25 1.75Z" fill="none" stroke="currentColor" stroke-width="1.15" stroke-linejoin="round"/></svg>`}
	winCaptionRestoreSVG  = lazyCaptionSVG{raw: `<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12" fill="none"><path d="M3 3.5H7.25A1.25 1.25 0 0 1 8.5 4.75V9A1.25 1.25 0 0 1 7.25 10.25H3A1.25 1.25 0 0 1 1.75 9V4.75A1.25 1.25 0 0 1 3 3.5Z" fill="none" stroke="currentColor" stroke-width="1.15" stroke-linejoin="round"/><path d="M3.75 3.5V3A1.25 1.25 0 0 1 5 1.75H9A1.25 1.25 0 0 1 10.25 3V7A1.25 1.25 0 0 1 9 8.25H8.5" fill="none" stroke="currentColor" stroke-width="1.15" stroke-linecap="round" stroke-linejoin="round"/></svg>`}
	winCaptionCloseSVG    = lazyCaptionSVG{raw: `<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12" fill="none"><path d="M2.25 2.25L9.75 9.75M9.75 2.25L2.25 9.75" fill="none" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/></svg>`}
)

// useCustomWindowsCaption reports whether Kephal should draw concentric Liquid Glass
// Minimize / Maximize / Close controls inside the floating topbar capsule (Windows with
// mygo.WindowOptions.HideWindowButtons=true, plus explicit test opt-in).
func (s *desktop) useCustomWindowsCaption() bool {
	rx := s.rxInit()
	if rx.winFullScreen.Get() {
		return false
	}
	if c := s.currentViewCtx(); c != nil {
		bar := c.TitleBar().Get()
		if bar.Left > 0 || bar.Right > 0 {
			// Native system controls (macOS traffic lights or OS caption bar) are active.
			return false
		}
	}
	if s.forceCustomWinControls {
		return true
	}
	return runtime.GOOS == "windows" && s.win != nil
}

// hasModalCoveringTopbar prevents the invisible Win32 Snap-Layout HTMAXBUTTON overlay
// from intercepting pointer hover/clicks while a modal overlay covers the workbench.
func (s *desktop) hasModalCoveringTopbar() bool {
	rx := s.rxInit()
	return rx.settings.Get() || rx.paletteOpen.Get() || rx.pickerOpen.Get() ||
		rx.imageViewerOpen.Get() || rx.handoffOpen.Get() || rx.reviewOpen.Get() || rx.needsConfirm.Get()
}

func (s *desktop) triggerWindowMinimize() {
	if s.winMinimizeFn != nil {
		s.winMinimizeFn()
		return
	}
	if s.win != nil {
		s.win.Minimize()
	}
}

func (s *desktop) triggerWindowMaximizeToggle() {
	if s.winMaximizeToggleFn != nil {
		s.winMaximizeToggleFn()
		return
	}
	if s.win == nil {
		return
	}
	if s.win.IsMaximized() {
		s.win.Unmaximize()
		s.winMaximized = false
		s.rxInit().winMaximized.Set(false)
	} else {
		s.win.Maximize()
		s.winMaximized = true
		s.rxInit().winMaximized.Set(true)
	}
}

func (s *desktop) triggerWindowClose() {
	if s.winCloseFn != nil {
		s.winCloseFn()
		return
	}
	if s.win != nil {
		s.win.Close()
	}
}

var winCaptionBtnTransition = &ui.Transition{
	Animation: ui.Animation{Duration: 80 * time.Millisecond, Ease: ui.EaseOut},
	Colors:    true,
}

// renderWindowsCaptionControls renders concentric 32x28px rounded (8px radius) window
// control buttons seated cleanly inside the 40px (14px radius) floating Liquid Glass
// topbar capsule (6px top/bottom/right margin => exact concentric 14-6=8px corner arc).
// Marking the maximize button with .MaximizeButton() preserves native Windows 11 Snap Layouts.
func (s *desktop) renderWindowsCaptionControls(keyPrefix string, allowSnap func() bool) {
	rx := s.rxInit()
	closeHoverBg := style.Hex("#C42B1C")
	closePressBg := style.Hex("#C42B1C").Alpha(0.84)
	closeHoverFg := style.Hex("#FFFFFF")

	ui.Row().Key(keyPrefix).Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		// Subtle vertical hairline separating workbench dock toggles from window controls.
		ui.Box().Style(
			style.Width(1), style.Height(14),
			style.Background(func() style.Color { return s.pal().BorderStrong.Alpha(0.36) }),
			style.Margin(0, 4, 0, 2), style.NoShrink(true),
		)

		renderBtn := func(key string, label func() string, glyph func() *ui.SVG, isClose, withSnap bool, onClick func()) {
			btnStyle := style.Dynamic(func() style.Attr {
				p := s.pal()
				inactive := s.windowStateInit && !rx.windowFocused.Get()
				restFg := p.TextMuted
				if inactive {
					restFg = p.TextSubtle.Alpha(0.72)
				}
				hoverBg := style.RGBA(20, 24, 34, 0.075)
				pressBg := style.RGBA(20, 24, 34, 0.13)
				if p.Dark {
					hoverBg = style.RGBA(255, 255, 255, 0.11)
					pressBg = style.RGBA(255, 255, 255, 0.17)
				}
				var animAttr style.Attr
				if !p.ReduceMotion && !p.InstantTransition {
					animAttr = ui.Animate(winCaptionBtnTransition)
				}
				if isClose {
					return style.Of(
						style.Background(style.Transparent),
						style.TextColor(restFg),
						style.Hover(style.Background(closeHoverBg), style.TextColor(closeHoverFg)),
						style.Pressed(style.Background(closePressBg), style.TextColor(closeHoverFg)),
						animAttr,
					)
				}
				return style.Of(
					style.Background(style.Transparent),
					style.TextColor(restFg),
					style.Hover(style.Background(hoverBg), style.TextColor(p.Text)),
					style.Pressed(style.Background(pressBg), style.TextColor(p.Text)),
					animAttr,
				)
			})
			btn := ui.ButtonBase().Key(key).Label(label).Style(
				style.Width(32), style.Height(28),
				style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Center),
				style.NoShrink(true), style.Cursor(style.CursorPointer),
				btnStyle,
			)
			if withSnap {
				btn.MaximizeButton()
			}
			btn.Children(func() {
				ui.Icon(glyph).Style(style.FontSize(11.5))
			}).OnClick(onClick)
		}

		renderBtn(keyPrefix+"-min", s.trSig("Minimize"), func() *ui.SVG { return winCaptionMinimizeSVG.get() }, false, false, s.triggerWindowMinimize)
		maxLabel := func() string {
			_ = rx.language.Get()
			if rx.winMaximized.Get() {
				return s.tr("Restore")
			}
			return s.tr("Maximize")
		}
		maxGlyph := func() *ui.SVG {
			if rx.winMaximized.Get() {
				return winCaptionRestoreSVG.get()
			}
			return winCaptionMaximizeSVG.get()
		}
		snapCond := func() bool { return allowSnap == nil || allowSnap() }
		ui.Show(snapCond, func() {
			renderBtn(keyPrefix+"-max", maxLabel, maxGlyph, false, true, s.triggerWindowMaximizeToggle)
		}, func() {
			renderBtn(keyPrefix+"-max", maxLabel, maxGlyph, false, false, s.triggerWindowMaximizeToggle)
		})
		renderBtn(keyPrefix+"-close", s.trSig("Close"), func() *ui.SVG { return winCaptionCloseSVG.get() }, true, false, s.triggerWindowClose)
	})
}
