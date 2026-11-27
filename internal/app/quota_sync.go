package app

import (
	"context"
	"math/rand/v2"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

const (
	// Deduplicate daemon WarmProbes vs UI initial ColdStart probe within one boot.
	coldStartQuotaDedupTTL = 60 * time.Second

	// Task-progress-driven randomized quota sync parameters.
	// Zero background polling occurs while idle; quota refreshes happen only
	// during active task progress or right after a turn completes past cooldown.
	quotaProgressMinUnits   = 4
	quotaProgressMaxUnits   = 9
	quotaMidRunMinInterval  = 75 * time.Second
	quotaMidRunMaxInterval  = 180 * time.Second
	quotaSlowRunMinInterval = 180 * time.Second
	quotaSlowRunMaxInterval = 300 * time.Second
	quotaPostRunMinCooldown = 30 * time.Second
	quotaPostRunMaxCooldown = 75 * time.Second

	quotaMidRunJitterMin  = 1 * time.Second
	quotaMidRunJitterMax  = 7 * time.Second
	quotaPostRunJitterMin = 1 * time.Second
	quotaPostRunJitterMax = 5 * time.Second

	quotaErrorBackoffMin  = 90 * time.Second
	quotaErrorBackoffMax  = 180 * time.Second
	quotaSignedOutBackoff = 10 * time.Minute
)

type rtQuotaSync struct {
	coldStartAt         time.Time
	lastSyncAt          time.Time
	backoffUntil        time.Time
	progressUnits       int
	nextProgressTarget  int
	nextMinInterval     time.Duration
	nextMaxInterval     time.Duration
	nextPostRunCooldown time.Duration
	pending             bool
}

type quotaSyncState struct {
	mu       sync.Mutex
	now      func() time.Time
	randIntn func(int) int
	byRT     map[string]*rtQuotaSync
}

func newQuotaSyncState() *quotaSyncState {
	return &quotaSyncState{
		now:      time.Now,
		randIntn: rand.IntN,
		byRT:     make(map[string]*rtQuotaSync, 4),
	}
}

func (s *quotaSyncState) clock() time.Time {
	if s != nil && s.now != nil {
		return s.now()
	}
	return time.Now()
}

func (s *quotaSyncState) intn(n int) int {
	if n <= 1 {
		return 0
	}
	if s != nil && s.randIntn != nil {
		v := s.randIntn(n)
		if v < 0 {
			v = -v
		}
		return v % n
	}
	return rand.IntN(n)
}

func (s *quotaSyncState) randBetween(minVal, maxVal int) int {
	if maxVal <= minVal {
		return minVal
	}
	return minVal + s.intn(maxVal-minVal+1)
}

func (s *quotaSyncState) randDuration(minD, maxD time.Duration) time.Duration {
	if maxD <= minD {
		return minD
	}
	spanMs := int((maxD - minD) / time.Millisecond)
	if spanMs <= 0 {
		return minD
	}
	return minD + time.Duration(s.intn(spanMs+1))*time.Millisecond
}

func (s *quotaSyncState) ensureLocked(rt string) *rtQuotaSync {
	if s.byRT == nil {
		s.byRT = make(map[string]*rtQuotaSync, 4)
	}
	st, ok := s.byRT[rt]
	if !ok {
		st = &rtQuotaSync{}
		s.rollThresholdsLocked(st)
		s.byRT[rt] = st
	}
	return st
}

func (s *quotaSyncState) rollThresholdsLocked(st *rtQuotaSync) {
	st.nextProgressTarget = s.randBetween(quotaProgressMinUnits, quotaProgressMaxUnits)
	st.nextMinInterval = s.randDuration(quotaMidRunMinInterval, quotaMidRunMaxInterval)
	st.nextMaxInterval = s.randDuration(quotaSlowRunMinInterval, quotaSlowRunMaxInterval)
	st.nextPostRunCooldown = s.randDuration(quotaPostRunMinCooldown, quotaPostRunMaxCooldown)
}

func (s *quotaSyncState) markColdStartAttempt(rt string, at time.Time) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.ensureLocked(rt)
	st.coldStartAt = at
}

func (s *quotaSyncState) coldStartRecentlyAttempted(rt string, at time.Time) bool {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.byRT[rt]
	return st != nil && !st.coldStartAt.IsZero() && at.Sub(st.coldStartAt) < coldStartQuotaDedupTTL
}

func (s *quotaSyncState) recordSync(rt string, at time.Time) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.ensureLocked(rt)
	st.lastSyncAt = at
	st.progressUnits = 0
	st.backoffUntil = time.Time{}
	s.rollThresholdsLocked(st)
}

