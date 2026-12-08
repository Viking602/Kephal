package ui

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"

	"kephal/internal/domain"
	"kephal/internal/platform"
)

// ============================================================================
// V1 Breathing Trace Motion & Visual Primitives (SPEC §5.1–§5.13)
// ============================================================================

func traceRowEnterTransition(p palette, reduceMotion, liveRun bool) style.Attr {
	if p.InstantTransition || reduceMotion || !liveRun {
		return instantTransitionAttr
	}
	return style.Of(
		style.Enter(style.Opacity(0)),
		ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 180 * time.Millisecond, Ease: motion.SoftEase},
			Colors:    true, Opacity: true,
		}),
	)
}

func traceIconCrossfadeTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition {
		return instantTransitionAttr
	}
	if reduceMotion {
		return style.Of(
			style.Enter(style.Opacity(0)), style.Exit(style.Opacity(0)),
			ui.Animate(&ui.Transition{
				Animation:    ui.Animation{Duration: 120 * time.Millisecond, NonMotion: true},
				ExitDuration: 100 * time.Millisecond, Opacity: true,
			}),
		)
	}
	return style.Of(
		style.Enter(style.Opacity(0), style.Pose(style.Transform{Scale: 0.72})),
		style.Exit(style.Opacity(0), style.Pose(style.Transform{Scale: 0.72})),
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 190 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 140 * time.Millisecond, ExitEase: motion.SoftEase, Opacity: true, Pose: true,
		}),
	)
}

func traceCollapseTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition || reduceMotion {
		return instantTransitionAttr
	}
	return style.Of(
		style.Overflow(style.ClipY),
		style.Enter(style.Opacity(0), style.Height(0)),
		style.Exit(style.Opacity(0), style.Height(0)),
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 210 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 160 * time.Millisecond, ExitEase: motion.SoftEase,
			Colors: true, Opacity: true, Height: true,
		}),
	)
}

func traceStopBtnTransition(p palette, reduceMotion bool) style.Attr {
	if p.InstantTransition || reduceMotion {
		return instantTransitionAttr
	}
	return style.Of(
		style.Enter(style.Opacity(0), style.Pose(style.Transform{Scale: 0.94})),
		style.Exit(style.Opacity(0), style.Pose(style.Transform{Scale: 0.94})),
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 180 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 140 * time.Millisecond, ExitEase: motion.SoftEase, Opacity: true, Pose: true,
		}),
	)
}

func traceTextMorph(reduceMotion bool, _ bool) ui.ContentTransition {
	if reduceMotion {
		return ui.ContentTransition{Animation: ui.Animation{Duration: -1}}
	}
	// Pure in-place cross-fade (never unclipped vertical Numeric roll that bleeds stray digits).
	return ui.ContentTransition{
		Animation: ui.Animation{Duration: 160 * time.Millisecond, Ease: ui.EaseOut},
	}
}

// v1LiveStepIcon renders a crisp monochrome/accent Lucide vector icon inside a 20×20
// trace slot with a gentle paint-only breathing pulse while active (0 view rebuilds;
// 0 FPS under ReduceMotion).
func v1LiveStepIcon[C style.ColorValue, B ui.BoolValue](key string, icon *ui.SVG, size float32, color C, reduceMotion B) {
	paintBreathingIcon(key, icon, 20, size, color, reduceMotion)
}

// v1SpinningLoaderIcon renders a crisp 14px smoothly rotating vector loader inside a
// 20×20 slot for the bottom live status line using paint-only repaintParts (0 view
// rebuilds; 0 FPS under ReduceMotion).
func v1SpinningLoaderIcon[C style.ColorValue, B ui.BoolValue](key string, size float32, color C, reduceMotion B) {
	paintSpinningIcon(key, kubai.Loader(), 20, size, color, 1100*time.Millisecond, reduceMotion)
}

const stepSettleDur = 280 * time.Millisecond

// liveStepSnapshot captures the running visual state of an individual tool step,
// explore group, subagent row, or live event divider right before it settles so the
// running → non-running transition can glide smoothly instead of snapping in one frame.
type liveStepSnapshot struct {
	icon          *ui.SVG
	verb          string
	verbW         float32
	fullText      string
	hadDuration   bool
	parallelLabel string
	parallelW     float32
	isGroupPill   bool
	hadShimmer    bool
	subRunningLbl string
	subRunningW   float32
}

type stepSettleAnim struct {
	snap      liveStepSnapshot
	startedAt time.Time
}

func estimateStepVerbWidth(text string) float32 {
	var w float32
	for _, r := range text {
		switch {
		case r == ' ':
			w += 3.8
		case r >= 0x1100:
			w += 12.6
		default:
			w += 7.0
		}
	}
	return w
}

// stepSettleState tracks a row while it is running and yields a single one-shot
// 280ms settle animation when it transitions from running → non-running. Already
// settled/historical rows immediately return (nil, nil) with zero animation overhead.
func (s *desktop) stepSettleState(v *sessionView, key string, isRunning bool, snapFn func() liveStepSnapshot) (*stepSettleAnim, *ui.Animated) {
	if v == nil || key == "" {
		return nil, nil
	}
	c := ui.Current()
	if isRunning {
		next := snapFn()
		if prev, ok := v.liveStepSnap[key]; ok {
			if next.verbW <= 0 && prev.verb == next.verb && prev.verbW > 0 {
				next.verbW = prev.verbW
			}
			if next.parallelW <= 0 && prev.parallelLabel == next.parallelLabel && prev.parallelW > 0 {
				next.parallelW = prev.parallelW
			}
			if next.subRunningW <= 0 && prev.subRunningLbl == next.subRunningLbl && prev.subRunningW > 0 {
				next.subRunningW = prev.subRunningW
			}
			if prev.hadDuration {
				next.hadDuration = true
			}
		}
		if v.liveStepSnap == nil {
			v.liveStepSnap = make(map[string]liveStepSnapshot, 8)
		}
		v.liveStepSnap[key] = next
		delete(v.stepSettleAnims, key)
		return nil, nil
	}

	reduceMotion := s.reduceMotionPeek()
	if snap, hadLive := v.liveStepSnap[key]; hadLive {
		delete(v.liveStepSnap, key)
		if !reduceMotion && !s.bgResumeSnap && !s.windowHidden {
			if v.stepSettleAnims == nil {
				v.stepSettleAnims = make(map[string]*stepSettleAnim, 8)
			}
			v.stepSettleAnims[key] = &stepSettleAnim{snap: snap, startedAt: c.Now()}
		}
	}
	anim := v.stepSettleAnims[key]
	if anim == nil {
		return nil, nil
	}
	elapsed := c.Now().Sub(anim.startedAt)
	if reduceMotion || s.bgResumeSnap || s.windowHidden || elapsed >= stepSettleDur {
		delete(v.stepSettleAnims, key)
		return nil, nil
	}
	settle := ui.NewAnimated(clamp01(float32(elapsed)/float32(stepSettleDur)), ui.Animation{})
	ui.Watch(func() bool { return s.reduceMotion() || s.themeWaveActive() || s.rxInit().windowHidden.Get() },
		func(snap, _ bool) {
			if snap {
				settle.Jump(1)
			} else if rem := stepSettleDur - c.Now().Sub(anim.startedAt); rem > 0 {
				settle.Animate(1, ui.Animation{Duration: rem, Ease: ui.Linear})
			} else {
				settle.Jump(1)
			}
		})
	ui.Watch(settle.Settled, func(rest, _ bool) {
		if rest && settle.Peek() >= 1 && v.stepSettleAnims[key] == anim {
			delete(v.stepSettleAnims, key)
		}
	})
	return anim, settle
}

func recordLiveStepVerbWidth(v *sessionView, key, verb string, el ui.Element) {
	if v == nil || key == "" || verb == "" {
		return
	}
	ui.Watch(el.Size().Get, func(sz, _ ui.Size) {
		if sz.Width > 0 {
			if snap, ok := v.liveStepSnap[key]; ok && snap.verb == verb {
				snap.verbW = sz.Width
				v.liveStepSnap[key] = snap
			}
		}
	})
}

func recordLiveStepParallelWidth(v *sessionView, key, label string, el ui.Element) {
	if v == nil || key == "" || label == "" {
		return
	}
	ui.Watch(el.Size().Get, func(sz, _ ui.Size) {
		if sz.Width > 0 {
			if snap, ok := v.liveStepSnap[key]; ok && snap.parallelLabel == label {
				snap.parallelW = sz.Width
				v.liveStepSnap[key] = snap
			}
		}
	})
}

func recordLiveStepDurationSeen(v *sessionView, key string, duration func() time.Duration) {
	if v == nil || key == "" {
		return
	}
	ui.Watch(func() bool { return duration() >= time.Second }, func(shown, _ bool) {
		if shown {
			if snap, ok := v.liveStepSnap[key]; ok && !snap.hadDuration {
				snap.hadDuration = true
				v.liveStepSnap[key] = snap
			}
		}
	})
}

