package browser

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	cefentry "kephal-browser-engine/entry"
	"kephal/internal/browser/policy"
)

// TabRecord is the Daemon's authoritative state for a browser tab owned by a Kephal Thread.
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
	ContextMenu   *PageContextMenu  `json:"context_menu,omitempty"`
	FilePicker    *PageFilePicker   `json:"file_picker,omitempty"`
	BlockedPopup  string            `json:"blocked_popup,omitempty"`
	PopupOpener   uint64            `json:"popup_opener,omitempty"`
	Background    bool              `json:"background,omitempty"`
	Pinned        bool              `json:"pinned,omitempty"`
	Transient     bool              `json:"-"`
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
	CEF           bool         `json:"cef,omitempty"`
	Hung          bool         `json:"hung,omitempty"`
	Install       InstallState `json:"install"`
}

type persistedState struct {
	History     []HistoryEntry        `json:"history,omitempty"`
	SiteZoom    map[string]float64    `json:"site_zoom,omitempty"`
	Permissions map[string]bool       `json:"permissions,omitempty"`
	Bookmarks   []Bookmark            `json:"bookmarks,omitempty"`
	Sessions    map[string][]savedTab `json:"sessions,omitempty"`
	Downloads   []DownloadFile        `json:"downloads,omitempty"`
}

type cdpWaiter struct {
	ch chan cdpReply
}

type cdpReply struct {
	ok     bool
	result json.RawMessage
}

// Manager coordinates the browser engine, session-owned tabs, URL/CDP policy,
// history and zoom persistence, and AI Agent automation.
type Manager struct {
	dataDir    string
	profileDir string
	sockPath   string
	installer  *Installer

	mu              sync.RWMutex
	ensureSlot      chan struct{}
	readyWake       chan struct{}
	allowInProcess  bool
	inProc          *cefentry.InProcessServer
	conn            *SidecarConn
	status          EngineStatus
	chromiumMajor   uint32
	enginePID       uint32
	shmFrames       bool
	cef             bool
	hung            bool
	lastErr         string
	language        string
	nextUpdateCheck time.Time

	tabs                map[uint64]*TabRecord
	threadTabs          map[string][]uint64
	closedTabs          map[string][]savedTab
	backgroundDownloads map[uint64][]DownloadFile
	visibleTabs         map[uint64]bool
	unthrottled         map[uint64]int // refcount of active agent RPC holds per tab
	cdpWaiters          map[uint64]*cdpWaiter
	persisted           persistedState
	nextTabID           atomic.Uint64
	nextReqID           atomic.Uint64
	revision            atomic.Uint64
	faviconSlots        chan struct{}

	ctx         context.Context
	cancel      context.CancelFunc
	stopOnce    sync.Once
	persistWake chan struct{}
	persistDone chan struct{}
	onChange    func()
}

// NewManager initializes a daemon-scoped browser Manager storing its profile,
// installed engine, and state under dataDir.
func NewManager(dataDir string, onChange func()) *Manager {
	ctx, cancel := context.WithCancel(context.Background())
	m := &Manager{
		dataDir:             dataDir,
		profileDir:          filepath.Join(dataDir, "browser-profile"),
		sockPath:            EngineSocketPath(dataDir),
		installer:           NewInstaller(dataDir),
		status:              EngineNotInstalled,
		language:            loadBrowserLanguage(dataDir),
		tabs:                make(map[uint64]*TabRecord),
		threadTabs:          make(map[string][]uint64),
		closedTabs:          make(map[string][]savedTab),
		backgroundDownloads: make(map[uint64][]DownloadFile),
		visibleTabs:         make(map[uint64]bool),
		unthrottled:         make(map[uint64]int),
		cdpWaiters:          make(map[uint64]*cdpWaiter),
		faviconSlots:        make(chan struct{}, 3),
		persisted: persistedState{
			SiteZoom:    make(map[string]float64),
			Permissions: make(map[string]bool),
		},
		ctx:         ctx,
		cancel:      cancel,
		ensureSlot:  make(chan struct{}, 1),
		readyWake:   make(chan struct{}, 1),
		persistWake: make(chan struct{}, 1),
		persistDone: make(chan struct{}),
		onChange:    onChange,
	}
	m.nextTabID.Store(1)
	m.nextReqID.Store(100)
	m.revision.Store(1)
	if _, err := ResolveInstalledEngine(dataDir); err == nil {
		m.status = EngineInstalled
	}
	m.loadPersisted()
	m.restoreSavedTabs()
	go m.persistLoop()
	go m.residencyLoop()
	return m
}

