package ui

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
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
		v.older = v.older || hasOlder
	}
}

func (s *desktop) newSessionCanvas(c *ui.Context, p palette) {
	s.ensureSettingsInit()
	if len(s.snapshot.Projects) == 0 {
		s.empty(c, p, s.tr("Open a local project"),
			s.tr("Choose a Git project. Each session gets its own worktree."),
			s.tr("Open Git project"), s.pickProject)
		return
	}
	if s.project == "" {
		s.project = s.snapshot.Projects[0].ID
	}
	proj := s.projectFor(s.project)
	avail := s.availableRuntimes()
	shownModel := displayModelName(s, s.newRuntime, s.newModel, s.runtimeSettings.ConfigFor(s.newRuntime).Model)

	ui.Column(c.Key("new-session-canvas")).Grow(1).Fill().MinHeight(0).MinWidth(0).Background(p.Canvas).Children(func() {
		// Centered welcome hero + starter prompts (T3 Code & Cindy style)
		ui.Column(c).Grow(1).MinHeight(0).FillWidth().Center().Padding(28, 22).Children(func() {
			ui.Column(c).MaxWidth(620).FillWidth().Gap(16).AlignItems(ui.Center).Children(func() {
				ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
					projectMonogram(c, proj.Name, p.Dark, 38)
					ui.Box(c).Width(1).Height(22).Background(p.Border)
					ui.Box(c).Size(38, 38).Radius(10).Center().Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
						modelLogo(c, s.newRuntime, shownModel, 22)
					})
				})

				ui.Column(c).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, s.tr("Start a new session")).FontSize(24).FontWeight(650).TextColor(p.Text).TextAlign(ui.Center)
					ui.Text(c, s.tr("Pick a model and start typing. An isolated Git worktree will be created automatically.")).
						FontSize(13.5).TextColor(p.TextMuted).TextAlign(ui.Center)
				})

				ui.Row(c).Wrap().Justify(ui.Center).Gap(8).AlignItems(ui.Center).Children(func() {
					if proj.Branch != "" {
						display.Tag(c, proj.Branch, display.TagProps{Icon: lucide.GitBranch(), Variant: display.TagOutlined, Size: ltheme.Middle})
					}
					if proj.Path != "" {
						ui.Text(c, proj.Path).Font("monospace").FontSize(11).TextColor(p.TextSubtle).
							Padding(4, 9).Radius(6).Background(p.Surface).Border(1, p.BorderSubtle).
							SingleLine().Ellipsis("…").MaxWidth(280)
					}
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

				starters := []struct{ key, title, prompt string }{
					{"new-starter-arch", s.tr("Map the repository"), s.tr("Inspect this repository structure, build setup, and key entry points, then summarize how it works.")},
					{"new-starter-diff", s.tr("Review local changes"), s.tr("Inspect the current git status and recent commits, and highlight anything that needs attention.")},
					{"new-starter-test", s.tr("Run tests & fix issues"), s.tr("Run the test suite, report any failures with root causes, and propose minimal fixes.")},
				}
				ui.Row(c).Wrap().Justify(ui.Center).Gap(8).FillWidth().Margin(4, 0, 0, 0).Children(func() {
					for _, st := range starters {
						item := st
						card := layout.Block(c.Key(item.key), layout.BlockProps{
							Variant:   layout.BlockOutlined,
							Clickable: true,
						}).Width(192).Padding(10, 12).Gap(4).Radius(10)
						card.Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Icon(c, lucide.Sparkles()).FontSize(13).TextColor(p.Accent).Shrink(0)
								ui.Text(c, item.title).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…")
							})
							ui.Text(c, item.prompt).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted).MaxLines(2).Ellipsis("…")
						}).OnClick(func() {
							s.newDraft = item.prompt
							s.newDraftFocus = true
						})
					}
				})
			})
		})

		// Unified T3-Code / Cindy Composer Card
		ui.Column(c).Padding(4, 22, 20, 22).Shrink(0).Children(func() {
			chatLane(c, func() {
				card := ui.Column(c.Key("new-composer-card")).FillWidth().Gap(8).Padding(12, 14, 10, 14).Radius(16).
					Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 6, 22, 0, p.Shadow).Transition(uiButtonTransition)
				if card.FocusWithin() {
					card.BorderColor(p.Accent.Alpha(0.7))
				}
				card.Children(func() {
					in := ui.TextAreaBase(c.Key("new-compose-input"), &s.newDraft).
						Placeholder(s.tr("Describe what you want to build…")).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 2).
						FontSize(14).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
						OnTextKey(func(key ui.TextKey) bool {
							if key.Key != ui.KeyEnter || key.Mods != ui.Cmd || !s.connected || s.newSending || len(avail) == 0 {
								return false
							}
							text := key.Text()
							if strings.TrimSpace(text) == "" || len(text) > app.MaxInput {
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

					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						// 1. Project selector pill ([AK] Akivili ⌄)
						projItems := make([]overlay.MenuItem, 0, len(s.snapshot.Projects)+2)
						for _, pr := range s.snapshot.Projects {
							projItems = append(projItems, overlay.MenuItem{
								Key:   "proj:" + pr.ID,
								Label: pr.Name,
								Icon:  filterCheckIcon(pr.ID == s.project),
							})
						}
						projItems = append(projItems,
							overlay.MenuItem{Divider: true},
							overlay.MenuItem{Key: "import", Label: s.tr("Open Git project"), Icon: lucide.FolderPlus()},
						)
						chosenProj := overlay.DropdownMenu(c.Key("new-project-menu"), &s.newProjectMenuOpen, overlay.DropdownMenuProps{
							Items: projItems,
						}, func(trigger ui.Element) {
							trigger.Height(26).Padding(0, 8, 0, 6).Gap(6).Radius(7).AlignItems(ui.Center).Shrink(0).
								Cursor(ui.CursorPointer).Background(p.Surface).Border(1, p.BorderSubtle).Transition(uiButtonTransition)
							if trigger.Hovered() || s.newProjectMenuOpen {
								trigger.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
							}
							trigger.Children(func() {
								projectMonogram(c, proj.Name, p.Dark, 16)
								ui.Text(c, proj.Name).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(120)
								ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
							})
						})
						switch {
						case chosenProj == "import":
							s.pickProject()
						case strings.HasPrefix(chosenProj, "proj:"):
							s.project = strings.TrimPrefix(chosenProj, "proj:")
						}

						// 2. Unified multi-provider Model selector ([Brand Icon] <model name> ⌄)
						s.unifiedModelSelectorPill(
							c, p,
							"new-unified-model",
							s.newRuntime,
							s.newModel,
							&s.newModelPopOpen,
							len(avail) == 0,
							overlay.Top,
							func(rt, model string) {
								s.selectNewModel(rt, model)
							},
						)

						// 3. Draggable Thinking Level slider popover ([Brain] <level> ⌄)
						s.effortPopoverPill(
							c, p,
							"new-effort-pill",
							s.newRuntime,
							s.newEffort,
							&s.newEffortPopOpen,
							len(avail) == 0,
							26,
							func(next domain.EffortLevel) { s.newEffort = next },
						)

						// 4. Codex Speed Tier selector (Standard / Fast / Ultrafast)
						if s.newRuntime == "codex" {
							s.speedTierPill(
								c, p,
								"new-speed-pill",
								s.newServiceTier,
								&s.newSpeedPopOpen,
								len(avail) == 0,
								26,
								func(next domain.ServiceTier) { s.newServiceTier = next },
							)
						}

						ui.Spacer(c)

						disabled := !s.connected || len(avail) == 0 || strings.TrimSpace(s.newDraft) == "" || len(s.newDraft) > app.MaxInput || s.newSending
						display.Hotkey(c, "mod+enter", display.HotkeyProps{Compact: true, Size: ltheme.Small, Variant: display.HotkeyBorderless})

						sendBtn := ui.ButtonBase(c.Key("send-new-session")).Label(s.tr("Send")).Disabled(disabled).
							Size(30, 30).Radius(9).Center().Shrink(0).Transition(uiButtonTransition)
						if disabled {
							sendBtn.Background(p.SurfaceHover).TextColor(p.TextSubtle).Cursor(ui.CursorNotAllowed)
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
			})
		})
	})
}

func (s *desktop) conversation(c *ui.Context, p palette, t domain.Thread, found bool) {
	if !found {
		if s.project == "" {
			s.empty(c, p, s.tr("Open a local project"),
				s.tr("Choose a Git project. Each session gets its own worktree."),
				s.tr("Open Git project"), s.pickProject)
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

	ui.Column(c.Key(t.ID + "/conversation")).Grow(1).Fill().MinHeight(0).MinWidth(0).Background(p.Canvas).Children(func() {
		if len(view.history) == 0 && len(queued) == 0 {
			s.welcomeCanvas(c, p, t, view)
		} else {
			s.timeline(c, p, t, view, queued)
		}

		if run, ok := s.active(t.ID); ok {
			liveUsage, hasLiveUsage := latestUsageMetrics(view.history)
			ui.Column(c).Padding(4, 22, 4, 22).Shrink(0).Children(func() {
				chatLane(c, func() {
					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Padding(4, 6).Children(func() {
						if run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling {
							feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
						} else {
							ui.Icon(c, lucide.TriangleAlert()).FontSize(14).TextColor(p.Warning).Shrink(0)
						}
						runtimeLogo(c, t.Runtime, 14)
						ui.Text(c, runtimeName(t.Runtime)+" · "+s.state(run.State)+"…").FontSize(12).TextColor(p.TextMuted).SingleLine()

						ui.Spacer(c)

						if hasLiveUsage && liveUsage.TokensPerSec > 0 {
							livePill := ui.Row(c.Key("live-speed-"+t.ID)).Height(24).Padding(0, 8).Gap(5).Radius(7).
								AlignItems(ui.Center).Shrink(0).Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.32))
							livePill.Children(func() {
								ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(p.Success).Shrink(0)
								ui.Text(c, formatSpeedTPS(liveUsage.TokensPerSec)).Font("monospace").FontFeatures("tnum").
									FontSize(11).FontWeight(600).TextColor(p.Success).SingleLine()
								if liveUsage.OutputTokens > 0 {
									ui.Text(c, "·").FontSize(10.5).TextColor(p.Success.Alpha(0.65)).SingleLine()
									ui.Text(c, formatTokenCount(liveUsage.OutputTokens)+" tok").Font("monospace").FontFeatures("tnum").
										FontSize(10.5).TextColor(p.Success.Alpha(0.9)).SingleLine()
								}
							})
							if tip := s.formatUsageTooltip(liveUsage); tip != "" {
								overlay.Tooltip(c, livePill, tip, overlay.TooltipProps{})
							}
						}

						switch run.State {
						case domain.NeedsReconcile:
							lobeBtn(c, p, "ack-reconcile", s.tr("Acknowledge unknown result"), btnOpts{
								Variant: action.Default,
								Size:    ltheme.Small,
								Icon:    lucide.TriangleAlert(),
							}).OnClick(func() {
								s.ask(s.tr("I inspected the worktree and want to unblock queued work."), func() {
									s.changeRun("run.reconcile", run.ID)
								})
							})
						default:
							if run.State == domain.Running && run.Kind == "agent" && t.Runtime == "codex" && t.TaskID == "" {
								steerBtn := lobeBtn(c, p, "steer-run", s.tr("Steer now"), btnOpts{
									Variant:  action.Default,
									Size:     ltheme.Small,
									Icon:     lucide.CornerDownRight(),
									Disabled: view.sending || strings.TrimSpace(view.draft) == "" || len(view.draft) > app.MaxInput,
								}).OnClick(func() { s.steer(t.ID, run.ID) })
								overlay.Tooltip(c, steerBtn, s.tr("Inject as steering message into active turn"), overlay.TooltipProps{})
							}
							lobeBtn(c, p, "stop-run", s.tr("Stop"), btnOpts{
								Variant:  action.Default,
								Size:     ltheme.Small,
								Icon:     lucide.Square(),
								Danger:   true,
								Disabled: run.State == domain.Cancelling,
							}).OnClick(func() { s.changeRun("run.cancel", run.ID) })
						}
					})
				})
			})
		}

		if len(s.snapshot.Approvals) > 0 {
			ui.Scroll(c.Key("approvals")).MaxHeight(250).FillWidth().Shrink(0).Children(func() {
				ui.Column(c).FillWidth().Padding(4, 22, 6, 22).Gap(8).Children(func() {
					chatLane(c, func() {
						ui.Column(c).FillWidth().Gap(8).Children(func() {
							for _, a := range s.snapshot.Approvals {
								s.approval(c, p, a)
							}
						})
					})
				})
			})
		}

		if _, last := view.list.Visible(); len(view.history) > 0 && last >= 0 && last < view.timelineCount-1 {
			ui.Row(c).Justify(ui.Center).Padding(2, 22, 6, 22).Shrink(0).Children(func() {
				lobeBtn(c, p, "jump-latest", s.tr("Jump to latest"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    lucide.ArrowDown(),
				}).Radius(999).OnClick(view.list.ScrollToEnd)
			})
		}

		s.composer(c, p, t, state, view)
	})
}

func (s *desktop) welcomeCanvas(c *ui.Context, p palette, t domain.Thread, v *sessionView) {
	proj := s.projectFor(t.ProjectID)
	effModel := s.effectiveThreadModel(t)
	modelLabel := displayModelName(s, t.Runtime, t.Model, s.runtimeSettings.ConfigFor(t.Runtime).Model)
	effEffort := s.effectiveThreadEffort(t)
	ui.Column(c).Grow(1).MinHeight(0).FillWidth().Center().Padding(28, 22).Children(func() {
		ui.Column(c).MaxWidth(600).FillWidth().Gap(16).AlignItems(ui.Center).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
				projectMonogram(c, proj.Name, p.Dark, 38)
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
				}
				ui.Row(c).Height(24).Padding(0, 8).Gap(6).Radius(6).AlignItems(ui.Center).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					modelLogo(c, t.Runtime, effModel, 13)
					ui.Text(c, modelLabel).FontSize(11.5).FontWeight(520).TextColor(p.Text).SingleLine()
				})
				if t.Role != "reviewer" && effEffort != domain.EffortDefault {
					ui.Row(c).Height(24).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).
						Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
						ui.Icon(c, lucide.Brain()).FontSize(12).TextColor(p.Accent).Shrink(0)
						ui.Text(c, s.effortLabel(effEffort)).FontSize(11).FontWeight(580).TextColor(p.Accent).SingleLine()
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

func (s *desktop) timeline(c *ui.Context, p palette, t domain.Thread, v *sessionView, queued []domain.Run) {
	if v.older {
		ui.Row(c).Justify(ui.Center).Padding(10, 0, 2, 0).Shrink(0).Children(func() {
			lobeBtn(c, p, "load-older", s.tr("Load earlier messages"), btnOpts{
				Variant: action.Filled,
				Size:    ltheme.Small,
				Loading: v.fetching,
			}).Radius(999).OnClick(func() { s.history(t.ID, v) })
		})
	}
	v.list.FollowEnd = true
	rows := s.conversationRows(v.history)
	total := len(rows)
	hasQueue := len(queued) > 0
	if hasQueue {
		total++
	}
	v.timelineCount = total
	v.list.Key = func(i int) any {
		if hasQueue && i == len(rows) {
			return "queue-stack-" + t.ID
		}
		return rows[i][0].ID
	}
	ui.List(c.Key("timeline"), &v.list, total, func(i int) {
		chatLane(c, func() {
			if hasQueue && i == len(rows) {
				s.queuedStack(c, p, t, v, queued)
				return
			}
			row := rows[i]
			if len(row) == 1 {
				s.entry(c, p, t, v, row[0])
			} else {
				s.toolGroup(c, p, v, row)
			}
		})
	}).Grow(1).MinHeight(0).FillWidth().Padding(18, 22).Gap(16).Label(s.tr("Conversation"))
}

func (s *desktop) conversationRows(history []domain.Entry) [][]domain.Entry {
	var rows [][]domain.Entry
	for _, e := range history {
		if e.Kind == "usage" || (e.Kind == "result" && e.Status == string(domain.Completed) && e.Text == "") {
			continue
		}
		if e.Kind == "input" && e.RunID != "" {
			if r, ok := s.run(e.RunID); ok && (r.State == domain.Queued || (r.State == domain.Cancelled && r.Kind == "agent" && r.TaskID == "")) {
				continue
			}
		}
		if e.Kind == "tool" && e.RunID != "" && len(rows) > 0 {
			prev := rows[len(rows)-1]
			if prev[0].Kind == "tool" && prev[0].RunID == e.RunID {
				rows[len(rows)-1] = append(prev, e)
				continue
			}
		}
		rows = append(rows, []domain.Entry{e})
	}
	return rows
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
		ui.Column(c).MaxWidth(580).Padding(10, 15).Radius(16).
			Background(bubbleBg).Border(1, dashedBorder).BorderStyle(ui.BorderDashed).Children(func() {
			ui.Text(c, r.Input).FontSize(13.5).LineHeight(1.55).TextColor(p.Text.Alpha(0.88)).Selectable()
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

func (s *desktop) toolGroup(c *ui.Context, p palette, v *sessionView, items []domain.Entry) {
	key := items[0].ID + "/group"
	open := v.expanded[key]
	warn, running := false, false
	for _, item := range items {
		status := strings.ToLower(item.Status)
		warn = warn || strings.HasPrefix(status, "failed") || strings.HasPrefix(status, "declined")
		running = running || status == "inprogress" || status == "running"
	}
	title := fmt.Sprintf("%s · %d", s.tr("Tool activity"), len(items))

	ui.Column(c).FillWidth().Radius(10).Background(p.Surface).Border(1, p.BorderSubtle).Clip().Children(func() {
		row := ui.ButtonBase(c.Key(key)).Label(title).FillWidth().MinHeight(36).Padding(6, 10).Gap(8).
			Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if row.Hovered() {
			row.Background(p.SurfaceHover)
		}
		row.Children(func() {
			chev := lucide.ChevronRight()
			if open {
				chev = lucide.ChevronDown()
			}
			ui.Icon(c, chev).FontSize(13).TextColor(p.IconMuted).Shrink(0)
			if running {
				spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(13).TextColor(p.Accent).Shrink(0)
				spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
			} else {
				ui.Icon(c, lucide.Wrench()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
			}
			ui.Text(c, title).FontSize(12.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Grow(1)
			switch {
			case warn:
				display.Tag(c, s.tr("Needs attention"), display.TagProps{Color: display.TagWarning, Round: true, Size: ltheme.Small})
			case running:
				display.Tag(c, s.tr("inProgress"), display.TagProps{Color: display.TagProcessing, Round: true, Size: ltheme.Small})
			default:
				display.Tag(c, s.tr("completed"), display.TagProps{Color: display.TagSuccess, Round: true, Size: ltheme.Small})
			}
		}).OnClick(func() { v.expanded[key] = !open })

		if open {
			ui.Column(c).FillWidth().Padding(4, 10, 10, 14).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Gap(4).Children(func() {
				ui.Column(c).FillWidth().Padding(0, 0, 0, 12).BorderWidth(0, 0, 0, 1.5).BorderColor(p.Border).Gap(4).Children(func() {
					for _, item := range items {
						s.toolItem(c, p, v, item)
					}
				})
			})
		}
	})
}

func (s *desktop) toolItem(c *ui.Context, p palette, v *sessionView, e domain.Entry) {
	expanded := v.expanded[e.ID]
	title := e.Title
	if title == "" {
		title = s.tr("Tool output")
	}
	icon := lucide.Wrench()
	isShell := strings.HasPrefix(title, "Shell · ")
	isDiff := title == "File changes"
	switch {
	case isShell:
		icon = lucide.Terminal()
	case isDiff:
		icon = lucide.FileDiff()
	case strings.HasPrefix(title, "Web search"):
		icon = lucide.Globe()
	}

	ui.Column(c.Key("tool-"+e.ID)).FillWidth().Gap(4).Children(func() {
		row := ui.ButtonBase(c.Key(e.ID)).Label(title).FillWidth().MinHeight(30).Padding(4, 8).Radius(7).
			Gap(7).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if row.Hovered() || expanded {
			row.Background(p.SurfaceHover.Alpha(0.7))
		}
		row.Children(func() {
			chev := lucide.ChevronRight()
			if expanded {
				chev = lucide.ChevronDown()
			}
			ui.Icon(c, chev).FontSize(12).TextColor(p.IconMuted).Shrink(0)
			ui.Icon(c, icon).FontSize(13).TextColor(p.IconMuted).Shrink(0)
			lbl := ui.Text(c, s.tr(toolLabel(title))).FontSize(12).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
			if isShell {
				lbl.Font("monospace")
			}
			if e.Status != "" {
				lower := strings.ToLower(e.Status)
				tagColor := display.TagGray
				switch {
				case strings.HasPrefix(lower, "failed"), strings.HasPrefix(lower, "declined"):
					tagColor = display.TagError
				case strings.HasPrefix(lower, "completed"):
					tagColor = display.TagSuccess
				case lower == "inprogress":
					tagColor = display.TagProcessing
				}
				display.Tag(c, s.tr(e.Status), display.TagProps{Color: tagColor, Size: ltheme.Small, Round: true})
			}
		}).OnClick(func() { v.expanded[e.ID] = !expanded })

		if expanded {
			ui.Column(c).FillWidth().Padding(4, 4, 4, 22).Gap(6).Children(func() {
				if e.Title != "" && e.Title != toolLabel(e.Title) {
					ui.Text(c, e.Title).Font("monospace").FontSize(11.5).TextColor(p.TextMuted).Selectable()
				}
				if e.Text != "" {
					lang := ""
					if isDiff {
						lang = "diff"
					}
					ui.Scroll(c.Key("tool-output-"+e.ID)).MaxHeight(300).FillWidth().Radius(8).
						Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
						code.Highlighter(c.Key("hl-"+e.ID), e.Text, code.HighlighterProps{
							Language:     lang,
							Variant:      code.Borderless,
							Wrap:         true,
							HideLanguage: lang == "",
							FontSize:     12,
						})
					})
				}
			})
		}
	})
}

func chatLane(c *ui.Context, build func()) {
	ui.Row(c).FillWidth().MinWidth(0).Justify(ui.Center).Children(func() {
		ui.Column(c).FillWidth().MaxWidth(760).MinWidth(0).Children(build)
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

func (s *desktop) entry(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry) {
	switch e.Kind {
	case "input":
		label := s.tr("You")
		if e.Title != "User" && e.Title != "" {
			label = s.tr(e.Title)
		}
		ui.Column(c).FillWidth().AlignItems(ui.End).Gap(4).Children(func() {
			bubble := ui.Column(c).Gap(6).MinWidth(0).MaxWidth(580).Padding(11, 15).Radius(14).
				Background(p.MessageSurface).Border(1, p.MessageBorder)
			bubble.Children(func() {
				if e.Title != "User" && e.Title != "" {
					display.Tag(c, label, display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
				}
				ui.Text(c, e.Text).FontSize(14).LineHeight(1.55).TextColor(p.Text).Selectable()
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
		})

	case "assistant":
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
		ui.Column(c).Gap(8).Padding(2, 2).MinWidth(0).FillWidth().Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(7).Children(func() {
				ui.Box(c).Size(20, 20).Radius(6).Center().Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					runtimeLogo(c, rt, 13)
				})
				ui.Text(c, headerName).FontSize(12).FontWeight(600).TextColor(p.TextMuted).SingleLine()
				ui.Spacer(c)
				action.CopyButton(c.Key(e.ID+"/copy-msg"), e.Text, action.CopyButtonProps{Size: ltheme.Small})
			})
			lmarkdown.Markdown(c.Key(e.ID+"/md"), e.Text, lmarkdown.MarkdownProps{
				Variant:               lmarkdown.Chat,
				FullFeaturedCodeBlock: true,
			})
			if m, ok := usageForAssistant(v.history, e); ok && (m.TokensPerSec > 0 || m.TotalTokens > 0 || m.OutputTokens > 0) {
				isRunActive := false
				if r, ok := s.run(e.RunID); ok && (r.State == domain.Running || r.State == domain.Dispatching) {
					isRunActive = true
				}
				ui.Row(c.Key(e.ID+"/usage-footer")).AlignItems(ui.Center).Gap(8).Padding(2, 0, 0, 0).Children(func() {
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
								FontSize(11).FontWeight(580).TextColor(spdCol).SingleLine()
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
		state := domain.State(e.Status)
		alertType := feedback.Secondary
		switch state {
		case domain.Failed:
			alertType = feedback.Error
		case domain.Interrupted, domain.NeedsReconcile:
			alertType = feedback.Warning
		case domain.Completed:
			alertType = feedback.Success
		}
		feedback.Alert(c, s.state(state), feedback.AlertProps{
			Type:        alertType,
			Variant:     feedback.Soft,
			Description: e.Text,
			Selectable:  true,
		})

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
			ui.Column(c).MaxWidth(580).Padding(10, 15).Radius(16).
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
				ui.Text(c, e.Text).FontSize(13.5).LineHeight(1.55).TextColor(p.Text).Selectable()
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

	case "task":
		ui.Column(c).Gap(6).Padding(12, 14).Radius(10).Background(p.Surface).Border(1, p.Border).Children(func() {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, lucide.GitPullRequest()).FontSize(14).TextColor(p.Accent)
				ui.Text(c, e.Title).FontSize(13).FontWeight(620).TextColor(p.Text).Grow(1).MinWidth(0)
				if e.Status != "" {
					display.Tag(c, s.tr(e.Status), display.TagProps{Color: display.TagInfo, Size: ltheme.Small, Round: true})
				}
			})
			if e.Text != "" {
				ui.Text(c, e.Text).FontSize(12.5).LineHeight(1.5).TextColor(p.TextMuted).Selectable()
			}
		})

	default:
		ui.Column(c).FillWidth().Radius(10).Background(p.Surface).Border(1, p.BorderSubtle).Padding(3, 4).Children(func() {
			s.toolItem(c, p, v, e)
		})
	}
}

func toolLabel(title string) string {
	shell, ok := strings.CutPrefix(title, "Shell · ")
	if !ok {
		return title
	}
	for _, option := range []string{" -Command ", " -c ", " -lc "} {
		if _, command, ok := strings.Cut(shell, option); ok {
			return strings.Trim(command, "\"'")
		}
	}
	return shell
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
	placeholder := s.tr("Describe a change…")
	if canSteer {
		placeholder = s.tr("Type a message to queue or steer…")
	} else if running {
		placeholder = s.tr("Type a message to queue…")
	}
	fallbackModel := s.runtimeSettings.ConfigFor(t.Runtime).Model
	usageMetrics, hasUsage := latestUsageMetrics(v.history)

	ui.Column(c).Padding(4, 22, 18, 22).Shrink(0).Children(func() {
		chatLane(c, func() {
			card := ui.Column(c.Key("composer-card-"+t.ID)).FillWidth().Gap(6).Padding(10, 12, 8, 12).Radius(16).
				Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 6, 22, 0, p.Shadow).Transition(uiButtonTransition)
			if card.FocusWithin() {
				card.BorderColor(p.Accent.Alpha(0.7))
			}

			card.Children(func() {
				ui.TextAreaBase(c.Key("compose-"+t.ID), &v.draft).
					Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
					Label(s.tr("Message")).FillWidth().Lines(2, 7).Padding(2, 2).
					FontSize(14).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
					OnChange(func() { s.changeDraft(t.ID) }).
					OnTextKey(func(key ui.TextKey) bool {
						if key.Key != ui.KeyEnter || !s.connected || v.sending {
							return false
						}
						if key.Mods == ui.Alt && canSteer {
							text := key.Text()
							if strings.TrimSpace(text) == "" || len(text) > app.MaxInput {
								return true
							}
							v.draft, v.editingDraft = text, true
							s.steer(t.ID, activeRun.ID)
							return true
						}
						if key.Mods != ui.Cmd {
							return false
						}
						text := key.Text()
						if strings.TrimSpace(text) == "" || len(text) > app.MaxInput {
							return true
						}
						v.draft, v.editingDraft = text, true
						s.send(t.ID)
						return true
					})

				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					// Interactive Model Selector Pill: [Brand Icon] <model name> [⌄] (no runtime prefix)
					if t.Role != "reviewer" {
						s.modelSelectorPill(
							c, p,
							"composer-model-"+t.ID,
							t.Runtime,
							t.Model,
							fallbackModel,
							&s.modelPopOpen,
							!s.connected || running,
							false,
							overlay.Top,
							func(chosen string) {
								m := chosen
								s.updateThreadConfig(t.ID, &m, nil, nil, nil)
							},
						)
						// Interactive Thinking Level Slider Pill: [Brain] <level> [⌄]
						s.composerEffortPill(c, p, t, !s.connected || running)
						// Interactive Codex Speed Tier Pill: Standard / Fast / Ultrafast
						if t.Runtime == "codex" {
							s.speedTierPill(
								c, p,
								"composer-speed-"+t.ID,
								s.effectiveThreadSpeed(t),
								&s.speedPopOpen,
								!s.connected || running,
								24,
								func(next domain.ServiceTier) {
									tier := next
									s.updateThreadConfig(t.ID, nil, nil, nil, &tier)
								},
							)
						}
					} else {
						shown := displayModelName(s, t.Runtime, t.Model, fallbackModel)
						ui.Row(c).Height(24).Padding(0, 8).Gap(6).Radius(7).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
							modelLogo(c, t.Runtime, shown, 13)
							ui.Text(c, shown).FontSize(11.5).FontWeight(520).
								TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(164)
						})
					}

					// Permission mode pill / interactive switcher (Default / Auto / Bypass)
					if t.Role != "reviewer" {
						effMode := s.effectiveThreadMode(t)
						modeDisabled := !s.connected || running
						modeItems := []overlay.MenuItem{
							{Key: string(domain.ModeDefault), Label: s.tr("Default"), Icon: filterCheckIcon(effMode == domain.ModeDefault)},
							{Key: string(domain.ModeAuto), Label: s.tr("Auto"), Icon: filterCheckIcon(effMode == domain.ModeAuto)},
							{Key: string(domain.ModeBypass), Label: "Bypass", Icon: filterCheckIcon(effMode == domain.ModeBypass)},
							{Divider: true},
							{Key: "open-settings", Label: s.tr("Configure launch settings…"), Icon: lucide.Settings()},
						}
						chosenMode := overlay.DropdownMenu(c.Key("composer-mode-"+t.ID), &s.modeMenuOpen, overlay.DropdownMenuProps{
							Items: modeItems,
						}, func(trigger ui.Element) {
							trigger.Height(24).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
								Disabled(modeDisabled).Transition(uiButtonTransition)
							bg, border, fg, ic := p.Surface, p.BorderSubtle, p.TextMuted, lucide.ShieldCheck()
							switch effMode {
							case domain.ModeBypass:
								bg, border, fg, ic = p.WarningSurface, p.Warning.Alpha(0.45), p.Warning, lucide.Zap()
							case domain.ModeAuto:
								bg, border, fg, ic = p.AccentSurface, p.Accent.Alpha(0.35), p.Accent, lucide.Sparkles()
							}
							trigger.Background(bg).Border(1, border)
							if modeDisabled {
								trigger.Opacity(0.55).Cursor(ui.CursorNotAllowed)
							} else {
								trigger.Cursor(ui.CursorPointer)
								if trigger.Hovered() {
									trigger.BorderColor(p.BorderStrong)
								}
							}
							trigger.Children(func() {
								ui.Icon(c, ic).FontSize(12).TextColor(fg).Shrink(0)
								ui.Text(c, s.permissionModeLabel(effMode)).FontSize(11).FontWeight(600).TextColor(fg).SingleLine()
								ui.Icon(c, lucide.ChevronDown()).FontSize(11).TextColor(fg.Alpha(0.75)).Shrink(0)
							})
						})
						switch chosenMode {
						case string(domain.ModeDefault), string(domain.ModeAuto), string(domain.ModeBypass):
							s.setThreadMode(t.ID, domain.PermissionMode(chosenMode))
						case "open-settings":
							s.openSettings(1, t.Runtime)
						}
					}

					ui.Spacer(c)

					// Idle token speed & usage summary pill (when running, live green speed + Steer + Stop appear in the active strip above)
					if !running && hasUsage {
						pill := ui.Row(c.Key("composer-usage-"+t.ID)).Height(24).Padding(0, 7).Gap(5).Radius(7).
							AlignItems(ui.Center).Shrink(0).Background(p.Surface).Border(1, p.BorderSubtle)
						pill.Children(func() {
							if usageMetrics.TokensPerSec > 0 {
								ui.Icon(c, lucide.Activity()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, formatSpeedTPS(usageMetrics.TokensPerSec)).Font("monospace").FontFeatures("tnum").
									FontSize(10.5).FontWeight(580).TextColor(p.TextMuted).SingleLine()
								if usageMetrics.TotalTokens > 0 {
									ui.Text(c, "·").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									ui.Text(c, formatTokenCount(usageMetrics.TotalTokens)).Font("monospace").FontFeatures("tnum").
										FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
								}
							} else if usageMetrics.TotalTokens > 0 {
								ui.Text(c, formatTokenCount(usageMetrics.TotalTokens)+" tok").Font("monospace").FontFeatures("tnum").
									FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							}
						})
						if tip := s.formatUsageTooltip(usageMetrics); tip != "" {
							overlay.Tooltip(c, pill, tip, overlay.TooltipProps{})
						}
					} else {
						display.Hotkey(c, "mod+enter", display.HotkeyProps{Compact: true, Size: ltheme.Small, Variant: display.HotkeyBorderless})
					}

					label := s.tr("Send")
					if state == domain.Dispatching || state == domain.Running || state == domain.Cancelling || state == domain.NeedsReconcile {
						label = s.tr("Queue message")
					}
					disabled := !s.connected || strings.TrimSpace(v.draft) == "" || len(v.draft) > app.MaxInput || v.sending

					sendBtn := ui.ButtonBase(c.Key("send-message")).Label(label).Disabled(disabled).
						Size(30, 30).Radius(9).Center().Shrink(0).Transition(uiButtonTransition)
					if disabled {
						sendBtn.Background(p.SurfaceHover).TextColor(p.TextSubtle).Cursor(ui.CursorNotAllowed)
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
					overlay.Tooltip(c, sendBtn, label, overlay.TooltipProps{Hotkey: "mod+enter"})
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
