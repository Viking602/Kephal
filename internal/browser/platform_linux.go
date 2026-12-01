//go:build linux

package browser

import (
	"fmt"
	"os"
	"path/filepath"

	"kephal/internal/domain"
)

const (
	EngineBundleName       = "Kephal Browser Engine"
	LegacyEngineBundleName = "Vortex Browser Engine"
	EngineBinRel           = "kephal-browser-engine"
	LegacyEngineBinRel     = "vortex-browser-engine"
)

// EngineSocketPath returns a short private AF_UNIX socket path for Linux.
func EngineSocketPath(dataDir string) string {
	key := domain.Digest([]byte(dataDir))
	return filepath.Join("/tmp", fmt.Sprintf("vortex-%d", os.Getuid()), "br-"+key[:20]+".sock")
}

// VerifyEngineTrust on Linux relies on the SHA-256 archive digest verified during install.
func VerifyEngineTrust(bundleDir, expectedTeam string) error {
	_ = bundleDir
	_ = expectedTeam
	return nil
}

func prepareInstalledEngineBundle(bundleDir, version, enginesRoot string) error {
	_ = bundleDir
	_ = version
	_ = enginesRoot
	return nil
}

func platformExtraEnv(bundleDir string) []string {
	_ = bundleDir
	return nil
}
