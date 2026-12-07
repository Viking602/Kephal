package ui

import (
	"bytes"
	"context"
	"errors"
	"image"
	"image/color"
	"image/png"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
	"kephal/internal/workspace/webcheck"
)

func TestRenderMermaidER(t *testing.T) {
	if _, err := findMermaidBrowser(); err != nil {
		t.Skip(err)
	}
	t.Cleanup(shutdownMermaidRenderer)
	const source = `erDiagram
    metadata_asset_dict_project ||--o{ metadata_asset_project_contract_rel : "1:N 项目合同"
    metadata_asset_dict_project {
        bigint id PK
        string code UK
        string project_type "lease/self_purchase/maintenance/line/monitor/other"
        string signing_mode "一次一年/自动续展"
    }
    metadata_asset_project_contract_rel {
        bigint id PK
        bigint project_id FK
    }
`
	bitmap, err := renderMermaid(context.Background(), source, false)
	if err != nil {
		t.Fatal(err)
	}
	width, height := bitmap.Size()
	if width < 200 || height < 150 {
		t.Fatalf("ER preview dimensions = %d × %d", width, height)
	}
}

func TestRenderMermaidArchitectureHiDPIAndWarmReuse(t *testing.T) {
	if _, err := findMermaidBrowser(); err != nil {
		t.Skip(err)
	}
	// Reset warm engine so we can assert exact single-boot reuse across incremental frames.
	shutdownMermaidRenderer()
	defaultMermaidEngine.mu.Lock()
	bootsBefore := defaultMermaidEngine.bootCount
	defaultMermaidEngine.mu.Unlock()
	t.Cleanup(shutdownMermaidRenderer)

	const fullDiagram = `flowchart TB
    subgraph Clients["客户端 / 外部接入层（纯 IPC 客户端）"]
        GUI["kephal gui\nMyGo 原生桌面 UI"]
        CLI["kephal flow / node / ctl / doctor\n无头编排与运维 CLI"]
        MCPInt["kephal mcp / browser-mcp / computer-mcp\n会话内 stdio MCP"]
        MCPExt["kephal mcp --external\n外部无头 DAG MCP"]
        Relay["kephal relay\nSPAKE2 + E2EE 远程中继"]
    end

    subgraph IPC["本地控制面（internal/ipc）"]
        Pipe["Windows Named Pipe / Unix Socket\n4B 长度前缀 JSON 帧"]
    end

    subgraph Daemon["常驻后台守护进程（kephal daemon）"]
        App["App 核心协调器"]
        DAG["DAG 编排引擎"]
        RT["多运行时适配层"]
        Store["SQLite 读写分离"]
    end

    GUI & CLI & MCPInt & MCPExt & Relay --> Pipe --> App
    App --> DAG & RT & Store
`

	// Simulate progressive streaming prefixes healed by healPartialMermaid and rendered on the warm engine.
	lines := strings.Split(fullDiagram, "\n")
	stage1Raw := strings.Join(lines[:4], "\n") + "\n" // flowchart + Clients + GUI + CLI (unclosed subgraph)
	stage1Healed, ok := healPartialMermaid(stage1Raw)
	if !ok {
		t.Fatalf("expected stage1 partial diagram to be drawable: %q", stage1Raw)
	}

	t0 := time.Now()
	r1, err := renderMermaidHiDPI(context.Background(), stage1Healed, false)
	if err != nil {
		t.Fatalf("stage1 render failed: %v\nhealed:\n%s", err, stage1Healed)
	}
	d1 := time.Since(t0)

	t1 := time.Now()
	rFull, err := renderMermaidHiDPI(context.Background(), fullDiagram, false)
	if err != nil {
		t.Fatalf("full render failed: %v", err)
	}
	dFull := time.Since(t1)

	t2 := time.Now()
	rDark, err := renderMermaidHiDPI(context.Background(), fullDiagram, true)
	if err != nil {
		t.Fatalf("dark render failed: %v", err)
	}
	dDark := time.Since(t2)

	bmpW, bmpH := rFull.Image.Size()
	t.Logf("stage1=%.0fx%.0f (%v), full_css=%.0fx%.0f full_bmp=%dx%d (%v), dark_bmp=%v (%v)",
		r1.CSSWidth, r1.CSSHeight, d1,
		rFull.CSSWidth, rFull.CSSHeight, bmpW, bmpH, dFull,
		func() [2]int { w, h := rDark.Image.Size(); return [2]int{w, h} }(), dDark)

	// Verify useMaxWidth:false prevents collapsing the wide multi-subgraph flowchart.
	if rFull.CSSWidth < 800 {
		t.Fatalf("wide architecture diagram collapsed to narrow CSS width %.0f (want >= 800)", rFull.CSSWidth)
	}
	// Verify HiDPI capture produces sharper-than-1x pixels.
	if float64(bmpW) < float64(rFull.CSSWidth)*1.5 || float64(bmpH) < float64(rFull.CSSHeight)*1.5 {
		t.Fatalf("expected HiDPI bitmap (>1.5x CSS size), got css=%.0fx%.0f bmp=%dx%d",
			rFull.CSSWidth, rFull.CSSHeight, bmpW, bmpH)
	}
	// Verify the warm browser was booted only once across all 3 renders.
	defaultMermaidEngine.mu.Lock()
	boots := defaultMermaidEngine.bootCount - bootsBefore
	defaultMermaidEngine.mu.Unlock()
	if boots != 1 {
		t.Fatalf("expected warm renderer to reuse 1 browser boot, got %d", boots)
	}
}

