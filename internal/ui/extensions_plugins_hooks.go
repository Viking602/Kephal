package ui

import (
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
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
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.import", app.ImportPluginParams{
		SourceDir:   src,
		Origin:      domain.OriginKephal,
		IntoShared:  false,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.importPluginOpen = false
		s.ext.importPluginPath = ""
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
	src := strings.TrimSpace(s.ext.installPiPluginSource)
	if src == "" {
		s.pushWarningToast(s.trPair("Pi package source or local path is required", "请输入 Pi 插件源（npm:/git:/URL）或本地路径"))
		return
	}
	if s.writes == nil {
		return
	}
	s.ext.err = ""
	s.ext.saving = true
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.install_pi", app.InstallPiPluginParams{
		Source:      src,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.installPiPluginOpen = false
		s.ext.installPiPluginSource = ""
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
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.update_pi", app.UpdatePiPluginParams{
		Key:         item.Key,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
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
	s.ext.hostImporting[cand.Key] = true
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.import", app.ImportPluginParams{
		SourceDir:   cand.Path,
		Source:      cand.Source,
		Origin:      cand.Origin,
		IntoShared:  false,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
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
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.delete", app.DeletePluginParams{
		Key:         item.Key,
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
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
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.create_script", app.CreateScriptPluginParams{
		Name:        name,
		Description: strings.TrimSpace(s.ext.newScriptPluginDesc),
		Worktree:    s.activeExtensionsWorktree(),
		ProjectPath: s.activeExtensionsProjectPath(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.createScriptPluginOpen = false
		s.ext.newScriptPluginName = ""
		s.ext.newScriptPluginDesc = ""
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
	wt := s.activeExtensionsWorktree()
	proj := s.activeExtensionsProjectPath()
	go func() {
		var badges []domain.PluginBadge
		err := s.client.Call(s.ctx, "extensions.plugin.badges", "", app.PluginBadgesParams{
			Worktree:    wt,
			ProjectPath: proj,
		}, &badges)
		s.post(func() {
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
	go func() {
		var res domain.PluginInvokeResult
		err := s.client.Call(s.ctx, "extensions.plugin.invoke", "", params, &res)
		s.post(func() {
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
}

// --- Hook UI Actions ---

func (s *desktop) toggleHookEnabled(item domain.HookItem, on bool) {
	next := s.ext.state.Settings.Clone()
	if domain.IsAutoDiscoveredHookOrigin(item.Config.Origin) {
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
	if domain.IsAutoDiscoveredHookOrigin(item.Config.Origin) {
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
}

// setProjectNativeHooks switches importing of project-native hook files
// (.claude/settings*.json, .codex/hooks.json, .dimcode/hooks.json) on or off.
func (s *desktop) setProjectNativeHooks(on bool) {
	next := s.ext.state.Settings.Clone()
	next.ProjectNativeHooks = &on
	s.saveExtensionSettings(next, "")
}

// setHostLive switches following host CLI config live on or off.
func (s *desktop) setHostLive(on bool) {
	next := s.ext.state.Settings.Clone()
	next.HostLive = &on
	s.saveExtensionSettings(next, "")
}

// setHostLiveItem switches one Host Import candidate's live follow on or off
// (persisted in the Shared*Overrides map of its kind, keyed by candidate key).
func (s *desktop) setHostLiveItem(kind, key string, on bool) {
	next := s.ext.state.Settings.Clone()
	var m map[string]domain.ExtensionOverride
	switch kind {
	case "hook":
		m = next.SharedHookOverrides
	case "mcp":
		m = next.SharedMCPOverrides
	case "plugin":
		m = next.SharedPluginOverrides
	default:
		return
	}
	ov := m[key]
	ov.Disabled = !on
	if ov.Disabled || len(ov.Runtimes) > 0 {
		m[key] = ov
	} else {
		delete(m, key)
	}
	s.saveExtensionSettings(next, "")
}

// hostStateTransition animates Host Import state chips (200 ms).
var hostStateTransition = ui.ElementTransition{Duration: 200 * time.Millisecond, Ease: ui.CubicBezier(0.32, 0.72, 0, 1), Colors: true}

// hostItemControls renders a Host Import row's state (live / imported copy /
// not loaded, with the reason), its live-follow switch and the Import button.
func (s *desktop) hostItemControls(c *ui.Context, p palette, kind, key string, state domain.HostItemState, note string, imported, importing, canImport bool, onImport func()) {
	globalOn := s.ext.state.Settings.IsHostLiveEnabled()
	ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
		ui.Column(c).Gap(3).AlignItems(ui.End).MaxWidth(260).Children(func() {
			label, bg, fg := s.tr("Not loaded"), settingsGlassTint(p, 0.50, 0.38), p.TextMuted
			icon := kubai.CircleSlash()
			switch state {
			case domain.HostStateLive:
				label, bg, fg, icon = s.tr("Live"), p.AccentSurface, p.Accent, kubai.Zap()
			case domain.HostStateImported:
				label, bg, fg, icon = s.tr("Imported"), p.SuccessSurface, p.Success, kubai.Check()
			}
			ui.Row(c.Key("ext-host-state-"+key)).Padding(4, 10).Gap(4).Radius(999).Background(bg).Border(1, fg.Alpha(0.25)).
				Transition(hostStateTransition).Children(func() {
				ui.Icon(c, icon).FontSize(11).TextColor(fg)
				ui.Text(c, label).FontSize(11).FontWeight(560).TextColor(fg).SingleLine()
			})
			if note != "" {
				ui.Text(c.Key("ext-host-note-"+key), s.tr(note)).FontSize(10.5).TextColor(p.TextSubtle).MaxLines(2).Transition(hostStateTransition)
			}
		})
		if !imported && (state == domain.HostStateLive || note == "Switched off") {
			nebulaToggleSwitch(c, p, "ext-host-live-"+kind+"-"+key, s.tr("Follow live"), state == domain.HostStateLive, s.ext.saving || !globalOn, func(next bool) {
				s.setHostLiveItem(kind, key, next)
			})
		}
		if !imported && canImport {
			settingsGlassButton(c, p, "ext-imp-"+kind+"-"+key, s.tr("Import"), kubai.Download(), true, importing, false, onImport)
		}
	})
}

// hookScopeLabel returns a short label for a managed hook's project scope.
func (s *desktop) hookScopeLabel(projectPath string) string {
	pp := strings.TrimSpace(projectPath)
	if pp == "" {
		return s.tr("All projects")
	}
	return fmt.Sprintf(s.tr("Project: %s"), filepath.Base(pp))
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
	if s.ext.hookScopePath != "" {
		s.ext.hookScopeIdx = 1
	} else {
		s.ext.hookScopeIdx = 0
	}
}

func (s *desktop) saveHookForm() {
	s.ext.err = ""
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
	s.ext.hookTesting[key] = true
	wt := s.activeExtensionsWorktree()
	go func() {
		var res domain.HookTestResult
		err := s.client.Call(s.ctx, "extensions.test_hook", "", app.TestHookParams{
			Config:   cfg,
			Worktree: wt,
		}, &res)
		s.post(func() {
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

func (s *desktop) settingsPiInstallDrawer(c *ui.Context, p palette, host ui.Element, reduceMotion bool) {
	s.animatedDisclosureOn(c, host, "ext-install-pi-plugin-fold", s.ext.installPiPluginOpen, reduceMotion, func() {
		// Clear stale compatibility preview if user modified the source input.
		if curSrc := strings.TrimSpace(s.ext.installPiPluginSource); curSrc != s.ext.installPiCheckSource {
			s.ext.installPiCheckResult = nil
			s.ext.installPiCheckErr = ""
		}
		s.settingsFlatGroup(c, p, s.trPair("Install Pi plugin (0-intrusion private store)", "安装 Pi 插件（私有化 0 侵入）"), func() {
			ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
				ui.Text(c, s.trPair(
					"Install any Pi package or extension (npm:, git:, GitHub URL, or local .ts/.js/folder) strictly inside Kephal's isolated Pi store. Click Check compatibility first to preview OS/RPC/policy status before installing.",
					"支持通过 npm:、git:、GitHub 链接或本地 .ts/.js/目录安装任意 Pi 插件。安装前可先点击「检测兼容性」查看平台、无头 RPC 适配与策略检查结果，文件完全隔离在 Kephal 私有仓库内（0 侵入宿主 ~/.pi）。",
				)).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				glassFieldInput(c.Key("ext-install-pi-source"), p, &s.ext.installPiPluginSource, field.InputProps{
					Placeholder: "npm:@scope/pi-plugin  |  git:github.com/user/repo  |  /path/to/ext.ts",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Font(p.CodeFont).FontSize(12).OnSubmit(s.checkManualPiInstallCompat)
				if s.ext.installPiCheckErr != "" {
					ui.Row(c).FillWidth().Padding(8, 10).Gap(7).Radius(8).AlignItems(ui.Center).
						Background(p.DangerSurface.Alpha(0.55)).Border(1, p.Danger.Alpha(0.28)).Children(func() {
						ui.Icon(c, kubai.CircleAlert()).FontSize(13).TextColor(p.Danger).Shrink(0)
						ui.Text(c, s.trPair("Compatibility check failed: ", "兼容性检测失败：")+s.ext.installPiCheckErr).
							FontSize(11.5).TextColor(p.Danger).Grow(1).MinWidth(0)
					})
				}
				if s.ext.installPiCheckResult != nil {
					s.piCompatReportPanel(c, p, "manual-install", s.ext.installPiCheckResult.Compat, s.ext.installPiCheckResult)
				}
				hardBlocked := s.ext.installPiCheckResult != nil && s.ext.installPiCheckResult.Compat.HardBlocked
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
					ui.Text(c, s.trPair(
						"Stored strictly in Kephal's isolated pi-store; uninstalling never touches host Pi.",
						"严格隔离在 Kephal 私有 pi-store 目录中，卸载时绝不影响宿主 Pi。",
					)).FontSize(11.5).TextColor(p.TextSubtle)
					ui.Spacer(c)
					settingsGlassButton(c, p, "ext-install-pi-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.installPiPluginOpen = false
					})
					settingsGlassButton(c, p, "ext-install-pi-check", s.trPair("Check compatibility", "检测兼容性"), kubai.ShieldCheck(), false, s.ext.installPiCheckLoading, false, s.checkManualPiInstallCompat)
					installLbl := s.trPair("Install", "安装")
					if hardBlocked {
						installLbl = s.trPair("Blocked · Incompatible", "不可安装（不兼容）")
					} else if s.ext.installPiCheckResult != nil && s.ext.installPiCheckResult.Compat.Level == domain.PiCompatPartial {
						installLbl = s.trPair("Install with caveats", "了解风险并安装")
					}
					lobeBtn(c, p, "ext-install-pi-save", installLbl, btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.Download(),
						Loading:  s.ext.saving,
						Disabled: hardBlocked,
						Danger:   hardBlocked,
					}).OnClick(s.installPiPlugin)
				})
			})
		})
	})
}

func (s *desktop) settingsPluginsSection(c *ui.Context, p palette, host ui.Element, narrow bool) {
	reduceMotion := s.reduceMotion(c)
	s.settingsPiInstallDrawer(c, p, host, reduceMotion)

	s.animatedDisclosureOn(c, host, "ext-new-script-plugin-fold", s.ext.createScriptPluginOpen, reduceMotion, func() {
		s.settingsFlatGroup(c, p, s.tr("Create embedded JS/TS plugin (moejs)"), func() {
			ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
				ui.Text(c, s.tr("Scaffolds a sandboxed TypeScript plugin powered by MoeForge/moejs (pure-Go ES2024 + TypeScript, zero Node.js required) with a sample PreToolUse hook, /command, MCP tool, KV storage, and status badge.")).
					FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				ui.Row(c).FillWidth().Gap(10).Wrap().Children(func() {
					ui.Column(c).Grow(1).MinWidth(160).Gap(4).Children(func() {
						ui.Text(c, s.tr("Plugin name")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
						glassFieldInput(c.Key("ext-new-script-name"), p, &s.ext.newScriptPluginName, field.InputProps{
							Placeholder: "e.g. PR Guardian",
							Variant:     field.InputOutlined,
							Size:        ltheme.Small,
						}).FontSize(12.5)
					})
					ui.Column(c).Grow(2).MinWidth(200).Gap(4).Children(func() {
						ui.Text(c, s.tr("Description")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
						glassFieldInput(c.Key("ext-new-script-desc"), p, &s.ext.newScriptPluginDesc, field.InputProps{
							Placeholder: s.tr("Optional summary of what this plugin does"),
							Variant:     field.InputOutlined,
							Size:        ltheme.Small,
						}).FontSize(12.5)
					})
				})
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
					ui.Text(c, s.tr("Stored strictly inside Kephal's isolated plugin directory with capability-gated permissions.")).
						FontSize(11.5).TextColor(p.TextSubtle)
					ui.Spacer(c)
					settingsGlassButton(c, p, "ext-new-script-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.createScriptPluginOpen = false
					})
					lobeBtn(c, p, "ext-new-script-save", s.tr("Create plugin"), btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    kubai.Plus(),
						Loading: s.ext.saving,
					}).OnClick(s.createScriptPlugin)
				})
			})
		})
	})

	s.animatedDisclosureOn(c, host, "ext-imp-plugin-fold", s.ext.importPluginOpen, reduceMotion, func() {
		s.settingsFlatGroup(c, p, s.tr("Import local plugin folder"), func() {
			ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
				ui.Text(c, s.trPair(
					"Supports CLI plugin manifests (plugin.json / .claude-plugin / Pi package.json), standalone Pi .ts/.js extensions, and shared plugin folders. Bundled skills, MCP servers, and hooks unpack across connected agents while native Pi extensions mount privately.",
					"支持各类 CLI 插件清单（plugin.json / .claude-plugin / Pi package.json）、单文件 Pi .ts/.js 扩展及插件目录；内含的 Skill、MCP 与 Hook 会自动解包跨 Agent 复用，Pi 原生扩展则私有挂载。",
				)).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				glassFieldInput(c.Key("ext-imp-plugin-path"), p, &s.ext.importPluginPath, field.InputProps{
					Placeholder: "/path/to/my-plugin  or  /path/to/my-ext.ts",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Font(p.CodeFont).FontSize(12)
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
					isolatedHint := "Imported strictly into Kephal's isolated directory (0-intrusion on local standalone CLIs)."
					if s.isZH() {
						isolatedHint = "仅导入至 Kephal 独立目录内，0 侵入不影响本地独立 CLI。"
					}
					ui.Text(c, isolatedHint).FontSize(11.5).TextColor(p.TextSubtle)
					ui.Spacer(c)
					settingsGlassButton(c, p, "ext-imp-plugin-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.importPluginOpen = false
					})
					lobeBtn(c, p, "ext-imp-plugin-save", s.tr("Import"), btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    kubai.Download(),
						Loading: s.ext.saving,
					}).OnClick(s.importLocalPluginPath)
				})
			})
		})
	})

	var filtered []domain.PluginItem
	for _, pl := range s.ext.state.Plugins {
		if !s.pluginMatchesAgentFilter(pl) {
			continue
		}
		filtered = append(filtered, pl)
	}

	s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Plugins (%d)"), len(filtered)), func() {
		if len(filtered) == 0 {
			ui.Column(c).FillWidth().Padding(26, 18).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, kubai.Puzzle()).FontSize(20).TextColor(p.TextSubtle)
				if s.ext.agentFilterRT != "" && len(s.ext.state.Plugins) > 0 {
					ui.Text(c, fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					settingsGlassButton(c, p, "ext-plugin-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
						s.ext.agentFilterRT = ""
					})
				} else {
					ui.Text(c, s.tr("No plugins configured")).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					ui.Text(c, s.tr("Import a local plugin folder or pick installed plugins from Host Import. Skills, MCP, and hooks inside a plugin work across all connected agents.")).
						FontSize(12).TextColor(p.TextSubtle)
					settingsGlassButton(c, p, "ext-empty-open-pi-market", s.trPair("Browse Pi Plugin Marketplace", "浏览 Pi 插件市场"), kubai.Sparkles(), true, false, false, func() {
						s.openPiPluginsPage(2)
					})
				}
			})
			return
		}
		for idx, pl := range filtered {
			s.settingsPluginRow(c, p, pl, idx < len(filtered)-1, narrow)
		}
	})
}

