package embedded

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"image"
	"image/draw"
	_ "image/jpeg"
	_ "image/png"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"kephal/internal/browser"
	"kephal/internal/browser/policy"
)

const (
	ringSlots       = 3
	reconnectGrace  = 15 * time.Second
	emptyGrace      = 60 * time.Second
	maxWireLineSize = 32 * 1024 * 1024
)

// RunCLI runs the built-in pure-Go OSR browser engine sidecar (`kephal browser-engine`).
func RunCLI(args []string) error {
	fs := flag.NewFlagSet("browser-engine", flag.ContinueOnError)
	sock := fs.String("socket", filepath.Join(os.TempDir(), "kephal-browser-engine.sock"), "AF_UNIX socket path")
	profile := fs.String("profile", "", "browser profile directory")
	if err := fs.Parse(args); err != nil {
		return err
	}
	profDir := strings.TrimSpace(*profile)
	if profDir == "" {
		profDir = strings.TrimSpace(os.Getenv("KEPHAL_BROWSER_PROFILE"))
	}
	if profDir == "" {
		profDir = filepath.Join(os.TempDir(), "kephal-browser-profile")
	}
	return Run(*sock, profDir, func() {
		_, _ = os.Stdout.WriteString("listening\n")
		_ = os.Stdout.Sync()
	})
}

type clientConn struct {
	id   uint64
	role string // "control" | "surface" | ""
	conn net.Conn
	out  chan []byte
	done chan struct{}
}

func (c *clientConn) close() {
	close(c.done)
	_ = c.conn.Close()
}

type hub struct {
	mu      sync.RWMutex
	clients map[uint64]*clientConn
}

func newHub() *hub { return &hub{clients: make(map[uint64]*clientConn)} }

func (h *hub) add(id uint64, conn net.Conn) bool {
	c := &clientConn{id: id, conn: conn, out: make(chan []byte, 128), done: make(chan struct{})}
	h.mu.Lock()
	if h.clients == nil {
		h.mu.Unlock()
		return false
	}
	h.clients[id] = c
	h.mu.Unlock()
	go func() {
		defer h.remove(id)
		for {
			select {
			case <-c.done:
				return
			case line := <-c.out:
				_ = conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
				if _, err := conn.Write(line); err != nil {
					return
				}
			}
		}
	}()
	return true
}

func (h *hub) queue(c *clientConn, line []byte) {
	select {
	case <-c.done:
	case c.out <- line:
	default:
		h.remove(c.id)
	}
}

func (h *hub) setRole(id uint64, role string) {
	h.mu.Lock()
	if c := h.clients[id]; c != nil {
		c.role = role
	}
	h.mu.Unlock()
}

func (h *hub) remove(id uint64) {
	h.mu.Lock()
	c := h.clients[id]
	delete(h.clients, id)
	h.mu.Unlock()
	if c != nil {
		c.close()
	}
}

func (h *hub) close() {
	h.mu.Lock()
	clients := h.clients
	h.clients = nil
	h.mu.Unlock()
	for _, c := range clients {
		c.close()
	}
}

func (h *hub) hasClients() bool {
	h.mu.RLock()
	n := len(h.clients)
	h.mu.RUnlock()
	return n > 0
}

func (h *hub) sendTo(id uint64, msg browser.EngineMsg) {
	b, err := json.Marshal(msg)
	if err != nil {
		return
	}
	b = append(b, '\n')
	h.mu.RLock()
	c := h.clients[id]
	h.mu.RUnlock()
	if c != nil {
		h.queue(c, b)
	}
}

func (h *hub) sendControl(msg browser.EngineMsg) {
	b, err := json.Marshal(msg)
	if err != nil {
		return
	}
	b = append(b, '\n')
	h.mu.RLock()
	var list []*clientConn
	for _, c := range h.clients {
		if c.role != "surface" {
			list = append(list, c)
		}
	}
	h.mu.RUnlock()
	for _, c := range list {
		h.queue(c, b)
	}
}

func (h *hub) sendFrame(msg browser.EngineMsg) {
	b, err := json.Marshal(msg)
	if err != nil {
		return
	}
	b = append(b, '\n')
	h.mu.RLock()
	hasSurf := false
	for _, c := range h.clients {
		if c.role == "surface" {
			hasSurf = true
			break
		}
	}
	var list []*clientConn
	for _, c := range h.clients {
		if (hasSurf && c.role == "surface") || (!hasSurf && c.role != "surface") {
			list = append(list, c)
		}
	}
	h.mu.RUnlock()
	for _, c := range list {
		h.queue(c, b)
	}
}

var nextPoolSeq atomic.Uint64

type shmRing struct {
	tabID  uint64
	shmDir string

	mu       sync.Mutex
	pool     *browser.ShmPool
	poolID   uint64
	width    uint32
	height   uint32
	inFlight [ringSlots]uint64
	nextSlot int
}

func (r *shmRing) announceTo(clientID uint64, h *hub) {
	r.mu.Lock()
	if r.pool == nil {
		r.mu.Unlock()
		return
	}
	msg := browser.EngineMsg{
		Type:      "shm_pool",
		TabID:     r.tabID,
		Pool:      r.poolID,
		ShmName:   r.pool.Name,
		Slots:     ringSlots,
		Width:     r.width,
		Height:    r.height,
		Stride:    r.width * 4,
		SlotBytes: uint64(r.width * r.height * 4),
		PixelFmt:  "rgba",
	}
	r.mu.Unlock()
	h.sendTo(clientID, msg)
}

func (r *shmRing) forgetReads() {
	r.mu.Lock()
	r.inFlight = [ringSlots]uint64{}
	r.mu.Unlock()
}

func (r *shmRing) markRead(poolID, frameID uint64) {
	r.mu.Lock()
	if r.poolID == poolID {
		for i := range r.inFlight {
			if r.inFlight[i] == frameID {
				r.inFlight[i] = 0
			}
		}
	}
	r.mu.Unlock()
}

func (r *shmRing) release() {
	r.mu.Lock()
	p := r.pool
	r.pool = nil
	r.poolID = 0
	r.mu.Unlock()
	if p != nil {
		_ = p.Close()
	}
}

