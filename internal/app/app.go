package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"kephal/internal/browser"
	bAgent "kephal/internal/browser/agent"
	"kephal/internal/buildinfo"
	"kephal/internal/cua"
	"kephal/internal/domain"
	"kephal/internal/extensions"
	"kephal/internal/judge"
	"kephal/internal/pluginjs"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/terminal"
	"kephal/internal/tern"
	"kephal/internal/updater"
)

const (
	MaxInput                 = 32 << 10
	concurrency              = 8
	defaultDaemonIdleTimeout = 10 * time.Minute
)

type App struct {
	appCtx            context.Context
	dataDir           string
	db                *store.Store
	adapters          map[string]agent.Adapter
	settings          domain.RuntimeSettings
	extensions        domain.ExtensionSettings
	cancel            context.CancelFunc
	mu                sync.Mutex
	active            map[string]chan agent.Control
	activeCtrl        map[string]*activeRunState
	pendingAborts     map[string]pendingRunAbort
	entityMu          sync.Mutex
	entityLocks       map[string]*entityLock
	workers           sync.WaitGroup
	done              chan struct{}
	terminals         terminals
	termResume        *terminal.ResumeStore
	stopping          bool
	restartGate       sync.RWMutex
	restartDraining   bool // guarded by restartGate
	tools             toolsState
	collab            *sessionCollabState
	asks              *hostAskState
	subagents         *subagentManager
	installer         installerState
	auth              runtimeAuthState
	updater           *updater.Manager
	cua               *cua.Manager
	browserMgr        *browser.Manager
	browserAgent      *bAgent.Facade
	relay             *relayManager
	tern              *tern.Manager
	cliTerms          *cliTerminals
	judge             *judge.Manager
	board             *boardStore
	plugins           *pluginjs.Manager
	dag               *dagEngine
	probeMu           sync.Mutex
	probeSaveMu       sync.Mutex
	probeCache        map[string]cachedProbe
	probeInFlight     map[string]*probeCall
	quotaInFlight     map[string]*probeCall
	codexQuotaReset   *probeCall
	quotaSync         *quotaSyncState
	provQuotaMu       sync.Mutex
	provQuotaCache    map[string]ProviderQuotaInfo
	provQuotaHash     string
	provQuotaAt       time.Time
	proxyMu           sync.Mutex
	providerProxy     *providerProxy
	proxyClosed       bool
	openCodeOAuth     *openCodeOAuthManager
	magpieSyncMu      sync.Mutex
	autoMagpieSync    bool
	lastMagpieSync    time.Time
	magpieDetector    func(context.Context, string, []string) MagpieStatus
	ghViewerMu    sync.Mutex
	ghViewerLogin string
	ghViewerAt    time.Time
	ghViewerDone  chan struct{}
	retryBackoffs     []time.Duration // optional override for tests; nil uses defaultAutoRetryBackoffs
	silentRetryDelays []time.Duration // optional override for tests; nil uses defaultSilentRetryBackoffs

	agyWritePreviews sync.Map // legacy entry ID to recoveredWritePreview

	guiClientMu     sync.Mutex
	guiEventsActive int
	lastGUIActiveAt time.Time
	guiBgRunning    bool
	guiBgCancel     context.CancelFunc
	guiBgTimer      *time.Timer
	guiActiveWindow time.Duration // default 15s
	guiBgStopDelay  time.Duration // default 60s
	onWarmProbes    func(context.Context)
	onQuotaPolling  func(context.Context)

	idleTimeout time.Duration
	lastRPCAt   atomic.Int64
}

type entityLock struct {
	gate chan struct{}
	refs int
}

type activeRunState struct {
	controls    chan agent.Control
	mu          sync.Mutex
	cancelSetup context.CancelFunc
	cancelled   atomic.Bool
}

func (s *activeRunState) setCancelSetup(fn context.CancelFunc) {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.cancelled.Load() {
		s.mu.Unlock()
		if fn != nil {
			fn()
		}
		return
	}
	s.cancelSetup = fn
	s.mu.Unlock()
}

