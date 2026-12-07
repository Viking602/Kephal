package ui

import (
	"image/color"
	"path/filepath"
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/workspace"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func observeImageViewerMorph(t *testing.T) *imageViewerMorphSnapshot {
	t.Helper()
	var latest imageViewerMorphSnapshot
	prev := testImageViewerObserver
	testImageViewerObserver = func(snap imageViewerMorphSnapshot) {
		latest = snap
	}
	t.Cleanup(func() { testImageViewerObserver = prev })
	return &latest
}

func TestImageViewerSharedMorphExpandChromeStagingAndShrinkBack(t *testing.T) {
	for _, tc := range []struct {
		name string
		app  string
	}{
		{name: "light", app: "light"},
		{name: "dark", app: "dark"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			imgPath := writeSamplePNG(t, dir, "hero-shot.png", 960, 540,
				color.RGBA{56, 139, 253, 255}, color.RGBA{139, 92, 246, 255})

			s := demoDesktop()
			s.snapshot.Runs = nil
			s.snapshot.Approvals = nil
			s.prefs.Theme = "nebula-glass"
			s.prefs.Appearance = tc.app
			s.prefs.Language = "en"
			s.prefs.ReduceMotion = false
			s.prefs.ShowWorkspace = true
			s.prefs.ShowChecks = false
			s.page = wsPageFiles
			for i := range s.snapshot.Threads {
				if s.snapshot.Threads[i].ID == s.selected {
					s.snapshot.Threads[i].Worktree = dir
				}
			}
			s.panels[s.selected] = &panelView{
				dir:   ".",
				files: []workspace.FileNode{{Name: "hero-shot.png", Path: "hero-shot.png"}},
			}
			s.openFile(s.selected, "hero-shot.png")

			latest := observeImageViewerMorph(t)
			tt := ui.NewTester(s.view, 1360, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
			tt.Frame()
			settleTesterFrames(tt, 600*time.Millisecond)

			originKey := "ws-img-preview-hero-shot.png"
			origEntry, ok := s.imageViewer.origins[originKey]
			if !ok || origEntry.Rect.W < 40 || origEntry.Rect.H < 40 {
				t.Fatalf("expected registered workspace image origin rect, got %+v", origEntry)
			}

			// Click inline preview image to expand into full-screen lightbox.
			tt.ClickAt(origEntry.Rect.Center())
			if !s.imageViewer.open {
				t.Fatal("expected image viewer open after clicking preview")
			}
			// The first rendered frame is already one tick into the morph.
			if !latest.HasOrigin || !latest.MorphActive {
				t.Fatalf("expected active shared-element open morph, got %+v", *latest)
			}
			if latest.K >= 0.48 || latest.ChromeAlpha != 0 {
				t.Fatalf("expected early progress and hidden chrome, got K=%.3f chrome=%.3f", latest.K, latest.ChromeAlpha)
			}
			fitCenterX := latest.FitRect.X + latest.FitRect.W*0.5
			fitCenterY := latest.FitRect.Y + latest.FitRect.H*0.5
			origCenterX := origEntry.Rect.X + origEntry.Rect.W*0.5
			origCenterY := origEntry.Rect.Y + origEntry.Rect.H*0.5
			wantX := origCenterX + (fitCenterX-origCenterX)*latest.K
			wantY := origCenterY + (fitCenterY-origCenterY)*latest.K
			if absF32(fitCenterX+latest.TranslateX-wantX) > 1 || absF32(fitCenterY+latest.TranslateY-wantY) > 1 {
				t.Fatalf("opening morph center off trajectory: got=(%.1f,%.1f) want=(%.1f,%.1f)",
					fitCenterX+latest.TranslateX, fitCenterY+latest.TranslateY, wantX, wantY)
			}
			wantRadius := 10 + (viewerTargetRadius-10)*latest.K
			if absF32(latest.ScreenRadius-wantRadius) > 0.2 {
				t.Fatalf("expected opening screen radius %.2f, got %.2f", wantRadius, latest.ScreenRadius)
			}
			if !s.isImageOriginHidden(originKey, false) {
				t.Fatal("source thumbnail should hide its duplicate bitmap while lightbox is active")
			}

			// Advance mid-flight: chrome must stay 0 before K crosses 0.48, then fade in cleanly.
			sawChromeFadeIn := false
			for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 500*time.Millisecond; elapsed += 16 * time.Millisecond {
				tt.Frame()
				if latest.MorphActive {
					if latest.K < 0.47 && latest.ChromeAlpha > 0.001 {
						t.Fatalf("chrome appeared too early at K=%.3f (chrome=%.3f)", latest.K, latest.ChromeAlpha)
					}
					if latest.K > 0.65 && latest.ChromeAlpha > 0.05 && latest.ChromeAlpha < 0.99 {
						sawChromeFadeIn = true
					}
				}
			}
			if !sawChromeFadeIn {
				t.Fatal("expected chrome to fade in progressively after displacement passed ~48%")
			}
			if tt.FrameRequested() {
				t.Fatal("image viewer open morph did not settle strictly to 0 FPS")
			}
			if latest.K != 1 || latest.Scale != 1 || latest.TranslateX != 0 || latest.TranslateY != 0 ||
				absF32(latest.ScreenRadius-6) > 0.05 || latest.ChromeAlpha != 1 {
				t.Fatalf("settled open frame mismatch: %+v", *latest)
			}

			// Close via Escape: open immediately becomes false while closing ghost shrinks back to origin.
			tt.Key(0, ui.KeyEscape)
			if s.imageViewer.open {
				t.Fatal("expected s.imageViewer.open=false immediately on Escape")
			}
			if !latest.Closing || !latest.MorphActive || !latest.HasOrigin {
				t.Fatalf("expected active shrink-back close morph, got %+v", *latest)
			}
			// Chrome must vanish within first 30% of closing (~78ms of 200ms keyboard close -> check at 80ms).
			tt.Advance(80 * time.Millisecond)
			if latest.ChromeAlpha > 0.01 {
				t.Fatalf("expected lightbox chrome faded out within first 30%% of close, got %.3f", latest.ChromeAlpha)
			}
			if !latest.Closing || latest.K <= 0 || latest.K >= 1 {
				t.Fatalf("expected image still shrinking back at 80ms, got %+v", *latest)
			}

			settleTesterFrames(tt, 400*time.Millisecond)
			if tt.FrameRequested() || latest.Closing || latest.MorphActive {
				t.Fatalf("close morph did not settle cleanly to 0 FPS: pending=%v snap=%+v", tt.FrameRequested(), *latest)
			}
			if s.isImageOriginHidden(originKey, false) {
				t.Fatal("source thumbnail must reappear cleanly after close lands")
			}
			_ = imgPath
		})
	}
}

