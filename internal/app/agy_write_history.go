package app

import (
	"context"
	"crypto/sha256"
	"time"

	"kephal/internal/domain"
	"kephal/internal/runtime/agy"
	"kephal/internal/store"
)

type recoveredWritePreview struct {
	prefix     [sha256.Size]byte
	text       string
	retryAfter time.Time
}

// Prepare the affected legacy entries on the daemon side so all clients see
// the same filenames. Keep the original journal intact.
func (a *App) prepareTimeline(ctx context.Context, entries []domain.Entry, compact bool) []domain.Entry {
	var byRun map[string][]int
	for i, e := range entries {
		prefix := agy.LegacyWritePrefix(e)
		if prefix == "" {
			continue
		}
		if cached, ok := a.agyWritePreviews.Load(e.ID); ok {
			hit := cached.(recoveredWritePreview)
			if hit.prefix == sha256.Sum256([]byte(prefix)) && (hit.text != "" || time.Now().Before(hit.retryAfter)) {
				if hit.text != "" {
					entries[i].Text = hit.text
				}
				continue
			}
		}
		if byRun == nil {
			byRun = make(map[string][]int)
		}
		byRun[e.RunID] = append(byRun[e.RunID], i)
	}
	for runID, indices := range byRun {
		run, err := a.db.Run(runID)
		if err != nil {
			continue
		}
		session := run.ProviderID
		if session == "" {
			// The older stream-json transport only bound the thread's session.
			if thread, err := a.db.Thread(run.ThreadID); err == nil {
				session = thread.RuntimeSessions["agy"]
				if session == "" && thread.Runtime == "agy" {
					session = thread.ProviderID
				}
			}
		}
		old := make([]domain.Entry, 0, len(indices))
		for _, i := range indices {
			old = append(old, entries[i])
		}
		previews := agy.RecoverWritePreviews(ctx, a.dataDir, session, old, store.MaxEntryText)
		if ctx.Err() != nil {
			break
		}
		for _, i := range indices {
			e := &entries[i]
			preview := previews[e.ID]
			hit := recoveredWritePreview{prefix: sha256.Sum256([]byte(agy.LegacyWritePrefix(*e))), text: preview}
			if preview == "" {
				hit.retryAfter = time.Now().Add(time.Minute)
			}
			a.agyWritePreviews.Store(e.ID, hit)
			if preview != "" {
				e.Text = preview
			}
		}
	}
	if compact {
		return store.CompactEntries(entries)
	}
	return entries
}