func (r *shmRing) paintImage(frameID uint64, scale float32, img image.Image, h *hub) {
	if img == nil {
		return
	}
	b := img.Bounds()
	w, ht := uint32(b.Dx()), uint32(b.Dy())
	if w == 0 || ht == 0 {
		return
	}
	stride := int(w * 4)
	slotBytes := stride * int(ht)

	r.mu.Lock()
	if r.pool == nil || r.width != w || r.height != ht {
		if r.pool != nil {
			_ = r.pool.Close()
			r.pool = nil
		}
		pid := nextPoolSeq.Add(1)
		name := filepath.Join(r.shmDir, fmt.Sprintf("kephal-br-%d-%d.shm", os.Getpid(), pid))
		if runtime.GOOS == "windows" {
			name = fmt.Sprintf("Local\\kephal-br-%d-%d", os.Getpid(), pid)
		} else {
			_ = os.MkdirAll(r.shmDir, 0o700)
		}
		if p, err := browser.CreateShmPool(pid, name, int(w), int(ht), stride, ringSlots, slotBytes, "rgba"); err == nil {
			r.pool = p
			r.poolID = pid
			r.width = w
			r.height = ht
			r.inFlight = [ringSlots]uint64{}
			h.sendFrame(browser.EngineMsg{
				Type:      "shm_pool",
				TabID:     r.tabID,
				Pool:      pid,
				ShmName:   p.Name,
				Slots:     ringSlots,
				Width:     w,
				Height:    ht,
				Stride:    uint32(stride),
				SlotBytes: uint64(slotBytes),
				PixelFmt:  "rgba",
			})
		}
	}
	if r.pool != nil {
		chosen := -1
		for off := 0; off < ringSlots; off++ {
			idx := (r.nextSlot + off) % ringSlots
			if r.inFlight[idx] == 0 {
				chosen = idx
				break
			}
		}
		if chosen < 0 {
			// Leave frames already sent to the reader intact under backpressure.
			r.mu.Unlock()
			return
		}
		r.nextSlot = (chosen + 1) % ringSlots
		r.inFlight[chosen] = frameID
		dst, err := r.pool.RawSlotBytes(chosen)
		if err == nil {
			dstImg := &image.RGBA{Pix: dst, Stride: stride, Rect: image.Rect(0, 0, int(w), int(ht))}
			draw.Draw(dstImg, dstImg.Rect, img, b.Min, draw.Src)
			pid := r.poolID
			r.mu.Unlock()
			h.sendFrame(browser.EngineMsg{
				Type:    "shm_frame",
				TabID:   r.tabID,
				Pool:    pid,
				Slot:    uint32(chosen),
				FrameID: frameID,
				Width:   w,
				Height:  ht,
				Scale:   scale,
			})
			return
		}
	}
	r.mu.Unlock()
}

type scFrame struct {
	id          uint64
	data        string
	deviceWidth float64
}

// Windows can reuse a native RGBA decode buffer. Other platforms use Go's decoder.
var decodeNativeScreencastJPEG func([]byte, *image.RGBA) bool
var screencastRGBABuffers = sync.Pool{New: func() any { return new(image.RGBA) }}

type pendingViewport struct {
	widthPt  float32
	heightPt float32
	scale    float32
}

type tab struct {
	tabID       uint64
	targetID    string
	sessionID   string
	widthPt     float32
	heightPt    float32
	scale       float32
	awake       atomic.Bool
	frozen      bool
	heldButtons int
	dialogSeq   atomic.Uint64
	frameSeq    atomic.Uint64
	paintMu     sync.Mutex
	lastPaintID uint64
	resizeSeq   atomic.Uint64
	resizeMu    sync.Mutex
	lastApplyAt time.Time
	snap        browser.TabSnapshot
	ring        *shmRing
	frameCh     chan scFrame
	stopCh      chan struct{}
	stopOnce    sync.Once
}

func (t *tab) stop() {
	t.awake.Store(false)
	t.stopOnce.Do(func() { close(t.stopCh) })
}

func (t *tab) releaseFrames() {
	t.paintMu.Lock()
	defer t.paintMu.Unlock()
	// A decode started before hiding must not recreate the pool after a wake.
	t.lastPaintID = max(t.lastPaintID, t.frameSeq.Load())
	t.ring.release()
}

func (t *tab) paintFrame(id uint64, scale float32, img image.Image, h *hub) {
	t.paintMu.Lock()
	defer t.paintMu.Unlock()
	if !t.awake.Load() || id <= t.lastPaintID {
		return
	}
	t.lastPaintID = id
	t.ring.paintImage(id, scale, img, h)
}

type engineState struct {
	profileDir string
	hub        *hub

	mu            sync.Mutex
	bootMu        sync.Mutex
	cmd           *exec.Cmd
	killTree      func()
	cdp           *cdpClient
	major         uint32
	uaParams      map[string]any
	privCtxID     string
	tabs          map[uint64]*tab
	bySession     map[string]*tab
	pendingResize map[uint64]pendingViewport
	visible       map[uint64]bool
	unthrottled   map[uint64]bool
	dark          *bool
	closed        bool
	chromiumGone  chan struct{}
}

// Run executes the pure-Go OSR sidecar server until shutdown or idle timeout.
func Run(sockPath, profileDir string, onListening func()) error {
	cleanup := initProcess()
	defer cleanup()

	if dir := filepath.Dir(sockPath); dir != "" {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
	}
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return err
	}
	defer func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
	}()
	if onListening != nil {
		onListening()
	}

	h := newHub()
	st := &engineState{
		profileDir:    profileDir,
		hub:           h,
		major:         136,
		tabs:          make(map[uint64]*tab),
		bySession:     make(map[string]*tab),
		pendingResize: make(map[uint64]pendingViewport),
		visible:       make(map[uint64]bool),
		unthrottled:   make(map[uint64]bool),
		chromiumGone:  make(chan struct{}, 1),
	}
	done := make(chan struct{})
	defer func() {
		close(done)
		_ = ln.Close()
		h.close()
		st.close()
	}()
	// Pre-warm headless Chromium asynchronously while clients finish hello/ready.
	go func() {
		_, _ = st.ensureChromium()
	}()

	type ev struct {
		cid uint64
		msg browser.HostMsg
	}
	inCh := make(chan ev, 512)
	var nextCID atomic.Uint64
	go func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			cid := nextCID.Add(1)
			if !h.add(cid, c) {
				_ = c.Close()
				return
			}
			go func(id uint64, conn net.Conn) {
				defer h.remove(id)
				sc := bufio.NewScanner(conn)
				sc.Buffer(make([]byte, 64*1024), maxWireLineSize)
				for sc.Scan() {
					var m browser.HostMsg
					if json.Unmarshal(sc.Bytes(), &m) == nil {
						select {
						case inCh <- ev{cid: id, msg: m}:
						case <-done:
							return
						}
					}
				}
			}(cid, c)
		}
	}()

	noClientSince := time.Now()
	emptySince := time.Now()
	tick := time.NewTicker(1 * time.Second)
	defer tick.Stop()

	for {
		select {
		case item := <-inCh:
			if !st.handle(item.cid, item.msg) {
				return nil
			}
		case <-st.chromiumGone:
			return errors.New("Chromium debugging connection closed")
		case now := <-tick.C:
			if h.hasClients() {
				noClientSince = time.Time{}
			} else {
				if noClientSince.IsZero() {
					noClientSince = now
				}
				if now.Sub(noClientSince) >= reconnectGrace {
					return nil
				}
			}
			st.mu.Lock()
			empty := len(st.tabs) == 0
			st.mu.Unlock()
			if !empty {
				emptySince = time.Time{}
			} else {
				if emptySince.IsZero() {
					emptySince = now
				}
				if now.Sub(emptySince) >= emptyGrace {
					return nil
				}
			}
		}
	}
}

