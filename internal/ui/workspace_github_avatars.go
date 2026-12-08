package ui

import (
	"bytes"
	"context"
	"fmt"
	"hash/fnv"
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

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
)

type ghAvatarEntry struct {
	state    remoteImageState
	src      ui.ImageSource
	lastUsed uint64
}

var (
	ghAvatarMu      sync.RWMutex
	ghAvatarSeq     uint64
	ghAvatarCache   = map[string]*ghAvatarEntry{}
	ghAvatarSem     = make(chan struct{}, 4)
	ghAvatarRev     = ui.NewSignal[uint64](0)
	ghAvatarLoginRe = regexp.MustCompile(`^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$`)
	ghAvatarClient  = newGitHubAvatarHTTPClient()

	ghIssueOpenedOnce sync.Once
	ghIssueOpenedSVG  *ui.SVG
	ghPersonOnce      sync.Once
	ghPersonSVG       *ui.SVG
)

const (
	maxGHAvatarBytes        = 512 << 10 // 512 KiB
	maxGHAvatarCacheSettled = 128
)

func ghIssueOpenedIcon() *ui.SVG {
	ghIssueOpenedOnce.Do(func() {
		// GitHub Octicon issue-opened (16x16 circle with center dot)
		svg, err := ui.ParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.65"><circle cx="8" cy="8" r="6.1"/><circle cx="8" cy="8" r="1.45" fill="currentColor" stroke="none"/></svg>`))
		if err == nil {
			ghIssueOpenedSVG = svg
		}
	})
	return ghIssueOpenedSVG
}

