//go:build darwin

package browser

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"

	"vortex/internal/domain"
)

const (
	EngineBundleName = "Vortex Browser Engine.app"
	EngineBinRel     = "Contents/MacOS/vortex-browser-engine"
)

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
