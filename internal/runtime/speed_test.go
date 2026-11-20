package runtime

import (
	"testing"
	"time"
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
