package browser

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"encoding/xml"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	"image/png"
	"net/url"
	"slices"
	"strings"
	"time"

	_ "github.com/sergeymakinen/go-ico"
	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

const maxFaviconBytes = 256 << 10
const iconDiscovery = `(() => {
  const links = Array.from(document.querySelectorAll('link[rel]'))
    .filter(link => link.getAttribute('href') && (!link.media || matchMedia(link.media).matches));
  const current = links.filter(link => link.rel.toLowerCase().split(/\s+/).includes('icon')).reverse();
  const touch = links.filter(link => link.rel.toLowerCase() === 'apple-touch-icon').reverse();
  return [...new Set([...current, ...touch].map(link => link.href)
    .filter(href => href.length <= 350000))].slice(0, 4);
})()`

type faviconPage struct {
	conn     *SidecarConn
	url      string
	document uint64
}

func (p faviconPage) sameDocumentAddress(next faviconPage) bool {
	if p.conn != next.conn || p.document == 0 || p.document != next.document {
		return false
	}
	oldURL, newURL := faviconHTTPURL(p.url), faviconHTTPURL(next.url)
	return oldURL != nil && newURL != nil && oldURL.Scheme == newURL.Scheme &&
		strings.EqualFold(oldURL.Host, newURL.Host) && oldURL.EscapedPath() == newURL.EscapedPath()
}

type tabFavicon struct {
	page     faviconPage
	data     string
	tried    bool
	inFlight bool
}

func (m *Manager) syncFaviconLocked(tab *TabRecord) {
	snap := &tab.Snapshot
	page := faviconPage{m.conn, snap.URL, snap.Document}
	fav := &tab.favicon
	if fav.page != page {
		// A same-document query or anchor update can trigger a new status
		// event while the tab's existing icon is still valid.
		if !fav.page.sameDocumentAddress(page) {
			fav.data = ""
		}
		fav.page, fav.tried = page, false
	}
	snap.Favicon = fav.data
	if page.conn == nil || fav.tried || fav.inFlight || snap.Loading || snap.LoadError != "" ||
		faviconHTTPURL(snap.URL) == nil || tab.Residency.Phase == PhaseHibernated || tab.Residency.Phase == PhaseWaking {
		return
	}
	fav.tried, fav.inFlight = true, true
	go m.fetchFavicon(tab, snap.TabID, page)
}

func (m *Manager) fetchFavicon(tab *TabRecord, id uint64, page faviconPage) {
	select {
	case m.faviconSlots <- struct{}{}:
	case <-m.ctx.Done():
		return
	}
	m.mu.RLock()
	current := m.tabs[id] == tab && tab.favicon.page == page
	m.mu.RUnlock()
	var data string
	if current {
		ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		data = discoverFavicon(ctx, page.url, func(ctx context.Context, method string, params map[string]any) (json.RawMessage, error) {
			return m.sendCDP(ctx, page.conn, id, method, params)
		})
		cancel()
	}
	<-m.faviconSlots

	m.mu.Lock()
	changed := false
	if m.tabs[id] == tab {
		tab.favicon.inFlight = false
		if tab.favicon.page == page && m.conn == page.conn && data != "" {
			tab.favicon.data, tab.Snapshot.Favicon = data, data
			changed = true
		}
		m.syncFaviconLocked(tab)
	}
	m.mu.Unlock()
	if changed {
		m.notify()
	}
}

type faviconCDP func(context.Context, string, map[string]any) (json.RawMessage, error)

func discoverFavicon(ctx context.Context, pageURL string, call faviconCDP) string {
	page := faviconHTTPURL(pageURL)
	if page == nil {
		return ""
	}
	raw, err := call(ctx, "Page.getFrameTree", nil)
	var tree struct {
		FrameTree struct {
			Frame struct{ ID, URL string }
		}
	}
	if err != nil || json.Unmarshal(raw, &tree) != nil {
		return ""
	}
	frame := tree.FrameTree.Frame
	actual := faviconHTTPURL(frame.URL)
	if frame.ID == "" || actual == nil {
		return ""
	}
	actual.Fragment, page.Fragment = "", ""
	if actual.String() != page.String() {
		return ""
	}
	raw, err = call(ctx, "Page.createIsolatedWorld", map[string]any{"frameId": frame.ID, "worldName": "kephal-favicon"})
	var world struct{ ExecutionContextID int }
	if err != nil || json.Unmarshal(raw, &world) != nil || world.ExecutionContextID == 0 {
		return ""
	}
	raw, err = call(ctx, "Runtime.evaluate", map[string]any{
		"contextId": world.ExecutionContextID, "expression": iconDiscovery, "returnByValue": true,
	})
	var evaluation struct{ Result struct{ Value []string } }
	if err != nil || json.Unmarshal(raw, &evaluation) != nil {
		return ""
	}
	candidates := evaluation.Result.Value
	fallback := page.ResolveReference(&url.URL{Path: "/favicon.ico"}).String()
	if !slices.Contains(candidates, fallback) {
		candidates = append(candidates, fallback)
	}
	for _, candidate := range candidates {
		if ctx.Err() != nil {
			break
		}
		var data []byte
		if strings.HasPrefix(candidate, "data:image/") {
			data = decodeFaviconURL(candidate)
		} else if icon := faviconHTTPURL(candidate); icon != nil {
			data = readFaviconResource(ctx, call, frame.ID, icon, page.Scheme == icon.Scheme && strings.EqualFold(page.Host, icon.Host))
			if data == nil && ctx.Err() == nil {
				data = readCachedFavicon(ctx, call, frame.ID, world.ExecutionContextID, icon.String())
			}
		}
		if icon := normalizeFavicon(data); icon != "" {
			return icon
		}
	}
	return ""
}

