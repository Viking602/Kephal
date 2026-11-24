package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"akivli/internal/domain"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
)

func sidebarRowTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return p.Transition
	}
	if reduceMotion {
		return ui.ElementTransition{Duration: 120 * time.Millisecond, Colors: true}
	}
	return ui.ElementTransition{
		Duration:     240 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 160 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Position:     true,
		Size:         true,
		Colors:       true,
		Shadows:      true,
		Enter:        &ui.Motion{Opacity: 0, Y: -6, Scale: 0.985},
		Exit:         &ui.Motion{Opacity: 0, Y: -4, Scale: 0.985},
	}
}

func sidebarGroupHeaderTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return p.Transition
	}
	if reduceMotion {
		return ui.ElementTransition{Duration: 120 * time.Millisecond, Colors: true}
	}
	return ui.ElementTransition{
		Duration:     240 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 150 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Position:     true,
		Colors:       true,
		Enter:        &ui.Motion{Opacity: 0, Y: -4},
		Exit:         &ui.Motion{Opacity: 0, Y: -4},
	}
}

func sidebarTileTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return p.Transition
	}
	if reduceMotion {
		return ui.ElementTransition{Duration: 120 * time.Millisecond, Colors: true}
	}
	return ui.ElementTransition{
		Duration: 240 * time.Millisecond,
		Ease:     motion.SoftEase,
		Position: true,
		Size:     true,
		Colors:   true,
	}
}

func sidebarCrossfadeTransition(p palette, reduceMotion bool, scale, dy float32) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return p.Transition
	}
	if reduceMotion {
		return ui.ElementTransition{
			Duration:     140 * time.Millisecond,
			ExitDuration: 120 * time.Millisecond,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     200 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 150 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Enter:        &ui.Motion{Opacity: 0, Y: dy, Scale: scale},
		Exit:         &ui.Motion{Opacity: 0, Y: -dy, Scale: scale},
	}
}

func sidebarProgressTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration:     220 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 170 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Enter:        &ui.Motion{Opacity: 0, Collapse: true},
		Exit:         &ui.Motion{Opacity: 0, Collapse: true},
	}
}

