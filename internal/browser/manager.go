package browser

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	cefentry "vortex-browser-engine/entry"
	"vortex/internal/browser/policy"
)

// TabRecord is the Daemon's authoritative state for a browser tab owned by a Vortex Thread.
type TabRecord struct {
	Snapshot      TabSnapshot       `json:"snapshot"`
	ThreadID      string            `json:"thread_id"`
	Residency     ResidencyState    `json:"residency"`
	Refusal       string            `json:"refusal,omitempty"`
	FindQuery     string            `json:"find_query,omitempty"`
	FindCount     uint32            `json:"find_count,omitempty"`
	FindActive    uint32            `json:"find_active,omitempty"`
	PendingDialog *PageDialog       `json:"pending_dialog,omitempty"`
	PendingPerm   *PermissionPrompt `json:"pending_permission,omitempty"`
	BlockedPopup  string            `json:"blocked_popup,omitempty"`
	Downloads     []DownloadFile    `json:"downloads,omitempty"`
	Unseen        bool              `json:"unseen,omitempty"`
	RevealedAt    time.Time         `json:"revealed_at,omitempty"`
	Diagnostics   []DiagnosticEntry `json:"-"`
	favicon       tabFavicon
}

// DiagnosticEntry captures bounded console/network/page errors for AI agent inspection.
type DiagnosticEntry struct {
	Timestamp time.Time `json:"timestamp"`
	Level     string    `json:"level"`
	Kind      string    `json:"kind"` // "console" | "exception" | "network"
	Message   string    `json:"message"`
	URL       string    `json:"url,omitempty"`
}

// HistoryEntry records visited URLs for address bar autocomplete and recent pages.
type HistoryEntry struct {
	URL       string    `json:"url"`
	Title     string    `json:"title"`
	VisitedAt time.Time `json:"visited_at"`
	Visits    int       `json:"visits"`
}

// ConnectInfo gives the MyGo GUI everything it needs to attach directly to the
// Sidecar's high-frequency SHM/input data-plane socket.
type ConnectInfo struct {
	Status        EngineStatus `json:"status"`
	SocketPath    string       `json:"socket_path,omitempty"`
	ChromiumMajor uint32       `json:"chromium_major,omitempty"`
	EnginePID     uint32       `json:"engine_pid,omitempty"`
	ShmFrames     bool         `json:"shm_frames,omitempty"`
	Hung          bool         `json:"hung,omitempty"`
	Install       InstallState `json:"install"`
}

type persistedState struct {
	History     []HistoryEntry     `json:"history,omitempty"`
	SiteZoom    map[string]float64 `json:"site_zoom,omitempty"`
	Permissions map[string]bool    `json:"permissions,omitempty"` // "<origin>|<kind>" -> allow
}

type cdpWaiter struct {
	ch chan cdpReply
}

type cdpReply struct {
	ok     bool
	result json.RawMessage
}

// Manager is the daemon-scoped coordinator for the out-of-process CEF 156 sidecar,
// multi-tab session isolation, 3-tier memory residency, URL/CDP policy, history/zoom
// persistence, and AI Agent automation.
type Manager struct {
	dataDir    string
	profileDir string
	sockPath   string
	installer  *Installer

	mu             sync.RWMutex
	ensureMu       sync.Mutex
	readyWake      chan struct{}
	allowInProcess bool
	inProc         *cefentry.InProcessServer
	conn           *SidecarConn
	status         EngineStatus
	chromiumMajor uint32
	enginePID     uint32
	shmFrames     bool
	hung          bool
	lastErr       string

	tabs         map[uint64]*TabRecord
	threadTabs   map[string][]uint64
	visibleTabs  map[uint64]bool
	unthrottled  map[uint64]int // refcount of active agent RPC holds per tab
	cdpWaiters   map[uint64]*cdpWaiter
	persisted    persistedState
	nextTabID    atomic.Uint64
	nextReqID    atomic.Uint64
	revision     atomic.Uint64
	faviconSlots chan struct{}

	stopCh   chan struct{}
	stopOnce sync.Once
	onChange func()
}

// NewManager initializes a daemon-scoped browser Manager storing its profile,
// installed engine, and state under dataDir.
func NewManager(dataDir string, onChange func()) *Manager {
	m := &Manager{
		dataDir:      dataDir,
		profileDir:   filepath.Join(dataDir, "browser-profile"),
		sockPath:     EngineSocketPath(dataDir),
		installer:    NewInstaller(dataDir),
		status:       EngineNotInstalled,
		tabs:         make(map[uint64]*TabRecord),
		threadTabs:   make(map[string][]uint64),
		visibleTabs:  make(map[uint64]bool),
		unthrottled:  make(map[uint64]int),
		cdpWaiters:   make(map[uint64]*cdpWaiter),
		faviconSlots: make(chan struct{}, 3),
		persisted: persistedState{
			SiteZoom:    make(map[string]float64),
			Permissions: make(map[string]bool),
		},
		stopCh:    make(chan struct{}),
		readyWake: make(chan struct{}, 1),
		onChange:  onChange,
	}
	m.nextTabID.Store(1)
	m.nextReqID.Store(100)
	m.revision.Store(1)
	if _, err := ResolveInstalledEngine(dataDir); err == nil {
		m.status = EngineInstalled
	}
	m.loadPersisted()
	go m.residencyLoop()
	return m
}

