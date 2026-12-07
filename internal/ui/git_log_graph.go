package ui

import (
	"fmt"
	"math"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/ui/kubai"
	"kephal/internal/workspace"
)

// gitGraphEdge represents a line or Bezier connection inside one half of a commit row.
type gitGraphEdge struct {
	FromCol  int
	ToCol    int
	ColorIdx int
}

// gitGraphPass represents a lane passing straight through a commit row from top to bottom.
type gitGraphPass struct {
	Col      int
	ColorIdx int
}

// gitGraphRow holds precomputed lane geometry for a single commit row, inspired by
// IntelliJ's platform/vcs-log GraphPrintCellPainter. Precomputing once per log load
// keeps virtualized ui.List painting O(lanes) with zero per-frame allocations.
type gitGraphRow struct {
	Lane        int
	ColorIdx    int
	MaxCols     int
	InEdges     []gitGraphEdge // top edge (y=0) -> commit center (y=rowH/2)
	OutEdges    []gitGraphEdge // commit center (y=rowH/2) -> bottom edge (y=rowH)
	PassCols    []gitGraphPass // full vertical line (y=0 -> y=rowH)
	IsHead      bool
	IsMerge     bool
	HasIncoming bool
}

type gitLaneSlot struct {
	expectHash string
	colorIdx   int
}

// buildGitGraph computes deterministic topological lanes, pass-through rails, and
// fork/merge connections for a slice of commits ordered top-to-bottom.
func buildGitGraph(commits []workspace.GitCommitInfo) []gitGraphRow {
	if len(commits) == 0 {
		return nil
	}
	rows := make([]gitGraphRow, len(commits))
	var lanes []gitLaneSlot
	nextColor := 0

	allocLane := func(expectHash string) (int, int) {
		colorIdx := nextColor
		nextColor++
		for i := range lanes {
			if lanes[i].expectHash == "" {
				lanes[i] = gitLaneSlot{expectHash: expectHash, colorIdx: colorIdx}
				return i, colorIdx
			}
		}
		lanes = append(lanes, gitLaneSlot{expectHash: expectHash, colorIdx: colorIdx})
		return len(lanes) - 1, colorIdx
	}

	findLane := func(hash string) int {
		for i := range lanes {
			if lanes[i].expectHash == hash {
				return i
			}
		}
		return -1
	}

	trimLanes := func() {
		for len(lanes) > 0 && lanes[len(lanes)-1].expectHash == "" {
			lanes = lanes[:len(lanes)-1]
		}
	}

	for idx, cm := range commits {
		var row gitGraphRow
		row.IsHead = cm.IsHead
		row.IsMerge = len(cm.Parents) > 1

		// 1. Find every active lane expecting this commit.
		commitLane := -1
		commitColor := 0
		var converging []int
		for i := range lanes {
			if lanes[i].expectHash == cm.Hash {
				if commitLane == -1 {
					commitLane = i
					commitColor = lanes[i].colorIdx
				} else {
					converging = append(converging, i)
				}
			}
		}

		if commitLane == -1 {
			commitLane, commitColor = allocLane(cm.Hash)
		} else {
			row.HasIncoming = true
			row.InEdges = append(row.InEdges, gitGraphEdge{
				FromCol:  commitLane,
				ToCol:    commitLane,
				ColorIdx: commitColor,
			})
		}

		// Any additional lanes targeting this commit merge in from the top half and vacate.
		for _, fromCol := range converging {
			row.HasIncoming = true
			row.InEdges = append(row.InEdges, gitGraphEdge{
				FromCol:  fromCol,
				ToCol:    commitLane,
				ColorIdx: lanes[fromCol].colorIdx,
			})
			lanes[fromCol] = gitLaneSlot{}
		}

		// Record pass-through lanes that belong to other branches.
		for i := range lanes {
			if i == commitLane || lanes[i].expectHash == "" {
				continue
			}
			row.PassCols = append(row.PassCols, gitGraphPass{
				Col:      i,
				ColorIdx: lanes[i].colorIdx,
			})
		}

		row.Lane = commitLane
		row.ColorIdx = commitColor

		// 2. Connect outgoing parent edges in the bottom half of the row.
		if len(cm.Parents) == 0 {
			lanes[commitLane] = gitLaneSlot{}
		} else {
			p0 := cm.Parents[0]
			if existing := findLane(p0); existing != -1 && existing != commitLane {
				row.OutEdges = append(row.OutEdges, gitGraphEdge{
					FromCol:  commitLane,
					ToCol:    existing,
					ColorIdx: commitColor,
				})
				lanes[commitLane] = gitLaneSlot{}
			} else {
				lanes[commitLane] = gitLaneSlot{expectHash: p0, colorIdx: commitColor}
				row.OutEdges = append(row.OutEdges, gitGraphEdge{
					FromCol:  commitLane,
					ToCol:    commitLane,
					ColorIdx: commitColor,
				})
			}

			for _, pk := range cm.Parents[1:] {
				if existing := findLane(pk); existing != -1 {
					row.OutEdges = append(row.OutEdges, gitGraphEdge{
						FromCol:  commitLane,
						ToCol:    existing,
						ColorIdx: lanes[existing].colorIdx,
					})
				} else {
					newCol, newColor := allocLane(pk)
					row.OutEdges = append(row.OutEdges, gitGraphEdge{
						FromCol:  commitLane,
						ToCol:    newCol,
						ColorIdx: newColor,
					})
				}
			}
		}

		maxCol := commitLane
		for _, e := range row.InEdges {
			if e.FromCol > maxCol {
				maxCol = e.FromCol
			}
			if e.ToCol > maxCol {
				maxCol = e.ToCol
			}
		}
		for _, e := range row.OutEdges {
			if e.FromCol > maxCol {
				maxCol = e.FromCol
			}
			if e.ToCol > maxCol {
				maxCol = e.ToCol
			}
		}
		for _, ps := range row.PassCols {
			if ps.Col > maxCol {
				maxCol = ps.Col
			}
		}
		row.MaxCols = maxCol + 1
		rows[idx] = row
		trimLanes()
	}

	return rows
}

