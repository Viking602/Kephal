package ui

import (
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
)

type topToastKind int

const (
	topToastSuccess topToastKind = iota
	topToastInfo
	topToastWarning
	topToastError
)

type topToastPhase int

const (
	topToastIdle topToastPhase = iota
	topToastEntering
	topToastHolding
	topToastLeaving
)

const (
	topToastEnterDur   = 280 * time.Millisecond
	topToastRefreshDur = 170 * time.Millisecond
	topToastHoldDur    = 2300 * time.Millisecond
	topToastLeaveDur   = 220 * time.Millisecond
	topToastResumeHold = 850 * time.Millisecond
)

type topToastState struct {
	phase         topToastPhase
	kind          topToastKind
	msg           string
	seq           int
	pendingPush   bool
	pendingKind   topToastKind
	pendingMsg    string
	pendingManual bool // user clicked dismiss
	phaseStart    time.Time
	enterDur      time.Duration
	enterFrom     float32
	holdDur       time.Duration
	leaveFrom     float32
	pausedByHover bool
}

func (s *desktop) pushTopToast(kind topToastKind, msg string) {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return
	}
	s.topToast.pendingPush = true
	s.topToast.pendingKind = kind
	s.topToast.pendingMsg = msg
	s.topToast.pendingManual = false
	s.topToast.seq++
}

func (s *desktop) pushSaveToast(msg string) {
	s.pushTopToast(topToastSuccess, msg)
}

func (s *desktop) pushInfoToast(msg string) {
	s.pushTopToast(topToastInfo, msg)
}

func (s *desktop) dismissTopToast() {
	if s.topToast.phase == topToastIdle && !s.topToast.pendingPush {
		return
	}
	s.topToast.pendingPush = false
	s.topToast.pendingManual = true
}

// topToastDropEase is a crisp ease-out curve with a subtle ~2.5% spring settle
// so the toast glides down smoothly from the top window edge.
func topToastDropEase(u float32) float32 {
	u = clamp01(u)
	const c1 = float32(0.85)
	const c3 = c1 + 1
	t := u - 1
	return 1 + c3*t*t*t + c1*t*t
}

// topToastRetractEase accelerates smoothly upward so the toast tucks cleanly
// back above the top window edge.
func topToastRetractEase(u float32) float32 {
	u = clamp01(u)
	return u * u * (0.4 + 0.6*u)
}

