package ui

import (
	"bytes"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	"image/png"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/transfer"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	_ "golang.org/x/image/webp"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

type attStripAnim struct {
	fromSend bool
	hAnim    *ui.Animated
	opAnim   *ui.Animated
	lastSig  *ui.Signal[[]domain.Attachment]
}

const (
	attStripOpenHeight  float32 = 62 // 58px tile + 4px bottom pad
	attStripInsetTarget float32 = 58
	attStripEnterDur            = 180 * time.Millisecond
	attStripExitDur             = 155 * time.Millisecond
	attStripManualDur           = 165 * time.Millisecond
)

func (st *attStripAnim) rxInit(initial []domain.Attachment) {
	if st.hAnim == nil {
		initH := float32(0)
		initOp := float32(0)
		if len(initial) > 0 {
			initH = attStripOpenHeight
			initOp = 1
		}
		st.hAnim = ui.NewAnimated(initH, ui.Animation{Duration: attStripEnterDur, Ease: motion.SoftEase})
		st.opAnim = ui.NewAnimated(initOp, ui.Animation{Duration: attStripEnterDur, Ease: ui.EaseOut, NonMotion: true})
		st.lastSig = ui.NewSignalFunc(slices.Clone(initial), slices.Equal)
		ui.OnCleanup(func() { *st = attStripAnim{} })
	}
}

func (s *desktop) attStripState(key string) *attStripAnim {
	if s.composerAttAnims == nil {
		s.composerAttAnims = make(map[string]*attStripAnim, 4)
	}
	st := s.composerAttAnims[key]
	if st == nil {
		st = &attStripAnim{}
		s.composerAttAnims[key] = st
	}
	return st
}

// markComposerAttachmentsCleared hints to the attachment strip animation whether items were
// cleared by sending a message (so exiting thumbnails lift upward softly as the sent bubble launches).
func (s *desktop) markComposerAttachmentsCleared(keyPrefix string, fromSend bool) {
	if s.composerAttAnims == nil {
		return
	}
	if st := s.composerAttAnims[keyPrefix]; st != nil && st.hAnim != nil {
		st.fromSend = fromSend
	}
}

func (s *desktop) attachmentsSigFor(dst *[]domain.Attachment) *ui.Signal[[]domain.Attachment] {
	rx := s.rxInit()
	if dst == &s.newAttachments {
		return rx.newAttachments
	}
	for _, v := range s.sessions {
		if v != nil && &v.attachments == dst {
			return v.rxInit().attachments
		}
	}
	return nil
}

func (s *desktop) syncAttachmentsSignal(dst *[]domain.Attachment) {
	if dst == nil {
		return
	}
	if sig := s.attachmentsSigFor(dst); sig != nil {
		sig.Set(slices.Clone(*dst))
	}
}

// composerAttachmentInset returns the synchronized bottom scroll inset (0..58px) matching the
// composer attachment strip's live animated height when adding/removing attachments.
// On send (fromSend=true), drops immediately to the final resting inset (0) so the timeline
// scrolls straight to the sent media bubble's true landing Y without overscrolling and sinking back.
func (s *desktop) composerAttachmentInset(keyPrefix string, items []domain.Attachment, _ bool) float32 {
	st := s.attStripState(keyPrefix)
	st.rxInit(items)
	if len(items) == 0 && st.fromSend {
		return 0
	}
	curH := st.hAnim.Get()
	if curH <= 0.5 {
		return 0
	}
	return attStripInsetTarget * clamp01(curH/attStripOpenHeight)
}

const (
	maxComposerAttachments = 10
	maxAttachmentBytes     = 20 << 20 // 20 MiB
	attachmentLimitMessage = "Too many attachments (max 10)"
	attachmentSizeMessage  = "Attachment exceeds 20 MiB limit"
)

type cachedAttachmentBitmap struct {
	bmp      *ui.Bitmap
	failedAt time.Time
}

var (
	attachmentBitmapMu       sync.RWMutex
	attachmentBitmapCache    = map[string]cachedAttachmentBitmap{}
	attachmentBitmapInFlight = map[string]bool{}
)

func isImageFilePath(p string) bool {
	switch strings.ToLower(filepath.Ext(strings.TrimSpace(p))) {
	case ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp":
		return true
	}
	return false
}

func mimeForImageExt(ext string) string {
	switch strings.ToLower(ext) {
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	case ".bmp":
		return "image/bmp"
	default:
		return "image/png"
	}
}

func extForImageMIME(mime string) string {
	switch strings.ToLower(strings.TrimSpace(mime)) {
	case "image/jpeg":
		return ".jpg"
	case "image/gif":
		return ".gif"
	case "image/webp":
		return ".webp"
	case "image/bmp":
		return ".bmp"
	default:
		return ".png"
	}
}

func isLikelyImageNameOrURL(s string) bool {
	t := strings.TrimSpace(s)
	if t == "" || strings.ContainsAny(t, "\r\n") {
		return false
	}
	lower := strings.ToLower(t)
	if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "file://") {
		if idx := strings.IndexAny(lower, "?#"); idx >= 0 {
			lower = lower[:idx]
		}
		return isImageFilePath(lower)
	}
	if !strings.ContainsRune(t, ' ') && isImageFilePath(t) {
		return true
	}
	return false
}

