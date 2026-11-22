package ui

import (
	"encoding/json"
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

// ============================================================================
// GPU-Budgeted Motion Presets & Vector Cockpit Primitives (Akivili HUD)
// ============================================================================

const (
	// Ambient running indicators draw paint-only at 24 FPS (zero layout pass,
	// 60-83% less GPU than full-vsync 60-144Hz loops) and stop completely at idle.
	hudAmbientFPS = 24
)

var (
	hudGaugeAnim  = motion.Smooth(360 * time.Millisecond)
	hudBarAnim    = motion.Snappy(240 * time.Millisecond)
	hudRibbonAnim = motion.Smooth(320 * time.Millisecond)
)

// cockpitArcGauge draws Akivili's signature open-bottom 270° instrument arc gauge
// (sweeping smoothly from -135° to +135° with a luminous end-cap node).
// Supports both smooth mount-entrance sweep (bounded to 380ms) and live value transitions
// via finite AnimateTo, dropping to 0 FPS (0% GPU) immediately upon settling.
func cockpitArcGauge(c *ui.Context, key string, diameter, stroke, pct float32, enterAt time.Time, delay time.Duration, fg, track ui.Color, center func()) ui.Element {
	clamped := pct
	if clamped < 0 {
		clamped = 0
	}
	if clamped > 100 {
		clamped = 100
	}
	el := ui.Box(c.Key(key)).Size(diameter, diameter).Center().Shrink(0)
	anim := hudGaugeAnim
	anim.Delay = delay
	shown := el.AnimateTo("cockpit-arc", clamped, anim)
	reduceMotion := c.Preferences().ReduceMotion

	const (
		startDeg = -135.0
		sweepDeg = 270.0
		enterDur = 420 * time.Millisecond
	)
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		cx, cy := r.X+r.W/2, r.Y+r.H/2
		rad := min(r.W, r.H)/2 - stroke/2 - 1.5
		if rad <= 2 {
			return
		}
		buildArc := func(frac float64) (ui.Path, float32, float32) {
			var path ui.Path
			steps := max(10, int(72*frac))
			var endX, endY float32
			for i := 0; i <= steps; i++ {
				deg := startDeg + sweepDeg*frac*float64(i)/float64(steps)
				radian := deg * math.Pi / 180.0
				x := cx + rad*float32(math.Sin(radian))
				y := cy - rad*float32(math.Cos(radian))
				if i == 0 {
					path.MoveTo(x, y)
				} else {
					path.LineTo(x, y)
				}
				endX, endY = x, y
			}
			return path, endX, endY
		}

		bgArc, _, _ := buildArc(1.0)
		pt.StrokePath(bgArc.Cap(ui.RoundCap), stroke, track)

		enterMult := float64(1.0)
		if !reduceMotion && !enterAt.IsZero() {
			elapsed := pt.Now().Sub(enterAt) - delay
			if elapsed < 0 {
				enterMult = 0
				pt.AnimationFrameRate(60)
			} else if elapsed < enterDur {
				u := float64(elapsed) / float64(enterDur)
				// Smooth cubic ease-out: fast lift, silk landing
				inv := 1.0 - u
				enterMult = 1.0 - inv*inv*inv
				pt.AnimationFrameRate(60)
			}
		}

		frac := (float64(shown) / 100.0) * enterMult
		if frac <= 0.004 {
			rad0 := startDeg * math.Pi / 180.0
			sx := cx + rad*float32(math.Sin(rad0))
			sy := cy - rad*float32(math.Cos(rad0))
			var dot ui.Path
			pt.FillPath(dot.Circle(sx, sy, stroke*0.56), fg)
			return
		}
		if frac > 1 {
			frac = 1
		}
		fgArc, ex, ey := buildArc(frac)
		pt.StrokePath(fgArc.Cap(ui.RoundCap), stroke, fg)
		var tipHalo, tipCore ui.Path
		pt.FillPath(tipHalo.Circle(ex, ey, stroke*0.72), fg.Alpha(0.28))
		pt.FillPath(tipCore.Circle(ex, ey, stroke*0.38), ui.RGB(255, 255, 255).Alpha(0.85))
	})
	if center != nil {
		el.Children(center)
	}
	return el
}

// animatedFuelBar renders a sleek horizontal meter whose width animates smoothly
// via finite AnimateTo (zero ongoing GPU cost once settled).
func animatedFuelBar(c *ui.Context, key string, w, h, pct float32, delay time.Duration, fg, track ui.Color) ui.Element {
	clamped := pct
	if clamped < 0 {
		clamped = 0
	}
	if clamped > 100 {
		clamped = 100
	}
	el := ui.Box(c.Key(key)).Size(w, h).Shrink(0)
	anim := hudBarAnim
	anim.Delay = delay
	shown := el.AnimateTo("fuel-pct", clamped, anim)
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		rad := r.H / 2
		pt.Fill(r, track, rad)
		fillW := r.W * (shown / 100)
		if clamped > 0 && fillW < r.H {
			fillW = min(r.W, r.H)
		}
		if fillW > 0.5 {
			pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: fillW, H: r.H}, fg, rad)
		}
	})
	return el
}

// orbitalStatusNode paints Akivili's compact brand-aware orbital progress indicator (Spec 11.8: 18px orb).
// Active mode runs paint-only at low GPU cost; settled mode runs at 0 FPS.
func orbitalStatusNode(c *ui.Context, key string, size float32, active, done bool, brand string, dark bool, accent, success, muted ui.Color) ui.Element {
	if active && !done {
		return agentOrb(c, key, brand, phaseToolTest, size, true, agentOrbOpts{
			Dark:         dark,
			ReduceMotion: c.Preferences().ReduceMotion,
			DisableAura:  true,
			StartMark:    true,
		}, ui.Element{}, 0, 0)
	}
	el := ui.Box(c.Key(key)).Size(size, size).Center().Shrink(0)
	if done {
		el.Draw(func(pt *ui.Painter, r ui.Rect) {
			cx, cy := r.X+r.W/2, r.Y+r.H/2
			var disc ui.Path
			pt.FillPath(disc.Circle(cx, cy, min(r.W, r.H)/2-0.5), success.Alpha(0.16))
			var ring ui.Path
			pt.StrokePath(ring.Circle(cx, cy, min(r.W, r.H)/2-1), 1.4, success)
		})
		el.Children(func() {
			ui.Icon(c, lucide.Check()).FontSize(size * 0.56).TextColor(success)
		})
		return el
	}
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		cx, cy := r.X+r.W/2, r.Y+r.H/2
		rad := min(r.W, r.H)/2 - 1.5
		var baseRing ui.Path
		pt.StrokePath(baseRing.Circle(cx, cy, rad), 1.4, muted.Alpha(0.35))
		var core ui.Path
		pt.FillPath(core.Circle(cx, cy, 2.4), muted.Alpha(0.65))
	})
	return el
}

func quotaRemainingPct(b agent.QuotaBucket) float64 {
	rem := 100 - b.UsedPercent
	if rem < 0 {
		rem = 0
	}
	if rem > 100 {
		rem = 100
	}
	return rem
}

func hudHealthColor(p palette, remPct float64) ui.Color {
	switch {
	case remPct <= 5:
		return p.Danger
	case remPct <= 30:
		return p.Warning
	case remPct <= 60:
		return p.Accent
	default:
		return p.Success
	}
}

type providerQuotaOverview struct {
	Runtime      string
	Name         string
	ShortName    string
	Plan         string
	Email        string
	Buckets      []agent.QuotaBucket
	MinRem       float64
	WeeklyRem    float64
	HasWeekly    bool
	StatusText   string
	StatusFg     ui.Color
	StatusBg     ui.Color
	Credits      string
	ResetCredits int
}

func runtimeShortName(rt string) string {
	if d, ok := domain.RuntimeByID(rt); ok && d.Short != "" {
		return d.Short
	}
	return runtimeName(rt)
}

func (s *desktop) collectQuotaOverviews(p palette) []providerQuotaOverview {
	rts := domain.RegisteredRuntimes()
	out := make([]providerQuotaOverview, 0, len(rts))
	for _, rtDesc := range rts {
		rt := rtDesc.ID
		info, ok := s.probes[rt]
		if !ok || !info.Available || info.Quota == nil || len(info.Quota.Buckets) == 0 {
			continue
		}
		minRem := 100.0
		weeklyRem := -1.0
		for _, b := range info.Quota.Buckets {
			rem := quotaRemainingPct(b)
			if rem < minRem {
				minRem = rem
			}
			lbl := strings.ToLower(strings.TrimSpace(b.Label))
			if b.WindowMinutes >= 7*24*60 || strings.Contains(lbl, "7d") || strings.Contains(lbl, "week") {
				if weeklyRem < 0 || rem < weeklyRem {
					weeklyRem = rem
				}
			}
		}
		plan := ""
		email := ""
		if info.Account != nil {
			plan = strings.TrimSpace(info.Account.Plan)
			email = strings.TrimSpace(info.Account.Email)
			if plan == "" {
				plan = s.authMethodDisplay(rt, info.Account.AuthMethod)
			}
		}
		statusText := s.tr("Healthy")
		statusFg := p.Success
		statusBg := p.SuccessSurface
		switch {
		case info.Quota.Note != "":
			statusText = s.tr("Last fetched quota")
			statusFg = p.Warning
			statusBg = p.WarningSurface
		case minRem <= 1:
			statusText = s.tr("Depleted")
			statusFg = p.Danger
			statusBg = p.DangerSurface
		case minRem <= 30:
			statusText = s.tr("Running low")
			statusFg = p.Warning
			statusBg = p.WarningSurface
		case minRem <= 60:
			statusText = s.tr("Steady")
			statusFg = p.Accent
			statusBg = p.AccentSurface
		}
		out = append(out, providerQuotaOverview{
			Runtime:      rt,
			Name:         runtimeName(rt),
			ShortName:    runtimeShortName(rt),
			Plan:         plan,
			Email:        email,
			Buckets:      info.Quota.Buckets,
			MinRem:       minRem,
			WeeklyRem:    weeklyRem,
			HasWeekly:    weeklyRem >= 0,
			StatusText:   statusText,
			StatusFg:     statusFg,
			StatusBg:     statusBg,
			Credits:      info.Quota.Credits,
			ResetCredits: info.Quota.ResetCredits,
		})
	}
	return out
}

func (s *desktop) formatBucketWindowLabel(b agent.QuotaBucket) string {
	lbl := strings.ToLower(strings.TrimSpace(b.Label))
	switch {
	case b.WindowMinutes == 300 || lbl == "5h":
		if s.isZH() {
			return "5h 窗口"
		}
		return "5h"
	case b.WindowMinutes == 10080 || lbl == "7d" || strings.Contains(lbl, "week"):
		if s.isZH() {
			return "周额度"
		}
		return "7d"
	case b.WindowMinutes == 1440 || lbl == "24h" || lbl == "1d":
		if s.isZH() {
			return "日额度"
		}
		return "24h"
	default:
		if strings.TrimSpace(b.Label) != "" {
			return b.Label
		}
		return s.quotaWindowLabel(b)
	}
}

func (s *desktop) formatResetCountdown(unixSec int64, now time.Time) string {
	if unixSec <= 0 {
		return ""
	}
	d := time.Unix(unixSec, 0).Sub(now)
	if d <= 0 {
		if s.isZH() {
			return "即将刷新"
		}
		return "Refreshing soon"
	}
	hours := int(d.Hours())
	mins := int(d.Minutes()) % 60
	if hours >= 24 {
		days := hours / 24
		remH := hours % 24
		if s.isZH() {
			if remH > 0 {
				return fmt.Sprintf("%d 天 %d 小时后刷新", days, remH)
			}
			return fmt.Sprintf("%d 天后刷新", days)
		}
		if remH > 0 {
			return fmt.Sprintf("in %dd %dh", days, remH)
		}
		return fmt.Sprintf("in %dd", days)
	}
	if hours > 0 {
		if s.isZH() {
			if mins > 0 {
				return fmt.Sprintf("%d 小时 %d 分后刷新", hours, mins)
			}
			return fmt.Sprintf("%d 小时后刷新", hours)
		}
		return fmt.Sprintf("in %dh %dm", hours, mins)
	}
	if s.isZH() {
		return fmt.Sprintf("%d 分钟后刷新", max(mins, 1))
	}
	return fmt.Sprintf("in %dm", max(mins, 1))
}

func (s *desktop) formatResetMilestone(unixSec int64, now time.Time) string {
	if unixSec <= 0 {
		return ""
	}
	t := time.Unix(unixSec, 0).Local()
	localNow := now.Local()
	y1, m1, d1 := localNow.Date()
	y2, m2, d2 := t.Date()
	clock := t.Format("15:04")
	if y1 == y2 && m1 == m2 && d1 == d2 {
		if s.isZH() {
			return "今天 " + clock
		}
		return "Today " + clock
	}
	if s.isZH() {
		weekdays := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
		return weekdays[t.Weekday()] + " " + clock
	}
	return t.Format("Mon 15:04")
}

// ============================================================================
// 1. Topbar Provider Fuel Telemetry Pill + Animated Popup
// ============================================================================

