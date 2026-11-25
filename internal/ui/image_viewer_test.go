package ui

import (
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"testing"
	"time"

	"vortex/internal/domain"
	"vortex/internal/workspace"
	"github.com/egoist/mygo/ui"
)

func writeSamplePNG(t *testing.T, dir, name string, w, h int, c1, c2 color.RGBA) string {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			fx := float64(x) / float64(max(1, w-1))
			fy := float64(y) / float64(max(1, h-1))
			tBlend := (fx + fy) * 0.5
			r := uint8(float64(c1.R)*(1-tBlend) + float64(c2.R)*tBlend)
			g := uint8(float64(c1.G)*(1-tBlend) + float64(c2.G)*tBlend)
			b := uint8(float64(c1.B)*(1-tBlend) + float64(c2.B)*tBlend)
			// Draw a crisp inner frame & geometric accent so rotation/zoom is visually obvious
			if x < 18 || y < 18 || x >= w-18 || y >= h-18 {
				r, g, b = 28, 34, 48
			} else if (x > w/6 && x < w/2) && (y > h/5 && y < h*2/5) {
				r, g, b = 250, 252, 255
			}
			img.SetRGBA(x, y, color.RGBA{R: r, G: g, B: b, A: 255})
		}
	}
	full := filepath.Join(dir, name)
	f, err := os.Create(full)
	if err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(f, img); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	return full
}

func TestToolImageThumbnail(t *testing.T) {
	const name = "turn warnings hover.png"
	dir := t.TempDir()
	file := writeSamplePNG(t, dir, name, 960, 540, color.RGBA{56, 139, 253, 255}, color.RGBA{139, 92, 246, 255})
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	const runID = "image-preview-run"
	s.snapshot.Runs = []domain.Run{
		{ID: runID, ThreadID: s.selected, Kind: "agent", State: domain.Running, StartedAt: time.Now()},
	}
	v := s.session(s.selected)
	v.history = []domain.Entry{
		{Seq: 1, ID: "view-image", RunID: runID, Kind: "tool", Title: "Image · " + file, Status: "completed", Text: `{"path":"turn warnings hover.png"}`},
		{Seq: 2, ID: "missing-image", RunID: runID, Kind: "tool", Title: "Image · " + filepath.Join(dir, "missing.png"), Status: "completed"},
	}
	v.expanded["work-hdr/"+runID] = true
	tt := ui.NewTester(s.view, 1000, 720)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// V1 Breathing Trace (SPEC §5.3): Image tool steps render directly inline with
	// a 168×104 preview thumbnail below the step row (never hidden inside an explore group).
	header, headerOK := tt.Find(name)
	thumb, thumbOK := tt.AccessByRole(ui.RoleButton, "预览图片")
	next, nextOK := tt.Find("missing.png")
	if !headerOK || !thumbOK || !nextOK || thumb.Bounds.Y < header.Y+header.H || thumb.Bounds.Y+thumb.Bounds.H > next.Y {
		t.Fatalf("expected an inline thumbnail between the tool header and the next row, header=%+v thumb=%+v next=%+v", header, thumb.Bounds, next)
	}
	if thumb.Bounds.W <= 24 || thumb.Bounds.W > 168 || thumb.Bounds.H <= 24 || thumb.Bounds.H > 104 {
		t.Fatalf("expected a compact V1 168x104 thumbnail, got %+v", thumb.Bounds)
	}
	saveSnapshot(t, os.Getenv("AKIVLI_SNAPSHOT_DIR"), "tool-image-thumbnail", tt)

	tt.ClickAt(thumb.Bounds.X+thumb.Bounds.W/2, thumb.Bounds.Y+thumb.Bounds.H/2)
	if view := &s.imageViewer; !view.open || len(view.items) != 1 || view.items[0].Path != file {
		t.Fatalf("thumbnail should open the original image, got %+v", view)
	}
	if v.expanded["view-image"] {
		t.Fatal("clicking the thumbnail should not expand tool output")
	}
	if w, h := ui.ImageSize(s.imageViewer.items[0].Src); w != 960 || h != 540 {
		t.Fatalf("expected original image dimensions, got %v × %v", w, h)
	}
}

