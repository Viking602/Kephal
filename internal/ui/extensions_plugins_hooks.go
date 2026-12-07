package ui

import (
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/extensions"
	"kephal/internal/ui/kubai"
)

// --- Plugin UI Actions ---

func (s *desktop) togglePluginEnabled(item domain.PluginItem, on bool) {
	next := s.ext.state.Settings.Clone()
	if domain.IsAutoDiscoveredOrigin(item.Origin) {
		ov := next.SharedPluginOverrides[item.Key]
		ov.Disabled = !on
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedPluginOverrides[item.Key] = ov
		} else {
			delete(next.SharedPluginOverrides, item.Key)
		}
	} else {
		for i := range next.ManagedPlugins {
			if strings.EqualFold(extensions.ManagedPluginKey(next.ManagedPlugins[i].ID), item.Key) {
				next.ManagedPlugins[i].Enabled = on
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) setPluginRuntimes(item domain.PluginItem, updatedMask []string) {
	next := s.ext.state.Settings.Clone()
	if domain.IsAutoDiscoveredOrigin(item.Origin) {
		ov := next.SharedPluginOverrides[item.Key]
		ov.Runtimes = updatedMask
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedPluginOverrides[item.Key] = ov
		} else {
			delete(next.SharedPluginOverrides, item.Key)
		}
	} else {
		for i := range next.ManagedPlugins {
			if strings.EqualFold(extensions.ManagedPluginKey(next.ManagedPlugins[i].ID), item.Key) {
				next.ManagedPlugins[i].Runtimes = updatedMask
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) togglePluginRuntime(item domain.PluginItem, rt string) {
	s.setPluginRuntimes(item, toggleRuntimeInMask(item.Runtimes, rt))
}

func (s *desktop) resetPluginRuntimes(item domain.PluginItem) {
	if len(item.Runtimes) == 0 {
		return
	}
	s.setPluginRuntimes(item, nil)
}

func (s *desktop) importLocalPluginPath() {
	src := strings.TrimSpace(s.ext.importPluginPath)
	if src == "" {
		s.pushWarningToast(s.tr("Plugin folder path is required"))
		return
	}
	if s.writes == nil {
		return
	}
	s.ext.err = ""
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.import", app.ImportPluginParams{
		SourceDir:   src,
		Origin:      domain.OriginKephal,
		IntoShared:  false,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		defer s.bumpExt()
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.importPluginOpen = false
		s.ext.importPluginPath = ""
		s.extRx().importPluginPath.Set("")
		s.pushSaveToast(s.tr("Plugin imported and enabled"))
		s.invalidateComposerCommands()
	})
}

func (s *desktop) trPair(en, zh string) string {
	if s.isZH() {
		return zh
	}
	return en
}

func (s *desktop) installPiPlugin() {
	raw := s.extRx().installPiPluginSource.Peek()
	src := strings.TrimSpace(raw)
	if src == "" {
		s.pushWarningToast(s.trPair("Pi package source or local path is required", "请输入 Pi 插件源（npm:/git:/URL）或本地路径"))
		return
	}
	if s.writes == nil || s.ext.saving {
		return
	}
	if check := s.ext.installPiCheckResult; s.ext.installPiCheckSource == src && check != nil && check.Compat.HardBlocked {
		return
	}
	s.ext.installPiPluginSource = raw
	s.ext.err = ""
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.install_pi", app.InstallPiPluginParams{
		Source:      src,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		defer s.bumpExt()
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.installPiPluginOpen = false
		s.ext.installPiPluginSource = ""
		s.extRx().installPiPluginSource.Set("")
		s.ext.installPiCheckSource = ""
		s.ext.installPiCheckResult = nil
		s.ext.installPiCheckErr = ""
		s.syncPiMarketplaceInstalledFlags()
		s.pushPiInstallSuccessToast(st, "", src)
		s.invalidateComposerCommands()
	})
}

func (s *desktop) updatePiPlugin(item domain.PluginItem) {
	if s.writes == nil || item.Source == "" {
		return
	}
	if s.ext.piPluginUpdating == nil {
		s.ext.piPluginUpdating = map[string]bool{}
	}
	if s.ext.piPluginUpdating[item.Key] {
		return
	}
	s.ext.piPluginUpdating[item.Key] = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.update_pi", app.UpdatePiPluginParams{
		Key:         item.Key,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		defer s.bumpExt()
		delete(s.ext.piPluginUpdating, item.Key)
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.syncPiMarketplaceInstalledFlags()
		s.pushSaveToast(fmt.Sprintf(s.trPair("Updated Pi plugin %s", "已更新 Pi 插件 %s"), item.Name))
		s.invalidateComposerCommands()
	})
}

func (s *desktop) importHostPluginCandidate(cand domain.HostPluginCandidate) {
	if s.writes == nil || s.ext.hostImporting[cand.Key] {
		return
	}
	s.ensureExtensionsMaps()
	s.ext.hostImporting[cand.Key] = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.import", app.ImportPluginParams{
		SourceDir:   cand.Path,
		Source:      cand.Source,
		Origin:      cand.Origin,
		IntoShared:  false,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		defer s.bumpExt()
		delete(s.ext.hostImporting, cand.Key)
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.pushSaveToast(fmt.Sprintf(s.tr("Imported plugin %s"), cand.Name))
		s.invalidateComposerCommands()
	})
}

func (s *desktop) deleteManagedPlugin(item domain.PluginItem) {
	if s.writes == nil {
		return
	}
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.delete", app.DeletePluginParams{
		Key:         item.Key,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		defer s.bumpExt()
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.syncPiMarketplaceInstalledFlags()
		s.pushSaveToast(s.tr("Plugin removed"))
		s.invalidateComposerCommands()
		s.loadPluginBadges()
	})
}

func (s *desktop) createScriptPlugin() {
	name := strings.TrimSpace(s.ext.newScriptPluginName)
	if name == "" {
		s.pushWarningToast(s.tr("Plugin name is required"))
		return
	}
	if s.writes == nil {
		return
	}
	s.ext.err = ""
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.create_script", app.CreateScriptPluginParams{
		Name:        name,
		Description: strings.TrimSpace(s.ext.newScriptPluginDesc),
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		defer s.bumpExt()
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.createScriptPluginOpen = false
		s.ext.newScriptPluginName = ""
		s.ext.newScriptPluginDesc = ""
		ex := s.extRx()
		ex.newScriptPluginName.Set("")
		ex.newScriptPluginDesc.Set("")
		s.pushSaveToast(s.tr("JS/TS plugin created and enabled"))
		s.invalidateComposerCommands()
		s.loadPluginBadges()
	})
}

func (s *desktop) loadPluginBadges() {
	if s.ctx == nil || s.writes == nil {
		return
	}
	if s.ext.pluginBadgesLoading {
		return
	}
	s.ext.pluginBadgesLoading = true
	s.bumpExt()
	wt := s.activeExtensionsWorktree()
	proj := s.activeExtensionsProjectPath()
	go func() {
		var badges []domain.PluginBadge
		err := s.client.Call(s.ctx, "extensions.plugin.badges", "", app.PluginBadgesParams{
			Worktree:    wt,
			ProjectPath: proj,
		}, &badges)
		s.post(func() {
			defer s.bumpExt()
			s.ext.pluginBadgesLoading = false
			s.ext.pluginBadgesLoaded = true
			if err == nil {
				s.ext.pluginBadges = badges
			}
		})
	}()
}

func (s *desktop) maybeLoadPluginBadges() {
	if !s.connected || s.writes == nil || s.ext.pluginBadgesLoaded || s.ext.pluginBadgesLoading {
		return
	}
	s.loadPluginBadges()
}

func (s *desktop) reloadScriptPlugin(pl domain.PluginItem) {
	if s.ctx == nil || s.writes == nil {
		return
	}
	key := "reload:" + strings.ToLower(pl.ID)
	if s.ext.pluginInvoking[key] {
		return
	}
	if s.ext.pluginInvoking == nil {
		s.ext.pluginInvoking = map[string]bool{}
	}
	s.ext.pluginInvoking[key] = true
	s.bumpExt()
	wt := s.activeExtensionsWorktree()
	proj := s.activeExtensionsProjectPath()
	go func() {
		var st domain.ExtensionsState
		err := s.client.Call(s.ctx, "extensions.plugin.reload", "", app.PluginReloadParams{
			PluginID:    pl.ID,
			Worktree:    wt,
			ProjectPath: proj,
		}, &st)
		s.post(func() {
			defer s.bumpExt()
			delete(s.ext.pluginInvoking, key)
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.ext.state = st
			s.invalidateComposerCommands()
			s.loadPluginBadges()
			s.pushSaveToast(fmt.Sprintf(s.tr("Reloaded plugin %s"), pl.Name))
		})
	}()
}

func (s *desktop) loadPluginLogs(pluginID string, clearLogs bool) {
	if s.ctx == nil || s.writes == nil {
		return
	}
	id := strings.ToLower(strings.TrimSpace(pluginID))
	go func() {
		var logs []domain.PluginLogEntry
		err := s.client.Call(s.ctx, "extensions.plugin.logs", "", app.PluginLogsParams{
			PluginID: id,
			Clear:    clearLogs,
		}, &logs)
		s.post(func() {
			defer s.bumpExt()
			if err != nil {
				return
			}
			if s.ext.pluginLogs == nil {
				s.ext.pluginLogs = map[string][]domain.PluginLogEntry{}
			}
			s.ext.pluginLogs[id] = logs
		})
	}()
}

