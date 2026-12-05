package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"kephal/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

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

func contextFillColor(p palette, pct float64) ui.Color {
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

func contextRingGauge(c *ui.Context, key string, size, stroke float32, pct float64, fg, track ui.Color) ui.Element {
	return contextRingGaugeWithMotion(c, key, size, stroke, pct, fg, track, c.Preferences().ReduceMotion)
}

func contextRingGaugeWithMotion(c *ui.Context, key string, size, stroke float32, pct float64, fg, track ui.Color, reduceMotion bool) ui.Element {
	clamped := float32(math.Max(0, math.Min(100, pct)))
	el := ui.Box(c.Key(key)).Size(size, size).Shrink(0)
	var shown float32
	if reduceMotion || c.Preferences().ReduceMotion {
		shown = el.Jump("ctx-pct", clamped)
	} else {
		shown = el.AnimateTo("ctx-pct", clamped, hudBarAnim)
	}
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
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
	})
	return el
}

func (s *desktop) composerContextPill(c *ui.Context, p palette, t domain.Thread, st liveSessionStats) {
	if st.ContextWindow <= 0 {
		return
	}
	zh := s.isZH()
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	fg := contextFillColor(p, st.ContextPercent)
	trackCol := p.BorderStrong.Alpha(0.45)
	if p.Dark {
		trackCol = p.BorderStrong.Alpha(0.70)
	}

	var pctText string
	txtCol := p.TextMuted
	switch {
	case st.ContextLegacy:
		pctText = "—"
		txtCol = p.TextSubtle
	case st.ContextTokens <= 0:
		pctText = "0%"
		txtCol = p.TextSubtle
	case st.ContextPercent < 1:
		pctText = "<1%"
	default:
		pctText = fmt.Sprintf("%.0f%%", math.Round(st.ContextPercent))
		if st.ContextPercent >= 80 {
			txtCol = p.Danger
		} else if st.ContextPercent >= 60 {
			txtCol = p.Warning
		}
	}

	btn := ui.ButtonBase(c.Key("composer-ctx-"+t.ID)).Label(s.tr("Context window")).
		Height(28).Padding(0, 8, 0, 7).Gap(5.5).Radius(8).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	if s.contextPopOpen {
		btn.Background(p.SurfaceHover).Border(1, p.BorderStrong)
	} else if btn.Hovered() {
		btn.Background(p.Surface).Border(1, p.Border)
	} else {
		btn.Background(ui.Transparent).Border(1, ui.Transparent)
	}
	var anchorRingEl ui.Element
	btn.Children(func() {
		anchorRingEl = contextRingGaugeWithMotion(c, "ctx-ring-"+t.ID, 14, 1.8, st.ContextPercent, fg, trackCol, reduceMotion)
		applyNumericContentTransition(
			ui.Text(c.Key("ctx-pill-pct-"+t.ID), pctText).Font(p.CodeFont).FontFeatures("tnum").
				FontSize(11.5).FontWeight(550).TextColor(txtCol).SingleLine(),
			reduceMotion, instant,
		)
	}).OnClick(func() {
		s.contextPopOpen = !s.contextPopOpen
		if s.contextPopOpen {
			s.contextWindowOptionsOpen = false
			s.statsPopOpen = false
			s.modelPopOpen = false
			s.effortPopOpen = false
		}
	})

	if !s.contextPopOpen {
		var tip string
		if st.ContextLegacy {
			tip = fmt.Sprintf("%s · %s %s", s.tr("Context window"), s.tr("Model limit"), formatCompactContext(st.ContextWindow))
		} else if st.ContextTokens > 0 {
			rem := max(st.ContextWindow-st.ContextTokens, 0)
			tip = fmt.Sprintf("%s %s / %s (%.1f%%) · %s %s",
				s.tr("Context"),
				formatCompactContext(st.ContextTokens),
				formatCompactContext(st.ContextWindow),
				st.ContextPercent,
				s.tr("Remaining"),
				formatCompactContext(rem),
			)
		} else {
			tip = fmt.Sprintf("%s 0 / %s", s.tr("Context"), formatCompactContext(st.ContextWindow))
		}
		overlay.Tooltip(c, btn, tip, overlay.TooltipProps{})
	}

	var popFocusWithin, popPressedOutside bool
	ui.PopoverBase(c.Key("composer-ctx-pop-"+t.ID), btn, &s.contextPopOpen, func(panel ui.Element) {
		popTr := panelCornerOpenTransition(motion.Top, reduceMotion, instant)
		panel.AttachTo(btn, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 8, 0).AttachedOrigin()
		panel.Width(316).Radius(16).Material(liquidPopoverMaterial(p, s.themeWave.active)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 16, 38, 0, liquidGlassShadow(p)).Clip().TextColor(p.Text).
			Transition(popTr)
		popFocusWithin = panel.FocusWithin()
		popPressedOutside = panel.PressedOutside()

		stagger := beginMenuStagger(c, panel, "ctx-pop-stagger-"+t.ID, 3, reduceMotion, instant)
		panel.Children(func() {
			ui.Column(c).FillWidth().Padding(14, 15, 13, 15).Gap(10).Children(func() {
				// Header
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Children(func() {
					popRing := contextRingGaugeWithMotion(c, "ctx-pop-ring-"+t.ID, 16, 2.0, st.ContextPercent, fg, trackCol, reduceMotion)
					applySummaryOriginGlide(c, panel, popRing, "ctx-ring-glide-"+t.ID, anchorRingEl.Bounds(), reduceMotion, instant)
					ui.Text(c, s.tr("Context window")).FontSize(13.5).FontWeight(650).TextColor(p.Text).Grow(1)
					badgeText := "0%"
					badgeCol := p.TextSubtle
					badgeBg := settingsGlassTint(p, 0.52, 0.36)
					if st.ContextLegacy {
						badgeText = "—"
					} else if st.ContextTokens > 0 {
						badgeText = fmt.Sprintf("%.1f%%", st.ContextPercent)
						badgeCol = fg
						badgeBg = fg.Alpha(0.12)
					}
					ui.Row(c).Height(20).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(badgeBg).Children(func() {
						applyNumericContentTransition(
							ui.Text(c.Key("ctx-pop-pct-"+t.ID), badgeText).Font(p.CodeFont).FontFeatures("tnum").
								FontSize(11).FontWeight(620).TextColor(badgeCol).SingleLine(),
							reduceMotion, instant,
						)
					})
				})

				// Main gauge card
				gaugeCard := ui.Column(c).FillWidth().Padding(11, 12).Gap(8).Radius(11).
					Background(settingsGlassTint(p, 0.56, 0.34)).Border(1, settingsGlassCardBorder(p))
				if !glassIsSolid(p.GlassLevel) && !p.Dark {
					gaugeCard.Shadow(0, 1, 6, 0, p.Shadow.Alpha(0.14))
				}
				stagger.Apply(gaugeCard, 0, 1)
				var animPct float32
				var barSettled bool
				gaugeCard.Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Baseline).Gap(6).Children(func() {
						usedStr := "0"
						if st.ContextLegacy {
							usedStr = "—"
						} else if st.ContextTokens > 0 {
							usedStr = formatCompactContext(st.ContextTokens)
						}
						applyNumericContentTransition(
							ui.Text(c.Key("ctx-pop-used-"+t.ID), usedStr).Font(p.CodeFont).FontFeatures("tnum").
								FontSize(18).FontWeight(680).TextColor(p.Text).SingleLine(),
							reduceMotion, instant,
						)
						ui.Text(c, "/ "+formatCompactContext(st.ContextWindow)+" tokens").Font(p.CodeFont).FontFeatures("tnum").
							FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
						ui.Spacer(c)
						if !st.ContextLegacy {
							rem := max(st.ContextWindow-st.ContextTokens, 0)
							applyNumericContentTransition(
								ui.Text(c.Key("ctx-pop-rem-"+t.ID), s.tr("Remaining")+" "+formatCompactContext(rem)).Font(p.CodeFont).FontFeatures("tnum").
									FontSize(11).TextColor(p.TextMuted).SingleLine(),
								reduceMotion, instant,
							)
						}
					})

					// Smooth horizontal fill bar (SendGrad + 2px Warning auto-compact tick at 88%, Spec 5.4)
					barTrack := p.BorderStrong.Alpha(0.32)
					if p.Dark {
						barTrack = p.BorderStrong.Alpha(0.55)
					}
					barBox := ui.Box(c.Key("ctx-pop-bar-" + t.ID)).FillWidth().Height(6.5)
					if reduceMotion || instant {
						animPct = barBox.Jump("ctx-bar", float32(st.ContextPercent))
					} else {
						animPct = barBox.AnimateTo("ctx-bar", float32(st.ContextPercent), hudBarAnim)
					}
					barSettled = barBox.Settled("ctx-bar")
					barBox.Draw(func(pt *ui.Painter, r ui.Rect) {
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

					if p.Nebula {
						ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
							ui.Text(c, s.tr("Context")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							ui.Text(c, s.tr("Auto-compact ≈ 88%")).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
						})
					}

					statusText := s.tr("No messages in context yet")
					statusCol := p.TextSubtle
					switch {
					case st.ContextLegacy:
						statusText = s.tr("Context pending next turn")
					case st.ContextTokens > 0 && st.ContextPercent >= 80:
						statusText = s.tr("Context nearly full")
						statusCol = p.Danger
					case st.ContextTokens > 0 && st.ContextPercent >= 60:
						statusText = s.tr("Context elevated")
						statusCol = p.Warning
					case st.ContextTokens > 0:
						statusText = s.tr("Context healthy")
						statusCol = p.TextMuted
					}
					ui.Text(c, statusText).FontSize(11).LineHeight(1.4).TextColor(statusCol)
				})

				metaCol := ui.Column(c).FillWidth().Gap(8)
				stagger.Apply(metaCol, 1, 1)
				metaCol.Children(func() {
					s.modelContextWindowRow(c, p, t, st)

					kv := func(label, val string) {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
							ui.Text(c, label).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
							ui.Spacer(c)
							ui.Text(c, val).Font(p.CodeFont).FontFeatures("tnum").
								FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
						})
					}
					if st.CompactCount > 0 {
						cmpVal := fmt.Sprintf("%d", st.CompactCount)
						if zh {
							cmpVal = fmt.Sprintf("%d 次", st.CompactCount)
						}
						kv(s.tr("Compactions"), cmpVal)
					}
					if st.TotalTokens > 0 {
						kv(s.tr("Session cumulative"), formatTokenCount(st.TotalTokens)+" tok")
					}
				})
				emitHUDContinuity("composer-ctx-pop-"+t.ID, hudContinuitySnapshot{
					Value:        animPct,
					Target:       float32(st.ContextPercent),
					PopoverDur:   popTr.Duration,
					InFlight:     !barSettled || stagger.active,
					ReduceMotion: reduceMotion,
				})
			})
		})
	})
	syncPopoverFocus(btn, "composer-ctx-pop-"+t.ID, s.contextPopOpen, popFocusWithin, popPressedOutside)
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

