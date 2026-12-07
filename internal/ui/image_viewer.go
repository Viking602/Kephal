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

	"github.com/egoist/mygo/style"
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
			s.post(s.bumpImageViewer)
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
	open     bool
	items    []imageViewerItem
	index    int
	scale    float32
	panX     float32
	panY     float32
	quarter  int
	viewport ui.Rect
	snap     bool
	loading  bool
	errMsg   string
	loadSeq  uint64

	// Shared-element thumbnail <-> lightbox continuity state.
	origins           map[string]imageOriginEntry
	morphActive       bool
	morphClosing      bool
	morphPendingStart bool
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
	restoreOriginKey  string

	// Directional gallery switch (<- / ->) state.
	slideActive       bool
	slidePendingStart bool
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
	v.origins[key] = imageOriginEntry{Rect: v.origins[key].Rect, Radius: radius, El: el}
	ui.Watch(el.Size().Get, func(_, _ ui.Size) {
		if r := el.Bounds(); r.W > 0 && r.H > 0 && v.origins[key].El == el {
			v.origins[key] = imageOriginEntry{Rect: r, Radius: radius, El: el}
		}
	})
}

func (s *desktop) isImageOriginHidden(key string, reduceMotion bool) bool {
	if key == "" || reduceMotion {
		return false
	}
	rx := s.rxInit()
	_ = rx.imageViewerRev.Get()
	v := &s.imageViewer
	if rx.imageViewerOpen.Get() && v.index >= 0 && v.index < len(v.items) {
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
		if reg, ok := v.origins[it.OriginKey]; ok {
			bounds := reg.El.Bounds()
			if bounds.W < 8 || bounds.H < 8 {
				bounds = reg.Rect
			}
			if bounds.W >= 8 && bounds.H >= 8 {
				r = bounds
				if reg.Radius > 0 {
					rad = reg.Radius
				}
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

	v.loadSeq++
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
	v.morphFromK = startK
	v.morphToK = 1
	v.morphCurK = startK
	v.morphOriginRect = origR
	v.morphOriginRadius = origRad
	v.morphHasOrigin = hasOrig
	v.morphByKeyboard = byKeyboard
	v.focusClosePending = byKeyboard
	v.restoreOriginKey = copied[startIdx].OriginKey

	v.slideActive = false
	v.slidePendingStart = false
	v.slideDir = 0

	s.setImageViewerOpen(true)
	s.ensureViewerItemLoaded()
	s.bumpImageViewer()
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

	// For a keyboard-opened gallery, return focus to the current thumbnail.
	// The modal restores the original pointer focus with its existing modality.
	if v.morphByKeyboard && v.origins != nil {
		restoreKey := curItem.OriginKey
		if restoreKey == "" {
			restoreKey = v.restoreOriginKey
		}
		if reg, ok := v.origins[restoreKey]; ok && reg.El.Valid() {
			reg.El.Focus()
		}
	}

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
	s.setImageViewerOpen(false)
	s.bumpImageViewer()
}

func (s *desktop) showViewerIndex(idx int) {
	s.showViewerIndexWith(idx, false)
}

func (s *desktop) showViewerIndexWith(idx int, byKeyboard bool) {
	v := &s.imageViewer
	if !v.open || len(v.items) == 0 {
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
	v.loadSeq++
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
	v.slideDir = dir
	v.slideByKeyboard = byKeyboard
	s.ensureViewerItemLoaded()
	s.bumpImageViewer()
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
			if !v.open || v.loadSeq != seq || v.index != idx || idx >= len(v.items) || v.items[idx].Path != path {
				return
			}
			defer s.bumpImageViewer()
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

func (v *imageLightboxState) fitRect(src ui.ImageSource) ui.Rect {
	return fitViewerImage(src, v.quarter, v.viewport)
}

func fitViewerImage(src ui.ImageSource, quarter int, viewport ui.Rect) ui.Rect {
	nw, nh := ui.ImageSize(src)
	if quarter%2 != 0 {
		nw, nh = nh, nw
	}
	vw, vh := viewport.W, viewport.H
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

// The closing surface stays visible without taking input, so its source can
// reopen the viewer while the image is still returning to the thumbnail.
func (s *desktop) imageViewerOverlay() {
	rx := s.rxInit()
	ui.Show(rx.imageViewerOpen.Get, func() {
		s.renderImageViewer(false)
	}, func() {
		ui.Show(func() bool {
			_ = rx.imageViewerRev.Get()
			return s.imageViewer.morphClosing && s.imageViewer.morphActive
		}, func() {
			s.renderImageViewer(true)
		})
	})
}

type viewerImageTransform struct {
	fit         ui.Rect
	scale, x, y float32
	quarter     int
}

func (s *desktop) renderImageViewer(closing bool) {
	c := ui.Current()
	v := &s.imageViewer
	rx := s.rxInit()
	revision := rx.imageViewerRev.Get
	item := ui.NewMemo(func() imageViewerItem {
		_ = revision()
		if closing {
			return v.closingItem
		}
		if v.index >= 0 && v.index < len(v.items) {
			return v.items[v.index]
		}
		return imageViewerItem{}
	})
	transform := ui.NewMemo(func() viewerImageTransform {
		_ = revision()
		sz := c.Size().Get()
		scale, x, y, quarter := v.scale, v.panX, v.panY, v.quarter
		if closing {
			scale, x, y, quarter = v.closingScale, v.closingPanX, v.closingPanY, v.closingQuarter
		}
		viewport := ui.Rect{W: sz.Width, H: sz.Height}
		return viewerImageTransform{fitViewerImage(item.Get().Src, quarter, viewport), scale, x, y, quarter}
	})
	ui.Watch(c.Size().Get, func(sz, _ ui.Size) {
		v.viewport = ui.Rect{W: sz.Width, H: sz.Height}
		if !closing && item.Peek().Src != nil {
			x, y := v.panX, v.panY
			v.clampPan(v.fitRect(item.Peek().Src))
			if v.panX != x || v.panY != y {
				v.snap = true
				s.bumpImageViewer()
			}
		}
	})

	morph := ui.NewAnimated(1, ui.Animation{})
	slide := ui.NewAnimated(1, ui.Animation{})
	ui.Watch(revision, func(_, _ uint64) {
		rm := s.reduceMotionPeek()
		instant := s.themeWaveActivePeek() || rx.themeSnapActive.Peek() || (!rm && s.palPeek().InstantTransition)
		if v.morphPendingStart {
			v.morphPendingStart = false
			dur, remaining := viewerOpenMorphDur, 1-v.morphFromK
			if v.morphByKeyboard {
				dur = viewerKeyOpenDur
			}
			if closing {
				dur, remaining = viewerCloseMorphDur, v.morphFromK
				if v.morphByKeyboard {
					dur = viewerKeyCloseDur
				}
			}
			dur = time.Duration(float32(dur) * max(0.35, remaining))
			if rm {
				dur = reduceMotionFadeDur
			}
			startViewerAnimation(morph, dur, instant, rm)
		}
		if !closing && v.slidePendingStart {
			v.slidePendingStart = false
			dur := viewerGallerySlideDur
			if v.slideByKeyboard {
				dur = viewerGalleryKeyDur
			}
			if rm {
				dur = reduceMotionFadeDur
			}
			startViewerAnimation(slide, dur, instant, rm)
		}
	})
	ui.Watch(morph.Get, func(u, _ float32) {
		if !v.morphActive {
			return
		}
		v.morphCurK = viewerMorphProgress(v.morphFromK, v.morphToK, u, s.reduceMotionPeek())
		if u >= 1 {
			v.morphActive = false
			v.morphClosing = false
			if closing {
				if testImageViewerObserver != nil {
					testImageViewerObserver(imageViewerMorphSnapshot{
						HasOrigin: v.morphHasOrigin, ScreenRadius: v.morphOriginRadius,
						OriginRect: v.morphOriginRect, FitRect: transform.Peek().fit,
					})
				}
				s.bumpImageViewer()
			}
		}
	})
	ui.Watch(slide.Get, func(u, _ float32) {
		if u >= 1 {
			v.slideActive = false
		}
	})

	visual := ui.NewMemo(func() imageViewerMorphSnapshot {
		_ = revision()
		rm := s.reduceMotion()
		fit := transform.Get().fit
		morphU, slideU := morph.Get(), slide.Get()
		origin, originRad, hasOrigin := s.resolveItemOrigin(item.Get(), v.viewport)
		if closing && !v.morphHasOrigin {
			hasOrigin = false
		}
		canMorph := !rm && hasOrigin && item.Get().Src != nil && fit.W > 1 && fit.H > 1
		k := viewerMorphProgress(v.morphFromK, v.morphToK, morphU, rm)
		frame := imageViewerMorphSnapshot{
			Open: !closing, Closing: closing, MorphActive: morphU < 1, HasOrigin: canMorph,
			GallerySliding: !closing && slideU < 1, K: k, Scale: 1,
			BackdropAlpha: 1, ChromeAlpha: 1, ImageAlpha: 1, ScreenRadius: viewerTargetRadius,
			OriginRect: origin, FitRect: fit,
		}
		if morphU < 1 || closing {
			switch {
			case rm:
				frame.BackdropAlpha, frame.ChromeAlpha, frame.ImageAlpha = k, k, k
			case closing:
				frame.ChromeAlpha = clamp01(1 - morphU/0.30)
				frame.BackdropAlpha = clamp01(1 - morphU/0.72)
			default:
				frame.BackdropAlpha = k
				frame.ChromeAlpha = clamp01((k - 0.48) / 0.52)
			}
			if canMorph {
				frame.TranslateX = (origin.X + origin.W/2 - fit.X - fit.W/2) * (1 - k)
				frame.TranslateY = (origin.Y + origin.H/2 - fit.Y - fit.H/2) * (1 - k)
				startScale := clampF32(min(origin.W/fit.W, origin.H/fit.H), 0.05, 1)
				frame.Scale = startScale + (1-startScale)*k
				frame.ScreenRadius = originRad + (viewerTargetRadius-originRad)*k
			} else if !rm {
				frame.Scale = 0.94 + 0.06*k
				frame.ImageAlpha = k
				if !closing {
					frame.ImageAlpha = clamp01(morphU / 0.35)
				}
			}
		}
		if frame.GallerySliding {
			if rm {
				frame.ImageAlpha *= ui.EaseOut(slideU)
			} else {
				k := motion.SoftEase(slideU)
				frame.GalleryOffsetX = (1 - k) * 32 * v.slideDir
				frame.ImageAlpha *= 0.25 + 0.75*k
			}
		}
		return frame
	})
	if testImageViewerObserver != nil {
		ui.Effect(func() {
			f := visual.Get()
			if !closing || f.MorphActive {
				testImageViewerObserver(f)
			}
		})
	}
	ui.Overlay(func() {
		s.imageViewerSurface(closing, item, transform, visual)
	})
}

func startViewerAnimation(progress *ui.Animated, duration time.Duration, instant, reduceMotion bool) {
	if instant {
		progress.Jump(1)
		return
	}
	progress.Jump(0)
	progress.Animate(1, ui.Animation{Duration: duration, Ease: ui.Linear, NonMotion: reduceMotion})
}

func viewerMorphProgress(from, to, progress float32, reduceMotion bool) float32 {
	ease := motion.SoftEase
	if reduceMotion {
		ease = ui.EaseOut
	}
	return clamp01(from + (to-from)*ease(progress))
}

type imageViewerColors struct {
	scrim, pill, border style.Color
}

func viewerColors(p palette) imageViewerColors {
	colors := imageViewerColors{style.RGBA(9, 11, 16, 0.88), style.RGBA(22, 25, 34, 0.86), style.RGBA(255, 255, 255, 0.13)}
	if p.Nebula {
		return imageViewerColors{style.RGBA(6, 4, 16, 0.86), style.RGB(20, 16, 44), style.RGBA(186, 178, 245, 0.24)}
	}
	if !p.Dark {
		colors.scrim = style.RGBA(14, 18, 28, 0.82)
	}
	return colors
}

func (s *desktop) imageViewerSurface(closing bool, item *ui.Memo[imageViewerItem], transform *ui.Memo[viewerImageTransform], visual *ui.Memo[imageViewerMorphSnapshot]) {
	c := ui.Current()
	rx := s.rxInit()
	v := &s.imageViewer
	fill := style.Of(style.Position(style.Absolute), style.Left(0), style.Top(0), style.Right(0), style.Bottom(0))
	colors := ui.NewMemo(func() imageViewerColors { return viewerColors(s.pal()) })
	fg, muted := style.RGB(244, 246, 250), style.RGBA(226, 232, 240, 0.72)
	hover := style.Hover(style.Background(style.RGBA(255, 255, 255, 0.13)))
	pill := style.Of(style.Radius(999), style.BorderWidth(1),
		style.Background(func() style.Color { return colors.Get().pill }),
		style.BorderColor(func() style.Color { return colors.Get().border }))
	chromeOpacity := ui.LiveOpacity(func() float32 { return visual.Get().ChromeAlpha })
	imageOpacity := ui.LiveOpacity(func() float32 { return visual.Get().ImageAlpha })

	type geometry struct{ w, h, x, y, turn float32 }
	target := func(t viewerImageTransform) geometry {
		w, h := t.fit.W*t.scale, t.fit.H*t.scale
		if t.quarter%2 != 0 {
			w, h = h, w
		}
		return geometry{w, h, t.x, t.y, float32(t.quarter * 90)}
	}
	initial := target(transform.Peek())
	anim := motion.Smooth(160 * time.Millisecond)
	w, h := ui.NewAnimated(initial.w, anim), ui.NewAnimated(initial.h, anim)
	x, y, turn := ui.NewAnimated(initial.x, anim), ui.NewAnimated(initial.y, anim), ui.NewAnimated(initial.turn, anim)
	ui.Watch(transform.Get, func(t, prev viewerImageTransform) {
		g := target(t)
		jump := closing || v.snap || s.reduceMotionPeek() || t.fit != prev.fit && t.quarter == prev.quarter
		for _, field := range []struct {
			value *ui.Animated
			to    float32
		}{{w, g.w}, {h, g.h}, {x, g.x}, {y, g.y}, {turn, g.turn}} {
			if jump {
				field.value.Jump(field.to)
			} else {
				field.value.Set(field.to)
			}
		}
		v.snap = false
	})

	layer := ui.Box().Key("kephal-image-lightbox").Style(fill, style.Cursor(style.CursorDefault),
		style.Background(func() style.Color { return scaleColorAlpha(colors.Get().scrim, visual.Get().BackdropAlpha) }))
	if closing {
		layer.IgnoreInput(true)
	} else {
		layer.Modal()
	}
	zoomCenter := func(multiplier float32) {
		f := transform.Peek().fit
		if item.Peek().Src != nil {
			v.zoomTo(f, v.scale*multiplier, f.X+f.W/2, f.Y+f.H/2)
			s.bumpImageViewer()
		}
	}
	reset := func() {
		v.resetTransform()
		s.bumpImageViewer()
	}
	rotate := func(delta int) {
		if item.Peek().Src != nil {
			v.quarter += delta
			reset()
		}
	}
	naturalScale := func(t viewerImageTransform, src ui.ImageSource) float32 {
		w, h := ui.ImageSize(src)
		if t.quarter%2 != 0 {
			w = h
		}
		if w > 0 && t.fit.W > 0 {
			return w / t.fit.W
		}
		return 1
	}
	actualSize := func() {
		t := transform.Peek()
		natural := naturalScale(t, item.Peek().Src)
		if math.Abs(float64(v.scale-natural)) <= 0.02 {
			reset()
		} else {
			zoomCenter(natural / v.scale)
		}
	}
	navigate := func(delta int, keyboard bool) {
		idx := v.index + delta
		if idx >= 0 && idx < len(v.items) {
			s.showViewerIndexWith(idx, keyboard)
		}
	}
	if !closing {
		escape := func() { s.closeImageViewerWith(true) }
		layer.OnKey(func(ev ui.KeyEvent) bool {
			if ev.Key == ui.KeyEscape && ev.Mods == 0 {
				escape()
				return true
			}
			return false
		}).OverlayShortcut(0, ui.KeyEscape, escape).
			OverlayShortcut(0, ui.KeyLeft, func() { navigate(-1, true) }).
			OverlayShortcut(0, ui.KeyRight, func() { navigate(1, true) }).
			OverlayShortcut(0, ui.KeyEqual, func() { zoomCenter(viewerZoomStep) }).
			OverlayShortcut(ui.Shift, ui.KeyEqual, func() { zoomCenter(viewerZoomStep) }).
			OverlayShortcut(0, ui.KeyMinus, func() { zoomCenter(1 / viewerZoomStep) }).
			OverlayShortcut(0, ui.Key0, reset).
			OverlayShortcut(0, ui.Key1, actualSize).
			OverlayShortcut(0, ui.KeyR, func() { rotate(1) })
		zoomAt := func(x, y, mult float32) bool {
			if item.Peek().Src == nil {
				return false
			}
			v.zoomTo(transform.Peek().fit, v.scale*mult, x, y)
			v.snap = true
			s.bumpImageViewer()
			return true
		}
		layer.OnScroll(func(ev ui.ScrollEvent) bool {
			return zoomAt(ev.X, ev.Y, float32(math.Exp(float64(-ev.DY*viewerWheelSens))))
		}).OnPinch(func(ev ui.Pinch) {
			zoomAt(ev.X, ev.Y, ev.Scale)
		})
	}

	button := func(key string, icon *ui.SVG, label func() string, disabled func() bool, action func(ui.Element)) ui.Element {
		b := ui.ButtonBase().Key("iv-btn-"+key).Label(label).Style(style.Width(32), style.Height(32),
			style.Radius(999), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer), hover,
			style.Disabled(style.Opacity(0.35), style.Cursor(style.CursorNotAllowed)),
			s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }))
		b.Disabled(func() bool { return closing || disabled != nil && disabled() })
		b.Children(func() { ui.Icon(icon).Style(style.FontSize(16.5), style.TextColor(fg)) })
		if !closing {
			overlay.Tooltip(b, label, overlay.TooltipProps{})
			b.OnClick(func() { action(b) })
		}
		return b
	}
	shortcutLabel := func(label, key string) func() string {
		translated := s.trSig(label)
		return func() string { return translated() + key }
	}

	layer.Children(func() {
		if !closing {
			dragging := ui.NewSignal(false)
			var start, last ui.Point
			var moved bool
			ui.Box().Style(fill, style.Cursor(func() style.CursorShape {
				if item.Get().Src != nil && transform.Get().scale > 1.01 {
					if dragging.Get() {
						return style.CursorGrabbing
					}
					return style.CursorGrab
				}
				return style.CursorDefault
			})).OnPointer(func(ev ui.PointerEvent) {
				if ev.Button != 0 {
					return
				}
				p := ev.Window
				t := transform.Peek()
				switch ev.Kind {
				case ui.PointerPress:
					start, last, moved = p, p, false
					dragging.Set(true)
				case ui.PointerMove:
					if !dragging.Peek() {
						return
					}
					dx, dy := p.X-start.X, p.Y-start.Y
					moved = moved || dx*dx+dy*dy > 16
					if moved && t.scale > 1.01 && item.Peek().Src != nil {
						v.panX += p.X - last.X
						v.panY += p.Y - last.Y
						v.clampPan(t.fit)
						v.snap = true
						s.bumpImageViewer()
					}
					last = p
				case ui.PointerCancel:
					dragging.Set(false)
				case ui.PointerRelease:
					if !dragging.Peek() {
						return
					}
					dragging.Set(false)
					if moved {
						return
					}
					frame := visual.Peek()
					cx := t.fit.X + t.fit.W/2 + x.Peek() + frame.TranslateX + frame.GalleryOffsetX
					cy := t.fit.Y + t.fit.H/2 + y.Peek() + frame.TranslateY
					halfW, halfH := w.Peek()*frame.Scale/2, h.Peek()*frame.Scale/2
					if t.quarter%2 != 0 {
						halfW, halfH = halfH, halfW
					}
					if item.Peek().Src == nil || absF32(p.X-cx) > halfW || absF32(p.Y-cy) > halfH {
						s.closeImageViewer()
					} else if ev.Clicks == 2 {
						if t.scale > 1.05 {
							reset()
						} else {
							v.zoomTo(t.fit, max(2, naturalScale(t, item.Peek().Src)), p.X, p.Y)
							s.bumpImageViewer()
						}
					}
				}
			})
		}

		loading := func() bool {
			_ = rx.imageViewerRev.Get()
			return !closing && v.loading
		}
		hasImage := func() bool { return !loading() && item.Get().Src != nil }
		ui.Show(loading, func() {
			ui.Column().Style(fill, style.Align(style.Center), style.Justify(style.Center), style.Gap(10), imageOpacity).
				IgnoreInput(true).Children(func() {
				feedback.Spin(feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Middle}, nil)
				ui.Text(s.trSig("Loading image…")).Style(style.FontSize(13), style.TextColor(muted))
			})
		})
		ui.Show(hasImage, func() {
			ui.Box().Key("iv-frame").Style(style.Position(style.Absolute), style.Width(w.Get), style.Height(h.Get),
				style.Left(func() float32 {
					f := transform.Get().fit
					return f.X + f.W/2 + x.Get() - w.Get()/2
				}),
				style.Top(func() float32 {
					f := transform.Get().fit
					return f.Y + f.H/2 + y.Get() - h.Get()/2
				}),
				style.Radius(func() float32 {
					f := visual.Get()
					return f.ScreenRadius / max(f.Scale, 0.12)
				}),
				style.Background(func() style.Color { return style.RGBA(255, 255, 255, .04*visual.Get().K) }),
				style.BorderWidth(1),
				style.BorderColor(func() style.Color { return style.RGBA(255, 255, 255, .12*visual.Get().K) }),
				style.Dynamic(func() style.Attr {
					return style.Shadow(style.BoxShadow{Y: 14, Blur: 44, Color: style.RGBA(0, 0, 0, .48*visual.Get().K)})
				}),
				style.Overflow(style.Clip), imageOpacity,
				ui.LivePose(func() style.Transform {
					f := visual.Get()
					return style.Transform{X: f.TranslateX + f.GalleryOffsetX, Y: f.TranslateY, Scale: f.Scale, Rotate: turn.Get()}
				})).IgnoreInput(true).Children(func() {
				ui.Image(func() ui.ImageSource { return item.Get().Src }).Fit(ui.Contain).
					Style(style.Width(style.Fill), style.Height(style.Fill)).
					Label(func() string { return item.Get().Name })
			})
		}, func() {
			ui.Show(func() bool { return !loading() }, func() {
				ui.Column().Style(fill, style.Align(style.Center), style.Justify(style.Center), imageOpacity).
					IgnoreInput(true).Children(func() {
					ui.Column().Style(pill, style.Padding(20, 26), style.Gap(8), style.Radius(12), style.Align(style.Center)).Children(func() {
						ui.Icon(kubai.ImageOff()).Style(style.FontSize(26), style.TextColor(muted))
						ui.Text(s.trSig("Unable to load image")).Style(style.FontSize(14), style.FontWeight(600), style.TextColor(fg))
						errText := func() string {
							_ = rx.imageViewerRev.Get()
							return truncateInline(v.errMsg, 120)
						}
						ui.Show(func() bool { return errText() != "" }, func() {
							ui.Text(errText).Style(style.FontSize(12), style.TextColor(muted))
						})
					})
				})
			})
		})

		// Chrome stays mounted during zoom and pan. Only the metadata and
		// controls whose availability depends on the selected image update.
		counter := ui.NewMemo(func() [2]int {
			_ = rx.imageViewerRev.Get()
			return [2]int{v.index, len(v.items)}
		})
		code := style.Font(func() string { return s.pal().CodeFont })
		separator := func() {
			ui.Box().Style(style.Width(1), style.Height(18), style.Margin(0, 3),
				style.Background(func() style.Color { return colors.Get().border }))
		}
		ui.Row().Style(style.Position(style.Absolute), style.Top(16), style.Align(style.Center), style.Gap(12), chromeOpacity,
			style.Left(func() float32 { return max(20, c.TitleBar().Get().Left+16) }),
			style.Right(func() float32 { return max(20, c.TitleBar().Get().Right+16) })).Children(func() {
			ui.Row().Style(pill, style.Height(38), style.Padding(0, 14), style.Gap(8), style.Align(style.Center),
				style.Shrink(1), style.MinWidth(0), style.MaxWidth(560)).Children(func() {
				type fileIcon struct {
					name     string
					copyOnly bool
				}
				ui.DynamicOn(func() fileIcon {
					it := item.Get()
					return fileIcon{it.Name, it.Path == "" && it.CopyText != ""}
				}, func(icon fileIcon) {
					if icon.name != "" {
						if icon.copyOnly {
							ui.Image(fileIconSVG).Fit(ui.Contain).Style(style.Width(14.5), style.Height(14.5), style.NoShrink(true))
						} else {
							fileIconView(icon.name, 14.5)
						}
					}
				})
				ui.Text(func() string { return item.Get().Name }).Style(style.FontSize(12.5), style.FontWeight(580),
					style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1))
				metadata := func() string {
					it := item.Get()
					w, h := ui.ImageSize(it.Src)
					var parts []string
					if w > 0 && h > 0 {
						parts = append(parts, fmt.Sprintf("%d × %d", int(math.Round(float64(w))), int(math.Round(float64(h)))))
					}
					if sz := formatByteSize(it.SizeBytes); sz != "" {
						parts = append(parts, sz)
					}
					if cr := counter.Get(); !closing && cr[1] > 1 {
						parts = append(parts, fmt.Sprintf("%d / %d", cr[0]+1, cr[1]))
					}
					if len(parts) == 0 {
						return ""
					}
					return "· " + strings.Join(parts, " · ")
				}
				ui.Text(metadata).Style(code, style.FontFeatures("tnum"), style.FontSize(11.5), style.TextColor(muted),
					style.SingleLine(true), style.NoShrink(true))
			})
			ui.Spacer()
			ui.Row().Style(pill, style.Height(38), style.Padding(3, 5), style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				ui.Show(func() bool { return item.Get().Path != "" }, func() {
					button("copy", kubai.Copy(), s.trSig("Copy path"), nil, func(ui.Element) { c.Clipboard().SetText(item.Peek().Path) })
					button("reveal", kubai.FolderOpen(), s.trSig("Reveal in folder"), nil, func(ui.Element) { s.revealFileInOS(item.Peek().Path) })
					button("ext", kubai.ExternalLink(), s.trSig("Open with system app"), nil, func(ui.Element) { s.openFolderInOS(item.Peek().Path) })
					separator()
				}, func() {
					ui.Show(func() bool { return item.Get().CopyText != "" }, func() {
						button("copy-src", kubai.Copy(), func() string {
							if tip := item.Get().CopyTooltip; tip != "" {
								return tip
							}
							return s.trSig("Copy")()
						}, nil, func(ui.Element) { c.Clipboard().SetText(item.Peek().CopyText) })
						separator()
					})
				})
				closeButton := button("close", kubai.X(), shortcutLabel("Close", " (Esc)"), nil,
					func(b ui.Element) { s.closeImageViewerWith(b.FocusVisible()) })
				if !closing {
					ui.Watch(rx.imageViewerRev.Get, func(_, _ uint64) {
						if v.focusClosePending {
							v.focusClosePending = false
							closeButton.Focus()
						}
					})
				}
			})
		})

		if !closing {
			for _, nav := range []struct {
				delta                int
				edge                 style.Attr
				key, label, shortcut string
				icon                 *ui.SVG
			}{
				{-1, style.Left(20), "prev", "Previous image", " (←)", kubai.ChevronLeft()},
				{1, style.Right(20), "next", "Next image", " (→)", kubai.ChevronRight()},
			} {
				ui.Show(func() bool {
					cr := counter.Get()
					idx := cr[0] + nav.delta
					return idx >= 0 && idx < cr[1]
				}, func() {
					ui.Column().Style(style.Position(style.Absolute), nav.edge, style.Top(0), style.Bottom(0),
						style.Justify(style.Center), chromeOpacity).Children(func() {
						ui.Row().Style(pill, style.Padding(4)).Children(func() {
							button(nav.key, nav.icon, shortcutLabel(nav.label, nav.shortcut), nil,
								func(b ui.Element) { navigate(nav.delta, b.FocusVisible()) })
						})
					})
				})
			}
		}

		ui.Show(hasImage, func() {
			ui.Row().Style(style.Position(style.Absolute), style.Bottom(20), style.Left(0), style.Right(0),
				style.Justify(style.Center), chromeOpacity).Children(func() {
				ui.Row().Style(pill, style.Height(42), style.Padding(4, 8), style.Gap(2), style.Align(style.Center)).Children(func() {
					button("rot-l", kubai.RotateCcw(), s.trSig("Rotate left"), nil, func(ui.Element) { rotate(-1) })
					button("rot-r", kubai.RotateCw(), shortcutLabel("Rotate right", " (R)"), nil, func(ui.Element) { rotate(1) })
					separator()
					button("zoom-out", kubai.ZoomOut(), shortcutLabel("Zoom out", " (-)"),
						func() bool { return transform.Get().scale <= viewerMinScale+0.01 }, func(ui.Element) { zoomCenter(1 / viewerZoomStep) })
					pct := ui.ButtonBase().Key("iv-btn-pct").Label(s.trSig("Fit to screen")).Disabled(closing).OnClick(reset).
						Style(style.Height(30), style.MinWidth(54), style.Padding(0, 8), style.Radius(999),
							style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer), hover)
					pct.Children(func() {
						ui.Text(func() string {
							t := transform.Get()
							pct := int(math.Round(float64(t.scale / naturalScale(t, item.Get().Src) * 100)))
							return fmt.Sprintf("%d%%", max(1, pct))
						}).Style(code, style.FontFeatures("tnum"), style.FontSize(12), style.FontWeight(580),
							style.TextColor(fg), style.SingleLine(true))
					})
					if !closing {
						overlay.Tooltip(pct, shortcutLabel("Fit to screen", " (0)"), overlay.TooltipProps{})
					}
					button("zoom-in", kubai.ZoomIn(), shortcutLabel("Zoom in", " (+)"),
						func() bool { return transform.Get().scale >= viewerMaxScale-0.01 }, func(ui.Element) { zoomCenter(viewerZoomStep) })
					separator()
					ui.Show(func() bool {
						t := transform.Get()
						natural := naturalScale(t, item.Get().Src)
						return natural > 1.02 && math.Abs(float64(t.scale-natural)) > 0.02
					}, func() {
						button("actual", kubai.Maximize2(), shortcutLabel("Actual size", " (1)"), nil, func(ui.Element) { actualSize() })
					}, func() {
						button("fit", kubai.Minimize2(), shortcutLabel("Fit to screen", " (0)"), func() bool {
							t := transform.Get()
							return absF32(t.scale-1) <= 0.01 && t.quarter%4 == 0
						}, func(ui.Element) {
							if naturalScale(transform.Peek(), item.Peek().Src) <= 1.02 {
								v.quarter = 0
							}
							reset()
						})
					})
				})
			})
		})
	})
}
