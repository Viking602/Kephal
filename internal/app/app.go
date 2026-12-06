package app

import (
	"context"
	"errors"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"kephal/internal/browser"
	bAgent "kephal/internal/browser/agent"
	"kephal/internal/cua"
	"kephal/internal/domain"
	"kephal/internal/extensions"
	"kephal/internal/judge"
	"kephal/internal/pluginjs"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/tern"
)

const (
	MaxInput    = 32 << 10
	concurrency = 8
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
	stopping          bool
	tools             toolsState
	collab            *sessionCollabState
	asks              *hostAskState
	subagents         *subagentManager
	installer         installerState
	auth              runtimeAuthState
	cua               *cua.Manager
	browserMgr        *browser.Manager
	browserAgent      *bAgent.Facade
	relay             *relayManager
	tern              *tern.Manager
	cliTerms          *cliTerminals
	judge             *judge.Manager
	board             *boardStore
	plugins           *pluginjs.Manager
	probeMu           sync.Mutex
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
	magpieSyncMu      sync.Mutex
	autoMagpieSync    bool
	lastMagpieSync    time.Time
	magpieDetector    func(context.Context, string, []string) MagpieStatus
	retryBackoffs     []time.Duration // optional override for tests; nil uses defaultAutoRetryBackoffs
	silentRetryDelays []time.Duration // optional override for tests; nil uses defaultSilentRetryBackoffs

	agyWritePreviews sync.Map // legacy entry ID to recoveredWritePreview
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
		tools:         toolsState{threadTokens: make(map[string]string), grants: make(map[string]domain.Run)},
		collab:        newSessionCollabState(),
		asks:          newHostAskState(),
		subagents:     newSubagentManager(),
		installer:     newInstallerState(),
		auth:          newRuntimeAuthState(),
		cua:           cua.NewManager(dataDir, settings.ComputerUse),
		tern:          tern.NewManager(dataDir),
		cliTerms:      newCLITerminals(),
		judge:         judge.NewManager(dataDir),
		board:         newBoardStore(dataDir),
		plugins:       pluginjs.NewManager(dataDir),
		probeCache:    loadProbeCacheEntries(dataDir, settings),
		probeInFlight: make(map[string]*probeCall),
		quotaInFlight: make(map[string]*probeCall),
		quotaSync:     newQuotaSyncState()}
	a.browserMgr = browser.NewManager(dataDir, func() {
		if a.db != nil {
			_ = a.db.EmitEvent(context.Background(), "browser.updated", "browser")
		}
	})
	a.browserAgent = bAgent.NewFacade(a.browserMgr)
	a.tern.SetConfig(settings.CLITerminal)
	a.tern.SetTabSpawner(a.spawnCLITab)
	a.relay = newRelayManager(a, dataDir, settings.Relay)
	a.relay.MaybeAutoStart(ctx)
	db.CleanupStaleArchiveTemps()
	go a.storageMaintenanceLoop(ctx)
	go a.schedule(ctx)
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

func (a *App) EnableInProcessBrowserEngine() {
	if a != nil && a.browserMgr != nil {
		a.browserMgr.SetInProcessEngine(true)
	}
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

func (a *App) schedule(ctx context.Context) {
	defer close(a.done)
	defer a.closeAdapters()
	defer a.closeTerminals()
	defer a.cancelInstalls()
	defer a.cancelAuthJobs()
	defer func() {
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
		if a.browserMgr != nil {
			a.browserMgr.Shutdown()
		}
		a.closeProviderProxy()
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
