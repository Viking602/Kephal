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

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
)

const (
	probeCacheFileName = "probe_cache.json"
	probeCacheVersion  = 1
	probeFreshTTL      = 5 * time.Minute
	probeEmptyTTL      = 3 * time.Second
	probeDiskMaxAge    = 7 * 24 * time.Hour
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
		write("env_override", os.Getenv("AKIVLI_CODEX"))
	case "claude":
		write("env_override", os.Getenv("AKIVLI_CLAUDE"))
	case "agy":
		write("env_override", os.Getenv("AKIVLI_AGY"))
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
	out := make(map[string]cachedProbe, len(domain.KnownRuntimes))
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