func TestBuiltInImageViewerGalleryZoomRotateAndWorkspacePreview(t *testing.T) {
	dir := t.TempDir()
	img1 := writeSamplePNG(t, dir, "dashboard-preview.png", 960, 600, color.RGBA{56, 139, 253, 255}, color.RGBA{139, 92, 246, 255})
	img2 := writeSamplePNG(t, dir, "mobile-dark.png", 420, 760, color.RGBA{16, 185, 129, 255}, color.RGBA{14, 165, 233, 255})

	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = false
	s.page = 0
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == s.selected {
			s.snapshot.Threads[i].Worktree = dir
		}
	}

	// 1. Workspace inline image preview (must NOT show "This file is binary.")
	pv := s.panel(s.selected)
	pv.files = []workspace.FileNode{
		{Name: "dashboard-preview.png", Path: "dashboard-preview.png"},
		{Name: "mobile-dark.png", Path: "mobile-dark.png"},
	}
	s.openFile(s.selected, "dashboard-preview.png")

	tt := ui.NewTester(s.view, 1380, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if tt.HasText("这是二进制文件") || tt.HasText("This file is binary.") {
		t.Fatal("workspace image preview must render image instead of binary placeholder")
	}
	if !tt.HasText("全屏查看") || !tt.HasText("960 × 600") {
		t.Fatalf("expected inline workspace image preview controls & dimensions, texts=%v", tt.Texts())
	}
	snapDir := os.Getenv("AKIVLI_SNAPSHOT_DIR")
	if snapDir != "" {
		saveSnapshot(t, snapDir, "workspace-image-preview-light", tt)
	}

	// 2. Clicking "全屏查看" opens the built-in image lightbox gallery at 1 / 2
	if err := tt.Click("全屏查看"); err != nil {
		t.Fatalf("click Open in viewer failed: %v", err)
	}
	tt.Frame()
	if !s.imageViewer.open || len(s.imageViewer.items) != 2 || s.imageViewer.index != 0 {
		t.Fatalf("expected lightbox open with 2-image gallery at index 0, got open=%v len=%d idx=%d",
			s.imageViewer.open, len(s.imageViewer.items), s.imageViewer.index)
	}
	for _, want := range []string{"dashboard-preview.png", "960 × 600", "1 / 2"} {
		if !tt.HasText(want) {
			t.Fatalf("lightbox missing %q, texts=%v", want, tt.Texts())
		}
	}
	if snapDir != "" {
		saveSnapshot(t, snapDir, "image-lightbox-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		tt.Advance(220 * time.Millisecond)
		saveSnapshot(t, snapDir, "image-lightbox-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 3. Keyboard gallery navigation (Right arrow -> 2 / 2), zoom (+), rotate (R), Esc close
	tt.Key(0, ui.KeyRight)
	tt.Frame()
	if s.imageViewer.index != 1 || !tt.HasText("mobile-dark.png") || !tt.HasText("2 / 2") {
		t.Fatalf("expected Right arrow to switch to image 2/2, idx=%d texts=%v", s.imageViewer.index, tt.Texts())
	}

	beforeScale := s.imageViewer.scale
	tt.Key(0, ui.KeyEqual)
	tt.Frame()
	if s.imageViewer.scale <= beforeScale {
		t.Fatalf("expected '+' shortcut to zoom in: before=%v after=%v", beforeScale, s.imageViewer.scale)
	}

	tt.Key(0, ui.KeyR)
	tt.Frame()
	if s.imageViewer.quarter != 1 {
		t.Fatalf("expected 'R' shortcut to rotate 90 deg, got quarter=%d", s.imageViewer.quarter)
	}

	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if s.imageViewer.open {
		t.Fatal("expected Escape to close built-in image viewer")
	}

	// 4. Markdown image link opens built-in viewer directly (never OS fallback)
	curT, _ := s.current()
	s.openMarkdownLink(curT, img1)
	if !s.imageViewer.open || s.imageViewer.items[0].Path != img1 {
		t.Fatalf("expected openMarkdownLink on image file to open built-in viewer, got open=%v items=%+v", s.imageViewer.open, s.imageViewer.items)
	}
	s.closeImageViewer()

	// 5. Message attachment gallery opens built-in viewer at clicked index
	s.openAttachmentGallery([]domain.Attachment{
		{ID: "a1", Name: "dashboard-preview.png", Path: img1},
		{ID: "doc", Name: "notes.md", Path: "notes.md", MIMEType: "text/markdown"},
		{ID: "a2", Name: "mobile-dark.png", Path: img2},
	}, 2)
	if !s.imageViewer.open || s.imageViewer.index != 1 || len(s.imageViewer.items) != 2 {
		t.Fatalf("expected attachment gallery open at index 1, got open=%v idx=%d len=%d",
			s.imageViewer.open, s.imageViewer.index, len(s.imageViewer.items))
	}
}
