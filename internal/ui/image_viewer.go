package ui

import (
	"bytes"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"vortex/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"vortex/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

const (
	maxPreviewImageBytes = 32 << 20 // 32 MiB
	viewerMinScale       = 0.25
	viewerMaxScale       = 8.0
	viewerZoomStep       = 1.35
	viewerWheelSens      = 0.0022
	viewerChromeTop      = 68
	viewerChromeBottom   = 76
	viewerSideMargin     = 32
)

// isPreviewableImagePath reports whether p has an image file extension that
// Vortex's built-in image viewer can render natively.
func isPreviewableImagePath(p string) bool {
	switch strings.ToLower(filepath.Ext(strings.TrimSpace(p))) {
	case ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".ico", ".svg":
		return true
	default:
		return false
	}
}

type cachedPreviewImage struct {
	src     ui.ImageSource
	size    int64
	modTime int64
}

var (
	previewImageMu    sync.RWMutex
	previewImageCache = map[string]cachedPreviewImage{}
)

// loadPreviewImageSource decodes a local raster or SVG image with mtime+size cache validation
// so updated screenshots on disk always refresh cleanly.
func loadPreviewImageSource(filePath string) (ui.ImageSource, int64, error) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return nil, 0, fmt.Errorf("empty image path")
	}
	st, err := os.Stat(p)
	if err != nil {
		return nil, 0, err
	}
	if st.IsDir() {
		return nil, 0, fmt.Errorf("path is a directory")
	}
	if st.Size() <= 0 {
		return nil, 0, fmt.Errorf("image file is empty")
	}
	if st.Size() > maxPreviewImageBytes {
		return nil, st.Size(), fmt.Errorf("image exceeds 32 MiB limit")
	}

	mtime := st.ModTime().UnixNano()
	previewImageMu.RLock()
	if entry, ok := previewImageCache[p]; ok && entry.size == st.Size() && entry.modTime == mtime && entry.src != nil {
		previewImageMu.RUnlock()
		return entry.src, entry.size, nil
	}
	previewImageMu.RUnlock()

	raw, err := os.ReadFile(p)
	if err != nil {
		return nil, st.Size(), err
	}

	var src ui.ImageSource
	if strings.EqualFold(filepath.Ext(p), ".svg") {
		svg, serr := ui.ParseSVG(raw)
		if serr != nil {
			return nil, st.Size(), serr
		}
		src = svg
	} else {
		if bmp, berr := ui.DecodeBitmap(raw); berr == nil && bmp != nil {
			src = bmp
		} else if img, _, derr := image.Decode(bytes.NewReader(raw)); derr == nil && img != nil {
			src = ui.NewBitmap(img)
		} else if berr != nil {
			return nil, st.Size(), berr
		} else {
			return nil, st.Size(), derr
		}
	}

	previewImageMu.Lock()
	if len(previewImageCache) > 64 {
		clear(previewImageCache)
	}
	previewImageCache[p] = cachedPreviewImage{src: src, size: st.Size(), modTime: mtime}
	previewImageMu.Unlock()
	return src, st.Size(), nil
}

// cachedPreviewImageFast returns an already-decoded image from memory if still fresh.
func cachedPreviewImageFast(filePath string) (ui.ImageSource, int64, bool) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return nil, 0, false
	}
	st, err := os.Stat(p)
	if err != nil || st.IsDir() {
		return nil, 0, false
	}
	previewImageMu.RLock()
	entry, ok := previewImageCache[p]
	previewImageMu.RUnlock()
	if ok && entry.src != nil && entry.size == st.Size() && entry.modTime == st.ModTime().UnixNano() {
		return entry.src, entry.size, true
	}
	return nil, st.Size(), false
}

type imageViewerItem struct {
	Path      string
	Name      string
	Src       ui.ImageSource
	SizeBytes int64
}

type imageLightboxState struct {
	open      bool
	items     []imageViewerItem
	index     int
	scale     float32
	panX      float32
	panY      float32
	quarter   int
	viewport  ui.Rect
	snap      bool
	loading   bool
	errMsg    string
	loadSeq   uint64
	lastClick time.Time
	lastPos   [2]float32
}