func (s *desktop) settingsPluginRow(c *ui.Context, p palette, pl domain.PluginItem, dividerBelow, narrow bool) {
	expanded := s.ext.pluginExpanded[pl.Key]
	reduceMotion := s.reduceMotion(c)
	rowHost := ui.Column(c.Key("ext-plugin-row-" + pl.Key)).FillWidth()
	expProg := s.animatedDisclosureProgress(rowHost, "ext-plugin-fold-"+pl.Key, expanded, reduceMotion)
	rowHost.Children(func() {
		row := ui.Row(c).FillWidth().Padding(12, 16).Gap(12).AlignItems(ui.Center)
		if narrow {
			row.Wrap()
		}
		row.Children(func() {
			expBtn := ui.ButtonBase(c.Key("ext-plugin-exp-"+pl.Key)).Label(pl.Name).
				Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer)
			if expBtn.Hovered() {
				expBtn.Background(settingsGlassHoverBg(p))
			}
			expBtn.Children(func() {
				ui.Icon(c, kubai.ChevronRight()).FontSize(13).TextColor(p.IconMuted).Rotate(90 * expProg)
			}).OnClick(func() {
				if s.ext.pluginExpanded == nil {
					s.ext.pluginExpanded = map[string]bool{}
				}
				s.ext.pluginExpanded[pl.Key] = !expanded
			})

			ui.Column(c).Grow(1).MinWidth(180).Gap(4).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					nameCol := p.Text
					if !pl.Enabled {
						nameCol = p.TextMuted
					}
					ui.Text(c, pl.Name).FontSize(13).FontWeight(600).TextColor(nameCol).SingleLine()
					if pl.Version != "" {
						ui.Text(c, "v"+strings.TrimPrefix(pl.Version, "v")).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					}
					s.extensionOriginBadge(c, p, pl.Origin)
					if pl.Script != nil {
						ui.Row(c).Padding(1.5, 6.5).Radius(999).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
							ui.Text(c, "moejs · JS/TS").Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
						})
					}
					if pl.Format == domain.PluginFormatPi || len(pl.PiNativeExtra) > 0 {
						spec := agentColors("pi", p.Dark)
						ui.Row(c).Padding(1.5, 6.5).Radius(999).Background(spec.Acc2.Alpha(0.14)).Border(1, spec.Acc2.Alpha(0.32)).Children(func() {
							ui.Text(c, s.trPair("Pi · 0-intrusion", "Pi 插件 · 0 侵入")).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(spec.Acc).SingleLine()
						})
						if pl.PiCompat != nil {
							s.piCompatBadge(c, p, *pl.PiCompat)
						}
					}
					if len(pl.ClaudeNativeExtra) > 0 {
						ui.Row(c).Padding(1.5, 6.5).Radius(999).Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.24)).Children(func() {
							ui.Text(c, s.tr("Claude native extras")).FontSize(10.5).FontWeight(560).TextColor(p.Warning).SingleLine()
						})
					}
				})
				if pl.Description != "" {
					ui.Text(c, pl.Description).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted).MaxLines(2)
				}
				if pl.Script != nil {
					ui.Text(c, fmt.Sprintf(s.tr("%d commands · %d tools · %d hooks · %d skills · %d MCP"),
						len(pl.ScriptCommands), len(pl.ScriptTools), len(pl.HookEvents), len(pl.SkillNames), len(pl.MCPIDs))).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
				} else if len(pl.PiNativeExtra) > 0 {
					summaryLine := fmt.Sprintf("Pi: %s · %s",
						strings.Join(pl.PiNativeExtra, ", "),
						fmt.Sprintf(s.tr("%d skills · %d MCP · %d hook events"), len(pl.SkillNames), len(pl.MCPIDs), len(pl.HookEvents)))
					ui.Text(c, summaryLine).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
				} else {
					ui.Text(c, fmt.Sprintf(s.tr("%d skills · %d MCP · %d hook events"),
						len(pl.SkillNames), len(pl.MCPIDs), len(pl.HookEvents))).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
				}
				if pl.ScriptError != "" {
					ui.Text(c, pl.ScriptError).Font(p.CodeFont).FontSize(11).TextColor(p.Danger).MaxLines(2)
				}
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if pl.Script != nil && pl.Enabled {
					reloadKey := "reload:" + strings.ToLower(pl.ID)
					settingsGlassButton(c, p, "ext-plugin-reload-"+pl.Key, s.tr("Reload"), kubai.RefreshCw(), false, s.ext.pluginInvoking[reloadKey], false, func() {
						s.reloadScriptPlugin(pl)
					})
				}
				if pl.Format == domain.PluginFormatPi && pl.Source != "" && pl.Enabled {
					settingsGlassButton(c, p, "ext-plugin-update-pi-"+pl.Key, s.trPair("Update", "更新"), kubai.RefreshCw(), false, s.ext.piPluginUpdating[pl.Key], false, func() {
						s.updatePiPlugin(pl)
					})
				}
				if pl.Enabled {
					s.agentScopeSelector(c, p, "pl-"+pl.Key, pl.Runtimes, nil, func(rt string) {
						s.togglePluginRuntime(pl, rt)
					}, func() {
						s.resetPluginRuntimes(pl)
					})
				}
				if !domain.IsAutoDiscoveredOrigin(pl.Origin) {
					delBtn := ui.ButtonBase(c.Key("ext-plugin-del-"+pl.Key)).Label(s.tr("Remove")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if delBtn.Hovered() {
						delBtn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.3))
					} else {
						delBtn.Border(1, ui.Transparent)
					}
					delBtn.Children(func() {
						col := p.IconMuted
						if delBtn.Hovered() {
							col = p.Danger
						}
						ui.Icon(c, kubai.Trash2()).FontSize(13).TextColor(col)
					}).OnClick(func() {
						s.deleteManagedPlugin(pl)
					})
				}
				nebulaToggleSwitch(c, p, "ext-plugin-sw-"+pl.Key, pl.Name, pl.Enabled, s.ext.saving, func(next bool) {
					s.togglePluginEnabled(pl, next)
				})
			})
		})

		s.animatedDisclosureBody(c, rowHost, "ext-plugin-det-"+pl.Key, expanded, expProg, func() {
			ui.Column(c).FillWidth().Padding(0, 16, 12, 48).Gap(6).Children(func() {
				ui.Text(c, pl.Path).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
				if pl.Source != "" {
					ui.Text(c, s.trPair("Source: ", "安装源: ")+pl.Source).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine()
				}
				if len(pl.SkillNames) > 0 {
					s.pluginDetailPills(c, p, s.tr("Skills"), pl.SkillNames)
				}
				if len(pl.MCPIDs) > 0 {
					s.pluginDetailPills(c, p, "MCP", pl.MCPIDs)
				}
				if len(pl.HookEvents) > 0 {
					evs := make([]string, len(pl.HookEvents))
					for i, ev := range pl.HookEvents {
						evs[i] = string(ev)
					}
					s.pluginDetailPills(c, p, s.tr("Hooks"), evs)
				}
				if len(pl.PiNativeExtra) > 0 {
					s.pluginDetailPills(c, p, s.trPair("Pi native passthrough", "Pi 原生隔离挂载"), pl.PiNativeExtra)
				}
				if pl.PiCompat != nil {
					s.piCompatReportPanel(c, p, "installed-"+pl.Key, *pl.PiCompat, nil)
				}
				if len(pl.ClaudeNativeExtra) > 0 {
					s.pluginDetailPills(c, p, s.tr("Claude native passthrough"), pl.ClaudeNativeExtra)
				}
				if pl.Script != nil {
					s.settingsScriptPluginDetails(c, p, pl)
				}
			})
		})

		if dividerBelow {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		}
	})
}

