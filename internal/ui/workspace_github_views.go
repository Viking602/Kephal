package ui

import (
	"fmt"
	"path"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// --- Shared Frosted & Liquid Glass Micro-Helpers for Right Dock Panels ---

func (s *desktop) ghGlassBypass() bool {
	return s.workbench.stageAnim.active
}

func (s *desktop) ghGhostIconBtn(c *ui.Context, p palette, key, tip string, icon *ui.SVG, active, busy bool) ui.Element {
	bypass := s.ghGlassBypass()
	reduceMotion := s.reduceMotion(c)
	btn := ui.ButtonBase(c.Key(key)).Label(tip).Disabled(busy).
		Size(26, 26).Radius(radiusControl).Center().Shrink(0).Cursor(ui.CursorPointer)
	applyGlassButtonMotion(btn, p, reduceMotion, true)
	icCol := p.IconMuted
	if active {
		btn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceRaised, true, bypass)).
			Border(1, floatingDockGlassBorder(p))
		icCol = p.Accent
	} else if btn.Hovered() && !busy {
		btn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypass)).
			Border(1, floatingDockGlassBorder(p).Alpha(0.65))
		icCol = p.Text
	} else {
		btn.Border(1, ui.Transparent)
	}
	btn.Children(func() {
		ic := ui.Icon(c, icon).Size(13, 13).FontSize(13).TextColor(icCol)
		if busy {
			ic.Rotate(wsSpinAngle(c, reduceMotion))
		}
	})
	overlay.Tooltip(c, btn, tip, overlay.TooltipProps{})
	return btn
}

func (s *desktop) ghLiquidPillBtn(c *ui.Context, p palette, key, label string, icon *ui.SVG, active, accent, danger bool) ui.Element {
	bypass := s.ghGlassBypass()
	reduceMotion := s.reduceMotion(c)
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(26).Padding(0, 9).Gap(5).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer)
	applyGlassButtonMotion(btn, p, reduceMotion, false)
	tint := floatingDockGlassTint(p, active)
	bd := floatingDockGlassBorder(p)
	fg := p.TextMuted
	icCol := p.IconMuted
	switch {
	case danger:
		tint = p.Danger.Alpha(0.14)
		bd = p.Danger.Alpha(0.32)
		fg = p.Danger
		icCol = p.Danger
	case active || accent:
		tint = p.Accent.Alpha(0.14)
		bd = p.Accent.Alpha(0.35)
		fg = p.Accent
		icCol = p.Accent
	case btn.Hovered():
		fg = p.Text
		icCol = p.Text
	}
	if active || accent || danger || btn.Hovered() {
		btn.Material(liquidPillMaterial(p, tint, p.SurfaceRaised, true, bypass)).
			Border(1, bd)
	} else {
		btn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.Surface, true, bypass)).
			Border(1, floatingDockGlassBorder(p).Alpha(0.7))
	}
	btn.Children(func() {
		if icon != nil {
			ui.Icon(c, icon).FontSize(12).TextColor(icCol).Shrink(0)
		}
		ui.Text(c, label).FontSize(11.5).FontWeight(530).TextColor(fg).SingleLine()
	})
	return btn
}

// ghComposerSubmitBtn renders a crisp, refined Vortex-style primary submit pill for
// PR/Issue Liquid Glass composers (subtle frosted capsule when empty, luminous gradient CTA when ready).
func (s *desktop) ghComposerSubmitBtn(c *ui.Context, p palette, key, label string, enabled, loading bool, onClick func()) {
	reduceMotion := s.reduceMotion(c)
	btn := ui.ButtonBase(c.Key(key)).Label(label).Disabled(!enabled || loading).
		Height(28).Padding(0, 12).Gap(5).Radius(radiusControl).AlignItems(ui.Center).Shrink(0)
	if enabled && !loading {
		btn.Cursor(ui.CursorPointer)
		applyGlassButtonMotion(btn, p, reduceMotion, false)
		hov := btn.Hovered()
		btn.Draw(func(pt *ui.Painter, r ui.Rect) {
			drawAtelierPrimaryCTA(pt, r, p, radiusControl, hov)
		})
	} else {
		btn.Cursor(ui.CursorNotAllowed).
			Background(p.Surface.Alpha(0.55)).
			Border(1, p.BorderSubtle.Alpha(0.75))
	}
	fg := ui.Hex("#FFFFFF")
	if !enabled || loading {
		fg = p.TextSubtle.Alpha(0.75)
	} else if p.Dark {
		fg = p.Text
	}
	btn.Children(func() {
		if loading {
			wsSpinnerRing(c, p, key+"-spin", 12, fg, reduceMotion)
		} else {
			ui.Icon(c, kubai.SendHorizontal()).FontSize(12).TextColor(fg).Shrink(0)
		}
		ui.Text(c, label).FontSize(12).FontWeight(590).TextColor(fg).SingleLine()
	}).OnClick(onClick)
}

// --- PR Panel View ---

type (
	wsPRNumMatch      struct{ threadID string; num int }
	wsPRTitleMatch    struct{ threadID string; num int }
	wsIssueNumMatch   struct{ threadID string; num int }
	wsIssueTitleMatch struct{ threadID string; num int }
)

func (s *desktop) prPanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	pv.gh.ensureDefaults()
	if !pv.gh.prLoaded && !pv.gh.prLoading && s.ctx != nil {
		s.loadGitHubPRs(t.ID, false)
	}

	reduceMotion := s.reduceMotion(c)
	rank := 0
	viewKey := "pr-list"
	if pv.gh.prSelected > 0 {
		rank = 1
		viewKey = fmt.Sprintf("pr-detail-%d", pv.gh.prSelected)
	}
	navKey := "ws-pr-nav-" + t.ID
	host := ui.Column(c.Key("pr-view-host-" + t.ID)).Grow(1).FillWidth().MinHeight(0).Clip()
	nav := s.evalPaneNavTransition(c, host, navKey, viewKey, rank, reduceMotion)
	listScroll := ui.Local(host, "pr-list-scroll-state-"+t.ID, func() ui.ScrollState { return ui.ScrollState{} })
	host.Children(func() {
		stage := ui.Column(c.Key("pr-view-stage-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
		if nav.ReduceMotion && nav.InFlight {
			stage.Opacity(nav.StageAlpha)
		}
		stage.Children(func() {
			if pv.gh.prSelected > 0 {
				s.prDetailView(c, p, t, pv, host, navKey, nav)
				return
			}
			s.prListView(c, p, t, pv, host, navKey, nav, listScroll)
		})
	})
}

func (s *desktop) prListView(c *ui.Context, p palette, t domain.Thread, pv *panelView, navHost ui.Element, navKey string, nav paneNavSnapshot, listScroll *ui.ScrollState) {
	defer clearPaneNavPendingRestore(navHost, navKey)
	bypass := s.ghGlassBypass()
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	kbdFlight := paneNavKeyboardFlight(navHost, navKey)

	// Airy frosted toolbar: Liquid Glass segmented filter + quiet Create & Refresh
	ui.Column(c).Padding(10, 14, 9, 14).Gap(8).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(liquidGlassBorder(p).Alpha(0.45)).Children(func() {
		ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
			filters := []struct{ id, label string }{
				{"open", s.tr("Open")},
				{"merged", s.tr("Merged")},
				{"closed", s.tr("Closed")},
				{"all", s.tr("All")},
			}
			trackBg, trackBorder := glassChoiceTrackColors(p)
			filterTrack := ui.Row(c.Key("pr-filter-track-"+t.ID)).Padding(2).Gap(2).Radius(radiusPill).
				Background(trackBg).Border(1, trackBorder).Shrink(0)
			var filterItems []elasticPillItem
			var filterGlide bool
			paintFilterPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
				paintLiquidElasticPill(pt, p, pr, pr.H/2, floatingDockGlassBorder(p), ui.Transparent, 0, bypass, alpha)
			}
			filterTrack.Children(func() {
				for _, fl := range filters {
					f := fl
					active := pv.gh.prFilter == f.id
					btn := ui.ButtonBase(c.Key("pr-filter-"+f.id)).Label(f.label).
						Height(22).Padding(0, 8).Radius(radiusPill).Center().Border(1, ui.Transparent).Cursor(ui.CursorPointer)
					applyGlassButtonMotion(btn, p, reduceMotion, false)
					filterItems = append(filterItems, elasticPillItem{Key: f.id, El: btn})
					fg := p.TextMuted
					if active {
						paintElasticPillFallback(btn, &filterGlide, 0, paintFilterPill)
						fg = p.Text
					} else if btn.Hovered() {
						btn.Background(p.SurfaceHover.Alpha(0.55))
						fg = p.Text
					}
					btn.Children(func() {
						ui.Text(c, f.label).FontSize(11).FontWeight(490).TextColor(fg).SingleLine()
					}).OnClick(func() {
						if pv.gh.prFilter != f.id {
							pv.gh.prFilter = f.id
							pv.gh.prList = nil
							s.loadGitHubPRs(t.ID, true)
						}
					})
				}
			})
			filterSnap := attachElasticPill(filterTrack, "pr-filter-"+t.ID, pv.gh.prFilter, filterItems, elasticPillOpts{
				Axis:            elasticPillHorizontal,
				MaxCrossSqueeze: 0.15,
				ReduceMotion:    reduceMotion,
				Instant:         p.Transition.Duration < 0 || s.themeWave.active,
			}, paintFilterPill)
			filterGlide = filterSnap.Active

			ui.Spacer(c)

			s.ghLiquidPillBtn(c, p, "pr-toggle-create", s.tr("Create PR"), kubai.Plus(), pv.gh.prCreating, false, false).
				OnClick(func() { pv.gh.prCreating = !pv.gh.prCreating })

			s.ghGhostIconBtn(c, p, "pr-refresh", s.tr("Refresh"), kubai.RefreshCw(), false, pv.gh.prLoading).
				OnClick(func() { s.loadGitHubPRs(t.ID, true) })
		})

		// Search + subtle repo switcher chip
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Children(func() {
				glassFieldInput(c.Key("pr-search"), p, &pv.gh.prSearch, field.InputProps{
					Placeholder: s.tr("Filter PRs…"),
					Prefix:      kubai.Search(),
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Label(s.tr("Filter PRs…"))
			})
			repoLbl := pv.gh.repoSlug
			if repoLbl == "" {
				repoLbl = "owner/repo"
			}
			repoBtn := ui.ButtonBase(c.Key("pr-edit-repo")).Label(s.tr("Change repository")).
				Height(26).Padding(0, 8).Gap(5).Radius(7.5).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if repoBtn.Hovered() || pv.gh.repoEdit {
				repoBtn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypass)).
					Border(1, floatingDockGlassBorder(p))
			} else {
				repoBtn.Background(p.Surface.Alpha(0.35)).Border(1, liquidGlassBorder(p).Alpha(0.5))
			}
			repoBtn.Children(func() {
				ui.Icon(c, kubai.FolderGit2()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, repoLbl).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(135)
			}).OnClick(func() {
				pv.gh.repoEdit = !pv.gh.repoEdit
				if pv.gh.repoEdit {
					pv.gh.repoDraft = pv.gh.repoSlug
				}
			})
		})

		if pv.gh.repoEdit {
			s.renderGitHubRepoEditor(c, p, t, pv, true)
		}
	})

	if pv.gh.prCreating {
		s.renderCreatePRForm(c, p, t, pv)
	}

	if pv.gh.prLoading && len(pv.gh.prList) == 0 {
		s.wsLoadingView(c, p, "pr-list-loading", s.tr("Loading pull requests…"), 3)
		return
	}

	if pv.gh.prLoaded && !pv.gh.ghAvailable && len(pv.gh.prList) == 0 {
		s.wsEmptyState(c, p, "pr-gh-missing", kubai.GitPullRequest(), s.tr("GitHub CLI required"),
			firstNonEmptyUI(pv.gh.ghAuthErr, "安装 gh 并运行 gh auth login 即可管理 PR、评审、CI 检查与合并。"), s.tr("Refresh"), func() {
				s.loadGitHubPRs(t.ID, true)
			})
		return
	}
	if pv.gh.prLoaded && !pv.gh.ghAuthed && pv.gh.ghAuthErr != "" && len(pv.gh.prList) == 0 {
		s.wsEmptyState(c, p, "pr-gh-unauthed", kubai.ShieldAlert(), s.tr("GitHub CLI required"),
			pv.gh.ghAuthErr, s.tr("Refresh"), func() {
				s.loadGitHubPRs(t.ID, true)
			})
		return
	}
	if pv.gh.prLoaded && pv.gh.repoSlug == "" && len(pv.gh.prList) == 0 {
		ui.Column(c).Grow(1).FillWidth().Padding(24, 20).Gap(12).Center().Children(func() {
			s.wsEmptyState(c, p, "pr-no-repo", kubai.FolderGit2(), s.tr("No GitHub repository detected"),
				s.tr("Enter owner/repo (e.g. owner/repo)"), "", nil)
			ui.Box(c).FillWidth().MaxWidth(320).Children(func() {
				s.renderGitHubRepoEditor(c, p, t, pv, true)
			})
		})
		return
	}

	query := strings.ToLower(strings.TrimSpace(pv.gh.prSearch))
	filtered := make([]app.GitHubPRSummary, 0, len(pv.gh.prList))
	for _, pr := range pv.gh.prList {
		if query != "" {
			hay := strings.ToLower(fmt.Sprintf("#%d %s %s %s %s", pr.Number, pr.Title, pr.HeadRef, pr.Author, strings.Join(pr.Labels, " ")))
			if !strings.Contains(hay, query) {
				continue
			}
		}
		filtered = append(filtered, pr)
	}

	if len(filtered) == 0 {
		if query != "" {
			if pv.gh.prLoading {
				wsShimmerBar(c, p, "pr-search-sync-bar", reduceMotion)
			}
			s.wsEmptyState(c, p, "pr-search-empty", kubai.Search(), s.tr("No matching pull requests"),
				s.tr("Try another keyword or clear the search filter."), s.tr("Clear search"), func() {
					pv.gh.prSearch = ""
				})
			return
		}
		if !pv.gh.prLoading {
			s.wsEmptyState(c, p, "pr-list-empty", kubai.GitPullRequest(), s.tr("No pull requests found"),
				s.tr("No pull requests under this filter yet."), s.tr("Refresh"), func() {
					s.loadGitHubPRs(t.ID, true)
				})
			return
		}
	}

	if pv.gh.prLoading {
		wsShimmerBar(c, p, "pr-sync-bar", reduceMotion)
	}

	// Clean hairline-separated PR list directly on frosted glass canvas
	listWrap := ui.Column(c.Key("pr-list-body-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
	if nav.InFlight && nav.Direction < 0 && !nav.ReduceMotion {
		listWrap.Opacity(nav.ListAlpha)
	}
	listWrap.Children(func() {
		ui.Scroll(c.Key("pr-list-scroll")).TrackScroll(listScroll).Grow(1).FillWidth().MinHeight(0).Padding(8, 12, 16, 12).Children(func() {
			ui.Column(c).FillWidth().Gap(2).Children(func() {
				for i, item := range filtered {
					pr := item
					rowKey := fmt.Sprintf("pr-%d", pr.Number)
					row := ui.ButtonBase(c.Key(fmt.Sprintf("pr-card-%d", pr.Number))).Label(pr.Title).
						FillWidth().Padding(11, 12).Radius(11).Column().Gap(5).AlignItems(ui.Stretch).
						Cursor(ui.CursorPointer)
					consumePaneNavRestoreRow(navHost, navKey, rowKey, row)
					applyGlassButtonMotion(row, p, reduceMotion, false)
					hovered := row.Hovered()
					if hovered {
						row.Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceHover, true, bypass)).
							Border(1, floatingDockGlassBorder(p)).
							Shadow(0, 3, 12, 0, floatingDockGlassShadow(p))
					} else if pr.IsCurrentBranch {
						row.Background(p.Accent.Alpha(0.055)).Border(1, p.Accent.Alpha(0.22))
					} else {
						row.Border(1, ui.Transparent)
					}
					row.Children(func() {
						ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Start).Children(func() {
							stCol := prStateColor(p, pr.State, pr.IsDraft)
							ui.Icon(c, kubai.GitPullRequest()).FontSize(14.5).TextColor(stCol).Margin(2, 0, 0, 0).Shrink(0)
							ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
								ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
									applySharedNavText(
										ui.Text(c.Key(fmt.Sprintf("pr-row-num-%d", pr.Number)), fmt.Sprintf("#%d", pr.Number)).Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Shrink(0),
										wsPRNumMatch{t.ID, pr.Number}, reduceMotion, instant, kbdFlight,
									)
									if pr.IsCurrentBranch {
										ui.Text(c, s.tr("Current branch")).FontSize(10).FontWeight(600).
											TextColor(p.Accent).Padding(1, 6).Radius(999).Background(p.AccentSurface.Alpha(0.85)).SingleLine().Shrink(0)
									}
									if pr.IsDraft {
										ui.Text(c, s.tr("Draft")).FontSize(10).FontWeight(550).
											TextColor(p.TextMuted).Padding(1, 6).Radius(999).Background(p.Surface.Alpha(0.75)).SingleLine().Shrink(0)
									}
									ui.Spacer(c)
									s.renderPRCheckSummaryPill(c, p, pr)
								})
								applySharedNavText(
									ui.Text(c.Key(fmt.Sprintf("pr-row-title-%d", pr.Number)), pr.Title).FontSize(13).FontWeight(600).TextColor(p.Text).LineHeight(1.38),
									wsPRTitleMatch{t.ID, pr.Number}, reduceMotion, instant, kbdFlight,
								)
								ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
									if pr.HeadRef != "" {
										branchTxt := pr.HeadRef
										if pr.BaseRef != "" {
											branchTxt += " → " + pr.BaseRef
										}
										ui.Text(c, branchTxt).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).
											SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									} else {
										ui.Spacer(c)
									}
									if pr.Additions > 0 || pr.Deletions > 0 {
										renderDiffDeltaPair(c, p, pr.Additions, pr.Deletions, 10.5, 580)
									}
								})
								ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
									if pr.Author != "" {
										ui.Text(c, "@"+pr.Author).FontSize(11).TextColor(p.TextSubtle).SingleLine()
									}
									if pr.ReviewDecision != "" {
										s.renderReviewDecisionChip(c, p, pr.ReviewDecision)
									}
									if pr.CommentsCount > 0 {
										ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
											ui.Icon(c, kubai.MessageSquare()).FontSize(10.5).TextColor(p.TextSubtle)
											ui.Text(c, fmt.Sprint(pr.CommentsCount)).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
										})
									}
									ui.Spacer(c)
									if rel := ghRelativeTime(pr.UpdatedAt, s.isZH()); rel != "" {
										ui.Text(c, rel).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
									}
								})
							})
						})
					}).OnClick(func() {
						markPaneNavDrill(navHost, navKey, rowKey, row.FocusVisible())
						s.loadGitHubPRDetail(t.ID, pr.Number, false)
					})
					if i < len(filtered)-1 && !hovered {
						ui.Box(c).FillWidth().Height(1).Margin(0, 10).Background(p.BorderSubtle.Alpha(0.45))
					}
				}
			})
		})
		clearPaneNavPendingRestore(navHost, navKey)
	})
}