func (s *desktop) openImageViewer(items []imageViewerItem, startIdx int) {
	if len(items) == 0 {
		return
	}
	if startIdx < 0 {
		startIdx = 0
	}
	if startIdx >= len(items) {
		startIdx = len(items) - 1
	}
	copied := make([]imageViewerItem, len(items))
	copy(copied, items)
	for i := range copied {
		if copied[i].Name == "" && copied[i].Path != "" {
			copied[i].Name = filepath.Base(copied[i].Path)
		}
	}
	v := &s.imageViewer
	v.open = true
	v.items = copied
	v.index = startIdx
	v.scale = 1
	v.panX = 0
	v.panY = 0
	v.quarter = 0
	v.snap = true
	v.errMsg = ""
	v.loading = false
	s.ensureViewerItemLoaded()
}

func (s *desktop) openImageFile(filePath, displayName string) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return
	}
	if displayName == "" {
		displayName = filepath.Base(p)
	}
	s.openImageViewer([]imageViewerItem{{Path: p, Name: displayName}}, 0)
}

func (s *desktop) openImageBitmap(src ui.ImageSource, name string) {
	if src == nil {
		return
	}
	if strings.TrimSpace(name) == "" {
		name = s.tr("Preview image")
	}
	s.openImageViewer([]imageViewerItem{{Name: name, Src: src}}, 0)
}

func (s *desktop) openAttachmentGallery(atts []domain.Attachment, startIdx int) {
	if len(atts) == 0 {
		return
	}
	items := make([]imageViewerItem, 0, len(atts))
	mappedStart := 0
	for i, att := range atts {
		bmp := attachmentBitmap(att)
		if bmp == nil {
			continue
		}
		if i == startIdx {
			mappedStart = len(items)
		}
		items = append(items, imageViewerItem{
			Path:      att.Path,
			Name:      att.Name,
			Src:       bmp,
			SizeBytes: att.SizeBytes,
		})
	}
	if len(items) == 0 {
		return
	}
	s.openImageViewer(items, mappedStart)
}

func (s *desktop) openWorkspaceImageGallery(t domain.Thread, pv *panelView, currentRelPath string) {
	if t.Worktree == "" || strings.TrimSpace(currentRelPath) == "" {
		return
	}
	items := make([]imageViewerItem, 0, 8)
	startIdx := 0
	foundCur := false
	if pv != nil {
		for _, f := range pv.files {
			if f.Directory || !isPreviewableImagePath(f.Path) {
				continue
			}
			abs := filepath.Join(t.Worktree, filepath.FromSlash(f.Path))
			if f.Path == currentRelPath {
				startIdx = len(items)
				foundCur = true
			}
			items = append(items, imageViewerItem{
				Path: abs,
				Name: f.Name,
			})
		}
	}
	if !foundCur {
		abs := filepath.Join(t.Worktree, filepath.FromSlash(currentRelPath))
		items = append([]imageViewerItem{{Path: abs, Name: filepath.Base(abs)}}, items...)
		startIdx = 0
	}
	s.openImageViewer(items, startIdx)
}

func (s *desktop) closeImageViewer() {
	v := &s.imageViewer
	v.open = false
	v.loading = false
	v.errMsg = ""
	v.loadSeq++
}

func (s *desktop) showViewerIndex(idx int) {
	v := &s.imageViewer
	if len(v.items) == 0 {
		return
	}
	if idx < 0 {
		idx = 0
	}
	if idx >= len(v.items) {
		idx = len(v.items) - 1
	}
	if idx == v.index && v.items[idx].Src != nil {
		return
	}
	v.index = idx
	v.scale = 1
	v.panX = 0
	v.panY = 0
	v.quarter = 0
	v.snap = true
	v.errMsg = ""
	s.ensureViewerItemLoaded()
}

