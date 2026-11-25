package ui

import (
	"cmp"
	"fmt"
	"maps"
	"slices"
	"strings"
	"time"

	"vortex/internal/app"
	"vortex/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func (v *sessionView) merge(entries []domain.Entry, hasOlder bool) {
	prevOldest := int64(0)
	if len(v.history) > 0 {
		prevOldest = v.history[0].Seq
	}
	index := make(map[string]int, len(v.history))
	for i, entry := range v.history {
		index[entry.ID] = i
	}
	for _, entry := range entries {
		if pos, ok := index[entry.ID]; ok {
			v.history[pos] = entry
		} else {
			v.history = append(v.history, entry)
		}
	}
	slices.SortFunc(v.history, func(a, b domain.Entry) int { return cmp.Compare(a.Seq, b.Seq) })
	if !v.paged {
		if !hasOlder {
			v.older = false
		} else if len(entries) > 0 && (prevOldest == 0 || entries[0].Seq <= prevOldest) {
			v.older = true
		}
	}
}

func (s *desktop) newSessionCanvas(c *ui.Context, p palette) {
	s.ensureSettingsInit()
	if len(s.snapshot.Projects) == 0 {
		s.empty(c, p, s.tr("Open a local project"),
			s.tr("Choose a local folder or Git repository to start working."),
			s.tr("Open project"), s.pickProject)
		return
	}
	if s.project == "" {
		s.project = s.snapshot.Projects[0].ID
	}
	proj := s.projectFor(s.project)
	avail := s.availableRuntimes()
	rtCfg := s.runtimeSettings.ConfigFor(s.newRuntime)
	effMode := domain.EffectiveMode(s.newPermMode, rtCfg.Mode)

	// Stand-alone speed popover is now directly on the toolbar.
	canvasBg := p.Canvas
	if p.Nebula {
		canvasBg = ui.Transparent
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	revProg, revDir := s.conversationRevealProgress(c, reduceMotion)
	ui.Column(c.Key("new-session-canvas")).Grow(1).Fill().MinHeight(0).MinWidth(0).Background(canvasBg).Clip().Children(func() {
		// Centered hero + inline composer + subtle workspace metadata strip
		heroWrap := ui.Column(c).Grow(1).MinHeight(0).FillWidth().Center().Padding(24, 24, 56, 24)
		if revProg < 0.999 {
			slideY := float32(14)
			if revDir != 0 {
				slideY = 16 * revDir
			}
			heroWrap.Translate(0, (1-revProg)*slideY).Opacity(revProg)
		}
		heroWrap.Children(func() {
			ui.Column(c).MaxWidth(660).FillWidth().Gap(14).AlignItems(ui.Center).Children(func() {
				// 1. Clean centered Brand Hero + headline + project switcher
				ui.Column(c).Gap(10).AlignItems(ui.Center).Children(func() {
					if p.Nebula {
						vortexBrandMark(c, p, 44)
						ui.Text(c, fmt.Sprintf(s.tr("What shall we build in %s?"), proj.Name)).
							FontSize(26).FontWeight(700).TextColor(p.Text).TextAlign(ui.Center)
					} else {
						ui.Row(c).AlignItems(ui.Center).Gap(12).Margin(0, 0, 2, 0).Children(func() {
							projectBadge(c, proj, p.Dark, 38)
							ui.Box(c).Size(4, 4).Radius(2).Background(p.BorderStrong)
							heroOrbSquircle(c, p, "new-session-hero-orb", 56, modelBrandSlug(s.newRuntime, s.newModel))
						})
						ui.Text(c, fmt.Sprintf(s.tr("What shall we build in %s?"), proj.Name)).
							FontSize(26).FontWeight(640).TextColor(p.Text).TextAlign(ui.Center)
					}

					switchBtn := ui.ButtonBase(c.Key("new-project-menu")).Label(s.tr("Switch project")).
						Height(26).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).
						Background(p.Surface).Border(1, p.BorderSubtle).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if switchBtn.Hovered() || s.newProjectMenuOpen {
						switchBtn.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					switchBtn.Children(func() {
						ui.Text(c, s.tr("Switch project")).FontSize(12).FontWeight(500).TextColor(p.TextMuted).SingleLine()
						ui.Icon(c, lucide.ChevronDown()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
					})

					liquidPopover(c, "new-project-menu-pop", switchBtn, &s.newProjectMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
						ui.Column(c).Width(312).Gap(3).Children(func() {
							ui.Row(c).FillWidth().Padding(2, 6, 4, 8).AlignItems(ui.Center).Children(func() {
								ui.Text(c, s.tr("Projects")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).Grow(1)
								addRow := ui.ButtonBase(c.Key("new-proj-pop-add")).Label(s.tr("Add project")).
									Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								if addRow.Hovered() {
									addRow.Background(p.SurfaceHover)
								}
								addRow.Children(func() {
									ui.Icon(c, lucide.FolderPlus()).FontSize(12).TextColor(p.Accent).Shrink(0)
									ui.Text(c, s.tr("Add project")).FontSize(11.5).FontWeight(550).TextColor(p.Accent).SingleLine()
								}).OnClick(func() {
									s.newProjectMenuOpen = false
									s.pickProject()
								})
							})

							ui.Scroll(c.Key("new-proj-pop-scroll")).MaxHeight(240).FillWidth().Children(func() {
								ui.Column(c).FillWidth().Gap(2).Children(func() {
									for _, pr := range s.sortedVisibleProjects() {
										item := pr
										selected := item.ID == s.project
										actionClicked := false
										row := ui.ButtonBase(c.Key("new-proj-opt-"+item.ID)).Label(item.Name).
											FillWidth().Padding(7, 8).Gap(9).Radius(8).AlignItems(ui.Center).
											Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
										switch {
										case selected:
											row.Background(p.SidebarRowSelected)
										case row.Hovered():
											row.Background(p.SurfaceHover)
										}
										row.Children(func() {
											projectBadge(c, item, p.Dark, 18)
											ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
												weight := 500
												if selected {
													weight = 620
												}
												ui.Text(c, item.Name).FontSize(12.5).FontWeight(weight).TextColor(p.Text).SingleLine().Ellipsis("…")
												if item.Path != "" {
													ui.Text(c, item.Path).Font(defaultAppFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
												}
											})
											if row.Hovered() {
												ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
													cfgBtn := ui.ButtonBase(c.Key("new-proj-cfg-"+item.ID)).Label(s.tr("Project settings")).
														Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
													if cfgBtn.Hovered() {
														cfgBtn.Background(p.SidebarRowSelected)
													}
													cfgBtn.Children(func() {
														ui.Icon(c, lucide.Settings()).FontSize(12.5).TextColor(p.IconMuted)
													})
													overlay.Tooltip(c, cfgBtn, s.tr("Project settings"), overlay.TooltipProps{})
													if cfgBtn.Clicked() {
														actionClicked = true
														s.openProjectSettings(item.ID)
													}

													pinTip := s.tr("Pin project")
													if item.Pinned {
														pinTip = s.tr("Unpin project")
													}
													pinBtn := ui.ButtonBase(c.Key("new-proj-pin-"+item.ID)).Label(pinTip).
														Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
													if pinBtn.Hovered() {
														pinBtn.Background(p.SidebarRowSelected)
													}
													pinCol := p.IconMuted
													if item.Pinned {
														pinCol = p.Accent
													}
													pinBtn.Children(func() {
														ui.Icon(c, lucide.Pin()).FontSize(12.5).TextColor(pinCol)
													})
													overlay.Tooltip(c, pinBtn, pinTip, overlay.TooltipProps{})
													if pinBtn.Clicked() {
														actionClicked = true
														nextPinned := !item.Pinned
														s.updateProject(app.ProjectUpdateParams{
															ProjectID: item.ID,
															Pinned:    &nextPinned,
														})
													}
												})
											} else if item.Pinned {
												ui.Icon(c, lucide.Pin()).FontSize(12).TextColor(p.Accent).Shrink(0)
											} else if selected {
												ui.Icon(c, lucide.Check()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
											}
										})
										if row.Clicked() && !actionClicked {
											s.newProjectMenuOpen = false
											s.openNewFor(item.ID)
										}
									}
								})
							})
						})
					})
				})

				if len(avail) == 0 {
					ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Radius(12).
						Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
						ui.Row(c).AlignItems(ui.Center).Gap(8).Children(func() {
							ui.Icon(c, lucide.Download()).FontSize(15).TextColor(p.Accent).Shrink(0)
							ui.Text(c, s.tr("Install an Agent CLI directly inside Vortex")).FontSize(13).FontWeight(620).TextColor(p.Text).Grow(1)
							lobeBtn(c, p, "new-open-settings", s.tr("Settings"), btnOpts{
								Variant: action.Text,
								Size:    ltheme.Small,
								Icon:    lucide.Settings(),
							}).OnClick(func() { s.openSettings(1, "") })
						})
						ui.Row(c).FillWidth().Gap(8).Children(func() {
							for _, rtDesc := range domain.RegisteredRuntimes() {
								rt := rtDesc.ID
								installing := s.installJobs[rt].State == app.InstallRunning
								card := ui.ButtonBase(c.Key("quick-install-"+rt)).Label(s.tr("Install")+" "+runtimeName(rt)).
									Grow(1).Basis(0).Padding(10, 10).Gap(6).Radius(10).Column().AlignItems(ui.Center).
									Cursor(ui.CursorPointer).Background(p.Surface).Border(1, p.BorderSubtle).
									Disabled(!s.connected || installing).Transition(p.Transition)
								if card.Hovered() && !installing {
									card.Background(p.SurfaceHover).BorderColor(p.Accent)
								}
								card.Children(func() {
									agentTileBadge(c, rt, p.Dark, 26, false)
									ui.Text(c, runtimeName(rt)).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine()
									if installing {
										ui.Text(c, s.tr("Installing…")).FontSize(11).TextColor(p.Accent).SingleLine()
									} else {
										ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
											ui.Icon(c, lucide.Download()).FontSize(11).TextColor(p.Accent).Shrink(0)
											ui.Text(c, s.tr("Install now")).FontSize(11).FontWeight(580).TextColor(p.Accent).SingleLine()
										})
									}
								}).OnClick(func() {
									s.openSettings(1, rt)
									s.startInstall(rt, "")
								})
							}
						})
					})
				}

				// 2. Centered Nebula Glass Studio Composer Card
				ui.Column(c).FillWidth().Gap(10).Margin(4, 0, 0, 0).Children(func() {
					cardRad := float32(12)
					if p.Nebula {
						cardRad = 16
					}
					card := ui.Column(c.Key("new-composer-card")).FillWidth().Gap(10).Padding(13, 15, 11, 15).
						Radius(cardRad).Transition(p.Transition)
					newDragOver := s.handleComposerDrop(card, &s.newAttachments)
					newFocused := card.FocusWithin()
					paintComposerChrome(card, p, newFocused, newDragOver, cardRad, false)
					var newSlashTarget slashMenuTarget
					newSlashTarget = slashMenuTarget{
						keyPrefix: "new",
						isNew:     true,
						runtimeID: s.newRuntime,
						worktree:  proj.Path,
						draft:     &s.newDraft,
						skills:    &s.newSkills,
						menu:      &s.newSlashMenu,
						onSend: func() {
							if !s.tryExecuteHostSlashCommand(newSlashTarget) {
								s.sendNewSession()
							}
						},
					}
					card.Children(func() {
						if newDragOver && p.Nebula {
							ui.Row(c).FillWidth().Padding(6, 10).Gap(7).Radius(8).AlignItems(ui.Center).
								Background(p.Accent.Alpha(0.11)).Border(1, p.Accent.Alpha(0.45)).Children(func() {
								ui.Icon(c, lucide.Upload()).FontSize(13).TextColor(p.Accent).Shrink(0)
								ui.Text(c, s.tr("Drop to attach files (paste or drag supported)")).FontSize(11.5).FontWeight(560).TextColor(p.Accent).SingleLine()
							})
						}
						s.composerSkillsStrip(c, p, "new", &s.newSkills)
						s.composerAttachmentsStrip(c, p, "new", &s.newAttachments)
						in := ui.TextAreaBase(c.Key("new-compose-input"), &s.newDraft).
							Placeholder(s.tr("Ask anything…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 0).
							FontSize(14).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
							OnPaste(func(pasted string) bool {
								return s.handleComposerPaste(c, &s.newAttachments, pasted)
							}).
							OnTextKey(func(key ui.TextKey) bool {
								if s.handleComposerSlashKey(key, newSlashTarget) {
									return true
								}
								if key.Key != ui.KeyEnter || (key.Mods != 0 && key.Mods != ui.Cmd) || !s.connected || s.newSending || len(avail) == 0 {
									return false
								}
								text := strings.TrimSpace(key.Text())
								if (text == "" && len(s.newAttachments) == 0 && len(s.newSkills) == 0) || len(text) > app.MaxInput {
									return true
								}
								s.newDraft = text
								if s.tryExecuteHostSlashCommand(newSlashTarget) {
									return true
								}
								s.sendNewSession()
								return true
							})
						if s.newDraftFocus || s.newSlashMenu.refocusInput {
							s.newDraftFocus = false
							s.newSlashMenu.refocusInput = false
							in.Focus()
						}

						// Toolbar order (R-38 + Q-03): [Attachment] [Speed] [Permission] [Commands] — Spacer — [Model Capsule] [Send]
						ui.Row(c).FillWidth().Gap(4).AlignItems(ui.Center).Children(func() {
							s.composerAttachmentButton(c, p, "new-attach-file", 26, &s.newAttachments)
							s.composerSpeedToolbarBtn(c, p, "new-speed-ctl", s.newRuntime, s.newModel, s.newServiceTier, &s.newSpeedPopOpen, !s.connected || len(avail) == 0, func(next domain.ServiceTier) {
								s.newServiceTier = next
							})
							s.composerPermToolbarBtn(c, p, "new-perm-ctl", effMode, &s.newPermMenuOpen, !s.connected, func(next domain.PermissionMode) {
								s.newPermMode = next
							})
							if !p.Nebula { // v10 design toolbar has no slash/skills buttons; "/" still opens the menu
								s.composerCommandToolbarButtons(c, p, newSlashTarget, 26)
							}

							ui.Spacer(c)

							newPickerDisabled := !s.connected || len(avail) == 0
							newDisabledReason := ""
							if !s.connected {
								newDisabledReason = s.tr("Backend disconnected · Reconnect to switch agent / model")
							} else if len(avail) == 0 {
								newDisabledReason = s.tr("No available agents")
							}

							s.composerModelPopover(c, p, composerPickerOpts{
								Key:            "new-unified-model",
								AllowSwitchRT:  true,
								Disabled:       newPickerDisabled,
								DisabledReason: newDisabledReason,
								RuntimeID:      s.newRuntime,
								Model:          s.newModel,
								FallbackModel:  rtCfg.Model,
								Effort:         s.newEffort,
								ModelEfforts:   s.newModelEfforts,
								SpeedTier:      s.newServiceTier,
								Orchestrator:   s.newOrchestrator,
								PermissionMode: effMode,
								QuickOpen:      &s.newEffortPopOpen,
								FullOpen:       &s.newModelPopOpen,
								OnSelectModel: func(rt, model string) {
									s.selectNewModel(rt, model)
								},
								OnSelectEffort: func(next domain.EffortLevel) {
									s.newEffort = next
									if s.newModelEfforts == nil {
										s.newModelEfforts = make(map[string]domain.EffortLevel, 4)
									}
									effID := s.effectiveModelID(s.newRuntime, s.newModel, rtCfg.Model)
									if k := domain.ModelEffortKey(s.newRuntime, effID); k != "" {
										s.newModelEfforts[k] = next
									}
								},
								OnSelectSpeed: func(next domain.ServiceTier) {
									s.newServiceTier = next
								},
								OnSelectOrchestrator: func(next *domain.OrchestratorConfig) {
									s.newOrchestrator = domain.NormalizeOrchestratorConfig(next)
								},
								OnSelectMode: func(next domain.PermissionMode) {
									s.newPermMode = next
								},
							})

							disabled := !s.connected || len(avail) == 0 || (strings.TrimSpace(s.newDraft) == "" && len(s.newAttachments) == 0 && len(s.newSkills) == 0) || len(s.newDraft) > app.MaxInput || s.newSending
							sendRad := float32(8)
							if p.Nebula {
								sendRad = 15
							}
							sendBtn := ui.ButtonBase(c.Key("send-new-session")).Label(s.tr("Send")).Disabled(disabled).
								Size(30, 30).Radius(sendRad).Center().Shrink(0).Transition(p.Transition)
							styleComposerSendButton(sendBtn, p, disabled, sendRad)
							sendBtn.Children(func() {
								if s.newSending {
									spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(15)
									spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
								} else {
									ui.Icon(c, lucide.ArrowUp()).FontSize(15)
								}
							}).OnClick(func() {
								if !s.tryExecuteHostSlashCommand(newSlashTarget) {
									s.sendNewSession()
								}
							})
							sendTip := s.tr("Send")
							if !s.connected {
								sendTip = s.tr("Backend disconnected · Reconnecting…")
							}
							overlay.Tooltip(c, sendBtn, sendTip, overlay.TooltipProps{Hotkey: "mod+enter"})
						})
					})
					s.composerSlashMenu(c, p, card, newSlashTarget)

					// 3. Subtle Metadata Strip directly beneath Composer Card
					ui.Row(c).FillWidth().Padding(0, 6).Gap(12).AlignItems(ui.Center).Children(func() {
						modeDesc := s.tr("Current checkout")
						if !proj.HasGitBaseline() {
							modeDesc = s.tr("Local folder")
						} else if proj.EffectiveWorkspaceMode() == domain.WorkspaceWorktree {
							modeDesc = s.tr("Isolated worktree")
						}
						ui.Row(c).Gap(5).AlignItems(ui.Center).Children(func() {
							ui.Icon(c, lucide.Folder()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, modeDesc).FontSize(12).TextColor(p.TextMuted).SingleLine()
						})

						ui.Spacer(c)

						if proj.Branch != "" {
							ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Icon(c, lucide.GitBranch()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
								ui.Text(c, proj.Branch).Font(defaultAppFont).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(150)
							})
						}
					})

					// 4. Nebula Glass quick-start prompt cards (Spec 07-new-session)
					if p.Nebula && len(avail) > 0 {
						starters := []struct {
							key, title, desc, prompt string
							icon                     *ui.SVG
						}{
							{
								key:    "new-start-arch",
								title:  s.tr("Map the repository"),
								desc:   s.tr("Explore key packages, build setup, and main entry points."),
								prompt: s.tr("Explore this repository and summarize its structure, build steps, and entry points."),
								icon:   lucide.FolderTree(),
							},
							{
								key:    "new-start-changes",
								title:  s.tr("Inspect recent changes"),
								desc:   s.tr("Check git status and recent commits for risks or follow-ups."),
								prompt: s.tr("Check git status and recent commits, and highlight anything that needs attention."),
								icon:   lucide.GitCompare(),
							},
							{
								key:    "new-start-tests",
								title:  s.tr("Run tests and diagnose"),
								desc:   s.tr("Run the test suite, locate failures, and propose minimal fixes."),
								prompt: s.tr("Run the project test suite, explain any failures, and suggest minimal fixes."),
								icon:   lucide.FlaskConical(),
							},
						}
						ui.Row(c).FillWidth().Gap(10).Margin(8, 0, 0, 0).AlignItems(ui.Stretch).Children(func() {
							for _, st := range starters {
								item := st
								card := ui.ButtonBase(c.Key(item.key)).Label(item.title).
									Grow(1).Basis(0).Padding(12, 13).Gap(6).Radius(12).Column().AlignItems(ui.Start).Justify(ui.Start).
									Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(p.Transition)
								if card.Hovered() {
									card.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
								}
								card.Children(func() {
									ui.Icon(c, item.icon).FontSize(15).TextColor(p.Accent).Shrink(0)
									ui.Text(c, item.title).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…")
									ui.Text(c, item.desc).FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted).MaxLines(3).Ellipsis("…")
								}).OnClick(func() {
									s.newDraft = item.prompt
								})
							}
						})
					}
				})
			})
		})
	})
}