// v1SettlingIconSlot smoothly settles an icon from a live breathing/spinning state into its
// static settled glyph inside a fixed boxSize×boxSize slot. When the glyph is unchanged, it
// smoothly blends color and breathing alpha in place; when the glyph changes (e.g. interrupt
// or spinner → icon), it performs a clipped vertical cross-glide matching traceSettlingIcon.
func v1SettlingIconSlot(
	pal func() palette,
	key string,
	fromIcon, toIcon *ui.SVG,
	boxSize, iconSize float32,
	fromCol, toCol func(palette) style.Color,
	startedAt time.Time,
	settle *ui.Animated,
) {
	if toIcon == nil {
		toIcon = kubai.SquareTerminal()
	}
	if fromIcon == nil || fromIcon == toIcon {
		startAlpha := liveBreathAt(startedAt)
		colorFn := func() style.Color {
			p := pal()
			raw := settle.Get()
			if raw >= 0.999 {
				return toCol(p)
			}
			k := traceSegmentEase(raw)
			return fromCol(p).Alpha(startAlpha).Mix(toCol(p), k)
		}
		ui.Box().Key(key+"/ic-settle").Style(
			style.Width(boxSize), style.Height(boxSize),
			style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		).Children(func() {
			ui.Icon(toIcon).Style(style.FontSize(iconSize), style.TextColor(colorFn), style.NoShrink(true))
		})
		return
	}
	eased := func() float32 { return traceSegmentEase(settle.Get()) }
	ui.Box().Key(key+"/ic-settle").Style(
		style.Width(boxSize), style.Height(boxSize),
		style.Overflow(style.Clip), style.NoShrink(true),
	).Children(func() {
		ui.Show(func() bool { return settle.Get() < 0.999 }, func() {
			ui.Box().Key(key+"/ic-out").Style(
				style.Position(style.Absolute), style.Top(0), style.Left(0),
				style.Width(boxSize), style.Height(boxSize),
				style.Align(style.Center), style.Justify(style.Center),
				ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(settle.Get()*1.65)) }),
				ui.LivePose(func() style.Transform {
					k := eased()
					return style.Transform{Y: -5 * k, Scale: 1 - 0.10*k, OriginX: style.Frac(0.5), OriginY: style.Frac(0.5)}
				}),
			).IgnoreInput(true).Children(func() {
				ui.Icon(fromIcon).Style(style.FontSize(iconSize), style.TextColor(func() style.Color { return fromCol(pal()) }), style.NoShrink(true))
			})
		})
		ui.Box().Key(key+"/ic-in").Style(
			style.Width(boxSize), style.Height(boxSize),
			style.Align(style.Center), style.Justify(style.Center),
			ui.LiveOpacity(func() float32 {
				raw := settle.Get()
				if raw >= 0.999 {
					return 1
				}
				return ui.EaseOut(clamp01((raw - 0.10) / 0.90))
			}),
			ui.LivePose(func() style.Transform {
				raw := settle.Get()
				if raw >= 0.999 {
					return style.Transform{}
				}
				k := eased()
				return style.Transform{Y: 5 * (1 - k), Scale: 0.90 + 0.10*k, OriginX: style.Frac(0.5), OriginY: style.Frac(0.5)}
			}),
		).Children(func() {
			ui.Icon(toIcon).Style(style.FontSize(iconSize), style.TextColor(func() style.Color { return toCol(pal()) }), style.NoShrink(true))
		})
	})
}

// v1SettlingVerbSlot smoothly morphs a running verb (e.g. "正在搜索网页") into its settled
// counterpart ("搜索网页") while easing the slot width so trailing object/query text glides
// smoothly into position instead of jumping horizontally in one frame.
func v1SettlingVerbSlot(
	key string,
	doneVerb string,
	weight style.Weight,
	fg func() style.Color,
	anim *stepSettleAnim,
	settle *ui.Animated,
) {
	if settle == nil || anim == nil {
		ui.Text(doneVerb).Style(style.FontSize(12.5), style.FontWeight(weight), style.TextColor(fg), style.SingleLine(true), style.NoShrink(true))
		return
	}
	oldVerb := anim.snap.verb
	if oldVerb == "" || oldVerb == doneVerb {
		el := ui.Text(doneVerb).Key(key+"/verb-done").Style(style.FontSize(12.5), style.FontWeight(weight), style.TextColor(fg), style.SingleLine(true), style.NoShrink(true))
		if anim.snap.hadShimmer {
			applySettlingShimmerMask(el, settle)
		}
		return
	}
	fromW := anim.snap.verbW
	if fromW <= 0 {
		fromW = estimateStepVerbWidth(oldVerb)
	}
	toW := ui.NewSignal(estimateStepVerbWidth(doneVerb))
	eased := func() float32 { return traceSegmentEase(settle.Get()) }
	ui.Row().Key(key+"/verb-settle").Style(
		style.Height(20), style.Align(style.Center), style.Justify(style.Start), style.NoShrink(true),
		style.Dynamic(func() style.Attr {
			raw := settle.Get()
			if raw >= 0.999 {
				return style.Attr{}
			}
			k := traceSegmentEase(raw)
			w := fromW + (toW.Get()-fromW)*k
			if w < 1 {
				w = 1
			}
			return style.Of(style.Width(w), style.Overflow(style.Clip))
		}),
	).Children(func() {
		ui.Show(func() bool { return settle.Get() < 0.999 }, func() {
			oldWrap := ui.Row().Key(key+"/verb-out").Style(
				style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0),
				style.Align(style.Center), style.Justify(style.Start),
				ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(settle.Get()*1.75)) }),
				ui.LivePose(func() style.Transform { return style.Transform{Y: -4.5 * eased()} }),
			).IgnoreInput(true)
			oldWrap.Children(func() {
				oldEl := ui.Text(oldVerb).Style(style.FontSize(12.5), style.FontWeight(450), style.TextColor(fg), style.SingleLine(true), style.NoShrink(true))
				if anim.snap.hadShimmer {
					applySettlingShimmerMask(oldEl, settle)
				}
			})
		})
		doneEl := ui.Text(doneVerb).Key(key+"/verb-in").Style(
			style.FontSize(12.5), style.FontWeight(weight), style.TextColor(fg), style.SingleLine(true), style.NoShrink(true),
			ui.LiveOpacity(func() float32 {
				raw := settle.Get()
				if raw >= 0.999 {
					return 1
				}
				return ui.EaseOut(clamp01((raw - 0.12) / 0.88))
			}),
			ui.LivePose(func() style.Transform {
				raw := settle.Get()
				if raw >= 0.999 {
					return style.Transform{}
				}
				return style.Transform{Y: 4.5 * (1 - eased())}
			}),
		)
		ui.Watch(doneEl.Size().Get, func(sz, _ ui.Size) {
			if sz.Width > 0 {
				toW.Set(sz.Width)
			}
		})
	})
}

func v1SettlingParallelExit(pal func() palette, key string, anim *stepSettleAnim, settle *ui.Animated) {
	if settle == nil || anim == nil || anim.snap.parallelLabel == "" {
		return
	}
	baseW := anim.snap.parallelW
	if baseW <= 0 {
		baseW = estimateStepVerbWidth(anim.snap.parallelLabel)
		if anim.snap.isGroupPill {
			baseW += 12
		}
	}
	eased := func() float32 { return traceSegmentEase(settle.Get()) }
	width := func() float32 { return baseW * (1 - eased()) }
	ui.Show(func() bool { return settle.Get() < 0.999 && width() > 0.25 }, func() {
		ui.Row().Key(key+"/par-exit").Style(
			style.Width(width), style.Height(18), style.Overflow(style.Clip),
			style.Align(style.Center), style.Justify(style.Start), style.NoShrink(true),
			ui.LiveOpacity(func() float32 { return 1 - ui.EaseOut(clamp01(settle.Get()*2.2)) }),
		).IgnoreInput(true).Children(func() {
			if anim.snap.isGroupPill {
				ui.Box().Style(
					style.Height(18), style.Padding(0, 5), style.Radius(4),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Background(func() style.Color { return pal().RunAccent.Alpha(0.14) }),
				).Children(func() {
					ui.Text(anim.snap.parallelLabel).Style(style.FontSize(10.5), style.FontWeight(600),
						style.TextColor(func() style.Color { return pal().RunAccent }), style.SingleLine(true), style.NoShrink(true))
				})
				return
			}
			ui.Text(anim.snap.parallelLabel).Style(style.FontSize(11), style.FontWeight(460),
				style.TextColor(func() style.Color { return pal().RunAccent }), style.SingleLine(true), style.NoShrink(true))
		})
	})
}

func settleMetaRevealStyle(settle *ui.Animated) style.Attr {
	if settle == nil {
		return style.Attr{}
	}
	return style.Of(
		ui.LiveOpacity(func() float32 {
			raw := settle.Get()
			if raw >= 0.999 {
				return 1
			}
			return ui.EaseOut(clamp01((raw - 0.08) / 0.92))
		}),
		ui.LivePose(func() style.Transform {
			raw := settle.Get()
			if raw >= 0.999 {
				return style.Transform{}
			}
			return style.Transform{X: 5 * (1 - traceSegmentEase(raw))}
		}),
	)
}

// v1StepGlyph renders the 20×20 icon slot for any step state.
// Settled rows render a plain static Lucide icon (zero transition/animation overhead per row);
// only actively running rows breathe gently in phase with the shared live clock.
func v1StepGlyph(pal func() palette, key string, pt parsedTool, reduceMotion func() bool) {
	v1StepGlyphSettling(pal, key, pt, reduceMotion, nil, nil)
}

func v1StepGlyphSettling(pal func() palette, key string, pt parsedTool, reduceMotion func() bool, anim *stepSettleAnim, settle *ui.Animated) {
	if pt.IsRunning {
		v1LiveStepIcon(key+"/live-ic", pt.Icon, 13.5, func() style.Color { return pal().RunAccent }, reduceMotion)
		return
	}
	ic := pt.Icon
	if pt.IsInterrupted {
		ic = kubai.Ban()
	} else if ic == nil {
		ic = kubai.SquareTerminal()
	}
	color := func(p palette) style.Color {
		switch {
		case pt.IsRealError:
			return p.TextMuted
		case pt.IsInterrupted:
			return p.TextSubtle
		case pt.IsBenign:
			return p.TextSubtle.Alpha(0.75)
		default:
			return p.IconMuted
		}
	}
	if settle != nil && anim != nil {
		v1SettlingIconSlot(pal, key, anim.snap.icon, ic, 20, 13.5, func(p palette) style.Color { return p.RunAccent }, color, anim.startedAt, settle)
		return
	}
	ui.Box().Style(style.Width(20), style.Height(20), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true)).Children(func() {
		ui.Icon(ic).Style(style.FontSize(13.5), style.TextColor(func() style.Color { return color(pal()) }), style.NoShrink(true))
	})
}

// v1VerbText renders an unbolded calm step verb (regular weight matching Codex).
func v1VerbText(pal func() palette, key string, pt parsedTool, reduceMotion func() bool) {
	v1VerbTextSettling(pal, nil, "", key, pt, reduceMotion, nil, nil)
}

