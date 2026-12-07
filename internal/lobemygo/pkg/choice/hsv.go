package choice

import (
	"fmt"
	"math"
	"strconv"
	"strings"

	s "github.com/egoist/mygo/style"
)

type hsva struct{ h, s, v, a float32 }

func toHSV(c s.Color) hsva {
	r, g, b := float32(c.R)/255, float32(c.G)/255, float32(c.B)/255
	hi, lo := max(r, g, b), min(r, g, b)
	d := hi - lo
	var h float32
	switch {
	case d == 0:
	case hi == r:
		h = 60 * float32(math.Mod(float64((g-b)/d), 6))
	case hi == g:
		h = 60 * ((b-r)/d + 2)
	default:
		h = 60 * ((r-g)/d + 4)
	}
	if h < 0 {
		h += 360
	}
	sat := float32(0)
	if hi > 0 {
		sat = d / hi
	}
	return hsva{h, sat, hi, float32(c.A) / 255}
}

func (x hsva) color() s.Color {
	c := x.v * x.s
	hp := float64(x.h) / 60
	k := c * float32(1-math.Abs(math.Mod(hp, 2)-1))
	var r, g, b float32
	switch int(hp) % 6 {
	case 0:
		r, g, b = c, k, 0
	case 1:
		r, g, b = k, c, 0
	case 2:
		r, g, b = 0, c, k
	case 3:
		r, g, b = 0, k, c
	case 4:
		r, g, b = k, 0, c
	default:
		r, g, b = c, 0, k
	}
	m := x.v - c
	ch := func(f float32) uint8 { return uint8(math.Round(float64((f + m) * 255))) }
	return s.RGBA(ch(r), ch(g), ch(b), x.a)
}

func parseHex(raw string) (s.Color, bool) {
	raw = strings.TrimPrefix(strings.TrimSpace(raw), "#")
	if len(raw) == 3 {
		raw = string([]byte{raw[0], raw[0], raw[1], raw[1], raw[2], raw[2]})
	}
	if len(raw) != 6 && len(raw) != 8 {
		return s.Color{}, false
	}
	n, err := strconv.ParseUint(raw, 16, 32)
	if err != nil {
		return s.Color{}, false
	}
	if len(raw) == 6 {
		n = n<<8 | 0xff
	}
	return s.RGBA(uint8(n>>24), uint8(n>>16), uint8(n>>8), float32(uint8(n))/255), true
}

func formatHex(c s.Color) string {
	return fmt.Sprintf("#%02X%02X%02X", c.R, c.G, c.B)
}