// SetInProcessEngine allows the Windows GUI to host CEF when
// VORTEX_BROWSER_OUT_OF_PROCESS is explicitly set to 0.
func (m *Manager) SetInProcessEngine(allow bool) {
	m.mu.Lock()
	m.allowInProcess = allow
	m.mu.Unlock()
}

func (m *Manager) shouldUseInProcessEngine() bool {
	if runtime.GOOS != "windows" {
		return false
	}
	if strings.TrimSpace(os.Getenv("VORTEX_BROWSER_OUT_OF_PROCESS")) != "0" {
		return false
	}
	if exe, err := os.Executable(); err == nil && isGoTestBinary(exe) {
		return false
	}
	m.mu.RLock()
	allow := m.allowInProcess
	m.mu.RUnlock()
	return allow
}

func (m *Manager) Shutdown() {
	m.stopOnce.Do(func() { close(m.stopCh) })
	m.installer.Cancel()
	m.mu.Lock()
	conn := m.conn
	inProc := m.inProc
	m.conn = nil
	m.inProc = nil
	m.mu.Unlock()
	if conn != nil {
		conn.Close(true)
	}
	if inProc != nil {
		inProc.Close()
	}
}

func (m *Manager) notify() {
	m.revision.Add(1)
	if m.onChange != nil {
		m.onChange()
	}
}

// Revision lets the desktop notice browser updates covered by an app snapshot
// even if they arrived between its event poll and the snapshot's cutoff.
func (m *Manager) Revision() uint64 { return m.revision.Load() }

// ConnectInfo returns current engine availability and the AF_UNIX data-plane socket path.
func (m *Manager) ConnectInfo() ConnectInfo {
	m.mu.RLock()
	st := m.status
	if st == EngineNotInstalled {
		if _, err := ResolveInstalledEngine(m.dataDir); err == nil {
			st = EngineInstalled
		}
	}
	info := ConnectInfo{
		Status:        st,
		SocketPath:    m.sockPath,
		ChromiumMajor: m.chromiumMajor,
		EnginePID:     m.enginePID,
		ShmFrames:     m.shmFrames,
		Hung:          m.hung,
		Install:       m.installer.State(),
	}
	if info.Install.Status == EngineDownloading || info.Install.Status == EngineVerifying {
		info.Status = info.Install.Status
	}
	if m.lastErr != "" && info.Install.Error == "" {
		info.Install.Error = m.lastErr
	}
	m.mu.RUnlock()
	return info
}

// StartInstall triggers an asynchronous resumable download/verify of the CEF sidecar.
func (m *Manager) StartInstall(ctx context.Context, sourceOverride string) InstallState {
	return m.installer.StartDownload(ctx, sourceOverride, func(eng *InstalledEngine, err error) {
		m.mu.Lock()
		if err != nil {
			m.status = EngineFailed
			m.lastErr = err.Error()
		} else {
			m.status = EngineInstalled
			m.lastErr = ""
		}
		m.mu.Unlock()
		m.notify()
	})
}

// EnsureEngine ensures the CEF sidecar is running and attached on the control socket.
// Serialized by ensureMu so concurrent prewarm / open / agent calls never double-spawn
// competing sidecars against the same AF_UNIX socket and Chromium profile directory.
func (m *Manager) EnsureEngine(ctx context.Context) error {
	m.mu.RLock()
	if m.conn != nil && m.status == EngineReady {
		m.mu.RUnlock()
		return nil
	}
	m.mu.RUnlock()

	m.ensureMu.Lock()
	defer m.ensureMu.Unlock()

	m.mu.Lock()
	if m.conn != nil && m.status == EngineReady {
		m.mu.Unlock()
		return nil
	}
	if m.conn != nil && m.status == EngineConnecting {
		sc := m.conn
		m.mu.Unlock()
		return m.waitReady(ctx, sc)
	}
	m.status = EngineConnecting
	m.lastErr = ""
	sockPath := m.sockPath
	profileDir := m.profileDir
	m.mu.Unlock()

	cb := SidecarCallbacks{
		OnReady:       m.onEngineReady,
		OnMessage:     m.onEngineMessage,
		OnDisconnect:  m.onEngineDisconnect,
		OnHungChanged: m.onEngineHung,
	}

	useInProc := m.shouldUseInProcessEngine()
	m.mu.RLock()
	hasInProc := m.inProc != nil
	m.mu.RUnlock()

	// Reconnect to our own active in-process server (or an external sidecar
	// within its 15s reconnect grace when running out-of-process).
	if !useInProc || hasInProc {
		if sc, err := DialSidecar(ctx, sockPath, "control", cb); err == nil {
			m.mu.Lock()
			m.conn = sc
			m.mu.Unlock()
			return m.waitReady(ctx, sc)
		}
	}

	eng, err := ResolveInstalledEngine(m.dataDir)
	if err != nil {
		m.mu.Lock()
		m.status = EngineNotInstalled
		m.lastErr = err.Error()
		m.mu.Unlock()
		return fmt.Errorf("browser engine is not installed (set VORTEX_BROWSER_ENGINE_BIN or install via Browser panel): %w", err)
	}

	if useInProc && !eng.Override && eng.CEFDir != "" {
		srv, serr := cefentry.StartInProcess(ctx, cefentry.InProcessOptions{
			SocketPath: sockPath,
			ProfileDir: profileDir,
			CEFDir:     eng.CEFDir,
		})
		if serr == nil {
			m.mu.Lock()
			m.inProc = srv
			m.mu.Unlock()
			sc, derr := DialSidecar(ctx, sockPath, "control", cb)
			if derr != nil {
				m.mu.Lock()
				m.status = EngineFailed
				m.lastErr = derr.Error()
				m.mu.Unlock()
				return fmt.Errorf("connect in-process browser engine: %w", derr)
			}
			m.mu.Lock()
			m.conn = sc
			m.mu.Unlock()
			return m.waitReady(ctx, sc)
		}
		// If in-process CEF failed to start (e.g., already shut down), fall back to out-of-process sidecar.
	}

	sc, err := SpawnAndAttachSidecarWithArgs(ctx, eng.BinaryPath, eng.ExtraArgs, eng.ExtraEnv, sockPath, profileDir, cb)
	if err != nil {
		m.mu.Lock()
		m.status = EngineFailed
		m.lastErr = err.Error()
		m.mu.Unlock()
		return err
	}
	m.mu.Lock()
	m.conn = sc
	m.mu.Unlock()
	return m.waitReady(ctx, sc)
}