func (s *desktop) renderGitHubRepoEditor(c *ui.Context, p palette, t domain.Thread, pv *panelView, forPR bool) {
	ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Children(func() {
			glassFieldInput(c.Key("gh-repo-override"), p, &pv.gh.repoDraft, field.InputProps{
				Placeholder: "owner/repo",
				Prefix:      kubai.FolderGit2(),
				Variant:     field.InputOutlined,
				Size:        ltheme.Small,
			}).Label("owner/repo").Font(p.CodeFont)
		})
		lobeBtn(c, p, "gh-repo-apply", s.tr("Connect repo"), btnOpts{
			Variant:  action.Primary,
			Size:     ltheme.Small,
			Disabled: strings.TrimSpace(pv.gh.repoDraft) == "",
		}).OnClick(func() {
			pv.gh.repoSlug = strings.TrimSpace(pv.gh.repoDraft)
			pv.gh.repoEdit = false
			if forPR {
				s.loadGitHubPRs(t.ID, true)
			} else {
				s.loadGitHubIssues(t.ID, true)
			}
		})
	})
}

func (s *desktop) renderCreatePRForm(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	bypass := s.ghGlassBypass()
	tint := floatingDockGlassTint(p, true)
	ui.Column(c.Key("pr-create-form")).Margin(10, 14, 4, 14).Padding(12, 14).Gap(8).Radius(13).Shrink(0).
		Material(liquidDockMaterial(p, tint, frostedOpaqueFallback(tint), 0.5, bypass)).
		Border(1, floatingDockGlassBorder(p)).
		Shadow(0, 6, 20, 0, floatingDockGlassShadow(p)).Children(func() {
		ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
			ui.Icon(c, kubai.GitPullRequest()).FontSize(13.5).TextColor(p.Accent)
			ui.Text(c, s.tr("New Pull Request")).FontSize(12.5).FontWeight(620).TextColor(p.Text).Grow(1)
			if pv.gh.branch != "" {
				ui.Text(c, pv.gh.branch).Font(p.CodeFont).FontSize(10.5).TextColor(p.Accent).
					Padding(1, 7).Radius(999).Background(p.AccentSurface.Alpha(0.85)).SingleLine()
			}
		})
		glassFieldInput(c.Key("pr-create-title"), p, &pv.gh.prCreateTitle, field.InputProps{
			Placeholder: s.tr("PR title"),
			Variant:     field.InputOutlined,
			Size:        ltheme.Small,
		}).Label(s.tr("PR title"))
		glassFieldInput(c.Key("pr-create-base"), p, &pv.gh.prCreateBase, field.InputProps{
			Placeholder: s.tr("Base branch (optional)"),
			Variant:     field.InputOutlined,
			Size:        ltheme.Small,
		}).Label(s.tr("Base branch (optional)")).Font(p.CodeFont)
		glassFieldTextArea(c.Key("pr-create-body"), p, &pv.gh.prCreateBody, field.TextAreaProps{
			Placeholder: s.tr("Describe this pull request in Markdown…"),
			MinRows:     3,
		})
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			draftIc := kubai.CircleSlash()
			if pv.gh.prCreateDraft {
				draftIc = kubai.Check()
			}
			s.ghLiquidPillBtn(c, p, "pr-create-draft", s.tr("Create as draft"), draftIc, pv.gh.prCreateDraft, false, false).
				OnClick(func() { pv.gh.prCreateDraft = !pv.gh.prCreateDraft })

			ui.Spacer(c)
			lobeBtn(c, p, "pr-create-cancel", s.tr("Cancel"), btnOpts{
				Variant: action.Text,
				Size:    ltheme.Small,
			}).OnClick(func() { pv.gh.prCreating = false })
			lobeBtn(c, p, "pr-create-submit", s.tr("Create PR"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Disabled: strings.TrimSpace(pv.gh.prCreateTitle) == "" || pv.gh.prCreateSending,
				Loading:  pv.gh.prCreateSending,
			}).OnClick(func() { s.createGitHubPR(t.ID, pv) })
		})
	})
}

