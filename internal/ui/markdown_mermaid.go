package ui

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/chromedp/cdproto/emulation"
	"github.com/chromedp/cdproto/page"
	cdpruntime "github.com/chromedp/cdproto/runtime"
	"github.com/chromedp/chromedp"
	mmd "github.com/egoist/mygo/kephalimage/markdown"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/platform"
	"kephal/internal/ui/kubai"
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

const (
	maxMermaidSource       = 50_000
	mermaidIdleShutdown    = 90 * time.Second
	mermaidRenderTimeout   = 15 * time.Second
	mermaidStreamThrottle  = 180 * time.Millisecond
	mermaidCacheCapacity   = 48
	mermaidInlineMaxHeight = float32(560)
)

type mermaidRenderResult struct {
	Image     *ui.Bitmap
	CSSWidth  float32
	CSSHeight float32
	PNGBytes  []byte
}

type mermaidRenderOutcome struct {
	source    string
	dark      bool
	streaming bool
	res       mermaidRenderResult
	err       error
}

type mermaidCardOptions struct {
	Key          string
	Tokens       *ltheme.Tokens
	Spring       bool
	CodeFont     string
	CodeSize     float32
	ReduceMotion bool
	Full         bool
}

type mermaidPreview struct {
	dark            bool
	showSource      bool
	copiedAt        time.Time
	image           *ui.Bitmap
	cssW            float32
	cssH            float32
	pngBytes        []byte
	renderedSource  string
	requestedSource string
	inFlight        bool
	result          chan mermaidRenderOutcome
	lastDispatch    time.Time
	finalFailed     bool
	finalErr        string
}

type mermaidCacheKey struct {
	hash [32]byte
	dark bool
}

type mermaidCacheEntry struct {
	res      mermaidRenderResult
	lastUsed time.Time
}

var (
	mermaidCacheMu sync.Mutex
	mermaidCache   = map[mermaidCacheKey]mermaidCacheEntry{}

	mermaidRenderFnMu sync.RWMutex
	mermaidRenderFn   func(context.Context, string, bool) (mermaidRenderResult, error)

	defaultMermaidEngine = &mermaidWarmEngine{}
)

func getMermaidRenderFn() (func(context.Context, string, bool) (mermaidRenderResult, error), bool) {
	mermaidRenderFnMu.RLock()
	fn := mermaidRenderFn
	mermaidRenderFnMu.RUnlock()
	if fn != nil {
		return fn, true
	}
	return renderMermaidHiDPI, false
}

func mermaidCacheGet(source string, dark bool) (mermaidRenderResult, bool) {
	key := mermaidCacheKey{hash: sha256.Sum256([]byte(source)), dark: dark}
	mermaidCacheMu.Lock()
	defer mermaidCacheMu.Unlock()
	entry, ok := mermaidCache[key]
	if !ok || entry.res.Image == nil {
		return mermaidRenderResult{}, false
	}
	entry.lastUsed = time.Now()
	mermaidCache[key] = entry
	return entry.res, true
}

func mermaidCachePut(source string, dark bool, res mermaidRenderResult) {
	if res.Image == nil {
		return
	}
	key := mermaidCacheKey{hash: sha256.Sum256([]byte(source)), dark: dark}
	now := time.Now()
	mermaidCacheMu.Lock()
	defer mermaidCacheMu.Unlock()
	if len(mermaidCache) >= mermaidCacheCapacity {
		var oldestKey mermaidCacheKey
		var oldestAt time.Time
		first := true
		for k, v := range mermaidCache {
			if first || v.lastUsed.Before(oldestAt) {
				oldestKey = k
				oldestAt = v.lastUsed
				first = false
			}
		}
		if !first {
			delete(mermaidCache, oldestKey)
		}
	}
	mermaidCache[key] = mermaidCacheEntry{res: res, lastUsed: now}
}

func clearMermaidCache() {
	mermaidCacheMu.Lock()
	clear(mermaidCache)
	mermaidCacheMu.Unlock()
}

// isMermaidCodeBlock identifies explicit ```mermaid blocks (including while still
// streaming open) as well as bare erDiagram blocks for backward compatibility.
func isMermaidCodeBlock(block *mmd.CodeBlockView, source string) bool {
	if block == nil {
		return false
	}
	if strings.EqualFold(strings.TrimSpace(block.Language), "mermaid") {
		return true
	}
	if strings.TrimSpace(block.Info) != "" {
		return false
	}
	header, _, _ := strings.Cut(strings.TrimSpace(source), "\n")
	return strings.TrimSpace(header) == "erDiagram"
}

