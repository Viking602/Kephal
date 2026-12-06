package ui

import (
	"context"
	"crypto/rand"
	"fmt"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"kephal/internal/browser"
	"kephal/internal/browser/policy"
)

func isLocalWebDocument(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".html", ".htm", ".xhtml":
		return true
	default:
		return false
	}
}

// Each document gets its own loopback origin. Only the selected document and
// static web assets within its preview root are served.
func serveLocalWebDocument(ctx context.Context, filename, root, fragment string) (string, func(), error) {
	rel, err := filepath.Rel(root, filename)
	if err != nil {
		return "", nil, err
	}
	rel = filepath.ToSlash(rel)
	root, err = filepath.EvalSymlinks(root)
	if err != nil {
		return "", nil, err
	}
	verified, err := policy.VerifyWorkspacePath(root, rel)
	if err != nil {
		return "", nil, err
	}
	info, err := os.Stat(verified)
	if err != nil {
		return "", nil, err
	}
	if !info.Mode().IsRegular() {
		return "", nil, fmt.Errorf("%s is not a regular file", filename)
	}
	files, err := os.OpenRoot(root)
	if err != nil {
		return "", nil, err
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		files.Close()
		return "", nil, err
	}
	host := listener.Addr().String()
	prefix := "/" + rand.Text() + "/"
	server := &http.Server{
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       30 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Host != host || !strings.HasPrefix(r.URL.Path, prefix) ||
				(r.Method != http.MethodGet && r.Method != http.MethodHead) {
				http.NotFound(w, r)
				return
			}
			name := strings.TrimPrefix(r.URL.Path, prefix)
			ext := strings.ToLower(path.Ext(name))
			contentType := mime.TypeByExtension(ext)
			if name == rel {
				contentType = "text/html; charset=utf-8"
				if ext == ".xhtml" {
					contentType = "application/xhtml+xml"
				}
			} else {
				switch ext {
				case ".css", ".js", ".mjs", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".ico", ".svg", ".avif", ".woff", ".woff2", ".ttf", ".otf":
				default:
					http.NotFound(w, r)
					return
				}
			}
			resolved, err := policy.VerifyWorkspacePath(root, name)
			if err != nil {
				http.NotFound(w, r)
				return
			}
			safeName, err := filepath.Rel(root, resolved)
			if err != nil || strings.HasPrefix(safeName, ".."+string(filepath.Separator)) {
				http.NotFound(w, r)
				return
			}
			for _, part := range strings.Split(filepath.ToSlash(safeName), "/") {
				if strings.HasPrefix(part, ".") {
					http.NotFound(w, r)
					return
				}
			}
			file, err := files.Open(safeName)
			if err != nil {
				http.NotFound(w, r)
				return
			}
			defer file.Close()
			stat, err := file.Stat()
			if err != nil || !stat.Mode().IsRegular() {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", contentType)
			w.Header().Set("X-Content-Type-Options", "nosniff")
			w.Header().Set("Referrer-Policy", "no-referrer")
			w.Header().Set("Cache-Control", "no-store")
			// A sandboxed document has an opaque origin, including for JS modules.
			w.Header().Set("Access-Control-Allow-Origin", "null")
			w.Header().Set("Content-Security-Policy", "sandbox allow-scripts; default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; object-src 'none'; frame-ancestors 'none'")
			http.ServeContent(w, r, stat.Name(), stat.ModTime(), file)
		}),
	}
	stop := context.AfterFunc(ctx, func() { _ = server.Close() })
	go func() {
		defer stop()
		defer files.Close()
		_ = server.Serve(listener)
	}()
	target := url.URL{Scheme: "http", Host: host, Path: prefix + rel, Fragment: fragment}
	return target.String(), func() { _ = server.Close() }, nil
}

func (s *desktop) openLocalWebDocument(threadID, filename, root, fragment string) {
	if !s.connected || s.ctx == nil || threadID == "" || !filepath.IsAbs(filename) {
		s.pushErrorToast(s.tr("Could not open file"))
		return
	}
	if s.win != nil {
		s.prefs.ShowWorkspace = true
		s.openWorkspacePage(wsPageBrowser)
		go func() {
			target, closePreview, err := serveLocalWebDocument(s.ctx, filename, root, fragment)
			if !s.post(func() {
				if err != nil {
					s.pushErrorToast(fmt.Sprintf("%s: %v", s.tr("Could not open file"), err))
					return
				}
				v := &s.panel(threadID).browser
				v.previewQueue = append(v.previewQueue, localWebPreview{target, func() { go closePreview() }})
				s.openReadyLocalPreviews(threadID, v)
			}) && closePreview != nil {
				closePreview()
			}
		}()
		return
	}
	target, closePreview, err := serveLocalWebDocument(s.ctx, filename, root, fragment)
	if err != nil {
		s.pushErrorToast(fmt.Sprintf("%s: %v", s.tr("Could not open file"), err))
		return
	}
	v := &s.panel(threadID).browser
	v.previewQueue = append(v.previewQueue, localWebPreview{target, closePreview})
	s.prefs.ShowWorkspace = true
	s.openWorkspacePage(wsPageBrowser)
	s.openReadyLocalPreviews(threadID, v)
}

type localWebPreview struct {
	url   string
	close func()
}

func (s *desktop) openReadyLocalPreviews(threadID string, v *browserView) {
	if v.engine.Status != browser.EngineReady || len(v.previewQueue) == 0 {
		return
	}
	for _, preview := range v.previewQueue {
		s.openBrowserTabWithPreview(threadID, v, preview.url, false, preview.close)
	}
	v.previewQueue = nil
}
