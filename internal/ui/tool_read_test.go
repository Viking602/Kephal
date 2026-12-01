package ui

import (
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestReadSummaryShowsExpandedFilenames(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	const command = "cat internal/terminal/{frame,parser}.go"
	e := domain.Entry{ID: "shell/read", Kind: "tool", Title: "Shell · " + command, Status: "completed (0)", OutputLines: 86}
	pt := s.classifyToolEntry(e)
	if pt.RawCommand != command || pt.FileKey != "" ||
		!slices.Equal(pt.ReadFiles, []string{"internal/terminal/frame.go", "internal/terminal/parser.go"}) {
		t.Fatalf("read paths %v, single target %q, command %q", pt.ReadFiles, pt.FileKey, pt.RawCommand)
	}
	tt := ui.NewTester(func(c *ui.Context) {
		p := resolvePalette("system", false, c.Preferences())
		s.renderCodexStepSummary(c, p, "read", pt, 1, false, 0, true)
	}, 520, 80)
	tt.Frame()
	if !tt.HasText("已读取 frame.go、parser.go") || tt.HasText("已读取 {frame,parser}.go") {
		t.Fatalf("visible read summary %v", tt.Texts())
	}
	again := s.classifyShellCommand("cat internal/terminal/parser.go", false, nil)
	both := []parsedTool{pt, again}
	if got := computeExploreGroupStats(nil, both, time.Now()).Files; got != 2 {
		t.Fatalf("explore group counted %d files", got)
	}
	if label, _, _, _, _ := s.summarizeToolGroup(both); label != "读取了 2 个文件" {
		t.Fatalf("group summary = %q", label)
	}
}

func TestShellReadNamesRespectQuotingAndOperands(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "en"
	for _, tc := range []struct{ cmd, want string }{
		{"cat 'dir/{frame,parser}.go'", "{frame,parser}.go"},
		{"cat dir/\\{a,b\\}.go", "{a,b}.go"},
		{"cat dir/\"{a,b}\".go", "{a,b}.go"},
		{"cat 'project dir'/{frame,parser}.go", "frame.go, parser.go"},
		{"cat dir/foo{,_test}.go", "foo.go, foo_test.go"},
		{"cat src/{app,{ui,vt}}{,_test}.go", "app.go, app_test.go, ui.go, ui_test.go, vt.go, vt_test.go"},
		{"cat -n -- a/x.go b/x.go a/x.go", "a/x.go, b/x.go"},
		{"cat a.go 2>/dev/null b.go", "a.go, b.go"},
		{"cat dir/{a,b}.go > 'output path' 2>&1", "a.go, b.go"},
		{"head -n 5 a.go b.go", "a.go, b.go"},
		{"sed -n '5,8p' dir/{a,b}.go", "a.go, b.go"},
		{"sed -n -e '5,8p' a.go b.go", "a.go, b.go"},
		{"Get-Content -LiteralPath 'dir/{a,b}.go'", "{a,b}.go"},
		{"/bin/zsh -lc 'cat dir/{frame,parser}.go'", "frame.go, parser.go"},
	} {
		t.Run(tc.cmd, func(t *testing.T) {
			pt := s.classifyShellCommand(tc.cmd, true, nil)
			if pt.Category != toolCatRead || pt.Object != tc.want || pt.Label != "Reading "+tc.want {
				t.Fatalf("category %s, object %q, label %q", pt.Category, pt.Object, pt.Label)
			}
		})
	}
	for _, cmd := range []string{"cat ${files}", "cat dir/{1..10000000}.go", "cat " + strings.Repeat("{a,b}", 16) + ".go", "/bin/dash -c 'cat {a,b}.go'"} {
		pt := s.classifyShellCommand(cmd, false, nil)
		if pt.Category != toolCatCommand || pt.FileKey != "" || len(pt.ReadFiles) != 0 {
			t.Fatalf("unresolved command %q produced paths %v, %q", cmd, pt.ReadFiles, pt.FileKey)
		}
	}
}