func TestImageViewerGalleryNavigateShrinksBackToSecondThumbnail(t *testing.T) {
	dir := t.TempDir()
	img1 := writeSamplePNG(t, dir, "first-card.png", 800, 600,
		color.RGBA{56, 139, 253, 255}, color.RGBA{99, 102, 241, 255})
	img2 := writeSamplePNG(t, dir, "second-card.png", 800, 600,
		color.RGBA{16, 185, 129, 255}, color.RGBA{6, 182, 212, 255})

	s := demoDesktop()
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Theme = "nebula-glass"
	s.prefs.Appearance = "light"
	s.prefs.Language = "en"
	s.prefs.ReduceMotion = false

	atts := []domain.Attachment{
		{ID: "att1", Name: "first-card.png", Path: img1, MIMEType: "image/png"},
		{ID: "att2", Name: "second-card.png", Path: img2, MIMEType: "image/png"},
	}

	latest := observeImageViewerMorph(t)
	tt := ui.NewTester(func() {
		s.initViewReactive(ui.Current())
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(40), style.Align(style.Start)).Children(func() {
			s.messageAttachmentGrid(s.palPeek(), "gal-test", atts)
		})
		s.imageViewerOverlay()
	}, 960, 640)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)

	r1, ok1 := tt.Find("first-card.png")
	r2, ok2 := tt.Find("second-card.png")
	if !ok1 || !ok2 || absF32(r2.X-r1.X) < 40 {
		t.Fatalf("expected two distinct side-by-side attachment thumbnails: r1=%+v r2=%+v", r1, r2)
	}

	// Open from thumbnail #1.
	if err := tt.Click("first-card.png"); err != nil {
		t.Fatalf("click first thumbnail: %v", err)
	}
	settleTesterFrames(tt, 500*time.Millisecond)
	if !s.imageViewer.open || s.imageViewer.index != 0 {
		t.Fatalf("expected gallery open at 0, open=%v idx=%d", s.imageViewer.open, s.imageViewer.index)
	}

	// Press Right arrow -> directional horizontal slide from right (+X).
	tt.Key(0, ui.KeyRight)
	tt.Advance(32 * time.Millisecond)
	if !latest.GallerySliding || latest.GalleryOffsetX <= 0 {
		t.Fatalf("expected right-arrow gallery slide entering from +X, got %+v", *latest)
	}
	settleTesterFrames(tt, 300*time.Millisecond)
	if tt.FrameRequested() || s.imageViewer.index != 1 {
		t.Fatalf("expected settled gallery at index 1, pending=%v idx=%d", tt.FrameRequested(), s.imageViewer.index)
	}

	// Press Left arrow -> reverse directional slide from left (-X), then return to index 1.
	tt.Key(0, ui.KeyLeft)
	tt.Advance(32 * time.Millisecond)
	if !latest.GallerySliding || latest.GalleryOffsetX >= 0 {
		t.Fatalf("expected left-arrow gallery slide entering from -X, got %+v", *latest)
	}
	settleTesterFrames(tt, 300*time.Millisecond)
	tt.Key(0, ui.KeyRight)
	settleTesterFrames(tt, 300*time.Millisecond)

	// Press Escape while on image #2: must shrink back to thumbnail #2's rect (NOT #1's!).
	tt.Key(0, ui.KeyEscape)
	if !latest.Closing || !latest.HasOrigin {
		t.Fatalf("expected closing morph with live origin on image #2, got %+v", *latest)
	}
	if absF32(latest.OriginRect.X-r2.X) > 1.0 || absF32(latest.OriginRect.Y-r2.Y) > 1.0 {
		t.Fatalf("expected shrink-back target to be thumbnail #2 (%+v), got %+v", r2, latest.OriginRect)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	if tt.FrameRequested() || latest.Closing {
		t.Fatalf("shrink-back to thumbnail #2 did not settle to 0 FPS: pending=%v snap=%+v", tt.FrameRequested(), *latest)
	}
}

