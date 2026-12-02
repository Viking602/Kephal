package terminal

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
)

type windowsPTY struct {
	mu      sync.Mutex
	console windows.Handle
	process windows.Handle
	input   *os.File
	output  *os.File
	drained chan struct{}
	exited  chan struct{}
	read    sync.Once
}

var (
	consoleDLL                = windows.NewLazySystemDLL("kernel32.dll")
	systemCreatePseudoConsole = consoleDLL.NewProc("CreatePseudoConsole")
	updateConsoleAttribute    = consoleDLL.NewProc("UpdateProcThreadAttribute")
)

func startPTY(opts Options, s Size) (ptyProcess, error) {
	if err := systemCreatePseudoConsole.Find(); err != nil {
		return nil, fmt.Errorf("Windows ConPTY is unavailable: %w", err)
	}
	path, err := exec.LookPath(opts.Command[0])
	if err != nil {
		return nil, err
	}
	exe, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	args, err := windows.UTF16PtrFromString(windows.ComposeCommandLine(append([]string{path}, opts.Command[1:]...)))
	if err != nil {
		return nil, err
	}
	var dir *uint16
	if opts.Dir != "" {
		dir, err = windows.UTF16PtrFromString(opts.Dir)
		if err != nil {
			return nil, err
		}
	}
	env, err := makeEnvironment(opts)
	if err != nil {
		return nil, err
	}
	var inRead, inWrite, outRead, outWrite windows.Handle
	if err := windows.CreatePipe(&inRead, &inWrite, nil, 0); err != nil {
		return nil, err
	}
	defer windows.CloseHandle(inRead)
	if err := windows.CreatePipe(&outRead, &outWrite, nil, 0); err != nil {
		windows.CloseHandle(inWrite)
		return nil, err
	}
	defer windows.CloseHandle(outWrite)
	p := &windowsPTY{
		input:   os.NewFile(uintptr(inWrite), "pty-input"),
		output:  os.NewFile(uintptr(outRead), "pty-output"),
		drained: make(chan struct{}),
		exited:  make(chan struct{}),
	}
	ok := false
	defer func() {
		if !ok {
			p.input.Close()
			p.output.Close()
			if p.console != 0 {
				go windows.ClosePseudoConsole(p.console)
			}
		}
	}()
	if err := windows.CreatePseudoConsole(coord(s), inRead, outWrite, 0, &p.console); err != nil {
		return nil, fmt.Errorf("CreatePseudoConsole: %w", err)
	}
	attrs, err := windows.NewProcThreadAttributeList(1)
	if err != nil {
		return nil, err
	}
	defer attrs.Delete()
	if err := setConsoleAttribute(attrs, p.console); err != nil {
		return nil, err
	}
	si := windows.StartupInfoEx{ProcThreadAttributeList: attrs.List()}
	si.Cb = uint32(unsafe.Sizeof(si))
	// Null standard handles let ConPTY provide its console handles even when the
	// parent process has redirected stdin or stdout.
	si.Flags = windows.STARTF_USESTDHANDLES
	var pi windows.ProcessInformation
	if err := windows.CreateProcess(exe, args, nil, nil, false,
		windows.EXTENDED_STARTUPINFO_PRESENT|windows.CREATE_UNICODE_ENVIRONMENT,
		&env[0], dir, &si.StartupInfo, &pi); err != nil {
		return nil, err
	}
	windows.CloseHandle(pi.Thread)
	p.process = pi.Process
	ok = true
	return p, nil
}

// The attribute takes the opaque HPCON value, not an address in Go memory.
func setConsoleAttribute(attrs *windows.ProcThreadAttributeListContainer, console windows.Handle) error {
	ok, _, err := updateConsoleAttribute.Call(uintptr(unsafe.Pointer(attrs.List())), 0,
		windows.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, uintptr(console), unsafe.Sizeof(console), 0, 0)
	if ok == 0 {
		return fmt.Errorf("UpdateProcThreadAttribute: %w", err)
	}
	return nil
}

func makeEnvironment(opts Options) ([]uint16, error) {
	env := make(map[string]string)
	for _, entry := range append(os.Environ(), terminalEnv(opts)...) {
		if strings.IndexByte(entry, 0) >= 0 {
			return nil, errors.New("terminal environment contains a NUL")
		}
		// Names starting with '=' encode Windows per-drive working directories.
		i := strings.IndexByte(entry[min(len(entry), 1):], '=')
		if i >= 0 {
			env[strings.ToUpper(entry[:i+1])] = entry
		}
	}
	names := make([]string, 0, len(env))
	for name := range env {
		names = append(names, name)
	}
	sort.Strings(names)
	var block strings.Builder
	for _, name := range names {
		block.WriteString(env[name])
		block.WriteByte(0)
	}
	if block.Len() == 0 {
		block.WriteByte(0)
	}
	block.WriteByte(0)
	return utf16.Encode([]rune(block.String())), nil
}

func coord(s Size) windows.Coord { return windows.Coord{X: int16(s.Cols), Y: int16(s.Rows)} }

func (p *windowsPTY) Read(b []byte) (int, error) {
	n, err := p.output.Read(b)
	if err != nil {
		p.read.Do(func() { close(p.drained) })
	}
	return n, err
}
func (p *windowsPTY) Write(b []byte) (int, error) { return p.input.Write(b) }

func (p *windowsPTY) Resize(s Size) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.console == 0 {
		return os.ErrClosed
	}
	return windows.ResizePseudoConsole(p.console, coord(s))
}

func (p *windowsPTY) Wait() int {
	process := p.process
	defer func() {
		p.mu.Lock()
		windows.CloseHandle(process)
		p.process = 0
		p.mu.Unlock()
		close(p.exited)
		_ = p.Close()
	}()
	if _, err := windows.WaitForSingleObject(process, windows.INFINITE); err != nil {
		return -1
	}
	var code uint32
	if err := windows.GetExitCodeProcess(process, &code); err != nil {
		return -1
	}
	return int(code)
}

func (p *windowsPTY) Close() error {
	p.mu.Lock()
	console := p.console
	p.console = 0
	p.mu.Unlock()
	if console != 0 {
		go p.input.Close()
		// Older Windows versions wait for the output reader during close.
		go func() {
			windows.ClosePseudoConsole(console)
			timer := time.NewTimer(time.Second)
			defer timer.Stop()
			select {
			case <-p.drained:
			case <-timer.C:
			}
			p.output.Close()
		}()
		// A console process still starting can miss ConPTY's close notification.
		go func() {
			timer := time.NewTimer(time.Second)
			defer timer.Stop()
			select {
			case <-p.exited:
				return
			case <-timer.C:
			}
			p.mu.Lock()
			if p.process != 0 {
				_ = windows.TerminateProcess(p.process, 1)
			}
			p.mu.Unlock()
		}()
	}
	return nil
}
