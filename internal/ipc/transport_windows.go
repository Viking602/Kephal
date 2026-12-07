package ipc

import (
	"context"
	"net"
	"strings"

	"kephal/internal/domain"
	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

func pipePath(dir string) (string, string, error) {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return "", "", err
	}
	sid := user.User.Sid.String()
	key := domain.Digest([]byte(sid + "/" + strings.ToLower(dir)))
	return `\\.\pipe\kephal-` + key[:28], sid, nil
}

func Listen(dir string) (net.Listener, error) {
	path, sid, err := pipePath(dir)
	if err != nil {
		return nil, err
	}
	return winio.ListenPipe(path, &winio.PipeConfig{
		SecurityDescriptor: "D:P(A;;GA;;;" + sid + ")",
		InputBufferSize:    64 * 1024,
		OutputBufferSize:   256 * 1024,
	})
}

func dial(ctx context.Context, dir string) (net.Conn, error) {
	path, _, err := pipePath(dir)
	if err != nil {
		return nil, err
	}
	return winio.DialPipeContext(ctx, path)
}

// SocketDir is empty on Windows: the daemon listens on a named pipe.
func SocketDir(dir string) string { return "" }
