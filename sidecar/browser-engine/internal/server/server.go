package server

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"time"

	"vortex-browser-engine/internal/engine"
	"vortex-browser-engine/internal/output"
	"vortex-browser-engine/internal/platform"
	"vortex-browser-engine/internal/wire"
)

const (
	defaultReconnectGrace = 15 * time.Second
	defaultEmptyGrace     = 60 * time.Second
	maxLineBytes          = 32 * 1024 * 1024
	maxEventsPerTurn      = 64
	awakeActivePump       = 2 * time.Millisecond
	awakeIdlePump         = 16 * time.Millisecond
	activeBurstWindow     = 500 * time.Millisecond
	idlePump              = 50 * time.Millisecond
	frameRetryDelay       = 2 * time.Millisecond
)

type Options struct {
	SocketPath     string
	ProfileDir     string
	Language       string
	ReconnectGrace time.Duration
	EmptyGrace     time.Duration
	BackendFactory engine.Factory
	OnListening    func()
	// InProcess keeps the CEF server alive for the host process lifetime
	// (disabling ReconnectGrace and EmptyGrace exits because CEF can only be
	// initialized once per OS process) until StopCh is closed or a shutdown
	// command is received.
	InProcess bool
	StopCh    <-chan struct{}
}

type eventKind uint8

const (
	evConnected eventKind = iota
	evDisconnected
	evHost
	evPump
)

type loopEvent struct {
	kind     eventKind
	clientID uint64
	conn     net.Conn
	msg      wire.HostMsg
	delayMs  int64
}

// Run binds the private AF_UNIX socket, signals readiness ("listening\n"),
// pumps engine work without busy-polling, and enforces the 15s reconnect grace
// and 60s empty idle exit lifecycle.
func Run(opts Options) error {
	// CEF requires cef_initialize, cef_do_message_loop_work, browser calls, and
	// cef_shutdown to run on the same dedicated OS thread.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	if opts.ReconnectGrace <= 0 {
		opts.ReconnectGrace = defaultReconnectGrace
	}
	if opts.EmptyGrace <= 0 {
		opts.EmptyGrace = defaultEmptyGrace
	}
	if opts.BackendFactory == nil {
		if opts.Language == "" {
			opts.Language = os.Getenv("VORTEX_BROWSER_LANGUAGE")
		}
		opts.BackendFactory = engine.DefaultFactory(opts.Language)
	}

	cleanupProc := platform.InitProcess()
	defer cleanupProc()

	if dir := filepath.Dir(opts.SocketPath); dir != "" {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return fmt.Errorf("mkdir socket dir: %w", err)
		}
		platform.EnsurePrivateDir(dir)
	}
	_ = os.Remove(opts.SocketPath)

	ln, err := net.Listen("unix", opts.SocketPath)
	if err != nil {
		return fmt.Errorf("listen unix %q: %w", opts.SocketPath, err)
	}
	defer func() {
		_ = ln.Close()
		_ = os.Remove(opts.SocketPath)
	}()

	hub := output.NewHub()
	events := make(chan loopEvent, 1024)
	wakePump := func(delayMs int64) {
		select {
		case events <- loopEvent{kind: evPump, delayMs: delayMs}:
		default:
		}
	}

	backend := opts.BackendFactory(opts.ProfileDir, hub, wakePump)
	if err := backend.Start(); err != nil {
		return fmt.Errorf("start browser backend: %w", err)
	}
	defer backend.Close()

	if opts.OnListening != nil {
		opts.OnListening()
	}

	// Accept loop for simultaneous Daemon ("control") and GUI ("surface") clients.
	var nextClientID atomic.Uint64
	go func() {
		for {
			conn, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			cid := nextClientID.Add(1)
			events <- loopEvent{kind: evConnected, clientID: cid, conn: conn}
			go readClientLoop(cid, conn, events)
		}
	}()

	var (
		noClientsSince = time.Now()
		emptySince     = time.Now()
		nextPump       = time.Now()
		activeUntil    = time.Now().Add(activeBurstWindow)
	)

	timer := time.NewTimer(awakeActivePump)
	defer timer.Stop()
	batch := make([]loopEvent, 0, maxEventsPerTurn)

	for {
		if opts.StopCh != nil {
			select {
			case <-opts.StopCh:
				return nil
			default:
			}
		}
		now := time.Now()
		if !opts.InProcess {
			if hub.HasClients() {
				noClientsSince = time.Time{}
			} else {
				if noClientsSince.IsZero() {
					noClientsSince = now
				}
				if now.Sub(noClientsSince) >= opts.ReconnectGrace {
					return nil
				}
			}

			if !backend.IsEmpty() {
				emptySince = time.Time{}
			} else {
				if emptySince.IsZero() {
					emptySince = now
				}
				if now.Sub(emptySince) >= opts.EmptyGrace {
					return nil
				}
			}
		}

		backend.PollFrames()
		baseDelay := idlePump
		if backend.HasAwakeTabs() {
			if now.Before(activeUntil) {
				baseDelay = awakeActivePump
			} else {
				baseDelay = awakeIdlePump
			}
		}
		delay := baseDelay
		if backend.WaitsForTexture() && frameRetryDelay < delay {
			delay = frameRetryDelay
		}
		if d := time.Until(nextPump); d < delay {
			if d < 0 {
				delay = 0
			} else {
				delay = d
			}
		}
		if delay == 0 {
			backend.PumpWork()
			nextPump = time.Now().Add(baseDelay)
			delay = baseDelay
			if backend.WaitsForTexture() && frameRetryDelay < delay {
				delay = frameRetryDelay
			}
		}

		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timer.Reset(delay)

		select {
		case <-opts.StopCh:
			return nil
		case ev := <-events:
			batch = append(batch[:0], ev)
		drain:
			for len(batch) < maxEventsPerTurn {
				select {
				case more := <-events:
					batch = append(batch, more)
				default:
					break drain
				}
			}
			batch = coalesceLoopEvents(batch)
			for _, item := range batch {
				if item.kind == evHost || (item.kind == evPump && item.delayMs <= 4) {
					activeUntil = time.Now().Add(activeBurstWindow)
				}
				if !dispatch(item, hub, backend, &nextPump) {
					return nil
				}
			}
		case <-timer.C:
			backend.PollFrames()
			backend.PumpWork()
			nextPump = time.Now().Add(baseDelay)
		}
	}
}