func (m *Manager) waitReady(ctx context.Context, sc *SidecarConn) error {
	deadline := time.NewTimer(connectDeadline)
	defer deadline.Stop()
	for {
		m.mu.RLock()
		ready := m.conn == sc && m.status == EngineReady
		m.mu.RUnlock()
		if ready {
			return nil
		}
		select {
		case <-m.readyWake:
		case <-sc.Done():
			return errors.New("browser engine disconnected before ready")
		case <-deadline.C:
			return errors.New("browser engine timed out waiting for ready")
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func (m *Manager) onEngineReady(msg EngineMsg) {
	m.mu.Lock()
	m.status = EngineReady
	m.chromiumMajor = msg.ChromiumMajor
	m.enginePID = msg.PID
	m.shmFrames = msg.ShmFrames
	m.hung = false
	m.lastErr = ""
	m.mu.Unlock()
	select {
	case m.readyWake <- struct{}{}:
	default:
	}
	m.notify()
}

func (m *Manager) onEngineDisconnect(err error) {
	m.mu.Lock()
	if err != nil {
		m.lastErr = err.Error()
	}
	m.conn = nil
	m.hung = false
	if _, ierr := ResolveInstalledEngine(m.dataDir); ierr == nil {
		m.status = EngineInstalled
	} else {
		m.status = EngineNotInstalled
	}
	// Fail all in-flight CDP waiters cleanly.
	for id, w := range m.cdpWaiters {
		w.ch <- cdpReply{ok: false, result: json.RawMessage(`{"message":"browser engine disconnected"}`)}
		delete(m.cdpWaiters, id)
	}
	m.mu.Unlock()
	m.notify()
}

func (m *Manager) onEngineHung(hung bool) {
	m.mu.Lock()
	m.hung = hung
	m.mu.Unlock()
	m.notify()
}

func isBlankTabURL(raw string) bool {
	u := strings.TrimSpace(raw)
	return u == "" || strings.EqualFold(u, "about:blank")
}

func (m *Manager) onEngineMessage(msg EngineMsg) {
	switch msg.Type {
	case "tab_list":
		m.mu.Lock()
		now := time.Now()
		for _, snap := range msg.Tabs {
			if isBlankTabURL(snap.URL) {
				snap.Loading = false
			}
			rec, ok := m.tabs[snap.TabID]
			if !ok {
				rec = &TabRecord{
					Snapshot:  snap,
					Residency: ResidencyState{Phase: PhaseActive, Since: now},
				}
				m.tabs[snap.TabID] = rec
			} else {
				rec.Snapshot = snap
				StepResidency(&rec.Residency, ResidencyEvent{Kind: ResEngineConfirmed, Now: now, Awake: m.visibleTabs[snap.TabID]})
			}
			m.syncFaviconLocked(rec)
		}
		m.mu.Unlock()
		m.notify()

	case "tab_update":
		if msg.Tab == nil {
			return
		}
		snap := *msg.Tab
		if isBlankTabURL(snap.URL) {
			snap.Loading = false
		}
		m.mu.Lock()
		now := time.Now()
		rec, ok := m.tabs[snap.TabID]
		if !ok {
			rec = &TabRecord{Snapshot: snap, Residency: ResidencyState{Phase: PhaseActive, Since: now}}
			m.tabs[snap.TabID] = rec
		} else {
			prevURL := rec.Snapshot.URL
			rec.Snapshot = snap
			if prevURL != snap.URL {
				rec.Refusal = ""
				rec.BlockedPopup = ""
			}
			StepResidency(&rec.Residency, ResidencyEvent{Kind: ResEngineConfirmed, Now: now, Awake: m.visibleTabs[snap.TabID] || m.unthrottled[snap.TabID] > 0})
		}
		if !snap.Loading && snap.URL != "" && snap.URL != "about:blank" {
			m.recordHistoryLocked(snap.URL, snap.Title)
		}
		m.syncFaviconLocked(rec)
		m.mu.Unlock()
		m.notify()

	case "tab_closed":
		m.mu.Lock()
		m.forgetTabLocked(msg.TabID)
		m.mu.Unlock()
		m.notify()

	case "refused":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			rec.Refusal = msg.Reason
		}
		m.mu.Unlock()
		m.notify()

	case "popup_blocked":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			rec.BlockedPopup = msg.URL
		}
		m.mu.Unlock()
		m.notify()

	case "popup_open":
		if code := policy.CheckNavigation(msg.URL, true, false); code == policy.RefusalNone {
			m.mu.RLock()
			parent := m.tabs[msg.TabID]
			var tid string
			if parent != nil {
				tid = parent.ThreadID
			}
			m.mu.RUnlock()
			go func() {
				_, _ = m.OpenTab(context.Background(), OpenTabOptions{
					ThreadID: tid,
					URL:      msg.URL,
					Focused:  !msg.Background,
				})
			}()
		}

	case "find_result":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			rec.FindCount = msg.Count
			rec.FindActive = msg.ActiveMatch
		}
		m.mu.Unlock()
		m.notify()

	case "dialog", "dialog_opened":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			rec.PendingDialog = msg.Dialog
		}
		m.mu.Unlock()
		m.notify()

	case "dialogs_reset", "dialog_closed":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			if msg.ID == 0 || (rec.PendingDialog != nil && rec.PendingDialog.ID == msg.ID) {
				rec.PendingDialog = nil
			}
		}
		m.mu.Unlock()
		m.notify()

	case "permission_request":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			rec.PendingPerm = msg.Permission
		}
		m.mu.Unlock()
		m.notify()

	case "permission_dismissed":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil && rec.PendingPerm != nil && rec.PendingPerm.ID == msg.ID {
			rec.PendingPerm = nil
		}
		m.mu.Unlock()
		m.notify()

	case "download":
		if msg.File == nil {
			return
		}
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			updated := false
			for i := range rec.Downloads {
				if rec.Downloads[i].ID == msg.File.ID {
					rec.Downloads[i] = *msg.File
					updated = true
					break
				}
			}
			if !updated {
				rec.Downloads = append(rec.Downloads, *msg.File)
			}
		}
		m.mu.Unlock()
		m.notify()

	case "cdp_response":
		m.mu.Lock()
		w := m.cdpWaiters[msg.RequestID]
		delete(m.cdpWaiters, msg.RequestID)
		m.mu.Unlock()
		if w != nil {
			w.ch <- cdpReply{ok: msg.OK, result: msg.Result}
		}

	case "cdp_event":
		m.recordDiagnosticEvent(msg.TabID, msg.Method, msg.Params)
	}
}

