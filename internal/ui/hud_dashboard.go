package ui

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

// ============================================================================
// 5. Settings → Usage & Stats: Horizontal Quota Deck + Reset Schedule + Telemetry Bento
// ============================================================================

func paintFluidFuelBar(
	pt *ui.Painter,
	r ui.Rect,
	shown float32,
	enterAt time.Time,
	delay time.Duration,
	fillCol, trackCol style.Color,
	reduceMotion, restoring bool,
) {
	const enterDur = 420 * time.Millisecond
	val := shown
	glintAlpha := float32(0)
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
			// Soft specular leading sheen that rises quickly and fades cleanly to 0 at rest.
			glintAlpha = float32(math.Sin(t*math.Pi)) * 0.48
			pt.AnimationFrameRate(60)
		}
	}
	if restoring && shown < 100 {
		glintAlpha = max(glintAlpha, min(0.38, (100-shown)*0.028))
	}
	rad := r.H / 2
	pt.Fill(r, trackCol, rad)
	if val > 0.2 {
		w := min(r.W, max(r.H, r.W*(val/100)))
		fillR := ui.Rect{X: r.X, Y: r.Y, W: w, H: r.H}
		pt.Fill(fillR, fillCol, rad)
		if glintAlpha > 0.02 && w > r.H*2 {
			glintW := min(w*0.35, float32(44))
			pt.FillGradient(ui.Rect{X: r.X + w - glintW, Y: r.Y, W: glintW, H: r.H}, ui.LinearGradient{
				Angle: 90,
				Stops: []ui.GradientStop{
					{Color: style.RGBA(255, 255, 255, 0), At: 0},
					{Color: style.RGBA(255, 255, 255, glintAlpha), At: 0.72},
					{Color: style.RGBA(255, 255, 255, 0), At: 1},
				},
			}, rad)
		}
	}
}

func animatedFluidFuelBar(key string, height, pct float32, enterAt time.Time, delay time.Duration, fillCol, trackCol style.Color, reduceMotion bool) ui.Element {
	c := ui.Current()
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	el := ui.Box().Key(key).Style(style.Width(style.Fill), style.Height(height))
	rm := reduceMotion || c.Preferences().ReduceMotion
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		paintFluidFuelBar(pt, r, pct, enterAt, delay, fillCol, trackCol, rm, false)
	})
	return el
}

func animatedFluidFuelBarReactive(
	key string,
	height float32,
	pct func() float32,
	enterAt func() time.Time,
	delay time.Duration,
	fillCol, trackCol func() style.Color,
	reduceMotion func() bool,
) ui.Element {
	clampPct := func(v float32) float32 {
		if v < 0 {
			return 0
		}
		if v > 100 {
			return 100
		}
		return v
	}
	c := ui.Current()
	isRM := func() bool {
		return (reduceMotion != nil && reduceMotion()) || c.Preferences().ReduceMotion
	}
	initPct := clampPct(ui.Untrack(pct))
	anim := ui.NewAnimated(initPct, hudBarAnim)
	restoringSig := ui.NewSignal(false)

	type barKey struct {
		pct float32
		rm  bool
	}
	watchInit := false
	ui.Watch(func() barKey {
		return barKey{pct: clampPct(pct()), rm: isRM()}
	}, func(cur, prev barKey) {
		if !watchInit {
			watchInit = true
			if cur.rm {
				anim.Jump(cur.pct)
			}
			return
		}
		if cur.pct != prev.pct {
			restoring := cur.pct == 100 && !cur.rm
			restoringSig.Set(restoring)
			if cur.rm {
				anim.Jump(cur.pct)
			} else if restoring {
				anim.Animate(cur.pct, ui.Animation{Duration: 560 * time.Millisecond, Ease: ui.CubicBezier(0.22, 0.78, 0.26, 1)})
			} else {
				anim.Animate(cur.pct, hudBarAnim)
			}
		}
	})

	el := ui.Box().Key(key).Style(style.Width(style.Fill), style.Height(height))
	ui.Effect(func() {
		_ = anim.Get()
		_ = fillCol()
		_ = trackCol()
		if enterAt != nil {
			_ = enterAt()
		}
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		var ea time.Time
		if enterAt != nil {
			ea = ui.Untrack(enterAt)
		}
		paintFluidFuelBar(pt, r, anim.Peek(), ea, delay, ui.Untrack(fillCol), ui.Untrack(trackCol), ui.Untrack(isRM), restoringSig.Peek())
	})
	return el
}

func agentBrandHue(p palette, rt string) style.Color {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "codex":
		return style.Hex("#10B981")
	case "claude":
		return style.Hex("#EA580C")
	case "agy":
		return p.Accent
	case "pi":
		return style.Hex("#A855F7")
	case "dim":
		return style.Hex("#22C55E")
	default:
		return p.TextMuted
	}
}

type connectedNoQuota struct {
	rt           string
	endpoint     string
	plan         string
	note         string
	credits      string
	resetCredits int
	unlimited    bool
	models       int
}