// detectMermaidKind parses the diagram header line (skipping optional YAML
// frontmatter and %% comments) and returns a canonical kind plus its i18n title key.
func detectMermaidKind(raw string) (kind string, titleKey string) {
	src := strings.ReplaceAll(raw, "\r\n", "\n")
	lines := strings.Split(src, "\n")
	i := skipMermaidPreamble(lines)
	if i < 0 || i >= len(lines) {
		return "", "Diagram"
	}
	head := strings.TrimSpace(lines[i])
	if head == "" {
		return "", "Diagram"
	}
	tok := head
	if sp := strings.IndexAny(head, " \t{("); sp > 0 {
		tok = head[:sp]
	}
	switch strings.ToLower(tok) {
	case "flowchart", "flowchart-v2", "flowchart-elk", "graph":
		return "flowchart", "Flowchart"
	case "sequencediagram":
		return "sequence", "Sequence diagram"
	case "statediagram", "statediagram-v2":
		return "state", "State diagram"
	case "classdiagram", "classdiagram-v2":
		return "class", "Class diagram"
	case "erdiagram":
		return "er", "ER diagram"
	case "gantt":
		return "gantt", "Gantt chart"
	case "pie":
		return "pie", "Pie chart"
	case "mindmap":
		return "mindmap", "Mind map"
	case "timeline":
		return "timeline", "Timeline"
	case "gitgraph":
		return "gitgraph", "Git graph"
	case "journey":
		return "journey", "User journey"
	case "quadrantchart":
		return "quadrant", "Quadrant chart"
	case "xychart-beta", "xychart":
		return "xychart", "Chart"
	case "requirementdiagram":
		return "requirement", "Requirement diagram"
	case "c4context", "c4container", "c4component", "c4dynamic", "c4deployment":
		return "c4", "C4 diagram"
	case "block-beta", "block":
		return "block", "Block diagram"
	case "architecture-beta", "architecture":
		return "architecture", "Architecture diagram"
	case "kanban":
		return "kanban", "Kanban"
	case "packet-beta", "packet":
		return "packet", "Packet diagram"
	case "sankey-beta", "sankey":
		return "sankey", "Sankey diagram"
	default:
		return strings.ToLower(tok), "Diagram"
	}
}

// skipMermaidPreamble returns the index of the first diagram header line,
// or -1 if frontmatter or a %%{ directive is still unclosed.
func skipMermaidPreamble(lines []string) int {
	i := 0
	for i < len(lines) && strings.TrimSpace(lines[i]) == "" {
		i++
	}
	if i >= len(lines) {
		return len(lines)
	}
	// Optional YAML frontmatter: --- ... ---
	if strings.TrimSpace(lines[i]) == "---" {
		i++
		closed := false
		for i < len(lines) {
			if strings.TrimSpace(lines[i]) == "---" {
				closed = true
				i++
				break
			}
			i++
		}
		if !closed {
			return -1
		}
	}
	// Skip blank lines, %% comments, and %%{...}%% init directives.
	inDirective := false
	for i < len(lines) {
		t := strings.TrimSpace(lines[i])
		if inDirective {
			if strings.Contains(t, "}%%") {
				inDirective = false
			}
			i++
			continue
		}
		if t == "" {
			i++
			continue
		}
		if strings.HasPrefix(t, "%%{") {
			if !strings.Contains(t, "}%%") {
				inDirective = true
			}
			i++
			continue
		}
		if strings.HasPrefix(t, "%%") {
			i++
			continue
		}
		break
	}
	if inDirective {
		return -1
	}
	return i
}

