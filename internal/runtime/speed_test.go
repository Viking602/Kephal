package runtime

import (
	"math"
	"strings"
	"testing"
	"time"

	"kephal/internal/domain"
)

func TestSpeedTrackerExcludesToolPausesAndUpdatesAcrossSteps(t *testing.T) {
	t0 := time.Date(2026, 11, 20, 7, 0, 0, 0, time.UTC)
	st := NewSpeedTracker(t0, "fast")

	// Step 1: stream ~20 tokens over 200ms (~100 tok/s)
	st.RecordDelta(t0, "确认当前工作树是前端项目")
	st.RecordDelta(t0.Add(100*time.Millisecond), "，主要代码集中在变更、发布模块")
	st.RecordDelta(t0.Add(200*time.Millisecond), "，下面开始核对实际调用链。")

	m1 := st.Snapshot(t0.Add(200 * time.Millisecond))
	if m1.OutputTokens < 10 || m1.TokensPerSec < 40 {
		t.Fatalf("expected lively step-1 live speed, got %+v", m1)
	}

	// Exact server usage arrives at end of step 1 (includes reasoning tokens: 1000 out)
	st.RecordExactUsage(t0.Add(300*time.Millisecond), 1000, 12000, 13000, 1000, 13000)

	// Simulate 45 seconds of local shell tool execution!
	st.PauseGeneration(t0.Add(350 * time.Millisecond))
	st.ResumeGeneration(t0.Add(45350 * time.Millisecond))

	// Step 2: stream more tokens after tool execution — output tokens MUST climb past 1000,
	// and tok/s MUST NOT collapse to 1000/45s (~22 tok/s)!
	st.RecordDelta(t0.Add(45400*time.Millisecond), "已经检查完所有核心路由与审批调用链")
	st.RecordDelta(t0.Add(45520*time.Millisecond), "，接下来整理关键风险与结论。")

	m2 := st.Snapshot(t0.Add(45520 * time.Millisecond))
	if m2.OutputTokens <= 1000 {
		t.Fatalf("step-2 output tokens froze instead of incrementing past 1000: %+v", m2)
	}
	if m2.TokensPerSec < 80 {
		t.Fatalf("tool execution pause diluted tok/s (got %.1f tok/s, expected >= 80): %+v", m2.TokensPerSec, m2)
	}
}

func TestSpeedTrackerCacheDeltasMultiTurnNoDoubleCount(t *testing.T) {
	t0 := time.Date(2026, 11, 21, 5, 0, 0, 0, time.UTC)

	// Turn 1 (2 steps)
	st1 := NewSpeedTracker(t0, "")
	st1.RecordExactUsageSample(t0.Add(200*time.Millisecond),
		domain.UsageMetrics{InputTokens: 2000, CacheReadTokens: 10000, OutputTokens: 400, TotalTokens: 12400},
		domain.UsageMetrics{InputTokens: 2000, CacheReadTokens: 10000, OutputTokens: 400, TotalTokens: 12400},
	)
	st1.RecordExactUsageSample(t0.Add(600*time.Millisecond),
		domain.UsageMetrics{InputTokens: 500, CacheReadTokens: 12500, OutputTokens: 300, TotalTokens: 13300},
		domain.UsageMetrics{InputTokens: 2500, CacheReadTokens: 22500, OutputTokens: 700, TotalTokens: 25700},
	)
	m1 := st1.Snapshot(t0.Add(600 * time.Millisecond))
	if m1.TotalTokens != 25700 || m1.InputTokens != 2500 || m1.CacheReadTokens != 22500 || m1.OutputTokens != 700 {
		t.Fatalf("unexpected Turn 1 metrics: %+v", m1)
	}
	if hit, ok := m1.CacheHitRate(); !ok || math.Abs(hit-90.0) > 0.01 {
		t.Fatalf("expected 90.0%% cache hit rate on Turn 1, got %.2f%% (ok=%v)", hit, ok)
	}

	// Turn 2 on resumed Codex thread (threadTotal starts cumulative from Turn 1!)
	st2 := NewSpeedTracker(t0.Add(5*time.Second), "")
	// Step 1 of Turn 2
	st2.RecordExactUsageSample(t0.Add(5200*time.Millisecond),
		domain.UsageMetrics{InputTokens: 800, CacheReadTokens: 14000, OutputTokens: 200, TotalTokens: 15000},
		domain.UsageMetrics{InputTokens: 3300, CacheReadTokens: 36500, OutputTokens: 900, TotalTokens: 40700},
	)
	// Exact duplicate notification must be ignored
	st2.RecordExactUsageSample(t0.Add(5250*time.Millisecond),
		domain.UsageMetrics{InputTokens: 800, CacheReadTokens: 14000, OutputTokens: 200, TotalTokens: 15000},
		domain.UsageMetrics{InputTokens: 3300, CacheReadTokens: 36500, OutputTokens: 900, TotalTokens: 40700},
	)
	// Step 2 of Turn 2
	st2.RecordExactUsageSample(t0.Add(5600*time.Millisecond),
		domain.UsageMetrics{InputTokens: 300, CacheReadTokens: 15000, CacheWriteTokens: 100, OutputTokens: 150, TotalTokens: 15550},
		domain.UsageMetrics{InputTokens: 3600, CacheReadTokens: 51500, CacheWriteTokens: 100, OutputTokens: 1050, TotalTokens: 56250},
	)
	m2 := st2.Snapshot(t0.Add(5600 * time.Millisecond))
	if m2.TotalTokens != 30550 || m2.InputTokens != 1100 || m2.CacheReadTokens != 29000 || m2.CacheWriteTokens != 100 || m2.OutputTokens != 350 {
		t.Fatalf("Turn 2 double-counted Turn 1 or duplicate event: %+v", m2)
	}
	if m1.TotalTokens+m2.TotalTokens != 56250 {
		t.Fatalf("sum of turns (%d) must equal Codex thread total (56250)", m1.TotalTokens+m2.TotalTokens)
	}
}

