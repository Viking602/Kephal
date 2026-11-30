package ui

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"vortex/internal/app"
	"vortex/internal/browser"
	"vortex/internal/ipc"
)

func TestLocalHTMLRoutesToBrowser(t *testing.T) {
	s := demoDesktop()
	s.connected = true
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	s.ctx = ctx
	root := t.TempDir()
	s.snapshot.Threads[0].Worktree = root
	thread := s.snapshot.Threads[0]
	name := "报告 #1.HTML"
	if err := os.WriteFile(filepath.Join(root, name), []byte("<h1 id=overview>报告</h1>"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "report.css"), []byte("h1 { color: blue }"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "private.txt"), []byte("private"), 0600); err != nil {
		t.Fatal(err)
	}

	s.openFile(thread.ID, name)
	link := url.URL{Scheme: "file", Path: filepath.ToSlash(filepath.Join(root, name)), Fragment: "overview"}
	if !strings.HasPrefix(link.Path, "/") {
		link.Path = "/" + link.Path
	}
	s.openMarkdownLink(thread, link.String())
	panel := s.panel(thread.ID)
	if s.page != wsPageBrowser || !s.prefs.ShowWorkspace || panel.edit != nil || len(panel.browser.previewQueue) != 2 {
		t.Fatalf("page %d, shown %t, editor %v, queued previews %d", s.page, s.prefs.ShowWorkspace, panel.edit, len(panel.browser.previewQueue))
	}

	fileTarget := panel.browser.previewQueue[0].url
	target, err := url.Parse(panel.browser.previewQueue[1].url)
	if err != nil || target.Fragment != "overview" || !strings.HasSuffix(target.Path, name) {
		t.Fatalf("unexpected preview URL %v (%v)", target, err)
	}
	check := func(address string, wantStatus int, wantType, wantBody string) {
		t.Helper()
		res, err := http.Get(address)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		body, err := io.ReadAll(res.Body)
		if err != nil {
			t.Fatal(err)
		}
		if res.StatusCode != wantStatus || !strings.HasPrefix(res.Header.Get("Content-Type"), wantType) || !strings.Contains(string(body), wantBody) {
			t.Fatalf("GET %s: %d %s %q", address, res.StatusCode, res.Header.Get("Content-Type"), body)
		}
	}
	check(target.String(), http.StatusOK, "text/html", "<h1")
	check(target.ResolveReference(&url.URL{Path: "report.css"}).String(), http.StatusOK, "text/css", "color: blue")
	check(target.ResolveReference(&url.URL{Path: "private.txt"}).String(), http.StatusNotFound, "", "")
	check(target.ResolveReference(&url.URL{Path: "/report.css"}).String(), http.StatusNotFound, "", "")

	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	s.client = ipc.Client{DataDir: dir}
	opened := make(chan app.BrowserOpenParams, 2)
	go func() {
		_ = ipc.Serve(ctx, listener, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method == "browser.open" {
				var params app.BrowserOpenParams
				if err := json.Unmarshal(req.Params, &params); err != nil {
					return nil, err
				}
				opened <- params
			}
			return app.BrowserStateResponse{Engine: browser.ConnectInfo{Status: browser.EngineReady}}, nil
		})
	}()
	posted := make(chan func(), 8)
	panel.browser.postOverride = func(fn func()) { posted <- fn }
	s.refreshBrowserState(thread.ID, &panel.browser)
	select {
	case fn := <-posted:
		fn()
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for browser engine status")
	}
	want := map[string]bool{fileTarget: true, target.String(): true}
	for range 2 {
		select {
		case params := <-opened:
			if params.ThreadID != thread.ID || !want[params.URL] {
				t.Fatalf("unexpected browser.open parameters: %+v", params)
			}
			delete(want, params.URL)
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for HTML to open in the browser")
		}
	}
	if len(want) != 0 || len(panel.browser.previewQueue) != 0 {
		t.Fatal("the queued HTML link was not opened")
	}
}
