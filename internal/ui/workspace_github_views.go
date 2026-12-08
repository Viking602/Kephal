package ui

import (
	"fmt"
	"path"
	"strings"
	"time"

	mmd "github.com/egoist/mygo/kephalimage/markdown"
	"github.com/egoist/mygo/style"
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

func (s *desktop) ghGlassBypass() bool { return s.stageAnimActive() }

// Keep RPC drafts in sync with retained inputs, including resets from RPC callbacks.
func panelDraft(revision *ui.Signal[uint64], draft *string, bump func()) (*ui.Signal[string], func()) {
	value := ui.NewSignal(*draft)
	ui.Watch(func() string {
		_ = revision.Get()
		return *draft
	}, func(text, _ string) {
		value.Set(text)
	})
	return value, func() {
		*draft = value.Peek()
		bump()
	}
}

func (s *desktop) ghGhostIconBtn(key string, tip func() string, icon *ui.SVG, active, busy func() bool) ui.Element {
	btn := ui.ButtonBase().Key(key).Label(tip).Disabled(busy).Style(style.Width(26), style.Height(26), style.Radius(radiusControl),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer))
	s.styleGitHubIconButton(btn, icon, active, busy)
	overlay.Tooltip(btn, tip, overlay.TooltipProps{})
	return btn
}

func (s *desktop) styleGitHubIconButton(btn ui.Element, icon *ui.SVG, active, busy func() bool) {
	hover := workspaceHover(btn)
	visible := func() bool { return active() || hover.Get() && !busy() }
	btn.Style(style.Width(26), style.Height(26), style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Center),
		style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
			border := style.Transparent
			if visible() {
				border = floatingDockGlassBorder(p)
			}
			return style.Of(p.TransitionAttr, style.BorderColor(border))
		})).MaterialFunc(func() ui.Material {
		if !visible() {
			return nil
		}
		p, selected := s.pal(), active()
		return liquidPillMaterial(p, floatingDockGlassTint(p, selected), p.SurfaceRaised, true, s.ghGlassBypass())
	})
	fg := s.palColor(func(p palette) style.Color {
		if active() {
			return p.Accent
		}
		if hover.Get() && !busy() {
			return p.Text
		}
		return p.IconMuted
	})
	btn.Children(func() {
		ui.Show(busy, func() {
			paintSpinningIcon("", icon, 13, 13, fg, 850*time.Millisecond, s.reduceMotion)
		}, func() { ui.Icon(icon).Style(style.FontSize(13), style.TextColor(fg)) })
	})
}

func (s *desktop) ghLiquidPillBtn(key string, label func() string, icon func() *ui.SVG, active func() bool, accent, danger bool) ui.Element {
	btn := ui.ButtonBase().Key(key).Label(label).Style(style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(radiusControl),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1))
	hover := workspaceHover(btn)
	colors := func(p palette) (tint, border, text, glyph style.Color) {
		switch {
		case danger:
			return p.Danger.Alpha(0.14), p.Danger.Alpha(0.32), p.Danger, p.Danger
		case active() || accent:
			return p.Accent.Alpha(0.14), p.Accent.Alpha(0.35), p.Accent, p.Accent
		case hover.Get():
			return floatingDockGlassTint(p, false), floatingDockGlassBorder(p), p.Text, p.Text
		default:
			return floatingDockGlassTint(p, false), floatingDockGlassBorder(p).Alpha(0.7), p.TextMuted, p.IconMuted
		}
	}
	btn.Style(s.palStyle(func(p palette) style.Attr {
		_, border, _, _ := colors(p)
		return style.Of(style.BorderColor(border), p.TransitionAttr)
	})).MaterialFunc(func() ui.Material {
		p := s.pal()
		tint, _, _, _ := colors(p)
		fallback := p.Surface
		if active() || accent || danger || hover.Get() {
			fallback = p.SurfaceRaised
		}
		return liquidPillMaterial(p, tint, fallback, true, s.ghGlassBypass())
	})
	btn.Children(func() {
		ui.Icon(icon).Style(style.FontSize(12), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
			_, _, _, fg := colors(p)
			return fg
		})))
		ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(530), style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color {
			_, _, fg, _ := colors(p)
			return fg
		})))
	})
	return btn
}

func (s *desktop) ghPillAction(key string, label func() string, icon *ui.SVG, accent, danger bool, click func()) {
	s.ghLiquidPillBtn(key, label, func() *ui.SVG { return icon }, func() bool { return false }, accent, danger).OnClick(click)
}

func (s *desktop) ghComposerSubmitBtn(key string, label func() string, enabled, loading func() bool, onClick func()) {
	ready := func() bool { return enabled() && !loading() }
	btn := ui.ButtonBase().Key(key).Label(label).Disabled(func() bool { return !ready() }).
		Style(style.Height(28), style.Padding(0, 12), style.Gap(5), style.Radius(radiusControl), style.Align(style.Center), style.NoShrink(true),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(p.TransitionAttr, style.Cursor(style.CursorPointer),
					style.Disabled(style.Cursor(style.CursorNotAllowed), style.Background(p.Surface.Alpha(0.55)), style.BorderWidth(1), style.BorderColor(p.BorderSubtle.Alpha(0.75))))
			}))
	hover := workspaceHover(btn)
	ui.Effect(func() {
		_ = ready()
		_ = hover.Get()
		_ = s.pal()
		btn.Repaint()
	})
	btn.Draw(func(pt *ui.Painter, bounds ui.Rect) {
		if ui.Untrack(ready) {
			drawAtelierPrimaryCTA(pt, bounds, s.palPeek(), radiusControl, hover.Peek())
		}
	})
	btn.Children(func() {
		fg := s.palColor(func(p palette) style.Color {
			if !ready() {
				return p.TextSubtle.Alpha(0.75)
			}
			if p.Dark {
				return p.Text
			}
			return style.Hex("#FFFFFF")
		})
		ui.Show(loading, func() {
			paintSpinningIcon(key+"-spin", kubai.LoaderCircle(), 12, 12, fg, 850*time.Millisecond, s.reduceMotion)
		}, func() {
			ui.Icon(kubai.SendHorizontal()).Style(style.FontSize(12), style.TextColor(fg), style.NoShrink(true))
		})
		ui.Text(label).Style(style.FontSize(12), style.FontWeight(590), style.TextColor(fg), style.SingleLine(true))
	}).OnClick(onClick)
}

type (
	wsPRNumMatch struct {
		threadID string
		num      int
	}
	wsPRTitleMatch struct {
		threadID string
		num      int
	}
	wsIssueNumMatch struct {
		threadID string
		num      int
	}
	wsIssueTitleMatch struct {
		threadID string
		num      int
	}
)

func ghValue[T comparable](pv *panelView, read func(*ghPanelState) T) func() T {
	return ui.NewMemo(func() T {
		_ = pv.rxInit().ghRev.Get()
		return read(&pv.gh)
	}).Get
}

func (s *desktop) prPanel(_ palette, t domain.Thread, pv *panelView) {
	s.githubPane(t, pv, "pr", ghValue(pv, func(g *ghPanelState) int { return g.prSelected }),
		func() {
			if !pv.gh.prLoaded && !pv.gh.prLoading && s.ctx != nil {
				s.loadGitHubPRs(t.ID, false)
			}
		},
		func(nav *paneNavController, scroll *ui.ScrollState) { s.prListView(t, pv, nav, scroll) },
		func(nav *paneNavController, num int) { s.prDetailView(t, pv, nav, num) })
}

func (s *desktop) issuePanel(_ palette, t domain.Thread, pv *panelView) {
	s.githubPane(t, pv, "issue", ghValue(pv, func(g *ghPanelState) int { return g.issueSelected }),
		func() {
			if !pv.gh.issueLoaded && !pv.gh.issueLoading && s.ctx != nil {
				s.loadGitHubIssues(t.ID, false)
			}
		},
		func(nav *paneNavController, scroll *ui.ScrollState) { s.issueListView(t, pv, nav, scroll) },
		func(nav *paneNavController, num int) { s.issueDetailView(t, pv, nav, num) })
}

func (s *desktop) githubPane(t domain.Thread, pv *panelView, key string, selected func() int, load func(),
	list func(*paneNavController, *ui.ScrollState), detail func(*paneNavController, int),
) {
	ui.Watch(s.rxInit().connected.Get, func(_, _ bool) {
		if pv.gh.prFilter == "" || pv.gh.issueFilter == "" || pv.gh.prReviewMode == "" || pv.gh.prMergeMethod == "" {
			pv.gh.ensureDefaults()
			pv.bumpGH()
		}
		load()
	})
	host := ui.Column().Key(key+"-view-host-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip))
	nav := s.evalPaneNavTransition(host, "ws-"+key+"-nav-"+t.ID, func() string {
		if number := selected(); number > 0 {
			return fmt.Sprintf("%s-detail-%d", key, number)
		}
		return key + "-list"
	}, func() int {
		if selected() > 0 {
			return 1
		}
		return 0
	}, s.reduceMotion)
	scroll := ui.NewScrollState()
	host.Children(func() {
		stage := ui.Column().Key(key+"-view-stage-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip))
		workspaceNavStage(stage, nav)
		stage.Children(func() {
			ui.DynamicOn(selected, func(number int) {
				if number > 0 {
					detail(nav, number)
				} else {
					list(nav, scroll)
				}
			})
		})
	})
}

type githubFilter struct{ id, label string }

func (s *desktop) githubFilters(key, threadID string, filters []githubFilter, active func() string, onChange func(string)) {
	track := ui.Row().Key(key+"-track-"+threadID).Style(style.Padding(2), style.Gap(2), style.Radius(radiusPill), style.BorderWidth(1), style.NoShrink(true),
		s.palStyle(func(p palette) style.Attr {
			bg, border := glassChoiceTrackColors(p)
			return style.Of(style.Background(bg), style.BorderColor(border))
		}))
	glide := ui.NewSignal(false)
	items := make([]elasticPillItem, 0, len(filters))
	paint := func(pt *ui.Painter, r ui.Rect, alpha float32) {
		p := s.palPeek()
		paintLiquidElasticPill(pt, p, r, r.H/2, floatingDockGlassBorder(p), style.Transparent, 0, s.rxInit().stageAnimActive.Peek(), alpha)
	}
	track.Children(func() {
		for _, filter := range filters {
			label := s.trSig(filter.label)
			selected := func() bool { return active() == filter.id }
			btn := ui.ButtonBase().Key(key+"-"+filter.id).Label(label).AccessSelected(selected).
				Style(style.Height(22), style.Padding(0, 8), style.Radius(radiusPill), style.Align(style.Center), style.Justify(style.Center),
					style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
						return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))))
					}))
			items = append(items, elasticPillItem{Key: filter.id, El: btn})
			paintElasticPillFallbackReactive(btn, selected, glide.Get, 0, paint)
			btn.Children(func() {
				ui.Text(label).Style(style.FontSize(11), style.FontWeight(490), style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color {
					if selected() {
						return p.Text
					}
					return p.TextMuted
				})))
			}).OnClick(func() {
				if !ui.Untrack(selected) {
					onChange(filter.id)
				}
			})
		}
	})
	attachElasticPillReactive(track, key+"-"+threadID, active, items, func() elasticPillOpts {
		return elasticPillOpts{Axis: elasticPillHorizontal, MaxCrossSqueeze: 0.15, ReduceMotion: s.reduceMotion(), Instant: s.themeWaveActive()}
	}, glide, paint)
}

func (s *desktop) githubListToolbar(key string, t domain.Thread, pv *panelView, filters []githubFilter, active func() string,
	filter func(string), search *ui.Signal[string], onSearch func(), searchLabel string, loading func() bool, refresh func(), create func(),
) {
	ui.Column().Style(style.Padding(10, 14, 9, 14), style.Gap(8), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.45) }))).Children(func() {
		ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
			s.githubFilters(key+"-filter", t.ID, filters, active, filter)
			ui.Spacer()
			if create != nil {
				s.ghLiquidPillBtn("pr-toggle-create", s.trSig("Create PR"), kubai.Plus,
					ghValue(pv, func(g *ghPanelState) bool { return g.prCreating }), false, false).OnClick(create)
			}
			s.ghGhostIconBtn(key+"-refresh", s.trSig("Refresh"), kubai.RefreshCw(), func() bool { return false }, loading).OnClick(refresh)
		})
		ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
				glassFieldInput(s.pal, search, field.InputProps{Placeholder: ui.Untrack(s.trSig(searchLabel)), Prefix: kubai.Search(),
					Variant: field.InputOutlined, Size: ltheme.Small}).OnChange(onSearch).Label(s.trSig(searchLabel))
			})
			repo := ghValue(pv, func(g *ghPanelState) string { return firstNonEmptyUI(g.repoSlug, "owner/repo") })
			s.ghLiquidPillBtn(key+"-edit-repo", repo, kubai.FolderGit2,
				ghValue(pv, func(g *ghPanelState) bool { return g.repoEdit }), false, false).Label(s.trSig("Change repository")).
				Style(style.MaxWidth(170), style.Overflow(style.Clip)).OnClick(func() {
				pv.gh.repoEdit = !pv.gh.repoEdit
				if pv.gh.repoEdit {
					pv.gh.repoDraft = pv.gh.repoSlug
				}
				pv.bumpGH()
			})
		})
		s.animatedDisclosure(key+"-repo-editor", ghValue(pv, func(g *ghPanelState) bool { return g.repoEdit }), s.reduceMotion, func() {
			s.renderGitHubRepoEditor(pv, refresh)
		})
	})
}