func (s *desktop) invokeScriptPlugin(params app.InvokePluginParams, onDone func(domain.PluginInvokeResult, error)) {
	if s.ctx == nil || s.writes == nil {
		return
	}
	idKey := strings.ToLower(strings.TrimSpace(params.PluginID))
	if s.ext.pluginInvoking == nil {
		s.ext.pluginInvoking = map[string]bool{}
	}
	if s.ext.pluginInvoking[idKey] {
		return
	}
	s.ext.pluginInvoking[idKey] = true
	s.bumpExt()
	go func() {
		var res domain.PluginInvokeResult
		err := s.client.Call(s.ctx, "extensions.plugin.invoke", "", params, &res)
		s.post(func() {
			defer s.bumpExt()
			delete(s.ext.pluginInvoking, idKey)
			if err != nil {
				res = domain.PluginInvokeResult{OK: false, PluginID: params.PluginID, Error: err.Error()}
			}
			if s.ext.pluginResults == nil {
				s.ext.pluginResults = map[string]domain.PluginInvokeResult{}
			}
			s.ext.pluginResults[idKey] = res
			if len(res.Logs) > 0 {
				if s.ext.pluginLogs == nil {
					s.ext.pluginLogs = map[string][]domain.PluginLogEntry{}
				}
				s.ext.pluginLogs[idKey] = append(s.ext.pluginLogs[idKey], res.Logs...)
			}
			if len(res.Badges) > 0 {
				s.mergePluginBadges(res.PluginID, res.Badges)
			}
			if res.Toast != "" {
				switch res.ToastLevel {
				case "error":
					s.pushErrorToast(res.Toast)
				case "warn", "warning":
					s.pushWarningToast(res.Toast)
				default:
					s.pushSaveToast(res.Toast)
				}
			} else if !res.OK && res.Error != "" {
				s.pushErrorToast(res.Error)
			}
			if onDone != nil {
				onDone(res, err)
			}
		})
	}()
}

func (s *desktop) mergePluginBadges(pluginID string, next []domain.PluginBadge) {
	kept := make([]domain.PluginBadge, 0, len(s.ext.pluginBadges)+len(next))
	for _, b := range s.ext.pluginBadges {
		if !strings.EqualFold(b.PluginID, pluginID) {
			kept = append(kept, b)
		}
	}
	kept = append(kept, next...)
	if len(kept) > 8 {
		kept = kept[:8]
	}
	s.ext.pluginBadges = kept
	s.bumpExt()
}

// --- Hook UI Actions ---

func (s *desktop) toggleHookEnabled(item domain.HookItem, on bool) {
	next := s.ext.state.Settings.Clone()
	if domain.IsAutoDiscoveredOrigin(item.Config.Origin) {
		ov := next.SharedHookOverrides[item.Key]
		ov.Disabled = !on
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedHookOverrides[item.Key] = ov
		} else {
			delete(next.SharedHookOverrides, item.Key)
		}
	} else {
		for i := range next.Hooks {
			if strings.EqualFold(next.Hooks[i].ID, item.Config.ID) {
				next.Hooks[i].Enabled = on
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) setHookRuntimes(item domain.HookItem, updatedMask []string) {
	if domain.RuntimeBoundOrigin(item.Config.Origin) != "" {
		// Project-native and user-level hooks speak one runtime's payload contract; they stay bound to it.
		return
	}
	next := s.ext.state.Settings.Clone()
	if domain.IsAutoDiscoveredOrigin(item.Config.Origin) {
		ov := next.SharedHookOverrides[item.Key]
		ov.Runtimes = updatedMask
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedHookOverrides[item.Key] = ov
		} else {
			delete(next.SharedHookOverrides, item.Key)
		}
	} else {
		for i := range next.Hooks {
			if strings.EqualFold(next.Hooks[i].ID, item.Config.ID) {
				next.Hooks[i].Runtimes = updatedMask
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) toggleHookRuntime(item domain.HookItem, rt string) {
	if !domain.HookEventSupportsRuntime(item.Config.Event, rt) {
		return
	}
	updatedMask := toggleRuntimeInMaskFor(item.Config.Runtimes, rt, func(id string) bool {
		return domain.HookEventSupportsRuntime(item.Config.Event, id)
	})
	s.setHookRuntimes(item, updatedMask)
}

func (s *desktop) resetHookRuntimes(item domain.HookItem) {
	if len(item.Config.Runtimes) == 0 {
		return
	}
	s.setHookRuntimes(item, nil)
}

func (s *desktop) openHookFormForNew() {
	s.ext.hookFormOpen = true
	s.ext.hookEditingID = ""
	s.ext.hookName = ""
	s.ext.hookEventIdx = 2 // PreToolUse default
	s.ext.hookMatcher = ""
	s.ext.hookCommand = ""
	s.ext.hookTimeout = "30"
	s.ext.hookModeIdx = 0 // Unified shim
	s.ext.hookScopeIdx = 0
	s.ext.hookScopePath = ""
	s.syncHookFormInputs()
}

func (s *desktop) setProjectNativeHooks(on bool) {
	next := s.ext.state.Settings.Clone()
	next.ProjectNativeHooks = &on
	s.saveExtensionSettings(next, "")
}

func (s *desktop) hostLiveEnabled() bool {
	_ = s.rxInit().extRev.Get()
	return s.ext.state.Settings.IsHostLiveEnabled()
}

func (s *desktop) setHostLive(on bool) {
	next := s.ext.state.Settings.Clone()
	next.HostLive = &on
	s.saveExtensionSettings(next, "")
}

func (s *desktop) setHostLiveItem(kind, key string, on bool) {
	next := s.ext.state.Settings.Clone()
	var overrides map[string]domain.ExtensionOverride
	switch kind {
	case "hook":
		overrides = next.SharedHookOverrides
	case "mcp":
		overrides = next.SharedMCPOverrides
	case "plugin":
		overrides = next.SharedPluginOverrides
	default:
		return
	}
	ov := overrides[key]
	ov.Disabled = !on
	if ov.Disabled || len(ov.Runtimes) > 0 {
		overrides[key] = ov
	} else {
		delete(overrides, key)
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) hookScopeLabel(projectPath string) string {
	if path := strings.TrimSpace(projectPath); path != "" {
		return fmt.Sprintf(s.tr("Project: %s"), filepath.Base(path))
	}
	return s.tr("All projects")
}

func (s *desktop) openHookFormForEdit(cfg domain.HookConfig) {
	s.ext.hookFormOpen = true
	s.ext.hookEditingID = cfg.ID
	s.ext.hookName = cfg.Name
	s.ext.hookEventIdx = 0
	for i, ev := range domain.SupportedHookEvents() {
		if ev == cfg.Event {
			s.ext.hookEventIdx = i
			break
		}
	}
	s.ext.hookMatcher = cfg.Matcher
	s.ext.hookCommand = cfg.Command
	if cfg.TimeoutSec > 0 {
		s.ext.hookTimeout = strconv.Itoa(cfg.TimeoutSec)
	} else {
		s.ext.hookTimeout = "30"
	}
	if cfg.Mode == domain.HookModeNative {
		s.ext.hookModeIdx = 1
	} else {
		s.ext.hookModeIdx = 0
	}
	s.ext.hookScopePath = strings.TrimSpace(cfg.ProjectPath)
	s.ext.hookScopeIdx = 0
	if s.ext.hookScopePath != "" {
		s.ext.hookScopeIdx = 1
	}
	s.syncHookFormInputs()
}

func (s *desktop) syncHookFormInputs() {
	ex := s.extRx()
	ex.hookName.Set(s.ext.hookName)
	ex.hookMatcher.Set(s.ext.hookMatcher)
	ex.hookCommand.Set(s.ext.hookCommand)
	ex.hookTimeout.Set(s.ext.hookTimeout)
	s.bumpExt()
}

func (s *desktop) saveHookForm() {
	if s.ext.saving {
		return
	}
	cmd := strings.TrimSpace(s.ext.hookCommand)
	if cmd == "" {
		s.pushWarningToast(s.tr("Hook shell command is required"))
		return
	}
	events := domain.SupportedHookEvents()
	evIdx := clampInt(s.ext.hookEventIdx, 0, len(events)-1)
	ev := events[evIdx]
	name := strings.TrimSpace(s.ext.hookName)
	if name == "" {
		name = string(ev)
	}
	id := s.ext.hookEditingID
	if id == "" {
		id = extensions.Slugify(name + "-" + string(ev))
	}
	timeout := 30
	if t, err := strconv.Atoi(strings.TrimSpace(s.ext.hookTimeout)); err == nil && t > 0 {
		timeout = min(t, 600)
	}
	mode := domain.HookModeUnified
	if s.ext.hookModeIdx == 1 {
		mode = domain.HookModeNative
	}
	scopePath := ""
	if s.ext.hookScopeIdx == 1 {
		scopePath = firstNonEmptyStr(s.ext.hookScopePath, s.activeExtensionsProjectPath())
		if scopePath == "" {
			s.pushWarningToast(s.tr("Open a project to scope this hook to it"))
			return
		}
	}
	hk := domain.HookConfig{
		ProjectPath: scopePath,
		ID:          id,
		Name:        name,
		Event:       ev,
		Matcher:     strings.TrimSpace(s.ext.hookMatcher),
		Command:     cmd,
		TimeoutSec:  timeout,
		Mode:        mode,
		Origin:      domain.OriginKephal,
		Enabled:     true,
	}

	next := s.ext.state.Settings.Clone()
	replaced := false
	for i := range next.Hooks {
		if strings.EqualFold(next.Hooks[i].ID, s.ext.hookEditingID) || strings.EqualFold(next.Hooks[i].ID, hk.ID) {
			hk.Runtimes = next.Hooks[i].Runtimes
			hk.Enabled = next.Hooks[i].Enabled
			if s.ext.hookEditingID == "" {
				hk.Enabled = true
			}
			next.Hooks[i] = hk
			replaced = true
			break
		}
	}
	if !replaced {
		next.Hooks = append(next.Hooks, hk)
	}
	s.ext.hookFormOpen = false
	s.bumpExt()
	s.saveExtensionSettings(next, s.tr("Hook saved"))
}

func (s *desktop) deleteManagedHook(id string) {
	next := s.ext.state.Settings.Clone()
	kept := make([]domain.HookConfig, 0, len(next.Hooks))
	for _, hk := range next.Hooks {
		if strings.EqualFold(hk.ID, id) {
			continue
		}
		kept = append(kept, hk)
	}
	next.Hooks = kept
	delete(s.ext.hookTests, strings.ToLower(id))
	s.bumpExt()
	s.saveExtensionSettings(next, s.tr("Hook removed"))
}

func (s *desktop) testHookItem(cfg domain.HookConfig) {
	if s.ctx == nil {
		return
	}
	key := strings.ToLower(cfg.ID)
	if s.ext.hookTesting[key] {
		return
	}
	s.ensureExtensionsMaps()
	s.ext.hookTesting[key] = true
	s.bumpExt()
	wt := s.activeExtensionsWorktree()
	go func() {
		var res domain.HookTestResult
		err := s.client.Call(s.ctx, "extensions.test_hook", "", app.TestHookParams{
			Config:   cfg,
			Worktree: wt,
		}, &res)
		s.post(func() {
			defer s.bumpExt()
			delete(s.ext.hookTesting, key)
			if err != nil {
				res = domain.HookTestResult{Error: err.Error()}
			}
			s.ext.hookTests[key] = res
			if res.OK {
				if s.isZH() {
					s.pushSaveToast(fmt.Sprintf("Hook「%s」测试通过 · %dms", cfg.Name, res.LatencyMs))
				} else {
					s.pushSaveToast(fmt.Sprintf("Hook %q passed · %dms", cfg.Name, res.LatencyMs))
				}
			} else if res.Error != "" {
				s.pushErrorToast(fmt.Sprintf("Hook %s: %s", cfg.Name, res.Error))
			} else {
				if s.isZH() {
					s.pushWarningToast(fmt.Sprintf("Hook「%s」退出码 %d", cfg.Name, res.ExitCode))
				} else {
					s.pushWarningToast(fmt.Sprintf("Hook %q exited with code %d", cfg.Name, res.ExitCode))
				}
			}
		})
	}()
}

func (s *desktop) importHostHookCandidate(cand domain.HostHookCandidate) {
	if s.writes == nil {
		return
	}
	next := s.ext.state.Settings.Clone()
	hk := cand.Config.Clone()
	hk.Enabled = true
	replaced := false
	for i := range next.Hooks {
		if strings.EqualFold(next.Hooks[i].ID, hk.ID) {
			next.Hooks[i] = hk
			replaced = true
			break
		}
	}
	if !replaced {
		next.Hooks = append(next.Hooks, hk)
	}
	s.saveExtensionSettings(next, fmt.Sprintf(s.tr("Imported hook %s"), hk.Name))
}

// --- Project-Level Override Actions ---

func (s *desktop) setProjectExtensionOverride(projectPath, kind, itemKey string, mode int) {
	projKey := extensions.ProjectOverrideKey(projectPath)
	if projKey == "" {
		return
	}
	next := s.ext.state.Settings.Clone()
	ov := next.ProjectOverrides[projKey].Clone()

	apply := func(m *map[string]bool) {
		if mode == 0 {
			delete(*m, itemKey)
			return
		}
		if *m == nil {
			*m = map[string]bool{}
		}
		(*m)[itemKey] = (mode == 1)
	}
	switch kind {
	case "skill":
		apply(&ov.Skills)
	case "mcp":
		apply(&ov.MCPs)
	case "plugin":
		apply(&ov.Plugins)
	case "hook":
		apply(&ov.Hooks)
	}
	if ov.IsEmpty() {
		delete(next.ProjectOverrides, projKey)
	} else {
		next.ProjectOverrides[projKey] = ov
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) resetProjectExtensionOverrides(projectPath string) {
	projKey := extensions.ProjectOverrideKey(projectPath)
	if projKey == "" {
		return
	}
	next := s.ext.state.Settings.Clone()
	delete(next.ProjectOverrides, projKey)
	s.saveExtensionSettings(next, s.tr("Project overrides reset to global defaults"))
}

// --- Plugins Sub-Tab UI ---

func (s *desktop) extSaving() bool {
	_ = s.rxInit().extRev.Get()
	return s.ext.saving
}

func (s *desktop) settingsPiInstallDrawer() {
	rx := s.rxInit()
	ex := s.extRx()
	open := ui.NewSignal(s.ext.installPiPluginOpen)
	ui.Watch(func() bool {
		_ = rx.extRev.Get()
		return s.ext.installPiPluginOpen
	}, func(visible, _ bool) { open.Set(visible) })
	ui.Watch(open.Get, func(visible, wasVisible bool) {
		if wasVisible && !visible && s.ext.installPiPluginOpen {
			s.ext.installPiPluginOpen = false
			s.bumpExt()
		}
	})
	checkMatches := ui.NewMemo(func() bool {
		_ = rx.extRev.Get()
		return strings.TrimSpace(ex.installPiPluginSource.Get()) == s.ext.installPiCheckSource
	})
	liquidModalDialog("ext-install-pi-plugin-fold", open,
		s.trPairSig("Install Pi plugin (0-intrusion private store)", "安装 Pi 插件（私有化 0 侵入）"),
		580, s.pal, s.themeWaveActive, s.trSig("Close"), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
				ui.Text(s.trPairSig(
					"Install any Pi package or extension (npm:, git:, GitHub URL, or local .ts/.js/folder) strictly inside Kephal's isolated Pi store. Click Check compatibility first to preview OS/RPC/policy status before installing.",
					"支持通过 npm:、git:、GitHub 链接或本地 .ts/.js/目录安装任意 Pi 插件。安装前可先点击「检测兼容性」查看平台、无头 RPC 适配与策略检查结果，文件完全隔离在 Kephal 私有仓库内（0 侵入宿主 ~/.pi）。",
				)).Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				input := glassFieldInput(s.pal, ex.installPiPluginSource, field.InputProps{
					Placeholder: "npm:@scope/pi-plugin  |  git:github.com/user/repo  |  /path/to/ext.ts",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				})
				input.OnSubmit(s.checkManualPiInstallCompat)
				input.Key("ext-pi-plugin-source").Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(12))

				ui.Dynamic(func() {
					_ = rx.extRev.Get()
					_ = rx.language.Get()
					if !checkMatches.Get() {
						return
					}
					p := s.pal()
					if err := s.ext.installPiCheckErr; err != "" {
						ui.Row().Style(style.Width(style.Fill), style.Padding(8, 10), style.Gap(7), style.Radius(8), style.Align(style.Center), style.Background(func() style.Color { return s.pal().DangerSurface.Alpha(0.55) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Danger.Alpha(0.28) })).Children(func() {
							ui.Icon(kubai.CircleAlert()).Style(style.FontSize(13), style.TextColor(func() style.Color { return s.pal().Danger }), style.NoShrink(true))
							ui.Text(s.trPair("Compatibility check failed: ", "兼容性检测失败：")+err).
								Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().Danger }), style.Grow(1), style.MinWidth(0))
						})
					}
					if res := s.ext.installPiCheckResult; res != nil {
						ui.ScrollView().Key("ext-pi-compat-preview").Style(style.Width(style.Fill), style.MaxHeight(280)).Children(func() {
							s.piCompatReportPanel(p, "manual-install", res.Compat, res)
						})
					}
				})
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Wrap(true)).Children(func() {
					ui.Text(s.trPairSig(
						"Stored strictly in Kephal's isolated pi-store; uninstalling never touches host Pi.",
						"严格隔离在 Kephal 私有 pi-store 目录中，卸载时绝不影响宿主 Pi。",
					)).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
					ui.Spacer()
					nebulaSecondaryButton(s.pal, "ext-install-pi-cancel", s.trSig("Cancel"), nil, 28, false, func() { open.Set(false) })
					settingsGlassButton(s.pal, "ext-install-pi-check", s.trPairSig("Check compatibility", "检测兼容性"), kubai.ShieldCheck(), false, func() bool {
						_ = rx.extRev.Get()
						return s.ext.installPiCheckLoading
					}, s.extSaving, s.checkManualPiInstallCompat)
					installLabel := func() string {
						_ = rx.extRev.Get()
						_ = rx.language.Get()
						if res := s.ext.installPiCheckResult; checkMatches.Get() && res != nil {
							if res.Compat.HardBlocked {
								return s.trPair("Blocked · Incompatible", "不可安装（不兼容）")
							}
							if res.Compat.Level == domain.PiCompatPartial {
								return s.trPair("Install with caveats", "了解风险并安装")
							}
						}
						return s.trPair("Install", "安装")
					}
					nebulaGradientButton(s.pal, "ext-install-pi-save", installLabel, kubai.Download(), 28, func() bool {
						res := s.ext.installPiCheckResult
						return s.extSaving() || (checkMatches.Get() && res != nil && res.Compat.HardBlocked)
					}, s.installPiPlugin)
				})
			})
		})
}