func (s *desktop) attachmentsDir() string {
	dir := strings.TrimSpace(s.settingsDataDir)
	if dir == "" {
		dir = strings.TrimSpace(s.client.DataDir)
	}
	if dir == "" {
		dir = os.TempDir()
	}
	return filepath.Join(dir, "attachments")
}

func (s *desktop) saveAttachmentBytes(raw []byte, origName string) (domain.Attachment, error) {
	if len(raw) == 0 {
		return domain.Attachment{}, fmt.Errorf("empty image data")
	}
	if len(raw) > maxAttachmentBytes {
		return domain.Attachment{}, errors.New(attachmentSizeMessage)
	}
	detected := http.DetectContentType(raw)
	mime := detected
	outBytes := raw
	ext := ""
	switch detected {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		ext = extForImageMIME(detected)
	default:
		// Attempt decoding via Go stdlib/x/image (e.g. BMP/TIFF/etc.) and normalize to PNG.
		img, _, err := image.Decode(bytes.NewReader(raw))
		if err != nil {
			return domain.Attachment{}, fmt.Errorf("unsupported image format (%s)", detected)
		}
		var buf bytes.Buffer
		if err := png.Encode(&buf, img); err != nil {
			return domain.Attachment{}, err
		}
		outBytes = buf.Bytes()
		mime = "image/png"
		ext = ".png"
	}

	return s.storeAttachment(outBytes, origName, mime, ext)
}

func isGenericImageName(name string) bool {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" {
		return true
	}
	base := strings.ToLower(filepath.Base(trimmed))
	ext := filepath.Ext(base)
	stem := strings.TrimSuffix(base, ext)
	return stem == "image" && (ext == "" || isImageFilePath(base))
}

func tempImageAttachmentName(id, ext string, now time.Time) string {
	if ext == "" {
		ext = ".png"
	} else if !strings.HasPrefix(ext, ".") {
		ext = "." + ext
	}
	suffix := strings.ToLower(strings.TrimSpace(id))
	if suffix == "" {
		suffix = strings.ToLower(domain.ID())
	}
	if len(suffix) > 4 {
		suffix = suffix[:4]
	}
	return fmt.Sprintf("image-%s-%s%s", now.Format("20060102-150405"), suffix, ext)
}

