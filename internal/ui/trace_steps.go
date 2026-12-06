package ui

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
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

func traceRowEnterTransition(p palette, reduceMotion, liveRun bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion || !liveRun {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration: 180 * time.Millisecond,
		Ease:     motion.SoftEase,
		Colors:   true,
		Enter:    &ui.Motion{Opacity: 0},
	}
}

func traceIconCrossfadeTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return p.Transition
	}
	if reduceMotion {
		return ui.ElementTransition{
			Duration:     120 * time.Millisecond,
			ExitDuration: 100 * time.Millisecond,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     190 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 140 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Enter:        &ui.Motion{Opacity: 0, Scale: 0.72},
		Exit:         &ui.Motion{Opacity: 0, Scale: 0.72},
	}
}

func traceCollapseTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration:     210 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 160 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Colors:       true,
		Enter:        &ui.Motion{Opacity: 0, Collapse: true},
		Exit:         &ui.Motion{Opacity: 0, Collapse: true},
	}
}

func traceStopBtnTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration:     180 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 140 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Enter:        &ui.Motion{Opacity: 0, Scale: 0.94},
		Exit:         &ui.Motion{Opacity: 0, Scale: 0.94},
	}
}

func traceTextMorph(reduceMotion bool, _ bool) ui.ContentTransition {
	if reduceMotion {
		return ui.ContentTransition{Animation: &ui.Animation{Duration: -1}}
	}
	// Pure in-place cross-fade (never unclipped vertical Numeric roll that bleeds stray digits).
	return ui.ContentTransition{
		Animation: &ui.Animation{Duration: 160 * time.Millisecond, Ease: ui.EaseOut},
	}
}

// v1LiveStepIcon renders a crisp monochrome/accent Lucide vector icon inside a 20×20
// trace slot with a gentle paint-only breathing pulse while active (0 view rebuilds;
// 0 FPS under ReduceMotion).
func v1LiveStepIcon(c *ui.Context, key string, icon *ui.SVG, size float32, color ui.Color, reduceMotion bool) {
	paintBreathingIcon(c, key, icon, 20, size, color, reduceMotion)
}

// v1SpinningLoaderIcon renders a crisp 14px smoothly rotating vector loader inside a
// 20×20 slot for the bottom live status line using paint-only repaintParts (0 view
// rebuilds; 0 FPS under ReduceMotion).
func v1SpinningLoaderIcon(c *ui.Context, key string, size float32, color ui.Color, reduceMotion bool) {
	paintSpinningIcon(c, key, kubai.Loader(), 20, size, color, 1100*time.Millisecond, reduceMotion)
}

// v1StepGlyph renders the 18×18 icon slot for any step state.
// Settled rows render a plain static Lucide icon (zero transition/animation overhead per row);
// only actively running rows breathe gently in phase with the shared live clock.
func v1StepGlyph(c *ui.Context, p palette, key string, pt parsedTool, reduceMotion bool) {
	if pt.IsRunning {
		v1LiveStepIcon(c, key+"/live-ic", pt.Icon, 13.5, p.RunAccent, reduceMotion)
		return
	}
	ic := pt.Icon
	col := p.IconMuted
	switch {
	case pt.IsRealError:
		if ic == nil {
			ic = kubai.SquareTerminal()
		}
		col = p.TextMuted
	case pt.IsInterrupted:
		ic = kubai.Ban()
		col = p.TextSubtle
	case pt.IsBenign:
		col = p.TextSubtle.Alpha(0.75)
	}
	if ic == nil {
		ic = kubai.SquareTerminal()
	}
	ui.Box(c).Size(18, 18).Center().Shrink(0).Children(func() {
		ui.Icon(c, ic).Size(13.5, 13.5).FontSize(13.5).TextColor(col).Shrink(0)
	})
}

// v1VerbText renders an unbolded calm step verb (regular weight matching Codex).
func v1VerbText(c *ui.Context, p palette, key string, pt parsedTool, reduceMotion bool) {
	verb := pt.VerbDone
	if pt.IsRunning {
		verb = pt.VerbRunning
	}
	if verb == "" {
		verb = pt.Label
	}
	fg := p.TextMuted
	if pt.IsRealError {
		fg = p.Text
	} else if !pt.IsRunning && (pt.IsInterrupted || pt.IsBenign) {
		fg = p.TextSubtle
	}
	if pt.IsRunning {
		liveText(c, key+"/verb", verb, true, reduceMotion).
			FontSize(12.5).FontWeight(450).TextColor(fg).SingleLine().Shrink(0)
		return
	}
	ui.Text(c, verb).FontSize(12.5).FontWeight(420).TextColor(fg).SingleLine().Shrink(0)
}

// collapseCommandInline collapses multiline shell commands into a clean single-line summary.
func collapseCommandInline(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	return strings.Join(strings.Fields(s), " ")
}