func (s *desktop) settingsPluginsSection(narrow func() bool) {
	rx := s.rxInit()
	ex := s.extRx()
	p := s.palPeek()
	s.settingsPiInstallDrawer()

	s.animatedDisclosure("ext-new-script-plugin-fold", func() bool {
		_ = rx.extRev.Get()
		return s.ext.createScriptPluginOpen
	}, s.reduceMotion, func() {
		s.settingsFlatGroup(p, s.tr("Create embedded JS/TS plugin (moejs)"), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
				ui.Text(s.trSig("Scaffolds a sandboxed TypeScript plugin powered by MoeForge/moejs (pure-Go ES2024 + TypeScript, zero Node.js required) with a sample PreToolUse hook, /command, MCP tool, KV storage, and status badge.")).
					Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Wrap(true)).Children(func() {
					ui.Column().Style(style.Grow(1), style.MinWidth(160), style.Gap(4)).Children(func() {
						ui.Text(s.trSig("Plugin name")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
						glassFieldInput(s.pal, ex.newScriptPluginName, field.InputProps{
							Placeholder: "e.g. PR Guardian",
							Variant:     field.InputOutlined,
							Size:        ltheme.Small,
						}).OnChange(func() {
							s.ext.newScriptPluginName = ex.newScriptPluginName.Peek()
							s.bumpExt()
						}).Style(style.FontSize(12.5))
					})
					ui.Column().Style(style.Grow(2), style.MinWidth(200), style.Gap(4)).Children(func() {
						ui.Text(s.trSig("Description")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
						glassFieldTextArea(s.pal, ex.newScriptPluginDesc, field.TextAreaProps{
							Placeholder: s.tr("Optional summary of what this plugin does"),
							Variant:     field.InputOutlined,
							MinRows:     2,
							MaxRows:     4,
						}).OnChange(func() {
							s.ext.newScriptPluginDesc = ex.newScriptPluginDesc.Peek()
							s.bumpExt()
						}).Style(style.FontSize(12.5))
					})
				})
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10), style.Wrap(true)).Children(func() {
					ui.Text(s.trSig("Stored strictly inside Kephal's isolated plugin directory with capability-gated permissions.")).
						Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
					ui.Spacer()
					settingsGlassButton(s.pal, "ext-new-script-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.createScriptPluginOpen = false
						s.bumpExt()
					})
					nebulaGradientButton(s.pal, "ext-new-script-save", s.trSig("Create plugin"), kubai.Plus(), 28, s.extSaving, s.createScriptPlugin)
				})
			})
		})
	})

	s.animatedDisclosure("ext-imp-plugin-fold", func() bool {
		_ = rx.extRev.Get()
		return s.ext.importPluginOpen
	}, s.reduceMotion, func() {
		s.settingsFlatGroup(p, s.tr("Import local plugin folder"), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
				ui.Text(s.trPairSig(
					"Supports CLI plugin manifests (plugin.json / .claude-plugin / Pi package.json), standalone Pi .ts/.js extensions, and shared plugin folders. Bundled skills, MCP servers, and hooks unpack across connected agents while native Pi extensions mount privately.",
					"支持各类 CLI 插件清单（plugin.json / .claude-plugin / Pi package.json）、单文件 Pi .ts/.js 扩展及插件目录；内含的 Skill、MCP 与 Hook 会自动解包跨 Agent 复用，Pi 原生扩展则私有挂载。",
				)).Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				glassFieldInput(s.pal, ex.importPluginPath, field.InputProps{
					Placeholder: "/path/to/my-plugin  or  /path/to/my-ext.ts",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).OnChange(func() {
					s.ext.importPluginPath = ex.importPluginPath.Peek()
					s.bumpExt()
				}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(12))
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10), style.Wrap(true)).Children(func() {
					isolatedHint := "Imported strictly into Kephal's isolated directory (0-intrusion on local standalone CLIs)."
					if s.isZH() {
						isolatedHint = "仅导入至 Kephal 独立目录内，0 侵入不影响本地独立 CLI。"
					}
					ui.Text(isolatedHint).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
					ui.Spacer()
					settingsGlassButton(s.pal, "ext-imp-plugin-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.importPluginOpen = false
						s.bumpExt()
					})
					nebulaGradientButton(s.pal, "ext-imp-plugin-save", s.trSig("Import"), kubai.Download(), 28, s.extSaving, s.importLocalPluginPath)
				})
			})
		})
	})

	type row struct {
		item    domain.PluginItem
		divider bool
	}
	rows := ui.NewMemoFunc(func() []row {
		_ = rx.extRev.Get()
		var filtered []row
		for _, item := range s.ext.state.Plugins {
			if s.pluginMatchesAgentFilter(item) {
				filtered = append(filtered, row{item: item, divider: true})
			}
		}
		if len(filtered) > 0 {
			filtered[len(filtered)-1].divider = false
		}
		return filtered
	}, nil)
	s.settingsFlatGroupReactive(func() string {
		_ = rx.language.Get()
		return fmt.Sprintf(s.tr("Plugins (%d)"), len(rows.Get()))
	}, func() {
		ui.For(rows.Get, func(r row) string { return r.item.Key }, func(r row) {
			s.settingsPluginRow(s.palPeek(), r.item, r.divider, narrow)
		})
		ui.Show(func() bool { return len(rows.Get()) == 0 }, func() {
			ui.Dynamic(func() {
				_ = rx.extRev.Get()
				_ = rx.language.Get()
				ui.Column().Style(style.Width(style.Fill), style.Padding(26, 18), style.Align(style.Center), style.Gap(6)).Children(func() {
					ui.Icon(kubai.Puzzle()).Style(style.FontSize(20), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
					if s.ext.agentFilterRT != "" && len(s.ext.state.Plugins) > 0 {
						ui.Textf(s.tr("No items active for %s"), s.agentFilterDisplayName()).Style(style.FontSize(13), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().TextMuted }))
						settingsGlassButton(s.pal, "ext-plugin-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
							s.ext.agentFilterRT = ""
							s.bumpExt()
						})
					} else {
						ui.Text(s.trSig("No plugins configured")).Style(style.FontSize(13), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().TextMuted }))
						ui.Text(s.trSig("Import a local plugin folder or pick installed plugins from Host Import. Skills, MCP, and hooks inside a plugin work across all connected agents.")).
							Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
						settingsGlassButton(s.pal, "ext-empty-open-pi-market", s.trPair("Browse Pi Plugin Marketplace", "浏览 Pi 插件市场"), kubai.Sparkles(), true, false, false, func() {
							s.openPiPluginsPage(2)
						})
					}
				})
			})
		})
	})
}

