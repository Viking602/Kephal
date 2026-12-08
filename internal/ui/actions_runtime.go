package ui

import (
	"context"
	"fmt"
	"maps"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func (s *desktop) availableRuntimes() []string {
	rts := domain.RegisteredRuntimes()
	out := make([]string, 0, len(rts))
	for _, desc := range rts {
		if s.probes[desc.ID].Available {
			out = append(out, desc.ID)
		}
	}
	return out
}

func runtimeName(id string) string {
	if desc, ok := domain.RuntimeByID(id); ok {
		return desc.Name
	}
	if strings.EqualFold(strings.TrimSpace(id), "opencode") {
		return "OpenCode"
	}
	return id
}

// orderedRuntimes returns all registered runtime IDs respecting user-configured AgentOrder,
// with newly registered runtimes appended in registry order.
func (s *desktop) orderedRuntimes() []string {
	reg := domain.RegisteredRuntimes()
	out := make([]string, 0, len(reg))
	seen := make(map[string]bool, len(reg))
	for _, id := range s.prefs.AgentOrder {
		norm := strings.ToLower(strings.TrimSpace(id))
		if norm != "" && domain.IsKnownRuntime(norm) && !seen[norm] {
			out = append(out, norm)
			seen[norm] = true
		}
	}
	for _, desc := range reg {
		if !seen[desc.ID] {
			out = append(out, desc.ID)
			seen[desc.ID] = true
		}
	}
	return out
}

func (s *desktop) isAgentPinned(id string) bool {
	norm := strings.ToLower(strings.TrimSpace(id))
	return slices.Contains(s.prefs.PinnedAgents, norm)
}

func (s *desktop) togglePinAgent(id string) {
	norm := strings.ToLower(strings.TrimSpace(id))
	if norm == "" {
		return
	}
	if idx := slices.Index(s.prefs.PinnedAgents, norm); idx >= 0 {
		s.prefs.PinnedAgents = slices.Delete(slices.Clone(s.prefs.PinnedAgents), idx, idx+1)
		s.bumpPrefs()
		s.persistLayout()
		return
	}
	s.prefs.PinnedAgents = append(slices.Clone(s.prefs.PinnedAgents), norm)
	s.bumpPrefs()
	s.persistLayout()
}

func (s *desktop) isAgentHidden(id string) bool {
	norm := strings.ToLower(strings.TrimSpace(id))
	return slices.Contains(s.prefs.HiddenAgents, norm)
}

func (s *desktop) setAgentHidden(id string, hidden bool) {
	norm := strings.ToLower(strings.TrimSpace(id))
	if norm == "" {
		return
	}
	idx := slices.Index(s.prefs.HiddenAgents, norm)
	if hidden {
		if idx < 0 {
			s.prefs.HiddenAgents = append(slices.Clone(s.prefs.HiddenAgents), norm)
			s.bumpPrefs()
			s.persistLayout()
		}
		return
	}
	if idx >= 0 {
		s.prefs.HiddenAgents = slices.Delete(slices.Clone(s.prefs.HiddenAgents), idx, idx+1)
		s.bumpPrefs()
		s.persistLayout()
	}
}

func (s *desktop) moveAgentOrder(id string, delta int) {
	order := s.orderedRuntimes()
	idx := slices.Index(order, strings.ToLower(strings.TrimSpace(id)))
	if idx < 0 {
		return
	}
	next := idx + delta
	if next < 0 || next >= len(order) {
		return
	}
	order[idx], order[next] = order[next], order[idx]
	s.prefs.AgentOrder = order
	s.bumpPrefs()
	s.persistLayout()
}

func (s *desktop) ensureSettingsInit() {
	if s.runtimeSettings.Runtimes == nil {
		s.runtimeSettings = domain.DefaultRuntimeSettings()
	}
	if s.settingsDraft.Runtimes == nil {
		s.settingsDraft = s.runtimeSettings.Clone()
	}
	if s.settingsEnvText == nil {
		rts := domain.RegisteredRuntimes()
		s.settingsEnvText = make(map[string]string, len(rts))
		s.syncDraftEnvText()
	}
	if s.settingsRuntime == "" {
		if rts := domain.RegisteredRuntimes(); len(rts) > 0 {
			s.settingsRuntime = rts[0].ID
		}
	}
	if s.settingsDataDir == "" {
		s.settingsDataDir = s.client.DataDir
	}
	if s.installJobs == nil {
		s.installJobs = make(map[string]app.InstallJob)
	}
	if s.authJobs == nil {
		s.authJobs = make(map[string]app.AuthJob)
	}
	if s.authInputText == nil {
		s.authInputText = make(map[string]string)
	}
}

func (s *desktop) syncDraftEnvText() {
	rts := domain.RegisteredRuntimes()
	if s.settingsEnvText == nil {
		s.settingsEnvText = make(map[string]string, len(rts))
	}
	for _, desc := range rts {
		s.settingsEnvText[desc.ID] = agent.FormatEnvLines(s.settingsDraft.ConfigFor(desc.ID).Env)
	}
}

func (s *desktop) openSettings(tab int, rt string) {
	s.ensureSettingsInit()
	rx := s.rxInit()
	wasOpen := s.settings
	if tab >= 0 {
		s.setSettingsTab(tab)
	}
	if rt != "" {
		s.settingsRuntime = rt
		rx.settingsRuntime.Set(rt)
	}
	s.setSettingsOpen(true)
	if !wasOpen {
		s.archivedUI = archivedSessionsUIState{}
		s.bumpArchived()
	}
	if tab == 9 {
		s.cliTerm.showAppearance = false
		s.bumpCLITerm()
	}
	s.settingsPageAnim = settingsRevealAnim{}
	s.settingsSubAnim = settingsRevealAnim{}
	s.settingsQuotaEntered = time.Time{}
	s.settingsSaved = false
	s.settingsErr = ""
	s.settingsTitleModelPopOpen = false
	rx.settingsTitleModelPopOpen.Set(false)
	s.settingsUIFontPopOpen = false
	rx.settingsUIFontPopOpen.Set(false)
	s.settingsCodeFontPopOpen = false
	rx.settingsCodeFontPopOpen.Set(false)
	s.mp.modelAgentPopOpen = false
	s.bumpSettings()
	s.bumpMP()
	if s.settingsTab == settingsTabSandbox {
		s.loadSandboxConfig(false)
	}
	if s.settingsTab == settingsTabUpdates {
		s.loadUpdaterStatus()
	}
	s.loadInstallStatus()
	s.loadAuthStatus()
	if s.connected {
		s.loadSettings()
		if s.settingsTab == 4 {
			s.loadUsageStats()
			s.hydrateCachedQuota("")
			s.loadProviderQuotas(false)
		}
		if s.settingsTab == 7 {
			s.loadComputerStatus(false)
		}
		if s.settingsTab == 9 {
			s.loadCLITerminalConfig(false)
		}
		if s.settingsTab == 1 || len(s.probes) == 0 {
			s.probe()
		}
		if s.settingsTab == 10 {
			s.loadProviderOAuthStatus("")
		}
	}
}

func (s *desktop) loadUsageStats() {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		var stats domain.UsageStats
		ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
		err := s.client.Call(ctx, "usage.stats", "", nil, &stats)
		cancel()
		if err != nil {
			return
		}
		s.post(func() {
			s.usageStats = stats
			s.usageStatsLoaded = true
			s.bumpUsage()
		})
	}()
}

