package ui

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	"image/png"
	"io"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/plugins/glass"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/transfer"
	"github.com/egoist/mygo/ui"
	xdraw "golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

const (
	defaultWallpaperBlur        = 25 // 0..100: 0 = sharp original image, 25 = gentle soft focus, 100 = deep bokeh blur
	defaultWallpaperTextClarity = 50 // 0..100: 0 = original theme ink, 50 = deeper readable ink, 100 = deepest high-contrast ink (no backing plates)
	maxWallpaperBytes           = 32 << 20
	maxWallpaperDimension       = 2560
	maxWallpaperThumbDim        = 320
	maxCustomWallpapers         = 24
	wallpaperPresetPrefix       = "preset:"
)

func clampWallpaperBlur(v int) int {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}

func clampWallpaperTextClarity(v int) int {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}

func normalizeWallpaperFit(fit string) string {
	switch strings.ToLower(strings.TrimSpace(fit)) {
	case "contain":
		return "contain"
	default:
		return "cover"
	}
}

func uiFitForWallpaper(fit string) ui.Fit {
	if normalizeWallpaperFit(fit) == "contain" {
		return ui.Contain
	}
	return ui.Cover
}

// ─── Built-in Curated Artistic Wallpapers ───

type wallpaperPreset struct {
	ID       string
	NameKey  string
	Fallback string
}

var wallpaperPresets = []wallpaperPreset{
	{ID: "alpine-dusk", NameKey: "Alpine Mist", Fallback: "Alpine Mist"},
	{ID: "prism-waves", NameKey: "Silk Waves", Fallback: "Silk Waves"},
	{ID: "celestial-bloom", NameKey: "Celestial Field", Fallback: "Celestial Field"},
}

func wallpaperPresetRef(id string) string {
	return wallpaperPresetPrefix + id
}

func parseWallpaperPresetRef(ref string) (string, bool) {
	id, ok := strings.CutPrefix(strings.TrimSpace(ref), wallpaperPresetPrefix)
	if !ok || id == "" {
		return "", false
	}
	for _, pr := range wallpaperPresets {
		if pr.ID == id {
			return id, true
		}
	}
	return "", false
}

var (
	presetWallpapersMu    sync.RWMutex
	presetWallpapersFull  = map[string]*ui.Bitmap{}
	presetWallpapersThumb = map[string]*ui.Bitmap{}
)

func presetWallpaperBitmap(id string, thumb bool) *ui.Bitmap {
	if bmp := cachedPresetWallpaperBitmap(id, thumb); bmp != nil {
		return bmp
	}
	w, h := 1280, 800
	if thumb {
		w, h = 224, 140
	}
	img := renderPresetWallpaperImage(id, w, h)
	if img == nil {
		return nil
	}
	bmp := ui.NewBitmap(img)
	presetWallpapersMu.Lock()
	if thumb {
		presetWallpapersThumb[id] = bmp
	} else {
		presetWallpapersFull[id] = bmp
	}
	presetWallpapersMu.Unlock()
	return bmp
}

func cachedPresetWallpaperBitmap(id string, thumb bool) *ui.Bitmap {
	presetWallpapersMu.RLock()
	defer presetWallpapersMu.RUnlock()
	if thumb {
		return presetWallpapersThumb[id]
	}
	return presetWallpapersFull[id]
}

func smoothstepF64(edge0, edge1, x float64) float64 {
	if edge1 == edge0 {
		if x < edge0 {
			return 0
		}
		return 1
	}
	t := clamp01F64((x - edge0) / (edge1 - edge0))
	return t * t * (3 - 2*t)
}

func mixRGB(a, b [3]float64, t float64) [3]float64 {
	t = clamp01F64(t)
	return [3]float64{
		a[0] + (b[0]-a[0])*t,
		a[1] + (b[1]-a[1])*t,
		a[2] + (b[2]-a[2])*t,
	}
}

func addGlowRGB(base, glow [3]float64, alpha float64) [3]float64 {
	a := clamp01F64(alpha)
	return [3]float64{
		clamp01F64(base[0] + glow[0]*a),
		clamp01F64(base[1] + glow[1]*a),
		clamp01F64(base[2] + glow[2]*a),
	}
}

