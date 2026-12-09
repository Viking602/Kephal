package terminal

import (
	"bytes"
	"compress/zlib"
	"encoding/base64"
	"image"
	"image/color"
	"image/draw"
	_ "image/gif"
	_ "image/jpeg"
	"image/png"
	"io"
	"slices"
	"strconv"
	"strings"

	_ "golang.org/x/image/webp"
)

const (
	graphicsBudget = 16 << 20
	maxImageSide   = 4096
	maxImagePixels = 4 << 20
	maxImages      = 128
	maxPlacements  = 1024
)

type storedImage struct {
	Image
	rev, external int64
	cost          int
}

type placedImage struct {
	Placement
	key int
}

type imageTransfer struct {
	fields map[string]string
	data   []byte
}

type graphics struct {
	changed, next int64
	bytes         int
	assets        map[int64]storedImage
	kitty         map[int64]int64
	places        []placedImage
	pending       *imageTransfer
	part          *imageTransfer
}

func (g *graphics) clear(rev int64) {
	*g = graphics{changed: rev, next: g.next}
}

func (g *graphics) removeRow(id, rev int64) {
	if len(g.places) == 0 {
		return
	}
	before := len(g.places)
	g.places = slices.DeleteFunc(g.places, func(p placedImage) bool { return p.RowID == id })
	if before != len(g.places) {
		g.changed = rev
	}
}

func (g *graphics) remove(id, rev int64) {
	a, ok := g.assets[id]
	if !ok {
		return
	}
	g.bytes -= a.cost
	delete(g.assets, id)
	if g.kitty[a.external] == id {
		delete(g.kitty, a.external)
	}
	g.places = slices.DeleteFunc(g.places, func(p placedImage) bool { return p.ImageID == id })
	g.changed = rev
}

func (g *graphics) store(data, pix []byte, width, height int, ext, rev int64) (Image, bool) {
	cost := len(data) + 4*width*height
	if cost > graphicsBudget {
		return Image{}, false
	}
	if g.assets == nil {
		g.assets, g.kitty = make(map[int64]storedImage), make(map[int64]int64)
	}
	if old := g.kitty[ext]; ext != 0 && old != 0 {
		g.remove(old, rev)
	}
	for len(g.assets) >= maxImages || g.bytes+cost > graphicsBudget {
		var oldest int64
		for id := range g.assets {
			if oldest == 0 || id < oldest {
				oldest = id
			}
		}
		g.remove(oldest, rev)
	}
	g.next++
	a := Image{ID: g.next, Width: width, Height: height, Data: data, Pix: pix}
	g.assets[a.ID] = storedImage{Image: a, rev: rev, external: ext, cost: cost}
	if ext != 0 {
		g.kitty[ext] = a.ID
	}
	g.bytes, g.changed = g.bytes+cost, rev
	return a, true
}

func validImageSize(w, h int) bool {
	return w > 0 && h > 0 && w <= maxImageSide && h <= maxImageSide && w*h <= maxImagePixels
}

func pngData(src image.Image) ([]byte, error) {
	var out bytes.Buffer
	enc := png.Encoder{CompressionLevel: png.BestSpeed}
	err := enc.Encode(&out, src)
	return out.Bytes(), err
}

func imageToNRGBA(src image.Image) []byte {
	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	if nrgba, ok := src.(*image.NRGBA); ok && b.Min == (image.Point{}) && nrgba.Stride == 4*w {
		return nrgba.Pix[:4*w*h]
	}
	dst := image.NewNRGBA(image.Rect(0, 0, w, h))
	draw.Draw(dst, dst.Bounds(), src, b.Min, draw.Src)
	return dst.Pix
}

func decodeGraphic(data []byte) (pngBytes, pix []byte, w, h int, ok bool) {
	cfg, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || !validImageSize(cfg.Width, cfg.Height) {
		return nil, nil, 0, 0, false
	}
	src, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil, nil, 0, 0, false
	}
	pix = imageToNRGBA(src)
	if format == "png" {
		pngBytes = data
	}
	return pngBytes, pix, cfg.Width, cfg.Height, true
}

func fieldMap(raw string, separator string) map[string]string {
	fields := make(map[string]string)
	for part := range strings.SplitSeq(raw, separator) {
		if k, v, ok := strings.Cut(part, "="); ok {
			fields[k] = v
		}
	}
	return fields
}

func imageID(s string) int64 {
	i, _ := strconv.ParseUint(s, 10, 32)
	return int64(i)
}