func (s *desktop) collectConnectedNoQuota(hasQuotaRT map[string]bool) []connectedNoQuota {
	var connectedAgents []connectedNoQuota
	for _, rtDesc := range domain.RegisteredRuntimes() {
		rt := rtDesc.ID
		if hasQuotaRT[rt] {
			continue
		}
		info, ok := s.probes[rt]
		if !ok || !runtimeHasActiveSubscriptionQuota(rt, info) {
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
		var credits string
		var resetCredits int
		var unlimited bool
		if info.Quota != nil {
			note = info.Quota.Note
			credits = info.Quota.Credits
			resetCredits = info.Quota.ResetCredits
			unlimited = info.Quota.Unlimited
		}
		if note == "" {
			if domain.RuntimeSupportsManualQuotaRefresh(rt) {
				note = "Syncs on startup & during runs"
			} else if info.Account != nil && info.Account.LoggedIn && domain.RuntimeSupportsPeriodicQuotaPoll(rt) &&
				(rt != "codex" || info.Account.AuthMethod == "chatgpt") {
				note = "No live quota reported yet."
			}
		}
		connectedAgents = append(connectedAgents, connectedNoQuota{
			rt:           rt,
			endpoint:     ep,
			plan:         plan,
			note:         note,
			credits:      credits,
			resetCredits: resetCredits,
			unlimited:    unlimited,
			models:       len(info.Models),
		})
	}
	return connectedAgents
}

func (s *desktop) settingsQuotaDashboard(narrow func() bool) {
	viewCtx := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(viewCtx) }
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	sourceSig := ui.NewSignal(s.usageQuotaSource)
	layoutSig := ui.NewSignal(s.usageQuotaLayout)
	hoveredRTSig := ui.NewSignal(s.hoveredQuotaRT)
	pinnedRTSig := ui.NewSignal(s.usagePinnedQuotaRT)
	schedDayFilterSig := ui.NewSignal(s.usageSchedDayFilter)
	schedHoveredDaySig := ui.NewSignal(s.usageSchedHoveredDay)
	schedExpandedSig := ui.NewSignal(s.usageSchedExpanded)
	groupRevSig := ui.NewSignal[uint64](0)
	cockpitEnteredSig := ui.NewSignal(s.quotaCockpitEntered)

	ui.Watch(rx.quotaCockpitOpen.Get, func(open, _ bool) {
		if !open {
			now := viewCtx.Now()
			s.quotaCockpitEntered = now
			cockpitEnteredSig.Set(now)
			s.setQuotaCockpitOpen(true)
		} else if cockpitEnteredSig.Peek().IsZero() && !s.quotaCockpitEntered.IsZero() {
			cockpitEnteredSig.Set(s.quotaCockpitEntered)
		}
	})

	// Keep local control signals synced whenever usageRev changes externally.
	ui.Watch(rx.usageRev.Get, func(_, _ uint64) {
		if sourceSig.Peek() != s.usageQuotaSource {
			sourceSig.Set(s.usageQuotaSource)
		}
		if layoutSig.Peek() != s.usageQuotaLayout {
			layoutSig.Set(s.usageQuotaLayout)
		}
		if pinnedRTSig.Peek() != s.usagePinnedQuotaRT {
			pinnedRTSig.Set(s.usagePinnedQuotaRT)
		}
		if schedDayFilterSig.Peek() != s.usageSchedDayFilter {
			schedDayFilterSig.Set(s.usageSchedDayFilter)
		}
		if schedExpandedSig.Peek() != s.usageSchedExpanded {
			schedExpandedSig.Set(s.usageSchedExpanded)
		}
	})

	type dashSnapshot struct {
		allItems         []providerQuotaOverview
		balances         []app.ProviderQuotaInfo
		providerErrors   []app.ProviderQuotaInfo
		connectedAgents  []connectedNoQuota
		hasBuiltin       bool
		hasCustom        bool
		effectiveSource  int
		items            []providerQuotaOverview
		customProviders  []connectedNoQuota
		shownErrors      []app.ProviderQuotaInfo
		shownBalances    []app.ProviderQuotaInfo
		totalAny         int
		totalCards       int
		totalAllCards    int
		showSourceFilter bool
		showLayoutToggle bool
		hasResets        bool
		lowCount         int
	}

	dashMemo := ui.NewMemoFunc(func() dashSnapshot {
		p := s.pal()
		_ = rx.probesRev.Get()
		_ = rx.usageRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.language.Get()
		src := sourceSig.Get()

		allItems := s.collectQuotaOverviews(p)
		balances := s.collectProviderBalances()
		providerErrors := s.collectCustomProviderQuotaErrors()

		hasQuotaRT := make(map[string]bool, len(allItems))
		for _, it := range allItems {
			hasQuotaRT[it.Runtime] = true
		}
		connectedAgents := s.collectConnectedNoQuota(hasQuotaRT)

		hasBuiltin := len(connectedAgents) > 0
		hasCustom := len(providerErrors) > 0 || len(balances) > 0
		lowCount := 0
		for _, it := range allItems {
			if it.IsCustomProvider {
				hasCustom = true
			} else {
				hasBuiltin = true
			}
			if it.MinRem <= 20 {
				lowCount++
			}
		}
		if !(hasBuiltin && hasCustom) {
			src = 0
		}

		items := make([]providerQuotaOverview, 0, len(allItems))
		for _, it := range allItems {
			if src == 1 && it.IsCustomProvider {
				continue
			}
			if src == 2 && !it.IsCustomProvider {
				continue
			}
			items = append(items, it)
		}
		customProviders := connectedAgents
		if src == 2 {
			customProviders = nil
		}
		shownErrors := providerErrors
		if src == 1 {
			shownErrors = nil
		}
		shownBalances := balances
		if src == 1 {
			shownBalances = nil
		}

		nowUnix := viewCtx.Now().Unix()
		hasResets := false
		for _, it := range items {
			for _, b := range it.Buckets {
				if b.ResetsAt > nowUnix {
					hasResets = true
					break
				}
			}
			if hasResets {
				break
			}
		}

		totalAny := len(allItems) + len(connectedAgents) + len(providerErrors) + len(balances)
		totalCards := len(items) + len(customProviders) + len(shownErrors)
		totalAllCards := len(allItems) + len(connectedAgents) + len(providerErrors)
		return dashSnapshot{
			allItems:         allItems,
			balances:         balances,
			providerErrors:   providerErrors,
			connectedAgents:  connectedAgents,
			hasBuiltin:       hasBuiltin,
			hasCustom:        hasCustom,
			effectiveSource:  src,
			items:            items,
			customProviders:  customProviders,
			shownErrors:      shownErrors,
			shownBalances:    shownBalances,
			totalAny:         totalAny,
			totalCards:       totalCards,
			totalAllCards:    totalAllCards,
			showSourceFilter: hasBuiltin && hasCustom,
			showLayoutToggle: p.Nebula && totalAllCards >= 3,
			hasResets:        hasResets,
			lowCount:         lowCount,
		}
	}, nil)

	// Keep s.usageQuotaSource normalized when source filter disappears.
	ui.Watch(func() int { return dashMemo.Get().effectiveSource }, func(eff, _ int) {
		if eff == 0 && s.usageQuotaSource != 0 {
			s.usageQuotaSource = 0
			if sourceSig.Peek() != 0 {
				sourceSig.Set(0)
			}
		}
	})

	// Structural key for the Nebula cockpit grid so clicking a multi-group card
	// (or bumping usageRev without adding/removing cards) NEVER unmounts cards or resets dials/dots.
	type cockpitGridKey struct {
		empty      bool
		nebula     bool
		layout     int
		narrow     bool
		itemShape  string
		errKeys    string
		customKeys string
	}
	gridKeyMemo := ui.NewMemo(func() cockpitGridKey {
		d := dashMemo.Get()
		p := s.pal()
		var ib strings.Builder
		for _, it := range d.items {
			groups := groupQuotaBuckets(it.Buckets)
			primaryLen := len(it.PrimaryBuckets)
			if len(groups) > 1 {
				primaryLen = len(groups[0].Buckets)
			} else if primaryLen == 0 {
				primaryLen = len(it.Buckets)
			}
			fmt.Fprintf(&ib, "%s:%d:%d:%v|", it.Runtime, len(groups), primaryLen, it.IsCustomProvider)
		}
		var eb strings.Builder
		for _, e := range d.shownErrors {
			eb.WriteString(e.ProviderID)
			eb.WriteByte('|')
		}
		var cb strings.Builder
		for _, cp := range d.customProviders {
			cb.WriteString(cp.rt)
			cb.WriteByte('|')
		}
		return cockpitGridKey{
			empty:      d.totalAny == 0,
			nebula:     p.Nebula,
			layout:     layoutSig.Get(),
			narrow:     isNarrow(),
			itemShape:  ib.String(),
			errKeys:    eb.String(),
			customKeys: cb.String(),
		}
	})

	dashHost := ui.Column().Key("quota-dashboard-host").Style(style.Width(style.Fill), style.Gap(12))
	dashHost.Children(func() {
		ui.Show(func() bool { return dashMemo.Get().totalAny == 0 }, func() {
			emptyCard := ui.Column().Key("quota-dashboard-empty").Style(
				style.Width(style.Fill), style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.BorderColor(settingsGlassCardBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
					)
				}),
			).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })

			emptyCard.Children(func() {
				probingAny := func() bool {
					_ = rx.probesRev.Get()
					_ = rx.usageRev.Get()
					return s.probing || s.providerQuotasLoading
				}
				ui.Row().Style(style.Width(style.Fill), style.Padding(16, 18), style.Gap(12), style.Align(style.Center)).Children(func() {
					ui.Icon(kubai.Gauge()).Style(
						style.FontSize(18),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
						style.NoShrink(true),
					)
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
						ui.Text(s.trSig("Quota overview")).Style(
							style.FontSize(13.5), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						ui.Text(func() string {
							_ = rx.language.Get()
							if probingAny() {
								return s.queryingQuotaLabel()
							}
							return s.tr("No live quota reported yet.")
						}).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					})
					ui.Dynamic(func() {
						p := s.pal()
						_ = rx.language.Get()
						loading := probingAny()
						settingsGlassButton(p, "usage-refresh-quota", s.tr("Refresh quota"), kubai.RefreshCw(), true, loading, false, func() {
							s.probeForceQuota()
							s.loadUsageStats()
						})
					})
				})
				s.quotaQueryShimmerBarOn(s.pal, "usage-empty-shimmer", probingAny, prefersReducedMotion, 0, 0)
			})
		}, func() {
			// Compact Quota Section Toolbar (source filter + density toggle for multi-provider setups)
			ui.Show(func() bool {
				d := dashMemo.Get()
				return d.showSourceFilter || d.showLayoutToggle
			}, func() {
				bar := ui.Row().Key("quota-deck-toolbar").Style(
					style.Width(style.Fill), style.Align(style.Center),
					style.Justify(style.SpaceBetween), style.Gap(10), style.Wrap(true),
				)
				bar.Children(func() {
					ui.Row().Style(style.Align(style.Center), style.Gap(8)).Children(func() {
						ui.Text(s.trSig("Quota overview")).Style(
							style.FontSize(14.5), style.FontWeight(640),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true),
						)
						ui.Row().Style(
							style.Height(21), style.Padding(0, 8), style.Radius(999),
							style.Align(style.Center), style.BorderWidth(1),
							style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.44, 0.34) })),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						).Children(func() {
							ui.Text(func() string {
								_ = rx.language.Get()
								d := dashMemo.Get()
								if len(d.balances) > 0 {
									if s.isZH() {
										return fmt.Sprintf("%d 项配额 · %d 项余额", d.totalAllCards, len(d.balances))
									}
									return fmt.Sprintf("%d quotas · %d balances", d.totalAllCards, len(d.balances))
								}
								return fmt.Sprintf("%d", d.totalAllCards)
							}).Style(
								style.FontSize(10.5), style.FontWeight(540), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true),
							)
						})
						ui.Show(func() bool { return dashMemo.Get().lowCount > 0 }, func() {
							ui.Row().Style(
								style.Height(21), style.Padding(0, 8), style.Gap(5), style.Radius(999),
								style.Align(style.Center), style.BorderWidth(1),
								style.Background(s.palColor(func(p palette) style.Color { return p.WarningSurface })),
								style.BorderColor(s.palColor(func(p palette) style.Color { return p.Warning.Alpha(0.28) })),
							).Children(func() {
								ui.Box().Style(
									style.Width(5.5), style.Height(5.5), style.Radius(3),
									style.Background(s.palColor(func(p palette) style.Color { return p.Warning })),
									style.NoShrink(true),
								)
								ui.Text(func() string {
									_ = rx.language.Get()
									lc := dashMemo.Get().lowCount
									if s.isZH() {
										return fmt.Sprintf("%d 项偏低", lc)
									}
									return fmt.Sprintf("%d %s", lc, s.tr("low"))
								}).Style(
									style.FontSize(10.5), style.FontWeight(580), style.FontFeatures("tnum"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
									style.SingleLine(true),
								)
							})
						})
					})

					ui.Row().Style(style.Align(style.Center), style.Gap(8), style.Wrap(true)).Children(func() {
						ui.Show(func() bool { return dashMemo.Get().showSourceFilter }, func() {
							ui.Dynamic(func() {
								_ = rx.language.Get()
								srcTrack := glassSegmented(s.pal, "usage-quota-source", sourceSig, []string{
									s.tr("All"),
									s.tr("Subscriptions"),
									s.tr("Model providers"),
								})
								srcTrack.OnChange(func() {
									s.usageQuotaSource = sourceSig.Peek()
									s.bumpUsage()
								})
							})
						})
						ui.Show(func() bool { return dashMemo.Get().showLayoutToggle }, func() {
							ui.Dynamic(func() {
								_ = rx.language.Get()
								layTrack := glassSegmentedChoices(s.pal, "usage-quota-layout", layoutSig, []glassChoice{
									{id: "gauges", label: s.tr("Gauges"), icon: kubai.Gauge()},
									{id: "compact", label: s.tr("Compact"), icon: kubai.AlignLeft()},
								})
								layTrack.OnChange(func() {
									s.usageQuotaLayout = layoutSig.Peek()
									s.bumpUsage()
								})
							})
						})
					})
				})
			})

			// Main Quota Grid / Compact Matrix / Classic Deck — keyed strictly on cockpitGridKey
			// so multi-group switches keep cards, arc gauges, and dots continuously mounted!
			ui.Dynamic(func() {
				gk := gridKeyMemo.Get()
				if gk.empty {
					return
				}
				d0 := dashMemo.Peek()
				if d0.totalCards == 0 {
					return
				}

				findItem := func(rt string) (providerQuotaOverview, bool) {
					d := dashMemo.Get()
					for _, it := range d.items {
						if it.Runtime == rt {
							return it, true
						}
					}
					return providerQuotaOverview{}, false
				}
				findCustom := func(rt string) (connectedNoQuota, bool) {
					d := dashMemo.Get()
					for _, cp := range d.customProviders {
						if cp.rt == rt {
							return cp, true
						}
					}
					return connectedNoQuota{}, false
				}
				findErr := func(pid string) (app.ProviderQuotaInfo, bool) {
					d := dashMemo.Get()
					for _, ei := range d.shownErrors {
						if ei.ProviderID == pid {
							return ei, true
						}
					}
					return app.ProviderQuotaInfo{}, false
				}

				trackColFn := func() style.Color {
					p := s.pal()
					if p.Dark {
						return p.BorderStrong.Alpha(0.42)
					}
					return p.Border.Alpha(0.40)
				}

				renderProviderBadge := func(item providerQuotaOverview, size float32) {
					ui.Dynamic(func() {
						p := s.pal()
						if item.IsCustomProvider {
							s.mpBrandTileNamed(p, item.LogoSlug, item.Name, size, "")
							return
						}
						agentTileBadge(item.Runtime, p.Dark, size, false)
					})
				}

				// 1. Compact Multi-Provider Matrix
				if gk.nebula && gk.layout == 1 {
					ui.Column().Key("quota-compact-matrix").Style(
						style.Width(style.Fill), style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.BorderColor(settingsGlassCardBorder(p)),
								style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
							)
						}),
					).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
						rowIdx := 0
						for idx, it0 := range d0.items {
							if rowIdx > 0 {
								ui.Box().Style(
									style.Width(style.Fill), style.Height(1),
									style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
								)
							}
							rowIdx++
							itemIdx := idx
							rtID := it0.Runtime
							itemMemo := ui.NewMemoFunc(func() providerQuotaOverview {
								if it, ok := findItem(rtID); ok {
									return it
								}
								return it0
							}, nil)
							rev := s.trackQuotaReveal(
								func() bool { return len(itemMemo.Get().Buckets) > 0 },
								func() bool { _ = rx.probesRev.Get(); return s.isProbingRuntime(rtID) },
								prefersReducedMotion,
								cockpitEnteredSig.Get,
							)
							stagger := time.Duration(itemIdx) * 30 * time.Millisecond

							groups0 := groupQuotaBuckets(it0.Buckets)
							multiGroup := len(groups0) > 1
							activeGroupIdxFn := func() int {
								_ = groupRevSig.Get()
								_ = rx.usageRev.Get()
								_ = rx.probesRev.Get()
								it := itemMemo.Get()
								grps := groupQuotaBuckets(it.Buckets)
								if len(grps) <= 1 {
									return 0
								}
								gi := 0
								if s.quotaCardGroupIdx != nil {
									gi = s.quotaCardGroupIdx[rtID]
								}
								return ((gi % len(grps)) + len(grps)) % len(grps)
							}

							rowAttrs := []style.Attr{
								style.Width(style.Fill), style.Padding(11, 15),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.Hover(style.Background(settingsGlassHoverBg(p))),
										p.TransitionAttr,
									)
								}),
							}
							if gk.narrow {
								rowAttrs = append(rowAttrs, style.Direction(style.Vertical), style.Align(style.Stretch), style.Gap(10))
							} else {
								rowAttrs = append(rowAttrs, style.Align(style.Center), style.Gap(14))
							}
							rowEl := ui.Row().Key("quota-compact-row-" + rtID).Style(rowAttrs...)
							rowEl.OnHover(func(in bool) {
								if in {
									s.hoveredQuotaRT = rtID
									hoveredRTSig.Set(rtID)
								} else if hoveredRTSig.Peek() == rtID {
									s.hoveredQuotaRT = ""
									hoveredRTSig.Set("")
								}
							})
							rowEl.Children(func() {
								leftAttrs := []style.Attr{style.Gap(4), style.MinWidth(0)}
								if gk.narrow {
									leftAttrs = append(leftAttrs, style.Width(style.Fill))
								} else {
									leftAttrs = append(leftAttrs, style.Width(176), style.NoShrink(true))
								}
								ui.Column().Style(leftAttrs...).Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
										renderProviderBadge(it0, 22)
										ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
											ui.Text(func() string { return itemMemo.Get().Name }).Style(
												style.FontSize(13), style.FontWeight(640),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
												style.SingleLine(true), style.Ellipsis("…"),
											)
											subFn := func() string {
												it := itemMemo.Get()
												if it.Plan != "" {
													return it.Plan
												}
												return it.Email
											}
											ui.Show(func() bool { return subFn() != "" }, func() {
												ui.Text(subFn).Style(
													style.FontSize(10.5),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
													style.SingleLine(true), style.Ellipsis("…"),
												)
											})
										})
										if gk.narrow {
											ui.Dynamic(func() {
												p := s.pal()
												it := itemMemo.Get()
												txt, fg := it.StatusText, it.StatusFg
												grps := groupQuotaBuckets(it.Buckets)
												if len(grps) > 1 {
													gi := activeGroupIdxFn()
													txt, fg, _ = s.quotaStatusForBuckets(p, grps[gi].Buckets, it.QuotaNote)
												}
												nebulaStatusPill(txt, fg)
											})
										}
									})
									if multiGroup {
										grpBtn := ui.ButtonBase().Key("quota-compact-grp-"+rtID).
											Label(func() string {
												_ = rx.language.Get()
												return s.tr("Switch quota group") + " " + itemMemo.Get().Name
											}).
											Style(
												style.Height(20), style.Padding(0, 7), style.Gap(4), style.Radius(999),
												style.Align(style.Center), style.BorderWidth(1), style.Cursor(style.CursorPointer),
												style.Dynamic(func() style.Attr {
													p := s.pal()
													return style.Of(
														style.Background(settingsGlassTint(p, 0.46, 0.34)),
														style.BorderColor(p.BorderSubtle),
														style.Hover(
															style.Background(p.Accent.Alpha(0.12)),
															style.BorderColor(p.Accent.Alpha(0.32)),
														),
														p.TransitionAttr,
													)
												}),
											)
										grpBtn.Children(func() {
											ui.Text(func() string {
												_ = rx.language.Get()
												grps := groupQuotaBuckets(itemMemo.Get().Buckets)
												if len(grps) == 0 {
													return ""
												}
												gi := activeGroupIdxFn()
												lbl := s.tr(grps[gi].Name)
												if lbl == "" {
													lbl = s.tr("Default")
												}
												return fmt.Sprintf("%s %d/%d", lbl, gi+1, len(grps))
											}).Style(
												style.FontSize(10), style.FontWeight(560), style.FontFeatures("tnum"),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
												style.SingleLine(true), style.Ellipsis("…"),
											)
											ui.Icon(kubai.ChevronRight()).Style(
												style.FontSize(10),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.NoShrink(true),
											)
										}).OnClick(func() {
											grps := groupQuotaBuckets(itemMemo.Peek().Buckets)
											if len(grps) <= 1 {
												return
											}
											cur := 0
											if s.quotaCardGroupIdx != nil {
												cur = s.quotaCardGroupIdx[rtID]
											}
											if s.quotaCardGroupIdx == nil {
												s.quotaCardGroupIdx = make(map[string]int)
											}
											s.quotaCardGroupIdx[rtID] = ((cur+1)%len(grps) + len(grps)) % len(grps)
											groupRevSig.Set(groupRevSig.Peek() + 1)
										})
									}
								})

								// Middle: All windows side-by-side
								ui.Dynamic(func() {
									it := itemMemo.Get()
									grps := groupQuotaBuckets(it.Buckets)
									shownBuckets := it.PrimaryBuckets
									if len(grps) > 1 {
										shownBuckets = grps[activeGroupIdxFn()].Buckets
									} else if len(shownBuckets) == 0 {
										shownBuckets = it.Buckets
									}
									now := viewCtx.Now()
									wrapAttrs := []style.Attr{style.Grow(1), style.MinWidth(0), style.Gap(10), style.Align(style.Center)}
									if gk.narrow || len(shownBuckets) > 3 {
										wrapAttrs = append(wrapAttrs, style.Wrap(true))
									}
									ui.Row().Style(wrapAttrs...).Children(func() {
										for bi, bk := range shownBuckets {
											bIdx := bi
											b := bk
											rem := quotaRemainingPct(b)
											winLbl := s.formatBucketWindowLabel(b)
											resetStr := s.formatResetCountdown(b.ResetsAt, now)
											cell := ui.Column().Key(fmt.Sprintf("cmp-b-%s-%d", rtID, bIdx)).Style(
												style.Grow(1), style.Basis(0), style.MinWidth(112),
												style.Padding(7, 10), style.Gap(4), style.Radius(9), style.BorderWidth(1),
												style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.34, 0.28) })),
												style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
											)
											cell.Children(func() {
												ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(6)).Children(func() {
													ui.Text(winLbl).Style(
														style.FontSize(11), style.FontWeight(560),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
														style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
													)
													ui.Text(fmt.Sprintf("%.0f%%", math.Round(rem))).Style(
														style.Font(func() string { return s.pal().CodeFont }),
														style.FontFeatures("tnum"), style.FontSize(11.5), style.FontWeight(680),
														style.TextColor(s.palColor(func(p palette) style.Color { return hudHealthColor(p, rem) })),
														style.SingleLine(true), style.NoShrink(true),
													)
												})
												animatedFluidFuelBarReactive(
													fmt.Sprintf("cmp-bar-%s-%d", rtID, bIdx), 4.5,
													func() float32 { return float32(rem) },
													rev.EnterAt.Get,
													stagger+time.Duration(bIdx)*25*time.Millisecond,
													func() style.Color { return hudHealthColor(s.pal(), rem) },
													trackColFn,
													prefersReducedMotion,
												)
												if resetStr != "" {
													ui.Text(resetStr).Style(
														style.FontSize(10), style.FontFeatures("tnum"),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
														style.SingleLine(true), style.Ellipsis("…"),
													)
												}
											})
										}
									})
								})

								if !gk.narrow {
									ui.Column().Style(style.Width(100), style.Align(style.End), style.Gap(4), style.NoShrink(true)).Children(func() {
										ui.Dynamic(func() {
											p := s.pal()
											it := itemMemo.Get()
											txt, fg := it.StatusText, it.StatusFg
											grps := groupQuotaBuckets(it.Buckets)
											if len(grps) > 1 {
												gi := activeGroupIdxFn()
												txt, fg, _ = s.quotaStatusForBuckets(p, grps[gi].Buckets, it.QuotaNote)
											}
											nebulaStatusPill(txt, fg)
										})
										ui.Show(func() bool { return itemMemo.Get().Credits != "" }, func() {
											ui.Text(func() string { return itemMemo.Get().Credits }).Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontFeatures("tnum"), style.FontSize(10),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true), style.Ellipsis("…"),
											)
										})
										ui.Show(func() bool {
											it := itemMemo.Get()
											return it.Credits == "" && it.ResetCredits > 0
										}, func() {
											ui.Text(func() string {
												_ = rx.language.Get()
												rc := itemMemo.Get().ResetCredits
												if s.isZH() {
													return fmt.Sprintf("可用 %d 次", rc)
												}
												return fmt.Sprintf("%d resets", rc)
											}).Style(
												style.FontSize(10), style.FontFeatures("tnum"),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
												style.SingleLine(true),
											)
										})
									})
								}
							})
						}

						for _, ei0 := range d0.shownErrors {
							if rowIdx > 0 {
								ui.Box().Style(
									style.Width(style.Fill), style.Height(1),
									style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
								)
							}
							rowIdx++
							pid := ei0.ProviderID
							errMemo := ui.NewMemo(func() app.ProviderQuotaInfo {
								if e, ok := findErr(pid); ok {
									return e
								}
								return ei0
							})
							ui.Row().Key("quota-compact-err-"+pid).Style(style.Width(style.Fill), style.Padding(10, 15), style.Gap(10), style.Align(style.Center)).Children(func() {
								ui.Dynamic(func() {
									ei := errMemo.Get()
									s.mpBrandTileNamed(s.pal(), ei.ProviderID, ei.ProviderName, 22, "")
								})
								ui.Text(func() string { return errMemo.Get().ProviderName }).Style(
									style.FontSize(13), style.FontWeight(620),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								)
								ui.Show(func() bool { return errMemo.Get().Plan != "" }, func() {
									ui.Text(func() string { return errMemo.Get().Plan }).Style(
										style.FontSize(10.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})
								ui.Text(func() string {
									_ = rx.language.Get()
									return s.tr(errMemo.Get().Error)
								}).Style(
									style.FontSize(11.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
									style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
								)
								ui.Dynamic(func() {
									_ = rx.language.Get()
									settingsGlassButton(s.pal(), "quota-cmp-err-cfg-"+pid, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
										s.selectModelProvider(pid)
										s.openSettings(10, "")
									})
								})
							})
						}

						for _, cp0 := range d0.customProviders {
							if rowIdx > 0 {
								ui.Box().Style(
									style.Width(style.Fill), style.Height(1),
									style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
								)
							}
							rowIdx++
							rtID := cp0.rt
							provMemo := ui.NewMemo(func() connectedNoQuota {
								if cp, ok := findCustom(rtID); ok {
									return cp
								}
								return cp0
							})
							probingRT := func() bool { _ = rx.probesRev.Get(); return s.isProbingRuntime(rtID) }
							manualRefresh := domain.RuntimeSupportsManualQuotaRefresh(rtID)
							ui.Row().Key("quota-compact-custom-"+rtID).Style(style.Width(style.Fill), style.Padding(10, 15), style.Gap(10), style.Align(style.Center)).Children(func() {
								ui.Dynamic(func() { agentTileBadge(rtID, s.pal().Dark, 22, false) })
								ui.Text(runtimeName(rtID)).Style(
									style.FontSize(13), style.FontWeight(620),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								)
								ui.Text(func() string {
									_ = rx.language.Get()
									if probingRT() {
										return s.queryingQuotaLabel()
									}
									if sub := provMemo.Get().plan; sub != "" {
										return sub
									}
									return s.tr("Connected · No quota buckets")
								}).Style(
									style.FontSize(11.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
								)
								if manualRefresh {
									ui.Dynamic(func() {
										_ = rx.language.Get()
										settingsGlassButton(s.pal(), "quota-cmp-check-"+rtID, s.tr("Check quota"), kubai.RefreshCw(), true, probingRT(), false, func() {
											s.probeManualQuota(rtID)
										})
									})
								}
								ui.Dynamic(func() {
									_ = rx.language.Get()
									settingsGlassButton(s.pal(), "quota-cmp-cfg-"+rtID, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
										s.openSettings(1, rtID)
									})
								})
							})
						}
					})
					return
				}

				// 2. Nebula Uniform Equal-Width Cockpit Card Grid
				if gk.nebula {
					cols := min(d0.totalCards, 3)
					if gk.narrow || d0.totalCards <= 1 {
						cols = 1
					} else if d0.totalCards == 4 {
						cols = 2
					}
					denseGrid := d0.totalCards >= 4 && cols >= 3
					cardRenderers := make([]func(bool), 0, d0.totalCards)

					for idx, it0 := range d0.items {
						cardIdx := idx
						initItem := it0
						rtID := it0.Runtime
						cardRenderers = append(cardRenderers, func(fullWidth bool) {
							itemMemo := ui.NewMemoFunc(func() providerQuotaOverview {
								if it, ok := findItem(rtID); ok {
									return it
								}
								return initItem
							}, nil)
							probingRT := func() bool { _ = rx.probesRev.Get(); return s.isProbingRuntime(rtID) }
							rev := s.trackQuotaReveal(
								func() bool { return len(itemMemo.Get().Buckets) > 0 },
								probingRT,
								prefersReducedMotion,
								cockpitEnteredSig.Get,
							)
							stagger := time.Duration(cardIdx) * 45 * time.Millisecond

							initGroups := groupQuotaBuckets(initItem.Buckets)
							multiGroup := len(initGroups) > 1
							groupCount := len(initGroups)

							activeGroupIdxFn := func() int {
								_ = groupRevSig.Get()
								_ = rx.usageRev.Get()
								_ = rx.probesRev.Get()
								grps := groupQuotaBuckets(itemMemo.Get().Buckets)
								if len(grps) <= 1 {
									return 0
								}
								gi := 0
								if s.quotaCardGroupIdx != nil {
									gi = s.quotaCardGroupIdx[rtID]
								}
								return ((gi % len(grps)) + len(grps)) % len(grps)
							}

							type activeGroupView struct {
								name    string
								buckets []agent.QuotaBucket
								status  string
								fg      style.Color
							}
							groupViewMemo := ui.NewMemoFunc(func() activeGroupView {
								p := s.pal()
								it := itemMemo.Get()
								grps := groupQuotaBuckets(it.Buckets)
								if len(grps) > 1 {
									gi := activeGroupIdxFn()
									grp := grps[gi]
									stTxt, stFg, _ := s.quotaStatusForBuckets(p, grp.Buckets, it.QuotaNote)
									return activeGroupView{name: grp.Name, buckets: grp.Buckets, status: stTxt, fg: stFg}
								}
								bks := it.PrimaryBuckets
								if len(bks) == 0 {
									bks = it.Buckets
								}
								return activeGroupView{buckets: bks, status: it.StatusText, fg: it.StatusFg}
							}, nil)

							anyGroupHasReset := false
							if multiGroup {
								now := viewCtx.Now()
								for _, g := range initGroups {
									for bi, gb := range g.Buckets {
										if bi >= 3 {
											break
										}
										if s.formatResetCountdown(gb.ResetsAt, now) != "" {
											anyGroupHasReset = true
											break
										}
									}
									if anyGroupHasReset {
										break
									}
								}
							}

							cardHoveredSig := ui.NewSignal(false)
							cardPadV, cardPadH := float32(14), float32(16)
							if denseGrid {
								cardPadV, cardPadH = 12, 14
							}

							baseAttrs := []style.Attr{
								style.Padding(cardPadV, cardPadH), style.Gap(11), style.Radius(14),
								style.Overflow(style.Clip), style.BorderWidth(1),
								ui.LiveOpacity(func() float32 {
									rp := rev.RevealProg.Get()
									if rp >= 0.999 {
										return 1
									}
									return 0.22 + 0.78*rp
								}),
								ui.LivePose(func() style.Transform {
									rp := rev.RevealProg.Get()
									if rp >= 0.999 {
										return style.Transform{}
									}
									return style.Transform{Y: (1 - rp) * 8}
								}),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									rm := prefersReducedMotion()
									hovBorder := p.Accent.Alpha(0.50)
									hovShadow := p.Accent.Alpha(0.10)
									if multiGroup {
										hovBorder = p.Accent.Alpha(0.56)
										hovShadow = p.Accent.Alpha(0.12)
									}
									return style.Of(
										style.BorderColor(settingsGlassCardBorder(p)),
										style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
										style.Hover(
											style.BorderColor(hovBorder),
											style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 16, Spread: 0, Color: hovShadow}),
										),
										s.withEnterMotion(p.TransitionAttr, rm, style.Opacity(0), style.Scale(0.975), style.Y(6)),
									)
								}),
							}
							if !fullWidth {
								baseAttrs = append(baseAttrs, style.Grow(1), style.Basis(0), style.MinWidth(0))
							} else {
								baseAttrs = append(baseAttrs, style.Width(style.Fill))
							}

							var card ui.Element
							if multiGroup {
								card = ui.ButtonBase().Key("quota-cockpit-card-"+rtID).
									Label(func() string {
										_ = rx.language.Get()
										return s.tr("Switch quota group") + " " + itemMemo.Get().Name
									}).
									Style(append([]style.Attr{
										style.Direction(style.Vertical), style.Align(style.Stretch),
										style.Justify(style.Start), style.Cursor(style.CursorPointer),
									}, baseAttrs...)...)
							} else {
								card = ui.Column().Key("quota-cockpit-card-" + rtID).Style(baseAttrs...)
							}
							card.MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })
							card.OnHover(func(in bool) {
								cardHoveredSig.Set(in)
								if in {
									s.hoveredQuotaRT = rtID
									hoveredRTSig.Set(rtID)
								} else if hoveredRTSig.Peek() == rtID {
									s.hoveredQuotaRT = ""
									hoveredRTSig.Set("")
								}
							})

							rmInit := ui.Untrack(prefersReducedMotion)
							instInit := s.themeWaveActivePeek()

							card.Children(func() {
								hdrCol := ui.Column().Key("neb-hdr-" + rtID).Style(style.Width(style.Fill))
								hdrCol.Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
										renderProviderBadge(initItem, 22)
										ui.Text(func() string { return itemMemo.Get().Name }).Style(
											style.FontSize(13.5), style.FontWeight(650),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true),
										)
										subFn := func() string {
											it := itemMemo.Get()
											if it.Plan != "" {
												return it.Plan
											}
											return it.Email
										}
										ui.Show(func() bool { return subFn() != "" }, func() {
											ui.Text(subFn).Style(
												style.FontSize(11),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
											)
										}, func() {
											ui.Spacer()
										})
										ui.Dynamic(func() {
											gv := groupViewMemo.Get()
											nebulaStatusPill(gv.status, gv.fg)
										})
									})
									s.quotaQueryShimmerBarOn(s.pal, "neb-card-shimmer-"+rtID, probingRT, prefersReducedMotion, 8, 0)
								})

								initShown := groupViewMemo.Peek().buckets
								if len(initShown) >= 4 {
									// 4+ ungrouped buckets: 2-column horizontal fuel-bar tiles
									ui.Dynamic(func() {
										bks := groupViewMemo.Get().buckets
										now := viewCtx.Now()
										ui.Column().Style(style.Width(style.Fill), style.Grow(1), style.Gap(7), style.Padding(2, 0)).Children(func() {
											for start := 0; start < len(bks); start += 2 {
												ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Stretch)).Children(func() {
													for col := 0; col < 2; col++ {
														bi := start + col
														if bi >= len(bks) {
															ui.Box().Style(style.Grow(1), style.Basis(0))
															continue
														}
														b := bks[bi]
														rem := quotaRemainingPct(b)
														winLbl := s.formatBucketWindowLabel(b)
														resetStr := s.formatResetCountdown(b.ResetsAt, now)
														ui.Column().Style(
															style.Grow(1), style.Basis(0), style.MinWidth(0),
															style.Padding(7, 9), style.Gap(4), style.Radius(9), style.BorderWidth(1),
															style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.34, 0.28) })),
															style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
														).Children(func() {
															ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(4)).Children(func() {
																ui.Text(winLbl).Style(
																	style.FontSize(10.5), style.FontWeight(560),
																	style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
																	style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
																)
																ui.Text(fmt.Sprintf("%.0f%%", math.Round(rem))).Style(
																	style.Font(func() string { return s.pal().CodeFont }),
																	style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(660),
																	style.TextColor(s.palColor(func(p palette) style.Color { return hudHealthColor(p, rem) })),
																	style.SingleLine(true), style.NoShrink(true),
																)
															})
															animatedFluidFuelBarReactive(
																fmt.Sprintf("neb-bar-%s-%d", rtID, bi), 4.5,
																func() float32 { return float32(rem) },
																rev.EnterAt.Get,
																stagger+time.Duration(bi)*30*time.Millisecond,
																func() style.Color { return hudHealthColor(s.pal(), rem) },
																trackColFn,
																prefersReducedMotion,
															)
															if resetStr != "" {
																ui.Text(resetStr).Style(
																	style.FontSize(9.5), style.FontFeatures("tnum"),
																	style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
																	style.SingleLine(true), style.Ellipsis("…"),
																)
															}
														})
													}
												})
											}
										})
									})
								} else {
									// 1-3 continuously-mounted reactive arc dials (never unmounted on group toggle!)
									dialCount := len(initShown)
									isTriple := dialCount == 3
									dialSize := float32(96)
									dialStroke := float32(7)
									pctFont := float32(19)
									winFont := float32(10.5)
									dialGap := float32(10)
									switch {
									case isTriple && cols >= 3:
										dialSize, dialStroke, pctFont, winFont, dialGap = 74, 5.8, 15.5, 9.5, 6
									case isTriple:
										dialSize, dialStroke, pctFont, winFont, dialGap = 80, 6.2, 16.5, 10, 8
									case denseGrid:
										dialSize, dialStroke, pctFont, winFont, dialGap = 84, 6.4, 17, 10, 8
									}

									ui.Row().Style(
										style.Width(style.Fill), style.Grow(1), style.Justify(style.SpaceEvenly),
										style.Align(style.Center), style.Gap(dialGap), style.Padding(4, 0),
									).Children(func() {
										for bi := 0; bi < dialCount; bi++ {
											bIdx := bi
											bucketFn := func() (agent.QuotaBucket, bool) {
												bks := groupViewMemo.Get().buckets
												if bIdx >= len(bks) {
													return agent.QuotaBucket{}, false
												}
												return bks[bIdx], true
											}
											remFn := func() float32 {
												b, ok := bucketFn()
												if !ok {
													return 0
												}
												return float32(quotaRemainingPct(b))
											}
											dialColFn := func() style.Color {
												return hudHealthColor(s.pal(), float64(remFn()))
											}
											winLblFn := func() string {
												_ = rx.language.Get()
												b, ok := bucketFn()
												if !ok {
													return ""
												}
												return s.formatBucketWindowLabel(b)
											}
											resetStrFn := func() string {
												_ = rx.language.Get()
												b, ok := bucketFn()
												if !ok {
													return ""
												}
												now := viewCtx.Now()
												return s.formatResetCountdown(b.ResetsAt, now)
											}
											delayFn := func() time.Duration {
												ea := rev.EnterAt.Get()
												now := viewCtx.Now()
												if !ea.IsZero() && now.Sub(ea) < 900*time.Millisecond {
													return stagger + time.Duration(bIdx)*40*time.Millisecond
												}
												return time.Duration(bIdx) * 35 * time.Millisecond
											}

											colGap := float32(8)
											if isTriple {
												colGap = 5
											}
											dialColWrap := ui.Column().Style(style.Align(style.Center), style.Gap(colGap))
											dialColWrap.Children(func() {
												cockpitArcGaugeReactive(
													fmt.Sprintf("neb-dial-%s-%d", rtID, bIdx),
													dialSize, dialStroke,
													remFn,
													rev.EnterAt.Get,
													delayFn,
													dialColFn,
													trackColFn,
													prefersReducedMotion,
													func() {
														ui.Column().Style(style.Align(style.Center), style.Gap(1)).Children(func() {
															applyNumericContentTransition(
																ui.Text(func() string { return fmt.Sprintf("%.0f%%", math.Round(float64(remFn()))) }).
																	Key(fmt.Sprintf("neb-dial-pct-%s-%d", rtID, bIdx)).Style(
																	style.FontSize(pctFont), style.FontWeight(700), style.FontFeatures("tnum"),
																	style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
																	style.SingleLine(true),
																),
																rmInit, instInit,
															)
															applySummaryTextTransition(
																ui.Text(winLblFn).Key(fmt.Sprintf("neb-dial-win-%s-%d", rtID, bIdx)).Style(
																	style.FontSize(winFont),
																	style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
																	style.SingleLine(true),
																),
																rmInit, instInit,
															)
														})
													},
												)
												if isTriple {
													ui.Dynamic(func() {
														_ = rx.language.Get()
														b, ok := bucketFn()
														if !ok {
															return
														}
														now := viewCtx.Now()
														etaShort := s.formatResetEtaShort(b.ResetsAt, now)
														dateShort := s.formatCompactResetLabel(b.ResetsAt, now)
														if etaShort != "" || dateShort != "" {
															ui.Column().Style(style.Align(style.Center), style.Gap(1)).Children(func() {
																if dateShort != "" {
																	ui.Text(dateShort).Style(
																		style.FontSize(10), style.FontFeatures("tnum"),
																		style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
																		style.SingleLine(true),
																	)
																}
																if etaShort != "" && etaShort != dateShort {
																	ui.Text(etaShort).Style(
																		style.FontSize(9.5), style.FontFeatures("tnum"),
																		style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
																		style.SingleLine(true),
																	)
																}
															})
														} else if anyGroupHasReset {
															ui.Box().Style(style.Height(26))
														}
													})
												} else {
													ui.Show(func() bool { return resetStrFn() != "" }, func() {
														ui.Text(resetStrFn).Style(
															style.FontSize(10.5), style.FontFeatures("tnum"),
															style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
															style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(148),
														)
													}, func() {
														if anyGroupHasReset {
															ui.Box().Style(style.Height(15))
														}
													})
												}
											})
											if isTriple {
												overlay.Tooltip(dialColWrap, func() string {
													rs := resetStrFn()
													if rs == "" {
														return ""
													}
													return winLblFn() + " · " + rs
												}, overlay.TooltipProps{})
											}
										}
									})
								}

								// Footer: Multi-group indicator dots pill + credits / reset credits
								showFooter := func() bool {
									if multiGroup {
										return true
									}
									it := itemMemo.Get()
									return it.Credits != "" || it.ResetCredits > 0
								}
								ui.Show(showFooter, func() {
									ui.Row().Style(
										style.Width(style.Fill), style.Justify(style.Center),
										style.Align(style.Center), style.Gap(6), style.Wrap(true),
									).Children(func() {
										if multiGroup {
											const (
												dotActiveW   = float32(12)
												dotInactiveW = float32(4)
												dotGap       = float32(3)
												dotH         = float32(4)
											)
											dotAnim := ui.Animation{Duration: hudDotAnimDur, Ease: motion.SoftEase}
											initIdx := ui.Untrack(activeGroupIdxFn)
											dotWidthAnims := make([]*ui.Animated, groupCount)
											dotActiveAnims := make([]*ui.Animated, groupCount)
											for gi := 0; gi < groupCount; gi++ {
												tw, ta := dotInactiveW, float32(0)
												if gi == initIdx {
													tw, ta = dotActiveW, 1
												}
												dotWidthAnims[gi] = ui.NewAnimated(tw, dotAnim)
												dotActiveAnims[gi] = ui.NewAnimated(ta, dotAnim)
											}
											dotsWatchInit := false
											ui.Watch(activeGroupIdxFn, func(curIdx, _ int) {
												if !dotsWatchInit {
													dotsWatchInit = true
													return
												}
												instant := ui.Untrack(prefersReducedMotion) || s.themeWaveActivePeek()
												for gi := 0; gi < groupCount; gi++ {
													tw, ta := dotInactiveW, float32(0)
													if gi == curIdx {
														tw, ta = dotActiveW, 1
													}
													if instant {
														dotWidthAnims[gi].Jump(tw)
														dotActiveAnims[gi].Jump(ta)
													} else {
														dotWidthAnims[gi].Animate(tw, dotAnim)
														dotActiveAnims[gi].Animate(ta, dotAnim)
													}
												}
											})

											ui.Row().Key("quota-group-pill-"+rtID).Style(
												style.Height(22), style.Padding(0, 9), style.Gap(6), style.Radius(999),
												style.Align(style.Center), style.MaxWidth(280), style.BorderWidth(1),
												style.Dynamic(func() style.Attr {
													p := s.pal()
													if cardHoveredSig.Get() {
														return style.Of(
															style.Background(p.Accent.Alpha(0.12)),
															style.BorderColor(p.Accent.Alpha(0.32)),
															p.TransitionAttr,
														)
													}
													return style.Of(
														style.Background(settingsGlassTint(p, 0.46, 0.34)),
														style.BorderColor(settingsGlassCardBorder(p)),
														p.TransitionAttr,
													)
												}),
											).Children(func() {
												applySummaryTextTransition(
													ui.Text(func() string {
														_ = rx.language.Get()
														lbl := s.tr(groupViewMemo.Get().name)
														if lbl == "" {
															return s.tr("Default")
														}
														return lbl
													}).Key("quota-grp-lbl-"+rtID).Style(
														style.FontSize(10.5), style.FontWeight(580),
														style.TextColor(func() style.Color {
															p := s.pal()
															if cardHoveredSig.Get() {
																return p.Accent
															}
															return p.TextMuted
														}),
														style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
													),
													rmInit, instInit,
												)

												totalDotsW := dotActiveW + float32(groupCount-1)*(dotInactiveW+dotGap)
												dotsBox := ui.Box().Key("quota-group-dots-"+rtID).Style(
													style.Width(totalDotsW), style.Height(dotH), style.NoShrink(true),
												)
												ui.Effect(func() {
													curIdx := activeGroupIdxFn()
													rm := prefersReducedMotion()
													_ = s.pal()
													widths := make([]float32, groupCount)
													inFlight := false
													for gi := 0; gi < groupCount; gi++ {
														widths[gi] = dotWidthAnims[gi].Get()
														_ = dotActiveAnims[gi].Get()
														if !dotWidthAnims[gi].Settled() || !dotActiveAnims[gi].Settled() {
															inFlight = true
														}
													}
													emitHUDContinuity("quota-group-dots-"+rtID, hudContinuitySnapshot{
														Value:        float32(curIdx),
														Target:       float32(curIdx),
														Values:       widths,
														InFlight:     inFlight,
														ReduceMotion: rm,
													})
													dotsBox.Repaint()
												})
												dotsBox.Draw(func(pt *ui.Painter, r ui.Rect) {
													p := s.palPeek()
													inactiveDotCol := p.TextSubtle.Alpha(0.35)
													activeDotCol := p.Accent
													var sumW float32
													for gi := 0; gi < groupCount; gi++ {
														sumW += max(float32(0), dotWidthAnims[gi].Peek())
													}
													availW := max(float32(0), r.W-float32(max(0, groupCount-1))*dotGap)
													scale := float32(1)
													if sumW > 0.1 {
														scale = availW / sumW
													}
													x := r.X
													for gi := 0; gi < groupCount; gi++ {
														w := max(float32(1), dotWidthAnims[gi].Peek()*scale)
														col := inactiveDotCol.Mix(activeDotCol, clamp01(dotActiveAnims[gi].Peek()))
														pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, col, r.H/2)
														x += w + dotGap
													}
												})

												applyNumericContentTransition(
													ui.Text(func() string {
														return fmt.Sprintf("%d/%d", activeGroupIdxFn()+1, groupCount)
													}).Key("quota-grp-idx-"+rtID).Style(
														style.FontSize(10), style.FontFeatures("tnum"),
														style.TextColor(func() style.Color {
															p := s.pal()
															if cardHoveredSig.Get() {
																return p.Accent
															}
															return p.TextSubtle
														}),
														style.SingleLine(true), style.NoShrink(true),
													),
													rmInit, instInit,
												)
												ui.Show(cardHoveredSig.Get, func() {
													ui.Text(s.trSig("Click to switch")).Style(
														style.FontSize(10), style.FontWeight(580),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
														style.SingleLine(true), style.NoShrink(true),
													)
												})
												ui.Icon(kubai.ChevronRight()).Style(
													style.FontSize(11),
													style.TextColor(func() style.Color {
														p := s.pal()
														if cardHoveredSig.Get() {
															return p.Accent
														}
														return p.TextSubtle
													}),
													style.NoShrink(true),
												)
											})
										}

										ui.Show(func() bool { return itemMemo.Get().Credits != "" }, func() {
											ui.Row().Style(
												style.Height(20), style.Padding(0, 8), style.Radius(999),
												style.Align(style.Center), style.BorderWidth(1),
												style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.46, 0.34) })),
												style.BorderColor(s.palColor(func(p palette) style.Color { return settingsGlassCardBorder(p) })),
											).Children(func() {
												ui.Text(func() string {
													_ = rx.language.Get()
													return s.formatQuotaCreditsLabel(itemMemo.Get().Credits)
												}).Style(
													style.FontSize(10.5), style.FontWeight(560), style.FontFeatures("tnum"),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
													style.SingleLine(true),
												)
											})
										})
										ui.Show(func() bool { return itemMemo.Get().ResetCredits > 0 }, func() {
											ui.Row().Style(
												style.Height(20), style.Padding(0, 8), style.Radius(999),
												style.Align(style.Center), style.BorderWidth(1),
												style.Background(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.10) })),
												style.BorderColor(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.22) })),
											).Children(func() {
												ui.Text(func() string {
													_ = rx.language.Get()
													rc := itemMemo.Get().ResetCredits
													if s.isZH() {
														return fmt.Sprintf("可用 %d 次", rc)
													}
													return fmt.Sprintf("%d resets", rc)
												}).Style(
													style.FontSize(10.5), style.FontWeight(560), style.FontFeatures("tnum"),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
													style.SingleLine(true),
												)
											})
										})
									})
								})
							})

							if multiGroup {
								card.OnClick(func() {
									grps := groupQuotaBuckets(itemMemo.Peek().Buckets)
									if len(grps) <= 1 {
										return
									}
									cur := 0
									if s.quotaCardGroupIdx != nil {
										cur = s.quotaCardGroupIdx[rtID]
									}
									if s.quotaCardGroupIdx == nil {
										s.quotaCardGroupIdx = make(map[string]int)
									}
									s.quotaCardGroupIdx[rtID] = ((cur+1)%len(grps) + len(grps)) % len(grps)
									groupRevSig.Set(groupRevSig.Peek() + 1)
								})
							}
						})
					}

					// Custom subscription providers with actionable auth/plan errors
					for _, ei0 := range d0.shownErrors {
						pid := ei0.ProviderID
						initErr := ei0
						cardRenderers = append(cardRenderers, func(fullWidth bool) {
							errMemo := ui.NewMemo(func() app.ProviderQuotaInfo {
								if e, ok := findErr(pid); ok {
									return e
								}
								return initErr
							})
							attrs := []style.Attr{
								style.Padding(14, 16), style.Gap(10), style.Radius(14),
								style.Overflow(style.Clip), style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.BorderColor(settingsGlassCardBorder(p)),
										style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
										s.withEnterMotion(p.TransitionAttr, prefersReducedMotion(), style.Opacity(0), style.Scale(0.975), style.Y(6)),
									)
								}),
							}
							if !fullWidth {
								attrs = append(attrs, style.Grow(1), style.Basis(0), style.MinWidth(0))
							} else {
								attrs = append(attrs, style.Width(style.Fill))
							}
							card := ui.Column().Key("quota-prov-err-" + pid).Style(attrs...).MaterialFunc(func() ui.Material {
								return settingsGlassCardMaterial(s.pal())
							})
							card.Children(func() {
								ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
									ui.Dynamic(func() {
										ei := errMemo.Get()
										s.mpBrandTileNamed(s.pal(), ei.ProviderID, ei.ProviderName, 22, "")
									})
									ui.Text(func() string { return errMemo.Get().ProviderName }).Style(
										style.FontSize(13.5), style.FontWeight(650),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true),
									)
									ui.Show(func() bool { return errMemo.Get().Plan != "" }, func() {
										ui.Text(func() string { return errMemo.Get().Plan }).Style(
											style.FontSize(11),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.SingleLine(true), style.Grow(1), style.MinWidth(0),
										)
									}, func() {
										ui.Spacer()
									})
									ui.Dynamic(func() {
										_ = rx.language.Get()
										nebulaStatusPill(s.tr("Attention"), s.pal().Warning)
									})
								})
								ui.Column().Style(
									style.Width(style.Fill), style.Grow(1), style.Align(style.Center),
									style.Justify(style.Center), style.Gap(10), style.Padding(12, 8),
								).Children(func() {
									ui.Icon(kubai.CircleAlert()).Style(
										style.FontSize(18),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
									)
									ui.Text(func() string {
										_ = rx.language.Get()
										return s.tr(errMemo.Get().Error)
									}).Style(
										style.FontSize(11.5), style.LineHeight(1.45),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.TextAlign(style.Center),
									)
									ui.Dynamic(func() {
										_ = rx.language.Get()
										ei := errMemo.Get()
										settingsGlassButton(s.pal(), "quota-err-cfg-"+pid, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
											s.selectModelProvider(pid)
											s.openSettings(10, "")
										}).Label(s.tr("Configure") + " " + ei.ProviderName)
									})
								})
							})
						})
					}

					// Connected subscription providers without buckets yet
					for _, cp0 := range d0.customProviders {
						rtID := cp0.rt
						initCP := cp0
						manualRefresh := domain.RuntimeSupportsManualQuotaRefresh(rtID)
						cardRenderers = append(cardRenderers, func(fullWidth bool) {
							provMemo := ui.NewMemo(func() connectedNoQuota {
								if cp, ok := findCustom(rtID); ok {
									return cp
								}
								return initCP
							})
							probingRT := func() bool { _ = rx.probesRev.Get(); return s.isProbingRuntime(rtID) }
							// Seed tracker with hasBuckets=false so transitioning to items later triggers a smooth arrival sweep.
							s.trackQuotaReveal(func() bool { return false }, probingRT, prefersReducedMotion, cockpitEnteredSig.Get)

							attrs := []style.Attr{
								style.Padding(14, 16), style.Gap(10), style.Radius(14),
								style.Overflow(style.Clip), style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.BorderColor(settingsGlassCardBorder(p)),
										style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
										style.Hover(style.BorderColor(p.BorderStrong)),
										s.withEnterMotion(p.TransitionAttr, prefersReducedMotion(), style.Opacity(0), style.Scale(0.975), style.Y(6)),
									)
								}),
							}
							if !fullWidth {
								attrs = append(attrs, style.Grow(1), style.Basis(0), style.MinWidth(0))
							} else {
								attrs = append(attrs, style.Width(style.Fill))
							}
							card := ui.Column().Key("quota-custom-" + rtID).Style(attrs...).MaterialFunc(func() ui.Material {
								return settingsGlassCardMaterial(s.pal())
							})
							card.Children(func() {
								hdrCol := ui.Column().Key("neb-custom-hdr-" + rtID).Style(style.Width(style.Fill))
								hdrCol.Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
										ui.Dynamic(func() { agentTileBadge(rtID, s.pal().Dark, 22, false) })
										ui.Text(runtimeName(rtID)).Style(
											style.FontSize(13.5), style.FontWeight(650),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true), style.Grow(1), style.MinWidth(0),
										)
										ui.Row().Style(
											style.Height(19), style.Padding(0, 8), style.Gap(4), style.Radius(999),
											style.Align(style.Center), style.BorderWidth(1),
											style.Dynamic(func() style.Attr {
												p := s.pal()
												if probingRT() {
													return style.Of(
														style.Background(p.Accent.Alpha(0.10)),
														style.BorderColor(p.Accent.Alpha(0.24)),
													)
												}
												return style.Of(
													style.Background(settingsGlassTint(p, 0.46, 0.36)),
													style.BorderColor(p.BorderSubtle),
												)
											}),
										).Children(func() {
											ui.Show(probingRT, func() {
												s.quotaSpinnerIcon(
													10,
													s.palColor(func(p palette) style.Color { return p.Accent }),
													probingRT, kubai.RefreshCw(), prefersReducedMotion,
												)
											})
											ui.Text(func() string {
												_ = rx.language.Get()
												if probingRT() {
													return s.queryingShortLabel()
												}
												return s.tr("Connected · No quota buckets")
											}).Style(
												style.FontSize(10),
												style.TextColor(func() style.Color {
													p := s.pal()
													if probingRT() {
														return p.Accent
													}
													return p.TextSubtle
												}),
												style.SingleLine(true),
											)
										})
									})
									s.quotaQueryShimmerBarOn(s.pal, "neb-custom-shimmer-"+rtID, probingRT, prefersReducedMotion, 8, 0)
								})
								ui.Column().Style(
									style.Width(style.Fill), style.Grow(1), style.Align(style.Center),
									style.Justify(style.Center), style.Gap(10), style.Padding(12, 8),
								).Children(func() {
									ui.Text(func() string {
										_ = rx.language.Get()
										prov := provMemo.Get()
										switch {
										case probingRT():
											return s.queryingQuotaLabel()
										case prov.plan != "" && manualRefresh:
											return prov.plan + " · " + s.tr("Quota syncs on startup and randomly as tasks progress.")
										case manualRefresh:
											return s.tr("Quota syncs on startup and randomly as tasks progress.")
										case prov.plan != "":
											return prov.plan
										case prov.endpoint != "":
											return s.tr("Custom endpoint") + " · " + prov.endpoint
										case prov.models > 0:
											return fmt.Sprintf("%d %s", prov.models, s.tr("models available"))
										default:
											return s.tr("Connected without quota")
										}
									}).Style(
										style.FontSize(11.5), style.LineHeight(1.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.TextAlign(style.Center),
									)
									ui.Show(func() bool {
										prov := provMemo.Get()
										return prov.unlimited || prov.credits != "" || prov.resetCredits > 0
									}, func() {
										ui.Row().Style(style.Width(style.Fill), style.Justify(style.Center), style.Align(style.Center), style.Gap(6), style.Wrap(true)).Children(func() {
											ui.Show(func() bool { return provMemo.Get().unlimited }, func() {
												ui.Row().Style(
													style.Height(20), style.Padding(0, 8), style.Radius(999),
													style.Align(style.Center),
													style.Background(s.palColor(func(p palette) style.Color { return p.SuccessSurface })),
												).Children(func() {
													ui.Text(s.trSig("Unlimited")).Style(
														style.FontSize(10.5), style.FontWeight(560),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })),
														style.SingleLine(true),
													)
												})
											}, func() {
												ui.Show(func() bool { return provMemo.Get().credits != "" }, func() {
													ui.Row().Style(
														style.Height(20), style.Padding(0, 8), style.Radius(999),
														style.Align(style.Center), style.BorderWidth(1),
														style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.46, 0.34) })),
														style.BorderColor(s.palColor(func(p palette) style.Color { return settingsGlassCardBorder(p) })),
													).Children(func() {
														ui.Text(func() string {
															_ = rx.language.Get()
															return s.formatQuotaCreditsLabel(provMemo.Get().credits)
														}).Style(
															style.FontSize(10.5), style.FontWeight(560), style.FontFeatures("tnum"),
															style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
															style.SingleLine(true),
														)
													})
												})
											})
											ui.Show(func() bool { return provMemo.Get().resetCredits > 0 }, func() {
												ui.Row().Style(
													style.Height(20), style.Padding(0, 8), style.Radius(999),
													style.Align(style.Center), style.BorderWidth(1),
													style.Background(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.10) })),
													style.BorderColor(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.22) })),
												).Children(func() {
													ui.Text(func() string {
														_ = rx.language.Get()
														rc := provMemo.Get().resetCredits
														if s.isZH() {
															return fmt.Sprintf("可用 %d 次", rc)
														}
														return fmt.Sprintf("%d resets", rc)
													}).Style(
														style.FontSize(10.5), style.FontWeight(560), style.FontFeatures("tnum"),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
														style.SingleLine(true),
													)
												})
											})
										})
									})
									ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Justify(style.Center), style.Wrap(true)).Children(func() {
										if manualRefresh {
											ui.Dynamic(func() {
												_ = rx.language.Get()
												pr := probingRT()
												chkLbl := s.tr("Check quota")
												if pr {
													chkLbl = s.queryingShortLabel()
												}
												settingsGlassButton(s.pal(), "quota-check-"+rtID, chkLbl, kubai.RefreshCw(), true, pr, false, func() {
													s.probeManualQuota(rtID)
												}).Label(s.tr("Check quota") + " " + runtimeName(rtID))
											})
										}
										ui.Dynamic(func() {
											_ = rx.language.Get()
											settingsGlassButton(s.pal(), "quota-cfg-"+rtID, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
												s.openSettings(1, rtID)
											}).Label(s.tr("Configure") + " " + runtimeName(rtID))
										})
									})
								})
							})
						})
					}

					ui.Column().Key("quota-cockpit-grid").Style(style.Width(style.Fill), style.Gap(12)).Children(func() {
						for rowStart := 0; rowStart < len(cardRenderers); rowStart += cols {
							rowEnd := min(rowStart+cols, len(cardRenderers))
							ui.Row().Key(fmt.Sprintf("quota-cockpit-row-%d", rowStart/cols)).
								Style(style.Width(style.Fill), style.Gap(12), style.Align(style.Stretch)).Children(func() {
								for ci := rowStart; ci < rowEnd; ci++ {
									cardRenderers[ci](cols == 1)
								}
								if cols > 1 {
									for pad := rowEnd - rowStart; pad < cols; pad++ {
										ui.Box().Style(style.Grow(1), style.Basis(0), style.MinWidth(0))
									}
								}
							})
						}
					})
					return
				}

				// 3. Classic Horizontal Quota Deck (non-Nebula themes)
				ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
					for idx, it0 := range d0.items {
						rtID := it0.Runtime
						itemMemo := ui.NewMemoFunc(func() providerQuotaOverview {
							if it, ok := findItem(rtID); ok {
								return it
							}
							return it0
						}, nil)
						s.quotaHorizontalDeckCard(itemMemo, idx, gk.narrow, cockpitEnteredSig.Get, hoveredRTSig, pinnedRTSig)
					}

					for _, ei0 := range d0.shownErrors {
						pid := ei0.ProviderID
						errMemo := ui.NewMemo(func() app.ProviderQuotaInfo {
							if e, ok := findErr(pid); ok {
								return e
							}
							return ei0
						})
						ui.Row().Key("quota-cls-err-"+pid).Style(
							style.Width(style.Fill), style.Padding(10, 14), style.Gap(10), style.Radius(14),
							style.Align(style.Center), style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.BorderColor(settingsGlassCardBorder(p)),
									style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
								)
							}),
						).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
							ui.Dynamic(func() {
								ei := errMemo.Get()
								s.mpBrandTileNamed(s.pal(), ei.ProviderID, ei.ProviderName, 20, "")
							})
							ui.Text(func() string { return errMemo.Get().ProviderName }).Style(
								style.FontSize(13), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true),
							)
							ui.Text(func() string {
								_ = rx.language.Get()
								return s.tr(errMemo.Get().Error)
							}).Style(
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
								style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
							)
							ui.Dynamic(func() {
								_ = rx.language.Get()
								settingsGlassButton(s.pal(), "quota-cls-err-cfg-"+pid, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
									s.selectModelProvider(pid)
									s.openSettings(10, "")
								})
							})
						})
					}

					// Compact connected-without-quota strip
					for _, cp0 := range d0.customProviders {
						rtID := cp0.rt
						provMemo := ui.NewMemo(func() connectedNoQuota {
							if cp, ok := findCustom(rtID); ok {
								return cp
							}
							return cp0
						})
						probingRT := func() bool { _ = rx.probesRev.Get(); return s.isProbingRuntime(rtID) }
						cardCol := ui.Column().Key("quota-custom-"+rtID).Style(
							style.Width(style.Fill), style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.BorderColor(settingsGlassCardBorder(p)),
									style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
									s.withEnterMotion(p.TransitionAttr, prefersReducedMotion(), style.Opacity(0), style.Scale(0.985), style.Y(6)),
								)
							}),
						).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })
						cardCol.Children(func() {
							rowAttrs := []style.Attr{style.Width(style.Fill), style.Padding(10, 14), style.Gap(10), style.Align(style.Center)}
							if gk.narrow {
								rowAttrs = append(rowAttrs, style.Wrap(true))
							}
							ui.Row().Style(rowAttrs...).Children(func() {
								runtimeLogo(rtID, 16)
								ui.Text(runtimeName(rtID)).Style(
									style.FontSize(13), style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								)
								ui.Row().Style(
									style.Height(20), style.Padding(0, 7), style.Gap(4), style.Radius(999),
									style.Align(style.Center), style.NoShrink(true),
									style.Background(s.palColor(func(p palette) style.Color { return p.SuccessSurface })),
								).Children(func() {
									ui.Box().Style(
										style.Width(5.5), style.Height(5.5), style.Radius(3),
										style.Background(s.palColor(func(p palette) style.Color { return p.Success })),
									)
									ui.Text(s.trSig("Ready")).Style(
										style.FontSize(10.5), style.FontWeight(580),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })),
										style.SingleLine(true),
									)
								})
								ui.Text(func() string {
									_ = rx.language.Get()
									prov := provMemo.Get()
									if probingRT() {
										return s.queryingQuotaLabel()
									}
									meta := prov.plan
									if prov.endpoint != "" {
										meta = s.tr("Custom endpoint") + " · " + prov.endpoint
									} else if meta == "" {
										meta = s.tr("Connected without quota")
									}
									if prov.note != "" {
										meta += " · " + s.tr(prov.note)
									}
									return meta
								}).Style(
									style.FontSize(11.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
								)
								ui.Show(func() bool { return provMemo.Get().models > 0 }, func() {
									ui.Text(func() string {
										_ = rx.language.Get()
										return fmt.Sprintf("%d %s", provMemo.Get().models, s.tr("models available"))
									}).Style(
										style.FontSize(11), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true), style.NoShrink(true),
									)
								})
								if domain.RuntimeSupportsManualQuotaRefresh(rtID) {
									chk := ui.ButtonBase().Key("quota-check-row-"+rtID).
										Label(func() string {
											_ = rx.language.Get()
											return s.tr("Check quota") + " " + runtimeName(rtID)
										}).
										Style(
											style.Height(24), style.Padding(0, 8), style.Gap(4), style.Radius(7),
											style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
											style.BorderWidth(1),
											ui.LiveOpacity(func() float32 {
												if probingRT() {
													return 0.84
												}
												return 1
											}),
											style.Dynamic(func() style.Attr {
												p := s.pal()
												return style.Of(
													style.Background(p.Accent.Alpha(0.10)),
													style.BorderColor(p.Accent.Alpha(0.24)),
													style.Hover(
														style.Background(p.Accent.Alpha(0.16)),
														style.BorderColor(p.Accent.Alpha(0.40)),
													),
													p.TransitionAttr,
												)
											}),
										)
									chk.Children(func() {
										s.quotaSpinnerIcon(
											10.5,
											s.palColor(func(p palette) style.Color { return p.Accent }),
											probingRT, kubai.RefreshCw(), prefersReducedMotion,
										)
										ui.Text(func() string {
											_ = rx.language.Get()
											if probingRT() {
												return s.queryingShortLabel()
											}
											return s.tr("Check quota")
										}).Style(
											style.FontSize(11), style.FontWeight(560),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
											style.SingleLine(true),
										)
									}).OnClick(func() {
										s.probeManualQuota(rtID)
									})
								}
								cfgLink := ui.ButtonBase().Key("quota-cfg-"+rtID).
									Label(func() string {
										_ = rx.language.Get()
										return s.tr("Configure") + " " + runtimeName(rtID)
									}).
									Style(
										style.Height(24), style.Padding(0, 8), style.Gap(3), style.Radius(7),
										style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
										style.BorderWidth(1),
										style.Dynamic(func() style.Attr {
											p := s.pal()
											return style.Of(
												style.Background(p.Surface),
												style.BorderColor(p.BorderSubtle),
												style.Hover(
													style.Background(p.SurfaceHover),
													style.BorderColor(p.Border),
												),
												p.TransitionAttr,
											)
										}),
									)
								cfgLink.Children(func() {
									ui.Text(s.trSig("Configure")).Style(
										style.FontSize(11), style.FontWeight(540),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true),
									)
									ui.Icon(kubai.ChevronRight()).Style(
										style.FontSize(11),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.NoShrink(true),
									)
								}).OnClick(func() {
									s.openSettings(1, rtID)
								})
							})
							s.quotaQueryShimmerBarOn(s.pal, "cls-custom-shimmer-"+rtID, probingRT, prefersReducedMotion, 0, 0)
						})
					}
				})
			})

			// Compact API Account Balances Strip (DeepSeek, SiliconFlow, Moonshot, OpenRouter pay-as-you-go)
			ui.Show(func() bool { return len(dashMemo.Get().shownBalances) > 0 }, func() {
				s.settingsProviderBalancesStrip(func() []app.ProviderQuotaInfo { return dashMemo.Get().shownBalances }, isNarrow)
			})

			// Animated Reset Schedule Disclosure
			s.animatedDisclosure("usage-reset-sched-fold", func() bool { return dashMemo.Get().hasResets }, prefersReducedMotion, func() {
				s.settingsResetSchedule(
					func() []providerQuotaOverview { return dashMemo.Get().items },
					isNarrow,
					cockpitEnteredSig.Get,
					hoveredRTSig,
					pinnedRTSig,
					schedDayFilterSig,
					schedHoveredDaySig,
					schedExpandedSig,
				)
			})
		})
	})
}