func (s *desktop) storeAttachment(raw []byte, name, mime, ext string) (domain.Attachment, error) {
	if len(raw) > maxAttachmentBytes {
		return domain.Attachment{}, errors.New(attachmentSizeMessage)
	}
	dir := s.attachmentsDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return domain.Attachment{}, err
	}
	id := domain.ID()
	name = strings.TrimSpace(name)
	if name == "" {
		if strings.HasPrefix(strings.ToLower(strings.TrimSpace(mime)), "image/") {
			name = tempImageAttachmentName(id, ext, time.Now())
		} else {
			shortID := strings.ToLower(id)
			if len(shortID) > 4 {
				shortID = shortID[:4]
			}
			name = fmt.Sprintf("attachment-%s-%s%s", time.Now().Format("20060102-150405"), shortID, ext)
		}
	}
	dest := filepath.Join(dir, id+ext)
	if err := os.WriteFile(dest, raw, 0o600); err != nil {
		return domain.Attachment{}, err
	}
	att := domain.Attachment{ID: id, Name: name, Path: dest, MIMEType: mime, SizeBytes: int64(len(raw))}
	if att.ImageMIME() != "" {
		// Pre-warm the thumbnail cache for the next frame.
		if bmp := decodeAttachmentBitmapBytes(raw); bmp != nil {
			attachmentBitmapMu.Lock()
			attachmentBitmapCache[dest] = cachedAttachmentBitmap{bmp: bmp}
			attachmentBitmapMu.Unlock()
		}
	}
	return att, nil
}

func (s *desktop) saveAttachmentFromFile(srcPath string) (domain.Attachment, error) {
	if strings.TrimSpace(srcPath) == "" {
		return domain.Attachment{}, fmt.Errorf("empty path")
	}
	st, err := os.Stat(srcPath)
	if err != nil {
		return domain.Attachment{}, err
	}
	if !st.Mode().IsRegular() {
		return domain.Attachment{}, fmt.Errorf("only regular files can be attached")
	}
	if st.Size() > maxAttachmentBytes {
		return domain.Attachment{}, errors.New(attachmentSizeMessage)
	}
	file, err := os.Open(srcPath)
	if err != nil {
		return domain.Attachment{}, err
	}
	defer file.Close()
	raw, err := io.ReadAll(io.LimitReader(file, maxAttachmentBytes+1))
	if err != nil {
		return domain.Attachment{}, err
	}

	name := filepath.Base(srcPath)
	mime := http.DetectContentType(raw)
	switch mime {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		return s.saveAttachmentBytes(raw, name)
	default:
		return s.storeAttachment(raw, name, mime, filepath.Ext(name))
	}
}

func (s *desktop) renderAttachmentBitmap(att domain.Attachment) *ui.Bitmap {
	if att.ImageMIME() == "" {
		return nil
	}
	p := strings.TrimSpace(att.Path)
	if p == "" {
		return nil
	}
	now := time.Now()
	attachmentBitmapMu.RLock()
	entry, ok := attachmentBitmapCache[p]
	attachmentBitmapMu.RUnlock()
	if ok {
		if entry.bmp != nil {
			return entry.bmp
		}
		if !entry.failedAt.IsZero() && now.Sub(entry.failedAt) < 2*time.Second {
			return nil
		}
	}
	if s == nil || s.ctx == nil || (s.win == nil && s.postOverride == nil) {
		return loadAttachmentBitmap(p)
	}
	attachmentBitmapMu.Lock()
	if !attachmentBitmapInFlight[p] {
		attachmentBitmapInFlight[p] = true
		go func() {
			_ = loadAttachmentBitmap(p)
			attachmentBitmapMu.Lock()
			delete(attachmentBitmapInFlight, p)
			attachmentBitmapMu.Unlock()
			s.post(func() {})
		}()
	}
	attachmentBitmapMu.Unlock()
	return nil
}

func attachmentBitmap(att domain.Attachment) *ui.Bitmap {
	if att.ImageMIME() == "" {
		return nil
	}
	return loadAttachmentBitmap(att.Path)
}

func decodeAttachmentBitmapBytes(raw []byte) *ui.Bitmap {
	if bmp, err := ui.DecodeBitmap(raw); err == nil && bmp != nil {
		return bmp
	}
	if img, _, err := image.Decode(bytes.NewReader(raw)); err == nil && img != nil {
		return ui.NewBitmap(img)
	}
	return nil
}