func renderPresetWallpaperImage(id string, w, h int) *image.NRGBA {
	if w <= 0 || h <= 0 {
		return nil
	}
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	fw, fh := float64(w), float64(h)

	switch id {
	case "alpine-dusk":
		// Serene layered alpine silhouettes with luminous dusk sky, celestial halo, and valley mist.
		skyTop := [3]float64{0.10, 0.16, 0.30}
		skyMid := [3]float64{0.34, 0.42, 0.62}
		skyHor := [3]float64{0.89, 0.72, 0.62}
		sunCol := [3]float64{1.00, 0.90, 0.72}
		ridge1 := [3]float64{0.25, 0.33, 0.50}
		ridge2 := [3]float64{0.17, 0.24, 0.40}
		ridge3 := [3]float64{0.10, 0.16, 0.29}
		ridge4 := [3]float64{0.06, 0.10, 0.19}
		mistCol := [3]float64{0.76, 0.84, 0.92}

		for y := 0; y < h; y++ {
			v := float64(y) / fh
			rowOff := y * img.Stride
			for x := 0; x < w; x++ {
				u := float64(x) / fw
				var col [3]float64
				if v < 0.48 {
					col = mixRGB(skyTop, skyMid, v/0.48)
				} else {
					col = mixRGB(skyMid, skyHor, (v-0.48)/0.52)
				}

				// Soft celestial sun/moon halo on upper right horizon
				dx := (u - 0.72) * 1.45
				dy := v - 0.34
				d := math.Hypot(dx, dy)
				halo := math.Exp(-d * d * 10.5)
				core := smoothstepF64(0.085, 0.045, d)
				col = addGlowRGB(col, sunCol, halo*0.42+core*0.55)

				// Four gently overlapping anti-aliased mountain ridgelines
				r1 := 0.52 + 0.075*math.Sin(u*5.4+0.6) + 0.032*math.Sin(u*11.7+1.9) - 0.04*math.Cos(u*2.8)
				r2 := 0.62 + 0.065*math.Sin(u*4.6+2.2) + 0.038*math.Cos(u*9.8+0.4)
				r3 := 0.73 + 0.055*math.Cos(u*5.1+1.1) + 0.028*math.Sin(u*13.2+2.7)
				r4 := 0.84 + 0.045*math.Sin(u*3.9+3.0) + 0.020*math.Cos(u*10.5+0.9)

				px := 1.6 / fh
				if m := smoothstepF64(r1-px, r1+px, v); m > 0 {
					mist := math.Exp(-math.Pow((v-r1)*8.5, 2)) * 0.24
					col = mixRGB(col, mixRGB(ridge1, mistCol, mist), m)
				}
				if m := smoothstepF64(r2-px, r2+px, v); m > 0 {
					mist := math.Exp(-math.Pow((v-r2)*9.0, 2)) * 0.22
					col = mixRGB(col, mixRGB(ridge2, mistCol, mist), m)
				}
				if m := smoothstepF64(r3-px, r3+px, v); m > 0 {
					mist := math.Exp(-math.Pow((v-r3)*10.0, 2)) * 0.18
					col = mixRGB(col, mixRGB(ridge3, mistCol, mist), m)
				}
				if m := smoothstepF64(r4-px, r4+px, v); m > 0 {
					col = mixRGB(col, ridge4, m)
				}

				o := rowOff + x*4
				img.Pix[o] = uint8(clamp01F64(col[0]) * 255)
				img.Pix[o+1] = uint8(clamp01F64(col[1]) * 255)
				img.Pix[o+2] = uint8(clamp01F64(col[2]) * 255)
				img.Pix[o+3] = 255
			}
		}
		return img

	case "prism-waves":
		// Flowing optical silk ribbons with iridescent glass-like contour lines.
		baseA := [3]float64{0.10, 0.14, 0.28}
		baseB := [3]float64{0.16, 0.29, 0.42}
		teal := [3]float64{0.24, 0.82, 0.78}
		violet := [3]float64{0.58, 0.44, 0.96}
		gold := [3]float64{0.94, 0.78, 0.48}
		rose := [3]float64{0.92, 0.48, 0.68}

		for y := 0; y < h; y++ {
			v := float64(y) / fh
			rowOff := y * img.Stride
			for x := 0; x < w; x++ {
				u := float64(x) / fw
				col := mixRGB(baseA, baseB, clamp01F64(u*0.65+v*0.35))

				w1 := 0.30 + 0.13*math.Sin(u*4.2+0.5) + 0.05*math.Cos(u*8.4)
				w2 := 0.50 + 0.15*math.Sin(u*3.4+1.9) + 0.04*math.Sin(u*7.1+0.6)
				w3 := 0.68 + 0.12*math.Cos(u*3.9+0.8) + 0.04*math.Sin(u*9.0+2.1)
				w4 := 0.82 + 0.09*math.Sin(u*4.8+2.6)

				band1 := math.Exp(-math.Pow((v-w1)*7.2, 2))
				band2 := math.Exp(-math.Pow((v-w2)*6.2, 2))
				band3 := math.Exp(-math.Pow((v-w3)*6.8, 2))
				band4 := math.Exp(-math.Pow((v-w4)*8.5, 2))

				crest1 := math.Exp(-math.Pow((v-w1)*42.0, 2)) * 0.38
				crest2 := math.Exp(-math.Pow((v-w2)*38.0, 2)) * 0.34
				crest3 := math.Exp(-math.Pow((v-w3)*40.0, 2)) * 0.30

				col = addGlowRGB(col, teal, band1*0.58+crest1)
				col = addGlowRGB(col, violet, band2*0.56+crest2)
				col = addGlowRGB(col, rose, band3*0.46+crest3)
				col = addGlowRGB(col, gold, band4*0.42)

				o := rowOff + x*4
				img.Pix[o] = uint8(clamp01F64(col[0]) * 255)
				img.Pix[o+1] = uint8(clamp01F64(col[1]) * 255)
				img.Pix[o+2] = uint8(clamp01F64(col[2]) * 255)
				img.Pix[o+3] = 255
			}
		}
		return img

	case "celestial-bloom":
		// Dreamy bokeh orbs and orbital geometric rings that shine softly through frosted glass.
		bgTop := [3]float64{0.08, 0.10, 0.22}
		bgBot := [3]float64{0.18, 0.14, 0.32}
		type orb struct {
			cx, cy, r, a float64
			col          [3]float64
		}
		orbs := []orb{
			{0.20, 0.24, 0.26, 0.62, [3]float64{0.26, 0.80, 0.76}},
			{0.78, 0.22, 0.24, 0.56, [3]float64{0.94, 0.74, 0.46}},
			{0.52, 0.56, 0.32, 0.52, [3]float64{0.54, 0.40, 0.96}},
			{0.82, 0.76, 0.28, 0.50, [3]float64{0.92, 0.45, 0.68}},
			{0.18, 0.78, 0.22, 0.45, [3]float64{0.34, 0.64, 0.98}},
			{0.38, 0.36, 0.11, 0.42, [3]float64{0.98, 0.92, 0.78}},
			{0.66, 0.44, 0.09, 0.38, [3]float64{0.68, 0.96, 0.92}},
		}
		aspect := fw / fh
		for y := 0; y < h; y++ {
			v := float64(y) / fh
			rowOff := y * img.Stride
			for x := 0; x < w; x++ {
				u := float64(x) / fw
				col := mixRGB(bgTop, bgBot, clamp01F64(0.3*u+0.7*v))
				for _, ob := range orbs {
					dx := (u - ob.cx) * aspect
					dy := v - ob.cy
					dist := math.Hypot(dx, dy) / ob.r
					if dist < 2.2 {
						glow := math.Exp(-dist * dist * 1.8)
						disc := smoothstepF64(1.06, 0.82, dist) * 0.26
						col = addGlowRGB(col, ob.col, (glow*0.75+disc)*ob.a)
					}
				}
				// Crisp luminous orbital arcs centered near (0.52, 0.52)
				od := math.Hypot((u-0.52)*aspect, v-0.52)
				ring1 := math.Exp(-math.Pow((od-0.34)*160, 2)) * 0.28
				ring2 := math.Exp(-math.Pow((od-0.58)*150, 2)) * 0.20
				ring3 := math.Exp(-math.Pow((od-0.84)*140, 2)) * 0.14
				col = addGlowRGB(col, [3]float64{0.92, 0.94, 1.0}, ring1+ring2+ring3)

				o := rowOff + x*4
				img.Pix[o] = uint8(clamp01F64(col[0]) * 255)
				img.Pix[o+1] = uint8(clamp01F64(col[1]) * 255)
				img.Pix[o+2] = uint8(clamp01F64(col[2]) * 255)
				img.Pix[o+3] = 255
			}
		}
		return img
	default:
		return nil
	}
}

