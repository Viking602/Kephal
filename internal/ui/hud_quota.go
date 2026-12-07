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

func paintCockpitArcGauge(
	pt *ui.Painter,
	r ui.Rect,
	stroke, shown float32,
	enterAt time.Time,
	delay time.Duration,
	paintFg, track style.Color,
	rm bool,
) {
	const (
		startDeg = -135.0
		sweepDeg = 270.0
		enterDur = 420 * time.Millisecond
	)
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
	pt.FillPath(tipCore.Circle(ex, ey, stroke*0.38), style.RGB(255, 255, 255).Alpha(0.85))
}

// cockpitArcGaugeReactive draws Kephal's signature open-bottom 270° instrument arc gauge
// with fine-grained MyGo 1.0 reactivity: smooth arc & color transitions on live target updates,
// optional bounded 420ms mount-entrance sweep, and strictly 0 FPS at idle.
func cockpitArcGaugeReactive(
	key string,
	diameter, stroke float32,
	pct func() float32,
	enterAt func() time.Time,
	delay func() time.Duration,
	fg, track func() style.Color,
	reduceMotion func() bool,
	center func(),
) ui.Element {
	c := ui.Current()
	el := ui.Box().Key(key).Style(
		style.Width(diameter), style.Height(diameter),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
	)

	clampPct := func() float32 {
		if pct == nil {
			return 0
		}
		return clampF32(pct(), 0, 100)
	}
	isRM := func() bool {
		return (reduceMotion != nil && reduceMotion()) || c.Preferences().ReduceMotion
	}

	initPct := ui.Untrack(clampPct)
	initFg := style.Transparent
	if fg != nil {
		initFg = ui.Untrack(fg)
	}
	shownAnim := ui.NewAnimated(initPct, hudGaugeAnim)
	colAnim := ui.NewAnimated(1, hudGaugeAnim)
	colFrom := initFg
	colTarget := initFg

	type arcWatchKey struct {
		pct float32
		fg  style.Color
		rm  bool
	}
	watchInit := false
	ui.Watch(func() arcWatchKey {
		col := style.Transparent
		if fg != nil {
			col = fg()
		}
		return arcWatchKey{pct: clampPct(), fg: col, rm: isRM()}
	}, func(cur, prev arcWatchKey) {
		if !watchInit {
			watchInit = true
			colFrom = cur.fg
			colTarget = cur.fg
			if cur.rm {
				shownAnim.Jump(cur.pct)
				colAnim.Jump(1)
			}
			return
		}
		if cur.pct != prev.pct {
			if cur.rm {
				shownAnim.Jump(cur.pct)
			} else {
				shownAnim.Animate(cur.pct, hudGaugeAnim)
			}
		}
		if cur.fg != prev.fg {
			if cur.rm {
				colFrom = cur.fg
				colTarget = cur.fg
				colAnim.Jump(1)
			} else {
				curK := clamp01(colAnim.Peek())
				colFrom = colFrom.Mix(colTarget, curK)
				colTarget = cur.fg
				colAnim.Jump(0)
				colAnim.Animate(1, hudGaugeAnim)
			}
		}
	})

	ui.Effect(func() {
		sh := shownAnim.Get()
		_ = colAnim.Get()
		if track != nil {
			_ = track()
		}
		if enterAt != nil {
			_ = enterAt()
		}
		tgt := clampPct()
		rm := isRM()
		emitHUDContinuity(key, hudContinuitySnapshot{
			Value:        sh,
			Target:       tgt,
			InFlight:     !shownAnim.Settled() || !colAnim.Settled(),
			ReduceMotion: rm,
		})
		el.Repaint()
	})

	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		sh := shownAnim.Peek()
		paintFg := colFrom.Mix(colTarget, clamp01(colAnim.Peek()))
		trCol := style.Transparent
		if track != nil {
			trCol = ui.Untrack(track)
		}
		var ea time.Time
		if enterAt != nil {
			ea = ui.Untrack(enterAt)
		}
		var d time.Duration
		if delay != nil {
			d = ui.Untrack(delay)
		}
		rm := ui.Untrack(isRM) || pt.Preferences().ReduceMotion
		paintCockpitArcGauge(pt, r, stroke, sh, ea, d, paintFg, trCol, rm)
	})

	if center != nil {
		el.Children(center)
	}
	return el
}