func TestHealPartialMermaidStreaming(t *testing.T) {
	cases := []struct {
		name        string
		raw         string
		wantOK      bool
		wantContain []string
		wantAbsent  []string
	}{
		{
			name:   "header-only-not-drawable",
			raw:    "flowchart TB\n",
			wantOK: false,
		},
		{
			name:   "empty-subgraph-not-drawable",
			raw:    "flowchart TB\n    subgraph Clients[\"客户端\"]\n",
			wantOK: false,
		},
		{
			name:   "unclosed-subgraph-auto-closed",
			raw:    "flowchart TB\n    subgraph Clients[\"客户端\"]\n        GUI[\"kephal gui\"]\n        CLI[\"half",
			wantOK: true,
			wantContain: []string{
				"flowchart TB",
				"subgraph Clients",
				`GUI["kephal gui"]`,
				"\nend",
			},
			wantAbsent: []string{`CLI["half`},
		},
		{
			name:   "dangling-arrow-trimmed-and-subgraph-closed",
			raw:    "flowchart TB\n    subgraph A[\"Layer\"]\n        N1[\"One\"]\n        N1 -->\n",
			wantOK: true,
			wantContain: []string{
				`N1["One"]`,
				"\nend",
			},
			wantAbsent: []string{"N1 -->"},
		},
		{
			name:        "empty-trailing-second-subgraph-pruned",
			raw:         "flowchart TB\n    subgraph A[\"One\"]\n        N1[\"Node\"]\n    end\n    subgraph B[\"Two\"]\n",
			wantOK:      true,
			wantContain: []string{`N1["Node"]`},
			wantAbsent:  []string{`subgraph B`},
		},
		{
			name:   "sequence-alt-and-empty-else-healed",
			raw:    "sequenceDiagram\n    participant A\n    alt ok\n        A->>B: hello\n    else\n",
			wantOK: true,
			wantContain: []string{
				"sequenceDiagram",
				"A->>B: hello",
				"\nend",
			},
			wantAbsent: []string{"else"},
		},
		{
			name:   "er-open-entity-brace-closed",
			raw:    "erDiagram\n    USER {\n        int id PK\n        string name\n",
			wantOK: true,
			wantContain: []string{
				"erDiagram",
				"int id PK",
				"\n}",
			},
		},
		{
			name:   "state-composite-brace-closed",
			raw:    "stateDiagram-v2\n    state Active {\n        [*] --> Running\n",
			wantOK: true,
			wantContain: []string{
				"stateDiagram-v2",
				"[*] --> Running",
				"\n}",
			},
		},
		{
			name:   "unclosed-yaml-frontmatter-waits",
			raw:    "---\ntitle: Architecture\n",
			wantOK: false,
		},
		{
			name:   "xychart-waits-for-series",
			raw:    "xychart-beta\n    title \"Latency\"\n    x-axis [a, b, c]\n",
			wantOK: false,
		},
		{
			name:        "xychart-with-bar-draws",
			raw:         "xychart-beta\n    x-axis [a, b]\n    bar [10, 20]\n",
			wantOK:      true,
			wantContain: []string{"bar [10, 20]"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := healPartialMermaid(tc.raw)
			if ok != tc.wantOK {
				t.Fatalf("healPartialMermaid ok=%v, want %v (got=%q)", ok, tc.wantOK, got)
			}
			if !ok {
				return
			}
			for _, sub := range tc.wantContain {
				if !strings.Contains(got, sub) {
					t.Fatalf("healed output missing %q:\n%s", sub, got)
				}
			}
			for _, bad := range tc.wantAbsent {
				if strings.Contains(got, bad) {
					t.Fatalf("healed output unexpectedly contained %q:\n%s", bad, got)
				}
			}
		})
	}
}

