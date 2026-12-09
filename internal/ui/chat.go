package ui

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
	"time"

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
			if entry.Kind == "usage" {
				v.usageRevision = v.historyRevision + 1
			}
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

func (s *desktop) newSessionCanvas() {
	rx := s.rxInit()
	project := ui.NewMemo(func() domain.Project {
		projects := rx.projects.Get()
		for _, p := range projects {
			if p.ID == rx.project.Get() {
				return p
			}
		}
		if len(projects) != 0 {
			return projects[0]
		}
		return domain.Project{}
	})
	ui.Watch(func() string { return project.Get().ID }, func(id, _ string) {
		if id != "" && id != rx.project.Peek() {
			s.setProject(id)
		}
	})
	hasRuntime := ui.NewMemo(func() bool {
		_ = rx.probesRev.Get()
		return len(s.availableRuntimes()) > 0
	})
	ui.Show(func() bool { return project.Get().ID != "" }, func() {
		ui.Column().Key("new-session-canvas").Style(
			style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinHeight(0), style.MinWidth(0),
			style.Background(s.chatCanvasColor), style.Overflow(style.Clip),
		).Children(func() {
			hero := ui.Column().Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.Padding(24, 24, 56, 24))
			s.applyChatContentReveal(hero, 16, nil)
			hero.Children(func() {
				ui.Column().Style(style.MaxWidth(660), style.Width(style.Fill), style.Gap(14), style.Align(style.Center)).Children(func() {
					ui.Column().Style(style.Gap(10), style.Align(style.Center)).Children(func() {
						ui.Show(func() bool { return s.pal().Nebula }, func() {
							kephalBrandMarkReactive(s.pal, 44)
						}, func() {
							ui.Row().Style(style.Align(style.Center), style.Gap(12), style.Margin(0, 0, 2, 0)).Children(func() {
								ui.Dynamic(func() {
									projectBadge(project.Get(), func() bool { return s.pal().Dark }, 38)
								})
								ui.Box().Style(style.Width(4), style.Height(4), style.Radius(2), style.Background(s.palColor(func(p palette) style.Color { return p.BorderStrong })))
								ui.DynamicOn(func() string {
									return modelBrandSlug(rx.newRuntime.Get(), rx.newModel.Get())
								}, func(brand string) { heroOrbSquircle(s.pal, "new-session-hero-orb", 56, brand) })
							})
						})
						ui.Text(func() string {
							return fmt.Sprintf(s.trSig("What shall we build in %s?")(), project.Get().Name)
						}).Style(style.FontSize(26), style.FontWeight(func() style.Weight {
							if s.pal().Nebula {
								return 700
							}
							return 640
						}), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.TextAlign(style.Center))
						s.newProjectSwitcher()
					})

					ui.Show(func() bool { return !hasRuntime.Get() }, s.newSessionInstallAgents)
					ui.Column().Style(style.Width(style.Fill), style.Gap(10), style.Margin(4, 0, 0, 0)).Children(func() {
						s.newSessionComposer(project.Get, hasRuntime.Get)
						s.newSessionWorkspaceStrip(project.Get)
						ui.Show(func() bool { return hasRuntime.Get() && s.pal().Nebula }, s.newSessionStarters)
					})
				})
			})
		})
	}, s.openProjectEmpty)
}

func (s *desktop) chatCanvasColor() style.Color {
	p := s.pal()
	if p.Nebula {
		return style.Transparent
	}
	return p.Canvas
}

func (s *desktop) openProjectEmpty() {
	s.empty(s.trSig("Open a local project"), s.trSig("Choose a local folder or Git repository to start working."),
		s.trSig("Open project"), s.pickProject)
}

func (s *desktop) newProjectSwitcher() {
	rx := s.rxInit()
	open := rx.newProjectMenuOpen
	ui.Watch(open.Get, func(on, _ bool) { s.setNewProjectMenuOpen(on) })
	btn := ui.ButtonBase().Key("new-project-menu").Label(s.trSig("Switch project")).Style(
		style.Height(26), style.Padding(0, 10), style.Gap(5), style.Radius(7), style.Align(style.Center), style.BorderWidth(1),
		style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
			active := style.Of(style.Background(p.SurfaceHover), style.BorderColor(p.Border))
			return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle),
				style.Hover(active), style.When(open, active), p.TransitionAttr)
		}),
	)
	btn.Children(func() {
		ui.Text(s.trSig("Switch project")).Style(style.FontSize(12), style.FontWeight(500), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
		ui.Icon(kubai.ChevronDown()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
	})
	liquidPopover("new-project-menu-pop", btn, open, overlay.Bottom, s.pal, s.themeWaveActive, func() {
		ui.Column().Style(style.Width(312), style.Gap(3)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Padding(2, 6, 4, 8), style.Align(style.Center)).Children(func() {
				ui.Text(s.trSig("Projects")).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.Grow(1))
				add := ui.ButtonBase().Key("new-proj-pop-add").Label(s.trSig("Add project")).Style(
					style.Height(22), style.Padding(0, 7), style.Gap(4), style.Radius(6), style.Align(style.Center), style.Cursor(style.CursorPointer),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.TextColor(p.Accent), style.Hover(style.Background(p.SurfaceHover)), p.TransitionAttr)
					}),
				)
				add.Children(func() {
					ui.Icon(kubai.FolderPlus()).Style(style.FontSize(12), style.NoShrink(true))
					ui.Text(s.trSig("Add project")).Style(style.FontSize(11.5), style.FontWeight(550), style.SingleLine(true))
				}).OnClick(func() {
					s.setNewProjectMenuOpen(false)
					s.pickProject()
				})
			})
			ui.ScrollView().Key("new-proj-pop-scroll").Style(style.MaxHeight(240), style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0)).
				ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
					ui.For(func() []domain.Project {
						_ = rx.projects.Get()
						_ = rx.prefsRev.Get()
						return s.sortedVisibleProjects()
					}, func(p domain.Project) string { return p.ID }, s.newProjectOption)
				})
			})
		})
	})
}