func (s *desktop) renderGitHubRepoEditor(pv *panelView, refresh func()) {
	value, onChange := panelDraft(pv.rxInit().ghRev, &pv.gh.repoDraft, pv.bumpGH)
	ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
			glassFieldInput(s.pal, value, field.InputProps{Placeholder: "owner/repo", Prefix: kubai.FolderGit2(),
				Variant: field.InputOutlined, Size: ltheme.Small}).OnChange(onChange).Label("owner/repo").
				Style(style.Font(func() string { return s.pal().CodeFont }))
		})
		lobeBtn(s.pal, "gh-repo-apply", s.trSig("Connect repo"), btnOpts{Variant: action.Primary, Size: ltheme.Small,
			DisabledFn: func() bool { return strings.TrimSpace(value.Get()) == "" }}).OnClick(func() {
			pv.gh.repoSlug, pv.gh.repoEdit = strings.TrimSpace(value.Peek()), false
			pv.bumpGH()
			refresh()
		})
	})
}

func (s *desktop) githubGlassCard(card ui.Element, selected func() bool, alpha float32) {
	card.Style(s.palStyle(func(p palette) style.Attr {
		return style.Of(style.BorderWidth(1), style.BorderColor(floatingDockGlassBorder(p)),
			style.Shadow(style.BoxShadow{Y: 6, Blur: 20, Color: floatingDockGlassShadow(p)}))
	})).MaterialFunc(func() ui.Material {
		p := s.pal()
		tint := floatingDockGlassTint(p, selected())
		return liquidDockMaterial(p, tint, frostedOpaqueFallback(tint), alpha, s.ghGlassBypass())
	})
}

func (s *desktop) renderCreatePRForm(t domain.Thread, pv *panelView) {
	rev := pv.rxInit().ghRev
	title, onTitle := panelDraft(rev, &pv.gh.prCreateTitle, pv.bumpGH)
	base, onBase := panelDraft(rev, &pv.gh.prCreateBase, pv.bumpGH)
	body, onBody := panelDraft(rev, &pv.gh.prCreateBody, pv.bumpGH)
	loading := ghValue(pv, func(g *ghPanelState) bool { return g.prCreateSending })
	draft := ghValue(pv, func(g *ghPanelState) bool { return g.prCreateDraft })
	card := ui.Column().Key("pr-create-form").Style(style.Margin(10, 14, 4, 14), style.Padding(12, 14), style.Gap(8), style.Radius(13), style.NoShrink(true))
	s.githubGlassCard(card, func() bool { return true }, 0.5)
	card.Children(func() {
		ui.Row().Style(style.Align(style.Center), style.Gap(6)).Children(func() {
			ui.Icon(kubai.GitPullRequest()).Style(style.FontSize(13.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })))
			ui.Text(s.trSig("New Pull Request")).Style(style.FontSize(12.5), style.FontWeight(620), style.Grow(1),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
			branch := ghValue(pv, func(g *ghPanelState) string { return g.branch })
			ui.Show(func() bool { return branch() != "" }, func() {
				ui.Text(branch).Style(style.Padding(1, 7), style.Radius(radiusPill), style.FontSize(10.5), style.SingleLine(true),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Font(p.CodeFont), style.TextColor(p.Accent), style.Background(p.AccentSurface.Alpha(0.85)))
					}))
			})
		})
		glassFieldInput(s.pal, title, field.InputProps{Placeholder: s.tr("PR title"), Variant: field.InputOutlined, Size: ltheme.Small}).
			OnChange(onTitle).Label(s.trSig("PR title"))
		glassFieldInput(s.pal, base, field.InputProps{Placeholder: s.tr("Base branch (optional)"), Variant: field.InputOutlined, Size: ltheme.Small}).
			OnChange(onBase).Label(s.trSig("Base branch (optional)")).Style(style.Font(func() string { return s.pal().CodeFont }))
		glassFieldTextArea(s.pal, body, field.TextAreaProps{Placeholder: s.tr("Describe this pull request in Markdown…"), MinRows: 3}).OnChange(onBody)
		ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
			s.ghLiquidPillBtn("pr-create-draft", s.trSig("Create as draft"), func() *ui.SVG {
				if draft() {
					return kubai.Check()
				}
				return kubai.CircleSlash()
			}, draft, false, false).OnClick(func() {
				pv.gh.prCreateDraft = !pv.gh.prCreateDraft
				pv.bumpGH()
			})
			ui.Spacer()
			lobeBtn(s.pal, "pr-create-cancel", s.trSig("Cancel"), btnOpts{Variant: action.Text, Size: ltheme.Small}).OnClick(func() {
				pv.gh.prCreating = false
				pv.bumpGH()
			})
			lobeBtn(s.pal, "pr-create-submit", s.trSig("Create PR"), btnOpts{Variant: action.Primary, Size: ltheme.Small,
				DisabledFn: func() bool { return strings.TrimSpace(title.Get()) == "" || loading() }, LoadingFn: loading}).
				OnClick(func() { s.createGitHubPR(t.ID, pv) })
		})
	})
}

type githubListStatus struct {
	loading, hasItems, matching, searched bool
	noRepo, unavailable                   bool
	authErr                               string
}

func (s *desktop) githubListContent(key string, pv *panelView, nav *paneNavController, scroll *ui.ScrollState,
	status func() githubListStatus, noun string, icon *ui.SVG, clear, refresh, rows func(),
) {
	ui.DynamicOn(status, func(st githubListStatus) {
		p := s.palPeek()
		switch {
		case st.loading && !st.hasItems:
			s.wsLoadingView(p, key+"-list-loading", s.tr("Loading "+noun+"…"), 3)
		case st.unavailable || st.authErr != "":
			s.wsEmptyState(p, key+"-gh-missing", icon, s.tr("GitHub CLI required"),
				firstNonEmptyUI(st.authErr, "安装 gh 并运行 gh auth login 即可管理 PR、评审、CI 检查与合并。"), s.tr("Refresh"), refresh)
		case st.noRepo:
			ui.Column().Style(style.Grow(1), style.Width(style.Fill), style.Padding(24, 20), style.Gap(12), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
				s.wsEmptyState(p, key+"-no-repo", kubai.FolderGit2(), s.tr("No GitHub repository detected"), s.tr("Enter owner/repo (e.g. owner/repo)"), "", nil)
				ui.Box().Style(style.Width(style.Fill), style.MaxWidth(320)).Children(func() { s.renderGitHubRepoEditor(pv, refresh) })
			})
		case !st.matching && st.searched:
			s.wsEmptyState(p, key+"-search-empty", kubai.Search(), s.tr("No matching "+noun),
				s.tr("Try another keyword or clear the search filter."), s.tr("Clear search"), clear)
		case !st.matching && !st.loading:
			s.wsEmptyState(p, key+"-list-empty", icon, s.tr("No "+noun+" found"),
				s.tr("No "+noun+" under this filter yet."), s.tr("Refresh"), refresh)
		}
	})
	// Keep the list and its scroll position while a refresh is in flight.
	ui.Show(func() bool {
		st := status()
		return st.hasItems && st.loading
	}, func() { ui.Dynamic(func() { wsShimmerBar(s.pal(), key+"-sync-bar", s.reduceMotion()) }) })
	ui.Show(func() bool {
		st := status()
		return st.matching || st.hasItems && !st.searched
	}, func() {
		wrap := ui.Column().Key(key+"-list-body").Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
		workspaceNavBody(wrap, nav, true)
		wrap.Children(func() {
			ui.ScrollView().Key(key+"-list-scroll").TrackScroll(scroll).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Padding(8, 12, 16, 12)).Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(rows)
			})
		})
	})
}

func (s *desktop) prListView(t domain.Thread, pv *panelView, nav *paneNavController, scroll *ui.ScrollState) {
	g := &pv.gh
	rev := pv.rxInit().ghRev
	refresh := func() { s.loadGitHubPRs(t.ID, true) }
	search, onSearch := panelDraft(rev, &g.prSearch, pv.bumpGH)
	query := ui.NewMemo(func() string { return strings.ToLower(strings.TrimSpace(search.Get())) })
	results := func() []app.GitHubPRSummary {
		_ = rev.Get()
		q := query.Get()
		var filtered []app.GitHubPRSummary
		for _, pr := range g.prList {
			if q == "" || strings.Contains(strings.ToLower(fmt.Sprintf("#%d %s %s %s %s", pr.Number, pr.Title, pr.HeadRef, pr.Author, strings.Join(pr.Labels, " "))), q) {
				filtered = append(filtered, pr)
			}
		}
		return filtered
	}
	s.githubListToolbar("pr", t, pv, []githubFilter{{"open", "Open"}, {"merged", "Merged"}, {"closed", "Closed"}, {"all", "All"}},
		ghValue(pv, func(g *ghPanelState) string { return firstNonEmptyUI(g.prFilter, "open") }), func(filter string) {
			g.prFilter, g.prList = filter, nil
			pv.bumpGH()
			refresh()
		}, search, onSearch, "Filter PRs…", ghValue(pv, func(g *ghPanelState) bool { return g.prLoading }), refresh, func() {
			g.prCreating = !g.prCreating
			pv.bumpGH()
		})
	s.animatedDisclosure("pr-create-disclosure", ghValue(pv, func(g *ghPanelState) bool { return g.prCreating }), s.reduceMotion,
		func() { s.renderCreatePRForm(t, pv) })
	status := ghValue(pv, func(g *ghPanelState) githubListStatus {
		st := githubListStatus{loading: g.prLoading, hasItems: len(g.prList) != 0, matching: len(results()) != 0, searched: query.Get() != ""}
		if g.prLoaded && !st.hasItems {
			st.noRepo = g.repoSlug == ""
			st.unavailable = !g.ghAvailable
			if !g.ghAuthed {
				st.authErr = g.ghAuthErr
			}
		}
		return st
	})
	s.githubListContent("pr", pv, nav, scroll, status, "pull requests", kubai.GitPullRequest(), func() { search.Set(""); onSearch() }, refresh, func() {
		ui.For(results, func(pr app.GitHubPRSummary) int { return pr.Number }, func(pr app.GitHubPRSummary) {
			s.prListRow(t, nav, pr)
		})
	})
}

func (s *desktop) githubListRow(key, title string, active bool) ui.Element {
	return ui.ButtonBase().Key(key).Label(title).Style(style.Width(style.Fill), style.Padding(11, 12), style.Radius(11),
		style.Direction(style.Vertical), style.Gap(5), style.Align(style.Stretch), style.Cursor(style.CursorPointer), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, border := style.Transparent, style.Transparent
			if active {
				bg, border = p.Accent.Alpha(0.055), p.Accent.Alpha(0.22)
			}
			return style.Of(style.Background(bg), style.BorderColor(border), p.TransitionAttr,
				style.Hover(style.Background(p.SurfaceHover), style.BorderColor(floatingDockGlassBorder(p))))
		}))
}

func (s *desktop) prListRow(t domain.Thread, nav *paneNavController, pr app.GitHubPRSummary) {
	rowKey := fmt.Sprintf("pr-%d", pr.Number)
	row := s.githubListRow(fmt.Sprintf("pr-card-%d", pr.Number), pr.Title, pr.IsCurrentBranch)
	nav.ConsumeRestoreRow(rowKey, row)
	row.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Start)).Children(func() {
			ui.Icon(kubai.GitPullRequest()).Style(style.FontSize(14.5), style.Margin(2, 0, 0, 0), style.NoShrink(true),
				style.TextColor(s.palColor(func(p palette) style.Color { return prStateColor(p, pr.State, pr.IsDraft) })))
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
				s.githubNumberAndTitle("pr-row", t, nav, pr.Number, pr.Title, true, func() {
					if pr.IsCurrentBranch {
						s.workspaceStatusChip(s.trSig("Current branch"), func(p palette) (style.Color, style.Color) { return p.AccentSurface, p.Accent })
					}
					if pr.IsDraft {
						s.workspaceStatusChip(s.trSig("Draft"), func(p palette) (style.Color, style.Color) { return p.Surface, p.TextMuted })
					}
					ui.Spacer()
					s.renderPRCheckSummaryPill(pr)
				})
				ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
					branch := pr.HeadRef
					if branch != "" {
						if pr.BaseRef != "" {
							branch += " → " + pr.BaseRef
						}
						ui.Text(branch).Style(style.FontSize(10.5), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0), s.workspaceCodeStyle())
					} else {
						ui.Spacer()
					}
					renderDiffDeltaPair(s.pal, pr.Additions, pr.Deletions, 10.5, 580)
				})
				s.githubListMetadata(pr.Author, pr.ReviewDecision, pr.CommentsCount, pr.UpdatedAt)
			})
		})
	}).OnClick(func() {
		nav.MarkDrill(rowKey, row.FocusVisible())
		s.loadGitHubPRDetail(t.ID, pr.Number, false)
	})
	s.workspaceHairline()
}