func (s *desktop) headerQuotaPill(c *ui.Context, p palette) {
	items := s.collectQuotaOverviews(p)
	if len(items) == 0 {
		return
	}

	pillBg := p.Surface
	pillBorder := p.Border
	if !p.Dark {
		pillBg = p.SurfaceRaised
	}

	btn := ui.ButtonBase(c.Key("header-quota-pill")).Label(s.tr("Provider quota")).
		Height(28).Padding(0, 9, 0, 9).Gap(9).Radius(8).
		AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).
		Background(pillBg).Border(1, pillBorder).
		Transition(p.Transition)
	if p.Nebula {
		btn.Radius(14).Padding(0, 10, 0, 10)
	}
	if btn.Hovered() || s.quotaPopOpen {
		btn.BorderColor(p.BorderStrong)
	}

	trackCol := p.SurfaceHover
	if p.Dark {
		trackCol = p.BorderStrong.Alpha(0.55)
	}

	btn.Children(func() {
		for idx, it := range items {
			if idx > 0 {
				ui.Box(c).Width(1).Height(12).Background(p.BorderSubtle).Shrink(0)
			}
			pct := it.MinRem
			if it.HasWeekly {
				pct = it.WeeklyRem
			}
			barCol := hudHealthColor(p, pct)
			pctCol := p.TextMuted
			if pct <= 15 {
				pctCol = barCol
			}
			if p.Nebula {
				// v10 design title-bar chip: 「Codex 5h 62% | Claude 周 18%」 — tightest window per provider.
				win, wpct := nebulaTightestWindow(s, it)
				ui.Row(c).AlignItems(ui.Center).Gap(5).Shrink(0).Children(func() {
					runtimeLogo(c, it.Runtime, 13)
					ui.Text(c, it.ShortName).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine()
					ui.Text(c, win).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(wpct))).FontSize(11.5).FontWeight(620).
						FontFeatures("tnum").TextColor(hudHealthColor(p, wpct)).SingleLine()
				})
				continue
			}
			ui.Row(c).AlignItems(ui.Center).Gap(5).Shrink(0).Children(func() {
				runtimeLogo(c, it.Runtime, 13)
				animatedFuelBar(c, "hdr-fuel-"+it.Runtime, 22, 4, float32(pct), 0, barCol, trackCol)
				ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(pct))).FontSize(11).FontWeight(560).
					FontFeatures("tnum").TextColor(pctCol).SingleLine()
			})
		}
		ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
	}).OnClick(func() {
		s.quotaPopOpen = !s.quotaPopOpen
	})

	ui.PopoverBase(c.Key("header-quota-pop"), btn, &s.quotaPopOpen, func(panel ui.Element) {
		panel.AttachTo(btn, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
		panel.Width(348).Radius(14).Background(p.PanelOpaque).Border(1, p.Border).
			Shadow(0, 14, 34, 0, p.Shadow).Clip().TextColor(p.Text).Transition(motion.Popup())
		now := c.Now()
		panel.Children(func() {
			ui.Column(c).FillWidth().Padding(14, 14, 10, 14).Gap(10).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
					ui.Row(c).AlignItems(ui.Center).Gap(6).Grow(1).Children(func() {
						ui.Icon(c, lucide.Gauge()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
						ui.Text(c, s.tr("Quota snapshot")).FontSize(13).FontWeight(640).TextColor(p.Text).SingleLine()
					})
					refBtn := ui.ButtonBase(c.Key("hdr-quota-refresh")).Label(s.tr("Refresh quota")).
						Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
					if refBtn.Hovered() {
						refBtn.Background(p.SurfaceHover)
					}
					refBtn.Children(func() {
						ui.Icon(c, lucide.RefreshCw()).FontSize(11).TextColor(p.IconMuted).Shrink(0)
						ui.Text(c, s.tr("Refresh quota")).FontSize(11).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() { s.probeForce() })
				})

				seenRT := make(map[string]bool, len(items))
				for i, it := range items {
					item := it
					seenRT[item.Runtime] = true
					if i > 0 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					}
					ui.Column(c).FillWidth().Gap(7).Padding(2, 0).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
							agentTileBadge(c, item.Runtime, p.Dark, 20, false)
							ui.Text(c, item.Name).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()
							if item.Plan != "" {
								ui.Text(c, item.Plan).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							} else {
								ui.Spacer(c)
							}
							nebulaStatusPill(c, item.StatusText, item.StatusFg)
						})

						for bi, b := range item.Buckets {
							rem := quotaRemainingPct(b)
							barCol := hudHealthColor(p, rem)
							lbl := s.formatBucketWindowLabel(b)
							if b.Group != "" {
								lbl = s.tr(b.Group) + " · " + lbl
							}
							resetTxt := s.formatResetCountdown(b.ResetsAt, now)
							ui.Column(c).FillWidth().Gap(4).Children(func() {
								ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
									ui.Text(c, lbl).FontSize(11.5).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									if resetTxt != "" {
										ui.Text(c, resetTxt).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
									}
									ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(11.5).FontWeight(650).
										FontFeatures("tnum").TextColor(barCol).Width(34).TextAlign(ui.End).SingleLine().Shrink(0)
								})
								animatedFluidFuelBar(c, fmt.Sprintf("pop-bar-%s-%d", item.Runtime, bi), 6, float32(rem), time.Time{}, 0, barCol, trackCol)
							})
						}
						if item.Credits != "" || item.ResetCredits > 0 {
							var creditParts []string
							if item.Credits != "" {
								creditParts = append(creditParts, fmt.Sprintf("%s %s", item.Credits, s.tr("Credits")))
							}
							if item.ResetCredits > 0 {
								if s.isZH() {
									creditParts = append(creditParts, fmt.Sprintf("可用 %d 次", item.ResetCredits))
								} else {
									creditParts = append(creditParts, fmt.Sprintf("%d resets", item.ResetCredits))
								}
							}
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Padding(2, 0, 0, 0).Children(func() {
								ui.Icon(c, lucide.Coins()).FontSize(10.5).TextColor(p.Warning).Shrink(0)
								ui.Text(c, strings.Join(creditParts, " · ")).FontSize(10.5).FontFeatures("tnum").
									TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							})
						}
					})
				}

				// Show connected providers without quota buckets (e.g. AGY / custom endpoint, Spec 5.2)
				for _, rtDesc := range domain.RegisteredRuntimes() {
					if seenRT[rtDesc.ID] {
						continue
					}
					info, ok := s.probes[rtDesc.ID]
					if !ok || !info.Available {
						continue
					}
					ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Padding(2, 0).Children(func() {
						agentTileBadge(c, rtDesc.ID, p.Dark, 20, false)
						ui.Text(c, rtDesc.Name).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine()
						ui.Spacer(c)
						ui.Row(c).Height(18).Padding(0, 7).Radius(9).AlignItems(ui.Center).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, s.tr("Connected · No quota buckets")).FontSize(10).TextColor(p.TextSubtle).SingleLine()
						})
					})
				}

				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
				openDash := ui.ButtonBase(c.Key("hdr-quota-open-dashboard")).Label(s.tr("Open quota cockpit")).
					FillWidth().Height(30).Padding(0, 10).Gap(6).Radius(8).
					AlignItems(ui.Center).Justify(ui.SpaceBetween).Cursor(ui.CursorPointer).
					Background(p.Accent.Alpha(0.08)).Border(1, p.Accent.Alpha(0.20)).Transition(p.Transition)
				if openDash.Hovered() {
					openDash.Background(p.Accent.Alpha(0.14)).BorderColor(p.Accent.Alpha(0.36))
				}
				openDash.Children(func() {
					ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Icon(c, lucide.Gauge()).FontSize(13).TextColor(p.Accent).Shrink(0)
						ui.Text(c, s.tr("Open quota & usage cockpit")).FontSize(12).FontWeight(580).TextColor(p.Accent).SingleLine()
					})
					ui.Icon(c, lucide.ArrowRight()).FontSize(13).TextColor(p.Accent).Shrink(0)
				}).OnClick(func() {
					s.quotaPopOpen = false
					s.openSettings(4, "")
				})
			})
		})
	})
}

// ============================================================================
// 2. Floating Execution Track Dock (Smooth Accordion + Bottom Ribbon, Zero Blur Stack)
// ============================================================================

type latestPlanState struct {
	EntryID     string
	RunID       string
	Plan        parsedPlan
	DoneCount   int
	ActiveIdx   int
	TotalSteps  int
	ActiveLabel string
	AllDone     bool
}

func latestThreadPlan(history []domain.Entry) (latestPlanState, bool) {
	for i := len(history) - 1; i >= 0; i-- {
		e := history[i]
		if e.Kind != "plan" {
			continue
		}
		plan := parsePlanEntry(e.Text)
		if len(plan.Steps) == 0 {
			continue
		}
		done := 0
		activeIdx := -1
		firstPending := -1
		for idx, st := range plan.Steps {
			switch strings.ToLower(strings.TrimSpace(st.Status)) {
			case "completed", "done":
				done++
			case "inprogress", "in_progress", "running":
				if activeIdx < 0 {
					activeIdx = idx
				}
			default:
				if firstPending < 0 {
					firstPending = idx
				}
			}
		}
		total := len(plan.Steps)
		allDone := total > 0 && done == total
		label := ""
		if activeIdx >= 0 {
			label = strings.TrimSpace(plan.Steps[activeIdx].Step)
		} else if firstPending >= 0 {
			label = strings.TrimSpace(plan.Steps[firstPending].Step)
		} else if total > 0 {
			label = strings.TrimSpace(plan.Steps[total-1].Step)
		}
		return latestPlanState{
			EntryID:     e.ID,
			RunID:       e.RunID,
			Plan:        plan,
			DoneCount:   done,
			ActiveIdx:   activeIdx,
			TotalSteps:  total,
			ActiveLabel: label,
			AllDone:     allDone,
		}, true
	}
	return latestPlanState{}, false
}

func (s *desktop) floatingPlanCapsule(c *ui.Context, p palette, t domain.Thread, v *sessionView, activeRun domain.Run, running bool) {
	ps, ok := latestThreadPlan(v.history)
	if !ok || ps.TotalSteps == 0 {
		return
	}
	if v.planDismissedID == ps.EntryID {
		return
	}
	if !running && ps.AllDone && !v.planCapsuleOpen {
		return
	}

	pct := float32(ps.DoneCount) * 100 / float32(ps.TotalSteps)
	if !ps.AllDone && ps.ActiveIdx >= 0 {
		pct = (float32(ps.DoneCount) + 0.35) * 100 / float32(ps.TotalSteps)
	}
	accentCol := p.Accent
	if ps.AllDone {
		accentCol = p.Success
	}

	// Solid crisp elevated surface (zero backdrop blur, zero alpha bleed -> minimal GPU overdraw & maximum legibility).
	dockBg := p.PanelOpaque
	dockBorder := p.Border
	dockShadow := ui.RGBA(15, 23, 42, 0.08)
	if p.Dark {
		dockBg = p.PanelOpaque
		dockBorder = p.BorderStrong.Alpha(0.85)
		dockShadow = ui.RGBA(0, 0, 0, 0.38)
	}
	if running && !ps.AllDone {
		dockBorder = p.Accent.Alpha(0.32)
	}

	summaryText := ps.ActiveLabel
	if ps.AllDone {
		summaryText = s.tr("All steps completed")
	}
	countText := fmt.Sprintf("%d/%d", ps.DoneCount, ps.TotalSteps)

	ui.Column(c.Key("plan-track-wrap-"+t.ID)).FillWidth().Padding(0, 22, 6, 22).PassThrough().Children(func() {
		chatLanePassThrough(c, func() {
			// Unified AccordionBase gives genuinely smooth animated expand/collapse height + opacity!
			acc := ui.AccordionBase(c.Key("plan-track-acc-" + t.ID))
			dock := acc.Root.FillWidth().Radius(14).Background(dockBg).
				Border(1, dockBorder).Shadow(0, 6, 20, 0, dockShadow).Clip().
				Transition(motion.Toward(motion.Popup(), motion.Top))

			dock.Children(func() {
				sec := acc.Item(&v.planCapsuleOpen)
				prog := sec.Progress()

				// Smoothly collapsing/expanding vertical rail checklist (no duplicate header row!)
				panel := sec.Panel(func() {
					ui.Scroll(c.Key("plan-track-scroll-"+t.ID)).MaxHeight(228).FillWidth().Children(func() {
						ui.Column(c).FillWidth().Padding(8, 12, 10, 12).Gap(0).Children(func() {
							for idx, step := range ps.Plan.Steps {
								st := strings.ToLower(strings.TrimSpace(step.Status))
								isDone := st == "completed" || st == "done"
								isActive := st == "inprogress" || st == "in_progress" || st == "running"
								isLast := idx == len(ps.Plan.Steps)-1
								isFirst := idx == 0

								rowBg := ui.Transparent
								if isActive {
									rowBg = p.AccentSurface.Alpha(0.55)
								}
								ui.Row(c.Key(fmt.Sprintf("track-step-%d", idx))).FillWidth().Height(32).Padding(0, 8).
									Radius(8).AlignItems(ui.Center).Gap(10).Background(rowBg).Children(func() {
									// Connected vertical rail + node indicator (Akivili signature rail)
									nodeBox := ui.Box(c).Size(18, 32).Shrink(0)
									nodeBox.Draw(func(pt *ui.Painter, r ui.Rect) {
										cx, cy := r.X+r.W/2, r.Y+r.H/2
										railCol := p.BorderStrong.Alpha(0.55)
										if isDone {
											railCol = p.Success.Alpha(0.45)
										} else if isActive {
											railCol = p.Accent.Alpha(0.45)
										}
										if !isFirst {
											pt.Fill(ui.Rect{X: cx - 0.75, Y: r.Y, W: 1.5, H: r.H/2 - 6}, railCol, 0)
										}
										if !isLast {
											nextCol := p.BorderStrong.Alpha(0.45)
											if isDone {
												nextCol = p.Success.Alpha(0.45)
											}
											pt.Fill(ui.Rect{X: cx - 0.75, Y: cy + 6, W: 1.5, H: r.H/2 - 6}, nextCol, 0)
										}
										var outer, inner ui.Path
										switch {
										case isDone:
											pt.FillPath(outer.Circle(cx, cy, 5.5), p.Success)
											pt.FillPath(inner.Circle(cx, cy, 2.0), p.SurfaceRaised)
										case isActive:
											pt.FillPath(outer.Circle(cx, cy, 7.5), p.Accent.Alpha(0.20))
											pt.FillPath(inner.Circle(cx, cy, 4.2), p.Accent)
										default:
											pt.StrokePath(outer.Circle(cx, cy, 4.5), 1.4, p.BorderStrong)
										}
									})

									textCol := p.TextMuted
									weight := 450
									if isActive {
										textCol = p.Text
										weight = 600
									} else if isDone {
										textCol = p.Text.Mix(p.TextMuted, 0.25)
										weight = 480
									}
									ui.Text(c, strings.TrimSpace(step.Step)).FontSize(12.5).FontWeight(weight).
										TextColor(textCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)

									switch {
									case isDone:
										ui.Text(c, s.tr("Completed")).FontSize(11).TextColor(p.Success).SingleLine().Shrink(0)
									case isActive:
										ui.Row(c).Height(19).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
											Background(p.AccentSurface).Children(func() {
											ui.Text(c, s.tr("In progress")).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
										})
									default:
										ui.Text(c, s.tr("Not started")).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
									}
								})
							}
						})
					})
				})
				panel.Transition(motion.Collapse())

				// Trigger strip + embedded animated hairline progress ribbon along bottom edge
				tr := sec.Trigger.Label(s.tr("Execution track") + " " + countText).
					FillWidth().Column().AlignItems(ui.Stretch).Cursor(ui.CursorPointer).Transition(p.Transition)
				if tr.Hovered() {
					tr.Background(p.SurfaceHover.Alpha(0.45))
				}
				tr.Children(func() {
					ui.Row(c).FillWidth().Height(36).Padding(0, 12, 0, 12).Gap(9).AlignItems(ui.Center).Children(func() {
						orbitalStatusNode(c, "plan-orbit-"+t.ID, 18, running && !ps.AllDone, ps.AllDone, modelBrandSlug(t.Runtime, s.effectiveThreadModel(t)), p.Dark, p.Accent, p.Success, p.TextSubtle)
						ui.Row(c).Height(20).Padding(0, 7).Radius(6).AlignItems(ui.Center).Shrink(0).
							Background(accentCol.Alpha(0.12)).Children(func() {
							ui.Text(c, s.tr("Plan track")+" "+countText).FontSize(11).FontWeight(600).
								FontFeatures("tnum").TextColor(accentCol).SingleLine()
						})
						ui.Text(c, summaryText).FontSize(12.5).FontWeight(560).TextColor(p.Text).
							SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						if v.planCapsuleOpen {
							ui.Row(c).Height(18).Padding(0, 5).Radius(4).AlignItems(ui.Center).Shrink(0).
								Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
								ui.Text(c, "Esc").Font("monospace").FontSize(9.5).TextColor(p.TextSubtle).SingleLine()
							})
						}
						ui.Icon(c, lucide.ChevronUp()).FontSize(13).TextColor(p.IconMuted).Shrink(0).Rotate(180 * prog)
					})
					// Razor-thin animated progress ribbon integrated into bottom edge (SendGrad in Nebula)
					ribbon := ui.Box(c.Key("plan-ribbon-"+t.ID)).FillWidth().Height(2.5)
					shownPct := ribbon.AnimateTo("ribbon-pct", pct, hudRibbonAnim)
					ribbon.Draw(func(pt *ui.Painter, r ui.Rect) {
						pt.Fill(r, p.BorderSubtle.Alpha(0.75), 0)
						w := r.W * (shownPct / 100)
						if w > 0.5 {
							fillR := ui.Rect{X: r.X, Y: r.Y, W: w, H: r.H}
							if p.Nebula && !ps.AllDone {
								pt.FillGradient(fillR, ui.LinearGradient{
									Angle: 90,
									Stops: []ui.GradientStop{
										{Color: p.SendGrad[0], At: 0},
										{Color: p.SendGrad[1], At: 1},
									},
								}, 0)
							} else {
								pt.Fill(fillR, accentCol, 0)
							}
						}
					})
				})
			})
		})
	})
}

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
	OverallSpeed     float64
	Running          bool
	HasData          bool
}

