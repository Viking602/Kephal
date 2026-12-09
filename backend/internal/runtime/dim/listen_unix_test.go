//go:build !windows

package dim

import (
	"net"
	"os"
	"path/filepath"
	"testing"
)

func listenTestEndpoint(t *testing.T, _ string) (net.Listener, string) {
	t.Helper()
	dir, err := os.MkdirTemp("", "kephal-dim-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	ep := filepath.Join(dir, "rpc.sock")
	ln, err := net.Listen("unix", ep)
	if err != nil {
		t.Fatalf("listen unix %s: %v", ep, err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	return ln, ep
}