func loadAttachmentBitmap(filePath string) *ui.Bitmap {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return nil
	}
	now := time.Now()
	attachmentBitmapMu.RLock()
	if entry, ok := attachmentBitmapCache[p]; ok {
		attachmentBitmapMu.RUnlock()
		if entry.bmp != nil {
			return entry.bmp
		}
		if !entry.failedAt.IsZero() && now.Sub(entry.failedAt) < 2*time.Second {
			return nil
		}
	} else {
		attachmentBitmapMu.RUnlock()
	}

	raw, err := os.ReadFile(p)
	if err != nil {
		attachmentBitmapMu.Lock()
		attachmentBitmapCache[p] = cachedAttachmentBitmap{failedAt: now}
		attachmentBitmapMu.Unlock()
		return nil
	}
	bmp := decodeAttachmentBitmapBytes(raw)
	attachmentBitmapMu.Lock()
	if len(attachmentBitmapCache) > 96 {
		clear(attachmentBitmapCache)
	}
	if bmp == nil {
		attachmentBitmapCache[p] = cachedAttachmentBitmap{failedAt: now}
	} else {
		attachmentBitmapCache[p] = cachedAttachmentBitmap{bmp: bmp}
	}
	attachmentBitmapMu.Unlock()
	return bmp
}

func (s *desktop) stageAttachmentPaths(paths []string, slots int) ([]domain.Attachment, error) {
	var attachments []domain.Attachment
	var lastErr error
	for _, path := range paths {
		if len(attachments) >= slots {
			lastErr = errors.New(attachmentLimitMessage)
			break
		}
		att, err := s.saveAttachmentFromFile(path)
		if err != nil {
			lastErr = err
			continue
		}
		attachments = append(attachments, att)
	}
	return attachments, lastErr
}

func (s *desktop) stageImageAttachment(dst *[]domain.Attachment, raw []byte, name string) {
	if len(*dst) >= maxComposerAttachments {
		s.pushWarningToast(s.tr(attachmentLimitMessage))
		return
	}
	att, err := s.saveAttachmentBytes(raw, name)
	if err != nil {
		s.pushErrorToast(s.tr(err.Error()))
		return
	}
	*dst = append(*dst, att)
	s.syncAttachmentsSignal(dst)
}

func extractAllFiles(data transfer.Data) []string {
	var out []string
	seen := map[string]struct{}{}
	add := func(paths []string) {
		for _, p := range paths {
			if _, dup := seen[p]; !dup {
				seen[p] = struct{}{}
				out = append(out, p)
			}
		}
	}
	if files, err := data.Files(); err == nil {
		add(files)
	}
	for _, item := range data.Items() {
		if files, err := transfer.New(item).Files(); err == nil {
			add(files)
		}
	}
	return out
}

func firstClipboardImageFormat(formats []transfer.Format) (transfer.Format, bool) {
	preferred := []transfer.Format{
		transfer.PNG,
		transfer.Format("image/jpeg"),
		transfer.Format("image/webp"),
		transfer.Format("image/gif"),
	}
	for _, pf := range preferred {
		if slices.Contains(formats, pf) {
			return pf, true
		}
	}
	for _, f := range formats {
		if strings.HasPrefix(strings.ToLower(string(f)), "image/") {
			return f, true
		}
	}
	return "", false
}

// handleComposerPaste intercepts Cmd+V / Ctrl+V / Edit->Paste on composer textareas.
// A clipboard file list or copied image is staged as an attachment.
func (s *desktop) handleComposerPaste(dst *[]domain.Attachment, pastedText string) bool {
	if dst == nil {
		return false
	}
	clip := ui.Current().Clipboard()
	formats := clip.Formats()
	if len(formats) == 0 {
		return false
	}

	if slices.Contains(formats, transfer.FileList) {
		if paths := extractAllFiles(clip.Data(transfer.FileList)); len(paths) > 0 {
			attachments, err := s.stageAttachmentPaths(paths, maxComposerAttachments-len(*dst))
			*dst = append(*dst, attachments...)
			s.syncAttachmentsSignal(dst)
			if err != nil {
				s.pushWarningToast(s.tr(err.Error()))
			}
			return true
		}
	}

	// 2. Check clipboard image bitmap (macOS screenshot, browser Copy Image, Preview, etc.).
	if imgFmt, ok := firstClipboardImageFormat(formats); ok {
		trimmed := strings.TrimSpace(pastedText)
		if trimmed == "" || isLikelyImageNameOrURL(trimmed) {
			data := clip.Data(imgFmt)
			if raw, err := data.Read(imgFmt); err == nil && len(raw) > 0 {
				name := ""
				if isLikelyImageNameOrURL(trimmed) && !strings.Contains(trimmed, "://") {
					if base := filepath.Base(trimmed); !isGenericImageName(base) {
						name = base
					}
				}
				s.stageImageAttachment(dst, raw, name)
				return true
			}
		}
	}
	return false
}

