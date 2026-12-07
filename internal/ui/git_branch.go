package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
	"kephal/internal/workspace"
)

type topBranchState struct {
	targetKey   string
	threadID    string
	projectID   string
	current     string
	detached    bool
	branches    []workspace.GitBranchInfo
	loading     bool
	switching   string
	errMsg      string
	search      string
	searchFocus bool
	gen         uint64
	fetchedAt   time.Time

	menuOpenSig *ui.Signal[bool]
	searchSig   *ui.Signal[string]
}

func (s *desktop) topBranchSignals() (*ui.Signal[bool], *ui.Signal[string]) {
	if s.topBranch.menuOpenSig == nil {
		s.topBranch.menuOpenSig = ui.NewSignal(s.workbench.topBranchMenuOpen)
	}
	if s.topBranch.searchSig == nil {
		s.topBranch.searchSig = ui.NewSignal(s.topBranch.search)
	}
	return s.topBranch.menuOpenSig, s.topBranch.searchSig
}

func (s *desktop) setTopBranchMenuOpen(on bool) {
	s.workbench.topBranchMenuOpen = on
	menuOpenSig, _ := s.topBranchSignals()
	menuOpenSig.Set(on)
	s.bumpTopBranch()
}

func (s *desktop) setTopBranchSearch(q string) {
	s.topBranch.search = q
	_, searchSig := s.topBranchSignals()
	searchSig.Set(q)
	s.bumpTopBranch()
}

func (s *desktop) topbarGitTarget(t domain.Thread, found bool, proj domain.Project) (threadID, projectID, targetKey string, hasGit bool) {
	if !s.composingNew && s.workbench.mode == "" && found {
		threadID = t.ID
		projectID = t.ProjectID
		targetKey = "thread:" + t.ID
		hasGit = proj.HasGitBaseline() || strings.TrimSpace(t.Branch) != ""
		return
	}
	if proj.ID != "" {
		projectID = proj.ID
		targetKey = "proj:" + proj.ID
		hasGit = proj.HasGitBaseline() || strings.TrimSpace(proj.Branch) != ""
		return
	}
	return "", "", "", false
}

func (s *desktop) refreshTopbarBranches(threadID, projectID, targetKey string, force bool) {
	if targetKey == "" {
		return
	}
	if !force && s.topBranch.targetKey == targetKey && s.topBranch.loading {
		return
	}
	if s.topBranch.targetKey != targetKey {
		s.topBranch.targetKey = targetKey
		s.topBranch.threadID = threadID
		s.topBranch.projectID = projectID
		s.topBranch.branches = nil
		s.topBranch.current = ""
		s.topBranch.detached = false
		s.topBranch.errMsg = ""
	}
	if s.ctx == nil || !s.connected {
		s.topBranch.loading = false
		s.bumpTopBranch()
		return
	}
	s.topBranch.loading = true
	s.topBranch.errMsg = ""
	s.topBranch.gen++
	gen := s.topBranch.gen
	s.bumpTopBranch()
	go func() {
		var res workspace.GitBranchesResult
		err := s.client.Call(s.ctx, "git.branches", "", app.GitBranchesParams{
			ThreadID:  threadID,
			ProjectID: projectID,
		}, &res)
		s.post(func() {
			if gen != s.topBranch.gen {
				return
			}
			s.topBranch.loading = false
			if err != nil {
				s.topBranch.errMsg = err.Error()
				s.bumpTopBranch()
				return
			}
			s.topBranch.branches = res.Branches
			s.topBranch.current = res.Current
			s.topBranch.detached = res.Detached
			s.topBranch.fetchedAt = time.Now()
			if res.Current != "" {
				s.applyLocalBranchSync(threadID, projectID, res.Current)
			}
			s.bumpTopBranch()
		})
	}()
}

