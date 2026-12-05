package ui

import (
	"fmt"
	"math"
	"sync"

	"github.com/egoist/mygo/ui"
)

// kubaiMotionKind identifies one of Kephal's theme-adaptive animated Kubai Line
// status glyphs (sourced from MIT-licensed https://icons.kubai.design/icons/?style=line).
// Every icon is composed of crisp 24x24 vector SVG layers painted with active theme
// primary / secondary / soft-tint colors and smooth per-part micro-motion — zero particles.
type kubaiMotionKind uint8

const (
	kubaiMotionSparkles kubaiMotionKind = iota
	kubaiMotionBrain
	kubaiMotionTerminal
	kubaiMotionRadar
	kubaiMotionPencilLine
	kubaiMotionFlask
	kubaiMotionGlobe
	kubaiMotionHurricane
	kubaiMotionBellRing
	kubaiMotionHourglass
	kubaiMotionListChecks
	kubaiMotionListTodo
	kubaiMotionLoader
	kubaiMotionCircleCheck
	kubaiMotionCircleAlert
	kubaiMotionCirclePause
)

type kubaiMotionColors struct {
	Primary   ui.Color // Main outer strokes
	Secondary ui.Color // Inner detail ("lit") strokes & accents
	Tint      ui.Color // Subtle shell surface tint fill
}

// resolveKubaiThemeColors derives crisp two-tone line-duo colors directly from the
// active Kephal theme palette (FireFly teal+gold, Nebula violet+cyan, Light & Dark)
// plus semantic overrides for waiting, completed, error, and interrupted states.
func resolveKubaiThemeColors(p palette, dark bool, phase orbPhase) kubaiMotionColors {
	if p.Primary.A == 0 && p.Accent.A == 0 {
		p = resolvePalette("spring-missive", dark, ui.Preferences{})
	}
	tintAlpha := float32(0.13)
	if p.Dark {
		tintAlpha = 0.17
	}
	switch phase {
	case phaseApproval, phaseConfirm:
		col := p.WaitAccent
		if col.A == 0 {
			col = p.Warning
		}
		sec := col.Mix(p.Accent2, 0.25)
		return kubaiMotionColors{Primary: col, Secondary: sec, Tint: col.Alpha(tintAlpha)}
	case phaseDone:
		col := p.Success
		if col.A == 0 {
			col = p.OkText
		}
		return kubaiMotionColors{Primary: col, Secondary: col, Tint: col.Alpha(tintAlpha)}
	case phaseError:
		col := p.FailAccent
		if col.A == 0 {
			col = p.Danger
		}
		return kubaiMotionColors{Primary: col, Secondary: col, Tint: col.Alpha(tintAlpha)}
	case phaseInterrupted:
		col := p.TextSubtle
		if col.A == 0 {
			col = p.TextMuted
		}
		return kubaiMotionColors{Primary: col, Secondary: col.Alpha(0.75), Tint: col.Alpha(tintAlpha * 0.7)}
	}

	// Active & Idle phases follow the active theme's signature color harmony.
	var prim, sec ui.Color
	switch {
	case p.Mono && p.Dark:
		prim = ui.Hex("#D4D4DA")
		sec = ui.Hex("#8E8E96")
	case p.Mono:
		prim = ui.Hex("#2F2F33")
		sec = ui.Hex("#6B6B73")
	case p.Spring && p.Dark:
		prim = p.Primary // #4AC2B2 firefly mint-teal
		sec = p.Accent2  // #CBB27D warm champagne firefly gold
	case p.Spring && !p.Dark:
		prim = p.Primary // #117A6D architectural emerald-teal
		sec = p.Primary.Mix(p.Accent2, 0.36)
	case p.Nebula && p.Dark:
		prim = p.Primary.Mix(ui.Hex("#FFFFFF"), 0.14) // luminous nebula violet
		sec = p.Accent                                // #22D3EE electric cyan
	case p.Nebula && !p.Dark:
		prim = p.Primary // #6D28D9 royal violet
		sec = p.Accent   // #0E7490 deep cyan
	default:
		prim = p.RunAccent
		if prim.A == 0 {
			prim = p.Accent
		}
		sec = p.Accent2
		if sec.A == 0 {
			sec = prim
		}
	}
	return kubaiMotionColors{
		Primary:   prim,
		Secondary: sec,
		Tint:      prim.Alpha(tintAlpha),
	}
}