// ─── Custom Wallpaper Storage, Caching & Async Decode ───

type cachedWallpaper struct {
	full    ui.ImageSource
	thumb   ui.ImageSource
	size    int64
	modTime int64
	failed  bool
}

var (
	wallpaperCacheMu sync.RWMutex
	wallpaperCache   = map[string]cachedWallpaper{}
	wallpaperLoading = map[string]bool{}
)

func (s *desktop) wallpapersDir() string {
	dir := strings.TrimSpace(s.settingsDataDir)
	if dir == "" {
		dir = strings.TrimSpace(s.client.DataDir)
	}
	if dir == "" {
		dir = os.TempDir()
	}
	return filepath.Join(dir, "wallpapers")
}

func isPathUnderDir(path, dir string) bool {
	if strings.TrimSpace(path) == "" || strings.TrimSpace(dir) == "" {
		return false
	}
	absPath, err1 := filepath.Abs(path)
	absDir, err2 := filepath.Abs(dir)
	if err1 != nil || err2 != nil {
		return false
	}
	rel, err := filepath.Rel(absDir, absPath)
	if err != nil {
		return false
	}
	return rel != "." && rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator))
}

func downscaleWallpaperImage(src image.Image, maxDim int) image.Image {
	if src == nil || maxDim <= 0 {
		return src
	}
	b := src.Bounds()
	sw, sh := b.Dx(), b.Dy()
	if sw <= 0 || sh <= 0 || (sw <= maxDim && sh <= maxDim) {
		return src
	}
	var dw, dh int
	if sw >= sh {
		dw = maxDim
		dh = max(1, int(math.Round(float64(sh)*float64(maxDim)/float64(sw))))
	} else {
		dh = maxDim
		dw = max(1, int(math.Round(float64(sw)*float64(maxDim)/float64(sh))))
	}
	dst := image.NewNRGBA(image.Rect(0, 0, dw, dh))
	xdraw.BiLinear.Scale(dst, dst.Bounds(), src, b, xdraw.Over, nil)
	return dst
}

func decodeWallpaperSources(raw []byte, ext string) (full ui.ImageSource, thumb ui.ImageSource, err error) {
	if len(raw) == 0 {
		return nil, nil, fmt.Errorf("empty wallpaper image")
	}
	if strings.EqualFold(strings.TrimSpace(ext), ".svg") {
		svg, serr := ui.ParseSVG(raw)
		if serr != nil {
			return nil, nil, serr
		}
		return svg, svg, nil
	}
	if img, _, derr := image.Decode(bytes.NewReader(raw)); derr == nil && img != nil {
		fullImg := downscaleWallpaperImage(img, maxWallpaperDimension)
		thumbImg := downscaleWallpaperImage(fullImg, maxWallpaperThumbDim)
		return ui.NewBitmap(fullImg), ui.NewBitmap(thumbImg), nil
	}
	if bmp, berr := ui.DecodeBitmap(raw); berr == nil && bmp != nil {
		return bmp, bmp, nil
	} else if berr != nil {
		return nil, nil, berr
	}
	return nil, nil, fmt.Errorf("unsupported wallpaper image format")
}