func v1VerbTextSettling(pal func() palette, v *sessionView, snapKey, key string, pt parsedTool, reduceMotion func() bool, anim *stepSettleAnim, settle *ui.Animated) {
	verb := pt.VerbDone
	if pt.IsRunning {
		verb = pt.VerbRunning
	}
	if verb == "" {
		verb = pt.Label
	}
	fg := func() style.Color {
		p := pal()
		if pt.IsRealError {
			return p.Text
		}
		if !pt.IsRunning && (pt.IsInterrupted || pt.IsBenign) {
			return p.TextSubtle
		}
		return p.TextMuted
	}
	if pt.IsRunning {
		el := liveText(key+"/verb", verb, true, reduceMotion).
			Style(style.FontSize(12.5), style.FontWeight(450), style.TextColor(fg), style.SingleLine(true), style.NoShrink(true))
		recordLiveStepVerbWidth(v, snapKey, verb, el)
		return
	}
	if settle != nil && anim != nil {
		v1SettlingVerbSlot(key, verb, 420, fg, anim, settle)
		return
	}
	ui.Text(verb).Style(style.FontSize(12.5), style.FontWeight(420), style.TextColor(fg), style.SingleLine(true), style.NoShrink(true))
}

// collapseCommandInline collapses multiline shell commands into a clean single-line summary.
func collapseCommandInline(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	return strings.Join(strings.Fields(s), " ")
}

func stepRunningVerbAndText(pt parsedTool, zh bool) (verb, fullText string) {
	switch pt.Category {
	case toolCatEdit:
		if pt.FileKey == "" && len(pt.EditFiles) == 0 {
			return "", pt.Label
		}
		if zh {
			return "正在编辑 ", ""
		}
		return "Editing ", ""
	case toolCatRead:
		if zh {
			return "正在读取 ", ""
		}
		return "Reading ", ""
	case toolCatList:
		if zh {
			return "正在列出 ", ""
		}
		return "Listing files in ", ""
	case toolCatSearch:
		pat := strings.TrimSpace(pt.Object)
		if zh {
			if pat != "" {
				return "正在对", ""
			}
			return "正在搜索代码", ""
		}
		if pat != "" {
			return "Searching for ", ""
		}
		return "Searching codebase", ""
	case toolCatCommand, toolCatGit, toolCatTest, toolCatBuild, toolCatScript:
		cmdLine := collapseCommandInline(pt.RawCommand)
		if cmdLine == "" {
			cmdLine = strings.TrimSpace(pt.Label)
		}
		return "", cmdLine
	default:
		v := pt.VerbRunning
		if v == "" {
			v = pt.Label
		}
		return v, ""
	}
}

// renderCodexStepSummary renders Codex-style unbolded single-line step summaries:
// - Commands: direct command line (or `Command failed (...)` in primary text on error)
// - Read: `已读取 <underlined file>`
// - List: `已列出 <dir> 中的文件`
// - Search: `已对“<pattern>”进行搜索`
// - Edit: `已编辑 <underlined file> +N -M` when collapsed, or `已编辑的文件` + chevron when expanded
func (s *desktop) renderCodexStepSummary(
	p palette,
	key string,
	pt parsedTool,
	repeatCount int,
	expanded bool,
	openProg float32,
	reduceMotion bool,
) {
	s.renderCodexStepSummarySettling(p, nil, "", key, pt, repeatCount, expanded, openProg, reduceMotion, nil, nil)
}

func (s *desktop) renderCodexStepSummarySettling(
	_ palette,
	v *sessionView,
	snapKey string,
	key string,
	pt parsedTool,
	repeatCount int,
	expanded bool,
	openProg float32,
	reduceMotion bool,
	anim *stepSettleAnim,
	settle *ui.Animated,
) {
	zh := s.isZH()
	underlineCol := s.palColor(func(p palette) style.Color {
		if p.Dark {
			return p.TextSubtle.Alpha(0.45)
		}
		return p.TextSubtle.Alpha(0.55)
	})
	muted := s.palColor(func(p palette) style.Color { return p.TextMuted })
	subtle := s.palColor(func(p palette) style.Color { return p.TextSubtle })
	renderText := func(txt string, fg func() style.Color, weight int) {
		attr := style.Of(style.FontSize(12.5), style.FontWeight(style.Weight(weight)),
			style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
		if pt.IsRunning {
			liveText(key+"/txt", txt, true, s.reduceMotion).Style(attr)
			return
		}
		el := ui.Text(txt).Style(attr)
		if settle != nil && anim != nil && anim.snap.hadShimmer {
			applySettlingShimmerMask(el, settle)
		}
	}
	renderPrefixAndRest := func(prefix, rest string, weight int) {
		if pt.IsRunning {
			ui.Row().Style(style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Children(func() {
				el := liveText(key+"/verb", prefix, true, s.reduceMotion).
					Style(style.FontSize(12.5), style.FontWeight(style.Weight(weight)), style.TextColor(muted), style.SingleLine(true), style.NoShrink(true))
				recordLiveStepVerbWidth(v, snapKey, prefix, el)
				if rest != "" {
					ui.Text(rest).Style(style.FontSize(12.5), style.FontWeight(style.Weight(weight)), style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
				}
			})
			return
		}
		if settle != nil && anim != nil {
			ui.Row().Style(style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Children(func() {
				v1SettlingVerbSlot(key, prefix, style.Weight(weight), muted, anim, settle)
				if rest != "" {
					ui.Text(rest).Style(style.FontSize(12.5), style.FontWeight(style.Weight(weight)), style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
				}
			})
			return
		}
		ui.Text(prefix+rest).Style(style.FontSize(12.5), style.FontWeight(style.Weight(weight)),
			style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
	}

	switch pt.Category {
	case toolCatEdit:
		if expanded && !pt.IsRunning {
			lbl := "Edited file"
			if zh {
				lbl = "已编辑的文件"
			}
			if len(pt.EditFiles) > 1 {
				if zh {
					lbl = fmt.Sprintf("已编辑 %d 个文件", len(pt.EditFiles))
				} else {
					lbl = fmt.Sprintf("Edited %d files", len(pt.EditFiles))
				}
			}
			ui.Text(lbl).Style(style.FontSize(12.5), style.FontWeight(430), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
			if repeatCount > 1 && len(pt.EditFiles) <= 1 {
				cntLbl := fmt.Sprintf("· %d edits", repeatCount)
				if zh {
					cntLbl = fmt.Sprintf("· %d 次修改", repeatCount)
				}
				ui.Text(cntLbl).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.FontWeight(420), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true))
			}
			if len(pt.EditFiles) > 1 && (pt.Added > 0 || pt.Removed > 0) {
				ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					if pt.Added > 0 {
						ui.Textf("+%d", pt.Added).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(460), style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffAdd })), style.SingleLine(true))
					}
					if pt.Removed > 0 {
						ui.Textf("-%d", pt.Removed).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(460), style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffDel })), style.SingleLine(true))
					}
				})
			}
			ui.Icon(kubai.ChevronRight()).Style(style.Width(12), style.Height(12)).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true)).Style(style.Rotate(90 * openProg))
			return
		}
		prefix := "Edited "
		if zh {
			prefix = "已编辑 "
			if pt.IsRunning {
				prefix = "正在编辑 "
			}
		} else if pt.IsRunning {
			prefix = "Editing "
		}
		name := strings.TrimSpace(pt.Object)
		if pt.FileKey == "" && len(pt.EditFiles) == 0 {
			renderText(pt.Label, muted, 420)
		} else if pt.IsRunning {
			ui.Row().Style(style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Children(func() {
				el := liveText(key+"/verb", prefix, true, s.reduceMotion).
					Style(style.FontSize(12.5), style.FontWeight(420), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
				recordLiveStepVerbWidth(v, snapKey, prefix, el)
				ui.RichText(func() {
					ui.Text(name).Style(style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.FontSize(12.5), style.FontWeight(420), style.Underline(true), style.DecorationColor(underlineCol), style.UnderlineOffset(2))
				}).Style(style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
			})
		} else if settle != nil && anim != nil {
			ui.Row().Style(style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Children(func() {
				v1SettlingVerbSlot(key, prefix, 420, muted, anim, settle)
				ui.RichText(func() {
					ui.Text(name).Style(style.TextColor(muted), style.FontSize(12.5), style.FontWeight(420), style.Underline(true), style.DecorationColor(underlineCol), style.UnderlineOffset(2))
				}).Style(style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
			})
		} else {
			ui.RichText(func() {
				ui.Text(prefix).Style(style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.FontSize(12.5), style.FontWeight(420))
				ui.Text(name).Style(style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.FontSize(12.5), style.FontWeight(420), style.Underline(true), style.DecorationColor(underlineCol), style.UnderlineOffset(2))
			}).Style(style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
		}
		if repeatCount > 1 {
			cntLbl := fmt.Sprintf("· %d edits", repeatCount)
			if zh {
				cntLbl = fmt.Sprintf("· %d 次", repeatCount)
			}
			ui.Text(cntLbl).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.FontWeight(420), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true))
		}
		if pt.Added > 0 || pt.Removed > 0 {
			if pt.IsRunning {
				animatedDiffStats(s.pal, key+"/diff", pt.Added, pt.Removed, true)
			} else {
				ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true), settleMetaRevealStyle(settle)).Children(func() {
					if pt.Added > 0 {
						ui.Textf("+%d", pt.Added).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(460), style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffAdd })), style.SingleLine(true))
					}
					if pt.Removed > 0 {
						ui.Textf("-%d", pt.Removed).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(460), style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffDel })), style.SingleLine(true))
					}
				})
			}
		}
		return

	case toolCatRead:
		name := strings.TrimSpace(pt.Object)
		if name == "" {
			if zh {
				name = "文件"
			} else {
				name = "file"
			}
		}
		prefix := "Read "
		if zh {
			prefix = "已读取 "
			if pt.IsRunning {
				prefix = "正在读取 "
			}
		} else if pt.IsRunning {
			prefix = "Reading "
		}
		if pt.IsRunning {
			ui.Row().Style(style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Children(func() {
				el := liveText(key+"/verb", prefix, true, s.reduceMotion).
					Style(style.FontSize(12.5), style.FontWeight(420), style.TextColor(muted), style.SingleLine(true), style.NoShrink(true))
				recordLiveStepVerbWidth(v, snapKey, prefix, el)
				ui.Text(name).Style(style.FontSize(12.5), style.FontWeight(420), style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
			})
		} else if settle != nil && anim != nil {
			fadingUnderline := s.palColor(func(p palette) style.Color {
				targetAlpha := float32(0.55)
				if p.Dark {
					targetAlpha = 0.45
				}
				return p.TextSubtle.Alpha(targetAlpha * traceSegmentEase(settle.Get()))
			})
			ui.Row().Style(style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Children(func() {
				v1SettlingVerbSlot(key, prefix, 420, muted, anim, settle)
				ui.RichText(func() {
					ui.Text(name).Style(style.TextColor(muted), style.FontSize(12.5), style.FontWeight(420),
						style.Underline(true), style.DecorationColor(fadingUnderline), style.UnderlineOffset(2))
					if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
						ui.Text(" "+sub).Style(style.TextColor(s.palColor(func(p palette) style.Color {
							return p.TextSubtle.Alpha(ui.EaseOut(clamp01((settle.Get() - 0.10) / 0.90)))
						})), style.FontSize(11.5), style.FontWeight(400))
					}
				}).Style(style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
			})
		} else {
			ui.RichText(func() {
				ui.Text(prefix).Style(style.TextColor(muted), style.FontSize(12.5), style.FontWeight(420))
				ui.Text(name).Style(style.TextColor(muted), style.FontSize(12.5), style.FontWeight(420),
					style.Underline(true), style.DecorationColor(underlineCol), style.UnderlineOffset(2))
				if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
					ui.Text(" "+sub).Style(style.TextColor(subtle), style.FontSize(11.5), style.FontWeight(400))
				}
			}).Style(style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
		}
		return

	case toolCatList:
		target := strings.TrimSpace(pt.Object)
		if target == "" {
			target = "."
		}
		var prefix, rest string
		if zh {
			if pt.IsRunning {
				prefix = "正在列出 "
			} else {
				prefix = "已列出 "
			}
			rest = fmt.Sprintf("%s 中的文件", target)
		} else {
			if pt.IsRunning {
				prefix = "Listing files in "
			} else {
				prefix = "Listed files in "
			}
			rest = target
		}
		renderPrefixAndRest(prefix, rest, 420)
		return

	case toolCatSearch:
		pat := strings.TrimSpace(pt.Object)
		var prefix, rest string
		if zh {
			if pat != "" {
				if pt.IsRunning {
					prefix = "正在对"
				} else {
					prefix = "已对"
				}
				rest = fmt.Sprintf("“%s”进行搜索", pat)
			} else if pt.IsRunning {
				prefix = "正在搜索代码"
			} else {
				prefix = "已搜索代码"
			}
		} else if pat != "" {
			if pt.IsRunning {
				prefix = "Searching for "
			} else {
				prefix = "Searched for "
			}
			rest = fmt.Sprintf("%q", pat)
		} else if pt.IsRunning {
			prefix = "Searching codebase"
		} else {
			prefix = "Searched codebase"
		}
		if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
			rest += " · " + sub
		}
		renderPrefixAndRest(prefix, rest, 420)
		return

	case toolCatCommand, toolCatGit, toolCatTest, toolCatBuild, toolCatScript:
		cmdLine := collapseCommandInline(pt.RawCommand)
		if cmdLine == "" {
			cmdLine = strings.TrimSpace(pt.Label)
		}
		if pt.IsRealError {
			txt := fmt.Sprintf("Command failed (%s)", cmdLine)
			errFg := s.palColor(func(p palette) style.Color {
				if settle != nil {
					return p.TextMuted.Mix(p.Text, traceSegmentEase(settle.Get()))
				}
				return p.Text
			})
			renderText(txt, errFg, 420)
			return
		}
		fg := muted
		if pt.IsInterrupted {
			fg = s.palColor(func(p palette) style.Color {
				if settle != nil {
					return p.TextMuted.Mix(p.TextSubtle, traceSegmentEase(settle.Get()))
				}
				return p.TextSubtle
			})
		}
		renderText(cmdLine, fg, 420)
		if pt.Category == toolCatScript && (pt.Added > 0 || pt.Removed > 0) {
			ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true), settleMetaRevealStyle(settle)).Children(func() {
				if pt.Added > 0 {
					ui.Textf("+%d", pt.Added).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(450), style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffAdd })), style.SingleLine(true))
				}
				if pt.Removed > 0 {
					ui.Textf("-%d", pt.Removed).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(450), style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffDel })), style.SingleLine(true))
				}
			})
		}
		return
	}

	// Default (MCP, kephal_computer, web, image, subagent, generic tool): calm unbolded verb + object
	v1VerbTextSettling(s.pal, v, snapKey, key, pt, s.reduceMotion, anim, settle)
	v1ObjectSpan(s.pal, pt, repeatCount)
}

