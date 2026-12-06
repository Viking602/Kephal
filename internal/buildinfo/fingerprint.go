package buildinfo

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

var (
	initExecutablePath   string
	initBuildFingerprint string
)

func init() {
	exe, err := os.Executable()
	if err == nil && strings.TrimSpace(exe) != "" {
		if resolved, rerr := filepath.EvalSymlinks(exe); rerr == nil && resolved != "" {
			exe = resolved
		}
		if abs, aerr := filepath.Abs(exe); aerr == nil && abs != "" {
			exe = abs
		}
		initExecutablePath = exe
		if fp, ferr := ComputeFingerprintForFile(Channel(), exe); ferr == nil {
			initBuildFingerprint = fp
		}
	}
	if initBuildFingerprint == "" {
		initBuildFingerprint = Channel() + ":unknown"
	}
}

// ComputeFingerprintForFile computes a fast build fingerprint from channel,
// file size, and nanosecond modification time without hashing the entire binary.
func ComputeFingerprintForFile(channel, exePath string) (string, error) {
	ch := strings.TrimSpace(channel)
	if ch == "" {
		ch = ChannelRelease
	}
	info, err := os.Stat(exePath)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("%s:%d:%d", ch, info.Size(), info.ModTime().UnixNano()), nil
}

// BuildFingerprint returns the build fingerprint computed eagerly at process startup.
// It is never recomputed lazily so an older running Daemon continues to report
// its original fingerprint even after the binary on disk is overwritten.
func BuildFingerprint() string {
	return initBuildFingerprint
}

// ExecutablePath returns the canonical executable path captured at process startup.
func ExecutablePath() string {
	return initExecutablePath
}