func loadWallpaperFileSources(filePath string) (ui.ImageSource, ui.ImageSource, error) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return nil, nil, fmt.Errorf("empty wallpaper path")
	}
	st, err := os.Stat(p)
	if err != nil {
		return nil, nil, err
	}
	if st.IsDir() {
		return nil, nil, fmt.Errorf("wallpaper path is a directory")
	}
	if st.Size() <= 0 {
		return nil, nil, fmt.Errorf("wallpaper file is empty")
	}
	if st.Size() > maxWallpaperBytes {
		return nil, nil, fmt.Errorf("wallpaper exceeds 32 MiB limit")
	}

	mtime := st.ModTime().UnixNano()
	wallpaperCacheMu.RLock()
	if entry, ok := wallpaperCache[p]; ok && entry.size == st.Size() && entry.modTime == mtime && !entry.failed && entry.full != nil {
		wallpaperCacheMu.RUnlock()
		return entry.full, entry.thumb, nil
	}
	wallpaperCacheMu.RUnlock()

	raw, err := os.ReadFile(p)
	if err != nil {
		return nil, nil, err
	}
	full, thumb, err := decodeWallpaperSources(raw, filepath.Ext(p))
	if err != nil {
		wallpaperCacheMu.Lock()
		wallpaperCache[p] = cachedWallpaper{size: st.Size(), modTime: mtime, failed: true}
		wallpaperCacheMu.Unlock()
		return nil, nil, err
	}

	wallpaperCacheMu.Lock()
	if len(wallpaperCache) > 48 {
		clear(wallpaperCache)
	}
	wallpaperCache[p] = cachedWallpaper{full: full, thumb: thumb, size: st.Size(), modTime: mtime}
	wallpaperCacheMu.Unlock()
	return full, thumb, nil
}

func evictWallpaperCache(filePath string) {
	wallpaperCacheMu.Lock()
	delete(wallpaperCache, strings.TrimSpace(filePath))
	delete(wallpaperLoading, strings.TrimSpace(filePath))
	wallpaperCacheMu.Unlock()
}

// resolveWallpaperSource returns the cached full or thumbnail ImageSource for ref
// ("" = none, "preset:<id>", or file path), kicking off an async background decode
// in live GUI sessions when not yet cached (or synchronous decode in headless tests).
func (s *desktop) resolveWallpaperSource(ref string, thumb bool) ui.ImageSource {
	clean := strings.TrimSpace(ref)
	if clean == "" {
		return nil
	}
	if presetID, ok := parseWallpaperPresetRef(clean); ok {
		if bmp := cachedPresetWallpaperBitmap(presetID, thumb); bmp != nil {
			return bmp
		}
		if s.win == nil || s.ctx == nil {
			return presetWallpaperBitmap(presetID, thumb)
		}
		key := clean
		if thumb {
			key += "/thumb"
		}
		s.loadWallpaperAsync(key, func() {
			presetWallpaperBitmap(presetID, thumb)
		})
		if !thumb {
			if preview := cachedPresetWallpaperBitmap(presetID, true); preview != nil {
				return preview
			}
		}
		return nil
	}

	wallpaperCacheMu.RLock()
	entry, cached := wallpaperCache[clean]
	wallpaperCacheMu.RUnlock()

	if cached {
		if entry.failed {
			return nil
		}
		if thumb && entry.thumb != nil {
			return entry.thumb
		}
		if entry.full != nil {
			return entry.full
		}
	}

	// Headless unit tests: decode synchronously so assertions see the wallpaper immediately.
	if s.win == nil || s.ctx == nil {
		full, th, err := loadWallpaperFileSources(clean)
		if err != nil {
			return nil
		}
		if thumb && th != nil {
			return th
		}
		return full
	}

	s.loadWallpaperAsync(clean, func() {
		if _, _, err := loadWallpaperFileSources(clean); err != nil {
			wallpaperCacheMu.Lock()
			if _, exists := wallpaperCache[clean]; !exists {
				wallpaperCache[clean] = cachedWallpaper{failed: true}
			}
			wallpaperCacheMu.Unlock()
		}
	})
	return nil
}

func (s *desktop) loadWallpaperAsync(key string, load func()) {
	wallpaperCacheMu.Lock()
	if wallpaperLoading[key] {
		wallpaperCacheMu.Unlock()
		return
	}
	wallpaperLoading[key] = true
	wallpaperCacheMu.Unlock()
	go func() {
		load()
		wallpaperCacheMu.Lock()
		delete(wallpaperLoading, key)
		wallpaperCacheMu.Unlock()
		s.post(func() {
			s.bumpWallpaperLoaded()
		})
	}()
}

func (s *desktop) resolveActiveWallpaper() (ui.ImageSource, ui.Fit) {
	ref := strings.TrimSpace(s.prefs.Wallpaper)
	if ref == "" {
		return nil, ui.Cover
	}
	src := s.resolveWallpaperSource(ref, false)
	if src == nil {
		return nil, ui.Cover
	}
	return src, uiFitForWallpaper(s.prefs.wallpaperFit())
}

