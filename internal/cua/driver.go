package cua

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	driverEnvOverride = "KEPHAL_CUA_DRIVER"
	macAppBundlePath  = "/Applications/CuaDriver.app"
	macAppBinaryPath  = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
)

var (
	statusPIDRe     = regexp.MustCompile(`(?im)\bpid\s*:\s*(\d+)`)
	statusSocketRe  = regexp.MustCompile(`(?im)^\s*socket\s*:\s*([^\r\n]+)`)
	semverExtractRe = regexp.MustCompile(`v?(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?)`)
)

// StatusOptions tunes how driver status & permissions are probed.
type StatusOptions struct {
	DriverPathOverride   string
	FreshPermissionProbe bool
	HasActiveSessions    bool
}

// ResolveDriverBinary locates the standalone cua-driver binary using the
// standard search order (env/config override → local install paths → PATH).
func ResolveDriverBinary(override string) (binaryPath string, appBundle string) {
	if runtime.GOOS == "darwin" {
		if st, err := os.Stat(macAppBundlePath); err == nil && st.IsDir() {
			appBundle = macAppBundlePath
		}
	}
	candidates := make([]string, 0, 8)
	if v := strings.TrimSpace(override); v != "" {
		candidates = append(candidates, expandHome(v))
	}
	if v := strings.TrimSpace(os.Getenv(driverEnvOverride)); v != "" {
		candidates = append(candidates, expandHome(v))
	}
	home, _ := os.UserHomeDir()
	switch runtime.GOOS {
	case "windows":
		if localAppData := strings.TrimSpace(os.Getenv("LOCALAPPDATA")); localAppData != "" {
			candidates = append(candidates,
				filepath.Join(localAppData, "Programs", "Cua", "cua-driver", "bin", "cua-driver.exe"),
				filepath.Join(localAppData, "Programs", "trycua", "cua-driver-rs", "bin", "cua-driver.exe"),
			)
		}
		if home != "" {
			candidates = append(candidates, filepath.Join(home, ".local", "bin", "cua-driver.exe"))
		}
	case "darwin":
		if home != "" {
			candidates = append(candidates, filepath.Join(home, ".local", "bin", "cua-driver"))
		}
		candidates = append(candidates,
			"/opt/homebrew/bin/cua-driver",
			"/usr/local/bin/cua-driver",
			macAppBinaryPath,
		)
	default:
		if home != "" {
			candidates = append(candidates, filepath.Join(home, ".local", "bin", "cua-driver"))
		}
		candidates = append(candidates, "/usr/local/bin/cua-driver", "/usr/bin/cua-driver")
	}

	for _, cand := range candidates {
		if cand == "" {
			continue
		}
		if isExecutableFile(cand) {
			return cand, appBundle
		}
	}
	if found, err := exec.LookPath("cua-driver"); err == nil && found != "" {
		return found, appBundle
	}
	return "", appBundle
}

func isExecutableFile(path string) bool {
	st, err := os.Stat(path)
	if err != nil || st.IsDir() {
		return false
	}
	if runtime.GOOS == "windows" {
		return true
	}
	return st.Mode().Perm()&0o111 != 0
}

func expandHome(p string) string {
	if p == "~" || strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if p == "~" {
				return home
			}
			return filepath.Join(home, p[2:])
		}
	}
	return p
}

