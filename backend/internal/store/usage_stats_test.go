package store

import (
	"context"
	"testing"
	"time"

	"kephal/internal/domain"
)

func TestUsageStatsAggregatesAcrossAllThreadsAndRuns(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	_, err = db.Command(ctx, "setup-stats", "setup-stats", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "p-a", Name: "Alpha", Path: "/alpha"}, "/alpha"); err != nil {
			return nil, err
		}
		if _, err := c.Import(domain.Project{ID: "p-b", Name: "Beta", Path: "/beta"}, "/beta"); err != nil {
			return nil, err
		}
		if _, err := c.CreateThread(domain.Thread{ID: "t-codex", ProjectID: "p-a", Runtime: "codex", Model: "gpt-6.2-sol", Worktree: "/alpha/wt1"}); err != nil {
			return nil, err
		}
		return c.CreateThread(domain.Thread{ID: "t-agy", ProjectID: "p-b", Runtime: "agy", Model: "gemini-4-neon", Worktree: "/beta/wt1"})
	})
	must(t, err)

	// Run 1 on Codex with two usage updates (only latest per run should count)
	_, err = db.Command(ctx, "enq-1", "enq-1", func(c *Command) (any, error) {
		return c.Enqueue("t-codex", "first task", "agent", true)
	})
	must(t, err)
	r1, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Updates(ctx, r1, "codex", []Update{
		{ID: "usage", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{TotalTokens: 1000, InputTokens: 200, CacheReadTokens: 500, OutputTokens: 300, TokensPerSec: 40})},
		{ID: "usage", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{TotalTokens: 4200, InputTokens: 300, CacheReadTokens: 2700, CacheWriteTokens: 0, OutputTokens: 1200, TokensPerSec: 60, DurationMs: 20000})},
	}))
	must(t, db.Finish(ctx, r1, domain.Completed, "codex", "", nil, Followup{}))

	// Run 2 on AGY
	_, err = db.Command(ctx, "enq-2", "enq-2", func(c *Command) (any, error) {
		return c.Enqueue("t-agy", "second task", "agent", true)
	})
	must(t, err)
	r2, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Updates(ctx, r2, "agy", []Update{
		{ID: "usage", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{TotalTokens: 1800, InputTokens: 200, CacheReadTokens: 900, CacheWriteTokens: 100, OutputTokens: 600, TokensPerSec: 80, DurationMs: 7500})},
	}))
	must(t, db.Finish(ctx, r2, domain.Completed, "agy", "", nil, Followup{}))

	stats, err := db.UsageStats(ctx, time.Now())
	must(t, err)

	if stats.Projects != 2 || stats.Threads != 2 || stats.CompletedRuns != 2 || stats.ActiveRuns != 0 {
		t.Fatalf("unexpected header counts: %+v", stats)
	}
	if stats.TotalTokens != 6000 || stats.InputTokens != 500 || stats.CacheReadTokens != 3600 || stats.CacheWriteTokens != 100 || stats.OutputTokens != 1800 {
		t.Fatalf("unexpected token/cache sums (must deduplicate per run): %+v", stats)
	}
	if hit, ok := domain.CacheHitRate(stats.InputTokens, stats.CacheReadTokens, stats.CacheWriteTokens); !ok || hit < 85.7 || hit > 85.8 {
		t.Fatalf("expected ~85.7%% global cache hit rate, got %.2f%% ok=%v", hit, ok)
	}
	if stats.AvgTokPerSec != 70 {
		t.Fatalf("expected average 70 tok/s, got %.1f", stats.AvgTokPerSec)
	}
	if len(stats.Daily) != 30 {
		t.Fatalf("expected 30 daily buckets, got %d", len(stats.Daily))
	}
	if len(stats.HourlyTurns) != 24 || len(stats.WeekdayTurns) != 7 {
		t.Fatalf("expected 24 hourly and 7 weekday buckets, got hourly=%d weekday=%d", len(stats.HourlyTurns), len(stats.WeekdayTurns))
	}
	hourSum, wdSum := 0, 0
	for _, n := range stats.HourlyTurns {
		hourSum += n
	}
	for _, n := range stats.WeekdayTurns {
		wdSum += n
	}
	if hourSum != 2 || wdSum != 2 {
		t.Fatalf("expected hourly/weekday sums of 2 turns, got hourly=%d weekday=%d", hourSum, wdSum)
	}
	todayBucket := stats.Daily[len(stats.Daily)-1]
	if todayBucket.Turns != 2 || todayBucket.TotalTokens != 6000 || todayBucket.CacheReadTokens != 3600 || todayBucket.CacheWriteTokens != 100 {
		t.Fatalf("expected today bucket to have 2 turns, 6000 tokens & cache sums, got %+v", todayBucket)
	}
	if len(stats.ByModel) != 2 || stats.ByModel[0].Model != "gpt-6.2-sol" || stats.ByModel[0].TotalTokens != 4200 || stats.ByModel[0].CacheReadTokens != 2700 {
		t.Fatalf("unexpected top models order/cache: %+v", stats.ByModel)
	}
	if len(stats.ByProject) != 2 || stats.ByProject[0].ProjectID != "p-a" || stats.ByProject[0].TotalTokens != 4200 {
		t.Fatalf("unexpected project usage order: %+v", stats.ByProject)
	}
}
