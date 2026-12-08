package domain

import "strings"

// ComputerUseConfig persists host-managed desktop automation (CUA) preferences.
type ComputerUseConfig struct {
	Enabled          bool   `json:"enabled,omitempty"`
	DriverPath       string `json:"driver_path,omitempty"`        // optional explicit cua-driver binary override
	DisableAutoCheck bool   `json:"disable_auto_check,omitempty"` // opt-out; automatic cua-driver update checks are enabled by default
}

// IsAutoCheckEnabled reports whether Kephal should automatically check for cua-driver updates.
func (c ComputerUseConfig) IsAutoCheckEnabled() bool {
	return !c.DisableAutoCheck
}

// NormalizeComputerUseConfig trims fields and returns a clean copy.
func NormalizeComputerUseConfig(c ComputerUseConfig) ComputerUseConfig {
	c.DriverPath = strings.TrimSpace(c.DriverPath)
	return c
}

// ComputerPermissionDetail represents a tri-state OS permission status.
// Values: "granted", "denied", "not_required", "unknown".
type ComputerPermissionDetail string

const (
	PermGranted     ComputerPermissionDetail = "granted"
	PermDenied      ComputerPermissionDetail = "denied"
	PermNotRequired ComputerPermissionDetail = "not_required"
	PermUnknown     ComputerPermissionDetail = "unknown"
)

// ComputerPermissionState summarizes OS-level permissions required by cua-driver.
type ComputerPermissionState struct {
	Platform                  string                   `json:"platform"`
	Required                  bool                     `json:"required"`
	Status                    ComputerPermissionDetail `json:"status"` // granted | missing | unknown | not_required
	Accessibility             ComputerPermissionDetail `json:"accessibility"`
	ScreenRecording           ComputerPermissionDetail `json:"screen_recording"`
	ScreenRecordingCapturable ComputerPermissionDetail `json:"screen_recording_capturable"`
	StaleScreenRecordingGrant bool                     `json:"stale_screen_recording_grant,omitempty"`
	Attribution               string                   `json:"attribution,omitempty"`
	CanGrant                  bool                     `json:"can_grant"`
	Guidance                  string                   `json:"guidance,omitempty"`
}

// ComputerDriverStatus reports the local cua-driver installation, daemon, and permission state.
type ComputerDriverStatus struct {
	Installed       bool                    `json:"installed"`
	BinaryPath      string                  `json:"binary_path,omitempty"`
	AppBundlePath   string                  `json:"app_bundle_path,omitempty"`
	Version         string                  `json:"version,omitempty"`
	DaemonRunning   bool                    `json:"daemon_running"`
	DaemonPID       int                     `json:"daemon_pid,omitempty"`
	PermissionState ComputerPermissionState `json:"permission_state"`
	RawPermissions  map[string]any          `json:"raw_permissions,omitempty"`
	Error           string                  `json:"error,omitempty"`
	CheckedAt       string                  `json:"checked_at,omitempty"`
}

// ComputerUpdateInfo reports available updates for cua-driver from GitHub releases.
type ComputerUpdateInfo struct {
	CurrentVersion  string `json:"current_version,omitempty"`
	LatestVersion   string `json:"latest_version,omitempty"`
	UpdateAvailable bool   `json:"update_available"`
	AssetName       string `json:"asset_name,omitempty"`
	AssetURL        string `json:"asset_url,omitempty"`
	CheckedAt       string `json:"checked_at,omitempty"`
	Error           string `json:"error,omitempty"`
}

// ComputerInstallJob tracks an in-flight or recent cua-driver install/update operation.
type ComputerInstallJob struct {
	ID            string   `json:"id,omitempty"`
	Action        string   `json:"action,omitempty"` // "install" | "update"
	Status        string   `json:"status"`           // "idle" | "running" | "succeeded" | "failed" | "cancelled"
	TargetVersion string   `json:"target_version,omitempty"`
	StartedAt     string   `json:"started_at,omitempty"`
	FinishedAt    string   `json:"finished_at,omitempty"`
	Logs          []string `json:"logs,omitempty"`
	Error         string   `json:"error,omitempty"`
}

// ComputerState combines config, driver status, update info, and install progress for the UI/RPCs.
type ComputerState struct {
	Config  ComputerUseConfig    `json:"config"`
	Status  ComputerDriverStatus `json:"status"`
	Update  ComputerUpdateInfo   `json:"update"`
	Install ComputerInstallJob   `json:"install"`
}