// cockpitArcGauge draws Kephal's signature open-bottom 270° instrument arc gauge
// (sweeping smoothly from -135° to +135° with a luminous end-cap node).
func cockpitArcGauge(key string, diameter, stroke, pct float32, enterAt time.Time, delay time.Duration, fg, track style.Color, center func()) ui.Element {
	return cockpitArcGaugeWithMotion(key, diameter, stroke, pct, enterAt, delay, fg, track, false, center)
}

func cockpitArcGaugeWithMotion(key string, diameter, stroke, pct float32, enterAt time.Time, delay time.Duration, fg, track style.Color, reduceMotion bool, center func()) ui.Element {
	clamped := clampF32(pct, 0, 100)
	el := ui.Box().Key(key).Style(
		style.Width(diameter), style.Height(diameter),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
	)
	rm := reduceMotion || ui.Current().Preferences().ReduceMotion
	emitHUDContinuity(key, hudContinuitySnapshot{
		Value:        clamped,
		Target:       clamped,
		InFlight:     false,
		ReduceMotion: rm,
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		paintCockpitArcGauge(pt, r, stroke, clamped, enterAt, delay, fg, track, rm || pt.Preferences().ReduceMotion)
	})
	if center != nil {
		el.Children(center)
	}
	return el
}

// animatedFuelBarReactive renders a sleek horizontal meter whose width animates smoothly
// via a retained *ui.Animated (zero ongoing GPU cost once settled).
func animatedFuelBarReactive(
	key string,
	w, h float32,
	pct func() float32,
	delay time.Duration,
	fg, track func() style.Color,
	reduceMotion func() bool,
) ui.Element {
	c := ui.Current()
	el := ui.Box().Key(key).Style(style.Width(w), style.Height(h), style.NoShrink(true))
	clampPct := func() float32 {
		if pct == nil {
			return 0
		}
		return clampF32(pct(), 0, 100)
	}
	isRM := func() bool {
		return (reduceMotion != nil && reduceMotion()) || c.Preferences().ReduceMotion
	}
	animCfg := hudBarAnim
	animCfg.Delay = delay
	shownAnim := ui.NewAnimated(ui.Untrack(clampPct), animCfg)

	type fuelKey struct {
		pct float32
		rm  bool
	}
	watchInit := false
	ui.Watch(func() fuelKey {
		return fuelKey{pct: clampPct(), rm: isRM()}
	}, func(cur, prev fuelKey) {
		if !watchInit {
			watchInit = true
			if cur.rm {
				shownAnim.Jump(cur.pct)
			}
			return
		}
		if cur.pct != prev.pct {
			if cur.rm {
				shownAnim.Jump(cur.pct)
			} else {
				shownAnim.Animate(cur.pct, animCfg)
			}
		}
	})

	ui.Effect(func() {
		_ = shownAnim.Get()
		if fg != nil {
			_ = fg()
		}
		if track != nil {
			_ = track()
		}
		el.Repaint()
	})

	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		shown := shownAnim.Peek()
		clamped := ui.Untrack(clampPct)
		fgCol := style.Transparent
		if fg != nil {
			fgCol = ui.Untrack(fg)
		}
		trCol := style.Transparent
		if track != nil {
			trCol = ui.Untrack(track)
		}
		rad := r.H / 2
		pt.Fill(r, trCol, rad)
		fillW := r.W * (shown / 100)
		if clamped > 0 && fillW < r.H {
			fillW = min(r.W, r.H)
		}
		if fillW > 0.5 {
			pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: fillW, H: r.H}, fgCol, rad)
		}
	})
	return el
}