func (s *quotaSyncState) recordFailure(rt string, signedOut bool, at time.Time) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.ensureLocked(rt)
	if signedOut {
		st.backoffUntil = at.Add(quotaSignedOutBackoff)
	} else {
		st.backoffUntil = at.Add(s.randDuration(quotaErrorBackoffMin, quotaErrorBackoffMax))
	}
	s.rollThresholdsLocked(st)
}

func (s *quotaSyncState) clearPending(rt string) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if st := s.byRT[rt]; st != nil {
		st.pending = false
	}
}

func runtimeSupportsActiveQuotaSync(rt string) bool {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "agy", "codex":
		return true
	default:
		// Claude Code reports live quota passively via official stream-json
		// `rate_limit_event` packets during execution; `claude auth status`
		// does not return quota buckets.
		return false
	}
}

func (s *quotaSyncState) onProgress(rt string, delta int) (bool, time.Duration) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if delta <= 0 || !runtimeSupportsActiveQuotaSync(rt) {
		return false, 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.ensureLocked(rt)
	st.progressUnits += delta
	if st.pending {
		return false, 0
	}
	now := s.clock()
	if !st.backoffUntil.IsZero() && now.Before(st.backoffUntil) {
		return false, 0
	}
	elapsed := 24 * time.Hour
	if !st.lastSyncAt.IsZero() {
		elapsed = now.Sub(st.lastSyncAt)
	}
	reachedBudget := st.progressUnits >= st.nextProgressTarget && elapsed >= st.nextMinInterval
	reachedSlowFloor := st.progressUnits >= 1 && elapsed >= st.nextMaxInterval
	if !reachedBudget && !reachedSlowFloor {
		return false, 0
	}
	st.pending = true
	st.progressUnits = 0
	return true, s.randDuration(quotaMidRunJitterMin, quotaMidRunJitterMax)
}

func (s *quotaSyncState) onRunFinished(rt string, state domain.State) (bool, time.Duration) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if !runtimeSupportsActiveQuotaSync(rt) || state == domain.Interrupted {
		return false, 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.ensureLocked(rt)
	if st.pending {
		return false, 0
	}
	now := s.clock()
	if !st.backoffUntil.IsZero() && now.Before(st.backoffUntil) {
		return false, 0
	}
	elapsed := 24 * time.Hour
	if !st.lastSyncAt.IsZero() {
		elapsed = now.Sub(st.lastSyncAt)
	}
	if elapsed < st.nextPostRunCooldown {
		return false, 0
	}
	st.pending = true
	st.progressUnits = 0
	return true, s.randDuration(quotaPostRunJitterMin, quotaPostRunJitterMax)
}

// runProgressTracker turns per-run stream updates into deduplicated task progress
// units (plan step completions, tool completions, and assistant response phases).
type runProgressTracker struct {
	mu             sync.Mutex
	completedTools map[string]struct{}
	seenAssistant  map[string]struct{}
	seenPlan       bool
	planCompleted  int
	totalUnits     int
}

func newRunProgressTracker() *runProgressTracker {
	return &runProgressTracker{
		completedTools: make(map[string]struct{}, 8),
		seenAssistant:  make(map[string]struct{}, 4),
	}
}

func (t *runProgressTracker) observe(u agent.Update) int {
	t.mu.Lock()
	defer t.mu.Unlock()

	delta := 0
	switch u.Kind {
	case "plan":
		done := countCompletedPlanSteps(u.Text)
		if !t.seenPlan {
			t.seenPlan = true
			if done > 0 {
				delta = done * 2
				t.planCompleted = done
			} else {
				delta = 1
			}
		} else if done > t.planCompleted {
			delta = (done - t.planCompleted) * 2
			t.planCompleted = done
		}
	case "tool":
		id := strings.TrimSpace(u.ID)
		st := strings.ToLower(strings.TrimSpace(u.Status))
		if id != "" && st != "" && st != "inprogress" && st != "in_progress" && st != "running" {
			if _, seen := t.completedTools[id]; !seen {
				t.completedTools[id] = struct{}{}
				delta = 1
			}
		}
	case "assistant":
		id := strings.TrimSpace(u.ID)
		if id != "" && strings.TrimSpace(u.Text) != "" {
			if _, seen := t.seenAssistant[id]; !seen {
				t.seenAssistant[id] = struct{}{}
				delta = 1
			}
		}
	}
	t.totalUnits += delta
	return delta
}

func isPlanStepCompleted(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "completed", "done", "finished", "success":
		return true
	default:
		return false
	}
}

