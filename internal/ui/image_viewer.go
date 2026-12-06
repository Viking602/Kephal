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

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

const (
	maxPreviewImageBytes  = 32 << 20 // 32 MiB
	viewerMinScale        = 0.25
	viewerMaxScale        = 8.0
	viewerZoomStep        = 1.35
	viewerWheelSens       = 0.0022
	viewerChromeTop       = 68
	viewerChromeBottom    = 76
	viewerSideMargin      = 32
	viewerOpenMorphDur    = 320 * time.Millisecond // desktop = 2/3 of mobile 480ms
	viewerCloseMorphDur   = 260 * time.Millisecond
	viewerKeyOpenDur      = 230 * time.Millisecond
	viewerKeyCloseDur     = 200 * time.Millisecond
	viewerGallerySlideDur = 200 * time.Millisecond
	viewerGalleryKeyDur   = 155 * time.Millisecond
	viewerTargetRadius    = float32(6)
)

// imageViewerMorphSnapshot exposes live shared-element morph and gallery transition state
// for headless continuity tests (testImageViewerObserver is nil in production).
type imageViewerMorphSnapshot struct {
	Open           bool
	Closing        bool
	MorphActive    bool
	HasOrigin      bool
	GallerySliding bool
	K              float32
	BackdropAlpha  float32
	ChromeAlpha    float32
	ImageAlpha     float32
	Scale          float32
	TranslateX     float32
	TranslateY     float32
	ScreenRadius   float32
	GalleryOffsetX float32
	OriginRect     ui.Rect
	FitRect        ui.Rect
}

var testImageViewerObserver func(snap imageViewerMorphSnapshot)

// isPreviewableImagePath reports whether p has an image file extension that
// Kephal's built-in image viewer can render natively.
func isPreviewableImagePath(p string) bool {
	switch strings.ToLower(filepath.Ext(strings.TrimSpace(p))) {
	case ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".ico", ".svg":
		return true
	default:
		return false
	}
}

type cachedPreviewImage struct {
	src       ui.ImageSource
	size      int64
	modTime   int64
	checkedAt time.Time
	err       error
}

var (
	previewImageMu       sync.RWMutex
	previewImageCache    = map[string]cachedPreviewImage{}
	previewImageInFlight = map[string]bool{}
)

const previewImageStatTTL = 2 * time.Second

// loadPreviewImageSource decodes a local raster or SVG image with mtime+size cache validation
// so updated screenshots on disk always refresh cleanly.
func loadPreviewImageSource(filePath string) (ui.ImageSource, int64, error) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return nil, 0, fmt.Errorf("empty image path")
	}
	now := time.Now()
	previewImageMu.RLock()
	if entry, ok := previewImageCache[p]; ok && now.Sub(entry.checkedAt) < previewImageStatTTL {
		previewImageMu.RUnlock()
		if entry.err != nil {
			return nil, entry.size, entry.err
		}
		if entry.src != nil {
			return entry.src, entry.size, nil
		}
	} else {
		previewImageMu.RUnlock()
	}

	st, err := os.Stat(p)
	if err != nil {
		previewImageMu.Lock()
		if len(previewImageCache) > 96 {
			clear(previewImageCache)
		}
		previewImageCache[p] = cachedPreviewImage{checkedAt: now, err: err}
		previewImageMu.Unlock()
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
		previewImageMu.Lock()
		entry.checkedAt = now
		previewImageCache[p] = entry
		previewImageMu.Unlock()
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
	if len(previewImageCache) > 96 {
		clear(previewImageCache)
	}
	previewImageCache[p] = cachedPreviewImage{src: src, size: st.Size(), modTime: mtime, checkedAt: now}
	previewImageMu.Unlock()
	return src, st.Size(), nil
}

// loadPreviewImageRender returns cached image sources immediately during UI layout/draw,
// decoding uncached files asynchronously in live desktop mode so 60-FPS frames never block on disk I/O.
func (s *desktop) loadPreviewImageRender(filePath string) (ui.ImageSource, int64, error) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return nil, 0, fmt.Errorf("empty image path")
	}
	now := time.Now()
	previewImageMu.RLock()
	entry, ok := previewImageCache[p]
	previewImageMu.RUnlock()
	if ok && now.Sub(entry.checkedAt) < previewImageStatTTL {
		if entry.err != nil {
			return nil, entry.size, entry.err
		}
		if entry.src != nil {
			return entry.src, entry.size, nil
		}
	}
	// Headless UI tests (s.win == nil && s.postOverride == nil) decode synchronously for deterministic single-frame assertions.
	if s == nil || s.ctx == nil || (s.win == nil && s.postOverride == nil) {
		return loadPreviewImageSource(p)
	}
	previewImageMu.Lock()
	if !previewImageInFlight[p] && len(previewImageInFlight) < 4 {
		previewImageInFlight[p] = true
		go func() {
			_, size, err := loadPreviewImageSource(p)
			previewImageMu.Lock()
			if err != nil {
				if len(previewImageCache) > 96 {
					clear(previewImageCache)
				}
				previewImageCache[p] = cachedPreviewImage{size: size, checkedAt: time.Now(), err: err}
			}
			delete(previewImageInFlight, p)
			previewImageMu.Unlock()
			s.post(func() {})
		}()
	}
	previewImageMu.Unlock()
	if ok && entry.src != nil {
		return entry.src, entry.size, nil
	}
	return nil, 0, nil
}