func (s *engineState) close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	tabs := make([]*tab, 0, len(s.tabs))
	for _, t := range s.tabs {
		tabs = append(tabs, t)
	}
	s.tabs = make(map[uint64]*tab)
	s.bySession = make(map[string]*tab)
	cdp := s.cdp
	cmd := s.cmd
	killTree := s.killTree
	s.cdp, s.cmd, s.killTree = nil, nil, nil
	s.mu.Unlock()

	for _, t := range tabs {
		t.stop()
		t.releaseFrames()
	}
	if cdp != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 800*time.Millisecond)
		_, _ = cdp.Call(ctx, "", "Browser.close", nil)
		cancel()
		cdp.Close()
	}
	if killTree != nil {
		killTree()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

func (s *engineState) ensureChromium() (*cdpClient, error) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, errors.New("browser engine closed")
	}
	if s.cdp != nil {
		c := s.cdp
		s.mu.Unlock()
		return c, nil
	}
	s.mu.Unlock()

	s.bootMu.Lock()
	defer s.bootMu.Unlock()

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, errors.New("browser engine closed")
	}
	if s.cdp != nil {
		c := s.cdp
		s.mu.Unlock()
		return c, nil
	}
	s.mu.Unlock()

	bin, err := findChromiumBinary()
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(s.profileDir, 0o700); err != nil {
		return nil, err
	}
	portFile := filepath.Join(s.profileDir, "DevToolsActivePort")
	_ = os.Remove(portFile)

	args := []string{
		"--headless=new",
		"--remote-debugging-port=0",
		"--remote-debugging-address=127.0.0.1",
		"--remote-allow-origins=*",
		"--user-data-dir=" + s.profileDir,
		"--no-first-run",
		"--no-default-browser-check",
		"--no-service-autorun",
		"--disable-default-apps",
		"--metrics-recording-only",
		"--disable-background-timer-throttling",
		"--disable-frame-rate-limit",
		"--disable-renderer-backgrounding",
		"--disable-backgrounding-occluded-windows",
		"--disable-crash-reporter",
		"--no-crash-upload",
		"--disable-extensions",
		"--disable-component-extensions-with-background-pages",
		"--disable-component-update",
		"--disable-background-networking",
		"--disable-sync",
		"--disable-popup-blocking",
		"--hide-crash-restore-bubble",
		"--noerrdialogs",
		"--autoplay-policy=no-user-gesture-required",
		"--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
		"--disable-features=MediaRouter,DialMediaRouteProvider,CastMediaRouteProvider,WebRtcHideLocalIpsWithMdns,AutofillServerCommunication,NetworkTimeServiceQuerying,SafeBrowsingHashPrefixRealTimeLookups,Translate,OptimizationHints,OnDeviceModelService",
		"--force-device-scale-factor=2",
		"--window-size=1280,800",
		"about:blank",
	}
	if runtime.GOOS == "linux" {
		args = append(args, "--password-store=basic")
	}
	if runtime.GOOS == "darwin" {
		args = append(args, "--use-mock-keychain")
	}
	cmd := exec.Command(bin, args...)
	hideCmd(cmd)
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start chromium: %w", err)
	}
	killTree := bindChildProcessTree(cmd.Process.Pid)
	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()

	deadline := time.NewTimer(20 * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(10 * time.Millisecond)
	defer tick.Stop()

	var wsURL string
	for wsURL == "" {
		select {
		case werr := <-exited:
			killTree()
			return nil, fmt.Errorf("chromium exited early: %v", werr)
		case <-deadline.C:
			killTree()
			_ = cmd.Process.Kill()
			return nil, errors.New("timed out waiting for Chromium DevToolsActivePort")
		case <-tick.C:
			b, rerr := os.ReadFile(portFile)
			if rerr != nil {
				continue
			}
			lines := strings.Split(strings.TrimSpace(string(b)), "\n")
			if len(lines) >= 2 && strings.TrimSpace(lines[0]) != "" && strings.TrimSpace(lines[1]) != "" {
				wsURL = fmt.Sprintf("ws://127.0.0.1:%s%s", strings.TrimSpace(lines[0]), strings.TrimSpace(lines[1]))
			}
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	c, err := dialCDP(ctx, wsURL, s.onCDPEvent)
	if err != nil {
		killTree()
		_ = cmd.Process.Kill()
		return nil, err
	}
	var major uint32
	var uaParams map[string]any
	if raw, err := c.Call(ctx, "", "Browser.getVersion", nil); err == nil {
		var ver struct {
			Product string `json:"product"`
		}
		if json.Unmarshal(raw, &ver) == nil {
			if i := strings.IndexByte(ver.Product, '/'); i >= 0 {
				rest := ver.Product[i+1:]
				if d := strings.IndexByte(rest, '.'); d > 0 {
					if n, err := strconv.Atoi(rest[:d]); err == nil && n > 0 {
						major = uint32(n)
					}
				}
			}
			uaParams = buildDesktopChromeUAParams(ver.Product)
		}
	}
	if uaParams == nil {
		uaParams = buildDesktopChromeUAParams(fmt.Sprintf("Chrome/%d.0.0.0", max(int(major), 136)))
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		c.Close()
		killTree()
		_ = cmd.Process.Kill()
		return nil, errors.New("browser engine closed")
	}
	s.cmd, s.killTree, s.cdp = cmd, killTree, c
	if major > 0 {
		s.major = major
	}
	s.uaParams = uaParams
	s.mu.Unlock()
	go func() {
		<-c.closed
		s.chromiumGone <- struct{}{}
	}()
	return c, nil
}

// Keep the desktop UA and client hints independent of viewport size.
func buildDesktopChromeUAParams(product string) map[string]any {
	fullVer := ""
	if idx := strings.IndexByte(product, '/'); idx >= 0 {
		fullVer = strings.TrimSpace(product[idx+1:])
	}
	if fullVer == "" {
		fullVer = "136.0.0.0"
	}
	majorStr := fullVer
	if dot := strings.IndexByte(fullVer, '.'); dot > 0 {
		majorStr = fullVer[:dot]
	}

	var ua string
	switch runtime.GOOS {
	case "windows":
		ua = fmt.Sprintf("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s Safari/537.36", fullVer)
	case "darwin":
		ua = fmt.Sprintf("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s Safari/537.36", fullVer)
	default:
		ua = fmt.Sprintf("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s Safari/537.36", fullVer)
	}

	navPlatform := "Linux x86_64"
	chPlatform := "Linux"
	chPlatformVer := "6.6.0"
	arch := "x86"
	if runtime.GOARCH == "arm64" {
		arch = "arm"
	}
	switch runtime.GOOS {
	case "windows":
		navPlatform = "Win32"
		chPlatform = "Windows"
		chPlatformVer = "15.0.0"
	case "darwin":
		navPlatform = "MacIntel"
		chPlatform = "macOS"
		chPlatformVer = "15.0.0"
	}

	return map[string]any{
		"userAgent": ua,
		"platform":  navPlatform,
		"userAgentMetadata": map[string]any{
			"brands": []map[string]any{
				{"brand": "Not:A-Brand", "version": "99"},
				{"brand": "Google Chrome", "version": majorStr},
				{"brand": "Chromium", "version": majorStr},
			},
			"fullVersionList": []map[string]any{
				{"brand": "Not:A-Brand", "version": "99.0.0.0"},
				{"brand": "Google Chrome", "version": fullVer},
				{"brand": "Chromium", "version": fullVer},
			},
			"fullVersion":     fullVer,
			"platform":        chPlatform,
			"platformVersion": chPlatformVer,
			"architecture":    arch,
			"model":           "",
			"mobile":          false,
			"bitness":         "64",
			"wow64":           false,
		},
	}
}

func (s *engineState) handle(cid uint64, msg browser.HostMsg) bool {
	switch msg.Type {
	case "hello":
		role := "control"
		if msg.Role == "surface" {
			role = "surface"
		}
		s.hub.setRole(cid, role)
		s.mu.Lock()
		major := s.major
		var snaps []browser.TabSnapshot
		var tabs []*tab
		for _, t := range s.tabs {
			snaps = append(snaps, t.snap)
			tabs = append(tabs, t)
		}
		s.mu.Unlock()
		s.hub.sendTo(cid, browser.EngineMsg{
			Type:          "ready",
			ChromiumMajor: major,
			PID:           uint32(os.Getpid()),
			Revision:      browser.EngineRevision,
			ShmFrames:     true,
			TabLifecycle:  true,
			Hibernation:   true,
		})
		if len(snaps) > 0 {
			s.hub.sendTo(cid, browser.EngineMsg{Type: "tab_list", Tabs: snaps})
			if role == "surface" {
				for _, t := range tabs {
					t.ring.forgetReads()
					t.ring.announceTo(cid, s.hub)
					if t.awake.Load() {
						s.restartScreencast(t)
					}
				}
			}
		}
	case "open_tab":
		go s.openTab(msg)
	case "close_tab":
		s.closeTab(msg.TabID, true)
	case "focus_tab":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send("", "Target.activateTarget", map[string]any{"targetId": t.targetID})
		}
	case "set_visible_tabs":
		s.mu.Lock()
		s.visible = make(map[uint64]bool, len(msg.TabIDs))
		for _, id := range msg.TabIDs {
			s.visible[id] = true
		}
		s.mu.Unlock()
		s.reconcileResidency()
	case "set_tab_unthrottled":
		s.mu.Lock()
		if msg.Active {
			s.unthrottled[msg.TabID] = true
		} else {
			delete(s.unthrottled, msg.TabID)
		}
		s.mu.Unlock()
		s.reconcileResidency()
	case "freeze_tab":
		s.setFrozen(msg.TabID, msg.Frozen)
	case "hibernate_tab":
		s.closeTab(msg.TabID, false)
	case "navigate":
		if policy.CheckNavigation(msg.URL, true, false) != policy.RefusalNone {
			s.hub.sendControl(browser.EngineMsg{Type: "refused", TabID: msg.TabID, Reason: "blocked_scheme"})
			return true
		}
		s.setFrozen(msg.TabID, false)
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.navigate", map[string]any{"url": msg.URL})
		}
	case "back":
		go s.navHistoryDelta(msg.TabID, -1)
	case "forward":
		go s.navHistoryDelta(msg.TabID, +1)
	case "reload":
		s.setFrozen(msg.TabID, false)
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.reload", map[string]any{"ignoreCache": msg.IgnoreCache})
		}
	case "stop":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.stopLoading", nil)
		}
	case "set_zoom":
		s.setZoom(msg.TabID, msg.Factor)
	case "set_color_scheme":
		s.setColorScheme(msg.Dark)
	case "resize":
		s.resizeTab(msg.TabID, msg.WidthPt, msg.HeightPt, msg.Scale)
	case "mouse_move":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Input.dispatchMouseEvent", map[string]any{
				"type": "mouseMoved", "x": float64(msg.X), "y": float64(msg.Y),
				"modifiers": cdpMods(msg.Mods), "buttons": t.heldButtons,
			})
		}
	case "mouse_button":
		s.handleMouseButton(msg)
	case "wheel":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Input.dispatchMouseEvent", map[string]any{
				"type": "mouseWheel", "x": float64(msg.X), "y": float64(msg.Y),
				"deltaX": float64(-msg.DX), "deltaY": float64(-msg.DY), "modifiers": cdpMods(msg.Mods),
			})
		}
	case "key":
		s.handleKey(msg)
	case "ime":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			if msg.Commit != "" {
				_ = cdp.Send(t.sessionID, "Input.insertText", map[string]any{"text": msg.Commit})
			} else if msg.Preedit != "" {
				n := len([]rune(msg.Preedit))
				_ = cdp.Send(t.sessionID, "Input.imeSetComposition", map[string]any{"text": msg.Preedit, "selectionStart": n, "selectionEnd": n})
			}
		}
	case "edit_cmd":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			switch msg.Cmd {
			case "copy", "cut", "paste", "selectAll", "undo", "redo":
				_ = cdp.Send(t.sessionID, "Runtime.evaluate", map[string]any{"expression": fmt.Sprintf("document.execCommand(%q)", msg.Cmd)})
			}
		}
	case "find":
		go s.handleFind(msg)
	case "stop_find":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			if msg.ClearSelection {
				_ = cdp.Send(t.sessionID, "Runtime.evaluate", map[string]any{"expression": "try{window.getSelection&&window.getSelection().removeAllRanges()}catch(e){}"})
			}
			s.hub.sendControl(browser.EngineMsg{Type: "find_result", TabID: msg.TabID, FinalUpdate: true})
		}
	case "answer_dialog":
		if t, cdp := s.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.handleJavaScriptDialog", map[string]any{"accept": msg.Accept, "promptText": msg.Text})
			s.hub.sendControl(browser.EngineMsg{Type: "dialog_closed", TabID: msg.TabID, ID: msg.ID})
		}
	case "cdp_call":
		go s.handleCDPCall(msg)
	case "frame_read":
		if t, _ := s.lookup(msg.TabID); t != nil {
			t.ring.markRead(msg.Pool, msg.FrameID)
		}
	case "shutdown":
		s.close()
		return false
	}
	return true
}

