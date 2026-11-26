package ui

import (
	"time"

	"vortex/internal/app"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
)

const (
	wbStageRevealDur    = 190 * time.Millisecond
	wbSidebarRevealDur  = 180 * time.Millisecond
	cliSubViewRevealDur = 170 * time.Millisecond
	cliAgentPopDur      = 175 * time.Millisecond
	cliComposeStagDur   = 240 * time.Millisecond
)

// workbenchModeOrder assigns a deterministic left-to-right / top-to-bottom visual order
// so directional stage transitions glide naturally between GUI, CLI, Board, and DAG views.
func workbenchModeOrder(mode string) int {
	switch mode {
	case workbenchSessions:
		return 0
	case workbenchCLI:
		return 1
	case workbenchBoard:
		return 2
	case workbenchDAG:
		return 3
	default:
		return 0
	}
}

func (s *desktop) workbenchStageKey(tID string) (key string, order int, horizontal bool) {
	if s.composingNew {
		return "gui:new", 0, true
	}
	mode := s.workbench.mode
	order = workbenchModeOrder(mode)
	// GUI (0) <-> CLI (1) glides horizontally like switching primary workbench workspaces;
	// Task Board (2) / DAG Studio (3) glide vertically as overlay workspace stages.
	horizontal = (mode == workbenchSessions || mode == workbenchCLI) &&
		(s.workbench.lastStageOrder == 0 || s.workbench.lastStageOrder == 1)
	if mode == workbenchSessions {
		return "gui:sessions", order, horizontal
	}
	return "wb:" + mode, order, horizontal
}

// applyDirectionalReveal applies a pure GPU 2D translation without allocating offscreen
// opacity/scale saveLayers on large containers, keeping GUI <-> CLI transitions at full frame rate.
func applyDirectionalReveal(el ui.Element, prog, dir float32, horizontal bool, slidePx, _ float32) {
	if prog >= 0.999 {
		return
	}
	inv := 1 - prog
	if dir == 0 {
		dir = 1
	}
	if horizontal {
		el.Translate(inv*slidePx*dir, 0)
	} else {
		el.Translate(0, inv*slidePx*dir)
	}
}

// staggerBandProgress slices a deterministic 0->1 timeline into an eased sub-window
// for staggered entrance choreography while strictly settling to 1.0 (0 FPS).
func staggerBandProgress(rawFrac, startFrac, endFrac float32) float32 {
	if rawFrac >= endFrac {
		return 1
	}
	if rawFrac <= startFrac || endFrac <= startFrac {
		return 0
	}
	t := clamp01((rawFrac - startFrac) / (endFrac - startFrac))
	inv := 1 - t
	return 1 - inv*inv*inv
}

// cliComposeStaggerState drives a one-shot 320ms staggered entrance when opening the CLI Launchpad.
type cliComposeStaggerState struct {
	key       string
	startedAt time.Time
	active    bool
}

func (a *cliComposeStaggerState) evalRaw(c *ui.Context, key string, dur time.Duration, reduceMotion, bypass bool) float32 {
	if reduceMotion || bypass {
		a.key = key
		a.active = false
		return 1
	}
	now := c.Now()
	if a.key != key {
		a.key = key
		a.startedAt = now
		a.active = true
		c.AnimationFrame()
		return 0
	}
	if !a.active {
		return 1
	}
	elapsed := now.Sub(a.startedAt)
	if elapsed >= dur {
		a.active = false
		return 1
	}
	c.AnimationFrame()
	return clamp01(float32(elapsed) / float32(dur))
}

