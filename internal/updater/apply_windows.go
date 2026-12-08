//go:build windows

package updater

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"kephal/internal/domain"
)

const (
	winCreateNewProcessGroup = 0x00000200
	winDetachedProcess       = 0x00000008
)

func (m *Manager) applyDownloadedAsset(_ context.Context, downloadedPath string, rel domain.AppUpdateRelease) (applyResult, error) {
	low := strings.ToLower(filepath.Base(downloadedPath))
	if strings.HasSuffix(low, ".exe") && strings.Contains(low, "setup") {
		installDir := detectWindowsInstallDir(m.exePath)
		return applyResult{
			InstalledPath: installDir,
			CanRestart:    true,
			Message:       fmt.Sprintf("v%s installer ready. Restart Kephal to apply the update.", rel.Version),
		}, nil
	}
	return applyResult{
		ManualInstallRequired: true,
		Message:               fmt.Sprintf("Downloaded %s. Open the package to install v%s.", filepath.Base(downloadedPath), rel.Version),
	}, nil
}

func detectWindowsInstallDir(exePath string) string {
	p := strings.TrimSpace(exePath)
	if p == "" {
		return ""
	}
	dir := filepath.Dir(p)
	low := strings.ToLower(dir)
	// Avoid overwriting a temporary `go run` build directory.
	if strings.Contains(low, "go-build") || strings.Contains(low, `\temp\`) {
		return ""
	}
	f, err := os.CreateTemp(dir, ".kephal-update-probe-*")
	if err != nil {
		return ""
	}
	name := f.Name()
	_ = f.Close()
	_ = os.Remove(name)
	return dir
}

// LaunchRelaunchHelper spawns the downloaded single-file Windows Kephal Setup
// executable in silent upgrade mode; kephal-installer stops the running app,
// replaces binaries + bundled CEF engine, and relaunches Kephal automatically.
func LaunchRelaunchHelper(downloadedPath, installedPath string, _ int) error {
	p := strings.TrimSpace(downloadedPath)
	if p == "" {
		return fmt.Errorf("no downloaded installer available")
	}
	args := []string{"-silent"}
	if dir := strings.TrimSpace(installedPath); dir != "" {
		args = append(args, "-dir", dir)
	}
	cmd := exec.Command(p, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CreationFlags: winCreateNewProcessGroup | winDetachedProcess,
	}
	return cmd.Start()
}

// OpenDownloadedPath opens a downloaded update package (or selects it in Explorer).
func OpenDownloadedPath(path string, reveal bool) error {
	p := strings.TrimSpace(path)
	if p == "" {
		return fmt.Errorf("no downloaded update file")
	}
	if reveal {
		return exec.Command("explorer.exe", "/select,"+p).Start()
	}
	return exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", p).Start()
}
