package ui

import (
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

const (
	startupMarkDuration        = 210 * time.Millisecond
	startupFadeDuration        = 380 * time.Millisecond
	startupReducedFadeDuration = 150 * time.Millisecond
)

type startupTransition struct {
	enteredAt time.Time
	fadingAt  time.Time
}

func (s *desktop) renderStartup() {
	startup := s.startup
	if startup == nil {
		return
	}
	c := ui.Current()
	rx := s.rxInit()
	shown := ui.NewSignal(true)
	ui.Show(shown.Get, func() {
		mark := ui.NewAnimated(0, ui.Animation{})
		fade := ui.NewAnimated(0, ui.Animation{})
		animate := func(progress *ui.Animated, elapsed, duration time.Duration, nonMotion bool) {
			progress.Jump(clamp01(float32(elapsed) / float32(duration)))
			if elapsed < duration {
				progress.Animate(1, ui.Animation{Duration: duration - elapsed, Ease: ui.Linear, NonMotion: nonMotion})
			}
		}

		type startupPhase struct {
			waiting, reduceMotion, hidden, focused bool
		}
		ui.Watch(func() startupPhase {
			return startupPhase{rx.starting.Get(), s.reduceMotionIn(c), rx.windowHidden.Get(), rx.windowFocused.Get()}
		}, func(phase, _ startupPhase) {
			now := c.Now()
			if startup.enteredAt.IsZero() {
				startup.enteredAt = now
			}
			if phase.reduceMotion {
				mark.Jump(1)
			} else {
				animate(mark, now.Sub(startup.enteredAt), startupMarkDuration, false)
			}
			if phase.waiting {
				return
			}
			if startup.fadingAt.IsZero() {
				startup.fadingAt = now
			}
			if s.bgResumeSnap && !phase.hidden {
				fade.Jump(1)
				return
			}
			duration := startupFadeDuration
			if phase.reduceMotion {
				duration = startupReducedFadeDuration
			}
			animate(fade, now.Sub(startup.fadingAt), duration, phase.reduceMotion)
		})
		ui.Watch(fade.Get, func(progress, _ float32) {
			if progress >= 1 {
				s.startup = nil
				shown.Set(false)
			}
		})

		fadeProgress := func() float32 { return easeOutCubic(fade.Get()) }
		markProgress := func() float32 { return easeOutCubic(mark.Get()) }
		ui.Column().Key("startup-transition").Style(
			style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0), style.Right(0),
			style.ZIndex(1000), style.Align(style.Center), style.Justify(style.Center),
			style.Background(func() style.Color { return s.pal().Canvas }),
			ui.LiveOpacity(func() float32 { return 1 - fadeProgress() }),
		).IgnoreInput(func() bool { return !rx.starting.Get() }).DragWindow().Children(func() {
			ui.Column().Key("startup-mark").Style(
				style.Align(style.Center), style.Gap(14),
				ui.LiveOpacity(func() float32 {
					return (0.60 + 0.40*markProgress()) * (1 - clamp01(fadeProgress()*1.6))
				}),
				ui.LivePose(func() style.Transform {
					if s.reduceMotionIn(c) {
						return style.Transform{}
					}
					return style.Transform{Y: 9*(1-markProgress()) - 7*fadeProgress()}
				}),
			).Children(func() {
				kephalBrandMarkReactive(s.pal, 44)
				ui.Text(s.trSig("Loading…")).Style(
					style.FontSize(13), style.FontWeight(500),
					style.TextColor(func() style.Color { return s.pal().TextMuted }),
				)
			})
		})
	})
}
