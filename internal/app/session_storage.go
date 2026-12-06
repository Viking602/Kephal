package app

import (
	"context"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"time"

	"kephal/internal/domain"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

type ArchiveThreadParams struct {
	ThreadID string `json:"ThreadID"`
	Mode     string `json:"Mode,omitempty"` // "lossless" | "compacted"
}

type UnarchiveThreadParams struct {
	ThreadID string `json:"ThreadID"`
}

type DeleteThreadParams struct {
	ThreadID string `json:"ThreadID"`
}

type StorageMaintainParams struct {
	PruneNonTaskSnapshots  bool `json:"PruneNonTaskSnapshots,omitempty"`
	CompactLegacyTimelines bool `json:"CompactLegacyTimelines,omitempty"`
	RunAutoArchive         bool `json:"RunAutoArchive,omitempty"`
	RunNativeCacheGC       bool `json:"RunNativeCacheGC,omitempty"`
}

type StorageOverview struct {
	Store               store.StorageStats   `json:"store"`
	RuntimeProfileBytes map[string]int64     `json:"runtime_profile_bytes"`
	AttachmentsBytes    int64                `json:"attachments_bytes"`
	TotalManagedBytes   int64                `json:"total_managed_bytes"`
	StorageConfig       domain.StorageConfig `json:"storage_config"`
}

type StorageMaintainResult struct {
	DB                    store.MaintainReport `json:"db"`
	ArtifactsDeleted      int                  `json:"artifacts_deleted"`
	ArtifactsFreedBytes   int64                `json:"artifacts_freed_bytes"`
	AutoArchivedThreads   int                  `json:"auto_archived_threads"`
	NativeSessionsEvicted int                  `json:"native_sessions_evicted"`
	NativeCacheFreedBytes int64                `json:"native_cache_freed_bytes"`
}

func (a *App) archiveThread(ctx context.Context, p ArchiveThreadParams) (store.ArchiveResult, error) {
	tid := strings.TrimSpace(p.ThreadID)
	if tid == "" {
		return store.ArchiveResult{}, fmt.Errorf("%w: thread ID is required", domain.ErrInvalid)
	}
	unlock, err := a.lockEntity(ctx, "thread:"+tid)
	if err != nil {
		return store.ArchiveResult{}, err
	}
	defer unlock()
	mode := strings.TrimSpace(p.Mode)
	if mode == "" {
		mode = domain.NormalizeStorageConfig(a.runtimeSettings().Storage).ArchiveMode
	}
	res, err := a.db.ArchiveThread(ctx, tid, store.ArchiveOptions{Mode: mode})
	if err != nil {
		return store.ArchiveResult{}, err
	}
	a.evictThreadSessions([]string{tid})
	if len(res.EvictedNativeSessions) > 0 {
		a.reclaimNativeSessions(res.EvictedNativeSessions)
	}
	if res.PrunedArtifacts > 0 {
		_, _ = a.gcOrphanArtifacts()
	}
	return res, nil
}

func (a *App) unarchiveThread(ctx context.Context, threadID string) (domain.Thread, error) {
	tid := strings.TrimSpace(threadID)
	if tid == "" {
		return domain.Thread{}, fmt.Errorf("%w: thread ID is required", domain.ErrInvalid)
	}
	unlock, err := a.lockEntity(ctx, "thread:"+tid)
	if err != nil {
		return domain.Thread{}, err
	}
	defer unlock()
	return a.db.UnarchiveThread(ctx, tid)
}

func (a *App) storageOverview(ctx context.Context) (StorageOverview, error) {
	st, err := a.db.StorageStats(ctx)
	if err != nil {
		return StorageOverview{}, err
	}
	rtBytes := make(map[string]int64)
	profilesRoot := filepath.Join(a.dataDir, "runtime-profiles")
	var profilesTotal int64
	if entries, rerr := os.ReadDir(profilesRoot); rerr == nil {
		for _, ent := range entries {
			if !ent.IsDir() {
				continue
			}
			sz := dirSizeBytes(filepath.Join(profilesRoot, ent.Name()))
			rtBytes[ent.Name()] = sz
			profilesTotal += sz
		}
	}
	attBytes := dirSizeBytes(filepath.Join(a.dataDir, "attachments"))
	total := st.DBBytes + st.WALBytes + st.ArchivesBytes + st.ArtifactsBytes + st.BackupsBytes + profilesTotal + attBytes
	return StorageOverview{
		Store:               st,
		RuntimeProfileBytes: rtBytes,
		AttachmentsBytes:    attBytes,
		TotalManagedBytes:   total,
		StorageConfig:       domain.NormalizeStorageConfig(a.runtimeSettings().Storage),
	}, nil
}

func (a *App) runStorageMaintenance(ctx context.Context, p StorageMaintainParams) (StorageMaintainResult, error) {
	var out StorageMaintainResult
	a.db.CleanupStaleArchiveTemps()

	rep, err := a.db.Maintain(ctx, store.MaintainOptions{
		PruneNonTaskSnapshots:  p.PruneNonTaskSnapshots,
		CompactLegacyTimelines: p.CompactLegacyTimelines,
	})
	if err != nil {
		return out, err
	}
	out.DB = rep

	deleted, freed := a.gcOrphanArtifacts()
	out.ArtifactsDeleted = deleted
	out.ArtifactsFreedBytes = freed

	if p.RunAutoArchive {
		archived, freedNative := a.runAutoArchivePass(ctx, 4)
		out.AutoArchivedThreads = archived
		out.NativeCacheFreedBytes += freedNative
	}
	if p.RunNativeCacheGC {
		evicted, freedNative := a.runNativeCacheGCPass(ctx)
		out.NativeSessionsEvicted = evicted
		out.NativeCacheFreedBytes += freedNative
	}
	return out, nil
}

func (a *App) gcOrphanArtifacts() (int, int64) {
	keep, err := a.db.ReferencedArtifactDigests()
	if err != nil {
		return 0, 0
	}
	deleted, freed, err := workspace.GCArtifacts(a.dataDir, keep)
	if err != nil {
		slog.Warn("gc orphan artifacts failed", "error", err)
		return 0, 0
	}
	return deleted, freed
}

func (a *App) removeThreadArchives(threadIDs []string) {
	for _, tid := range threadIDs {
		if path, err := a.db.ArchivePath(tid); err == nil {
			_ = os.Remove(path)
		}
	}
}

// runAutoArchivePass archives up to limit idle warm threads older than Storage.AutoArchiveDays.
func (a *App) runAutoArchivePass(ctx context.Context, limit int) (archivedCount int, nativeFreed int64) {
	cfg := domain.NormalizeStorageConfig(a.runtimeSettings().Storage)
	if cfg.DisableAutoArchive || cfg.AutoArchiveDays <= 0 {
		return 0, 0
	}
	cutoff := time.Now().UTC().AddDate(0, 0, -cfg.AutoArchiveDays)
	ids, err := a.db.ListAutoArchiveCandidates(cutoff, limit)
	if err != nil || len(ids) == 0 {
		return 0, 0
	}
	for _, id := range ids {
		if ctx.Err() != nil || a.isStopping() {
			break
		}
		unlock, err := a.lockEntity(ctx, "thread:"+id)
		if err != nil {
			break
		}
		res, aerr := a.db.ArchiveThread(ctx, id, store.ArchiveOptions{Mode: cfg.ArchiveMode})
		if aerr != nil {
			unlock()
			continue
		}
		archivedCount++
		a.evictThreadSessions([]string{id})
		if len(res.EvictedNativeSessions) > 0 {
			nativeFreed += a.reclaimNativeSessions(res.EvictedNativeSessions)
		}
		unlock()
		if res.PrunedArtifacts > 0 {
			_, _ = a.gcOrphanArtifacts()
		}
	}
	return archivedCount, nativeFreed
}

// runNativeCacheGCPass enforces bounded LRU limits on per-runtime isolated native session
// caches under <dataDir>/runtime-profiles/<rt>, preserving canonical timelines in Kephal
// and saving a structured handoff checkpoint before evicting any native session files.
func (a *App) runNativeCacheGCPass(ctx context.Context) (evictedCount int, freedBytes int64) {
	cfg := domain.NormalizeStorageConfig(a.runtimeSettings().Storage)
	if cfg.DisableNativeCacheGC {
		return 0, 0
	}
	maxBytes := int64(cfg.NativeCacheMaxMB) << 20
	for _, rt := range []string{"agy", "codex", "pi", "claude"} {
		if ctx.Err() != nil || a.isStopping() {
			break
		}
		threads, err := a.db.ListThreadsWithNativeSessions(rt)
		if err != nil || len(threads) <= 1 {
			continue
		}
		rtDir := filepath.Join(a.dataDir, "runtime-profiles", rt)
		curBytes := dirSizeBytes(rtDir)
		remaining := len(threads)
		for _, th := range threads {
			if ctx.Err() != nil || a.isStopping() {
				break
			}
			// Always keep at least the newest thread warm, and stop once both count & byte budgets are met.
			if remaining <= 1 {
				break
			}
			overCount := remaining > cfg.NativeCacheMaxSessions
			overBytes := maxBytes > 0 && curBytes > maxBytes
			if !overCount && !overBytes {
				break
			}
			sid := ""
			if th.RuntimeSessions != nil {
				sid = strings.TrimSpace(th.RuntimeSessions[rt])
			}
			if sid == "" && strings.EqualFold(th.Runtime, rt) {
				sid = strings.TrimSpace(th.ProviderID)
			}
			if sid == "" {
				remaining--
				continue
			}
			unlock, err := a.lockEntity(ctx, "thread:"+th.ID)
			if err != nil {
				break
			}
			entries, _ := a.db.ThreadTimeline(th.ID)
			summary := store.BuildArchiveHandoffSummary(th, entries)
			a.evictThreadSessions([]string{th.ID})
			if err := a.db.MarkNativeSessionEvicted(ctx, th.ID, rt, summary); err != nil {
				unlock()
				remaining--
				continue
			}
			reclaimed := a.reclaimNativeSessions(map[string]string{rt: sid})
			unlock()
			evictedCount++
			freedBytes += reclaimed
			curBytes -= reclaimed
			if curBytes < 0 {
				curBytes = 0
			}
			remaining--
		}
	}
	return evictedCount, freedBytes
}

// reclaimNativeSessions removes on-disk native session files strictly inside
// <dataDir>/runtime-profiles/<rt>/... (never touching host user directories).
func (a *App) reclaimNativeSessions(sessions map[string]string) int64 {
	if len(sessions) == 0 || strings.TrimSpace(a.dataDir) == "" {
		return 0
	}
	profilesRoot := filepath.Join(a.dataDir, "runtime-profiles")
	var freed int64
	for rt, rawSID := range sessions {
		sid := strings.TrimSpace(rawSID)
		if sid == "" {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(rt)) {
		case "agy":
			freed += reclaimAGYNativeSession(profilesRoot, sid)
		case "codex":
			freed += reclaimCodexNativeSession(profilesRoot, sid)
		case "pi":
			freed += reclaimPiNativeSession(profilesRoot, sid)
		case "claude":
			freed += reclaimClaudeNativeSession(profilesRoot, sid)
		}
	}
	return freed
}

func isSafeSessionIDToken(sid string) bool {
	if len(sid) < 4 || len(sid) > 256 {
		return false
	}
	return !strings.ContainsAny(sid, `/\:*?"<>|`) && !strings.Contains(sid, "..")
}

func isPathWithinRoot(root, candidate string) bool {
	absRoot, err1 := filepath.Abs(root)
	absCand, err2 := filepath.Abs(candidate)
	if err1 != nil || err2 != nil {
		return false
	}
	rel, err := filepath.Rel(absRoot, absCand)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func removeFileMeasuring(path string) int64 {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() {
		return 0
	}
	if os.Remove(path) == nil {
		return info.Size()
	}
	return 0
}

func removeDirMeasuring(path string) int64 {
	info, err := os.Lstat(path)
	if err != nil || !info.IsDir() {
		return 0
	}
	sz := dirSizeBytes(path)
	if os.RemoveAll(path) == nil {
		return sz
	}
	return 0
}

func reclaimAGYNativeSession(profilesRoot, sid string) int64 {
	if !isSafeSessionIDToken(sid) {
		return 0
	}
	stateRoot := filepath.Join(profilesRoot, "agy", "state")
	var freed int64
	convBase := filepath.Join(stateRoot, "conversations", sid)
	for _, suffix := range []string{".db", ".db-wal", ".db-shm", ".pb"} {
		target := convBase + suffix
		if isPathWithinRoot(stateRoot, target) {
			freed += removeFileMeasuring(target)
		}
	}
	brainDir := filepath.Join(stateRoot, "brain", sid)
	if isPathWithinRoot(stateRoot, brainDir) {
		freed += removeDirMeasuring(brainDir)
	}
	return freed
}

func reclaimCodexNativeSession(profilesRoot, sid string) int64 {
	if !isSafeSessionIDToken(sid) {
		return 0
	}
	codexRoot := filepath.Join(profilesRoot, "codex")
	var freed int64
	for _, sub := range []string{"home", "unmanaged", "cli"} {
		sessDir := filepath.Join(codexRoot, sub, "sessions")
		_ = filepath.WalkDir(sessDir, func(path string, d fs.DirEntry, err error) error {
			if err != nil || d.IsDir() {
				return nil
			}
			name := d.Name()
			if strings.HasSuffix(name, ".jsonl") && strings.Contains(name, sid) && isPathWithinRoot(codexRoot, path) {
				freed += removeFileMeasuring(path)
			}
			return nil
		})
	}
	return freed
}

func reclaimPiNativeSession(profilesRoot, sid string) int64 {
	piRoot := filepath.Join(profilesRoot, "pi")
	// Pi ProviderID is often the full path to the session .jsonl file inside runtime-profiles/pi.
	if strings.HasSuffix(strings.ToLower(sid), ".jsonl") && isPathWithinRoot(piRoot, sid) {
		return removeFileMeasuring(sid)
	}
	if !isSafeSessionIDToken(sid) {
		return 0
	}
	var freed int64
	sessDir := filepath.Join(piRoot, "state", "sessions")
	_ = filepath.WalkDir(sessDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if strings.HasSuffix(d.Name(), ".jsonl") && strings.Contains(d.Name(), sid) && isPathWithinRoot(piRoot, path) {
			freed += removeFileMeasuring(path)
		}
		return nil
	})
	return freed
}

func reclaimClaudeNativeSession(profilesRoot, sid string) int64 {
	if !isSafeSessionIDToken(sid) {
		return 0
	}
	claudeRoot := filepath.Join(profilesRoot, "claude")
	var freed int64
	_ = filepath.WalkDir(claudeRoot, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if !isPathWithinRoot(claudeRoot, path) {
			return nil
		}
		if !d.IsDir() && d.Name() == sid+".jsonl" {
			freed += removeFileMeasuring(path)
			return nil
		}
		if d.IsDir() && d.Name() == sid {
			freed += removeDirMeasuring(path)
			return fs.SkipDir
		}
		return nil
	})
	return freed
}

