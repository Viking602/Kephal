package ui

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

const archivedProjectPageSize = 10

type archivedSessionsUIState struct {
	query    string
	expanded map[string]bool
	limits   map[string]int
}

type archivedProjectGroup struct {
	projectKey string
	project    domain.Project
	title      string
	threads    []domain.Thread
}

func (s *desktop) archivedNavBadge() string {
	n := s.archivedThreadCount()
	if n <= 0 {
		return ""
	}
	return fmt.Sprintf("%d", n)
}

func (s *desktop) archivedThreadTimestamp(th domain.Thread) time.Time {
	if !th.ArchivedAt.IsZero() {
		return th.ArchivedAt
	}
	if !th.LastActiveAt.IsZero() {
		return th.LastActiveAt
	}
	return s.threadActivityTime(th.ID)
}

func (s *desktop) formatArchivedTime(now, ts time.Time) string {
	if ts.IsZero() {
		return ""
	}
	if now.Sub(ts) >= 7*24*time.Hour {
		return ts.Local().Format("2006-01-02")
	}
	return s.formatRelativeTime(now, ts)
}

func (s *desktop) archivedProjectGroups(query string) (groups []archivedProjectGroup, totalArchived int, totalProjects int) {
	q := strings.ToLower(strings.TrimSpace(query))
	allBuckets := make(map[string]struct{})
	matched := make(map[string][]domain.Thread)

	for _, th := range s.snapshot.Threads {
		if !s.isSettled(th.ID) {
			continue
		}
		totalArchived++
		proj := s.projectFor(th.ProjectID)
		key := strings.TrimSpace(proj.ID)
		if key == "" {
			key = "_unassigned"
		}
		allBuckets[key] = struct{}{}

		if q != "" {
			titleMatch := strings.Contains(strings.ToLower(th.Title), q)
			projMatch := strings.Contains(strings.ToLower(proj.Name), q)
			branchMatch := strings.Contains(strings.ToLower(th.Branch), q)
			if !titleMatch && !projMatch && !branchMatch {
				continue
			}
		}
		matched[key] = append(matched[key], th)
	}
	totalProjects = len(allBuckets)
	if len(matched) == 0 {
		return nil, totalArchived, totalProjects
	}

	sortThreads := func(list []domain.Thread) {
		sort.SliceStable(list, func(i, j int) bool {
			ti := s.archivedThreadTimestamp(list[i])
			tj := s.archivedThreadTimestamp(list[j])
			if !ti.Equal(tj) {
				return ti.After(tj)
			}
			return list[i].ID > list[j].ID
		})
	}

	seen := make(map[string]bool, len(matched))
	for _, pr := range s.sortedAllProjects() {
		list := matched[pr.ID]
		if len(list) == 0 {
			continue
		}
		seen[pr.ID] = true
		sortThreads(list)
		title := strings.TrimSpace(pr.Name)
		if title == "" {
			title = s.tr("Local folder")
		}
		groups = append(groups, archivedProjectGroup{
			projectKey: pr.ID,
			project:    pr,
			title:      title,
			threads:    list,
		})
	}

	if list := matched["_unassigned"]; len(list) > 0 && !seen["_unassigned"] {
		sortThreads(list)
		groups = append(groups, archivedProjectGroup{
			projectKey: "_unassigned",
			title:      s.tr("Other sessions"),
			threads:    list,
		})
	}
	return groups, totalArchived, totalProjects
}