// headerCLIGUISwitch renders the spring-animated [GUI | CLI] sliding capsule toggle
// in the unified top command bar. The floating frosted thumb glides horizontally with
// spring physics between GUI (0) and CLI (1) and settles strictly to 0 FPS.
func (s *desktop) headerCLIGUISwitch(c *ui.Context, p palette) {
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	const (
		segW   float32 = 56
		segH   float32 = 22
		segGap float32 = 2
		padX   float32 = 2.5
	)
	inBaseMode := s.workbench.mode == workbenchSessions || s.workbench.mode == workbenchCLI
	targetPos := float32(0)
	if s.workbench.cliMode {
		targetPos = 1
	}
	targetAlpha := float32(1)
	if !inBaseMode {
		targetAlpha = 0.42
	}

	track := ui.Row(c.Key("hdr-cli-gui-switch")).Height(28).Padding(2, padX).Gap(segGap).Radius(9).
		AlignItems(ui.Center).Shrink(0).Background(p.SidebarControl).Border(1, p.Border)

	var thumbPos, thumbAlpha float32
	if reduceMotion || p.Transition.Duration < 0 || s.themeWave.active {
		thumbPos = track.Jump("cli-gui-pos", targetPos)
		thumbAlpha = track.Jump("cli-gui-alpha", targetAlpha)
	} else {
		thumbPos = clampF32(track.AnimateTo("cli-gui-pos", targetPos, ui.Animation{
			Spring: ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0.14, Precision: 0.004},
		}), -0.08, 1.08)
		thumbAlpha = clampF32(track.AnimateTo("cli-gui-alpha", targetAlpha, ui.Animation{
			Duration:  160 * time.Millisecond,
			Ease:      motion.SoftEase,
			NonMotion: true,
		}), 0, 1)
	}

	track.Draw(func(pt *ui.Painter, r ui.Rect) {
		if thumbAlpha <= 0.01 {
			return
		}
		x := r.X + padX + thumbPos*(segW+segGap)
		y := r.Y + (r.H-segH)/2
		thumbRect := ui.Rect{X: x, Y: y, W: segW, H: segH}
		if !p.Dark {
			pt.Shadow(thumbRect, 6.5, 0, 1, 5, 0, p.Shadow.Alpha(0.32*thumbAlpha))
		}
		pt.Fill(thumbRect, scaleColorAlpha(p.SurfaceRaised, thumbAlpha), 6.5)
		pt.Stroke(thumbRect, scaleColorAlpha(p.Accent.Alpha(0.48), thumbAlpha), 6.5, 1)
	})

	track.Children(func() {
		for _, opt := range []struct {
			cli   bool
			key   string
			label string
			icon  *ui.SVG
		}{
			{false, "hdr-sw-gui", "GUI", lucide.MessageSquare()},
			{true, "hdr-sw-cli", "CLI", lucide.Terminal()},
		} {
			o := opt
			active := s.workbench.cliMode == o.cli && inBaseMode
			btn := ui.ButtonBase(c.Key(o.key)).Label(o.label).
				Width(segW).Height(segH).Gap(4.5).Radius(6.5).Center().
				Cursor(ui.CursorPointer)
			if !reduceMotion {
				btn.Transition(p.Transition)
			}
			fg := p.TextMuted
			icCol := p.IconMuted
			switch {
			case active:
				fg = p.Text
				icCol = p.Accent
			case btn.Hovered():
				btn.Background(p.SurfaceHover.Alpha(0.55))
				fg = p.Text
				icCol = p.Text
			}
			btn.Children(func() {
				ui.Icon(c, o.icon).FontSize(12).TextColor(icCol).Shrink(0)
				fw := 560
				if active {
					fw = 640
				}
				ui.Text(c, o.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
			}).OnClick(func() {
				s.setCLIMode(o.cli)
			})
		}
	})
}

type cliSidebarGlideState struct {
	initialized bool
	tracked     bool
	lastY       float32
	lastH       float32
}