func (s *desktop) pluginDetailPills(c *ui.Context, p palette, label string, items []string) {
	ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
		ui.Text(c, label+":").FontSize(11).FontWeight(580).TextColor(p.TextMuted).Shrink(0)
		for _, it := range items {
			ui.Row(c).Padding(2, 7).Radius(6).Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle).Children(func() {
				ui.Text(c, it).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
			})
		}
	})
}

func (s *desktop) settingsScriptPluginDetails(c *ui.Context, p palette, pl domain.PluginItem) {
	idKey := strings.ToLower(strings.TrimSpace(pl.ID))
	running := s.ext.pluginInvoking[idKey]
	lastRes, hasRes := s.ext.pluginResults[idKey]

	ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
		ui.Text(c, s.tr("Entry")+":").FontSize(11).FontWeight(580).TextColor(p.TextMuted).Shrink(0)
		ui.Text(c, pl.Script.Entry).Font(p.CodeFont).FontSize(11).TextColor(p.Text).SingleLine()
		ui.Text(c, fmt.Sprintf("%dMB · %dms", pl.Script.MemoryLimitMB, pl.Script.TimeoutMs)).
			Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
	})
	if len(pl.Script.Permissions) > 0 {
		s.pluginDetailPills(c, p, s.tr("Permissions"), pl.Script.Permissions)
	}

	if len(pl.ScriptCommands) > 0 {
		ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
			ui.Text(c, s.tr("Commands")+":").FontSize(11).FontWeight(580).TextColor(p.TextMuted).Shrink(0)
			for _, cmdItem := range pl.ScriptCommands {
				cmd := cmdItem
				btn := ui.ButtonBase(c.Key("ext-pl-run-cmd-"+pl.Key+"-"+cmd.Name)).Label("/"+cmd.Name).
					Height(23).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).
					Disabled(!pl.Enabled || running).Cursor(ui.CursorPointer).Transition(p.Transition).
					Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28))
				if btn.Hovered() && pl.Enabled && !running {
					btn.BorderColor(p.Accent)
				}
				btn.Children(func() {
					ui.Icon(c, kubai.Zap()).FontSize(10.5).TextColor(p.Accent).Shrink(0)
					ui.Text(c, "/"+cmd.Name).Font(p.CodeFont).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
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
		ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
			ui.Text(c, s.tr("MCP Tools")+":").FontSize(11).FontWeight(580).TextColor(p.TextMuted).Shrink(0)
			for _, toolItem := range pl.ScriptTools {
				tool := toolItem
				btn := ui.ButtonBase(c.Key("ext-pl-run-tool-"+pl.Key+"-"+tool.Name)).Label("plugin_"+tool.Name).
					Height(23).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).
					Disabled(!pl.Enabled || running).Cursor(ui.CursorPointer).Transition(p.Transition).
					Background(settingsGlassTint(p, 0.46, 0.36)).Border(1, p.BorderSubtle)
				if btn.Hovered() && pl.Enabled && !running {
					btn.BorderColor(p.BorderStrong)
				}
				btn.Children(func() {
					ui.Icon(c, kubai.Zap()).FontSize(10.5).TextColor(p.IconMuted).Shrink(0)
					ui.Text(c, "plugin_"+tool.Name).Font(p.CodeFont).FontSize(10.5).TextColor(p.Text).SingleLine()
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
		ui.Text(c, resTxt).Font(p.CodeFont).FontSize(11).TextColor(resCol).MaxLines(3)
	}

	logsOpen := s.ext.pluginLogsOpen[idKey]
	logs := s.ext.pluginLogs[idKey]
	ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
		lbl := fmt.Sprintf("%s (%d)", s.tr("Console logs"), len(logs))
		settingsGlassButton(c, p, "ext-pl-logs-toggle-"+pl.Key, lbl, kubai.Terminal(), false, false, false, func() {
			if s.ext.pluginLogsOpen == nil {
				s.ext.pluginLogsOpen = map[string]bool{}
			}
			next := !logsOpen
			s.ext.pluginLogsOpen[idKey] = next
			if next {
				s.loadPluginLogs(pl.ID, false)
			}
		})
		if logsOpen && len(logs) > 0 {
			settingsGlassButton(c, p, "ext-pl-logs-clear-"+pl.Key, s.tr("Clear"), kubai.X(), false, false, false, func() {
				s.loadPluginLogs(pl.ID, true)
			})
		}
	})
	if logsOpen {
		ui.Column(c).FillWidth().Padding(8, 10).Radius(8).Gap(3).
			Background(settingsGlassTint(p, 0.36, 0.32)).Border(1, p.BorderSubtle).Children(func() {
			if len(logs) == 0 {
				ui.Text(c, s.tr("No console logs captured yet.")).FontSize(11).TextColor(p.TextSubtle)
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
				ui.Text(c, line).Font(p.CodeFont).FontSize(10.5).TextColor(fg).MaxLines(2)
			}
		})
	}
}