func faviconHTTPURL(raw string) *url.URL {
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" || u.User != nil || (u.Scheme != "http" && u.Scheme != "https") {
		return nil
	}
	return u
}

func decodeFaviconURL(raw string) []byte {
	meta, body, ok := strings.Cut(raw, ",")
	if !ok || len(body) > maxFaviconBytes*2 {
		return nil
	}
	if strings.HasSuffix(meta, ";base64") {
		data, err := base64.StdEncoding.DecodeString(body)
		if err == nil {
			return data
		}
		return nil
	}
	value, err := url.PathUnescape(body)
	if err != nil {
		return nil
	}
	return []byte(value)
}

func readFaviconResource(ctx context.Context, call faviconCDP, frameID string, icon *url.URL, sameOrigin bool) []byte {
	raw, err := call(ctx, "Network.loadNetworkResource", map[string]any{
		"frameId": frameID, "url": icon.String(),
		"options": map[string]any{"disableCache": false, "includeCredentials": sameOrigin},
	})
	var result struct {
		Resource struct {
			Success bool
			Stream  string
		}
	}
	if err != nil || json.Unmarshal(raw, &result) != nil || result.Resource.Stream == "" {
		return nil
	}
	handle := result.Resource.Stream
	defer func() {
		closeCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), time.Second)
		defer cancel()
		_, _ = call(closeCtx, "IO.close", map[string]any{"handle": handle})
	}()
	if !result.Resource.Success {
		return nil
	}
	var data []byte
	for len(data) <= maxFaviconBytes {
		raw, err = call(ctx, "IO.read", map[string]any{"handle": handle, "size": min(32<<10, maxFaviconBytes+1-len(data))})
		var chunk struct {
			Base64Encoded bool
			Data          string
			EOF           bool
		}
		if err != nil || json.Unmarshal(raw, &chunk) != nil {
			return nil
		}
		part := []byte(chunk.Data)
		if chunk.Base64Encoded {
			part, err = base64.StdEncoding.DecodeString(chunk.Data)
			if err != nil {
				return nil
			}
		}
		data = append(data, part...)
		if chunk.EOF {
			return data
		}
		if len(part) == 0 {
			return nil
		}
	}
	return nil
}

// Some pages allow cross-origin images through img-src while restricting
// DevTools' network reader through connect-src. Load those through the
// document's own image loader and read the resulting browser resource.
func readCachedFavicon(ctx context.Context, call faviconCDP, frameID string, world int, icon string) []byte {
	if _, err := call(ctx, "Page.enable", nil); err != nil {
		return nil
	}
	source, _ := json.Marshal(icon)
	expr := `new Promise(resolve => {
	  const image = new Image();
	  const timeout = setTimeout(() => { image.removeAttribute('src'); resolve(false); }, 1500);
	  image.onload = () => { clearTimeout(timeout); resolve(true); };
	  image.onerror = () => { clearTimeout(timeout); resolve(false); };
	  image.src = ` + string(source) + `;
	})`
	raw, err := call(ctx, "Runtime.evaluate", map[string]any{
		"contextId": world, "expression": expr, "returnByValue": true, "awaitPromise": true,
	})
	var loaded struct{ Result struct{ Value bool } }
	if err != nil || json.Unmarshal(raw, &loaded) != nil || !loaded.Result.Value {
		return nil
	}
	raw, err = call(ctx, "Page.getResourceContent", map[string]any{"frameId": frameID, "url": icon})
	var resource struct {
		Content       string
		Base64Encoded bool
	}
	if err != nil || json.Unmarshal(raw, &resource) != nil || len(resource.Content) > base64.StdEncoding.EncodedLen(maxFaviconBytes) {
		return nil
	}
	if resource.Base64Encoded {
		data, err := base64.StdEncoding.DecodeString(resource.Content)
		if err == nil {
			return data
		}
		return nil
	}
	return []byte(resource.Content)
}

func normalizeFavicon(data []byte) string {
	if len(data) == 0 || len(data) > maxFaviconBytes {
		return ""
	}
	config, _, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		// Preserve vector favicons for the desktop client, with a bounded document size.
		if len(data) <= 32<<10 {
			d := xml.NewDecoder(bytes.NewReader(data))
			for {
				tok, err := d.Token()
				if err != nil {
					break
				}
				if root, ok := tok.(xml.StartElement); ok {
					if root.Name.Local == "svg" {
						return "data:image/svg+xml;base64," + base64.StdEncoding.EncodeToString(data)
					}
					break
				}
			}
		}
		return ""
	}
	if config.Width < 1 || config.Height < 1 || config.Width > 512 || config.Height > 512 {
		return ""
	}
	img, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return ""
	}
	const side = 32
	w, h := img.Bounds().Dx(), img.Bounds().Dy()
	if w > side || h > side {
		scaled := image.NewRGBA(image.Rect(0, 0, max(w*side/max(w, h), 1), max(h*side/max(w, h), 1)))
		draw.ApproxBiLinear.Scale(scaled, scaled.Bounds(), img, img.Bounds(), draw.Src, nil)
		img = scaled
	}
	var out bytes.Buffer
	if png.Encode(&out, img) != nil {
		return ""
	}
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(out.Bytes())
}
