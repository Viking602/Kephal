//go:build windows

package platform

import (
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

var childPipeSeq atomic.Uint64

// The child inherits a synchronous file handle. The parent's overlapped handle
// can be closed while a read or write is pending, even if another child keeps
// the far end of the pipe open.
func OpenChildOutputPipe() (io.ReadCloser, *os.File, error) {
	return openChildPipe(windows.GENERIC_WRITE)
}

func OpenChildInputPipe() (io.WriteCloser, *os.File, error) {
	return openChildPipe(windows.GENERIC_READ)
}

func openChildPipe(access uint32) (net.Conn, *os.File, error) {
	user, uerr := windows.GetCurrentProcessToken().GetTokenUser()
	if uerr != nil {
		return nil, nil, uerr
	}
	sid := user.User.Sid.String()
	name := fmt.Sprintf(`\\.\pipe\kephal-stdio-%d-%d`, os.Getpid(), childPipeSeq.Add(1))
	ln, lerr := winio.ListenPipe(name, &winio.PipeConfig{
		SecurityDescriptor: "D:P(A;;GA;;;" + sid + ")",
		InputBufferSize:    64 * 1024,
		OutputBufferSize:   64 * 1024,
	})
	if lerr != nil {
		return nil, nil, lerr
	}
	defer ln.Close()

	type acceptRes struct {
		conn net.Conn
		err  error
	}
	accepted := make(chan acceptRes, 1)
	go func() {
		c, aerr := ln.Accept()
		accepted <- acceptRes{conn: c, err: aerr}
	}()

	name16, perr := syscall.UTF16PtrFromString(name)
	if perr != nil {
		return nil, nil, perr
	}
	// os/exec passes the selected child handle to CreateProcess.
	// The listener only opens an available instance once Accept starts.
	deadline := time.NewTimer(time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(time.Millisecond)
	defer tick.Stop()
	for {
		handle, err := windows.CreateFile(name16, access, 0, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
		if err == nil {
			res := <-accepted
			if res.err != nil {
				_ = windows.CloseHandle(handle)
				return nil, nil, res.err
			}
			return res.conn, os.NewFile(uintptr(handle), name), nil
		}
		if !errors.Is(err, windows.ERROR_PIPE_BUSY) {
			return nil, nil, err
		}
		select {
		case <-tick.C:
		case <-deadline.C:
			return nil, nil, err
		}
	}
}
