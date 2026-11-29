package buildinfo

import (
	"os"
	"path/filepath"
	"strings"
)

const (
	ChannelRelease = "release"
	ChannelDev     = "dev"
)

// Channel returns the active build/runtime channel ("release" or "dev").
// A binary built with `-tags dev` is always "dev"; a default release binary
// can also opt into "dev" at runtime via VORTEX_DEV=1 or VORTEX_CHANNEL=dev.
func Channel() string {
	if compiledChannel == ChannelDev {
		return ChannelDev
	}
	if strings.EqualFold(strings.TrimSpace(os.Getenv("VORTEX_CHANNEL")), ChannelDev) {
		return ChannelDev
	}
	switch strings.ToLower(strings.TrimSpace(os.Getenv("VORTEX_DEV"))) {
	case "1", "true", "yes", "dev":
		return ChannelDev
	}
	return ChannelRelease
}

// IsDev reports whether Vortex is running in the isolated DEV edition.
func IsDev() bool {
	return Channel() == ChannelDev
}

// AppTitle returns the native window title distinguishing Release vs DEV.
func AppTitle() string {
	if IsDev() {
		return "Vortex Dev"
	}
	return "Vortex"
}

// AppUserModelID returns the explicit Windows Shell Application User Model ID
// shared across the main GUI process and all merged browser subprocesses so
// Windows Taskbar and Task Manager recognize them as one application identity.
func AppUserModelID() string {
	if IsDev() {
		return "dev.vortex.desktop.dev"
	}
	return "dev.vortex.desktop"
}

// BinaryBaseName returns the canonical executable stem ("vortex" or "vortex-dev").
func BinaryBaseName() string {
	if IsDev() {
		return "vortex-dev"
	}
	return "vortex"
}

// DefaultDataDirName returns the default home subdirectory for the active edition.
func DefaultDataDirName() string {
	if IsDev() {
		return ".vortex-dev"
	}
	return ".vortex"
}

// DefaultDataDir returns the absolute default data directory for the active edition.
func DefaultDataDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, DefaultDataDirName()), nil
}

// SharedReleaseDataDir returns the standard Release data directory (~/.vortex),
// allowing DEV builds to reuse an already-downloaded CEF browser-engine runtime
// read-only without duplicating ~150 MB on disk.
func SharedReleaseDataDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".vortex"), nil
}