func kittyReply(fields map[string]string, err string) string {
	quiet := number(fields["q"])
	if quiet >= 2 || (quiet == 1 && err == "") || fields["i"] == "" && fields["I"] == "" {
		return ""
	}
	if err == "" {
		err = "OK"
	}
	id := "i=" + strconv.FormatInt(imageID(fields["i"]), 10)
	if fields["i"] == "" {
		id = "I=" + strconv.FormatInt(imageID(fields["I"]), 10)
	}
	if n := number(fields["p"]); n > 0 {
		id += ",p=" + strconv.Itoa(n)
	}
	return "\x1b_G" + id + ";" + err + "\x1b\\"
}

func (s *screen) kittyImage(payload string) string {
	raw, data, _ := strings.Cut(payload, ";")
	fields := fieldMap(raw, ",")
	g := &s.graphics
	if fields["a"] == "d" {
		id := g.kitty[imageID(fields["i"])]
		key := number(fields["p"])
		switch fields["d"] {
		case "I":
			g.remove(id, s.rev)
		case "A":
			g.clear(s.rev)
		case "i":
			g.places = slices.DeleteFunc(g.places, func(p placedImage) bool {
				return p.ImageID == id && (key == 0 || p.key == key)
			})
		default:
			s.eraseVisibleImages()
		}
		g.changed = s.rev
		return ""
	}
	if fields["U"] == "1" || fields["a"] == "f" || fields["a"] == "a" || fields["a"] == "c" {
		return kittyReply(fields, "ENOTSUP: unsupported image operation")
	}
	if fields["a"] == "p" {
		img, ok := g.assets[g.kitty[imageID(fields["i"])]]
		if !ok {
			return kittyReply(fields, "ENOENT: image not found")
		}
		s.placeKitty(img.Image, fields)
		return kittyReply(fields, "")
	}
	transfer := g.pending
	if transfer == nil || fields["a"] != "" || fields["f"] != "" || fields["i"] != "" || fields["I"] != "" {
		transfer = &imageTransfer{fields: fields}
	}
	if fields["q"] != "" {
		transfer.fields["q"] = fields["q"]
	}
	if len(transfer.data)+len(data) > maxControlPayload {
		g.pending = nil
		return kittyReply(transfer.fields, "EFBIG: image too large")
	}
	transfer.data = append(transfer.data, data...)
	if fields["m"] == "1" {
		g.pending = transfer
		return ""
	}
	g.pending = nil
	fields = transfer.fields
	if medium := fields["t"]; medium != "" && medium != "d" {
		return kittyReply(fields, "ENOTSUP: use direct transfer")
	}
	if a := fields["a"]; a != "" && a != "t" && a != "T" && a != "q" {
		return kittyReply(fields, "ENOTSUP: unsupported image operation")
	}
	rawImage := make([]byte, base64.StdEncoding.DecodedLen(len(transfer.data)))
	n, err := base64.StdEncoding.Decode(rawImage, transfer.data)
	if err != nil {
		return kittyReply(fields, "EINVAL: invalid base64")
	}
	rawImage = rawImage[:n]
	if fields["o"] == "z" {
		z, err := zlib.NewReader(bytes.NewReader(rawImage))
		if err != nil {
			return kittyReply(fields, "EINVAL: invalid compression")
		}
		rawImage, err = io.ReadAll(io.LimitReader(z, 4*maxImagePixels+1))
		z.Close()
		if err != nil || len(rawImage) > 4*maxImagePixels {
			return kittyReply(fields, "EFBIG: invalid or oversized image")
		}
	}
	dataPNG, pix, w, h, ok := kittyPixels(rawImage, fields)
	if !ok {
		return kittyReply(fields, "EINVAL: invalid or oversized image")
	}
	if fields["a"] == "q" {
		return kittyReply(fields, "")
	}
	img, ok := g.store(dataPNG, pix, w, h, imageID(fields["i"]), s.rev)
	if !ok {
		return kittyReply(fields, "ENOSPC: image budget exceeded")
	}
	if fields["a"] == "T" {
		s.placeKitty(img, fields)
	}
	return kittyReply(fields, "")
}

func kittyPixels(data []byte, fields map[string]string) (pngBytes, pix []byte, w, h int, ok bool) {
	switch fields["f"] {
	case "100":
		return decodeGraphic(data)
	case "", "24", "32":
		w, h = number(fields["s"]), number(fields["v"])
		channels := 3
		if fields["f"] == "32" {
			channels = 4
		}
		if !validImageSize(w, h) || len(data) != w*h*channels {
			return nil, nil, 0, 0, false
		}
		if channels == 4 {
			return nil, data, w, h, true
		}
		pix = make([]byte, 4*w*h)
		for i := range w * h {
			from, to := 3*i, 4*i
			copy(pix[to:to+3], data[from:from+3])
			pix[to+3] = 255
		}
		return nil, pix, w, h, true
	default:
		return nil, nil, 0, 0, false
	}
}