// nebulaSidebar renders the Nebula Glass sidebar exactly as the approved
// C-picker-v10 workbench mock (04/05-workbench): a floating glass card with
// wordmark + nav, a gradient 「新建会话 Ctrl N」 button, a full-width
// 「搜索会话或命令… Ctrl K」 field, 项目 chips, 会话 · N with 仅看运行中,
// tile-style session rows with a state badge, 已收尾 docked at the bottom
// (collapsed by default) and a two-icon footer (appearance, settings).
func (s *desktop) nebulaSidebar(c *ui.Context, p palette, openNewSession func()) {
	bar := c.TitleBar()
	outerLeft := float32(8)
	outerRight := float32(8)
	outerBottom := float32(8)
	cardRadius := float32(14)
	outerTop := float32(8)
	if bar.Left > 0 {
		// Center the card's top-left corner arc at (8+14, 7+14) = (22, 21),
		// concentric with macOS TrafficLightPosition (16, 15) + 6px dot radius.
		outerTop = 7
	}
	if p.Spring {
		// FireFly seamless full-bleed frosted sidebar
		// directly meeting the open ivory canvas with a single antique-gold hairline.
		outerLeft, outerRight, outerBottom, cardRadius = 0, 0, 0, 0
		outerTop = 0
	}
	cardLeftInset := outerLeft + 1
	cardTopInset := outerTop + 1

	leftPad := float32(14)
	rightPad := float32(10)
	headerH := float32(44)
	if p.Spring {
		headerH = 47
	}
	headerPadTop := float32(0)
	headerPadBottom := float32(0)
	if bar.Left > 0 {
		// Keep native macOS traffic lights untouched while centering the brand mark,
		// wordmark, and nav buttons on the exact traffic-light axis (bar.Height / 2),
		// and landing the "New session" CTA right on the 48px right-header horizon.
		const contentH = float32(24)
		axisY := float32(21)
		if bar.Height > 0 {
			axisY = bar.Height / 2
		}
		headerH = 36
		headerPadTop = max(float32(0), axisY-cardTopInset-contentH/2)
		headerPadBottom = max(float32(0), headerH-contentH-headerPadTop)
		leftPad = max(leftPad, bar.Left-cardLeftInset+12)
	}

	cardBorder := ui.Hex("#FFFFFF").Alpha(0.11)
	if !p.Dark {
		cardBorder = ui.Hex("#4C3896").Alpha(0.095)
	}

	ui.Box(c).Fill().MinHeight(0).Padding(outerTop, outerRight, outerBottom, outerLeft).Children(func() {
		card := ui.Column(c).Fill().MinHeight(0).Clip().Background(p.Sidebar)
		if p.Spring {
			card.BorderWidth(0, 1, 0, 0).BorderColor(p.SidebarBorder)
		} else {
			card.Radius(cardRadius).Border(1, cardBorder)
			if p.Dark {
				card.Shadow(0, 18, 48, 0, ui.Hex("#000000").Alpha(0.40))
			} else {
				card.Shadow(0, 12, 32, 0, ui.Hex("#6D28D9").Alpha(0.085))
			}
		}
		card.Children(func() {
			// ── Top: Escape Orbit brand mark + native wordmark + nav ──
			ui.Row(c).Height(headerH).Padding(headerPadTop, rightPad, headerPadBottom, leftPad).Gap(4).AlignItems(ui.Center).Shrink(0).DragWindow().Children(func() {
				akiviliSidebarBrand(c, p)
				ui.Spacer(c)
				ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
					navBtn := func(key, title string, icon *ui.SVG, disabled bool, onClick func()) {
						if bar.Left > 0 {
							b := ui.ButtonBase(c.Key(key)).Label(title).Size(22, 22).Radius(6).Center().
								Disabled(disabled).Transition(p.Transition)
							fg := p.TextMuted
							if disabled {
								fg = p.IconMuted
								if p.Dark {
									b.Opacity(0.55)
								} else {
									b.Opacity(0.48)
								}
								b.Cursor(ui.CursorNotAllowed)
							} else {
								b.Cursor(ui.CursorPointer)
								if b.Hovered() {
									fg = p.Text
									b.Background(p.SurfaceHover)
								}
							}
							b.Children(func() { ui.Icon(c, icon).FontSize(13.5).TextColor(fg) }).OnClick(onClick)
							overlay.Tooltip(c, b, title, overlay.TooltipProps{})
							return
						}
						sidebarIconBtn(c, p, key, title, "", icon, false, disabled).OnClick(onClick)
					}
					navBtn("nav-back", s.tr("Back"), lucide.ChevronLeft(), !s.canNavBack(), s.navBack)
					navBtn("nav-forward", s.tr("Forward"), lucide.ChevronRight(), !s.canNavForward(), s.navForward)
				})
			})

			// ── New session + search ──
			ui.Column(c).Padding(4, 12, 4, 12).Gap(6).Shrink(0).Children(func() {
				disabled := !s.connected
				nb := ui.ButtonBase(c.Key("new-session")).Label(s.tr("New session")).FillWidth().Height(34).
					Padding(0, 8, 0, 11).Gap(8).Radius(10).AlignItems(ui.Center).Disabled(disabled).Transition(p.Transition)
				if disabled {
					nb.Opacity(0.5).Cursor(ui.CursorNotAllowed)
				} else {
					nb.Cursor(ui.CursorPointer)
				}
				hov := nb.Hovered()
				nb.Draw(func(pt *ui.Painter, r ui.Rect) {
					if p.Spring {
						a := float32(0.95)
						if hov {
							a = 1.0
						}
						pt.Shadow(r, 10, 0, 3, 14, 0, p.SendGrad[0].Alpha(0.28))
						pt.FillGradient(r, ui.LinearGradient{Angle: 135, Stops: []ui.GradientStop{
							{Color: p.SendGrad[0].Alpha(a), At: 0},
							{Color: p.SendGrad[1].Alpha(a), At: 1},
						}}, 10)
						pt.Fill(ui.Rect{X: r.X + 4, Y: r.Y + 0.5, W: max(float32(0), r.W-8), H: 1}, ui.RGBA(255, 255, 255, 0.36), 0.5)
						return
					}
					a := float32(0.80)
					if hov {
						a = 0.92
					}
					pt.Shadow(r, 10, 0, 0, 20, 0, p.SendGrad[0].Alpha(0.33))
					pt.FillGradient(r, ui.LinearGradient{Angle: 135, Stops: []ui.GradientStop{
						{Color: p.SendGrad[0].Alpha(a), At: 0}, {Color: p.SendGrad[1].Alpha(a * 0.75), At: 1},
					}}, 10)
				})
				nb.Children(func() {
					ui.Icon(c, lucide.SquarePen()).FontSize(15).TextColor(ui.Hex("#FFFFFF")).Shrink(0)
					ui.Text(c, s.tr("New session")).FontSize(13).FontWeight(620).TextColor(ui.Hex("#FFFFFF")).SingleLine().Grow(1)
					nebulaKbd(c, shortcut("N"), ui.Hex("#FFFFFF"), ui.Hex("#FFFFFF").Alpha(0.34))
				}).OnClick(openNewSession)

				searchRow := ui.Row(c).FillWidth().Height(34).Padding(0, 8, 0, 11).Gap(8).Radius(10).
					AlignItems(ui.Center).Background(p.SidebarControl).Border(1, p.Border).Transition(p.Transition)
				if searchRow.FocusWithin() {
					searchRow.Background(p.Surface).BorderColor(p.Accent.Alpha(0.60)).Shadow(0, 0, 0, 3, p.Accent.Alpha(0.16))
				} else if searchRow.Hovered() {
					searchRow.BorderColor(p.BorderStrong)
				}
				searchRow.Children(func() {
					ui.Icon(c, lucide.Search()).FontSize(14).TextColor(p.TextSubtle).Shrink(0)
					in := ui.TextInputBase(c.Key("search-sessions"), &s.search).
						Placeholder(s.tr("Search sessions or commands…")).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Search sessions")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					if s.searchFocus {
						s.searchFocus = false
						in.Focus()
					}
					if s.search != "" {
						clr := ui.ButtonBase(c.Key("clear-search")).Label(s.tr("Clear search")).
							Size(18, 18).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
						if clr.Hovered() {
							clr.Background(p.SurfaceHover)
						}
						clr.Children(func() { ui.Icon(c, lucide.X()).FontSize(11.5).TextColor(p.TextMuted) }).
							OnClick(func() { s.search = ""; s.searchFocus = true })
					} else {
						nebulaKbd(c, shortcut("K"), p.TextMuted, p.Border)
					}
				})
			})

			// ── 项目 chips ──
			projects := s.sortedVisibleProjects()
			ui.Row(c).Padding(12, 14, 6, 16).AlignItems(ui.Center).Shrink(0).Children(func() {
				ui.Text(c, s.tr("Projects")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Grow(1)
				addBtn := ui.ButtonBase(c.Key("add-project")).Label(s.tr("Add project")).Size(20, 20).Radius(6).Center().
					Disabled(!s.connected).Cursor(ui.CursorPointer)
				if addBtn.Hovered() {
					addBtn.Background(p.SurfaceHover)
				}
				addBtn.Children(func() { ui.Icon(c, lucide.FolderPlus()).FontSize(13).TextColor(p.TextSubtle) }).OnClick(s.pickProject)
				overlay.Tooltip(c, addBtn, s.tr("Add project"), overlay.TooltipProps{})
			})
			if len(projects) > 0 {
				// Searchable selector instead of chips: scales to any number of projects.
				ui.Row(c).Padding(0, 12, 0, 12).Shrink(0).Children(func() {
					s.sidebarProjectFilterPopover(c, p, true)
				})
			}

			query := strings.ToLower(strings.TrimSpace(s.search))
			now := c.Now()
			var activeThreads, settledThreads []domain.Thread
			if len(s.snapshot.Projects) > 0 {
				activeThreads, settledThreads = s.splitInboxThreads(query)
			}
			// Direction D (Timeline Groups): live sessions float as glass cards under 「进行中 · N」,
			// stopped sessions fall into 今天 / 昨天 / 更早 by their last activity.
			liveThreads, dayGroups := s.groupSidebarThreads(activeThreads, now)
			reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

			// ── 会话 · N + 仅看运行中 ──
			ui.Row(c).Padding(10, 12, 4, 18).AlignItems(ui.Center).Shrink(0).Children(func() {
				cntEl := ui.Text(c.Key("sb-live-count"), fmt.Sprintf("%s · %d", s.tr("In progress"), len(liveThreads))).FontSize(11).FontWeight(620).
					FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Grow(1)
				if !reduceMotion && p.Transition.Duration >= 0 {
					cntEl.ContentTransition(ui.ContentTransition{Animation: &ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut}})
				}
				ro := ui.ButtonBase(c.Key("filter-running-only")).Label(s.tr("Running only")).Height(20).Padding(0, 6).Radius(6).
					AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				fg := p.TextSubtle
				if s.filterActiveOnly {
					ro.Background(p.AccentSurface)
					fg = p.Accent
				} else if ro.Hovered() {
					ro.Background(p.SurfaceHover)
					fg = p.TextMuted
				}
				ro.Children(func() { ui.Text(c, s.tr("Running only")).FontSize(11).FontWeight(500).TextColor(fg).SingleLine() }).
					OnClick(func() { s.filterActiveOnly = !s.filterActiveOnly })
			})

			ui.Scroll(c).Grow(1).MinHeight(0).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Padding(0, 8, 10, 8).Gap(2).Children(func() {
					if len(s.snapshot.Projects) == 0 {
						ui.Column(c).Margin(6, 8).Padding(20, 14).Gap(10).Radius(12).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.BorderStrong).BorderStyle(ui.BorderDashed).Children(func() {
							ui.Text(c, s.tr("No projects yet.")).FontSize(13).FontWeight(580).TextColor(p.Text)
							ui.Text(c, s.tr("Import a local folder or Git repository to start creating sessions.")).
								FontSize(12).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)
							nebulaSecondaryButton(c, p, "sidebar-empty-add-proj", s.tr("Add project"), lucide.FolderPlus(), 28, !s.connected, s.pickProject)
						})
						return
					}
					if len(activeThreads) == 0 {
						msg := s.tr("No sessions yet")
						if query != "" || len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly {
							msg = s.tr("No matching sessions.")
						}
						ui.Box(c.Key("sb-empty-state")).FillWidth().Transition(sidebarGroupHeaderTransition(p, reduceMotion)).Children(func() {
							nebulaEmptyState(c, p, lucide.Search(), msg, "", "", nil)
						})
						return
					}
					groupTr := sidebarGroupHeaderTransition(p, reduceMotion)
					for _, th := range liveThreads {
						s.nebulaSessionRow(c, p, th, now, query)
					}
					for _, g := range dayGroups {
						if len(g.threads) == 0 {
							continue
						}
						ui.Row(c.Key("sb-group-"+g.key)).FillWidth().Height(26).Padding(8, 10, 0, 10).
							AlignItems(ui.Center).Shrink(0).Transition(groupTr).Children(func() {
							ui.Text(c, s.tr(g.label)).FontSize(11).FontWeight(620).TextColor(p.TextSubtle).SingleLine()
						})
						for _, th := range g.threads {
							s.nebulaSessionRow(c, p, th, now, query)
						}
					}
				})
			})

			// ── 已收尾 (docked bottom, collapsed by default) ──
			if len(settledThreads) > 0 {
				s.settledSection(c, p, settledThreads, query, now)
			}

			// ── Footer: appearance + settings ──
			ui.Row(c).Shrink(0).Height(42).BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder).
				Padding(0, 10).Gap(2).AlignItems(ui.Center).Justify(ui.End).Children(func() {
				themeTip := s.tr("Switch to dark mode")
				if p.Dark {
					themeTip = s.tr("Switch to light mode")
				}
				var narrowThemeBtn ui.Element
				narrowThemeBtn = sidebarIconBtn(c, p, "toggle-appearance", themeTip, "", lucide.Contrast(), false, false)
				narrowThemeBtn.OnClick(func() {
					s.toggleAppearanceFrom(c, p, narrowThemeBtn.Bounds())
				})
				sidebarIconBtn(c, p, "settings-button", s.tr("Settings"), "mod+comma", lucide.SlidersHorizontal(), false, false).
					OnClick(func() { s.openSettings(-1, "") })
			})
		})
	})
}

