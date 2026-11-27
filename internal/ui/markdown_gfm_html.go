package ui

import (
	"bytes"
	"context"
	"fmt"
	"html"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo/ui"
)

// --- Markdown Image Size Hints (for Retina @2x HTML width/height attributes) ---

type mdImageSizeHint struct {
	w, h float32
}

var (
	mdImageSizeMu    sync.RWMutex
	mdImageSizeHints = map[string]mdImageSizeHint{}
)

func registerMarkdownImageSizeHint(rawURL string, w, h float32) {
	u := strings.TrimSpace(rawURL)
	if u == "" || (w <= 0 && h <= 0) {
		return
	}
	mdImageSizeMu.Lock()
	if len(mdImageSizeHints) > 256 {
		clear(mdImageSizeHints)
	}
	mdImageSizeHints[u] = mdImageSizeHint{w: w, h: h}
	mdImageSizeMu.Unlock()
}

func lookupMarkdownImageSizeHint(rawURL string) (w, h float32, ok bool) {
	mdImageSizeMu.RLock()
	hnt, found := mdImageSizeHints[strings.TrimSpace(rawURL)]
	mdImageSizeMu.RUnlock()
	return hnt.w, hnt.h, found
}

// --- Async Remote HTTPS Image Cache for Markdown Badges & Screenshots ---

type remoteImageState uint8

const (
	remoteImgLoading remoteImageState = iota
	remoteImgReady
	remoteImgFailed
)

type remoteImageEntry struct {
	state remoteImageState
	src   ui.ImageSource
	size  int64
}

var (
	remoteImageMu    sync.RWMutex
	remoteImageCache = map[string]*remoteImageEntry{}
	remoteHTTPClient = &http.Client{Timeout: 10 * time.Second}
)

const maxRemoteMarkdownImageBytes = 8 << 20 // 8 MiB

func isRemoteImageURL(raw string) bool {
	lower := strings.ToLower(strings.TrimSpace(raw))
	return strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "http://")
}

// loadRemoteMarkdownImage returns a cached remote image if already fetched, or starts
// a deduplicated background fetch when s.ctx != nil and triggers a single redraw upon decode.
// Strictly 0 FPS at rest (never polls or schedules animation frames).
func (s *desktop) loadRemoteMarkdownImage(rawURL string) (ui.ImageSource, int64, remoteImageState) {
	u := strings.TrimSpace(rawURL)
	if !isRemoteImageURL(u) {
		return nil, 0, remoteImgFailed
	}
	remoteImageMu.RLock()
	entry, ok := remoteImageCache[u]
	if ok {
		st, src, sz := entry.state, entry.src, entry.size
		remoteImageMu.RUnlock()
		return src, sz, st
	}
	remoteImageMu.RUnlock()

	// Do not hit real network in headless unit tests (s.ctx == nil).
	if s == nil || s.ctx == nil {
		return nil, 0, remoteImgLoading
	}

	remoteImageMu.Lock()
	if existing, exists := remoteImageCache[u]; exists {
		st, src, sz := existing.state, existing.src, existing.size
		remoteImageMu.Unlock()
		return src, sz, st
	}
	if len(remoteImageCache) >= 96 {
		clear(remoteImageCache)
	}
	entry = &remoteImageEntry{state: remoteImgLoading}
	remoteImageCache[u] = entry
	remoteImageMu.Unlock()

	parentCtx := s.ctx
	go func() {
		src, sz, err := fetchAndDecodeRemoteImage(parentCtx, u)
		remoteImageMu.Lock()
		if cur, ok := remoteImageCache[u]; ok {
			if err == nil && src != nil {
				cur.state = remoteImgReady
				cur.src = src
				cur.size = sz
			} else {
				cur.state = remoteImgFailed
			}
		}
		remoteImageMu.Unlock()
		if err == nil && src != nil {
			s.post(func() {})
		}
	}()
	return nil, 0, remoteImgLoading
}

