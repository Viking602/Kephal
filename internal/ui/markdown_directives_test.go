package ui

import (
	"fmt"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"kephal/internal/app"
	"kephal/internal/domain"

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
	if !isBinaryFileFormat(parsed.Path) {
		t.Fatal("expected .xlsx to be treated as a binary file format")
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
	tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	assertNoRawDirective := func(phase string, offset int) {
		t.Helper()
		for _, txt := range tt.Texts() {
			if strings.Contains(txt, "codex-file-citation") || strings.Contains(txt, "artifact_kind") || strings.Contains(txt, "purpose=") || strings.Contains(txt, "file:///") {
				t.Fatalf("%s at byte %d: raw codex citation leaked into UI: %q", phase, offset, txt)
			}
		}
	}
	applyReply := func(text string, done bool) {
		viewContext.Post(func() {
			reply := v.history[1]
			reply.Text = text
			snap := s.snapshot
			if done {
				reply.Status = "completed"
				run := snap.Runs[0]
				run.State = domain.Completed
				snap.Runs = []domain.Run{run}
			}
			snap.Timeline = []domain.Entry{reply}
			snap.TimelineDelta = true
			s.useSnapshot(thID, snap)
		})
	}

	for i := 0; i < len(full); i += 9 {
		end := min(i+9, len(full))
		for end < len(full) && !utf8.RuneStart(full[end]) {
			end++
		}
		applyReply(full[:end], false)
		tt.Advance(7 * time.Millisecond)
		assertNoRawDirective("streaming", end)
	}

	applyReply(full, true)
	for frame := 0; frame < 180; frame++ {
		tt.Advance(7 * time.Millisecond)
		assertNoRawDirective("settling", len(full))
	}

	for _, label := range []string{"2026年11月CPU日报缺报主机.xlsx", "file_icons.go:466"} {
		if _, ok := tt.AccessByRole(ui.RoleLink, label); !ok {
			t.Fatalf("expected clean rendered file citation link %q, got texts=%v", label, tt.Texts())
		}
	}

	// Also verify cleanSubagentPreview strips codex file citation syntax down to clean filename.
	preview := cleanSubagentPreview("已导出 "+`:codex-file-citation{path="/tmp/a b/2026年11月CPU日报缺报主机.xlsx" purpose="output"}`, 80)
	if preview != "已导出 2026年11月CPU日报缺报主机.xlsx" {
		t.Fatalf("cleanSubagentPreview = %q, want %q", preview, "已导出 2026年11月CPU日报缺报主机.xlsx")
	}

}

func TestNormalizeGitHubMarkdownHTMLCursorBugbotAndDetails(t *testing.T) {
	raw := strings.Join([]string{
		"`githubIssueList` still falls through to the unauthenticated public REST API.",
		"",
		"<!-- DESCRIPTION END -->",
		"<!-- BUGBOT_BUG_ID: 9a541ef1-bd13-4156-9374-c2d227a462f8 -->",
		"<!-- LOCATIONS START",
		"internal/app/github_panel.go#L1584-L1667",
		"LOCATIONS END -->",
		`<div><a href="https://cursor.com/open?link=abc" target="_blank" rel="noopener noreferrer"><picture><source media="(prefers-color-scheme: dark)" srcset="https://cursor.com/assets/images/fix-in-cursor-dark.png"><source media="(prefers-color-scheme: light)" srcset="https://cursor.com/assets/images/fix-in-cursor-light.png"><img alt="Fix in Cursor" width="115" height="28" src="https://cursor.com/assets/images/fix-in-cursor-dark.png"></picture></a>&nbsp;<a href="https://cursor.com/agents?link=xyz" target="_blank" rel="noopener noreferrer"><picture><source media="(prefers-color-scheme: dark)" srcset="https://cursor.com/assets/images/fix-in-web-dark.png"><source media="(prefers-color-scheme: light)" srcset="https://cursor.com/assets/images/fix-in-web-light.png"><img alt="Fix in Web" width="99" height="28" src="https://cursor.com/assets/images/fix-in-web-dark.png"></picture></a></div>`,
		"",
		"<details><summary>More context</summary>Use <kbd>Cmd+K</kbd> and <strong>review</strong>.</details>",
		"",
		"<details>",
		"<summary>Additional Locations (1)</summary>",
		"",
		"- [`internal/app/cli_terminal.go#L257-L266`](https://github.com/Viking602/Akivili/blob/main/internal/app/cli_terminal.go#L257-L266)",
		"",
		"</details>",
		"",
		"<table><tr><th>File</th><th>Status</th></tr><tr><td>`workspace.go`</td><td>Ready</td></tr></table>",
		"",
		"```html",
		"<!-- preserved inside fence -->",
		"<div>keep raw</div>",
		"```",
		"Inline code `<!-- keep -->` stays intact.",
	}, "\n")

	lightOut := normalizeGitHubMarkdownHTML(raw, false)
	outsideFence := strings.Split(lightOut, "```html")[0]
	for _, forbidden := range []string{"DESCRIPTION END", "BUGBOT_BUG_ID", "LOCATIONS START", "<picture", "<source", "<div", "&nbsp;", "<details", "<summary"} {
		if strings.Contains(outsideFence, forbidden) {
			t.Fatalf("light normalization leaked raw HTML %q in:\n%s", forbidden, outsideFence)
		}
	}
	wantLight := []string{
		"[![Fix in Cursor](https://cursor.com/assets/images/fix-in-cursor-light.png)](https://cursor.com/open?link=abc)",
		"[![Fix in Web](https://cursor.com/assets/images/fix-in-web-light.png)](https://cursor.com/agents?link=xyz)",
		"**▸ More context**",
		"**▸ Additional Locations (1)**",
		"- [`internal/app/cli_terminal.go#L257-L266`](https://github.com/Viking602/Akivili/blob/main/internal/app/cli_terminal.go#L257-L266)",
		"| File | Status |",
		"| `workspace.go` | Ready |",
		"`Cmd+K`",
		"**review**",
		"<!-- preserved inside fence -->",
		"<div>keep raw</div>",
		"`<!-- keep -->`",
	}
	for _, want := range wantLight {
		if !strings.Contains(lightOut, want) {
			t.Fatalf("light normalization missing %q in:\n%s", want, lightOut)
		}
	}
	if w, h, ok := lookupMarkdownImageSizeHint("https://cursor.com/assets/images/fix-in-cursor-light.png"); !ok || w != 115 || h != 28 {
		t.Fatalf("expected size hint 115x28 for Fix in Cursor light badge, got (%v, %v, %v)", w, h, ok)
	}

	darkOut := normalizeGitHubMarkdownHTML(raw, true)
	if !strings.Contains(darkOut, "[![Fix in Cursor](https://cursor.com/assets/images/fix-in-cursor-dark.png)](https://cursor.com/open?link=abc)") {
		t.Fatalf("dark normalization must select dark <source> srcset, got:\n%s", darkOut)
	}

	// Render inside PR panel and verify zero raw HTML leaks & clickable badge pills render!
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = true
	s.page = wsPagePR
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	pv := s.panel(s.selected)
	pv.gh.ensureDefaults()
	pv.gh.repoSlug = "Viking602/Akivili"
	pv.gh.prLoaded = true
	pv.gh.prSelected = 2
	pv.gh.prDetail = &app.GitHubPRDetail{
		GitHubPRSummary: app.GitHubPRSummary{Number: 2, Title: "Test PR", State: "OPEN", Author: "Viking602"},
		RepoSlug:        "Viking602/Akivili",
		Body:            raw,
	}
	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tt, 900*time.Millisecond)

	for _, txt := range tt.Texts() {
		if strings.Contains(txt, "BUGBOT_BUG_ID") || strings.Contains(txt, "<picture") || strings.Contains(txt, "srcset=") || strings.Contains(txt, "DESCRIPTION END") || strings.Contains(txt, "<details") || strings.Contains(txt, "</details>") || strings.Contains(txt, "<summary>") {
			t.Fatalf("raw GitHub HTML leaked into rendered UI text: %q", txt)
		}
	}
	if !tt.HasText("Fix in Cursor") || !tt.HasText("Fix in Web") || !tt.HasText("Additional Locations (1)") {
		t.Fatalf("expected rendered clickable badge pills and details summary, got texts: %v", tt.Texts())
	}

	// Verify <details> starts COLLAPSED by default, expands on click, and collapses on second click!
	if tt.HasText("internal/app/cli_terminal.go#L257-L266") {
		t.Fatal("expected <details> body to start collapsed by default")
	}
	mustClick(t, tt, "Additional Locations (1)")
	settleFrames(t, tt, 600*time.Millisecond)
	if !tt.HasText("internal/app/cli_terminal.go#L257-L266") {
		t.Fatalf("expected <details> body to expand after clicking summary, visible texts: %v", tt.Texts())
	}
	mustClick(t, tt, "Additional Locations (1)")
	settleFrames(t, tt, 600*time.Millisecond)
	if tt.HasText("internal/app/cli_terminal.go#L257-L266") {
		t.Fatal("expected <details> body to collapse again after second click")
	}
}