// renderTopToast draws a dedicated top-most overlay layer above the workbench
// and Settings modal. Save & status notifications slide down from the top edge,
// hold cleanly at 0 FPS (pausing on hover), and smoothly retract back up.
func (s *desktop) renderTopToast(c *ui.Context, p palette, winW float32) {
	t := &s.topToast
	now := c.Now()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	// Consume pending dismiss click.
	if t.pendingManual {
		t.pendingManual = false
		t.pausedByHover = false
		if reduceMotion {
			t.phase = topToastIdle
			t.msg = ""
			return
		}
		if t.phase != topToastIdle && t.phase != topToastLeaving {
			curPos := t.currentPos(now)
			t.phase = topToastLeaving
			t.phaseStart = now
			t.leaveFrom = max(curPos, 0.05)
		}
	}

	// Consume newly pushed notification using the deterministic UI frame clock.
	if t.pendingPush {
		t.pendingPush = false
		wasActive := t.phase != topToastIdle
		curPos := t.currentPos(now)
		t.kind = t.pendingKind
		t.msg = t.pendingMsg
		t.pausedByHover = false
		t.holdDur = topToastHoldDur
		if reduceMotion {
			t.phase = topToastHolding
			t.phaseStart = now
		} else if wasActive && curPos > 0.72 {
			// Already visible: give a subtle downward nudge & reset hold timer.
			t.phase = topToastEntering
			t.phaseStart = now
			t.enterDur = topToastRefreshDur
			t.enterFrom = 0.86
		} else {
			t.phase = topToastEntering
			t.phaseStart = now
			t.enterDur = topToastEnterDur
			t.enterFrom = clamp01(curPos)
		}
	}

	if t.phase == topToastIdle || t.msg == "" {
		return
	}

	// Advance state machine.
	var pos float32
	var opacity float32 = 1
	var scale float32 = 1
	switch t.phase {
	case topToastEntering:
		dur := t.enterDur
		if dur <= 0 {
			dur = topToastEnterDur
		}
		elapsed := now.Sub(t.phaseStart)
		if reduceMotion || elapsed >= dur {
			t.phase = topToastHolding
			t.phaseStart = now
			pos = 1
			if t.holdDur <= 0 {
				t.holdDur = topToastHoldDur
			}
			c.After(t.holdDur)
		} else {
			raw := clamp01(float32(elapsed) / float32(dur))
			eased := topToastDropEase(raw)
			pos = t.enterFrom + (1-t.enterFrom)*eased
			opacity = clamp01(t.enterFrom + (1-t.enterFrom)*raw*2.1)
			scale = 0.95 + 0.05*clamp01(pos)
			c.AnimationFrame()
		}

	case topToastHolding:
		pos = 1
		opacity = 1
		scale = 1
		if !t.pausedByHover {
			hold := t.holdDur
			if hold <= 0 {
				hold = topToastHoldDur
			}
			elapsed := now.Sub(t.phaseStart)
			if elapsed >= hold {
				if reduceMotion {
					t.phase = topToastIdle
					t.msg = ""
					return
				}
				t.phase = topToastLeaving
				t.phaseStart = now
				t.leaveFrom = 1
				c.AnimationFrame()
			} else {
				c.After(hold - elapsed)
			}
		}

	case topToastLeaving:
		elapsed := now.Sub(t.phaseStart)
		if reduceMotion || elapsed >= topToastLeaveDur {
			t.phase = topToastIdle
			t.msg = ""
			return
		}
		raw := clamp01(float32(elapsed) / float32(topToastLeaveDur))
		ret := topToastRetractEase(raw)
		pos = t.leaveFrom * (1 - ret)
		opacity = clamp01((1 - raw) * 1.35)
		scale = 0.955 + 0.045*clamp01(pos)
		c.AnimationFrame()
	}

	// Visual styling calibrated for crisp legibility over both Light & Dark Liquid Glass sheets.
	var accent ui.Color
	var ic *ui.SVG
	switch t.kind {
	case topToastInfo:
		accent = p.Accent
		ic = lucide.Info()
	case topToastWarning:
		accent = p.Warning
		ic = lucide.TriangleAlert()
	case topToastError:
		accent = p.Danger
		ic = lucide.TriangleAlert()
	default:
		accent = p.Success
		ic = lucide.CheckCircle2()
	}

	tintRatio := float32(0.08)
	borderAlpha := float32(0.34)
	badgeAlpha := float32(0.14)
	if p.Dark {
		tintRatio = 0.14
		borderAlpha = 0.42
		badgeAlpha = 0.18
	}
	pillBg := frostedOpaqueFallback(p.PanelOpaque).Mix(accent, tintRatio).Alpha(0.96)
	pillBorder := accent.Alpha(borderAlpha)

	topMargin := float32(12)
	maxPillW := clampF32(winW-40, 220, 560)
	slideY := -(float32(60)) * (1 - pos)

	ui.Overlay(c.Key("vortex-top-toast-overlay"), func() {
		// Top-edge clipped PassThrough host: clicks outside the pill always fall through
		// to the Settings modal / workbench underneath, while the pill emerges straight
		// down from y=0 and tucks completely back above y=0 when retracting.
		strip := ui.Row(c.Key("vortex-top-toast-strip")).
			Absolute().Top(0).Left(0).Width(winW).
			Justify(ui.Center).AlignItems(ui.Start).
			Padding(topMargin, 16, 22, 16).
			Clip().PassThrough()

		strip.Children(func() {
			pill := ui.Row(c.Key("vortex-top-toast-pill")).
				Role(ui.RoleAlert).Label(t.msg).
				MinHeight(38).MaxWidth(maxPillW).
				Padding(7, 10, 7, 12).Gap(9).Radius(999).
				AlignItems(ui.Center).
				Background(pillBg).
				Border(1, pillBorder).
				Shadow(0, 10, 28, 0, liquidGlassShadow(p))

			if slideY != 0 {
				pill.Translate(0, slideY)
			}
			if scale < 0.999 {
				pill.Scale(scale, scale)
			}
			if opacity < 0.999 {
				pill.Opacity(opacity)
			}

			if s.settingsOutsidePressed && (!pill.PressedOutside() || pill.Pressed() || pill.Hovered()) {
				s.settingsOutsidePressed = false
			}

			// Hover-to-pause while resting; resumes short countdown on pointer exit.
			if t.phase == topToastHolding {
				hov := pill.Hovered()
				if hov && !t.pausedByHover {
					t.pausedByHover = true
				} else if !hov && t.pausedByHover {
					t.pausedByHover = false
					t.phaseStart = now
					t.holdDur = topToastResumeHold
					c.After(topToastResumeHold)
				}
			}

			pill.Children(func() {
				ui.Box(c).Size(22, 22).Radius(11).Center().Shrink(0).
					Background(accent.Alpha(badgeAlpha)).Children(func() {
					ui.Icon(c, ic).FontSize(13.5).TextColor(accent)
				})

				ui.Text(c, t.msg).
					FontSize(12.5).FontWeight(580).TextColor(p.Text).
					SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)

				xBtn := ui.ButtonBase(c.Key("vortex-top-toast-dismiss")).Label(s.tr("Dismiss")).
					Size(22, 22).Radius(11).Center().Shrink(0).Cursor(ui.CursorPointer)
				if xBtn.Hovered() {
					xBtn.Background(settingsGlassHoverBg(p))
				}
				xBtn.Children(func() {
					ui.Icon(c, lucide.X()).FontSize(11.5).TextColor(p.TextMuted)
				}).OnClick(s.dismissTopToast)
			})
		})
	})
}