func (s *screen) placeKitty(img Image, fields map[string]string) {
	x, y := min(number(fields["x"]), img.Width-1), min(number(fields["y"]), img.Height-1)
	w, h := img.Width-x, img.Height-y
	if n := number(fields["w"]); n > 0 {
		w = min(n, w)
	}
	if n := number(fields["h"]); n > 0 {
		h = min(n, h)
	}
	z, _ := strconv.ParseInt(fields["z"], 10, 32)
	s.place(Placement{
		ImageID: img.ID, Cols: number(fields["c"]), Rows: number(fields["r"]),
		X: number(fields["X"]), Y: number(fields["Y"]), Width: w, Height: h, Z: int(z),
		SourceX: x, SourceY: y, SourceWidth: w, SourceHeight: h,
	}, number(fields["p"]), fields["C"] != "1")
}

func (s *screen) cellPixels() (int, int) {
	w, h := s.size.CellWidth, s.size.CellHeight
	if w == 0 {
		w = 8
	}
	if h == 0 {
		h = 16
	}
	return w, h
}

func (s *screen) place(p Placement, key int, move bool) {
	b := s.active()
	p.RowID, p.Col = b.lines[b.row].id, b.col
	p.Cols, p.Rows = min(p.Cols, 500), min(p.Rows, 200)
	w, h := s.cellPixels()
	if p.Cols == 0 && p.Rows != 0 {
		p.Width = max(1, p.Width*(p.Rows*h)/p.Height)
	}
	if p.Rows == 0 && p.Cols != 0 {
		p.Height = max(1, p.Height*(p.Cols*w)/p.Width)
	}
	g := &s.graphics
	if key != 0 {
		g.places = slices.DeleteFunc(g.places, func(a placedImage) bool { return a.ImageID == p.ImageID && a.key == key })
	}
	if len(g.places) >= maxPlacements {
		g.places = g.places[1:]
	}
	g.places = append(g.places, placedImage{Placement: p, key: key})
	g.changed = s.rev
	if move {
		rows := max(p.Rows, (p.Height+h-1)/h)
		cols := max(p.Cols, (p.Width+w-1)/w)
		row, col := b.row, b.col
		for range min(rows, s.size.Rows) {
			s.lineFeed(false)
		}
		if b.row != row || rows > 0 {
			s.move(b.row, col+cols)
		}
	}
}

func (s *screen) eraseVisibleImages() {
	for _, l := range s.active().lines {
		s.graphics.removeRow(l.id, s.rev)
	}
}

func (s *screen) itermImage(payload string) {
	g := &s.graphics
	switch {
	case strings.HasPrefix(payload, "File="):
		header, data, ok := strings.Cut(strings.TrimPrefix(payload, "File="), ":")
		if ok {
			g.part = nil
			s.itermDraw(fieldMap(header, ";"), []byte(data))
		}
	case strings.HasPrefix(payload, "MultipartFile="):
		g.part = &imageTransfer{fields: fieldMap(strings.TrimPrefix(payload, "MultipartFile="), ";")}
	case strings.HasPrefix(payload, "FilePart="):
		if g.part == nil {
			return
		}
		part := strings.TrimPrefix(payload, "FilePart=")
		if len(g.part.data)+len(part) > maxControlPayload {
			g.part = nil
			return
		}
		g.part.data = append(g.part.data, part...)
	case payload == "FileEnd":
		if g.part != nil {
			part := g.part
			g.part = nil
			s.itermDraw(part.fields, part.data)
		}
	}
}

func (s *screen) itermDraw(fields map[string]string, data []byte) {
	if fields["inline"] != "1" {
		return
	}
	raw := make([]byte, base64.StdEncoding.DecodedLen(len(data)))
	n, err := base64.StdEncoding.Decode(raw, data)
	if err != nil {
		return
	}
	pngBytes, pix, width, height, ok := decodeGraphic(raw[:n])
	if !ok {
		return
	}
	img, ok := s.graphics.store(pngBytes, pix, width, height, 0, s.rev)
	if !ok {
		return
	}
	cellW, cellH := s.cellPixels()
	w := imageDimension(fields["width"], s.size.Cols, cellW)
	h := imageDimension(fields["height"], s.size.Rows, cellH)
	switch {
	case w == 0 && h == 0:
		w, h = width, height
	case w == 0:
		w = max(1, h*width/height)
	case h == 0:
		h = max(1, w*height/width)
	case fields["preserveAspectRatio"] != "0":
		if w*height >= h*width {
			w = max(1, h*width/height)
		} else {
			h = max(1, w*height/width)
		}
	}
	s.place(Placement{ImageID: img.ID, Width: w, Height: h, SourceWidth: width, SourceHeight: height}, 0, true)
}

