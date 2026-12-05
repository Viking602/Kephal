package ui

import (
	"context"
	"errors"
	"fmt"
	"image"
	"io"
	"math"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
	"kephal/internal/ui/kubai"
)

type terminalRequest struct {
	action string
	params app.TerminalControl
}

type terminalDisplay struct {
	seq    int64
	active int
	layout *terminal.Layout
	panes  map[int]*terminalDisplayPane
}

const (
	historyPageShift = 6
	historyPageSize  = 1 << historyPageShift // 64 rows per immutable COW page
	historyPageMask  = historyPageSize - 1
)

type historyPage [historyPageSize]terminal.Row

var emptyHistoryPage historyPage

type terminalHistory struct {
	start     int64
	end       int64
	basePage  int64
	monotonic bool
	pages     []*historyPage
}

func (h terminalHistory) len() int {
	return int(h.end - h.start)
}

func (h terminalHistory) at(i int) terminal.Row {
	abs := h.start + int64(i)
	pIdx := int((abs >> historyPageShift) - h.basePage)
	return h.pages[pIdx][abs&historyPageMask]
}

func updateTerminalHistory(old terminalHistory, start, end int64, patches []terminal.Row) terminalHistory {
	if end <= start {
		return terminalHistory{start: start, end: end, monotonic: true}
	}
	if old.start == start && old.end == end && len(patches) == 0 && len(old.pages) > 0 {
		return old
	}
	firstPage := start >> historyPageShift
	lastPage := (end - 1) >> historyPageShift
	numPages := int(lastPage - firstPage + 1)
	pages := make([]*historyPage, numPages)

	if old.end > old.start && len(old.pages) > 0 {
		oldLastPage := (old.end - 1) >> historyPageShift
		lo := max(firstPage, old.basePage)
		hi := min(lastPage, oldLastPage)
		for p := lo; p <= hi; p++ {
			pages[p-firstPage] = old.pages[p-old.basePage]
		}
	}

	var clonedBuf [260]bool
	var cloned []bool
	if numPages <= len(clonedBuf) {
		cloned = clonedBuf[:numPages]
	} else {
		cloned = make([]bool, numPages)
	}

	for _, row := range patches {
		if row.Index < 0 || int64(row.Index) >= end-start {
			continue
		}
		abs := start + int64(row.Index)
		idx := int((abs >> historyPageShift) - firstPage)
		if !cloned[idx] {
			var cp historyPage
			if pages[idx] != nil {
				cp = *pages[idx]
			}
			pages[idx] = &cp
			cloned[idx] = true
		}
		pages[idx][abs&historyPageMask] = row
	}
	for i := range pages {
		if pages[i] == nil {
			pages[i] = &emptyHistoryPage
		}
	}

	monotonic := old.end == old.start || old.monotonic
	if monotonic && len(patches) > 0 {
		total := int(end - start)
		for _, row := range patches {
			if row.Index < 0 || row.Index >= total {
				continue
			}
			if row.Index > 0 {
				prevAbs := start + int64(row.Index-1)
				prev := pages[int((prevAbs>>historyPageShift)-firstPage)][prevAbs&historyPageMask]
				if prev.ID >= row.ID {
					monotonic = false
					break
				}
			}
			if row.Index+1 < total {
				nextAbs := start + int64(row.Index+1)
				next := pages[int((nextAbs>>historyPageShift)-firstPage)][nextAbs&historyPageMask]
				if next.ID != 0 && row.ID >= next.ID {
					monotonic = false
					break
				}
			}
		}
	}
	return terminalHistory{
		start:     start,
		end:       end,
		basePage:  firstPage,
		monotonic: monotonic,
		pages:     pages,
	}
}

type terminalDisplayPane struct {
	terminal.PaneFrame
	paged     terminalHistory
	indexOnce sync.Once
	rowIndex  map[int64]int
	assets    map[int64]*ui.Bitmap
	epoch     int64
}

// The stream goroutine applies patches in order and publishes immutable
// snapshots with decoded bitmaps. The MyGo main thread owns drawing and selection.
type nativeTerminalView struct {
	ctx     context.Context
	cancel  context.CancelFunc
	client  ipc.Client
	direct  *app.DirectTerminal
	prefix  string
	params  func(app.TerminalControl) any
	notify  func()
	report  func(error)
	stopped func()
	queue   chan terminalRequest
	pending atomic.Bool
	display atomic.Pointer[terminalDisplay]

	panes       map[int]*terminalViewport
	splitRatios map[int]float64
	zoom        int
	active      int
	focus       int
	surface     terminalSurface
	style       terminalStyle
	sentColors  terminal.DefaultColors
	codexCLI    bool
}

type terminalSurface int

const (
	terminalWorkspace terminalSurface = iota
	terminalSidebar
	terminalCLI
)

const terminalCursorBlinkInterval = 530 * time.Millisecond

func formatTerminalPaneTitle(raw string) string {
	title := strings.TrimSpace(raw)
	if title == "" {
		return ""
	}
	homePath := title == "~" || strings.HasPrefix(title, "~/") || strings.HasPrefix(title, "~\\")
	if isAbsolutePath(title) || homePath {
		return ""
	}
	return title
}

// liveTitle returns the active pane's current OSC terminal title when it is a
// meaningful session/host/process title (ignoring bare filesystem paths already
// displayed in Cwd metadata), or "" when none is set.
func (v *nativeTerminalView) liveTitle() string {
	if v == nil {
		return ""
	}
	d := v.display.Load()
	if d == nil {
		return ""
	}
	pane := d.panes[d.active]
	if pane == nil {
		return ""
	}
	return formatTerminalPaneTitle(pane.Title)
}

func (v *nativeTerminalView) paneCount() int {
	if v == nil {
		return 0
	}
	d := v.display.Load()
	if d == nil {
		return 0
	}
	return len(d.panes)
}

func (v *nativeTerminalView) isZoomed() bool {
	if v == nil || v.zoom == 0 {
		return false
	}
	d := v.display.Load()
	return d != nil && len(d.panes) > 1 && d.panes[v.zoom] != nil
}

func (v *nativeTerminalView) splitActive(vertical bool) bool {
	if v == nil {
		return false
	}
	d := v.display.Load()
	if d == nil || d.active == 0 {
		return false
	}
	v.zoom = 0
	return v.send("split", app.TerminalControl{Pane: d.active, Vertical: vertical})
}

