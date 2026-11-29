//go:build !windows

package dim

import (
	"net"
	"path/filepath"
	"testing"
)

func listenTestEndpoint(t *testing.T, name string) (net.Listener, string) {
	t.Helper()
	ep := filepath.Join(t.TempDir(), name+".sock")
	ln, err := net.Listen("unix", ep)
	if err != nil {
		t.Fatalf("listen unix %s: %v", ep, err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	return ln, ep
}