func (s *activeRunState) triggerCancel() {
	if s == nil {
		return
	}
	s.cancelled.Store(true)
	s.mu.Lock()
	fn := s.cancelSetup
	s.mu.Unlock()
	if fn != nil {
		fn()
	}
	if s.controls != nil {
		if !offer(s.controls, agent.Control{Kind: "cancel"}) {
			select {
			case <-s.controls:
			default:
			}
			offer(s.controls, agent.Control{Kind: "cancel"})
		}
	}
}

func (a *App) lockEntity(ctx context.Context, key string) (func(), error) {
	a.entityMu.Lock()
	if a.entityLocks == nil {
		a.entityLocks = make(map[string]*entityLock)
	}
	el := a.entityLocks[key]
	if el == nil {
		el = &entityLock{gate: make(chan struct{}, 1)}
		a.entityLocks[key] = el
	}
	el.refs++
	a.entityMu.Unlock()

	drop := func() {
		a.entityMu.Lock()
		el.refs--
		if el.refs == 0 {
			delete(a.entityLocks, key)
		}
		a.entityMu.Unlock()
	}
	select {
	case el.gate <- struct{}{}:
	case <-ctx.Done():
		drop()
		return nil, ctx.Err()
	}
	unlock := sync.OnceFunc(func() {
		<-el.gate
		drop()
	})
	if err := ctx.Err(); err != nil {
		unlock()
		return nil, err
	}
	return unlock, nil
}

func (a *App) activeControls(id string) chan agent.Control {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.active[id]
}

func (a *App) deliverRunCancel(id string) bool {
	a.mu.Lock()
	st, controls := a.activeCtrl[id], a.active[id]
	a.mu.Unlock()
	if st != nil {
		st.triggerCancel()
		return true
	}
	if controls != nil {
		if !offer(controls, agent.Control{Kind: "cancel"}) {
			select {
			case <-controls:
			default:
			}
			offer(controls, agent.Control{Kind: "cancel"})
		}
		return true
	}
	return false
}

type cachedProbe struct {
	info       agent.Info
	configHash string
	updatedAt  time.Time
}

type probeCall struct {
	done        chan struct{}
	configHash  string
	force       bool
	fetchQuota  bool
	manualQuota bool
	info        agent.Info
}

func New(ctx context.Context, dataDir string, db *store.Store, adapters map[string]agent.Adapter, cancel context.CancelFunc) (*App, error) {
	if err := db.Recover(ctx); err != nil {
		return nil, err
	}
	settings, err := LoadRuntimeSettings(dataDir)
	if err != nil {
		slog.Warn("load runtime settings, using defaults", "error", err)
		settings = domain.DefaultRuntimeSettings()
	}
	extSettings, err := extensions.LoadSettings(dataDir)
	if err != nil {
		slog.Warn("load extension settings, using defaults", "error", err)
		extSettings = domain.DefaultExtensionSettings()
	}
	a := &App{appCtx: ctx, dataDir: dataDir, db: db, adapters: adapters, settings: settings, extensions: extSettings, cancel: cancel,
		active: make(map[string]chan agent.Control), activeCtrl: make(map[string]*activeRunState), entityLocks: make(map[string]*entityLock), done: make(chan struct{}),
		terminals:     terminals{sessions: make(map[string]*terminalSession)},
		termResume:    terminal.OpenResumeStore(filepath.Join(dataDir, "terminal-resume.json")),
		tools:         toolsState{threadTokens: make(map[string]string), grants: make(map[string]domain.Run)},
		collab:        newSessionCollabState(),
		asks:          newHostAskState(),
		subagents:     newSubagentManager(),
		installer:     newInstallerState(),
		auth:          newRuntimeAuthState(),
		updater:       updater.NewManager(updater.Options{DataDir: dataDir}),
		cua:           cua.NewManager(dataDir, settings.ComputerUse),
		tern:          tern.NewManager(dataDir),
		cliTerms:      newCLITerminals(filepath.Join(dataDir, "cli-tabs.json")),
		judge:         judge.NewManager(dataDir),
		board:         newBoardStore(dataDir),
		plugins:       pluginjs.NewManager(dataDir),
		probeCache:    loadProbeCacheEntries(dataDir, settings),
		probeInFlight: make(map[string]*probeCall),
		quotaInFlight: make(map[string]*probeCall),
		quotaSync:     newQuotaSyncState(),
		idleTimeout:   parseDaemonIdleTimeout()}
	a.lastRPCAt.Store(time.Now().UnixNano())
	a.openCodeOAuth = newOpenCodeOAuthManager(dataDir, func(_ string) {
		a.invalidateProviderQuotaCache()
	})
	a.browserMgr = browser.NewManager(dataDir, func() {
		if a.db != nil {
			_ = a.db.EmitEvent(context.Background(), "browser.updated", "browser")
		}
	})
	a.browserAgent = bAgent.NewFacade(a.browserMgr)
	a.tern.SetConfig(settings.CLITerminal)
	a.tern.SetTabSpawner(a.spawnCLITab)
	if a.updater != nil {
		a.updater.SetConfig(settings.Updater)
	}
	a.dag = newDAGEngine(ctx, a)
	a.dag.Recover(ctx)
	a.restoreCLITerminals(ctx)
	a.relay = newRelayManager(a, dataDir, settings.Relay)
	a.relay.MaybeAutoStart(ctx)
	db.CleanupStaleArchiveTemps()
	go a.storageMaintenanceLoop(ctx)
	go a.schedule(ctx)
	if a.idleTimeout > 0 {
		go a.idleMonitorLoop(ctx)
	}
	return a, nil
}

