package ui

import (
	"os"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"vortex/internal/domain"
	"github.com/egoist/mygo/ui"
)

func TestNormalizeMarkdownDirectivesCodexFileCitation(t *testing.T) {
	const rawWorkbookPath = "/Users/viking/Library/Application Support/akivli/worktrees/5b64fc2819665edd3690bee3/outputs/cpu-missing-20261124-gmbNZz/2026年11月CPU日报缺报主机.xlsx"
	const rawCitation = `:codex-file-citation{path="/Users/viking/Library/Application Support/akivli/worktrees/5b64fc2819665edd3690bee3/outputs/cpu-missing-20261124-gmbNZz/2026年11月CPU日报缺报主机.xlsx" artifact_kind="workbook" purpose="output"}`

	got := normalizeMarkdownDirectives(rawCitation)
	if strings.Contains(got, "codex-file-citation") || strings.Contains(got, "artifact_kind") {
		t.Fatalf("raw codex directive leaked: %q", got)
	}
	if !strings.HasPrefix(got, "[2026年11月CPU日报缺报主机.xlsx](file:///Users/viking/Library/Application%20Support/") || !strings.HasSuffix(got, ".xlsx)") {
		t.Fatalf("unexpected normalized link: %q", got)
	}
	// Round-trip the emitted destination through parseFileLinkDest to ensure spaces & CJK decode cleanly.
	destStart := strings.Index(got, "](")
	dest := got[destStart+2 : len(got)-1]
	parsed, ok := parseFileLinkDest(dest)
	if !ok || parsed.Path != rawWorkbookPath {
		t.Fatalf("parseFileLinkDest(%q) = (%+v, %v), want path=%q", dest, parsed, ok, rawWorkbookPath)
	}
	if fileIconForPath(parsed.Path) != fileIconSheet {
		t.Fatalf("expected spreadsheet icon for .xlsx path %q", parsed.Path)
	}
	if !isExternalOpenFilePath(parsed.Path) {
		t.Fatalf("expected .xlsx to open with OS default app instead of text workspace viewer")
	}

	cases := []struct {
		name      string
		in        string
		wantSub   []string
		forbidSub []string
	}{
		{
			name:      "inline-after-cjk-no-space",
			in:        "已生成文件:codex-file-citation{path=\"/tmp/a b/report (final).pdf\" purpose=\"output\" page_number=\"3\"}，请查收。",
			wantSub:   []string{"已生成文件[report (final).pdf · p.3](file:///tmp/a%20b/report%20%28final%29.pdf)，请查收。"},
			forbidSub: []string{":codex-file-citation"},
		},
		{
			name:      "leaf-double-colon-with-line-range",
			in:        `::codex-file-citation{path="internal/ui/file_icons.go" start_line="466" end_line="494" purpose="source"}`,
			wantSub:   []string{"[file_icons.go:466-494](internal/ui/file_icons.go#L466-L494)"},
			forbidSub: []string{"::codex-file-citation"},
		},
		{
			name:      "multiline-attributes-and-sheet",
			in:        ":codex-file-citation{path=\"/Users/viking/My Reports/cpu.xlsx\"\n  sheet_name=\"缺报明细\"\n  artifact_kind=\"workbook\"\n  purpose=\"output\"}",
			wantSub:   []string{"[cpu.xlsx · 缺报明细](file:///Users/viking/My%20Reports/cpu.xlsx)"},
			forbidSub: []string{":codex-file-citation", "artifact_kind"},
		},
		{
			name:      "explicit-bracket-label-and-windows-path",
			in:        `:codex-file-citation[11月缺报清单]{path="C:\Users\viking\My Docs\report.docx" purpose="output"}`,
			wantSub:   []string{"[11月缺报清单](file:///C:/Users/viking/My%20Docs/report.docx)"},
			forbidSub: []string{":codex-file-citation"},
		},
		{
			name:      "container-triple-colon-directive",
			in:        ":::codex-file-citation{path=\"/tmp/slides.pptx\" slide_number=\"5\"}\n季度复盘\n:::",
			wantSub:   []string{"[季度复盘 · Slide 5](file:///tmp/slides.pptx)"},
			forbidSub: []string{":::"},
		},
		{
			name:      "file-citation-short-name",
			in:        `参考 :file-citation{path="internal/ui/chat.go" line="42"} 实现。`,
			wantSub:   []string{"参考 [chat.go:42](internal/ui/chat.go#L42) 实现。"},
			forbidSub: []string{":file-citation"},
		},
		{
			name:      "unknown-codex-metadata-directive-fallback",
			in:        `已执行 :codex-terminal-citation{command="go test ./..."} 完成验证。`,
			wantSub:   []string{"已执行 `go test ./...` 完成验证。"},
			forbidSub: []string{":codex-terminal-citation"},
		},
		{
			name:      "inline-code-and-fenced-code-preserved",
			in:        "示例 ` :codex-file-citation{path=\"/tmp/a.xlsx\"} `：\n```markdown\n:codex-file-citation{path=\"/tmp/b.xlsx\"}\n```\n正文：:codex-file-citation{path=\"/tmp/c.xlsx\"}",
			wantSub:   []string{"` :codex-file-citation{path=\"/tmp/a.xlsx\"} `", "```markdown\n:codex-file-citation{path=\"/tmp/b.xlsx\"}\n```", "正文：[c.xlsx](file:///tmp/c.xlsx)"},
			forbidSub: []string{"正文：:codex-file-citation"},
		},
		{
			name:      "normal-colons-and-urls-untouched",
			in:        "输出如下: https://example.com/a:b 与 foo:codex-bar{x=1} 保持不变。",
			wantSub:   []string{"输出如下: https://example.com/a:b 与 foo:codex-bar{x=1} 保持不变。"},
			forbidSub: []string{"file:///"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			res := normalizeMarkdownDirectives(tc.in)
			for _, sub := range tc.wantSub {
				if !strings.Contains(res, sub) {
					t.Fatalf("normalizeMarkdownDirectives(%q)\n  got:  %q\n  want substring: %q", tc.in, res, sub)
				}
			}
			for _, bad := range tc.forbidSub {
				if strings.Contains(res, bad) {
					t.Fatalf("normalizeMarkdownDirectives(%q)\n  got:  %q\n  must not contain: %q", tc.in, res, bad)
				}
			}
		})
	}
}

