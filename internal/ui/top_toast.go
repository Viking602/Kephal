package ui

import (
	"strings"
	"time"

	"github.com/egoist/mygo/style"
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

	// Sticky disconnected-state pill tracking inside the same top overlay strip.
	discActive     bool
	discPhaseStart time.Time
}

type topToastDisplay struct {
	visible bool
	seq     int
	kind    topToastKind
	msg     string
	icon    *ui.SVG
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
	s.bumpTopToast()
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
	s.bumpTopToast()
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
	msg := strings.TrimSpace(s.notice)
	if msg == "" {
		msg = strings.TrimSpace(s.rxInit().notice.Peek())
	}
	if msg != "" {
		s.setNotice("")
		s.pushWarningToast(msg)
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

func topToastPillStyle(p palette, accent style.Color) (bg, border style.Color, badgeAlpha float32) {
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

func topToastKindAccent(p palette, kind topToastKind) style.Color {
	switch kind {
	case topToastInfo:
		return p.Accent
	case topToastWarning:
		return p.Warning
	case topToastError:
		return p.Danger
	default:
		return p.Success
	}
}

func topToastDisplayIcon(d topToastDisplay) *ui.SVG {
	if d.icon != nil {
		return d.icon
	}
	switch d.kind {
	case topToastInfo:
		return kubai.Info()
	case topToastWarning, topToastError:
		return kubai.TriangleAlert()
	default:
		return kubai.CheckCircle2()
	}
}

// renderTopToast draws the SINGLE unified top-most notification overlay layer
// above the workbench, dialogs, and Settings modal. ALL notifications (save
// confirmations, warnings, errors, and backend disconnect/reconnect notices)
// use this exact centered liquid-glass drop-down pill so layout never jumps.
func (s *desktop) renderTopToast() {
	c := ui.Current()
	rx := s.rxInit()
	t := &s.topToast

	toastSig := ui.NewSignal(topToastDisplay{})
	hovered := ui.NewSignal(false)
	mounted := ui.NewSignal(true)

	var phaseCancel func()
	stopPhaseTimer := func() {
		if phaseCancel != nil {
			phaseCancel()
			phaseCancel = nil
		}
	}
	ui.OnCleanup(func() {
		mounted.Set(false)
		stopPhaseTimer()
	})

	reduceMotionNow := func() bool {
		return rx.reduceMotion.Peek() || s.prefs.ReduceMotion || c.Preferences().ReduceMotion
	}

	var startLeave func()
	var enterHold func()

	finishIdle := func() {
		phaseCancel = nil
		t.phase = topToastIdle
		t.msg = ""
		t.icon = nil
		t.pausedByHover = false
	}

	startLeave = func() {
		stopPhaseTimer()
		t.pausedByHover = false
		toastSig.Set(topToastDisplay{})
		if reduceMotionNow() {
			finishIdle()
			return
		}
		t.phase = topToastLeaving
		t.phaseStart = c.Now()
		t.leaveFrom = 1
		phaseCancel = c.After(topToastLeaveDur, finishIdle)
	}

	scheduleHold := func(dur time.Duration) {
		stopPhaseTimer()
		if dur <= 0 {
			dur = topToastHoldDur
		}
		t.holdDur = dur
		t.phaseStart = c.Now()
		if hovered.Peek() {
			t.pausedByHover = true
			return
		}
		t.pausedByHover = false
		phaseCancel = c.After(dur, startLeave)
	}

	enterHold = func() {
		phaseCancel = nil
		t.phase = topToastHolding
		scheduleHold(t.holdDur)
	}

	consumePending := func() {
		now := c.Now()
		rm := reduceMotionNow()

		if t.pendingManual {
			t.pendingManual = false
			t.pausedByHover = false
			stopPhaseTimer()
			toastSig.Set(topToastDisplay{})
			if rm {
				finishIdle()
			} else if t.phase != topToastIdle && t.phase != topToastLeaving {
				t.phase = topToastLeaving
				t.phaseStart = now
				t.leaveFrom = 1
				phaseCancel = c.After(topToastLeaveDur, finishIdle)
			}
		}

		if t.pendingPush {
			t.pendingPush = false
			wasActive := t.phase != topToastIdle && toastSig.Peek().visible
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
			toastSig.Set(topToastDisplay{
				visible: true,
				seq:     t.seq,
				kind:    t.kind,
				msg:     t.msg,
				icon:    t.icon,
			})
			stopPhaseTimer()
			if rm {
				t.phase = topToastHolding
				scheduleHold(hold)
			} else {
				enterDur := topToastEnterDur
				if wasActive {
					enterDur = topToastRefreshDur
					t.enterFrom = 0.86
				} else {
					t.enterFrom = 0
				}
				t.phase = topToastEntering
				t.phaseStart = now
				t.enterDur = enterDur
				phaseCancel = c.After(enterDur, enterHold)
			}
		}
	}

	type topToastWatchKey struct {
		connected   bool
		starting    bool
		wasDisc     bool
		discDismiss bool
		reconnUntil time.Time
		notice      string
		toastRev    uint64
	}
	ui.Watch(func() topToastWatchKey {
		return topToastWatchKey{
			connected:   rx.connected.Get(),
			starting:    rx.starting.Get(),
			wasDisc:     rx.wasDisconnected.Get(),
			discDismiss: rx.disconnectDismissed.Get(),
			reconnUntil: rx.reconnectedUntil.Get(),
			notice:      rx.notice.Get(),
			toastRev:    rx.topToastRev.Get(),
		}
	}, func(k, _ topToastWatchKey) {
		// Drain any legacy notice into the unified top toast.
		s.drainLegacyNotice()

		// Track daemon connection transitions into the same unified top notification layer.
		if !k.connected && !k.starting {
			if !s.wasDisconnected {
				s.wasDisconnected = true
				rx.wasDisconnected.Set(true)
			}
			if !k.discDismiss && !t.discActive {
				t.discActive = true
				t.discPhaseStart = c.Now()
			} else if k.discDismiss {
				t.discActive = false
			}
		} else {
			t.discActive = false
			if k.connected && (k.wasDisc || !k.reconnUntil.IsZero()) {
				s.wasDisconnected = false
				rx.wasDisconnected.Set(false)
				s.disconnectDismissed = false
				rx.disconnectDismissed.Set(false)
				s.reconnectedUntil = time.Time{}
				rx.reconnectedUntil.Set(time.Time{})
				reconnHold := topToastReconnectAnimDur
				if reduceMotionNow() {
					reconnHold = topToastReconnectFlatDur
				}
				s.pushTopToastOpts(topToastSuccess, s.tr("Reconnected"), kubai.Wifi(), reconnHold)
			}
		}

		consumePending()
	})

	showDisconnected := func() bool {
		return mounted.Get() && !rx.connected.Get() && !rx.starting.Get() && !rx.disconnectDismissed.Get()
	}
	showTransient := func() bool {
		d := toastSig.Get()
		return mounted.Get() && d.visible && d.msg != ""
	}

	winSize := c.Size()
	maxPillW := func() float32 {
		return clampF32(winSize.Get().Width-40, 220, 620)
	}

	pillMotion := style.Dynamic(func() style.Attr {
		if s.pal().ReduceMotion {
			return style.Attr{}
		}
		return style.Of(
			ui.Animate(&ui.Transition{
				Animation:    ui.Animation{Duration: topToastEnterDur, Ease: topToastDropEase},
				ExitDuration: topToastLeaveDur,
				ExitEase:     topToastRetractEase,
				Opacity:      true,
				Pose:         true,
			}),
			style.Enter(style.Opacity(0), style.Y(-60), style.Scale(0.95)),
			style.Exit(style.Opacity(0), style.Y(-60), style.Scale(0.955)),
		)
	})

	const topMargin = float32(12)

	// MyGo's toast viewport stays above dialogs opened after the workbench mounts.
	ui.ToastViewportBase(func(strip ui.Element) {
		strip.Key("kephal-top-toast-strip").Style(
			style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0),
			style.Align(style.Center), style.Padding(topMargin, 16, 22, 16), style.Gap(8),
			style.Overflow(style.Clip),
		).PassThrough(true)

		strip.Children(func() {
			ui.Show(showDisconnected, func() {
				discPill := ui.Row().Key("conn-banner-disconnected").
					Role(ui.RoleAlert).Label(s.trSig("Backend disconnected · Reconnecting…")).
					Style(
						style.MinHeight(38), style.MaxWidth(maxPillW),
						style.Padding(7, 10, 7, 12), style.Gap(9), style.Radius(19),
						style.Align(style.Center),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							discBg, discBorder, _ := topToastPillStyle(p, p.Warning)
							return style.Of(
								style.Background(discBg),
								style.BorderWidth(1), style.BorderColor(discBorder),
								style.Shadow(style.BoxShadow{X: 0, Y: 10, Blur: 28, Spread: 0, Color: liquidGlassShadow(p)}),
							)
						}),
						pillMotion,
					)
				discPill.OnPressInside(func() { s.settingsOutsidePressed = false })
				discPill.Children(func() {
					ui.Box().Style(
						style.Width(22), style.Height(22), style.Radius(11),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.Background(func() style.Color {
							p := s.pal()
							_, _, a := topToastPillStyle(p, p.Warning)
							return p.Warning.Alpha(a)
						}),
					).Children(func() {
						ui.Icon(kubai.WifiOff()).Style(
							style.FontSize(13.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
						)
					})
					ui.Text(s.trSig("Backend disconnected · Reconnecting…")).Style(
						style.FontSize(12.5), style.FontWeight(580), style.LineHeight(1.38),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.Shrink(1), style.MinWidth(0),
					)

					retryBtn := ui.ButtonBase().Key("conn-banner-retry").Label(s.trSig("Retry")).Style(
						style.Height(24), style.Padding(0, 10), style.Gap(4), style.Radius(12),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.Cursor(style.CursorPointer), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.Background(p.Warning.Alpha(0.14)),
								style.BorderColor(p.Warning.Alpha(0.36)),
								style.Hover(style.Background(p.Warning.Alpha(0.24))),
								p.TransitionAttr,
							)
						}),
					)
					retryBtn.Children(func() {
						ui.Icon(kubai.RefreshCw()).Style(
							style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
							style.NoShrink(true),
						)
						ui.Text(s.trSig("Retry")).Style(
							style.FontSize(11.5), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
							style.SingleLine(true),
						)
					}).OnClick(s.retryConnect)

					closeBtn := ui.ButtonBase().Key("conn-banner-close").Label(s.trSig("Close")).Style(
						style.Width(22), style.Height(22), style.Radius(11),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							return style.Hover(style.Background(settingsGlassHoverBg(s.pal())))
						}),
					)
					closeBtn.Children(func() {
						ui.Icon(kubai.X()).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					}).OnClick(func() {
						s.disconnectDismissed = true
						rx.disconnectDismissed.Set(true)
					})
				})
			})

			ui.Show(showTransient, func() {
				pill := ui.Row().Key("kephal-top-toast-pill").
					Role(ui.RoleAlert).Label(func() string { return toastSig.Get().msg }).
					Style(
						style.MinHeight(38), style.MaxWidth(maxPillW),
						style.Padding(7, 10, 7, 12), style.Gap(9), style.Radius(19),
						style.Align(style.Center),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							accent := topToastKindAccent(p, toastSig.Get().kind)
							pillBg, pillBorder, _ := topToastPillStyle(p, accent)
							return style.Of(
								style.Background(pillBg),
								style.BorderWidth(1), style.BorderColor(pillBorder),
								style.Shadow(style.BoxShadow{X: 0, Y: 10, Blur: 28, Spread: 0, Color: liquidGlassShadow(p)}),
							)
						}),
						pillMotion,
					)
				pill.OnPressInside(func() { s.settingsOutsidePressed = false })
				pill.OnHover(func(in bool) {
					hovered.Set(in)
					if in {
						if t.phase == topToastHolding {
							t.pausedByHover = true
							stopPhaseTimer()
						}
					} else if t.pausedByHover {
						t.pausedByHover = false
						if t.phase == topToastHolding && toastSig.Peek().visible {
							scheduleHold(topToastResumeHold)
						}
					}
				})
				pill.Children(func() {
					ui.Box().Style(
						style.Width(22), style.Height(22), style.Radius(11),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.Background(func() style.Color {
							p := s.pal()
							accent := topToastKindAccent(p, toastSig.Get().kind)
							_, _, badgeAlpha := topToastPillStyle(p, accent)
							return accent.Alpha(badgeAlpha)
						}),
					).Children(func() {
						ui.Icon(func() *ui.SVG { return topToastDisplayIcon(toastSig.Get()) }).Style(
							style.FontSize(13.5),
							style.TextColor(func() style.Color {
								return topToastKindAccent(s.pal(), toastSig.Get().kind)
							}),
						)
					})

					ui.Text(func() string { return toastSig.Get().msg }).Style(
						style.FontSize(12.5), style.FontWeight(580), style.LineHeight(1.38),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.Shrink(1), style.MinWidth(0),
					)

					xBtn := ui.ButtonBase().Key("kephal-top-toast-dismiss").Label(s.trSig("Dismiss")).Style(
						style.Width(22), style.Height(22), style.Radius(11),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							return style.Hover(style.Background(settingsGlassHoverBg(s.pal())))
						}),
					)
					xBtn.Children(func() {
						ui.Icon(kubai.X()).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					}).OnClick(s.dismissTopToast)
				})
			})
		})
	}, func(t ui.ToastParts) { ui.Text(t.Title) })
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