func nebulaKbd(c *ui.Context, label string, fg, border ui.Color) {
	ui.Row(c).Height(18).Padding(0, 5).Radius(5).AlignItems(ui.Center).Shrink(0).Border(1, border).Children(func() {
		ui.Text(c, label).Font(defaultAppFont).FontSize(10).TextColor(fg).SingleLine()
	})
}

// nebulaSessionStatus maps a thread to the Section 2.2 + Section 11 phase-aware status badge (label + hue).
func (s *desktop) nebulaSessionStatus(p palette, t domain.Thread, state domain.State) (string, ui.Color) {
	phase := s.threadOrbPhase(t, state)
	zh := s.isZH()
	if s.threadHasPendingApproval(t.ID) {
		return orbPhaseShortBadge(phaseApproval, zh), nebulaSessionStatusColor(p.Dark, "approval")
	}
	switch state {
	case domain.Running, domain.Dispatching:
		if p.Spring {
			return orbPhaseShortBadge(phase, zh), p.RunAccent
		}
		return orbPhaseShortBadge(phase, zh), nebulaSessionStatusColor(p.Dark, "running")
	case domain.Queued:
		if p.Spring {
			return s.tr("Queued"), p.RunAccent
		}
		return s.tr("Queued"), nebulaSessionStatusColor(p.Dark, "running")
	case domain.Cancelling, domain.NeedsReconcile:
		return orbPhaseShortBadge(phaseConfirm, zh), nebulaSessionStatusColor(p.Dark, "confirm")
	case domain.Failed:
		return orbPhaseShortBadge(phaseError, zh), nebulaSessionStatusColor(p.Dark, "failed")
	case domain.Interrupted:
		return orbPhaseShortBadge(phaseInterrupted, zh), nebulaSessionStatusColor(p.Dark, "approval")
	case domain.Completed:
		return s.tr("Completed"), nebulaSessionStatusColor(p.Dark, "done")
	default:
		return s.tr("Idle"), nebulaSessionStatusColor(p.Dark, "idle")
	}
}