func (s *desktop) conversation(c *ui.Context, p palette, t domain.Thread, found bool) {
	if !found {
		if s.project == "" {
			s.empty(c, p, s.tr("Open a local project"),
				s.tr("Choose a local folder or Git repository to start working."),
				s.tr("Open project"), s.pickProject)
		} else {
			s.empty(c, p, s.tr("Start a session"),
				s.tr("Create a session in the selected project to start working."),
				s.tr("New session"), s.openNew)
		}
		return
	}
	view := s.session(t.ID)
	state := s.threadState(t.ID)
	queued := s.queuedAgentRuns(t.ID)
	activeRun, hasActive := s.active(t.ID)

	// Reserve clean bottom scroll inset so the newest message rests above the
	// floating frosted-glass composer while older content scrolls transparently
	// right behind the composer, floating plan capsule, and jump-to-bottom pill.
	bottomInset := float32(76)
	if t.TaskID == "" {
		bottomInset = 156
		if len(view.history) > 0 || hasActive || len(queued) > 0 {
			bottomInset += 70
		}
		if ps, ok := latestThreadPlan(view.history); ok && ps.TotalSteps > 0 && view.planDismissedID != ps.EntryID && (hasActive || !ps.AllDone || view.planCapsuleOpen) {
			bottomInset += 50
		}
		if len(view.attachments) > 0 {
			bottomInset += 68
		}
	}
	if len(s.snapshot.Approvals) > 0 {
		extra := float32(240)
		for _, a := range s.snapshot.Approvals {
			if a.Method == "item/tool/requestUserInput" {
				extra = 300
				break
			}
		}
		bottomInset += extra
	}

	convBg := p.Canvas
	if p.Nebula {
		convBg = ui.Transparent
	}
	conversation := ui.Column(c.Key(t.ID + "/conversation")).Grow(1).Fill().MinHeight(0).MinWidth(0).Background(convBg).Clip()
	view.sentMessage.lift = 0
	if t.TaskID == "" && len(s.snapshot.Approvals) == 0 && view.sentMessageIsLatest(queued) {
		// Keep the higher landing position after the animation settles. Use
		// the pane's height so the composer and terminal drawer can share space.
		const maxLift, minTimelineRoom = 96, 264
		height := conversation.LayoutBounds().H
		view.sentMessage.lift = min(maxLift, max(0, height-bottomInset-minTimelineRoom))
		bottomInset += view.sentMessage.lift
	}

	conversation.Children(func() {
		reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
		if s.isTimelineLoading(view, queued, hasActive) {
			s.conversationLoadingSkeleton(c, p, view, bottomInset, reduceMotion)
		} else {
			revProg, revDir := s.conversationRevealProgress(c, reduceMotion)
			contentStage := ui.Column(c.Key(t.ID + "/content-stage")).Grow(1).Fill().MinHeight(0).MinWidth(0)
			if revProg < 0.999 {
				slideY := float32(14)
				if revDir != 0 {
					slideY = 18 * revDir
				}
				contentStage.Translate(0, (1-revProg)*slideY).Opacity(revProg)
			}
			contentStage.Children(func() {
				if len(view.history) == 0 && len(queued) == 0 && !hasActive {
					s.welcomeCanvas(c, p, t, view, bottomInset)
				} else {
					s.timeline(c, p, t, view, queued, bottomInset)
				}
			})
		}
		scrolling := view.timelineScrolling(c)

		// Let the timeline scroll behind the floating dock and its gutters.
		ui.Column(c.Key(t.ID + "/bottom-dock")).Absolute().Bottom(0).Left(0).Right(0).
			PassThrough().Children(func() {
			if len(view.history) > 0 && !view.list.AtEnd() {
				jumpLabel := s.tr("Scroll to bottom")
				if len(queued) > 0 {
					jumpLabel = fmt.Sprintf("%s · %d %s", jumpLabel, len(queued), s.tr("queued short"))
				}
				pillShadow := ui.RGBA(15, 23, 42, 0.14)
				pillTint := ui.RGBA(255, 255, 255, 0.10)
				pillHoverTint := ui.RGBA(255, 255, 255, 0.22)
				pillFallback := ui.RGBA(255, 255, 255, 1.0)
				pillBorder := liquidGlassBorder(p)
				if p.Dark {
					pillShadow = ui.RGBA(0, 0, 0, 0.44)
					pillTint = p.SurfaceRaised.Alpha(0.16)
					pillHoverTint = p.SurfaceRaised.Alpha(0.28)
					pillFallback = p.SurfaceRaised
				}
				ui.Row(c).FillWidth().Justify(ui.Center).Padding(0, 22, 10, 22).PassThrough().Children(func() {
					jb := ui.ButtonBase(c.Key("jump-latest")).Label(jumpLabel).
						Radius(999).
						Border(1, pillBorder).Shadow(0, 6, 18, 0, pillShadow).
						Cursor(ui.CursorPointer).Transition(motion.Toward(motion.Popup(), motion.Top))
					tint := pillTint
					if jb.Hovered() || jb.Pressed() {
						tint = pillHoverTint
					}
					jb.Material(liquidPillMaterial(p, tint, pillFallback, true, s.themeWave.active))
					jb.Children(func() {
						ui.Row(c).Height(30).Padding(0, 13).Gap(5).Radius(999).AlignItems(ui.Center).Children(func() {
							ui.Icon(c, lucide.ChevronDown()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
							ui.Text(c, jumpLabel).FontSize(12).FontWeight(520).TextColor(p.Text).SingleLine()
						})
					}).OnClick(view.list.ScrollToEnd)
				})
			}

			if len(s.snapshot.Approvals) > 0 {
				ui.Scroll(c.Key("approvals")).MaxHeight(340).FillWidth().Shrink(0).PassThrough().Children(func() {
					ui.Column(c).FillWidth().Padding(4, 22, 6, 22).Gap(8).PassThrough().Children(func() {
						chatLanePassThrough(c, func() {
							ui.Column(c).FillWidth().Gap(8).Children(func() {
								for _, a := range s.snapshot.Approvals {
									s.approval(c, p, a)
								}
							})
						})
					})
				})
			}

			if t.TaskID == "" {
				s.floatingPlanCapsule(c, p, t, view, activeRun, hasActive)
			}

			s.composer(c, p, t, state, view, scrolling)
		})
	})
}

type contentRevealAnim struct {
	seenGen   int
	startedAt time.Time
	dir       float32
	active    bool
}

const contentRevealDuration = 260 * time.Millisecond

func (s *desktop) isTimelineLoading(v *sessionView, queued []domain.Run, hasActive bool) bool {
	if s.writes == nil || v == nil || v.timelineLoaded {
		return false
	}
	return len(v.history) == 0 && len(queued) == 0 && !hasActive
}

// conversationRevealProgress drives a deterministic 0->1 cubic ease-out entrance
// animation whenever a session's content finishes loading or switches from cache.
// Settles strictly to 0 FPS once complete or under ReduceMotion / theme waves.
func (s *desktop) conversationRevealProgress(c *ui.Context, reduceMotion bool) (float32, float32) {
	anim := &s.contentRevealAnim
	if reduceMotion || s.themeWave.active {
		anim.seenGen = s.contentRevealGen
		anim.active = false
		return 1, 0
	}
	now := c.Now()
	if anim.seenGen != s.contentRevealGen {
		anim.seenGen = s.contentRevealGen
		anim.startedAt = now
		anim.dir = s.contentRevealDir
		anim.active = true
		c.AnimationFrame()
		return 0, anim.dir
	}
	if !anim.active {
		return 1, 0
	}
	elapsed := now.Sub(anim.startedAt)
	if elapsed >= contentRevealDuration {
		anim.active = false
		return 1, 0
	}
	frac := clamp01(float32(elapsed) / float32(contentRevealDuration))
	inv := 1 - frac
	eased := 1 - inv*inv*inv
	c.AnimationFrame()
	return eased, anim.dir
}

// conversationLoadingSkeleton renders a restrained, delayed-fade breathing placeholder
// while an uncached session's timeline snapshot is in flight, preventing a jarring
// flash of the empty welcome screen before real messages arrive.
func (s *desktop) conversationLoadingSkeleton(c *ui.Context, p palette, v *sessionView, bottomInset float32, reduceMotion bool) {
	now := c.Now()
	if v.loadingSince.IsZero() {
		v.loadingSince = now
	}
	elapsed := now.Sub(v.loadingSince)
	const (
		graceDelay = 45 * time.Millisecond
		fadeInDur  = 120 * time.Millisecond
	)
	var appear float32
	if reduceMotion {
		if elapsed >= graceDelay {
			appear = 1
		} else {
			c.After(graceDelay - elapsed)
		}
	} else {
		if elapsed < graceDelay {
			c.After(graceDelay - elapsed)
		} else if elapsed < graceDelay+fadeInDur {
			appear = clamp01(float32(elapsed-graceDelay) / float32(fadeInDur))
			c.AnimationFrame()
		} else {
			appear = 1
		}
	}

	root := ui.Column(c.Key("conv-loading-skeleton")).Grow(1).Fill().MinHeight(0).MinWidth(0).
		Padding(72, 22, bottomInset, 22)
	if appear <= 0.01 {
		return
	}

	var breath float32 = 0.55
	if !reduceMotion {
		phase := root.Loop("conv-skel-breath", 1250*time.Millisecond, ui.Linear)
		tri := phase * 2
		if tri > 1 {
			tri = 2 - tri
		}
		breath = 0.42 + 0.36*(tri*tri*(3-2*tri))
	}
	barBg := p.Border.Alpha(0.55 * breath)
	barSoft := p.BorderSubtle.Alpha(0.75 * breath)
	bubbleBg := p.SurfaceRaised.Alpha(0.82 * breath)
	if p.Dark {
		barBg = p.BorderStrong.Alpha(0.50 * breath)
		barSoft = p.Border.Alpha(0.55 * breath)
		bubbleBg = p.SurfaceRaised.Alpha(0.72 * breath)
	}

	root.Opacity(appear).Children(func() {
		chatLane(c, func() {
			ui.Column(c).FillWidth().Gap(22).Children(func() {
				// User prompt bubble placeholder (right-aligned)
				ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
					ui.Box(c).Width(216).Height(38).Radius(14).Background(bubbleBg).Border(1, p.BorderSubtle.Alpha(0.55*appear))
				})
				// Assistant response block placeholder
				ui.Column(c).FillWidth().Gap(10).Children(func() {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						ui.Box(c).Size(18, 18).Radius(9).Background(barBg)
						ui.Box(c).Width(104).Height(11).Radius(5.5).Background(barBg)
					})
					ui.Column(c).FillWidth().Gap(8).Padding(2, 0, 0, 26).Children(func() {
						ui.Box(c).FillWidth().Height(12).Radius(6).Background(barSoft)
						ui.Box(c).Width(420).MaxWidth(520).Height(12).Radius(6).Background(barSoft)
						ui.Box(c).Width(280).MaxWidth(360).Height(12).Radius(6).Background(barSoft)
					})
				})
				// Subtle secondary turn placeholder
				ui.Column(c).FillWidth().Gap(10).Opacity(0.58).Children(func() {
					ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
						ui.Box(c).Width(164).Height(34).Radius(14).Background(bubbleBg)
					})
					ui.Column(c).FillWidth().Gap(8).Padding(0, 0, 0, 26).Children(func() {
						ui.Box(c).Width(360).MaxWidth(460).Height(12).Radius(6).Background(barSoft)
						ui.Box(c).Width(220).MaxWidth(300).Height(12).Radius(6).Background(barSoft)
					})
				})
			})
		})
	})
}

func (s *desktop) welcomeCanvas(c *ui.Context, p palette, t domain.Thread, v *sessionView, bottomInset float32) {
	proj := s.projectFor(t.ProjectID)
	effModel := s.effectiveThreadModel(t)
	modelLabel := displayModelName(s, t.Runtime, t.Model, s.runtimeSettings.ConfigFor(t.Runtime).Model)
	effEffort := s.effectiveThreadEffort(t)
	ui.Column(c).Grow(1).MinHeight(0).FillWidth().Center().Padding(64, 22, bottomInset+20, 22).Children(func() {
		ui.Column(c).MaxWidth(600).FillWidth().Gap(16).AlignItems(ui.Center).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(12).Children(func() {
				projectBadge(c, proj, p.Dark, 38)
				ui.Box(c).Size(4, 4).Radius(2).Background(p.BorderStrong)
				heroOrbSquircle(c, p, "welcome-hero-orb-"+t.ID, 56, modelBrandSlug(t.Runtime, effModel))
			})

			ui.Column(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("What are we working on?")).FontSize(24).FontWeight(650).TextColor(p.Text).TextAlign(ui.Center)
				ui.Text(c, s.tr("Describe the change and how to verify it.")).FontSize(13.5).TextColor(p.TextMuted).TextAlign(ui.Center)
			})

			ui.Row(c).Wrap().Justify(ui.Center).Gap(7).AlignItems(ui.Center).Children(func() {
				if branch := displayThreadBranch(t, proj); branch != "" {
					display.Tag(c, branch, display.TagProps{Icon: lucide.GitBranch(), Variant: display.TagOutlined, Size: ltheme.Middle})
				} else {
					display.Tag(c, s.tr("Local folder"), display.TagProps{Icon: lucide.Folder(), Variant: display.TagOutlined, Size: ltheme.Middle})
				}
				ui.Row(c).Height(24).Padding(0, 8).Gap(6).Radius(7).AlignItems(ui.Center).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					modelLogo(c, t.Runtime, effModel, 13)
					ui.Text(c, modelLabel).FontSize(11.5).FontWeight(520).TextColor(p.Text).SingleLine()
				})
				if t.Role != "reviewer" && effEffort != domain.EffortDefault {
					effBg, effBorder, effFg := p.Surface, p.Border, p.Text
					if effEffort == domain.EffortUltra {
						uc := ultraAccentColor(p.Dark)
						effBg, effBorder, effFg = uc.Alpha(0.14), uc.Alpha(0.40), uc
					}
					ui.Row(c).Height(24).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).
						Background(effBg).Border(1, effBorder).Children(func() {
						ui.Icon(c, lucide.Lightbulb()).FontSize(12).TextColor(effFg).Shrink(0)
						ui.Text(c, s.effortLabel(effEffort)).FontSize(11).FontWeight(580).TextColor(effFg).SingleLine()
					})
				}
				if t.Role != "reviewer" {
					s.permissionModeBadge(c, p, s.effectiveThreadMode(t))
				}
				if t.Worktree != "" {
					ui.Row(c).Height(24).Padding(0, 5, 0, 8).Gap(4).Radius(7).AlignItems(ui.Center).
						Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, t.Worktree).Font(defaultAppFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(210)
						action.CopyButton(c.Key("welcome-copy-wt"), t.Worktree, action.CopyButtonProps{Size: ltheme.Small})
					})
				}
			})

			if t.TaskID == "" {
				starters := []struct {
					key, title, prompt string
					icon               *ui.SVG
				}{
					{"starter-arch", s.tr("Map the repository"), s.tr("Inspect this repository structure, build setup, and key entry points, then summarize how it works."), lucide.Layers()},
					{"starter-diff", s.tr("Review local changes"), s.tr("Inspect the current git status and recent commits, and highlight anything that needs attention."), lucide.FileDiff()},
					{"starter-test", s.tr("Run tests & fix issues"), s.tr("Run the test suite, report any failures with root causes, and propose minimal fixes."), lucide.Terminal()},
				}
				ui.Row(c).Wrap().Justify(ui.Center).Gap(10).FillWidth().Margin(6, 0, 0, 0).Children(func() {
					for _, st := range starters {
						item := st
						card := ui.ButtonBase(c.Key(item.key)).Label(item.title).Column().AlignItems(ui.Stretch).Justify(ui.Start).
							Width(188).Padding(12, 13).Gap(7).Radius(10).
							Background(p.SurfaceRaised).Border(1, p.Border).
							Cursor(ui.CursorPointer).Transition(p.Transition)
						if card.Hovered() {
							card.Background(p.Surface).BorderColor(p.BorderStrong)
						}
						card.Children(func() {
							ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
								ui.Box(c).Size(23, 23).Radius(6).Center().Shrink(0).
									Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
									ui.Icon(c, item.icon).FontSize(13).TextColor(p.Text)
								})
								ui.Text(c, item.title).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…")
							})
							ui.Text(c, item.prompt).FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted).MaxLines(2).Ellipsis("…")
						}).OnClick(func() {
							v.draft = item.prompt
							s.changeDraft(t.ID)
						})
					}
				})
			}
		})
	})
}

func (s *desktop) timeline(c *ui.Context, p palette, t domain.Thread, v *sessionView, queued []domain.Run, bottomInset float32) {
	v.list.FollowEnd = true
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	if reduceMotion {
		v.list.FollowAnimation = nil
	} else {
		// Single critically-damped scroll-glide controller (no child height-clip springs fighting it).
		v.list.FollowAnimation = &ui.Animation{Spring: ui.SpringOptions{Duration: 220 * time.Millisecond, Bounce: 0}}
	}
	s.syncLiveEntryArrivals(v, reduceMotion)
	s.syncOlderHistoryReveal(c, v, reduceMotion)
	s.syncTurnSettleStates(c, t, v, reduceMotion)
	s.syncLiveTraceGrace(c, t, v, reduceMotion)
	if s.syncDisclosureAnims(c, t, v, reduceMotion) {
		v.list.HoldPlace()
	}
	rows := s.timelineListRows(t.ID, v)
	hasOlder := v.older
	offset := 0
	if hasOlder {
		offset = 1
	}
	total := offset + len(rows)
	hasQueue := len(queued) > 0
	if hasQueue {
		total++
	}
	v.timelineCount = total
	v.list.Key = func(i int) any {
		if hasOlder && i == 0 {
			return "load-older-" + t.ID
		}
		idx := i - offset
		if hasQueue && idx == len(rows) {
			return "queue-stack-" + t.ID
		}
		return rows[idx].key
	}
	ui.List(c.Key("timeline"), &v.list, total, func(i int) {
		chatLane(c, func() {
			if hasOlder && i == 0 {
				s.loadEarlierMessagesRow(c, p, t, v, reduceMotion)
				return
			}
			idx := i - offset
			if hasQueue && idx == len(rows) {
				if i > 0 {
					ui.Box(c).Height(16)
				}
				s.queuedStack(c, p, t, v, queued)
				return
			}
			row := rows[idx]
			gap := row.gap
			if idx == 0 && hasOlder {
				gap = 16
			}
			if gap > 0 {
				ui.Box(c).Height(gap)
			}
			if prog, anim := v.olderRowRevealProgress(c, row, idx, reduceMotion); anim && prog < 0.999 {
				ui.Column(c.Key("older-reveal-" + row.key)).FillWidth().
					Opacity(prog).Translate(0, -(1-prog)*16).Children(func() {
					s.renderTimelineListRow(c, p, t, v, row)
				})
				return
			}
			s.renderTimelineListRow(c, p, t, v, row)
		})
	}).Grow(1).MinHeight(0).Fill().Padding(56, 22, bottomInset, 22).
		TrackScroll(&v.timelineScroll).Label(s.tr("Conversation"))
}

func (v *sessionView) timelineScrolling(c *ui.Context) bool {
	now := c.Now()
	if y := v.timelineScroll.Y; y != v.lastTimelineY {
		v.lastTimelineY = y
		v.scrollUntil = now.Add(150 * time.Millisecond)
	}
	if delay := v.scrollUntil.Sub(now); delay > 0 {
		c.After(delay)
		return true
	}
	return false
}

type timelineRowKind int

const (
	timelineRowEntry timelineRowKind = iota
	timelineRowToolGroup
	timelineRowToolStep
	timelineRowSubagentGroup
	timelineRowHookGroup
	timelineRowLiveTurnHeader
	timelineRowWorkHeader
	timelineRowLiveStatus
	timelineRowNowLine
	timelineRowInterruptedBar
	timelineRowChanges
)

type timelineRow struct {
	kind           timelineRowKind
	key            string
	runID          string
	entry          domain.Entry
	tools          []domain.Entry
	hooks          []domain.Entry
	folded         []timelineRow
	warnings       []string
	isLive         bool
	isSegment      bool
	isStreaming    bool
	afterReasoning bool
	afterToolSeg   bool
	showContinue   bool
	forceHeader    bool
	startedAt      time.Time
	duration       time.Duration
	toolSummary    *toolGroupSummary
	turnChanges    *domain.TurnChanges
	changeTree     []*changeTreeNode
	parallelTotal  int
	parallelIndex  int
	traceStats     turnTraceStats
}

type runSettlePhase uint8

const (
	settleWaitingReveal runSettlePhase = iota
	settleFolding
	settleDone
)

type runSettleState struct {
	runID       string
	phase       runSettlePhase
	completedAt time.Time
	revealedAt  time.Time
	foldStartAt time.Time
	naturalH    float32
	progress    float32
	liveItems   []timelineRow
}

type disclosureAnim struct {
	opening   bool
	from      float32
	startedAt time.Time
	naturalH  float32
	progress  float32
}

func easeOutQuad(t float32) float32 {
	t = clamp01(t)
	return 1 - (1-t)*(1-t)
}

func smoothEaseInOut(t float32) float32 {
	t = clamp01(t)
	return t * t * (3 - 2*t)
}

// syncDisclosureAnims drives smooth 60fps height/opacity/glide animations for list-level
// disclosures (settled turn summaries, interrupted turn bars, and explore tool groups)
// triggered by user clicks, then hands off invisibly to virtualized ui.List rows at 0 FPS.
func (s *desktop) syncDisclosureAnims(c *ui.Context, t domain.Thread, v *sessionView, reduceMotion bool) bool {
	if v == nil || len(v.disclosureAnims) == 0 {
		return false
	}
	if reduceMotion {
		clear(v.disclosureAnims)
		return false
	}
	rows := s.cachedTimelineRows(t.ID, v.history)
	validKeys := make(map[string]struct{}, 8)
	registerExploreKeys := func(list []timelineRow) {
		for idx := range list {
			r := &list[idx]
			if r.kind == timelineRowToolGroup {
				validKeys[r.key+"/group"] = struct{}{}
			} else if len(r.folded) > 0 && (r.kind == timelineRowWorkHeader || r.kind == timelineRowInterruptedBar) {
				if v.expanded[r.key] {
					for j := range r.folded {
						if r.folded[j].kind == timelineRowToolGroup {
							validKeys[r.folded[j].key+"/group"] = struct{}{}
						}
					}
				}
			}
		}
	}
	for i := range rows {
		row := &rows[i]
		// Active-turn work headers animate via renderLiveTraceSpine's Collapse transition,
		// while ExploreGroups inside them use disclosureAnims for smooth expand/collapse.
		if s.isRunActiveState(row.runID) && isLiveTraceBundleRow(row) {
			registerExploreKeys(rows[i : i+1])
			continue
		}
		if row.kind == timelineRowWorkHeader && !row.isLive && !row.isSegment && len(row.folded) > 0 {
			if st := v.turnSettle[row.runID]; st != nil && st.phase == settleWaitingReveal && !v.expanded[row.key] {
				registerExploreKeys(st.liveItems)
			}
		}
		if len(row.folded) > 0 && (row.kind == timelineRowWorkHeader || row.kind == timelineRowInterruptedBar) {
			validKeys[row.key] = struct{}{}
			if v.expanded[row.key] {
				for j := range row.folded {
					if row.folded[j].kind == timelineRowToolGroup {
						validKeys[row.folded[j].key+"/group"] = struct{}{}
					}
				}
			}
		} else if row.kind == timelineRowToolGroup {
			validKeys[row.key+"/group"] = struct{}{}
		}
	}

	const (
		expandDur   = 280 * time.Millisecond
		collapseDur = 220 * time.Millisecond
		minRevDur   = 90 * time.Millisecond
	)
	now := c.Now()
	anyActive := false
	for key, anim := range v.disclosureAnims {
		if _, ok := validKeys[key]; !ok || anim == nil {
			delete(v.disclosureAnims, key)
			continue
		}
		target := float32(0)
		baseDur := collapseDur
		if anim.opening {
			target = 1
			baseDur = expandDur
		}
		span := target - anim.from
		absSpan := span
		if absSpan < 0 {
			absSpan = -absSpan
		}
		if absSpan < 0.001 {
			delete(v.disclosureAnims, key)
			continue
		}
		dur := time.Duration(float32(baseDur) * absSpan)
		if dur < minRevDur {
			dur = minRevDur
		}
		if anim.startedAt.IsZero() {
			anim.startedAt = now
			anim.progress = anim.from
			anyActive = true
			c.AnimationFrame()
			continue
		}
		el := now.Sub(anim.startedAt)
		if el >= dur {
			anim.progress = target
			delete(v.disclosureAnims, key)
			continue
		}
		frac := float32(el) / float32(dur)
		var eased float32
		if anim.opening {
			eased = easeOutQuad(frac)
		} else {
			eased = smoothEaseInOut(frac)
		}
		anim.progress = clamp01(anim.from + span*eased)
		anyActive = true
		c.AnimationFrame()
	}
	return anyActive
}

// syncLiveEntryArrivals seeds pre-existing history IDs on the first non-empty snapshot so
// loaded history renders immediately at 0 FPS, and tags any assistant or reasoning entry
// that arrives later during an active (or live-observed) run in v.liveArrived. That way
// short mid-turn commentary prose or fast reasoning summaries that arrive already marked
// "completed" alongside the next tool call STILL glide smoothly through streamPacer +
// 680ms ink bloom instead of slamming onto screen in 0ms.
func (s *desktop) syncLiveEntryArrivals(v *sessionView, reduceMotion bool) {
	if v == nil || len(v.history) == 0 {
		return
	}
	if v.knownEntries == nil {
		v.knownEntries = make(map[string]struct{}, max(len(v.history), 16))
	}
	if !v.historySeeded {
		for _, e := range v.history {
			v.knownEntries[e.ID] = struct{}{}
		}
		v.historySeeded = true
		return
	}
	for _, e := range v.history {
		if _, seen := v.knownEntries[e.ID]; seen {
			continue
		}
		v.knownEntries[e.ID] = struct{}{}
		if reduceMotion || (e.Kind != "assistant" && e.Kind != "reasoning" && e.Kind != "tool") {
			continue
		}
		if e.RunID == "" {
			continue
		}
		active := s.isRunActiveState(e.RunID)
		if !active && !v.seenLiveRuns[e.RunID] {
			continue
		}
		if v.liveArrived == nil {
			v.liveArrived = make(map[string]bool, 16)
		}
		v.liveArrived[e.ID] = true
		if e.Kind == "assistant" {
			if v.streamedRuns == nil {
				v.streamedRuns = make(map[string]bool, 8)
			}
			v.streamedRuns[e.RunID] = true
			if v.entryRevealing == nil {
				v.entryRevealing = make(map[string]bool, 16)
			}
			v.entryRevealing[e.ID] = true
		}
	}
}

// syncTurnSettleStates orchestrates a silky Live -> Settled transition for completed runs:
//  1. Holds the live layout steady while a fast streaming final reply finishes its liquid reveal
//     (plus a 160ms breathing beat) so text never teleports under the user's eyes mid-stream.
//  2. Smoothly collapses the intermediate process from its measured natural height to 0 over
//     340ms while fading in the settled "已工作 N 秒" receipt right above it.
//  3. Settles strictly to 0 FPS once complete (or skips immediately for loaded history / ReduceMotion).
func (s *desktop) syncTurnSettleStates(c *ui.Context, t domain.Thread, v *sessionView, reduceMotion bool) bool {
	if !reduceMotion {
		for _, r := range s.snapshot.Runs {
			if r.ThreadID == t.ID && (r.State == domain.Running || r.State == domain.Dispatching) {
				if v.seenLiveRuns == nil {
					v.seenLiveRuns = make(map[string]bool, 8)
				}
				v.seenLiveRuns[r.ID] = true
			}
		}
	}
	rows := s.cachedTimelineRows(t.ID, v.history)
	now := c.Now()
	const (
		maxWaitReveal = 2500 * time.Millisecond
		settleBreath  = 160 * time.Millisecond
		foldDur       = 340 * time.Millisecond
	)
	anyActive := false
	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowWorkHeader || row.isLive || row.isSegment || len(row.folded) == 0 || row.runID == "" {
			continue
		}
		if s.runStateFor(row.runID) != domain.Completed {
			continue
		}
		if reduceMotion || !v.seenLiveRuns[row.runID] || v.expanded[row.key] {
			if st := v.turnSettle[row.runID]; st != nil {
				st.phase = settleDone
			}
			continue
		}
		if v.turnSettle == nil {
			v.turnSettle = make(map[string]*runSettleState, 8)
		}
		st := v.turnSettle[row.runID]
		if st == nil {
			liveItems, segIndices := s.partitionTurnWorkSegments(row.runID, row.folded)
			for _, idx := range segIndices {
				liveItems[idx].isSegment = true
			}
			st = &runSettleState{
				runID:       row.runID,
				completedAt: now,
				liveItems:   liveItems,
			}
			if v.streamedRuns[row.runID] {
				st.phase = settleWaitingReveal
			} else {
				st.phase = settleFolding
				st.foldStartAt = now
			}
			v.turnSettle[row.runID] = st
		}
		switch st.phase {
		case settleWaitingReveal:
			stillRevealing := false
			for j := i + 1; j < len(rows) && rows[j].runID == row.runID; j++ {
				if rows[j].kind == timelineRowEntry && rows[j].entry.Kind == "assistant" && v.entryRevealing[rows[j].entry.ID] {
					stillRevealing = true
					break
				}
			}
			if stillRevealing && now.Sub(st.completedAt) < maxWaitReveal {
				anyActive = true
				c.AnimationFrame()
				continue
			}
			if st.revealedAt.IsZero() {
				st.revealedAt = now
			}
			if now.Sub(st.revealedAt) < settleBreath {
				anyActive = true
				c.AnimationFrame()
				continue
			}
			st.phase = settleFolding
			st.foldStartAt = now
			st.progress = 0
			anyActive = true
			c.AnimationFrame()
		case settleFolding:
			if st.naturalH <= 0 {
				// First folding frame measures the exact natural height of intermediate steps
				// before shrinking so the final answer starts gliding from 0.0px offset.
				st.foldStartAt = now
				st.progress = 0
				anyActive = true
				c.AnimationFrame()
				continue
			}
			el := now.Sub(st.foldStartAt)
			if el >= foldDur {
				st.progress = 1
				st.phase = settleDone
				continue
			}
			st.progress = smoothEaseInOut(float32(el) / float32(foldDur))
			anyActive = true
			c.AnimationFrame()
		}
	}
	return anyActive
}