// ProbeStatus inspects installation, daemon status, and OS permissions for cua-driver.
func ProbeStatus(ctx context.Context, opts StatusOptions) domain.ComputerDriverStatus {
	now := time.Now().UTC().Format(time.RFC3339)
	bin, appBundle := ResolveDriverBinary(opts.DriverPathOverride)
	status := domain.ComputerDriverStatus{
		Installed:       bin != "",
		BinaryPath:      bin,
		AppBundlePath:   appBundle,
		PermissionState: defaultPermissionState(runtime.GOOS),
		CheckedAt:       now,
	}
	if bin == "" {
		return status
	}

	// 1. Version check (3s)
	if out, err := runShortCommand(ctx, 3*time.Second, bin, "--version"); err == nil {
		status.Version = parseDriverVersion(out)
	} else {
		status.Error = fmt.Sprintf("cua-driver --version failed: %v", err)
	}

	// 2. Daemon status check (3s)
	running, pid := probeDaemonStatus(ctx, bin)
	status.DaemonRunning = running
	status.DaemonPID = pid

	// 3. On macOS, ensure CuaDriver.app daemon is running silently before probing permissions
	// so TCC attribution evaluates against CuaDriver.app ("driver-daemon") rather than our daemon.
	if runtime.GOOS == "darwin" {
		if opts.FreshPermissionProbe && running && !opts.HasActiveSessions && appBundle != "" {
			// Restart CuaDriver daemon cleanly so newly granted macOS TCC permissions take effect.
			_, _ = runShortCommand(ctx, 4*time.Second, bin, "stop")
			time.Sleep(250 * time.Millisecond)
			running = false
			pid = 0
		}
		if !running && appBundle != "" {
			if started, spid := startMacDaemonSilently(ctx, bin); started {
				running = true
				pid = spid
			}
		}
		status.DaemonRunning = running
		status.DaemonPID = pid

		// 4. Permission probe (10s)
		rawOut, err := runShortCommand(ctx, 10*time.Second, bin, "permissions", "status", "--json")
		if err != nil {
			// Some versions return non-zero exit with valid JSON on stdout; attempt parse first.
			if rawMap, ok := parseJSONObject(rawOut); ok {
				status.RawPermissions = rawMap
				status.PermissionState = InterpretPermissions(runtime.GOOS, rawMap)
			} else {
				status.PermissionState = domain.ComputerPermissionState{
					Platform:                  runtime.GOOS,
					Required:                  true,
					Status:                    domain.PermUnknown,
					Accessibility:             domain.PermUnknown,
					ScreenRecording:           domain.PermUnknown,
					ScreenRecordingCapturable: domain.PermUnknown,
					CanGrant:                  true,
					Guidance:                  fmt.Sprintf("Permission check failed: %v", err),
				}
			}
		} else if rawMap, ok := parseJSONObject(rawOut); ok {
			status.RawPermissions = rawMap
			status.PermissionState = InterpretPermissions(runtime.GOOS, rawMap)
		}
	}

	return status
}

func probeDaemonStatus(ctx context.Context, bin string) (bool, int) {
	running, pid, _ := probeDaemonDetails(ctx, bin)
	return running, pid
}

func probeDaemonDetails(ctx context.Context, bin string) (running bool, pid int, socket string) {
	out, err := runShortCommand(ctx, 3*time.Second, bin, "status")
	if err != nil && strings.TrimSpace(out) == "" {
		return false, 0, ""
	}
	if m := statusSocketRe.FindStringSubmatch(out); len(m) == 2 {
		socket = strings.TrimSpace(m[1])
	}
	if m := statusPIDRe.FindStringSubmatch(out); len(m) == 2 {
		if parsed, perr := strconv.Atoi(m[1]); perr == nil && parsed > 0 {
			return true, parsed, socket
		}
	}
	low := strings.ToLower(out)
	if strings.Contains(low, "running") && !strings.Contains(low, "not running") && !strings.Contains(low, "stopped") {
		return true, 0, socket
	}
	return false, 0, ""
}

func startMacDaemonSilently(ctx context.Context, bin string) (bool, int) {
	if runtime.GOOS != "darwin" {
		return false, 0
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	// Match Cindy: open -n -g -a CuaDriver --args serve --no-permissions-gate
	cmd := exec.CommandContext(ctx, "open", "-n", "-g", "-a", macAppBundlePath, "--args", "serve", "--no-permissions-gate")
	hideCmdWindow(cmd)
	_ = cmd.Run()

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if ctx.Err() != nil {
			return false, 0
		}
		if running, pid := probeDaemonStatus(ctx, bin); running {
			return true, pid
		}
		time.Sleep(300 * time.Millisecond)
	}
	return false, 0
}