func TestImageViewerMidFlightInterruptAndZoomedFallback(t *testing.T) {
	dir := t.TempDir()
	img := writeSamplePNG(t, dir, "interrupt.png", 900, 600,
		color.RGBA{244, 63, 94, 255}, color.RGBA{249, 115, 22, 255})

	s := demoDesktop()
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Theme = "nebula-glass"
	s.prefs.Appearance = "dark"
	s.prefs.ReduceMotion = false

	atts := []domain.Attachment{
		{ID: "int1", Name: "interrupt.png", Path: img, MIMEType: "image/png"},
	}

	latest := observeImageViewerMorph(t)
	tt := ui.NewTester(func() {
		s.initViewReactive(ui.Current())
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(40), style.Align(style.Start)).Children(func() {
			s.messageAttachmentGrid(s.palPeek(), "int-test", atts)
		})
		s.imageViewerOverlay()
	}, 960, 640)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)

	// 1. Interrupt mid-open with Escape -> close starts from current live K (< 0.95), not 1.0.
	if err := tt.Click("interrupt.png"); err != nil {
		t.Fatalf("click thumb: %v", err)
	}
	tt.Advance(16 * time.Millisecond)
	midOpenK := latest.K
	if midOpenK <= 0.1 || midOpenK >= 0.95 {
		t.Fatalf("expected mid-flight open K in (0.1, 0.95) at 48ms, got %.3f", midOpenK)
	}
	tt.Key(0, ui.KeyEscape)
	if !latest.Closing || absF32(s.imageViewer.morphFromK-midOpenK) > 0.05 || latest.K <= 0 || latest.K > midOpenK {
		t.Fatalf("mid-open Escape should start closing from live K %.3f, got closing=%v start=%.3f K=%.3f",
			midOpenK, latest.Closing, s.imageViewer.morphFromK, latest.K)
	}

	// 2. Interrupt mid-close by clicking the thumbnail again -> takes over cleanly without locking input.
	tt.Advance(48 * time.Millisecond)
	if err := tt.Click("interrupt.png"); err != nil {
		t.Fatalf("click thumb mid-close must not be blocked: %v", err)
	}
	if !s.imageViewer.open || latest.Closing {
		t.Fatalf("expected immediate reopen on mid-close click: open=%v snap=%+v", s.imageViewer.open, *latest)
	}
	settleTesterFrames(tt, 500*time.Millisecond)

	// 3. Zoom & rotate -> Escape gracefully falls back to centered scale-fade instead of morphing rotated box.
	tt.Key(0, ui.KeyEqual)
	tt.Key(0, ui.KeyR)
	tt.Frame()
	tt.Key(0, ui.KeyEscape)
	if !latest.Closing || latest.HasOrigin {
		t.Fatalf("expected fallback close (HasOrigin=false) when zoomed/rotated, got %+v", *latest)
	}
	if latest.TranslateX != 0 || latest.TranslateY != 0 {
		t.Fatalf("fallback close must not translate off-center, got (%.1f,%.1f)", latest.TranslateX, latest.TranslateY)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	if tt.FrameRequested() || latest.Closing {
		t.Fatalf("fallback close did not settle to 0 FPS: pending=%v snap=%+v", tt.FrameRequested(), *latest)
	}
}