func (s *desktop) settingsPluginRow(p palette, pl domain.PluginItem, dividerBelow bool, narrow func() bool) {
	rx := s.rxInit()
	expanded := func() bool {
		_ = rx.extRev.Get()
		return s.ext.pluginExpanded[pl.Key]
	}
	rowHost := ui.Column().Key("ext-plugin-row-" + pl.Key).Style(style.Width(style.Fill))
	expProg := s.animatedDisclosureProgress(expanded, s.reduceMotion)
	rowHost.Children(func() {
		row := ui.Row().Style(style.Width(style.Fill), style.Padding(12, 16), style.Gap(12), style.Align(style.Center), style.Wrap(narrow))
		row.Children(func() {
			expBtn := ui.ButtonBase().Key("ext-plugin-exp-"+pl.Key).Label(pl.Name).
				Expanded(expanded).Style(style.Width(24), style.Height(24), style.Radius(6), style.Align(style.Center),
				style.Justify(style.Center), style.Cursor(style.CursorPointer), glassOptionRowStyle(s.pal, nil))
			expBtn.Children(func() {
				ui.Icon(kubai.ChevronRight()).Style(style.FontSize(13), style.TextColor(func() style.Color { return s.pal().IconMuted }), ui.LivePose(func() style.Transform {
					return style.Transform{Rotate: 90 * expProg.Get()}
				}))
			}).OnClick(func() {
				if s.ext.pluginExpanded == nil {
					s.ext.pluginExpanded = map[string]bool{}
				}
				s.ext.pluginExpanded[pl.Key] = !s.ext.pluginExpanded[pl.Key]
				s.bumpExt()
			})

			ui.Column().Style(style.Grow(1), style.MinWidth(180), style.Gap(4)).Children(func() {
				ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
					nameCol := func() style.Color {
						p := s.pal()
						if !pl.Enabled {
							return p.TextMuted
						}
						return p.Text
					}
					ui.Text(pl.Name).Style(style.FontSize(13), style.FontWeight(600), style.TextColor(nameCol), style.SingleLine(true))
					if pl.Version != "" {
						ui.Text("v"+strings.TrimPrefix(pl.Version, "v")).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					}
					s.extensionOriginBadge(p, pl.Origin)
					if pl.Script != nil {
						ui.Row().Style(style.Padding(1.5, 6.5), style.Radius(999), style.Background(func() style.Color { return s.pal().AccentSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.32) })).Children(func() {
							ui.Text("moejs · JS/TS").Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
						})
					}
					if pl.Format == domain.PluginFormatPi || len(pl.PiNativeExtra) > 0 {
						ui.Row().Style(style.Padding(1.5, 6.5), style.Radius(999), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
							color := agentColors("pi", p.Dark).Acc2
							return style.Of(style.Background(color.Alpha(0.14)), style.BorderColor(color.Alpha(0.32)))
						})).Children(func() {
							ui.Text(s.trPairSig("Pi · 0-intrusion", "Pi 插件 · 0 侵入")).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.FontWeight(600), style.TextColor(func() style.Color { return agentColors("pi", s.pal().Dark).Acc }), style.SingleLine(true))
						})
						if pl.PiCompat != nil {
							ui.Dynamic(func() {
								_ = rx.language.Get()
								s.piCompatBadge(s.pal(), *pl.PiCompat)
							})
						}
					}
					if len(pl.ClaudeNativeExtra) > 0 {
						ui.Row().Style(style.Padding(1.5, 6.5), style.Radius(999), style.Background(func() style.Color { return s.pal().WarningSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Warning.Alpha(0.24) })).Children(func() {
							ui.Text(s.trSig("Claude native extras")).Style(style.FontSize(10.5), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().Warning }), style.SingleLine(true))
						})
					}
				})
				if pl.Description != "" {
					ui.Text(pl.Description).Style(style.FontSize(11.5), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.MaxLines(2))
				}
				if pl.Script != nil {
					ui.Textf(s.tr("%d commands · %d tools · %d hooks · %d skills · %d MCP"),
						len(pl.ScriptCommands), len(pl.ScriptTools), len(pl.HookEvents), len(pl.SkillNames), len(pl.MCPIDs)).
						Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
				} else if len(pl.PiNativeExtra) > 0 {
					summaryLine := fmt.Sprintf("Pi: %s · %s",
						strings.Join(pl.PiNativeExtra, ", "),
						fmt.Sprintf(s.tr("%d skills · %d MCP · %d hook events"), len(pl.SkillNames), len(pl.MCPIDs), len(pl.HookEvents)))
					ui.Text(summaryLine).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
				} else {
					ui.Textf(s.tr("%d skills · %d MCP · %d hook events"),
						len(pl.SkillNames), len(pl.MCPIDs), len(pl.HookEvents)).
						Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
				}
				if pl.ScriptError != "" {
					ui.Text(pl.ScriptError).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Danger }), style.MaxLines(2))
				}
			})

			ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				if pl.Script != nil && pl.Enabled {
					reloadKey := "reload:" + strings.ToLower(pl.ID)
					settingsGlassButton(s.pal, "ext-plugin-reload-"+pl.Key, s.tr("Reload"), kubai.RefreshCw(), false, func() bool { _ = rx.extRev.Get(); return s.ext.pluginInvoking[reloadKey] }, false, func() {
						s.reloadScriptPlugin(pl)
					})
				}
				if pl.Format == domain.PluginFormatPi && pl.Source != "" && pl.Enabled {
					settingsGlassButton(s.pal, "ext-plugin-update-pi-"+pl.Key, s.trPair("Update", "更新"), kubai.RefreshCw(), false, func() bool { _ = rx.extRev.Get(); return s.ext.piPluginUpdating[pl.Key] }, false, func() {
						s.updatePiPlugin(pl)
					})
				}
				if pl.Enabled {
					s.agentScopeSelector(p, "pl-"+pl.Key, pl.Runtimes, nil, func(rt string) {
						s.togglePluginRuntime(pl, rt)
					}, func() {
						s.resetPluginRuntimes(pl)
					})
				}
				if !domain.IsAutoDiscoveredOrigin(pl.Origin) {
					nebulaDangerButton(s.pal, "ext-plugin-del-"+pl.Key, s.trSig("Remove"), kubai.Trash2(), 26, false, s.extSaving, func() {
						s.deleteManagedPlugin(pl)
					})
				}
				nebulaToggleSwitch(s.pal, "ext-plugin-sw-"+pl.Key, pl.Name, pl.Enabled, s.extSaving, func(next bool) {
					s.togglePluginEnabled(pl, next)
				})
			})
		})

		s.animatedDisclosureBody("ext-plugin-det-"+pl.Key, expanded, expProg, func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(0, 16, 12, 48), style.Gap(6)).Children(func() {
				ui.Text(pl.Path).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
				if pl.Source != "" {
					ui.Text(s.trPair("Source: ", "安装源: ")+pl.Source).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
				}
				if len(pl.SkillNames) > 0 {
					s.pluginDetailPills(p, s.tr("Skills"), pl.SkillNames)
				}
				if len(pl.MCPIDs) > 0 {
					s.pluginDetailPills(p, "MCP", pl.MCPIDs)
				}
				if len(pl.HookEvents) > 0 {
					evs := make([]string, len(pl.HookEvents))
					for i, ev := range pl.HookEvents {
						evs[i] = string(ev)
					}
					s.pluginDetailPills(p, s.tr("Hooks"), evs)
				}
				if len(pl.PiNativeExtra) > 0 {
					s.pluginDetailPills(p, s.trPair("Pi native passthrough", "Pi 原生隔离挂载"), pl.PiNativeExtra)
				}
				if pl.PiCompat != nil {
					ui.Dynamic(func() {
						_ = rx.language.Get()
						s.piCompatReportPanel(s.pal(), "installed-"+pl.Key, *pl.PiCompat, nil)
					})
				}
				if len(pl.ClaudeNativeExtra) > 0 {
					s.pluginDetailPills(p, s.tr("Claude native passthrough"), pl.ClaudeNativeExtra)
				}
				if pl.Script != nil {
					s.settingsScriptPluginDetails(p, pl)
				}
			})
		})

		if dividerBelow {
			ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
		}
	})
}