func (a *App) Wait() { <-a.done }

func ProbeAll(ctx context.Context, adapters map[string]agent.Adapter) map[string]agent.Info {
	out := make(map[string]agent.Info)
	var workers sync.WaitGroup
	var mu sync.Mutex
	for key, adapter := range adapters {
		workers.Go(func() {
			info := adapter.Probe(ctx)
			mu.Lock()
			out[key] = info
			mu.Unlock()
		})
	}
	workers.Wait()
	return out
}

// EnableAutoMagpieSync enables automatic background discovery and synchronization of a
// running local Magpie multi-protocol gateway into compatible agent catalogs.
func (a *App) EnableAutoMagpieSync() {
	if a == nil {
		return
	}
	a.magpieSyncMu.Lock()
	a.autoMagpieSync = true
	a.magpieSyncMu.Unlock()
}

// DisableAutoMagpieSync pauses automatic local Magpie discovery when no GUI client is attached.
func (a *App) DisableAutoMagpieSync() {
	if a == nil {
		return
	}
	a.magpieSyncMu.Lock()
	a.autoMagpieSync = false
	a.magpieSyncMu.Unlock()
}

func (a *App) effectiveGUIActiveWindow() time.Duration {
	if a.guiActiveWindow > 0 {
		return a.guiActiveWindow
	}
	return 15 * time.Second
}

func (a *App) effectiveGUIBgStopDelay() time.Duration {
	if a.guiBgStopDelay > 0 {
		return a.guiBgStopDelay
	}
	return 60 * time.Second
}

// beginGUIClientActivity marks a GUI client as active, lazily starting GUI-only
// background tasks (probe warmup, quota polling, auto Magpie sync), and returns
// a release callback that schedules shutdown of those background tasks after
// 60 seconds without GUI activity.
func (a *App) beginGUIClientActivity() func() {
	if a == nil {
		return func() {}
	}
	a.guiClientMu.Lock()
	a.guiEventsActive++
	a.lastGUIActiveAt = time.Now()
	if a.guiBgTimer != nil {
		a.guiBgTimer.Stop()
		a.guiBgTimer = nil
	}
	startBG := !a.guiBgRunning && !a.isStopping()
	var bgCtx context.Context
	var warmFn, quotaFn func(context.Context)
	if startBG {
		var cancel context.CancelFunc
		bgCtx, cancel = context.WithCancel(a.lifecycleCtx())
		a.guiBgCancel = cancel
		a.guiBgRunning = true
		warmFn = a.onWarmProbes
		if warmFn == nil {
			warmFn = a.WarmProbes
		}
		quotaFn = a.onQuotaPolling
		if quotaFn == nil {
			quotaFn = a.RunQuotaPolling
		}
	}
	a.guiClientMu.Unlock()

	if startBG {
		a.EnableAutoMagpieSync()
		a.workers.Go(func() {
			warmFn(bgCtx)
			quotaFn(bgCtx)
		})
	}

	var once sync.Once
	return func() {
		once.Do(func() {
			a.guiClientMu.Lock()
			if a.guiEventsActive > 0 {
				a.guiEventsActive--
			}
			a.lastGUIActiveAt = time.Now()
			if a.guiEventsActive == 0 && a.guiBgRunning {
				delay := a.effectiveGUIBgStopDelay()
				if a.guiBgTimer != nil {
					a.guiBgTimer.Stop()
				}
				a.guiBgTimer = time.AfterFunc(delay, a.stopGUIBackgroundIfInactive)
			}
			a.guiClientMu.Unlock()
		})
	}
}

