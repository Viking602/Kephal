package domain

import (
	"math"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"
)

// UsageMetrics stores token usage and generation speed telemetry for a turn.
// Serialized as compact JSON inside timeline Entry{Kind:"usage"}.Text while
// remaining backwards-compatible with legacy plain-integer token strings.
type UsageMetrics struct {
	TotalTokens      int64   `json:"total_tokens,omitempty"`
	OutputTokens     int64   `json:"output_tokens,omitempty"`
	InputTokens      int64   `json:"input_tokens,omitempty"`       // Uncached (fresh) input tokens
	CacheReadTokens  int64   `json:"cache_read_tokens,omitempty"`  // Prompt cache read (hit) tokens
	CacheWriteTokens int64   `json:"cache_write_tokens,omitempty"` // Prompt cache creation (write) tokens
	CacheKnown       bool    `json:"cache_known,omitempty"`        // True when provider explicitly reported cache accounting (even if 0%)
	ContextTokens    int64   `json:"context_tokens,omitempty"`     // Latest single-request active context occupancy
	ContextWindow    int64   `json:"context_window,omitempty"`     // Model's maximum context window capacity (tokens)
	TokensPerSec     float64 `json:"tok_per_sec,omitempty"`
	DurationMs       int64   `json:"duration_ms,omitempty"`
	ServiceTier      string  `json:"service_tier,omitempty"`
	Estimated        bool    `json:"estimated,omitempty"`
}

// InferModelContextWindow returns the known context window capacity (in tokens) for a
// runtime+model pair when the provider CLI has not yet emitted an explicit window size.
func InferModelContextWindow(runtimeID, model string) int64 {
	m := strings.ToLower(strings.TrimSpace(model))
	rt := strings.ToLower(strings.TrimSpace(runtimeID))
	if strings.Contains(m, "[1m]") || strings.HasSuffix(m, "-1m") || strings.Contains(m, "1m-context") {
		return 1_000_000
	}
	switch {
	case strings.Contains(m, "gemini"), strings.Contains(m, "orchestrator"):
		return 1_000_000
	case strings.Contains(m, "claude"), m == "opus", m == "sonnet", m == "haiku", m == "fable":
		return 200_000
	case strings.Contains(m, "gpt-6"), strings.Contains(m, "gpt-5.4"), strings.Contains(m, "gpt-5.3"):
		return 400_000
	case strings.Contains(m, "gpt-5"), strings.Contains(m, "codex"):
		return 272_000
	case strings.HasPrefix(m, "o1"), strings.HasPrefix(m, "o3"), strings.HasPrefix(m, "o4"):
		return 200_000
	case strings.Contains(m, "deepseek"), strings.Contains(m, "qwen"), strings.Contains(m, "kimi"), strings.Contains(m, "glm"), strings.Contains(m, "minimax"):
		return 128_000
	}
	switch rt {
	case "agy":
		return 1_000_000
	case "claude":
		return 200_000
	case "codex":
		return 272_000
	case "pi":
		return 200_000
	case "dim":
		return 200_000
	default:
		return 200_000
	}
}

// ContextUsage computes active context occupancy, capacity limit, and fill percentage (0..100).
func (m UsageMetrics) ContextUsage(fallbackWindow int64) (used, limit int64, pct float64, ok bool) {
	limit = m.ContextWindow
	if limit <= 0 {
		limit = fallbackWindow
	}
	used = m.ContextTokens
	if used <= 0 || limit <= 0 {
		return used, limit, 0, false
	}
	pct = (float64(used) / float64(limit)) * 100
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	return used, limit, pct, true
}

// CacheHitRate returns the prompt-cache hit percentage (0..100) for the given token counts.
// The denominator is total prompt input: uncachedInput + cacheRead + cacheWrite.
// Returns ok=false when no cache telemetry (read or write) was recorded or denominator <= 0.
func CacheHitRate(inputTokens, cacheReadTokens, cacheWriteTokens int64) (float64, bool) {
	return CacheHitRateKnown(inputTokens, cacheReadTokens, cacheWriteTokens, false)
}

// CacheHitRateKnown computes prompt-cache hit percentage (0..100). When known is true,
// an explicit cold-cache turn (0 read, 0 write, input > 0) returns (0, true) instead of (0, false).
func CacheHitRateKnown(inputTokens, cacheReadTokens, cacheWriteTokens int64, known bool) (float64, bool) {
	if !known && cacheReadTokens <= 0 && cacheWriteTokens <= 0 {
		return 0, false
	}
	denom := inputTokens + cacheReadTokens + cacheWriteTokens
	if denom <= 0 {
		return 0, false
	}
	pct := (float64(cacheReadTokens) / float64(denom)) * 100
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	return pct, true
}

// HasCache reports whether prompt-cache telemetry was recorded (including explicit 0% cold-cache reports).
func (m UsageMetrics) HasCache() bool {
	return m.CacheKnown || m.CacheReadTokens > 0 || m.CacheWriteTokens > 0
}

// CacheHitRate returns the prompt-cache hit percentage (0..100) for this usage record.
func (m UsageMetrics) CacheHitRate() (float64, bool) {
	return CacheHitRateKnown(m.InputTokens, m.CacheReadTokens, m.CacheWriteTokens, m.CacheKnown)
}

