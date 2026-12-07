package ui

import (
	"fmt"

	mygostyle "github.com/egoist/mygo/style"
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
	FontFamily             string              `json:",omitempty"`
	FontSize               int                 `json:",omitempty"`
	Foreground             mygostyle.Color     `json:",omitzero"`
	Background             mygostyle.Color     `json:",omitzero"`
	BackgroundTransparency terminalPercent     `json:",omitzero"`
	ANSI                   [16]mygostyle.Color `json:",omitzero"`
	CursorShape            int                 `json:",omitempty"`
	CursorColor            mygostyle.Color     `json:",omitzero"`
	CursorOpacity          terminalPercent     `json:",omitzero"`
}

type terminalStyle struct {
	font                             ui.Font
	foreground, background, backdrop mygostyle.Color
	ansi                             [16]mygostyle.Color
	cursor                           mygostyle.Color
	cursorShape                      int
	cursorOpacity                    terminalPercent
}

func terminalColorOr(override, fallback mygostyle.Color) mygostyle.Color {
	if override.A == 0 {
		return fallback
	}
	return mygostyle.RGB(override.R, override.G, override.B)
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
		background: mygostyle.RGB(bg.R, bg.G, bg.B),
		backdrop:   mygostyle.RGBA(bg.R, bg.G, bg.B, float32(p.TerminalBg.A)/255),
		cursor:     terminalColorOr(a.CursorColor, p.TerminalCursor),
		cursorShape: a.CursorShape, cursorOpacity: a.CursorOpacity,
	}
	if a.BackgroundTransparency.Set {
		s.backdrop = s.background.Alpha(float32(100-a.BackgroundTransparency.value(0)) / 100)
	}
	for i, rgb := range ansiColors {
		s.ansi[i] = terminalColorOr(a.ANSI[i], mygostyle.RGB(uint8(rgb>>16), uint8(rgb>>8), uint8(rgb)))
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

func (s *terminalStyle) cursorMark(cell ui.Rect, programShape int) (ui.Rect, mygostyle.Color) {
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

func terminalSlider(pal func() palette, key string, label func() string, value func() int, lo, hi int, unit string, set func(int)) {
	sig := ui.NewSignal(float64(ui.Untrack(value)))
	syncing := false
	first := true
	ui.Watch(value, func(cur, _ int) {
		if int(sig.Peek()) != cur {
			syncing = true
			sig.Set(float64(cur))
			syncing = false
		}
	})
	ui.Watch(sig.Get, func(v, prev float64) {
		if first {
			first = false
			return
		}
		if syncing {
			return
		}
		iv := int(v)
		if iv != int(prev) {
			set(iv)
		}
	})
	ui.Row().Key(key).Style(mygostyle.Align(mygostyle.Center), mygostyle.Gap(8)).Children(func() {
		choice.Slider(sig, choice.SliderProps{Min: float64(lo), Max: float64(hi), Step: 1}).
			Style(mygostyle.Width(112)).Label(label)
		ui.Text(func() string { return fmt.Sprintf("%d%s", int(sig.Get()), unit) }).Style(
			mygostyle.Width(42),
			mygostyle.TextAlign(mygostyle.End),
			mygostyle.FontSize(12),
			mygostyle.FontFeatures("tnum"),
			mygostyle.TextColor(func() mygostyle.Color { return pal().TextMuted }),
			mygostyle.SingleLine(true),
		)
	})
}

func terminalSolidRGB(c mygostyle.Color) mygostyle.Color {
	return mygostyle.RGB(c.R, c.G, c.B)
}

func terminalColorPicker(pal func() palette, key string, label func() string, current func() mygostyle.Color, swatch bool, set func(mygostyle.Color)) {
	sig := ui.NewSignal(terminalSolidRGB(ui.Untrack(current)))
	syncing := false
	first := true
	ui.Watch(func() mygostyle.Color { return terminalSolidRGB(current()) }, func(cur, _ mygostyle.Color) {
		if terminalSolidRGB(sig.Peek()) != cur {
			syncing = true
			sig.Set(cur)
			syncing = false
		}
	})
	ui.Watch(sig.Get, func(v, prev mygostyle.Color) {
		if first {
			first = false
			return
		}
		if syncing {
			return
		}
		sv := terminalSolidRGB(v)
		if sv != terminalSolidRGB(prev) {
			set(sv)
		}
	})
	trigger := choice.ColorTriggerField
	if swatch {
		trigger = choice.ColorTriggerSwatch
	}
	ui.Row().Key(key).Children(func() {
		button := choice.ColorPicker(sig, choice.ColorPickerProps{Trigger: trigger, Size: ltheme.Small}).Label(label)
		if !swatch {
			styleGlassField(button.Style(mygostyle.Height(28)), pal, nil)
		}
	})
}

func (s *desktop) settingsTerminalAppearance(p palette) {
	a := &s.prefs.TerminalAppearance
	rx := s.rxInit()
	pal := func() palette {
		if rx.viewBound {
			return s.pal()
		}
		return p
	}
	resolved := func() terminalStyle {
		_ = rx.prefsRev.Get()
		return a.resolve(pal())
	}
	commit := func() {
		s.bumpPrefs()
		s.persistLayout()
	}

	title := s.trPair("Built-in terminal appearance", "内置终端外观")
	s.settingsFlatGroup(p, title, func() {
		font := s.trPair("Terminal font", "终端字体")
		s.settingsFlatRow(p, font, "", true, func() {
			s.settingsFontPickerControl(p, terminalFontPicker)
		})
		size := s.trPair("Font size", "字号")
		s.settingsFlatRow(p, size, "", true, func() {
			terminalSlider(pal, "term-font-size", s.trPairSig("Font size", "字号"),
				func() int { return int(resolved().font.Size) }, 9, 32, " px", func(v int) {
					a.FontSize = v
					commit()
				})
		})
		for _, fld := range []struct {
			key  string
			en   string
			zh   string
			pref *mygostyle.Color
			pick func(terminalStyle) mygostyle.Color
		}{
			{"foreground", "Text color", "文字颜色", &a.Foreground, func(st terminalStyle) mygostyle.Color { return st.foreground }},
			{"background", "Background color", "背景颜色", &a.Background, func(st terminalStyle) mygostyle.Color { return st.background }},
		} {
			f := fld
			s.settingsFlatRow(p, s.trPair(f.en, f.zh), "", true, func() {
				terminalColorPicker(pal, "term-color-"+f.key, s.trPairSig(f.en, f.zh),
					func() mygostyle.Color { return f.pick(resolved()) }, false, func(c mygostyle.Color) {
						*f.pref = c
						commit()
					})
			})
		}
		transparency := s.trPair("Background transparency", "背景透明度")
		s.settingsFlatRow(p, transparency, "", true, func() {
			terminalSlider(pal, "term-bg-transparency", s.trPairSig("Background transparency", "背景透明度"),
				func() int {
					_ = rx.prefsRev.Get()
					curP := pal()
					return a.BackgroundTransparency.value(100 - (int(curP.TerminalBg.A)*100+127)/255)
				}, 0, 100, "%", func(v int) {
					a.BackgroundTransparency = terminalPercent{Set: true, Value: v}
					commit()
				})
		})
		s.settingsFlatRow(p, s.trPair("ANSI colors", "ANSI 配色"), "", true, func() {
			en := [...]string{"Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"}
			zh := [...]string{"黑", "红", "绿", "黄", "蓝", "品红", "青", "白"}
			ui.Column().Style(mygostyle.Gap(4)).Children(func() {
				for row := range 2 {
					ui.Row().Style(mygostyle.Gap(3)).Children(func() {
						for col := range 8 {
							i := row*8 + col
							enName, zhName := "ANSI "+en[col], "ANSI "+zh[col]
							if row == 1 {
								enName, zhName = "ANSI Bright "+en[col], "ANSI 亮"+zh[col]
							}
							idx := i
							terminalColorPicker(pal, fmt.Sprintf("term-ansi-%d", idx), s.trPairSig(enName, zhName),
								func() mygostyle.Color { return resolved().ansi[idx] }, true, func(c mygostyle.Color) {
									a.ANSI[idx] = c
									commit()
								})
						}
					})
				}
			})
		})
		s.settingsFlatRow(p, s.trPair("Cursor shape", "光标形状"), "", true, func() {
			shapeSig := ui.NewSignal(a.CursorShape)
			syncing := false
			first := true
			ui.Watch(func() int {
				_ = rx.prefsRev.Get()
				return a.CursorShape
			}, func(v, _ int) {
				if shapeSig.Peek() != v {
					syncing = true
					shapeSig.Set(v)
					syncing = false
				}
			})
			ui.Watch(shapeSig.Get, func(v, prev int) {
				if first {
					first = false
					return
				}
				if syncing {
					return
				}
				if v != prev && a.CursorShape != v {
					a.CursorShape = v
					commit()
				}
			})
			glassSegmented(pal, "cursor-shape", shapeSig, []string{
				s.trPair("Auto", "随程序"), s.trPair("Block", "方块"), s.trPair("Bar", "竖线"), s.trPair("Underline", "下划线"),
			}).Label(s.trPairSig("Cursor shape", "光标形状"))
		})
		cursorColor := s.trPair("Cursor color", "光标颜色")
		s.settingsFlatRow(p, cursorColor, "", true, func() {
			terminalColorPicker(pal, "term-cursor-color", s.trPairSig("Cursor color", "光标颜色"),
				func() mygostyle.Color { return resolved().cursor }, false, func(c mygostyle.Color) {
					a.CursorColor = c
					commit()
				})
		})
		opacity := s.trPair("Cursor opacity", "光标不透明度")
		s.settingsFlatRow(p, opacity, "", true, func() {
			terminalSlider(pal, "term-cursor-opacity", s.trPairSig("Cursor opacity", "光标不透明度"),
				func() int {
					st := resolved()
					return st.opacity(st.shape(0))
				}, 0, 100, "%", func(v int) {
					a.CursorOpacity = terminalPercent{Set: true, Value: v}
					commit()
				})
		})
		ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Align(mygostyle.Center), mygostyle.Gap(10), mygostyle.Padding(12, 16)).Children(func() {
			ui.Row().Style(
				mygostyle.Grow(1),
				mygostyle.MinWidth(0),
				mygostyle.Align(mygostyle.Center),
				mygostyle.Padding(9, 12),
				mygostyle.Radius(radiusControl),
				mygostyle.Overflow(mygostyle.Clip),
				mygostyle.Background(func() mygostyle.Color { return resolved().backdrop }),
			).Label(s.trPairSig("Terminal preview", "终端预览")).Children(func() {
				ui.Text("❯ ").Style(
					mygostyle.SingleLine(true),
					mygostyle.Dynamic(func() mygostyle.Attr {
						st := resolved()
						return mygostyle.Of(mygostyle.Font(st.font.Family), mygostyle.FontSize(st.font.Size), mygostyle.TextColor(st.ansi[2]))
					}),
				)
				ui.Text("git status").Style(
					mygostyle.SingleLine(true),
					mygostyle.Dynamic(func() mygostyle.Attr {
						st := resolved()
						return mygostyle.Of(mygostyle.Font(st.font.Family), mygostyle.FontSize(st.font.Size), mygostyle.TextColor(st.foreground))
					}),
				)
				cursorBox := ui.Box().Style(mygostyle.Dynamic(func() mygostyle.Attr {
					st := resolved()
					sample := ui.ShapeText("0", mygostyle.Of(mygostyle.Font(st.font.Family), mygostyle.FontSize(st.font.Size)), 0)
					return mygostyle.Of(mygostyle.Width(sample.Width), mygostyle.Height(sample.Height+1))
				})).Draw(func(paint *ui.Painter, cell ui.Rect) {
					st := ui.Untrack(resolved)
					r, color := st.cursorMark(cell, 0)
					paint.Fill(r, color, 0)
				})
				ui.Effect(func() {
					_ = resolved()
					cursorBox.Repaint()
				})
			})
			ui.Show(func() bool {
				_ = rx.prefsRev.Get()
				return *a != (terminalAppearancePrefs{})
			}, func() {
				nebulaSecondaryButton(pal, "terminal-appearance-reset", s.trPairSig("Reset appearance", "恢复默认外观"), kubai.RotateCcw(), 28, false, func() {
					*a = terminalAppearancePrefs{}
					commit()
				})
			})
		})
	})
}
