//go:build darwin || linux

package terminal

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

type unixPTY struct {
	file   *os.File
	cmd    *exec.Cmd
	dev    uint64
	exited chan struct{}
	close  sync.Once
}

func startPTY(opts Options, size Size, osc7577Token string) (ptyProcess, error) {
	master, slave, err := openPTY()
	if err != nil {
		return nil, err
	}
	var dev uint64
	if info, serr := slave.Stat(); serr == nil {
		if st, ok := info.Sys().(*syscall.Stat_t); ok {
			dev = uint64(st.Rdev)
		}
	}
	defer slave.Close()
	cmd := exec.Command(opts.Command[0], opts.Command[1:]...)
	cmd.Dir = opts.Dir
	cmd.Env = buildPTYEnv(cmd.Environ(), opts, osc7577Token)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = slave, slave, slave
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	p := &unixPTY{file: master, cmd: cmd, dev: dev, exited: make(chan struct{})}
	if err := p.Resize(size); err != nil {
		master.Close()
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		master.Close()
		return nil, err
	}
	return p, nil
}

func (p *unixPTY) Read(b []byte) (int, error) {
	n, err := p.file.Read(b)
	// Linux returns EIO as the last slave descriptor is closed.
	if errors.Is(err, unix.EIO) || errors.Is(err, os.ErrClosed) {
		err = io.EOF
	}
	return n, err
}

func (p *unixPTY) Write(b []byte) (int, error) { return p.file.Write(b) }
func (p *unixPTY) ptyDev() uint64              { return p.dev }

func (p *unixPTY) shellPID() int {
	if p.cmd == nil || p.cmd.Process == nil {
		return 0
	}
	return p.cmd.Process.Pid
}

func (p *unixPTY) foregroundPGID() (int, bool) {
	rc, err := p.file.SyscallConn()
	if err != nil {
		return 0, false
	}
	var pgid int
	var ioctlErr error
	if cerr := rc.Control(func(fd uintptr) {
		pgid, ioctlErr = unix.IoctlGetInt(int(fd), unix.TIOCGPGRP)
	}); cerr != nil || ioctlErr != nil || pgid <= 0 {
		return 0, false
	}
	return pgid, true
}

func (p *unixPTY) Resize(s Size) error {
	rc, err := p.file.SyscallConn()
	if err != nil {
		return err
	}
	var ioctlErr error
	err = rc.Control(func(fd uintptr) {
		ioctlErr = unix.IoctlSetWinsize(int(fd), unix.TIOCSWINSZ, &unix.Winsize{
			Col: uint16(s.Cols), Row: uint16(s.Rows),
			Xpixel: uint16(s.Cols * s.CellWidth), Ypixel: uint16(s.Rows * s.CellHeight),
		})
	})
	return errors.Join(err, ioctlErr)
}

func (p *unixPTY) Wait() int {
	err := p.cmd.Wait()
	close(p.exited)
	var exited *exec.ExitError
	if errors.As(err, &exited) {
		if ws, ok := exited.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
			return 128 + int(ws.Signal())
		}
		return exited.ExitCode()
	}
	if err != nil {
		return -1
	}
	return 0
}

func (p *unixPTY) Close() error {
	var err error
	p.close.Do(func() {
		err = p.file.Close()
		// Closing the master hangs up the session. Reap shells that ignore it.
		select {
		case <-p.exited:
		default:
			go func() {
				timer := time.NewTimer(750 * time.Millisecond)
				defer timer.Stop()
				select {
				case <-p.exited:
				case <-timer.C:
					_ = p.cmd.Process.Kill()
				}
			}()
		}
	})
	return err
}