// v1ObjectSpan renders the unbolded step object for non-command/non-file tools (MCP, web, image, subagent).
func v1ObjectSpan(pal func() palette, pt parsedTool, repeatCount int) {
	obj := strings.TrimSpace(pt.Object)
	if obj != "" {
		fg := func() style.Color {
			if pt.IsInterrupted {
				return pal().TextSubtle
			}
			return pal().TextMuted
		}
		ui.Text(obj).Style(style.FontSize(12.5), style.FontWeight(420), style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
	}
	if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
		ui.Text(sub).Style(style.Font(func() string { return pal().CodeFont }), style.FontSize(11.5), style.TextColor(func() style.Color { return pal().TextSubtle }), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
	}
	if pt.Chip != "" {
		ui.Text(pt.Chip).Style(style.Font(func() string { return pal().CodeFont }), style.FontSize(11), style.TextColor(func() style.Color { return pal().TextSubtle }), style.SingleLine(true), style.NoShrink(true))
	}
	if repeatCount > 1 {
		ui.Textf("×%d", repeatCount).Style(style.Font(func() string { return pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(440), style.TextColor(func() style.Color { return pal().TextSubtle }), style.SingleLine(true), style.NoShrink(true))
	}
}

// v1StepRightMeta renders right-aligned result summary, diff stats, verify check,
// failure badge, and duration (shown ONLY when ≥1s per SPEC §5.2).
func (s *desktop) v1StepRightMeta(pt parsedTool, duration func() time.Duration, narrow func() bool) {
	s.v1StepRightMetaSettling(pt, duration, narrow, nil, nil)
}

func (s *desktop) v1StepRightMetaSettling(pt parsedTool, duration func() time.Duration, narrow func() bool, anim *stepSettleAnim, settle *ui.Animated) {
	revealAttr := settleMetaRevealStyle(settle)
	switch {
	case pt.IsRunning:
		if pt.Category == toolCatTest && pt.TestInfo.Pass > 0 {
			lbl := s.trPairSig(fmt.Sprintf("%d passed", pt.TestInfo.Pass), fmt.Sprintf("%d 通过", pt.TestInfo.Pass))
			ui.Text(lbl).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true))
		}
	case pt.IsInterrupted:
		ui.Text(s.trSig("Interrupted")).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true), revealAttr)
	case pt.IsRealError:
	case pt.IsBenign && pt.ResultText != "":
		ui.Text(pt.ResultText).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true), revealAttr)
	case pt.Category == toolCatEdit || pt.Category == toolCatScript:
		// Diff counts are already next to the filename.
	case pt.IsVerify && pt.ResultText != "":
		ui.Row().Style(style.Align(style.Center), style.Gap(3), style.NoShrink(true), revealAttr).Children(func() {
			ui.Icon(kubai.Check()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.OkText })), style.NoShrink(true))
			ui.Text(pt.ResultText).Style(style.FontSize(11.5), style.FontWeight(450), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.OkText })), style.SingleLine(true))
		})
	case pt.ResultText != "":
		ui.Text(pt.ResultText).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true), revealAttr)
	}
	ui.Show(func() bool { return !narrow() && duration() >= time.Second }, func() {
		durAttr := style.Attr{}
		if settle != nil && anim != nil && !anim.snap.hadDuration {
			durAttr = revealAttr
		}
		ui.Text(func() string {
			_ = s.rxInit().language.Get()
			return fmtTraceDur(duration(), s.isZH())
		}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11),
			style.TextColor(s.palColor(func(p palette) style.Color {
				if pt.IsRunning {
					return p.RunAccent
				}
				if settle != nil && anim != nil && anim.snap.hadDuration {
					return p.RunAccent.Mix(p.TextSubtle, traceSegmentEase(settle.Get()))
				}
				return p.TextSubtle
			})), style.SingleLine(true), style.NoShrink(true), durAttr)
	})
}

// v1LiveSlice displays up to three lines of live output below a running command.
func v1LiveSlice(p palette, key string, lines []string, reduceMotion bool) {
	if len(lines) == 0 {
		return
	}
	if len(lines) > 3 {
		lines = lines[len(lines)-3:]
	}
	body := ui.Box().Key(key).Style(style.Width(style.Fill), style.Padding(1, 0, 4, 13.5), style.Overflow(style.Clip)).
		Style(traceCollapseTransition(p, reduceMotion))
	body.Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(2, 0, 2, 18.5), style.Gap(1)).Children(func() {
			for i, line := range lines {
				fg := p.TextMuted
				if i == len(lines)-1 {
					fg = p.Text
				}
				el := ui.Text(line).Key(fmt.Sprintf("%s/l%d", key, i)).Style(style.Font(p.CodeFont), style.FontSize(11.5), style.LineHeight(1.42), style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.Width(style.Fill))
				if !reduceMotion {
					el.ContentTransition(traceTextMorph(false, false))
				}
			}
		})
	})
}