var composerAttachmentDropOptions = transfer.DropOptions{
	Formats:    []transfer.Format{transfer.FileList, transfer.PNG, transfer.Format("image/jpeg"), transfer.Format("image/webp"), transfer.Format("image/gif")},
	Operations: transfer.Copy,
}

func (s *desktop) handleComposerDrop(card ui.Element, dst *[]domain.Attachment) func() bool {
	if dst == nil {
		return func() bool { return false }
	}
	dataOver := ui.NewSignal(false)
	fileOver := ui.NewSignal(false)

	stagePaths := func(paths []string) {
		if len(paths) == 0 {
			return
		}
		attachments, err := s.stageAttachmentPaths(paths, maxComposerAttachments-len(*dst))
		*dst = append(*dst, attachments...)
		s.syncAttachmentsSignal(dst)
		if err != nil {
			s.pushWarningToast(s.tr(err.Error()))
		}
	}

	card.OnFileDragOver(func(over bool) {
		fileOver.Set(over)
	}).OnFileDrop(func(files []string) {
		fileOver.Set(false)
		stagePaths(files)
	}).OnDataDragOver(func(offer transfer.Offer, over bool) {
		if !over {
			dataOver.Set(false)
			return
		}
		_, matched := offer.Preferred(composerAttachmentDropOptions.Formats...)
		dataOver.Set(matched)
	}).OnDataDrop(composerAttachmentDropOptions, func(drop transfer.Drop) {
		dataOver.Set(false)
		paths := extractAllFiles(drop.Data)
		if len(paths) > 0 {
			stagePaths(paths)
			return
		}
		if imgFmt, ok := firstClipboardImageFormat(drop.Data.Formats()); ok {
			if raw, err := drop.Data.Read(imgFmt); err == nil && len(raw) > 0 {
				s.stageImageAttachment(dst, raw, "")
			}
		}
	})

	return func() bool {
		return dataOver.Get() || fileOver.Get()
	}
}

func (s *desktop) composerAttachmentButton(_ palette, key string, size float32, dst *[]domain.Attachment) {
	btn := ui.ButtonBase().Key(key).Label(s.trSig("Attach files")).
		Style(
			style.Width(size),
			style.Height(size),
			style.Radius(7),
			style.Align(style.Center),
			style.Justify(style.Center),
			style.NoShrink(true),
			style.Cursor(style.CursorPointer),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover)))
			}),
		)
	btn.Children(func() {
		ui.Icon(kubai.Paperclip()).Style(
			style.FontSize(14.5),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
		)
	}).OnClick(func() { s.openAttachmentPicker(dst) })
	overlay.Tooltip(btn, s.trSig("Attach files (or paste or drop them)"), overlay.TooltipProps{})
}

func (s *desktop) openAttachmentPicker(dst *[]domain.Attachment) {
	if dst == nil || s.win == nil {
		return
	}
	slots := maxComposerAttachments - len(*dst)
	if slots <= 0 {
		s.pushWarningToast(s.tr(attachmentLimitMessage))
		return
	}
	opts := mygo.OpenDialogOptions{Parent: s.win, Title: s.tr("Attach files"), Multiple: true}
	go func() {
		paths, err := mygo.Dialog.Open(opts)
		if err != nil {
			s.post(func() { s.pushErrorToast(err.Error()) })
			return
		}
		if len(paths) == 0 {
			return
		}
		staged, err := s.stageAttachmentPaths(paths, slots)
		s.post(func() {
			count := min(len(staged), maxComposerAttachments-len(*dst))
			*dst = append(*dst, staged[:count]...)
			s.syncAttachmentsSignal(dst)
			if count < len(staged) {
				s.pushWarningToast(s.tr(attachmentLimitMessage))
			} else if err != nil {
				s.pushWarningToast(s.tr(err.Error()))
			}
		})
	}()
}