// cachedPreviewImageFast returns an already-decoded image from memory if still fresh.
func cachedPreviewImageFast(filePath string) (ui.ImageSource, int64, bool) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return nil, 0, false
	}
	now := time.Now()
	previewImageMu.RLock()
	entry, ok := previewImageCache[p]
	previewImageMu.RUnlock()
	if ok && entry.src != nil && now.Sub(entry.checkedAt) < previewImageStatTTL {
		return entry.src, entry.size, true
	}
	return nil, 0, false
}

type imageOriginEntry struct {
	Rect   ui.Rect
	Radius float32
	El     ui.Element
}

type imageViewerItem struct {
	Path         string
	Name         string
	Src          ui.ImageSource
	SizeBytes    int64
	OriginKey    string
	OriginRect   ui.Rect
	OriginRadius float32
	CopyText     string
	CopyTooltip  string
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

	// Shared-element thumbnail <-> lightbox continuity state.
	origins           map[string]imageOriginEntry
	morphActive       bool
	morphClosing      bool
	morphPendingStart bool
	morphStartAt      time.Time
	morphDur          time.Duration
	morphFromK        float32
	morphToK          float32
	morphCurK         float32
	morphOriginRect   ui.Rect
	morphOriginRadius float32
	morphHasOrigin    bool
	morphByKeyboard   bool
	closingItem       imageViewerItem
	closingScale      float32
	closingPanX       float32
	closingPanY       float32
	closingQuarter    int
	focusClosePending bool
	hadFocusWithin    bool
	restoreOriginKey  string

	// Directional gallery switch (<- / ->) state.
	slideActive       bool
	slidePendingStart bool
	slideStartAt      time.Time
	slideDur          time.Duration
	slideDir          float32
	slideByKeyboard   bool
}

func (s *desktop) registerImageOrigin(key string, el ui.Element, radius float32) {
	if key == "" {
		return
	}
	v := &s.imageViewer
	if v.origins == nil {
		v.origins = make(map[string]imageOriginEntry, 16)
	}
	r := el.Bounds()
	prev := v.origins[key]
	if r.W <= 0 || r.H <= 0 {
		r = prev.Rect
	}
	v.origins[key] = imageOriginEntry{
		Rect:   r,
		Radius: radius,
		El:     el,
	}
}

func (s *desktop) isImageOriginHidden(key string, reduceMotion bool) bool {
	if key == "" || reduceMotion {
		return false
	}
	v := &s.imageViewer
	if v.open && v.index >= 0 && v.index < len(v.items) {
		it := v.items[v.index]
		if it.OriginKey == key && v.quarter%4 == 0 && v.scale <= 1.05 {
			return true
		}
	}
	if v.morphClosing && v.morphHasOrigin && v.closingItem.OriginKey == key {
		return true
	}
	return false
}

func isRectVisibleInViewport(r, vp ui.Rect) bool {
	if r.W < 8 || r.H < 8 {
		return false
	}
	if vp.W <= 0 || vp.H <= 0 {
		return true
	}
	return r.X+r.W > 0 && r.X < vp.W && r.Y+r.H > 0 && r.Y < vp.H
}

func (s *desktop) resolveItemOrigin(it imageViewerItem, vp ui.Rect) (ui.Rect, float32, bool) {
	v := &s.imageViewer
	r := it.OriginRect
	rad := it.OriginRadius
	if it.OriginKey != "" && v.origins != nil {
		if reg, ok := v.origins[it.OriginKey]; ok && reg.Rect.W >= 8 && reg.Rect.H >= 8 {
			r = reg.Rect
			if reg.Radius > 0 {
				rad = reg.Radius
			}
		}
	}
	if rad <= 0 {
		rad = 10
	}
	if !isRectVisibleInViewport(r, vp) {
		return ui.Rect{}, rad, false
	}
	return r, rad, true
}

func (s *desktop) openImageViewer(items []imageViewerItem, startIdx int) {
	s.openImageViewerWithOrigin(items, startIdx, false)
}

