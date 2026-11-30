//go:build darwin

package browser

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"vortex/internal/domain"
)

const (
	EngineBundleName       = "Kephal Browser Engine.app"
	LegacyEngineBundleName = "Vortex Browser Engine.app"
	EngineBinRel           = "Contents/MacOS/kephal-browser-engine"
	LegacyEngineBinRel     = "Contents/MacOS/vortex-browser-engine"
	EngineHelperBinName    = "kephal-browser-engine-helper"
)

type darwinHelperSpec struct {
	suffix   string
	idSuffix string
}

var darwinHelperSpecs = []darwinHelperSpec{
	{suffix: "", idSuffix: "helper"},
	{suffix: " (GPU)", idSuffix: "helper.gpu"},
	{suffix: " (Renderer)", idSuffix: "helper.renderer"},
	{suffix: " (Plugin)", idSuffix: "helper.plugin"},
	{suffix: " (Alerts)", idSuffix: "helper.alerts"},
}

// EngineSocketPath returns a short private AF_UNIX path inside /tmp/vortex-<uid>
// (macOS sockaddr_un.sun_path is limited to 104 bytes).
func EngineSocketPath(dataDir string) string {
	key := domain.Digest([]byte(dataDir))
	return filepath.Join("/tmp", fmt.Sprintf("vortex-%d", os.Getuid()), "br-"+key[:20]+".sock")
}

// VerifyEngineTrust verifies the macOS Developer ID signature of the .app bundle.
func VerifyEngineTrust(bundleDir, expectedTeam string) error {
	if expectedTeam == "" {
		return nil
	}
	req := fmt.Sprintf(`=anchor apple generic and certificate leaf[subject.OU] = "%s"`, expectedTeam)
	cmd := exec.Command("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", req, bundleDir)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("codesign verification failed: %v (%s)", err, string(out))
	}
	return nil
}

func darwinPrimaryHelperBin(bundleDir string) string {
	for _, name := range []string{"Kephal Browser Engine Helper", "Vortex Browser Engine Helper"} {
		cand := filepath.Join(bundleDir, "Contents", "Frameworks", name+".app", "Contents", "MacOS", name)
		if info, err := os.Stat(cand); err == nil && !info.IsDir() {
			return cand
		}
	}
	return filepath.Join(bundleDir, "Contents", "Frameworks", "Kephal Browser Engine Helper.app", "Contents", "MacOS", "Kephal Browser Engine Helper")
}

func platformExtraEnv(bundleDir string) []string {
	helperBin := darwinPrimaryHelperBin(bundleDir)
	if info, err := os.Stat(helperBin); err == nil && !info.IsDir() {
		return []string{"VORTEX_CEF_SUBPROCESS=" + helperBin}
	}
	return nil
}

func findDarwinHelperSource(enginesRoot, sidecarBin string) string {
	helperNames := []string{EngineHelperBinName, "vortex-browser-engine-helper"}
	var cands []string
	if exe, err := os.Executable(); err == nil {
		exeDir := filepath.Dir(exe)
		for _, hn := range helperNames {
			cands = append(cands,
				filepath.Join(exeDir, hn),
				filepath.Join(exeDir, "..", "Helpers", hn),
				filepath.Join(exeDir, "..", "Resources", hn),
			)
		}
		for _, bn := range []string{EngineBundleName, LegacyEngineBundleName} {
			cands = append(cands, darwinPrimaryHelperBin(filepath.Join(exeDir, "..", "Helpers", bn)))
		}
	}
	if sidecarBin != "" {
		for _, hn := range helperNames {
			cands = append(cands, filepath.Join(filepath.Dir(sidecarBin), hn))
		}
	}
	if entries, err := os.ReadDir(enginesRoot); err == nil {
		for _, e := range entries {
			if !e.IsDir() || strings.HasPrefix(e.Name(), ".") || strings.HasPrefix(e.Name(), "stage-") {
				continue
			}
			for _, bn := range []string{EngineBundleName, LegacyEngineBundleName} {
				cands = append(cands, darwinPrimaryHelperBin(filepath.Join(enginesRoot, e.Name(), bn)))
			}
		}
	}
	for _, cand := range cands {
		if info, err := os.Stat(cand); err == nil && !info.IsDir() {
			return cand
		}
	}
	if sidecarBin != "" {
		return sidecarBin
	}
	return ""
}

func sameFilePath(a, b string) bool {
	ca, errA := filepath.Abs(a)
	cb, errB := filepath.Abs(b)
	if errA == nil && errB == nil {
		return ca == cb
	}
	return filepath.Clean(a) == filepath.Clean(b)
}

func needsBinarySync(src, dst string) bool {
	dstInfo, err := os.Stat(dst)
	if err != nil || dstInfo.IsDir() {
		return true
	}
	if src == "" || sameFilePath(src, dst) {
		return false
	}
	srcInfo, err := os.Stat(src)
	if err != nil || srcInfo.IsDir() {
		return false
	}
	return srcInfo.ModTime().After(dstInfo.ModTime()) || srcInfo.Size() != dstInfo.Size()
}