func (a *App) stopGUIBackgroundIfInactive() {
	a.guiClientMu.Lock()
	if a.guiEventsActive > 0 || !a.guiBgRunning {
		a.guiBgTimer = nil
		a.guiClientMu.Unlock()
		return
	}
	delay := a.effectiveGUIBgStopDelay()
	if elapsed := time.Since(a.lastGUIActiveAt); elapsed < delay {
		a.guiBgTimer = time.AfterFunc(delay-elapsed, a.stopGUIBackgroundIfInactive)
		a.guiClientMu.Unlock()
		return
	}
	cancel := a.guiBgCancel
	a.guiBgCancel = nil
	a.guiBgRunning = false
	a.guiBgTimer = nil
	a.guiClientMu.Unlock()

	a.DisableAutoMagpieSync()
	if cancel != nil {
		cancel()
	}
}

func (a *App) stopGUIBackground() {
	a.guiClientMu.Lock()
	if a.guiBgTimer != nil {
		a.guiBgTimer.Stop()
		a.guiBgTimer = nil
	}
	cancel := a.guiBgCancel
	a.guiBgCancel = nil
	a.guiBgRunning = false
	a.guiClientMu.Unlock()
	a.DisableAutoMagpieSync()
	if cancel != nil {
		cancel()
	}
}

func (a *App) schedule(ctx context.Context) {
	defer close(a.done)
	defer a.closeAdapters()
	defer a.closeTerminals()
	defer a.cancelInstalls()
	defer a.cancelAuthJobs()
	defer func() {
		a.stopGUIBackground()
		if a.dag != nil {
			a.dag.Shutdown()
		}
		if a.relay != nil {
			a.relay.Shutdown()
		}
		if a.tern != nil {
			a.tern.Close()
		}
		if a.cliTerms != nil {
			a.cliTerms.closeAll()
		}
		if a.judge != nil {
			a.judge.Close()
		}
		if a.cua != nil {
			a.cua.Shutdown()
		}
		if a.updater != nil {
			a.updater.Close()
		}
		if a.browserMgr != nil {
			a.browserMgr.Shutdown()
		}
		a.closeProviderProxy()
		if a.openCodeOAuth != nil {
			a.openCodeOAuth.Close()
		}
		if a.db != nil {
			mCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_, _ = a.db.Maintain(mCtx, store.MaintainOptions{})
			cancel()
		}
	}()
	defer func() {
		a.mu.Lock()
		a.stopping = true
		a.mu.Unlock()
		a.workers.Wait()
	}()
	wakeup := make(chan struct{}, 1)
	for ctx.Err() == nil {
		changed := a.db.Signal()
		a.retryRunAbort(ctx)
		a.restartGate.RLock()
		a.mu.Lock()
		canClaim := !a.stopping && len(a.active) < concurrency
		a.mu.Unlock()
		if canClaim {
			run, thread, err := a.db.Claim(ctx)
			if err == nil {
				controls := make(chan agent.Control, 64)
				runState := &activeRunState{controls: controls}
				a.mu.Lock()
				a.active[run.ID] = controls
				if a.activeCtrl == nil {
					a.activeCtrl = make(map[string]*activeRunState)
				}
				a.activeCtrl[run.ID] = runState
				a.mu.Unlock()
				a.restartGate.RUnlock()
				a.workers.Go(func() {
					defer func() {
						a.mu.Lock()
						delete(a.active, run.ID)
						delete(a.activeCtrl, run.ID)
						a.mu.Unlock()
						select {
						case wakeup <- struct{}{}:
						default:
						}
					}()

					// A cancellation can commit between Claim and registration.
					current, err := a.db.RunContext(ctx, run.ID)
					if err != nil {
						a.finishRunResilient(context.Background(), thread, run, agent.Result(domain.Interrupted, "Run dispatch stopped: "+err.Error()), "host", nil, store.Followup{})
						return
					}
					if current.State == domain.Cancelling {
						runState.triggerCancel()
					} else if current.State != domain.Dispatching {
						return
					}
					a.execute(ctx, thread, run, controls, runState)
				})
				continue
			}
			if !errors.Is(err, domain.ErrNotFound) && ctx.Err() == nil {
				slog.Error("claim", "error", err)
			}
		}
		a.restartGate.RUnlock()
		select {
		case <-changed:
		case <-wakeup:
		case <-time.After(2 * time.Second):
		case <-ctx.Done():
		}
	}
}