func (s *desktop) openImageViewerWithOrigin(items []imageViewerItem, startIdx int, byKeyboard bool) {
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
		if copied[i].OriginKey != "" && s.imageViewer.origins != nil {
			if reg, ok := s.imageViewer.origins[copied[i].OriginKey]; ok {
				if copied[i].OriginRect.W <= 0 && reg.Rect.W > 0 {
					copied[i].OriginRect = reg.Rect
				}
				if copied[i].OriginRadius <= 0 && reg.Radius > 0 {
					copied[i].OriginRadius = reg.Radius
				}
			}
		}
	}
	v := &s.imageViewer
	wasSameClosing := v.morphClosing && v.morphActive &&
		copied[startIdx].OriginKey != "" && copied[startIdx].OriginKey == v.closingItem.OriginKey

	startK := float32(0)
	if wasSameClosing {
		// Interrupting close mid-flight takes over smoothly from the live frame.
		startK = clamp01(v.morphCurK)
	}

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

	origR, origRad, hasOrig := s.resolveItemOrigin(copied[startIdx], v.viewport)
	v.morphActive = true
	v.morphClosing = false
	v.morphPendingStart = true
	v.morphStartAt = time.Time{}
	v.morphFromK = startK
	v.morphToK = 1
	v.morphCurK = startK
	v.morphOriginRect = origR
	v.morphOriginRadius = origRad
	v.morphHasOrigin = hasOrig
	v.morphByKeyboard = byKeyboard
	v.focusClosePending = byKeyboard
	v.hadFocusWithin = false
	v.restoreOriginKey = copied[startIdx].OriginKey

	v.slideActive = false
	v.slidePendingStart = false
	v.slideDir = 0

	s.ensureViewerItemLoaded()
}

func (s *desktop) openImageFile(filePath, displayName string) {
	s.openImageFileFrom(filePath, displayName, "", ui.Rect{}, 0, false)
}

func (s *desktop) openImageFileFrom(filePath, displayName, originKey string, originRect ui.Rect, originRadius float32, byKeyboard bool) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return
	}
	if displayName == "" {
		displayName = filepath.Base(p)
	}
	s.openImageViewerWithOrigin([]imageViewerItem{{
		Path:         p,
		Name:         displayName,
		OriginKey:    originKey,
		OriginRect:   originRect,
		OriginRadius: originRadius,
	}}, 0, byKeyboard)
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
	s.openAttachmentGalleryFrom(atts, startIdx, "", 10, false)
}

func (s *desktop) openAttachmentGalleryFrom(atts []domain.Attachment, startIdx int, originPrefix string, originRadius float32, byKeyboard bool) {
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
		originKey := ""
		if originPrefix != "" {
			originKey = fmt.Sprintf("%s-%d-%s", originPrefix, i, att.ID)
		}
		items = append(items, imageViewerItem{
			Path:         att.Path,
			Name:         att.Name,
			Src:          bmp,
			SizeBytes:    att.SizeBytes,
			OriginKey:    originKey,
			OriginRadius: originRadius,
		})
	}
	if len(items) == 0 {
		return
	}
	s.openImageViewerWithOrigin(items, mappedStart, byKeyboard)
}

func (s *desktop) openWorkspaceImageGallery(t domain.Thread, pv *panelView, currentRelPath string) {
	s.openWorkspaceImageGalleryFrom(t, pv, currentRelPath, "", 10, false)
}

func (s *desktop) openWorkspaceImageGalleryFrom(t domain.Thread, pv *panelView, currentRelPath, originKey string, originRadius float32, byKeyboard bool) {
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
			it := imageViewerItem{
				Path: abs,
				Name: f.Name,
			}
			if f.Path == currentRelPath {
				startIdx = len(items)
				foundCur = true
				it.OriginKey = originKey
				it.OriginRadius = originRadius
			}
			items = append(items, it)
		}
	}
	if !foundCur {
		abs := filepath.Join(t.Worktree, filepath.FromSlash(currentRelPath))
		items = append([]imageViewerItem{{
			Path:         abs,
			Name:         filepath.Base(abs),
			OriginKey:    originKey,
			OriginRadius: originRadius,
		}}, items...)
		startIdx = 0
	}
	s.openImageViewerWithOrigin(items, startIdx, byKeyboard)
}

func (s *desktop) closeImageViewer() {
	s.closeImageViewerWith(false)
}

