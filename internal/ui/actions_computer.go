package ui

import (
	"context"
	"fmt"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"
)

type computerUIState struct {
	loaded                 bool
	loading                bool
	toggling               bool
	checkingUpdate         bool
	autoChecked            bool
	notifiedVersion        string
	waitingForPermissions  bool
	autoEnableAfterInstall bool
	permPolling            bool
	installPolling         bool
	detailsExpanded        bool
	state                  domain.ComputerState
	err                    string
	info                   string
}

func (s *desktop) computerEffectiveConfig() domain.ComputerUseConfig {
	if s.computer.loaded {
		return domain.NormalizeComputerUseConfig(s.computer.state.Config)
	}
	return domain.NormalizeComputerUseConfig(s.runtimeSettings.ComputerUse)
}

func (s *desktop) computerNavBadge() string {
	if s.computer.state.Update.UpdateAvailable && s.computer.state.Update.LatestVersion != "" {
		return "v" + strings.TrimPrefix(s.computer.state.Update.LatestVersion, "v")
	}
	if s.computerEffectiveConfig().Enabled {
		if s.isZH() {
			return "已开启"
		}
		return "ON"
	}
	return ""
}

func (s *desktop) loadComputerStatus(freshProbe bool) {
	if !s.connected || s.ctx == nil || s.computer.loading {
		return
	}
	s.computer.loading = true
	s.bumpComputer()
	go func() {
		var st domain.ComputerState
		timeout := 12 * time.Second
		if freshProbe {
			timeout = 18 * time.Second
		}
		ctx, cancel := context.WithTimeout(s.ctx, timeout)
		err := s.client.Call(ctx, "computer.status", "", app.ComputerStatusParams{
			FreshPermissionProbe: freshProbe,
		}, &st)
		cancel()
		s.post(func() {
			s.computer.loading = false
			if err != nil {
				s.bumpComputer()
				s.pushErrorToast(err.Error())
				return
			}
			s.computer.loaded = true
			s.computer.state = st
			s.runtimeSettings.ComputerUse = st.Config
			s.settingsDraft.ComputerUse = st.Config
			s.bumpComputer()
			s.bumpSettings()
			if st.Install.Status == "running" {
				s.ensureComputerInstallPoll()
			} else {
				s.maybeAutoCheckComputerUpdate()
			}
			if freshProbe {
				if st.Status.PermissionState.Required && st.Status.PermissionState.Status != domain.PermGranted {
					if s.isZH() {
						s.pushWarningToast("已重新检测权限，仍有 macOS 权限未授予")
					} else {
						s.pushWarningToast("Permissions rechecked — macOS permissions still pending.")
					}
				} else {
					if s.isZH() {
						s.pushSaveToast("已刷新桌面自动化状态与权限")
					} else {
						s.pushSaveToast("Desktop automation status & permissions refreshed.")
					}
				}
			}
		})
	}()
}

func (s *desktop) toggleComputerUse(want bool) {
	if !s.connected || s.ctx == nil || s.computer.toggling {
		return
	}
	s.computer.err = ""
	s.computer.info = ""

	if !want {
		s.computer.waitingForPermissions = false
		s.computer.autoEnableAfterInstall = false
		s.bumpComputer()
		s.setComputerEnabled(false)
		return
	}

	// Turning ON: if cua-driver isn't installed yet, start install and auto-enable on completion.
	if s.computer.loaded && !s.computer.state.Status.Installed {
		s.computer.autoEnableAfterInstall = true
		s.bumpComputer()
		s.startComputerInstall()
		return
	}

	// Probe fresh status + permissions before enabling so macOS TCC is verified accurately.
	s.computer.toggling = true
	s.bumpComputer()
	go func() {
		var st domain.ComputerState
		ctx, cancel := context.WithTimeout(s.ctx, 18*time.Second)
		err := s.client.Call(ctx, "computer.status", "", app.ComputerStatusParams{
			FreshPermissionProbe: true,
		}, &st)
		cancel()
		s.post(func() {
			s.computer.toggling = false
			if err != nil {
				s.bumpComputer()
				s.pushErrorToast(err.Error())
				return
			}
			s.computer.loaded = true
			s.computer.state = st
			if !st.Status.Installed {
				s.computer.autoEnableAfterInstall = true
				s.bumpComputer()
				s.startComputerInstall()
				return
			}
			if st.Status.PermissionState.Required && st.Status.PermissionState.Status != domain.PermGranted {
				s.computer.waitingForPermissions = true
				s.bumpComputer()
				s.pushInfoToast(s.tr("Grant macOS permissions to CuaDriver below — Computer Automation will enable automatically once ready."))
				s.startComputerPermissionPoll()
				return
			}
			s.computer.waitingForPermissions = false
			s.bumpComputer()
			s.setComputerEnabled(true)
		})
	}()
}