// --- Hooks Sub-Tab UI ---

func (s *desktop) settingsHooksSection(c *ui.Context, p palette, host ui.Element, narrow bool) {
	reduceMotion := s.reduceMotion(c)
	s.animatedDisclosureOn(c, host, "ext-hook-form-fold", s.ext.hookFormOpen, reduceMotion, func() {
		s.settingsHookFormCard(c, p)
	})

	var filtered []domain.HookItem
	for _, item := range s.ext.state.Hooks {
		if !s.hookMatchesAgentFilter(item) {
			continue
		}
		filtered = append(filtered, item)
	}

	s.settingsHookSourcesGroup(c, p, narrow)
	if s.ext.agentFilterRT != "" {
		s.settingsActiveHooksGroup(c, p, s.ext.agentFilterRT)
	}

	s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Lifecycle hooks (%d)"), len(filtered)), func() {
		if len(filtered) == 0 {
			ui.Column(c).FillWidth().Padding(26, 18).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, kubai.Webhook()).FontSize(20).TextColor(p.TextSubtle)
				if s.ext.agentFilterRT != "" && len(s.ext.state.Hooks) > 0 {
					ui.Text(c, fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					settingsGlassButton(c, p, "ext-hook-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
						s.ext.agentFilterRT = ""
					})
				} else {
					ui.Text(c, s.tr("No lifecycle hooks configured")).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					ui.Text(c, s.tr("Add a cross-agent hook (unified via kephal hook-shim) or import existing hooks from Host Import.")).
						FontSize(12).TextColor(p.TextSubtle)
				}
			})
			return
		}
		for idx, item := range filtered {
			s.settingsHookRow(c, p, item, idx < len(filtered)-1, narrow)
		}
	})
}