func (s *desktop) pluginDetailPills(p palette, label string, items []string) {
	ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
		ui.Text(label+":").Style(style.FontSize(11), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.NoShrink(true))
		for _, it := range items {
			ui.Row().Style(style.Padding(2, 7), style.Radius(6), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.44, 0.34) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
				ui.Text(it).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
			})
		}
	})
}

func (s *desktop) settingsScriptPluginDetails(p palette, pl domain.PluginItem) {
	idKey := strings.ToLower(strings.TrimSpace(pl.ID))
	rx := s.rxInit()
	disabled := func() bool {
		_ = rx.extRev.Get()
		return !pl.Enabled || s.ext.pluginInvoking[idKey]
	}

	ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
		ui.Text(s.tr("Entry")+":").Style(style.FontSize(11), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.NoShrink(true))
		ui.Text(pl.Script.Entry).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
		ui.Textf("%dMB · %dms", pl.Script.MemoryLimitMB, pl.Script.TimeoutMs).
			Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
	})
	if len(pl.Script.Permissions) > 0 {
		s.pluginDetailPills(p, s.tr("Permissions"), pl.Script.Permissions)
	}

	if len(pl.ScriptCommands) > 0 {
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
			ui.Text(s.tr("Commands")+":").Style(style.FontSize(11), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.NoShrink(true))
			for _, cmdItem := range pl.ScriptCommands {
				cmd := cmdItem
				btn := ui.ButtonBase().Key("ext-pl-run-cmd-"+pl.Key+"-"+cmd.Name).Label("/"+cmd.Name).
					Style(style.Height(23), style.Padding(0, 8), style.Gap(5), style.Radius(6), style.Align(style.Center), style.Cursor(style.CursorPointer), style.Background(func() style.Color { return s.pal().AccentSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.28) })).Disabled(disabled).Style(s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Hover(style.BorderColor(p.Accent)), p.TransitionAttr)
				}))
				btn.Children(func() {
					ui.Icon(kubai.Zap()).Style(style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().Accent }), style.NoShrink(true))
					ui.Text("/"+cmd.Name).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
				}).OnClick(func() {
					s.invokeScriptPlugin(app.InvokePluginParams{
						PluginID:    pl.ID,
						Command:     cmd.Name,
						Worktree:    s.activeExtensionsWorktree(),
						ProjectPath: s.activeExtensionsProjectPath(),
					}, nil)
				})
			}
		})
	}

	if len(pl.ScriptTools) > 0 {
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
			ui.Text(s.tr("MCP Tools")+":").Style(style.FontSize(11), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.NoShrink(true))
			for _, toolItem := range pl.ScriptTools {
				tool := toolItem
				btn := ui.ButtonBase().Key("ext-pl-run-tool-"+pl.Key+"-"+tool.Name).Label("plugin_"+tool.Name).
					Style(style.Height(23), style.Padding(0, 8), style.Gap(5), style.Radius(6), style.Align(style.Center), style.Cursor(style.CursorPointer), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.46, 0.36) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Disabled(disabled).Style(s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Hover(style.BorderColor(p.BorderStrong)), p.TransitionAttr)
				}))
				btn.Children(func() {
					ui.Icon(kubai.Zap()).Style(style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().IconMuted }), style.NoShrink(true))
					ui.Text("plugin_"+tool.Name).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
				}).OnClick(func() {
					s.invokeScriptPlugin(app.InvokePluginParams{
						PluginID:    pl.ID,
						Tool:        tool.Name,
						Worktree:    s.activeExtensionsWorktree(),
						ProjectPath: s.activeExtensionsProjectPath(),
					}, nil)
				})
			}
		})
	}
	ui.Dynamic(func() {
		_ = rx.extRev.Get()
		_ = rx.language.Get()
		s.renderPluginResult(s.pal(), pl, idKey)
	})
}

func (s *desktop) renderPluginResult(p palette, pl domain.PluginItem, idKey string) {
	lastRes, hasRes := s.ext.pluginResults[idKey]
	if hasRes {
		resCol := p.Success
		resTxt := fmt.Sprintf(s.tr("OK · %dms"), lastRes.LatencyMs)
		if !lastRes.OK {
			resCol = p.Danger
			resTxt = lastRes.Error
		} else if lastRes.Text != "" {
			resTxt += " · " + lastRes.Text
		} else if lastRes.ValueJSON != "" && lastRes.ValueJSON != "null" {
			resTxt += " · " + lastRes.ValueJSON
		}
		ui.Text(resTxt).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(resCol), style.MaxLines(3))
	}

	logsOpen := s.ext.pluginLogsOpen[idKey]
	logs := s.ext.pluginLogs[idKey]
	ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
		lbl := fmt.Sprintf("%s (%d)", s.tr("Console logs"), len(logs))
		settingsGlassButton(s.pal, "ext-pl-logs-toggle-"+pl.Key, lbl, kubai.Terminal(), false, false, false, func() {
			if s.ext.pluginLogsOpen == nil {
				s.ext.pluginLogsOpen = map[string]bool{}
			}
			next := !logsOpen
			s.ext.pluginLogsOpen[idKey] = next
			s.bumpExt()
			if next {
				s.loadPluginLogs(pl.ID, false)
			}
		})
		if logsOpen && len(logs) > 0 {
			settingsGlassButton(s.pal, "ext-pl-logs-clear-"+pl.Key, s.tr("Clear"), kubai.X(), false, false, false, func() {
				s.loadPluginLogs(pl.ID, true)
			})
		}
	})
	if logsOpen {
		ui.Column().Style(style.Width(style.Fill), style.Padding(8, 10), style.Radius(8), style.Gap(3), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.36, 0.32) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
			if len(logs) == 0 {
				ui.Text(s.trSig("No console logs captured yet.")).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				return
			}
			start := max(0, len(logs)-12)
			for _, entry := range logs[start:] {
				fg := p.TextMuted
				switch entry.Level {
				case "warn":
					fg = p.Warning
				case "error":
					fg = p.Danger
				}
				line := fmt.Sprintf("[%s] %s: %s", entry.Timestamp, entry.Level, entry.Message)
				ui.Text(line).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(fg), style.MaxLines(2))
			}
		})
	}
}

// --- Hooks Sub-Tab UI ---

func (s *desktop) settingsHooksSection(narrow func() bool) {
	rx := s.rxInit()
	s.animatedDisclosure("ext-hook-form-fold", func() bool {
		_ = rx.extRev.Get()
		return s.ext.hookFormOpen
	}, s.reduceMotion, s.settingsHookFormCard)
	s.settingsHookSourcesGroup(narrow)
	agent := func() string { _ = rx.extRev.Get(); return s.ext.agentFilterRT }
	ui.Show(func() bool { return agent() != "" }, func() { s.settingsActiveHooksGroup(agent) })

	type row struct {
		item    domain.HookItem
		divider bool
	}
	rows := ui.NewMemoFunc(func() []row {
		_ = rx.extRev.Get()
		var filtered []row
		for _, item := range s.ext.state.Hooks {
			if s.hookMatchesAgentFilter(item) {
				filtered = append(filtered, row{item: item, divider: true})
			}
		}
		if len(filtered) > 0 {
			filtered[len(filtered)-1].divider = false
		}
		return filtered
	}, nil)
	s.settingsFlatGroupReactive(func() string {
		_ = rx.language.Get()
		return fmt.Sprintf(s.tr("Lifecycle hooks (%d)"), len(rows.Get()))
	}, func() {
		ui.For(rows.Get, func(r row) string { return r.item.Key }, func(r row) {
			s.settingsHookRow(s.palPeek(), r.item, r.divider, narrow)
		})
		ui.Show(func() bool { return len(rows.Get()) == 0 }, func() {
			ui.Dynamic(func() {
				_ = rx.extRev.Get()
				_ = rx.language.Get()
				ui.Column().Style(style.Width(style.Fill), style.Padding(26, 18), style.Align(style.Center), style.Gap(6)).Children(func() {
					ui.Icon(kubai.Webhook()).Style(style.FontSize(20), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
					if s.ext.agentFilterRT != "" && len(s.ext.state.Hooks) > 0 {
						ui.Textf(s.tr("No items active for %s"), s.agentFilterDisplayName()).Style(style.FontSize(13), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().TextMuted }))
						settingsGlassButton(s.pal, "ext-hook-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
							s.ext.agentFilterRT = ""
							s.bumpExt()
						})
					} else {
						ui.Text(s.trSig("No lifecycle hooks configured")).Style(style.FontSize(13), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().TextMuted }))
						ui.Text(s.trSig("Add a cross-agent hook (unified via kephal hook-shim) or import existing hooks from Host Import.")).
							Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
					}
				})
			})
		})
	})
}

