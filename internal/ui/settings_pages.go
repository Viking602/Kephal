package ui

import (
	"errors"
	"fmt"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// Tab 2: Shortcuts (flat hairline table directly on canvas)
func (s *desktop) settingsShortcutsPage() {
	s.settingsPageHeaderReactive(
		s.trSig("Shortcuts"),
		s.trSig("Keyboard shortcuts for fast navigation across sessions, panels, and commands."),
		nil,
	)

	type hkItem struct {
		label func() string
		desc  func() string
		keys  string
	}
	navKeys := []hkItem{
		{s.trSig("Command palette"), s.trSig("Jump to any session or run quick commands"), "mod+k"},
		{s.trSig("New session"), s.trSig("Create a new session in the current project"), "mod+n"},
		{s.trSig("Toggle sidebar"), s.trSig("Show or hide the left session list"), "mod+b"},
		{s.trSig("Settings"), s.trSig("Open or close this settings page"), "mod+comma"},
	}
	workKeys := []hkItem{
		{s.trSig("Send"), s.trSig("Send or queue the current message in composer"), "mod+enter"},
		{s.trSig("Model picker"), s.trSig("Open or close the agent and model picker"), "mod+m"},
		{s.trSig("Toggle workspace panel"), s.trSig("Show or hide Files, Changes, and Handoffs"), "mod+backslash"},
		{s.trSig("Toggle Git log"), s.trSig("Open or collapse the Git branch commit log"), "mod+j"},
		{s.trSig("Archive session"), s.trSig("Archive or unarchive the active session"), "mod+e"},
	}

	renderGroup := func(title func() string, items []hkItem) {
		s.settingsFlatGroupReactive(title, func() {
			for i, item := range items {
				hk := item
				hasDivider := i < len(items)-1
				s.settingsFlatRowReactive(hk.label, hk.desc, func() bool { return hasDivider }, func() {
					display.Hotkey(hk.keys, display.HotkeyProps{Size: ltheme.Middle})
				})
			}
		})
	}
	renderGroup(s.trSig("Navigation"), navKeys)
	renderGroup(s.trSig("Conversation & Workspace"), workKeys)
}

// Tab 3: Data & Storage (flat hairline rows + quiet destructive action row)
func (s *desktop) settingsStoragePage() {
	rx := s.rxInit()
	s.settingsPageHeaderReactive(
		s.trSig("Data & Storage"),
		s.trSig("Inspect storage paths, detected CLIs, and manage the background worker process."),
		nil,
	)

	dataDirFn := func() string {
		_ = rx.settingsRev.Get()
		if s.settingsDataDir != "" {
			return s.settingsDataDir
		}
		return s.client.DataDir
	}
	settingsPathFn := func() string {
		dir := dataDirFn()
		if dir == "" {
			return ""
		}
		return filepath.Join(dir, "settings.json")
	}

	s.settingsFlatGroupReactive(s.trSig("Storage & Environment"), func() {
		readyLabel := func() string {
			_ = rx.probesRev.Get()
			_ = rx.language.Get()
			return fmt.Sprintf("%d / %d %s", len(s.availableRuntimes()), len(domain.RegisteredRuntimes()), s.tr("ready"))
		}
		s.settingsFlatRowReactive(
			s.trSig("Detected agents"),
			s.trSig("CLI availability and version detection for this machine."),
			func() bool { return true },
			func() {
				ui.Row().Style(style.Gap(10), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Text(readyLabel).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontFeatures("tnum"), style.FontSize(12.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true),
					)
					manageBtn := ui.ButtonBase().Key("storage-manage-agents").Label(s.trSig("Manage")).Style(
						style.Height(28), style.Padding(0, 8, 0, 10), style.Gap(4), style.Radius(8),
						style.Align(style.Center), style.BorderWidth(1), style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.Background(settingsGlassControlBg(p, false)),
								style.BorderColor(settingsGlassCardBorder(p)),
								style.Hover(
									style.Background(settingsGlassControlBg(p, true)),
									style.BorderColor(p.BorderStrong),
								),
								p.TransitionAttr,
							)
						}),
					)
					manageBtn.Children(func() {
						ui.Text(s.trSig("Manage")).Style(
							style.FontSize(12), style.FontWeight(540),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true),
						)
						ui.Icon(kubai.ChevronRight()).Style(
							style.FontSize(13),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.NoShrink(true),
						)
					}).OnClick(func() { s.openSettings(1, s.settingsRuntime) })
				})
			},
		)

		s.settingsFlatRowReactive(
			s.trSig("Data directory"),
			s.trSig("Stores SQLite state, isolated Git worktrees, logs, and settings."),
			func() bool { return settingsPathFn() != "" },
			func() {
				ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
					ui.Text(dataDirFn).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(12),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(280),
					).Selectable()
					ui.Dynamic(func() {
						dir := dataDirFn()
						if dir != "" {
							action.CopyButton(dir, action.CopyButtonProps{Size: ltheme.Small}).Key("copy-data-dir")
						}
					})
				})
			},
		)

		ui.Show(func() bool { return settingsPathFn() != "" }, func() {
			s.settingsFlatRowReactive(
				s.trSig("Runtime settings file"),
				s.trSig("Persisted JSON file for CLI executables, permissions, and extra args."),
				func() bool { return false },
				func() {
					ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
						ui.Text(settingsPathFn).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(280),
						).Selectable()
						ui.Dynamic(func() {
							sp := settingsPathFn()
							if sp != "" {
								action.CopyButton(sp, action.CopyButtonProps{Size: ltheme.Small}).Key("copy-settings-file")
							}
						})
					})
				},
			)
		})
	})

	s.settingsFlatGroupReactive(s.trSig("Background daemon"), func() {
		s.settingsFlatRowReactive(s.trSig("Daemon updates"),
			s.trSig("Kephal checks for daemon updates at startup and applies them when idle. Closing the window keeps the daemon running."),
			nil, func() { s.daemonRestartButton("storage-restart-daemon") })
	})

	// Quiet destructive action row (Cindy DESIGN.md §473: flat row + danger-outlined button, no red box)
	s.settingsFlatGroupReactive(s.trSig("Danger zone"), func() {
		s.settingsFlatRowReactive(
			s.trSig("Background daemon"),
			s.trSig("Stop running tasks and close the background service."),
			func() bool { return false },
			func() {
				doShutdown := func() {
					s.setSettingsOpen(false)
					s.ask(s.tr("Stop daemon and quit"), func() {
						s.flushDraft(s.selected)
						s.call("shutdown", nil, nil, func(err error) {
							if err == nil {
								s.closing.Store(true)
								s.shuttingDown = true
								if s.win != nil {
									s.win.Close()
								}
							}
						})
					})
				}
				disFn := func() bool { return !rx.connected.Get() }
				ui.Show(func() bool { return s.pal().Nebula }, func() {
					nebulaDangerButton(s.pal, "shutdown-daemon", s.trSig("Stop daemon and quit"), kubai.Power(), 28, false, disFn, doShutdown)
				}, func() {
					lobeBtn(s.pal, "shutdown-daemon", s.trSig("Stop daemon and quit"), btnOpts{
						Variant:    action.Default,
						Size:       ltheme.Small,
						Icon:       kubai.Power(),
						Danger:     true,
						DisabledFn: disFn,
					}).OnClick(doShutdown)
				})
			},
		)
	})
}

