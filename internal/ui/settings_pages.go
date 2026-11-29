package ui

import (
	"fmt"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"vortex/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"vortex/internal/app"
	"vortex/internal/domain"
)

// Tab 2: Shortcuts (flat hairline table directly on canvas)
func (s *desktop) settingsShortcutsPage(c *ui.Context, p palette) {
	s.settingsPageHeader(c, p, s.tr("Shortcuts"),
		s.tr("Keyboard shortcuts for fast navigation across sessions, panels, and commands."), nil)

	type hkItem struct {
		label string
		desc  string
		keys  string
	}
	navKeys := []hkItem{
		{s.tr("Command palette"), s.tr("Jump to any session or run quick commands"), "mod+k"},
		{s.tr("New session"), s.tr("Create a new session in the current project"), "mod+n"},
		{s.tr("Toggle sidebar"), s.tr("Show or hide the left session list"), "mod+b"},
		{s.tr("Settings"), s.tr("Open or close this settings page"), "mod+comma"},
	}
	workKeys := []hkItem{
		{s.tr("Send"), s.tr("Send or queue the current message in composer"), "mod+enter"},
		{s.tr("Model picker"), s.tr("Open or close the agent and model picker"), "mod+m"},
		{s.tr("Toggle workspace panel"), s.tr("Show or hide Files, Changes, and Handoffs"), "mod+backslash"},
		{s.tr("Toggle terminal drawer"), s.tr("Open or collapse the persistent session terminal"), "mod+j"},
		{s.tr("Settle session"), s.tr("Move active session into or out of Settled"), "mod+e"},
	}

	renderGroup := func(title string, items []hkItem) {
		s.settingsFlatGroup(c, p, title, func() {
			for i, item := range items {
				hk := item
				s.settingsFlatRow(c, p, hk.label, hk.desc, i < len(items)-1, func() {
					display.Hotkey(c, hk.keys, display.HotkeyProps{Size: ltheme.Middle})
				})
			}
		})
	}
	renderGroup(s.tr("Navigation"), navKeys)
	renderGroup(s.tr("Conversation & Workspace"), workKeys)
}

// Tab 3: Data & Storage (flat hairline rows + quiet destructive action row)
func (s *desktop) settingsStoragePage(c *ui.Context, p palette) {
	s.settingsPageHeader(c, p, s.tr("Data & Storage"),
		s.tr("Inspect storage paths, detected CLIs, and manage the background worker process."), nil)

	dataDir := s.settingsDataDir
	if dataDir == "" {
		dataDir = s.client.DataDir
	}
	settingsPath := ""
	if dataDir != "" {
		settingsPath = filepath.Join(dataDir, "settings.json")
	}

	s.settingsFlatGroup(c, p, s.tr("Storage & Environment"), func() {
		readyCount := len(s.availableRuntimes())
		totalCount := len(domain.RegisteredRuntimes())
		s.settingsFlatRow(c, p, s.tr("Detected agents"), s.tr("CLI availability and version detection for this machine."), true, func() {
			ui.Row(c).Gap(10).AlignItems(ui.Center).Shrink(0).Children(func() {
				ui.Text(c, fmt.Sprintf("%d / %d %s", readyCount, totalCount, s.tr("ready"))).
					Font(p.CodeFont).FontFeatures("tnum").FontSize(12.5).TextColor(p.TextMuted).SingleLine()
				manageBtn := ui.ButtonBase(c.Key("storage-manage-agents")).Label(s.tr("Manage")).
					Height(28).Padding(0, 8, 0, 10).Gap(4).Radius(8).AlignItems(ui.Center).
					Background(settingsGlassControlBg(p, false)).Border(1, settingsGlassCardBorder(p)).Cursor(ui.CursorPointer).Transition(p.Transition)
				if manageBtn.Hovered() {
					manageBtn.Background(settingsGlassControlBg(p, true)).BorderColor(p.BorderStrong)
				}
				manageBtn.Children(func() {
					ui.Text(c, s.tr("Manage")).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine()
					ui.Icon(c, kubai.ChevronRight()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
				}).OnClick(func() { s.openSettings(1, s.settingsRuntime) })
			})
		})

		s.settingsFlatRow(c, p, s.tr("Data directory"), s.tr("Stores SQLite state, isolated Git worktrees, logs, and settings."), settingsPath != "", func() {
			ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, dataDir).Font(p.CodeFont).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(280).Selectable()
				if dataDir != "" {
					action.CopyButton(c.Key("copy-data-dir"), dataDir, action.CopyButtonProps{Size: ltheme.Small})
				}
			})
		})

		if settingsPath != "" {
			s.settingsFlatRow(c, p, s.tr("Runtime settings file"), s.tr("Persisted JSON file for CLI executables, permissions, and extra args."), false, func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, settingsPath).Font(p.CodeFont).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(280).Selectable()
					action.CopyButton(c.Key("copy-settings-file"), settingsPath, action.CopyButtonProps{Size: ltheme.Small})
				})
			})
		}
	})

	// Quiet destructive action row (Cindy DESIGN.md §473: flat row + danger-outlined button, no red box)
	s.settingsFlatGroup(c, p, s.tr("Danger zone"), func() {
		s.settingsFlatRow(c, p, s.tr("Background daemon"),
			s.tr("Closing the window stops active runs and exits the background worker together."),
			false,
			func() {
				doShutdown := func() {
					s.settings = false
					s.ask(s.tr("Stop daemon and quit"), func() {
						s.flushDraft(s.selected)
						s.closing.Store(true)
						s.call("shutdown", nil, nil, func(err error) {
							if err == nil {
								s.shuttingDown = true
								s.win.Close()
							} else {
								s.closing.Store(false)
							}
						})
					})
				}
				if p.Nebula {
					nebulaDangerButton(c, p, "shutdown-daemon", s.tr("Stop daemon and quit"), kubai.Power(), 28, false, !s.connected, doShutdown)
				} else {
					lobeBtn(c, p, "shutdown-daemon", s.tr("Stop daemon and quit"), btnOpts{
						Variant:  action.Default,
						Size:     ltheme.Small,
						Icon:     kubai.Power(),
						Danger:   true,
						Disabled: !s.connected,
					}).OnClick(doShutdown)
				}
			})
	})
}