func (s *desktop) newProjectOption(item domain.Project) {
	rx := s.rxInit()
	selected := func() bool { return item.ID == rx.project.Get() }
	hovered := ui.NewSignal(false)
	row := ui.ButtonBase().Key("new-proj-opt-"+item.ID).Label(item.Name).Style(
		style.Width(style.Fill), style.Padding(7, 8), style.Gap(9), style.Radius(8), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Hover(style.Background(p.SurfaceHover)), style.When(selected, style.Background(p.SidebarRowSelected)), p.TransitionAttr)
		}),
	).OnHover(hovered.Set)
	row.Children(func() {
		projectBadge(item, func() bool { return s.pal().Dark }, 18)
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
			ui.Text(item.Name).Style(style.FontSize(12.5), style.FontWeight(500), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.Ellipsis("…"))
			if item.Path != "" {
				ui.Text(item.Path).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.Ellipsis("…"))
			}
		})
		ui.Show(func() bool { return hovered.Get() || row.FocusWithin() }, func() {
			ui.Row().Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				makeButton := func(key string, label func() string, icon *ui.SVG, accent bool, action func()) {
					btn := ui.ButtonBase().Key(key+item.ID).Label(label).Style(
						style.Width(22), style.Height(22), style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							fg := p.IconMuted
							if accent {
								fg = p.Accent
							}
							return style.Of(style.TextColor(fg), style.Hover(style.Background(p.SidebarRowSelected)))
						}),
					)
					btn.Children(func() { ui.Icon(icon).Style(style.FontSize(12.5)) }).OnClick(action)
					overlay.Tooltip(btn, label, overlay.TooltipProps{})
				}
				makeButton("new-proj-cfg-", s.trSig("Project settings"), kubai.Settings(), false, func() { s.openProjectSettings(item.ID) })
				pinLabel := s.trSig("Pin project")
				if item.Pinned {
					pinLabel = s.trSig("Unpin project")
				}
				makeButton("new-proj-pin-", pinLabel, kubai.Pin(), item.Pinned, func() {
					next := !item.Pinned
					s.updateProject(app.ProjectUpdateParams{ProjectID: item.ID, Pinned: &next})
				})
			})
		}, func() {
			accent := s.palColor(func(p palette) style.Color { return p.Accent })
			if item.Pinned {
				ui.Icon(kubai.Pin()).Style(style.FontSize(12), style.TextColor(accent), style.NoShrink(true))
			} else {
				ui.Show(selected, func() {
					ui.Icon(kubai.Check()).Style(style.FontSize(13.5), style.TextColor(accent), style.NoShrink(true))
				})
			}
		})
	}).OnClick(func() {
		s.setNewProjectMenuOpen(false)
		s.openNewFor(item.ID)
	})
}

func (s *desktop) newSessionInstallAgents() {
	rx := s.rxInit()
	ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10), style.Radius(12), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(p.SurfaceRaised), style.BorderColor(p.Border), style.TextColor(p.Text))
		}),
	).Children(func() {
		accent := s.palColor(func(p palette) style.Color { return p.Accent })
		ui.Row().Style(style.Align(style.Center), style.Gap(8)).Children(func() {
			ui.Icon(kubai.Download()).Style(style.FontSize(15), style.TextColor(accent), style.NoShrink(true))
			ui.Text(s.trSig("Install an Agent CLI directly inside Kephal")).Style(style.FontSize(13), style.FontWeight(620), style.Grow(1))
			lobeBtn(s.pal, "new-open-settings", s.trSig("Settings"), btnOpts{
				Variant: action.Text, Size: ltheme.Small, Icon: kubai.Settings(),
			}).OnClick(func() { s.openSettings(1, "") })
		})
		ui.Row().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
			for _, desc := range domain.RegisteredRuntimes() {
				rt := desc.ID
				installing := ui.NewMemo(func() bool {
					_ = rx.settingsRev.Get()
					_ = rx.probesRev.Get()
					return s.installJobs[rt].State == app.InstallRunning
				})
				card := ui.ButtonBase().Key("quick-install-"+rt).
					Label(func() string { return s.trSig("Install")() + " " + runtimeName(rt) }).
					Disabled(func() bool { return !rx.connected.Get() || installing.Get() }).
					Style(style.Grow(1), style.Basis(0), style.Padding(10), style.Gap(6), style.Radius(10),
						style.Direction(style.Vertical), style.Align(style.Center), style.Cursor(style.CursorPointer), style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle),
								style.Hover(style.Background(p.SurfaceHover), style.BorderColor(p.Accent)), p.TransitionAttr)
						}),
					)
				card.Children(func() {
					ui.Dynamic(func() { agentTileBadge(rt, s.pal().Dark, 26, false) })
					ui.Text(runtimeName(rt)).Style(style.FontSize(12.5), style.FontWeight(600), style.SingleLine(true))
					ui.Show(installing, func() {
						ui.Text(s.trSig("Installing…")).Style(style.FontSize(11), style.TextColor(accent), style.SingleLine(true))
					}, func() {
						ui.Row().Style(style.Gap(4), style.Align(style.Center), style.TextColor(accent)).Children(func() {
							ui.Icon(kubai.Download()).Style(style.FontSize(11), style.NoShrink(true))
							ui.Text(s.trSig("Install now")).Style(style.FontSize(11), style.FontWeight(580), style.SingleLine(true))
						})
					})
				}).OnClick(func() {
					s.openSettings(1, rt)
					s.startInstall(rt, "")
				})
			}
		})
	})
}

const newSessionModelPickerKey = "new-unified-model"