// attachCLISidebarSelectionGlide provides 1:1 spring selection glide parity with GUI mode's
// sidebar: a single floating frosted selection pill and vertical gradient accent ribbon
// smoothly track the active CLI Agent tab and settle strictly to 0 FPS.
func (s *desktop) attachCLISidebarSelectionGlide(listCol ui.Element, p palette, chrome atelierChrome, tabs []app.TernTab, reduceMotion bool) bool {
	if s.workbench.cliTabRects == nil {
		s.workbench.cliTabRects = make(map[string]ui.Rect, len(tabs)+2)
	}
	st := ui.Local(listCol, "cli-sel-glide", func() cliSidebarGlideState { return cliSidebarGlideState{} })

	selectedID := ""
	hasActiveTab := false
	if s.workbench.mode == workbenchCLI && !s.workbench.composingCLI && s.workbench.activeBlockID != "" {
		selectedID = s.workbench.activeBlockID
		for _, tb := range tabs {
			if tb.BlockID == selectedID {
				hasActiveTab = true
				break
			}
		}
	}

	activeRect, hasRowRect := s.workbench.cliTabRects[selectedID]
	hasListRect := s.workbench.cliListRect.W > 40 && s.workbench.cliListRect.H > 10
	hasTarget := hasActiveTab && hasRowRect && hasListRect && activeRect.H > 10
	instant := reduceMotion || p.Transition.Duration < 0 || s.themeWave.active

	glideSpring := ui.Animation{
		Spring: ui.SpringOptions{Duration: 260 * time.Millisecond, Bounce: 0.08, Precision: 0.25},
	}
	fadeAnim := ui.Animation{
		Duration:  150 * time.Millisecond,
		Ease:      motion.SoftEase,
		NonMotion: true,
	}

	var animY, animH, animAlpha float32
	if hasTarget {
		relY := activeRect.Y - s.workbench.cliListRect.Y
		relH := activeRect.H
		if instant || !st.tracked {
			animY = listCol.Jump("cli-sel-y", relY)
			animH = listCol.Jump("cli-sel-h", relH)
			if instant || !st.initialized {
				animAlpha = listCol.Jump("cli-sel-a", 1)
			} else {
				animAlpha = listCol.AnimateTo("cli-sel-a", 1, fadeAnim)
			}
			st.tracked = true
			st.initialized = true
		} else {
			animY = listCol.AnimateTo("cli-sel-y", relY, glideSpring)
			animH = listCol.AnimateTo("cli-sel-h", relH, glideSpring)
			animAlpha = listCol.AnimateTo("cli-sel-a", 1, fadeAnim)
		}
		st.lastY = animY
		st.lastH = animH
	} else {
		if !hasActiveTab {
			st.initialized = true
		}
		if instant || !st.tracked {
			animAlpha = listCol.Jump("cli-sel-a", 0)
		} else {
			animAlpha = listCol.AnimateTo("cli-sel-a", 0, fadeAnim)
		}
		animY = listCol.Jump("cli-sel-y", st.lastY)
		animH = listCol.Jump("cli-sel-h", st.lastH)
		if animAlpha <= 0.01 {
			st.tracked = false
		}
	}

	selBdAlpha := float32(0.32)
	if p.Dark {
		selBdAlpha = 0.40
	}
	selBd := p.AccentFill.Alpha(selBdAlpha)

	listCol.Draw(func(pt *ui.Painter, r ui.Rect) {
		s.workbench.cliListRect = r
		op := clampF32(animAlpha, 0, 1)
		if op <= 0.01 || animH <= 10 {
			return
		}
		pillW := max(float32(0), r.W-16)
		if pillW <= 20 {
			return
		}
		pillR := ui.Rect{X: r.X + 8, Y: r.Y + animY, W: pillW, H: animH}
		pt.Shadow(pillR, 10, 0, 2, 8, 0, p.Shadow.Alpha(0.24*op))
		pt.Fill(pillR, scaleColorAlpha(p.SidebarRowSelected, op), 10)
		pt.Stroke(pillR, scaleColorAlpha(selBd, op), 10, 1)
	})

	listCol.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		op := clampF32(animAlpha, 0, 1)
		if op <= 0.01 || animH <= 18 {
			return
		}
		barH := max(float32(0), animH-18)
		rib := chrome.RibbonGrad
		pt.FillGradient(ui.Rect{X: r.X + 8 + 2.5, Y: r.Y + animY + 9, W: 2.5, H: barH}, ui.LinearGradient{
			Angle: 180,
			Stops: []ui.GradientStop{
				{Color: scaleColorAlpha(rib[0], op), At: 0},
				{Color: scaleColorAlpha(rib[1], op), At: 0.58},
				{Color: scaleColorAlpha(rib[2], op), At: 1},
			},
		}, 1.25)
	})

	return hasTarget
}