func (v *nativeTerminalView) toggleZoomActive() bool {
	if v == nil {
		return false
	}
	d := v.display.Load()
	if d == nil || len(d.panes) <= 1 || d.active == 0 {
		return false
	}
	if v.zoom == d.active {
		v.zoom = 0
	} else {
		v.zoom = d.active
	}
	v.focus = d.active
	return true
}

func (s *desktop) attachNativeTerminal(ctx context.Context, prefix string, colors terminal.DefaultColors,
	params func(app.TerminalControl) any, stopped func()) (*nativeTerminalView, error) {
	var direct *app.DirectTerminal
	attach := params(app.TerminalControl{Protocol: app.NativeTerminalProtocol, Colors: colors})
	if local := s.localApp(); local != nil {
		var err error
		direct, err = local.AttachDirectTerminal(ctx, prefix, attach)
		if err != nil {
			return nil, fmt.Errorf("attach terminal: %w", err)
		}
	} else {
		var attached app.TerminalAttachment
		if err := s.client.Call(ctx, prefix+"attach", "", attach, &attached); err != nil {
			return nil, fmt.Errorf("attach terminal: %w", err)
		}
		if attached.Protocol != app.NativeTerminalProtocol {
			return nil, fmt.Errorf("terminal protocol %d, expected %d", attached.Protocol, app.NativeTerminalProtocol)
		}
	}
	lifetime, cancel := context.WithCancel(s.ctx)
	v := &nativeTerminalView{
		ctx: lifetime, cancel: cancel, client: s.client, direct: direct, prefix: prefix, params: params,
		queue: make(chan terminalRequest, 128), panes: make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64), stopped: stopped, sentColors: colors,
	}
	v.notify = func() {
		if v.pending.CompareAndSwap(false, true) {
			s.post(func() { v.pending.Store(false) })
		}
	}
	v.report = func(err error) {
		if lifetime.Err() == nil {
			s.post(func() { s.pushErrorToast(err.Error()) })
		}
	}
	return v, nil
}

func (v *nativeTerminalView) start() {
	if v.direct != nil {
		go v.watchDirect()
	} else {
		go v.watch()
	}
	go func() {
		for {
			select {
			case <-v.ctx.Done():
				return
			case cmd := <-v.queue:
				// Coalesce back-to-back resize requests for the same pane during live window drag.
				for cmd.action == "resize" && len(v.queue) > 0 {
					next := <-v.queue
					if next.action == "resize" && next.params.Pane == cmd.params.Pane {
						cmd = next
						continue
					}
					v.execQueued(cmd)
					cmd = next
				}
				v.execQueued(cmd)
			}
		}
	}()
}

func (v *nativeTerminalView) execQueued(cmd terminalRequest) {
	var err error
	if v.direct != nil {
		err = v.direct.Control(cmd.action, cmd.params)
	} else {
		ctx, cancel := context.WithTimeout(v.ctx, 5*time.Second)
		err = v.client.Call(ctx, v.prefix+cmd.action, "", v.params(cmd.params), nil)
		cancel()
	}
	if err != nil && !isIPCNotFound(err) && !isIPCConflict(err) && !errors.Is(err, os.ErrClosed) && v.ctx.Err() == nil {
		v.report(err)
	}
}

func (v *nativeTerminalView) Close() { v.cancel() }

func (v *nativeTerminalView) allExited() bool {
	d := v.display.Load()
	if d == nil || len(d.panes) == 0 {
		return false
	}
	for _, pane := range d.panes {
		if !pane.Ended {
			return false
		}
	}
	return true
}

func (v *nativeTerminalView) send(action string, params app.TerminalControl) bool {
	if v.ctx.Err() != nil {
		return false
	}
	// In-process fast path: input, focus, and split-ratio mutations touch only in-memory
	// locks/channels (zero syscalls), avoiding goroutine hops and queue backpressure.
	if v.direct != nil && (action == "input" || action == "focus" || action == "ratio") {
		err := v.direct.Control(action, params)
		if err != nil && !isIPCNotFound(err) && !isIPCConflict(err) && !errors.Is(err, os.ErrClosed) && v.ctx.Err() == nil {
			if params.Event.Kind != "mouse" {
				v.report(err)
			}
			return false
		}
		return true
	}
	select {
	case <-v.ctx.Done():
		return false
	case v.queue <- terminalRequest{action, params}:
		return true
	default:
		if action != "resize" && action != "colors" && params.Event.Kind != "mouse" {
			v.report(errors.New("terminal input queue is full"))
		}
		return false
	}
}

func (v *nativeTerminalView) watchDirect() {
	var after int64
	for v.ctx.Err() == nil {
		f, err := v.direct.NextFrame(v.ctx, after)
		if err != nil {
			if v.ctx.Err() != nil {
				return
			}
			if errors.Is(err, io.EOF) || isIPCNotFound(err) || isIPCConflict(err) {
				v.stopped()
				v.Close()
				return
			}
			v.report(err)
			v.stopped()
			v.Close()
			return
		}
		if err := v.apply(f); err != nil {
			v.report(err)
			v.stopped()
			v.Close()
			return
		}
		after = f.Sequence
		v.notify()
	}
}