func (s *desktop) newSessionComposer(project func() domain.Project, hasRuntime func() bool) {
	rx := s.rxInit()
	draftSig := rx.newDraft
	pickerEffort := ui.NewSignal(rx.newEffort.Peek())
	ui.Watch(func() domain.EffortLevel {
		// The config card owns the live slider value while a popover is open.
		// Keep its initial effort stable so a drag retains its pointer capture.
		if rx.modelEffortPopKey.Get() == newSessionModelPickerKey ||
			(rx.newModelPopOpen.Get() && rx.modelConfigRowKey.Get() != "") {
			return pickerEffort.Peek()
		}
		return rx.newEffort.Get()
	}, func(effort, _ domain.EffortLevel) { pickerEffort.Set(effort) })
	card := ui.Column().Key("new-composer-card").Style(
		style.Width(style.Fill), style.Gap(10), style.Padding(13, 15, 11, 15),
		s.palStyle(func(p palette) style.Attr { return style.Of(style.Radius(floatingDockRadius(p)), p.TransitionAttr) }),
	)
	dragOver := s.handleComposerDrop(card, &s.newAttachments)
	paintComposerChrome(card, card, s.pal, card.FocusWithin, dragOver, func() float32 { return floatingDockRadius(s.pal()) }, false)
	slashTarget := func(rt, worktree string) slashMenuTarget {
		tgt := slashMenuTarget{keyPrefix: "new", isNew: true, runtimeID: rt, worktree: worktree, draft: &s.newDraft, skills: &s.newSkills, menu: &s.newSlashMenu}
		tgt.onSend = func() {
			if !s.tryExecuteHostSlashCommand(tgt) {
				s.sendNewSession()
			}
		}
		return tgt
	}
	mentionTarget := func(rt string) agentMentionTarget {
		return agentMentionTarget{keyPrefix: "new", runtimeID: rt, draft: &s.newDraft, delegations: &s.newDelegations, menu: &s.newAgentMentionMenu}
	}
	disabled := func() bool {
		text := draftSig.Get()
		empty := strings.TrimSpace(text) == "" && len(rx.newAttachments.Get())+len(rx.newSkills.Get())+len(rx.newDelegations.Get()) == 0
		return !rx.connected.Get() || !hasRuntime() || rx.newSending.Get() || empty || len(text) > app.MaxInput
	}
	card.Children(func() {
		p := s.palPeek()
		s.composerDropHint(dragOver)
		s.composerDelegationsStrip(p, "new", &s.newDelegations, &s.newAgentMentionMenu, nil)
		s.composerSkillsStrip(p, "new", &s.newSkills)
		s.composerAttachmentsStrip(p, "new", &s.newAttachments)
		var edit ui.Element
		captureRect := func() { s.newComposerInputRect = composerInputBounds(edit, card) }
		send := func() {
			captureRect()
			slashTarget(rx.newRuntime.Peek(), ui.Untrack(project).Path).onSend()
		}
		input := glassTextArea(s.pal, draftSig).Lines(2, 7).Placeholder(s.trSig("Ask anything…")).
			OnChange(func() { s.setNewComposerDraft(draftSig.Peek()) }).
			OnPaste(func(pasted string) bool { return s.handleComposerPaste(&s.newAttachments, pasted) }).
			OnTextKey(func(key ui.TextKey) bool {
				s.setNewComposerDraft(key.Text())
				rt, worktree := rx.newRuntime.Peek(), ui.Untrack(project).Path
				if s.handleComposerCompletionKey(key, mentionTarget(rt), slashTarget(rt, worktree)) {
					return true
				}
				if key.Key != ui.KeyEnter || (key.Mods != 0 && key.Mods != ui.Cmd) || !rx.connected.Peek() || rx.newSending.Peek() || !ui.Untrack(hasRuntime) {
					return false
				}
				if !ui.Untrack(disabled) {
					s.setNewComposerDraft(strings.TrimSpace(s.newDraft))
					send()
				}
				return true
			})
		edit = input.FocusRing(false).Style(s.composerEditorStyle()).Label(s.trSig("Message"))
		ui.Watch(edit.Size().Get, func(_, _ ui.Size) { captureRect() })
		type focusRequest struct {
			project        string
			switchGen      int
			slash, mention uint64
		}
		ui.Watch(func() focusRequest {
			return focusRequest{project().ID, rx.sessionSwitchGen.Get(), s.newSlashMenu.revSig().Get(), s.newAgentMentionMenu.revSig().Get()}
		}, func(_, _ focusRequest) {
			if s.newDraftFocus || s.newSlashMenu.refocusInput || s.newAgentMentionMenu.refocusInput {
				s.newDraftFocus = false
				s.newSlashMenu.refocusInput = false
				s.newAgentMentionMenu.refocusInput = false
				edit.Focus(ui.FocusOptions{PreventScroll: true})
			}
		})

		ui.Row().Style(style.Width(style.Fill), style.Gap(4), style.Align(style.Center)).Children(func() {
			s.composerAttachmentButton(p, "new-attach-file", 26, &s.newAttachments)
			ui.Dynamic(func() {
				p, rt, model := s.pal(), rx.newRuntime.Get(), rx.newModel.Get()
				_ = rx.settingsRev.Get()
				_ = rx.language.Get()
				cfg := s.runtimeSettings.ConfigFor(rt)
				mode := domain.EffectiveMode(rx.newPermMode.Get(), cfg.Mode)
				connected := rx.connected.Get()
				s.composerSpeedToolbarBtn(p, "new-speed-ctl", rt, model, rx.newServiceTier.Get(), &s.newSpeedPopOpen, !connected || !hasRuntime(), func(next domain.ServiceTier) {
					s.newServiceTier = next
					rx.newServiceTier.Set(next)
				})
				s.composerPermToolbarBtn(p, "new-perm-ctl", mode, &s.newPermMenuOpen, !connected, func(next domain.PermissionMode) {
					s.newPermMode = next
					rx.newPermMode.Set(next)
				})
				if !p.Nebula {
					s.composerCommandToolbarButtons(p, slashTarget(rt, project().Path), 26)
				}
			})
			ui.Spacer()
			s.newSessionModelPickerReactive(hasRuntime, pickerEffort.Get)
			s.composerSendButton("send-new-session", s.trSig("Send"), "mod+enter", disabled, rx.newSending.Get, send)
		})
	})
	ui.DynamicOn(func() [2]string { return [2]string{rx.newRuntime.Get(), project().Path} }, func(key [2]string) {
		p := s.palPeek()
		s.composerAgentMentionMenu(p, card, mentionTarget(key[0]))
		s.composerSlashMenu(p, card, slashTarget(key[0], key[1]))
	})
}

func (s *desktop) setNewComposerDraft(text string) {
	s.newDraft = text
	s.rxInit().newDraft.Set(text)
}

func (s *desktop) newSessionModelPickerOpts(hasRuntime bool, effort domain.EffortLevel) composerPickerOpts {
	rx := s.rxInit()
	_ = rx.settingsRev.Get()
	_ = rx.language.Get()
	rt, model := rx.newRuntime.Get(), rx.newModel.Get()
	cfg := s.runtimeSettings.ConfigFor(rt)
	connected := rx.connected.Get()
	reason := ""
	if !connected {
		reason = s.tr("Backend disconnected · Reconnect to switch agent / model")
	} else if !hasRuntime {
		reason = s.tr("No available agents")
	}
	return composerPickerOpts{
		Key:            newSessionModelPickerKey,
		AllowSwitchRT:  true,
		Disabled:       !connected || !hasRuntime,
		DisabledReason: reason,
		RuntimeID:      rt,
		Model:          model,
		FallbackModel:  cfg.Model,
		Effort:         effort,
		ModelEfforts:   s.newModelEfforts,
		SpeedTier:      rx.newServiceTier.Get(),
		Orchestrator:   s.newOrchestrator,
		PermissionMode: domain.EffectiveMode(rx.newPermMode.Get(), cfg.Mode),
		QuickOpen:      &s.newEffortPopOpen,
		FullOpen:       &s.newModelPopOpen,
		OnSelectModel:  s.selectNewModel,
		OnSelectEffort: func(next domain.EffortLevel) {
			curRT, curModel := rx.newRuntime.Peek(), rx.newModel.Peek()
			curCfg := s.runtimeSettings.ConfigFor(curRT)
			s.newEffort = next
			if s.newModelEfforts == nil {
				s.newModelEfforts = make(map[string]domain.EffortLevel, 4)
			}
			if key := domain.ModelEffortKey(curRT, s.effectiveModelID(curRT, curModel, curCfg.Model)); key != "" {
				s.newModelEfforts[key] = next
			}
			rx.newEffort.Set(next)
		},
		OnSelectSpeed: func(next domain.ServiceTier) {
			s.newServiceTier = next
			rx.newServiceTier.Set(next)
		},
		OnSelectOrchestrator: func(next *domain.OrchestratorConfig) {
			s.newOrchestrator = domain.NormalizeOrchestratorConfig(next)
			s.bumpSettings()
		},
		OnSelectMode: func(next domain.PermissionMode) {
			s.newPermMode = next
			rx.newPermMode.Set(next)
		},
	}
}