func (s *desktop) modelContextWindowRow(c *ui.Context, p palette, t domain.Thread, st liveSessionStats) {
	model := s.contextWindowModel(t)
	var choices []int64
	if model.ContextWindow != nil {
		choices = model.ContextWindow.Choices()
	}
	canChange := len(choices) > 0 && !st.Running && t.Role != "reviewer" && (s.connected || s.writes == nil)
	reduceMotion := s.reduceMotion(c)
	openChoices := canChange && s.contextWindowOptionsOpen
	host := ui.Column(c.Key("context-window-host-" + t.ID)).FillWidth()
	prog := s.animatedDisclosureProgress(host, "ctx-win-fold", openChoices, reduceMotion)

	host.Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			ui.Text(c, s.tr("Model limit")).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
			ui.Spacer(c)
			value := formatCompactContext(st.ContextWindow)
			if !canChange {
				ui.Text(c, value).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
				return
			}
			button := ui.ButtonBase(c.Key("context-window-choices-"+t.ID)).
				Label(s.tr("Model limit")+" "+value).Expanded(s.contextWindowOptionsOpen).
				Height(24).Padding(0, 6).Gap(4).Radius(6).AlignItems(ui.Center).
				Border(1, ui.Transparent).Cursor(ui.CursorPointer).Transition(p.Transition)
			if button.Hovered() || s.contextWindowOptionsOpen {
				button.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
			}
			button.Children(func() {
				ui.Text(c, value).Font(p.CodeFont).FontFeatures("tnum").
					FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
				ui.Icon(c, kubai.ChevronDown()).FontSize(11.5).TextColor(p.IconMuted).Rotate(180 * prog)
			}).OnClick(func() { s.contextWindowOptionsOpen = !s.contextWindowOptionsOpen })
		})

		s.animatedDisclosureBody(c, host, "ctx-win-body-"+t.ID, openChoices, prog, func() {
			current := model.ContextWindow.Default
			if t.ContextWindow > 0 {
				current = min(t.ContextWindow, model.ContextWindow.Max)
			}
			ui.Box(c).FillWidth().Padding(6, 0, 0, 0).Children(func() {
				ui.Row(c).FillWidth().Gap(4).Padding(3).Radius(8).
					Background(settingsGlassTint(p, 0.44, 0.30)).Border(1, settingsGlassCardBorder(p)).
					Children(func() {
						for _, size := range choices {
							label := formatCompactContext(size)
							selected := size == current
							option := ui.ButtonBase(c.Key("context-window-"+label)).Label(label).Selected(selected).
								Grow(1).Height(24).Padding(0, 6).Center().
								Radius(6).Border(1, ui.Transparent).Cursor(ui.CursorPointer).Transition(p.Transition)
							fg := p.TextMuted
							if selected {
								option.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
								fg = p.Accent
							} else if option.Hovered() {
								option.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
								fg = p.Text
							}
							option.Children(func() {
								ui.Text(c, label).Font(p.CodeFont).FontFeatures("tnum").
									FontSize(11.5).FontWeight(550).TextColor(fg).SingleLine()
							}).OnClick(func() {
								tokens := size
								if size == model.ContextWindow.Default {
									tokens = 0
								}
								s.contextWindowOptionsOpen = false
								if tokens != t.ContextWindow {
									s.setThreadContextWindow(t, domain.ContextWindowSelection{Model: model.ID, Tokens: tokens})
								}
							})
						}
					})
			})
		})
	})
}