func (s *desktop) daemonRestartSignal() *ui.Signal[bool] {
	if s.daemonRestarting == nil {
		s.daemonRestarting = ui.NewSignal(false)
	}
	return s.daemonRestarting
}

func (s *desktop) daemonRestartButton(key string) {
	settingsGlassButton(s.pal, key, s.trSig("Restart and update daemon"), kubai.RefreshCw(), false,
		s.daemonRestartSignal().Get, s.daemonRestartRequests == nil, func() { s.requestDaemonRestart(app.PrepareRestartParams{}) })
}

func (s *desktop) requestDaemonRestart(req app.PrepareRestartParams) {
	if s.daemonRestartSignal().Peek() || s.daemonRestartRequests == nil {
		return
	}
	select {
	case s.daemonRestartRequests <- req:
		s.daemonRestartSignal().Set(true)
		s.retryConnect()
	default:
	}
}

func (s *desktop) finishDaemonRestart(err error) {
	s.daemonRestartSignal().Set(false)
	if err == nil {
		s.pushSaveToast(s.tr("Daemon restarted with the installed version"))
		return
	}
	var busy *app.DaemonBusyError
	if !errors.As(err, &busy) {
		s.pushErrorToast(err.Error())
		return
	}
	msg := s.tr("The daemon is processing work. Restarting now will interrupt active tasks and close its terminals.")
	if busy.Info.HasWork() {
		i := busy.Info
		msg = fmt.Sprintf(s.tr("Active runs: %d · DAG runs: %d · Terminals: %d · Background jobs: %d. Restarting now will interrupt this work."),
			i.ActiveRuns, i.ActiveDAGRuns, i.ActiveTerminals, i.ActiveJobs)
	} else if busy.Info.BuildID == "" {
		msg = s.tr("This older daemon cannot report active work. Restarting now may interrupt tasks and close terminals.")
	}
	s.askWith(s.tr("Restart and update daemon"), msg, s.tr("Restart now"), func() {
		s.requestDaemonRestart(app.PrepareRestartParams{BuildID: busy.Info.BuildID, PID: busy.Info.PID, Force: true})
	})
}

// Tab 4: Usage & stats (Kephal Horizontal Quota Deck + 7-Day Reset Schedule + Telemetry Bento)
func (s *desktop) settingsUsagePage(narrow func() bool) {
	rx := s.rxInit()
	s.settingsPageHeaderReactive(
		s.trSig("Usage & stats"),
		s.trSig("Overview of sessions, agent turns, token usage, and project activity on this machine."),
		func() {
			settingsGlassButton(
				s.pal,
				"usage-header-refresh",
				s.trSig("Refresh quota"),
				kubai.RefreshCw(),
				true,
				func() bool {
					_ = rx.probesRev.Get()
					_ = rx.usageRev.Get()
					return s.probing || s.providerQuotasLoading
				},
				false,
				func() {
					s.probeForceQuota()
					s.loadUsageStats()
				},
			)
		},
	)

	s.settingsQuotaDashboard(narrow)
	s.settingsUsageTelemetryDeck(narrow)
}

// --- Tab 5: Project Settings (unified frosted glass section cards) ---

