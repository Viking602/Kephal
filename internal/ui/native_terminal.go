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

	mygostyle "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
	"kephal/internal/tern"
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
	notify       func()
	onMetaChange func()
	metaDigest   string
	report       func(error)
	stopped func()
	queue   chan terminalRequest
	pending atomic.Bool
	display atomic.Pointer[terminalDisplay]

	panes       map[int]*terminalViewport
	splitRatios map[int]float64
	zoom        int
	active      int
	focus       int
	focusSeq    uint64
	surface     terminalSurface
	style       terminalStyle
	sentColors  terminal.DefaultColors
	codexCLI    bool

	rev      *ui.Signal[uint64]
	zoomSig  *ui.Signal[int]
	ratioRev *ui.Signal[uint64]
}

func (v *nativeTerminalView) rxInit() (*ui.Signal[uint64], *ui.Signal[int], *ui.Signal[uint64]) {
	if v.rev == nil {
		v.rev = ui.NewSignal[uint64](0)
	}
	if v.zoomSig == nil {
		v.zoomSig = ui.NewSignal(v.zoom)
	}
	if v.ratioRev == nil {
		v.ratioRev = ui.NewSignal[uint64](0)
	}
	return v.rev, v.zoomSig, v.ratioRev
}

func (v *nativeTerminalView) bumpRev() {
	if v == nil {
		return
	}
	rev, zoomSig, _ := v.rxInit()
	if v.zoom != 0 {
		d := v.display.Load()
		if d == nil || len(d.panes) <= 1 || d.panes[v.zoom] == nil {
			v.zoom = 0
			zoomSig.Set(0)
		}
	}
	bumpU64(rev)
	if v.onMetaChange != nil {
		if digest := v.computeMetaDigest(); digest != v.metaDigest {
			v.metaDigest = digest
			v.onMetaChange()
		}
	}
}

func (v *nativeTerminalView) computeMetaDigest() string {
	d := v.display.Load()
	if d == nil {
		return ""
	}
	var title, cwd, loc, target string
	var ended bool
	if pane := d.panes[d.active]; pane != nil {
		title = pane.Title
		cwd = pane.Cwd
		loc = pane.Location
		target = pane.RemoteTarget
		ended = pane.Ended
	}
	allStatuses := v.liveProgramStatuses()
	statusPart := ""
	if ps := terminal.SelectPrimaryProgramStatus(allStatuses); ps != nil {
		pct := -1
		if ps.Progress != nil {
			pct = *ps.Progress
		}
		statusPart = fmt.Sprintf("%s|%s|%s|%s|%s|%d|%d", ps.ID, ps.State, ps.Kind, ps.Title, ps.Message, pct, len(allStatuses))
	}
	return fmt.Sprintf("%d|%d|%t|%s|%s|%s|%s|%s", d.active, len(d.panes), ended, title, cwd, loc, target, statusPart)
}

func (v *nativeTerminalView) setZoom(z int) {
	if v == nil {
		return
	}
	v.zoom = z
	rev, zoomSig, _ := v.rxInit()
	zoomSig.Set(z)
	bumpU64(rev)
}

type terminalSurface int

const (
	terminalWorkspace terminalSurface = iota
	terminalSidebar
	terminalCLI
)

const terminalCursorBlinkInterval = 530 * time.Millisecond