func (s *engineState) lookup(id uint64) (*tab, *cdpClient) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.tabs[id], s.cdp
}

func (s *engineState) openTab(msg browser.HostMsg) {
	if policy.CheckNavigation(msg.URL, true, false) != policy.RefusalNone {
		s.hub.sendControl(browser.EngineMsg{Type: "refused", TabID: msg.TabID, Reason: "blocked_scheme"})
		return
	}
	w, ht, sc := msg.WidthPt, msg.HeightPt, msg.Scale
	if w < 1 {
		w = 1280
	}
	if ht < 1 {
		ht = 800
	}
	if sc < 1 {
		sc = 1
	}

	s.mu.Lock()
	if _, exists := s.tabs[msg.TabID]; exists {
		s.mu.Unlock()
		return
	}
	alreadyBooted := s.cdp != nil
	priv := msg.Context != nil && msg.Context.Kind == "private"
	privCtx := s.privCtxID
	dark := s.dark
	s.mu.Unlock()

	if !alreadyBooted {
		ckEarly := browser.DefaultContext()
		if msg.Context != nil {
			ckEarly = *msg.Context
		}
		s.hub.sendControl(browser.EngineMsg{
			Type: "tab_update",
			Tab: &browser.TabSnapshot{
				TabID:       msg.TabID,
				URL:         msg.URL,
				Loading:     true,
				Zoom:        1.0,
				Cursor:      browser.CursorDefault,
				Context:     ckEarly,
				AgentDriven: msg.AgentDriven,
			},
		})
	}

	cdp, err := s.ensureChromium()
	if err != nil {
		s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &browser.TabSnapshot{TabID: msg.TabID, URL: msg.URL, LoadError: err.Error()}})
		return
	}
	s.mu.Lock()
	if _, exists := s.tabs[msg.TabID]; exists {
		s.mu.Unlock()
		return
	}
	privCtx = s.privCtxID
	dark = s.dark
	s.mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	var ctxID string
	if priv {
		if privCtx == "" {
			if raw, err := cdp.Call(ctx, "", "Target.createBrowserContext", map[string]any{"disposeOnDetach": true}); err == nil {
				var out struct {
					BrowserContextID string `json:"browserContextId"`
				}
				if json.Unmarshal(raw, &out) == nil && out.BrowserContextID != "" {
					s.mu.Lock()
					if s.privCtxID == "" {
						s.privCtxID = out.BrowserContextID
					}
					privCtx = s.privCtxID
					s.mu.Unlock()
				}
			}
		}
		ctxID = privCtx
		if ctxID == "" {
			s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &browser.TabSnapshot{
				TabID: msg.TabID, URL: msg.URL, Context: browser.PrivateContext(),
				LoadError: "Could not create a private browser session",
			}})
			return
		}
	}

	createParams := map[string]any{"url": "about:blank"}
	if ctxID != "" {
		createParams["browserContextId"] = ctxID
	}
	rawT, err := cdp.Call(ctx, "", "Target.createTarget", createParams)
	if err != nil {
		s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &browser.TabSnapshot{TabID: msg.TabID, URL: msg.URL, LoadError: err.Error()}})
		return
	}
	var tr struct {
		TargetID string `json:"targetId"`
	}
	if json.Unmarshal(rawT, &tr) != nil || tr.TargetID == "" {
		return
	}
	rawA, err := cdp.Call(ctx, "", "Target.attachToTarget", map[string]any{"targetId": tr.TargetID, "flatten": true})
	if err != nil {
		return
	}
	var ar struct {
		SessionID string `json:"sessionId"`
	}
	if json.Unmarshal(rawA, &ar) != nil || ar.SessionID == "" {
		return
	}

	ck := browser.DefaultContext()
	if msg.Context != nil {
		ck = *msg.Context
	}
	t := &tab{
		tabID:     msg.TabID,
		targetID:  tr.TargetID,
		sessionID: ar.SessionID,
		widthPt:   w,
		heightPt:  ht,
		scale:     sc,
		snap: browser.TabSnapshot{
			TabID:       msg.TabID,
			URL:         msg.URL,
			Loading:     true,
			Zoom:        1.0,
			Cursor:      browser.CursorDefault,
			Context:     ck,
			AgentDriven: msg.AgentDriven,
		},
		ring:    &shmRing{tabID: msg.TabID, shmDir: filepath.Join(s.profileDir, "shm")},
		frameCh: make(chan scFrame, 1),
		stopCh:  make(chan struct{}),
	}

	s.mu.Lock()
	if pr, ok := s.pendingResize[msg.TabID]; ok {
		delete(s.pendingResize, msg.TabID)
		t.widthPt, t.heightPt, t.scale = pr.widthPt, pr.heightPt, pr.scale
	}
	awake := msg.Focused || s.visible[msg.TabID] || s.unthrottled[msg.TabID]
	t.awake.Store(awake)
	s.tabs[msg.TabID] = t
	s.bySession[t.sessionID] = t
	s.mu.Unlock()

	// Decode independent JPEGs concurrently. The single-slot input still drops
	// stale work, and paintFrame publishes completions in capture order.
	for range min(3, max(1, runtime.GOMAXPROCS(0)-1)) {
		go s.decodeLoop(t)
	}

	for _, dom := range []string{"Runtime.enable", "Log.enable", "Network.enable", "DOM.enable", "Accessibility.enable"} {
		_ = cdp.Send(t.sessionID, dom, nil)
	}
	_, _ = cdp.Call(ctx, t.sessionID, "Page.enable", nil)
	t.resizeMu.Lock()
	s.mu.Lock()
	curW, curH, curSc := t.widthPt, t.heightPt, t.scale
	uaParams := s.uaParams
	t.lastApplyAt = time.Now()
	s.mu.Unlock()
	if uaParams != nil {
		_, _ = cdp.Call(ctx, t.sessionID, "Emulation.setUserAgentOverride", uaParams)
	}
	wInt := max(int(math.Round(float64(curW))), 1)
	hInt := max(int(math.Round(float64(curH))), 1)
	_, _ = cdp.Call(ctx, t.sessionID, "Emulation.setDeviceMetricsOverride", map[string]any{
		"width": wInt, "height": hInt, "screenWidth": wInt, "screenHeight": hInt,
		"deviceScaleFactor": float64(curSc), "mobile": false,
	})
	if dark != nil {
		s.applyColorScheme(cdp, t.sessionID, *dark)
	}
	if awake {
		s.startScreencast(t, cdp)
	}
	t.resizeMu.Unlock()
	s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &t.snap})

	if msg.URL != "" && !strings.EqualFold(msg.URL, "about:blank") {
		_, _ = cdp.Call(ctx, t.sessionID, "Page.navigate", map[string]any{"url": msg.URL})
		go func() {
			time.Sleep(150 * time.Millisecond)
			s.refreshMeta(t, cdp)
		}()
	} else {
		s.mu.Lock()
		t.snap.Loading = false
		cp := t.snap
		s.mu.Unlock()
		s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &cp})
	}
}

