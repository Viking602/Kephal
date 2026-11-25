package runtime

import (
	"math"
	"time"
	"unicode/utf8"

	"vortex/internal/domain"
)

type speedSample struct {
	at  time.Time
	tok float64
}

// SpeedTracker measures real-time token throughput and cumulative turn output
// tokens across multi-step agent runs without diluting generation speed with
// local shell/tool execution time.
type SpeedTracker struct {
	serviceTier string

	// Active generation time (excludes local tool execution pauses).
	activeGen       time.Duration
	stepActiveGen   time.Duration
	stepStartAt     time.Time
	lastDeltaAt     time.Time
	gapOriginAt     time.Time
	gapBurstStartAt time.Time
	gapPending      time.Duration
	inBurst         bool
	inTool          bool

	// Output token accounting:
	//   liveOutputTokens = confirmedOut + round(pendingEstOut)
	// pendingEstOut resets to 0 whenever an exact server usage report arrives,
	// so multi-step turns always keep counting up live during step 2, 3, ...
	confirmedOut        int64
	pendingEstOut       float64
	totalTokens         int64
	inputTokens         int64
	cacheReadTokens     int64
	cacheWriteTokens    int64
	cacheKnown          bool
	contextTokens       int64
	contextWindow       int64
	hasExactUsage       bool
	seenTotalOut        int64
	seenTotalIn         int64
	seenTotalCacheRead  int64
	seenTotalCacheWrite int64
	seenTotalAll        int64
	hasSeenTotal        bool

	// Rolling 3-second sliding window + EMA for smooth, responsive live tok/s.
	window      []speedSample
	emaTPS      float64
	lastEmitAt  time.Time
	lastEmitOut int64
	lastEmitTPS float64
}

// NewSpeedTracker initializes a live token speed tracker for one run.
func NewSpeedTracker(startedAt time.Time, serviceTier string) *SpeedTracker {
	if startedAt.IsZero() {
		startedAt = time.Now()
	}
	return &SpeedTracker{
		serviceTier: serviceTier,
		stepStartAt: startedAt,
	}
}

// EstimateTokens estimates token count for a streamed text delta (ASCII ~4 chars/tok,
// CJK/non-ASCII ~1.5 runes/tok).
func EstimateTokens(delta string) float64 {
	if delta == "" {
		return 0
	}
	var ascii, nonASCII float64
	for i := 0; i < len(delta); {
		if delta[i] < utf8.RuneSelf {
			ascii++
			i++
			continue
		}
		_, size := utf8.DecodeRuneInString(delta[i:])
		nonASCII++
		i += size
	}
	est := ascii/4.0 + nonASCII/1.5
	if est < 0.25 {
		est = 0.25
	}
	return est
}

// RecordDelta records an incoming assistant or reasoning text delta at time now.
func (t *SpeedTracker) RecordDelta(now time.Time, delta string) {
	if delta == "" {
		return
	}
	if now.IsZero() {
		now = time.Now()
	}
	tok := EstimateTokens(delta)
	t.inTool = false
	if t.stepStartAt.IsZero() {
		t.stepStartAt = now
	}
	if !t.inBurst {
		t.inBurst = true
		t.lastDeltaAt = now
		// Seed a tiny initial slice so single-chunk bursts don't divide by 0.
		add := 60 * time.Millisecond
		// If a single large chunk arrives already buffered (e.g. OS/pipe flush) rather
		// than incremental token streaming, credit the elapsed step duration (up to 15s)
		// so one buffered write never explodes tok/s.
		if tok >= 30 && !t.stepStartAt.IsZero() {
			if el := now.Sub(t.stepStartAt); el > add && el <= 15*time.Second {
				add = el
				t.gapOriginAt = t.stepStartAt
				t.gapBurstStartAt = now
				t.gapPending = 0
			}
		}
		t.activeGen += add
		t.stepActiveGen += add
	} else {
		dt := now.Sub(t.lastDeltaAt)
		if dt < 0 {
			dt = 0
		}
		if dt <= 1800*time.Millisecond {
			t.activeGen += dt
			t.stepActiveGen += dt
		} else {
			// Gap > 1.8s may be a pause between sub-bursts OR an OS/pipe stall that
			// buffered tokens while the window was backgrounded. Seed 60ms now and
			// remember the gap origin so a sudden <250ms buffered flood credits the
			// real wall-clock stall duration instead of spiking tok/s.
			const seed = 60 * time.Millisecond
			t.activeGen += seed
			t.stepActiveGen += seed
			if dt <= 15*time.Second {
				t.gapOriginAt = t.lastDeltaAt
				t.gapBurstStartAt = now
				t.gapPending = dt - seed
			} else {
				t.gapOriginAt = time.Time{}
				t.gapBurstStartAt = time.Time{}
				t.gapPending = 0
			}
		}
		t.lastDeltaAt = now
	}

	t.pendingEstOut += tok
	t.window = append(t.window, speedSample{at: now, tok: tok})
	t.pruneWindow(now)
	t.reconcileBufferedBurst(now)

	if wTPS := t.windowTPS(now); wTPS > 0 {
		if t.emaTPS <= 0 {
			t.emaTPS = wTPS
		} else {
			t.emaTPS = 0.45*wTPS + 0.55*t.emaTPS
		}
	}
}

