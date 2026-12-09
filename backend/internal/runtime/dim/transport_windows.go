//go:build windows

package dim

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"

	"kephal/internal/platform"
)

const (
	volumeNameDOS     uint32        = 0x0
	errPipeNotFound   windows.Errno = 230
	errPipeBusy       windows.Errno = 231
)

// endpointForNativeHome computes the deterministic Windows Named Pipe path
// matching crates/dim-cli/src/client.rs:
//
//	\\.\pipe\dim-rust-<sha256("dimcode:" + canonical_native_home)[:32]>
func endpointForNativeHome(nativeHome string) (string, error) {
	canon, err := canonicalNativeHome(nativeHome)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte("dimcode:" + canon))
	hashHex := hex.EncodeToString(sum[:16])
	return `\\.\pipe\dim-rust-` + hashHex, nil
}

// canonicalNativeHome resolves nativeHome identically to Rust's
// std::fs::canonicalize (VOLUME_NAME_DOS produces the `\\?\C:\...` verbatim path).
func canonicalNativeHome(nativeHome string) (string, error) {
	abs, err := filepath.Abs(nativeHome)
	if err != nil {
		return "", err
	}
	if final, err := windowsFinalPath(abs); err == nil && final != "" {
		return final, nil
	}
	parent := filepath.Dir(abs)
	if finalParent, err := windowsFinalPath(parent); err == nil && finalParent != "" {
		return filepath.Join(finalParent, filepath.Base(abs)), nil
	}
	if !strings.HasPrefix(abs, `\\?\`) {
		if strings.HasPrefix(abs, `\\`) {
			return `\\?\UNC\` + strings.TrimPrefix(abs, `\\`), nil
		}
		return `\\?\` + abs, nil
	}
	return abs, nil
}

func windowsFinalPath(path string) (string, error) {
	p16, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return "", err
	}
	h, err := windows.CreateFile(
		p16,
		0,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_FLAG_BACKUP_SEMANTICS,
		0,
	)
	if err != nil {
		return "", err
	}
	defer windows.CloseHandle(h)

	buf := make([]uint16, 512)
	for {
		n, err := windows.GetFinalPathNameByHandle(h, &buf[0], uint32(len(buf)), volumeNameDOS)
		if err != nil {
			return "", err
		}
		if int(n) < len(buf) {
			return windows.UTF16ToString(buf[:n]), nil
		}
		buf = make([]uint16, n+1)
	}
}

func dialEndpoint(ctx context.Context, endpoint string) (net.Conn, error) {
	if !strings.HasPrefix(endpoint, `\\.\pipe\`) || len(endpoint) == len(`\\.\pipe\`) || strings.ContainsRune(endpoint, '\x00') {
		return nil, fmt.Errorf("invalid dim named pipe %q", endpoint)
	}
	deadline := time.Now().Add(5 * time.Second)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(deadline) {
		deadline = ctxDeadline
	}
	for {
		attemptTimeout := time.Until(deadline)
		if attemptTimeout <= 0 {
			attemptTimeout = time.Millisecond
		}
		dialCtx, cancel := context.WithTimeout(ctx, attemptTimeout)
		conn, err := winio.DialPipeContext(dialCtx, endpoint)
		cancel()
		if err == nil {
			return conn, nil
		}
		var errno syscall.Errno
		if (errors.As(err, &errno) && errno == errPipeBusy) && time.Now().Before(deadline) {
			timer := time.NewTimer(20 * time.Millisecond)
			select {
			case <-ctx.Done():
				timer.Stop()
				return nil, ctx.Err()
			case <-timer.C:
				continue
			}
		}
		return nil, err
	}
}

func isEndpointMissing(err error) bool {
	if err == nil {
		return false
	}
	if os.IsNotExist(err) {
		return true
	}
	var errno syscall.Errno
	if errors.As(err, &errno) {
		return errno == windows.ERROR_FILE_NOT_FOUND || errno == errPipeNotFound
	}
	return false
}

func ensurePrivateDir(dir string) error {
	return os.MkdirAll(dir, 0o700)
}

func openPrivateLogFile(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
}

func detachDaemonCmd(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	platform.Hide(cmd)
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.CreationFlags |= windows.CREATE_NEW_PROCESS_GROUP | windows.CREATE_NO_WINDOW
}

func daemonEndpointFlag() string {
	return "--pipe"
}
