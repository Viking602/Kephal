package ui

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
	"github.com/egoist/mygo/plugins/glass"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/code"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/layout"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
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
			s.tr("Choose a local folder or Git repository. Git projects get an isolated worktree per session."),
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

	// speedPopOpen opens the Effort Card with its Speed Selection Menu open.
	if s.newSpeedPopOpen {
		s.newModelPopOpen = false
		s.newEffortPopOpen = true
		s.quickSpeedMenuOpen = true
		s.newSpeedPopOpen = false
	}

	ui.Column(c.Key("new-session-canvas")).Grow(1).Fill().MinHeight(0).MinWidth(0).Background(p.Canvas).Children(func() {
		// Centered T3-Code hero + inline composer + subtle workspace metadata strip
		ui.Column(c).Grow(1).MinHeight(0).FillWidth().Center().Padding(24, 24, 56, 24).Children(func() {
			ui.Column(c).MaxWidth(660).FillWidth().Gap(14).AlignItems(ui.Center).Children(func() {
				// 1. Clean centered headline + subtle project switcher link
				ui.Column(c).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, fmt.Sprintf(s.tr("What shall we build in %s?"), proj.Name)).
						FontSize(26).FontWeight(620).TextColor(p.Text).TextAlign(ui.Center)

					switchBtn := ui.ButtonBase(c.Key("new-project-menu")).Label(s.tr("Switch project")).
						Height(26).Padding(0, 8).Gap(4).Radius(6).AlignItems(ui.Center).
						Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					if switchBtn.Hovered() || s.newProjectMenuOpen {
						switchBtn.Background(p.SurfaceHover)
					}
					switchBtn.Children(func() {
						ui.Text(c, s.tr("Switch project")).FontSize(12.5).TextColor(p.TextMuted).SingleLine()
						ui.Icon(c, lucide.ChevronDown()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
					})

					overlay.Popover(c.Key("new-project-menu-pop"), switchBtn, &s.newProjectMenuOpen, overlay.PopoverProps{
						Placement: overlay.Bottom,
					}, func() {
						ui.Column(c).Width(312).Gap(3).Children(func() {
							ui.Row(c).FillWidth().Padding(2, 6, 4, 8).AlignItems(ui.Center).Children(func() {
								ui.Text(c, s.tr("Projects")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).Grow(1)
								addRow := ui.ButtonBase(c.Key("new-proj-pop-add")).Label(s.tr("Add project")).
									Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).
									Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
											Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
													ui.Text(c, item.Path).Font("monospace").FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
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
							ui.Text(c, s.tr("Install an Agent CLI directly inside Akivili")).FontSize(13).FontWeight(620).TextColor(p.Text).Grow(1)
							lobeBtn(c, p, "new-open-settings", s.tr("Settings"), btnOpts{
								Variant: action.Text,
								Size:    ltheme.Small,
								Icon:    lucide.Settings(),
							}).OnClick(func() { s.openSettings(1, "") })
						})
						ui.Row(c).FillWidth().Gap(8).Children(func() {
							for _, rtID := range domain.KnownRuntimes {
								rt := rtID
								installing := s.installJobs[rt].State == app.InstallRunning
								card := ui.ButtonBase(c.Key("quick-install-"+rt)).Label(s.tr("Install")+" "+runtimeName(rt)).
									Grow(1).Basis(0).Padding(10, 10).Gap(6).Radius(10).Column().AlignItems(ui.Center).
									Cursor(ui.CursorPointer).Background(p.Surface).Border(1, p.BorderSubtle).
									Disabled(!s.connected || installing).Transition(uiButtonTransition)
								if card.Hovered() && !installing {
									card.Background(p.SurfaceHover).BorderColor(p.Accent)
								}
								card.Children(func() {
									runtimeLogo(c, rt, 20)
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

				// 2. Centered T3-Code Composer Card
				ui.Column(c).FillWidth().Gap(8).Margin(4, 0, 0, 0).Children(func() {
					card := ui.Column(c.Key("new-composer-card")).FillWidth().Gap(10).Padding(14, 16, 10, 16).Radius(16).
						Background(p.Surface).Border(1, p.Border).Transition(uiButtonTransition)
					newDragOver := s.handleComposerDrop(card, &s.newAttachments)
					if newDragOver {
						card.Background(p.SurfaceRaised).BorderColor(p.Accent).Shadow(0, 6, 20, 0, p.Accent.Alpha(0.18))
					} else if card.FocusWithin() {
						card.Background(p.SurfaceRaised).BorderColor(p.Accent.Alpha(0.55)).Shadow(0, 6, 20, 0, p.Shadow)
					}
					card.Children(func() {
						s.composerAttachmentsStrip(c, p, "new", &s.newAttachments)
						in := ui.TextAreaBase(c.Key("new-compose-input"), &s.newDraft).
							Placeholder(s.tr("Ask anything…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 0).
							FontSize(14).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
							OnPaste(func(pasted string) bool {
								return s.handleComposerPaste(c, &s.newAttachments, pasted)
							}).
							OnTextKey(func(key ui.TextKey) bool {
								if key.Key != ui.KeyEnter || (key.Mods != 0 && key.Mods != ui.Cmd) || !s.connected || s.newSending || len(avail) == 0 {
									return false
								}
								text := strings.TrimSpace(key.Text())
								if (text == "" && len(s.newAttachments) == 0) || len(text) > app.MaxInput {
									return true
								}
								s.newDraft = text
								s.sendNewSession()
								return true
							})
						if s.newDraftFocus {
							s.newDraftFocus = false
							in.Focus()
						}

						ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
							// Attach image button (also supports Cmd+V paste & drag-and-drop)
							attachBtn := ui.ButtonBase(c.Key("new-attach-image")).Label(s.tr("Attach images")).
								Size(28, 28).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
							if attachBtn.Hovered() {
								attachBtn.Background(p.SurfaceHover)
							}
							attachBtn.Children(func() {
								ui.Icon(c, lucide.ImagePlus()).FontSize(14.5).TextColor(p.IconMuted)
							}).OnClick(func() {
								s.openImageAttachmentPicker(&s.newAttachments)
							})
							overlay.Tooltip(c, attachBtn, s.tr("Attach images (or paste with Cmd+V)"), overlay.TooltipProps{})

							ui.Spacer(c)

							// Fused Codex-style single capsule ([Logo] Model Effort ⌄) opening Quick Slider Card -> 3-Pane Picker
							s.composerModelPopover(c, p, composerPickerOpts{
								Key:            "new-unified-model",
								AllowSwitchRT:  true,
								RuntimeID:      s.newRuntime,
								Model:          s.newModel,
								FallbackModel:  rtCfg.Model,
								Effort:         s.newEffort,
								SpeedTier:      s.newServiceTier,
								PermissionMode: effMode,
								Disabled:       len(avail) == 0,
								QuickOpen:      &s.newEffortPopOpen,
								FullOpen:       &s.newModelPopOpen,
								OnSelectModel: func(rt, model string) {
									s.selectNewModel(rt, model)
								},
								OnSelectEffort: func(next domain.EffortLevel) {
									s.newEffort = next
								},
								OnSelectSpeed: func(next domain.ServiceTier) {
									s.newServiceTier = next
								},
								OnSelectMode: func(next domain.PermissionMode) {
									s.newPermMode = next
								},
							})

							disabled := !s.connected || len(avail) == 0 || (strings.TrimSpace(s.newDraft) == "" && len(s.newAttachments) == 0) || len(s.newDraft) > app.MaxInput || s.newSending
							sendBtn := ui.ButtonBase(c.Key("send-new-session")).Label(s.tr("Send")).Disabled(disabled).
								Size(32, 32).Radius(16).Center().Shrink(0).Transition(uiButtonTransition)
							if disabled {
								sendBtn.Background(p.Primary.Alpha(0.32)).TextColor(p.PrimaryFg).Cursor(ui.CursorNotAllowed)
							} else {
								bg := p.Primary
								if sendBtn.Pressed() {
									bg = p.PrimaryPressed
								} else if sendBtn.Hovered() {
									bg = p.PrimaryHover
								}
								sendBtn.Background(bg).TextColor(p.PrimaryFg).Cursor(ui.CursorPointer)
							}
							sendBtn.Children(func() {
								if s.newSending {
									spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(15)
									spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
								} else {
									ui.Icon(c, lucide.ArrowUp()).FontSize(16)
								}
							}).OnClick(s.sendNewSession)
							overlay.Tooltip(c, sendBtn, s.tr("Send"), overlay.TooltipProps{Hotkey: "mod+enter"})
						})
					})

					// 3. Subtle Metadata Strip directly beneath Composer Card
					ui.Row(c).FillWidth().Padding(0, 6).Gap(12).AlignItems(ui.Center).Children(func() {
						modeDesc := s.tr("Isolated worktree")
						if !proj.HasGitBaseline() {
							modeDesc = s.tr("Local folder")
						} else if proj.EffectiveWorkspaceMode() == domain.WorkspaceLocal {
							modeDesc = s.tr("Current checkout")
						}
						ui.Row(c).Gap(5).AlignItems(ui.Center).Children(func() {
							ui.Icon(c, lucide.Folder()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, modeDesc).FontSize(12).TextColor(p.TextMuted).SingleLine()
						})

						ui.Spacer(c)

						if proj.Branch != "" {
							ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Icon(c, lucide.GitBranch()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
								ui.Text(c, proj.Branch).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(150)
							})
						}

						s.permissionModePopover(
							c, p,
							"new-meta-perm",
							effMode,
							&s.newPermMenuOpen,
							overlay.Bottom,
							false,
							func(next domain.PermissionMode) {
								s.newPermMode = next
							},
						)
					})
				})
			})
		})
	})
}

func (s *desktop) conversation(c *ui.Context, p palette, t domain.Thread, found bool) {
	if !found {
		if s.project == "" {
			s.empty(c, p, s.tr("Open a local project"),
				s.tr("Choose a local folder or Git repository. Git projects get an isolated worktree per session."),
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
	_, hasActive := s.active(t.ID)

	// Reserve clean bottom scroll inset so the newest message rests above the
	// floating frosted-glass composer while older content scrolls transparently
	// right behind the composer and floating jump-to-bottom pill.
	bottomInset := float32(28)
	if t.TaskID == "" {
		bottomInset = 156
		if len(view.attachments) > 0 {
			bottomInset += 68
		}
	}
	if len(s.snapshot.Approvals) > 0 {
		bottomInset += 220
	}

	ui.Column(c.Key(t.ID + "/conversation")).Grow(1).Fill().MinHeight(0).MinWidth(0).Background(p.Canvas).Children(func() {
		if len(view.history) == 0 && len(queued) == 0 && !hasActive {
			s.welcomeCanvas(c, p, t, view, bottomInset)
		} else {
			s.timeline(c, p, t, view, queued, bottomInset)
		}

		// Floating transparent pass-through bottom dock: messages scroll visibly
		// behind the empty gutters, around the jump-to-bottom pill, and through
		// the frosted-glass composer card.
		ui.Column(c.Key(t.ID + "/bottom-dock")).Absolute().Bottom(0).Left(0).Right(0).
			PassThrough().Children(func() {
			if len(view.history) > 0 && !view.list.AtEnd() {
				jumpLabel := s.tr("Scroll to bottom")
				if len(queued) > 0 {
					jumpLabel = fmt.Sprintf("%s · %d %s", jumpLabel, len(queued), s.tr("queued short"))
				}
				pillShadow := ui.RGBA(15, 23, 42, 0.08)
				pillTint := ui.RGBA(255, 255, 255, 0.78)
				pillHoverTint := ui.RGBA(255, 255, 255, 0.92)
				pillBorder := ui.RGBA(15, 23, 42, 0.10)
				if p.Dark {
					pillShadow = ui.RGBA(0, 0, 0, 0.34)
					pillTint = p.SurfaceRaised.Alpha(0.74)
					pillHoverTint = p.SurfaceRaised.Alpha(0.88)
					pillBorder = p.BorderStrong
				}
				ui.Row(c).FillWidth().Justify(ui.Center).Padding(0, 22, 10, 22).PassThrough().Children(func() {
					jb := ui.ButtonBase(c.Key("jump-latest")).Label(jumpLabel).
						Radius(999).Material(glass.Blur{Radius: 14}).
						Border(1, pillBorder).Shadow(0, 4, 14, 0, pillShadow).
						Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					tint := pillTint
					if jb.Hovered() || jb.Pressed() {
						tint = pillHoverTint
					}
					jb.Children(func() {
						ui.Row(c).Height(30).Padding(0, 13).Gap(5).Radius(999).AlignItems(ui.Center).
							Background(tint).Children(func() {
							ui.Icon(c, lucide.ChevronDown()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
							ui.Text(c, jumpLabel).FontSize(12).FontWeight(520).TextColor(p.Text).SingleLine()
						})
					}).OnClick(view.list.ScrollToEnd)
				})
			}

			if len(s.snapshot.Approvals) > 0 {
				ui.Scroll(c.Key("approvals")).MaxHeight(250).FillWidth().Shrink(0).PassThrough().Children(func() {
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

			s.composer(c, p, t, state, view)
		})
	})
}

func (s *desktop) welcomeCanvas(c *ui.Context, p palette, t domain.Thread, v *sessionView, bottomInset float32) {
	proj := s.projectFor(t.ProjectID)
	effModel := s.effectiveThreadModel(t)
	modelLabel := displayModelName(s, t.Runtime, t.Model, s.runtimeSettings.ConfigFor(t.Runtime).Model)
	effEffort := s.effectiveThreadEffort(t)
	ui.Column(c).Grow(1).MinHeight(0).FillWidth().Center().Padding(28, 22, bottomInset+20, 22).Children(func() {
		ui.Column(c).MaxWidth(600).FillWidth().Gap(16).AlignItems(ui.Center).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
				projectBadge(c, proj, p.Dark, 38)
				ui.Box(c).Width(1).Height(22).Background(p.Border)
				ui.Box(c).Size(38, 38).Radius(10).Center().Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
					modelLogo(c, t.Runtime, effModel, 22)
				})
			})

			ui.Column(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("What are we working on?")).FontSize(24).FontWeight(650).TextColor(p.Text).TextAlign(ui.Center)
				ui.Text(c, s.tr("Describe the change and how to verify it.")).FontSize(13.5).TextColor(p.TextMuted).TextAlign(ui.Center)
			})

			ui.Row(c).Wrap().Justify(ui.Center).Gap(8).AlignItems(ui.Center).Children(func() {
				if t.Branch != "" {
					display.Tag(c, t.Branch, display.TagProps{Icon: lucide.GitBranch(), Variant: display.TagOutlined, Size: ltheme.Middle})
				} else {
					display.Tag(c, s.tr("Local folder"), display.TagProps{Icon: lucide.Folder(), Variant: display.TagOutlined, Size: ltheme.Middle})
				}
				ui.Row(c).Height(24).Padding(0, 8).Gap(6).Radius(6).AlignItems(ui.Center).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					modelLogo(c, t.Runtime, effModel, 13)
					ui.Text(c, modelLabel).FontSize(11.5).FontWeight(520).TextColor(p.Text).SingleLine()
				})
				if t.Role != "reviewer" && effEffort != domain.EffortDefault {
					effBg, effBorder, effFg := p.AccentSurface, p.Accent.Alpha(0.32), p.Accent
					if effEffort == domain.EffortUltra {
						uc := ultraAccentColor(p.Dark)
						effBg, effBorder, effFg = uc.Alpha(0.14), uc.Alpha(0.40), uc
					}
					ui.Row(c).Height(24).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).
						Background(effBg).Border(1, effBorder).Children(func() {
						ui.Icon(c, lucide.Lightbulb()).FontSize(12).TextColor(effFg).Shrink(0)
						ui.Text(c, s.effortLabel(effEffort)).FontSize(11).FontWeight(580).TextColor(effFg).SingleLine()
					})
				}
				if t.Role != "reviewer" {
					s.permissionModeBadge(c, p, s.effectiveThreadMode(t))
				}
				if t.Worktree != "" {
					ui.Row(c).Height(24).Padding(0, 4, 0, 8).Gap(4).Radius(6).AlignItems(ui.Center).
						Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, t.Worktree).Font("monospace").FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(210)
						action.CopyButton(c.Key("welcome-copy-wt"), t.Worktree, action.CopyButtonProps{Size: ltheme.Small})
					})
				}
			})

			if t.TaskID == "" {
				starters := []struct{ key, title, prompt string }{
					{"starter-arch", s.tr("Map the repository"), s.tr("Inspect this repository structure, build setup, and key entry points, then summarize how it works.")},
					{"starter-diff", s.tr("Review local changes"), s.tr("Inspect the current git status and recent commits, and highlight anything that needs attention.")},
					{"starter-test", s.tr("Run tests & fix issues"), s.tr("Run the test suite, report any failures with root causes, and propose minimal fixes.")},
				}
				ui.Row(c).Wrap().Justify(ui.Center).Gap(8).FillWidth().Margin(6, 0, 0, 0).Children(func() {
					for _, st := range starters {
						item := st
						card := layout.Block(c.Key(item.key), layout.BlockProps{
							Variant:   layout.BlockOutlined,
							Clickable: true,
						}).Width(186).Padding(10, 12).Gap(4).Radius(10)
						card.Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Icon(c, lucide.Sparkles()).FontSize(13).TextColor(p.Accent).Shrink(0)
								ui.Text(c, item.title).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…")
							})
							ui.Text(c, item.prompt).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted).MaxLines(2).Ellipsis("…")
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
	rows := s.buildTimelineRows(t.ID, v.history)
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
				ui.Row(c).FillWidth().Justify(ui.Center).Padding(0, 0, 4, 0).Children(func() {
					lobeBtn(c, p, "load-older", s.tr("Load earlier messages"), btnOpts{
						Variant: action.Filled,
						Size:    ltheme.Small,
						Loading: v.fetching,
					}).Radius(999).OnClick(func() { s.history(t.ID, v) })
				})
				return
			}
			idx := i - offset
			if hasQueue && idx == len(rows) {
				s.queuedStack(c, p, t, v, queued)
				return
			}
			row := rows[idx]
			switch row.kind {
			case timelineRowWorkHeader:
				s.workHeaderRow(c, p, t, v, row)
			case timelineRowLiveStatus:
				s.liveStatusRow(c, p, t, v, row)
			case timelineRowToolGroup:
				s.toolGroup(c, p, v, row.tools)
			case timelineRowSubagentGroup:
				s.subagentGroup(c, p, t, v, row.tools)
			default:
				s.entry(c, p, t, v, row.entry, row.forceHeader)
			}
		})
	}).Grow(1).MinHeight(0).Fill().Padding(18, 22, bottomInset, 22).Gap(16).Label(s.tr("Conversation"))
}