func (s *desktop) loadProviderQuotas(force bool) {
	if !s.connected || s.ctx == nil {
		return
	}
	if len(s.runtimeSettings.ModelProviders) == 0 && !force {
		if len(s.providerQuotas) > 0 {
			s.providerQuotas = nil
			s.bumpUsage()
			s.bumpProbes()
		}
		return
	}
	if s.providerQuotasLoading && !force {
		return
	}
	s.providerQuotasLoading = true
	s.bumpUsage()
	s.bumpProbes()
	go func() {
		var res app.ProviderQuotasResult
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		err := s.client.Call(ctx, "providers.quotas", "", app.ProviderQuotasParams{Force: force}, &res)
		cancel()
		s.post(func() {
			s.providerQuotasLoading = false
			if err == nil {
				s.providerQuotas = res.Providers
			}
			s.bumpUsage()
			s.bumpProbes()
		})
	}()
}

func (s *desktop) anyInstallRunning() bool {
	for _, j := range s.installJobs {
		if j.State == app.InstallRunning {
			return true
		}
	}
	return false
}

type pendingRuntimeProbe struct {
	force       bool
	manualQuota bool
	coldStart   bool
}

func (s *desktop) bumpRuntimeProbeGen(rt string) {
	if s.probeGenRT == nil {
		s.probeGenRT = make(map[string]uint64)
	}
	s.probeGenRT[rt]++
}

// reconcileInstalledProbe immediately applies version/path metadata reported by a
// completed install/update job so that agent's UI updates in the same frame without
// waiting for other concurrent jobs or an async probe round-trip.
func (s *desktop) reconcileInstalledProbe(rt string, job app.InstallJob) {
	if job.State != app.InstallSucceeded {
		return
	}
	if s.probes == nil {
		s.probes = make(map[string]agent.Info)
	}
	info := s.probes[rt]
	if info.Name == "" {
		info.Name = runtimeName(rt)
	}
	if job.BinaryPath != "" {
		info.Path = job.BinaryPath
		info.Available = true
	}
	if job.Version != "" {
		info.Version = job.Version
		info.Available = true
		if info.LatestVersion != "" {
			info.UpdateAvailable = agent.IsNewerVersion(job.Version, info.LatestVersion)
		} else {
			info.UpdateAvailable = false
		}
	}
	s.probes[rt] = info
	s.bumpProbes()
}

func (s *desktop) probeIsStaleForInstallJob(rt string, job app.InstallJob) bool {
	if job.State != app.InstallSucceeded {
		return false
	}
	cur, ok := s.probes[rt]
	if !ok || !cur.Available {
		return job.BinaryPath != "" || job.Version != ""
	}
	if job.Version != "" {
		if curVer, jobVer := shortVersionLabel(cur.Version), shortVersionLabel(job.Version); curVer != jobVer && agent.IsNewerVersion(cur.Version, job.Version) {
			return true
		}
		if cur.UpdateAvailable && cur.LatestVersion != "" && !agent.IsNewerVersion(job.Version, cur.LatestVersion) {
			return true
		}
	}
	return false
}

func (s *desktop) applyInstallStatus(status app.InstallStatusResponse) {
	s.ensureSettingsInit()
	if len(status.Options) > 0 {
		s.installOptions = status.Options
	}
	prevJobs := s.installJobs
	nextJobs := make(map[string]app.InstallJob, len(status.Jobs)+len(s.installStartPending))
	for rtID, job := range status.Jobs {
		nextJobs[rtID] = job
	}
	// Preserve optimistic running entries while their start RPC is still in flight
	// so a concurrent poll tick never flashes back to an older completed job.
	for rtID := range s.installStartPending {
		if prev, ok := prevJobs[rtID]; ok && prev.State == app.InstallRunning {
			if srv, hasSrv := nextJobs[rtID]; !hasSrv || srv.State != app.InstallRunning {
				nextJobs[rtID] = prev
			}
		}
	}
	s.installJobs = nextJobs

	var (
		refreshCached []string
		refreshForced []string
	)
	for rtID, job := range nextJobs {
		if s.installStartPending[rtID] {
			continue
		}
		prev, hadPrev := prevJobs[rtID]
		transitioned := hadPrev && prev.State == app.InstallRunning && job.State != app.InstallRunning
		if transitioned {
			switch job.State {
			case app.InstallSucceeded:
				if job.Action == "update" {
					s.pushSaveToast(fmt.Sprintf("%s %s", runtimeName(rtID), s.tr("updated successfully")))
				} else {
					s.pushSaveToast(fmt.Sprintf("%s %s", runtimeName(rtID), s.tr("installed successfully")))
				}
			case app.InstallFailed:
				verb := s.tr("installation failed")
				if job.Action == "update" {
					verb = s.tr("update failed")
				}
				msg := fmt.Sprintf("%s %s", runtimeName(rtID), verb)
				if job.Message != "" {
					msg += ": " + job.Message
				}
				s.pushErrorToast(msg)
			case app.InstallCancelled:
				verb := s.tr("installation cancelled")
				if job.Action == "update" {
					verb = s.tr("update cancelled")
				}
				s.pushInfoToast(fmt.Sprintf("%s %s", runtimeName(rtID), verb))
			}
		}

		needsSync := transitioned
		if !needsSync && job.State == app.InstallSucceeded {
			syncedAt, alreadySynced := s.installProbeSynced[rtID]
			if (!alreadySynced || (!job.FinishedAt.IsZero() && !syncedAt.Equal(job.FinishedAt))) && s.probeIsStaleForInstallJob(rtID, job) {
				needsSync = true
			}
		}
		if !needsSync {
			continue
		}
		if s.installProbeSynced == nil {
			s.installProbeSynced = make(map[string]time.Time)
		}
		if !job.FinishedAt.IsZero() {
			s.installProbeSynced[rtID] = job.FinishedAt
		} else {
			s.installProbeSynced[rtID] = time.Now().UTC()
		}
		// Invalidate any stale in-flight probe for this runtime and immediately refresh
		// ONLY the completed runtime without waiting for other concurrent updates.
		s.bumpRuntimeProbeGen(rtID)
		if job.State == app.InstallSucceeded {
			s.reconcileInstalledProbe(rtID, job)
		}
		if job.Version == "" {
			refreshForced = append(refreshForced, rtID)
		} else {
			refreshCached = append(refreshCached, rtID)
		}
	}
	slices.Sort(refreshCached)
	slices.Sort(refreshForced)
	if len(refreshCached) > 0 {
		s.probeRuntimesWithQueue(refreshCached, false, false, false, true)
	}
	if len(refreshForced) > 0 {
		s.probeRuntimesWithQueue(refreshForced, true, false, false, true)
	}
	s.bumpSettings()
	s.bumpProbes()
}

func (s *desktop) loadInstallStatus() {
	if s.ctx == nil {
		return
	}
	connected, needsOptions := s.connected, s.installOptions == nil
	go func() {
		var status app.InstallStatusResponse
		hasStatus := connected && s.client.Call(s.ctx, "runtime.install.status", "", nil, &status) == nil
		if needsOptions && len(status.Options) == 0 {
			rts := domain.RegisteredRuntimes()
			status.Options = make(map[string][]app.InstallOption, len(rts))
			for _, desc := range rts {
				status.Options[desc.ID] = app.InstallOptionsFor(desc.ID)
			}
		}
		s.post(func() {
			if len(status.Options) > 0 && (hasStatus || s.installOptions == nil) {
				s.installOptions = status.Options
				s.bumpSettings()
			}
			if !hasStatus {
				return
			}
			s.applyInstallStatus(status)
			if s.anyInstallRunning() {
				s.ensureInstallPoll()
			}
		})
	}()
}

