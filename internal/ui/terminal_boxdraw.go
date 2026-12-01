package ui

import (
	"math"
	"unicode/utf8"

	"github.com/egoist/mygo/ui"
)

// boxArms encodes (left, right, up, down) stroke weights (0=none, 1=light, 2=heavy)
// for Unicode Box Drawing characters U+2500..U+257F.
const (
	armL1 = 1 << 0
	armL2 = 2 << 0
	armR1 = 1 << 2
	armR2 = 2 << 2
	armU1 = 1 << 4
	armU2 = 2 << 4
	armD1 = 1 << 6
	armD2 = 2 << 6
)

var boxArms = [128]uint8{
	0x00: armL1 | armR1,                         // ─
	0x01: armL2 | armR2,                         // ━
	0x02: armU1 | armD1,                         // │
	0x03: armU2 | armD2,                         // ┃
	0x0c: armR1 | armD1,                         // ┌
	0x0d: armR2 | armD1,                         // ┍
	0x0e: armR1 | armD2,                         // ┎
	0x0f: armR2 | armD2,                         // ┏
	0x10: armL1 | armD1,                         // ┐
	0x11: armL2 | armD1,                         // ┑
	0x12: armL1 | armD2,                         // ┒
	0x13: armL2 | armD2,                         // ┓
	0x14: armR1 | armU1,                         // └
	0x15: armR2 | armU1,                         // ┕
	0x16: armR1 | armU2,                         // ┖
	0x17: armR2 | armU2,                         // ┗
	0x18: armL1 | armU1,                         // ┘
	0x19: armL2 | armU1,                         // ┙
	0x1a: armL1 | armU2,                         // ┚
	0x1b: armL2 | armU2,                         // ┛
	0x1c: armU1 | armD1 | armR1,                 // ├
	0x1d: armU1 | armD1 | armR2,                 // ┝
	0x1e: armU2 | armD1 | armR1,                 // ┞
	0x1f: armU1 | armD2 | armR1,                 // ┟
	0x20: armU2 | armD2 | armR1,                 // ┠
	0x21: armU2 | armD1 | armR2,                 // ┡
	0x22: armU1 | armD2 | armR2,                 // ┢
	0x23: armU2 | armD2 | armR2,                 // ┣
	0x24: armU1 | armD1 | armL1,                 // ┤
	0x25: armU1 | armD1 | armL2,                 // ┥
	0x26: armU2 | armD1 | armL1,                 // ┦
	0x27: armU1 | armD2 | armL1,                 // ┧
	0x28: armU2 | armD2 | armL1,                 // ┨
	0x29: armU2 | armD1 | armL2,                 // ┩
	0x2a: armU1 | armD2 | armL2,                 // ┪
	0x2b: armU2 | armD2 | armL2,                 // ┫
	0x2c: armL1 | armR1 | armD1,                 // ┬
	0x2d: armL2 | armR1 | armD1,                 // ┭
	0x2e: armL1 | armR2 | armD1,                 // ┮
	0x2f: armL2 | armR2 | armD1,                 // ┯
	0x30: armL1 | armR1 | armD2,                 // ┰
	0x31: armL2 | armR1 | armD2,                 // ┱
	0x32: armL1 | armR2 | armD2,                 // ┲
	0x33: armL2 | armR2 | armD2,                 // ┳
	0x34: armL1 | armR1 | armU1,                 // ┴
	0x35: armL2 | armR1 | armU1,                 // ┵
	0x36: armL1 | armR2 | armU1,                 // ┶
	0x37: armL2 | armR2 | armU1,                 // ┷
	0x38: armL1 | armR1 | armU2,                 // ┸
	0x39: armL2 | armR1 | armU2,                 // ┹
	0x3a: armL1 | armR2 | armU2,                 // ┺
	0x3b: armL2 | armR2 | armU2,                 // ┻
	0x3c: armL1 | armR1 | armU1 | armD1,         // ┼
	0x3d: armL2 | armR1 | armU1 | armD1,         // ┽
	0x3e: armL1 | armR2 | armU1 | armD1,         // ┾
	0x3f: armL2 | armR2 | armU1 | armD1,         // ┿
	0x40: armL1 | armR1 | armU2 | armD1,         // ╀
	0x41: armL1 | armR1 | armU1 | armD2,         // ╁
	0x42: armL1 | armR1 | armU2 | armD2,         // ╂
	0x43: armL2 | armR1 | armU2 | armD1,         // ╃
	0x44: armL1 | armR2 | armU2 | armD1,         // ╄
	0x45: armL2 | armR1 | armU1 | armD2,         // ╅
	0x46: armL1 | armR2 | armU1 | armD2,         // ╆
	0x47: armL2 | armR2 | armU2 | armD1,         // ╇
	0x48: armL2 | armR2 | armU1 | armD2,         // ╈
	0x49: armL2 | armR1 | armU2 | armD2,         // ╉
	0x4a: armL1 | armR2 | armU2 | armD2,         // ╊
	0x4b: armL2 | armR2 | armU2 | armD2,         // ╋
	0x6d: armR1 | armD1,                         // ╭
	0x6e: armL1 | armD1,                         // ╮
	0x6f: armL1 | armU1,                         // ╯
	0x70: armR1 | armU1,                         // ╰
	0x74: armL1,                                 // ╴
	0x75: armU1,                                 // ╵
	0x76: armR1,                                 // ╶
	0x77: armD1,                                 // ╷
	0x78: armL2,                                 // ╸
	0x79: armU2,                                 // ╹
	0x7a: armR2,                                 // ╺
	0x7b: armD2,                                 // ╻
	0x7c: armL1 | armR2,                         // ╼
	0x7d: armU1 | armD2,                         // ╽
	0x7e: armL2 | armR1,                         // ╾
	0x7f: armU2 | armD1,                         // ╿
}