func (s *desktop) prDetailView(c *ui.Context, p palette, t domain.Thread, pv *panelView, navHost ui.Element, navKey string, nav paneNavSnapshot) {
	detail := pv.gh.prDetail
	num := pv.gh.prSelected
	bypass := s.ghGlassBypass()
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	kbdFlight := paneNavKeyboardFlight(navHost, navKey)
	ready := detail != nil && detail.Number == num
	headerTitle := ""
	if ready {
		headerTitle = detail.Title
	} else {
		for _, item := range pv.gh.prList {
			if item.Number == num {
				headerTitle = item.Title
				break
			}
		}
	}

	// Unified Editorial PR Header (1 compact frosted chrome block, zero stacked divider bloat)
	chrome := resolveAtelierChrome(p)
	hdrBottomPad := float32(0)
	if !ready {
		hdrBottomPad = 10
	}
	ui.Column(c).Padding(10, 16, hdrBottomPad, 16).Gap(7).Shrink(0).
		Material(shellGlassMaterial(p, chrome.RightIslandBg, 0.30, 0.30, 14, bypass)).
		BorderWidth(0, 0, 1, 0).BorderColor(liquidGlassBorder(p).Alpha(0.5)).Children(func() {
		// Top utility line: ← PR 列表  #2 [开放]    [持续监测] [↗] [↻] [⋯]
		ui.Row(c).FillWidth().Height(26).Gap(6).AlignItems(ui.Center).Children(func() {
			backBtn := ui.ButtonBase(c.Key("pr-detail-back")).Label(s.tr("Back to PR list")).
				Height(24).Padding(0, 6, 0, 2).Gap(3).Radius(7).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer)
			applyGlassButtonMotion(backBtn, p, reduceMotion, false)
			if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
				backBtn.Translate(nav.BackOffsetX, 0).Opacity(nav.BackAlpha)
			}
			consumePaneNavFocusBack(navHost, navKey, backBtn)
			backFg := p.TextMuted
			if backBtn.Hovered() {
				backBtn.Background(p.SurfaceHover.Alpha(0.6))
				backFg = p.Text
			}
			backBtn.Children(func() {
				ui.Icon(c, kubai.ChevronLeft()).FontSize(13.5).TextColor(backFg)
				ui.Text(c, s.tr("Back to PRs")).FontSize(11.5).FontWeight(540).TextColor(backFg).SingleLine()
			}).OnClick(func() {
				markPaneNavBack(navHost, navKey, backBtn.FocusVisible())
				pv.gh.prSelected = 0
				pv.gh.prMoreMenuOpen = false
				pv.gh.prMergeMenuOpen = false
			})

			applySharedNavText(
				ui.Text(c.Key(fmt.Sprintf("pr-det-num-%d", num)), fmt.Sprintf("#%d", num)).Font(p.CodeFont).FontSize(11.5).FontWeight(620).TextColor(p.TextSubtle).SingleLine().Shrink(0),
				wsPRNumMatch{t.ID, num}, reduceMotion, instant, kbdFlight,
			)
			if ready {
				badgeWrap := ui.Row(c.Key(fmt.Sprintf("pr-det-state-wrap-%d", num))).AlignItems(ui.Center).Shrink(0)
				if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
					badgeWrap.Opacity(nav.BodyAlpha)
				}
				badgeWrap.Children(func() {
					s.renderPRStateBadge(c, p, detail.State, detail.IsDraft)
				})
			}
			ui.Spacer(c)

			utilRow := ui.Row(c.Key(fmt.Sprintf("pr-det-util-%d", num))).Gap(6).AlignItems(ui.Center).Shrink(0)
			if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
				utilRow.Opacity(nav.BodyAlpha)
			}
			utilRow.Children(func() {
				if ready {
					watching := pv.gh.prWatchEnabled && pv.gh.prWatchPR == num
					watchLbl := s.tr("Watch CI")
					if watching {
						watchLbl = s.tr("Watching CI")
					}
					s.ghLiquidPillBtn(c, p, "pr-watch-toggle", watchLbl, kubai.Radar(), watching, false, false).
						OnClick(func() { s.togglePRWatch(t.ID, pv, num) })

					if detail.URL != "" {
						s.ghGhostIconBtn(c, p, "pr-open-url", s.tr("Open on GitHub"), kubai.ExternalLink(), false, false).
							OnClick(func() { s.openFolderInOS(detail.URL) })
					}
				}
				s.ghGhostIconBtn(c, p, "pr-detail-refresh", s.tr("Refresh"), kubai.RefreshCw(), false, pv.gh.prDetailLoading).
					OnClick(func() { s.loadGitHubPRDetail(t.ID, num, false) })

				// Liquid Glass overflow menu for secondary lifecycle actions (Draft/Ready, Checkout, Update branch, Close/Reopen)
				if ready && detail.State != "MERGED" {
					moreBtn := s.ghGhostIconBtn(c, p, "pr-more-btn", s.tr("More actions"), kubai.Ellipsis(), pv.gh.prMoreMenuOpen, false)
					liquidPopover(c, "pr-more-pop", moreBtn, &pv.gh.prMoreMenuOpen, overlay.Bottom, p, bypass, func() {
						ui.Column(c).Width(176).Gap(2).Children(func() {
							menuItem := func(key, label string, icon *ui.SVG, danger bool, onClick func()) {
								r := ui.ButtonBase(c.Key(key)).Label(label).FillWidth().Height(30).Padding(0, 9).Gap(8).
									Radius(8).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
								styleGlassOptionRow(r, p, false, r.Hovered())
								fg := p.Text
								icCol := p.IconMuted
								if danger {
									fg = p.Danger
									icCol = p.Danger
								}
								r.Children(func() {
									ui.Icon(c, icon).FontSize(13).TextColor(icCol).Shrink(0)
									ui.Text(c, label).FontSize(12).FontWeight(520).TextColor(fg).SingleLine()
								}).OnClick(func() {
									pv.gh.prMoreMenuOpen = false
									onClick()
								})
							}
							if detail.State == "OPEN" {
								if detail.IsDraft {
									menuItem("pr-m-ready", s.tr("Ready for review"), kubai.Check(), false, func() {
										s.runGitHubPRAction(t.ID, pv, detail.Number, "ready")
									})
								} else {
									menuItem("pr-m-draft", s.tr("Convert to draft"), kubai.CircleSlash(), false, func() {
										s.runGitHubPRAction(t.ID, pv, detail.Number, "draft")
									})
								}
								menuItem("pr-m-update", s.tr("Update branch"), kubai.RefreshCw(), false, func() {
									s.runGitHubPRAction(t.ID, pv, detail.Number, "update_branch")
								})
								menuItem("pr-m-checkout", s.tr("Checkout PR"), kubai.GitBranch(), false, func() {
									s.runGitHubPRAction(t.ID, pv, detail.Number, "checkout")
								})
								ui.Box(c).FillWidth().Height(1).Margin(3, 6).Background(p.BorderSubtle.Alpha(0.6))
								menuItem("pr-m-close", s.tr("Close PR"), kubai.X(), true, func() {
									s.ask(fmt.Sprintf("%s #%d?", s.tr("Close PR"), detail.Number), func() {
										s.runGitHubPRAction(t.ID, pv, detail.Number, "close")
									})
								})
							} else if detail.State == "CLOSED" {
								menuItem("pr-m-reopen", s.tr("Reopen PR"), kubai.GitPullRequest(), false, func() {
									s.runGitHubPRAction(t.ID, pv, detail.Number, "reopen")
								})
							}
						})
					})
				}
			})
		})

		if headerTitle != "" {
			// Editorial PR Title (shared element morph from list row card title)
			applySharedNavText(
				ui.Text(c.Key(fmt.Sprintf("pr-det-title-%d", num)), headerTitle).FontSize(15).FontWeight(650).LetterSpacing(-0.2).TextColor(p.Text).LineHeight(1.36).Selectable(),
				wsPRTitleMatch{t.ID, num}, reduceMotion, instant, kbdFlight,
			)
		}

		if ready {
			metaWrap := ui.Column(c.Key(fmt.Sprintf("pr-det-meta-%d", num))).FillWidth().Gap(7)
			if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
				metaWrap.Opacity(nav.BodyAlpha)
			}
			metaWrap.Children(func() {
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Text(c, "@"+detail.Author).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Shrink(0)
					ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, detail.HeadRef+" → "+detail.BaseRef).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).
						SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					renderDiffDeltaPair(c, p, detail.Additions, detail.Deletions, 11, 580)
				})
				if len(detail.Labels) > 0 || detail.ReviewDecision != "" || len(detail.Reviewers) > 0 {
					ui.Row(c).FillWidth().Gap(5).Wrap().AlignItems(ui.Center).Children(func() {
						if detail.ReviewDecision != "" {
							s.renderReviewDecisionChip(c, p, detail.ReviewDecision)
						}
						for _, lb := range detail.Labels {
							ui.Text(c, lb).FontSize(10).FontWeight(530).TextColor(p.TextMuted).
								Padding(1.5, 7).Radius(999).Background(p.Surface.Alpha(0.55)).Border(1, liquidGlassBorder(p).Alpha(0.5)).SingleLine()
						}
						for _, rv := range detail.Reviewers {
							ui.Text(c, "@"+rv).FontSize(10).TextColor(p.TextSubtle).
								Padding(1.5, 6).Radius(999).Background(p.Surface.Alpha(0.45)).SingleLine()
						}
					})
				}

				// Minimal underline sub-tabs
				discCount := len(detail.Comments) + len(detail.Reviews) + len(detail.ReviewThreads)
				subTabs := []struct {
					idx   int
					label string
					badge string
					alert bool
				}{
					{0, s.tr("Overview & Discussion"), countBadge(discCount), false},
					{1, s.tr("Checks & Fix"), countBadge(len(detail.Checks)), detail.CheckFailCount > 0},
					{2, s.tr("Changed files"), countBadge(len(detail.Files)), false},
				}
				subTabTrack := ui.Row(c.Key("pr-subtabs")).FillWidth().Gap(14).AlignItems(ui.End).Margin(2, 0, 0, 0)
				var subTabItems []elasticPillItem
				var subTabGlide bool
				paintSubTabBar := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
					if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
						return
					}
					pt.FillRadii(pr, [4]float32{2, 2, 0, 0}, scaleColorAlpha(p.Accent, alpha))
				}
				subTabTrack.Children(func() {
					for _, st := range subTabs {
						tab := st
						active := pv.gh.prSubTab == tab.idx
						btn := ui.ButtonBase(c.Key(fmt.Sprintf("pr-subtab-%d", tab.idx))).Label(tab.label).
							Height(30).Column().Justify(ui.SpaceBetween).AlignItems(ui.Center).Cursor(ui.CursorPointer)
						applyGlassButtonMotion(btn, p, reduceMotion, false)
						subTabItems = append(subTabItems, elasticPillItem{Key: fmt.Sprintf("%d", tab.idx), El: btn})
						if active {
							paintElasticPillFallback(btn, &subTabGlide, 2, paintSubTabBar)
						}
						fg := p.TextMuted
						if active {
							fg = p.Text
						} else if btn.Hovered() {
							fg = p.Text
						}
						btn.Children(func() {
							ui.Row(c).Grow(1).Gap(5).AlignItems(ui.Center).Children(func() {
								ui.Text(c, tab.label).FontSize(12).FontWeight(490).TextColor(fg).SingleLine()
								if tab.badge != "" {
									if tab.alert {
										ui.Text(c, tab.badge).FontSize(10).FontWeight(640).FontFeatures("tnum").
											TextColor(p.Danger).Padding(0, 5).Radius(999).Background(p.DangerSurface.Alpha(0.9)).SingleLine()
									} else {
										ui.Text(c, tab.badge).FontSize(11).FontWeight(540).FontFeatures("tnum").
											TextColor(p.TextSubtle).SingleLine()
									}
								}
							})
							ui.Box(c).FillWidth().Height(2)
						}).OnClick(func() { pv.gh.prSubTab = tab.idx })
					}
				})
				subTabSnap := attachElasticPill(subTabTrack, "pr-subtabs", fmt.Sprintf("%d", pv.gh.prSubTab), subTabItems, elasticPillOpts{
					Axis:            elasticPillHorizontal,
					UnderlineHeight: 2,
					ReduceMotion:    reduceMotion,
					Instant:         p.Transition.Duration < 0 || s.themeWave.active,
				}, paintSubTabBar)
				subTabGlide = subTabSnap.Active
			})
		}
	})

	if ready && pv.gh.prDetailLoading {
		wsShimmerBar(c, p, fmt.Sprintf("pr-detail-sync-%d", num), reduceMotion)
	}

	bodyStateKey := fmt.Sprintf("pr-body-load-%d", num)
	bodyRank := 0
	if ready {
		bodyStateKey = fmt.Sprintf("pr-body-ready-%d", num)
		bodyRank = 1
	} else if !pv.gh.prDetailLoading {
		bodyStateKey = fmt.Sprintf("pr-body-empty-%d", num)
		bodyRank = 1
	}
	detailHost := ui.Column(c.Key(fmt.Sprintf("pr-detail-body-host-%d", num))).Grow(1).FillWidth().MinHeight(0).Clip()
	dProg, dDir := s.localRevealAnim(c, detailHost, "pr-detail-load-anim", bodyStateKey, bodyRank, 190*time.Millisecond, reduceMotion)
	detailHost.Children(func() {
		stage := ui.Column(c.Key("pr-detail-body-stage-" + bodyStateKey)).Grow(1).FillWidth().MinHeight(0)
		alpha := float32(1)
		tx, ty := float32(0), float32(0)
		if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
			alpha *= nav.BodyAlpha
			tx += nav.BodyOffsetX
		}
		if dProg < 0.999 {
			alpha *= 0.18 + 0.82*dProg
			ty += (1 - dProg) * 10 * dDir
		}
		if tx != 0 || ty != 0 {
			stage.Translate(tx, ty)
		}
		if alpha < 0.999 {
			stage.Opacity(clamp01(alpha))
		}
		stage.Children(func() {
			if !ready {
				if pv.gh.prDetailLoading {
					s.wsDetailLoadingView(c, p, fmt.Sprintf("pr-detail-loading-%d", num), s.tr("Loading pull request…"))
					return
				}
				s.wsEmptyState(c, p, "pr-detail-empty", kubai.GitPullRequest(),
					s.tr("Unable to load pull request"), s.tr("Retry to fetch details from GitHub."), s.tr("Refresh"), func() {
						s.loadGitHubPRDetail(t.ID, num, false)
					})
				return
			}

			// Full-height body container where scrollable PR content flows RIGHT UNDERNEATH
			// the floating Liquid Glass Merge Dock so live optical lens refraction is unmistakable.
			ui.Box(c.Key(fmt.Sprintf("pr-detail-stage-%d", num))).Grow(1).FillWidth().MinHeight(0).Clip().Children(func() {
				subHost := ui.Column(c.Key(fmt.Sprintf("pr-sub-host-%d", num))).Fill().MinWidth(0).MinHeight(0).Clip()
				subHost.Children(func() {
					subStage := ui.Column(c.Key(fmt.Sprintf("pr-sub-stage-%d-%d", num, pv.gh.prSubTab))).Fill().MinWidth(0).MinHeight(0)
					s.applyTabContentReveal(c, subHost, subStage, "pr-subtab-anim", fmt.Sprintf("pr:%d:sub:%d", num, pv.gh.prSubTab), pv.gh.prSubTab, 190*time.Millisecond, 14, true, reduceMotion)
					subStage.Children(func() {
						switch pv.gh.prSubTab {
						case 1:
							s.prChecksTab(c, p, t, pv, detail)
						case 2:
							s.prFilesTab(c, p, t, pv, detail)
						default:
							s.prOverviewTab(c, p, t, pv, detail)
						}
					})
				})

				// Soft bottom vignette fade so scrolling text dissolves cleanly into the glass edge
				// beneath the floating Liquid Glass Merge Dock (never sliced harshly at the 12px gap).
				ui.Box(c.Key("pr-merge-bottom-scrim")).Absolute().Bottom(0).Left(0).Right(0).Height(38).
					Draw(func(pt *ui.Painter, r ui.Rect) {
						fadeCol := chrome.RightIslandBg
						if p.Dark {
							fadeCol = p.Canvas
						}
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 180,
							Stops: []ui.GradientStop{
								{Color: fadeCol.Alpha(0), At: 0},
								{Color: fadeCol.Alpha(0.72), At: 0.72},
								{Color: fadeCol.Alpha(0.92), At: 1},
							},
						}, 0)
					})

				// Floating Liquid Glass Merge Dock overlaid at bottom (live optical refraction over scrolled PR content)
				ui.Box(c.Key("pr-merge-float-wrap")).Absolute().Bottom(12).Left(12).Right(12).Children(func() {
					s.prMergeDock(c, p, t, pv, detail)
				})
			})
		})
	})
}