func (s *desktop) issueListView(t domain.Thread, pv *panelView, nav *paneNavController, scroll *ui.ScrollState) {
	g := &pv.gh
	rev := pv.rxInit().ghRev
	refresh := func() { s.loadGitHubIssues(t.ID, true) }
	search, onSearch := panelDraft(rev, &g.issueSearch, pv.bumpGH)
	query := ui.NewMemo(func() string { return strings.ToLower(strings.TrimSpace(search.Get())) })
	results := func() []app.GitHubIssueSummary {
		_ = rev.Get()
		q := query.Get()
		var filtered []app.GitHubIssueSummary
		for _, issue := range g.issueList {
			if q == "" || strings.Contains(strings.ToLower(fmt.Sprintf("#%d %s %s %s", issue.Number, issue.Title, issue.Author, strings.Join(issue.Labels, " "))), q) {
				filtered = append(filtered, issue)
			}
		}
		return filtered
	}
	s.githubListToolbar("issue", t, pv, []githubFilter{{"open", "Open"}, {"closed", "Closed"}, {"all", "All"}},
		ghValue(pv, func(g *ghPanelState) string { return firstNonEmptyUI(g.issueFilter, "open") }), func(filter string) {
			g.issueFilter, g.issueList = filter, nil
			pv.bumpGH()
			refresh()
		}, search, onSearch, "Filter issues…", ghValue(pv, func(g *ghPanelState) bool { return g.issueLoading }), refresh, nil)
	status := ghValue(pv, func(g *ghPanelState) githubListStatus {
		return githubListStatus{loading: g.issueLoading, hasItems: len(g.issueList) != 0, matching: len(results()) != 0,
			searched: query.Get() != "", noRepo: g.issueLoaded && g.repoSlug == "" && len(g.issueList) == 0}
	})
	s.githubListContent("issue", pv, nav, scroll, status, "issues", kubai.CircleAlert(), func() { search.Set(""); onSearch() }, refresh, func() {
		ui.For(results, func(issue app.GitHubIssueSummary) int { return issue.Number }, func(issue app.GitHubIssueSummary) {
			rowKey := fmt.Sprintf("issue-%d", issue.Number)
			row := s.githubListRow(fmt.Sprintf("issue-card-%d", issue.Number), issue.Title, false)
			nav.ConsumeRestoreRow(rowKey, row)
			row.Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(8), style.Align(style.Start)).Children(func() {
					icon := ghIssueOpenedIcon()
					if icon == nil {
						icon = kubai.CircleAlert()
					}
					if issue.State == "closed" {
						icon = kubai.CircleCheck()
					}
					ui.Icon(icon).Style(style.FontSize(14), style.Margin(2, 0, 0, 0), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
						if issue.State == "closed" {
							return p.Accent
						}
						return p.Success
					})))
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
						s.githubNumberAndTitle("issue-row", t, nav, issue.Number, issue.Title, false, nil)
						s.githubColoredLabels(issue.Labels, issue.LabelDetails)
						s.githubListMetadata(issue.Author, "", issue.CommentsCount, issue.UpdatedAt)
					})
				})
			}).OnClick(func() {
				nav.MarkDrill(rowKey, row.FocusVisible())
				s.loadGitHubIssueDetail(t.ID, issue.Number, false)
			})
			s.workspaceHairline()
		})
	})
}

func (s *desktop) githubNumberAndTitle(key string, t domain.Thread, nav *paneNavController, num int, title string, pr bool, metadata func()) {
	numMatch, titleMatch := any(wsIssueNumMatch{t.ID, num}), any(wsIssueTitleMatch{t.ID, num})
	if pr {
		numMatch, titleMatch = wsPRNumMatch{t.ID, num}, wsPRTitleMatch{t.ID, num}
	}
	rm, instant, kbd := s.reduceMotionPeek(), s.themeWaveActivePeek(), nav.KeyboardFlight()
	ui.Row().Style(style.Align(style.Center), style.Gap(6)).Children(func() {
		applySharedNavText(ui.Textf("#%d", num).Key(fmt.Sprintf("%s-num-%d", key, num)).Style(style.FontSize(11), style.FontWeight(600),
			style.SingleLine(true), style.NoShrink(true), s.workspaceCodeStyle()), numMatch, rm, instant, kbd)
		if metadata != nil {
			metadata()
		}
	})
	applySharedNavText(ui.Text(title).Key(fmt.Sprintf("%s-title-%d", key, num)).Style(style.FontSize(13), style.FontWeight(600), style.LineHeight(1.38),
		style.TextColor(s.palColor(func(p palette) style.Color { return p.Text }))), titleMatch, rm, instant, kbd)
}

func (s *desktop) workspaceCodeStyle() style.Attr {
	return s.palStyle(func(p palette) style.Attr { return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextSubtle)) })
}

func (s *desktop) workspaceHairline() {
	ui.Box().Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(0, 10)).Children(func() {
		ui.Box().Style(style.Width(style.Fill), style.Height(1),
			style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.45) })))
	})
}

func (s *desktop) githubListMetadata(author, review string, comments int, updated time.Time) {
	ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(7), style.Align(style.Center)).Children(func() {
		color := s.palColor(func(p palette) style.Color { return p.TextSubtle })
		if author != "" {
			s.githubAvatar("list-av-"+author, author, 16)
			ui.Text(author).Style(style.FontSize(11), style.FontWeight(520), style.TextColor(color), style.SingleLine(true))
		}
		s.renderReviewDecisionChip(review)
		if comments > 0 {
			ui.Icon(kubai.MessageSquare()).Style(style.FontSize(10.5), style.TextColor(color))
			ui.Text(fmt.Sprint(comments)).Style(style.FontSize(10.5), style.SingleLine(true), s.workspaceCodeStyle())
		}
		ui.Spacer()
		ui.Text(s.ghTime(updated)).Style(style.FontSize(10.5), style.TextColor(color), style.SingleLine(true), style.NoShrink(true))
	})
}

func (s *desktop) ghTime(t time.Time) func() string {
	return func() string {
		_ = s.rxInit().language.Get()
		return ghRelativeTime(t, s.isZH())
	}
}

func (s *desktop) workspaceStatusChip(label func() string, colors func(palette) (style.Color, style.Color)) {
	ui.Text(label).Style(style.FontSize(10), style.FontWeight(600), style.Padding(1.5, 7), style.Radius(radiusPill), style.SingleLine(true), style.NoShrink(true),
		s.palStyle(func(p palette) style.Attr {
			bg, fg := colors(p)
			return style.Of(style.Background(bg.Alpha(0.85)), style.TextColor(fg))
		}))
}

func (s *desktop) githubLabels(labels []string) {
	if len(labels) == 0 {
		return
	}
	ui.Row().Style(style.Width(style.Fill), style.Gap(4), style.Wrap(true)).Children(func() {
		for _, label := range labels {
			s.workspaceStatusChip(func() string { return label }, func(p palette) (style.Color, style.Color) {
				return p.Surface.Alpha(0.65), p.TextMuted
			})
		}
	})
}

func (s *desktop) githubDetailHeader(key string, t domain.Thread, num int, nav *paneNavController, title func() string, back func(), controls, metadata func()) {
	isPR := key == "pr"
	backLabel, backTip := "Back to Issues", "Back to Issue list"
	numMatch, titleMatch := any(wsIssueNumMatch{t.ID, num}), any(wsIssueTitleMatch{t.ID, num})
	if isPR {
		backLabel, backTip = "Back to PRs", "Back to PR list"
		numMatch, titleMatch = wsPRNumMatch{t.ID, num}, wsPRTitleMatch{t.ID, num}
	}
	rm, instant, kbd := s.reduceMotionPeek(), s.themeWaveActivePeek(), nav.KeyboardFlight()
	ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(10, 16, 0, 16), style.Gap(7), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.5) }))).
		MaterialFunc(func() ui.Material {
			p := s.pal()
			return shellGlassMaterial(p, resolveAtelierChrome(p).RightIslandBg, 0.30, 0.30, 14, s.ghGlassBypass())
		}).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Height(28), style.Gap(6), style.Align(style.Center)).Children(func() {
			btn := ui.ButtonBase().Key(key+"-detail-back").Label(s.trSig(backTip)).Style(style.Height(24), style.Padding(0, 6, 0, 2), style.Gap(3),
				style.Radius(7), style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
					return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.6))))
				}))
			workspaceNavBack(btn, nav)
			fg := s.palColor(func(p palette) style.Color { return p.TextMuted })
			btn.Children(func() {
				ui.Icon(kubai.ChevronLeft()).Style(style.FontSize(13.5), style.TextColor(fg))
				ui.Text(s.trSig(backLabel)).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(fg), style.SingleLine(true))
			}).OnClick(func() {
				nav.MarkBack(btn.FocusVisible())
				back()
			})
			applySharedNavText(ui.Textf("#%d", num).Key(fmt.Sprintf("%s-det-num-%d", key, num)).Style(style.FontSize(11.5),
				style.FontWeight(620), style.SingleLine(true), style.NoShrink(true), s.workspaceCodeStyle()), numMatch, rm, instant, kbd)
			controls()
		})
		titleSize := float32(15)
		if !isPR {
			titleSize = 16.5
		}
		applySharedNavText(ui.Text(title).Key(fmt.Sprintf("%s-det-title-%d", key, num)).Style(style.Width(style.Fill), style.MinWidth(0), style.FontSize(titleSize), style.FontWeight(660), style.LetterSpacing(-0.2),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.LineHeight(1.34)).Selectable(), titleMatch, rm, instant, kbd)
		metadata()
	})
}

func (s *desktop) githubDetailBody(key string, num int, nav *paneNavController, ready, loading func() bool,
	loadingText, missingText string, icon *ui.SVG, refresh, body func(),
) {
	ui.Show(func() bool { return ready() && loading() }, func() {
		ui.Dynamic(func() { wsShimmerBar(s.pal(), fmt.Sprintf("%s-detail-sync-%d", key, num), s.reduceMotion()) })
	})
	host := ui.Column().Key(fmt.Sprintf("%s-detail-body-host-%d", key, num)).
		Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip))
	workspaceNavBody(host, nav, false)
	host.Children(func() {
		stage := ui.Column().Key(fmt.Sprintf("%s-detail-body-stage-%d", key, num)).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
		rank := func() int {
			if ready() {
				return 2
			}
			if loading() {
				return 0
			}
			return 1
		}
		s.applyTabContentReveal(stage, key+"-detail-load-anim", func() string { return fmt.Sprint(rank()) }, rank, 190*time.Millisecond, 10, false, s.reduceMotion)
		stage.Children(func() {
			ui.Show(ready, body, func() {
				ui.Show(loading, func() {
					s.wsDetailLoadingView(s.palPeek(), fmt.Sprintf("%s-detail-loading-%d", key, num), s.tr(loadingText))
				}, func() {
					s.wsEmptyState(s.palPeek(), key+"-detail-empty", icon, s.tr(missingText),
						s.tr("Retry to fetch details from GitHub."), s.tr("Refresh"), refresh)
				})
			})
		})
	})
}

func (s *desktop) prDetailView(t domain.Thread, pv *panelView, nav *paneNavController, num int) {
	g := &pv.gh
	detail := ui.NewMemo(ghValue(pv, func(g *ghPanelState) *app.GitHubPRDetail {
		if g.prDetail != nil && g.prDetail.Number == num {
			return g.prDetail
		}
		return nil
	}))
	ready := func() bool { return detail.Get() != nil }
	loading := ghValue(pv, func(g *ghPanelState) bool { return g.prDetailLoading })
	refresh := func() { s.loadGitHubPRDetail(t.ID, num, false) }
	title := ghValue(pv, func(g *ghPanelState) string {
		if d := detail.Get(); d != nil {
			return d.Title
		}
		for _, pr := range g.prList {
			if pr.Number == num {
				return pr.Title
			}
		}
		return ""
	})
	s.githubDetailHeader("pr", t, num, nav, title, func() {
		g.prSelected, g.prMoreMenuOpen, g.prMergeMenuOpen = 0, false, false
		pv.bumpGH()
	}, func() {
		ui.Show(ready, func() {
			ui.DynamicOn(func() struct {
				state string
				draft bool
			} {
				d := detail.Get()
				if d == nil {
					return struct {
						state string
						draft bool
					}{}
				}
				return struct {
					state string
					draft bool
				}{d.State, d.IsDraft}
			}, func(st struct {
				state string
				draft bool
			}) {
				s.renderPRStateBadge(st.state, st.draft)
			})
		})
		ui.Spacer()
		utils := ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true))
		workspaceNavBody(utils, nav, false)
		utils.Children(func() {
			ui.Show(ready, func() {
				s.prWatchButton("pr-watch-toggle", t, pv, num)
				ui.Show(func() bool { return detail.Get() != nil && detail.Get().URL != "" }, func() {
					s.ghGhostIconBtn("pr-open-url", s.trSig("Open on GitHub"), kubai.ExternalLink(), func() bool { return false }, func() bool { return false }).
						OnClick(func() {
							if d := detail.Peek(); d != nil {
								s.openFolderInOS(d.URL)
							}
						})
				})
			})
			s.ghGhostIconBtn("pr-detail-refresh", s.trSig("Refresh"), kubai.RefreshCw(), func() bool { return false }, loading).OnClick(refresh)
			ui.Show(func() bool { return detail.Get() != nil && detail.Get().State != "MERGED" }, func() {
				s.prActionsMenu(t, pv, detail)
			})
		})
	}, func() {
		ui.Show(ready, func() {
			meta := ui.Column().Key(fmt.Sprintf("pr-det-meta-%d", num)).Style(style.Gap(7), style.Width(style.Fill))
			workspaceNavBody(meta, nav, false)
			meta.Children(func() {
				ui.DynamicOn(detail.Get, func(d *app.GitHubPRDetail) {
					if d == nil {
						return
					}
					ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
						ui.Text("@"+d.Author).Style(style.FontSize(11.5), style.FontWeight(540), style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
						ui.Text(d.HeadRef+" → "+d.BaseRef).Style(style.FontSize(11), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0), s.workspaceCodeStyle())
						renderDiffDeltaPair(s.pal, d.Additions, d.Deletions, 11, 580)
					})
					ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Wrap(true), style.Align(style.Center)).Children(func() {
						s.renderReviewDecisionChip(d.ReviewDecision)
						s.githubLabels(d.Labels)
						for _, reviewer := range d.Reviewers {
							s.workspaceStatusChip(func() string { return "@" + reviewer }, func(p palette) (style.Color, style.Color) {
								return p.Surface, p.TextSubtle
							})
						}
					})
				})
				s.prSubTabs(pv, detail)
			})
		}, func() { ui.Box().Style(style.Height(4)) })
	})
	s.githubDetailBody("pr", num, nav, ready, loading, "Loading pull request…", "Unable to load pull request", kubai.GitPullRequest(), refresh, func() {
		s.prBody(t, pv, num, detail)
	})
}