// healPartialMermaid converts an in-progress streaming Mermaid source prefix into
// a syntactically closed, incrementally drawable diagram. It strips any
// unterminated trailing line, drops dangling operators or empty trailing block
// openers, and auto-closes open subgraphs / sequence blocks / brace blocks.
func healPartialMermaid(raw string) (string, bool) {
	src := strings.ReplaceAll(raw, "\r\n", "\n")
	// While streaming, only consume complete newline-terminated lines so half-typed
	// tokens (e.g. `GUI["kephal` or `A --`) never cause flicker or syntax churn.
	if !strings.HasSuffix(src, "\n") {
		lastNL := strings.LastIndexByte(src, '\n')
		if lastNL < 0 {
			return "", false
		}
		src = src[:lastNL+1]
	}
	allLines := strings.Split(strings.TrimSuffix(src, "\n"), "\n")
	headIdx := skipMermaidPreamble(allLines)
	if headIdx < 0 || headIdx >= len(allLines) {
		return "", false
	}

	headerLine := strings.TrimSpace(allLines[headIdx])
	if headerLine == "" || hasUnclosedQuote(headerLine) {
		return "", false
	}
	kind, _ := detectMermaidKind(strings.Join(allLines[:headIdx+1], "\n"))
	if kind == "" {
		return "", false
	}
	// For flowchart/graph, wait if the header is a bare incomplete keyword without
	// valid direction? Actually `flowchart TB` or `flowchart` are both valid once
	// body lines arrive; only guard against unclosed directives inside body.
	prefixLines := allLines[:headIdx+1]
	bodyLines := append([]string(nil), allLines[headIdx+1:]...)

	// Trim trailing incomplete lines (unclosed quotes, dangling arrows, bare keywords).
	for len(bodyLines) > 0 {
		t := strings.TrimSpace(bodyLines[len(bodyLines)-1])
		if t == "" || strings.HasPrefix(t, "%%") {
			if strings.HasPrefix(t, "%%{") && !strings.Contains(t, "}%%") {
				bodyLines = bodyLines[:len(bodyLines)-1]
				continue
			}
			bodyLines = bodyLines[:len(bodyLines)-1]
			continue
		}
		if isIncompleteMermaidLine(t, kind) {
			bodyLines = bodyLines[:len(bodyLines)-1]
			continue
		}
		break
	}
	if len(bodyLines) == 0 {
		return "", false
	}

	type blockFrame struct {
		closeToken   string
		startLineIdx int
		hasContent   bool
	}
	var stack []blockFrame
	meaningful := 0
	hasXYSeries := false
	hasPieOrGanttItem := false
	trailingSeqBranchIdx := -1

	markContent := func() {
		for k := range stack {
			stack[k].hasContent = true
		}
		trailingSeqBranchIdx = -1
		meaningful++
	}

	for idx, line := range bodyLines {
		t := strings.TrimSpace(line)
		if t == "" || strings.HasPrefix(t, "%%") {
			continue
		}
		lower := strings.ToLower(t)
		switch kind {
		case "flowchart":
			if lower == "subgraph" || strings.HasPrefix(lower, "subgraph ") || strings.HasPrefix(lower, "subgraph\t") {
				stack = append(stack, blockFrame{closeToken: "end", startLineIdx: idx})
				continue
			}
			if lower == "end" {
				if len(stack) > 0 {
					had := stack[len(stack)-1].hasContent
					stack = stack[:len(stack)-1]
					if had && len(stack) > 0 {
						stack[len(stack)-1].hasContent = true
					}
				}
				continue
			}
			if strings.HasPrefix(lower, "direction ") {
				continue
			}
			markContent()

		case "sequence":
			if isSequenceBlockOpener(lower) {
				stack = append(stack, blockFrame{closeToken: "end", startLineIdx: idx})
				trailingSeqBranchIdx = -1
				continue
			}
			if lower == "else" || strings.HasPrefix(lower, "else ") ||
				lower == "and" || strings.HasPrefix(lower, "and ") ||
				lower == "option" || strings.HasPrefix(lower, "option ") {
				trailingSeqBranchIdx = idx
				continue
			}
			if lower == "end" {
				if len(stack) > 0 {
					had := stack[len(stack)-1].hasContent
					stack = stack[:len(stack)-1]
					if had && len(stack) > 0 {
						stack[len(stack)-1].hasContent = true
					}
				}
				trailingSeqBranchIdx = -1
				continue
			}
			markContent()

		case "state", "class", "er", "c4", "requirement":
			if strings.HasSuffix(t, "{") && !strings.Contains(t, "}") {
				stack = append(stack, blockFrame{closeToken: "}", startLineIdx: idx})
				continue
			}
			if t == "}" || strings.HasPrefix(t, "}") {
				if len(stack) > 0 {
					had := stack[len(stack)-1].hasContent
					stack = stack[:len(stack)-1]
					if had && len(stack) > 0 {
						stack[len(stack)-1].hasContent = true
					}
				}
				continue
			}
			markContent()

		case "xychart":
			if strings.HasPrefix(lower, "bar ") || strings.HasPrefix(lower, "line ") {
				hasXYSeries = true
			}
			markContent()

		case "pie":
			if !strings.HasPrefix(lower, "title ") && lower != "showdata" {
				hasPieOrGanttItem = true
			}
			markContent()

		case "gantt":
			if !strings.HasPrefix(lower, "title ") &&
				!strings.HasPrefix(lower, "dateformat ") &&
				!strings.HasPrefix(lower, "axisformat ") &&
				!strings.HasPrefix(lower, "excludes ") &&
				!strings.HasPrefix(lower, "section ") {
				hasPieOrGanttItem = true
			}
			markContent()

		default:
			markContent()
		}
	}

	// Trim an empty trailing sequence branch (`else`/`and`/`option`) with no statements after it.
	if trailingSeqBranchIdx >= 0 && trailingSeqBranchIdx < len(bodyLines) {
		bodyLines = bodyLines[:trailingSeqBranchIdx]
	}

	// Prune empty trailing block openers so we never render empty boxes or invalid empty blocks.
	for len(stack) > 0 && !stack[len(stack)-1].hasContent {
		cut := stack[len(stack)-1].startLineIdx
		if cut < len(bodyLines) {
			bodyLines = bodyLines[:cut]
		}
		stack = stack[:len(stack)-1]
	}

	if meaningful == 0 {
		return "", false
	}
	if kind == "xychart" && !hasXYSeries {
		return "", false
	}
	if (kind == "pie" || kind == "gantt") && !hasPieOrGanttItem {
		return "", false
	}

	var out strings.Builder
	for i, l := range prefixLines {
		if i > 0 {
			out.WriteByte('\n')
		}
		out.WriteString(l)
	}
	for _, l := range bodyLines {
		out.WriteByte('\n')
		out.WriteString(l)
	}
	for i := len(stack) - 1; i >= 0; i-- {
		out.WriteByte('\n')
		out.WriteString(stack[i].closeToken)
	}
	return out.String(), true
}

func isSequenceBlockOpener(lower string) bool {
	for _, kw := range []string{"loop", "alt", "opt", "par", "critical", "break", "rect", "box"} {
		if lower == kw || strings.HasPrefix(lower, kw+" ") || strings.HasPrefix(lower, kw+"\t") {
			return true
		}
	}
	return false
}

func hasUnclosedQuote(s string) bool {
	inQuote := false
	escaped := false
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if escaped {
			escaped = false
			continue
		}
		if ch == '\\' && inQuote {
			escaped = true
			continue
		}
		if ch == '"' {
			inQuote = !inQuote
		}
	}
	return inQuote
}

func isIncompleteMermaidLine(trimmed, kind string) bool {
	if trimmed == "" {
		return false
	}
	if hasUnclosedQuote(trimmed) {
		return true
	}
	if strings.HasPrefix(trimmed, "%%{") && !strings.Contains(trimmed, "}%%") {
		return true
	}
	lower := strings.ToLower(trimmed)
	for _, bare := range []string{
		"subgraph", "style", "classdef", "class", "linkstyle", "click",
		"participant", "actor", "note", "state", "section", "title",
	} {
		if lower == bare {
			return true
		}
	}
	// Dangling arrows / connectors at end of line.
	for _, suffix := range []string{
		"-->", "---", "==>", "-.->", "-.-", "~~~", "<-->", "o--o", "x--x",
		"->>", "-->>", "-x", "--x", "-)", "--)", "->", "..>", "<|--", "*--",
		"o--", "||--", "}o--", "}|--", "-.", "--", "==", "&", "|",
	} {
		if strings.HasSuffix(trimmed, suffix) {
			return true
		}
	}
	if kind == "er" && strings.HasSuffix(trimmed, ":") {
		return true
	}
	if kind == "flowchart" {
		if hasUnclosedFlowchartBracket(trimmed) {
			return true
		}
	}
	return false
}