func (s *desktop) settingsProviderBalancesStrip(balancesFn func() []app.ProviderQuotaInfo, narrow func() bool) {
	c := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(c) }
	rx := s.rxInit()
	ui.Column().Key("api-balances-section").Style(style.Width(style.Fill), style.Gap(8), style.Padding(2, 0, 0, 0)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(7)).Children(func() {
			ui.Icon(kubai.Coins()).Style(
				style.FontSize(13.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				style.NoShrink(true),
			)
			ui.Text(s.trSig("API balances")).Style(
				style.FontSize(13.5), style.FontWeight(620),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true),
			)
			ui.Text(func() string { return fmt.Sprintf("%d", len(balancesFn())) }).Style(
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontFeatures("tnum"), style.FontSize(11),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.SingleLine(true),
			)
		})

		ui.Dynamic(func() {
			balances := balancesFn()
			if len(balances) == 0 {
				return
			}
			isN := narrow != nil && narrow()
			cols := min(len(balances), 3)
			if isN || len(balances) == 1 {
				cols = 1
			} else if len(balances) == 2 || len(balances) == 4 {
				cols = 2
			}
			ui.Column().Key("api-balances-grid").Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
				for start := 0; start < len(balances); start += cols {
					end := min(start+cols, len(balances))
					ui.Row().Key(fmt.Sprintf("api-bal-row-%d", start/cols)).Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
						for i := start; i < end; i++ {
							bal := balances[i]
							valColFn := func() style.Color {
								p := s.pal()
								switch bal.BalanceStatus {
								case "empty":
									return p.Danger
								case "low":
									return p.Warning
								default:
									return p.Text
								}
							}
							dotColFn := func() style.Color {
								p := s.pal()
								switch bal.BalanceStatus {
								case "empty":
									return p.Danger
								case "low":
									return p.Warning
								default:
									return p.Success
								}
							}
							btnAttrs := []style.Attr{
								style.Padding(11, 14), style.Gap(10), style.Radius(13),
								style.Overflow(style.Clip), style.Align(style.Center),
								style.BorderWidth(1), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.BorderColor(settingsGlassCardBorder(p)),
										style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
										style.Hover(
											style.BorderColor(p.Accent.Alpha(0.45)),
											style.Shadow(style.BoxShadow{X: 0, Y: 3, Blur: 14, Spread: 0, Color: p.Accent.Alpha(0.10)}),
										),
										s.withEnterMotion(p.TransitionAttr, prefersReducedMotion(), style.Opacity(0), style.Scale(0.98), style.Y(4)),
									)
								}),
							}
							if cols == 1 {
								btnAttrs = append(btnAttrs, style.Width(style.Fill))
							} else {
								btnAttrs = append(btnAttrs, style.Grow(1), style.Basis(0), style.MinWidth(0))
							}
							btn := ui.ButtonBase().Key("api-bal-card-"+bal.ProviderID).
								Label(bal.ProviderName+" "+bal.Balance).
								Style(btnAttrs...).
								MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })
							btn.Children(func() {
								ui.Dynamic(func() {
									s.mpBrandTileNamed(s.pal(), bal.ProviderID, bal.ProviderName, 26, "")
								})
								ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
									ui.Row().Style(style.Align(style.Center), style.Gap(5)).Children(func() {
										ui.Text(bal.ProviderName).Style(
											style.FontSize(12.5), style.FontWeight(620),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
										)
										if bal.Plan != "" && bal.Plan != "CNY" && bal.Plan != "USD" {
											ui.Text(func() string {
												_ = rx.language.Get()
												return s.tr(bal.Plan)
											}).Style(
												style.FontSize(10),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true), style.NoShrink(true),
											)
										}
									})
									if bal.BalanceSub != "" {
										ui.Text(func() string {
											_ = rx.language.Get()
											return s.tr(bal.BalanceSub)
										}).Style(
											style.FontSize(10.5), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.SingleLine(true), style.Ellipsis("…"),
										)
									}
								})
								ui.Row().Style(style.Align(style.Center), style.Gap(6), style.NoShrink(true)).Children(func() {
									ui.Box().Style(
										style.Width(6), style.Height(6), style.Radius(3),
										style.Background(dotColFn), style.NoShrink(true),
									)
									ui.Text(bal.Balance).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontFeatures("tnum"), style.FontSize(15), style.FontWeight(700),
										style.TextColor(valColFn), style.SingleLine(true),
									)
								})
							}).OnClick(func() {
								s.selectModelProvider(bal.ProviderID)
								s.openSettings(10, "")
							})
						}
						if cols > 1 {
							for pad := end - start; pad < cols; pad++ {
								ui.Box().Style(style.Grow(1), style.Basis(0), style.MinWidth(0))
							}
						}
					})
				}
			})
		})
	})
}

