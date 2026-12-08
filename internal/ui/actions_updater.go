package ui

import (
	"context"
	"errors"
	"fmt"
	"os"
	"runtime"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/updater"
)

type appUpdaterUIState struct {
	state            domain.AppUpdateState
	loaded           bool
	checking         bool
	startingDownload bool
	polling          bool
	restarting       bool
	unsupported      bool
	autoChecked      bool
	notifiedTag      string
	err              string
}

type headerUpdatePillState struct {
	visible  bool
	label    string
	tooltip  string
	iconKind string // "update", "restart", "open"
	ready    bool
	busy     bool
}

func defaultAppUpdateState() domain.AppUpdateState {
	return domain.AppUpdateState{
		Check: domain.AppUpdateCheckInfo{
			Status:         "idle",
			CurrentVersion: buildinfo.Version(),
			Channel:        buildinfo.Channel(),
			Platform:       runtime.GOOS + "/" + runtime.GOARCH,
			Repo:           buildinfo.GitHubRepo(),
			ReleasesURL:    buildinfo.ReleasesURL(),
		},
		Job: domain.AppUpdateJob{
			Status: "idle",
		},
	}
}

func (s *desktop) updaterState() domain.AppUpdateState {
	if s.updater.loaded || s.updater.state.Check.Status != "" {
		st := s.updater.state
		if st.Check.CurrentVersion == "" {
			st.Check.CurrentVersion = buildinfo.Version()
		}
		if st.Check.Channel == "" {
			st.Check.Channel = buildinfo.Channel()
		}
		if st.Check.Platform == "" {
			st.Check.Platform = runtime.GOOS + "/" + runtime.GOARCH
		}
		if st.Check.Repo == "" {
			st.Check.Repo = buildinfo.GitHubRepo()
		}
		if st.Check.ReleasesURL == "" {
			st.Check.ReleasesURL = buildinfo.ReleasesURL()
		}
		if st.Check.Status == "" {
			st.Check.Status = "idle"
		}
		if st.Job.Status == "" {
			st.Job.Status = "idle"
		}
		return st
	}
	return defaultAppUpdateState()
}

func (s *desktop) isUpdaterJobActive(st domain.AppUpdateState) bool {
	switch st.Job.Status {
	case "downloading", "verifying", "installing":
		return true
	default:
		return false
	}
}

func (s *desktop) updaterNavBadge() string {
	_ = s.rxInit().updaterRev.Get()
	_ = s.rxInit().language.Get()
	st := s.updaterState()
	switch st.Job.Status {
	case "ready_to_restart":
		return s.tr("Restart")
	case "downloading":
		if st.Job.Progress > 0 {
			return fmt.Sprintf("%d%%", int(st.Job.Progress*100))
		}
		return "…"
	case "verifying", "installing":
		return "…"
	}
	if st.Check.UpdateAvailable && st.Check.Latest != nil && st.Check.Latest.Version != "" {
		return "v" + st.Check.Latest.Version
	}
	return ""
}

