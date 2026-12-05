package ui

import (
	"fmt"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/choice"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/terminal"
	"kephal/internal/ui/kubai"
)

const (
	cursorFollowProgram = iota
	cursorBlock
	cursorBar
	cursorUnderline
)

// Set distinguishes a user-selected 0% from an inherited theme or cursor default.
type terminalPercent struct {
	Set   bool
	Value int
}

func (p terminalPercent) value(fallback int) int {
	if !p.Set {
		return fallback
	}
	return min(max(p.Value, 0), 100)
}

type terminalAppearancePrefs struct {
	FontFamily             string          `json:",omitempty"`
	FontSize               int             `json:",omitempty"`
	Foreground             ui.Color        `json:",omitzero"`
	Background             ui.Color        `json:",omitzero"`
	BackgroundTransparency terminalPercent `json:",omitzero"`
	ANSI                   [16]ui.Color    `json:",omitzero"`
	CursorShape            int             `json:",omitempty"`
	CursorColor            ui.Color        `json:",omitzero"`
	CursorOpacity          terminalPercent `json:",omitzero"`
}

type terminalStyle struct {
	font                             ui.Font
	foreground, background, backdrop ui.Color
	ansi                             [16]ui.Color
	cursor                           ui.Color
	cursorShape                      int
	cursorOpacity                    terminalPercent
}

func terminalColorOr(override, fallback ui.Color) ui.Color {
	if override.A == 0 {
		return fallback
	}
	return ui.RGB(override.R, override.G, override.B)
}

func (a *terminalAppearancePrefs) resolve(p palette) terminalStyle {
	family := p.CodeFont
	if a.FontFamily != "" {
		family = resolveCodeFontStack(a.FontFamily)
	} else if family == "" {
		family = defaultCodeFont
	}
	size := a.FontSize
	if size == 0 {
		size = 13
	}
	bg := terminalColorOr(a.Background, p.TerminalBg)
	s := terminalStyle{
		font:       ui.Font{Family: family, Size: float32(min(max(size, 9), 32))},
		foreground: terminalColorOr(a.Foreground, p.TerminalFg),
		background: ui.RGB(bg.R, bg.G, bg.B), backdrop: bg,
		cursor:      terminalColorOr(a.CursorColor, p.TerminalCursor),
		cursorShape: a.CursorShape, cursorOpacity: a.CursorOpacity,
	}
	s.backdrop.A = p.TerminalBg.A
	if a.BackgroundTransparency.Set {
		s.backdrop = s.background.Alpha(float32(100-a.BackgroundTransparency.value(0)) / 100)
	}
	for i, rgb := range ansiColors {
		s.ansi[i] = terminalColorOr(a.ANSI[i], ui.RGB(uint8(rgb>>16), uint8(rgb>>8), uint8(rgb)))
	}
	return s
}

// OSC 10/11 report solid RGB defaults, even when the terminal is composited over wallpaper.
func (s terminalStyle) defaultColors() terminal.DefaultColors {
	fg, bg := s.foreground, s.background
	return terminal.DefaultColors{
		Foreground: terminal.RGBColor(int(fg.R), int(fg.G), int(fg.B)),
		Background: terminal.RGBColor(int(bg.R), int(bg.G), int(bg.B)),
	}
}

func (s *terminalStyle) shape(programShape int) int {
	if s.cursorShape >= cursorBlock && s.cursorShape <= cursorUnderline {
		return s.cursorShape
	}
	switch programShape {
	case 3, 4:
		return cursorUnderline
	case 5, 6:
		return cursorBar
	default:
		return cursorBlock
	}
}

func (s *terminalStyle) opacity(shape int) int {
	if shape == cursorBlock {
		return s.cursorOpacity.value(40)
	}
	return s.cursorOpacity.value(100)
}

func (s *terminalStyle) cursorMark(cell ui.Rect, programShape int) (ui.Rect, ui.Color) {
	shape := s.shape(programShape)
	switch shape {
	case cursorBar:
		cell.W = min(2, cell.W)
	case cursorUnderline:
		height := min(2, cell.H)
		cell.Y, cell.H = cell.Y+cell.H-height, height
	}
	return cell, s.cursor.Alpha(float32(s.opacity(shape)) / 100)
}

// MyGo input can arrive between builds. Keep each widget's edit buffer alive
// and resync it when a theme change or Reset updates the displayed value.
type terminalSettingDraft[T comparable] struct {
	value, applied T
}

func terminalDraft[T comparable](e ui.Element, current T) *terminalSettingDraft[T] {
	d := ui.Local(e, "draft", func() terminalSettingDraft[T] { return terminalSettingDraft[T]{current, current} })
	if d.applied != current {
		d.value, d.applied = current, current
	}
	return d
}

func terminalSlider(c *ui.Context, p palette, label string, value, lo, hi int, unit string, set func(int)) {
	row := ui.Row(c).AlignItems(ui.Center).Gap(8)
	d := terminalDraft(row, float64(value))
	row.Children(func() {
		choice.Slider(c, &d.value, choice.SliderProps{Min: float64(lo), Max: float64(hi), Step: 1}).Width(112).Label(label)
		if d.applied != d.value {
			set(int(d.value))
			d.applied = d.value
		}
		ui.Text(c, fmt.Sprintf("%d%s", int(d.value), unit)).Width(42).TextAlign(ui.End).
			FontSize(12).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
	})
}