func (s *desktop) settingsHookRow(c *ui.Context, p palette, item domain.HookItem, dividerBelow, narrow bool) {
	hk := item.Config
	testKey := strings.ToLower(hk.ID)
	testingNow := s.ext.hookTesting[testKey]
	testRes, hasTest := s.ext.hookTests[testKey]

	ui.Column(c.Key("ext-hook-row-" + item.Key)).FillWidth().Children(func() {
		row := ui.Row(c).FillWidth().Padding(12, 16).Gap(12).AlignItems(ui.Center)
		if narrow {
			row.Wrap()
		}
		row.Children(func() {
			ui.Column(c).Grow(1).MinWidth(180).Gap(4).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Row(c).Padding(1.5, 7).Radius(6).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
						ui.Text(c, string(hk.Event)).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
					})
					nameCol := p.Text
					if !hk.Enabled {
						nameCol = p.TextMuted
					}
					ui.Text(c, hk.Name).FontSize(13).FontWeight(580).TextColor(nameCol).SingleLine()
					modeLbl := s.tr("Cross-agent shim")
					if hk.Mode == domain.HookModeNative {
						modeLbl = s.tr("Native")
					}
					ui.Row(c).Padding(1.5, 6).Radius(5).Background(settingsGlassTint(p, 0.45, 0.36)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, modeLbl).FontSize(10.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
					})
					if hk.Matcher != "" {
						ui.Row(c).Padding(1.5, 6).Radius(5).Background(settingsGlassTint(p, 0.42, 0.32)).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, "matcher: "+hk.Matcher).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
					}
					s.extensionOriginBadge(c, p, hk.Origin)
					if !domain.IsAutoDiscoveredHookOrigin(hk.Origin) && hk.ProjectPath != "" {
						ui.Row(c).Padding(1.5, 6).Radius(5).Background(settingsGlassTint(p, 0.42, 0.32)).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, s.hookScopeLabel(hk.ProjectPath)).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
					}
				})
				ui.Text(c, hk.Command).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
				if hk.SourcePath != "" && domain.IsAutoDiscoveredHookOrigin(hk.Origin) {
					ui.Text(c, hk.SourcePath).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
				}
				if hasTest {
					switch {
					case testRes.Error != "":
						ui.Text(c, testRes.Error).FontSize(11).TextColor(p.Danger).MaxLines(2)
					case testRes.Blocked:
						msg := fmt.Sprintf(s.tr("Blocked (exit 2) · %dms"), testRes.LatencyMs)
						if testRes.Stderr != "" {
							msg += " · " + testRes.Stderr
						}
						ui.Text(c, msg).FontSize(11).FontWeight(540).TextColor(p.Warning).MaxLines(2)
					case testRes.OK:
						msg := fmt.Sprintf(s.tr("Allowed (exit 0) · %dms"), testRes.LatencyMs)
						if testRes.Stdout != "" {
							msg += " · " + testRes.Stdout
						}
						ui.Text(c, msg).FontSize(11).FontWeight(540).TextColor(p.Success).MaxLines(2)
					default:
						ui.Text(c, fmt.Sprintf("exit %d · %s", testRes.ExitCode, testRes.Stderr)).FontSize(11).TextColor(p.Danger).MaxLines(2)
					}
				}
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if boundRT := domain.RuntimeBoundOrigin(hk.Origin); boundRT != "" {
					ui.Row(c).Height(26).Padding(0, 9).Radius(7).AlignItems(ui.Center).Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, fmt.Sprintf(s.tr("Only %s"), runtimeShortName(boundRT))).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
					})
				} else if hk.Enabled {
					s.agentScopeSelector(c, p, "hk-"+item.Key, hk.Runtimes, func(rt string) bool {
						return domain.HookEventSupportsRuntime(hk.Event, rt)
					}, func(rt string) {
						s.toggleHookRuntime(item, rt)
					}, func() {
						s.resetHookRuntimes(item)
					})
				}

				settingsGlassButton(c, p, "ext-hk-test-"+item.Key, s.tr("Test"), kubai.Zap(), false, testingNow, false, func() {
					s.testHookItem(hk)
				})

				if !domain.IsAutoDiscoveredHookOrigin(hk.Origin) {
					editBtn := ui.ButtonBase(c.Key("ext-hk-edit-"+item.Key)).Label(s.tr("Edit")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if editBtn.Hovered() {
						editBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					} else {
						editBtn.Border(1, ui.Transparent)
					}
					editBtn.Children(func() {
						ui.Icon(c, kubai.Sliders()).FontSize(13).TextColor(p.IconMuted)
					}).OnClick(func() {
						s.openHookFormForEdit(hk)
					})

					delBtn := ui.ButtonBase(c.Key("ext-hk-del-"+item.Key)).Label(s.tr("Remove")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if delBtn.Hovered() {
						delBtn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.3))
					} else {
						delBtn.Border(1, ui.Transparent)
					}
					delBtn.Children(func() {
						col := p.IconMuted
						if delBtn.Hovered() {
							col = p.Danger
						}
						ui.Icon(c, kubai.Trash2()).FontSize(13).TextColor(col)
					}).OnClick(func() {
						s.deleteManagedHook(hk.ID)
					})
				}

				nebulaToggleSwitch(c, p, "ext-hk-sw-"+item.Key, hk.Name, hk.Enabled, s.ext.saving, func(next bool) {
					s.toggleHookEnabled(item, next)
				})
			})
		})
		if dividerBelow {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		}
	})
}