func TestSafeMarkdownStreamEndMermaidFence(t *testing.T) {
	doc := strings.Join([]string{
		"架构说明：",
		"",
		"```mermaid",
		"flowchart TB",
		"    subgraph Clients[\"客户端\"]",
		"        GUI[\"kephal gui\"]",
		"    end",
		"    GUI --> App",
		"```",
		"",
		"后续说明。",
	}, "\n")

	prev := 0
	for i := 1; i <= len(doc); i++ {
		if i < len(doc) && !utf8.RuneStart(doc[i]) {
			continue
		}
		prefix := doc[:i]
		end := safeMarkdownStreamEnd(prefix, true)
		if end < prev {
			t.Fatalf("safeMarkdownStreamEnd shrank at i=%d: %d < %d", i, end, prev)
		}
		prev = end
	}

	// Mid-line inside ```mermaid must be held back until '\n'.
	midLine := "```mermaid\nflowchart TB\n    GUI[\"kephal"
	wantHeld := "```mermaid\nflowchart TB\n"
	if got := midLine[:safeMarkdownStreamEnd(midLine, true)]; got != wantHeld {
		t.Fatalf("mid-line mermaid safe prefix = %q, want %q", got, wantHeld)
	}
	// Complete line with '\n' is released immediately.
	completeLine := "```mermaid\nflowchart TB\n    GUI[\"kephal\"]\n"
	if got := safeMarkdownStreamEnd(completeLine, true); got != len(completeLine) {
		t.Fatalf("complete-line mermaid safeEnd = %d, want %d", got, len(completeLine))
	}
}