// InterpretPermissions converts cua-driver `permissions status --json` output into
// Kephal's canonical permission state, including stale Screen Recording detection
// and TCC attribution verification (matching Cindy's rules).
func InterpretPermissions(goos string, raw map[string]any) domain.ComputerPermissionState {
	if goos != "darwin" {
		return defaultPermissionState(goos)
	}
	st := domain.ComputerPermissionState{
		Platform:                  goos,
		Required:                  true,
		Status:                    domain.PermUnknown,
		Accessibility:             domain.PermUnknown,
		ScreenRecording:           domain.PermUnknown,
		ScreenRecordingCapturable: domain.PermUnknown,
		CanGrant:                  true,
	}
	if len(raw) == 0 {
		return st
	}

	ax, hasAX := readBoolField(raw, "accessibility")
	sr, hasSR := readBoolField(raw, "screen_recording")
	srcap, hasSRCap := readBoolField(raw, "screen_recording_capturable")

	// Extract attribution from source.attribution if present
	if src, ok := raw["source"].(map[string]any); ok {
		if attr, ok := src["attribution"].(string); ok {
			st.Attribution = strings.TrimSpace(attr)
		}
	}

	if hasAX {
		if ax {
			st.Accessibility = domain.PermGranted
		} else {
			st.Accessibility = domain.PermDenied
		}
	}
	if hasSR {
		if sr {
			st.ScreenRecording = domain.PermGranted
		} else {
			st.ScreenRecording = domain.PermDenied
		}
	}
	if hasSRCap {
		if srcap {
			st.ScreenRecordingCapturable = domain.PermGranted
		} else {
			st.ScreenRecordingCapturable = domain.PermDenied
		}
	}

	// Detect stale Screen Recording TCC entry (toggled on in System Settings,
	// but real capture fails because binary/signature changed).
	if hasSR && sr && hasSRCap && !srcap {
		st.StaleScreenRecordingGrant = true
	}

	// Effective Screen Recording check: capturable=true, or unknown capturable + screen_recording=true
	effectiveSR := (hasSRCap && srcap) || (!hasSRCap && hasSR && sr)
	attributionOK := st.Attribution == "" || st.Attribution == "driver-daemon"

	switch {
	case hasAX && ax && effectiveSR && attributionOK:
		st.Status = domain.PermGranted
	case hasAX || hasSR || hasSRCap:
		st.Status = "missing"
	default:
		st.Status = domain.PermUnknown
	}

	// Build concise actionable guidance when not granted
	switch {
	case st.StaleScreenRecordingGrant:
		st.Guidance = "Screen Recording is enabled in System Settings, but capture failed (stale grant). Toggle CuaDriver off and back on in Privacy & Security > Screen & System Audio Recording, then recheck."
	case st.Attribution != "" && st.Attribution != "driver-daemon":
		st.Guidance = fmt.Sprintf("Permission probe ran with attribution %q instead of CuaDriver.app daemon. Ensure /Applications/CuaDriver.app is running.", st.Attribution)
	case st.Status == "missing":
		var missing []string
		if st.Accessibility != domain.PermGranted {
			missing = append(missing, "Accessibility")
		}
		if !effectiveSR {
			missing = append(missing, "Screen Recording")
		}
		if len(missing) > 0 {
			st.Guidance = fmt.Sprintf("Grant %s permission to CuaDriver in macOS System Settings.", strings.Join(missing, " and "))
		}
	}

	return st
}

func defaultPermissionState(goos string) domain.ComputerPermissionState {
	if goos != "darwin" {
		return domain.ComputerPermissionState{
			Platform:                  goos,
			Required:                  false,
			Status:                    domain.PermNotRequired,
			Accessibility:             domain.PermNotRequired,
			ScreenRecording:           domain.PermNotRequired,
			ScreenRecordingCapturable: domain.PermNotRequired,
			CanGrant:                  false,
		}
	}
	return domain.ComputerPermissionState{
		Platform:                  goos,
		Required:                  true,
		Status:                    domain.PermUnknown,
		Accessibility:             domain.PermUnknown,
		ScreenRecording:           domain.PermUnknown,
		ScreenRecordingCapturable: domain.PermUnknown,
		CanGrant:                  true,
	}
}

func readBoolField(m map[string]any, key string) (bool, bool) {
	v, ok := m[key]
	if !ok || v == nil {
		return false, false
	}
	switch b := v.(type) {
	case bool:
		return b, true
	case string:
		switch strings.ToLower(strings.TrimSpace(b)) {
		case "true", "granted", "yes", "1":
			return true, true
		case "false", "denied", "missing", "no", "0":
			return false, true
		}
	}
	return false, false
}

func parseDriverVersion(out string) string {
	s := strings.TrimSpace(out)
	if m := semverExtractRe.FindStringSubmatch(s); len(m) == 2 {
		return m[1]
	}
	if line, _, ok := strings.Cut(s, "\n"); ok {
		return strings.TrimSpace(line)
	}
	return s
}

func parseJSONObject(raw string) (map[string]any, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, false
	}
	if idx := strings.IndexByte(s, '{'); idx >= 0 {
		s = s[idx:]
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(s), &m); err != nil {
		return nil, false
	}
	return m, true
}

func runShortCommand(ctx context.Context, timeout time.Duration, bin string, args ...string) (string, error) {
	cctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(cctx, bin, args...)
	cmd.WaitDelay = 2 * time.Second
	hideCmdWindow(cmd)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	combined := strings.TrimSpace(stdout.String())
	if combined == "" {
		combined = strings.TrimSpace(stderr.String())
	}
	if err != nil {
		if errors.Is(cctx.Err(), context.DeadlineExceeded) {
			return combined, fmt.Errorf("timed out after %s", timeout)
		}
		if stderrStr := strings.TrimSpace(stderr.String()); stderrStr != "" {
			return combined, fmt.Errorf("%w: %s", err, stderrStr)
		}
		return combined, err
	}
	return combined, nil
}