// reconcileBufferedBurst detects when an OS/pipe stall (gap > 1.8s) is followed by a
// tight buffered flood of chunks arriving within <250ms, and credits the real stall
// duration into activeGen so both averageTPS and windowTPS stay accurate.
func (t *SpeedTracker) reconcileBufferedBurst(now time.Time) {
	if t.gapOriginAt.IsZero() || t.gapBurstStartAt.IsZero() || len(t.window) == 0 {
		return
	}
	burstSpan := now.Sub(t.gapBurstStartAt)
	if burstSpan >= 250*time.Millisecond {
		// Streaming continued smoothly after the pause without a buffered flood.
		t.gapOriginAt = time.Time{}
		t.gapBurstStartAt = time.Time{}
		t.gapPending = 0
		return
	}
	var sum float64
	for _, s := range t.window {
		if !s.at.Before(t.gapBurstStartAt) {
			sum += s.tok
		}
	}
	// A buffered pipe drain dumps >=25 tokens inside <250ms (>250 tok/s over 150ms floor)
	// immediately after a multi-second silence.
	if sum >= 25 && sum/0.15 > 250 && t.gapPending > 0 {
		t.activeGen += t.gapPending
		t.stepActiveGen += t.gapPending
		t.gapPending = 0
	}
}

// PauseGeneration marks entry into local tool execution so tool runtime does not
// dilute the model's token generation speed.
func (t *SpeedTracker) PauseGeneration(now time.Time) {
	if now.IsZero() {
		now = time.Now()
	}
	t.inBurst = false
	t.inTool = true
	t.stepStartAt = time.Time{}
	t.stepActiveGen = 0
	t.gapOriginAt = time.Time{}
	t.gapBurstStartAt = time.Time{}
	t.gapPending = 0
}

// ResumeGeneration marks completion of local tool execution and start of the next
// LLM generation step.
func (t *SpeedTracker) ResumeGeneration(now time.Time) {
	if now.IsZero() {
		now = time.Now()
	}
	t.inTool = false
	t.stepActiveGen = 0
	t.gapOriginAt = time.Time{}
	t.gapBurstStartAt = time.Time{}
	t.gapPending = 0
	if t.stepStartAt.IsZero() {
		t.stepStartAt = now
	}
}

// RecordExactUsage folds an authoritative provider usage report into the tracker.
// stepOut/stepIn/stepTotal describe the most recent API call (e.g. Codex `last`),
// while threadTotalOut/threadTotalAll optionally provide cumulative thread totals
// (e.g. Codex `total`).
func (t *SpeedTracker) RecordExactUsage(now time.Time, stepOut, stepIn, stepTotal, threadTotalOut, threadTotalAll int64) {
	t.RecordExactUsageSample(
		now,
		domain.UsageMetrics{
			OutputTokens: stepOut,
			InputTokens:  stepIn,
			TotalTokens:  stepTotal,
		},
		domain.UsageMetrics{
			OutputTokens: threadTotalOut,
			TotalTokens:  threadTotalAll,
		},
	)
}

