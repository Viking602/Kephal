package ui

import (
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/ui/kubai"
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
	topToastEnterDur         = 280 * time.Millisecond
	topToastRefreshDur       = 170 * time.Millisecond
	topToastHoldDur          = 2300 * time.Millisecond
	topToastAlertHoldDur     = 3800 * time.Millisecond
	topToastLeaveDur         = 220 * time.Millisecond
	topToastResumeHold       = 850 * time.Millisecond
	topToastReconnectAnimDur = 1850 * time.Millisecond // 280ms enter + 1850ms hold + 220ms leave = 2350ms (<= 2.4s)
	topToastReconnectFlatDur = 2350 * time.Millisecond // ReduceMotion total hold (<= 2.4s)
)

type topToastState struct {
	phase          topToastPhase
	kind           topToastKind
	msg            string
	icon           *ui.SVG
	seq            int
	pendingPush    bool
	pendingKind    topToastKind
	pendingMsg     string
	pendingIcon    *ui.SVG
	pendingHoldDur time.Duration
	pendingManual  bool // user clicked dismiss
	phaseStart     time.Time
	enterDur       time.Duration
	enterFrom      float32
	holdDur        time.Duration
	leaveFrom      float32
	pausedByHover  bool

	// Sticky disconnected-state pill animation inside the same top overlay strip.
	discActive     bool
	discPhaseStart time.Time
}

func (s *desktop) pushTopToast(kind topToastKind, msg string) {
	s.pushTopToastOpts(kind, msg, nil, 0)
}

func (s *desktop) pushTopToastOpts(kind topToastKind, msg string, icon *ui.SVG, holdDur time.Duration) {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return
	}
	s.topToast.pendingPush = true
	s.topToast.pendingKind = kind
	s.topToast.pendingMsg = msg
	s.topToast.pendingIcon = icon
	s.topToast.pendingHoldDur = holdDur
	s.topToast.pendingManual = false
	s.topToast.seq++
}

func (s *desktop) pushSaveToast(msg string) {
	s.pushTopToast(topToastSuccess, msg)
}

func (s *desktop) pushInfoToast(msg string) {
	s.pushTopToast(topToastInfo, msg)
}

func (s *desktop) pushWarningToast(msg string) {
	s.pushTopToast(topToastWarning, msg)
}

func (s *desktop) pushErrorToast(msg string) {
	s.pushTopToast(topToastError, msg)
}

func (s *desktop) dismissTopToast() {
	if s.topToast.phase == topToastIdle && !s.topToast.pendingPush {
		return
	}
	s.topToast.pendingPush = false
	s.topToast.pendingManual = true
}

func (s *desktop) hasVisibleTopNotification() bool {
	if s.topToast.phase != topToastIdle || s.topToast.pendingPush {
		return true
	}
	return !s.connected && !s.starting && !s.disconnectDismissed
}