func (s *desktop) headerUpdatePillInfo() headerUpdatePillState {
	_ = s.rxInit().updaterRev.Get()
	_ = s.rxInit().language.Get()
	st := s.updaterState()
	ver := st.Job.TargetVersion
	if ver == "" && st.Check.Latest != nil {
		ver = st.Check.Latest.Version
	}
	switch st.Job.Status {
	case "ready_to_restart":
		tip := s.tr("Update ready. Restart Kephal to apply.")
		if ver != "" {
			tip = fmt.Sprintf(s.tr("v%s is ready — click to restart and apply"), ver)
		}
		return headerUpdatePillState{
			visible:  true,
			label:    s.tr("Restart to update"),
			tooltip:  tip,
			iconKind: "restart",
			ready:    true,
		}
	case "downloaded":
		tip := s.tr("Update package downloaded. Open it to finish installing.")
		if ver != "" {
			tip = fmt.Sprintf(s.tr("v%s package downloaded — click to open installer"), ver)
		}
		return headerUpdatePillState{
			visible:  true,
			label:    s.tr("Open installer"),
			tooltip:  tip,
			iconKind: "open",
			ready:    true,
		}
	case "downloading":
		lbl := s.tr("Updating…")
		if st.Job.Progress > 0 {
			lbl = fmt.Sprintf(s.tr("Updating %d%%"), int(st.Job.Progress*100))
		}
		tip := s.tr("Open About")
		if ver != "" {
			tip = fmt.Sprintf(s.tr("Updating to v%s — click for details"), ver)
		}
		return headerUpdatePillState{
			visible:  true,
			label:    lbl,
			tooltip:  tip,
			iconKind: "update",
			busy:     true,
		}
	case "verifying", "installing":
		tip := s.tr("Open About")
		if ver != "" {
			tip = fmt.Sprintf(s.tr("Updating to v%s — click for details"), ver)
		}
		return headerUpdatePillState{
			visible:  true,
			label:    s.tr("Installing…"),
			tooltip:  tip,
			iconKind: "update",
			busy:     true,
		}
	}
	if s.updater.startingDownload {
		tip := s.tr("Open About")
		if ver != "" {
			tip = fmt.Sprintf(s.tr("Updating to v%s — click for details"), ver)
		}
		return headerUpdatePillState{
			visible:  true,
			label:    s.tr("Updating…"),
			tooltip:  tip,
			iconKind: "update",
			busy:     true,
		}
	}
	if st.Check.UpdateAvailable && st.Check.Latest != nil && st.Check.Latest.Version != "" {
		tip := s.tr("Open About")
		if !s.updater.unsupported && st.Check.Latest.Asset != nil {
			tip = fmt.Sprintf(s.tr("Click to download and install v%s"), st.Check.Latest.Version)
		} else if st.Check.Latest.HTMLURL != "" {
			tip = fmt.Sprintf(s.tr("Open GitHub Releases for v%s"), st.Check.Latest.Version)
		}
		return headerUpdatePillState{
			visible:  true,
			label:    fmt.Sprintf(s.tr("Update v%s"), st.Check.Latest.Version),
			tooltip:  tip,
			iconKind: "update",
		}
	}
	return headerUpdatePillState{}
}

// triggerQuickAppUpdate executes the one-click upgrade action for the home topbar pill:
// downloads and installs directly when a release asset is available, restarts when ready,
// opens the downloaded installer if manual install is needed, or opens About while busy.
func (s *desktop) triggerQuickAppUpdate() {
	st := s.updaterState()
	switch st.Job.Status {
	case "ready_to_restart":
		s.restartToApplyAppUpdate()
		return
	case "downloaded":
		s.openDownloadedAppUpdate(false)
		return
	case "downloading", "verifying", "installing":
		s.openSettings(settingsTabUpdates, "")
		s.syncAfterOpenSettings()
		return
	}
	if s.updater.startingDownload {
		s.openSettings(settingsTabUpdates, "")
		s.syncAfterOpenSettings()
		return
	}
	if !s.updater.unsupported && st.Check.UpdateAvailable && st.Check.Latest != nil && st.Check.Latest.Asset != nil {
		if s.connected && s.ctx != nil && s.writes != nil {
			s.startAppUpdateDownload()
			return
		}
		s.openSettings(settingsTabUpdates, "")
		s.syncAfterOpenSettings()
		return
	}
	if st.Check.Latest != nil && st.Check.Latest.HTMLURL != "" {
		openExternalURL(st.Check.Latest.HTMLURL)
		return
	}
	s.openSettings(settingsTabUpdates, "")
	s.syncAfterOpenSettings()
}

func (s *desktop) loadUpdaterStatus() {
	if !s.connected || s.ctx == nil || s.writes == nil {
		return
	}
	go func() {
		var st domain.AppUpdateState
		ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
		err := s.client.Call(ctx, "updater.status", "", nil, &st)
		cancel()
		s.post(func() {
			if err != nil {
				var rpcErr *ipc.Error
				if errors.As(err, &rpcErr) && rpcErr.Code == "invalid" && strings.Contains(rpcErr.Message, `unknown method "updater.status"`) {
					s.updater.unsupported = true
					s.bumpUpdater()
				}
				return
			}
			s.updater.unsupported = false
			s.updater.loaded = true
			s.updater.state = st
			s.bumpUpdater()
			if s.isUpdaterJobActive(st) {
				s.ensureUpdaterPoll()
			}
		})
	}()
}