func (s *desktop) closeImageViewerWith(byKeyboard bool) {
	v := &s.imageViewer
	if !v.open {
		return
	}
	var curItem imageViewerItem
	hasItem := v.index >= 0 && v.index < len(v.items)
	if hasItem {
		curItem = v.items[v.index]
	}

	curK := float32(1)
	if v.morphActive && !v.morphClosing {
		curK = clamp01(v.morphCurK)
	}

	// Restore focus back to triggering thumbnail if opened by keyboard or focus was inside viewer.
	if (v.morphByKeyboard || v.hadFocusWithin || byKeyboard) && v.origins != nil {
		restoreKey := curItem.OriginKey
		if restoreKey == "" {
			restoreKey = v.restoreOriginKey
		}
		if reg, ok := v.origins[restoreKey]; ok && reg.Rect.W > 0 {
			reg.El.Focus()
		}
	}

	v.open = false
	v.loading = false
	v.errMsg = ""
	v.loadSeq++
	v.slideActive = false
	v.slidePendingStart = false

	if hasItem && curItem.Src != nil && curK > 0.02 {
		v.closingItem = curItem
		v.closingScale = v.scale
		v.closingPanX = v.panX
		v.closingPanY = v.panY
		v.closingQuarter = v.quarter
		canMorphBack := v.quarter%4 == 0 && v.scale <= 1.05
		origR, origRad, hasOrig := s.resolveItemOrigin(curItem, v.viewport)
		v.morphActive = true
		v.morphClosing = true
		v.morphPendingStart = true
		v.morphStartAt = time.Time{}
		v.morphFromK = curK
		v.morphToK = 0
		v.morphCurK = curK
		v.morphOriginRect = origR
		v.morphOriginRadius = origRad
		v.morphHasOrigin = canMorphBack && hasOrig
		v.morphByKeyboard = byKeyboard
	} else {
		v.morphActive = false
		v.morphClosing = false
		v.morphPendingStart = false
		v.morphCurK = 0
	}
}

func (s *desktop) showViewerIndex(idx int) {
	s.showViewerIndexWith(idx, false)
}