func (s *desktop) applyLocalBranchSync(threadID, projectID, branch string) {
	branch = strings.TrimSpace(branch)
	if branch == "" {
		return
	}
	var targetDir string
	if threadID != "" {
		for i := range s.snapshot.Threads {
			if s.snapshot.Threads[i].ID == threadID {
				s.snapshot.Threads[i].Branch = branch
				targetDir = s.snapshot.Threads[i].Worktree
				if projectID == "" {
					projectID = s.snapshot.Threads[i].ProjectID
				}
				break
			}
		}
	}
	for i := range s.snapshot.Projects {
		pr := &s.snapshot.Projects[i]
		if pr.ID != projectID {
			continue
		}
		if threadID == "" || targetDir == "" || strings.EqualFold(strings.TrimSpace(pr.Path), strings.TrimSpace(targetDir)) {
			pr.Branch = branch
			if targetDir == "" {
				targetDir = pr.Path
			}
		}
		break
	}
	if targetDir != "" {
		for i := range s.snapshot.Threads {
			th := &s.snapshot.Threads[i]
			if th.ProjectID == projectID && strings.EqualFold(strings.TrimSpace(th.Worktree), strings.TrimSpace(targetDir)) {
				th.Branch = branch
			}
		}
	}
	rx := s.rxInit()
	rx.threads.Set(s.snapshot.Threads)
	rx.projects.Set(s.snapshot.Projects)
	s.bumpTopBranch()
}

func (s *desktop) checkoutTopbarBranch(threadID, projectID, targetKey, branch string, create, remote bool) {
	s.checkoutBranchAt(threadID, projectID, targetKey, branch, "", create, remote)
}

func (s *desktop) checkoutBranchAt(threadID, projectID, targetKey, branch, startPoint string, create, remote bool) {
	branch = strings.TrimSpace(branch)
	startPoint = strings.TrimSpace(startPoint)
	if branch == "" || s.topBranch.switching != "" {
		return
	}
	s.topBranch.switching = branch
	s.topBranch.errMsg = ""
	s.bumpTopBranch()

	applySuccess := func(resolvedBranch string) {
		if strings.TrimSpace(resolvedBranch) == "" {
			resolvedBranch = branch
			if remote {
				if _, bare, ok := strings.Cut(branch, "/"); ok && bare != "" {
					resolvedBranch = bare
				}
			}
		}
		s.topBranch.switching = ""
		s.topBranch.current = resolvedBranch
		s.topBranch.detached = false
		s.setTopBranchSearch("")
		s.setTopBranchMenuOpen(false)
		s.applyLocalBranchSync(threadID, projectID, resolvedBranch)
		// Update cached local branch inventory immediately for responsive re-open.
		foundLocal := false
		for i := range s.topBranch.branches {
			b := &s.topBranch.branches[i]
			if !b.Remote && b.Name == resolvedBranch {
				b.Current = true
				foundLocal = true
			} else {
				b.Current = false
			}
		}
		if !foundLocal {
			s.topBranch.branches = append([]workspace.GitBranchInfo{{Name: resolvedBranch, Current: true}}, s.topBranch.branches...)
		}
		s.bumpTopBranch()
		s.pushSaveToast(fmt.Sprintf(s.tr("Switched to branch %s"), resolvedBranch))
		s.loadChanges(true)
		s.refreshActiveGitLog()
	}

	if s.writes == nil {
		applySuccess("")
		return
	}

	var res app.GitCheckoutResult
	s.call("git.checkout", app.GitCheckoutParams{
		ThreadID:   threadID,
		ProjectID:  projectID,
		Branch:     branch,
		StartPoint: startPoint,
		Create:     create,
		Remote:     remote,
	}, &res, func(err error) {
		if err != nil {
			s.topBranch.switching = ""
			s.topBranch.errMsg = err.Error()
			s.bumpTopBranch()
			s.pushErrorToast(fmt.Sprintf(s.tr("Failed to switch branch: %s"), err.Error()))
			return
		}
		applySuccess(res.Branch)
		s.refreshTopbarBranches(threadID, projectID, targetKey, true)
	})
}