// renderCodexStepSummary renders Codex-style unbolded single-line step summaries:
// - Commands: direct command line (or `Command failed (...)` in primary text on error)
// - Read: `已读取 <underlined file>`
// - List: `已列出 <dir> 中的文件`
// - Search: `已对“<pattern>”进行搜索`
// - Edit: `已编辑 <underlined file> +N -M` when collapsed, or `已编辑的文件` + chevron when expanded
func (s *desktop) renderCodexStepSummary(
	c *ui.Context,
	p palette,
	key string,
	pt parsedTool,
	repeatCount int,
	expanded bool,
	openProg float32,
	reduceMotion bool,
) {
	zh := s.isZH()
	underlineCol := p.TextSubtle.Alpha(0.55)
	if p.Dark {
		underlineCol = p.TextSubtle.Alpha(0.45)
	}

	renderText := func(txt string, fg ui.Color, weight int) {
		if pt.IsRunning {
			liveText(c, key+"/txt", txt, true, reduceMotion).
				FontSize(12.5).FontWeight(weight).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
			return
		}
		ui.Text(c, txt).FontSize(12.5).FontWeight(weight).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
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
			ui.Text(c, lbl).FontSize(12.5).FontWeight(430).TextColor(p.TextMuted).SingleLine().Shrink(0)
			if repeatCount > 1 && len(pt.EditFiles) <= 1 {
				cntLbl := fmt.Sprintf("· %d edits", repeatCount)
				if zh {
					cntLbl = fmt.Sprintf("· %d 次修改", repeatCount)
				}
				ui.Text(c, cntLbl).FontSize(11.5).FontFeatures("tnum").
					FontWeight(420).TextColor(p.TextSubtle).SingleLine().Shrink(0)
			}
			if len(pt.EditFiles) > 1 && (pt.Added > 0 || pt.Removed > 0) {
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					if pt.Added > 0 {
						ui.Text(c, fmt.Sprintf("+%d", pt.Added)).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(12).FontWeight(460).TextColor(p.DiffAdd).SingleLine()
					}
					if pt.Removed > 0 {
						ui.Text(c, fmt.Sprintf("-%d", pt.Removed)).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(12).FontWeight(460).TextColor(p.DiffDel).SingleLine()
					}
				})
			}
			ui.Icon(c, kubai.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * openProg)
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
			renderText(pt.Label, p.TextMuted, 420)
		} else if pt.IsRunning {
			ui.Row(c).AlignItems(ui.Center).Shrink(1).MinWidth(0).Children(func() {
				liveText(c, key+"/verb", prefix, true, reduceMotion).
					FontSize(12.5).FontWeight(420).TextColor(p.TextMuted).SingleLine().Shrink(0)
				ui.RichText(c,
					ui.Span{Text: name, Color: p.TextMuted, Size: 12.5, Weight: 420, Underline: true, DecorationColor: underlineCol, UnderlineOffset: 2},
				).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
			})
		} else {
			ui.RichText(c,
				ui.Span{Text: prefix, Color: p.TextMuted, Size: 12.5, Weight: 420},
				ui.Span{Text: name, Color: p.TextMuted, Size: 12.5, Weight: 420, Underline: true, DecorationColor: underlineCol, UnderlineOffset: 2},
			).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
		}
		if repeatCount > 1 {
			cntLbl := fmt.Sprintf("· %d edits", repeatCount)
			if zh {
				cntLbl = fmt.Sprintf("· %d 次", repeatCount)
			}
			ui.Text(c, cntLbl).FontSize(11.5).FontFeatures("tnum").
				FontWeight(420).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		if pt.Added > 0 || pt.Removed > 0 {
			if pt.IsRunning {
				animatedDiffStats(c, p, key+"/diff", pt.Added, pt.Removed, true)
			} else {
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					if pt.Added > 0 {
						ui.Text(c, fmt.Sprintf("+%d", pt.Added)).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(12).FontWeight(460).TextColor(p.DiffAdd).SingleLine()
					}
					if pt.Removed > 0 {
						ui.Text(c, fmt.Sprintf("-%d", pt.Removed)).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(12).FontWeight(460).TextColor(p.DiffDel).SingleLine()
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
			renderText(prefix+name, p.TextMuted, 440)
		} else {
			spans := []ui.Span{
				{Text: prefix, Color: p.TextMuted, Size: 12.5, Weight: 420},
				{Text: name, Color: p.TextMuted, Size: 12.5, Weight: 420, Underline: true, DecorationColor: underlineCol, UnderlineOffset: 2},
			}
			if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
				spans = append(spans, ui.Span{Text: " " + sub, Color: p.TextSubtle, Size: 11.5, Weight: 400})
			}
			ui.RichText(c, spans...).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
		}
		return

	case toolCatList:
		target := strings.TrimSpace(pt.Object)
		if target == "" {
			target = "."
		}
		var txt string
		if zh {
			if pt.IsRunning {
				txt = fmt.Sprintf("正在列出 %s 中的文件", target)
			} else {
				txt = fmt.Sprintf("已列出 %s 中的文件", target)
			}
		} else if pt.IsRunning {
			txt = fmt.Sprintf("Listing files in %s", target)
		} else {
			txt = fmt.Sprintf("Listed files in %s", target)
		}
		renderText(txt, p.TextMuted, 420)
		return

	case toolCatSearch:
		pat := strings.TrimSpace(pt.Object)
		var txt string
		if zh {
			if pat != "" {
				if pt.IsRunning {
					txt = fmt.Sprintf("正在对“%s”进行搜索", pat)
				} else {
					txt = fmt.Sprintf("已对“%s”进行搜索", pat)
				}
			} else if pt.IsRunning {
				txt = "正在搜索代码"
			} else {
				txt = "已搜索代码"
			}
		} else if pat != "" {
			if pt.IsRunning {
				txt = fmt.Sprintf("Searching for %q", pat)
			} else {
				txt = fmt.Sprintf("Searched for %q", pat)
			}
		} else if pt.IsRunning {
			txt = "Searching codebase"
		} else {
			txt = "Searched codebase"
		}
		if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
			txt += " · " + sub
		}
		renderText(txt, p.TextMuted, 420)
		return

	case toolCatCommand, toolCatGit, toolCatTest, toolCatBuild, toolCatScript:
		cmdLine := collapseCommandInline(pt.RawCommand)
		if cmdLine == "" {
			cmdLine = strings.TrimSpace(pt.Label)
		}
		if pt.IsRealError {
			txt := fmt.Sprintf("Command failed (%s)", cmdLine)
			renderText(txt, p.Text, 420)
			return
		}
		fg := p.TextMuted
		if pt.IsInterrupted {
			fg = p.TextSubtle
		}
		renderText(cmdLine, fg, 420)
		if pt.Category == toolCatScript && (pt.Added > 0 || pt.Removed > 0) {
			ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
				if pt.Added > 0 {
					ui.Text(c, fmt.Sprintf("+%d", pt.Added)).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(12).FontWeight(450).TextColor(p.DiffAdd).SingleLine()
				}
				if pt.Removed > 0 {
					ui.Text(c, fmt.Sprintf("-%d", pt.Removed)).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(12).FontWeight(450).TextColor(p.DiffDel).SingleLine()
				}
			})
		}
		return
	}

	// Default (MCP, kephal_computer, web, image, subagent, generic tool): calm unbolded verb + object
	v1VerbText(c, p, key, pt, reduceMotion)
	v1ObjectSpan(c, p, key, pt, repeatCount, reduceMotion)
}