// v1ErrorCard renders a flat borderless red left-rail diagnostic block directly beneath
// a failed step with extracted key lines and ghost action links (no card box, no redundant error banner).
func (s *desktop) v1ErrorCard(p palette, v *sessionView, e domain.Entry, pt parsedTool, totalLines int) {
	zh := s.isZH()
	rawOut := strings.Trim(platform.RepairMojibake(e.Text), "\r\n")
	keyLines := pt.ErrorKeyLines
	if len(keyLines) == 0 && rawOut != "" {
		keyLines = fallbackTailLines(nil, nonEmptyTrimmedLines(rawOut), 3)
	}
	if len(keyLines) == 0 && totalLines == 0 {
		return
	}

	ui.Box().Key("v1-err-"+e.ID).Style(style.Width(style.Fill), style.Padding(2, 0, 6, 13.5)).
		Style(s.palStyle(func(p palette) style.Attr { return traceCollapseTransition(p, s.reduceMotion()) })).Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(2, 0, 3, 16.5), style.Gap(4), style.BorderColor(s.palColor(func(p palette) style.Color { return p.FailAccent.Alpha(0.75) })), style.BorderWidth(0, 0, 0, 2)).Children(func() {
			// Up to 3 extracted key error lines directly on the canvas
			if len(keyLines) > 0 {
				ui.Column().Style(style.Width(style.Fill), style.Gap(1), style.Padding(1, 0, 2, 0)).Children(func() {
					for i, line := range keyLines {
						fg := p.TextMuted
						low := strings.ToLower(line)
						if strings.Contains(low, "fail") || strings.Contains(low, "error") || strings.Contains(low, "fatal") || strings.Contains(low, "denied") {
							fg = p.FailAccent
						} else if goFileLocRe.MatchString(line) {
							fg = p.Text
						}
						ui.Text(line).Key(fmt.Sprintf("v1-err-l-%s-%d", e.ID, i)).
							Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5), style.LineHeight(1.48), style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.Width(style.Fill)).Selectable()
					}
				})
			}

			// Borderless ghost action links
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
				outLbl := s.tr("Full output")
				if totalLines > 3 {
					if zh {
						outLbl = fmt.Sprintf("完整输出 · %d 行", totalLines)
					} else {
						outLbl = fmt.Sprintf("Full output · %d lines", totalLines)
					}
				}
				outBtn := ui.ButtonBase().Key("v1-err-out-"+e.ID).Label(outLbl).
					Style(style.Height(22), style.Padding(0, 6), style.Gap(5), style.Radius(5), style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer)).Style(s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }))
				outBtn.Style(
					s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover.Alpha(0.72))) }),
					s.palStyle(func(p palette) style.Attr {
						return style.When(func() bool { return v.isExpanded(e.ID) }, style.Background(p.SurfaceHover.Alpha(0.72)))
					}),
				)
				outBtn.Children(func() {
					ui.Icon(kubai.ScrollText()).Style(style.Width(11.5), style.Height(11.5)).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.NoShrink(true))
					ui.Text(outLbl).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
				}).OnClick(func() {
					v.toggleExpanded(e.ID)
				})

				copyPayload := strings.Join(keyLines, "\n")
				if copyPayload == "" {
					copyPayload = rawOut
				}
				if copyPayload != "" {
					action.CopyButton(copyPayload, action.CopyButtonProps{Size: ltheme.Small}).Key("v1-err-copy-" + e.ID)
				}
			})
		})
	})
}

// v1FileChips shows file links and edit counts below multi-file edits or script steps.
func (s *desktop) v1FileChips(p palette, v *sessionView, e domain.Entry, files []fileEditStat, running bool) {
	if len(files) == 0 {
		return
	}
	const maxChips = 6
	visible := files
	extra := 0
	if len(files) > maxChips {
		visible = files[:5]
		extra = len(files) - 5
	}
	ui.Box().Key("v1-fchips-"+e.ID).Style(style.Width(style.Fill), style.Padding(1, 0, 4, 13.5)).
		Style(s.palStyle(func(p palette) style.Attr { return traceCollapseTransition(p, s.reduceMotion()) })).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Padding(1, 0, 1, 18.5), style.Gap(10), style.Align(style.Center)).Children(func() {
			for i, f := range visible {
				item := f
				chip := ui.ButtonBase().Key(fmt.Sprintf("v1-fc-%s-%d", e.ID, i)).Label(shortBasePath(item.Path)).
					Style(style.Height(20), style.Padding(0, 4), style.Gap(5), style.Radius(4), style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer)).Style(s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }))
				chip.Style(s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover.Alpha(0.70))) }))
				chip.Children(func() {
					fileIconView(item.Path, 12)
					ui.Text(shortBasePath(item.Path)).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5), style.FontWeight(500), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
					if item.Added > 0 || item.Removed > 0 {
						animatedDiffStats(s.pal, fmt.Sprintf("v1-fcd-%s-%d", e.ID, i), item.Added, item.Removed, running)
					}
				}).OnClick(func() {
					v.toggleExpanded(e.ID)
				})
			}
			if extra > 0 {
				moreLbl := fmt.Sprintf("+%d", extra)
				if s.isZH() {
					moreLbl = fmt.Sprintf("还有 %d 个", extra)
				}
				ui.Text(moreLbl).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.NoShrink(true))
			}
		})
	})
}

// ============================================================================
// V1 ExploreGroup (SPEC §5.1, §5.4, §5.12)
// ============================================================================

type exploreGroupStats struct {
	Files    int
	Searches int
	Lists    int
	Gits     int
	Benign   int
	Fails    int
	RunningN int

	firstStart, lastEnd time.Time
	openEnd             bool
}

func (st exploreGroupStats) duration(now time.Time) time.Duration {
	end := st.lastEnd
	if st.openEnd && now.After(end) {
		end = now
	}
	if st.firstStart.IsZero() || !end.After(st.firstStart) {
		return 0
	}
	return end.Sub(st.firstStart)
}

func computeExploreGroupStats(entries []domain.Entry, parsed []parsedTool) exploreGroupStats {
	var st exploreGroupStats
	fileSet := make(map[string]struct{}, len(parsed))
	for i, pt := range parsed {
		if pt.IsRunning {
			st.RunningN++
		}
		if pt.IsBenign {
			st.Benign++
		}
		if pt.IsRealError {
			st.Fails++
		}
		switch pt.Category {
		case toolCatRead:
			if len(pt.ReadFiles) > 0 {
				for _, fp := range pt.ReadFiles {
					fileSet[normalizeEditFileKey(fp)] = struct{}{}
				}
			} else if pt.FileKey != "" {
				fileSet[normalizeEditFileKey(pt.FileKey)] = struct{}{}
			} else {
				st.Files++
			}
		case toolCatSearch:
			st.Searches++
		case toolCatList:
			st.Lists++
		case toolCatGit:
			st.Gits++
		}
		if i < len(entries) && !entries[i].StartedAt.IsZero() {
			sAt := entries[i].StartedAt
			if st.firstStart.IsZero() || sAt.Before(st.firstStart) {
				st.firstStart = sAt
			}
			eAt := entries[i].EndedAt
			if pt.IsRunning || eAt.IsZero() {
				st.openEnd = true
			} else if eAt.After(st.lastEnd) {
				st.lastEnd = eAt
			}
		}
	}
	st.Files += len(fileSet)
	return st
}

func formatExploreCounts(st exploreGroupStats, zh bool) string {
	var parts []string
	if zh {
		if st.Files > 0 {
			parts = append(parts, fmt.Sprintf("%d 个文件", st.Files))
		}
		if st.Searches > 0 {
			parts = append(parts, fmt.Sprintf("%d 次搜索", st.Searches))
		}
		if st.Lists > 0 {
			parts = append(parts, fmt.Sprintf("列目录 %d", st.Lists))
		}
		if st.Gits > 0 {
			parts = append(parts, fmt.Sprintf("git %d", st.Gits))
		}
		if len(parts) == 0 {
			return "工作区"
		}
		return strings.Join(parts, " · ")
	}
	if st.Files > 0 {
		parts = append(parts, fmt.Sprintf("%d files", st.Files))
	}
	if st.Searches > 0 {
		parts = append(parts, fmt.Sprintf("%d searches", st.Searches))
	}
	if st.Lists > 0 {
		parts = append(parts, fmt.Sprintf("%d lists", st.Lists))
	}
	if st.Gits > 0 {
		parts = append(parts, fmt.Sprintf("%d git", st.Gits))
	}
	if len(parts) == 0 {
		return "workspace"
	}
	return strings.Join(parts, " · ")
}

