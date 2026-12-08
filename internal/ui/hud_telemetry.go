package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/ui/kubai"

	"kephal/internal/domain"
)

// ============================================================================
// 3. Integrated Turn Telemetry Footer + Animated Breakdown Popover
// ============================================================================

type liveSessionStats struct {
	Turns            int
	Steps            int
	ToolCalls        int
	Records          int
	TotalTokens      int64
	InputTokens      int64
	OutputTokens     int64
	CacheReadTokens  int64
	CacheWriteTokens int64
	CacheKnown       bool
	ContextTokens    int64
	ContextWindow    int64
	ContextPercent   float64
	ContextExact     bool
	ContextLegacy    bool
	CompactCount     int
	TotalDuration    time.Duration
	TurnDuration     time.Duration
	TurnTotal        int64
	TurnInput        int64
	TurnOutput       int64
	TurnCacheRead    int64
	TurnCacheWrite   int64
	TurnCacheKnown   bool
	TurnSpeed        float64
	TurnServiceTier  string
	OverallSpeed     float64
	Running          bool
	HasData          bool
}

type sessionTelemetryCache struct {
	valid               bool
	historyRev, runsRev uint64
	contextSeq          int64
	modelWindow         int64
	activeRunID         string
	measuredAt          time.Time
	stats               liveSessionStats
}

func (s *desktop) computeSessionStats(t domain.Thread, v *sessionView, activeRun domain.Run, running bool, now time.Time) liveSessionStats {
	var modelWindow int64
	if model := s.contextWindowModel(t); model.ContextWindow != nil {
		modelWindow = model.ContextWindow.Usable(t.ContextWindow)
	} else {
		modelWindow = domain.InferModelContextWindow(t.Runtime, s.effectiveThreadModel(t))
	}
	cache := &v.telemetry
	historyFresh := cache.historyRev == v.historyRevision || (running && cache.historyRev >= v.usageRevision && v.onlyStreamContentChangedSince(cache.historyRev))
	if s.win != nil && cache.valid && historyFresh && cache.runsRev == s.runsRevision &&
		cache.modelWindow == modelWindow && cache.contextSeq == t.ContextWindowSeq &&
		cache.activeRunID == activeRun.ID && cache.stats.Running == running &&
		(!running || (!now.Before(cache.measuredAt) && now.Sub(cache.measuredAt) < 250*time.Millisecond)) {
		return cache.stats
	}
	stats := s.buildSessionStats(t, v, activeRun, running, now, modelWindow)
	*cache = sessionTelemetryCache{
		valid: true, historyRev: v.historyRevision, runsRev: s.runsRevision,
		contextSeq: t.ContextWindowSeq, modelWindow: modelWindow,
		activeRunID: activeRun.ID, measuredAt: now, stats: stats,
	}
	return stats
}

func (s *desktop) buildSessionStats(t domain.Thread, v *sessionView, activeRun domain.Run, running bool, now time.Time, modelWindow int64) liveSessionStats {
	var st liveSessionStats
	st.Running = running
	st.Records = len(v.history)

	var (
		latestRunID = ""
		liveChars   int64
		usageByRun  = make(map[string]domain.UsageMetrics)
		toolsByRun  = make(map[string]int)
	)
	for _, e := range v.history {
		if e.RunID != "" {
			latestRunID = e.RunID
		}
		switch e.Kind {
		case "input":
			st.Turns++
		case "tool":
			st.Steps++
			st.ToolCalls++
			if e.RunID != "" {
				toolsByRun[e.RunID]++
			}
		case "reasoning":
			st.Steps++
		case "event":
			if strings.EqualFold(strings.TrimSpace(e.Title), "compact") {
				st.CompactCount++
				var cm struct {
					PostTokens int64 `json:"postTokens"`
					PostSnake  int64 `json:"post_tokens"`
				}
				if json.Unmarshal([]byte(e.Text), &cm) == nil {
					if pt := max(cm.PostTokens, cm.PostSnake); pt > 0 {
						st.ContextTokens = pt
						st.ContextExact = true
					}
				}
			}
		case "usage":
			if m, ok := domain.ParseUsage(e.Text); ok {
				if m.ContextTokens > 0 {
					st.ContextTokens = m.ContextTokens
					st.ContextExact = true
				}
				if m.ContextWindow > 0 && (t.ContextWindowSeq == 0 || e.Seq > t.ContextWindowSeq) {
					st.ContextWindow = m.ContextWindow
				}
				if e.RunID != "" {
					usageByRun[e.RunID] = m
				} else {
					st.TotalTokens += m.TotalTokens
					st.InputTokens += m.InputTokens
					st.OutputTokens += m.OutputTokens
					st.CacheReadTokens += m.CacheReadTokens
					st.CacheWriteTokens += m.CacheWriteTokens
					if m.HasCache() {
						st.CacheKnown = true
					}
				}
			}
		case "assistant":
			if running && e.RunID == activeRun.ID {
				liveChars += domain.EstimateTokens(e.Text)
			}
		}
	}
	if running && st.Turns == 0 {
		st.Turns = 1
	}

	for _, m := range usageByRun {
		st.TotalTokens += m.TotalTokens
		st.InputTokens += m.InputTokens
		st.OutputTokens += m.OutputTokens
		st.CacheReadTokens += m.CacheReadTokens
		st.CacheWriteTokens += m.CacheWriteTokens
		if m.HasCache() {
			st.CacheKnown = true
		}
		if m.DurationMs > 0 {
			st.TotalDuration += time.Duration(m.DurationMs) * time.Millisecond
		}
	}

	var runTotalDur time.Duration
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != t.ID || r.StartedAt.IsZero() {
			continue
		}
		var d time.Duration
		if !r.FinishedAt.IsZero() && r.FinishedAt.After(r.StartedAt) {
			d = r.FinishedAt.Sub(r.StartedAt)
		} else if running && r.ID == activeRun.ID {
			d = now.Sub(r.StartedAt)
			if d < 0 {
				d = 0
			}
		}
		runTotalDur += d
		if (running && r.ID == activeRun.ID) || (!running && r.ID == latestRunID) {
			st.TurnDuration = d
		}
	}
	if runTotalDur > st.TotalDuration {
		st.TotalDuration = runTotalDur
	}

	if running {
		if m, ok := usageByRun[activeRun.ID]; ok {
			st.TurnTotal = m.TotalTokens
			st.TurnInput = m.InputTokens
			st.TurnOutput = m.OutputTokens
			st.TurnCacheRead = m.CacheReadTokens
			st.TurnCacheWrite = m.CacheWriteTokens
			st.TurnCacheKnown = m.HasCache()
			st.TurnSpeed = m.TokensPerSec
			st.TurnServiceTier = m.ServiceTier
		} else if liveChars > 0 {
			st.TurnTotal = liveChars
			st.TurnOutput = liveChars
			st.TotalTokens += liveChars
			st.OutputTokens += liveChars
			if st.TurnDuration > 500*time.Millisecond {
				st.TurnSpeed = float64(liveChars) / st.TurnDuration.Seconds()
			}
		}
	} else if latestRunID != "" {
		if m, ok := usageByRun[latestRunID]; ok {
			st.TurnTotal = m.TotalTokens
			st.TurnInput = m.InputTokens
			st.TurnOutput = m.OutputTokens
			st.TurnCacheRead = m.CacheReadTokens
			st.TurnCacheWrite = m.CacheWriteTokens
			st.TurnCacheKnown = m.HasCache()
			st.TurnSpeed = m.TokensPerSec
			st.TurnServiceTier = m.ServiceTier
			if st.TurnDuration <= 0 && m.DurationMs > 0 {
				st.TurnDuration = time.Duration(m.DurationMs) * time.Millisecond
			}
		}
	}

	if st.ContextWindow <= 0 {
		st.ContextWindow = modelWindow
	}
	// Graceful legacy fallback: for single-step turns recorded before ContextTokens existed,
	// prompt+output fits within one context window; for multi-step cumulative totals exceeding
	// the window, mark ContextLegacy instead of displaying a bogus >100% percentage.
	if !st.ContextExact && st.Turns > 0 && st.ContextWindow > 0 {
		targetRunID := latestRunID
		if running && activeRun.ID != "" {
			targetRunID = activeRun.ID
		}
		if m, ok := usageByRun[targetRunID]; ok {
			single := m.InputTokens + m.CacheReadTokens + m.CacheWriteTokens + m.OutputTokens
			if single <= 0 {
				single = m.TotalTokens
			}
			if single > 0 && single <= st.ContextWindow && toolsByRun[targetRunID] <= 1 {
				st.ContextTokens = single
			} else if single > 0 {
				st.ContextLegacy = true
			}
		}
	}
	if st.ContextTokens > 0 && st.ContextWindow > 0 {
		pct := (float64(st.ContextTokens) / float64(st.ContextWindow)) * 100
		if pct < 0 {
			pct = 0
		}
		if pct > 100 {
			pct = 100
		}
		st.ContextPercent = pct
	}

	if st.OutputTokens > 0 && st.TotalDuration > 500*time.Millisecond {
		st.OverallSpeed = float64(st.OutputTokens) / st.TotalDuration.Seconds()
	} else if st.TurnSpeed > 0 {
		st.OverallSpeed = st.TurnSpeed
	}

	st.HasData = st.Turns > 0 || st.Steps > 0 || st.TotalTokens > 0 || running
	return st
}