func (s *desktop) settingsHookRow(p palette, item domain.HookItem, dividerBelow bool, narrow func() bool) {
	rx := s.rxInit()
	hk := item.Config
	testKey := strings.ToLower(hk.ID)
	testingNow := func() bool {
		_ = rx.extRev.Get()
		return s.ext.hookTesting[testKey]
	}

	ui.Column().Key("ext-hook-row-" + item.Key).Style(style.Width(style.Fill)).Children(func() {
		row := ui.Row().Style(style.Width(style.Fill), style.Padding(12, 16), style.Gap(12), style.Align(style.Center), style.Wrap(narrow))
		row.Children(func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(180), style.Gap(4)).Children(func() {
				ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
					ui.Row().Style(style.Padding(1.5, 7), style.Radius(6), style.Background(func() style.Color { return s.pal().AccentSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.28) })).Children(func() {
						ui.Text(string(hk.Event)).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
					})
					nameCol := func() style.Color {
						p := s.pal()
						if !hk.Enabled {
							return p.TextMuted
						}
						return p.Text
					}
					ui.Text(hk.Name).Style(style.FontSize(13), style.FontWeight(580), style.TextColor(nameCol), style.SingleLine(true))
					modeLbl := s.tr("Cross-agent shim")
					if hk.Mode == domain.HookModeNative {
						modeLbl = s.tr("Native")
					}
					ui.Row().Style(style.Padding(1.5, 6), style.Radius(5), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.45, 0.36) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
						ui.Text(modeLbl).Style(style.FontSize(10.5), style.FontWeight(540), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
					})
					if hk.Matcher != "" {
						ui.Row().Style(style.Padding(1.5, 6), style.Radius(5), style.Background(func() style.Color { return settingsGlassTint(s.pal(), 0.42, 0.32) }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() {
							ui.Text("matcher: "+hk.Matcher).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
						})
					}
					s.extensionOriginBadge(p, hk.Origin)
					if !domain.IsAutoDiscoveredOrigin(hk.Origin) && hk.ProjectPath != "" {
						ui.Row().Style(style.Padding(1.5, 6), style.Radius(5), style.BorderWidth(1),
							s.palStyle(func(p palette) style.Attr {
								return style.Of(style.Background(settingsGlassTint(p, 0.42, 0.32)), style.BorderColor(p.BorderSubtle))
							}),
						).Children(func() {
							ui.Text(func() string { _ = rx.language.Get(); return s.hookScopeLabel(hk.ProjectPath) }).Style(
								style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
						})
					}
				})
				ui.Text(hk.Command).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
				if hk.SourcePath != "" && domain.IsAutoDiscoveredOrigin(hk.Origin) {
					ui.Text(hk.SourcePath).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5),
						style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
				}
				ui.Dynamic(func() {
					_ = rx.extRev.Get()
					_ = rx.language.Get()
					testRes, ok := s.ext.hookTests[testKey]
					if !ok {
						return
					}
					switch {
					case testRes.Error != "":
						ui.Text(testRes.Error).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Danger }), style.MaxLines(2))
					case testRes.Blocked:
						msg := fmt.Sprintf(s.tr("Blocked (exit 2) · %dms"), testRes.LatencyMs)
						if testRes.Stderr != "" {
							msg += " · " + testRes.Stderr
						}
						ui.Text(msg).Style(style.FontSize(11), style.FontWeight(540), style.TextColor(func() style.Color { return s.pal().Warning }), style.MaxLines(2))
					case testRes.OK:
						msg := fmt.Sprintf(s.tr("Allowed (exit 0) · %dms"), testRes.LatencyMs)
						if testRes.Stdout != "" {
							msg += " · " + testRes.Stdout
						}
						ui.Text(msg).Style(style.FontSize(11), style.FontWeight(540), style.TextColor(func() style.Color { return s.pal().Success }), style.MaxLines(2))
					default:
						ui.Textf("exit %d · %s", testRes.ExitCode, testRes.Stderr).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Danger }), style.MaxLines(2))
					}
				})
			})

			ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				if boundRT := domain.RuntimeBoundOrigin(hk.Origin); boundRT != "" {
					ui.Row().Style(style.Height(26), style.Padding(0, 9), style.Radius(7), style.Align(style.Center), style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Background(settingsGlassTint(p, 0.44, 0.34)), style.BorderColor(p.BorderSubtle))
						}),
					).Children(func() {
						ui.Text(func() string { _ = rx.language.Get(); return fmt.Sprintf(s.tr("Only %s"), runtimeShortName(boundRT)) }).Style(
							style.FontSize(11.5), style.FontWeight(540), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
					})
				} else if hk.Enabled {
					s.agentScopeSelector(p, "hk-"+item.Key, hk.Runtimes, func(rt string) bool {
						return domain.HookEventSupportsRuntime(hk.Event, rt)
					}, func(rt string) {
						s.toggleHookRuntime(item, rt)
					}, func() {
						s.resetHookRuntimes(item)
					})
				}

				settingsGlassButton(s.pal, "ext-hk-test-"+item.Key, s.tr("Test"), kubai.Zap(), false, testingNow, false, func() {
					s.testHookItem(hk)
				})

				if !domain.IsAutoDiscoveredOrigin(hk.Origin) {
					nebulaSecondaryButton(s.pal, "ext-hk-edit-"+item.Key, s.trSig("Edit"), kubai.Sliders(), 26, false, func() {
						s.openHookFormForEdit(hk)
					})
					nebulaDangerButton(s.pal, "ext-hk-del-"+item.Key, s.trSig("Remove"), kubai.Trash2(), 26, false, s.extSaving, func() {
						s.deleteManagedHook(hk.ID)
					})
				}

				nebulaToggleSwitch(s.pal, "ext-hk-sw-"+item.Key, hk.Name, hk.Enabled, s.extSaving, func(next bool) {
					s.toggleHookEnabled(item, next)
				})
			})
		})
		if dividerBelow {
			ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
		}
	})
}

func (s *desktop) settingsHookFormCard() {
	rx := s.rxInit()
	ex := s.extRx()
	events := domain.SupportedHookEvents()
	index := func() int {
		_ = rx.extRev.Get()
		return clampInt(s.ext.hookEventIdx, 0, len(events)-1)
	}
	event := ui.NewSignal(string(events[ui.Untrack(index)]))
	ui.Watch(index, func(idx, _ int) { event.Set(string(events[idx])) })
	ui.Watch(event.Get, func(value, _ string) {
		for idx, ev := range events {
			if value == string(ev) && s.ext.hookEventIdx != idx {
				s.ext.hookEventIdx = idx
				s.bumpExt()
				break
			}
		}
	})
	s.settingsFlatGroupReactive(func() string {
		_ = rx.extRev.Get()
		_ = rx.language.Get()
		if s.ext.hookEditingID != "" {
			return fmt.Sprintf(s.tr("Edit hook · %s"), s.ext.hookEditingID)
		}
		return s.tr("Add lifecycle hook")
	}, func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
				label := s.tr("Lifecycle event")
				ui.Text(s.trSig("Lifecycle event")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				glassSelectField(s.pal, event, label, func() []field.SelectOption {
					options := make([]field.SelectOption, 0, len(events))
					for _, ev := range events {
						options = append(options, field.SelectOption{Value: string(ev), Label: string(ev)})
					}
					return options
				})
			})

			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Wrap(true)).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(160), style.Gap(4)).Children(func() {
					ui.Text(s.trSig("Hook name")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
					glassFieldInput(s.pal, ex.hookName, field.InputProps{
						Placeholder: "e.g. safety-guard",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).OnChange(func() {
						s.ext.hookName = ex.hookName.Peek()
						s.bumpExt()
					}).Style(style.FontSize(12.5))
				})
				ui.Column().Style(style.Grow(1), style.MinWidth(160), style.Gap(4)).Children(func() {
					ui.Text(s.trSig("Tool / source matcher (optional)")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
					glassFieldInput(s.pal, ex.hookMatcher, field.InputProps{
						Placeholder: "e.g. Bash|run_command or *",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).OnChange(func() {
						s.ext.hookMatcher = ex.hookMatcher.Peek()
						s.bumpExt()
					}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(12))
				})
				ui.Column().Style(style.Width(96), style.NoShrink(true), style.Gap(4)).Children(func() {
					ui.Text(s.trSig("Timeout (s)")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
					glassFieldInput(s.pal, ex.hookTimeout, field.InputProps{
						Placeholder: "30",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).OnChange(func() {
						s.ext.hookTimeout = ex.hookTimeout.Peek()
						s.bumpExt()
					}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(12))
				})
			})

			ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
				ui.Text(s.trSig("Shell command")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				glassFieldInput(s.pal, ex.hookCommand, field.InputProps{
					Placeholder: "e.g. ./scripts/check.sh (exit 0=allow, exit 2=block)",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).OnChange(func() {
					s.ext.hookCommand = ex.hookCommand.Peek()
					s.bumpExt()
				}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(12))
				ui.Text(s.trSig("Unified shim injects KEPHAL_RUNTIME, KEPHAL_HOOK_EVENT, KEPHAL_TOOL_NAME, KEPHAL_CWD, and translates exit 2 into each agent's native block response.")).
					Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			})

			scopeProject := ui.NewMemo(func() string {
				_ = rx.extRev.Get()
				_ = rx.project.Get()
				_ = rx.projects.Get()
				_, _ = s.currentReactive()
				return firstNonEmptyStr(s.ext.hookScopePath, s.activeExtensionsProjectPath())
			})
			ui.Show(func() bool { return scopeProject.Get() != "" }, func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
					ui.Text(s.trSig("Scope")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
					ui.Dynamic(func() {
						_ = rx.language.Get()
						path := scopeProject.Get()
						settingsGlassSegmented(s.pal, "ext-hk-scope", []string{s.tr("All projects"), s.hookScopeLabel(path)}, func() int {
							_ = rx.extRev.Get()
							return s.ext.hookScopeIdx
						}, func(index int) {
							s.ext.hookScopeIdx = index
							if index == 1 && s.ext.hookScopePath == "" {
								s.ext.hookScopePath = path
							}
							s.bumpExt()
						})
					})
				})
			})

			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10), style.Wrap(true)).Children(func() {
				settingsGlassSegmented(s.pal, "ext-hk-mode", []string{
					s.tr("Cross-agent shim (Recommended)"), s.tr("Native raw command"),
				}, func() int { _ = rx.extRev.Get(); return s.ext.hookModeIdx }, func(idx int) {
					s.ext.hookModeIdx = idx
					s.bumpExt()
				})
				ui.Spacer()
				nebulaSecondaryButton(s.pal, "ext-hk-cancel", s.trSig("Cancel"), nil, 28, false, func() {
					s.ext.hookFormOpen = false
					s.bumpExt()
				})
				nebulaGradientButton(s.pal, "ext-hk-save", s.trSig("Save"), kubai.Check(), 28, s.extSaving, s.saveHookForm)
			})
		})
	})
}