// MarshalUsage encodes UsageMetrics into a compact JSON string for timeline persistence.
func MarshalUsage(m UsageMetrics) string {
	if m.TokensPerSec > 0 {
		m.TokensPerSec = math.Round(m.TokensPerSec*10) / 10
	}
	b, err := json.Marshal(m)
	if err != nil {
		if m.TotalTokens > 0 {
			return strconv.FormatInt(m.TotalTokens, 10)
		}
		return ""
	}
	return string(b)
}

// ParseUsage decodes either a structured JSON UsageMetrics string or a legacy integer token count.
func ParseUsage(raw string) (UsageMetrics, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return UsageMetrics{}, false
	}
	if strings.HasPrefix(s, "{") {
		var m UsageMetrics
		if err := json.Unmarshal([]byte(s), &m); err == nil {
			if m.TotalTokens > 0 || m.OutputTokens > 0 || m.InputTokens > 0 || m.CacheReadTokens > 0 || m.CacheWriteTokens > 0 || m.ContextTokens > 0 || m.ContextWindow > 0 || m.TokensPerSec > 0 {
				return m, true
			}
		}
	}
	if n, err := strconv.ParseInt(s, 10, 64); err == nil && n > 0 {
		return UsageMetrics{TotalTokens: n}, true
	}
	return UsageMetrics{}, false
}

// EstimateTokens provides a fast, rune-aware token count estimate for live streaming speed
// before the provider reports final exact usage (ASCII ~4 chars/token, non-ASCII/CJK ~1.5 runes/token).
func EstimateTokens(text string) int64 {
	if text == "" {
		return 0
	}
	var ascii, nonASCII float64
	for i := 0; i < len(text); {
		b := text[i]
		if b < utf8.RuneSelf {
			ascii++
			i++
			continue
		}
		_, size := utf8.DecodeRuneInString(text[i:])
		nonASCII++
		i += size
	}
	est := ascii/4.0 + nonASCII/1.5
	if est < 1 {
		return 1
	}
	return int64(math.Round(est))
}

// UsageDayBucket aggregates local-day turns and token consumption for the usage trend chart.
type UsageDayBucket struct {
	Date             string `json:"date"` // YYYY-MM-DD in local time
	Turns            int    `json:"turns"`
	TotalTokens      int64  `json:"total_tokens"`
	InputTokens      int64  `json:"input_tokens"`
	OutputTokens     int64  `json:"output_tokens"`
	CacheReadTokens  int64  `json:"cache_read_tokens,omitempty"`
	CacheWriteTokens int64  `json:"cache_write_tokens,omitempty"`
}

// RuntimeUsageStat summarizes sessions, turns, token volume, and throughput for one agent runtime.
type RuntimeUsageStat struct {
	Runtime          string  `json:"runtime"`
	Threads          int     `json:"threads"`
	Turns            int     `json:"turns"`
	TotalTokens      int64   `json:"total_tokens"`
	InputTokens      int64   `json:"input_tokens"`
	OutputTokens     int64   `json:"output_tokens"`
	CacheReadTokens  int64   `json:"cache_read_tokens,omitempty"`
	CacheWriteTokens int64   `json:"cache_write_tokens,omitempty"`
	AvgTokPerSec     float64 `json:"avg_tok_per_sec,omitempty"`
}

// ModelUsageStat summarizes turns, token volume, and throughput for one runtime+model pair.
type ModelUsageStat struct {
	Runtime          string  `json:"runtime"`
	Model            string  `json:"model"`
	Turns            int     `json:"turns"`
	TotalTokens      int64   `json:"total_tokens"`
	InputTokens      int64   `json:"input_tokens,omitempty"`
	CacheReadTokens  int64   `json:"cache_read_tokens,omitempty"`
	CacheWriteTokens int64   `json:"cache_write_tokens,omitempty"`
	AvgTokPerSec     float64 `json:"avg_tok_per_sec,omitempty"`
}

// ProjectUsageStat summarizes sessions, turns, and token volume for one project.
type ProjectUsageStat struct {
	ProjectID   string `json:"project_id"`
	Threads     int    `json:"threads"`
	Turns       int    `json:"turns"`
	TotalTokens int64  `json:"total_tokens"`
}

// UsageStats holds machine-wide local usage telemetry aggregated across all stored projects,
// conversations, runs, and timeline usage entries.
type UsageStats struct {
	Projects         int                `json:"projects"`
	Threads          int                `json:"threads"`
	CompletedRuns    int                `json:"completed_runs"`
	ActiveRuns       int                `json:"active_runs"`
	FailedRuns       int                `json:"failed_runs"`
	TotalTokens      int64              `json:"total_tokens"`
	InputTokens      int64              `json:"input_tokens"`
	OutputTokens     int64              `json:"output_tokens"`
	CacheReadTokens  int64              `json:"cache_read_tokens,omitempty"`
	CacheWriteTokens int64              `json:"cache_write_tokens,omitempty"`
	AvgTokPerSec     float64            `json:"avg_tok_per_sec,omitempty"`
	TotalDuration    int64              `json:"total_duration_ms,omitempty"`
	Daily            []UsageDayBucket   `json:"daily,omitempty"`
	HourlyTurns      []int              `json:"hourly_turns,omitempty"`  // 24 local hours (0..23)
	WeekdayTurns     []int              `json:"weekday_turns,omitempty"` // 7 local weekdays (0=Mon..6=Sun)
	ByRuntime        []RuntimeUsageStat `json:"by_runtime,omitempty"`
	ByModel          []ModelUsageStat   `json:"by_model,omitempty"`
	ByProject        []ProjectUsageStat `json:"by_project,omitempty"`
}