func (s *desktop) formatCompactResetLabel(unixSec int64, now time.Time) string {
	if unixSec <= 0 {
		return ""
	}
	d := time.Unix(unixSec, 0).Sub(now)
	if d <= 0 {
		if s.isZH() {
			return "即将刷新"
		}
		return "Soon"
	}
	loc := now.Location()
	if loc == nil {
		loc = time.Local
	}
	t := time.Unix(unixSec, 0).In(loc)
	localNow := now.In(loc)
	day0 := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, loc)
	dayT := time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, loc)
	dayDiff := int(math.Round(dayT.Sub(day0).Hours() / 24.0))
	if dayDiff == 0 {
		return t.Format("15:04")
	}
	if dayDiff == 1 {
		if s.isZH() {
			return "明天 " + t.Format("15:04")
		}
		return "Tom " + t.Format("15:04")
	}
	if dayDiff >= 7 || dayDiff < 0 {
		return t.Format("01/02")
	}
	if s.isZH() {
		weekdays := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
		return weekdays[t.Weekday()] + " " + t.Format("15:04")
	}
	return t.Format("Mon 15:04")
}

func (s *desktop) quotaHorizontalDeckCard(
	itemMemo *ui.Memo[providerQuotaOverview],
	idx int,
	narrow bool,
	cockpitEntered func() time.Time,
	hoveredRTSig, pinnedRTSig *ui.Signal[string],
) {
	viewCtx := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(viewCtx) }
	rx := s.rxInit()
	rtID := itemMemo.Peek().Runtime
	probingRT := func() bool { _ = rx.probesRev.Get(); return s.isProbingRuntime(rtID) }
	rev := s.trackQuotaReveal(
		func() bool { return len(itemMemo.Get().Buckets) > 0 },
		probingRT,
		prefersReducedMotion,
		cockpitEntered,
	)

	cardAnim := motion.Smooth(260 * time.Millisecond)
	cardAnim.Delay = time.Duration(idx) * 40 * time.Millisecond
	cardEnterAttr := style.Of(
		ui.Animate(&ui.Transition{
			Animation: cardAnim,
			Colors:    true,
		}),
		style.Enter(style.Opacity(0), style.Scale(0.985), style.Y(6)),
	)

	cardWrap := ui.Column().Key("quota-card-"+rtID).Style(
		style.Width(style.Fill), style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1),
		ui.LiveOpacity(func() float32 {
			rp := rev.RevealProg.Get()
			if rp >= 0.999 {
				return 1
			}
			return 0.22 + 0.78*rp
		}),
		ui.LivePose(func() style.Transform {
			rp := rev.RevealProg.Get()
			if rp >= 0.999 {
				return style.Transform{}
			}
			return style.Transform{Y: (1 - rp) * 8}
		}),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			activeTarget := hoveredRTSig.Get()
			if activeTarget == "" {
				activeTarget = pinnedRTSig.Get()
			}
			borderCol := settingsGlassCardBorder(p)
			if activeTarget != "" && activeTarget == rtID {
				borderCol = p.Accent.Alpha(0.62)
			}
			tr := cardEnterAttr
			if prefersReducedMotion() || s.themeWaveActive() {
				tr = instantTransitionAttr
			}
			return style.Of(
				style.BorderColor(borderCol),
				style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
				tr,
			)
		}),
	).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })
	cardWrap.OnHover(func(in bool) {
		if in {
			s.hoveredQuotaRT = rtID
			hoveredRTSig.Set(rtID)
		} else if hoveredRTSig.Peek() == rtID {
			s.hoveredQuotaRT = ""
			hoveredRTSig.Set("")
		}
	})

	trackColFn := func() style.Color {
		p := s.pal()
		if p.Dark {
			return p.BorderStrong.Alpha(0.55)
		}
		return p.BorderSubtle
	}
	stagger := time.Duration(idx) * 45 * time.Millisecond
	rmInit := ui.Untrack(prefersReducedMotion)
	instInit := s.themeWaveActivePeek()

	cardWrap.Children(func() {
		s.quotaQueryShimmerBarOn(s.pal, "deck-card-shimmer-"+rtID, probingRT, prefersReducedMotion, 0, 0)
		cardAttrs := []style.Attr{style.Width(style.Fill), style.Padding(14, 16)}
		if narrow {
			cardAttrs = append(cardAttrs, style.Direction(style.Vertical), style.Align(style.Stretch), style.Gap(12))
		} else {
			cardAttrs = append(cardAttrs, style.Align(style.Center), style.Gap(16))
		}
		ui.Row().Style(cardAttrs...).Children(func() {
			// Left Wing: Compact 270° Cockpit Mini-Arc + Provider Identity + Plan + Credits
			leftAttrs := []style.Attr{style.Align(style.Center), style.Gap(13)}
			if narrow {
				leftAttrs = append(leftAttrs, style.Width(style.Fill))
			} else {
				leftAttrs = append(leftAttrs, style.Width(226), style.NoShrink(true))
			}
			ui.Row().Style(leftAttrs...).Children(func() {
				cockpitArcGaugeReactive(
					"quota-arc-"+rtID, 62, 5.4,
					func() float32 { return float32(itemMemo.Get().MinRem) },
					rev.EnterAt.Get,
					func() time.Duration { return stagger },
					func() style.Color { return hudHealthColor(s.pal(), itemMemo.Get().MinRem) },
					trackColFn,
					prefersReducedMotion,
					func() {
						ui.Column().Style(style.Align(style.Center), style.Margin(3, 0, 0, 0)).Children(func() {
							applyNumericContentTransition(
								ui.Text(func() string { return fmt.Sprintf("%.0f%%", math.Round(itemMemo.Get().MinRem)) }).
									Key("quota-arc-pct-"+rtID).Style(
									style.FontSize(15.5), style.FontWeight(700), style.FontFeatures("tnum"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true),
								),
								rmInit, instInit,
							)
						})
					},
				)

				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
						runtimeLogo(rtID, 15.5)
						ui.Text(func() string { return itemMemo.Get().Name }).Style(
							style.FontSize(14), style.FontWeight(650),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
						)
					})
					ui.Row().Style(style.Align(style.Center), style.Gap(6), style.Wrap(true)).Children(func() {
						ui.Row().Style(
							style.Height(19), style.Padding(0, 7), style.Radius(999),
							style.Align(style.Center), style.NoShrink(true),
							style.Background(func() style.Color { return itemMemo.Get().StatusBg }),
						).Children(func() {
							ui.Text(func() string { return itemMemo.Get().StatusText }).Style(
								style.FontSize(10), style.FontWeight(580),
								style.TextColor(func() style.Color { return itemMemo.Get().StatusFg }),
								style.SingleLine(true),
							)
						})
						subFn := func() string {
							it := itemMemo.Get()
							if it.Plan != "" {
								return it.Plan
							}
							return it.Email
						}
						ui.Show(func() bool { return subFn() != "" }, func() {
							ui.Text(subFn).Style(
								style.FontSize(11),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true), style.Ellipsis("…"),
							)
						})
					})
					ui.Show(func() bool { return itemMemo.Get().Credits != "" }, func() {
						ui.Row().Style(style.Align(style.Center), style.Gap(4)).Children(func() {
							ui.Icon(kubai.Coins()).Style(
								style.FontSize(11),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
								style.NoShrink(true),
							)
							ui.Text(func() string {
								_ = rx.language.Get()
								return s.formatQuotaCreditsLabel(itemMemo.Get().Credits)
							}).Style(
								style.FontSize(11), style.FontWeight(560), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true), style.Ellipsis("…"),
							)
						})
					}, func() {
						ui.Text(func() string {
							_ = rx.language.Get()
							return fmt.Sprintf("%s %.0f%%", s.tr("Available"), math.Round(itemMemo.Get().MinRem))
						}).Style(
							style.FontSize(10.5), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true),
						)
					})
				})
			})

			if !narrow {
				ui.Box().Style(
					style.Width(1), style.Height(56),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					style.NoShrink(true),
				)
			} else {
				ui.Box().Style(
					style.Width(style.Fill), style.Height(1),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				)
			}

			// Right Wing: Zero-whitespace bucket matrix
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(8)).Children(func() {
				ui.Dynamic(func() {
					_ = rx.language.Get()
					item := itemMemo.Get()
					now := viewCtx.Now()
					if len(item.Buckets) == 1 {
						b := item.Buckets[0]
						rem := quotaRemainingPct(b)
						lbl := s.formatBucketWindowLabel(b)
						if b.Group != "" {
							lbl = s.tr(b.Group) + " · " + lbl
						}
						resetCountdown := s.formatResetEtaShort(b.ResetsAt, now)
						resetExact := s.formatResetMilestone(b.ResetsAt, now)

						ui.Column().Style(
							style.Width(style.Fill), style.Padding(10, 12), style.Gap(7), style.Radius(10),
							style.BorderWidth(1),
							style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.38, 0.32) })),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						).Children(func() {
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(8)).Children(func() {
								ui.Text(lbl).Style(
									style.FontSize(12.5), style.FontWeight(580),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
								)
								ui.Row().Style(style.Align(style.Center), style.Gap(6), style.NoShrink(true)).Children(func() {
									ui.Text(s.trSig("Available")).Style(
										style.FontSize(10.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
									ui.Text(fmt.Sprintf("%.0f%%", math.Round(rem))).Style(
										style.FontSize(13), style.FontWeight(680), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return hudHealthColor(p, rem) })),
										style.SingleLine(true),
									)
								})
							})
							animatedFluidFuelBarReactive(
								fmt.Sprintf("deck-bar-%s-0", rtID), 5.5,
								func() float32 { return float32(rem) },
								rev.EnterAt.Get,
								stagger+30*time.Millisecond,
								func() style.Color { return hudHealthColor(s.pal(), rem) },
								trackColFn,
								prefersReducedMotion,
							)
							if resetCountdown != "" || resetExact != "" || item.ResetCredits > 0 {
								ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(8)).Children(func() {
									ui.Text(resetCountdown).Style(
										style.FontSize(10.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
									ui.Row().Style(style.Align(style.Center), style.Gap(8), style.NoShrink(true)).Children(func() {
										if item.ResetCredits > 0 {
											rcTxt := fmt.Sprintf("%d resets", item.ResetCredits)
											if s.isZH() {
												rcTxt = fmt.Sprintf("可用 %d 次", item.ResetCredits)
											}
											ui.Row().Style(
												style.Height(18), style.Padding(0, 6), style.Radius(999),
												style.Align(style.Center),
												style.Background(s.palColor(func(p palette) style.Color { return p.SuccessSurface })),
											).Children(func() {
												ui.Text(rcTxt).Style(
													style.FontSize(10), style.FontWeight(580), style.FontFeatures("tnum"),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })),
													style.SingleLine(true),
												)
											})
										}
										if resetExact != "" {
											ui.Text(resetExact).Style(
												style.FontSize(10.5), style.FontFeatures("tnum"),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
												style.SingleLine(true),
											)
										}
									})
								})
							}
						})
						return
					}

					cols := 2
					if len(item.Buckets) == 3 && !narrow {
						cols = 3
					} else if narrow {
						cols = 1
					}
					for start := 0; start < len(item.Buckets); start += cols {
						ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Stretch)).Children(func() {
							for col := 0; col < cols; col++ {
								bi := start + col
								if bi >= len(item.Buckets) {
									ui.Box().Style(style.Grow(1), style.Basis(0))
									continue
								}
								b := item.Buckets[bi]
								rem := quotaRemainingPct(b)
								lbl := s.formatBucketWindowLabel(b)
								if b.Group != "" {
									lbl = s.tr(b.Group) + " · " + lbl
								}
								resetTxt := s.formatResetCountdown(b.ResetsAt, now)
								ui.Column().Style(
									style.Grow(1), style.Basis(0), style.MinWidth(0),
									style.Padding(8, 10), style.Gap(5), style.Radius(10), style.BorderWidth(1),
									style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.38, 0.32) })),
									style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
								).Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(6)).Children(func() {
										ui.Text(lbl).Style(
											style.FontSize(11.5), style.FontWeight(560),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
										)
										ui.Text(fmt.Sprintf("%.0f%%", math.Round(rem))).Style(
											style.FontSize(12), style.FontWeight(650), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return hudHealthColor(p, rem) })),
											style.SingleLine(true), style.NoShrink(true),
										)
									})
									animatedFluidFuelBarReactive(
										fmt.Sprintf("deck-bar-%s-%d", rtID, bi), 4.5,
										func() float32 { return float32(rem) },
										rev.EnterAt.Get,
										stagger+time.Duration(bi)*30*time.Millisecond,
										func() style.Color { return hudHealthColor(s.pal(), rem) },
										trackColFn,
										prefersReducedMotion,
									)
									if resetTxt != "" {
										ui.Text(resetTxt).Style(
											style.FontSize(10),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.SingleLine(true), style.Ellipsis("…"),
										)
									}
								})
							}
						})
					}
				})
			})
		})
	})
}