// sidebarDayGroup buckets stopped sessions for the Direction D timeline headers.
type sidebarDayGroup struct {
	key, label string
	threads    []domain.Thread
}

// threadIsLive reports whether a session belongs in 「进行中」: the agent is working, or it
// is waiting on Ice (approval / confirmation).
func (s *desktop) threadIsLive(t domain.Thread) bool {
	state := s.threadState(t.ID)
	if state == domain.Running || state == domain.Dispatching {
		return true
	}
	phase := s.threadOrbPhase(t, state)
	return phase == phaseApproval || phase == phaseConfirm || s.threadHasPendingApproval(t.ID)
}

// groupSidebarThreads splits the active (non-settled) sessions into live cards and
// 今天 / 昨天 / 更早 groups, keeping the existing recency order inside each group.
// Sessions with no run yet count as 今天.
func (s *desktop) groupSidebarThreads(threads []domain.Thread, now time.Time) (live []domain.Thread, groups []sidebarDayGroup) {
	groups = []sidebarDayGroup{{key: "today", label: "Today"}, {key: "yesterday", label: "Yesterday"}, {key: "earlier", label: "Earlier"}}
	for _, th := range threads {
		if s.threadIsLive(th) {
			live = append(live, th)
			continue
		}
		g := &groups[sidebarDayIndex(now, s.threadActivityTime(th.ID))]
		g.threads = append(g.threads, th)
	}
	return live, groups
}