func (s *desktop) prOverviewTab(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	unresolved := countUnresolvedReviewThreads(detail)
	bypass := s.ghGlassBypass()

	ui.Scroll(c.Key(fmt.Sprintf("pr-overview-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).
		Background(p.Canvas.Alpha(0.18)).Padding(16, 20, 108, 20).Children(func() {
		ui.Column(c).FillWidth().Gap(14).Children(func() {
			// Liquid Glass quick-repair bar when CI fails, review comments remain, or merge conflicts exist
			if detail.CheckFailCount > 0 || unresolved > 0 || detail.Mergeable == "CONFLICTING" {
				ui.Row(c).FillWidth().Gap(7).Wrap().AlignItems(ui.Center).Children(func() {
					if detail.CheckFailCount > 0 {
						s.ghLiquidPillBtn(c, p, "pr-quick-fix-ci", fmt.Sprintf("%s (%d)", s.tr("Fix failed checks"), detail.CheckFailCount), kubai.Wrench(), false, true, false).
							OnClick(func() { s.triggerPRCheckFix(t, pv, *detail, "") })
					}
					if unresolved > 0 {
						s.ghLiquidPillBtn(c, p, "pr-quick-fix-review", fmt.Sprintf("%s (%d)", s.tr("Fix review feedback"), unresolved), kubai.WandSparkles(), false, false, false).
							OnClick(func() {
								prompt := buildPRReviewFixPrompt(*detail)
								s.dispatchPromptToSession(t.ID, prompt, fmt.Sprintf("已将 PR #%d 的 %d 条评审意见派发给 Agent 修复", detail.Number, unresolved))
							})
					}
					if detail.Mergeable == "CONFLICTING" {
						s.ghLiquidPillBtn(c, p, "pr-quick-fix-conflict", s.tr("Resolve conflicts"), kubai.GitCompare(), false, false, true).
							OnClick(func() {
								prompt := buildPRConflictFixPrompt(*detail)
								s.dispatchPromptToSession(t.ID, prompt, fmt.Sprintf("已派发 Agent 解决 PR #%d 合并冲突", detail.Number))
							})
					}
				})
			}

			// PR Body rendered DIRECTLY on the clean frosted canvas (no card-in-card borders!)
			if strings.TrimSpace(detail.Body) == "" {
				ui.Text(c, s.tr("No description provided.")).FontSize(12.5).TextColor(p.TextSubtle)
			} else {
				s.chatMarkdown(c, t, fmt.Sprintf("pr-body-md-%d", detail.Number), detail.Body, lmarkdown.MarkdownProps{
					Variant:    lmarkdown.Default,
					FontSize:   13,
					LineHeight: 1.62,
				})
			}

			// Hairline section divider before discussions
			ui.Box(c).FillWidth().Height(1).Margin(2, 0).Background(p.BorderSubtle.Alpha(0.55))

			// Inline Review Threads (translucent glass sheets with crisp left accent rail)
			if len(detail.ReviewThreads) > 0 {
				ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Icon(c, kubai.Code()).FontSize(12.5).TextColor(p.Accent)
					ui.Text(c, fmt.Sprintf("%s · %d", s.tr("Inline review threads"), len(detail.ReviewThreads))).
						FontSize(11.5).FontWeight(610).TextColor(p.TextMuted)
				})
				for ti, thItem := range detail.ReviewThreads {
					th := thItem
					thIdx := ti
					ui.Column(c.Key(fmt.Sprintf("pr-rthread-%d-%s", detail.Number, th.ID))).
						FillWidth().Padding(11, 13).Radius(11).Gap(8).
						Background(p.SurfaceRaised.Alpha(0.48)).Border(1, liquidGlassBorder(p).Alpha(0.65)).Children(func() {
						ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
							fileIconView(c, th.Path, 13)
							loc := th.Path
							ln := th.Line
							if ln == 0 {
								ln = th.OriginalLine
							}
							if ln > 0 {
								loc = fmt.Sprintf("%s:%d", th.Path, ln)
							}
							ui.Text(c, loc).Font(p.CodeFont).FontSize(11.5).FontWeight(580).TextColor(p.Text).
								SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							if th.IsOutdated {
								ui.Text(c, s.tr("Outdated")).FontSize(10).TextColor(p.TextSubtle).
									Padding(1, 6).Radius(999).Background(p.Surface.Alpha(0.6)).SingleLine().Shrink(0)
							}
							resLbl := s.tr("Unresolved")
							resBg, resFg := p.WarningSurface.Alpha(0.85), p.Warning
							if th.IsResolved {
								resLbl = s.tr("Resolved")
								resBg, resFg = p.SuccessSurface.Alpha(0.85), p.Success
							}
							resBtn := ui.ButtonBase(c.Key(fmt.Sprintf("pr-th-res-%d", thIdx))).Label(resLbl).
								Height(20).Padding(0, 7).Radius(999).Center().Shrink(0).
								Background(resBg).Border(1, resFg.Alpha(0.25)).Cursor(ui.CursorPointer)
							resBtn.Children(func() {
								ui.Text(c, resLbl).FontSize(10).FontWeight(600).TextColor(resFg).SingleLine()
							}).OnClick(func() {
								s.togglePRReviewThreadResolve(t.ID, pv, detail.Number, th.ID, !th.IsResolved)
							})
							tip := s.tr("Resolve")
							if th.IsResolved {
								tip = s.tr("Unresolve")
							}
							overlay.Tooltip(c, resBtn, tip, overlay.TooltipProps{})
						})

						if strings.TrimSpace(th.DiffHunk) != "" {
							ui.Box(c).FillWidth().Padding(7, 9).Radius(8).
								Background(p.CodeBg.Alpha(0.65)).Border(1, p.BorderSubtle.Alpha(0.55)).Children(func() {
								ui.Text(c, th.DiffHunk).Font(p.CodeFont).FontSize(10.5).LineHeight(1.45).TextColor(p.TextMuted).Selectable()
							})
						}

						for ci, cm := range th.Comments {
							ui.Column(c.Key(fmt.Sprintf("pr-th-c-%d-%d", thIdx, ci))).FillWidth().Gap(3).
								Padding(5, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
								ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
									ui.Text(c, "@"+cm.Author).FontSize(11.5).FontWeight(600).TextColor(p.Text).SingleLine()
									ui.Spacer(c)
									ui.Text(c, ghRelativeTime(cm.CreatedAt, s.isZH())).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
								})
								s.chatMarkdown(c, t, fmt.Sprintf("pr-th-md-%d-%s-%d", detail.Number, th.ID, ci), cm.Body, lmarkdown.MarkdownProps{
									Variant:    lmarkdown.Default,
									FontSize:   12.5,
									LineHeight: 1.56,
								})
							})
						}

						if pv.gh.prReplyThreadID == th.ID {
							reduceMotion := s.reduceMotion(c)
							replyCard := ui.Column(c.Key("pr-reply-card-" + th.ID)).FillWidth().Radius(radiusCard).Clip().Margin(4, 0, 0, 0).Transition(p.Transition)
							replyFocused := replyCard.FocusWithin()
							replyTint := floatingDockGlassTint(p, replyFocused)
							replyCard.Material(liquidDockMaterial(p, replyTint, frostedOpaqueFallback(replyTint), 0.46, bypass))
							paintComposerChrome(replyCard, p, replyFocused, false, radiusCard, true)
							replyCard.Children(func() {
								ui.Column(c).FillWidth().Padding(9, 11, 8, 11).Gap(6).Children(func() {
									glassTextArea(c.Key("pr-reply-ta-"+th.ID), p, &pv.gh.prReplyDraft).
										Placeholder(s.tr("Write a reply in Markdown…")).PlaceholderColor(p.TextSubtle).
										Label(s.tr("Reply")).FillWidth().Lines(2, 5).Padding(1, 0).
										FontSize(12.5).LineHeight(1.5).TextColor(p.Text).FocusRing(false).
										OnTextKey(func(key ui.TextKey) bool {
											if key.Key == ui.KeyEnter && key.Mods == ui.Cmd && strings.TrimSpace(pv.gh.prReplyDraft) != "" && !pv.gh.prReplySending {
												s.submitPRThreadReply(t.ID, pv, detail.Number, th.ID)
												return true
											}
											return false
										})
									ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
										ui.Text(c, shortcut("↵")).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle.Alpha(0.75))
										ui.Spacer(c)
										cancelBtn := ui.ButtonBase(c.Key("pr-reply-cancel-"+th.ID)).Label(s.tr("Cancel")).
											Height(24).Padding(0, 8).Radius(7).Center().Cursor(ui.CursorPointer)
										applyGlassButtonMotion(cancelBtn, p, reduceMotion, false)
										if cancelBtn.Hovered() {
											cancelBtn.Background(p.SurfaceHover.Alpha(0.6))
										}
										cancelBtn.Children(func() {
											ui.Text(c, s.tr("Cancel")).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
										}).OnClick(func() {
											pv.gh.prReplyThreadID = ""
											pv.gh.prReplyDraft = ""
										})
										s.ghComposerSubmitBtn(c, p, "pr-reply-send-"+th.ID, s.tr("Reply"), strings.TrimSpace(pv.gh.prReplyDraft) != "" && !pv.gh.prReplySending, pv.gh.prReplySending, func() {
											s.submitPRThreadReply(t.ID, pv, detail.Number, th.ID)
										})
									})
								})
							})
						} else {
							s.ghLiquidPillBtn(c, p, "pr-reply-open-"+th.ID, s.tr("Reply to thread"), kubai.MessageSquare(), false, false, false).
								AlignSelf(ui.Start).OnClick(func() {
								pv.gh.prReplyThreadID = th.ID
								pv.gh.prReplyDraft = ""
							})
						}
					})
				}
			}

			// Reviews & General Discussion Stream (clean hairline-separated editorial blocks)
			if len(detail.Reviews) > 0 {
				ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Icon(c, kubai.ShieldCheck()).FontSize(12.5).TextColor(p.Accent)
					ui.Text(c, fmt.Sprintf("%s · %d", s.tr("Reviews"), len(detail.Reviews))).
						FontSize(11.5).FontWeight(610).TextColor(p.TextMuted)
				})
				for ri, rvItem := range detail.Reviews {
					rv := rvItem
					ui.Column(c.Key(fmt.Sprintf("pr-rev-%d-%d", detail.Number, ri))).
						FillWidth().Padding(8, 2, 10, 2).Gap(5).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "@"+rv.Author).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()
							s.renderReviewDecisionChip(c, p, rv.State)
							ui.Spacer(c)
							ui.Text(c, ghRelativeTime(rv.SubmittedAt, s.isZH())).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
						if strings.TrimSpace(rv.Body) != "" {
							s.chatMarkdown(c, t, fmt.Sprintf("pr-rev-md-%d-%d", detail.Number, ri), rv.Body, lmarkdown.MarkdownProps{
								Variant:    lmarkdown.Default,
								FontSize:   12.5,
								LineHeight: 1.58,
							})
						}
					})
				}
			}

			ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, kubai.MessageSquare()).FontSize(12.5).TextColor(p.Accent)
				ui.Text(c, fmt.Sprintf("%s · %d", s.tr("Discussion"), len(detail.Comments))).
					FontSize(11.5).FontWeight(610).TextColor(p.TextMuted)
			})
			if len(detail.Comments) == 0 && len(detail.Reviews) == 0 && len(detail.ReviewThreads) == 0 {
				ui.Text(c, s.tr("No comments yet")).FontSize(12).TextColor(p.TextSubtle)
			}
			for ci, cmItem := range detail.Comments {
				cm := cmItem
				ui.Column(c.Key(fmt.Sprintf("pr-comment-%d-%d", detail.Number, ci))).
					FillWidth().Padding(8, 2, 10, 2).Gap(5).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						ui.Text(c, "@"+cm.Author).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()
						if cm.AuthorAssociation != "" && cm.AuthorAssociation != "NONE" {
							ui.Text(c, strings.ToLower(cm.AuthorAssociation)).FontSize(10).TextColor(p.TextSubtle).
								Padding(1, 5).Radius(999).Background(p.Surface.Alpha(0.55)).SingleLine()
						}
						ui.Spacer(c)
						ui.Text(c, ghRelativeTime(cm.CreatedAt, s.isZH())).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					})
					s.chatMarkdown(c, t, fmt.Sprintf("pr-cm-md-%d-%d", detail.Number, ci), cm.Body, lmarkdown.MarkdownProps{
						Variant:    lmarkdown.Default,
						FontSize:   12.5,
						LineHeight: 1.58,
					})
				})
			}

			// Borderless Liquid Glass Comment / Review Composer (native Vortex composer aesthetics, zero double border)
			reduceMotion := s.reduceMotion(c)
			compCard := ui.Column(c.Key("pr-composer")).FillWidth().Radius(radiusShell).Clip().Transition(p.Transition)
			compFocused := compCard.FocusWithin()
			compTint := floatingDockGlassTint(p, compFocused)
			compCard.Material(liquidDockMaterial(p, compTint, frostedOpaqueFallback(compTint), 0.46, bypass))
			paintComposerChrome(compCard, p, compFocused, false, radiusShell, true)
			compCard.Children(func() {
				ui.Column(c).FillWidth().Children(func() {
					// Subtle top mode bar: 评论 | 批准 | 要求修改  ···  预览/编辑
					ui.Row(c).FillWidth().Padding(8, 12, 7, 12).Gap(4).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
						modes := []struct{ id, label string }{
							{"COMMENT", s.tr("Comment")},
							{"APPROVE", s.tr("Approve")},
							{"REQUEST_CHANGES", s.tr("Request changes")},
						}
						for _, md := range modes {
							m := md
							act := pv.gh.prReviewMode == m.id
							mb := ui.ButtonBase(c.Key("pr-revmode-"+m.id)).Label(m.label).
								Height(24).Padding(0, 9).Radius(radiusPill).Center().Cursor(ui.CursorPointer)
							applyGlassButtonMotion(mb, p, reduceMotion, false)
							fg := p.TextMuted
							if act {
								mb.Material(liquidPillMaterial(p, p.Accent.Alpha(0.14), p.AccentSurface, true, bypass)).
									Border(1, p.Accent.Alpha(0.32))
								fg = p.Accent
							} else if mb.Hovered() {
								mb.Background(p.SurfaceHover.Alpha(0.55))
								fg = p.Text
							}
							mb.Children(func() {
								ui.Text(c, m.label).FontSize(11.5).FontWeight(490).TextColor(fg).SingleLine()
							}).OnClick(func() { pv.gh.prReviewMode = m.id })
						}
						ui.Spacer(c)
						ic := kubai.Eye()
						lbl := s.tr("Preview")
						if pv.gh.prCommentPreview {
							ic = kubai.Code()
							lbl = s.tr("Edit")
						}
						prevToggle := ui.ButtonBase(c.Key("pr-compose-prev")).Label(lbl).
							Height(24).Padding(0, 8).Gap(4).Radius(radiusControl).AlignItems(ui.Center).Cursor(ui.CursorPointer)
						applyGlassButtonMotion(prevToggle, p, reduceMotion, false)
						pCol := p.TextMuted
						if pv.gh.prCommentPreview {
							prevToggle.Material(liquidPillMaterial(p, p.Accent.Alpha(0.12), p.AccentSurface, true, bypass)).
								Border(1, p.Accent.Alpha(0.28))
							pCol = p.Accent
						} else if prevToggle.Hovered() {
							prevToggle.Background(p.SurfaceHover.Alpha(0.55))
							pCol = p.Text
						}
						prevToggle.Children(func() {
							ui.Icon(c, ic).FontSize(11.5).TextColor(pCol)
							ui.Text(c, lbl).FontSize(11.5).FontWeight(530).TextColor(pCol).SingleLine()
						}).OnClick(func() { pv.gh.prCommentPreview = !pv.gh.prCommentPreview })
					})

					// Borderless editing / live preview body with smooth switch transition
					compModeRank := 0
					compModeKey := "edit"
					if pv.gh.prCommentPreview {
						compModeRank = 1
						compModeKey = "prev"
					}
					bodyHost := ui.Column(c.Key("pr-comp-body-host")).FillWidth().Padding(10, 14, 6, 14).Clip()
					bProg, bDir := s.localRevealAnim(c, bodyHost, "pr-comp-mode-anim", fmt.Sprintf("pr:%d:%s", detail.Number, compModeKey), compModeRank, 170*time.Millisecond, reduceMotion)
					bodyHost.Children(func() {
						inner := ui.Column(c.Key("pr-comp-inner-" + compModeKey)).FillWidth()
						if bProg < 0.999 {
							inner.Translate((1-bProg)*10*bDir, 0).Opacity(0.25 + 0.75*bProg)
						}
						inner.Children(func() {
							if pv.gh.prCommentPreview {
								ui.Box(c).FillWidth().MinHeight(58).Padding(2, 0).Children(func() {
									if strings.TrimSpace(pv.gh.prCommentDraft) == "" {
										ui.Text(c, s.tr("Empty Markdown document")).FontSize(12).TextColor(p.TextSubtle)
									} else {
										s.chatMarkdown(c, t, fmt.Sprintf("pr-draft-prev-%d", detail.Number), pv.gh.prCommentDraft, lmarkdown.MarkdownProps{
											Variant:    lmarkdown.Default,
											FontSize:   12.5,
											LineHeight: 1.56,
										})
									}
								})
							} else {
								glassTextArea(c.Key("pr-comment-ta"), p, &pv.gh.prCommentDraft).
									Placeholder(s.tr("Write a comment or review in Markdown…")).PlaceholderColor(p.TextSubtle).
									Label(s.tr("Comment")).FillWidth().Lines(2, 6).Padding(2, 0).
									FontSize(13).LineHeight(1.55).TextColor(p.Text).FocusRing(false).
									OnTextKey(func(key ui.TextKey) bool {
										canSub := pv.gh.prReviewMode == "APPROVE" || strings.TrimSpace(pv.gh.prCommentDraft) != ""
										if key.Key == ui.KeyEnter && key.Mods == ui.Cmd && canSub && !pv.gh.prCommentSending {
											s.submitPRCommentOrReview(t.ID, pv, detail.Number)
											return true
										}
										return false
									})
							}
						})
					})

					// Sleek footer bar: shortcut hint + tactile primary submit capsule
					ui.Row(c).FillWidth().Padding(4, 12, 10, 14).Gap(8).AlignItems(ui.Center).Children(func() {
						ui.Text(c, shortcut("↵")+" "+s.tr("Submit")).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle.Alpha(0.75))
						ui.Spacer(c)
						canSubmit := (pv.gh.prReviewMode == "APPROVE" || strings.TrimSpace(pv.gh.prCommentDraft) != "") && !pv.gh.prCommentSending
						s.ghComposerSubmitBtn(c, p, "pr-comment-submit", s.tr("Submit"), canSubmit, pv.gh.prCommentSending, func() {
							s.submitPRCommentOrReview(t.ID, pv, detail.Number)
						})
					})
				})
			})
		})
	})
}

