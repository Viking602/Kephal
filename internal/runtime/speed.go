package runtime

import (
	"math"
	"time"
	"unicode/utf8"

	"akivli/internal/domain"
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
	activeGen   time.Duration
	stepStartAt time.Time
	lastDeltaAt time.Time
	inBurst     bool
	inTool      bool

	// Output token accounting:
	//   liveOutputTokens = confirmedOut + round(pendingEstOut)
	// pendingEstOut resets to 0 whenever an exact server usage report arrives,
	// so multi-step turns always keep counting up live during step 2, 3, ...
	confirmedOut   int64
	pendingEstOut  float64
	totalTokens    int64
	inputTokens    int64
	hasExactUsage  bool
	seenTotalOut   int64
	hasSeenTotal   bool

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
		t.activeGen += 60 * time.Millisecond
	} else {
		dt := now.Sub(t.lastDeltaAt)
		if dt < 0 {
			dt = 0
		}
		if dt <= 1800*time.Millisecond {
			t.activeGen += dt
		} else {
			// Gap > 1.8s indicates pause between steps; start a new generation burst.
			t.activeGen += 60 * time.Millisecond
		}
		t.lastDeltaAt = now
	}

	t.pendingEstOut += tok
	t.window = append(t.window, speedSample{at: now, tok: tok})
	t.pruneWindow(now)

	if wTPS := t.windowTPS(now); wTPS > 0 {
		if t.emaTPS <= 0 {
			t.emaTPS = wTPS
		} else {
			t.emaTPS = 0.45*wTPS + 0.55*t.emaTPS
		}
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
}

// ResumeGeneration marks completion of local tool execution and start of the next
// LLM generation step.
func (t *SpeedTracker) ResumeGeneration(now time.Time) {
	if now.IsZero() {
		now = time.Now()
	}
	t.inTool = false
	if t.stepStartAt.IsZero() {
		t.stepStartAt = now
	}
}

// RecordExactUsage folds an authoritative provider usage report into the tracker.
// stepOut/stepIn/stepTotal describe the most recent API call (e.g. Codex `last`),
// while threadTotalOut/threadTotalAll optionally provide cumulative thread totals
// (e.g. Codex `total`).
func (t *SpeedTracker) RecordExactUsage(now time.Time, stepOut, stepIn, stepTotal, threadTotalOut, threadTotalAll int64) {
	if now.IsZero() {
		now = time.Now()
	}
	deltaOut := stepOut
	if threadTotalOut > 0 {
		if t.hasSeenTotal && threadTotalOut >= t.seenTotalOut {
			if diff := threadTotalOut - t.seenTotalOut; diff > 0 {
				deltaOut = diff
			}
		} else if !t.hasSeenTotal && deltaOut <= 0 {
			deltaOut = threadTotalOut
		}
		t.seenTotalOut = threadTotalOut
		t.hasSeenTotal = true
	}

	if deltaOut > 0 {
		t.confirmedOut += deltaOut
		// If the model produced hidden reasoning tokens without emitting text deltas,
		// credit the step's active generation window so tok/s reflects real speed.
		if t.pendingEstOut < float64(deltaOut)*0.35 && !t.stepStartAt.IsZero() && !t.inTool {
			stepDur := now.Sub(t.stepStartAt)
			if stepDur > 0 && stepDur < 45*time.Second {
				// Credit only the portion not already counted in activeGen during this step.
				if t.activeGen < stepDur {
					t.activeGen = stepDur
				}
			}
		}
	} else if t.pendingEstOut > 0 {
		t.confirmedOut += int64(math.Round(t.pendingEstOut))
	}
	t.pendingEstOut = 0
	t.inBurst = false
	t.stepStartAt = now

	if stepIn > 0 {
		t.inputTokens = stepIn
	}
	if threadTotalAll > 0 {
		t.totalTokens = threadTotalAll
	} else if stepTotal > 0 {
		t.totalTokens = stepTotal
	} else if t.inputTokens > 0 || t.confirmedOut > 0 {
		t.totalTokens = t.inputTokens + t.confirmedOut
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
	if now.IsZero() {
		now = time.Now()
	}
	if outTok > t.confirmedOut {
		t.confirmedOut = outTok
		t.pendingEstOut = 0
	}
	if inTok > 0 {
		t.inputTokens = inTok
	}
	if totalTok > 0 {
		t.totalTokens = totalTok
	} else if t.inputTokens > 0 || t.confirmedOut > 0 {
		t.totalTokens = t.inputTokens + t.confirmedOut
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
	if total < outTok && (t.inputTokens > 0 || total > 0) {
		total = t.inputTokens + outTok
	}
	return domain.UsageMetrics{
		TotalTokens:  total,
		OutputTokens: outTok,
		InputTokens:  t.inputTokens,
		TokensPerSec: tps,
		DurationMs:   dur.Milliseconds(),
		ServiceTier:  t.tierLabel(),
		Estimated:    !t.hasExactUsage || t.pendingEstOut >= 1,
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