type timelineListRowKind uint8

const (
	timelineListContent timelineListRowKind = iota
	timelineListTool
	timelineListLiveTrace
	timelineListFoldingProcess
	timelineListDisclosureAnim
)

type timelineListRow struct {
	kind          timelineListRowKind
	key           string
	animKey       string
	model         *timelineRow
	items         []timelineRow
	settle        *runSettleState
	disclosure    *disclosureAnim
	settleOpacity float32
	gap           float32
	folded        bool
	toolIndex     int
}

func isTraceStepRow(r *timelineRow) bool {
	if r == nil {
		return false
	}
	switch r.kind {
	case timelineRowToolGroup, timelineRowToolStep:
		return true
	case timelineRowEntry:
		return r.entry.Kind == "reasoning"
	default:
		return false
	}
}

func isLiveTraceBundleRow(r *timelineRow) bool {
	if r == nil {
		return false
	}
	switch r.kind {
	case timelineRowWorkHeader, timelineRowLiveStatus:
		return true
	case timelineRowEntry:
		return r.entry.Kind == "reasoning"
	default:
		return false
	}
}

func reasoningRowEntries(r timelineRow) []domain.Entry {
	if r.kind != timelineRowEntry || r.entry.Kind != "reasoning" {
		return nil
	}
	if len(r.tools) > 0 {
		return r.tools
	}
	return []domain.Entry{r.entry}
}

func reasoningRowTail(r timelineRow) domain.Entry {
	if len(r.tools) > 0 {
		return r.tools[len(r.tools)-1]
	}
	return r.entry
}

func mergeReasoningIntoRow(dst *timelineRow, extra ...domain.Entry) {
	if dst == nil || len(extra) == 0 {
		return
	}
	if len(dst.tools) == 0 {
		dst.tools = append([]domain.Entry{dst.entry}, extra...)
	} else {
		dst.tools = append(dst.tools, extra...)
	}
}

func anyEntryRevealing(v *sessionView, entries []domain.Entry) bool {
	if v == nil {
		return false
	}
	for _, e := range entries {
		if v.entryRevealing[e.ID] {
			return true
		}
	}
	return false
}

func (s *desktop) isRunActiveState(runID string) bool {
	if runID == "" {
		return false
	}
	st := s.runStateFor(runID)
	return st == domain.Running || st == domain.Dispatching || st == domain.Cancelling || st == domain.NeedsReconcile
}

const (
	liveToolTailGrace   = 320 * time.Millisecond
	liveReasonTailGrace = 380 * time.Millisecond
)

// syncLiveTraceGrace coordinates two calm anti-strobe windows during an active turn:
//  1. Tool -> Tool/Waiting (320ms): holds a just-finished tail tool segment stationary so
//     back-to-back commands morph smoothly on one bar without flashing a separate "思考中" row.
//  2. Reasoning -> Tool (380ms): holds a live-seen reasoning entry gently active after its
//     streamPacer finishes revealing so a quick Thinking -> Tool handoff never flashes a
//     phantom bottom "思考中" row in between.
func (s *desktop) syncLiveTraceGrace(c *ui.Context, t domain.Thread, v *sessionView, reduceMotion bool) {
	if v == nil {
		return
	}
	rows := s.cachedTimelineRows(t.ID, v.history)
	now := c.Now()

	// Track which reasoning entries have ever been observed actively streaming so pre-completed
	// history entries never incur an artificial grace delay.
	if !reduceMotion {
		for i := range rows {
			r := &rows[i]
			if r.kind == timelineRowEntry && r.entry.Kind == "reasoning" && s.isRunActiveState(r.runID) {
				tail := reasoningRowTail(*r)
				if isReasoningEntryLive(tail, v.history, true) {
					if v.seenLiveReasoning == nil {
						v.seenLiveReasoning = make(map[string]bool, 8)
					}
					v.seenLiveReasoning[r.entry.ID] = true
					v.seenLiveReasoning[tail.ID] = true
				}
			}
		}
	}

	activeSegKeys := make(map[string]struct{}, 4)
	activeReasonKeys := make(map[string]struct{}, 4)
	clear(v.liveSegGraceActive)
	clear(v.liveReasonGraceActive)

	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowWorkHeader || !row.isLive || len(row.folded) > 0 || i == 0 {
			continue
		}
		prev := &rows[i-1]
		if prev.runID != row.runID {
			continue
		}

		// Case 1: Tail tool segment just finished -> hold live for 320ms anti-strobe grace.
		if row.afterToolSeg && prev.kind == timelineRowWorkHeader && len(prev.folded) > 0 {
			if reduceMotion {
				delete(v.liveSegGrace, prev.key)
				continue
			}
			activeSegKeys[prev.key] = struct{}{}
			if v.liveSegGrace == nil {
				v.liveSegGrace = make(map[string]time.Time, 4)
			}
			endedAt, ok := v.liveSegGrace[prev.key]
			if !ok {
				endedAt = now
				v.liveSegGrace[prev.key] = endedAt
			}
			if rem := liveToolTailGrace - now.Sub(endedAt); rem > 0 {
				if v.liveSegGraceActive == nil {
					v.liveSegGraceActive = make(map[string]bool, 4)
				}
				v.liveSegGraceActive[prev.key] = true
				c.After(rem)
			}
			continue
		}

		// Case 2: Tail reasoning block just finished -> wait for streamPacer/fade reveal, then
		// hold 380ms calm grace so an imminent next thought segment or tool call unfolds directly
		// with zero flash.
		if row.afterReasoning && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" {
			leadID := prev.entry.ID
			tail := reasoningRowTail(*prev)
			entries := reasoningRowEntries(*prev)
			seen := v.seenLiveReasoning[leadID] || v.seenLiveReasoning[tail.ID]
			if reduceMotion || !seen {
				delete(v.liveReasonGrace, leadID)
				continue
			}
			activeReasonKeys[leadID] = struct{}{}
			if anyEntryRevealing(v, entries) {
				// Still revealing paced thinking text; hold off starting the post-reveal grace timer.
				delete(v.liveReasonGrace, leadID)
				continue
			}
			if v.liveReasonGrace == nil {
				v.liveReasonGrace = make(map[string]time.Time, 4)
			}
			endedAt, ok := v.liveReasonGrace[leadID]
			if !ok {
				endedAt = now
				v.liveReasonGrace[leadID] = endedAt
			}
			if rem := liveReasonTailGrace - now.Sub(endedAt); rem > 0 {
				if v.liveReasonGraceActive == nil {
					v.liveReasonGraceActive = make(map[string]bool, 4)
				}
				v.liveReasonGraceActive[leadID] = true
				c.After(rem)
			}
		}
	}

	for k := range v.liveSegGrace {
		if _, ok := activeSegKeys[k]; !ok {
			delete(v.liveSegGrace, k)
		}
	}
	for k := range v.liveReasonGrace {
		if _, ok := activeReasonKeys[k]; !ok {
			delete(v.liveReasonGrace, k)
		}
	}
}

func hasActiveTurnSettle(v *sessionView) bool {
	if v == nil {
		return false
	}
	if len(v.liveSegGraceActive) > 0 || len(v.liveReasonGraceActive) > 0 || len(v.entryRevealing) > 0 || len(v.disclosureAnims) > 0 {
		return true
	}
	for _, st := range v.turnSettle {
		if st != nil && st.phase != settleDone {
			return true
		}
	}
	return false
}

func timelineRowGap(prev, row *timelineRow) float32 {
	if prev == nil {
		return 0
	}
	gap := float32(14)
	switch {
	case row.kind == timelineRowEntry && row.entry.Kind == "input":
		gap = 28
	case prev.kind == timelineRowLiveTurnHeader:
		gap = 10
	case isTraceStepRow(row) && (isTraceStepRow(prev) || prev.kind == timelineRowLiveStatus || prev.kind == timelineRowWorkHeader):
		gap = 2
	case row.kind == timelineRowEntry && row.entry.Kind == "assistant" && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning":
		gap = 8
	case row.kind == timelineRowWorkHeader && row.isLive && row.afterToolSeg && prev.kind == timelineRowWorkHeader:
		gap = 4
	case row.kind == timelineRowWorkHeader && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning":
		gap = 6
	case prev.kind == timelineRowWorkHeader && row.kind == timelineRowEntry && row.entry.Kind == "reasoning":
		gap = 6
	case row.kind == timelineRowWorkHeader && prev.kind == timelineRowEntry && prev.entry.Kind == "assistant":
		gap = 10
	case prev.kind == timelineRowWorkHeader && row.kind == timelineRowEntry && row.entry.Kind == "assistant":
		gap = 10
	case row.kind == timelineRowNowLine:
		gap = 6
	case row.kind == timelineRowInterruptedBar:
		gap = 10
	case row.kind == timelineRowSubagentGroup && (isTraceStepRow(prev) || prev.kind == timelineRowLiveStatus || prev.kind == timelineRowWorkHeader):
		gap = 6
	case row.kind == timelineRowChanges:
		gap = 10
	}
	return gap
}

// appendBundledLiveItems appends live-style turn items, grouping each contiguous run of trace
// items (thinking blocks, tool bars, waiting indicators) into ONE timelineListLiveTrace row
// so MyGo's Collapse enter/exit transitions run smoothly at 60fps across Thinking <-> Tool swaps.
func (s *desktop) appendBundledLiveItems(listRows []timelineListRow, items []timelineRow, v *sessionView, firstGap float32, runID string, spanCounter map[string]int) []timelineListRow {
	for i := 0; i < len(items); {
		row := &items[i]
		gap := firstGap
		if i > 0 {
			gap = timelineRowGap(&items[i-1], row)
		}
		if !isLiveTraceBundleRow(row) {
			listRows = appendTimelineListRows(listRows, row, v.expanded, nil, gap, false)
			i++
			continue
		}
		// Collect contiguous trace rows for this span into one persistent Column.
		var group []timelineRow
		j := i
		for j < len(items) && items[j].runID == runID && isLiveTraceBundleRow(&items[j]) {
			cur := items[j]
			// Suppress live-tail/ during active tool grace or reasoning reveal/grace windows.
			if cur.kind == timelineRowWorkHeader && cur.isLive && len(cur.folded) == 0 && j > i {
				prev := &items[j-1]
				if cur.afterToolSeg && prev.kind == timelineRowWorkHeader && len(prev.folded) > 0 &&
					v != nil && v.liveSegGraceActive[prev.key] {
					j++
					continue
				}
				if cur.afterReasoning && prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" &&
					v != nil && (anyEntryRevealing(v, reasoningRowEntries(*prev)) || v.liveReasonGraceActive[prev.entry.ID]) {
					j++
					continue
				}
			}
			// Keep just-finished tail tool segment visually live during its 320ms anti-strobe grace.
			if cur.kind == timelineRowWorkHeader && !cur.isLive && len(cur.folded) > 0 &&
				v != nil && v.liveSegGraceActive[cur.key] {
				cur.isLive = true
				if r, ok := s.run(cur.runID); ok {
					cur.startedAt = r.StartedAt
					if cur.startedAt.IsZero() {
						cur.startedAt = r.CreatedAt
					}
				}
			}
			group = append(group, cur)
			j++
		}
		if len(group) > 0 {
			idx := spanCounter[runID]
			spanCounter[runID] = idx + 1
			listRows = append(listRows, timelineListRow{
				kind:  timelineListLiveTrace,
				key:   fmt.Sprintf("live-trace/%s/%d", runID, idx),
				items: group,
				gap:   gap,
			})
		}
		i = j
	}
	return listRows
}

func (s *desktop) timelineListRows(threadID string, v *sessionView) []timelineListRow {
	rows := s.cachedTimelineRows(threadID, v.history)
	settleActive := hasActiveTurnSettle(v)
	cache := &s.timelineCache
	if !settleActive && cache.listRows != nil && maps.Equal(cache.expanded, v.expanded) {
		return cache.listRows
	}

	// Hand each visible detail to the same virtual list, so opening a long
	// tool group does not turn it into a single oversized row.
	listRows := make([]timelineListRow, 0, len(rows))
	spanCounter := make(map[string]int, 4)
	for i := 0; i < len(rows); {
		row := &rows[i]
		var prev *timelineRow
		if i > 0 {
			prev = &rows[i-1]
		}
		gap := timelineRowGap(prev, row)

		// Group contiguous live-turn trace rows (thinking, tool segments, live indicators) into
		// ONE persistent Column so MyGo's Collapse Enter/Exit transitions animate smoothly at 60fps
		// instead of snapping across virtualized ui.List row boundaries.
		if s.isRunActiveState(row.runID) && isLiveTraceBundleRow(row) {
			runID := row.runID
			j := i
			for j < len(rows) && rows[j].runID == runID && isLiveTraceBundleRow(&rows[j]) {
				j++
			}
			listRows = s.appendBundledLiveItems(listRows, rows[i:j], v, gap, runID, spanCounter)
			i = j
			continue
		}

		if row.kind == timelineRowWorkHeader && !row.isLive && !row.isSegment && len(row.folded) > 0 {
			if st := v.turnSettle[row.runID]; st != nil && !v.expanded[row.key] {
				switch st.phase {
				case settleWaitingReveal:
					// Keep the turn header & bottom divider anchored at the exact same 32px slot
					// while the final answer finishes its liquid reveal above the folding process.
					hdr := timelineRow{
						kind:     timelineRowLiveTurnHeader,
						key:      "live-turn-hdr/" + row.runID,
						runID:    row.runID,
						isLive:   false,
						duration: row.duration,
					}
					listRows = append(listRows, timelineListRow{
						kind:  timelineListContent,
						key:   hdr.key,
						model: &hdr,
						gap:   gap,
					})
					listRows = s.appendBundledLiveItems(listRows, st.liveItems, v, 10, row.runID, spanCounter)
					i++
					continue
				case settleFolding:
					// Keep the settled receipt + bottom divider anchored at full opacity while
					// intermediate steps smoothly collapse beneath the divider line.
					listRows = append(listRows, timelineListRow{
						kind:  timelineListContent,
						key:   row.key,
						model: row,
						gap:   gap,
					})
					listRows = append(listRows, timelineListRow{
						kind:   timelineListFoldingProcess,
						key:    "folding-proc/" + row.runID,
						model:  row,
						settle: st,
						gap:    10 * (1 - st.progress),
					})
					i++
					continue
				}
			}
		}
		listRows = appendTimelineListRows(listRows, row, v.expanded, v.disclosureAnims, gap, false)
		if len(row.folded) > 0 {
			if anim := v.disclosureAnims[row.key]; anim != nil {
				listRows = append(listRows, timelineListRow{
					kind:       timelineListDisclosureAnim,
					key:        "disc-anim/" + row.key,
					animKey:    row.key,
					model:      row,
					disclosure: anim,
					gap:        8 * anim.progress,
				})
			} else if v.expanded[row.key] {
				for j := range row.folded {
					listRows = appendTimelineListRows(listRows, &row.folded[j], v.expanded, v.disclosureAnims, foldedRowGap(row.folded, j), true)
				}
			}
		}
		i++
	}
	if !settleActive {
		cache.expanded = maps.Clone(v.expanded)
		cache.listRows = listRows
	} else {
		cache.listRows = nil
	}
	return listRows
}

func foldedRowGap(folded []timelineRow, j int) float32 {
	if j == 0 {
		return 8
	}
	if isTraceStepRow(&folded[j]) && isTraceStepRow(&folded[j-1]) {
		return 2
	}
	if folded[j].kind == timelineRowSubagentGroup || folded[j-1].kind == timelineRowSubagentGroup {
		return 5
	}
	return 7
}

func appendTimelineListRows(rows []timelineListRow, row *timelineRow, expanded map[string]bool, discAnims map[string]*disclosureAnim, gap float32, folded bool) []timelineListRow {
	rows = append(rows, timelineListRow{kind: timelineListContent, key: row.key, model: row, gap: gap, folded: folded})
	if row.kind == timelineRowToolGroup {
		gkey := row.key + "/group"
		if anim := discAnims[gkey]; anim != nil {
			rows = append(rows, timelineListRow{
				kind:       timelineListDisclosureAnim,
				key:        "disc-anim/" + gkey,
				animKey:    gkey,
				model:      row,
				disclosure: anim,
			})
		} else if expanded[gkey] {
			for i, tool := range row.tools {
				rows = append(rows, timelineListRow{kind: timelineListTool, key: row.key + "/tool/" + tool.ID, model: row, toolIndex: i})
			}
		}
	}
	return rows
}

func (s *desktop) renderTimelineListRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineListRow) {
	if row.kind == timelineListTool {
		s.toolGroupEntry(c, p, v, row.model, row.toolIndex)
		return
	}
	if row.kind == timelineListLiveTrace {
		s.renderLiveTraceSpine(c, p, t, v, row.key, row.items)
		return
	}
	if row.kind == timelineListFoldingProcess {
		s.renderFoldingProcessRow(c, p, t, v, row.settle)
		return
	}
	if row.kind == timelineListDisclosureAnim {
		s.renderDisclosureAnimRow(c, p, t, v, row)
		return
	}

	model := row.model
	switch model.kind {
	case timelineRowLiveTurnHeader:
		s.v1LiveTurnHeader(c, p, t, *model)
	case timelineRowWorkHeader:
		if model.isLive {
			s.v1LiveWorkBar(c, p, t, v, *model)
		} else if row.settleOpacity > 0 && row.settleOpacity < 0.999 {
			ui.Box(c.Key(model.key + "/settle-fade")).FillWidth().Opacity(row.settleOpacity).Children(func() {
				s.v1TurnSummary(c, p, t, v, *model)
			})
		} else {
			s.v1TurnSummary(c, p, t, v, *model)
		}
	case timelineRowLiveStatus:
		s.liveStatusRow(c, p, t, v, *model)
	case timelineRowNowLine:
		s.v1NowLine(c, p, t, v, *model)
	case timelineRowInterruptedBar:
		s.v1InterruptedBar(c, p, t, v, *model)
	case timelineRowToolGroup:
		s.toolGroup(c, p, v, model)
	case timelineRowToolStep:
		s.v1StepRow(c, p, v, model)
	case timelineRowSubagentGroup:
		s.subagentGroup(c, p, t, v, model.tools)
	case timelineRowHookGroup:
		s.hookGroupDivider(c, p, *model)
	case timelineRowChanges:
		s.turnChangesCard(c, p, t, v, *model)
	default:
		if row.folded {
			switch model.entry.Kind {
			case "reasoning":
				s.reasoningBlock(c, p, t, v, reasoningRowEntries(*model), s.isRunActiveState(model.runID))
				return
			case "assistant":
				s.foldedPreambleEntry(c, t, model.entry)
				return
			}
		}
		s.entry(c, p, t, v, *model)
	}
}

func (s *desktop) renderLiveExploreChildren(c *ui.Context, p palette, t domain.Thread, v *sessionView, grp *timelineRow) {
	if grp == nil || grp.kind != timelineRowToolGroup {
		return
	}
	gkey := grp.key + "/group"
	if anim := v.disclosureAnims[gkey]; anim != nil {
		s.renderDisclosureAnimRow(c, p, t, v, timelineListRow{
			kind:       timelineListDisclosureAnim,
			key:        "disc-anim/" + gkey,
			animKey:    gkey,
			model:      grp,
			disclosure: anim,
		})
		return
	}
	if v.expanded[gkey] {
		ui.Column(c.Key("live-grp-body-" + gkey)).FillWidth().Children(func() {
			for k := range grp.tools {
				s.toolGroupEntry(c, p, v, grp, k)
			}
		})
	}
}

// renderLiveTraceSpine renders a contiguous live trace span (thinking blocks, tool bars,
// expanded tool details, and waiting indicators) inside ONE persistent Column connected by a
// whisper-soft 1.5px vertical hairline down the 20x20 icon gutter. Because sibling rows share
// one parent Column instead of separate virtualized ui.List rows, MyGo's Collapse Enter/Exit
// transitions execute smoothly at 60fps across every Thinking <-> Tool transition.
func (s *desktop) renderLiveTraceSpine(c *ui.Context, p palette, t domain.Thread, v *sessionView, key string, items []timelineRow) {
	if len(items) == 0 {
		return
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	collapseTr := traceCollapseTransition(p, reduceMotion)
	ui.Column(c.Key(key)).FillWidth().Children(func() {
		for i := range items {
			item := items[i]
			if i > 0 {
				conn := ui.Box(c.Key(item.key+"/spine-conn")).Height(6).Margin(0, 0, 0, 11.25).
					BorderWidth(0, 0, 0, 1.5).BorderColor(traceSpineColor(p, false)).
					Transition(collapseTr)
				if item.kind == timelineRowWorkHeader && len(item.folded) > 0 {
					if ak := s.liveSegmentAppearProgress(c, v, item, reduceMotion); ak < 0.999 {
						conn.Height(6 * ak).Opacity(ak)
					}
				}
			}
			s.renderTimelineListRow(c, p, t, v, timelineListRow{
				kind:  timelineListContent,
				key:   item.key,
				model: &item,
			})
			if item.kind == timelineRowToolGroup {
				s.renderLiveExploreChildren(c, p, t, v, &item)
			}
			if item.kind == timelineRowWorkHeader && len(item.folded) > 0 && v.expanded[item.key] {
				ui.Column(c.Key(item.key+"/folded-col")).FillWidth().
					Margin(2, 0, 2, 11.25).Padding(2, 0, 4, 14).Gap(3).
					BorderWidth(0, 0, 0, 1.5).BorderColor(traceSpineColor(p, item.isLive)).
					Clip().Transition(collapseTr).Children(func() {
					for j := range item.folded {
						f := item.folded[j]
						if f.kind == timelineRowToolGroup {
							ui.Column(c.Key(f.key + "/grp-wrap")).FillWidth().Children(func() {
								s.renderTimelineListRow(c, p, t, v, timelineListRow{
									kind:   timelineListContent,
									key:    f.key,
									model:  &f,
									folded: true,
								})
								s.renderLiveExploreChildren(c, p, t, v, &f)
							})
							continue
						}
						s.renderTimelineListRow(c, p, t, v, timelineListRow{
							kind:   timelineListContent,
							key:    f.key,
							model:  &f,
							folded: true,
						})
					}
				})
			}
		}
	})
}

// renderFoldingProcessRow smoothly collapses a completed turn's intermediate process rows
// from their measured natural height down to 0 over 340ms (clip + fade + gentle upward tuck)
// so the final answer glides cleanly into place instead of teleporting upward in 1 frame.
func (s *desktop) renderFoldingProcessRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, st *runSettleState) {
	if st == nil || len(st.liveItems) == 0 {
		return
	}
	k := clamp01(st.progress)
	outer := ui.Box(c.Key("fold-proc-clip-" + st.runID)).FillWidth().Clip()
	if st.naturalH > 0 {
		h := st.naturalH * (1 - k)
		if h < 0 {
			h = 0
		}
		outer.Height(h)
	}
	outer.Children(func() {
		inner := ui.Column(c.Key("fold-proc-inner-"+st.runID)).FillWidth().
			Opacity(clamp01(1-k*1.25)).Translate(0, -k*10)
		if st.naturalH <= 0 {
			inner.DrawOver(func(_ *ui.Painter, r ui.Rect) {
				if r.H > 0 && st.naturalH <= 0 {
					st.naturalH = r.H
				}
			})
		}
		inner.Children(func() {
			bundled := s.appendBundledLiveItems(nil, st.liveItems, v, 0, st.runID, make(map[string]int, 2))
			for i := range bundled {
				row := bundled[i]
				if i > 0 && row.gap > 0 {
					ui.Box(c).Height(row.gap)
				}
				s.renderTimelineListRow(c, p, t, v, row)
			}
		})
	})
}

