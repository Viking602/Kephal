package ui

import (
	"cmp"
	"fmt"
	"maps"
	"slices"
	"strings"
	"time"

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

func (v *sessionView) applyTimeline(tl domain.ThreadTimeline) {
	if !tl.Delta {
		v.discardMissingHandoffs(tl.Entries, tl.HasOlder)
		v.merge(tl.Entries, tl.HasOlder)
		return
	}
	entries := tl.Entries
	if v.older && len(v.history) > 0 {
		// Older pages will read their latest data when requested. Inserting an
		// isolated old update here would move the cursor past unloaded history.
		first, _ := slices.BinarySearchFunc(entries, v.history[0].Seq, func(e domain.Entry, seq int64) int { return cmp.Compare(e.Seq, seq) })
		entries = entries[first:]
	}
	if len(entries) > 0 {
		v.merge(entries, v.older)
	}
}

func (v *sessionView) merge(entries []domain.Entry, hasOlder bool) {
	cache := &v.timelineCache
	tailOnly := cache.tailRun != "" && cache.tailRevision == v.historyRevision
	prevOldest := int64(0)
	if len(v.history) > 0 {
		prevOldest = v.history[0].Seq
	} else {
		v.history = slices.Grow(v.history, len(entries))
	}
	bySeq := func(a, b domain.Entry) int { return cmp.Compare(a.Seq, b.Seq) }
	index := v.historyIndex
	needsSort := false
	if index == nil || v.historyIndexRevision != v.historyRevision {
		index = make(map[string]int, len(v.history)+len(entries))
		for i, entry := range v.history {
			index[entry.ID] = i
		}
		needsSort = !slices.IsSortedFunc(v.history, bySeq)
	}
	changed := false
	onlyContent := true
	if v.streamRevision != v.historyRevision {
		v.streamPositions = v.streamPositions[:0]
	}
	for _, entry := range entries {
		if pos, ok := index[entry.ID]; ok {
			old := v.history[pos]
			needsSort = needsSort || old.Seq != entry.Seq
			if !sameTimelineEntry(old, entry) {
				tailOnly = tailOnly && pos >= cache.tailHistoryStart && entry.RunID == cache.tailRun
				if onlyContent && isStreamingContentUpdate(old, entry) {
					if !slices.Contains(v.streamPositions, pos) {
						v.streamPositions = append(v.streamPositions, pos)
					}
				} else {
					onlyContent = false
				}
				if entry.Kind == "usage" {
					v.usageRevision = v.historyRevision + 1
				}
				changed = true
				v.history[pos] = shareToolOutput(entry)
			}
		} else {
			tailOnly = tailOnly && entry.RunID == cache.tailRun
			if n := len(v.history); n > 0 && v.history[n-1].Seq > entry.Seq {
				needsSort = true
			}
			index[entry.ID] = len(v.history)
			v.history = append(v.history, shareToolOutput(entry))
			changed = true
			onlyContent = false
		}
	}
	if needsSort && !slices.IsSortedFunc(v.history, bySeq) {
		slices.SortFunc(v.history, bySeq)
		index = nil
		changed = true
		onlyContent = false
	}
	if changed {
		if onlyContent && v.streamRevision != v.historyRevision {
			v.streamBase = v.historyRevision
		}
		v.historyRevision++
		if tailOnly && !needsSort {
			cache.tailRevision = v.historyRevision
		}
		if onlyContent {
			v.streamRevision = v.historyRevision
		} else {
			v.streamPositions = v.streamPositions[:0]
		}
	}
	v.historyIndex, v.historyIndexRevision = index, v.historyRevision
	if !v.paged {
		if !hasOlder {
			v.older = false
		} else if len(entries) > 0 && (prevOldest == 0 || entries[0].Seq <= prevOldest) {
			v.older = true
		}
	}
}

// Tool previews arrive as independent JSON strings. Keep a single backing
// string when the preview is already present verbatim in the retained output.
func shareToolOutput(e domain.Entry) domain.Entry {
	if e.Kind != "tool" || e.Text == "" {
		return e
	}
	if e.OutputHead != "" && strings.HasPrefix(e.Text, e.OutputHead) {
		e.OutputHead = e.Text[:len(e.OutputHead)]
	}
	if n := len(e.OutputTail); n > 0 {
		end := e.Text
		if end[len(end)-1] == '\n' && e.OutputTail[n-1] != '\n' {
			end = end[:len(end)-1]
		}
		if strings.HasSuffix(end, e.OutputTail) {
			e.OutputTail = end[len(end)-n:]
		}
	}
	return e
}

func isStreamingContentUpdate(old, entry domain.Entry) bool {
	switch entry.Kind {
	case "assistant", "reasoning":
		if !strings.HasPrefix(entry.Text, old.Text) || strings.TrimSpace(old.Text) == "" {
			return false
		}
	case "tool":
		// The command title determines a Codex shell step's category and files.
		// Running stdout can change the detail text, never the step's grouping.
		if !strings.HasPrefix(entry.Title, "Shell · ") || (entry.Status != "inProgress" && entry.Status != "running") {
			return false
		}
		old.OutputHead, old.OutputTail = entry.OutputHead, entry.OutputTail
		old.OutputLines, old.OutputBytes = entry.OutputLines, entry.OutputBytes
	case "usage":
	default:
		return false
	}
	old.Text = entry.Text
	return sameTimelineEntry(old, entry)
}

func (v *sessionView) onlyStreamContentChangedSince(revision uint64) bool {
	return revision >= v.streamBase && revision < v.historyRevision && v.streamRevision == v.historyRevision
}

func (v *sessionView) discardMissingHandoffs(entries []domain.Entry, hasOlder bool) {
	var present map[string]struct{}
	minSeq := int64(0)
	if len(entries) > 0 {
		minSeq = entries[0].Seq
	}
	oldLen := len(v.history)
	v.history = slices.DeleteFunc(v.history, func(e domain.Entry) bool {
		if e.Kind != "handoff" || e.Status != "pending" || (hasOlder && e.Seq < minSeq) {
			return false
		}
		if present == nil {
			present = make(map[string]struct{}, len(entries))
			for _, entry := range entries {
				present[entry.ID] = struct{}{}
			}
		}
		_, ok := present[e.ID]
		return !ok
	})
	if len(v.history) != oldLen {
		v.historyRevision++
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
						kephalBrandMark(c, p, 44)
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
						ui.Icon(c, kubai.ChevronDown()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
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
									ui.Icon(c, kubai.FolderPlus()).FontSize(12).TextColor(p.Accent).Shrink(0)
									ui.Text(c, s.tr("Add project")).FontSize(11.5).FontWeight(550).TextColor(p.Accent).SingleLine()
								}).OnClick(func() {
									s.newProjectMenuOpen = false
									s.pickProject()
								})
							})

							ui.Scroll(c.Key("new-proj-pop-scroll")).MaxHeight(240).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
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
												ui.Text(c, item.Name).FontSize(12.5).FontWeight(500).TextColor(p.Text).SingleLine().Ellipsis("…")
												if item.Path != "" {
													ui.Text(c, item.Path).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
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
														ui.Icon(c, kubai.Settings()).FontSize(12.5).TextColor(p.IconMuted)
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
														ui.Icon(c, kubai.Pin()).FontSize(12.5).TextColor(pinCol)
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
												ui.Icon(c, kubai.Pin()).FontSize(12).TextColor(p.Accent).Shrink(0)
											} else if selected {
												ui.Icon(c, kubai.Check()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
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
							ui.Icon(c, kubai.Download()).FontSize(15).TextColor(p.Accent).Shrink(0)
							ui.Text(c, s.tr("Install an Agent CLI directly inside Kephal")).FontSize(13).FontWeight(620).TextColor(p.Text).Grow(1)
							lobeBtn(c, p, "new-open-settings", s.tr("Settings"), btnOpts{
								Variant: action.Text,
								Size:    ltheme.Small,
								Icon:    kubai.Settings(),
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
											ui.Icon(c, kubai.Download()).FontSize(11).TextColor(p.Accent).Shrink(0)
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
					cardRad := floatingDockRadius(p)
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
					newMentionTarget := agentMentionTarget{
						keyPrefix:   "new",
						runtimeID:   s.newRuntime,
						draft:       &s.newDraft,
						delegations: &s.newDelegations,
						menu:        &s.newAgentMentionMenu,
					}
					card.Children(func() {
						if newDragOver && p.Nebula {
							ui.Row(c).FillWidth().Padding(6, 10).Gap(7).Radius(8).AlignItems(ui.Center).
								Background(p.Accent.Alpha(0.11)).Border(1, p.Accent.Alpha(0.45)).Children(func() {
								ui.Icon(c, kubai.Upload()).FontSize(13).TextColor(p.Accent).Shrink(0)
								ui.Text(c, s.tr("Drop to attach files (paste or drag supported)")).FontSize(11.5).FontWeight(560).TextColor(p.Accent).SingleLine()
							})
						}
						s.composerDelegationsStrip(c, p, "new", &s.newDelegations, &s.newAgentMentionMenu, nil)
						s.composerSkillsStrip(c, p, "new", &s.newSkills)
						s.composerAttachmentsStrip(c, p, "new", &s.newAttachments)
						editor := *ui.Local(card, "draftEditor", func() *composerDraftEditor { return &composerDraftEditor{} })
						in := editor.textArea(c.Key("new-compose-input"), p, &s.newDraft, nil).
							Placeholder(s.tr("Ask anything…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 0).
							FontSize(p.ChatFontSize).LineHeight(1.55).TextColor(p.Text).FocusRing(false).
							OnPaste(func(pasted string) bool {
								return s.handleComposerPaste(c, &s.newAttachments, pasted)
							}).
							OnTextKey(editor.keyHandler(&s.newDraft, func(key ui.TextKey) bool {
								if s.handleComposerCompletionKey(key, newMentionTarget, newSlashTarget) {
									return true
								}
								if key.Key != ui.KeyEnter || (key.Mods != 0 && key.Mods != ui.Cmd) || !s.connected || s.newSending || len(avail) == 0 {
									return false
								}
								text := strings.TrimSpace(s.newDraft)
								if (text == "" && len(s.newAttachments) == 0 && len(s.newSkills) == 0 && len(s.newDelegations) == 0) || len(text) > app.MaxInput {
									return true
								}
								s.newDraft = text
								if s.tryExecuteHostSlashCommand(newSlashTarget) {
									return true
								}
								s.sendNewSession()
								return true
							}))
						if s.newDraftFocus || s.newSlashMenu.refocusInput || s.newAgentMentionMenu.refocusInput {
							s.newDraftFocus = false
							s.newSlashMenu.refocusInput = false
							s.newAgentMentionMenu.refocusInput = false
							in.Focus()
						}
						if r := in.LayoutBounds(); r.W > 4 && r.H > 4 {
							s.newComposerInputRect = r
						} else if r := card.LayoutBounds(); r.W > 4 && r.H > 4 {
							s.newComposerInputRect = r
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

							disabled := !s.connected || len(avail) == 0 || (strings.TrimSpace(s.newDraft) == "" && len(s.newAttachments) == 0 && len(s.newSkills) == 0 && len(s.newDelegations) == 0) || len(s.newDraft) > app.MaxInput || s.newSending
							sendBtn := ui.ButtonBase(c.Key("send-new-session")).Label(s.tr("Send")).Disabled(disabled).
								Size(composerActionSize, composerActionSize).Radius(composerActionSize / 2).Center().Shrink(0).Transition(p.Transition)
							stylePrimaryActionButton(sendBtn, p, disabled, composerActionSize/2)
							sendBtn.Children(func() {
								if s.newSending {
									paintSpinningIcon(c, "new-send-spin", kubai.LoaderCircle(), 15, 15, p.TextSubtle, time.Second, c.Preferences().ReduceMotion || s.prefs.ReduceMotion)
								} else {
									ui.Icon(c, kubai.ArrowUp()).FontSize(15)
								}
							})
							onSingleActivation(sendBtn, func() {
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
					s.composerAgentMentionMenu(c, p, card, newMentionTarget)
					s.composerSlashMenu(c, p, card, newSlashTarget)

					// 3. Subtle Metadata Strip directly beneath Composer Card
					ui.Row(c).FillWidth().Padding(0, 6).Gap(12).AlignItems(ui.Center).Children(func() {
						if !proj.HasGitBaseline() {
							ui.Row(c).Gap(5).AlignItems(ui.Center).Children(func() {
								ui.Icon(c, kubai.Folder()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
								ui.Text(c, s.tr("Local folder")).FontSize(12).TextColor(p.TextMuted).SingleLine()
							})
						} else {
							curWS := s.newWorkspaceMode
							if curWS == "" {
								curWS = proj.EffectiveWorkspaceMode()
							}
							isWT := domain.NormalizeWorkspaceMode(curWS) == domain.WorkspaceWorktree
							modeDesc := s.tr("Current checkout")
							modeIcon := kubai.Folder()
							modeIconCol := p.TextSubtle
							modeTextCol := p.TextMuted
							if isWT {
								modeDesc = s.tr("Isolated worktree")
								modeIcon = kubai.GitFork()
								modeIconCol = p.Accent
								modeTextCol = p.Text
							}
							wsBtn := ui.ButtonBase(c.Key("new-workspace-mode")).Label(s.tr("Workspace")+": "+modeDesc).
								Height(24).Padding(0, 7).Gap(5).Radius(7).AlignItems(ui.Center).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							if wsBtn.Hovered() || s.newWorkspaceMenuOpen {
								wsBtn.Background(p.SurfaceHover)
							} else if isWT {
								wsBtn.Background(p.AccentSurface)
							}
							wsBtn.Children(func() {
								ui.Icon(c, modeIcon).FontSize(12.5).TextColor(modeIconCol).Shrink(0)
								ui.Text(c, modeDesc).FontSize(12).FontWeight(500).TextColor(modeTextCol).SingleLine()
								ui.Icon(c, kubai.ChevronDown()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
							})
							overlay.Tooltip(c, wsBtn, s.tr("Choose whether this session runs in the current checkout (default) or an isolated Git worktree."), overlay.TooltipProps{})

							liquidPopover(c, "new-workspace-mode-pop", wsBtn, &s.newWorkspaceMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
								opts := []struct {
									mode  domain.WorkspaceMode
									label string
									desc  string
									icon  *ui.SVG
								}{
									{
										mode:  domain.WorkspaceLocal,
										label: s.tr("Current checkout"),
										desc:  s.tr("Work directly in this project checkout (default)."),
										icon:  kubai.Folder(),
									},
									{
										mode:  domain.WorkspaceWorktree,
										label: s.tr("Isolated worktree"),
										desc:  s.tr("Create an isolated Git worktree for this session."),
										icon:  kubai.GitFork(),
									},
								}
								ui.Column(c).Width(276).Gap(2).Children(func() {
									for _, opt := range opts {
										item := opt
										active := domain.NormalizeWorkspaceMode(curWS) == item.mode
										row := ui.ButtonBase(c.Key("new-ws-opt-"+string(item.mode))).Label(item.label).
											FillWidth().Padding(7, 9).Gap(9).Radius(8).AlignItems(ui.Center).
											Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
										switch {
										case active:
											row.Background(p.SidebarRowSelected)
										case row.Hovered():
											row.Background(p.SurfaceHover)
										}
										row.Children(func() {
											icCol := p.IconMuted
											if active {
												icCol = p.Accent
											}
											ui.Icon(c, item.icon).FontSize(14).TextColor(icCol).Shrink(0)
											ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
												ui.Text(c, item.label).FontSize(12.5).FontWeight(520).TextColor(p.Text).SingleLine()
												ui.Text(c, item.desc).FontSize(11).LineHeight(1.35).TextColor(p.TextMuted)
											})
											if active {
												ui.Icon(c, kubai.Check()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
											}
										}).OnClick(func() {
											s.newWorkspaceMode = item.mode
											s.newWorkspaceMenuOpen = false
										})
									}
								})
							})
						}

						ui.Spacer(c)

						if proj.Branch != "" {
							ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Icon(c, kubai.GitBranch()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
								ui.Text(c, proj.Branch).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(150)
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
								icon:   kubai.FolderTree(),
							},
							{
								key:    "new-start-changes",
								title:  s.tr("Inspect recent changes"),
								desc:   s.tr("Check git status and recent commits for risks or follow-ups."),
								prompt: s.tr("Check git status and recent commits, and highlight anything that needs attention."),
								icon:   kubai.GitCompare(),
							},
							{
								key:    "new-start-tests",
								title:  s.tr("Run tests and diagnose"),
								desc:   s.tr("Run the test suite, locate failures, and propose minimal fixes."),
								prompt: s.tr("Run the project test suite, explain any failures, and suggest minimal fixes."),
								icon:   kubai.FlaskConical(),
							},
						}
						ui.Row(c).FillWidth().Gap(10).Margin(8, 0, 0, 0).AlignItems(ui.Stretch).Children(func() {
							for _, st := range starters {
								item := st
								starterPromptCard(c, p, item.key, item.title, item.desc, item.icon).
									Grow(1).Basis(0).OnClick(func() {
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

	// Reserve Codex-style comfortable bottom scroll inset above the floating
	// frosted-glass composer (~132px tall) so replies, interrupted/changes cards,
	// and queued bubbles all rest with ~54px of breathing room above the card border.
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	bottomInset := float32(76)
	if t.TaskID == "" {
		bottomInset = 186
		bottomInset += s.composerAttachmentInset(c, "sess-"+t.ID, view.attachments, reduceMotion)
		if len(view.annotations) > 0 {
			bottomInset += 36
		}
	}
	approvals := s.threadApprovals(t.ID)
	asyncAsks := pendingAsyncUserInputEntries(view)
	if len(approvals) > 0 || len(asyncAsks) > 0 {
		extra := float32(240)
		for _, a := range approvals {
			if a.Method == "item/tool/requestUserInput" {
				extra = 340
				break
			}
		}
		if len(asyncAsks) > 0 && extra < 340 {
			extra = 340
		}
		bottomInset += extra
	}

	convBg := p.Canvas
	if p.Nebula {
		convBg = ui.Transparent
	}
	conversation := ui.Column(c.Key(t.ID + "/conversation")).Grow(1).Fill().MinHeight(0).MinWidth(0).Background(convBg).Clip()
	view.sentMessage.lift = 0
	isImmediateLaunching := len(queued) == 1 && queued[0].ID == view.sentMessage.runID && view.sentMessage.expectImmediate && !hasActive
	if t.TaskID == "" && len(approvals) == 0 && !view.sentMessage.hasMedia && (len(queued) == 0 || isImmediateLaunching) && view.sentMessageIsLatest(queued) {
		// Give a newly sent text turn generous breathing room above the composer for the
		// incoming response; media/image bubbles already carry substantial visual height and
		// rest directly at the clean ~54px gap without mid-flight lift jumps.
		const maxLift, minTimelineRoom = 48, 300
		height := conversation.LayoutBounds().H
		view.sentMessage.lift = min(maxLift, max(0, height-bottomInset-minTimelineRoom))
		bottomInset += view.sentMessage.lift
	}

	conversation.Children(func() {
		if s.isSettled(t.ID) {
			ui.Row(c.Key(t.ID+"/archived-banner")).FillWidth().Padding(8, 16).Gap(10).AlignItems(ui.Center).Shrink(0).
				Background(p.AccentSurface.Alpha(0.65)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Icon(c, kubai.Archive()).FontSize(14).TextColor(p.Accent).Shrink(0)
				ui.Text(c, s.tr("This session is archived. Send a new message or unarchive it to restore it to the home sidebar.")).
					FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				settingsGlassButton(c, p, "archived-banner-list-"+t.ID, s.tr("View archived"), kubai.Archive(), true, false, false, func() {
					s.openSettings(11, "")
				})
				settingsGlassButton(c, p, "archived-banner-restore-"+t.ID, s.tr("Unarchive session"), kubai.RotateCcw(), true, false, false, func() {
					s.unarchiveThread(t)
				})
			})
		}
		scrolling := view.timelineScrolling(c)
		s.markTimelineScrolling(scrolling)
		if s.isTimelineLoading(view, queued, hasActive) {
			s.conversationLoadingSkeleton(c, p, view, bottomInset, reduceMotion)
		} else {
			revProg, revDir := s.conversationRevealProgress(c, reduceMotion)
			contentStage := ui.Column(c.Key(t.ID + "/content-stage")).Grow(1).Fill().MinHeight(0).MinWidth(0)
			// The browser can present a new texture hundreds of times a second.
			// Keep just the stationary, clipped transcript viewport on the GPU.
			if s.prefs.ShowWorkspace && s.page == wsPageBrowser && len(view.history) > 0 &&
				!scrolling && !hasActive && revProg >= 0.999 {
				contentStage.Clip().Background(convBg).Cache()
			}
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
			// Subtle downward scroll-under lip when scrolled past the top so cards
			// tuck gently beneath the uniform glass session header without a hard cut.
			if len(view.history) > 0 && view.timelineScroll != nil && view.timelineScroll.Y > 2 {
				ui.Box(c.Key(t.ID + "/conv-scroll-lip")).Absolute().Top(0).Left(0).Right(0).Height(7).
					ZIndex(1).IgnoreInput(true).Draw(func(pt *ui.Painter, r ui.Rect) {
					topSh := ui.RGBA(20, 26, 36, 0.045)
					if p.Dark {
						topSh = ui.RGBA(0, 0, 0, 0.22)
					}
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 180,
						Stops: []ui.GradientStop{
							{Color: topSh, At: 0},
							{Color: topSh.Alpha(0), At: 1},
						},
					}, 0)
				})
			}
		}
		// Let the timeline scroll behind the floating dock and its gutters.
		ui.Column(c.Key(t.ID + "/bottom-dock")).Absolute().Bottom(0).Left(0).Right(0).
			PassThrough().Children(func() {
			if len(view.history) > 0 && view.canScrollToBottom() && !(s.bottomDrawerInFlight && view.listPinnedEnd) {
				jumpLabel := s.tr("Scroll to bottom")
				if len(queued) > 0 {
					jumpLabel = fmt.Sprintf("%s · %d %s", jumpLabel, len(queued), s.tr("queued short"))
				}
				pillShadow := ui.RGBA(15, 23, 42, 0.12)
				pillBase := ui.Hex("#FFFFFF")
				pillLightA, pillDarkA := float32(0.86), float32(0.84)
				pillBorder := liquidGlassBorder(p)
				if p.Dark {
					pillShadow = ui.RGBA(0, 0, 0, 0.40)
					pillBase = p.SurfaceRaised
				}
				ui.Row(c).FillWidth().Justify(ui.Center).Padding(0, 22, 10, 22).PassThrough().Children(func() {
					jb := ui.ButtonBase(c.Key("jump-latest")).Label(jumpLabel).
						Radius(999).
						Border(1, pillBorder).Shadow(0, 5, 16, 0, pillShadow).
						Cursor(ui.CursorPointer).Transition(motion.Toward(motion.Popup(), motion.Top))
					if jb.Hovered() || jb.Pressed() {
						pillLightA, pillDarkA = 0.94, 0.92
					}
					// Use zero-split sculpted translucent silk glass instead of a second
					// full-screen Metal TBDR render-pass split for this small 30px pill,
					// saving ~1.0–1.5ms GPU per scroll frame while staying crisp & translucent.
					jb.Material(translucentGlassMaterial(p, pillBase, pillLightA, pillDarkA))
					jb.Children(func() {
						ui.Row(c).Height(30).Padding(0, 13).Gap(5).Radius(999).AlignItems(ui.Center).Children(func() {
							ui.Icon(c, kubai.ChevronDown()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
							ui.Text(c, jumpLabel).FontSize(12).FontWeight(520).TextColor(p.Text).SingleLine()
						})
					}).OnClick(view.list.ScrollToEnd)
				})
			}

			if len(approvals) > 0 || len(asyncAsks) > 0 {
				maxApprovalH := float32(340)
				for _, a := range approvals {
					if a.Method == "item/tool/requestUserInput" {
						maxApprovalH = 440
						break
					}
				}
				if len(asyncAsks) > 0 {
					maxApprovalH = 440
				}
				ui.Scroll(c.Key("approvals")).MaxHeight(maxApprovalH).FillWidth().Shrink(0).PassThrough().Children(func() {
					ui.Column(c).FillWidth().Padding(4, 22, 6, 22).Gap(8).PassThrough().Children(func() {
						chatLanePassThrough(c, func() {
							ui.Column(c).FillWidth().Gap(8).Children(func() {
								for _, a := range approvals {
									s.approval(c, p, a)
								}
								for _, ae := range asyncAsks {
									s.asyncUserInputCard(c, p, t, view, activeRun, hasActive, ae)
								}
							})
						})
					})
				})
			}

			s.composer(c, p, t, state, view, scrolling)
		})

		if t.TaskID == "" {
			s.floatingPlanCapsule(c, p, t, view, activeRun, hasActive)
		}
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
		Padding(32, 22, bottomInset, 22)
	if appear <= 0.01 {
		return
	}

	breath := wsBreathAlpha(c, reduceMotion, 0)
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

// starterPromptCard shares the workbench's optical glass card treatment across
// the new-session canvas and the welcome screen for empty conversations.
func starterPromptCard(c *ui.Context, p palette, key, title, description string, icon *ui.SVG) ui.Element {
	card := ui.ButtonBase(c.Key(key)).Label(title).Column().AlignItems(ui.Stretch).Justify(ui.Start).
		MinWidth(0).Padding(12, 13).Gap(7).Radius(radiusCard).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	material, border := settingsGlassCardMaterial(p), settingsGlassCardBorder(p)
	if card.Pressed() || card.Hovered() {
		// Keep the same material as the card gains contrast against its backdrop.
		base := settingsSurfaceBase(p).Mix(p.Text, 0.035)
		if card.Pressed() {
			base = base.Mix(p.Text, 0.05)
		}
		material = translucentGlassMaterial(p, base, 0.64, 0.58)
		border = border.Mix(p.Text, 0.14)
	}
	if card.FocusVisible() {
		border = p.Focus
	}
	return card.Material(material).Border(1, border).Children(func() {
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Box(c).Size(23, 23).Radius(radiusBadge).Center().Shrink(0).
				Background(p.AccentSurface).Children(func() {
				ui.Icon(c, icon).FontSize(13).TextColor(p.Accent)
			})
			ui.Text(c, title).Grow(1).MinWidth(0).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…")
		})
		ui.Text(c, description).FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted).MaxLines(3).Ellipsis("…")
	})
}

func (s *desktop) welcomeCanvas(c *ui.Context, p palette, t domain.Thread, v *sessionView, bottomInset float32) {
	proj := s.projectFor(t.ProjectID)
	effModel := s.effectiveThreadModel(t)
	modelLabel := displayModelName(s, t.Runtime, t.Model, s.runtimeSettings.ConfigFor(t.Runtime).Model)
	effEffort := s.effectiveThreadEffort(t)
	ui.Column(c).Grow(1).MinHeight(0).FillWidth().Center().Padding(24, 22, bottomInset+20, 22).Children(func() {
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
					display.Tag(c, branch, display.TagProps{Icon: kubai.GitBranch(), Variant: display.TagOutlined, Size: ltheme.Middle})
				} else {
					display.Tag(c, s.tr("Local folder"), display.TagProps{Icon: kubai.Folder(), Variant: display.TagOutlined, Size: ltheme.Middle})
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
						ui.Icon(c, kubai.Brain()).FontSize(12.5).TextColor(effFg).Shrink(0)
						ui.Text(c, s.effortLabel(effEffort)).FontSize(11).FontWeight(580).TextColor(effFg).SingleLine()
					})
				}
				if t.Role != "reviewer" {
					s.permissionModeBadge(c, p, s.effectiveThreadMode(t))
				}
				if t.Worktree != "" {
					ui.Row(c).Height(24).Padding(0, 5, 0, 8).Gap(4).Radius(7).AlignItems(ui.Center).
						Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, t.Worktree).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(210)
						action.CopyButton(c.Key("welcome-copy-wt"), t.Worktree, action.CopyButtonProps{Size: ltheme.Small})
					})
				}
			})

			if t.TaskID == "" {
				starters := []struct {
					key, title, prompt string
					icon               *ui.SVG
				}{
					{"starter-arch", s.tr("Map the repository"), s.tr("Inspect this repository structure, build setup, and key entry points, then summarize how it works."), kubai.Layers()},
					{"starter-diff", s.tr("Review local changes"), s.tr("Inspect the current git status and recent commits, and highlight anything that needs attention."), kubai.FileDiff()},
					{"starter-test", s.tr("Run tests & fix issues"), s.tr("Run the test suite, report any failures with root causes, and propose minimal fixes."), kubai.Terminal()},
				}
				ui.Row(c).Wrap().Justify(ui.Center).Gap(10).FillWidth().Margin(6, 0, 0, 0).Children(func() {
					for _, st := range starters {
						item := st
						starterPromptCard(c, p, item.key, item.title, item.prompt, item.icon).Width(188).OnClick(func() {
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
	if reduceMotion || s.windowHidden || s.bgResumeSnap || v.snapStreamOnEnter || s.bottomDrawerInFlight {
		v.list.FollowAnimation = nil
	} else {
		// Single critically-damped scroll-glide controller (no child height-clip springs fighting it).
		v.list.FollowAnimation = &ui.Animation{Spring: ui.SpringOptions{Duration: 220 * time.Millisecond, Bounce: 0}}
	}
	if s.bottomDrawerInFlight && v.listPinnedEnd {
		v.list.ScrollToEnd()
	}
	s.syncQueuePromotions(c, v, queued, reduceMotion)
	s.syncLiveEntryArrivals(v, reduceMotion)
	s.syncOlderHistoryReveal(c, v, reduceMotion)
	modelRows := s.cachedTimelineRows(t.ID, v)
	// A cached list has no pending settle or change animation. Revisit
	// historical turns only when the model or its disclosure state changes.
	cache := &v.timelineCache
	if s.win == nil || cache.listRows == nil || !maps.Equal(cache.expanded, v.expanded) || s.bgResumeSnap || s.windowHidden {
		s.syncTurnSettleStates(c, t, v, modelRows, reduceMotion)
		s.syncTurnChangesReveal(c, v, modelRows, reduceMotion)
	}
	s.syncLiveTraceGrace(c, v, modelRows[v.timelineCache.firstLiveRow:], reduceMotion)
	if s.syncDisclosureAnims(c, v, modelRows, reduceMotion) {
		v.list.HoldPlace()
	}
	rows := s.buildTimelineListRows(v, modelRows)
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
	topPad := float32(16)
	if t.TaskID == "" {
		_, activeRunning := s.active(t.ID)
		if s.hasVisiblePlanPulldown(v, activeRunning) {
			topPad = 30
		}
	}
	barBottom := max(float32(8), bottomInset-16)
	if v.listLastH > 0 {
		barBottom = min(barBottom, max(float32(8), v.listLastH-topPad-64))
	}
	listEl := ui.List(c.Key("timeline"), &v.list, total, func(i int) {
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
			if row.kind == timelineListDisclosureAnim {
				gap *= row.disclosure.progress
			}
			if idx == 0 && hasOlder {
				gap = 16
			}
			if gap > 0 {
				ui.Box(c).Height(gap)
			}
			if prog, anim := v.olderRowRevealProgress(c, row, idx, reduceMotion); anim && prog < 0.999 {
				ui.Column(c.Key("older-reveal-"+row.key)).FillWidth().
					Opacity(prog).Translate(0, -(1-prog)*16).Children(func() {
					s.renderTimelineListRow(c, p, t, v, row)
				})
				return
			}
			s.renderTimelineListRow(c, p, t, v, row)
		})
	}).Grow(1).MinHeight(0).Fill().Padding(topPad, 22, bottomInset, 22).
		ScrollbarInsets(topPad, 2, barBottom, 0).Label(s.tr("Conversation"))
	v.trackTimelineScroll(listEl)

	// Keep the timeline pinned at the bottom across viewport resizes (e.g. toggling the
	// bottom Git log drawer) when the user was already resting at the end.
	if curH := listEl.LayoutBounds().H; curH > 0 {
		if s.bottomDrawerInFlight || (v.listLastH > 0 && (curH < v.listLastH-1 || curH > v.listLastH+1)) {
			if v.listPinnedEnd {
				v.list.ScrollToEnd()
			}
		} else {
			v.listPinnedEnd = v.list.AtEnd()
		}
		v.listLastH = curH
	}
}

// ListState keeps the row anchor and follow-end position across remounts.
// TrackScroll also writes its pixel offset into a new element, so its
// measurements must live with the mounted viewport that produced them.
func (v *sessionView) trackTimelineScroll(viewport ui.Element) ui.Element {
	v.timelineScroll = ui.Local(viewport, "timeline-scroll", func() ui.ScrollState {
		return ui.ScrollState{Handle: v.list.Handle}
	})
	return viewport.TrackScroll(v.timelineScroll)
}

func (v *sessionView) canScrollToBottom() bool {
	scroll := v.timelineScroll
	return !v.list.AtEnd() && scroll != nil && scroll.MaxY-scroll.Y > 0.5
}

func (v *sessionView) timelineScrolling(c *ui.Context) bool {
	if v.timelineScroll == nil {
		return false
	}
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

func chatLane(c *ui.Context, build func()) {
	ui.Row(c).FillWidth().MinWidth(0).Justify(ui.Center).Children(func() {
		// Keep animated rows and their retained exit paint inside the message column.
		ui.Column(c).FillWidth().MaxWidth(760).MinWidth(0).ClipX().Children(build)
	})
}

func chatLanePassThrough(c *ui.Context, build func()) {
	ui.Row(c).FillWidth().MinWidth(0).Justify(ui.Center).PassThrough().Children(func() {
		ui.Column(c).FillWidth().MaxWidth(760).MinWidth(0).PassThrough().Children(build)
	})
}

type threadRunIndex struct {
	recent, active int
	running        []string
	queued         []int
}

func (s *desktop) indexRuns() bool {
	if s.win == nil || len(s.snapshot.Runs) <= 8 {
		return false
	}
	if s.runPositions != nil {
		return true
	}
	s.runPositions = make(map[string]int, len(s.snapshot.Runs))
	s.threadRunPositions = make(map[string]threadRunIndex)
	for i := range s.snapshot.Runs {
		r := &s.snapshot.Runs[i]
		if _, exists := s.runPositions[r.ID]; !exists {
			s.runPositions[r.ID] = i
		}
		positions := s.threadRunPositions[r.ThreadID]
		if positions.recent == 0 && r.State != "" {
			positions.recent = i + 1
		}
		if positions.active == 0 && isActiveRunState(r.State) {
			positions.active = i + 1
		}
		if r.State == domain.Dispatching || r.State == domain.Running {
			positions.running = append(positions.running, r.ID)
		}
		if r.State == domain.Queued && r.Kind == "agent" && r.TaskID == "" {
			positions.queued = append(positions.queued, i)
		}
		s.threadRunPositions[r.ThreadID] = positions
	}
	return true
}

func (s *desktop) run(id string) (domain.Run, bool) {
	if s.indexRuns() {
		if i, ok := s.runPositions[id]; ok {
			return s.snapshot.Runs[i], true
		}
		return domain.Run{}, false
	}
	for _, r := range s.snapshot.Runs {
		if r.ID == id {
			return r, true
		}
	}
	return domain.Run{}, false
}

func (s *desktop) runsChanged() {
	s.runPositions = nil
	s.threadRunPositions = nil
	s.runsRevision++
}

func (s *desktop) active(id string) (domain.Run, bool) {
	if s.indexRuns() {
		if i := s.threadRunPositions[id].active; i > 0 {
			return s.snapshot.Runs[i-1], true
		}
		return domain.Run{}, false
	}
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != id {
			continue
		}
		if isActiveRunState(r.State) {
			return r, true
		}
	}
	return domain.Run{}, false
}

func isActiveRunState(state domain.State) bool {
	return state == domain.Dispatching || state == domain.Running ||
		state == domain.Cancelling || state == domain.NeedsReconcile
}