func (v *nativeTerminalView) watch() {
	for v.ctx.Err() == nil {
		var reader terminal.StreamReader
		err := v.client.Subscribe(v.ctx, v.prefix+"stream", v.params(app.TerminalControl{}), func(payload []byte) error {
			f, err := reader.Read(payload)
			if err != nil || f == nil {
				return err
			}
			if err := v.apply(*f); err != nil {
				return err
			}
			v.notify()
			return nil
		})
		if v.ctx.Err() != nil {
			return
		}
		if isIPCNotFound(err) || isIPCConflict(err) {
			v.stopped()
			v.Close()
			return
		}
		var rpcErr *ipc.Error
		if errors.As(err, &rpcErr) && rpcErr.Code == "invalid" {
			v.report(err)
			v.stopped()
			v.Close()
			return
		}
		timer := time.NewTimer(300 * time.Millisecond)
		select {
		case <-v.ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
	}
}

func (v *nativeTerminalView) apply(f terminal.Frame) error {
	prev := v.display.Load()
	next := &terminalDisplay{seq: f.Sequence, active: f.Active, layout: f.Layout, panes: make(map[int]*terminalDisplayPane)}
	if f.BaseSequence != 0 {
		if prev == nil || prev.seq != f.BaseSequence {
			return errors.New("terminal stream frame out of order")
		}
		if f.Layout == nil {
			next.layout = prev.layout
		}
		for k, p := range prev.panes {
			next.panes[k] = p
		}
	}
	for _, patch := range f.Panes {
		p, err := applyTerminalPane(next.panes[patch.ID], patch)
		if err != nil {
			return err
		}
		next.panes[p.ID] = p
	}
	if f.Layout != nil {
		panes := make(map[int]bool)
		var leaves func(*terminal.Layout)
		leaves = func(n *terminal.Layout) {
			if n == nil {
				return
			}
			if n.Pane != 0 {
				panes[n.Pane] = true
				return
			}
			leaves(n.A)
			leaves(n.B)
		}
		leaves(f.Layout)
		for id := range next.panes {
			if !panes[id] {
				delete(next.panes, id)
			}
		}
	}
	v.display.Store(next)
	return nil
}

func applyTerminalPane(old *terminalDisplayPane, patch terminal.PaneFrame) (*terminalDisplayPane, error) {
	n := patch.HistoryEnd - patch.HistoryStart
	if patch.Size.Rows < 1 || patch.Size.Rows > 200 || patch.Size.Cols < 1 || patch.Size.Cols > 500 || n < 0 || n > 16384 {
		return nil, errors.New("invalid terminal frame dimensions")
	}
	p := &terminalDisplayPane{PaneFrame: patch}
	p.Rows = make([]terminal.Row, patch.Size.Rows)
	if old == nil {
		p.epoch = time.Now().UnixNano()
	}
	if old != nil {
		p.epoch, p.assets = old.epoch, old.assets
		p.Placements = old.Placements
		if !patch.ProgramStatusChanged {
			p.ProgramStatuses = old.ProgramStatuses
		}
		copy(p.Rows, old.Rows)
	}
	p.ProgramStatusChanged = false
	for _, row := range patch.Rows {
		if row.Index >= 0 && row.Index < len(p.Rows) {
			p.Rows[row.Index] = row
		}
	}
	var prevHistory terminalHistory
	if old != nil {
		prevHistory = old.paged
		if prevHistory.len() == 0 && len(old.History) > 0 {
			prevHistory = updateTerminalHistory(terminalHistory{}, old.HistoryStart, old.HistoryEnd, old.History)
		}
	}
	p.paged = updateTerminalHistory(prevHistory, patch.HistoryStart, patch.HistoryEnd, patch.History)
	p.History = nil
	if patch.GraphicsChanged {
		p.Placements = patch.Placements
		p.assets = make(map[int64]*ui.Bitmap, len(patch.ImageIDs))
		if old != nil {
			for _, id := range patch.ImageIDs {
				if img, ok := old.assets[id]; ok {
					p.assets[id] = img
				}
			}
		}
		for _, img := range patch.Images {
			if img.Width > 0 && img.Height > 0 && len(img.Pix) == 4*img.Width*img.Height {
				nrgba := &image.NRGBA{
					Pix:    img.Pix,
					Stride: 4 * img.Width,
					Rect:   image.Rect(0, 0, img.Width, img.Height),
				}
				p.assets[img.ID] = ui.NewBitmap(nrgba).Pixelated()
			} else if len(img.Data) > 0 {
				if bitmap, err := ui.DecodeBitmap(img.Data); err == nil {
					p.assets[img.ID] = bitmap.Pixelated()
				}
			}
		}
	}
	p.Images, p.ImageIDs = nil, nil
	return p, nil
}

type terminalPoint struct {
	row int64
	col int
}

type terminalGlyph struct {
	text  string
	attrs terminal.Attr
}

type terminalViewport struct {
	data         *terminalDisplayPane
	offset       int
	preedit      string
	suppress     bool
	focused      bool
	blinkStart   time.Time
	lastCursor   terminal.Cursor
	selecting    bool
	selected     bool
	anchor, end  terminalPoint
	cellW, cellH float32
	sentSize     terminal.Size
	font         ui.Font
	asciiGlyphs  [4][95]*ui.TextLayout
	glyphs       map[terminalGlyph]*ui.TextLayout
	coldGlyphs   map[terminalGlyph]*ui.TextLayout
}

func (s *desktop) nativeTerminal(c *ui.Context, p palette, v *nativeTerminalView, surface terminalSurface) ui.Element {
	v.style = s.prefs.TerminalAppearance.resolve(p)
	root := ui.Column(c).Fill().MinWidth(0).MinHeight(0).Background(v.style.backdrop)
	data := v.display.Load()
	if data == nil || data.layout == nil {
		root.Children(func() {
			ui.Text(c, s.tr("Connecting terminal…")).FontSize(12).TextColor(p.TextMuted).Padding(12)
		})
		return root
	}
	if colors := v.style.defaultColors(); colors != v.sentColors && v.send("colors", app.TerminalControl{Colors: colors}) {
		v.sentColors = colors
	}
	for id := range v.panes {
		if data.panes[id] == nil {
			delete(v.panes, id)
		}
	}
	if data.active != v.active || surface != v.surface {
		v.active, v.focus, v.surface = data.active, data.active, surface
	}
	if surface == terminalSidebar {
		root.Children(func() { s.nativeTerminalPane(c.Key(data.active), p, v, data, data.active, 1) })
		return root
	}
	layout := data.layout
	if v.zoom != 0 {
		if data.panes[v.zoom] != nil {
			layout = &terminal.Layout{Pane: v.zoom}
			if v.focus != 0 {
				v.focus = v.zoom
			}
		} else {
			v.zoom = 0
		}
	}
	root.Children(func() { s.nativeTerminalLayout(c, p, v, data, layout, 1) })
	return root
}

func (s *desktop) nativeTerminalLayout(c *ui.Context, p palette, v *nativeTerminalView, d *terminalDisplay, n *terminal.Layout, weight float32) {
	if n == nil {
		return
	}
	if n.Pane != 0 {
		s.nativeTerminalPane(c.Key(n.Pane), p, v, d, n.Pane, weight)
		return
	}
	k := c.Key(fmt.Sprintf("terminal-split-%d", n.Split))
	var box ui.Element
	if n.Vertical {
		box = ui.Column(k)
	} else {
		box = ui.Row(k)
	}
	box.Grow(weight).Basis(0).AlignItems(ui.Stretch).MinWidth(0).MinHeight(0).Clip().Children(func() {
		ratio := n.Ratio
		if r, ok := v.splitRatios[n.Split]; ok {
			ratio = r
			if math.Abs(r-n.Ratio) < 0.001 {
				delete(v.splitRatios, n.Split)
			}
		}
		s.nativeTerminalLayout(k.Key("a"), p, v, d, n.A, float32(ratio))
		divider := ui.Box(k.Key("divider")).Shrink(0)
		if n.Vertical {
			divider.Height(5).FillWidth().Cursor(ui.CursorResizeRow)
		} else {
			divider.Width(5).FillHeight().Cursor(ui.CursorResizeColumn)
		}
		dx, dy, dragging := divider.Dragged()
		hov := divider.Hovered() || dragging
		divider.Draw(func(pt *ui.Painter, r ui.Rect) {
			pt.Fill(r, v.style.backdrop, 0)
			lineCol := p.BorderSubtle
			thick := float32(1)
			if hov {
				lineCol = p.Accent.Alpha(0.72)
				thick = 2
			}
			if n.Vertical {
				pt.Fill(ui.Rect{X: r.X, Y: r.Y + (r.H-thick)/2, W: r.W, H: thick}, lineCol, thick/2)
			} else {
				pt.Fill(ui.Rect{X: r.X + (r.W-thick)/2, Y: r.Y, W: thick, H: r.H}, lineCol, thick/2)
			}
		})
		if dragging {
			span, delta := box.Bounds().W, dx
			if n.Vertical {
				span, delta = box.Bounds().H, dy
			}
			if span > 5 && delta != 0 {
				next := min(max(ratio+float64(delta/(span-5)), 0.15), 0.85)
				if v.send("ratio", app.TerminalControl{Split: n.Split, Ratio: next}) {
					v.splitRatios[n.Split] = next
				}
			}
		}
		s.nativeTerminalLayout(k.Key("b"), p, v, d, n.B, float32(1-ratio))
	})
}

func (s *desktop) nativeTerminalPane(c *ui.Context, p palette, v *nativeTerminalView, d *terminalDisplay, id int, weight float32) {
	data := d.panes[id]
	if data == nil {
		return
	}
	pane := v.panes[id]
	if pane == nil {
		pane = &terminalViewport{}
		v.panes[id] = pane
	}
	pane.update(data, v.style.font)
	ui.Column(c.Key(fmt.Sprintf("terminal-pane-%d", id))).Basis(0).Grow(weight).MinWidth(0).MinHeight(0).Clip().Children(func() {
		// CLI tabs already have a header. Only identify individual panes when split.
		showPaneControls := v.surface == terminalWorkspace || (v.surface == terminalCLI && len(d.panes) > 1)
		label := ""
		if showPaneControls {
			label = formatTerminalPaneTitle(data.Title)
			if label == "" && v.surface == terminalCLI && len(d.panes) > 1 {
				if s.isZH() {
					label = fmt.Sprintf("窗格 %d", id)
				} else {
					label = fmt.Sprintf("Pane %d", id)
				}
			}
		}
		if data.Ended {
			if label != "" {
				label += " · "
			}
			label += fmt.Sprintf("%s %d", s.tr("Exit"), data.ExitCode)
		}
		paneStatus := terminal.SelectPrimaryProgramStatus(data.ProgramStatuses)
		if label != "" || showPaneControls {
			hdrH := float32(26)
			if v.surface == terminalCLI {
				hdrH = 24
			}
			ui.Row(c.Key("pane-header")).Height(hdrH).FillWidth().Shrink(0).Padding(0, 8).Gap(6).AlignItems(ui.Center).
				Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				if v.surface == terminalCLI && len(d.panes) > 1 {
					dotCol := p.TextSubtle.Alpha(0.55)
					if paneStatus != nil {
						dotCol = resolveProgramStatusVisual(p, *paneStatus).dot
					} else if id == d.active {
						dotCol = p.Accent
					}
					ui.Box(c).Size(5.5, 5.5).Radius(3).Background(dotCol).Shrink(0)
				}
				if label != "" {
					fg := p.TextMuted
					if id == d.active {
						fg = p.Text
					}
					ui.Text(c, label).FontSize(11).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
				}
				if paneStatus != nil {
					s.renderProgramStatusPill(c, p, fmt.Sprintf("pane-osc7501-%d", id), *paneStatus, data.ProgramStatuses, 220)
				}
				if !showPaneControls {
					return
				}
				ui.Spacer(c)
				toolbarIconBtn(c, p, "split-right", s.tr("Split right"), "", kubai.PanelRight(), false, false).
					OnClick(func() { v.zoom = 0; v.send("split", app.TerminalControl{Pane: id}) })
				toolbarIconBtn(c, p, "split-below", s.tr("Split below"), "", kubai.PanelBottom(), false, false).
					OnClick(func() { v.zoom = 0; v.send("split", app.TerminalControl{Pane: id, Vertical: true}) })
				if len(d.panes) > 1 {
					icon, label := kubai.Maximize2(), s.tr("Maximize pane")
					if v.zoom == id {
						icon, label = kubai.Minimize2(), s.tr("Restore panes")
					}
					toolbarIconBtn(c, p, "pane-zoom", label, "", icon, v.zoom == id, false).
						OnClick(func() {
							if v.zoom == id {
								v.zoom = 0
							} else {
								v.zoom = id
							}
							v.focus = id
						})
					toolbarIconBtn(c, p, "pane-close", s.tr("Close pane"), "", kubai.X(), false, false).
						OnClick(func() { v.send("closePane", app.TerminalControl{Pane: id}) })
				}
			})
		}
		cursor := data.Cursor
		box := ui.Box(c.Key("grid")).Grow(1).FillWidth().MinHeight(0).MinWidth(0).Clip().
			Focusable().FocusRing(false).Label(s.tr("Terminal")).
			TextCaret(ui.Rect{X: 5 + float32(cursor.Col)*pane.cellW, Y: 3 + float32(cursor.Row)*pane.cellH, W: 1, H: pane.cellH})
		if v.focus == id {
			box.Focus()
			v.focus = 0
		}
		if focused := box.Focused(); pane.focused != focused {
			pane.focused = focused
			status := "out"
			if focused {
				status = "in"
				pane.blinkStart = c.Now()
				v.send("focus", app.TerminalControl{Pane: id})
			}
			if !data.Ended {
				v.send("input", app.TerminalControl{Pane: id, Event: terminal.Input{Kind: "focus", Text: status}})
			}
		}
		box.HandleInput(func(ev ui.InputEvent) bool { return pane.input(v, c.Services(), ev) })
		box.Draw(func(draw *ui.Painter, bounds ui.Rect) { pane.paint(v, p, draw, bounds) })
	})
}