func (s *desktop) prChecksTab(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	bypass := s.ghGlassBypass()
	ui.Scroll(c.Key(fmt.Sprintf("pr-checks-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).
		Background(p.Canvas.Alpha(0.18)).Padding(14, 16, 108, 16).Children(func() {
		ui.Column(c).FillWidth().Gap(12).Children(func() {
			// Liquid Glass Monitor & Auto-Repair Summary Card
			dockTint := floatingDockGlassTint(p, true)
			ui.Column(c).FillWidth().Padding(12, 14).Radius(13).Gap(9).
				Material(liquidDockMaterial(p, dockTint, frostedOpaqueFallback(dockTint), 0.48, bypass)).
				Border(1, floatingDockGlassBorder(p)).
				Shadow(0, 5, 18, 0, floatingDockGlassShadow(p)).Children(func() {
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					stIcon := kubai.CircleCheck()
					stCol := p.Success
					stTitle := s.tr("All checks passed")
					switch detail.CheckSummary {
					case "fail":
						stIcon, stCol, stTitle = kubai.CircleAlert(), p.Danger, s.tr("Checks failing")
					case "pending":
						stIcon, stCol, stTitle = kubai.Clock(), p.Warning, s.tr("Checks in progress")
					case "none":
						stIcon, stCol, stTitle = kubai.CircleHelp(), p.TextSubtle, s.tr("No CI checks reported")
					}
					ui.Icon(c, stIcon).FontSize(16).TextColor(stCol).Shrink(0)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Text(c, stTitle).FontSize(13).FontWeight(630).TextColor(p.Text).SingleLine()
						counts := fmt.Sprintf("✓ %d  ·  × %d  ·  ● %d", detail.CheckPassCount, detail.CheckFailCount, detail.CheckPendingCount)
						if !pv.gh.prWatchLastAt.IsZero() {
							counts += "  ·  " + pv.gh.prWatchLastAt.Local().Format("15:04:05")
						}
						ui.Text(c, counts).Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					})
				})

				ui.Row(c).FillWidth().Gap(7).Wrap().AlignItems(ui.Center).Children(func() {
					watching := pv.gh.prWatchEnabled && pv.gh.prWatchPR == detail.Number
					watchLbl := s.tr("Watch CI")
					if watching {
						watchLbl = s.tr("Watching CI")
					}
					s.ghLiquidPillBtn(c, p, "pr-chk-watch", watchLbl, kubai.Radar(), watching, false, false).
						OnClick(func() { s.togglePRWatch(t.ID, pv, detail.Number) })

					afIc := kubai.CircleSlash()
					if pv.gh.prWatchAutoFix {
						afIc = kubai.Check()
					}
					s.ghLiquidPillBtn(c, p, "pr-chk-autofix", s.tr("Auto-fix on CI failure"), afIc, pv.gh.prWatchAutoFix, false, false).
						OnClick(func() { pv.gh.prWatchAutoFix = !pv.gh.prWatchAutoFix })

					if detail.CheckFailCount > 0 {
						lobeBtn(c, p, "pr-chk-fix-all", s.tr("Fix failed checks"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Wrench(),
							Loading: pv.gh.prFixingCI,
						}).OnClick(func() { s.triggerPRCheckFix(t, pv, *detail, "") })
					}
				})
			})

			if len(detail.Checks) == 0 {
				s.wsEmptyState(c, p, "pr-checks-empty", kubai.ListChecks(), s.tr("No CI checks reported"), "", "", nil)
				return
			}

			// Hairline-separated check rows
			ui.Column(c).FillWidth().Gap(2).Children(func() {
				for i, chkItem := range detail.Checks {
					ch := chkItem
					isFail := prCheckIsFail(ch)
					isPass := prCheckIsPass(ch)
					icon := kubai.Clock()
					icCol := p.Warning
					if isFail {
						icon, icCol = kubai.CircleAlert(), p.Danger
					} else if isPass {
						icon, icCol = kubai.CircleCheck(), p.Success
					}

					ui.Column(c.Key(fmt.Sprintf("pr-chk-row-%d-%s", i, ch.Name))).
						FillWidth().Padding(10, 6).Gap(7).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
						ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Icon(c, icon).FontSize(14.5).TextColor(icCol).Shrink(0)
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, ch.Name).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…")
								meta := ch.Workflow
								if !ch.StartedAt.IsZero() && !ch.CompletedAt.IsZero() && ch.CompletedAt.After(ch.StartedAt) {
									dur := ch.CompletedAt.Sub(ch.StartedAt).Round(time.Second)
									if meta != "" {
										meta += " · "
									}
									meta += dur.String()
								}
								if meta != "" {
									ui.Text(c, meta).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
								}
							})
							if ch.DetailsURL != "" {
								s.ghGhostIconBtn(c, p, fmt.Sprintf("pr-chk-ext-%d", i), s.tr("Open on GitHub"), kubai.ExternalLink(), false, false).
									OnClick(func() { s.openFolderInOS(ch.DetailsURL) })
							}
						})

						if strings.TrimSpace(ch.Summary) != "" {
							ui.Text(c, strings.TrimSpace(ch.Summary)).FontSize(11.5).TextColor(p.TextMuted).LineHeight(1.45)
						}

						if isFail {
							logOpen := pv.gh.prCheckLogOpen[ch.Name]
							logLoading := pv.gh.prCheckLogLoading[ch.Name]
							ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
								logLbl := s.tr("View failed log")
								if logOpen {
									logLbl = s.tr("Hide log")
								}
								s.ghLiquidPillBtn(c, p, fmt.Sprintf("pr-chk-log-%d", i), logLbl, kubai.ScrollText(), logOpen, false, false).
									OnClick(func() {
										if logOpen {
											pv.gh.prCheckLogOpen[ch.Name] = false
										} else {
											s.loadPRCheckLog(t.ID, pv, ch)
										}
									})
								lobeBtn(c, p, fmt.Sprintf("pr-chk-fix-%d", i), s.tr("Fix this check"), btnOpts{
									Variant: action.Primary,
									Size:    ltheme.Small,
									Icon:    kubai.Wrench(),
									Loading: pv.gh.prFixingCI,
								}).OnClick(func() { s.triggerPRCheckFix(t, pv, *detail, ch.Name) })
							})

							if logOpen {
								logText := pv.gh.prCheckLogs[ch.Name]
								ui.Scroll(c.Key(fmt.Sprintf("pr-chk-log-box-%d", i))).FillWidth().MaxHeight(220).
									Padding(9, scrollbarGutter, 9, 11).ScrollbarInsets(2, 0, 2, 0).Radius(9).Background(p.CodeBg.Alpha(0.72)).Border(1, liquidGlassBorder(p).Alpha(0.55)).Children(func() {
									if logText == "" && logLoading {
										rm := s.reduceMotion(c)
										ui.Row(c).Gap(7).AlignItems(ui.Center).Padding(4, 0).Children(func() {
											wsSpinnerRing(c, p, fmt.Sprintf("pr-chk-log-spin-%d", i), 12, p.Accent, rm)
											liveText(c, fmt.Sprintf("pr-chk-log-lbl-%d", i), s.tr("Loading…"), true, rm).
												FontSize(11.5).TextColor(p.TextMuted).SingleLine()
										})
										return
									}
									ui.Text(c, logText).Font(p.CodeFont).FontSize(10.5).LineHeight(1.48).TextColor(p.TextMuted).Selectable()
								})
							}
						}
					})
				}
			})
		})
	})
}

