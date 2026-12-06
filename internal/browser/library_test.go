package browser

import (
	"os"
	"strings"
	"testing"
)

func TestSessionTabPersistenceExcludesPrivateAndPreviewTabs(t *testing.T) {
	dataDir := t.TempDir()
	const thread = "test-session"
	m := NewManager(dataDir, nil)
	defer m.Shutdown()
	for _, rec := range []TabRecord{
		{ThreadID: thread, Pinned: true, Snapshot: TabSnapshot{TabID: 2, Context: DefaultContext(), URL: "https://example.com/normal", Zoom: 1.5}},
		{ThreadID: thread, Snapshot: TabSnapshot{TabID: 3, Context: PrivateContext(), URL: "https://example.com/private"}},
		{ThreadID: thread, Transient: true, Snapshot: TabSnapshot{TabID: 4, Context: DefaultContext(), URL: "http://localhost:32101/preview"}},
	} {
		id := rec.Snapshot.TabID
		m.tabs[id] = &rec
		m.threadTabs[thread] = append(m.threadTabs[thread], id)
	}
	m.persistTabsLocked(thread)
	m.onEngineMessage(EngineMsg{Type: "tab_update", Tab: &TabSnapshot{
		TabID: 3, URL: "https://example.com/private", Title: "Private page",
	}})
	if _, err := m.SetZoom(3, 1); err != nil {
		t.Fatal(err)
	}
	m.Shutdown()
	raw, err := os.ReadFile(m.stateFilePath())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "/private") || strings.Contains(string(raw), "/preview") ||
		strings.Contains(string(raw), "\"site_zoom\"") {
		t.Fatalf("private or temporary browser state was written: %s", raw)
	}
	restarted := NewManager(dataDir, nil)
	defer restarted.Shutdown()
	tabs := restarted.ListTabs(thread)
	if len(tabs) != 1 || tabs[0].Snapshot.URL != "https://example.com/normal" || !tabs[0].Pinned ||
		tabs[0].Snapshot.Zoom != 1.5 || tabs[0].Residency.Phase != PhaseHibernated {
		t.Fatalf("unexpected restored tabs: %+v", tabs)
	}
}