func (s *desktop) formatBucketShortTag(b agent.QuotaBucket) string {
	lbl := strings.ToLower(strings.TrimSpace(b.Label))
	switch {
	case b.WindowMinutes == 300 || lbl == "5h" || lbl == "5h window" || lbl == "rolling":
		return "5h"
	case b.WindowMinutes >= 28*24*60 || lbl == "30d" || strings.Contains(lbl, "month"):
		return "30d"
	case b.WindowMinutes == 10080 || lbl == "7d" || strings.Contains(lbl, "week"):
		return "7d"
	case b.WindowMinutes == 1440 || lbl == "24h" || lbl == "1d" || strings.Contains(lbl, "daily"):
		return "24h"
	default:
		if strings.TrimSpace(b.Label) != "" {
			return b.Label
		}
		return "—"
	}
}

func (s *desktop) formatResetEtaShort(unixSec int64, now time.Time) string {
	if unixSec <= 0 {
		return ""
	}
	d := time.Unix(unixSec, 0).Sub(now)
	if d <= 0 {
		if s.isZH() {
			return "即将刷新"
		}
		return "Soon"
	}
	hours := int(d.Hours())
	mins := int(d.Minutes()) % 60
	if hours >= 24 {
		days := hours / 24
		remH := hours % 24
		if remH > 0 {
			return fmt.Sprintf("%dd %dh", days, remH)
		}
		return fmt.Sprintf("%dd", days)
	}
	if hours > 0 {
		if mins > 0 {
			return fmt.Sprintf("%dh %dm", hours, mins)
		}
		return fmt.Sprintf("%dh", hours)
	}
	return fmt.Sprintf("%dm", max(mins, 1))
}