func (s *desktop) computeSessionStats(t domain.Thread, v *sessionView, activeRun domain.Run, running bool, now time.Time) liveSessionStats {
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
			if st.TurnDuration <= 0 && m.DurationMs > 0 {
				st.TurnDuration = time.Duration(m.DurationMs) * time.Millisecond
			}
		}
	}

	if st.ContextWindow <= 0 {
		if model := s.contextWindowModel(t); model.ContextWindow != nil {
			st.ContextWindow = model.ContextWindow.Usable(t.ContextWindow)
		} else {
			st.ContextWindow = domain.InferModelContextWindow(t.Runtime, s.effectiveThreadModel(t))
		}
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
	clamped := float32(math.Max(0, math.Min(100, pct)))
	el := ui.Box(c.Key(key)).Size(size, size).Shrink(0)
	shown := el.AnimateTo("ctx-pct", clamped, hudBarAnim)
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
	btn.Children(func() {
		contextRingGauge(c, "ctx-ring-"+t.ID, 14, 1.8, st.ContextPercent, fg, trackCol)
		ui.Text(c, pctText).Font("monospace").FontFeatures("tnum").
			FontSize(11.5).FontWeight(550).TextColor(txtCol).SingleLine()
	}).OnClick(func() {
		s.contextPopOpen = !s.contextPopOpen
		if s.contextPopOpen {
			s.contextWindowOptionsOpen = false
			s.statsPopOpen = false
			s.modelPopOpen = false
			s.effortPopOpen = false
		}
	})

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

	ui.PopoverBase(c.Key("composer-ctx-pop-"+t.ID), btn, &s.contextPopOpen, func(panel ui.Element) {
		panel.AttachTo(btn, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 8, 0).AttachedOrigin()
		panel.Width(316).Radius(14).Background(p.PanelOpaque).Border(1, p.Border).
			Shadow(0, 14, 34, 0, p.Shadow).Clip().TextColor(p.Text).
			Transition(motion.Toward(motion.Popup(), motion.Top))

		panel.Children(func() {
			ui.Column(c).FillWidth().Padding(14, 15, 13, 15).Gap(10).Children(func() {
				// Header
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Children(func() {
					contextRingGauge(c, "ctx-pop-ring-"+t.ID, 16, 2.0, st.ContextPercent, fg, trackCol)
					ui.Text(c, s.tr("Context window")).FontSize(13.5).FontWeight(650).TextColor(p.Text).Grow(1)
					badgeText := "0%"
					badgeCol := p.TextSubtle
					badgeBg := p.Surface
					if st.ContextLegacy {
						badgeText = "—"
					} else if st.ContextTokens > 0 {
						badgeText = fmt.Sprintf("%.1f%%", st.ContextPercent)
						badgeCol = fg
						badgeBg = fg.Alpha(0.12)
					}
					ui.Row(c).Height(20).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(badgeBg).Children(func() {
						ui.Text(c, badgeText).Font("monospace").FontFeatures("tnum").
							FontSize(11).FontWeight(620).TextColor(badgeCol).SingleLine()
					})
				})

				// Main gauge card
				ui.Column(c).FillWidth().Padding(11, 12).Gap(8).Radius(10).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Baseline).Gap(6).Children(func() {
						usedStr := "0"
						if st.ContextLegacy {
							usedStr = "—"
						} else if st.ContextTokens > 0 {
							usedStr = formatCompactContext(st.ContextTokens)
						}
						ui.Text(c, usedStr).Font("monospace").FontFeatures("tnum").
							FontSize(18).FontWeight(680).TextColor(p.Text).SingleLine()
						ui.Text(c, "/ "+formatCompactContext(st.ContextWindow)+" tokens").Font("monospace").FontFeatures("tnum").
							FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
						ui.Spacer(c)
						if !st.ContextLegacy {
							rem := max(st.ContextWindow-st.ContextTokens, 0)
							ui.Text(c, s.tr("Remaining")+" "+formatCompactContext(rem)).Font("monospace").FontFeatures("tnum").
								FontSize(11).TextColor(p.TextMuted).SingleLine()
						}
					})

					// Smooth horizontal fill bar (SendGrad + 2px Warning auto-compact tick at 88%, Spec 5.4)
					barTrack := p.BorderStrong.Alpha(0.32)
					if p.Dark {
						barTrack = p.BorderStrong.Alpha(0.55)
					}
					barBox := ui.Box(c.Key("ctx-pop-bar-"+t.ID)).FillWidth().Height(6.5)
					animPct := barBox.AnimateTo("ctx-bar", float32(st.ContextPercent), hudBarAnim)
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

				s.modelContextWindowRow(c, p, t, st)

				kv := func(label, val string) {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Text(c, label).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
						ui.Spacer(c)
						ui.Text(c, val).Font("monospace").FontFeatures("tnum").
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
		})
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

func (s *desktop) modelContextWindowRow(c *ui.Context, p palette, t domain.Thread, st liveSessionStats) {
	model := s.contextWindowModel(t)
	var choices []int64
	if model.ContextWindow != nil {
		choices = model.ContextWindow.Choices()
	}
	canChange := len(choices) > 0 && !st.Running && t.Role != "reviewer" && (s.connected || s.writes == nil)
	ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
		ui.Text(c, s.tr("Model limit")).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
		ui.Spacer(c)
		value := formatCompactContext(st.ContextWindow)
		if !canChange {
			ui.Text(c, value).Font("monospace").FontFeatures("tnum").
				FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
			return
		}
		button := ui.ButtonBase(c.Key("context-window-choices-"+t.ID)).
			Label(s.tr("Model limit")+" "+value).Expanded(s.contextWindowOptionsOpen).
			Height(24).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
		if button.Hovered() || s.contextWindowOptionsOpen {
			button.Background(p.SurfaceHover)
		}
		button.Children(func() {
			ui.Text(c, value).Font("monospace").FontFeatures("tnum").
				FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
			icon := lucide.ChevronDown()
			if s.contextWindowOptionsOpen {
				icon = lucide.ChevronUp()
			}
			ui.Icon(c, icon).FontSize(11.5).TextColor(p.IconMuted)
		}).OnClick(func() { s.contextWindowOptionsOpen = !s.contextWindowOptionsOpen })
	})
	if !canChange || !s.contextWindowOptionsOpen {
		return
	}

	current := model.ContextWindow.Default
	if t.ContextWindow > 0 {
		current = min(t.ContextWindow, model.ContextWindow.Max)
	}
	ui.Row(c).FillWidth().Gap(4).Padding(3).Radius(6).Background(p.Surface).
		Children(func() {
			for _, size := range choices {
				label := formatCompactContext(size)
				selected := size == current
				option := ui.ButtonBase(c.Key("context-window-"+label)).Label(label).Selected(selected).
					Grow(1).Height(24).Padding(0, 6).Center().
					Radius(4).Cursor(ui.CursorPointer)
				fg := p.TextMuted
				if selected {
					option.Background(p.Accent.Alpha(0.13))
					fg = p.Accent
				} else if option.Hovered() {
					option.Background(p.SurfaceHover)
					fg = p.Text
				}
				option.Children(func() {
					ui.Text(c, label).Font("monospace").FontFeatures("tnum").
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
}

func (s *desktop) composerStatsBar(c *ui.Context, p palette, t domain.Thread, st liveSessionStats, activeRun domain.Run, running bool) {
	if !st.HasData {
		return
	}

	zh := s.isZH()
	sessionHitPct, hasSessionCache := domain.CacheHitRateKnown(st.InputTokens, st.CacheReadTokens, st.CacheWriteTokens, st.CacheKnown)
	var leftSummary, rightSummary string
	if running {
		durTxt := formatWorkDuration(st.TurnDuration, zh, true)
		if zh {
			if st.Steps > 0 {
				leftSummary = fmt.Sprintf("第 %d 轮 · %d 步 · %s", max(st.Turns, 1), st.Steps, durTxt)
			} else {
				leftSummary = fmt.Sprintf("第 %d 轮 · %s", max(st.Turns, 1), durTxt)
			}
		} else {
			if st.Steps > 0 {
				leftSummary = fmt.Sprintf("Turn %d · %d steps · %s", max(st.Turns, 1), st.Steps, durTxt)
			} else {
				leftSummary = fmt.Sprintf("Turn %d · %s", max(st.Turns, 1), durTxt)
			}
		}
	} else {
		if zh {
			if st.OverallSpeed > 0 {
				leftSummary = fmt.Sprintf("%d 轮 · %d 步 · %.0f tok/s", max(st.Turns, 1), st.Steps, math.Round(st.OverallSpeed))
			} else if st.TotalDuration > 0 {
				leftSummary = fmt.Sprintf("%d 轮 · %d 步 · %s", max(st.Turns, 1), st.Steps, formatWorkDuration(st.TotalDuration, true, false))
			} else {
				leftSummary = fmt.Sprintf("%d 轮 · %d 步", max(st.Turns, 1), st.Steps)
			}
		} else {
			if st.OverallSpeed > 0 {
				leftSummary = fmt.Sprintf("%d turns · %d steps · %.0f tok/s", max(st.Turns, 1), st.Steps, math.Round(st.OverallSpeed))
			} else {
				leftSummary = fmt.Sprintf("%d turns · %d steps", max(st.Turns, 1), st.Steps)
			}
		}
	}

	if st.TotalTokens > 0 {
		rightSummary = formatTokenCount(st.TotalTokens) + " tok"
		if !hasSessionCache && st.OutputTokens > 0 && st.InputTokens > 0 {
			if zh {
				rightSummary += fmt.Sprintf(" · 输出 %s", formatTokenCount(st.OutputTokens))
			} else {
				rightSummary += fmt.Sprintf(" · %s out", formatTokenCount(st.OutputTokens))
			}
		}
	}

	bar := ui.ButtonBase(c.Key("composer-stats-"+t.ID)).Label(s.tr("Turn telemetry")).
		FillWidth().Height(31).Padding(0, 15).Gap(12).
		Justify(ui.SpaceBetween).AlignItems(ui.Center).Cursor(ui.CursorPointer).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Transition(p.Transition)
	if bar.Hovered() || s.statsPopOpen {
		bar.Background(p.SurfaceHover.Alpha(0.65))
	} else if p.Dark {
		bar.Background(p.Canvas.Alpha(0.45))
	} else {
		bar.Background(p.Surface.Alpha(0.62))
	}
	bar.Children(func() {
		ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
			state := s.threadState(t.ID)
			phase := s.threadOrbPhase(t, state)
			reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
			if running || phase == phaseApproval || phase == phaseConfirm || state == domain.Failed || state == domain.Interrupted {
				// Spec 11.8: Composer Telemetry Row 12px orb + live phase prefix
				settledStatic := !running && (state == domain.Failed || state == domain.Interrupted)
				agentOrb(c, "comp-orb-"+t.ID, t.Runtime, phase, 12, running, agentOrbOpts{
					Effort:       s.effectiveThreadEffort(t),
					Dark:         p.Dark,
					ReduceMotion: reduceMotion,
					DisableAura:  true,
					UseFixedTime: settledStatic,
					FixedTime:    2.0,
				}, ui.Element{}, 0, 0)
				dispSummary := orbAgentShortName(t.Runtime) + " · " + orbPhaseShortBadge(phase, zh) + " · " + leftSummary
				ui.Text(c, dispSummary).FontSize(11).FontWeight(520).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
			} else {
				ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, leftSummary).FontSize(11).FontWeight(500).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
			}
		})
		ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
			if rightSummary != "" {
				ui.Text(c, rightSummary).Font("monospace").FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
			}
			if hasSessionCache {
				hitTxt := fmt.Sprintf("%s %.1f%%", s.tr("Hit"), sessionHitPct)
				if !zh {
					hitTxt = fmt.Sprintf("%.1f%% hit", sessionHitPct)
				}
				if sessionHitPct >= 50 {
					ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
						Background(p.SuccessSurface.Alpha(0.82)).Children(func() {
						ui.Text(c, hitTxt).Font("monospace").FontSize(10.5).FontWeight(580).FontFeatures("tnum").TextColor(p.Success).SingleLine()
					})
				} else {
					if rightSummary != "" {
						ui.Text(c, "·").Font("monospace").FontSize(11).TextColor(p.TextSubtle).SingleLine()
					}
					ui.Text(c, hitTxt).Font("monospace").FontSize(11).FontWeight(560).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
				}
			}
			ui.Icon(c, lucide.ChevronUp()).FontSize(11).TextColor(p.IconMuted).Shrink(0)
		})
	}).OnClick(func() {
		s.statsPopOpen = !s.statsPopOpen
		if s.statsPopOpen {
			s.contextPopOpen = false
		}
	})

	ui.PopoverBase(c.Key("composer-stats-pop-"+t.ID), bar, &s.statsPopOpen, func(panel ui.Element) {
		panel.AttachTo(bar, ui.AnchorTop, ui.AnchorBottom).Margin(0, 0, 8, 0).AttachedOrigin()
		panel.Width(360).Radius(14).Background(p.PanelOpaque).Border(1, p.Border).
			Shadow(0, 14, 34, 0, p.Shadow).Clip().TextColor(p.Text).
			Transition(motion.Toward(motion.Popup(), motion.Top))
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
					ui.Icon(c, lucide.Activity()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
					ui.Text(c, s.tr("Turn telemetry")).FontSize(13.5).FontWeight(650).TextColor(p.Text).Grow(1)
					meta := fmt.Sprintf("%d turns · %d steps", max(st.Turns, 1), st.Steps)
					if zh {
						meta = fmt.Sprintf("%d 轮 · %d 步 · %d 条", max(st.Turns, 1), st.Steps, st.Records)
					}
					ui.Text(c, meta).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
				})

				// 3-column mini telemetry KPI tiles (Akivili cockpit grid)
				ui.Row(c).FillWidth().Gap(7).Children(func() {
					tile := func(val, lbl string, col ui.Color) {
						ui.Column(c).Grow(1).Basis(0).Padding(8, 8).Gap(2).Radius(9).
							Background(p.Surface).Border(1, p.BorderSubtle).AlignItems(ui.Center).Children(func() {
							ui.Text(c, val).FontSize(14).FontWeight(650).FontFeatures("tnum").TextColor(col).SingleLine()
							ui.Text(c, lbl).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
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
					tile(tokVal, s.tr("Total tokens"), p.Text)
					tile(spdVal, s.tr("Avg speed"), p.Accent)
					tile(fmt.Sprint(st.ToolCalls), s.tr("Tool calls"), p.Info)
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
						ui.Column(c).FillWidth().Gap(6).Children(func() {
							distBar := ui.Box(c.Key("stats-dist-"+t.ID)).FillWidth().Height(6.5)
							animRead := distBar.AnimateTo("cr-pct", readPct, hudBarAnim)
							animWrite := distBar.AnimateTo("cw-pct", writePct, hudBarAnim)
							animIn := distBar.AnimateTo("in-pct", inPct, hudBarAnim)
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
								ui.Text(c, rwTxt).Font("monospace").FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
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
						distBar := ui.Box(c.Key("stats-dist-"+t.ID)).FillWidth().Height(6)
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
			})
		})
	})
}

// ============================================================================
// 4. Sidebar Live Execution Card (Paint-Only 24 FPS Rail, Zero Layout Churn)
// ============================================================================

func (s *desktop) sidebarRunningCard(c *ui.Context, p palette, t domain.Thread, now time.Time) {
	selected := !s.composingNew && t.ID == s.selected
	proj := s.projectFor(t.ProjectID)
	relTime := s.formatRelativeTime(now, s.threadActivityTime(t.ID))
	rawBranch := strings.TrimSpace(t.Branch)
	if rawBranch == "" {
		rawBranch = strings.TrimSpace(proj.Branch)
	}
	reduceMotion := c.Preferences().ReduceMotion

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
		if ps, ok := latestThreadPlan(sv.history); ok && ps.TotalSteps > 0 {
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
			agentOrb(c, "sb-run-orb-"+t.ID, t.Runtime, sbPhase, 20, true, agentOrbOpts{
				Effort:       sbEffort,
				Dark:         p.Dark,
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
			track := ui.Box(c.Key("run-track-"+t.ID)).Width(46).Height(3.5).Shrink(0)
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
	s.threadContextMenu(c, card, t, rawBranch, false)
}

// ============================================================================
// 5. Settings → Usage & Stats: Horizontal Quota Deck + Reset Schedule + Telemetry Bento
// ============================================================================

func animatedFluidFuelBar(c *ui.Context, key string, height, pct float32, enterAt time.Time, delay time.Duration, fillCol, trackCol ui.Color) ui.Element {
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	el := ui.Box(c.Key(key)).FillWidth().Height(height)
	shown := el.AnimateTo("bar", pct, hudBarAnim)
	reduceMotion := c.Preferences().ReduceMotion
	const enterDur = 360 * time.Millisecond
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		val := shown
		if !reduceMotion && !enterAt.IsZero() {
			elapsed := pt.Now().Sub(enterAt) - delay
			if elapsed < enterDur {
				t := float64(0)
				if elapsed > 0 {
					t = float64(elapsed) / float64(enterDur)
				}
				inv := 1.0 - t
				eased := 1.0 - inv*inv*inv
				val = shown * float32(eased)
				pt.AnimationFrameRate(60)
			}
		}
		rad := r.H / 2
		pt.Fill(r, trackCol, rad)
		if val > 0.2 {
			w := max(r.H, r.W*(val/100))
			pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: min(r.W, w), H: r.H}, fillCol, rad)
		}
	})
	return el
}

func agentBrandHue(p palette, rt string) ui.Color {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "codex":
		return ui.Hex("#10B981")
	case "claude":
		return ui.Hex("#EA580C")
	case "agy":
		return p.Accent
	default:
		return p.TextMuted
	}
}

func (s *desktop) settingsQuotaDashboard(c *ui.Context, p palette, narrow bool) {
	items := s.collectQuotaOverviews(p)
	now := c.Now()
	if !s.quotaCockpitOpen {
		s.quotaCockpitOpen = true
		s.quotaCockpitEntered = now
	}

	hasQuotaRT := make(map[string]bool, len(items))
	for _, it := range items {
		hasQuotaRT[it.Runtime] = true
	}

	// Collect available/logged-in providers that don't report first-party quota buckets
	// (e.g. Claude Code via a custom proxy/API endpoint) so all installed agents remain visible.
	type connectedNoQuota struct {
		rt       string
		endpoint string
		plan     string
		note     string
		models   int
	}
	var customProviders []connectedNoQuota
	for _, rtDesc := range domain.RegisteredRuntimes() {
		rt := rtDesc.ID
		if hasQuotaRT[rt] {
			continue
		}
		info, ok := s.probes[rt]
		if !ok || !info.Available {
			continue
		}
		ep := ""
		plan := ""
		if info.Account != nil {
			ep = strings.TrimSpace(info.Account.Endpoint)
			plan = strings.TrimSpace(info.Account.Plan)
			if plan == "" {
				plan = s.authMethodDisplay(rt, info.Account.AuthMethod)
			}
		}
		note := ""
		if info.Quota != nil {
			note = info.Quota.Note
		}
		if note == "" && rt == "codex" && info.Account != nil && info.Account.LoggedIn && info.Account.AuthMethod == "chatgpt" {
			note = "No live quota reported yet."
		}
		customProviders = append(customProviders, connectedNoQuota{
			rt:       rt,
			endpoint: ep,
			plan:     plan,
			note:     note,
			models:   len(info.Models),
		})
	}

	if len(items) == 0 && len(customProviders) == 0 {
		ui.Row(c).FillWidth().Padding(16, 18).Gap(12).Radius(14).AlignItems(ui.Center).
			Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
			ui.Icon(c, lucide.Gauge()).FontSize(18).TextColor(p.IconMuted).Shrink(0)
			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Text(c, s.tr("Quota overview")).FontSize(13.5).FontWeight(600).TextColor(p.Text)
				ui.Text(c, s.tr("No live quota reported yet.")).FontSize(12).TextColor(p.TextMuted)
			})
			lobeBtn(c, p, "usage-refresh-quota", s.tr("Refresh quota"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    lucide.RefreshCw(),
			}).OnClick(func() {
				s.probeForce()
				s.loadUsageStats()
			})
		})
		return
	}

	if p.Nebula {
		// Spec 5.10, 36-settings-usage-cockpit: side-by-side 270° dual-dial (96px, stroke 7) provider cockpit cards!
		trackCol := p.SurfaceHover
		if p.Dark {
			trackCol = p.BorderStrong.Alpha(0.45)
		}
		deckRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Stretch)
		if narrow {
			deckRow.Column()
		}
		deckRow.Children(func() {
			for idx, it := range items {
				item := it
				stagger := time.Duration(idx) * 45 * time.Millisecond
				card := ui.Column(c.Key("quota-cockpit-card-"+item.Runtime)).Padding(14, 16).Gap(12).Radius(14).
					Background(p.Surface).Border(1, p.Border)
				if !narrow {
					card.Grow(1).Basis(0).MinWidth(0)
				} else {
					card.FillWidth()
				}
				if card.Hovered() {
					s.hoveredQuotaRT = item.Runtime
					card.BorderColor(p.Accent.Alpha(0.55))
				}
				card.Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
						agentTileBadge(c, item.Runtime, p.Dark, 22, false)
						ui.Text(c, item.Name).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
						sub := item.Plan
						if sub == "" {
							sub = item.Email
						}
						if sub != "" {
							ui.Text(c, sub).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						} else {
							ui.Spacer(c)
						}
						nebulaStatusPill(c, item.StatusText, item.StatusFg)
					})

					// Up to 2 primary 270° 96px dials (5h + Weekly / primary buckets)
					shownBuckets := item.Buckets
					if len(shownBuckets) > 2 {
						shownBuckets = shownBuckets[:2]
					}
					ui.Row(c).FillWidth().Justify(ui.SpaceEvenly).AlignItems(ui.Center).Gap(10).Padding(4, 0).Children(func() {
						for bi, b := range shownBuckets {
							rem := quotaRemainingPct(b)
							dialCol := hudHealthColor(p, rem)
							winLbl := s.formatBucketWindowLabel(b)
							resetStr := s.formatResetCountdown(b.ResetsAt, now)
							if bi > 0 {
								if ms := s.formatResetMilestone(b.ResetsAt, now); ms != "" {
									resetStr = ms
								}
							}
							ui.Column(c).AlignItems(ui.Center).Gap(8).Children(func() {
								cockpitArcGauge(c, fmt.Sprintf("neb-dial-%s-%d", item.Runtime, bi), 96, 7, float32(rem), s.quotaCockpitEntered, stagger+time.Duration(bi)*40*time.Millisecond, dialCol, trackCol, func() {
									ui.Column(c).AlignItems(ui.Center).Gap(1).Children(func() {
										ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(19).FontWeight(700).
											FontFeatures("tnum").TextColor(p.Text).SingleLine()
										ui.Text(c, winLbl).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									})
								})
								if resetStr != "" {
									ui.Text(c, resetStr).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(140)
								}
							})
						}
					})
				})
			}

			for _, cp := range customProviders {
				prov := cp
				card := ui.Column(c.Key("quota-custom-"+prov.rt)).Padding(14, 16).Gap(10).Radius(14).
					Background(p.Surface).Border(1, p.Border)
				if !narrow {
					card.Grow(1).Basis(0).MinWidth(0)
				} else {
					card.FillWidth()
				}
				card.Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
						agentTileBadge(c, prov.rt, p.Dark, 22, false)
						ui.Text(c, runtimeName(prov.rt)).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
						ui.Row(c).Height(18).Padding(0, 7).Radius(9).AlignItems(ui.Center).Background(p.SurfaceHover).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, s.tr("Connected · No quota buckets")).FontSize(10).TextColor(p.TextSubtle).SingleLine()
						})
					})
					ui.Column(c).FillWidth().Grow(1).Center().Gap(8).Padding(12, 8).Children(func() {
						meta := prov.plan
						if prov.endpoint != "" {
							meta = s.tr("Custom endpoint") + " · " + prov.endpoint
						} else if meta == "" {
							meta = s.tr("Connected without quota")
						}
						ui.Text(c, meta).FontSize(11.5).LineHeight(1.5).TextColor(p.TextMuted).TextAlign(ui.Center)
						cfgBtn := ui.ButtonBase(c.Key("quota-cfg-"+prov.rt)).Label(s.tr("Configure") + " " + runtimeName(prov.rt)).
							Height(26).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).
							Background(p.SurfaceRaised).Border(1, p.Border).Transition(p.Transition)
						if cfgBtn.Hovered() {
							cfgBtn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
						}
						cfgBtn.Children(func() {
							ui.Icon(c, lucide.SlidersHorizontal()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
							ui.Text(c, s.tr("Configure")).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.openSettings(1, prov.rt)
						})
					})
				})
			}
		})
	} else {
		ui.Column(c).FillWidth().Gap(10).Children(func() {
			for idx, item := range items {
				s.quotaHorizontalDeckCard(c, p, item, idx, now, narrow)
			}

			// Compact connected-without-quota strip (e.g. Claude Code via custom API endpoint)
			for _, cp := range customProviders {
				prov := cp
				row := ui.Row(c.Key("quota-custom-"+prov.rt)).FillWidth().Padding(10, 14).Gap(10).Radius(12).
					AlignItems(ui.Center).Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Transition(p.Transition)
				if narrow {
					row.Wrap()
				}
				row.Children(func() {
					runtimeLogo(c, prov.rt, 16)
					ui.Text(c, runtimeName(prov.rt)).FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine()
					ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(p.SuccessSurface).Children(func() {
						ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Success)
						ui.Text(c, s.tr("Ready")).FontSize(10.5).FontWeight(580).TextColor(p.Success).SingleLine()
					})
					meta := prov.plan
					if prov.endpoint != "" {
						meta = s.tr("Custom endpoint") + " · " + prov.endpoint
					} else if meta == "" {
						meta = s.tr("Connected without quota")
					}
					if prov.note != "" {
						meta += " · " + s.tr(prov.note)
					}
					ui.Text(c, meta).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					if prov.models > 0 {
						ui.Text(c, fmt.Sprintf("%d %s", prov.models, s.tr("models available"))).
							FontSize(11).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
					}
					cfgLink := ui.ButtonBase(c.Key("quota-cfg-"+prov.rt)).Label(s.tr("Configure") + " " + runtimeName(prov.rt)).
						Height(24).Padding(0, 8).Gap(3).Radius(7).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition)
					if cfgLink.Hovered() {
						cfgLink.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					cfgLink.Children(func() {
						ui.Text(c, s.tr("Configure")).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						ui.Icon(c, lucide.ChevronRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					}).OnClick(func() {
						s.openSettings(1, prov.rt)
					})
				})
			}
		})
	}

	hasResets := false
	for _, it := range items {
		for _, b := range it.Buckets {
			if b.ResetsAt > now.Unix() {
				hasResets = true
				break
			}
		}
	}
	if hasResets {
		s.settingsResetSchedule(c, p, items, now, narrow)
	}
}