// renderDisclosureAnimRow renders a height-clipped, fading, gently sliding curtain for a
// user-toggled list disclosure (settled turn summary, interrupted bar, or explore tool group).
// Using ClipY() with a Shrink(0) inner column measures true intrinsic height on Frame 0 while
// clipping at 0px on expand (zero 1-frame flash) and matching full height on collapse (zero pop),
// handing off invisibly to virtualized ui.List rows once settled.
func (s *desktop) renderDisclosureAnimRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineListRow) {
	anim := row.disclosure
	model := row.model
	if anim == nil || model == nil {
		return
	}
	k := clamp01(anim.progress)
	clip := ui.Column(c.Key("disc-clip-" + row.animKey)).FillWidth().Shrink(0)
	var inner ui.Element
	clip.Children(func() {
		inner = ui.Column(c.Key("disc-inner-" + row.animKey)).FillWidth().Shrink(0)
		if k < 0.999 {
			opScale := float32(1.45)
			if !anim.opening {
				opScale = 1.35
			}
			inner.Opacity(clamp01(k*opScale)).Translate(0, -(1-k)*8)
		}
		inner.Children(func() {
			if model.kind == timelineRowToolGroup {
				limit := min(len(model.tools), 40)
				for idx := range limit {
					s.toolGroupEntry(c, p, v, model, idx)
				}
				return
			}
			limit := min(len(model.folded), 32)
			for j := range limit {
				if j > 0 {
					if gap := foldedRowGap(model.folded, j); gap > 0 {
						ui.Box(c).Height(gap)
					}
				}
				f := model.folded[j]
				s.renderTimelineListRow(c, p, t, v, timelineListRow{
					kind:   timelineListContent,
					key:    f.key,
					model:  &f,
					folded: true,
				})
				if f.kind == timelineRowToolGroup && v.expanded[f.key+"/group"] {
					tLimit := min(len(f.tools), 24)
					for idx := range tLimit {
						s.toolGroupEntry(c, p, v, &f, idx)
					}
				}
			}
		})
	})
	if h := inner.Bounds().H; h > 0 {
		anim.naturalH = h
	}
	if anim.naturalH > 0 {
		if k < 0.999 {
			clip.ClipY().Height(anim.naturalH * k)
		}
	} else if anim.opening {
		clip.ClipY().Height(0)
	}
}

type timelineCache struct {
	threadID string
	history  []domain.Entry
	runs     []domain.Run
	rows     []timelineRow
	expanded map[string]bool
	listRows []timelineListRow
}

func (s *desktop) cachedTimelineRows(threadID string, history []domain.Entry) []timelineRow {
	cache := &s.timelineCache
	runs := s.snapshot.Runs
	if cache.rows != nil && cache.threadID == threadID &&
		slices.EqualFunc(cache.history, history, sameTimelineEntry) &&
		slices.EqualFunc(cache.runs, runs, sameTimelineRun) {
		return cache.rows
	}
	cache.threadID = threadID
	cache.history = slices.Clone(history)
	cache.runs = slices.Clone(runs)
	cache.rows = s.buildTimelineRows(threadID, history)
	cache.listRows = nil
	return cache.rows
}

func sameIntPtr(a, b *int) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

func sameTimelineEntry(a, b domain.Entry) bool {
	return a.Seq == b.Seq && a.ID == b.ID && a.RunID == b.RunID && a.Kind == b.Kind &&
		a.Title == b.Title && a.Text == b.Text && a.Status == b.Status &&
		a.StartedAt.Equal(b.StartedAt) && a.EndedAt.Equal(b.EndedAt) &&
		sameIntPtr(a.ExitCode, b.ExitCode) &&
		a.OutputLines == b.OutputLines && a.OutputBytes == b.OutputBytes &&
		slices.Equal(a.Attachments, b.Attachments) && slices.Equal(a.Skills, b.Skills)
}

func sameTimelineRun(a, b domain.Run) bool {
	return a.ID == b.ID && a.ThreadID == b.ThreadID && a.Kind == b.Kind && a.TaskID == b.TaskID &&
		a.State == b.State && a.StartedAt == b.StartedAt && a.CreatedAt == b.CreatedAt && a.FinishedAt == b.FinishedAt
}

// markParallelSteps annotates consecutive overlapping timelineRowToolStep rows
// so V1 renders a 2px cyan left rail + `并行 n` cap (SPEC §5.1, §5.4).
func markParallelSteps(rows []timelineRow) {
	isRunningStatus := func(st string) bool {
		low := strings.ToLower(strings.TrimSpace(st))
		return low == "inprogress" || low == "running"
	}
	overlaps := func(a, b timelineRow) bool {
		if a.kind != timelineRowToolStep || b.kind != timelineRowToolStep || len(a.tools) == 0 || len(b.tools) == 0 {
			return false
		}
		ea := a.tools[len(a.tools)-1]
		eb := b.tools[0]
		if isRunningStatus(ea.Status) && isRunningStatus(eb.Status) {
			return true
		}
		if !ea.StartedAt.IsZero() && !ea.EndedAt.IsZero() && !eb.StartedAt.IsZero() && !ea.StartedAt.Equal(ea.EndedAt) {
			return eb.StartedAt.Add(100 * time.Millisecond).Before(ea.EndedAt)
		}
		return false
	}
	for i := 0; i < len(rows); {
		if rows[i].kind != timelineRowToolStep {
			i++
			continue
		}
		j := i + 1
		for j < len(rows) && overlaps(rows[j-1], rows[j]) {
			j++
		}
		if count := j - i; count >= 2 {
			for k := 0; k < count; k++ {
				rows[i+k].parallelTotal = count
				rows[i+k].parallelIndex = k
			}
		}
		i = j
	}
}

// demoteSingletonExploreGroups turns any 1-entry ExploreGroup into a clean standalone
// StepLine so a single `Read README.md` doesn't get wrapped in an unnecessary group header.
func demoteSingletonExploreGroups(rows []timelineRow) {
	for i := range rows {
		if rows[i].kind == timelineRowToolGroup && len(rows[i].tools) == 1 {
			rows[i].kind = timelineRowToolStep
		}
	}
}

// coalesceAdjacentTimelineGroups merges adjacent subagent groups, explore groups, or
// consecutive reasoning blocks within a single turn span after filtering out non-step entries.
func coalesceAdjacentTimelineGroups(rows []timelineRow) []timelineRow {
	if len(rows) < 2 {
		return rows
	}
	out := rows[:0]
	for _, r := range rows {
		if len(out) > 0 {
			prev := &out[len(out)-1]
			if prev.kind == r.kind && prev.runID == r.runID &&
				(r.kind == timelineRowSubagentGroup || r.kind == timelineRowToolGroup) {
				prev.tools = append(prev.tools, r.tools...)
				continue
			}
			if prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" &&
				r.kind == timelineRowEntry && r.entry.Kind == "reasoning" && prev.runID == r.runID {
				mergeReasoningIntoRow(prev, reasoningRowEntries(r)...)
				continue
			}
		}
		out = append(out, r)
	}
	return out
}

// isFoldableWorkRow reports whether a timeline row belongs to foldable tool/command/subagent
// execution trace. Reasoning (thinking), assistant prose, user steering, failed hooks, plans,
// and diagnostics NEVER fold into work-hdr — they remain directly visible in chronological order.
func isFoldableWorkRow(row timelineRow) bool {
	switch row.kind {
	case timelineRowToolGroup, timelineRowToolStep, timelineRowSubagentGroup:
		return true
	default:
		return false
	}
}

func segmentHasRunningTool(rows []timelineRow) bool {
	for _, r := range rows {
		for _, tool := range r.tools {
			st := strings.ToLower(strings.TrimSpace(tool.Status))
			if st == "" || st == "inprogress" || st == "running" {
				return true
			}
		}
	}
	return false
}

// segmentWorkDuration returns the elapsed wall time covered by one contiguous folded work segment.
func segmentWorkDuration(rows []timelineRow) time.Duration {
	var minStart, maxEnd time.Time
	consider := func(e domain.Entry) {
		if !e.StartedAt.IsZero() && (minStart.IsZero() || e.StartedAt.Before(minStart)) {
			minStart = e.StartedAt
		}
		end := e.EndedAt
		if end.IsZero() {
			end = e.StartedAt
		}
		if !end.IsZero() && (maxEnd.IsZero() || end.After(maxEnd)) {
			maxEnd = end
		}
	}
	for _, r := range rows {
		if len(r.tools) > 0 {
			for _, tool := range r.tools {
				consider(tool)
			}
		} else {
			consider(r.entry)
		}
	}
	if minStart.IsZero() || maxEnd.IsZero() || maxEnd.Before(minStart) {
		return 0
	}
	return maxEnd.Sub(minStart)
}

func workSegmentKey(runID string, segIdx int) string {
	if segIdx == 0 {
		return "work-hdr/" + runID
	}
	return fmt.Sprintf("work-hdr/%s/seg/%d", runID, segIdx)
}

// partitionTurnWorkSegments walks a turn's entries in strict chronological order, folding ONLY
// contiguous spans of tools, subagents, and reasoning into compact work-header bars while
// keeping every assistant reply, steering message, and non-tool entry visible inline.
func (s *desktop) partitionTurnWorkSegments(runID string, body []timelineRow) ([]timelineRow, []int) {
	items := make([]timelineRow, 0, len(body))
	var segIndices []int
	for i := 0; i < len(body); {
		if !isFoldableWorkRow(body[i]) {
			items = append(items, body[i])
			i++
			continue
		}
		j := i + 1
		for j < len(body) && isFoldableWorkRow(body[j]) {
			j++
		}
		span := append([]timelineRow(nil), body[i:j]...)
		segIdx := len(segIndices)
		segIndices = append(segIndices, len(items))
		items = append(items, timelineRow{
			kind:       timelineRowWorkHeader,
			key:        workSegmentKey(runID, segIdx),
			runID:      runID,
			folded:     span,
			duration:   segmentWorkDuration(span),
			traceStats: s.collectTurnTraceStats(span, nil),
		})
		i = j
	}
	return items, segIndices
}

func (s *desktop) buildTimelineRows(threadID string, history []domain.Entry) []timelineRow {
	var raw []timelineRow
	turnHooks := make(map[string][]domain.Entry)
	for _, e := range history {
		if e.Kind == "usage" || (e.Kind == "result" && e.Status == string(domain.Completed) && e.Text == "") {
			continue
		}
		if e.Kind == "assistant" && strings.TrimSpace(e.Text) == "" {
			continue
		}
		if e.Kind == "reasoning" && strings.TrimSpace(e.Text) == "" {
			// SPEC §5.3: Skip empty reasoning shorter than 2.5s.
			if entryDuration(e, time.Now(), false) < 2500*time.Millisecond {
				continue
			}
		}
		if e.Kind == "input" && e.RunID != "" {
			if r, ok := s.run(e.RunID); ok && (r.State == domain.Queued || (r.State == domain.Cancelled && r.Kind == "agent" && r.TaskID == "")) {
				continue
			}
		}
		// Extract routine turn hooks BEFORE grouping so interleaved preToolUse/postToolUse
		// hooks never fragment consecutive subagents or read-only explore steps.
		// Failed/blocked hooks stay inline while still being counted in turnHooks in order.
		if isHookEntry(e) {
			if e.RunID != "" {
				turnHooks[e.RunID] = append(turnHooks[e.RunID], e)
				if !isHookFailed(e) {
					continue
				}
			} else if !isHookFailed(e) {
				if len(raw) > 0 && raw[len(raw)-1].kind == timelineRowHookGroup && raw[len(raw)-1].runID == "" {
					raw[len(raw)-1].hooks = append(raw[len(raw)-1].hooks, e)
					continue
				}
				raw = append(raw, timelineRow{
					kind:  timelineRowHookGroup,
					key:   "hook-grp/" + e.ID,
					hooks: []domain.Entry{e},
				})
				continue
			}
		}
		if e.Kind == "tool" && isSubagentToolEntry(e) {
			if e.RunID != "" && len(raw) > 0 {
				prev := &raw[len(raw)-1]
				if prev.kind == timelineRowSubagentGroup && prev.runID == e.RunID {
					prev.tools = append(prev.tools, e)
					continue
				}
			}
			raw = append(raw, timelineRow{
				kind:  timelineRowSubagentGroup,
				key:   e.ID,
				runID: e.RunID,
				tools: []domain.Entry{e},
			})
			continue
		}
		if e.Kind == "tool" {
			pt := s.classifyToolEntry(e)
			// SPEC §5.4: ONLY consecutive read-only exploration steps without real errors join ExploreGroup.
			if pt.IsExplore && !pt.IsRealError {
				if e.RunID != "" && len(raw) > 0 {
					prev := &raw[len(raw)-1]
					if prev.kind == timelineRowToolGroup && prev.runID == e.RunID {
						prev.tools = append(prev.tools, e)
						continue
					}
				}
				raw = append(raw, timelineRow{
					kind:  timelineRowToolGroup,
					key:   e.ID,
					runID: e.RunID,
					tools: []domain.Entry{e},
				})
				continue
			}
			// Standalone step (edit / script / build / test / cmd / mcp / web / image / real failure):
			// merge consecutive identical settled steps into ×n repeat badge (SPEC §5.4).
			if e.RunID != "" && len(raw) > 0 && !pt.IsRunning && !pt.IsRealError && !pt.IsInterrupted && pt.Object != "" {
				prev := &raw[len(raw)-1]
				if prev.kind == timelineRowToolStep && prev.runID == e.RunID && len(prev.tools) > 0 {
					prevPT := s.classifyToolEntry(prev.tools[len(prev.tools)-1])
					if !prevPT.IsRunning && !prevPT.IsRealError && !prevPT.IsInterrupted &&
						prevPT.Category == pt.Category && prevPT.Object == pt.Object && prevPT.ObjectSub == pt.ObjectSub {
						prev.tools = append(prev.tools, e)
						continue
					}
				}
			}
			raw = append(raw, timelineRow{
				kind:  timelineRowToolStep,
				key:   e.ID,
				runID: e.RunID,
				tools: []domain.Entry{e},
			})
			continue
		}
		// Merge consecutive reasoning entries within the same turn immediately (live or settled)
		// so multi-segment thinking unfolds inside ONE continuous block and vertical rail instead
		// of splitting into a second header that abruptly flashes/teleports upon completion.
		if e.Kind == "reasoning" && e.RunID != "" && len(raw) > 0 {
			prev := &raw[len(raw)-1]
			if prev.kind == timelineRowEntry && prev.entry.Kind == "reasoning" && prev.runID == e.RunID {
				mergeReasoningIntoRow(prev, e)
				continue
			}
		}
		raw = append(raw, timelineRow{
			kind:  timelineRowEntry,
			key:   e.ID,
			runID: e.RunID,
			entry: e,
		})
	}
	demoteSingletonExploreGroups(raw)

	out := make([]timelineRow, 0, len(raw)+6)
	warnings := make(map[string][]string)
	worktree := ""
	for _, th := range s.snapshot.Threads {
		if th.ID == threadID {
			worktree = th.Worktree
			break
		}
	}
	activeRun, hasActive := s.active(threadID)
	emittedActive := false
	for i := 0; i < len(raw); {
		item := raw[i]
		if item.runID == "" {
			if item.kind == timelineRowEntry && item.entry.Kind == "changes" {
				if parsed, ok := domain.ParseTurnChanges(item.entry.Text); ok && len(parsed.Files) > 0 {
					tc := parsed
					out = append(out, timelineRow{
						kind:        timelineRowChanges,
						key:         "turn-changes/" + item.key,
						turnChanges: &tc,
						changeTree:  buildChangeTree(tc.Files),
					})
				}
				i++
				continue
			}
			out = append(out, item)
			i++
			continue
		}
		runID := item.runID
		j := i
		for j < len(raw) && raw[j].runID == runID {
			j++
		}
		span := raw[i:j]
		i = j

		// Emit leading user input bubble first (if present in this span).
		startIdx := 0
		if span[0].kind == timelineRowEntry && span[0].entry.Kind == "input" {
			out = append(out, span[0])
			startIdx = 1
		}
		var turnChanges *domain.TurnChanges
		body := slices.DeleteFunc(span[startIdx:], func(row timelineRow) bool {
			e := row.entry
			if row.kind == timelineRowEntry && e.Kind == "changes" {
				if parsed, ok := domain.ParseTurnChanges(e.Text); ok && len(parsed.Files) > 0 {
					tc := parsed
					turnChanges = &tc
				}
				return true
			}
			if e.Kind != "diagnostic" || !strings.EqualFold(strings.TrimSpace(e.Title), "warning") {
				return false
			}
			obj, trailing := splitLeadingJSONObject(e.Text)
			if message := runtimeEventMessage(obj, trailing); message != "" {
				if pth := jsonStringField(obj, "path"); pth != "" && !strings.Contains(message, pth) {
					message += "\n" + pth
				}
				if !slices.Contains(warnings[runID], message) {
					warnings[runID] = append(warnings[runID], message)
				}
			}
			return true
		})
		body = coalesceAdjacentTimelineGroups(body)
		markParallelSteps(body)
		startedAt, duration, isLive := s.runWorkTiming(runID, history)
		runState := s.runStateFor(runID)

		if isLive {
			if hasActive && runID == activeRun.ID {
				emittedActive = true
			}
			if runState == domain.NeedsReconcile {
				out = append(out, timelineRow{
					kind:   timelineRowLiveStatus,
					key:    "live-status/" + runID,
					runID:  runID,
					isLive: true,
				})
				out = append(out, body...)
				continue
			}

			// Top live turn header ("已工作 N 秒" + full-width 1px bottom divider) anchors
			// the turn in the exact same 32px slot that settled v1TurnSummary occupies.
			out = append(out, timelineRow{
				kind:      timelineRowLiveTurnHeader,
				key:       "live-turn-hdr/" + runID,
				runID:     runID,
				isLive:    true,
				startedAt: startedAt,
			})

			// Chronological tool-only folding: ONLY contiguous tool/command/subagent spans fold
			// into compact work bars; BOTH reasoning (thinking) and assistant replies stream and
			// remain visible directly inline in strict chronological order.
			liveItems, segIndices := s.partitionTurnWorkSegments(runID, body)
			if len(liveItems) > 0 {
				last := &liveItems[len(liveItems)-1]
				if last.kind == timelineRowEntry && last.entry.Kind == "assistant" {
					st := strings.ToLower(strings.TrimSpace(last.entry.Status))
					if st != "completed" && st != "failed" && st != "interrupted" {
						last.isStreaming = true
					}
				}
			}
			if len(liveItems) == 0 {
				out = append(out, timelineRow{
					kind:      timelineRowWorkHeader,
					key:       "live-init/" + runID,
					runID:     runID,
					isLive:    true,
					startedAt: startedAt,
				})
				continue
			}

			hasLiveBar := false
			for _, idx := range segIndices {
				seg := &liveItems[idx]
				seg.isSegment = true
				// A tool segment is live ONLY while it actually has a running tool; once its
				// tools finish, it settles cleanly in place as a completed tool chip instead of
				// morphing back into "思考中 · N 步". (Rapid consecutive tools stay stationary
				// via syncLiveToolGrace's 260ms anti-strobe grace window.)
				if segmentHasRunningTool(seg.folded) {
					seg.isLive = true
					seg.startedAt = startedAt
					hasLiveBar = true
				}
			}

			// Avoid stacking a duplicate "思考中" bar when reasoning or assistant text is already
			// visibly streaming at the tail; if the last item is settled while the run is still
			// running (waiting for next step), append a calm bottom live indicator.
			if !hasLiveBar {
				last := liveItems[len(liveItems)-1]
				tailStreaming := false
				if last.kind == timelineRowEntry {
					switch last.entry.Kind {
					case "assistant":
						tailStreaming = last.isStreaming
					case "reasoning":
						tailStreaming = isReasoningEntryLive(reasoningRowTail(last), history, true)
					}
				}
				if !tailStreaming {
					liveItems = append(liveItems, timelineRow{
						kind:           timelineRowWorkHeader,
						key:            "live-tail/" + runID,
						runID:          runID,
						isLive:         true,
						afterReasoning: last.kind == timelineRowEntry && last.entry.Kind == "reasoning",
						afterToolSeg:   last.kind == timelineRowWorkHeader && len(last.folded) > 0,
						startedAt:      startedAt,
					})
				}
			}
			out = append(out, liveItems...)
			continue
		}

		if turnChanges == nil {
			turnChanges = s.extractTurnChangesFromTools(body, worktree)
		}

		if len(body) == 0 && len(warnings[runID]) == 0 && len(turnHooks[runID]) == 0 && turnChanges == nil {
			continue
		}

		// Split trailing result alerts (interrupted/failed) from turn work/output.
		tailResultStart := len(body)
		for tailResultStart > 0 && body[tailResultStart-1].kind == timelineRowEntry && body[tailResultStart-1].entry.Kind == "result" {
			tailResultStart--
		}
		workAndReply := body[:tailResultStart]
		trailingResults := body[tailResultStart:]
		traceStats := s.collectTurnTraceStats(workAndReply, turnChanges)

		// Detect interrupted or failed turn from runState or trailing result entries.
		isInterruptedTurn := runState == domain.Interrupted
		isFailedTurn := runState == domain.Failed
		if !isInterruptedTurn && !isFailedTurn {
			for _, tr := range trailingResults {
				switch domain.State(tr.entry.Status) {
				case domain.Interrupted:
					isInterruptedTurn = true
				case domain.Failed:
					isFailedTurn = true
				}
			}
		}

		// Preserve any user-authored steering messages inline; never hide them inside a collapsed work group.
		hasSteer := false
		for _, b := range workAndReply {
			if b.kind == timelineRowEntry && b.entry.Kind == "steer" {
				hasSteer = true
				break
			}
		}

		// Interrupted turns emit ONE unified borderless bar (`timelineRowInterruptedBar`)
		// holding all folded intermediate process steps (keeping user steering inline) plus
		// the Continue action on the latest stopped turn.
		if isInterruptedTurn {
			var intrDetail domain.Entry
			for _, tr := range trailingResults {
				if strings.TrimSpace(tr.entry.Text) != "" {
					intrDetail = tr.entry
					break
				}
			}
			var intrFolded []timelineRow
			var intrInline []timelineRow
			for _, b := range workAndReply {
				if b.kind == timelineRowEntry && b.entry.Kind == "steer" {
					intrInline = append(intrInline, b)
				} else {
					intrFolded = append(intrFolded, b)
				}
			}
			out = append(out, timelineRow{
				kind:         timelineRowInterruptedBar,
				key:          "work-hdr/" + runID,
				runID:        runID,
				entry:        intrDetail,
				folded:       intrFolded,
				duration:     duration,
				traceStats:   traceStats,
				showContinue: !hasActive && i >= len(raw),
			})
			out = append(out, intrInline...)
			if turnChanges != nil {
				out = append(out, timelineRow{
					kind:        timelineRowChanges,
					key:         "turn-changes/" + runID,
					runID:       runID,
					turnChanges: turnChanges,
					changeTree:  buildChangeTree(turnChanges.Files),
				})
			}
			continue
		}

		// Failed turns and steered turns keep steering messages, assistant replies, and
		// failure notices visible directly, while folding intermediate tool/reasoning steps.
		if isFailedTurn || hasSteer {
			var fFolded []timelineRow
			var fInline []timelineRow
			for _, b := range workAndReply {
				if b.kind == timelineRowEntry && (b.entry.Kind == "steer" || b.entry.Kind == "assistant") {
					fInline = append(fInline, b)
				} else {
					fFolded = append(fFolded, b)
				}
			}
			out = append(out, timelineRow{
				kind:       timelineRowWorkHeader,
				key:        "work-hdr/" + runID,
				runID:      runID,
				folded:     fFolded,
				duration:   duration,
				traceStats: traceStats,
			})
			out = append(out, fInline...)
			out = append(out, trailingResults...)
			if turnChanges != nil {
				out = append(out, timelineRow{
					kind:        timelineRowChanges,
					key:         "turn-changes/" + runID,
					runID:       runID,
					turnChanges: turnChanges,
					changeTree:  buildChangeTree(turnChanges.Files),
				})
			}
			continue
		}

		// Completed turn: collapse intermediate process (thoughts, tools, subagents, preambles)
		// into ONE unified TurnSummary receipt and keep ONLY the final assistant output visible
		// directly below it (clicking the receipt expands the full process on demand).
		var interSteps []timelineRow
		var finalReplies []timelineRow
		if len(workAndReply) > 0 {
			trailStart := len(workAndReply)
			for trailStart > 0 && workAndReply[trailStart-1].kind == timelineRowEntry && workAndReply[trailStart-1].entry.Kind == "assistant" {
				trailStart--
			}
			if trailStart < len(workAndReply) {
				if trailStart > 0 {
					interSteps = append([]timelineRow(nil), workAndReply[:trailStart]...)
				}
				finalReplies = append([]timelineRow(nil), workAndReply[trailStart:]...)
				finalReplies[0].forceHeader = true
			} else {
				lastAsstIdx := -1
				for k := len(workAndReply) - 1; k >= 0; k-- {
					if workAndReply[k].kind == timelineRowEntry && workAndReply[k].entry.Kind == "assistant" {
						lastAsstIdx = k
						break
					}
				}
				if lastAsstIdx >= 0 {
					reply := workAndReply[lastAsstIdx]
					reply.forceHeader = true
					finalReplies = []timelineRow{reply}
					interSteps = make([]timelineRow, 0, len(workAndReply)-1)
					interSteps = append(interSteps, workAndReply[:lastAsstIdx]...)
					interSteps = append(interSteps, workAndReply[lastAsstIdx+1:]...)
				} else {
					interSteps = append([]timelineRow(nil), workAndReply...)
				}
			}
		}

		// Surface failed/blocked hooks directly inline instead of hiding them inside folded work steps.
		var failedHooks []timelineRow
		if len(interSteps) > 0 {
			filtered := interSteps[:0]
			for _, step := range interSteps {
				if step.kind == timelineRowEntry && isHookEntry(step.entry) && isHookFailed(step.entry) {
					failedHooks = append(failedHooks, step)
					continue
				}
				filtered = append(filtered, step)
			}
			interSteps = filtered
		}

		hasWorkReceipt := len(interSteps) > 0 || (len(warnings[runID]) > 0 && len(finalReplies) == 0) || (duration > 0 && len(warnings[runID]) == 0)
		if hasWorkReceipt && len(finalReplies) > 0 {
			// The settled TurnSummary receipt ("已工作 N 秒") directly above already displays
			// the agent logo; avoid stacking a duplicate agent avatar header or popping +31px on settle.
			finalReplies[0].forceHeader = false
		}
		if len(interSteps) > 0 {
			out = append(out, timelineRow{
				kind:       timelineRowWorkHeader,
				key:        "work-hdr/" + runID,
				runID:      runID,
				folded:     interSteps,
				duration:   duration,
				traceStats: traceStats,
			})
		} else if (len(warnings[runID]) > 0 && len(finalReplies) == 0) || (duration > 0 && len(warnings[runID]) == 0) {
			out = append(out, timelineRow{
				kind:       timelineRowWorkHeader,
				key:        "work-hdr/" + runID,
				runID:      runID,
				duration:   duration,
				traceStats: traceStats,
			})
		}
		out = append(out, failedHooks...)
		out = append(out, finalReplies...)
		out = append(out, trailingResults...)
		if turnChanges != nil {
			out = append(out, timelineRow{
				kind:        timelineRowChanges,
				key:         "turn-changes/" + runID,
				runID:       runID,
				turnChanges: turnChanges,
				changeTree:  buildChangeTree(turnChanges.Files),
			})
		}
	}
	if hasActive && !emittedActive {
		if activeRun.State == domain.NeedsReconcile {
			out = append(out, timelineRow{
				kind:   timelineRowLiveStatus,
				key:    "live-status/" + activeRun.ID,
				runID:  activeRun.ID,
				isLive: true,
			})
		} else {
			out = append(out,
				timelineRow{
					kind:      timelineRowLiveTurnHeader,
					key:       "live-turn-hdr/" + activeRun.ID,
					runID:     activeRun.ID,
					isLive:    true,
					startedAt: activeRun.StartedAt,
				},
				timelineRow{
					kind:      timelineRowWorkHeader,
					key:       "live-init/" + activeRun.ID,
					runID:     activeRun.ID,
					isLive:    true,
					startedAt: activeRun.StartedAt,
				},
			)
		}
	}
	placeTurnWarnings(out, warnings)
	out = placeTurnHooks(out, turnHooks)
	return out
}

