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
	"github.com/egoist/mygo/style"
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
	image           *ui.Bitmap
	pngBytes        []byte
	renderedSource  string
	requestedSource string
	inFlight        bool
	lastDispatch    time.Time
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

func (s *desktop) markdownMermaid(block *mmd.CodeBlockView, source string, opts mermaidCardOptions) bool {
	c := ui.Current()
	if !isMermaidCodeBlock(block, source) || len(source) > maxMermaidSource {
		return false
	}
	renderFn, hasCustomRenderer := getMermaidRenderFn()
	initDark := opts.Tokens != nil && opts.Tokens.Dark

	initEffective := strings.TrimSpace(source)
	initDrawable := initEffective != ""
	if ui.Untrack(block.Open) {
		initEffective, initDrawable = healPartialMermaid(source)
	}

	// Avoid launching real Chrome in unrelated headless unit tests where s.ctx == nil.
	if s.ctx == nil && !hasCustomRenderer {
		if !initDrawable {
			return false
		}
		if _, ok := mermaidCacheGet(initEffective, initDark); !ok {
			return false
		}
	}

	blockID := block.SourceLine()
	cardKey := fmt.Sprintf("mermaid-card-%s-%d", opts.Key, blockID)
	originKey := fmt.Sprintf("%s-mermaid-%d", opts.Key, blockID)

	state := &mermaidPreview{dark: initDark}
	// Seed the preview before creating the bindings so a cached diagram is
	// available on the first layout without writing signals during mount.
	var initial mermaidRenderResult
	if initDrawable {
		if cached, ok := mermaidCacheGet(initEffective, initDark); ok {
			initial = cached
			state.image = cached.Image
			state.pngBytes = cached.PNGBytes
			state.renderedSource = initEffective
			state.requestedSource = initEffective
		}
	}
	showSourceSig := ui.NewSignal(false)
	copiedSig := ui.NewSignal(false)
	imgSig := ui.NewSignal(initial.Image)
	cssWSig := ui.NewSignal(initial.CSSWidth)
	cssHSig := ui.NewSignal(initial.CSSHeight)
	inFlightSig := ui.NewSignal(false)
	finalFailedSig := ui.NewSignal(false)
	renderedSrcSig := ui.NewSignal(state.renderedSource)
	throttleTickSig := ui.NewSignal[uint64](0)

	parent := s.ctx
	if parent == nil {
		parent = context.Background()
	}
	renderContext, cancelRender := context.WithCancel(parent)
	disposed := false
	var cancelCopyTimer func()
	var cancelThrottleTimer func()
	ui.OnCleanup(func() {
		disposed = true
		cancelRender()
		if cancelCopyTimer != nil {
			cancelCopyTimer()
			cancelCopyTimer = nil
		}
		if cancelThrottleTimer != nil {
			cancelThrottleTimer()
			cancelThrottleTimer = nil
		}
	})

	syncLightbox := func(bmp *ui.Bitmap, pngBytes []byte, rawSrc string) {
		if bmp == nil {
			return
		}
		if s.imageViewer.open && s.imageViewer.index >= 0 && s.imageViewer.index < len(s.imageViewer.items) {
			it := &s.imageViewer.items[s.imageViewer.index]
			if it.OriginKey == originKey && it.Src != bmp {
				it.Src = bmp
				it.SizeBytes = int64(len(pngBytes))
				it.CopyText = rawSrc
				s.bumpImageViewer()
			}
		}
	}

	type mermaidWatchKey struct {
		src  string
		open bool
		dark bool
		tick uint64
	}
	ui.Watch(func() mermaidWatchKey {
		return mermaidWatchKey{
			src:  block.Code(),
			open: block.Open(),
			dark: s.pal().Dark,
			tick: throttleTickSig.Get(),
		}
	}, func(cur, _ mermaidWatchKey) {
		if disposed {
			return
		}
		curSource := cur.src
		curOpen := cur.open
		curDark := cur.dark
		if state.dark != curDark {
			state.dark = curDark
			state.renderedSource = ""
			state.requestedSource = ""
			renderedSrcSig.Set("")
			finalFailedSig.Set(false)
		}
		eff := strings.TrimSpace(curSource)
		drawable := eff != ""
		if curOpen {
			eff, drawable = healPartialMermaid(curSource)
		}

		// Fast-path LRU cache check (zero latency on scroll remounts / session switches).
		if drawable && eff != state.renderedSource {
			if cached, ok := mermaidCacheGet(eff, curDark); ok {
				state.image = cached.Image
				state.pngBytes = cached.PNGBytes
				state.renderedSource = eff
				state.requestedSource = eff
				imgSig.Set(cached.Image)
				cssWSig.Set(cached.CSSWidth)
				cssHSig.Set(cached.CSSHeight)
				renderedSrcSig.Set(eff)
				finalFailedSig.Set(false)
				syncLightbox(cached.Image, cached.PNGBytes, curSource)
				return
			}
		}

		if state.image != nil {
			syncLightbox(state.image, state.pngBytes, curSource)
		}

		if !drawable || state.inFlight || eff == state.requestedSource || (s.ctx == nil && !hasCustomRenderer) {
			return
		}

		now := c.Now()
		needWait := time.Duration(0)
		if curOpen && state.image != nil && !state.lastDispatch.IsZero() {
			elapsed := now.Sub(state.lastDispatch)
			if elapsed < mermaidStreamThrottle {
				needWait = mermaidStreamThrottle - elapsed
			}
		}
		if needWait > 0 {
			if cancelThrottleTimer != nil {
				cancelThrottleTimer()
			}
			cancelThrottleTimer = c.After(needWait, func() {
				if !disposed {
					throttleTickSig.Set(throttleTickSig.Peek() + 1)
				}
			})
			return
		}

		state.inFlight = true
		inFlightSig.Set(true)
		state.requestedSource = eff
		state.lastDispatch = now
		reqSource := eff
		reqDark := curDark
		reqStreaming := curOpen
		reqRawSource := curSource
		go func() {
			res, err := renderFn(renderContext, reqSource, reqDark)
			if renderContext.Err() != nil {
				return
			}
			c.Post(func() {
				if disposed {
					return
				}
				state.inFlight = false
				inFlightSig.Set(false)
				if err == nil && res.Image != nil {
					mermaidCachePut(reqSource, reqDark, res)
					if reqDark == state.dark {
						state.image = res.Image
						state.pngBytes = res.PNGBytes
						state.renderedSource = reqSource
						imgSig.Set(res.Image)
						cssWSig.Set(res.CSSWidth)
						cssHSig.Set(res.CSSHeight)
						renderedSrcSig.Set(reqSource)
						finalFailedSig.Set(false)
						syncLightbox(res.Image, res.PNGBytes, reqRawSource)
					}
				} else if !reqStreaming && reqDark == state.dark && !block.Open() && strings.TrimSpace(block.Code()) == reqSource {
					finalFailedSig.Set(true)
				}
				// Re-check in case newer source arrived while this render was in flight.
				throttleTickSig.Set(throttleTickSig.Peek() + 1)
			})
		}()
	})

	diagramLabelFn := func() string {
		_ = s.rxInit().language.Get()
		_, titleKey := detectMermaidKind(block.Code())
		return "Mermaid · " + s.tr(titleKey)
	}
	isDrawingFn := func() bool {
		if block.Open() {
			return true
		}
		if !inFlightSig.Get() {
			return false
		}
		eff := strings.TrimSpace(block.Code())
		return renderedSrcSig.Get() != eff
	}

	openLightbox := func(byKeyboard bool) {
		bmp := imgSig.Peek()
		if bmp == nil {
			return
		}
		rawSrc := ui.Untrack(block.Code)
		_, titleKey := detectMermaidKind(rawSrc)
		s.openImageViewerWithOrigin([]imageViewerItem{{
			Name:         "Mermaid · " + s.tr(titleKey),
			Src:          bmp,
			SizeBytes:    int64(len(state.pngBytes)),
			OriginKey:    originKey,
			OriginRadius: 8,
			CopyText:     rawSrc,
			CopyTooltip:  s.tr("Copy Mermaid source"),
		}}, 0, byKeyboard)
	}

	cardWrap := ui.Column().Key(cardKey+"-wrap").Style(style.AlignSelf(style.Stretch), style.MinWidth(0))
	cardWrap.Children(func() {
		fallbackFn := func() bool {
			return !block.Open() && finalFailedSig.Get() && imgSig.Get() == nil
		}
		ui.Show(fallbackFn, func() {
			ui.Column().Key(cardKey+"-fallback").Style(
				style.Width(style.Fill),
				style.Overflow(style.Clip),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					tk := ltheme.TokensOf()
					return style.Of(
						style.Radius(tk.BorderRadius),
						style.Background(tk.FillQuaternary),
						style.BorderColor(tk.BorderSecondary),
					)
				}),
			).Children(func() {
				renderSyntaxCodeReactive(
					cardKey+"-fb-code",
					block.Code,
					"mermaid",
					func() string {
						if opts.CodeFont != "" {
							return opts.CodeFont
						}
						return s.pal().CodeFont
					},
					opts.CodeSize,
					1.58,
					false,
					12,
					14,
				)
			})
		}, func() {
			card := ui.Column().Key(cardKey).Style(
				style.Width(style.Fill),
				style.Overflow(style.Clip),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					if p.Spring && !p.Dark {
						return style.Of(
							style.Radius(11),
							style.Background(style.Hex("#FFFFFF")),
							style.BorderColor(style.Hex("#E2DED2")),
							style.Shadow(style.BoxShadow{X: 0, Y: 3, Blur: 10, Spread: 0, Color: style.RGBA(36, 42, 53, 0.04)}),
						)
					}
					tk := ltheme.TokensOf()
					return style.Of(
						style.Radius(tk.BorderRadius),
						style.Background(tk.FillQuaternary),
						style.BorderColor(tk.BorderSecondary),
					)
				}),
			)

			card.Children(func() {
				// Header bar: diagram kind + live drawing indicator + Preview/Source + Copy + Zoom.
				hdr := ui.Row().Style(
					style.Width(style.Fill),
					style.Height(32),
					style.Padding(0, 8, 0, 12),
					style.Gap(7),
					style.Align(style.Center),
					s.palStyle(func(p palette) style.Attr {
						if p.Spring && !p.Dark {
							return style.Of()
						}
						tk := ltheme.TokensOf()
						return style.Of(style.BorderWidth(0, 0, 1, 0), style.BorderColor(tk.BorderSecondary))
					}),
				)
				hdr.Draw(func(pt *ui.Painter, r ui.Rect) {
					p := s.palPeek()
					if p.Spring && !p.Dark {
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 90,
							Stops: []ui.GradientStop{
								{Color: style.Hex("#F8F6F0"), At: 0},
								{Color: style.Hex("#F1FAF8"), At: 1},
							},
						}, 0)
						pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 1, W: r.W, H: 1}, style.Hex("#ECE8DD"), 0)
					}
				})

				hdrBtnStyle := s.palStyle(func(p palette) style.Attr {
					hoverBg := ltheme.TokensOf().FillSecondary
					if p.Spring && !p.Dark {
						hoverBg = style.Hex("#EEEBE0")
					}
					return style.Hover(style.Background(hoverBg))
				})
				hdrBtnFg := func() style.Color {
					p := s.pal()
					if p.Spring && !p.Dark {
						return style.Hex("#60697A")
					}
					return ltheme.TokensOf().TextSecondary
				}

				hdr.Children(func() {
					ui.Box().Style(
						style.Width(6.5),
						style.Height(6.5),
						style.Radius(3.25),
						style.NoShrink(true),
						style.Background(func() style.Color {
							p := s.pal()
							drawing := isDrawingFn()
							if p.Spring && !p.Dark && !drawing {
								return style.Hex("#B8904C")
							}
							if p.Dark && !drawing {
								return ltheme.TokensOf().Info
							}
							return style.Hex("#149B8C")
						}),
					)
					ui.Text(diagramLabelFn).Style(
						style.Font(func() string {
							if opts.CodeFont != "" {
								return opts.CodeFont
							}
							return s.pal().CodeFont
						}),
						style.FontSize(11),
						style.FontWeight(560),
						style.TextColor(func() style.Color {
							_ = s.pal()
							return ltheme.TokensOf().TextSecondary
						}),
						style.SingleLine(true),
					)

					ui.Show(isDrawingFn, func() {
						ui.Row().Style(
							style.Padding(2, 7),
							style.Radius(999),
							style.Gap(5),
							style.Align(style.Center),
							style.Background(func() style.Color {
								_ = s.pal()
								return ltheme.TokensOf().Info.Alpha(0.10)
							}),
							style.NoShrink(true),
						).Children(func() {
							feedback.Spin(feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
							ui.Text(s.trSig("Drawing diagram…")).Style(
								style.FontSize(10.5),
								style.FontWeight(540),
								style.TextColor(func() style.Color {
									_ = s.pal()
									return ltheme.TokensOf().InfoText
								}),
								style.SingleLine(true),
							)
						})
					})

					ui.Spacer()

					// Toggle Preview / Source
					toggleLabelFn := func() string {
						_ = s.rxInit().language.Get()
						if showSourceSig.Get() {
							return s.tr("Preview")
						}
						return s.tr("Source")
					}
					srcBtn := ui.ButtonBase().Key("mermaid-toggle-src").Label(toggleLabelFn).
						Style(
							style.Height(22),
							style.Padding(0, 7),
							style.Gap(4),
							style.Radius(5),
							style.Align(style.Center),
							style.Cursor(style.CursorPointer),
							hdrBtnStyle,
						)
					srcBtn.Children(func() {
						ui.Icon(func() *ui.SVG {
							if showSourceSig.Get() {
								return kubai.Eye()
							}
							return kubai.Code()
						}).Style(style.FontSize(11), style.TextColor(hdrBtnFg), style.NoShrink(true))
						ui.Text(toggleLabelFn).Style(style.FontSize(11), style.FontWeight(520), style.TextColor(hdrBtnFg), style.SingleLine(true))
					}).OnClick(func() {
						showSourceSig.Set(!showSourceSig.Peek())
					})

					// Copy Mermaid source
					copyBtn := ui.ButtonBase().Key("mermaid-copy").Label(s.trSig("Copy")).
						Style(
							style.Height(22),
							style.Padding(0, 6),
							style.Gap(4),
							style.Radius(5),
							style.Align(style.Center),
							style.Cursor(style.CursorPointer),
							hdrBtnStyle,
						)
					copyBtn.Children(func() {
						ui.Icon(func() *ui.SVG {
							if copiedSig.Get() {
								return kubai.Check()
							}
							return kubai.Copy()
						}).Style(
							style.FontSize(11),
							style.TextColor(func() style.Color {
								if copiedSig.Get() {
									p := s.pal()
									if p.Spring && !p.Dark {
										return style.Hex("#117A6D")
									}
									return ltheme.TokensOf().Success
								}
								return hdrBtnFg()
							}),
							style.NoShrink(true),
						)
					}).OnClick(func() {
						c.Clipboard().SetText(ui.Untrack(block.Code))
						copiedSig.Set(true)
						if cancelCopyTimer != nil {
							cancelCopyTimer()
						}
						cancelCopyTimer = c.After(1600*time.Millisecond, func() {
							if !disposed {
								copiedSig.Set(false)
							}
						})
					})

					// Open full-screen Lightbox viewer
					ui.Show(func() bool { return imgSig.Get() != nil }, func() {
						zoomBtn := ui.ButtonBase().Key("mermaid-zoom").Label(s.trSig("Zoom in")).
							Style(
								style.Height(22),
								style.Padding(0, 7),
								style.Gap(4),
								style.Radius(5),
								style.Align(style.Center),
								style.Cursor(style.CursorPointer),
								hdrBtnStyle,
							)
						zoomBtn.Children(func() {
							ui.Icon(kubai.Maximize2()).Style(style.FontSize(11), style.TextColor(hdrBtnFg), style.NoShrink(true))
							ui.Text(s.trSig("Zoom in")).Style(style.FontSize(11), style.FontWeight(520), style.TextColor(hdrBtnFg), style.SingleLine(true))
						}).OnClick(func() {
							openLightbox(zoomBtn.FocusVisible())
						})
					})
				})

				// Card Body: either syntax-highlighted source, live drawing skeleton, or interactive diagram canvas.
				ui.Show(showSourceSig.Get, func() {
					ui.Box().Style(style.Width(style.Fill)).Children(func() {
						renderSyntaxCodeReactive(
							"mermaid-src-code",
							block.Code,
							"mermaid",
							func() string {
								if opts.CodeFont != "" {
									return opts.CodeFont
								}
								return s.pal().CodeFont
							},
							opts.CodeSize,
							1.58,
							false,
							12,
							14,
						)
					})
				}, func() {
					canvasBgFn := func() style.Color {
						if s.pal().Dark {
							return style.Hex("#161922")
						}
						return style.Hex("#FFFFFF")
					}
					ui.Show(func() bool { return imgSig.Get() == nil }, func() {
						ui.Column().Style(
							style.Width(style.Fill),
							style.Height(140),
							style.Align(style.Center),
							style.Justify(style.Center),
							style.Gap(8),
							style.Padding(16),
							style.Background(canvasBgFn),
						).Children(func() {
							feedback.Spin(feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Middle}, nil)
							ui.Text(s.trSig("Drawing diagram…")).Style(
								style.FontSize(12.5),
								style.FontWeight(540),
								style.TextColor(func() style.Color {
									_ = s.pal()
									return ltheme.TokensOf().TextSecondary
								}),
							)
							ui.Show(func() bool { return block.Open() && countNonEmptyLines(block.Code()) > 0 }, func() {
								ui.Text(func() string {
									_ = s.rxInit().language.Get()
									return fmt.Sprintf(s.tr("%d lines parsed"), countNonEmptyLines(block.Code()))
								}).Style(
									style.Font(func() string {
										if opts.CodeFont != "" {
											return opts.CodeFont
										}
										return s.pal().CodeFont
									}),
									style.FontSize(11),
									style.TextColor(func() style.Color {
										_ = s.pal()
										return ltheme.TokensOf().TextTertiary
									}),
								)
							})
						})
					}, func() {
						ui.Column().Style(
							style.Width(style.Fill),
							style.Align(style.Center),
							style.Padding(12, 14),
							style.Background(canvasBgFn),
						).Children(func() {
							const rad = float32(8)
							imgHov := ui.NewSignal(false)
							imgBtn := ui.ButtonBase().Key(originKey).Label(s.trSig("View diagram")).
								Style(
									style.MaxWidth(style.Percent(100)),
									style.Radius(rad),
									style.Overflow(style.Clip),
									style.Cursor(style.CursorZoomIn),
									style.Dynamic(func() style.Attr {
										bmp := imgSig.Get()
										if bmp == nil {
											return style.Of()
										}
										dispW, dispH := mermaidInlineDisplaySize(bmp, cssWSig.Get(), cssHSig.Get())
										ratio := dispW / max(dispH, 1)
										attrs := []style.Attr{
											style.Width(dispW),
											style.AspectRatio(ratio),
										}
										if !s.reduceMotion() {
											attrs = append(attrs,
												ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: 140 * time.Millisecond, Ease: ui.EaseOut}, Position: true, Size: true, Colors: true, Shadow: true}),
												style.Pressed(style.Scale(0.985)),
											)
										}
										return style.Of(attrs...)
									}),
								).
								OnHover(imgHov.Set)
							s.registerImageOrigin(originKey, imgBtn, rad)
							imgBtn.Children(func() {
								ui.Image(func() ui.ImageSource { return imgSig.Get() }).
									Fit(ui.Contain).
									Style(
										style.Width(style.Fill),
										style.Height(style.Fill),
										ui.LiveOpacity(func() float32 {
											_ = s.rxInit().imageViewerRev.Get()
											if s.isImageOriginHidden(originKey, s.reduceMotion()) {
												return 0
											}
											return 1
										}),
									).
									Label(diagramLabelFn)
								ui.Show(imgHov.Get, func() {
									ui.Row().Style(
										style.Position(style.Absolute),
										style.Top(8),
										style.Right(8),
										style.Height(26),
										style.Padding(0, 9),
										style.Gap(5),
										style.Radius(7),
										style.Align(style.Center),
										style.Justify(style.Center),
										style.Background(style.RGBA(15, 23, 42, 0.74)),
									).Children(func() {
										ui.Icon(kubai.Maximize2()).Style(style.FontSize(12), style.TextColor(style.RGB(255, 255, 255)))
										ui.Text(s.trSig("Click to zoom")).Style(style.FontSize(11), style.FontWeight(540), style.TextColor(style.RGB(255, 255, 255)), style.SingleLine(true))
									})
								})
							}).OnClick(func() {
								openLightbox(imgBtn.FocusVisible())
							})
						})
					})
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