func (s *desktop) quotaHorizontalDeckCard(c *ui.Context, p palette, item providerQuotaOverview, idx int, now time.Time, narrow bool) {
	activeTarget := s.hoveredQuotaRT
	if activeTarget == "" {
		activeTarget = s.usagePinnedQuotaRT
	}
	highlighted := activeTarget != "" && activeTarget == item.Runtime
	borderCol := p.Border
	if highlighted {
		borderCol = p.Accent.Alpha(0.75)
	}
	cardShadow := ui.RGBA(15, 23, 42, 0.04)
	if p.Dark {
		cardShadow = ui.RGBA(0, 0, 0, 0.24)
	}

	cardAnim := motion.Smooth(260 * time.Millisecond)
	cardAnim.Delay = time.Duration(idx) * 40 * time.Millisecond
	cardTr := ui.ElementTransition{
		Animation: &cardAnim,
		Colors:    true,
		Enter:     &ui.Motion{Scale: 0.985, Y: 6},
	}

	card := ui.Row(c.Key("quota-card-"+item.Runtime)).FillWidth().Padding(14, 16).Gap(16).Radius(14).
		AlignItems(ui.Center).Background(p.SurfaceRaised).Border(1, borderCol).
		Shadow(0, 2, 10, 0, cardShadow).Transition(cardTr)
	if narrow {
		card.Column().AlignItems(ui.Stretch).Gap(12)
	}
	if card.Hovered() {
		s.hoveredQuotaRT = item.Runtime
	}

	gaugeCol := hudHealthColor(p, item.MinRem)
	trackCol := p.BorderSubtle
	if p.Dark {
		trackCol = p.BorderStrong.Alpha(0.55)
	}
	stagger := time.Duration(idx) * 45 * time.Millisecond

	card.Children(func() {
		// Left Wing: Compact 270° Cockpit Mini-Arc + Provider Identity + Plan + Credits
		leftWing := ui.Row(c).AlignItems(ui.Center).Gap(13)
		if !narrow {
			leftWing.Width(226).Shrink(0)
		} else {
			leftWing.FillWidth()
		}
		leftWing.Children(func() {
			cockpitArcGauge(c, "quota-arc-"+item.Runtime, 62, 5.4, float32(item.MinRem), s.quotaCockpitEntered, stagger, gaugeCol, trackCol, func() {
				ui.Column(c).AlignItems(ui.Center).Margin(3, 0, 0, 0).Children(func() {
					ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(item.MinRem))).FontSize(15.5).FontWeight(700).
						FontFeatures("tnum").TextColor(p.Text).SingleLine()
				})
			})

			ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					runtimeLogo(c, item.Runtime, 15.5)
					ui.Text(c, item.Name).FontSize(14).FontWeight(650).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
				})
				ui.Row(c).AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
					ui.Row(c).Height(19).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(item.StatusBg).Children(func() {
						ui.Text(c, item.StatusText).FontSize(10).FontWeight(580).TextColor(item.StatusFg).SingleLine()
					})
					sub := item.Plan
					if sub == "" {
						sub = item.Email
					}
					if sub != "" {
						ui.Text(c, sub).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					}
				})
				if item.Credits != "" {
					ui.Row(c).AlignItems(ui.Center).Gap(4).Children(func() {
						ui.Icon(c, lucide.Coins()).FontSize(11).TextColor(p.Warning).Shrink(0)
						ui.Text(c, fmt.Sprintf("%s %s", item.Credits, s.tr("Credits"))).FontSize(11).FontWeight(560).
							FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Ellipsis("…")
					})
				} else {
					ui.Text(c, fmt.Sprintf("%s %.0f%%", s.tr("Available"), math.Round(item.MinRem))).
						FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
				}
			})
		})

		if !narrow {
			ui.Box(c).Width(1).Height(56).Background(p.BorderSubtle).Shrink(0)
		} else {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		}

		// Right Wing: Zero-whitespace bucket matrix (1 hero wide bar OR crisp 2-column micro-tile grid)
		ui.Column(c).Grow(1).MinWidth(0).Gap(8).Children(func() {
			if len(item.Buckets) == 1 {
				b := item.Buckets[0]
				rem := quotaRemainingPct(b)
				barCol := hudHealthColor(p, rem)
				lbl := s.formatBucketWindowLabel(b)
				if b.Group != "" {
					lbl = s.tr(b.Group) + " · " + lbl
				}
				resetCountdown := s.formatResetCountdown(b.ResetsAt, now)
				resetExact := s.formatResetMilestone(b.ResetsAt, now)

				ui.Column(c).FillWidth().Padding(10, 12).Gap(7).Radius(10).
					Background(p.Surface.Alpha(0.65)).Border(1, p.BorderSubtle).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
						ui.Text(c, lbl).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
						ui.Row(c).AlignItems(ui.Center).Gap(6).Shrink(0).Children(func() {
							ui.Text(c, s.tr("Available")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(13).FontWeight(680).
								FontFeatures("tnum").TextColor(barCol).SingleLine()
						})
					})
					animatedFluidFuelBar(c, fmt.Sprintf("deck-bar-%s-0", item.Runtime), 5.5, float32(rem), s.quotaCockpitEntered, stagger+30*time.Millisecond, barCol, trackCol)
					if resetCountdown != "" || resetExact != "" || item.ResetCredits > 0 {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
							ui.Text(c, resetCountdown).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							ui.Row(c).AlignItems(ui.Center).Gap(8).Shrink(0).Children(func() {
								if item.ResetCredits > 0 {
									rcTxt := fmt.Sprintf("%d resets", item.ResetCredits)
									if s.isZH() {
										rcTxt = fmt.Sprintf("可用 %d 次", item.ResetCredits)
									}
									ui.Row(c).Height(18).Padding(0, 6).Radius(999).AlignItems(ui.Center).
										Background(p.SuccessSurface).Children(func() {
										ui.Text(c, rcTxt).FontSize(10).FontWeight(580).FontFeatures("tnum").TextColor(p.Success).SingleLine()
									})
								}
								if resetExact != "" {
									ui.Text(c, resetExact).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
								}
							})
						})
					}
				})
				return
			}

			// 2-column compact tile grid (2x2 for AGY's 4 buckets, 1x2 for 2 buckets — super compact!)
			cols := 2
			if narrow {
				cols = 1
			}
			for start := 0; start < len(item.Buckets); start += cols {
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Stretch).Children(func() {
					for col := 0; col < cols; col++ {
						bi := start + col
						if bi >= len(item.Buckets) {
							ui.Box(c).Grow(1).Basis(0)
							continue
						}
						b := item.Buckets[bi]
						rem := quotaRemainingPct(b)
						barCol := hudHealthColor(p, rem)
						lbl := s.formatBucketWindowLabel(b)
						if b.Group != "" {
							lbl = s.tr(b.Group) + " · " + lbl
						}
						resetTxt := s.formatResetCountdown(b.ResetsAt, now)
						ui.Column(c).Grow(1).Basis(0).MinWidth(0).Padding(8, 10).Gap(5).Radius(10).
							Background(p.Surface.Alpha(0.65)).Border(1, p.BorderSubtle).Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(6).Children(func() {
								ui.Text(c, lbl).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
								ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(12).FontWeight(650).
									FontFeatures("tnum").TextColor(barCol).SingleLine().Shrink(0)
							})
							animatedFluidFuelBar(c, fmt.Sprintf("deck-bar-%s-%d", item.Runtime, bi), 4.5, float32(rem), s.quotaCockpitEntered, stagger+time.Duration(bi)*30*time.Millisecond, barCol, trackCol)
							if resetTxt != "" {
								ui.Text(c, resetTxt).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							}
						})
					}
				})
			}
		})
	})
}