func (s *desktop) ensureViewerItemLoaded() {
	v := &s.imageViewer
	if !v.open || len(v.items) == 0 || v.index < 0 || v.index >= len(v.items) {
		return
	}
	item := &v.items[v.index]
	if item.Src != nil {
		v.loading = false
		v.errMsg = ""
		return
	}
	if strings.TrimSpace(item.Path) == "" {
		v.loading = false
		v.errMsg = s.tr("Unable to load image")
		return
	}
	if src, sz, ok := cachedPreviewImageFast(item.Path); ok {
		item.Src = src
		if item.SizeBytes == 0 {
			item.SizeBytes = sz
		}
		v.loading = false
		v.errMsg = ""
		return
	}

	// In unit tests (s.win == nil / s.ctx == nil), decode synchronously so tests can assert immediately.
	if s.win == nil || s.ctx == nil {
		src, sz, err := loadPreviewImageSource(item.Path)
		v.loading = false
		if err != nil {
			v.errMsg = err.Error()
			return
		}
		item.Src = src
		if item.SizeBytes == 0 {
			item.SizeBytes = sz
		}
		v.errMsg = ""
		return
	}

	v.loadSeq++
	seq := v.loadSeq
	idx := v.index
	path := item.Path
	v.loading = true
	v.errMsg = ""
	go func() {
		src, sz, err := loadPreviewImageSource(path)
		s.post(func() {
			if !v.open || v.loadSeq != seq || idx >= len(v.items) || v.items[idx].Path != path {
				return
			}
			v.loading = false
			if err != nil {
				v.errMsg = err.Error()
				return
			}
			v.items[idx].Src = src
			if v.items[idx].SizeBytes == 0 {
				v.items[idx].SizeBytes = sz
			}
			v.errMsg = ""
			v.snap = true
		})
	}()
}

func (v *imageLightboxState) naturalSize(src ui.ImageSource) (w, h float32) {
	w, h = ui.ImageSize(src)
	if v.quarter%2 != 0 {
		w, h = h, w
	}
	return w, h
}

func (v *imageLightboxState) fitRect(src ui.ImageSource) ui.Rect {
	nw, nh := v.naturalSize(src)
	vw, vh := v.viewport.W, v.viewport.H
	if nw <= 0 || nh <= 0 || vw <= 0 || vh <= 0 {
		return ui.Rect{}
	}
	availW := max(120, vw-2*viewerSideMargin)
	availH := max(120, vh-viewerChromeTop-viewerChromeBottom)
	s := min(availW/nw, availH/nh, 1)
	if s <= 0 {
		s = 0.01
	}
	w, h := nw*s, nh*s
	centerY := viewerChromeTop + availH/2
	return ui.Rect{X: (vw - w) / 2, Y: centerY - h/2, W: w, H: h}
}

func (v *imageLightboxState) clampPan(fit ui.Rect) {
	axis := func(at, center, size, viewMin, viewMax float32) float32 {
		view := viewMax - viewMin
		scaled := size * v.scale
		if scaled <= view {
			return 0
		}
		minPos := viewMax - scaled/2 - center
		maxPos := viewMin + scaled/2 - center
		if minPos > maxPos {
			return 0
		}
		return min(max(at, minPos), maxPos)
	}
	v.panX = axis(v.panX, fit.X+fit.W/2, fit.W, 0, v.viewport.W)
	v.panY = axis(v.panY, fit.Y+fit.H/2, fit.H, 0, v.viewport.H)
}

func (v *imageLightboxState) zoomTo(fit ui.Rect, targetScale, ax, ay float32) {
	targetScale = min(max(targetScale, viewerMinScale), viewerMaxScale)
	if v.scale <= 0 {
		v.scale = 1
	}
	cx, cy := fit.X+fit.W/2, fit.Y+fit.H/2
	ratio := targetScale / v.scale
	v.panX = ax - cx - ratio*(ax-cx-v.panX)
	v.panY = ay - cy - ratio*(ay-cy-v.panY)
	v.scale = targetScale
	v.clampPan(fit)
}

func (v *imageLightboxState) resetTransform() {
	v.scale = 1
	v.panX = 0
	v.panY = 0
}

