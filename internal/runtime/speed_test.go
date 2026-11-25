package runtime

import (
	"math"
	"testing"
	"time"

	"vortex/internal/domain"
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