// RecordExactUsageSample folds an authoritative per-step + optional thread-cumulative
// usage breakdown (including prompt-cache read/write tokens) into the turn tracker.
// On multi-turn resumed threads, per-turn deltas are accumulated without double-counting
// earlier turns or duplicate notifications.
func (t *SpeedTracker) RecordExactUsageSample(now time.Time, step, threadTotal domain.UsageMetrics) {
	if now.IsZero() {
		now = time.Now()
	}
	hasThread := threadTotal.TotalTokens > 0 || threadTotal.OutputTokens > 0 ||
		threadTotal.InputTokens > 0 || threadTotal.CacheReadTokens > 0 || threadTotal.CacheWriteTokens > 0

	var (
		deltaOut = step.OutputTokens
		deltaIn  = step.InputTokens
		deltaCR  = step.CacheReadTokens
		deltaCW  = step.CacheWriteTokens
		deltaAll = step.TotalTokens
	)
	if step.ContextWindow > 0 {
		t.contextWindow = step.ContextWindow
	} else if threadTotal.ContextWindow > 0 {
		t.contextWindow = threadTotal.ContextWindow
	}
	if step.ContextTokens > 0 {
		t.contextTokens = step.ContextTokens
	} else if step.TotalTokens > 0 {
		t.contextTokens = step.TotalTokens
	} else if sum := step.InputTokens + step.CacheReadTokens + step.CacheWriteTokens + step.OutputTokens; sum > 0 {
		t.contextTokens = sum
	}

	if hasThread {
		if t.hasSeenTotal {
			if threadTotal.TotalTokens == t.seenTotalAll &&
				threadTotal.OutputTokens == t.seenTotalOut &&
				threadTotal.InputTokens == t.seenTotalIn &&
				threadTotal.CacheReadTokens == t.seenTotalCacheRead &&
				threadTotal.CacheWriteTokens == t.seenTotalCacheWrite {
				// Exact duplicate notification for the same API step; ignore.
				return
			}
			if threadTotal.OutputTokens >= t.seenTotalOut {
				deltaOut = threadTotal.OutputTokens - t.seenTotalOut
			}
			if threadTotal.InputTokens >= t.seenTotalIn && (threadTotal.InputTokens > 0 || t.seenTotalIn > 0) {
				deltaIn = threadTotal.InputTokens - t.seenTotalIn
			}
			if threadTotal.CacheReadTokens >= t.seenTotalCacheRead && (threadTotal.CacheReadTokens > 0 || t.seenTotalCacheRead > 0) {
				deltaCR = threadTotal.CacheReadTokens - t.seenTotalCacheRead
			}
			if threadTotal.CacheWriteTokens >= t.seenTotalCacheWrite && (threadTotal.CacheWriteTokens > 0 || t.seenTotalCacheWrite > 0) {
				deltaCW = threadTotal.CacheWriteTokens - t.seenTotalCacheWrite
			}
			if threadTotal.TotalTokens >= t.seenTotalAll && (threadTotal.TotalTokens > 0 || t.seenTotalAll > 0) {
				deltaAll = threadTotal.TotalTokens - t.seenTotalAll
			}
		} else {
			if deltaOut <= 0 && threadTotal.OutputTokens > 0 {
				deltaOut = threadTotal.OutputTokens
			}
			if deltaIn <= 0 && deltaCR <= 0 && deltaCW <= 0 {
				deltaIn = threadTotal.InputTokens
				deltaCR = threadTotal.CacheReadTokens
				deltaCW = threadTotal.CacheWriteTokens
			}
			if deltaAll <= 0 && threadTotal.TotalTokens > 0 {
				deltaAll = threadTotal.TotalTokens
			}
		}
		t.seenTotalOut = threadTotal.OutputTokens
		t.seenTotalIn = threadTotal.InputTokens
		t.seenTotalCacheRead = threadTotal.CacheReadTokens
		t.seenTotalCacheWrite = threadTotal.CacheWriteTokens
		t.seenTotalAll = threadTotal.TotalTokens
		t.hasSeenTotal = true
	}

	if deltaOut > 0 {
		t.confirmedOut += deltaOut
		// If the model produced hidden reasoning tokens or buffered output without
		// emitting proportional live text deltas, credit only the uncounted portion
		// of this step's wall duration so multi-step turns and background stalls
		// reflect true generation speed.
		if t.pendingEstOut < float64(deltaOut)*0.55 && !t.stepStartAt.IsZero() && !t.inTool {
			stepDur := now.Sub(t.stepStartAt)
			if stepDur > t.stepActiveGen && stepDur < 10*time.Minute {
				t.activeGen += stepDur - t.stepActiveGen
			}
		}
	} else if t.pendingEstOut > 0 {
		t.confirmedOut += int64(math.Round(t.pendingEstOut))
	}
	t.pendingEstOut = 0
	t.stepActiveGen = 0
	t.inBurst = false
	t.gapOriginAt = time.Time{}
	t.gapBurstStartAt = time.Time{}
	t.gapPending = 0
	t.stepStartAt = now

	if deltaIn > 0 {
		t.inputTokens += deltaIn
	}
	if deltaCR > 0 {
		t.cacheReadTokens += deltaCR
	}
	if deltaCW > 0 {
		t.cacheWriteTokens += deltaCW
	}
	if deltaAll > 0 {
		t.totalTokens += deltaAll
	} else if sum := deltaIn + deltaCR + deltaCW + deltaOut; sum > 0 {
		t.totalTokens += sum
	}
	if step.CacheKnown || threadTotal.CacheKnown || t.cacheReadTokens > 0 || t.cacheWriteTokens > 0 {
		t.cacheKnown = true
	}
	t.hasExactUsage = true

	if avg := t.averageTPS(); avg > 0 {
		if t.emaTPS <= 0 {
			t.emaTPS = avg
		} else {
			t.emaTPS = 0.55*avg + 0.45*t.emaTPS
		}
	}
}