func (s *desktop) ensureInstallPoll() {
	if s.installPolling || s.ctx == nil {
		return
	}
	s.installPolling = true
	go func() {
		exitedCleanly := false
		defer s.post(func() {
			s.installPolling = false
			if exitedCleanly && s.anyInstallRunning() {
				s.ensureInstallPoll()
			}
		})
		ticker := time.NewTicker(450 * time.Millisecond)
		defer ticker.Stop()
		pollFailures := 0
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
				var status app.InstallStatusResponse
				ctx, cancel := context.WithTimeout(s.ctx, 4*time.Second)
				err := s.client.Call(ctx, "runtime.install.status", "", nil, &status)
				cancel()
				if err != nil {
					pollFailures++
					if pollFailures < 3 {
						ticker.Reset(time.Second)
						continue
					}
					s.post(func() {
						for rt, job := range s.installJobs {
							if job.State == app.InstallRunning && !s.installStartPending[rt] {
								delete(s.installJobs, rt)
							}
						}
						s.bumpSettings()
						s.bumpProbes()
						s.pushErrorToast(err.Error())
					})
					return
				}
				if pollFailures != 0 {
					pollFailures = 0
					ticker.Reset(450 * time.Millisecond)
				}
				running := false
				for _, j := range status.Jobs {
					if j.State == app.InstallRunning {
						running = true
						break
					}
				}
				s.post(func() {
					s.applyInstallStatus(status)
				})
				if !running {
					exitedCleanly = true
					return
				}
			}
		}
	}()
}

func (s *desktop) startInstall(rt, method string) {
	s.startInstallAction(rt, method, s.probes != nil && s.probes[rt].Available)
}

func (s *desktop) startInstallAction(rt, method string, update bool) {
	s.ensureSettingsInit()
	s.installMethodMenu = false
	s.rxInit().installMethodMenu.Set(false)
	if s.installJobs[rt].State == app.InstallRunning {
		return
	}
	actionName := "install"
	msg := "Installing…"
	if update {
		actionName = "update"
		msg = "Updating…"
	}
	s.installJobs[rt] = app.InstallJob{
		Runtime:   rt,
		Method:    method,
		Action:    actionName,
		State:     app.InstallRunning,
		Message:   msg,
		StartedAt: time.Now().UTC(),
	}
	s.bumpSettings()
	s.bumpProbes()
	if s.writes == nil {
		return
	}
	if s.installStartPending == nil {
		s.installStartPending = make(map[string]bool)
	}
	s.installStartPending[rt] = true
	var job app.InstallJob
	s.callQuiet("runtime.install", app.InstallParams{Runtime: rt, Method: method, Update: update}, &job, func(err error) {
		delete(s.installStartPending, rt)
		if err != nil {
			s.installJobs[rt] = app.InstallJob{
				Runtime: rt,
				Method:  method,
				Action:  actionName,
				State:   app.InstallFailed,
				Message: err.Error(),
			}
			s.bumpSettings()
			s.bumpProbes()
			s.pushErrorToast(err.Error())
			return
		}
		if job.State != app.InstallRunning {
			jobs := maps.Clone(s.installJobs)
			if jobs == nil {
				jobs = make(map[string]app.InstallJob)
			}
			jobs[rt] = job
			s.applyInstallStatus(app.InstallStatusResponse{Jobs: jobs})
			return
		}
		s.installJobs[rt] = job
		s.bumpSettings()
		s.bumpProbes()
		s.ensureInstallPoll()
	})
}

func (s *desktop) cancelInstall(rt string) {
	s.ensureSettingsInit()
	if s.writes == nil {
		j := s.installJobs[rt]
		j.State = app.InstallCancelled
		j.Message = "Installation cancelled."
		s.installJobs[rt] = j
		s.bumpSettings()
		s.bumpProbes()
		s.pushInfoToast(fmt.Sprintf("%s %s", runtimeName(rt), s.tr("installation cancelled")))
		return
	}
	s.callQuiet("runtime.install.cancel", app.InstallParams{Runtime: rt}, nil, func(err error) {
		if err != nil {
			s.pushErrorToast(err.Error())
		}
		s.loadInstallStatus()
	})
}

func (s *desktop) dismissInstallJob(rt string) {
	if s.installJobs != nil && s.installJobs[rt].State != app.InstallRunning {
		delete(s.installJobs, rt)
		s.bumpSettings()
		s.bumpProbes()
	}
}

func (s *desktop) anyAuthRunning() bool {
	for _, j := range s.authJobs {
		if j.State == app.AuthRunning {
			return true
		}
	}
	return false
}

func (s *desktop) applyAuthStatus(status app.AuthStatusResponse) {
	s.ensureSettingsInit()
	prevJobs := s.authJobs
	nextJobs := make(map[string]app.AuthJob, len(status.Jobs)+len(s.authStartPending))
	for rtID, job := range status.Jobs {
		nextJobs[rtID] = job
	}
	for rtID := range s.authStartPending {
		if prev, ok := prevJobs[rtID]; ok && prev.State == app.AuthRunning {
			if srv, hasSrv := nextJobs[rtID]; !hasSrv || srv.State != app.AuthRunning {
				nextJobs[rtID] = prev
			}
		}
	}
	s.authJobs = nextJobs

	var finishedRTs []string
	for rtID, job := range nextJobs {
		if s.authStartPending[rtID] {
			continue
		}
		if prev, ok := prevJobs[rtID]; ok && prev.State == app.AuthRunning && job.State != app.AuthRunning {
			switch job.State {
			case app.AuthSucceeded:
				if job.Action == "logout" {
					s.pushInfoToast(fmt.Sprintf("%s %s", runtimeName(rtID), s.tr("signed out")))
				} else if job.Account != nil && job.Account.Email != "" {
					s.pushSaveToast(fmt.Sprintf("%s %s (%s)", runtimeName(rtID), s.tr("signed in"), job.Account.Email))
				} else {
					s.pushSaveToast(fmt.Sprintf("%s %s", runtimeName(rtID), s.tr("signed in")))
				}
			case app.AuthFailed:
				msg := fmt.Sprintf("%s %s", runtimeName(rtID), s.tr("sign-in failed"))
				if job.Message != "" {
					msg += ": " + job.Message
				}
				s.pushErrorToast(msg)
			case app.AuthCancelled:
				s.pushInfoToast(fmt.Sprintf("%s %s", runtimeName(rtID), s.tr("sign-in cancelled")))
			}
			s.bumpRuntimeProbeGen(rtID)
			finishedRTs = append(finishedRTs, rtID)
		}
	}
	if len(finishedRTs) > 0 {
		slices.Sort(finishedRTs)
		s.probeRuntimesWithQueue(finishedRTs, true, true, false, true)
	}
	s.bumpSettings()
	s.bumpProbes()
	s.bumpMP()
}

func (s *desktop) loadAuthStatus() {
	if s.ctx == nil || !s.connected {
		return
	}
	go func() {
		var status app.AuthStatusResponse
		if s.client.Call(s.ctx, "runtime.auth.status", "", nil, &status) != nil {
			return
		}
		s.post(func() {
			s.applyAuthStatus(status)
			if s.anyAuthRunning() {
				s.ensureAuthPoll()
			}
		})
	}()
}

func (s *desktop) ensureAuthPoll() {
	if s.authPolling || s.ctx == nil {
		return
	}
	s.authPolling = true
	go func() {
		exitedCleanly := false
		defer s.post(func() {
			s.authPolling = false
			if exitedCleanly && s.anyAuthRunning() {
				s.ensureAuthPoll()
			}
		})
		ticker := time.NewTicker(500 * time.Millisecond)
		defer ticker.Stop()
		pollFailures := 0
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
				var status app.AuthStatusResponse
				ctx, cancel := context.WithTimeout(s.ctx, 4*time.Second)
				err := s.client.Call(ctx, "runtime.auth.status", "", nil, &status)
				cancel()
				if err != nil {
					pollFailures++
					if pollFailures < 3 {
						ticker.Reset(time.Second)
						continue
					}
					s.post(func() {
						for rt, job := range s.authJobs {
							if job.State == app.AuthRunning && !s.authStartPending[rt] {
								delete(s.authJobs, rt)
							}
						}
						s.bumpSettings()
						s.bumpProbes()
						s.bumpMP()
						s.pushErrorToast(err.Error())
					})
					return
				}
				if pollFailures != 0 {
					pollFailures = 0
					ticker.Reset(500 * time.Millisecond)
				}
				running := false
				for _, j := range status.Jobs {
					if j.State == app.AuthRunning {
						running = true
						break
					}
				}
				s.post(func() {
					s.applyAuthStatus(status)
				})
				if !running {
					exitedCleanly = true
					return
				}
			}
		}
	}()
}