func (p *terminalViewport) update(data *terminalDisplayPane, font ui.Font) {
	old := p.data
	if old == nil || old.epoch != data.epoch {
		p.sentSize = terminal.Size{}
		p.offset, p.selected, p.selecting = 0, false, false
	} else if old != data {
		if old.Alternate != data.Alternate {
			p.offset, p.selected, p.selecting = 0, false, false
		} else if !data.Alternate && old.Size.Cols != data.Size.Cols {
			if p.offset > 0 {
				top := old.rowAt(old.historyRows() - p.offset)
				index, _, ok := data.reflowPoint(old, terminalPoint{top.ID, 0})
				if !ok {
					index = 0 // This part of history expired during reflow.
				}
				p.offset = data.historyRows() - index
			}
			if p.selected || p.selecting {
				_, a, foundA := data.reflowPoint(old, p.anchor)
				_, b, foundB := data.reflowPoint(old, p.end)
				if foundA && foundB {
					p.anchor, p.end = a, b
				} else {
					p.selected, p.selecting = false, false
				}
			}
		} else if p.offset > 0 {
			p.offset += int(data.HistoryEnd - old.HistoryEnd)
		}
	}
	p.offset = min(max(p.offset, 0), data.historyRows())
	p.data = data
	if p.font.Family != font.Family || p.font.Size != font.Size {
		p.font = font
		w, h := ui.ShapeText("00000000", p.font, 0).Size()
		p.cellW, p.cellH = max(w/8, 1), max(h+1, font.Size+1)
		p.asciiGlyphs = [4][95]*ui.TextLayout{}
		p.glyphs = make(map[terminalGlyph]*ui.TextLayout, 256)
		p.coldGlyphs = nil
	}
}

