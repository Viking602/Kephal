package app

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"math"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

const (
	probeCacheFileName = "probe_cache.json"
	probeCacheVersion  = 4
	probeFreshTTL      = 90 * time.Second
	agyModelFreshTTL   = 30 * time.Minute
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

func agyQuotaIncomplete(info agent.Info) bool {
	if !info.Available {
		return false
	}
	if info.Account != nil && !info.Account.LoggedIn {
		return false
	}
	if info.Quota != nil && info.Quota.Note != "" {
		return true
	}
	return info.Quota == nil || len(info.Quota.Buckets) == 0
}

func runtimeQuotaIncomplete(rt string, info agent.Info) bool {
	switch rt {
	case "codex":
		return codexQuotaIncomplete(info)
	case "agy":
		return agyQuotaIncomplete(info)
	default:
		return false
	}
}

func hasQuotaData(q *agent.QuotaInfo) bool {
	return q != nil && (len(q.Buckets) > 0 || q.Credits != "" || q.Unlimited || q.ResetCreditsKnown || q.ResetCredits > 0)
}

func cachedAGYInfo(info agent.Info, now time.Time) agent.Info {
	if q := info.Quota; q != nil {
		if !hasQuotaData(q) {
			info.Quota = nil
		} else if pruned := pruneExpiredQuota(q, now); pruned != nil {
			info.Quota = pruned
		} else {
			info.Quota = nil
		}
	}
	return info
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

func pruneExpiredQuota(q *agent.QuotaInfo, now time.Time) *agent.QuotaInfo {
	if q == nil {
		return nil
	}
	nowUnix := now.Unix()
	var active []agent.QuotaBucket
	for _, b := range q.Buckets {
		if b.ResetsAt > 0 && b.ResetsAt <= nowUnix {
			continue
		}
		active = append(active, b)
	}
	if len(active) == 0 && q.Credits == "" && !q.Unlimited && !q.ResetCreditsKnown && q.ResetCredits == 0 {
		return nil
	}
	cp := *q
	cp.Buckets = active
	return &cp
}

func quotaBucketKey(b agent.QuotaBucket) string {
	if id := strings.TrimSpace(b.ID); id != "" {
		return strings.ToLower(id)
	}
	return strings.ToLower(strings.TrimSpace(b.Group) + ":" + strings.TrimSpace(b.Label))
}

func mergeLiveQuota(existing *agent.QuotaInfo, incoming agent.QuotaInfo, now time.Time) *agent.QuotaInfo {
	nowUnix := now.Unix()
	out := &agent.QuotaInfo{UpdatedAt: nowUnix}
	byKey := make(map[string]agent.QuotaBucket)
	var order []string
	upsert := func(b agent.QuotaBucket) {
		if b.ResetsAt > 0 && b.ResetsAt <= nowUnix {
			return
		}
		k := quotaBucketKey(b)
		if prev, seen := byKey[k]; !seen {
			order = append(order, k)
		} else {
			// Preserve richer metadata from earlier probes when a live stream
			// notification only reports partial bucket fields (e.g. omitting window duration).
			if b.WindowMinutes == 0 && prev.WindowMinutes > 0 {
				b.WindowMinutes = prev.WindowMinutes
				if b.Label == "" || b.Label == "Quota" {
					b.Label = prev.Label
				}
			}
			if b.Group == "" && prev.Group != "" {
				b.Group = prev.Group
			}
			if b.ResetsAt == 0 && prev.ResetsAt > nowUnix {
				b.ResetsAt = prev.ResetsAt
			}
			if b.Description == "" && prev.Description != "" {
				b.Description = prev.Description
			}
		}
		byKey[k] = b
	}
	if existing != nil {
		out.Credits = existing.Credits
		out.Unlimited = existing.Unlimited
		out.ResetCredits = existing.ResetCredits
		out.ResetCreditsKnown = existing.ResetCreditsKnown
		out.ResetCards = existing.ResetCards
		for _, b := range existing.Buckets {
			upsert(b)
		}
	}
	if incoming.Credits != "" {
		out.Credits = incoming.Credits
	}
	if incoming.Unlimited {
		out.Unlimited = true
	}
	if incoming.ResetCreditsKnown || incoming.ResetCredits > 0 {
		out.ResetCredits = incoming.ResetCredits
		out.ResetCreditsKnown = incoming.ResetCreditsKnown
		out.ResetCards = incoming.ResetCards
	}
	for _, b := range incoming.Buckets {
		upsert(b)
	}
	buckets := make([]agent.QuotaBucket, 0, len(order))
	for _, k := range order {
		buckets = append(buckets, byKey[k])
	}
	sort.SliceStable(buckets, func(i, j int) bool {
		if buckets[i].Group != buckets[j].Group {
			return false
		}
		if buckets[i].WindowMinutes == 0 || buckets[j].WindowMinutes == 0 {
			return false
		}
		return buckets[i].WindowMinutes < buckets[j].WindowMinutes
	})
	out.Buckets = buckets
	if !hasQuotaData(out) {
		return nil
	}
	return out
}

func samePassiveQuotaAccount(cur, prev *agent.AccountInfo) bool {
	if cur == nil || !cur.LoggedIn {
		return false
	}
	if prev == nil {
		return true
	}
	if !prev.LoggedIn {
		return false
	}
	if cur.Email != "" && prev.Email != "" && !strings.EqualFold(cur.Email, prev.Email) {
		return false
	}
	return true
}

func retainPassiveClaudeQuota(info *agent.Info, previous agent.Info, now time.Time) {
	if !info.Available || (info.Quota != nil && len(info.Quota.Buckets) > 0) {
		return
	}
	if !samePassiveQuotaAccount(info.Account, previous.Account) {
		return
	}
	if kept := pruneExpiredQuota(previous.Quota, now); kept != nil {
		kept.Note = ""
		info.Quota = kept
	}
}

func sameManualAGYAccount(cur, prev *agent.AccountInfo) bool {
	if prev == nil || !prev.LoggedIn {
		return false
	}
	if cur == nil {
		return true
	}
	if !cur.LoggedIn {
		return false
	}
	if cur.Email != "" && prev.Email != "" && !strings.EqualFold(cur.Email, prev.Email) {
		return false
	}
	return true
}

// quotaMeaningfullyChanged reports whether two QuotaInfo snapshots differ in
// user-visible fields (buckets, credits, reset credits, unlimited flag, or note).
func quotaMeaningfullyChanged(prev, next *agent.QuotaInfo) bool {
	if prev == nil && next == nil {
		return false
	}
	if prev == nil || next == nil {
		return true
	}
	if prev.Credits != next.Credits || prev.Unlimited != next.Unlimited ||
		prev.ResetCredits != next.ResetCredits || prev.ResetCreditsKnown != next.ResetCreditsKnown || prev.Note != next.Note ||
		!slices.Equal(prev.ResetCards, next.ResetCards) || len(prev.Buckets) != len(next.Buckets) {
		return true
	}
	for i := range prev.Buckets {
		a, b := prev.Buckets[i], next.Buckets[i]
		if a.ID != b.ID || a.Group != b.Group || a.Label != b.Label ||
			a.ResetsAt != b.ResetsAt || a.WindowMinutes != b.WindowMinutes ||
			math.Round(a.UsedPercent*10) != math.Round(b.UsedPercent*10) {
			return true
		}
	}
	return false
}

// retainManualAGYQuota keeps unexpired manual/on-demand quota buckets across non-quota probes
// and transient refresh errors, while dropping cached quota on explicit sign-out
// or account change. Only explicit manual refreshes attach transient error notes
// alongside retained buckets.
func retainManualAGYQuota(info *agent.Info, previous agent.Info, now time.Time, manualQuota bool) {
	if !info.Available {
		return
	}
	if info.Account == nil && previous.Account != nil && previous.Account.LoggedIn {
		accCopy := *previous.Account
		info.Account = &accCopy
	}
	if info.Account != nil && info.Account.LoggedIn && strings.TrimSpace(info.Account.Plan) == "" &&
		sameManualAGYAccount(info.Account, previous.Account) && previous.Account != nil && strings.TrimSpace(previous.Account.Plan) != "" {
		accCopy := *info.Account
		accCopy.Plan = previous.Account.Plan
		info.Account = &accCopy
	}
	if info.Quota != nil && len(info.Quota.Buckets) > 0 {
		return
	}
	if !sameManualAGYAccount(info.Account, previous.Account) {
		return
	}
	kept := pruneExpiredQuota(previous.Quota, now)
	if kept == nil {
		return
	}
	if !manualQuota {
		kept.Note = ""
		info.Quota = kept
		return
	}
	if info.Quota != nil && info.Quota.Note != "" {
		kept.Note = info.Quota.Note
	} else {
		kept.Note = ""
	}
	info.Quota = kept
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
	case "pi":
		write("env_override", os.Getenv("VORTEX_PI"))
	case "dim":
		write("env_override", os.Getenv("VORTEX_DIM"))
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
		if rt == "codex" {
			entry.Info = cachedCodexInfo(entry.Info, now)
		} else if rt == "claude" || rt == "agy" || domain.RuntimeSupportsManualQuotaRefresh(rt) {
			if kept := pruneExpiredQuota(entry.Info.Quota, now); kept != nil {
				kept.Note = ""
				entry.Info.Quota = kept
			} else {
				entry.Info.Quota = nil
			}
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
	home, _ := os.UserHomeDir()
	return enrichRuntimeMap(out, settings, home, dataDir)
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
