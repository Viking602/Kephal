package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/ui/kubai"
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

func scaleColorAlpha(col ui.Color, mult float32) ui.Color {
	col.A = uint8(clampF32(float32(col.A)*mult, 0, 255))
	return col
}

type sidebarSelGlideState struct {
	initialized bool
	tracked     bool
	lastY       float32
	lastH       float32
}

// visibleSessionSelection keeps the last session for return navigation without
// highlighting it when another page occupies the main area.
func (s *desktop) visibleSessionSelection() string {
	if s.composingNew || s.workbench.mode != workbenchSessions {
		return ""
	}
	return s.selected
}

// attachSidebarSelectionGlide animates a single floating selection card backdrop and
// vertical gradient accent ribbon smoothly between active sidebar session rows.
// Coordinates are tracked relative to listCol (inside ui.Scroll), so scrolling never
// triggers spurious motion while switching sessions glides with spring physics and
// settles strictly to 0 FPS.
func (s *desktop) attachSidebarSelectionGlide(listCol ui.Element, p palette, chrome atelierChrome, activeThreads []domain.Thread, reduceMotion bool) bool {
	st := ui.Local(listCol, "sb-sel-glide", func() sidebarSelGlideState { return sidebarSelGlideState{} })

	selectedID := s.visibleSessionSelection()
	hasActiveThread := false
	if selectedID != "" {
		for _, th := range activeThreads {
			if th.ID == selectedID {
				hasActiveThread = true
				break
			}
		}
	}

	activeRect, hasRowRect := s.sidebarRowRects[selectedID]
	listRect := listCol.LayoutBounds()
	hasListRect := listRect.W > 40 && listRect.H > 10
	hasTarget := hasActiveThread && hasRowRect && hasListRect && activeRect.H > 10
	instant := reduceMotion || p.Transition.Duration < 0 || s.themeWave.active

	glideSpring := ui.Animation{
		Spring: ui.SpringOptions{Duration: 260 * time.Millisecond, Bounce: 0.08, Precision: 0.25},
	}
	fadeAnim := ui.Animation{
		Duration:  150 * time.Millisecond,
		Ease:      motion.SoftEase,
		NonMotion: true,
	}

	var animY, animH, animAlpha, animCardAlpha float32
	if hasTarget {
		relY := activeRect.Y - listRect.Y
		relH := activeRect.H
		const cardTarget float32 = 1
		if instant || !st.tracked {
			animY = listCol.Jump("sb-sel-y", relY)
			animH = listCol.Jump("sb-sel-h", relH)
			animCardAlpha = listCol.Jump("sb-sel-card", cardTarget)
			if instant || !st.initialized {
				animAlpha = listCol.Jump("sb-sel-a", 1)
			} else {
				animAlpha = listCol.AnimateTo("sb-sel-a", 1, fadeAnim)
			}
			st.tracked = true
			st.initialized = true
		} else {
			animY = listCol.AnimateTo("sb-sel-y", relY, glideSpring)
			animH = listCol.AnimateTo("sb-sel-h", relH, glideSpring)
			animCardAlpha = listCol.AnimateTo("sb-sel-card", cardTarget, fadeAnim)
			animAlpha = listCol.AnimateTo("sb-sel-a", 1, fadeAnim)
		}
		st.lastY = animY
		st.lastH = animH
	} else {
		if !hasActiveThread {
			st.initialized = true
		}
		if instant || !st.tracked || !hasActiveThread {
			animAlpha = listCol.Jump("sb-sel-a", 0)
			animCardAlpha = listCol.Jump("sb-sel-card", 0)
			st.tracked = false
		} else {
			animAlpha = listCol.AnimateTo("sb-sel-a", 0, fadeAnim)
			animCardAlpha = listCol.AnimateTo("sb-sel-card", 0, fadeAnim)
		}
		animY = listCol.Jump("sb-sel-y", st.lastY)
		animH = listCol.Jump("sb-sel-h", st.lastH)
		if animAlpha <= 0.01 {
			st.tracked = false
		}
	}

	selBdAlpha := float32(0.28)
	if p.Dark {
		selBdAlpha = 0.34
	}
	selBd := p.AccentFill.Alpha(selBdAlpha)

	listCol.Draw(func(pt *ui.Painter, r ui.Rect) {
		cardOp := clampF32(animAlpha*animCardAlpha, 0, 1)
		if cardOp <= 0.01 || animH <= 10 {
			return
		}
		// Never paint a ghost selection pill below the actual list bounds when
		// a project folder collapses and hides the selected row.
		if animY < 0 || animY+animH > r.H+2 {
			return
		}
		pillW := max(float32(0), r.W-16)
		if pillW <= 20 {
			return
		}
		pillR := ui.Rect{X: r.X + 8, Y: r.Y + animY, W: pillW, H: animH}
		paintLiquidActivePill(pt, pillR, radiusControl, p, cardOp)
	})

	_ = chrome
	_ = selBd

	return hasTarget
}