// v1ObjectSpan renders the unbolded step object for non-command/non-file tools (MCP, web, image, subagent).
func v1ObjectSpan(c *ui.Context, p palette, key string, pt parsedTool, repeatCount int, reduceMotion bool) {
	obj := strings.TrimSpace(pt.Object)
	if obj != "" {
		fg := p.TextMuted
		if pt.IsInterrupted {
			fg = p.TextSubtle
		}
		ui.Text(c, obj).FontSize(12.5).FontWeight(420).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
	}
	if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
		ui.Text(c, sub).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
	}
	if pt.Chip != "" {
		ui.Text(c, pt.Chip).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}
	if repeatCount > 1 {
		ui.Text(c, fmt.Sprintf("×%d", repeatCount)).Font(p.CodeFont).FontFeatures("tnum").
			FontSize(11).FontWeight(440).TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}
}

// v1StepRightMeta renders right-aligned result summary, diff stats, verify check,
// failure badge, and duration (shown ONLY when ≥1s per SPEC §5.2).
func (s *desktop) v1StepRightMeta(c *ui.Context, p palette, key string, pt parsedTool, dur time.Duration, narrow bool) {
	zh := s.isZH()
	switch {
	case pt.IsRunning:
		if pt.Category == toolCatTest && pt.TestInfo.Pass > 0 {
			lbl := fmt.Sprintf("%d 通过", pt.TestInfo.Pass)
			if !zh {
				lbl = fmt.Sprintf("%d passed", pt.TestInfo.Pass)
			}
			ui.Text(c, lbl).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
		}
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.RunAccent).SingleLine().Shrink(0)
		}
		return

	case pt.IsInterrupted:
		ui.Text(c, s.tr("Interrupted")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		return

	case pt.IsRealError:
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		return

	case pt.IsBenign:
		if pt.ResultText != "" {
			ui.Text(c, pt.ResultText).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		return
	}

	if pt.Category == toolCatEdit || pt.Category == toolCatScript {
		// Edit diff counts are rendered inline right beside the filename (Codex style),
		// avoiding redundant right-side animated counters.
	} else if pt.IsVerify && pt.ResultText != "" {
		ui.Row(c).AlignItems(ui.Center).Gap(3).Shrink(0).Children(func() {
			ui.Icon(c, kubai.Check()).Size(12, 12).FontSize(12).TextColor(p.OkText).Shrink(0)
			ui.Text(c, pt.ResultText).FontSize(11.5).FontWeight(450).FontFeatures("tnum").TextColor(p.OkText).SingleLine()
		})
	} else if pt.ResultText != "" {
		ui.Text(c, pt.ResultText).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}
	if dur >= time.Second && !narrow {
		ui.Text(c, fmtTraceDur(dur, zh)).Font(p.CodeFont).FontFeatures("tnum").
			FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}
}

// v1LiveSlice displays up to three lines of live output below a running command.
func v1LiveSlice(c *ui.Context, p palette, key string, lines []string, reduceMotion bool) {
	if len(lines) == 0 {
		return
	}
	if len(lines) > 3 {
		lines = lines[len(lines)-3:]
	}
	body := ui.Box(c.Key(key)).FillWidth().Padding(1, 0, 4, 13.5).Clip().
		Transition(traceCollapseTransition(p, reduceMotion))
	body.Children(func() {
		ui.Column(c).FillWidth().Padding(2, 0, 2, 18.5).Gap(1).Children(func() {
			for i, line := range lines {
				fg := p.TextMuted
				if i == len(lines)-1 {
					fg = p.Text
				}
				el := ui.Text(c.Key(fmt.Sprintf("%s/l%d", key, i)), line).Font(p.CodeFont).FontSize(11.5).LineHeight(1.42).
					TextColor(fg).SingleLine().Ellipsis("…").FillWidth()
				if !reduceMotion {
					el.ContentTransition(traceTextMorph(false, false))
				}
			}
		})
	})
}

// v1ErrorCard renders a flat borderless red left-rail diagnostic block directly beneath
// a failed step with extracted key lines and ghost action links (no card box, no redundant error banner).
func (s *desktop) v1ErrorCard(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool, totalLines int) {
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	rawOut := strings.Trim(platform.RepairMojibake(e.Text), "\r\n")
	keyLines := pt.ErrorKeyLines
	if len(keyLines) == 0 && rawOut != "" {
		keyLines = fallbackTailLines(nil, nonEmptyTrimmedLines(rawOut), 3)
	}
	if len(keyLines) == 0 && totalLines == 0 {
		return
	}

	ui.Box(c.Key("v1-err-"+e.ID)).FillWidth().Padding(2, 0, 6, 13.5).
		Transition(traceCollapseTransition(p, reduceMotion)).Children(func() {
		ui.Column(c).FillWidth().Padding(2, 0, 3, 16.5).Gap(4).
			BorderWidth(0, 0, 0, 2).BorderColor(p.FailAccent.Alpha(0.75)).Children(func() {
			// Up to 3 extracted key error lines directly on the canvas
			if len(keyLines) > 0 {
				ui.Column(c).FillWidth().Gap(1).Padding(1, 0, 2, 0).Children(func() {
					for i, line := range keyLines {
						fg := p.TextMuted
						low := strings.ToLower(line)
						if strings.Contains(low, "fail") || strings.Contains(low, "error") || strings.Contains(low, "fatal") || strings.Contains(low, "denied") {
							fg = p.FailAccent
						} else if goFileLocRe.MatchString(line) {
							fg = p.Text
						}
						ui.Text(c.Key(fmt.Sprintf("v1-err-l-%s-%d", e.ID, i)), line).
							Font(p.CodeFont).FontSize(11.5).LineHeight(1.48).TextColor(fg).
							SingleLine().Ellipsis("…").FillWidth().Selectable()
					}
				})
			}

			// Borderless ghost action links
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
				outLbl := s.tr("Full output")
				if totalLines > 3 {
					if zh {
						outLbl = fmt.Sprintf("完整输出 · %d 行", totalLines)
					} else {
						outLbl = fmt.Sprintf("Full output · %d lines", totalLines)
					}
				}
				open := v.expanded[e.ID]
				outBtn := ui.ButtonBase(c.Key("v1-err-out-"+e.ID)).Label(outLbl).
					Height(22).Padding(0, 6).Gap(5).Radius(5).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if outBtn.Hovered() || open {
					outBtn.Background(p.SurfaceHover.Alpha(0.72))
				}
				outBtn.Children(func() {
					ui.Icon(c, kubai.ScrollText()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
					ui.Text(c, outLbl).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
				}).OnClick(func() {
					v.toggleTimelineDetails(e.ID)
				})

				copyPayload := strings.Join(keyLines, "\n")
				if copyPayload == "" {
					copyPayload = rawOut
				}
				if copyPayload != "" {
					action.CopyButton(c.Key("v1-err-copy-"+e.ID), copyPayload, action.CopyButtonProps{Size: ltheme.Small})
				}
			})
		})
	})
}