// OpenTabOptions configures opening a new managed browser tab.
type OpenTabOptions struct {
	ThreadID    string
	URL         string
	WidthPt     float32
	HeightPt    float32
	Scale       float32
	Focused     bool
	Private     bool
	AgentDriven bool
}

// OpenTab validates URL policy, ensures the CEF sidecar is running, and opens a tab.
func (m *Manager) OpenTab(ctx context.Context, opts OpenTabOptions) (*TabRecord, error) {
	rawURL := strings.TrimSpace(opts.URL)
	if rawURL == "" {
		rawURL = "about:blank"
	} else if opts.AgentDriven {
		norm, err := policy.NormalizeAgentURL(rawURL, false)
		if err != nil {
			return nil, err
		}
		rawURL = norm
	} else {
		rawURL = policy.ResolveAddress(rawURL)
		if code := policy.CheckNavigation(rawURL, true, false); code != policy.RefusalNone {
			return nil, fmt.Errorf("%s: %s", code, code.Message(false))
		}
	}

	if err := m.EnsureEngine(ctx); err != nil {
		return nil, err
	}

	w, h, sc := opts.WidthPt, opts.HeightPt, opts.Scale
	if w <= 0 {
		w = 1120
	}
	if h <= 0 {
		h = 740
	}
	if sc <= 0 {
		sc = 1.0
	}

	tabID := m.nextTabID.Add(1)
	ctxKind := DefaultContext()
	if opts.Private {
		ctxKind = PrivateContext()
	}
	now := time.Now()
	rec := &TabRecord{
		ThreadID: opts.ThreadID,
		Snapshot: TabSnapshot{
			TabID:       tabID,
			URL:         rawURL,
			Title:       "New tab",
			Loading:     rawURL != "about:blank",
			Zoom:        m.siteZoomFor(rawURL),
			Cursor:      CursorDefault,
			Context:     ctxKind,
			AgentDriven: opts.AgentDriven,
		},
		Residency:  ResidencyState{Phase: PhaseActive, Since: now},
		Unseen:     opts.AgentDriven && !opts.Focused,
		RevealedAt: now,
	}

	m.mu.Lock()
	m.tabs[tabID] = rec
	if opts.ThreadID != "" {
		m.threadTabs[opts.ThreadID] = append(m.threadTabs[opts.ThreadID], tabID)
	}
	if opts.Focused {
		m.visibleTabs[tabID] = true
	}
	conn := m.conn
	m.mu.Unlock()

	if conn == nil {
		return nil, errors.New("browser engine disconnected")
	}
	err := conn.Send(HostMsg{
		Type:        "open_tab",
		TabID:       tabID,
		URL:         rawURL,
		WidthPt:     w,
		HeightPt:    h,
		Scale:       sc,
		Focused:     opts.Focused,
		Context:     &ctxKind,
		AgentDriven: opts.AgentDriven,
		Isolated:    opts.Private,
	})
	if err != nil {
		return nil, err
	}
	if rec.Snapshot.Zoom != 1.0 && rec.Snapshot.Zoom > 0 {
		_ = conn.Send(HostMsg{Type: "set_zoom", TabID: tabID, Factor: rec.Snapshot.Zoom})
	}
	m.notify()
	m.mu.RLock()
	cp := *rec
	m.mu.RUnlock()
	return &cp, nil
}