func formatCompactContext(n int64) string {
	switch {
	case n >= 1_000_000:
		if n%1_000_000 == 0 {
			return fmt.Sprintf("%dM", n/1_000_000)
		}
		return fmt.Sprintf("%.1fM", float64(n)/1_000_000)
	case n >= 1_000:
		if n%1_000 == 0 {
			return fmt.Sprintf("%dk", n/1_000)
		}
		return fmt.Sprintf("%.1fk", float64(n)/1_000)
	default:
		return fmt.Sprintf("%d", max(n, 0))
	}
}

func contextFillColor(p palette, pct float64) style.Color {
	switch {
	case pct >= 80:
		return p.Danger
	case pct >= 60:
		return p.Warning
	case pct > 0:
		return p.Accent
	default:
		return p.IconMuted
	}
}

func paintContextRingGauge(pt *ui.Painter, r ui.Rect, stroke, shown float32, fg, track style.Color) {
	cx, cy := r.X+r.W/2, r.Y+r.H/2
	rad := min(r.W, r.H)/2 - stroke/2 - 0.5
	if rad <= 1 {
		return
	}
	var bg ui.Path
	pt.StrokePath(bg.Circle(cx, cy, rad), stroke, track)
	if shown <= 0.1 {
		return
	}
	frac := float64(shown) / 100.0
	if frac > 0.998 {
		var full ui.Path
		pt.StrokePath(full.Circle(cx, cy, rad), stroke, fg)
		return
	}
	const segs = 32
	steps := max(3, int(math.Ceil(segs*frac)))
	start := -math.Pi / 2
	sweep := 2 * math.Pi * frac
	var arc ui.Path
	for i := 0; i <= steps; i++ {
		a := start + sweep*float64(i)/float64(steps)
		x := cx + rad*float32(math.Cos(a))
		y := cy + rad*float32(math.Sin(a))
		if i == 0 {
			arc.MoveTo(x, y)
		} else {
			arc.LineTo(x, y)
		}
	}
	pt.StrokePath(&arc, stroke, fg)
}

func contextRingGauge(key string, size, stroke float32, pct float64, fg, track style.Color) ui.Element {
	rm := ui.Current().Preferences().ReduceMotion
	return contextRingGaugeWithMotion(key, size, stroke, pct, fg, track, rm)
}

func contextRingGaugeWithMotion(key string, size, stroke float32, pct float64, fg, track style.Color, reduceMotion bool) ui.Element {
	_ = reduceMotion
	clamped := float32(math.Max(0, math.Min(100, pct)))
	el := ui.Box().Key(key).Style(style.Width(size), style.Height(size), style.NoShrink(true))
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		paintContextRingGauge(pt, r, stroke, clamped, fg, track)
	})
	return el
}

func contextRingGaugeReactive(
	key string,
	size, stroke float32,
	pct func() float64,
	fg, track func() style.Color,
	reduceMotion func() bool,
) ui.Element {
	clampPct := func(v float64) float32 {
		return float32(math.Max(0, math.Min(100, v)))
	}
	anim := ui.NewAnimated(clampPct(ui.Untrack(pct)), hudBarAnim)
	ui.Watch(func() float32 {
		return clampPct(pct())
	}, func(target, _ float32) {
		c := ui.Current()
		rm := (reduceMotion != nil && reduceMotion()) || c.Preferences().ReduceMotion
		if rm {
			anim.Jump(target)
		} else {
			anim.Set(target)
		}
	})
	el := ui.Box().Key(key).Style(style.Width(size), style.Height(size), style.NoShrink(true))
	ui.Effect(func() {
		_ = anim.Get()
		_ = fg()
		_ = track()
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		paintContextRingGauge(pt, r, stroke, anim.Peek(), ui.Untrack(fg), ui.Untrack(track))
	})
	return el
}

