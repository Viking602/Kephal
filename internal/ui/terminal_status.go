package ui

import (
	"fmt"
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/terminal"
	"kephal/internal/ui/kubai"
)

// liveProgramStatuses returns all active OSC 7501 program status records across
// the session's panes (active pane first, then remaining panes by ID).
func (v *nativeTerminalView) liveProgramStatuses() []terminal.ProgramStatus {
	if v == nil {
		return nil
	}
	d := v.display.Load()
	if d == nil || len(d.panes) == 0 {
		return nil
	}
	var all []terminal.ProgramStatus
	ids := make([]int, 0, len(d.panes))
	for id := range d.panes {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	for _, id := range ids {
		if pane := d.panes[id]; pane != nil && len(pane.ProgramStatuses) > 0 {
			all = append(all, pane.ProgramStatuses...)
		}
	}
	return all
}

// liveProgramStatus returns the highest-priority active OSC 7501 status record
// across all panes in v, or nil when none are set.
func (v *nativeTerminalView) liveProgramStatus() *terminal.ProgramStatus {
	return terminal.SelectPrimaryProgramStatus(v.liveProgramStatuses())
}

type programStatusVisual struct {
	fg   ui.Color
	bg   ui.Color
	dot  ui.Color
	icon *ui.SVG
}

func resolveProgramStatusVisual(p palette, st terminal.ProgramStatus) programStatusVisual {
	switch st.State {
	case terminal.ProgramStateBlocked:
		icon := kubai.CirclePause()
		switch st.Kind {
		case terminal.ProgramBlockPermission:
			icon = kubai.ShieldAlert()
		case terminal.ProgramBlockQuestion:
			icon = kubai.CircleHelp()
		case terminal.ProgramBlockAuth:
			icon = kubai.KeyRound()
		}
		fg := p.WaitAccent
		if fg.A == 0 {
			fg = p.Warning
		}
		return programStatusVisual{fg: fg, bg: p.WarningSurface, dot: p.Warning, icon: icon}
	case terminal.ProgramStateError:
		fg := p.FailAccent
		if fg.A == 0 {
			fg = p.Danger
		}
		return programStatusVisual{fg: fg, bg: p.DangerSurface, dot: p.Danger, icon: kubai.CircleAlert()}
	case terminal.ProgramStateWorking:
		fg := p.RunAccent
		if fg.A == 0 || p.Mono {
			fg = p.Accent
		}
		return programStatusVisual{fg: fg, bg: p.AccentSurface, dot: fg, icon: kubai.Activity()}
	case terminal.ProgramStateDone:
		fg := p.OkText
		if fg.A == 0 {
			fg = p.Success
		}
		return programStatusVisual{fg: fg, bg: p.SuccessSurface, dot: p.Success, icon: kubai.CircleCheck()}
	default:
		return programStatusVisual{
			fg:   p.TextMuted,
			bg:   settingsGlassTrackBg(p),
			dot:  p.TextSubtle,
			icon: kubai.Terminal(),
		}
	}
}

func programStatusStateLabel(st terminal.ProgramStatus, zh bool) string {
	switch st.State {
	case terminal.ProgramStateBlocked:
		switch st.Kind {
		case terminal.ProgramBlockPermission:
			if zh {
				return "待审批"
			}
			return "Permission"
		case terminal.ProgramBlockQuestion:
			if zh {
				return "待回答"
			}
			return "Question"
		case terminal.ProgramBlockAuth:
			if zh {
				return "待认证"
			}
			return "Auth"
		default:
			if zh {
				return "等待输入"
			}
			return "Blocked"
		}
	case terminal.ProgramStateWorking:
		if zh {
			return "运行中"
		}
		return "Working"
	case terminal.ProgramStateDone:
		if zh {
			return "已完成"
		}
		return "Done"
	case terminal.ProgramStateError:
		if zh {
			return "异常"
		}
		return "Error"
	case terminal.ProgramStateIdle:
		if zh {
			return "空闲"
		}
		return "Idle"
	default:
		return string(st.State)
	}
}

func programStatusDetailText(st terminal.ProgramStatus) string {
	if s := strings.TrimSpace(st.Title); s != "" {
		return s
	}
	if s := strings.TrimSpace(st.Message); s != "" {
		return s
	}
	if s := strings.TrimSpace(st.App); s != "" {
		return s
	}
	return strings.TrimSpace(st.ID)
}

func programStatusHeadline(st terminal.ProgramStatus, zh bool) string {
	base := programStatusStateLabel(st, zh)
	if st.Progress != nil {
		base = fmt.Sprintf("%s %d%%", base, *st.Progress)
	}
	if detail := programStatusDetailText(st); detail != "" {
		return base + " · " + detail
	}
	return base
}

func programStatusTooltipText(primary terminal.ProgramStatus, all []terminal.ProgramStatus, zh bool) string {
	formatOne := func(st terminal.ProgramStatus) string {
		var head []string
		if st.App != "" {
			head = append(head, st.App)
		}
		if st.ID != "" {
			head = append(head, "["+st.ID+"]")
		}
		lbl := programStatusStateLabel(st, zh)
		if st.Progress != nil {
			lbl = fmt.Sprintf("%s %d%%", lbl, *st.Progress)
		}
		head = append(head, lbl)
		line := strings.Join(head, " · ")
		if st.Title != "" && st.Message != "" && st.Title != st.Message {
			return line + "\n" + st.Title + " — " + st.Message
		}
		if st.Title != "" {
			return line + " — " + st.Title
		}
		if st.Message != "" {
			return line + " — " + st.Message
		}
		return line
	}
	if len(all) <= 1 {
		return formatOne(primary)
	}
	lines := make([]string, 0, len(all))
	lines = append(lines, formatOne(primary))
	for _, st := range all {
		if st.ID == primary.ID && st.State == primary.State && st.UpdatedAt == primary.UpdatedAt {
			continue
		}
		lines = append(lines, formatOne(st))
	}
	return strings.Join(lines, "\n")
}

// renderProgramStatusPill paints a restrained, theme-adaptive OSC 7501 status
// capsule with optional determinate progress bar and full multi-record tooltip.
func (s *desktop) renderProgramStatusPill(c *ui.Context, p palette, key string, primary terminal.ProgramStatus, all []terminal.ProgramStatus, maxW float32) {
	zh := s.isZH()
	vis := resolveProgramStatusVisual(p, primary)
	stateLbl := programStatusStateLabel(primary, zh)
	detail := programStatusDetailText(primary)

	pill := ui.Row(c.Key(key)).Height(20).MinWidth(0).Padding(0, 6).Gap(4).
		Radius(6).AlignItems(ui.Center).Shrink(1).
		Background(vis.bg).Border(1, vis.fg.Alpha(0.24))
	if maxW > 0 {
		pill.MaxWidth(maxW)
	}
	pill.Children(func() {
		ui.Icon(c, vis.icon).FontSize(11).TextColor(vis.fg).Shrink(0)
		ui.Text(c, stateLbl).FontSize(10.5).FontWeight(600).TextColor(vis.fg).SingleLine().Shrink(0)
		if primary.Progress != nil {
			pct := *primary.Progress
			ui.Text(c, fmt.Sprintf("%d%%", pct)).FontSize(10.5).FontWeight(600).FontFeatures("tnum").TextColor(vis.fg).SingleLine().Shrink(0)
			ui.Box(c.Key("prog-track")).Size(24, 4).Radius(2).Shrink(0).
				Background(vis.fg.Alpha(0.18)).Clip().Children(func() {
				fillW := float32(24*pct) / 100
				if pct > 0 && fillW < 2 {
					fillW = 2
				}
				ui.Box(c).Size(fillW, 4).Radius(2).Background(vis.fg)
			})
		}
		if detail != "" {
			ui.Text(c, "·").FontSize(10.5).TextColor(vis.fg.Alpha(0.55)).SingleLine().Shrink(0)
			ui.Text(c, detail).FontSize(10.5).FontWeight(500).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
		}
		if len(all) > 1 {
			ui.Text(c, fmt.Sprintf("+%d", len(all)-1)).FontSize(10).FontWeight(600).FontFeatures("tnum").
				TextColor(vis.fg.Alpha(0.85)).SingleLine().Shrink(0)
		}
	})
	tip := programStatusTooltipText(primary, all, zh)
	if tip != "" {
		overlay.Tooltip(c, pill, tip, overlay.TooltipProps{})
	}
}