func (s *desktop) maybeAutoCheckAppUpdates() {
	if s.updater.autoChecked || !s.connected || s.ctx == nil || s.writes == nil {
		return
	}
	s.updater.autoChecked = true
	if !s.runtimeSettings.Updater.IsAutoCheckEnabled() {
		s.loadUpdaterStatus()
		return
	}
	s.checkAppUpdates(false, true)
}

func (s *desktop) checkAppUpdates(force, silent bool) {
	if s.updater.checking {
		return
	}
	if !s.connected || s.ctx == nil || s.writes == nil {
		if !silent {
			s.pushWarningToast(s.tr("Daemon is not connected"))
		}
		return
	}
	s.updater.checking = true
	s.updater.err = ""
	s.bumpUpdater()
	incPre := s.runtimeSettings.Updater.IncludePrerelease || buildinfo.IsDev()
	go func() {
		var st domain.AppUpdateState
		ctx, cancel := context.WithTimeout(s.ctx, 20*time.Second)
		err := s.client.Call(ctx, "updater.check", "", app.UpdaterCheckParams{
			Force:             force,
			IncludePrerelease: &incPre,
		}, &st)
		cancel()
		s.post(func() {
			s.updater.checking = false
			if err != nil {
				var rpcErr *ipc.Error
				if errors.As(err, &rpcErr) && rpcErr.Code == "invalid" && strings.Contains(rpcErr.Message, `unknown method "updater.check"`) {
					s.updater.unsupported = true
				} else {
					s.updater.err = err.Error()
				}
				s.bumpUpdater()
				if !silent {
					if s.updater.unsupported {
						s.pushWarningToast(s.tr("Restart the daemon to enable the built-in updater."))
					} else {
						s.pushErrorToast(err.Error())
					}
				}
				return
			}
			s.updater.unsupported = false
			s.updater.loaded = true
			s.updater.state = st
			s.updater.err = ""
			s.bumpUpdater()
			if s.isUpdaterJobActive(st) {
				s.ensureUpdaterPoll()
			}

			if st.Check.Error != "" {
				if !silent {
					s.pushErrorToast(st.Check.Error)
				}
				return
			}
			if st.Check.UpdateAvailable && st.Check.Latest != nil {
				tag := st.Check.Latest.TagName
				if !silent || tag != s.updater.notifiedTag {
					s.updater.notifiedTag = tag
					s.pushInfoToast(fmt.Sprintf(s.tr("Kephal v%s is available"), st.Check.Latest.Version))
				}
				return
			}
			if !silent {
				if st.Check.Status == "no_releases" {
					s.pushInfoToast(s.tr("No GitHub releases published yet"))
				} else {
					s.pushSaveToast(s.tr("Kephal is up to date"))
				}
			}
		})
	}()
}

func (s *desktop) startAppUpdateDownload() {
	if !s.connected || s.ctx == nil || s.writes == nil {
		return
	}
	st := s.updaterState()
	if s.updater.startingDownload || s.isUpdaterJobActive(st) {
		return
	}
	targetVer := ""
	if st.Check.Latest != nil {
		targetVer = st.Check.Latest.Version
	}
	s.updater.startingDownload = true
	s.updater.err = ""
	s.bumpUpdater()
	s.pushInfoToast(s.tr("Downloading update…"))
	rootCtx := s.ctx
	client := s.client
	go func() {
		var next domain.AppUpdateState
		ctx, cancel := context.WithTimeout(rootCtx, 15*time.Second)
		err := client.Call(ctx, "updater.download", "", app.UpdaterDownloadParams{Version: targetVer}, &next)
		cancel()
		s.post(func() {
			s.updater.startingDownload = false
			if err != nil {
				s.updater.err = err.Error()
				s.bumpUpdater()
				s.pushErrorToast(err.Error())
				return
			}
			s.updater.loaded = true
			s.updater.state = next
			s.bumpUpdater()
			if s.isUpdaterJobActive(next) {
				s.ensureUpdaterPoll()
			}
		})
	}()
}

func (s *desktop) cancelAppUpdateDownload() {
	if !s.connected || s.ctx == nil || s.writes == nil {
		return
	}
	go func() {
		var next domain.AppUpdateState
		ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
		err := s.client.Call(ctx, "updater.cancel", "", nil, &next)
		cancel()
		s.post(func() {
			if err == nil {
				s.updater.loaded = true
				s.updater.state = next
				s.bumpUpdater()
			}
		})
	}()
}