// SetInProcessEngine allows the Windows GUI to host CEF when
// KEPHAL_BROWSER_OUT_OF_PROCESS is explicitly set to 0.
func (m *Manager) SetInProcessEngine(allow bool) {
	m.mu.Lock()
	m.allowInProcess = allow
	m.mu.Unlock()
}

func loadBrowserLanguage(dataDir string) string {
	var layout struct{ Language string }
	if data, err := os.ReadFile(filepath.Join(dataDir, "layout.json")); err == nil {
		_ = json.Unmarshal(data, &layout)
	}
	if layout.Language == "en" {
		return "en-US"
	}
	return "zh-CN"
}

// SyncLanguage applies the persisted workbench language to the embedded browser.
func (m *Manager) SyncLanguage() error {
	lang := loadBrowserLanguage(m.dataDir)
	m.mu.Lock()
	defer m.mu.Unlock()
	m.language = lang
	if m.conn != nil {
		return m.conn.Send(HostMsg{Type: "set_language", Language: lang})
	}
	return nil
}

func (m *Manager) attachEngine(ctx context.Context, sc *SidecarConn) error {
	m.mu.Lock()
	if m.ctx.Err() != nil {
		m.mu.Unlock()
		sc.Close(true)
		return m.ctx.Err()
	}
	// Publish the connection and queue its hello before callbacks can run or
	// another caller can send to it.
	m.conn = sc
	sc.startLoops()
	// A language change may have landed while the engine was starting.
	_ = sc.Send(HostMsg{Type: "set_language", Language: m.language})
	m.mu.Unlock()
	return m.waitReady(ctx, sc)
}