func (s *desktop) newSessionModelPicker(hasRuntime bool, effort domain.EffortLevel) {
	s.composerModelPopover(s.palPeek(), s.newSessionModelPickerOpts(hasRuntime, effort))
}

func (s *desktop) newSessionModelPickerReactive(hasRuntime func() bool, effort func() domain.EffortLevel) {
	s.composerModelPopoverReactive(func() composerPickerOpts {
		return s.newSessionModelPickerOpts(hasRuntime(), effort())
	})
}

func (s *desktop) newSessionWorkspaceStrip(project func() domain.Project) {
	rx := s.rxInit()
	ui.Row().Style(style.Width(style.Fill), style.Padding(0, 6), style.Gap(12), style.Align(style.Center)).Children(func() {
		ui.Show(func() bool { return project().HasGitBaseline() }, func() {
			mode := func() domain.WorkspaceMode {
				current := rx.newWorkspaceMode.Get()
				if current == "" {
					current = project().EffectiveWorkspaceMode()
				}
				return domain.NormalizeWorkspaceMode(current)
			}
			s.newWorkspaceModeButton(mode)
		}, func() {
			ui.Row().Style(style.Gap(5), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.Folder()).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
				ui.Text(s.trSig("Local folder")).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
			})
		})
		ui.Spacer()
		ui.Show(func() bool { return project().Branch != "" }, func() {
			ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				ui.Icon(kubai.GitBranch()).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
				ui.Text(func() string { return project().Branch }).Style(style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(150))
			})
		})
	})
}

func (s *desktop) newWorkspaceModeButton(mode func() domain.WorkspaceMode) {
	rx := s.rxInit()
	open := rx.newWorkspaceMenuOpen
	ui.Watch(open.Get, func(on, _ bool) { s.setNewWorkspaceMenuOpen(on) })
	isWorktree := func() bool { return mode() == domain.WorkspaceWorktree }
	modeTitle := func() string {
		if isWorktree() {
			return s.trSig("Isolated worktree")()
		}
		return s.trSig("Current checkout")()
	}
	btn := ui.ButtonBase().Key("new-workspace-mode").Label(func() string { return s.trSig("Workspace")() + ": " + modeTitle() }).Style(
		style.Height(24), style.Padding(0, 7), style.Gap(5), style.Radius(7), style.Align(style.Center), style.Cursor(style.CursorPointer),
		s.palStyle(func(p palette) style.Attr {
			hover := style.Background(p.SurfaceHover)
			return style.Of(style.When(isWorktree, style.Background(p.AccentSurface)), style.Hover(hover), style.When(open, hover), p.TransitionAttr)
		}),
	)
	btn.Children(func() {
		ui.Icon(func() *ui.SVG {
			if isWorktree() {
				return kubai.GitFork()
			}
			return kubai.Folder()
		}).Style(style.FontSize(12.5), style.TextColor(func() style.Color {
			p := s.pal()
			if isWorktree() {
				return p.Accent
			}
			return p.TextSubtle
		}), style.NoShrink(true))
		ui.Text(modeTitle).Style(style.FontSize(12), style.FontWeight(500), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
		ui.Icon(kubai.ChevronDown()).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true))
	})
	overlay.Tooltip(btn, s.trSig("Choose whether this session runs in the current checkout (default) or an isolated Git worktree."), overlay.TooltipProps{})
	liquidPopover("new-workspace-mode-pop", btn, open, overlay.Bottom, s.pal, s.themeWaveActive, func() {
		ui.Column().Style(style.Width(276), style.Gap(2)).Children(func() {
			for _, opt := range []struct {
				mode               domain.WorkspaceMode
				title, description string
				icon               *ui.SVG
			}{
				{domain.WorkspaceLocal, "Current checkout", "Work directly in this project checkout (default).", kubai.Folder()},
				{domain.WorkspaceWorktree, "Isolated worktree", "Create an isolated Git worktree for this session.", kubai.GitFork()},
			} {
				selected := func() bool { return mode() == opt.mode }
				row := ui.ButtonBase().Key("new-ws-opt-"+string(opt.mode)).Label(s.trSig(opt.title)).Style(
					style.Width(style.Fill), style.Padding(7, 9), style.Gap(9), style.Radius(8), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Hover(style.Background(p.SurfaceHover)), style.When(selected, style.Background(p.SidebarRowSelected)), p.TransitionAttr)
					}),
				)
				row.Children(func() {
					ui.Icon(opt.icon).Style(style.FontSize(14), style.TextColor(func() style.Color {
						p := s.pal()
						if selected() {
							return p.Accent
						}
						return p.IconMuted
					}), style.NoShrink(true))
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
						ui.Text(s.trSig(opt.title)).Style(style.FontSize(12.5), style.FontWeight(520), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
						ui.Text(s.trSig(opt.description)).Style(style.FontSize(11), style.LineHeight(1.35), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
					})
					ui.Show(selected, func() {
						ui.Icon(kubai.Check()).Style(style.FontSize(13.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })), style.NoShrink(true))
					})
				}).OnClick(func() {
					s.newWorkspaceMode = opt.mode
					rx.newWorkspaceMode.Set(opt.mode)
					s.setNewWorkspaceMenuOpen(false)
				})
			}
		})
	})
}

func (s *desktop) newSessionStarters() {
	ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Margin(8, 0, 0, 0), style.Align(style.Stretch)).Children(func() {
		for _, starter := range []struct {
			key, title, description, prompt string
			icon                            *ui.SVG
		}{
			{"new-start-arch", "Map the repository", "Explore key packages, build setup, and main entry points.", "Explore this repository and summarize its structure, build steps, and entry points.", kubai.FolderTree()},
			{"new-start-changes", "Inspect recent changes", "Check git status and recent commits for risks or follow-ups.", "Check git status and recent commits, and highlight anything that needs attention.", kubai.GitCompare()},
			{"new-start-tests", "Run tests and diagnose", "Run the test suite, locate failures, and propose minimal fixes.", "Run the project test suite, explain any failures, and suggest minimal fixes.", kubai.FlaskConical()},
		} {
			starterPromptCard(s.pal, starter.key, s.trSig(starter.title), s.trSig(starter.description), starter.icon).
				Style(style.Grow(1), style.Basis(0)).OnClick(func() {
				s.setNewComposerDraft(s.tr(starter.prompt))
			})
		}
	})
}