func (s *engineState) decodeLoop(t *tab) {
	var raw []byte
	for {
		select {
		case <-t.stopCh:
			return
		case fr := <-t.frameCh:
			if !t.awake.Load() {
				continue
			}
			var err error
			raw, err = base64.StdEncoding.AppendDecode(raw[:0], []byte(fr.data))
			if err != nil {
				continue
			}
			var img image.Image
			var rgba *image.RGBA
			if decodeNativeScreencastJPEG != nil {
				rgba = screencastRGBABuffers.Get().(*image.RGBA)
				if decodeNativeScreencastJPEG(raw, rgba) {
					img = rgba
				} else {
					screencastRGBABuffers.Put(rgba)
					rgba = nil
				}
			}
			if img == nil {
				img, _, err = image.Decode(bytes.NewReader(raw))
				if err != nil {
					continue
				}
			}
			var frameScale float32
			if fr.deviceWidth > 0 && img.Bounds().Dx() > 0 {
				frameScale = float32(float64(img.Bounds().Dx()) / fr.deviceWidth)
			} else {
				s.mu.Lock()
				frameScale = t.scale
				s.mu.Unlock()
			}
			t.paintFrame(fr.id, frameScale, img, s.hub)
			if rgba != nil {
				screencastRGBABuffers.Put(rgba)
			}
		}
	}
}