// gitGraphLaneColor derives commit-graph lane colors strictly from active theme tokens
// (design.md §3.2 / §3.3 / §11), honoring FireFly, Nebula Glass, and monochrome Graphite.
func gitGraphLaneColor(p palette, colorIdx int) s.Color {
	if p.Mono {
		// Graphite industrial monochrome: distinct cool-slate & subtle semantic accents.
		colors := [...]s.Color{
			p.Primary,
			p.Info,
			p.Success,
			p.Warning,
			p.TextMuted,
			p.Danger,
		}
		return colors[colorIdx%len(colors)]
	}
	colors := [...]s.Color{
		p.Primary,
		p.Accent2,
		p.Info,
		p.Success,
		p.Danger,
		p.Warning,
		p.Primary.Mix(p.Info, 0.45),
		p.Accent2.Mix(p.Danger, 0.45),
	}
	return colors[colorIdx%len(colors)]
}

const (
	gitGraphLaneStep float32 = 13.0
	gitGraphLeftPad  float32 = 10.0
	gitGraphMaxCols          = 7
)

func gitGraphColumnWidth(globalMaxCols int) float32 {
	cols := globalMaxCols
	if cols < 1 {
		cols = 1
	}
	if cols > gitGraphMaxCols {
		cols = gitGraphMaxCols
	}
	return gitGraphLeftPad + float32(cols)*gitGraphLaneStep + 6
}

