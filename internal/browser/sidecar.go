package browser

import (
	"bufio"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"image"
	"io"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/platform"
)

const (
	maxWireLineBytes = 32 * 1024 * 1024 // 32 MiB cap matching opencode-rune
	listenTimeout    = 45 * time.Second
	connectDeadline  = 25 * time.Second
	answerDeadline   = 6 * time.Second
)

var (
	errSidecarClosed  = errors.New("browser engine connection closed")
	errSidecarBacklog = errors.New("browser engine outbox saturated")
)

// SidecarCallbacks receives asynchronous messages pushed by the CEF engine.
type SidecarCallbacks struct {
	OnReady       func(msg EngineMsg)
	OnMessage     func(msg EngineMsg)
	OnFrame       func(tabID uint64, frameID uint64, img *image.RGBA, release func())
	OnFrameScaled func(tabID uint64, frameID uint64, scale float32, img *image.RGBA, release func())
	OnTexture     func(tabID uint64, scale float32, frame TextureFrame, release func())
	OnCursor      func(tabID uint64, cursor CursorKind)
	OnDisconnect  func(err error)
	OnHungChanged func(hung bool)
}

// SidecarConn manages one AF_UNIX NDJSON connection (either Daemon control-plane or
// GUI direct data-plane) plus optional owned child process and per-tab SHM pools.
type SidecarConn struct {
	sockPath string
	role     string // "control" | "surface"
	cb       SidecarCallbacks

	mu       sync.Mutex
	conn     net.Conn
	proc     *platform.Process
	outbox   chan HostMsg
	closed   bool
	ready    bool
	hung     bool
	shmPools map[uint64]*ShmPool
	// Per-tab Go-heap recycled RGBA frame buffers so UI/GPU bitmaps never hold
	// pointers into OS-mapped SHM memory (preventing UnmapViewOfFile access violations).
	frameBufs map[uint64][]*image.RGBA
	texture   *textureReceiver

	awaitMu   sync.Mutex
	awaiting  bool
	awaitAt   time.Time
	awaitWake chan struct{}

	doneOnce sync.Once
	done     chan struct{}
	overload atomic.Bool
	seq      atomic.Uint64
}

// DialSidecar connects directly to an already-listening CEF sidecar AF_UNIX socket.
// Used both for Daemon reconnects (within 15s grace) and GUI direct surface connections.
func DialSidecar(ctx context.Context, sockPath, role string, cb SidecarCallbacks) (*SidecarConn, error) {
	sc, err := dialSidecar(ctx, sockPath, role, cb)
	if err == nil {
		sc.startLoops()
	}
	return sc, err
}

func dialSidecar(ctx context.Context, sockPath, role string, cb SidecarCallbacks) (*SidecarConn, error) {
	var d net.Dialer
	conn, err := d.DialContext(ctx, "unix", sockPath)
	if err != nil {
		return nil, err
	}
	return newSidecarConn(sockPath, role, conn, nil, cb), nil
}

// SpawnAndAttachSidecar starts the out-of-process browser engine sidecar binary,
// waits for its "listening\n" stdout line, and connects over the private AF_UNIX socket.
func SpawnAndAttachSidecar(ctx context.Context, binPath, sockPath, profileDir string, cb SidecarCallbacks) (*SidecarConn, error) {
	return SpawnAndAttachSidecarWithArgs(ctx, binPath, nil, nil, sockPath, profileDir, cb)
}

// SpawnAndAttachSidecarWithArgs starts a browser engine executable with optional
// subcommand args (e.g. "browser-engine") and extra environment variables.
func SpawnAndAttachSidecarWithArgs(ctx context.Context, binPath string, extraArgs, extraEnv []string, sockPath, profileDir string, cb SidecarCallbacks) (*SidecarConn, error) {
	sc, err := spawnSidecar(ctx, binPath, extraArgs, extraEnv, sockPath, profileDir, cb)
	if err == nil {
		sc.startLoops()
	}
	return sc, err
}