func (s *desktop) prFilesTab(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	if len(detail.Files) == 0 {
		s.wsEmptyState(c, p, "pr-files-empty", kubai.FileDiff(), s.tr("No changed files"), "", "", nil)
		return
	}
	bypass := s.ghGlassBypass()
	ui.Scroll(c.Key(fmt.Sprintf("pr-files-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).
		Background(p.Canvas.Alpha(0.18)).Padding(8, 12, 108, 12).Children(func() {
		ui.Column(c).FillWidth().Gap(2).Children(func() {
			for i, fItem := range detail.Files {
				f := fItem
				base := path.Base(f.Path)
				dir := path.Dir(f.Path)
				row := ui.ButtonBase(c.Key(fmt.Sprintf("pr-file-%d-%s", i, f.Path))).Label(f.Path).
					FillWidth().MinHeight(38).Padding(6, 10).Gap(9).Radius(9).Justify(ui.Start).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if row.Hovered() {
					row.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypass)).
						Border(1, floatingDockGlassBorder(p).Alpha(0.7))
				} else {
					row.Border(1, ui.Transparent)
				}
				row.Children(func() {
					stChar := "M"
					switch strings.ToLower(f.Status) {
					case "added":
						stChar = "A"
					case "deleted", "removed":
						stChar = "D"
					case "renamed":
						stChar = "R"
					}
					stBg, stFg := gitStatusPalette(p, stChar)
					ui.Box(c).MinWidth(18).Height(18).Padding(0, 4).Radius(5).Center().Shrink(0).
						Background(stBg.Alpha(0.85)).Border(1, stFg.Alpha(0.24)).Children(func() {
						ui.Text(c, stChar).Font(p.CodeFont).FontSize(10).FontWeight(660).TextColor(stFg).SingleLine()
					})
					fileIconView(c, f.Path, 14)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Text(c, base).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
						if dir != "." && dir != "" {
							ui.Text(c, dir).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						}
					})
					renderDiffDeltaPair(c, p, f.Additions, f.Deletions, 11, 580)
				}).OnClick(func() {
					s.openWorkspacePage(wsPageFiles)
					s.openFile(t.ID, f.Path)
				})
			}
		})
	})
}

func prMergeMethodLabel(s *desktop, method string) string {
	switch method {
	case "merge":
		return s.tr("Merge commit")
	case "rebase":
		return s.tr("Rebase & merge")
	default:
		return s.tr("Squash & merge")
	}
}

// prMergeDock renders a sleek, compact floating Liquid Glass merge capsule (zero footer clutter).
func (s *desktop) prMergeDock(c *ui.Context, p palette, t domain.Thread, pv *panelView, detail *app.GitHubPRDetail) {
	bypass := s.ghGlassBypass()
	dockTint := floatingDockGlassTint(p, false)

	ui.Column(c.Key("pr-merge-dock")).FillWidth().Padding(10, 13).Gap(7).Radius(15).Shrink(0).
		Material(liquidDockMaterial(p, dockTint, frostedOpaqueFallback(dockTint), 0.42, bypass)).
		Border(1, floatingDockGlassBorder(p)).
		Shadow(0, 10, 28, 0, floatingDockGlassShadow(p)).Children(func() {
		if detail.State == "MERGED" {
			ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.CircleCheck()).FontSize(14).TextColor(p.Success)
				ui.Text(c, fmt.Sprintf("PR #%d %s", detail.Number, s.tr("Merged"))).FontSize(12).FontWeight(600).TextColor(p.Success)
			})
			return
		}
		if detail.State == "CLOSED" {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.CircleSlash()).FontSize(14).TextColor(p.TextSubtle)
				ui.Text(c, fmt.Sprintf("PR #%d %s", detail.Number, s.tr("Closed"))).FontSize(12).TextColor(p.TextMuted).Grow(1)
				s.ghLiquidPillBtn(c, p, "pr-reopen", s.tr("Reopen PR"), kubai.GitPullRequest(), false, false, false).
					OnClick(func() { s.runGitHubPRAction(t.ID, pv, detail.Number, "reopen") })
			})
			return
		}

		// Line 1: concise mergeability indicator
		stIcon := kubai.CircleCheck()
		stCol := p.Success
		stTxt := s.tr("Mergeable")
		switch {
		case detail.Mergeable == "CONFLICTING" || detail.MergeStateStatus == "DIRTY":
			stIcon, stCol, stTxt = kubai.TriangleAlert(), p.Danger, s.tr("Has merge conflicts")
		case detail.MergeStateStatus == "BEHIND":
			stIcon, stCol, stTxt = kubai.Clock(), p.Warning, s.tr("Branch behind base")
		case detail.MergeStateStatus == "BLOCKED" || detail.MergeStateStatus == "UNSTABLE" || detail.CheckFailCount > 0:
			stIcon, stCol, stTxt = kubai.ShieldAlert(), p.Warning, s.tr("Merge blocked")
		}
		ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, stIcon).FontSize(13).TextColor(stCol).Shrink(0)
			ui.Text(c, stTxt).FontSize(11.5).FontWeight(560).TextColor(stCol).Grow(1).MinWidth(0).SingleLine()
			if detail.MergeStateStatus == "BEHIND" {
				s.ghLiquidPillBtn(c, p, "pr-update-branch", s.tr("Update branch"), kubai.RefreshCw(), false, false, false).
					OnClick(func() { s.runGitHubPRAction(t.ID, pv, detail.Number, "update_branch") })
			}
		})

		// Line 2: Compact Liquid Glass strategy dropdown + Primary Merge PR button
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			stratLbl := prMergeMethodLabel(s, pv.gh.prMergeMethod)
			if pv.gh.prDeleteBranch {
				stratLbl += " · -br"
			}
			stratBtn := ui.ButtonBase(c.Key("pr-merge-strategy")).Label(s.tr("Merge strategy")).
				Height(28).Padding(0, 9).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
				Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.Surface, true, bypass)).
				Border(1, floatingDockGlassBorder(p)).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(stratBtn, p, s.reduceMotion(c), false)
			stratBtn.Children(func() {
				ui.Text(c, stratLbl).FontSize(11.5).FontWeight(550).TextColor(p.Text).SingleLine()
				ui.Icon(c, kubai.ChevronDown()).FontSize(11).TextColor(p.TextSubtle)
			})
			liquidPopover(c, "pr-merge-strat-pop", stratBtn, &pv.gh.prMergeMenuOpen, overlay.Top, p, bypass, func() {
				ui.Column(c).Width(196).Gap(2).Children(func() {
					methods := []struct{ id, label string }{
						{"squash", s.tr("Squash & merge")},
						{"merge", s.tr("Merge commit")},
						{"rebase", s.tr("Rebase & merge")},
					}
					for _, mt := range methods {
						m := mt
						sel := pv.gh.prMergeMethod == m.id
						row := ui.ButtonBase(c.Key("pr-merge-m-"+m.id)).Label(m.label).
							FillWidth().Height(30).Padding(0, 9).Gap(8).Radius(8).
							AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
						styleGlassOptionRow(row, p, sel, row.Hovered())
						row.Children(func() {
							ui.Text(c, m.label).FontSize(12).FontWeight(540).TextColor(p.Text).Grow(1).SingleLine()
							if sel {
								ui.Icon(c, kubai.Check()).FontSize(12.5).TextColor(p.Accent)
							}
						}).OnClick(func() {
							pv.gh.prMergeMethod = m.id
							pv.gh.prMergeMenuOpen = false
						})
					}
					ui.Box(c).FillWidth().Height(1).Margin(3, 6).Background(p.BorderSubtle.Alpha(0.6))
					delRow := ui.ButtonBase(c.Key("pr-merge-delbr")).Label(s.tr("Delete branch")).
						FillWidth().Height(30).Padding(0, 9).Gap(8).Radius(8).
						AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
					styleGlassOptionRow(delRow, p, pv.gh.prDeleteBranch, delRow.Hovered())
					delRow.Children(func() {
						ui.Text(c, s.tr("Delete branch")).FontSize(12).FontWeight(520).TextColor(p.Text).Grow(1).SingleLine()
						if pv.gh.prDeleteBranch {
							ui.Icon(c, kubai.Check()).FontSize(12.5).TextColor(p.Accent)
						}
					}).OnClick(func() { pv.gh.prDeleteBranch = !pv.gh.prDeleteBranch })
				})
			})

			ui.Spacer(c)

			applyGlassButtonMotion(lobeBtn(c, p, "pr-merge-btn", s.tr("Merge PR"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     kubai.GitPullRequest(),
				Disabled: detail.IsDraft || detail.Mergeable == "CONFLICTING" || pv.gh.prMerging,
				Loading:  pv.gh.prMerging,
			}), p, s.reduceMotion(c), false).OnClick(func() {
				methodName := strings.ToUpper(pv.gh.prMergeMethod)
				s.ask(fmt.Sprintf("%s (#%d · %s)", s.tr("Confirm merge PR"), detail.Number, methodName), func() {
					s.mergeGitHubPR(t.ID, pv, detail.Number)
				})
			})
		})
	})
}

// --- Issue Panel View ---