func (p *terminalDisplayPane) historyRows() int {
	if p.Alternate {
		return 0
	}
	if n := p.paged.len(); n > 0 {
		return n
	}
	return len(p.History)
}

func (p *terminalDisplayPane) historyAt(index int) terminal.Row {
	if p.paged.len() > 0 {
		return p.paged.at(index)
	}
	return p.History[index]
}

func (p *terminalDisplayPane) rowAt(index int) terminal.Row {
	if n := p.historyRows(); index >= n {
		return p.Rows[index-n]
	}
	return p.historyAt(index)
}

func (p *terminalDisplayPane) findRow(id int64) int {
	n := p.historyRows()
	for i := range p.Rows {
		if p.Rows[i].ID == id {
			return n + i
		}
	}
	if n == 0 {
		return -1
	}
	// Binary search monotonic history IDs (O(log N) in normal non-reflowed scrollback).
	lo, hi := 0, n
	for lo < hi {
		mid := int(uint(lo+hi) >> 1)
		midID := p.historyAt(mid).ID
		if midID < id {
			lo = mid + 1
		} else if midID > id {
			hi = mid
		} else {
			return mid
		}
	}
	// If narrowing reflow inserted non-monotonic continuation IDs, build a lazy index once.
	if !p.paged.monotonic || p.paged.len() == 0 {
		p.indexOnce.Do(func() {
			idx := make(map[int64]int, n)
			for i := range n {
				idx[p.historyAt(i).ID] = i
			}
			p.rowIndex = idx
		})
		if pos, ok := p.rowIndex[id]; ok {
			return pos
		}
	}
	return -1
}

func rowWrapWidth(row terminal.Row, cols int) int {
	if row.WrapWidth > 0 {
		return min(row.WrapWidth, cols)
	}
	return cols
}

// Count each glyph once, even when it occupied two cells on one side of a resize.
func glyphColumn(row terminal.Row, col int, toCells bool) int {
	n := col
	for _, r := range row.Runs {
		if r.Col >= col {
			break
		}
		if r.Width == 2 && r.Text != "" && (len(r.Text) != 2 || r.Text[0] >= 0x80) {
			if toCells {
				n++
				col++
			} else {
				n--
			}
		}
	}
	return n
}

func (p *terminalDisplayPane) reflowPoint(old *terminalDisplayPane, at terminalPoint) (int, terminalPoint, bool) {
	i := old.findRow(at.row)
	if i < 0 {
		return 0, terminalPoint{}, false
	}
	row := old.rowAt(i)
	n := glyphColumn(row, min(at.col, rowWrapWidth(row, old.Size.Cols)-1), false)
	for i > 0 && old.rowAt(i-1).Wrapped {
		i--
		row = old.rowAt(i)
		n += glyphColumn(row, rowWrapWidth(row, old.Size.Cols), false)
	}
	i = p.findRow(row.ID)
	if i < 0 {
		return 0, terminalPoint{}, false
	}
	for {
		row = p.rowAt(i)
		width := rowWrapWidth(row, p.Size.Cols)
		glyphs := glyphColumn(row, width, false)
		if n < glyphs || !row.Wrapped || i+1 == p.historyRows()+len(p.Rows) {
			return i, terminalPoint{row.ID, min(glyphColumn(row, n, true), width-1)}, true
		}
		n -= glyphs
		i++
	}
}

func (p *terminalViewport) visibleRows() []terminal.Row {
	d := p.data
	histLen := d.historyRows()
	n := min(p.offset, histLen)
	if n <= 0 {
		return d.Rows
	}
	res := make([]terminal.Row, 0, len(d.Rows))
	start := histLen - n
	end := min(start+len(d.Rows), histLen)
	for i := start; i < end; i++ {
		res = append(res, d.historyAt(i))
	}
	return append(res, d.Rows[:len(d.Rows)-len(res)]...)
}

func (p *terminalViewport) shapeGlyph(txt string, attrs terminal.Attr) *ui.TextLayout {
	font := p.font
	if attrs&terminal.Bold != 0 {
		font.Weight = 700
	}
	font.Italic = attrs&terminal.Italic != 0
	return ui.ShapeText(txt, font, 0)
}

func (p *terminalViewport) rotateGlyphCache() {
	if p.coldGlyphs == nil {
		p.coldGlyphs = p.glyphs
		p.glyphs = make(map[terminalGlyph]*ui.TextLayout, 256)
		return
	}
	clear(p.coldGlyphs)
	p.coldGlyphs, p.glyphs = p.glyphs, p.coldGlyphs
}

