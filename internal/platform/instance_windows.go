//go:build windows

package platform

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net"
	"path/filepath"
	"strings"
	"time"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

var (
	instUser32DLL                = windows.NewLazySystemDLL("user32.dll")
	procAllowSetForegroundWindow = instUser32DLL.NewProc("AllowSetForegroundWindow")
	procIsIconic                 = instUser32DLL.NewProc("IsIconic")
	procShowWindow               = instUser32DLL.NewProc("ShowWindow")
	procSetForegroundWindow      = instUser32DLL.NewProc("SetForegroundWindow")
	procBringWindowToTop         = instUser32DLL.NewProc("BringWindowToTop")
)

const swRestore = 9

func instancePipePath(dataDir string) (string, string, error) {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return "", "", err
	}
	sid := user.User.Sid.String()
	clean := strings.ToLower(filepath.Clean(dataDir))
	sum := sha256.Sum256([]byte(sid + "/gui/" + clean))
	return `\\.\pipe\kephal-gui-` + hex.EncodeToString(sum[:14]), sid, nil
}

func listenInstanceActivate(dataDir string) (net.Listener, func(), error) {
	pipe, sid, err := instancePipePath(dataDir)
	if err != nil {
		return nil, nil, err
	}
	ln, err := winio.ListenPipe(pipe, &winio.PipeConfig{
		SecurityDescriptor: "D:P(A;;GA;;;" + sid + ")",
	})
	if err != nil {
		return nil, nil, err
	}
	return ln, nil, nil
}

func dialInstanceActivate(dataDir string, timeout time.Duration) (net.Conn, error) {
	pipe, _, err := instancePipePath(dataDir)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return winio.DialPipeContext(ctx, pipe)
}

func isLockHeldError(err error) bool {
	return errors.Is(err, windows.ERROR_LOCK_VIOLATION) || errors.Is(err, windows.ERROR_SHARING_VIOLATION)
}

func allowForegroundActivation(pid uint32) {
	if pid == 0 || procAllowSetForegroundWindow.Find() != nil {
		return
	}
	_, _, _ = procAllowSetForegroundWindow.Call(uintptr(pid))
}

// BringWindowToFront restores a minimized Win32 window and brings it to the foreground.
func BringWindowToFront(hwnd uintptr) {
	if hwnd == 0 {
		return
	}
	if procIsIconic.Find() == nil && procShowWindow.Find() == nil {
		if r, _, _ := procIsIconic.Call(hwnd); r != 0 {
			_, _, _ = procShowWindow.Call(hwnd, swRestore)
		}
	}
	if procBringWindowToTop.Find() == nil {
		_, _, _ = procBringWindowToTop.Call(hwnd)
	}
	if procSetForegroundWindow.Find() == nil {
		_, _, _ = procSetForegroundWindow.Call(hwnd)
	}
}