func (s *desktop) formatBucketShortTag(b agent.QuotaBucket) string {
	lbl := strings.ToLower(strings.TrimSpace(b.Label))
	switch {
	case b.WindowMinutes == 300 || lbl == "5h":
		return "5h"
	case b.WindowMinutes == 10080 || lbl == "7d" || strings.Contains(lbl, "week"):
		return "7d"
	case b.WindowMinutes == 1440 || lbl == "24h" || lbl == "1d":
		return "24h"
	default:
		if strings.TrimSpace(b.Label) != "" {
			return b.Label
		}
		return "—"
	}
}

func (s *desktop) formatResetEtaShort(unixSec int64, now time.Time) string {
	txt := s.formatResetCountdown(unixSec, now)
	if s.isZH() {
		txt = strings.TrimSuffix(txt, "刷新")
	}
	return txt
}

func (s *desktop) settingsResetSchedule(c *ui.Context, p palette, items []providerQuotaOverview, now time.Time, narrow bool) {
	localNow := now.Local()
	dayStart := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, localNow.Location())
	cardShadow := ui.RGBA(15, 23, 42, 0.035)
	if p.Dark {
		cardShadow = ui.RGBA(0, 0, 0, 0.22)
	}

	type resetEvent struct {
		Runtime      string
		ProviderName string
		Bucket       agent.QuotaBucket
		Label        string
		ShortTag     string
		Remaining    float64
		ResetsAt     int64
		DayIdx       int
		ClockStr     string
		MilestoneStr string
		EtaShort     string
		Imminent     bool
		Accent       ui.Color
	}

	// Ensure pinned filter still points to an existing provider (empty = All).
	activeFilterRT := s.usagePinnedQuotaRT
	if activeFilterRT != "" {
		found := false
		for _, it := range items {
			if it.Runtime == activeFilterRT {
				found = true
				break
			}
		}
		if !found {
			activeFilterRT = ""
			s.usagePinnedQuotaRT = ""
		}
	}

	var allEvents []resetEvent
	for _, it := range items {
		for _, b := range it.Buckets {
			if b.ResetsAt <= now.Unix() {
				continue
			}
			rt := time.Unix(b.ResetsAt, 0).Local()
			rDayStart := time.Date(rt.Year(), rt.Month(), rt.Day(), 0, 0, 0, 0, rt.Location())
			dayIdx := int(math.Round(rDayStart.Sub(dayStart).Hours() / 24.0))
			if dayIdx < 0 {
				dayIdx = 0
			}
			winLbl := s.formatBucketWindowLabel(b)
			lbl := winLbl
			if g := strings.TrimSpace(b.Group); g != "" && !strings.EqualFold(g, it.Name) && !strings.EqualFold(g, it.ShortName) {
				lbl = s.tr(g) + " · " + winLbl
			}
			rem := quotaRemainingPct(b)
			allEvents = append(allEvents, resetEvent{
				Runtime:      it.Runtime,
				ProviderName: it.ShortName,
				Bucket:       b,
				Label:        lbl,
				ShortTag:     s.formatBucketShortTag(b),
				Remaining:    rem,
				ResetsAt:     b.ResetsAt,
				DayIdx:       dayIdx,
				ClockStr:     rt.Format("15:04"),
				MilestoneStr: s.formatResetMilestone(b.ResetsAt, now),
				EtaShort:     s.formatResetEtaShort(b.ResetsAt, now),
				Imminent:     time.Unix(b.ResetsAt, 0).Sub(now) <= 2*time.Hour,
				Accent:       hudHealthColor(p, rem),
			})
		}
	}
	if len(allEvents) == 0 {
		return
	}
	sort.Slice(allEvents, func(i, j int) bool {
		if allEvents[i].ResetsAt != allEvents[j].ResetsAt {
			return allEvents[i].ResetsAt < allEvents[j].ResetsAt
		}
		if allEvents[i].Runtime != allEvents[j].Runtime {
			return allEvents[i].Runtime < allEvents[j].Runtime
		}
		return allEvents[i].Label < allEvents[j].Label
	})

	// Filter by active provider tab ("" = All)
	filteredEvents := make([]resetEvent, 0, len(allEvents))
	for _, ev := range allEvents {
		if activeFilterRT != "" && ev.Runtime != activeFilterRT {
			continue
		}
		filteredEvents = append(filteredEvents, ev)
	}
	if len(filteredEvents) == 0 {
		filteredEvents = allEvents
	}

	// Group filtered events into 7 calendar days (day 0..6)
	var byDay [7][]resetEvent
	for _, ev := range filteredEvents {
		if ev.DayIdx >= 0 && ev.DayIdx < 7 {
			byDay[ev.DayIdx] = append(byDay[ev.DayIdx], ev)
		}
	}

	// Validate pinned day filter still has events under current provider filter.
	if s.usageSchedDayFilter >= 1 && s.usageSchedDayFilter <= 7 && len(byDay[s.usageSchedDayFilter-1]) == 0 {
		s.usageSchedDayFilter = 0
	}

	nextEv := filteredEvents[0]
	weekdaysZH := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
	formatDayTitle := func(d int) (wk, md string) {
		day := dayStart.AddDate(0, 0, d)
		md = day.Format("01/02")
		if d == 0 {
			if s.isZH() {
				return "今天", md
			}
			return "Today", md
		}
		if s.isZH() {
			return weekdaysZH[day.Weekday()], md
		}
		return day.Format("Mon"), md
	}

	activePillBg := ui.Hex("#18181B")
	activePillFg := ui.Hex("#FFFFFF")
	if p.Dark {
		activePillBg = ui.Hex("#F4F4F5")
		activePillFg = ui.Hex("#111318")
	}

	trackCol := p.BorderSubtle
	if p.Dark {
		trackCol = p.BorderStrong.Alpha(0.55)
	}

	ui.Column(c.Key("reset-schedule-section")).FillWidth().Gap(10).Padding(4, 0, 0, 0).Children(func() {
		// Section Header: Title + Next-reset live badge on left | Monochrome capsule provider filter on right
		hdr := ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(10)
		if narrow {
			hdr.Wrap()
		}
		hdr.Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
				ui.Text(c, s.tr("Reset schedule")).FontSize(15).FontWeight(650).TextColor(p.Text).SingleLine()
				// Soonest upcoming reset summary chip
				ui.Row(c).Height(24).Padding(0, 9).Gap(6).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					ui.Box(c).Size(5.5, 5.5).Radius(3).Background(nextEv.Accent).Shrink(0)
					runtimeLogo(c, nextEv.Runtime, 12.5)
					summary := fmt.Sprintf("%s · %s (%s)", s.tr("Next reset"), nextEv.EtaShort, nextEv.MilestoneStr)
					ui.Text(c, summary).FontSize(11).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
				})
			})

			if len(items) > 1 {
				ui.Row(c).AlignItems(ui.Center).Gap(4).Shrink(0).Children(func() {
					renderFilterPill := func(rtID, label, display string, withLogo bool) {
						active := activeFilterRT == rtID
						pill := ui.ButtonBase(c.Key("sched-filter-"+rtID)).Label(label).
							Height(26).Padding(0, 10).Gap(4.5).Radius(999).Shrink(0).
							AlignItems(ui.Center).Justify(ui.Center).Cursor(ui.CursorPointer).
							Transition(uiButtonTransition)
						fg, fw := p.TextMuted, 500
						if active {
							pill.Background(activePillBg)
							fg, fw = activePillFg, 600
						} else if pill.Hovered() {
							pill.Background(p.SurfaceHover)
							fg = p.Text
						}
						pill.Children(func() {
							if withLogo {
								runtimeLogoTinted(c, rtID, 13, fg)
							}
							ui.Text(c, display).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
						}).OnClick(func() {
							s.usagePinnedQuotaRT = rtID
							s.usageSchedDayFilter = 0
						})
					}
					renderFilterPill("", s.tr("All"), s.tr("All"), false)
					for _, it := range items {
						renderFilterPill(it.Runtime, it.Name, it.ShortName, true)
					}
				})
			}
		})

		// Main Card: 7-Day Interactive Calendar Strip + Chronological Recovery Queue
		ui.Column(c).FillWidth().Padding(14, 15, 13, 15).Gap(12).Radius(14).
			Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 1, 8, 0, cardShadow).Children(func() {
			// Part A: 7-Day Interactive Calendar Strip
			hoveredDayThisFrame := 0
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Stretch).Children(func() {
				for d := 0; d < 7; d++ {
					dayIdx := d
					dayEvs := byDay[dayIdx]
					hasEv := len(dayEvs) > 0
					isToday := dayIdx == 0
					isPinned := s.usageSchedDayFilter == dayIdx+1
					wk, md := formatDayTitle(dayIdx)

					dayCard := ui.ButtonBase(c.Key(fmt.Sprintf("sched-day-%d", dayIdx))).
						Label(wk + " " + md).
						Grow(1).Basis(0).MinWidth(0).MinHeight(86).Padding(8, 8, 8, 8).Gap(6).Radius(10).
						Column().AlignItems(ui.Stretch).Justify(ui.Start).Transition(p.Transition)
					if hasEv {
						dayCard.Cursor(ui.CursorPointer)
					}
					isHov := dayCard.Hovered()
					if isHov && hasEv {
						hoveredDayThisFrame = dayIdx + 1
					}

					switch {
					case isPinned:
						dayCard.Background(p.AccentSurface.Alpha(0.72)).Border(1.5, p.Accent.Alpha(0.62))
					case isToday:
						if isHov && hasEv {
							dayCard.Background(p.AccentSurface.Alpha(0.46)).Border(1, p.Accent.Alpha(0.50))
						} else {
							dayCard.Background(p.AccentSurface.Alpha(0.26)).Border(1, p.Accent.Alpha(0.32))
						}
					case hasEv:
						if isHov {
							dayCard.Background(p.SurfaceHover).Border(1, p.BorderStrong)
						} else {
							dayCard.Background(p.Surface.Alpha(0.82)).Border(1, p.BorderSubtle)
						}
					default:
						dayCard.Background(p.Surface.Alpha(0.35)).Border(1, p.BorderSubtle.Alpha(0.55))
					}

					dayCard.Children(func() {
						// Day header: Weekday + MM/DD
						ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(4).Children(func() {
							wkCol, wkWeight := p.TextSubtle, 500
							if isToday || isPinned {
								wkCol, wkWeight = p.Accent, 640
							} else if hasEv {
								wkCol, wkWeight = p.Text, 600
							}
							ui.Text(c, wk).FontSize(11).FontWeight(wkWeight).TextColor(wkCol).SingleLine()
							if !narrow {
								ui.Text(c, md).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
							}
						})

						if !hasEv {
							ui.Column(c).FillWidth().Grow(1).Center().Children(func() {
								ui.Text(c, "—").FontSize(11).TextColor(p.TextSubtle.Alpha(0.42)).SingleLine()
							})
						} else {
							ui.Column(c).FillWidth().Gap(4).Children(func() {
								maxChips := 3
								shown := min(len(dayEvs), maxChips)
								for i := 0; i < shown; i++ {
									ev := dayEvs[i]
									ui.Row(c).FillWidth().Height(21).Padding(0, 6).Gap(4).Radius(6).
										AlignItems(ui.Center).Justify(ui.SpaceBetween).
										Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
										ui.Row(c).AlignItems(ui.Center).Gap(4).MinWidth(0).Children(func() {
											ui.Box(c).Size(5, 5).Radius(2.5).Background(ev.Accent).Shrink(0)
											ui.Text(c, ev.ClockStr).Font("monospace").FontFeatures("tnum").
												FontSize(10).FontWeight(600).TextColor(p.Text).SingleLine()
										})
										if !narrow {
											ui.Text(c, ev.ShortTag).Font("monospace").FontSize(9.5).
												TextColor(p.TextSubtle).SingleLine().Shrink(0)
										}
									})
								}
								if len(dayEvs) > maxChips {
									ui.Text(c, fmt.Sprintf("+%d", len(dayEvs)-maxChips)).
										Font("monospace").FontSize(9.5).TextColor(p.TextSubtle).Padding(0, 2).SingleLine()
								}
							})
						}
					}).OnClick(func() {
						if !hasEv {
							return
						}
						if s.usageSchedDayFilter == dayIdx+1 {
							s.usageSchedDayFilter = 0
						} else {
							s.usageSchedDayFilter = dayIdx + 1
						}
					})
				}
			})
			s.usageSchedHoveredDay = hoveredDayThisFrame

			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

			// Part B: Chronological Upcoming Reset Agenda
			visibleEvents := filteredEvents
			if s.usageSchedDayFilter >= 1 && s.usageSchedDayFilter <= 7 {
				visibleEvents = byDay[s.usageSchedDayFilter-1]
			}

			ui.Column(c).FillWidth().Gap(3).Children(func() {
				// Subtle agenda bar when a day filter is pinned
				if s.usageSchedDayFilter >= 1 && s.usageSchedDayFilter <= 7 {
					wk, md := formatDayTitle(s.usageSchedDayFilter - 1)
					ui.Row(c).FillWidth().Padding(0, 4, 4, 4).AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
						ui.Text(c, fmt.Sprintf("%s %s · %d", wk, md, len(visibleEvents))).
							FontSize(11).FontWeight(580).FontFeatures("tnum").TextColor(p.Accent).SingleLine()
						clr := ui.ButtonBase(c.Key("sched-day-clear")).Label(s.tr("Show all")).
							Height(20).Padding(0, 7).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if clr.Hovered() {
							clr.Background(p.SurfaceHover)
						}
						clr.Children(func() {
							ui.Text(c, s.tr("Show all")).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.usageSchedDayFilter = 0
						})
					})
				}

				for i, ev := range visibleEvents {
					item := ev
					isDaySpotlight := s.usageSchedHoveredDay > 0 && item.DayIdx == s.usageSchedHoveredDay-1
					isFirst := i == 0 && s.usageSchedDayFilter == 0

					row := ui.Row(c.Key(fmt.Sprintf("sched-ev-%s-%s-%d", item.Runtime, item.Bucket.ID, i))).
						FillWidth().Padding(7, 8).Gap(10).Radius(9).AlignItems(ui.Center).Transition(p.Transition)
					if row.Hovered() {
						s.hoveredQuotaRT = item.Runtime
						row.Background(p.SurfaceHover)
					} else if isDaySpotlight {
						row.Background(p.AccentSurface.Alpha(0.45))
					} else if isFirst {
						row.Background(p.Surface.Alpha(0.55))
					}

					row.Children(func() {
						// 1. Exact local timestamp badge (generous fixed width so "今天 14:47" / "Today 14:47" never clips)
						badgeBg := p.Surface
						badgeTxt := p.TextMuted
						if isFirst || item.Imminent {
							badgeBg = p.AccentSurface.Alpha(0.75)
							badgeTxt = p.Accent
						}
						ui.Row(c).Width(106).Height(24).Padding(0, 9).Gap(6).Radius(7).AlignItems(ui.Center).Shrink(0).
							Background(badgeBg).Children(func() {
							ui.Box(c).Size(5.5, 5.5).Radius(3).Background(item.Accent).Shrink(0)
							ui.Text(c, item.MilestoneStr).Font("monospace").FontFeatures("tnum").
								FontSize(11).FontWeight(580).TextColor(badgeTxt).SingleLine()
						})

						// 2. Provider logo + full bucket name (never dropped or colliding)
						ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(7).Children(func() {
							runtimeLogo(c, item.Runtime, 15)
							ui.Text(c, item.ProviderName).FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine().Shrink(0)
							ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle).SingleLine().Shrink(0)
							ui.Text(c, item.Label).FontSize(12).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
						})

						// 3. Capacity recovery preview (aligned micro-bar rail + "32% → 100%" or "100% 已满")
						if !narrow {
							ui.Row(c).AlignItems(ui.Center).Gap(8).Shrink(0).Children(func() {
								ui.Box(c).Width(52).Height(4.5).Shrink(0).Children(func() {
									animatedFluidFuelBar(c, fmt.Sprintf("sched-rec-%s-%d", item.Runtime, i), 4.5, float32(item.Remaining), s.quotaCockpitEntered, time.Duration(i)*25*time.Millisecond, item.Accent, trackCol)
								})
								if item.Remaining < 99.5 {
									ui.Row(c).Width(84).AlignItems(ui.Center).Gap(3).Shrink(0).Children(func() {
										ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(item.Remaining))).Font("monospace").FontFeatures("tnum").
											FontSize(11.5).FontWeight(650).TextColor(item.Accent).SingleLine()
										ui.Text(c, "→ 100%").Font("monospace").FontFeatures("tnum").
											FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									})
								} else {
									ui.Row(c).Width(84).AlignItems(ui.Center).Gap(4).Shrink(0).Children(func() {
										ui.Text(c, "100%").Font("monospace").FontFeatures("tnum").
											FontSize(11.5).FontWeight(620).TextColor(p.Success).SingleLine()
										ui.Text(c, s.tr("Full")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									})
								}
							})
						}

						// 4. Right-aligned countdown
						etaCol := p.TextMuted
						etaWeight := 520
						if item.Imminent {
							etaCol = p.Accent
							etaWeight = 620
						}
						ui.Text(c, item.EtaShort).Width(98).TextAlign(ui.End).FontSize(11.5).FontWeight(etaWeight).
							FontFeatures("tnum").TextColor(etaCol).SingleLine().Shrink(0)
					})
				}
			})
		})
	})
}