func (s *desktop) startRuntimeAuthLogin(rt string) {
	s.ensureSettingsInit()
	rt = strings.ToLower(strings.TrimSpace(rt))
	if !app.RuntimeSupportsNativeOAuth(rt) {
		return
	}
	if s.authJobs[rt].State == app.AuthRunning {
		return
	}
	s.authInputText[rt] = ""
	s.authJobs[rt] = app.AuthJob{
		Runtime:   rt,
		Action:    "login",
		State:     app.AuthRunning,
		Message:   fmt.Sprintf(s.tr("Waiting for %s OAuth login in browser…"), runtimeName(rt)),
		StartedAt: time.Now().UTC(),
	}
	s.bumpSettings()
	s.bumpProbes()
	s.bumpMP()
	if s.writes == nil {
		return
	}
	if s.authStartPending == nil {
		s.authStartPending = make(map[string]bool)
	}
	s.authStartPending[rt] = true
	var job app.AuthJob
	s.callQuiet("runtime.auth.login", app.AuthLoginParams{Runtime: rt}, &job, func(err error) {
		delete(s.authStartPending, rt)
		if err != nil {
			s.authJobs[rt] = app.AuthJob{
				Runtime: rt,
				Action:  "login",
				State:   app.AuthFailed,
				Message: err.Error(),
			}
			s.bumpSettings()
			s.bumpProbes()
			s.bumpMP()
			s.pushErrorToast(err.Error())
			return
		}
		if job.State != app.AuthRunning {
			jobs := maps.Clone(s.authJobs)
			if jobs == nil {
				jobs = make(map[string]app.AuthJob)
			}
			jobs[rt] = job
			s.applyAuthStatus(app.AuthStatusResponse{Jobs: jobs})
			return
		}
		s.authJobs[rt] = job
		s.bumpSettings()
		s.bumpProbes()
		s.bumpMP()
		s.ensureAuthPoll()
	})
}

func (s *desktop) startRuntimeAuthLogout(rt string) {
	s.ensureSettingsInit()
	rt = strings.ToLower(strings.TrimSpace(rt))
	if !app.RuntimeSupportsNativeLogout(rt) {
		return
	}
	if s.authJobs[rt].State == app.AuthRunning {
		return
	}
	s.authJobs[rt] = app.AuthJob{
		Runtime:   rt,
		Action:    "logout",
		State:     app.AuthRunning,
		Message:   fmt.Sprintf(s.tr("Signing out of %s…"), runtimeName(rt)),
		StartedAt: time.Now().UTC(),
	}
	s.bumpSettings()
	s.bumpProbes()
	s.bumpMP()
	if s.writes == nil {
		return
	}
	if s.authStartPending == nil {
		s.authStartPending = make(map[string]bool)
	}
	s.authStartPending[rt] = true
	var job app.AuthJob
	s.callQuiet("runtime.auth.logout", app.AuthLoginParams{Runtime: rt}, &job, func(err error) {
		delete(s.authStartPending, rt)
		if err != nil {
			s.authJobs[rt] = app.AuthJob{
				Runtime: rt,
				Action:  "logout",
				State:   app.AuthFailed,
				Message: err.Error(),
			}
			s.bumpSettings()
			s.bumpProbes()
			s.bumpMP()
			s.pushErrorToast(err.Error())
			return
		}
		if job.State != app.AuthRunning {
			jobs := maps.Clone(s.authJobs)
			if jobs == nil {
				jobs = make(map[string]app.AuthJob)
			}
			jobs[rt] = job
			s.applyAuthStatus(app.AuthStatusResponse{Jobs: jobs})
			return
		}
		s.authJobs[rt] = job
		s.bumpSettings()
		s.bumpProbes()
		s.bumpMP()
		s.ensureAuthPoll()
	})
}

func (s *desktop) cancelRuntimeAuth(rt string) {
	s.ensureSettingsInit()
	rt = strings.ToLower(strings.TrimSpace(rt))
	if s.writes == nil {
		j := s.authJobs[rt]
		j.State = app.AuthCancelled
		j.Message = s.tr("Sign-in cancelled.")
		s.authJobs[rt] = j
		s.bumpSettings()
		s.bumpProbes()
		s.bumpMP()
		s.pushInfoToast(fmt.Sprintf("%s %s", runtimeName(rt), s.tr("sign-in cancelled")))
		return
	}
	s.callQuiet("runtime.auth.cancel", app.AuthLoginParams{Runtime: rt}, nil, func(err error) {
		if err != nil {
			s.pushErrorToast(err.Error())
		}
		s.loadAuthStatus()
	})
}

func (s *desktop) sendRuntimeAuthInput(rt, text string) {
	s.ensureSettingsInit()
	rt = strings.ToLower(strings.TrimSpace(rt))
	text = strings.TrimSpace(text)
	if text == "" {
		return
	}
	s.authInputText[rt] = ""
	s.bumpSettings()
	s.bumpMP()
	if s.writes == nil {
		return
	}
	s.callQuiet("runtime.auth.input", app.AuthInputParams{Runtime: rt, Text: text}, nil, func(err error) {
		if err != nil {
			s.pushErrorToast(err.Error())
		}
	})
}

func (s *desktop) dismissRuntimeAuthJob(rt string) {
	if s.authJobs != nil && s.authJobs[rt].State != app.AuthRunning {
		delete(s.authJobs, rt)
		s.bumpSettings()
		s.bumpProbes()
		s.bumpMP()
	}
}

func (s *desktop) loadSettings() {
	if s.ctx == nil {
		return
	}
	go func() {
		var state app.SettingsState
		err := s.client.Call(s.ctx, "settings.get", "", nil, &state)
		s.post(func() {
			if err != nil {
				return
			}
			dirty := s.settingsLoaded && s.settingsDirty()
			mpDirty := s.settingsLoaded && s.modelProvidersDirty()
			s.runtimeSettings = state.Settings.Clone()
			s.applySavedProviderModels()
			if len(s.runtimeSettings.ModelProviders) > 0 {
				s.loadProviderQuotas(false)
			} else if len(s.providerQuotas) > 0 {
				s.providerQuotas = nil
			}
			s.mp.codexHostAuth = state.CodexAuth
			if state.DataDir != "" {
				s.settingsDataDir = state.DataDir
			}
			s.settingsLoaded = true
			if !dirty && !mpDirty {
				s.settingsDraft = s.runtimeSettings.Clone()
				s.syncDraftEnvText()
			} else {
				s.settingsDraft.TitleGenerator = s.runtimeSettings.TitleGenerator
				s.settingsDraft.CLITerminal = s.runtimeSettings.CLITerminal
				s.settingsDraft.Updater = s.runtimeSettings.Updater
				s.settingsDraft.Notifications = s.runtimeSettings.Notifications
				if !mpDirty {
					cloned := s.runtimeSettings.Clone()
					s.settingsDraft.ModelProviders = cloned.ModelProviders
					s.settingsDraft.BridgeCodexToPi = cloned.BridgeCodexToPi
					s.settingsDraft.AutoSyncLocalMagpie = cloned.AutoSyncLocalMagpie
				}
			}
			if !s.cliTerm.saving {
				cfg := domain.NormalizeCLITerminalConfig(s.runtimeSettings.CLITerminal)
				s.cliTerm.draft = cfg
				s.cliTerm.caps.Config = cfg
				s.invalidateCLIPreviewCache()
				s.bumpCLITerm()
			}
			s.bumpSettings()
			s.bumpMP()
			s.bumpUsage()
			s.maybeAutoCheckAppUpdates()
			s.maybeAutoCheckComputerUpdate()
		})
	}()
}