func (s *desktop) composerContextPill(t domain.Thread) {
	c := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(c) }
	rx := s.rxInit()
	v := s.session(t.ID)
	vrx := v.rxInit()

	threadMemo := ui.NewMemoFunc(func() domain.Thread {
		for _, th := range rx.threads.Get() {
			if th.ID == t.ID {
				return th
			}
		}
		return t
	}, nil)
	statsMemo := ui.NewMemo(func() liveSessionStats {
		th := threadMemo.Get()
		_ = vrx.historyRev.Get()
		_ = vrx.streamRev.Get()
		_ = rx.runsRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.usageRev.Get()
		activeRun, running := s.active(th.ID)
		return s.computeSessionStats(th, v, activeRun, running, time.Now())
	})

	ui.Watch(rx.contextPopOpen.Get, func(open, _ bool) {
		s.contextPopOpen = open
	})
	ui.Watch(rx.contextWindowOptionsOpen.Get, func(open, _ bool) {
		s.contextWindowOptionsOpen = open
	})

	ui.Show(func() bool {
		return statsMemo.Get().ContextWindow > 0
	}, func() {
		fgCol := func() style.Color {
			return contextFillColor(s.pal(), statsMemo.Get().ContextPercent)
		}
		trackCol := func() style.Color {
			p := s.pal()
			if p.Dark {
				return p.BorderStrong.Alpha(0.70)
			}
			return p.BorderStrong.Alpha(0.45)
		}
		pctText := func() string {
			st := statsMemo.Get()
			switch {
			case st.ContextLegacy:
				return "—"
			case st.ContextTokens <= 0:
				return "0%"
			case st.ContextPercent < 1:
				return "<1%"
			default:
				return fmt.Sprintf("%.0f%%", math.Round(st.ContextPercent))
			}
		}
		txtCol := func() style.Color {
			p := s.pal()
			st := statsMemo.Get()
			switch {
			case st.ContextLegacy, st.ContextTokens <= 0:
				return p.TextSubtle
			case st.ContextPercent >= 80:
				return p.Danger
			case st.ContextPercent >= 60:
				return p.Warning
			default:
				return p.TextMuted
			}
		}

		btn := ui.ButtonBase().Key("composer-ctx-"+t.ID).Label(s.trSig("Context window")).Expanded(rx.contextPopOpen).
			Style(
				style.Height(28), style.Padding(0, 8, 0, 7), style.Gap(5.5), style.Radius(8),
				style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					if rx.contextPopOpen.Get() {
						return style.Of(
							style.Background(p.SurfaceHover),
							style.BorderColor(p.BorderStrong),
							p.TransitionAttr,
						)
					}
					return style.Of(
						style.Background(style.Transparent),
						style.BorderColor(style.Transparent),
						style.Hover(style.Background(p.Surface), style.BorderColor(p.Border)),
						p.TransitionAttr,
					)
				}),
			)

		var anchorRingEl ui.Element
		btn.Children(func() {
			anchorRingEl = contextRingGaugeReactive(
				"ctx-ring-"+t.ID, 14, 1.8,
				func() float64 { return statsMemo.Get().ContextPercent },
				fgCol, trackCol, prefersReducedMotion,
			)
			applyNumericContentTransition(
				ui.Text(pctText).Key("ctx-pill-pct-"+t.ID).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontFeatures("tnum"),
					style.FontSize(11.5),
					style.FontWeight(550),
					style.TextColor(txtCol),
					style.SingleLine(true),
				),
				ui.Untrack(prefersReducedMotion), s.themeWaveActivePeek(),
			)
		}).OnClick(func() {
			next := !rx.contextPopOpen.Peek()
			s.setContextPopOpen(next)
			if next {
				s.contextWindowOptionsOpen = false
				rx.contextWindowOptionsOpen.Set(false)
				s.setStatsPopOpen(false)
				s.setModelPopOpen(false)
				s.setEffortPopOpen(false)
			}
		})

		overlay.Tooltip(btn, func() string {
			if rx.contextPopOpen.Get() {
				return ""
			}
			_ = rx.language.Get()
			st := statsMemo.Get()
			if st.ContextLegacy {
				return fmt.Sprintf("%s · %s %s", s.tr("Context window"), s.tr("Model limit"), formatCompactContext(st.ContextWindow))
			}
			if st.ContextTokens > 0 {
				rem := max(st.ContextWindow-st.ContextTokens, 0)
				return fmt.Sprintf("%s %s / %s (%.1f%%) · %s %s",
					s.tr("Context"),
					formatCompactContext(st.ContextTokens),
					formatCompactContext(st.ContextWindow),
					st.ContextPercent,
					s.tr("Remaining"),
					formatCompactContext(rem),
				)
			}
			return fmt.Sprintf("%s 0 / %s", s.tr("Context"), formatCompactContext(st.ContextWindow))
		}, overlay.TooltipProps{})

		popFocus := syncPopoverFocus(btn, rx.contextPopOpen.Get)

		ui.PopoverBase(btn, rx.contextPopOpen, func(panel ui.Element) {
			rmInit := ui.Untrack(prefersReducedMotion)
			instInit := s.themeWaveActivePeek()
			panel.Key("composer-ctx-pop-"+t.ID).Style(
				style.Width(316), style.Radius(16), style.BorderWidth(1), style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					rm := prefersReducedMotion()
					popTr := panelCornerOpenTransition(motion.Top, rm, s.themeWaveActive())
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 16, Blur: 38, Spread: 0, Color: liquidGlassShadow(p)}),
						style.TextColor(p.Text),
						popTr,
					)
				}),
			).MaterialFunc(func() ui.Material {
				return liquidPopoverMaterial(s.pal(), false)
			})
			popFocus.TrackPanel(panel)

			stagger := beginMenuStagger(panel, "ctx-pop-stagger-"+t.ID, 3, rmInit, instInit)

			barAnim := ui.NewAnimated(float32(statsMemo.Peek().ContextPercent), hudBarAnim)
			ui.Watch(func() float32 {
				return float32(statsMemo.Get().ContextPercent)
			}, func(target, _ float32) {
				if ui.Untrack(prefersReducedMotion) || s.themeWaveActivePeek() {
					barAnim.Jump(target)
				} else {
					barAnim.Set(target)
				}
			})

			panel.Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Padding(14, 15, 13, 15), style.Gap(10)).Children(func() {
					// Header
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(7)).Children(func() {
						popRing := contextRingGaugeReactive(
							"ctx-pop-ring-"+t.ID, 16, 2.0,
							func() float64 { return statsMemo.Get().ContextPercent },
							fgCol, trackCol, prefersReducedMotion,
						)
						applySummaryOriginGlide(popRing, anchorRingEl.Bounds(), rmInit, instInit)
						ui.Text(s.trSig("Context window")).Style(
							style.FontSize(13.5), style.FontWeight(650),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.Grow(1),
						)
						badgeText := func() string {
							st := statsMemo.Get()
							if st.ContextLegacy {
								return "—"
							}
							if st.ContextTokens > 0 {
								return fmt.Sprintf("%.1f%%", st.ContextPercent)
							}
							return "0%"
						}
						badgeCol := func() style.Color {
							p := s.pal()
							st := statsMemo.Get()
							if !st.ContextLegacy && st.ContextTokens > 0 {
								return contextFillColor(p, st.ContextPercent)
							}
							return p.TextSubtle
						}
						badgeBg := func() style.Color {
							p := s.pal()
							st := statsMemo.Get()
							if !st.ContextLegacy && st.ContextTokens > 0 {
								return contextFillColor(p, st.ContextPercent).Alpha(0.12)
							}
							return settingsGlassTint(p, 0.52, 0.36)
						}
						ui.Row().Style(
							style.Height(20), style.Padding(0, 7), style.Radius(999),
							style.Align(style.Center), style.NoShrink(true),
							style.Background(badgeBg),
						).Children(func() {
							applyNumericContentTransition(
								ui.Text(badgeText).Key("ctx-pop-pct-"+t.ID).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"),
									style.FontSize(11), style.FontWeight(620),
									style.TextColor(badgeCol),
									style.SingleLine(true),
								),
								rmInit, instInit,
							)
						})
					})

					// Main gauge card
					gaugeCard := ui.Column().Style(
						style.Width(style.Fill), style.Padding(11, 12), style.Gap(8), style.Radius(11),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							attrs := []style.Attr{
								style.Background(settingsGlassTint(p, 0.56, 0.34)),
								style.BorderColor(settingsGlassCardBorder(p)),
							}
							if !glassIsSolid(p.GlassLevel) && !p.Dark {
								attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 6, Spread: 0, Color: p.Shadow.Alpha(0.14)}))
							}
							return style.Of(attrs...)
						}),
					)
					stagger.Apply(gaugeCard, 0, 1)
					gaugeCard.Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Align(style.Baseline), style.Gap(6)).Children(func() {
							usedStr := func() string {
								st := statsMemo.Get()
								if st.ContextLegacy {
									return "—"
								}
								if st.ContextTokens > 0 {
									return formatCompactContext(st.ContextTokens)
								}
								return "0"
							}
							applyNumericContentTransition(
								ui.Text(usedStr).Key("ctx-pop-used-"+t.ID).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"),
									style.FontSize(18), style.FontWeight(680),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								),
								rmInit, instInit,
							)
							ui.Text(func() string {
								return "/ " + formatCompactContext(statsMemo.Get().ContextWindow) + " tokens"
							}).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontFeatures("tnum"),
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true),
							)
							ui.Spacer()
							ui.Show(func() bool { return !statsMemo.Get().ContextLegacy }, func() {
								applyNumericContentTransition(
									ui.Text(func() string {
										_ = rx.language.Get()
										st := statsMemo.Get()
										rem := max(st.ContextWindow-st.ContextTokens, 0)
										return s.tr("Remaining") + " " + formatCompactContext(rem)
									}).Key("ctx-pop-rem-"+t.ID).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontFeatures("tnum"),
										style.FontSize(11),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true),
									),
									rmInit, instInit,
								)
							})
						})

						// Smooth horizontal fill bar (SendGrad + 2px Warning auto-compact tick at 88%, Spec 5.4)
						barBox := ui.Box().Key("ctx-pop-bar-"+t.ID).Style(style.Width(style.Fill), style.Height(6.5))
						ui.Effect(func() {
							cur := barAnim.Get()
							st := statsMemo.Get()
							_ = s.pal()
							rm := prefersReducedMotion()
							popTr := panelCornerOpenTransition(motion.Top, rm, s.themeWaveActive())
							stagInFlight := stagger.active && stagger.elapsed != nil && !stagger.elapsed.Settled()
							if stagger.elapsed != nil {
								_ = stagger.elapsed.Get()
							}
							emitHUDContinuity("composer-ctx-pop-"+t.ID, hudContinuitySnapshot{
								Value:        cur,
								Target:       float32(st.ContextPercent),
								PopoverDur:   transitionDuration(popTr, rm),
								InFlight:     !barAnim.Settled() || stagInFlight,
								ReduceMotion: rm,
							})
							barBox.Repaint()
						})
						barBox.Draw(func(pt *ui.Painter, r ui.Rect) {
							p := s.palPeek()
							st := statsMemo.Peek()
							animPct := barAnim.Peek()
							barTrack := p.BorderStrong.Alpha(0.32)
							if p.Dark {
								barTrack = p.BorderStrong.Alpha(0.55)
							}
							fg := contextFillColor(p, st.ContextPercent)
							rad := r.H / 2
							pt.Fill(r, barTrack, rad)
							if animPct > 0.1 {
								w := min(r.W, max(r.H, r.W*(animPct/100)))
								fillR := ui.Rect{X: r.X, Y: r.Y, W: w, H: r.H}
								if p.Nebula && st.ContextPercent < 70 {
									pt.FillGradient(fillR, ui.LinearGradient{
										Angle: 90,
										Stops: []ui.GradientStop{
											{Color: p.SendGrad[0], At: 0},
											{Color: p.SendGrad[1], At: 1},
										},
									}, rad)
								} else {
									pt.Fill(fillR, fg, rad)
								}
							}
							// 88% auto-compact Warning threshold marker (Spec 5.4, 19-context-popover)
							if p.Nebula && r.W > 40 {
								tx := r.X + r.W*0.88 - 1
								pt.Fill(ui.Rect{X: tx, Y: r.Y - 1, W: 2, H: r.H + 2}, p.WarningFill, 1)
							}
						})

						ui.Show(func() bool { return s.pal().Nebula }, func() {
							ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween), style.Align(style.Center)).Children(func() {
								ui.Text(s.trSig("Context")).Style(
									style.FontSize(10.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true),
								)
								ui.Text(s.trSig("Auto-compact ≈ 88%")).Style(
									style.FontSize(10.5), style.FontFeatures("tnum"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true),
								)
							})
						})

						ui.Text(func() string {
							_ = rx.language.Get()
							st := statsMemo.Get()
							switch {
							case st.ContextLegacy:
								return s.tr("Context pending next turn")
							case st.ContextTokens > 0 && st.ContextPercent >= 80:
								return s.tr("Context nearly full")
							case st.ContextTokens > 0 && st.ContextPercent >= 60:
								return s.tr("Context elevated")
							case st.ContextTokens > 0:
								return s.tr("Context healthy")
							default:
								return s.tr("No messages in context yet")
							}
						}).Style(
							style.FontSize(11), style.LineHeight(1.4),
							style.TextColor(func() style.Color {
								p := s.pal()
								st := statsMemo.Get()
								switch {
								case st.ContextLegacy:
									return p.TextSubtle
								case st.ContextTokens > 0 && st.ContextPercent >= 80:
									return p.Danger
								case st.ContextTokens > 0 && st.ContextPercent >= 60:
									return p.Warning
								case st.ContextTokens > 0:
									return p.TextMuted
								default:
									return p.TextSubtle
								}
							}),
						)
					})

					metaCol := ui.Column().Style(style.Width(style.Fill), style.Gap(8))
					stagger.Apply(metaCol, 1, 1)
					metaCol.Children(func() {
						s.modelContextWindowRow(t.ID, threadMemo, statsMemo)

						kv := func(label func() string, val func() string) {
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
								ui.Text(label).Style(
									style.FontSize(11.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.NoShrink(true),
								)
								ui.Spacer()
								ui.Text(val).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"),
									style.FontSize(11.5), style.FontWeight(540),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								)
							})
						}
						ui.Show(func() bool { return statsMemo.Get().CompactCount > 0 }, func() {
							kv(s.trSig("Compactions"), func() string {
								_ = rx.language.Get()
								c := statsMemo.Get().CompactCount
								if s.isZH() {
									return fmt.Sprintf("%d 次", c)
								}
								return fmt.Sprintf("%d", c)
							})
						})
						ui.Show(func() bool { return statsMemo.Get().TotalTokens > 0 }, func() {
							kv(s.trSig("Session cumulative"), func() string {
								return formatTokenCount(statsMemo.Get().TotalTokens) + " tok"
							})
						})
					})
				})
			})
		}, ui.Placement{Side: ui.SideTop, Align: style.End, Offset: 8})
	})
}

func (s *desktop) contextWindowModel(t domain.Thread) domain.ModelInfo {
	if t.Runtime != "codex" {
		return domain.ModelInfo{}
	}
	id := s.effectiveModelID(t.Runtime, t.Model, s.runtimeSettings.ConfigFor(t.Runtime).Model)
	for _, model := range s.runtimeModels(t.Runtime) {
		if strings.EqualFold(model.ID, id) {
			return model
		}
	}
	return domain.ModelInfo{}
}