func (s *desktop) v1ExploreGroup(p palette, v *sessionView, row *timelineRow) {
	c := ui.Current()
	key := row.key + "/group"
	open := func() bool { return v.isExpanded(key) }
	prog := s.animatedDisclosureProgress(open, s.reduceMotion)
	stats := s.toolSummary(row).explore
	live := stats.RunningN > 0
	clock := liveClockSignal(live, 250*time.Millisecond)
	duration := func() time.Duration { return stats.duration(clock.Get()) }
	narrow := func() bool { return c.Size().Get().Width < 520 }
	zhNow := s.isZH()
	parLiveLabel := ""
	if stats.RunningN > 1 {
		if zhNow {
			parLiveLabel = fmt.Sprintf("并行 %d", stats.RunningN)
		} else {
			parLiveLabel = fmt.Sprintf("parallel %d", stats.RunningN)
		}
	}
	snapKey := "explore/" + key
	settleAnim, settle := s.stepSettleState(v, snapKey, live, func() liveStepSnapshot {
		vLive := "Exploring"
		if zhNow {
			vLive = "正在探索"
		}
		return liveStepSnapshot{
			icon:          kubai.Layers(),
			verb:          vLive,
			hadDuration:   stats.duration(c.Now()) >= time.Second,
			parallelLabel: parLiveLabel,
			isGroupPill:   true,
			hadShimmer:    true,
		}
	})
	if live {
		recordLiveStepDurationSeen(v, snapKey, duration)
	}
	wrap := ui.Column().Key(key+"/wrap").Style(style.Width(style.Fill), style.Gap(0),
		s.palStyle(func(p palette) style.Attr {
			_ = s.rxInit().runsRev.Get()
			return traceRowEnterTransition(p, s.reduceMotion(), s.isRunActiveState(row.runID))
		}))
	wrap.Children(func() {
		tr := ui.ButtonBase().Key(key+"/toggle").Expanded(open).Style(
			style.Width(style.Fill), style.Height(26), style.Padding(0, 6, 0, 4), style.Gap(8),
			style.Radius(7), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover.Alpha(0.70))))
			}),
		).OnClick(func() { v.toggleTimelineDetails(key) })
		tr.Children(func() {
			if live {
				v1LiveStepIcon(key+"/live-ic", kubai.Layers(), 13.5,
					s.palColor(func(p palette) style.Color { return p.RunAccent }), s.reduceMotion)
			} else if settle != nil && settleAnim != nil {
				v1SettlingIconSlot(s.pal, key, settleAnim.snap.icon, kubai.Layers(), 20, 13.5,
					func(p palette) style.Color { return p.RunAccent },
					func(p palette) style.Color { return p.IconMuted },
					settleAnim.startedAt, settle)
			} else {
				ui.Box().Key(key+"/ic-slot").Style(style.Width(20), style.Height(20), style.Align(style.Center),
					style.Justify(style.Center), style.NoShrink(true)).Children(func() {
					ui.Icon(kubai.Layers()).Style(style.FontSize(13.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
				})
			}
			ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(6), style.Align(style.Center)).Children(func() {
				muted := s.palColor(func(p palette) style.Color { return p.TextMuted })
				if live {
					verb := s.trPairSig("Exploring", "正在探索")
					el := liveText(key+"/verb", verb, true, s.reduceMotion).Style(style.FontSize(12.5),
						style.FontWeight(450), style.TextColor(muted), style.SingleLine(true), style.NoShrink(true))
					vLive := "Exploring"
					if zhNow {
						vLive = "正在探索"
					}
					recordLiveStepVerbWidth(v, snapKey, vLive, el)
				} else if settle != nil && settleAnim != nil {
					doneVerb := "Explored"
					if s.isZH() {
						doneVerb = "探索"
					}
					v1SettlingVerbSlot(key, doneVerb, 450, muted, settleAnim, settle)
				} else {
					ui.Text(s.trPairSig("Explored", "探索")).Style(style.FontSize(12.5),
						style.FontWeight(450), style.TextColor(muted), style.SingleLine(true), style.NoShrink(true))
				}
				ui.Text(func() string {
					_ = s.rxInit().language.Get()
					return formatExploreCounts(stats, s.isZH())
				}).Key(key+"/cnt").Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true),
					style.Ellipsis("…"), style.MinWidth(0)).ContentTransition(traceTextMorph(s.reduceMotionPeek(), false))
				if stats.RunningN > 1 {
					lbl := s.trPairSig(fmt.Sprintf("parallel %d", stats.RunningN), fmt.Sprintf("并行 %d", stats.RunningN))
					parBox := ui.Box().Key(key+"/par").Style(style.Height(18), style.Padding(0, 5), style.Radius(4),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Background(s.palColor(func(p palette) style.Color { return p.RunAccent.Alpha(0.14) })),
						s.palStyle(func(p palette) style.Attr { return traceStopBtnTransition(p, s.reduceMotion()) }),
					)
					parBox.Children(func() {
						ui.Text(lbl).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(s.palColor(func(p palette) style.Color { return p.RunAccent })), style.SingleLine(true))
					})
					recordLiveStepParallelWidth(v, snapKey, parLiveLabel, parBox)
				} else if settle != nil && settleAnim != nil {
					v1SettlingParallelExit(s.pal, key, settleAnim, settle)
				}
			})
			ui.Row().Style(style.Align(style.Center), style.Gap(7), style.NoShrink(true)).Children(func() {
				ui.Show(func() bool { return !narrow() }, func() {
					if stats.Benign > 0 {
						lbl := s.trPairSig(fmt.Sprintf("%d empty", stats.Benign), fmt.Sprintf("%d 次无匹配", stats.Benign))
						ui.Text(lbl).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), settleMetaRevealStyle(settle))
					}
					ui.Show(func() bool { return duration() >= time.Second }, func() {
						durAttr := style.Attr{}
						if settle != nil && settleAnim != nil && !settleAnim.snap.hadDuration {
							durAttr = settleMetaRevealStyle(settle)
						}
						ui.Text(func() string {
							_ = s.rxInit().language.Get()
							return fmtTraceDur(duration(), s.isZH())
						}).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color {
								if live {
									return p.RunAccent
								}
								if settle != nil && settleAnim != nil && settleAnim.snap.hadDuration {
									return p.RunAccent.Mix(p.TextSubtle, traceSegmentEase(settle.Get()))
								}
								return p.TextSubtle
							})), style.SingleLine(true), durAttr)
					})
				})
				ui.Icon(kubai.ChevronRight()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true),
					ui.LivePose(func() style.Transform { return style.Transform{Rotate: 90 * prog.Get()} }))
			})
		})
	})
}

// ============================================================================
// V1 StepLine + LiveSlice + ErrorCard + FileChips + Expanded Inspector
// ============================================================================

func (s *desktop) v1StepRow(p palette, v *sessionView, row *timelineRow) {
	c := ui.Current()
	if len(row.tools) == 0 {
		return
	}
	// Latest entry holds the final state & output; repeatCount > 1 merges identical consecutive steps.
	e := row.tools[len(row.tools)-1]
	pt := s.classifyToolEntry(e)
	repeatCount := len(row.tools)

	// Compute merged wall-clock elapsed duration (so parallel edits don't multiply duration),
	// preserve running state if ANY merged edit is still in flight, and aggregate +added/-removed
	// line counts across merged consecutive edits (e.g. `已编辑 foo.go · 2 次 +6 -4`).
	now := c.Now()
	totalDur := time.Duration(0)
	if repeatCount > 1 && pt.Category == toolCatEdit {
		totalAdded, totalRemoved := 0, 0
		var minStart, maxEnd time.Time
		anyRunning := false
		var mergedFiles []fileEditStat
		fileIdx := make(map[string]int, 2)
		for _, item := range row.tools {
			itemPT := s.classifyToolEntry(item)
			if itemPT.IsRunning {
				anyRunning = true
			}
			if !item.StartedAt.IsZero() {
				if minStart.IsZero() || item.StartedAt.Before(minStart) {
					minStart = item.StartedAt
				}
				end := item.EndedAt
				if itemPT.IsRunning || end.IsZero() {
					if itemPT.IsRunning {
						end = now
					} else {
						end = item.StartedAt
					}
				}
				if maxEnd.IsZero() || end.After(maxEnd) {
					maxEnd = end
				}
			}
			totalAdded += itemPT.Added
			totalRemoved += itemPT.Removed
			if itemPT.IsDiff {
				pt.IsDiff = true
			}
			for _, f := range itemPT.EditFiles {
				key := strings.ToLower(strings.TrimSpace(f.Path))
				if idx, ok := fileIdx[key]; ok {
					mergedFiles[idx].Added += f.Added
					mergedFiles[idx].Removed += f.Removed
				} else {
					fileIdx[key] = len(mergedFiles)
					mergedFiles = append(mergedFiles, f)
				}
			}
		}
		if anyRunning {
			pt.IsRunning = true
		}
		if !minStart.IsZero() && maxEnd.After(minStart) {
			totalDur = maxEnd.Sub(minStart)
		}
		pt.Added = totalAdded
		pt.Removed = totalRemoved
		if len(mergedFiles) > 0 {
			pt.EditFiles = mergedFiles
		}
	} else {
		for _, item := range row.tools {
			d := entryDuration(item, now, item.ID == e.ID && pt.IsRunning)
			totalDur += d
		}
	}
	s.v1RenderStepTools(p, v, row.tools, e, pt, repeatCount, totalDur, row.parallelTotal, row.parallelIndex, false)
}

func (s *desktop) v1RenderStep(p palette, v *sessionView, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup bool) {
	s.v1RenderStepTools(p, v, []domain.Entry{e}, e, pt, repeatCount, dur, parallelTotal, parallelIndex, inGroup)
}

func (s *desktop) v1RenderStepTools(p palette, v *sessionView, tools []domain.Entry, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup bool) {
	if files := pt.multiFileEdits(); len(tools) == 1 && len(files) > 0 {
		// Small disclosure animations render their children together before
		// handing off to the individual virtual rows.
		ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
			for _, file := range files {
				s.v1FileEditStep(p, v, e, pt, file, inGroup)
			}
		})
		return
	}
	s.v1RenderStepLine(p, v, tools, e, pt, repeatCount, dur, parallelTotal, parallelIndex, inGroup, false)
}

func (s *desktop) v1FileEditStep(p palette, v *sessionView, e domain.Entry, pt parsedTool, file fileEditStat, inGroup bool) {
	name := shortBasePath(file.Path)
	for _, other := range pt.EditFiles {
		if other.Path != file.Path && shortBasePath(other.Path) == name {
			name = normalizeEditFileKey(file.Path)
			break
		}
	}
	pt.FileKey, pt.Object = file.Path, name
	pt.Added, pt.Removed, pt.EditFiles = file.Added, file.Removed, nil
	s.v1RenderStepLine(p, v, []domain.Entry{e}, e, pt, 1, 0, 0, 0, inGroup, true)
}