func (s *desktop) draftSettingsForSave() (domain.RuntimeSettings, error) {
	s.ensureSettingsInit()
	out := s.settingsDraft.Clone()
	for _, desc := range domain.RegisteredRuntimes() {
		rt := desc.ID
		cfg := out.ConfigFor(rt)
		vars, err := agent.ParseEnvLines(s.settingsEnvText[rt])
		if err != nil {
			return out, err
		}
		cfg.Env = vars
		out.Runtimes[rt] = cfg
	}
	return app.ValidateRuntimeSettings(out)
}

func (s *desktop) settingsDirty() bool {
	s.ensureSettingsInit()
	for _, desc := range domain.RegisteredRuntimes() {
		rt := desc.ID
		a := s.runtimeSettings.ConfigFor(rt)
		b := s.settingsDraft.ConfigFor(rt)
		if strings.TrimSpace(a.Executable) != strings.TrimSpace(b.Executable) ||
			domain.NormalizePermissionMode(a.Mode) != domain.NormalizePermissionMode(b.Mode) ||
			domain.NormalizeEffortLevel(a.Effort) != domain.NormalizeEffortLevel(b.Effort) ||
			domain.NormalizeServiceTier(a.ServiceTier) != domain.NormalizeServiceTier(b.ServiceTier) ||
			strings.TrimSpace(a.Model) != strings.TrimSpace(b.Model) ||
			!reflect.DeepEqual(a.Orchestrator, b.Orchestrator) ||
			strings.TrimSpace(a.ExtraArgs) != strings.TrimSpace(b.ExtraArgs) ||
			strings.TrimSpace(agent.FormatEnvLines(a.Env)) != strings.TrimSpace(s.settingsEnvText[rt]) {
			return true
		}
	}
	return false
}

func (s *desktop) saveRuntimeSettings() {
	if s.settingsSaving {
		return
	}
	clean, err := s.draftSettingsForSave()
	if err != nil {
		s.settingsErr = ""
		s.settingsSaved = false
		s.pushWarningToast(err.Error())
		return
	}
	s.settingsErr = ""
	s.settingsSaved = false
	if s.writes == nil {
		// Headless/demo mode: update locally
		s.runtimeSettings = clean.Clone()
		s.settingsDraft = clean.Clone()
		s.applySavedProviderModels()
		s.syncDraftEnvText()
		s.settingsSaved = true
		s.bumpSettings()
		s.bumpMP()
		s.pushSaveToast(s.tr("Saved and applied to daemon"))
		return
	}
	s.settingsSaving = true
	s.bumpSettings()
	var state app.SettingsState
	s.callQuiet("settings.save", clean, &state, func(err error) {
		s.settingsSaving = false
		if err != nil {
			s.settingsErr = ""
			s.bumpSettings()
			s.pushErrorToast(err.Error())
			return
		}
		s.runtimeSettings = state.Settings.Clone()
		s.settingsDraft = state.Settings.Clone()
		s.applySavedProviderModels()
		s.mp.codexHostAuth = state.CodexAuth
		s.syncDraftEnvText()
		s.settingsSaved = true
		s.settingsErr = ""
		s.bumpSettings()
		s.bumpMP()
		s.pushSaveToast(s.tr("Saved and applied to daemon"))
		s.probe()
	})
}

func (s *desktop) modelProvidersDirty() bool {
	s.ensureSettingsInit()
	if s.runtimeSettings.IsCodexPiBridgeEnabled() != s.settingsDraft.IsCodexPiBridgeEnabled() {
		return true
	}
	if s.runtimeSettings.IsAutoSyncLocalMagpieEnabled() != s.settingsDraft.IsAutoSyncLocalMagpieEnabled() {
		return true
	}
	return !reflect.DeepEqual(s.runtimeSettings.ModelProviders, s.settingsDraft.ModelProviders)
}

func (s *desktop) resetModelProvidersDraft() {
	s.ensureSettingsInit()
	cp := s.runtimeSettings.Clone()
	s.settingsDraft.ModelProviders = cp.ModelProviders
	s.settingsDraft.BridgeCodexToPi = cp.BridgeCodexToPi
	s.settingsDraft.AutoSyncLocalMagpie = cp.AutoSyncLocalMagpie
	s.mp.fetched = nil
	s.mp.fetchErr = ""
	s.bumpSettings()
	s.bumpMP()
	s.pushInfoToast(s.tr("Reverted unsaved model provider changes"))
}

func (s *desktop) saveModelProvidersDraft() {
	s.ensureSettingsInit()
	next := s.runtimeSettings.Clone()
	draft := s.settingsDraft.Clone()
	next.ModelProviders = draft.ModelProviders
	next.BridgeCodexToPi = draft.BridgeCodexToPi
	next.AutoSyncLocalMagpie = draft.AutoSyncLocalMagpie
	s.saveModelProviderSettings(next, true)
}

func (s *desktop) saveModelProviderSettings(next domain.RuntimeSettings, applyDraft bool) {
	if s.settingsSaving {
		return
	}
	clean, err := app.ValidateRuntimeSettings(next)
	if err != nil {
		s.pushWarningToast(err.Error())
		return
	}
	applySaved := func(saved domain.RuntimeSettings) {
		s.runtimeSettings = saved.Clone()
		if applyDraft {
			draft := saved.Clone()
			s.settingsDraft.ModelProviders = draft.ModelProviders
			s.settingsDraft.BridgeCodexToPi = draft.BridgeCodexToPi
			s.settingsDraft.AutoSyncLocalMagpie = draft.AutoSyncLocalMagpie
		}
		s.applySavedProviderModels()
		s.bumpSettings()
		s.bumpMP()
		s.pushSaveToast(s.tr("Model providers saved"))
	}
	if s.writes == nil {
		applySaved(clean)
		return
	}
	s.settingsSaving = true
	s.bumpSettings()
	s.bumpMP()
	var state app.SettingsState
	s.callQuiet("settings.save", clean, &state, func(err error) {
		s.settingsSaving = false
		if err != nil {
			s.bumpSettings()
			s.bumpMP()
			s.pushErrorToast(err.Error())
			return
		}
		s.mp.codexHostAuth = state.CodexAuth
		applySaved(state.Settings)
		s.hydrateModelCatalogNow()
		s.loadProviderQuotas(true)
	})
}

func (s *desktop) applySavedProviderModels() {
	changed := false
	for _, rt := range domain.CustomProviderRuntimeIDs() {
		info, known := s.probes[rt]
		info.Models = domain.MergeConfiguredModelCatalog(rt, info.Models, s.runtimeSettings.ModelProviders)
		if known || len(info.Models) > 0 {
			if s.probes == nil {
				s.probes = make(map[string]agent.Info)
			}
			s.probes[rt] = info
			changed = true
		}
	}
	if changed {
		s.bumpProbes()
	}
}