// sessionTelemetryPill renders a compact, whisper-quiet session telemetry trigger pill
// (placed inline inside the 40px island header on desktop, or subtly beneath the composer
// on narrow viewports) that pops open the full Turn Telemetry cockpit popover on click.
func (s *desktop) sessionTelemetryPill(c *ui.Context, p palette, t domain.Thread, st liveSessionStats, activeRun domain.Run, running, popDown bool) {
	if !st.HasData {
		return
	}

	zh := s.isZH()
	sessionHitPct, hasSessionCache := domain.CacheHitRateKnown(st.InputTokens, st.CacheReadTokens, st.CacheWriteTokens, st.CacheKnown)
	state := s.threadState(t.ID)
	phase := s.threadOrbPhase(t, state)
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active

	pill := ui.ButtonBase(c.Key("composer-stats-"+t.ID)).Label(s.tr("Turn telemetry")).
		Height(24).Padding(0, 8).Gap(5.5).Radius(8).
		AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if s.statsPopOpen {
		pill.Background(p.SurfaceHover.Alpha(0.85)).Border(1, p.BorderStrong)
	} else if pill.Hovered() {
		pill.Background(p.SurfaceHover.Alpha(0.62)).Border(1, p.Border)
	} else {
		pill.Background(ui.Transparent).Border(1, ui.Transparent)
	}
	chevProg := s.animatedDisclosureProgress(pill, "stats-pill-chev-"+t.ID, s.statsPopOpen, reduceMotion)

	dotSep := func() {
		ui.Text(c, "·").FontSize(10.5).TextColor(p.TextSubtle.Alpha(0.55)).SingleLine().Shrink(0)
	}

	var anchorGlyphEl ui.Element
	pill.Children(func() {
		if running || phase == phaseApproval || phase == phaseConfirm || state == domain.Failed || state == domain.Interrupted {
			settledStatic := !running && (state == domain.Failed || state == domain.Interrupted)
			agentOrb(c, "comp-orb-"+t.ID, t.Runtime, phase, 13.5, running, agentOrbOpts{
				Effort:       s.effectiveThreadEffort(t),
				Dark:         p.Dark,
				Theme:        p,
				ReduceMotion: reduceMotion,
				DisableAura:  true,
				UseFixedTime: settledStatic,
				FixedTime:    2.0,
			}, ui.Element{}, 0, 0)

			if running {
				durTxt := formatWorkDuration(st.TurnDuration, zh, true)
				liveMain := fmt.Sprintf("Turn %d · %s", max(st.Turns, 1), durTxt)
				if zh {
					liveMain = fmt.Sprintf("第 %d 轮 · %s", max(st.Turns, 1), durTxt)
				}
				if phase == phaseApproval || phase == phaseConfirm {
					liveMain = orbPhaseShortBadge(phase, zh) + " · " + liveMain
				}
				ui.Text(c, liveMain).FontSize(11).FontWeight(520).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
				if st.TurnSpeed > 0 {
					dotSep()
					ui.Text(c.Key("live-tps-"+activeRun.ID), formatSpeedTPS(st.TurnSpeed)).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(11).FontWeight(540).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
				effTier := domain.EffectiveServiceTier(domain.ServiceTier(st.TurnServiceTier), domain.TierStandard)
				if effTier != domain.TierStandard {
					_, _, tierFg, tierIc := speedTierColors(p, effTier)
					ui.Row(c).Gap(2.5).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Icon(c, tierIc).Size(10.5, 10.5).FontSize(10.5).TextColor(tierFg).Shrink(0)
						ui.Text(c, s.speedTierLabel(effTier)).FontSize(10.5).FontWeight(580).TextColor(tierFg).SingleLine()
					})
				}
			} else {
				statusLabel := orbPhaseShortBadge(phase, zh)
				if st.TotalTokens > 0 {
					statusLabel += " · " + formatTokenCount(st.TotalTokens)
				}
				ui.Text(c, statusLabel).FontSize(11).FontWeight(520).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
			}
		} else {
			anchorGlyphEl = ui.Icon(c.Key("stats-pill-ic-"+t.ID), kubai.Activity()).FontSize(11.5).TextColor(p.IconMuted.Alpha(0.85)).Shrink(0)
			// Compact scannable idle metrics: [9.4M · 18 tok/s · ● 命中 99.0%] or [6 轮 · 81 步]
			shownPrimary := false
			if st.TotalTokens > 0 {
				applyNumericContentTransition(
					ui.Text(c.Key("stats-pill-tok-"+t.ID), formatTokenCount(st.TotalTokens)).Font(p.CodeFont).FontSize(11).FontWeight(520).
						FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0),
					reduceMotion, instant,
				)
				shownPrimary = true
			}
			if st.OverallSpeed > 0 {
				if shownPrimary {
					dotSep()
				}
				applyNumericContentTransition(
					ui.Text(c.Key("stats-pill-spd-"+t.ID), fmt.Sprintf("%.0f tok/s", math.Round(st.OverallSpeed))).
						Font(p.CodeFont).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0),
					reduceMotion, instant,
				)
				shownPrimary = true
			}
			if !shownPrimary {
				turnSummary := fmt.Sprintf("%d turns · %d steps", max(st.Turns, 1), st.Steps)
				if zh {
					turnSummary = fmt.Sprintf("%d 轮 · %d 步", max(st.Turns, 1), st.Steps)
				}
				ui.Text(c, turnSummary).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
			}
		}

		if hasSessionCache && !running {
			dotSep()
			hitTxt := fmt.Sprintf("%s %.1f%%", s.tr("Hit"), sessionHitPct)
			if !zh {
				hitTxt = fmt.Sprintf("%.1f%% hit", sessionHitPct)
			}
			if sessionHitPct >= 50 {
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Box(c).Size(4.5, 4.5).Radius(2.25).Background(p.Success.Alpha(0.88)).Shrink(0)
					applyNumericContentTransition(
						ui.Text(c.Key("stats-pill-hit-"+t.ID), hitTxt).Font(p.CodeFont).FontSize(11).FontWeight(540).FontFeatures("tnum").
							TextColor(p.Success.Alpha(0.92)).SingleLine(),
						reduceMotion, instant,
					)
				})
			} else {
				applyNumericContentTransition(
					ui.Text(c.Key("stats-pill-hit-"+t.ID), hitTxt).Font(p.CodeFont).FontSize(11).FontWeight(520).FontFeatures("tnum").
						TextColor(p.TextSubtle).SingleLine(),
					reduceMotion, instant,
				)
			}
		}

		chev := kubai.ChevronDown()
		if !popDown {
			chev = kubai.ChevronUp()
		}
		ui.Icon(c, chev).FontSize(10.5).TextColor(p.IconMuted.Alpha(0.75)).Shrink(0).Rotate(180 * chevProg)
	}).OnClick(func() {
		s.statsPopOpen = !s.statsPopOpen
		if s.statsPopOpen {
			s.contextPopOpen = false
		}
	})

	var popFocusWithin, popPressedOutside bool
	ui.PopoverBase(c.Key("composer-stats-pop-"+t.ID), pill, &s.statsPopOpen, func(panel ui.Element) {
		popSide := motion.Top
		if popDown {
			popSide = motion.Bottom
			panel.AttachTo(pill, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(8, 0, 0, 0).AttachedOrigin()
		} else {
			panel.AttachTo(pill, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 8, 0).AttachedOrigin()
		}
		popTr := panelCornerOpenTransition(popSide, reduceMotion, instant)
		panel.Width(360).Radius(16).Material(liquidPopoverMaterial(p, s.themeWave.active)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 16, 38, 0, liquidGlassShadow(p)).Clip().TextColor(p.Text).Transition(popTr)
		popFocusWithin = panel.FocusWithin()
		popPressedOutside = panel.PressedOutside()

		stagger := beginMenuStagger(c, panel, "stats-pop-stagger-"+t.ID, 4, reduceMotion, instant)
		fallbackModel := s.runtimeSettings.ConfigFor(t.Runtime).Model
		effModel := displayModelName(s, t.Runtime, t.Model, fallbackModel)

		kvRow := func(label, value string) {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Text(c, label).FontSize(12).TextColor(p.TextMuted).Shrink(0)
				ui.Spacer(c)
				ui.Text(c, value).FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(p.Text).SingleLine().Ellipsis("…")
			})
		}

		panel.Children(func() {
			ui.Column(c).FillWidth().Padding(14, 15, 13, 15).Gap(10).Children(func() {
				// Header
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					hdrIc := ui.Icon(c.Key("stats-pop-ic-"+t.ID), kubai.Activity()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
					if anchorGlyphEl != (ui.Element{}) {
						applySummaryOriginGlide(c, panel, hdrIc, "stats-ic-glide-"+t.ID, anchorGlyphEl.Bounds(), reduceMotion, instant)
					}
					ui.Text(c, s.tr("Turn telemetry")).FontSize(13.5).FontWeight(650).TextColor(p.Text).Grow(1)
					meta := fmt.Sprintf("%d turns · %d steps", max(st.Turns, 1), st.Steps)
					if zh {
						meta = fmt.Sprintf("%d 轮 · %d 步 · %d 条", max(st.Turns, 1), st.Steps, st.Records)
					}
					ui.Text(c, meta).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
				})

				// 3-column mini telemetry KPI tiles (frosted crystal glass insets)
				ui.Row(c).FillWidth().Gap(7).Children(func() {
					tile := func(idx int, key, val, lbl string, col ui.Color) {
						card := ui.Column(c.Key("stats-tile-"+key+"-"+t.ID)).Grow(1).Basis(0).Padding(9, 8).Gap(2.5).Radius(11).
							Background(settingsGlassTint(p, 0.56, 0.34)).Border(1, settingsGlassCardBorder(p)).
							AlignItems(ui.Center)
						if !glassIsSolid(p.GlassLevel) && !p.Dark {
							card.Shadow(0, 1, 6, 0, p.Shadow.Alpha(0.14))
						}
						stagger.Apply(card, idx, 1)
						card.Children(func() {
							applyNumericContentTransition(
								ui.Text(c.Key("stats-tile-v-"+key+"-"+t.ID), val).FontSize(14.5).FontWeight(660).FontFeatures("tnum").TextColor(col).SingleLine(),
								reduceMotion, instant,
							)
							ui.Text(c, lbl).FontSize(10.5).FontWeight(500).TextColor(p.TextSubtle).SingleLine()
						})
					}
					tokVal := "—"
					if st.TotalTokens > 0 {
						tokVal = formatTokenCount(st.TotalTokens)
					}
					spdVal := "—"
					if st.OverallSpeed > 0 {
						spdVal = fmt.Sprintf("%.0f/s", math.Round(st.OverallSpeed))
					}
					tile(0, "tok", tokVal, s.tr("Total tokens"), p.Text)
					tile(1, "spd", spdVal, s.tr("Avg speed"), p.Accent)
					tile(2, "tools", fmt.Sprint(st.ToolCalls), s.tr("Tool calls"), p.Info)
				})

				// Animated token & prompt-cache distribution bar (Spec 5.4: Cache=Accent, Input=Primary, Output=Accent2)
				if hasSessionCache {
					cacheCol := p.Success
					inCol := p.Accent
					outCol := p.Info
					writeCol := p.Warning
					if p.Nebula {
						cacheCol = p.Accent
						inCol = p.PrimaryFill
						outCol = p.Accent2Fill
					}
					sum := float64(st.CacheReadTokens + st.CacheWriteTokens + st.InputTokens + st.OutputTokens)
					if sum > 0 {
						readPct := float32(float64(st.CacheReadTokens) * 100 / sum)
						writePct := float32(float64(st.CacheWriteTokens) * 100 / sum)
						inPct := float32(float64(st.InputTokens) * 100 / sum)
						distWrap := ui.Column(c).FillWidth().Gap(6)
						stagger.Apply(distWrap, 3, 1)
						distWrap.Children(func() {
							distBar := ui.Box(c.Key("stats-dist-" + t.ID)).FillWidth().Height(6.5)
							var animRead, animWrite, animIn float32
							if reduceMotion || instant {
								animRead = distBar.Jump("cr-pct", readPct)
								animWrite = distBar.Jump("cw-pct", writePct)
								animIn = distBar.Jump("in-pct", inPct)
							} else {
								animRead = distBar.AnimateTo("cr-pct", readPct, hudBarAnim)
								animWrite = distBar.AnimateTo("cw-pct", writePct, hudBarAnim)
								animIn = distBar.AnimateTo("in-pct", inPct, hudBarAnim)
							}
							distBar.Draw(func(pt *ui.Painter, r ui.Rect) {
								rad := r.H / 2
								pt.Clip(r, rad, func() {
									// Base layer = Output
									pt.Fill(r, outCol.Alpha(0.88), 0)
									x := r.X
									if w := r.W * (animRead / 100); w > 0.5 {
										pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, cacheCol, 0)
										x += w
									}
									if w := r.W * (animWrite / 100); w > 0.5 {
										pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, writeCol, 0)
										x += w
									}
									if w := r.W * (animIn / 100); w > 0.5 {
										pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, inCol, 0)
									}
								})
							})
							// Row 1: Cache hit rate + Read/Write breakdown
							ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Gap(6).Children(func() {
								hitCol := p.TextMuted
								if sessionHitPct >= 50 {
									hitCol = cacheCol
								}
								ui.Row(c).AlignItems(ui.Center).Gap(5).Children(func() {
									ui.Box(c).Size(7, 7).Radius(3.5).Background(cacheCol)
									ui.Text(c, fmt.Sprintf("%s %.1f%%", s.tr("Cache hit"), sessionHitPct)).
										FontSize(11).FontWeight(620).FontFeatures("tnum").TextColor(hitCol).SingleLine()
								})
								rwTxt := fmt.Sprintf("%s %s · %s %s", s.tr("Read"), formatTokenCount(st.CacheReadTokens), s.tr("Write"), formatTokenCount(st.CacheWriteTokens))
								ui.Text(c, rwTxt).Font(p.CodeFont).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
							})
							// Row 2: Uncached Input + Output
							ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Gap(6).Children(func() {
								ui.Row(c).AlignItems(ui.Center).Gap(5).Children(func() {
									ui.Box(c).Size(7, 7).Radius(3.5).Background(inCol)
									ui.Text(c, fmt.Sprintf("%s %s", s.tr("Input"), formatTokenCount(st.InputTokens))).
										FontSize(10.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
								})
								ui.Row(c).AlignItems(ui.Center).Gap(5).Children(func() {
									ui.Box(c).Size(7, 7).Radius(3.5).Background(outCol)
									ui.Text(c, fmt.Sprintf("%s %s", s.tr("Output"), formatTokenCount(st.OutputTokens))).
										FontSize(10.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
								})
							})
						})
					}
				} else if st.InputTokens > 0 || st.OutputTokens > 0 {
					sum := float64(st.InputTokens + st.OutputTokens)
					inPct := float32(float64(st.InputTokens) * 100 / sum)
					outPct := 100 - inPct
					ui.Column(c).FillWidth().Gap(5).Children(func() {
						distBar := ui.Box(c.Key("stats-dist-" + t.ID)).FillWidth().Height(6)
						animIn := distBar.AnimateTo("in-pct", inPct, hudBarAnim)
						distBar.Draw(func(pt *ui.Painter, r ui.Rect) {
							pt.Fill(r, p.Info.Alpha(0.75), 3)
							w := r.W * (animIn / 100)
							if w > 1 {
								pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: w, H: r.H}, p.Accent, 3)
							}
						})
						ui.Row(c).FillWidth().Justify(ui.SpaceBetween).Children(func() {
							ui.Row(c).AlignItems(ui.Center).Gap(5).Children(func() {
								ui.Box(c).Size(7, 7).Radius(3.5).Background(p.Accent)
								ui.Text(c, fmt.Sprintf("%s %.0f%% (%s)", s.tr("Input"), math.Round(float64(inPct)), formatTokenCount(st.InputTokens))).
									FontSize(10.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
							})
							ui.Row(c).AlignItems(ui.Center).Gap(5).Children(func() {
								ui.Box(c).Size(7, 7).Radius(3.5).Background(p.Info)
								ui.Text(c, fmt.Sprintf("%s %.0f%% (%s)", s.tr("Output"), math.Round(float64(outPct)), formatTokenCount(st.OutputTokens))).
									FontSize(10.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
							})
						})
					})
				}

				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

				// Current turn breakdown
				ui.Text(c, s.tr("Current turn")).FontSize(12).FontWeight(620).TextColor(p.Text)
				turnStatus := s.tr("Completed")
				if running {
					turnStatus = s.tr("In progress")
				}
				kvRow(s.tr("Status"), turnStatus)
				if st.TurnTotal > 0 && (st.TurnInput > 0 || st.TurnOutput > 0 || st.TurnCacheRead > 0 || st.TurnCacheWrite > 0) {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Text(c, s.tr("Token")).FontSize(12).TextColor(p.TextMuted).Shrink(0)
						ui.Spacer(c)
						ui.Row(c).AlignItems(ui.Center).Gap(4).Shrink(0).Children(func() {
							ui.Text(c, formatTokenCount(st.TurnTotal)).FontSize(12).FontWeight(620).FontFeatures("tnum").TextColor(p.Text).SingleLine()
							detail := fmt.Sprintf("(%s %s · %s %s)", s.tr("Input"), formatTokenCount(st.TurnInput), s.tr("Output"), formatTokenCount(st.TurnOutput))
							ui.Text(c, detail).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
						})
					})
				} else if st.TurnOutput > 0 {
					kvRow(s.tr("Output"), formatTokenCount(st.TurnOutput)+" tok")
				}
				if turnHitPct, ok := domain.CacheHitRateKnown(st.TurnInput, st.TurnCacheRead, st.TurnCacheWrite, st.TurnCacheKnown); ok {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Text(c, s.tr("Cache")).FontSize(12).TextColor(p.TextMuted).Shrink(0)
						ui.Spacer(c)
						hitCol := p.Text
						if turnHitPct >= 50 {
							hitCol = p.Success
						}
						ui.Row(c).AlignItems(ui.Center).Gap(4).Shrink(0).Children(func() {
							rw := fmt.Sprintf("%s %s · %s %s ·", s.tr("Read"), formatTokenCount(st.TurnCacheRead), s.tr("Write"), formatTokenCount(st.TurnCacheWrite))
							ui.Text(c, rw).FontSize(11.5).FontWeight(520).FontFeatures("tnum").TextColor(p.Text).SingleLine()
							ui.Text(c, fmt.Sprintf("%s %.1f%%", s.tr("Hit"), turnHitPct)).
								FontSize(11.5).FontWeight(640).FontFeatures("tnum").TextColor(hitCol).SingleLine()
						})
					})
				} else if st.TurnTotal > 0 && !running {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Text(c, s.tr("Cache")).FontSize(12).TextColor(p.TextMuted).Shrink(0)
						ui.Spacer(c)
						ui.Text(c, s.tr("Not captured (legacy)")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
					})
				}
				if st.TurnDuration > 0 {
					kvRow(s.tr("Duration"), formatWorkDuration(st.TurnDuration, zh, running))
				}
				if st.TotalDuration > st.TurnDuration {
					kvRow(s.tr("Total duration"), formatWorkDuration(st.TotalDuration, zh, running))
				}
				if st.TurnSpeed > 0 {
					kvRow(s.tr("Speed"), formatSpeedTPS(st.TurnSpeed))
				}
				if st.ContextWindow > 0 && !st.ContextLegacy && st.ContextTokens > 0 {
					kvRow(s.tr("Context"), fmt.Sprintf("%s / %s (%.1f%%)", formatCompactContext(st.ContextTokens), formatCompactContext(st.ContextWindow), st.ContextPercent))
				}
				kvRow(s.tr("Model"), runtimeShortName(t.Runtime)+" / "+effModel)

				ui.Text(c, s.tr("Live metrics include reasoning, tool calls, and network latency.")).
					FontSize(10.5).LineHeight(1.4).TextColor(p.TextSubtle)
				emitHUDContinuity("composer-stats-pop-"+t.ID, hudContinuitySnapshot{
					Value:        chevProg,
					Target:       boolToF32(s.statsPopOpen),
					PopoverDur:   popTr.Duration,
					InFlight:     stagger.active || !pill.Settled("stats-pill-chev-"+t.ID),
					ReduceMotion: reduceMotion,
				})
			})
		})
	})
	syncPopoverFocus(pill, "composer-stats-pop-"+t.ID, s.statsPopOpen, popFocusWithin, popPressedOutside)
}

