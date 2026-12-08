package ui

import (
	"fmt"
	"math"
	"slices"
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/ui/kubai"
)

func sidebarRowTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition || p.Transition == nil {
		return instantTransitionAttr
	}
	if reduceMotion {
		return ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 120 * time.Millisecond, Ease: ui.EaseOut},
			Colors:    true,
		})
	}
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 240 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 160 * time.Millisecond,
			ExitEase:     motion.SoftEase,
			Position:     true,
			Size:         true,
			Colors:       true,
			Shadow:       true,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Y(-6), style.Scale(0.985)),
		style.Exit(style.Opacity(0), style.Y(-4), style.Scale(0.985)),
	)
}

func sidebarGroupHeaderTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition || p.Transition == nil {
		return instantTransitionAttr
	}
	if reduceMotion {
		return ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 120 * time.Millisecond, Ease: ui.EaseOut},
			Colors:    true,
		})
	}
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 240 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 150 * time.Millisecond,
			ExitEase:     motion.SoftEase,
			Position:     true,
			Colors:       true,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Y(-4)),
		style.Exit(style.Opacity(0), style.Y(-4)),
	)
}

func sidebarTileTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition || p.Transition == nil {
		return instantTransitionAttr
	}
	if reduceMotion {
		return ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 120 * time.Millisecond, Ease: ui.EaseOut},
			Colors:    true,
		})
	}
	return ui.Animate(&ui.Transition{
		Animation: ui.Animation{Duration: 240 * time.Millisecond, Ease: motion.SoftEase},
		Position:  true,
		Size:      true,
		Colors:    true,
	})
}

func sidebarCrossfadeTransition(p palette, reduceMotion bool, scale, dy float32) style.Attr {
	if p.InstantTransition || p.Transition == nil {
		return instantTransitionAttr
	}
	if reduceMotion {
		return style.Of(
			ui.Animate(&ui.Transition{
				Animation:    ui.Animation{Duration: 140 * time.Millisecond, Ease: ui.EaseOut},
				ExitDuration: 120 * time.Millisecond,
				ExitEase:     ui.EaseOut,
				Opacity:      true,
			}),
			style.Enter(style.Opacity(0)),
			style.Exit(style.Opacity(0)),
		)
	}
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 200 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 150 * time.Millisecond,
			ExitEase:     motion.SoftEase,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Y(dy), style.Scale(scale)),
		style.Exit(style.Opacity(0), style.Y(-dy), style.Scale(scale)),
	)
}

func sidebarProgressTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition || p.Transition == nil || reduceMotion {
		return instantTransitionAttr
	}
	return motion.Collapse()
}

func scaleColorAlpha(col style.Color, mult float32) style.Color {
	return col.Alpha(clampF32(mult, 0, 1))
}

type sidebarSelGlideState struct {
	initialized   bool
	tracked       bool
	lastY         float32
	lastH         float32
	targetY       float32
	selectedID    string
	repostPending bool
}

type sidebarGlideRegistry struct {
	mu          sync.Mutex
	rowEls      map[string]ui.Element
	layoutRev   *ui.Signal[uint64]
	glideActive *ui.Signal[bool]
}

var (
	sidebarGlideRegsMu sync.Mutex
	sidebarGlideRegs   = map[*desktop]*sidebarGlideRegistry{}
)

func (s *desktop) sidebarGlideReg() *sidebarGlideRegistry {
	sidebarGlideRegsMu.Lock()
	defer sidebarGlideRegsMu.Unlock()
	if reg, ok := sidebarGlideRegs[s]; ok {
		return reg
	}
	if len(sidebarGlideRegs) > 32 {
		sidebarGlideRegs = map[*desktop]*sidebarGlideRegistry{}
	}
	reg := &sidebarGlideRegistry{
		rowEls:      make(map[string]ui.Element, 32),
		layoutRev:   ui.NewSignal[uint64](0),
		glideActive: ui.NewSignal(s.sidebarGlideActive),
	}
	sidebarGlideRegs[s] = reg
	return reg
}

func (r *sidebarGlideRegistry) setRowEl(id string, el ui.Element) {
	r.mu.Lock()
	r.rowEls[id] = el
	r.mu.Unlock()
}

func (r *sidebarGlideRegistry) getRowEl(id string) (ui.Element, bool) {
	r.mu.Lock()
	el, ok := r.rowEls[id]
	r.mu.Unlock()
	return el, ok
}

func (r *sidebarGlideRegistry) delRowEl(id string, el ui.Element) {
	r.mu.Lock()
	if cur, ok := r.rowEls[id]; ok && cur == el {
		delete(r.rowEls, id)
	}
	r.mu.Unlock()
}

// visibleSessionSelection keeps the last session for return navigation without
// highlighting it when another page occupies the main area.
func (s *desktop) visibleSessionSelection() string {
	if s.composingNew || s.workbench.mode != workbenchSessions {
		return ""
	}
	return s.selected
}

func (s *desktop) visibleSessionSelectionReactive() string {
	rx := s.rxInit()
	if rx.composingNew.Get() || rx.workbenchMode.Get() != workbenchSessions {
		return ""
	}
	return rx.selected.Get()
}