func fetchAndDecodeRemoteImage(parent context.Context, rawURL string) (ui.ImageSource, int64, error) {
	ctx, cancel := context.WithTimeout(parent, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("User-Agent", "Vortex-Workbench/1.0")
	req.Header.Set("Accept", "image/png,image/webp,image/jpeg,image/gif,image/svg+xml,image/*;q=0.8")
	resp, err := remoteHTTPClient.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, 0, fmt.Errorf("http %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxRemoteMarkdownImageBytes+1))
	if err != nil {
		return nil, 0, err
	}
	if len(raw) == 0 || len(raw) > maxRemoteMarkdownImageBytes {
		return nil, int64(len(raw)), fmt.Errorf("invalid image size %d", len(raw))
	}

	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	trimmed := bytes.TrimSpace(raw)
	isSVG := strings.Contains(ct, "svg") ||
		strings.HasSuffix(strings.ToLower(strings.Split(rawURL, "?")[0]), ".svg") ||
		bytes.HasPrefix(trimmed, []byte("<svg")) ||
		(bytes.HasPrefix(trimmed, []byte("<?xml")) && bytes.Contains(trimmed[:min(len(trimmed), 256)], []byte("<svg")))
	if isSVG {
		svg, serr := ui.ParseSVG(raw)
		if serr != nil {
			return nil, int64(len(raw)), serr
		}
		return svg, int64(len(raw)), nil
	}
	if bmp, berr := ui.DecodeBitmap(raw); berr == nil && bmp != nil {
		return bmp, int64(len(raw)), nil
	}
	if img, _, derr := image.Decode(bytes.NewReader(raw)); derr == nil && img != nil {
		return ui.NewBitmap(img), int64(len(raw)), nil
	}
	return nil, int64(len(raw)), fmt.Errorf("unsupported image format")
}

// --- Code-Fence-Safe GitHub HTML-in-Markdown Normalizer ---

var (
	reHTMLComment      = regexp.MustCompile(`(?s)<!--.*?-->`)
	reHTMLAttr         = regexp.MustCompile(`(?i)([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>` + "`" + `]+))`)
	reHTMLAnchorPicImg = regexp.MustCompile(`(?is)<a\b([^>]*)>\s*((?:<picture\b[^>]*>.*?</picture>)|(?:<img\b[^>]*/?>))\s*</a>`)
	reHTMLPicture      = regexp.MustCompile(`(?is)<picture\b[^>]*>(.*?)</picture>`)
	reHTMLSource       = regexp.MustCompile(`(?is)<source\b([^>]*)/?>`)
	reHTMLImg          = regexp.MustCompile(`(?is)<img\b([^>]*)/?>`)
	reHTMLAnchor       = regexp.MustCompile(`(?is)<a\b([^>]*)>(.*?)</a>`)
	reHTMLDetails      = regexp.MustCompile(`(?is)<details\b[^>]*>(.*?)</details>`)
	reHTMLSummary      = regexp.MustCompile(`(?is)<summary\b[^>]*>(.*?)</summary>`)
	reHTMLPreCode      = regexp.MustCompile(`(?is)<pre\b[^>]*>\s*<code\b([^>]*)>(.*?)</code>\s*</pre>`)
	reHTMLHeading      = regexp.MustCompile(`(?is)<h([1-6])\b[^>]*>(.*?)</h[1-6]>`)
	reHTMLStrong       = regexp.MustCompile(`(?is)<(?:strong|b)\b[^>]*>(.*?)</(?:strong|b)>`)
	reHTMLEm           = regexp.MustCompile(`(?is)<(?:em|i)\b[^>]*>(.*?)</(?:em|i)>`)
	reHTMLDel          = regexp.MustCompile(`(?is)<(?:del|s|strike)\b[^>]*>(.*?)</(?:del|s|strike)>`)
	reHTMLCode         = regexp.MustCompile(`(?is)<(?:code|kbd)\b[^>]*>(.*?)</(?:code|kbd)>`)
	reHTMLBreak        = regexp.MustCompile(`(?i)<br\s*/?>`)
	reHTMLRule         = regexp.MustCompile(`(?i)<hr\s*/?>`)
	reHTMLListItem     = regexp.MustCompile(`(?is)<li\b[^>]*>(.*?)</li>`)
	reHTMLTable        = regexp.MustCompile(`(?is)<table\b[^>]*>(.*?)</table>`)
	reHTMLTableRow     = regexp.MustCompile(`(?is)<tr\b[^>]*>(.*?)</tr>`)
	reHTMLTableCell    = regexp.MustCompile(`(?is)<t([hd])\b[^>]*>(.*?)</t[hd]>`)
	reHTMLBlockWrapper = regexp.MustCompile(`(?i)</?(?:div|p|center|section|article|header|footer|ul|ol|blockquote|details|summary|thead|tbody|tfoot)\b[^>]*>`)
	reHTMLInlineWrap   = regexp.MustCompile(`(?i)</?(?:span|sub|sup|small|mark|ins|font|u)\b[^>]*>`)
	reBlankLines3Plus  = regexp.MustCompile(`\n{3,}`)
)

func parseHTMLAttrs(attrStr string) map[string]string {
	out := map[string]string{}
	for _, m := range reHTMLAttr.FindAllStringSubmatch(attrStr, -1) {
		k := strings.ToLower(m[1])
		v := m[2]
		if v == "" {
			v = m[3]
		}
		if v == "" {
			v = m[4]
		}
		out[k] = html.UnescapeString(strings.TrimSpace(v))
	}
	return out
}

func parseHTMLDim(raw string) float32 {
	s := strings.TrimSpace(strings.TrimSuffix(strings.ToLower(raw), "px"))
	if s == "" {
		return 0
	}
	v, err := strconv.ParseFloat(s, 32)
	if err != nil || v <= 0 {
		return 0
	}
	return float32(v)
}

func extractPictureImage(inner string, dark bool) (srcURL, alt string, w, h float32) {
	var darkSrc, lightSrc string
	for _, sm := range reHTMLSource.FindAllStringSubmatch(inner, -1) {
		attrs := parseHTMLAttrs(sm[1])
		media := strings.ToLower(attrs["media"])
		srcset := strings.TrimSpace(attrs["srcset"])
		if srcset != "" {
			// Take first URL from srcset (e.g. "https://... 1x, https://... 2x")
			first := strings.TrimSpace(strings.Split(srcset, ",")[0])
			if sp := strings.Fields(first); len(sp) > 0 {
				srcset = sp[0]
			}
		}
		if srcset == "" {
			continue
		}
		if strings.Contains(media, "prefers-color-scheme") {
			if strings.Contains(media, "dark") && darkSrc == "" {
				darkSrc = srcset
			} else if strings.Contains(media, "light") && lightSrc == "" {
				lightSrc = srcset
			}
		}
	}
	if im := reHTMLImg.FindStringSubmatch(inner); len(im) == 2 {
		attrs := parseHTMLAttrs(im[1])
		srcURL = attrs["src"]
		alt = attrs["alt"]
		w = parseHTMLDim(attrs["width"])
		h = parseHTMLDim(attrs["height"])
	}
	if dark && darkSrc != "" {
		srcURL = darkSrc
	} else if !dark && lightSrc != "" {
		srcURL = lightSrc
	} else if srcURL == "" {
		if lightSrc != "" {
			srcURL = lightSrc
		} else if darkSrc != "" {
			srcURL = darkSrc
		}
	}
	return srcURL, alt, w, h
}

func escapeMDLabel(s string) string {
	s = strings.ReplaceAll(s, "[", `\[`)
	s = strings.ReplaceAll(s, "]", `\]`)
	return strings.TrimSpace(s)
}

func formatMDImage(srcURL, alt string, w, h float32) string {
	srcURL = strings.TrimSpace(srcURL)
	if srcURL == "" {
		return escapeMDLabel(alt)
	}
	if w > 0 || h > 0 {
		registerMarkdownImageSizeHint(srcURL, w, h)
	}
	lbl := escapeMDLabel(alt)
	if lbl == "" {
		lbl = "image"
	}
	return fmt.Sprintf("![%s](%s)", lbl, srcURL)
}

func transformGFMHTMLSegment(seg string, dark bool) string {
	if !strings.Contains(seg, "<") && !strings.Contains(seg, "&nbsp;") {
		return seg
	}
	out := seg

	// 1. Strip HTML comments completely (including multi-line Cursor Bugbot / CodeRabbit metadata).
	out = reHTMLComment.ReplaceAllString(out, "")

	// 2. Convert <pre><code>...</code></pre> into fenced code blocks.
	out = reHTMLPreCode.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLPreCode.FindStringSubmatch(m)
		if len(sub) < 3 {
			return m
		}
		attrs := parseHTMLAttrs(sub[1])
		lang := ""
		for _, tok := range strings.Fields(attrs["class"]) {
			if strings.HasPrefix(tok, "language-") {
				lang = strings.TrimPrefix(tok, "language-")
				break
			}
			if strings.HasPrefix(tok, "lang-") {
				lang = strings.TrimPrefix(tok, "lang-")
				break
			}
		}
		codeBody := html.UnescapeString(sub[2])
		return "\n```" + lang + "\n" + strings.Trim(codeBody, "\n") + "\n```\n"
	})

	// 3. Convert <a href="..."><picture>...</picture></a> and <a href="..."><img ...></a>
	// into standard linked Markdown images: [![alt](imgURL)](href).
	out = reHTMLAnchorPicImg.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLAnchorPicImg.FindStringSubmatch(m)
		if len(sub) < 3 {
			return m
		}
		aAttrs := parseHTMLAttrs(sub[1])
		href := aAttrs["href"]
		inner := sub[2]
		var imgURL, alt string
		var w, h float32
		if strings.HasPrefix(strings.ToLower(strings.TrimSpace(inner)), "<picture") {
			if pm := reHTMLPicture.FindStringSubmatch(inner); len(pm) == 2 {
				imgURL, alt, w, h = extractPictureImage(pm[1], dark)
			}
		} else if im := reHTMLImg.FindStringSubmatch(inner); len(im) == 2 {
			iAttrs := parseHTMLAttrs(im[1])
			imgURL = iAttrs["src"]
			alt = iAttrs["alt"]
			w = parseHTMLDim(iAttrs["width"])
			h = parseHTMLDim(iAttrs["height"])
		}
		imgMD := formatMDImage(imgURL, alt, w, h)
		if href != "" && imgMD != "" {
			return fmt.Sprintf("[%s](%s)", imgMD, href)
		}
		return imgMD
	})

	// 4. Standalone <picture>...</picture> -> theme-aware ![alt](imgURL).
	out = reHTMLPicture.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLPicture.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		imgURL, alt, w, h := extractPictureImage(sub[1], dark)
		return formatMDImage(imgURL, alt, w, h)
	})

	// 5. Standalone <img ...> -> ![alt](imgURL).
	out = reHTMLImg.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLImg.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		attrs := parseHTMLAttrs(sub[1])
		return formatMDImage(attrs["src"], attrs["alt"], parseHTMLDim(attrs["width"]), parseHTMLDim(attrs["height"]))
	})

	// 6. <details><summary>...</summary>...</details> -> clean Markdown section.
	for i := 0; i < 4 && strings.Contains(strings.ToLower(out), "<details"); i++ {
		next := reHTMLDetails.ReplaceAllStringFunc(out, func(m string) string {
			sub := reHTMLDetails.FindStringSubmatch(m)
			if len(sub) < 2 {
				return m
			}
			inner := sub[1]
			summary := ""
			if sm := reHTMLSummary.FindStringSubmatch(inner); len(sm) == 2 {
				summary = strings.TrimSpace(reHTMLInlineWrap.ReplaceAllString(sm[1], ""))
				summary = html.UnescapeString(summary)
				inner = reHTMLSummary.ReplaceAllString(inner, "")
			}
			body := strings.TrimSpace(inner)
			if summary != "" {
				if body == "" {
					return "\n\n**▸ " + summary + "**\n\n"
				}
				return "\n\n**▸ " + summary + "**\n\n" + body + "\n\n"
			}
			return "\n\n" + body + "\n\n"
		})
		if next == out {
			break
		}
		out = next
	}
	// Safety net: convert any standalone <summary>...</summary> left by unclosed <details>.
	out = reHTMLSummary.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLSummary.FindStringSubmatch(m)
		if len(sub) < 2 {
			return ""
		}
		txt := strings.TrimSpace(html.UnescapeString(reHTMLInlineWrap.ReplaceAllString(sub[1], "")))
		if txt == "" {
			return ""
		}
		return "\n\n**▸ " + txt + "**\n\n"
	})

	// 6b. Convert simple HTML <table>...</table> into GFM pipe tables.
	out = reHTMLTable.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLTable.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		rowMatches := reHTMLTableRow.FindAllStringSubmatch(sub[1], -1)
		if len(rowMatches) == 0 {
			return sub[1]
		}
		var rows [][]string
		maxCols := 0
		for _, rm := range rowMatches {
			cellMatches := reHTMLTableCell.FindAllStringSubmatch(rm[1], -1)
			if len(cellMatches) == 0 {
				continue
			}
			row := make([]string, 0, len(cellMatches))
			for _, cm := range cellMatches {
				cell := strings.TrimSpace(reHTMLBreak.ReplaceAllString(cm[2], " "))
				cell = strings.ReplaceAll(cell, "\n", " ")
				cell = strings.ReplaceAll(cell, "|", `\|`)
				row = append(row, cell)
			}
			if len(row) > maxCols {
				maxCols = len(row)
			}
			rows = append(rows, row)
		}
		if len(rows) == 0 || maxCols == 0 {
			return ""
		}
		var tb strings.Builder
		tb.WriteString("\n\n")
		for ri, row := range rows {
			tb.WriteByte('|')
			for ci := 0; ci < maxCols; ci++ {
				val := ""
				if ci < len(row) {
					val = row[ci]
				}
				tb.WriteString(" " + val + " |")
			}
			tb.WriteByte('\n')
			if ri == 0 {
				tb.WriteByte('|')
				for ci := 0; ci < maxCols; ci++ {
					tb.WriteString(" --- |")
				}
				tb.WriteByte('\n')
			}
		}
		tb.WriteByte('\n')
		return tb.String()
	})

	// 7. Standard HTML links <a href="...">text</a> -> [text](href).
	out = reHTMLAnchor.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLAnchor.FindStringSubmatch(m)
		if len(sub) < 3 {
			return m
		}
		attrs := parseHTMLAttrs(sub[1])
		href := attrs["href"]
		label := strings.TrimSpace(reHTMLInlineWrap.ReplaceAllString(sub[2], ""))
		label = html.UnescapeString(label)
		if href == "" {
			return label
		}
		if label == "" {
			label = href
		}
		return fmt.Sprintf("[%s](%s)", escapeMDLabel(label), href)
	})

	// 8. Headings, inline formatting, breaks, rules, and list items.
	out = reHTMLHeading.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLHeading.FindStringSubmatch(m)
		if len(sub) < 3 {
			return m
		}
		lvl, _ := strconv.Atoi(sub[1])
		if lvl < 1 || lvl > 6 {
			lvl = 3
		}
		txt := strings.TrimSpace(html.UnescapeString(reHTMLInlineWrap.ReplaceAllString(sub[2], "")))
		return "\n\n" + strings.Repeat("#", lvl) + " " + txt + "\n\n"
	})
	out = reHTMLCode.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLCode.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		txt := html.UnescapeString(sub[1])
		if strings.Contains(txt, "`") {
			return "`` " + txt + " ``"
		}
		return "`" + txt + "`"
	})
	out = reHTMLStrong.ReplaceAllString(out, "**$1**")
	out = reHTMLEm.ReplaceAllString(out, "*$1*")
	out = reHTMLDel.ReplaceAllString(out, "~~$1~~")
	out = reHTMLBreak.ReplaceAllString(out, "  \n")
	out = reHTMLRule.ReplaceAllString(out, "\n\n---\n\n")
	out = reHTMLListItem.ReplaceAllStringFunc(out, func(m string) string {
		sub := reHTMLListItem.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		return "\n- " + strings.TrimSpace(sub[1])
	})

	// 9. Unwrap block containers (<div>, <p>, etc.) cleanly on paragraph boundaries and inline wrappers.
	out = reHTMLBlockWrapper.ReplaceAllString(out, "\n\n")
	out = reHTMLInlineWrap.ReplaceAllString(out, "")

	// 10. Clean common HTML spacing/punctuation entities.
	out = strings.ReplaceAll(out, "&nbsp;", " ")
	out = strings.ReplaceAll(out, "&#160;", " ")
	out = strings.ReplaceAll(out, "&mdash;", "—")
	out = strings.ReplaceAll(out, "&ndash;", "–")
	out = strings.ReplaceAll(out, "&middot;", "·")
	out = strings.ReplaceAll(out, "&rarr;", "→")
	out = strings.ReplaceAll(out, "&larr;", "←")

	// Collapse runaway blank lines caused by stripped comments/wrappers.
	out = reBlankLines3Plus.ReplaceAllString(out, "\n\n")
	return out
}