// effectiveUsageStats returns daemon-aggregated full-DB stats when available, or seamlessly
// builds the identical telemetry view from the live in-memory snapshot + open sessions.
func (s *desktop) effectiveUsageStats(now time.Time) domain.UsageStats {
	if s.usageStatsLoaded {
		return s.usageStats
	}
	localNow := now.Local()
	today := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, localNow.Location())
	startDay := today.AddDate(0, 0, -13)

	var out domain.UsageStats
	out.Projects = len(s.snapshot.Projects)
	out.Threads = len(s.snapshot.Threads)
	out.Daily = make([]domain.UsageDayBucket, 14)
	dayIdx := make(map[string]int, 14)
	for i := 0; i < 14; i++ {
		d := startDay.AddDate(0, 0, i).Format("2006-01-02")
		out.Daily[i] = domain.UsageDayBucket{Date: d}
		dayIdx[d] = i
	}

	threadMap := make(map[string]domain.Thread, len(s.snapshot.Threads))
	regRTs := domain.RegisteredRuntimes()
	rtMap := make(map[string]*domain.RuntimeUsageStat, len(regRTs))
	for _, rtDesc := range regRTs {
		rtMap[rtDesc.ID] = &domain.RuntimeUsageStat{Runtime: rtDesc.ID}
	}
	projMap := make(map[string]*domain.ProjectUsageStat, len(s.snapshot.Projects))
	modelMap := make(map[string]*domain.ModelUsageStat)

	for _, th := range s.snapshot.Threads {
		threadMap[th.ID] = th
		rt := strings.ToLower(strings.TrimSpace(th.Runtime))
		if _, ok := rtMap[rt]; !ok && rt != "" {
			rtMap[rt] = &domain.RuntimeUsageStat{Runtime: rt}
		}
		if r := rtMap[rt]; r != nil {
			r.Threads++
		}
		if th.ProjectID != "" {
			ps := projMap[th.ProjectID]
			if ps == nil {
				ps = &domain.ProjectUsageStat{ProjectID: th.ProjectID}
				projMap[th.ProjectID] = ps
			}
			ps.Threads++
		}
	}

	runDay := make(map[string]string, len(s.snapshot.Runs))
	for _, r := range s.snapshot.Runs {
		ts := r.CreatedAt
		if ts.IsZero() {
			ts = r.StartedAt
		}
		dk := ""
		if !ts.IsZero() {
			dk = ts.Local().Format("2006-01-02")
		}
		runDay[r.ID] = dk
		switch r.State {
		case domain.Completed:
			out.CompletedRuns++
		case domain.Running, domain.Dispatching, domain.Cancelling:
			out.ActiveRuns++
		case domain.Failed, domain.Interrupted:
			out.FailedRuns++
		}
		if !r.StartedAt.IsZero() && !r.FinishedAt.IsZero() && r.FinishedAt.After(r.StartedAt) {
			out.TotalDuration += r.FinishedAt.Sub(r.StartedAt).Milliseconds()
		}
		if r.State != domain.Queued && r.State != domain.Cancelled {
			if idx, ok := dayIdx[dk]; ok {
				out.Daily[idx].Turns++
			}
			if th, ok := threadMap[r.ThreadID]; ok {
				rt := strings.ToLower(strings.TrimSpace(th.Runtime))
				if rs := rtMap[rt]; rs != nil {
					rs.Turns++
				}
				if ps := projMap[th.ProjectID]; ps != nil {
					ps.Turns++
				}
				if mID := strings.TrimSpace(th.Model); mID != "" {
					mk := rt + "\x00" + strings.ToLower(mID)
					ms := modelMap[mk]
					if ms == nil {
						ms = &domain.ModelUsageStat{Runtime: rt, Model: mID}
						modelMap[mk] = ms
					}
					ms.Turns++
				}
			}
		}
	}

	var speedSum float64
	var speedCount int
	var usageDurMs int64
	for tid, sv := range s.sessions {
		if sv == nil {
			continue
		}
		usageByRun := make(map[string]domain.UsageMetrics)
		var orphan []domain.UsageMetrics
		for _, e := range sv.history {
			if e.Kind != "usage" {
				continue
			}
			if m, ok := domain.ParseUsage(e.Text); ok {
				if e.RunID != "" {
					usageByRun[e.RunID] = m
				} else {
					orphan = append(orphan, m)
				}
			}
		}
		th := threadMap[tid]
		rt := strings.ToLower(strings.TrimSpace(th.Runtime))
		apply := func(runID string, m domain.UsageMetrics) {
			tot := m.TotalTokens
			if tot == 0 {
				tot = m.InputTokens + m.CacheReadTokens + m.CacheWriteTokens + m.OutputTokens
			}
			out.TotalTokens += tot
			out.InputTokens += m.InputTokens
			out.OutputTokens += m.OutputTokens
			out.CacheReadTokens += m.CacheReadTokens
			out.CacheWriteTokens += m.CacheWriteTokens
			if m.DurationMs > 0 {
				usageDurMs += m.DurationMs
			}
			if m.TokensPerSec > 0 {
				speedSum += m.TokensPerSec
				speedCount++
			}
			dk := runDay[runID]
			if dk == "" {
				dk = today.Format("2006-01-02")
			}
			if idx, ok := dayIdx[dk]; ok {
				out.Daily[idx].TotalTokens += tot
				out.Daily[idx].InputTokens += m.InputTokens
				out.Daily[idx].OutputTokens += m.OutputTokens
				out.Daily[idx].CacheReadTokens += m.CacheReadTokens
				out.Daily[idx].CacheWriteTokens += m.CacheWriteTokens
			}
			if rs := rtMap[rt]; rs != nil {
				rs.TotalTokens += tot
				rs.InputTokens += m.InputTokens
				rs.OutputTokens += m.OutputTokens
				rs.CacheReadTokens += m.CacheReadTokens
				rs.CacheWriteTokens += m.CacheWriteTokens
			}
			if ps := projMap[th.ProjectID]; ps != nil {
				ps.TotalTokens += tot
			}
			if mID := strings.TrimSpace(th.Model); mID != "" {
				mk := rt + "\x00" + strings.ToLower(mID)
				ms := modelMap[mk]
				if ms == nil {
					ms = &domain.ModelUsageStat{Runtime: rt, Model: mID}
					modelMap[mk] = ms
				}
				ms.TotalTokens += tot
				ms.InputTokens += m.InputTokens
				ms.CacheReadTokens += m.CacheReadTokens
				ms.CacheWriteTokens += m.CacheWriteTokens
				if m.TokensPerSec > 0 && ms.AvgTokPerSec == 0 {
					ms.AvgTokPerSec = m.TokensPerSec
				}
			}
		}
		for rid, m := range usageByRun {
			apply(rid, m)
		}
		for _, m := range orphan {
			apply("", m)
		}
	}
	if usageDurMs > out.TotalDuration {
		out.TotalDuration = usageDurMs
	}
	if speedCount > 0 {
		out.AvgTokPerSec = math.Round((speedSum/float64(speedCount))*10) / 10
	}

	for _, rtDesc := range domain.RegisteredRuntimes() {
		if rs := rtMap[rtDesc.ID]; rs != nil {
			out.ByRuntime = append(out.ByRuntime, *rs)
		}
	}
	for _, ms := range modelMap {
		if ms.Turns > 0 || ms.TotalTokens > 0 {
			out.ByModel = append(out.ByModel, *ms)
		}
	}
	sort.Slice(out.ByModel, func(i, j int) bool {
		if out.ByModel[i].TotalTokens != out.ByModel[j].TotalTokens {
			return out.ByModel[i].TotalTokens > out.ByModel[j].TotalTokens
		}
		return out.ByModel[i].Turns > out.ByModel[j].Turns
	})
	for _, ps := range projMap {
		out.ByProject = append(out.ByProject, *ps)
	}
	sort.Slice(out.ByProject, func(i, j int) bool {
		if out.ByProject[i].TotalTokens != out.ByProject[j].TotalTokens {
			return out.ByProject[i].TotalTokens > out.ByProject[j].TotalTokens
		}
		if out.ByProject[i].Turns != out.ByProject[j].Turns {
			return out.ByProject[i].Turns > out.ByProject[j].Turns
		}
		return out.ByProject[i].Threads > out.ByProject[j].Threads
	})
	return out
}

