package ui

import (
	"fmt"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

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
	v.menuOpen, v.findOpen, v.site.open = false, false, false
	v.library.page, v.library.query = page, ""
	v.library.failed = false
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
				s.refreshBrowserLibrary(threadID, v)
				return
			}
			if err != nil {
				v.library.failed = true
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
				return
			}
			v.library.page = ""
			v.activeTabID, v.revealTabID = tab.Snapshot.TabID, tab.Snapshot.TabID
			v.tabRevision++
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) browserLibrary(c *ui.Context, p palette, t domain.Thread, v *browserView, private bool) {
	lib := &v.library
	title, empty, icon := "Search tabs", "No open tabs", kubai.Globe()
	query := strings.ToLower(strings.TrimSpace(lib.query))
	matches := func(title, url string) bool {
		return strings.Contains(strings.ToLower(title+" "+url), query)
	}
	open := func(url string) {
		lib.page = ""
		s.openBrowserTab(t.ID, v, url, private)
	}
	type pageRow struct {
		key, title, url, time string
		open, remove          func()
	}
	var rows []pageRow
	var downloads []browser.DownloadFile
	total := 0
	switch lib.page {
	case "bookmarks":
		title, empty, icon = "Bookmarks", "No bookmarks yet", kubai.Star()
		total = len(lib.bookmarks)
		for _, mark := range lib.bookmarks {
			if matches(mark.Title, mark.URL) {
				rows = append(rows, pageRow{
					key: mark.URL, title: mark.Title, url: mark.URL,
					open: func() { open(mark.URL) },
					remove: func() {
						s.mutateBrowserLibrary(t.ID, v, "browser.set_bookmark", app.BrowserBookmarkParams{Bookmark: mark})
					},
				})
			}
		}
	case "history":
		title, empty, icon = "History", "No browsing history", kubai.History()
		total = len(lib.history)
		for _, visit := range lib.history {
			if matches(visit.Title, visit.URL) {
				rows = append(rows, pageRow{
					key: visit.URL, title: visit.Title, url: visit.URL,
					time: visit.VisitedAt.Local().Format(time.DateOnly + " 15:04"),
					open: func() { open(visit.URL) },
					remove: func() {
						s.mutateBrowserLibrary(t.ID, v, "browser.remove_history", browser.Bookmark{URL: visit.URL})
					},
				})
			}
		}
	case "downloads":
		title, empty, icon = "Downloads", "No downloads yet", kubai.Download()
		total = len(lib.downloads)
		for _, file := range lib.downloads {
			if matches(file.Name, file.SourceURL) {
				downloads = append(downloads, file)
			}
		}
	case "tabs":
		total = len(v.tabs)
		for _, tab := range v.tabs {
			url, name := tab.Snapshot.URL, s.browserTabTitle(tab)
			if matches(name, url) {
				rows = append(rows, pageRow{
					key: fmt.Sprint(tab.Snapshot.TabID), title: name, url: url,
					open: func() {
						lib.page = ""
						s.selectBrowserTab(t.ID, v, tab.Snapshot.TabID)
					},
				})
			}
		}
	}

	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	rowTr := searchResultRowTransition(p, reduceMotion, instant)
	emptyTr := searchEmptyStateTransition(p, reduceMotion, instant)
	panelTr := searchBarRevealTransition(p, reduceMotion, instant)
	emitSearchFilterSnapshot("browser-library", searchFilterSnapshot{
		Query:         query,
		ResultCount:   len(rows) + len(downloads),
		RowTransition: rowTr,
		ReduceMotion:  reduceMotion,
	})

	ui.Column(c.Key("browser-library")).Fill().MinHeight(0).AlignItems(ui.Center).
		Padding(0, 16).Transition(panelTr).Children(func() {
		ui.Column(c.Key("browser-library-inner")).Fill().MaxWidth(720).MinHeight(0).
			Gap(10).Padding(12, 0, 8).Children(func() {
			ui.Row(c.Key("browser-library-header")).FillWidth().Height(32).Gap(8).AlignItems(ui.Center).Children(func() {
				s.browserIconButton(c, p, "browser-library-back", s.tr("Back to page"), kubai.ArrowLeft(), false, false,
					func() { lib.page = "" })
				ui.Icon(c, icon).FontSize(15).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, s.tr(title)).FontSize(14).FontWeight(650).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
			})
			if total > 0 || query != "" {
				s.browserSearchField(c, p, "browser-library-search", &lib.query, s.tr("Search…"), nil, nil).FillWidth()
			}
			if len(rows)+len(downloads) == 0 {
				ui.Column(c.Key("browser-library-empty-wrap")).Grow(1).FillWidth().MinHeight(0).Transition(emptyTr).Children(func() {
					switch {
					case total == 0 && lib.loading:
						s.wsLoadingView(c, p, "browser-library-loading", s.tr("Loading…"), 4)
					case total == 0 && lib.failed:
						s.wsEmptyState(c, p, "browser-library-error", kubai.TriangleAlert(), s.tr("Unable to load this list."), "", s.tr("Retry"),
							func() { s.refreshBrowserLibrary(t.ID, v) })
					case query != "":
						s.wsEmptyState(c, p, "browser-library-filter-empty", kubai.Search(), s.tr("No matching results"), "", s.tr("Clear search"),
							func() { lib.query = "" })
					default:
						s.wsEmptyState(c, p, "browser-library-empty", icon, s.tr(empty), "", "", nil)
					}
				})
				return
			}
			ui.Scroll(c.Key("browser-library-list-" + lib.page)).Grow(1).FillWidth().MinHeight(0).
				Padding(0, scrollbarGutter, 0, 0).ScrollbarInsets(4, 0, 4, 0).
				Children(func() {
					ui.Column(c).FillWidth().Gap(4).Children(func() {
						for _, row := range rows {
							s.browserLibraryRow(c, p, row.key, row.title, row.url, row.time, rowTr, row.open, row.remove)
						}
						for _, file := range downloads {
							dlKey := fmt.Sprintf("lib-dl-%d-%s-%s", file.TabID, file.ID, file.Path)
							ui.Box(c.Key(dlKey)).FillWidth().Transition(rowTr).Children(func() {
								s.browserDownloadRow(c, p, v, file)
							})
						}
					})
				})
		})
	})
}

func (s *desktop) browserLibraryRow(c *ui.Context, p palette, key, title, url, when string, rowTr ui.ElementTransition, open, remove func()) {
	if title == "" {
		title = url
	}
	ui.Row(c.Key(key)).FillWidth().MinWidth(0).Gap(4).AlignItems(ui.Center).Transition(rowTr).Children(func() {
		row := ui.ButtonBase(c.Key("open")).Label(title).Grow(1).MinWidth(0).Height(48).
			Padding(0, 9).Gap(9).Radius(9).AlignItems(ui.Center).Cursor(ui.CursorPointer)
		styleGlassOptionRow(row, p, false, row.Hovered() || row.Focused())
		row.Children(func() {
			ui.Box(c).Size(28, 28).Radius(8).Center().Shrink(0).
				Background(settingsGlassTrackBg(p)).Children(func() {
				ui.Icon(c, kubai.Globe()).FontSize(13).TextColor(p.IconMuted)
			})
			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Text(c, title).FontSize(12.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…")
				if url != "" && url != "about:blank" {
					ui.Text(c, url).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
				}
			})
			if when != "" {
				ui.Text(c, when).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(2)
			}
		}).OnClick(open)
		if remove != nil {
			label := s.tr("Remove")
			s.browserIconButton(c, p, "remove", label, kubai.X(), false, false, remove)
		}
	})
}
