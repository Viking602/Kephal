package choice

import (
	"math"
	"strconv"
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/internal/l10n"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

const (
	panelWidth = 240
	thumbSize  = 14
)

var (
	rainbowGradient = ui.LinearGradient{
		Angle: 90,
		Stops: []ui.GradientStop{
			{Color: s.RGB(255, 0, 0), At: 0},
			{Color: s.RGB(255, 255, 0), At: 1.0 / 6},
			{Color: s.RGB(0, 255, 0), At: 2.0 / 6},
			{Color: s.RGB(0, 255, 255), At: 3.0 / 6},
			{Color: s.RGB(0, 0, 255), At: 4.0 / 6},
			{Color: s.RGB(255, 0, 255), At: 5.0 / 6},
			{Color: s.RGB(255, 0, 0), At: 1},
		},
	}
	satWhiteGradient = ui.LinearGradient{
		Angle: 90,
		Stops: []ui.GradientStop{
			{Color: s.RGB(255, 255, 255), At: 0},
			{Color: s.RGBA(255, 255, 255, 0), At: 1},
		},
	}
	satBlackGradient = ui.LinearGradient{
		Angle: 180,
		Stops: []ui.GradientStop{
			{Color: s.RGBA(0, 0, 0, 0), At: 0},
			{Color: s.RGB(0, 0, 0), At: 1},
		},
	}
)

func colorPanel(tk *theme.Tokens, value *ui.Signal[s.Color], p ColorPickerProps) {
	original := value.Peek()
	initHSV := toHSV(original)
	hsv := ui.NewSignal(initHSV)
	hue := ui.NewSignal(float64(initHSV.h))
	alpha := ui.NewSignal(float64(initHSV.a))
	last := original

	setHSV := func(h hsva) {
		hsv.Set(h)
		hue.Set(float64(h.h))
		alpha.Set(float64(h.a))
		col := h.color()
		last = col
		value.Set(col)
	}
	setColor := func(col s.Color) {
		next := toHSV(col)
		if next.s == 0 || next.v == 0 {
			next.h = hsv.Peek().h
		}
		hsv.Set(next)
		hue.Set(float64(next.h))
		alpha.Set(float64(next.a))
		last = col
		value.Set(col)
	}

	ui.Watch(value.Get, func(col, _ s.Color) {
		if col == last {
			return
		}
		last = col
		next := toHSV(col)
		if next.s == 0 || next.v == 0 {
			next.h = hsv.Peek().h
		}
		hsv.Set(next)
		hue.Set(float64(next.h))
		alpha.Set(float64(next.a))
	})
	ui.Watch(hue.Get, func(v, _ float64) {
		h := hsv.Peek()
		if float32(v) == h.h {
			return
		}
		h.h = float32(v)
		setHSV(h)
	})
	ui.Watch(alpha.Get, func(v, _ float64) {
		h := hsv.Peek()
		if float32(v) == h.a {
			return
		}
		h.a = float32(v)
		setHSV(h)
	})

	ui.Column().Style(s.Width(panelWidth), s.Gap(12)).Children(func() {
		saturationArea(tk, hsv, setHSV)
		ui.Row().Style(s.Gap(10), s.Align(s.Center)).Children(func() {
			ui.Column().Style(s.Grow(1), s.MinWidth(0), s.Gap(10)).Children(func() {
				pickerSlider(tk, l10n.Text("colorHue"), hue, 0, 360, func() s.Color {
					return hsva{hsv.Get().h, 1, 1, 1}.color()
				}, func(track ui.Element) {
					track.Style(ui.GradientFill(rainbowGradient))
				})
				if p.Alpha {
					pickerSlider(tk, l10n.Text("colorAlpha"), alpha, 0, 1, value.Get, func(track ui.Element) {
						track.Children(func() {
							checkerboard(tk, 4)
							bar := ui.Box().Style(s.Position(s.Absolute), s.Width(s.Fill), s.Height(s.Fill)).IgnoreInput(true)
							bar.Draw(func(pt *ui.Painter, r ui.Rect) {
								h := hsv.Peek()
								h.a = 1
								col := h.color()
								pt.FillGradient(r, ui.LinearGradient{From: col.Alpha(0), To: col, Angle: 90}, 0)
							})
							ui.Effect(func() {
								hsv.Get()
								bar.Repaint()
							})
						})
					})
				}
			})
			compare(tk, value, original, setColor, p.Alpha)
		})
		colorInputs(value, hsv, setHSV, setColor, p.Alpha)
		if len(p.Presets) > 0 {
			presets(tk, value, setColor, p.Presets)
		}
	})
}

func saturationArea(tk *theme.Tokens, hsv *ui.Signal[hsva], setHSV func(hsva)) {
	area := ui.ButtonBase().Label(l10n.Text("colorSaturation")).Role(ui.RoleSlider).Style(
		s.Width(panelWidth),
		s.Height(150),
		s.Radius(10),
		s.Cursor(s.CursorCrosshair),
		s.Background(func() s.Color {
			return hsva{hsv.Get().h, 1, 1, 1}.color()
		}),
		s.Shadow(s.BoxShadow{Spread: 1, Color: tk.FillSecondary, Inset: true}),
	).FocusRing(false)

	area.OnPointer(func(ev ui.PointerEvent) {
		if ev.Kind != ui.PointerPress && ev.Kind != ui.PointerMove || ev.Button != 0 {
			return
		}
		h := hsv.Peek()
		h.s, h.v = clamp01(ev.X/panelWidth), 1-clamp01(ev.Y/150)
		setHSV(h)
	})
	area.OnKey(func(ev ui.KeyEvent) bool {
		if ev.Mods != 0 {
			return false
		}
		h := hsv.Peek()
		switch ev.Key {
		case ui.KeyLeft:
			h.s = clamp01(h.s - 0.01)
		case ui.KeyRight:
			h.s = clamp01(h.s + 0.01)
		case ui.KeyUp:
			h.v = clamp01(h.v + 0.01)
		case ui.KeyDown:
			h.v = clamp01(h.v - 0.01)
		default:
			return false
		}
		setHSV(h)
		return true
	})

	area.Children(func() {
		ui.Box().Style(
			s.Position(s.Absolute), s.Width(s.Fill), s.Height(s.Fill), s.Radius(10),
			ui.GradientFill(satWhiteGradient),
		).IgnoreInput(true)

		ui.Box().Style(
			s.Position(s.Absolute), s.Width(s.Fill), s.Height(s.Fill), s.Radius(10),
			ui.GradientFill(satBlackGradient),
		).IgnoreInput(true)

		thumb(func() s.Color {
			h := hsv.Get()
			h.a = 1
			return h.color()
		}).Style(
			s.Left(func() float32 { return hsv.Get().s*panelWidth - thumbSize/2 }),
			s.Top(func() float32 { return (1-hsv.Get().v)*150 - thumbSize/2 }),
		)
	})
}

func thumb(fill func() s.Color) ui.Element {
	return ui.Box().Style(
		s.Position(s.Absolute),
		s.Width(thumbSize),
		s.Height(thumbSize),
		s.Radius(thumbSize/2),
		s.BorderWidth(2),
		s.BorderColor(s.RGB(255, 255, 255)),
		s.Background(fill),
		s.Shadow(
			s.BoxShadow{Spread: 1, Color: s.RGBA(0, 0, 0, 0.18)},
			s.BoxShadow{Y: 1, Blur: 4, Color: s.RGBA(0, 0, 0, 0.3)},
		),
	).IgnoreInput(true)
}

func pickerSlider(tk *theme.Tokens, label string, v *ui.Signal[float64], lo, hi float64, fill func() s.Color, track func(ui.Element)) {
	el := ui.SliderBase(v, lo, hi).Key(label).Label(label).Style(
		s.Height(thumbSize),
		s.Width(s.Fill),
		s.Padding(0, thumbSize/2),
		s.Cursor(s.CursorPointer),
	).FocusRing(false)
	sz := el.Size()
	el.Children(func() {
		t := ui.Box().Style(
			s.Position(s.Absolute),
			s.Left(0), s.Right(0), s.Top(2),
			s.Height(10),
			s.Radius(5),
			s.Overflow(s.Clip),
			s.Shadow(s.BoxShadow{Spread: 1, Color: tk.FillSecondary, Inset: true}),
		).IgnoreInput(true)
		track(t)
		thumb(fill).Style(
			s.Top(0),
			s.Left(func() float32 {
				w := sz.Get().Width
				frac := clamp01(float32((v.Get() - lo) / (hi - lo)))
				return frac * max(w-thumbSize, 0)
			}),
		)
	})
}

func checkerboard(tk *theme.Tokens, cell float32) {
	ui.Box().Style(s.Position(s.Absolute), s.Width(s.Fill), s.Height(s.Fill)).IgnoreInput(true).Draw(func(pt *ui.Painter, r ui.Rect) {
		for y := float32(0); y < r.H; y += cell {
			for x := float32(0); x < r.W; x += cell {
				if int(x/cell+y/cell)%2 == 0 {
					pt.Fill(ui.Rect{X: r.X + x, Y: r.Y + y, W: min(cell, r.W-x), H: min(cell, r.H-y)}, tk.FillSecondary, 0)
				}
			}
		}
	})
}

func compare(tk *theme.Tokens, value *ui.Signal[s.Color], original s.Color, setColor func(s.Color), alpha bool) {
	h := float32(28)
	if alpha {
		h = 30
	}
	ui.Column().Style(
		s.Width(28), s.Height(h),
		s.Radius(8), s.Overflow(s.Clip), s.NoShrink(true),
		s.Shadow(s.BoxShadow{Spread: 1, Color: tk.FillSecondary, Inset: true}),
	).Children(func() {
		checkerboard(tk, 4)
		ui.Column().Style(s.Position(s.Absolute), s.Width(s.Fill), s.Height(s.Fill)).Children(func() {
			ui.ButtonBase().Label(l10n.Text("colorRestore")).Style(
				s.Grow(1), s.Width(s.Fill), s.Background(original), s.Cursor(s.CursorPointer),
			).OnClick(func() {
				setColor(original)
			})
			ui.Box().Style(s.Grow(1), s.Width(s.Fill), s.Background(value))
		})
	})
}

func colorInputs(value *ui.Signal[s.Color], hsv *ui.Signal[hsva], setHSV func(hsva), setColor func(s.Color), alpha bool) {
	ui.Row().Style(s.Gap(6), s.Align(s.Center)).Children(func() {
		hexText := ui.NewSignal(formatHex(value.Peek()))
		var hexIn *ui.TextInputElement
		commitHex := func() {
			raw := hexText.Peek()
			if col, ok := parseHex(raw); ok {
				if len(strings.TrimPrefix(strings.TrimSpace(raw), "#")) <= 6 && alpha {
					col = s.RGBA(col.R, col.G, col.B, float32(value.Peek().A)/255)
				}
				setColor(col)
			}
			hexText.Set(formatHex(value.Peek()))
		}
		ui.Column().Style(s.Grow(1), s.MinWidth(0)).Children(func() {
			hexIn = field.Input(hexText, field.InputProps{Size: theme.Small})
			hexIn.OnSubmit(commitHex).Label("Hex").Style(s.FontFeatures("tnum")).OnFocus(func(focused bool) {
				if !focused {
					commitHex()
				}
			})
		})
		ui.Watch(value.Get, func(col, _ s.Color) {
			if !hexIn.Focused() {
				hexText.Set(formatHex(col))
			}
		})
		if !alpha {
			return
		}
		alphaText := ui.NewSignal(strconv.Itoa(int(float32(value.Peek().A)/255*100 + 0.5)))
		var alphaIn *ui.TextInputElement
		commitAlpha := func() {
			if n, err := strconv.Atoi(strings.TrimSuffix(strings.TrimSpace(alphaText.Peek()), "%")); err == nil {
				h := hsv.Peek()
				h.a = clamp01(float32(n) / 100)
				setHSV(h)
			}
			alphaText.Set(strconv.Itoa(int(float32(value.Peek().A)/255*100 + 0.5)))
		}
		ui.Box().Style(s.Width(52), s.NoShrink(true)).Children(func() {
			alphaIn = field.Input(alphaText, field.InputProps{Size: theme.Small})
			alphaIn.OnSubmit(commitAlpha).Label(l10n.Text("colorAlphaPercent")).Style(s.FontFeatures("tnum")).OnFocus(func(focused bool) {
				if !focused {
					commitAlpha()
				}
			})
		})
		ui.Watch(value.Get, func(col, _ s.Color) {
			if !alphaIn.Focused() {
				alphaText.Set(strconv.Itoa(int(float32(col.A)/255*100 + 0.5)))
			}
		})
	})
}

func presets(tk *theme.Tokens, value *ui.Signal[s.Color], setColor func(s.Color), colors []s.Color) {
	chosen := ui.NewSelector[s.Color](value)
	insetRing := s.BoxShadow{Spread: 1, Color: tk.FillSecondary, Inset: true}
	activeShadows := []s.BoxShadow{
		insetRing,
		{Spread: 2, Color: tk.BgElevated},
		{Spread: 3.5, Color: tk.Text},
	}
	ui.Column().Style(s.Gap(8)).Children(func() {
		ui.Box().Style(s.Height(1), s.Width(s.Fill), s.Background(tk.BorderSecondary), s.Margin(0, 0, 4, 0))
		ui.Text(l10n.Text("colorPresets")).Style(s.FontSize(11), s.FontWeight(500), s.TextColor(tk.TextTertiary), s.Padding(0, 2))
		cell := float32(math.Floor((panelWidth-8*5)/9*100)) / 100
		ui.Row().Style(s.Wrap(true), s.Gap(5)).Children(func() {
			for i, col := range colors {
				col := col
				ui.ButtonBase().Key(i).Label(formatHex(col)).Style(
					s.Width(cell), s.Height(cell),
					s.Radius(6), s.Overflow(s.Clip),
					s.Background(col),
					s.Cursor(s.CursorPointer),
					s.Shadow(insetRing),
					s.When(func() bool { return chosen.Is(col) }, s.Shadow(activeShadows)),
				).OnClick(func() {
					setColor(col)
				})
			}
		})
	})
}

func clamp01(v float32) float32 { return min(max(v, 0), 1) }