func (s *desktop) issuePanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	pv.gh.ensureDefaults()
	if !pv.gh.issueLoaded && !pv.gh.issueLoading && s.ctx != nil {
		s.loadGitHubIssues(t.ID, false)
	}

	reduceMotion := s.reduceMotion(c)
	rank := 0
	viewKey := "issue-list"
	if pv.gh.issueSelected > 0 {
		rank = 1
		viewKey = fmt.Sprintf("issue-detail-%d", pv.gh.issueSelected)
	}
	navKey := "ws-issue-nav-" + t.ID
	host := ui.Column(c.Key("issue-view-host-" + t.ID)).Grow(1).FillWidth().MinHeight(0).Clip()
	nav := s.evalPaneNavTransition(c, host, navKey, viewKey, rank, reduceMotion)
	listScroll := ui.Local(host, "issue-list-scroll-state-"+t.ID, func() ui.ScrollState { return ui.ScrollState{} })
	host.Children(func() {
		stage := ui.Column(c.Key("issue-view-stage-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
		if nav.ReduceMotion && nav.InFlight {
			stage.Opacity(nav.StageAlpha)
		}
		stage.Children(func() {
			if pv.gh.issueSelected > 0 {
				s.issueDetailView(c, p, t, pv, host, navKey, nav)
				return
			}
			s.issueListView(c, p, t, pv, host, navKey, nav, listScroll)
		})
	})
}

func (s *desktop) issueListView(c *ui.Context, p palette, t domain.Thread, pv *panelView, navHost ui.Element, navKey string, nav paneNavSnapshot, listScroll *ui.ScrollState) {
	defer clearPaneNavPendingRestore(navHost, navKey)
	bypass := s.ghGlassBypass()
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	kbdFlight := paneNavKeyboardFlight(navHost, navKey)

	ui.Column(c).Padding(10, 14, 9, 14).Gap(8).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(liquidGlassBorder(p).Alpha(0.45)).Children(func() {
		ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
			filters := []struct{ id, label string }{
				{"open", s.tr("Open")},
				{"closed", s.tr("Closed")},
				{"all", s.tr("All")},
			}
			trackBg, trackBorder := glassChoiceTrackColors(p)
			issueTrack := ui.Row(c.Key("issue-filter-track-"+t.ID)).Padding(2).Gap(2).Radius(radiusPill).
				Background(trackBg).Border(1, trackBorder).Shrink(0)
			var issueItems []elasticPillItem
			var issueGlide bool
			paintIssuePill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
				paintLiquidElasticPill(pt, p, pr, pr.H/2, floatingDockGlassBorder(p), ui.Transparent, 0, bypass, alpha)
			}
			issueTrack.Children(func() {
				for _, fl := range filters {
					f := fl
					active := pv.gh.issueFilter == f.id
					btn := ui.ButtonBase(c.Key("issue-filter-"+f.id)).Label(f.label).
						Height(22).Padding(0, 8).Radius(radiusPill).Center().Border(1, ui.Transparent).Cursor(ui.CursorPointer)
					applyGlassButtonMotion(btn, p, reduceMotion, false)
					issueItems = append(issueItems, elasticPillItem{Key: f.id, El: btn})
					fg := p.TextMuted
					if active {
						paintElasticPillFallback(btn, &issueGlide, 0, paintIssuePill)
						fg = p.Text
					} else if btn.Hovered() {
						btn.Background(p.SurfaceHover.Alpha(0.55))
						fg = p.Text
					}
					btn.Children(func() {
						ui.Text(c, f.label).FontSize(11).FontWeight(490).TextColor(fg).SingleLine()
					}).OnClick(func() {
						if pv.gh.issueFilter != f.id {
							pv.gh.issueFilter = f.id
							pv.gh.issueList = nil
							s.loadGitHubIssues(t.ID, true)
						}
					})
				}
			})
			issueSnap := attachElasticPill(issueTrack, "issue-filter-"+t.ID, pv.gh.issueFilter, issueItems, elasticPillOpts{
				Axis:            elasticPillHorizontal,
				MaxCrossSqueeze: 0.15,
				ReduceMotion:    reduceMotion,
				Instant:         p.Transition.Duration < 0 || s.themeWave.active,
			}, paintIssuePill)
			issueGlide = issueSnap.Active

			ui.Spacer(c)

			s.ghGhostIconBtn(c, p, "issue-refresh", s.tr("Refresh"), kubai.RefreshCw(), false, pv.gh.issueLoading).
				OnClick(func() { s.loadGitHubIssues(t.ID, true) })
		})

		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Children(func() {
				glassFieldInput(c.Key("issue-search"), p, &pv.gh.issueSearch, field.InputProps{
					Placeholder: s.tr("Filter issues…"),
					Prefix:      kubai.Search(),
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Label(s.tr("Filter issues…"))
			})
			repoLbl := pv.gh.repoSlug
			if repoLbl == "" {
				repoLbl = "owner/repo"
			}
			repoBtn := ui.ButtonBase(c.Key("issue-edit-repo")).Label(s.tr("Change repository")).
				Height(26).Padding(0, 8).Gap(5).Radius(7.5).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer)
			if repoBtn.Hovered() || pv.gh.repoEdit {
				repoBtn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypass)).
					Border(1, floatingDockGlassBorder(p))
			} else {
				repoBtn.Background(p.Surface.Alpha(0.35)).Border(1, liquidGlassBorder(p).Alpha(0.5))
			}
			repoBtn.Children(func() {
				ui.Icon(c, kubai.FolderGit2()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, repoLbl).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(135)
			}).OnClick(func() {
				pv.gh.repoEdit = !pv.gh.repoEdit
				if pv.gh.repoEdit {
					pv.gh.repoDraft = pv.gh.repoSlug
				}
			})
		})

		if pv.gh.repoEdit {
			s.renderGitHubRepoEditor(c, p, t, pv, false)
		}
	})

	if pv.gh.issueLoading && len(pv.gh.issueList) == 0 {
		s.wsLoadingView(c, p, "issue-list-loading", s.tr("Loading issues…"), 3)
		return
	}

	if pv.gh.issueLoaded && pv.gh.repoSlug == "" && len(pv.gh.issueList) == 0 {
		ui.Column(c).Grow(1).FillWidth().Padding(24, 20).Gap(12).Center().Children(func() {
			s.wsEmptyState(c, p, "issue-no-repo", kubai.FolderGit2(), s.tr("No GitHub repository detected"),
				s.tr("Enter owner/repo (e.g. owner/repo)"), "", nil)
			ui.Box(c).FillWidth().MaxWidth(320).Children(func() {
				s.renderGitHubRepoEditor(c, p, t, pv, false)
			})
		})
		return
	}

	query := strings.ToLower(strings.TrimSpace(pv.gh.issueSearch))
	filtered := make([]app.GitHubIssueSummary, 0, len(pv.gh.issueList))
	for _, it := range pv.gh.issueList {
		if query != "" {
			hay := strings.ToLower(fmt.Sprintf("#%d %s %s %s", it.Number, it.Title, it.Author, strings.Join(it.Labels, " ")))
			if !strings.Contains(hay, query) {
				continue
			}
		}
		filtered = append(filtered, it)
	}

	if len(filtered) == 0 {
		if query != "" {
			if pv.gh.issueLoading {
				wsShimmerBar(c, p, "issue-search-sync-bar", reduceMotion)
			}
			s.wsEmptyState(c, p, "issue-search-empty", kubai.Search(), s.tr("No matching issues"),
				s.tr("Try another keyword or clear the search filter."), s.tr("Clear search"), func() {
					pv.gh.issueSearch = ""
				})
			return
		}
		if !pv.gh.issueLoading {
			s.wsEmptyState(c, p, "issue-list-empty", kubai.CircleAlert(), s.tr("No issues found"),
				s.tr("No issues under this filter yet."), s.tr("Refresh"), func() {
					s.loadGitHubIssues(t.ID, true)
				})
			return
		}
	}

	if pv.gh.issueLoading {
		wsShimmerBar(c, p, "issue-sync-bar", reduceMotion)
	}

	listWrap := ui.Column(c.Key("issue-list-body-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
	if nav.InFlight && nav.Direction < 0 && !nav.ReduceMotion {
		listWrap.Opacity(nav.ListAlpha)
	}
	listWrap.Children(func() {
		ui.Scroll(c.Key("issue-list-scroll")).TrackScroll(listScroll).Grow(1).FillWidth().MinHeight(0).Padding(8, 12, 16, 12).Children(func() {
			ui.Column(c).FillWidth().Gap(2).Children(func() {
				for i, item := range filtered {
					iss := item
					rowKey := fmt.Sprintf("issue-%d", iss.Number)
					row := ui.ButtonBase(c.Key(fmt.Sprintf("issue-card-%d", iss.Number))).Label(iss.Title).
						FillWidth().Padding(11, 12).Radius(11).Column().Gap(5).AlignItems(ui.Stretch).
						Cursor(ui.CursorPointer)
					consumePaneNavRestoreRow(navHost, navKey, rowKey, row)
					applyGlassButtonMotion(row, p, reduceMotion, false)
					hovered := row.Hovered()
					if hovered {
						row.Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceHover, true, bypass)).
							Border(1, floatingDockGlassBorder(p)).
							Shadow(0, 3, 12, 0, floatingDockGlassShadow(p))
					} else {
						row.Border(1, ui.Transparent)
					}
					row.Children(func() {
						ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Start).Children(func() {
							stIc := kubai.CircleAlert()
							stCol := p.Success
							if iss.State == "closed" {
								stIc, stCol = kubai.CircleCheck(), p.Accent
							}
							ui.Icon(c, stIc).FontSize(14).TextColor(stCol).Margin(2, 0, 0, 0).Shrink(0)
							ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
								ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
									applySharedNavText(
										ui.Text(c.Key(fmt.Sprintf("issue-row-num-%d", iss.Number)), fmt.Sprintf("#%d", iss.Number)).Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).SingleLine(),
										wsIssueNumMatch{t.ID, iss.Number}, reduceMotion, instant, kbdFlight,
									)
									ui.Spacer(c)
									if iss.CommentsCount > 0 {
										ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
											ui.Icon(c, kubai.MessageSquare()).FontSize(10.5).TextColor(p.TextSubtle)
											ui.Text(c, fmt.Sprint(iss.CommentsCount)).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
										})
									}
								})
								applySharedNavText(
									ui.Text(c.Key(fmt.Sprintf("issue-row-title-%d", iss.Number)), iss.Title).FontSize(13).FontWeight(600).TextColor(p.Text).LineHeight(1.38),
									wsIssueTitleMatch{t.ID, iss.Number}, reduceMotion, instant, kbdFlight,
								)
								if len(iss.Labels) > 0 {
									ui.Row(c).FillWidth().Gap(4).Wrap().Children(func() {
										for _, lb := range iss.Labels {
											ui.Text(c, lb).FontSize(10).FontWeight(530).TextColor(p.TextMuted).
												Padding(1, 6).Radius(999).Background(p.Surface.Alpha(0.55)).Border(1, liquidGlassBorder(p).Alpha(0.5)).SingleLine()
										}
									})
								}
								ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
									if iss.Author != "" {
										ui.Text(c, "@"+iss.Author).FontSize(11).TextColor(p.TextSubtle).SingleLine()
									}
									ui.Spacer(c)
									if rel := ghRelativeTime(iss.UpdatedAt, s.isZH()); rel != "" {
										ui.Text(c, rel).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									}
								})
							})
						})
					}).OnClick(func() {
						markPaneNavDrill(navHost, navKey, rowKey, row.FocusVisible())
						s.loadGitHubIssueDetail(t.ID, iss.Number, false)
					})
					if i < len(filtered)-1 && !hovered {
						ui.Box(c).FillWidth().Height(1).Margin(0, 10).Background(p.BorderSubtle.Alpha(0.45))
					}
				}
			})
		})
	})
}