// ============================================================================
// 4. Sidebar Live Execution Card (Paint-Only 24 FPS Rail, Zero Layout Churn)
// ============================================================================

func (s *desktop) sidebarRunningCard(c *ui.Context, p palette, t domain.Thread, now time.Time) {
	selected := t.ID == s.visibleSessionSelection()
	proj := s.projectFor(t.ProjectID)
	relTime := s.formatRelativeTime(now, s.threadActivityTime(t.ID))
	rawBranch := strings.TrimSpace(t.Branch)
	if rawBranch == "" {
		rawBranch = strings.TrimSpace(proj.Branch)
	}
	reduceMotion := s.reduceMotion(c)

	sbBrand := modelBrandSlug(t.Runtime, s.effectiveThreadModel(t))
	sbEffort := s.effectiveThreadEffort(t)
	sbMode := orbWorking
	if activeRun, ok := s.active(t.ID); ok {
		var hist []domain.Entry
		if sv := s.sessions[t.ID]; sv != nil {
			hist = sv.history
		}
		sbMode = inferActiveOrbMode(hist, activeRun.ID, activeRun.State)
	}
	for _, a := range s.snapshot.Approvals {
		if a.ThreadID == t.ID {
			sbMode = orbWaiting
			break
		}
	}

	var (
		hasPlan  bool
		planPct  float32
		planMeta string
	)
	if sv := s.sessions[t.ID]; sv != nil {
		if ps, ok := s.sessionPlan(sv); ok {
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
		if activeRun, ok := s.active(t.ID); ok && !activeRun.StartedAt.IsZero() {
			elapsed := now.Sub(activeRun.StartedAt)
			if elapsed < 0 {
				elapsed = 0
			}
			c.After(time.Second)
			planMeta = fmt.Sprintf("%s · %s", modeVerb, formatWorkDuration(elapsed, s.isZH(), true))
		}
	}

	cardBorder := p.Border
	if selected {
		cardBorder = p.BorderStrong
	}

	cardTr := sidebarRowTransition(p, reduceMotion || s.prefs.ReduceMotion)
	card := ui.ButtonBase(c.Key(t.ID)).Label(t.Title).Column().AlignItems(ui.Stretch).Justify(ui.Start).
		FillWidth().Padding(8, 10, 8, 10).Gap(5).Radius(8).Cursor(ui.CursorPointer).
		Background(p.SurfaceRaised).Border(1, cardBorder).Clip().
		Transition(cardTr)
	if card.Hovered() && !selected {
		card.BorderColor(p.BorderStrong)
	}

	card.Children(func() {
		// Row 1 (fixed 22px): Live Brand 3D Thinking Orb + Title + elapsed/relative time
		sbPhase := s.threadOrbPhase(t, domain.Running)
		ui.Row(c).FillWidth().Height(22).AlignItems(ui.Center).Gap(7).Children(func() {
			agentOrb(c, "sb-run-orb-"+t.ID, t.Runtime, sbPhase, 18, true, agentOrbOpts{
				Effort:       sbEffort,
				Dark:         p.Dark,
				Theme:        p,
				ReduceMotion: reduceMotion || s.prefs.ReduceMotion,
				DisableAura:  true,
				StartMark:    true,
			}, card, 20, 19)
			_ = sbBrand
			ui.Text(c, t.Title).FontSize(12.5).FontWeight(580).TextColor(p.Text).
				SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			if relTime != "" {
				ui.Text(c, relTime).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
			}
		})

		// Row 2 (fixed 18px): Crisp monochrome track bar + status + vendor logo
		ui.Row(c).FillWidth().Height(18).AlignItems(ui.Center).Gap(7).Children(func() {
			track := ui.Box(c.Key("run-track-" + t.ID)).Width(46).Height(3.5).Shrink(0)
			shownPct := track.AnimateTo("run-pct", planPct, hudRibbonAnim)
			track.Draw(func(pt *ui.Painter, r ui.Rect) {
				rad := r.H / 2
				pt.Fill(r, p.SurfaceHover, rad)
				if hasPlan {
					w := max(r.H, r.W*(shownPct/100))
					pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: min(r.W, w), H: r.H}, p.Primary, rad)
					return
				}
				if reduceMotion {
					pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W * 0.55, H: r.H}, p.Primary, rad)
					return
				}
				pt.AnimationFrameRate(hudAmbientFPS)
				phase := float32(pt.Now().UnixMilli()%1500) / 1500.0
				pos := float32(0.5-0.5*math.Cos(float64(phase)*2*math.Pi)) * (r.W - 18)
				pt.Clip(r, rad, func() {
					pt.Fill(ui.Rect{X: r.X + pos, Y: r.Y, W: 18, H: r.H}, p.Primary, rad)
				})
			})
			ui.Text(c, planMeta).FontSize(11).FontWeight(520).FontFeatures("tnum").
				TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			runtimeLogo(c, t.Runtime, 14)
		})
	}).OnClick(func() {
		s.selectThread(t)
		s.narrowPage = 1
	})
	s.threadContextMenu(c, p, card, t, rawBranch, false)
}