func (s *desktop) prWatchButton(key string, t domain.Thread, pv *panelView, num int) {
	watching := ghValue(pv, func(g *ghPanelState) bool { return g.prWatchEnabled && g.prWatchPR == num })
	label := func() string {
		if watching() {
			return s.trSig("Watching CI")()
		}
		return s.trSig("Watch CI")()
	}
	s.ghLiquidPillBtn(key, label, kubai.Radar, watching, false, false).OnClick(func() { s.togglePRWatch(t.ID, pv, num) })
}

func (s *desktop) prActionsMenu(t domain.Thread, pv *panelView, detail *ui.Memo[*app.GitHubPRDetail]) {
	open := ui.NewSignal(false)
	ui.Watch(open.Get, func(value, _ bool) {
		if value != pv.gh.prMoreMenuOpen {
			pv.gh.prMoreMenuOpen = value
			pv.bumpGH()
		}
	})
	items := func() []overlay.MenuItem {
		d := detail.Get()
		if d == nil {
			return nil
		}
		tr := func(value string) string { return s.trSig(value)() }
		switch d.State {
		case "OPEN":
			first := overlay.MenuItem{Key: "draft", Label: tr("Convert to draft"), Icon: kubai.CircleSlash()}
			if d.IsDraft {
				first = overlay.MenuItem{Key: "ready", Label: tr("Ready for review"), Icon: kubai.Check()}
			}
			return []overlay.MenuItem{
				first,
				{Key: "update_branch", Label: tr("Update branch"), Icon: kubai.RefreshCw()},
				{Key: "checkout", Label: tr("Checkout PR"), Icon: kubai.GitBranch()},
				{Divider: true},
				{Key: "close", Label: tr("Close PR"), Icon: kubai.X(), Danger: true},
			}
		case "CLOSED":
			return []overlay.MenuItem{{Key: "reopen", Label: tr("Reopen PR"), Icon: kubai.GitPullRequest()}}
		default:
			return nil
		}
	}
	s.githubMoreMenu("pr-more", open, items, func(action string) {
		d := detail.Peek()
		if d == nil {
			return
		}
		run := func() { s.runGitHubPRAction(t.ID, pv, d.Number, action) }
		if action == "close" {
			s.ask(fmt.Sprintf("%s #%d?", s.tr("Close PR"), d.Number), run)
		} else {
			run()
		}
	})
}

func (s *desktop) githubMoreMenu(key string, open *ui.Signal[bool], items func() []overlay.MenuItem, selectItem func(string)) {
	label := s.trSig("More actions")
	liquidDropdownMenu(key, open, items, s.pal, s.ghGlassBypass, func(btn ui.Element) {
		btn.Key(key + "-btn").Label(label)
		s.styleGitHubIconButton(btn, kubai.Ellipsis(), open.Get, func() bool { return false })
		overlay.Tooltip(btn, label, overlay.TooltipProps{})
	}, selectItem)
}

func (s *desktop) prSubTabs(pv *panelView, detail *ui.Memo[*app.GitHubPRDetail]) {
	track := ui.Row().Key("pr-subtabs").Style(style.Width(style.Fill), style.Gap(14), style.Align(style.End), style.Margin(2, 0, 0, 0))
	glide := ui.NewSignal(false)
	subTab := ghValue(pv, func(g *ghPanelState) int { return g.prSubTab })
	var items []elasticPillItem
	paint := func(pt *ui.Painter, r ui.Rect, alpha float32) {
		pt.FillRadii(r, [4]float32{2, 2, 0, 0}, scaleColorAlpha(s.palPeek().Accent, alpha))
	}
	track.Children(func() {
		for index, key := range []string{"Overview & Discussion", "Checks & Fix", "Changed files"} {
			label := s.trSig(key)
			selected := func() bool { return subTab() == index }
			btn := ui.ButtonBase().Key(fmt.Sprintf("pr-subtab-%d", index)).Label(label).AccessSelected(selected).
				Style(style.Height(30), style.Direction(style.Vertical), style.Justify(style.SpaceBetween), style.Align(style.Center), style.Cursor(style.CursorPointer))
			items = append(items, elasticPillItem{Key: fmt.Sprint(index), El: btn})
			paintElasticPillFallbackReactive(btn, selected, glide.Get, 2, paint)
			btn.Children(func() {
				ui.Row().Style(style.Grow(1), style.Gap(5), style.Align(style.Center)).Children(func() {
					ui.Text(label).Style(style.FontSize(12), style.FontWeight(490), style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color {
						if selected() {
							return p.Text
						}
						return p.TextMuted
					})))
					badge := func() string {
						d := detail.Get()
						if d == nil {
							return ""
						}
						counts := [...]int{len(d.Comments) + len(d.Reviews) + len(d.ReviewThreads), len(d.Checks), len(d.Files)}
						return countBadge(counts[index])
					}
					ui.Show(func() bool { return badge() != "" }, func() {
						s.workspaceStatusChip(badge, func(p palette) (style.Color, style.Color) {
							if d := detail.Get(); index == 1 && d != nil && d.CheckFailCount > 0 {
								return p.DangerSurface, p.Danger
							}
							return style.Transparent, p.TextSubtle
						})
					})
				})
				ui.Box().Style(style.Width(style.Fill), style.Height(2))
			}).OnClick(func() {
				pv.gh.prSubTab = index
				pv.bumpGH()
			})
		}
	})
	attachElasticPillReactive(track, "pr-subtabs", func() string { return fmt.Sprint(subTab()) }, items, func() elasticPillOpts {
		return elasticPillOpts{Axis: elasticPillHorizontal, UnderlineHeight: 2, ReduceMotion: s.reduceMotion(), Instant: s.themeWaveActive()}
	}, glide, paint)
}

func (s *desktop) prBody(t domain.Thread, pv *panelView, num int, detail *ui.Memo[*app.GitHubPRDetail]) {
	ui.Box().Key(fmt.Sprintf("pr-detail-stage-%d", num)).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip)).Children(func() {
		subTab := ghValue(pv, func(g *ghPanelState) int { return g.prSubTab })
		stage := ui.Column().Key(fmt.Sprintf("pr-sub-host-%d", num)).Style(style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip))
		s.applyTabContentReveal(stage, "pr-subtab-anim", func() string { return fmt.Sprint(subTab()) }, subTab, 190*time.Millisecond, 14, true, s.reduceMotion)
		stage.Children(func() {
			ui.DynamicOn(subTab, func(tab int) {
				switch tab {
				case 1:
					s.prChecksTab(t, pv, num, detail)
				case 2:
					s.prFilesTab(t, num, detail)
				default:
					s.prOverviewTab(t, pv, num, detail)
				}
			})
		})
		scrim := ui.Box().Key("pr-merge-bottom-scrim").Style(style.Position(style.Absolute), style.Bottom(0), style.Left(0), style.Right(0), style.Height(38))
		ui.Effect(func() {
			_ = s.rxInit().theme.Get()
			_ = s.pal()
			scrim.Repaint()
		})
		scrim.Draw(func(pt *ui.Painter, r ui.Rect) {
			p := s.palPeek()
			fade := resolveAtelierChrome(p).RightIslandBg
			if p.Dark {
				fade = p.Canvas
			}
			pt.FillGradient(r, ui.LinearGradient{Angle: 180, Stops: []ui.GradientStop{
				{Color: fade.Alpha(0), At: 0}, {Color: fade.Alpha(0.72), At: 0.72}, {Color: fade.Alpha(0.92), At: 1},
			}}, 0)
		})
		ui.Box().Key("pr-merge-float-wrap").Style(style.Position(style.Absolute), style.Bottom(12), style.Left(12), style.Right(12)).Children(func() {
			s.prMergeDock(t, pv, num, detail)
		})
	})
}

func (s *desktop) githubDetailScroll(key string, pad style.Attr, content func()) {
	ui.ScrollView().Key(key).Style(style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0),
		style.Background(s.palColor(func(p palette) style.Color { return p.Canvas.Alpha(0.18) }))).Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), pad, style.Gap(14)).Children(content)
	})
}

func workspaceMarkdown[S ui.StringValue](s *desktop, t domain.Thread, key string, text S, base string, fontSize, lineHeight float32) {
	source := func() string { return readString(text) }
	ui.Show(func() bool {
		doc := strings.ToLower(source())
		return strings.Contains(doc, "![") || strings.Contains(doc, "<img") ||
			strings.Contains(doc, "<picture") || strings.Contains(doc, "<details")
	}, func() {
		// The shared Markdown renderer adds the image gallery and interactive details.
		s.chatMarkdownCore(t, key, source, func() bool { return true }, false,
			lmarkdown.MarkdownProps{FontSize: fontSize, LineHeight: lineHeight}, false, base)
	}, func() {
		type markdownStyle struct {
			preset           string
			dark, spring     bool
			uiFont, codeFont string
			clarity          float32
		}
		normalized := ui.NewMemo(func() string {
			return normalizeMarkdownDirectives(normalizeGitHubMarkdownHTML(source(), s.pal().Dark))
		})
		ui.DynamicOn(func() markdownStyle {
			rx := s.rxInit()
			_ = rx.wallpaperTextClarity.Get()
			p := s.pal()
			return markdownStyle{preset: rx.theme.Get(), dark: p.Dark, spring: p.Spring, uiFont: p.UIFont, codeFont: p.CodeFont,
				clarity: s.activeWallpaperTextClarity()}
		}, func(appearance markdownStyle) {
			mmd.View(normalized, &mmd.Options{
				Theme:     chatMarkdownThemeForClarity(ltheme.TokensOf(), appearance.spring, false, fontSize, lineHeight, appearance.uiFont, appearance.codeFont, appearance.clarity),
				OnLink:    func(dest string) { s.openMarkdownLinkFrom(t, base, dest) },
				StyleMenu: func(menu *ui.Menu) { styleGlassMenu(menu, s.palPeek()) },
				LinkIcon:  fileLinkInlineIcon,
			}).Key(key)
		})
	})
}

func (s *desktop) githubDescription(t domain.Thread, key string, body func() string) {
	ui.Show(func() bool { return strings.TrimSpace(body()) != "" }, func() {
		workspaceMarkdown(s, t, key, body, t.Worktree, 13, 1.62)
	}, func() {
		ui.Text(s.trSig("No description provided.")).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
	})
}

func (s *desktop) githubDiscussionHeader(icon *ui.SVG, label string, count func() int) {
	ui.Row().Style(style.Align(style.Center), style.Gap(6)).Children(func() {
		ui.Icon(icon).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })))
		ui.Text(func() string { return fmt.Sprintf("%s · %d", s.trSig(label)(), count()) }).Style(style.FontSize(11.5), style.FontWeight(610),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
	})
}

func (s *desktop) githubComment(t domain.Thread, key, author, association, review string, at time.Time, text string) {
	ui.Row().Key(key).Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(9), style.Align(style.Start), style.Padding(6, 0, 8, 0),
		style.BorderWidth(0, 0, 1, 0), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.45) }))).Children(func() {
		ui.Box().Style(style.Padding(2, 0, 0, 0), style.NoShrink(true)).Children(func() {
			s.githubAvatar(key+"-av", author, 24)
		})
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
				ui.Text(author).Style(style.FontSize(12), style.FontWeight(620), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true))
				s.renderReviewDecisionChip(review)
				if badge := githubAssociationBadgeText(association, s.isZH()); badge != "" {
					s.githubRolePill(func() string {
						_ = s.rxInit().language.Get()
						return githubAssociationBadgeText(association, s.isZH())
					}, false)
				}
				ui.Spacer()
				ui.Text(s.ghTime(at)).Style(style.FontSize(10.5), style.SingleLine(true), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
			})
			if strings.TrimSpace(text) != "" {
				workspaceMarkdown(s, t, key+"-md", text, t.Worktree, 12.5, 1.58)
			}
		})
	})
}

func githubCommentKey(comment app.GitHubComment) string {
	return firstNonEmptyUI(comment.ID, comment.URL, comment.Author+"-"+comment.CreatedAt.String()+"-"+comment.Body)
}

