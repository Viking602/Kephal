package ui

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

// ============================================================================
// GPU-Budgeted Motion Presets & Vector Cockpit Primitives (Kephal HUD)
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

type arcGaugeColorState struct {
	initialized bool
	from        ui.Color
	target      ui.Color
}

// cockpitArcGauge draws Kephal's signature open-bottom 270° instrument arc gauge
// (sweeping smoothly from -135° to +135° with a luminous end-cap node).
// Supports both smooth mount-entrance sweep (bounded to 420ms) and live value transitions
// via finite AnimateTo, dropping to 0 FPS (0% GPU) immediately upon settling.
func cockpitArcGauge(c *ui.Context, key string, diameter, stroke, pct float32, enterAt time.Time, delay time.Duration, fg, track ui.Color, center func()) ui.Element {
	return cockpitArcGaugeWithMotion(c, key, diameter, stroke, pct, enterAt, delay, fg, track, c.Preferences().ReduceMotion, center)
}

func cockpitArcGaugeWithMotion(c *ui.Context, key string, diameter, stroke, pct float32, enterAt time.Time, delay time.Duration, fg, track ui.Color, reduceMotion bool, center func()) ui.Element {
	clamped := pct
	if clamped < 0 {
		clamped = 0
	}
	if clamped > 100 {
		clamped = 100
	}
	el := ui.Box(c.Key(key)).Size(diameter, diameter).Center().Shrink(0)
	rm := reduceMotion || c.Preferences().ReduceMotion
	anim := hudGaugeAnim
	anim.Delay = delay

	var shown float32
	paintFg := fg
	colMoving := false
	if rm {
		shown = el.Jump("cockpit-arc", clamped)
		el.Jump("arc-col-k", 1)
	} else {
		shown = el.AnimateTo("cockpit-arc", clamped, anim)
		cst := ui.Local(el, "arc-col-st", func() arcGaugeColorState {
			return arcGaugeColorState{initialized: true, from: fg, target: fg}
		})
		colAnim := hudGaugeAnim
		colAnim.Delay = 0
		if cst.target != fg {
			curK := el.AnimateTo("arc-col-k", 1, colAnim)
			cst.from = cst.from.Mix(cst.target, clamp01(curK))
			cst.target = fg
			el.Jump("arc-col-k", 0)
		}
		colK := el.AnimateTo("arc-col-k", 1, colAnim)
		paintFg = cst.from.Mix(cst.target, clamp01(colK))
		colMoving = !el.Settled("arc-col-k")
	}

	emitHUDContinuity(key, hudContinuitySnapshot{
		Value:        shown,
		Target:       clamped,
		InFlight:     !el.Settled("cockpit-arc") || colMoving,
		ReduceMotion: rm,
	})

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
		if !rm && !enterAt.IsZero() {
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
			pt.FillPath(dot.Circle(sx, sy, stroke*0.56), paintFg)
			return
		}
		if frac > 1 {
			frac = 1
		}
		fgArc, ex, ey := buildArc(frac)
		pt.StrokePath(fgArc.Cap(ui.RoundCap), stroke, paintFg)
		var tipHalo, tipCore ui.Path
		pt.FillPath(tipHalo.Circle(ex, ey, stroke*0.72), paintFg.Alpha(0.28))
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

// orbitalStatusNode paints Kephal's theme-adaptive Kubai Line task progress status glyph.
// Active mode runs smooth vector animation (list-checks in headers, 8-spoke loader in compact tabs);
// settled/idle modes render crisp static Kubai Line icons at strictly 0 FPS.
func orbitalStatusNode(c *ui.Context, key string, size float32, active, done bool, p palette) ui.Element {
	el := ui.Box(c.Key(key)).Size(size, size).Center().Shrink(0)
	reduceMotion := p.ReduceMotion || c.Preferences().ReduceMotion
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		var kind kubaiMotionKind
		var cols kubaiMotionColors
		anim := false
		switch {
		case done:
			kind = kubaiMotionCircleCheck
			cols = resolveKubaiThemeColors(p, p.Dark, phaseDone)
		case active:
			if size >= 15 {
				kind = kubaiMotionListChecks
			} else {
				kind = kubaiMotionLoader
			}
			cols = resolveKubaiThemeColors(p, p.Dark, phaseThinking)
			anim = !reduceMotion
		default:
			kind = kubaiMotionListTodo
			base := resolveKubaiThemeColors(p, p.Dark, phaseIdle)
			cols = kubaiMotionColors{
				Primary:   p.TextSubtle.Alpha(0.78),
				Secondary: base.Primary.Alpha(0.80),
				Tint:      p.TextSubtle.Alpha(0.08),
			}
		}
		var t float64
		if anim {
			pt.AnimationFrameRate(30)
			t = float64(pt.Now().UnixMilli()%600000) / 1000.0
		}
		paintKubaiMotionIcon(pt, kind, r, t, cols, 1.0, anim)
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
	Runtime          string
	ProviderID       string // original CustomModelProvider.ID when IsCustomProvider is true
	IsCustomProvider bool
	LogoSlug         string
	Name             string
	ShortName        string
	Plan             string
	Email            string
	Buckets          []agent.QuotaBucket
	PrimaryBuckets   []agent.QuotaBucket
	MinRem           float64
	WeeklyRem        float64
	HasWeekly        bool
	StatusText       string
	StatusFg         ui.Color
	StatusBg         ui.Color
	QuotaNote        string
	Credits          string
	ResetCredits     int
}

type quotaBucketGroup struct {
	Name    string
	Buckets []agent.QuotaBucket
}

// groupQuotaBuckets partitions quota buckets by trimmed Group name while preserving
// first-seen encounter order (so group 0 matches any preferred ordering such as
// partitionAGYBuckets). Works for any runtime with multiple bucket groups without
// hardcoding agent IDs.
func groupQuotaBuckets(buckets []agent.QuotaBucket) []quotaBucketGroup {
	if len(buckets) == 0 {
		return nil
	}
	groups := make([]quotaBucketGroup, 0, 2)
	idxByName := make(map[string]int, 2)
	for _, b := range buckets {
		key := strings.TrimSpace(b.Group)
		if i, ok := idxByName[key]; ok {
			groups[i].Buckets = append(groups[i].Buckets, b)
		} else {
			idxByName[key] = len(groups)
			groups = append(groups, quotaBucketGroup{
				Name:    key,
				Buckets: []agent.QuotaBucket{b},
			})
		}
	}
	return groups
}

func (s *desktop) quotaStatusForBuckets(p palette, buckets []agent.QuotaBucket, note string) (statusText string, statusFg, statusBg ui.Color) {
	minRem := 100.0
	for _, b := range buckets {
		if rem := quotaRemainingPct(b); rem < minRem {
			minRem = rem
		}
	}
	statusText = s.tr("Healthy")
	statusFg = p.Success
	statusBg = p.SuccessSurface
	switch {
	case note != "":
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
	return statusText, statusFg, statusBg
}

func runtimeShortName(rt string) string {
	if d, ok := domain.RuntimeByID(rt); ok && d.Short != "" {
		return d.Short
	}
	return runtimeName(rt)
}

const (
	agyQuotaFamilyGemini    = "gemini"
	agyQuotaFamilyClaudeGPT = "claude-gpt"
)

func agyBucketFamily(b agent.QuotaBucket) string {
	combined := strings.ToLower(strings.TrimSpace(b.Group) + " " + strings.TrimSpace(b.ID) + " " + strings.TrimSpace(b.Label))
	switch {
	case strings.Contains(combined, "gemini"):
		return agyQuotaFamilyGemini
	case strings.Contains(combined, "claude") || strings.Contains(combined, "gpt") || strings.Contains(combined, "3p"):
		return agyQuotaFamilyClaudeGPT
	default:
		return ""
	}
}

func agyModelQuotaFamily(modelID string) string {
	m := strings.ToLower(strings.TrimSpace(modelID))
	if m == "" {
		return ""
	}
	switch {
	case strings.Contains(m, "claude") || strings.Contains(m, "sonnet") || strings.Contains(m, "opus") || strings.Contains(m, "haiku") ||
		strings.Contains(m, "gpt") || strings.Contains(m, "codex") ||
		strings.HasPrefix(m, "o1") || strings.HasPrefix(m, "o3") || strings.HasPrefix(m, "o4"):
		return agyQuotaFamilyClaudeGPT
	case strings.Contains(m, "gemini") || strings.Contains(m, "gemma"):
		return agyQuotaFamilyGemini
	default:
		return ""
	}
}

// activeAGYModel returns the model currently in use on AGY:
// 1) active New Session composer if AGY is selected;
// 2) currently selected thread if it runs on AGY;
// 3) any currently running/dispatching AGY thread in the background.
// Returns "" when AGY is not actively in use.
func (s *desktop) activeAGYModel() string {
	resolveModel := func(m string) string {
		if m = strings.TrimSpace(m); m != "" {
			return m
		}
		return strings.TrimSpace(s.runtimeSettings.ConfigFor("agy").Model)
	}
	if s.composingNew {
		if strings.EqualFold(strings.TrimSpace(s.newRuntime), "agy") {
			return resolveModel(s.newModel)
		}
	} else if t, ok := s.current(); ok && strings.EqualFold(strings.TrimSpace(t.Runtime), "agy") {
		return resolveModel(t.Model)
	}
	threadByID := make(map[string]domain.Thread, len(s.snapshot.Threads))
	for _, th := range s.snapshot.Threads {
		threadByID[th.ID] = th
	}
	for _, r := range s.snapshot.Runs {
		if r.State != domain.Running && r.State != domain.Dispatching {
			continue
		}
		if th, ok := threadByID[r.ThreadID]; ok && strings.EqualFold(strings.TrimSpace(th.Runtime), "agy") {
			return resolveModel(th.Model)
		}
	}
	return ""
}

func (s *desktop) preferredAGYQuotaFamily() string {
	if fam := agyModelQuotaFamily(s.activeAGYModel()); fam != "" {
		return fam
	}
	return agyQuotaFamilyGemini
}

// partitionAGYBuckets places buckets matching preferredFamily ahead of other groups
// while keeping all buckets intact, and returns the preferred slice for headline metrics.
func partitionAGYBuckets(buckets []agent.QuotaBucket, preferredFamily string) (ordered, primary []agent.QuotaBucket) {
	if len(buckets) == 0 || preferredFamily == "" {
		return buckets, buckets
	}
	var head, tail []agent.QuotaBucket
	for _, b := range buckets {
		if agyBucketFamily(b) == preferredFamily {
			head = append(head, b)
		} else {
			tail = append(tail, b)
		}
	}
	if len(head) == 0 {
		return buckets, buckets
	}
	ordered = make([]agent.QuotaBucket, 0, len(buckets))
	ordered = append(ordered, head...)
	ordered = append(ordered, tail...)
	return ordered, head
}

func isNonSubscriptionAuthMethod(method string) bool {
	switch strings.ToLower(strings.TrimSpace(method)) {
	case "custom_providers", "api_key", "openai_api_key", "anthropic_api_key", "codex_bridge", "none":
		return true
	default:
		return false
	}
}

func hasLiveQuotaPayload(q *agent.QuotaInfo) bool {
	return q != nil && (len(q.Buckets) > 0 || q.Credits != "" || q.Unlimited || q.ResetCredits > 0)
}

func runtimeHasActiveSubscriptionQuota(rt string, info agent.Info) bool {
	cap, ok := domain.RuntimeSubscriptionQuotaCap(rt)
	if !ok || !info.Available {
		return false
	}
	if info.Account != nil {
		if !info.Account.IsOfficialOAuth() || isNonSubscriptionAuthMethod(info.Account.AuthMethod) {
			return false
		}
	}
	if hasLiveQuotaPayload(info.Quota) {
		return true
	}
	if info.Account == nil || !info.Account.LoggedIn {
		return false
	}
	plan := strings.TrimSpace(info.Account.Plan)
	if strings.EqualFold(strings.TrimSpace(info.Account.AuthMethod), "auth_token") && plan == "" {
		return false
	}
	if cap.RequirePlanMeta && plan == "" {
		return false
	}
	return true
}

func (s *desktop) orderedProviderQuotaInfos() []app.ProviderQuotaInfo {
	if len(s.providerQuotas) == 0 {
		return nil
	}
	out := make([]app.ProviderQuotaInfo, 0, len(s.providerQuotas))
	seen := make(map[string]bool, len(s.providerQuotas))
	disabled := make(map[string]bool)
	for _, prov := range s.runtimeSettings.ModelProviders {
		if !prov.Enabled {
			disabled[prov.ID] = true
			continue
		}
		if pq, ok := s.providerQuotas[prov.ID]; ok {
			if strings.TrimSpace(pq.ProviderName) == "" {
				pq.ProviderName = prov.Name
			}
			out = append(out, pq)
			seen[prov.ID] = true
		}
	}
	var extraIDs []string
	for id := range s.providerQuotas {
		if !seen[id] && !disabled[id] {
			extraIDs = append(extraIDs, id)
		}
	}
	sort.Strings(extraIDs)
	for _, id := range extraIDs {
		out = append(out, s.providerQuotas[id])
	}
	return out
}

func (s *desktop) collectProviderBalances() []app.ProviderQuotaInfo {
	infos := s.orderedProviderQuotaInfos()
	if len(infos) == 0 {
		return nil
	}
	var out []app.ProviderQuotaInfo
	for _, pq := range infos {
		if pq.Kind == app.ProviderQuotaKindBalance && strings.TrimSpace(pq.Balance) != "" && pq.Error == "" {
			out = append(out, pq)
		}
	}
	return out
}

func (s *desktop) collectCustomProviderQuotaErrors() []app.ProviderQuotaInfo {
	infos := s.orderedProviderQuotaInfos()
	if len(infos) == 0 {
		return nil
	}
	var out []app.ProviderQuotaInfo
	for _, pq := range infos {
		if pq.Kind == app.ProviderQuotaKindBuckets && pq.Error != "" && (pq.Quota == nil || len(pq.Quota.Buckets) == 0) {
			out = append(out, pq)
		}
	}
	return out
}

func (s *desktop) collectQuotaOverviews(p palette) []providerQuotaOverview {
	rts := domain.RegisteredRuntimes()
	out := make([]providerQuotaOverview, 0, len(rts)+len(s.providerQuotas))
	for _, rtDesc := range rts {
		rt := rtDesc.ID
		info, ok := s.probes[rt]
		if !ok || !runtimeHasActiveSubscriptionQuota(rt, info) || info.Quota == nil || len(info.Quota.Buckets) == 0 {
			continue
		}
		buckets := info.Quota.Buckets
		primary := buckets
		if rt == "agy" {
			buckets, primary = partitionAGYBuckets(buckets, s.preferredAGYQuotaFamily())
		}
		minRem := 100.0
		weeklyRem := -1.0
		for _, b := range primary {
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
		statusText, statusFg, statusBg := s.quotaStatusForBuckets(p, primary, info.Quota.Note)
		out = append(out, providerQuotaOverview{
			Runtime:        rt,
			LogoSlug:       rt,
			Name:           runtimeName(rt),
			ShortName:      runtimeShortName(rt),
			Plan:           plan,
			Email:          email,
			Buckets:        buckets,
			PrimaryBuckets: primary,
			MinRem:         minRem,
			WeeklyRem:      weeklyRem,
			HasWeekly:      weeklyRem >= 0,
			StatusText:     statusText,
			StatusFg:       statusFg,
			StatusBg:       statusBg,
			QuotaNote:      info.Quota.Note,
			Credits:        info.Quota.Credits,
			ResetCredits:   info.Quota.ResetCredits,
		})
	}

	// Append configured custom model providers that expose live time-windowed quotas
	// (e.g. OpenCode Go 5h/7d/30d windows, OpenRouter key limit, MiniMax Coding Plan).
	for _, pq := range s.orderedProviderQuotaInfos() {
		if pq.Kind != app.ProviderQuotaKindBuckets || pq.Quota == nil || len(pq.Quota.Buckets) == 0 {
			continue
		}
		buckets := pq.Quota.Buckets
		minRem := 100.0
		weeklyRem := -1.0
		for _, b := range buckets {
			rem := quotaRemainingPct(b)
			if rem < minRem {
				minRem = rem
			}
			lbl := strings.ToLower(strings.TrimSpace(b.Label))
			if (b.WindowMinutes >= 7*24*60 && b.WindowMinutes < 20*24*60) || strings.Contains(lbl, "7d") || strings.Contains(lbl, "week") {
				if weeklyRem < 0 || rem < weeklyRem {
					weeklyRem = rem
				}
			}
		}
		name := strings.TrimSpace(pq.ProviderName)
		if name == "" {
			name = pq.ProviderID
		}
		statusText, statusFg, statusBg := s.quotaStatusForBuckets(p, buckets, pq.Quota.Note)
		out = append(out, providerQuotaOverview{
			Runtime:          "prov:" + pq.ProviderID,
			ProviderID:       pq.ProviderID,
			IsCustomProvider: true,
			LogoSlug:         pq.ProviderID,
			Name:             name,
			ShortName:        name,
			Plan:             strings.TrimSpace(pq.Plan),
			Buckets:          buckets,
			PrimaryBuckets:   buckets,
			MinRem:           minRem,
			WeeklyRem:        weeklyRem,
			HasWeekly:        weeklyRem >= 0,
			StatusText:       statusText,
			StatusFg:         statusFg,
			StatusBg:         statusBg,
			QuotaNote:        pq.Quota.Note,
			Credits:          pq.Quota.Credits,
			ResetCredits:     pq.Quota.ResetCredits,
		})
	}
	return out
}

func (s *desktop) formatQuotaCreditsLabel(credits string) string {
	trimmed := strings.TrimSpace(credits)
	if trimmed == "" {
		return ""
	}
	if strings.HasPrefix(trimmed, "$") || strings.HasPrefix(trimmed, "¥") || strings.HasPrefix(trimmed, "€") || strings.HasPrefix(trimmed, "£") {
		return trimmed
	}
	return fmt.Sprintf("%s %s", trimmed, s.tr("Credits"))
}

func (s *desktop) formatBucketWindowLabel(b agent.QuotaBucket) string {
	lbl := strings.ToLower(strings.TrimSpace(b.Label))
	switch {
	case b.WindowMinutes == 300 || lbl == "5h" || lbl == "5h window" || lbl == "rolling":
		if s.isZH() {
			return "5h 窗口"
		}
		return "5h"
	case b.WindowMinutes >= 28*24*60 || lbl == "30d" || strings.Contains(lbl, "month"):
		if s.isZH() {
			return "月额度"
		}
		return "30d"
	case b.WindowMinutes == 10080 || lbl == "7d" || strings.Contains(lbl, "week"):
		if s.isZH() {
			return "周额度"
		}
		return "7d"
	case b.WindowMinutes == 1440 || lbl == "24h" || lbl == "1d" || strings.Contains(lbl, "daily"):
		if s.isZH() {
			return "日额度"
		}
		return "24h"
	case lbl == "key limit":
		if s.isZH() {
			return "密钥限额"
		}
		return "Key limit"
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
		return "Soon"
	}
	eta := s.formatResetEtaShort(unixSec, now)
	loc := now.Location()
	if loc == nil {
		loc = time.Local
	}
	t := time.Unix(unixSec, 0).In(loc)
	y1, m1, d1 := now.In(loc).Date()
	y2, m2, d2 := t.Date()
	if d < 24*time.Hour && y1 == y2 && m1 == m2 && d1 == d2 {
		return t.Format("15:04") + " · " + eta
	}
	ms := s.formatResetMilestone(unixSec, now)
	if ms == "" {
		return eta
	}
	return ms + " · " + eta
}

func (s *desktop) formatResetMilestone(unixSec int64, now time.Time) string {
	if unixSec <= 0 {
		return ""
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
	clock := t.Format("15:04")
	if dayDiff == 0 {
		if s.isZH() {
			return "今天 " + clock
		}
		return "Today " + clock
	}
	if dayDiff == 1 {
		if s.isZH() {
			return "明天 " + clock
		}
		return "Tom " + clock
	}
	if dayDiff < 0 || dayDiff >= 7 {
		return t.Format("01/02 15:04")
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
	reduceMotion := s.reduceMotion(c)

	// Pick the primary remaining percentage to surface on the compact capsule:
	// surface critically low quota (<=20%) immediately; otherwise prefer the active thread's
	// runtime quota, falling back to the tightest remaining quota across connected providers.
	activeRT := ""
	if s.composingNew {
		activeRT = s.newRuntime
	} else if cur, ok := s.current(); ok {
		activeRT = cur.Runtime
	}
	summaryPct := -1.0
	minPct := 101.0
	activePct := -1.0
	tipParts := make([]string, 0, len(items))
	for _, it := range items {
		_, wpct := nebulaTightestWindow(s, it)
		if wpct < minPct {
			minPct = wpct
		}
		if strings.EqualFold(it.Runtime, activeRT) {
			activePct = wpct
		}
		tipParts = append(tipParts, fmt.Sprintf("%s %.0f%%", it.ShortName, math.Round(wpct)))
	}
	switch {
	case minPct <= 20:
		summaryPct = minPct
	case activePct >= 0:
		summaryPct = activePct
	default:
		summaryPct = minPct
	}
	if summaryPct < 0 || summaryPct > 100 {
		summaryPct = 0
	}

	pillBg := ui.RGBA(255, 255, 255, 0.44)
	pillHov := ui.RGBA(255, 255, 255, 0.68)
	trackCol := ui.RGBA(24, 28, 36, 0.12)
	barCol := p.Primary.Alpha(0.80)
	if p.Mono && !p.Dark {
		pillBg = ui.RGBA(255, 255, 255, 0.36)
		pillHov = ui.RGBA(255, 255, 255, 0.58)
		barCol = ui.RGBA(32, 36, 44, 0.76)
	} else if p.Spring && !p.Dark {
		trackCol = ui.RGBA(36, 48, 52, 0.13)
		barCol = ui.Hex("#1E8C80")
	} else if p.Nebula && !p.Dark {
		trackCol = ui.RGBA(48, 36, 108, 0.13)
		barCol = ui.Hex("#6D28D9")
	} else if p.Dark {
		pillBg = ui.RGBA(255, 255, 255, 0.085)
		pillHov = ui.RGBA(255, 255, 255, 0.135)
		trackCol = ui.RGBA(255, 255, 255, 0.15)
		barCol = ui.RGBA(232, 234, 242, 0.80)
		if p.Spring {
			barCol = ui.Hex("#4AC2B2")
		} else if p.Nebula && !p.Mono {
			barCol = ui.Hex("#A78BFA")
		}
	}
	pctCol := p.Text
	if summaryPct <= 20 {
		barCol = hudHealthColor(p, summaryPct)
		pctCol = barCol
	}

	btn := ui.ButtonBase(c.Key("header-quota-pill")).Label(s.tr("Provider quota")).
		Height(28).Padding(0, 11, 0, 10).Gap(7).Radius(14).
		AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).
		Background(pillBg).Border(1, ui.Transparent).
		Transition(s.withEnterMotion(p.Transition, reduceMotion, ui.Motion{Opacity: 0, Scale: 0.96, Y: -3}))
	if btn.Hovered() || s.quotaPopOpen {
		btn.Background(pillHov).BorderColor(p.Border)
	}

	chevProg := s.animatedDisclosureProgress(btn, "hdr-quota-chev", s.quotaPopOpen, reduceMotion)
	popSt := ui.Local(btn, "hdr-quota-pop-open-st", func() *struct {
		wasOpen bool
		entered time.Time
	} {
		return &struct {
			wasOpen bool
			entered time.Time
		}{}
	})
	if s.quotaPopOpen && !(*popSt).wasOpen {
		(*popSt).entered = c.Now()
	}
	(*popSt).wasOpen = s.quotaPopOpen
	popEntered := (*popSt).entered

	caption := s.tr("Provider quota")
	if !s.isZH() {
		caption = "Quota"
	}

	btn.Children(func() {
		ui.Icon(c, kubai.Puzzle()).FontSize(12).TextColor(p.TextMuted).Shrink(0)
		ui.Text(c, caption).FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine().Shrink(0)
		animatedFuelBar(c, "hdr-fuel-summary", 36, 4.5, float32(summaryPct), 0, barCol, trackCol)
		applyNumericContentTransition(
			ui.Text(c.Key("hdr-quota-pct-summary"), fmt.Sprintf("%.0f%%", math.Round(summaryPct))).FontSize(11.5).FontWeight(620).
				FontFeatures("tnum").TextColor(pctCol).SingleLine(),
			reduceMotion, s.themeWave.active,
		)
	}).OnClick(func() {
		s.quotaPopOpen = !s.quotaPopOpen
		if s.quotaPopOpen && s.connected {
			// Quota is refreshed silently in the background by daemon RunQuotaPolling;
			// opening the popover only hydrates the latest in-memory cache with zero live probe.
			s.hydrateCachedQuota("")
			s.loadProviderQuotas(false)
		}
	})
	if !btn.Focused() && !s.quotaPopOpen && len(tipParts) > 0 {
		overlay.Tooltip(c, btn, strings.Join(tipParts, " · "), overlay.TooltipProps{})
	}

	var popFocusWithin, popPressedOutside bool
	ui.PopoverBase(c.Key("header-quota-pop"), btn, &s.quotaPopOpen, func(panel ui.Element) {
		popTr := panelCornerOpenTransition(motion.Bottom, reduceMotion, s.themeWave.active)
		panel.AttachTo(btn, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
		panel.Width(392).Radius(16).Material(liquidPopoverMaterial(p, false)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 16, 38, 0, liquidGlassShadow(p)).Clip().TextColor(p.Text).Transition(popTr)
		popFocusWithin = panel.FocusWithin()
		popPressedOutside = panel.PressedOutside()
		now := c.Now()
		emitHUDContinuity("header-quota-pop", hudContinuitySnapshot{
			Value:        chevProg,
			Target:       boolToF32(s.quotaPopOpen),
			PopoverDur:   popTr.Duration,
			InFlight:     !btn.Settled("hdr-quota-chev"),
			ReduceMotion: reduceMotion,
		})
		panel.Children(func() {
			ui.Column(c).FillWidth().Padding(14, 14, 10, 14).Gap(10).Children(func() {
				hdrWrap := ui.Column(c.Key("hdr-quota-pop-hdr")).FillWidth()
				hdrWrap.Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
						ui.Row(c).AlignItems(ui.Center).Gap(6).Grow(1).MinWidth(0).Children(func() {
							ui.Icon(c, kubai.Gauge()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
							ui.Text(c, s.tr("Quota snapshot")).FontSize(13).FontWeight(640).TextColor(p.Text).SingleLine()
						})
						isBusy := s.probing || s.providerQuotasLoading
						refBtn := ui.ButtonBase(c.Key("hdr-quota-refresh")).Label(s.tr("Refresh quota")).
							Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
							Border(1, ui.Transparent).Cursor(ui.CursorPointer).Transition(p.Transition)
						if isBusy {
							refBtn.Opacity(0.78)
						}
						if refBtn.Hovered() {
							refBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
						}
						refBtn.Children(func() {
							s.quotaSpinnerIcon(c, refBtn, "hdr-quota-ref-spin", 11, p.IconMuted, isBusy, kubai.RefreshCw(), reduceMotion)
							refLbl := s.tr("Refresh quota")
							if isBusy {
								refLbl = s.queryingShortLabel()
							}
							ui.Text(c, refLbl).FontSize(11).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() { s.probeForceQuota() })
					})
					s.quotaQueryShimmerBarOn(c, hdrWrap, p, "hdr-quota-shimmer", s.probing || s.providerQuotasLoading, reduceMotion, 7, 0)
				})

				balances := s.collectProviderBalances()
				renderPopoverItems := func() {
					seenRT := make(map[string]bool, len(items))
					for i, it := range items {
						item := it
						seenRT[item.Runtime] = true
						if i > 0 {
							ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
						}
						enterAt, revProg := s.trackQuotaReveal(c, panel, "hdr-pop-rev-"+item.Runtime, len(item.Buckets) > 0, s.isProbingRuntime(item.Runtime), reduceMotion, popEntered)
						provCol := ui.Column(c.Key("hdr-quota-prov-"+item.Runtime)).FillWidth().Gap(7).Padding(2, 0).
							Transition(s.quotaCardEnterTransition(reduceMotion))
						if revProg < 0.999 {
							provCol.Opacity(0.18 + 0.82*revProg).Translate(0, (1-revProg)*6)
						}
						provCol.Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
								if item.IsCustomProvider {
									s.mpBrandTileNamed(c, p, item.LogoSlug, item.Name, 20, "")
								} else {
									agentTileBadge(c, item.Runtime, p.Dark, 20, false)
								}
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
											ui.Text(c, resetTxt).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
										}
										applyNumericContentTransition(
											ui.Text(c.Key(fmt.Sprintf("pop-pct-%s-%d", item.Runtime, bi)), fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(11.5).FontWeight(650).
												FontFeatures("tnum").TextColor(barCol).MinWidth(44).TextAlign(ui.End).SingleLine().Shrink(0),
											reduceMotion, s.themeWave.active,
										)
									})
									animatedFluidFuelBar(c, fmt.Sprintf("pop-bar-%s-%d", item.Runtime, bi), 6, float32(rem), enterAt, time.Duration(bi)*45*time.Millisecond, barCol, trackCol, reduceMotion)
								})
							}
							if item.Credits != "" || item.ResetCredits > 0 {
								var creditParts []string
								if item.Credits != "" {
									creditParts = append(creditParts, s.formatQuotaCreditsLabel(item.Credits))
								}
								if item.ResetCredits > 0 {
									if s.isZH() {
										creditParts = append(creditParts, fmt.Sprintf("可用 %d 次", item.ResetCredits))
									} else {
										creditParts = append(creditParts, fmt.Sprintf("%d resets", item.ResetCredits))
									}
								}
								ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Padding(2, 0, 0, 0).Children(func() {
									ui.Icon(c, kubai.Coins()).FontSize(10.5).TextColor(p.Warning).Shrink(0)
									ui.Text(c, strings.Join(creditParts, " · ")).FontSize(10.5).FontFeatures("tnum").
										TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
								})
							}
						})
					}

					// Show connected subscription providers currently without quota buckets (e.g. Dim before manual refresh, or Codex/AGY/Claude before first bucket arrives)
					for _, rtDesc := range domain.RegisteredRuntimes() {
						if seenRT[rtDesc.ID] {
							continue
						}
						info, ok := s.probes[rtDesc.ID]
						if !ok || !runtimeHasActiveSubscriptionQuota(rtDesc.ID, info) {
							continue
						}
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
						unloadedWrap := ui.Column(c.Key("hdr-quota-unloaded-" + rtDesc.ID)).FillWidth()
						manualRefresh := domain.RuntimeSupportsManualQuotaRefresh(rtDesc.ID)
						rtID := rtDesc.ID
						rtProbing := s.isProbingRuntime(rtID)
						unloadedWrap.Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Padding(2, 0).Children(func() {
								agentTileBadge(c, rtDesc.ID, p.Dark, 20, false)
								ui.Text(c, rtDesc.Name).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine()
								ui.Spacer(c)
								if manualRefresh {
									chk := ui.ButtonBase(c.Key("hdr-quota-check-"+rtID)).Label(s.tr("Check quota")).
										Height(20).Padding(0, 8).Gap(4).Radius(9).AlignItems(ui.Center).Shrink(0).
										Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.24)).
										Cursor(ui.CursorPointer).Transition(p.Transition)
									if rtProbing {
										chk.Opacity(0.84)
									}
									if chk.Hovered() {
										chk.Background(p.Accent.Alpha(0.16)).BorderColor(p.Accent.Alpha(0.40))
									}
									chk.Children(func() {
										s.quotaSpinnerIcon(c, chk, "hdr-spin-"+rtID, 10, p.Accent, rtProbing, kubai.RefreshCw(), reduceMotion)
										chkLbl := s.tr("Check quota")
										if rtProbing {
											chkLbl = s.queryingShortLabel()
										}
										ui.Text(c, chkLbl).FontSize(10).FontWeight(560).TextColor(p.Accent).SingleLine()
									}).OnClick(func() { s.probeManualQuota(rtID) })
								} else if rtProbing {
									ui.Row(c).Height(18).Padding(0, 7).Gap(4).Radius(9).AlignItems(ui.Center).
										Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.24)).Children(func() {
										s.quotaSpinnerIcon(c, unloadedWrap, "hdr-spin-"+rtID, 10, p.Accent, true, kubai.RefreshCw(), reduceMotion)
										ui.Text(c, s.queryingShortLabel()).FontSize(10).FontWeight(560).TextColor(p.Accent).SingleLine()
									})
								} else {
									ui.Row(c).Height(18).Padding(0, 7).Radius(9).AlignItems(ui.Center).
										Background(settingsGlassTint(p, 0.52, 0.36)).Border(1, settingsGlassCardBorder(p)).Children(func() {
										ui.Text(c, s.tr("Connected · No quota buckets")).FontSize(10).TextColor(p.TextSubtle).SingleLine()
									})
								}
							})
							if manualRefresh || rtProbing {
								s.quotaQueryShimmerBarOn(c, unloadedWrap, p, "hdr-shimmer-"+rtDesc.ID, rtProbing, reduceMotion, 6, 2)
							}
						})
					}

					if len(balances) > 0 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
						ui.Column(c.Key("hdr-quota-balances")).FillWidth().Gap(6).Padding(2, 0).Children(func() {
							ui.Text(c, s.tr("API balances")).FontSize(10.5).FontWeight(580).TextColor(p.TextSubtle).SingleLine()
							ui.Row(c).FillWidth().Gap(6).Wrap().Children(func() {
								for _, bal := range balances {
									bItem := bal
									valCol := p.Text
									if bItem.BalanceStatus == "empty" {
										valCol = p.Danger
									} else if bItem.BalanceStatus == "low" {
										valCol = p.Warning
									}
									ui.Row(c.Key("hdr-bal-"+bItem.ProviderID)).Height(24).Padding(0, 8).Gap(5).Radius(8).
										AlignItems(ui.Center).Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle).Children(func() {
										runtimeLogo(c, bItem.ProviderID, 12.5)
										ui.Text(c, bItem.ProviderName).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
										ui.Text(c, bItem.Balance).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).FontWeight(640).TextColor(valCol).SingleLine()
									})
								}
							})
						})
					}
				}

				if len(items) >= 4 || (len(items) >= 3 && len(balances) > 0) {
					ui.Scroll(c.Key("hdr-quota-scroll")).MaxHeight(390).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
						ui.Column(c).FillWidth().Gap(10).Children(renderPopoverItems)
					})
				} else {
					renderPopoverItems()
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
						ui.Icon(c, kubai.Gauge()).FontSize(13).TextColor(p.Accent).Shrink(0)
						ui.Text(c, s.tr("Open quota & usage cockpit")).FontSize(12).FontWeight(580).TextColor(p.Accent).SingleLine()
					})
					ui.Icon(c, kubai.ArrowRight()).FontSize(13).TextColor(p.Accent).Shrink(0)
				}).OnClick(func() {
					s.quotaPopOpen = false
					s.openSettings(4, "")
				})
			})
		})
	})
	syncPopoverFocus(btn, "header-quota-pop", s.quotaPopOpen, popFocusWithin, popPressedOutside)
}