func (m *Manager) shouldUseInProcessEngine() bool {
	if runtime.GOOS != "windows" {
		return false
	}
	if strings.TrimSpace(os.Getenv("KEPHAL_BROWSER_OUT_OF_PROCESS")) != "0" {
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
	m.stopOnce.Do(func() {
		m.mu.Lock()
		m.cancel()
		conn, inProc := m.conn, m.inProc
		m.conn, m.inProc = nil, nil
		m.mu.Unlock()
		m.installer.Cancel()
		if conn != nil {
			conn.Close(true)
		}
		if inProc != nil {
			inProc.Close()
		}
		timer := time.NewTimer(time.Second)
		defer timer.Stop()
		select {
		case <-m.persistDone:
		case <-timer.C:
		}
	})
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
	install := m.installer.State()
	m.mu.RLock()
	st := m.status
	info := ConnectInfo{
		Status:        st,
		SocketPath:    m.sockPath,
		ChromiumMajor: m.chromiumMajor,
		EnginePID:     m.enginePID,
		ShmFrames:     m.shmFrames,
		CEF:           m.cef,
		Hung:          m.hung,
		Install:       install,
	}
	if st != EngineReady && (info.Install.Status == EngineDownloading || info.Install.Status == EngineVerifying) {
		info.Status = info.Install.Status
	}
	if m.lastErr != "" && info.Install.Error == "" {
		info.Install.Error = m.lastErr
	}
	m.mu.RUnlock()
	if info.Status == EngineNotInstalled {
		if _, err := ResolveInstalledEngine(m.dataDir); err == nil {
			info.Status = EngineInstalled
		}
	}
	return info
}

// StartInstall triggers an asynchronous resumable download/verify of the CEF sidecar.
func (m *Manager) StartInstall(ctx context.Context, sourceOverride string) InstallState {
	return m.installer.StartDownload(ctx, sourceOverride, func(eng *InstalledEngine, err error) {
		m.mu.Lock()
		if m.status != EngineReady && m.status != EngineConnecting {
			if err != nil {
				m.status = EngineFailed
				m.lastErr = err.Error()
			} else {
				m.status = EngineInstalled
				m.lastErr = ""
			}
		}
		m.mu.Unlock()
		m.notify()
	})
}

// EnsureEngine ensures the CEF sidecar is running and attached on the control socket.
// Serialized so concurrent prewarm / open / agent calls never double-spawn
// competing sidecars against the same AF_UNIX socket and Chromium profile directory.
func (m *Manager) EnsureEngine(ctx context.Context) error {
	if err := m.ctx.Err(); err != nil {
		return err
	}
	m.mu.RLock()
	if m.conn != nil && m.status == EngineReady {
		m.mu.RUnlock()
		return nil
	}
	m.mu.RUnlock()

	select {
	case m.ensureSlot <- struct{}{}:
		defer func() { <-m.ensureSlot }()
	case <-ctx.Done():
		return ctx.Err()
	case <-m.ctx.Done():
		return m.ctx.Err()
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(m.ctx, cancel)
	defer stop()
	if err := ctx.Err(); err != nil {
		return err
	}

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
	language := m.language
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		aborted := m.conn == nil && m.status == EngineConnecting
		if aborted {
			m.status = EngineNotInstalled
		}
		m.mu.Unlock()
		if aborted {
			m.notify()
		}
	}()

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
		if sc, err := dialSidecar(ctx, sockPath, "control", cb); err == nil {
			return m.attachEngine(ctx, sc)
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	eng, err := ResolveInstalledEngine(m.dataDir)
	if err != nil {
		m.mu.Lock()
		m.status = EngineNotInstalled
		m.lastErr = err.Error()
		m.mu.Unlock()
		return fmt.Errorf("built-in browser component is unavailable: %w", err)
	}

	if useInProc && !eng.Override && eng.CEFDir != "" {
		srv, serr := cefentry.StartInProcess(ctx, cefentry.InProcessOptions{
			SocketPath: sockPath,
			ProfileDir: profileDir,
			CEFDir:     eng.CEFDir,
			Language:   language,
		})
		if serr == nil {
			m.mu.Lock()
			if m.ctx.Err() != nil {
				m.mu.Unlock()
				srv.Close()
				return m.ctx.Err()
			}
			m.inProc = srv
			m.mu.Unlock()
			sc, derr := dialSidecar(ctx, sockPath, "control", cb)
			if derr != nil {
				m.mu.Lock()
				m.status = EngineFailed
				m.lastErr = derr.Error()
				m.mu.Unlock()
				return fmt.Errorf("connect in-process browser engine: %w", derr)
			}
			return m.attachEngine(ctx, sc)
		}
		// If in-process CEF failed to start (e.g., already shut down), fall back to out-of-process sidecar.
	}

	extraEnv := append(eng.ExtraEnv, "KEPHAL_BROWSER_LANGUAGE="+language)
	sc, err := spawnSidecar(ctx, eng.BinaryPath, eng.ExtraArgs, extraEnv, sockPath, profileDir, cb)
	if err != nil {
		m.mu.Lock()
		m.status = EngineFailed
		m.lastErr = err.Error()
		m.mu.Unlock()
		return err
	}
	return m.attachEngine(ctx, sc)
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
			err := errors.New("browser engine timed out waiting for ready")
			sc.handleDisconnect(err)
			if sc.proc != nil {
				sc.proc.Stop()
			}
			return err
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func (m *Manager) onEngineReady(msg EngineMsg) {
	m.mu.Lock()
	if m.conn == nil {
		m.mu.Unlock()
		return
	}
	m.status = EngineReady
	m.chromiumMajor = msg.ChromiumMajor
	m.enginePID = msg.PID
	m.shmFrames = msg.ShmFrames
	m.cef = msg.CEF
	m.hung = false
	m.lastErr = ""
	m.mu.Unlock()
	select {
	case m.readyWake <- struct{}{}:
	default:
	}
	m.notify()
	if msg.CEF {
		m.maybeUpdateCEF(time.Now())
	}
}

func (m *Manager) onEngineDisconnect(err error) {
	m.mu.Lock()
	if err != nil {
		m.lastErr = err.Error()
	}
	m.conn = nil
	m.cef = false
	m.hung = false
	now := time.Now()
	for _, tab := range m.tabs {
		tab.Residency = ResidencyState{Phase: PhaseHibernated, Since: now}
		tab.PendingPerm, tab.PendingDialog, tab.ContextMenu = nil, nil, nil
		tab.FilePicker = nil
		tab.Snapshot.Loading, tab.Snapshot.Fullscreen = false, false
	}
	m.status = EngineNotInstalled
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
				if rec.Snapshot.Context.Kind == "private" {
					snap.Context = rec.Snapshot.Context
				}
				if rec.Snapshot.Zoom > 0 {
					snap.Zoom = rec.Snapshot.Zoom
				}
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
		if len(m.backgroundDownloads[snap.TabID]) != 0 {
			m.mu.Unlock()
			return
		}
		now := time.Now()
		rec, ok := m.tabs[snap.TabID]
		recordVisit := !ok
		if !ok {
			rec = &TabRecord{Snapshot: snap, Residency: ResidencyState{Phase: PhaseActive, Since: now}}
			m.tabs[snap.TabID] = rec
		} else {
			recordVisit = rec.Snapshot.Loading || rec.Snapshot.URL != snap.URL ||
				rec.Snapshot.Title != snap.Title || rec.Snapshot.Document != snap.Document
			prevURL := rec.Snapshot.URL
			if rec.Snapshot.Context.Kind == "private" {
				snap.Context = rec.Snapshot.Context
			}
			if rec.Snapshot.Zoom > 0 {
				snap.Zoom = rec.Snapshot.Zoom
			}
			rec.Snapshot = snap
			if prevURL != snap.URL {
				rec.Refusal = ""
				rec.BlockedPopup = ""
				rec.ContextMenu = nil
			}
			StepResidency(&rec.Residency, ResidencyEvent{Kind: ResEngineConfirmed, Now: now, Awake: m.visibleTabs[snap.TabID] || m.unthrottled[snap.TabID] > 0})
		}
		if recordVisit && snap.Context.Kind != "private" && !snap.Loading && snap.LoadError == "" && !isBlankTabURL(snap.URL) {
			m.recordHistoryLocked(snap.URL, snap.Title)
		}
		m.syncFaviconLocked(rec)
		m.persistTabsLocked(rec.ThreadID)
		m.mu.Unlock()
		m.notify()

	case "tab_closed":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			m.forgetTabLocked(msg.TabID)
			m.persistTabsLocked(rec.ThreadID)
		}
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

	case "popup_created":
		if msg.Tab == nil {
			return
		}
		m.mu.Lock()
		parent := m.tabs[msg.TabID]
		if parent == nil {
			conn := m.conn
			m.mu.Unlock()
			if conn != nil {
				_ = conn.Send(HostMsg{Type: "close_tab", TabID: msg.Tab.TabID})
			}
			return
		}
		tabID := msg.Tab.TabID
		rec := &TabRecord{
			Snapshot: *msg.Tab, ThreadID: parent.ThreadID, PopupOpener: msg.TabID, Background: msg.Background,
			Residency: ResidencyState{Phase: PhaseActive, Since: time.Now()},
		}
		rec.Snapshot.Context = parent.Snapshot.Context
		m.tabs[tabID] = rec
		if rec.ThreadID != "" {
			m.threadTabs[rec.ThreadID] = append(m.threadTabs[rec.ThreadID], tabID)
		}
		m.mu.Unlock()
		m.notify()

	case "popup_open":
		if code := policy.CheckNavigation(msg.URL, true, false); code == policy.RefusalNone {
			m.mu.RLock()
			parent := m.tabs[msg.TabID]
			if parent == nil {
				m.mu.RUnlock()
				return
			}
			tid, private := parent.ThreadID, parent.Snapshot.Context.Kind == "private"
			m.mu.RUnlock()
			go func() {
				_, _ = m.OpenTab(context.Background(), OpenTabOptions{
					ThreadID: tid,
					URL:      msg.URL,
					Focused:  !msg.Background,
					Private:  private,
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
		var automatic bool
		conn := m.conn
		if rec := m.tabs[msg.TabID]; rec != nil && msg.Permission != nil {
			automatic = conn != nil && m.rememberedMediaPermission(rec, msg.Permission)
			rec.PendingPerm = msg.Permission
			if automatic {
				rec.PendingPerm = nil
			}
		}
		m.mu.Unlock()
		if automatic {
			if err := conn.Send(HostMsg{Type: "answer_permission", TabID: msg.TabID, ID: msg.Permission.ID, Allow: true}); err != nil {
				m.mu.Lock()
				if rec := m.tabs[msg.TabID]; rec != nil && rec.PendingPerm == nil {
					rec.PendingPerm = msg.Permission
				}
				m.mu.Unlock()
			}
		}
		m.notify()

	case "context_menu":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			rec.ContextMenu = msg.ContextMenu
		}
		m.mu.Unlock()
		m.notify()

	case "file_picker", "file_picker_closed":
		m.mu.Lock()
		if rec := m.tabs[msg.TabID]; rec != nil {
			if msg.FilePicker != nil {
				rec.FilePicker = msg.FilePicker
			} else if rec.FilePicker != nil && rec.FilePicker.ID == msg.ID {
				rec.FilePicker = nil
			}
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
		m.updateDownloadLocked(msg.TabID, *msg.File)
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
	Pinned      bool
	Transient   bool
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
	zoom := 1.0
	if !opts.Private {
		zoom = m.siteZoomFor(rawURL)
	}
	now := time.Now()
	rec := &TabRecord{
		ThreadID:  opts.ThreadID,
		Pinned:    opts.Pinned,
		Transient: opts.Transient,
		Snapshot: TabSnapshot{
			TabID:       tabID,
			URL:         rawURL,
			Title:       "New tab",
			Loading:     rawURL != "about:blank",
			Zoom:        zoom,
			Cursor:      CursorDefault,
			Context:     ctxKind,
			AgentDriven: opts.AgentDriven,
		},
		Residency:  ResidencyState{Phase: PhaseActive, Since: now},
		Unseen:     opts.AgentDriven && !opts.Focused,
		RevealedAt: now,
	}

	msg := HostMsg{
		Type:        "open_tab",
		TabID:       tabID,
		URL:         rawURL,
		WidthPt:     w,
		HeightPt:    h,
		Scale:       sc,
		Factor:      zoom,
		Focused:     opts.Focused,
		Context:     &ctxKind,
		AgentDriven: opts.AgentDriven,
		Isolated:    opts.Private,
		KeepAlive:   opts.ThreadID != "",
	}
	m.mu.Lock()
	if m.conn == nil {
		m.mu.Unlock()
		return nil, errSidecarClosed
	}
	if err := m.conn.Send(msg); err != nil {
		m.mu.Unlock()
		return nil, err
	}
	m.tabs[tabID] = rec
	if opts.ThreadID != "" {
		m.threadTabs[opts.ThreadID] = append(m.threadTabs[opts.ThreadID], tabID)
	}
	if opts.Focused {
		m.visibleTabs[tabID] = true
	}
	m.persistTabsLocked(rec.ThreadID)
	cp := *rec
	m.mu.Unlock()
	m.notify()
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
	if threadID != "" {
		sort.SliceStable(out, func(i, j int) bool { return out[i].Pinned && !out[j].Pinned })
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
	if m.conn != nil {
		if err := m.conn.Send(HostMsg{Type: "close_tab", TabID: tabID}); err != nil && !errors.Is(err, errSidecarClosed) {
			m.mu.Unlock()
			return err
		}
	}
	if rec := m.tabs[tabID]; rec != nil {
		m.rememberClosedTabLocked(rec)
		if rec.Snapshot.Context.Kind != "private" {
			for _, file := range rec.Downloads {
				if activeDownload(file.State) {
					m.backgroundDownloads[tabID] = append(m.backgroundDownloads[tabID], file)
				}
			}
		}
		m.forgetTabLocked(tabID)
		m.persistTabsLocked(rec.ThreadID)
	}
	m.mu.Unlock()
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
	if m.conn == nil {
		m.mu.Unlock()
		return errSidecarClosed
	}
	if err := m.conn.Send(HostMsg{Type: "navigate", TabID: tabID, URL: target, AgentDriven: agentDriven}); err != nil {
		m.mu.Unlock()
		return err
	}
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
	return nil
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
		if err := conn.Send(HostMsg{Type: "focus_tab", TabID: tabID}); err != nil {
			m.mu.Unlock()
			return err
		}
		if rec := m.tabs[tabID]; rec != nil {
			rec.Unseen = false
			rec.RevealedAt = time.Now()
		}
		m.mu.Unlock()
		return nil
	default:
		return fmt.Errorf("unknown browser action %q", action)
	}
}

// SetVisibleTabs synchronizes which tabs send frames to the GUI.
func (m *Manager) SetVisibleTabs(tabIDs []uint64) error {
	now := time.Now()
	next := make(map[uint64]bool, len(tabIDs))
	for _, id := range tabIDs {
		next[id] = true
	}
	m.mu.Lock()
	if m.conn != nil {
		if err := m.conn.Send(HostMsg{Type: "set_visible_tabs", TabIDs: tabIDs}); err != nil {
			m.mu.Unlock()
			return err
		}
	}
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
	m.mu.Unlock()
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
	if next == rec.Snapshot.Zoom {
		m.mu.Unlock()
		return next, nil
	}
	if m.conn != nil && rec.Residency.Phase != PhaseHibernated {
		if err := m.conn.Send(HostMsg{Type: "set_zoom", TabID: tabID, Factor: next}); err != nil {
			current := rec.Snapshot.Zoom
			m.mu.Unlock()
			return current, err
		}
	}
	rec.Snapshot.Zoom = next
	if origin, ok := policy.DestinationOrigin(rec.Snapshot.URL); ok && rec.Snapshot.Context.Kind != "private" {
		if next == 1.0 {
			delete(m.persisted.SiteZoom, origin)
		} else {
			m.persisted.SiteZoom[origin] = next
		}
		m.savePersistedLocked()
	}
	m.persistTabsLocked(rec.ThreadID)
	m.mu.Unlock()
	m.notify()
	return next, nil
}

func (m *Manager) Find(tabID uint64, query string, forward, matchCase, findNext bool) error {
	msg := HostMsg{Type: "find", TabID: tabID, Query: query, Forward: forward, MatchCase: matchCase, FindNext: findNext}
	if query == "" {
		msg = HostMsg{Type: "stop_find", TabID: tabID, ClearSelection: true}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.conn == nil {
		return errSidecarClosed
	}
	if err := m.conn.Send(msg); err != nil {
		return err
	}
	if rec := m.tabs[tabID]; rec != nil {
		rec.FindQuery = query
		if query == "" {
			rec.FindCount = 0
			rec.FindActive = 0
		}
	}
	return nil
}

func (m *Manager) AnswerDialog(tabID, dialogID uint64, accept bool, text string) error {
	m.mu.Lock()
	if m.conn == nil {
		m.mu.Unlock()
		return errSidecarClosed
	}
	if err := m.conn.Send(HostMsg{Type: "answer_dialog", TabID: tabID, ID: dialogID, Accept: accept, Text: text}); err != nil {
		m.mu.Unlock()
		return err
	}
	if rec := m.tabs[tabID]; rec != nil && rec.PendingDialog != nil && rec.PendingDialog.ID == dialogID {
		rec.PendingDialog = nil
	}
	m.mu.Unlock()
	m.notify()
	return nil
}

func (m *Manager) AnswerPermission(tabID, reqID uint64, allow, dismiss, persist bool) error {
	m.mu.Lock()
	conn := m.conn
	rec := m.tabs[tabID]
	if conn == nil || rec == nil || rec.PendingPerm == nil || rec.PendingPerm.ID != reqID {
		m.mu.Unlock()
		return errors.New("browser permission request has expired")
	}
	decision := HostMsg{Type: "answer_permission", TabID: tabID, ID: reqID, Allow: allow, Dismiss: dismiss}
	if err := conn.Send(decision); err != nil {
		m.mu.Unlock()
		return err
	}
	if persist && allow && !dismiss && canRememberMediaPermission(rec, rec.PendingPerm) {
		for _, k := range rec.PendingPerm.Kinds {
			m.persisted.Permissions[mediaPermissionKey(rec.PendingPerm.Origin, k)] = true
		}
		m.savePersistedLocked()
	}
	rec.PendingPerm = nil
	m.mu.Unlock()
	m.notify()
	return nil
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
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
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
	defer func() {
		m.mu.Lock()
		delete(m.cdpWaiters, reqID)
		m.mu.Unlock()
	}()

	if err := conn.Send(HostMsg{
		Type:      "cdp_call",
		TabID:     tabID,
		RequestID: reqID,
		Method:    method,
		Params:    params,
	}); err != nil {
		return nil, err
	}

	select {
	case rep := <-w.ch:
		if !rep.ok {
			return nil, fmt.Errorf("CDP %s failed: %s", method, string(rep.result))
		}
		return rep.result, nil
	case <-conn.Done():
		return nil, errSidecarClosed
	case <-ctx.Done():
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

func (m *Manager) wakeIfHibernated(ctx context.Context, tabID uint64, overrideURL string) (err error) {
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
	zoom := rec.Snapshot.Zoom
	agentDriven := rec.Snapshot.AgentDriven
	keepAlive := rec.ThreadID != ""
	m.mu.Unlock()
	defer func() {
		if err != nil {
			m.mu.Lock()
			if r := m.tabs[tabID]; r == rec {
				StepResidency(&r.Residency, ResidencyEvent{Kind: ResWakeFailed, Now: time.Now()})
			}
			m.mu.Unlock()
			m.notify()
		}
	}()
	if err = m.EnsureEngine(ctx); err != nil {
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
		Factor:      zoom,
		Focused:     true,
		Context:     &ctxKind,
		AgentDriven: agentDriven,
		Isolated:    ctxKind.Kind == "private",
		KeepAlive:   keepAlive,
	})
}

func (m *Manager) residencyLoop() {
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-m.ctx.Done():
			return
		case now := <-tick.C:
			m.StepResidencyTick(now)
			m.maybeUpdateCEF(now)
		}
	}
}

func (m *Manager) maybeUpdateCEF(now time.Time) {
	m.mu.Lock()
	if !m.cef || m.status != EngineReady || now.Before(m.nextUpdateCheck) {
		m.mu.Unlock()
		return
	}
	m.nextUpdateCheck = now.Add(24 * time.Hour)
	m.mu.Unlock()

	go func() {
		if m.installer.sourceURL != "" || os.Getenv("KEPHAL_CEF_INDEX_URL") != "" ||
			os.Getenv("KEPHAL_CHROMIUM_MANIFEST_URL") != "" {
			return
		}
		running, err := ResolveInstalledEngine(m.dataDir)
		if err != nil || running.Override || running.Bundled || running.CEFDir == "" ||
			!strings.HasPrefix(running.Version, TargetCEFMajor) {
			return
		}
		select {
		case <-m.ctx.Done():
			return
		default:
			m.StartInstall(m.ctx, "")
		}
	}()
}

// StepResidencyTick reclaims memory from idle tabs without a session owner.
func (m *Manager) StepResidencyTick(now time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	conn := m.conn
	if conn != nil && m.status == EngineReady {
		for id, rec := range m.tabs {
			if rec.ThreadID != "" {
				continue
			}
			pendingDL := false
			for _, d := range rec.Downloads {
				if activeDownload(d.State) {
					pendingDL = true
					break
				}
			}
			b := ResidencyBlockers{
				Visible:      m.visibleTabs[id],
				Unthrottled:  m.unthrottled[id] > 0,
				Loading:      rec.Snapshot.Loading,
				Audible:      rec.Snapshot.Audible,
				HasPrompt:    rec.PendingDialog != nil || rec.PendingPerm != nil || rec.FilePicker != nil,
				PendingDL:    pendingDL,
				IsPrivate:    rec.Snapshot.Context.Kind == "private",
				BlankOrEmpty: rec.Snapshot.URL == "" || strings.EqualFold(rec.Snapshot.URL, "about:blank"),
			}
			if CanHibernate(rec.Residency, b, now) {
				if err := conn.Send(HostMsg{Type: "hibernate_tab", TabID: id}); err == nil {
					StepResidency(&rec.Residency, ResidencyEvent{Kind: ResHibernate, Now: now})
				}
			} else if CanFreeze(rec.Residency, b, now) {
				if err := conn.Send(HostMsg{Type: "freeze_tab", TabID: id, Frozen: true}); err == nil {
					StepResidency(&rec.Residency, ResidencyEvent{Kind: ResSetFrozen, Now: now, Frozen: true})
				}
			}
		}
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
	select {
	case m.persistWake <- struct{}{}:
	default:
	}
}

func (m *Manager) persistLoop() {
	defer close(m.persistDone)
	for {
		select {
		case <-m.persistWake:
			m.writePersisted()
		case <-m.ctx.Done():
			select {
			case <-m.persistWake:
				m.writePersisted()
			default:
			}
			return
		}
	}
}

func (m *Manager) writePersisted() {
	m.mu.RLock()
	st := m.persisted
	st.History = slices.Clone(st.History)
	st.SiteZoom = maps.Clone(st.SiteZoom)
	st.Permissions = maps.Clone(st.Permissions)
	st.Bookmarks = slices.Clone(st.Bookmarks)
	st.Sessions = maps.Clone(st.Sessions) // Each update replaces the whole session slice.
	st.Downloads = slices.Clone(st.Downloads)
	m.mu.RUnlock()

	p := m.stateFilePath()
	_ = os.MkdirAll(filepath.Dir(p), 0700)
	b, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return
	}
	stage, err := os.CreateTemp(filepath.Dir(p), ".browser-state-*")
	if err != nil {
		return
	}
	defer os.Remove(stage.Name())
	_, err = stage.Write(b)
	closeErr := stage.Close()
	if err == nil && closeErr == nil {
		_ = os.Rename(stage.Name(), p)
	}
}

func truncateText(s string, maxLen int) string {
	if len(s) <= maxLen {
		return s
	}
	return s[:maxLen] + "…"
}
