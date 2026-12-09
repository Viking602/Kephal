package buildinfo

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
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

// ParseFingerprint splits a "<channel>:<size>:<modTimeUnixNano>" build fingerprint.
func ParseFingerprint(fp string) (channel string, size int64, modTimeNano int64, ok bool) {
	parts := strings.Split(strings.TrimSpace(fp), ":")
	if len(parts) != 3 || parts[0] == "" {
		return "", 0, 0, false
	}
	sz, err1 := strconv.ParseInt(parts[1], 10, 64)
	ns, err2 := strconv.ParseInt(parts[2], 10, 64)
	if err1 != nil || err2 != nil || sz < 0 || ns <= 0 {
		return "", 0, 0, false
	}
	return parts[0], sz, ns, true
}

// IsOlderFingerprint reports whether a running daemon's build fingerprint is older
// than the current process's fingerprint. An empty running fingerprint represents
// a legacy daemon that predates BuildID reporting and is treated as older.
func IsOlderFingerprint(runningFP, currentFP string) bool {
	cur := strings.TrimSpace(currentFP)
	if cur == "" || strings.HasSuffix(cur, ":unknown") {
		return false
	}
	run := strings.TrimSpace(runningFP)
	if run == cur {
		return false
	}
	if run == "" {
		return true
	}
	_, curSize, curMod, curOK := ParseFingerprint(cur)
	_, runSize, runMod, runOK := ParseFingerprint(run)
	if curOK && runOK {
		if runMod < curMod {
			return true
		}
		if runMod > curMod {
			return false
		}
		return runSize != curSize
	}
	return !runOK
}

// FormatBuildTime formats the modification timestamp embedded in a build fingerprint
// in local time, returning "" if the fingerprint is empty or unparseable.
func FormatBuildTime(fp string) string {
	_, _, ns, ok := ParseFingerprint(fp)
	if !ok {
		return ""
	}
	return time.Unix(0, ns).Local().Format("2006-01-02 15:04")
}