func kubaiKindForOrbPhase(ph orbPhase) kubaiMotionKind {
	switch ph {
	case phaseThinking:
		return kubaiMotionBrain
	case phaseToolShell:
		return kubaiMotionTerminal
	case phaseToolSearch:
		return kubaiMotionRadar
	case phaseToolEdit:
		return kubaiMotionPencilLine
	case phaseToolTest:
		return kubaiMotionFlask
	case phaseToolWeb:
		return kubaiMotionGlobe
	case phaseStreaming:
		return kubaiMotionHurricane
	case phaseApproval:
		return kubaiMotionBellRing
	case phaseConfirm, phaseToolWait:
		return kubaiMotionHourglass
	case phaseDone:
		return kubaiMotionCircleCheck
	case phaseError:
		return kubaiMotionCircleAlert
	case phaseInterrupted:
		return kubaiMotionCirclePause
	default:
		return kubaiMotionSparkles
	}
}

func kubaiKindForOrbMode(mode orbMode) kubaiMotionKind {
	switch mode {
	case orbThinking:
		return kubaiMotionBrain
	case orbWorking:
		return kubaiMotionTerminal
	case orbSearching:
		return kubaiMotionRadar
	case orbSolving:
		return kubaiMotionFlask
	case orbGenerating:
		return kubaiMotionPencilLine
	case orbListening:
		return kubaiMotionGlobe
	case orbWaiting:
		return kubaiMotionHourglass
	default:
		return kubaiMotionSparkles
	}
}

func orbPhaseForOrbMode(mode orbMode) orbPhase {
	switch mode {
	case orbThinking:
		return phaseThinking
	case orbWorking:
		return phaseToolShell
	case orbSearching:
		return phaseToolSearch
	case orbSolving:
		return phaseToolTest
	case orbGenerating:
		return phaseToolEdit
	case orbListening:
		return phaseToolWeb
	case orbWaiting:
		return phaseToolWait
	default:
		return phaseIdle
	}
}

func kubaiStrokeSVG(d string, sw float32, tf, clipPath string) *ui.SVG {
	defs := ""
	clipAttr := ""
	if clipPath != "" {
		defs = fmt.Sprintf(`<defs><clipPath id="c"><path d="%s"/></clipPath></defs>`, clipPath)
		clipAttr = ` clip-path="url(#c)"`
	}
	tfAttr := ""
	if tf != "" {
		tfAttr = fmt.Sprintf(` transform="%s"`, tf)
	}
	raw := fmt.Sprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none">%s<path d="%s" fill="none" stroke="currentColor" stroke-width="%g" stroke-linecap="round" stroke-linejoin="round"%s%s/></svg>`, defs, d, sw, tfAttr, clipAttr)
	return ui.MustParseSVG([]byte(raw))
}

func kubaiFillSVG(d, tf, clipPath string) *ui.SVG {
	defs := ""
	clipAttr := ""
	if clipPath != "" {
		defs = fmt.Sprintf(`<defs><clipPath id="c"><path d="%s"/></clipPath></defs>`, clipPath)
		clipAttr = ` clip-path="url(#c)"`
	}
	tfAttr := ""
	if tf != "" {
		tfAttr = fmt.Sprintf(` transform="%s"`, tf)
	}
	raw := fmt.Sprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none">%s<path d="%s" fill="currentColor"%s%s/></svg>`, defs, d, tfAttr, clipAttr)
	return ui.MustParseSVG([]byte(raw))
}

type kubaiMotionAssets struct {
	// sparkles
	sparklesBigFill   *ui.SVG
	sparklesBigStroke *ui.SVG
	sparklesSmall     *ui.SVG
	// brain
	brainFill   *ui.SVG
	brainStroke *ui.SVG
	brainFolds  *ui.SVG
	// terminal
	termWinFill   *ui.SVG
	termWinStroke *ui.SVG
	termPrompt    *ui.SVG
	termCursor    *ui.SVG
	// radar
	radarRingFill   *ui.SVG
	radarRingStroke *ui.SVG
	radarInner      *ui.SVG
	radarSweep      *ui.SVG
	radarDot        *ui.SVG
	// pencil-line
	pencilFill   *ui.SVG
	pencilStroke *ui.SVG
	pencilBand   *ui.SVG
	pencilInk    *ui.SVG
	// flask
	flaskFill   *ui.SVG
	flaskStroke *ui.SVG
	flaskRim    *ui.SVG
	flaskLiquid *ui.SVG
	// globe
	globeFill    *ui.SVG
	globeRing    *ui.SVG
	globeEquator *ui.SVG
	globeWest    *ui.SVG
	globeEast    *ui.SVG
	// hurricane (Kephal swirl)
	hurrEyeFill   *ui.SVG
	hurrEyeStroke *ui.SVG
	hurrArm0      *ui.SVG
	hurrArm1      *ui.SVG
	// bell-ring
	bellFill    *ui.SVG
	bellStroke  *ui.SVG
	bellRim     *ui.SVG
	bellClapper *ui.SVG
	bellWL      *ui.SVG
	bellWR      *ui.SVG
	// hourglass
	hgFill   *ui.SVG
	hgStroke *ui.SVG
	hgBars   *ui.SVG
	hgSand   *ui.SVG
	// list-checks & list-todo
	listC1    *ui.SVG
	listC2    *ui.SVG
	listBox   *ui.SVG
	listLines [4]*ui.SVG
	// loader (8 radial spokes)
	loaderSpokes [8]*ui.SVG
	// circle-check, circle-alert, circle-pause
	circleRingFill   *ui.SVG
	circleRingStroke *ui.SVG
	circleCheckMark  *ui.SVG
	circleAlertStem  *ui.SVG
	circleAlertDot   *ui.SVG
	circlePauseP1    *ui.SVG
	circlePauseP2    *ui.SVG
}