// Tab 4: Usage & stats (Vortex Horizontal Quota Deck + 7-Day Reset Schedule + Telemetry Bento)
func (s *desktop) settingsUsagePage(c *ui.Context, p palette, narrow bool) {
	s.settingsPageHeader(c, p, s.tr("Usage & stats"),
		s.tr("Overview of sessions, agent turns, token usage, and project activity on this machine."), func() {
			settingsGlassButton(c, p, "usage-header-refresh", s.tr("Refresh quota"), kubai.RefreshCw(), true, s.probing, false, func() {
				s.probeForceQuota()
				s.loadUsageStats()
			})
		})

	s.settingsQuotaDashboard(c, p, narrow)
	s.settingsUsageTelemetryDeck(c, p, narrow)
}

// --- Tab 5: Project Settings (unified frosted glass section cards) ---

func (s *desktop) settingsProjectsPage(c *ui.Context, p palette) {
	allProjects := s.sortedAllProjects()
	if len(allProjects) == 0 {
		s.settingsPageHeader(c, p, s.tr("Project"),
			s.tr("Add a project from the sidebar to configure it here."), nil)
		ui.Column(c).FillWidth().Padding(32, 24).Gap(12).Radius(14).Clip().AlignItems(ui.Center).
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
			ui.Box(c).Size(40, 40).Radius(10).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
				ui.Icon(c, kubai.FolderPlus()).FontSize(20).TextColor(p.Accent)
			})
			ui.Text(c, s.tr("No projects added yet.")).FontSize(14).FontWeight(600).TextColor(p.Text)
			ui.Text(c, s.tr("Add a project from the sidebar to configure it here.")).FontSize(12.5).TextColor(p.TextMuted)
			lobeBtn(c, p, "settings-proj-empty-add", s.tr("Add project"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Middle,
				Icon:     kubai.FolderPlus(),
				Disabled: !s.connected,
			}).OnClick(s.pickProject)
		})
		return
	}

	// Ensure a valid project is selected
	proj := s.projectFor(s.settingsProjectID)
	if proj.ID == "" {
		if cur := s.projectFor(s.project); cur.ID != "" {
			proj = cur
		} else {
			proj = allProjects[0]
		}
		s.settingsProjectID = proj.ID
	}

	// Keep inline Name input draft synced when switching projects or after external update
	if s.settingsProjectNameID != proj.ID {
		s.settingsProjectNameID = proj.ID
		s.settingsProjectNameDraft = proj.Name
		s.settingsProjectNameFocused = false
		if proj.Icon != nil {
			s.settingsProjectIconText = proj.Icon.Text
		} else {
			s.settingsProjectIconText = ""
		}
	}

	// 1. Top Scope Sentence Bar: 设置应用于 [AI Vortex ⌄] ... [+ 添加项目]
	ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Padding(0, 2).Children(func() {
		ui.Text(c, s.tr("Applying settings for")).FontSize(13.5).TextColor(p.TextMuted).SingleLine().Shrink(0)
		s.settingsProjectScopeSelector(c, p, proj, allProjects)
		ui.Spacer(c)
		settingsGlassButton(c, p, "settings-projects-add", s.tr("Add project"), kubai.FolderPlus(), true, false, !s.connected, s.pickProject)
	})

	// 2. Project detail sections with smooth reveal when switching selected project
	projOrder := 0
	for i, pr := range allProjects {
		if pr.ID == proj.ID {
			projOrder = i
			break
		}
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	projProg, projDir, _ := s.settingsSubAnim.eval(c, "proj:"+proj.ID, projOrder, settingsSubRevealDur, reduceMotion, s.themeWave.active)
	projBody := ui.Column(c.Key("settings-proj-body-" + proj.ID)).FillWidth().Gap(16)
	if projProg < 0.999 {
		projBody.Translate(0, (1-projProg)*10*projDir).Opacity(0.18 + 0.82*projProg)
	}
	projBody.Children(func() {
		// 2. Harmonized Frosted Info Callout Strip
		ui.Row(c).FillWidth().Padding(11, 14).Gap(9).Radius(12).Clip().AlignItems(ui.Center).
			Material(translucentGlassMaterial(p, settingsSurfaceBase(p), 0.42, 0.36)).
			Border(1, p.Accent.Alpha(0.24)).Children(func() {
			ui.Icon(c, kubai.Info()).FontSize(14.5).TextColor(p.Accent).Shrink(0)
			ui.Text(c, s.tr("Manage this project's name, icon, pin/archive status, default model, and workspace mode here.")).
				FontSize(12.5).LineHeight(1.4).TextColor(p.TextMuted).Grow(1).MinWidth(0)
		})

		// 3. Section 1: Project Overview (Name, Project Icon, Pin, Archive)
		commitName := func() {
			next := strings.TrimSpace(s.settingsProjectNameDraft)
			if next == "" {
				s.settingsProjectNameDraft = proj.Name
				return
			}
			if next == proj.Name {
				return
			}
			s.updateProject(app.ProjectUpdateParams{
				ProjectID: proj.ID,
				Name:      &next,
			})
		}
		baseFolderName := lastPathSegment(proj.Path)
		canResetName := baseFolderName != "" && proj.Name != baseFolderName

		s.settingsBoxGroup(c, p, "", func() {
			// Row: Name
			var nameReset func()
			if canResetName {
				nameReset = func() {
					s.settingsResetIconButton(c, p, "proj-name-reset-"+proj.ID, s.tr("Reset name"), func() {
						n := baseFolderName
						s.settingsProjectNameDraft = n
						s.updateProject(app.ProjectUpdateParams{ProjectID: proj.ID, Name: &n})
					})
				}
			}
			s.settingsBoxRow(c, p, s.tr("Name"),
				s.tr("The name for this project in the sidebar and session lists."),
				true, nameReset, func() {
					box := ui.Row(c).Width(240).Height(32).Padding(0, 10).Radius(9).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.58, 0.42)).Border(1, settingsGlassCardBorder(p)).Transition(p.Transition)
					if box.FocusWithin() {
						box.Background(settingsGlassTint(p, 0.80, 0.56)).BorderColor(p.Accent)
					}
					box.Children(func() {
						in := ui.TextInputBase(c.Key("proj-name-input-"+proj.ID), &s.settingsProjectNameDraft).
							Label(s.tr("Project name")).Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false)
						in.OnSubmit(commitName)
						focused := in.Focused()
						if s.settingsProjectNameFocused && !focused {
							commitName()
						}
						s.settingsProjectNameFocused = focused
					})
				})

			// Row: Project Icon
			iconDesc := s.tr("Automatic")
			if proj.Icon != nil && !proj.Icon.IsZero() {
				if proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
					iconDesc = proj.Icon.Name
					if proj.Icon.Color != "" {
						iconDesc += " · " + proj.Icon.Color
					}
				} else {
					lbl := strings.TrimSpace(proj.Icon.Text)
					if lbl == "" {
						lbl = monogramLetters(proj.Name)
					}
					iconDesc = strings.ToUpper(lbl)
					if proj.Icon.Color != "" {
						iconDesc += " · " + proj.Icon.Color
					}
				}
			}
			var iconReset func()
			if proj.Icon != nil && !proj.Icon.IsZero() {
				iconReset = func() {
					s.settingsResetIconButton(c, p, "proj-icon-reset-"+proj.ID, s.tr("Reset icon"), func() {
						s.settingsProjectIconText = ""
						s.updateProject(app.ProjectUpdateParams{ProjectID: proj.ID, ResetIcon: true})
					})
				}
			}
			s.settingsBoxRow(c, p, s.tr("Project icon"), iconDesc, true, iconReset, func() {
				s.settingsProjectIconControl(c, p, proj)
			})

			// Row: Pin
			s.settingsBoxRow(c, p, s.tr("Pin"),
				s.tr("Pinned projects come first in project pickers."),
				true, nil, func() {
					pinned := proj.Pinned
					if p.Nebula {
						nebulaToggleSwitch(c, p, "proj-pin-switch-"+proj.ID, s.tr("Pin project"), pinned, false, func(next bool) {
							v := next
							s.updateProject(app.ProjectUpdateParams{
								ProjectID: proj.ID,
								Pinned:    &v,
							})
						})
						return
					}
					sw := ui.SwitchBase(c.Key("proj-pin-switch-"+proj.ID), &pinned).Label(s.tr("Pin project")).
						Size(38, 22).Padding(2).Radius(999).AlignItems(ui.Center).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if pinned {
						sw.Background(p.Accent).Justify(ui.End)
					} else {
						offBg := ui.Hex("#d5d9e2")
						if p.Dark {
							offBg = ui.Hex("#323544")
						}
						if sw.Hovered() {
							offBg = offBg.Mix(p.Text, 0.08)
						}
						sw.Background(offBg).Justify(ui.Start)
					}
					sw.Children(func() {
						ui.Box(c).Size(18, 18).Radius(9).Background(ui.Hex("#FFFFFF")).
							Shadow(0, 1, 3, 0, ui.RGBA(0, 0, 0, 0.22))
					})
					if sw.Changed() || pinned != proj.Pinned {
						next := pinned
						s.updateProject(app.ProjectUpdateParams{
							ProjectID: proj.ID,
							Pinned:    &next,
						})
					}
				})

			// Row: Archive
			archiveDesc := s.tr("Hides the project from project pickers. Threads and files are kept.")
			archiveBtnLabel := s.tr("Archive")
			archiveAriaLabel := s.tr("Archive") + ": " + proj.Name
			if proj.Archived {
				archiveDesc = s.tr("Hidden from project pickers. Threads and files are kept.")
				archiveBtnLabel = s.tr("Unarchive")
				archiveAriaLabel = s.tr("Unarchive") + ": " + proj.Name
			}
			s.settingsBoxRow(c, p, s.tr("Archive"), archiveDesc, false, nil, func() {
				settingsGlassButton(c, p, "proj-archive-btn-"+proj.ID, archiveBtnLabel, nil, false, false, false, func() {
					next := !proj.Archived
					s.updateProject(app.ProjectUpdateParams{
						ProjectID: proj.ID,
						Archived:  &next,
					})
				}).Label(archiveAriaLabel)
			})
		})

		// 4. Section 2: New sessions (Default Model + Effort/Speed + Workspace mode)
		effRT := proj.DefaultRuntime
		if effRT == "" {
			if s.prefs.LastRuntime != "" && s.probes[s.prefs.LastRuntime].Available {
				effRT = s.prefs.LastRuntime
			} else if avail := s.availableRuntimes(); len(avail) > 0 {
				effRT = avail[0]
			} else {
				effRT = "codex"
			}
		}
		rtCfg := s.runtimeSettings.ConfigFor(effRT)
		hasModelOverride := proj.DefaultRuntime != "" || proj.DefaultModel != "" ||
			proj.DefaultEffort != domain.EffortDefault || proj.DefaultServiceTier != domain.TierDefault
		modelDesc := s.tr("Model for new sessions in this project.")
		if !hasModelOverride {
			modelDesc += " " + s.tr("Follow global default") + "."
		}

		s.settingsBoxGroup(c, p, s.tr("New sessions"), func() {
			var modelReset func()
			if hasModelOverride {
				modelReset = func() {
					s.settingsResetIconButton(c, p, "proj-model-reset-"+proj.ID, s.tr("Reset to global default"), func() {
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:          proj.ID,
							ResetModelDefaults: true,
						})
					})
				}
			}
			s.settingsBoxRow(c, p, s.tr("Model"), modelDesc, true, modelReset, func() {
				// Fused single capsule showing [Logo] Model Effort ⌄, opening full 3-pane picker directly
				s.composerModelPopover(c, p, composerPickerOpts{
					Key:            "proj-default-model-" + proj.ID,
					AllowSwitchRT:  true,
					RuntimeID:      effRT,
					Model:          proj.DefaultModel,
					FallbackModel:  rtCfg.Model,
					Effort:         proj.DefaultEffort,
					SpeedTier:      proj.DefaultServiceTier,
					PermissionMode: rtCfg.Mode,
					Disabled:       false,
					QuickOpen:      &s.settingsProjectEffortPopOpen,
					FullOpen:       &s.settingsProjectModelPopOpen,
					StartFull:      true,
					OnSelectModel: func(rt, model string) {
						r, m := rt, model
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:      proj.ID,
							DefaultRuntime: &r,
							DefaultModel:   &m,
						})
					},
					OnSelectEffort: func(next domain.EffortLevel) {
						r, e := effRT, next
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:      proj.ID,
							DefaultRuntime: &r,
							DefaultEffort:  &e,
						})
					},
					OnSelectSpeed: func(next domain.ServiceTier) {
						r, sp := effRT, next
						s.updateProject(app.ProjectUpdateParams{
							ProjectID:          proj.ID,
							DefaultRuntime:     &r,
							DefaultServiceTier: &sp,
						})
					},
				})
			})

			// Row: Workspace mode
			s.settingsBoxRow(c, p, s.tr("Workspace"),
				s.tr("Where new sessions in this project start."),
				false, nil, func() {
					if !proj.HasGitBaseline() {
						ui.Row(c).Height(30).Padding(0, 10).Gap(6).Radius(8).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
							ui.Icon(c, kubai.Folder()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
							ui.Text(c, s.tr("Plain folder mode")).FontSize(12.5).TextColor(p.TextMuted).SingleLine()
						})
						return
					}

					effWS := proj.EffectiveWorkspaceMode()
					wsLabel := s.tr("Current checkout")
					if effWS == domain.WorkspaceWorktree {
						wsLabel = s.tr("Isolated worktree")
					}
					wsItems := []overlay.MenuItem{
						{
							Key:   string(domain.WorkspaceLocal),
							Label: s.tr("Current checkout"),
							Icon: func() *ui.SVG {
								if effWS == domain.WorkspaceLocal {
									return kubai.Check()
								}
								return nil
							}(),
						},
						{
							Key:   string(domain.WorkspaceWorktree),
							Label: s.tr("Isolated worktree"),
							Icon: func() *ui.SVG {
								if effWS == domain.WorkspaceWorktree {
									return kubai.Check()
								}
								return nil
							}(),
						},
					}
					chosenWS := liquidDropdownMenu(c, "proj-ws-mode-"+proj.ID, &s.settingsProjectWorkspaceMenu, func() []overlay.MenuItem { return wsItems }, p, s.themeWave.active, func(trigger ui.Element) {
						hovered := trigger.Hovered() || s.settingsProjectWorkspaceMenu
						trigger.Label(s.tr("Workspace")+": "+wsLabel).
							Height(30).Padding(0, 10).Gap(8).Radius(8).AlignItems(ui.Center).
							Background(settingsGlassControlBg(p, hovered)).Border(1, settingsGlassCardBorder(p)).Cursor(ui.CursorPointer).Transition(p.Transition)
						if hovered {
							trigger.BorderColor(p.BorderStrong)
						}
						trigger.Children(func() {
							ui.Text(c, wsLabel).FontSize(12.5).FontWeight(500).TextColor(p.Text).SingleLine()
							ui.Icon(c, kubai.ChevronDown()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
						})
					})
					if chosenWS != "" {
						nextWS := domain.WorkspaceMode(chosenWS)
						if nextWS != effWS {
							s.updateProject(app.ProjectUpdateParams{
								ProjectID:     proj.ID,
								WorkspaceMode: &nextWS,
							})
						}
					}
				})
		})

		// 5. Section 3: Project Extension Overrides (Skills / MCP / Plugins / Hooks)
		s.settingsProjectExtensionsSection(c, p, proj)

		// 6. Section 4: Checkouts (Local folder & Git repository status)
		s.settingsBoxGroup(c, p, s.tr("Checkouts"), func() {
			ui.Row(c).FillWidth().Padding(11, 18).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Text(c, s.tr("Local checkout directory and Git status. Removing a project never touches files on disk.")).
					FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
			})
			ui.Row(c).FillWidth().Padding(14, 18).Gap(14).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						ui.Text(c, s.displayHostName()).FontSize(13.5).FontWeight(580).TextColor(p.Text).SingleLine()
						if proj.HasGitBaseline() && proj.Branch != "" {
							ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).
								Background(settingsGlassTint(p, 0.54, 0.42)).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
								ui.Icon(c, kubai.GitBranch()).FontSize(10.5).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, proj.Branch).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine()
							})
						} else {
							ui.Text(c, s.tr("Plain folder mode")).FontSize(11).TextColor(p.TextSubtle).
								Padding(1, 7).Radius(999).Background(settingsGlassTint(p, 0.54, 0.42)).Border(1, p.BorderSubtle).SingleLine().Shrink(0)
						}
					})
					if proj.Path != "" {
						ui.Text(c, proj.Path).Font(p.CodeFont).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Selectable()
					}
				})

				ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
					if proj.Path != "" {
						action.CopyButton(c.Key("proj-copy-path-"+proj.ID), proj.Path, action.CopyButtonProps{Size: ltheme.Small})
						openLabel := s.tr("Open folder")
						if runtime.GOOS == "darwin" {
							openLabel = s.tr("Open in Finder")
						}
						settingsGlassButton(c, p, "proj-open-folder-"+proj.ID, openLabel, kubai.FolderOpen(), false, false, false, func() {
							s.openFolderInOS(proj.Path)
						})
					}
				})
			})
		})

		// 6. Section 4: Danger (Remove project without touching files on disk)
		s.settingsBoxGroup(c, p, s.tr("Danger"), func() {
			s.settingsBoxRow(c, p, s.tr("Remove project"),
				s.tr("Deletes the project entry and its sessions. Files on disk are not touched."),
				false, nil, func() {
					if p.Nebula {
						nebulaDangerButton(c, p, "settings-remove-proj-"+proj.ID, s.tr("Remove project"), kubai.Trash2(), 28, false, !s.connected, func() {
							s.confirmRemoveProject(proj)
						}).Label(s.tr("Remove project") + ": " + proj.Name)
					} else {
						lobeBtn(c, p, "settings-remove-proj-"+proj.ID, s.tr("Remove project"), btnOpts{
							Variant:  action.Default,
							Size:     ltheme.Small,
							Icon:     kubai.Trash2(),
							Danger:   true,
							Disabled: !s.connected,
						}).Label(s.tr("Remove project") + ": " + proj.Name).OnClick(func() {
							s.confirmRemoveProject(proj)
						})
					}
				})
		})
	})
}

