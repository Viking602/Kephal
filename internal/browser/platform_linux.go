//go:build linux

package browser

import (
	"fmt"
	"os"
	"path/filepath"

	"vortex/internal/domain"
)

const (
	EngineBundleName = "Vortex Browser Engine"
	EngineBinRel     = "vortex-browser-engine"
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