// hasUnclosedFlowchartBracket checks whether a flowchart line has an unclosed
// `[` or `(` outside of double-quoted strings.
func hasUnclosedFlowchartBracket(s string) bool {
	inQuote := false
	escaped := false
	sq := 0
	par := 0
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if escaped {
			escaped = false
			continue
		}
		if ch == '\\' && inQuote {
			escaped = true
			continue
		}
		if ch == '"' {
			inQuote = !inQuote
			continue
		}
		if inQuote {
			continue
		}
		switch ch {
		case '[':
			sq++
		case ']':
			if sq > 0 {
				sq--
			}
		case '(':
			par++
		case ')':
			if par > 0 {
				par--
			}
		}
	}
	return sq > 0 || par > 0
}

func (s *desktop) markdownMermaid(c *ui.Context, block *mmd.CodeBlockView, source string, opts mermaidCardOptions) bool {
	if !isMermaidCodeBlock(block, source) || len(source) > maxMermaidSource {
		return false
	}
	renderFn, hasCustomRenderer := getMermaidRenderFn()
	dark := opts.Tokens != nil && opts.Tokens.Dark

	effectiveSource := strings.TrimSpace(source)
	drawable := effectiveSource != ""
	if block.Open {
		effectiveSource, drawable = healPartialMermaid(source)
	}

	// Avoid launching real Chrome in unrelated headless unit tests where s.ctx == nil.
	if s.ctx == nil && !hasCustomRenderer {
		if !drawable {
			return false
		}
		if _, ok := mermaidCacheGet(effectiveSource, dark); !ok {
			return false
		}
	}

	tk := opts.Tokens
	if tk == nil {
		tk = ltheme.TokensOf(c)
	}
	cardKey := fmt.Sprintf("mermaid-card-%s-%d", opts.Key, block.Index)
	originKey := fmt.Sprintf("%s-mermaid-%d", opts.Key, block.Index)

	// We use an outer column key to hold persistent UI state across frames even
	// if we fall back to normal code block on a permanent final failure.
	cardWrap := ui.Column(c.Key(cardKey + "-wrap")).AlignSelf(ui.Stretch).MinWidth(0)
	state := ui.Local(cardWrap, "diagram", func() mermaidPreview { return mermaidPreview{dark: dark} })
	if state.dark != dark {
		state.dark = dark
		state.renderedSource = ""
		state.requestedSource = ""
		state.finalFailed = false
		state.finalErr = ""
	}

	// Drain any completed async render.
	if state.result != nil {
		select {
		case out := <-state.result:
			state.inFlight = false
			state.result = nil
			if out.err == nil && out.res.Image != nil {
				mermaidCachePut(out.source, out.dark, out.res)
				if out.dark == dark {
					state.image = out.res.Image
					state.cssW = out.res.CSSWidth
					state.cssH = out.res.CSSHeight
					state.pngBytes = out.res.PNGBytes
					state.renderedSource = out.source
					state.finalFailed = false
					state.finalErr = ""
					// If the user already opened this diagram in the lightbox while it was
					// streaming, live-update the lightbox image so it grows in real time too.
					if s.imageViewer.open && s.imageViewer.index >= 0 && s.imageViewer.index < len(s.imageViewer.items) {
						if s.imageViewer.items[s.imageViewer.index].OriginKey == originKey {
							s.imageViewer.items[s.imageViewer.index].Src = out.res.Image
							s.imageViewer.items[s.imageViewer.index].SizeBytes = int64(len(out.res.PNGBytes))
							s.imageViewer.items[s.imageViewer.index].CopyText = source
						}
					}
				}
			} else if !out.streaming && out.dark == dark && out.source == effectiveSource {
				state.finalFailed = true
				if out.err != nil {
					state.finalErr = out.err.Error()
				}
			}
		default:
		}
	}

	// Fast-path LRU cache check (zero latency on scroll remounts / session switches).
	if drawable && effectiveSource != state.renderedSource {
		if cached, ok := mermaidCacheGet(effectiveSource, dark); ok {
			state.image = cached.Image
			state.cssW = cached.CSSWidth
			state.cssH = cached.CSSHeight
			state.pngBytes = cached.PNGBytes
			state.renderedSource = effectiveSource
			state.requestedSource = effectiveSource
			state.finalFailed = false
			state.finalErr = ""
		}
	}

	// Keep an already-open lightbox synced when this diagram updates live during streaming.
	if state.image != nil && s.imageViewer.open && s.imageViewer.index >= 0 && s.imageViewer.index < len(s.imageViewer.items) {
		it := &s.imageViewer.items[s.imageViewer.index]
		if it.OriginKey == originKey && it.Src != state.image {
			it.Src = state.image
			it.SizeBytes = int64(len(state.pngBytes))
			it.CopyText = source
		}
	}

	// If the final closed diagram failed and we have never rendered an image for it
	// (e.g. Chrome/Edge unavailable or invalid Mermaid syntax), fall back cleanly to
	// the regular code block card so the user still sees their code cleanly.
	if !block.Open && state.finalFailed && state.image == nil {
		return false
	}

	now := c.Now()
	if drawable && !state.inFlight && effectiveSource != state.requestedSource && (s.ctx != nil || hasCustomRenderer) {
		needWait := time.Duration(0)
		if block.Open && state.image != nil && !state.lastDispatch.IsZero() {
			elapsed := now.Sub(state.lastDispatch)
			if elapsed < mermaidStreamThrottle {
				needWait = mermaidStreamThrottle - elapsed
			}
		}
		if needWait > 0 {
			c.After(needWait)
		} else {
			state.inFlight = true
			state.requestedSource = effectiveSource
			state.lastDispatch = now
			resCh := make(chan mermaidRenderOutcome, 1)
			state.result = resCh
			parent := s.ctx
			if parent == nil {
				parent = context.Background()
			}
			reqSource := effectiveSource
			reqDark := dark
			reqStreaming := block.Open
			go func() {
				res, err := renderFn(parent, reqSource, reqDark)
				resCh <- mermaidRenderOutcome{
					source:    reqSource,
					dark:      reqDark,
					streaming: reqStreaming,
					res:       res,
					err:       err,
				}
				s.post(func() {})
			}()
		}
	}

	_, titleKey := detectMermaidKind(source)
	diagramType := s.tr(titleKey)
	diagramLabel := "Mermaid · " + diagramType
	isDrawing := block.Open || (state.inFlight && state.renderedSource != effectiveSource)
	copied := !state.copiedAt.IsZero() && now.Sub(state.copiedAt) < 1600*time.Millisecond
	if copied {
		c.After(1600*time.Millisecond - now.Sub(state.copiedAt))
	}

	openLightbox := func(byKeyboard bool) {
		if state.image == nil {
			return
		}
		s.openImageViewerWithOrigin([]imageViewerItem{{
			Name:         diagramLabel,
			Src:          state.image,
			SizeBytes:    int64(len(state.pngBytes)),
			OriginKey:    originKey,
			OriginRadius: 8,
			CopyText:     source,
			CopyTooltip:  s.tr("Copy Mermaid source"),
		}}, 0, byKeyboard)
	}

	cardWrap.Children(func() {
		var card ui.Element
		if opts.Spring && !dark {
			card = ui.Column(c.Key(cardKey)).FillWidth().Radius(11).Clip().
				Background(ui.Hex("#FFFFFF")).
				Border(1, ui.Hex("#E2DED2")).
				Shadow(0, 3, 10, 0, ui.RGBA(36, 42, 53, 0.04))
		} else {
			card = ui.Column(c.Key(cardKey)).FillWidth().Radius(tk.BorderRadius).Clip().
				Background(tk.FillQuaternary).
				Border(1, tk.BorderSecondary)
		}

		card.Children(func() {
			// Header bar: diagram kind + live drawing indicator + Preview/Source + Copy + Zoom.
			hdr := ui.Row(c).FillWidth().Height(32).Padding(0, 8, 0, 12).Gap(7).AlignItems(ui.Center)
			if opts.Spring && !dark {
				hdr.Draw(func(pt *ui.Painter, r ui.Rect) {
					pt.FillGradient(r, ui.LinearGradient{
						Angle: 90,
						Stops: []ui.GradientStop{
							{Color: ui.Hex("#F8F6F0"), At: 0},
							{Color: ui.Hex("#F1FAF8"), At: 1},
						},
					}, 0)
					pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 1, W: r.W, H: 1}, ui.Hex("#ECE8DD"), 0)
				})
			} else {
				hdr.BorderWidth(0, 0, 1, 0).BorderColor(tk.BorderSecondary)
			}

			hdr.Children(func() {
				dotCol := ui.Hex("#149B8C")
				if opts.Spring && !dark && !isDrawing {
					dotCol = ui.Hex("#B8904C")
				} else if dark && !isDrawing {
					dotCol = tk.Info
				}
				ui.Box(c).Size(6.5, 6.5).Radius(3.25).Background(dotCol).Shrink(0)
				ui.Text(c, diagramLabel).Font(opts.CodeFont).FontSize(11).FontWeight(560).
					TextColor(tk.TextSecondary).SingleLine()

				if isDrawing {
					ui.Row(c).Padding(2, 7).Radius(999).Gap(5).AlignItems(ui.Center).
						Background(tk.Info.Alpha(0.10)).Shrink(0).Children(func() {
						feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
						ui.Text(c, s.tr("Drawing diagram…")).FontSize(10.5).FontWeight(540).
							TextColor(tk.InfoText).SingleLine()
					})
				}

				ui.Spacer(c)

				hdrBtnHover := tk.FillSecondary
				hdrBtnFg := tk.TextSecondary
				if opts.Spring && !dark {
					hdrBtnHover = ui.Hex("#EEEBE0")
					hdrBtnFg = ui.Hex("#60697A")
				}

				// Toggle Preview / Source
				toggleLabel := s.tr("Source")
				toggleIcon := kubai.Code()
				if state.showSource {
					toggleLabel = s.tr("Preview")
					toggleIcon = kubai.Eye()
				}
				srcBtn := ui.ButtonBase(c.Key("mermaid-toggle-src")).Label(toggleLabel).
					Height(22).Padding(0, 7).Gap(4).Radius(5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				if srcBtn.Hovered() {
					srcBtn.Background(hdrBtnHover)
				}
				srcBtn.Children(func() {
					ui.Icon(c, toggleIcon).FontSize(11).TextColor(hdrBtnFg).Shrink(0)
					ui.Text(c, toggleLabel).FontSize(11).FontWeight(520).TextColor(hdrBtnFg).SingleLine()
				}).OnClick(func() {
					state.showSource = !state.showSource
				})

				// Copy Mermaid source
				copyCol := hdrBtnFg
				copyIcon := kubai.Copy()
				if copied {
					copyCol = tk.Success
					if opts.Spring && !dark {
						copyCol = ui.Hex("#117A6D")
					}
					copyIcon = kubai.Check()
				}
				copyBtn := ui.ButtonBase(c.Key("mermaid-copy")).Label(s.tr("Copy")).
					Height(22).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				if copyBtn.Hovered() {
					copyBtn.Background(hdrBtnHover)
				}
				copyBtn.Children(func() {
					ui.Icon(c, copyIcon).FontSize(11).TextColor(copyCol).Shrink(0)
				}).OnClick(func() {
					c.WriteClipboard(source)
					state.copiedAt = now
				})

				// Open full-screen Lightbox viewer
				if state.image != nil {
					zoomBtn := ui.ButtonBase(c.Key("mermaid-zoom")).Label(s.tr("Zoom in")).
						Height(22).Padding(0, 7).Gap(4).Radius(5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if zoomBtn.Hovered() {
						zoomBtn.Background(hdrBtnHover)
					}
					zoomBtn.Children(func() {
						ui.Icon(c, kubai.Maximize2()).FontSize(11).TextColor(hdrBtnFg).Shrink(0)
						ui.Text(c, s.tr("Zoom in")).FontSize(11).FontWeight(520).TextColor(hdrBtnFg).SingleLine()
					}).OnClick(func() {
						openLightbox(zoomBtn.FocusVisible())
					})
				}
			})

			// Card Body: either syntax-highlighted source, live drawing skeleton, or interactive diagram canvas.
			if state.showSource {
				ui.Box(c).FillWidth().Children(func() {
					renderSyntaxCode(c, "mermaid-src-code", source, "mermaid", opts.CodeFont, opts.CodeSize, 1.58, false, 12, 14)
				})
				return
			}

			canvasBg := ui.Hex("#FFFFFF")
			if dark {
				canvasBg = ui.Hex("#161922")
			}

			if state.image == nil {
				lineCount := countNonEmptyLines(source)
				ui.Column(c).FillWidth().Height(140).Center().Gap(8).Padding(16).Background(canvasBg).Children(func() {
					feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Middle}, nil)
					ui.Text(c, s.tr("Drawing diagram…")).FontSize(12.5).FontWeight(540).TextColor(tk.TextSecondary)
					if block.Open && lineCount > 0 {
						ui.Text(c, fmt.Sprintf(s.tr("%d lines parsed"), lineCount)).
							Font(opts.CodeFont).FontSize(11).TextColor(tk.TextTertiary)
					}
				})
				return
			}

			dispW, dispH := mermaidInlineDisplaySize(state.image, state.cssW, state.cssH)
			ratio := dispW / max(dispH, 1)

			ui.Column(c).FillWidth().AlignItems(ui.Center).Padding(12, 14).Background(canvasBg).Children(func() {
				const rad = float32(8)
				imgBtn := ui.ButtonBase(c.Key(originKey)).Label(s.tr("View diagram")).
					Width(dispW).MaxWidthPercent(100).AspectRatio(ratio).
					Radius(rad).Clip().Cursor(ui.CursorZoomIn).
					Transition(ui.ElementTransition{Duration: 140 * time.Millisecond})
				if !opts.ReduceMotion && imgBtn.Pressed() {
					imgBtn.Scale(0.985, 0.985)
				}
				s.registerImageOrigin(originKey, imgBtn, rad)
				hideOrigin := s.isImageOriginHidden(originKey, opts.ReduceMotion)
				imgBtn.Children(func() {
					imgEl := ui.Image(c, state.image).Fill().Fit(ui.Contain).Label(diagramLabel)
					if hideOrigin {
						imgEl.Opacity(0)
					}
					if imgBtn.Hovered() {
						ui.Row(c).Absolute().Top(8).Right(8).Height(26).Padding(0, 9).Gap(5).Radius(7).Center().
							Background(ui.RGBA(15, 23, 42, 0.74)).Children(func() {
							ui.Icon(c, kubai.Maximize2()).FontSize(12).TextColor(ui.RGB(255, 255, 255))
							ui.Text(c, s.tr("Click to zoom")).FontSize(11).FontWeight(540).
								TextColor(ui.RGB(255, 255, 255)).SingleLine()
						})
					}
				}).OnClick(func() {
					openLightbox(imgBtn.FocusVisible())
				})
			})
		})
	})
	return true
}