func ghPersonIcon() *ui.SVG {
	ghPersonOnce.Do(func() {
		svg, err := ui.ParseSVG([]byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="5.5" r="2.6"/><path d="M3.2 13.4c.7-2.2 2.5-3.4 4.8-3.4s4.1 1.2 4.8 3.4"/></svg>`))
		if err == nil {
			ghPersonSVG = svg
		}
	})
	return ghPersonSVG
}

func isAllowedGitHubAvatarHost(host string) bool {
	h := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(host)), ".")
	return h == "avatars.githubusercontent.com" ||
		strings.HasSuffix(h, ".githubusercontent.com") ||
		h == "github.com"
}

func newGitHubAvatarHTTPClient() *http.Client {
	transport := &http.Transport{
		Proxy:                 http.ProxyFromEnvironment,
		TLSHandshakeTimeout:   5 * time.Second,
		ResponseHeaderTimeout: 6 * time.Second,
		MaxIdleConnsPerHost:   4,
	}
	return &http.Client{
		Timeout:   8 * time.Second,
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 3 {
				return fmt.Errorf("too many avatar redirects")
			}
			if !strings.EqualFold(req.URL.Scheme, "https") || !isAllowedGitHubAvatarHost(req.URL.Hostname()) {
				return fmt.Errorf("blocked avatar redirect host %q", req.URL.Hostname())
			}
			return nil
		},
	}
}

func normalizeGitHubAvatarLogin(raw string) string {
	login := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(raw), "@"))
	if login == "" || strings.EqualFold(login, "you") || strings.EqualFold(login, "ghost") {
		return ""
	}
	if !ghAvatarLoginRe.MatchString(login) {
		return ""
	}
	return login
}

func githubAvatarURL(login string) string {
	clean := normalizeGitHubAvatarLogin(login)
	if clean == "" {
		return ""
	}
	return "https://avatars.githubusercontent.com/" + clean + "?s=96"
}

func evictSettledGHAvatarsLocked() {
	settled := 0
	for _, ent := range ghAvatarCache {
		if ent.state != remoteImgLoading {
			settled++
		}
	}
	for settled > maxGHAvatarCacheSettled {
		var oldestKey string
		var oldestSeq uint64
		found := false
		for k, ent := range ghAvatarCache {
			if ent.state == remoteImgLoading {
				continue
			}
			if !found || ent.lastUsed < oldestSeq {
				oldestKey = k
				oldestSeq = ent.lastUsed
				found = true
			}
		}
		if !found {
			return
		}
		delete(ghAvatarCache, oldestKey)
		settled--
	}
}

// loadGitHubAvatar returns a cached circular-ready GitHub user avatar bitmap,
// or initiates a bounded background fetch when running with a live desktop context.
func (s *desktop) loadGitHubAvatar(login string) ui.ImageSource {
	avatarURL := githubAvatarURL(login)
	if avatarURL == "" {
		return nil
	}
	key := strings.ToLower(normalizeGitHubAvatarLogin(login))

	ghAvatarMu.Lock()
	if ent, ok := ghAvatarCache[key]; ok {
		ghAvatarSeq++
		ent.lastUsed = ghAvatarSeq
		src := ent.src
		ghAvatarMu.Unlock()
		return src
	}
	// Never hit real network in headless unit tests.
	if s == nil || s.ctx == nil {
		ghAvatarMu.Unlock()
		return nil
	}
	evictSettledGHAvatarsLocked()
	ghAvatarSeq++
	entry := &ghAvatarEntry{state: remoteImgLoading, lastUsed: ghAvatarSeq}
	ghAvatarCache[key] = entry
	ghAvatarMu.Unlock()

	parentCtx := s.ctx
	go func() {
		select {
		case ghAvatarSem <- struct{}{}:
			defer func() { <-ghAvatarSem }()
		case <-parentCtx.Done():
			ghAvatarMu.Lock()
			if cur, ok := ghAvatarCache[key]; ok && cur == entry {
				delete(ghAvatarCache, key)
			}
			ghAvatarMu.Unlock()
			return
		}

		src := fetchGitHubAvatarBitmap(parentCtx, avatarURL)
		ghAvatarMu.Lock()
		if cur, ok := ghAvatarCache[key]; ok && cur == entry {
			ghAvatarSeq++
			cur.lastUsed = ghAvatarSeq
			if src != nil {
				cur.state = remoteImgReady
				cur.src = src
			} else {
				cur.state = remoteImgFailed
			}
			evictSettledGHAvatarsLocked()
		}
		ghAvatarMu.Unlock()
		if src != nil {
			s.postSafe(func() {
				ghAvatarRev.Set(ghAvatarRev.Peek() + 1)
			})
		}
	}()
	return nil
}

func fetchGitHubAvatarBitmap(parent context.Context, rawURL string) ui.ImageSource {
	ctx, cancel := context.WithTimeout(parent, 7*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", "Kephal-Workbench/1.0")
	req.Header.Set("Accept", "image/png,image/jpeg,image/gif;q=0.9")
	resp, err := ghAvatarClient.Do(req)
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxGHAvatarBytes+1))
	if err != nil || len(raw) == 0 || len(raw) > maxGHAvatarBytes {
		return nil
	}
	if bmp, berr := ui.DecodeBitmap(raw); berr == nil && bmp != nil {
		return bmp
	}
	if img, _, derr := image.Decode(bytes.NewReader(raw)); derr == nil && img != nil {
		return ui.NewBitmap(img)
	}
	return nil
}

var ghAvatarSwatches = []struct {
	lightBg, lightFg string
	darkBg, darkFg   string
}{
	{"#DBEAFE", "#1D4ED8", "#1E3A5F", "#93C5FD"},
	{"#DCFCE7", "#15803D", "#14432A", "#86EFAC"},
	{"#EDE9FE", "#6D28D9", "#312059", "#C4B5FD"},
	{"#FEF3C7", "#B45309", "#4A3214", "#FCD34D"},
	{"#FCE7F3", "#BE185D", "#4D1D36", "#F9A8D4"},
	{"#CCFBF1", "#0F766E", "#13413E", "#5EEAD4"},
	{"#FFE4E6", "#BE123C", "#4C1D28", "#FDA4AF"},
	{"#E0E7FF", "#4338CA", "#25295A", "#A5B4FC"},
}

func githubAvatarInitials(login string) string {
	clean := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(login), "@"))
	if clean == "" || strings.EqualFold(clean, "you") {
		return ""
	}
	runes := []rune(clean)
	if len(runes) == 1 {
		return strings.ToUpper(string(runes))
	}
	return strings.ToUpper(string(runes[0]))
}

func githubAvatarColors(p palette, login string) (bg, fg style.Color) {
	clean := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(login, "@")))
	if clean == "" || clean == "you" {
		return p.SurfaceRaised, p.TextMuted
	}
	h := fnv.New32a()
	_, _ = h.Write([]byte(clean))
	sw := ghAvatarSwatches[int(h.Sum32())%len(ghAvatarSwatches)]
	if p.Dark {
		return style.Hex(sw.darkBg), style.Hex(sw.darkFg)
	}
	return style.Hex(sw.lightBg), style.Hex(sw.lightFg)
}

// githubAvatar renders a GitHub-style circular user avatar with automatic async
// photo loading and a crisp deterministic monogram / person fallback.
func (s *desktop) githubAvatar(key, login string, size float32) {
	radius := size / 2
	fontSize := size * 0.44
	if fontSize < 9 {
		fontSize = 9
	}
	if fontSize > 14 {
		fontSize = 14
	}
	srcFn := func() ui.ImageSource {
		_ = ghAvatarRev.Get()
		return s.loadGitHubAvatar(login)
	}
	ui.Box().Key(key).Style(
		style.Width(size), style.Height(size), style.Radius(radius),
		style.Overflow(style.Clip), style.Align(style.Center), style.Justify(style.Center),
		style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			bg, _ := githubAvatarColors(p, login)
			return style.Of(
				style.Background(bg),
				style.BorderColor(p.Border.Alpha(0.7)),
			)
		}),
	).Children(func() {
		ui.Show(func() bool { return srcFn() != nil }, func() {
			ui.Image(srcFn).Fit(ui.Cover).Style(style.Width(size), style.Height(size))
		}, func() {
			initials := githubAvatarInitials(login)
			if initials == "" {
				if icon := ghPersonIcon(); icon != nil {
					ui.Icon(icon).Style(style.FontSize(size*0.54), style.TextColor(s.palColor(func(p palette) style.Color {
						_, fg := githubAvatarColors(p, login)
						return fg
					})))
				}
				return
			}
			ui.Text(initials).Style(
				style.FontSize(fontSize), style.FontWeight(650), style.SingleLine(true),
				style.TextColor(s.palColor(func(p palette) style.Color {
					_, fg := githubAvatarColors(p, login)
					return fg
				})),
			)
		})
	})
}

func parseGitHubHexColor(raw string) (r, g, b uint8, ok bool) {
	hex := strings.TrimPrefix(strings.TrimSpace(raw), "#")
	if len(hex) != 6 {
		return 0, 0, 0, false
	}
	v, err := strconv.ParseUint(hex, 16, 32)
	if err != nil {
		return 0, 0, 0, false
	}
	return uint8(v >> 16), uint8((v >> 8) & 0xFF), uint8(v & 0xFF), true
}

func githubLabelChipColors(p palette, hexColor string) (bg, border, fg style.Color) {
	r, g, b, ok := parseGitHubHexColor(hexColor)
	if !ok {
		return p.Surface.Alpha(0.82), p.Border.Alpha(0.65), p.TextMuted
	}
	base := style.RGBA(r, g, b, 1)
	if p.Dark {
		// GitHub dark-mode label styling: translucent tint fill + brighter text + colored hairline border.
		lr := uint8(min(255, int(r)+65))
		lg := uint8(min(255, int(g)+65))
		lb := uint8(min(255, int(b)+65))
		return base.Alpha(0.20), base.Alpha(0.48), style.RGBA(lr, lg, lb, 1)
	}
	// Light-mode GitHub label styling: soft tinted fill + crisp dark-shifted text for high contrast.
	luma := 0.299*float64(r) + 0.587*float64(g) + 0.114*float64(b)
	fgCol := base
	if luma > 140 {
		fgCol = style.RGBA(uint8(float64(r)*0.48), uint8(float64(g)*0.48), uint8(float64(b)*0.48), 1)
	} else {
		fgCol = style.RGBA(uint8(float64(r)*0.78), uint8(float64(g)*0.78), uint8(float64(b)*0.78), 1)
	}
	return base.Alpha(0.16), base.Alpha(0.42), fgCol
}

func (s *desktop) githubColoredLabels(labels []string, details []app.GitHubLabel) {
	items := details
	if len(items) == 0 && len(labels) > 0 {
		items = make([]app.GitHubLabel, 0, len(labels))
		for _, name := range labels {
			if strings.TrimSpace(name) != "" {
				items = append(items, app.GitHubLabel{Name: name})
			}
		}
	}
	if len(items) == 0 {
		return
	}
	ui.Row().Style(style.Gap(5), style.Wrap(true), style.Align(style.Center)).Children(func() {
		for _, lbl := range items {
			item := lbl
			ui.Text(item.Name).Style(
				style.FontSize(10.5), style.FontWeight(580),
				style.Padding(1.5, 8), style.Radius(radiusPill),
				style.SingleLine(true), style.NoShrink(true), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					bg, border, fg := githubLabelChipColors(p, item.Color)
					return style.Of(style.Background(bg), style.BorderColor(border), style.TextColor(fg))
				}),
			)
		}
	})
}

func githubAssociationBadgeText(assoc string, zh bool) string {
	switch strings.ToUpper(strings.TrimSpace(assoc)) {
	case "OWNER":
		if zh {
			return "所有者"
		}
		return "Owner"
	case "MEMBER":
		if zh {
			return "成员"
		}
		return "Member"
	case "COLLABORATOR":
		if zh {
			return "协作者"
		}
		return "Collaborator"
	case "CONTRIBUTOR":
		if zh {
			return "贡献者"
		}
		return "Contributor"
	case "FIRST_TIME_CONTRIBUTOR":
		if zh {
			return "首次贡献者"
		}
		return "First-time contributor"
	default:
		return ""
	}
}

func (s *desktop) githubRolePill(label func() string, accent bool) {
	ui.Text(label).Style(
		style.FontSize(10), style.FontWeight(560),
		style.Padding(1, 7), style.Radius(radiusPill),
		style.SingleLine(true), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			if accent {
				return style.Of(
					style.Background(p.Accent.Alpha(0.10)),
					style.BorderColor(p.Accent.Alpha(0.32)),
					style.TextColor(p.Accent),
				)
			}
			return style.Of(
				style.Background(style.Transparent),
				style.BorderColor(p.Border.Alpha(0.8)),
				style.TextColor(p.TextMuted),
			)
		}),
	)
}

func githubReactionEmoji(content string) string {
	switch strings.ToUpper(strings.TrimSpace(content)) {
	case "THUMBS_UP", "+1":
		return "👍"
	case "THUMBS_DOWN", "-1":
		return "👎"
	case "LAUGH":
		return "😄"
	case "HOORAY":
		return "🎉"
	case "CONFUSED":
		return "😕"
	case "HEART":
		return "❤️"
	case "ROCKET":
		return "🚀"
	case "EYES":
		return "👀"
	default:
		return ""
	}
}

func (s *desktop) githubReactionsRow(reactions []app.GitHubReaction) {
	if len(reactions) == 0 {
		return
	}
	var valid []struct {
		emoji string
		count int
	}
	for _, r := range reactions {
		if em := githubReactionEmoji(r.Content); em != "" && r.Count > 0 {
			valid = append(valid, struct {
				emoji string
				count int
			}{em, r.Count})
		}
	}
	if len(valid) == 0 {
		return
	}
	ui.Row().Style(style.Gap(5), style.Wrap(true), style.Align(style.Center), style.Padding(4, 0, 0, 0)).Children(func() {
		for _, item := range valid {
			it := item
			ui.Row().Style(
				style.Height(22), style.Padding(0, 8), style.Gap(4), style.Radius(radiusPill),
				style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(p.Surface.Alpha(0.7)), style.BorderColor(p.BorderSubtle.Alpha(0.85)))
				}),
			).Children(func() {
				ui.Text(it.emoji).Style(style.FontSize(11.5), style.SingleLine(true))
				ui.Text(fmt.Sprint(it.count)).Style(style.FontSize(10.5), style.FontWeight(560), style.FontFeatures("tnum"),
					style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
			})
		}
	})
}