func TestImageViewerMissingImageAndReduceMotion150msFade(t *testing.T) {
	dir := t.TempDir()
	img1 := writeSamplePNG(t, dir, "rm1.png", 800, 600, color.RGBA{56, 139, 253, 255}, color.RGBA{16, 185, 129, 255})
	img2 := writeSamplePNG(t, dir, "rm2.png", 800, 600, color.RGBA{139, 92, 246, 255}, color.RGBA{236, 72, 153, 255})

	// 1. Missing image opens & closes safely without panic or NaN.
	t.Run("missing-image", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.ReduceMotion = false
		latest := observeImageViewerMorph(t)
		tt, c := newTesterWithContext(s.imageViewerOverlay, 900, 600)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		c.Post(func() { s.openImageFile(filepath.Join(dir, "does-not-exist.png"), "missing.png") })
		tt.Frame()
		settleTesterFrames(tt, 500*time.Millisecond)
		if !tt.HasText(s.tr("Unable to load image")) {
			t.Fatalf("expected missing image error notice, texts=%v", tt.Texts())
		}
		if tt.FrameRequested() {
			t.Fatal("missing image state did not settle to 0 FPS")
		}
		c.Post(s.closeImageViewer)
		tt.Frame()
		settleTesterFrames(tt, 300*time.Millisecond)
		if tt.FrameRequested() || s.imageViewer.open || s.imageViewer.morphClosing {
			t.Fatalf("missing image close did not settle cleanly: pending=%v open=%v closing=%v",
				tt.FrameRequested(), s.imageViewer.open, s.imageViewer.morphClosing)
		}
		_ = latest
	})

	// 2. ReduceMotion (both OS & app pref): zero displacement/scale + 150ms pure opacity fade.
	for _, mode := range []string{"os-pref", "app-pref"} {
		t.Run("reduce-motion-"+mode, func(t *testing.T) {
			s := demoDesktop()
			s.snapshot.Runs = nil
			s.snapshot.Approvals = nil
			s.prefs.Theme = "nebula-glass"
			s.prefs.Appearance = "light"
			s.prefs.ReduceMotion = mode == "app-pref"

			atts := []domain.Attachment{
				{ID: "rm1", Name: "rm1.png", Path: img1, MIMEType: "image/png"},
				{ID: "rm2", Name: "rm2.png", Path: img2, MIMEType: "image/png"},
			}
			latest := observeImageViewerMorph(t)
			tt := ui.NewTesterWith(func() {
				s.initViewReactive(ui.Current())
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(32), style.Align(style.Start)).Children(func() {
					s.messageAttachmentGrid(s.palPeek(), "rm-gal", atts)
				})
				s.imageViewerOverlay()
			}, 900, 600, ui.TesterOptions{ReduceMotion: mode == "os-pref", Preferences: ui.Preferences{TextScale: 1}})
			tt.Frame()

			if err := tt.Click("rm1.png"); err != nil {
				t.Fatalf("click rm1: %v", err)
			}
			tt.Advance(64 * time.Millisecond)
			if latest.TranslateX != 0 || latest.TranslateY != 0 || latest.Scale != 1 {
				t.Fatalf("ReduceMotion must remove all displacement and scale, got tx=%.2f ty=%.2f scale=%.2f",
					latest.TranslateX, latest.TranslateY, latest.Scale)
			}
			if latest.BackdropAlpha <= 0.1 || latest.BackdropAlpha >= 0.98 {
				t.Fatalf("expected ~150ms fade under ReduceMotion at 64ms, got alpha=%.3f", latest.BackdropAlpha)
			}
			settleTesterFrames(tt, 250*time.Millisecond)
			if tt.FrameRequested() || latest.BackdropAlpha != 1 {
				t.Fatalf("ReduceMotion open fade did not settle: pending=%v snap=%+v", tt.FrameRequested(), *latest)
			}

			// Gallery Right under ReduceMotion: zero X offset, pure fade.
			tt.Key(0, ui.KeyRight)
			tt.Advance(48 * time.Millisecond)
			if latest.GalleryOffsetX != 0 {
				t.Fatalf("ReduceMotion gallery switch must not slide horizontally, got offsetX=%.2f", latest.GalleryOffsetX)
			}
			settleTesterFrames(tt, 250*time.Millisecond)

			// Close under ReduceMotion: zero scale/displacement, 150ms fade out to 0 FPS.
			tt.Key(0, ui.KeyEscape)
			tt.Advance(64 * time.Millisecond)
			if latest.TranslateX != 0 || latest.TranslateY != 0 || latest.Scale != 1 {
				t.Fatalf("ReduceMotion close must have zero displacement/scale, got %+v", *latest)
			}
			settleTesterFrames(tt, 250*time.Millisecond)
			if tt.FrameRequested() || latest.Closing {
				t.Fatalf("ReduceMotion close did not settle to 0 FPS: pending=%v snap=%+v", tt.FrameRequested(), *latest)
			}
		})
	}
}