func mermaidInlineDisplaySize(bmp *ui.Bitmap, cssW, cssH float32) (float32, float32) {
	w, h := cssW, cssH
	if w <= 0 || h <= 0 {
		bw, bh := bmp.Size()
		w, h = float32(bw), float32(bh)
	}
	if w <= 0 {
		w = 320
	}
	if h <= 0 {
		h = 180
	}
	if h > mermaidInlineMaxHeight {
		scale := mermaidInlineMaxHeight / h
		w *= scale
		h = mermaidInlineMaxHeight
	}
	return w, h
}

func countNonEmptyLines(src string) int {
	n := 0
	for _, l := range strings.Split(src, "\n") {
		if strings.TrimSpace(l) != "" {
			n++
		}
	}
	return n
}

// renderMermaid renders a Mermaid diagram source to a HiDPI bitmap using the
// warm headless renderer. Kept for backward compatibility with existing callers/tests.
func renderMermaid(parent context.Context, source string, dark bool) (*ui.Bitmap, error) {
	res, err := renderMermaidHiDPI(parent, source, dark)
	if err != nil {
		return nil, err
	}
	return res.Image, nil
}

func renderMermaidHiDPI(parent context.Context, source string, dark bool) (mermaidRenderResult, error) {
	return defaultMermaidEngine.render(parent, source, dark)
}