// ListTabs returns all tabs owned by threadID (or all tabs when threadID is empty).
func (m *Manager) ListTabs(threadID string) []TabRecord {
	m.mu.RLock()
	defer m.mu.RUnlock()
	var ids []uint64
	if threadID != "" {
		ids = append(ids, m.threadTabs[threadID]...)
	} else {
		for id := range m.tabs {
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	}
	out := make([]TabRecord, 0, len(ids))
	for _, id := range ids {
		if rec := m.tabs[id]; rec != nil {
			out = append(out, *rec)
		}
	}
	return out
}

func (m *Manager) GetTab(tabID uint64) (*TabRecord, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	rec := m.tabs[tabID]
	if rec == nil {
		return nil, false
	}
	cp := *rec
	return &cp, true
}

func (m *Manager) CloseTab(tabID uint64) error {
	m.mu.Lock()
	conn := m.conn
	m.forgetTabLocked(tabID)
	m.mu.Unlock()
	if conn != nil {
		_ = conn.Send(HostMsg{Type: "close_tab", TabID: tabID})
	}
	m.notify()
	return nil
}

func (m *Manager) forgetTabLocked(tabID uint64) {
	rec := m.tabs[tabID]
	delete(m.tabs, tabID)
	delete(m.visibleTabs, tabID)
	delete(m.unthrottled, tabID)
	if rec != nil && rec.ThreadID != "" {
		list := m.threadTabs[rec.ThreadID]
		filtered := list[:0]
		for _, id := range list {
			if id != tabID {
				filtered = append(filtered, id)
			}
		}
		if len(filtered) == 0 {
			delete(m.threadTabs, rec.ThreadID)
		} else {
			m.threadTabs[rec.ThreadID] = filtered
		}
	}
}

func (m *Manager) Navigate(ctx context.Context, tabID uint64, rawInput string, agentDriven bool) error {
	var target string
	if agentDriven {
		u, err := policy.NormalizeAgentURL(rawInput, false)
		if err != nil {
			return err
		}
		target = u
	} else {
		target = policy.ResolveAddress(rawInput)
		if code := policy.CheckNavigation(target, true, false); code != policy.RefusalNone {
			m.mu.Lock()
			if rec := m.tabs[tabID]; rec != nil {
				rec.Refusal = string(code)
			}
			m.mu.Unlock()
			m.notify()
			return fmt.Errorf("%s: %s", code, code.Message(false))
		}
	}
	if err := m.wakeIfHibernated(ctx, tabID, target); err != nil {
		return err
	}
	m.mu.Lock()
	conn := m.conn
	if rec := m.tabs[tabID]; rec != nil {
		rec.Refusal = ""
		rec.Snapshot.Loading = !isBlankTabURL(target)
		rec.Snapshot.URL = target
		m.syncFaviconLocked(rec)
		if agentDriven {
			rec.Snapshot.AgentDriven = true
		}
	}
	m.mu.Unlock()
	if conn == nil {
		return errors.New("browser engine not connected")
	}
	return conn.Send(HostMsg{Type: "navigate", TabID: tabID, URL: target})
}

func (m *Manager) Action(ctx context.Context, tabID uint64, action string, ignoreCache bool) error {
	if err := m.wakeIfHibernated(ctx, tabID, ""); err != nil {
		return err
	}
	m.mu.RLock()
	conn := m.conn
	m.mu.RUnlock()
	if conn == nil {
		return errors.New("browser engine not connected")
	}
	switch action {
	case "back":
		return conn.Send(HostMsg{Type: "back", TabID: tabID})
	case "forward":
		return conn.Send(HostMsg{Type: "forward", TabID: tabID})
	case "reload":
		return conn.Send(HostMsg{Type: "reload", TabID: tabID, IgnoreCache: ignoreCache})
	case "stop":
		return conn.Send(HostMsg{Type: "stop", TabID: tabID})
	case "focus":
		m.mu.Lock()
		if rec := m.tabs[tabID]; rec != nil {
			rec.Unseen = false
			rec.RevealedAt = time.Now()
		}
		m.mu.Unlock()
		return conn.Send(HostMsg{Type: "focus_tab", TabID: tabID})
	default:
		return fmt.Errorf("unknown browser action %q", action)
	}
}

// SetVisibleTabs synchronizes which tabs are currently rendered in GUI panes,
// driving Tier 1 hide/throttle (1 FPS + SHM release) automatically.
func (m *Manager) SetVisibleTabs(tabIDs []uint64) error {
	now := time.Now()
	next := make(map[uint64]bool, len(tabIDs))
	for _, id := range tabIDs {
		next[id] = true
	}
	m.mu.Lock()
	m.visibleTabs = next
	for id, rec := range m.tabs {
		awake := next[id] || m.unthrottled[id] > 0
		if awake {
			rec.Unseen = false
			StepResidency(&rec.Residency, ResidencyEvent{Kind: ResBecameAwake, Now: now})
		} else {
			StepResidency(&rec.Residency, ResidencyEvent{Kind: ResBecameHidden, Now: now})
		}
	}
	conn := m.conn
	m.mu.Unlock()
	if conn != nil {
		return conn.Send(HostMsg{Type: "set_visible_tabs", TabIDs: tabIDs})
	}
	return nil
}

// SetZoom sets or steps a tab's zoom factor and persists per-origin zoom preference.
func (m *Manager) SetZoom(tabID uint64, dir int) (float64, error) {
	m.mu.Lock()
	rec := m.tabs[tabID]
	if rec == nil {
		m.mu.Unlock()
		return 1.0, fmt.Errorf("tab %d not found", tabID)
	}
	next := StepZoom(rec.Snapshot.Zoom, dir)
	rec.Snapshot.Zoom = next
	if origin, ok := policy.DestinationOrigin(rec.Snapshot.URL); ok {
		if next == 1.0 {
			delete(m.persisted.SiteZoom, origin)
		} else {
			m.persisted.SiteZoom[origin] = next
		}
		m.savePersistedLocked()
	}
	conn := m.conn
	m.mu.Unlock()
	if conn != nil {
		_ = conn.Send(HostMsg{Type: "set_zoom", TabID: tabID, Factor: next})
	}
	m.notify()
	return next, nil
}

func (m *Manager) Find(tabID uint64, query string, forward, matchCase, findNext bool) error {
	m.mu.Lock()
	if rec := m.tabs[tabID]; rec != nil {
		rec.FindQuery = query
		if query == "" {
			rec.FindCount = 0
			rec.FindActive = 0
		}
	}
	conn := m.conn
	m.mu.Unlock()
	if conn == nil {
		return errors.New("browser engine not connected")
	}
	if query == "" {
		return conn.Send(HostMsg{Type: "stop_find", TabID: tabID, ClearSelection: true})
	}
	return conn.Send(HostMsg{
		Type:      "find",
		TabID:     tabID,
		Query:     query,
		Forward:   forward,
		MatchCase: matchCase,
		FindNext:  findNext,
	})
}

func (m *Manager) AnswerDialog(tabID, dialogID uint64, accept bool, text string) error {
	m.mu.Lock()
	if rec := m.tabs[tabID]; rec != nil && rec.PendingDialog != nil && rec.PendingDialog.ID == dialogID {
		rec.PendingDialog = nil
	}
	conn := m.conn
	m.mu.Unlock()
	if conn == nil {
		return errors.New("browser engine not connected")
	}
	m.notify()
	return conn.Send(HostMsg{Type: "answer_dialog", TabID: tabID, ID: dialogID, Accept: accept, Text: text})
}

func (m *Manager) AnswerPermission(tabID, reqID uint64, allow, dismiss, persist bool) error {
	m.mu.Lock()
	if rec := m.tabs[tabID]; rec != nil && rec.PendingPerm != nil && rec.PendingPerm.ID == reqID {
		if persist {
			for _, k := range rec.PendingPerm.Kinds {
				m.persisted.Permissions[rec.PendingPerm.Origin+"|"+string(k)] = allow
			}
			m.savePersistedLocked()
		}
		rec.PendingPerm = nil
	}
	conn := m.conn
	m.mu.Unlock()
	if conn == nil {
		return errors.New("browser engine not connected")
	}
	m.notify()
	return conn.Send(HostMsg{Type: "answer_permission", TabID: tabID, ID: reqID, Allow: allow, Dismiss: dismiss, Persist: persist})
}

// AcquireAgentHold keeps a tab unthrottled while an AI agent tool executes on it.
func (m *Manager) AcquireAgentHold(tabID uint64) func() {
	m.mu.Lock()
	m.unthrottled[tabID]++
	first := m.unthrottled[tabID] == 1
	conn := m.conn
	if rec := m.tabs[tabID]; rec != nil {
		StepResidency(&rec.Residency, ResidencyEvent{Kind: ResBecameAwake, Now: time.Now()})
	}
	m.mu.Unlock()
	if first && conn != nil {
		_ = conn.Send(HostMsg{Type: "set_tab_unthrottled", TabID: tabID, Active: true})
	}
	var once sync.Once
	return func() {
		once.Do(func() {
			m.mu.Lock()
			if m.unthrottled[tabID] > 0 {
				m.unthrottled[tabID]--
			}
			last := m.unthrottled[tabID] == 0
			if last {
				delete(m.unthrottled, tabID)
			}
			conn := m.conn
			m.mu.Unlock()
			if last && conn != nil {
				_ = conn.Send(HostMsg{Type: "set_tab_unthrottled", TabID: tabID, Active: false})
			}
		})
	}
}

// CallCDP executes an allow-listed DevTools Protocol command on tabID and waits for its reply.
func (m *Manager) CallCDP(ctx context.Context, tabID uint64, method string, params map[string]any) (json.RawMessage, error) {
	if err := policy.CheckCDP(method, params); err != nil {
		return nil, err
	}
	return m.callCDP(ctx, tabID, method, params)
}

func (m *Manager) callCDP(ctx context.Context, tabID uint64, method string, params map[string]any) (json.RawMessage, error) {
	if err := m.wakeIfHibernated(ctx, tabID, ""); err != nil {
		return nil, err
	}
	release := m.AcquireAgentHold(tabID)
	defer release()
	return m.sendCDP(ctx, nil, tabID, method, params)
}

// sendCDP can pin a browser connection for internal work tied to one document.
func (m *Manager) sendCDP(ctx context.Context, expected *SidecarConn, tabID uint64, method string, params map[string]any) (json.RawMessage, error) {
	reqID := m.nextReqID.Add(1)
	w := &cdpWaiter{ch: make(chan cdpReply, 1)}

	m.mu.Lock()
	conn := m.conn
	if conn == nil || (expected != nil && conn != expected) {
		m.mu.Unlock()
		return nil, errors.New("browser engine not connected")
	}
	m.cdpWaiters[reqID] = w
	m.mu.Unlock()

	if err := conn.Send(HostMsg{
		Type:      "cdp_call",
		TabID:     tabID,
		RequestID: reqID,
		Method:    method,
		Params:    params,
	}); err != nil {
		m.mu.Lock()
		delete(m.cdpWaiters, reqID)
		m.mu.Unlock()
		return nil, err
	}

	select {
	case rep := <-w.ch:
		if !rep.ok {
			return nil, fmt.Errorf("CDP %s failed: %s", method, string(rep.result))
		}
		return rep.result, nil
	case <-ctx.Done():
		m.mu.Lock()
		delete(m.cdpWaiters, reqID)
		m.mu.Unlock()
		return nil, ctx.Err()
	}
}

// Diagnostics returns recent console/exception/network errors captured for tabID.
func (m *Manager) Diagnostics(tabID uint64) []DiagnosticEntry {
	m.mu.RLock()
	defer m.mu.RUnlock()
	rec := m.tabs[tabID]
	if rec == nil || len(rec.Diagnostics) == 0 {
		return nil
	}
	out := make([]DiagnosticEntry, len(rec.Diagnostics))
	copy(out, rec.Diagnostics)
	return out
}

func (m *Manager) recordDiagnosticEvent(tabID uint64, method string, raw json.RawMessage) {
	var entry *DiagnosticEntry
	switch method {
	case "Runtime.consoleAPICalled":
		entry = &DiagnosticEntry{Timestamp: time.Now(), Level: "console", Kind: "console", Message: truncateText(string(raw), 400)}
	case "Runtime.exceptionThrown":
		entry = &DiagnosticEntry{Timestamp: time.Now(), Level: "error", Kind: "exception", Message: truncateText(string(raw), 400)}
	case "Log.entryAdded":
		entry = &DiagnosticEntry{Timestamp: time.Now(), Level: "warning", Kind: "console", Message: truncateText(string(raw), 400)}
	case "Network.loadingFailed":
		entry = &DiagnosticEntry{Timestamp: time.Now(), Level: "error", Kind: "network", Message: truncateText(string(raw), 400)}
	}
	if entry == nil {
		return
	}
	m.mu.Lock()
	if rec := m.tabs[tabID]; rec != nil {
		const maxDiag = 80
		if len(rec.Diagnostics) >= maxDiag {
			copy(rec.Diagnostics, rec.Diagnostics[1:])
			rec.Diagnostics[maxDiag-1] = *entry
		} else {
			rec.Diagnostics = append(rec.Diagnostics, *entry)
		}
	}
	m.mu.Unlock()
}

// History returns recent browsing history filtered by query.
func (m *Manager) History(query string, limit int) []HistoryEntry {
	if limit <= 0 {
		limit = 20
	}
	q := strings.ToLower(strings.TrimSpace(query))
	m.mu.RLock()
	defer m.mu.RUnlock()
	var out []HistoryEntry
	for _, h := range m.persisted.History {
		if q == "" || strings.Contains(strings.ToLower(h.URL), q) || strings.Contains(strings.ToLower(h.Title), q) {
			out = append(out, h)
			if len(out) >= limit {
				break
			}
		}
	}
	return out
}

func (m *Manager) wakeIfHibernated(ctx context.Context, tabID uint64, overrideURL string) error {
	m.mu.Lock()
	rec := m.tabs[tabID]
	if rec == nil || rec.Residency.Phase != PhaseHibernated {
		m.mu.Unlock()
		return nil
	}
	StepResidency(&rec.Residency, ResidencyEvent{Kind: ResBeginWake, Now: time.Now()})
	url := rec.Snapshot.URL
	if overrideURL != "" {
		url = overrideURL
	}
	ctxKind := rec.Snapshot.Context
	agentDriven := rec.Snapshot.AgentDriven
	m.mu.Unlock()

	if err := m.EnsureEngine(ctx); err != nil {
		m.mu.Lock()
		if r := m.tabs[tabID]; r != nil {
			StepResidency(&r.Residency, ResidencyEvent{Kind: ResWakeFailed, Now: time.Now()})
		}
		m.mu.Unlock()
		return err
	}
	m.mu.RLock()
	conn := m.conn
	m.mu.RUnlock()
	if conn == nil {
		return errors.New("browser engine not connected")
	}
	return conn.Send(HostMsg{
		Type:        "open_tab",
		TabID:       tabID,
		URL:         url,
		WidthPt:     1120,
		HeightPt:    740,
		Scale:       1.0,
		Focused:     true,
		Context:     &ctxKind,
		AgentDriven: agentDriven,
		Isolated:    ctxKind.Kind == "private",
	})
}

func (m *Manager) residencyLoop() {
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-m.stopCh:
			return
		case now := <-tick.C:
			m.StepResidencyTick(now)
		}
	}
}

