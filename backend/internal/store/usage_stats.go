package store

import (
	"context"
	"database/sql"
	"math"
	"sort"
	"strings"
	"time"

	"kephal/internal/domain"
)

const usageTrendDays = 30

// UsageStats computes machine-wide local usage telemetry across all projects,
// conversations, runs, and recorded timeline usage entries in a single read-only transaction.
func (s *Store) UsageStats(ctx context.Context, now time.Time) (domain.UsageStats, error) {
	if now.IsZero() {
		now = time.Now()
	}
	localNow := now.Local()
	today := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, localNow.Location())
	startDay := today.AddDate(0, 0, -(usageTrendDays - 1))

	var out domain.UsageStats
	out.Daily = make([]domain.UsageDayBucket, usageTrendDays)
	out.HourlyTurns = make([]int, 24)
	out.WeekdayTurns = make([]int, 7)
	dayIndex := make(map[string]int, usageTrendDays)
	for i := 0; i < usageTrendDays; i++ {
		d := startDay.AddDate(0, 0, i).Format("2006-01-02")
		out.Daily[i] = domain.UsageDayBucket{Date: d}
		dayIndex[d] = i
	}

	tx, err := s.rdb.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return out, err
	}
	defer tx.Rollback()

	if err := tx.QueryRowContext(ctx, "SELECT COUNT(*) FROM projects").Scan(&out.Projects); err != nil {
		return out, err
	}

	threads, err := many[domain.Thread](tx, "SELECT json_remove(CAST(data AS TEXT),'$.Draft') FROM threads")
	if err != nil {
		return out, err
	}
	out.Threads = len(threads)

	type threadMeta struct {
		runtime   string
		model     string
		projectID string
	}
	threadMap := make(map[string]threadMeta, len(threads))

	type rtAccum struct {
		stat       domain.RuntimeUsageStat
		speedSum   float64
		speedCount int
		durMs      int64
	}
	registered := domain.RegisteredRuntimes()
	rtMap := make(map[string]*rtAccum, len(registered))
	for _, desc := range registered {
		rtMap[desc.ID] = &rtAccum{stat: domain.RuntimeUsageStat{Runtime: desc.ID}}
	}
	ensureRT := func(rt string) *rtAccum {
		key := strings.ToLower(strings.TrimSpace(rt))
		if key == "" {
			key = "unknown"
		}
		if a, ok := rtMap[key]; ok {
			return a
		}
		a := &rtAccum{stat: domain.RuntimeUsageStat{Runtime: key}}
		rtMap[key] = a
		return a
	}

	projMap := make(map[string]*domain.ProjectUsageStat)
	ensureProj := func(pid string) *domain.ProjectUsageStat {
		if pid == "" {
			return nil
		}
		if p, ok := projMap[pid]; ok {
			return p
		}
		p := &domain.ProjectUsageStat{ProjectID: pid}
		projMap[pid] = p
		return p
	}

	for _, th := range threads {
		rt := strings.ToLower(strings.TrimSpace(th.Runtime))
		threadMap[th.ID] = threadMeta{
			runtime:   rt,
			model:     strings.TrimSpace(th.Model),
			projectID: th.ProjectID,
		}
		ensureRT(rt).stat.Threads++
		if ps := ensureProj(th.ProjectID); ps != nil {
			ps.Threads++
		}
	}

	runs, err := many[domain.Run](tx, "SELECT json_remove(CAST(data AS TEXT),'$.Input') FROM runs")
	if err != nil {
		return out, err
	}
	backfillRunTimings(tx, runs)

	type runMeta struct {
		threadID string
		dayKey   string
		durMs    int64
	}
	runMap := make(map[string]runMeta, len(runs))

	type modelAccum struct {
		stat       domain.ModelUsageStat
		speedSum   float64
		speedCount int
		durMs      int64
		outTokens  int64
	}
	modelMap := make(map[string]*modelAccum)
	ensureModel := func(rt, model string) *modelAccum {
		if strings.TrimSpace(model) == "" {
			return nil
		}
		key := rt + "\x00" + strings.ToLower(strings.TrimSpace(model))
		if m, ok := modelMap[key]; ok {
			return m
		}
		m := &modelAccum{stat: domain.ModelUsageStat{Runtime: rt, Model: strings.TrimSpace(model)}}
		modelMap[key] = m
		return m
	}

	for _, r := range runs {
		ts := r.CreatedAt
		if ts.IsZero() {
			ts = r.StartedAt
		}
		if ts.IsZero() {
			ts = r.FinishedAt
		}
		dayKey := ""
		if !ts.IsZero() {
			dayKey = ts.Local().Format("2006-01-02")
		}
		var durMs int64
		if !r.StartedAt.IsZero() && !r.FinishedAt.IsZero() && r.FinishedAt.After(r.StartedAt) {
			durMs = r.FinishedAt.Sub(r.StartedAt).Milliseconds()
		}
		runMap[r.ID] = runMeta{threadID: r.ThreadID, dayKey: dayKey, durMs: durMs}

		switch r.State {
		case domain.Completed:
			out.CompletedRuns++
		case domain.Running, domain.Dispatching, domain.Cancelling:
			out.ActiveRuns++
		case domain.Failed, domain.Interrupted:
			out.FailedRuns++
		}
		if durMs > 0 {
			out.TotalDuration += durMs
		}

		// Count executed turns (completed / running / failed / interrupted, skip cancelled/queued).
		if r.State != domain.Queued && r.State != domain.Cancelled {
			if idx, ok := dayIndex[dayKey]; ok {
				out.Daily[idx].Turns++
			}
			if !ts.IsZero() {
				lt := ts.Local()
				out.HourlyTurns[lt.Hour()]++
				wd := (int(lt.Weekday()) + 6) % 7 // 0=Mon .. 6=Sun
				out.WeekdayTurns[wd]++
			}
			if tm, ok := threadMap[r.ThreadID]; ok {
				ra := ensureRT(tm.runtime)
				ra.stat.Turns++
				if durMs > 0 {
					ra.durMs += durMs
				}
				if ps := ensureProj(tm.projectID); ps != nil {
					ps.Turns++
				}
				if ma := ensureModel(tm.runtime, tm.model); ma != nil {
					ma.stat.Turns++
					if durMs > 0 {
						ma.durMs += durMs
					}
				}
			}
		}
	}

	// Read materialized per-run usage telemetry from run_usage (index scan, <1ms,
	// survives run chunking and thread archiving).
	rows, err := tx.QueryContext(ctx, `SELECT run_id, thread_id, total_tokens, input_tokens, output_tokens,
		cache_read_tokens, cache_write_tokens, duration_ms, tokens_per_sec FROM run_usage`)
	if err != nil {
		return out, err
	}
	defer rows.Close()

	type usageRec struct {
		threadID string
		runID    string
		metrics  domain.UsageMetrics
	}
	latestByRun := make(map[string]usageRec)
	var orphanUsages []usageRec
	for rows.Next() {
		var rec usageRec
		if err := rows.Scan(
			&rec.runID,
			&rec.threadID,
			&rec.metrics.TotalTokens,
			&rec.metrics.InputTokens,
			&rec.metrics.OutputTokens,
			&rec.metrics.CacheReadTokens,
			&rec.metrics.CacheWriteTokens,
			&rec.metrics.DurationMs,
			&rec.metrics.TokensPerSec,
		); err != nil {
			return out, err
		}
		if rec.runID != "" {
			latestByRun[rec.runID] = rec
		} else {
			orphanUsages = append(orphanUsages, rec)
		}
	}
	if err := rows.Err(); err != nil {
		return out, err
	}

	var (
		globalSpeedSum   float64
		globalSpeedCount int
		usageDurMs       int64
	)
	applyUsage := func(rec usageRec) {
		m := rec.metrics
		total := m.TotalTokens
		if total == 0 && (m.InputTokens > 0 || m.CacheReadTokens > 0 || m.CacheWriteTokens > 0 || m.OutputTokens > 0) {
			total = m.InputTokens + m.CacheReadTokens + m.CacheWriteTokens + m.OutputTokens
		}
		out.TotalTokens += total
		out.InputTokens += m.InputTokens
		out.OutputTokens += m.OutputTokens
		out.CacheReadTokens += m.CacheReadTokens
		out.CacheWriteTokens += m.CacheWriteTokens
		if m.DurationMs > 0 {
			usageDurMs += m.DurationMs
		}
		if m.TokensPerSec > 0 {
			globalSpeedSum += m.TokensPerSec
			globalSpeedCount++
		}

		tid := rec.threadID
		dayKey := ""
		if rec.runID != "" {
			if rm, ok := runMap[rec.runID]; ok {
				if tid == "" {
					tid = rm.threadID
				}
				dayKey = rm.dayKey
			}
		}
		if idx, ok := dayIndex[dayKey]; ok {
			out.Daily[idx].TotalTokens += total
			out.Daily[idx].InputTokens += m.InputTokens
			out.Daily[idx].OutputTokens += m.OutputTokens
			out.Daily[idx].CacheReadTokens += m.CacheReadTokens
			out.Daily[idx].CacheWriteTokens += m.CacheWriteTokens
		}
		if tm, ok := threadMap[tid]; ok {
			ra := ensureRT(tm.runtime)
			ra.stat.TotalTokens += total
			ra.stat.InputTokens += m.InputTokens
			ra.stat.OutputTokens += m.OutputTokens
			ra.stat.CacheReadTokens += m.CacheReadTokens
			ra.stat.CacheWriteTokens += m.CacheWriteTokens
			if m.TokensPerSec > 0 {
				ra.speedSum += m.TokensPerSec
				ra.speedCount++
			}
			if ps := ensureProj(tm.projectID); ps != nil {
				ps.TotalTokens += total
			}
			if ma := ensureModel(tm.runtime, tm.model); ma != nil {
				ma.stat.TotalTokens += total
				ma.stat.InputTokens += m.InputTokens
				ma.stat.CacheReadTokens += m.CacheReadTokens
				ma.stat.CacheWriteTokens += m.CacheWriteTokens
				ma.outTokens += m.OutputTokens
				if m.TokensPerSec > 0 {
					ma.speedSum += m.TokensPerSec
					ma.speedCount++
				}
			}
		}
	}

	for _, rec := range latestByRun {
		applyUsage(rec)
	}
	for _, rec := range orphanUsages {
		applyUsage(rec)
	}

	if usageDurMs > out.TotalDuration {
		out.TotalDuration = usageDurMs
	}
	if globalSpeedCount > 0 {
		out.AvgTokPerSec = math.Round((globalSpeedSum/float64(globalSpeedCount))*10) / 10
	} else if out.OutputTokens > 0 && out.TotalDuration >= 500 {
		out.AvgTokPerSec = math.Round((float64(out.OutputTokens)/(float64(out.TotalDuration)/1000.0))*10) / 10
	}

	// Emit known runtimes in canonical order first, then any custom runtime.
	seenRT := make(map[string]bool, len(rtMap))
	finalizeRT := func(a *rtAccum) domain.RuntimeUsageStat {
		st := a.stat
		if a.speedCount > 0 {
			st.AvgTokPerSec = math.Round((a.speedSum/float64(a.speedCount))*10) / 10
		} else if st.OutputTokens > 0 && a.durMs >= 500 {
			st.AvgTokPerSec = math.Round((float64(st.OutputTokens)/(float64(a.durMs)/1000.0))*10) / 10
		}
		return st
	}
	for _, desc := range registered {
		if a, ok := rtMap[desc.ID]; ok {
			out.ByRuntime = append(out.ByRuntime, finalizeRT(a))
			seenRT[desc.ID] = true
		}
	}
	for rt, a := range rtMap {
		if !seenRT[rt] && (a.stat.Threads > 0 || a.stat.Turns > 0 || a.stat.TotalTokens > 0) {
			out.ByRuntime = append(out.ByRuntime, finalizeRT(a))
		}
	}

	for _, ma := range modelMap {
		st := ma.stat
		if ma.speedCount > 0 {
			st.AvgTokPerSec = math.Round((ma.speedSum/float64(ma.speedCount))*10) / 10
		} else if ma.outTokens > 0 && ma.durMs >= 500 {
			st.AvgTokPerSec = math.Round((float64(ma.outTokens)/(float64(ma.durMs)/1000.0))*10) / 10
		}
		if st.Turns > 0 || st.TotalTokens > 0 {
			out.ByModel = append(out.ByModel, st)
		}
	}
	sort.Slice(out.ByModel, func(i, j int) bool {
		if out.ByModel[i].TotalTokens != out.ByModel[j].TotalTokens {
			return out.ByModel[i].TotalTokens > out.ByModel[j].TotalTokens
		}
		if out.ByModel[i].Turns != out.ByModel[j].Turns {
			return out.ByModel[i].Turns > out.ByModel[j].Turns
		}
		return out.ByModel[i].Model < out.ByModel[j].Model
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
		if out.ByProject[i].Threads != out.ByProject[j].Threads {
			return out.ByProject[i].Threads > out.ByProject[j].Threads
		}
		return out.ByProject[i].ProjectID < out.ByProject[j].ProjectID
	})

	return out, nil
}