func (s *desktop) conversation() {
	rx := s.rxInit()
	ui.DynamicOn(func() string {
		t, _ := s.currentReactive()
		return t.ID
	}, func(id string) {
		if id == "" {
			ui.Show(func() bool { return rx.project.Get() == "" }, s.openProjectEmpty, func() {
				s.empty(s.trSig("Start a session"), s.trSig("Create a session in the selected project to start working."),
					s.trSig("New session"), s.openNew)
			})
			return
		}
		initial := ui.Untrack(func() domain.Thread {
			t, _ := s.currentReactive()
			return t
		})
		thread := func() domain.Thread {
			if t, ok := s.currentReactive(); ok && t.ID == id {
				return t
			}
			return initial
		}
		s.sessionConversation(id, thread, s.session(id))
	})
}

func (s *desktop) sessionConversation(id string, thread func() domain.Thread, v *sessionView) {
	rx, vrx := s.rxInit(), v.rxInit()
	// A session may have cached history and disclosures before its view mounts.
	ui.Watch(rx.selected.Get, func(selected, _ string) {
		if selected != id {
			return
		}
		vrx.timelineLoaded.Set(v.timelineLoaded)
		vrx.older.Set(v.older)
		keys := make([]string, 0, len(v.expanded))
		for key, open := range v.expanded {
			if open {
				keys = append(keys, key)
			}
		}
		vrx.expanded.Replace(keys...)
	})
	active := ui.NewMemoFunc(func() domain.Run {
		_ = rx.runsRev.Get()
		run, _ := s.active(id)
		return run
	}, sameTimelineRun)
	queued := ui.NewMemoFunc(func() []domain.Run {
		_ = rx.runs.Get()
		return s.queuedAgentRuns(id)
	}, func(a, b []domain.Run) bool { return slices.EqualFunc(a, b, sameTimelineRun) })
	approvals := ui.NewMemoFunc(func() []domain.Approval {
		_ = rx.approvals.Get()
		return s.threadApprovals(id)
	}, slices.Equal)
	asyncAsks := ui.NewMemoFunc(func() []domain.Entry {
		_ = vrx.historyRev.Get()
		_ = vrx.asyncAsksRev.Get()
		return pendingAsyncUserInputEntries(v)
	}, func(a, b []domain.Entry) bool { return slices.EqualFunc(a, b, sameTimelineEntry) })
	approvalHeight := ui.NewMemo(func() float32 {
		if len(asyncAsks.Get()) > 0 {
			return 440
		}
		items := approvals.Get()
		for _, a := range items {
			if a.Method == "item/tool/requestUserInput" {
				return 440
			}
		}
		if len(items) > 0 {
			return 340
		}
		return 0
	})
	approvalInset := ui.NewSignal[float32](0)
	ui.Watch(approvalHeight.Get, func(height, _ float32) {
		if height == 0 {
			approvalInset.Set(0)
		}
	})

	root := ui.Column().Key(id+"/conversation").Style(
		style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinHeight(0), style.MinWidth(0),
		style.Background(s.chatCanvasColor), style.Overflow(style.Clip),
	)
	// The dock overlays the end of the transcript. Keep its scroll inset in
	// step with attachments, annotations, and blocking or async questions.
	_ = ui.Untrack(func() float32 { return s.composerAttachmentInset("sess-"+id, v.attachments, s.reduceMotionPeek()) })
	bottomInset := ui.NewMemo(func() float32 {
		t := thread()
		inset := float32(76)
		if t.TaskID == "" {
			inset = 186 + s.composerAttachmentInset("sess-"+id, vrx.attachments.Get(), s.reduceMotion())
			if len(vrx.annotations.Get()) > 0 {
				inset += 36
			}
		}
		return inset + approvalInset.Get()
	})
	rootSize := root.Size()
	lift := ui.NewMemo(func() float32 {
		t := thread()
		_ = vrx.historyRev.Get()
		items := queued.Get()
		launch := v.sentMessage
		isImmediate := len(items) == 1 && items[0].ID == launch.runID && launch.expectImmediate && active.Get().ID == ""
		if t.TaskID == "" && approvalHeight.Get() == 0 && !launch.hasMedia && (len(items) == 0 || isImmediate) && v.sentMessageIsLatest(items) {
			return min(48, max(0, rootSize.Get().Height-bottomInset.Get()-300))
		}
		return 0
	})
	ui.Watch(lift.Get, func(px, _ float32) { v.sentMessage.lift = px })
	inset := func() float32 { return bottomInset.Get() + lift.Get() }
	hasTimeline := ui.NewMemo(func() bool {
		_ = vrx.historyRev.Get()
		return len(v.history) > 0 || len(queued.Get()) > 0 || active.Get().ID != ""
	})
	loading := func() bool { return s.writes != nil && !vrx.timelineLoaded.Get() && !hasTimeline.Get() }
	s.watchTimelineScroll(v)
	root.Children(func() {
		ui.Show(func() bool {
			_ = rx.archivedRev.Get()
			_ = rx.prefsRev.Get()
			_ = rx.runsRev.Get()
			_ = rx.threads.Get()
			return s.isSettled(id)
		}, func() { s.chatArchivedBanner(id, thread) })

		ui.Show(loading, func() {
			s.conversationLoadingSkeleton(inset)
		}, func() {
			stage := ui.Column().Key(id+"/content-stage").Style(
				style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinHeight(0), style.MinWidth(0),
			)
			s.applyChatContentReveal(stage, 18, func() bool {
				return rx.selected.Get() == id && !rx.composingNew.Get() && !loading()
			})
			if rx.showWorkspace.Peek() && rx.page.Peek() == wsPageBrowser && active.Peek().ID == "" && len(v.history) > 0 {
				stage.Style(style.Overflow(style.Clip), style.Background(s.chatCanvasColor))
			}
			stage.Children(func() {
				ui.Show(hasTimeline, func() {
					s.timeline(thread, v, queued.Get, approvals.Get, asyncAsks.Get, inset)
				}, func() {
					ui.Dynamic(func() {
						_ = rx.language.Get()
						_ = rx.settingsRev.Get()
						s.welcomeCanvas(s.pal(), thread(), v, inset)
					})
				})
			})
			ui.Show(func() bool { return v.timelineScroll.Y() > 2 }, func() {
				lip := ui.Box().Key(id+"/conv-scroll-lip").Style(style.Position(style.Absolute), style.Top(0),
					style.Left(0), style.Right(0), style.Height(7), style.ZIndex(1)).IgnoreInput(true)
				ui.Effect(func() {
					_ = rx.appearance.Get()
					_ = s.pal()
					lip.Repaint()
				})
				lip.Draw(func(pt *ui.Painter, r ui.Rect) {
					shade := style.RGBA(20, 26, 36, 0.045)
					if s.palPeek().Dark {
						shade = style.RGBA(0, 0, 0, 0.22)
					}
					pt.FillGradient(r, ui.LinearGradient{Angle: 180, Stops: []ui.GradientStop{
						{Color: shade, At: 0}, {Color: shade.Alpha(0), At: 1},
					}}, 0)
				})
			})
		})

		dockBodyHeight := ui.NewSignal[float32](0)
		jumpVisible := false
		showJumpToLatest := ui.NewMemo(func() bool {
			_ = rx.stageAnimActive.Get()
			if s.bottomDrawerInFlight && v.listPinnedEnd {
				jumpVisible = false
				return false
			}
			scroll := v.timelineScroll
			if scroll == nil {
				jumpVisible = false
				return false
			}
			dist := scroll.MaxY() - scroll.Y()
			if dist <= 0.5 {
				jumpVisible = false
				return false
			}
			occluded := timelineOccludedBottomPx(dist, inset(), dockBodyHeight.Get())
			if jumpVisible {
				jumpVisible = occluded > jumpToLatestHideOccludePx
			} else {
				jumpVisible = occluded >= jumpToLatestShowOccludePx
			}
			return jumpVisible
		})

		ui.Column().Key(id+"/bottom-dock").Style(style.Position(style.Absolute), style.Bottom(0), style.Left(0), style.Right(0)).
			PassThrough(true).Children(func() {
			ui.Show(showJumpToLatest.Get, func() { s.jumpToLatest(v, queued.Get) })
			dockBody := ui.Column().Key(id + "/bottom-dock-body").Style(style.Width(style.Fill)).PassThrough(true)
			ui.Watch(dockBody.Size().Get, func(size, _ ui.Size) { dockBodyHeight.Set(size.Height) })
			dockBody.Children(func() {
				ui.Show(func() bool { return approvalHeight.Get() > 0 }, func() {
					viewport := ui.ScrollView().Key("approvals").Style(style.MaxHeight(approvalHeight.Get), style.Width(style.Fill), style.NoShrink(true)).PassThrough(true)
					ui.Watch(viewport.Size().Get, func(size, _ ui.Size) { approvalInset.Set(size.Height) })
					viewport.Children(func() {
						ui.Column().Style(style.Width(style.Fill), style.Padding(4, 22, 6, 22), style.Gap(8)).PassThrough(true).Children(func() {
							chatLanePassThrough(func() {
								ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
									ui.For(approvals, func(a domain.Approval) string { return a.ID }, func(a domain.Approval) {
										ui.Dynamic(func() {
											_ = rx.language.Get()
											s.approval(s.pal(), a)
										})
									})
									ui.For(asyncAsks, func(e domain.Entry) string { return e.ID }, func(e domain.Entry) {
										ui.Dynamic(func() {
											_ = rx.language.Get()
											run := active.Get()
											s.asyncUserInputCard(s.pal(), thread(), v, run, run.ID != "", e)
										})
									})
								})
							})
						})
					})
				})
				s.composer(thread, v)
			})
		})
		ui.Show(func() bool { return thread().TaskID == "" }, func() {
			t := ui.Untrack(thread)
			s.floatingPlanCapsule(t, v)
		})
	})
}