func (s *desktop) modelContextWindowRow(threadID string, threadMemo *ui.Memo[domain.Thread], statsMemo *ui.Memo[liveSessionStats]) {
	c := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(c) }
	rx := s.rxInit()
	type ctxWinInfo struct {
		thread    domain.Thread
		model     domain.ModelInfo
		choices   []int64
		canChange bool
	}
	infoMemo := ui.NewMemoFunc(func() ctxWinInfo {
		th := threadMemo.Get()
		st := statsMemo.Get()
		conn := rx.connected.Get()
		_ = rx.settingsRev.Get()
		model := s.contextWindowModel(th)
		var choices []int64
		if model.ContextWindow != nil {
			choices = model.ContextWindow.Choices()
		}
		canChange := len(choices) > 0 && !st.Running && th.Role != "reviewer" && (conn || s.writes == nil)
		return ctxWinInfo{thread: th, model: model, choices: choices, canChange: canChange}
	}, nil)
	openChoices := func() bool {
		return infoMemo.Get().canChange && rx.contextWindowOptionsOpen.Get()
	}
	prog := s.animatedDisclosureProgress(openChoices, prefersReducedMotion)

	host := ui.Column().Key("context-window-host-" + threadID).Style(style.Width(style.Fill))
	host.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
			ui.Text(s.trSig("Model limit")).Style(
				style.FontSize(11.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				style.NoShrink(true),
			)
			ui.Spacer()
			valueFn := func() string {
				return formatCompactContext(statsMemo.Get().ContextWindow)
			}
			ui.Show(func() bool { return !infoMemo.Get().canChange }, func() {
				ui.Text(valueFn).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontFeatures("tnum"),
					style.FontSize(11.5), style.FontWeight(540),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					style.SingleLine(true),
				)
			})
			ui.Show(func() bool { return infoMemo.Get().canChange }, func() {
				button := ui.ButtonBase().Key("context-window-choices-"+threadID).
					Label(func() string {
						_ = rx.language.Get()
						return s.tr("Model limit") + " " + valueFn()
					}).
					Expanded(rx.contextWindowOptionsOpen).
					Style(
						style.Height(24), style.Padding(0, 6), style.Gap(4), style.Radius(6),
						style.Align(style.Center), style.BorderWidth(1), style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if rx.contextWindowOptionsOpen.Get() {
								return style.Of(
									style.Background(settingsGlassHoverBg(p)),
									style.BorderColor(settingsGlassHoverBorder(p)),
									p.TransitionAttr,
								)
							}
							return style.Of(
								style.Background(style.Transparent),
								style.BorderColor(style.Transparent),
								style.Hover(
									style.Background(settingsGlassHoverBg(p)),
									style.BorderColor(settingsGlassHoverBorder(p)),
								),
								p.TransitionAttr,
							)
						}),
					)
				button.Children(func() {
					ui.Text(valueFn).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontFeatures("tnum"),
						style.FontSize(11.5), style.FontWeight(540),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
					ui.Icon(kubai.ChevronDown()).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
						ui.LivePose(func() style.Transform {
							return style.Transform{Rotate: 180 * prog.Get()}
						}),
					)
				}).OnClick(func() {
					next := !rx.contextWindowOptionsOpen.Peek()
					s.contextWindowOptionsOpen = next
					rx.contextWindowOptionsOpen.Set(next)
				})
			})
		})

		s.animatedDisclosureBody("ctx-win-body-"+threadID, openChoices, prog, func() {
			ui.Dynamic(func() {
				info := infoMemo.Get()
				if info.model.ContextWindow == nil || len(info.choices) == 0 {
					return
				}
				current := info.model.ContextWindow.Default
				if info.thread.ContextWindow > 0 {
					current = min(info.thread.ContextWindow, info.model.ContextWindow.Max)
				}
				ui.Box().Style(style.Width(style.Fill), style.Padding(6, 0, 0, 0)).Children(func() {
					ui.Row().Style(
						style.Width(style.Fill), style.Gap(4), style.Padding(3), style.Radius(8),
						style.BorderWidth(1),
						style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.44, 0.30) })),
						style.BorderColor(s.palColor(func(p palette) style.Color { return settingsGlassCardBorder(p) })),
					).Children(func() {
						for _, sz := range info.choices {
							size := sz
							label := formatCompactContext(size)
							selected := size == current
							option := ui.ButtonBase().Key("context-window-"+label).Label(label).AccessSelected(selected).
								Style(
									style.Grow(1), style.Height(24), style.Padding(0, 6),
									style.Align(style.Center), style.Justify(style.Center),
									style.Radius(6), style.BorderWidth(1), style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										if selected {
											return style.Of(
												style.Background(settingsGlassActivePillBg(p)),
												style.BorderColor(p.Accent.Alpha(0.32)),
												style.TextColor(p.Accent),
												p.TransitionAttr,
											)
										}
										return style.Of(
											style.Background(style.Transparent),
											style.BorderColor(style.Transparent),
											style.TextColor(p.TextMuted),
											style.Hover(
												style.Background(settingsGlassHoverBg(p)),
												style.BorderColor(settingsGlassHoverBorder(p)),
												style.TextColor(p.Text),
											),
											p.TransitionAttr,
										)
									}),
								)
							option.Children(func() {
								ui.Text(label).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"),
									style.FontSize(11.5), style.FontWeight(550),
									style.SingleLine(true),
								)
							}).OnClick(func() {
								tokens := size
								if size == info.model.ContextWindow.Default {
									tokens = 0
								}
								s.contextWindowOptionsOpen = false
								rx.contextWindowOptionsOpen.Set(false)
								if tokens != info.thread.ContextWindow {
									s.setThreadContextWindow(info.thread, domain.ContextWindowSelection{Model: info.model.ID, Tokens: tokens})
								}
							})
						}
					})
				})
			})
		})
	})
}