// v1FileChips shows file links and edit counts below multi-file edits or script steps.
func (s *desktop) v1FileChips(c *ui.Context, p palette, v *sessionView, e domain.Entry, files []fileEditStat, running bool) {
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
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	ui.Box(c.Key("v1-fchips-"+e.ID)).FillWidth().Padding(1, 0, 4, 13.5).
		Transition(traceCollapseTransition(p, reduceMotion)).Children(func() {
		ui.Row(c).FillWidth().Wrap().Padding(1, 0, 1, 18.5).Gap(10).
			AlignItems(ui.Center).Children(func() {
			for i, f := range visible {
				item := f
				chip := ui.ButtonBase(c.Key(fmt.Sprintf("v1-fc-%s-%d", e.ID, i))).Label(shortBasePath(item.Path)).
					Height(20).Padding(0, 4).Gap(5).Radius(4).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if chip.Hovered() {
					chip.Background(p.SurfaceHover.Alpha(0.70))
				}
				chip.Children(func() {
					fileIconView(c, item.Path, 12)
					ui.Text(c, shortBasePath(item.Path)).Font(p.CodeFont).FontSize(11.5).FontWeight(500).
						TextColor(p.TextMuted).SingleLine()
					if item.Added > 0 || item.Removed > 0 {
						animatedDiffStats(c, p, fmt.Sprintf("v1-fcd-%s-%d", e.ID, i), item.Added, item.Removed, running)
					}
				}).OnClick(func() {
					v.toggleTimelineDetails(e.ID)
				})
			}
			if extra > 0 {
				moreLbl := fmt.Sprintf("+%d", extra)
				if s.isZH() {
					moreLbl = fmt.Sprintf("还有 %d 个", extra)
				}
				ui.Text(c, moreLbl).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
			}
		})
	})
}

// ============================================================================
// FlipSlot (SPEC §5.12): In-place 24px odometer flip with dwell & burst folding
// ============================================================================

const (
	flipSlotDur   = 220 * time.Millisecond
	flipSlotDwell = 400 * time.Millisecond
	flipSlotBurst = 300 * time.Millisecond
)

type flipSlotState struct {
	initialized bool
	curKey      string
	prevKey     string
	curLabel    string
	prevLabel   string
	curIdx      int
	prevIdx     int
	shownAt     time.Time
	flipStart   time.Time
	skipped     int
	pendingIdx  int
	pendingKey  string
	pendingAt   time.Time
	hasPending  bool
}