func makeMockDiagramResult(w, h int, fill color.RGBA) mermaidRenderResult {
	img := image.NewRGBA(image.Rect(0, 0, w*2, h*2))
	for y := 0; y < h*2; y++ {
		for x := 0; x < w*2; x++ {
			img.SetRGBA(x, y, fill)
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	bmp := ui.NewBitmap(img)
	return mermaidRenderResult{
		Image:     bmp,
		CSSWidth:  float32(w),
		CSSHeight: float32(h),
		PNGBytes:  buf.Bytes(),
	}
}

func TestMarkdownMermaidLiveDrawingAndLightboxViewer(t *testing.T) {
	clearMermaidCache()
	t.Cleanup(clearMermaidCache)

	var (
		mu             sync.Mutex
		renderedInputs []string
		failNext       bool
		frameA         = makeMockDiagramResult(640, 360, color.RGBA{40, 140, 220, 255})
		frameB         = makeMockDiagramResult(960, 540, color.RGBA{20, 170, 130, 255})
	)

	prevFn := mermaidRenderFn
	mermaidRenderFnMu.Lock()
	mermaidRenderFn = func(_ context.Context, source string, _ bool) (mermaidRenderResult, error) {
		mu.Lock()
		defer mu.Unlock()
		renderedInputs = append(renderedInputs, source)
		if failNext {
			failNext = false
			return mermaidRenderResult{}, errors.New("transient partial parse error")
		}
		if strings.Contains(source, "App") {
			return frameB, nil
		}
		return frameA, nil
	}
	mermaidRenderFnMu.Unlock()
	t.Cleanup(func() {
		mermaidRenderFnMu.Lock()
		mermaidRenderFn = prevFn
		mermaidRenderFnMu.Unlock()
	})

	s := demoDesktop()
	s.ctx = context.Background()
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	const runID = "mermaid-live-run"
	now := time.Now()
	s.snapshot.Runs = []domain.Run{
		{ID: runID, ThreadID: s.selected, Kind: "agent", State: domain.Running, StartedAt: now},
	}
	v := s.session(s.selected)
	v.history = nil

	setAssistantText := func(text string, running bool) {
		st := "completed"
		runState := domain.Completed
		if running {
			st = "running"
			runState = domain.Running
		}
		snap := s.snapshot
		snap.Runs = []domain.Run{
			{ID: runID, ThreadID: s.selected, Kind: "agent", State: runState, StartedAt: now},
		}
		snap.Timeline = []domain.Entry{
			{Seq: 1, ID: "m-in", RunID: runID, Kind: "input", Text: "画一下架构图"},
			{Seq: 2, ID: "m-out", RunID: runID, Kind: "assistant", Status: st, Text: text},
		}
		s.useSnapshot(s.selected, snap)
	}

	// Stage 1: Opening ```mermaid with only header streamed (block.Open == true).
	// Must render the Mermaid drawing card rather than dumping raw code.
	setAssistantText("架构图：\n\n```mermaid\nflowchart TB\n", true)
	tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if !tt.HasText("Mermaid · 流程图") || !tt.HasText("动态绘制中…") {
		t.Fatalf("expected live Mermaid drawing card on open fence, texts=%v", tt.Texts())
	}
	if tt.HasText("flowchart TB") {
		t.Fatalf("must NOT dump raw Mermaid code while live drawing, texts=%v", tt.Texts())
	}

	// Stage 2: Partial unclosed subgraph streamed while fence is STILL OPEN.
	// Healer auto-closes `end` and renders frameA dynamically!
	viewContext.Post(func() {
		setAssistantText("架构图：\n\n```mermaid\nflowchart TB\n    subgraph Clients[\"客户端\"]\n        GUI[\"kephal gui\"]\n", true)
	})
	waitForMermaidRender := func(wantCount int, shown func() bool) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			tt.Advance(20 * time.Millisecond)
			mu.Lock()
			n := len(renderedInputs)
			mu.Unlock()
			if n >= wantCount && shown() {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for Mermaid render %d to display", wantCount)
	}
	waitForMermaidRender(1, func() bool {
		_, ok := tt.AccessByRole(ui.RoleButton, "查看图表")
		return ok
	})

	mu.Lock()
	firstRendered := renderedInputs[0]
	mu.Unlock()
	if !strings.Contains(firstRendered, "\nend") {
		t.Fatalf("expected auto-healed partial diagram with closing 'end', got:\n%s", firstRendered)
	}

	// Diagram button must already be clickable WHILE streaming!
	diagBtn, ok := tt.AccessByRole(ui.RoleButton, "查看图表")
	if !ok || diagBtn.Bounds.W < 100 || diagBtn.Bounds.H < 60 {
		t.Fatalf("expected clickable live Mermaid diagram canvas, ok=%v bounds=%+v", ok, diagBtn.Bounds)
	}

	// Stage 3: Clicking the diagram opens Kephal's built-in Lightbox viewer!
	tt.ClickAt(diagBtn.Bounds.Center())
	tt.Frame()
	if !s.imageViewer.open || len(s.imageViewer.items) != 1 {
		t.Fatalf("clicking Mermaid diagram must open built-in image viewer, open=%v items=%d", s.imageViewer.open, len(s.imageViewer.items))
	}
	item := s.imageViewer.items[0]
	if item.Name != "Mermaid · 流程图" || item.Src != frameA.Image || item.OriginKey == "" {
		t.Fatalf("unexpected lightbox item: %+v", item)
	}
	if !strings.Contains(item.CopyText, "flowchart TB") {
		t.Fatalf("expected lightbox item to carry Mermaid CopyText, got %q", item.CopyText)
	}

	// Stage 4: While Lightbox is open, finish streaming the diagram (`block.Open == false`).
	// Verify the renderer updates to frameB AND live-updates the open Lightbox image!
	viewContext.Post(func() {
		setAssistantText("架构图：\n\n```mermaid\nflowchart TB\n    subgraph Clients[\"客户端\"]\n        GUI[\"kephal gui\"]\n    end\n    GUI --> App[\"Daemon\"]\n```\n", false)
	})
	tt.Advance(220 * time.Millisecond)
	waitForMermaidRender(2, func() bool {
		return s.imageViewer.open && len(s.imageViewer.items) == 1 && s.imageViewer.items[0].Src == frameB.Image
	})

	// Verify lightbox zoom & Esc close.
	beforeScale := s.imageViewer.scale
	tt.Key(0, ui.KeyEqual)
	tt.Frame()
	if s.imageViewer.scale <= beforeScale {
		t.Fatalf("expected '+' to zoom in Mermaid lightbox: before=%v after=%v", beforeScale, s.imageViewer.scale)
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if s.imageViewer.open {
		t.Fatal("expected Escape to close Mermaid lightbox")
	}

	// Stage 5: Toggle Source / Preview mode on the Mermaid card.
	if err := tt.Click("源码"); err != nil {
		t.Fatalf("clicking Source toggle failed: %v", err)
	}
	tt.Frame()
	if !tt.HasText("预览") {
		t.Fatalf("expected toggle label to switch to Preview after clicking Source, texts=%v", tt.Texts())
	}
	if err := tt.Click("预览"); err != nil {
		t.Fatalf("clicking Preview toggle failed: %v", err)
	}
	tt.Frame()
	if _, ok := tt.AccessByRole(ui.RoleButton, "查看图表"); !ok {
		t.Fatal("expected diagram canvas to return after toggling back to Preview")
	}
}

func TestFindMermaidBrowserFallback(t *testing.T) {
	// Smoke-check that findMermaidBrowser works whenever Chrome is present.
	if chrome, err := webcheck.FindChrome(); err == nil {
		got, ferr := findMermaidBrowser()
		if ferr != nil || got != chrome {
			t.Fatalf("findMermaidBrowser() = (%q, %v), want (%q, nil)", got, ferr, chrome)
		}
	}
}