// RecordStreamTotalUsage folds a single-turn cumulative usage snapshot (used by
// Claude Code and AGY stream-json where Usage reflects the turn's running total).
func (t *SpeedTracker) RecordStreamTotalUsage(now time.Time, outTok, inTok, totalTok int64) {
	t.RecordStreamUsage(now, domain.UsageMetrics{
		OutputTokens: outTok,
		InputTokens:  inTok,
		TotalTokens:  totalTok,
	}, false)
}

// RecordStreamUsage folds a stream-json UsageMetrics frame (including cache read/write).
// When final is true (e.g. terminal `result` event), exact turn totals replace earlier
// per-step streaming estimates; otherwise high-water marks advance monotonically.
func (t *SpeedTracker) RecordStreamUsage(now time.Time, u domain.UsageMetrics, final bool) {
	if now.IsZero() {
		now = time.Now()
	}
	var deltaOut int64
	if final {
		if u.OutputTokens > t.confirmedOut {
			deltaOut = u.OutputTokens - t.confirmedOut
		}
		if u.OutputTokens > 0 {
			t.confirmedOut = u.OutputTokens
		}
		if u.InputTokens > 0 || u.CacheReadTokens > 0 || u.CacheWriteTokens > 0 || u.TotalTokens > 0 {
			t.inputTokens = u.InputTokens
			t.cacheReadTokens = u.CacheReadTokens
			t.cacheWriteTokens = u.CacheWriteTokens
		}
		if u.TotalTokens > 0 {
			t.totalTokens = u.TotalTokens
		} else if sum := t.inputTokens + t.cacheReadTokens + t.cacheWriteTokens + t.confirmedOut; sum > 0 {
			t.totalTokens = sum
		}
	} else {
		if u.OutputTokens > t.confirmedOut {
			deltaOut = u.OutputTokens - t.confirmedOut
			t.confirmedOut = u.OutputTokens
		}
		if u.InputTokens > t.inputTokens {
			t.inputTokens = u.InputTokens
		}
		if u.CacheReadTokens > t.cacheReadTokens {
			t.cacheReadTokens = u.CacheReadTokens
		}
		if u.CacheWriteTokens > t.cacheWriteTokens {
			t.cacheWriteTokens = u.CacheWriteTokens
		}
		if u.TotalTokens > t.totalTokens {
			t.totalTokens = u.TotalTokens
		} else if sum := t.inputTokens + t.cacheReadTokens + t.cacheWriteTokens + t.confirmedOut; sum > t.totalTokens {
			t.totalTokens = sum
		}
	}
	if deltaOut > 0 {
		if t.pendingEstOut < float64(deltaOut)*0.55 && !t.stepStartAt.IsZero() && !t.inTool {
			stepDur := now.Sub(t.stepStartAt)
			if stepDur > t.stepActiveGen && stepDur < 10*time.Minute {
				t.activeGen += stepDur - t.stepActiveGen
			}
		}
		t.pendingEstOut = 0
		t.stepActiveGen = 0
		t.inBurst = false
		t.gapOriginAt = time.Time{}
		t.gapPending = 0
		t.stepStartAt = now
	}
	if u.ContextTokens > 0 {
		t.contextTokens = u.ContextTokens
	}
	if u.ContextWindow > 0 {
		t.contextWindow = u.ContextWindow
	}
	if u.CacheKnown || t.cacheReadTokens > 0 || t.cacheWriteTokens > 0 {
		t.cacheKnown = true
	}
	t.hasExactUsage = true
	if avg := t.averageTPS(); avg > 0 {
		if t.emaTPS <= 0 {
			t.emaTPS = avg
		} else {
			t.emaTPS = 0.50*avg + 0.50*t.emaTPS
		}
	}
}

// ShouldEmit reports whether a live usage update should be flushed at time now.
func (t *SpeedTracker) ShouldEmit(now time.Time) bool {
	if now.IsZero() {
		now = time.Now()
	}
	if t.LiveOutputTokens() < 2 {
		return false
	}
	if !t.lastEmitAt.IsZero() && now.Sub(t.lastEmitAt) < 150*time.Millisecond {
		return false
	}
	m := t.Snapshot(now)
	if m.OutputTokens == t.lastEmitOut && math.Abs(m.TokensPerSec-t.lastEmitTPS) < 0.2 {
		return false
	}
	return true
}