func (s *desktop) settingsProjectsPage() {
	rx := s.rxInit()

	allProjectsMemo := ui.NewMemoFunc(func() []domain.Project {
		_ = rx.projects.Get()
		_ = rx.settingsRev.Get()
		return s.sortedAllProjects()
	}, nil)

	resolveActiveProject := func() domain.Project {
		all := allProjectsMemo.Get()
		if len(all) == 0 {
			return domain.Project{}
		}
		if id := rx.settingsProjectID.Get(); id != "" {
			if pr := s.projectFor(id); pr.ID != "" {
				return pr
			}
		}
		if curID := rx.project.Get(); curID != "" {
			if cur := s.projectFor(curID); cur.ID != "" {
				return cur
			}
		}
		return all[0]
	}

	type projSyncState struct {
		id       string
		name     string
		iconText string
	}
	ui.Watch(func() projSyncState {
		pr := resolveActiveProject()
		iconText := ""
		if pr.Icon != nil {
			iconText = pr.Icon.Text
		}
		return projSyncState{id: pr.ID, name: pr.Name, iconText: iconText}
	}, func(cur, prev projSyncState) {
		if cur.id == "" {
			return
		}
		if s.settingsProjectID != cur.id {
			s.settingsProjectID = cur.id
		}
		if rx.settingsProjectID.Peek() != cur.id {
			rx.settingsProjectID.Set(cur.id)
		}
		if s.settingsProjectNameID != cur.id || (cur.name != prev.name && !s.settingsProjectNameFocused) {
			s.settingsProjectNameID = cur.id
			s.settingsProjectNameDraft = cur.name
			if rx.settingsProjectNameDraft.Peek() != cur.name {
				rx.settingsProjectNameDraft.Set(cur.name)
			}
			if cur.id != prev.id {
				s.settingsProjectNameFocused = false
			}
		}
		if cur.id != prev.id || cur.iconText != prev.iconText {
			s.settingsProjectIconText = cur.iconText
			if rx.settingsProjectIconText.Peek() != cur.iconText {
				rx.settingsProjectIconText.Set(cur.iconText)
			}
		}
	})

	ui.Watch(rx.settingsProjectNameDraft.Get, func(v, _ string) {
		s.settingsProjectNameDraft = v
	})
	ui.Watch(rx.settingsProjectWorkspaceMenu.Get, func(v, _ bool) {
		s.settingsProjectWorkspaceMenu = v
	})

	ui.Show(func() bool { return len(allProjectsMemo.Get()) == 0 }, func() {
		s.settingsPageHeaderReactive(
			s.trSig("Project"),
			s.trSig("Add a project from the sidebar to configure it here."),
			nil,
		)
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(32, 24), style.Gap(12), style.Radius(radiusCard),
			style.Overflow(style.Clip), style.Align(style.Center), style.BorderWidth(1),
			style.BorderColor(s.palColor(settingsGlassCardBorder)),
			style.Shadow(func() style.BoxShadow {
				return style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(s.pal())}
			}),
		).MaterialFunc(func() ui.Material {
			return settingsGlassCardMaterial(s.pal())
		}).Children(func() {
			ui.Box().Style(
				style.Width(40), style.Height(40), style.Radius(10),
				style.Align(style.Center), style.Justify(style.Center),
				style.Background(s.palColor(func(p palette) style.Color { return p.AccentSurface })),
				style.BorderWidth(1),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.24) })),
			).Children(func() {
				ui.Icon(kubai.FolderPlus()).Style(
					style.FontSize(20),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				)
			})
			ui.Text(s.trSig("No projects added yet.")).Style(
				style.FontSize(14), style.FontWeight(600),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Text(s.trSig("Add a project from the sidebar to configure it here.")).Style(
				style.FontSize(12.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			)
			lobeBtn(s.pal, "settings-proj-empty-add", s.trSig("Add project"), btnOpts{
				Variant:    action.Primary,
				Size:       ltheme.Middle,
				Icon:       kubai.FolderPlus(),
				DisabledFn: func() bool { return !rx.connected.Get() },
			}).OnClick(s.pickProject)
		})
	}, func() {
		// 1. Top Scope Sentence Bar: Applying settings for [Project ⌄] ... [+ Add project]
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Padding(0, 2)).Children(func() {
			ui.Text(s.trSig("Applying settings for")).Style(
				style.FontSize(13.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				style.SingleLine(true), style.NoShrink(true),
			)
			s.settingsProjectScopeSelector(resolveActiveProject, allProjectsMemo.Get)
			ui.Spacer()
			settingsGlassButton(
				s.pal,
				"settings-projects-add",
				s.trSig("Add project"),
				kubai.FolderPlus(),
				true,
				false,
				func() bool { return !rx.connected.Get() },
				s.pickProject,
			)
		})

		// 2. Project detail sections with smooth reveal when switching selected project
		projOrderFn := func() int {
			curID := resolveActiveProject().ID
			for i, pr := range allProjectsMemo.Get() {
				if pr.ID == curID {
					return i
				}
			}
			return 0
		}

		projBody := ui.Column().Key("settings-proj-body").Style(style.Width(style.Fill), style.Gap(16))
		s.applyTabContentReveal(
			projBody,
			"settings-proj-reveal",
			func() string { return "proj:" + resolveActiveProject().ID },
			projOrderFn,
			settingsSubRevealDur,
			10,
			false,
			s.reduceMotion,
		)
		projBody.Children(func() {
			// Harmonized Frosted Info Callout Strip
			ui.Row().Style(
				style.Width(style.Fill), style.Padding(11, 14), style.Gap(9), style.Radius(12),
				style.Overflow(style.Clip), style.Align(style.Center), style.BorderWidth(1),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.24) })),
			).MaterialFunc(func() ui.Material {
				p := s.pal()
				return translucentGlassMaterial(p, settingsSurfaceBase(p), 0.42, 0.36)
			}).Children(func() {
				ui.Icon(kubai.Info()).Style(
					style.FontSize(14.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					style.NoShrink(true),
				)
				ui.Text(s.trSig("Manage this project's name, icon, pin/archive status, default model, and workspace mode here.")).Style(
					style.FontSize(12.5), style.LineHeight(1.4),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.Grow(1), style.MinWidth(0),
				)
			})

			activeIDMemo := ui.NewMemoFunc(func() string { return resolveActiveProject().ID }, nil)
			ui.Dynamic(func() {
				projID := activeIDMemo.Get()
				if projID == "" {
					return
				}
				projFn := func() domain.Project {
					_ = rx.projects.Get()
					_ = rx.settingsRev.Get()
					return s.projectFor(projID)
				}
				commitName := func() {
					pr := ui.Untrack(projFn)
					next := strings.TrimSpace(rx.settingsProjectNameDraft.Peek())
					if next == "" {
						s.settingsProjectNameDraft = pr.Name
						rx.settingsProjectNameDraft.Set(pr.Name)
						return
					}
					if next == pr.Name {
						return
					}
					s.updateProject(app.ProjectUpdateParams{
						ProjectID: pr.ID,
						Name:      &next,
					})
				}

				ui.Column().Key("settings-proj-sections-"+projID).Style(style.Width(style.Fill), style.Gap(16)).Children(func() {
					// Section 1: Project Overview (Name, Project Icon, Pin, Archive)
					s.settingsFlatGroupReactive(nil, func() {
						// Row: Name
						canResetName := func() bool {
							pr := projFn()
							base := lastPathSegment(pr.Path)
							return base != "" && pr.Name != base
						}
						s.settingsBoxRowReactive(
							s.trSig("Name"),
							s.trSig("The name for this project in the sidebar and session lists."),
							func() bool { return true },
							func() {
								ui.Show(canResetName, func() {
									s.settingsResetIconButtonReactive("proj-name-reset-"+projID, s.trSig("Reset name"), func() {
										pr := ui.Untrack(projFn)
										n := lastPathSegment(pr.Path)
										if n == "" {
											return
										}
										s.settingsProjectNameDraft = n
										rx.settingsProjectNameDraft.Set(n)
										s.updateProject(app.ProjectUpdateParams{ProjectID: pr.ID, Name: &n})
									})
								})
							},
							func() {
								box := ui.Row().Style(style.Width(240), style.Height(32), style.Padding(0, 10), style.Align(style.Center))
								styleGlassField(box, s.pal, nil)
								box.Children(func() {
									in := glassTextInput(s.pal, rx.settingsProjectNameDraft)
									in.OnSubmit(commitName).
										Key("proj-name-input-"+projID).
										Label(s.trSig("Project name")).
										FocusRing(false).
										Style(
											style.Grow(1), style.MinWidth(0), style.FontSize(13),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										).
										OnFocus(func(focused bool) {
											wasFocused := s.settingsProjectNameFocused
											s.settingsProjectNameFocused = focused
											if wasFocused && !focused {
												commitName()
											}
										})
								})
							},
						)

						// Row: Project Icon
						iconDescFn := func() string {
							_ = rx.language.Get()
							pr := projFn()
							if pr.Icon == nil || pr.Icon.IsZero() {
								return s.tr("Automatic")
							}
							if pr.Icon.Kind == "lucide" && pr.Icon.Name != "" {
								desc := pr.Icon.Name
								if pr.Icon.Color != "" {
									desc += " · " + pr.Icon.Color
								}
								return desc
							}
							lbl := strings.TrimSpace(pr.Icon.Text)
							if lbl == "" {
								lbl = monogramLetters(pr.Name)
							}
							desc := strings.ToUpper(lbl)
							if pr.Icon.Color != "" {
								desc += " · " + pr.Icon.Color
							}
							return desc
						}
						s.settingsBoxRowReactive(
							s.trSig("Project icon"),
							iconDescFn,
							func() bool { return true },
							func() {
								ui.Show(func() bool {
									pr := projFn()
									return pr.Icon != nil && !pr.Icon.IsZero()
								}, func() {
									s.settingsResetIconButtonReactive("proj-icon-reset-"+projID, s.trSig("Reset icon"), func() {
										s.settingsProjectIconText = ""
										rx.settingsProjectIconText.Set("")
										s.updateProject(app.ProjectUpdateParams{ProjectID: projID, ResetIcon: true})
									})
								})
							},
							func() {
								s.settingsProjectIconControl(projID, projFn)
							},
						)

						// Row: Pin
						s.settingsBoxRowReactive(
							s.trSig("Pin"),
							s.trSig("Pinned projects come first in project pickers."),
							func() bool { return true },
							nil,
							func() {
								nebulaToggleSwitch(
									s.pal,
									"proj-pin-switch-"+projID,
									s.trSig("Pin project"),
									func() bool { return projFn().Pinned },
									false,
									func(next bool) {
										s.updateProject(app.ProjectUpdateParams{
											ProjectID: projID,
											Pinned:    &next,
										})
									},
								)
							},
						)

						// Row: Archive
						archiveDescFn := func() string {
							_ = rx.language.Get()
							if projFn().Archived {
								return s.tr("Hidden from project pickers. Threads and files are kept.")
							}
							return s.tr("Hides the project from project pickers. Threads and files are kept.")
						}
						archiveBtnLabelFn := func() string {
							_ = rx.language.Get()
							if projFn().Archived {
								return s.tr("Unarchive")
							}
							return s.tr("Archive")
						}
						archiveAriaLabelFn := func() string {
							pr := projFn()
							return archiveBtnLabelFn() + ": " + pr.Name
						}
						s.settingsBoxRowReactive(
							s.trSig("Archive"),
							archiveDescFn,
							func() bool { return false },
							nil,
							func() {
								settingsGlassButton(s.pal, "proj-archive-btn-"+projID, archiveBtnLabelFn, nil, false, false, false, func() {
									next := !ui.Untrack(projFn).Archived
									s.updateProject(app.ProjectUpdateParams{
										ProjectID: projID,
										Archived:  &next,
									})
								}).Label(archiveAriaLabelFn)
							},
						)
					})

					// Section 2: New sessions (Default Model + Effort/Speed + Workspace mode)
					effRTFn := func() string {
						_ = rx.probesRev.Get()
						_ = rx.prefsRev.Get()
						pr := projFn()
						if pr.DefaultRuntime != "" {
							return pr.DefaultRuntime
						}
						if s.prefs.LastRuntime != "" && s.probes[s.prefs.LastRuntime].Available {
							return s.prefs.LastRuntime
						}
						if avail := s.availableRuntimes(); len(avail) > 0 {
							return avail[0]
						}
						return "codex"
					}
					hasModelOverrideFn := func() bool {
						pr := projFn()
						return pr.DefaultRuntime != "" || pr.DefaultModel != "" ||
							pr.DefaultEffort != domain.EffortDefault || pr.DefaultServiceTier != domain.TierDefault
					}
					modelDescFn := func() string {
						_ = rx.language.Get()
						desc := s.tr("Model for new sessions in this project.")
						if !hasModelOverrideFn() {
							desc += " " + s.tr("Follow global default") + "."
						}
						return desc
					}

					s.settingsFlatGroupReactive(s.trSig("New sessions"), func() {
						s.settingsBoxRowReactive(
							s.trSig("Model"),
							modelDescFn,
							func() bool { return true },
							func() {
								ui.Show(hasModelOverrideFn, func() {
									s.settingsResetIconButtonReactive("proj-model-reset-"+projID, s.trSig("Reset to global default"), func() {
										s.updateProject(app.ProjectUpdateParams{
											ProjectID:          projID,
											ResetModelDefaults: true,
										})
									})
								})
							},
							func() {
								// Fused single capsule showing [Logo] Model Effort ⌄, opening full 3-pane picker directly
								s.composerModelPopoverReactive(func() composerPickerOpts {
									pr := projFn()
									effRT := effRTFn()
									rtCfg := s.runtimeSettings.ConfigFor(effRT)
									return composerPickerOpts{
										Key:            "proj-default-model-" + projID,
										AllowSwitchRT:  true,
										RuntimeID:      effRT,
										Model:          pr.DefaultModel,
										FallbackModel:  rtCfg.Model,
										Effort:         pr.DefaultEffort,
										SpeedTier:      pr.DefaultServiceTier,
										PermissionMode: rtCfg.Mode,
										Disabled:       false,
										QuickOpen:      &s.settingsProjectEffortPopOpen,
										FullOpen:       &s.settingsProjectModelPopOpen,
										StartFull:      true,
										OnSelectModel: func(rt, model string) {
											r, m := rt, model
											s.updateProject(app.ProjectUpdateParams{
												ProjectID:      projID,
												DefaultRuntime: &r,
												DefaultModel:   &m,
											})
										},
										OnSelectEffort: func(next domain.EffortLevel) {
											r, e := ui.Untrack(effRTFn), next
											s.updateProject(app.ProjectUpdateParams{
												ProjectID:      projID,
												DefaultRuntime: &r,
												DefaultEffort:  &e,
											})
										},
										OnSelectSpeed: func(next domain.ServiceTier) {
											r, sp := ui.Untrack(effRTFn), next
											s.updateProject(app.ProjectUpdateParams{
												ProjectID:          projID,
												DefaultRuntime:     &r,
												DefaultServiceTier: &sp,
											})
										},
									}
								})
							},
						)

						// Row: Workspace mode
						s.settingsBoxRowReactive(
							s.trSig("Workspace"),
							s.trSig("Where new sessions in this project start."),
							func() bool { return false },
							nil,
							func() {
								ui.Show(func() bool { return !projFn().HasGitBaseline() }, func() {
									ui.Row().Style(
										style.Height(30), style.Padding(0, 10), style.Gap(6), style.Radius(8),
										style.Align(style.Center),
										style.Background(s.palColor(func(p palette) style.Color { return p.Surface })),
										style.BorderWidth(1),
										style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
									).Children(func() {
										ui.Icon(kubai.Folder()).Style(
											style.FontSize(13),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
											style.NoShrink(true),
										)
										ui.Text(s.trSig("Plain folder mode")).Style(
											style.FontSize(12.5),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
											style.SingleLine(true),
										)
									})
								}, func() {
									effWSFn := func() domain.WorkspaceMode { return projFn().EffectiveWorkspaceMode() }
									wsLabelFn := func() string {
										_ = rx.language.Get()
										if effWSFn() == domain.WorkspaceWorktree {
											return s.tr("Isolated worktree")
										}
										return s.tr("Current checkout")
									}
									wsItemsFn := func() []overlay.MenuItem {
										_ = rx.language.Get()
										effWS := effWSFn()
										return []overlay.MenuItem{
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
									}
									liquidDropdownMenu(
										"proj-ws-mode-"+projID,
										rx.settingsProjectWorkspaceMenu,
										wsItemsFn,
										s.pal,
										s.themeWaveActive,
										func(trigger ui.Element) {
											trigger.Label(func() string { return s.tr("Workspace") + ": " + wsLabelFn() }).Style(
												style.Height(30), style.Padding(0, 10), style.Gap(8), style.Radius(8),
												style.Align(style.Center), style.BorderWidth(1), style.Cursor(style.CursorPointer),
												style.Dynamic(func() style.Attr {
													p := s.pal()
													if rx.settingsProjectWorkspaceMenu.Get() {
														return style.Of(
															style.Background(settingsGlassControlBg(p, true)),
															style.BorderColor(p.BorderStrong),
															p.TransitionAttr,
														)
													}
													return style.Of(
														style.Background(settingsGlassControlBg(p, false)),
														style.BorderColor(settingsGlassCardBorder(p)),
														style.Hover(
															style.Background(settingsGlassControlBg(p, true)),
															style.BorderColor(p.BorderStrong),
														),
														p.TransitionAttr,
													)
												}),
											).Children(func() {
												ui.Text(wsLabelFn).Style(
													style.FontSize(12.5), style.FontWeight(500),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
													style.SingleLine(true),
												)
												ui.Icon(kubai.ChevronDown()).Style(
													style.FontSize(13),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
													style.NoShrink(true),
												)
											})
										},
										func(chosenWS string) {
											nextWS := domain.WorkspaceMode(chosenWS)
											if nextWS != ui.Untrack(effWSFn) {
												s.updateProject(app.ProjectUpdateParams{
													ProjectID:     projID,
													WorkspaceMode: &nextWS,
												})
											}
										},
									)
								})
							},
						)
					})

					// Section 3: Project Extension Overrides (Skills / MCP / Plugins / Hooks)
					ui.Dynamic(func() {
						_ = rx.extRev.Get()
						s.settingsProjectExtensionsSection(s.palPeek(), projFn())
					})

					// Section 4: Checkouts (Local folder & Git repository status)
					s.settingsFlatGroupReactive(s.trSig("Checkouts"), func() {
						ui.Row().Style(
							style.Width(style.Fill), style.Padding(11, 18),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
							style.BorderWidth(0, 0, 1, 0),
						).Children(func() {
							ui.Text(s.trSig("Local checkout directory and Git status. Removing a project never touches files on disk.")).Style(
								style.FontSize(12), style.LineHeight(1.45),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
						})
						ui.Row().Style(style.Width(style.Fill), style.Padding(14, 18), style.Gap(14), style.Align(style.Center)).Children(func() {
							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
								ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
									ui.Text(func() string {
										_ = rx.hostName.Get()
										return s.displayHostName()
									}).Style(
										style.FontSize(13.5), style.FontWeight(580),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true),
									)
									ui.Show(func() bool {
										pr := projFn()
										return pr.HasGitBaseline() && pr.Branch != ""
									}, func() {
										ui.Row().Style(
											style.Height(20), style.Padding(0, 7), style.Gap(4), style.Radius(999),
											style.Align(style.Center), style.NoShrink(true),
											style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.54, 0.42) })),
											style.BorderWidth(1),
											style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
										).Children(func() {
											ui.Icon(kubai.GitBranch()).Style(
												style.FontSize(10.5),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
												style.NoShrink(true),
											)
											ui.Text(func() string { return projFn().Branch }).Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontSize(11),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
												style.SingleLine(true),
											)
										})
									}, func() {
										ui.Text(s.trSig("Plain folder mode")).Style(
											style.FontSize(11),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.Padding(1, 7), style.Radius(999),
											style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.54, 0.42) })),
											style.BorderWidth(1),
											style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
											style.SingleLine(true), style.NoShrink(true),
										)
									})
								})
								ui.Show(func() bool { return projFn().Path != "" }, func() {
									ui.Text(func() string { return projFn().Path }).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(12),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true), style.Ellipsis("…"),
									).Selectable()
								})
							})

							ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
								ui.Show(func() bool { return projFn().Path != "" }, func() {
									ui.Dynamic(func() {
										path := projFn().Path
										if path != "" {
											action.CopyButton(path, action.CopyButtonProps{Size: ltheme.Small}).Key("proj-copy-path-" + projID)
										}
									})
									openLabelFn := func() string {
										_ = rx.language.Get()
										if runtime.GOOS == "darwin" {
											return s.tr("Open in Finder")
										}
										return s.tr("Open folder")
									}
									settingsGlassButton(s.pal, "proj-open-folder-"+projID, openLabelFn, kubai.FolderOpen(), false, false, false, func() {
										s.openFolderInOS(ui.Untrack(projFn).Path)
									})
								})
							})
						})
					})

					// Section 5: Danger (Remove project without touching files on disk)
					s.settingsFlatGroupReactive(s.trSig("Danger"), func() {
						s.settingsBoxRowReactive(
							s.trSig("Remove project"),
							s.trSig("Deletes the project entry and its sessions. Files on disk are not touched."),
							func() bool { return false },
							nil,
							func() {
								ariaLabel := func() string {
									_ = rx.language.Get()
									return s.tr("Remove project") + ": " + projFn().Name
								}
								disFn := func() bool { return !rx.connected.Get() }
								doRemove := func() {
									s.confirmRemoveProject(ui.Untrack(projFn))
								}
								ui.Show(func() bool { return s.pal().Nebula }, func() {
									nebulaDangerButton(s.pal, "settings-remove-proj-"+projID, s.trSig("Remove project"), kubai.Trash2(), 28, false, disFn, doRemove).
										Label(ariaLabel)
								}, func() {
									lobeBtn(s.pal, "settings-remove-proj-"+projID, s.trSig("Remove project"), btnOpts{
										Variant:    action.Default,
										Size:       ltheme.Small,
										Icon:       kubai.Trash2(),
										Danger:     true,
										DisabledFn: disFn,
									}).Label(ariaLabel).OnClick(doRemove)
								})
							},
						)
					})
				})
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