func formatByteSize(n int64) string {
	switch {
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.0f KB", float64(n)/(1<<10))
	case n > 0:
		return fmt.Sprintf("%d B", n)
	default:
		return ""
	}
}

func (s *desktop) composerAttachmentsStrip(_ palette, keyPrefix string, dst *[]domain.Attachment) {
	if dst == nil {
		return
	}
	sig := s.attachmentsSigFor(dst)
	if sig == nil {
		sig = ui.NewSignalFunc(slices.Clone(*dst), nil)
	}
	st := s.attStripState(keyPrefix)
	st.rxInit(sig.Peek())

	ui.WatchFunc(sig.Get, func(items, _ []domain.Attachment) {
		reduce := s.reduceMotionPeek()
		if len(items) > 0 {
			st.lastSig.Set(slices.Clone(items))
			st.fromSend = false
			if st.hAnim.Target() == attStripOpenHeight {
				return
			}
			if reduce {
				st.hAnim.Jump(attStripOpenHeight)
				st.opAnim.Jump(1)
			} else {
				st.hAnim.Animate(attStripOpenHeight, ui.Animation{Duration: attStripEnterDur, Ease: motion.SoftEase})
				st.opAnim.Animate(1, ui.Animation{Duration: 135 * time.Millisecond, Ease: ui.EaseOut, NonMotion: true})
			}
			return
		}
		if st.hAnim.Target() == 0 {
			return
		}
		if reduce {
			st.hAnim.Jump(0)
			st.opAnim.Jump(0)
			return
		}
		hDur, opDur := attStripManualDur, 100*time.Millisecond
		if st.fromSend {
			hDur, opDur = attStripExitDur, 65*time.Millisecond
		}
		st.hAnim.Animate(0, ui.Animation{Duration: hDur, Ease: motion.SoftEase})
		st.opAnim.Animate(0, ui.Animation{Duration: opDur, Ease: ui.EaseOut, NonMotion: true})
	}, slices.Equal)
	ui.Watch(func() bool {
		return st.hAnim.Get() == 0 && st.hAnim.Settled()
	}, func(closed, _ bool) {
		if closed {
			st.lastSig.Set(nil)
			st.fromSend = false
		}
	})

	visibleFn := func() bool {
		if len(sig.Get()) > 0 {
			return true
		}
		return st.hAnim.Get() > 0.5 && len(st.lastSig.Get()) > 0
	}

	ui.Show(visibleFn, func() {
		exitingFn := func() bool { return len(sig.Get()) == 0 }
		wrap := ui.Box().Key(keyPrefix+"-att-strip-wrap").
			PassThrough(exitingFn).
			Style(
				style.Width(style.Fill),
				style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					h := st.hAnim.Get()
					if !st.hAnim.Settled() || exitingFn() {
						return style.Height(max(0, h))
					}
					return style.Of()
				}),
			)
		wrap.Children(func() {
			row := ui.Row().Key(keyPrefix+"-att-strip").Style(
				style.Width(style.Fill),
				style.Wrap(true),
				style.Gap(8),
				style.Padding(0, 0, 4, 0),
				ui.LiveOpacity(st.opAnim),
				ui.LivePose(func() style.Transform {
					op := st.opAnim.Get()
					if op >= 0.999 && !exitingFn() {
						return style.Transform{}
					}
					if exitingFn() && st.fromSend {
						sc := 0.96 + 0.04*op
						return style.Transform{Y: -(1 - op) * 12, ScaleX: sc, ScaleY: sc}
					}
					if !exitingFn() {
						return style.Transform{Y: (1 - op) * 6}
					}
					return style.Transform{}
				}),
			)
			row.Children(func() {
				ui.Dynamic(func() {
					items := sig.Get()
					exiting := len(items) == 0
					if exiting {
						items = st.lastSig.Get()
					}
					for idx, item := range items {
						i := idx
						att := item
						cardKey := fmt.Sprintf("%s-att-%d-%s", keyPrefix, i, att.ID)
						bmp := s.renderAttachmentBitmap(att)
						width := float32(58)
						if bmp == nil {
							width = 172
						}
						tile := ui.Box().Key(cardKey).Style(
							style.Width(width),
							style.Height(58),
							style.Radius(10),
							style.BorderWidth(1),
							style.Overflow(style.Clip),
							s.palStyle(func(p palette) style.Attr {
								attrs := []style.Attr{
									style.Background(p.Surface),
									style.BorderColor(p.Border),
								}
								if !p.Dark {
									attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 4, Spread: 0, Color: style.RGBA(15, 23, 42, 0.06)}))
								}
								return style.Of(attrs...)
							}),
						)
						tile.Children(func() {
							if bmp != nil {
								preview := ui.ButtonBase().Key(cardKey+"-open").Label(att.Name).Style(style.Width(style.Fill), style.Height(style.Fill), style.Cursor(style.CursorZoomIn))
								s.registerImageOrigin(cardKey, preview, 10)
								preview.Children(func() {
									ui.Image(bmp).Fit(ui.Cover).Style(
										style.Width(style.Fill),
										style.Height(style.Fill),
										ui.LiveOpacity(func() float32 {
											_ = s.rxInit().imageViewerRev.Get()
											if s.isImageOriginHidden(cardKey, s.reduceMotion()) {
												return 0
											}
											return 1
										}),
									)
								}).OnClick(func() {
									if len(*dst) > 0 {
										s.openAttachmentGalleryFrom(*dst, i, keyPrefix+"-att", 10, preview.FocusVisible())
									}
								})
							} else {
								attachmentFileLabel(s.pal, att, 26)
							}

							if !exiting {
								rm := ui.ButtonBase().Key(cardKey+"-rm").Label(s.trSig("Remove attachment")).
									Style(
										style.Position(style.Absolute),
										style.Top(3),
										style.Right(3),
										style.Width(18),
										style.Height(18),
										style.Radius(9),
										style.Align(style.Center),
										style.Justify(style.Center),
										style.Background(style.RGBA(15, 23, 42, 0.76)),
										style.Cursor(style.CursorPointer),
										s.palStyle(func(p palette) style.Attr {
											return style.Of(p.TransitionAttr, style.Hover(style.Background(p.Danger)))
										}),
									)
								rm.Children(func() {
									ui.Icon(kubai.X()).Style(style.FontSize(10.5), style.TextColor(style.RGB(255, 255, 255)))
								}).OnClick(func() {
									if i >= 0 && i < len(*dst) {
										*dst = append((*dst)[:i], (*dst)[i+1:]...)
										if len(*dst) == 0 {
											s.markComposerAttachmentsCleared(keyPrefix, false)
										}
										s.syncAttachmentsSignal(dst)
									}
								})
							}
						})
						if !exiting {
							tip := att.Name
							if sz := formatByteSize(att.SizeBytes); sz != "" {
								tip += " · " + sz
							}
							overlay.Tooltip(tile, tip, overlay.TooltipProps{})
						}
					}
				})
			})
		})
	})
}