func (s *desktop) settingsHookFormCard(c *ui.Context, p palette) {
	title := s.tr("Add lifecycle hook")
	if s.ext.hookEditingID != "" {
		title = fmt.Sprintf(s.tr("Edit hook · %s"), s.ext.hookEditingID)
	}
	events := domain.SupportedHookEvents()
	s.settingsFlatGroup(c, p, title, func() {
		ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
			ui.Column(c).FillWidth().Gap(5).Children(func() {
				ui.Text(c, s.tr("Lifecycle event")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
				ui.Row(c).FillWidth().Gap(5).Wrap().Children(func() {
					for i, ev := range events {
						idx := i
						active := s.ext.hookEventIdx == idx
						btn := ui.ButtonBase(c.Key("ext-hk-ev-"+string(ev))).Label(string(ev)).
							Height(24).Padding(0, 9).Radius(999).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if active {
							btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35))
						} else if btn.Hovered() {
							btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
						} else {
							btn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
						}
						col := p.TextMuted
						if active {
							col = p.Accent
						}
						btn.Children(func() {
							ui.Text(c, string(ev)).Font(p.CodeFont).FontSize(11).FontWeight(560).TextColor(col).SingleLine()
						}).OnClick(func() {
							s.ext.hookEventIdx = idx
						})
					}
				})
			})

			ui.Row(c).FillWidth().Gap(10).Wrap().Children(func() {
				ui.Column(c).Grow(1).MinWidth(160).Gap(4).Children(func() {
					ui.Text(c, s.tr("Hook name")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					glassFieldInput(c.Key("ext-hk-name"), p, &s.ext.hookName, field.InputProps{
						Placeholder: "e.g. safety-guard",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).FontSize(12.5)
				})
				ui.Column(c).Grow(1).MinWidth(160).Gap(4).Children(func() {
					ui.Text(c, s.tr("Tool / source matcher (optional)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					glassFieldInput(c.Key("ext-hk-matcher"), p, &s.ext.hookMatcher, field.InputProps{
						Placeholder: "e.g. Bash|run_command or *",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).Font(p.CodeFont).FontSize(12)
				})
				ui.Column(c).Width(96).Shrink(0).Gap(4).Children(func() {
					ui.Text(c, s.tr("Timeout (s)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					glassFieldInput(c.Key("ext-hk-timeout"), p, &s.ext.hookTimeout, field.InputProps{
						Placeholder: "30",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).Font(p.CodeFont).FontSize(12)
				})
			})

			ui.Column(c).FillWidth().Gap(4).Children(func() {
				ui.Text(c, s.tr("Shell command")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
				glassFieldInput(c.Key("ext-hk-cmd"), p, &s.ext.hookCommand, field.InputProps{
					Placeholder: "e.g. ./scripts/check.sh (exit 0=allow, exit 2=block)",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Font(p.CodeFont).FontSize(12)
				ui.Text(c, s.tr("Unified shim injects KEPHAL_RUNTIME, KEPHAL_HOOK_EVENT, KEPHAL_TOOL_NAME, KEPHAL_CWD, and translates exit 2 into each agent's native block response.")).
					FontSize(11).LineHeight(1.4).TextColor(p.TextSubtle)
			})

			scopeProject := firstNonEmptyStr(s.ext.hookScopePath, s.activeExtensionsProjectPath())
			if scopeProject != "" {
				ui.Column(c).FillWidth().Gap(5).Children(func() {
					ui.Text(c, s.tr("Scope")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					settingsGlassSegmented(c, p, "ext-hk-scope", []string{
						s.tr("All projects"), s.hookScopeLabel(scopeProject),
					}, clampInt(s.ext.hookScopeIdx, 0, 1), func(idx int) {
						s.ext.hookScopeIdx = idx
						if idx == 1 && s.ext.hookScopePath == "" {
							s.ext.hookScopePath = scopeProject
						}
					})
				})
			}

			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
				settingsGlassSegmented(c, p, "ext-hk-mode", []string{
					s.tr("Cross-agent shim (Recommended)"), s.tr("Native raw command"),
				}, s.ext.hookModeIdx, func(idx int) {
					s.ext.hookModeIdx = idx
				})
				ui.Spacer(c)
				settingsGlassButton(c, p, "ext-hk-cancel", s.tr("Cancel"), nil, false, false, false, func() {
					s.ext.hookFormOpen = false
				})
				lobeBtn(c, p, "ext-hk-save", s.tr("Save"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Check(),
					Loading: s.ext.saving,
				}).OnClick(s.saveHookForm)
			})
		})
	})
}

// settingsHookSourcesGroup explains how the hook set reaches each agent and
// holds the project-native hook import switch.
func (s *desktop) settingsHookSourcesGroup(c *ui.Context, p palette, narrow bool) {
	settings := s.ext.state.Settings
	s.settingsFlatGroup(c, p, s.tr("Hook enforcement"), func() {
		ui.Column(c).FillWidth().Padding(12, 16).Gap(8).Children(func() {
			ui.Text(c, s.tr("Kephal writes this hook set into every agent's isolated profile at launch, in each agent's native format. Agents cannot turn these hooks off from their own config; only an administrator's managed policy ranks higher.")).
				FontSize(11.5).LineHeight(1.45).TextColor(p.TextSubtle)
			row := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center)
			if narrow {
				row.Wrap()
			}
			row.Children(func() {
				ui.Column(c).Grow(1).MinWidth(180).Gap(3).Children(func() {
					ui.Text(c, s.tr("Honor project hook files")).FontSize(13).FontWeight(580).TextColor(p.Text)
					ui.Text(c, s.tr("Import hooks from the project's .claude/settings.json, .claude/settings.local.json (Claude), .codex/hooks.json (Codex) and .dimcode/hooks.json (Dim) so project guards keep working. AGY and Pi: not supported (no project hook file).")).
						FontSize(11).LineHeight(1.4).TextColor(p.TextSubtle)
				})
				nebulaToggleSwitch(c, p, "ext-hk-project-native", s.tr("Honor project hook files"), settings.IsProjectNativeHooksEnabled(), s.ext.saving, func(next bool) {
					s.setProjectNativeHooks(next)
				})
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
func (s *desktop) settingsActiveHooksGroup(c *ui.Context, p palette, rt string) {
	sum := s.ext.state.Summaries[rt]
	title := fmt.Sprintf(s.tr("Active hooks for %s sessions (%d)"), runtimeShortName(rt), len(sum.ActiveHooks))
	s.settingsFlatGroup(c, p, title, func() {
		ui.Column(c).FillWidth().Padding(8, 16).Gap(6).Children(func() {
			if len(sum.ActiveMCPs) > 0 {
				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, s.tr("MCP servers:")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					for _, am := range sum.ActiveMCPs {
						ui.Row(c.Key("ext-mcp-active-"+rt+"-"+am.Key)).Padding(1.5, 6).Radius(5).Gap(4).AlignItems(ui.Center).
							Background(settingsGlassTint(p, 0.45, 0.36)).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, am.ID).Font(p.CodeFont).FontSize(10.5).TextColor(p.Text).SingleLine()
							ui.Text(c, s.hookSourceLabel(am.Source)).FontSize(10).TextColor(p.TextSubtle).SingleLine()
						})
					}
				})
			}
			if len(sum.ActiveHooks) == 0 {
				ui.Text(c, s.tr("No hooks are active. Built-in hook features (such as Claude's /goal) stay available.")).
					FontSize(11.5).TextColor(p.TextSubtle)
				return
			}
			for _, ah := range sum.ActiveHooks {
				ui.Row(c.Key("ext-hk-active-" + rt + "-" + ah.Key)).FillWidth().Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Row(c).Padding(1.5, 7).Radius(6).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
						ui.Text(c, string(ah.Event)).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
					})
					ui.Text(c, ah.Name).FontSize(12).FontWeight(560).TextColor(p.Text).SingleLine()
					ui.Row(c).Padding(1.5, 6).Radius(5).Background(settingsGlassTint(p, 0.45, 0.36)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, s.hookSourceLabel(ah.Source)).FontSize(10.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
					})
					if ah.Matcher != "" {
						ui.Text(c, "matcher: "+ah.Matcher).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
					if ah.SourcePath != "" {
						ui.Text(c, ah.SourcePath).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
				})
			}
		})
	})
}

// --- Host Import: Plugins & Hooks Lists ---

func (s *desktop) settingsHostPluginsList(c *ui.Context, p palette, q string, matchesSource func(domain.ExtensionOrigin) bool) {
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
	s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Host CLI plugins (%d)"), len(list)), func() {
		if len(list) == 0 {
			ui.Row(c).FillWidth().Padding(20, 16).Justify(ui.Center).Children(func() {
				ui.Text(c, s.tr("No host CLI plugins found")).FontSize(12.5).TextColor(p.TextSubtle)
			})
			return
		}
		for idx, cand := range list {
			item := cand
			ui.Column(c.Key("ext-host-pl-" + item.Key)).FillWidth().Children(func() {
				ui.Row(c).FillWidth().Padding(10, 16).Gap(12).AlignItems(ui.Center).Children(func() {
					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
							ui.Text(c, item.Name).FontSize(13).FontWeight(580).TextColor(p.Text).SingleLine()
							if item.Version != "" {
								ui.Text(c, "v"+strings.TrimPrefix(item.Version, "v")).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
							}
							s.extensionOriginBadge(c, p, item.Origin)
						})
						if item.Description != "" {
							ui.Text(c, item.Description).FontSize(11.5).TextColor(p.TextMuted).MaxLines(2)
						}
						metaLine := fmt.Sprintf(s.tr("%d skills · %d MCP · %d hooks"), item.SkillCount, item.MCPCount, item.HookCount)
						if len(item.PiNativeExtra) > 0 {
							metaLine = "Pi: " + strings.Join(item.PiNativeExtra, ", ") + " · " + metaLine
						}
						if item.Source != "" {
							metaLine += " · " + item.Source
						}
						ui.Text(c, metaLine).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					})
					s.hostItemControls(c, p, "plugin", item.Key, item.State, item.StateNote, item.Imported, s.ext.hostImporting[item.Key], strings.TrimSpace(item.Path) != "", func() {
						s.importHostPluginCandidate(item)
					})
				})
				if idx < len(list)-1 {
					ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
				}
			})
		}
	})
}

