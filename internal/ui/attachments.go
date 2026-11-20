package ui

import (
	"bytes"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	"image/png"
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
		return domain.Attachment{}, fmt.Errorf("image exceeds 20 MiB limit")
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

	dir := s.attachmentsDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return domain.Attachment{}, err
	}
	id := domain.ID()
	name := strings.TrimSpace(origName)
	if name == "" {
		name = "image" + ext
	}
	dest := filepath.Join(dir, id+ext)
	if err := os.WriteFile(dest, outBytes, 0o600); err != nil {
		return domain.Attachment{}, err
	}
	// Pre-warm bitmap cache immediately so the thumbnail paints on the very next frame.
	if bmp := decodeAttachmentBitmapBytes(outBytes); bmp != nil {
		attachmentBitmapMu.Lock()
		attachmentBitmapCache[dest] = bmp
		attachmentBitmapMu.Unlock()
	}
	return domain.Attachment{
		ID:        id,
		Name:      name,
		Path:      dest,
		MIMEType:  mime,
		SizeBytes: int64(len(outBytes)),
	}, nil
}

func (s *desktop) saveAttachmentFromFile(srcPath string) (domain.Attachment, error) {
	p := strings.TrimSpace(srcPath)
	if p == "" {
		return domain.Attachment{}, fmt.Errorf("empty path")
	}
	st, err := os.Stat(p)
	if err != nil {
		return domain.Attachment{}, err
	}
	if st.IsDir() {
		return domain.Attachment{}, fmt.Errorf("cannot attach directory")
	}
	if st.Size() > maxAttachmentBytes {
		return domain.Attachment{}, fmt.Errorf("image exceeds 20 MiB limit")
	}
	raw, err := os.ReadFile(p)
	if err != nil {
		return domain.Attachment{}, err
	}
	return s.saveAttachmentBytes(raw, filepath.Base(p))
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

func appendAttachment(dst *[]domain.Attachment, att domain.Attachment) {
	if dst == nil || att.Path == "" {
		return
	}
	if len(*dst) >= maxComposerAttachments {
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
// When the clipboard holds a copied screenshot/image (PNG/JPEG/WebP/GIF) or copied image
// file(s) (transfer.FileList), it saves and stages them as attachments and returns true.
func (s *desktop) handleComposerPaste(c *ui.Context, dst *[]domain.Attachment, pastedText string) bool {
	if c == nil || dst == nil {
		return false
	}
	svc := c.Services()
	formats := svc.ClipboardFormats()
	if len(formats) == 0 {
		return false
	}

	// 1. Check copied image files (e.g. Cmd+C on one or more images in Finder) first.
	if slices.Contains(formats, transfer.FileList) {
		data := svc.ReadClipboardData(transfer.FileList)
		if files := extractAllFiles(data); len(files) > 0 {
			attached := 0
			for _, f := range files {
				if !isImageFilePath(f) {
					continue
				}
				if att, err := s.saveAttachmentFromFile(f); err == nil {
					appendAttachment(dst, att)
					attached++
				} else {
					s.notice = err.Error()
				}
			}
			if attached > 0 {
				return true
			}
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
				if att, err := s.saveAttachmentBytes(raw, name); err == nil {
					appendAttachment(dst, att)
					return true
				} else {
					s.notice = err.Error()
					return true
				}
			}
		}
	}
	return false
}

var composerImageDropOpts = transfer.DropOptions{
	Formats:    []transfer.Format{transfer.FileList, transfer.PNG, transfer.Format("image/jpeg"), transfer.Format("image/webp")},
	Operations: transfer.Copy,
}

func (s *desktop) handleComposerDrop(card ui.Element, dst *[]domain.Attachment) bool {
	if dst == nil {
		return false
	}
	_, over := ui.DataDragOver(card, composerImageDropOpts)
	if drop, dropped := ui.DropData(card, composerImageDropOpts); dropped {
		attached := 0
		for _, f := range extractAllFiles(drop.Data) {
			if !isImageFilePath(f) {
				continue
			}
			if att, err := s.saveAttachmentFromFile(f); err == nil {
				appendAttachment(dst, att)
				attached++
			} else {
				s.notice = err.Error()
			}
		}
		if attached == 0 {
			if imgFmt, ok := firstClipboardImageFormat(drop.Data.Formats()); ok {
				if raw, err := drop.Data.Read(imgFmt); err == nil && len(raw) > 0 {
					if att, err := s.saveAttachmentBytes(raw, "image"+extForImageMIME(string(imgFmt))); err == nil {
						appendAttachment(dst, att)
					} else {
						s.notice = err.Error()
					}
				}
			}
		}
	}
	return over
}

func (s *desktop) openImageAttachmentPicker(dst *[]domain.Attachment) {
	if dst == nil || s.win == nil {
		return
	}
	go func() {
		paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{
			Parent:   s.win,
			Title:    s.tr("Attach images"),
			Multiple: true,
			Filters: []mygo.FileFilter{{
				Name:       s.tr("Images"),
				Extensions: []string{"png", "jpg", "jpeg", "gif", "webp"},
				MIMETypes:  []string{"image/*"},
			}},
		})
		if err != nil || len(paths) == 0 {
			return
		}
		var staged []domain.Attachment
		var lastErr error
		for _, p := range paths {
			if att, serr := s.saveAttachmentFromFile(p); serr == nil {
				staged = append(staged, att)
			} else {
				lastErr = serr
			}
		}
		s.post(func() {
			for _, att := range staged {
				appendAttachment(dst, att)
			}
			if lastErr != nil && len(staged) == 0 {
				s.notice = lastErr.Error()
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
			tile := ui.Box(c.Key(cardKey)).Size(58, 58).Radius(10).
				Background(p.Surface).Border(1, p.Border).Clip()
			if !p.Dark {
				tile.Shadow(0, 1, 4, 0, ui.RGBA(15, 23, 42, 0.06))
			}
			tile.Children(func() {
				if bmp := loadAttachmentBitmap(att.Path); bmp != nil {
					preview := ui.ButtonBase(c.Key(cardKey + "-open")).Label(att.Name).Fill().Cursor(ui.CursorPointer)
					preview.Children(func() {
						ui.Image(c, bmp).Fill().Fit(ui.Cover)
					}).OnClick(func() { s.openFolderInOS(att.Path) })
				} else {
					ui.Column(c).Fill().Center().Gap(2).Children(func() {
						fileIconView(c, att.Name, 18)
						ui.Text(c, att.Name).FontSize(9.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(50)
					})
				}

				rm := ui.ButtonBase(c.Key(cardKey+"-rm")).Label(s.tr("Remove image")).
					Absolute().Top(3).Right(3).Size(18, 18).Radius(9).Center().
					Background(ui.RGBA(15, 23, 42, 0.76)).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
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

func (s *desktop) messageAttachmentGrid(c *ui.Context, p palette, keyPrefix string, atts []domain.Attachment) {
	if len(atts) == 0 {
		return
	}
	single := len(atts) == 1
	ui.Row(c.Key(keyPrefix+"-msg-atts")).Wrap().Gap(8).Children(func() {
		for idx, item := range atts {
			att := item
			cardKey := fmt.Sprintf("%s-ma-%d-%s", keyPrefix, idx, att.ID)
			w, h := float32(128), float32(92)
			if single {
				w, h = 216, 148
			}
			btn := ui.ButtonBase(c.Key(cardKey)).Label(att.Name).Size(w, h).Radius(10).
				Background(p.Surface).Border(1, p.BorderSubtle).Clip().Cursor(ui.CursorPointer)
			btn.Children(func() {
				if bmp := loadAttachmentBitmap(att.Path); bmp != nil {
					ui.Image(c, bmp).Fill().Fit(ui.Cover)
				} else {
					ui.Row(c).Fill().Center().Gap(6).Padding(0, 8).Children(func() {
						fileIconView(c, att.Name, 16)
						ui.Text(c, att.Name).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
					})
				}
			}).OnClick(func() { s.openFolderInOS(att.Path) })
			tip := att.Name
			if sz := formatByteSize(att.SizeBytes); sz != "" {
				tip += " · " + sz
			}
			overlay.Tooltip(c, btn, tip, overlay.TooltipProps{})
		}
	})
}