func (s *desktop) applyRuntimeProbe(rt string, info agent.Info) {
	if domain.IsCustomProviderEligibleRuntime(rt) && (s.settingsLoaded || len(s.runtimeSettings.ModelProviders) > 0) {
		info.Models = domain.MergeConfiguredModelCatalog(rt, info.Models, s.runtimeSettings.ModelProviders)
	}
	s.probes[rt] = info
	reset := &s.codexQuotaReset
	if rt == "codex" && reset.confirmed && !reset.busy && reset.request.MatchesAccount(info.Account) &&
		reset.quotaSynced(info.Quota) {
		*reset = codexQuotaResetView{}
		s.bumpCodexQuotaReset()
	}
	s.bumpProbes()
}

func (s *desktop) hydrateModelCatalogNow() {
	if !s.connected || s.closing.Load() || s.ctx == nil {
		return
	}
	go func() {
		var cached map[string]agent.Info
		if err := s.client.Call(s.ctx, "probe", "", app.ProbeParams{CachedOnly: true}, &cached); err == nil && len(cached) > 0 {
			s.post(func() {
				if s.probes == nil {
					s.probes = make(map[string]agent.Info, len(cached))
				}
				for k, v := range cached {
					s.applyRuntimeProbe(k, v)
				}
				s.invalidateComposerCommands()
			})
		}
	}()
	s.probeRuntimesWith(domain.CustomProviderRuntimeIDs(), false)
}

func (s *desktop) fetchRemoteProviderModels(prov domain.CustomModelProvider) {
	if s.mp.fetching {
		return
	}
	if !s.connected || s.ctx == nil {
		s.mp.fetchErr = s.tr("Daemon is not connected.")
		s.bumpMP()
		return
	}
	s.mp.fetching = true
	s.mp.fetchErr = ""
	s.mp.fetched = nil
	s.mp.fetchFilter = ""
	s.bumpMP()
	req := fetchProviderModelsParams(prov)
	go func() {
		var res app.FetchProviderModelsResult
		ctx, cancel := context.WithTimeout(s.ctx, 14*time.Second)
		err := s.client.Call(ctx, "providers.fetch_models", "", req, &res)
		cancel()
		s.post(func() {
			s.mp.fetching = false
			defer s.bumpMP()
			if s.mp.selectedID != prov.ID {
				return
			}
			idx := s.ensureSelectedModelProvider(s.settingsDraft.ModelProviders)
			if idx < 0 || !reflect.DeepEqual(req, fetchProviderModelsParams(s.settingsDraft.ModelProviders[idx])) {
				return
			}
			if err != nil {
				s.mp.fetchErr = err.Error()
				return
			}
			if res.Error != "" {
				s.mp.fetchErr = res.Error
				return
			}
			s.mp.fetched = res.Models
		})
	}()
}

func fetchProviderModelsParams(prov domain.CustomModelProvider) app.FetchProviderModelsParams {
	prov = prov.Clone()
	return app.FetchProviderModelsParams{
		ProviderID: prov.ID,
		API:        prov.API,
		BaseURL:    prov.BaseURL,
		AuthMode:   prov.AuthMode,
		APIKey:     prov.APIKey,
		Headers:    prov.Headers,
	}
}

func (s *desktop) testProviderConnectionRPC(prov domain.CustomModelProvider, forWizard bool) {
	if s.mp.testing {
		return
	}
	if !s.connected || s.ctx == nil {
		res := &app.TestProviderConnectionResult{OK: false, Error: s.tr("Daemon is not connected.")}
		if forWizard {
			s.mp.wizTestResult = res
		} else {
			s.mp.testResult = res
		}
		s.bumpMP()
		return
	}
	s.mp.testing = true
	if forWizard {
		s.mp.wizTestResult = nil
	} else {
		s.mp.testResult = nil
	}
	s.bumpMP()
	endpoint := fetchProviderModelsParams(prov)
	req := app.TestProviderConnectionParams{
		ProviderID: endpoint.ProviderID,
		API:        endpoint.API,
		BaseURL:    endpoint.BaseURL,
		AuthMode:   endpoint.AuthMode,
		APIKey:     endpoint.APIKey,
		Headers:    endpoint.Headers,
	}
	go func() {
		var res app.TestProviderConnectionResult
		ctx, cancel := context.WithTimeout(s.ctx, 14*time.Second)
		err := s.client.Call(ctx, "providers.test_connection", "", req, &res)
		cancel()
		s.post(func() {
			s.mp.testing = false
			defer s.bumpMP()
			var current domain.CustomModelProvider
			if forWizard {
				if !s.mp.wizardOpen {
					return
				}
				current = s.mp.wizDraft
			} else {
				idx := slices.IndexFunc(s.settingsDraft.ModelProviders, func(p domain.CustomModelProvider) bool {
					return p.ID == prov.ID && p.ID == s.mp.selectedID
				})
				if idx < 0 {
					return
				}
				current = s.settingsDraft.ModelProviders[idx]
			}
			if !reflect.DeepEqual(endpoint, fetchProviderModelsParams(current)) {
				return
			}
			if err != nil {
				res = app.TestProviderConnectionResult{OK: false, Error: err.Error()}
			}
			cp := res
			if forWizard {
				s.mp.wizTestResult = &cp
			} else {
				s.mp.testResult = &cp
			}
		})
	}()
}

func (s *desktop) fetchWizardModels(prov domain.CustomModelProvider) {
	if s.mp.wizFetching || !s.connected || s.ctx == nil {
		return
	}
	s.mp.wizFetching = true
	s.mp.wizFetchErr = ""
	s.mp.wizFetchID++
	s.bumpMP()
	id := s.mp.wizFetchID
	req := fetchProviderModelsParams(prov)
	go func() {
		var res app.FetchProviderModelsResult
		ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
		err := s.client.Call(ctx, "providers.fetch_models", "", req, &res)
		cancel()
		s.post(func() {
			if s.mp.wizFetchID != id {
				return
			}
			s.mp.wizFetching = false
			defer s.bumpMP()
			if !s.mp.wizardOpen || !reflect.DeepEqual(req, fetchProviderModelsParams(s.mp.wizDraft)) {
				return
			}
			if err != nil {
				s.mp.wizFetchErr = err.Error()
				return
			}
			if res.Error != "" {
				s.mp.wizFetchErr = res.Error
				return
			}
			s.mergeWizardFetchedModels(res.Models)
		})
	}()
}

func (s *desktop) detectLocalMagpieAsync() {
	if s.mp.magpieDetecting {
		return
	}
	if !s.connected || s.ctx == nil {
		return
	}
	s.mp.magpieDetecting = true
	s.bumpMP()
	go func() {
		var status app.MagpieStatus
		ctx, cancel := context.WithTimeout(s.ctx, 2500*time.Millisecond)
		err := s.client.Call(ctx, "providers.detect_magpie", "", nil, &status)
		cancel()
		s.post(func() {
			s.mp.magpieDetecting = false
			s.mp.magpieProbed = true
			if err != nil {
				status.BaseURL = s.defaultMagpieBaseURL()
				status.Error = err.Error()
			}
			s.mp.magpieStatus = &status
			s.bumpMP()
			if err == nil && status.Running && status.Error == "" && len(status.Models) > 0 && s.runtimeSettings.IsAutoSyncLocalMagpieEnabled() {
				s.loadSettings()
			}
		})
	}()
}