func terminalColorPicker(c *ui.Context, p palette, label string, pref *ui.Color, current ui.Color, swatch bool) {
	row := ui.Row(c)
	current = ui.RGB(current.R, current.G, current.B)
	d := terminalDraft(row, current)
	trigger := choice.ColorTriggerField
	if swatch {
		trigger = choice.ColorTriggerSwatch
	}
	row.Children(func() {
		button := choice.ColorPicker(c, &d.value, choice.ColorPickerProps{Trigger: trigger, Size: ltheme.Small}).Label(label)
		if !swatch {
			styleGlassField(button.Height(28), p, false)
		}
		if d.applied != d.value {
			*pref = ui.RGB(d.value.R, d.value.G, d.value.B)
			d.applied = d.value
		}
	})
}

func (s *desktop) settingsTerminalAppearance(c *ui.Context, p palette) {
	a := &s.prefs.TerminalAppearance
	title := s.trPair("Built-in terminal appearance", "内置终端外观")
	s.settingsFlatGroup(c, p, title, func() {
		style := a.resolve(p)
		font := s.trPair("Terminal font", "终端字体")
		s.settingsFlatRow(c, p, font, "", true, func() {
			s.settingsFontPickerControl(c, p, terminalFontPicker)
		})
		size := s.trPair("Font size", "字号")
		s.settingsFlatRow(c, p, size, "", true, func() {
			terminalSlider(c.Key("font-size"), p, size, int(style.font.Size), 9, 32, " px", func(v int) { a.FontSize = v })
		})
		for _, field := range []struct {
			key, label string
			pref       *ui.Color
			color      ui.Color
		}{
			{"foreground", s.trPair("Text color", "文字颜色"), &a.Foreground, style.foreground},
			{"background", s.trPair("Background color", "背景颜色"), &a.Background, style.background},
		} {
			s.settingsFlatRow(c, p, field.label, "", true, func() {
				terminalColorPicker(c.Key(field.key), p, field.label, field.pref, field.color, false)
			})
		}
		transparency := s.trPair("Background transparency", "背景透明度")
		s.settingsFlatRow(c, p, transparency, "", true, func() {
			current := a.BackgroundTransparency.value(100 - (int(p.TerminalBg.A)*100+127)/255)
			terminalSlider(c.Key("transparency"), p, transparency, current, 0, 100, "%", func(v int) {
				a.BackgroundTransparency = terminalPercent{Set: true, Value: v}
			})
		})
		s.settingsFlatRow(c, p, s.trPair("ANSI colors", "ANSI 配色"), "", true, func() {
			en := [...]string{"Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"}
			zh := [...]string{"黑", "红", "绿", "黄", "蓝", "品红", "青", "白"}
			ui.Column(c).Gap(4).Children(func() {
				for row := range 2 {
					ui.Row(c).Gap(3).Children(func() {
						for col := range 8 {
							i := row*8 + col
							name := s.trPair(en[col], zh[col])
							if row == 1 {
								name = s.trPair("Bright "+en[col], "亮"+zh[col])
							}
							terminalColorPicker(c.Key(i), p, "ANSI "+name, &a.ANSI[i], style.ansi[i], true)
						}
					})
				}
			})
		})
		s.settingsFlatRow(c, p, s.trPair("Cursor shape", "光标形状"), "", true, func() {
			glassSegmented(c, p, "cursor-shape", &a.CursorShape, []string{
				s.trPair("Auto", "随程序"), s.trPair("Block", "方块"), s.trPair("Bar", "竖线"), s.trPair("Underline", "下划线"),
			}).Label(s.trPair("Cursor shape", "光标形状"))
		})
		cursorColor := s.trPair("Cursor color", "光标颜色")
		s.settingsFlatRow(c, p, cursorColor, "", true, func() {
			terminalColorPicker(c.Key("cursor-color"), p, cursorColor, &a.CursorColor, style.cursor, false)
		})
		opacity := s.trPair("Cursor opacity", "光标不透明度")
		s.settingsFlatRow(c, p, opacity, "", true, func() {
			terminalSlider(c.Key("cursor-opacity"), p, opacity, style.opacity(style.shape(0)), 0, 100, "%", func(v int) {
				a.CursorOpacity = terminalPercent{Set: true, Value: v}
			})
		})
		style = a.resolve(p)
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Padding(12, 16).Children(func() {
			ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Padding(9, 12).Radius(radiusControl).Clip().
				Background(style.backdrop).Label(s.trPair("Terminal preview", "终端预览")).Children(func() {
				ui.Text(c, "❯ ").Font(style.font.Family).FontSize(style.font.Size).TextColor(style.ansi[2]).SingleLine()
				ui.Text(c, "git status").Font(style.font.Family).FontSize(style.font.Size).TextColor(style.foreground).SingleLine()
				w, h := ui.ShapeText("0", style.font, 0).Size()
				ui.Box(c).Size(w, h+1).Draw(func(paint *ui.Painter, cell ui.Rect) {
					r, color := style.cursorMark(cell, 0)
					paint.Fill(r, color, 0)
				})
			})
			if *a != (terminalAppearancePrefs{}) {
				settingsGlassButton(c, p, "terminal-appearance-reset", s.trPair("Reset appearance", "恢复默认外观"), kubai.RotateCcw(), false, false, false, func() {
					*a = terminalAppearancePrefs{}
				})
			}
		})
	})
}