// attachSidebarSelectionGlide animates a single floating selection card backdrop and
// vertical gradient accent ribbon smoothly between active sidebar session rows.
// Coordinates are tracked relative to listCol (inside ui.ScrollView), so scrolling never
// triggers spurious motion while switching sessions glides with spring physics and
// settles strictly to 0 FPS.
func (s *desktop) attachSidebarSelectionGlide(listCol ui.Element, activeThreads func() []domain.Thread, reduceMotion func() bool, glideActive *ui.Signal[bool]) {
	c := ui.Current()
	reg := s.sidebarGlideReg()
	st := &sidebarSelGlideState{}

	glideSpring := ui.Animation{
		Spring: ui.SpringOptions{Duration: 260 * time.Millisecond, Bounce: 0.08, Precision: 0.25},
	}
	fadeAnim := ui.Animation{
		Duration:  150 * time.Millisecond,
		Ease:      motion.SoftEase,
		NonMotion: true,
	}

	animY := ui.NewAnimated(0, glideSpring)
	animH := ui.NewAnimated(0, glideSpring)
	animAlpha := ui.NewAnimated(0, fadeAnim)
	animCardAlpha := ui.NewAnimated(0, fadeAnim)
	listSize := listCol.Size()

	readRowRect := func(id string) (ui.Rect, bool) {
		if id == "" {
			return ui.Rect{}, false
		}
		if el, ok := reg.getRowEl(id); ok && el.Valid() {
			if b := el.LayoutBounds(); b.H > 10 {
				if s.sidebarRowRects == nil {
					s.sidebarRowRects = make(map[string]ui.Rect)
				}
				s.sidebarRowRects[id] = b
				return b, true
			}
		}
		if b, ok := s.sidebarRowRects[id]; ok && b.H > 10 {
			return b, true
		}
		return ui.Rect{}, false
	}

	type glideWatchKey struct {
		selectedID      string
		hasActiveThread bool
		selectedIdx     int
		threadCount     int
		listSize        ui.Size
		layoutRev       uint64
		instant         bool
	}

	ui.Watch(func() glideWatchKey {
		selectedID := s.visibleSessionSelectionReactive()
		var threads []domain.Thread
		if activeThreads != nil {
			threads = activeThreads()
		}
		hasActiveThread := false
		selectedIdx := -1
		if selectedID != "" {
			for i, th := range threads {
				if th.ID == selectedID {
					hasActiveThread = true
					selectedIdx = i
					break
				}
			}
		}
		rm := false
		if reduceMotion != nil {
			rm = reduceMotion()
		}
		p := s.pal()
		instant := rm || p.InstantTransition || p.Transition == nil || s.themeWaveActive()
		return glideWatchKey{
			selectedID:      selectedID,
			hasActiveThread: hasActiveThread,
			selectedIdx:     selectedIdx,
			threadCount:     len(threads),
			listSize:        listSize.Get(),
			layoutRev:       reg.layoutRev.Get(),
			instant:         instant,
		}
	}, func(cur, prev glideWatchKey) {
		st.repostPending = false
		st.selectedID = cur.selectedID

		activeRect, hasRowRect := readRowRect(cur.selectedID)
		listRect := listCol.LayoutBounds()
		hasListRect := listRect.W > 40 && listRect.H > 10
		hasTarget := cur.hasActiveThread && hasRowRect && hasListRect && activeRect.H > 10

		if hasTarget {
			relY := activeRect.Y - listRect.Y
			relH := activeRect.H
			const cardTarget float32 = 1
			if cur.instant || !st.tracked {
				animY.Jump(relY)
				animH.Jump(relH)
				animCardAlpha.Jump(cardTarget)
				if cur.instant || !st.initialized {
					animAlpha.Jump(1)
				} else {
					animAlpha.Animate(1, fadeAnim)
				}
				st.tracked = true
				st.initialized = true
			} else {
				if cur.selectedID == prev.selectedID && ui.Untrack(animY.Settled) && ui.Untrack(animH.Settled) {
					// Keep the resting highlight aligned as layout refines the row bounds.
					animY.Jump(relY)
					animH.Jump(relH)
				} else {
					if animY.Target() != relY {
						animY.Set(relY)
					}
					if animH.Target() != relH {
						animH.Set(relH)
					}
				}
				if animCardAlpha.Target() != cardTarget {
					animCardAlpha.Set(cardTarget)
				}
				if animAlpha.Target() != 1 {
					animAlpha.Set(1)
				}
			}
			st.targetY = relY
			st.lastY = animY.Peek()
			st.lastH = animH.Peek()
		} else {
			if !cur.hasActiveThread {
				st.initialized = true
			}
			if cur.instant || !st.tracked || !cur.hasActiveThread {
				animAlpha.Jump(0)
				animCardAlpha.Jump(0)
				st.tracked = false
			} else {
				animAlpha.Animate(0, fadeAnim)
				animCardAlpha.Animate(0, fadeAnim)
			}
			animY.Jump(st.lastY)
			animH.Jump(st.lastH)
			if animAlpha.Peek() <= 0.01 {
				st.tracked = false
			}
		}

		s.sidebarGlideActive = hasTarget
		if reg.glideActive.Peek() != hasTarget {
			reg.glideActive.Set(hasTarget)
		}
		if glideActive != nil && glideActive.Peek() != hasTarget {
			glideActive.Set(hasTarget)
		}
		listCol.Repaint()
	})

	ui.Effect(func() {
		_ = animY.Get()
		_ = animH.Get()
		_ = animAlpha.Get()
		_ = animCardAlpha.Get()
		_ = s.pal()
		listCol.Repaint()
	})

	var listOrigin ui.Point
	listCol.Draw(func(pt *ui.Painter, r ui.Rect) {
		lb := listCol.LayoutBounds()
		origin := ui.Point{X: lb.X, Y: lb.Y}
		if origin != listOrigin {
			listOrigin = origin
			// Scrolling moves the list and its rows without changing their sizes.
			// Refresh window-space geometry even for rows clipped out of the paint.
			reg.mu.Lock()
			if s.sidebarRowRects == nil {
				s.sidebarRowRects = make(map[string]ui.Rect, len(reg.rowEls))
			}
			for id, row := range reg.rowEls {
				if bounds := row.LayoutBounds(); bounds.H > 10 {
					s.sidebarRowRects[id] = bounds
				}
			}
			reg.mu.Unlock()
		}
		if st.tracked && st.selectedID != "" && !st.repostPending {
			if el, ok := reg.getRowEl(st.selectedID); ok && el.Valid() {
				b := el.LayoutBounds()
				if b.H > 10 && lb.H > 10 && absF32((b.Y-lb.Y)-st.targetY) > 0.75 {
					st.repostPending = true
					c.Post(func() { bumpU64(reg.layoutRev) })
				}
			}
		}

		curY := animY.Peek()
		curH := animH.Peek()
		curA := animAlpha.Peek()
		curCA := animCardAlpha.Peek()
		cardOp := clampF32(curA*curCA, 0, 1)
		if cardOp <= 0.01 || curH <= 10 {
			return
		}
		// Never paint a ghost selection pill below the actual list bounds when
		// a project folder collapses and hides the selected row.
		if curY < 0 || curY+curH > r.H+2 {
			return
		}
		pillW := max(float32(0), r.W-16)
		if pillW <= 20 {
			return
		}
		pillR := ui.Rect{X: r.X + 8, Y: r.Y + curY, W: pillW, H: curH}
		paintLiquidActivePill(pt, pillR, radiusControl, s.palPeek(), cardOp)
	})
}