type topBranchTargetView struct {
	threadID    string
	projectID   string
	targetKey   string
	hasGit      bool
	shownBranch string
}

func topbarSoftPillColors(p palette) (bg, hover style.Color) {
	bg = style.RGBA(255, 255, 255, 0.44)
	hover = style.RGBA(255, 255, 255, 0.68)
	if p.Mono && !p.Dark {
		bg = style.RGBA(255, 255, 255, 0.36)
		hover = style.RGBA(255, 255, 255, 0.58)
	} else if p.Dark {
		bg = style.RGBA(255, 255, 255, 0.08)
		hover = style.RGBA(255, 255, 255, 0.13)
	}
	return bg, hover
}

func (s *desktop) filterTopbarBranches(targetKey, shownBranch, query string) (branches, localMatches, remoteMatches []workspace.GitBranchInfo, rawQ string, canCreate bool) {
	branches = s.topBranch.branches
	if s.topBranch.targetKey != targetKey {
		branches = nil
	}
	if len(branches) == 0 && !s.topBranch.loading && shownBranch != "" {
		branches = []workspace.GitBranchInfo{{Name: shownBranch, Current: true}}
	}
	rawQ = strings.TrimSpace(query)
	q := strings.ToLower(rawQ)
	exactLocal := false
	for _, b := range branches {
		if !b.Remote && strings.EqualFold(b.Name, rawQ) {
			exactLocal = true
		}
		if q != "" && !strings.Contains(strings.ToLower(b.Name), q) {
			continue
		}
		if b.Remote {
			remoteMatches = append(remoteMatches, b)
		} else {
			localMatches = append(localMatches, b)
		}
	}
	canCreate = rawQ != "" && !exactLocal && !strings.HasPrefix(rawQ, "-") && !strings.ContainsAny(rawQ, " \t\r\n")
	return branches, localMatches, remoteMatches, rawQ, canCreate
}

