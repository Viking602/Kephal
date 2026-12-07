package ui

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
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

type archivedPageData struct {
	groups        []archivedProjectGroup
	totalArchived int
	totalProjects int
	anyExpanded   bool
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
func (s *desktop) settingsArchivedPage(narrow func() bool) {
	c := ui.Current()
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	querySig := ui.NewSignal(s.archivedUI.query)
	ui.Watch(rx.archivedRev.Get, func(_, _ uint64) {
		if querySig.Peek() != s.archivedUI.query {
			querySig.Set(s.archivedUI.query)
		}
	})
	setQuery := func(q string) {
		s.archivedUI.query = q
		if querySig.Peek() != q {
			querySig.Set(q)
		}
		s.bumpArchived()
	}

	dataMemo := ui.NewMemoFunc(func() archivedPageData {
		_ = rx.archivedRev.Get()
		_ = rx.threads.Get()
		_ = rx.projects.Get()
		_ = rx.prefsRev.Get()
		_ = rx.language.Get()
		q := strings.TrimSpace(querySig.Get())
		groups, totalArchived, totalProjects := s.archivedProjectGroups(q)
		anyExpanded := false
		if q == "" {
			for _, grp := range groups {
				if s.archivedUI.expanded[grp.projectKey] {
					anyExpanded = true
					break
				}
			}
		}
		return archivedPageData{
			groups:        groups,
			totalArchived: totalArchived,
			totalProjects: totalProjects,
			anyExpanded:   anyExpanded,
		}
	}, nil)

	s.settingsPageHeaderReactive(
		s.trSig("Archived sessions"),
		s.trSig("Browse archived sessions grouped by project. Open any session to view its history or unarchive it back to the sidebar."),
		func() {
			ui.Show(func() bool { return dataMemo.Get().totalArchived > 0 }, func() {
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Row().Key("archived-summary-pill").Style(
						style.Height(28), style.Padding(0, 10), style.Radius(radiusControl),
						style.Align(style.Center), style.NoShrink(true),
						style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.42, 0.34) })),
						style.BorderWidth(1),
						style.BorderColor(s.palColor(settingsGlassCardBorder)),
					).Children(func() {
						ui.Text(func() string {
							d := dataMemo.Get()
							return fmt.Sprintf(s.tr("%d archived · %d projects"), d.totalArchived, d.totalProjects)
						}).Style(
							style.FontSize(11.5), style.FontWeight(540), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true),
						)
					})
					ui.Show(func() bool { return dataMemo.Get().anyExpanded }, func() {
						settingsGlassButton(s.pal, "archived-collapse-all", s.trSig("Collapse all"), kubai.ChevronUp(), true, false, false, func() {
							clear(s.archivedUI.expanded)
							s.bumpArchived()
						})
					})
				})
			})
		},
	)

	ui.Show(func() bool { return dataMemo.Get().totalArchived == 0 }, func() {
		ui.Column().Key("archived-empty-card").Style(
			style.Width(style.Fill), style.Padding(34, 24), style.Gap(10), style.Radius(radiusCard),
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
				ui.Icon(kubai.Archive()).Style(
					style.FontSize(20),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				)
			})
			ui.Text(s.trSig("No archived sessions yet.")).Style(
				style.FontSize(14), style.FontWeight(600),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Text(s.trSig("Archived sessions are moved here to keep your home sidebar focused.")).Style(
				style.FontSize(12.5), style.LineHeight(1.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				style.TextAlign(style.Center),
			)
		})
	}, func() {
		// Search bar for filtering archived titles / projects
		searchRow := ui.Row().Key("archived-search-row").Style(
			style.Width(style.Fill), style.Height(36), style.Padding(0, 10, 0, 12),
			style.Gap(8), style.Align(style.Center), style.NoShrink(true),
		)
		styleGlassField(searchRow, s.pal, nil)
		searchRow.Children(func() {
			ui.Icon(kubai.Search()).Style(
				style.FontSize(14),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.NoShrink(true),
			)
			in := glassTextInput(s.pal, querySig)
			in.Placeholder(s.trSig("Search archived titles or projects…")).
				OnChange(func() {
					s.archivedUI.query = querySig.Peek()
					s.bumpArchived()
				}).
				Key("archived-search-input").
				Label(s.trSig("Search archived titles or projects…")).
				FocusRing(false).
				Style(
					style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.Grow(1), style.MinWidth(0), style.FontSize(13),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
			ui.Show(func() bool { return querySig.Get() != "" }, func() {
				clr := ui.ButtonBase().Key("archived-search-clear").Label(s.trSig("Clear filters")).Style(
					style.Width(22), style.Height(22), style.Radius(6),
					style.Align(style.Center), style.Justify(style.Center),
					style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						return style.Hover(style.Background(settingsGlassHoverBg(s.pal())))
					}),
				)
				clr.Children(func() {
					ui.Icon(kubai.X()).Style(
						style.FontSize(12.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				}).OnClick(func() { setQuery("") })
			})
		})

		ui.Show(func() bool { return len(dataMemo.Get().groups) == 0 }, func() {
			ui.Column().Key("archived-no-match").Style(
				style.Width(style.Fill), style.Padding(28, 20), style.Gap(10), style.Radius(radiusCard),
				style.Overflow(style.Clip), style.Align(style.Center), style.BorderWidth(1),
				style.BorderColor(s.palColor(settingsGlassCardBorder)),
				style.Shadow(func() style.BoxShadow {
					return style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(s.pal())}
				}),
			).MaterialFunc(func() ui.Material {
				return settingsGlassCardMaterial(s.pal())
			}).Children(func() {
				ui.Icon(kubai.Search()).Style(
					style.FontSize(20),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				ui.Text(s.trSig("No matching archived sessions.")).Style(
					style.FontSize(13.5), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
				settingsGlassButton(s.pal, "archived-clear-query", s.trSig("Clear filters"), nil, true, false, false, func() {
					setQuery("")
				})
			})
		}, func() {
			// Project accordion cards (default collapsed; each expanded project shows 10 items + "View more")
			ui.Column().Key("archived-project-list").Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
				ui.For(
					func() []archivedProjectGroup { return dataMemo.Get().groups },
					func(g archivedProjectGroup) string { return g.projectKey },
					func(initialGrp archivedProjectGroup) {
						projKey := initialGrp.projectKey
						groupFn := func() archivedProjectGroup {
							for _, g := range dataMemo.Get().groups {
								if g.projectKey == projKey {
									return g
								}
							}
							return initialGrp
						}
						openFn := func() bool {
							_ = rx.archivedRev.Get()
							return strings.TrimSpace(querySig.Get()) != "" || s.archivedUI.expanded[projKey]
						}

						card := ui.Column().Key("archived-proj-card-"+projKey).Style(
							style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
							style.BorderWidth(1),
							style.BorderColor(s.palColor(settingsGlassCardBorder)),
							style.Shadow(func() style.BoxShadow {
								return style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(s.pal())}
							}),
						).MaterialFunc(func() ui.Material {
							return settingsGlassCardMaterial(s.pal())
						})

						prog := s.animatedDisclosureProgress(openFn, s.reduceMotion)

						card.Children(func() {
							hdr := ui.ButtonBase().Key("archived-proj-hdr-"+projKey).Label(func() string { return groupFn().title }).Style(
								style.Width(style.Fill), style.Height(46), style.Padding(0, 14), style.Gap(10),
								style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.Hover(style.Background(settingsGlassHoverBg(p))),
										p.TransitionAttr,
									)
								}),
							)
							hdr.Children(func() {
								ui.Icon(kubai.ChevronRight()).Style(
									style.Width(13.5), style.Height(13.5), style.FontSize(13.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.NoShrink(true),
									ui.LivePose(func() style.Transform {
										return style.Transform{Rotate: 90 * prog.Get()}
									}),
								)
								ui.Dynamic(func() {
									grp := groupFn()
									if grp.project.ID != "" {
										projectBadge(grp.project, func() bool { return s.pal().Dark }, 20)
									} else {
										ui.Box().Style(
											style.Width(20), style.Height(20), style.Radius(6),
											style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
											style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.55, 0.42) })),
											style.BorderWidth(1),
											style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
										).Children(func() {
											ui.Icon(kubai.Folder()).Style(
												style.FontSize(12),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
											)
										})
									}
								})
								ui.Text(func() string { return groupFn().title }).Style(
									style.FontSize(13.5), style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1),
								)
								ui.Show(func() bool { return groupFn().project.Archived }, func() {
									ui.Row().Style(
										style.Height(19), style.Padding(0, 6), style.Radius(5),
										style.Align(style.Center), style.NoShrink(true),
										style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.50, 0.36) })),
										style.BorderWidth(1),
										style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
									).Children(func() {
										ui.Text(s.trSig("Archived")).Style(
											style.FontSize(10.5), style.FontWeight(520),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
											style.SingleLine(true),
										)
									})
								})
								ui.Spacer()
								ui.Row().Style(
									style.Height(22), style.Padding(0, 8), style.Radius(6),
									style.Align(style.Center), style.NoShrink(true),
									style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.45, 0.36) })),
									style.BorderWidth(1),
									style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
								).Children(func() {
									ui.Text(func() string {
										_ = rx.language.Get()
										return fmt.Sprintf(s.tr("%d tasks"), len(groupFn().threads))
									}).Style(
										style.FontSize(11.5), style.FontWeight(540), style.FontFeatures("tnum"),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.SingleLine(true),
									)
								})
							}).OnClick(func() {
								if strings.TrimSpace(querySig.Peek()) != "" {
									return
								}
								if s.archivedUI.expanded == nil {
									s.archivedUI.expanded = make(map[string]bool)
								}
								s.archivedUI.expanded[projKey] = !s.archivedUI.expanded[projKey]
								s.bumpArchived()
							})

							s.animatedDisclosureBody("archived-proj-body-"+projKey, openFn, prog, func() {
								ui.Column().Style(style.Width(style.Fill)).Children(func() {
									ui.Box().Style(
										style.Width(style.Fill), style.Height(1),
										style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
									)

									type archivedPageStats struct {
										visible    []domain.Thread
										shownCount int
										remaining  int
										total      int
									}
									pageStatsFn := func() archivedPageStats {
										_ = rx.archivedRev.Get()
										threads := groupFn().threads
										total := len(threads)
										limit := s.archivedUI.limits[projKey]
										if limit <= 0 {
											limit = archivedProjectPageSize
										}
										shownCount := min(limit, total)
										return archivedPageStats{
											visible:    threads[:shownCount],
											shownCount: shownCount,
											remaining:  total - shownCount,
											total:      total,
										}
									}

									ui.For(
										func() []domain.Thread {
											return pageStatsFn().visible
										},
										func(th domain.Thread) string { return th.ID },
										func(initialTh domain.Thread) {
											thID := initialTh.ID
											thFn := func() domain.Thread {
												for _, item := range pageStatsFn().visible {
													if item.ID == thID {
														return item
													}
												}
												return initialTh
											}
											titleFn := func() string {
												_ = rx.language.Get()
												t := strings.TrimSpace(thFn().Title)
												if t == "" {
													return s.tr("Untitled")
												}
												return t
											}
											tsTextFn := func() string {
												_ = rx.language.Get()
												return s.formatArchivedTime(c.Now(), s.archivedThreadTimestamp(thFn()))
											}

											ui.Column().Key("archived-item-"+thID).Style(style.Width(style.Fill)).Children(func() {
												ui.Row().Key("archived-row-"+thID).Style(
													style.Width(style.Fill), style.Height(42),
													style.Padding(0, 14, 0, 18), style.Gap(10),
													style.Align(style.Center),
													style.Dynamic(func() style.Attr {
														p := s.pal()
														return style.Of(
															style.Hover(style.Background(settingsGlassHoverBg(p))),
															p.TransitionAttr,
														)
													}),
												).Children(func() {
													openBtn := ui.ButtonBase().Key("archived-open-"+thID).Label(titleFn).Style(
														style.Grow(1), style.MinWidth(0), style.Height(style.Fill),
														style.Gap(10), style.Align(style.Center), style.Justify(style.Start),
														style.Cursor(style.CursorPointer),
													)
													openBtn.Children(func() {
														ui.Box().Style(
															style.Width(18), style.Height(18),
															style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
														).Children(func() {
															rt := initialTh.Runtime
															if hasBrandLogo(rt) {
																runtimeLogoTinted(rt, 14, func() style.Color {
																	return agentColors(rt, s.pal().Dark).LogoMono
																})
															} else {
																name := runtimeName(rt)
																if name == "" {
																	name = rt
																}
																ui.Text(monogramLetters(name)).Style(
																	style.FontSize(10), style.FontWeight(750),
																	style.TextColor(func() style.Color {
																		return agentColors(rt, s.pal().Dark).Acc
																	}),
																	style.SingleLine(true),
																)
															}
														})
														ui.Text(titleFn).Style(
															style.FontSize(13), style.FontWeight(500),
															style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
															style.SingleLine(true), style.Ellipsis("…"),
															style.Grow(1), style.MinWidth(0),
														)
														ui.Show(func() bool { return !isNarrow() && tsTextFn() != "" }, func() {
															ui.Text(tsTextFn).Style(
																style.FontSize(11.5), style.FontFeatures("tnum"),
																style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
																style.SingleLine(true), style.NoShrink(true),
															)
														})
													}).OnClick(func() {
														s.selectThread(ui.Untrack(thFn))
														s.setNarrowPage(1)
													})

													unarchiveHov := ui.NewSignal(false)
													unarchiveBtn := ui.ButtonBase().Key("archived-unarchive-"+thID).Label(s.trSig("Unarchive session")).Style(
														style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(7),
														style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
														style.Cursor(style.CursorPointer),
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
													unarchiveBtn.OnHover(func(in bool) { unarchiveHov.Set(in) })
													unarchiveBtn.Children(func() {
														ui.Icon(kubai.RotateCcw()).Style(
															style.FontSize(12),
															style.TextColor(func() style.Color {
																p := s.pal()
																if unarchiveHov.Get() {
																	return p.Accent
																}
																return p.IconMuted
															}),
															style.NoShrink(true),
														)
														ui.Text(s.trSig("Unarchive session")).Style(
															style.FontSize(11.5), style.FontWeight(540),
															style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
															style.SingleLine(true),
														)
													}).OnClick(func() {
														s.unarchiveThread(ui.Untrack(thFn))
													})
												})

												ui.Show(func() bool {
													st := pageStatsFn()
													if st.remaining > 0 || st.shownCount > archivedProjectPageSize {
														return true
													}
													return len(st.visible) > 0 && st.visible[len(st.visible)-1].ID != thID
												}, func() {
													ui.Box().Style(
														style.Width(style.Fill), style.Height(1),
														style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.75) })),
													)
												})
											})
										},
									)

									ui.Show(func() bool {
										st := pageStatsFn()
										return st.remaining > 0 || st.shownCount > archivedProjectPageSize
									}, func() {
										ui.Row().Key("archived-proj-footer-"+projKey).Style(
											style.Width(style.Fill), style.Padding(9, 14), style.Gap(8),
											style.Align(style.Center),
											style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.24, 0.20) })),
										).Children(func() {
											ui.Text(func() string {
												_ = rx.language.Get()
												st := pageStatsFn()
												return fmt.Sprintf(s.tr("Showing %d of %d"), st.shownCount, st.total)
											}).Style(
												style.FontSize(11.5), style.FontFeatures("tnum"),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true),
											)
											ui.Spacer()
											ui.Show(func() bool {
												return pageStatsFn().shownCount > archivedProjectPageSize
											}, func() {
												settingsGlassButton(s.pal, "archived-less-"+projKey, s.trSig("Show less"), kubai.ChevronUp(), true, false, false, func() {
													if s.archivedUI.limits == nil {
														s.archivedUI.limits = make(map[string]int)
													}
													s.archivedUI.limits[projKey] = archivedProjectPageSize
													s.bumpArchived()
												})
											})
											ui.Show(func() bool {
												return pageStatsFn().remaining > 0
											}, func() {
												moreLabelFn := func() string {
													_ = rx.language.Get()
													return fmt.Sprintf(s.tr("View more (%d remaining)"), pageStatsFn().remaining)
												}
												settingsGlassButton(s.pal, "archived-more-"+projKey, moreLabelFn, kubai.ChevronDown(), true, false, false, func() {
													st := ui.Untrack(pageStatsFn)
													if s.archivedUI.limits == nil {
														s.archivedUI.limits = make(map[string]int)
													}
													s.archivedUI.limits[projKey] = st.shownCount + archivedProjectPageSize
													s.bumpArchived()
												})
											})
										})
									})
								})
							})
						})
					},
				)
			})
		})
	})
}