func (s *desktop) chatArchivedBanner(id string, thread func() domain.Thread) {
	ui.Row().Key(id+"/archived-banner").Style(style.Width(style.Fill), style.Padding(8, 16), style.Gap(10), style.Align(style.Center), style.NoShrink(true),
		style.BorderWidth(0, 0, 1, 0), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(p.AccentSurface.Alpha(0.65)), style.BorderColor(p.BorderSubtle))
		}),
	).Children(func() {
		ui.Icon(kubai.Archive()).Style(style.FontSize(14), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })), style.NoShrink(true))
		ui.Text(s.trSig("This session is archived. Send a new message or unarchive it to restore it to the home sidebar.")).
			Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
		settingsGlassButton(s.pal, "archived-banner-list-"+id, s.trSig("View archived"), kubai.Archive(), true, false, false, func() {
			s.openSettings(11, "")
		})
		settingsGlassButton(s.pal, "archived-banner-restore-"+id, s.trSig("Unarchive session"), kubai.RotateCcw(), true, false, false, func() {
			s.unarchiveThread(ui.Untrack(thread))
		})
	})
}

func (s *desktop) jumpToLatest(v *sessionView, queued func() []domain.Run) {
	label := func() string {
		title := s.trSig("Scroll to bottom")()
		if n := len(queued()); n > 0 {
			return fmt.Sprintf("%s · %d %s", title, n, s.trSig("queued short")())
		}
		return title
	}
	ui.Row().Style(style.Width(style.Fill), style.Justify(style.Center), style.Padding(0, 22, 10, 22)).PassThrough(true).Children(func() {
		hovered, pressed := ui.NewSignal(false), ui.NewSignal(false)
		btn := ui.ButtonBase().Key("jump-latest").Label(label).
			Style(style.Radius(999), style.BorderWidth(1), style.Cursor(style.CursorPointer), motion.PopupToward(motion.Top),
				s.palStyle(func(p palette) style.Attr {
					shadow := style.RGBA(15, 23, 42, 0.12)
					if p.Dark {
						shadow = style.RGBA(0, 0, 0, 0.40)
					}
					return style.Of(style.BorderColor(liquidGlassBorder(p)), style.Shadow(style.BoxShadow{Y: 5, Blur: 16, Color: shadow}))
				}),
			).OnHover(hovered.Set).OnPress(pressed.Set)
		btn.MaterialFunc(func() ui.Material {
			p := s.pal()
			base := style.Hex("#FFFFFF")
			if p.Dark {
				base = p.SurfaceRaised
			}
			if hovered.Get() || pressed.Get() {
				return translucentGlassMaterial(p, base, 0.94, 0.92)
			}
			return translucentGlassMaterial(p, base, 0.86, 0.84)
		})
		btn.Children(func() {
			ui.Row().Style(style.Height(30), style.Padding(0, 13), style.Gap(5), style.Radius(999), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.ChevronDown()).Style(style.FontSize(13), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.NoShrink(true))
				ui.Text(label).Style(style.FontSize(12), style.FontWeight(520), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
			})
		}).OnClick(v.scrollTimelineToEnd)
	})
}

type contentRevealAnim struct {
	generation *ui.Signal[int]
	seenGen    int
	active     bool
}

const contentRevealDuration = 260 * time.Millisecond

