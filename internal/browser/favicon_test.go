package browser

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"strings"
	"testing"

	ico "github.com/sergeymakinen/go-ico"
)

func TestFaviconDiscoveryUsesDeclaredIconThenRootFallback(t *testing.T) {
	const page = "https://example.test/docs/start"
	const cdn = "https://assets.example.test/brand.svg"
	for _, tt := range []struct {
		name     string
		fallback bool
		cached   bool
		requests int
	}{
		{"cross-origin SVG", false, false, 1},
		{"root ICO fallback", true, false, 2},
		{"cached SVG with restricted connect source", false, true, 1},
	} {
		t.Run(tt.name, func(t *testing.T) {
			img := image.NewRGBA(image.Rect(0, 0, 64, 64))
			img.Set(0, 0, color.Opaque)
			var icoBytes bytes.Buffer
			if err := ico.Encode(&icoBytes, img); err != nil {
				t.Fatal(err)
			}
			var requests, closed []string
			const svg = `<svg viewBox="0 0 16 16"><rect width="16" height="16"/></svg>`
			call := func(_ context.Context, method string, params map[string]any) (json.RawMessage, error) {
				switch method {
				case "Page.getFrameTree":
					return json.RawMessage(`{"frameTree":{"frame":{"id":"main","url":"` + page + `"}}}`), nil
				case "Page.createIsolatedWorld":
					return json.RawMessage(`{"executionContextId":42}`), nil
				case "Page.enable":
					return json.RawMessage(`{}`), nil
				case "Runtime.evaluate":
					if params["awaitPromise"] == true {
						return json.Marshal(map[string]any{"result": map[string]any{"value": tt.cached}})
					}
					return json.RawMessage(`{"result":{"value":["file:///icon.png","` + cdn + `"]}}`), nil
				case "Network.loadNetworkResource":
					request := params["url"].(string)
					requests = append(requests, request)
					hasCredentials := params["options"].(map[string]any)["includeCredentials"]
					if hasCredentials != (request != cdn) {
						t.Fatalf("unexpected credential mode for %s", request)
					}
					if request == cdn {
						if tt.fallback || tt.cached {
							return json.RawMessage(`{"resource":{"success":false}}`), nil
						}
						return json.RawMessage(`{"resource":{"success":true,"stream":"vector"}}`), nil
					}
					return json.RawMessage(`{"resource":{"success":true,"stream":"ico"}}`), nil
				case "IO.read":
					if params["handle"] == "vector" {
						return json.Marshal(map[string]any{"data": svg, "eof": true})
					}
					return json.Marshal(map[string]any{"data": base64.StdEncoding.EncodeToString(icoBytes.Bytes()), "base64Encoded": true, "eof": true})
				case "IO.close":
					closed = append(closed, params["handle"].(string))
					return json.RawMessage(`{}`), nil
				case "Page.getResourceContent":
					if !tt.cached || params["url"] != cdn {
						t.Fatalf("unexpected cached image lookup %v", params)
					}
					return json.Marshal(map[string]any{"content": svg})
				}
				t.Fatalf("unexpected CDP method %s", method)
				return nil, nil
			}
			got := discoverFavicon(context.Background(), page, call)
			wantClosed := 1
			if tt.cached {
				wantClosed = 0
			}
			if len(closed) != wantClosed || len(requests) != tt.requests || requests[0] != cdn {
				t.Fatalf("favicon requests %v, streams closed %v", requests, closed)
			}
			if !tt.fallback {
				if !strings.HasPrefix(got, "data:image/svg+xml;base64,") {
					t.Fatalf("expected SVG favicon, got %q", got)
				}
				return
			}
			if requests[1] != "https://example.test/favicon.ico" || !strings.HasPrefix(got, "data:image/png;base64,") {
				t.Fatalf("expected normalized root favicon, got %q from %v", got, requests)
			}
			cfg, err := png.DecodeConfig(bytes.NewReader(decodeFaviconURL(got)))
			if err != nil || cfg.Width != 32 || cfg.Height != 32 {
				t.Fatalf("expected 32×32 tab icon, got %+v, %v", cfg, err)
			}
		})
	}
}

func TestFaviconClearedOnDocumentChange(t *testing.T) {
	m := &Manager{}
	tab := &TabRecord{Snapshot: TabSnapshot{URL: "https://example.test", Document: 2}}
	tab.favicon = tabFavicon{page: faviconPage{url: tab.Snapshot.URL, document: 2}, data: "loaded", tried: true}
	m.syncFaviconLocked(tab)
	if tab.Snapshot.Favicon != "loaded" {
		t.Fatal("icon did not survive an update in the same document")
	}
	tab.Snapshot.URL += "?session=1#section"
	m.syncFaviconLocked(tab)
	if tab.Snapshot.Favicon != "loaded" {
		t.Fatal("query and anchor changes should keep the current icon")
	}
	tab.Snapshot.Document++
	m.syncFaviconLocked(tab)
	if tab.Snapshot.Favicon != "" || tab.favicon.tried {
		t.Fatal("a newly navigated document inherited the old icon")
	}
}