func (s *desktop) wallpaperDisplayName(ref string) string {
	clean := strings.TrimSpace(ref)
	if clean == "" {
		return s.tr("Default theme")
	}
	if presetID, ok := parseWallpaperPresetRef(clean); ok {
		for _, pr := range wallpaperPresets {
			if pr.ID == presetID {
				return s.tr(pr.NameKey)
			}
		}
	}
	base := filepath.Base(clean)
	if base == "" || base == "." {
		return s.tr("Custom wallpaper")
	}
	return base
}

func sanitizeWallpaperStem(name string) string {
	base := strings.TrimSuffix(filepath.Base(strings.TrimSpace(name)), filepath.Ext(strings.TrimSpace(name)))
	var b strings.Builder
	for _, r := range base {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_':
			b.WriteRune(r)
		case r == ' ':
			b.WriteByte('-')
		}
		if b.Len() >= 28 {
			break
		}
	}
	out := strings.Trim(b.String(), "-_")
	if out == "" {
		return "wallpaper"
	}
	return out
}

func (s *desktop) importCustomWallpaperBytes(raw []byte, origName string) (string, error) {
	return importWallpaperBytes(s.wallpapersDir(), raw, origName)
}

func importWallpaperBytes(dir string, raw []byte, origName string) (string, error) {
	if len(raw) == 0 {
		return "", fmt.Errorf("empty wallpaper image")
	}
	if len(raw) > maxWallpaperBytes {
		return "", errors.New("Wallpaper exceeds 32 MiB limit")
	}

	origExt := strings.ToLower(filepath.Ext(strings.TrimSpace(origName)))
	detected := http.DetectContentType(raw)
	outBytes := raw
	ext := ""

	isSVG := origExt == ".svg" || strings.Contains(detected, "svg") ||
		(strings.HasPrefix(detected, "text/") && bytes.Contains(bytes.ToLower(raw[:min(len(raw), 512)]), []byte("<svg")))

	switch {
	case isSVG:
		if _, err := ui.ParseSVG(raw); err != nil {
			return "", fmt.Errorf("invalid SVG wallpaper: %w", err)
		}
		ext = ".svg"
	case detected == "image/png" || detected == "image/jpeg" || detected == "image/gif" || detected == "image/webp":
		ext = extForImageMIME(detected)
	default:
		img, _, err := image.Decode(bytes.NewReader(raw))
		if err != nil {
			return "", fmt.Errorf("unsupported wallpaper image format (%s)", detected)
		}
		var buf bytes.Buffer
		if err := png.Encode(&buf, img); err != nil {
			return "", err
		}
		outBytes = buf.Bytes()
		ext = ".png"
	}

	full, thumb, err := decodeWallpaperSources(outBytes, ext)
	if err != nil {
		return "", err
	}

	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	sum := sha256.Sum256(outBytes)
	shortHash := hex.EncodeToString(sum[:8])
	stem := sanitizeWallpaperStem(origName)
	dest := filepath.Join(dir, fmt.Sprintf("%s-%s%s", stem, shortHash, ext))
	stage, err := os.CreateTemp(dir, ".wallpaper-")
	if err != nil {
		return "", err
	}
	defer os.Remove(stage.Name())
	_, err = stage.Write(outBytes)
	if err := errors.Join(err, stage.Close()); err != nil {
		return "", err
	}
	if err := os.Rename(stage.Name(), dest); err != nil {
		return "", err
	}
	if st, serr := os.Stat(dest); serr == nil {
		wallpaperCacheMu.Lock()
		wallpaperCache[dest] = cachedWallpaper{
			full:    full,
			thumb:   thumb,
			size:    st.Size(),
			modTime: st.ModTime().UnixNano(),
		}
		wallpaperCacheMu.Unlock()
	}
	return dest, nil
}

func (s *desktop) importCustomWallpaperFile(srcPath string) (string, error) {
	return importWallpaperFile(s.wallpapersDir(), srcPath)
}

func importWallpaperFile(dir, srcPath string) (string, error) {
	p := strings.TrimSpace(srcPath)
	if p == "" {
		return "", fmt.Errorf("empty wallpaper path")
	}
	st, err := os.Stat(p)
	if err != nil {
		return "", err
	}
	if !st.Mode().IsRegular() {
		return "", fmt.Errorf("only regular image files can be used as wallpaper")
	}
	if st.Size() > maxWallpaperBytes {
		return "", errors.New("Wallpaper exceeds 32 MiB limit")
	}
	f, err := os.Open(p)
	if err != nil {
		return "", err
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxWallpaperBytes+1))
	if err != nil {
		return "", err
	}
	if len(raw) > maxWallpaperBytes {
		return "", errors.New("Wallpaper exceeds 32 MiB limit")
	}
	return importWallpaperBytes(dir, raw, filepath.Base(p))
}

func (s *desktop) applyCustomWallpaperPath(dest string) {
	clean := strings.TrimSpace(dest)
	if clean == "" {
		return
	}
	next := make([]string, 0, min(len(s.prefs.CustomWallpapers)+1, maxCustomWallpapers))
	next = append(next, clean)
	for _, existing := range s.prefs.CustomWallpapers {
		if existing == "" || existing == clean {
			continue
		}
		if len(next) >= maxCustomWallpapers {
			break
		}
		next = append(next, existing)
	}
	s.prefs.CustomWallpapers = next
	s.setWallpaperPref(clean)
	s.bumpPrefs()
	s.pushPrefSavedToast(s.tr("Wallpaper"), s.wallpaperDisplayName(clean))
}