func TestImageViewerKeyboardFocusOpenAndRestoreOnEscape(t *testing.T) {
	dir := t.TempDir()
	img := writeSamplePNG(t, dir, "kbd-focus.png", 800, 600, color.RGBA{56, 139, 253, 255}, color.RGBA{99, 102, 241, 255})

	s := demoDesktop()
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Language = "en"
	s.prefs.ReduceMotion = true

	atts := []domain.Attachment{
		{ID: "kf1", Name: "kbd-focus.png", Path: img, MIMEType: "image/png"},
	}

	tt := ui.NewTester(func() {
		s.initViewReactive(ui.Current())
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(32), style.Align(style.Start)).Children(func() {
			s.messageAttachmentGrid(s.palPeek(), "kf-gal", atts)
		})
		s.imageViewerOverlay()
	}, 900, 600)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Tab to thumbnail -> Space opens viewer -> focus enters Close button -> Esc restores focus to thumbnail.
	tt.Key(0, ui.KeyTab)
	tt.Frame()
	if !tt.Focused("kbd-focus.png") {
		t.Fatal("expected Tab to focus thumbnail button")
	}
	tt.Key(0, ui.KeySpace)
	tt.Frame()
	if !s.imageViewer.open {
		t.Fatal("expected Space to open image viewer")
	}
	if !tt.Focused(s.tr("Close") + " (Esc)") {
		t.Fatal("expected keyboard-opened viewer to move focus to Close button")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if s.imageViewer.open {
		t.Fatal("expected Escape to close image viewer")
	}
	if !tt.Focused("kbd-focus.png") {
		t.Fatal("expected Escape to restore focus back to triggering thumbnail")
	}
}