func (s *desktop) imageViewerOverlay(c *ui.Context, p palette) {
	v := &s.imageViewer
	if !v.open || len(v.items) == 0 {
		return
	}
	if v.index < 0 || v.index >= len(v.items) {
		v.index = 0
	}
	item := v.items[v.index]

	// Determine natural pixel size (unrotated for header display) and fitted viewport rect.
	origW, origH := ui.ImageSize(item.Src)
	winW, winH := c.Size()
	if v.viewport.W <= 0 && winW > 0 {
		v.viewport = ui.Rect{W: winW, H: winH}
	}
	fit := v.fitRect(item.Src)
	nw, _ := v.naturalSize(item.Src)
	naturalScale := float32(1)
	if fit.W > 0 && nw > 0 {
		naturalScale = nw / fit.W
	}
	actualPct := int(math.Round(float64(v.scale / naturalScale * 100)))
	if actualPct < 1 {
		actualPct = 1
	}

	backdropCol := ui.RGBA(9, 11, 16, 0.88)
	pillBg := ui.RGBA(22, 25, 34, 0.86)
	pillBorder := ui.RGBA(255, 255, 255, 0.13)
	if p.Nebula {
		// Spec 5.7, 27-image-viewer: rgba(6,4,16,.86) scrim + opaque Nebula dark capsule toolbar.
		backdropCol = ui.RGBA(6, 4, 16, 0.86)
		pillBg = ui.RGB(20, 16, 44)
		pillBorder = ui.RGBA(186, 178, 245, 0.24)
	} else if !p.Dark {
		backdropCol = ui.RGBA(14, 18, 28, 0.82)
	}
	pillFg := ui.RGB(244, 246, 250)
	pillMuted := ui.RGBA(226, 232, 240, 0.72)
	pillHover := ui.RGBA(255, 255, 255, 0.13)
	reduceMotion := s.reduceMotion(c)
	fade := overlayFadeTransition(p, reduceMotion)
	fade.Colors = true

	ui.Overlay(c, func() {
		layer := ui.Box(c.Key("vortex-image-lightbox")).Absolute().Left(0).Top(0).Right(0).Bottom(0).
			Background(backdropCol).Cursor(ui.CursorDefault).Transition(fade)
		if b := layer.Bounds(); b.W > 0 && b != v.viewport {
			v.viewport = b
			fit = v.fitRect(item.Src)
			v.clampPan(fit)
			c.Invalidate()
		}

		cx, cy := fit.X+fit.W/2, fit.Y+fit.H/2
		if cx <= 0 {
			cx, cy = v.viewport.W/2, v.viewport.H/2
		}

		// Keyboard shortcuts
		switch {
		case layer.OverlayShortcut(0, ui.KeyEscape):
			s.closeImageViewer()
			c.After(0)
		case layer.OverlayShortcut(0, ui.KeyLeft) && v.index > 0:
			s.showViewerIndex(v.index - 1)
		case layer.OverlayShortcut(0, ui.KeyRight) && v.index < len(v.items)-1:
			s.showViewerIndex(v.index + 1)
		case layer.OverlayShortcut(0, ui.KeyEqual) && item.Src != nil:
			v.zoomTo(fit, v.scale*viewerZoomStep, cx, cy)
			v.snap = false
		case layer.OverlayShortcut(0, ui.KeyMinus) && item.Src != nil:
			v.zoomTo(fit, v.scale/viewerZoomStep, cx, cy)
			v.snap = false
		case layer.OverlayShortcut(0, ui.Key0) && item.Src != nil:
			v.resetTransform()
			v.snap = false
		case layer.OverlayShortcut(0, ui.Key1) && item.Src != nil:
			if math.Abs(float64(v.scale-naturalScale)) > 0.02 {
				v.zoomTo(fit, naturalScale, cx, cy)
			} else {
				v.resetTransform()
			}
			v.snap = false
		case layer.OverlayShortcut(0, ui.KeyR) && item.Src != nil:
			v.quarter++
			v.resetTransform()
			v.snap = false
		}

		// Wheel & pinch zoom anchored to pointer
		layer.HandleInput(func(ev ui.InputEvent) bool {
			if item.Src == nil {
				return false
			}
			switch ev.Kind {
			case ui.InputScroll:
				v.zoomTo(fit, v.scale*float32(math.Exp(float64(-ev.DY*viewerWheelSens))), ev.X, ev.Y)
				v.snap = true
				return true
			case ui.InputZoom:
				v.zoomTo(fit, v.scale*ev.Scale, ev.X, ev.Y)
				v.snap = true
				return true
			default:
				return false
			}
		})

		// Drag to pan when zoomed in
		if dx, dy, held := layer.Dragged(); held && item.Src != nil && (dx != 0 || dy != 0) {
			if v.scale > 1.01 {
				v.panX += dx
				v.panY += dy
				v.clampPan(fit)
				v.snap = true
			}
		}

		// Recompute target box after any interaction this frame
		effW, effH := fit.W*v.scale, fit.H*v.scale
		unrotW, unrotH := effW, effH
		if v.quarter%2 != 0 {
			unrotW, unrotH = effH, effW
		}
		turn := float32(v.quarter * 90)
		anim := motion.Smooth(160 * time.Millisecond)
		var animW, animH, animX, animY, animTurn float32
		if v.snap || reduceMotion {
			animW = layer.Jump("iv-w", unrotW)
			animH = layer.Jump("iv-h", unrotH)
			animX = layer.Jump("iv-x", v.panX)
			animY = layer.Jump("iv-y", v.panY)
			animTurn = layer.Jump("iv-rot", turn)
			v.snap = false
		} else {
			animW = layer.AnimateTo("iv-w", unrotW, anim)
			animH = layer.AnimateTo("iv-h", unrotH, anim)
			animX = layer.AnimateTo("iv-x", v.panX, anim)
			animY = layer.AnimateTo("iv-y", v.panY, anim)
			animTurn = layer.AnimateTo("iv-rot", turn, anim)
		}

		imgCenterX := fit.X + fit.W/2 + animX
		imgCenterY := fit.Y + fit.H/2 + animY
		onScreen := ui.Rect{
			X: imgCenterX - effW/2,
			Y: imgCenterY - effH/2,
			W: effW,
			H: effH,
		}

		if item.Src != nil && v.scale > 1.01 {
			if _, _, held := layer.Dragged(); held {
				layer.Cursor(ui.CursorGrabbing)
			} else {
				layer.Cursor(ui.CursorGrab)
			}
		}

		usedChrome := false
		chromeBtn := func(key string, svg *ui.SVG, tip string, disabled bool) bool {
			b := ui.ButtonBase(c.Key("iv-btn-"+key)).Label(tip).Size(32, 32).Radius(999).Center().
				Disabled(disabled).Transition(p.Transition)
			if disabled {
				b.Opacity(0.35).Cursor(ui.CursorNotAllowed)
			} else {
				b.Cursor(ui.CursorPointer)
				if b.Hovered() {
					b.Background(pillHover)
				}
			}
			b.Children(func() {
				ui.Icon(c, svg).FontSize(16.5).TextColor(pillFg)
			})
			overlay.Tooltip(c, b, tip, overlay.TooltipProps{})
			clicked := b.Clicked()
			usedChrome = usedChrome || clicked
			return clicked
		}

		layer.Children(func() {
			// 1. Centered Image / Loading / Error Stage
			switch {
			case v.loading:
				ui.Column(c).Absolute().Left(0).Top(0).Right(0).Bottom(0).Center().Gap(10).IgnoreInput(true).Children(func() {
					feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Middle}, nil)
					ui.Text(c, s.tr("Loading image…")).FontSize(13).TextColor(pillMuted)
				})
			case v.errMsg != "" || item.Src == nil:
				ui.Column(c).Absolute().Left(0).Top(0).Right(0).Bottom(0).Center().Gap(10).IgnoreInput(true).Children(func() {
					ui.Column(c).Padding(20, 26).Gap(8).Radius(12).AlignItems(ui.Center).
						Background(pillBg).Border(1, pillBorder).Children(func() {
						ui.Icon(c, kubai.ImageOff()).FontSize(26).TextColor(pillMuted)
						ui.Text(c, s.tr("Unable to load image")).FontSize(14).FontWeight(600).TextColor(pillFg)
						if v.errMsg != "" {
							ui.Text(c, truncateInline(v.errMsg, 120)).FontSize(12).TextColor(pillMuted)
						}
					})
				})
			default:
				ui.Box(c.Key(fmt.Sprintf("iv-frame-%d", v.index))).Absolute().
					Left(imgCenterX-animW/2).Top(imgCenterY-animH/2).Size(animW, animH).
					Radius(6).Background(ui.RGBA(255, 255, 255, 0.04)).Border(1, ui.RGBA(255, 255, 255, 0.12)).
					Shadow(0, 14, 44, 0, ui.RGBA(0, 0, 0, 0.48)).Rotate(animTurn).Clip().IgnoreInput(true).Transition(fade).
					Children(func() {
						ui.Image(c, item.Src).Fill().Fit(ui.Contain).Label(item.Name)
					})
			}

			// 2. Top Floating Info & Actions Header (respecting macOS traffic lights & Windows caption buttons)
			tb := c.TitleBar()
			hdrLeft := max(float32(20), tb.Left+16)
			hdrRight := max(float32(20), tb.Right+16)
			ui.Row(c).Absolute().Top(16).Left(hdrLeft).Right(hdrRight).AlignItems(ui.Center).Gap(12).Children(func() {
				// File info pill
				ui.Row(c).Height(38).Padding(0, 14).Gap(8).Radius(999).AlignItems(ui.Center).
					Shrink(1).MinWidth(0).MaxWidth(560).
					Background(pillBg).Border(1, pillBorder).Children(func() {
					if item.Name != "" {
						fileIconView(c, item.Name, 14.5)
						ui.Text(c, item.Name).FontSize(12.5).FontWeight(580).TextColor(pillFg).
							SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
					}
					if origW > 0 && origH > 0 {
						ui.Text(c, "·").FontSize(11).TextColor(pillMuted).Shrink(0)
						ui.Text(c, fmt.Sprintf("%d × %d", int(math.Round(float64(origW))), int(math.Round(float64(origH))))).
							Font(p.CodeFont).FontFeatures("tnum").FontSize(11.5).TextColor(pillMuted).SingleLine().Shrink(0)
					}
					if sz := formatByteSize(item.SizeBytes); sz != "" {
						ui.Text(c, "·").FontSize(11).TextColor(pillMuted).Shrink(0)
						ui.Text(c, sz).Font(p.CodeFont).FontFeatures("tnum").FontSize(11.5).TextColor(pillMuted).SingleLine().Shrink(0)
					}
					if len(v.items) > 1 {
						ui.Text(c, "·").FontSize(11).TextColor(pillMuted).Shrink(0)
						ui.Text(c, fmt.Sprintf("%d / %d", v.index+1, len(v.items))).
							Font(p.CodeFont).FontFeatures("tnum").FontSize(11.5).FontWeight(600).TextColor(pillFg).SingleLine().Shrink(0)
					}
				})

				ui.Spacer(c)

				// Top-right action pill
				ui.Row(c).Height(38).Padding(3, 5).Gap(2).Radius(999).AlignItems(ui.Center).Shrink(0).
					Background(pillBg).Border(1, pillBorder).Children(func() {
					if item.Path != "" {
						if chromeBtn("copy", kubai.Copy(), s.tr("Copy path"), false) {
							c.WriteClipboard(item.Path)
						}
						if chromeBtn("reveal", kubai.FolderOpen(), s.tr("Reveal in folder"), false) {
							s.revealFileInOS(item.Path)
						}
						if chromeBtn("ext", kubai.ExternalLink(), s.tr("Open with system app"), false) {
							s.openFolderInOS(item.Path)
						}
						ui.Box(c).Width(1).Height(18).Margin(0, 3).Background(pillBorder)
					}
					if chromeBtn("close", kubai.X(), s.tr("Close")+" (Esc)", false) {
						s.closeImageViewer()
					}
				})
			})

			// 3. Left / Right Gallery Navigation Pills
			if len(v.items) > 1 {
				if v.index > 0 {
					ui.Column(c).Absolute().Left(20).Top(0).Bottom(0).Justify(ui.Center).Children(func() {
						ui.Row(c).Padding(4).Radius(999).Background(pillBg).Border(1, pillBorder).Children(func() {
							if chromeBtn("prev", kubai.ChevronLeft(), s.tr("Previous image")+" (←)", false) {
								s.showViewerIndex(v.index - 1)
							}
						})
					})
				}
				if v.index < len(v.items)-1 {
					ui.Column(c).Absolute().Right(20).Top(0).Bottom(0).Justify(ui.Center).Children(func() {
						ui.Row(c).Padding(4).Radius(999).Background(pillBg).Border(1, pillBorder).Children(func() {
							if chromeBtn("next", kubai.ChevronRight(), s.tr("Next image")+" (→)", false) {
								s.showViewerIndex(v.index + 1)
							}
						})
					})
				}
			}

			// 4. Bottom Floating Zoom & Transform Toolbar
			if item.Src != nil {
				ui.Row(c).Absolute().Bottom(20).Left(0).Right(0).Justify(ui.Center).Children(func() {
					ui.Row(c).Height(42).Padding(4, 8).Gap(2).Radius(999).AlignItems(ui.Center).
						Background(pillBg).Border(1, pillBorder).Children(func() {
						if chromeBtn("rot-l", kubai.RotateCcw(), s.tr("Rotate left"), false) {
							v.quarter--
							v.resetTransform()
							v.snap = false
						}
						if chromeBtn("rot-r", kubai.RotateCw(), s.tr("Rotate right")+" (R)", false) {
							v.quarter++
							v.resetTransform()
							v.snap = false
						}
						ui.Box(c).Width(1).Height(18).Margin(0, 4).Background(pillBorder)
						if chromeBtn("zoom-out", kubai.ZoomOut(), s.tr("Zoom out")+" (-)", v.scale <= viewerMinScale+0.01) {
							v.zoomTo(fit, v.scale/viewerZoomStep, cx, cy)
							v.snap = false
						}
						pctBtn := ui.ButtonBase(c.Key("iv-btn-pct")).Label(s.tr("Fit to screen")).
							Height(30).MinWidth(54).Padding(0, 8).Radius(999).Center().
							Cursor(ui.CursorPointer).Transition(p.Transition)
						if pctBtn.Hovered() {
							pctBtn.Background(pillHover)
						}
						pctBtn.Children(func() {
							ui.Text(c, fmt.Sprintf("%d%%", actualPct)).Font(p.CodeFont).FontFeatures("tnum").
								FontSize(12).FontWeight(580).TextColor(pillFg).SingleLine()
						})
						overlay.Tooltip(c, pctBtn, s.tr("Fit to screen")+" (0)", overlay.TooltipProps{})
						if pctBtn.Clicked() {
							usedChrome = true
							v.resetTransform()
							v.snap = false
						}
						if chromeBtn("zoom-in", kubai.ZoomIn(), s.tr("Zoom in")+" (+)", v.scale >= viewerMaxScale-0.01) {
							v.zoomTo(fit, v.scale*viewerZoomStep, cx, cy)
							v.snap = false
						}
						ui.Box(c).Width(1).Height(18).Margin(0, 4).Background(pillBorder)
						atNatural := math.Abs(float64(v.scale-naturalScale)) <= 0.02
						if atNatural && naturalScale > 1.02 {
							if chromeBtn("fit", kubai.Minimize2(), s.tr("Fit to screen")+" (0)", false) {
								v.resetTransform()
								v.snap = false
							}
						} else if naturalScale > 1.02 {
							if chromeBtn("actual", kubai.Maximize2(), s.tr("Actual size")+" (1)", false) {
								v.zoomTo(fit, naturalScale, cx, cy)
								v.snap = false
							}
						} else {
							if chromeBtn("reset", kubai.Minimize2(), s.tr("Fit to screen")+" (0)", math.Abs(float64(v.scale-1)) <= 0.01 && v.quarter%4 == 0) {
								v.quarter = 0
								v.resetTransform()
								v.snap = false
							}
						}
					})
				})
			}
		})

		// Click outside image closes viewer; double-click on image toggles zoom
		if !usedChrome && layer.Clicked() {
			px, py, _ := layer.PointerPosition()
			onImage := item.Src != nil &&
				px >= onScreen.X && px <= onScreen.X+onScreen.W &&
				py >= onScreen.Y && py <= onScreen.Y+onScreen.H
			if !onImage {
				s.closeImageViewer()
				return
			}
			now := time.Now()
			dx := px - v.lastPos[0]
			dy := py - v.lastPos[1]
			isDbl := !v.lastClick.IsZero() && now.Sub(v.lastClick) <= 320*time.Millisecond && dx*dx+dy*dy <= 36
			if isDbl {
				v.lastClick = time.Time{}
				if v.scale > 1.05 {
					v.resetTransform()
				} else {
					v.zoomTo(fit, max(2.0, naturalScale), px, py)
				}
				v.snap = false
			} else {
				v.lastClick = now
				v.lastPos = [2]float32{px, py}
			}
		}
	})
}