func (s *desktop) setComputerEnabled(enabled bool) {
	if !s.connected || s.ctx == nil {
		return
	}
	s.computer.toggling = true
	s.bumpComputer()
	go func() {
		var st domain.ComputerState
		ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
		err := s.client.Call(ctx, "computer.set_enabled", "", app.ComputerSetEnabledParams{
			Enabled: enabled,
		}, &st)
		cancel()
		s.post(func() {
			s.computer.toggling = false
			if err != nil {
				s.bumpComputer()
				s.pushErrorToast(err.Error())
				return
			}
			s.computer.loaded = true
			s.computer.state = st
			s.runtimeSettings.ComputerUse = st.Config
			s.settingsDraft.ComputerUse = st.Config
			if enabled {
				s.computer.waitingForPermissions = false
				s.pushSaveToast(s.tr("Desktop automation enabled for connected agents."))
			} else {
				s.pushSaveToast(s.tr("Computer Automation disabled."))
			}
			s.bumpComputer()
			s.bumpSettings()
		})
	}()
}

func (s *desktop) maybeAutoCheckComputerUpdate() {
	if s.computer.autoChecked || !s.connected || s.ctx == nil || s.writes == nil {
		return
	}
	cfg := s.computerEffectiveConfig()
	if !cfg.IsAutoCheckEnabled() {
		return
	}
	if !s.computer.loaded {
		if cfg.Enabled {
			s.loadComputerStatus(false)
		}
		return
	}
	if !s.computer.state.Status.Installed || s.computer.state.Install.Status == "running" {
		return
	}
	s.computer.autoChecked = true
	s.checkComputerUpdate(false, true)
}

func (s *desktop) setComputerAutoCheck(enabled bool) {
	s.ensureSettingsInit()
	prevRuntime := s.runtimeSettings.ComputerUse
	prevDraft := s.settingsDraft.ComputerUse
	prevStateCfg := s.computer.state.Config

	nextCfg := s.computerEffectiveConfig()
	nextCfg.DisableAutoCheck = !enabled
	nextCfg = domain.NormalizeComputerUseConfig(nextCfg)

	s.runtimeSettings.ComputerUse = nextCfg
	s.settingsDraft.ComputerUse = nextCfg
	s.computer.state.Config = nextCfg
	s.bumpComputer()
	s.bumpSettings()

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
			s.runtimeSettings.ComputerUse = prevRuntime
			s.settingsDraft.ComputerUse = prevDraft
			s.computer.state.Config = prevStateCfg
			s.bumpComputer()
			s.bumpSettings()
			s.pushErrorToast(err.Error())
			return
		}
		s.runtimeSettings.ComputerUse = state.Settings.ComputerUse
		s.settingsDraft.ComputerUse = state.Settings.ComputerUse
		s.computer.state.Config = state.Settings.ComputerUse
		s.bumpComputer()
		s.bumpSettings()
		s.pushSaveToast(toastMsg)
		if enabled && s.connected {
			s.computer.autoChecked = false
			s.maybeAutoCheckComputerUpdate()
		}
	})
}