func TestSpeedTrackerStreamUsageFinalOverwrite(t *testing.T) {
	t0 := time.Date(2026, 11, 21, 5, 0, 0, 0, time.UTC)
	st := NewSpeedTracker(t0, "")
	// Streaming intermediate step usage
	st.RecordStreamUsage(t0.Add(100*time.Millisecond), domain.UsageMetrics{
		InputTokens: 500, CacheReadTokens: 10000, CacheWriteTokens: 2000, OutputTokens: 80, TotalTokens: 12580,
	}, false)
	// Final authoritative result usage across multi-step turn
	st.RecordStreamUsage(t0.Add(500*time.Millisecond), domain.UsageMetrics{
		InputTokens: 900, CacheReadTokens: 28000, CacheWriteTokens: 2000, OutputTokens: 420, TotalTokens: 31320,
	}, true)
	m := st.Snapshot(t0.Add(500 * time.Millisecond))
	if m.TotalTokens != 31320 || m.InputTokens != 900 || m.CacheReadTokens != 28000 || m.CacheWriteTokens != 2000 || m.OutputTokens != 420 {
		t.Fatalf("unexpected final stream usage: %+v", m)
	}
	if hit, ok := m.CacheHitRate(); !ok || math.Abs(hit-90.61) > 0.1 {
		t.Fatalf("unexpected cache hit rate: %.2f%% ok=%v", hit, ok)
	}
}

func TestSpeedTrackerBufferedStallBurstDoesNotSpikeTPS(t *testing.T) {
	t0 := time.Date(2026, 11, 25, 10, 0, 0, 0, time.UTC)
	st := NewSpeedTracker(t0, "")

	// Stream steadily at ~80 tok/s for 1 second (10 chunks x 8 tokens every 100ms).
	chunk8 := "abcdefgh12345678abcdefgh12345678" // 32 ASCII chars = 8 est tokens
	for i := 0; i < 10; i++ {
		st.RecordDelta(t0.Add(time.Duration(i)*100*time.Millisecond), chunk8)
	}
	base := st.Snapshot(t0.Add(900 * time.Millisecond))
	if base.TokensPerSec < 50 || base.TokensPerSec > 130 {
		t.Fatalf("expected steady baseline ~80 tok/s, got %.1f (%+v)", base.TokensPerSec, base)
	}

	// Simulate a 2.5-second OS/pipe stall in background where 200 tokens buffered and then
	// drained all at once across 25 SSE chunks in 5ms.
	burstStart := t0.Add(3400 * time.Millisecond)
	for i := 0; i < 25; i++ {
		st.RecordDelta(burstStart.Add(time.Duration(i)*200*time.Microsecond), chunk8)
	}
	after := st.Snapshot(burstStart.Add(5 * time.Millisecond))
	if after.TokensPerSec > 180 {
		t.Fatalf("buffered stall burst spiked tok/s to %.1f (expected realistic ~80 tok/s): %+v", after.TokensPerSec, after)
	}
	if after.TokensPerSec < 45 {
		t.Fatalf("buffered stall burst collapsed tok/s to %.1f: %+v", after.TokensPerSec, after)
	}
	if after.DurationMs < 3000 {
		t.Fatalf("expected activeGen to include 2.5s buffered stall, got DurationMs=%d", after.DurationMs)
	}

	// Also verify a >3s stall where all earlier window samples have been pruned out
	// still measures throughput over the real stall span rather than 150ms floor.
	burst2 := burstStart.Add(3600 * time.Millisecond)
	for i := 0; i < 36; i++ {
		st.RecordDelta(burst2.Add(time.Duration(i)*150*time.Microsecond), chunk8)
	}
	after2 := st.Snapshot(burst2.Add(6 * time.Millisecond))
	if after2.TokensPerSec > 180 {
		t.Fatalf("3.6s pruned stall burst spiked tok/s to %.1f (expected ~80 tok/s): %+v", after2.TokensPerSec, after2)
	}
	if after2.DurationMs < 6500 {
		t.Fatalf("expected activeGen to include both stalls (>=6500ms), got DurationMs=%d", after2.DurationMs)
	}
}