// drainLegacyNotice routes any legacy s.notice assignment straight into the
// unified top drop-down toast so no view ever falls back to an inline banner.
func (s *desktop) drainLegacyNotice() {
	if msg := strings.TrimSpace(s.notice); msg != "" {
		s.pushWarningToast(msg)
		s.notice = ""
	}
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

func topToastPillStyle(p palette, accent ui.Color) (bg, border ui.Color, badgeAlpha float32) {
	tintRatio := float32(0.08)
	borderAlpha := float32(0.34)
	badgeAlpha = 0.14
	if p.Dark {
		tintRatio = 0.14
		borderAlpha = 0.42
		badgeAlpha = 0.18
	}
	bg = frostedOpaqueFallback(p.PanelOpaque).Mix(accent, tintRatio).Alpha(0.96)
	border = accent.Alpha(borderAlpha)
	return bg, border, badgeAlpha
}

// renderTopToast draws the SINGLE unified top-most notification overlay layer
// above the workbench, dialogs, and Settings modal. ALL notifications (save
// confirmations, warnings, errors, and backend disconnect/reconnect notices)
// use this exact centered liquid-glass drop-down pill so layout never jumps.
func (s *desktop) renderTopToast(c *ui.Context, p palette, winW float32) {
	t := &s.topToast
	now := c.Now()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	// Drain any legacy s.notice assignments unconditionally.
	s.drainLegacyNotice()

	// Track daemon connection transitions into the same unified top notification layer.
	if !s.connected && !s.starting {
		s.wasDisconnected = true
	} else if s.connected && (s.wasDisconnected || !s.reconnectedUntil.IsZero()) {
		s.wasDisconnected = false
		s.disconnectDismissed = false
		s.reconnectedUntil = time.Time{}
		reconnHold := topToastReconnectAnimDur
		if reduceMotion {
			reconnHold = topToastReconnectFlatDur
		}
		s.pushTopToastOpts(topToastSuccess, s.tr("Reconnected"), kubai.Wifi(), reconnHold)
	}
	showDisconnected := !s.connected && !s.starting && !s.disconnectDismissed

	// Animate sticky disconnected pill entry using the exact same drop-down curve.
	var discPos float32
	var discOpacity float32 = 1
	var discScale float32 = 1
	if showDisconnected {
		if !t.discActive {
			t.discActive = true
			t.discPhaseStart = now
		}
		if reduceMotion {
			discPos = 1
		} else {
			elapsed := now.Sub(t.discPhaseStart)
			if elapsed >= topToastEnterDur {
				discPos = 1
			} else {
				raw := clamp01(float32(elapsed) / float32(topToastEnterDur))
				discPos = topToastDropEase(raw)
				discOpacity = clamp01(raw * 2.1)
				discScale = 0.95 + 0.05*clamp01(discPos)
				c.AnimationFrame()
			}
		}
	} else {
		t.discActive = false
	}

	// Consume pending dismiss click for transient toast.
	if t.pendingManual {
		t.pendingManual = false
		t.pausedByHover = false
		if reduceMotion {
			t.phase = topToastIdle
			t.msg = ""
			t.icon = nil
		} else if t.phase != topToastIdle && t.phase != topToastLeaving {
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
		t.icon = t.pendingIcon
		t.pendingIcon = nil
		t.pausedByHover = false
		hold := t.pendingHoldDur
		t.pendingHoldDur = 0
		if hold <= 0 {
			hold = topToastHoldDur
			if t.kind == topToastWarning || t.kind == topToastError {
				hold = topToastAlertHoldDur
			}
		}
		t.holdDur = hold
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

	// Advance transient toast state machine accurately across any elapsed wall-clock jump.
	if t.phase == topToastEntering {
		dur := t.enterDur
		if dur <= 0 {
			dur = topToastEnterDur
		}
		elapsed := now.Sub(t.phaseStart)
		if reduceMotion || elapsed >= dur {
			if reduceMotion {
				t.phaseStart = now
			} else {
				t.phaseStart = t.phaseStart.Add(dur)
			}
			t.phase = topToastHolding
			if t.holdDur <= 0 {
				t.holdDur = topToastHoldDur
			}
		}
	}
	if t.phase == topToastHolding && !t.pausedByHover {
		hold := t.holdDur
		if hold <= 0 {
			hold = topToastHoldDur
		}
		elapsed := now.Sub(t.phaseStart)
		if elapsed >= hold {
			if reduceMotion {
				t.phase = topToastIdle
				t.msg = ""
				t.icon = nil
			} else {
				t.phase = topToastLeaving
				t.phaseStart = t.phaseStart.Add(hold)
				t.leaveFrom = 1
			}
		}
	}
	if t.phase == topToastLeaving {
		elapsed := now.Sub(t.phaseStart)
		if reduceMotion || elapsed >= topToastLeaveDur {
			t.phase = topToastIdle
			t.msg = ""
			t.icon = nil
		}
	}

	showTransient := t.phase != topToastIdle && t.msg != ""
	if !showTransient && !showDisconnected {
		return
	}

	var pos float32
	var opacity float32 = 1
	var scale float32 = 1
	if showTransient {
		switch t.phase {
		case topToastEntering:
			dur := t.enterDur
			if dur <= 0 {
				dur = topToastEnterDur
			}
			raw := clamp01(float32(now.Sub(t.phaseStart)) / float32(dur))
			eased := topToastDropEase(raw)
			pos = t.enterFrom + (1-t.enterFrom)*eased
			opacity = clamp01(t.enterFrom + (1-t.enterFrom)*raw*2.1)
			scale = 0.95 + 0.05*clamp01(pos)
			c.AnimationFrame()

		case topToastHolding:
			pos = 1
			opacity = 1
			scale = 1
			if !t.pausedByHover {
				hold := t.holdDur
				if hold <= 0 {
					hold = topToastHoldDur
				}
				rem := hold - now.Sub(t.phaseStart)
				if rem > 0 {
					c.After(rem)
				}
			}

		case topToastLeaving:
			raw := clamp01(float32(now.Sub(t.phaseStart)) / float32(topToastLeaveDur))
			ret := topToastRetractEase(raw)
			pos = t.leaveFrom * (1 - ret)
			opacity = clamp01((1 - raw) * 1.35)
			scale = 0.955 + 0.045*clamp01(pos)
			c.AnimationFrame()
		}
	}

	topMargin := float32(12)
	maxPillW := clampF32(winW-40, 220, 620)

	ui.Overlay(c.Key("kephal-top-toast-overlay"), func() {
		// Top-edge clipped PassThrough host: clicks outside the pills always fall through
		// to the Settings modal / workbench underneath, while every notification emerges
		// straight down from y=0 and tucks cleanly back above y=0 when retracting.
		strip := ui.Column(c.Key("kephal-top-toast-strip")).
			Absolute().Top(0).Left(0).Width(winW).
			AlignItems(ui.Center).
			Padding(topMargin, 16, 22, 16).Gap(8).
			Clip().PassThrough()

		strip.Children(func() {
			if showDisconnected {
				discBg, discBorder, discBadgeAlpha := topToastPillStyle(p, p.Warning)
				discSlideY := -(float32(60)) * (1 - discPos)
				discPill := ui.Row(c.Key("conn-banner-disconnected")).
					Role(ui.RoleAlert).Label(s.tr("Backend disconnected · Reconnecting…")).
					MinHeight(38).MaxWidth(maxPillW).
					Padding(7, 10, 7, 12).Gap(9).Radius(19).
					AlignItems(ui.Center).
					Background(discBg).
					Border(1, discBorder).
					Shadow(0, 10, 28, 0, liquidGlassShadow(p))
				if discSlideY != 0 {
					discPill.Translate(0, discSlideY)
				}
				if discScale < 0.999 {
					discPill.Scale(discScale, discScale)
				}
				if discOpacity < 0.999 {
					discPill.Opacity(discOpacity)
				}
				if s.settingsOutsidePressed && (!discPill.PressedOutside() || discPill.Pressed() || discPill.Hovered()) {
					s.settingsOutsidePressed = false
				}
				discPill.Children(func() {
					ui.Box(c).Size(22, 22).Radius(11).Center().Shrink(0).
						Background(p.Warning.Alpha(discBadgeAlpha)).Children(func() {
						ui.Icon(c, kubai.WifiOff()).FontSize(13.5).TextColor(p.Warning)
					})
					ui.Text(c, s.tr("Backend disconnected · Reconnecting…")).
						FontSize(12.5).FontWeight(580).LineHeight(1.38).TextColor(p.Text).
						Shrink(1).MinWidth(0)

					retryBtn := ui.ButtonBase(c.Key("conn-banner-retry")).Label(s.tr("Retry")).
						Height(24).Padding(0, 10).Gap(4).Radius(12).Center().Shrink(0).Cursor(ui.CursorPointer).
						Background(p.Warning.Alpha(0.14)).Border(1, p.Warning.Alpha(0.36)).Transition(p.Transition)
					if retryBtn.Hovered() {
						retryBtn.Background(p.Warning.Alpha(0.24))
					}
					retryBtn.Children(func() {
						ui.Icon(c, kubai.RefreshCw()).FontSize(11).TextColor(p.Warning).Shrink(0)
						ui.Text(c, s.tr("Retry")).FontSize(11.5).FontWeight(600).TextColor(p.Warning).SingleLine()
					}).OnClick(s.retryConnect)

					closeBtn := ui.ButtonBase(c.Key("conn-banner-close")).Label(s.tr("Close")).
						Size(22, 22).Radius(11).Center().Shrink(0).Cursor(ui.CursorPointer)
					if closeBtn.Hovered() {
						closeBtn.Background(settingsGlassHoverBg(p))
					}
					closeBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextMuted)
					}).OnClick(func() { s.disconnectDismissed = true })
				})
			}

			if showTransient {
				var accent ui.Color
				var ic *ui.SVG
				switch t.kind {
				case topToastInfo:
					accent = p.Accent
					ic = kubai.Info()
				case topToastWarning:
					accent = p.Warning
					ic = kubai.TriangleAlert()
				case topToastError:
					accent = p.Danger
					ic = kubai.TriangleAlert()
				default:
					accent = p.Success
					ic = kubai.CheckCircle2()
				}
				if t.icon != nil {
					ic = t.icon
				}

				pillBg, pillBorder, badgeAlpha := topToastPillStyle(p, accent)
				slideY := -(float32(60)) * (1 - pos)

				pill := ui.Row(c.Key("kephal-top-toast-pill")).
					Role(ui.RoleAlert).Label(t.msg).
					MinHeight(38).MaxWidth(maxPillW).
					Padding(7, 10, 7, 12).Gap(9).Radius(19).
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
						FontSize(12.5).FontWeight(580).LineHeight(1.38).TextColor(p.Text).
						Shrink(1).MinWidth(0)

					xBtn := ui.ButtonBase(c.Key("kephal-top-toast-dismiss")).Label(s.tr("Dismiss")).
						Size(22, 22).Radius(11).Center().Shrink(0).Cursor(ui.CursorPointer)
					if xBtn.Hovered() {
						xBtn.Background(settingsGlassHoverBg(p))
					}
					xBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextMuted)
					}).OnClick(s.dismissTopToast)
				})
			}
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