// StepResidencyTick evaluates Tier 2 CDP Freeze and Tier 3 Hibernation for all idle tabs.
func (m *Manager) StepResidencyTick(now time.Time) {
	var toSend []HostMsg
	m.mu.Lock()
	conn := m.conn
	if conn != nil && m.status == EngineReady {
		for id, rec := range m.tabs {
			pendingDL := false
			for _, d := range rec.Downloads {
				if d.State == DownloadPending {
					pendingDL = true
					break
				}
			}
			b := ResidencyBlockers{
				Visible:      m.visibleTabs[id],
				Unthrottled:  m.unthrottled[id] > 0,
				Loading:      rec.Snapshot.Loading,
				Audible:      rec.Snapshot.Audible,
				HasPrompt:    rec.PendingDialog != nil || rec.PendingPerm != nil,
				PendingDL:    pendingDL,
				IsPrivate:    rec.Snapshot.Context.Kind == "private",
				BlankOrEmpty: rec.Snapshot.URL == "" || strings.EqualFold(rec.Snapshot.URL, "about:blank"),
			}
			if CanHibernate(rec.Residency, b, now) {
				eff := StepResidency(&rec.Residency, ResidencyEvent{Kind: ResHibernate, Now: now})
				if eff.SendHibernate {
					toSend = append(toSend, HostMsg{Type: "hibernate_tab", TabID: id})
				}
			} else if CanFreeze(rec.Residency, b, now) {
				eff := StepResidency(&rec.Residency, ResidencyEvent{Kind: ResSetFrozen, Now: now, Frozen: true})
				if eff.SendFreeze != nil {
					toSend = append(toSend, HostMsg{Type: "freeze_tab", TabID: id, Frozen: *eff.SendFreeze})
				}
			}
		}
	}
	m.mu.Unlock()
	for _, msg := range toSend {
		_ = conn.Send(msg)
	}
}

