//go:build darwin

package updater

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"kephal/internal/buildinfo"
	"kephal/internal/domain"
)

func (m *Manager) applyDownloadedAsset(ctx context.Context, downloadedPath string, rel domain.AppUpdateRelease) (applyResult, error) {
	bundlePath, ok := enclosingAppBundle(m.exePath)
	if !ok {
		return applyResult{
			ManualInstallRequired: true,
			Message:               fmt.Sprintf("Downloaded %s. Open the installer to finish updating.", filepath.Base(downloadedPath)),
		}, nil
	}
	if strings.Contains(bundlePath, "/AppTranslocation/") || !isDirWritable(filepath.Dir(bundlePath)) {
		return applyResult{
			ManualInstallRequired: true,
			Message:               fmt.Sprintf("Downloaded %s. Open the disk image and drag %s into Applications to finish updating.", filepath.Base(downloadedPath), filepath.Base(bundlePath)),
		}, nil
	}

	low := strings.ToLower(downloadedPath)
	switch {
	case strings.HasSuffix(low, ".dmg"):
		if err := installMacOSDMG(ctx, downloadedPath, bundlePath); err != nil {
			return applyResult{}, err
		}
	case strings.HasSuffix(low, ".zip"):
		if err := installMacOSArchive(ctx, downloadedPath, bundlePath, true); err != nil {
			return applyResult{}, err
		}
	case strings.HasSuffix(low, ".tar.gz") || strings.HasSuffix(low, ".tgz"):
		if err := installMacOSArchive(ctx, downloadedPath, bundlePath, false); err != nil {
			return applyResult{}, err
		}
	default:
		return applyResult{
			ManualInstallRequired: true,
			Message:               fmt.Sprintf("Downloaded %s. Open the package to install v%s.", filepath.Base(downloadedPath), rel.Version),
		}, nil
	}

	return applyResult{
		InstalledPath: bundlePath,
		CanRestart:    true,
		Message:       fmt.Sprintf("v%s installed. Restart Kephal to switch to the new version.", rel.Version),
	}, nil
}

func enclosingAppBundle(exePath string) (string, bool) {
	p := strings.TrimSpace(exePath)
	if p == "" {
		return "", false
	}
	if resolved, err := filepath.EvalSymlinks(p); err == nil && resolved != "" {
		p = resolved
	}
	macOSDir := filepath.Dir(p)
	if !strings.EqualFold(filepath.Base(macOSDir), "MacOS") {
		return "", false
	}
	contentsDir := filepath.Dir(macOSDir)
	if !strings.EqualFold(filepath.Base(contentsDir), "Contents") {
		return "", false
	}
	bundleDir := filepath.Dir(contentsDir)
	if !strings.HasSuffix(strings.ToLower(bundleDir), ".app") {
		return "", false
	}
	return bundleDir, true
}

func isDirWritable(dir string) bool {
	f, err := os.CreateTemp(dir, ".kephal-update-probe-*")
	if err != nil {
		return false
	}
	name := f.Name()
	_ = f.Close()
	_ = os.Remove(name)
	return true
}

func installMacOSDMG(ctx context.Context, dmgPath, targetBundle string) error {
	mountDir, err := os.MkdirTemp("", "kephal-update-mount-*")
	if err != nil {
		return fmt.Errorf("create mount point: %w", err)
	}
	defer os.RemoveAll(mountDir)

	attach := exec.CommandContext(ctx, "hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mountDir, dmgPath)
	attach.Stdin = strings.NewReader("Y\n")
	if out, err := attach.CombinedOutput(); err != nil {
		return fmt.Errorf("mount disk image: %v (%s)", err, strings.TrimSpace(string(out)))
	}
	defer func() {
		_ = exec.Command("hdiutil", "detach", "-force", mountDir).Run()
	}()

	srcBundle, err := findAppBundle(mountDir, filepath.Base(targetBundle))
	if err != nil {
		return err
	}
	return swapAppBundle(ctx, srcBundle, targetBundle)
}

func installMacOSArchive(ctx context.Context, archivePath, targetBundle string, isZip bool) error {
	unpackDir, err := os.MkdirTemp("", "kephal-update-unpack-*")
	if err != nil {
		return fmt.Errorf("create unpack dir: %w", err)
	}
	defer os.RemoveAll(unpackDir)

	var cmd *exec.Cmd
	if isZip {
		cmd = exec.CommandContext(ctx, "ditto", "-x", "-k", archivePath, unpackDir)
	} else {
		cmd = exec.CommandContext(ctx, "tar", "-xzf", archivePath, "-C", unpackDir)
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("extract update archive: %v (%s)", err, strings.TrimSpace(string(out)))
	}
	srcBundle, err := findAppBundle(unpackDir, filepath.Base(targetBundle))
	if err != nil {
		return err
	}
	return swapAppBundle(ctx, srcBundle, targetBundle)
}

func findAppBundle(root, preferredName string) (string, error) {
	entries, err := os.ReadDir(root)
	if err != nil {
		return "", fmt.Errorf("inspect update package: %w", err)
	}
	var fallback string
	for _, entry := range entries {
		if !entry.IsDir() || !strings.HasSuffix(strings.ToLower(entry.Name()), ".app") {
			continue
		}
		full := filepath.Join(root, entry.Name())
		if strings.EqualFold(entry.Name(), preferredName) {
			return full, nil
		}
		if fallback == "" {
			fallback = full
		}
	}
	if fallback != "" {
		return fallback, nil
	}
	// Support archives containing a single top-level wrapper folder.
	for _, entry := range entries {
		if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") || entry.Name() == "__MACOSX" {
			continue
		}
		subEntries, serr := os.ReadDir(filepath.Join(root, entry.Name()))
		if serr != nil {
			continue
		}
		for _, sub := range subEntries {
			if sub.IsDir() && strings.HasSuffix(strings.ToLower(sub.Name()), ".app") {
				return filepath.Join(root, entry.Name(), sub.Name()), nil
			}
		}
	}
	return "", fmt.Errorf("update package does not contain a macOS .app bundle")
}