func (s *desktop) v1RenderStepLine(p palette, v *sessionView, tools []domain.Entry, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup, fileOnly bool) {
	c := ui.Current()
	narrow := func() bool { return c.Size().Get().Width < 480 }
	hasDetails := strings.TrimSpace(e.Text) != "" || pt.RawCommand != "" || e.OutputLines > 0
	if !hasDetails {
		for _, item := range tools {
			if strings.TrimSpace(item.Text) != "" || item.OutputLines > 0 {
				hasDetails = true
				break
			}
		}
	}
	var imagePath string
	if pt.Category == toolCatRead || pt.Category == toolCatImage || pt.Category == toolCatMCP {
		filePath := pt.FileKey
		if strings.Contains(filePath, "://") {
			parsed, _ := parseFileLinkDest(filePath)
			filePath = parsed.Path
		}
		if isPreviewableImagePath(filePath) {
			t, _ := s.current()
			imagePath, _, _ = resolveFilePathForThread(filePath, t.Worktree)
		}
	}

	totalLines := e.OutputLines
	if totalLines == 0 && strings.TrimSpace(e.Text) != "" {
		totalLines = countTextLines(e.Text)
	}

	rowH := float32(25)
	if inGroup {
		rowH = 24
	}

	stepKey := e.ID
	if len(tools) > 0 && tools[0].ID != "" {
		stepKey = tools[0].ID
	}
	if fileOnly {
		stepKey += "/file/" + normalizeEditFileKey(pt.FileKey)
	}
	expanded := func() bool { return v.isExpanded(stepKey) || (!fileOnly && e.ID != stepKey && v.isExpanded(e.ID)) }
	prog := s.animatedDisclosureProgress(expanded, s.reduceMotion)
	hovered := ui.NewSignal(false)
	timed := pt.IsRunning && !fileOnly && !e.StartedAt.IsZero()
	if pt.IsRunning && !fileOnly && !timed && len(tools) > 1 && pt.Category == toolCatEdit {
		for _, tool := range tools {
			if !tool.StartedAt.IsZero() && (tool.Status == "running" || tool.Status == "inProgress") {
				timed = true
				break
			}
		}
	}
	clock := liveClockSignal(timed, 250*time.Millisecond)
	startedAt := clock.Peek()
	duration := func() time.Duration {
		if timed {
			return dur + clock.Get().Sub(startedAt)
		}
		return dur
	}
	snapKey := "step/" + stepKey
	zhNow := s.isZH()
	parLiveLabel := ""
	if parallelTotal > 1 && parallelIndex == 0 && pt.IsRunning {
		if zhNow {
			parLiveLabel = fmt.Sprintf("· 并行 %d", parallelTotal)
		} else {
			parLiveLabel = fmt.Sprintf("· parallel %d", parallelTotal)
		}
	}
	settleAnim, settle := s.stepSettleState(v, snapKey, pt.IsRunning, func() liveStepSnapshot {
		verb, full := stepRunningVerbAndText(pt, zhNow)
		return liveStepSnapshot{
			icon:          pt.Icon,
			verb:          verb,
			fullText:      full,
			hadDuration:   dur >= time.Second,
			parallelLabel: parLiveLabel,
			hadShimmer:    true,
		}
	})
	if pt.IsRunning {
		recordLiveStepDurationSeen(v, snapKey, duration)
	}
	var imageSrc *ui.Memo[ui.ImageSource]
	if imagePath != "" {
		imageSrc = ui.NewMemo(func() ui.ImageSource {
			_ = s.rxInit().imageViewerRev.Get()
			src, _, _ := s.loadPreviewImageRender(imagePath)
			return src
		})
	}
	outer := ui.Column().Key("v1-step-" + stepKey).Style(style.Width(style.Fill))
	filterErrors, rawJSON := ui.NewSignal(false), ui.NewSignal(false)
	outer.Children(func() {
		tr := ui.ButtonBase().Key("v1-step-btn-"+stepKey).Expanded(expanded).Style(
			style.Width(style.Fill), style.MinHeight(rowH), style.Padding(0, 6, 0, 2), style.Radius(6),
			style.Gap(7), style.Align(style.Center), style.Justify(style.Start),
		)
		if hasDetails {
			tr.Style(style.Cursor(style.CursorPointer),
				s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover.Alpha(0.55))) }),
			).OnHover(hovered.Set).OnClick(func() {
				next := !ui.Untrack(expanded)
				v.setExpanded(stepKey, next)
				if !fileOnly && e.ID != stepKey {
					v.setExpanded(e.ID, false)
				}
			})
		} else {
			tr.Disabled(true)
		}

		tr.Children(func() {
			v1StepGlyphSettling(s.pal, "g-"+stepKey, pt, s.reduceMotion, settleAnim, settle)
			ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(6), style.Align(style.Center)).Children(func() {
				ui.DynamicOn(func() bool {
					_ = s.rxInit().language.Get()
					return s.isZH()
				}, func(zh bool) {
					showSummary := func(open bool) {
						s.renderCodexStepSummarySettling(p, v, snapKey, "sm-"+stepKey, pt, repeatCount, open, 1, s.reduceMotionPeek(), settleAnim, settle)
					}
					if pt.Category == toolCatEdit && !pt.IsRunning && !fileOnly {
						ui.Show(expanded, func() { showSummary(true) }, func() { showSummary(false) })
					} else {
						showSummary(false)
					}
					if parallelTotal > 1 && parallelIndex == 0 && pt.IsRunning {
						label := fmt.Sprintf("· parallel %d", parallelTotal)
						if zh {
							label = fmt.Sprintf("· 并行 %d", parallelTotal)
						}
						parEl := ui.Text(label).Style(style.FontSize(11), style.FontWeight(460), style.TextColor(s.palColor(func(p palette) style.Color { return p.RunAccent })), style.SingleLine(true), style.NoShrink(true))
						recordLiveStepParallelWidth(v, snapKey, parLiveLabel, parEl)
					} else if settle != nil && settleAnim != nil {
						v1SettlingParallelExit(s.pal, "sm-"+stepKey, settleAnim, settle)
					}
				})
			})

			ui.Row().Style(style.Align(style.Center), style.Gap(7), style.NoShrink(true)).Children(func() {
				if imageSrc != nil {
					ui.Show(func() bool { return imageSrc.Get() == nil }, func() {
						chipKey := "tool-img-preview-" + stepKey
						prevChip := ui.ButtonBase().Key(chipKey).Label(s.trSig("Preview image")).Style(
							style.Height(20), style.Padding(0, 7), style.Gap(4), style.Radius(999), style.Align(style.Center),
							style.NoShrink(true), style.Background(s.palColor(func(p palette) style.Color { return p.Surface })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
							style.Cursor(style.CursorZoomIn), s.palStyle(func(p palette) style.Attr {
								return style.Hover(style.Background(p.SurfaceHover), style.BorderColor(p.Border))
							}),
						)
						s.registerImageOrigin(chipKey, prevChip, 10)
						prevChip.Children(func() {
							ui.Icon(kubai.Eye()).Style(style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })), style.NoShrink(true))
							ui.Text(s.trSig("Preview image")).Style(style.FontSize(10.5), style.FontWeight(460), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
						}).OnClick(func() {
							s.openImageFileFrom(imagePath, "", chipKey, prevChip.Bounds(), 10, prevChip.FocusVisible())
						})
					})
				}
				s.v1StepRightMetaSettling(pt, duration, narrow, settleAnim, settle)
				if hasDetails {
					ui.Show(func() bool {
						open := expanded()
						return !(pt.Category == toolCatEdit && open && !fileOnly) && (hovered.Get() || open)
					}, func() {
						ui.Icon(kubai.ChevronRight()).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.NoShrink(true),
							ui.LivePose(func() style.Transform { return style.Transform{Rotate: 90 * prog.Get()} }))
					})
				}
			})
		})

		if fileOnly {
			tr.Tooltip(normalizeEditFileKey(pt.FileKey))
		} else if pt.RawCommand != "" {
			tr.Tooltip(func() string {
				if !expanded() {
					return truncateInline(pt.RawCommand, 160)
				}
				return ""
			})
		}

		if imageSrc != nil {
			ui.Show(func() bool { return imageSrc.Get() != nil }, func() {
				thumbSize := func() ui.Size {
					w, h := ui.ImageSize(imageSrc.Get())
					const maxW, maxH = 168, 104
					if w <= 0 || h <= 0 {
						return ui.Size{Width: maxW, Height: maxH}
					}
					scale := min(1, maxW/w, maxH/h)
					return ui.Size{Width: max(24, w*scale), Height: max(24, h*scale)}
				}
				thumbKey := "tool-img-preview-" + stepKey
				preview := ui.ButtonBase().Key(thumbKey).Label(s.trSig("Preview image")).Style(
					style.AlignSelf(style.Start), style.Margin(3, 0, 5, 25), style.MaxWidth(style.Percent(92)),
					style.Radius(7), style.Background(s.palColor(func(p palette) style.Color { return p.Surface })), style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					style.Overflow(style.Clip), style.Cursor(style.CursorZoomIn),
					style.Width(func() float32 { return thumbSize().Width }), style.Height(func() float32 { return thumbSize().Height }),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Hover(style.BorderColor(p.Border)), style.FocusVisible(style.BorderColor(p.Border)))
					}),
				)
				s.registerImageOrigin(thumbKey, preview, 7)
				preview.Children(func() {
					ui.Image(imageSrc.Get).Fit(ui.Contain).Label(shortBasePath(imagePath)).Style(
						style.Width(style.Fill), style.Height(style.Fill),
						ui.LiveOpacity(func() float32 { return boolToF32(!s.isImageOriginHidden(thumbKey, s.reduceMotion())) }),
					)
				}).OnClick(func() {
					s.openImageFileFrom(imagePath, "", thumbKey, preview.Bounds(), 7, preview.FocusVisible())
				})
			})
		}

		if hasDetails {
			s.animatedDisclosureBody("v1-step-detail-"+stepKey, expanded, prog, func() {
				s.v1ExpandedInspector(p, tools, e, pt, totalLines, fileOnly, filterErrors, rawJSON)
			})
		}
	})
}