func TestCodexFileCitationStreamingNeverLeaksRawDirectiveAndRendersLink(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)
	thID := s.selected
	runID := "stream-codex-citation"

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-4 * time.Second),
		StartedAt: now.Add(-4 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "cc/in", RunID: runID, Kind: "input", Title: "User", Text: "导出 2026年11月 CPU 日报缺报主机"},
		{Seq: 2, ID: "cc/asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "inProgress", Text: ""},
	}

	full := strings.Join([]string{
		"已整理完成并导出 Excel 报表：",
		"",
		`:codex-file-citation{path="/Users/viking/Library/Application Support/akivli/worktrees/5b64fc2819665edd3690bee3/outputs/cpu-missing-20261124-gmbNZz/2026年11月CPU日报缺报主机.xlsx" artifact_kind="workbook" purpose="output"}`,
		"",
		"另附分析源码：:codex-file-citation{path=\"internal/ui/file_icons.go\" line=\"466\" purpose=\"source\"}。",
	}, "\n")

	// 1. Unit-check safeMarkdownStreamEnd on every rune prefix of raw streaming text.
	for i := 1; i <= len(full); i++ {
		if i < len(full) && !utf8.RuneStart(full[i]) {
			continue
		}
		prefix := full[:i]
		norm := normalizeMarkdownDirectives(prefix)
		end := safeMarkdownStreamEnd(norm, true)
		shown := norm[:end]
		if strings.Contains(shown, ":codex-") || strings.Contains(shown, "artifact_kind") {
			t.Fatalf("prefix i=%d leaked raw directive: %q", i, shown)
		}
		if idx := strings.LastIndex(shown, "]("); idx >= 0 && !strings.Contains(shown[idx+2:], ")") {
			t.Fatalf("prefix i=%d exposed unclosed normalized link: %q", i, shown)
		}
	}

	// 2. End-to-end 144Hz streaming render test inside chat view.
	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	assertNoRawDirective := func(phase string) {
		t.Helper()
		for _, txt := range tt.Texts() {
			if strings.Contains(txt, "codex-file-citation") || strings.Contains(txt, "artifact_kind") || strings.Contains(txt, "purpose=") || strings.Contains(txt, "file:///") {
				t.Fatalf("%s: raw codex citation leaked into UI: %q", phase, txt)
			}
		}
	}

	for i := 0; i < len(full); i += 9 {
		end := min(i+9, len(full))
		for end < len(full) && !utf8.RuneStart(full[end]) {
			end++
		}
		v.history[1].Text = full[:end]
		s.timelineCache.rows = nil
		tt.Advance(7 * time.Millisecond)
		assertNoRawDirective("streaming")
	}

	v.history[1].Status = "completed"
	s.snapshot.Runs[0].State = domain.Completed
	s.timelineCache.rows = nil
	for frame := 0; frame < 180; frame++ {
		tt.Advance(7 * time.Millisecond)
		assertNoRawDirective("settling")
	}

	if !tt.HasText("2026年11月CPU日报缺报主机.xlsx") || !tt.HasText("file_icons.go:466") {
		t.Fatalf("expected clean rendered file citation links, got texts=%v", tt.Texts())
	}

	// Also verify cleanSubagentPreview strips codex file citation syntax down to clean filename.
	preview := cleanSubagentPreview("已导出 "+`:codex-file-citation{path="/tmp/a b/2026年11月CPU日报缺报主机.xlsx" purpose="output"}`, 80)
	if preview != "已导出 2026年11月CPU日报缺报主机.xlsx" {
		t.Fatalf("cleanSubagentPreview = %q, want %q", preview, "已导出 2026年11月CPU日报缺报主机.xlsx")
	}

	if dir := os.Getenv("AKIVLI_CITATION_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "codex-citation-light", tt)
	}
}