func (s *desktop) settingsUsageTelemetryDeck(c *ui.Context, p palette, narrow bool) {
	now := c.Now()
	stats := s.effectiveUsageStats(now)
	cardShadow := ui.RGBA(15, 23, 42, 0.035)
	if p.Dark {
		cardShadow = ui.RGBA(0, 0, 0, 0.22)
	}

	// Lookup project names for leaderboards & KPI
	projByID := make(map[string]domain.Project, len(s.snapshot.Projects))
	for _, pr := range s.snapshot.Projects {
		projByID[pr.ID] = pr
	}
	topProjName := ""
	if len(stats.ByProject) > 0 {
		if pr, ok := projByID[stats.ByProject[0].ProjectID]; ok {
			topProjName = pr.Name
		}
	}

	// 1. 4-Card KPI Bento Row (2x2 on narrow)
	renderKPI := func(key, label, value, badge, sub string, icon *ui.SVG, icCol, badgeFg, badgeBg ui.Color, extra func()) {
		ui.Column(c.Key(key)).Grow(1).Basis(0).MinWidth(0).Padding(13, 15).Gap(6).Radius(12).
			Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 1, 6, 0, cardShadow).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(6).Children(func() {
				ui.Text(c, label).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
				ui.Box(c).Size(24, 24).Radius(7).Center().Shrink(0).Background(p.Surface).Children(func() {
					ui.Icon(c, icon).FontSize(12.5).TextColor(icCol)
				})
			})
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Text(c, value).FontSize(22).FontWeight(680).FontFeatures("tnum").TextColor(p.Text).SingleLine()
				if badge != "" {
					ui.Row(c).Height(19).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(badgeBg).Children(func() {
						ui.Text(c, badge).FontSize(10).FontWeight(600).FontFeatures("tnum").TextColor(badgeFg).SingleLine()
					})
				}
			})
			if extra != nil {
				extra()
			}
			if sub != "" {
				ui.Text(c, sub).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
			}
		})
	}

	globalHitPct, hasGlobalCache := domain.CacheHitRate(stats.InputTokens, stats.CacheReadTokens, stats.CacheWriteTokens)
	tokVal := "—"
	if stats.TotalTokens > 0 {
		tokVal = formatTokenCount(stats.TotalTokens)
	}
	tokBadge := ""
	tokBadgeFg, tokBadgeBg := p.TextMuted, p.Surface
	if hasGlobalCache {
		if s.isZH() {
			tokBadge = fmt.Sprintf("命中 %.1f%%", globalHitPct)
		} else {
			tokBadge = fmt.Sprintf("%.1f%% hit", globalHitPct)
		}
		if globalHitPct >= 50 {
			tokBadgeFg, tokBadgeBg = p.Success, p.SuccessSurface
		}
	}
	tokSub := s.tr("No runs recorded yet")
	if hasGlobalCache {
		tokSub = fmt.Sprintf("%s %s · %s %s · %s %s",
			s.tr("Read"), formatTokenCount(stats.CacheReadTokens),
			s.tr("In"), formatTokenCount(stats.InputTokens),
			s.tr("Out"), formatTokenCount(stats.OutputTokens))
	} else if stats.InputTokens > 0 || stats.OutputTokens > 0 {
		tokSub = fmt.Sprintf("%s %s · %s %s", s.tr("In"), formatTokenCount(stats.InputTokens), s.tr("Out"), formatTokenCount(stats.OutputTokens))
	} else if stats.TotalTokens > 0 {
		tokSub = s.tr("Tracked tokens")
	}

	turnsSub := fmt.Sprintf("%d %s", stats.Threads, s.tr("Conversation"))
	if stats.ActiveRuns > 0 {
		turnsSub += fmt.Sprintf(" · %d %s", stats.ActiveRuns, s.tr("Active"))
	}

	speedVal := "—"
	if stats.AvgTokPerSec > 0 {
		speedVal = fmt.Sprintf("%.1f tok/s", stats.AvgTokPerSec)
	}
	speedSub := s.tr("Waiting for timed runs")
	if stats.TotalDuration > 0 {
		speedSub = s.tr("Total runtime") + " " + formatWorkDuration(time.Duration(stats.TotalDuration)*time.Millisecond, s.isZH(), false)
	}

	projSub := fmt.Sprintf("%d %s", stats.Threads, s.tr("Conversation"))
	if topProjName != "" {
		projSub = s.tr("Most active") + " · " + topProjName
	}

	tokRatioBar := func() {
		if hasGlobalCache {
			sum := float32(stats.CacheReadTokens + stats.CacheWriteTokens + stats.InputTokens + stats.OutputTokens)
			if sum <= 0 {
				return
			}
			ui.Row(c).FillWidth().Height(3.5).Radius(2).Gap(1.5).Background(p.Surface).Clip().Children(func() {
				if stats.CacheReadTokens > 0 {
					ui.Box(c).FillHeight().WidthPercent((float32(stats.CacheReadTokens) / sum) * 100).Radius(2).Background(p.Success)
				}
				if stats.CacheWriteTokens > 0 {
					ui.Box(c).FillHeight().WidthPercent((float32(stats.CacheWriteTokens) / sum) * 100).Radius(2).Background(p.Warning)
				}
				if stats.InputTokens > 0 {
					ui.Box(c).FillHeight().WidthPercent((float32(stats.InputTokens) / sum) * 100).Radius(2).Background(p.Accent)
				}
				if stats.OutputTokens > 0 {
					ui.Box(c).FillHeight().Grow(1).Radius(2).Background(p.Info)
				}
			})
			return
		}
		if stats.InputTokens <= 0 || stats.OutputTokens <= 0 {
			return
		}
		sum := float32(stats.InputTokens + stats.OutputTokens)
		inPct := (float32(stats.InputTokens) / sum) * 100
		ui.Row(c).FillWidth().Height(3.5).Radius(2).Gap(1.5).Background(p.Surface).Clip().Children(func() {
			ui.Box(c).FillHeight().WidthPercent(inPct).Radius(2).Background(p.Accent)
			ui.Box(c).FillHeight().Grow(1).Radius(2).Background(ui.Hex("#10B981"))
		})
	}

	if narrow {
		ui.Column(c).FillWidth().Gap(10).Children(func() {
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
				renderKPI("kpi-tokens", s.tr("Total tokens"), tokVal, tokBadge, tokSub, lucide.Sparkles(), p.Accent, tokBadgeFg, tokBadgeBg, tokRatioBar)
				renderKPI("kpi-turns", s.tr("Completed turns"), fmt.Sprint(stats.CompletedRuns), "", turnsSub, lucide.Layers(), ui.Hex("#10B981"), p.TextMuted, p.Surface, nil)
			})
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
				renderKPI("kpi-speed", s.tr("Avg speed"), speedVal, "", speedSub, lucide.Zap(), p.Warning, p.TextMuted, p.Surface, nil)
				renderKPI("kpi-proj", s.tr("Active project"), fmt.Sprint(stats.Projects), "", projSub, lucide.FolderKanban(), p.IconMuted, p.TextMuted, p.Surface, nil)
			})
		})
	} else {
		ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
			renderKPI("kpi-tokens", s.tr("Total tokens"), tokVal, tokBadge, tokSub, lucide.Sparkles(), p.Accent, tokBadgeFg, tokBadgeBg, tokRatioBar)
			renderKPI("kpi-turns", s.tr("Completed turns"), fmt.Sprint(stats.CompletedRuns), "", turnsSub, lucide.Layers(), ui.Hex("#10B981"), p.TextMuted, p.Surface, nil)
			renderKPI("kpi-speed", s.tr("Avg speed"), speedVal, "", speedSub, lucide.Zap(), p.Warning, p.TextMuted, p.Surface, nil)
			renderKPI("kpi-proj", s.tr("Active project"), fmt.Sprint(stats.Projects), "", projSub, lucide.FolderKanban(), p.IconMuted, p.TextMuted, p.Surface, nil)
		})
	}

	// 2. 2-Column Analytics Bento: Left = 14-Day Interactive Activity Chart | Right = Agent Composition
	analyticsRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Stretch)
	if narrow {
		analyticsRow.Column()
	}
	analyticsRow.Children(func() {
		// Left Card: 14-Day Activity Bar Chart
		trendCard := ui.Column(c.Key("usage-trend-card")).Padding(15, 16).Gap(12).Radius(14).
			Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 1, 8, 0, cardShadow)
		if !narrow {
			trendCard.Grow(14).Basis(0).MinWidth(0)
		} else {
			trendCard.FillWidth()
		}
		trendCard.Children(func() {
			// Compute max value across 14 days
			var maxVal float64
			for _, d := range stats.Daily {
				v := float64(d.Turns)
				if s.usageTrendMetric == 1 {
					v = float64(d.TotalTokens)
				}
				if v > maxVal {
					maxVal = v
				}
			}

			// Header: Title + dynamic hover readout + [Turns | Tokens] segmented toggle
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, s.tr("14-day activity")).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
					readout := s.tr("Hover bar to inspect")
					if s.usageHoveredDay >= 0 && s.usageHoveredDay < len(stats.Daily) {
						db := stats.Daily[s.usageHoveredDay]
						dateLbl := db.Date
						if len(dateLbl) >= 10 {
							dateLbl = dateLbl[5:]
						}
						if s.usageHoveredDay == len(stats.Daily)-1 {
							dateLbl = s.tr("Today") + " " + dateLbl
						}
						if db.TotalTokens > 0 {
							readout = fmt.Sprintf("%s · %d %s · %s tok", dateLbl, db.Turns, s.tr("Turns"), formatTokenCount(db.TotalTokens))
							if dayHit, ok := domain.CacheHitRate(db.InputTokens, db.CacheReadTokens, db.CacheWriteTokens); ok {
								readout += fmt.Sprintf(" · %s %.1f%%", s.tr("Hit"), dayHit)
							}
						} else {
							readout = fmt.Sprintf("%s · %d %s", dateLbl, db.Turns, s.tr("Turns"))
						}
					}
					ui.Text(c, readout).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
				})

				ui.Row(c).Padding(2).Gap(2).Radius(8).Shrink(0).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					for idx, lbl := range []string{s.tr("Turns"), s.tr("Tokens")} {
						mIdx := idx
						active := s.usageTrendMetric == mIdx
						btn := ui.ButtonBase(c.Key(fmt.Sprintf("trend-metric-%d", mIdx))).Label(lbl).
							Height(22).Padding(0, 8).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if active {
							btn.Background(p.SurfaceRaised).Border(1, p.Border)
						} else if btn.Hovered() {
							btn.Background(p.SurfaceHover).Border(1, ui.Transparent)
						} else {
							btn.Border(1, ui.Transparent)
						}
						btn.Children(func() {
							col, fw := p.TextMuted, 500
							if active {
								col, fw = p.Text, 600
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(fw).TextColor(col).SingleLine()
						}).OnClick(func() { s.usageTrendMetric = mIdx })
					}
				})
			})

			// Interactive 14-day rounded bar chart with finite staggered entrance (0 FPS at idle)
			reduceMotion := c.Preferences().ReduceMotion
			const barEnterDur = 360 * time.Millisecond
			chartBox := ui.Box(c.Key("usage-trend-chart")).FillWidth().Height(124)
			if !chartBox.Hovered() && !chartBox.FocusWithin() {
				// Reset hover readout when pointer leaves chart area
				anyDayHovered := false
				_ = anyDayHovered
			}
			chartBox.Draw(func(pt *ui.Painter, r ui.Rect) {
				if r.W <= 20 || r.H <= 20 {
					return
				}
				topY := r.Y + 8
				botY := r.Y + r.H - 2
				midY := (topY + botY) / 2
				pt.Line(r.X, topY, r.X+r.W, topY, 1, p.BorderSubtle.Alpha(0.55))
				pt.Line(r.X, midY, r.X+r.W, midY, 1, p.BorderSubtle.Alpha(0.45))
				pt.Line(r.X, botY, r.X+r.W, botY, 1, p.BorderSubtle)
				if maxVal > 0 {
					var maxLbl string
					if s.usageTrendMetric == 1 {
						maxLbl = formatTokenCount(int64(maxVal))
					} else {
						maxLbl = fmt.Sprintf("%.0f", maxVal)
					}
					pt.Text(r.X+2, topY+2, maxLbl, 9.5, p.TextSubtle.Alpha(0.85))
				}
			})

			hoveredThisFrame := -1
			chartBox.Children(func() {
				ui.Row(c).Fill().Padding(10, 4, 2, 4).Gap(5).AlignItems(ui.Stretch).Children(func() {
					for i, d := range stats.Daily {
						dayIdx := i
						dayVal := float64(d.Turns)
						if s.usageTrendMetric == 1 {
							dayVal = float64(d.TotalTokens)
						}
						frac := float32(0)
						if maxVal > 0 && dayVal > 0 {
							frac = float32(dayVal / maxVal)
						}
						isToday := dayIdx == len(stats.Daily)-1
						barSlot := ui.Box(c.Key(fmt.Sprintf("trend-day-%d", dayIdx))).Grow(1).Basis(0).FillHeight().Cursor(ui.CursorPointer)
						isHov := barSlot.Hovered()
						if isHov {
							hoveredThisFrame = dayIdx
						}
						shownFrac := barSlot.AnimateTo("h", frac, hudBarAnim)
						delay := time.Duration(dayIdx) * 16 * time.Millisecond
						barSlot.Draw(func(pt *ui.Painter, r ui.Rect) {
							v := shownFrac
							if !reduceMotion && !s.quotaCockpitEntered.IsZero() {
								elapsed := pt.Now().Sub(s.quotaCockpitEntered) - delay
								if elapsed < barEnterDur {
									t := float64(0)
									if elapsed > 0 {
										t = float64(elapsed) / float64(barEnterDur)
									}
									inv := 1.0 - t
									v = shownFrac * float32(1.0-inv*inv*inv)
									pt.AnimationFrameRate(60)
								}
							}
							if isHov {
								pt.Fill(ui.Rect{X: r.X - 1, Y: r.Y, W: r.W + 2, H: r.H}, p.Accent.Alpha(0.08), 5)
							}
							barW := min(r.W, float32(22))
							bx := r.X + (r.W-barW)/2
							if v <= 0.005 {
								// Quiet empty-day baseline pip
								pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - 3, W: barW, H: 3}, p.BorderSubtle.Alpha(0.75), 1.5)
								return
							}
							bh := max(float32(5), (r.H-4)*v)
							col := p.Accent.Alpha(0.58)
							if isToday {
								col = p.Accent
							}
							if isHov {
								col = p.Accent
							}
							pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - bh, W: barW, H: bh}, col, 4)
						})
					}
				})
			})
			s.usageHoveredDay = hoveredThisFrame

			// Clean 3-tick date axis aligned with start, midpoint, and today
			if len(stats.Daily) >= 14 {
				d0 := stats.Daily[0].Date
				dMid := stats.Daily[6].Date
				if len(d0) >= 10 {
					d0 = d0[5:]
				}
				if len(dMid) >= 10 {
					dMid = dMid[5:]
				}
				ui.Row(c).FillWidth().Justify(ui.SpaceBetween).Padding(0, 4).Children(func() {
					ui.Text(c, d0).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
					ui.Text(c, dMid).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
					ui.Text(c, s.tr("Today")).FontSize(10).FontWeight(600).TextColor(p.Accent).SingleLine()
				})
			}
		})

		// Right Card: Agent Usage Composition (Multi-segment stacked bar + rich per-agent rows)
		agentCard := ui.Column(c.Key("usage-agent-card")).Padding(15, 16).Gap(12).Radius(14).
			Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 1, 8, 0, cardShadow)
		if !narrow {
			agentCard.Grow(10).Basis(0).MinWidth(0)
		} else {
			agentCard.FillWidth()
		}
		agentCard.Children(func() {
			useTokens := s.usageAgentMetric == 0 && stats.TotalTokens > 0
			ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
				ui.Text(c, s.tr("Agent composition")).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
				ui.Row(c).Padding(2).Gap(2).Radius(8).Shrink(0).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					for idx, lbl := range []string{s.tr("Tokens"), s.tr("Conversation")} {
						mIdx := idx
						active := (mIdx == 0 && useTokens) || (mIdx == 1 && !useTokens)
						btn := ui.ButtonBase(c.Key(fmt.Sprintf("agent-metric-%d", mIdx))).Label(lbl).
							Height(22).Padding(0, 8).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if active {
							btn.Background(p.SurfaceRaised).Border(1, p.Border)
						} else if btn.Hovered() {
							btn.Background(p.SurfaceHover).Border(1, ui.Transparent)
						} else {
							btn.Border(1, ui.Transparent)
						}
						btn.Children(func() {
							col, fw := p.TextMuted, 500
							if active {
								col, fw = p.Text, 600
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(fw).TextColor(col).SingleLine()
						}).OnClick(func() { s.usageAgentMetric = mIdx })
					}
				})
			})

			var denom float64
			for _, rs := range stats.ByRuntime {
				if useTokens {
					denom += float64(rs.TotalTokens)
				} else {
					denom += float64(rs.Threads)
				}
			}

			// Single crisp multi-segment stacked proportion bar (replaces awkward full-width underlines)
			ui.Row(c).FillWidth().Height(9).Radius(5).Gap(2).Background(p.Surface).Clip().Children(func() {
				if denom <= 0 {
					return
				}
				for _, rs := range stats.ByRuntime {
					val := float64(rs.Threads)
					if useTokens {
						val = float64(rs.TotalTokens)
					}
					if val <= 0 {
						continue
					}
					pct := float32((val / denom) * 100)
					ui.Box(c).FillHeight().WidthPercent(pct).Radius(3).Background(agentBrandHue(p, rs.Runtime))
				}
			})

			// Clean per-agent detail rows
			ui.Column(c).FillWidth().Gap(2).Children(func() {
				for i, rs := range stats.ByRuntime {
					val := float64(rs.Threads)
					if useTokens {
						val = float64(rs.TotalTokens)
					}
					pct := 0
					if denom > 0 && val > 0 {
						pct = int(math.Round((val / denom) * 100))
					}
					hue := agentBrandHue(p, rs.Runtime)
					row := ui.Row(c).FillWidth().Padding(8, 2).Gap(8).AlignItems(ui.Center)
					if i < len(stats.ByRuntime)-1 {
						row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
					}
					row.Children(func() {
						ui.Box(c).Size(7, 7).Radius(4).Background(hue).Shrink(0)
						runtimeLogo(c, rs.Runtime, 15)
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							ui.Text(c, runtimeName(rs.Runtime)).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…")
							sub := fmt.Sprintf("%d %s · %d %s", rs.Turns, s.tr("Turns"), rs.Threads, s.tr("Conversation"))
							if rs.AvgTokPerSec > 0 {
								sub += fmt.Sprintf(" · %.0f tok/s", math.Round(rs.AvgTokPerSec))
							}
							if rtHit, ok := domain.CacheHitRate(rs.InputTokens, rs.CacheReadTokens, rs.CacheWriteTokens); ok {
								sub += fmt.Sprintf(" · %s %.0f%%", s.tr("Hit"), math.Round(rtHit))
							}
							ui.Text(c, sub).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
						valTxt := fmt.Sprintf("%d", rs.Threads)
						if useTokens {
							if rs.TotalTokens > 0 {
								valTxt = formatTokenCount(rs.TotalTokens)
							} else {
								valTxt = "0"
							}
						}
						ui.Column(c).AlignItems(ui.End).Gap(1).Shrink(0).Children(func() {
							ui.Text(c, valTxt).Font("monospace").FontFeatures("tnum").FontSize(12.5).FontWeight(640).TextColor(p.Text).SingleLine()
							ui.Text(c, fmt.Sprintf("%d%%", pct)).Font("monospace").FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
					})
				}
			})
		})
	})

	// 3. Bottom Leaderboards: Project Activity + Top Models (2-column when models exist)
	hasProjects := len(s.snapshot.Projects) > 0
	hasModels := len(stats.ByModel) > 0
	if !hasProjects && !hasModels {
		return
	}

	projStatsByID := make(map[string]domain.ProjectUsageStat, len(stats.ByProject))
	var maxProjScore float64
	for _, ps := range stats.ByProject {
		projStatsByID[ps.ProjectID] = ps
		score := float64(ps.TotalTokens)
		if score == 0 {
			score = float64(ps.Turns*100 + ps.Threads)
		}
		if score > maxProjScore {
			maxProjScore = score
		}
	}

	leaderRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Stretch)
	if narrow || !hasProjects || !hasModels {
		leaderRow.Column()
	}
	leaderRow.Children(func() {
		if hasProjects {
			pCard := ui.Column(c.Key("usage-projects-card")).Padding(15, 16).Gap(10).Radius(14).
				Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 1, 8, 0, cardShadow)
			if !narrow && hasModels {
				pCard.Grow(12).Basis(0).MinWidth(0)
			} else {
				pCard.FillWidth()
			}
			pCard.Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
					ui.Text(c, s.tr("Project activity")).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
					ui.Text(c, fmt.Sprintf("%d", len(s.snapshot.Projects))).Font("monospace").FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine()
				})

				// Sort projects by activity descending
				orderedProjs := append([]domain.Project(nil), s.snapshot.Projects...)
				sort.SliceStable(orderedProjs, func(i, j int) bool {
					a, b := projStatsByID[orderedProjs[i].ID], projStatsByID[orderedProjs[j].ID]
					if a.TotalTokens != b.TotalTokens {
						return a.TotalTokens > b.TotalTokens
					}
					if a.Turns != b.Turns {
						return a.Turns > b.Turns
					}
					return a.Threads > b.Threads
				})

				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for i, pr := range orderedProjs {
						proj := pr
						ps := projStatsByID[proj.ID]
						score := float64(ps.TotalTokens)
						if score == 0 {
							score = float64(ps.Turns*100 + ps.Threads)
						}
						pct := float32(0)
						if maxProjScore > 0 && score > 0 {
							pct = float32((score / maxProjScore) * 100)
						}
						row := ui.Row(c).FillWidth().Padding(9, 2).Gap(10).AlignItems(ui.Center)
						if i < len(orderedProjs)-1 {
							row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
						}
						row.Children(func() {
							projectBadge(c, proj, p.Dark, 24)
							ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
								ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
									ui.Text(c, proj.Name).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
									branchLbl := proj.Branch
									if branchLbl == "" {
										branchLbl = s.tr("Local folder")
									}
									ui.Row(c).Height(18).Padding(0, 6).Gap(3).Radius(5).AlignItems(ui.Center).Shrink(0).
										Background(p.Surface).Children(func() {
										if proj.Branch != "" {
											ui.Icon(c, lucide.GitBranch()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
										} else {
											ui.Icon(c, lucide.Folder()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
										}
										ui.Text(c, branchLbl).Font("monospace").FontSize(10).TextColor(p.TextMuted).SingleLine()
									})
								})
								ui.Row(c).FillWidth().Height(4).Radius(2).Background(p.Surface).Clip().Children(func() {
									if pct > 0 {
										bar := ui.Box(c).FillHeight().WidthPercent(max(float32(4), pct)).Radius(2)
										if p.Nebula {
											bar.Draw(func(pt *ui.Painter, r ui.Rect) {
												pt.FillGradient(r, ui.LinearGradient{
													Angle: 90,
													Stops: []ui.GradientStop{
														{Color: p.SendGrad[0], At: 0},
														{Color: p.SendGrad[1], At: 1},
													},
												}, 2)
											})
										} else {
											bar.Background(p.Accent.Alpha(0.75))
										}
									}
								})
							})
							ui.Column(c).AlignItems(ui.End).Gap(1).Shrink(0).Children(func() {
								topVal := fmt.Sprintf("%d %s", ps.Threads, s.tr("Conversation"))
								if ps.TotalTokens > 0 {
									topVal = formatTokenCount(ps.TotalTokens) + " tok"
								}
								ui.Text(c, topVal).Font("monospace").FontFeatures("tnum").FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
								ui.Text(c, fmt.Sprintf("%d %s · %d %s", ps.Turns, s.tr("Turns"), ps.Threads, s.tr("Conversation"))).
									FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
							})
						})
					}
				})
			})
		}

		if hasModels {
			mCard := ui.Column(c.Key("usage-models-card")).Padding(15, 16).Gap(10).Radius(14).
				Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 1, 8, 0, cardShadow)
			if !narrow && hasProjects {
				mCard.Grow(10).Basis(0).MinWidth(0)
			} else {
				mCard.FillWidth()
			}
			mCard.Children(func() {
				limit := min(5, len(stats.ByModel))
				ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
					ui.Text(c, s.tr("Top models")).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
					ui.Text(c, fmt.Sprintf("%d", len(stats.ByModel))).Font("monospace").FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine()
				})
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for i := 0; i < limit; i++ {
						ms := stats.ByModel[i]
						name := displayModelName(s, ms.Runtime, ms.Model, "")
						row := ui.Row(c).FillWidth().Padding(9, 2).Gap(8).AlignItems(ui.Center)
						if i < limit-1 {
							row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
						}
						row.Children(func() {
							modelLogo(c, ms.Runtime, ms.Model, 15)
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, name).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…")
								sub := runtimeName(ms.Runtime)
								if ms.AvgTokPerSec > 0 {
									sub += fmt.Sprintf(" · %.0f tok/s", math.Round(ms.AvgTokPerSec))
								}
								if mHit, ok := domain.CacheHitRate(ms.InputTokens, ms.CacheReadTokens, ms.CacheWriteTokens); ok {
									sub += fmt.Sprintf(" · %s %.0f%%", s.tr("Hit"), math.Round(mHit))
								}
								ui.Text(c, sub).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							})
							ui.Column(c).AlignItems(ui.End).Gap(1).Shrink(0).Children(func() {
								valTxt := fmt.Sprintf("%d %s", ms.Turns, s.tr("Turns"))
								if ms.TotalTokens > 0 {
									valTxt = formatTokenCount(ms.TotalTokens)
								}
								ui.Text(c, valTxt).Font("monospace").FontFeatures("tnum").FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
								if ms.TotalTokens > 0 {
									ui.Text(c, fmt.Sprintf("%d %s", ms.Turns, s.tr("Turns"))).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
								}
							})
						})
					}
				})
			})
		}
	})
}