func (s *desktop) renderTopbarBranchControl(branchMaxW func() float32) {
	rx := s.rxInit()
	menuOpenSig, searchSig := s.topBranchSignals()
	maxWFn := branchMaxW
	if maxWFn == nil {
		maxWFn = func() float32 { return 148 }
	}

	targetMemo := ui.NewMemo(func() topBranchTargetView {
		composingNew := rx.composingNew.Get()
		wbMode := rx.workbenchMode.Get()
		_ = rx.workbenchRev.Get()
		t, found := s.currentReactive()
		projID := rx.project.Get()
		_ = rx.projects.Get()
		_ = rx.topBranchRev.Get()

		var proj domain.Project
		var branchLabel string
		if composingNew {
			proj = s.projectFor(projID)
			branchLabel = strings.TrimSpace(proj.Branch)
		} else if wbMode != "" {
			proj = s.projectFor(s.activeBoardProjectID())
			branchLabel = strings.TrimSpace(proj.Branch)
		} else if found {
			proj = s.projectFor(t.ProjectID)
			branchLabel = displayThreadBranch(t, proj)
		} else if projID != "" {
			proj = s.projectFor(projID)
			branchLabel = strings.TrimSpace(proj.Branch)
		}

		threadID, projectID, targetKey, hasGit := s.topbarGitTarget(t, found, proj)
		shownBranch := strings.TrimSpace(branchLabel)
		if s.topBranch.targetKey == targetKey && strings.TrimSpace(s.topBranch.current) != "" {
			shownBranch = strings.TrimSpace(s.topBranch.current)
		}
		return topBranchTargetView{
			threadID:    threadID,
			projectID:   projectID,
			targetKey:   targetKey,
			hasGit:      hasGit,
			shownBranch: shownBranch,
		}
	})

	// Keep menuOpenSig synced when external code toggles s.workbench.topBranchMenuOpen + bumpTopBranch().
	ui.Watch(rx.topBranchRev.Get, func(_, _ uint64) {
		if menuOpenSig.Peek() != s.workbench.topBranchMenuOpen {
			menuOpenSig.Set(s.workbench.topBranchMenuOpen)
		}
		if searchSig.Peek() != s.topBranch.search {
			searchSig.Set(s.topBranch.search)
		}
	})

	// Sync popover open/close back to plain state and trigger fresh branch fetch on open or target change.
	type branchFetchWatch struct {
		open      bool
		targetKey string
	}
	ui.Watch(func() branchFetchWatch {
		return branchFetchWatch{
			open:      menuOpenSig.Get(),
			targetKey: targetMemo.Get().targetKey,
		}
	}, func(cur, prev branchFetchWatch) {
		s.workbench.topBranchMenuOpen = cur.open
		if !cur.open {
			return
		}
		tg := targetMemo.Peek()
		if !prev.open {
			s.topBranch.search = ""
			if searchSig.Peek() != "" {
				searchSig.Set("")
			}
			s.topBranch.searchFocus = true
			s.topBranch.errMsg = ""
			s.refreshTopbarBranches(tg.threadID, tg.projectID, tg.targetKey, true)
			return
		}
		if s.topBranch.targetKey != tg.targetKey && tg.targetKey != "" {
			s.refreshTopbarBranches(tg.threadID, tg.projectID, tg.targetKey, true)
		}
	})

	ui.Show(func() bool {
		tg := targetMemo.Get()
		return (tg.hasGit || tg.shownBranch != "") && tg.shownBranch != ""
	}, func() {
		c := ui.Current()
		switchingFn := func() bool {
			_ = rx.topBranchRev.Get()
			return s.topBranch.switching != ""
		}

		branchBtn := ui.ButtonBase().Key("topbar-branch-switch").Label(s.trSig("Switch Git branch")).Style(
			style.Height(26),
			style.Padding(0, 9, 0, 10),
			style.Gap(5.5),
			style.Radius(13),
			style.Align(style.Center),
			style.MinWidth(0),
			style.Shrink(1),
			style.BorderWidth(1),
			style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				softPillBg, softPillHov := topbarSoftPillColors(p)
				if menuOpenSig.Get() {
					return style.Of(
						style.Background(softPillHov),
						style.BorderColor(p.Border),
						p.TransitionAttr,
					)
				}
				return style.Of(
					style.Background(softPillBg),
					style.BorderColor(style.Transparent),
					style.Hover(
						style.Background(softPillHov),
						style.BorderColor(p.Border),
					),
					p.TransitionAttr,
				)
			}),
		)
		branchBtn.Children(func() {
			ui.Show(switchingFn, func() {
				paintSpinningIcon(
					"topbar-branch-spin",
					kubai.LoaderCircle(),
					12, 12,
					s.palColor(func(p palette) style.Color { return p.Accent }),
					time.Second,
					s.reduceMotion,
				)
			})
			ui.Show(func() bool { return !switchingFn() }, func() {
				ui.Icon(kubai.GitBranch()).Style(
					style.FontSize(12),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.NoShrink(true),
				)
			})
			ui.Text(func() string { return targetMemo.Get().shownBranch }).Style(
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontSize(11.5),
				style.FontWeight(560),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				style.SingleLine(true),
				style.Ellipsis("…"),
				style.MaxWidth(maxWFn),
				style.MinWidth(0),
				style.Shrink(1),
			)
			ui.Icon(kubai.ChevronDown()).Style(
				style.FontSize(10.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.NoShrink(true),
			)
		})
		overlay.Tooltip(branchBtn, s.trSig("Switch Git branch"), overlay.TooltipProps{})

		liquidPopover("topbar-branch-pop", branchBtn, menuOpenSig, overlay.Bottom, s.pal, s.themeWaveActive, func() {
			ui.Column().Style(style.Width(304), style.Gap(6)).Children(func() {
				// Header row: Git branches title + count + copy + refresh
				ui.Row().Style(style.Width(style.Fill), style.Padding(2, 4, 0, 6), style.Gap(4), style.Align(style.Center)).Children(func() {
					ui.Text(s.trSig("Git branches")).Style(
						style.FontSize(12),
						style.FontWeight(620),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true),
					)
					ui.Show(func() bool {
						_ = rx.topBranchRev.Get()
						tg := targetMemo.Get()
						branches, _, _, _, _ := s.filterTopbarBranches(tg.targetKey, tg.shownBranch, "")
						return len(branches) > 0
					}, func() {
						ui.Text(func() string {
							_ = rx.topBranchRev.Get()
							tg := targetMemo.Get()
							branches, _, _, _, _ := s.filterTopbarBranches(tg.targetKey, tg.shownBranch, "")
							return fmt.Sprintf("· %d", len(branches))
						}).Style(
							style.FontSize(11),
							style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true),
						)
					})
					ui.Spacer()
					copyBtn := ui.ButtonBase().Key("topbar-branch-copy").Label(s.trSig("Copy branch name")).Style(
						style.Width(22),
						style.Height(22),
						style.Radius(6),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							return style.Hover(style.Background(s.pal().SurfaceHover))
						}),
					)
					copyBtn.Children(func() {
						ui.Icon(kubai.Copy()).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					}).OnClick(func() {
						br := targetMemo.Peek().shownBranch
						c.Clipboard().SetText(br)
						s.pushInfoToast(fmt.Sprintf(s.tr("Copied %s"), br))
					})
					overlay.Tooltip(copyBtn, s.trSig("Copy branch name"), overlay.TooltipProps{})

					loadingFn := func() bool {
						_ = rx.topBranchRev.Get()
						return s.topBranch.loading
					}
					refBtn := ui.ButtonBase().Key("topbar-branch-refresh").Label(s.trSig("Refresh branches")).Style(
						style.Width(22),
						style.Height(22),
						style.Radius(6),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							return style.Hover(style.Background(s.pal().SurfaceHover))
						}),
					)
					refBtn.Children(func() {
						ui.Show(loadingFn, func() {
							paintSpinningIcon(
								"topbar-branch-ref-spin",
								kubai.RefreshCw(),
								11.5, 11.5,
								s.palColor(func(p palette) style.Color { return p.Accent }),
								time.Second,
								s.reduceMotion,
							)
						})
						ui.Show(func() bool { return !loadingFn() }, func() {
							ui.Icon(kubai.RefreshCw()).Style(
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
						})
					}).OnClick(func() {
						tg := targetMemo.Peek()
						s.refreshTopbarBranches(tg.threadID, tg.projectID, tg.targetKey, true)
					})
					overlay.Tooltip(refBtn, s.trSig("Refresh branches"), overlay.TooltipProps{})
				})

				// Search / filter / create branch input
				searchPill := ui.Row().Key("topbar-branch-search-pill").Style(
					style.Width(style.Fill),
					style.Height(30),
					style.Padding(0, 8),
					style.Gap(6),
					style.Align(style.Center),
				)
				styleGlassField(searchPill, s.pal, nil)
				searchPill.Children(func() {
					ui.Icon(kubai.Search()).Style(
						style.FontSize(12.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.NoShrink(true),
					)
					in := glassTextInput(s.pal, searchSig)
					in.Placeholder(s.trSig("Filter or create branch…")).
						OnChange(func() {
							s.topBranch.search = searchSig.Peek()
						}).
						OnTextKey(func(tk ui.TextKey) bool {
							switch tk.Key {
							case ui.KeyEscape:
								s.setTopBranchMenuOpen(false)
								return true
							case ui.KeyEnter:
								tg := targetMemo.Peek()
								_, localMatches, remoteMatches, rawQ, canCreate := s.filterTopbarBranches(tg.targetKey, tg.shownBranch, tk.Text())
								if len(localMatches) == 1 && !localMatches[0].Current {
									s.checkoutTopbarBranch(tg.threadID, tg.projectID, tg.targetKey, localMatches[0].Name, false, false)
									return true
								}
								if len(localMatches) == 0 && len(remoteMatches) == 1 {
									s.checkoutTopbarBranch(tg.threadID, tg.projectID, tg.targetKey, remoteMatches[0].Name, false, true)
									return true
								}
								if canCreate {
									s.checkoutTopbarBranch(tg.threadID, tg.projectID, tg.targetKey, rawQ, true, false)
									return true
								}
							}
							return false
						})
					in.Key("topbar-branch-search").
						Label(s.trSig("Filter or create branch…")).
						FocusRing(false).
						AutoFocus().
						Style(
							style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.Grow(1),
							style.MinWidth(0),
							style.FontSize(12.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					ui.Watch(rx.topBranchRev.Get, func(_, _ uint64) {
						if s.topBranch.searchFocus {
							s.topBranch.searchFocus = false
							in.Focus()
						}
					})
					ui.Show(func() bool { return searchSig.Get() != "" }, func() {
						clr := ui.ButtonBase().Key("topbar-branch-search-clr").Label(s.trSig("Clear search")).Style(
							style.Width(17),
							style.Height(17),
							style.Radius(8.5),
							style.Align(style.Center),
							style.Justify(style.Center),
							style.NoShrink(true),
							style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								return style.Hover(style.Background(s.pal().SurfaceHover))
							}),
						)
						clr.Children(func() {
							ui.Icon(kubai.X()).Style(
								style.FontSize(10.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
						}).OnClick(func() {
							s.topBranch.searchFocus = true
							s.setTopBranchSearch("")
							in.Focus()
						})
					})
				})

				ui.Show(func() bool {
					_ = rx.topBranchRev.Get()
					return s.topBranch.errMsg != ""
				}, func() {
					ui.Row().Style(
						style.Width(style.Fill),
						style.Padding(6, 8),
						style.Gap(6),
						style.Radius(7),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.Background(p.DangerSurface),
								style.BorderColor(p.Danger.Alpha(0.28)),
							)
						}),
					).Children(func() {
						ui.Icon(kubai.CircleAlert()).Style(
							style.FontSize(12.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })),
							style.NoShrink(true),
						)
						ui.Text(func() string {
							_ = rx.topBranchRev.Get()
							return s.topBranch.errMsg
						}).Style(
							style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })),
							style.LineHeight(1.35),
							style.Grow(1),
							style.MinWidth(0),
						)
					})
				})

				ui.ScrollView().Key("topbar-branch-scroll").Style(
					style.MaxHeight(248),
					style.Width(style.Fill),
					style.Padding(0, scrollbarCompactGutter, 0, 0),
				).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
						ui.Dynamic(func() {
							_ = rx.topBranchRev.Get()
							_ = rx.language.Get()
							tg := targetMemo.Get()
							qStr := searchSig.Get()
							p := s.pal()
							switching := s.topBranch.switching != ""
							branches, localMatches, remoteMatches, rawQ, canCreate := s.filterTopbarBranches(tg.targetKey, tg.shownBranch, qStr)

							if s.topBranch.loading && len(branches) == 0 {
								ui.Row().Style(style.Width(style.Fill), style.Padding(16, 8), style.Gap(6), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
									paintSpinningIcon("topbar-br-load", kubai.LoaderCircle(), 13, 13, p.Accent, time.Second, s.reduceMotion)
									ui.Text(s.tr("Loading branches…")).Style(style.FontSize(12), style.TextColor(p.TextSubtle))
								})
								return
							}

							renderBranchRow := func(b workspace.GitBranchInfo) {
								isCur := b.Current || (!b.Remote && b.Name == tg.shownBranch)
								isBusy := s.topBranch.switching == b.Name
								inOtherWT := !b.Remote && b.Worktree != ""
								rowDisabled := switching || inOtherWT
								attrs := []style.Attr{
									style.Width(style.Fill),
									style.Height(32),
									style.Padding(0, 8),
									style.Gap(7),
									style.Radius(radiusControl),
									style.Align(style.Center),
									style.Justify(style.Start),
									p.TransitionAttr,
								}
								if rowDisabled {
									attrs = append(attrs, ui.LiveOpacity(0.55), style.Cursor(style.CursorNotAllowed))
								} else {
									attrs = append(attrs, style.Cursor(style.CursorPointer))
								}
								if isCur {
									attrs = append(attrs, style.Background(p.SidebarRowSelected))
								} else if !rowDisabled {
									attrs = append(attrs, style.Hover(style.Background(p.SurfaceHover)))
								}
								row := ui.ButtonBase().Key("topbar-branch-opt-"+b.Name).Label(b.Name).Disabled(rowDisabled).Style(attrs...)
								row.Children(func() {
									icCol := p.IconMuted
									if isCur {
										icCol = p.Accent
									}
									if isBusy {
										paintSpinningIcon("topbar-br-row-spin-"+b.Name, kubai.LoaderCircle(), 12.5, 12.5, p.Accent, time.Second, s.reduceMotion)
									} else {
										ui.Icon(kubai.GitBranch()).Style(style.FontSize(12.5), style.TextColor(icCol), style.NoShrink(true))
									}
									nameWeight := 500
									if isCur {
										nameWeight = 620
									}
									ui.Text(b.Name).Style(style.Font(p.CodeFont), style.FontSize(12), style.FontWeight(style.Weight(nameWeight)), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
									if inOtherWT {
										ui.Text(s.tr("Other worktree")).Style(style.FontSize(10), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))
									} else if isCur {
										ui.Icon(kubai.Check()).Style(style.FontSize(13), style.TextColor(p.Accent), style.NoShrink(true))
									}
								}).OnClick(func() {
									if isCur {
										s.setTopBranchMenuOpen(false)
										return
									}
									s.checkoutTopbarBranch(tg.threadID, tg.projectID, tg.targetKey, b.Name, false, b.Remote)
								})
							}

							for _, b := range localMatches {
								renderBranchRow(b)
							}
							if len(remoteMatches) > 0 {
								ui.Text(s.tr("Remote branches")).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(p.TextSubtle), style.Padding(6, 6, 2, 6), style.SingleLine(true))
								for _, b := range remoteMatches {
									renderBranchRow(b)
								}
							}
							if len(localMatches) == 0 && len(remoteMatches) == 0 && !canCreate {
								ui.Box().Style(style.Width(style.Fill), style.Padding(14, 8), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
									ui.Text(s.tr("No matching branches")).Style(style.FontSize(12), style.TextColor(p.TextSubtle))
								})
							}
							if canCreate {
								createAttrs := []style.Attr{
									style.Width(style.Fill),
									style.Height(32),
									style.Padding(0, 8),
									style.Gap(6),
									style.Radius(radiusControl),
									style.Align(style.Center),
									style.Justify(style.Start),
									style.Cursor(style.CursorPointer),
									style.Background(p.AccentSurface),
									style.BorderWidth(1),
									style.BorderColor(p.Accent.Alpha(0.32)),
									p.TransitionAttr,
								}
								if !switching {
									createAttrs = append(createAttrs, style.Hover(style.Background(p.Accent.Alpha(0.18))))
								}
								createRow := ui.ButtonBase().Key("topbar-branch-create").Label(s.tr("Create & switch branch")+": "+rawQ).Disabled(switching).Style(createAttrs...)
								createRow.Children(func() {
									ui.Icon(kubai.Plus()).Style(style.FontSize(13), style.TextColor(p.Accent), style.NoShrink(true))
									ui.Textf(s.tr("Create & switch branch: %s"), rawQ).
										Style(style.FontSize(12), style.FontWeight(580), style.TextColor(p.Accent), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
								}).OnClick(func() {
									s.checkoutTopbarBranch(tg.threadID, tg.projectID, tg.targetKey, rawQ, true, false)
								})
							}
						})
					})
				})
			})
		})
	})
}
