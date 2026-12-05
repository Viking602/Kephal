package platform

import (
	"bufio"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type activateAck struct {
	PID  uint32  `json:"pid"`
	HWND uintptr `json:"hwnd,omitempty"`
}

// SingleInstance guards a Kephal GUI edition (isolated by dataDir) so at most
// one main GUI process runs per edition (e.g. one Release in ~/.kephal and one
// DEV in ~/.kephal-dev). A secondary launch signals the active instance over a
// private local endpoint so the existing window restores and comes to the front.
type SingleInstance struct {
	lockFile *os.File
	ln       net.Listener
	cleanup  func()

	mu         sync.Mutex
	onActivate func()
	hwnd       uintptr
	closed     bool
}

// AcquireSingleInstance attempts to claim exclusive GUI ownership of dataDir.
// Returns (guard, true, nil) when this process is the primary instance, or
// (nil, false, nil) when another GUI instance already owns dataDir.
func AcquireSingleInstance(dataDir string) (*SingleInstance, bool, error) {
	if err := os.MkdirAll(dataDir, 0700); err != nil {
		return nil, false, err
	}
	lockPath := filepath.Join(dataDir, "gui.lock")
	lockFile, err := Lock(lockPath)
	if err != nil {
		if isLockHeldError(err) {
			return nil, false, nil
		}
		return nil, false, err
	}
	ln, cleanup, lerr := listenInstanceActivate(dataDir)
	si := &SingleInstance{
		lockFile: lockFile,
		ln:       ln,
		cleanup:  cleanup,
	}
	if lerr == nil && ln != nil {
		go si.serveActivate(ln)
	}
	return si, true, nil
}

// SetWindow registers the native main window handle and activation callback
// invoked whenever a secondary launch of the same edition requests focus.
func (s *SingleInstance) SetWindow(hwnd uintptr, onActivate func()) {
	if s == nil {
		return
	}
	s.mu.Lock()
	s.hwnd = hwnd
	s.onActivate = onActivate
	s.mu.Unlock()
}

// Close releases the activation endpoint and exclusive GUI lock.
func (s *SingleInstance) Close() {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	ln := s.ln
	s.ln = nil
	cleanup := s.cleanup
	s.cleanup = nil
	lockFile := s.lockFile
	s.lockFile = nil
	s.mu.Unlock()

	if ln != nil {
		_ = ln.Close()
	}
	if cleanup != nil {
		cleanup()
	}
	if lockFile != nil {
		_ = lockFile.Close()
	}
}

func (s *SingleInstance) serveActivate(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go s.handleActivateConn(conn)
	}
}

func (s *SingleInstance) handleActivateConn(conn net.Conn) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(2 * time.Second))

	s.mu.Lock()
	ack := activateAck{PID: uint32(os.Getpid()), HWND: s.hwnd}
	cb := s.onActivate
	s.mu.Unlock()

	// Send our PID/HWND first so a secondary Windows process (which owns the
	// foreground activation right from user launch) can grant us permission via
	// AllowSetForegroundWindow before we raise our window.
	if b, err := json.Marshal(ack); err == nil {
		_, _ = conn.Write(append(b, '\n'))
	}
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil && !errors.Is(err, os.ErrClosed) {
		return
	}
	if strings.TrimSpace(line) == "activate" && cb != nil {
		cb()
	}
}

// ActivateExistingInstance wakes the already-running GUI instance owning dataDir
// so its window restores from minimized state and moves to the foreground.
func ActivateExistingInstance(dataDir string) bool {
	conn, err := dialInstanceActivate(dataDir, 800*time.Millisecond)
	if err != nil {
		return false
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(1500 * time.Millisecond))

	line, err := bufio.NewReader(conn).ReadString('\n')
	if err == nil {
		var ack activateAck
		if json.Unmarshal([]byte(strings.TrimSpace(line)), &ack) == nil && ack.PID != 0 {
			allowForegroundActivation(ack.PID)
		}
	}
	_, err = conn.Write([]byte("activate\n"))
	return err == nil
}