// Tab 11: Archived sessions — grouped by project, collapsed by default, paginated 10 per project.
func (s *desktop) settingsArchivedPage(c *ui.Context, p palette, narrow bool) {
	query := strings.TrimSpace(s.archivedUI.query)
	groups, totalArchived, totalProjects := s.archivedProjectGroups(query)
	now := c.Now()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	anyExpanded := false
	if query == "" {
		for _, grp := range groups {
			if s.archivedUI.expanded[grp.projectKey] {
				anyExpanded = true
				break
			}
		}
	}

	s.settingsPageHeader(c, p, s.tr("Archived sessions"),
		s.tr("Browse archived sessions grouped by project. Open any session to view its history or unarchive it back to the sidebar."),
		func() {
			if totalArchived == 0 {
				return
			}
			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
				ui.Row(c.Key("archived-summary-pill")).Height(28).Padding(0, 10).Radius(radiusControl).
					AlignItems(ui.Center).Shrink(0).
					Background(settingsGlassTint(p, 0.42, 0.34)).Border(1, settingsGlassCardBorder(p)).Children(func() {
					ui.Text(c, fmt.Sprintf(s.tr("%d archived · %d projects"), totalArchived, totalProjects)).
						FontSize(11.5).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
				})
				if anyExpanded {
					settingsGlassButton(c, p, "archived-collapse-all", s.tr("Collapse all"), kubai.ChevronUp(), true, false, false, func() {
						clear(s.archivedUI.expanded)
					})
				}
			})
		})

	if totalArchived == 0 {
		ui.Column(c.Key("archived-empty-card")).FillWidth().Padding(34, 24).Gap(10).Radius(radiusCard).Clip().AlignItems(ui.Center).
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
			ui.Box(c).Size(40, 40).Radius(10).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
				ui.Icon(c, kubai.Archive()).FontSize(20).TextColor(p.Accent)
			})
			ui.Text(c, s.tr("No archived sessions yet.")).FontSize(14).FontWeight(600).TextColor(p.Text)
			ui.Text(c, s.tr("Archived sessions are moved here to keep your home sidebar focused.")).
				FontSize(12.5).LineHeight(1.5).TextColor(p.TextMuted).TextAlign(ui.Center)
		})
		return
	}

	// Search bar for filtering archived titles / projects
	searchRow := ui.Row(c.Key("archived-search-row")).FillWidth().Height(36).Padding(0, 10, 0, 12).Gap(8).
		AlignItems(ui.Center).Shrink(0)
	styleGlassField(searchRow, p, false)
	searchRow.Children(func() {
		ui.Icon(c, kubai.Search()).FontSize(14).TextColor(p.TextSubtle).Shrink(0)
		glassTextInput(c.Key("archived-search-input"), p, &s.archivedUI.query).
			Placeholder(s.tr("Search archived titles or projects…")).PlaceholderColor(p.TextSubtle).
			Label(s.tr("Search archived titles or projects…")).Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false)
		if s.archivedUI.query != "" {
			clr := ui.ButtonBase(c.Key("archived-search-clear")).Label(s.tr("Clear filters")).
				Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
			if clr.Hovered() {
				clr.Background(settingsGlassHoverBg(p))
			}
			clr.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(12.5).TextColor(p.TextMuted)
			}).OnClick(func() { s.archivedUI.query = "" })
		}
	})

	if len(groups) == 0 {
		ui.Column(c.Key("archived-no-match")).FillWidth().Padding(28, 20).Gap(10).Radius(radiusCard).Clip().AlignItems(ui.Center).
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(20).TextColor(p.TextSubtle)
			ui.Text(c, s.tr("No matching archived sessions.")).FontSize(13.5).FontWeight(560).TextColor(p.Text)
			settingsGlassButton(c, p, "archived-clear-query", s.tr("Clear filters"), nil, true, false, false, func() {
				s.archivedUI.query = ""
			})
		})
		return
	}

	// Project accordion cards (default collapsed; each expanded project shows 10 items + "View more")
	ui.Column(c.Key("archived-project-list")).FillWidth().Gap(10).Children(func() {
		for _, g := range groups {
			grp := g
			projKey := grp.projectKey
			open := query != "" || s.archivedUI.expanded[projKey]

			card := ui.Column(c.Key("archived-proj-card-"+projKey)).FillWidth().Radius(radiusCard).Clip().
				Material(settingsGlassCardMaterial(p)).
				Border(1, settingsGlassCardBorder(p)).
				Shadow(0, 2, 10, 0, settingsGlassCardShadow(p))
			prog := s.animatedDisclosureProgress(card, "archived-proj-fold-"+projKey, open, reduceMotion)

			card.Children(func() {
				hdr := ui.ButtonBase(c.Key("archived-proj-hdr-"+projKey)).Label(grp.title).
					FillWidth().Height(46).Padding(0, 14).Gap(10).
					AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
				if hdr.Hovered() {
					hdr.Background(settingsGlassHoverBg(p))
				}
				hdr.Children(func() {
					ui.Icon(c, kubai.ChevronRight()).Size(13.5, 13.5).FontSize(13.5).
						TextColor(p.TextMuted).Shrink(0).Rotate(90 * prog)
					if grp.project.ID != "" {
						projectBadge(c, grp.project, p.Dark, 20)
					} else {
						ui.Box(c).Size(20, 20).Radius(6).Center().Shrink(0).
							Background(settingsGlassTint(p, 0.55, 0.42)).Border(1, p.BorderSubtle).Children(func() {
							ui.Icon(c, kubai.Folder()).FontSize(12).TextColor(p.IconMuted)
						})
					}
					ui.Text(c, grp.title).FontSize(13.5).FontWeight(600).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
					if grp.project.Archived {
						ui.Row(c).Height(19).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(settingsGlassTint(p, 0.50, 0.36)).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, s.tr("Archived")).FontSize(10.5).FontWeight(520).TextColor(p.TextSubtle).SingleLine()
						})
					}
					ui.Spacer(c)
					ui.Row(c).Height(22).Padding(0, 8).Radius(6).AlignItems(ui.Center).Shrink(0).
						Background(settingsGlassTint(p, 0.45, 0.36)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, fmt.Sprintf(s.tr("%d tasks"), len(grp.threads))).
							FontSize(11.5).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
					})
				}).OnClick(func() {
					if query != "" {
						return
					}
					if s.archivedUI.expanded == nil {
						s.archivedUI.expanded = make(map[string]bool)
					}
					s.archivedUI.expanded[projKey] = !s.archivedUI.expanded[projKey]
				})

				s.animatedDisclosureBody(c, card, "archived-proj-body-"+projKey, open, prog, func() {
					ui.Column(c).FillWidth().Children(func() {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

						limit := s.archivedUI.limits[projKey]
						if limit <= 0 {
							limit = archivedProjectPageSize
						}
						shownCount := min(limit, len(grp.threads))
						visible := grp.threads[:shownCount]
						remaining := len(grp.threads) - shownCount

						for idx, thread := range visible {
							th := thread
							title := strings.TrimSpace(th.Title)
							if title == "" {
								title = s.tr("Untitled")
							}
							tsText := s.formatArchivedTime(now, s.archivedThreadTimestamp(th))
							actionClicked := false

							row := ui.ButtonBase(c.Key("archived-row-"+th.ID)).Label(title).
								FillWidth().Height(42).Padding(0, 14, 0, 18).Gap(10).
								AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
							if row.Hovered() {
								row.Background(settingsGlassHoverBg(p))
							}
							row.Children(func() {
								spec := agentColors(th.Runtime, p.Dark)
								ui.Box(c).Size(18, 18).Center().Shrink(0).Children(func() {
									if hasBrandLogo(th.Runtime) {
										runtimeLogoTinted(c, th.Runtime, 14, spec.LogoMono)
										return
									}
									name := runtimeName(th.Runtime)
									if name == "" {
										name = th.Runtime
									}
									ui.Text(c, monogramLetters(name)).FontSize(10).FontWeight(750).TextColor(spec.Acc).SingleLine()
								})
								ui.Text(c, title).FontSize(13).FontWeight(500).TextColor(p.Text).
									SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if !narrow && tsText != "" {
									ui.Text(c, tsText).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
								}
								unarchiveBtn := ui.ButtonBase(c.Key("archived-unarchive-"+th.ID)).Label(s.tr("Unarchive session")).
									Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								if unarchiveBtn.Hovered() {
									unarchiveBtn.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
								} else {
									unarchiveBtn.Background(settingsGlassControlBg(p, false)).Border(1, settingsGlassCardBorder(p))
								}
								unarchiveBtn.Children(func() {
									icCol := p.IconMuted
									if unarchiveBtn.Hovered() {
										icCol = p.Accent
									}
									ui.Icon(c, kubai.RotateCcw()).FontSize(12).TextColor(icCol).Shrink(0)
									ui.Text(c, s.tr("Unarchive session")).FontSize(11.5).FontWeight(540).TextColor(p.Text).SingleLine()
								})
								if unarchiveBtn.Clicked() {
									actionClicked = true
									s.unarchiveThread(th)
								}
							})
							if row.Clicked() && !actionClicked {
								s.selectThread(th)
								s.narrowPage = 1
							}
							if idx < len(visible)-1 || remaining > 0 || shownCount > archivedProjectPageSize {
								ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle.Alpha(0.75))
							}
						}

						if remaining > 0 || shownCount > archivedProjectPageSize {
							ui.Row(c.Key("archived-proj-footer-"+projKey)).FillWidth().Padding(9, 14).Gap(8).
								AlignItems(ui.Center).Background(settingsGlassTint(p, 0.24, 0.20)).Children(func() {
								ui.Text(c, fmt.Sprintf(s.tr("Showing %d of %d"), shownCount, len(grp.threads))).
									FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
								ui.Spacer(c)
								if shownCount > archivedProjectPageSize {
									settingsGlassButton(c, p, "archived-less-"+projKey, s.tr("Show less"), kubai.ChevronUp(), true, false, false, func() {
										if s.archivedUI.limits == nil {
											s.archivedUI.limits = make(map[string]int)
										}
										s.archivedUI.limits[projKey] = archivedProjectPageSize
									})
								}
								if remaining > 0 {
									moreLabel := fmt.Sprintf(s.tr("View more (%d remaining)"), remaining)
									settingsGlassButton(c, p, "archived-more-"+projKey, moreLabel, kubai.ChevronDown(), true, false, false, func() {
										if s.archivedUI.limits == nil {
											s.archivedUI.limits = make(map[string]int)
										}
										s.archivedUI.limits[projKey] = shownCount + archivedProjectPageSize
									})
								}
							})
						}
					})
				})
			})
		}
	})
}
