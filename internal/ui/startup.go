package ui

import (
	"time"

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

func (s *desktop) renderStartup(c *ui.Context, p palette) {
	startup := s.startup
	if startup == nil {
		return
	}
	now := c.Now()
	if startup.enteredAt.IsZero() {
		startup.enteredAt = now
	}

	reduceMotion := s.reduceMotion(c)
	markElapsed := now.Sub(startup.enteredAt)
	var remaining time.Duration
	fade := float32(0)
	if s.starting {
		if !reduceMotion {
			remaining = startupMarkDuration - markElapsed
		}
	} else {
		if startup.fadingAt.IsZero() {
			startup.fadingAt = now
		}
		duration := startupFadeDuration
		if reduceMotion {
			duration = startupReducedFadeDuration
		}
		elapsed := now.Sub(startup.fadingAt)
		remaining = duration - elapsed
		if remaining <= 0 || s.bgResumeSnap {
			s.startup = nil
			return
		}
		fade = easeOutCubic(float32(elapsed) / float32(duration))
	}
	if remaining > 0 {
		// Limit full view builds while the workbench is coming into view.
		c.After(min(remaining, time.Second/60))
	}

	// Fade the mark first to keep the emerging conversation readable.
	markOpacity, markY := 1-clamp01(fade*1.6), float32(0)
	if !reduceMotion {
		entrance := easeOutCubic(float32(markElapsed) / float32(startupMarkDuration))
		markOpacity *= 0.60 + 0.40*entrance
		markY = 9*(1-entrance) - 7*fade
	}

	layer := ui.Column(c.Key("startup-transition")).Absolute().Top(0).Bottom(0).Left(0).Right(0).
		ZIndex(1000).Center().Background(p.Canvas).Opacity(1 - fade).IgnoreInput(!s.starting)
	if s.starting {
		layer.DragWindow()
	}
	layer.Children(func() {
		ui.Column(c.Key("startup-mark")).AlignItems(ui.Center).Gap(14).Opacity(markOpacity).Translate(0, markY).
			Children(func() {
				kephalBrandMark(c, p, 44)
				ui.Text(c, s.tr("Loading…")).FontSize(13).FontWeight(500).TextColor(p.TextMuted)
			})
	})
}