func (s *desktop) applyChatContentReveal(stage ui.Element, slide float32, loaded func() bool) {
	anim := &s.contentRevealAnim
	if anim.generation == nil {
		anim.generation = ui.NewSignal(s.contentRevealGen)
	}
	prog := ui.NewAnimated(1, ui.Animation{Duration: contentRevealDuration, Ease: easeOutCubic})
	direction := ui.NewSignal[float32](0)
	type revealState struct {
		generation   int
		loaded, snap bool
	}
	ui.Watch(func() revealState {
		ready := loaded == nil || loaded()
		return revealState{anim.generation.Get(), ready, s.reduceMotion() || s.themeWaveActive()}
	}, func(state, _ revealState) {
		if state.snap {
			anim.seenGen, anim.active = state.generation, false
			prog.Jump(1)
		} else if state.loaded && anim.seenGen != state.generation {
			anim.seenGen, anim.active = state.generation, true
			direction.Set(s.contentRevealDir)
			prog.Jump(0)
			prog.Set(1)
		}
	})
	ui.Watch(prog.Settled, func(settled, _ bool) {
		if settled && prog.Peek() >= 1 {
			s.contentRevealAnim.active = false
		}
	})
	stage.Style(ui.LiveOpacity(prog), ui.LivePose(func() style.Transform {
		distance := float32(14)
		if dir := direction.Get(); dir != 0 {
			distance = slide * dir
		}
		return style.Transform{Y: (1 - prog.Get()) * distance}
	}))
}

func (s *desktop) conversationLoadingSkeleton(bottomInset func() float32) {
	delay, duration := 45*time.Millisecond, 120*time.Millisecond
	if s.reduceMotionPeek() {
		duration = time.Millisecond
	}
	appear := startChatAnimation(0, ui.Animation{Delay: delay, Duration: duration, Ease: ui.Linear, NonMotion: true})
	root := ui.Column().Key("conv-loading-skeleton").Style(
		style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinHeight(0), style.MinWidth(0),
		style.PaddingTop(32), style.PaddingX(22), style.PaddingBottom(bottomInset), ui.LiveOpacity(appear),
	).IgnoreInput(true)
	root.Children(func() {
		chatLane(func() {
			ui.Column().Style(style.Width(style.Fill), style.Gap(22)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
					s.chatSkeletonBlock(style.Width(216), 38, 14, 0, func(p palette) style.Color { return p.SurfaceRaised })
				})
				ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
					ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
						s.chatSkeletonBlock(style.Width(18), 18, 9, 0, func(p palette) style.Color { return p.Border })
						s.chatSkeletonBlock(style.Width(104), 11, 5.5, 0, func(p palette) style.Color { return p.Border })
					})
					ui.Column().Style(style.Width(style.Fill), style.Gap(8), style.Padding(2, 0, 0, 26)).Children(func() {
						for i, w := range []style.Attr{style.Width(style.Fill), style.Width(420), style.Width(280)} {
							s.chatSkeletonBlock(w, 12, 6, float64(i)*0.13, func(p palette) style.Color { return p.BorderSubtle })
						}
					})
				})
				ui.Column().Style(style.Width(style.Fill), style.Gap(10), style.Opacity(0.58)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
						s.chatSkeletonBlock(style.Width(164), 34, 13, 0.25, func(p palette) style.Color { return p.SurfaceRaised })
					})
					ui.Column().Style(style.Width(style.Fill), style.Gap(8), style.Padding(0, 0, 0, 26)).Children(func() {
						s.chatSkeletonBlock(style.Width(360), 12, 6, 0.30, func(p palette) style.Color { return p.BorderSubtle })
						s.chatSkeletonBlock(style.Width(220), 12, 6, 0.42, func(p palette) style.Color { return p.BorderSubtle })
					})
				})
			})
		})
	})
}

func (s *desktop) chatSkeletonBlock(width style.Attr, height, radius float32, offset float64, color func(palette) style.Color) {
	el := ui.Box().Style(width, style.MaxWidth(style.Fill), style.Height(height), style.NoShrink(true))
	ui.Effect(func() {
		_ = s.pal()
		_ = s.reduceMotion()
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		reduced := pt.ReduceMotion() || s.rxInit().reduceMotion.Peek()
		pt.Fill(r, color(s.palPeek()).Alpha(wsBreathAt(pt.Now(), reduced, offset)), radius)
		if !reduced {
			pt.AnimationFrame()
		}
	})
}

// starterPromptCard shares the workbench glass card treatment across both empty views.
func starterPromptCard(pal func() palette, key string, title, description func() string, icon *ui.SVG) ui.Element {
	hovered, pressed := ui.NewSignal(false), ui.NewSignal(false)
	card := ui.ButtonBase().Key(key).Label(title).Style(
		style.Direction(style.Vertical), style.Align(style.Stretch), style.Justify(style.Start), style.MinWidth(0),
		style.Padding(12, 13), style.Gap(7), style.Radius(radiusCard), style.Cursor(style.CursorPointer), style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := pal()
			bd := settingsGlassCardBorder(p)
			return style.Of(style.BorderColor(bd), style.Hover(style.BorderColor(bd.Mix(p.Text, 0.14))),
				style.Pressed(style.BorderColor(bd.Mix(p.Text, 0.14))), style.FocusVisible(style.BorderColor(p.Focus)), p.TransitionAttr)
		}),
	).OnHover(hovered.Set).OnPress(pressed.Set)
	card.MaterialFunc(func() ui.Material {
		p := pal()
		if pressed.Get() || hovered.Get() {
			base := settingsSurfaceBase(p).Mix(p.Text, 0.035)
			if pressed.Get() {
				base = base.Mix(p.Text, 0.05)
			}
			return translucentGlassMaterial(p, base, 0.64, 0.58)
		}
		return settingsGlassCardMaterial(p)
	})
	return card.Children(func() {
		ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Box().Style(style.Width(23), style.Height(23), style.Radius(radiusBadge), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
				style.Background(func() style.Color { return pal().AccentSurface })).Children(func() {
				ui.Icon(icon).Style(style.FontSize(13), style.TextColor(func() style.Color { return pal().Accent }))
			})
			ui.Text(title).Style(style.Grow(1), style.MinWidth(0), style.FontSize(12.5), style.FontWeight(600),
				style.TextColor(func() style.Color { return pal().Text }), style.SingleLine(true), style.Ellipsis("…"))
		})
		ui.Text(description).Style(style.FontSize(11.5), style.LineHeight(1.45),
			style.TextColor(func() style.Color { return pal().TextMuted }), style.MaxLines(3), style.Ellipsis("…"))
	})
}

