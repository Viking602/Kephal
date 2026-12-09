package browser

import (
	"context"
	"errors"
	"slices"
	"time"

	"kephal/internal/browser/policy"
)

type Bookmark struct {
	URL   string `json:"url"`
	Title string `json:"title"`
}

type savedTab struct {
	URL    string  `json:"url"`
	Title  string  `json:"title,omitempty"`
	Zoom   float64 `json:"zoom,omitempty"`
	Pinned bool    `json:"pinned,omitempty"`
}

func savedTabFor(tab *TabRecord) (savedTab, bool) {
	if tab == nil || tab.ThreadID == "" || tab.Transient || tab.Snapshot.Context.Kind == "private" ||
		policy.CheckNavigation(tab.Snapshot.URL, true, false) != policy.RefusalNone {
		return savedTab{}, false
	}
	return savedTab{tab.Snapshot.URL, tab.Snapshot.Title, tab.Snapshot.Zoom, tab.Pinned}, true
}

func (m *Manager) persistTabsLocked(threadID string) {
	if threadID == "" {
		return
	}
	var saved []savedTab
	for _, tabID := range m.threadTabs[threadID] {
		if tab, ok := savedTabFor(m.tabs[tabID]); ok {
			saved = append(saved, tab)
		}
	}
	if slices.Equal(saved, m.persisted.Sessions[threadID]) {
		return
	}
	if m.persisted.Sessions == nil {
		m.persisted.Sessions = make(map[string][]savedTab)
	}
	if len(saved) == 0 {
		delete(m.persisted.Sessions, threadID)
	} else {
		m.persisted.Sessions[threadID] = saved
	}
	m.savePersistedLocked()
}

func (m *Manager) restoreSavedTabs() {
	now := time.Now()
	for threadID, saved := range m.persisted.Sessions {
		for _, tab := range saved {
			if policy.CheckNavigation(tab.URL, true, false) != policy.RefusalNone {
				continue
			}
			id := m.nextTabID.Add(1)
			zoom := tab.Zoom
			if zoom <= 0 {
				zoom = 1
			}
			m.tabs[id] = &TabRecord{
				ThreadID: threadID, Pinned: tab.Pinned,
				Residency: ResidencyState{Phase: PhaseHibernated, Since: now},
				Snapshot: TabSnapshot{
					TabID: id, URL: tab.URL, Title: tab.Title, Zoom: zoom,
					Cursor: CursorDefault, Context: DefaultContext(),
				},
			}
			m.threadTabs[threadID] = append(m.threadTabs[threadID], id)
		}
	}
}

func (m *Manager) rememberClosedTabLocked(tab *TabRecord) {
	if entry, ok := savedTabFor(tab); ok {
		stack := append(m.closedTabs[tab.ThreadID], entry)
		m.closedTabs[tab.ThreadID] = stack[max(0, len(stack)-25):]
	}
}

func (m *Manager) ReopenClosedTab(ctx context.Context, threadID string) (*TabRecord, error) {
	m.mu.Lock()
	stack := m.closedTabs[threadID]
	if len(stack) == 0 {
		m.mu.Unlock()
		return nil, errors.New("there are no recently closed tabs")
	}
	last := stack[len(stack)-1]
	m.closedTabs[threadID] = stack[:len(stack)-1]
	m.mu.Unlock()
	tab, err := m.OpenTab(ctx, OpenTabOptions{ThreadID: threadID, URL: last.URL, Focused: true, Pinned: last.Pinned})
	if err != nil {
		m.mu.Lock()
		m.closedTabs[threadID] = append(m.closedTabs[threadID], last)
		m.mu.Unlock()
	}
	return tab, err
}

func (m *Manager) SetPinned(tabID uint64, pinned bool) error {
	m.mu.Lock()
	tab := m.tabs[tabID]
	if tab == nil {
		m.mu.Unlock()
		return errors.New("browser tab is no longer available")
	}
	tab.Pinned = pinned
	m.persistTabsLocked(tab.ThreadID)
	m.mu.Unlock()
	m.notify()
	return nil
}

func (m *Manager) Bookmarks() []Bookmark {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return slices.Clone(m.persisted.Bookmarks)
}

func (m *Manager) SetBookmark(rawURL, title string, saved bool) error {
	if _, ok := policy.DestinationOrigin(rawURL); !ok || policy.CheckNavigation(rawURL, true, false) != policy.RefusalNone {
		return errors.New("select a web page to bookmark")
	}
	m.mu.Lock()
	items := m.persisted.Bookmarks
	i := slices.IndexFunc(items, func(item Bookmark) bool { return item.URL == rawURL })
	switch {
	case !saved && i >= 0:
		m.persisted.Bookmarks = slices.Delete(items, i, i+1)
	case saved && i < 0:
		m.persisted.Bookmarks = append([]Bookmark{{URL: rawURL, Title: title}}, items...)
	case saved:
		items[i].Title = title
	}
	m.savePersistedLocked()
	m.mu.Unlock()
	m.notify()
	return nil
}

func (m *Manager) RemoveHistory(rawURL string) {
	m.mu.Lock()
	m.persisted.History = slices.DeleteFunc(m.persisted.History, func(entry HistoryEntry) bool {
		return entry.URL == rawURL
	})
	m.savePersistedLocked()
	m.mu.Unlock()
	m.notify()
}

func (m *Manager) rememberDownloadLocked(file DownloadFile) {
	file.TabID = 0
	items := slices.DeleteFunc(m.persisted.Downloads, func(old DownloadFile) bool { return old.Path == file.Path })
	items = append([]DownloadFile{file}, items...)
	m.persisted.Downloads = items[:min(len(items), 200)]
	m.savePersistedLocked()
}

func activeDownload(state DownloadState) bool {
	return state == DownloadWaiting || state == DownloadPending || state == DownloadPaused
}

func (m *Manager) updateDownloadLocked(tabID uint64, file DownloadFile) {
	if rec := m.tabs[tabID]; rec != nil {
		downloads := slices.Clone(rec.Downloads)
		index := slices.IndexFunc(downloads, func(d DownloadFile) bool { return d.ID == file.ID })
		if index >= 0 {
			downloads[index] = file
		} else {
			downloads = append(downloads, file)
		}
		rec.Downloads = downloads
		if rec.Snapshot.Context.Kind != "private" && file.State == DownloadCompleted {
			m.rememberDownloadLocked(file)
		}
		return
	}
	downloads := m.backgroundDownloads[tabID]
	index := slices.IndexFunc(downloads, func(d DownloadFile) bool { return d.ID == file.ID })
	if index < 0 {
		return
	}
	if activeDownload(file.State) {
		downloads[index] = file
		return
	}
	if file.State == DownloadCompleted {
		m.rememberDownloadLocked(file)
	}
	if len(downloads) == 1 {
		delete(m.backgroundDownloads, tabID)
	} else {
		m.backgroundDownloads[tabID] = slices.Delete(downloads, index, index+1)
	}
}

func (m *Manager) Downloads(threadID string) []DownloadFile {
	m.mu.RLock()
	defer m.mu.RUnlock()
	var files []DownloadFile
	for _, tab := range m.tabs {
		if tab.Snapshot.Context.Kind == "private" && tab.ThreadID != threadID {
			continue
		}
		for _, file := range tab.Downloads {
			if tab.Snapshot.Context.Kind == "private" || file.State != DownloadCompleted {
				files = append(files, file)
			}
		}
	}
	for _, downloads := range m.backgroundDownloads {
		files = append(files, downloads...)
	}
	return append(files, m.persisted.Downloads...)
}