// sessionTelemetryPill renders a compact, whisper-quiet session telemetry trigger pill
// (placed inline inside the 40px island header on desktop, or subtly beneath the composer
// on narrow viewports) that pops open the full Turn Telemetry cockpit popover on click.
func (s *desktop) sessionTelemetryPill(popDown bool) {
	viewCtx := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(viewCtx) }
	rx := s.rxInit()
	ui.Watch(rx.statsPopOpen.Get, func(open, _ bool) {
		s.statsPopOpen = open
	})

	threadIDMemo := ui.NewMemo(func() string {
		th, ok := s.currentReactive()
		if !ok {
			return ""
		}
		return th.ID
	})

	ui.Dynamic(func() {
		tid := threadIDMemo.Get()
		if tid == "" {
			return
		}
		v := s.session(tid)
		vrx := v.rxInit()
		liveTick := ui.NewSignal[uint64](0)

		threadMemo := ui.NewMemoFunc(func() domain.Thread {
			if th, ok := s.currentReactive(); ok && th.ID == tid {
				return th
			}
			for _, th := range rx.threads.Get() {
				if th.ID == tid {
					return th
				}
			}
			return domain.Thread{ID: tid}
		}, nil)

		type runInfo struct {
			activeRun domain.Run
			running   bool
		}
		runInfoMemo := ui.NewMemoFunc(func() runInfo {
			_ = rx.runsRev.Get()
			r, ok := s.active(tid)
			return runInfo{activeRun: r, running: ok}
		}, nil)

		ui.Effect(func() {
			if !runInfoMemo.Get().running {
				return
			}
			_ = liveTick.Get()
			cancel := viewCtx.After(time.Second, func() {
				liveTick.Set(liveTick.Peek() + 1)
			})
			ui.OnCleanup(cancel)
		})

		statsMemo := ui.NewMemo(func() liveSessionStats {
			th := threadMemo.Get()
			ri := runInfoMemo.Get()
			_ = vrx.historyRev.Get()
			_ = vrx.streamRev.Get()
			_ = rx.settingsRev.Get()
			_ = rx.usageRev.Get()
			if ri.running {
				_ = liveTick.Get()
			}
			return s.computeSessionStats(th, v, ri.activeRun, ri.running, time.Now())
		})

		ui.Show(func() bool { return statsMemo.Get().HasData }, func() {
			rmInit := ui.Untrack(prefersReducedMotion)
			instInit := s.themeWaveActivePeek()
			chevProg := s.animatedDisclosureProgress(rx.statsPopOpen.Get, prefersReducedMotion)

			dotSep := func() {
				ui.Text("·").Style(
					style.FontSize(10.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.55) })),
					style.SingleLine(true), style.NoShrink(true),
				)
			}

			pill := ui.ButtonBase().Key("composer-stats-"+tid).Label(s.trSig("Turn telemetry")).Expanded(rx.statsPopOpen).
				Style(
					style.Height(24), style.Padding(0, 8), style.Gap(5.5), style.Radius(8),
					style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						if rx.statsPopOpen.Get() {
							return style.Of(
								style.Background(p.SurfaceHover.Alpha(0.85)),
								style.BorderColor(p.BorderStrong),
								p.TransitionAttr,
							)
						}
						return style.Of(
							style.Background(style.Transparent),
							style.BorderColor(style.Transparent),
							style.Hover(
								style.Background(p.SurfaceHover.Alpha(0.62)),
								style.BorderColor(p.Border),
							),
							p.TransitionAttr,
						)
					}),
				)

			type orbMode struct {
				showOrb bool
				running bool
				state   domain.State
				phase   orbPhase
				runtime string
				effort  domain.EffortLevel
			}
			orbModeMemo := ui.NewMemo(func() orbMode {
				th := threadMemo.Get()
				ri := runInfoMemo.Get()
				_ = rx.approvals.Get()
				_ = rx.settingsRev.Get()
				st := s.threadStateReactive(tid)
				ph := s.threadOrbPhase(th, st)
				show := ri.running || ph == phaseApproval || ph == phaseConfirm || st == domain.Failed || st == domain.Interrupted
				return orbMode{
					showOrb: show,
					running: ri.running,
					state:   st,
					phase:   ph,
					runtime: th.Runtime,
					effort:  s.effectiveThreadEffort(th),
				}
			})

			var anchorGlyphEl ui.Element
			pill.Children(func() {
				ui.Show(func() bool { return orbModeMemo.Get().showOrb }, func() {
					ui.Dynamic(func() {
						om := orbModeMemo.Get()
						p := s.pal()
						rm := prefersReducedMotion()
						settledStatic := !om.running && (om.state == domain.Failed || om.state == domain.Interrupted)
						agentOrb("comp-orb-"+tid, om.runtime, om.phase, 13.5, om.running, agentOrbOpts{
							Effort:       om.effort,
							Dark:         p.Dark,
							Theme:        p,
							ReduceMotion: rm,
							DisableAura:  true,
							UseFixedTime: settledStatic,
							FixedTime:    2.0,
						}, ui.Element{}, 0, 0)
					})

					ui.Show(func() bool { return runInfoMemo.Get().running }, func() {
						ui.Text(func() string {
							_ = rx.language.Get()
							zh := s.isZH()
							st := statsMemo.Get()
							om := orbModeMemo.Get()
							durTxt := formatWorkDuration(st.TurnDuration, zh, true)
							liveMain := fmt.Sprintf("Turn %d · %s", max(st.Turns, 1), durTxt)
							if zh {
								liveMain = fmt.Sprintf("第 %d 轮 · %s", max(st.Turns, 1), durTxt)
							}
							if om.phase == phaseApproval || om.phase == phaseConfirm {
								liveMain = orbPhaseShortBadge(om.phase, zh) + " · " + liveMain
							}
							return liveMain
						}).Style(
							style.FontSize(11), style.FontWeight(520), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true), style.NoShrink(true),
						)

						ui.Show(func() bool { return statsMemo.Get().TurnSpeed > 0 }, func() {
							dotSep()
							ui.Text(func() string {
								return formatSpeedTPS(statsMemo.Get().TurnSpeed)
							}).Key("live-tps-"+tid).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(540),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true), style.NoShrink(true),
							)
						})

						ui.Show(func() bool {
							effTier := domain.EffectiveServiceTier(domain.ServiceTier(statsMemo.Get().TurnServiceTier), domain.TierStandard)
							return effTier != domain.TierStandard
						}, func() {
							ui.Dynamic(func() {
								effTier := domain.EffectiveServiceTier(domain.ServiceTier(statsMemo.Get().TurnServiceTier), domain.TierStandard)
								if effTier == domain.TierStandard {
									return
								}
								_, _, _, tierIc := speedTierColors(s.palPeek(), effTier)
								tierFg := func() style.Color {
									_, _, fg, _ := speedTierColors(s.pal(), effTier)
									return fg
								}
								ui.Row().Style(style.Gap(2.5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
									ui.Icon(tierIc).Style(
										style.Width(10.5), style.Height(10.5),
										style.FontSize(10.5), style.TextColor(tierFg), style.NoShrink(true),
									)
									ui.Text(func() string {
										_ = rx.language.Get()
										return s.speedTierLabel(effTier)
									}).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(tierFg), style.SingleLine(true))
								})
							})
						})
					})

					ui.Show(func() bool { return !runInfoMemo.Get().running }, func() {
						ui.Text(func() string {
							_ = rx.language.Get()
							om := orbModeMemo.Get()
							st := statsMemo.Get()
							statusLabel := orbPhaseShortBadge(om.phase, s.isZH())
							if st.TotalTokens > 0 {
								statusLabel += " · " + formatTokenCount(st.TotalTokens)
							}
							return statusLabel
						}).Style(
							style.FontSize(11), style.FontWeight(520), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true), style.NoShrink(true),
						)
					})
				})

				ui.Show(func() bool { return !orbModeMemo.Get().showOrb }, func() {
					anchorGlyphEl = ui.Icon(kubai.Activity()).Key("stats-pill-ic-"+tid).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted.Alpha(0.85) })),
						style.NoShrink(true),
					)
					ui.Show(func() bool { return statsMemo.Get().TotalTokens > 0 }, func() {
						applyNumericContentTransition(
							ui.Text(func() string { return formatTokenCount(statsMemo.Get().TotalTokens) }).
								Key("stats-pill-tok-"+tid).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(11), style.FontWeight(520), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true), style.NoShrink(true),
							),
							rmInit, instInit,
						)
					})
					ui.Show(func() bool { return statsMemo.Get().OverallSpeed > 0 }, func() {
						ui.Show(func() bool { return statsMemo.Get().TotalTokens > 0 }, dotSep)
						applyNumericContentTransition(
							ui.Text(func() string { return fmt.Sprintf("%.0f tok/s", math.Round(statsMemo.Get().OverallSpeed)) }).
								Key("stats-pill-spd-"+tid).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(11), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true), style.NoShrink(true),
							),
							rmInit, instInit,
						)
					})
					ui.Show(func() bool {
						st := statsMemo.Get()
						return st.TotalTokens <= 0 && st.OverallSpeed <= 0
					}, func() {
						ui.Text(func() string {
							_ = rx.language.Get()
							st := statsMemo.Get()
							if s.isZH() {
								return fmt.Sprintf("%d 轮 · %d 步", max(st.Turns, 1), st.Steps)
							}
							return fmt.Sprintf("%d turns · %d steps", max(st.Turns, 1), st.Steps)
						}).Style(
							style.FontSize(11), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true), style.NoShrink(true),
						)
					})
				})

				type cacheHitInfo struct {
					pct float64
					ok  bool
				}
				cacheMemo := ui.NewMemo(func() cacheHitInfo {
					st := statsMemo.Get()
					pct, ok := domain.CacheHitRateKnown(st.InputTokens, st.CacheReadTokens, st.CacheWriteTokens, st.CacheKnown)
					return cacheHitInfo{pct: pct, ok: ok}
				})

				ui.Show(func() bool {
					return cacheMemo.Get().ok && !runInfoMemo.Get().running
				}, func() {
					dotSep()
					hitTxt := func() string {
						_ = rx.language.Get()
						ci := cacheMemo.Get()
						if s.isZH() {
							return fmt.Sprintf("%s %.1f%%", s.tr("Hit"), ci.pct)
						}
						return fmt.Sprintf("%.1f%% hit", ci.pct)
					}
					ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						ui.Show(func() bool { return cacheMemo.Get().pct >= 50 }, func() {
							ui.Box().Style(
								style.Width(4.5), style.Height(4.5), style.Radius(2.25),
								style.Background(s.palColor(func(p palette) style.Color { return p.Success.Alpha(0.88) })),
								style.NoShrink(true),
							)
						})
						applyNumericContentTransition(
							ui.Text(hitTxt).Key("stats-pill-hit-"+tid).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(11), style.FontFeatures("tnum"), style.SingleLine(true),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									if cacheMemo.Get().pct >= 50 {
										return style.Of(style.FontWeight(540), style.TextColor(p.Success.Alpha(0.92)))
									}
									return style.Of(style.FontWeight(520), style.TextColor(p.TextSubtle))
								}),
							),
							rmInit, instInit,
						)
					})
				})

				chev := kubai.ChevronDown()
				if !popDown {
					chev = kubai.ChevronUp()
				}
				ui.Icon(chev).Style(
					style.FontSize(10.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted.Alpha(0.75) })),
					style.NoShrink(true),
					ui.LivePose(func() style.Transform {
						return style.Transform{Rotate: 180 * chevProg.Get()}
					}),
				)
			}).OnClick(func() {
				next := !rx.statsPopOpen.Peek()
				s.setStatsPopOpen(next)
				if next {
					s.setContextPopOpen(false)
				}
			})

			popFocus := syncPopoverFocus(pill, rx.statsPopOpen.Get)

			placeSide := ui.SideTop
			popSide := motion.Top
			if popDown {
				placeSide = ui.SideBottom
				popSide = motion.Bottom
			}

			ui.PopoverBase(pill, rx.statsPopOpen, func(panel ui.Element) {
				pRM := ui.Untrack(prefersReducedMotion)
				pInst := s.themeWaveActivePeek()
				panel.Key("composer-stats-pop-"+tid).Style(
					style.Width(360), style.Radius(16), style.BorderWidth(1), style.Overflow(style.Clip),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						rm := prefersReducedMotion()
						popTr := panelCornerOpenTransition(popSide, rm, s.themeWaveActive())
						return style.Of(
							style.BorderColor(liquidGlassBorder(p)),
							style.Shadow(style.BoxShadow{X: 0, Y: 16, Blur: 38, Spread: 0, Color: liquidGlassShadow(p)}),
							style.TextColor(p.Text),
							popTr,
						)
					}),
				).MaterialFunc(func() ui.Material {
					return liquidPopoverMaterial(s.pal(), false)
				})
				popFocus.TrackPanel(panel)

				stagger := beginMenuStagger(panel, "stats-pop-stagger-"+tid, 4, pRM, pInst)

				ui.Effect(func() {
					curChev := chevProg.Get()
					open := rx.statsPopOpen.Get()
					rm := prefersReducedMotion()
					popTr := panelCornerOpenTransition(popSide, rm, s.themeWaveActive())
					stagInFlight := stagger.active && stagger.elapsed != nil && !stagger.elapsed.Settled()
					if stagger.elapsed != nil {
						_ = stagger.elapsed.Get()
					}
					emitHUDContinuity("composer-stats-pop-"+tid, hudContinuitySnapshot{
						Value:        curChev,
						Target:       boolToF32(open),
						PopoverDur:   transitionDuration(popTr, rm),
						InFlight:     stagInFlight || !chevProg.Settled(),
						ReduceMotion: rm,
					})
				})

				kvRow := func(label func() string, value func() string) {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
						ui.Text(label).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.NoShrink(true),
						)
						ui.Spacer()
						ui.Text(value).Style(
							style.FontSize(12), style.FontWeight(540), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true), style.Ellipsis("…"),
						)
					})
				}

				type sessionCacheInfo struct {
					pct float64
					ok  bool
				}
				popCacheMemo := ui.NewMemo(func() sessionCacheInfo {
					st := statsMemo.Get()
					pct, ok := domain.CacheHitRateKnown(st.InputTokens, st.CacheReadTokens, st.CacheWriteTokens, st.CacheKnown)
					return sessionCacheInfo{pct: pct, ok: ok}
				})

				panel.Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Padding(14, 15, 13, 15), style.Gap(10)).Children(func() {
						// Header
						ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
							hdrIc := ui.Icon(kubai.Activity()).Key("stats-pop-ic-"+tid).Style(
								style.FontSize(13.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
								style.NoShrink(true),
							)
							if anchorGlyphEl != (ui.Element{}) {
								applySummaryOriginGlide(hdrIc, anchorGlyphEl.Bounds(), pRM, pInst)
							}
							ui.Text(s.trSig("Turn telemetry")).Style(
								style.FontSize(13.5), style.FontWeight(650),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.Grow(1),
							)
							ui.Text(func() string {
								_ = rx.language.Get()
								st := statsMemo.Get()
								if s.isZH() {
									return fmt.Sprintf("%d 轮 · %d 步 · %d 条", max(st.Turns, 1), st.Steps, st.Records)
								}
								return fmt.Sprintf("%d turns · %d steps", max(st.Turns, 1), st.Steps)
							}).Style(
								style.FontSize(11), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true),
							)
						})

						// 3-column mini telemetry KPI tiles (frosted crystal glass insets)
						ui.Row().Style(style.Width(style.Fill), style.Gap(7)).Children(func() {
							tile := func(idx int, key string, valFn func() string, lblFn func() string, colFn func() style.Color) {
								card := ui.Column().Key("stats-tile-"+key+"-"+tid).Style(
									style.Grow(1), style.Basis(0), style.Padding(9, 8), style.Gap(2.5),
									style.Radius(11), style.BorderWidth(1), style.Align(style.Center),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										attrs := []style.Attr{
											style.Background(settingsGlassTint(p, 0.56, 0.34)),
											style.BorderColor(settingsGlassCardBorder(p)),
										}
										if !glassIsSolid(p.GlassLevel) && !p.Dark {
											attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 6, Spread: 0, Color: p.Shadow.Alpha(0.14)}))
										}
										return style.Of(attrs...)
									}),
								)
								stagger.Apply(card, idx, 1)
								card.Children(func() {
									applyNumericContentTransition(
										ui.Text(valFn).Key("stats-tile-v-"+key+"-"+tid).Style(
											style.FontSize(14.5), style.FontWeight(660), style.FontFeatures("tnum"),
											style.TextColor(colFn), style.SingleLine(true),
										),
										pRM, pInst,
									)
									ui.Text(lblFn).Style(
										style.FontSize(10.5), style.FontWeight(500),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})
							}
							tile(0, "tok", func() string {
								st := statsMemo.Get()
								if st.TotalTokens > 0 {
									return formatTokenCount(st.TotalTokens)
								}
								return "—"
							}, s.trSig("Total tokens"), s.palColor(func(p palette) style.Color { return p.Text }))
							tile(1, "spd", func() string {
								st := statsMemo.Get()
								if st.OverallSpeed > 0 {
									return fmt.Sprintf("%.0f/s", math.Round(st.OverallSpeed))
								}
								return "—"
							}, s.trSig("Avg speed"), s.palColor(func(p palette) style.Color { return p.Accent }))
							tile(2, "tools", func() string {
								return fmt.Sprint(statsMemo.Get().ToolCalls)
							}, s.trSig("Tool calls"), s.palColor(func(p palette) style.Color { return p.Info }))
						})

						// Animated token & prompt-cache distribution bar (Spec 5.4: Cache=Accent, Input=Primary, Output=Accent2)
						hasCacheDist := func() bool {
							if !popCacheMemo.Get().ok {
								return false
							}
							st := statsMemo.Get()
							return st.CacheReadTokens+st.CacheWriteTokens+st.InputTokens+st.OutputTokens > 0
						}
						ui.Show(hasCacheDist, func() {
							cacheColFn := func() style.Color {
								p := s.pal()
								if p.Nebula {
									return p.Accent
								}
								return p.Success
							}
							inColFn := func() style.Color {
								p := s.pal()
								if p.Nebula {
									return p.PrimaryFill
								}
								return p.Accent
							}
							outColFn := func() style.Color {
								p := s.pal()
								if p.Nebula {
									return p.Accent2Fill
								}
								return p.Info
							}
							pctTuple := func(st liveSessionStats) (readPct, writePct, inPct float32) {
								sum := float64(st.CacheReadTokens + st.CacheWriteTokens + st.InputTokens + st.OutputTokens)
								if sum <= 0 {
									return 0, 0, 0
								}
								return float32(float64(st.CacheReadTokens) * 100 / sum),
									float32(float64(st.CacheWriteTokens) * 100 / sum),
									float32(float64(st.InputTokens) * 100 / sum)
							}
							r0, w0, i0 := pctTuple(statsMemo.Peek())
							animRead := ui.NewAnimated(r0, hudBarAnim)
							animWrite := ui.NewAnimated(w0, hudBarAnim)
							animIn := ui.NewAnimated(i0, hudBarAnim)
							type distTarget struct{ r, w, i float32 }
							ui.Watch(func() distTarget {
								r, w, i := pctTuple(statsMemo.Get())
								return distTarget{r, w, i}
							}, func(t, _ distTarget) {
								if ui.Untrack(prefersReducedMotion) || s.themeWaveActivePeek() {
									animRead.Jump(t.r)
									animWrite.Jump(t.w)
									animIn.Jump(t.i)
								} else {
									animRead.Set(t.r)
									animWrite.Set(t.w)
									animIn.Set(t.i)
								}
							})

							distWrap := ui.Column().Style(style.Width(style.Fill), style.Gap(6))
							stagger.Apply(distWrap, 3, 1)
							distWrap.Children(func() {
								distBar := ui.Box().Key("stats-dist-"+tid).Style(style.Width(style.Fill), style.Height(6.5))
								ui.Effect(func() {
									_ = animRead.Get()
									_ = animWrite.Get()
									_ = animIn.Get()
									_ = s.pal()
									distBar.Repaint()
								})
								distBar.Draw(func(pt *ui.Painter, r ui.Rect) {
									p := s.palPeek()
									cacheCol := p.Success
									inCol := p.Accent
									outCol := p.Info
									writeCol := p.Warning
									if p.Nebula {
										cacheCol = p.Accent
										inCol = p.PrimaryFill
										outCol = p.Accent2Fill
									}
									rad := r.H / 2
									pt.Clip(r, rad, func() {
										pt.Fill(r, outCol.Alpha(0.88), 0)
										x := r.X
										if w := r.W * (animRead.Peek() / 100); w > 0.5 {
											pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, cacheCol, 0)
											x += w
										}
										if w := r.W * (animWrite.Peek() / 100); w > 0.5 {
											pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, writeCol, 0)
											x += w
										}
										if w := r.W * (animIn.Peek() / 100); w > 0.5 {
											pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, inCol, 0)
										}
									})
								})
								// Row 1: Cache hit rate + Read/Write breakdown
								ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween), style.Align(style.Center), style.Gap(6)).Children(func() {
									ui.Row().Style(style.Align(style.Center), style.Gap(5)).Children(func() {
										ui.Box().Style(style.Width(7), style.Height(7), style.Radius(3.5), style.Background(cacheColFn))
										ui.Text(func() string {
											_ = rx.language.Get()
											return fmt.Sprintf("%s %.1f%%", s.tr("Cache hit"), popCacheMemo.Get().pct)
										}).Style(
											style.FontSize(11), style.FontWeight(620), style.FontFeatures("tnum"),
											style.TextColor(func() style.Color {
												if popCacheMemo.Get().pct >= 50 {
													return cacheColFn()
												}
												return s.pal().TextMuted
											}),
											style.SingleLine(true),
										)
									})
									ui.Text(func() string {
										_ = rx.language.Get()
										st := statsMemo.Get()
										return fmt.Sprintf("%s %s · %s %s", s.tr("Read"), formatTokenCount(st.CacheReadTokens), s.tr("Write"), formatTokenCount(st.CacheWriteTokens))
									}).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(10.5), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})
								// Row 2: Uncached Input + Output
								ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween), style.Align(style.Center), style.Gap(6)).Children(func() {
									ui.Row().Style(style.Align(style.Center), style.Gap(5)).Children(func() {
										ui.Box().Style(style.Width(7), style.Height(7), style.Radius(3.5), style.Background(inColFn))
										ui.Text(func() string {
											_ = rx.language.Get()
											return fmt.Sprintf("%s %s", s.tr("Input"), formatTokenCount(statsMemo.Get().InputTokens))
										}).Style(
											style.FontSize(10.5), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									})
									ui.Row().Style(style.Align(style.Center), style.Gap(5)).Children(func() {
										ui.Box().Style(style.Width(7), style.Height(7), style.Radius(3.5), style.Background(outColFn))
										ui.Text(func() string {
											_ = rx.language.Get()
											return fmt.Sprintf("%s %s", s.tr("Output"), formatTokenCount(statsMemo.Get().OutputTokens))
										}).Style(
											style.FontSize(10.5), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									})
								})
							})
						})

						ui.Show(func() bool {
							if popCacheMemo.Get().ok {
								return false
							}
							st := statsMemo.Get()
							return st.InputTokens > 0 || st.OutputTokens > 0
						}, func() {
							inPctFn := func(st liveSessionStats) float32 {
								sum := float64(st.InputTokens + st.OutputTokens)
								if sum <= 0 {
									return 0
								}
								return float32(float64(st.InputTokens) * 100 / sum)
							}
							animIn := ui.NewAnimated(inPctFn(statsMemo.Peek()), hudBarAnim)
							ui.Watch(func() float32 {
								return inPctFn(statsMemo.Get())
							}, func(target, _ float32) {
								if ui.Untrack(prefersReducedMotion) || s.themeWaveActivePeek() {
									animIn.Jump(target)
								} else {
									animIn.Set(target)
								}
							})
							ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
								distBar := ui.Box().Key("stats-dist-"+tid).Style(style.Width(style.Fill), style.Height(6))
								ui.Effect(func() {
									_ = animIn.Get()
									_ = s.pal()
									distBar.Repaint()
								})
								distBar.Draw(func(pt *ui.Painter, r ui.Rect) {
									p := s.palPeek()
									pt.Fill(r, p.Info.Alpha(0.75), 3)
									w := r.W * (animIn.Peek() / 100)
									if w > 1 {
										pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: w, H: r.H}, p.Accent, 3)
									}
								})
								ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween)).Children(func() {
									ui.Row().Style(style.Align(style.Center), style.Gap(5)).Children(func() {
										ui.Box().Style(
											style.Width(7), style.Height(7), style.Radius(3.5),
											style.Background(s.palColor(func(p palette) style.Color { return p.Accent })),
										)
										ui.Text(func() string {
											_ = rx.language.Get()
											st := statsMemo.Get()
											return fmt.Sprintf("%s %.0f%% (%s)", s.tr("Input"), math.Round(float64(inPctFn(st))), formatTokenCount(st.InputTokens))
										}).Style(
											style.FontSize(10.5), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									})
									ui.Row().Style(style.Align(style.Center), style.Gap(5)).Children(func() {
										ui.Box().Style(
											style.Width(7), style.Height(7), style.Radius(3.5),
											style.Background(s.palColor(func(p palette) style.Color { return p.Info })),
										)
										ui.Text(func() string {
											_ = rx.language.Get()
											st := statsMemo.Get()
											outPct := 100 - inPctFn(st)
											return fmt.Sprintf("%s %.0f%% (%s)", s.tr("Output"), math.Round(float64(outPct)), formatTokenCount(st.OutputTokens))
										}).Style(
											style.FontSize(10.5), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									})
								})
							})
						})

						ui.Box().Style(
							style.Width(style.Fill), style.Height(1),
							style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						)

						// Current turn breakdown
						ui.Text(s.trSig("Current turn")).Style(
							style.FontSize(12), style.FontWeight(620),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						kvRow(s.trSig("Status"), func() string {
							_ = rx.language.Get()
							if runInfoMemo.Get().running {
								return s.tr("In progress")
							}
							return s.tr("Completed")
						})

						hasTurnDetail := func() bool {
							st := statsMemo.Get()
							return st.TurnTotal > 0 && (st.TurnInput > 0 || st.TurnOutput > 0 || st.TurnCacheRead > 0 || st.TurnCacheWrite > 0)
						}
						ui.Show(hasTurnDetail, func() {
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
								ui.Text(s.trSig("Token")).Style(
									style.FontSize(12),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.NoShrink(true),
								)
								ui.Spacer()
								ui.Row().Style(style.Align(style.Center), style.Gap(4), style.NoShrink(true)).Children(func() {
									ui.Text(func() string { return formatTokenCount(statsMemo.Get().TurnTotal) }).Style(
										style.FontSize(12), style.FontWeight(620), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true),
									)
									ui.Text(func() string {
										_ = rx.language.Get()
										st := statsMemo.Get()
										return fmt.Sprintf("(%s %s · %s %s)", s.tr("Input"), formatTokenCount(st.TurnInput), s.tr("Output"), formatTokenCount(st.TurnOutput))
									}).Style(
										style.FontSize(11), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})
							})
						})
						ui.Show(func() bool {
							return !hasTurnDetail() && statsMemo.Get().TurnOutput > 0
						}, func() {
							kvRow(s.trSig("Output"), func() string {
								return formatTokenCount(statsMemo.Get().TurnOutput) + " tok"
							})
						})

						turnCacheMemo := ui.NewMemo(func() sessionCacheInfo {
							st := statsMemo.Get()
							pct, ok := domain.CacheHitRateKnown(st.TurnInput, st.TurnCacheRead, st.TurnCacheWrite, st.TurnCacheKnown)
							return sessionCacheInfo{pct: pct, ok: ok}
						})
						ui.Show(func() bool { return turnCacheMemo.Get().ok }, func() {
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
								ui.Text(s.trSig("Cache")).Style(
									style.FontSize(12),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.NoShrink(true),
								)
								ui.Spacer()
								ui.Row().Style(style.Align(style.Center), style.Gap(4), style.NoShrink(true)).Children(func() {
									ui.Text(func() string {
										_ = rx.language.Get()
										st := statsMemo.Get()
										return fmt.Sprintf("%s %s · %s %s ·", s.tr("Read"), formatTokenCount(st.TurnCacheRead), s.tr("Write"), formatTokenCount(st.TurnCacheWrite))
									}).Style(
										style.FontSize(11.5), style.FontWeight(520), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true),
									)
									ui.Text(func() string {
										_ = rx.language.Get()
										return fmt.Sprintf("%s %.1f%%", s.tr("Hit"), turnCacheMemo.Get().pct)
									}).Style(
										style.FontSize(11.5), style.FontWeight(640), style.FontFeatures("tnum"),
										style.TextColor(func() style.Color {
											p := s.pal()
											if turnCacheMemo.Get().pct >= 50 {
												return p.Success
											}
											return p.Text
										}),
										style.SingleLine(true),
									)
								})
							})
						})
						ui.Show(func() bool {
							return !turnCacheMemo.Get().ok && statsMemo.Get().TurnTotal > 0 && !runInfoMemo.Get().running
						}, func() {
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
								ui.Text(s.trSig("Cache")).Style(
									style.FontSize(12),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.NoShrink(true),
								)
								ui.Spacer()
								ui.Text(s.trSig("Not captured (legacy)")).Style(
									style.FontSize(11.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true),
								)
							})
						})

						ui.Show(func() bool { return statsMemo.Get().TurnDuration > 0 }, func() {
							kvRow(s.trSig("Duration"), func() string {
								_ = rx.language.Get()
								return formatWorkDuration(statsMemo.Get().TurnDuration, s.isZH(), runInfoMemo.Get().running)
							})
						})
						ui.Show(func() bool {
							st := statsMemo.Get()
							return st.TotalDuration > st.TurnDuration
						}, func() {
							kvRow(s.trSig("Total duration"), func() string {
								_ = rx.language.Get()
								return formatWorkDuration(statsMemo.Get().TotalDuration, s.isZH(), runInfoMemo.Get().running)
							})
						})
						ui.Show(func() bool { return statsMemo.Get().TurnSpeed > 0 }, func() {
							kvRow(s.trSig("Speed"), func() string {
								return formatSpeedTPS(statsMemo.Get().TurnSpeed)
							})
						})
						ui.Show(func() bool {
							st := statsMemo.Get()
							return st.ContextWindow > 0 && !st.ContextLegacy && st.ContextTokens > 0
						}, func() {
							kvRow(s.trSig("Context"), func() string {
								st := statsMemo.Get()
								return fmt.Sprintf("%s / %s (%.1f%%)", formatCompactContext(st.ContextTokens), formatCompactContext(st.ContextWindow), st.ContextPercent)
							})
						})
						kvRow(s.trSig("Model"), func() string {
							_ = rx.settingsRev.Get()
							th := threadMemo.Get()
							fallbackModel := s.runtimeSettings.ConfigFor(th.Runtime).Model
							effModel := displayModelName(s, th.Runtime, th.Model, fallbackModel)
							return runtimeShortName(th.Runtime) + " / " + effModel
						})

						ui.Text(s.trSig("Live metrics include reasoning, tool calls, and network latency.")).Style(
							style.FontSize(10.5), style.LineHeight(1.4),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
					})
				})
			}, ui.Placement{Side: placeSide, Align: style.End, Offset: 8})
		})
	})
}