func (p *terminalViewport) glyph(txt string, attrs terminal.Attr) *ui.TextLayout {
	if len(txt) == 1 {
		b := txt[0]
		if b >= 0x20 && b <= 0x7e {
			variant := 0
			if attrs&terminal.Bold != 0 {
				variant |= 1
			}
			if attrs&terminal.Italic != 0 {
				variant |= 2
			}
			if shaped := p.asciiGlyphs[variant][b-0x20]; shaped != nil {
				return shaped
			}
			shaped := p.shapeGlyph(txt, attrs)
			p.asciiGlyphs[variant][b-0x20] = shaped
			return shaped
		}
	}
	key := terminalGlyph{txt, attrs & (terminal.Bold | terminal.Italic)}
	if shaped := p.glyphs[key]; shaped != nil {
		return shaped
	}
	if shaped := p.coldGlyphs[key]; shaped != nil {
		if len(p.glyphs) >= 2048 {
			p.rotateGlyphCache()
		}
		p.glyphs[key] = shaped
		return shaped
	}
	if p.glyphs == nil {
		p.glyphs = make(map[terminalGlyph]*ui.TextLayout, 256)
	} else if len(p.glyphs) >= 2048 {
		p.rotateGlyphCache()
	}
	shaped := p.shapeGlyph(txt, attrs)
	p.glyphs[key] = shaped
	return shaped
}

var ansiColors = [...]uint32{
	0x24262b, 0xd65057, 0x4daa64, 0xd1a54a, 0x5987dc, 0xb972d1, 0x49aabf, 0xd6d8db,
	0x747984, 0xff7279, 0x6ad27d, 0xffcd68, 0x7eabff, 0xdd92fb, 0x66d0e6, 0xffffff,
}

func (s *terminalStyle) color(color terminal.Color, def ui.Color) ui.Color {
	if r, g, b, ok := color.RGB(); ok {
		return ui.RGB(r, g, b)
	}
	if i, ok := color.Indexed(); ok {
		switch {
		case i < 16:
			return s.ansi[i]
		case i < 232:
			n := i - 16
			level := func(x int) uint8 {
				if x == 0 {
					return 0
				}
				return uint8(55 + 40*x)
			}
			return ui.RGB(level(n/36), level(n/6%6), level(n%6))
		default:
			x := uint8(8 + 10*(i-232))
			return ui.RGB(x, x, x)
		}
	}
	return def
}

func (p *terminalViewport) paint(v *nativeTerminalView, theme palette, paint *ui.Painter, bounds ui.Rect) {
	w, h := p.cellW, p.cellH
	scale := paint.Scale()
	size := terminal.Size{
		Cols: min(max(int((bounds.W-10)/w), 1), 500), Rows: min(max(int((bounds.H-6)/h), 1), 200),
		CellWidth: int(math.Round(float64(w * scale))), CellHeight: int(math.Round(float64(h * scale))),
	}
	if size != p.sentSize && bounds.W > 0 && bounds.H > 0 {
		if v.send("resize", app.TerminalControl{Pane: p.data.ID, Size: size}) {
			p.sentSize = size
		}
	}
	x0, y0 := bounds.X+5, bounds.Y+3
	rows := p.visibleRows()
	selection := p.selectionRange()
	top := p.data.historyRows() - p.offset
	cellRect := func(row, col, span int) ui.Rect {
		return ui.Rect{X: x0 + float32(col)*w, Y: y0 + float32(row)*h, W: float32(span) * w, H: h}
	}
	style := &v.style
	var promptRows []bool
	var promptTint ui.Color
	if v.codexCLI && p.data.ID == 1 {
		// The CLI launches in pane 1. Additional panes run the user's shell.
		promptTint = style.codexPromptTint()
		promptRows = p.data.codexHistoryPrompts(rows, top)
	}
	paint.Clip(bounds, 0, func() {
		for i, row := range rows {
			for _, run := range row.Runs {
				bg := run.Style.Background
				if run.Style.Attr&terminal.Inverse != 0 {
					paint.Fill(cellRect(i, run.Col, run.Width), style.color(run.Style.Foreground, style.foreground), 0)
				} else if bg != 0 {
					fill := style.color(bg, style.background)
					if promptRows != nil && promptRows[i] {
						fill = promptTint
					}
					paint.Fill(cellRect(i, run.Col, run.Width), fill, 0)
				}
			}
		}
		p.paintImages(paint, rows, x0, y0, true)
		for i, row := range rows {
			if start, end := selection.span(top+i, p.data.Size.Cols); end > start {
				paint.Fill(cellRect(i, start, end-start), theme.Accent.Alpha(0.24), 0)
			}
			for _, run := range row.Runs {
				attr := run.Style.Attr
				if run.Text == "" || attr&terminal.Invisible != 0 {
					continue
				}
				r := cellRect(i, run.Col, run.Width)
				fg := style.color(run.Style.Foreground, style.foreground)
				if promptRows != nil && promptRows[i] && isCodexFallbackText(run.Style) {
					fg = style.foreground
				}
				if attr&terminal.Inverse != 0 {
					fg = style.color(run.Style.Background, style.background)
				}
				if attr&terminal.Faint != 0 {
					fg = fg.Alpha(0.58)
				}
				if !paintBoxOrBlock(paint, r, run.Text, fg) {
					layout := p.glyph(run.Text, attr)
					advance, lineH := layout.Size()
					y := r.Y + max((r.H-lineH)/2, 0)
					if advance > r.W+0.5 {
						paint.Clip(r, 0, func() { paint.TextLayout(layout, r.X, y, fg) })
					} else {
						paint.TextLayout(layout, r.X, y, fg)
					}
				}
				if attr&terminal.Underline != 0 {
					paint.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 2, W: r.W, H: 1}, fg, 0)
				}
				if attr&terminal.Strike != 0 {
					paint.Fill(ui.Rect{X: r.X, Y: r.Y + r.H*0.5, W: r.W, H: 1}, fg, 0)
				}
			}
		}
		p.paintImages(paint, rows, x0, y0, false)
		if cursor := p.data.Cursor; p.offset == 0 && cursor.Visible && !p.data.Ended && p.focused {
			now := paint.Now()
			if p.blinkStart.IsZero() || p.lastCursor != cursor {
				p.blinkStart = now
				p.lastCursor = cursor
			}
			cursorOn := true
			reduceMotion := theme.ReduceMotion || paint.Preferences().ReduceMotion
			if !reduceMotion && p.preedit == "" {
				phase := now.Sub(p.blinkStart)
				if phase < 0 {
					phase = 0
					p.blinkStart = now
				}
				cursorOn = (phase/terminalCursorBlinkInterval)%2 == 0
				paint.After(terminalCursorBlinkInterval - phase%terminalCursorBlinkInterval)
			}
			cell := cellRect(cursor.Row, cursor.Col, 1)
			if cursorOn {
				r, ink := style.cursorMark(cell, cursor.Shape)
				paint.Fill(r, ink, 0)
				if ink.A > 0 && style.shape(cursor.Shape) == cursorBlock && cursor.Row >= 0 && cursor.Row < len(rows) {
					p.paintCursorText(paint, cell, rows[cursor.Row], cursor.Col, ink)
				}
			}
			if p.preedit != "" {
				paint.TextLayout(p.glyph(p.preedit, terminal.Underline), cell.X, cell.Y, style.foreground)
			}
		}
	})
}