func (s *engineState) startScreencast(t *tab, cdp *cdpClient) {
	if t == nil || cdp == nil {
		return
	}
	s.mu.Lock()
	mw := max(int(math.Round(float64(t.widthPt*t.scale))), 1)
	mh := max(int(math.Round(float64(t.heightPt*t.scale))), 1)
	s.mu.Unlock()
	_ = cdp.Send(t.sessionID, "Page.startScreencast", map[string]any{
		"format": "jpeg", "quality": 88, "maxWidth": mw, "maxHeight": mh, "everyNthFrame": 1,
	})
}

func (s *engineState) restartScreencast(t *tab) {
	s.mu.Lock()
	cdp := s.cdp
	s.mu.Unlock()
	if t == nil || cdp == nil {
		return
	}
	_ = cdp.Send(t.sessionID, "Page.stopScreencast", nil)
	s.startScreencast(t, cdp)
}

func (s *engineState) closeTab(id uint64, notify bool) {
	s.mu.Lock()
	delete(s.visible, id)
	delete(s.unthrottled, id)
	delete(s.pendingResize, id)
	t := s.tabs[id]
	delete(s.tabs, id)
	if t != nil {
		delete(s.bySession, t.sessionID)
	}
	cdp := s.cdp
	s.mu.Unlock()
	if t != nil {
		t.stop()
		t.releaseFrames()
		if cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.stopScreencast", nil)
			_ = cdp.Send("", "Target.closeTarget", map[string]any{"targetId": t.targetID})
		}
	}
	if notify {
		s.hub.sendControl(browser.EngineMsg{Type: "tab_closed", TabID: id})
	}
}

func (s *engineState) reconcileResidency() {
	s.mu.Lock()
	cdp := s.cdp
	type act struct {
		t     *tab
		awake bool
		unfrz bool
	}
	var list []act
	for id, t := range s.tabs {
		want := s.visible[id] || s.unthrottled[id]
		prev := t.awake.Swap(want)
		if want != prev {
			unfrz := false
			if want && t.frozen {
				t.frozen = false
				unfrz = true
			}
			list = append(list, act{t: t, awake: want, unfrz: unfrz})
		}
	}
	s.mu.Unlock()
	for _, a := range list {
		if a.awake {
			if a.unfrz && cdp != nil {
				_ = cdp.Send(a.t.sessionID, "Page.setWebLifecycleState", map[string]any{"state": "active"})
			}
			s.startScreencast(a.t, cdp)
		} else {
			if cdp != nil {
				_ = cdp.Send(a.t.sessionID, "Page.stopScreencast", nil)
			}
			a.t.releaseFrames()
		}
	}
}

func (s *engineState) setFrozen(id uint64, frozen bool) {
	s.mu.Lock()
	t := s.tabs[id]
	cdp := s.cdp
	if t == nil || t.frozen == frozen {
		s.mu.Unlock()
		return
	}
	t.frozen = frozen
	s.mu.Unlock()
	if cdp != nil {
		st := "active"
		if frozen {
			st = "frozen"
		}
		_ = cdp.Send(t.sessionID, "Page.setWebLifecycleState", map[string]any{"state": st})
	}
}

func (s *engineState) resizeTab(id uint64, w, ht, sc float32) {
	if w < 1 || ht < 1 {
		return
	}
	if sc < 1 {
		sc = 1
	}
	now := time.Now()
	s.mu.Lock()
	t := s.tabs[id]
	cdp := s.cdp
	if t == nil {
		s.pendingResize[id] = pendingViewport{widthPt: w, heightPt: ht, scale: sc}
		s.mu.Unlock()
		return
	}
	changed := math.Abs(float64(t.widthPt-w)) > 0.5 || math.Abs(float64(t.heightPt-ht)) > 0.5 || math.Abs(float64(t.scale-sc)) > 0.01
	shouldApply := changed || (t.awake.Load() && now.Sub(t.lastApplyAt) >= 200*time.Millisecond)
	if changed {
		t.widthPt, t.heightPt, t.scale = w, ht, sc
	}
	if shouldApply {
		t.lastApplyAt = now
	}
	s.mu.Unlock()
	if shouldApply && cdp != nil {
		seq := t.resizeSeq.Add(1)
		go s.applyTabResize(t, cdp, seq)
	}
}

func (s *engineState) applyTabResize(t *tab, cdp *cdpClient, seq uint64) {
	t.resizeMu.Lock()
	defer t.resizeMu.Unlock()
	if t.resizeSeq.Load() != seq {
		return
	}
	s.mu.Lock()
	w, ht, sc := t.widthPt, t.heightPt, t.scale
	awake := t.awake.Load()
	s.mu.Unlock()

	wInt := max(int(math.Round(float64(w))), 1)
	hInt := max(int(math.Round(float64(ht))), 1)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	_, _ = cdp.Call(ctx, t.sessionID, "Emulation.setDeviceMetricsOverride", map[string]any{
		"width": wInt, "height": hInt, "screenWidth": wInt, "screenHeight": hInt,
		"deviceScaleFactor": float64(sc), "mobile": false,
	})
	if t.resizeSeq.Load() != seq {
		return
	}
	if awake {
		s.restartScreencast(t)
	}
}