// sidebarDayIndex returns 0 for today (or no activity yet), 1 for yesterday and 2 for earlier,
// using local calendar days.
func sidebarDayIndex(now, at time.Time) int {
	if at.IsZero() {
		return 0
	}
	n, a := now.Local(), at.Local()
	y, m, d := n.Date()
	today := time.Date(y, m, d, 0, 0, 0, 0, n.Location())
	switch {
	case !a.Before(today):
		return 0
	case !a.Before(today.AddDate(0, 0, -1)):
		return 1
	default:
		return 2
	}
}

// sidebarRowTime is the right-aligned time on a stopped row: HH:MM for today and
// yesterday (the group header already says which day), a short date otherwise.
func (s *desktop) sidebarRowTime(now, at time.Time) string {
	if at.IsZero() {
		return ""
	}
	a := at.Local()
	if sidebarDayIndex(now, at) < 2 {
		return a.Format("15:04")
	}
	sameYear := a.Year() == now.Local().Year()
	if s.isZH() {
		if sameYear {
			return fmt.Sprintf("%d月%d日", int(a.Month()), a.Day())
		}
		return a.Format("2006/1/2")
	}
	if sameYear {
		return a.Format("Jan 2")
	}
	return a.Format("Jan 2, 2006")
}

func sidebarProjectColors(proj domain.Project, dark bool) (bg, fg, border ui.Color) {
	colorKey := ""
	if proj.Icon != nil {
		colorKey = proj.Icon.Color
	}
	swBg, swFg, _ := projectSwatchColors(colorKey, proj.Name, dark)
	if dark {
		return swFg.Alpha(0.15), swFg, swFg.Alpha(0.28)
	}
	return swBg.Alpha(0.86), swFg, swFg.Alpha(0.24)
}

// sidebarProjectPill renders a high-recognition, color-coded project badge pill
// (folder/custom symbol + project name) inside a dedicated full-width header row
// on sidebar session cards so multi-project sessions are unmistakable at a glance
// and never squeezed out by branch names, statuses, or live durations.
func sidebarProjectPill(c *ui.Context, p palette, proj domain.Project, compact bool) {
	name := strings.TrimSpace(proj.Name)
	if name == "" {
		return
	}
	pillBg, pillFg, pillBd := sidebarProjectColors(proj, p.Dark)
	h, rad, iconSz, fontSz := float32(19), float32(5.5), float32(10.5), float32(11.5)
	padL, padR, gap, weight := float32(5), float32(6.5), float32(4), 640
	if compact {
		h, rad, iconSz, fontSz = 17, 5, 9.5, 10.5
		padL, padR, gap, weight = 4.5, 5.5, 3.5, 620
	}
	icon := lucide.Folder()
	if proj.Icon != nil && proj.Icon.Kind == "lucide" && proj.Icon.Name != "" {
		icon = projectSymbolSVG(proj.Icon.Name)
	}
	ui.Row(c).Height(h).Padding(0, padR, 0, padL).Gap(gap).Radius(rad).
		AlignItems(ui.Center).MinWidth(0).Shrink(1).
		Background(pillBg).Border(1, pillBd).Children(func() {
		ui.Icon(c, icon).FontSize(iconSz).TextColor(pillFg.Alpha(0.92)).Shrink(0)
		ui.Text(c, name).FontSize(fontSz).FontWeight(weight).TextColor(pillFg).
			SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
	})
}

