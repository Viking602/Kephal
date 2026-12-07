package overlay

import (
	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
)

// Placement is the side of its anchor an overlay shows on. Where there is no room there, it shows
// on the opposite side.
type Placement int

const (
	Top Placement = iota
	Bottom
	Left
	Right
)

func (p Placement) side() motion.Side {
	switch p {
	case Bottom:
		return motion.Bottom
	case Left:
		return motion.Left
	case Right:
		return motion.Right
	}
	return motion.Top
}

func toUIPlacement(p Placement, gap float32) ui.Placement {
	side := ui.SideTop
	switch p {
	case Bottom:
		side = ui.SideBottom
	case Left:
		side = ui.SideLeft
	case Right:
		side = ui.SideRight
	}
	return ui.Placement{Side: side, Align: s.Center, Offset: gap}
}