// settingsHookSourcesGroup explains how the hook set reaches each agent and
// holds the project-native hook import switch.
func (s *desktop) settingsHookSourcesGroup(narrow func() bool) {
	rx := s.rxInit()
	s.settingsFlatGroupReactive(s.trSig("Hook enforcement"), func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(12, 16), style.Gap(8)).Children(func() {
			ui.Text(s.trSig("Kephal writes this hook set into every agent's isolated profile at launch, in each agent's native format. Agents cannot turn these hooks off from their own config; only an administrator's managed policy ranks higher.")).
				Style(style.FontSize(11.5), style.LineHeight(1.45), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			ui.Row().Style(style.Width(style.Fill), style.Gap(12), style.Align(style.Center), style.Wrap(narrow)).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(180), style.Gap(3)).Children(func() {
					ui.Text(s.trSig("Honor project hook files")).Style(style.FontSize(13), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Text }))
					ui.Text(s.trSig("Import hooks from the project's .claude/settings.json, .claude/settings.local.json (Claude), .codex/hooks.json (Codex) and .dimcode/hooks.json (Dim) so project guards keep working. AGY and Pi: not supported (no project hook file).")).
						Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
				})
				nebulaToggleSwitch(s.pal, "ext-hk-project-native", s.trSig("Honor project hook files"), func() bool {
					_ = rx.extRev.Get()
					return s.ext.state.Settings.IsProjectNativeHooksEnabled()
				}, s.extSaving, s.setProjectNativeHooks)
			})
		})
	})
}

func (s *desktop) hookSourceLabel(src domain.HookSource) string {
	switch src {
	case domain.HookSourceKephal:
		return s.tr("Kephal managed")
	case domain.HookSourceShared:
		return s.tr("Shared")
	case domain.HookSourceProject:
		return s.tr("Project")
	case domain.HookSourceHost:
		return s.tr("Host CLI")
	case domain.HookSourcePlugin:
		return s.tr("Plugin")
	case domain.HookSourceBuiltin:
		return s.tr("Built-in")
	default:
		return string(src)
	}
}

// settingsActiveHooksGroup lists the hooks a new session of runtime rt receives
// for the current project, with where each one came from.
func (s *desktop) settingsActiveHooksGroup(runtime func() string) {
	rx := s.rxInit()
	summary := func() domain.RuntimeIsolationSummary {
		_ = rx.extRev.Get()
		return s.ext.state.Summaries[runtime()]
	}
	s.settingsFlatGroupReactive(func() string {
		_ = rx.language.Get()
		return fmt.Sprintf(s.tr("Active hooks for %s sessions (%d)"), runtimeShortName(runtime()), len(summary().ActiveHooks))
	}, func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(8, 16), style.Gap(6)).Children(func() {
			ui.Show(func() bool { return len(summary().ActiveMCPs) > 0 }, func() {
				ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
					ui.Text(s.trSig("MCP servers:")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().TextMuted }))
					ui.For(func() []domain.ActiveMCP { return summary().ActiveMCPs }, func(mcp domain.ActiveMCP) string { return mcp.Key }, func(mcp domain.ActiveMCP) {
						ui.Row().Key("ext-mcp-active-"+mcp.Key).Style(style.Padding(1.5, 6), style.Radius(5), style.Gap(4),
							style.Align(style.Center), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
								return style.Of(style.Background(settingsGlassTint(p, 0.45, 0.36)), style.BorderColor(p.BorderSubtle))
							}),
						).Children(func() {
							ui.Text(mcp.ID).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5),
								style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
							ui.Text(func() string { _ = rx.language.Get(); return s.hookSourceLabel(mcp.Source) }).Style(
								style.FontSize(10), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
						})
					})
				})
			})
			ui.Show(func() bool { return len(summary().ActiveHooks) == 0 }, func() {
				ui.Text(s.trSig("No hooks are active. Built-in hook features (such as Claude's /goal) stay available.")).
					Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			})
			ui.For(func() []domain.ActiveHook { return summary().ActiveHooks }, func(hook domain.ActiveHook) string { return hook.Key }, func(hook domain.ActiveHook) {
				ui.Row().Key("ext-hk-active-"+hook.Key).Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
					ui.Row().Style(style.Padding(1.5, 7), style.Radius(6), style.BorderWidth(1),
						style.Background(func() style.Color { return s.pal().AccentSurface }),
						style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.28) }),
					).Children(func() {
						ui.Text(string(hook.Event)).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5),
							style.FontWeight(600), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
					})
					ui.Text(hook.Name).Style(style.FontSize(12), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
					ui.Row().Style(style.Padding(1.5, 6), style.Radius(5), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(settingsGlassTint(p, 0.45, 0.36)), style.BorderColor(p.BorderSubtle))
					})).Children(func() {
						ui.Text(func() string { _ = rx.language.Get(); return s.hookSourceLabel(hook.Source) }).Style(
							style.FontSize(10.5), style.FontWeight(540), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
					})
					if hook.Matcher != "" {
						ui.Text("matcher: "+hook.Matcher).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5),
							style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					}
					if hook.SourcePath != "" {
						ui.Text(hook.SourcePath).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5),
							style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					}
				})
			})
		})
	})
}

// --- Host Import: Plugins & Hooks Lists ---

func (s *desktop) hostItemControls(kind, key string, state domain.HostItemState, note string, imported, canImport bool, importing func() bool, onImport func()) {
	imported = imported || state == domain.HostStateImported
	label, icon := s.trSig("Not loaded"), kubai.CircleSlash()
	if imported {
		label, icon = s.trSig("Imported"), kubai.Check()
	} else if state == domain.HostStateLive {
		label, icon = s.trSig("Live"), kubai.Zap()
	}
	colors := func(p palette) (fg, bg style.Color) {
		switch {
		case imported:
			return p.Success, p.SuccessSurface
		case state == domain.HostStateLive:
			return p.Accent, p.AccentSurface
		default:
			return p.TextMuted, settingsGlassTint(p, 0.50, 0.38)
		}
	}
	fg := func() style.Color {
		col, _ := colors(s.pal())
		return col
	}
	tr := style.Dynamic(func() style.Attr { return uiMotionTransition(s.pal(), s.reduceMotion()) })
	ui.Row().Style(style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
		ui.Column().Style(style.Gap(3), style.Align(style.End), style.MaxWidth(260)).Children(func() {
			ui.Row().Key("ext-host-state-"+key).Style(style.Padding(4, 10), style.Gap(4), style.Radius(999),
				style.Align(style.Center), style.BorderWidth(1), tr, s.palStyle(func(p palette) style.Attr {
					col, bg := colors(p)
					return style.Of(style.Background(bg), style.BorderColor(col.Alpha(0.25)))
				}),
			).Children(func() {
				ui.Icon(icon).Style(style.FontSize(11), style.TextColor(fg))
				ui.Text(label).Style(style.FontSize(11), style.FontWeight(560), style.TextColor(fg), style.SingleLine(true))
			})
			if note != "" {
				ui.Text(s.trSig(note)).Key("ext-host-note-"+key).Style(style.FontSize(10.5), style.MaxLines(2), tr,
					style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			}
		})
		if !imported && (state == domain.HostStateLive || note == "Switched off") {
			nebulaToggleSwitch(s.pal, "ext-host-live-"+kind+"-"+key, s.trSig("Follow live"), state == domain.HostStateLive,
				func() bool { return s.extSaving() || !s.hostLiveEnabled() }, func(on bool) { s.setHostLiveItem(kind, key, on) })
		}
		if !imported && canImport {
			settingsGlassButton(s.pal, "ext-imp-"+kind+"-"+key, s.trSig("Import"), kubai.Download(), true, importing, false, onImport)
		}
	})
}

func (s *desktop) settingsHostPluginsList(p palette, q string, matchesSource func(domain.ExtensionOrigin) bool) {
	var list []domain.HostPluginCandidate
	for _, cand := range s.ext.state.HostPlugins {
		if !matchesSource(cand.Origin) {
			continue
		}
		if q != "" && !strings.Contains(strings.ToLower(cand.Name), q) &&
			!strings.Contains(strings.ToLower(cand.Description), q) {
			continue
		}
		list = append(list, cand)
	}
	s.settingsFlatGroup(p, fmt.Sprintf(s.tr("Host CLI plugins (%d)"), len(list)), func() {
		if len(list) == 0 {
			ui.Row().Style(style.Width(style.Fill), style.Padding(20, 16), style.Justify(style.Center)).Children(func() {
				ui.Text(s.trSig("No host CLI plugins found")).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			})
			return
		}
		for idx, cand := range list {
			item := cand
			ui.Column().Key("ext-host-pl-" + item.Key).Style(style.Width(style.Fill)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Gap(12), style.Align(style.Center)).Children(func() {
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
						ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
							ui.Text(item.Name).Style(style.FontSize(13), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
							if item.Version != "" {
								ui.Text("v"+strings.TrimPrefix(item.Version, "v")).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
							}
							s.extensionOriginBadge(p, item.Origin)
						})
						if item.Description != "" {
							ui.Text(item.Description).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.MaxLines(2))
						}
						metaLine := fmt.Sprintf(s.tr("%d skills · %d MCP · %d hooks"), item.SkillCount, item.MCPCount, item.HookCount)
						if len(item.PiNativeExtra) > 0 {
							metaLine = "Pi: " + strings.Join(item.PiNativeExtra, ", ") + " · " + metaLine
						}
						if item.Source != "" {
							metaLine += " · " + item.Source
						}
						ui.Text(metaLine).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
					})
					s.hostItemControls("plugin", item.Key, item.State, item.StateNote, item.Imported, strings.TrimSpace(item.Path) != "", func() bool {
						_ = s.rxInit().extRev.Get()
						return s.ext.hostImporting[item.Key]
					}, func() { s.importHostPluginCandidate(item) })
				})
				if idx < len(list)-1 {
					ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
				}
			})
		}
	})
}