func (s *desktop) prOverviewTab(t domain.Thread, pv *panelView, num int, detail *ui.Memo[*app.GitHubPRDetail]) {
	key := fmt.Sprintf("pr-%d", num)
	s.githubDetailScroll(fmt.Sprintf("pr-overview-scroll-%d", num), style.Padding(16, 20, 108, 20), func() {
		ui.DynamicOn(detail.Get, func(d *app.GitHubPRDetail) {
			if d == nil {
				return
			}
			unresolved := countUnresolvedReviewThreads(d)
			if d.CheckFailCount == 0 && unresolved == 0 && d.Mergeable != "CONFLICTING" {
				return
			}
			ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Wrap(true), style.Align(style.Center)).Children(func() {
				if d.CheckFailCount > 0 {
					s.ghPillAction("pr-quick-fix-ci", func() string { return fmt.Sprintf("%s (%d)", s.trSig("Fix failed checks")(), d.CheckFailCount) },
						kubai.Wrench(), true, false, func() { s.triggerPRCheckFix(t, pv, *d, "") })
				}
				if unresolved > 0 {
					s.ghPillAction("pr-quick-fix-review", func() string { return fmt.Sprintf("%s (%d)", s.trSig("Fix review feedback")(), unresolved) },
						kubai.WandSparkles(), false, false, func() {
							s.dispatchPromptToSession(t.ID, buildPRReviewFixPrompt(*d), fmt.Sprintf("已将 PR #%d 的 %d 条评审意见派发给 Agent 修复", num, unresolved))
						})
				}
				if d.Mergeable == "CONFLICTING" {
					s.ghPillAction("pr-quick-fix-conflict", s.trSig("Resolve conflicts"), kubai.GitCompare(), false, true, func() {
						s.dispatchPromptToSession(t.ID, buildPRConflictFixPrompt(*d), fmt.Sprintf("已派发 Agent 解决 PR #%d 合并冲突", num))
					})
				}
			})
		})
		s.githubDescription(t, fmt.Sprintf("pr-body-md-%d", num), func() string {
			if d := detail.Get(); d != nil {
				return d.Body
			}
			return ""
		})
		s.workspaceHairline()
		threads := func() []app.GitHubReviewThread {
			if d := detail.Get(); d != nil {
				return d.ReviewThreads
			}
			return nil
		}
		ui.Show(func() bool { return len(threads()) > 0 }, func() {
			s.githubDiscussionHeader(kubai.Code(), "Inline review threads", func() int { return len(threads()) })
			ui.For(threads, func(th app.GitHubReviewThread) string { return th.ID }, func(th app.GitHubReviewThread) { s.prReviewThread(t, pv, num, th) })
		})
		reviews := func() []app.GitHubReview {
			if d := detail.Get(); d != nil {
				return d.Reviews
			}
			return nil
		}
		ui.Show(func() bool { return len(reviews()) > 0 }, func() {
			s.githubDiscussionHeader(kubai.ShieldCheck(), "Reviews", func() int { return len(reviews()) })
			ui.For(reviews, func(rv app.GitHubReview) string {
				return firstNonEmptyUI(rv.ID, rv.URL, rv.Author+"-"+rv.SubmittedAt.String()+"-"+rv.Body)
			}, func(rv app.GitHubReview) {
				s.githubComment(t, key+"-review-"+firstNonEmptyUI(rv.ID, rv.URL, rv.SubmittedAt.String()), rv.Author, "", rv.State, rv.SubmittedAt, rv.Body)
			})
		})
		comments := func() []app.GitHubComment {
			if d := detail.Get(); d != nil {
				return d.Comments
			}
			return nil
		}
		s.githubDiscussionHeader(kubai.MessageSquare(), "Discussion", func() int { return len(comments()) })
		ui.Show(func() bool { return len(comments())+len(reviews())+len(threads()) == 0 }, s.githubNoComments)
		ui.For(comments, githubCommentKey, func(comment app.GitHubComment) {
			s.githubComment(t, key+"-comment-"+githubCommentKey(comment), comment.Author, comment.AuthorAssociation, "", comment.CreatedAt, comment.Body)
		})
		s.githubComposer("pr", t, pv, num, &pv.gh.prCommentDraft, &pv.gh.prCommentPreview,
			ghValue(pv, func(g *ghPanelState) bool { return g.prCommentSending }), func() { s.submitPRCommentOrReview(t.ID, pv, num) })
	})
}

func (s *desktop) githubNoComments() {
	ui.Text(s.trSig("No comments yet")).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
}

func (s *desktop) prReviewThread(t domain.Thread, pv *panelView, num int, th app.GitHubReviewThread) {
	ui.Column().Key(fmt.Sprintf("pr-rthread-%d-%s", num, th.ID)).Style(style.Width(style.Fill), style.Padding(11, 13), style.Radius(11), style.Gap(8),
		style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(p.SurfaceRaised.Alpha(0.48)), style.BorderColor(liquidGlassBorder(p).Alpha(0.65)))
		})).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
			fileIconView(th.Path, 13)
			loc, line := th.Path, th.Line
			if line == 0 {
				line = th.OriginalLine
			}
			if line > 0 {
				loc = fmt.Sprintf("%s:%d", th.Path, line)
			}
			ui.Text(loc).Style(style.FontSize(11.5), style.FontWeight(580), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0), s.workspaceCodeStyle())
			if th.IsOutdated {
				s.workspaceStatusChip(s.trSig("Outdated"), func(p palette) (style.Color, style.Color) { return p.Surface, p.TextSubtle })
			}
			label, tip := "Unresolved", "Resolve"
			if th.IsResolved {
				label, tip = "Resolved", "Unresolve"
			}
			btn := ui.ButtonBase().Key("pr-th-res-"+th.ID).Label(s.trSig(label)).Style(style.Height(20), style.Align(style.Center),
				style.Justify(style.Center), style.Cursor(style.CursorPointer))
			btn.Children(func() {
				s.workspaceStatusChip(s.trSig(label), func(p palette) (style.Color, style.Color) {
					if th.IsResolved {
						return p.SuccessSurface, p.Success
					}
					return p.WarningSurface, p.Warning
				})
			}).OnClick(func() { s.togglePRReviewThreadResolve(t.ID, pv, num, th.ID, !th.IsResolved) })
			overlay.Tooltip(btn, s.trSig(tip), overlay.TooltipProps{})
		})
		if text := strings.TrimSpace(th.DiffHunk); text != "" {
			ui.Box().Style(style.Width(style.Fill), style.Padding(7, 9), style.Radius(8), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.CodeBg.Alpha(0.65)), style.BorderColor(p.BorderSubtle.Alpha(0.55)))
			})).Children(func() {
				ui.Text(text).Style(style.FontSize(10.5), style.LineHeight(1.45), s.workspaceCodeStyle()).Selectable()
			})
		}
		for i, comment := range th.Comments {
			s.githubComment(t, fmt.Sprintf("pr-th-%s-%d", th.ID, i), comment.Author, "", "", comment.CreatedAt, comment.Body)
		}
		replying := ghValue(pv, func(g *ghPanelState) bool { return g.prReplyThreadID == th.ID })
		ui.Show(replying, func() {
			s.prThreadReply(t, pv, num, th.ID)
		}, func() {
			s.ghPillAction("pr-reply-open-"+th.ID, s.trSig("Reply to thread"), kubai.MessageSquare(), false, false, func() {
				pv.gh.prReplyThreadID, pv.gh.prReplyDraft = th.ID, ""
				pv.bumpGH()
			})
		})
	})
}

func (s *desktop) prThreadReply(t domain.Thread, pv *panelView, num int, thread string) {
	draft, onChange := panelDraft(pv.rxInit().ghRev, &pv.gh.prReplyDraft, pv.bumpGH)
	loading := ghValue(pv, func(g *ghPanelState) bool { return g.prReplySending })
	enabled := func() bool { return strings.TrimSpace(draft.Get()) != "" }
	submit := func() { s.submitPRThreadReply(t.ID, pv, num, thread) }
	card := ui.Column().Key("pr-reply-card-"+thread).Style(style.Width(style.Fill), style.Radius(radiusCard), style.Overflow(style.Clip),
		style.Margin(4, 0, 0, 0), style.Padding(9, 11, 8, 11), style.Gap(6))
	s.githubGlassCard(card, card.FocusWithin, 0.46)
	card.Children(func() {
		glassFieldTextArea(s.pal, draft, field.TextAreaProps{Placeholder: s.tr("Write a reply in Markdown…"), MinRows: 2, MaxRows: 5}).
			OnChange(onChange).OnTextKey(githubSubmitShortcut(enabled, loading, submit)).Label(s.trSig("Reply"))
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
			ui.Text(shortcut("↵")).Style(style.FontSize(10), s.workspaceCodeStyle())
			ui.Spacer()
			lobeBtn(s.pal, "pr-reply-cancel-"+thread, s.trSig("Cancel"), btnOpts{Variant: action.Text, Size: ltheme.Small}).OnClick(func() {
				pv.gh.prReplyThreadID, pv.gh.prReplyDraft = "", ""
				pv.bumpGH()
			})
			s.ghComposerSubmitBtn("pr-reply-send-"+thread, s.trSig("Reply"), enabled, loading, submit)
		})
	})
}

func githubSubmitShortcut(enabled, loading func() bool, submit func()) func(ui.TextKey) bool {
	return func(key ui.TextKey) bool {
		if key.Key != ui.KeyEnter || key.Mods != ui.Cmd || !ui.Untrack(enabled) || ui.Untrack(loading) {
			return false
		}
		submit()
		return true
	}
}

func (s *desktop) githubComposer(key string, t domain.Thread, pv *panelView, num int, modelDraft *string, modelPreview *bool,
	loading func() bool, submit func(),
) {
	draft, onChange := panelDraft(pv.rxInit().ghRev, modelDraft, pv.bumpGH)
	preview := ghValue(pv, func(_ *ghPanelState) bool { return *modelPreview })
	isPR := key == "pr"
	enabled := func() bool {
		_ = pv.rxInit().ghRev.Get()
		return strings.TrimSpace(draft.Get()) != "" || isPR && pv.gh.prReviewMode == "APPROVE"
	}
	card := ui.Column().Key(key+"-composer").Style(style.Width(style.Fill), style.Radius(radiusShell), style.Overflow(style.Clip))
	s.githubGlassCard(card, card.FocusWithin, 0.46)
	card.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Padding(8, 12, 7, 12), style.Gap(4), style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.45) }))).Children(func() {
			if isPR {
				for _, mode := range []githubFilter{{"COMMENT", "Comment"}, {"APPROVE", "Approve"}, {"REQUEST_CHANGES", "Request changes"}} {
					selected := ghValue(pv, func(g *ghPanelState) bool { return g.prReviewMode == mode.id })
					btn := ui.ButtonBase().Key("pr-revmode-"+mode.id).Label(s.trSig(mode.label)).AccessSelected(selected).Style(style.Height(24),
						style.Padding(0, 9), style.Radius(radiusPill), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							bg, fg := style.Transparent, p.TextMuted
							if selected() {
								bg, fg = p.AccentSurface, p.Accent
							}
							return style.Of(style.Background(bg), style.TextColor(fg), style.Hover(style.Background(p.SurfaceHover)), p.TransitionAttr)
						}))
					btn.Children(func() {
						ui.Text(s.trSig(mode.label)).Style(style.FontSize(11.5), style.FontWeight(490), style.SingleLine(true))
					}).OnClick(func() {
						pv.gh.prReviewMode = mode.id
						pv.bumpGH()
					})
				}
			} else {
				ui.Text(s.trSig("Comment")).Style(style.FontSize(11.5), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
			}
			ui.Spacer()
			s.ghLiquidPillBtn(key+"-compose-prev", func() string {
				if preview() {
					return s.trSig("Edit")()
				}
				return s.trSig("Preview")()
			}, func() *ui.SVG {
				if preview() {
					return kubai.Code()
				}
				return kubai.Eye()
			}, preview, false, false).OnClick(func() {
				*modelPreview = !*modelPreview
				pv.bumpGH()
			})
		})
		editor := ui.Column().Key(key+"-comp-body-host").Style(style.Width(style.Fill), style.Padding(10, 14, 6, 14), style.Overflow(style.Clip))
		rank := func() int {
			if preview() {
				return 1
			}
			return 0
		}
		s.applyTabContentReveal(editor, key+"-comp-mode-anim", func() string { return fmt.Sprint(rank()) }, rank, 170*time.Millisecond, 10, true, s.reduceMotion)
		editor.Children(func() {
			ui.Show(preview, func() {
				ui.Box().Style(style.Width(style.Fill), style.MinHeight(58), style.Padding(2, 0)).Children(func() {
					ui.Show(func() bool { return strings.TrimSpace(draft.Get()) != "" }, func() {
						workspaceMarkdown(s, t, fmt.Sprintf("%s-draft-prev-%d", key, num), draft, t.Worktree, 12.5, 1.56)
					}, func() {
						ui.Text(s.trSig("Empty Markdown document")).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
					})
				})
			}, func() {
				glassFieldTextArea(s.pal, draft, field.TextAreaProps{Placeholder: s.tr("Write a comment or review in Markdown…"), MinRows: 2, MaxRows: 6}).
					OnChange(onChange).OnTextKey(githubSubmitShortcut(enabled, loading, submit)).Label(s.trSig("Comment"))
			})
		})
		ui.Row().Style(style.Width(style.Fill), style.Padding(4, 12, 10, 14), style.Gap(8), style.Align(style.Center)).Children(func() {
			label := s.trSig("Comment")
			if isPR {
				label = s.trSig("Submit")
			}
			ui.Text(func() string { return shortcut("↵") + " " + label() }).Style(style.FontSize(10.5), s.workspaceCodeStyle())
			ui.Spacer()
			s.ghComposerSubmitBtn(key+"-comment-submit", label, enabled, loading, submit)
		})
	})
}