// nebulaSidebar renders the Nebula Glass sidebar: a floating glass card with
// wordmark + nav, a gradient 「新建会话 Ctrl N」 button, a full-width
// 「搜索会话或命令… Ctrl K」 field, project filter popover, In progress · N with Running only,
// tile-style session rows with a state badge, and a two-icon footer (appearance, settings).
func (s *desktop) nebulaSidebar(openNewSession func()) {
	rx := s.rxInit()
	c := ui.Current()
	titleBar := c.TitleBar()

	outerInsets := func() (outerTop, outerRight, outerBottom, outerLeft, cardRadius float32) {
		p := s.pal()
		bar := titleBar.Get()
		outerLeft = 8
		outerRight = 8
		outerBottom = 8
		cardRadius = 14
		outerTop = 8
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
		return
	}

	navBackDisabled := func() bool {
		_ = rx.selected.Get()
		_ = rx.workbenchMode.Get()
		_ = rx.cliMode.Get()
		_ = rx.workbenchRev.Get()
		_ = rx.composingNew.Get()
		return !s.canNavBack()
	}
	navFwdDisabled := func() bool {
		_ = rx.selected.Get()
		_ = rx.workbenchMode.Get()
		_ = rx.cliMode.Get()
		_ = rx.workbenchRev.Get()
		_ = rx.composingNew.Get()
		return !s.canNavForward()
	}

	ui.Box().Style(
		style.Width(style.Fill),
		style.Height(style.Fill),
		style.MinHeight(0),
		style.Dynamic(func() style.Attr {
			t, r, b, l, _ := outerInsets()
			return style.Padding(t, r, b, l)
		}),
	).Children(func() {
		card := ui.Column().Style(
			style.Width(style.Fill),
			style.Height(style.Fill),
			style.MinHeight(0),
			style.Overflow(style.Clip),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				_, _, _, _, cardRadius := outerInsets()
				cardBorder := style.Hex("#FFFFFF").Alpha(0.11)
				if !p.Dark {
					cardBorder = style.Hex("#4C3896").Alpha(0.095)
				}
				bg := p.Sidebar
				if p.hasWallpaper() && !glassIsSolid(p.GlassLevel) {
					bg = style.Transparent
				}
				if p.Spring {
					return style.Of(
						style.Background(bg),
						style.Radius(0),
						style.BorderWidth(0, 1, 0, 0),
						style.BorderColor(p.SidebarBorder),
					)
				}
				shadowCol := style.Hex("#6D28D9").Alpha(0.085)
				shadowY, shadowBlur := float32(12), float32(32)
				if p.Dark {
					shadowCol = style.Hex("#000000").Alpha(0.40)
					shadowY, shadowBlur = 18, 48
				}
				return style.Of(
					style.Background(bg),
					style.Radius(cardRadius),
					style.BorderWidth(1),
					style.BorderColor(cardBorder),
					style.Shadow(style.BoxShadow{X: 0, Y: shadowY, Blur: shadowBlur, Spread: 0, Color: shadowCol}),
				)
			}),
		).MaterialFunc(func() ui.Material {
			p := s.pal()
			if p.hasWallpaper() && !glassIsSolid(p.GlassLevel) {
				return wallpaperShellGlassMaterial(p, p.Sidebar, 0.72, 0.72, false)
			}
			return nil
		})

		card.Children(func() {
			// ── Top: Escape Orbit brand mark + native wordmark + nav ──
			ui.Row().Style(
				style.Gap(4),
				style.Align(style.Center),
				style.NoShrink(true),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bar := titleBar.Get()
					outerTop, _, _, outerLeft, _ := outerInsets()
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
					return style.Of(
						style.Height(headerH),
						style.Padding(headerPadTop, rightPad, headerPadBottom, leftPad),
					)
				}),
			).DragWindow().Children(func() {
				kephalSidebarBrand(s.pal)
				ui.Spacer()
				ui.Row().Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					navBtn := func(key string, title func() string, icon *ui.SVG, disabled func() bool, onClick func()) {
						ui.Show(func() bool { return titleBar.Get().Left > 0 }, func() {
							b := ui.ButtonBase().Key(key).Label(title).Disabled(disabled).Style(
								style.Width(22), style.Height(22),
								style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									disOp := float32(0.48)
									if p.Dark {
										disOp = 0.55
									}
									return style.Of(
										style.Background(style.Transparent),
										style.TextColor(p.TextMuted),
										style.Cursor(style.CursorPointer),
										style.Hover(style.Background(p.SurfaceHover), style.TextColor(p.Text)),
										style.Disabled(style.Opacity(disOp), style.TextColor(p.IconMuted), style.Cursor(style.CursorNotAllowed)),
										p.TransitionAttr,
									)
								}),
							)
							b.Children(func() {
								ui.Icon(icon).Style(style.FontSize(13.5))
							}).OnClick(onClick)
							overlay.Tooltip(b, title, overlay.TooltipProps{})
						}, func() {
							sidebarIconBtn(s.pal, key, title, "", icon, false, disabled).OnClick(onClick)
						})
					}
					navBtn("nav-back", s.trSig("Back"), kubai.ChevronLeft(), navBackDisabled, s.navBack)
					navBtn("nav-forward", s.trSig("Forward"), kubai.ChevronRight(), navFwdDisabled, s.navForward)
				})
			})

			// ── New session (or New Agent CLI in CLI mode) + search ──
			ui.Column().Style(style.Padding(4, 12, 4, 12), style.Gap(6), style.NoShrink(true)).Children(func() {
				ui.Show(rx.cliMode.Get, func() {
					ui.Row().Style(style.Width(style.Fill)).Children(func() {
						s.sidebarNewCLIButton()
					})
				}, func() {
					nbHovered := ui.NewSignal(false)
					nb := ui.ButtonBase().Key("new-session").Label(s.trSig("New session")).
						Disabled(func() bool { return !rx.connected.Get() }).
						Style(
							style.Width(style.Fill), style.Height(34),
							style.Padding(0, 8, 0, 11), style.Gap(8),
							style.Radius(radiusControl), style.Align(style.Center),
							style.Cursor(style.CursorPointer),
							style.Disabled(style.Opacity(0.5), style.Cursor(style.CursorNotAllowed)),
							s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
						)
					nb.OnHover(nbHovered.Set)
					ui.Effect(func() {
						_ = nbHovered.Get()
						_ = s.pal()
						nb.Repaint()
					})
					nb.Draw(func(pt *ui.Painter, r ui.Rect) {
						p := s.palPeek()
						hov := nbHovered.Peek()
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
							pt.Fill(ui.Rect{X: r.X + 4, Y: r.Y + 0.5, W: max(float32(0), r.W-8), H: 1}, style.RGBA(255, 255, 255, 0.36), 0.5)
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
						ui.Icon(kubai.SquarePen()).Style(style.FontSize(15), style.TextColor(style.Hex("#FFFFFF")), style.NoShrink(true))
						ui.Text(s.trSig("New session")).Style(style.FontSize(13), style.FontWeight(620), style.TextColor(style.Hex("#FFFFFF")), style.SingleLine(true), style.Grow(1))
						nebulaKbd(shortcut("N"), style.Hex("#FFFFFF"), style.Hex("#FFFFFF").Alpha(0.34))
					}).OnClick(openNewSession)
				})

				searchRow := ui.Row().Style(style.Width(style.Fill), style.Height(34), style.Padding(0, 8, 0, 11), style.Gap(8), style.Align(style.Center))
				styleGlassField(searchRow, s.pal, nil)
				searchRow.Children(func() {
					ui.Icon(kubai.Search()).Style(
						style.FontSize(14),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.NoShrink(true),
					)
					in := glassTextInput(s.pal, rx.search).
						Placeholder(s.trSig("Search sessions or commands…")).
						OnChange(func() { s.search = rx.search.Peek() })
					in.Label(s.trSig("Search sessions")).FocusRing(false).Style(
						style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.Grow(1),
						style.MinWidth(0),
						style.FontSize(12.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					)
					if s.searchFocus {
						s.searchFocus = false
						in.AutoFocus()
					}
					ui.Watch(rx.searchFocusRev.Get, func(rev, prev uint64) {
						if rev > 0 && rev != prev {
							s.searchFocus = false
							in.Focus()
						}
					})
					ui.Show(func() bool { return rx.search.Get() != "" }, func() {
						clr := ui.ButtonBase().Key("clear-search").Label(s.trSig("Clear search")).Style(
							style.Width(18), style.Height(18),
							style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
							style.NoShrink(true), style.Cursor(style.CursorPointer),
							style.Background(style.Transparent),
							s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }),
						)
						clr.Children(func() {
							ui.Icon(kubai.X()).Style(
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
						}).OnClick(func() {
							s.setSearch("")
							s.requestSearchFocus()
						})
					}, func() {
						nebulaKbd(
							shortcut("K"),
							s.palColor(func(p palette) style.Color { return p.TextMuted }),
							s.palColor(func(p palette) style.Color { return p.Border }),
						)
					})
				})
			})

			s.sidebarModeNav()

			ui.Show(rx.cliMode.Get, func() {
				s.sidebarCLIWorkspaceBody()
			}, func() {
				// ── Projects header + filter popover ──
				ui.Row().Style(style.Padding(12, 14, 6, 16), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Text(s.trSig("Projects")).Style(
						style.FontSize(11), style.FontWeight(600),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true), style.Grow(1),
					)
					addBtn := ui.ButtonBase().Key("add-project").Label(s.trSig("Add project")).
						Disabled(func() bool { return !rx.connected.Get() }).
						Style(
							style.Width(20), style.Height(20),
							style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
							style.Cursor(style.CursorPointer),
							style.Background(style.Transparent),
							s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }),
							style.Disabled(style.Opacity(0.45), style.Cursor(style.CursorNotAllowed)),
						)
					addBtn.Children(func() {
						ui.Icon(kubai.FolderPlus()).Style(
							style.FontSize(13),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
					}).OnClick(s.pickProject)
					overlay.Tooltip(addBtn, s.trSig("Add project"), overlay.TooltipProps{})
				})

				ui.Show(func() bool {
					_ = rx.projects.Get()
					_ = rx.snapshotRev.Get()
					return len(s.sortedVisibleProjects()) > 0
				}, func() {
					// Searchable selector instead of chips: scales to any number of projects.
					ui.Row().Style(style.Padding(0, 12, 0, 12), style.NoShrink(true)).Children(func() {
						s.sidebarProjectFilterPopover(true)
					})
				})

				type nebulaSidebarData struct {
					hasProjects   bool
					query         string
					activeThreads []domain.Thread
					liveThreads   []domain.Thread
					dayGroups     []sidebarDayGroup
				}
				sidebarDataMemo := ui.NewMemoFunc(func() nebulaSidebarData {
					_ = rx.projects.Get()
					_ = rx.threads.Get()
					_ = rx.runs.Get()
					_ = rx.runsRev.Get()
					_ = rx.approvals.Get()
					_ = rx.snapshotRev.Get()
					_ = rx.filterProject.Get()
					_ = rx.filterActiveOnly.Get()
					q := strings.ToLower(strings.TrimSpace(rx.search.Get()))
					hasProjs := len(s.snapshot.Projects) > 0
					var active []domain.Thread
					if hasProjs {
						active, _ = s.splitInboxThreads(q)
					}
					live, groups := s.groupSidebarThreads(active, c.Now())
					return nebulaSidebarData{
						hasProjects:   hasProjs,
						query:         q,
						activeThreads: active,
						liveThreads:   live,
						dayGroups:     groups,
					}
				}, nil)
				queryFn := func() string { return sidebarDataMemo.Get().query }

				ui.ScrollView().Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Padding(0, 4, 0, 0)).ScrollbarInsets(style.Pad(4, 0, 6, 0)).Children(func() {
					ui.Row().Key("sidebar-running-filter").Style(style.Width(style.Fill), style.Padding(10, 12, 4, 18), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						cntEl := ui.Text(func() string {
							_ = rx.language.Get()
							return fmt.Sprintf("%s · %d", s.tr("In progress"), len(sidebarDataMemo.Get().liveThreads))
						}).Key("sb-live-count").Style(
							style.FontSize(11), style.FontWeight(620), style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true), style.Grow(1),
						)
						cntEl.ContentTransition(ui.ContentTransition{Animation: ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut}})

						ro := ui.ButtonBase().Key("filter-running-only").Label(s.trSig("Running only")).Style(
							style.Height(20), style.Padding(0, 6), style.Radius(6),
							style.Align(style.Center), style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								if rx.filterActiveOnly.Get() {
									return style.Of(
										style.Background(p.AccentSurface),
										style.TextColor(p.Accent),
										p.TransitionAttr,
									)
								}
								return style.Of(
									style.Background(style.Transparent),
									style.TextColor(p.TextSubtle),
									style.Hover(style.Background(p.SurfaceHover), style.TextColor(p.TextMuted)),
									p.TransitionAttr,
								)
							}),
						)
						ro.Children(func() {
							ui.Text(s.trSig("Running only")).Style(style.FontSize(11), style.FontWeight(500), style.SingleLine(true))
						}).OnClick(func() {
							s.setFilterActiveOnly(!rx.filterActiveOnly.Peek())
						})
					})

					listCol := ui.Column().Key("nebula-sb-list").Style(style.Width(style.Fill), style.Padding(0, 8, 10, 8), style.Gap(2))
					listCol.Children(func() {
						ui.Show(func() bool { return !sidebarDataMemo.Get().hasProjects }, func() {
							ui.Column().Style(
								style.Margin(6, 8), style.Padding(20, 14), style.Gap(10),
								style.Radius(12), style.Align(style.Center),
								style.Background(s.palColor(func(p palette) style.Color { return p.Surface })),
								style.BorderWidth(1),
								style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderStrong })),
								style.BorderStyle(style.Dashed),
							).Children(func() {
								ui.Text(s.trSig("No projects yet.")).Style(
									style.FontSize(13), style.FontWeight(580),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								)
								ui.Text(s.trSig("Import a local folder or Git repository to start creating sessions.")).Style(
									style.FontSize(12), style.LineHeight(1.45),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.TextAlign(style.Center),
								)
								nebulaSecondaryButton(s.pal, "sidebar-empty-add-proj", s.trSig("Add project"), kubai.FolderPlus(), 28, func() bool { return !rx.connected.Get() }, s.pickProject)
							})
						}, func() {
							ui.Show(func() bool { return len(sidebarDataMemo.Get().activeThreads) == 0 }, func() {
								msgFn := func() string {
									_ = rx.language.Get()
									_ = rx.filterProject.Get()
									d := sidebarDataMemo.Get()
									if d.query != "" || len(s.activeFilterProjectIDs()) > 0 || rx.filterActiveOnly.Get() {
										return s.tr("No matching sessions.")
									}
									return s.tr("No sessions yet")
								}
								ui.Box().Key("sb-empty-state").Style(
									style.Width(style.Fill),
									style.Dynamic(func() style.Attr { return sidebarGroupHeaderTransition(s.pal(), s.reduceMotion()) }),
								).Children(func() {
									nebulaEmptyState(s.pal, kubai.Search(), msgFn, "", "", nil)
								})
							}, func() {
								liveIDsMemo := ui.NewMemoFunc(func() []string {
									return threadIDsOf(sidebarDataMemo.Get().liveThreads)
								}, slices.Equal)
								ui.For(liveIDsMemo, func(id string) string { return id }, func(id string) {
									s.nebulaSessionRow(id, queryFn)
								})

								daySpecs := []struct {
									idx   int
									key   string
									label string
								}{
									{0, "today", "Today"},
									{1, "yesterday", "Yesterday"},
									{2, "earlier", "Earlier"},
								}
								for _, ds := range daySpecs {
									spec := ds
									dayIDsMemo := ui.NewMemoFunc(func() []string {
										groups := sidebarDataMemo.Get().dayGroups
										if spec.idx < len(groups) {
											return threadIDsOf(groups[spec.idx].threads)
										}
										return nil
									}, slices.Equal)
									ui.Show(func() bool { return len(dayIDsMemo.Get()) > 0 }, func() {
										ui.Row().Key("sb-group-"+spec.key).Style(
											style.Width(style.Fill), style.Height(26),
											style.Padding(8, 10, 0, 10), style.Align(style.Center), style.NoShrink(true),
											style.Dynamic(func() style.Attr { return sidebarGroupHeaderTransition(s.pal(), s.reduceMotion()) }),
										).Children(func() {
											ui.Text(s.trSig(spec.label)).Style(
												style.FontSize(11), style.FontWeight(620),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true),
											)
										})
										ui.For(dayIDsMemo, func(id string) string { return id }, func(id string) {
											s.nebulaSessionRow(id, queryFn)
										})
									})
								}
							})
						})
					})

					glideActiveSig := ui.NewSignal(false)
					s.attachSidebarSelectionGlide(listCol, func() []domain.Thread {
						return sidebarDataMemo.Get().activeThreads
					}, s.reduceMotion, glideActiveSig)
				})
			})

			// ── Footer: appearance + settings ──
			ui.Row().Style(
				style.NoShrink(true), style.Height(42),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.SidebarBorder })),
				style.Padding(0, 10), style.Gap(4),
				style.Align(style.Center),
				style.BorderWidth(1, 0, 0, 0),
			).Children(func() {
				ui.Spacer()
				themeTip := func() string {
					_ = rx.language.Get()
					if s.pal().Dark {
						return s.tr("Switch to light mode")
					}
					return s.tr("Switch to dark mode")
				}
				var narrowThemeBtn ui.Element
				narrowThemeBtn = sidebarIconBtn(s.pal, "toggle-appearance", themeTip, "", kubai.Contrast(), false, false)
				narrowThemeBtn.KeepFocus().OnClick(func() {
					s.toggleAppearanceFrom(s.palPeek(), narrowThemeBtn.Bounds())
				})
				sidebarIconBtn(s.pal, "settings-button", s.trSig("Settings"), "mod+comma", kubai.SlidersHorizontal(), false, false).
					OnClick(func() { s.openSettings(-1, "") })
			})
		})
	})
}