// --- Interactive Collapsible <details><summary> Splitter (Code-Fence Safe) ---

type mdDetailSegment struct {
	isDetails   bool
	defaultOpen bool
	summary     string
	body        string
}

var (
	reDetailsOpenTag  = regexp.MustCompile(`(?i)<details\b([^>]*)>`)
	reDetailsCloseTag = regexp.MustCompile(`(?i)</details\s*>`)
	reDetailsOpenAttr = regexp.MustCompile(`(?i)(?:^|\s)open(?:\s*=|\s|$)`)
)

// splitTopLevelMarkdownDetails splits src into ordered prose and top-level
// <details><summary>...</summary>...</details> segments while strictly ignoring
// tags inside fenced code blocks (``` / ~~~) and inline backtick code spans.
func splitTopLevelMarkdownDetails(src string) ([]mdDetailSegment, bool) {
	if !strings.Contains(strings.ToLower(src), "<details") {
		return nil, false
	}
	// Mask fenced code blocks & inline backticks so we never match <details> inside code.
	var masked strings.Builder
	masked.Grow(len(src))
	var placeholders []string
	pushMask := func(raw string) {
		idx := len(placeholders)
		placeholders = append(placeholders, raw)
		fmt.Fprintf(&masked, "\x00VTXDET%d\x00", idx)
	}
	restore := func(s string) string {
		if len(placeholders) == 0 || !strings.Contains(s, "\x00VTXDET") {
			return s
		}
		pairs := make([]string, 0, len(placeholders)*2)
		for idx, raw := range placeholders {
			pairs = append(pairs, fmt.Sprintf("\x00VTXDET%d\x00", idx), raw)
		}
		return strings.NewReplacer(pairs...).Replace(s)
	}

	inFence := false
	var fenceChar byte
	fenceLen := 0
	var fenceBuf strings.Builder
	for _, line := range strings.SplitAfter(src, "\n") {
		trimmed := strings.TrimLeft(line, " \t")
		if !inFence {
			if len(trimmed) >= 3 && (trimmed[0] == '`' || trimmed[0] == '~') {
				ch := trimmed[0]
				cnt := 0
				for cnt < len(trimmed) && trimmed[cnt] == ch {
					cnt++
				}
				if cnt >= 3 {
					inFence = true
					fenceChar = ch
					fenceLen = cnt
					fenceBuf.Reset()
					fenceBuf.WriteString(line)
					continue
				}
			}
		} else {
			fenceBuf.WriteString(line)
			if len(trimmed) >= fenceLen && trimmed[0] == fenceChar {
				cnt := 0
				for cnt < len(trimmed) && trimmed[cnt] == fenceChar {
					cnt++
				}
				if cnt >= fenceLen && strings.TrimSpace(trimmed[cnt:]) == "" {
					inFence = false
					pushMask(fenceBuf.String())
					fenceBuf.Reset()
				}
			}
			continue
		}
		i := 0
		for i < len(line) {
			if line[i] == '`' {
				tickEnd := i
				for tickEnd < len(line) && line[tickEnd] == '`' {
					tickEnd++
				}
				ticks := line[i:tickEnd]
				closeRel := strings.Index(line[tickEnd:], ticks)
				if closeRel >= 0 {
					endPos := tickEnd + closeRel + len(ticks)
					pushMask(line[i:endPos])
					i = endPos
					continue
				}
			}
			masked.WriteByte(line[i])
			i++
		}
	}
	if inFence && fenceBuf.Len() > 0 {
		pushMask(fenceBuf.String())
	}

	text := masked.String()
	// Strip HTML comments before locating <details> so commented-out <details> don't trigger.
	text = reHTMLComment.ReplaceAllString(text, "")

	type tok struct {
		start, end int
		isOpen     bool
		attrs      string
	}
	var toks []tok
	for _, loc := range reDetailsOpenTag.FindAllStringSubmatchIndex(text, -1) {
		attrs := ""
		if len(loc) >= 4 && loc[2] >= 0 && loc[3] >= 0 {
			attrs = text[loc[2]:loc[3]]
		}
		toks = append(toks, tok{start: loc[0], end: loc[1], isOpen: true, attrs: attrs})
	}
	for _, loc := range reDetailsCloseTag.FindAllStringIndex(text, -1) {
		toks = append(toks, tok{start: loc[0], end: loc[1], isOpen: false})
	}
	if len(toks) < 2 {
		return nil, false
	}
	// Insertion sort tokens by start offset (typically tiny count).
	for i := 1; i < len(toks); i++ {
		cur := toks[i]
		j := i - 1
		for j >= 0 && toks[j].start > cur.start {
			toks[j+1] = toks[j]
			j--
		}
		toks[j+1] = cur
	}

	var segs []mdDetailSegment
	cursor := 0
	depth := 0
	blockStart := -1
	contentStart := -1
	blockAttrs := ""
	hasDetails := false

	for _, tk := range toks {
		if tk.isOpen {
			if depth == 0 {
				blockStart = tk.start
				contentStart = tk.end
				blockAttrs = tk.attrs
			}
			depth++
		} else if depth > 0 {
			depth--
			if depth == 0 && blockStart >= 0 {
				if prose := strings.TrimSpace(restore(text[cursor:blockStart])); prose != "" {
					segs = append(segs, mdDetailSegment{body: prose})
				}
				inner := text[contentStart:tk.start]
				summary := ""
				if loc := reHTMLSummary.FindStringSubmatchIndex(inner); len(loc) >= 4 {
					rawSum := restore(inner[loc[2]:loc[3]])
					rawSum = reHTMLInlineWrap.ReplaceAllString(rawSum, "")
					rawSum = reHTMLCode.ReplaceAllString(rawSum, "$1")
					summary = strings.TrimSpace(html.UnescapeString(rawSum))
					inner = inner[:loc[0]] + inner[loc[1]:]
				}
				if summary == "" {
					summary = "Details"
				}
				segs = append(segs, mdDetailSegment{
					isDetails:   true,
					defaultOpen: reDetailsOpenAttr.MatchString(blockAttrs),
					summary:     summary,
					body:        strings.TrimSpace(restore(inner)),
				})
				hasDetails = true
				cursor = tk.end
				blockStart = -1
			}
		}
	}
	if !hasDetails {
		return nil, false
	}
	if tail := strings.TrimSpace(restore(text[cursor:])); tail != "" {
		segs = append(segs, mdDetailSegment{body: tail})
	}
	return segs, true
}

