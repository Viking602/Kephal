package cua

import (
	"context"
	"fmt"
	"os/exec"
	"runtime"
	"sync"
	"time"

	"kephal/internal/domain"
)

// Manager is the daemon-scoped coordinator for standalone cua-driver lifecycle,
// macOS permission probing/granting, update installation, MCP session pooling,
// and the guarded kephal_computer tool facade.
type Manager struct {
	dataDir   string
	mu        sync.RWMutex
	cfg       domain.ComputerUseConfig
	installer *Installer
	pool      *DriverPool
	facade    *Facade

	grantMu     sync.Mutex
	cancelGrant context.CancelFunc
	grantGen    uint64
}

// NewManager initializes a CUA Manager storing managed screenshots under dataDir.
func NewManager(dataDir string, initial domain.ComputerUseConfig) *Manager {
	m := &Manager{
		dataDir:   dataDir,
		cfg:       domain.NormalizeComputerUseConfig(initial),
		installer: NewInstaller(),
	}
	m.pool = NewDriverPool(func() string {
		bin, _ := ResolveDriverBinary(m.Config().DriverPath)
		return bin
	})
	m.facade = NewFacade(dataDir, m.pool, func(ctx context.Context) domain.ComputerDriverStatus {
		return m.Status(ctx, false)
	})
	return m
}

// Config returns the active ComputerUseConfig.
func (m *Manager) Config() domain.ComputerUseConfig {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.cfg
}

// SetConfig updates the cached ComputerUseConfig; if Computer Use is disabled,
// active driver MCP sessions are gracefully terminated.
func (m *Manager) SetConfig(cfg domain.ComputerUseConfig) {
	norm := domain.NormalizeComputerUseConfig(cfg)
	m.mu.Lock()
	wasEnabled := m.cfg.Enabled
	prevPath := m.cfg.DriverPath
	m.cfg = norm
	m.mu.Unlock()

	if (wasEnabled && !norm.Enabled) || prevPath != norm.DriverPath {
		m.pool.CloseAll()
	}
}

// Status probes local cua-driver installation, daemon state, and OS permissions.
func (m *Manager) Status(ctx context.Context, freshPermissionProbe bool) domain.ComputerDriverStatus {
	return ProbeStatus(ctx, StatusOptions{
		DriverPathOverride:   m.Config().DriverPath,
		FreshPermissionProbe: freshPermissionProbe,
		HasActiveSessions:    m.pool.HasActiveSessions(),
	})
}

// State returns the full combined ComputerState snapshot for the Settings UI.
func (m *Manager) State(ctx context.Context, freshPermissionProbe bool) domain.ComputerState {
	st := m.Status(ctx, freshPermissionProbe)
	upd := m.installer.CachedUpdate()
	upd.CurrentVersion = st.Version
	if upd.LatestVersion != "" && upd.Error == "" {
		upd.UpdateAvailable = isNewerVersion(upd.LatestVersion, st.Version)
	}
	return domain.ComputerState{
		Config:  m.Config(),
		Status:  st,
		Update:  upd,
		Install: m.installer.JobStatus(),
	}
}

// CheckUpdate checks GitHub releases for a newer cua-driver version.
func (m *Manager) CheckUpdate(ctx context.Context, force bool) domain.ComputerUpdateInfo {
	st := m.Status(ctx, false)
	return m.installer.CheckUpdate(ctx, st.Version, force)
}

// InstallStatus returns the current/last install job progress.
func (m *Manager) InstallStatus() domain.ComputerInstallJob {
	return m.installer.JobStatus()
}

// StartInstall begins an asynchronous cua-driver install job.
func (m *Manager) StartInstall(ctx context.Context) domain.ComputerInstallJob {
	return m.installer.StartInstall(ctx, "install", "", func(err error) {
		if err == nil {
			m.pool.CloseAll()
		}
	})
}

// StartUpdate begins an asynchronous cua-driver update job (optionally pinned to targetVersion).
func (m *Manager) StartUpdate(ctx context.Context, targetVersion string) domain.ComputerInstallJob {
	return m.installer.StartInstall(ctx, "update", targetVersion, func(err error) {
		if err == nil {
			m.pool.CloseAll()
		}
	})
}

// CancelInstall cancels any in-flight install/update job.
func (m *Manager) CancelInstall() domain.ComputerInstallJob {
	return m.installer.Cancel()
}

// GrantPermissions opens macOS permission prompts/settings via `cua-driver permissions grant`
// (or directly opens the requested macOS System Settings Privacy pane).
func (m *Manager) GrantPermissions(ctx context.Context, pane string) error {
	if runtime.GOOS != "darwin" {
		return nil
	}
	// Direct System Settings deep links (Accessibility / Screen Recording)
	switch pane {
	case "accessibility":
		_, err := runShortCommand(ctx, 5*time.Second, "open", "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
		return err
	case "screen_recording":
		_, err := runShortCommand(ctx, 5*time.Second, "open", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
		return err
	}

	bin, _ := ResolveDriverBinary(m.Config().DriverPath)
	if bin == "" {
		return fmt.Errorf("cua-driver is not installed")
	}

	m.grantMu.Lock()
	oldCancel := m.cancelGrant
	m.grantGen++
	gen := m.grantGen
	gctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	m.cancelGrant = cancel
	m.grantMu.Unlock()
	if oldCancel != nil {
		oldCancel()
	}

	go func() {
		defer cancel()
		cmd := exec.CommandContext(gctx, bin, "permissions", "grant")
		hideCmdWindow(cmd)
		_ = cmd.Run()
		m.grantMu.Lock()
		if m.grantGen == gen {
			m.cancelGrant = nil
		}
		m.grantMu.Unlock()
	}()
	return nil
}

// CancelPermissionGrant aborts an in-flight `cua-driver permissions grant` process.
func (m *Manager) CancelPermissionGrant() {
	m.grantMu.Lock()
	cancel := m.cancelGrant
	m.grantGen++
	m.cancelGrant = nil
	m.grantMu.Unlock()
	if cancel != nil {
		cancel()
	}
}

// ListTools handles kephal_computer.list_tools requests.
func (m *Manager) ListTools(names []string) map[string]any {
	return m.facade.ListTools(names)
}

// CallTool handles kephal_computer.call_tool requests.
func (m *Manager) CallTool(ctx context.Context, cctx CallContext, name string, args map[string]any) CallResult {
	if !m.Config().Enabled {
		return errorResult("COMPUTER_USE_DISABLED", map[string]any{
			"tool":    name,
			"message": "Computer Automation is currently disabled in Kephal Settings > Automation.",
		})
	}
	return m.facade.CallTool(ctx, cctx, name, args)
}

// CloseSession cleans up the driver MCP process and snapshot cache for a thread.
func (m *Manager) CloseSession(sessionID string) {
	if sessionID == "" {
		return
	}
	m.pool.CloseSession(sessionID)
	m.facade.ClearSession(sessionID)
}

// Shutdown terminates all active driver MCP sessions and cancels any running jobs.
func (m *Manager) Shutdown() {
	m.CancelPermissionGrant()
	m.installer.Cancel()
	m.pool.shutdown()
}