func nebulaKbd[C1, C2 style.ColorValue](label string, fg C1, border C2) {
	ui.Row().Style(
		style.Height(18), style.Padding(0, 5), style.Radius(5),
		style.Align(style.Center), style.NoShrink(true),
		style.BorderWidth(1), style.BorderColor(border),
	).Children(func() {
		ui.Text(label).Style(style.Font(defaultCodeFont), style.FontSize(10), style.TextColor(fg), style.SingleLine(true))
	})
}

// nebulaSessionStatus maps a thread to the phase-aware status badge (label + hue).
func (s *desktop) nebulaSessionStatus(p palette, t domain.Thread, state domain.State) (string, style.Color) {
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
func (s *desktop) sidebarLiveActivityText(t domain.Thread, phase orbPhase, now, activity time.Time) string {
	if phase == phaseToolWait {
		return orbPhaseShortBadge(phase, s.isZH())
	}
	if run, ok := s.active(t.ID); ok {
		if elapsed, ok := liveRunElapsed(run, now); ok {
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
// is waiting on user approval / confirmation.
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
			arcCol = style.Hex("#A78BFA")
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
	pt.Border(trackR, trackCol, strokeW*0.92, rad)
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

func projectAccentColor(proj domain.Project, dark bool) style.Color {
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
func sidebarProjectTag(p palette, proj domain.Project, maxW float32, emphasized, compact bool) {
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
	sizeAttr := style.Shrink(1)
	if maxW > 0 {
		sizeAttr = style.Of(style.MaxWidth(maxW), style.NoShrink(true))
	}
	ui.Row().Style(style.Gap(gap), style.Align(style.Center), style.MinWidth(0), sizeAttr).Children(func() {
		ui.Box().Style(style.Width(dotSz), style.Height(dotSz), style.Radius(dotSz/2), style.NoShrink(true), style.Background(dotCol.Alpha(dotAlpha)))
		ui.Text(name).Style(style.FontSize(fontSz), style.FontWeight(530), style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
	})
}

// sidebarProjectBranchMeta renders the unified inline "● Project · branch" metadata pair
// shared across active, live, and settled sidebar rows. The project name is protected up
// to maxProjW while long branch names truncate gracefully with ellipsis.
func sidebarProjectBranchMeta(p palette, proj domain.Project, branch string, maxProjW float32, emphasized, compact bool) {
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
		sidebarProjectTag(p, proj, w, emphasized, compact)
	}
	if showBranch {
		if projName != "" {
			ui.Text("·").Style(style.FontSize(fontSz), style.TextColor(p.TextSubtle.Alpha(0.48)), style.SingleLine(true), style.NoShrink(true))
		}
		ui.Text(branch).Style(style.FontSize(fontSz), style.FontWeight(450), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
	}
}

// isSingleProjectSidebarView reports whether every visible session in the sidebar
// belongs to a single project (either only 1 visible project exists, or the user
// explicitly filtered to 1 project). In that case, repeating "• Project · main"
// under every completed session adds clutter without signal.
func (s *desktop) isSingleProjectSidebarView() bool {
	return len(s.sortedVisibleProjects()) <= 1 || len(s.activeFilterProjectIDs()) == 1
}

func threadIDsOf(threads []domain.Thread) []string {
	if len(threads) == 0 {
		return nil
	}
	ids := make([]string, len(threads))
	for i, th := range threads {
		ids[i] = th.ID
	}
	return ids
}

type sbRowMeta struct {
	title     string
	runtime   string
	state     domain.State
	phase     orbPhase
	activity  time.Time
	rawBranch string
	running   bool
	live      bool
	waiting   bool
	working   bool
	canSettle bool
	hasStatus bool
	titleGen  bool
}

type sbRingState struct {
	angle    float64
	lastTick time.Time
}

// nebulaSessionRow renders one session in the Classic Codex App sidebar:
// strictly uniform 36px single-line rows for both running and idle sessions,
// with a clean minimal Codex spinner replacing the leading icon while active.
// Keyed strictly by threadID so draft/metadata updates never tear down or replay
// the row's enter transition while typing.
func (s *desktop) nebulaSessionRow(threadID string, query func() string) {
	rx := s.rxInit()
	reg := s.sidebarGlideReg()

	lookupThread := func() domain.Thread {
		t, _ := s.thread(threadID)
		return t
	}

	selectedFn := func() bool {
		return rx.selectedSel.Is(threadID) && !rx.composingNew.Get() && rx.workbenchMode.Get() == workbenchSessions
	}
	selectedPeek := func() bool {
		return s.visibleSessionSelection() == threadID
	}

	rowMeta := ui.NewMemo(func() sbRowMeta {
		_ = rx.threads.Get()
		_ = rx.runsRev.Get()
		_ = rx.approvals.Get()
		_ = rx.projects.Get()
		_ = rx.titleGenRev.Get()

		t := lookupThread()
		proj := s.projectFor(t.ProjectID)
		state := s.threadState(threadID)
		phase := s.threadOrbPhase(t, state)
		activity := s.threadActivityTime(threadID)
		rawBranch := strings.TrimSpace(t.Branch)
		if rawBranch == "" {
			rawBranch = strings.TrimSpace(proj.Branch)
		}
		running := state == domain.Running || state == domain.Dispatching
		live := s.threadIsLive(t)
		// Waiting on approval / confirmation reads as paused amber dot, never spinning.
		waiting := phase == phaseApproval || phase == phaseConfirm || s.threadHasPendingApproval(threadID)
		working := running && !waiting
		canSettle := !running && state != domain.Cancelling && state != domain.NeedsReconcile && state != domain.Queued
		hasStatus := state == domain.Failed || state == domain.Interrupted || state == domain.Queued
		return sbRowMeta{
			title:     t.Title,
			runtime:   t.Runtime,
			state:     state,
			phase:     phase,
			activity:  activity,
			rawBranch: rawBranch,
			running:   running,
			live:      live,
			waiting:   waiting,
			working:   working,
			canSettle: canSettle,
			hasStatus: hasStatus,
			titleGen:  s.titleGenInFlight[threadID],
		}
	})

	moreOpen := ui.NewSignal(false)
	rowHover := ui.NewSignal(false)
	hoveredFn := func() bool { return rowHover.Get() || moreOpen.Get() }

	var lastActionAt time.Time
	row := ui.ButtonBase().Key(threadID).Label(func() string { return rowMeta.Get().title }).Style(
		style.Width(style.Fill),
		style.Radius(radiusControl),
		style.Height(36),
		style.Padding(0, 10, 0, 22),
		style.Margin(0, 0, 0, 0),
		style.Align(style.Center),
		style.Justify(style.Start),
		style.Cursor(style.CursorPointer),
		style.BorderWidth(1),
		style.BorderColor(style.Transparent),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			bg := style.Transparent
			if !selectedFn() && hoveredFn() {
				bg = p.SidebarRowHover
			}
			return style.Of(
				style.Background(bg),
				sidebarRowTransition(p, s.reduceMotion()),
			)
		}),
	)
	row.OnHover(rowHover.Set)

	reg.setRowEl(threadID, row)
	ui.OnCleanup(func() {
		reg.delRowEl(threadID, row)
		delete(s.sidebarRowRects, threadID)
	})
	ui.Watch(row.Size().Get, func(_, _ ui.Size) {
		if bounds := row.LayoutBounds(); bounds.H > 10 {
			if s.sidebarRowRects == nil {
				s.sidebarRowRects = make(map[string]ui.Rect)
			}
			s.sidebarRowRects[threadID] = bounds
		} else {
			delete(s.sidebarRowRects, threadID)
		}
		bumpU64(reg.layoutRev)
	})

	// Selected backdrop is painted smoothly by attachSidebarSelectionGlide
	// (or in row.Draw below on the initial frame before row bounds are captured).
	row.Draw(func(pt *ui.Painter, r ui.Rect) {
		if !selectedPeek() || reg.glideActive.Peek() || s.sidebarGlideActive {
			return
		}
		paintLiquidActivePill(pt, r, radiusControl, s.palPeek(), 1)
	})
	ui.Effect(func() {
		_ = selectedFn()
		_ = reg.glideActive.Get()
		_ = s.pal()
		row.Repaint()
	})

	titleStyle := func() (int, style.Color) {
		p := s.pal()
		m := rowMeta.Get()
		switch {
		case selectedFn():
			return 600, p.Text
		case m.live:
			return 560, p.Text
		case hoveredFn():
			return 540, p.Text
		default:
			return 510, p.Text.Alpha(0.92)
		}
	}

	readQuery := func() string {
		if query == nil {
			return ""
		}
		return query()
	}

	renderTitleText := func() {
		ui.Show(func() bool { return readQuery() != "" }, func() {
			ui.Box().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
				ui.Dynamic(func() {
					w, col := titleStyle()
					renderHighlightedLabel(s.pal(), rowMeta.Get().title, readQuery(), 13.5, w, col)
				})
			})
		}, func() {
			ui.Text(func() string { return rowMeta.Get().title }).Style(
				style.FontSize(13.5),
				style.SingleLine(true),
				style.Ellipsis("…"),
				style.MinWidth(0),
				style.Grow(1),
				style.Dynamic(func() style.Attr {
					w, col := titleStyle()
					return style.Of(style.FontWeight(style.Weight(w)), style.TextColor(col))
				}),
			)
		})
	}

	row.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(8.5), style.Align(style.Center)).Children(func() {
			// Fixed 18×18 leading icon slot: crisp 14px Codex spinner while working,
			// calm amber dot while awaiting approval, frameless 14.5px brand icon when idle.
			tile := ui.Box().Key("sb-tile-"+threadID).Style(
				style.Width(18), style.Height(18),
				style.Align(style.Center), style.Justify(style.Center),
				style.NoShrink(true),
			)

			initMeta := rowMeta.Peek()
			ringAnim := ui.Animation{Duration: 240 * time.Millisecond, Ease: motion.SoftEase}
			ringOpAnim := ui.NewAnimated(boolToF32(initMeta.live && initMeta.working), ringAnim)
			type ringWatchKey struct {
				spinning bool
				instant  bool
			}
			ui.Watch(func() ringWatchKey {
				m := rowMeta.Get()
				p := s.pal()
				return ringWatchKey{
					spinning: m.live && m.working,
					instant:  s.reduceMotion() || p.InstantTransition || p.Transition == nil,
				}
			}, func(cur, _ ringWatchKey) {
				target := boolToF32(cur.spinning)
				if cur.instant {
					ringOpAnim.Jump(target)
				} else {
					ringOpAnim.Animate(target, ui.Animation{Duration: 240 * time.Millisecond, Ease: motion.SoftEase})
				}
			})

			ringSt := &sbRingState{}
			tile.DrawOver(func(pt *ui.Painter, r ui.Rect) {
				ringOp := clampF32(ringOpAnim.Peek(), 0, 1)
				if ringOp <= 0.01 {
					ringSt.lastTick = time.Time{}
					return
				}
				rm := s.reduceMotionPeek()
				nowPt := pt.Now()
				if !rm {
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
				paintSidebarMiniSpinner(pt, r.X+r.W/2, r.Y+r.H/2, 6.0, 1.7, float32(ringSt.angle), ringOp, s.palPeek())
			})
			ui.Effect(func() {
				_ = ringOpAnim.Get()
				_ = s.pal()
				_ = s.reduceMotion()
				tile.Repaint()
			})

			iconFadeStyle := style.Dynamic(func() style.Attr {
				return sidebarCrossfadeTransition(s.pal(), s.reduceMotion(), 0.78, 0)
			})
			tile.Children(func() {
				ui.Show(func() bool {
					m := rowMeta.Get()
					return m.live && m.waiting
				}, func() {
					ui.Box().Key("sb-wait-wrap-"+threadID).Style(
						style.Position(style.Absolute),
						style.Width(style.Fill), style.Height(style.Fill),
						style.Align(style.Center), style.Justify(style.Center),
						iconFadeStyle,
					).Children(func() {
						ui.Box().Style(
							style.Width(13), style.Height(13), style.Radius(6.5),
							style.Align(style.Center), style.Justify(style.Center),
							style.Background(s.palColor(func(p palette) style.Color { return p.WaitAccent.Alpha(0.20) })),
						).Children(func() {
							ui.Box().Style(
								style.Width(6.5), style.Height(6.5), style.Radius(3.25),
								style.Background(s.palColor(func(p palette) style.Color { return p.WaitAccent })),
							)
						})
					})
				})

				ui.Show(func() bool { return !rowMeta.Get().live }, func() {
					ui.Box().Key("sb-logo-wrap-"+threadID).Style(
						style.Position(style.Absolute),
						style.Width(style.Fill), style.Height(style.Fill),
						style.Align(style.Center), style.Justify(style.Center),
						iconFadeStyle,
					).Children(func() {
						ui.DynamicOn(func() string { return rowMeta.Get().runtime }, func(rt string) {
							if hasBrandLogo(rt) {
								runtimeLogoTinted(rt, 14.5, func() style.Color {
									return agentColors(rt, s.pal().Dark).LogoMono
								})
							} else {
								name := runtimeName(rt)
								if name == "" {
									name = rt
								}
								ui.Text(monogramLetters(name)).Style(
									style.FontSize(10), style.FontWeight(750),
									style.TextColor(func() style.Color { return agentColors(rt, s.pal().Dark).Acc }),
									style.SingleLine(true),
								)
							}
						})
						ui.Show(func() bool { return rowMeta.Get().hasStatus }, func() {
							ui.Box().Style(
								style.Position(style.Absolute),
								style.Right(-1), style.Bottom(-1),
								style.Width(6.5), style.Height(6.5), style.Radius(3.25),
								style.BorderWidth(1.2),
								style.BorderColor(s.palColor(func(p palette) style.Color { return p.Sidebar })),
								style.Background(func() style.Color {
									p := s.pal()
									switch rowMeta.Get().state {
									case domain.Failed:
										return p.Danger
									case domain.Queued:
										return p.Accent
									default:
										return p.Warning
									}
								}),
							)
						})
					})
				})
			})

			// Clean single-line title + right-aligned live elapsed time / status / timestamp.
			ui.Row().Key("sb-text-"+threadID).Style(style.Grow(1), style.MinWidth(0), style.Height(22), style.Gap(7), style.Align(style.Center)).Children(func() {
				ui.Show(func() bool { return rowMeta.Get().titleGen }, func() {
					ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(5), style.Align(style.Center)).Children(func() {
						paintBreathingIcon(
							"title-gen-pulse-"+threadID,
							kubai.Sparkles(),
							13, 12,
							s.palColor(func(p palette) style.Color { return p.Accent }),
							s.reduceMotion,
						)
						renderTitleText()
					})
				}, func() {
					renderTitleText()
				})

				// Hover (or an open More menu) swaps the trailing time for Archive + More inside a fixed 20px slot (0px height jump).
				ui.Show(hoveredFn, func() {
					ui.Row().Style(style.Gap(1), style.Align(style.Center), style.NoShrink(true), style.Margin(0, -2, 0, 0)).Children(func() {
						ui.Show(func() bool { return rowMeta.Get().canSettle }, func() {
							settleBtn := ui.ButtonBase().Key("settle-"+threadID).Label(s.trSig("Archive session")).Style(
								style.Width(20), style.Height(20),
								style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
								style.NoShrink(true), style.Cursor(style.CursorPointer),
								style.Background(style.Transparent),
								s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }),
							)
							settleBtn.Children(func() {
								ui.Icon(kubai.Archive()).Style(
									style.FontSize(12.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								)
							})
							overlay.Tooltip(settleBtn, s.trSig("Archive session"), overlay.TooltipProps{})
							settleBtn.OnClick(func() {
								lastActionAt = time.Now()
								if curT := lookupThread(); curT.ID != "" {
									s.confirmArchiveThread(curT)
								}
							})
						})

						items := func() []overlay.MenuItem {
							_ = rx.language.Get()
							_ = rx.filterProject.Get()
							_ = rx.prefsRev.Get()
							m := rowMeta.Get()
							return s.threadMenuItems(lookupThread(), m.rawBranch, false)
						}
						liquidDropdownMenu("more-menu-"+threadID, moreOpen, items, s.pal, s.themeWaveActive, func(tr ui.Element) {
							tr.Label(s.trSig("More actions")).Style(
								style.Width(20), style.Height(20),
								style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
								style.NoShrink(true), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									if moreOpen.Get() {
										return style.Background(p.SurfaceHover)
									}
									return style.Of(
										style.Background(style.Transparent),
										style.Hover(style.Background(p.SurfaceHover)),
									)
								}),
							)
							tr.ObserveInput(func(ev ui.InputEvent) {
								if ev.Kind == ui.InputPointerUp {
									lastActionAt = time.Now()
								}
							})
							tr.Children(func() {
								ui.Icon(kubai.Ellipsis()).Style(
									style.FontSize(12.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								)
							})
						}, func(key string) {
							lastActionAt = time.Now()
							if curT := lookupThread(); curT.ID != "" {
								s.handleThreadMenu(key, curT, s.threadRawBranch(curT), false)
							}
						})
					})
				}, func() {
					ui.Show(func() bool {
						m := rowMeta.Get()
						return !m.live && m.state == domain.Failed
					}, func() {
						ui.Text(s.trSig("Failed")).Style(
							style.FontSize(10.5), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })),
							style.SingleLine(true), style.NoShrink(true),
						)
					})

					timeTextFn := func() string {
						_ = rx.language.Get()
						m := rowMeta.Get()
						p := s.pal()
						now := s.windowNow()
						t := lookupThread()
						switch {
						case m.live && m.waiting:
							label, _ := s.nebulaSessionStatus(p, t, m.state)
							return label
						case m.live:
							return s.sidebarLiveActivityText(t, m.phase, now, m.activity)
						default:
							return s.sidebarRowTime(now, m.activity)
						}
					}
					ui.Show(func() bool { return timeTextFn() != "" }, func() {
						ui.Text(timeTextFn).Key("sb-time-"+threadID).Style(
							style.FontSize(11),
							style.FontFeatures("tnum"),
							style.SingleLine(true),
							style.NoShrink(true),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								m := rowMeta.Get()
								switch {
								case m.live && m.waiting:
									return style.Of(style.FontWeight(600), style.TextColor(p.WaitAccent))
								case m.live:
									liveCol := p.RunAccent.Alpha(0.88)
									if p.Mono {
										liveCol = p.TextMuted
									} else if p.Nebula {
										if p.Dark {
											liveCol = style.Hex("#C4B5FD")
										} else {
											liveCol = p.Primary.Alpha(0.90)
										}
									}
									return style.Of(style.FontWeight(520), style.TextColor(liveCol))
								default:
									return style.Of(style.FontWeight(450), style.TextColor(p.TextSubtle.Alpha(0.72)))
								}
							}),
						)
					})
				})
			})
		})
	})

	row.OnClick(func() {
		if !lastActionAt.IsZero() && time.Since(lastActionAt) < 120*time.Millisecond {
			return
		}
		if curT := lookupThread(); curT.ID != "" {
			s.selectThread(curT)
			s.setNarrowPage(1)
		}
	})
	s.threadContextMenu(row, lookupThread(), rowMeta.Peek().rawBranch, false)
	ui.Dynamic(func() {
		var tree sidebarDAGTree
		if rx.desktopDAGTree != nil {
			tree = rx.desktopDAGTree.Get()
		} else {
			tree = s.desktopSidebarDAGTreeReactive()
		}
		s.sidebarDAGCallerGroup(tree, "thread:"+threadID, 14)
	})
}