func (s *desktop) prChecksTab(t domain.Thread, pv *panelView, num int, detail *ui.Memo[*app.GitHubPRDetail]) {
	fixing := ghValue(pv, func(g *ghPanelState) bool { return g.prFixingCI })
	checks := func() []app.GitHubCheck {
		if d := detail.Get(); d != nil {
			return d.Checks
		}
		return nil
	}
	s.githubDetailScroll(fmt.Sprintf("pr-checks-scroll-%d", num), style.Padding(14, 16, 108, 16), func() {
		card := ui.Column().Key("pr-ci-summary").Style(style.Width(style.Fill), style.Padding(12, 14), style.Radius(13), style.Gap(9))
		s.githubGlassCard(card, func() bool { return true }, 0.48)
		card.Children(func() {
			ui.DynamicOn(detail.Get, func(d *app.GitHubPRDetail) {
				if d == nil {
					return
				}
				icon, label := kubai.CircleCheck(), "All checks passed"
				color := func(p palette) style.Color { return p.Success }
				switch d.CheckSummary {
				case "fail":
					icon, label, color = kubai.CircleAlert(), "Checks failing", func(p palette) style.Color { return p.Danger }
				case "pending":
					icon, label, color = kubai.Clock(), "Checks in progress", func(p palette) style.Color { return p.Warning }
				case "none", "":
					icon, label, color = kubai.CircleHelp(), "No CI checks reported", func(p palette) style.Color { return p.TextSubtle }
				}
				ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
					ui.Icon(icon).Style(style.FontSize(16), style.TextColor(s.palColor(color)), style.NoShrink(true))
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
						ui.Text(s.trSig(label)).Style(style.FontSize(13), style.FontWeight(630), style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
						ui.Text(ghValue(pv, func(g *ghPanelState) string {
							text := fmt.Sprintf("✓ %d  ·  × %d  ·  ● %d", d.CheckPassCount, d.CheckFailCount, d.CheckPendingCount)
							if !g.prWatchLastAt.IsZero() {
								text += "  ·  " + g.prWatchLastAt.Local().Format("15:04:05")
							}
							return text
						})).Style(style.FontFeatures("tnum"), style.FontSize(10.5), style.SingleLine(true), s.workspaceCodeStyle())
					})
				})
			})
			ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Wrap(true), style.Align(style.Center)).Children(func() {
				s.prWatchButton("pr-chk-watch", t, pv, num)
				autoFix := ghValue(pv, func(g *ghPanelState) bool { return g.prWatchAutoFix })
				s.ghLiquidPillBtn("pr-chk-autofix", s.trSig("Auto-fix on CI failure"), func() *ui.SVG {
					if autoFix() {
						return kubai.Check()
					}
					return kubai.CircleSlash()
				}, autoFix, false, false).OnClick(func() {
					pv.gh.prWatchAutoFix = !pv.gh.prWatchAutoFix
					pv.bumpGH()
				})
				ui.Show(func() bool { return detail.Get() != nil && detail.Get().CheckFailCount > 0 }, func() {
					lobeBtn(s.pal, "pr-chk-fix-all", s.trSig("Fix failed checks"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Wrench(), LoadingFn: fixing}).
						OnClick(func() {
							if d := detail.Peek(); d != nil {
								s.triggerPRCheckFix(t, pv, *d, "")
							}
						})
				})
			})
		})
		ui.Show(func() bool { return len(checks()) == 0 }, func() {
			s.wsEmptyState(s.palPeek(), "pr-checks-empty", kubai.ListChecks(), s.tr("No CI checks reported"), "", "", nil)
		})
		ui.For(checks, func(ch app.GitHubCheck) [3]string { return [3]string{ch.Name, ch.Workflow, ch.DetailsURL} }, func(ch app.GitHubCheck) {
			s.prCheckRow(t, pv, detail, ch, fixing)
		})
	})
}

func (s *desktop) prCheckRow(t domain.Thread, pv *panelView, detail *ui.Memo[*app.GitHubPRDetail], ch app.GitHubCheck, fixing func() bool) {
	key := fmt.Sprintf("pr-chk-%s-%s-%s", ch.Workflow, ch.Name, ch.DetailsURL)
	failed := prCheckIsFail(ch)
	succeeded := prCheckIsPass(ch)
	icon := kubai.Clock()
	if failed {
		icon = kubai.CircleAlert()
	} else if succeeded {
		icon = kubai.CircleCheck()
	}
	ui.Column().Key(key).Style(style.Width(style.Fill), style.Padding(10, 6), style.Gap(7), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.45) }))).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Icon(icon).Style(style.FontSize(14.5), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
				switch {
				case failed:
					return p.Danger
				case succeeded:
					return p.Success
				default:
					return p.Warning
				}
			})))
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
				ui.Text(ch.Name).Style(style.FontSize(12.5), style.FontWeight(580), style.SingleLine(true), style.Ellipsis("…"),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
				meta := ch.Workflow
				if !ch.StartedAt.IsZero() && ch.CompletedAt.After(ch.StartedAt) {
					duration := ch.CompletedAt.Sub(ch.StartedAt).Round(time.Second).String()
					if meta != "" {
						meta += " · "
					}
					meta += duration
				}
				if meta != "" {
					ui.Text(meta).Style(style.FontSize(10.5), style.SingleLine(true), style.Ellipsis("…"), s.workspaceCodeStyle())
				}
			})
			if ch.DetailsURL != "" {
				s.ghGhostIconBtn(key+"-ext", s.trSig("Open on GitHub"), kubai.ExternalLink(), func() bool { return false }, func() bool { return false }).
					OnClick(func() { s.openFolderInOS(ch.DetailsURL) })
			}
		})
		if summary := strings.TrimSpace(ch.Summary); summary != "" {
			ui.Text(summary).Style(style.FontSize(11.5), style.LineHeight(1.45), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
		}
		if !failed {
			return
		}
		open := ghValue(pv, func(g *ghPanelState) bool { return g.prCheckLogOpen[ch.Name] })
		loading := ghValue(pv, func(g *ghPanelState) bool { return g.prCheckLogLoading[ch.Name] && g.prCheckLogs[ch.Name] == "" })
		ui.Row().Style(style.Gap(7), style.Align(style.Center)).Children(func() {
			s.ghLiquidPillBtn(key+"-log", func() string {
				if open() {
					return s.trSig("Hide log")()
				}
				return s.trSig("View failed log")()
			}, kubai.ScrollText, open, false, false).OnClick(func() {
				if pv.gh.prCheckLogOpen[ch.Name] {
					pv.gh.prCheckLogOpen[ch.Name] = false
					pv.bumpGH()
				} else {
					s.loadPRCheckLog(t.ID, pv, ch)
				}
			})
			lobeBtn(s.pal, key+"-fix", s.trSig("Fix this check"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Wrench(), LoadingFn: fixing}).OnClick(func() {
				if d := detail.Peek(); d != nil {
					s.triggerPRCheckFix(t, pv, *d, ch.Name)
				}
			})
		})
		s.animatedDisclosure(key+"-log-disclosure", open, s.reduceMotion, func() {
			ui.ScrollView().Key(key+"-log-box").Style(style.Width(style.Fill), style.MaxHeight(220), style.Padding(9, scrollbarGutter, 9, 11), style.Radius(9),
				style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(p.CodeBg.Alpha(0.72)), style.BorderColor(liquidGlassBorder(p).Alpha(0.55)))
				})).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
				ui.Show(loading, func() {
					ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Padding(4, 0)).Children(func() {
						paintSpinningIcon(key+"-log-spin", kubai.LoaderCircle(), 12, 12, s.palColor(func(p palette) style.Color { return p.Accent }), 850*time.Millisecond, s.reduceMotion)
						liveText(key+"-log-lbl", s.trSig("Loading…"), true, s.reduceMotion).
							Style(style.FontSize(11.5), style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
					})
				}, func() {
					ui.Text(ghValue(pv, func(g *ghPanelState) string { return g.prCheckLogs[ch.Name] })).Style(style.FontSize(10.5), style.LineHeight(1.48), s.workspaceCodeStyle()).Selectable()
				})
			})
		})
	})
}

func (s *desktop) prFilesTab(t domain.Thread, num int, detail *ui.Memo[*app.GitHubPRDetail]) {
	files := func() []app.GitHubPRFile {
		if d := detail.Get(); d != nil {
			return d.Files
		}
		return nil
	}
	ui.Show(func() bool { return len(files()) > 0 }, func() {
		s.githubDetailScroll(fmt.Sprintf("pr-files-scroll-%d", num), style.Padding(8, 12, 108, 12), func() {
			ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
				ui.For(files, func(f app.GitHubPRFile) string { return f.Path }, func(f app.GitHubPRFile) {
					row := ui.ButtonBase().Key("pr-file-"+f.Path).Label(f.Path).Style(style.Width(style.Fill), style.MinHeight(38),
						style.Padding(6, 10), style.Gap(9), style.Radius(9), style.Justify(style.Start), style.Align(style.Center), style.Cursor(style.CursorPointer))
					styleFileListAction(row, s.pal)
					row.Children(func() {
						status := "M"
						switch strings.ToLower(f.Status) {
						case "added":
							status = "A"
						case "deleted", "removed":
							status = "D"
						case "renamed":
							status = "R"
						}
						s.workspaceStatusChip(func() string { return status }, func(p palette) (style.Color, style.Color) { return gitStatusPalette(p, status) })
						fileIconView(f.Path, 14)
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
							ui.Text(path.Base(f.Path)).Style(style.FontSize(12.5), style.FontWeight(540), style.SingleLine(true), style.Ellipsis("…"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
							if dir := path.Dir(f.Path); dir != "." {
								ui.Text(dir).Style(style.FontSize(10.5), style.SingleLine(true), style.Ellipsis("…"), s.workspaceCodeStyle())
							}
						})
						renderDiffDeltaPair(s.pal, f.Additions, f.Deletions, 11, 580)
					}).OnClick(func() {
						s.openWorkspacePage(wsPageFiles)
						s.openFile(t.ID, f.Path)
					})
				})
			})
		})
	}, func() {
		s.wsEmptyState(s.palPeek(), "pr-files-empty", kubai.FileDiff(), s.tr("No changed files"), "", "", nil)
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

func (s *desktop) prMergeDock(t domain.Thread, pv *panelView, num int, detail *ui.Memo[*app.GitHubPRDetail]) {
	card := ui.Column().Key("pr-merge-dock").Style(style.Width(style.Fill), style.Padding(10, 13), style.Gap(7), style.Radius(15), style.NoShrink(true))
	s.githubGlassCard(card, func() bool { return false }, 0.42)
	card.Children(func() {
		state := func() string {
			if d := detail.Get(); d != nil {
				return d.State
			}
			return ""
		}
		ui.DynamicOn(state, func(st string) {
			switch st {
			case "MERGED":
				ui.Text(func() string { return fmt.Sprintf("PR #%d %s", num, s.trSig("Merged")()) }).Style(style.FontSize(12), style.FontWeight(600),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Success })))
			case "CLOSED":
				ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
					ui.Text(func() string { return fmt.Sprintf("PR #%d %s", num, s.trSig("Closed")()) }).Style(style.FontSize(12), style.Grow(1),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
					s.ghPillAction("pr-reopen", s.trSig("Reopen PR"), kubai.GitPullRequest(), false, false,
						func() { s.runGitHubPRAction(t.ID, pv, num, "reopen") })
				})
			case "OPEN":
				s.prMergeStatus(t, pv, num, detail)
				ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Wrap(true), style.Align(style.Center)).Children(func() {
					method, onMethod := panelDraft(pv.rxInit().ghRev, &pv.gh.prMergeMethod, pv.bumpGH)
					ui.Watch(method.Get, func(value, _ string) {
						if value != pv.gh.prMergeMethod {
							onMethod()
						}
					})
					glassSelectField(s.pal, method, s.tr("Merge strategy"), func() []field.SelectOption {
						var options []field.SelectOption
						_ = s.rxInit().language.Get()
						for _, value := range []string{"squash", "merge", "rebase"} {
							options = append(options, field.SelectOption{Value: value, Label: prMergeMethodLabel(s, value)})
						}
						return options
					}).Key("pr-merge-strategy")
					deleteBranch := ghValue(pv, func(g *ghPanelState) bool { return g.prDeleteBranch })
					s.ghLiquidPillBtn("pr-merge-delbr", s.trSig("Delete branch"), kubai.GitBranch, deleteBranch, false, false).
						AccessSelected(deleteBranch).OnClick(func() {
						pv.gh.prDeleteBranch = !pv.gh.prDeleteBranch
						pv.bumpGH()
					})
					ui.Spacer()
					merging := ghValue(pv, func(g *ghPanelState) bool { return g.prMerging })
					lobeBtn(s.pal, "pr-merge-btn", s.trSig("Merge PR"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.GitPullRequest(),
						LoadingFn: merging, DisabledFn: func() bool {
							d := detail.Get()
							return d == nil || d.IsDraft || d.Mergeable == "CONFLICTING" || merging()
						}}).OnClick(func() {
						s.ask(fmt.Sprintf("%s (#%d · %s)", s.tr("Confirm merge PR"), num, strings.ToUpper(pv.gh.prMergeMethod)),
							func() { s.mergeGitHubPR(t.ID, pv, num) })
					})
				})
			}
		})
	})
}

func (s *desktop) prMergeStatus(t domain.Thread, pv *panelView, num int, detail *ui.Memo[*app.GitHubPRDetail]) {
	ui.DynamicOn(func() string {
		d := detail.Get()
		if d == nil {
			return ""
		}
		switch {
		case d.Mergeable == "CONFLICTING" || d.MergeStateStatus == "DIRTY":
			return "conflict"
		case d.MergeStateStatus == "BEHIND":
			return "behind"
		case d.MergeStateStatus == "BLOCKED" || d.MergeStateStatus == "UNSTABLE" || d.CheckFailCount > 0:
			return "blocked"
		default:
			return "mergeable"
		}
	}, func(status string) {
		icon, label := kubai.CircleCheck(), "Mergeable"
		color := func(p palette) style.Color { return p.Success }
		switch status {
		case "conflict":
			icon, label, color = kubai.TriangleAlert(), "Has merge conflicts", func(p palette) style.Color { return p.Danger }
		case "behind":
			icon, label, color = kubai.Clock(), "Branch behind base", func(p palette) style.Color { return p.Warning }
		case "blocked":
			icon, label, color = kubai.ShieldAlert(), "Merge blocked", func(p palette) style.Color { return p.Warning }
		case "":
			return
		}
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
			ui.Icon(icon).Style(style.FontSize(13), style.NoShrink(true), style.TextColor(s.palColor(color)))
			ui.Text(s.trSig(label)).Style(style.FontSize(11.5), style.FontWeight(560), style.Grow(1), style.MinWidth(0), style.SingleLine(true), style.TextColor(s.palColor(color)))
			if status == "behind" {
				s.ghPillAction("pr-update-branch", s.trSig("Update branch"), kubai.RefreshCw(), false, false,
					func() { s.runGitHubPRAction(t.ID, pv, num, "update_branch") })
			}
		})
	})
}