// ============================================================================
// 6. Welcome Canvas Provider Readiness Strip
// ============================================================================

func (s *desktop) welcomeProviderReadinessStrip(c *ui.Context, p palette) {
	if len(s.probes) == 0 {
		return
	}
	ui.Row(c.Key("welcome-providers-strip")).Wrap().Justify(ui.Center).Gap(8).Margin(4, 0, 0, 0).Children(func() {
		for _, rtDesc := range domain.RegisteredRuntimes() {
			rt := rtDesc.ID
			info, ok := s.probes[rt]
			if !ok {
				continue
			}
			statusLbl := s.tr("Not installed")
			badgeBg := p.Surface
			badgeFg := p.TextSubtle
			switch {
			case info.Available && (info.Account == nil || info.Account.LoggedIn):
				statusLbl = s.tr("Ready")
				badgeBg = p.SuccessSurface
				badgeFg = p.Success
			case info.Available && info.Account != nil && !info.Account.LoggedIn:
				statusLbl = s.tr("Needs login")
				badgeBg = p.WarningSurface
				badgeFg = p.Warning
			}

			chip := ui.ButtonBase(c.Key("welcome-rt-"+rt)).Label(runtimeName(rt) + " " + statusLbl).
				Height(28).Padding(0, 9).Gap(6).Radius(8).AlignItems(ui.Center).
				Background(p.SurfaceRaised).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(p.Transition)
			if chip.Hovered() {
				chip.BorderColor(p.BorderStrong)
			}
			chip.Children(func() {
				runtimeLogo(c, rt, 13.5)
				ui.Text(c, runtimeName(rt)).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine()
				ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Background(badgeBg).Children(func() {
					ui.Text(c, statusLbl).FontSize(10).FontWeight(580).TextColor(badgeFg).SingleLine()
				})
			}).OnClick(func() {
				s.openSettings(1, rt)
			})
		}
	})
}

// nebulaTightestWindow returns the short window label ("5h" / "周" / "日") and
// remaining percent of the provider's most constrained quota bucket.
func nebulaTightestWindow(s *desktop, it providerQuotaOverview) (string, float64) {
	label, best := "", 101.0
	for _, b := range it.Buckets {
		rem := quotaRemainingPct(b)
		if rem >= best {
			continue
		}
		best = rem
		l := strings.ToLower(strings.TrimSpace(b.Label))
		switch {
		case b.WindowMinutes >= 7*24*60 || l == "7d" || l == "weekly" || strings.Contains(l, "week"):
			label = s.tr("Week short")
		case b.WindowMinutes >= 24*60 || l == "24h" || l == "daily":
			label = s.tr("Day short")
		case b.WindowMinutes > 0 && b.WindowMinutes%60 == 0:
			label = fmt.Sprintf("%dh", b.WindowMinutes/60)
		default:
			label = strings.TrimSpace(b.Label)
		}
	}
	if best > 100 {
		best = it.MinRem
	}
	return label, best
}