func swapAppBundle(ctx context.Context, srcBundle, targetBundle string) error {
	if err := verifyMacOSAppBundle(srcBundle); err != nil {
		return err
	}
	parent := filepath.Dir(targetBundle)
	base := filepath.Base(targetBundle)
	suffix := randomSuffix()
	stageBundle := filepath.Join(parent, "."+base+".updating-"+suffix)
	backupBundle := filepath.Join(parent, "."+base+".backup-"+suffix)

	copyCmd := exec.CommandContext(ctx, "ditto", srcBundle, stageBundle)
	if out, err := copyCmd.CombinedOutput(); err != nil {
		_ = os.RemoveAll(stageBundle)
		return fmt.Errorf("stage updated app bundle: %v (%s)", err, strings.TrimSpace(string(out)))
	}
	_ = exec.Command("xattr", "-dr", "com.apple.quarantine", stageBundle).Run()

	if err := os.Rename(targetBundle, backupBundle); err != nil {
		_ = os.RemoveAll(stageBundle)
		return fmt.Errorf("backup existing app bundle: %w", err)
	}
	if err := os.Rename(stageBundle, targetBundle); err != nil {
		_ = os.Rename(backupBundle, targetBundle)
		_ = os.RemoveAll(stageBundle)
		return fmt.Errorf("replace app bundle: %w", err)
	}
	_ = os.RemoveAll(backupBundle)
	_ = exec.Command("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-f", targetBundle).Run()
	return nil
}

func verifyMacOSAppBundle(bundle string) error {
	macOSDir := filepath.Join(bundle, "Contents", "MacOS")
	entries, err := os.ReadDir(macOSDir)
	if err != nil {
		return fmt.Errorf("invalid app bundle (missing Contents/MacOS): %w", err)
	}
	wantBin := buildinfo.BinaryBaseName()
	foundExec := false
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		if e.Name() == wantBin {
			return nil
		}
		if info, ierr := e.Info(); ierr == nil && info.Mode()&0o111 != 0 {
			foundExec = true
		}
	}
	if !foundExec {
		return fmt.Errorf("invalid app bundle (no executable found in Contents/MacOS)")
	}
	return nil
}

func randomSuffix() string {
	var b [6]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// LaunchRelaunchHelper spawns a detached shell helper that waits for the current
// GUI process to exit and release its single-instance lock, then launches the
// newly installed macOS .app bundle.
func LaunchRelaunchHelper(downloadedPath, installedPath string, guiPID int) error {
	target := strings.TrimSpace(installedPath)
	if target == "" {
		return OpenDownloadedPath(downloadedPath, false)
	}
	script := `pid="$1"; app="$2"; i=0; while [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done; open -n "$app"`
	cmd := exec.Command("/bin/sh", "-c", script, "_", fmt.Sprintf("%d", guiPID), target)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	return cmd.Start()
}

// OpenDownloadedPath opens a downloaded update package (or reveals it in Finder).
func OpenDownloadedPath(path string, reveal bool) error {
	p := strings.TrimSpace(path)
	if p == "" {
		return fmt.Errorf("no downloaded update file")
	}
	if reveal {
		return exec.Command("open", "-R", p).Start()
	}
	return exec.Command("open", p).Start()
}