// quadrantMask encodes [UL, UR, LL, LR] quadrants for U+2596..U+259F.
var quadrantMask = [10]uint8{
	0b0100, // ▖ LL
	0b1000, // ▗ LR
	0b0001, // ▘ UL
	0b1101, // ▙ UL+LL+LR
	0b1001, // ▚ UL+LR
	0b0111, // ▛ UL+UR+LL
	0b1011, // ▜ UL+UR+LR
	0b0010, // ▝ UR
	0b0110, // ▞ UR+LL
	0b1110, // ▟ UR+LL+LR
}

// paintBoxOrBlock procedurally renders Unicode Box Drawing (U+2500..U+257F) and
// Block Elements (U+2580..U+259F) with crisp pixel-aligned geometry, avoiding
// HarfBuzz text shaping and eliminating inter-cell font seams.
func paintBoxOrBlock(paint *ui.Painter, r ui.Rect, txt string, fg ui.Color) bool {
	if len(txt) != 3 || txt[0] != 0xe2 || (txt[1] != 0x94 && txt[1] != 0x95 && txt[1] != 0x96) {
		return false
	}
	ch, _ := utf8.DecodeRuneInString(txt)
	switch {
	case ch >= 0x2500 && ch <= 0x257f:
		if ch == 0x2550 { // ═
			t := float32(1)
			cy := float32(math.Round(float64(r.Y + r.H*0.5)))
			paint.Fill(ui.Rect{X: r.X, Y: cy - 2, W: r.W, H: t}, fg, 0)
			paint.Fill(ui.Rect{X: r.X, Y: cy + 1, W: r.W, H: t}, fg, 0)
			return true
		}
		if ch == 0x2551 { // ║
			t := float32(1)
			cx := float32(math.Round(float64(r.X + r.W*0.5)))
			paint.Fill(ui.Rect{X: cx - 2, Y: r.Y, W: t, H: r.H}, fg, 0)
			paint.Fill(ui.Rect{X: cx + 1, Y: r.Y, W: t, H: r.H}, fg, 0)
			return true
		}
		arms := boxArms[ch-0x2500]
		if arms == 0 {
			return false
		}
		light := float32(1)
		heavy := float32(2)
		cx := float32(math.Round(float64(r.X + r.W*0.5)))
		cy := float32(math.Round(float64(r.Y + r.H*0.5)))
		stroke := func(w uint8) float32 {
			if w == 2 {
				return heavy
			}
			return light
		}
		l, rt, u, d := arms&3, (arms>>2)&3, (arms>>4)&3, (arms>>6)&3
		maxV := max(u, d)
		maxH := max(l, rt)
		halfV := float32(0)
		if maxV > 0 {
			halfV = stroke(maxV) * 0.5
		}
		halfH := float32(0)
		if maxH > 0 {
			halfH = stroke(maxH) * 0.5
		}
		if l != 0 {
			h := stroke(l)
			paint.Fill(ui.Rect{X: r.X, Y: cy - h*0.5, W: (cx - r.X) + halfV, H: h}, fg, 0)
		}
		if rt != 0 {
			h := stroke(rt)
			x := cx - halfV
			paint.Fill(ui.Rect{X: x, Y: cy - h*0.5, W: (r.X + r.W) - x, H: h}, fg, 0)
		}
		if u != 0 {
			w := stroke(u)
			paint.Fill(ui.Rect{X: cx - w*0.5, Y: r.Y, W: w, H: (cy - r.Y) + halfH}, fg, 0)
		}
		if d != 0 {
			w := stroke(d)
			y := cy - halfH
			paint.Fill(ui.Rect{X: cx - w*0.5, Y: y, W: w, H: (r.Y + r.H) - y}, fg, 0)
		}
		return true

	case ch >= 0x2580 && ch <= 0x259f:
		switch {
		case ch == 0x2580: // ▀ upper half
			paint.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: r.H * 0.5}, fg, 0)
		case ch >= 0x2581 && ch <= 0x2588: // ▁..█ lower n/8 blocks
			frac := float32(ch-0x2580) / 8.0
			bh := r.H * frac
			paint.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - bh, W: r.W, H: bh}, fg, 0)
		case ch >= 0x2589 && ch <= 0x258f: // ▉..▏ left (8-n)/8 blocks
			frac := float32(0x2590-ch) / 8.0
			paint.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W * frac, H: r.H}, fg, 0)
		case ch == 0x2590: // ▐ right half
			hw := r.W * 0.5
			paint.Fill(ui.Rect{X: r.X + r.W - hw, Y: r.Y, W: hw, H: r.H}, fg, 0)
		case ch >= 0x2591 && ch <= 0x2593: // ░▒▓ light/medium/dark shade
			alpha := float32(ch-0x2590) * 0.25
			paint.Fill(r, fg.Alpha(alpha), 0)
		case ch == 0x2594: // ▔ upper 1/8
			paint.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: r.H / 8.0}, fg, 0)
		case ch == 0x2595: // ▕ right 1/8
			bw := r.W / 8.0
			paint.Fill(ui.Rect{X: r.X + r.W - bw, Y: r.Y, W: bw, H: r.H}, fg, 0)
		case ch >= 0x2596 && ch <= 0x259f: // quadrants
			m := quadrantMask[ch-0x2596]
			hw, hh := r.W*0.5, r.H*0.5
			if m&1 != 0 {
				paint.Fill(ui.Rect{X: r.X, Y: r.Y, W: hw, H: hh}, fg, 0)
			}
			if m&2 != 0 {
				paint.Fill(ui.Rect{X: r.X + hw, Y: r.Y, W: r.W - hw, H: hh}, fg, 0)
			}
			if m&4 != 0 {
				paint.Fill(ui.Rect{X: r.X, Y: r.Y + hh, W: hw, H: r.H - hh}, fg, 0)
			}
			if m&8 != 0 {
				paint.Fill(ui.Rect{X: r.X + hw, Y: r.Y + hh, W: r.W - hw, H: r.H - hh}, fg, 0)
			}
		}
		return true
	}
	return false
}