func (s *desktop) settingsHostHooksList(c *ui.Context, p palette, q string, matchesSource func(domain.ExtensionOrigin) bool) {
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
	s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Host CLI hooks (%d)"), len(list)), func() {
		ui.Text(c, s.tr("Live hooks run through kephal hook-shim and receive the DAG \"extra\" payload field. Imported copies run as native commands and do not.")).
			FontSize(11).LineHeight(1.4).TextColor(p.TextSubtle).Padding(8, 16, 0, 16)
		if len(list) == 0 {
			ui.Row(c).FillWidth().Padding(20, 16).Justify(ui.Center).Children(func() {
				ui.Text(c, s.tr("No host CLI hooks found")).FontSize(12.5).TextColor(p.TextSubtle)
			})
			return
		}
		limit := min(len(list), 50)
		for idx := 0; idx < limit; idx++ {
			item := list[idx]
			ui.Column(c.Key("ext-host-hk-" + item.Key)).FillWidth().Children(func() {
				ui.Row(c).FillWidth().Padding(10, 16).Gap(12).AlignItems(ui.Center).Children(func() {
					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
							ui.Row(c).Padding(1.5, 6.5).Radius(6).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
								ui.Text(c, string(item.Config.Event)).Font(p.CodeFont).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
							})
							s.extensionOriginBadge(c, p, item.Config.Origin)
							if item.Config.Matcher != "" {
								ui.Text(c, "matcher: "+item.Config.Matcher).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							}
						})
						ui.Text(c, item.Config.Command).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine()
					})
					s.hostItemControls(c, p, "hook", item.Key, item.State, item.StateNote, item.Imported, s.ext.saving, true, func() {
						s.importHostHookCandidate(item)
					})
				})
				if idx < limit-1 || len(list) > limit {
					ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
				}
			})
		}
		if len(list) > limit {
			ui.Row(c).FillWidth().Padding(10, 16).Justify(ui.Center).Children(func() {
				ui.Text(c, fmt.Sprintf(s.tr("%d more items — type to filter"), len(list)-limit)).FontSize(11.5).TextColor(p.TextSubtle)
			})
		}
	})
}