// MarkEmitted records that Snapshot(now) was published.
func (t *SpeedTracker) MarkEmitted(now time.Time, m domain.UsageMetrics) {
	if now.IsZero() {
		now = time.Now()
	}
	t.lastEmitAt = now
	t.lastEmitOut = m.OutputTokens
	t.lastEmitTPS = m.TokensPerSec
}

// LiveOutputTokens returns confirmed + in-flight estimated output tokens.
func (t *SpeedTracker) LiveOutputTokens() int64 {
	return t.confirmedOut + int64(math.Round(t.pendingEstOut))
}

// Snapshot computes the current UsageMetrics without diluting generation speed
// by local tool execution pauses.
func (t *SpeedTracker) Snapshot(now time.Time) domain.UsageMetrics {
	if now.IsZero() {
		now = time.Now()
	}
	outTok := t.LiveOutputTokens()
	tps := t.emaTPS
	if wTPS := t.windowTPS(now); wTPS > 0 {
		if tps <= 0 {
			tps = wTPS
		} else {
			tps = 0.35*wTPS + 0.65*tps
		}
	}
	if tps <= 0 {
		tps = t.averageTPS()
	}
	dur := t.activeGen
	if dur < 150*time.Millisecond && outTok > 0 {
		dur = 150 * time.Millisecond
	}
	total := t.totalTokens
	partsSum := t.inputTokens + t.cacheReadTokens + t.cacheWriteTokens + outTok
	if total < outTok && partsSum > 0 {
		total = partsSum
	} else if total == 0 && partsSum > 0 {
		total = partsSum
	}
	return domain.UsageMetrics{
		TotalTokens:      total,
		OutputTokens:     outTok,
		InputTokens:      t.inputTokens,
		CacheReadTokens:  t.cacheReadTokens,
		CacheWriteTokens: t.cacheWriteTokens,
		CacheKnown:       t.cacheKnown || t.cacheReadTokens > 0 || t.cacheWriteTokens > 0,
		ContextTokens:    t.contextTokens,
		ContextWindow:    t.contextWindow,
		TokensPerSec:     tps,
		DurationMs:       dur.Milliseconds(),
		ServiceTier:      t.tierLabel(),
		Estimated:        !t.hasExactUsage || t.pendingEstOut >= 1,
	}
}

func (t *SpeedTracker) tierLabel() string {
	if t.serviceTier == string(domain.TierFast) || t.serviceTier == string(domain.TierUltrafast) {
		return t.serviceTier
	}
	return ""
}

func (t *SpeedTracker) pruneWindow(now time.Time) {
	cutoff := now.Add(-3 * time.Second)
	drop := 0
	for drop < len(t.window) && t.window[drop].at.Before(cutoff) {
		drop++
	}
	if drop > 0 {
		t.window = append(t.window[:0], t.window[drop:]...)
	}
}

func (t *SpeedTracker) windowTPS(now time.Time) float64 {
	t.pruneWindow(now)
	if len(t.window) == 0 {
		return 0
	}
	// Only compute live window speed when a delta arrived recently (< 2.5s ago).
	last := t.window[len(t.window)-1].at
	if now.Sub(last) > 2500*time.Millisecond {
		return 0
	}
	var sum float64
	for _, s := range t.window {
		sum += s.tok
	}
	if sum < 1.5 {
		return 0
	}
	span := last.Sub(t.window[0].at)
	if span < 150*time.Millisecond {
		span = 150 * time.Millisecond
	}
	// If a multi-second silence just ended with a tight buffered pipe flood (<250ms),
	// measure throughput over the real stall-to-flush span rather than dividing a giant
	// buffered dump by the 150ms minimum floor.
	if !t.gapOriginAt.IsZero() && !t.gapBurstStartAt.IsZero() && last.Sub(t.gapBurstStartAt) < 250*time.Millisecond && sum >= 25 && sum/span.Seconds() > 250 {
		if stallSpan := last.Sub(t.gapOriginAt); stallSpan > span && stallSpan <= 15*time.Second {
			span = stallSpan
		}
	}
	return sum / span.Seconds()
}

func (t *SpeedTracker) averageTPS() float64 {
	out := float64(t.LiveOutputTokens())
	if out <= 0 {
		return 0
	}
	dur := t.activeGen
	if dur < 150*time.Millisecond {
		dur = 150 * time.Millisecond
	}
	return out / dur.Seconds()
}
