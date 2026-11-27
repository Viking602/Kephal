package ui

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/extensions"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

// --- Plugin UI Actions ---

func (s *desktop) togglePluginEnabled(item domain.PluginItem, on bool) {
	next := s.ext.state.Settings.Clone()
	if item.Origin == domain.OriginSharedAgents || item.Origin == domain.OriginProjectAgents {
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
	if item.Origin == domain.OriginSharedAgents || item.Origin == domain.OriginProjectAgents {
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
		Origin:      domain.OriginVortex,
		IntoShared:  s.ext.importPluginIntoShared,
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

func (s *desktop) importHostPluginCandidate(cand domain.HostPluginCandidate) {
	if s.writes == nil || s.ext.hostImporting[cand.Key] {
		return
	}
	s.ext.hostImporting[cand.Key] = true
	var st domain.ExtensionsState
	s.callQuiet("extensions.plugin.import", app.ImportPluginParams{
		SourceDir:   cand.Path,
		Origin:      cand.Origin,
		IntoShared:  s.ext.hostImportIntoShared,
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
		s.pushSaveToast(s.tr("Plugin removed"))
		s.invalidateComposerCommands()
	})
}

// --- Hook UI Actions ---

func (s *desktop) toggleHookEnabled(item domain.HookItem, on bool) {
	next := s.ext.state.Settings.Clone()
	if item.Config.Origin == domain.OriginSharedAgents || item.Config.Origin == domain.OriginProjectAgents {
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
	next := s.ext.state.Settings.Clone()
	if item.Config.Origin == domain.OriginSharedAgents || item.Config.Origin == domain.OriginProjectAgents {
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
	hk := domain.HookConfig{
		ID:         id,
		Name:       name,
		Event:      ev,
		Matcher:    strings.TrimSpace(s.ext.hookMatcher),
		Command:    cmd,
		TimeoutSec: timeout,
		Mode:       mode,
		Origin:     domain.OriginVortex,
		Enabled:    true,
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

func (s *desktop) settingsPluginsSection(c *ui.Context, p palette, host ui.Element, narrow bool) {
	reduceMotion := s.reduceMotion(c)
	s.animatedDisclosureOn(c, host, "ext-imp-plugin-fold", s.ext.importPluginOpen, reduceMotion, func() {
		s.settingsFlatGroup(c, p, s.tr("Import local plugin folder"), func() {
			ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
				ui.Text(c, s.tr("Supports standard CLI plugin manifests (plugin.json / .claude-plugin) and shared plugin folders. Bundled skills, MCP servers, and hooks are automatically unpacked across all connected agents.")).
					FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
				field.Input(c.Key("ext-imp-plugin-path"), &s.ext.importPluginPath, field.InputProps{
					Placeholder: "/path/to/my-plugin",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Font(p.CodeFont).FontSize(12)
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
					destIdx := 0
					if s.ext.importPluginIntoShared {
						destIdx = 1
					}
					settingsGlassSegmented(c, p, "ext-imp-plugin-dest", []string{
						s.tr("Import as managed"), s.tr("Import to shared folder"),
					}, destIdx, func(idx int) {
						s.ext.importPluginIntoShared = (idx == 1)
					})
					ui.Spacer(c)
					settingsGlassButton(c, p, "ext-imp-plugin-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.importPluginOpen = false
					})
					lobeBtn(c, p, "ext-imp-plugin-save", s.tr("Import"), btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    lucide.Download(),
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
				ui.Icon(c, lucide.Puzzle()).FontSize(20).TextColor(p.TextSubtle)
				if s.ext.agentFilterRT != "" && len(s.ext.state.Plugins) > 0 {
					ui.Text(c, fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					settingsGlassButton(c, p, "ext-plugin-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
						s.ext.agentFilterRT = ""
					})
				} else {
					ui.Text(c, s.tr("No plugins configured")).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					ui.Text(c, s.tr("Import a local plugin folder or pick installed plugins from Host Import. Skills, MCP, and hooks inside a plugin work across all connected agents.")).
						FontSize(12).TextColor(p.TextSubtle)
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
			expBtn := ui.ButtonBase(c.Key("ext-plugin-exp-" + pl.Key)).Label(pl.Name).
				Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer)
			if expBtn.Hovered() {
				expBtn.Background(settingsGlassHoverBg(p))
			}
			expBtn.Children(func() {
				ui.Icon(c, lucide.ChevronRight()).FontSize(13).TextColor(p.IconMuted).Rotate(90 * expProg)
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
					if len(pl.ClaudeNativeExtra) > 0 {
						ui.Row(c).Padding(1.5, 6.5).Radius(999).Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.24)).Children(func() {
							ui.Text(c, s.tr("Claude native extras")).FontSize(10.5).FontWeight(560).TextColor(p.Warning).SingleLine()
						})
					}
				})
				if pl.Description != "" {
					ui.Text(c, pl.Description).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted).MaxLines(2)
				}
				ui.Text(c, fmt.Sprintf(s.tr("%d skills · %d MCP · %d hook events"),
					len(pl.SkillNames), len(pl.MCPIDs), len(pl.HookEvents))).
					Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if pl.Enabled {
					s.agentScopeSelector(c, p, "pl-"+pl.Key, pl.Runtimes, nil, func(rt string) {
						s.togglePluginRuntime(pl, rt)
					}, func() {
						s.resetPluginRuntimes(pl)
					})
				}
				if pl.Origin != domain.OriginSharedAgents && pl.Origin != domain.OriginProjectAgents {
					delBtn := ui.ButtonBase(c.Key("ext-plugin-del-" + pl.Key)).Label(s.tr("Remove")).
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
						ui.Icon(c, lucide.Trash2()).FontSize(13).TextColor(col)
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
				if len(pl.ClaudeNativeExtra) > 0 {
					s.pluginDetailPills(c, p, s.tr("Claude native passthrough"), pl.ClaudeNativeExtra)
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

	s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Lifecycle hooks (%d)"), len(filtered)), func() {
		if len(filtered) == 0 {
			ui.Column(c).FillWidth().Padding(26, 18).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, lucide.Webhook()).FontSize(20).TextColor(p.TextSubtle)
				if s.ext.agentFilterRT != "" && len(s.ext.state.Hooks) > 0 {
					ui.Text(c, fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					settingsGlassButton(c, p, "ext-hook-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
						s.ext.agentFilterRT = ""
					})
				} else {
					ui.Text(c, s.tr("No lifecycle hooks configured")).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					ui.Text(c, s.tr("Add a cross-agent hook (unified via vortex hook-shim) or import existing hooks from Host Import.")).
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
				})
				ui.Text(c, hk.Command).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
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
				if hk.Enabled {
					s.agentScopeSelector(c, p, "hk-"+item.Key, hk.Runtimes, func(rt string) bool {
						return domain.HookEventSupportsRuntime(hk.Event, rt)
					}, func(rt string) {
						s.toggleHookRuntime(item, rt)
					}, func() {
						s.resetHookRuntimes(item)
					})
				}

				settingsGlassButton(c, p, "ext-hk-test-"+item.Key, s.tr("Test"), lucide.Zap(), false, testingNow, false, func() {
					s.testHookItem(hk)
				})

				if hk.Origin != domain.OriginSharedAgents && hk.Origin != domain.OriginProjectAgents {
					editBtn := ui.ButtonBase(c.Key("ext-hk-edit-" + item.Key)).Label(s.tr("Edit")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if editBtn.Hovered() {
						editBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					} else {
						editBtn.Border(1, ui.Transparent)
					}
					editBtn.Children(func() {
						ui.Icon(c, lucide.Sliders()).FontSize(13).TextColor(p.IconMuted)
					}).OnClick(func() {
						s.openHookFormForEdit(hk)
					})

					delBtn := ui.ButtonBase(c.Key("ext-hk-del-" + item.Key)).Label(s.tr("Remove")).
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
						ui.Icon(c, lucide.Trash2()).FontSize(13).TextColor(col)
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
					field.Input(c.Key("ext-hk-name"), &s.ext.hookName, field.InputProps{
						Placeholder: "e.g. safety-guard",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).FontSize(12.5)
				})
				ui.Column(c).Grow(1).MinWidth(160).Gap(4).Children(func() {
					ui.Text(c, s.tr("Tool / source matcher (optional)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					field.Input(c.Key("ext-hk-matcher"), &s.ext.hookMatcher, field.InputProps{
						Placeholder: "e.g. Bash|run_command or *",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).Font(p.CodeFont).FontSize(12)
				})
				ui.Column(c).Width(96).Shrink(0).Gap(4).Children(func() {
					ui.Text(c, s.tr("Timeout (s)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					field.Input(c.Key("ext-hk-timeout"), &s.ext.hookTimeout, field.InputProps{
						Placeholder: "30",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).Font(p.CodeFont).FontSize(12)
				})
			})

			ui.Column(c).FillWidth().Gap(4).Children(func() {
				ui.Text(c, s.tr("Shell command")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
				field.Input(c.Key("ext-hk-cmd"), &s.ext.hookCommand, field.InputProps{
					Placeholder: "e.g. ./scripts/check.sh (exit 0=allow, exit 2=block)",
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Font(p.CodeFont).FontSize(12)
				ui.Text(c, s.tr("Unified shim injects VORTEX_RUNTIME, VORTEX_HOOK_EVENT, VORTEX_TOOL_NAME, VORTEX_CWD, and translates exit 2 into each agent's native block response.")).
					FontSize(11).LineHeight(1.4).TextColor(p.TextSubtle)
			})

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
					Icon:    lucide.Check(),
					Loading: s.ext.saving,
				}).OnClick(s.saveHookForm)
			})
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
						ui.Text(c, fmt.Sprintf(s.tr("%d skills · %d MCP · %d hooks"), item.SkillCount, item.MCPCount, item.HookCount)).
							Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					})
					if item.Imported {
						ui.Row(c).Padding(4, 10).Gap(4).Radius(999).Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.25)).Children(func() {
							ui.Icon(c, lucide.Check()).FontSize(11).TextColor(p.Success)
							ui.Text(c, s.tr("Imported")).FontSize(11).FontWeight(560).TextColor(p.Success).SingleLine()
						})
					} else {
						settingsGlassButton(c, p, "ext-imp-pl-"+item.Key, s.tr("Import"), lucide.Download(), true, s.ext.hostImporting[item.Key], false, func() {
							s.importHostPluginCandidate(item)
						})
					}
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
					if item.Imported {
						ui.Row(c).Padding(4, 10).Gap(4).Radius(999).Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.25)).Children(func() {
							ui.Icon(c, lucide.Check()).FontSize(11).TextColor(p.Success)
							ui.Text(c, s.tr("Imported")).FontSize(11).FontWeight(560).TextColor(p.Success).SingleLine()
						})
					} else {
						settingsGlassButton(c, p, "ext-imp-hk-"+item.Key, s.tr("Import"), lucide.Download(), true, s.ext.saving, false, func() {
							s.importHostHookCandidate(item)
						})
					}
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
					settingsGlassButton(c, p, "proj-ext-reset-"+proj.ID, s.tr("Reset overrides"), lucide.RotateCcw(), false, s.ext.saving, false, func() {
						s.resetProjectExtensionOverrides(proj.Path)
					})
				}
				expLbl := s.tr("Configure")
				if s.ext.projExtExpanded {
					expLbl = s.tr("Hide")
				}
				settingsGlassButton(c, p, "proj-ext-toggle-"+proj.ID, expLbl, lucide.Blocks(), false, false, false, func() {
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