func lastPathSegment(raw string) string {
	clean := strings.TrimRight(strings.TrimSpace(raw), `/\`)
	if clean == "" {
		return ""
	}
	idx := strings.LastIndexAny(clean, `/\`)
	if idx >= 0 {
		clean = clean[idx+1:]
	}
	if clean == "." || clean == ".." {
		return ""
	}
	return clean
}

func (s *desktop) settingsProjectScopeSelector(c *ui.Context, p palette, current domain.Project, allProjects []domain.Project) {
	trigger := ui.ButtonBase(c.Key("settings-project-scope-trigger")).Label(s.tr("Project")+": "+current.Name).
		Height(30).Padding(0, 10, 0, 8).Gap(7).Radius(999).AlignItems(ui.Center).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	hovered := trigger.Hovered() || s.settingsProjectPopOpen
	trigger.Background(settingsGlassControlBg(p, hovered)).Border(1, settingsGlassCardBorder(p))
	if hovered {
		trigger.BorderColor(p.BorderStrong)
	}
	if !glassIsSolid(p.GlassLevel) {
		trigger.Shadow(0, 1, 4, 0, settingsGlassCardShadow(p))
	}
	trigger.Children(func() {
		projectBadge(c, current, p.Dark, 18)
		ui.Text(c, current.Name).FontSize(13).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(200)
		if current.Archived {
			ui.Text(c, s.tr("Archived")).FontSize(10.5).TextColor(p.TextSubtle).
				Padding(1, 5).Radius(4).Background(p.Surface).SingleLine().Shrink(0)
		}
		ui.Icon(c, kubai.ChevronDown()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
	})
	if trigger.Clicked() {
		s.settingsProjectPopOpen = !s.settingsProjectPopOpen
		if s.settingsProjectPopOpen {
			s.settingsProjectQuery = ""
		}
	}

	ui.PopoverBase(c.Key("settings-project-scope-pop"), trigger, &s.settingsProjectPopOpen, func(panel ui.Element) {
		panel.AttachTo(trigger, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
		panel.Width(296).Radius(14).Material(liquidDropdownMaterial(p, s.themeWave.active)).
			Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(motion.Popup())

		panel.Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				// Search bar when there are multiple projects
				if len(allProjects) > 3 {
					ui.Row(c).FillWidth().Height(36).Padding(0, 10).Gap(7).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
						ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
						ui.TextInputBase(c.Key("settings-proj-scope-search"), &s.settingsProjectQuery).
							Placeholder(s.tr("Search projects…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Search projects…")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					})
				}

				q := strings.ToLower(strings.TrimSpace(s.settingsProjectQuery))
				var activeList, archivedList []domain.Project
				for _, pr := range allProjects {
					if q != "" && !strings.Contains(strings.ToLower(pr.Name+" "+pr.Path), q) {
						continue
					}
					if pr.Archived {
						archivedList = append(archivedList, pr)
					} else {
						activeList = append(activeList, pr)
					}
				}

				ui.Scroll(c.Key("settings-proj-scope-list")).MaxHeight(280).FillWidth().Children(func() {
					ui.Column(c).FillWidth().Padding(5).Gap(1).Children(func() {
						if len(activeList) == 0 && len(archivedList) == 0 {
							ui.Row(c).FillWidth().Padding(16, 10).Center().Children(func() {
								ui.Text(c, s.tr("No matching projects.")).FontSize(12.5).TextColor(p.TextMuted)
							})
							return
						}

						renderItem := func(pr domain.Project) {
							item := pr
							sel := item.ID == current.ID
							row := ui.ButtonBase(c.Key("settings-scope-opt-"+item.ID)).Label(item.Name).
								FillWidth().Padding(7, 8).Gap(9).Radius(8).AlignItems(ui.Center).
								Justify(ui.Start).Cursor(ui.CursorPointer)
							styleGlassOptionRow(row, p, sel, row.Hovered())
							row.Children(func() {
								projectBadge(c, item, p.Dark, 18)
								ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
									weight := 490
									if sel {
										weight = 600
									}
									ui.Text(c, item.Name).FontSize(12.5).FontWeight(weight).TextColor(p.Text).SingleLine().Ellipsis("…")
									if item.Path != "" {
										ui.Text(c, item.Path).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
									}
								})
								if item.Pinned && !item.Archived {
									ui.Icon(c, kubai.Pin()).FontSize(11.5).TextColor(p.Accent).Shrink(0)
								}
								if sel {
									ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
								}
							}).OnClick(func() {
								s.settingsProjectID = item.ID
								s.settingsProjectNameID = ""
								s.settingsProjectPopOpen = false
							})
						}

						for _, pr := range activeList {
							renderItem(pr)
						}
						if len(archivedList) > 0 {
							if len(activeList) > 0 {
								ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(4, 6)
							}
							ui.Text(c, s.tr("Archived")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(4, 8, 2, 8)
							for _, pr := range archivedList {
								renderItem(pr)
							}
						}
					})
				})
			})
		})
	})
}

func (s *desktop) settingsProjectIconControl(c *ui.Context, p palette, proj domain.Project) {
	ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
		projectBadge(c, proj, p.Dark, 24)

		btn := ui.ButtonBase(c.Key("proj-choose-icon-"+proj.ID)).Label(s.tr("Choose icon")).
			Height(30).Padding(0, 11).Radius(8).AlignItems(ui.Center).
			Cursor(ui.CursorPointer).Transition(p.Transition)
		btnHov := btn.Hovered() || s.settingsProjectIconPopOpen
		btn.Background(settingsGlassControlBg(p, btnHov)).Border(1, settingsGlassCardBorder(p))
		if btnHov {
			btn.BorderColor(p.BorderStrong)
		}
		btn.Children(func() {
			ui.Text(c, s.tr("Choose icon")).FontSize(12.5).FontWeight(520).TextColor(p.Text).SingleLine()
		})
		if btn.Clicked() {
			s.settingsProjectIconPopOpen = !s.settingsProjectIconPopOpen
			if s.settingsProjectIconPopOpen {
				if proj.Icon != nil {
					s.settingsProjectIconText = proj.Icon.Text
				} else {
					s.settingsProjectIconText = ""
				}
			}
		}

		ui.PopoverBase(c.Key("proj-icon-pop-"+proj.ID), btn, &s.settingsProjectIconPopOpen, func(panel ui.Element) {
			panel.AttachTo(btn, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
			panel.Width(284).Padding(14).Radius(16).Material(liquidPopoverMaterial(p, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
				Clip().TextColor(p.Text).Transition(motion.Popup())

			curKind := "monogram"
			curColor := ""
			curSym := "folder"
			curText := ""
			if proj.Icon != nil {
				if proj.Icon.Kind == "lucide" {
					curKind = "lucide"
				}
				curColor = proj.Icon.Color
				if proj.Icon.Name != "" {
					curSym = proj.Icon.Name
				}
				curText = proj.Icon.Text
			}

			applyIcon := func(kind, color, name, text string) {
				ic := &domain.ProjectIcon{
					Kind:  kind,
					Color: color,
					Name:  name,
					Text:  strings.ToUpper(strings.TrimSpace(text)),
				}
				s.updateProject(app.ProjectUpdateParams{
					ProjectID: proj.ID,
					Icon:      ic,
				})
			}

			panel.Children(func() {
				ui.Column(c).FillWidth().Gap(12).Children(func() {
					// Style segmented tabs: Monogram vs Lucide Symbol
					ui.Row(c).FillWidth().Gap(4).Padding(3).Radius(9).
						Background(settingsGlassTint(p, 0.44, 0.30)).Border(1, settingsGlassCardBorder(p)).Children(func() {
						tabBtn := func(key, label string, active bool, onClick func()) {
							tb := ui.ButtonBase(c.Key("icon-tab-" + key)).Label(label).
								Grow(1).Basis(0).Height(26).Radius(6).Center().Cursor(ui.CursorPointer)
							styleGlassOptionRow(tb, p, active, tb.Hovered())
							fg, wt := p.TextMuted, 500
							if active {
								fg, wt = p.Accent, 600
							}
							tb.Children(func() {
								ui.Text(c, label).FontSize(12).FontWeight(wt).TextColor(fg).SingleLine()
							}).OnClick(onClick)
						}
						tabBtn("mono", s.tr("Monogram"), curKind != "lucide", func() {
							applyIcon("monogram", curColor, "", curText)
						})
						tabBtn("sym", s.tr("Symbol"), curKind == "lucide", func() {
							applyIcon("lucide", curColor, curSym, "")
						})
					})

					// Color swatches row (8 curated T3 colors)
					ui.Column(c).FillWidth().Gap(6).Children(func() {
						ui.Text(c, s.tr("Color")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle)
						ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
							for _, sw := range projectColorSwatches {
								swatch := sw
								sel := curColor == swatch.Key
								b := ui.ButtonBase(c.Key("icon-col-"+swatch.Key)).Label(swatch.Key).
									Size(24, 24).Radius(12).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
								if sel {
									b.Border(2, p.Text)
								}
								b.Children(func() {
									ui.Box(c).Size(16, 16).Radius(8).Background(ui.Hex(swatch.SwatchDot))
								}).OnClick(func() {
									applyIcon(curKind, swatch.Key, curSym, curText)
								})
							}
						})
					})

					if curKind == "lucide" {
						// 12 Lucide symbol grid (2 rows x 6 cols)
						ui.Column(c).FillWidth().Gap(6).Children(func() {
							ui.Text(c, s.tr("Symbol")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle)
							for rowIdx := 0; rowIdx < len(projectSymbols); rowIdx += 6 {
								end := min(rowIdx+6, len(projectSymbols))
								ui.Row(c).FillWidth().Justify(ui.SpaceBetween).Gap(4).Children(func() {
									for _, sym := range projectSymbols[rowIdx:end] {
										sp := sym
										sel := curSym == sp.Key
										sb := ui.ButtonBase(c.Key("icon-sym-"+sp.Key)).Label(sp.Key).
											Size(38, 34).Radius(8).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
										if sel {
											sb.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.45))
										} else if sb.Hovered() {
											sb.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
										} else {
											sb.Background(settingsGlassTint(p, 0.50, 0.34)).Border(1, settingsGlassCardBorder(p))
										}
										icCol := p.IconMuted
										if sel {
											icCol = p.Accent
										}
										sb.Children(func() {
											ui.Icon(c, sp.Icon()).FontSize(16).TextColor(icCol)
										}).OnClick(func() {
											applyIcon("lucide", curColor, sp.Key, "")
										})
									}
								})
							}
						})
					} else {
						// Custom 1-2 character monogram input
						ui.Column(c).FillWidth().Gap(6).Children(func() {
							ui.Text(c, s.tr("Custom text")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle)
							ui.Row(c).FillWidth().Height(32).Padding(0, 10).Radius(8).AlignItems(ui.Center).
								Background(settingsGlassTint(p, 0.56, 0.36)).Border(1, settingsGlassCardBorder(p)).Children(func() {
								in := ui.TextInputBase(c.Key("icon-mono-text-"+proj.ID), &s.settingsProjectIconText).
									Placeholder(monogramLetters(proj.Name)).PlaceholderColor(p.TextSubtle).
									Label(s.tr("Custom text")).Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false)
								if in.Changed() {
									runes := []rune(strings.ToUpper(strings.TrimSpace(s.settingsProjectIconText)))
									if len(runes) > 2 {
										runes = runes[:2]
										s.settingsProjectIconText = string(runes)
									}
									applyIcon("monogram", curColor, "", string(runes))
								}
							})
						})
					}

					// Footer: Reset to Automatic
					ui.Row(c).FillWidth().Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).
						AlignItems(ui.Center).Justify(ui.End).Children(func() {
						lobeBtn(c, p, "icon-reset-auto-"+proj.ID, s.tr("Reset icon"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.Undo2(),
						}).OnClick(func() {
							s.settingsProjectIconText = ""
							s.updateProject(app.ProjectUpdateParams{ProjectID: proj.ID, ResetIcon: true})
							s.settingsProjectIconPopOpen = false
						})
					})
				})
			})
		})
	})
}