// paintGitGraphCell renders one row of the IntelliJ-style commit graph using hardware-accelerated
// lines and cubic Bezier paths with geometric cutouts around the commit dot so translucent
// Liquid Glass / wallpaper surfaces shine cleanly without opaque halo stickers (design.md §4).
func paintGitGraphCell(pt *ui.Painter, bounds ui.Rect, row gitGraphRow, p palette) {
	if bounds.W <= 2 || bounds.H <= 2 {
		return
	}
	const strokeW float32 = 1.7
	yTop := bounds.Y
	yBot := bounds.Y + bounds.H
	cy := bounds.Y + bounds.H*0.5

	laneX := func(col int) float32 {
		if col >= gitGraphMaxCols {
			col = gitGraphMaxCols - 1
		}
		return bounds.X + gitGraphLeftPad + float32(col)*gitGraphLaneStep
	}

	nx := laneX(row.Lane)
	r := float32(3.4)
	cutR := r + 2.0
	if row.IsHead {
		r = 3.6
		cutR = r + 3.2
	}

	// 1. Pass-through vertical rails (behind curves & node).
	for _, ps := range row.PassCols {
		x := laneX(ps.Col)
		col := gitGraphLaneColor(p, ps.ColorIdx).Alpha(0.82)
		pt.Line(x, yTop, x, yBot, strokeW, col)
	}

	// 2. Incoming top-half edges (yTop -> geometrically trimmed around commit node).
	for _, e := range row.InEdges {
		col := gitGraphLaneColor(p, e.ColorIdx).Alpha(0.90)
		x0 := laneX(e.FromCol)
		x1 := laneX(e.ToCol)
		if e.FromCol == e.ToCol {
			endY := cy - cutR
			if endY > yTop {
				pt.Line(x0, yTop, x1, endY, strokeW, col)
			}
			continue
		}
		// Curved incoming convergence stopping cleanly on the node perimeter.
		dx := x0 - x1
		dy := yTop - cy
		dist := float32(math.Hypot(float64(dx), float64(dy)))
		endX, endY := x1, cy-cutR
		if dist > 0.01 {
			endX = x1 + (dx/dist)*cutR
			endY = cy + (dy/dist)*cutR
		}
		var path ui.Path
		midY := yTop + (endY-yTop)*0.55
		path.MoveTo(x0, yTop).CubeTo(x0, midY, endX, midY, endX, endY)
		pt.StrokePath(&path, strokeW, col)
	}

	// 3. Outgoing bottom-half edges (geometrically trimmed around commit node -> yBot).
	for _, e := range row.OutEdges {
		col := gitGraphLaneColor(p, e.ColorIdx).Alpha(0.90)
		x0 := laneX(e.FromCol)
		x1 := laneX(e.ToCol)
		if e.FromCol == e.ToCol {
			startY := cy + cutR
			if yBot > startY {
				pt.Line(x0, startY, x1, yBot, strokeW, col)
			}
			continue
		}
		dx := x1 - x0
		dy := yBot - cy
		dist := float32(math.Hypot(float64(dx), float64(dy)))
		startX, startY := x0, cy+cutR
		if dist > 0.01 {
			startX = x0 + (dx/dist)*cutR
			startY = cy + (dy/dist)*cutR
		}
		var path ui.Path
		midY := startY + (yBot-startY)*0.45
		path.MoveTo(startX, startY).CubeTo(startX, midY, x1, midY, x1, yBot)
		pt.StrokePath(&path, strokeW, col)
	}

	// 4. Commit node dot (transparent-safe, zero opaque background sticker).
	nodeCol := gitGraphLaneColor(p, row.ColorIdx)
	if row.IsHead {
		// Active HEAD: crisp outer focus ring + solid inner dot
		outerR := r + 2.2
		pt.Border(ui.Rect{X: nx - outerR, Y: cy - outerR, W: outerR * 2, H: outerR * 2}, nodeCol.Alpha(0.52), 1.35, outerR)
		pt.Fill(ui.Rect{X: nx - r, Y: cy - r, W: r * 2, H: r * 2}, nodeCol, r)
	} else if row.IsMerge {
		// Merge commit: genuinely hollow geometric ring over translucent glass
		pt.Border(ui.Rect{X: nx - r, Y: cy - r, W: r * 2, H: r * 2}, nodeCol, 1.8, r)
	} else {
		pt.Fill(ui.Rect{X: nx - r, Y: cy - r, W: r * 2, H: r * 2}, nodeCol, r)
	}
}