func TestRemoteImageSSRFBlockingAndInFlightCachePreservation(t *testing.T) {
	blocked := []string{
		"http://cursor.com/assets/images/fix-in-cursor-light.png",
		"https://localhost/badge.png",
		"https://sub.localhost/badge.png",
		"https://127.0.0.1/badge.png",
		"https://169.254.169.254/latest/meta-data/",
		"https://10.0.0.5/internal.png",
		"https://192.168.1.10/router.png",
		"https://172.16.0.1/priv.png",
		"https://[::1]/loopback.png",
		"https://[::ffff:127.0.0.1]/mapped.png",
		"https://cursor.com:8443/custom-port.png",
		"https://user:pass@cursor.com/creds.png",
		"https://service.internal/secret.png",
	}
	for _, u := range blocked {
		if _, err := validateRemoteImageURL(u); err == nil {
			t.Fatalf("expected SSRF/untrusted URL %q to be blocked", u)
		}
		if isRemoteImageURL(u) {
			t.Fatalf("expected isRemoteImageURL(%q) == false", u)
		}
	}
	if _, err := validateRemoteImageURL("https://cursor.com/assets/images/fix-in-cursor-light.png"); err != nil {
		t.Fatalf("expected valid public HTTPS badge URL to pass: %v", err)
	}

	// Verify cache eviction strictly preserves in-flight remoteImgLoading entries.
	remoteImageMu.Lock()
	origCache := remoteImageCache
	origSeq := remoteImageSeq
	remoteImageCache = map[string]*remoteImageEntry{}
	remoteImageSeq = 0
	t.Cleanup(func() {
		remoteImageMu.Lock()
		remoteImageCache = origCache
		remoteImageSeq = origSeq
		remoteImageMu.Unlock()
	})

	inFlightURL := "https://cursor.com/assets/inflight.png"
	remoteImageCache[inFlightURL] = &remoteImageEntry{state: remoteImgLoading, lastUsed: 1}
	for i := 0; i < maxRemoteImageCacheSettled+10; i++ {
		remoteImageSeq = uint64(i + 2)
		remoteImageCache[fmt.Sprintf("https://cursor.com/assets/s-%d.png", i)] = &remoteImageEntry{
			state:    remoteImgReady,
			lastUsed: remoteImageSeq,
		}
	}
	evictSettledRemoteImagesLocked()
	if cur, ok := remoteImageCache[inFlightURL]; !ok || cur.state != remoteImgLoading {
		t.Fatalf("in-flight remote image entry was evicted: ok=%v cur=%+v", ok, cur)
	}
	if len(remoteImageCache) != maxRemoteImageCacheSettled+1 {
		t.Fatalf("expected %d settled + 1 in-flight entries, got %d", maxRemoteImageCacheSettled, len(remoteImageCache))
	}
	remoteImageMu.Unlock()
}
