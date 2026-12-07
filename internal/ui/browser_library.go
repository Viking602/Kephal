package ui

import (
	"fmt"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type browserLibraryView struct {
	page      string
	query     string
	bookmarks []browser.Bookmark
	history   []browser.HistoryEntry
	downloads []browser.DownloadFile
	loading   bool
	failed    bool
	request   uint64
}

func (s *desktop) openBrowserLibrary(threadID string, v *browserView, page string) {
	v.setMenuOpen(false)
	v.setFindOpen(false)
	v.setSiteOpen(false)
	v.setLibraryPage(page)
	v.setLibraryQuery("")
	v.library.failed = false
	s.bumpBrowserView(threadID, v)
	s.refreshBrowserLibrary(threadID, v)
}

func (s *desktop) refreshBrowserLibrary(threadID string, v *browserView) {
	page := v.library.page
	if page == "" || page == "tabs" || v.library.loading || !s.connected || s.ctx == nil {
		return
	}
	v.library.loading = true
	v.library.request++
	request := v.library.request
	s.bumpBrowserView(threadID, v)
	go func() {
		var history []browser.HistoryEntry
		var bookmarks []browser.Bookmark
		var downloads []browser.DownloadFile
		var err error
		switch page {
		case "history":
			err = s.client.Call(s.ctx, "browser.history", "", app.BrowserHistoryParams{Limit: 500}, &history)
		case "bookmarks":
			err = s.client.Call(s.ctx, "browser.bookmarks", "", struct{}{}, &bookmarks)
		case "downloads":
			err = s.client.Call(s.ctx, "browser.downloads", "", app.BrowserTabsParams{ThreadID: threadID}, &downloads)
		}
		s.postBrowser(v, func() {
			if v.library.request != request {
				return
			}
			v.library.loading = false
			if v.library.page != page {
				s.bumpBrowserView(threadID, v)
				s.refreshBrowserLibrary(threadID, v)
				return
			}
			if err != nil {
				v.library.failed = true
				s.bumpBrowserView(threadID, v)
				return
			}
			v.library.failed = false
			switch page {
			case "history":
				v.library.history = history
			case "bookmarks":
				v.library.bookmarks = bookmarks
			case "downloads":
				v.library.downloads = downloads
			}
			s.bumpBrowserView(threadID, v)
		})
	}()
}

func (s *desktop) mutateBrowserLibrary(threadID string, v *browserView, method string, args any) {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		err := s.client.Call(s.ctx, method, "", args, nil)
		s.postBrowser(v, func() {
			if err != nil {
				v.issue = err.Error()
				s.bumpBrowserView(threadID, v)
				return
			}
			v.library.loading = false
			s.refreshBrowserLibrary(threadID, v)
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) saveBrowserBookmark(threadID string, v *browserView, tab browser.TabRecord) {
	s.mutateBrowserLibrary(threadID, v, "browser.set_bookmark", app.BrowserBookmarkParams{
		Bookmark: browser.Bookmark{URL: tab.Snapshot.URL, Title: s.browserTabTitle(tab)}, Saved: true,
	})
	s.openBrowserLibrary(threadID, v, "bookmarks")
}

func (s *desktop) reopenBrowserTab(threadID string, v *browserView) {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		var tab browser.TabRecord
		err := s.client.Call(s.ctx, "browser.reopen_tab", "", app.BrowserTabsParams{ThreadID: threadID}, &tab)
		s.postBrowser(v, func() {
			if err != nil {
				v.issue = err.Error()
				s.bumpBrowserView(threadID, v)
				return
			}
			v.setLibraryPage("")
			v.activeTabID, v.revealTabID = tab.Snapshot.TabID, tab.Snapshot.TabID
			v.tabRevision++
			s.bumpBrowserView(threadID, v)
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func browserLibraryMeta(page string) (title, empty string, icon *ui.SVG) {
	switch page {
	case "bookmarks":
		return "Bookmarks", "No bookmarks yet", kubai.Star()
	case "history":
		return "History", "No browsing history", kubai.History()
	case "downloads":
		return "Downloads", "No downloads yet", kubai.Download()
	default:
		return "Search tabs", "No open tabs", kubai.Globe()
	}
}

func (s *desktop) browserLibrary(_ palette, t domain.Thread, v *browserView, private bool) {
	lib := &v.library
	rx := v.rxInit()

	ui.Shortcut(0, ui.KeyEscape, func() {
		if v.library.page != "" {
			v.setLibraryPage("")
			s.bumpBrowserView(t.ID, v)
		}
	})

	qInit := false
	ui.Watch(rx.libraryQuery.Get, func(q, _ string) {
		if !qInit {
			qInit = true
			lib.query = q
			return
		}
		if lib.query != q {
			lib.query = q
			s.bumpBrowserView(t.ID, v)
		}
	})

	totalForPage := func() int {
		_ = s.browserStateRev(t.ID, v)
		switch lib.page {
		case "bookmarks":
			return len(lib.bookmarks)
		case "history":
			return len(lib.history)
		case "downloads":
			return len(lib.downloads)
		case "tabs":
			return len(v.tabs)
		default:
			return 0
		}
	}

	isPrivate := func() bool {
		if tab, ok := s.activeBrowserTab(v); ok {
			return tab.Snapshot.Context.Kind == "private"
		}
		return private
	}

	ui.Column().Key("browser-library").Style(
		style.Width(style.Fill),
		style.Height(style.Fill),
		style.MinHeight(0),
		style.Align(style.Center),
		style.Padding(0, 16),
		style.Dynamic(func() style.Attr {
			return searchBarRevealTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
		}),
	).Children(func() {
		ui.Column().Key("browser-library-inner").Style(
			style.Width(style.Fill),
			style.Height(style.Fill),
			style.MaxWidth(720),
			style.MinHeight(0),
			style.Gap(10),
			style.Padding(12, 0, 8),
		).Children(func() {
			ui.Row().Key("browser-library-header").Style(
				style.Width(style.Fill),
				style.Height(32),
				style.Gap(8),
				style.Align(style.Center),
			).Children(func() {
				s.browserIconButton("browser-library-back", s.trSig("Back to page"), kubai.ArrowLeft(), nil, nil, func() {
					v.setLibraryPage("")
					s.bumpBrowserView(t.ID, v)
				})
				ui.DynamicOn(func() string {
					_ = s.browserStateRev(t.ID, v)
					return lib.page
				}, func(page string) {
					title, _, icon := browserLibraryMeta(page)
					ui.Icon(icon).Style(
						style.FontSize(15),
						style.TextColor(func() style.Color { return s.pal().IconMuted }),
						style.NoShrink(true),
					)
					ui.Text(s.trSig(title)).Style(
						style.FontSize(14),
						style.FontWeight(650),
						style.TextColor(func() style.Color { return s.pal().Text }),
						style.Grow(1),
						style.MinWidth(0),
						style.SingleLine(true),
					)
				})
			})

			ui.Show(func() bool {
				return totalForPage() > 0 || strings.TrimSpace(rx.libraryQuery.Get()) != ""
			}, func() {
				s.browserSearchField("browser-library-search", rx.libraryQuery, s.trSig("Search…"), nil, nil).Style(style.Width(style.Fill))
			})

			ui.Dynamic(func() {
				_ = s.browserStateRev(t.ID, v)
				p := s.pal()
				reduceMotion := s.reduceMotion()
				instant := s.themeWaveActive()
				query := strings.ToLower(strings.TrimSpace(rx.libraryQuery.Get()))
				matches := func(title, url string) bool {
					return strings.Contains(strings.ToLower(title+" "+url), query)
				}
				open := func(url string) {
					v.setLibraryPage("")
					s.bumpBrowserView(t.ID, v)
					s.openBrowserTab(t.ID, v, url, isPrivate())
				}
				type pageRow struct {
					key, title, url, time string
					open, remove          func()
				}
				var rows []pageRow
				var downloads []browser.DownloadFile
				_, empty, icon := browserLibraryMeta(lib.page)
				total := 0
				switch lib.page {
				case "bookmarks":
					total = len(lib.bookmarks)
					for _, mark := range lib.bookmarks {
						m := mark
						if matches(m.Title, m.URL) {
							rows = append(rows, pageRow{
								key: m.URL, title: m.Title, url: m.URL,
								open: func() { open(m.URL) },
								remove: func() {
									s.mutateBrowserLibrary(t.ID, v, "browser.set_bookmark", app.BrowserBookmarkParams{Bookmark: m})
								},
							})
						}
					}
				case "history":
					total = len(lib.history)
					for _, visit := range lib.history {
						vis := visit
						if matches(vis.Title, vis.URL) {
							rows = append(rows, pageRow{
								key: vis.URL, title: vis.Title, url: vis.URL,
								time: vis.VisitedAt.Local().Format(time.DateOnly + " 15:04"),
								open: func() { open(vis.URL) },
								remove: func() {
									s.mutateBrowserLibrary(t.ID, v, "browser.remove_history", browser.Bookmark{URL: vis.URL})
								},
							})
						}
					}
				case "downloads":
					total = len(lib.downloads)
					for _, file := range lib.downloads {
						if matches(file.Name, file.SourceURL) {
							downloads = append(downloads, file)
						}
					}
				case "tabs":
					total = len(v.tabs)
					for _, tab := range v.tabs {
						tb := tab
						url, name := tb.Snapshot.URL, s.browserTabTitle(tb)
						if matches(name, url) {
							rows = append(rows, pageRow{
								key: fmt.Sprint(tb.Snapshot.TabID), title: name, url: url,
								open: func() {
									v.setLibraryPage("")
									s.bumpBrowserView(t.ID, v)
									s.selectBrowserTab(t.ID, v, tb.Snapshot.TabID)
								},
							})
						}
					}
				}

				rowTr := searchResultRowTransition(p, reduceMotion, instant)
				emptyTr := searchEmptyStateTransition(p, reduceMotion, instant)
				emitSearchFilterSnapshot("browser-library", searchFilterSnapshot{
					Query:         query,
					ResultCount:   len(rows) + len(downloads),
					RowTransition: rowTr,
					ReduceMotion:  reduceMotion,
				})

				if len(rows)+len(downloads) == 0 {
					ui.Column().Key("browser-library-empty-wrap").Style(
						style.Grow(1),
						style.Width(style.Fill),
						style.MinHeight(0),
						emptyTr,
					).Children(func() {
						switch {
						case total == 0 && lib.loading:
							s.browserLibraryLoading("browser-library-loading", s.trSig("Loading…"), 4)
						case total == 0 && lib.failed:
							browserLibraryEmptyState(s.pal, "browser-library-error", kubai.TriangleAlert(), s.trSig("Unable to load this list."), s.trSig("Retry"), func() {
								s.refreshBrowserLibrary(t.ID, v)
							})
						case query != "":
							browserLibraryEmptyState(s.pal, "browser-library-filter-empty", kubai.Search(), s.trSig("No matching results"), s.trSig("Clear search"), func() {
								v.setLibraryQuery("")
								s.bumpBrowserView(t.ID, v)
							})
						default:
							browserLibraryEmptyState(s.pal, "browser-library-empty", icon, s.trSig(empty), "", nil)
						}
					})
					return
				}

				ui.ScrollView().Key("browser-library-list-"+lib.page).Style(
					style.Grow(1),
					style.Width(style.Fill),
					style.MinHeight(0),
					style.Padding(0, scrollbarGutter, 0, 0),
				).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
						for _, row := range rows {
							s.browserLibraryRow(row.key, row.title, row.url, row.time, rowTr, row.open, row.remove)
						}
						for _, file := range downloads {
							dlKey := fmt.Sprintf("lib-dl-%d-%s-%s", file.TabID, file.ID, file.Path)
							ui.Box().Key(dlKey).Style(style.Width(style.Fill), rowTr).Children(func() {
								s.browserDownloadRow(v, file)
							})
						}
					})
				})
			})
		})
	})
}

func (s *desktop) browserLibraryLoading(key string, label func() string, rows int) {
	ui.Column().Key(key).Style(
		style.Grow(1),
		style.Width(style.Fill),
		style.Padding(12, 0),
		style.Gap(8),
	).Children(func() {
		ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Padding(0, 4)).Children(func() {
			paintBreathingIcon(key+"-icon", kubai.LoaderCircle(), 16, 14, func() style.Color { return s.pal().IconMuted }, s.reduceMotion)
			ui.Text(label).Style(
				style.FontSize(12),
				style.TextColor(func() style.Color { return s.pal().TextMuted }),
			)
		})
		for i := range rows {
			ui.Box().Key(fmt.Sprintf("%s-skel-%d", key, i)).Style(
				style.Width(style.Fill),
				style.Height(46),
				style.Radius(9),
				style.Background(func() style.Color { return settingsGlassTrackBg(s.pal()) }),
			)
		}
	})
}

func browserLibraryEmptyState[S1 ui.StringValue, S2 ui.StringValue](pal func() palette, key string, icon *ui.SVG, title S1, actionLabel S2, onAction func()) {
	ui.Column().Key(key).Style(
		style.Grow(1),
		style.Width(style.Fill),
		style.Align(style.Center),
		style.Justify(style.Center),
	).Children(func() {
		nebulaEmptyState(pal, icon, title, "", actionLabel, onAction)
	})
}

func (s *desktop) browserLibraryRow(key, title, url, when string, rowTr style.Attr, open, remove func()) {
	if title == "" {
		title = url
	}
	ui.Row().Key(key).Style(
		style.Width(style.Fill),
		style.MinWidth(0),
		style.Gap(4),
		style.Align(style.Center),
		rowTr,
	).Children(func() {
		row := ui.ButtonBase().Key("open").Label(title).Style(
			style.Grow(1),
			style.MinWidth(0),
			style.Height(48),
			style.Padding(0, 9),
			style.Gap(9),
			style.Radius(9),
			style.Align(style.Center),
			style.Cursor(style.CursorPointer),
		)
		styleGlassOptionRow(row, s.pal, nil)
		row.Children(func() {
			ui.Box().Style(
				style.Width(28),
				style.Height(28),
				style.Radius(8),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
				style.Background(func() style.Color { return settingsGlassTrackBg(s.pal()) }),
			).Children(func() {
				ui.Icon(kubai.Globe()).Style(
					style.FontSize(13),
					style.TextColor(func() style.Color { return s.pal().IconMuted }),
				)
			})
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
				ui.Text(title).Style(
					style.FontSize(12.5),
					style.FontWeight(560),
					style.TextColor(func() style.Color { return s.pal().Text }),
					style.SingleLine(true),
					style.Ellipsis("…"),
				)
				if url != "" && url != "about:blank" {
					ui.Text(url).Style(
						style.FontSize(11),
						style.TextColor(func() style.Color { return s.pal().TextMuted }),
						style.SingleLine(true),
						style.Ellipsis("…"),
					)
				}
			})
			if when != "" {
				ui.Text(when).Style(
					style.FontSize(10.5),
					style.FontFeatures("tnum"),
					style.TextColor(func() style.Color { return s.pal().TextMuted }),
					style.SingleLine(true),
					style.Shrink(2),
				)
			}
		}).OnClick(open)
		if remove != nil {
			s.browserIconButton("remove", s.trSig("Remove"), kubai.X(), nil, nil, remove)
		}
	})
}