// syncMagpieProviderModels live-probes a configured Magpie provider via `/api/hello` +
// `/v1/models` and smart-merges discovered models into the draft while preserving user
// enable toggles and per-model agent overrides.
func (s *desktop) syncMagpieProviderModels(idx int) {
	if s.mp.magpieSyncing || idx < 0 || idx >= len(s.settingsDraft.ModelProviders) {
		return
	}
	if !s.connected || s.ctx == nil {
		s.mp.fetchErr = s.tr("Daemon is not connected.")
		s.bumpMP()
		return
	}
	prov := s.settingsDraft.ModelProviders[idx].Clone()
	provID := prov.ID
	s.mp.magpieSyncing = true
	s.mp.fetchErr = ""
	s.bumpMP()
	req := app.DetectMagpieParams{
		BaseURL: prov.BaseURL,
		APIKey:  prov.APIKey,
		Headers: prov.Headers,
	}
	go func() {
		var status app.MagpieStatus
		ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
		err := s.client.Call(ctx, "providers.detect_magpie", "", req, &status)
		cancel()
		s.post(func() {
			s.mp.magpieSyncing = false
			defer s.bumpMP()
			targetIdx := slices.IndexFunc(s.settingsDraft.ModelProviders, func(p domain.CustomModelProvider) bool { return p.ID == provID })
			if targetIdx < 0 || !reflect.DeepEqual(fetchProviderModelsParams(prov), fetchProviderModelsParams(s.settingsDraft.ModelProviders[targetIdx])) {
				return
			}
			if err != nil {
				status = app.MagpieStatus{BaseURL: prov.BaseURL, Error: err.Error()}
			}
			if s.mp.magpieProviderStatus == nil {
				s.mp.magpieProviderStatus = make(map[string]app.MagpieStatus)
			}
			s.mp.magpieProviderStatus[provID] = status
			if !status.Running || status.Error != "" {
				if s.mp.selectedID == provID {
					s.mp.fetchErr = status.Error
					if s.mp.fetchErr == "" {
						s.mp.fetchErr = s.tr("Magpie gateway is not reachable.")
					}
				}
				return
			}
			added, updated := s.mergeMagpieCatalogIntoProvider(targetIdx, status.Models)
			s.bumpSettings()
			if status.Version != "" {
				s.pushInfoToast(fmt.Sprintf(s.tr("Synced Magpie v%s · %d added, %d updated"), status.Version, added, updated))
			} else {
				s.pushInfoToast(fmt.Sprintf(s.tr("Synced Magpie · %d added, %d updated"), added, updated))
			}
		})
	}()
}

func (s *desktop) saveTitleGeneratorSettings(cfg domain.TitleGeneratorConfig) {
	if s.settingsSaving {
		return
	}
	s.ensureSettingsInit()
	cleanCfg := domain.NormalizeTitleGeneratorConfig(cfg)
	prevRuntime, prevDraft := s.runtimeSettings.TitleGenerator, s.settingsDraft.TitleGenerator
	s.runtimeSettings.TitleGenerator = cleanCfg
	s.settingsDraft.TitleGenerator = cleanCfg
	s.bumpSettings()
	toastMsg := "Title generator settings saved"
	if s.isZH() {
		toastMsg = "已保存标题生成设置"
	}
	if s.writes == nil {
		s.pushSaveToast(toastMsg)
		return
	}
	next := s.runtimeSettings.Clone()
	s.settingsSaving = true
	s.bumpSettings()
	var state app.SettingsState
	s.callQuiet("settings.save", next, &state, func(err error) {
		s.settingsSaving = false
		if err != nil {
			s.runtimeSettings.TitleGenerator = prevRuntime
			s.settingsDraft.TitleGenerator = prevDraft
			s.bumpSettings()
			s.pushErrorToast(err.Error())
			return
		}
		s.runtimeSettings.TitleGenerator = state.Settings.TitleGenerator
		s.settingsDraft.TitleGenerator = state.Settings.TitleGenerator
		s.bumpSettings()
		s.pushSaveToast(toastMsg)
	})
}

func (s *desktop) saveNotificationSettings(cfg domain.NotificationConfig) {
	if s.settingsSaving {
		return
	}
	s.ensureSettingsInit()
	cleanCfg := domain.NormalizeNotificationConfig(cfg)
	prevRuntime, prevDraft := s.runtimeSettings.Notifications, s.settingsDraft.Notifications
	s.runtimeSettings.Notifications = cleanCfg
	s.settingsDraft.Notifications = cleanCfg
	s.bumpSettings()
	s.bumpDesktopNotify()
	toastMsg := s.tr("Notification settings saved")
	if s.writes == nil {
		s.pushSaveToast(toastMsg)
		return
	}
	next := s.runtimeSettings.Clone()
	s.settingsSaving = true
	s.bumpSettings()
	var state app.SettingsState
	s.callQuiet("settings.save", next, &state, func(err error) {
		s.settingsSaving = false
		if err != nil {
			s.runtimeSettings.Notifications = prevRuntime
			s.settingsDraft.Notifications = prevDraft
			s.bumpSettings()
			s.bumpDesktopNotify()
			s.pushErrorToast(err.Error())
			return
		}
		s.runtimeSettings.Notifications = state.Settings.Notifications
		s.settingsDraft.Notifications = state.Settings.Notifications
		s.bumpSettings()
		s.bumpDesktopNotify()
		s.pushSaveToast(toastMsg)
	})
}

func (s *desktop) resetRuntimeDraft(rt string) {
	s.ensureSettingsInit()
	s.settingsDraft.Runtimes[rt] = domain.RuntimeConfig{Mode: domain.DefaultPermissionMode}
	s.settingsEnvText[rt] = ""
	s.settingsErr = ""
	s.settingsSaved = false
	s.bumpSettings()
	if s.isZH() {
		s.pushInfoToast(fmt.Sprintf("已重置 %s 草稿，点击「保存并应用」生效", runtimeName(rt)))
	} else {
		s.pushInfoToast(fmt.Sprintf("Reset %s draft — click Save & apply to confirm", runtimeName(rt)))
	}
}

func (s *desktop) pickExecutable(rt string) {
	title := s.tr("Select CLI executable")
	go func() {
		paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: s.win, Directory: false, Title: title})
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
			} else if len(paths) > 0 {
				s.ensureSettingsInit()
				cfg := s.settingsDraft.ConfigFor(rt)
				cfg.Executable = paths[0]
				s.settingsDraft.Runtimes[rt] = cfg
				s.settingsSaved = false
				s.settingsErr = ""
				s.bumpSettings()
			}
		})
	}()
}

func (s *desktop) isProbingRuntime(rt string) bool {
	if strings.HasPrefix(rt, "prov:") {
		return s.providerQuotasLoading
	}
	if s.probingRT != nil && s.probingRT[rt] {
		return true
	}
	return s.probing && len(s.probingRT) == 0
}

func (s *desktop) hydrateCachedQuota(rt string) {
	if !s.connected || s.closing.Load() || s.ctx == nil {
		return
	}
	rt = strings.ToLower(strings.TrimSpace(rt))
	go func() {
		var cached map[string]agent.Info
		if err := s.client.Call(s.ctx, "probe", "", app.ProbeParams{Runtime: rt, CachedOnly: true}, &cached); err == nil && len(cached) > 0 {
			s.post(func() {
				if s.probes == nil {
					s.probes = make(map[string]agent.Info, len(cached))
				}
				for k, v := range cached {
					s.applyRuntimeProbe(k, v)
				}
			})
		}
	}()
}

func (s *desktop) hydrateCachedQuotaForThread(threadID string) {
	if !s.connected || s.closing.Load() || s.ctx == nil {
		return
	}
	rt := ""
	for _, th := range s.snapshot.Threads {
		if th.ID == threadID {
			rt = strings.ToLower(strings.TrimSpace(th.Runtime))
			break
		}
	}
	if rt == "" {
		return
	}
	s.hydrateCachedQuota(rt)
}

func (s *desktop) probe() {
	s.probeWith(false)
}

func (s *desktop) probeForce() {
	s.probeWith(true)
}

// probeColdStart triggers a deduplicated cold-start probe + live quota sync
// once per app launch. If the daemon's WarmProbes is already running or just
// finished, the daemon shares or returns that result without duplicate CLI calls.
func (s *desktop) probeColdStart() {
	rts := domain.RegisteredRuntimes()
	ids := make([]string, 0, len(rts))
	for _, desc := range rts {
		ids = append(ids, desc.ID)
	}
	s.probeRuntimesOpts(ids, false, false, true)
}