func (s *desktop) removeCustomWallpaper(path string) {
	clean := strings.TrimSpace(path)
	if clean == "" {
		return
	}
	dir := s.wallpapersDir()
	s.runWallpaperFileWork(func() func() {
		if isPathUnderDir(clean, dir) {
			_ = os.Remove(clean)
		}
		evictWallpaperCache(clean)
		return func() {
			s.prefs.CustomWallpapers = slices.DeleteFunc(slices.Clone(s.prefs.CustomWallpapers), func(p string) bool {
				return p == clean
			})
			if s.prefs.Wallpaper == clean {
				s.setWallpaperPref("")
			} else {
				s.persistLayout()
			}
			s.bumpPrefs()
			s.pushPrefSavedToast(s.tr("Wallpaper"), s.tr("Removed"))
		}
	})
}

func (s *desktop) runWallpaperFileWork(work func() func()) {
	if s.win == nil || s.ctx == nil {
		finish := work()
		finish()
		return
	}
	if s.wallpaperJobs == nil {
		s.wallpaperJobs = make(chan func(context.Context), 8)
		go writeQueue(s.ctx, s.wallpaperJobs)
	}
	select {
	case s.wallpaperJobs <- func(context.Context) { s.post(work()) }:
	default:
		s.failPendingAction(nil)
	}
}

func (s *desktop) queueWallpaperImport(load func(string) (string, error)) {
	dir := s.wallpapersDir()
	s.runWallpaperFileWork(func() func() {
		dest, err := load(dir)
		return func() {
			if err != nil {
				s.pushErrorToast(s.tr(err.Error()))
				return
			}
			s.applyCustomWallpaperPath(dest)
		}
	})
}

func (s *desktop) openWallpaperPicker() {
	if s.win == nil {
		return
	}
	opts := mygo.OpenDialogOptions{
		Parent: s.win,
		Title:  s.tr("Choose custom wallpaper"),
		Filters: []mygo.FileFilter{
			{
				Name:       s.tr("Images"),
				Extensions: []string{"png", "jpg", "jpeg", "webp", "gif", "bmp", "svg"},
				MIMETypes:  []string{"image/*"},
			},
		},
	}
	go func() {
		paths, err := mygo.Dialog.Open(opts)
		if err != nil {
			s.post(func() { s.pushErrorToast(err.Error()) })
			return
		}
		if len(paths) == 0 {
			return
		}
		path := paths[0]
		s.post(func() {
			s.queueWallpaperImport(func(dir string) (string, error) { return importWallpaperFile(dir, path) })
		})
	}()
}

func (s *desktop) pasteWallpaperFromClipboard() {
	c := ui.Current()
	clip := c.Clipboard()
	formats := clip.Formats()
	if slices.Contains(formats, transfer.FileList) {
		if paths := extractAllFiles(clip.Data(transfer.FileList)); len(paths) > 0 {
			for _, p := range paths {
				if isPreviewableImagePath(p) {
					path := p
					s.queueWallpaperImport(func(dir string) (string, error) { return importWallpaperFile(dir, path) })
					return
				}
			}
		}
	}
	if imgFmt, ok := firstClipboardImageFormat(formats); ok {
		data := clip.Data(imgFmt)
		if raw, err := data.Read(imgFmt); err == nil && len(raw) > 0 {
			mime := string(imgFmt)
			s.queueWallpaperImport(func(dir string) (string, error) {
				return importWallpaperBytes(dir, raw, "clipboard"+extForImageMIME(mime))
			})
			return
		}
	}
	s.pushWarningToast(s.tr("No image found in clipboard"))
}

func (s *desktop) handleWallpaperDrop(target ui.Element) func() bool {
	dataOver := ui.NewSignal(false)
	fileOver := ui.NewSignal(false)
	importPaths := func(paths []string) bool {
		for _, p := range paths {
			if !isPreviewableImagePath(p) {
				continue
			}
			path := p
			s.queueWallpaperImport(func(dir string) (string, error) { return importWallpaperFile(dir, path) })
			return true
		}
		return false
	}
	target.
		OnFileDragOver(func(over bool) { fileOver.Set(over) }).
		OnFileDrop(func(files []string) {
			fileOver.Set(false)
			importPaths(files)
		}).
		OnDataDragOver(func(_ transfer.Offer, over bool) { dataOver.Set(over) }).
		OnDataDrop(composerAttachmentDropOptions, func(drop transfer.Drop) {
			dataOver.Set(false)
			if importPaths(extractAllFiles(drop.Data)) {
				return
			}
			if imgFmt, ok := firstClipboardImageFormat(drop.Data.Formats()); ok {
				if raw, err := drop.Data.Read(imgFmt); err == nil && len(raw) > 0 {
					mime := string(imgFmt)
					s.queueWallpaperImport(func(dir string) (string, error) {
						return importWallpaperBytes(dir, raw, "dropped"+extForImageMIME(mime))
					})
				}
			}
		})
	return func() bool { return dataOver.Get() || fileOver.Get() }
}