func placeTurnHooks(rows []timelineRow, hooksByRun map[string][]domain.Entry) []timelineRow {
	if len(hooksByRun) == 0 {
		return rows
	}
	// Prefer the turn's work/live bar so routine hooks stay unobtrusive alongside
	// turn metadata; fall back to the assistant reply header if there was no work bar.
	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowWorkHeader && row.kind != timelineRowLiveStatus && row.kind != timelineRowInterruptedBar {
			continue
		}
		if entries := hooksByRun[row.runID]; len(entries) > 0 {
			row.hooks = entries
			delete(hooksByRun, row.runID)
		}
	}
	for i := range rows {
		if len(hooksByRun) == 0 {
			break
		}
		row := &rows[i]
		if row.kind != timelineRowEntry || row.entry.Kind != "assistant" {
			continue
		}
		if entries := hooksByRun[row.runID]; len(entries) > 0 {
			row.hooks = entries
			row.forceHeader = true
			delete(hooksByRun, row.runID)
		}
	}
	// If any turn consisted solely of hooks (no tools, reasoning, or reply yet),
	// emit a single compact grouped divider right after its leading input bubble.
	if len(hooksByRun) == 0 {
		return rows
	}
	out := make([]timelineRow, 0, len(rows)+len(hooksByRun))
	for _, row := range rows {
		out = append(out, row)
		if row.kind == timelineRowEntry && row.entry.Kind == "input" {
			if entries := hooksByRun[row.runID]; len(entries) > 0 {
				out = append(out, timelineRow{
					kind:  timelineRowHookGroup,
					key:   "hook-grp/" + row.runID,
					runID: row.runID,
					hooks: entries,
				})
				delete(hooksByRun, row.runID)
			}
		}
	}
	for runID, entries := range hooksByRun {
		if len(entries) > 0 {
			out = append(out, timelineRow{
				kind:  timelineRowHookGroup,
				key:   "hook-grp/" + runID,
				runID: runID,
				hooks: entries,
			})
		}
	}
	return out
}

func placeTurnWarnings(rows []timelineRow, warnings map[string][]string) {
	// For an active run, anchor warnings directly on its unified live work/status bar.
	// Once settled, anchor warnings on the final visible reply header (or fall back to work header).
	for i := range rows {
		row := &rows[i]
		if row.kind != timelineRowLiveStatus && !(row.kind == timelineRowWorkHeader && row.isLive) {
			continue
		}
		if messages := warnings[row.runID]; len(messages) > 0 {
			row.warnings = messages
			delete(warnings, row.runID)
		}
	}
	for _, kind := range [...]timelineRowKind{timelineRowEntry, timelineRowWorkHeader, timelineRowInterruptedBar} {
		if len(warnings) == 0 {
			return
		}
		for i := len(rows) - 1; i >= 0; i-- {
			row := &rows[i]
			if row.kind != kind || (kind == timelineRowEntry && row.entry.Kind != "assistant") {
				continue
			}
			if messages := warnings[row.runID]; len(messages) > 0 {
				row.warnings = messages
				if kind == timelineRowEntry && !row.forceHeader {
					// Avoid forcing a duplicate agent avatar header if an earlier assistant
					// message or settled work receipt in the same turn already owns the header;
					// the reply's footer hosts the warning icon cleanly instead.
					hasTurnHeader := false
					for j := 0; j < i; j++ {
						if rows[j].runID != row.runID {
							continue
						}
						if rows[j].kind == timelineRowWorkHeader || (rows[j].kind == timelineRowEntry && rows[j].entry.Kind == "assistant" && rows[j].forceHeader) {
							hasTurnHeader = true
							break
						}
					}
					if !hasTurnHeader {
						row.forceHeader = true
					}
				}
				delete(warnings, row.runID)
			}
		}
	}
}

func (s *desktop) runWorkTiming(runID string, history []domain.Entry) (time.Time, time.Duration, bool) {
	if r, ok := s.run(runID); ok {
		start := r.StartedAt
		if start.IsZero() {
			start = r.CreatedAt
		}
		switch r.State {
		case domain.Dispatching, domain.Running, domain.Cancelling:
			return start, 0, true
		}
		if !start.IsZero() && !r.FinishedAt.IsZero() && !r.FinishedAt.Before(start) {
			return start, r.FinishedAt.Sub(start), false
		}
	}
	if m, ok := usageForRun(history, runID); ok && m.DurationMs > 0 {
		return time.Time{}, time.Duration(m.DurationMs) * time.Millisecond, false
	}
	return time.Time{}, 0, false
}

func formatWorkDuration(d time.Duration, zh bool, live bool) string {
	if d < 0 {
		d = 0
	}
	secs := int(d / time.Second)
	if !live && d > 0 && secs == 0 {
		if zh {
			return "不到 1 秒"
		}
		return "<1s"
	}
	if secs < 60 {
		if zh {
			return fmt.Sprintf("%d 秒", secs)
		}
		return fmt.Sprintf("%ds", secs)
	}
	hours := secs / 3600
	mins := (secs % 3600) / 60
	remSecs := secs % 60
	if hours > 0 {
		if zh {
			if mins > 0 {
				return fmt.Sprintf("%d 小时 %d 分", hours, mins)
			}
			return fmt.Sprintf("%d 小时", hours)
		}
		if mins > 0 {
			return fmt.Sprintf("%dh %dm", hours, mins)
		}
		return fmt.Sprintf("%dh", hours)
	}
	if zh {
		if remSecs > 0 {
			return fmt.Sprintf("%d 分 %d 秒", mins, remSecs)
		}
		return fmt.Sprintf("%d 分", mins)
	}
	if remSecs > 0 {
		return fmt.Sprintf("%dm %ds", mins, remSecs)
	}
	return fmt.Sprintf("%dm", mins)
}

func (s *desktop) workHeaderLabel(d time.Duration, live bool) string {
	zh := s.prefs.Language != "en"
	if live {
		dur := formatWorkDuration(d, zh, true)
		if zh {
			return "正在工作 " + dur
		}
		return "Working for " + dur
	}
	if d > 0 {
		dur := formatWorkDuration(d, zh, false)
		if zh {
			return "已工作 " + dur
		}
		return "Worked for " + dur
	}
	return s.tr("Work details")
}

func countReasoningInRows(rows []timelineRow) int {
	n := 0
	for _, r := range rows {
		if r.kind == timelineRowEntry && r.entry.Kind == "reasoning" {
			if len(r.tools) > 1 {
				n += len(r.tools)
			} else if strings.TrimSpace(r.entry.Text) != "" {
				n++
			}
		}
	}
	return n
}

func isRunActivelyThinking(history []domain.Entry, runID string) bool {
	if runID == "" {
		return false
	}
	for i := len(history) - 1; i >= 0; i-- {
		e := history[i]
		if e.RunID != runID {
			continue
		}
		switch e.Kind {
		case "usage", "event", "diagnostic", "plan", "changes":
			continue
		case "reasoning":
			return e.Status == "" || e.Status == "inProgress" || e.Status == "running"
		default:
			return false
		}
	}
	return false
}

// messageAppear returns the arrival opacity progress (0→1, ease-out over 180ms) of an
// incoming live message. History and already-seen messages return 1 at once; ReduceMotion
// disables the fade. Never adds vertical translate so ui.List.FollowAnimation remains the
// sole smooth vertical motion controller.
func (s *desktop) messageAppear(c *ui.Context, id string, streaming, reduceMotion bool) (float32, bool) {
	if s.msgAppear == nil || len(s.msgAppear) > 4096 {
		s.msgAppear = make(map[string]time.Time, 64)
	}
	at, ok := s.msgAppear[id]
	if !ok {
		if streaming {
			at = c.Now()
		}
		s.msgAppear[id] = at
	}
	if at.IsZero() {
		return 1, false
	}
	if reduceMotion {
		return 1, true
	}
	const dur = 180 * time.Millisecond
	el := c.Now().Sub(at)
	if el >= dur {
		return 1, true
	}
	c.AnimationFrame()
	return ui.EaseOut(clamp01(float32(el) / float32(dur))), true
}

// liveRunElapsed is THE live run duration (turn header, sidebar card, title pill all read
// it): now − StartedAt (or CreatedAt), refreshed every second.
func liveRunElapsed(c *ui.Context, run domain.Run) (time.Duration, bool) {
	start := run.StartedAt
	if start.IsZero() {
		start = run.CreatedAt
	}
	if start.IsZero() {
		return 0, false
	}
	el := c.Now().Sub(start)
	if el < 0 {
		el = 0
	}
	c.After(time.Second)
	return el, true
}

// thoughtCountChip renders the flat "思考 N 次" metadata item (no pill border, no particle orb).
func (s *desktop) thoughtCountChip(c *ui.Context, p palette, runtimeID, key string, n int) {
	_ = runtimeID
	lbl := s.tr("Thought")
	if n > 1 {
		if s.isZH() {
			lbl = fmt.Sprintf("思考 %d 次", n)
		} else {
			lbl = fmt.Sprintf("%d thoughts", n)
		}
	}
	ui.Row(c.Key(key)).Height(20).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
		ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle.Alpha(0.60)).SingleLine().Shrink(0)
		ui.Icon(c, lucide.Sparkles()).Size(11, 11).FontSize(11).TextColor(p.IconMuted).Shrink(0)
		ui.Text(c, lbl).FontSize(12).FontWeight(500).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
	})
}

// workHeaderRow shows the turn's duration and controls its intermediate steps.
func (s *desktop) workHeaderRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	hairlineCol := p.BorderSubtle
	if p.Dark {
		hairlineCol = p.Border.Alpha(0.68)
	}
	extendLine := func() {
		ui.Box(c).Grow(1).MinWidth(16).Height(1).Background(hairlineCol)
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	if row.isLive {
		var elapsed time.Duration
		if !row.startedAt.IsZero() {
			elapsed = c.Now().Sub(row.startedAt)
			if elapsed < 0 {
				elapsed = 0
			}
			c.After(time.Second)
		}
		lbl := s.workHeaderLabel(elapsed, true)
		liveThoughts := 0
		for _, item := range v.history {
			if item.RunID == row.runID && item.Kind == "reasoning" && strings.TrimSpace(item.Text) != "" {
				liveThoughts++
			}
		}
		ui.Row(c.Key(row.key)).FillWidth().MinHeight(30).Padding(2, 0, 2, 0).Gap(10).AlignItems(ui.Center).Children(func() {
			ui.Row(c).Height(26).Gap(7).AlignItems(ui.Center).Shrink(0).Children(func() {
				v1SpinningLoaderIcon(c, row.key+"/hdr-loader", 13.5, p.RunAccent, reduceMotion)
				ui.Text(c, lbl).FontSize(12).FontWeight(540).FontFeatures("tnum").
					TextColor(p.TextMuted).SingleLine()
				if liveThoughts > 0 {
					tLbl := s.tr("Thought")
					if liveThoughts > 1 {
						if s.isZH() {
							tLbl = fmt.Sprintf("思考 %d 次", liveThoughts)
						} else {
							tLbl = fmt.Sprintf("%d thoughts", liveThoughts)
						}
					}
					ui.Text(c, "· "+tLbl).FontSize(11).TextColor(p.TextSubtle).SingleLine()
				}
			})
			extendLine()
		})
		return
	}

	lbl := s.workHeaderLabel(row.duration, false)
	runState := s.runStateFor(row.runID)
	settledOrbIcon := func() {
		if runState == domain.Failed {
			ui.Icon(c, lucide.CircleAlert()).Size(12, 12).FontSize(12).TextColor(p.FailAccent).Shrink(0)
			return
		}
		if runState == domain.Interrupted {
			ui.Icon(c, lucide.CirclePause()).Size(12, 12).FontSize(12).TextColor(p.TextMuted).Shrink(0)
			return
		}
		ui.Icon(c, lucide.Clock()).Size(11, 11).FontSize(11).TextColor(p.IconMuted).Shrink(0)
	}
	if len(row.folded) == 0 {
		ui.Row(c.Key(row.key)).FillWidth().Padding(4, 0, 6, 0).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Row(c).Height(23).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				settledOrbIcon()
				ui.Text(c, lbl).FontSize(11.5).FontWeight(500).FontFeatures("tnum").
					TextColor(p.TextMuted).SingleLine()
			})
			s.turnHooks(c, p, row.key, row.hooks, false)
			s.turnWarnings(c, p, row.key, row.warnings)
			extendLine()
		})
		return
	}

	ui.Row(c.Key(row.key)).FillWidth().Padding(4, 0, 6, 0).Gap(8).AlignItems(ui.Center).Children(func() {
		open := v.expanded[row.key]
		tr := ui.ButtonBase(c.Key(row.key+"/toggle")).Expanded(open).
			Height(23).Padding(0, 8, 0, 8).Gap(5).Radius(7).
			AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition).
			OnClick(func() {
				v.toggleTimelineDetails(row.key)
			})
		pillBg := p.Surface.Alpha(0.75)
		pillBorder := p.BorderSubtle
		fg := p.TextMuted
		chevTarget := float32(0.62)
		if open {
			pillBg = p.SurfaceRaised
			pillBorder = p.Border
			fg = p.Text
			chevTarget = 0.95
		} else if tr.Hovered() {
			pillBg = p.SurfaceHover
			pillBorder = p.Border
			fg = p.Text
			chevTarget = 0.95
		}
		tr.Background(pillBg).Border(1, pillBorder)
		chevOp := tr.Animate("chev-op", chevTarget, 140*time.Millisecond)
		prog := tr.Animate("fold", boolToF32(open), 170*time.Millisecond)
		thinkCount := countReasoningInRows(row.folded)
		subCount := countSubagentsInRows(row.folded)
		tr.Children(func() {
			settledOrbIcon()
			ui.Text(c, lbl).FontSize(11.5).FontWeight(520).FontFeatures("tnum").
				TextColor(fg).SingleLine()
			if thinkCount > 0 {
				thinkLbl := s.tr("Thought")
				if thinkCount > 1 {
					if s.isZH() {
						thinkLbl = fmt.Sprintf("思考 %d 次", thinkCount)
					} else {
						thinkLbl = fmt.Sprintf("%d thoughts", thinkCount)
					}
				}
				_ = thinkLbl
				s.thoughtCountChip(c, p, t.Runtime, row.key+"/thoughts", thinkCount)
			}
			if subCount > 0 {
				subLbl := fmt.Sprintf("%d %s", subCount, s.tr("subagents"))
				if !s.isZH() && subCount == 1 {
					subLbl = "1 subagent"
				}
				ui.Row(c).Height(17).Padding(0, 5).Gap(3).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(p.AccentSurface.Alpha(0.75)).Border(1, p.Accent.Alpha(0.20)).Children(func() {
					ui.Icon(c, lucide.GitFork()).Size(9.5, 9.5).FontSize(9.5).TextColor(p.Accent).Shrink(0)
					ui.Text(c, subLbl).FontSize(10).FontWeight(560).TextColor(p.Accent).SingleLine()
				})
			}
			ui.Icon(c, lucide.ChevronRight()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.IconMuted).
				Shrink(0).Opacity(chevOp).Rotate(90 * prog)
		})
		s.turnHooks(c, p, row.key, row.hooks, false)
		s.turnWarnings(c, p, row.key, row.warnings)
		if !open {
			extendLine()
		}
	})
}

func (v *sessionView) toggleTimelineDetails(key string) {
	opening := !v.expanded[key]
	v.expanded[key] = opening
	v.list.HoldPlace()
	if v.disclosureAnims == nil {
		v.disclosureAnims = make(map[string]*disclosureAnim, 4)
	}
	if prev := v.disclosureAnims[key]; prev != nil {
		// Smoothly reverse mid-flight from current progress without restarting or jumping.
		prev.opening = opening
		prev.from = prev.progress
		prev.startedAt = time.Time{}
		return
	}
	start := float32(1)
	if opening {
		start = 0
	}
	v.disclosureAnims[key] = &disclosureAnim{
		opening:  opening,
		from:     start,
		progress: start,
	}
}

func (s *desktop) liveStatusRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	liveUsage, hasLiveUsage := usageForRun(v.history, run.ID)
	active := run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling

	if run.State == domain.NeedsReconcile && p.Nebula {
		// Spec 5.6, 04-workbench-needs-confirm: Full-width Accent2 45% card with unknown outcome badge & actions.
		ui.Column(c.Key(row.key)).FillWidth().Padding(14, 16).Radius(14).Gap(10).
			Background(p.Surface).Border(1, p.Accent2.Alpha(0.45)).Children(func() {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, lucide.CircleHelp()).FontSize(16).TextColor(p.Accent2).Shrink(0)
				ui.Text(c, s.tr("Needs reconciliation")+" · "+s.tr("Stopped when the application closed.")).
					FontSize(13).FontWeight(640).TextColor(p.Text).Grow(1).MinWidth(0)
				nebulaStatusPill(c, s.tr("Outcome unknown"), p.Accent2)
			})
			if detail := strings.TrimSpace(run.Detail); detail != "" {
				ui.Text(c, detail).FontSize(12.5).LineHeight(1.5).TextColor(p.TextMuted).Selectable()
			}
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
				nebulaGradientButton(c, p, "ack-reconcile", s.tr("I checked the worktree, resume queue."), lucide.Check(), 30, false, func() {
					s.changeRun("run.reconcile", run.ID)
				})
				nebulaSecondaryButton(c, p, "reconcile-term-"+run.ID, s.tr("Open terminal"), lucide.Terminal(), 30, false, func() {
					s.prefs.ShowChecks = true
					s.prefs.BottomTab = 1
					s.openTerminal(t.ID)
				})
				ui.Spacer(c)
				skipBtn := ui.ButtonBase(c.Key("reconcile-skip-"+run.ID)).Label(s.tr("Skip unconfirmed turn")).
					Height(28).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				if skipBtn.Hovered() {
					skipBtn.Background(p.SurfaceHover)
				}
				skipBtn.Children(func() {
					ui.Icon(c, lucide.SkipForward()).FontSize(12.5).TextColor(p.TextMuted).Shrink(0)
					ui.Text(c, s.tr("Skip unconfirmed turn")).FontSize(12).TextColor(p.TextMuted).SingleLine()
				}).OnClick(func() {
					s.changeRun("run.reconcile", run.ID)
				})
			})
		})
		return
	}

	ui.Row(c.Key(row.key)).FillWidth().Height(28).Gap(8).AlignItems(ui.Center).Padding(0, 2).Children(func() {
		_, subs := s.collectSubagentsForRun(v.history, run.ID, t.Runtime)
		zh := s.isZH()
		agentTitle := runtimeName(t.Runtime)

		if active {
			// V1 Breathing Trace top agent identity row: lightweight brand mark + agent name +
			// optional subagent panel toggle; the sole live orb, status text, timer, and [Esc] 中断
			// live in v1NowLine at the bottom of the active turn (SPEC §5.1, §5.5).
			ui.Row(c.Key(row.key + "/live-hdr")).Height(26).Gap(7).AlignItems(ui.Center).Shrink(0).Children(func() {
				ui.Box(c).Size(20, 20).Radius(6).Center().Shrink(0).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					runtimeLogo(c, t.Runtime, 12.5)
				})
				ui.Text(c, agentTitle).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()

				if len(subs) > 0 {
					ui.Box(c).Width(1).Height(13).Background(p.Border).Shrink(0)
					subBtn := ui.ButtonBase(c.Key(row.key+"/subs-toggle")).Label(s.tr("Toggle subagents panel")).
						Height(22).Padding(0, 7, 0, 5).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if s.subagentPanelOpen {
						subBtn.Background(p.Primary.Alpha(0.14))
					} else if subBtn.Hovered() {
						subBtn.Background(p.SurfaceHover)
					}
					subBtn.Children(func() {
						stackedSubagentLogos(c, p, row.key+"/subs-logos", subs, 15, 3)
						subTxt := fmt.Sprintf("%d %s", len(subs), s.tr("subagents"))
						if !zh && len(subs) == 1 {
							subTxt = "1 subagent"
						}
						ui.Text(c, subTxt).FontSize(11).FontWeight(580).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						s.subagentPanelOpen = !s.subagentPanelOpen
					})
					overlay.Tooltip(c, subBtn, s.tr("Toggle subagents panel"), overlay.TooltipProps{})
				}
			})
		} else {
			avatar := ui.Box(c).Size(22, 22).Radius(7).Center().Shrink(0).
				Background(p.SurfaceRaised).Border(1, p.Border)
			avatar.Children(func() {
				runtimeLogoTinted(c, t.Runtime, 13.5, p.Text)
			})
			ui.Icon(c, lucide.TriangleAlert()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.Warning).Shrink(0)
			ui.Text(c, agentTitle+" · "+s.state(run.State)).FontSize(12.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
		}
		s.turnHooks(c, p, row.key, row.hooks, active)
		s.turnWarnings(c, p, row.key, row.warnings)

		if active {
			hairline := p.BorderSubtle
			if p.Dark {
				hairline = p.Border.Alpha(0.68)
			}
			ui.Box(c).Grow(1).MinWidth(16).Height(1).Background(hairline)
		} else {
			ui.Spacer(c)
		}

		if hasLiveUsage && (liveUsage.TokensPerSec > 0 || liveUsage.OutputTokens > 0) {
			livePill := ui.Row(c.Key("live-speed-"+run.ID)).Height(24).Padding(0, 8).Gap(6).Radius(7).
				AlignItems(ui.Center).Shrink(0).Background(p.Surface).Border(1, p.BorderSubtle)
			animTPS := float64(livePill.Spring("live-tps", float32(liveUsage.TokensPerSec), ui.SpringOptions{
				Duration:  220 * time.Millisecond,
				Bounce:    0.04,
				Precision: 0.1,
			}))
			if animTPS < 0 {
				animTPS = 0
			}
			animOut := int64(livePill.Spring("live-out", float32(liveUsage.OutputTokens), ui.SpringOptions{
				Duration:  220 * time.Millisecond,
				Bounce:    0.04,
				Precision: 0.5,
			}) + 0.5)
			if animOut < 0 {
				animOut = 0
			}
			effTier := domain.EffectiveServiceTier(domain.ServiceTier(liveUsage.ServiceTier), domain.TierStandard)
			livePill.Children(func() {
				ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Success).Shrink(0)
				if animTPS > 0 {
					ui.Text(c, formatSpeedTPS(animTPS)).Font(defaultAppFont).FontFeatures("tnum").
						FontSize(11).FontWeight(580).TextColor(p.TextMuted).SingleLine()
				}
				if animOut > 0 {
					if animTPS > 0 {
						ui.Text(c, "·").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
					ui.Text(c, formatTokenCount(animOut)+" tok").Font(defaultAppFont).FontFeatures("tnum").
						FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
				}
				if effTier != domain.TierStandard {
					_, _, tierFg, tierIc := speedTierColors(p, effTier)
					ui.Box(c).Width(1).Height(10).Background(p.Border).Shrink(0)
					ui.Row(c).Gap(3.5).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Icon(c, tierIc).Size(10.5, 10.5).FontSize(10.5).TextColor(tierFg).Shrink(0)
						ui.Text(c, s.speedTierLabel(effTier)).FontSize(10.5).FontWeight(580).TextColor(tierFg).SingleLine()
					})
				}
			})
			if tip := s.formatUsageTooltip(liveUsage); tip != "" {
				overlay.Tooltip(c, livePill, tip, overlay.TooltipProps{})
			}
		}

		if run.State == domain.NeedsReconcile {
			lobeBtn(c, p, "ack-reconcile", s.tr("Acknowledge unknown result"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    lucide.TriangleAlert(),
			}).OnClick(func() {
				s.ask(s.tr("I inspected the worktree and want to unblock queued work."), func() {
					s.changeRun("run.reconcile", run.ID)
				})
			})
		}
	})
}