// v1FlipSlot renders a fixed-height (24px) slot that flips smoothly in place
// whenever the active step changes, enforcing a 400ms minimum dwell and folding
// <300ms rapid bursts into a `+n` accent badge (SPEC §5.12).
func v1FlipSlot(c *ui.Context, p palette, key string, h float32, latestIdx int, latestKey string, reduceMotion bool, render func(idx int, burstCap int)) {
	slot := ui.Box(c.Key(key)).FillWidth().Height(h).Clip()
	st := ui.Local(slot, "flip-st", func() flipSlotState { return flipSlotState{} })
	now := c.Now()

	if !st.initialized {
		st.initialized = true
		st.curIdx = latestIdx
		st.curKey = latestKey
		st.shownAt = now
	} else if latestKey != st.curKey {
		elapsedDwell := now.Sub(st.shownAt)
		if elapsedDwell < flipSlotDwell {
			// Still within minimum dwell window: queue latest and fold <300ms bursts into +n.
			if st.hasPending && st.pendingKey != latestKey && now.Sub(st.pendingAt) < flipSlotBurst {
				st.skipped++
			}
			st.pendingIdx = latestIdx
			st.pendingKey = latestKey
			st.pendingAt = now
			st.hasPending = true
			c.After(flipSlotDwell - elapsedDwell)
		} else {
			st.prevIdx = st.curIdx
			st.prevKey = st.curKey
			st.curIdx = latestIdx
			st.curKey = latestKey
			st.shownAt = now
			st.flipStart = now
			st.hasPending = false
		}
	} else if st.hasPending && now.Sub(st.shownAt) >= flipSlotDwell {
		st.prevIdx = st.curIdx
		st.prevKey = st.curKey
		st.curIdx = st.pendingIdx
		st.curKey = st.pendingKey
		st.shownAt = now
		st.flipStart = now
		st.hasPending = false
	}

	dur := flipSlotDur
	if reduceMotion {
		dur = 150 * time.Millisecond
	}
	flipping := !st.flipStart.IsZero() && st.prevKey != "" && now.Sub(st.flipStart) < dur
	var progress float32 = 1
	if flipping {
		raw := clamp01(float32(now.Sub(st.flipStart)) / float32(dur))
		if reduceMotion {
			progress = raw
		} else {
			progress = v1EaseOutStrong(raw)
		}
		c.AnimationFrame()
	}

	curIdx := st.curIdx
	prevIdx := st.prevIdx
	burstCap := st.skipped

	slot.Children(func() {
		if !flipping {
			render(curIdx, burstCap)
			return
		}
		// Outgoing line slides up and foreshortens (rotateX 0 -> 72deg) while fading out.
		outWrap := ui.Box(c.Key(key + "/out")).Absolute().Top(0).Left(0).Right(0).Height(h).Opacity(1 - progress)
		if !reduceMotion {
			outWrap.Translate(0, -progress*h).Scale(1, max(0.35, 1-progress*0.65))
		}
		outWrap.Children(func() {
			render(prevIdx, 0)
		})

		// Incoming line rises from below and unfolds into place.
		inWrap := ui.Box(c.Key(key + "/in")).Absolute().Top(0).Left(0).Right(0).Height(h).Opacity(progress)
		if !reduceMotion {
			inWrap.Translate(0, (1-progress)*h).Scale(1, max(0.35, 0.35+progress*0.65))
		}
		inWrap.Children(func() {
			render(curIdx, burstCap)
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

func (s *desktop) v1ExploreGroup(c *ui.Context, p palette, v *sessionView, row *timelineRow) {
	summary := s.toolSummary(row)
	key := row.key + "/group"
	open := v.expanded[key]
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	now := c.Now()
	width, _ := c.Size()
	narrow := width < 520

	stats := summary.explore
	duration := stats.duration(now)
	live := stats.RunningN > 0
	if live {
		c.After(250 * time.Millisecond)
	}
	countDesc := summary.exploreLabel

	isRunActive := false
	if run, ok := s.run(row.runID); ok && (run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling) {
		isRunActive = true
	}

	wrap := ui.Column(c.Key(key + "/wrap")).FillWidth().Gap(0).
		Transition(traceRowEnterTransition(p, reduceMotion, isRunActive))

	icTr := traceIconCrossfadeTransition(p, reduceMotion)
	wrap.Children(func() {
		tr := ui.ButtonBase(c.Key(key+"/toggle")).Expanded(open).
			FillWidth().Height(26).Padding(0, 6, 0, 4).Gap(8).Radius(7).
			AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition).
			OnClick(func() { v.toggleTimelineDetails(key) })
		if tr.Hovered() {
			tr.Background(p.SurfaceHover.Alpha(0.70))
		}
		prog := tr.Animate("fold", boolToF32(open), 220*time.Millisecond)

		tr.Children(func() {
			ui.Box(c.Key(key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
				if live {
					ui.Box(c.Key(key+"/live-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
						v1LiveStepIcon(c, key+"/live-ic", kubai.Layers(), 13.5, p.RunAccent, reduceMotion)
					})
				} else {
					ui.Box(c.Key(key+"/ok-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
						ui.Icon(c, kubai.Layers()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
					})
				}
			})

			ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
				verb := s.tr("Explored")
				if zh {
					verb = "探索"
				}
				if live {
					verb = s.tr("Exploring")
					if zh {
						verb = "正在探索"
					}
				}
				vEl := liveText(c, key+"/verb", verb, live, reduceMotion).
					FontSize(12.5).FontWeight(450).TextColor(p.TextMuted).SingleLine().Shrink(0)
				if !reduceMotion {
					vEl.ContentTransition(traceTextMorph(false, false))
				}
				cntEl := ui.Text(c.Key(key+"/cnt"), countDesc).FontSize(12.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
				if !reduceMotion {
					cntEl.ContentTransition(traceTextMorph(false, false))
				}
				if stats.RunningN > 1 {
					parLbl := fmt.Sprintf("并行 %d", stats.RunningN)
					if !zh {
						parLbl = fmt.Sprintf("parallel %d", stats.RunningN)
					}
					ui.Box(c.Key(key+"/par")).Height(18).Padding(0, 5).Radius(4).Center().Shrink(0).
						Background(p.RunAccent.Alpha(0.14)).Transition(traceStopBtnTransition(p, reduceMotion)).Children(func() {
						ui.Text(c, parLbl).FontSize(10.5).FontWeight(600).TextColor(p.RunAccent).SingleLine()
					})
				}
			})

			// Right meta: benign note + duration + chevron
			ui.Row(c).AlignItems(ui.Center).Gap(7).Shrink(0).Children(func() {
				if stats.Benign > 0 && !narrow {
					bLbl := fmt.Sprintf("%d 次无匹配", stats.Benign)
					if !zh {
						bLbl = fmt.Sprintf("%d empty", stats.Benign)
					}
					ui.Text(c, bLbl).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
				}
				if duration >= time.Second && !narrow {
					dCol := p.TextSubtle
					if live {
						dCol = p.RunAccent
					}
					ui.Text(c, fmtTraceDur(duration, zh)).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(11).TextColor(dCol).SingleLine()
				}
				ui.Icon(c, kubai.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
			})
		})
	})
}

// ============================================================================
// V1 StepLine + LiveSlice + ErrorCard + FileChips + Expanded Inspector
// ============================================================================

func (s *desktop) v1StepRow(c *ui.Context, p palette, v *sessionView, row *timelineRow) {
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
	if pt.IsRunning {
		c.After(250 * time.Millisecond)
	}

	s.v1RenderStepTools(c, p, v, row.tools, e, pt, repeatCount, totalDur, row.parallelTotal, row.parallelIndex, false)
}

func (s *desktop) v1RenderStep(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup bool) {
	s.v1RenderStepTools(c, p, v, []domain.Entry{e}, e, pt, repeatCount, dur, parallelTotal, parallelIndex, inGroup)
}

func (s *desktop) v1RenderStepTools(c *ui.Context, p palette, v *sessionView, tools []domain.Entry, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup bool) {
	if files := pt.multiFileEdits(); len(tools) == 1 && len(files) > 0 {
		// Small disclosure animations render their children together before
		// handing off to the individual virtual rows.
		ui.Column(c).FillWidth().Gap(2).Children(func() {
			for _, file := range files {
				s.v1FileEditStep(c, p, v, e, pt, file, inGroup)
			}
		})
		return
	}
	s.v1RenderStepLine(c, p, v, tools, e, pt, repeatCount, dur, parallelTotal, parallelIndex, inGroup, false)
}

func (s *desktop) v1FileEditStep(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool, file fileEditStat, inGroup bool) {
	name := shortBasePath(file.Path)
	for _, other := range pt.EditFiles {
		if other.Path != file.Path && shortBasePath(other.Path) == name {
			name = normalizeEditFileKey(file.Path)
			break
		}
	}
	pt.FileKey, pt.Object = file.Path, name
	pt.Added, pt.Removed, pt.EditFiles = file.Added, file.Removed, nil
	s.v1RenderStepLine(c, p, v, []domain.Entry{e}, e, pt, 1, 0, 0, 0, inGroup, true)
}

func (s *desktop) v1RenderStepLine(c *ui.Context, p palette, v *sessionView, tools []domain.Entry, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup, fileOnly bool) {
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	width, _ := c.Size()
	narrow := width < 480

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
	var imageSrc ui.ImageSource
	if pt.Category == toolCatRead || pt.Category == toolCatImage || pt.Category == toolCatMCP {
		filePath := pt.FileKey
		if strings.Contains(filePath, "://") {
			parsed, _ := parseFileLinkDest(filePath)
			filePath = parsed.Path
		}
		if isPreviewableImagePath(filePath) {
			t, _ := s.current()
			imagePath, _, _ = resolveFilePathForThread(filePath, t.Worktree)
			imageSrc, _, _ = s.loadPreviewImageRender(imagePath)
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
	expanded := v.expanded[stepKey] || (!fileOnly && e.ID != stepKey && v.expanded[e.ID])
	summaryExpanded := expanded && !fileOnly
	outer := ui.Column(c.Key("v1-step-" + stepKey)).FillWidth()
	animDur := 190 * time.Millisecond
	if reduceMotion {
		animDur = 0
	}
	prog := outer.Animate("step-open", boolToF32(expanded), animDur)
	if v != nil && prog > 0.001 && prog < 0.999 {
		v.list.HoldPlace()
	}

	outer.Children(func() {
		tr := ui.ButtonBase(c.Key("v1-step-btn-"+stepKey)).Expanded(expanded).
			FillWidth().MinHeight(rowH).Padding(0, 6, 0, 2).Radius(6).
			Gap(7).AlignItems(ui.Center).Justify(ui.Start)
		if hasDetails {
			tr.Cursor(ui.CursorPointer).OnClick(func() {
				next := !expanded
				v.expanded[stepKey] = next
				if !fileOnly && e.ID != stepKey {
					delete(v.expanded, e.ID)
				}
				v.list.HoldPlace()
			})
			if tr.Hovered() {
				tr.Background(p.SurfaceHover.Alpha(0.55))
			}
		} else {
			tr.Disabled(true)
		}

		tr.Children(func() {
			v1StepGlyph(c, p, "g-"+stepKey, pt, reduceMotion)

			ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
				s.renderCodexStepSummary(c, p, "sm-"+stepKey, pt, repeatCount, summaryExpanded, prog, reduceMotion)
				if parallelTotal > 1 && parallelIndex == 0 && pt.IsRunning {
					parLbl := fmt.Sprintf("并行 %d", parallelTotal)
					if !zh {
						parLbl = fmt.Sprintf("parallel %d", parallelTotal)
					}
					ui.Text(c, "· "+parLbl).FontSize(11).FontWeight(460).TextColor(p.RunAccent).SingleLine().Shrink(0)
				}
			})

			ui.Row(c).AlignItems(ui.Center).Gap(7).Shrink(0).Children(func() {
				if imagePath != "" && imageSrc == nil {
					chipKey := "tool-img-preview-" + stepKey
					prevChip := ui.ButtonBase(c.Key(chipKey)).Label(s.tr("Preview image")).
						Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorZoomIn)
					if prevChip.Hovered() {
						prevChip.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					s.registerImageOrigin(chipKey, prevChip, 10)
					prevChip.Children(func() {
						ui.Icon(c, kubai.Eye()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.IconMuted).Shrink(0)
						ui.Text(c, s.tr("Preview image")).FontSize(10.5).FontWeight(460).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						s.openImageFileFrom(imagePath, "", chipKey, prevChip.Bounds(), 10, prevChip.FocusVisible())
					})
				}
				s.v1StepRightMeta(c, p, "rm-"+stepKey, pt, dur, narrow)
				if hasDetails && !(pt.Category == toolCatEdit && summaryExpanded) && (tr.Hovered() || expanded) {
					ui.Icon(c, kubai.ChevronRight()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			})
		})

		if fileOnly {
			tr.Tooltip(normalizeEditFileKey(pt.FileKey))
		} else if pt.RawCommand != "" && !expanded {
			tr.Tooltip(truncateInline(pt.RawCommand, 160))
		}

		// Image thumbnail (168×104 preview for viewed images & CUA screenshots).
		if imageSrc != nil {
			w, h := ui.ImageSize(imageSrc)
			const maxW, maxH = 168, 104
			if w <= 0 || h <= 0 {
				w, h = maxW, maxH
			}
			scale := min(1, maxW/w, maxH/h)
			thumbKey := "tool-img-preview-" + stepKey
			preview := ui.ButtonBase(c.Key(thumbKey)).
				Label(s.tr("Preview image")).AlignSelf(ui.Start).Margin(3, 0, 5, 25).
				Size(max(24, w*scale), max(24, h*scale)).MaxWidthPercent(92).
				Radius(7).Background(p.Surface).Border(1, p.BorderSubtle).Clip().
				Cursor(ui.CursorZoomIn)
			if preview.Hovered() || preview.FocusVisible() {
				preview.BorderColor(p.Border)
			}
			s.registerImageOrigin(thumbKey, preview, 7)
			hideOrigin := s.isImageOriginHidden(thumbKey, reduceMotion)
			preview.Children(func() {
				imgEl := ui.Image(c, imageSrc).Fill().Fit(ui.Contain).Label(shortBasePath(imagePath))
				if hideOrigin {
					imgEl.Opacity(0)
				}
			}).OnClick(func() {
				s.openImageFileFrom(imagePath, "", thumbKey, preview.Bounds(), 7, preview.FocusVisible())
			})
		}

		// Smooth height-clipped expanded detail panel (0 overhead when collapsed!)
		if hasDetails && (expanded || prog > 0.001) {
			clip := ui.Column(c.Key("v1-step-clip-" + stepKey)).FillWidth().Shrink(0)
			var inner ui.Element
			clip.Children(func() {
				inner = ui.Column(c.Key("v1-step-inner-" + stepKey)).FillWidth().Shrink(0)
				if prog < 0.999 {
					inner.Opacity(clamp01(prog*1.45)).Translate(0, -(1-prog)*5)
				}
				inner.Children(func() {
					s.v1ExpandedInspector(c, p, outer, tools, e, pt, totalLines, fileOnly)
				})
			})
			measuredH := ui.Local(outer, "step-h:"+stepKey, func() *float32 { h := float32(0); return &h })
			if bh := inner.Bounds().H; bh > 0 {
				**measuredH = bh
			}
			if prog < 0.999 {
				clip.ClipY().Height(prog * **measuredH)
			}
		}
	})
}

type inspectorViewState struct {
	filterErrOnly bool
	rawJSON       bool
	showAllFolded bool
}

// v1ExpandedInspector renders the upgraded SPEC §5.6 expanded view:
// - Output viewer with All / Errors-only filter, long-output head+tail folding bar, copy command & copy output
// - Search results grouped by file with hit counts
// - MCP structured key-value view with sensitive token/email redaction + Raw JSON toggle
// - Diff file chips header for multi-file edits
func (s *desktop) v1ExpandedInspector(c *ui.Context, p palette, owner ui.Element, tools []domain.Entry, e domain.Entry, pt parsedTool, totalLines int, fileOnly bool) {
	zh := s.isZH()
	st := ui.Local(owner, "insp-st:"+e.ID, func() inspectorViewState {
		return inspectorViewState{}
	})
	rawOutText := strings.Trim(e.Text, "\r\n")
	hasCmd := strings.TrimSpace(pt.RawCommand) != ""
	hasOut := strings.TrimSpace(rawOutText) != ""
	formattedEditDiff := false

	// For Edit tool steps, render the cached Codex-style rounded line-numbered diff card directly
	// BEFORE doing any uncached mojibake/LCS diff formatting (O(1) cache hit on every frame!).
	if pt.Category == toolCatEdit && !st.filterErrOnly {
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
			ui.Column(c.Key("edit-diff-wrap-"+e.ID)).FillWidth().Padding(4, 0, 6, 0).Children(func() {
				s.renderCodexInlineDiffCards(c, p, "edit-diff-"+e.ID, diffFiles)
			})
			return
		}
		if fileOnly {
			ui.Text(c, s.tr("No diff available for this file.")).FontSize(11.5).TextColor(p.TextSubtle).Margin(2, 0, 6, 25)
			return
		}
	}

	outText := rawOutText
	if hasOut {
		cache := ui.Local(owner, "mojibake:"+e.ID, func() repairedTextCache { return repairedTextCache{} })
		if cache.raw != rawOutText {
			cache.raw = rawOutText
			cache.fixed = platform.RepairMojibake(rawOutText)
		}
		outText = cache.fixed
	}
	if pt.Category == toolCatEdit && !st.filterErrOnly {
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

	ui.Box(c.Key("tool-rail-"+e.ID)).FillWidth().Padding(2, 0, 6, 10).Children(func() {
		ui.Column(c).FillWidth().Padding(2, 0, 4, 15).Gap(6).Children(func() {
			// Multi-file edit flat inline links (no card or bordered chips)
			if (pt.Category == toolCatEdit || pt.Category == toolCatScript) && len(pt.EditFiles) > 1 {
				ui.Row(c.Key("tool-edit-files-" + e.ID)).FillWidth().Wrap().Gap(10).AlignItems(ui.Center).Children(func() {
					for i, f := range pt.EditFiles {
						ui.Row(c.Key(fmt.Sprintf("edit-f-%s-%d", e.ID, i))).Height(20).Gap(5).
							AlignItems(ui.Center).Children(func() {
							fileIconView(c, f.Path, 12)
							ui.Text(c, shortBasePath(f.Path)).Font(p.CodeFont).FontSize(11).FontWeight(520).
								TextColor(p.TextMuted).SingleLine()
							if f.Added > 0 || f.Removed > 0 {
								animatedDiffStats(c, p, fmt.Sprintf("fdiff-%s-%d", e.ID, i), f.Added, f.Removed, pt.IsRunning)
							}
						})
					}
				})
			}

			// Command line
			if hasCmd {
				cmdText := strings.Trim(pt.RawCommand, "\r\n")
				cmdDisplay := "$ " + cmdText
				cmdBar := ui.Row(c.Key("tool-cmd-bar-" + e.ID)).FillWidth().AlignItems(ui.Start).Gap(6)
				cmdBar.Children(func() {
					ui.Scroll(c.Key("tool-cmd-"+e.ID)).MaxHeight(120).Grow(1).MinWidth(0).Padding(0, 6, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
						renderSyntaxCode(c, "cmd-hl-"+e.ID, cmdDisplay, "bash", p.CodeFont, 11.5, 1.55, true, 6, 8)
					})
					ui.Row(c).Padding(3, 2, 2, 4).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
						if pt.ExitCode != nil && *pt.ExitCode != 0 {
							ecCol := p.TextSubtle
							if pt.IsRealError {
								ecCol = p.FailAccent
							}
							ecLbl := fmt.Sprintf("exit %d", *pt.ExitCode)
							if zh {
								ecLbl = fmt.Sprintf("退出码 %d", *pt.ExitCode)
							}
							ui.Text(c, ecLbl).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(ecCol).SingleLine()
						}
						action.CopyButton(c.Key("copy-cmd-"+e.ID), cmdText, action.CopyButtonProps{Size: ltheme.Small})
					})
				})
				if hasOut {
					ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle.Alpha(0.75))
				}
			}

			// Flat text filter links (no boxed toolbar or bordered pills)
			showErrFilter := hasOut && (pt.IsRealError || pt.Category == toolCatTest || pt.Category == toolCatBuild)
			showMCPToggle := hasOut && pt.Category == toolCatMCP
			if showErrFilter || showMCPToggle {
				ui.Row(c.Key("insp-bar-" + e.ID)).FillWidth().Height(22).Gap(10).AlignItems(ui.Center).Children(func() {
					tabBtn := func(k, label string, active bool, onClick func()) {
						btn := ui.ButtonBase(c.Key(k)).Label(label).Height(20).Padding(0, 4).Radius(4).
							AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						fg := p.TextSubtle
						if active {
							fg = p.Text
						} else if btn.Hovered() {
							fg = p.TextMuted
						}
						btn.Children(func() {
							ui.Text(c, label).FontSize(11).FontWeight(500).TextColor(fg).SingleLine()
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
						tabBtn("f-all-"+e.ID, allLbl, !st.filterErrOnly, func() { st.filterErrOnly = false })
						tabBtn("f-err-"+e.ID, errLbl, st.filterErrOnly, func() { st.filterErrOnly = true })
					}
					if showMCPToggle {
						structLbl := "结构化"
						rawLbl := "原始 JSON"
						if !zh {
							structLbl = "Structured"
							rawLbl = "Raw JSON"
						}
						tabBtn("mcp-st-"+e.ID, structLbl, !st.rawJSON, func() { st.rawJSON = false })
						tabBtn("mcp-raw-"+e.ID, rawLbl, st.rawJSON, func() { st.rawJSON = true })
					}
					ui.Spacer(c)
					if e.OutputBytes > 64*1024 {
						kb := float64(e.OutputBytes) / 1024.0
						lbl := fmt.Sprintf("超过 64 KB (%.0f KB)", kb)
						if !zh {
							lbl = fmt.Sprintf(">64 KB (%.0f KB)", kb)
						}
						ui.Text(c, lbl).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					}
				})
			}

			// Structured MCP output
			if showMCPToggle && !st.rawJSON {
				if obj, _ := splitLeadingJSONObject(outText); len(obj) > 0 {
					keys := make([]string, 0, len(obj))
					for k := range obj {
						keys = append(keys, k)
					}
					sort.Strings(keys)
					ui.Column(c.Key("mcp-kv-" + e.ID)).FillWidth().Gap(4).Children(func() {
						limit := min(len(keys), 12)
						for _, k := range keys[:limit] {
							valBytes, _ := json.Marshal(obj[k])
							valStr := redactSensitiveText(truncateInline(strings.Trim(string(valBytes), `"`), 120))
							ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Start).Children(func() {
								ui.Text(c, k).Font(p.CodeFont).FontSize(11).FontWeight(580).TextColor(p.TextSubtle).Width(116).SingleLine().Ellipsis("…").Shrink(0)
								ui.Text(c, valStr).Font(p.CodeFont).FontSize(11.5).TextColor(p.Text).Grow(1).MinWidth(0).Selectable()
							})
						}
					})
					return
				}
			}

			// Long-output Head + Folded Middle + Tail view (borderless hairline divider)
			if hasOut && !formattedEditDiff && !st.filterErrOnly && e.OutputHead != "" && e.OutputTail != "" && e.OutputLines > 400 && !st.showAllFolded {
				omitted := max(1, e.OutputLines-400)
				foldLbl := fmt.Sprintf("中间 %d 行已折叠 · 只保留头 200 行和尾 200 行 (共 %.0f KB)", omitted, float64(max(e.OutputBytes, len(outText)))/1024.0)
				if !zh {
					foldLbl = fmt.Sprintf("%d middle lines folded · head 200 & tail 200 kept (%.0f KB)", omitted, float64(max(e.OutputBytes, len(outText)))/1024.0)
				}
				ui.Scroll(c.Key("tool-output-ht-"+e.ID)).MaxHeight(260).FillWidth().Padding(0, 6, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
					ui.Column(c).FillWidth().Gap(4).Children(func() {
						renderSyntaxCode(c, "hl-head-"+e.ID, platform.RepairMojibake(e.OutputHead), "", p.CodeFont, 11.5, 1.52, true, 6, 8)
						ui.Row(c).FillWidth().Height(22).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Box(c).Width(16).Height(1).Background(p.BorderSubtle).Shrink(0)
							ui.Text(c, foldLbl).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
							ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle)
						})
						renderSyntaxCode(c, "hl-tail-"+e.ID, platform.RepairMojibake(e.OutputTail), "", p.CodeFont, 11.5, 1.52, true, 6, 8)
					})
				})
				return
			}

			// Standard or filtered output
			if hasOut {
				displayOut := outText
				if st.filterErrOnly {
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
				outWrap := ui.Box(c.Key("tool-out-wrap-" + e.ID)).FillWidth()
				outWrap.Children(func() {
					ui.Scroll(c.Key("tool-output-"+e.ID)).MaxHeight(240).FillWidth().Padding(0, 10, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
						renderSyntaxCode(c, "hl-"+e.ID, displayOut, lang, p.CodeFont, 11.5, 1.52, true, 6, 8)
					})
					showOutCopy := outWrap.Hovered() || outWrap.FocusWithin()
					outCopyOp := outWrap.Animate("out-copy-op", boolToF32(showOutCopy), 130*time.Millisecond)
					copyWrap := ui.Box(c).Absolute().Top(2).Right(scrollbarGutter).Radius(5).
						Background(p.Canvas.Alpha(0.88)).Opacity(outCopyOp)
					if !showOutCopy {
						copyWrap.PassThrough()
					}
					copyWrap.Children(func() {
						action.CopyButton(c.Key("copy-out-"+e.ID), displayOut, action.CopyButtonProps{Size: ltheme.Small})
					})
				})
			}
		})
	})
}