func (s *desktop) checkComputerUpdate(force, silent bool) {
	if !s.connected || s.ctx == nil || s.computer.checkingUpdate {
		return
	}
	s.computer.checkingUpdate = true
	s.computer.err = ""
	s.bumpComputer()
	go func() {
		var upd domain.ComputerUpdateInfo
		ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
		err := s.client.Call(ctx, "computer.check_update", "", app.ComputerCheckUpdateParams{Force: force}, &upd)
		cancel()
		s.post(func() {
			s.computer.checkingUpdate = false
			if err != nil {
				s.bumpComputer()
				if !silent {
					s.pushErrorToast(err.Error())
				}
				return
			}
			s.computer.state.Update = upd
			s.bumpComputer()
			if upd.Error != "" {
				if !silent {
					s.pushErrorToast(upd.Error)
				}
				return
			}
			if upd.UpdateAvailable {
				ver := strings.TrimPrefix(strings.TrimSpace(upd.LatestVersion), "v")
				if !silent || ver == "" || ver != s.computer.notifiedVersion {
					if ver != "" {
						s.computer.notifiedVersion = ver
						s.pushInfoToast(fmt.Sprintf(s.tr("Desktop driver v%s is available."), ver))
					} else {
						s.pushInfoToast(s.tr("A newer version of cua-driver is available."))
					}
				}
				return
			}
			if !silent {
				s.pushSaveToast(s.tr("cua-driver is up to date."))
			}
		})
	}()
}

func (s *desktop) startComputerInstall() {
	if !s.connected || s.ctx == nil {
		return
	}
	s.computer.err = ""
	s.bumpComputer()
	s.pushInfoToast(s.tr("Installing cua-driver…"))
	go func() {
		var job domain.ComputerInstallJob
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		err := s.client.Call(ctx, "computer.install", "", nil, &job)
		cancel()
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				s.computer.autoEnableAfterInstall = false
				s.bumpComputer()
				return
			}
			s.computer.state.Install = job
			s.bumpComputer()
			s.ensureComputerInstallPoll()
		})
	}()
}

func (s *desktop) startComputerUpdate(targetVersion string) {
	if !s.connected || s.ctx == nil {
		return
	}
	s.computer.err = ""
	s.bumpComputer()
	s.pushInfoToast(s.tr("Updating cua-driver…"))
	go func() {
		var job domain.ComputerInstallJob
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		err := s.client.Call(ctx, "computer.update", "", app.ComputerUpdateParams{TargetVersion: targetVersion}, &job)
		cancel()
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.computer.state.Install = job
			s.bumpComputer()
			s.ensureComputerInstallPoll()
		})
	}()
}

func (s *desktop) cancelComputerInstall() {
	if !s.connected || s.ctx == nil {
		return
	}
	s.computer.autoEnableAfterInstall = false
	s.bumpComputer()
	go func() {
		var job domain.ComputerInstallJob
		ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
		_ = s.client.Call(ctx, "computer.install.cancel", "", nil, &job)
		cancel()
		s.post(func() {
			s.computer.state.Install = job
			s.bumpComputer()
		})
	}()
}