func spawnSidecar(ctx context.Context, binPath string, extraArgs, extraEnv []string, sockPath, profileDir string, cb SidecarCallbacks) (*SidecarConn, error) {
	if err := os.MkdirAll(filepath.Dir(sockPath), 0700); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(profileDir, 0700); err != nil {
		return nil, err
	}
	_ = os.Remove(sockPath)

	args := make([]string, 0, len(extraArgs)+4)
	args = append(args, extraArgs...)
	args = append(args, "--socket", sockPath, "--profile", profileDir)
	cmd := exec.Command(binPath, args...)
	cmd.Env = append(os.Environ(), "KEPHAL_BROWSER_PROFILE="+profileDir)
	cmd.Env = append(cmd.Env, extraEnv...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	proc, err := platform.Start(cmd)
	if err != nil {
		return nil, fmt.Errorf("start browser engine: %w", err)
	}

	heard := make(chan bool, 1)
	go func() {
		defer proc.Wait()
		r := bufio.NewReader(stdout)
		line, rerr := r.ReadSlice('\n')
		ok := rerr == nil && strings.TrimSpace(string(line)) == "listening"
		heard <- ok
		if ok {
			_, _ = io.Copy(io.Discard, r)
		}
	}()

	timer := time.NewTimer(listenTimeout)
	defer timer.Stop()
	select {
	case ok := <-heard:
		if !ok {
			proc.Stop()
			return nil, errors.New("browser engine exited before opening its IPC socket")
		}
	case <-timer.C:
		proc.Stop()
		return nil, errors.New("browser engine timed out waiting to listen")
	case <-ctx.Done():
		proc.Stop()
		return nil, ctx.Err()
	}

	var d net.Dialer
	conn, err := d.DialContext(ctx, "unix", sockPath)
	if err != nil {
		proc.Stop()
		return nil, fmt.Errorf("connect browser engine socket: %w", err)
	}
	return newSidecarConn(sockPath, "control", conn, proc, cb), nil
}

func newSidecarConn(sockPath, role string, conn net.Conn, proc *platform.Process, cb SidecarCallbacks) *SidecarConn {
	return &SidecarConn{
		sockPath:  sockPath,
		role:      role,
		cb:        cb,
		conn:      conn,
		proc:      proc,
		outbox:    make(chan HostMsg, 512),
		shmPools:  make(map[uint64]*ShmPool),
		frameBufs: make(map[uint64][]*image.RGBA),
		awaitWake: make(chan struct{}, 1),
		done:      make(chan struct{}),
	}
}

func (sc *SidecarConn) startLoops() {
	hello := HostMsg{
		Type:         "hello",
		PID:          uint32(os.Getpid()),
		Role:         sc.role,
		Prompts:      sc.role == "control",
		TabLifecycle: sc.role == "control",
		ShmFrames:    true,
	}
	if sc.role == "surface" && sc.cb.OnTexture != nil && os.Getenv("MYGO_GPU") != "0" &&
		os.Getenv("KEPHAL_BROWSER_GPU") != "0" {
		sc.texture = newTextureReceiver()
		if sc.texture != nil {
			hello.Texture, hello.TexturePort = sc.texture.hello()
		}
	}
	sc.outbox <- hello
	go sc.writeLoop()
	go sc.readLoop()
	go sc.watchdogLoop()
}

// Send queues a message immediately or returns a backpressure error.
func (sc *SidecarConn) Send(msg HostMsg) error {
	transient := msg.Type == "mouse_move" || msg.Type == "wheel" || msg.Type == "resize"
	sc.mu.Lock()
	defer sc.mu.Unlock()
	if sc.closed {
		return errSidecarClosed
	}
	// Reserve room for ordered input and frame acknowledgements when a
	// surface generates pointer and viewport updates faster than CEF reads.
	if transient && len(sc.outbox) >= cap(sc.outbox)*7/8 {
		return errSidecarBacklog
	}
	select {
	case sc.outbox <- msg:
		return nil
	default:
		if sc.role == "surface" && sc.overload.CompareAndSwap(false, true) {
			// Losing a frame acknowledgement can stall the shared frame ring.
			// Reset the connection off the UI thread in this case.
			go sc.handleDisconnect(errSidecarBacklog)
		}
		return errSidecarBacklog
	}
}

// Close closes the socket (and optionally shuts down the owned sidecar process if shutdown=true).
func (sc *SidecarConn) Close(shutdown bool) {
	sc.mu.Lock()
	if sc.closed {
		sc.mu.Unlock()
		return
	}
	if shutdown && sc.conn != nil {
		select {
		case sc.outbox <- HostMsg{Type: "shutdown"}:
		default:
		}
	}
	sc.closed = true
	conn := sc.conn
	proc := sc.proc
	pools := sc.shmPools
	sc.shmPools = make(map[uint64]*ShmPool)
	sc.mu.Unlock()

	sc.doneOnce.Do(func() { close(sc.done) })
	if conn != nil {
		_ = conn.Close()
	}
	for _, p := range pools {
		_ = p.Close()
	}
	if shutdown && proc != nil {
		proc.Stop()
	}
}

func (sc *SidecarConn) Done() <-chan struct{} { return sc.done }

func (sc *SidecarConn) writeLoop() {
	const (
		maxBatchItems = 64
		maxBatchBytes = 64 * 1024
	)
	items := make([]HostMsg, 0, maxBatchItems)
	batch := make([]byte, 0, maxBatchBytes)

	for {
		select {
		case <-sc.done:
			return
		case first := <-sc.outbox:
			items = append(items[:0], first)
		drain:
			for len(items) < maxBatchItems {
				select {
				case next := <-sc.outbox:
					items = append(items, next)
				default:
					break drain
				}
			}

			items = coalesceHostMsgs(items)
			batch = batch[:0]
			asked := false
			shuttingDown := false
			for i := range items {
				msg := &items[i]
				if b, ok := appendFastHostMsgLine(batch, msg); ok {
					batch = b
				} else {
					raw, err := json.Marshal(msg)
					if err != nil {
						continue
					}
					batch = append(batch, raw...)
					batch = append(batch, '\n')
				}
				if expectsAnswer(msg.Type) {
					asked = true
				}
				if msg.Type == "shutdown" {
					shuttingDown = true
					break
				}
				if len(batch) >= maxBatchBytes {
					if !sc.writeBatch(batch) {
						return
					}
					batch = batch[:0]
				}
			}
			if asked {
				sc.noteAsked()
			}
			if len(batch) > 0 {
				if !sc.writeBatch(batch) {
					return
				}
			}
			if shuttingDown {
				return
			}
		}
	}
}

func (sc *SidecarConn) writeBatch(data []byte) bool {
	sc.mu.Lock()
	conn := sc.conn
	sc.mu.Unlock()
	if conn == nil {
		return false
	}
	_ = conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
	_, err := conn.Write(data)
	_ = conn.SetWriteDeadline(time.Time{})
	if err != nil {
		sc.handleDisconnect(err)
		return false
	}
	return true
}

func coalesceHostMsgs(in []HostMsg) []HostMsg {
	if len(in) <= 1 {
		return in
	}
	out := in[:0]
	for _, msg := range in {
		if len(out) > 0 {
			prev := &out[len(out)-1]
			if prev.TabID == msg.TabID && prev.Type == msg.Type {
				switch msg.Type {
				case "mouse_move":
					if prev.Mods == msg.Mods && !prev.Leave && !msg.Leave {
						prev.X = msg.X
						prev.Y = msg.Y
						continue
					}
				case "wheel":
					if prev.Mods == msg.Mods && prev.Precise == msg.Precise {
						prev.DX += msg.DX
						prev.DY += msg.DY
						prev.X = msg.X
						prev.Y = msg.Y
						continue
					}
				case "resize":
					*prev = msg
					continue
				}
			}
		}
		out = append(out, msg)
	}
	return out
}

func isFinite32(v float32) bool {
	f := float64(v)
	return !math.IsNaN(f) && !math.IsInf(f, 0)
}

func appendFastHostMsgLine(dst []byte, msg *HostMsg) ([]byte, bool) {
	switch msg.Type {
	case "texture_read", "frame_read":
		dst = append(dst, `{"type":"`...)
		dst = append(dst, msg.Type...)
		dst = append(dst, `","tab_id":`...)
		dst = strconv.AppendUint(dst, msg.TabID, 10)
		if msg.Pool != 0 {
			dst = append(dst, `,"pool":`...)
			dst = strconv.AppendUint(dst, msg.Pool, 10)
		}
		if msg.FrameID != 0 {
			dst = append(dst, `,"frame_id":`...)
			dst = strconv.AppendUint(dst, msg.FrameID, 10)
		}
		dst = append(dst, "}\n"...)
		return dst, true
	case "mouse_move":
		if msg.Leave || !isFinite32(msg.X) || !isFinite32(msg.Y) {
			return nil, false
		}
		dst = append(dst, `{"type":"mouse_move","tab_id":`...)
		dst = strconv.AppendUint(dst, msg.TabID, 10)
		if msg.X != 0 {
			dst = append(dst, `,"x":`...)
			dst = strconv.AppendFloat(dst, float64(msg.X), 'g', -1, 32)
		}
		if msg.Y != 0 {
			dst = append(dst, `,"y":`...)
			dst = strconv.AppendFloat(dst, float64(msg.Y), 'g', -1, 32)
		}
		if msg.Mods != 0 {
			dst = append(dst, `,"mods":`...)
			dst = strconv.AppendUint(dst, uint64(msg.Mods), 10)
		}
		dst = append(dst, "}\n"...)
		return dst, true
	case "wheel":
		if !isFinite32(msg.X) || !isFinite32(msg.Y) || !isFinite32(msg.DX) || !isFinite32(msg.DY) {
			return nil, false
		}
		dst = append(dst, `{"type":"wheel","tab_id":`...)
		dst = strconv.AppendUint(dst, msg.TabID, 10)
		if msg.X != 0 {
			dst = append(dst, `,"x":`...)
			dst = strconv.AppendFloat(dst, float64(msg.X), 'g', -1, 32)
		}
		if msg.Y != 0 {
			dst = append(dst, `,"y":`...)
			dst = strconv.AppendFloat(dst, float64(msg.Y), 'g', -1, 32)
		}
		if msg.DX != 0 {
			dst = append(dst, `,"dx":`...)
			dst = strconv.AppendFloat(dst, float64(msg.DX), 'g', -1, 32)
		}
		if msg.DY != 0 {
			dst = append(dst, `,"dy":`...)
			dst = strconv.AppendFloat(dst, float64(msg.DY), 'g', -1, 32)
		}
		if msg.Precise {
			dst = append(dst, `,"precise":true`...)
		}
		if msg.Mods != 0 {
			dst = append(dst, `,"mods":`...)
			dst = strconv.AppendUint(dst, uint64(msg.Mods), 10)
		}
		dst = append(dst, "}\n"...)
		return dst, true
	default:
		return nil, false
	}
}

func (sc *SidecarConn) readLoop() {
	if sc.texture != nil {
		defer sc.texture.close()
	}
	sc.mu.Lock()
	conn := sc.conn
	sc.mu.Unlock()
	if conn == nil {
		return
	}
	reader := bufio.NewReaderSize(conn, 128*1024)
	var lineScratch []byte
	for {
		line, err := readBoundedLineScratch(reader, &lineScratch, maxWireLineBytes)
		if err != nil {
			sc.handleDisconnect(err)
			return
		}
		if len(line) == 0 {
			continue
		}
		var msg EngineMsg
		if err := json.Unmarshal(line, &msg); err != nil {
			continue
		}
		sc.noteHeard()

		switch msg.Type {
		case "ready":
			if sc.texture != nil {
				sc.texture.ready(msg.PID)
			}
			sc.mu.Lock()
			sc.ready = true
			sc.mu.Unlock()
			if sc.cb.OnReady != nil {
				sc.cb.OnReady(msg)
			}
			if sc.cb.OnMessage != nil {
				sc.cb.OnMessage(msg)
			}
		case "shm_pool":
			sc.handleShmPool(msg)
		case "shm_frame":
			sc.handleShmFrame(msg)
		case "cpu_frame":
			sc.handleCpuFrame(msg)
		case "texture_frame":
			sc.handleTextureFrame(msg)
		case "tab_cursor":
			if sc.cb.OnCursor != nil {
				sc.cb.OnCursor(msg.TabID, msg.Cursor)
			}
			if sc.cb.OnMessage != nil {
				sc.cb.OnMessage(msg)
			}
		case "tab_closed":
			sc.dropTabPool(msg.TabID)
			if sc.cb.OnMessage != nil {
				sc.cb.OnMessage(msg)
			}
		default:
			if sc.cb.OnMessage != nil {
				sc.cb.OnMessage(msg)
			}
		}
	}
}

// TextureFrame is a local native texture handle owned by the frame lease.
type TextureFrame struct {
	Handle        uintptr
	ID            uint64
	Width, Height int
	Fallback      func()
}

func (sc *SidecarConn) handleTextureFrame(msg EngineMsg) {
	if sc.texture == nil || sc.cb.OnTexture == nil {
		return
	}
	format, _ := sc.texture.hello()
	if msg.Texture != format || msg.Width == 0 || msg.Height == 0 || msg.Width > 16384 || msg.Height > 16384 {
		return
	}
	fallback := sync.OnceFunc(func() {
		_ = sc.Send(HostMsg{Type: "texture_fallback", TabID: msg.TabID})
	})
	ack := func() {
		_ = sc.Send(HostMsg{Type: "texture_read", TabID: msg.TabID, Pool: msg.Pool, FrameID: msg.FrameID})
	}
	frame, closeHandle, err := sc.texture.receive(msg)
	if err != nil {
		fallback()
		ack()
		return
	}
	frame.Width, frame.Height, frame.Fallback = int(msg.Width), int(msg.Height), fallback
	sc.cb.OnTexture(msg.TabID, msg.Scale, frame, sync.OnceFunc(func() {
		closeHandle()
		ack()
	}))
}

func (sc *SidecarConn) handleShmPool(msg EngineMsg) {
	pool, err := OpenShmPool(
		msg.Pool,
		msg.ShmName,
		int(msg.Width),
		int(msg.Height),
		int(msg.Stride),
		int(msg.Slots),
		int(msg.SlotBytes),
		msg.PixelFmt,
	)
	if err != nil {
		return
	}
	sc.mu.Lock()
	if sc.closed {
		sc.mu.Unlock()
		_ = pool.Close()
		return
	}
	old := sc.shmPools[msg.TabID]
	sc.shmPools[msg.TabID] = pool
	sc.mu.Unlock()
	if old != nil {
		_ = old.Close()
	}
}

func (sc *SidecarConn) takeFrameBuf(tabID uint64, w, h int) *image.RGBA {
	sc.mu.Lock()
	list := sc.frameBufs[tabID]
	var chosen *image.RGBA
	if n := len(list); n > 0 {
		chosen = list[n-1]
		sc.frameBufs[tabID] = list[:n-1]
	}
	sc.mu.Unlock()
	if chosen != nil && chosen.Rect.Dx() == w && chosen.Rect.Dy() == h && chosen.Stride == w*4 {
		return chosen
	}
	return image.NewRGBA(image.Rect(0, 0, w, h))
}

func (sc *SidecarConn) putFrameBuf(tabID uint64, buf *image.RGBA) {
	if buf == nil {
		return
	}
	sc.mu.Lock()
	if !sc.closed {
		list := sc.frameBufs[tabID]
		if len(list) < 3 {
			sc.frameBufs[tabID] = append(list, buf)
		}
	}
	sc.mu.Unlock()
}

func (sc *SidecarConn) handleShmFrame(msg EngineMsg) {
	sc.mu.Lock()
	pool := sc.shmPools[msg.TabID]
	sc.mu.Unlock()
	if pool == nil || pool.ID != msg.Pool {
		_ = sc.Send(HostMsg{Type: "frame_read", TabID: msg.TabID, Pool: msg.Pool, FrameID: msg.FrameID})
		return
	}
	// Copy pixels out of OS-mapped SHM into a Go-heap-owned buffer under pool.mu.RLock
	// and immediately ack frame_read. This eliminates any possibility of UnmapViewOfFile /
	// munmap causing a fatal access violation while mygo's ui.Bitmap uploads textures asynchronously.
	buf := sc.takeFrameBuf(msg.TabID, pool.Width, pool.Height)
	img, err := pool.CopySlotTo(int(msg.Slot), buf)
	_ = sc.Send(HostMsg{Type: "frame_read", TabID: msg.TabID, Pool: msg.Pool, FrameID: msg.FrameID})
	if err != nil {
		sc.putFrameBuf(msg.TabID, buf)
		return
	}
	var recycled atomic.Bool
	release := func() {
		if recycled.CompareAndSwap(false, true) {
			sc.putFrameBuf(msg.TabID, img)
		}
	}
	if sc.cb.OnFrameScaled != nil {
		sc.cb.OnFrameScaled(msg.TabID, msg.FrameID, msg.Scale, img, release)
	} else if sc.cb.OnFrame != nil {
		sc.cb.OnFrame(msg.TabID, msg.FrameID, img, release)
	} else {
		release()
	}
}

func (sc *SidecarConn) handleCpuFrame(msg EngineMsg) {
	if msg.Width == 0 || msg.Height == 0 || msg.BgraB64 == "" {
		return
	}
	raw, err := base64.StdEncoding.DecodeString(msg.BgraB64)
	if err != nil {
		return
	}
	w, h := int(msg.Width), int(msg.Height)
	need := w * h * 4
	if len(raw) != need {
		return
	}
	img := sc.takeFrameBuf(msg.TabID, w, h)
	swizzleBGRAToRGBA(img.Pix[:need], raw[:need])
	var recycled atomic.Bool
	release := func() {
		if recycled.CompareAndSwap(false, true) {
			sc.putFrameBuf(msg.TabID, img)
		}
	}
	if sc.cb.OnFrameScaled != nil {
		sc.cb.OnFrameScaled(msg.TabID, msg.FrameID, msg.Scale, img, release)
	} else if sc.cb.OnFrame != nil {
		sc.cb.OnFrame(msg.TabID, msg.FrameID, img, release)
	} else {
		release()
	}
}

func (sc *SidecarConn) dropTabPool(tabID uint64) {
	sc.mu.Lock()
	pool := sc.shmPools[tabID]
	delete(sc.shmPools, tabID)
	delete(sc.frameBufs, tabID)
	sc.mu.Unlock()
	if pool != nil {
		_ = pool.Close()
	}
}

func (sc *SidecarConn) handleDisconnect(err error) {
	sc.mu.Lock()
	if sc.closed {
		sc.mu.Unlock()
		return
	}
	sc.closed = true
	conn := sc.conn
	pools := sc.shmPools
	sc.shmPools = make(map[uint64]*ShmPool)
	sc.mu.Unlock()

	sc.doneOnce.Do(func() { close(sc.done) })
	if conn != nil {
		_ = conn.Close()
	}
	for _, p := range pools {
		_ = p.Close()
	}
	if sc.cb.OnDisconnect != nil {
		sc.cb.OnDisconnect(err)
	}
}

func expectsAnswer(typ string) bool {
	switch typ {
	case "hello", "open_tab", "navigate", "reload", "cdp_call":
		return true
	default:
		return false
	}
}

func (sc *SidecarConn) noteAsked() {
	sc.awaitMu.Lock()
	if !sc.awaiting {
		sc.awaiting = true
		sc.awaitAt = time.Now()
		select {
		case sc.awaitWake <- struct{}{}:
		default:
		}
	}
	sc.awaitMu.Unlock()
}

func (sc *SidecarConn) noteHeard() {
	var recovered bool
	sc.awaitMu.Lock()
	sc.awaiting = false
	sc.awaitMu.Unlock()

	sc.mu.Lock()
	if sc.hung {
		sc.hung = false
		recovered = true
	}
	sc.mu.Unlock()
	if recovered && sc.cb.OnHungChanged != nil {
		sc.cb.OnHungChanged(false)
	}
}

func (sc *SidecarConn) watchdogLoop() {
	for {
		sc.awaitMu.Lock()
		waiting := sc.awaiting
		since := sc.awaitAt
		sc.awaitMu.Unlock()

		if !waiting {
			select {
			case <-sc.done:
				return
			case <-sc.awaitWake:
				continue
			}
		}

		sc.mu.Lock()
		isReady := sc.ready
		sc.mu.Unlock()
		budget := connectDeadline
		if isReady {
			budget = answerDeadline
		}
		rem := time.Until(since.Add(budget))
		if rem > 0 {
			t := time.NewTimer(rem)
			select {
			case <-sc.done:
				t.Stop()
				return
			case <-t.C:
			case <-sc.awaitWake:
				t.Stop()
				continue
			}
		}

		sc.awaitMu.Lock()
		stillWaiting := sc.awaiting && time.Since(sc.awaitAt) >= budget
		sc.awaitMu.Unlock()
		if stillWaiting {
			if !isReady {
				sc.handleDisconnect(errors.New("browser engine timed out waiting for ready"))
				if sc.proc != nil {
					sc.proc.Stop()
				}
				return
			}
			sc.mu.Lock()
			wasHung := sc.hung
			sc.hung = true
			sc.mu.Unlock()
			if !wasHung && sc.cb.OnHungChanged != nil {
				sc.cb.OnHungChanged(true)
			}
			select {
			case <-sc.done:
				return
			case <-sc.awaitWake:
			}
		}
	}
}

func readBoundedLine(r *bufio.Reader, limit int) ([]byte, error) {
	var scratch []byte
	line, err := readBoundedLineScratch(r, &scratch, limit)
	if err != nil || len(line) == 0 {
		return line, err
	}
	out := make([]byte, len(line))
	copy(out, line)
	return out, nil
}

// readBoundedLineScratch reads one newline-delimited wire message up to limit bytes.
// For single-chunk lines (the common case for 240 Hz texture_frame / shm_frame / cursor
// messages), it returns the reader's internal buffer slice directly with zero allocations.
func readBoundedLineScratch(r *bufio.Reader, scratch *[]byte, limit int) ([]byte, error) {
	chunk, isPrefix, err := r.ReadLine()
	if err != nil {
		return nil, err
	}
	if !isPrefix {
		if len(chunk) > limit {
			return nil, nil
		}
		return chunk, nil
	}
	buf := (*scratch)[:0]
	oversized := false
	if len(chunk) <= limit {
		buf = append(buf, chunk...)
	} else {
		oversized = true
	}
	for isPrefix {
		chunk, isPrefix, err = r.ReadLine()
		if err != nil {
			*scratch = buf[:0]
			return nil, err
		}
		if !oversized && len(buf)+len(chunk) <= limit {
			buf = append(buf, chunk...)
		} else {
			oversized = true
			buf = buf[:0]
		}
	}
	*scratch = buf
	if oversized {
		return nil, nil
	}
	return buf, nil
}