func (s *desktop) settingsProjectScopeSelector(currentFn func() domain.Project, allProjectsFn func() []domain.Project) {
	rx := s.rxInit()
	ui.Watch(rx.settingsProjectPopOpen.Get, func(v, _ bool) {
		s.settingsProjectPopOpen = v
	})
	ui.Watch(rx.settingsProjectQuery.Get, func(v, _ string) {
		s.settingsProjectQuery = v
	})

	trigger := ui.ButtonBase().Key("settings-project-scope-trigger").Label(func() string {
		_ = rx.language.Get()
		return s.tr("Project") + ": " + currentFn().Name
	}).Style(
		style.Height(30), style.Padding(0, 10, 0, 8), style.Gap(7), style.Radius(radiusControl),
		style.Align(style.Center), style.BorderWidth(1), style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			var sh style.Attr
			if !glassIsSolid(p.GlassLevel) {
				sh = style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 4, Spread: 0, Color: settingsGlassCardShadow(p)})
			}
			if rx.settingsProjectPopOpen.Get() {
				return style.Of(
					style.Background(settingsGlassControlBg(p, true)),
					style.BorderColor(p.BorderStrong),
					sh,
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(settingsGlassControlBg(p, false)),
				style.BorderColor(settingsGlassCardBorder(p)),
				style.Hover(
					style.Background(settingsGlassControlBg(p, true)),
					style.BorderColor(p.BorderStrong),
				),
				sh,
				p.TransitionAttr,
			)
		}),
	)
	trigger.Children(func() {
		ui.Dynamic(func() {
			projectBadge(currentFn(), func() bool { return s.pal().Dark }, 18)
		})
		ui.Text(func() string { return currentFn().Name }).Style(
			style.FontSize(13), style.FontWeight(560),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(200),
		)
		ui.Show(func() bool { return currentFn().Archived }, func() {
			ui.Text(s.trSig("Archived")).Style(
				style.FontSize(10.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.Padding(1, 5), style.Radius(4),
				style.Background(s.palColor(func(p palette) style.Color { return p.Surface })),
				style.SingleLine(true), style.NoShrink(true),
			)
		})
		ui.Icon(kubai.ChevronDown()).Style(
			style.FontSize(13),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
			style.NoShrink(true),
		)
	}).OnClick(func() {
		next := !rx.settingsProjectPopOpen.Peek()
		s.settingsProjectPopOpen = next
		rx.settingsProjectPopOpen.Set(next)
		if next {
			s.settingsProjectQuery = ""
			rx.settingsProjectQuery.Set("")
		}
	})

	ui.PopoverBase(trigger, rx.settingsProjectPopOpen, func(panel ui.Element) {
		panel.Key("settings-project-scope-pop").Style(
			style.Width(296), style.Radius(radiusShell), style.BorderWidth(1),
			style.Overflow(style.Clip),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.BorderColor(liquidGlassBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: liquidGlassShadow(p)}),
					style.TextColor(p.Text),
					motion.Popup(),
				)
			}),
		).MaterialFunc(func() ui.Material {
			return liquidDropdownMaterial(s.pal(), false)
		})

		panel.Children(func() {
			ui.Column().Style(style.Width(style.Fill)).Children(func() {
				// Search bar when there are multiple projects
				ui.Show(func() bool { return len(allProjectsFn()) > 3 }, func() {
					ui.Row().Style(
						style.Width(style.Fill), style.Height(36), style.Padding(0, 10), style.Gap(7),
						style.Align(style.Center),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						style.BorderWidth(0, 0, 1, 0),
					).Children(func() {
						ui.Icon(kubai.Search()).Style(
							style.FontSize(13),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
							style.NoShrink(true),
						)
						in := glassTextInput(s.pal, rx.settingsProjectQuery)
						in.Placeholder(s.trSig("Search projects…")).
							Key("settings-proj-scope-search").
							Label(s.trSig("Search projects…")).
							FocusRing(false).
							Style(
								style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.Grow(1), style.MinWidth(0), style.FontSize(12.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
					})
				})

				ui.ScrollView().Key("settings-proj-scope-list").Style(style.MaxHeight(280), style.Width(style.Fill)).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Padding(5, scrollbarGutter, 5, 5), style.Gap(1)).Children(func() {
						ui.Dynamic(func() {
							q := strings.ToLower(strings.TrimSpace(rx.settingsProjectQuery.Get()))
							var activeList, archivedList []domain.Project
							for _, pr := range allProjectsFn() {
								if q != "" && !strings.Contains(strings.ToLower(pr.Name+" "+pr.Path), q) {
									continue
								}
								if pr.Archived {
									archivedList = append(archivedList, pr)
								} else {
									activeList = append(activeList, pr)
								}
							}
							if len(activeList) == 0 && len(archivedList) == 0 {
								ui.Row().Style(style.Width(style.Fill), style.Padding(16, 10), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
									ui.Text(s.trSig("No matching projects.")).Style(
										style.FontSize(12.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									)
								})
								return
							}

							renderItem := func(pr domain.Project) {
								item := pr
								selFn := func() bool { return item.ID == currentFn().ID }
								row := ui.ButtonBase().Key("settings-scope-opt-"+item.ID).Label(item.Name).Style(
									style.Width(style.Fill), style.Padding(7, 8), style.Gap(9), style.Radius(8),
									style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
								)
								styleGlassOptionRow(row, s.pal, selFn)
								row.Children(func() {
									projectBadge(item, func() bool { return s.pal().Dark }, 18)
									ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
										ui.Text(item.Name).Style(
											style.FontSize(12.5), style.FontWeight(490),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true), style.Ellipsis("…"),
										)
										if item.Path != "" {
											ui.Text(item.Path).Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontSize(10.5),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true), style.Ellipsis("…"),
											)
										}
									})
									if item.Pinned && !item.Archived {
										ui.Icon(kubai.Pin()).Style(
											style.FontSize(11.5),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
											style.NoShrink(true),
										)
									}
									ui.Show(selFn, func() {
										ui.Icon(kubai.Check()).Style(
											style.FontSize(13),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
											style.NoShrink(true),
										)
									})
								}).OnClick(func() {
									s.settingsProjectID = item.ID
									rx.settingsProjectID.Set(item.ID)
									s.settingsProjectNameID = ""
									s.settingsProjectPopOpen = false
									rx.settingsProjectPopOpen.Set(false)
									s.bumpSettings()
								})
							}

							for _, pr := range activeList {
								renderItem(pr)
							}
							if len(archivedList) > 0 {
								if len(activeList) > 0 {
									ui.Box().Style(
										style.Width(style.Fill), style.Height(1),
										style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
										style.Margin(4, 6),
									)
								}
								ui.Text(s.trSig("Archived")).Style(
									style.FontSize(11), style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.Padding(4, 8, 2, 8),
								)
								for _, pr := range archivedList {
									renderItem(pr)
								}
							}
						})
					})
				})
			})
		})
	}, ui.Placement{Side: ui.SideBottom, Align: style.Start, Offset: 6})
}