func (s *desktop) settingsResetSchedule(
	itemsFn func() []providerQuotaOverview,
	narrow func() bool,
	cockpitEntered func() time.Time,
	hoveredRTSig, pinnedRTSig *ui.Signal[string],
	schedDayFilterSig, schedHoveredDaySig *ui.Signal[int],
	schedExpandedSig *ui.Signal[bool],
) {
	viewCtx := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(viewCtx) }
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }
	lastDaySig := ui.NewSignal(1)
	ui.Watch(schedDayFilterSig.Get, func(df, _ int) {
		if df >= 1 && df <= 7 {
			lastDaySig.Set(df)
		}
	})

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
		Accent       style.Color
	}

	type schedData struct {
		now             time.Time
		dayStart        time.Time
		activeFilterRT  string
		allEvents       []resetEvent
		filteredEvents  []resetEvent
		byDay           [7][]resetEvent
		schedItems      []providerQuotaOverview
		effectiveDayFlt int
	}

	schedMemo := ui.NewMemoFunc(func() schedData {
		p := s.pal()
		_ = rx.language.Get()
		items := itemsFn()
		pinned := pinnedRTSig.Get()
		dayFlt := schedDayFilterSig.Get()

		now := viewCtx.Now()
		localNow := now.Local()
		dayStart := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, localNow.Location())

		activeFilterRT := pinned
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
			}
		}

		var allEvents []resetEvent
		hasEventRT := make(map[string]bool, len(items))
		for _, it := range items {
			for _, b := range it.Buckets {
				if b.ResetsAt <= now.Unix() {
					continue
				}
				hasEventRT[it.Runtime] = true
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
		sort.Slice(allEvents, func(i, j int) bool {
			if allEvents[i].ResetsAt != allEvents[j].ResetsAt {
				return allEvents[i].ResetsAt < allEvents[j].ResetsAt
			}
			if allEvents[i].Runtime != allEvents[j].Runtime {
				return allEvents[i].Runtime < allEvents[j].Runtime
			}
			return allEvents[i].Label < allEvents[j].Label
		})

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

		var byDay [7][]resetEvent
		for _, ev := range filteredEvents {
			if ev.DayIdx >= 0 && ev.DayIdx < 7 {
				byDay[ev.DayIdx] = append(byDay[ev.DayIdx], ev)
			}
		}
		if dayFlt >= 1 && dayFlt <= 7 && len(byDay[dayFlt-1]) == 0 {
			dayFlt = 0
		}

		var schedItems []providerQuotaOverview
		for _, it := range items {
			if hasEventRT[it.Runtime] {
				schedItems = append(schedItems, it)
			}
		}

		return schedData{
			now:             now,
			dayStart:        dayStart,
			activeFilterRT:  activeFilterRT,
			allEvents:       allEvents,
			filteredEvents:  filteredEvents,
			byDay:           byDay,
			schedItems:      schedItems,
			effectiveDayFlt: dayFlt,
		}
	}, nil)

	// Normalize stale pinned provider/day filters outside memo computation.
	type schedNorm struct {
		rt  string
		day int
	}
	ui.Watch(func() schedNorm {
		sd := schedMemo.Get()
		return schedNorm{rt: sd.activeFilterRT, day: sd.effectiveDayFlt}
	}, func(cur, _ schedNorm) {
		if cur.rt != s.usagePinnedQuotaRT && pinnedRTSig.Peek() == s.usagePinnedQuotaRT && cur.rt == "" {
			s.usagePinnedQuotaRT = ""
			pinnedRTSig.Set("")
		}
		if cur.day == 0 && s.usageSchedDayFilter != 0 && schedDayFilterSig.Peek() == s.usageSchedDayFilter {
			s.usageSchedDayFilter = 0
			schedDayFilterSig.Set(0)
		}
	})

	weekdaysZH := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
	formatDayTitle := func(dayStart time.Time, d int) (wk, md string) {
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

	trackColFn := func() style.Color {
		p := s.pal()
		if p.Dark {
			return p.BorderStrong.Alpha(0.42)
		}
		return p.Border.Alpha(0.36)
	}

	ui.Show(func() bool { return len(schedMemo.Get().allEvents) > 0 }, func() {
		ui.Column().Key("reset-schedule-section").Style(style.Width(style.Fill), style.Gap(10), style.Padding(4, 0, 0, 0)).Children(func() {
			// Section Header: Title + Next-reset capsule on left | Provider filter on right
			ui.Row().Style(
				style.Width(style.Fill), style.Align(style.Center),
				style.Justify(style.SpaceBetween), style.Gap(10), style.Wrap(true),
			).Children(func() {
				ui.Row().Style(style.Align(style.Center), style.Gap(10), style.Wrap(true)).Children(func() {
					ui.Text(s.trSig("Reset schedule")).Style(
						style.FontSize(14.5), style.FontWeight(640),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
					ui.Dynamic(func() {
						sd := schedMemo.Get()
						if len(sd.filteredEvents) == 0 {
							return
						}
						nextEv := sd.filteredEvents[0]
						ui.Row().Style(
							style.Height(25), style.Padding(0, 10), style.Gap(6), style.Radius(999),
							style.Overflow(style.Clip), style.Align(style.Center), style.NoShrink(true),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.BorderColor(liquidGlassBorder(p)),
									style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 5, Spread: 0, Color: settingsGlassCardShadow(p)}),
								)
							}),
						).MaterialFunc(func() ui.Material {
							p := s.pal()
							return translucentGlassMaterial(p, settingsSurfaceBase(p), 0.62, 0.46)
						}).Children(func() {
							ui.Box().Style(
								style.Width(5.5), style.Height(5.5), style.Radius(3),
								style.Background(nextEv.Accent), style.NoShrink(true),
							)
							runtimeLogo(nextEv.Runtime, 12.5)
							summary := fmt.Sprintf("%s · %s (%s)", s.tr("Next reset"), nextEv.EtaShort, nextEv.MilestoneStr)
							ui.Text(summary).Style(
								style.FontSize(11), style.FontWeight(540), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true),
							)
						})
					})
				})

				// Provider filter capsule (rebuilds only when provider list / narrow / language changes)
				type filterShape struct {
					keys   string
					narrow bool
					lang   string
				}
				filterShapeMemo := ui.NewMemo(func() filterShape {
					sd := schedMemo.Get()
					var b strings.Builder
					for _, it := range sd.schedItems {
						b.WriteString(it.Runtime)
						b.WriteByte('|')
					}
					return filterShape{keys: b.String(), narrow: isNarrow(), lang: rx.language.Get()}
				})

				ui.Dynamic(func() {
					fs := filterShapeMemo.Get()
					sd0 := schedMemo.Peek()
					if len(sd0.schedItems) <= 1 {
						return
					}
					choices := []glassChoice{{label: s.tr("All"), id: "all"}}
					for _, it := range sd0.schedItems {
						choices = append(choices, glassChoice{
							id:      it.Runtime,
							name:    it.Name,
							label:   it.ShortName,
							runtime: it.Runtime,
							onReselect: func() {
								s.usageSchedDayFilter = 0
								schedDayFilterSig.Set(0)
							},
						})
					}
					choices[0].onReselect = func() {
						s.usageSchedDayFilter = 0
						schedDayFilterSig.Set(0)
					}

					idxForRT := func(rt string) int {
						for i, c := range choices {
							if c.runtime == rt {
								return i
							}
						}
						return 0
					}
					selSig := ui.NewSignal(idxForRT(pinnedRTSig.Peek()))
					ui.Watch(pinnedRTSig.Get, func(rt, _ string) {
						want := idxForRT(rt)
						if selSig.Peek() != want {
							selSig.Set(want)
						}
					})

					applySelection := func(idx int) {
						if idx < 0 || idx >= len(choices) {
							return
						}
						s.usagePinnedQuotaRT = choices[idx].runtime
						pinnedRTSig.Set(choices[idx].runtime)
						s.usageSchedDayFilter = 0
						schedDayFilterSig.Set(0)
						s.bumpUsage()
					}

					if len(sd0.schedItems) <= 5 && !fs.narrow {
						track := glassSegmentedChoices(s.pal, "sched-filter", selSig, choices)
						track.OnChange(func() {
							applySelection(selSig.Peek())
						})
						return
					}

					// Wrapped multi-provider chip group (>5 providers or narrow)
					parts := ui.SegmentedBase(selSig)
					sel := ui.NewSelector[int](selSig)
					parts.Group.Key("sched-filter-wrap").Style(
						style.Width(style.Fill), style.Gap(6), style.Wrap(true), style.Align(style.Center),
					).Children(func() {
						for i, opt := range choices {
							cIdx := i
							copt := opt
							name := copt.name
							if name == "" {
								name = copt.label
							}
							isAct := func() bool { return sel.Is(cIdx) }
							chip := parts.Segment().Label(name).Style(
								style.Height(26), style.Padding(0, 10), style.Gap(5), style.Radius(999),
								style.Align(style.Center), style.Justify(style.Center),
								style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									if isAct() {
										return style.Of(
											style.Background(p.AccentSurface.Alpha(0.75)),
											style.BorderColor(p.Accent.Alpha(0.45)),
											style.TextColor(p.Text),
											p.TransitionAttr,
										)
									}
									return style.Of(
										style.Background(settingsGlassTint(p, 0.42, 0.32)),
										style.BorderColor(p.BorderSubtle),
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
							if copt.onReselect != nil {
								chip.OnClick(func() {
									if selSig.Peek() == cIdx {
										copt.onReselect()
									}
								})
							}
							chip.Children(func() {
								if copt.runtime != "" {
									ui.Show(isAct, func() {
										runtimeLogoTinted(copt.runtime, 12.5, s.palColor(func(p palette) style.Color { return p.Text }))
									}, func() {
										runtimeLogo(copt.runtime, 12.5)
									})
								}
								ui.Text(copt.label).Style(style.FontSize(11.5), style.FontWeight(540), style.SingleLine(true))
							})
						}
					}).OnChange(func() {
						applySelection(selSig.Peek())
					})
				})
			})

			// Main Card: 7-Day Interactive Calendar Strip + Chronological Recovery Queue
			ui.Column().Style(
				style.Width(style.Fill), style.Padding(14, 15, 13, 15), style.Gap(12),
				style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.BorderColor(settingsGlassCardBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
					)
				}),
			).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
				// Part A: 7-Day Interactive Calendar Strip
				ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Stretch)).Children(func() {
					for d := 0; d < 7; d++ {
						dayIdx := d
						dayEvsFn := func() []resetEvent { return schedMemo.Get().byDay[dayIdx] }
						hasEvFn := func() bool { return len(dayEvsFn()) > 0 }
						isToday := dayIdx == 0
						isPinnedFn := func() bool { return schedMemo.Get().effectiveDayFlt == dayIdx+1 }

						dayCard := ui.ButtonBase().Key(fmt.Sprintf("sched-day-%d", dayIdx)).
							Label(func() string {
								sd := schedMemo.Get()
								wk, md := formatDayTitle(sd.dayStart, dayIdx)
								return wk + " " + md
							}).
							Style(
								style.Grow(1), style.Basis(0), style.MinWidth(0), style.MinHeight(86),
								style.Padding(8, 8, 8, 8), style.Gap(6), style.Radius(11),
								style.Direction(style.Vertical), style.Align(style.Stretch), style.Justify(style.Start),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									hasEv := hasEvFn()
									isPinned := isPinnedFn()
									attrs := []style.Attr{p.TransitionAttr}
									if hasEv {
										attrs = append(attrs, style.Cursor(style.CursorPointer))
									}
									switch {
									case isPinned:
										attrs = append(attrs,
											style.Background(p.AccentSurface.Alpha(0.70)),
											style.BorderWidth(1.5), style.BorderColor(p.Accent.Alpha(0.58)),
										)
									case isToday:
										attrs = append(attrs,
											style.Background(p.AccentSurface.Alpha(0.28)),
											style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.32)),
										)
										if hasEv {
											attrs = append(attrs, style.Hover(
												style.Background(p.AccentSurface.Alpha(0.46)),
												style.BorderColor(p.Accent.Alpha(0.48)),
											))
										}
									case hasEv:
										attrs = append(attrs,
											style.Background(settingsGlassTint(p, 0.44, 0.34)),
											style.BorderWidth(1), style.BorderColor(p.BorderSubtle),
											style.Hover(
												style.Background(settingsGlassControlBg(p, true)),
												style.BorderColor(p.BorderStrong),
											),
										)
									default:
										attrs = append(attrs,
											style.Background(settingsGlassTint(p, 0.22, 0.18)),
											style.BorderWidth(1), style.BorderColor(p.BorderSubtle.Alpha(0.50)),
										)
									}
									return style.Of(attrs...)
								}),
							)
						dayCard.OnHover(func(in bool) {
							if in && len(schedMemo.Peek().byDay[dayIdx]) > 0 {
								s.usageSchedHoveredDay = dayIdx + 1
								schedHoveredDaySig.Set(dayIdx + 1)
							} else if schedHoveredDaySig.Peek() == dayIdx+1 {
								s.usageSchedHoveredDay = 0
								schedHoveredDaySig.Set(0)
							}
						})

						dayCard.Children(func() {
							ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(4)).Children(func() {
								ui.Text(func() string {
									sd := schedMemo.Get()
									wk, _ := formatDayTitle(sd.dayStart, dayIdx)
									return wk
								}).Style(
									style.FontSize(11), style.FontWeight(500),
									style.TextColor(func() style.Color {
										p := s.pal()
										if isToday || isPinnedFn() {
											return p.Accent
										}
										if hasEvFn() {
											return p.Text
										}
										return p.TextSubtle
									}),
									style.SingleLine(true),
								)
								ui.Show(func() bool { return !isNarrow() }, func() {
									ui.Text(func() string {
										sd := schedMemo.Get()
										_, md := formatDayTitle(sd.dayStart, dayIdx)
										return md
									}).Style(
										style.FontSize(10), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})
							})

							ui.Dynamic(func() {
								dayEvs := dayEvsFn()
								isN := isNarrow()
								if len(dayEvs) == 0 {
									ui.Column().Style(style.Width(style.Fill), style.Grow(1), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
										ui.Text("—").Style(
											style.FontSize(11),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.42) })),
											style.SingleLine(true),
										)
									})
									return
								}
								ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
									const maxChips = 3
									shown := min(len(dayEvs), maxChips)
									for i := 0; i < shown; i++ {
										ev := dayEvs[i]
										ui.Row().Style(
											style.Width(style.Fill), style.Height(21), style.Padding(0, 6),
											style.Gap(4), style.Radius(6), style.Align(style.Center),
											style.Justify(style.SpaceBetween), style.BorderWidth(1),
											style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.70, 0.48) })),
											style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
										).Children(func() {
											ui.Row().Style(style.Align(style.Center), style.Gap(4), style.MinWidth(0)).Children(func() {
												ui.Box().Style(
													style.Width(5), style.Height(5), style.Radius(2.5),
													style.Background(ev.Accent), style.NoShrink(true),
												)
												ui.Text(ev.ClockStr).Style(
													style.Font(func() string { return s.pal().CodeFont }),
													style.FontFeatures("tnum"), style.FontSize(10), style.FontWeight(600),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
													style.SingleLine(true),
												)
											})
											if !isN {
												ui.Text(ev.ShortTag).Style(
													style.Font(func() string { return s.pal().CodeFont }),
													style.FontSize(9.5),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
													style.SingleLine(true), style.NoShrink(true),
												)
											}
										})
									}
									if len(dayEvs) > maxChips {
										ui.Text(fmt.Sprintf("+%d", len(dayEvs)-maxChips)).Style(
											style.Font(func() string { return s.pal().CodeFont }),
											style.FontSize(9.5),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.Padding(0, 2), style.SingleLine(true),
										)
									}
								})
							})
						}).OnClick(func() {
							if len(schedMemo.Peek().byDay[dayIdx]) == 0 {
								return
							}
							if schedDayFilterSig.Peek() == dayIdx+1 {
								s.usageSchedDayFilter = 0
								schedDayFilterSig.Set(0)
							} else {
								s.usageSchedDayFilter = dayIdx + 1
								schedDayFilterSig.Set(dayIdx + 1)
							}
							s.bumpUsage()
						})
					}
				})

				ui.Box().Style(
					style.Width(style.Fill), style.Height(1),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				)

				// Part B: Chronological Upcoming Reset Agenda
				dayPinnedFn := func() bool {
					df := schedMemo.Get().effectiveDayFlt
					return df >= 1 && df <= 7
				}

				ui.Column().Key("sched-agenda-col").Style(style.Width(style.Fill), style.Gap(3)).Children(func() {
					// Subtle agenda bar when a day filter is pinned (smooth disclosure)
					s.animatedDisclosure("sched-day-pin-fold", dayPinnedFn, prefersReducedMotion, func() {
						ui.Row().Style(style.Width(style.Fill), style.Padding(0, 4, 4, 4), style.Align(style.Center), style.Justify(style.SpaceBetween)).Children(func() {
							ui.Text(func() string {
								sd := schedMemo.Get()
								dayIdx := lastDaySig.Get() - 1
								if dayIdx < 0 || dayIdx >= 7 {
									dayIdx = 0
								}
								wk, md := formatDayTitle(sd.dayStart, dayIdx)
								return fmt.Sprintf("%s %s · %d", wk, md, len(sd.byDay[dayIdx]))
							}).Style(
								style.FontSize(11), style.FontWeight(580), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
								style.SingleLine(true),
							)
							clr := ui.ButtonBase().Key("sched-day-clear").Label(s.trSig("Show all")).Style(
								style.Height(20), style.Padding(0, 7), style.Radius(6),
								style.Align(style.Center), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.Hover(style.Background(settingsGlassHoverBg(p))),
										p.TransitionAttr,
									)
								}),
							)
							clr.Children(func() {
								ui.Text(s.trSig("Show all")).Style(
									style.FontSize(11), style.FontWeight(540),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.SingleLine(true),
								)
							}).OnClick(func() {
								s.usageSchedDayFilter = 0
								schedDayFilterSig.Set(0)
								s.bumpUsage()
							})
						})
					})

					const schedCollapseLimit = 6
					ui.Dynamic(func() {
						sd := schedMemo.Get()
						expanded := schedExpandedSig.Get()
						isN := isNarrow()
						visibleEvents := sd.filteredEvents
						if sd.effectiveDayFlt >= 1 && sd.effectiveDayFlt <= 7 {
							visibleEvents = sd.byDay[sd.effectiveDayFlt-1]
						}
						shownEvents := visibleEvents
						canCollapse := sd.effectiveDayFlt == 0 && len(visibleEvents) > schedCollapseLimit
						if canCollapse && !expanded {
							shownEvents = visibleEvents[:schedCollapseLimit]
						}

						for i, ev := range shownEvents {
							idx := i
							item := ev
							isFirst := idx == 0 && sd.effectiveDayFlt == 0
							rowHoveredSig := ui.NewSignal(false)

							row := ui.Row().Key(fmt.Sprintf("sched-ev-%s-%s-%d", item.Runtime, item.Bucket.ID, idx)).Style(
								style.Width(style.Fill), style.Padding(7, 9), style.Gap(10), style.Radius(10),
								style.Align(style.Center), style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									hovDay := schedHoveredDaySig.Get()
									isDaySpotlight := hovDay > 0 && item.DayIdx == hovDay-1
									hov := rowHoveredSig.Get()
									attrs := []style.Attr{p.TransitionAttr}
									switch {
									case hov:
										attrs = append(attrs,
											style.Background(settingsGlassHoverBg(p)),
											style.BorderColor(settingsGlassHoverBorder(p)),
										)
										if !glassIsSolid(p.GlassLevel) {
											attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}))
										}
									case isDaySpotlight:
										attrs = append(attrs,
											style.Background(p.AccentSurface.Alpha(0.42)),
											style.BorderColor(p.Accent.Alpha(0.26)),
										)
									case isFirst:
										attrs = append(attrs,
											style.Background(settingsGlassTint(p, 0.34, 0.28)),
											style.BorderColor(p.BorderSubtle.Alpha(0.65)),
										)
									default:
										attrs = append(attrs,
											style.Background(style.Transparent),
											style.BorderColor(style.Transparent),
										)
									}
									return style.Of(attrs...)
								}),
							)
							row.OnHover(func(in bool) {
								rowHoveredSig.Set(in)
								if in {
									s.hoveredQuotaRT = item.Runtime
									hoveredRTSig.Set(item.Runtime)
								} else if hoveredRTSig.Peek() == item.Runtime {
									s.hoveredQuotaRT = ""
									hoveredRTSig.Set("")
								}
							})

							row.Children(func() {
								// 1. Exact local timestamp badge
								ui.Row().Style(
									style.MinWidth(106), style.Height(24), style.Padding(0, 9), style.Gap(6),
									style.Radius(7), style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										if isFirst || item.Imminent {
											return style.Of(
												style.Background(p.AccentSurface.Alpha(0.68)),
												style.BorderColor(p.Accent.Alpha(0.24)),
											)
										}
										if rowHoveredSig.Get() {
											return style.Of(
												style.Background(item.Accent.Alpha(0.11)),
												style.BorderColor(item.Accent.Alpha(0.24)),
											)
										}
										return style.Of(
											style.Background(settingsGlassTint(p, 0.44, 0.34)),
											style.BorderColor(p.BorderSubtle.Alpha(0.60)),
										)
									}),
								).Children(func() {
									ui.Box().Style(
										style.Width(5.5), style.Height(5.5), style.Radius(3),
										style.Background(item.Accent), style.NoShrink(true),
									)
									ui.Text(item.MilestoneStr).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(580),
										style.TextColor(func() style.Color {
											p := s.pal()
											if isFirst || item.Imminent {
												return p.Accent
											}
											if rowHoveredSig.Get() {
												return p.Text
											}
											return p.TextMuted
										}),
										style.SingleLine(true),
									)
								})

								// 2. Provider logo + full bucket name
								ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Align(style.Center), style.Gap(7)).Children(func() {
									runtimeLogo(item.Runtime, 15)
									ui.Text(item.ProviderName).Style(
										style.FontSize(12), style.FontWeight(620),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true), style.NoShrink(true),
									)
									ui.Text("·").Style(
										style.FontSize(12),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true), style.NoShrink(true),
									)
									ui.Text(item.Label).Style(
										style.FontSize(12), style.FontWeight(500),
										style.TextColor(func() style.Color {
											p := s.pal()
											if rowHoveredSig.Get() {
												return p.Text.Mix(p.TextMuted, 0.30)
											}
											return p.TextMuted
										}),
										style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
									)
								})

								// 3. Capacity recovery preview
								if !isN {
									ui.Row().Style(style.Align(style.Center), style.Gap(8), style.NoShrink(true)).Children(func() {
										ui.Box().Style(style.Width(52), style.Height(4.5), style.NoShrink(true)).Children(func() {
											animatedFluidFuelBarReactive(
												fmt.Sprintf("sched-rec-%s-%d", item.Runtime, idx), 4.5,
												func() float32 { return float32(item.Remaining) },
												cockpitEntered,
												time.Duration(idx)*25*time.Millisecond,
												func() style.Color { return hudHealthColor(s.pal(), item.Remaining) },
												trackColFn,
												prefersReducedMotion,
											)
										})
										if item.Remaining < 99.5 {
											ui.Row().Style(style.MinWidth(88), style.Align(style.Center), style.Gap(3), style.NoShrink(true)).Children(func() {
												ui.Text(fmt.Sprintf("%.0f%%", math.Round(item.Remaining))).Style(
													style.Font(func() string { return s.pal().CodeFont }),
													style.FontFeatures("tnum"), style.FontSize(11.5), style.FontWeight(650),
													style.TextColor(item.Accent), style.SingleLine(true),
												)
												ui.Text("→ 100%").Style(
													style.Font(func() string { return s.pal().CodeFont }),
													style.FontFeatures("tnum"), style.FontSize(10.5),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
													style.SingleLine(true),
												)
											})
										} else {
											ui.Row().Style(style.MinWidth(88), style.Align(style.Center), style.Gap(4), style.NoShrink(true)).Children(func() {
												ui.Text("100%").Style(
													style.Font(func() string { return s.pal().CodeFont }),
													style.FontFeatures("tnum"), style.FontSize(11.5), style.FontWeight(620),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })),
													style.SingleLine(true),
												)
												ui.Text(s.trSig("Full")).Style(
													style.FontSize(10.5),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
													style.SingleLine(true),
												)
											})
										}
									})
								}

								// 4. Right-aligned countdown
								ui.Text(item.EtaShort).Style(
									style.FontSize(11.5), style.FontWeight(520),
									style.TextColor(func() style.Color {
										p := s.pal()
										if item.Imminent {
											return p.Accent
										}
										return p.TextMuted
									}),
									style.MinWidth(98), style.TextAlign(style.End),
									style.FontFeatures("tnum"), style.SingleLine(true), style.NoShrink(true),
								)
							})
						}

						if canCollapse {
							toggleLbl := fmt.Sprintf(s.tr("Show all %d resets"), len(visibleEvents))
							toggleIcon := kubai.ChevronDown()
							if expanded {
								toggleLbl = s.tr("Show fewer resets")
								toggleIcon = kubai.ChevronUp()
							}
							ui.Row().Style(style.Width(style.Fill), style.Justify(style.Center), style.Padding(4, 0, 0, 0)).Children(func() {
								btn := ui.ButtonBase().Key("sched-agenda-toggle").Label(toggleLbl).Style(
									style.Height(26), style.Padding(0, 12), style.Gap(5), style.Radius(999),
									style.Align(style.Center), style.BorderWidth(1), style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										return style.Of(
											style.Background(settingsGlassTint(p, 0.42, 0.32)),
											style.BorderColor(p.BorderSubtle),
											style.Hover(
												style.Background(settingsGlassHoverBg(p)),
												style.BorderColor(settingsGlassHoverBorder(p)),
											),
											p.TransitionAttr,
										)
									}),
								)
								btn.Children(func() {
									ui.Text(toggleLbl).Style(
										style.FontSize(11), style.FontWeight(540),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true),
									)
									ui.Icon(toggleIcon).Style(
										style.FontSize(11),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.NoShrink(true),
									)
								}).OnClick(func() {
									next := !schedExpandedSig.Peek()
									s.usageSchedExpanded = next
									schedExpandedSig.Set(next)
									s.bumpUsage()
								})
							})
						}
					})
				})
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
	const fallbackTrendDays = 30
	startDay := today.AddDate(0, 0, -(fallbackTrendDays - 1))

	var out domain.UsageStats
	out.Projects = len(s.snapshot.Projects)
	out.Threads = len(s.snapshot.Threads)
	out.Daily = make([]domain.UsageDayBucket, fallbackTrendDays)
	out.HourlyTurns = make([]int, 24)
	out.WeekdayTurns = make([]int, 7)
	dayIdx := make(map[string]int, fallbackTrendDays)
	for i := 0; i < fallbackTrendDays; i++ {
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
			if !ts.IsZero() {
				lt := ts.Local()
				out.HourlyTurns[lt.Hour()]++
				wd := (int(lt.Weekday()) + 6) % 7
				out.WeekdayTurns[wd]++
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

func (s *desktop) settingsUsageTelemetryDeck(narrow func() bool) {
	viewCtx := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(viewCtx) }
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	trendDaysSig := ui.NewSignal(s.usageTrendDays)
	trendMetricSig := ui.NewSignal(s.usageTrendMetric)
	hoveredDaySig := ui.NewSignal(-1)
	agentMetricSig := ui.NewSignal(s.usageAgentMetric)

	ui.Watch(rx.usageRev.Get, func(_, _ uint64) {
		if trendDaysSig.Peek() != s.usageTrendDays {
			trendDaysSig.Set(s.usageTrendDays)
		}
		if trendMetricSig.Peek() != s.usageTrendMetric {
			trendMetricSig.Set(s.usageTrendMetric)
		}
		if agentMetricSig.Peek() != s.usageAgentMetric {
			agentMetricSig.Set(s.usageAgentMetric)
		}
	})

	statsMemo := ui.NewMemoFunc(func() domain.UsageStats {
		_ = rx.usageRev.Get()
		_ = rx.snapshotRev.Get()
		_ = rx.projects.Get()
		_ = rx.threads.Get()
		_ = rx.runsRev.Get()
		now := viewCtx.Now()
		return s.effectiveUsageStats(now)
	}, nil)

	// 1. 4-Card KPI Bento Row (2x2 on narrow) — unified frosted silk glass cards
	renderKPI := func(
		key string,
		label, value, badge, sub func() string,
		icon *ui.SVG,
		icCol, badgeFg, badgeBg func() style.Color,
		extra func(),
	) {
		ui.Column().Key(key).Style(
			style.Grow(1), style.Basis(0), style.MinWidth(0), style.Padding(13, 15), style.Gap(6),
			style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.BorderColor(settingsGlassCardBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
				)
			}),
		).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(6)).Children(func() {
				ui.Text(label).Style(
					style.FontSize(11.5), style.FontWeight(540),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true), style.Ellipsis("…"),
				)
				ui.Box().Style(
					style.Width(26), style.Height(26), style.Radius(8),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.BorderWidth(1),
					style.Background(func() style.Color { return icCol().Alpha(0.11) }),
					style.BorderColor(func() style.Color { return icCol().Alpha(0.20) }),
				).Children(func() {
					ui.Icon(icon).Style(style.FontSize(12.5), style.TextColor(icCol))
				})
			})
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
				ui.Text(value).Style(
					style.FontSize(22), style.FontWeight(680), style.FontFeatures("tnum"),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					style.SingleLine(true),
				)
				if badge != nil {
					ui.Show(func() bool { return badge() != "" }, func() {
						ui.Row().Style(
							style.Height(19), style.Padding(0, 6), style.Radius(999),
							style.Align(style.Center), style.NoShrink(true),
							style.Background(badgeBg),
						).Children(func() {
							ui.Text(badge).Style(
								style.FontSize(10), style.FontWeight(600), style.FontFeatures("tnum"),
								style.TextColor(badgeFg), style.SingleLine(true),
							)
						})
					})
				}
			})
			if extra != nil {
				extra()
			}
			ui.Show(func() bool { return sub() != "" }, func() {
				ui.Text(sub).Style(
					style.FontSize(11), style.FontFeatures("tnum"),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true), style.Ellipsis("…"),
				)
			})
		})
	}

	globalCacheMemo := ui.NewMemo(func() struct {
		pct float64
		ok  bool
	} {
		st := statsMemo.Get()
		pct, ok := domain.CacheHitRate(st.InputTokens, st.CacheReadTokens, st.CacheWriteTokens)
		return struct {
			pct float64
			ok  bool
		}{pct: pct, ok: ok}
	})

	tokValFn := func() string {
		st := statsMemo.Get()
		if st.TotalTokens > 0 {
			return formatTokenCount(st.TotalTokens)
		}
		return "—"
	}
	tokBadgeFn := func() string {
		_ = rx.language.Get()
		gc := globalCacheMemo.Get()
		if !gc.ok {
			return ""
		}
		if s.isZH() {
			return fmt.Sprintf("命中 %.1f%%", gc.pct)
		}
		return fmt.Sprintf("%.1f%% hit", gc.pct)
	}
	tokBadgeFgFn := func() style.Color {
		p := s.pal()
		gc := globalCacheMemo.Get()
		if gc.ok && gc.pct >= 50 {
			return p.Success
		}
		return p.TextMuted
	}
	tokBadgeBgFn := func() style.Color {
		p := s.pal()
		gc := globalCacheMemo.Get()
		if gc.ok && gc.pct >= 50 {
			return p.SuccessSurface
		}
		return p.Surface
	}
	tokSubFn := func() string {
		_ = rx.language.Get()
		st := statsMemo.Get()
		if globalCacheMemo.Get().ok {
			return fmt.Sprintf("%s %s · %s %s · %s %s",
				s.tr("Read"), formatTokenCount(st.CacheReadTokens),
				s.tr("In"), formatTokenCount(st.InputTokens),
				s.tr("Out"), formatTokenCount(st.OutputTokens))
		}
		if st.InputTokens > 0 || st.OutputTokens > 0 {
			return fmt.Sprintf("%s %s · %s %s", s.tr("In"), formatTokenCount(st.InputTokens), s.tr("Out"), formatTokenCount(st.OutputTokens))
		}
		if st.TotalTokens > 0 {
			return s.tr("Tracked tokens")
		}
		return s.tr("No runs recorded yet")
	}

	turnsSubFn := func() string {
		_ = rx.language.Get()
		st := statsMemo.Get()
		out := fmt.Sprintf("%d %s", st.Threads, s.tr("Conversation"))
		if st.ActiveRuns > 0 {
			out += fmt.Sprintf(" · %d %s", st.ActiveRuns, s.tr("Active"))
		}
		return out
	}

	speedValFn := func() string {
		st := statsMemo.Get()
		if st.AvgTokPerSec > 0 {
			return fmt.Sprintf("%.1f tok/s", st.AvgTokPerSec)
		}
		return "—"
	}
	speedSubFn := func() string {
		_ = rx.language.Get()
		st := statsMemo.Get()
		if st.TotalDuration > 0 {
			return s.tr("Total runtime") + " " + formatWorkDuration(time.Duration(st.TotalDuration)*time.Millisecond, s.isZH(), false)
		}
		return s.tr("Waiting for timed runs")
	}

	projSubFn := func() string {
		_ = rx.language.Get()
		st := statsMemo.Get()
		projs := rx.projects.Get()
		if len(st.ByProject) > 0 {
			topID := st.ByProject[0].ProjectID
			for _, pr := range projs {
				if pr.ID == topID && pr.Name != "" {
					return s.tr("Most active") + " · " + pr.Name
				}
			}
		}
		return fmt.Sprintf("%d %s", st.Threads, s.tr("Conversation"))
	}

	tokRatioBar := func() {
		ui.Dynamic(func() {
			st := statsMemo.Get()
			gc := globalCacheMemo.Get()
			if gc.ok {
				sum := float32(st.CacheReadTokens + st.CacheWriteTokens + st.InputTokens + st.OutputTokens)
				if sum <= 0 {
					return
				}
				ui.Row().Style(
					style.Width(style.Fill), style.Height(3.5), style.Radius(2), style.Gap(1.5),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTrackBg(p) })),
					style.Overflow(style.Clip),
				).Children(func() {
					if st.CacheReadTokens > 0 {
						ui.Box().Style(
							style.Height(style.Fill), style.Width(style.Percent((float32(st.CacheReadTokens)/sum)*100)),
							style.Radius(2), style.Background(s.palColor(func(p palette) style.Color { return p.Success })),
						)
					}
					if st.CacheWriteTokens > 0 {
						ui.Box().Style(
							style.Height(style.Fill), style.Width(style.Percent((float32(st.CacheWriteTokens)/sum)*100)),
							style.Radius(2), style.Background(s.palColor(func(p palette) style.Color { return p.Warning })),
						)
					}
					if st.InputTokens > 0 {
						ui.Box().Style(
							style.Height(style.Fill), style.Width(style.Percent((float32(st.InputTokens)/sum)*100)),
							style.Radius(2), style.Background(s.palColor(func(p palette) style.Color { return p.Accent })),
						)
					}
					if st.OutputTokens > 0 {
						ui.Box().Style(
							style.Height(style.Fill), style.Grow(1), style.Radius(2),
							style.Background(s.palColor(func(p palette) style.Color { return p.Info })),
						)
					}
				})
				return
			}
			if st.InputTokens <= 0 || st.OutputTokens <= 0 {
				return
			}
			sum := float32(st.InputTokens + st.OutputTokens)
			inPct := (float32(st.InputTokens) / sum) * 100
			ui.Row().Style(
				style.Width(style.Fill), style.Height(3.5), style.Radius(2), style.Gap(1.5),
				style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTrackBg(p) })),
				style.Overflow(style.Clip),
			).Children(func() {
				ui.Box().Style(
					style.Height(style.Fill), style.Width(style.Percent(inPct)),
					style.Radius(2), style.Background(s.palColor(func(p palette) style.Color { return p.Accent })),
				)
				ui.Box().Style(
					style.Height(style.Fill), style.Grow(1), style.Radius(2),
					style.Background(style.Hex("#10B981")),
				)
			})
		})
	}

	mutedFg := s.palColor(func(p palette) style.Color { return p.TextMuted })
	surfBg := s.palColor(func(p palette) style.Color { return p.Surface })
	kpiTokens := func() {
		renderKPI(
			"kpi-tokens", s.trSig("Total tokens"), tokValFn, tokBadgeFn, tokSubFn,
			kubai.Sparkles(), s.palColor(func(p palette) style.Color { return p.Accent }), tokBadgeFgFn, tokBadgeBgFn, tokRatioBar,
		)
	}
	kpiTurns := func() {
		renderKPI(
			"kpi-turns", s.trSig("Completed turns"), func() string { return fmt.Sprint(statsMemo.Get().CompletedRuns) }, nil, turnsSubFn,
			kubai.Layers(), func() style.Color { return style.Hex("#10B981") }, mutedFg, surfBg, nil,
		)
	}
	kpiSpeed := func() {
		renderKPI(
			"kpi-speed", s.trSig("Avg speed"), speedValFn, nil, speedSubFn,
			kubai.Zap(), s.palColor(func(p palette) style.Color { return p.Warning }), mutedFg, surfBg, nil,
		)
	}
	kpiProj := func() {
		renderKPI(
			"kpi-proj", s.trSig("Active project"), func() string { return fmt.Sprint(statsMemo.Get().Projects) }, nil, projSubFn,
			kubai.FolderKanban(), s.palColor(func(p palette) style.Color { return p.IconMuted }), mutedFg, surfBg, nil,
		)
	}

	ui.Show(isNarrow, func() {
		ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
				kpiTokens()
				kpiTurns()
			})
			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
				kpiSpeed()
				kpiProj()
			})
		})
	}, func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
			kpiTokens()
			kpiTurns()
			kpiSpeed()
			kpiProj()
		})
	})

	// 2. 2-Column Analytics Bento: Left = Interactive Activity Trend Card | Right = Agent Composition
	ui.Row().Style(
		style.Width(style.Fill), style.Gap(12), style.Align(style.Stretch),
		style.Dynamic(func() style.Attr {
			if isNarrow() {
				return style.Direction(style.Vertical)
			}
			return style.Direction(style.Horizontal)
		}),
	).Children(func() {
		// Left Card: Interactive 7d/14d/30d Activity Trend + Avg Line + Summary Strip + Token Breakdown + Rhythm
		trendCard := ui.Column().Key("usage-trend-card").Style(
			style.Padding(15, 16), style.Gap(10), style.Radius(14),
			style.Overflow(style.Clip), style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				attrs := []style.Attr{
					style.BorderColor(settingsGlassCardBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
				}
				if isNarrow() {
					attrs = append(attrs, style.Width(style.Fill))
				} else {
					attrs = append(attrs, style.Grow(14), style.Basis(0), style.MinWidth(0))
				}
				return style.Of(attrs...)
			}),
		).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })

		type trendData struct {
			windowDays int
			rangeIdx   int
			byTokens   bool
			window     []domain.UsageDayBucket
			summary    usageTrendSummary
			maxVal     float64
			avgVal     float64
		}
		trendMemo := ui.NewMemoFunc(func() trendData {
			st := statsMemo.Get()
			wd := trendDaysSig.Get()
			if wd != 7 && wd != 14 && wd != 30 {
				wd = 14
			}
			rangeIdx := 1
			switch wd {
			case 7:
				rangeIdx = 0
			case 30:
				rangeIdx = 2
			}
			now := viewCtx.Now()
			win := usageWindowBuckets(st.Daily, wd, now)
			byTok := trendMetricSig.Get() == 1
			sum := computeUsageTrendSummary(win, st.Daily, byTok)
			avgVal := sum.avgTurns
			if byTok {
				avgVal = sum.avgTokens
			}
			return trendData{
				windowDays: wd,
				rangeIdx:   rangeIdx,
				byTokens:   byTok,
				window:     win,
				summary:    sum,
				maxVal:     sum.maxVal,
				avgVal:     avgVal,
			}
		}, nil)

		trendCard.Children(func() {
			// Header: Dynamic title + hover readout + [7d|14d|30d] & [Turns|Tokens] segmented controls
			ui.Row().Style(
				style.Width(style.Fill), style.Align(style.Center), style.Gap(8),
				style.Dynamic(func() style.Attr {
					if isNarrow() {
						return style.Wrap(true)
					}
					return style.Wrap(false)
				}),
			).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
					ui.Text(func() string {
						_ = rx.language.Get()
						switch trendMemo.Get().windowDays {
						case 7:
							return s.tr("7-day activity")
						case 30:
							return s.tr("30-day activity")
						default:
							return s.tr("14-day activity")
						}
					}).Style(
						style.FontSize(13.5), style.FontWeight(650),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
					ui.Text(func() string {
						_ = rx.language.Get()
						td := trendMemo.Get()
						hov := hoveredDaySig.Get()
						if hov >= 0 && hov < len(td.window) {
							db := td.window[hov]
							dateLbl := shortUsageDate(db.Date)
							if hov == len(td.window)-1 {
								dateLbl = s.tr("Today") + " " + dateLbl
							}
							if db.TotalTokens > 0 {
								out := fmt.Sprintf("%s · %d %s · %s tok", dateLbl, db.Turns, s.tr("Turns"), formatTokenCount(db.TotalTokens))
								if dayHit, ok := domain.CacheHitRate(db.InputTokens, db.CacheReadTokens, db.CacheWriteTokens); ok {
									out += fmt.Sprintf(" · %s %.1f%%", s.tr("Hit"), dayHit)
								}
								return out
							}
							return fmt.Sprintf("%s · %d %s", dateLbl, db.Turns, s.tr("Turns"))
						}
						return s.tr("Hover bar to inspect")
					}).Style(
						style.FontSize(11), style.FontFeatures("tnum"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true), style.Ellipsis("…"),
					)
				})

				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Dynamic(func() {
						_ = rx.language.Get()
						settingsGlassSegmented(
							s.pal, "trend-range",
							[]string{s.tr("7d"), s.tr("14d"), s.tr("30d")},
							func() int { return trendMemo.Get().rangeIdx },
							func(rIdx int) {
								switch rIdx {
								case 0:
									s.usageTrendDays = 7
								case 2:
									s.usageTrendDays = 30
								default:
									s.usageTrendDays = 14
								}
								trendDaysSig.Set(s.usageTrendDays)
								hoveredDaySig.Set(-1)
								s.bumpUsage()
							},
						)
						settingsGlassSegmented(
							s.pal, "trend-metric",
							[]string{s.tr("Turns"), s.tr("Tokens")},
							func() int { return trendMetricSig.Get() },
							func(mIdx int) {
								s.usageTrendMetric = mIdx
								trendMetricSig.Set(mIdx)
								s.bumpUsage()
							},
						)
					})
				})
			})

			// Interactive rounded bar chart with dashed Avg reference line & finite staggered entrance (0 FPS at idle)
			const barEnterDur = 360 * time.Millisecond
			chartBox := ui.Box().Key("usage-trend-chart").Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(124))
			ui.Effect(func() {
				_ = trendMemo.Get()
				_ = s.pal()
				_ = rx.language.Get()
				chartBox.Repaint()
			})
			chartBox.Draw(func(pt *ui.Painter, r ui.Rect) {
				if r.W <= 20 || r.H <= 20 {
					return
				}
				p := s.palPeek()
				td := trendMemo.Peek()
				topY := r.Y + 8
				botY := r.Y + r.H - 2
				midY := (topY + botY) / 2
				pt.Line(r.X, topY, r.X+r.W, topY, 1, p.BorderSubtle.Alpha(0.55))
				pt.Line(r.X, midY, r.X+r.W, midY, 1, p.BorderSubtle.Alpha(0.45))
				pt.Line(r.X, botY, r.X+r.W, botY, 1, p.BorderSubtle)
				if td.maxVal > 0 {
					var maxLbl string
					if td.byTokens {
						maxLbl = formatTokenCount(int64(td.maxVal))
					} else {
						maxLbl = fmt.Sprintf("%.0f", td.maxVal)
					}
					maxLayout := ui.ShapeText(maxLbl, style.FontSize(9.5), 0)
					pt.Text(maxLayout, r.X+2, topY+2, p.TextSubtle.Alpha(0.85))
				}
				// Subtle dashed average reference line
				if td.maxVal > 0 && td.avgVal > 0 {
					avgFrac := clamp01(float32(td.avgVal / td.maxVal))
					avgY := botY - (botY-topY)*avgFrac
					const dashW, gapW = float32(4), float32(4)
					dashCol := p.Accent.Alpha(0.48)
					for x := r.X; x < r.X+r.W; x += dashW + gapW {
						endX := min(x+dashW, r.X+r.W)
						pt.Line(x, avgY, endX, avgY, 1, dashCol)
					}
					avgLbl := fmt.Sprintf("%s %s", s.tr("Avg"), formatUsageAvg(td.avgVal, td.byTokens))
					avgLayout := ui.ShapeText(avgLbl, style.FontSize(9.5), 0)
					lblX := max(r.X+40, r.X+r.W-avgLayout.Width-4)
					lblY := avgY - 12
					if lblY < topY+1 {
						lblY = avgY + 2
					}
					pt.Text(avgLayout, lblX, lblY, p.Accent.Alpha(0.88))
				}
			})

			// Bar slots keyed only on windowDays (7/14/30) so metric switches & hovers animate in place!
			barDaysMemo := ui.NewMemo(func() int { return trendMemo.Get().windowDays })
			chartBox.Children(func() {
				ui.Dynamic(func() {
					windowDays := barDaysMemo.Get()
					barGap := float32(5)
					maxBarW := float32(22)
					barRad := float32(4)
					switch windowDays {
					case 7:
						barGap = 8
						maxBarW = 30
						barRad = 5
					case 30:
						barGap = 2.5
						maxBarW = 12
						barRad = 2.5
					}
					ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(10, 4, 2, 4), style.Gap(barGap), style.Align(style.Stretch)).Children(func() {
						for i := 0; i < windowDays; i++ {
							dayIdx := i
							isToday := dayIdx == windowDays-1
							fracFn := func() float32 {
								td := trendMemo.Get()
								if dayIdx >= len(td.window) || td.maxVal <= 0 {
									return 0
								}
								d := td.window[dayIdx]
								val := float64(d.Turns)
								if td.byTokens {
									val = float64(d.TotalTokens)
								}
								if val <= 0 {
									return 0
								}
								return float32(val / td.maxVal)
							}
							barAnim := ui.NewAnimated(ui.Untrack(fracFn), hudBarAnim)
							ui.Watch(fracFn, func(target, _ float32) {
								if ui.Untrack(prefersReducedMotion) || s.themeWaveActivePeek() {
									barAnim.Jump(target)
								} else {
									barAnim.Animate(target, hudBarAnim)
								}
							})
							barSlot := ui.Box().Key(fmt.Sprintf("trend-day-%d-%d", windowDays, dayIdx)).Style(
								style.Grow(1), style.Basis(0), style.Height(style.Fill), style.Cursor(style.CursorPointer),
							)
							barSlot.OnHover(func(in bool) {
								if in {
									hoveredDaySig.Set(dayIdx)
								} else if hoveredDaySig.Peek() == dayIdx {
									hoveredDaySig.Set(-1)
								}
							})
							ui.Effect(func() {
								_ = barAnim.Get()
								_ = hoveredDaySig.Get() == dayIdx
								_ = s.pal()
								barSlot.Repaint()
							})
							delay := time.Duration(min(dayIdx, 14)) * 14 * time.Millisecond
							barSlot.Draw(func(pt *ui.Painter, r ui.Rect) {
								p := s.palPeek()
								v := barAnim.Peek()
								rm := ui.Untrack(prefersReducedMotion)
								if !rm && !s.quotaCockpitEntered.IsZero() {
									elapsed := pt.Now().Sub(s.quotaCockpitEntered) - delay
									if elapsed < barEnterDur {
										t := float64(0)
										if elapsed > 0 {
											t = float64(elapsed) / float64(barEnterDur)
										}
										inv := 1.0 - t
										v = v * float32(1.0-inv*inv*inv)
										pt.AnimationFrameRate(60)
									}
								}
								isHov := hoveredDaySig.Peek() == dayIdx
								if isHov {
									pt.Fill(ui.Rect{X: r.X - 1, Y: r.Y, W: r.W + 2, H: r.H}, p.Accent.Alpha(0.08), 5)
								}
								barW := min(r.W, maxBarW)
								bx := r.X + (r.W-barW)/2
								if v <= 0.005 {
									pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - 3, W: barW, H: 3}, p.BorderSubtle.Alpha(0.75), 1.5)
									return
								}
								bh := max(float32(5), (r.H-4)*v)
								col := p.Accent.Alpha(0.58)
								if isToday || isHov {
									col = p.Accent
								}
								pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - bh, W: barW, H: bh}, col, barRad)
							})
						}
					})
				})
			})

			// Clean 3-tick date axis aligned with start, midpoint, and today
			ui.Show(func() bool { return len(trendMemo.Get().window) >= 3 }, func() {
				ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween), style.Padding(0, 4)).Children(func() {
					ui.Text(func() string {
						w := trendMemo.Get().window
						if len(w) == 0 {
							return ""
						}
						return shortUsageDate(w[0].Date)
					}).Style(
						style.FontSize(10), style.FontFeatures("tnum"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
					)
					ui.Text(func() string {
						w := trendMemo.Get().window
						if len(w) == 0 {
							return ""
						}
						return shortUsageDate(w[len(w)/2].Date)
					}).Style(
						style.FontSize(10), style.FontFeatures("tnum"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
					)
					ui.Text(s.trSig("Today")).Style(
						style.FontSize(10), style.FontWeight(600),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
						style.SingleLine(true),
					)
				})
			})

			// Module 1: 4-Column Period Summary Strip
			ui.Row().Key("usage-trend-summary").Style(
				style.Width(style.Fill), style.Padding(9, 2, 0, 2), style.Gap(10),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.Align(style.Start), style.BorderWidth(1, 0, 0, 0),
			).Children(func() {
				renderMetric := func(
					key string,
					title, val, pill func() string,
					pillFg, pillBg func() style.Color,
					sub func() string,
				) {
					ui.Column().Key(key).Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Gap(2)).Children(func() {
						ui.Text(title).Style(
							style.FontSize(10.5), style.FontWeight(520),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true), style.Ellipsis("…"),
						)
						ui.Row().Style(style.Gap(5), style.Align(style.Center)).Children(func() {
							ui.Text(val).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontFeatures("tnum"), style.FontSize(13.5), style.FontWeight(650),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true),
							)
							if pill != nil {
								ui.Show(func() bool { return pill() != "" }, func() {
									ui.Row().Style(
										style.Height(16), style.Padding(0, 5), style.Radius(999),
										style.Align(style.Center), style.NoShrink(true),
										style.Background(pillBg),
									).Children(func() {
										ui.Text(pill).Style(
											style.Font(func() string { return s.pal().CodeFont }),
											style.FontFeatures("tnum"), style.FontSize(9.5), style.FontWeight(620),
											style.TextColor(pillFg), style.SingleLine(true),
										)
									})
								})
							}
						})
						if sub != nil {
							ui.Show(func() bool { return sub() != "" }, func() {
								ui.Text(sub).Style(
									style.FontSize(10), style.FontFeatures("tnum"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.Ellipsis("…"),
								)
							})
						}
					})
				}

				renderMetric(
					"trend-sum-total", s.trSig("Period total"),
					func() string {
						td := trendMemo.Get()
						if td.byTokens {
							if td.summary.totalTokens == 0 {
								return "0"
							}
							return formatTokenCount(td.summary.totalTokens)
						}
						return fmt.Sprintf("%d", td.summary.totalTurns)
					},
					nil, mutedFg, surfBg,
					func() string {
						_ = rx.language.Get()
						td := trendMemo.Get()
						if td.byTokens {
							return fmt.Sprintf("%d %s", td.summary.totalTurns, s.tr("Turns"))
						}
						return fmt.Sprintf("%s tok", formatTokenCount(td.summary.totalTokens))
					},
				)

				renderMetric(
					"trend-sum-avg", s.trSig("Daily avg"),
					func() string {
						td := trendMemo.Get()
						return formatUsageAvg(td.avgVal, td.byTokens)
					},
					func() string {
						td := trendMemo.Get()
						if !td.summary.hasDelta {
							return ""
						}
						pct := int(math.Round(td.summary.deltaPct))
						if pct > 0 {
							return fmt.Sprintf("↑%d%%", pct)
						}
						if pct < 0 {
							return fmt.Sprintf("↓%d%%", -pct)
						}
						return "0%"
					},
					func() style.Color {
						p := s.pal()
						td := trendMemo.Get()
						if !td.summary.hasDelta {
							return p.TextMuted
						}
						pct := int(math.Round(td.summary.deltaPct))
						if pct > 0 {
							return p.Success
						}
						if pct < 0 {
							return p.Warning
						}
						return p.TextMuted
					},
					func() style.Color {
						p := s.pal()
						td := trendMemo.Get()
						if !td.summary.hasDelta {
							return p.Surface
						}
						pct := int(math.Round(td.summary.deltaPct))
						if pct > 0 {
							return p.SuccessSurface
						}
						if pct < 0 {
							return p.WarningSurface
						}
						return p.Surface
					},
					func() string { _ = rx.language.Get(); return "/" + s.tr("d") },
				)

				renderMetric(
					"trend-sum-peak", s.trSig("Peak"),
					func() string {
						td := trendMemo.Get()
						if td.summary.maxVal <= 0 {
							return "—"
						}
						if td.byTokens {
							return formatTokenCount(int64(td.summary.maxVal))
						}
						return fmt.Sprintf("%.0f", td.summary.maxVal)
					},
					nil, mutedFg, surfBg,
					func() string {
						_ = rx.language.Get()
						td := trendMemo.Get()
						if td.summary.maxVal <= 0 {
							return ""
						}
						if td.summary.peakIdx == len(td.window)-1 {
							return s.tr("Today")
						}
						return shortUsageDate(td.summary.peakDate)
					},
				)

				renderMetric(
					"trend-sum-active", s.trSig("Active days"),
					func() string {
						td := trendMemo.Get()
						return fmt.Sprintf("%d/%d", td.summary.activeDays, len(td.window))
					},
					func() string {
						_ = rx.language.Get()
						td := trendMemo.Get()
						if td.summary.streakDays >= 2 {
							return fmt.Sprintf(s.tr("%d-day streak"), td.summary.streakDays)
						}
						return ""
					},
					s.palColor(func(p palette) style.Color { return p.Accent }),
					s.palColor(func(p palette) style.Color { return p.AccentSurface }),
					nil,
				)
			})

			// Module 2: Hover-Linked Token Breakdown & Cache Hit Proportion Bar
			ui.Column().Key("usage-trend-token-breakdown").Style(
				style.Width(style.Fill), style.Padding(9, 2, 0, 2), style.Gap(6),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.BorderWidth(1, 0, 0, 0),
			).Children(func() {
				ui.Dynamic(func() {
					_ = rx.language.Get()
					td := trendMemo.Get()
					hov := hoveredDaySig.Get()
					var bkRead, bkWrite, bkIn, bkOut, bkTotal int64
					bkTitle := fmt.Sprintf("%s · %s", s.tr("Token breakdown"), s.tr(fmt.Sprintf("%dd", td.windowDays)))
					if hov >= 0 && hov < len(td.window) {
						db := td.window[hov]
						bkRead, bkWrite, bkIn, bkOut, bkTotal = db.CacheReadTokens, db.CacheWriteTokens, db.InputTokens, db.OutputTokens, db.TotalTokens
						dateLbl := shortUsageDate(db.Date)
						if hov == len(td.window)-1 {
							dateLbl = s.tr("Today") + " " + dateLbl
						}
						bkTitle = fmt.Sprintf("%s · %s", s.tr("Day breakdown"), dateLbl)
					} else {
						for _, d := range td.window {
							bkRead += d.CacheReadTokens
							bkWrite += d.CacheWriteTokens
							bkIn += d.InputTokens
							bkOut += d.OutputTokens
							bkTotal += d.TotalTokens
						}
					}
					bkSum := bkRead + bkWrite + bkIn + bkOut
					bkHit, bkHasCache := domain.CacheHitRate(bkIn, bkRead, bkWrite)

					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6), style.Wrap(true)).Children(func() {
						ui.Text(bkTitle).Style(
							style.FontSize(11), style.FontWeight(580),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true),
						)
						if bkHasCache {
							hitFg := func() style.Color {
								p := s.pal()
								if bkHit >= 50 {
									return p.Success
								}
								return p.TextMuted
							}
							hitBg := func() style.Color {
								p := s.pal()
								if bkHit >= 50 {
									return p.SuccessSurface
								}
								return p.Surface
							}
							ui.Row().Style(
								style.Height(17), style.Padding(0, 6), style.Radius(999),
								style.Align(style.Center), style.NoShrink(true),
								style.Background(hitBg),
							).Children(func() {
								ui.Text(fmt.Sprintf("%s %.1f%%", s.tr("Cache hit"), bkHit)).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"), style.FontSize(10), style.FontWeight(600),
									style.TextColor(hitFg), style.SingleLine(true),
								)
							})
						}
						ui.Spacer()
						if bkSum > 0 {
							legendItem := func(col func() style.Color, lbl string, v int64) {
								if v <= 0 {
									return
								}
								ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
									ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(col), style.NoShrink(true))
									ui.Text(fmt.Sprintf("%s %s", lbl, formatTokenCount(v))).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontFeatures("tnum"), style.FontSize(10),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})
							}
							ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
								legendItem(s.palColor(func(p palette) style.Color { return p.Success }), s.tr("Cache read"), bkRead)
								legendItem(s.palColor(func(p palette) style.Color { return p.Warning }), s.tr("Cache write"), bkWrite)
								legendItem(s.palColor(func(p palette) style.Color { return p.Accent }), s.tr("In"), bkIn)
								legendItem(s.palColor(func(p palette) style.Color { return p.Info }), s.tr("Out"), bkOut)
							})
						} else if bkTotal > 0 {
							ui.Text(formatTokenCount(bkTotal)+" tok").Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontFeatures("tnum"), style.FontSize(10),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true),
							)
						} else {
							ui.Text(s.tr("No token data")).Style(
								style.FontSize(10),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true),
							)
						}
					})

					ui.Row().Key("usage-trend-token-bar").Style(
						style.Width(style.Fill), style.Height(5), style.Radius(2.5), style.Gap(1.5),
						style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTrackBg(p) })),
						style.Overflow(style.Clip),
					).Children(func() {
						if bkSum > 0 {
							den := float32(bkSum)
							if bkRead > 0 {
								ui.Box().Style(
									style.Height(style.Fill), style.Width(style.Percent((float32(bkRead)/den)*100)),
									style.Radius(2.5), style.Background(s.palColor(func(p palette) style.Color { return p.Success })),
								)
							}
							if bkWrite > 0 {
								ui.Box().Style(
									style.Height(style.Fill), style.Width(style.Percent((float32(bkWrite)/den)*100)),
									style.Radius(2.5), style.Background(s.palColor(func(p palette) style.Color { return p.Warning })),
								)
							}
							if bkIn > 0 {
								ui.Box().Style(
									style.Height(style.Fill), style.Width(style.Percent((float32(bkIn)/den)*100)),
									style.Radius(2.5), style.Background(s.palColor(func(p palette) style.Color { return p.Accent })),
								)
							}
							if bkOut > 0 {
								ui.Box().Style(
									style.Height(style.Fill), style.Grow(1), style.Radius(2.5),
									style.Background(s.palColor(func(p palette) style.Color { return p.Info })),
								)
							}
						}
					})
				})
			})

			// Module 3: Activity Rhythm Strip — 24h Hourly Spark-Bars | Mon–Sun Weekday Bars
			s.renderUsageActivityRhythm(statsMemo, func() []domain.UsageDayBucket { return trendMemo.Get().window }, isNarrow)
		})

		// Right Card: Agent Usage Composition (Continuously mounted stacked bar + rich per-agent rows)
		agentCard := ui.Column().Key("usage-agent-card").Style(
			style.Padding(15, 16), style.Gap(12), style.Radius(14),
			style.Overflow(style.Clip), style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				attrs := []style.Attr{
					style.BorderColor(settingsGlassCardBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
				}
				if isNarrow() {
					attrs = append(attrs, style.Width(style.Fill))
				} else {
					attrs = append(attrs, style.Grow(10), style.Basis(0), style.MinWidth(0))
				}
				return style.Of(attrs...)
			}),
		).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })

		useTokensMemo := ui.NewMemo(func() bool {
			m := agentMetricSig.Get()
			st := statsMemo.Get()
			return m == 0 && st.TotalTokens > 0
		})

		// Structural runtime list key: toggling Tokens <-> Conversation leaves rtKeyMemo unchanged,
		// so usage-agent-stacked-bar stays mounted and smoothly interpolates segment percentages!
		rtKeyMemo := ui.NewMemo(func() string {
			st := statsMemo.Get()
			var b strings.Builder
			for _, rs := range st.ByRuntime {
				b.WriteString(rs.Runtime)
				b.WriteByte('|')
			}
			return b.String()
		})

		agentCard.Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(8)).Children(func() {
				ui.Text(s.trSig("Agent composition")).Style(
					style.FontSize(13.5), style.FontWeight(650),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					style.SingleLine(true),
				)
				ui.Dynamic(func() {
					_ = rx.language.Get()
					settingsGlassSegmented(
						s.pal, "agent-metric",
						[]string{s.tr("Tokens"), s.tr("Conversation")},
						func() int {
							if useTokensMemo.Get() {
								return 0
							}
							return 1
						},
						func(mIdx int) {
							s.usageAgentMetric = mIdx
							agentMetricSig.Set(mIdx)
							s.bumpUsage()
						},
					)
				})
			})

			// Continuously-mounted multi-segment stacked proportion bar + per-agent rows
			ui.Dynamic(func() {
				_ = rtKeyMemo.Get()
				st0 := statsMemo.Peek()
				rtCount := len(st0.ByRuntime)
				rtIDs := make([]string, rtCount)
				for i, rs := range st0.ByRuntime {
					rtIDs[i] = rs.Runtime
				}

				computeTargets := func(st domain.UsageStats, useTokens bool) []float32 {
					var denom float64
					for _, rs := range st.ByRuntime {
						if useTokens {
							denom += float64(rs.TotalTokens)
						} else {
							denom += float64(rs.Threads)
						}
					}
					targets := make([]float32, len(rtIDs))
					for i, rtID := range rtIDs {
						for _, rs := range st.ByRuntime {
							if rs.Runtime == rtID {
								val := float64(rs.Threads)
								if useTokens {
									val = float64(rs.TotalTokens)
								}
								if denom > 0 && val > 0 {
									targets[i] = float32((val / denom) * 100)
								}
								break
							}
						}
					}
					return targets
				}

				segAnim := ui.Animation{Duration: hudChartAnimDur, Ease: motion.SoftEase}
				initTargets := computeTargets(st0, useTokensMemo.Peek())
				segAnims := make([]*ui.Animated, rtCount)
				for i := 0; i < rtCount; i++ {
					segAnims[i] = ui.NewAnimated(initTargets[i], segAnim)
				}

				// Track target changes via a comparable watch key (useTokens + usageRev + snapshotRev + reduceMotion).
				type stackWatchKey struct {
					useTok bool
					rev    uint64
					snap   uint64
					rm     bool
				}
				watchInit := false
				ui.Watch(func() stackWatchKey {
					return stackWatchKey{
						useTok: useTokensMemo.Get(),
						rev:    rx.usageRev.Get(),
						snap:   rx.snapshotRev.Get(),
						rm:     prefersReducedMotion(),
					}
				}, func(cur, _ stackWatchKey) {
					targets := computeTargets(statsMemo.Peek(), cur.useTok)
					instant := !watchInit || cur.rm || s.themeWaveActivePeek()
					watchInit = true
					for i := 0; i < rtCount; i++ {
						if instant {
							segAnims[i].Jump(targets[i])
						} else {
							segAnims[i].Animate(targets[i], segAnim)
						}
					}
				})

				stackBar := ui.Box().Key("usage-agent-stacked-bar").Style(
					style.Width(style.Fill), style.Height(9), style.Radius(5),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTrackBg(p) })),
					style.Overflow(style.Clip),
				)
				ui.Effect(func() {
					rm := prefersReducedMotion()
					_ = s.pal()
					_ = useTokensMemo.Get()
					vals := make([]float32, rtCount)
					inFlight := false
					for i := 0; i < rtCount; i++ {
						vals[i] = segAnims[i].Get()
						if !segAnims[i].Settled() {
							inFlight = true
						}
					}
					emitHUDContinuity("usage-agent-stacked-bar", hudContinuitySnapshot{
						Values:       vals,
						InFlight:     inFlight,
						ReduceMotion: rm,
					})
					stackBar.Repaint()
				})
				stackBar.Draw(func(pt *ui.Painter, r ui.Rect) {
					if r.W <= 1 || r.H <= 1 || rtCount == 0 {
						return
					}
					p := s.palPeek()
					type stackedSeg struct {
						pct float32
						col style.Color
					}
					var visible []stackedSeg
					var sumPct float32
					for i, rtID := range rtIDs {
						v := segAnims[i].Peek()
						if v > 0.05 {
							visible = append(visible, stackedSeg{pct: v, col: agentBrandHue(p, rtID)})
							sumPct += v
						}
					}
					if len(visible) == 0 || sumPct <= 0.05 {
						return
					}
					const segGap = float32(2)
					totalGap := segGap * float32(len(visible)-1)
					availW := max(float32(0), r.W-totalGap)
					x := r.X
					for i, sg := range visible {
						w := availW * (sg.pct / sumPct)
						if i == len(visible)-1 {
							w = max(float32(0), r.X+r.W-x)
						}
						if w > 0.5 {
							pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, sg.col, 3)
						}
						x += w + segGap
					}
				})

				// Clean per-agent detail rows (stay mounted when toggling Tokens <-> Conversation)
				rmInit := ui.Untrack(prefersReducedMotion)
				instInit := s.themeWaveActivePeek()
				ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
					for i, rtID := range rtIDs {
						idx := i
						rt := rtID
						rsFn := func() domain.RuntimeUsageStat {
							st := statsMemo.Get()
							for _, item := range st.ByRuntime {
								if item.Runtime == rt {
									return item
								}
							}
							return domain.RuntimeUsageStat{Runtime: rt}
						}
						pctFn := func() int {
							st := statsMemo.Get()
							useTok := useTokensMemo.Get()
							var denom float64
							for _, item := range st.ByRuntime {
								if useTok {
									denom += float64(item.TotalTokens)
								} else {
									denom += float64(item.Threads)
								}
							}
							rs := rsFn()
							val := float64(rs.Threads)
							if useTok {
								val = float64(rs.TotalTokens)
							}
							if denom > 0 && val > 0 {
								return int(math.Round((val / denom) * 100))
							}
							return 0
						}

						rowAttrs := []style.Attr{style.Width(style.Fill), style.Padding(8, 2), style.Gap(8), style.Align(style.Center)}
						if idx < rtCount-1 {
							rowAttrs = append(rowAttrs,
								style.BorderWidth(0, 0, 1, 0),
								style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
							)
						}
						ui.Row().Style(rowAttrs...).Children(func() {
							ui.Box().Style(
								style.Width(7), style.Height(7), style.Radius(4),
								style.Background(s.palColor(func(p palette) style.Color { return agentBrandHue(p, rt) })),
								style.NoShrink(true),
							)
							runtimeLogo(rt, 15)
							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
								ui.Text(runtimeName(rt)).Style(
									style.FontSize(12.5), style.FontWeight(580),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true), style.Ellipsis("…"),
								)
								ui.Text(func() string {
									_ = rx.language.Get()
									rs := rsFn()
									sub := fmt.Sprintf("%d %s · %d %s", rs.Turns, s.tr("Turns"), rs.Threads, s.tr("Conversation"))
									if rs.AvgTokPerSec > 0 {
										sub += fmt.Sprintf(" · %.0f tok/s", math.Round(rs.AvgTokPerSec))
									}
									if rtHit, ok := domain.CacheHitRate(rs.InputTokens, rs.CacheReadTokens, rs.CacheWriteTokens); ok {
										sub += fmt.Sprintf(" · %s %.0f%%", s.tr("Hit"), math.Round(rtHit))
									}
									return sub
								}).Style(
									style.FontSize(10.5), style.FontFeatures("tnum"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.SingleLine(true), style.Ellipsis("…"),
								)
							})
							ui.Column().Style(style.Align(style.End), style.Gap(1), style.NoShrink(true)).Children(func() {
								applyNumericContentTransition(
									ui.Text(func() string {
										rs := rsFn()
										if useTokensMemo.Get() {
											if rs.TotalTokens > 0 {
												return formatTokenCount(rs.TotalTokens)
											}
											return "0"
										}
										return fmt.Sprintf("%d", rs.Threads)
									}).Key("usage-agent-val-"+rt).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontFeatures("tnum"), style.FontSize(12.5), style.FontWeight(640),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true),
									),
									rmInit, instInit,
								)
								applyNumericContentTransition(
									ui.Text(func() string { return fmt.Sprintf("%d%%", pctFn()) }).
										Key("usage-agent-pct-"+rt).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontFeatures("tnum"), style.FontSize(10.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									),
									rmInit, instInit,
								)
							})
						})
					}
				})
			})
		})
	})

	// 3. Bottom Leaderboards: Project Activity + Top Models (2-column when models exist)
	hasProjectsFn := func() bool { return len(rx.projects.Get()) > 0 }
	hasModelsFn := func() bool { return len(statsMemo.Get().ByModel) > 0 }

	ui.Show(func() bool { return hasProjectsFn() || hasModelsFn() }, func() {
		ui.Row().Style(
			style.Width(style.Fill), style.Gap(12), style.Align(style.Stretch),
			style.Dynamic(func() style.Attr {
				if isNarrow() || !hasProjectsFn() || !hasModelsFn() {
					return style.Direction(style.Vertical)
				}
				return style.Direction(style.Horizontal)
			}),
		).Children(func() {
			ui.Show(hasProjectsFn, func() {
				pCard := ui.Column().Key("usage-projects-card").Style(
					style.Padding(15, 16), style.Gap(10), style.Radius(14),
					style.Overflow(style.Clip), style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						attrs := []style.Attr{
							style.BorderColor(settingsGlassCardBorder(p)),
							style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
						}
						if !isNarrow() && hasModelsFn() {
							attrs = append(attrs, style.Grow(12), style.Basis(0), style.MinWidth(0))
						} else {
							attrs = append(attrs, style.Width(style.Fill))
						}
						return style.Of(attrs...)
					}),
				).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })

				pCard.Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween)).Children(func() {
						ui.Text(s.trSig("Project activity")).Style(
							style.FontSize(13.5), style.FontWeight(650),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true),
						)
						ui.Text(func() string { return fmt.Sprintf("%d", len(rx.projects.Get())) }).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontFeatures("tnum"), style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true),
						)
					})

					ui.Dynamic(func() {
						_ = rx.language.Get()
						st := statsMemo.Get()
						projs := rx.projects.Get()
						projStatsByID := make(map[string]domain.ProjectUsageStat, len(st.ByProject))
						var maxProjScore float64
						for _, ps := range st.ByProject {
							projStatsByID[ps.ProjectID] = ps
							score := float64(ps.TotalTokens)
							if score == 0 {
								score = float64(ps.Turns*100 + ps.Threads)
							}
							if score > maxProjScore {
								maxProjScore = score
							}
						}
						orderedProjs := append([]domain.Project(nil), projs...)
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

						ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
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
								rowAttrs := []style.Attr{style.Width(style.Fill), style.Padding(9, 2), style.Gap(10), style.Align(style.Center)}
								if i < len(orderedProjs)-1 {
									rowAttrs = append(rowAttrs,
										style.BorderWidth(0, 0, 1, 0),
										style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
									)
								}
								ui.Row().Style(rowAttrs...).Children(func() {
									projectBadge(proj, func() bool { return s.pal().Dark }, 24)
									ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
										ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
											ui.Text(proj.Name).Style(
												style.FontSize(12.5), style.FontWeight(580),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
												style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
											)
											branchLbl := proj.Branch
											if branchLbl == "" {
												branchLbl = s.tr("Local folder")
											}
											ui.Row().Style(
												style.Height(18), style.Padding(0, 6), style.Gap(3), style.Radius(999),
												style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
												style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.50, 0.38) })),
												style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
											).Children(func() {
												ic := kubai.Folder()
												if proj.Branch != "" {
													ic = kubai.GitBranch()
												}
												ui.Icon(ic).Style(
													style.FontSize(10),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
													style.NoShrink(true),
												)
												ui.Text(branchLbl).Style(
													style.Font(func() string { return s.pal().CodeFont }),
													style.FontSize(10),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
													style.SingleLine(true),
												)
											})
										})
										ui.Row().Style(
											style.Width(style.Fill), style.Height(4), style.Radius(2),
											style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTrackBg(p) })),
											style.Overflow(style.Clip),
										).Children(func() {
											if pct > 0 {
												bar := ui.Box().Style(
													style.Height(style.Fill), style.Width(style.Percent(max(float32(4), pct))),
													style.Radius(2),
													style.Dynamic(func() style.Attr {
														p := s.pal()
														if p.Nebula {
															return style.Background(style.Transparent)
														}
														return style.Background(p.Accent.Alpha(0.75))
													}),
												)
												ui.Effect(func() {
													_ = s.pal()
													bar.Repaint()
												})
												bar.Draw(func(pt *ui.Painter, r ui.Rect) {
													p := s.palPeek()
													if !p.Nebula {
														return
													}
													pt.FillGradient(r, ui.LinearGradient{
														Angle: 90,
														Stops: []ui.GradientStop{
															{Color: p.SendGrad[0], At: 0},
															{Color: p.SendGrad[1], At: 1},
														},
													}, 2)
												})
											}
										})
									})
									ui.Column().Style(style.Align(style.End), style.Gap(1), style.NoShrink(true)).Children(func() {
										topVal := fmt.Sprintf("%d %s", ps.Threads, s.tr("Conversation"))
										if ps.TotalTokens > 0 {
											topVal = formatTokenCount(ps.TotalTokens) + " tok"
										}
										ui.Text(topVal).Style(
											style.Font(func() string { return s.pal().CodeFont }),
											style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(620),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true),
										)
										ui.Text(fmt.Sprintf("%d %s · %d %s", ps.Turns, s.tr("Turns"), ps.Threads, s.tr("Conversation"))).Style(
											style.FontSize(10.5), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.SingleLine(true),
										)
									})
								})
							}
						})
					})
				})
			})

			ui.Show(hasModelsFn, func() {
				mCard := ui.Column().Key("usage-models-card").Style(
					style.Padding(15, 16), style.Gap(10), style.Radius(14),
					style.Overflow(style.Clip), style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						attrs := []style.Attr{
							style.BorderColor(settingsGlassCardBorder(p)),
							style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
						}
						if !isNarrow() && hasProjectsFn() {
							attrs = append(attrs, style.Grow(10), style.Basis(0), style.MinWidth(0))
						} else {
							attrs = append(attrs, style.Width(style.Fill))
						}
						return style.Of(attrs...)
					}),
				).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) })

				mCard.Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween)).Children(func() {
						ui.Text(s.trSig("Top models")).Style(
							style.FontSize(13.5), style.FontWeight(650),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true),
						)
						ui.Text(func() string { return fmt.Sprintf("%d", len(statsMemo.Get().ByModel)) }).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontFeatures("tnum"), style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true),
						)
					})
					ui.Dynamic(func() {
						_ = rx.language.Get()
						st := statsMemo.Get()
						limit := min(5, len(st.ByModel))
						ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
							for i := 0; i < limit; i++ {
								ms := st.ByModel[i]
								name := displayModelName(s, ms.Runtime, ms.Model, "")
								rowAttrs := []style.Attr{style.Width(style.Fill), style.Padding(9, 2), style.Gap(8), style.Align(style.Center)}
								if i < limit-1 {
									rowAttrs = append(rowAttrs,
										style.BorderWidth(0, 0, 1, 0),
										style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
									)
								}
								ui.Row().Style(rowAttrs...).Children(func() {
									modelLogo(ms.Runtime, ms.Model, 15)
									ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
										ui.Text(name).Style(
											style.FontSize(12.5), style.FontWeight(580),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true), style.Ellipsis("…"),
										)
										sub := runtimeName(ms.Runtime)
										if ms.AvgTokPerSec > 0 {
											sub += fmt.Sprintf(" · %.0f tok/s", math.Round(ms.AvgTokPerSec))
										}
										if mHit, ok := domain.CacheHitRate(ms.InputTokens, ms.CacheReadTokens, ms.CacheWriteTokens); ok {
											sub += fmt.Sprintf(" · %s %.0f%%", s.tr("Hit"), math.Round(mHit))
										}
										ui.Text(sub).Style(
											style.FontSize(10.5), style.FontFeatures("tnum"),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.SingleLine(true), style.Ellipsis("…"),
										)
									})
									ui.Column().Style(style.Align(style.End), style.Gap(1), style.NoShrink(true)).Children(func() {
										valTxt := fmt.Sprintf("%d %s", ms.Turns, s.tr("Turns"))
										if ms.TotalTokens > 0 {
											valTxt = formatTokenCount(ms.TotalTokens)
										}
										ui.Text(valTxt).Style(
											style.Font(func() string { return s.pal().CodeFont }),
											style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(620),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true),
										)
										if ms.TotalTokens > 0 {
											ui.Text(fmt.Sprintf("%d %s", ms.Turns, s.tr("Turns"))).Style(
												style.FontSize(10.5), style.FontFeatures("tnum"),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true),
											)
										}
									})
								})
							}
						})
					})
				})
			})
		})
	})
}