// Redraw just the glyph under a block so that a solid cursor can be used
// while editing text. Clipping also preserves the rest of a wide glyph or run.
func (p *terminalViewport) paintCursorText(paint *ui.Painter, cell ui.Rect, row terminal.Row, col int, ink ui.Color) {
	for _, run := range row.Runs {
		if col < run.Col || col >= run.Col+run.Width || run.Text == "" || run.Style.Attr&terminal.Invisible != 0 {
			continue
		}
		glyph := p.glyph(run.Text, run.Style.Attr)
		_, h := glyph.Size()
		x := cell.X - float32(col-run.Col)*p.cellW
		y := cell.Y + max((cell.H-h)/2, 0)
		text := ui.RGB(0, 0, 0)
		if relativeLuminance(ink) < 0.179 {
			text = ui.RGB(255, 255, 255)
		}
		text.A = ink.A
		paint.Clip(cell, 0, func() { paint.TextLayout(glyph, x, y, text) })
		return
	}
}

func (p *terminalViewport) paintImages(paint *ui.Painter, rows []terminal.Row, x0, y0 float32, below bool) {
	if len(p.data.Placements) == 0 {
		return
	}
	for _, place := range p.data.Placements {
		if (place.Z < 0) != below {
			continue
		}
		row, found := 0, false
		for i, r := range rows {
			if r.ID == place.RowID {
				row, found = i, true
				break
			}
		}
		if !found && !p.data.Alternate {
			// An image can start just above the current history viewport.
			top := p.data.historyRows() - p.offset
			minimum := max(0, top-max(place.Rows, int(float32(place.Height)/p.cellH)+2))
			for i := top - 1; i >= minimum; i-- {
				if p.data.historyAt(i).ID == place.RowID {
					row, found = i-top, true
					break
				}
			}
		}
		if !found {
			continue
		}
		img := p.data.assets[place.ImageID]
		if img == nil {
			continue
		}
		sx := p.cellW / float32(max(p.data.Size.CellWidth, 1))
		sy := p.cellH / float32(max(p.data.Size.CellHeight, 1))
		if p.data.Size.CellWidth == 0 {
			sx = 1
		}
		if p.data.Size.CellHeight == 0 {
			sy = 1
		}
		w, h := float32(place.Width)*sx, float32(place.Height)*sy
		if place.Cols > 0 {
			w = float32(place.Cols) * p.cellW
		}
		if place.Rows > 0 {
			h = float32(place.Rows) * p.cellH
		}
		dst := ui.Rect{X: x0 + float32(place.Col)*p.cellW + float32(place.X)*sx,
			Y: y0 + float32(row)*p.cellH + float32(place.Y)*sy, W: w, H: h}
		src := ui.Rect{X: float32(place.SourceX), Y: float32(place.SourceY), W: float32(place.SourceWidth), H: float32(place.SourceHeight)}
		paint.ImageRegion(img, src, dst, ui.ImageOptions{})
	}
}

type terminalSelection struct {
	first, last, from, to int
	valid                 bool
}

func (p *terminalViewport) selectionRange() terminalSelection {
	if !p.selected {
		return terminalSelection{}
	}
	a, b := p.data.findRow(p.anchor.row), p.data.findRow(p.end.row)
	if a < 0 || b < 0 {
		return terminalSelection{}
	}
	lo, hi := p.anchor.col, p.end.col
	if a > b || a == b && lo > hi {
		a, b, lo, hi = b, a, hi, lo
	}
	return terminalSelection{a, b, lo, hi + 1, true}
}

func (s terminalSelection) span(index, width int) (int, int) {
	if !s.valid || index < s.first || index > s.last {
		return 0, 0
	}
	lo, hi := 0, width
	if index == s.first {
		lo = min(s.from, width)
	}
	if index == s.last {
		hi = min(s.to, width)
	}
	return lo, hi
}

func (p *terminalViewport) copyText() string {
	selection := p.selectionRange()
	if !selection.valid {
		return ""
	}
	var text strings.Builder
	for i := selection.first; i <= selection.last; i++ {
		row := p.data.rowAt(i)
		from, to := selection.span(i, rowWrapWidth(row, p.data.Size.Cols))
		var line strings.Builder
		at := from
		for _, r := range row.Runs {
			a, b := max(from, r.Col), min(to, r.Col+r.Width)
			if a >= b {
				continue
			}
			if a > at {
				line.WriteString(strings.Repeat(" ", a-at))
			}
			switch {
			case r.Text == "":
				line.WriteString(strings.Repeat(" ", b-a))
			case len(r.Text) == r.Width && r.Text[0] < 0x80:
				line.WriteString(r.Text[a-r.Col : b-r.Col])
			default:
				line.WriteString(r.Text)
			}
			at = b
		}
		if row.Wrapped {
			text.WriteString(line.String())
			if at < to {
				text.WriteString(strings.Repeat(" ", to-at))
			}
		} else {
			text.WriteString(strings.TrimRight(line.String(), " "))
			if i < selection.last {
				text.WriteByte('\n')
			}
		}
	}
	return text.String()
}

func nativeModifiers(mods ui.Modifiers) (out terminal.Modifiers) {
	if mods&ui.Shift != 0 {
		out |= terminal.Shift
	}
	if mods&ui.Alt != 0 {
		out |= terminal.Alt
	}
	if mods&ui.Ctrl != 0 {
		out |= terminal.Control
	}
	if mods&ui.Super != 0 {
		out |= terminal.Super
	}
	return out
}

var nativeSpecialKeys = map[ui.Key]string{
	ui.KeyEnter: "Enter", ui.KeyEscape: "Escape", ui.KeyBackspace: "Backspace", ui.KeyTab: "Tab",
	ui.KeyDelete: "Delete", ui.KeyInsert: "Insert", ui.KeyHome: "Home", ui.KeyEnd: "End",
	ui.KeyPageUp: "PageUp", ui.KeyPageDown: "PageDown",
	ui.KeyLeft: "ArrowLeft", ui.KeyRight: "ArrowRight", ui.KeyUp: "ArrowUp", ui.KeyDown: "ArrowDown",
}

