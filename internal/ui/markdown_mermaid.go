package ui

import (
	"bytes"
	"compress/gzip"
	"context"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync"
	"time"

	"github.com/chromedp/cdproto/runtime"
	"github.com/chromedp/chromedp"
	"github.com/egoist/mygo/ui"
	mmd "github.com/egoist/mygo/kephalimage/markdown"
	"kephal/internal/workspace/webcheck"
)

// The gzip contains dist/mermaid.min.js from the mermaid@12.4.0 npm package.
//
//go:embed mermaid/mermaid-12.4.0.min.js.gz
var mermaidBundle []byte

var mermaidScript = sync.OnceValues(func() (string, error) {
	reader, err := gzip.NewReader(bytes.NewReader(mermaidBundle))
	if err != nil {
		return "", err
	}
	defer reader.Close()
	script, err := io.ReadAll(reader)
	return string(script), err
})

var mermaidWorkers = make(chan struct{}, 2)

const maxMermaidSource = 50_000

type mermaidPreview struct {
	source string
	dark   bool
	result chan *ui.Bitmap
	image  *ui.Bitmap
	failed bool
}

func (s *desktop) markdownMermaid(c *ui.Context, block *mmd.CodeBlockView, source string, dark bool) bool {
	if block.Open || s.ctx == nil || len(source) > maxMermaidSource || strings.TrimSpace(source) == "" {
		return false
	}
	if !strings.EqualFold(block.Language, "mermaid") {
		header, _, _ := strings.Cut(strings.TrimSpace(source), "\n")
		if block.Info != "" || strings.TrimSpace(header) != "erDiagram" {
			return false
		}
	}
	preview := ui.Column(c.Key("mermaid-preview")).AlignSelf(ui.Stretch).MinWidth(0)
	state := ui.Local(preview, "diagram", func() mermaidPreview { return mermaidPreview{} })
	if state.source != source || state.dark != dark {
		*state = mermaidPreview{source: source, dark: dark}
	}
	if state.result != nil {
		select {
		case state.image = <-state.result:
			state.failed = state.image == nil
			state.result = nil
		default:
		}
	}
	if state.failed {
		return false
	}
	if state.image == nil {
		if state.result == nil {
			select {
			case mermaidWorkers <- struct{}{}:
				result := make(chan *ui.Bitmap, 1)
				state.result = result
				parent := s.ctx
				go func() {
					image, _ := renderMermaid(parent, source, dark)
					<-mermaidWorkers
					result <- image
					s.post(func() {})
				}()
			default:
				c.After(150 * time.Millisecond)
			}
		}
		preview.Children(func() {
			ui.Text(c, s.tr("Rendering diagram…")).FontSize(12)
		})
		return true
	}
	width, height := state.image.Size()
	preview.Children(func() {
		ui.ScrollHorizontal(c.Key("diagram-scroll")).AlignSelf(ui.Stretch).MinWidth(0).Padding(0, 0, scrollbarCompactGutter, 0).Children(func() {
			ui.Image(c, state.image).Size(float32(width), float32(height)).Shrink(0).Label("Mermaid diagram")
		})
	})
	return true
}

func renderMermaid(parent context.Context, source string, dark bool) (*ui.Bitmap, error) {
	executable, err := webcheck.FindChrome()
	if err != nil {
		return nil, err
	}
	script, err := mermaidScript()
	if err != nil {
		return nil, err
	}
	allocator, release := chromedp.NewExecAllocator(parent,
		append(chromedp.DefaultExecAllocatorOptions[:], chromedp.ExecPath(executable))...)
	defer release()
	browser, closeBrowser := chromedp.NewContext(allocator)
	defer closeBrowser()
	ctx, cancel := context.WithTimeout(browser, 15*time.Second)
	defer cancel()

	theme := "default"
	background := "#fff"
	if dark {
		theme = "dark"
		background = "#17191d"
	}
	// Use an isolated page with no network access. CDP evaluates the bundled
	// renderer directly, while the page CSP blocks scripts from diagram markup.
	document := `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy"
content="default-src 'none'; style-src 'unsafe-inline'">
<body style="margin:0"><div id="diagram" style="display:inline-block;padding:12px;background:` + background + `"></div>`
	documentURL := "data:text/html;base64," + base64.StdEncoding.EncodeToString([]byte(document))
	input, err := json.Marshal(source)
	if err != nil {
		return nil, err
	}
	render := `(async () => {
		mermaid.initialize({
			startOnLoad: false, securityLevel: "strict", theme: "` + theme + `",
			suppressErrorRendering: true, er: { useMaxWidth: false }
		});
		const { svg } = await mermaid.render("mermaid-svg", ` + string(input) + `);
		const container = document.querySelector("#diagram");
		container.innerHTML = svg;
		await document.fonts.ready;
		const { width, height } = container.getBoundingClientRect();
		return width <= 6000 && height <= 6000 && width * height <= 12000000;
	})()`

	var screenshot []byte
	var fits bool
	err = chromedp.Run(ctx, chromedp.Navigate(documentURL), chromedp.Evaluate(script, nil),
		chromedp.Evaluate(render, &fits, func(p *runtime.EvaluateParams) *runtime.EvaluateParams {
			return p.WithAwaitPromise(true)
		}),
		chromedp.ActionFunc(func(ctx context.Context) error {
			if !fits {
				return errors.New("Mermaid diagram exceeds preview size")
			}
			return chromedp.Screenshot("#diagram", &screenshot, chromedp.ByQuery).Do(ctx)
		}))
	if err != nil {
		return nil, err
	}
	return ui.DecodeBitmap(screenshot)
}