func (a *App) isStopping() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.stopping
}

func (a *App) startBackgroundWork(work func()) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.stopping || (a.appCtx != nil && a.appCtx.Err() != nil) {
		return false
	}
	a.workers.Go(work)
	return true
}

func (a *App) activeRunCount() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.active)
}

func (a *App) activeDAGRunCount(ctx context.Context) int {
	if a == nil || a.db == nil {
		return 0
	}
	n, err := a.db.CountActiveDAGRuns(ctx)
	if err != nil {
		return 0
	}
	return n
}

func (a *App) isDaemonIdle(ctx context.Context) bool {
	return a.activeRunCount() == 0 &&
		a.activeDAGRunCount(ctx) == 0 &&
		a.activeTerminalCount() == 0 &&
		a.activeClientCount() == 0
}

func (a *App) touchActivity() {
	if a != nil {
		a.lastRPCAt.Store(time.Now().UnixNano())
	}
}

func parseDaemonIdleTimeout() time.Duration {
	raw := strings.TrimSpace(os.Getenv("KEPHAL_DAEMON_IDLE_TIMEOUT"))
	if raw == "" {
		return defaultDaemonIdleTimeout
	}
	switch strings.ToLower(raw) {
	case "0", "0s", "off", "disabled", "infinite", "none", "-1":
		return 0
	}
	d, err := time.ParseDuration(raw)
	if err != nil || d <= 0 {
		return defaultDaemonIdleTimeout
	}
	return d
}

func (a *App) idleMonitorLoop(ctx context.Context) {
	timeout := a.idleTimeout
	if timeout <= 0 {
		return
	}
	interval := timeout / 4
	if interval < 15*time.Millisecond {
		interval = 15 * time.Millisecond
	}
	if interval > 2*time.Second {
		interval = 2 * time.Second
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	var idleSince time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-a.done:
			return
		case now := <-ticker.C:
			if a.isStopping() || ctx.Err() != nil {
				return
			}
			if !a.isDaemonIdle(ctx) {
				idleSince = time.Time{}
				continue
			}
			lastAct := time.Unix(0, a.lastRPCAt.Load())
			if idleSince.IsZero() {
				if lastAct.After(now) {
					idleSince = now
				} else {
					idleSince = lastAct
				}
			} else if lastAct.After(idleSince) {
				idleSince = lastAct
			}
			if now.Sub(idleSince) >= timeout {
				a.RequestShutdown()
				return
			}
		}
	}
}

func (a *App) activeTerminalCount() int {
	count := 0
	a.terminals.mu.Lock()
	for _, s := range a.terminals.sessions {
		if s != nil && s.term != nil {
			if _, running, _ := s.term.Status(); running {
				count++
			}
		}
	}
	a.terminals.mu.Unlock()

	if a.cliTerms != nil {
		a.cliTerms.mu.Lock()
		count += a.cliTerms.starting
		for _, tab := range a.cliTerms.builtin {
			if tab != nil && tab.term != nil {
				if _, running, _ := tab.term.Status(); running {
					count++
				}
			}
		}
		a.cliTerms.mu.Unlock()
	}
	return count
}

func (a *App) activeClientCount() int {
	count := 0
	a.guiClientMu.Lock()
	if a.guiEventsActive > 0 || (!a.lastGUIActiveAt.IsZero() && time.Since(a.lastGUIActiveAt) <= a.effectiveGUIActiveWindow()) {
		count++
	}
	a.guiClientMu.Unlock()

	if a.relay != nil {
		count += a.relay.activeClientCount()
	}
	return count
}

func (a *App) connectInfo(ctx context.Context) (ConnectInfo, error) {
	return a.connectInfoMode(ctx, false)
}