func (m *Manager) siteZoomFor(rawURL string) float64 {
	origin, ok := policy.DestinationOrigin(rawURL)
	if !ok {
		return 1.0
	}
	m.mu.RLock()
	z := m.persisted.SiteZoom[origin]
	m.mu.RUnlock()
	if z <= 0 {
		return 1.0
	}
	return z
}

func (m *Manager) recordHistoryLocked(rawURL, title string) {
	if _, ok := policy.DestinationOrigin(rawURL); !ok {
		return
	}
	now := time.Now()
	for i := range m.persisted.History {
		if m.persisted.History[i].URL == rawURL {
			if title != "" {
				m.persisted.History[i].Title = title
			}
			m.persisted.History[i].VisitedAt = now
			m.persisted.History[i].Visits++
			// Move to front
			item := m.persisted.History[i]
			copy(m.persisted.History[1:i+1], m.persisted.History[0:i])
			m.persisted.History[0] = item
			m.savePersistedLocked()
			return
		}
	}
	m.persisted.History = append([]HistoryEntry{{URL: rawURL, Title: title, VisitedAt: now, Visits: 1}}, m.persisted.History...)
	if len(m.persisted.History) > 500 {
		m.persisted.History = m.persisted.History[:500]
	}
	m.savePersistedLocked()
}

func (m *Manager) stateFilePath() string {
	return filepath.Join(m.dataDir, "browser", "state.json")
}

func (m *Manager) loadPersisted() {
	b, err := os.ReadFile(m.stateFilePath())
	if err != nil {
		return
	}
	var st persistedState
	if json.Unmarshal(b, &st) == nil {
		if st.SiteZoom == nil {
			st.SiteZoom = make(map[string]float64)
		}
		if st.Permissions == nil {
			st.Permissions = make(map[string]bool)
		}
		m.persisted = st
	}
}

func (m *Manager) savePersistedLocked() {
	p := m.stateFilePath()
	_ = os.MkdirAll(filepath.Dir(p), 0700)
	b, err := json.MarshalIndent(m.persisted, "", "  ")
	if err != nil {
		return
	}
	_ = os.WriteFile(p, b, 0600)
}

func truncateText(s string, maxLen int) string {
	if len(s) <= maxLen {
		return s
	}
	return s[:maxLen] + "…"
}