// probeForceQuota runs a manual user-initiated refresh across all runtimes,
// including live quota checks (such as AGY's `/usage`, Codex's `account/rateLimits/read`,
// and Dim's `account.usage`).
func (s *desktop) probeForceQuota() {
	rts := domain.RegisteredRuntimes()
	ids := make([]string, 0, len(rts))
	for _, desc := range rts {
		ids = append(ids, desc.ID)
	}
	s.probeRuntimesOpts(ids, true, true, false)
	s.loadProviderQuotas(true)
}

// probeManualQuota runs a manual user-initiated quota refresh for specific runtimes.
func (s *desktop) probeManualQuota(runtimeIDs ...string) {
	s.probeRuntimesOpts(runtimeIDs, true, true, false)
}

func (s *desktop) refreshRuntimeStatusFromSettings(activeRT string) {
	if len(domain.RegisteredRuntimes()) == 0 && activeRT != "" {
		s.probeManualQuota(activeRT)
		return
	}
	s.probeForceQuota()
}

func (s *desktop) probeWith(force bool) {
	rts := domain.RegisteredRuntimes()
	ids := make([]string, 0, len(rts))
	for _, desc := range rts {
		ids = append(ids, desc.ID)
	}
	s.probeRuntimesOpts(ids, force, false, false)
}

func (s *desktop) probeRuntimesWith(runtimeIDs []string, force bool) {
	s.probeRuntimesOpts(runtimeIDs, force, false, false)
}

func (s *desktop) probeRuntimesOpts(runtimeIDs []string, force, manualQuota, coldStart bool) {
	s.probeRuntimesWithQueue(runtimeIDs, force, manualQuota, coldStart, force || manualQuota)
}

func (s *desktop) probeRuntimesWithQueue(runtimeIDs []string, force, manualQuota, coldStart, queueIfBusy bool) {
	if s.ctx == nil || len(runtimeIDs) == 0 {
		return
	}
	rts := domain.RegisteredRuntimes()
	if s.probes == nil {
		s.probes = make(map[string]agent.Info, len(rts))
	}
	if s.probingRT == nil {
		s.probingRT = make(map[string]bool, len(rts))
	}
	// If local UI cache wasn't populated yet, hydrate immediately from the daemon's cached catalog
	// (<1ms) while live per-runtime probes refresh silently in the background.
	if !force && !manualQuota && len(s.probes) == 0 {
		go func() {
			var cached map[string]agent.Info
			if err := s.client.Call(s.ctx, "probe", "", app.ProbeParams{CachedOnly: true}, &cached); err == nil && len(cached) > 0 {
				s.post(func() {
					if s.probes == nil {
						s.probes = make(map[string]agent.Info, len(rts))
					}
					for k, v := range cached {
						if cur, exists := s.probes[k]; !exists || len(cur.Models) == 0 {
							s.applyRuntimeProbe(k, v)
						}
					}
					s.invalidateComposerCommands()
				})
			}
		}()
	}
	type manualBatchState struct {
		remaining  int
		singleRT   string
		gotBuckets int
		firstErr   string
		firstNote  string
		hadFresh   bool
	}
	var batch *manualBatchState
	if manualQuota {
		batch = &manualBatchState{}
		if len(runtimeIDs) == 1 {
			batch.singleRT = runtimeIDs[0]
		}
	}
	launched := false
	for _, rt := range runtimeIDs {
		rt := rt
		if rt == "" {
			continue
		}
		if s.probingRT[rt] {
			if queueIfBusy {
				if s.pendingProbeRT == nil {
					s.pendingProbeRT = make(map[string]pendingRuntimeProbe)
				}
				cur := s.pendingProbeRT[rt]
				cur.force = cur.force || force
				cur.manualQuota = cur.manualQuota || manualQuota
				if !cur.force && !cur.manualQuota {
					cur.coldStart = cur.coldStart || coldStart
				} else {
					cur.coldStart = false
				}
				s.pendingProbeRT[rt] = cur
			}
			continue
		}
		s.probingRT[rt] = true
		gen := s.probeGenRT[rt]
		launched = true
		if batch != nil {
			batch.remaining++
		}
		go func() {
			var data map[string]agent.Info
			err := s.client.Call(s.ctx, "probe", "", app.ProbeParams{Runtime: rt, Force: force, ManualQuota: manualQuota, ColdStart: coldStart}, &data)
			s.post(func() {
				delete(s.probingRT, rt)
				stale := s.probeGenRT != nil && s.probeGenRT[rt] != gen
				if err == nil && !stale {
					if s.probes == nil {
						s.probes = make(map[string]agent.Info, len(rts))
					}
					for k, v := range data {
						s.applyRuntimeProbe(k, v)
					}
					s.invalidateComposerCommands()
					// If composer is open and waiting on real models (or holding a stale non-existent LastModel),
					// hydrate it with the provider's real default model.
					if info, ok := data[rt]; ok && len(info.Models) > 0 {
						if s.composingNew && s.newRuntime == rt {
							staleLast := s.newModel != "" && s.newModel == s.prefs.LastModel && !s.hasLiveModel(rt, s.newModel)
							if s.newModel == "" || staleLast {
								if cfgModel := strings.TrimSpace(s.runtimeSettings.ConfigFor(rt).Model); cfgModel != "" {
									s.newModel = cfgModel
									s.rxInit().newModel.Set(cfgModel)
								} else if def, ok := s.defaultModelFor(rt); ok {
									s.newModel = def.ID
									s.rxInit().newModel.Set(def.ID)
								}
							}
						}
					}
				}
				if pending, ok := s.pendingProbeRT[rt]; ok {
					delete(s.pendingProbeRT, rt)
					s.probeRuntimesWithQueue([]string{rt}, pending.force, pending.manualQuota, pending.coldStart, true)
				}
				s.probing = len(s.probingRT) > 0
				s.bumpProbes()
				s.bumpUsage()
				s.bumpSettings()
				if batch != nil {
					if !stale {
						batch.hadFresh = true
						if err != nil {
							if batch.firstErr == "" {
								batch.firstErr = err.Error()
							}
						} else if info, ok := data[rt]; ok {
							if info.Quota != nil && len(info.Quota.Buckets) > 0 {
								batch.gotBuckets++
							} else if info.Quota != nil && strings.TrimSpace(info.Quota.Note) != "" && batch.firstNote == "" {
								batch.firstNote = s.tr(info.Quota.Note)
							}
						}
					}
					batch.remaining--
					if batch.remaining <= 0 && batch.hadFresh {
						switch {
						case batch.gotBuckets > 0:
							if batch.singleRT != "" {
								if s.isZH() {
									s.pushSaveToast(fmt.Sprintf("%s 配额已更新", runtimeName(batch.singleRT)))
								} else {
									s.pushSaveToast(fmt.Sprintf("%s quota updated", runtimeName(batch.singleRT)))
								}
							} else if s.isZH() {
								s.pushSaveToast("配额信息已刷新")
							} else {
								s.pushSaveToast("Quota refreshed")
							}
						case batch.firstErr != "":
							s.pushErrorToast(batch.firstErr)
						case batch.firstNote != "":
							s.pushWarningToast(batch.firstNote)
						default:
							if s.isZH() {
								s.pushInfoToast("已完成状态检测，暂未返回实时配额")
							} else {
								s.pushInfoToast("Status refreshed — no live quota buckets reported")
							}
						}
					}
				}
			})
		}()
	}
	if launched {
		s.probing = true
		s.bumpProbes()
		s.bumpUsage()
		s.bumpSettings()
	}
}