func (s *engineState) setZoom(id uint64, factor float64) {
	if factor <= 0 {
		factor = 1
	}
	s.mu.Lock()
	t := s.tabs[id]
	cdp := s.cdp
	if t == nil {
		s.mu.Unlock()
		return
	}
	t.snap.Zoom = factor
	cp := t.snap
	s.mu.Unlock()
	if cdp != nil {
		_ = cdp.Send(t.sessionID, "Runtime.evaluate", map[string]any{"expression": fmt.Sprintf("document.documentElement.style.zoom=%g", factor)})
	}
	s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &cp})
}

func (s *engineState) setColorScheme(dark bool) {
	s.mu.Lock()
	s.dark = &dark
	cdp := s.cdp
	var sids []string
	for _, t := range s.tabs {
		sids = append(sids, t.sessionID)
	}
	s.mu.Unlock()
	if cdp != nil {
		for _, sid := range sids {
			s.applyColorScheme(cdp, sid, dark)
		}
	}
}

func (s *engineState) applyColorScheme(cdp *cdpClient, sid string, dark bool) {
	v := "light"
	if dark {
		v = "dark"
	}
	_ = cdp.Send(sid, "Emulation.setEmulatedMedia", map[string]any{
		"features": []map[string]any{{"name": "prefers-color-scheme", "value": v}},
	})
}

func (s *engineState) navHistoryDelta(id uint64, delta int) {
	s.setFrozen(id, false)
	t, cdp := s.lookup(id)
	if t == nil || cdp == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	raw, err := cdp.Call(ctx, t.sessionID, "Page.getNavigationHistory", nil)
	if err != nil {
		return
	}
	var h struct {
		CurrentIndex int `json:"currentIndex"`
		Entries      []struct {
			ID int `json:"id"`
		} `json:"entries"`
	}
	if json.Unmarshal(raw, &h) != nil {
		return
	}
	next := h.CurrentIndex + delta
	if next >= 0 && next < len(h.Entries) {
		_ = cdp.Send(t.sessionID, "Page.navigateToHistoryEntry", map[string]any{"entryId": h.Entries[next].ID})
	}
}

func (s *engineState) handleMouseButton(msg browser.HostMsg) {
	s.mu.Lock()
	t := s.tabs[msg.TabID]
	cdp := s.cdp
	if t == nil || cdp == nil {
		s.mu.Unlock()
		return
	}
	btn, mask := "left", 1
	switch msg.Button {
	case browser.PointerSecondary:
		btn, mask = "right", 2
	case browser.PointerMiddle:
		btn, mask = "middle", 4
	}
	evType := "mousePressed"
	if msg.Up {
		evType = "mouseReleased"
		t.heldButtons &^= mask
	} else {
		t.heldButtons |= mask
	}
	buttons, sid := t.heldButtons, t.sessionID
	s.mu.Unlock()

	clicks := max(int(msg.Clicks), 1)
	_ = cdp.Send(sid, "Input.dispatchMouseEvent", map[string]any{
		"type": evType, "x": float64(msg.X), "y": float64(msg.Y),
		"button": btn, "buttons": buttons, "clickCount": clicks, "modifiers": cdpMods(msg.Mods),
	})
}

func (s *engineState) handleKey(msg browser.HostMsg) {
	t, cdp := s.lookup(msg.TabID)
	if t == nil || cdp == nil {
		return
	}
	mods := cdpMods(msg.Mods)
	if msg.Text != "" {
		for _, ch := range msg.Text {
			str := string(ch)
			vk := asciiVK(ch)
			if msg.Down {
				_ = cdp.Send(t.sessionID, "Input.dispatchKeyEvent", map[string]any{
					"type": "keyDown", "key": str, "text": str, "unmodifiedText": str,
					"windowsVirtualKeyCode": vk, "modifiers": mods,
				})
			} else {
				_ = cdp.Send(t.sessionID, "Input.dispatchKeyEvent", map[string]any{
					"type": "keyUp", "key": str, "windowsVirtualKeyCode": vk, "modifiers": mods,
				})
			}
		}
		return
	}
	if vk, ok := namedVK[msg.Named]; ok {
		evType := "keyUp"
		if msg.Down {
			evType = "rawKeyDown"
		}
		p := map[string]any{"type": evType, "key": msg.Named, "code": msg.Named, "windowsVirtualKeyCode": vk, "modifiers": mods}
		if msg.Down && msg.Named == "Enter" {
			p["type"] = "keyDown"
			p["text"] = "\r"
		}
		_ = cdp.Send(t.sessionID, "Input.dispatchKeyEvent", p)
	}
}

func (s *engineState) handleFind(msg browser.HostMsg) {
	t, cdp := s.lookup(msg.TabID)
	if t == nil || cdp == nil {
		return
	}
	qJSON, _ := json.Marshal(msg.Query)
	expr := fmt.Sprintf(`(function(q,cs,back){if(!q)return{count:0,active:0};var ok=window.find(q,cs,back,true,false,false,false);var txt=document.body?document.body.innerText:"";var re=new RegExp(q.replace(/[.*+?^${}()|[\]\\]/g,'\\$&'),cs?'g':'gi');var m=txt.match(re);var c=m?m.length:0;return{count:c,active:ok&&c>0?1:0};})(%s,%v,%v)`, string(qJSON), msg.MatchCase, !msg.Forward)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	raw, err := cdp.Call(ctx, t.sessionID, "Runtime.evaluate", map[string]any{"expression": expr, "returnByValue": true})
	if err != nil {
		return
	}
	var out struct {
		Result struct {
			Value struct {
				Count  uint32 `json:"count"`
				Active uint32 `json:"active"`
			} `json:"value"`
		} `json:"result"`
	}
	_ = json.Unmarshal(raw, &out)
	s.hub.sendControl(browser.EngineMsg{Type: "find_result", TabID: msg.TabID, Count: out.Result.Value.Count, ActiveMatch: out.Result.Value.Active, FinalUpdate: true})
}

func (s *engineState) handleCDPCall(msg browser.HostMsg) {
	s.setFrozen(msg.TabID, false)
	t, cdp := s.lookup(msg.TabID)
	if t == nil || cdp == nil {
		s.hub.sendControl(browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: false, Result: json.RawMessage(`{"message":"tab not open in engine"}`)})
		return
	}
	sid := t.sessionID
	if msg.SessionID != "" {
		sid = msg.SessionID
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	res, err := cdp.Call(ctx, sid, msg.Method, msg.Params)
	if err != nil {
		eb, _ := json.Marshal(map[string]any{"message": err.Error()})
		s.hub.sendControl(browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: false, Result: eb})
		return
	}
	s.hub.sendControl(browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: true, Result: res})
}