func attachmentFileLabel[P paletteValue](pal P, att domain.Attachment, rightPadding float32) {
	ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(0, rightPadding, 0, 10), style.Gap(8), style.Align(style.Center)).Children(func() {
		fileIconView(att.Name, 18)
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
			ui.Text(att.Name).Style(
				style.FontSize(12),
				style.TextColor(func() style.Color { return readPalette(pal).Text }),
				style.SingleLine(true),
				style.Ellipsis("…"),
				style.Width(style.Fill),
			)
			ui.Text(formatByteSize(att.SizeBytes)).Style(
				style.FontSize(10.5),
				style.TextColor(func() style.Color { return readPalette(pal).TextMuted }),
				style.SingleLine(true),
			)
		})
	})
}

func attachmentDisplaySize(bmp *ui.Bitmap, single bool) (float32, float32) {
	maxW, maxH := float32(132), float32(116)
	minW, minH := float32(96), float32(76)
	defW, defH := float32(124), float32(104)
	if single {
		maxW, maxH = 312, 212
		minW, minH = 120, 74
		defW, defH = 248, 162
	}
	if bmp == nil {
		return defW, defH
	}
	bw, bh := bmp.Size()
	if bw <= 0 || bh <= 0 {
		return defW, defH
	}
	aspect := float32(bw) / float32(bh)
	w := maxW
	h := w / aspect
	if h > maxH {
		h = maxH
		w = h * aspect
	}
	if w < minW {
		w = minW
	}
	if h < minH {
		h = minH
	}
	if w > maxW {
		w = maxW
	}
	if h > maxH {
		h = maxH
	}
	return w, h
}