func dirSizeBytes(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if info, ierr := d.Info(); ierr == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}

// storageMaintenanceLoop runs low-impact background storage hygiene, legacy timeline
// chunking, auto-archival, and bounded native cache eviction while idle.
func (a *App) storageMaintenanceLoop(ctx context.Context) {
	// Wait briefly after startup so cold-start UI & initial probes never contend with housekeeping.
	const (
		initialDelay   = 45 * time.Second
		maintainPeriod = 15 * time.Minute
	)
	timer := time.NewTimer(initialDelay)
	defer timer.Stop()

	firstRun := true
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		}
		if a.isStopping() || ctx.Err() != nil {
			return
		}
		a.mu.Lock()
		busy := len(a.active) > 0
		a.mu.Unlock()
		if !busy {
			mCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
			res, err := a.runStorageMaintenance(mCtx, StorageMaintainParams{
				PruneNonTaskSnapshots:  firstRun,
				CompactLegacyTimelines: true,
				RunAutoArchive:         true,
				RunNativeCacheGC:       true,
			})
			cancel()
			if err != nil && ctx.Err() == nil {
				slog.Debug("background storage maintenance failed", "error", err)
			} else if res.DB.CompactedRuns > 0 || res.AutoArchivedThreads > 0 || res.NativeSessionsEvicted > 0 || res.ArtifactsDeleted > 0 {
				slog.Info("background storage maintenance completed",
					"compacted_runs", res.DB.CompactedRuns,
					"pruned_events", res.DB.PrunedEvents,
					"artifacts_deleted", res.ArtifactsDeleted,
					"artifacts_freed_bytes", res.ArtifactsFreedBytes,
					"auto_archived", res.AutoArchivedThreads,
					"native_evicted", res.NativeSessionsEvicted,
					"native_freed_bytes", res.NativeCacheFreedBytes,
				)
			}
			firstRun = false
		}
		timer.Reset(maintainPeriod)
	}
}