func (t *topToastState) currentPos(now time.Time) float32 {
	switch t.phase {
	case topToastHolding:
		return 1
	case topToastEntering:
		dur := t.enterDur
		if dur <= 0 {
			dur = topToastEnterDur
		}
		raw := clamp01(float32(now.Sub(t.phaseStart)) / float32(dur))
		return clamp01(t.enterFrom + (1-t.enterFrom)*topToastDropEase(raw))
	case topToastLeaving:
		raw := clamp01(float32(now.Sub(t.phaseStart)) / float32(topToastLeaveDur))
		return clamp01(t.leaveFrom * (1 - topToastRetractEase(raw)))
	default:
		return 0
	}
}

// settingsErrorAlert renders a dismissible inline error alert scoped to its own clear callback.
// Success / save notifications always use the top drop-down overlay toast (pushSaveToast).
func (s *desktop) settingsErrorAlert(c *ui.Context, p palette, key, msg string, onDismiss func()) {
	if strings.TrimSpace(msg) == "" {
		return
	}
	ui.Row(c).FillWidth().Padding(9, 13).Gap(8).Radius(10).AlignItems(ui.Center).
		Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.32)).Children(func() {
		ui.Icon(c, lucide.TriangleAlert()).FontSize(14).TextColor(p.Danger).Shrink(0)
		ui.Text(c, msg).FontSize(12).TextColor(p.Text).Grow(1).MinWidth(0)
		xBtn := ui.ButtonBase(c.Key(key)).Label(s.tr("Dismiss")).
			Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
		if xBtn.Hovered() {
			xBtn.Background(settingsGlassHoverBg(p))
		}
		xBtn.Children(func() {
			ui.Icon(c, lucide.X()).FontSize(12).TextColor(p.TextMuted)
		}).OnClick(func() {
			if onDismiss != nil {
				onDismiss()
			}
		})
	})
}