func TestSpeedTrackerMultiStepHiddenReasoningCreditsEachStep(t *testing.T) {
	t0 := time.Date(2026, 11, 25, 10, 5, 0, 0, time.UTC)
	st := NewSpeedTracker(t0, "")

	// Step 1: 3s hidden reasoning -> 300 output tokens (~100 tok/s)
	st.RecordExactUsageSample(t0.Add(3*time.Second),
		domain.UsageMetrics{InputTokens: 1000, OutputTokens: 300, TotalTokens: 1300},
		domain.UsageMetrics{InputTokens: 1000, OutputTokens: 300, TotalTokens: 1300},
	)
	// Step 2: 4s hidden reasoning -> 400 output tokens (~100 tok/s; total activeGen must be 7s, not 4s!)
	st.RecordExactUsageSample(t0.Add(7*time.Second),
		domain.UsageMetrics{InputTokens: 1300, OutputTokens: 400, TotalTokens: 1700},
		domain.UsageMetrics{InputTokens: 2300, OutputTokens: 700, TotalTokens: 3000},
	)
	m := st.Snapshot(t0.Add(7 * time.Second))
	if m.DurationMs < 6900 || m.DurationMs > 7100 {
		t.Fatalf("expected cumulative multi-step DurationMs ~7000ms, got %d (%+v)", m.DurationMs, m)
	}
	if m.TokensPerSec < 85 || m.TokensPerSec > 115 {
		t.Fatalf("expected steady ~100 tok/s across multi-step reasoning, got %.1f (%+v)", m.TokensPerSec, m)
	}

	// Verify RecordStreamUsage also credits wall duration across steps without exploding.
	ss := NewSpeedTracker(t0, "")
	ss.RecordStreamUsage(t0.Add(2*time.Second), domain.UsageMetrics{OutputTokens: 200, TotalTokens: 1200}, false)
	ss.RecordStreamUsage(t0.Add(5*time.Second), domain.UsageMetrics{OutputTokens: 500, TotalTokens: 2500}, true)
	sm := ss.Snapshot(t0.Add(5 * time.Second))
	if sm.DurationMs < 4900 || sm.DurationMs > 5100 {
		t.Fatalf("expected stream usage DurationMs ~5000ms, got %d (%+v)", sm.DurationMs, sm)
	}
	if sm.TokensPerSec < 85 || sm.TokensPerSec > 115 {
		t.Fatalf("expected stream usage ~100 tok/s, got %.1f (%+v)", sm.TokensPerSec, sm)
	}
}

func TestSpeedTrackerGenuineFastModelNotThrottled(t *testing.T) {
	t0 := time.Date(2026, 11, 25, 10, 10, 0, 0, time.UTC)
	st := NewSpeedTracker(t0, "ultrafast")

	// Genuine 600 tok/s stream: 12 tokens every 20ms for 1 second (no prior multi-second stall).
	chunk12 := strings.Repeat("abcd", 12) // 48 ASCII chars = 12 est tokens
	for i := 0; i < 50; i++ {
		st.RecordDelta(t0.Add(time.Duration(i)*20*time.Millisecond), chunk12)
	}
	m := st.Snapshot(t0.Add(980 * time.Millisecond))
	if m.TokensPerSec < 450 {
		t.Fatalf("genuine fast stream should not be throttled, got %.1f tok/s (%+v)", m.TokensPerSec, m)
	}
}