// nebulaTightestWindow returns the short window label ("5h" / "周" / "日") and
// remaining percent of the provider's most constrained quota bucket within its
// prioritized bucket set (for AGY: active model group, or Gemini Models by default).
func nebulaTightestWindow(s *desktop, it providerQuotaOverview) (string, float64) {
	buckets := it.PrimaryBuckets
	if len(buckets) == 0 {
		buckets = it.Buckets
	}
	label, best := "", 101.0
	for _, b := range buckets {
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

type usageTrendSummary struct {
	totalTurns  int
	totalTokens int64
	avgTurns    float64
	avgTokens   float64
	maxVal      float64
	peakIdx     int
	peakDate    string
	activeDays  int
	streakDays  int
	deltaPct    float64
	hasDelta    bool
}

func shortUsageDate(date string) string {
	if len(date) >= 10 {
		return date[5:10]
	}
	return date
}

func formatUsageAvg(v float64, byTokens bool) string {
	if v <= 0 {
		return "0"
	}
	if byTokens {
		return formatTokenCount(int64(math.Round(v)))
	}
	if v >= 100 {
		return fmt.Sprintf("%.0f", math.Round(v))
	}
	return fmt.Sprintf("%.1f", v)
}

// usageWindowBuckets returns exactly wantDays trailing local-day buckets ending at the
// latest day in daily (or now.Local() if daily is empty), left-padding older dates with zeros
// when a fixture or legacy daemon returned fewer days.
func usageWindowBuckets(daily []domain.UsageDayBucket, wantDays int, now time.Time) []domain.UsageDayBucket {
	if wantDays <= 0 {
		wantDays = 14
	}
	if len(daily) >= wantDays {
		return daily[len(daily)-wantDays:]
	}
	out := make([]domain.UsageDayBucket, wantDays)
	loc := now.Local().Location()
	if len(daily) == 0 {
		localNow := now.Local()
		today := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, loc)
		start := today.AddDate(0, 0, -(wantDays - 1))
		for i := 0; i < wantDays; i++ {
			out[i] = domain.UsageDayBucket{Date: start.AddDate(0, 0, i).Format("2006-01-02")}
		}
		return out
	}
	pad := wantDays - len(daily)
	firstDay, err := time.ParseInLocation("2006-01-02", daily[0].Date, loc)
	if err != nil {
		localNow := now.Local()
		today := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, loc)
		firstDay = today.AddDate(0, 0, -(len(daily) - 1))
	}
	for i := 0; i < pad; i++ {
		d := firstDay.AddDate(0, 0, -(pad - i))
		out[i] = domain.UsageDayBucket{Date: d.Format("2006-01-02")}
	}
	copy(out[pad:], daily)
	return out
}