// nebulaSessionRow renders one session in the Direction D sidebar: live sessions as glass
// cards (orb tile + live status + progress), stopped sessions as flat rows with a
// brand-tinted icon square, dot + word for 失败 / 已中断 / 已排队 and a right-aligned time.
func (s *desktop) nebulaSessionRow(c *ui.Context, p palette, t domain.Thread, now time.Time, query string) {
	selected := !s.composingNew && t.ID == s.selected
	proj := s.projectFor(t.ProjectID)
	projName := strings.TrimSpace(proj.Name)
	state := s.threadState(t.ID)
	phase := s.threadOrbPhase(t, state)
	_, subs := s.threadSubagents(t)
	activity := s.threadActivityTime(t.ID)
	rawBranch := strings.TrimSpace(t.Branch)
	if rawBranch == "" {
		rawBranch = strings.TrimSpace(proj.Branch)
	}
	branchName := displayThreadBranch(t, proj)
	where := branchName
	if where == "" && projName == "" {
		where = s.tr("Local folder")
	}
	label, hue := s.nebulaSessionStatus(p, t, state)
	spec := agentColors(t.Runtime, p.Dark)
	running := state == domain.Running || state == domain.Dispatching
	live := s.threadIsLive(t)
	// Waiting on Ice (approval / confirmation) reads as paused: no spinning arc, no progress sweep.
	waiting := phase == phaseApproval || phase == phaseConfirm || s.threadHasPendingApproval(t.ID)
	working := running && !waiting
	canSettle := !running && state != domain.Cancelling && state != domain.NeedsReconcile && state != domain.Queued
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	actionClicked := false
	chrome := resolveAtelierChrome(p)
	row := ui.ButtonBase(c.Key(t.ID)).Label(t.Title).FillWidth().Radius(10.5).
		AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
		Transition(sidebarRowTransition(p, reduceMotion))
	moreOpen := ui.Local(row, "sb-more-open", func() bool { return false })
	hovered := row.Hovered() || *moreOpen
	if live {
		border := p.Border
		if selected {
			border = p.AccentFill.Alpha(0.34)
		}
		shadowCol := spec.Acc2.Alpha(0.45)
		if !p.Dark {
			shadowCol = p.Shadow.Alpha(0.35)
		}
		row.Padding(8, 10, 8, 11).Margin(0, 0, 4, 0).Background(p.SurfaceRaised).Border(1, border).
			Shadow(0, 4, 14, -6, shadowCol)
		if hovered && !selected {
			row.Background(p.SurfaceRaised.Alpha(1))
		}
	} else {
		row.Padding(7, 10, 7, 11).Margin(0, 0, 0, 0)
		switch {
		case selected:
			selBd := p.AccentFill.Alpha(0.28)
			if p.Dark {
				selBd = p.AccentFill.Alpha(0.34)
			}
			row.Background(p.SidebarRowSelected).Border(1, selBd).
				Shadow(0, 2, 8, 0, p.Shadow.Alpha(0.26))
		case hovered:
			row.Background(p.SidebarRowHover).Border(1, ui.Transparent)
		default:
			row.Background(ui.Transparent).Border(1, ui.Transparent)
		}
	}
	if selected {
		// Inset signature vertical gradient ribbon cleanly inside the card corner arc for every theme.
		rib := chrome.RibbonGrad
		row.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			barH := max(float32(0), r.H-18)
			if barH <= 0 {
				return
			}
			pt.FillGradient(ui.Rect{X: r.X + 2.5, Y: r.Y + 9, W: 2.5, H: barH}, ui.LinearGradient{
				Angle: 180,
				Stops: []ui.GradientStop{
					{Color: rib[0], At: 0},
					{Color: rib[1], At: 0.58},
					{Color: rib[2], At: 1},
				},
			}, 1.25)
		})
	}

	title := func(weight int, fg ui.Color) {
		if query != "" {
			ui.Box(c).Grow(1).MinWidth(0).Children(func() {
				renderHighlightedLabel(c, p, t.Title, query, 13, weight, fg)
			})
			return
		}
		ui.Text(c, t.Title).FontSize(13).FontWeight(weight).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
	}
	// Hover (or an open 更多 menu) swaps the time for 收尾 + 更多 inside a fixed 20px slot (0px height jump).
	trailing := func(timeText string, timeColor ui.Color) {
		if hovered {
			ui.Row(c).Gap(1).AlignItems(ui.Center).Shrink(0).Margin(0, -2, 0, 0).Children(func() {
				if canSettle {
					settleBtn := ui.ButtonBase(c.Key("settle-"+t.ID)).Label(s.tr("Settle session")).
						Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if settleBtn.Hovered() {
						settleBtn.Background(p.SurfaceHover)
					}
					settleBtn.Children(func() { ui.Icon(c, lucide.Archive()).FontSize(12.5).TextColor(p.TextMuted) })
					overlay.Tooltip(c, settleBtn, s.tr("Settle session"), overlay.TooltipProps{})
					if settleBtn.Clicked() {
						actionClicked = true
						s.setSettled(t.ID, true)
					}
				}
				key := liquidDropdownMenu(c, "more-menu-"+t.ID, moreOpen, s.threadMenuItems(t, rawBranch, false), p, s.themeWave.active, func(tr ui.Element) {
					tr.Label(s.tr("More actions")).Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if tr.Hovered() || *moreOpen {
						tr.Background(p.SurfaceHover)
					}
					if tr.Clicked() {
						actionClicked = true
					}
					tr.Children(func() { ui.Icon(c, lucide.Ellipsis()).FontSize(12.5).TextColor(p.TextMuted) })
				})
				if key != "" {
					actionClicked = true
					s.handleThreadMenu(c, key, t, rawBranch, false)
				}
			})
			return
		}
		if timeText != "" {
			ui.Text(c, timeText).FontSize(11).FontFeatures("tnum").TextColor(timeColor).SingleLine().Shrink(0)
		}
	}
	liveTimeText := func() string {
		lt := s.formatRelativeTime(now, activity)
		if ar, ok := s.active(t.ID); ok {
			if el, ok := liveRunElapsed(c, ar); ok {
				lt = formatWorkDuration(el, s.isZH(), true)
			}
		}
		return lt
	}
	extras := func() {
		if len(subs) > 0 {
			stackedSubagentLogos(c, p, "sb-subs-"+t.ID, subs, 13, 3)
		}
		if t.TaskID != "" {
			ui.Text(c, s.tr("Task")).FontSize(10).FontWeight(580).TextColor(p.Accent).
				Padding(0, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
		}
	}

	tileTr := sidebarTileTransition(p, reduceMotion)
	iconFadeTr := sidebarCrossfadeTransition(p, reduceMotion, 0.82, 0)
	subFadeTr := sidebarCrossfadeTransition(p, reduceMotion, 1, 3)
	progTr := sidebarProgressTransition(p, reduceMotion)
	showBranch := where != "" && where != projName

	row.Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Gap(0).Children(func() {
			// Band 1: Dedicated full-width Project Pill header + right-aligned timing / hover actions.
			// Gives the project maximum visibility and guarantees it is never squeezed by branch,
			// run status, subagent logos, or task badges.
			if projName != "" {
				hdrBotGap := float32(4)
				if live {
					hdrBotGap = 5
				}
				ui.Row(c.Key("sb-proj-hdr-"+t.ID)).FillWidth().Height(20).Gap(6).AlignItems(ui.Center).
					Margin(0, 0, hdrBotGap, 0).Children(func() {
					ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Children(func() {
						sidebarProjectPill(c, p, proj, false)
					})
					if live {
						if hovered {
							trailing("", p.TextSubtle)
						} else if lt := liveTimeText(); lt != "" {
							ui.Text(c.Key("sb-dur-"+t.ID), lt).FontSize(11).FontWeight(580).FontFeatures("tnum").
								TextColor(hue).SingleLine().Shrink(0)
						}
					} else {
						trailing(s.sidebarRowTime(now, activity), p.TextSubtle.Alpha(0.80))
					}
				})
			}

			// Band 2: Persistent Agent tile + full-width Title & secondary branch/status metadata.
			ui.Row(c).FillWidth().Gap(9).AlignItems(ui.Center).Children(func() {
				// Persistent icon tile smoothly morphs 30×30 live orb tile <-> 26×26 stopped brand square.
				tile := ui.Box(c.Key("sb-tile-" + t.ID)).Center().Shrink(0).Transition(tileTr)
				if live {
					tile.Size(30, 30).Radius(10).Margin(0, 0).
						Background(spec.Acc.Alpha(0.13)).Border(1, spec.Acc.Alpha(0.27))
					if working {
						tile.DrawOver(func(pt *ui.Painter, r ui.Rect) {
							var rot float64
							if !reduceMotion {
								pt.AnimationFrameRate(24)
								rot = float64(pt.Now().UnixMilli()%1600) / 1600.0 * 2 * math.Pi
							}
							cx, cy := r.X+r.W/2, r.Y+r.H/2
							rad := r.W/2 + 1.5
							paintOrbArc(pt, cx, cy, rad, rad, float32(rot), float32(math.Pi*1.15), 2.0, p.RunAccent)
							paintOrbArc(pt, cx, cy, rad, rad, float32(rot+math.Pi*1.15), float32(math.Pi*0.85), 2.0, p.Primary.Alpha(0.75))
						})
					}
				} else {
					tileBg := spec.Acc2.Alpha(0.09)
					tileBd := ui.Transparent
					if p.Spring && !p.Dark {
						tileBg = p.Surface.Mix(spec.Acc2, 0.08)
						tileBd = p.BorderSubtle
					} else if p.Spring && p.Dark {
						tileBg = ui.RGBA(255, 255, 255, 0.06).Mix(spec.Acc2, 0.10)
						tileBd = ui.RGBA(255, 255, 255, 0.07)
					}
					tile.Size(26, 26).Radius(8).Margin(0, 2).
						Background(tileBg).Border(1, tileBd)
				}
				tile.Children(func() {
					if live {
						ui.Box(c.Key("sb-orb-wrap-" + t.ID)).Center().Transition(iconFadeTr).Children(func() {
							agentOrb(c, "card-orb-"+t.ID, t.Runtime, phase, 26, running, agentOrbOpts{
								Effort:       s.effectiveThreadEffort(t),
								Dark:         p.Dark,
								ReduceMotion: reduceMotion,
								DisableAura:  true,
								StartMark:    true,
							}, ui.Element{}, 0, 0)
						})
					} else {
						ui.Box(c.Key("sb-logo-wrap-" + t.ID)).Center().Transition(iconFadeTr).Children(func() {
							if hasBrandLogo(t.Runtime) {
								runtimeLogoTinted(c, t.Runtime, 13, spec.LogoMono)
								return
							}
							name := runtimeName(t.Runtime)
							if name == "" {
								name = t.Runtime
							}
							ui.Text(c, monogramLetters(name)).FontSize(10).FontWeight(750).TextColor(spec.Acc).SingleLine()
						})
					}
				})

				// Persistent text column: title stays rock-steady while subtitle crossfades live <-> stopped.
				textGap := float32(1.5)
				if live {
					textGap = 2.5
				}
				ui.Column(c.Key("sb-text-" + t.ID)).Grow(1).MinWidth(0).Gap(textGap).Children(func() {
					if live {
						ui.Row(c).FillWidth().Height(18).Gap(6).AlignItems(ui.Center).Children(func() {
							title(620, p.Text)
							if projName == "" {
								if hovered {
									trailing("", p.TextSubtle)
								} else if lt := liveTimeText(); lt != "" {
									ui.Text(c.Key("sb-dur-"+t.ID), lt).FontSize(11).FontWeight(580).FontFeatures("tnum").
										TextColor(hue).SingleLine().Shrink(0)
								}
							}
						})
						ui.Row(c.Key("sb-sub-live-" + t.ID)).FillWidth().Gap(4.5).AlignItems(ui.Center).Transition(subFadeTr).Children(func() {
							ui.Text(c, label).FontSize(11).FontWeight(620).TextColor(hue).SingleLine().Shrink(0)
							if showBranch {
								ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle.Alpha(0.55)).SingleLine().Shrink(0)
								ui.Row(c).Gap(3).AlignItems(ui.Center).MinWidth(0).Shrink(1).Children(func() {
									ui.Icon(c, lucide.GitBranch()).FontSize(10).TextColor(p.TextSubtle.Alpha(0.70)).Shrink(0)
									ui.Text(c, where).FontSize(11).TextColor(p.TextSubtle.Alpha(0.84)).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
								})
							}
							ui.Spacer(c)
							extras()
						})
					} else {
						ui.Row(c).FillWidth().Height(19).Gap(6).AlignItems(ui.Center).Children(func() {
							weight, fg := 520, p.Text.Alpha(0.90)
							if selected {
								weight, fg = 620, p.Text
							}
							title(weight, fg)
							if projName == "" {
								trailing(s.sidebarRowTime(now, activity), p.TextSubtle.Alpha(0.78))
							}
						})
						hasStatus := state == domain.Failed || state == domain.Interrupted || state == domain.Queued
						if hasStatus || showBranch || len(subs) > 0 || t.TaskID != "" {
							ui.Row(c.Key("sb-sub-stop-" + t.ID)).FillWidth().Gap(4.5).AlignItems(ui.Center).Transition(subFadeTr).Children(func() {
								if hasStatus {
									wordCol := p.TextSubtle
									if state == domain.Failed {
										wordCol = hue
									}
									ui.Box(c).Size(6, 6).Radius(3).Shrink(0).Background(wordCol)
									word := label
									if state == domain.Failed {
										word = s.tr("Failed")
									}
									ui.Text(c, word).FontSize(11).FontWeight(560).TextColor(wordCol).SingleLine().Shrink(0)
									if showBranch {
										ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle.Alpha(0.55)).SingleLine().Shrink(0)
									}
								}
								if showBranch {
									ui.Row(c).Gap(3).AlignItems(ui.Center).MinWidth(0).Shrink(1).Children(func() {
										ui.Icon(c, lucide.GitBranch()).FontSize(10).TextColor(p.TextSubtle.Alpha(0.70)).Shrink(0)
										ui.Text(c, where).FontSize(11).TextColor(p.TextSubtle.Alpha(0.84)).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
									})
								}
								ui.Spacer(c)
								extras()
							})
						}
					}
				})
			})

			if live && working {
				// 2px progress track under the text column; smoothly expands/collapses on state transition.
				ui.Row(c.Key("sb-prog-wrap-"+t.ID)).FillWidth().Padding(7, 0, 0, 39).Transition(progTr).Children(func() {
					ui.Box(c.Key("sb-prog-" + t.ID)).Grow(1).Height(2).Radius(1).
						Background(p.BorderSubtle).Draw(func(pt *ui.Painter, r ui.Rect) {
						w := r.W * 0.46
						x := r.X
						if !reduceMotion {
							pt.AnimationFrameRate(24)
							k := float32(pt.Now().UnixMilli()%2400) / 2400
							x = r.X - w + (r.W+w)*k
						}
						seg := ui.Rect{X: max(r.X, x), Y: r.Y, W: min(r.X+r.W, x+w) - max(r.X, x), H: r.H}
						if seg.W > 0 {
							pt.FillGradient(seg, ui.LinearGradient{Angle: 90, Stops: []ui.GradientStop{
								{Color: p.RunAccent, At: 0}, {Color: p.Primary, At: 1},
							}}, 1)
						}
					})
				})
			}
		})
	})
	if row.Clicked() && !actionClicked {
		s.selectThread(t)
		s.narrowPage = 1
	}
	s.threadContextMenu(c, row, t, rawBranch, false)
}