func (s *desktop) messageAttachmentGrid(_ palette, keyPrefix string, atts []domain.Attachment) {
	if len(atts) == 0 {
		return
	}
	single := len(atts) == 1
	imgCount := 0
	for _, a := range atts {
		if a.ImageMIME() != "" {
			imgCount++
		}
	}
	multiImages := imgCount > 1
	frameStyle := s.palStyle(func(p palette) style.Attr {
		frameBg := p.SurfaceRaised
		frameBorder := p.Border.Alpha(0.75)
		if p.Dark {
			frameBg = p.Canvas
			frameBorder = p.BorderStrong.Alpha(0.70)
		}
		return style.Of(style.Background(frameBg), style.BorderWidth(1), style.BorderColor(frameBorder))
	})
	ui.Row().Key(keyPrefix+"-msg-atts").Style(style.Wrap(true), style.Gap(6)).Children(func() {
		for idx, item := range atts {
			i := idx
			att := item
			cardKey := fmt.Sprintf("%s-ma-%d-%s", keyPrefix, i, att.ID)
			bmp := s.renderAttachmentBitmap(att)
			var tile ui.Element
			if bmp == nil {
				tile = ui.Box().Key(cardKey).Label(att.Name).Style(
					style.Width(200),
					style.Height(52),
					style.Radius(10),
					style.Overflow(style.Clip),
					frameStyle,
				)
				tile.Children(func() { attachmentFileLabel(s.pal, att, 10) })
			} else {
				var w, h float32
				fitMode := ui.Cover
				if multiImages {
					// Uniform crisp square tiles for multi-image sends (avoids jagged mixed heights).
					tileSide := float32(120)
					if imgCount >= 4 {
						tileSide = 104
					}
					w, h = tileSide, tileSide
				} else {
					w, h = attachmentDisplaySize(bmp, single)
					// Preserve full frame for ultra-wide/ultra-tall strips; fill edge-to-edge otherwise.
					if bw, bh := bmp.Size(); bw > 0 && bh > 0 {
						aspect := float32(bw) / float32(bh)
						if aspect > 2.5 || aspect < 0.45 {
							fitMode = ui.Contain
						}
					}
				}
				tile = ui.ButtonBase().Key(cardKey).Label(att.Name).Style(
					style.Width(w),
					style.Height(h),
					style.Radius(10),
					style.Overflow(style.Clip),
					style.Cursor(style.CursorZoomIn),
					frameStyle,
					s.palStyle(func(p palette) style.Attr {
						return style.Of(p.TransitionAttr, style.Hover(style.BorderColor(p.Accent.Alpha(0.55))))
					}),
				)
				s.registerImageOrigin(cardKey, tile, 10)
				tile.Children(func() {
					ui.Image(bmp).Fit(fitMode).Style(
						style.Width(style.Fill),
						style.Height(style.Fill),
						ui.LiveOpacity(func() float32 {
							_ = s.rxInit().imageViewerRev.Get()
							if s.isImageOriginHidden(cardKey, s.reduceMotion()) {
								return 0
							}
							return 1
						}),
					)
				}).OnClick(func() {
					s.openAttachmentGalleryFrom(atts, i, keyPrefix+"-ma", 10, tile.FocusVisible())
				})
			}
			tip := att.Name
			if sz := formatByteSize(att.SizeBytes); sz != "" {
				tip += " · " + sz
			}
			overlay.Tooltip(tile, tip, overlay.TooltipProps{})
		}
	})
}
