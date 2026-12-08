package buildinfo

import (
	"os"
	"path/filepath"
	"strings"
)

const (
	ProductName       = "Kephal"
	ChannelRelease    = "release"
	ChannelDev        = "dev"
	DefaultGitHubRepo = "Viking602/Kephal"
)

// Build-time metadata injected via -ldflags:
//
//	-X kephal/internal/buildinfo.version=0.2.0
//	-X kephal/internal/buildinfo.gitCommit=<sha>
//	-X kephal/internal/buildinfo.buildDate=<rfc3339>
//	-X kephal/internal/buildinfo.githubRepo=Viking602/Kephal
var (
	version    = "0.1.0"
	gitCommit  = ""
	buildDate  = ""
	githubRepo = DefaultGitHubRepo
)

// Version returns the semantic application version (without a leading "v").
func Version() string {
	v := strings.TrimSpace(version)
	v = strings.TrimPrefix(strings.TrimPrefix(v, "v"), "V")
	if v == "" {
		return "0.1.0"
	}
	return v
}

// Commit returns the short or full Git commit injected at build time, if any.
func Commit() string {
	return strings.TrimSpace(gitCommit)
}

// BuildDate returns the RFC3339 build timestamp injected at build time, if any.
func BuildDate() string {
	return strings.TrimSpace(buildDate)
}

// GitHubRepo returns the "owner/repo" slug used to check for GitHub Releases.
// Defaults to DefaultGitHubRepo ("Viking602/Kephal") and can be overridden at
// runtime via KEPHAL_UPDATE_REPO (e.g. for forks or local tests).
func GitHubRepo() string {
	if env := strings.TrimSpace(os.Getenv("KEPHAL_UPDATE_REPO")); env != "" {
		if normalized := normalizeRepoSlug(env); normalized != "" {
			return normalized
		}
	}
	if normalized := normalizeRepoSlug(githubRepo); normalized != "" {
		return normalized
	}
	return DefaultGitHubRepo
}

// ReleasesURL returns the public GitHub Releases page URL for this project.
func ReleasesURL() string {
	return "https://github.com/" + GitHubRepo() + "/releases"
}

func normalizeRepoSlug(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "https://github.com/")
	s = strings.TrimPrefix(s, "http://github.com/")
	s = strings.TrimPrefix(s, "github.com/")
	s = strings.TrimSuffix(s, ".git")
	s = strings.Trim(s, "/")
	parts := strings.Split(s, "/")
	if len(parts) != 2 || strings.TrimSpace(parts[0]) == "" || strings.TrimSpace(parts[1]) == "" {
		return ""
	}
	return parts[0] + "/" + parts[1]
}

// Channel returns the active build/runtime channel ("release" or "dev").
// A binary built with `-tags dev` is always "dev"; a default release binary
// can also opt into "dev" at runtime via KEPHAL_DEV=1 or KEPHAL_CHANNEL=dev.
func Channel() string {
	if compiledChannel == ChannelDev {
		return ChannelDev
	}
	if strings.EqualFold(strings.TrimSpace(os.Getenv("KEPHAL_CHANNEL")), ChannelDev) {
		return ChannelDev
	}
	switch strings.ToLower(strings.TrimSpace(os.Getenv("KEPHAL_DEV"))) {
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