func (s *desktop) renderIssueStatePill(state, stateReason string) {
	closed := strings.EqualFold(state, "closed")
	notPlanned := closed && strings.EqualFold(strings.TrimSpace(stateReason), "NOT_PLANNED")
	icon := ghIssueOpenedIcon()
	if icon == nil {
		icon = kubai.CircleAlert()
	}
	labelKey := "Open"
	if notPlanned {
		icon = kubai.CircleSlash()
		labelKey = "Closed as not planned"
	} else if closed {
		icon = kubai.CircleCheck()
		labelKey = "Closed"
	}
	ui.Row().Style(
		style.Height(24), style.Padding(0, 10), style.Gap(5), style.Radius(radiusPill),
		style.Align(style.Center), style.NoShrink(true),
		s.palStyle(func(p palette) style.Attr {
			var bg style.Color
			switch {
			case notPlanned:
				bg = style.Hex("#6E7781")
			case closed:
				if p.Dark {
					bg = style.Hex("#8957E5")
				} else {
					bg = style.Hex("#8250DF")
				}
			default:
				if p.Dark {
					bg = style.Hex("#238636")
				} else {
					bg = style.Hex("#1F883D")
				}
			}
			return style.Of(style.Background(bg))
		}),
	).Children(func() {
		white := style.Hex("#FFFFFF")
		ui.Icon(icon).Style(style.FontSize(13), style.TextColor(white), style.NoShrink(true))
		ui.Text(s.trSig(labelKey)).Style(style.FontSize(11.5), style.FontWeight(620), style.TextColor(white), style.SingleLine(true))
	})
}

func (s *desktop) githubIssueTimelineCard(
	key, author, association string,
	isOP, isAuthor bool,
	at time.Time,
	reactions []app.GitHubReaction,
	body func(),
	hasNextRail bool,
) {
	highlighted := isOP || isAuthor
	ui.Column().Key(key).Style(style.Width(style.Fill), style.MinWidth(0)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(10), style.Align(style.Start)).Children(func() {
			// Left GitHub avatar gutter (32px circular avatar aligned with comment header)
			ui.Box().Style(style.Width(32), style.Padding(2, 0, 0, 0), style.NoShrink(true)).Children(func() {
				s.githubAvatar(key+"-av", author, 32)
			})
			// Right GitHub comment box (header bar + markdown body)
			ui.Column().Style(
				style.Grow(1), style.MinWidth(0), style.Radius(10), style.Overflow(style.Clip), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					border := p.Border.Alpha(0.85)
					if highlighted {
						border = p.Accent.Alpha(0.32)
					}
					bg := p.PanelOpaque
					if p.Dark {
						bg = p.SurfaceRaised.Alpha(0.55)
					}
					return style.Of(style.Background(bg), style.BorderColor(border))
				}),
			).Children(func() {
				// GitHub comment box header bar
				ui.Row().Style(
					style.Width(style.Fill), style.MinWidth(0), style.Padding(8, 12), style.Gap(6),
					style.Align(style.Center), style.Wrap(true), style.BorderWidth(0, 0, 1, 0),
					s.palStyle(func(p palette) style.Attr {
						hdrBg := p.Surface.Alpha(0.88)
						hdrBorder := p.BorderSubtle.Alpha(0.85)
						if highlighted {
							hdrBg = p.Accent.Alpha(0.085)
							hdrBorder = p.Accent.Alpha(0.22)
						}
						return style.Of(style.Background(hdrBg), style.BorderColor(hdrBorder))
					}),
				).Children(func() {
					ui.Text(firstNonEmptyUI(author, "ghost")).Style(
						style.FontSize(12.5), style.FontWeight(630), style.SingleLine(true),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					)
					ui.Text(func() string {
						_ = s.rxInit().language.Get()
						rel := ghRelativeTime(at, s.isZH())
						if rel == "" {
							return ""
						}
						if s.isZH() {
							return "评论于 " + rel
						}
						return "commented " + rel
					}).Style(
						style.FontSize(11.5), style.SingleLine(true),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
					ui.Spacer()
					ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						if badge := githubAssociationBadgeText(association, s.isZH()); badge != "" {
							s.githubRolePill(func() string {
								_ = s.rxInit().language.Get()
								return githubAssociationBadgeText(association, s.isZH())
							}, false)
						}
						if isAuthor {
							s.githubRolePill(s.trSig("Author"), true)
						}
					})
				})
				// Comment body + optional emoji reactions
				ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(12, 14, 14, 14), style.Gap(8)).Children(func() {
					body()
					s.githubReactionsRow(reactions)
				})
			})
		})
		if hasNextRail {
			// GitHub's iconic 2px vertical timeline connector aligned 14px inside the comment box column (32+10+14 = 56px)
			ui.Row().Style(style.Width(style.Fill), style.Height(18), style.Padding(0, 0, 0, 56)).Children(func() {
				ui.Box().Style(style.Width(2), style.Height(style.Fill),
					style.Background(s.palColor(func(p palette) style.Color { return p.Border.Alpha(0.8) })))
			})
		}
	})
}

func (s *desktop) issueComposerDock(t domain.Thread, pv *panelView, num int, detail *ui.Memo[*app.GitHubIssueDetail]) {
	g := &pv.gh
	draft, onChange := panelDraft(pv.rxInit().ghRev, &g.issueCommentDraft, pv.bumpGH)
	preview := ghValue(pv, func(g *ghPanelState) bool { return g.issueCommentPreview })
	loading := ghValue(pv, func(g *ghPanelState) bool { return g.issueCommentSending })
	actionBusy := ghValue(pv, func(g *ghPanelState) bool { return g.issueActionBusy })
	enabled := func() bool {
		_ = pv.rxInit().ghRev.Get()
		return strings.TrimSpace(draft.Get()) != ""
	}
	submit := func() { s.submitIssueComment(t.ID, pv, num) }
	closedFn := func() bool {
		d := detail.Get()
		return d != nil && strings.EqualFold(d.State, "closed")
	}

	dock := ui.Column().Key(fmt.Sprintf("issue-composer-dock-%d", num)).Style(
		style.Width(style.Fill), style.MinWidth(0), style.NoShrink(true),
		style.Padding(10, 18, 12, 16), style.BorderWidth(1, 0, 0, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.6) })),
	).MaterialFunc(func() ui.Material {
		p := s.pal()
		return shellGlassMaterial(p, resolveAtelierChrome(p).RightIslandBg, 0.34, 0.34, 14, s.ghGlassBypass())
	})
	dock.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(10), style.Align(style.Start)).Children(func() {
			// Left current-user avatar aligned with OP & comment avatars above
			ui.Box().Style(style.Width(32), style.Padding(2, 0, 0, 0), style.NoShrink(true)).Children(func() {
				viewerFn := func() string {
					_ = pv.rxInit().ghRev.Get()
					if v := strings.TrimSpace(g.viewerLogin); v != "" {
						return v
					}
					if d := detail.Get(); d != nil {
						return strings.TrimSpace(d.ViewerLogin)
					}
					return ""
				}
				ui.DynamicOn(viewerFn, func(viewer string) {
					s.githubAvatar(fmt.Sprintf("issue-%d-composer-av", num), viewer, 32)
				})
			})

			// Right unified GitHub Write/Preview tabbed editor card (single clean border, no nested double box)
			card := ui.Column().Key("issue-composer").Style(
				style.Grow(1), style.MinWidth(0), style.Radius(10), style.Overflow(style.Clip), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.Background(p.PanelOpaque),
						style.BorderColor(p.Border.Alpha(0.9)),
						p.TransitionAttr,
						style.FocusWithin(
							style.BorderColor(p.Accent.Alpha(0.72)),
							style.Shadow(style.BoxShadow{Spread: 2, Color: p.Accent.Alpha(0.12)}),
						),
					)
				}),
			)
			card.Children(func() {
				// GitHub Write | Preview tab header strip
				ui.Row().Style(
					style.Width(style.Fill), style.MinWidth(0), style.Padding(6, 10, 0, 8), style.Gap(2),
					style.Align(style.End), style.BorderWidth(0, 0, 1, 0),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(p.Surface.Alpha(0.88)),
							style.BorderColor(p.BorderSubtle.Alpha(0.85)),
						)
					}),
				).Children(func() {
					renderTab := func(tabKey string, labelFn func() string, activeFn func() bool, onClick func()) {
						btn := ui.ButtonBase().Key(tabKey).Label(labelFn).AccessSelected(activeFn).Style(
							style.Height(28), style.Padding(0, 12), style.Align(style.Center), style.Justify(style.Center),
							style.NoShrink(true), style.Cursor(style.CursorPointer),
							style.Radius(6, 6, 0, 0),
							s.palStyle(func(p palette) style.Attr {
								if activeFn() {
									return style.Of(
										style.Background(p.PanelOpaque),
										style.BorderWidth(1, 1, 0, 1),
										style.BorderColor(p.BorderSubtle.Alpha(0.9)),
										style.Margin(0, 0, -1, 0),
									)
								}
								return style.Of(
									style.Background(style.Transparent),
									style.BorderWidth(0),
									style.Hover(style.Background(p.SurfaceHover.Alpha(0.5))),
									p.TransitionAttr,
								)
							}),
						)
						btn.Children(func() {
							ui.Text(labelFn).Style(
								style.FontSize(12), style.SingleLine(true),
								s.palStyle(func(p palette) style.Attr {
									if activeFn() {
										return style.Of(style.FontWeight(600), style.TextColor(p.Text))
									}
									return style.Of(style.FontWeight(500), style.TextColor(p.TextMuted))
								}),
							)
						}).OnClick(onClick)
					}

					writeLbl := func() string {
						_ = s.rxInit().language.Get()
						return s.trPair("Write", "编写")
					}
					renderTab("issue-compose-write", writeLbl, func() bool { return !preview() }, func() {
						if g.issueCommentPreview {
							g.issueCommentPreview = false
							pv.bumpGH()
						}
					})
					renderTab("issue-compose-prev", s.trSig("Preview"), preview, func() {
						if !g.issueCommentPreview {
							g.issueCommentPreview = true
							pv.bumpGH()
						}
					})
					ui.Spacer()
					ui.Box().Style(style.Padding(0, 2, 6, 0), style.NoShrink(true)).Children(func() {
						ui.Text(func() string { return "Markdown · " + shortcut("↵") }).Style(style.FontSize(10.5), style.SingleLine(true), s.workspaceCodeStyle())
					})
				})

				// Seamless Write textarea or Preview markdown body
				ui.Column().Key("issue-comp-body-host").Style(style.Width(style.Fill), style.MinWidth(0)).Children(func() {
					ui.Show(preview, func() {
						ui.Box().Style(style.Width(style.Fill), style.MinWidth(0), style.MinHeight(62), style.Padding(10, 12)).Children(func() {
							ui.Show(func() bool { return strings.TrimSpace(draft.Get()) != "" }, func() {
								workspaceMarkdown(s, t, fmt.Sprintf("issue-draft-prev-%d", num), draft, t.Worktree, 12.5, 1.56)
							}, func() {
								ui.Text(s.trSig("Nothing to preview")).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
							})
						})
					}, func() {
						ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(2, 2, 0, 2)).Children(func() {
							glassFieldTextArea(s.pal, draft, field.TextAreaProps{
								Placeholder: ui.Untrack(s.trSig("Add a comment…")),
								Variant:     field.InputBorderless,
								MinRows:     2,
								MaxRows:     6,
							}).OnChange(onChange).OnTextKey(githubSubmitShortcut(enabled, loading, submit)).Label(s.trSig("Comment"))
						})
					})
				})

				// Footer bar: Close/Reopen Issue + primary Comment CTA (matching GitHub's exact bottom bar)
				ui.Row().Style(
					style.Width(style.Fill), style.MinWidth(0), style.Padding(7, 10, 8, 10), style.Gap(8),
					style.Align(style.Center), style.BorderWidth(1, 0, 0, 0),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.65) })),
				).Children(func() {
					ui.Spacer()
					stateBtnLbl := func() string {
						if closedFn() {
							return s.trSig("Reopen Issue")()
						}
						return s.trSig("Close Issue")()
					}
					stateBtn := ui.ButtonBase().Key("issue-composer-state-btn").Label(stateBtnLbl).Disabled(actionBusy).Style(
						style.Height(28), style.Padding(0, 10), style.Gap(5), style.Radius(radiusControl),
						style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(
								style.Background(p.Surface.Alpha(0.75)),
								style.BorderColor(p.Border.Alpha(0.85)),
								style.Hover(style.Background(p.SurfaceHover), style.BorderColor(p.BorderStrong)),
								p.TransitionAttr,
							)
						}),
					)
					stateBtn.Children(func() {
						ui.Icon(func() *ui.SVG {
							if closedFn() {
								if ic := ghIssueOpenedIcon(); ic != nil {
									return ic
								}
								return kubai.CircleAlert()
							}
							return kubai.CircleCheck()
						}).Style(style.FontSize(12.5), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
							if closedFn() {
								return p.Success
							}
							if p.Dark {
								return style.Hex("#A371F7")
							}
							return style.Hex("#8250DF")
						})))
						ui.Text(stateBtnLbl).Style(style.FontSize(11.5), style.FontWeight(560), style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
					}).OnClick(func() {
						if closedFn() {
							s.setGitHubIssueState(t.ID, pv, num, "reopen")
							return
						}
						s.ask(fmt.Sprintf("%s #%d?", s.tr("Close Issue"), num), func() {
							s.setGitHubIssueState(t.ID, pv, num, "close")
						})
					})
					s.ghComposerSubmitBtn("issue-comment-submit", s.trSig("Comment"), enabled, loading, submit)
				})
			})
		})
	})
}