func countCompletedPlanSteps(raw string) int {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return 0
	}
	type stepLike struct {
		Status string `json:"status"`
	}
	count := func(items []stepLike) int {
		n := 0
		for _, it := range items {
			if isPlanStepCompleted(it.Status) {
				n++
			}
		}
		return n
	}
	if strings.HasPrefix(trimmed, "[") {
		var list []stepLike
		if json.Unmarshal([]byte(trimmed), &list) == nil {
			return count(list)
		}
		return 0
	}
	if !strings.HasPrefix(trimmed, "{") {
		return 0
	}
	var obj struct {
		Steps   []stepLike `json:"steps"`
		Plan    []stepLike `json:"plan"`
		Entries []stepLike `json:"entries"`
		Todos   []stepLike `json:"todos"`
	}
	if json.Unmarshal([]byte(trimmed), &obj) != nil {
		return 0
	}
	switch {
	case len(obj.Steps) > 0:
		return count(obj.Steps)
	case len(obj.Plan) > 0:
		return count(obj.Plan)
	case len(obj.Entries) > 0:
		return count(obj.Entries)
	case len(obj.Todos) > 0:
		return count(obj.Todos)
	default:
		return 0
	}
}

func (a *App) ensureQuotaSync() *quotaSyncState {
	a.probeMu.Lock()
	defer a.probeMu.Unlock()
	if a.quotaSync == nil {
		a.quotaSync = newQuotaSyncState()
	}
	return a.quotaSync
}

func (a *App) lifecycleCtx() context.Context {
	if a.appCtx != nil {
		return a.appCtx
	}
	return context.Background()
}

func (a *App) notifyQuotaUpdated(rt string) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if a.db == nil || rt == "" || a.isStopping() {
		return
	}
	ctx, cancel := context.WithTimeout(a.lifecycleCtx(), 2*time.Second)
	defer cancel()
	_ = a.db.EmitEvent(ctx, "QuotaUpdated", rt)
}

func (a *App) shouldSkipActiveQuotaSync(rt string) bool {
	if !runtimeSupportsActiveQuotaSync(rt) {
		return true
	}
	if _, ok := a.adapters[rt]; !ok {
		return true
	}
	if rt == "codex" {
		a.probeMu.Lock()
		entry, hasCache := a.probeCache[rt]
		a.probeMu.Unlock()
		if hasCache && entry.info.Account != nil && entry.info.Account.LoggedIn &&
			entry.info.Account.AuthMethod != "" && entry.info.Account.AuthMethod != "chatgpt" {
			return true
		}
	}
	return false
}

func (a *App) onTaskProgress(rt string, delta int) {
	if delta <= 0 || a.isStopping() || a.shouldSkipActiveQuotaSync(rt) {
		return
	}
	qs := a.ensureQuotaSync()
	if trigger, jitter := qs.onProgress(rt, delta); trigger {
		a.scheduleAutoQuotaSync(rt, jitter)
	}
}

func (a *App) onTaskFinished(rt string, state domain.State) {
	if a.isStopping() || a.shouldSkipActiveQuotaSync(rt) {
		return
	}
	qs := a.ensureQuotaSync()
	if trigger, jitter := qs.onRunFinished(rt, state); trigger {
		a.scheduleAutoQuotaSync(rt, jitter)
	}
}

func (a *App) onTaskAuthFailure(rt string) {
	if a.isStopping() || a.shouldSkipActiveQuotaSync(rt) {
		return
	}
	qs := a.ensureQuotaSync()
	qs.recordFailure(rt, false, qs.clock())
}

func (a *App) scheduleAutoQuotaSync(rt string, jitter time.Duration) {
	qs := a.ensureQuotaSync()
	ctx := a.lifecycleCtx()
	if a.isStopping() || ctx.Err() != nil {
		qs.clearPending(rt)
		return
	}
	go func() {
		defer qs.clearPending(rt)
		if jitter > 0 {
			timer := time.NewTimer(jitter)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				return
			}
		}
		if a.isStopping() || ctx.Err() != nil {
			return
		}
		a.runBackgroundQuotaSync(ctx, rt)
	}()
}

func (a *App) runBackgroundQuotaSync(ctx context.Context, rt string) {
	ad, ok := a.adapters[rt]
	if !ok {
		return
	}
	qs := a.ensureQuotaSync()
	cfg := a.runtimeConfig(rt)
	_, refreshed, signedOut := a.probeQuotaOnlyStatus(ctx, rt, ad, cfg, false)
	now := qs.clock()
	if signedOut {
		qs.recordFailure(rt, true, now)
		return
	}
	if !refreshed {
		qs.recordFailure(rt, false, now)
	}
}