type turnWarningsState struct {
	open, pinned, dismissed bool
	closeAt                 time.Time
}

func (s *desktop) turnWarnings(c *ui.Context, p palette, key string, messages []string) {
	if len(messages) == 0 {
		return
	}
	icon := ui.ButtonBase(c.Key(key+"/warnings")).Label(s.tr("Warning")).
		Size(22, 19).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
	state := ui.Local(icon, "warnings", func() turnWarningsState { return turnWarningsState{} })
	hovered := icon.Hovered()
	if !hovered {
		state.dismissed = false
	}
	if icon.Clicked() {
		state.pinned = !state.pinned
		state.open = state.pinned
		state.dismissed = !state.pinned
	}
	if hovered && !state.dismissed {
		state.open = true
	}
	if hovered || state.open || icon.FocusVisible() {
		icon.Background(p.Warning.Alpha(0.12))
	}
	icon.Children(func() {
		icFg := p.Warning.Alpha(0.84)
		if hovered || state.open {
			icFg = p.Warning
		}
		ui.Icon(c, lucide.TriangleAlert()).FontSize(12.5).TextColor(icFg)
	})

	panel := ui.PopoverBase(c.Key(key+"/warning-popover"), icon, &state.open, func(panel ui.Element) {
		width, height := c.Size()
		panel.AttachTo(icon, ui.AnchorTopStart, ui.AnchorBottomStart).Margin(0, 0, 5, 0).
			Width(min(400, max(0, width-20))).Padding(5).Radius(12).Clip().
			Material(liquidPopoverMaterial(p, s.themeWave.active)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 12, 30, 0, liquidGlassShadow(p))
		ui.Scroll(c.Key(key + "/warning-list")).Label(s.tr("Warnings in this turn")).
			MaxHeight(min(280, max(0, height-48))).FillWidth().KeepScrollbars(true).Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				for i, message := range messages {
					if i > 0 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					}
					ui.Text(c, message).FillWidth().Padding(7, 8).
						FontSize(12).LineHeight(1.4).TextColor(p.Text).Selectable()
				}
			})
		})
	})
	panelHovered := panel.Hovered()
	switch {
	case panel.Dismissed():
		*state = turnWarningsState{dismissed: hovered}
		c.After(0)
	case !state.open || state.pinned || hovered || panelHovered:
		state.closeAt = time.Time{}
	default:
		now := c.Now()
		if state.closeAt.IsZero() {
			// Leave a short gap for the pointer to move from the icon into the panel.
			state.closeAt = now.Add(180 * time.Millisecond)
		}
		remaining := state.closeAt.Sub(now)
		if remaining <= 0 {
			state.open = false
		}
		c.After(max(0, remaining))
	}
	icon.Expanded(state.open)
}

func (s *desktop) foldedPreambleEntry(c *ui.Context, t domain.Thread, e domain.Entry) {
	body := strings.TrimSpace(e.Text)
	if body == "" {
		return
	}
	ui.Column(c.Key("folded-asst-"+e.ID)).FillWidth().MinWidth(0).Padding(4, 2).Children(func() {
		s.chatMarkdown(c, t, e.ID+"/folded-md", body, lmarkdown.MarkdownProps{
			Variant:    lmarkdown.Chat,
			FontSize:   13,
			LineHeight: 1.5,
		})
	})
}

func (s *desktop) queuedStack(c *ui.Context, p palette, t domain.Thread, v *sessionView, queued []domain.Run) {
	activeRun, hasActive := s.active(t.ID)
	canSteer := hasActive && activeRun.State == domain.Running && activeRun.Kind == "agent" && t.Runtime == "codex" && t.TaskID == ""

	sendNowTip := s.tr("Move to front of queue")
	if canSteer {
		sendNowTip = s.tr("Inject as steering message into active turn")
	} else if hasActive {
		sendNowTip = s.tr("Interrupt active turn and run next")
	}

	dashedBorder := p.BorderStrong
	if !p.Dark {
		dashedBorder = ui.RGB(0xC6, 0xCA, 0xD2)
	}
	bubbleBg := p.Surface.Alpha(0.45)
	if !p.Dark {
		bubbleBg = p.Canvas
	}

	ui.Column(c.Key("queue-stack-col-" + t.ID)).FillWidth().AlignItems(ui.End).Gap(10).Children(func() {
		if v.queueCollapsed && len(queued) > 1 {
			summary := ui.ButtonBase(c.Key("queue-collapsed-summary")).Label(s.tr("Expand")).
				MaxWidth(580).Padding(9, 14).Radius(16).Gap(8).AlignItems(ui.Center).
				Background(bubbleBg).Border(1, dashedBorder).BorderStyle(ui.BorderDashed).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			v.animateSentMessage(c, summary, queued[len(queued)-1].ID)
			if summary.Hovered() {
				summary.Background(p.SurfaceHover.Alpha(0.75))
			}
			summary.Children(func() {
				ui.Icon(c, lucide.Clock()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
				ui.Text(c, fmt.Sprintf("%d %s", len(queued), s.tr("queued messages"))).
					FontSize(12.5).FontWeight(560).TextColor(p.TextMuted).SingleLine().Shrink(0)
				if preview := strings.TrimSpace(strings.ReplaceAll(queued[0].Input, "\n", " ")); preview != "" {
					ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, preview).FontSize(12.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(300)
				}
			}).OnClick(func() { v.queueCollapsed = false })

			ui.Row(c).FillWidth().Justify(ui.End).Padding(0, 4).Children(func() {
				exp := ui.ButtonBase(c.Key("queue-expand-btn")).Label(s.tr("Expand")).
					Height(22).Padding(0, 6).Gap(4).Radius(6).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if exp.Hovered() {
					exp.Background(p.SurfaceHover)
				}
				exp.Children(func() {
					ui.Text(c, s.tr("Expand")).FontSize(12).TextColor(p.TextMuted).SingleLine()
					ui.Icon(c, lucide.ChevronDown()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
				}).OnClick(func() { v.queueCollapsed = false })
			})
			return
		}

		prevMinute := ""
		for i, item := range queued {
			r := item
			ts := ""
			if !r.CreatedAt.IsZero() {
				hhmm := r.CreatedAt.Local().Format("15:04")
				if i == 0 || hhmm != prevMinute {
					ts = hhmm
				}
				prevMinute = hhmm
			}
			s.queuedMessageItem(c, p, t, v, r, ts, sendNowTip, bubbleBg, dashedBorder)
		}

		if len(queued) > 1 {
			ui.Row(c).FillWidth().Justify(ui.End).Padding(0, 4).Children(func() {
				col := ui.ButtonBase(c.Key("queue-collapse-btn")).Label(s.tr("Collapse")).
					Height(22).Padding(0, 6).Gap(4).Radius(6).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if col.Hovered() {
					col.Background(p.SurfaceHover)
				}
				col.Children(func() {
					ui.Text(c, s.tr("Collapse")).FontSize(12).TextColor(p.TextMuted).SingleLine()
					ui.Icon(c, lucide.ChevronUp()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
				}).OnClick(func() { v.queueCollapsed = true })
			})
		}
	})
}

func (s *desktop) queuedMessageItem(
	c *ui.Context, p palette, t domain.Thread, v *sessionView,
	r domain.Run, timestamp, sendNowTip string,
	bubbleBg, dashedBorder ui.Color,
) {
	item := ui.Column(c.Key("queued-item-" + r.ID)).FillWidth().AlignItems(ui.End).Gap(4)
	v.animateSentMessage(c, item, r.ID)
	item.Children(func() {
		if v.editingQueueID == r.ID {
			ui.Column(c.Key("queued-edit-card-"+r.ID)).FillWidth().MaxWidth(580).Padding(10, 12, 8, 12).Radius(16).
				Gap(8).Background(p.SurfaceRaised).Border(1, p.Accent.Alpha(0.75)).Shadow(0, 4, 14, 0, p.Shadow).Children(func() {
				ui.TextAreaBase(c.Key("queued-edit-ta-"+r.ID), &v.editingQueueDraft).
					Label(s.tr("Edit")).FillWidth().Lines(2, 6).Padding(2, 2).
					FontSize(13.5).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
					OnTextKey(func(key ui.TextKey) bool {
						if key.Key == ui.KeyEscape {
							s.cancelEditQueued(v)
							return true
						}
						if key.Key == ui.KeyEnter && key.Mods == ui.Cmd {
							v.editingQueueDraft = key.Text()
							s.saveEditQueued(v)
							return true
						}
						return false
					})
				ui.Row(c).FillWidth().Justify(ui.End).Gap(6).AlignItems(ui.Center).Children(func() {
					lobeBtn(c, p, "queued-edit-cancel-"+r.ID, s.tr("Cancel"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
					}).OnClick(func() { s.cancelEditQueued(v) })
					lobeBtn(c, p, "queued-edit-save-"+r.ID, s.tr("Save"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Disabled: strings.TrimSpace(v.editingQueueDraft) == "" || len(v.editingQueueDraft) > app.MaxInput,
					}).OnClick(func() { s.saveEditQueued(v) })
				})
			})
			return
		}

		// Dashed rounded queued message bubble
		ui.Column(c).MaxWidth(580).Gap(8).Padding(9, 14).Radius(18).
			Background(bubbleBg).Border(1, dashedBorder).BorderStyle(ui.BorderDashed).Children(func() {
			if len(r.Skills) > 0 {
				s.messageSkillBadges(c, p, "q-"+r.ID, r.Skills)
			}
			if len(r.Attachments) > 0 {
				s.messageAttachmentGrid(c, p, "q-"+r.ID, r.Attachments)
			}
			if txt := strings.TrimSpace(r.Input); txt != "" {
				ui.Text(c, txt).FontSize(13.5).LineHeight(1.5).TextColor(p.Text.Alpha(0.88)).Selectable()
			}
		})

		// Subtle right-aligned inline action bar: [HH:MM] [↑ Send now] [✎] [×]
		ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(0, 4).Children(func() {
			if timestamp != "" {
				ui.Text(c, timestamp).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Margin(0, 4, 0, 0)
			}

			sendNow := ui.ButtonBase(c.Key("queued-send-now-"+r.ID)).Label(s.tr("Send now")).
				Height(22).Padding(0, 6).Gap(4).Radius(6).AlignItems(ui.Center).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			fg := p.TextMuted
			if sendNow.Hovered() {
				sendNow.Background(p.SurfaceHover)
				fg = p.Text
			}
			sendNow.Children(func() {
				ui.Icon(c, lucide.ArrowUp()).FontSize(12).TextColor(fg).Shrink(0)
				ui.Text(c, s.tr("Send now")).FontSize(12).FontWeight(500).TextColor(fg).SingleLine()
			}).OnClick(func() { s.promoteQueued(t, r) })
			overlay.Tooltip(c, sendNow, sendNowTip, overlay.TooltipProps{})

			editBtn := ui.ButtonBase(c.Key("queued-edit-"+r.ID)).Label(s.tr("Edit")).
				Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
			editFg := p.TextMuted
			if editBtn.Hovered() {
				editBtn.Background(p.SurfaceHover)
				editFg = p.Text
			}
			editBtn.Children(func() {
				ui.Icon(c, lucide.Pencil()).FontSize(12.5).TextColor(editFg)
			}).OnClick(func() { s.startEditQueued(v, r) })
			overlay.Tooltip(c, editBtn, s.tr("Edit"), overlay.TooltipProps{})

			delBtn := ui.ButtonBase(c.Key("queued-cancel-"+r.ID)).Label(s.tr("Remove from queue")).
				Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
			delFg := p.TextMuted
			if delBtn.Hovered() {
				delBtn.Background(p.DangerSurface)
				delFg = p.Danger
			}
			delBtn.Children(func() {
				ui.Icon(c, lucide.X()).FontSize(13).TextColor(delFg)
			}).OnClick(func() { s.cancelQueued(t, r) })
			overlay.Tooltip(c, delBtn, s.tr("Remove from queue"), overlay.TooltipProps{})
		})
	})
}

func latestUsageMetrics(history []domain.Entry) (domain.UsageMetrics, bool) {
	for i := len(history) - 1; i >= 0; i-- {
		if history[i].Kind == "usage" && strings.TrimSpace(history[i].Text) != "" {
			if m, ok := domain.ParseUsage(history[i].Text); ok {
				return m, true
			}
		}
	}
	return domain.UsageMetrics{}, false
}

func usageForRun(history []domain.Entry, runID string) (domain.UsageMetrics, bool) {
	if runID == "" {
		return domain.UsageMetrics{}, false
	}
	for i := len(history) - 1; i >= 0; i-- {
		if history[i].RunID == runID && history[i].Kind == "usage" && strings.TrimSpace(history[i].Text) != "" {
			if m, ok := domain.ParseUsage(history[i].Text); ok {
				return m, true
			}
		}
	}
	return domain.UsageMetrics{}, false
}

// usageForAssistant returns the turn's UsageMetrics only for the final assistant entry of that RunID,
// avoiding duplicate footers when a run emits multiple assistant blocks.
func usageForAssistant(history []domain.Entry, e domain.Entry) (domain.UsageMetrics, bool) {
	if e.RunID == "" {
		return domain.UsageMetrics{}, false
	}
	lastAssistantID := ""
	var latest domain.UsageMetrics
	foundUsage := false
	for _, item := range history {
		if item.RunID != e.RunID {
			continue
		}
		if item.Kind == "assistant" {
			lastAssistantID = item.ID
		}
		if item.Kind == "usage" && strings.TrimSpace(item.Text) != "" {
			if m, ok := domain.ParseUsage(item.Text); ok {
				latest = m
				foundUsage = true
			}
		}
	}
	if !foundUsage || lastAssistantID != e.ID {
		return domain.UsageMetrics{}, false
	}
	return latest, true
}

func formatTokenCount(n int64) string {
	switch {
	case n >= 1_000_000:
		return fmt.Sprintf("%.1fM", float64(n)/1_000_000)
	case n >= 1_000:
		return fmt.Sprintf("%.1fk", float64(n)/1_000)
	default:
		return fmt.Sprintf("%d", n)
	}
}

func formatSpeedTPS(tps float64) string {
	if tps >= 100 {
		return fmt.Sprintf("%.0f tok/s", tps)
	}
	return fmt.Sprintf("%.1f tok/s", tps)
}

func (s *desktop) formatUsageTooltip(m domain.UsageMetrics) string {
	parts := make([]string, 0, 6)
	if m.TokensPerSec > 0 {
		lbl := s.tr("Output speed") + " " + formatSpeedTPS(m.TokensPerSec)
		if m.Estimated {
			lbl += " (" + s.tr("Live estimate") + ")"
		}
		parts = append(parts, lbl)
	}
	if m.OutputTokens > 0 {
		parts = append(parts, s.tr("Output")+" "+formatTokenCount(m.OutputTokens)+" tok")
	}
	if m.TotalTokens > 0 {
		parts = append(parts, s.tr("Total")+" "+formatTokenCount(m.TotalTokens)+" tok")
	}
	if hitPct, ok := m.CacheHitRate(); ok {
		parts = append(parts, fmt.Sprintf("%s %.1f%% (%s %s)", s.tr("Cache hit"), hitPct, s.tr("Read"), formatTokenCount(m.CacheReadTokens)))
	}
	if m.DurationMs > 0 {
		parts = append(parts, fmt.Sprintf("%s %.1fs", s.tr("Duration"), float64(m.DurationMs)/1000.0))
	}
	if m.ServiceTier == string(domain.TierFast) {
		parts = append(parts, "Fast")
	} else if m.ServiceTier == string(domain.TierUltrafast) {
		parts = append(parts, "Ultrafast")
	}
	return strings.Join(parts, " · ")
}

func isFirstAssistantInRun(history []domain.Entry, e domain.Entry) bool {
	if e.RunID == "" {
		return true
	}
	for _, item := range history {
		if item.RunID == e.RunID && item.Kind == "assistant" && strings.TrimSpace(item.Text) != "" {
			return item.ID == e.ID
		}
	}
	return true
}

func chatLane(c *ui.Context, build func()) {
	ui.Row(c).FillWidth().MinWidth(0).Justify(ui.Center).Children(func() {
		ui.Column(c).FillWidth().MaxWidth(760).MinWidth(0).Children(build)
	})
}

func chatLanePassThrough(c *ui.Context, build func()) {
	ui.Row(c).FillWidth().MinWidth(0).Justify(ui.Center).PassThrough().Children(func() {
		ui.Column(c).FillWidth().MaxWidth(760).MinWidth(0).PassThrough().Children(build)
	})
}

type olderHistoryReveal struct {
	gen       int
	seenGen   int
	startedAt time.Time
	active    bool
	entryIDs  map[string]bool
	runIDs    map[string]bool
	staggerN  int
}

const (
	olderRowRevealDur     = 280 * time.Millisecond
	olderRowStaggerStep   = 35 * time.Millisecond
	olderRowMaxStaggerIdx = 6
)

func (v *sessionView) triggerOlderHistoryReveal(entries []domain.Entry) {
	if len(entries) == 0 {
		return
	}
	eIDs := make(map[string]bool, len(entries))
	rIDs := make(map[string]bool, 8)
	for _, e := range entries {
		if e.ID != "" {
			eIDs[e.ID] = true
		}
		if e.RunID != "" {
			rIDs[e.RunID] = true
		}
	}
	stagger := min(len(entries), olderRowMaxStaggerIdx)
	if stagger < 0 {
		stagger = 0
	}
	v.olderReveal.entryIDs = eIDs
	v.olderReveal.runIDs = rIDs
	v.olderReveal.staggerN = stagger
	v.olderReveal.gen++
}

func (s *desktop) syncOlderHistoryReveal(c *ui.Context, v *sessionView, reduceMotion bool) {
	if v == nil {
		return
	}
	r := &v.olderReveal
	if reduceMotion || s.themeWave.active {
		r.seenGen = r.gen
		r.active = false
		r.entryIDs = nil
		r.runIDs = nil
		return
	}
	now := c.Now()
	if r.seenGen != r.gen {
		r.seenGen = r.gen
		r.startedAt = now
		r.active = true
		c.AnimationFrame()
		return
	}
	if !r.active {
		return
	}
	totalDur := olderRowRevealDur + time.Duration(r.staggerN)*olderRowStaggerStep
	if now.Sub(r.startedAt) >= totalDur {
		r.active = false
		r.entryIDs = nil
		r.runIDs = nil
		return
	}
	c.AnimationFrame()
}

func (v *sessionView) rowInOlderRevealBatch(row timelineListRow) bool {
	r := &v.olderReveal
	if !r.active || row.model == nil {
		return false
	}
	m := row.model
	if m.entry.ID != "" {
		return r.entryIDs[m.entry.ID]
	}
	if len(m.tools) > 0 && m.tools[0].ID != "" {
		return r.entryIDs[m.tools[0].ID]
	}
	if len(m.folded) > 0 && m.folded[0].entry.ID != "" {
		return r.entryIDs[m.folded[0].entry.ID]
	}
	if m.runID != "" {
		return r.runIDs[m.runID]
	}
	return false
}

func (v *sessionView) olderRowRevealProgress(c *ui.Context, row timelineListRow, idx int, reduceMotion bool) (float32, bool) {
	if reduceMotion || v == nil || !v.olderReveal.active || !v.rowInOlderRevealBatch(row) {
		return 1, false
	}
	staggerIdx := min(max(idx, 0), v.olderReveal.staggerN)
	delay := time.Duration(staggerIdx) * olderRowStaggerStep
	elapsed := c.Now().Sub(v.olderReveal.startedAt) - delay
	if elapsed <= 0 {
		return 0, true
	}
	if elapsed >= olderRowRevealDur {
		return 1, true
	}
	frac := clamp01(float32(elapsed) / float32(olderRowRevealDur))
	inv := 1 - frac
	return 1 - inv*inv*inv, true
}

func (s *desktop) loadEarlierMessagesRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, reduceMotion bool) {
	fetching := v.fetching
	if fetching {
		if v.fetchingSince.IsZero() {
			v.fetchingSince = c.Now()
		}
	} else {
		v.fetchingSince = time.Time{}
	}

	label := s.tr("Load earlier messages")
	if fetching {
		label = s.tr("Loading earlier messages…")
	}

	ui.Column(c.Key("load-older-wrap")).FillWidth().AlignItems(ui.Center).Gap(10).Padding(0, 0, 6, 0).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(12).Children(func() {
			ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle.Alpha(0.75))

			pill := ui.ButtonBase(c.Key("load-older")).Label(label).
				Height(28).Padding(0, 12).Gap(6).Radius(999).
				AlignItems(ui.Center).Shrink(0).Disabled(fetching).Transition(p.Transition)

			hovered := pill.Hovered() && !fetching
			switch {
			case fetching:
				pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.40)).Cursor(ui.CursorWait)
			case hovered:
				pill.Background(p.SurfaceHover).Border(1, p.Accent.Alpha(0.42)).Cursor(ui.CursorPointer)
			default:
				pill.Background(p.SurfaceRaised).Border(1, p.Border).Cursor(ui.CursorPointer)
			}

			pill.Children(func() {
				if fetching {
					spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
					if !reduceMotion {
						spin.Rotate(spin.Loop("load-older-spin", 850*time.Millisecond, ui.Linear) * 360)
					}
					ui.Text(c, label).FontSize(12).FontWeight(560).TextColor(p.Accent).SingleLine()
					return
				}
				icCol := p.TextMuted
				txtCol := p.TextMuted
				if hovered {
					icCol = p.Accent
					txtCol = p.Text
				}
				ic := ui.Icon(c, lucide.History()).FontSize(12.5).TextColor(icCol).Shrink(0)
				if hovered && !reduceMotion {
					ic.Translate(0, -1)
				}
				ui.Text(c, label).FontSize(12).FontWeight(520).TextColor(txtCol).SingleLine()
			}).OnClick(func() { s.history(t.ID, v) })

			ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle.Alpha(0.75))
		})

		// While fetching earlier history (past a 35ms grace delay to avoid flicker on instant local loads),
		// show a compact breathing preview placeholder right beneath the pill.
		if fetching {
			const (
				grace = 35 * time.Millisecond
				fade  = 110 * time.Millisecond
			)
			elapsed := c.Now().Sub(v.fetchingSince)
			var appear float32
			if reduceMotion {
				if elapsed >= grace {
					appear = 1
				} else {
					c.After(grace - elapsed)
				}
			} else if elapsed < grace {
				c.After(grace - elapsed)
			} else if elapsed < grace+fade {
				appear = clamp01(float32(elapsed-grace) / float32(fade))
				c.AnimationFrame()
			} else {
				appear = 1
			}
			if appear > 0.01 {
				skel := ui.Column(c.Key("load-older-skel")).FillWidth().Gap(10).Padding(4, 0, 2, 0).Opacity(appear)
				var breath float32 = 0.58
				if !reduceMotion {
					ph := skel.Loop("load-older-skel-breath", 1200*time.Millisecond, ui.Linear)
					tri := ph * 2
					if tri > 1 {
						tri = 2 - tri
					}
					breath = 0.44 + 0.34*(tri*tri*(3-2*tri))
				}
				barCol := p.Border.Alpha(0.55 * breath)
				if p.Dark {
					barCol = p.BorderStrong.Alpha(0.52 * breath)
				}
				skel.Children(func() {
					ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
						ui.Box(c).Width(188).Height(32).Radius(13).Background(p.SurfaceRaised.Alpha(0.85 * breath)).Border(1, p.BorderSubtle.Alpha(0.55*appear))
					})
					ui.Column(c).FillWidth().Gap(7).Padding(0, 0, 0, 12).Children(func() {
						ui.Box(c).Width(360).MaxWidth(480).Height(11).Radius(5.5).Background(barCol)
						ui.Box(c).Width(240).MaxWidth(320).Height(11).Radius(5.5).Background(barCol)
					})
				})
			}
		}
	})
}