func (s *desktop) issueDetailView(t domain.Thread, pv *panelView, nav *paneNavController, num int) {
	g := &pv.gh
	detail := ui.NewMemo(ghValue(pv, func(g *ghPanelState) *app.GitHubIssueDetail {
		if g.issueDetail != nil && g.issueDetail.Number == num {
			return g.issueDetail
		}
		return nil
	}))
	ready := func() bool { return detail.Get() != nil }
	loading := ghValue(pv, func(g *ghPanelState) bool { return g.issueDetailLoading })
	refresh := func() { s.loadGitHubIssueDetail(t.ID, num, false) }
	title := ghValue(pv, func(g *ghPanelState) string {
		if d := detail.Get(); d != nil {
			return d.Title
		}
		for _, issue := range g.issueList {
			if issue.Number == num {
				return issue.Title
			}
		}
		return ""
	})
	s.githubDetailHeader("issue", t, num, nav, title, func() {
		g.issueSelected, g.issueMoreMenuOpen = 0, false
		pv.bumpGH()
	}, func() {
		ui.Spacer()
		utils := ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true))
		workspaceNavBody(utils, nav, false)
		utils.Children(func() {
			ui.Show(ready, func() {
				lobeBtn(s.pal, "issue-work-agent", s.trSig("Work on Issue"), btnOpts{Variant: action.Primary, Size: ltheme.Small, Icon: kubai.Sparkles()}).OnClick(func() {
					if d := detail.Peek(); d != nil {
						s.dispatchPromptToSession(t.ID, buildIssueWorkPrompt(*d), fmt.Sprintf("已将 Issue #%d 派发给当前会话 Agent 处理", num))
					}
				})
			})
			ui.Show(func() bool { return detail.Get() != nil && detail.Get().URL != "" }, func() {
				s.ghGhostIconBtn("issue-open-url", s.trSig("Open on GitHub"), kubai.ExternalLink(), func() bool { return false }, func() bool { return false }).
					OnClick(func() {
						if d := detail.Peek(); d != nil {
							s.openFolderInOS(d.URL)
						}
					})
			})
			s.ghGhostIconBtn("issue-detail-refresh", s.trSig("Refresh"), kubai.RefreshCw(), func() bool { return false }, loading).OnClick(refresh)
			ui.Show(ready, func() {
				open := ui.NewSignal(false)
				ui.Watch(open.Get, func(value, _ bool) {
					if g.issueMoreMenuOpen != value {
						g.issueMoreMenuOpen = value
						pv.bumpGH()
					}
				})
				s.githubMoreMenu("issue-more", open, func() []overlay.MenuItem {
					if d := detail.Get(); d != nil && d.State == "closed" {
						return []overlay.MenuItem{{Key: "reopen", Label: s.trSig("Reopen Issue")(), Icon: kubai.CircleAlert()}}
					}
					return []overlay.MenuItem{{Key: "close", Label: s.trSig("Close Issue")(), Icon: kubai.X(), Danger: true}}
				}, func(action string) {
					run := func() { s.setGitHubIssueState(t.ID, pv, num, action) }
					if action == "close" {
						s.ask(fmt.Sprintf("%s #%d?", s.tr("Close Issue"), num), run)
					} else {
						run()
					}
				})
			})
		})
	}, func() {
		meta := ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(7), style.Padding(0, 0, 10, 0))
		workspaceNavBody(meta, nav, false)
		meta.Children(func() {
			ui.DynamicOn(detail.Get, func(d *app.GitHubIssueDetail) {
				if d == nil {
					return
				}
				// Row 1: GitHub State Pill + "author opened this issue X ago · N comments"
				ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(8), style.Wrap(true), style.Align(style.Center)).Children(func() {
					s.renderIssueStatePill(d.State, d.StateReason)
					ui.Row().Style(style.Gap(4), style.Wrap(true), style.Align(style.Center), style.Grow(1), style.MinWidth(0)).Children(func() {
						ui.Text(firstNonEmptyUI(d.Author, "ghost")).Style(
							style.FontSize(12), style.FontWeight(620), style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						ui.Text(func() string {
							_ = s.rxInit().language.Get()
							rel := ghRelativeTime(d.CreatedAt, s.isZH())
							cnt := len(d.Comments)
							if s.isZH() {
								if rel != "" {
									return fmt.Sprintf("开启于 %s · %d 条评论", rel, cnt)
								}
								return fmt.Sprintf("%d 条评论", cnt)
							}
							noun := "comments"
							if cnt == 1 {
								noun = "comment"
							}
							if rel != "" {
								return fmt.Sprintf("opened this issue %s · %d %s", rel, cnt, noun)
							}
							return fmt.Sprintf("%d %s", cnt, noun)
						}).Style(
							style.FontSize(11.5), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
					})
				})

				// Row 2: Colored Labels, Assignees with mini avatars, Milestone (only when present)
				hasMetaChips := len(d.Labels) > 0 || len(d.LabelDetails) > 0 || len(d.Assignees) > 0 || d.Milestone != ""
				if hasMetaChips {
					ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(6), style.Wrap(true), style.Align(style.Center)).Children(func() {
						s.githubColoredLabels(d.Labels, d.LabelDetails)
						for _, assignee := range d.Assignees {
							who := assignee
							ui.Row().Style(
								style.Height(22), style.Padding(0, 7, 0, 3), style.Gap(5), style.Radius(radiusPill),
								style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
								s.palStyle(func(p palette) style.Attr {
									return style.Of(style.Background(p.Surface.Alpha(0.75)), style.BorderColor(p.BorderSubtle.Alpha(0.85)))
								}),
							).Children(func() {
								s.githubAvatar(fmt.Sprintf("issue-%d-asgn-%s", num, who), who, 16)
								ui.Text(who).Style(style.FontSize(10.5), style.FontWeight(540), style.SingleLine(true),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
							})
						}
						if d.Milestone != "" {
							s.workspaceStatusChip(func() string { return d.Milestone }, func(p palette) (style.Color, style.Color) { return p.AccentSurface, p.Accent })
						}
					})
				}
			})
		})
	})
	s.githubDetailBody("issue", num, nav, ready, loading, "Loading issue…", "Unable to load issue", kubai.CircleAlert(), refresh, func() {
		ui.Column().Style(style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip)).Children(func() {
			s.githubDetailScroll(fmt.Sprintf("issue-detail-scroll-%d", num), style.Padding(16, 18, 22, 16), func() {
				ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(0)).Children(func() {
					ui.DynamicOn(detail.Get, func(d *app.GitHubIssueDetail) {
						if d == nil {
							return
						}
						closed := strings.EqualFold(d.State, "closed")
						s.githubIssueTimelineCard(
							fmt.Sprintf("issue-%d-op", num),
							d.Author,
							"",
							true,
							true,
							d.CreatedAt,
							d.Reactions,
							func() {
								s.githubDescription(t, fmt.Sprintf("issue-body-md-%d", num), func() string { return d.Body })
							},
							true,
						)

						for _, cm := range d.Comments {
							comment := cm
							isIssueAuthor := comment.Author != "" && strings.EqualFold(comment.Author, d.Author)
							s.githubIssueTimelineCard(
								fmt.Sprintf("issue-%d-comment-%s", num, githubCommentKey(comment)),
								comment.Author,
								comment.AuthorAssociation,
								false,
								isIssueAuthor,
								comment.CreatedAt,
								comment.Reactions,
								func() {
									if strings.TrimSpace(comment.Body) != "" {
										workspaceMarkdown(s, t, fmt.Sprintf("issue-%d-comment-%s-md", num, githubCommentKey(comment)), comment.Body, t.Worktree, 12.5, 1.58)
									}
								},
								true,
							)
						}

						if closed {
							notPlanned := strings.EqualFold(strings.TrimSpace(d.StateReason), "NOT_PLANNED")
							ui.Column().Key(fmt.Sprintf("issue-%d-closed-event", num)).Style(style.Width(style.Fill), style.MinWidth(0)).Children(func() {
								ui.Row().Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(0, 0, 0, 45), style.Gap(8), style.Align(style.Center)).Children(func() {
									ui.Box().Style(
										style.Width(24), style.Height(24), style.Radius(12), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
										s.palStyle(func(p palette) style.Attr {
											if notPlanned {
												return style.Of(style.Background(style.Hex("#6E7781")))
											}
											if p.Dark {
												return style.Of(style.Background(style.Hex("#8957E5")))
											}
											return style.Of(style.Background(style.Hex("#8250DF")))
										}),
									).Children(func() {
										ic := kubai.CircleCheck()
										if notPlanned {
											ic = kubai.CircleSlash()
										}
										ui.Icon(ic).Style(style.FontSize(13), style.TextColor(style.Hex("#FFFFFF")))
									})
									ui.Text(func() string {
										_ = s.rxInit().language.Get()
										lbl := s.tr("Closed as completed")
										if notPlanned {
											lbl = s.tr("Closed as not planned")
										}
										if !d.ClosedAt.IsZero() {
											if rel := ghRelativeTime(d.ClosedAt, s.isZH()); rel != "" {
												return lbl + " · " + rel
											}
										}
										return lbl
									}).Style(style.FontSize(12), style.FontWeight(540), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
								})
								ui.Row().Style(style.Width(style.Fill), style.Height(14), style.Padding(0, 0, 0, 56)).Children(func() {
									ui.Box().Style(style.Width(2), style.Height(style.Fill),
										style.Background(s.palColor(func(p palette) style.Color { return p.Border.Alpha(0.8) })))
								})
							})
						}

						// Subtle GitHub timeline end horizontal rule connected cleanly to the vertical rail
						ui.Box().Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(0, 0, 0, 42)).Children(func() {
							ui.Box().Style(style.Width(style.Fill), style.Height(2), style.Radius(1),
								style.Background(s.palColor(func(p palette) style.Color { return p.Border.Alpha(0.75) })))
						})
					})
				})
			})
			s.issueComposerDock(t, pv, num, detail)
		})
	})
}

func prStateColor(p palette, state string, draft bool) style.Color {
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

func (s *desktop) renderPRStateBadge(state string, draft bool) {
	label := "Open"
	background := func(p palette) style.Color { return p.SuccessSurface }
	switch {
	case strings.EqualFold(state, "MERGED"):
		label, background = "Merged", func(p palette) style.Color { return p.AccentSurface }
	case strings.EqualFold(state, "CLOSED"):
		label, background = "Closed", func(p palette) style.Color { return p.DangerSurface }
	case draft:
		label, background = "Draft", func(p palette) style.Color { return p.Surface }
	}
	s.workspaceStatusChip(s.trSig(label), func(p palette) (style.Color, style.Color) {
		return background(p), prStateColor(p, state, draft && label == "Draft")
	})
}

func (s *desktop) renderReviewDecisionChip(decision string) {
	switch strings.ToUpper(decision) {
	case "APPROVED":
		s.workspaceStatusChip(s.trSig("Approved"), func(p palette) (style.Color, style.Color) { return p.SuccessSurface, p.Success })
	case "CHANGES_REQUESTED":
		s.workspaceStatusChip(s.trSig("Changes requested"), func(p palette) (style.Color, style.Color) { return p.DangerSurface, p.Danger })
	case "REVIEW_REQUIRED":
		s.workspaceStatusChip(s.trSig("Review required"), func(p palette) (style.Color, style.Color) { return p.WarningSurface, p.Warning })
	case "COMMENTED":
		s.workspaceStatusChip(s.trSig("Comment"), func(p palette) (style.Color, style.Color) { return p.Surface, p.TextMuted })
	}
}

func (s *desktop) renderPRCheckSummaryPill(pr app.GitHubPRSummary) {
	total := pr.CheckPassCount + pr.CheckFailCount + pr.CheckPendingCount
	if total == 0 {
		return
	}
	icon, count := kubai.CircleCheck(), pr.CheckPassCount
	colors := func(p palette) (style.Color, style.Color) { return p.SuccessSurface, p.Success }
	switch pr.CheckSummary {
	case "fail":
		icon, count = kubai.CircleAlert(), pr.CheckFailCount
		colors = func(p palette) (style.Color, style.Color) { return p.DangerSurface, p.Danger }
	case "pending":
		icon = kubai.Clock()
		colors = func(p palette) (style.Color, style.Color) { return p.WarningSurface, p.Warning }
	}
	ui.Row().Style(style.Gap(3.5), style.Padding(1.5, 6), style.Radius(radiusPill), style.Align(style.Center), style.NoShrink(true), s.palStyle(func(p palette) style.Attr {
		bg, fg := colors(p)
		return style.Of(style.Background(bg.Alpha(0.88)), style.TextColor(fg), style.Font(p.CodeFont))
	})).Children(func() {
		ui.Icon(icon).Style(style.FontSize(10))
		ui.Textf("%d/%d", count, total).Style(style.FontFeatures("tnum"), style.FontSize(10), style.FontWeight(620), style.SingleLine(true))
	})
}
