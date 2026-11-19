package domain

import (
	"encoding/json"
	"math"
	"strconv"
	"strings"
	"unicode/utf8"
)

// UsageMetrics stores token usage and generation speed telemetry for a turn.
// Serialized as compact JSON inside timeline Entry{Kind:"usage"}.Text while
// remaining backwards-compatible with legacy plain-integer token strings.
type UsageMetrics struct {
	TotalTokens  int64   `json:"total_tokens,omitempty"`
	OutputTokens int64   `json:"output_tokens,omitempty"`
	InputTokens  int64   `json:"input_tokens,omitempty"`
	TokensPerSec float64 `json:"tok_per_sec,omitempty"`
	DurationMs   int64   `json:"duration_ms,omitempty"`
	ServiceTier  string  `json:"service_tier,omitempty"`
	Estimated    bool    `json:"estimated,omitempty"`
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
			if m.TotalTokens > 0 || m.OutputTokens > 0 || m.TokensPerSec > 0 {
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