func (a *App) connectInfoStrict(ctx context.Context) (ConnectInfo, error) {
	return a.connectInfoMode(ctx, true)
}

func (a *App) connectInfoMode(ctx context.Context, strictDAGCount bool) (ConnectInfo, error) {
	a.installer.mu.Lock()
	jobs := len(a.installer.cancels)
	a.installer.mu.Unlock()
	a.auth.mu.Lock()
	jobs += len(a.auth.cancels)
	a.auth.mu.Unlock()
	if a.updater != nil && a.updater.HasActiveJob() {
		jobs++
	}
	dagRuns := 0
	if a.db != nil {
		n, err := a.db.CountActiveDAGRuns(ctx)
		if err != nil {
			if strictDAGCount {
				return ConnectInfo{}, err
			}
		} else {
			dagRuns = n
		}
	}
	return ConnectInfo{
		Version:         buildinfo.Version(),
		Backend:         "kephal",
		BuildID:         buildinfo.BuildFingerprint(),
		ExePath:         buildinfo.ExecutablePath(),
		PID:             os.Getpid(),
		APILevel:        DaemonAPILevel,
		ActiveJobs:      jobs,
		ActiveRuns:      a.activeRunCount(),
		ActiveDAGRuns:   dagRuns,
		ActiveTerminals: a.activeTerminalCount(),
		Clients:         a.activeClientCount(),
	}, nil
}

func (a *App) closeAdapters() {
	for _, ad := range a.adapters {
		if sm, ok := ad.(agent.SessionManager); ok {
			_ = sm.Close()
		}
	}
}

func (a *App) evictThreadSessions(threadIDs []string) {
	if len(threadIDs) == 0 {
		return
	}
	for _, ad := range a.adapters {
		if sm, ok := ad.(agent.SessionManager); ok {
			for _, tid := range threadIDs {
				sm.EvictThread(tid)
			}
		}
	}
	if a.cua != nil {
		for _, tid := range threadIDs {
			a.cua.CloseSession(tid)
		}
	}
}

// prepareRestart checks work on the server, while RPC admission and run claims
// are excluded. A busy daemon stays available and the GUI can retry when idle.
func (a *App) prepareRestart(ctx context.Context, p PrepareRestartParams) (bool, error) {
	if p.PID != os.Getpid() || p.BuildID != buildinfo.BuildFingerprint() {
		return false, fmt.Errorf("%w: daemon changed before restart", domain.ErrConflict)
	}
	if p.Force {
		return a.beginShutdown(ctx, true)
	}
	if !a.restartGate.TryLock() {
		return false, nil
	}
	defer a.restartGate.Unlock()
	info, err := a.connectInfoStrict(ctx)
	if err != nil || info.HasWork() {
		return false, err
	}
	a.restartDraining = true
	return a.beginShutdown(ctx, true)
}

func (a *App) RequestShutdown() {
	_, _ = a.beginShutdown(context.Background(), false)
}

func (a *App) beginShutdown(_ context.Context, waitForIPC bool) (bool, error) {
	a.mu.Lock()
	if a.stopping {
		a.mu.Unlock()
		return true, nil
	}
	a.stopping = true
	active := make([]string, 0, len(a.active))
	for id := range a.active {
		active = append(active, id)
	}
	a.mu.Unlock()
	go func() {
		defer a.cancel()
		if waitForIPC {
			// Allow the shutdown IPC reply to flush before closing the listener.
			time.Sleep(25 * time.Millisecond)
		}
		if len(active) > 0 {
			cmdCtx, cancel := context.WithTimeout(context.Background(), time.Second)
			for _, id := range active {
				_, _ = a.db.Command(cmdCtx, domain.ID(), "shutdown", func(c *store.Command) (any, error) {
					return c.Cancel(id)
				})
				a.deliverRunCancel(id)
			}
			cancel()
			// Give active runtimes a brief window to confirm clean interruption
			// before cancelling ctx (which immediately kills child process groups).
			start := time.Now()
			for time.Since(start) < 1200*time.Millisecond {
				a.mu.Lock()
				count := len(a.active)
				a.mu.Unlock()
				if count == 0 {
					break
				}
				time.Sleep(50 * time.Millisecond)
			}
		}
	}()
	return true, nil
}
