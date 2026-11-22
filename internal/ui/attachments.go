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

	"akivli/internal/domain"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/transfer"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	_ "golang.org/x/image/webp"
)

const (
	maxComposerAttachments = 10
	maxAttachmentBytes     = 20 << 20 // 20 MiB
	attachmentLimitMessage = "Too many attachments (max 10)"
	attachmentSizeMessage  = "Attachment exceeds 20 MiB limit"
)

var (
	attachmentBitmapMu    sync.RWMutex
	attachmentBitmapCache = map[string]*ui.Bitmap{}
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

func (s *desktop) storeAttachment(raw []byte, name, mime, ext string) (domain.Attachment, error) {
	if len(raw) > maxAttachmentBytes {
		return domain.Attachment{}, errors.New(attachmentSizeMessage)
	}
	dir := s.attachmentsDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return domain.Attachment{}, err
	}
	id := domain.ID()
	if name == "" {
		name = "image" + ext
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
			attachmentBitmapCache[dest] = bmp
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
	attachmentBitmapMu.RLock()
	if bmp, ok := attachmentBitmapCache[p]; ok {
		attachmentBitmapMu.RUnlock()
		return bmp
	}
	attachmentBitmapMu.RUnlock()

	raw, err := os.ReadFile(p)
	if err != nil {
		attachmentBitmapMu.Lock()
		attachmentBitmapCache[p] = nil
		attachmentBitmapMu.Unlock()
		return nil
	}
	bmp := decodeAttachmentBitmapBytes(raw)
	attachmentBitmapMu.Lock()
	if len(attachmentBitmapCache) > 96 {
		clear(attachmentBitmapCache)
	}
	attachmentBitmapCache[p] = bmp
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
		s.notice = s.tr(attachmentLimitMessage)
		return
	}
	att, err := s.saveAttachmentBytes(raw, name)
	if err != nil {
		s.notice = s.tr(err.Error())
		return
	}
	*dst = append(*dst, att)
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
func (s *desktop) handleComposerPaste(c *ui.Context, dst *[]domain.Attachment, pastedText string) bool {
	if c == nil || dst == nil {
		return false
	}
	svc := c.Services()
	formats := svc.ClipboardFormats()
	if len(formats) == 0 {
		return false
	}

	if slices.Contains(formats, transfer.FileList) {
		if paths := extractAllFiles(svc.ReadClipboardData(transfer.FileList)); len(paths) > 0 {
			attachments, err := s.stageAttachmentPaths(paths, maxComposerAttachments-len(*dst))
			*dst = append(*dst, attachments...)
			if err != nil {
				s.notice = s.tr(err.Error())
			}
			return true
		}
	}

	// 2. Check clipboard image bitmap (macOS screenshot, browser Copy Image, Preview, etc.).
	if imgFmt, ok := firstClipboardImageFormat(formats); ok {
		trimmed := strings.TrimSpace(pastedText)
		if trimmed == "" || isLikelyImageNameOrURL(trimmed) {
			data := svc.ReadClipboardData(imgFmt)
			if raw, err := data.Read(imgFmt); err == nil && len(raw) > 0 {
				name := "image" + extForImageMIME(string(imgFmt))
				if isLikelyImageNameOrURL(trimmed) && !strings.Contains(trimmed, "://") {
					name = filepath.Base(trimmed)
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

func (s *desktop) handleComposerDrop(card ui.Element, dst *[]domain.Attachment) bool {
	if dst == nil {
		return false
	}
	_, over := ui.DataDragOver(card, composerAttachmentDropOptions)
	fileOver := card.FileDragOver()
	paths := card.DroppedFiles()
	if drop, dropped := ui.DropData(card, composerAttachmentDropOptions); dropped {
		paths = append(paths, extractAllFiles(drop.Data)...)
		if len(paths) == 0 {
			if imgFmt, ok := firstClipboardImageFormat(drop.Data.Formats()); ok {
				if raw, err := drop.Data.Read(imgFmt); err == nil && len(raw) > 0 {
					s.stageImageAttachment(dst, raw, "image"+extForImageMIME(string(imgFmt)))
				}
			}
		}
	}
	if len(paths) > 0 {
		attachments, err := s.stageAttachmentPaths(paths, maxComposerAttachments-len(*dst))
		*dst = append(*dst, attachments...)
		if err != nil {
			s.notice = s.tr(err.Error())
		}
	}
	return over || fileOver
}

func (s *desktop) composerAttachmentButton(c *ui.Context, p palette, key string, size float32, dst *[]domain.Attachment) {
	btn := ui.ButtonBase(c.Key(key)).Label(s.tr("Attach files")).
		Size(size, size).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if btn.Hovered() {
		btn.Background(p.SurfaceHover)
	}
	btn.Children(func() {
		ui.Icon(c, lucide.Paperclip()).FontSize(14.5).TextColor(p.IconMuted)
	}).OnClick(func() { s.openAttachmentPicker(dst) })
	overlay.Tooltip(c, btn, s.tr("Attach files (or paste or drop them)"), overlay.TooltipProps{})
}

func (s *desktop) openAttachmentPicker(dst *[]domain.Attachment) {
	if dst == nil || s.win == nil {
		return
	}
	slots := maxComposerAttachments - len(*dst)
	if slots <= 0 {
		s.notice = s.tr(attachmentLimitMessage)
		return
	}
	opts := mygo.OpenDialogOptions{Parent: s.win, Title: s.tr("Attach files"), Multiple: true}
	go func() {
		paths, err := mygo.Dialog.Open(opts)
		if err != nil {
			s.post(func() { s.notice = err.Error() })
			return
		}
		if len(paths) == 0 {
			return
		}
		staged, err := s.stageAttachmentPaths(paths, slots)
		s.post(func() {
			count := min(len(staged), maxComposerAttachments-len(*dst))
			*dst = append(*dst, staged[:count]...)
			if count < len(staged) {
				s.notice = s.tr(attachmentLimitMessage)
			} else if err != nil {
				s.notice = s.tr(err.Error())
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

func (s *desktop) composerAttachmentsStrip(c *ui.Context, p palette, keyPrefix string, dst *[]domain.Attachment) {
	if dst == nil || len(*dst) == 0 {
		return
	}
	items := *dst
	ui.Row(c.Key(keyPrefix+"-att-strip")).FillWidth().Wrap().Gap(8).Padding(0, 0, 4, 0).Children(func() {
		for idx, item := range items {
			i := idx
			att := item
			cardKey := fmt.Sprintf("%s-att-%d-%s", keyPrefix, i, att.ID)
			bmp := attachmentBitmap(att)
			width := float32(58)
			if bmp == nil {
				width = 172
			}
			tile := ui.Box(c.Key(cardKey)).Size(width, 58).Radius(10).
				Background(p.Surface).Border(1, p.Border).Clip()
			if !p.Dark {
				tile.Shadow(0, 1, 4, 0, ui.RGBA(15, 23, 42, 0.06))
			}
			tile.Children(func() {
				if bmp != nil {
					preview := ui.ButtonBase(c.Key(cardKey + "-open")).Label(att.Name).Fill().Cursor(ui.CursorZoomIn)
					preview.Children(func() {
						ui.Image(c, bmp).Fill().Fit(ui.Cover)
					}).OnClick(func() { s.openAttachmentGallery(*dst, i) })
				} else {
					attachmentFileLabel(c, p, att, 26)
				}

				rm := ui.ButtonBase(c.Key(cardKey+"-rm")).Label(s.tr("Remove attachment")).
					Absolute().Top(3).Right(3).Size(18, 18).Radius(9).Center().
					Background(ui.RGBA(15, 23, 42, 0.76)).Cursor(ui.CursorPointer).Transition(p.Transition)
				if rm.Hovered() {
					rm.Background(p.Danger)
				}
				rm.Children(func() {
					ui.Icon(c, lucide.X()).FontSize(10.5).TextColor(ui.RGB(255, 255, 255))
				}).OnClick(func() {
					if i >= 0 && i < len(*dst) {
						*dst = append((*dst)[:i], (*dst)[i+1:]...)
					}
				})
			})
			tip := att.Name
			if sz := formatByteSize(att.SizeBytes); sz != "" {
				tip += " · " + sz
			}
			overlay.Tooltip(c, tile, tip, overlay.TooltipProps{})
		}
	})
}

func attachmentFileLabel(c *ui.Context, p palette, att domain.Attachment, rightPadding float32) {
	ui.Row(c).Fill().Padding(0, rightPadding, 0, 10).Gap(8).AlignItems(ui.Center).Children(func() {
		fileIconView(c, att.Name, 18)
		ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
			ui.Text(c, att.Name).FontSize(12).TextColor(p.Text).SingleLine().Ellipsis("…").FillWidth()
			ui.Text(c, formatByteSize(att.SizeBytes)).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
		})
	})
}

func attachmentDisplaySize(bmp *ui.Bitmap, single bool) (float32, float32) {
	maxW, maxH := float32(168), float32(116)
	minW, minH := float32(96), float32(72)
	defW, defH := float32(140), float32(98)
	if single {
		maxW, maxH = 340, 224
		minW, minH = 128, 84
		defW, defH = 260, 168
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

func (s *desktop) messageAttachmentGrid(c *ui.Context, p palette, keyPrefix string, atts []domain.Attachment) {
	if len(atts) == 0 {
		return
	}
	single := len(atts) == 1
	frameBg := p.SurfaceRaised
	frameBorder := p.Border
	if p.Dark {
		frameBg = p.Canvas
		frameBorder = p.BorderStrong.Alpha(0.75)
	}
	ui.Row(c.Key(keyPrefix + "-msg-atts")).Wrap().Gap(8).Children(func() {
		for idx, item := range atts {
			att := item
			cardKey := fmt.Sprintf("%s-ma-%d-%s", keyPrefix, idx, att.ID)
			bmp := attachmentBitmap(att)
			var tile ui.Element
			if bmp == nil {
				tile = ui.Box(c.Key(cardKey)).Label(att.Name).Size(200, 52).Radius(10).
					Background(frameBg).Border(1, frameBorder).Clip()
				tile.Children(func() { attachmentFileLabel(c, p, att, 10) })
			} else {
				w, h := attachmentDisplaySize(bmp, single)
				tile = ui.ButtonBase(c.Key(cardKey)).Label(att.Name).Size(w, h).Radius(10).
					Background(frameBg).Border(1, frameBorder).Clip().Cursor(ui.CursorZoomIn).Transition(p.Transition)
				if tile.Hovered() {
					tile.BorderColor(p.Accent.Alpha(0.55))
				}
				tile.Children(func() {
					ui.Image(c, bmp).Fill().Fit(ui.Contain)
				}).OnClick(func() { s.openAttachmentGallery(atts, idx) })
			}
			tip := att.Name
			if sz := formatByteSize(att.SizeBytes); sz != "" {
				tip += " · " + sz
			}
			overlay.Tooltip(c, tile, tip, overlay.TooltipProps{})
		}
	})
}