// v1ExpandedInspector renders the upgraded SPEC §5.6 expanded view:
// - Output viewer with All / Errors-only filter, long-output head+tail folding bar, copy command & copy output
// - Search results grouped by file with hit counts
// - MCP structured key-value view with sensitive token/email redaction + Raw JSON toggle
// - Diff file chips header for multi-file edits
func (s *desktop) v1ExpandedInspector(p palette, tools []domain.Entry, e domain.Entry, pt parsedTool, totalLines int, fileOnly bool, filterErrors, rawJSON *ui.Signal[bool]) {
	zh := s.isZH()
	rawOutText := strings.Trim(e.Text, "\r\n")
	hasCmd := strings.TrimSpace(pt.RawCommand) != ""
	hasOut := strings.TrimSpace(rawOutText) != ""
	formattedEditDiff := false

	// For Edit tool steps, render the cached Codex-style rounded line-numbered diff card directly
	// BEFORE doing any uncached mojibake/LCS diff formatting (O(1) cache hit on every frame!).
	if pt.Category == toolCatEdit {
		fallback := pt.FileKey
		if fileOnly {
			fallback = ""
		}
		diffFiles := getCachedInlineDiff(tools, fallback)
		if fileOnly {
			path := normalizeEditFileKey(platform.RepairMojibake(pt.FileKey))
			var selected []inlineDiffFile
			for i, file := range diffFiles {
				if normalizeEditFileKey(file.FilePath) == path {
					selected = diffFiles[i : i+1]
					break
				}
			}
			diffFiles = selected
		}
		if len(diffFiles) > 0 {
			ui.Column().Key("edit-diff-wrap-"+e.ID).Style(style.Width(style.Fill), style.Padding(4, 0, 6, 0)).Children(func() {
				s.renderCodexInlineDiffCards(p, "edit-diff-"+e.ID, diffFiles)
			})
			return
		}
		if fileOnly {
			ui.Text(s.tr("No diff available for this file.")).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.Margin(2, 0, 6, 25))
			return
		}
	}

	outText := rawOutText
	if hasOut {
		outText = platform.RepairMojibake(rawOutText)
	}
	if pt.Category == toolCatEdit {
		if diffOut, ok := formatEditEntriesAsDiff(tools); ok && strings.TrimSpace(diffOut) != "" {
			outText = diffOut
			hasOut = true
			pt.IsDiff = true
			formattedEditDiff = true
		} else if obj, trailing := splitLeadingJSONObject(outText); obj != nil && strings.TrimSpace(trailing) != "" {
			outText = strings.TrimSpace(trailing)
			hasOut = true
		}
	}

	ui.Box().Key("tool-rail-"+e.ID).Style(style.Width(style.Fill), style.Padding(2, 0, 6, 10)).Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(2, 0, 4, 15), style.Gap(6)).Children(func() {
			// Multi-file edit flat inline links (no card or bordered chips)
			if (pt.Category == toolCatEdit || pt.Category == toolCatScript) && len(pt.EditFiles) > 1 {
				ui.Row().Key("tool-edit-files-"+e.ID).Style(style.Width(style.Fill), style.Wrap(true), style.Gap(10), style.Align(style.Center)).Children(func() {
					for i, f := range pt.EditFiles {
						ui.Row().Key(fmt.Sprintf("edit-f-%s-%d", e.ID, i)).Style(style.Height(20), style.Gap(5), style.Align(style.Center)).Children(func() {
							fileIconView(f.Path, 12)
							ui.Text(shortBasePath(f.Path)).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.FontWeight(520), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
							if f.Added > 0 || f.Removed > 0 {
								animatedDiffStats(s.pal, fmt.Sprintf("fdiff-%s-%d", e.ID, i), f.Added, f.Removed, pt.IsRunning)
							}
						})
					}
				})
			}

			// Command line
			if hasCmd {
				cmdText := strings.Trim(pt.RawCommand, "\r\n")
				cmdDisplay := "$ " + cmdText
				cmdBar := ui.Row().Key("tool-cmd-bar-"+e.ID).Style(style.Width(style.Fill), style.Align(style.Start), style.Gap(6))
				cmdBar.Children(func() {
					ui.ScrollView().Key("tool-cmd-"+e.ID).Style(style.MaxHeight(120), style.Grow(1), style.MinWidth(0), style.Padding(0, 6, 0, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
						renderSyntaxCodeReactive("cmd-hl-"+e.ID, func() string { return cmdDisplay }, "bash", func() string { return s.pal().CodeFont }, 11.5, 1.55, true, 6, 8)
					})
					ui.Row().Style(style.Padding(3, 2, 2, 4), style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						if pt.ExitCode != nil && *pt.ExitCode != 0 {
							ecCol := p.TextSubtle
							if pt.IsRealError {
								ecCol = p.FailAccent
							}
							ecLbl := fmt.Sprintf("exit %d", *pt.ExitCode)
							if zh {
								ecLbl = fmt.Sprintf("退出码 %d", *pt.ExitCode)
							}
							ui.Text(ecLbl).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10.5), style.FontWeight(600), style.TextColor(ecCol), style.SingleLine(true))
						}
						action.CopyButton(cmdText, action.CopyButtonProps{Size: ltheme.Small}).Key("copy-cmd-" + e.ID)
					})
				})
				if hasOut {
					ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle.Alpha(0.75) })))
				}
			}

			// Flat text filter links (no boxed toolbar or bordered pills)
			showErrFilter := hasOut && (pt.IsRealError || pt.Category == toolCatTest || pt.Category == toolCatBuild)
			showMCPToggle := hasOut && pt.Category == toolCatMCP
			if showErrFilter || showMCPToggle {
				ui.Row().Key("insp-bar-"+e.ID).Style(style.Width(style.Fill), style.Height(22), style.Gap(10), style.Align(style.Center)).Children(func() {
					tabBtn := func(k, label string, active func() bool, onClick func()) {
						btn := ui.ButtonBase().Key(k).Label(label).Style(style.Height(20), style.Padding(0, 4), style.Radius(4), style.Align(style.Center), style.Cursor(style.CursorPointer)).Style(s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }))
						btn.Children(func() {
							ui.Text(label).Style(style.FontSize(11), style.FontWeight(500), style.SingleLine(true),
								s.palStyle(func(p palette) style.Attr {
									fg := p.TextSubtle
									if active() {
										fg = p.Text
									}
									return style.Of(style.TextColor(fg), style.Hover(style.TextColor(p.TextMuted)))
								}))
						}).OnClick(onClick)
					}
					if showErrFilter {
						allLbl := s.tr("All")
						if totalLines > 0 {
							allLbl = fmt.Sprintf("%s %d", allLbl, totalLines)
						}
						errLbl := s.tr("Errors only")
						if zh {
							errLbl = "只看错误"
						}
						tabBtn("f-all-"+e.ID, allLbl, func() bool { return !filterErrors.Get() }, func() { filterErrors.Set(false) })
						tabBtn("f-err-"+e.ID, errLbl, filterErrors.Get, func() { filterErrors.Set(true) })
					}
					if showMCPToggle {
						structLbl := "结构化"
						rawLbl := "原始 JSON"
						if !zh {
							structLbl = "Structured"
							rawLbl = "Raw JSON"
						}
						tabBtn("mcp-st-"+e.ID, structLbl, func() bool { return !rawJSON.Get() }, func() { rawJSON.Set(false) })
						tabBtn("mcp-raw-"+e.ID, rawLbl, rawJSON.Get, func() { rawJSON.Set(true) })
					}
					ui.Spacer()
					if e.OutputBytes > 64*1024 {
						kb := float64(e.OutputBytes) / 1024.0
						lbl := fmt.Sprintf("超过 64 KB (%.0f KB)", kb)
						if !zh {
							lbl = fmt.Sprintf(">64 KB (%.0f KB)", kb)
						}
						ui.Text(lbl).Style(style.FontSize(10.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
					}
				})
			}

			ui.Dynamic(func() {
				// Structured MCP output
				if showMCPToggle && !rawJSON.Get() {
					if obj, _ := splitLeadingJSONObject(outText); len(obj) > 0 {
						keys := make([]string, 0, len(obj))
						for k := range obj {
							keys = append(keys, k)
						}
						sort.Strings(keys)
						ui.Column().Key("mcp-kv-"+e.ID).Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
							limit := min(len(keys), 12)
							for _, k := range keys[:limit] {
								valBytes, _ := json.Marshal(obj[k])
								valStr := redactSensitiveText(truncateInline(strings.Trim(string(valBytes), `"`), 120))
								ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Start)).Children(func() {
									ui.Text(k).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.Width(116), style.SingleLine(true), style.Ellipsis("…"), style.NoShrink(true))
									ui.Text(valStr).Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.Grow(1), style.MinWidth(0)).Selectable()
								})
							}
						})
						return
					}
				}

				// Long-output Head + Folded Middle + Tail view (borderless hairline divider)
				if hasOut && !formattedEditDiff && !filterErrors.Get() && e.OutputHead != "" && e.OutputTail != "" && e.OutputLines > 400 {
					omitted := max(1, e.OutputLines-400)
					foldLbl := fmt.Sprintf("中间 %d 行已折叠 · 只保留头 200 行和尾 200 行 (共 %.0f KB)", omitted, float64(max(e.OutputBytes, len(outText)))/1024.0)
					if !zh {
						foldLbl = fmt.Sprintf("%d middle lines folded · head 200 & tail 200 kept (%.0f KB)", omitted, float64(max(e.OutputBytes, len(outText)))/1024.0)
					}
					ui.ScrollView().Key("tool-output-ht-"+e.ID).Style(style.MaxHeight(260), style.Width(style.Fill), style.Padding(0, 6, 0, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
						ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
							renderSyntaxCodeReactive("hl-head-"+e.ID, func() string { return platform.RepairMojibake(e.OutputHead) }, "", func() string { return s.pal().CodeFont }, 11.5, 1.52, true, 6, 8)
							ui.Row().Style(style.Width(style.Fill), style.Height(22), style.Gap(8), style.Align(style.Center)).Children(func() {
								ui.Box().Style(style.Width(16), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })), style.NoShrink(true))
								ui.Text(foldLbl).Style(style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true), style.Ellipsis("…"), style.Shrink(1), style.MinWidth(0))
								ui.Box().Style(style.Grow(1), style.Height(1), style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })))
							})
							renderSyntaxCodeReactive("hl-tail-"+e.ID, func() string { return platform.RepairMojibake(e.OutputTail) }, "", func() string { return s.pal().CodeFont }, 11.5, 1.52, true, 6, 8)
						})
					})
					return
				}

				// Standard or filtered output
				if hasOut {
					displayOut := outText
					if filterErrors.Get() {
						var filtered []string
						for _, raw := range strings.Split(strings.ReplaceAll(outText, "\r\n", "\n"), "\n") {
							low := strings.ToLower(raw)
							if strings.Contains(low, "fail") || strings.Contains(low, "error") ||
								strings.Contains(low, "panic") || strings.Contains(low, "fatal") ||
								goFileLocRe.MatchString(raw) {
								filtered = append(filtered, raw)
							}
						}
						if len(filtered) > 0 {
							displayOut = strings.Join(filtered, "\n")
						} else if zh {
							displayOut = "(未匹配到错误行)"
						} else {
							displayOut = "(No matching error lines)"
						}
					}
					lang := ""
					if pt.IsDiff {
						lang = "diff"
					}
					outHover := ui.NewSignal(false)
					outWrap := ui.Box().Key("tool-out-wrap-" + e.ID).Style(style.Width(style.Fill)).OnHover(outHover.Set)
					outWrap.Children(func() {
						ui.ScrollView().Key("tool-output-"+e.ID).Style(style.MaxHeight(240), style.Width(style.Fill), style.Padding(0, 10, 0, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
							renderSyntaxCodeReactive("hl-"+e.ID, func() string { return displayOut }, lang, func() string { return s.pal().CodeFont }, 11.5, 1.52, true, 6, 8)
						})
						copyWrap := ui.Box().Style(style.Position(style.Absolute), style.Top(2), style.Right(scrollbarGutter),
							style.Radius(5), style.Background(s.palColor(func(p palette) style.Color { return p.Canvas.Alpha(0.88) })), style.Opacity(0),
							style.When(outHover, style.Opacity(1)), style.FocusWithin(style.Opacity(1)),
							ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 130 * time.Millisecond}, Opacity: true}),
						).PassThrough(true)
						copyWrap.Children(func() {
							action.CopyButton(displayOut, action.CopyButtonProps{Size: ltheme.Small}).Key("copy-out-" + e.ID)
						})
					})
				}
			})
		})
	})
}