func shutdownMermaidRenderer() {
	defaultMermaidEngine.close()
}

func findMermaidBrowser() (string, error) {
	if exe, err := webcheck.FindChrome(); err == nil {
		return exe, nil
	}
	var fallbacks []string
	switch runtime.GOOS {
	case "windows":
		for _, key := range []string{"ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA"} {
			if root := os.Getenv(key); root != "" {
				fallbacks = append(fallbacks,
					filepath.Join(root, "Microsoft", "Edge", "Application", "msedge.exe"),
					filepath.Join(root, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
				)
			}
		}
	case "darwin":
		fallbacks = []string{
			"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
			"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
		}
	default:
		fallbacks = []string{"microsoft-edge", "microsoft-edge-stable", "brave-browser"}
	}
	for _, p := range fallbacks {
		if exe, err := platform.FindExecutable(p); err == nil {
			return exe, nil
		}
	}
	return "", errors.New("Chrome, Edge, or Chromium was not found. Configure KEPHAL_CHROME with its executable path.")
}

const mermaidHostHTML = `<!doctype html>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<style>
  html, body { margin: 0; padding: 0; background: transparent; overflow: visible; }
  #diagram { display: inline-block; padding: 20px; box-sizing: border-box; }
  #diagram svg { display: block; max-width: none !important; }
</style>
<body><div id="diagram"></div></body>`

const mermaidHostHelperJS = `
window.__kephalSeq = 0;
window.__kephalRenderMermaid = async function(source, dark) {
  try {
    const theme = dark ? "dark" : "default";
    const bg = dark ? "#161922" : "#FFFFFF";
    const fontFamily = '"Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", system-ui, -apple-system, sans-serif';
    mermaid.initialize({
      startOnLoad: false,
      securityLevel: "strict",
      theme: theme,
      fontFamily: fontFamily,
      suppressErrorRendering: true,
      flowchart: { useMaxWidth: false, htmlLabels: true, curve: "basis", padding: 14 },
      sequence: { useMaxWidth: false },
      gantt: { useMaxWidth: false },
      journey: { useMaxWidth: false },
      class: { useMaxWidth: false },
      state: { useMaxWidth: false },
      er: { useMaxWidth: false },
      pie: { useMaxWidth: false },
      quadrantChart: { useMaxWidth: false },
      xyChart: { useMaxWidth: false },
      requirement: { useMaxWidth: false },
      mindmap: { useMaxWidth: false },
      timeline: { useMaxWidth: false },
      gitGraph: { useMaxWidth: false },
      c4: { useMaxWidth: false },
      sankey: { useMaxWidth: false },
      block: { useMaxWidth: false },
      packet: { useMaxWidth: false },
      kanban: { useMaxWidth: false },
      architecture: { useMaxWidth: false }
    });
    const id = "mermaid-svg-" + (++window.__kephalSeq);
    const { svg } = await mermaid.render(id, source);
    const container = document.querySelector("#diagram");
    container.style.background = bg;
    container.innerHTML = svg;
    const svgEl = container.querySelector("svg");
    if (svgEl) {
      svgEl.style.maxWidth = "none";
      const vb = svgEl.viewBox && svgEl.viewBox.baseVal;
      if (vb && vb.width > 0 && vb.height > 0) {
        const wAttr = svgEl.getAttribute("width") || "";
        if (wAttr === "100%" || wAttr === "") {
          svgEl.setAttribute("width", String(Math.ceil(vb.width)));
          svgEl.setAttribute("height", String(Math.ceil(vb.height)));
        }
      }
    }
    if (document.fonts && document.fonts.ready) {
      await document.fonts.ready;
    }
    const rect = container.getBoundingClientRect();
    const w = Math.ceil(rect.width);
    const h = Math.ceil(rect.height);
    if (!(w > 0 && h > 0 && w <= 6000 && h <= 6000 && w * h <= 16000000)) {
      return { ok: false, width: w, height: h, error: "Mermaid diagram exceeds preview size" };
    }
    return { ok: true, width: w, height: h };
  } catch (err) {
    return { ok: false, width: 0, height: 0, error: String(err && err.message ? err.message : err) };
  }
};
`

type mermaidMeasure struct {
	OK     bool    `json:"ok"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
	Error  string  `json:"error,omitempty"`
}

// mermaidWarmEngine maintains a single warm headless Chromium page with
// mermaid.min.js pre-evaluated so incremental streaming renders complete in ~25ms.
// The browser process automatically shuts down after mermaidIdleShutdown of inactivity.
type mermaidWarmEngine struct {
	mu            sync.Mutex
	allocCancel   context.CancelFunc
	browserCancel context.CancelFunc
	browserCtx    context.Context
	idleTimer     *time.Timer
	bootCount     int
}

func (e *mermaidWarmEngine) render(parent context.Context, source string, dark bool) (mermaidRenderResult, error) {
	if parent == nil {
		parent = context.Background()
	}
	if err := parent.Err(); err != nil {
		return mermaidRenderResult{}, err
	}
	e.mu.Lock()
	defer e.mu.Unlock()

	if e.idleTimer != nil {
		e.idleTimer.Stop()
	}

	var lastErr error
	for attempt := range 2 {
		if err := parent.Err(); err != nil {
			return mermaidRenderResult{}, err
		}
		if err := e.ensureLocked(parent); err != nil {
			return mermaidRenderResult{}, err
		}
		res, syntaxErr, err := e.renderOnceLocked(parent, source, dark)
		if err == nil {
			e.armIdleTimerLocked()
			return res, nil
		}
		lastErr = err
		if syntaxErr || parent.Err() != nil {
			// Syntax error or caller cancellation: keep the warm browser alive.
			e.armIdleTimerLocked()
			return mermaidRenderResult{}, err
		}
		// Transport / browser crash: reset warm process and retry once.
		e.resetLocked()
		if attempt == 1 {
			break
		}
	}
	return mermaidRenderResult{}, lastErr
}

func (e *mermaidWarmEngine) ensureLocked(parent context.Context) error {
	if e.browserCtx != nil && e.browserCtx.Err() == nil {
		return nil
	}
	executable, err := findMermaidBrowser()
	if err != nil {
		return err
	}
	script, err := mermaidScript()
	if err != nil {
		return err
	}
	opts := append([]chromedp.ExecAllocatorOption{}, chromedp.DefaultExecAllocatorOptions[:]...)
	opts = append(opts,
		chromedp.ExecPath(executable),
		chromedp.WindowSize(1920, 1200),
	)
	allocCtx, allocCancel := chromedp.NewExecAllocator(context.Background(), opts...)
	browserCtx, browserCancel := chromedp.NewContext(allocCtx)

	// Start the tab directly on browserCtx (not a child timeout context!), because
	// chromedp binds the underlying browser/target lifetime to the first context
	// passed to chromedp.Run.
	documentURL := "data:text/html;base64," + base64.StdEncoding.EncodeToString([]byte(mermaidHostHTML))
	bootDone := make(chan error, 1)
	go func() {
		bootDone <- chromedp.Run(browserCtx,
			chromedp.Navigate(documentURL),
			chromedp.Evaluate(script, nil),
			chromedp.Evaluate(mermaidHostHelperJS, nil),
		)
	}()
	timer := time.NewTimer(mermaidRenderTimeout)
	defer timer.Stop()
	select {
	case err = <-bootDone:
	case <-parent.Done():
		browserCancel()
		allocCancel()
		<-bootDone
		return parent.Err()
	case <-timer.C:
		browserCancel()
		allocCancel()
		<-bootDone
		return context.DeadlineExceeded
	}
	if err != nil {
		browserCancel()
		allocCancel()
		return err
	}
	e.allocCancel = allocCancel
	e.browserCancel = browserCancel
	e.browserCtx = browserCtx
	e.bootCount++
	return nil
}

func (e *mermaidWarmEngine) renderOnceLocked(parent context.Context, source string, dark bool) (mermaidRenderResult, bool, error) {
	input, err := json.Marshal(source)
	if err != nil {
		return mermaidRenderResult{}, true, err
	}
	darkLit := "false"
	if dark {
		darkLit = "true"
	}
	expr := fmt.Sprintf("window.__kephalRenderMermaid(%s, %s)", string(input), darkLit)

	callCtx, cancel := context.WithTimeout(e.browserCtx, mermaidRenderTimeout)
	defer cancel()
	stop := context.AfterFunc(parent, cancel)
	defer stop()

	var measure mermaidMeasure
	var screenshot []byte
	err = chromedp.Run(callCtx,
		chromedp.Evaluate(expr, &measure, func(p *cdpruntime.EvaluateParams) *cdpruntime.EvaluateParams {
			return p.WithAwaitPromise(true)
		}),
		chromedp.ActionFunc(func(ctx context.Context) error {
			if !measure.OK {
				msg := strings.TrimSpace(measure.Error)
				if msg == "" {
					msg = "Mermaid render failed"
				}
				return mermaidSyntaxError{msg: msg}
			}
			dpr := 2.0
			area := measure.Width * measure.Height
			if area*dpr*dpr > 28_000_000 {
				dpr = 1.5
			}
			if area*dpr*dpr > 28_000_000 {
				dpr = 1.0
			}
			vpW := max(int64(1200), int64(math.Ceil(measure.Width))+48)
			vpH := max(int64(800), int64(math.Ceil(measure.Height))+48)
			if err := emulation.SetDeviceMetricsOverride(vpW, vpH, dpr, false).Do(ctx); err != nil {
				return err
			}
			buf, err := page.CaptureScreenshot().
				WithFormat(page.CaptureScreenshotFormatPng).
				WithClip(&page.Viewport{
					X:      0,
					Y:      0,
					Width:  measure.Width,
					Height: measure.Height,
					Scale:  1,
				}).
				Do(ctx)
			if err != nil {
				return err
			}
			screenshot = buf
			return nil
		}),
	)
	if err != nil {
		var synErr mermaidSyntaxError
		if errors.As(err, &synErr) {
			return mermaidRenderResult{}, true, err
		}
		return mermaidRenderResult{}, false, err
	}
	bmp, err := ui.DecodeBitmap(screenshot)
	if err != nil {
		return mermaidRenderResult{}, true, err
	}
	return mermaidRenderResult{
		Image:     bmp,
		CSSWidth:  float32(measure.Width),
		CSSHeight: float32(measure.Height),
		PNGBytes:  screenshot,
	}, false, nil
}

type mermaidSyntaxError struct {
	msg string
}

func (e mermaidSyntaxError) Error() string { return e.msg }

func (e *mermaidWarmEngine) armIdleTimerLocked() {
	if e.idleTimer != nil {
		e.idleTimer.Stop()
	}
	e.idleTimer = time.AfterFunc(mermaidIdleShutdown, func() {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.resetLocked()
	})
}

func (e *mermaidWarmEngine) resetLocked() {
	if e.idleTimer != nil {
		e.idleTimer.Stop()
		e.idleTimer = nil
	}
	if e.browserCancel != nil {
		e.browserCancel()
		e.browserCancel = nil
	}
	if e.allocCancel != nil {
		e.allocCancel()
		e.allocCancel = nil
	}
	e.browserCtx = nil
}

func (e *mermaidWarmEngine) close() {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.resetLocked()
}