func (s *desktop) showViewerIndexWith(idx int, byKeyboard bool) {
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
	dir := float32(1)
	if idx < v.index {
		dir = -1
	}
	v.index = idx
	v.scale = 1
	v.panX = 0
	v.panY = 0
	v.quarter = 0
	v.snap = true
	v.errMsg = ""
	if v.items[idx].OriginKey != "" {
		v.restoreOriginKey = v.items[idx].OriginKey
	}
	v.slideActive = true
	v.slidePendingStart = true
	v.slideStartAt = time.Time{}
	v.slideDir = dir
	v.slideByKeyboard = byKeyboard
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
	closing := !v.open && v.morphClosing && v.morphActive
	if !v.open && !closing {
		return
	}
	var item imageViewerItem
	frameIdx := v.index
	if closing {
		item = v.closingItem
		frameIdx = -1
	} else {
		if len(v.items) == 0 {
			return
		}
		if v.index < 0 || v.index >= len(v.items) {
			v.index = 0
		}
		item = v.items[v.index]
		frameIdx = v.index
	}

	// Determine natural pixel size (unrotated for header display) and fitted viewport rect.
	origW, origH := ui.ImageSize(item.Src)
	winW, winH := c.Size()
	if winW > 0 && winH > 0 {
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
	now := c.Now()

	// Evaluate shared-element open/close morph progress along deterministic c.Now().
	morphK := float32(1)
	morphU := float32(1)
	if closing {
		morphK = 0
	}
	if v.morphActive {
		if v.morphPendingStart {
			v.morphPendingStart = false
			v.morphStartAt = now
			if origR, origRad, hasOrig := s.resolveItemOrigin(item, v.viewport); hasOrig {
				if !closing || (v.closingQuarter%4 == 0 && v.closingScale <= 1.05) {
					v.morphOriginRect = origR
					v.morphOriginRadius = origRad
					v.morphHasOrigin = true
				}
			}
			switch {
			case s.themeWave.active || p.Transition.Duration < 0:
				v.morphDur = 0
			case reduceMotion:
				v.morphDur = reduceMotionFadeDur
			case closing:
				base := viewerCloseMorphDur
				if v.morphByKeyboard {
					base = viewerKeyCloseDur
				}
				v.morphDur = time.Duration(float32(base) * max(float32(0.35), v.morphFromK))
			default:
				base := viewerOpenMorphDur
				if v.morphByKeyboard {
					base = viewerKeyOpenDur
				}
				v.morphDur = time.Duration(float32(base) * max(float32(0.35), 1-v.morphFromK))
			}
		}
		if v.morphDur <= 0 {
			morphU = 1
		} else {
			morphU = clamp01(float32(now.Sub(v.morphStartAt)) / float32(v.morphDur))
		}
		var eased float32
		if reduceMotion {
			eased = ui.EaseOut(morphU)
		} else {
			eased = motion.SoftEase(morphU)
		}
		morphK = v.morphFromK + (v.morphToK-v.morphFromK)*eased
		v.morphCurK = morphK
		if morphU >= 1 {
			v.morphActive = false
			v.morphCurK = v.morphToK
			if closing {
				v.morphClosing = false
				if testImageViewerObserver != nil {
					testImageViewerObserver(imageViewerMorphSnapshot{
						Open:         false,
						Closing:      false,
						MorphActive:  false,
						HasOrigin:    v.morphHasOrigin,
						K:            0,
						ScreenRadius: v.morphOriginRadius,
						OriginRect:   v.morphOriginRect,
						FitRect:      fit,
					})
				}
				return
			}
		} else {
			c.AnimationFrame()
		}
	} else {
		v.morphCurK = 1
	}

	// Evaluate staged backdrop, chrome, and image transform parameters (spec §3).
	backdropAlpha := float32(1)
	chromeAlpha := float32(1)
	imageAlpha := float32(1)
	morphScale := float32(1)
	morphTX := float32(0)
	morphTY := float32(0)
	screenRad := viewerTargetRadius
	canMorphGeometry := !reduceMotion && v.morphHasOrigin && item.Src != nil && fit.W > 1 && fit.H > 1

	if v.morphActive {
		switch {
		case reduceMotion:
			backdropAlpha = clamp01(morphK)
			chromeAlpha = clamp01(morphK)
			imageAlpha = clamp01(morphK)
		case !closing:
			backdropAlpha = clamp01(morphK)
			// Endpoint-only chrome fades in after ~48% of displacement completes (spec §3).
			chromeAlpha = clamp01((morphK - 0.48) / 0.52)
			if canMorphGeometry {
				if liveR, liveRad, ok := s.resolveItemOrigin(item, v.viewport); ok {
					v.morphOriginRect = liveR
					v.morphOriginRadius = liveRad
				}
				ox := v.morphOriginRect.X + v.morphOriginRect.W*0.5
				oy := v.morphOriginRect.Y + v.morphOriginRect.H*0.5
				fx := fit.X + fit.W*0.5
				fy := fit.Y + fit.H*0.5
				morphTX = (ox - fx) * (1 - morphK)
				morphTY = (oy - fy) * (1 - morphK)
				s0 := clampF32(min(v.morphOriginRect.W/fit.W, v.morphOriginRect.H/fit.H), 0.05, 1.0)
				morphScale = s0 + (1-s0)*morphK
				screenRad = v.morphOriginRadius + (viewerTargetRadius-v.morphOriginRadius)*morphK
				imageAlpha = 1
			} else {
				morphScale = 0.94 + 0.06*morphK
				imageAlpha = clamp01(morphU / 0.35)
			}
		default: // closing
			// Origin-only lightbox chrome fades out within the first 30% of closing (spec §3).
			chromeAlpha = clamp01(1 - morphU/0.30)
			backdropAlpha = clamp01(1 - morphU/0.72)
			if canMorphGeometry {
				if liveR, liveRad, ok := s.resolveItemOrigin(item, v.viewport); ok {
					v.morphOriginRect = liveR
					v.morphOriginRadius = liveRad
				}
				ox := v.morphOriginRect.X + v.morphOriginRect.W*0.5
				oy := v.morphOriginRect.Y + v.morphOriginRect.H*0.5
				fx := fit.X + fit.W*0.5
				fy := fit.Y + fit.H*0.5
				morphTX = (ox - fx) * (1 - morphK)
				morphTY = (oy - fy) * (1 - morphK)
				s0 := clampF32(min(v.morphOriginRect.W/fit.W, v.morphOriginRect.H/fit.H), 0.05, 1.0)
				morphScale = s0 + (1-s0)*morphK
				screenRad = v.morphOriginRadius + (viewerTargetRadius-v.morphOriginRadius)*morphK
				imageAlpha = 1
			} else {
				morphScale = 0.94 + 0.06*morphK
				imageAlpha = clamp01(morphK)
			}
		}
	}

	// Evaluate directional gallery slide (<- / ->).
	galleryOffsetX := float32(0)
	galleryAlpha := float32(1)
	if v.slideActive && !closing {
		if v.slidePendingStart {
			v.slidePendingStart = false
			v.slideStartAt = now
			switch {
			case s.themeWave.active || p.Transition.Duration < 0:
				v.slideDur = 0
			case reduceMotion:
				v.slideDur = reduceMotionFadeDur
			case v.slideByKeyboard:
				v.slideDur = viewerGalleryKeyDur
			default:
				v.slideDur = viewerGallerySlideDur
			}
		}
		su := float32(1)
		if v.slideDur > 0 {
			su = clamp01(float32(now.Sub(v.slideStartAt)) / float32(v.slideDur))
		}
		if su >= 1 {
			v.slideActive = false
		} else {
			c.AnimationFrame()
			if reduceMotion {
				galleryAlpha = ui.EaseOut(su)
			} else {
				sk := motion.SoftEase(su)
				galleryOffsetX = (1 - sk) * 32 * v.slideDir
				galleryAlpha = 0.25 + 0.75*sk
			}
		}
	}

	if testImageViewerObserver != nil {
		testImageViewerObserver(imageViewerMorphSnapshot{
			Open:           v.open,
			Closing:        closing,
			MorphActive:    v.morphActive,
			HasOrigin:      canMorphGeometry,
			GallerySliding: v.slideActive,
			K:              morphK,
			BackdropAlpha:  backdropAlpha,
			ChromeAlpha:    chromeAlpha,
			ImageAlpha:     clamp01(imageAlpha * galleryAlpha),
			Scale:          morphScale,
			TranslateX:     morphTX,
			TranslateY:     morphTY,
			ScreenRadius:   screenRad,
			GalleryOffsetX: galleryOffsetX,
			OriginRect:     v.morphOriginRect,
			FitRect:        fit,
		})
	}

	ui.Overlay(c, func() {
		layer := ui.Box(c.Key("kephal-image-lightbox")).Absolute().Left(0).Top(0).Right(0).Bottom(0).
			Background(scaleColorAlpha(backdropCol, backdropAlpha)).Cursor(ui.CursorDefault)
		if closing {
			layer.IgnoreInput(true)
		} else if layer.FocusWithin() {
			v.hadFocusWithin = true
		}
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

		if !closing {
			// Keyboard shortcuts
			switch {
			case layer.OverlayShortcut(0, ui.KeyEscape):
				s.closeImageViewerWith(true)
				c.After(0)
			case layer.OverlayShortcut(0, ui.KeyLeft) && v.index > 0:
				s.showViewerIndexWith(v.index-1, true)
			case layer.OverlayShortcut(0, ui.KeyRight) && v.index < len(v.items)-1:
				s.showViewerIndexWith(v.index+1, true)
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
		}

		// Recompute target box after any interaction this frame
		curScale := v.scale
		curPanX := v.panX
		curPanY := v.panY
		curQuarter := v.quarter
		if closing {
			curScale = v.closingScale
			curPanX = v.closingPanX
			curPanY = v.closingPanY
			curQuarter = v.closingQuarter
		}
		effW, effH := fit.W*curScale, fit.H*curScale
		unrotW, unrotH := effW, effH
		if curQuarter%2 != 0 {
			unrotW, unrotH = effH, effW
		}
		turn := float32(curQuarter * 90)
		anim := motion.Smooth(160 * time.Millisecond)
		var animW, animH, animX, animY, animTurn float32
		if closing || v.snap || reduceMotion {
			animW = layer.Jump("iv-w", unrotW)
			animH = layer.Jump("iv-h", unrotH)
			animX = layer.Jump("iv-x", curPanX)
			animY = layer.Jump("iv-y", curPanY)
			animTurn = layer.Jump("iv-rot", turn)
			v.snap = false
		} else {
			animW = layer.AnimateTo("iv-w", unrotW, anim)
			animH = layer.AnimateTo("iv-h", unrotH, anim)
			animX = layer.AnimateTo("iv-x", curPanX, anim)
			animY = layer.AnimateTo("iv-y", curPanY, anim)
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

		if !closing && item.Src != nil && v.scale > 1.01 {
			if _, _, held := layer.Dragged(); held {
				layer.Cursor(ui.CursorGrabbing)
			} else {
				layer.Cursor(ui.CursorGrab)
			}
		}

		usedChrome := false
		chromeBtn := func(key string, svg *ui.SVG, tip string, disabled bool) (ui.Element, bool) {
			b := ui.ButtonBase(c.Key("iv-btn-"+key)).Label(tip).Size(32, 32).Radius(999).Center().
				Disabled(disabled || closing).Transition(p.Transition)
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
			if !closing && !b.Focused() {
				overlay.Tooltip(c, b, tip, overlay.TooltipProps{})
			}
			clicked := !closing && b.Clicked()
			usedChrome = usedChrome || clicked
			return b, clicked
		}

		layer.Children(func() {
			// 1. Centered Image / Loading / Error Stage (pure GPU transform morph, zero reflow)
			switch {
			case !closing && v.loading:
				stBox := ui.Column(c).Absolute().Left(0).Top(0).Right(0).Bottom(0).Center().Gap(10).IgnoreInput(true)
				if imageAlpha < 0.999 {
					stBox.Opacity(imageAlpha)
				}
				stBox.Children(func() {
					feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Middle}, nil)
					ui.Text(c, s.tr("Loading image…")).FontSize(13).TextColor(pillMuted)
				})
			case (!closing && v.errMsg != "") || item.Src == nil:
				errWrap := ui.Column(c).Absolute().Left(0).Top(0).Right(0).Bottom(0).Center().Gap(10).IgnoreInput(true)
				if imageAlpha < 0.999 {
					errWrap.Opacity(imageAlpha)
				}
				if absF32(morphScale-1) > 0.001 {
					errWrap.Scale(morphScale, morphScale)
				}
				errWrap.Children(func() {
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
				elRad := screenRad / max(morphScale, 0.12)
				borderAlpha := float32(0.12) * clamp01(morphK)
				shadowAlpha := float32(0.48) * clamp01(morphK)
				frame := ui.Box(c.Key(fmt.Sprintf("iv-frame-%d", frameIdx))).Absolute().
					Left(imgCenterX-animW/2).Top(imgCenterY-animH/2).Size(animW, animH).
					Radius(elRad).Background(ui.RGBA(255, 255, 255, 0.04*clamp01(morphK))).
					Border(1, ui.RGBA(255, 255, 255, borderAlpha)).
					Shadow(0, 14, 44, 0, ui.RGBA(0, 0, 0, shadowAlpha)).
					Clip().IgnoreInput(true)
				// MyGo composes transforms via t.Then(next) (= next * t), so Rotate and
				// Scale MUST precede Translate; calling Translate before Scale shrinks the
				// translation vector by morphScale and pulls the flying image off the thumbnail.
				if animTurn != 0 {
					frame.Rotate(animTurn)
				}
				if absF32(morphScale-1) > 0.001 {
					frame.Scale(morphScale, morphScale)
				}
				tx := morphTX + galleryOffsetX
				if tx != 0 || morphTY != 0 {
					frame.Translate(tx, morphTY)
				}
				finalImgAlpha := clamp01(imageAlpha * galleryAlpha)
				if finalImgAlpha < 0.999 {
					frame.Opacity(finalImgAlpha)
				}
				frame.Children(func() {
					ui.Image(c, item.Src).Fill().Fit(ui.Contain).Label(item.Name)
				})
			}

			if closing && chromeAlpha <= 0.01 {
				return
			}

			// 2. Top Floating Info & Actions Header (respecting macOS traffic lights & Windows caption buttons)
			tb := c.TitleBar()
			hdrLeft := max(float32(20), tb.Left+16)
			hdrRight := max(float32(20), tb.Right+16)
			hdrRow := ui.Row(c).Absolute().Top(16).Left(hdrLeft).Right(hdrRight).AlignItems(ui.Center).Gap(12)
			if chromeAlpha < 0.999 {
				hdrRow.Opacity(chromeAlpha)
			}
			if closing {
				hdrRow.IgnoreInput(true)
			}
			hdrRow.Children(func() {
				// File info pill
				ui.Row(c).Height(38).Padding(0, 14).Gap(8).Radius(999).AlignItems(ui.Center).
					Shrink(1).MinWidth(0).MaxWidth(560).
					Background(pillBg).Border(1, pillBorder).Children(func() {
					if item.Name != "" {
						if item.Path == "" && item.CopyText != "" {
							ui.Image(c, fileIconSVG).Size(14.5, 14.5).Fit(ui.Contain).Shrink(0)
						} else {
							fileIconView(c, item.Name, 14.5)
						}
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
					if !closing && len(v.items) > 1 {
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
						if _, ok := chromeBtn("copy", kubai.Copy(), s.tr("Copy path"), false); ok {
							c.WriteClipboard(item.Path)
						}
						if _, ok := chromeBtn("reveal", kubai.FolderOpen(), s.tr("Reveal in folder"), false); ok {
							s.revealFileInOS(item.Path)
						}
						if _, ok := chromeBtn("ext", kubai.ExternalLink(), s.tr("Open with system app"), false); ok {
							s.openFolderInOS(item.Path)
						}
						ui.Box(c).Width(1).Height(18).Margin(0, 3).Background(pillBorder)
					} else if item.CopyText != "" {
						tip := item.CopyTooltip
						if tip == "" {
							tip = s.tr("Copy")
						}
						if _, ok := chromeBtn("copy-src", kubai.Copy(), tip, false); ok {
							c.WriteClipboard(item.CopyText)
						}
						ui.Box(c).Width(1).Height(18).Margin(0, 3).Background(pillBorder)
					}
					closeEl, closeClicked := chromeBtn("close", kubai.X(), s.tr("Close")+" (Esc)", false)
					if v.focusClosePending && !closing {
						v.focusClosePending = false
						closeEl.Focus()
					}
					if closeClicked {
						s.closeImageViewerWith(closeEl.FocusVisible())
					}
				})
			})

			// 3. Left / Right Gallery Navigation Pills
			if !closing && len(v.items) > 1 {
				if v.index > 0 {
					prevWrap := ui.Column(c).Absolute().Left(20).Top(0).Bottom(0).Justify(ui.Center)
					if chromeAlpha < 0.999 {
						prevWrap.Opacity(chromeAlpha)
					}
					prevWrap.Children(func() {
						ui.Row(c).Padding(4).Radius(999).Background(pillBg).Border(1, pillBorder).Children(func() {
							if el, ok := chromeBtn("prev", kubai.ChevronLeft(), s.tr("Previous image")+" (←)", false); ok {
								s.showViewerIndexWith(v.index-1, el.FocusVisible())
							}
						})
					})
				}
				if v.index < len(v.items)-1 {
					nextWrap := ui.Column(c).Absolute().Right(20).Top(0).Bottom(0).Justify(ui.Center)
					if chromeAlpha < 0.999 {
						nextWrap.Opacity(chromeAlpha)
					}
					nextWrap.Children(func() {
						ui.Row(c).Padding(4).Radius(999).Background(pillBg).Border(1, pillBorder).Children(func() {
							if el, ok := chromeBtn("next", kubai.ChevronRight(), s.tr("Next image")+" (→)", false); ok {
								s.showViewerIndexWith(v.index+1, el.FocusVisible())
							}
						})
					})
				}
			}

			// 4. Bottom Floating Zoom & Transform Toolbar
			if item.Src != nil {
				btmRow := ui.Row(c).Absolute().Bottom(20).Left(0).Right(0).Justify(ui.Center)
				if chromeAlpha < 0.999 {
					btmRow.Opacity(chromeAlpha)
				}
				if closing {
					btmRow.IgnoreInput(true)
				}
				btmRow.Children(func() {
					ui.Row(c).Height(42).Padding(4, 8).Gap(2).Radius(999).AlignItems(ui.Center).
						Background(pillBg).Border(1, pillBorder).Children(func() {
						if _, ok := chromeBtn("rot-l", kubai.RotateCcw(), s.tr("Rotate left"), false); ok {
							v.quarter--
							v.resetTransform()
							v.snap = false
						}
						if _, ok := chromeBtn("rot-r", kubai.RotateCw(), s.tr("Rotate right")+" (R)", false); ok {
							v.quarter++
							v.resetTransform()
							v.snap = false
						}
						ui.Box(c).Width(1).Height(18).Margin(0, 4).Background(pillBorder)
						if _, ok := chromeBtn("zoom-out", kubai.ZoomOut(), s.tr("Zoom out")+" (-)", v.scale <= viewerMinScale+0.01); ok {
							v.zoomTo(fit, v.scale/viewerZoomStep, cx, cy)
							v.snap = false
						}
						pctBtn := ui.ButtonBase(c.Key("iv-btn-pct")).Label(s.tr("Fit to screen")).
							Height(30).MinWidth(54).Padding(0, 8).Radius(999).Center().
							Disabled(closing).Cursor(ui.CursorPointer).Transition(p.Transition)
						if pctBtn.Hovered() {
							pctBtn.Background(pillHover)
						}
						pctBtn.Children(func() {
							ui.Text(c, fmt.Sprintf("%d%%", actualPct)).Font(p.CodeFont).FontFeatures("tnum").
								FontSize(12).FontWeight(580).TextColor(pillFg).SingleLine()
						})
						if !closing {
							overlay.Tooltip(c, pctBtn, s.tr("Fit to screen")+" (0)", overlay.TooltipProps{})
						}
						if !closing && pctBtn.Clicked() {
							usedChrome = true
							v.resetTransform()
							v.snap = false
						}
						if _, ok := chromeBtn("zoom-in", kubai.ZoomIn(), s.tr("Zoom in")+" (+)", v.scale >= viewerMaxScale-0.01); ok {
							v.zoomTo(fit, v.scale*viewerZoomStep, cx, cy)
							v.snap = false
						}
						ui.Box(c).Width(1).Height(18).Margin(0, 4).Background(pillBorder)
						atNatural := math.Abs(float64(v.scale-naturalScale)) <= 0.02
						if atNatural && naturalScale > 1.02 {
							if _, ok := chromeBtn("fit", kubai.Minimize2(), s.tr("Fit to screen")+" (0)", false); ok {
								v.resetTransform()
								v.snap = false
							}
						} else if naturalScale > 1.02 {
							if _, ok := chromeBtn("actual", kubai.Maximize2(), s.tr("Actual size")+" (1)", false); ok {
								v.zoomTo(fit, naturalScale, cx, cy)
								v.snap = false
							}
						} else {
							if _, ok := chromeBtn("reset", kubai.Minimize2(), s.tr("Fit to screen")+" (0)", math.Abs(float64(v.scale-1)) <= 0.01 && v.quarter%4 == 0); ok {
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
		if !closing && !usedChrome && layer.Clicked() {
			px, py, _ := layer.PointerPosition()
			onImage := item.Src != nil &&
				px >= onScreen.X && px <= onScreen.X+onScreen.W &&
				py >= onScreen.Y && py <= onScreen.Y+onScreen.H
			if !onImage {
				s.closeImageViewerWith(false)
				return
			}
			nowT := time.Now()
			dx := px - v.lastPos[0]
			dy := py - v.lastPos[1]
			isDbl := !v.lastClick.IsZero() && nowT.Sub(v.lastClick) <= 320*time.Millisecond && dx*dx+dy*dy <= 36
			if isDbl {
				v.lastClick = time.Time{}
				if v.scale > 1.05 {
					v.resetTransform()
				} else {
					v.zoomTo(fit, max(2.0, naturalScale), px, py)
				}
				v.snap = false
			} else {
				v.lastClick = nowT
				v.lastPos = [2]float32{px, py}
			}
		}
	})
}
