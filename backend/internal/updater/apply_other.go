//go:build !darwin && !windows

package updater

import (
	"context"
	"fmt"
	"os/exec"
	"path/filepath"
	"strings"

	"kephal/internal/domain"
)

func (m *Manager) applyDownloadedAsset(_ context.Context, downloadedPath string, rel domain.AppUpdateRelease) (applyResult, error) {
	return applyResult{
		ManualInstallRequired: true,
		Message:               fmt.Sprintf("Downloaded %s. Open the package to install v%s.", filepath.Base(downloadedPath), rel.Version),
	}, nil
}

// LaunchRelaunchHelper falls back to opening the downloaded package on non-macOS/Windows platforms.
func LaunchRelaunchHelper(downloadedPath, _ string, _ int) error {
	return OpenDownloadedPath(downloadedPath, false)
}

// OpenDownloadedPath opens a downloaded update package or its containing directory.
func OpenDownloadedPath(path string, reveal bool) error {
	p := strings.TrimSpace(path)
	if p == "" {
		return fmt.Errorf("no downloaded update file")
	}
	target := p
	if reveal {
		target = filepath.Dir(p)
	}
	return exec.Command("xdg-open", target).Start()
}