func (s *engineState) onCDPEvent(sid, method string, params json.RawMessage) {
	s.mu.Lock()
	t := s.bySession[sid]
	cdp := s.cdp
	s.mu.Unlock()
	if t == nil {
		return
	}
	switch method {
	case "Page.screencastFrame":
		var fr struct {
			Data      string `json:"data"`
			SessionID int64  `json:"sessionId"`
			Metadata  struct {
				DeviceWidth float64 `json:"deviceWidth"`
			} `json:"metadata"`
		}
		if json.Unmarshal(params, &fr) == nil {
			// Ack every frame, including frames the latest-wins decoder queue drops.
			// Otherwise Chromium can exhaust its in-flight screencast quota.
			if cdp != nil {
				_ = cdp.Send(sid, "Page.screencastFrameAck", map[string]any{"sessionId": fr.SessionID})
			}
			id := t.frameSeq.Add(1)
			if fr.Data == "" || !t.awake.Load() {
				return
			}
			select {
			case <-t.frameCh:
			default:
			}
			select {
			case t.frameCh <- scFrame{id: id, data: fr.Data, deviceWidth: fr.Metadata.DeviceWidth}:
			default:
			}
		}
	case "Page.frameStartedLoading":
		s.mu.Lock()
		t.snap.Loading = true
		cp := t.snap
		s.mu.Unlock()
		s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &cp})
	case "Page.frameStoppedLoading", "Page.loadEventFired":
		s.mu.Lock()
		t.snap.Loading = false
		cp := t.snap
		s.mu.Unlock()
		s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &cp})
		go s.refreshMeta(t, cdp)
	case "Page.frameNavigated":
		var ev struct {
			Frame struct {
				ParentID string `json:"parentId"`
				URL      string `json:"url"`
			} `json:"frame"`
		}
		if json.Unmarshal(params, &ev) == nil && ev.Frame.ParentID == "" && ev.Frame.URL != "" {
			s.mu.Lock()
			t.snap.URL = ev.Frame.URL
			t.snap.Document++
			t.snap.LoadError = ""
			cp := t.snap
			s.mu.Unlock()
			s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &cp})
			go s.refreshMeta(t, cdp)
		}
	case "Page.javascriptDialogOpening":
		var ev struct {
			URL, Message, Type, DefaultPrompt string
		}
		if json.Unmarshal(params, &ev) == nil {
			kind := browser.DialogKind(ev.Type)
			if ev.Type == "beforeunload" {
				kind = browser.DialogLeave
			}
			s.hub.sendControl(browser.EngineMsg{
				Type:  "dialog_opened",
				TabID: t.tabID,
				Dialog: &browser.PageDialog{
					ID: t.dialogSeq.Add(1), Kind: kind, Origin: ev.URL, Message: ev.Message, DefaultText: ev.DefaultPrompt,
				},
			})
		}
	case "Runtime.consoleAPICalled", "Runtime.exceptionThrown", "Log.entryAdded", "Network.loadingFailed":
		s.hub.sendControl(browser.EngineMsg{Type: "cdp_event", TabID: t.tabID, Method: method, Params: params})
	}
}

func (s *engineState) refreshMeta(t *tab, cdp *cdpClient) {
	if t == nil || cdp == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	var title string
	if raw, err := cdp.Call(ctx, t.sessionID, "Runtime.evaluate", map[string]any{"expression": "document.title||''", "returnByValue": true}); err == nil {
		var r struct {
			Result struct {
				Value string `json:"value"`
			} `json:"result"`
		}
		if json.Unmarshal(raw, &r) == nil {
			title = r.Result.Value
		}
	}
	var canBack, canFwd bool
	if raw, err := cdp.Call(ctx, t.sessionID, "Page.getNavigationHistory", nil); err == nil {
		var h struct {
			CurrentIndex int `json:"currentIndex"`
			Entries      []struct {
				ID int `json:"id"`
			} `json:"entries"`
		}
		if json.Unmarshal(raw, &h) == nil {
			canBack = h.CurrentIndex > 0
			canFwd = h.CurrentIndex >= 0 && h.CurrentIndex+1 < len(h.Entries)
		}
	}
	s.mu.Lock()
	changed := false
	if title != "" && t.snap.Title != title {
		t.snap.Title = title
		changed = true
	}
	if t.snap.CanGoBack != canBack || t.snap.CanGoForward != canFwd {
		t.snap.CanGoBack, t.snap.CanGoForward = canBack, canFwd
		changed = true
	}
	cp := t.snap
	s.mu.Unlock()
	if changed {
		s.hub.sendControl(browser.EngineMsg{Type: "tab_update", Tab: &cp})
	}
}

func cdpMods(bits uint8) int {
	m := 0
	if bits&browser.ModAlt != 0 {
		m |= 1
	}
	if bits&browser.ModCtrl != 0 {
		m |= 2
	}
	if bits&browser.ModCmd != 0 {
		m |= 4
	}
	if bits&browser.ModShift != 0 {
		m |= 8
	}
	return m
}

func asciiVK(ch rune) int {
	if ch >= 'a' && ch <= 'z' {
		return int(unicode.ToUpper(ch))
	}
	return int(ch)
}

var namedVK = map[string]int{
	"Enter": 0x0D, "Backspace": 0x08, "Delete": 0x2E, "Tab": 0x09, "Escape": 0x1B,
	"ArrowLeft": 0x25, "ArrowUp": 0x26, "ArrowRight": 0x27, "ArrowDown": 0x28,
	"Home": 0x24, "End": 0x23, "PageUp": 0x21, "PageDown": 0x22,
	"F1": 0x70, "F2": 0x71, "F3": 0x72, "F4": 0x73, "F5": 0x74, "F6": 0x75,
	"F7": 0x76, "F8": 0x77, "F9": 0x78, "F10": 0x79, "F11": 0x7A, "F12": 0x7B,
}

func findChromiumBinary() (string, error) {
	if env := strings.TrimSpace(os.Getenv("KEPHAL_CHROMIUM_BIN")); env != "" {
		if st, err := os.Stat(env); err == nil && !st.IsDir() {
			return env, nil
		}
	}
	var cands []string
	switch runtime.GOOS {
	case "windows":
		pf, pf86, loc := os.Getenv("ProgramFiles"), os.Getenv("ProgramFiles(x86)"), os.Getenv("LocalAppData")
		cands = []string{
			filepath.Join(pf, "Google", "Chrome", "Application", "chrome.exe"),
			filepath.Join(pf86, "Google", "Chrome", "Application", "chrome.exe"),
			filepath.Join(loc, "Google", "Chrome", "Application", "chrome.exe"),
			filepath.Join(pf, "Microsoft", "Edge", "Application", "msedge.exe"),
			filepath.Join(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
		}
	case "darwin":
		cands = []string{
			"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
			"/Applications/Chromium.app/Contents/MacOS/Chromium",
			"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
		}
	default:
		cands = []string{"/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser"}
	}
	for _, c := range cands {
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, nil
		}
	}
	for _, n := range []string{"google-chrome", "chromium", "chromium-browser", "chrome", "msedge"} {
		if p, err := exec.LookPath(n); err == nil {
			return p, nil
		}
	}
	return "", errors.New("no Chromium executable found")
}
