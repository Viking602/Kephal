package app

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"vortex/internal/domain"
	"vortex/internal/platform"
	agent "vortex/internal/runtime"
)

const (
	probeCacheFileName = "probe_cache.json"
	probeCacheVersion  = 4
	probeFreshTTL      = 90 * time.Second
	probeEmptyTTL      = 3 * time.Second
	probeDiskMaxAge    = 7 * 24 * time.Hour
	codexQuotaStaleTTL = 15 * time.Minute
)

type persistedProbeEntry struct {
	Info       agent.Info `json:"info"`
	ConfigHash string     `json:"configHash"`
	UpdatedAt  time.Time  `json:"updatedAt"`
}

type persistedProbeCache struct {
	Version int                            `json:"version"`
	Entries map[string]persistedProbeEntry `json:"entries"`
}

func codexQuotaIncomplete(info agent.Info) bool {
	if info.Quota != nil && info.Quota.Note != "" {
		return true
	}
	if info.Available && info.Account == nil {
		return true
	}
	expectsQuota := info.Account == nil || (info.Account.LoggedIn && info.Account.AuthMethod == "chatgpt")
	return info.Available && expectsQuota && (info.Quota == nil || len(info.Quota.Buckets) == 0)
}

func runtimeQuotaIncomplete(rt string, info agent.Info) bool {
	switch rt {
	case "codex":
		return codexQuotaIncomplete(info)
	case "agy":
		if !info.Available {
			return false
		}
		if info.Quota != nil && info.Quota.Note != "" {
			return true
		}
		return info.Account != nil && !hasQuotaData(info.Quota)
	default:
		return false
	}
}

func hasQuotaData(q *agent.QuotaInfo) bool {
	return q != nil && (len(q.Buckets) > 0 || q.Credits != "" || q.Unlimited || q.ResetCredits > 0)
}

func cachedCodexInfo(info agent.Info, now time.Time) agent.Info {
	if q := info.Quota; q != nil {
		if q.Note != "" {
			info.Diagnostic = strings.TrimSuffix(info.Diagnostic, " "+q.Note+".")
		}
		if !hasQuotaData(q) || (q.Note != "" && !recentQuota(q, now)) {
			info.Quota = nil
		}
	}
	return info
}

func recentQuota(q *agent.QuotaInfo, now time.Time) bool {
	if q == nil || len(q.Buckets) == 0 || q.UpdatedAt <= 0 || now.Sub(time.Unix(q.UpdatedAt, 0)) >= codexQuotaStaleTTL {
		return false
	}
	for _, bucket := range q.Buckets {
		if bucket.ResetsAt > 0 && bucket.ResetsAt <= now.Unix() {
			return false
		}
	}
	return true
}

func sameQuotaAccount(rt string, cur, prev *agent.AccountInfo) bool {
	if cur == nil || prev == nil || !cur.LoggedIn || !prev.LoggedIn {
		return false
	}
	if rt == "codex" {
		return cur.Email != "" && *cur == *prev
	}
	return cur.Email != "" && strings.EqualFold(cur.Email, prev.Email)
}

func retainCodexQuota(info *agent.Info, previous agent.Info, now time.Time) {
	retainRuntimeQuota("codex", info, previous, now)
}

func retainRuntimeQuota(rt string, info *agent.Info, previous agent.Info, now time.Time) {
	if rt == "codex" && info.Available && previous.Available && info.Account == nil && previous.Account != nil && previous.Account.LoggedIn {
		accCopy := *previous.Account
		info.Account = &accCopy
	}
	live := info.Quota
	if !info.Available || !previous.Available || (live != nil && len(live.Buckets) > 0) ||
		!sameQuotaAccount(rt, info.Account, previous.Account) || !recentQuota(previous.Quota, now) {
		return
	}
	lastKnown := *previous.Quota
	if hasQuotaData(live) {
		lastKnown = *live
		lastKnown.Buckets = previous.Quota.Buckets
		lastKnown.UpdatedAt = previous.Quota.UpdatedAt
	}
	lastKnown.Note = "No live quota reported yet."
	if live != nil && live.Note != "" {
		lastKnown.Note = live.Note
	}
	info.Quota = &lastKnown
}