func (s *desktop) issueDetailView(c *ui.Context, p palette, t domain.Thread, pv *panelView, navHost ui.Element, navKey string, nav paneNavSnapshot) {
	detail := pv.gh.issueDetail
	num := pv.gh.issueSelected
	bypass := s.ghGlassBypass()
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	kbdFlight := paneNavKeyboardFlight(navHost, navKey)
	ready := detail != nil && detail.Number == num
	headerTitle := ""
	if ready {
		headerTitle = detail.Title
	} else {
		for _, item := range pv.gh.issueList {
			if item.Number == num {
				headerTitle = item.Title
				break
			}
		}
	}
	chrome := resolveAtelierChrome(p)

	ui.Column(c).Padding(10, 16, 10, 16).Gap(7).Shrink(0).
		Material(shellGlassMaterial(p, chrome.RightIslandBg, 0.30, 0.30, 14, bypass)).
		BorderWidth(0, 0, 1, 0).BorderColor(liquidGlassBorder(p).Alpha(0.5)).Children(func() {
		ui.Row(c).FillWidth().Height(26).Gap(6).AlignItems(ui.Center).Children(func() {
			backBtn := ui.ButtonBase(c.Key("issue-detail-back")).Label(s.tr("Back to Issue list")).
				Height(24).Padding(0, 6, 0, 2).Gap(3).Radius(7).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(backBtn, p, reduceMotion, false)
			if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
				backBtn.Translate(nav.BackOffsetX, 0).Opacity(nav.BackAlpha)
			}
			consumePaneNavFocusBack(navHost, navKey, backBtn)
			backFg := p.TextMuted
			if backBtn.Hovered() {
				backBtn.Background(p.SurfaceHover.Alpha(0.6))
				backFg = p.Text
			}
			backBtn.Children(func() {
				ui.Icon(c, kubai.ChevronLeft()).FontSize(13.5).TextColor(backFg)
				ui.Text(c, s.tr("Back to Issues")).FontSize(11.5).FontWeight(540).TextColor(backFg).SingleLine()
			}).OnClick(func() {
				markPaneNavBack(navHost, navKey, backBtn.FocusVisible())
				pv.gh.issueSelected = 0
				pv.gh.issueMoreMenuOpen = false
			})

			applySharedNavText(
				ui.Text(c.Key(fmt.Sprintf("issue-det-num-%d", num)), fmt.Sprintf("#%d", num)).Font(p.CodeFont).FontSize(11.5).FontWeight(620).TextColor(p.TextSubtle).SingleLine(),
				wsIssueNumMatch{t.ID, num}, reduceMotion, instant, kbdFlight,
			)
			if ready {
				lbl := s.tr("Open")
				bg, fg := p.SuccessSurface.Alpha(0.85), p.Success
				if detail.State == "closed" {
					lbl = s.tr("Closed")
					bg, fg = p.AccentSurface.Alpha(0.85), p.Accent
				}
				stateTxt := ui.Text(c, lbl).FontSize(10).FontWeight(620).TextColor(fg).Padding(1.5, 7).Radius(999).Background(bg).SingleLine()
				if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
					stateTxt.Opacity(nav.BodyAlpha)
				}
			}
			ui.Spacer(c)
			utilRow := ui.Row(c.Key(fmt.Sprintf("issue-det-util-%d", num))).Gap(6).AlignItems(ui.Center).Shrink(0)
			if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
				utilRow.Opacity(nav.BodyAlpha)
			}
			utilRow.Children(func() {
				if ready && detail.URL != "" {
					s.ghGhostIconBtn(c, p, "issue-open-url", s.tr("Open on GitHub"), kubai.ExternalLink(), false, false).
						OnClick(func() { s.openFolderInOS(detail.URL) })
				}
				s.ghGhostIconBtn(c, p, "issue-detail-refresh", s.tr("Refresh"), kubai.RefreshCw(), false, pv.gh.issueDetailLoading).
					OnClick(func() { s.loadGitHubIssueDetail(t.ID, num, false) })

				if ready {
					moreBtn := s.ghGhostIconBtn(c, p, "issue-more-btn", s.tr("More actions"), kubai.Ellipsis(), pv.gh.issueMoreMenuOpen, false)
					liquidPopover(c, "issue-more-pop", moreBtn, &pv.gh.issueMoreMenuOpen, overlay.Bottom, p, bypass, func() {
						ui.Column(c).Width(164).Gap(2).Children(func() {
							if detail.State == "closed" {
								r := ui.ButtonBase(c.Key("issue-reopen")).Label(s.tr("Reopen Issue")).
									FillWidth().Height(30).Padding(0, 9).Gap(8).Radius(8).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
								styleGlassOptionRow(r, p, false, r.Hovered())
								r.Children(func() {
									ui.Icon(c, kubai.CircleAlert()).FontSize(13).TextColor(p.Success)
									ui.Text(c, s.tr("Reopen Issue")).FontSize(12).FontWeight(520).TextColor(p.Text)
								}).OnClick(func() {
									pv.gh.issueMoreMenuOpen = false
									s.setGitHubIssueState(t.ID, pv, detail.Number, "reopen")
								})
							} else {
								r := ui.ButtonBase(c.Key("issue-close")).Label(s.tr("Close Issue")).
									FillWidth().Height(30).Padding(0, 9).Gap(8).Radius(8).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
								styleGlassOptionRow(r, p, false, r.Hovered())
								r.Children(func() {
									ui.Icon(c, kubai.X()).FontSize(13).TextColor(p.Danger)
									ui.Text(c, s.tr("Close Issue")).FontSize(12).FontWeight(520).TextColor(p.Danger)
								}).OnClick(func() {
									pv.gh.issueMoreMenuOpen = false
									s.ask(fmt.Sprintf("%s #%d?", s.tr("Close Issue"), detail.Number), func() {
										s.setGitHubIssueState(t.ID, pv, detail.Number, "close")
									})
								})
							}
						})
					})
				}
			})
		})

		if headerTitle != "" {
			applySharedNavText(
				ui.Text(c.Key(fmt.Sprintf("issue-det-title-%d", num)), headerTitle).FontSize(15).FontWeight(650).LetterSpacing(-0.2).TextColor(p.Text).LineHeight(1.36).Selectable(),
				wsIssueTitleMatch{t.ID, num}, reduceMotion, instant, kbdFlight,
			)
		}

		if ready {
			metaRow := ui.Row(c).Gap(6).Wrap().AlignItems(ui.Center)
			if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
				metaRow.Opacity(nav.BodyAlpha)
			}
			metaRow.Children(func() {
				ui.Text(c, "@"+detail.Author).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted)
				if rel := ghRelativeTime(detail.CreatedAt, s.isZH()); rel != "" {
					ui.Text(c, "· "+rel).FontSize(11).TextColor(p.TextSubtle)
				}
				if detail.Milestone != "" {
					ui.Text(c, detail.Milestone).FontSize(10).TextColor(p.Accent).Padding(1.5, 7).Radius(999).Background(p.AccentSurface.Alpha(0.85))
				}
				for _, lb := range detail.Labels {
					ui.Text(c, lb).FontSize(10).TextColor(p.TextMuted).Padding(1.5, 7).Radius(999).Background(p.Surface.Alpha(0.55)).Border(1, liquidGlassBorder(p).Alpha(0.5))
				}
				ui.Spacer(c)
				applyGlassButtonMotion(lobeBtn(c, p, "issue-work-agent", s.tr("Work on Issue"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Sparkles(),
				}), p, reduceMotion, false).OnClick(func() {
					prompt := buildIssueWorkPrompt(*detail)
					s.dispatchPromptToSession(t.ID, prompt, fmt.Sprintf("已将 Issue #%d 派发给当前会话 Agent 处理", detail.Number))
				})
			})
		}
	})

	if ready && pv.gh.issueDetailLoading {
		wsShimmerBar(c, p, fmt.Sprintf("issue-detail-sync-%d", num), reduceMotion)
	}

	bodyStateKey := fmt.Sprintf("issue-body-load-%d", num)
	bodyRank := 0
	if ready {
		bodyStateKey = fmt.Sprintf("issue-body-ready-%d", num)
		bodyRank = 1
	} else if !pv.gh.issueDetailLoading {
		bodyStateKey = fmt.Sprintf("issue-body-empty-%d", num)
		bodyRank = 1
	}
	detailHost := ui.Column(c.Key(fmt.Sprintf("issue-detail-body-host-%d", num))).Grow(1).FillWidth().MinHeight(0).Clip()
	dProg, dDir := s.localRevealAnim(c, detailHost, "issue-detail-load-anim", bodyStateKey, bodyRank, 190*time.Millisecond, reduceMotion)
	detailHost.Children(func() {
		stage := ui.Column(c.Key("issue-detail-body-stage-" + bodyStateKey)).Grow(1).FillWidth().MinHeight(0)
		alpha := float32(1)
		tx, ty := float32(0), float32(0)
		if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
			alpha *= nav.BodyAlpha
			tx += nav.BodyOffsetX
		}
		if dProg < 0.999 {
			alpha *= 0.18 + 0.82*dProg
			ty += (1 - dProg) * 10 * dDir
		}
		if tx != 0 || ty != 0 {
			stage.Translate(tx, ty)
		}
		if alpha < 0.999 {
			stage.Opacity(clamp01(alpha))
		}
		stage.Children(func() {
			if !ready {
				if pv.gh.issueDetailLoading {
					s.wsDetailLoadingView(c, p, fmt.Sprintf("issue-detail-loading-%d", num), s.tr("Loading issue…"))
					return
				}
				s.wsEmptyState(c, p, "issue-detail-empty", kubai.CircleAlert(),
					s.tr("Unable to load issue"), s.tr("Retry to fetch details from GitHub."), s.tr("Refresh"), func() {
						s.loadGitHubIssueDetail(t.ID, num, false)
					})
				return
			}

			ui.Scroll(c.Key(fmt.Sprintf("issue-detail-scroll-%d", detail.Number))).Grow(1).FillWidth().MinHeight(0).
				Background(p.Canvas.Alpha(0.24)).Padding(16, 20, 22, 20).Children(func() {
				ui.Column(c).FillWidth().Gap(14).Children(func() {
					// Direct borderless Markdown Issue body
					if strings.TrimSpace(detail.Body) == "" {
						ui.Text(c, s.tr("No description provided.")).FontSize(12.5).TextColor(p.TextSubtle)
					} else {
						s.chatMarkdown(c, t, fmt.Sprintf("issue-body-md-%d", detail.Number), detail.Body, lmarkdown.MarkdownProps{
							Variant:    lmarkdown.Default,
							FontSize:   13,
							LineHeight: 1.62,
						})
					}

					ui.Box(c).FillWidth().Height(1).Margin(2, 0).Background(p.BorderSubtle.Alpha(0.55))

					ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
						ui.Icon(c, kubai.MessageSquare()).FontSize(12.5).TextColor(p.Accent)
						ui.Text(c, fmt.Sprintf("%s · %d", s.tr("Discussion"), len(detail.Comments))).
							FontSize(11.5).FontWeight(610).TextColor(p.TextMuted)
					})
					if len(detail.Comments) == 0 {
						ui.Text(c, s.tr("No comments yet")).FontSize(12).TextColor(p.TextSubtle)
					}
					for ci, cmItem := range detail.Comments {
						cm := cmItem
						ui.Column(c.Key(fmt.Sprintf("issue-cm-%d-%d", detail.Number, ci))).
							FillWidth().Padding(8, 2, 10, 2).Gap(5).
							BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Text(c, "@"+cm.Author).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()
								ui.Spacer(c)
								ui.Text(c, ghRelativeTime(cm.CreatedAt, s.isZH())).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
							})
							s.chatMarkdown(c, t, fmt.Sprintf("issue-cm-md-%d-%d", detail.Number, ci), cm.Body, lmarkdown.MarkdownProps{
								Variant:    lmarkdown.Default,
								FontSize:   12.5,
								LineHeight: 1.58,
							})
						})
					}

					// Borderless Liquid Glass Issue Reply Composer
					compCard := ui.Column(c.Key("issue-composer")).FillWidth().Radius(radiusShell).Clip().Transition(p.Transition)
					compFocused := compCard.FocusWithin()
					compTint := floatingDockGlassTint(p, compFocused)
					compCard.Material(liquidDockMaterial(p, compTint, frostedOpaqueFallback(compTint), 0.46, bypass))
					paintComposerChrome(compCard, p, compFocused, false, radiusShell, true)
					compCard.Children(func() {
						ui.Column(c).FillWidth().Children(func() {
							ui.Row(c).FillWidth().Padding(8, 12, 7, 14).AlignItems(ui.Center).
								BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.45)).Children(func() {
								ui.Text(c, s.tr("Comment")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
								ui.Spacer(c)
								ic := kubai.Eye()
								lbl := s.tr("Preview")
								if pv.gh.issueCommentPreview {
									ic = kubai.Code()
									lbl = s.tr("Edit")
								}
								prevToggle := ui.ButtonBase(c.Key("issue-compose-prev")).Label(lbl).
									Height(24).Padding(0, 8).Gap(4).Radius(radiusControl).AlignItems(ui.Center).Cursor(ui.CursorPointer)
								applyGlassButtonMotion(prevToggle, p, reduceMotion, false)
								pCol := p.TextMuted
								if pv.gh.issueCommentPreview {
									prevToggle.Material(liquidPillMaterial(p, p.Accent.Alpha(0.12), p.AccentSurface, true, bypass)).
										Border(1, p.Accent.Alpha(0.28))
									pCol = p.Accent
								} else if prevToggle.Hovered() {
									prevToggle.Background(p.SurfaceHover.Alpha(0.55))
									pCol = p.Text
								}
								prevToggle.Children(func() {
									ui.Icon(c, ic).FontSize(11.5).TextColor(pCol)
									ui.Text(c, lbl).FontSize(11.5).FontWeight(530).TextColor(pCol).SingleLine()
								}).OnClick(func() { pv.gh.issueCommentPreview = !pv.gh.issueCommentPreview })
							})

							compModeRank := 0
							compModeKey := "edit"
							if pv.gh.issueCommentPreview {
								compModeRank = 1
								compModeKey = "prev"
							}
							bodyHost := ui.Column(c.Key("issue-comp-body-host")).FillWidth().Padding(10, 14, 6, 14).Clip()
							bProg, bDir := s.localRevealAnim(c, bodyHost, "issue-comp-mode-anim", fmt.Sprintf("iss:%d:%s", detail.Number, compModeKey), compModeRank, 170*time.Millisecond, reduceMotion)
							bodyHost.Children(func() {
								inner := ui.Column(c.Key("issue-comp-inner-" + compModeKey)).FillWidth()
								if bProg < 0.999 {
									inner.Translate((1-bProg)*10*bDir, 0).Opacity(0.25 + 0.75*bProg)
								}
								inner.Children(func() {
									if pv.gh.issueCommentPreview {
										ui.Box(c).FillWidth().MinHeight(58).Padding(2, 0).Children(func() {
											if strings.TrimSpace(pv.gh.issueCommentDraft) == "" {
												ui.Text(c, s.tr("Empty Markdown document")).FontSize(12).TextColor(p.TextSubtle)
											} else {
												s.chatMarkdown(c, t, fmt.Sprintf("issue-draft-prev-%d", detail.Number), pv.gh.issueCommentDraft, lmarkdown.MarkdownProps{
													Variant:    lmarkdown.Default,
													FontSize:   12.5,
													LineHeight: 1.56,
												})
											}
										})
									} else {
										glassTextArea(c.Key("issue-comment-ta"), p, &pv.gh.issueCommentDraft).
											Placeholder(s.tr("Write a comment or review in Markdown…")).PlaceholderColor(p.TextSubtle).
											Label(s.tr("Comment")).FillWidth().Lines(2, 6).Padding(2, 0).
											FontSize(13).LineHeight(1.55).TextColor(p.Text).FocusRing(false).
											OnTextKey(func(key ui.TextKey) bool {
												if key.Key == ui.KeyEnter && key.Mods == ui.Cmd && strings.TrimSpace(pv.gh.issueCommentDraft) != "" && !pv.gh.issueCommentSending {
													s.submitIssueComment(t.ID, pv, detail.Number)
													return true
												}
												return false
											})
									}
								})
							})

							ui.Row(c).FillWidth().Padding(4, 12, 10, 14).Gap(8).AlignItems(ui.Center).Children(func() {
								ui.Text(c, shortcut("↵")+" "+s.tr("Comment")).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle.Alpha(0.75))
								ui.Spacer(c)
								canSubmit := strings.TrimSpace(pv.gh.issueCommentDraft) != "" && !pv.gh.issueCommentSending
								s.ghComposerSubmitBtn(c, p, "issue-comment-submit", s.tr("Comment"), canSubmit, pv.gh.issueCommentSending, func() {
									s.submitIssueComment(t.ID, pv, detail.Number)
								})
							})
						})
					})
				})
			})
		})
	})
}

// --- Shared Small Badge Renderers ---

func prStateColor(p palette, state string, draft bool) ui.Color {
	if draft {
		return p.TextSubtle
	}
	switch strings.ToUpper(state) {
	case "MERGED":
		return p.Accent
	case "CLOSED":
		return p.Danger
	default:
		return p.Success
	}
}

func (s *desktop) renderPRStateBadge(c *ui.Context, p palette, state string, draft bool) {
	lbl := s.tr("Open")
	bg, fg := p.SuccessSurface.Alpha(0.85), p.Success
	switch {
	case strings.EqualFold(state, "MERGED"):
		lbl, bg, fg = s.tr("Merged"), p.AccentSurface.Alpha(0.85), p.Accent
	case strings.EqualFold(state, "CLOSED"):
		lbl, bg, fg = s.tr("Closed"), p.DangerSurface.Alpha(0.85), p.Danger
	case draft:
		lbl, bg, fg = s.tr("Draft"), p.Surface.Alpha(0.75), p.TextMuted
	}
	ui.Text(c, lbl).FontSize(10).FontWeight(620).TextColor(fg).
		Padding(1.5, 7).Radius(999).Background(bg).SingleLine().Shrink(0)
}

func (s *desktop) renderReviewDecisionChip(c *ui.Context, p palette, decision string) {
	var lbl string
	var bg, fg ui.Color
	switch strings.ToUpper(decision) {
	case "APPROVED":
		lbl, bg, fg = s.tr("Approved"), p.SuccessSurface.Alpha(0.85), p.Success
	case "CHANGES_REQUESTED":
		lbl, bg, fg = s.tr("Changes requested"), p.DangerSurface.Alpha(0.85), p.Danger
	case "REVIEW_REQUIRED":
		lbl, bg, fg = s.tr("Review required"), p.WarningSurface.Alpha(0.85), p.Warning
	case "COMMENTED":
		lbl, bg, fg = s.tr("Comment"), p.Surface.Alpha(0.65), p.TextMuted
	default:
		return
	}
	ui.Text(c, lbl).FontSize(10).FontWeight(600).TextColor(fg).
		Padding(1.5, 6.5).Radius(999).Background(bg).SingleLine().Shrink(0)
}

func (s *desktop) renderPRCheckSummaryPill(c *ui.Context, p palette, pr app.GitHubPRSummary) {
	total := pr.CheckPassCount + pr.CheckFailCount + pr.CheckPendingCount
	if total == 0 {
		return
	}
	var icon *ui.SVG
	var bg, fg ui.Color
	var txt string
	switch pr.CheckSummary {
	case "fail":
		icon, bg, fg = kubai.CircleAlert(), p.DangerSurface.Alpha(0.88), p.Danger
		txt = fmt.Sprintf("%d/%d", pr.CheckFailCount, total)
	case "pending":
		icon, bg, fg = kubai.Clock(), p.WarningSurface.Alpha(0.88), p.Warning
		txt = fmt.Sprintf("%d/%d", pr.CheckPassCount, total)
	default:
		icon, bg, fg = kubai.CircleCheck(), p.SuccessSurface.Alpha(0.88), p.Success
		txt = fmt.Sprintf("%d/%d", pr.CheckPassCount, total)
	}
	ui.Row(c).Gap(3.5).Padding(1.5, 6).Radius(999).AlignItems(ui.Center).Background(bg).Shrink(0).Children(func() {
		ui.Icon(c, icon).FontSize(10).TextColor(fg)
		ui.Text(c, txt).Font(p.CodeFont).FontFeatures("tnum").FontSize(10).FontWeight(620).TextColor(fg).SingleLine()
	})
}