func imageDimension(p string, cells, cellPixels int) int {
	switch {
	case strings.HasSuffix(p, "px"):
		return min(number(strings.TrimSuffix(p, "px")), 1<<16)
	case strings.HasSuffix(p, "%"):
		return cells * cellPixels * min(number(strings.TrimSuffix(p, "%")), 100) / 100
	default:
		return min(number(p), cells) * cellPixels
	}
}

func (s *screen) sixelImage(params, data []byte) {
	w, h, ok := scanSixel(data, nil)
	if !ok || !validImageSize(w, h) {
		return
	}
	pixels := image.NewNRGBA(image.Rect(0, 0, w, h))
	ps := strings.Split(string(params), ";")
	if len(ps) < 2 || ps[1] != "1" {
		for i := 3; i < len(pixels.Pix); i += 4 {
			pixels.Pix[i] = 255
		}
	}
	_, _, _ = scanSixel(data, func(x, y, count int, bits byte, c color.NRGBA) {
		for column := x; column < min(x+count, w); column++ {
			for bit := 0; bit < 6 && y+bit < h; bit++ {
				if bits&(1<<bit) != 0 {
					pixels.SetNRGBA(column, y+bit, c)
				}
			}
		}
	})
	img, ok := s.graphics.store(nil, pixels.Pix, w, h, 0, s.rev)
	if ok {
		s.place(Placement{ImageID: img.ID, Width: w, Height: h, SourceWidth: w, SourceHeight: h}, 0, true)
	}
}

func scanSixel(data []byte, fill func(x, y, count int, bits byte, c color.NRGBA)) (int, int, bool) {
	var palette [256]color.NRGBA
	for i := range palette {
		palette[i].A = 255
	}
	palette[0] = color.NRGBA{R: 255, G: 255, B: 255, A: 255}
	x, y, width, height, colorID := 0, 0, 0, 0, 0
	work := 0
	for i := 0; i < len(data); {
		b, count := data[i], 1
		i++
		switch b {
		case '$':
			x = 0
			continue
		case '-':
			x, y = 0, y+6
			continue
		case '#', '"':
			start := i
			for i < len(data) && (data[i] >= '0' && data[i] <= '9' || data[i] == ';') {
				i++
			}
			fields := strings.Split(string(data[start:i]), ";")
			if b == '#' {
				colorID = min(number(fields[0]), 255)
				if len(fields) >= 5 && fields[1] == "2" {
					channel := func(p string) uint8 { return uint8(255 * min(number(p), 100) / 100) }
					palette[colorID] = color.NRGBA{R: channel(fields[2]), G: channel(fields[3]), B: channel(fields[4]), A: 255}
				}
			} else if len(fields) >= 4 {
				width, height = max(width, number(fields[2])), max(height, number(fields[3]))
			}
			continue
		case '!':
			start := i
			for i < len(data) && data[i] >= '0' && data[i] <= '9' {
				i++
			}
			if i == len(data) {
				return 0, 0, false
			}
			count, b = max(number(string(data[start:i])), 1), data[i]
			i++
		}
		if b < '?' || b > '~' {
			continue
		}
		work += count
		if x+count > maxImageSide || y+6 > maxImageSide || work > 2*maxImagePixels {
			return 0, 0, false
		}
		if fill != nil {
			fill(x, y, count, b-'?', palette[colorID])
		}
		x += count
		width, height = max(width, x), max(height, y+6)
	}
	return width, height, validImageSize(width, height)
}

func (g *graphics) frame(f *PaneFrame, after int64) {
	if after != 0 && g.changed <= after {
		return
	}
	f.GraphicsChanged = true
	for _, p := range g.places {
		f.Placements = append(f.Placements, p.Placement)
	}
	slices.SortStableFunc(f.Placements, func(a, b Placement) int { return a.Z - b.Z })
	for id, a := range g.assets {
		f.ImageIDs = append(f.ImageIDs, id)
		if a.rev > after {
			f.Images = append(f.Images, a.Image)
		}
	}
	slices.Sort(f.ImageIDs)
	slices.SortFunc(f.Images, func(a, b Image) int {
		if a.ID < b.ID {
			return -1
		}
		if a.ID > b.ID {
			return 1
		}
		return 0
	})
}