var (
	kubaiMotionOnce sync.Once
	kubaiAssets     kubaiMotionAssets
)

func getKubaiMotionAssets() *kubaiMotionAssets {
	kubaiMotionOnce.Do(func() {
		const (
			dCircle   = "M3 12A9 9 0 1 1 21 12A9 9 0 1 1 3 12Z"
			dBrain    = "M12 17A3.75 3.75 0 1 1 5.028 15.081A3.75 3.75 0 0 1 5.327 8.281A3.75 3.75 0 0 1 12 4.879A3.75 3.75 0 0 1 18.673 8.281A3.75 3.75 0 0 1 18.972 15.081A3.75 3.75 0 1 1 12 17Z"
			dSparkBig = "M9.441 8.114C10.084 5.831 10.319 5 11 5C11.681 5 11.916 5.831 12.559 8.114L13.154 10.224C13.211 10.424 13.25 10.565 13.343 10.657C13.435 10.75 13.576 10.789 13.776 10.846L15.886 11.441C18.169 12.084 19 12.319 19 13C19 13.681 18.169 13.916 15.886 14.559L13.776 15.154C13.576 15.211 13.435 15.25 13.343 15.343C13.25 15.435 13.211 15.576 13.154 15.776L12.559 17.886C11.916 20.169 11.681 21 11 21C10.319 21 10.084 20.169 9.441 17.886L8.846 15.776C8.789 15.576 8.75 15.435 8.657 15.343C8.565 15.25 8.424 15.211 8.224 15.154L6.114 14.559C3.831 13.916 3 13.681 3 13C3 12.319 3.831 12.084 6.114 11.441L8.224 10.846C8.424 10.789 8.565 10.75 8.657 10.657C8.75 10.565 8.789 10.424 8.846 10.224Z"
			dSparkSm  = "M18.396 3.148C18.646 2.314 18.739 2 19 2C19.261 2 19.354 2.314 19.604 3.148L19.835 3.923C19.858 4 19.875 4.054 19.91 4.09C19.946 4.125 20 4.142 20.077 4.165L20.852 4.396C21.686 4.646 22 4.739 22 5C22 5.261 21.686 5.354 20.852 5.604L20.077 5.835C20 5.858 19.946 5.875 19.91 5.91C19.875 5.946 19.858 6 19.835 6.077L19.604 6.852C19.354 7.686 19.261 8 19 8C18.739 8 18.646 7.686 18.396 6.852L18.165 6.077C18.142 6 18.125 5.946 18.09 5.91C18.054 5.875 18 5.858 17.923 5.835L17.148 5.604C16.314 5.354 16 5.261 16 5C16 4.739 16.314 4.646 17.148 4.396L17.923 4.165C18 4.142 18.054 4.125 18.09 4.09C18.125 4.054 18.142 4 18.165 3.923Z"
			dTermWin  = "M3 10.4C3 8.171 3 6.757 3.879 5.879C4.757 5 6.171 5 8.4 5L15.6 5C17.829 5 19.243 5 20.121 5.879C21 6.757 21 8.171 21 10.4L21 13.6C21 15.829 21 17.243 20.121 18.121C19.243 19 17.829 19 15.6 19L8.4 19C6.171 19 4.757 19 3.879 18.121C3 17.243 3 15.829 3 13.6Z"
			dPencil   = "M6.049 20.061C4.584 20.655 3.919 20.925 3.497 20.503C3.075 20.081 3.345 19.416 3.939 17.951L4.621 16.267L16.996 3.893C17.206 3.683 17.806 3.083 18.551 3.083C19.297 3.083 19.897 3.683 20.107 3.893L20.107 3.893C20.317 4.103 20.917 4.703 20.917 5.449C20.917 6.194 20.317 6.794 20.107 7.004L7.733 19.379Z"
			dFlask    = "M10 3.9C10 3.529 10 3.293 10.146 3.146C10.293 3 10.528 3 10.9 3L13.1 3C13.472 3 13.707 3 13.854 3.146C14 3.293 14 3.529 14 3.9L14 8.505C14 8.71 14 8.861 14.03 8.993C14.061 9.125 14.126 9.262 14.215 9.445L17.802 16.867C18.627 18.573 19.075 19.501 18.605 20.25C18.135 21 17.104 21 15.209 21L8.791 21C6.896 21 5.865 21 5.395 20.25C4.925 19.501 5.373 18.573 6.198 16.867L9.785 9.445C9.874 9.262 9.939 9.125 9.97 8.993C10 8.861 10 8.71 10 8.505Z"
			dBell     = "M6 10C6 6.686 8.686 4 12 4L12 4C15.314 4 18 6.686 18 10L18 15L6 15Z"
			dGlass    = "M7.5 3L16.5 3L13.581 11.083C13.444 11.461 13.345 11.737 13.345 12C13.345 12.263 13.444 12.539 13.581 12.917L16.5 21L7.5 21L10.419 12.917C10.556 12.539 10.655 12.263 10.655 12C10.655 11.737 10.556 11.461 10.419 11.083Z"
		)
		kubaiAssets = kubaiMotionAssets{
			sparklesBigFill:   kubaiFillSVG(dSparkBig, "", ""),
			sparklesBigStroke: kubaiStrokeSVG(dSparkBig, 2, "", ""),
			sparklesSmall:     kubaiFillSVG(dSparkSm, "", ""),

			brainFill:   kubaiFillSVG(dBrain, "", ""),
			brainStroke: kubaiStrokeSVG(dBrain, 2, "", ""),
			brainFolds:  kubaiStrokeSVG("M12 4.879L12 17M5.028 15.081L7.778 14.331M18.972 15.081L16.222 14.331", 2, "", dBrain),

			termWinFill:   kubaiFillSVG(dTermWin, "", ""),
			termWinStroke: kubaiStrokeSVG(dTermWin, 2, "", ""),
			termPrompt:    kubaiStrokeSVG("M7 9L10 12L7 15", 2, "", ""),
			termCursor:    kubaiStrokeSVG("M12.5 15L16.5 15", 2, "", ""),

			radarRingFill:   kubaiFillSVG(dCircle, "", ""),
			radarRingStroke: kubaiStrokeSVG(dCircle, 2, "", ""),
			radarInner:      kubaiStrokeSVG("M7 12A5 5 0 1 1 17 12A5 5 0 1 1 7 12Z", 1.75, "", ""),
			radarSweep:      kubaiStrokeSVG("M12 12L18.364 5.636", 2, "", dCircle),
			radarDot:        kubaiFillSVG("M10.4 12A1.6 1.6 0 1 1 13.6 12A1.6 1.6 0 1 1 10.4 12Z", "", ""),

			pencilFill:   kubaiFillSVG(dPencil, "", ""),
			pencilStroke: kubaiStrokeSVG(dPencil, 2, "", ""),
			pencilBand:   kubaiStrokeSVG("M15.794 5.095L18.905 8.206", 2, "", ""),
			pencilInk:    kubaiStrokeSVG("M13 20L20 20", 2, "", ""),

			flaskFill:   kubaiFillSVG(dFlask, "", ""),
			flaskStroke: kubaiStrokeSVG(dFlask, 2, "", ""),
			flaskRim:    kubaiStrokeSVG("M8 3L16 3", 2, "", ""),
			flaskLiquid: kubaiStrokeSVG("M7.583 14L16.417 14", 2, "", dFlask),

			globeFill:    kubaiFillSVG(dCircle, "", ""),
			globeRing:    kubaiStrokeSVG(dCircle, 2, "", ""),
			globeEquator: kubaiStrokeSVG("M3 12L21 12", 1.85, "", dCircle),
			globeWest:    kubaiStrokeSVG("M12 3A4.6 9 0 0 0 12 21", 1.85, "", dCircle),
			globeEast:    kubaiStrokeSVG("M12 3A4.6 9 0 0 1 12 21", 1.85, "", dCircle),

			hurrEyeFill:   kubaiFillSVG("M8.5 12A3.5 3.5 0 1 1 15.5 12A3.5 3.5 0 1 1 8.5 12Z", "", ""),
			hurrEyeStroke: kubaiStrokeSVG("M8.5 12A3.5 3.5 0 1 1 15.5 12A3.5 3.5 0 1 1 8.5 12Z", 2, "", ""),
			hurrArm0:      kubaiStrokeSVG("M3.993 4.81A8 8 0 0 1 15.5 12", 2, "", ""),
			hurrArm1:      kubaiStrokeSVG("M20.007 19.19A8 8 0 0 1 8.5 12", 2, "", ""),

			bellFill:    kubaiFillSVG(dBell, "", ""),
			bellStroke:  kubaiStrokeSVG(dBell, 2, "", ""),
			bellRim:     kubaiStrokeSVG("M4 15L20 15", 2, "", ""),
			bellClapper: kubaiFillSVG("M10 18.6C10 18.529 10 18.293 10.146 18.146C10.293 18 10.528 18 10.6 18L13.4 18C13.472 18 13.707 18 13.854 18.146C14 18.293 14 18.529 14 18.6L14 19C14 20.105 13.105 21 12 21L12 21C10.895 21 10 20.105 10 19Z", "", ""),
			bellWL:      kubaiStrokeSVG("M3.39 5.985A9.5 9.5 0 0 1 6.151 2.514", 2, "", ""),
			bellWR:      kubaiStrokeSVG("M17.849 2.514A9.5 9.5 0 0 1 20.61 5.985", 2, "", ""),

			hgFill:   kubaiFillSVG(dGlass, "", ""),
			hgStroke: kubaiStrokeSVG(dGlass, 2, "", ""),
			hgBars:   kubaiStrokeSVG("M6 3L18 3M6 21L18 21", 2, "", ""),
			hgSand:   kubaiFillSVG("M9 21L15 21L13.198 18.297C12.704 17.555 12.428 17.142 12 17.142C11.572 17.142 11.296 17.555 10.802 18.297Z", "", ""),

			listC1:  kubaiStrokeSVG("M4 7L5.7 8.7L8.4 4.8", 2.1, "", ""),
			listC2:  kubaiStrokeSVG("M4 17L5.7 18.7L8.4 14.8", 2.1, "", ""),
			listBox: kubaiStrokeSVG("M4 5.9C4 5.529 4 5.293 4.146 5.146C4.293 5 4.529 5 4.9 5L7.1 5C7.471 5 7.707 5 7.854 5.146C8 5.293 8 5.529 8 5.9L8 8.1C8 8.472 8 8.707 7.854 8.854C7.707 9 7.471 9 7.1 9L4.9 9C4.529 9 4.293 9 4.146 8.854C4 8.707 4 8.472 4 8.1Z", 2, "", ""),
			listLines: [4]*ui.SVG{
				kubaiStrokeSVG("M12 4L20 4", 2, "", ""),
				kubaiStrokeSVG("M12 9L20 9", 2, "", ""),
				kubaiStrokeSVG("M12 14L20 14", 2, "", ""),
				kubaiStrokeSVG("M12 19L20 19", 2, "", ""),
			},

			loaderSpokes: [8]*ui.SVG{
				kubaiStrokeSVG("M12 6.5L12 3", 2.15, "", ""),
				kubaiStrokeSVG("M15.889 8.111L18.364 5.636", 2.15, "", ""),
				kubaiStrokeSVG("M17.5 12L21 12", 2.15, "", ""),
				kubaiStrokeSVG("M15.889 15.889L18.364 18.364", 2.15, "", ""),
				kubaiStrokeSVG("M12 17.5L12 21", 2.15, "", ""),
				kubaiStrokeSVG("M8.111 15.889L5.636 18.364", 2.15, "", ""),
				kubaiStrokeSVG("M6.5 12L3 12", 2.15, "", ""),
				kubaiStrokeSVG("M8.111 8.111L5.636 5.636", 2.15, "", ""),
			},

			circleRingFill:   kubaiFillSVG(dCircle, "", ""),
			circleRingStroke: kubaiStrokeSVG(dCircle, 2, "", ""),
			circleCheckMark:  kubaiStrokeSVG("M7.652 12.385L10.705 15.438L16.348 9.24", 2.1, "", ""),
			circleAlertStem:  kubaiStrokeSVG("M12 6.5L12 12.5", 2.1, "", ""),
			circleAlertDot:   kubaiFillSVG("M10.4 16.75A1.6 1.6 0 1 1 13.6 16.75A1.6 1.6 0 1 1 10.4 16.75Z", "", ""),
			circlePauseP1:    kubaiFillSVG("M4.8 5.6C4.8 4.164 5.964 3 7.4 3L7.4 3C8.836 3 10 4.164 10 5.6L10 18.4C10 19.836 8.836 21 7.4 21L7.4 21C5.964 21 4.8 19.836 4.8 18.4Z", "translate(12 12) scale(0.5) translate(-12 -12)", ""),
			circlePauseP2:    kubaiFillSVG("M14 5.6C14 4.164 15.164 3 16.6 3L16.6 3C18.036 3 19.2 4.164 19.2 5.6L19.2 18.4C19.2 19.836 18.036 21 16.6 21L16.6 21C15.164 21 14 19.836 14 18.4Z", "translate(12 12) scale(0.5) translate(-12 -12)", ""),
		}
	})
	return &kubaiAssets
}