func writeFileIfChanged(path string, content []byte, perm os.FileMode) (bool, error) {
	if cur, err := os.ReadFile(path); err == nil && string(cur) == string(content) {
		return false, nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return false, err
	}
	if err := os.WriteFile(path, content, perm); err != nil {
		return false, err
	}
	return true, nil
}

// prepareInstalledEngineBundle ensures a macOS CEF bundle under <enginesRoot>/<ver>/Kephal Browser Engine.app
// has a complete, ad-hoc signed .app structure (Info.plist, Contents/MacOS/kephal-browser-engine,
// and all 5 Contents/Frameworks/Kephal Browser Engine Helper*.app bundles).
// It runs during both initial Spotify CEF install and ResolveInstalledEngine self-healing so
// previously extracted CEF frameworks and Kephal.app upgrades stay ready without re-downloading CEF.
func prepareInstalledEngineBundle(bundleDir, version, enginesRoot string) error {
	if findBundledCEF(bundleDir) == "" {
		return nil
	}
	mainBin := filepath.Join(bundleDir, EngineBinRel)
	sidecarSrc := findCompanionEngineBinary(enginesRoot)
	if sidecarSrc == "" {
		if info, err := os.Stat(mainBin); err == nil && !info.IsDir() {
			sidecarSrc = mainBin
		} else if legacyInfo, lerr := os.Stat(filepath.Join(bundleDir, LegacyEngineBinRel)); lerr == nil && !legacyInfo.IsDir() {
			sidecarSrc = filepath.Join(bundleDir, LegacyEngineBinRel)
		} else if exe, err := os.Executable(); err == nil && !isGoTestBinary(exe) {
			sidecarSrc = exe
		}
	}
	if sidecarSrc == "" {
		return errors.New("missing macOS browser engine binary (kephal-browser-engine); rebuild Kephal.app via scripts/package-macos.sh")
	}

	helperSrc := findDarwinHelperSource(enginesRoot, sidecarSrc)
	if helperSrc == "" {
		helperSrc = sidecarSrc
	}

	bundleChanged := false
	if needsBinarySync(sidecarSrc, mainBin) {
		if err := copyExecutableFile(sidecarSrc, mainBin); err != nil {
			return fmt.Errorf("install macOS browser engine binary: %w", err)
		}
		bundleChanged = true
	}

	if strings.TrimSpace(version) == "" {
		version = fmt.Sprintf("158.0.0.%d", EngineRevision)
	}
	mainPlist := fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>kephal-browser-engine</string>
  <key>CFBundleIdentifier</key><string>dev.kephal.browser-engine</string>
  <key>CFBundleName</key><string>Kephal Browser Engine</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>%s</string>
  <key>LSUIElement</key><true/>
</dict></plist>
`, version)
	if changed, err := writeFileIfChanged(filepath.Join(bundleDir, "Contents", "Info.plist"), []byte(mainPlist), 0o644); err != nil {
		return fmt.Errorf("write macOS browser engine Info.plist: %w", err)
	} else if changed {
		bundleChanged = true
	}

	frameworksDir := filepath.Join(bundleDir, "Contents", "Frameworks")
	for _, h := range darwinHelperSpecs {
		hName := "Kephal Browser Engine Helper" + h.suffix
		hApp := filepath.Join(frameworksDir, hName+".app")
		hBin := filepath.Join(hApp, "Contents", "MacOS", hName)
		helperChanged := false
		if needsBinarySync(helperSrc, hBin) {
			if err := copyExecutableFile(helperSrc, hBin); err != nil {
				return fmt.Errorf("install macOS browser helper %s: %w", hName, err)
			}
			helperChanged = true
		}
		hPlist := fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>%s</string>
  <key>CFBundleIdentifier</key><string>dev.kephal.browser-engine.%s</string>
  <key>CFBundleName</key><string>%s</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
`, hName, h.idSuffix, hName)
		if changed, err := writeFileIfChanged(filepath.Join(hApp, "Contents", "Info.plist"), []byte(hPlist), 0o644); err != nil {
			return fmt.Errorf("write macOS browser helper Info.plist: %w", err)
		} else if changed {
			helperChanged = true
		}
		if helperChanged {
			bundleChanged = true
			// Best-effort ad-hoc sign each Helper.app individually (never --deep over Spotify's CEF framework).
			_ = exec.Command("/usr/bin/xattr", "-dr", "com.apple.quarantine", hApp).Run()
			_ = exec.Command("/usr/bin/codesign", "--force", "--sign", "-", hApp).Run()
		}
	}

	if bundleChanged {
		_ = exec.Command("/usr/bin/xattr", "-dr", "com.apple.quarantine", bundleDir).Run()
		_ = exec.Command("/usr/bin/codesign", "--force", "--sign", "-", bundleDir).Run()
	}
	return nil
}