// ─── Orthogonal Panel Transparency & Wallpaper Blur Engine ───
//
// Two strictly independent optical axes:
//  1. GlassLevel (0..1, global "毛玻璃透明度"): controls how translucent every UI surface and
//     theme gradient wash is (0% = opaque solid hiding wallpaper, 60% = balanced frosted glass,
//     100% = crystal-clear open glass). Theme linear & radial gradients are ALWAYS preserved.
//  2. WallpaperBlur (0..1, "壁纸背景模糊"): controls ONLY the soft-focus Gaussian blur of the
//     wallpaper backdrop itself (0% = razor-sharp original image, 25% = gentle depth of field,
//     100% = deep velvety bokeh).

// wallpaperBackdropBlur returns the L0 GPU Gaussian blur radius (in DIPs) applied directly
// to the wallpaper image before theme gradients are composited on top.
// Depends strictly on blurLevel (0 -> 0 DIPs sharp, 1 -> 26 DIPs deep bokeh); skipped when
// glassLevel is 0% solid (wallpaper hidden).
func wallpaperBackdropBlur(blurLevel, glassLevel float32) float32 {
	if glassIsSolid(glassLevel) {
		return 0
	}
	b := clampF32(blurLevel, 0, 1)
	if b <= 0.005 {
		return 0
	}
	r := float32(26.0 * math.Pow(float64(b), 1.15))
	if r < 0.35 {
		return 0
	}
	return r
}

// wallpaperThemeWashAlpha returns the translucent opacity of the theme's signature L0
// diagonal linear gradient painted OVER the wallpaper. Controlled solely by global GlassLevel
// and NEVER reaches 0 so every theme's gradient identity is strictly preserved even at 100%.
func wallpaperThemeWashAlpha(dark bool, glassLevel float32) float32 {
	g := clampF32(glassLevel, 0, 1)
	if glassIsSolid(g) {
		return 1.0
	}
	minWash := float32(0.18)
	midWash := float32(0.40)
	if dark {
		minWash = 0.24
		midWash = 0.46
	}
	if g <= defaultGlassLevel {
		t := float32(math.Pow(float64(g/defaultGlassLevel), 0.85))
		return clampF32(1.0+(midWash-1.0)*t, midWash, 1.0)
	}
	t := (g - defaultGlassLevel) / (1.0 - defaultGlassLevel)
	return clampF32(midWash+(minWash-midWash)*t, minWash, 1.0)
}

// wallpaperIslandTintAlpha returns the translucent base tint opacity for the L1 main stage
// island (FireFly porcelain / Nebula canvas) when a wallpaper is active.
// Driven solely by global GlassLevel: 0% -> 1.0 opaque, 60% -> calibrated readable glass,
// 100% -> crystal clear stage.
func wallpaperIslandTintAlpha(p palette, glassLevel float32) float32 {
	g := clampF32(glassLevel, 0, 1)
	if glassIsSolid(g) {
		return 1.0
	}
	midA := float32(0.58)
	minA := float32(0.18)
	if p.Dark {
		midA = 0.60
		minA = 0.22
	}
	if p.Nebula && !p.Spring {
		midA = 0.52
		minA = 0.16
		if p.Dark {
			midA = 0.54
			minA = 0.20
		}
	}
	if g <= defaultGlassLevel {
		t := float32(math.Pow(float64(g/defaultGlassLevel), 0.88))
		return clampF32(1.0+(midA-1.0)*t, midA, 1.0)
	}
	t := (g - defaultGlassLevel) / (1.0 - defaultGlassLevel)
	return clampF32(midA+(minA-midA)*t, minA, 1.0)
}

// wallpaperIslandBlur returns the subtle extra frosted diffusion on the L1 main stage island
// driven solely by WallpaperBlur (0% -> 0 DIPs sharp, 100% -> 10 DIPs frosted pane).
func wallpaperIslandBlur(blurLevel, glassLevel float32) float32 {
	if glassIsSolid(glassLevel) {
		return 0
	}
	b := clampF32(blurLevel, 0, 1)
	if b <= 0.005 {
		return 0
	}
	r := 10.0 * b
	if r < 0.4 {
		return 0
	}
	return r
}

// wallpaperChromeBlur returns the frosted backdrop blur radius for L1 shell chrome
// (left sidebar card & top command bar) driven solely by WallpaperBlur.
func wallpaperChromeBlur(blurLevel, glassLevel float32) float32 {
	if glassIsSolid(glassLevel) {
		return 0
	}
	b := clampF32(blurLevel, 0, 1)
	if b <= 0.005 {
		return 0
	}
	r := 12.0 * b
	if r < 0.4 {
		return 0
	}
	return r
}

// wallpaperCachedBackdropBlur folds the L0 backdrop blur and L1 island diffusion into a
// single mathematically equivalent Gaussian standard deviation (sqrt(σ0² + σ1²)) computed
// ONCE inside workbench-backdrop.Cache(), instead of re-blurring the static wallpaper behind
// atelier-main-island on every 160–500 Hz scroll frame.
func wallpaperCachedBackdropBlur(blurLevel, glassLevel float32) float32 {
	base := wallpaperBackdropBlur(blurLevel, glassLevel)
	island := wallpaperIslandBlur(blurLevel, glassLevel)
	if base <= 0 && island <= 0 {
		return 0
	}
	return float32(math.Hypot(float64(base), float64(island)))
}