// animatedFuelBar renders a sleek horizontal meter with static inputs.
func animatedFuelBar(key string, w, h, pct float32, delay time.Duration, fg, track style.Color) ui.Element {
	_ = delay
	clamped := clampF32(pct, 0, 100)
	el := ui.Box().Key(key).Style(style.Width(w), style.Height(h), style.NoShrink(true))
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		rad := r.H / 2
		pt.Fill(r, track, rad)
		fillW := r.W * (clamped / 100)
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
func orbitalStatusNode[P paletteValue, B1, B2 ui.BoolValue](key string, size float32, active B1, done B2, pal P) ui.Element {
	el := ui.Box().Key(key).Style(
		style.Width(size), style.Height(size),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
	)
	_, staticPal := any(pal).(palette)
	_, staticAct := any(active).(bool)
	_, staticDone := any(done).(bool)
	if !staticPal || !staticAct || !staticDone {
		ui.Effect(func() {
			_ = readPalette(pal)
			_ = readBool(active)
			_ = readBool(done)
			el.Repaint()
		})
	}
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := ui.Untrack(func() palette { return readPalette(pal) })
		act := ui.Untrack(func() bool { return readBool(active) })
		dn := ui.Untrack(func() bool { return readBool(done) })
		reduceMotion := p.ReduceMotion || pt.Preferences().ReduceMotion

		var kind kubaiMotionKind
		var cols kubaiMotionColors
		anim := false
		switch {
		case dn:
			kind = kubaiMotionCircleCheck
			cols = resolveKubaiThemeColors(p, p.Dark, phaseDone)
		case act:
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

func hudHealthColor(p palette, remPct float64) style.Color {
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
	StatusFg         style.Color
	StatusBg         style.Color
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

func (s *desktop) quotaStatusForBuckets(p palette, buckets []agent.QuotaBucket, note string) (statusText string, statusFg, statusBg style.Color) {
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

type headerQuotaSummary struct {
	items      []providerQuotaOverview
	summaryPct float64
	tipText    string
}

func headerQuotaPillColors(p palette, summaryPct float64) (pillBg, pillHov, trackCol, barCol, pctCol style.Color) {
	pillBg = style.RGBA(255, 255, 255, 0.44)
	pillHov = style.RGBA(255, 255, 255, 0.68)
	trackCol = style.RGBA(24, 28, 36, 0.12)
	barCol = p.Primary.Alpha(0.80)
	if p.Mono && !p.Dark {
		pillBg = style.RGBA(255, 255, 255, 0.36)
		pillHov = style.RGBA(255, 255, 255, 0.58)
		barCol = style.RGBA(32, 36, 44, 0.76)
	} else if p.Spring && !p.Dark {
		trackCol = style.RGBA(36, 48, 52, 0.13)
		barCol = style.Hex("#1E8C80")
	} else if p.Nebula && !p.Dark {
		trackCol = style.RGBA(48, 36, 108, 0.13)
		barCol = style.Hex("#6D28D9")
	} else if p.Dark {
		pillBg = style.RGBA(255, 255, 255, 0.085)
		pillHov = style.RGBA(255, 255, 255, 0.135)
		trackCol = style.RGBA(255, 255, 255, 0.15)
		barCol = style.RGBA(232, 234, 242, 0.80)
		if p.Spring {
			barCol = style.Hex("#4AC2B2")
		} else if p.Nebula && !p.Mono {
			barCol = style.Hex("#A78BFA")
		}
	}
	pctCol = p.Text
	if summaryPct <= 20 {
		barCol = hudHealthColor(p, summaryPct)
		pctCol = barCol
	}
	return pillBg, pillHov, trackCol, barCol, pctCol
}

func (s *desktop) headerQuotaPill() {
	c := ui.Current()
	prefersReducedMotion := func() bool { return s.reduceMotionIn(c) }
	rx := s.rxInit()

	summaryMemo := ui.NewMemoFunc(func() headerQuotaSummary {
		p := s.pal()
		_ = rx.usageRev.Get()
		_ = rx.probesRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.language.Get()
		composing := rx.composingNew.Get()
		newRT := rx.newRuntime.Get()
		_ = rx.newModel.Get()
		cur, hasCur := s.currentReactive()
		_ = rx.runsRev.Get()

		items := s.collectQuotaOverviews(p)
		if len(items) == 0 {
			return headerQuotaSummary{}
		}
		// Surface critically low quota (<=20%) immediately; otherwise prefer the active thread's
		// runtime quota, falling back to the tightest remaining quota across connected providers.
		activeRT := ""
		if composing {
			activeRT = newRT
		} else if hasCur {
			activeRT = cur.Runtime
		}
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
		var summaryPct float64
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
		return headerQuotaSummary{
			items:      items,
			summaryPct: summaryPct,
			tipText:    strings.Join(tipParts, " · "),
		}
	}, nil)

	ui.Show(func() bool { return len(summaryMemo.Get().items) > 0 }, func() {
		popEntered := ui.NewSignal(time.Time{})
		wasOpen := rx.quotaPopOpen.Peek()
		ui.Watch(rx.quotaPopOpen.Get, func(open, _ bool) {
			s.quotaPopOpen = open
			if open && !wasOpen {
				popEntered.Set(c.Now())
			}
			wasOpen = open
		})

		btn := ui.ButtonBase().Key("header-quota-pill").Label(s.trSig("Provider quota")).Style(
			style.Height(28), style.Padding(0, 11, 0, 10), style.Gap(7), style.Radius(14),
			style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				rm := prefersReducedMotion()
				sum := summaryMemo.Get()
				pillBg, pillHov, _, _, _ := headerQuotaPillColors(p, sum.summaryPct)
				enterTr := s.withEnterMotion(p.TransitionAttr, rm, style.Opacity(0), style.Scale(0.96), style.Y(-3))
				if rx.quotaPopOpen.Get() {
					return style.Of(
						style.Background(pillHov),
						style.BorderColor(p.Border),
						enterTr,
					)
				}
				return style.Of(
					style.Background(pillBg),
					style.BorderColor(style.Transparent),
					style.Hover(style.Background(pillHov), style.BorderColor(p.Border)),
					enterTr,
				)
			}),
		)

		chevProg := s.animatedDisclosureProgress(rx.quotaPopOpen.Get, prefersReducedMotion)

		btn.Children(func() {
			ui.Icon(kubai.Puzzle()).Style(
				style.FontSize(12), style.NoShrink(true),
				style.TextColor(func() style.Color { return s.pal().TextMuted }),
			)
			ui.Text(func() string {
				_ = rx.language.Get()
				if s.isZH() {
					return s.tr("Provider quota")
				}
				return "Quota"
			}).Style(
				style.FontSize(11.5), style.FontWeight(540), style.SingleLine(true), style.NoShrink(true),
				style.TextColor(func() style.Color { return s.pal().Text }),
			)
			animatedFuelBarReactive(
				"hdr-fuel-summary", 36, 4.5,
				func() float32 { return float32(summaryMemo.Get().summaryPct) },
				0,
				func() style.Color {
					_, _, _, barCol, _ := headerQuotaPillColors(s.pal(), summaryMemo.Get().summaryPct)
					return barCol
				},
				func() style.Color {
					_, _, trackCol, _, _ := headerQuotaPillColors(s.pal(), summaryMemo.Get().summaryPct)
					return trackCol
				},
				prefersReducedMotion,
			)
			pctText := ui.Text(func() string {
				return fmt.Sprintf("%.0f%%", math.Round(summaryMemo.Get().summaryPct))
			}).Key("hdr-quota-pct-summary").Style(
				style.FontSize(11.5), style.FontWeight(620), style.FontFeatures("tnum"), style.SingleLine(true),
				style.TextColor(func() style.Color {
					_, _, _, _, pctCol := headerQuotaPillColors(s.pal(), summaryMemo.Get().summaryPct)
					return pctCol
				}),
			)
			applyNumericContentTransition(pctText, ui.Untrack(prefersReducedMotion), s.themeWaveActivePeek())
		}).OnClick(func() {
			next := !rx.quotaPopOpen.Peek()
			s.setQuotaPopOpen(next)
			if next && s.connected {
				// Quota is refreshed silently in the background by daemon RunQuotaPolling;
				// opening the popover only hydrates the latest in-memory cache with zero live probe.
				s.hydrateCachedQuota("")
				s.loadProviderQuotas(false)
			}
		})

		overlay.Tooltip(btn, func() string {
			if rx.quotaPopOpen.Get() || btn.Focused() {
				return ""
			}
			return summaryMemo.Get().tipText
		}, overlay.TooltipProps{})

		popFocus := syncPopoverFocus(btn, rx.quotaPopOpen.Get)

		isBusy := func() bool {
			_ = rx.probesRev.Get()
			_ = rx.usageRev.Get()
			return s.probing || s.providerQuotasLoading
		}

		ui.PopoverBase(btn, rx.quotaPopOpen, func(panel ui.Element) {
			panel.Key("header-quota-pop").Style(
				style.Width(392), style.Radius(16), style.BorderWidth(1), style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					rm := prefersReducedMotion()
					popTr := panelCornerOpenTransition(motion.Bottom, rm, s.themeWaveActive())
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

			ui.Effect(func() {
				rm := prefersReducedMotion()
				instant := s.themeWaveActive()
				popTr := panelCornerOpenTransition(motion.Bottom, rm, instant)
				open := rx.quotaPopOpen.Get()
				cv := chevProg.Get()
				emitHUDContinuity("header-quota-pop", hudContinuitySnapshot{
					Value:        cv,
					Target:       boolToF32(open),
					PopoverDur:   transitionDuration(popTr, rm),
					InFlight:     !chevProg.Settled(),
					ReduceMotion: rm,
				})
			})

			panel.Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Padding(14, 14, 10, 14), style.Gap(10)).Children(func() {
					hdrWrap := ui.Column().Key("hdr-quota-pop-hdr").Style(style.Width(style.Fill))
					hdrWrap.Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
							ui.Row().Style(style.Align(style.Center), style.Gap(6), style.Grow(1), style.MinWidth(0)).Children(func() {
								ui.Icon(kubai.Gauge()).Style(
									style.FontSize(13.5), style.NoShrink(true),
									style.TextColor(func() style.Color { return s.pal().Accent }),
								)
								ui.Text(s.trSig("Quota snapshot")).Style(
									style.FontSize(13), style.FontWeight(640), style.SingleLine(true),
									style.TextColor(func() style.Color { return s.pal().Text }),
								)
							})
							refBtn := ui.ButtonBase().Key("hdr-quota-refresh").Label(s.trSig("Refresh quota")).Style(
								style.Height(22), style.Padding(0, 7), style.Gap(4), style.Radius(6),
								style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
								style.BorderColor(style.Transparent), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									attrs := []style.Attr{
										style.Hover(
											style.Background(settingsGlassHoverBg(p)),
											style.BorderColor(settingsGlassHoverBorder(p)),
										),
										p.TransitionAttr,
									}
									if isBusy() {
										attrs = append(attrs, style.Opacity(0.78))
									}
									return style.Of(attrs...)
								}),
							)
							refBtn.Children(func() {
								s.quotaSpinnerIcon(
									11,
									func() style.Color { return s.pal().IconMuted },
									isBusy,
									kubai.RefreshCw(),
									prefersReducedMotion,
								)
								ui.Text(func() string {
									_ = rx.language.Get()
									if isBusy() {
										return s.queryingShortLabel()
									}
									return s.tr("Refresh quota")
								}).Style(
									style.FontSize(11), style.SingleLine(true),
									style.TextColor(func() style.Color { return s.pal().TextMuted }),
								)
							}).OnClick(func() { s.probeForceQuota() })
						})
						s.quotaQueryShimmerBarOn(s.pal, "hdr-quota-shimmer", isBusy, prefersReducedMotion, 7, 0)
					})

					ui.Dynamic(func() {
						p := s.pal()
						_ = rx.language.Get()
						_ = rx.probesRev.Get()
						_ = rx.usageRev.Get()
						sum := summaryMemo.Get()
						items := sum.items
						balances := s.collectProviderBalances()
						_, _, trackCol, _, _ := headerQuotaPillColors(p, sum.summaryPct)
						now := c.Now()
						reduceMotion := prefersReducedMotion()
						instant := s.themeWaveActive()

						renderPopoverItems := func() {
							seenRT := make(map[string]bool, len(items))
							for i, it := range items {
								item := it
								seenRT[item.Runtime] = true
								if i > 0 {
									ui.Box().Style(
										style.Width(style.Fill), style.Height(1),
										style.Background(func() style.Color { return s.pal().BorderSubtle }),
									)
								}
								rtKey := item.Runtime
								rev := s.trackQuotaReveal(
									func() bool { return len(item.Buckets) > 0 },
									func() bool {
										_ = rx.probesRev.Get()
										return s.isProbingRuntime(rtKey)
									},
									prefersReducedMotion,
									popEntered.Get,
								)
								provCol := ui.Column().Key("hdr-quota-prov-"+item.Runtime).Style(
									style.Width(style.Fill), style.Gap(7), style.Padding(2, 0),
									s.quotaCardEnterTransition(reduceMotion),
									ui.LiveOpacity(func() float32 {
										rp := rev.RevealProg.Get()
										if rp >= 0.999 {
											return 1
										}
										return clamp01(0.18 + 0.82*rp)
									}),
									ui.LivePose(func() style.Transform {
										rp := rev.RevealProg.Get()
										if rp >= 0.999 {
											return style.Transform{}
										}
										return style.Transform{Y: (1 - rp) * 6}
									}),
								)
								provCol.Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
										if item.IsCustomProvider {
											s.mpBrandTileNamed(p, item.LogoSlug, item.Name, 20, "")
										} else {
											agentTileBadge(item.Runtime, p.Dark, 20, false)
										}
										ui.Text(item.Name).Style(
											style.FontSize(12.5), style.FontWeight(620), style.SingleLine(true),
											style.TextColor(p.Text),
										)
										if item.Plan != "" {
											ui.Text(item.Plan).Style(
												style.FontSize(11), style.SingleLine(true), style.Ellipsis("…"),
												style.Grow(1), style.MinWidth(0), style.TextColor(p.TextSubtle),
											)
										} else {
											ui.Spacer()
										}
										nebulaStatusPill(item.StatusText, item.StatusFg)
									})

									for bi, b := range item.Buckets {
										rem := quotaRemainingPct(b)
										barCol := hudHealthColor(p, rem)
										lbl := s.formatBucketWindowLabel(b)
										if b.Group != "" {
											lbl = s.tr(b.Group) + " · " + lbl
										}
										resetTxt := s.formatResetCountdown(b.ResetsAt, now)
										ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
											ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
												ui.Text(lbl).Style(
													style.FontSize(11.5), style.FontWeight(500), style.TextColor(p.TextMuted),
													style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
												)
												if resetTxt != "" {
													ui.Text(resetTxt).Style(
														style.FontSize(10.5), style.FontFeatures("tnum"),
														style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true),
													)
												}
												applyNumericContentTransition(
													ui.Textf("%.0f%%", math.Round(rem)).Key(fmt.Sprintf("pop-pct-%s-%d", item.Runtime, bi)).Style(
														style.FontSize(11.5), style.FontWeight(650), style.FontFeatures("tnum"),
														style.TextColor(barCol), style.MinWidth(44), style.TextAlign(style.End),
														style.SingleLine(true), style.NoShrink(true),
													),
													reduceMotion, instant,
												)
											})
											animatedFluidFuelBar(
												fmt.Sprintf("pop-bar-%s-%d", item.Runtime, bi),
												6, float32(rem), rev.EnterAt.Peek(),
												time.Duration(bi)*45*time.Millisecond,
												barCol, trackCol, reduceMotion,
											)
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
										ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(5), style.Padding(2, 0, 0, 0)).Children(func() {
											ui.Icon(kubai.Coins()).Style(style.FontSize(10.5), style.TextColor(p.Warning), style.NoShrink(true))
											ui.Text(strings.Join(creditParts, " · ")).Style(
												style.FontSize(10.5), style.FontFeatures("tnum"), style.TextColor(p.TextSubtle),
												style.SingleLine(true), style.Ellipsis("…"),
											)
										})
									}
								})
							}

							// Show connected subscription providers currently without quota buckets
							for _, rtDesc := range domain.RegisteredRuntimes() {
								if seenRT[rtDesc.ID] {
									continue
								}
								info, ok := s.probes[rtDesc.ID]
								if !ok || !runtimeHasActiveSubscriptionQuota(rtDesc.ID, info) {
									continue
								}
								ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(p.BorderSubtle))
								rtID := rtDesc.ID
								manualRefresh := domain.RuntimeSupportsManualQuotaRefresh(rtID)
								rtProbingFn := func() bool {
									_ = rx.probesRev.Get()
									return s.isProbingRuntime(rtID)
								}
								rtProbing := rtProbingFn()

								ui.Column().Key("hdr-quota-unloaded-" + rtID).Style(style.Width(style.Fill)).Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Padding(2, 0)).Children(func() {
										agentTileBadge(rtID, p.Dark, 20, false)
										ui.Text(rtDesc.Name).Style(style.FontSize(12.5), style.FontWeight(600), style.TextColor(p.Text), style.SingleLine(true))
										ui.Spacer()
										if manualRefresh {
											chkStyle := []style.Attr{
												style.Height(20), style.Padding(0, 8), style.Gap(4), style.Radius(9),
												style.Align(style.Center), style.NoShrink(true),
												style.Background(p.Accent.Alpha(0.10)),
												style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.24)),
												style.Cursor(style.CursorPointer),
												style.Hover(
													style.Background(p.Accent.Alpha(0.16)),
													style.BorderColor(p.Accent.Alpha(0.40)),
												),
												p.TransitionAttr,
											}
											if rtProbing {
												chkStyle = append(chkStyle, style.Opacity(0.84))
											}
											ui.ButtonBase().Key("hdr-quota-check-"+rtID).Label(s.tr("Check quota")).
												Style(chkStyle...).Children(func() {
												s.quotaSpinnerIcon(
													10,
													func() style.Color { return s.pal().Accent },
													rtProbingFn,
													kubai.RefreshCw(),
													prefersReducedMotion,
												)
												chkLbl := s.tr("Check quota")
												if rtProbing {
													chkLbl = s.queryingShortLabel()
												}
												ui.Text(chkLbl).Style(style.FontSize(10), style.FontWeight(560), style.TextColor(p.Accent), style.SingleLine(true))
											}).OnClick(func() { s.probeManualQuota(rtID) })
										} else if rtProbing {
											ui.Row().Style(
												style.Height(18), style.Padding(0, 7), style.Gap(4), style.Radius(9),
												style.Align(style.Center), style.Background(p.Accent.Alpha(0.10)),
												style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.24)),
											).Children(func() {
												s.quotaSpinnerIcon(
													10,
													func() style.Color { return s.pal().Accent },
													func() bool { return true },
													kubai.RefreshCw(),
													prefersReducedMotion,
												)
												ui.Text(s.queryingShortLabel()).Style(style.FontSize(10), style.FontWeight(560), style.TextColor(p.Accent), style.SingleLine(true))
											})
										} else {
											ui.Row().Style(
												style.Height(18), style.Padding(0, 7), style.Radius(9), style.Align(style.Center),
												style.Background(settingsGlassTint(p, 0.52, 0.36)),
												style.BorderWidth(1), style.BorderColor(settingsGlassCardBorder(p)),
											).Children(func() {
												ui.Text(s.tr("Connected · No quota buckets")).Style(style.FontSize(10), style.TextColor(p.TextSubtle), style.SingleLine(true))
											})
										}
									})
									if manualRefresh || rtProbing {
										s.quotaQueryShimmerBarOn(s.pal, "hdr-shimmer-"+rtID, rtProbingFn, prefersReducedMotion, 6, 2)
									}
								})
							}

							if len(balances) > 0 {
								ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(p.BorderSubtle))
								ui.Column().Key("hdr-quota-balances").Style(style.Width(style.Fill), style.Gap(6), style.Padding(2, 0)).Children(func() {
									ui.Text(s.tr("API balances")).Style(style.FontSize(10.5), style.FontWeight(580), style.TextColor(p.TextSubtle), style.SingleLine(true))
									ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Wrap(true)).Children(func() {
										for _, bal := range balances {
											bItem := bal
											valCol := p.Text
											if bItem.BalanceStatus == "empty" {
												valCol = p.Danger
											} else if bItem.BalanceStatus == "low" {
												valCol = p.Warning
											}
											ui.Row().Key("hdr-bal-"+bItem.ProviderID).Style(
												style.Height(24), style.Padding(0, 8), style.Gap(5), style.Radius(8),
												style.Align(style.Center), style.Background(settingsGlassTint(p, 0.44, 0.34)),
												style.BorderWidth(1), style.BorderColor(p.BorderSubtle),
											).Children(func() {
												runtimeLogo(bItem.ProviderID, 12.5)
												ui.Text(bItem.ProviderName).Style(style.FontSize(11), style.FontWeight(540), style.TextColor(p.TextMuted), style.SingleLine(true))
												ui.Text(bItem.Balance).Style(
													style.Font(p.CodeFont), style.FontFeatures("tnum"), style.FontSize(11),
													style.FontWeight(640), style.TextColor(valCol), style.SingleLine(true),
												)
											})
										}
									})
								})
							}
						}

						if len(items) >= 4 || (len(items) >= 3 && len(balances) > 0) {
							ui.ScrollView().Key("hdr-quota-scroll").Style(
								style.MaxHeight(390), style.Width(style.Fill),
								style.Padding(0, scrollbarCompactGutter, 0, 0),
							).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
								ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(renderPopoverItems)
							})
						} else {
							renderPopoverItems()
						}
					})

					ui.Box().Style(
						style.Width(style.Fill), style.Height(1),
						style.Background(func() style.Color { return s.pal().BorderSubtle }),
					)
					ui.ButtonBase().Key("hdr-quota-open-dashboard").Label(s.trSig("Open quota cockpit")).Style(
						style.Width(style.Fill), style.Height(30), style.Padding(0, 10), style.Gap(6),
						style.Radius(8), style.Align(style.Center), style.Justify(style.SpaceBetween),
						style.Cursor(style.CursorPointer), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.Background(p.Accent.Alpha(0.08)),
								style.BorderColor(p.Accent.Alpha(0.20)),
								style.Hover(
									style.Background(p.Accent.Alpha(0.14)),
									style.BorderColor(p.Accent.Alpha(0.36)),
								),
								p.TransitionAttr,
							)
						}),
					).Children(func() {
						ui.Row().Style(style.Align(style.Center), style.Gap(6)).Children(func() {
							ui.Icon(kubai.Gauge()).Style(
								style.FontSize(13), style.NoShrink(true),
								style.TextColor(func() style.Color { return s.pal().Accent }),
							)
							ui.Text(s.trSig("Open quota & usage cockpit")).Style(
								style.FontSize(12), style.FontWeight(580), style.SingleLine(true),
								style.TextColor(func() style.Color { return s.pal().Accent }),
							)
						})
						ui.Icon(kubai.ArrowRight()).Style(
							style.FontSize(13), style.NoShrink(true),
							style.TextColor(func() style.Color { return s.pal().Accent }),
						)
					}).OnClick(func() {
						s.setQuotaPopOpen(false)
						s.openSettings(4, "")
					})
				})
			})
		}, ui.Placement{Side: ui.SideBottom, Align: style.End, Offset: 6})
	})
}