func probeConfigHash(rt string, cfg domain.RuntimeConfig) string {
	h := sha256.New()
	write := func(k, v string) {
		_, _ = h.Write([]byte(k))
		_, _ = h.Write([]byte{0})
		_, _ = h.Write([]byte(v))
		_, _ = h.Write([]byte{0})
	}
	write("rt", strings.ToLower(strings.TrimSpace(rt)))
	write("exe", strings.TrimSpace(cfg.Executable))
	write("extra", strings.TrimSpace(cfg.ExtraArgs))
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "codex":
		write("env_override", os.Getenv("VORTEX_CODEX"))
	case "claude":
		write("env_override", os.Getenv("VORTEX_CLAUDE"))
	case "agy":
		write("env_override", os.Getenv("VORTEX_AGY"))
	}
	if len(cfg.Env) > 0 {
		envs := make([]domain.EnvVar, len(cfg.Env))
		copy(envs, cfg.Env)
		sort.Slice(envs, func(i, j int) bool {
			if envs[i].Key != envs[j].Key {
				return envs[i].Key < envs[j].Key
			}
			return envs[i].Value < envs[j].Value
		})
		for _, kv := range envs {
			write("env:"+kv.Key, kv.Value)
		}
	}
	return hex.EncodeToString(h.Sum(nil)[:12])
}

func loadProbeCacheEntries(dataDir string, settings domain.RuntimeSettings) map[string]cachedProbe {
	out := make(map[string]cachedProbe, len(domain.RegisteredRuntimes()))
	if strings.TrimSpace(dataDir) == "" {
		return out
	}
	b, err := os.ReadFile(filepath.Join(dataDir, probeCacheFileName))
	if err != nil {
		return out
	}
	var disk persistedProbeCache
	if err := json.Unmarshal(b, &disk); err != nil || disk.Version != probeCacheVersion {
		return out
	}
	now := time.Now()
	for rt, entry := range disk.Entries {
		if !entry.Info.Available {
			continue
		}
		if entry.UpdatedAt.IsZero() || now.Sub(entry.UpdatedAt) > probeDiskMaxAge {
			continue
		}
		wantHash := probeConfigHash(rt, settings.ConfigFor(rt))
		if entry.ConfigHash != wantHash {
			continue
		}
		if entry.Info.Path != "" {
			entry.Info.Path = platform.CanonicalPath(entry.Info.Path)
		}
		if rt == "codex" || rt == "agy" {
			entry.Info = cachedCodexInfo(entry.Info, now)
		}
		out[rt] = cachedProbe{
			info:       entry.Info,
			configHash: entry.ConfigHash,
			updatedAt:  entry.UpdatedAt,
		}
	}
	return out
}

// LoadProbeCache reads previously discovered runtime/model catalogs from dataDir/probe_cache.json
// so the desktop UI can display real models immediately on cold start (0ms) before live CLI probes finish.
func LoadProbeCache(dataDir string, settings domain.RuntimeSettings) map[string]agent.Info {
	entries := loadProbeCacheEntries(dataDir, settings)
	if len(entries) == 0 {
		return nil
	}
	out := make(map[string]agent.Info, len(entries))
	for rt, entry := range entries {
		out[rt] = entry.info
	}
	return out
}

func saveProbeCacheEntries(dataDir string, entries map[string]cachedProbe) error {
	if strings.TrimSpace(dataDir) == "" {
		return nil
	}
	if err := os.MkdirAll(dataDir, 0700); err != nil {
		return err
	}
	disk := persistedProbeCache{
		Version: probeCacheVersion,
		Entries: make(map[string]persistedProbeEntry, len(entries)),
	}
	for rt, entry := range entries {
		if !entry.info.Available {
			continue
		}
		disk.Entries[rt] = persistedProbeEntry{
			Info:       entry.info,
			ConfigHash: entry.configHash,
			UpdatedAt:  entry.updatedAt,
		}
	}
	f, err := os.CreateTemp(dataDir, ".probe-cache-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	enc := json.NewEncoder(f)
	err = enc.Encode(disk)
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	return os.Rename(f.Name(), filepath.Join(dataDir, probeCacheFileName))
}