func (s *desktop) settingsProjectIconControl(projID string, projFn func() domain.Project) {
	rx := s.rxInit()
	ui.Watch(rx.settingsProjectIconPopOpen.Get, func(v, _ bool) {
		s.settingsProjectIconPopOpen = v
	})
	ui.Watch(rx.settingsProjectIconText.Get, func(v, _ string) {
		s.settingsProjectIconText = v
	})

	ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.Dynamic(func() {
			projectBadge(projFn(), func() bool { return s.pal().Dark }, 24)
		})

		btn := ui.ButtonBase().Key("proj-choose-icon-"+projID).Label(s.trSig("Choose icon")).Style(
			style.Height(30), style.Padding(0, 11), style.Radius(8),
			style.Align(style.Center), style.BorderWidth(1), style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				if rx.settingsProjectIconPopOpen.Get() {
					return style.Of(
						style.Background(settingsGlassControlBg(p, true)),
						style.BorderColor(p.BorderStrong),
						p.TransitionAttr,
					)
				}
				return style.Of(
					style.Background(settingsGlassControlBg(p, false)),
					style.BorderColor(settingsGlassCardBorder(p)),
					style.Hover(
						style.Background(settingsGlassControlBg(p, true)),
						style.BorderColor(p.BorderStrong),
					),
					p.TransitionAttr,
				)
			}),
		)
		btn.Children(func() {
			ui.Text(s.trSig("Choose icon")).Style(
				style.FontSize(12.5), style.FontWeight(520),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true),
			)
		}).OnClick(func() {
			next := !rx.settingsProjectIconPopOpen.Peek()
			s.settingsProjectIconPopOpen = next
			rx.settingsProjectIconPopOpen.Set(next)
			if next {
				pr := ui.Untrack(projFn)
				txt := ""
				if pr.Icon != nil {
					txt = pr.Icon.Text
				}
				s.settingsProjectIconText = txt
				rx.settingsProjectIconText.Set(txt)
			}
		})

		ui.PopoverBase(btn, rx.settingsProjectIconPopOpen, func(panel ui.Element) {
			panel.Key("proj-icon-pop-"+projID).Style(
				style.Width(284), style.Padding(14), style.Radius(radiusShell), style.BorderWidth(1),
				style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: liquidGlassShadow(p)}),
						style.TextColor(p.Text),
						motion.Popup(),
					)
				}),
			).MaterialFunc(func() ui.Material {
				return liquidPopoverMaterial(s.pal(), false)
			})

			type iconParts struct {
				kind, color, sym, text string
			}
			curIconParts := func() iconParts {
				out := iconParts{kind: "monogram", sym: "folder"}
				pr := projFn()
				if pr.Icon != nil {
					if pr.Icon.Kind == "lucide" {
						out.kind = "lucide"
					}
					out.color = pr.Icon.Color
					if pr.Icon.Name != "" {
						out.sym = pr.Icon.Name
					}
					out.text = pr.Icon.Text
				}
				return out
			}

			applyIcon := func(kind, color, name, text string) {
				ic := &domain.ProjectIcon{
					Kind:  kind,
					Color: color,
					Name:  name,
					Text:  strings.ToUpper(strings.TrimSpace(text)),
				}
				s.updateProject(app.ProjectUpdateParams{
					ProjectID: projID,
					Icon:      ic,
				})
			}

			panel.Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(12)).Children(func() {
					kindIdxFn := func() int {
						if curIconParts().kind == "lucide" {
							return 1
						}
						return 0
					}
					settingsGlassSegmented(s.pal, "project-icon-kind", []string{s.tr("Monogram"), s.tr("Symbol")}, kindIdxFn, func(next int) {
						parts := ui.Untrack(curIconParts)
						if next == 1 {
							applyIcon("lucide", parts.color, parts.sym, "")
						} else {
							applyIcon("monogram", parts.color, "", parts.text)
						}
					})

					// Color swatches row (8 curated T3 colors)
					ui.Column().Style(style.Width(style.Fill), style.Gap(6)).Children(func() {
						ui.Text(s.trSig("Color")).Style(
							style.FontSize(11.5), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
						ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween), style.Align(style.Center)).Children(func() {
							for _, sw := range projectColorSwatches {
								swatch := sw
								b := ui.ButtonBase().Key("icon-col-"+swatch.Key).Label(swatch.Key).Style(
									style.Width(24), style.Height(24), style.Radius(12),
									style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										if curIconParts().color == swatch.Key {
											return style.Of(
												style.BorderWidth(2),
												style.BorderColor(p.Text),
												p.TransitionAttr,
											)
										}
										return p.TransitionAttr
									}),
								)
								b.Children(func() {
									ui.Box().Style(
										style.Width(16), style.Height(16), style.Radius(8),
										style.Background(func() style.Color {
											_, ink := swatch.colors(s.pal().Dark)
											return ink
										}),
									)
								}).OnClick(func() {
									parts := ui.Untrack(curIconParts)
									applyIcon(parts.kind, swatch.Key, parts.sym, parts.text)
								})
							}
						})
					})

					ui.Show(func() bool {
						return curIconParts().kind == "lucide"
					}, func() {
						// 12 Lucide symbol grid (2 rows x 6 cols)
						ui.Column().Style(style.Width(style.Fill), style.Gap(6)).Children(func() {
							ui.Text(s.trSig("Symbol")).Style(
								style.FontSize(11.5), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							)
							for rowIdx := 0; rowIdx < len(projectSymbols); rowIdx += 6 {
								end := min(rowIdx+6, len(projectSymbols))
								ui.Row().Style(style.Width(style.Fill), style.Justify(style.SpaceBetween), style.Gap(4)).Children(func() {
									for _, sym := range projectSymbols[rowIdx:end] {
										sp := sym
										selFn := func() bool {
											return curIconParts().sym == sp.Key
										}
										sb := ui.ButtonBase().Key("icon-sym-"+sp.Key).Label(sp.Key).Style(
											style.Width(38), style.Height(34), style.Radius(8),
											style.Align(style.Center), style.Justify(style.Center),
											style.BorderWidth(1), style.Cursor(style.CursorPointer),
											style.Dynamic(func() style.Attr {
												p := s.pal()
												if selFn() {
													return style.Of(
														style.Background(settingsGlassActivePillBg(p)),
														style.BorderColor(p.Accent.Alpha(0.45)),
														p.TransitionAttr,
													)
												}
												return style.Of(
													style.Background(settingsGlassTint(p, 0.50, 0.34)),
													style.BorderColor(settingsGlassCardBorder(p)),
													style.Hover(
														style.Background(settingsGlassHoverBg(p)),
														style.BorderColor(settingsGlassHoverBorder(p)),
													),
													p.TransitionAttr,
												)
											}),
										)
										sb.Children(func() {
											ui.Icon(sp.Icon()).Style(
												style.FontSize(16),
												style.TextColor(func() style.Color {
													p := s.pal()
													if selFn() {
														return p.Accent
													}
													return p.IconMuted
												}),
											)
										}).OnClick(func() {
											parts := ui.Untrack(curIconParts)
											applyIcon("lucide", parts.color, sp.Key, "")
										})
									}
								})
							}
						})
					}, func() {
						// Custom 1-2 character monogram input
						ui.Column().Style(style.Width(style.Fill), style.Gap(6)).Children(func() {
							ui.Text(s.trSig("Custom text")).Style(
								style.FontSize(11.5), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							)
							box := ui.Row().Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 10), style.Align(style.Center))
							styleGlassField(box, s.pal, nil).Children(func() {
								in := glassTextInput(s.pal, rx.settingsProjectIconText)
								in.Placeholder(func() string { return monogramLetters(projFn().Name) }).
									OnChange(func() {
										val := rx.settingsProjectIconText.Peek()
										runes := []rune(strings.ToUpper(strings.TrimSpace(val)))
										if len(runes) > 2 {
											runes = runes[:2]
											trimmed := string(runes)
											s.settingsProjectIconText = trimmed
											rx.settingsProjectIconText.Set(trimmed)
										}
										parts := ui.Untrack(curIconParts)
										applyIcon("monogram", parts.color, "", string(runes))
									}).
									Key("proj-icon-text-"+projID).
									Label(s.trSig("Custom text")).
									FocusRing(false).
									Style(
										style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.Grow(1), style.MinWidth(0), style.FontSize(13),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									)
							})
						})
					})

					// Footer: Reset to Automatic
					ui.Row().Style(
						style.Width(style.Fill), style.Padding(8, 0, 0, 0),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
						style.Align(style.Center), style.Justify(style.End), style.BorderWidth(1, 0, 0, 0),
					).Children(func() {
						lobeBtn(s.pal, "icon-reset-auto-"+projID, s.trSig("Reset icon"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.Undo2(),
						}).OnClick(func() {
							s.settingsProjectIconText = ""
							rx.settingsProjectIconText.Set("")
							s.updateProject(app.ProjectUpdateParams{ProjectID: projID, ResetIcon: true})
							s.settingsProjectIconPopOpen = false
							rx.settingsProjectIconPopOpen.Set(false)
						})
					})
				})
			})
		}, ui.Placement{Side: ui.SideBottom, Align: style.End, Offset: 6})
	})
}