func TestImageViewerRenderedFrameAlignsWithThumbnailOrigin(t *testing.T) {
	dir := t.TempDir()
	// Distinct magenta fill so rendered pixel bounds can be verified unambiguously.
	img := writeSamplePNG(t, dir, "offcenter-shot.png", 1200, 750,
		color.RGBA{255, 0, 220, 255}, color.RGBA{255, 0, 220, 255})

	s := demoDesktop()
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Theme = "nebula-glass"
	s.prefs.Appearance = "light"
	s.prefs.Language = "en"
	s.prefs.ReduceMotion = false

	atts := []domain.Attachment{
		{ID: "oc1", Name: "offcenter-shot.png", Path: img, MIMEType: "image/png"},
	}

	latest := observeImageViewerMorph(t)
	tt := ui.NewTester(func() {
		s.initViewReactive(ui.Current())
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill),
			style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
			// Position thumbnail far off-center (top-right, like a user chat bubble).
			ui.Box().Style(style.Position(style.Absolute), style.Left(760), style.Top(84)).Children(func() {
				s.messageAttachmentGrid(s.palPeek(), "offc", atts)
			})
		})
		s.imageViewerOverlay()
	}, 1280, 800)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Frame()

	origKey := "offc-ma-0-oc1"
	origEntry, ok := s.imageViewer.origins[origKey]
	if !ok || origEntry.Rect.W < 100 || origEntry.Rect.H < 60 {
		t.Fatalf("expected registered off-center thumbnail origin, got %+v", origEntry)
	}
	origR := origEntry.Rect
	origCX, origCY := origR.X+origR.W*0.5, origR.Y+origR.H*0.5

	// Open by clicking the off-center thumbnail.
	tt.ClickAt(ui.Point{X: origCX, Y: origCY})
	if !s.imageViewer.open || !latest.MorphActive || !latest.HasOrigin {
		t.Fatalf("expected active open morph with origin, open=%v snap=%+v", s.imageViewer.open, *latest)
	}
	saveShotIfRequested(t, "iv-morph-frame0", tt.Image())

	// 1. The click advances a frame. Check that its rendered bounds follow the
	// trajectory from the thumbnail at the progress reported for that frame.
	imgNode, ok := tt.AccessByRole(ui.RoleImage, "offcenter-shot.png")
	if !ok {
		t.Fatalf("expected lightbox RoleImage node, access=%+v", tt.AccessAll())
	}
	b0 := imgNode.Bounds
	fit := latest.FitRect
	k := latest.K
	wantCX := origCX + (fit.Center().X-origCX)*k
	wantCY := origCY + (fit.Center().Y-origCY)*k
	wantW := origR.W + (fit.W-origR.W)*k
	wantH := origR.H + (fit.H-origR.H)*k
	if absF32(b0.Center().X-wantCX) > 2.5 || absF32(b0.Center().Y-wantCY) > 2.5 ||
		absF32(b0.W-wantW) > 2.5 || absF32(b0.H-wantH) > 2.5 {
		t.Fatalf("first rendered image bounds off trajectory: rendered=%+v thumbnail=%+v snap=%+v", b0, origR, *latest)
	}

	// 2. Verify the magenta pixels in that frame follow the same center.
	shot := tt.Image()
	minX, minY := shot.Bounds().Max.X, shot.Bounds().Max.Y
	maxX, maxY := -1, -1
	for y := shot.Bounds().Min.Y; y < shot.Bounds().Max.Y; y++ {
		for x := shot.Bounds().Min.X; x < shot.Bounds().Max.X; x++ {
			off := shot.PixOffset(x, y)
			r, g, b := shot.Pix[off], shot.Pix[off+1], shot.Pix[off+2]
			if r > 200 && g < 60 && b > 160 {
				if x < minX {
					minX = x
				}
				if y < minY {
					minY = y
				}
				if x > maxX {
					maxX = x
				}
				if y > maxY {
					maxY = y
				}
			}
		}
	}
	if maxX < 0 {
		t.Fatal("expected visible magenta image pixels on frame 0")
	}
	pixCX := float32(minX+maxX+1) * 0.5
	pixCY := float32(minY+maxY+1) * 0.5
	if absF32(pixCX-wantCX) > 2.0 || absF32(pixCY-wantCY) > 2.0 {
		t.Fatalf("first rasterized image center (%.1f,%.1f) off trajectory (%.1f,%.1f), pixRect=[%d,%d..%d,%d] thumb=%+v",
			pixCX, pixCY, wantCX, wantCY, minX, minY, maxX+1, maxY+1, origR)
	}

	// 3. Mid-flight open: rendered center must sit on exact straight line from thumbnail to fitRect.
	tt.Advance(110 * time.Millisecond)
	saveShotIfRequested(t, "iv-morph-mid", tt.Image())
	if imgMid, ok := tt.AccessByRole(ui.RoleImage, "offcenter-shot.png"); ok && latest.MorphActive {
		fitCX := latest.FitRect.X + latest.FitRect.W*0.5
		fitCY := latest.FitRect.Y + latest.FitRect.H*0.5
		wantCX := origCX + (fitCX-origCX)*latest.K
		wantCY := origCY + (fitCY-origCY)*latest.K
		gotCX := imgMid.Bounds.X + imgMid.Bounds.W*0.5
		gotCY := imgMid.Bounds.Y + imgMid.Bounds.H*0.5
		if absF32(gotCX-wantCX) > 2.5 || absF32(gotCY-wantCY) > 2.5 {
			t.Fatalf("mid-flight open image center off trajectory: got=(%.1f,%.1f) want=(%.1f,%.1f) K=%.3f bounds=%+v",
				gotCX, gotCY, wantCX, wantCY, latest.K, imgMid.Bounds)
		}
	}

	// Settle open, then close via Escape and check mid-close trajectory lands straight back on thumbnail.
	settleTesterFrames(tt, 400*time.Millisecond)
	tt.Key(0, ui.KeyEscape)
	tt.Advance(140 * time.Millisecond)
	saveShotIfRequested(t, "iv-morph-close-mid", tt.Image())
	if imgClose, ok := tt.AccessByRole(ui.RoleImage, "offcenter-shot.png"); ok && latest.Closing && latest.MorphActive {
		fitCX := latest.FitRect.X + latest.FitRect.W*0.5
		fitCY := latest.FitRect.Y + latest.FitRect.H*0.5
		wantCX := origCX + (fitCX-origCX)*latest.K
		wantCY := origCY + (fitCY-origCY)*latest.K
		gotCX := imgClose.Bounds.X + imgClose.Bounds.W*0.5
		gotCY := imgClose.Bounds.Y + imgClose.Bounds.H*0.5
		if absF32(gotCX-wantCX) > 2.5 || absF32(gotCY-wantCY) > 2.5 {
			t.Fatalf("mid-flight close image center off trajectory: got=(%.1f,%.1f) want=(%.1f,%.1f) K=%.3f bounds=%+v",
				gotCX, gotCY, wantCX, wantCY, latest.K, imgClose.Bounds)
		}
	}
	settleTesterFrames(tt, 300*time.Millisecond)
}