// nebulaSidebar renders the Nebula Glass sidebar exactly as the approved
// C-picker-v10 workbench mock (04/05-workbench): a floating glass card with
// wordmark + nav, a gradient 「新建会话 Ctrl N」 button, a full-width
// 「搜索会话或命令… Ctrl K」 field, 项目 chips, 会话 · N with 仅看运行中,
// tile-style session rows with a state badge (archived sessions live in Settings -> Archived).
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
		card := ui.Column(c).Fill().MinHeight(0).Clip()
		if p.hasWallpaper() && !glassIsSolid(p.GlassLevel) {
			card.Material(wallpaperShellGlassMaterial(p, p.Sidebar, 0.72, 0.72, false))
		} else {
			card.Background(p.Sidebar)
		}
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
				kephalSidebarBrand(c, p)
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
					navBtn("nav-back", s.tr("Back"), kubai.ChevronLeft(), !s.canNavBack(), s.navBack)
					navBtn("nav-forward", s.tr("Forward"), kubai.ChevronRight(), !s.canNavForward(), s.navForward)
				})
			})

			// ── New session (or New Agent CLI in CLI mode) + search ──
			ui.Column(c).Padding(4, 12, 4, 12).Gap(6).Shrink(0).Children(func() {
				if s.workbench.cliMode {
					ui.Row(c).FillWidth().Children(func() {
						s.sidebarNewCLIButton(c, p)
					})
				} else {
					disabled := !s.connected
					nb := ui.ButtonBase(c.Key("new-session")).Label(s.tr("New session")).FillWidth().Height(34).
						Padding(0, 8, 0, 11).Gap(8).Radius(radiusControl).AlignItems(ui.Center).Disabled(disabled).Transition(p.Transition)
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
							pt.Shadow(r, radiusControl, 0, 3, 14, 0, p.SendGrad[0].Alpha(0.28))
							pt.FillGradient(r, ui.LinearGradient{Angle: 135, Stops: []ui.GradientStop{
								{Color: p.SendGrad[0].Alpha(a), At: 0},
								{Color: p.SendGrad[1].Alpha(a), At: 1},
							}}, radiusControl)
							pt.Fill(ui.Rect{X: r.X + 4, Y: r.Y + 0.5, W: max(float32(0), r.W-8), H: 1}, ui.RGBA(255, 255, 255, 0.36), 0.5)
							return
						}
						a := float32(0.80)
						if hov {
							a = 0.92
						}
						pt.Shadow(r, radiusControl, 0, 0, 20, 0, p.SendGrad[0].Alpha(0.33))
						pt.FillGradient(r, ui.LinearGradient{Angle: 135, Stops: []ui.GradientStop{
							{Color: p.SendGrad[0].Alpha(a), At: 0}, {Color: p.SendGrad[1].Alpha(a * 0.75), At: 1},
						}}, radiusControl)
					})
					nb.Children(func() {
						ui.Icon(c, kubai.SquarePen()).FontSize(15).TextColor(ui.Hex("#FFFFFF")).Shrink(0)
						ui.Text(c, s.tr("New session")).FontSize(13).FontWeight(620).TextColor(ui.Hex("#FFFFFF")).SingleLine().Grow(1)
						nebulaKbd(c, shortcut("N"), ui.Hex("#FFFFFF"), ui.Hex("#FFFFFF").Alpha(0.34))
					}).OnClick(openNewSession)
				}

				searchRow := ui.Row(c).FillWidth().Height(34).Padding(0, 8, 0, 11).Gap(8).AlignItems(ui.Center)
				styleGlassField(searchRow, p, false)
				searchRow.Children(func() {
					ui.Icon(c, kubai.Search()).FontSize(14).TextColor(p.TextSubtle).Shrink(0)
					in := glassTextInput(c.Key("search-sessions"), p, &s.search).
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
						clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextMuted) }).
							OnClick(func() { s.search = ""; s.searchFocus = true })
					} else {
						nebulaKbd(c, shortcut("K"), p.TextMuted, p.Border)
					}
				})
			})

			s.sidebarModeNav(c, p)
			if s.workbench.cliMode {
				s.sidebarCLIWorkspaceBody(c, p)
			} else {
				// ── 项目 chips ──
				projects := s.sortedVisibleProjects()
				ui.Row(c).Padding(12, 14, 6, 16).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Text(c, s.tr("Projects")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Grow(1)
					addBtn := ui.ButtonBase(c.Key("add-project")).Label(s.tr("Add project")).Size(20, 20).Radius(6).Center().
						Disabled(!s.connected).Cursor(ui.CursorPointer)
					if addBtn.Hovered() {
						addBtn.Background(p.SurfaceHover)
					}
					addBtn.Children(func() { ui.Icon(c, kubai.FolderPlus()).FontSize(13).TextColor(p.TextSubtle) }).OnClick(s.pickProject)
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
				var activeThreads []domain.Thread
				if len(s.snapshot.Projects) > 0 {
					activeThreads, _ = s.splitInboxThreads(query)
				}
				// Direction D (Timeline Groups): live sessions float as glass cards under 「进行中 · N」,
				// stopped sessions fall into 今天 / 昨天 / 更早 by their last activity.
				liveThreads, dayGroups := s.groupSidebarThreads(activeThreads, now)
				reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

				ui.Scroll(c).Grow(1).MinHeight(0).FillWidth().Padding(0, 4, 0, 0).ScrollbarInsets(4, 0, 6, 0).Children(func() {
					ui.Row(c.Key("sidebar-running-filter")).FillWidth().Padding(10, 12, 4, 18).AlignItems(ui.Center).Shrink(0).Children(func() {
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
					listCol := ui.Column(c.Key("nebula-sb-list")).FillWidth().Padding(0, 8, 10, 8).Gap(2)
					listCol.Children(func() {
						if len(s.snapshot.Projects) == 0 {
							ui.Column(c).Margin(6, 8).Padding(20, 14).Gap(10).Radius(12).AlignItems(ui.Center).
								Background(p.Surface).Border(1, p.BorderStrong).BorderStyle(ui.BorderDashed).Children(func() {
								ui.Text(c, s.tr("No projects yet.")).FontSize(13).FontWeight(580).TextColor(p.Text)
								ui.Text(c, s.tr("Import a local folder or Git repository to start creating sessions.")).
									FontSize(12).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)
								nebulaSecondaryButton(c, p, "sidebar-empty-add-proj", s.tr("Add project"), kubai.FolderPlus(), 28, !s.connected, s.pickProject)
							})
							return
						}
						if len(activeThreads) == 0 {
							msg := s.tr("No sessions yet")
							if query != "" || len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly {
								msg = s.tr("No matching sessions.")
							}
							ui.Box(c.Key("sb-empty-state")).FillWidth().Transition(sidebarGroupHeaderTransition(p, reduceMotion)).Children(func() {
								nebulaEmptyState(c, p, kubai.Search(), msg, "", "", nil)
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
					s.sidebarGlideActive = s.attachSidebarSelectionGlide(listCol, p, resolveAtelierChrome(p), activeThreads, reduceMotion)
				})
			}

			// ── Footer: appearance + settings ──
			ui.Row(c).Shrink(0).Height(42).BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder).
				Padding(0, 10).Gap(2).AlignItems(ui.Center).Justify(ui.End).Children(func() {
				themeTip := s.tr("Switch to dark mode")
				if p.Dark {
					themeTip = s.tr("Switch to light mode")
				}
				var narrowThemeBtn ui.Element
				narrowThemeBtn = sidebarIconBtn(c, p, "toggle-appearance", themeTip, "", kubai.Contrast(), false, false)
				narrowThemeBtn.KeepFocus().OnClick(func() {
					s.toggleAppearanceFrom(c, p, narrowThemeBtn.Bounds())
				})
				sidebarIconBtn(c, p, "settings-button", s.tr("Settings"), "mod+comma", kubai.SlidersHorizontal(), false, false).
					OnClick(func() { s.openSettings(-1, "") })
			})
		})
	})
}

func nebulaKbd(c *ui.Context, label string, fg, border ui.Color) {
	ui.Row(c).Height(18).Padding(0, 5).Radius(5).AlignItems(ui.Center).Shrink(0).Border(1, border).Children(func() {
		ui.Text(c, label).Font(defaultCodeFont).FontSize(10).TextColor(fg).SingleLine()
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

// Show unattended waits in the same slot and color as other running activity.
func (s *desktop) sidebarLiveActivityText(c *ui.Context, t domain.Thread, phase orbPhase, now, activity time.Time) string {
	if phase == phaseToolWait {
		return orbPhaseShortBadge(phase, s.isZH())
	}
	if run, ok := s.active(t.ID); ok {
		if elapsed, ok := liveRunElapsed(c, run); ok {
			return formatWorkDuration(elapsed, s.isZH(), true)
		}
	}
	return s.formatRelativeTime(now, activity)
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

type sidebarProjectGroup struct {
	projectID string
	project   domain.Project
	liveCount int
	threads   []domain.Thread
}

// groupSidebarThreadsByProject groups all active sessions cleanly under their Project
// folder (keeping running sessions in-place at the top of their own project folder
// instead of pulling them out into a separate orphan box).
// Project folder order follows sortedVisibleProjects() (pinned first, then stable name/path
// order) so lower projects never jump to position #1 when starting a new or running session.
func (s *desktop) groupSidebarThreadsByProject(threads []domain.Thread) (live []domain.Thread, groups []sidebarProjectGroup) {
	visible := s.sortedVisibleProjects()
	slots := make([]sidebarProjectGroup, 0, len(visible))
	idxByProj := make(map[string]int, len(visible))
	for _, pr := range visible {
		pid := strings.TrimSpace(pr.ID)
		if pid == "" {
			continue
		}
		if _, dup := idxByProj[pid]; dup {
			continue
		}
		idxByProj[pid] = len(slots)
		slots = append(slots, sidebarProjectGroup{
			projectID: pid,
			project:   pr,
		})
	}
	addToProj := func(th domain.Thread, isLive bool) {
		pid := strings.TrimSpace(th.ProjectID)
		idx, ok := idxByProj[pid]
		if !ok {
			idx = len(slots)
			idxByProj[pid] = idx
			slots = append(slots, sidebarProjectGroup{
				projectID: pid,
				project:   s.projectFor(pid),
			})
		}
		if isLive {
			slots[idx].liveCount++
		}
		slots[idx].threads = append(slots[idx].threads, th)
	}
	for _, th := range threads {
		if s.threadIsLive(th) {
			live = append(live, th)
			addToProj(th, true)
		}
	}
	for _, th := range threads {
		if !s.threadIsLive(th) {
			addToProj(th, false)
		}
	}
	groups = make([]sidebarProjectGroup, 0, len(slots))
	for _, g := range slots {
		if len(g.threads) > 0 {
			groups = append(groups, g)
		}
	}
	return live, groups
}

// paintSidebarMiniSpinner draws a crisp, minimal Codex-style single-arc ring spinner
// inside the sidebar's 18×18 icon slot (or collapsed folder header).
func paintSidebarMiniSpinner(pt *ui.Painter, cx, cy, rad, strokeW, angle, op float32, p palette) {
	if op <= 0.01 || rad <= 1 {
		return
	}
	arcCol := p.RunAccent
	if p.Mono {
		arcCol = p.Text.Alpha(0.78)
	} else if p.Nebula {
		if p.Dark {
			arcCol = ui.Hex("#A78BFA")
		} else {
			arcCol = p.Primary
		}
	}
	trackAlpha := float32(0.18)
	if p.Dark {
		trackAlpha = 0.24
	}
	trackCol := arcCol.Alpha(trackAlpha * op)
	trackR := ui.Rect{X: cx - rad, Y: cy - rad, W: rad * 2, H: rad * 2}
	pt.Stroke(trackR, trackCol, rad, strokeW*0.92)
	sweep := float32(0.72 * math.Pi * float64(ui.EaseOut(clampF32(op, 0, 1))))
	paintOrbArc(pt, cx, cy, rad, rad, angle, sweep, strokeW, arcCol.Alpha(op))
}

// sidebarRowTime is the compact right-aligned time on a stopped session row:
// HH:MM for today, "昨天"/"Yest" for yesterday, and a short date otherwise.
func (s *desktop) sidebarRowTime(now, at time.Time) string {
	if at.IsZero() {
		return ""
	}
	a := at.Local()
	switch sidebarDayIndex(now, at) {
	case 0:
		return a.Format("15:04")
	case 1:
		if s.isZH() {
			return "昨天"
		}
		return "Yest"
	}
	sameYear := a.Year() == now.Local().Year()
	if s.isZH() {
		if sameYear {
			return fmt.Sprintf("%d/%d", int(a.Month()), a.Day())
		}
		return a.Format("2006/1/2")
	}
	if sameYear {
		return a.Format("Jan 2")
	}
	return a.Format("Jan 2, 2006")
}

func projectAccentColor(proj domain.Project, dark bool) ui.Color {
	colorKey := ""
	if proj.Icon != nil {
		colorKey = proj.Icon.Color
	}
	_, fg, _ := projectSwatchColors(colorKey, proj.Name, dark)
	return fg
}

// sidebarProjectTag renders a calm, low-noise project identity (5px project-tinted dot +
// muted project name, no heavy fill or border) so multi-project sessions remain scannable
// without competing against the primary session title.
func sidebarProjectTag(c *ui.Context, p palette, proj domain.Project, maxW float32, emphasized, compact bool) {
	name := strings.TrimSpace(proj.Name)
	if name == "" {
		return
	}
	dotCol := projectAccentColor(proj, p.Dark)
	dotAlpha := float32(0.76)
	if p.Dark {
		dotAlpha = 0.86
	}
	dotSz := float32(5)
	fontSz := float32(11)
	gap := float32(4.5)
	if compact {
		dotSz = 4.5
		fontSz = 10.5
		gap = 4
	}
	fg := p.TextMuted
	if emphasized {
		fg = p.Text.Alpha(0.78)
	}
	tag := ui.Row(c).Gap(gap).AlignItems(ui.Center).MinWidth(0).Shrink(0)
	if maxW > 0 {
		tag.MaxWidth(maxW)
	} else {
		tag.Shrink(1)
	}
	tag.Children(func() {
		ui.Box(c).Size(dotSz, dotSz).Radius(dotSz / 2).Shrink(0).Background(dotCol.Alpha(dotAlpha))
		ui.Text(c, name).FontSize(fontSz).FontWeight(530).TextColor(fg).
			SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
	})
}

// sidebarProjectBranchMeta renders the unified inline "● Project · branch" metadata pair
// shared across active, live, and settled sidebar rows. The project name is protected up
// to maxProjW while long branch names truncate gracefully with ellipsis.
func sidebarProjectBranchMeta(c *ui.Context, p palette, proj domain.Project, branch string, maxProjW float32, emphasized, compact bool) {
	projName := strings.TrimSpace(proj.Name)
	showBranch := branch != "" && branch != projName
	fontSz := float32(11)
	if compact {
		fontSz = 10.5
	}
	if projName != "" {
		w := maxProjW
		if !showBranch {
			w = 0
		}
		sidebarProjectTag(c, p, proj, w, emphasized, compact)
	}
	if showBranch {
		if projName != "" {
			ui.Text(c, "·").FontSize(fontSz).TextColor(p.TextSubtle.Alpha(0.48)).SingleLine().Shrink(0)
		}
		ui.Text(c, branch).FontSize(fontSz).FontWeight(450).TextColor(p.TextSubtle).
			SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
	}
}

// isSingleProjectSidebarView reports whether every visible session in the sidebar
// belongs to a single project (either only 1 visible project exists, or the user
// explicitly filtered to 1 project). In that case, repeating "• Project · main"
// under every completed session adds clutter without signal.
func (s *desktop) isSingleProjectSidebarView() bool {
	return len(s.sortedVisibleProjects()) <= 1 || len(s.activeFilterProjectIDs()) == 1
}

// nebulaSessionRow renders one session in the Classic Codex App sidebar:
// strictly uniform 36px single-line rows for both running and idle sessions,
// with a clean minimal Codex spinner replacing the leading icon while active.
func (s *desktop) nebulaSessionRow(c *ui.Context, p palette, t domain.Thread, now time.Time, query string) {
	selected := t.ID == s.visibleSessionSelection()
	proj := s.projectFor(t.ProjectID)
	state := s.threadState(t.ID)
	phase := s.threadOrbPhase(t, state)
	activity := s.threadActivityTime(t.ID)
	rawBranch := strings.TrimSpace(t.Branch)
	if rawBranch == "" {
		rawBranch = strings.TrimSpace(proj.Branch)
	}
	label, _ := s.nebulaSessionStatus(p, t, state)
	spec := agentColors(t.Runtime, p.Dark)
	running := state == domain.Running || state == domain.Dispatching
	live := s.threadIsLive(t)
	// Waiting on approval / confirmation reads as paused amber dot, never spinning.
	waiting := phase == phaseApproval || phase == phaseConfirm || s.threadHasPendingApproval(t.ID)
	working := running && !waiting
	canSettle := !running && state != domain.Cancelling && state != domain.NeedsReconcile && state != domain.Queued
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	actionClicked := false
	row := ui.ButtonBase(c.Key(t.ID)).Label(t.Title).FillWidth().Radius(radiusControl).
		Height(36).Padding(0, 10, 0, 22).Margin(0, 0, 0, 0).
		AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
		Transition(sidebarRowTransition(p, reduceMotion))
	// Read layout even when a row is outside the scroll clip and receives no paint callback.
	if bounds := row.LayoutBounds(); bounds.H > 10 {
		if s.sidebarRowRects == nil {
			s.sidebarRowRects = make(map[string]ui.Rect)
		}
		s.sidebarRowRects[t.ID] = bounds
	} else {
		delete(s.sidebarRowRects, t.ID)
	}
	moreOpen := ui.Local(row, "sb-more-open", func() bool { return false })
	hovered := row.Hovered() || *moreOpen
	hasStatus := state == domain.Failed || state == domain.Interrupted || state == domain.Queued

	switch {
	case selected:
		// Selected backdrop is painted smoothly by attachSidebarSelectionGlide
		// (or in row.Draw below on the initial frame before row bounds are captured).
		row.Background(ui.Transparent).Border(1, ui.Transparent)
	case hovered:
		row.Background(p.SidebarRowHover).Border(1, ui.Transparent)
	default:
		row.Background(ui.Transparent).Border(1, ui.Transparent)
	}
	if selected {
		row.Draw(func(pt *ui.Painter, r ui.Rect) {
			if s.sidebarGlideActive {
				return
			}
			paintLiquidActivePill(pt, r, radiusControl, p, 1)
		})
	}

	titleWeight := 510
	titleCol := p.Text.Alpha(0.92)
	if selected {
		titleWeight = 600
		titleCol = p.Text
	} else if live {
		titleWeight = 560
		titleCol = p.Text
	} else if hovered {
		titleWeight = 540
		titleCol = p.Text
	}
	title := func() {
		if s.titleGenInFlight[t.ID] {
			ui.Row(c).Grow(1).MinWidth(0).Gap(5).AlignItems(ui.Center).Children(func() {
				paintBreathingIcon(c, "title-gen-pulse-"+t.ID, kubai.Sparkles(), 13, 12, p.Accent, c.Preferences().ReduceMotion || s.prefs.ReduceMotion)
				if query != "" {
					ui.Box(c).Grow(1).MinWidth(0).Children(func() {
						renderHighlightedLabel(c, p, t.Title, query, 13.5, titleWeight, titleCol)
					})
				} else {
					ui.Text(c, t.Title).FontSize(13.5).FontWeight(titleWeight).TextColor(titleCol).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
				}
			})
			return
		}
		if query != "" {
			ui.Box(c).Grow(1).MinWidth(0).Children(func() {
				renderHighlightedLabel(c, p, t.Title, query, 13.5, titleWeight, titleCol)
			})
			return
		}
		ui.Text(c, t.Title).FontSize(13.5).FontWeight(titleWeight).TextColor(titleCol).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
	}
	// Hover (or an open 更多 menu) swaps the trailing time for 归档 + 更多 inside a fixed 20px slot (0px height jump).
	trailing := func(timeText string, timeColor ui.Color, timeWeight int) {
		if hovered {
			ui.Row(c).Gap(1).AlignItems(ui.Center).Shrink(0).Margin(0, -2, 0, 0).Children(func() {
				if canSettle {
					settleBtn := ui.ButtonBase(c.Key("settle-"+t.ID)).Label(s.tr("Archive session")).
						Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if settleBtn.Hovered() {
						settleBtn.Background(p.SurfaceHover)
					}
					settleBtn.Children(func() { ui.Icon(c, kubai.Archive()).FontSize(12.5).TextColor(p.TextMuted) })
					overlay.Tooltip(c, settleBtn, s.tr("Archive session"), overlay.TooltipProps{})
					if settleBtn.Clicked() {
						actionClicked = true
						s.confirmArchiveThread(t)
					}
				}
				items := func() []overlay.MenuItem { return s.threadMenuItems(t, rawBranch, false) }
				key := liquidDropdownMenu(c, "more-menu-"+t.ID, moreOpen, items, p, s.themeWave.active, func(tr ui.Element) {
					tr.Label(s.tr("More actions")).Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if tr.Hovered() || *moreOpen {
						tr.Background(p.SurfaceHover)
					}
					if tr.Clicked() {
						actionClicked = true
					}
					tr.Children(func() { ui.Icon(c, kubai.Ellipsis()).FontSize(12.5).TextColor(p.TextMuted) })
				})
				if key != "" {
					actionClicked = true
					s.handleThreadMenu(c, key, t, rawBranch, false)
				}
			})
			return
		}
		if timeText != "" {
			ui.Text(c.Key("sb-time-"+t.ID), timeText).FontSize(11).FontWeight(timeWeight).FontFeatures("tnum").TextColor(timeColor).SingleLine().Shrink(0)
		}
	}
	iconFadeTr := sidebarCrossfadeTransition(p, reduceMotion, 0.78, 0)

	row.Children(func() {
		ui.Row(c).FillWidth().Gap(8.5).AlignItems(ui.Center).Children(func() {
			// Fixed 18×18 leading icon slot: crisp 14px Codex spinner while working,
			// calm amber dot while awaiting approval, frameless 14.5px brand icon when idle.
			tile := ui.Box(c.Key("sb-tile-"+t.ID)).Size(18, 18).Center().Shrink(0)
			ringTarget := float32(0)
			if live && working {
				ringTarget = 1
			}
			var ringOp float32
			if reduceMotion || p.Transition.Duration < 0 {
				ringOp = clampF32(tile.Jump("sb-ring-op", ringTarget), 0, 1)
			} else {
				ringOp = clampF32(tile.AnimateTo("sb-ring-op", ringTarget, ui.Animation{Duration: 240 * time.Millisecond, Ease: motion.SoftEase}), 0, 1)
			}

			type sbRingState struct {
				angle    float64
				lastTick time.Time
			}
			ringSt := ui.Local(tile, "sb-ring-st", func() sbRingState { return sbRingState{} })

			tile.DrawOver(func(pt *ui.Painter, r ui.Rect) {
				if ringOp <= 0.01 {
					ringSt.lastTick = time.Time{}
					return
				}
				nowPt := pt.Now()
				if !reduceMotion {
					if !ringSt.lastTick.IsZero() {
						dt := nowPt.Sub(ringSt.lastTick).Seconds()
						if dt > 0 && dt < 0.25 {
							// Calm 1.05s/rev Codex spinner cadence
							ringSt.angle = math.Mod(ringSt.angle+dt*2*math.Pi/1.05, 2*math.Pi)
						}
					}
					ringSt.lastTick = nowPt
					pt.AnimationFrameRate(36)
				} else {
					ringSt.lastTick = time.Time{}
				}
				paintSidebarMiniSpinner(pt, r.X+r.W/2, r.Y+r.H/2, 6.0, 1.7, float32(ringSt.angle), ringOp, p)
			})
			tile.Children(func() {
				if live && waiting {
					ui.Box(c.Key("sb-wait-wrap-" + t.ID)).Absolute().Fill().Center().Transition(iconFadeTr).Children(func() {
						ui.Box(c).Size(13, 13).Radius(6.5).Center().Background(p.WaitAccent.Alpha(0.20)).Children(func() {
							ui.Box(c).Size(6.5, 6.5).Radius(3.25).Background(p.WaitAccent)
						})
					})
				} else if !live {
					ui.Box(c.Key("sb-logo-wrap-" + t.ID)).Absolute().Fill().Center().Transition(iconFadeTr).Children(func() {
						if hasBrandLogo(t.Runtime) {
							runtimeLogoTinted(c, t.Runtime, 14.5, spec.LogoMono)
						} else {
							name := runtimeName(t.Runtime)
							if name == "" {
								name = t.Runtime
							}
							ui.Text(c, monogramLetters(name)).FontSize(10).FontWeight(750).TextColor(spec.Acc).SingleLine()
						}
						if hasStatus {
							dotCol := p.Warning
							if state == domain.Failed {
								dotCol = p.Danger
							} else if state == domain.Queued {
								dotCol = p.Accent
							}
							ui.Box(c).Absolute().Right(-1).Bottom(-1).Size(6.5, 6.5).Radius(3.25).
								Background(dotCol).Border(1.2, p.Sidebar)
						}
					})
				}
			})

			// Clean single-line title + right-aligned live elapsed time / status / timestamp.
			ui.Row(c.Key("sb-text-" + t.ID)).Grow(1).MinWidth(0).Height(22).Gap(7).AlignItems(ui.Center).Children(func() {
				title()
				switch {
				case live && waiting:
					trailing(label, p.WaitAccent, 600)
				case live:
					liveCol := p.RunAccent.Alpha(0.88)
					if p.Mono {
						liveCol = p.TextMuted
					} else if p.Nebula {
						if p.Dark {
							liveCol = ui.Hex("#C4B5FD")
						} else {
							liveCol = p.Primary.Alpha(0.90)
						}
					}
					trailing(s.sidebarLiveActivityText(c, t, phase, now, activity), liveCol, 520)
				default:
					if !hovered && state == domain.Failed {
						ui.Text(c, s.tr("Failed")).FontSize(10.5).FontWeight(600).TextColor(p.Danger).SingleLine().Shrink(0)
					}
					trailing(s.sidebarRowTime(now, activity), p.TextSubtle.Alpha(0.72), 450)
				}
			})
		})
	})
	if row.Clicked() && !actionClicked {
		s.selectThread(t)
		s.narrowPage = 1
	}
	s.threadContextMenu(c, p, row, t, rawBranch, false)
	// Live DAG runs this session started nest beneath it (collapsed by default).
	if len(s.workbench.dag.runs) > 0 {
		s.sidebarDAGCallerGroup(c, p, s.isZH(), sidebarRowTransition(p, reduceMotion), s.desktopSidebarDAGTree(), "thread:"+t.ID, 14)
	}
}