func isTerminalPathTitle(title string) bool {
	title = strings.TrimSpace(title)
	if title == "" {
		return false
	}
	homePath := title == "~" || strings.HasPrefix(title, "~/") || strings.HasPrefix(title, `~\`)
	return isAbsolutePath(title) || homePath
}

func isBareShellTitle(title string) bool {
	s := strings.ToLower(strings.TrimSpace(title))
	s = strings.TrimPrefix(s, "-")
	switch s {
	case "sh", "bash", "zsh", "fish", "ash", "dash", "ksh", "csh", "tcsh", "nu", "pwsh", "powershell", "cmd", "cmd.exe":
		return true
	default:
		return false
	}
}

func formatTerminalPaneTitle(raw string) string {
	title := strings.TrimSpace(raw)
	if title == "" {
		return ""
	}
	if isTerminalPathTitle(title) || isBareShellTitle(title) {
		return ""
	}
	return title
}

func (v *nativeTerminalView) activePaneFrame() *terminalDisplayPane {
	if v == nil {
		return nil
	}
	d := v.display.Load()
	if d == nil {
		return nil
	}
	return d.panes[d.active]
}

func (v *nativeTerminalView) liveRawTitle() string {
	if pane := v.activePaneFrame(); pane != nil {
		return strings.TrimSpace(pane.Title)
	}
	return ""
}

// liveTitle returns the active pane's current OSC terminal title when it is a
// meaningful session/host/process title (ignoring bare filesystem paths and bare
// shell executable names), or "" when none is set.
func (v *nativeTerminalView) liveTitle() string {
	if pane := v.activePaneFrame(); pane != nil {
		return formatTerminalPaneTitle(pane.Title)
	}
	return ""
}

func (v *nativeTerminalView) liveCwd() string {
	if pane := v.activePaneFrame(); pane != nil {
		return strings.TrimSpace(pane.Cwd)
	}
	return ""
}

func (v *nativeTerminalView) liveLocation() string {
	if pane := v.activePaneFrame(); pane != nil {
		return strings.TrimSpace(pane.Location)
	}
	return ""
}

func (v *nativeTerminalView) liveRemoteTarget() string {
	if pane := v.activePaneFrame(); pane != nil {
		return strings.TrimSpace(pane.RemoteTarget)
	}
	return ""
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
	if v == nil {
		return false
	}
	_, zoomSig, _ := v.rxInit()
	zoom := zoomSig.Get()
	d := v.display.Load()
	return zoom != 0 && d != nil && len(d.panes) > 1 && d.panes[zoom] != nil
}

func (v *nativeTerminalView) setFocusTarget(id int) {
	if v == nil || id == 0 {
		return
	}
	v.focus = id
	v.focusSeq++
}

func (v *nativeTerminalView) hasFocusedPane() bool {
	if v == nil {
		return false
	}
	for _, pane := range v.panes {
		if pane != nil && pane.focused {
			return true
		}
	}
	return false
}

func (v *nativeTerminalView) requestFocusActive() {
	if v == nil {
		return
	}
	d := v.display.Load()
	if d == nil {
		return
	}
	target := d.active
	if v.zoom != 0 && d.panes[v.zoom] != nil {
		target = v.zoom
	}
	if target == 0 {
		return
	}
	v.setFocusTarget(target)
	v.bumpRev()
}

func (v *nativeTerminalView) sendKeyToActive(key string, mods terminal.Modifiers) bool {
	if v == nil || key == "" {
		return false
	}
	d := v.display.Load()
	if d == nil {
		return false
	}
	target := d.active
	if v.zoom != 0 && d.panes[v.zoom] != nil {
		target = v.zoom
	}
	if target == 0 {
		return false
	}
	data := d.panes[target]
	if data == nil || data.Ended {
		return false
	}
	if pane := v.panes[target]; pane != nil {
		pane.offset, pane.selected, pane.blinkStart = 0, false, time.Time{}
	}
	return v.send("input", app.TerminalControl{
		Pane:  target,
		Event: terminal.Input{Kind: "key", Key: key, Mods: mods},
	})
}

func (s *desktop) isTerminalInputBlocked() bool {
	rx := s.rxInit()
	wrx := s.wbRx()
	_ = rx.workbenchRev.Get()
	if rx.browserFullTabID.Get() != 0 ||
		rx.settings.Get() || rx.paletteOpen.Get() || rx.pickerOpen.Get() ||
		rx.needsConfirm.Get() || rx.handoffOpen.Get() || rx.reviewOpen.Get() || rx.imageViewerOpen.Get() ||
		rx.narrowSidebarDrawerOpen.Get() || rx.railProjectFlyoutID.Get() != "" ||
		rx.filterMenuOpen.Get() || rx.quotaPopOpen.Get() || rx.statsPopOpen.Get() ||
		wrx.cliProjMenuOpen.Get() || wrx.cliAgentMenuOpen.Get() ||
		wrx.cliHostMenuOpen.Get() || wrx.cliShellMenuOpen.Get() ||
		s.workbench.cliProjMenuOpen || s.workbench.cliAgentMenuOpen ||
		s.workbench.cliHostMenuOpen || s.workbench.cliShellMenuOpen || s.workbench.topBranchMenuOpen {
		return true
	}
	if rx.cliMode.Get() {
		return false
	}
	return rx.contextPopOpen.Get() || rx.contextWindowOptionsOpen.Get() ||
		rx.modelPopOpen.Get() || rx.effortPopOpen.Get() || rx.speedPopOpen.Get() ||
		rx.composerPermMenuOpen.Get() || rx.composerSpeedMenu.Get() || rx.quickSpeedMenuOpen.Get() ||
		rx.modeMenuOpen.Get() || rx.modelPermMenuOpen.Get() ||
		rx.newModelPopOpen.Get() || rx.newEffortPopOpen.Get() || rx.newSpeedPopOpen.Get() ||
		rx.newProjectMenuOpen.Get() || rx.newWorkspaceMenuOpen.Get() || rx.newPermMenuOpen.Get()
}

func (s *desktop) isTerminalInputBlockedPeek() bool {
	return ui.Untrack(s.isTerminalInputBlocked)
}

func (s *desktop) canEscapeCancelActiveChatRun() bool {
	rx := s.rxInit()
	if rx.cliMode.Peek() || rx.workbenchMode.Peek() != workbenchSessions || rx.composingNew.Peek() || rx.wsExpanded.Peek() {
		return false
	}
	if s.isTerminalInputBlockedPeek() {
		return false
	}
	t, found := s.current()
	if !found {
		return false
	}
	activeRun, hasActive := s.active(t.ID)
	return hasActive && (activeRun.State == domain.Running || activeRun.State == domain.Dispatching)
}

func (s *desktop) splitActiveShouldFocus(v *nativeTerminalView, surface terminalSurface) bool {
	if s.isTerminalInputBlockedPeek() {
		return false
	}
	if surface == terminalCLI {
		return true
	}
	// Do not silently steal focus into a side workspace terminal while a chat agent is
	// actively running; once the user explicitly focuses the terminal, all keys including
	// Escape go straight to the terminal.
	return !s.canEscapeCancelActiveChatRun()
}

func (v *nativeTerminalView) splitActive(vertical bool) bool {
	if v == nil {
		return false
	}
	d := v.display.Load()
	if d == nil || d.active == 0 {
		return false
	}
	v.setZoom(0)
	v.setFocusTarget(d.active)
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
		v.setZoom(0)
	} else {
		v.setZoom(d.active)
	}
	v.setFocusTarget(d.active)
	v.bumpRev()
	return true
}

func (s *desktop) attachNativeTerminal(ctx context.Context, prefix string, colors terminal.DefaultColors,
	params func(app.TerminalControl) any, stopped func()) (*nativeTerminalView, error) {
	ctx, finishAttach := context.WithTimeout(ctx, 10*time.Second)
	defer finishAttach()
	var direct *app.DirectTerminal
	attach := params(app.TerminalControl{Protocol: app.NativeTerminalProtocol, Colors: colors})
	var attached app.TerminalAttachment
	if err := s.client.Call(ctx, prefix+"attach", "", attach, &attached); err != nil {
		return nil, fmt.Errorf("attach terminal: %w", err)
	}
	if attached.Protocol != app.NativeTerminalProtocol {
		return nil, fmt.Errorf("terminal protocol %d, expected %d", attached.Protocol, app.NativeTerminalProtocol)
	}
	lifetime, cancel := context.WithCancel(s.ctx)
	v := &nativeTerminalView{
		ctx: lifetime, cancel: cancel, client: s.client, direct: direct, prefix: prefix, params: params,
		queue: make(chan terminalRequest, 256), panes: make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64), stopped: stopped, sentColors: colors,
	}
	v.notify = func() {
		if v.pending.CompareAndSwap(false, true) {
			if !s.post(func() {
				v.pending.Store(false)
				v.bumpRev()
			}) {
				v.pending.Store(false)
			}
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
				// Coalesce back-to-back resize or split-ratio requests during live window/splitter drag.
				for (cmd.action == "resize" || cmd.action == "ratio") && len(v.queue) > 0 {
					next := <-v.queue
					if cmd.action == "resize" && next.action == "resize" && next.params.Pane == cmd.params.Pane {
						cmd = next
						continue
					}
					if cmd.action == "ratio" && next.action == "ratio" && next.params.Split == cmd.params.Split {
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
	if v.ctx.Err() != nil {
		return
	}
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

func (v *nativeTerminalView) Close() {
	if v.cancel != nil {
		v.cancel()
	}
}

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
	if v.ctx == nil || v.ctx.Err() != nil {
		return false
	}
	select {
	case <-v.ctx.Done():
		return false
	case v.queue <- terminalRequest{action, params}:
		return true
	default:
		if v.report != nil && action != "resize" && action != "ratio" && action != "colors" && params.Event.Kind != "mouse" {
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

type terminalShapedGlyph struct {
	glyphs   []ui.Glyph
	width    float32
	height   float32
	baseline float32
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
	asciiGlyphs  [4][95]*terminalShapedGlyph
	glyphs       map[terminalGlyph]*terminalShapedGlyph
	coldGlyphs   map[terminalGlyph]*terminalShapedGlyph
}

func terminalLayoutKey(n *terminal.Layout) string {
	if n == nil {
		return ""
	}
	if n.Pane != 0 {
		return fmt.Sprintf("p%d", n.Pane)
	}
	dir := "h"
	if n.Vertical {
		dir = "v"
	}
	return fmt.Sprintf("s%d%s(%s,%s)", n.Split, dir, terminalLayoutKey(n.A), terminalLayoutKey(n.B))
}

func findTerminalSplitNode(n *terminal.Layout, split int) *terminal.Layout {
	if n == nil || n.Pane != 0 {
		return nil
	}
	if n.Split == split {
		return n
	}
	if found := findTerminalSplitNode(n.A, split); found != nil {
		return found
	}
	return findTerminalSplitNode(n.B, split)
}

func (s *desktop) nativeTerminal(v *nativeTerminalView, surface terminalSurface) ui.Element {
	rev, zoomSig, _ := v.rxInit()
	rx := s.rxInit()
	termStyle := ui.NewMemoFunc(func() terminalStyle {
		_ = rx.prefsRev.Get()
		return s.prefs.TerminalAppearance.resolve(s.pal())
	}, func(a, b terminalStyle) bool {
		return a == b
	})
	v.style = termStyle.Peek()

	ui.Watch(func() terminalStyle {
		return termStyle.Get()
	}, func(st, _ terminalStyle) {
		v.style = st
		if colors := st.defaultColors(); colors != v.sentColors && v.send("colors", app.TerminalControl{Colors: colors}) {
			v.sentColors = colors
		}
	})
	ui.Watch(func() int {
		_ = rev.Get()
		if d := v.display.Load(); d != nil {
			return d.active
		}
		return 0
	}, func(act, _ int) {
		if act != 0 && (act != v.active || surface != v.surface) {
			v.active, v.surface = act, surface
			if s.splitActiveShouldFocus(v, surface) {
				v.setFocusTarget(act)
			}
		}
	})
	// When an overlay/modal/settings sheet closes or the OS window regains focus while
	// viewing a built-in CLI terminal, return keyboard focus straight back to the active pane.
	if surface == terminalCLI {
		ui.Watch(s.isTerminalInputBlocked, func(blocked, prevBlocked bool) {
			if prevBlocked && !blocked {
				v.requestFocusActive()
			}
		})
		ui.Watch(rx.windowFocused.Get, func(focused, prev bool) {
			if focused && !prev && !s.isTerminalInputBlockedPeek() && !v.hasFocusedPane() {
				v.requestFocusActive()
			}
		})
	}

	root := ui.Column().Style(
		mygostyle.Width(mygostyle.Fill),
		mygostyle.Height(mygostyle.Fill),
		mygostyle.MinWidth(0),
		mygostyle.MinHeight(0),
		mygostyle.Background(func() mygostyle.Color { return termStyle.Get().backdrop }),
	)

	topoKey := func() string {
		_ = rev.Get()
		zoom := zoomSig.Get()
		data := v.display.Load()
		if data == nil || data.layout == nil {
			return "connecting"
		}
		if surface == terminalSidebar {
			return fmt.Sprintf("sb:%d", data.active)
		}
		if zoom != 0 && data.panes[zoom] != nil {
			return fmt.Sprintf("zoom:%d", zoom)
		}
		return "tree:" + terminalLayoutKey(data.layout)
	}

	mountedOnce := false
	root.Children(func() {
		ui.DynamicOn(topoKey, func(tk string) {
			data := v.display.Load()
			if data == nil || data.layout == nil {
				ui.Text(s.trSig("Connecting terminal…")).Style(
					mygostyle.FontSize(12),
					mygostyle.TextColor(func() mygostyle.Color { return s.pal().TextMuted }),
					mygostyle.Padding(12),
				)
				return
			}
			wasFocused := v.hasFocusedPane()
			if v.panes == nil {
				v.panes = make(map[int]*terminalViewport)
			}
			for id := range v.panes {
				if data.panes[id] == nil {
					delete(v.panes, id)
				}
			}
			shouldAutoFocus := !mountedOnce && surface == terminalCLI && !s.isTerminalInputBlockedPeek()
			mountedOnce = true
			if data.active != v.active || surface != v.surface || wasFocused || shouldAutoFocus {
				v.active, v.surface = data.active, surface
				if wasFocused || s.splitActiveShouldFocus(v, surface) {
					v.setFocusTarget(data.active)
				}
			}
			if surface == terminalSidebar {
				s.nativeTerminalPane(v, data.active, func() float32 { return 1 }, termStyle)
				return
			}
			layout := data.layout
			if v.zoom != 0 && data.panes[v.zoom] != nil {
				layout = &terminal.Layout{Pane: v.zoom}
				if v.focus != 0 {
					v.setFocusTarget(v.zoom)
				}
			}
			s.nativeTerminalLayout(v, layout, "root", func() float32 { return 1 }, termStyle)
		})
	})
	return root
}

func (s *desktop) nativeTerminalLayout(v *nativeTerminalView, n *terminal.Layout, path string, weight func() float32, termStyle *ui.Memo[terminalStyle]) {
	if n == nil {
		return
	}
	if n.Pane != 0 {
		s.nativeTerminalPane(v, n.Pane, weight, termStyle)
		return
	}
	rev, _, ratioRev := v.rxInit()
	splitID := n.Split
	vertical := n.Vertical
	baseRatio := n.Ratio

	currentRatio := func() float64 {
		_ = rev.Get()
		_ = ratioRev.Get()
		if v.splitRatios != nil {
			if r, ok := v.splitRatios[splitID]; ok {
				if d := v.display.Load(); d != nil {
					if sn := findTerminalSplitNode(d.layout, splitID); sn != nil && math.Abs(r-sn.Ratio) < 0.001 {
						delete(v.splitRatios, splitID)
						return sn.Ratio
					}
				}
				return r
			}
		}
		if d := v.display.Load(); d != nil {
			if sn := findTerminalSplitNode(d.layout, splitID); sn != nil {
				return sn.Ratio
			}
		}
		return baseRatio
	}

	var box ui.Element
	if vertical {
		box = ui.Column()
	} else {
		box = ui.Row()
	}
	box.Key(fmt.Sprintf("terminal-split-%s-%d", path, splitID)).Style(
		mygostyle.Grow(weight),
		mygostyle.Basis(0),
		mygostyle.Align(mygostyle.Stretch),
		mygostyle.MinWidth(0),
		mygostyle.MinHeight(0),
		mygostyle.Overflow(mygostyle.Clip),
	).Children(func() {
		s.nativeTerminalLayout(v, n.A, path+"-a", func() float32 { return float32(currentRatio()) }, termStyle)

		hovered := ui.NewSignal(false)
		dragging := ui.NewSignal(false)
		var dragStartPos float32
		var dragStartRatio float64

		divAttrs := []mygostyle.Attr{mygostyle.NoShrink(true)}
		if vertical {
			divAttrs = append(divAttrs, mygostyle.Height(5), mygostyle.Width(mygostyle.Fill), mygostyle.Cursor(mygostyle.CursorResizeRow))
		} else {
			divAttrs = append(divAttrs, mygostyle.Width(5), mygostyle.Height(mygostyle.Fill), mygostyle.Cursor(mygostyle.CursorResizeColumn))
		}
		divider := ui.Box().Key(fmt.Sprintf("terminal-divider-%s-%d", path, splitID)).KeepFocus().Style(divAttrs...)
		divider.OnHover(func(in bool) { hovered.Set(in) })
		divider.OnPointer(func(ev ui.PointerEvent) {
			switch ev.Kind {
			case ui.PointerPress:
				if ev.Button != 0 {
					return
				}
				dragging.Set(true)
				if vertical {
					dragStartPos = ev.Window.Y
				} else {
					dragStartPos = ev.Window.X
				}
				dragStartRatio = ui.Untrack(currentRatio)
			case ui.PointerMove:
				if !dragging.Peek() {
					return
				}
				var span, delta float32
				if vertical {
					span = box.Bounds().H
					delta = ev.Window.Y - dragStartPos
				} else {
					span = box.Bounds().W
					delta = ev.Window.X - dragStartPos
				}
				if span > 5 && delta != 0 {
					next := min(max(dragStartRatio+float64(delta/(span-5)), 0.15), 0.85)
					if v.splitRatios == nil {
						v.splitRatios = make(map[int]float64)
					}
					if v.send("ratio", app.TerminalControl{Split: splitID, Ratio: next}) {
						v.splitRatios[splitID] = next
						bumpU64(ratioRev)
					}
				}
			case ui.PointerRelease, ui.PointerCancel:
				dragging.Set(false)
				v.requestFocusActive()
			}
		})
		divider.Draw(func(pt *ui.Painter, r ui.Rect) {
			st := termStyle.Peek()
			p := s.palPeek()
			pt.Fill(r, st.backdrop, 0)
			lineCol := p.BorderSubtle
			thick := float32(1)
			if hovered.Peek() || dragging.Peek() {
				lineCol = p.Accent.Alpha(0.72)
				thick = 2
			}
			if vertical {
				pt.Fill(ui.Rect{X: r.X, Y: r.Y + (r.H-thick)/2, W: r.W, H: thick}, lineCol, thick/2)
			} else {
				pt.Fill(ui.Rect{X: r.X + (r.W-thick)/2, Y: r.Y, W: thick, H: r.H}, lineCol, thick/2)
			}
		})
		ui.Effect(func() {
			_ = hovered.Get()
			_ = dragging.Get()
			_ = termStyle.Get()
			_ = s.pal()
			divider.Repaint()
		})

		s.nativeTerminalLayout(v, n.B, path+"-b", func() float32 { return float32(1 - currentRatio()) }, termStyle)
	})
}

type terminalTextClient struct {
	s    *desktop
	v    *nativeTerminalView
	pane *terminalViewport
	box  *ui.Element
	c    *ui.Context
}

func (tc *terminalTextClient) inputAllowed() bool {
	if tc.s == nil {
		return true
	}
	if tc.s.isTerminalInputBlockedPeek() {
		return false
	}
	rx := tc.s.rxInit()
	if tc.v.surface == terminalSidebar && !rx.showWorkspace.Peek() {
		return false
	}
	if rx.viewBound && tc.v.surface == terminalCLI &&
		(!rx.cliMode.Peek() || rx.workbenchMode.Peek() != workbenchCLI || tc.s.wbRx().composingCLI.Peek()) {
		return false
	}
	return true
}

func (tc *terminalTextClient) emit(in terminal.Input) {
	p := tc.pane
	if p.data == nil || p.data.Ended {
		return
	}
	if in.Kind == "text" || in.Kind == "key" || in.Kind == "paste" {
		p.blinkStart = time.Time{}
	}
	tc.v.send("input", app.TerminalControl{Pane: p.data.ID, Event: in})
}

func (tc *terminalTextClient) copySelection() {
	if txt := tc.pane.copyText(); txt != "" {
		tc.c.Clipboard().SetText(txt)
	}
}

func (tc *terminalTextClient) paste() {
	if txt := tc.c.Clipboard().Text(); txt != "" {
		tc.pane.offset, tc.pane.selected = 0, false
		tc.emit(terminal.Input{Kind: "paste", Text: txt})
		tc.box.Repaint()
	}
}

func (tc *terminalTextClient) InsertText(text string, _ bool, _, _ int) {
	p := tc.pane
	p.preedit = ""
	if !tc.inputAllowed() {
		p.suppress = false
		return
	}
	if !p.suppress && text != "" {
		p.offset, p.selected = 0, false
		tc.emit(terminal.Input{Kind: "text", Text: text})
	}
	p.suppress = false
	tc.box.Repaint()
}

func (tc *terminalTextClient) Compose(text string, _ int, _ bool, _, _ int) {
	if !tc.inputAllowed() {
		tc.pane.preedit, tc.pane.suppress = "", false
		return
	}
	tc.pane.preedit, tc.pane.suppress = text, false
	tc.box.Repaint()
}

func (tc *terminalTextClient) EndComposition() {
	if tc.pane.preedit != "" {
		tc.pane.preedit = ""
		tc.box.Repaint()
	}
}

func (tc *terminalTextClient) TextInputState() ui.TextInputState {
	p := tc.pane
	var cursor terminal.Cursor
	if p.data != nil {
		cursor = p.data.Cursor
	}
	r := ui.Rect{
		X: 5 + float32(cursor.Col)*p.cellW,
		Y: 3 + float32(cursor.Row)*p.cellH,
		W: 1,
		H: max(p.cellH, 14),
	}
	b := tc.box.Bounds()
	r.X += b.X
	r.Y += b.Y
	return ui.TextInputState{Caret: r}
}

func (tc *terminalTextClient) Command(name string, run bool) bool {
	if !tc.inputAllowed() {
		return false
	}
	switch name {
	case "copy":
		if run {
			tc.copySelection()
		}
		return true
	case "paste", "pasteAndMatchStyle":
		if run {
			tc.paste()
		}
		return true
	case "selectAll":
		if run && tc.pane.data != nil {
			p := tc.pane
			if n := p.data.historyRows() + len(p.data.Rows); n > 0 {
				p.anchor = terminalPoint{p.data.rowAt(0).ID, 0}
				p.end = terminalPoint{p.data.rowAt(n - 1).ID, p.data.Size.Cols - 1}
				p.selected = true
				tc.box.Repaint()
			}
		}
		return true
	default:
		return false
	}
}

func (tc *terminalTextClient) KeyReleased(_ ui.KeyEvent) bool {
	tc.pane.suppress = false
	return false
}

func (s *desktop) nativeTerminalPane(v *nativeTerminalView, id int, weight func() float32, termStyle *ui.Memo[terminalStyle]) {
	c := ui.Current()
	rev, zoomSig, _ := v.rxInit()
	rx := s.rxInit()

	paneData := func() (*terminalDisplay, *terminalDisplayPane) {
		d := v.display.Load()
		if d == nil {
			return nil, nil
		}
		return d, d.panes[id]
	}
	d0, data0 := paneData()
	if d0 == nil || data0 == nil {
		return
	}
	pane := v.panes[id]
	if pane == nil {
		pane = &terminalViewport{}
		v.panes[id] = pane
	}
	pane.update(data0, termStyle.Peek().font)

	paneLabel := func() string {
		_ = rev.Get()
		_ = rx.language.Get()
		d, data := paneData()
		if d == nil || data == nil {
			return ""
		}
		showControls := v.surface == terminalWorkspace || (v.surface == terminalCLI && len(d.panes) > 1)
		label := ""
		if showControls {
			label = formatTerminalPaneTitle(data.Title)
			if label == "" {
				label = strings.TrimSpace(data.Location)
			}
			if label == "" && isTerminalPathTitle(data.Title) {
				label = tern.FormatTerminalPathName(data.Title)
			}
			if label == "" && strings.TrimSpace(data.Cwd) != "" {
				label = tern.FormatTerminalPathName(data.Cwd)
			}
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
		return label
	}
	showPaneControls := func() bool {
		_ = rev.Get()
		d, _ := paneData()
		if d == nil {
			return false
		}
		return v.surface == terminalWorkspace || (v.surface == terminalCLI && len(d.panes) > 1)
	}
	showHeader := func() bool {
		return showPaneControls() || paneLabel() != ""
	}
	multiPane := func() bool {
		_ = rev.Get()
		d, _ := paneData()
		return d != nil && len(d.panes) > 1
	}

	ui.Column().Key(fmt.Sprintf("terminal-pane-%d", id)).Style(
		mygostyle.Basis(0),
		mygostyle.Grow(weight),
		mygostyle.MinWidth(0),
		mygostyle.MinHeight(0),
		mygostyle.Overflow(mygostyle.Clip),
	).Children(func() {
		ui.Show(showHeader, func() {
			hdrH := float32(26)
			if v.surface == terminalCLI {
				hdrH = 24
			}
			ui.Row().Key("pane-header").KeepFocus().Style(
				mygostyle.Height(hdrH),
				mygostyle.Width(mygostyle.Fill),
				mygostyle.NoShrink(true),
				mygostyle.Padding(0, 8),
				mygostyle.Gap(6),
				mygostyle.Align(mygostyle.Center),
				mygostyle.BorderWidth(0, 0, 1, 0),
				mygostyle.Dynamic(func() mygostyle.Attr {
					p := s.pal()
					return mygostyle.Of(mygostyle.Background(p.Toolbar), mygostyle.BorderColor(p.BorderSubtle))
				}),
			).Children(func() {
				ui.Show(func() bool {
					return v.surface == terminalCLI && multiPane()
				}, func() {
					ui.Box().Style(
						mygostyle.Width(5.5),
						mygostyle.Height(5.5),
						mygostyle.Radius(3),
						mygostyle.NoShrink(true),
						mygostyle.Background(func() mygostyle.Color {
							_ = rev.Get()
							p := s.pal()
							d, data := paneData()
							if data != nil {
								if ps := terminal.SelectPrimaryProgramStatus(data.ProgramStatuses); ps != nil {
									return resolveProgramStatusVisual(p, *ps).dot
								}
							}
							if d != nil && id == d.active {
								return p.Accent
							}
							return p.TextSubtle.Alpha(0.55)
						}),
					)
				})
				ui.Show(func() bool { return paneLabel() != "" }, func() {
					ui.Text(paneLabel).Style(
						mygostyle.FontSize(11),
						mygostyle.TextColor(func() mygostyle.Color {
							_ = rev.Get()
							p := s.pal()
							if d, _ := paneData(); d != nil && id == d.active {
								return p.Text
							}
							return p.TextMuted
						}),
						mygostyle.SingleLine(true),
						mygostyle.Ellipsis("…"),
						mygostyle.MinWidth(0),
					)
				})
				statusKey := func() string {
					_ = rev.Get()
					_, data := paneData()
					if data == nil {
						return ""
					}
					ps := terminal.SelectPrimaryProgramStatus(data.ProgramStatuses)
					if ps == nil {
						return ""
					}
					pct := -1
					if ps.Progress != nil {
						pct = *ps.Progress
					}
					return fmt.Sprintf("%s|%s|%s|%s|%s|%d|%d", ps.ID, ps.State, ps.Kind, ps.Title, ps.Message, pct, len(data.ProgramStatuses))
				}
				ui.DynamicOn(statusKey, func(sk string) {
					if sk == "" {
						return
					}
					_, data := paneData()
					if data == nil {
						return
					}
					if ps := terminal.SelectPrimaryProgramStatus(data.ProgramStatuses); ps != nil {
						s.renderProgramStatusPill(s.palPeek(), fmt.Sprintf("pane-osc7501-%d", id), *ps, data.ProgramStatuses, 220)
					}
				})
				ui.Show(showPaneControls, func() {
					ui.Spacer()
					toolbarIconBtn(s.pal, "split-right", s.trSig("Split right"), "", kubai.PanelRight(), false, false).
						OnClick(func() {
							v.setZoom(0)
							v.setFocusTarget(id)
							v.send("split", app.TerminalControl{Pane: id})
							v.bumpRev()
						})
					toolbarIconBtn(s.pal, "split-below", s.trSig("Split below"), "", kubai.PanelBottom(), false, false).
						OnClick(func() {
							v.setZoom(0)
							v.setFocusTarget(id)
							v.send("split", app.TerminalControl{Pane: id, Vertical: true})
							v.bumpRev()
						})
					ui.Show(multiPane, func() {
						toolbarIconBtn(
							s.pal,
							"pane-zoom",
							func() string {
								_ = rx.language.Get()
								if zoomSig.Get() == id {
									return s.tr("Restore panes")
								}
								return s.tr("Maximize pane")
							},
							"",
							func() *ui.SVG {
								if zoomSig.Get() == id {
									return kubai.Minimize2()
								}
								return kubai.Maximize2()
							},
							func() bool { return zoomSig.Get() == id },
							false,
						).OnClick(func() {
							if v.zoom == id {
								v.setZoom(0)
							} else {
								v.setZoom(id)
							}
							v.setFocusTarget(id)
							v.bumpRev()
						})
						toolbarIconBtn(s.pal, "pane-close", s.trSig("Close pane"), "", kubai.X(), false, false).
							OnClick(func() {
								v.send("closePane", app.TerminalControl{Pane: id})
								v.requestFocusActive()
							})
					})
				})
			})
		})

		var box ui.Element
		tc := &terminalTextClient{s: s, v: v, pane: pane, box: &box, c: c}
		box = ui.Box().Key("grid").Style(
			mygostyle.Grow(1),
			mygostyle.Width(mygostyle.Fill),
			mygostyle.MinHeight(0),
			mygostyle.MinWidth(0),
			mygostyle.Overflow(mygostyle.Clip),
		).TextClient(tc).FocusRing(false).Label(s.trSig("Terminal"))

		ui.OnCleanup(func() {
			pane.focused = false
		})

		if v.focus == id {
			v.focus = 0
			box.AutoFocus()
		}
		type focusReq struct {
			target int
			seq    uint64
		}
		ui.Watch(func() focusReq {
			_ = rev.Get()
			return focusReq{v.focus, v.focusSeq}
		}, func(req, _ focusReq) {
			if req.target == id {
				v.focus = 0
				box.Focus()
			}
		})
		ui.Watch(rx.windowFocused.Get, func(focused, prev bool) {
			if focused && !prev && pane.focused {
				pane.blinkStart = c.Now()
				box.Repaint()
			}
		})

		box.OnFocus(func(focused bool) {
			if pane.focused == focused {
				return
			}
			pane.focused = focused
			status := "out"
			if focused {
				status = "in"
				pane.blinkStart = c.Now()
				v.send("focus", app.TerminalControl{Pane: id})
			} else {
				pane.preedit = ""
				pane.suppress = false
			}
			if pane.data != nil && !pane.data.Ended {
				v.send("input", app.TerminalControl{Pane: id, Event: terminal.Input{Kind: "focus", Text: status}})
			}
			box.Repaint()
		})

		box.OnKey(func(ev ui.KeyEvent) bool {
			if !tc.inputAllowed() {
				return false
			}
			return pane.handleKeyDown(tc, ev)
		})
		box.OnPointer(func(ev ui.PointerEvent) {
			if ev.Kind == ui.PointerPress {
				box.Focus()
			}
			if pane.handlePointer(tc, ev) {
				box.Repaint()
			}
		})
		box.OnPointerMove(func(x, y float32) {
			pane.handlePointerMove(tc, x, y, c.Modifiers())
		})
		box.OnScroll(func(ev ui.ScrollEvent) bool {
			took := pane.handleScroll(tc, ev)
			if took {
				box.Repaint()
			}
			return took
		})
		box.Draw(func(draw *ui.Painter, bounds ui.Rect) {
			if _, data := paneData(); data != nil {
				pane.update(data, termStyle.Peek().font)
			}
			if pane.data == nil {
				return
			}
			pane.paint(v, s.palPeek(), s.reduceMotionPeek(), draw, bounds)
		})
		ui.Effect(func() {
			_ = rev.Get()
			st := termStyle.Get()
			_ = s.pal()
			_ = s.reduceMotion()
			if _, data := paneData(); data != nil {
				pane.update(data, st.font)
			}
			box.Repaint()
		})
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
		sample := ui.ShapeText("00000000", mygostyle.Of(mygostyle.Font(p.font.Family), mygostyle.FontSize(p.font.Size)), 0)
		p.cellW, p.cellH = max(sample.Width/8, 1), max(sample.Height+1, font.Size+1)
		p.asciiGlyphs = [4][95]*terminalShapedGlyph{}
		p.glyphs = make(map[terminalGlyph]*terminalShapedGlyph, 256)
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

func (p *terminalViewport) shapeGlyph(txt string, attrs terminal.Attr) *terminalShapedGlyph {
	font := p.font
	if attrs&terminal.Bold != 0 {
		font.Weight = 700
	}
	font.Italic = attrs&terminal.Italic != 0
	glyphs := ui.Shape(txt, font)
	var width float32
	for _, g := range glyphs {
		if end := g.X + g.Advance; end > width {
			width = end
		}
	}
	m := font.Metrics()
	lineH := m.Ascent + m.Descent + m.LineGap
	baseline := m.Ascent + m.LineGap*0.5
	return &terminalShapedGlyph{
		glyphs:   glyphs,
		width:    width,
		height:   lineH,
		baseline: baseline,
	}
}

func (p *terminalViewport) rotateGlyphCache() {
	if p.coldGlyphs == nil {
		p.coldGlyphs = p.glyphs
		p.glyphs = make(map[terminalGlyph]*terminalShapedGlyph, 256)
		return
	}
	clear(p.coldGlyphs)
	p.coldGlyphs, p.glyphs = p.glyphs, p.coldGlyphs
}

func (p *terminalViewport) glyph(txt string, attrs terminal.Attr) *terminalShapedGlyph {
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
		p.glyphs = make(map[terminalGlyph]*terminalShapedGlyph, 256)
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

func (s *terminalStyle) color(color terminal.Color, def mygostyle.Color) mygostyle.Color {
	if r, g, b, ok := color.RGB(); ok {
		return mygostyle.RGB(r, g, b)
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
			return mygostyle.RGB(level(n/36), level(n/6%6), level(n%6))
		default:
			x := uint8(8 + 10*(i-232))
			return mygostyle.RGB(x, x, x)
		}
	}
	return def
}

func (p *terminalViewport) paint(v *nativeTerminalView, theme palette, reduceMotion bool, paint *ui.Painter, bounds ui.Rect) {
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
	var promptTint mygostyle.Color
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
					shaped := p.glyph(run.Text, attr)
					y := r.Y + max((r.H-shaped.height)/2, 0) + shaped.baseline
					if shaped.width > r.W+0.5 {
						paint.Clip(r, 0, func() { paint.Glyphs(shaped.glyphs, r.X, y, fg) })
					} else {
						paint.Glyphs(shaped.glyphs, r.X, y, fg)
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
			rm := reduceMotion || theme.ReduceMotion || paint.Preferences().ReduceMotion
			if !rm && p.preedit == "" {
				phase := now.Sub(p.blinkStart)
				if phase < 0 {
					phase = 0
					p.blinkStart = now
				}
				cursorOn = (phase/terminalCursorBlinkInterval)%2 == 0
				paint.RepaintAfter(terminalCursorBlinkInterval - phase%terminalCursorBlinkInterval)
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
				shaped := p.glyph(p.preedit, terminal.Underline)
				y := cell.Y + max((cell.H-shaped.height)/2, 0) + shaped.baseline
				paint.Glyphs(shaped.glyphs, cell.X, y, style.foreground)
				paint.Fill(ui.Rect{X: cell.X, Y: cell.Y + cell.H - 2, W: shaped.width, H: 1}, style.foreground, 0)
			}
		}
	})
}

// Redraw just the glyph under a block so that a solid cursor can be used
// while editing text. Clipping also preserves the rest of a wide glyph or run.
func (p *terminalViewport) paintCursorText(paint *ui.Painter, cell ui.Rect, row terminal.Row, col int, ink mygostyle.Color) {
	for _, run := range row.Runs {
		if col < run.Col || col >= run.Col+run.Width || run.Text == "" || run.Style.Attr&terminal.Invisible != 0 {
			continue
		}
		shaped := p.glyph(run.Text, run.Style.Attr)
		x := cell.X - float32(col-run.Col)*p.cellW
		y := cell.Y + max((cell.H-shaped.height)/2, 0) + shaped.baseline
		text := mygostyle.RGB(0, 0, 0)
		if relativeLuminance(ink) < 0.179 {
			text = mygostyle.RGB(255, 255, 255)
		}
		text = mygostyle.RGBA(text.R, text.G, text.B, float32(ink.A)/255)
		paint.Clip(cell, 0, func() { paint.Glyphs(shaped.glyphs, x, y, text) })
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

func terminalMouseButton(btn int) int {
	switch btn {
	case 0:
		return 0
	case 1:
		return 2
	case 2:
		return 1
	default:
		return 3
	}
}

func (p *terminalViewport) handleKeyDown(tc *terminalTextClient, ev ui.KeyEvent) bool {
	if p.data == nil {
		return false
	}
	p.suppress = false
	shortcut := ui.Ctrl | ui.Shift
	if runtime.GOOS == "darwin" {
		shortcut = ui.Super
	}
	if ev.Mods == shortcut {
		switch ev.Key {
		case ui.KeyC:
			tc.copySelection()
			p.suppress = true
			return true
		case ui.KeyV:
			tc.paste()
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
		tc.box.Repaint()
		return true
	}
	name, printable := nativeTerminalKey(ev.Key, ev.Mods&ui.Shift != 0)
	if name == "" {
		return false
	}
	meta := ev.Mods & (ui.Ctrl | ui.Alt)
	if printable && (meta == 0 || runtime.GOOS == "darwin" && meta == ui.Alt || runtime.GOOS == "windows" && meta == ui.Ctrl|ui.Alt) {
		return true // The committed text follows from the platform input method (TextClient).
	}
	p.offset, p.selected, p.suppress = 0, false, true
	tc.emit(terminal.Input{Kind: "key", Key: name, Mods: nativeModifiers(ev.Mods)})
	tc.box.Repaint()
	return true
}

func (p *terminalViewport) cellPoint(x, y float32) (col, row int, pt terminalPoint, ok bool) {
	if p.data == nil || p.cellW <= 0 || p.cellH <= 0 {
		return 0, 0, terminalPoint{}, false
	}
	visible := p.visibleRows()
	if len(visible) == 0 {
		return 0, 0, terminalPoint{}, false
	}
	col = min(max(int((x-5)/p.cellW), 0), p.data.Size.Cols-1)
	row = min(max(int((y-3)/p.cellH), 0), len(visible)-1)
	return col, row, terminalPoint{visible[row].ID, col}, true
}

func (p *terminalViewport) handlePointer(tc *terminalTextClient, ev ui.PointerEvent) bool {
	col, row, point, ok := p.cellPoint(ev.X, ev.Y)
	if !ok {
		return false
	}
	if p.offset == 0 && p.data.MouseTracking && ev.Mods&ui.Shift == 0 && !p.selecting {
		var kind string
		switch ev.Kind {
		case ui.PointerPress:
			kind = "down"
		case ui.PointerRelease, ui.PointerCancel:
			kind = "up"
		case ui.PointerMove:
			kind = "move"
		}
		if kind != "" {
			tc.emit(terminal.Input{Kind: "mouse", Mouse: terminal.Mouse{
				Kind: kind, Button: terminalMouseButton(ev.Button), Col: col, Row: row, Mods: nativeModifiers(ev.Mods),
			}})
			return ev.Kind != ui.PointerMove
		}
	}
	switch ev.Kind {
	case ui.PointerPress:
		if ev.Button != 0 {
			return false
		}
		p.anchor, p.end, p.selecting, p.selected = point, point, true, ev.Clicks > 1
		return true
	case ui.PointerMove:
		if p.selecting {
			p.end, p.selected = point, point != p.anchor
			return true
		}
	case ui.PointerRelease:
		if p.selecting {
			p.selecting = false
			return true
		}
	case ui.PointerCancel:
		if p.selecting {
			p.selecting = false
			p.selected = false
			return true
		}
	}
	return false
}

func (p *terminalViewport) handlePointerMove(tc *terminalTextClient, x, y float32, mods ui.Modifiers) {
	if p.data == nil || p.offset != 0 || !p.data.MouseTracking || mods&ui.Shift != 0 || p.selecting {
		return
	}
	col, row, _, ok := p.cellPoint(x, y)
	if !ok {
		return
	}
	tc.emit(terminal.Input{Kind: "mouse", Mouse: terminal.Mouse{
		Kind: "move", Button: 3, Col: col, Row: row, Mods: nativeModifiers(mods),
	}})
}

func (p *terminalViewport) handleScroll(tc *terminalTextClient, ev ui.ScrollEvent) bool {
	col, row, _, ok := p.cellPoint(ev.X, ev.Y)
	if !ok {
		return false
	}
	if p.offset == 0 && p.data.MouseTracking && ev.Mods&ui.Shift == 0 && !p.selecting {
		button := 64
		if ev.DY > 0 {
			button = 65
		}
		tc.emit(terminal.Input{Kind: "mouse", Mouse: terminal.Mouse{
			Kind: "wheel", Button: button, Col: col, Row: row, Mods: nativeModifiers(ev.Mods),
		}})
		return true
	}
	if !p.data.Alternate && ev.DY != 0 {
		lines := max(int(math.Abs(float64(ev.DY))/float64(p.cellH)), 1)
		if ev.DY > 0 {
			lines = -lines
		}
		p.offset = min(max(p.offset+lines, 0), p.data.historyRows())
		return true
	}
	return false
}