func (s *desktop) ensureUpdaterPoll() {
	if s.updater.polling || s.ctx == nil {
		return
	}
	s.updater.polling = true
	rootCtx := s.ctx
	client := s.client
	go func() {
		ticker := time.NewTicker(250 * time.Millisecond)
		defer ticker.Stop()
		failures := 0
		for {
			select {
			case <-rootCtx.Done():
				return
			case <-ticker.C:
				var st domain.AppUpdateState
				ctx, cancel := context.WithTimeout(rootCtx, 4*time.Second)
				err := client.Call(ctx, "updater.status", "", nil, &st)
				cancel()
				if err != nil {
					failures++
					if failures >= 5 {
						s.post(func() {
							s.updater.polling = false
							s.bumpUpdater()
						})
						return
					}
					continue
				}
				failures = 0
				stillActive := s.isUpdaterJobActive(st)
				s.post(func() {
					prevStatus := s.updater.state.Job.Status
					s.updater.loaded = true
					s.updater.state = st
					if !stillActive {
						s.updater.polling = false
					}
					s.bumpUpdater()
					if !stillActive && prevStatus != st.Job.Status {
						switch st.Job.Status {
						case "ready_to_restart":
							s.pushSaveToast(s.tr("Update ready. Restart Kephal to apply."))
						case "downloaded":
							s.pushInfoToast(s.tr("Update package downloaded. Open it to finish installing."))
						case "failed":
							if st.Job.Error != "" {
								s.pushErrorToast(st.Job.Error)
							}
						}
					}
				})
				if !stillActive {
					return
				}
			}
		}
	}()
}

func (s *desktop) openDownloadedAppUpdate(reveal bool) {
	st := s.updaterState()
	if strings.TrimSpace(st.Job.DownloadedPath) == "" {
		return
	}
	if s.connected && s.ctx != nil && s.writes != nil {
		go func() {
			var ok bool
			ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
			err := s.client.Call(ctx, "updater.open_downloaded", "", app.UpdaterOpenParams{Reveal: reveal}, &ok)
			cancel()
			if err != nil {
				s.post(func() { s.pushErrorToast(err.Error()) })
			}
		}()
		return
	}
	if err := updater.OpenDownloadedPath(st.Job.DownloadedPath, reveal); err != nil {
		s.pushErrorToast(err.Error())
	}
}

func (s *desktop) restartToApplyAppUpdate() {
	if s.updater.restarting {
		return
	}
	st := s.updaterState()
	if !st.Job.CanRestart {
		s.openDownloadedAppUpdate(false)
		return
	}
	s.updater.restarting = true
	s.bumpUpdater()
	s.flushDraft(s.selected)
	if err := updater.LaunchRelaunchHelper(st.Job.DownloadedPath, st.Job.InstalledPath, os.Getpid()); err != nil {
		s.updater.restarting = false
		s.bumpUpdater()
		s.pushErrorToast(err.Error())
		return
	}
	s.closing.Store(true)
	if s.win != nil {
		s.win.Close()
	}
}

func (s *desktop) saveUpdaterSettings(cfg domain.UpdaterConfig) {
	if s.settingsSaving {
		return
	}
	s.ensureSettingsInit()
	cleanCfg := domain.NormalizeUpdaterConfig(cfg)
	prevRuntime, prevDraft := s.runtimeSettings.Updater, s.settingsDraft.Updater
	preChanged := prevRuntime.IncludePrerelease != cleanCfg.IncludePrerelease
	s.runtimeSettings.Updater = cleanCfg
	s.settingsDraft.Updater = cleanCfg
	s.bumpSettings()
	s.bumpUpdater()
	toastMsg := s.tr("Update preferences saved")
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
			s.runtimeSettings.Updater = prevRuntime
			s.settingsDraft.Updater = prevDraft
			s.bumpSettings()
			s.bumpUpdater()
			s.pushErrorToast(err.Error())
			return
		}
		s.runtimeSettings.Updater = state.Settings.Updater
		s.settingsDraft.Updater = state.Settings.Updater
		s.bumpSettings()
		s.bumpUpdater()
		s.pushSaveToast(toastMsg)
		if preChanged && s.connected {
			s.checkAppUpdates(true, true)
		}
	})
}