func (s *desktop) ensureComputerInstallPoll() {
	if s.computer.installPolling || s.ctx == nil {
		return
	}
	s.computer.installPolling = true
	s.bumpComputer()
	go func() {
		ticker := time.NewTicker(700 * time.Millisecond)
		defer ticker.Stop()
		failures := 0
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
				var job domain.ComputerInstallJob
				ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
				err := s.client.Call(ctx, "computer.install.status", "", nil, &job)
				cancel()
				if err != nil {
					failures++
					if failures < 3 {
						continue
					}
					s.post(func() {
						s.computer.installPolling = false
						if s.computer.state.Install.Status == "running" {
							s.computer.state.Install = domain.ComputerInstallJob{}
						}
						s.computer.autoEnableAfterInstall = false
						s.bumpComputer()
						s.pushErrorToast(err.Error())
					})
					return
				}
				failures = 0
				done := job.Status != "running"
				s.post(func() {
					s.computer.state.Install = job
					if done {
						s.computer.installPolling = false
						switch job.Status {
						case "succeeded":
							s.computer.err = ""
							s.computer.autoChecked = false
							s.computer.state.Update = domain.ComputerUpdateInfo{}
							s.pushSaveToast(s.tr("cua-driver installed successfully."))
							if s.computer.autoEnableAfterInstall {
								s.computer.autoEnableAfterInstall = false
								s.toggleComputerUse(true)
							} else {
								s.loadComputerStatus(true)
							}
						case "failed":
							s.computer.autoEnableAfterInstall = false
							s.pushErrorToast(job.Error)
						case "cancelled":
							s.computer.autoEnableAfterInstall = false
							s.pushInfoToast(s.tr("Installation cancelled."))
						}
					}
					s.bumpComputer()
				})
				if done {
					return
				}
			}
		}
	}()
}

func (s *desktop) openComputerPermissionsPane(pane string) {
	if !s.connected || s.ctx == nil {
		return
	}
	s.computer.err = ""
	s.bumpComputer()
	go func() {
		var st domain.ComputerState
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		err := s.client.Call(ctx, "computer.grant_permissions", "", app.ComputerGrantPermissionsParams{
			Pane: pane,
		}, &st)
		cancel()
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.computer.state = st
			s.bumpComputer()
			if st.Status.PermissionState.Required && st.Status.PermissionState.Status != domain.PermGranted {
				s.startComputerPermissionPoll()
			}
		})
	}()
}

func (s *desktop) startComputerPermissionPoll() {
	if s.computer.permPolling || s.ctx == nil {
		return
	}
	s.computer.permPolling = true
	s.bumpComputer()
	go func() {
		ticker := time.NewTicker(1500 * time.Millisecond)
		defer ticker.Stop()
		attempts := 0
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
				attempts++
				var shouldContinue bool
				waitDone := make(chan struct{})
				s.post(func() {
					shouldContinue = s.settings && s.settingsTab == 7 &&
						(s.computer.waitingForPermissions ||
							(s.computer.state.Status.PermissionState.Required && s.computer.state.Status.PermissionState.Status != domain.PermGranted)) &&
						attempts <= 80
					if !shouldContinue {
						s.computer.permPolling = false
						s.bumpComputer()
					}
					close(waitDone)
				})
				select {
				case <-waitDone:
				case <-s.ctx.Done():
					return
				}
				if !shouldContinue {
					return
				}

				var st domain.ComputerState
				ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
				err := s.client.Call(ctx, "computer.status", "", app.ComputerStatusParams{
					FreshPermissionProbe: true,
				}, &st)
				cancel()
				if err != nil {
					continue
				}
				var grantedNow bool
				doneCh := make(chan struct{})
				s.post(func() {
					s.computer.loaded = true
					s.computer.state = st
					if st.Status.PermissionState.Status == domain.PermGranted {
						grantedNow = true
						s.computer.permPolling = false
						if s.computer.waitingForPermissions {
							s.computer.waitingForPermissions = false
							s.setComputerEnabled(true)
						}
					}
					s.bumpComputer()
					close(doneCh)
				})
				select {
				case <-doneCh:
				case <-s.ctx.Done():
					return
				}
				if grantedNow {
					return
				}
			}
		}
	}()
}

func openExternalURL(url string) {
	u := strings.TrimSpace(url)
	if u == "" {
		return
	}
	go func() {
		var cmd *exec.Cmd
		switch runtime.GOOS {
		case "darwin":
			cmd = exec.Command("open", u)
		case "windows":
			cmd = exec.Command("rundll32", "url.dll,FileProtocolHandler", u)
		default:
			cmd = exec.Command("xdg-open", u)
		}
		_ = cmd.Run()
	}()
}
