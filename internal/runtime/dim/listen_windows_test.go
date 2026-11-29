//go:build windows

package dim

import (
	"fmt"
	"net"
	"sync/atomic"
	"testing"

	"github.com/Microsoft/go-winio"
)

var testPipeSeq atomic.Int64

func listenTestEndpoint(t *testing.T, name string) (net.Listener, string) {
	t.Helper()
	ep := fmt.Sprintf(`\\.\pipe\vortex-dim-test-%s-%d`, name, testPipeSeq.Add(1))
	ln, err := winio.ListenPipe(ep, &winio.PipeConfig{
		SecurityDescriptor: "",
		MessageMode:        false,
		InputBufferSize:    65536,
		OutputBufferSize:   65536,
	})
	if err != nil {
		t.Fatalf("listen pipe %s: %v", ep, err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	return ln, ep
}