func (s *desktop) applyLoadedHistory(v *sessionView, result app.History) {
	v.fetching = false
	v.fetchingSince = time.Time{}
	v.paged, v.older = true, result.HasOlder
	v.merge(result.Entries, result.HasOlder)
	v.triggerOlderHistoryReveal(result.Entries)
	v.list.ScrollTo(0, ui.Start)
}

func (s *desktop) history(id string, v *sessionView) {
	if v.fetching || len(v.history) == 0 {
		return
	}
	v.fetching = true
	v.fetchingSince = time.Time{}
	before := v.history[0].Seq
	go func() {
		var result app.History
		err := s.client.Call(s.ctx, "history", "", app.HistoryParams{ThreadID: id, Before: before}, &result)
		s.post(func() {
			if err != nil {
				v.fetching = false
				v.fetchingSince = time.Time{}
				s.notice = err.Error()
				return
			}
			s.applyLoadedHistory(v, result)
		})
	}()
}

func (s *desktop) entry(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	e := row.entry
	isRunActive := false
	if r, ok := s.run(e.RunID); ok && (r.State == domain.Running || r.State == domain.Dispatching) {
		isRunActive = true
	}

	switch e.Kind {
	case "input":
		label := s.tr("You")
		if e.Title != "User" && e.Title != "" {
			label = s.tr(e.Title)
		}
		body := strings.TrimSpace(e.Text)
		ui.Column(c.Key("user-msg-"+e.ID)).FillWidth().AlignItems(ui.End).Margin(0, 0, -6, 0).Children(func() {
			// Shrink-wrapped bubble + reserved copy footer row so hovering ONLY the bubble
			// fades in the copy icon smoothly with zero vertical layout shift.
			bubbleWrap := ui.Column(c.Key("user-wrap-" + e.ID)).AlignItems(ui.End).MaxWidth(580).Gap(0)
			v.animateSentMessage(c, bubbleWrap, e.RunID)
			bubbleWrap.Children(func() {
				bubble := ui.Column(c).Gap(8).MinWidth(0).MaxWidth(580).Padding(10, 15).Radius(18, 18, 6, 18)
				if p.Spring && !p.Dark {
					bubble.Draw(func(pt *ui.Painter, r ui.Rect) {
						pt.Shadow(r, 14, 0, 3, 14, 0, ui.Hex("#24B3A2").Alpha(0.10))
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: ui.Hex("#E2FAF4"), At: 0},
								{Color: ui.Hex("#ECEFFE"), At: 0.56},
								{Color: ui.Hex("#FDECF4"), At: 1},
							},
						}, 14)
						pt.Stroke(r, ui.Hex("#24B3A2").Alpha(0.32), 14, 1)
					})
				} else if p.Nebula {
					bBorder := p.MessageBorder
					a0, a1 := float32(0.16), float32(0.10)
					bdCol := bBorder.Alpha(0.74)
					if !p.Dark {
						a0, a1 = 0.24, 0.15
						bdCol = bBorder
					}
					bubble.Draw(func(pt *ui.Painter, r ui.Rect) {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 135,
							Stops: []ui.GradientStop{
								{Color: p.PrimaryFill.Alpha(a0), At: 0},
								{Color: p.AccentFill.Alpha(a1), At: 1},
							},
						}, 18)
						pt.Stroke(r, bdCol, 18, 1)
					})
				} else {
					bubble.Background(p.MessageSurface).Border(1, p.MessageBorder)
				}
				if body == "" && len(e.Attachments) > 0 && len(e.Skills) == 0 && (e.Title == "" || e.Title == "User") {
					bubble.Padding(7).Radius(14)
				}
				bubble.Children(func() {
					if e.Title != "User" && e.Title != "" {
						display.Tag(c, label, display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
					}
					if len(e.Skills) > 0 {
						s.messageSkillBadges(c, p, e.ID, e.Skills)
					}
					if len(e.Attachments) > 0 {
						s.messageAttachmentGrid(c, p, e.ID, e.Attachments)
					}
					if body != "" {
						ui.Text(c, body).FontSize(14).LineHeight(1.5).TextColor(p.Text).Selectable()
					}
					if r, ok := s.run(e.RunID); ok && r.State == domain.Queued {
						ui.Row(c).Justify(ui.End).Gap(6).AlignItems(ui.Center).Children(func() {
							display.Tag(c, s.tr("Queued"), display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
							lobeBtn(c, p, e.ID+"/remove", s.tr("Withdraw"), btnOpts{
								Variant: action.Text,
								Size:    ltheme.Small,
								Danger:  true,
							}).OnClick(func() { s.changeRun("run.cancel", e.RunID) })
						})
					}
				})

				showCopy := body != "" && (bubbleWrap.Hovered() || bubbleWrap.FocusWithin())
				copyOpTarget := float32(0)
				if showCopy {
					copyOpTarget = 1
				}
				copyOp := bubbleWrap.Animate("copy-op", copyOpTarget, 140*time.Millisecond)
				copyRow := ui.Row(c).Height(24).Justify(ui.End).AlignItems(ui.Center).Padding(2, 4, 0, 4).Opacity(copyOp)
				if !showCopy {
					copyRow.PassThrough()
				}
				copyRow.Children(func() {
					if body != "" {
						action.CopyButton(c.Key(e.ID+"/copy-input"), body, action.CopyButtonProps{Size: ltheme.Small})
					}
				})
			})
		})

	case "reasoning":
		s.reasoningBlock(c, p, t, v, reasoningRowEntries(row), isRunActive)

	case "assistant":
		if strings.TrimSpace(e.Text) == "" {
			return
		}
		rt := t.Runtime
		switch strings.ToLower(strings.TrimSpace(e.Title)) {
		case "codex":
			rt = "codex"
		case "claude code", "claude":
			rt = "claude"
		case "agy":
			rt = "agy"
		}
		headerName := e.Title
		if headerName == "" {
			headerName = runtimeName(rt)
		}
		isStreaming := isRunActive && row.isStreaming
		liveArrived := v != nil && v.liveArrived[e.ID]
		liveAnimate := isStreaming || liveArrived
		if liveAnimate && e.RunID != "" {
			if v.streamedRuns == nil {
				v.streamedRuns = make(map[string]bool, 8)
			}
			v.streamedRuns[e.RunID] = true
		}
		// During an active run, the live work bar already represents agent identity; on settled
		// turns show the header once (avoiding repeated avatar headers across multi-paragraph turns).
		showHeader := !isRunActive && row.forceHeader

		msgReduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
		appearK, seenLive := s.messageAppear(c, e.ID, liveAnimate, msgReduceMotion)
		asstCol := ui.Column(c.Key("asst-msg-"+e.ID)).Gap(7).Padding(2, 2).MinWidth(0).FillWidth()
		if appearK < 1 {
			asstCol.Opacity(appearK)
		}
		asstCol.Children(func() {
			m, hasUsage := usageForAssistant(v.history, e)
			showUsage := !isRunActive && hasUsage && (m.TokensPerSec > 0 || m.TotalTokens > 0 || m.OutputTokens > 0)
			showHeaderCopy := showHeader && !isStreaming && !showUsage && (asstCol.Hovered() || asstCol.FocusWithin())

			if showHeader {
				ui.Row(c).FillWidth().Height(24).AlignItems(ui.Center).Gap(8).Children(func() {
					avatar := ui.Box(c).Size(22, 22).Radius(7).Center().Shrink(0).
						Background(p.SurfaceRaised).Border(1, p.Border)
					avatar.Children(func() {
						runtimeLogo(c, rt, 13.5)
					})
					ui.Text(c, headerName).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()
					s.turnWarnings(c, p, row.key, row.warnings)
					s.turnHooks(c, p, row.key, row.hooks, isStreaming)
					ui.Spacer(c)
					if !isStreaming && !showUsage {
						opTarget := float32(0)
						if showHeaderCopy {
							opTarget = 1
						}
						copyOp := asstCol.Animate("asst-hdr-copy", opTarget, 140*time.Millisecond)
						copyBox := ui.Row(c).AlignItems(ui.Center).Shrink(0).Opacity(copyOp)
						if !showHeaderCopy {
							copyBox.PassThrough()
						}
						copyBox.Children(func() {
							action.CopyButton(c.Key(e.ID+"/copy-asst-hdr"), normalizeMarkdownDirectives(e.Text), action.CopyButtonProps{Size: ltheme.Small})
						})
					}
				})
			}

			mdEl := s.chatMarkdown(c, t, e.ID+"/md", strings.TrimRight(e.Text, " \t\r\n"), lmarkdown.MarkdownProps{
				Variant:               lmarkdown.Chat,
				FullFeaturedCodeBlock: true,
				Animated:              liveAnimate && !msgReduceMotion,
				Smoothing:             lmarkdown.Silky,
				Granularity:           lmarkdown.ByWord,
			})
			if liveArrived {
				// One-shot kick: streamPacer (liveSeen) & fadeUntil now carry the entire
				// liquid reveal and 680ms ink bloom to completion and settle cleanly at 0 FPS.
				delete(v.liveArrived, e.ID)
			}
			revealed := !isStreaming && chatMarkdownRevealed(mdEl)
			if v.entryRevealing == nil {
				v.entryRevealing = make(map[string]bool, 16)
			}
			if revealed {
				delete(v.entryRevealing, e.ID)
			} else {
				v.entryRevealing[e.ID] = true
			}

			if revealed && (showUsage || (!showHeader && (len(row.warnings) > 0 || len(row.hooks) > 0))) {
				showFooterCopy := asstCol.Hovered() || asstCol.FocusWithin()
				copyTarget := float32(0)
				if showFooterCopy {
					copyTarget = 1
				}
				copyOp := asstCol.Animate("asst-foot-copy", copyTarget, 140*time.Millisecond)

				footRow := ui.Row(c.Key(e.ID+"/footer")).FillWidth().Height(22).AlignItems(ui.Center).Gap(7).Padding(2, 0, 0, 0)
				if seenLive && !msgReduceMotion {
					footRow.Transition(traceCollapseTransition(p, false))
				}
				footRow.Children(func() {
					if !showHeader {
						s.turnWarnings(c, p, row.key, row.warnings)
						s.turnHooks(c, p, row.key, row.hooks, isStreaming)
					}
					if showUsage {
						if m.TokensPerSec > 0 {
							ui.Row(c).AlignItems(ui.Center).Gap(4).Shrink(0).Children(func() {
								ui.Icon(c, lucide.Activity()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, formatSpeedTPS(m.TokensPerSec)).Font(defaultAppFont).FontFeatures("tnum").
									FontSize(11).FontWeight(560).TextColor(p.TextMuted).SingleLine()
							})
						}
						var parts []string
						if m.OutputTokens > 0 {
							parts = append(parts, s.tr("Output")+" "+formatTokenCount(m.OutputTokens))
						}
						if m.TotalTokens > 0 {
							parts = append(parts, s.tr("Total")+" "+formatTokenCount(m.TotalTokens)+" tok")
						}
						if m.DurationMs > 0 {
							parts = append(parts, fmt.Sprintf("%.1fs", float64(m.DurationMs)/1000.0))
						}
						if len(parts) > 0 {
							if m.TokensPerSec > 0 {
								ui.Text(c, "·").Font(defaultAppFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
							}
							ui.Text(c, strings.Join(parts, " · ")).Font(defaultAppFont).FontFeatures("tnum").
								FontSize(11).TextColor(p.TextSubtle).SingleLine()
						}
						if hitPct, ok := m.CacheHitRate(); ok {
							hitLbl := fmt.Sprintf("%s %.1f%%", s.tr("Hit"), hitPct)
							if !s.isZH() {
								hitLbl = fmt.Sprintf("%.1f%% cache", hitPct)
							}
							if hitPct >= 50 {
								hitBg := p.SuccessSurface.Alpha(0.78)
								hitFg := p.Success
								if p.Dark {
									hitBg = p.Success.Alpha(0.10)
									hitFg = p.Success.Alpha(0.86)
								}
								ui.Row(c).Height(18).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
									Background(hitBg).Children(func() {
									ui.Text(c, hitLbl).Font(defaultAppFont).FontFeatures("tnum").
										FontSize(10.5).FontWeight(540).TextColor(hitFg).SingleLine()
								})
							} else {
								if len(parts) > 0 || m.TokensPerSec > 0 {
									ui.Text(c, "·").Font(defaultAppFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
								}
								ui.Text(c, hitLbl).Font(defaultAppFont).FontFeatures("tnum").
									FontSize(11).FontWeight(540).TextColor(p.TextSubtle).SingleLine()
							}
						}
						if m.ServiceTier != "" {
							s.speedTierBadge(c, p, domain.ServiceTier(m.ServiceTier))
						}
					}
					ui.Spacer(c)
					copyBox := ui.Row(c).AlignItems(ui.Center).Shrink(0).Opacity(copyOp)
					if !showFooterCopy {
						copyBox.PassThrough()
					}
					copyBox.Children(func() {
						action.CopyButton(c.Key(e.ID+"/copy-asst"), normalizeMarkdownDirectives(e.Text), action.CopyButtonProps{Size: ltheme.Small})
					})
				})
			}
		})

	case "result":
		s.resultNotice(c, p, t, v, e)

	case "usage":
		if m, ok := domain.ParseUsage(e.Text); ok {
			ui.Row(c).AlignItems(ui.Center).Gap(8).Padding(0, 2).Children(func() {
				if m.TokensPerSec > 0 {
					ui.Row(c).AlignItems(ui.Center).Gap(4).Children(func() {
						ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(p.Success).Shrink(0)
						ui.Text(c, formatSpeedTPS(m.TokensPerSec)).Font(defaultAppFont).FontFeatures("tnum").
							FontSize(11).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					})
				}
				var parts []string
				if m.OutputTokens > 0 {
					parts = append(parts, s.tr("Output")+" "+formatTokenCount(m.OutputTokens))
				}
				if m.TotalTokens > 0 {
					parts = append(parts, s.tr("Total")+" "+formatTokenCount(m.TotalTokens)+" tok")
				}
				if m.DurationMs > 0 {
					parts = append(parts, fmt.Sprintf("%.1fs", float64(m.DurationMs)/1000.0))
				}
				if len(parts) > 0 {
					ui.Text(c, strings.Join(parts, " · ")).Font(defaultAppFont).FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine()
				}
				if hitPct, ok := m.CacheHitRate(); ok {
					if len(parts) > 0 {
						ui.Text(c, "·").Font(defaultAppFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					}
					hitCol := p.TextSubtle
					if hitPct >= 50 {
						hitCol = p.Success
					}
					hitLbl := fmt.Sprintf("%s %.1f%%", s.tr("Hit"), hitPct)
					if !s.isZH() {
						hitLbl = fmt.Sprintf("%.1f%% cache", hitPct)
					}
					ui.Text(c, hitLbl).Font(defaultAppFont).FontFeatures("tnum").
						FontSize(11).FontWeight(540).TextColor(hitCol).SingleLine()
				}
				if m.ServiceTier != "" {
					s.speedTierBadge(c, p, domain.ServiceTier(m.ServiceTier))
				}
			})
		} else {
			ui.Text(c, s.tr(e.Title)+"  "+e.Text).FontSize(11.5).Font(defaultAppFont).TextColor(p.TextSubtle)
		}

	case "steer":
		ui.Column(c.Key("steer-" + e.ID)).FillWidth().AlignItems(ui.End).Gap(4).Children(func() {
			ui.Column(c).MaxWidth(580).Padding(9, 14).Radius(18).
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
				ui.Text(c, strings.TrimSpace(e.Text)).FontSize(13.5).LineHeight(1.5).TextColor(p.Text).Selectable()
			})
			ui.Row(c).AlignItems(ui.Center).Gap(6).Padding(0, 4).Children(func() {
				ui.Icon(c, lucide.CornerDownRight()).FontSize(12).TextColor(p.Accent).Shrink(0)
				ui.Text(c, s.tr("Steering message")).FontSize(11.5).FontWeight(540).TextColor(p.Accent).SingleLine()
				if e.Status != "" {
					stCol := p.TextSubtle
					switch e.Status {
					case "acknowledged":
						stCol = p.Success
					case "dispatching":
						stCol = p.Accent
					case "declined", "not_delivered", "unknown":
						stCol = p.Warning
					}
					ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle)
					ui.Text(c, s.tr(e.Status)).FontSize(11.5).TextColor(stCol).SingleLine()
				}
			})
		})

	case "handoff":
		fromRT, toRT, ok := strings.Cut(strings.TrimSpace(e.Title), "->")
		if !ok {
			fromRT, toRT = "", strings.TrimSpace(e.Title)
		}
		note := s.tr("Switched agent · session context carried over")
		if e.Status == "pending" {
			note = s.tr("Switched agent · next message carries session context")
		}
		s.centeredEventDivider(c, p, "handoff-"+e.ID, func() {
			if fromRT != "" {
				runtimeLogo(c, fromRT, 12)
				ui.Text(c, runtimeName(fromRT)).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Shrink(0)
				ui.Icon(c, lucide.ArrowRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
			}
			if toRT != "" {
				runtimeLogo(c, toRT, 12)
				ui.Text(c, runtimeName(toRT)).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
			}
			dividerDot(c, p)
			ui.Text(c, note).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
		})

	case "task":
		s.taskTimelineCard(c, p, t, e)

	case "plan":
		s.planCard(c, p, t, v, e, isRunActive)

	case "event", "diagnostic":
		s.runtimeEventEntry(c, p, v, e, isRunActive)

	default:
		s.toolItem(c, p, v, e)
	}
}

func resultDisplayWidth(s string) int {
	cols := 0
	for _, r := range s {
		if r > 0x7f {
			cols += 2
		} else {
			cols++
		}
	}
	return cols
}

func (s *desktop) resultNotice(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry) {
	state := domain.State(e.Status)
	title := s.state(state)
	detail := strings.TrimSpace(s.tr(strings.TrimSpace(e.Text)))
	detail = strings.TrimRight(detail, "。.")

	iconSVG := lucide.Info()
	accent := p.TextMuted
	switch state {
	case domain.Failed:
		iconSVG = lucide.CircleAlert()
		accent = p.Danger
	case domain.Interrupted, domain.NeedsReconcile:
		iconSVG = lucide.CircleStop()
		accent = p.Warning
	case domain.Cancelled:
		iconSVG = lucide.CircleSlash()
		accent = p.TextMuted
	case domain.Completed:
		iconSVG = lucide.CircleCheck()
		accent = p.Success
	}

	titleCol := p.Text
	if state == domain.Failed {
		titleCol = p.Danger
	}

	if state == domain.Failed && detail != "" {
		// Flat borderless red left-rail failure trace (no card box): error detail + Retry + Copy diagnostics.
		ui.Column(c.Key("failed-card-"+e.ID)).FillWidth().Margin(4, 0, 6, 4).Padding(2, 0, 4, 14).Gap(6).
			BorderWidth(0, 0, 0, 2).BorderColor(p.FailAccent.Alpha(0.80)).Children(func() {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
					ui.Icon(c, lucide.CircleAlert()).Size(14, 14).FontSize(14).TextColor(p.FailAccent).Shrink(0)
				})
				ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, orbAgentDisplayName(t.Runtime)+" · "+orbPhaseStatusText(phaseError, s.isZH())).
						FontSize(12.5).FontWeight(620).TextColor(p.FailAccent).SingleLine()
					ui.Text(c, s.tr("Runtime error")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
				})
				if r, ok := s.run(e.RunID); ok && strings.TrimSpace(r.Input) != "" {
					retryInput := r.Input
					retryBtn := ui.ButtonBase(c.Key("failed-retry-"+e.ID)).Label(s.tr("Retry")).
						Height(22).Padding(0, 7).Gap(5).Radius(5).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Disabled(!s.connected).Transition(p.Transition)
					if retryBtn.Hovered() {
						retryBtn.Background(p.SurfaceHover)
					}
					retryBtn.Children(func() {
						ui.Icon(c, lucide.RotateCw()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.Text).Shrink(0)
						ui.Text(c, s.tr("Retry")).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine()
					}).OnClick(func() {
						v.draft = retryInput
						s.send(t.ID)
					})
				}
				diagPayload := fmt.Sprintf("runtime=%s run=%s\n%s", t.Runtime, e.RunID, detail)
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Text(c, s.tr("Copy diagnostics")).FontSize(11).TextColor(p.TextMuted).SingleLine()
					action.CopyButton(c.Key("failed-copy-"+e.ID), diagPayload, action.CopyButtonProps{Size: ltheme.Small})
				})
			})
			ui.Scroll(c.Key("failed-scroll-"+e.ID)).MaxHeight(130).FillWidth().Padding(2, 0).Children(func() {
				ui.Text(c, detail).Font(defaultAppFont).FontSize(11.5).LineHeight(1.5).TextColor(p.FailAccent).Selectable()
			})
		})
		return
	}

	if state == domain.Interrupted && p.Nebula {
		// Flat borderless interrupted trace row (no pill card).
		ui.Row(c.Key("interrupted-card-"+e.ID)).FillWidth().Height(30).Padding(0, 4).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
				ui.Icon(c, lucide.CirclePause()).Size(14, 14).FontSize(14).TextColor(p.TextMuted).Shrink(0)
			})
			ui.Text(c, orbAgentDisplayName(t.Runtime)+" · "+orbPhaseStatusText(phaseInterrupted, s.isZH())).
				FontSize(12.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
			if detail != "" && detail != title {
				ui.Text(c, "· "+detail).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(320)
			}
		})
		return
	}

	isMultiLine := strings.Contains(detail, "\n") || resultDisplayWidth(detail) > 76
	if !isMultiLine {
		s.centeredEventDivider(c, p, "result-"+e.ID, func() {
			ui.Icon(c, iconSVG).FontSize(12).TextColor(accent).Shrink(0)
			ui.Text(c, title).FontSize(11.5).FontWeight(580).TextColor(titleCol).SingleLine().Shrink(0)
			if detail != "" && detail != title {
				dividerDot(c, p)
				ui.Text(c, detail).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
			}
		})
		return
	}

	s.expandableCenteredEventDivider(c, p, v, "result:"+e.ID, iconSVG, accent, false, title, titleCol, detail)
}

func (s *desktop) run(id string) (domain.Run, bool) {
	for _, r := range s.snapshot.Runs {
		if r.ID == id {
			return r, true
		}
	}
	return domain.Run{}, false
}

func (s *desktop) active(id string) (domain.Run, bool) {
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != id {
			continue
		}
		switch r.State {
		case domain.Dispatching, domain.Running, domain.Cancelling, domain.NeedsReconcile:
			return r, true
		}
	}
	return domain.Run{}, false
}

type messageLaunch struct {
	runID      string
	acceptedAt time.Time
	startedAt  time.Time
	lift       float32
}

const messageFadeDuration = 120 * time.Millisecond
const messageLaunchDuration = 270 * time.Millisecond

var messageLaunchEase = ui.CubicBezier(0.22, 1.42, 0.36, 1)

func (v *sessionView) markMessageSent(runID string) {
	v.sentMessage = messageLaunch{runID: runID, acceptedAt: time.Now()}
	if len(v.history) == 0 {
		v.historySeeded = true
	}
}

func (v *sessionView) sentMessageIsLatest(queued []domain.Run) bool {
	runID := v.sentMessage.runID
	if runID == "" {
		return false
	}
	if len(queued) > 0 {
		return queued[len(queued)-1].ID == runID
	}
	for _, entry := range slices.Backward(v.history) {
		if entry.Kind == "input" {
			return entry.RunID == runID
		}
	}
	return false
}

func (v *sessionView) animateSentMessage(c *ui.Context, bubble ui.Element, runID string) {
	launch := &v.sentMessage
	if runID != launch.runID || launch.acceptedAt.IsZero() {
		return
	}
	if launch.startedAt.IsZero() {
		// A send can arrive while its session or queue is hidden.
		if time.Since(launch.acceptedAt) > time.Second {
			launch.acceptedAt = time.Time{}
			return
		}
		launch.startedAt = c.Now()
	}
	elapsed := c.Now().Sub(launch.startedAt)
	duration := messageLaunchDuration
	reduce := c.Preferences().ReduceMotion
	if reduce {
		duration = messageFadeDuration
	}
	if elapsed >= duration {
		launch.acceptedAt = time.Time{}
		launch.startedAt = time.Time{}
		return
	}

	fade := min(1, float32(elapsed)/float32(messageFadeDuration))
	bubble.Opacity(0.24 + 0.76*ui.EaseOut(fade))
	if !reduce {
		travel := messageLaunchEase(float32(elapsed) / float32(duration))
		scale := 0.96 + 0.04*travel
		bubble.Translate(0, (48+launch.lift)*(1-travel)).Scale(scale, scale)
	}
	c.After(min(16*time.Millisecond, duration-elapsed))
}