// normalizeGitHubMarkdownHTML transforms common GitHub-Flavored Markdown HTML
// (HTML comments, <picture>/<source>, linked badge images, <details>/<summary>,
// <table>, <a>, <img>, formatting tags, and &nbsp;) into clean Markdown while
// strictly preserving fenced code blocks (``` / ~~~) and inline backtick code spans
// via sentinel masking so multiline HTML tags spanning code spans transform completely.
func normalizeGitHubMarkdownHTML(src string, dark bool) string {
	if !strings.Contains(src, "<") && !strings.Contains(src, "&nbsp;") {
		return src
	}

	var masked strings.Builder
	masked.Grow(len(src))
	var placeholders []string
	pushMask := func(raw string) {
		idx := len(placeholders)
		placeholders = append(placeholders, raw)
		fmt.Fprintf(&masked, "\x00VTXCODE%d\x00", idx)
	}

	inFence := false
	var fenceChar byte
	fenceLen := 0
	var fenceBuf strings.Builder

	lines := strings.SplitAfter(src, "\n")
	for _, line := range lines {
		trimmed := strings.TrimLeft(line, " \t")
		if !inFence {
			if len(trimmed) >= 3 && (trimmed[0] == '`' || trimmed[0] == '~') {
				ch := trimmed[0]
				cnt := 0
				for cnt < len(trimmed) && trimmed[cnt] == ch {
					cnt++
				}
				if cnt >= 3 {
					inFence = true
					fenceChar = ch
					fenceLen = cnt
					fenceBuf.Reset()
					fenceBuf.WriteString(line)
					continue
				}
			}
		} else {
			fenceBuf.WriteString(line)
			if len(trimmed) >= fenceLen && trimmed[0] == fenceChar {
				cnt := 0
				for cnt < len(trimmed) && trimmed[cnt] == fenceChar {
					cnt++
				}
				if cnt >= fenceLen && strings.TrimSpace(trimmed[cnt:]) == "" {
					inFence = false
					pushMask(fenceBuf.String())
					fenceBuf.Reset()
				}
			}
			continue
		}

		// Mask inline backtick code spans without breaking enclosing multiline HTML blocks.
		i := 0
		for i < len(line) {
			if line[i] == '`' {
				tickEnd := i
				for tickEnd < len(line) && line[tickEnd] == '`' {
					tickEnd++
				}
				ticks := line[i:tickEnd]
				closeRel := strings.Index(line[tickEnd:], ticks)
				if closeRel >= 0 {
					endPos := tickEnd + closeRel + len(ticks)
					pushMask(line[i:endPos])
					i = endPos
					continue
				}
			}
			masked.WriteByte(line[i])
			i++
		}
	}
	if inFence && fenceBuf.Len() > 0 {
		pushMask(fenceBuf.String())
	}

	transformed := transformGFMHTMLSegment(masked.String(), dark)
	if len(placeholders) > 0 {
		pairs := make([]string, 0, len(placeholders)*2)
		for idx, raw := range placeholders {
			pairs = append(pairs, fmt.Sprintf("\x00VTXCODE%d\x00", idx), raw)
		}
		transformed = strings.NewReplacer(pairs...).Replace(transformed)
	}
	return strings.TrimSpace(transformed)
}