func (s *desktop) welcomeCanvas(p palette, t domain.Thread, v *sessionView, bottomInset func() float32) {
	proj := s.projectForReactive(t.ProjectID)
	effModel := s.effectiveThreadModel(t)
	modelLabel := displayModelName(s, t.Runtime, t.Model, s.runtimeSettings.ConfigFor(t.Runtime).Model)
	effEffort := s.effectiveThreadEffort(t)
	ui.Column().Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.PaddingBottom(func() float32 { return bottomInset() + 20 }), style.PaddingTop(24), style.PaddingX(22)).Children(func() {
		ui.Column().Style(style.MaxWidth(600), style.Width(style.Fill), style.Gap(16), style.Align(style.Center)).Children(func() {
			ui.Row().Style(style.Align(style.Center), style.Gap(12)).Children(func() {
				projectBadge(proj, p.Dark, 38)

				ui.Box().Style(style.Width(4), style.Height(4)).Style(style.Radius(2), style.Background(p.BorderStrong))
				heroOrbSquircle(p, "welcome-hero-orb-"+t.ID, 56, modelBrandSlug(t.Runtime, effModel))
			})

			ui.Column().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
				ui.Text(s.tr("What are we working on?")).Style(style.FontSize(24), style.FontWeight(650), style.TextColor(p.Text), style.TextAlign(style.Center))

				ui.Text(s.tr("Describe the change and how to verify it.")).Style(style.FontSize(13.5), style.TextColor(p.TextMuted), style.TextAlign(style.Center))
			})

			ui.Row().Style(style.Wrap(true), style.Justify(style.Center), style.Gap(7), style.Align(style.Center)).Children(func() {
				if branch := displayThreadBranch(t, proj); branch != "" {
					display.Tag(branch, display.TagProps{Icon: kubai.GitBranch(), Variant: display.TagOutlined, Size: ltheme.Middle})
				} else {
					display.Tag(s.tr("Local folder"), display.TagProps{Icon: kubai.Folder(), Variant: display.TagOutlined, Size: ltheme.Middle})
				}

				ui.Row().Style(style.Height(24), style.Padding(0, 8), style.Gap(6), style.Radius(7), style.Align(style.Center), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
					modelLogo(t.Runtime, effModel, 13)

					ui.Text(modelLabel).Style(style.FontSize(11.5), style.FontWeight(520), style.TextColor(p.Text), style.SingleLine(true))
				})

				if t.Role != "reviewer" && effEffort != domain.EffortDefault {
					effBg, effBorder, effFg := p.Surface, p.Border, p.Text
					if effEffort == domain.EffortUltra {
						uc := ultraAccentColor(p.Dark)
						effBg, effBorder, effFg = uc.Alpha(0.14), uc.Alpha(0.40), uc
					}

					ui.Row().Style(style.Height(24), style.Padding(0, 8), style.Gap(5), style.Radius(7), style.Align(style.Center), style.Background(effBg), style.BorderWidth(1), style.BorderColor(effBorder)).Children(func() {
						ui.Icon(kubai.Brain()).Style(style.FontSize(12.5), style.TextColor(effFg), style.NoShrink(true))

						ui.Text(s.effortLabel(effEffort)).Style(style.FontSize(11), style.FontWeight(580), style.TextColor(effFg), style.SingleLine(true))
					})
				}
				if t.Role != "reviewer" {
					s.permissionModeBadge(p, s.effectiveThreadMode(t))
				}
				if t.Worktree != "" {
					ui.Row().Style(style.Height(24), style.Padding(0, 5, 0, 8), style.Gap(4), style.Radius(7), style.Align(style.Center), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
						ui.Text(t.Worktree).Style(style.Font(p.CodeFont), style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(210))

						action.CopyButton(t.Worktree, action.CopyButtonProps{Size: ltheme.Small}).Key("welcome-copy-wt")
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
				ui.Row().Style(style.Wrap(true), style.Justify(style.Center), style.Gap(10), style.Width(style.Fill), style.Margin(6, 0, 0, 0)).Children(func() {
					for _, st := range starters {
						item := st
						starterPromptCard(s.pal, item.key, func() string { return item.title }, func() string { return item.prompt }, item.icon).Style(style.Width(188)).OnClick(func() {
							v.setDraft(item.prompt)
							s.changeDraft(t.ID)
						})
					}
				})
			}
		})
	})
}

func (v *sessionView) trackTimelineScroll(viewport ui.Element) ui.Element {
	v.rxInit()
	return viewport.TrackScroll(v.timelineScroll)
}

const (
	// jumpToLatestShowOccludePx is how many pixels of actual timeline content must
	// extend behind the overlaid bottom dock (composer/approvals) before the
	// floating "Scroll to bottom" pill appears. Scrolling only through the empty
	// resting clearance above the composer keeps the pill hidden.
	jumpToLatestShowOccludePx float32 = 12
	// jumpToLatestHideOccludePx provides subtle hysteresis so scrolling near the
	// composer top edge does not flicker the pill in and out.
	jumpToLatestHideOccludePx float32 = 4
)

func timelineOccludedBottomPx(dist, bottomInset, dockBodyHeight float32) float32 {
	if dist <= 0.5 {
		return 0
	}
	// Both sessionComposer and taskComposer reserve 4px transparent outer top
	// padding above the visible card border.
	occludeH := dockBodyHeight - 4
	if dockBodyHeight <= 0 {
		occludeH = max(0, bottomInset-52)
	}
	if occludeH < 0 {
		occludeH = 0
	}
	restingGap := max(float32(0), bottomInset-occludeH)
	return dist - restingGap
}

func (v *sessionView) canScrollToBottom() bool {
	scroll := v.timelineScroll
	return scroll != nil && scroll.MaxY()-scroll.Y() > 0.5
}

func (v *sessionView) timelineScrolling(now time.Time) bool {
	if v.timelineScroll == nil {
		return false
	}
	return v.timelineScroll.Scrolling() || now.Before(v.scrollUntil)
}

const timelineScrollQuietPeriod = 150 * time.Millisecond

func (s *desktop) watchTimelineScroll(v *sessionView) {
	c := ui.Current()
	var deadline int64
	ui.OnCleanup(func() { s.scrollingUntilNano.CompareAndSwap(deadline, 0) })
	ui.Watch(v.timelineScroll.Y, func(y, _ float32) {
		if y == v.lastTimelineY {
			return
		}
		v.lastTimelineY = y
		v.scrollUntil = c.Now().Add(timelineScrollQuietPeriod)
		// The snapshot reader checks its own clock. Publishing the deadline
		// avoids scheduling a native wakeup for each change of scroll offset.
		deadline = time.Now().Add(timelineScrollQuietPeriod).UnixNano()
		s.scrollingUntilNano.Store(deadline)
	})
}

func chatLane(build func()) {
	ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Justify(style.Center)).Children(func() {
		// Keep animated rows and their retained exit paint inside the message column.
		ui.Column().Style(style.Width(style.Fill), style.MaxWidth(760), style.MinWidth(0), style.Overflow(style.ClipX)).Children(build)
	})
}

func chatLanePassThrough(build func()) {
	ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Justify(style.Center)).PassThrough(true).Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.MaxWidth(760), style.MinWidth(0)).PassThrough(true).Children(build)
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