// gitRefPillColors derives IntelliJ GitRefManager ref label styles strictly from active theme tokens
// (design.md §3.2, §3.3, §11 — adapts harmoniously across FireFly, Nebula Glass, and Graphite).
func gitRefPillColors(p palette, kind string) (bg, border, fg s.Color) {
	fillA := float32(0.11)
	bdA := float32(0.32)
	if p.Dark {
		fillA = 0.17
		bdA = 0.40
	}
	if p.Mono {
		switch kind {
		case workspace.GitRefHead:
			return p.PrimaryFill.Alpha(fillA * 1.15), p.Primary.Alpha(bdA * 1.25), p.Primary
		case workspace.GitRefLocal:
			return p.SurfaceRaised.Alpha(0.88), p.BorderStrong, p.Text
		case workspace.GitRefRemote:
			return p.Info.Alpha(fillA), p.Info.Alpha(bdA), p.Info
		default:
			return p.Surface.Alpha(0.75), p.Border, p.TextMuted
		}
	}
	switch kind {
	case workspace.GitRefHead:
		return p.Accent2.Alpha(fillA * 1.2), p.Accent2.Alpha(bdA * 1.25), p.Accent2
	case workspace.GitRefLocal:
		return p.Primary.Alpha(fillA), p.Primary.Alpha(bdA), p.Primary
	case workspace.GitRefRemote:
		return p.Info.Alpha(fillA), p.Info.Alpha(bdA), p.Info
	case workspace.GitRefTag:
		return p.Surface.Alpha(0.82), p.BorderStrong.Alpha(0.75), p.TextMuted
	default:
		return p.Surface, p.BorderSubtle, p.TextMuted
	}
}

// renderGitRefBadges renders IntelliJ-style inline ref labels (HEAD, local, remote, tag)
// with an optional maxVisible cap (0 = show all) and a compact "+N" overflow badge.
func renderGitRefBadges[P paletteValue](pal P, refs []workspace.GitRefInfo, maxVisible int, keyPrefix string) {
	if len(refs) == 0 {
		return
	}
	shown := refs
	extra := 0
	if maxVisible > 0 && len(refs) > maxVisible {
		shown = refs[:maxVisible]
		extra = len(refs) - maxVisible
	}
	pillMaxW := float32(156)
	if maxVisible > 0 {
		pillMaxW = 106
	}
	for i, r := range shown {
		kind := r.Kind
		label := r.Name
		if kind == workspace.GitRefHead && r.Name != "HEAD" {
			label = "HEAD → " + r.Name
		}
		ui.Row().Key(fmt.Sprintf("%s-ref-%d-%s", keyPrefix, i, r.Name)).
			Style(
				s.Height(18), s.Padding(0, 5.5), s.Gap(3), s.Radius(radiusBadge),
				s.Align(s.Center), s.NoShrink(true), s.BorderWidth(1),
				s.Dynamic(func() s.Attr {
					bg, bd, _ := gitRefPillColors(readPalette(pal), kind)
					return s.Of(s.Background(bg), s.BorderColor(bd))
				}),
			).Children(func() {
			if kind == workspace.GitRefHead || kind == workspace.GitRefLocal {
				ui.Icon(kubai.GitBranch()).Style(
					s.FontSize(9.5),
					s.TextColor(func() s.Color {
						_, _, fg := gitRefPillColors(readPalette(pal), kind)
						return fg
					}),
					s.NoShrink(true),
				)
			}
			ui.Text(label).Style(
				s.FontSize(10.5), s.FontWeight(580), s.SingleLine(true), s.Ellipsis("…"), s.MaxWidth(pillMaxW),
				s.Dynamic(func() s.Attr {
					p := readPalette(pal)
					_, _, fg := gitRefPillColors(p, kind)
					return s.Of(s.Font(p.CodeFont), s.TextColor(fg))
				}),
			)
		})
	}
	if extra > 0 {
		ui.Row().Key(keyPrefix+"-ref-more").
			Style(
				s.Height(18), s.Padding(0, 5), s.Radius(radiusBadge),
				s.Align(s.Center), s.NoShrink(true), s.BorderWidth(1),
				s.Dynamic(func() s.Attr {
					p := readPalette(pal)
					return s.Of(s.Background(p.Surface.Alpha(0.72)), s.BorderColor(p.BorderSubtle))
				}),
			).Children(func() {
			ui.Textf("+%d", extra).Style(
				s.FontSize(10), s.FontWeight(560), s.FontFeatures("tnum"), s.SingleLine(true),
				s.TextColor(func() s.Color { return readPalette(pal).TextMuted }),
			)
		})
	}
}
