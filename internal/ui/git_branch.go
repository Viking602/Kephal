package ui

import (
	"fmt"
	"strings"
	"time"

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
		return
	}
	s.topBranch.loading = true
	s.topBranch.errMsg = ""
	s.topBranch.gen++
	gen := s.topBranch.gen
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
				return
			}
			s.topBranch.branches = res.Branches
			s.topBranch.current = res.Current
			s.topBranch.detached = res.Detached
			s.topBranch.fetchedAt = time.Now()
			if res.Current != "" {
				s.applyLocalBranchSync(threadID, projectID, res.Current)
			}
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
		s.topBranch.search = ""
		s.workbench.topBranchMenuOpen = false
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
			s.pushErrorToast(fmt.Sprintf(s.tr("Failed to switch branch: %s"), err.Error()))
			return
		}
		applySuccess(res.Branch)
		s.refreshTopbarBranches(threadID, projectID, targetKey, true)
	})
}

func (s *desktop) renderTopbarBranchControl(
	c *ui.Context,
	p palette,
	t domain.Thread,
	found bool,
	proj domain.Project,
	branchLabel string,
	branchMaxW float32,
	softPillBg, softPillHov, branchBd ui.Color,
) {
	threadID, projectID, targetKey, hasGit := s.topbarGitTarget(t, found, proj)
	if !hasGit && branchLabel == "" {
		return
	}
	shownBranch := strings.TrimSpace(branchLabel)
	if s.topBranch.targetKey == targetKey && strings.TrimSpace(s.topBranch.current) != "" {
		shownBranch = strings.TrimSpace(s.topBranch.current)
	}
	if shownBranch == "" {
		return
	}
	if s.workbench.topBranchMenuOpen && s.topBranch.targetKey != targetKey && targetKey != "" {
		s.refreshTopbarBranches(threadID, projectID, targetKey, true)
	}

	switching := s.topBranch.switching != ""
	branchBtn := ui.ButtonBase(c.Key("topbar-branch-switch")).Label(s.tr("Switch Git branch")).
		Height(26).Padding(0, 9, 0, 10).Gap(5.5).Radius(13).
		AlignItems(ui.Center).MinWidth(0).Shrink(1).
		Background(softPillBg).Border(1, ui.Transparent).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	if branchBtn.Hovered() || s.workbench.topBranchMenuOpen {
		branchBtn.Background(softPillHov).BorderColor(p.Border)
	}
	branchBtn.Children(func() {
		if switching {
			paintSpinningIcon(c, "topbar-branch-spin", kubai.LoaderCircle(), 12, 12, p.Accent, time.Second, s.reduceMotion(c))
		} else {
			ui.Icon(c, kubai.GitBranch()).FontSize(12).TextColor(p.TextMuted).Shrink(0)
		}
		ui.Text(c, shownBranch).Font(p.CodeFont).FontSize(11.5).FontWeight(560).
			TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(branchMaxW).MinWidth(0).Shrink(1)
		ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
	})
	if branchBtn.Clicked() && !s.workbench.topBranchMenuOpen {
		s.topBranch.search = ""
		s.topBranch.searchFocus = true
		s.topBranch.errMsg = ""
		s.refreshTopbarBranches(threadID, projectID, targetKey, true)
	}
	if !branchBtn.Focused() && !s.workbench.topBranchMenuOpen {
		overlay.Tooltip(c, branchBtn, s.tr("Switch Git branch"), overlay.TooltipProps{})
	}
	_ = branchBd

	liquidPopover(c, "topbar-branch-pop", branchBtn, &s.workbench.topBranchMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
		branches := s.topBranch.branches
		if s.topBranch.targetKey != targetKey {
			branches = nil
		}
		if len(branches) == 0 && !s.topBranch.loading && shownBranch != "" {
			branches = []workspace.GitBranchInfo{{Name: shownBranch, Current: true}}
		}
		q := strings.ToLower(strings.TrimSpace(s.topBranch.search))
		rawQ := strings.TrimSpace(s.topBranch.search)

		var localMatches, remoteMatches []workspace.GitBranchInfo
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
		canCreate := rawQ != "" && !exactLocal && !strings.HasPrefix(rawQ, "-") && !strings.ContainsAny(rawQ, " \t\r\n")

		ui.Column(c).Width(304).Gap(6).Children(func() {
			// Header row: Git branches title + copy + refresh
			ui.Row(c).FillWidth().Padding(2, 4, 0, 6).Gap(4).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("Git branches")).FontSize(12).FontWeight(620).TextColor(p.TextMuted).SingleLine()
				if len(branches) > 0 {
					ui.Text(c, fmt.Sprintf("· %d", len(branches))).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
				}
				ui.Spacer(c)
				copyBtn := ui.ButtonBase(c.Key("topbar-branch-copy")).Label(s.tr("Copy branch name")).
					Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
				if copyBtn.Hovered() {
					copyBtn.Background(p.SurfaceHover)
				}
				copyBtn.Children(func() {
					ui.Icon(c, kubai.Copy()).FontSize(11.5).TextColor(p.TextMuted)
				}).OnClick(func() {
					c.WriteClipboard(shownBranch)
					s.pushInfoToast(fmt.Sprintf(s.tr("Copied %s"), shownBranch))
				})
				overlay.Tooltip(c, copyBtn, s.tr("Copy branch name"), overlay.TooltipProps{})

				refBtn := ui.ButtonBase(c.Key("topbar-branch-refresh")).Label(s.tr("Refresh branches")).
					Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
				if refBtn.Hovered() {
					refBtn.Background(p.SurfaceHover)
				}
				refBtn.Children(func() {
					if s.topBranch.loading {
						paintSpinningIcon(c, "topbar-branch-ref-spin", kubai.RefreshCw(), 11.5, 11.5, p.Accent, time.Second, s.reduceMotion(c))
					} else {
						ui.Icon(c, kubai.RefreshCw()).FontSize(11.5).TextColor(p.TextMuted)
					}
				}).OnClick(func() {
					s.refreshTopbarBranches(threadID, projectID, targetKey, true)
				})
				overlay.Tooltip(c, refBtn, s.tr("Refresh branches"), overlay.TooltipProps{})
			})

			// Search / filter / create branch input
			searchBg := p.Surface
			searchPill := ui.Row(c.Key("topbar-branch-search-pill")).FillWidth().Height(30).
				Padding(0, 8).Gap(6).Radius(radiusControl).AlignItems(ui.Center).
				Background(searchBg).Border(1, p.BorderSubtle).Transition(p.Transition)
			if searchPill.FocusWithin() {
				searchPill.Background(p.SurfaceRaised).BorderColor(p.Accent.Alpha(0.65))
			}
			searchPill.Children(func() {
				ui.Icon(c, kubai.Search()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
				in := glassTextInput(c.Key("topbar-branch-search"), p, &s.topBranch.search).
					Placeholder(s.tr("Filter or create branch…")).PlaceholderColor(p.TextSubtle).
					Label(s.tr("Filter or create branch…")).Grow(1).MinWidth(0).
					FontSize(12.5).TextColor(p.Text).FocusRing(false)
				if s.topBranch.searchFocus {
					s.topBranch.searchFocus = false
					in.Focus()
				}
				in.OnTextKey(func(tk ui.TextKey) bool {
					switch tk.Key {
					case ui.KeyEscape:
						s.workbench.topBranchMenuOpen = false
						return true
					case ui.KeyEnter:
						if len(localMatches) == 1 && !localMatches[0].Current {
							s.checkoutTopbarBranch(threadID, projectID, targetKey, localMatches[0].Name, false, false)
							return true
						}
						if len(localMatches) == 0 && len(remoteMatches) == 1 {
							s.checkoutTopbarBranch(threadID, projectID, targetKey, remoteMatches[0].Name, false, true)
							return true
						}
						if canCreate {
							s.checkoutTopbarBranch(threadID, projectID, targetKey, rawQ, true, false)
							return true
						}
					}
					return false
				})
				if s.topBranch.search != "" {
					clr := ui.ButtonBase(c.Key("topbar-branch-search-clr")).Label(s.tr("Clear search")).
						Size(17, 17).Radius(8.5).Center().Shrink(0).Cursor(ui.CursorPointer)
					if clr.Hovered() {
						clr.Background(p.SurfaceHover)
					}
					clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(10.5).TextColor(p.TextMuted) }).
						OnClick(func() { s.topBranch.search = ""; s.topBranch.searchFocus = true })
				}
			})

			if s.topBranch.errMsg != "" {
				ui.Row(c).FillWidth().Padding(6, 8).Gap(6).Radius(7).AlignItems(ui.Center).
					Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.28)).Children(func() {
					ui.Icon(c, kubai.CircleAlert()).FontSize(12.5).TextColor(p.Danger).Shrink(0)
					ui.Text(c, s.topBranch.errMsg).FontSize(11).TextColor(p.Danger).LineHeight(1.35).Grow(1).MinWidth(0)
				})
			}

			renderBranchRow := func(b workspace.GitBranchInfo) {
				isCur := b.Current || (!b.Remote && b.Name == shownBranch)
				isBusy := s.topBranch.switching == b.Name
				inOtherWT := !b.Remote && b.Worktree != ""
				row := ui.ButtonBase(c.Key("topbar-branch-opt-"+b.Name)).Label(b.Name).
					FillWidth().Height(32).Padding(0, 8).Gap(7).Radius(radiusControl).
					AlignItems(ui.Center).Justify(ui.Start).Disabled(switching || inOtherWT).Transition(p.Transition)
				if switching || inOtherWT {
					row.Opacity(0.55).Cursor(ui.CursorNotAllowed)
				} else {
					row.Cursor(ui.CursorPointer)
				}
				if isCur {
					row.Background(p.SidebarRowSelected)
				} else if row.Hovered() && !switching && !inOtherWT {
					row.Background(p.SurfaceHover)
				}
				row.Children(func() {
					icCol := p.IconMuted
					if isCur {
						icCol = p.Accent
					}
					if isBusy {
						paintSpinningIcon(c, "topbar-br-row-spin-"+b.Name, kubai.LoaderCircle(), 12.5, 12.5, p.Accent, time.Second, s.reduceMotion(c))
					} else {
						ui.Icon(c, kubai.GitBranch()).FontSize(12.5).TextColor(icCol).Shrink(0)
					}
					nameWeight := 500
					if isCur {
						nameWeight = 620
					}
					ui.Text(c, b.Name).Font(p.CodeFont).FontSize(12).FontWeight(nameWeight).
						TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					if inOtherWT {
						ui.Text(c, s.tr("Other worktree")).FontSize(10).TextColor(p.TextSubtle).SingleLine().Shrink(0)
					} else if isCur {
						ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
					}
				}).OnClick(func() {
					if isCur {
						s.workbench.topBranchMenuOpen = false
						return
					}
					s.checkoutTopbarBranch(threadID, projectID, targetKey, b.Name, false, b.Remote)
				})
			}

			ui.Scroll(c.Key("topbar-branch-scroll")).MaxHeight(248).FillWidth().
				Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					if s.topBranch.loading && len(branches) == 0 {
						ui.Row(c).FillWidth().Padding(16, 8).Gap(6).Center().Children(func() {
							paintSpinningIcon(c, "topbar-br-load", kubai.LoaderCircle(), 13, 13, p.Accent, time.Second, s.reduceMotion(c))
							ui.Text(c, s.tr("Loading branches…")).FontSize(12).TextColor(p.TextSubtle)
						})
						return
					}
					for _, b := range localMatches {
						renderBranchRow(b)
					}
					if len(remoteMatches) > 0 {
						ui.Text(c, s.tr("Remote branches")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).
							Padding(6, 6, 2, 6).SingleLine()
						for _, b := range remoteMatches {
							renderBranchRow(b)
						}
					}
					if len(localMatches) == 0 && len(remoteMatches) == 0 && !canCreate {
						ui.Box(c).FillWidth().Padding(14, 8).Center().Children(func() {
							ui.Text(c, s.tr("No matching branches")).FontSize(12).TextColor(p.TextSubtle)
						})
					}
					if canCreate {
						createRow := ui.ButtonBase(c.Key("topbar-branch-create")).Label(s.tr("Create & switch branch")+": "+rawQ).
							FillWidth().Height(32).Padding(0, 8).Gap(6).Radius(radiusControl).
							AlignItems(ui.Center).Justify(ui.Start).Disabled(switching).Cursor(ui.CursorPointer).
							Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Transition(p.Transition)
						if createRow.Hovered() && !switching {
							createRow.Background(p.Accent.Alpha(0.18))
						}
						createRow.Children(func() {
							ui.Icon(c, kubai.Plus()).FontSize(13).TextColor(p.Accent).Shrink(0)
							ui.Text(c, fmt.Sprintf(s.tr("Create & switch branch: %s"), rawQ)).
								FontSize(12).FontWeight(580).TextColor(p.Accent).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						}).OnClick(func() {
							s.checkoutTopbarBranch(threadID, projectID, targetKey, rawQ, true, false)
						})
					}
				})
			})
		})
	})
}