// --- Project-Level Extension Overrides Section (Settings -> Projects Tab 5) ---

func (s *desktop) settingsProjectExtensionsSection(c *ui.Context, p palette, proj domain.Project) {
	s.ensureExtensionsInit()
	projKey := extensions.ProjectOverrideKey(proj.Path)
	projOv := s.ext.state.Settings.ProjectOverrides[projKey]
	ovCount := projOv.OverrideCount()

	s.settingsBoxGroup(c, p, s.tr("Project extension overrides"), func() {
		// Summary & toggle header row
		ui.Row(c).FillWidth().Padding(12, 18).Gap(12).AlignItems(ui.Center).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				statusTxt := s.tr("Following global extension defaults")
				if ovCount > 0 {
					statusTxt = fmt.Sprintf(s.tr("%d project-specific override(s) active"), ovCount)
				}
				ui.Text(c, statusTxt).FontSize(13).FontWeight(560).TextColor(p.Text)
				ui.Text(c, s.tr("Override individual skills, MCP servers, plugins, or hooks for this repository and all its worktrees without changing global defaults.")).
					FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted)
			})
			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
				if ovCount > 0 {
					settingsGlassButton(c, p, "proj-ext-reset-"+proj.ID, s.tr("Reset overrides"), kubai.RotateCcw(), false, s.ext.saving, false, func() {
						s.resetProjectExtensionOverrides(proj.Path)
					})
				}
				expLbl := s.tr("Configure")
				if s.ext.projExtExpanded {
					expLbl = s.tr("Hide")
				}
				settingsGlassButton(c, p, "proj-ext-toggle-"+proj.ID, expLbl, kubai.Blocks(), false, false, false, func() {
					s.ext.projExtExpanded = !s.ext.projExtExpanded
					if s.ext.projExtExpanded {
						s.loadExtensionsForProject(proj.Path)
					}
				})
			})
		})

		reduceMotion := s.reduceMotion(c)
		s.animatedDisclosure(c, "proj-ext-body-"+proj.ID, s.ext.projExtExpanded, reduceMotion, func() {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
			bodyCol := ui.Column(c.Key("proj-ext-kind-host-"+proj.ID)).FillWidth().Padding(12, 18).Gap(10)
			kindProg, kindDir := s.localRevealAnim(c, bodyCol, "proj-ext-kind-anim", fmt.Sprintf("k:%d", s.ext.projExtKind), s.ext.projExtKind, 190*time.Millisecond, reduceMotion)
			bodyCol.Children(func() {
				settingsGlassSegmented(c, p, "proj-ext-kind-"+proj.ID, []string{
					fmt.Sprintf("%s (%d)", s.tr("Skills"), len(s.ext.state.Skills)),
					fmt.Sprintf("MCP (%d)", len(s.ext.state.MCPs)),
					fmt.Sprintf("%s (%d)", s.tr("Plugins"), len(s.ext.state.Plugins)),
					fmt.Sprintf("%s (%d)", s.tr("Hooks"), len(s.ext.state.Hooks)),
				}, s.ext.projExtKind, func(idx int) {
					s.ext.projExtKind = idx
				})

				type ovEntry struct {
					key    string
					label  string
					kind   string
					global bool
					ovMap  map[string]bool
					origin domain.ExtensionOrigin
				}
				var rows []ovEntry
				switch s.ext.projExtKind {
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

				listStage := ui.Column(c.Key(fmt.Sprintf("proj-ext-list-%s-%d", proj.ID, s.ext.projExtKind))).FillWidth()
				if kindProg < 0.999 {
					listStage.Translate((1-kindProg)*12*kindDir, 0).Opacity(0.20 + 0.80*kindProg)
				}
				listStage.Children(func() {
					if len(rows) == 0 {
						ui.Text(c, s.tr("No items in this category yet.")).FontSize(12).TextColor(p.TextSubtle).Padding(6, 0)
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
						ui.Row(c.Key("proj-ov-row-"+proj.ID+"-"+r.key)).FillWidth().Padding(6, 0).Gap(10).AlignItems(ui.Center).Children(func() {
							ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Text(c, r.label).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine()
								s.extensionOriginBadge(c, p, r.origin)
								ui.Text(c, fmt.Sprintf("(%s: %s)", s.tr("Global"), globalTag)).FontSize(11).TextColor(p.TextSubtle).SingleLine()
							})
							settingsGlassSegmented(c, p, "proj-ov-seg-"+proj.ID+"-"+r.key, []string{
								s.tr("Global"), s.tr("Enable"), s.tr("Disable"),
							}, mode, func(nextMode int) {
								s.setProjectExtensionOverride(proj.Path, r.kind, r.key, nextMode)
							})
						})
						if idx < limit-1 {
							ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
						}
					}
					if len(rows) > limit {
						ui.Text(c, fmt.Sprintf(s.tr("%d more items — manage globally in Extensions"), len(rows)-limit)).
							FontSize(11).TextColor(p.TextSubtle)
					}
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
