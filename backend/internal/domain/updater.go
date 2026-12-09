package domain

// UpdaterConfig persists user preferences for GitHub Release update checks.
type UpdaterConfig struct {
	DisableAutoCheck  bool `json:"disable_auto_check,omitempty"`
	IncludePrerelease bool `json:"include_prerelease,omitempty"`
}

// IsAutoCheckEnabled reports whether Kephal checks GitHub Releases automatically on startup.
func (c UpdaterConfig) IsAutoCheckEnabled() bool {
	return !c.DisableAutoCheck
}

// NormalizeUpdaterConfig returns a clean copy of UpdaterConfig.
func NormalizeUpdaterConfig(c UpdaterConfig) UpdaterConfig {
	return c
}

// AppUpdateAsset describes a downloadable GitHub Release asset matched for the current platform.
type AppUpdateAsset struct {
	Name        string `json:"name"`
	DownloadURL string `json:"download_url"`
	Size        int64  `json:"size,omitempty"`
	ContentType string `json:"content_type,omitempty"`
	SHA256      string `json:"sha256,omitempty"`
}

// AppUpdateRelease holds parsed metadata from a GitHub Release.
type AppUpdateRelease struct {
	TagName     string          `json:"tag_name"`
	Version     string          `json:"version"`
	Name        string          `json:"name,omitempty"`
	Body        string          `json:"body,omitempty"`
	HTMLURL     string          `json:"html_url,omitempty"`
	PublishedAt string          `json:"published_at,omitempty"`
	Prerelease  bool            `json:"prerelease,omitempty"`
	Asset       *AppUpdateAsset `json:"asset,omitempty"`
}

// AppUpdateCheckInfo describes the latest GitHub Release check result.
// Status is one of: "idle", "checking", "up_to_date", "available", "no_releases", "error".
type AppUpdateCheckInfo struct {
	Status            string            `json:"status"`
	CurrentVersion    string            `json:"current_version"`
	Channel           string            `json:"channel"`
	Platform          string            `json:"platform"`
	Repo              string            `json:"repo"`
	ReleasesURL       string            `json:"releases_url"`
	IncludePrerelease bool              `json:"include_prerelease,omitempty"`
	UpdateAvailable   bool              `json:"update_available,omitempty"`
	Latest            *AppUpdateRelease `json:"latest,omitempty"`
	CheckedAt         string            `json:"checked_at,omitempty"`
	Error             string            `json:"error,omitempty"`
}

// AppUpdateJob tracks the active or most recent download/install operation.
// Status is one of: "idle", "downloading", "verifying", "installing",
// "ready_to_restart", "downloaded", "failed", "cancelled".
type AppUpdateJob struct {
	ID                    string  `json:"id,omitempty"`
	Status                string  `json:"status"`
	TargetVersion         string  `json:"target_version,omitempty"`
	AssetName             string  `json:"asset_name,omitempty"`
	DownloadedBytes       int64   `json:"downloaded_bytes,omitempty"`
	TotalBytes            int64   `json:"total_bytes,omitempty"`
	Progress              float64 `json:"progress,omitempty"`
	SHA256Verified        bool    `json:"sha256_verified,omitempty"`
	DownloadedPath        string  `json:"downloaded_path,omitempty"`
	InstalledPath         string  `json:"installed_path,omitempty"`
	CanRestart            bool    `json:"can_restart,omitempty"`
	ManualInstallRequired bool    `json:"manual_install_required,omitempty"`
	Message               string  `json:"message,omitempty"`
	Error                 string  `json:"error,omitempty"`
	StartedAt             string  `json:"started_at,omitempty"`
	FinishedAt            string  `json:"finished_at,omitempty"`
}

// AppUpdateState combines the latest check result and active/last download job.
type AppUpdateState struct {
	Check AppUpdateCheckInfo `json:"check"`
	Job   AppUpdateJob       `json:"job"`
}
