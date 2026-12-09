package app

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"kephal/internal/domain"
	"kephal/internal/updater"
)

func TestUpdaterRPCAndSettingsPersistence(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/repos/Viking602/Kephal/releases" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{
				"tag_name":     "v0.9.0",
				"name":         "Kephal v0.9.0",
				"body":         "- Added GitHub release updater",
				"html_url":     "https://github.com/Viking602/Kephal/releases/tag/v0.9.0",
				"published_at": "2026-12-07T18:00:00Z",
				"assets": []map[string]any{
					{
						"name":                 "Kephal-darwin-arm64.dmg",
						"browser_download_url": "https://example.test/Kephal-darwin-arm64.dmg",
						"size":                 1024,
					},
				},
			},
			{
				"tag_name":   "v1.0.0-beta.1",
				"name":       "Kephal v1.0.0-beta.1",
				"prerelease": true,
			},
		})
	}))
	defer srv.Close()

	a, _, call, cleanup := setupSubagentTestApp(t, &fakeSubagentParentRuntime{release: make(chan struct{})}, nil, nil)
	defer cleanup()

	a.updater = updater.NewManager(updater.Options{
		DataDir:        a.dataDir,
		Repo:           "Viking602/Kephal",
		APIBase:        srv.URL,
		CurrentVersion: "0.1.0",
		Channel:        "release",
		GOOS:           "darwin",
		GOARCH:         "arm64",
	})

	var st domain.AppUpdateState
	if err := call("updater.status", "", nil, &st); err != nil {
		t.Fatalf("updater.status: %v", err)
	}
	if st.Check.Status != "idle" || st.Check.Repo != "Viking602/Kephal" {
		t.Fatalf("unexpected initial status: %+v", st.Check)
	}

	if err := call("updater.check", "", UpdaterCheckParams{Force: true}, &st); err != nil {
		t.Fatalf("updater.check: %v", err)
	}
	if st.Check.Status != "available" || !st.Check.UpdateAvailable || st.Check.Latest == nil || st.Check.Latest.Version != "0.9.0" {
		t.Fatalf("expected v0.9.0 update available, got %+v", st.Check)
	}

	// Persist UpdaterConfig via settings.save and confirm manager picks up IncludePrerelease.
	cfg := a.runtimeSettings()
	cfg.Updater.IncludePrerelease = true
	cfg.Updater.DisableAutoCheck = true
	var saved SettingsState
	if err := call("settings.save", "save-updater-cfg", cfg, &saved); err != nil {
		t.Fatalf("settings.save: %v", err)
	}
	if !saved.Settings.Updater.IncludePrerelease || !saved.Settings.Updater.DisableAutoCheck {
		t.Fatalf("expected saved updater config persisted, got %+v", saved.Settings.Updater)
	}

	if err := call("updater.check", "", UpdaterCheckParams{Force: true}, &st); err != nil {
		t.Fatalf("updater.check prerelease: %v", err)
	}
	if st.Check.Latest == nil || st.Check.Latest.Version != "1.0.0-beta.1" {
		t.Fatalf("expected prerelease v1.0.0-beta.1 after saving setting, got %+v", st.Check)
	}

	// Verify connectInfo reports buildinfo version (non-empty).
	info, err := a.connectInfo(context.Background())
	if err != nil || info.Version == "" {
		t.Fatalf("connectInfo: info=%+v err=%v", info, err)
	}
}
