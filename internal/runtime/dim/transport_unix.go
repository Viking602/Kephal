//go:build !windows

package dim

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"
)

func endpointForNativeHome(nativeHome string) (string, error) {
	canon, err := canonicalNativeHome(nativeHome)
	if err != nil {
		return "", err
	}
	return filepath.Join(canon, "daemon.sock"), nil
}

func canonicalNativeHome(nativeHome string) (string, error) {
	abs, err := filepath.Abs(nativeHome)
	if err != nil {
		return "", err
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil && resolved != "" {
		return resolved, nil
	}
	parent := filepath.Dir(abs)
	if resolvedParent, err := filepath.EvalSymlinks(parent); err == nil && resolvedParent != "" {
		return filepath.Join(resolvedParent, filepath.Base(abs)), nil
	}
	return abs, nil
}

func dialEndpoint(ctx context.Context, endpoint string) (net.Conn, error) {
	d := &net.Dialer{Timeout: 3 * time.Second}
	return d.DialContext(ctx, "unix", endpoint)
}

func isEndpointMissing(err error) bool {
	if err == nil {
		return false
	}
	return os.IsNotExist(err) ||
		errors.Is(err, syscall.ENOENT) ||
		errors.Is(err, syscall.ECONNREFUSED)
}

func ensurePrivateDir(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return fmt.Errorf("dim home directory %q must be a real directory, not a symlink", dir)
	}
	if info.Mode().Perm()&0o077 != 0 {
		return fmt.Errorf("dim home directory %q must be private (0700)", dir)
	}
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		if int(st.Uid) != os.Geteuid() {
			return fmt.Errorf("dim home directory %q must be owned by current user", dir)
		}
	}
	return nil
}

func openPrivateLogFile(path string) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, err
	}
	info, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		f.Close()
		return nil, fmt.Errorf("dim daemon log %q must be a regular 0600 file", path)
	}
	if st, ok := info.Sys().(*syscall.Stat_t); ok && int(st.Uid) != os.Geteuid() {
		f.Close()
		return nil, fmt.Errorf("dim daemon log %q must be owned by current user", path)
	}
	return f, nil
}

func detachDaemonCmd(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.Setsid = true
}

func daemonEndpointFlag() string {
	return "--unix"
}