func nativeTerminalKey(k ui.Key, shift bool) (string, bool) {
	if name := nativeSpecialKeys[k]; name != "" {
		return name, false
	}
	if k >= ui.KeyF1 && k <= ui.KeyF12 {
		return fmt.Sprintf("F%d", k-ui.KeyF1+1), false
	}
	if k >= ui.KeyA && k <= ui.KeyZ {
		base := 'a'
		if shift {
			base = 'A'
		}
		return string(base + rune(k-ui.KeyA)), true
	}
	if k >= ui.Key0 && k <= ui.Key9 {
		chars := "0123456789"
		if shift {
			chars = ")!@#$%^&*("
		}
		i := int(k - ui.Key0)
		return chars[i : i+1], true
	}
	if k == ui.KeySpace {
		return " ", true
	}
	if k >= ui.KeyMinus && k <= ui.KeyBackquote {
		chars := "-=,./;'[]\\`"
		if shift {
			chars = "_+<>?:\"{}|~"
		}
		i := int(k - ui.KeyMinus)
		return chars[i : i+1], true
	}
	return "", false
}

func (p *terminalViewport) input(v *nativeTerminalView, services ui.Services, ev ui.InputEvent) bool {
	emit := func(in terminal.Input) {
		if !p.data.Ended {
			if in.Kind == "text" || in.Kind == "key" || in.Kind == "paste" {
				p.blinkStart = time.Time{}
			}
			v.send("input", app.TerminalControl{Pane: p.data.ID, Event: in})
		}
	}
	copySelection := func() {
		if txt := p.copyText(); txt != "" {
			services.WriteClipboard(txt)
		}
	}
	paste := func() {
		if txt := services.ReadClipboard(); txt != "" {
			p.offset, p.selected = 0, false
			emit(terminal.Input{Kind: "paste", Text: txt})
		}
	}
	switch ev.Kind {
	case ui.InputCommand:
		switch ev.Text {
		case "copy":
			copySelection()
		case "paste", "pasteAndMatchStyle":
			paste()
		case "selectAll":
			if n := p.data.historyRows() + len(p.data.Rows); n > 0 {
				p.anchor = terminalPoint{p.data.rowAt(0).ID, 0}
				p.end = terminalPoint{p.data.rowAt(n - 1).ID, p.data.Size.Cols - 1}
				p.selected = true
			}
		default:
			return false
		}
		return true
	case ui.InputText:
		p.preedit = ""
		if !p.suppress && ev.Text != "" {
			p.offset, p.selected = 0, false
			emit(terminal.Input{Kind: "text", Text: ev.Text})
		}
		p.suppress = false
		return true
	case ui.InputCompose:
		p.preedit, p.suppress = ev.Text, false
		return true
	case ui.InputKeyUp:
		p.suppress = false
		return false
	case ui.InputKeyDown:
		p.suppress = false
		shortcut := ui.Ctrl | ui.Shift
		if runtime.GOOS == "darwin" {
			shortcut = ui.Super
		}
		if ev.Mods == shortcut {
			switch ev.Key {
			case ui.KeyC:
				copySelection()
				p.suppress = true
				return true
			case ui.KeyV:
				paste()
				p.suppress = true
				return true
			}
		}
		if ev.Mods&ui.Super != 0 || p.preedit != "" {
			return false
		}
		if ev.Mods == ui.Shift && (ev.Key == ui.KeyPageUp || ev.Key == ui.KeyPageDown) {
			delta := p.data.Size.Rows
			if ev.Key == ui.KeyPageDown {
				delta = -delta
			}
			p.offset = min(max(p.offset+delta, 0), p.data.historyRows())
			return true
		}
		name, printable := nativeTerminalKey(ev.Key, ev.Mods&ui.Shift != 0)
		if name == "" {
			return false
		}
		meta := ev.Mods & (ui.Ctrl | ui.Alt)
		if printable && (meta == 0 || runtime.GOOS == "darwin" && meta == ui.Alt || runtime.GOOS == "windows" && meta == ui.Ctrl|ui.Alt) {
			return true // The committed text follows from the platform input method.
		}
		p.offset, p.selected, p.suppress = 0, false, true
		emit(terminal.Input{Kind: "key", Key: name, Mods: nativeModifiers(ev.Mods)})
		return true
	}
	visible := p.visibleRows()
	if len(visible) == 0 {
		return false
	}
	col := min(max(int((ev.X-5)/p.cellW), 0), p.data.Size.Cols-1)
	row := min(max(int((ev.Y-3)/p.cellH), 0), len(visible)-1)
	point := terminalPoint{visible[row].ID, col}
	if p.offset == 0 && p.data.MouseTracking && ev.Mods&ui.Shift == 0 && !p.selecting {
		var kind string
		button := 3
		switch ev.Button {
		case 0:
			button = 0
		case 1:
			button = 2
		case 2:
			button = 1
		}
		switch ev.Kind {
		case ui.InputPointerDown:
			kind = "down"
		case ui.InputPointerUp:
			kind = "up"
		case ui.InputPointerMove:
			kind = "move"
		case ui.InputScroll:
			kind, button = "wheel", 64
			if ev.DY > 0 {
				button = 65
			}
		}
		if kind != "" {
			emit(terminal.Input{Kind: "mouse", Mouse: terminal.Mouse{
				Kind: kind, Button: button, Col: col, Row: row, Mods: nativeModifiers(ev.Mods),
			}})
			return ev.Kind != ui.InputPointerMove
		}
	}
	switch ev.Kind {
	case ui.InputPointerDown:
		if ev.Button != 0 {
			return false
		}
		p.anchor, p.end, p.selecting, p.selected = point, point, true, ev.Clicks > 1
		return true
	case ui.InputPointerMove:
		if p.selecting {
			p.end, p.selected = point, point != p.anchor
			return true
		}
	case ui.InputPointerUp:
		if p.selecting {
			p.selecting = false
			if ev.Canceled {
				p.selected = false
			}
			return true
		}
	case ui.InputScroll:
		if !p.data.Alternate && ev.DY != 0 {
			lines := max(int(math.Abs(float64(ev.DY))/float64(p.cellH)), 1)
			if ev.DY > 0 {
				lines = -lines
			}
			p.offset = min(max(p.offset+lines, 0), p.data.historyRows())
			return true
		}
	}
	return false
}
