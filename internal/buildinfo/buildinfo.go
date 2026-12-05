package buildinfo

import (
	"os"
	"path/filepath"
	"strings"
)

const (
	ProductName    = "Kephal"
	ChannelRelease = "release"
	ChannelDev     = "dev"
)

// Channel returns the active build/runtime channel ("release" or "dev").
// A binary built with `-tags dev` is always "dev"; a default release binary
// can also opt into "dev" at runtime via KEPHAL_DEV=1 or KEPHAL_CHANNEL=dev.
func Channel() string {
	if compiledChannel == ChannelDev {
		return ChannelDev
	}
	channel, dev := os.Getenv("KEPHAL_CHANNEL"), os.Getenv("KEPHAL_DEV")
	if channel == "" && dev == "" {
		channel, dev = os.Getenv("VORTEX_CHANNEL"), os.Getenv("VORTEX_DEV")
	}
	if strings.EqualFold(strings.TrimSpace(channel), ChannelDev) {
		return ChannelDev
	}
	switch strings.ToLower(strings.TrimSpace(dev)) {
	case "1", "true", "yes", "dev":
		return ChannelDev
	}
	return ChannelRelease
}

// IsDev reports whether the app is running in the isolated DEV edition.
func IsDev() bool {
	return Channel() == ChannelDev
}

// AppTitle returns the native window title distinguishing Release vs DEV.
func AppTitle() string {
	if IsDev() {
		return ProductName + " Dev"
	}
	return ProductName
}

// AppUserModelID returns the explicit Windows Shell Application User Model ID
// shared across the main GUI process and all merged browser subprocesses so
// Windows Taskbar and Task Manager recognize them as one application identity.
// Keep the IDs stable for existing taskbar pins.
func AppUserModelID() string {
	if IsDev() {
		return "dev.kephal.desktop.dev"
	}
	return "dev.kephal.desktop"
}

// BinaryBaseName returns the canonical executable stem ("kephal" or "kephal-dev").
func BinaryBaseName() string {
	if IsDev() {
		return "kephal-dev"
	}
	return "kephal"
}

// DefaultDataDirName returns the default home subdirectory for the active edition.
func DefaultDataDirName() string {
	if IsDev() {
		return ".kephal-dev"
	}
	return ".kephal"
}

// DefaultDataDir returns the absolute default data directory for the active edition.
func DefaultDataDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, DefaultDataDirName()), nil
}

// SharedReleaseDataDir returns the standard Release data directory (~/.kephal),
// allowing DEV builds to reuse an already-downloaded CEF browser-engine runtime
// read-only without duplicating ~150 MB on disk.
func SharedReleaseDataDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".kephal"), nil
}