// paintKubaiMotionIcon paints a crisp multi-layer Kubai Line vector icon inside dst
// using theme-derived two-tone colors and authentic per-part Kubai micro-animations.
// When animate==false or opacity<=0, renders a clean static composition at 0 FPS.
func paintKubaiMotionIcon(pt *ui.Painter, kind kubaiMotionKind, dst ui.Rect, t float64, cols kubaiMotionColors, opacity float32, animate bool) {
	if opacity <= 0.01 || dst.W < 2 || dst.H < 2 {
		return
	}
	a := getKubaiMotionAssets()
	prim := cols.Primary.Alpha(float32(cols.Primary.A) / 255.0 * opacity)
	sec := cols.Secondary.Alpha(float32(cols.Secondary.A) / 255.0 * opacity)
	tint := cols.Tint.Alpha(float32(cols.Tint.A) / 255.0 * opacity)

	if !animate {
		t = 0
	}
	ox := func(u float32) float32 { return dst.X + dst.W*(u/24.0) }
	oy := func(v float32) float32 { return dst.Y + dst.H*(v/24.0) }
	unit := dst.W / 24.0

	switch kind {
	case kubaiMotionSparkles:
		// Big 4-point star breathes & sways subtly; small corner star twinkles counter-phase.
		bigScale := float32(1.0)
		bigRot := float32(0)
		smScale := float32(1.0)
		smAlpha := float32(1.0)
		if animate {
			w := math.Sin(t * 2.6)
			bigScale = float32(0.95 + 0.09*w)
			bigRot = float32(7.0 * math.Sin(t*1.3))
			w2 := math.Sin(t*3.2 + 2.1)
			smScale = float32(0.96 + 0.28*w2)
			smAlpha = float32(0.72 + 0.28*w2)
		}
		pt.Transform(ui.Rotation(bigRot).Then(ui.Scaling(bigScale, bigScale)), ox(11), oy(13), func() {
			pt.Icon(a.sparklesBigFill, dst, tint)
			pt.Icon(a.sparklesBigStroke, dst, prim)
		})
		pt.Transform(ui.Scaling(smScale, smScale), ox(19), oy(5), func() {
			pt.Icon(a.sparklesSmall, dst, sec.Alpha(smAlpha*opacity))
		})

	case kubaiMotionBrain:
		// Kubai Line brain: calm organic beat pulse (fx: beat amp=0.07) with luminous inner folds.
		scale := float32(1.0)
		foldA := float32(1.0)
		tintBoost := float32(1.0)
		if animate {
			beat := math.Sin(t * 2.8)
			scale = float32(1.0 + 0.058*beat)
			pulse := 0.5 + 0.5*math.Sin(t*2.8+0.7)
			foldA = float32(0.62 + 0.38*pulse)
			tintBoost = float32(0.85 + 0.45*pulse)
		}
		pt.Transform(ui.Scaling(scale, scale), ox(12), oy(12), func() {
			pt.Icon(a.brainFill, dst, tint.Alpha(float32(tint.A)/255.0*tintBoost))
			pt.Icon(a.brainStroke, dst, prim)
			pt.Icon(a.brainFolds, dst, sec.Alpha(foldA*opacity))
		})

	case kubaiMotionTerminal:
		// Rounded terminal shell with subtle prompt pulse and blinking cursor.
		pt.Icon(a.termWinFill, dst, tint)
		pt.Icon(a.termWinStroke, dst, prim)
		dx := float32(0)
		curA := float32(1.0)
		if animate {
			dx = float32(0.45*math.Max(0, math.Sin(t*3.0))) * unit
			blink := 0.5 + 0.5*math.Sin(t*5.4)
			curA = float32(0.16 + 0.84*blink*blink)
		}
		pt.Transform(ui.Translation(dx, 0), ox(8.5), oy(12), func() {
			pt.Icon(a.termPrompt, dst, sec)
		})
		pt.Icon(a.termCursor, dst, sec.Alpha(curA*opacity))

	case kubaiMotionRadar:
		// Concentric radar rings with smooth 360° rotating sweep arm & subtle sector glow.
		pt.Icon(a.radarRingFill, dst, tint)
		pt.Icon(a.radarRingStroke, dst, prim)
		pt.Icon(a.radarInner, dst, sec.Alpha(0.55*opacity))
		rotDeg := float32(0)
		dotScale := float32(1.0)
		if animate {
			rotDeg = float32(math.Mod(t*145.0, 360.0))
			dotScale = float32(0.92 + 0.16*(0.5+0.5*math.Sin(t*4.0)))
			// Soft trailing radar arc inside ring
			cx, cy := ox(12), oy(12)
			rad := dst.W * (7.2 / 24.0)
			headRad := float32((float64(rotDeg) - 45.0) * math.Pi / 180.0)
			paintOrbArc(pt, cx, cy, rad, rad, headRad-0.95, 0.95, max(1.2, dst.W*0.09), sec.Alpha(0.24*opacity))
		}
		pt.Transform(ui.Rotation(rotDeg), ox(12), oy(12), func() {
			pt.Icon(a.radarSweep, dst, sec)
		})
		pt.Transform(ui.Scaling(dotScale, dotScale), ox(12), oy(12), func() {
			pt.Icon(a.radarDot, dst, prim)
		})

	case kubaiMotionPencilLine:
		// Pencil glides in a tight writing orbit above a smoothly pulsing ink line.
		dx, dy, rot := float32(0), float32(0), float32(0)
		inkA := float32(1.0)
		if animate {
			dx = float32(0.72*math.Cos(t*3.8)) * unit
			dy = float32(0.45*math.Sin(t*7.6)) * unit
			rot = float32(5.5 * math.Sin(t*3.8))
			inkA = float32(0.45 + 0.55*(0.5+0.5*math.Sin(t*3.8-0.6)))
		}
		pt.Icon(a.pencilInk, dst, sec.Alpha(inkA*opacity))
		pt.Transform(ui.Translation(dx, dy).Then(ui.Rotation(rot)), ox(6), oy(18), func() {
			pt.Icon(a.pencilFill, dst, tint)
			pt.Icon(a.pencilStroke, dst, prim)
			pt.Icon(a.pencilBand, dst, sec)
		})

	case kubaiMotionFlask:
		// Lab flask swirls gently around its base with soft tinted liquid level.
		rot := float32(0)
		liqY := float32(0)
		if animate {
			rot = float32(10.0 * math.Sin(t*3.2))
			liqY = float32(0.45*math.Sin(t*3.2+1.2)) * unit
		}
		pt.Transform(ui.Rotation(rot), ox(12), oy(21), func() {
			pt.Icon(a.flaskFill, dst, tint)
			pt.Transform(ui.Translation(0, liqY), ox(12), oy(14), func() {
				pt.Icon(a.flaskLiquid, dst, sec)
			})
			pt.Icon(a.flaskStroke, dst, prim)
			pt.Icon(a.flaskRim, dst, prim)
		})

	case kubaiMotionGlobe:
		// Crisp globe with smoothly turning meridian longitude lines.
		pt.Icon(a.globeFill, dst, tint)
		pt.Icon(a.globeEquator, dst, sec.Alpha(0.75*opacity))
		sxW, sxE := float32(1.0), float32(1.0)
		if animate {
			ph := math.Mod(t*0.65, 1.0)
			// Meridian compression illusion simulating smooth planetary rotation
			sxW = float32(0.35 + 0.95*math.Abs(math.Cos(ph*math.Pi)))
			sxE = float32(0.35 + 0.95*math.Abs(math.Sin(ph*math.Pi)))
		}
		pt.Transform(ui.Scaling(sxW, 1), ox(12), oy(12), func() {
			pt.Icon(a.globeWest, dst, sec)
		})
		pt.Transform(ui.Scaling(sxE, 1), ox(12), oy(12), func() {
			pt.Icon(a.globeEast, dst, sec)
		})
		pt.Icon(a.globeRing, dst, prim)

	case kubaiMotionHurricane:
		// Kephal's signature twin-arm swirl rotating smoothly around a breathing eye.
		rot := float32(0)
		eyeScale := float32(1.0)
		if animate {
			rot = float32(-math.Mod(t*160.0, 360.0))
			eyeScale = float32(0.92 + 0.14*(0.5+0.5*math.Sin(t*3.4)))
		}
		pt.Transform(ui.Rotation(rot), ox(12), oy(12), func() {
			pt.Icon(a.hurrArm0, dst, prim)
			pt.Icon(a.hurrArm1, dst, sec)
		})
		pt.Transform(ui.Scaling(eyeScale, eyeScale), ox(12), oy(12), func() {
			pt.Icon(a.hurrEyeFill, dst, tint)
			pt.Icon(a.hurrEyeStroke, dst, prim)
		})

	case kubaiMotionBellRing:
		// Bell body & clapper swing gently with pulsing sound arcs.
		bodyRot, clapRot := float32(0), float32(0)
		waveA := float32(0.9)
		if animate {
			cyc := math.Mod(t, 1.8)
			env := math.Exp(-cyc * 2.4)
			bodyRot = float32(12.0 * env * math.Sin(cyc*16.0))
			clapRot = float32(16.0 * env * math.Sin(cyc*16.0-0.45))
			waveA = float32(0.30 + 0.70*env)
		}
		pt.Transform(ui.Rotation(clapRot), ox(12), oy(3), func() {
			pt.Icon(a.bellClapper, dst, sec)
		})
		pt.Transform(ui.Rotation(bodyRot), ox(12), oy(3), func() {
			pt.Icon(a.bellFill, dst, tint)
			pt.Icon(a.bellStroke, dst, prim)
			pt.Icon(a.bellRim, dst, prim)
		})
		pt.Icon(a.bellWL, dst, sec.Alpha(waveA*opacity))
		pt.Icon(a.bellWR, dst, sec.Alpha(waveA*opacity))

	case kubaiMotionHourglass:
		// Smooth periodic 180° flip with calm dwell between flips.
		rot := float32(0)
		sandScale := float32(1.0)
		if animate {
			u := math.Mod(t, 2.4) / 2.4
			if u < 0.36 {
				p := u / 0.36
				eased := p * p * (3.0 - 2.0*p)
				rot = float32(eased * 180.0)
			} else if u < 0.50 {
				rot = 180.0
			} else if u < 0.86 {
				p := (u - 0.50) / 0.36
				eased := p * p * (3.0 - 2.0*p)
				rot = float32(180.0 + eased*180.0)
			}
			sandScale = float32(0.55 + 0.45*math.Abs(math.Cos(u*math.Pi*2.0)))
		}
		pt.Transform(ui.Rotation(rot), ox(12), oy(12), func() {
			pt.Icon(a.hgFill, dst, tint)
			pt.Transform(ui.Scaling(1, sandScale), ox(12), oy(20), func() {
				pt.Icon(a.hgSand, dst, sec)
			})
			pt.Icon(a.hgStroke, dst, prim)
			pt.Icon(a.hgBars, dst, prim)
		})

	case kubaiMotionListChecks:
		// Task progress header icon: lines stay steady while checkmarks pulse sequentially.
		c1Scale, c2Scale := float32(1.0), float32(1.0)
		c1A, c2A := float32(1.0), float32(1.0)
		lineWave := -1.0
		if animate {
			ph := math.Mod(t*1.15, 1.0)
			// Sequential pulse: c1 peaks around 0.25, c2 peaks around 0.65
			p1 := math.Exp(-math.Pow((ph-0.25)*4.5, 2))
			p2 := math.Exp(-math.Pow((ph-0.65)*4.5, 2))
			c1Scale = float32(0.94 + 0.18*p1)
			c2Scale = float32(0.94 + 0.18*p2)
			c1A = float32(0.65 + 0.35*p1)
			c2A = float32(0.65 + 0.35*p2)
			lineWave = ph * 4.0
		}
		for i := 0; i < 4; i++ {
			la := float32(0.84)
			if animate {
				d := math.Abs(lineWave - float64(i))
				if d > 2 {
					d = 4 - d
				}
				la = float32(0.58 + 0.42*math.Max(0, 1.0-d*0.75))
			}
			pt.Icon(a.listLines[i], dst, prim.Alpha(la*opacity))
		}
		pt.Transform(ui.Scaling(c1Scale, c1Scale), ox(6), oy(7), func() {
			pt.Icon(a.listC1, dst, sec.Alpha(c1A*opacity))
		})
		pt.Transform(ui.Scaling(c2Scale, c2Scale), ox(6), oy(17), func() {
			pt.Icon(a.listC2, dst, sec.Alpha(c2A*opacity))
		})

	case kubaiMotionListTodo:
		for i := 0; i < 4; i++ {
			pt.Icon(a.listLines[i], dst, prim)
		}
		pt.Icon(a.listBox, dst, sec)
		pt.Icon(a.listC2, dst, sec)

	case kubaiMotionLoader:
		// Exact Kubai Line `loader` 8-spoke iterative traveling light wave (razor-sharp even at 12px!).
		head := 0.0
		if animate {
			head = math.Mod(t*7.2, 8.0)
		}
		for i := 0; i < 8; i++ {
			dist := math.Mod(head-float64(i)+8.0, 8.0)
			spokeA := float32(0.24)
			col := prim
			if animate {
				// Leading spoke bright in primary, trailing tail smoothly fades through secondary.
				fade := math.Exp(-dist * 0.48)
				spokeA = float32(0.22 + 0.78*fade)
				if dist < 2.2 {
					col = prim.Mix(sec, float32(dist/2.2)*0.45)
				}
			} else {
				spokeA = float32(0.30 + 0.70*(1.0-float64(i)/8.0))
			}
			pt.Icon(a.loaderSpokes[i], dst, col.Alpha(spokeA*opacity))
		}

	case kubaiMotionCircleCheck:
		pt.Icon(a.circleRingFill, dst, tint)
		pt.Icon(a.circleRingStroke, dst, prim)
		pt.Icon(a.circleCheckMark, dst, sec)

	case kubaiMotionCircleAlert:
		pt.Icon(a.circleRingFill, dst, tint)
		pt.Icon(a.circleRingStroke, dst, prim)
		pt.Icon(a.circleAlertStem, dst, sec)
		pt.Icon(a.circleAlertDot, dst, sec)

	case kubaiMotionCirclePause:
		pt.Icon(a.circleRingFill, dst, tint)
		pt.Icon(a.circleRingStroke, dst, prim)
		pt.Icon(a.circlePauseP1, dst, sec)
		pt.Icon(a.circlePauseP2, dst, sec)
	}
}