func coalesceLoopEvents(in []loopEvent) []loopEvent {
	out := in[:0]
	for _, ev := range in {
		if len(out) > 0 && ev.kind == evHost {
			prev := &out[len(out)-1]
			if prev.kind == evHost && prev.clientID == ev.clientID && prev.msg.TabID == ev.msg.TabID && prev.msg.Type == ev.msg.Type {
				switch ev.msg.Type {
				case "mouse_move":
					if prev.msg.Mods == ev.msg.Mods && !prev.msg.Leave && !ev.msg.Leave {
						prev.msg.X = ev.msg.X
						prev.msg.Y = ev.msg.Y
						continue
					}
				case "wheel":
					if prev.msg.Mods == ev.msg.Mods && prev.msg.Precise == ev.msg.Precise {
						prev.msg.DX += ev.msg.DX
						prev.msg.DY += ev.msg.DY
						prev.msg.X = ev.msg.X
						prev.msg.Y = ev.msg.Y
						continue
					}
				case "resize":
					prev.msg = ev.msg
					continue
				}
			}
		}
		out = append(out, ev)
	}
	return out
}

func dispatch(ev loopEvent, hub *output.Hub, backend engine.Backend, nextPump *time.Time) bool {
	switch ev.kind {
	case evConnected:
		hub.Add(ev.clientID, ev.conn)
		return true
	case evDisconnected:
		hub.Remove(ev.clientID)
		return true
	case evHost:
		*nextPump = time.Now()
		return backend.Handle(ev.clientID, ev.msg)
	case evPump:
		t := time.Now()
		if ev.delayMs > 0 {
			t = t.Add(time.Duration(ev.delayMs) * time.Millisecond)
		}
		if t.Before(*nextPump) {
			*nextPump = t
		}
		return true
	default:
		return true
	}
}

func readClientLoop(cid uint64, conn net.Conn, events chan<- loopEvent) {
	defer func() {
		_ = conn.Close()
		events <- loopEvent{kind: evDisconnected, clientID: cid}
	}()
	sc := bufio.NewScanner(conn)
	sc.Buffer(make([]byte, 64*1024), maxLineBytes)
	for sc.Scan() {
		line := sc.Bytes()
		if len(line) == 0 {
			continue
		}
		var msg wire.HostMsg
		if err := json.Unmarshal(line, &msg); err != nil {
			continue
		}
		events <- loopEvent{kind: evHost, clientID: cid, msg: msg}
	}
}