type timelineRowKind int

const (
	timelineRowEntry timelineRowKind = iota
	timelineRowToolGroup
	timelineRowSubagentGroup
	timelineRowWorkHeader
	timelineRowLiveStatus
)

type timelineRow struct {
	kind        timelineRowKind
	key         string
	runID       string
	entry       domain.Entry
	tools       []domain.Entry
	folded      []timelineRow
	isLive      bool
	forceHeader bool
	startedAt   time.Time
	duration    time.Duration
}

func (s *desktop) buildTimelineRows(threadID string, history []domain.Entry) []timelineRow {
	var raw []timelineRow
	for _, e := range history {
		if e.Kind == "usage" || (e.Kind == "result" && e.Status == string(domain.Completed) && e.Text == "") {
			continue
		}
		if (e.Kind == "assistant" || e.Kind == "reasoning") && strings.TrimSpace(e.Text) == "" {
			continue
		}
		if e.Kind == "input" && e.RunID != "" {
			if r, ok := s.run(e.RunID); ok && (r.State == domain.Queued || (r.State == domain.Cancelled && r.Kind == "agent" && r.TaskID == "")) {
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
		if e.Kind == "tool" && e.RunID != "" && len(raw) > 0 {
			prev := &raw[len(raw)-1]
			if prev.kind == timelineRowToolGroup && prev.runID == e.RunID {
				prev.tools = append(prev.tools, e)
				continue
			}
		}
		if e.Kind == "tool" {
			raw = append(raw, timelineRow{
				kind:  timelineRowToolGroup,
				key:   e.ID,
				runID: e.RunID,
				tools: []domain.Entry{e},
			})
			continue
		}
		raw = append(raw, timelineRow{
			kind:  timelineRowEntry,
			key:   e.ID,
			runID: e.RunID,
			entry: e,
		})
	}

	out := make([]timelineRow, 0, len(raw)+4)
	activeRun, hasActive := s.active(threadID)
	emittedActive := false
	for i := 0; i < len(raw); {
		item := raw[i]
		if item.runID == "" {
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
		body := span[startIdx:]
		startedAt, duration, isLive := s.runWorkTiming(runID, history)

		if isLive {
			// Active turn: show live ticking header + hairline divider at top,
			// anchor the live agent status + speed indicator directly beneath
			// the divider, and stream tool calls / assistant output below it.
			if hasActive && runID == activeRun.ID {
				emittedActive = true
			}
			out = append(out, timelineRow{
				kind:      timelineRowWorkHeader,
				key:       "work-hdr/" + runID,
				runID:     runID,
				isLive:    true,
				startedAt: startedAt,
			})
			out = append(out, timelineRow{
				kind:   timelineRowLiveStatus,
				key:    "live-status/" + runID,
				runID:  runID,
				isLive: true,
			})
			out = append(out, body...)
			continue
		}

		if len(body) == 0 {
			continue
		}

		// Preserve any user-authored steering messages inline; never hide them inside a collapsed work group.
		hasSteer := false
		for _, b := range body {
			if b.kind == timelineRowEntry && b.entry.Kind == "steer" {
				hasSteer = true
				break
			}
		}
		if hasSteer {
			out = append(out, timelineRow{
				kind:     timelineRowWorkHeader,
				key:      "work-hdr/" + runID,
				runID:    runID,
				duration: duration,
			})
			out = append(out, body...)
			continue
		}

		// Split trailing result alerts (interrupted/failed) from turn work/output.
		tailResultStart := len(body)
		for tailResultStart > 0 && body[tailResultStart-1].kind == timelineRowEntry && body[tailResultStart-1].entry.Kind == "result" {
			tailResultStart--
		}
		workAndReply := body[:tailResultStart]
		trailingResults := body[tailResultStart:]

		// Keep the final assistant output cleanly visible below the hairline divider
		// and fold ONLY intermediate steps (reasoning, tool calls, earlier preambles).
		// Also recover legacy AGY/Claude turns whose updated assistant entry retained
		// an earlier Seq than its tool calls so final output is never folded away.
		var folded []timelineRow
		var finalReplies []timelineRow
		if len(workAndReply) > 0 {
			trailStart := len(workAndReply)
			for trailStart > 0 && workAndReply[trailStart-1].kind == timelineRowEntry && workAndReply[trailStart-1].entry.Kind == "assistant" {
				trailStart--
			}
			if trailStart < len(workAndReply) {
				if trailStart > 0 {
					folded = append([]timelineRow(nil), workAndReply[:trailStart]...)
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
					folded = make([]timelineRow, 0, len(workAndReply)-1)
					folded = append(folded, workAndReply[:lastAsstIdx]...)
					folded = append(folded, workAndReply[lastAsstIdx+1:]...)
				} else {
					// Ended on tools/reasoning without any assistant reply (e.g., interrupted mid-tool).
					folded = append([]timelineRow(nil), workAndReply...)
				}
			}
		}

		out = append(out, timelineRow{
			kind:     timelineRowWorkHeader,
			key:      "work-hdr/" + runID,
			runID:    runID,
			folded:   folded,
			duration: duration,
		})
		out = append(out, finalReplies...)
		out = append(out, trailingResults...)
	}
	if hasActive && !emittedActive {
		start := activeRun.StartedAt
		if start.IsZero() {
			start = activeRun.CreatedAt
		}
		if activeRun.State != domain.NeedsReconcile {
			out = append(out, timelineRow{
				kind:      timelineRowWorkHeader,
				key:       "work-hdr/" + activeRun.ID,
				runID:     activeRun.ID,
				isLive:    true,
				startedAt: start,
			})
		}
		out = append(out, timelineRow{
			kind:   timelineRowLiveStatus,
			key:    "live-status/" + activeRun.ID,
			runID:  activeRun.ID,
			isLive: true,
		})
	}
	return out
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

// workHeaderRow renders the Codex × Synara turn-work status header and full-width
// hairline divider ("已工作 56 秒" / "正在工作 12 秒" + 1px divider). For settled turns
// with intermediate reasoning, tools, or preambles, clicking the label smoothly expands
// the folded work directly above the divider.
func (s *desktop) workHeaderRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	dividerCol := p.BorderSubtle
	if p.Dark {
		dividerCol = p.Border.Alpha(0.75)
	}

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
		ui.Column(c.Key(row.key)).FillWidth().Padding(2, 0, 0, 0).Children(func() {
			ui.Row(c).FillWidth().Padding(0, 0, 8, 0).AlignItems(ui.Center).Children(func() {
				ui.Text(c, lbl).FontSize(13).FontWeight(450).FontFeatures("tnum").
					TextColor(p.TextMuted).SingleLine()
			})
			ui.Box(c).FillWidth().Height(1).Background(dividerCol)
		})
		return
	}

	lbl := s.workHeaderLabel(row.duration, false)
	if len(row.folded) == 0 {
		ui.Column(c.Key(row.key)).FillWidth().Padding(2, 0, 0, 0).Children(func() {
			ui.Row(c).FillWidth().Padding(0, 0, 8, 0).AlignItems(ui.Center).Children(func() {
				ui.Text(c, lbl).FontSize(13).FontWeight(450).FontFeatures("tnum").
					TextColor(p.TextMuted).SingleLine()
			})
			ui.Box(c).FillWidth().Height(1).Background(dividerCol)
		})
		return
	}

	ui.Column(c.Key(row.key)).FillWidth().Padding(2, 0, 0, 0).Children(func() {
		acc := ui.AccordionBase(c.Key(row.key + "/acc"))
		openPtr := syncDisclosureState(acc.Root, v.expanded, row.key)
		open := *openPtr
		acc.Root.FillWidth().Children(func() {
			sec := acc.Item(openPtr)
			prog := sec.Progress()

			tr := sec.Trigger.AlignSelf(ui.Start).Padding(0, 4, 8, 0).Gap(5).
				AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
			fg := p.TextMuted
			if tr.Hovered() || open {
				fg = p.Text
			}
			chevTarget := float32(0.55)
			if tr.Hovered() || open {
				chevTarget = 0.95
			}
			chevOp := tr.Animate("chev-op", chevTarget, 140*time.Millisecond)
			subCount := countSubagentsInRows(row.folded)
			tr.Children(func() {
				ui.Text(c, lbl).FontSize(13).FontWeight(450).FontFeatures("tnum").
					TextColor(fg).SingleLine()
				if subCount > 0 {
					subLbl := fmt.Sprintf("%d %s", subCount, s.tr("subagents"))
					if !s.isZH() && subCount == 1 {
						subLbl = "1 subagent"
					}
					ui.Row(c).Height(19).Padding(0, 6).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(p.AccentSurface.Alpha(0.70)).Border(1, p.Accent.Alpha(0.18)).Children(func() {
						ui.Icon(c, lucide.GitFork()).FontSize(10.5).TextColor(p.Accent).Shrink(0)
						ui.Text(c, subLbl).FontSize(10.5).FontWeight(540).TextColor(p.Accent).SingleLine()
					})
				}
				ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).
					Shrink(0).Opacity(chevOp).Rotate(90 * prog)
			})

			panel := sec.Panel(func() {
				ui.Column(c).FillWidth().Gap(10).Padding(2, 0, 12, 0).Children(func() {
					for _, sub := range row.folded {
						switch sub.kind {
						case timelineRowToolGroup:
							s.toolGroup(c, p, v, sub.tools)
						case timelineRowSubagentGroup:
							s.subagentGroup(c, p, t, v, sub.tools)
						case timelineRowEntry:
							if sub.entry.Kind == "reasoning" {
								s.reasoningEntry(c, p, t, v, sub.entry, false)
							} else if sub.entry.Kind == "assistant" {
								s.foldedPreambleEntry(c, p, t, sub.entry)
							} else {
								s.entry(c, p, t, v, sub.entry, false)
							}
						}
					}
				})
			})
			if panel != (ui.Element{}) {
				panel.Opacity(prog)
			}
		})
		ui.Box(c).FillWidth().Height(1).Background(dividerCol)
	})
}

func (s *desktop) liveStatusRow(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	liveUsage, hasLiveUsage := usageForRun(v.history, run.ID)
	ui.Row(c.Key(row.key)).FillWidth().Gap(8).AlignItems(ui.Center).Padding(0, 2).Children(func() {
		if run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling {
			feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
		} else {
			ui.Icon(c, lucide.TriangleAlert()).FontSize(14).TextColor(p.Warning).Shrink(0)
		}
		runtimeLogo(c, t.Runtime, 14)
		statusLine := runtimeName(t.Runtime) + " · " + s.state(run.State) + "…"
		if run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling {
			display.Text(c, statusLine, display.TextProps{
				FontSize: 12.5,
				Type:     display.TextSecondary,
				Rows:     1,
				Shiny:    true,
			})
		} else {
			ui.Text(c, statusLine).FontSize(12.5).TextColor(p.TextMuted).SingleLine()
		}

		ui.Spacer(c)

		if hasLiveUsage && (liveUsage.TokensPerSec > 0 || liveUsage.OutputTokens > 0) {
			livePill := ui.Row(c.Key("live-speed-"+run.ID)).Height(22).Padding(0, 8).Gap(5).Radius(7).
				AlignItems(ui.Center).Shrink(0).Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.28))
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
			livePill.Children(func() {
				ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(p.Success).Shrink(0)
				if animTPS > 0 {
					ui.Text(c, formatSpeedTPS(animTPS)).Font("monospace").FontFeatures("tnum").
						FontSize(11).FontWeight(600).TextColor(p.Success).SingleLine()
				}
				if animOut > 0 {
					if animTPS > 0 {
						ui.Text(c, "·").FontSize(10.5).TextColor(p.Success.Alpha(0.65)).SingleLine()
					}
					ui.Text(c, formatTokenCount(animOut)+" tok").Font("monospace").FontFeatures("tnum").
						FontSize(10.5).TextColor(p.Success.Alpha(0.9)).SingleLine()
				}
			})
			if tip := s.formatUsageTooltip(liveUsage); tip != "" {
				overlay.Tooltip(c, livePill, tip, overlay.TooltipProps{})
			}
			if liveUsage.ServiceTier != "" {
				s.speedTierBadge(c, p, domain.ServiceTier(liveUsage.ServiceTier))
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

func (s *desktop) foldedPreambleEntry(c *ui.Context, p palette, t domain.Thread, e domain.Entry) {
	body := strings.TrimSpace(e.Text)
	if body == "" {
		return
	}
	ui.Column(c.Key("folded-asst-"+e.ID)).FillWidth().Padding(2, 0, 2, 10).
		BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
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

	ui.Column(c.Key("queue-stack-col-"+t.ID)).FillWidth().AlignItems(ui.End).Gap(10).Children(func() {
		if v.queueCollapsed && len(queued) > 1 {
			summary := ui.ButtonBase(c.Key("queue-collapsed-summary")).Label(s.tr("Expand")).
				MaxWidth(580).Padding(9, 14).Radius(16).Gap(8).AlignItems(ui.Center).
				Background(bubbleBg).Border(1, dashedBorder).BorderStyle(ui.BorderDashed).
				Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
					Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
					Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
	ui.Column(c.Key("queued-item-"+r.ID)).FillWidth().AlignItems(ui.End).Gap(4).Children(func() {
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

		// Dashed rounded queued message bubble matching T3 Code
		ui.Column(c).MaxWidth(580).Gap(8).Padding(9, 14).Radius(18).
			Background(bubbleBg).Border(1, dashedBorder).BorderStyle(ui.BorderDashed).Children(func() {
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
				Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
				Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
				Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
	parts := make([]string, 0, 5)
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

func (s *desktop) history(id string, v *sessionView) {
	if v.fetching || len(v.history) == 0 {
		return
	}
	v.fetching = true
	before := v.history[0].Seq
	go func() {
		var result app.History
		err := s.client.Call(s.ctx, "history", "", app.HistoryParams{ThreadID: id, Before: before}, &result)
		s.post(func() {
			v.fetching = false
			if err != nil {
				s.notice = err.Error()
				return
			}
			v.paged, v.older = true, result.HasOlder
			v.merge(result.Entries, result.HasOlder)
			v.list.ScrollTo(0, ui.Start)
		})
	}()
}

func (s *desktop) entry(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry, forceHeader bool) {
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
			bubbleWrap := ui.Column(c.Key("user-wrap-"+e.ID)).AlignItems(ui.End).MaxWidth(580).Gap(0)
			bubbleWrap.Children(func() {
				bubble := ui.Column(c).Gap(6).MinWidth(0).MaxWidth(580).Padding(9, 14).Radius(18).
					Background(p.MessageSurface).Border(1, p.MessageBorder)
				if body == "" && len(e.Attachments) > 0 && (e.Title == "" || e.Title == "User") {
					bubble.Padding(6).Radius(14)
				}
				bubble.Children(func() {
					if e.Title != "User" && e.Title != "" {
						display.Tag(c, label, display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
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
		s.reasoningEntry(c, p, t, v, e, isRunActive)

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
		isStreaming := isRunActive && e.Status != "completed" && e.Status != "failed" && e.Status != "interrupted"
		showHeader := forceHeader || isFirstAssistantInRun(v.history, e)

		ui.Column(c.Key("asst-msg-"+e.ID)).Gap(6).Padding(1, 2).MinWidth(0).FillWidth().Children(func() {
			if showHeader {
				ui.Row(c).AlignItems(ui.Center).Gap(7).Children(func() {
					ui.Box(c).Size(19, 19).Radius(6).Center().Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						runtimeLogo(c, rt, 12.5)
					})
					ui.Text(c, headerName).FontSize(12).FontWeight(580).TextColor(p.TextMuted).SingleLine()
				})
			}

			mdEl := s.chatMarkdown(c, t, e.ID+"/md", e.Text, lmarkdown.MarkdownProps{
				Variant:               lmarkdown.Chat,
				FullFeaturedCodeBlock: true,
				Animated:              isStreaming,
				Smoothing:             lmarkdown.Balanced,
				Granularity:           lmarkdown.ByChar,
			})
			revealed := !isStreaming && lmarkdown.Revealed(mdEl)

			m, hasUsage := usageForAssistant(v.history, e)
			showUsage := hasUsage && (m.TokensPerSec > 0 || m.TotalTokens > 0 || m.OutputTokens > 0)
			if revealed && showUsage {
				ui.Row(c.Key(e.ID+"/footer")).AlignItems(ui.Center).Gap(8).Padding(1, 0, 0, 0).Children(func() {
					if m.TokensPerSec > 0 {
						ui.Row(c).AlignItems(ui.Center).Gap(4).Children(func() {
							icCol := p.IconMuted
							spdCol := p.TextMuted
							if isRunActive {
								icCol = p.Success
								spdCol = p.Success
							}
							ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(icCol).Shrink(0)
							ui.Text(c, formatSpeedTPS(m.TokensPerSec)).Font("monospace").FontFeatures("tnum").
								FontSize(11).FontWeight(560).TextColor(spdCol).SingleLine()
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
						ui.Text(c, strings.Join(parts, " · ")).Font("monospace").FontFeatures("tnum").
							FontSize(11).TextColor(p.TextSubtle).SingleLine()
					}
					if m.ServiceTier != "" {
						s.speedTierBadge(c, p, domain.ServiceTier(m.ServiceTier))
					}
				})
			}
		})

	case "result":
		s.resultNotice(c, p, e)

	case "usage":
		if m, ok := domain.ParseUsage(e.Text); ok {
			ui.Row(c).AlignItems(ui.Center).Gap(8).Padding(0, 2).Children(func() {
				if m.TokensPerSec > 0 {
					ui.Row(c).AlignItems(ui.Center).Gap(4).Children(func() {
						ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(p.Success).Shrink(0)
						ui.Text(c, formatSpeedTPS(m.TokensPerSec)).Font("monospace").FontFeatures("tnum").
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
					ui.Text(c, strings.Join(parts, " · ")).Font("monospace").FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine()
				}
				if m.ServiceTier != "" {
					s.speedTierBadge(c, p, domain.ServiceTier(m.ServiceTier))
				}
			})
		} else {
			ui.Text(c, s.tr(e.Title)+"  "+e.Text).FontSize(11.5).Font("monospace").TextColor(p.TextSubtle)
		}

	case "steer":
		ui.Column(c.Key("steer-"+e.ID)).FillWidth().AlignItems(ui.End).Gap(4).Children(func() {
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
		ui.Row(c.Key("handoff-"+e.ID)).FillWidth().AlignItems(ui.Center).Gap(10).Padding(4, 0).Children(func() {
			ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle)
			ui.Row(c).Height(26).Padding(0, 10).Gap(6).Radius(999).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				if fromRT != "" {
					runtimeLogo(c, fromRT, 12)
					ui.Text(c, runtimeName(fromRT)).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
					ui.Icon(c, lucide.ArrowRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
				}
				if toRT != "" {
					runtimeLogo(c, toRT, 12)
					ui.Text(c, runtimeName(toRT)).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine()
				}
				ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle).SingleLine()
				ui.Text(c, note).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
			})
			ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle)
		})

	case "task":
		s.taskTimelineCard(c, p, t, e)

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

func (s *desktop) resultNotice(c *ui.Context, p palette, e domain.Entry) {
	state := domain.State(e.Status)
	title := s.state(state)
	detail := strings.TrimSpace(s.tr(strings.TrimSpace(e.Text)))
	detail = strings.TrimRight(detail, "。.")

	iconSVG := lucide.Info()
	accent := p.TextMuted
	bg := p.Surface
	border := p.BorderSubtle
	switch state {
	case domain.Failed:
		iconSVG = lucide.CircleAlert()
		accent = p.Danger
		bg = p.DangerSurface.Alpha(0.50)
		border = p.Danger.Alpha(0.22)
	case domain.Interrupted, domain.NeedsReconcile:
		iconSVG = lucide.CircleStop()
		accent = p.Warning
		bg = p.WarningSurface.Alpha(0.45)
		border = p.Warning.Alpha(0.20)
	case domain.Cancelled:
		iconSVG = lucide.CircleSlash()
		accent = p.TextMuted
		bg = p.Surface
		border = p.BorderSubtle
	case domain.Completed:
		iconSVG = lucide.CircleCheck()
		accent = p.Success
		bg = p.SuccessSurface.Alpha(0.48)
		border = p.Success.Alpha(0.22)
	}

	titleCol := p.Text
	if state == domain.Failed {
		titleCol = p.Danger
	}

	isMultiLine := strings.Contains(detail, "\n") || resultDisplayWidth(detail) > 68
	if !isMultiLine {
		ui.Row(c.Key("result-"+e.ID)).AlignSelf(ui.Start).MaxWidth(680).MinHeight(26).
			Padding(3, 10).Gap(6).Radius(7).AlignItems(ui.Center).
			Background(bg).Border(1, border).Children(func() {
			ui.Icon(c, iconSVG).FontSize(12.5).TextColor(accent).Shrink(0)
			ui.Text(c, title).FontSize(12).FontWeight(580).TextColor(titleCol).SingleLine().Shrink(0)
			if detail != "" && detail != title {
				ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				ui.Text(c, detail).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0).Selectable()
			}
		})
		return
	}

	card := ui.Column(c.Key("result-"+e.ID)).AlignSelf(ui.Start).MaxWidth(640).
		Padding(8, 11).Gap(5).Radius(9).Background(bg).Border(1, border)
	card.Children(func() {
		ui.Row(c).FillWidth().Height(20).Gap(6).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, iconSVG).FontSize(12.5).TextColor(accent).Shrink(0)
			ui.Text(c, title).FontSize(12).FontWeight(600).TextColor(titleCol).SingleLine()
			ui.Spacer(c)
			showCopy := card.Hovered() || card.FocusWithin()
			copyOp := card.Animate("err-copy-op", boolToF32(showCopy), 130*time.Millisecond)
			cp := ui.Box(c).Opacity(copyOp)
			if !showCopy {
				cp.PassThrough()
			}
			cp.Children(func() {
				action.CopyButton(c.Key("copy-res-"+e.ID), detail, action.CopyButtonProps{Size: ltheme.Small})
			})
		})
		ui.Scroll(c.Key("result-body-"+e.ID)).MaxHeight(140).FillWidth().Children(func() {
			ui.Text(c, detail).FontSize(12).LineHeight(1.48).TextColor(p.TextMuted).Selectable()
		})
	})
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

func (s *desktop) composer(c *ui.Context, p palette, t domain.Thread, state domain.State, v *sessionView) {
	if t.TaskID != "" {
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
	fallbackModel := s.runtimeSettings.ConfigFor(t.Runtime).Model
	usageMetrics, hasUsage := latestUsageMetrics(v.history)

	if s.speedPopOpen {
		s.modelPopOpen = false
		s.effortPopOpen = true
		s.quickSpeedMenuOpen = true
		s.speedPopOpen = false
	}

	ui.Column(c).Padding(4, 22, 18, 22).Shrink(0).PassThrough().Children(func() {
		chatLanePassThrough(c, func() {
			card := ui.Column(c.Key("composer-card-"+t.ID)).FillWidth().Radius(20).
				Material(glass.Blur{Radius: 18}).Transition(uiButtonTransition)
			dragOver := s.handleComposerDrop(card, &v.attachments)
			focused := card.FocusWithin()
			cardTint := ui.RGBA(246, 248, 251, 0.72)
			borderCol := ui.RGBA(15, 23, 42, 0.10)
			shadowCol := ui.RGBA(15, 23, 42, 0.08)
			rimCol := ui.RGBA(255, 255, 255, 0.70)
			if p.Dark {
				cardTint = p.Surface.Alpha(0.72)
				borderCol = p.BorderStrong.Alpha(0.75)
				shadowCol = ui.RGBA(0, 0, 0, 0.36)
				rimCol = ui.RGBA(255, 255, 255, 0.08)
			}
			if dragOver {
				borderCol = p.Accent
				shadowCol = p.Accent.Alpha(0.22)
			} else if focused {
				if p.Dark {
					cardTint = p.SurfaceRaised.Alpha(0.84)
					shadowCol = ui.RGBA(0, 0, 0, 0.44)
				} else {
					cardTint = ui.RGBA(255, 255, 255, 0.84)
					shadowCol = ui.RGBA(15, 23, 42, 0.11)
				}
				borderCol = p.Accent.Alpha(0.50)
			}
			card.Border(1, borderCol).Shadow(0, 6, 22, 0, shadowCol).InsetShadow(0, 1, 0, 0, rimCol)

			card.Children(func() {
				// Non-absolute frosted tint wraps inner content so text and buttons paint crisp on top of the blur.
				ui.Column(c).FillWidth().Radius(20).Background(cardTint).Gap(8).Padding(12, 14, 10, 14).Children(func() {
					s.composerAttachmentsStrip(c, p, "sess-"+t.ID, &v.attachments)
					ui.TextAreaBase(c.Key("compose-"+t.ID), &v.draft).
						Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 0).
						FontSize(14).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
						OnChange(func() { s.changeDraft(t.ID) }).
						OnPaste(func(pasted string) bool {
							return s.handleComposerPaste(c, &v.attachments, pasted)
						}).
						OnTextKey(func(key ui.TextKey) bool {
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
							if (text == "" && len(v.attachments) == 0) || len(text) > app.MaxInput {
								return true
							}
							v.draft, v.editingDraft = text, true
							s.send(t.ID)
							return true
						})

					ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					// Attach image button (supports Cmd+V paste, drag-and-drop, and file dialog)
					attachBtn := ui.ButtonBase(c.Key("composer-attach-"+t.ID)).Label(s.tr("Attach images")).
						Size(26, 26).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					if attachBtn.Hovered() {
						attachBtn.Background(p.SurfaceHover)
					}
					attachBtn.Children(func() {
						ui.Icon(c, lucide.ImagePlus()).FontSize(14.5).TextColor(p.IconMuted)
					}).OnClick(func() {
						s.openImageAttachmentPicker(&v.attachments)
					})
					overlay.Tooltip(c, attachBtn, s.tr("Attach images (or paste with Cmd+V)"), overlay.TooltipProps{})

					// Idle token speed & usage summary on left
					if !running && hasUsage {
						pill := ui.Row(c.Key("composer-usage-"+t.ID)).Height(24).Padding(0, 6).Gap(5).Radius(6).
							AlignItems(ui.Center).Shrink(0)
						pill.Children(func() {
							if usageMetrics.TokensPerSec > 0 {
								ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, formatSpeedTPS(usageMetrics.TokensPerSec)).Font("monospace").FontFeatures("tnum").
									FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
								if usageMetrics.TotalTokens > 0 {
									ui.Text(c, "·").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									ui.Text(c, formatTokenCount(usageMetrics.TotalTokens)).Font("monospace").FontFeatures("tnum").
										FontSize(11).TextColor(p.TextSubtle).SingleLine()
								}
							} else if usageMetrics.TotalTokens > 0 {
								ui.Text(c, formatTokenCount(usageMetrics.TotalTokens)+" tok").Font("monospace").FontFeatures("tnum").
									FontSize(11).TextColor(p.TextSubtle).SingleLine()
							}
						})
						if tip := s.formatUsageTooltip(usageMetrics); tip != "" {
							overlay.Tooltip(c, pill, tip, overlay.TooltipProps{})
						}
					}

					ui.Spacer(c)

					// Fused Codex-style single capsule ([Logo] Model Effort ⌄) opening Quick Slider Card -> 2-Pane Picker
					// Mid-session agent switching is enabled for normal sessions; switching agents
					// seamlessly converts the current session history into the target agent's session.
					if t.Role != "reviewer" {
						s.composerModelPopover(c, p, composerPickerOpts{
							Key:            "composer-model-" + t.ID,
							AllowSwitchRT:  t.TaskID == "",
							RuntimeID:      t.Runtime,
							Model:          t.Model,
							FallbackModel:  fallbackModel,
							Effort:         s.effectiveThreadEffort(t),
							SpeedTier:      s.effectiveThreadSpeed(t),
							PermissionMode: s.effectiveThreadMode(t),
							Disabled:       !s.connected || running,
							QuickOpen:      &s.effortPopOpen,
							FullOpen:       &s.modelPopOpen,
							OnSelectModel: func(chosenRT string, chosen string) {
								var rtPtr *string
								var effPtr *domain.EffortLevel
								var tierPtr *domain.ServiceTier
								m := chosen
								if chosenRT != "" && chosenRT != t.Runtime {
									rt := chosenRT
									rtPtr = &rt
									if t.Effort != domain.EffortDefault {
										nextLevels := s.pickerEffortsForModel(rt, m)
										if !slices.Contains(nextLevels, domain.NormalizeEffortLevel(t.Effort)) {
											def := domain.EffortDefault
											effPtr = &def
										}
									}
									if rt != "codex" && t.ServiceTier != domain.TierDefault {
										defTier := domain.TierDefault
										tierPtr = &defTier
									}
								}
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
							OnSelectMode: func(next domain.PermissionMode) {
								s.setThreadMode(t.ID, next)
							},
						})
					} else {
						shown := displayModelName(s, t.Runtime, t.Model, fallbackModel)
						ui.Row(c).Height(26).Padding(0, 8).Gap(6).Radius(7).AlignItems(ui.Center).
							Background(p.SurfaceHover).Shrink(0).Children(func() {
							modelLogo(c, t.Runtime, shown, 14)
							ui.Text(c, shown).FontSize(12).FontWeight(520).
								TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(164)
						})
					}

					hasTextDraft := strings.TrimSpace(v.draft) != ""
					hasDraft := hasTextDraft || len(v.attachments) > 0
					validDraft := hasDraft && len(v.draft) <= app.MaxInput
					validSteer := hasTextDraft && len(v.draft) <= app.MaxInput
					canStop := running && activeRun.State != domain.NeedsReconcile
					stopping := activeRun.State == domain.Cancelling

					// Composer bottom-right action cluster (T3 Code × Synara):
					// - Running + empty draft: the primary circular slot IS the crisp Stop button!
					// - Running + draft typed: compact Steer (Codex) + compact Stop + primary Queue/Send button!
					// - Idle: primary circular Send button.
					if canStop && !hasDraft {
						stopBtn := ui.ButtonBase(c.Key("stop-run-primary")).Label(s.tr("Stop generation")).Disabled(stopping).
							Size(32, 32).Radius(16).Center().Shrink(0).Transition(uiButtonTransition)
						if stopping {
							stopBtn.Background(p.Primary.Alpha(0.45)).TextColor(p.PrimaryFg).Cursor(ui.CursorNotAllowed)
						} else {
							bg := p.Primary
							if stopBtn.Pressed() {
								bg = p.Danger.Mix(ui.RGB(0, 0, 0), 0.12)
							} else if stopBtn.Hovered() {
								bg = p.Danger
							}
							stopBtn.Background(bg).TextColor(p.PrimaryFg).Cursor(ui.CursorPointer)
						}
						stopBtn.Children(func() {
							if stopping {
								spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(15).TextColor(p.PrimaryFg)
								spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
							} else {
								// Crisp solid rounded stop square matching Synara & Codex
								fg := p.PrimaryFg
								if stopBtn.Hovered() || stopBtn.Pressed() {
									fg = ui.RGB(255, 255, 255)
								}
								ui.Box(c).Size(10, 10).Radius(2.5).Background(fg)
							}
						}).OnClick(func() { s.changeRun("run.cancel", activeRun.ID) })
						overlay.Tooltip(c, stopBtn, s.tr("Stop generation"), overlay.TooltipProps{})
					} else {
						if canStop {
							if canSteer {
								steerDisabled := !s.connected || v.sending || !validSteer
								steerBtn := ui.ButtonBase(c.Key("steer-run")).Label(s.tr("Steer now")).
									Disabled(steerDisabled).
									Height(28).Padding(0, 9).Gap(4).Radius(14).AlignItems(ui.Center).Shrink(0).
									Background(p.SurfaceHover).Border(1, p.Border).
									Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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
								Size(30, 30).Radius(15).Center().Shrink(0).Transition(uiButtonTransition)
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

						sendBtn := ui.ButtonBase(c.Key("send-message")).Label(label).Disabled(disabled).
							Size(32, 32).Radius(16).Center().Shrink(0).Transition(uiButtonTransition)
						if disabled {
							sendBtn.Background(p.Primary.Alpha(0.32)).TextColor(p.PrimaryFg).Cursor(ui.CursorNotAllowed)
						} else {
							bg := p.Primary
							if sendBtn.Pressed() {
								bg = p.PrimaryPressed
							} else if sendBtn.Hovered() {
								bg = p.PrimaryHover
							}
							sendBtn.Background(bg).TextColor(p.PrimaryFg).Cursor(ui.CursorPointer)
						}
						sendBtn.Children(func() {
							if v.sending {
								spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(15)
								spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
							} else {
								ui.Icon(c, lucide.ArrowUp()).FontSize(16)
							}
						}).OnClick(func() { s.send(t.ID) })
						overlay.Tooltip(c, sendBtn, label, overlay.TooltipProps{Hotkey: "enter"})
					}
				})
				})
			})
		})
	})
}

func (s *desktop) approval(c *ui.Context, p palette, a domain.Approval) {
	methodLabel := s.tr("Shell")
	if a.Method == "item/fileChange/requestApproval" {
		methodLabel = s.tr("File changes")
	}
	ui.Column(c.Key(a.ID)).FillWidth().Padding(12, 14).Radius(12).Gap(10).
		Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.35)).Children(func() {
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, lucide.Shield()).FontSize(16).TextColor(p.Warning).Shrink(0)
			ui.Text(c, s.tr("Approval required")).FontSize(13.5).FontWeight(640).TextColor(p.Text)
			display.Tag(c, methodLabel, display.TagProps{Color: display.TagWarning, Size: ltheme.Small, Round: true})
			ui.Spacer(c)
			ui.Text(c, a.ExpiresAt.Local().Format("15:04:05")).Font("monospace").FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted)
		})

		ui.Column(c).FillWidth().Padding(8, 10).Radius(8).Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
			ui.Text(c, a.Summary).Font("monospace").FontSize(12).LineHeight(1.45).TextColor(p.Text).Selectable()
		})

		if a.Method == "item/fileChange/requestApproval" {
			for _, entry := range s.session(a.ThreadID).history {
				if entry.ID == a.RunID+"/"+a.ItemID && entry.Text != "" {
					ui.Scroll(c.Key("proposed-diff-"+a.ID)).MaxHeight(120).FillWidth().Radius(8).
						Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
						code.Highlighter(c.Key("approval-hl-"+a.ID), entry.Text, code.HighlighterProps{
							Language: "diff",
							Variant:  code.Borderless,
							Wrap:     true,
							NoCopy:   true,
							FontSize: 11.5,
						})
					})
					break
				}
			}
		}

		ui.Row(c).Gap(8).Justify(ui.End).Children(func() {
			lobeBtn(c, p, a.ID+"/decline", s.tr("Decline"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    lucide.X(),
			}).OnClick(func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "decline"}, nil, nil)
			})
			lobeBtn(c, p, a.ID+"/accept", s.tr("Allow once"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    lucide.Check(),
			}).OnClick(func() {
				s.call("approval.decide", app.ApprovalParams{ID: a.ID, Digest: a.Digest, Decision: "accept"}, nil, nil)
			})
		})
	})
}