// ============================================================================
// 4. Sidebar Live Execution Card (Paint-Only 24 FPS Rail, Zero Layout Churn)
// ============================================================================

func (s *desktop) sidebarRunningCard(p palette, t domain.Thread, now time.Time) {
	viewCtx := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(viewCtx) }
	_ = p
	rx := s.rxInit()
	threadID := t.ID
	lookupThread := func() domain.Thread {
		if live, ok := s.thread(threadID); ok {
			return live
		}
		return t
	}
	type runThreadMeta struct {
		title     string
		runtime   string
		model     string
		effort    domain.EffortLevel
		projectID string
		branch    string
	}
	threadMeta := ui.NewMemo(func() runThreadMeta {
		_ = rx.threads.Get()
		_ = rx.projects.Get()
		cur := lookupThread()
		return runThreadMeta{
			title:     cur.Title,
			runtime:   cur.Runtime,
			model:     cur.Model,
			effort:    cur.Effort,
			projectID: cur.ProjectID,
			branch:    s.threadRawBranch(cur),
		}
	})
	sv := s.sessions[threadID]
	var vrx *sessionSignals
	if sv != nil {
		vrx = sv.rxInit()
	}
	liveTick := ui.NewSignal[uint64](0)
	isSelected := func() bool {
		return rx.selectedSel.Is(threadID)
	}

	type runningMeta struct {
		hasPlan  bool
		planPct  float32
		planMeta string
		relTime  string
		ticking  bool
		sbEffort domain.EffortLevel
		sbPhase  orbPhase
	}
	metaMemo := ui.NewMemo(func() runningMeta {
		_ = rx.runsRev.Get()
		_ = rx.approvals.Get()
		_ = rx.settingsRev.Get()
		_ = rx.language.Get()
		_ = threadMeta.Get()
		_ = liveTick.Get()
		if vrx != nil {
			_ = vrx.historyRev.Get()
		}
		cur := lookupThread()
		curNow := now
		if liveTick.Peek() > 0 {
			curNow = time.Now()
		}
		relTime := s.formatRelativeTime(curNow, s.threadActivityTime(threadID))
		sbEffort := s.effectiveThreadEffort(cur)
		sbMode := orbWorking
		activeRun, hasActive := s.active(threadID)
		if hasActive {
			var hist []domain.Entry
			if curSV := s.sessions[threadID]; curSV != nil {
				hist = curSV.history
			}
			sbMode = inferActiveOrbMode(hist, activeRun.ID, activeRun.State)
		}
		for _, a := range s.snapshot.Approvals {
			if a.ThreadID == threadID {
				sbMode = orbWaiting
				break
			}
		}

		var (
			hasPlan  bool
			planPct  float32
			planMeta string
			ticking  bool
		)
		if curSV := s.sessions[threadID]; curSV != nil {
			if ps, ok := s.sessionPlan(curSV); ok {
				hasPlan = true
				planPct = (float32(ps.DoneCount) + 0.35) * 100 / float32(ps.TotalSteps)
				if planPct > 100 {
					planPct = 100
				}
				planMeta = fmt.Sprintf("%d/%d · %s", ps.DoneCount, ps.TotalSteps, s.tr("In progress"))
			}
		}
		if !hasPlan {
			modeVerb := s.tr("In progress")
			switch sbMode {
			case orbThinking:
				modeVerb = strings.TrimSuffix(s.tr("Thinking…"), "…")
			case orbSearching:
				modeVerb = strings.TrimSuffix(s.tr("Searching…"), "…")
			case orbSolving:
				modeVerb = strings.TrimSuffix(s.tr("Solving…"), "…")
			case orbGenerating:
				modeVerb = strings.TrimSuffix(s.tr("Generating…"), "…")
			case orbListening:
				modeVerb = strings.TrimSuffix(s.tr("Listening…"), "…")
			case orbWaiting:
				modeVerb = strings.TrimSuffix(s.tr("Waiting…"), "…")
			}
			planMeta = modeVerb
			if hasActive && !activeRun.StartedAt.IsZero() {
				elapsed := curNow.Sub(activeRun.StartedAt)
				if elapsed < 0 {
					elapsed = 0
				}
				ticking = true
				planMeta = fmt.Sprintf("%s · %s", modeVerb, formatWorkDuration(elapsed, s.isZH(), true))
			}
		}
		return runningMeta{
			hasPlan:  hasPlan,
			planPct:  planPct,
			planMeta: planMeta,
			relTime:  relTime,
			ticking:  ticking,
			sbEffort: sbEffort,
			sbPhase:  s.threadOrbPhase(cur, domain.Running),
		}
	})

	ui.Effect(func() {
		if !metaMemo.Get().ticking {
			return
		}
		_ = liveTick.Get()
		cancel := viewCtx.After(time.Second, func() {
			liveTick.Set(liveTick.Peek() + 1)
		})
		ui.OnCleanup(cancel)
	})

	card := ui.ButtonBase().Key(threadID).Label(func() string { return threadMeta.Get().title }).Style(
		style.Direction(style.Vertical), style.Align(style.Stretch), style.Justify(style.Start),
		style.Width(style.Fill), style.Padding(8, 10, 8, 10), style.Gap(5), style.Radius(8),
		style.Cursor(style.CursorPointer), style.BorderWidth(1), style.Overflow(style.Clip),
		style.Dynamic(func() style.Attr {
			pal := s.pal()
			sel := isSelected()
			rm := prefersReducedMotion() || s.prefs.ReduceMotion
			cardBorder := pal.Border
			if sel {
				cardBorder = pal.BorderStrong
			}
			attrs := []style.Attr{
				style.Background(pal.SurfaceRaised),
				style.BorderColor(cardBorder),
				sidebarRowTransition(pal, rm),
			}
			if !sel {
				attrs = append(attrs, style.Hover(style.BorderColor(pal.BorderStrong)))
			}
			return style.Of(attrs...)
		}),
	)

	card.Children(func() {
		// Row 1 (fixed 22px): Live Brand 3D Thinking Orb + Title + elapsed/relative time
		ui.Row().Style(style.Width(style.Fill), style.Height(22), style.Align(style.Center), style.Gap(7)).Children(func() {
			type orbSig struct {
				runtime string
				phase   orbPhase
				effort  domain.EffortLevel
				dark    bool
				rm      bool
			}
			orbSigMemo := ui.NewMemo(func() orbSig {
				m := metaMemo.Get()
				tm := threadMeta.Get()
				pal := s.pal()
				return orbSig{
					runtime: tm.runtime,
					phase:   m.sbPhase,
					effort:  m.sbEffort,
					dark:    pal.Dark,
					rm:      prefersReducedMotion() || s.prefs.ReduceMotion,
				}
			})
			ui.Dynamic(func() {
				os := orbSigMemo.Get()
				pal := s.palPeek()
				agentOrb("sb-run-orb-"+threadID, os.runtime, os.phase, 18, true, agentOrbOpts{
					Effort:       os.effort,
					Dark:         os.dark,
					Theme:        pal,
					ReduceMotion: os.rm,
					DisableAura:  true,
					StartMark:    true,
				}, card, 20, 19)
			})
			ui.Text(func() string { return threadMeta.Get().title }).Style(
				style.FontSize(12.5), style.FontWeight(580),
				style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Text })),
				style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
			)
			ui.Show(func() bool { return metaMemo.Get().relTime != "" }, func() {
				ui.Text(func() string { return metaMemo.Get().relTime }).Style(
					style.FontSize(11), style.FontFeatures("tnum"),
					style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
					style.SingleLine(true), style.NoShrink(true),
				)
			})
		})

		// Row 2 (fixed 18px): Crisp monochrome track bar + status + vendor logo
		ui.Row().Style(style.Width(style.Fill), style.Height(18), style.Align(style.Center), style.Gap(7)).Children(func() {
			track := ui.Box().Key("run-track-"+threadID).Style(style.Width(46), style.Height(3.5), style.NoShrink(true))
			pctAnim := ui.NewAnimated(metaMemo.Peek().planPct, hudRibbonAnim)
			ui.Watch(func() float32 {
				return metaMemo.Get().planPct
			}, func(target, _ float32) {
				if ui.Untrack(prefersReducedMotion) {
					pctAnim.Jump(target)
				} else {
					pctAnim.Set(target)
				}
			})
			ui.Effect(func() {
				_ = pctAnim.Get()
				_ = metaMemo.Get().hasPlan
				_ = s.pal()
				_ = prefersReducedMotion()
				track.Repaint()
			})
			track.Draw(func(pt *ui.Painter, r ui.Rect) {
				pal := s.palPeek()
				m := metaMemo.Peek()
				rad := r.H / 2
				pt.Fill(r, pal.SurfaceHover, rad)
				if m.hasPlan {
					w := max(r.H, r.W*(pctAnim.Peek()/100))
					pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: min(r.W, w), H: r.H}, pal.Primary, rad)
					return
				}
				if ui.Untrack(prefersReducedMotion) {
					pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W * 0.55, H: r.H}, pal.Primary, rad)
					return
				}
				pt.AnimationFrameRate(hudAmbientFPS)
				phase := float32(pt.Now().UnixMilli()%1500) / 1500.0
				pos := float32(0.5-0.5*math.Cos(float64(phase)*2*math.Pi)) * (r.W - 18)
				pt.Clip(r, rad, func() {
					pt.Fill(ui.Rect{X: r.X + pos, Y: r.Y, W: 18, H: r.H}, pal.Primary, rad)
				})
			})
			ui.Text(func() string { return metaMemo.Get().planMeta }).Style(
				style.FontSize(11), style.FontWeight(520), style.FontFeatures("tnum"),
				style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
				style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
			)
			ui.DynamicOn(func() string { return threadMeta.Get().runtime }, func(rt string) {
				runtimeLogo(rt, 14)
			})
		})
	}).OnClick(func() {
		if cur := lookupThread(); cur.ID != "" {
			s.selectThread(cur)
			s.setNarrowPage(1)
		}
	})
	cur := lookupThread()
	s.threadContextMenu(card, cur, s.threadRawBranch(cur), false)
}