func (s *desktop) composer(c *ui.Context, p palette, t domain.Thread, state domain.State, v *sessionView, scrolling bool) {
	fallbackModel := s.runtimeSettings.ConfigFor(t.Runtime).Model
	if t.TaskID != "" {
		// Task & Reviewer sessions do not accept manual chat prompts,
		// but surface a compact read-only footer bar with either the read-only
		// locked model picker (R-34) or a static Reviewer model pill (R-35).
		ui.Column(c).Padding(4, 22, 16, 22).Shrink(0).PassThrough().Children(func() {
			chatLanePassThrough(c, func() {
				barBg := p.PanelOpaque
				barBd := p.Border
				ui.Row(c.Key("task-readonly-bar-"+t.ID)).FillWidth().Height(42).Padding(0, 12).Gap(8).
					Radius(12).AlignItems(ui.Center).Background(barBg).Border(1, barBd).Children(func() {
					if t.Role == "reviewer" {
						ui.Text(c, s.tr("Reviewer")+" · "+s.tr("Read-only")).FontSize(11.5).FontWeight(560).
							TextColor(p.TextMuted).SingleLine()
					} else {
						ui.Text(c, fmt.Sprintf(s.tr("Task session locked to %s · Read-only"), runtimeName(t.Runtime))).
							FontSize(11.5).FontWeight(560).TextColor(p.Warning).SingleLine().Ellipsis("…").MinWidth(0)
					}
					ui.Spacer(c)
					if t.Role == "reviewer" {
						shown := displayModelName(s, t.Runtime, t.Model, fallbackModel)
						ui.Row(c).Height(26).Padding(0, 9, 0, 5).Gap(6).Radius(13).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.Border).Shrink(0).Children(func() {
							agentTileBadge(c, t.Runtime, p.Dark, 16, false)
							ui.Text(c, shown).FontSize(11.5).FontWeight(540).
								TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(164)
						})
					} else {
						s.composerModelPopover(c, p, composerPickerOpts{
							Key:            "composer-model-" + t.ID,
							AllowSwitchRT:  false,
							ReadOnly:       true,
							Disabled:       false,
							RuntimeID:      t.Runtime,
							Model:          t.Model,
							FallbackModel:  fallbackModel,
							Effort:         s.effectiveThreadEffort(t),
							ModelEfforts:   t.ModelEfforts,
							SpeedTier:      s.effectiveThreadSpeed(t),
							Orchestrator:   t.Orchestrator,
							PermissionMode: s.effectiveThreadMode(t),
							QuickOpen:      &s.effortPopOpen,
							FullOpen:       &s.modelPopOpen,
						})
					}
				})
			})
		})
		return
	}
	activeRun, running := s.active(t.ID)
	canSteer := running && activeRun.State == domain.Running && activeRun.Kind == "agent" && t.Runtime == "codex"
	placeholder := s.tr("Ask anything…")
	if canSteer {
		placeholder = s.tr("Type a message to queue or steer…")
	} else if running {
		placeholder = s.tr("Type a message to queue…")
	}
	now := c.Now()
	if running {
		// Low-cost 1Hz timer ONLY while running (zero GPU redraws when idle!).
		c.After(time.Second)
	}
	sessionStats := s.computeSessionStats(t, v, activeRun, running, now)

	if s.speedPopOpen {
		s.effortPopOpen = false
		s.modelPopOpen = true
		s.speedPopOpen = false
	}

	ui.Column(c).Padding(4, 22, 18, 22).Shrink(0).PassThrough().Children(func() {
		chatLanePassThrough(c, func() {
			cardRad := floatingDockRadius(p)
			card := ui.Column(c.Key("composer-card-" + t.ID)).FillWidth().Radius(cardRad).Transition(p.Transition)
			dragOver := s.handleComposerDrop(card, &v.attachments)
			focused := card.FocusWithin()
			cardTint := floatingDockGlassTint(p, focused)
			_ = scrolling
			card.Material(liquidDockMaterial(p, cardTint, frostedOpaqueFallback(cardTint), 0.46, s.themeWave.active))
			paintComposerChrome(card, p, focused, dragOver, cardRad, true)

			var sessSlashTarget slashMenuTarget
			sessSlashTarget = slashMenuTarget{
				keyPrefix: "sess-" + t.ID,
				isNew:     false,
				threadID:  t.ID,
				runtimeID: t.Runtime,
				worktree:  t.Worktree,
				draft:     &v.draft,
				skills:    &v.skills,
				menu:      &v.slashMenu,
				onDraft:   func() { s.changeDraft(t.ID) },
				onSend: func() {
					if !s.tryExecuteHostSlashCommand(sessSlashTarget) {
						s.send(t.ID)
					}
				},
			}

			card.Children(func() {
				// Paint text and controls cleanly over the frosted glass composer surface.
				ui.Column(c).FillWidth().Radius(cardRad).Clip().Children(func() {
					ui.Column(c).FillWidth().Gap(8).Padding(13, 15, 11, 15).Children(func() {
						if dragOver && p.Nebula {
							ui.Row(c).FillWidth().Padding(6, 10).Gap(7).Radius(8).AlignItems(ui.Center).
								Background(p.Accent.Alpha(0.11)).Border(1, p.Accent.Alpha(0.45)).Children(func() {
								ui.Icon(c, lucide.Upload()).FontSize(13).TextColor(p.Accent).Shrink(0)
								ui.Text(c, s.tr("Drop to attach files (paste or drag supported)")).FontSize(11.5).FontWeight(560).TextColor(p.Accent).SingleLine()
							})
						}
						s.composerSkillsStrip(c, p, "sess-"+t.ID, &v.skills)
						s.composerAttachmentsStrip(c, p, "sess-"+t.ID, &v.attachments)
						in := ui.TextAreaBase(c.Key("compose-"+t.ID), &v.draft).
							Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 0).
							FontSize(14).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
							OnChange(func() { s.changeDraft(t.ID) }).
							OnPaste(func(pasted string) bool {
								return s.handleComposerPaste(c, &v.attachments, pasted)
							}).
							OnTextKey(func(key ui.TextKey) bool {
								if s.handleComposerSlashKey(key, sessSlashTarget) {
									return true
								}
								if key.Key != ui.KeyEnter || !s.connected || v.sending {
									return false
								}
								if key.Mods == ui.Alt && canSteer {
									text := strings.TrimSpace(key.Text())
									if text == "" || len(text) > app.MaxInput {
										return true
									}
									v.draft, v.editingDraft = text, true
									s.steer(t.ID, activeRun.ID)
									return true
								}
								if key.Mods != 0 && key.Mods != ui.Cmd {
									return false
								}
								text := strings.TrimSpace(key.Text())
								if (text == "" && len(v.attachments) == 0 && len(v.skills) == 0) || len(text) > app.MaxInput {
									return true
								}
								v.draft, v.editingDraft = text, true
								if s.tryExecuteHostSlashCommand(sessSlashTarget) {
									return true
								}
								s.send(t.ID)
								return true
							})
						if v.slashMenu.refocusInput {
							v.slashMenu.refocusInput = false
							in.Focus()
						}

						// Toolbar order (R-38 + Q-03): [Attachment] [Speed] [Permission] [Commands] — Spacer — [Context] [Model Capsule] [Send]
						ui.Row(c).FillWidth().Gap(4).AlignItems(ui.Center).Children(func() {
							s.composerAttachmentButton(c, p, "composer-attach-"+t.ID, 26, &v.attachments)
							s.composerSpeedToolbarBtn(c, p, "composer-speed-"+t.ID, t.Runtime, t.Model, s.effectiveThreadSpeed(t), &s.composerSpeedMenuOpen, !s.connected || running || t.TaskID != "" || t.Role == "reviewer", func(next domain.ServiceTier) {
								tier := next
								s.updateThreadConfig(t.ID, nil, nil, nil, nil, &tier)
							})
							s.composerPermToolbarBtn(c, p, "composer-perm-"+t.ID, s.effectiveThreadMode(t), &s.composerPermMenuOpen, !s.connected || t.TaskID != "" || t.Role == "reviewer", func(next domain.PermissionMode) {
								s.setThreadMode(t.ID, next)
							})
							if !p.Nebula { // v10 design toolbar: attach · speed · permission only
								s.composerCommandToolbarButtons(c, p, sessSlashTarget, 26)
							}

							ui.Spacer(c)

							// Crisp circular Context Window Gauge pill (click for detailed occupancy popover)
							s.composerContextPill(c, p, t, sessionStats)

							// Model picker capsule (v10/v11-light) or static Reviewer tag (R-35).
							if t.Role != "reviewer" {
								pickerDisabled := !s.connected || running
								disabledReason := ""
								if !s.connected {
									disabledReason = s.tr("Backend disconnected · Reconnect to switch agent / model")
								} else if running {
									disabledReason = s.tr("Running · Finish current turn to switch agent / model / level")
								}
								s.composerModelPopover(c, p, composerPickerOpts{
									Key:            "composer-model-" + t.ID,
									AllowSwitchRT:  t.TaskID == "",
									ReadOnly:       t.TaskID != "",
									Disabled:       pickerDisabled,
									DisabledReason: disabledReason,
									RuntimeID:      t.Runtime,
									Model:          t.Model,
									FallbackModel:  fallbackModel,
									Effort:         s.effectiveThreadEffort(t),
									ModelEfforts:   t.ModelEfforts,
									SpeedTier:      s.effectiveThreadSpeed(t),
									Orchestrator:   t.Orchestrator,
									PermissionMode: s.effectiveThreadMode(t),
									QuickOpen:      &s.effortPopOpen,
									FullOpen:       &s.modelPopOpen,
									OnSelectModel: func(chosenRT string, chosen string) {
										targetRT := t.Runtime
										var rtPtr *string
										var tierPtr *domain.ServiceTier
										m := chosen
										if chosenRT != "" && chosenRT != t.Runtime {
											rt := chosenRT
											rtPtr = &rt
											targetRT = rt
											if !domain.RuntimeSupportsSpeed(rt) && t.ServiceTier != domain.TierDefault {
												defTier := domain.TierDefault
												tierPtr = &defTier
											}
										}
										// Section 4.2 (R-30/R-31/R-32): resolve target effort for both cross-agent and same-agent switches.
										curEff := s.resolvedEffort(t.Runtime, s.effectiveModelID(t.Runtime, t.Model, fallbackModel), s.effectiveThreadEffort(t))
										nextEff := s.resolveEffortOnModelSelect(t.ModelEfforts, targetRT, m, curEff)
										effPtr := &nextEff
										s.updateThreadConfig(t.ID, rtPtr, &m, effPtr, nil, tierPtr)
									},
									OnSelectEffort: func(next domain.EffortLevel) {
										lvl := next
										s.updateThreadConfig(t.ID, nil, nil, &lvl, nil, nil)
									},
									OnSelectSpeed: func(next domain.ServiceTier) {
										tier := next
										s.updateThreadConfig(t.ID, nil, nil, nil, nil, &tier)
									},
									OnSelectOrchestrator: func(next *domain.OrchestratorConfig) {
										s.setThreadOrchestrator(t.ID, next)
									},
									OnSelectMode: func(next domain.PermissionMode) {
										s.setThreadMode(t.ID, next)
									},
								})
							} else {
								shown := displayModelName(s, t.Runtime, t.Model, fallbackModel)
								ui.Row(c).Height(26).Padding(0, 9, 0, 5).Gap(6).Radius(13).AlignItems(ui.Center).
									Background(p.Surface).Border(1, p.Border).Shrink(0).Children(func() {
									agentTileBadge(c, t.Runtime, p.Dark, 16, false)
									ui.Text(c, shown).FontSize(11.5).FontWeight(540).
										TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(164)
								})
							}

							hasTextDraft := strings.TrimSpace(v.draft) != ""
							hasDraft := hasTextDraft || len(v.attachments) > 0 || len(v.skills) > 0
							validDraft := hasDraft && len(v.draft) <= app.MaxInput
							validSteer := hasTextDraft && len(v.draft) <= app.MaxInput
							canStop := running && activeRun.State != domain.NeedsReconcile
							stopping := activeRun.State == domain.Cancelling

							// Composer bottom-right action cluster:
							// - Running + empty draft: the primary circular slot IS the crisp Stop button!
							// - Running + draft typed: compact Steer (Codex) + compact Stop + primary Queue/Send button!
							// - Idle: primary circular Send button.
							if canStop && !hasDraft {
								stopRad := float32(8)
								if p.Nebula {
									stopRad = 15
								}
								stopBtn := ui.ButtonBase(c.Key("stop-run-primary")).Label(s.tr("Stop generation")).Disabled(stopping).
									Size(30, 30).Radius(stopRad).Center().Shrink(0).Transition(p.Transition)
								if stopping {
									stopBtn.Background(p.Danger.Alpha(0.35)).Cursor(ui.CursorNotAllowed)
								} else if p.Nebula {
									bg := p.Danger.Alpha(0.16)
									bd := p.Danger.Alpha(0.42)
									if stopBtn.Pressed() {
										bg = p.Danger.Alpha(0.28)
									} else if stopBtn.Hovered() {
										bg = p.Danger.Alpha(0.24)
										bd = p.Danger.Alpha(0.60)
									}
									stopBtn.Background(bg).Border(1, bd).Cursor(ui.CursorPointer)
								} else {
									bg := p.Danger
									if stopBtn.Pressed() {
										bg = p.Danger.Mix(ui.RGB(0, 0, 0), 0.16)
									} else if stopBtn.Hovered() {
										bg = p.Danger.Mix(ui.RGB(0, 0, 0), 0.08)
									}
									stopBtn.Background(bg).TextColor(ui.RGB(255, 255, 255)).Cursor(ui.CursorPointer)
								}
								stopBtn.Children(func() {
									sqCol := ui.RGB(255, 255, 255)
									if p.Nebula {
										sqCol = p.Danger
									}
									if stopping {
										spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(14).TextColor(sqCol)
										spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
									} else {
										ui.Box(c).Size(9, 9).Radius(2).Background(sqCol)
									}
								}).OnClick(func() { s.changeRun("run.cancel", activeRun.ID) })
								overlay.Tooltip(c, stopBtn, s.tr("Stop generation (Esc)"), overlay.TooltipProps{})
							} else {
								if canStop {
									if canSteer {
										steerDisabled := !s.connected || v.sending || !validSteer
										steerBtn := ui.ButtonBase(c.Key("steer-run")).Label(s.tr("Steer now")).
											Disabled(steerDisabled).
											Height(28).Padding(0, 9).Gap(4).Radius(8).AlignItems(ui.Center).Shrink(0).
											Background(p.SurfaceHover).Border(1, p.Border).
											Cursor(ui.CursorPointer).Transition(p.Transition)
										if steerBtn.Hovered() && !steerDisabled {
											steerBtn.Background(p.AccentSurface).BorderColor(p.Accent.Alpha(0.42))
										}
										steerBtn.Children(func() {
											ui.Icon(c, lucide.CornerDownRight()).FontSize(12).TextColor(p.Accent).Shrink(0)
											ui.Text(c, s.tr("Steer short")).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine()
										}).OnClick(func() { s.steer(t.ID, activeRun.ID) })
										overlay.Tooltip(c, steerBtn, s.tr("Inject as steering message into active turn"), overlay.TooltipProps{Hotkey: "alt+enter"})
									}

									stopBtn := ui.ButtonBase(c.Key("stop-run-compact")).Label(s.tr("Stop generation")).Disabled(stopping).
										Size(30, 30).Radius(8).Center().Shrink(0).Transition(p.Transition)
									if stopping {
										stopBtn.Background(p.DangerSurface.Alpha(0.5)).Border(1, p.Danger.Alpha(0.2)).Cursor(ui.CursorNotAllowed)
									} else {
										bg := p.DangerSurface
										bd := p.Danger.Alpha(0.32)
										if stopBtn.Pressed() {
											bg = p.Danger.Alpha(0.24)
											bd = p.Danger.Alpha(0.55)
										} else if stopBtn.Hovered() {
											bg = p.Danger.Alpha(0.18)
											bd = p.Danger.Alpha(0.48)
										}
										stopBtn.Background(bg).Border(1, bd).Cursor(ui.CursorPointer)
									}
									stopBtn.Children(func() {
										if stopping {
											spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(13.5).TextColor(p.Danger)
											spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
										} else {
											ui.Box(c).Size(9, 9).Radius(2).Background(p.Danger)
										}
									}).OnClick(func() { s.changeRun("run.cancel", activeRun.ID) })
									overlay.Tooltip(c, stopBtn, s.tr("Stop generation"), overlay.TooltipProps{})
								}

								label := s.tr("Send")
								if running || state == domain.Dispatching || state == domain.Running || state == domain.Cancelling || state == domain.NeedsReconcile {
									label = s.tr("Queue message")
								}
								disabled := !s.connected || !validDraft || v.sending

								sendRad := float32(8)
								if p.Nebula {
									sendRad = 15
								}
								sendBtn := ui.ButtonBase(c.Key("send-message")).Label(label).Disabled(disabled).
									Size(30, 30).Radius(sendRad).Center().Shrink(0).Transition(p.Transition)
								styleComposerSendButton(sendBtn, p, disabled, sendRad)
								sendBtn.Children(func() {
									if v.sending {
										spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(15)
										spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
									} else {
										ui.Icon(c, lucide.ArrowUp()).FontSize(15)
									}
								}).OnClick(func() {
									if !s.tryExecuteHostSlashCommand(sessSlashTarget) {
										s.send(t.ID)
									}
								})
								sendTip := label
								if !s.connected {
									sendTip = s.tr("Backend disconnected · Reconnecting…")
								}
								overlay.Tooltip(c, sendBtn, sendTip, overlay.TooltipProps{Hotkey: "enter"})
							}
						})
					})
				})
			})
			if winW, _ := c.Size(); winW < 840 && sessionStats.HasData {
				ui.Row(c).FillWidth().Padding(4, 2, 0, 2).Justify(ui.End).AlignItems(ui.Center).Children(func() {
					s.sessionTelemetryPill(c, p, t, sessionStats, activeRun, running, false)
				})
			}
			s.composerSlashMenu(c, p, card, sessSlashTarget)
		})
	})
}

func paintComposerChrome(card ui.Element, p palette, focused, dragOver bool, rad float32, hasInnerFill bool) {
	activeFocus := focused && !dragOver
	focusT := card.AnimateTo("composer-focus-glow", boolToF32(activeFocus), ui.Animation{
		Duration:  200 * time.Millisecond,
		NonMotion: true,
	})
	// One-shot marquee sweep on focus activation; resets immediately on blur so the next
	// focus always replays a crisp single lap, then stays settled at steady glow (0 idle fps).
	sweepDur := composerMarqueeSweepDuration
	if !activeFocus {
		sweepDur = time.Millisecond
	}
	sweepT := card.AnimateTo("composer-focus-sweep", boolToF32(activeFocus), ui.Animation{
		Duration: sweepDur,
		Ease:     ui.Linear,
	})

	if !p.Nebula {
		borderCol := p.Border
		shadowCol := ui.RGBA(9, 9, 11, 0.04)
		if p.Dark {
			borderCol = p.BorderStrong.Alpha(0.85)
			shadowCol = ui.RGBA(0, 0, 0, 0.30)
		}
		if dragOver {
			borderCol = p.Accent
			shadowCol = p.Accent.Alpha(0.16)
		} else if focusT > 0.5 {
			borderCol = ui.Transparent
		}
		if !hasInnerFill {
			card.Background(p.SurfaceRaised)
		}
		card.Border(1, borderCol).Shadow(0, 2, 10, 0, shadowCol)
		if focusT > 0.005 {
			card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
				paintComposerFocusGlow(pt, r, rad, p, activeFocus, focusT, sweepT)
			})
		}
		return
	}

	if p.Spring {
		idleBg := ui.RGBA(255, 255, 255, 0.94)
		focusBg := ui.Hex("#FFFFFF")
		idleBd := ui.RGBA(182, 141, 71, 0.30)
		if p.Dark {
			idleBg = ui.RGBA(24, 30, 50, 0.88)
			focusBg = ui.RGBA(28, 35, 58, 0.96)
			idleBd = ui.RGBA(255, 255, 255, 0.10)
		}
		if !hasInnerFill {
			if focused {
				card.Background(focusBg)
			} else {
				card.Background(idleBg)
			}
		}
		if dragOver {
			card.Background(p.AccentFill.Alpha(0.08)).Border(1.5, p.AccentFill.Alpha(0.60)).Shadow(0, 0, 20, 0, p.AccentFill.Alpha(0.20))
			return
		}
		if focused {
			haloA := float32(0.14)
			if p.Dark {
				haloA = 0.09
			}
			card.Border(1, ui.Transparent).Shadow(0, 8, 26, 0, p.AccentFill.Alpha(haloA))
		} else {
			card.Border(1, idleBd.Alpha(1-focusT*0.75)).Shadow(0, 10, 28, 0, p.Shadow.Alpha(0.45))
		}
		card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			// Cross-fade idle mint-to-gold top hairline out as the focused glow fades in.
			idleVis := 1 - focusT
			if idleVis > 0.01 && r.W > 64 {
				topA1, topA2 := float32(0.42)*idleVis, float32(0.55)*idleVis
				if p.Dark {
					topA1, topA2 = 0.24*idleVis, 0.28*idleVis
				}
				pt.FillGradient(ui.Rect{X: r.X + 28, Y: r.Y, W: r.W - 56, H: 1.5}, ui.LinearGradient{
					Angle: 90,
					Stops: []ui.GradientStop{
						{Color: ui.Hex("#248F83").Alpha(0), At: 0},
						{Color: ui.Hex("#248F83").Alpha(topA1), At: 0.35},
						{Color: ui.Hex("#CBB27D").Alpha(topA2), At: 0.65},
						{Color: ui.Hex("#CBB27D").Alpha(0), At: 1},
					},
				}, 0.75)
			}
			if focusT > 0.005 {
				paintComposerFocusGlow(pt, r, rad, p, activeFocus, focusT, sweepT)
			}
		})
		return
	}

	// Nebula Glass composer chrome (Section 3.1 + v10/v11-light .v4 .cmp / .cmp.focus).
	idleBg := ui.RGBA(242, 241, 248, 0.95)
	focusBg := ui.Hex("#F1F0F8")
	idleBd := ui.RGBA(34, 26, 82, 0.09)
	if p.Dark {
		idleBg = ui.RGBA(22, 17, 50, 0.80)
		focusBg = ui.RGBA(24, 18, 56, 0.95)
		idleBd = ui.RGBA(255, 255, 255, 0.11)
	}
	if !hasInnerFill {
		if focused {
			card.Background(focusBg)
		} else {
			card.Background(idleBg)
		}
	}
	if dragOver {
		card.Background(p.Accent.Alpha(0.07)).Border(1.5, p.Accent.Alpha(0.65)).Shadow(0, 0, 24, 0, p.Accent.Alpha(0.28))
		return
	}
	if focused {
		card.Border(1, ui.Transparent).Shadow(0, 0, 22, 0, p.PrimaryFill.Alpha(0.22))
	} else {
		card.Border(1, idleBd.Alpha(1-focusT*0.75)).Shadow(0, 12, 32, 0, p.Shadow.Alpha(0.35))
	}
	if focusT > 0.005 {
		card.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			paintComposerFocusGlow(pt, r, rad, p, activeFocus, focusT, sweepT)
		})
	}
}

func styleComposerSendButton(btn ui.Element, p palette, disabled bool, rad float32) {
	if !p.Nebula {
		if disabled {
			btn.Background(p.SurfaceHover).Border(1, p.BorderSubtle).TextColor(p.TextSubtle).Cursor(ui.CursorNotAllowed)
			return
		}
		bg := p.Primary
		if btn.Pressed() {
			bg = p.PrimaryPressed
		} else if btn.Hovered() {
			bg = p.PrimaryHover
		}
		btn.Background(bg).Border(1, ui.Transparent).TextColor(p.PrimaryFg).Cursor(ui.CursorPointer)
		return
	}

	if disabled {
		offBg := ui.RGBA(34, 26, 82, 0.08)
		if p.Spring && !p.Dark {
			offBg = ui.RGBA(35, 41, 53, 0.08)
		} else if p.Dark {
			offBg = ui.RGBA(255, 255, 255, 0.08)
		}
		btn.Background(offBg).Border(1, ui.Transparent).TextColor(p.TextSubtle).Cursor(ui.CursorNotAllowed)
		return
	}
	btn.TextColor(ui.Hex("#FFFFFF")).Cursor(ui.CursorPointer)
	pressed := btn.Pressed()
	hovered := btn.Hovered()
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		c0, c1 := p.SendGrad[0], p.SendGrad[1]
		if pressed {
			c0 = c0.Mix(ui.Hex("#000000"), 0.14)
			c1 = c1.Mix(ui.Hex("#000000"), 0.14)
		} else if hovered {
			c0 = c0.Mix(ui.Hex("#FFFFFF"), 0.08)
			c1 = c1.Mix(ui.Hex("#FFFFFF"), 0.08)
		}
		pt.Shadow(r, rad, 0, 4, 14, 0, p.PrimaryFill.Alpha(0.45))
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Oklab: true,
			Stops: []ui.GradientStop{
				{Color: c0, At: 0},
				{Color: c1, At: 1},
			},
		}, rad)
	})
}

func (s *desktop) approval(c *ui.Context, p palette, a domain.Approval) {
	s.approvalCard(c, p, a)
}