// drawWallpaperLayer paints the active wallpaper image clipped to (r, radius) and applies
// the L0 GPU Gaussian blur controlled solely by WallpaperBlur.
// Returns true if a wallpaper was rendered (caller should then paint translucent theme
// linear + radial gradients on top so every theme's gradients are preserved).
func drawWallpaperLayer(pt *ui.Painter, r ui.Rect, p palette, radius float32) bool {
	if p.Wallpaper == nil || r.W <= 0 || r.H <= 0 || pt.Preferences().ReduceTransparency || glassIsSolid(p.GlassLevel) {
		return false
	}
	fit := p.WallpaperFit
	if radius > 0 {
		pt.Clip(r, radius, func() {
			pt.Image(p.Wallpaper, r, fit)
		})
	} else {
		pt.Image(p.Wallpaper, r, fit)
	}
	blurScale := p.wallpaperBlurScale
	if blurScale <= 0 {
		blurScale = 1
	}
	if blurR := wallpaperCachedBackdropBlur(p.WallpaperBlur, p.GlassLevel) * blurScale; blurR > 0 {
		radii := [4]float32{radius, radius, radius, radius}
		glass.Blur{Radius: blurR}.PaintMaterial(pt, r, radii)
	}
	return true
}

// ─── Foreground Text Ink Depth Engine ───
//
// Third orthogonal optical axis ("文字清晰度", 0..100%, default 50%):
// deepens/intensifies foreground typography, muted reasoning narration, tool metadata,
// and semantic icon/accent ink contrast directly over clear wallpapers — with ZERO
// background glass cards/plates and ZERO synthetic outlines or halo glows:
//   - 0%         : completely untouched original theme text colors.
//   - 1% .. 100% : smoothly deepens ink toward pure jet black (#000000) in Light mode
//                  or lifts ink toward crisp pure white (#FFFFFF) in Dark mode, with
//                  especially strong deepening on muted/subtle metadata and thinking prose.

func wallpaperTextClarityActive(p palette) bool {
	return p.hasWallpaper() && !glassIsSolid(p.GlassLevel) && p.WallpaperTextClarity > 0.005
}

func (s *desktop) activeWallpaperTextClarity() float32 {
	if !s.prefs.hasWallpaper() || glassIsSolid(float32(s.prefs.glassTransparency())/100.0) {
		return 0
	}
	if c := s.currentViewCtx(); c != nil && c.Preferences().ReduceTransparency {
		return 0
	}
	return clampF32(float32(s.prefs.wallpaperTextClarity())/100.0, 0, 1)
}

func wallpaperTextContrastFactor(clarity float32) float32 {
	c := clampF32(clarity, 0, 1)
	if c <= 0.005 {
		return 0
	}
	// Responsive perceptual curve: 25% -> 0.37, 50% -> 0.61, 100% -> 1.00.
	return float32(math.Pow(float64(c), 0.72))
}

func wallpaperTextInkTargets(spring, dark bool) (primary, muted, subtle style.Color) {
	if dark {
		if spring {
			return style.Hex("#F0EFE8"), style.Hex("#CDD5E4"), style.Hex("#BAC5DB")
		}
		return style.Hex("#F1EDF9"), style.Hex("#D9D0EE"), style.Hex("#C8BFDF")
	}
	if spring {
		return style.Hex("#20252E"), style.Hex("#364052"), style.Hex("#444F62")
	}
	return style.Hex("#211C35"), style.Hex("#3C3453"), style.Hex("#483F61")
}

// applyWallpaperTextContrast deepens/brightens foreground typography, icon, and semantic
// ink tokens on p whenever a wallpaper is visible and WallpaperTextClarity > 0.
// Strict no-op when no wallpaper is set, when glass is 0% solid, or when clarity is 0%.
func applyWallpaperTextContrast(p palette) palette {
	if !wallpaperTextClarityActive(p) {
		return p
	}
	k := wallpaperTextContrastFactor(p.WallpaperTextClarity)
	primary, muted, subtle := wallpaperTextInkTargets(p.Spring, p.Dark)

	p.Text = p.Text.Mix(primary, k)
	p.TextMuted = p.TextMuted.Mix(muted, k*0.96)
	p.TextSubtle = p.TextSubtle.Mix(subtle, k*0.94)
	// Keep controls visually secondary even at maximum reading clarity.
	p.IconMuted = p.IconMuted.Mix(subtle, k*0.58)
	p.MultiplierText = p.MultiplierText.Mix(subtle, k*0.88)

	// Modestly deepen (Light) or brighten (Dark) semantic foreground text & icon accents
	// while keeping their distinct hue identity intact (never mutating button fill tokens).
	accentK := k * 0.34
	p.Accent = p.Accent.Mix(primary, accentK)
	p.RunAccent = p.RunAccent.Mix(primary, accentK)
	p.OkText = p.OkText.Mix(primary, accentK)
	p.FailAccent = p.FailAccent.Mix(primary, accentK)
	p.WaitAccent = p.WaitAccent.Mix(primary, accentK)
	p.DiffAdd = p.DiffAdd.Mix(primary, accentK)
	p.DiffDel = p.DiffDel.Mix(primary, accentK)
	p.Info = p.Info.Mix(primary, accentK)
	p.Success = p.Success.Mix(primary, accentK)
	p.Warning = p.Warning.Mix(primary, accentK)
	p.Danger = p.Danger.Mix(primary, accentK)
	return p
}