func computeUsageTrendSummary(window, fullDaily []domain.UsageDayBucket, byTokens bool) usageTrendSummary {
	var out usageTrendSummary
	out.peakIdx = -1
	if len(window) == 0 {
		return out
	}
	for i, d := range window {
		out.totalTurns += d.Turns
		out.totalTokens += d.TotalTokens
		if d.Turns > 0 || d.TotalTokens > 0 {
			out.activeDays++
		}
		v := float64(d.Turns)
		if byTokens {
			v = float64(d.TotalTokens)
		}
		if v > out.maxVal {
			out.maxVal = v
			out.peakIdx = i
			out.peakDate = d.Date
		}
	}
	n := float64(len(window))
	out.avgTurns = float64(out.totalTurns) / n
	out.avgTokens = float64(out.totalTokens) / n

	streakSrc := fullDaily
	if len(streakSrc) < len(window) {
		streakSrc = window
	}
	end := len(streakSrc) - 1
	if end >= 0 && streakSrc[end].Turns == 0 && streakSrc[end].TotalTokens == 0 {
		end--
	}
	for i := end; i >= 0; i-- {
		if streakSrc[i].Turns > 0 || streakSrc[i].TotalTokens > 0 {
			out.streakDays++
		} else {
			break
		}
	}

	sumSlice := func(sl []domain.UsageDayBucket) float64 {
		var tot float64
		for _, d := range sl {
			if byTokens {
				tot += float64(d.TotalTokens)
			} else {
				tot += float64(d.Turns)
			}
		}
		return tot
	}
	var curHalf, prevHalf float64
	if len(window) == 7 && len(fullDaily) >= 14 {
		curHalf = sumSlice(fullDaily[len(fullDaily)-7:])
		prevHalf = sumSlice(fullDaily[len(fullDaily)-14 : len(fullDaily)-7])
	} else if half := len(window) / 2; half > 0 {
		curHalf = sumSlice(window[len(window)-half:])
		prevHalf = sumSlice(window[:half])
	}
	if prevHalf > 0 {
		out.deltaPct = ((curHalf - prevHalf) / prevHalf) * 100
		out.hasDelta = true
	}
	return out
}

func (s *desktop) renderUsageActivityRhythm(statsMemo *ui.Memo[domain.UsageStats], windowFn func() []domain.UsageDayBucket, narrow func() bool) {
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	type rhythmData struct {
		hourly     [24]int
		maxHourVal int
		peakHour   int
		weekdays   [7]int
		maxWDVal   int
		peakWD     int
	}
	rhythmMemo := ui.NewMemo(func() rhythmData {
		stats := statsMemo.Get()
		window := windowFn()
		var out rhythmData
		out.peakHour = -1
		out.peakWD = -1

		if len(stats.HourlyTurns) == 24 {
			for h := 0; h < 24; h++ {
				out.hourly[h] = stats.HourlyTurns[h]
				if out.hourly[h] > out.maxHourVal {
					out.maxHourVal = out.hourly[h]
					out.peakHour = h
				}
			}
		}

		hasWeekdayData := false
		if len(stats.WeekdayTurns) == 7 {
			for i := 0; i < 7; i++ {
				out.weekdays[i] = stats.WeekdayTurns[i]
				if out.weekdays[i] > 0 {
					hasWeekdayData = true
				}
			}
		}
		if !hasWeekdayData {
			for _, d := range window {
				if d.Turns <= 0 {
					continue
				}
				if tm, err := time.Parse("2006-01-02", d.Date); err == nil {
					wd := (int(tm.Weekday()) + 6) % 7
					out.weekdays[wd] += d.Turns
				}
			}
		}
		for i := 0; i < 7; i++ {
			if out.weekdays[i] > out.maxWDVal {
				out.maxWDVal = out.weekdays[i]
				out.peakWD = i
			}
		}
		return out
	})

	wdShortKeys := [7]string{"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}
	wdDisplayName := func(idx int) string {
		if idx < 0 || idx >= 7 {
			return ""
		}
		lbl := s.tr(wdShortKeys[idx])
		if s.isZH() {
			return "周" + lbl
		}
		return lbl
	}

	hovHourSig := ui.NewSignal(-1)
	hovWDSig := ui.NewSignal(-1)

	rhythmHost := ui.Row().Key("usage-trend-rhythm").Style(
		style.Width(style.Fill), style.Padding(9, 2, 0, 2),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
		style.Align(style.Start), style.BorderWidth(1, 0, 0, 0),
		style.Dynamic(func() style.Attr {
			if isNarrow() {
				return style.Of(style.Direction(style.Vertical), style.Gap(10))
			}
			return style.Of(style.Direction(style.Horizontal), style.Gap(16))
		}),
	)

	rhythmHost.Children(func() {
		// Left: 24-Hour Active Rhythm
		ui.Column().Key("usage-rhythm-hours").Style(
			style.Gap(5),
			style.Dynamic(func() style.Attr {
				if isNarrow() {
					return style.Width(style.Fill)
				}
				return style.Of(style.Grow(13), style.Basis(0), style.MinWidth(0))
			}),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(6)).Children(func() {
				ui.Text(s.trSig("Hourly rhythm")).Style(
					style.FontSize(10.5), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
				)
				ui.Text(func() string {
					_ = rx.language.Get()
					rd := rhythmMemo.Get()
					hr := hovHourSig.Get()
					if hr >= 0 && hr < 24 {
						return fmt.Sprintf("%02d:00 · %d %s", hr, rd.hourly[hr], s.tr("Turns"))
					}
					if rd.peakHour >= 0 {
						return fmt.Sprintf("%s %02d:00", s.tr("Peak hour"), rd.peakHour)
					}
					return s.tr("No hourly data yet")
				}).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontFeatures("tnum"), style.FontSize(10),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
			})

			ui.Row().Key("usage-rhythm-hour-bars").Style(style.Width(style.Fill), style.Height(26), style.Gap(2), style.Align(style.End)).Children(func() {
				for h := 0; h < 24; h++ {
					hr := h
					slot := ui.Box().Key(fmt.Sprintf("rhythm-h-%d", hr)).Style(
						style.Grow(1), style.Basis(0), style.Height(style.Fill), style.Cursor(style.CursorPointer),
					)
					slot.OnHover(func(in bool) {
						if in {
							hovHourSig.Set(hr)
						} else if hovHourSig.Peek() == hr {
							hovHourSig.Set(-1)
						}
					})
					ui.Effect(func() {
						_ = rhythmMemo.Get()
						_ = hovHourSig.Get() == hr
						_ = s.pal()
						slot.Repaint()
					})
					slot.Draw(func(pt *ui.Painter, r ui.Rect) {
						if r.W <= 0.5 || r.H <= 2 {
							return
						}
						p := s.palPeek()
						rd := rhythmMemo.Peek()
						cnt := rd.hourly[hr]
						isHov := hovHourSig.Peek() == hr
						isPeak := rd.peakHour == hr && rd.maxHourVal > 0
						if isHov {
							pt.Fill(r, p.Accent.Alpha(0.10), 2)
						}
						if rd.maxHourVal == 0 || cnt == 0 {
							pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 2.5, W: r.W, H: 2.5}, p.BorderSubtle.Alpha(0.75), 1.2)
							return
						}
						frac := float32(cnt) / float32(rd.maxHourVal)
						bh := max(float32(4), (r.H-2)*frac)
						col := p.Accent.Alpha(0.28 + 0.45*frac)
						if isPeak || isHov {
							col = p.Accent
						}
						pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - bh, W: r.W, H: bh}, col, min(2, r.W/2))
					})
				}
			})

			ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween)).Children(func() {
				for _, tick := range []string{"00", "06", "12", "18", "23"} {
					ui.Text(tick).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontFeatures("tnum"), style.FontSize(9),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.85) })),
						style.SingleLine(true),
					)
				}
			})
		})

		// Right: Mon–Sun Weekday Distribution
		ui.Column().Key("usage-rhythm-weekdays").Style(
			style.Gap(5),
			style.Dynamic(func() style.Attr {
				if isNarrow() {
					return style.Width(style.Fill)
				}
				return style.Of(style.Grow(9), style.Basis(0), style.MinWidth(0))
			}),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Justify(style.SpaceBetween), style.Gap(6)).Children(func() {
				ui.Text(s.trSig("Weekday rhythm")).Style(
					style.FontSize(10.5), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
				)
				ui.Text(func() string {
					_ = rx.language.Get()
					rd := rhythmMemo.Get()
					wd := hovWDSig.Get()
					if wd >= 0 && wd < 7 {
						return fmt.Sprintf("%s · %d %s", wdDisplayName(wd), rd.weekdays[wd], s.tr("Turns"))
					}
					if rd.peakWD >= 0 {
						return fmt.Sprintf("%s %s", s.tr("Busiest"), wdDisplayName(rd.peakWD))
					}
					return "—"
				}).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontFeatures("tnum"), style.FontSize(10),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
			})

			ui.Row().Key("usage-rhythm-wd-bars").Style(style.Width(style.Fill), style.Height(26), style.Gap(4), style.Align(style.End)).Children(func() {
				for i := 0; i < 7; i++ {
					wd := i
					slot := ui.Box().Key(fmt.Sprintf("rhythm-wd-%d", wd)).Style(
						style.Grow(1), style.Basis(0), style.Height(style.Fill), style.Cursor(style.CursorPointer),
					)
					slot.OnHover(func(in bool) {
						if in {
							hovWDSig.Set(wd)
						} else if hovWDSig.Peek() == wd {
							hovWDSig.Set(-1)
						}
					})
					ui.Effect(func() {
						_ = rhythmMemo.Get()
						_ = hovWDSig.Get() == wd
						_ = s.pal()
						slot.Repaint()
					})
					slot.Draw(func(pt *ui.Painter, r ui.Rect) {
						if r.W <= 0.5 || r.H <= 2 {
							return
						}
						p := s.palPeek()
						rd := rhythmMemo.Peek()
						cnt := rd.weekdays[wd]
						isHov := hovWDSig.Peek() == wd
						isPeak := rd.peakWD == wd && rd.maxWDVal > 0
						if isHov {
							pt.Fill(r, p.Accent.Alpha(0.10), 3)
						}
						barW := min(r.W, float32(16))
						bx := r.X + (r.W-barW)/2
						if rd.maxWDVal == 0 || cnt == 0 {
							pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - 2.5, W: barW, H: 2.5}, p.BorderSubtle.Alpha(0.75), 1.2)
							return
						}
						frac := float32(cnt) / float32(rd.maxWDVal)
						bh := max(float32(4), (r.H-2)*frac)
						col := p.Accent.Alpha(0.32 + 0.42*frac)
						if isPeak || isHov {
							col = p.Accent
						}
						pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - bh, W: barW, H: bh}, col, 2.5)
					})
				}
			})

			ui.Row().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
				for i := 0; i < 7; i++ {
					wd := i
					ui.Box().Style(style.Grow(1), style.Basis(0), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
						ui.Text(s.trSig(wdShortKeys[wd])).Style(
							style.FontSize(9.5), style.SingleLine(true),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								rd := rhythmMemo.Get()
								if rd.peakWD == wd && rd.maxWDVal > 0 {
									return style.Of(style.FontWeight(620), style.TextColor(p.Accent))
								}
								return style.Of(style.FontWeight(450), style.TextColor(p.TextSubtle.Alpha(0.85)))
							}),
						)
					})
				}
			})
		})
	})
}