func (s *desktop) settingsHostHooksList(p palette, q string, matchesSource func(domain.ExtensionOrigin) bool) {
	var list []domain.HostHookCandidate
	for _, cand := range s.ext.state.HostHooks {
		if !matchesSource(cand.Config.Origin) {
			continue
		}
		if q != "" && !strings.Contains(strings.ToLower(string(cand.Config.Event)), q) &&
			!strings.Contains(strings.ToLower(cand.Config.Command), q) &&
			!strings.Contains(strings.ToLower(cand.Config.Name), q) {
			continue
		}
		list = append(list, cand)
	}
	s.settingsFlatGroup(p, fmt.Sprintf(s.tr("Host CLI hooks (%d)"), len(list)), func() {
		ui.Text(s.trSig("Live hooks run through kephal hook-shim and receive the DAG \"extra\" payload field. Imported copies run as native commands and do not.")).
			Style(style.FontSize(11), style.LineHeight(1.4), style.Padding(8, 16, 0, 16), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
		if len(list) == 0 {
			ui.Row().Style(style.Width(style.Fill), style.Padding(20, 16), style.Justify(style.Center)).Children(func() {
				ui.Text(s.trSig("No host CLI hooks found")).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			})
			return
		}
		limit := min(len(list), 50)
		for idx := 0; idx < limit; idx++ {
			item := list[idx]
			ui.Column().Key("ext-host-hk-" + item.Key).Style(style.Width(style.Fill)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Gap(12), style.Align(style.Center)).Children(func() {
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
						ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
							ui.Row().Style(style.Padding(1.5, 6.5), style.Radius(6), style.Background(func() style.Color { return s.pal().AccentSurface }), style.BorderWidth(1), style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.24) })).Children(func() {
								ui.Text(string(item.Config.Event)).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Accent }), style.SingleLine(true))
							})
							s.extensionOriginBadge(p, item.Config.Origin)
							if item.Config.Matcher != "" {
								ui.Text("matcher: "+item.Config.Matcher).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
							}
						})
						ui.Text(item.Config.Command).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
					})
					s.hostItemControls("hook", item.Key, item.State, item.StateNote, item.Imported, true, s.extSaving, func() {
						s.importHostHookCandidate(item)
					})
				})
				if idx < limit-1 || len(list) > limit {
					ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
				}
			})
		}
		if len(list) > limit {
			ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Justify(style.Center)).Children(func() {
				ui.Textf(s.tr("%d more items — type to filter"), len(list)-limit).Style(style.FontSize(11.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
			})
		}
	})
}

// --- Project-Level Extension Overrides Section (Settings -> Projects Tab 5) ---

func (s *desktop) settingsProjectExtensionsSection(_ palette, proj domain.Project) {
	rx := s.rxInit()
	ui.Watch(rx.connected.Get, func(connected, _ bool) {
		if connected {
			s.ensureExtensionsInit()
		}
	})
	p := s.palPeek()
	projKey := extensions.ProjectOverrideKey(proj.Path)
	expanded := func() bool {
		_ = rx.extRev.Get()
		return s.ext.projExtExpanded
	}
	kind := func() int {
		_ = rx.extRev.Get()
		return s.ext.projExtKind
	}

	s.settingsBoxGroup(p, s.tr("Project extension overrides"), func() {
		// Summary & toggle header row
		ui.Dynamic(func() {
			_ = rx.extRev.Get()
			_ = rx.language.Get()
			ovCount := s.ext.state.Settings.ProjectOverrides[projKey].OverrideCount()
			ui.Row().Style(style.Width(style.Fill), style.Padding(12, 18), style.Gap(12), style.Align(style.Center)).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
					statusTxt := s.tr("Following global extension defaults")
					if ovCount > 0 {
						statusTxt = fmt.Sprintf(s.tr("%d project-specific override(s) active"), ovCount)
					}
					ui.Text(statusTxt).Style(style.FontSize(13), style.FontWeight(560), style.TextColor(func() style.Color { return s.pal().Text }))
					ui.Text(s.trSig("Override individual skills, MCP servers, plugins, or hooks for this repository and all its worktrees without changing global defaults.")).
						Style(style.FontSize(11.5), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextMuted }))
				})
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					if ovCount > 0 {
						settingsGlassButton(s.pal, "proj-ext-reset-"+proj.ID, s.tr("Reset overrides"), kubai.RotateCcw(), false, s.ext.saving, false, func() {
							s.resetProjectExtensionOverrides(proj.Path)
						})
					}
					expLbl := s.tr("Configure")
					if s.ext.projExtExpanded {
						expLbl = s.tr("Hide")
					}
					settingsGlassButton(s.pal, "proj-ext-toggle-"+proj.ID, expLbl, kubai.Blocks(), false, false, false, func() {
						s.ext.projExtExpanded = !s.ext.projExtExpanded
						s.bumpExt()
						if s.ext.projExtExpanded {
							s.loadExtensionsForProject(proj.Path)
						}
					})
				})
			})

		})
		s.animatedDisclosure("proj-ext-body-"+proj.ID, expanded, s.reduceMotion, func() {
			ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
			bodyCol := ui.Column().Key("proj-ext-kind-host-"+proj.ID).Style(style.Width(style.Fill), style.Padding(12, 18), style.Gap(10))
			bodyCol.Children(func() {
				ui.Dynamic(func() {
					_ = rx.extRev.Get()
					_ = rx.language.Get()
					settingsGlassSegmented(s.pal, "proj-ext-kind-"+proj.ID, []string{
						fmt.Sprintf("%s (%d)", s.tr("Skills"), len(s.ext.state.Skills)),
						fmt.Sprintf("MCP (%d)", len(s.ext.state.MCPs)),
						fmt.Sprintf("%s (%d)", s.tr("Plugins"), len(s.ext.state.Plugins)),
						fmt.Sprintf("%s (%d)", s.tr("Hooks"), len(s.ext.state.Hooks)),
					}, kind, func(idx int) {
						s.ext.projExtKind = idx
						s.bumpExt()
					})
				})

				type ovEntry struct {
					key    string
					label  string
					kind   string
					global bool
					ovMap  map[string]bool
					origin domain.ExtensionOrigin
				}
				listStage := ui.Column().Key("proj-ext-list-" + proj.ID).Style(style.Width(style.Fill))
				s.applyTabContentReveal(listStage, "proj-ext-kind-anim-"+proj.ID, func() string {
					return strconv.Itoa(kind())
				}, kind, 190*time.Millisecond, 12, true, s.reduceMotion)
				listStage.Children(func() {
					ui.Dynamic(func() {
						_ = rx.language.Get()
						p := s.pal()
						selected := kind()
						projOv := s.ext.state.Settings.ProjectOverrides[projKey]
						var rows []ovEntry
						switch selected {
						case 0:
							for _, sk := range s.ext.state.Skills {
								rows = append(rows, ovEntry{sk.Key, sk.Name, "skill", sk.Enabled, projOv.Skills, sk.Origin})
							}
						case 1:
							for _, m := range s.ext.state.MCPs {
								rows = append(rows, ovEntry{m.Key, m.Config.ID, "mcp", m.Config.Enabled, projOv.MCPs, m.Config.Origin})
							}
						case 2:
							for _, pl := range s.ext.state.Plugins {
								rows = append(rows, ovEntry{pl.Key, pl.Name, "plugin", pl.Enabled, projOv.Plugins, pl.Origin})
							}
						case 3:
							for _, hk := range s.ext.state.Hooks {
								rows = append(rows, ovEntry{hk.Key, fmt.Sprintf("%s · %s", hk.Config.Event, hk.Config.Name), "hook", hk.Config.Enabled, projOv.Hooks, hk.Config.Origin})
							}
						}

						if len(rows) == 0 {
							ui.Text(s.trSig("No items in this category yet.")).Style(style.FontSize(12), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.Padding(6, 0))
							return
						}

						limit := min(len(rows), 25)
						for idx := 0; idx < limit; idx++ {
							r := rows[idx]
							mode := 0 // 0=Follow global, 1=Force enable, 2=Force disable
							if forced, ok := r.ovMap[r.key]; ok {
								if forced {
									mode = 1
								} else {
									mode = 2
								}
							}
							globalTag := s.tr("Off")
							if r.global {
								globalTag = s.tr("On")
							}
							ui.Row().Key("proj-ov-row-"+proj.ID+"-"+r.key).Style(style.Width(style.Fill), style.Padding(6, 0), style.Gap(10), style.Align(style.Center)).Children(func() {
								ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(6), style.Align(style.Center)).Children(func() {
									ui.Text(r.label).Style(style.FontSize(12.5), style.FontWeight(540), style.TextColor(func() style.Color { return s.pal().Text }), style.SingleLine(true))
									s.extensionOriginBadge(p, r.origin)
									ui.Textf("(%s: %s)", s.tr("Global"), globalTag).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.SingleLine(true))
								})
								settingsGlassSegmented(s.pal, "proj-ov-seg-"+proj.ID+"-"+r.key, []string{
									s.tr("Global"), s.tr("Enable"), s.tr("Disable"),
								}, func() int { return mode }, func(nextMode int) {
									s.setProjectExtensionOverride(proj.Path, r.kind, r.key, nextMode)
								})
							})
							if idx < limit-1 {
								ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(func() style.Color { return s.pal().BorderSubtle }))
							}
						}
						if len(rows) > limit {
							ui.Textf(s.tr("%d more items — manage globally in Extensions"), len(rows)-limit).
								Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
						}
					})
				})
			})
		})
	})
}

func clampInt(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}
