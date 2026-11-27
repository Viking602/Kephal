package ui

import (
	"os"
	"strings"
	"testing"
	"time"

	"vortex/internal/domain"
	"github.com/egoist/mygo/ui"
	"vortex/internal/ui/kubai"
)

func TestV3ShellUnwrapAndToolClassification(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"

	// 1. Quoted Windows PowerShell path with doubled backslashes + UTF-8 boilerplate
	rawPS := `"C:\\WINDOWS\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -NoProfile -Command "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $OutputEncoding = [System.Text.Encoding]::UTF8; chcp 65001 > $null; Get-Content -Path 'internal/ui/chat.go' | Select-Object -Skip 94 -First 34"`
	unwrapped := unwrapShellCommand(rawPS)
	if strings.Contains(strings.ToLower(unwrapped), "powershell") || strings.Contains(unwrapped, "OutputEncoding") || strings.Contains(unwrapped, "chcp") {
		t.Fatalf("unwrapShellCommand leaked wrapper or UTF-8 boilerplate: %q", unwrapped)
	}
	ptRead := s.classifyShellCommand(rawPS, false, nil)
	if ptRead.Category != toolCatRead || !ptRead.IsExplore || ptRead.Object != "chat.go" || ptRead.ObjectSub != "L95–128" {
		t.Fatalf("unexpected PowerShell read classification: %+v", ptRead)
	}

	// 2. Read-only vs mutating git
	ptGitRO := s.classifyShellCommand("git status --short", false, nil)
	if ptGitRO.Category != toolCatGit || !ptGitRO.IsExplore {
		t.Fatalf("git status should be read-only explore git, got %+v", ptGitRO)
	}
	ptGitMut := s.classifyShellCommand(`git commit -m "fix"`, false, nil)
	if ptGitMut.Category != toolCatGit || ptGitMut.IsExplore {
		t.Fatalf("git commit must NOT be explore, got %+v", ptGitMut)
	}

	// 3. Build / vet & Go test classification
	ptBuild := s.classifyShellCommand("go build ./cmd/akivli", false, nil)
	if ptBuild.Category != toolCatBuild || !ptBuild.IsVerify {
		t.Fatalf("go build should be toolCatBuild+IsVerify, got %+v", ptBuild)
	}
	ptTest := s.classifyShellCommand("go test ./internal/ui -run TestFoo", false, nil)
	if ptTest.Category != toolCatTest || !ptTest.IsVerify {
		t.Fatalf("go test should be toolCatTest+IsVerify, got %+v", ptTest)
	}

	// 4. Python inline write script extracts touched files
	pyCmd := "python3 -c \"open('internal/ui/chat.go','w').write('x'); open('internal/ui/theme.go','w').write('y')\""
	ptPy := s.classifyShellCommand(pyCmd, false, nil)
	if ptPy.Category != toolCatScript || ptPy.Chip != "python" || len(ptPy.EditFiles) != 2 {
		t.Fatalf("python write script classification failed: %+v", ptPy)
	}

	// 5. MCP tool & sensitive redaction
	ptMCP := s.classifyToolEntry(domain.Entry{
		Kind: "tool", Title: "github / pull_request_read", Status: "completed",
		Text: `{"token":"sk-ant-1234567890abcdef","email":"alice@example.com"}`,
	})
	if ptMCP.Category != toolCatMCP || ptMCP.Object != "github / pull_request_read" {
		t.Fatalf("unexpected MCP classification: %+v", ptMCP)
	}
	redacted := redactSensitiveText("Bearer eyJhbGciOiJIUzI1NiJ9.abcdef and alice@example.com")
	if strings.Contains(redacted, "eyJhbGciOiJIUzI1NiJ9") || strings.Contains(redacted, "alice@example.com") {
		t.Fatalf("expected sensitive credentials redacted, got %q", redacted)
	}

	// 6. PowerShell here-string inline script & git -c flag stripping
	psHere := "@'\nimport sqlite3\nprint('ok')\n'@ | python -"
	if lines := countShellCommandLines(psHere); lines != 1 {
		t.Fatalf("expected PowerShell here-string to count as 1 logical command, got %d", lines)
	}
	ptHere := s.classifyShellCommand(psHere, false, nil)
	if ptHere.Category != toolCatScript || strings.Contains(ptHere.Object, "@'") || ptHere.Chip != "python" {
		t.Fatalf("PowerShell here-string leaked raw syntax or misclassified: %+v", ptHere)
	}
	ptGitC := s.classifyShellCommand("git -c core.safecrlf=false status --short", false, nil)
	if ptGitC.Category != toolCatGit || !ptGitC.IsExplore || !strings.HasPrefix(ptGitC.Object, "status") {
		t.Fatalf("git -c flag should resolve cleanly to read-only status, got %+v", ptGitC)
	}
}

func TestV3BenignNonZeroAndRealFailureExtraction(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	exit1 := 1
	exit2 := 2

	// 1. rg exit 1 with no regex error -> benign ("无匹配"), NOT real error
	ptRgEmpty := s.classifyToolEntry(domain.Entry{
		Kind: "tool", Title: `Shell · rg -n "not_found_symbol" internal/ui`,
		Status: "failed (1)", ExitCode: &exit1, Text: "",
	})
	if ptRgEmpty.IsRealError || !ptRgEmpty.IsBenign || ptRgEmpty.ResultText != "无匹配" {
		t.Fatalf("rg exit 1 should be benign '无匹配', got %+v", ptRgEmpty)
	}

	// 2. rg exit 2 with regex parse error -> real error!
	ptRgSyntax := s.classifyToolEntry(domain.Entry{
		Kind: "tool", Title: `Shell · rg -n "[unclosed" internal/ui`,
		Status: "failed (2)", ExitCode: &exit2, Text: "regex parse error: unclosed character class",
	})
	if !ptRgSyntax.IsRealError || ptRgSyntax.IsBenign {
		t.Fatalf("rg regex parse error should be real failure, got %+v", ptRgSyntax)
	}

	// 3. git diff --exit-code exit 1 -> benign ("有差异")
	ptGitDiff := s.classifyToolEntry(domain.Entry{
		Kind: "tool", Title: `Shell · git diff --exit-code HEAD`,
		Status: "failed (1)", ExitCode: &exit1, Text: "diff --git a/a.go b/a.go",
	})
	if ptGitDiff.IsRealError || !ptGitDiff.IsBenign || ptGitDiff.ResultText != "有差异" {
		t.Fatalf("git diff --exit-code exit 1 should be benign '有差异', got %+v", ptGitDiff)
	}

	// 4. Test-Path returning False -> benign ("不存在")
	ptTestPath := s.classifyToolEntry(domain.Entry{
		Kind: "tool", Title: `Shell · Test-Path dist/missing.exe`,
		Status: "failed (1)", ExitCode: &exit1, Text: "False",
	})
	if ptTestPath.IsRealError || !ptTestPath.IsBenign {
		t.Fatalf("Test-Path false should be benign, got %+v", ptTestPath)
	}

	// 5. Real go test failure -> parses TestInfo + ErrorTitle + ErrorKeyLines
	goTestOut := "=== RUN   TestOrderCancel\n    order_test.go:142: expected status=cancelled, got paid\n--- FAIL: TestOrderCancel (0.04s)\nFAIL\takivli/internal/order\t0.18s\nok  \takivli/internal/store\t0.22s\n"
	ptGoFail := s.classifyToolEntry(domain.Entry{
		Kind: "tool", Title: `Shell · go test ./...`,
		Status: "failed (1)", ExitCode: &exit1, Text: goTestOut,
	})
	if !ptGoFail.IsRealError || ptGoFail.TestInfo.Pass != 1 || len(ptGoFail.TestInfo.Failed) != 1 || ptGoFail.TestInfo.Failed[0] != "TestOrderCancel" {
		t.Fatalf("go test failure parsing mismatch: %+v", ptGoFail)
	}
	if !strings.Contains(ptGoFail.ErrorTitle, "TestOrderCancel") || len(ptGoFail.ErrorKeyLines) == 0 {
		t.Fatalf("expected extracted go test error title & key lines, got title=%q lines=%v", ptGoFail.ErrorTitle, ptGoFail.ErrorKeyLines)
	}
}

func TestV3TimelineGroupingRepeatParallelAndTurns(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	now := time.Now().UTC()
	thID := s.selected

	exit1 := 1
	s.snapshot.Runs = []domain.Run{
		{ID: "r-short", ThreadID: thID, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-40 * time.Second), FinishedAt: now.Add(-36 * time.Second)},
		{ID: "r-intr", ThreadID: thID, Kind: "agent", State: domain.Interrupted, StartedAt: now.Add(-25 * time.Second), FinishedAt: now.Add(-18 * time.Second)},
		{ID: "r-live", ThreadID: thID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-9 * time.Second)},
	}

	history := []domain.Entry{
		// Short completed turn (2 steps <= 3): must stay inline, NOT folded!
		{Seq: 1, ID: "s/in", RunID: "r-short", Kind: "input", Text: "检查版本"},
		{Seq: 2, ID: "s/t1", RunID: "r-short", Kind: "tool", Title: "Read", Status: "completed", Text: `{"path":"go.mod"}`},
		{Seq: 3, ID: "s/t2", RunID: "r-short", Kind: "tool", Title: "Shell · go version", Status: "completed (0)", Text: "go1.24"},
		{Seq: 4, ID: "s/asst", RunID: "r-short", Kind: "assistant", Title: "Codex", Status: "completed", Text: "当前 Go 版本为 1.24。"},

		// Interrupted turn (4 steps): must NEVER fold + must emit timelineRowInterruptedBar!
		{Seq: 5, ID: "i/in", RunID: "r-intr", Kind: "input", Text: "修复渲染并跑全量测试"},
		{Seq: 6, ID: "i/t1", RunID: "r-intr", Kind: "tool", Title: "Read", Status: "completed", Text: `{"path":"a.go"}`},
		{Seq: 7, ID: "i/t2", RunID: "r-intr", Kind: "tool", Title: "Read", Status: "completed", Text: `{"path":"b.go"}`},
		{Seq: 8, ID: "i/t3", RunID: "r-intr", Kind: "tool", Title: "Shell · go vet ./...", Status: "completed (0)", Text: ""},
		{Seq: 9, ID: "i/t4", RunID: "r-intr", Kind: "tool", Title: "Shell · go test ./...", Status: "inProgress", Text: ""},
		{Seq: 10, ID: "i/res", RunID: "r-intr", Kind: "result", Status: string(domain.Interrupted), Text: "Codex confirmed interruption."},

		// Live turn: ExploreGroup (2 reads) -> real error lifts out -> 2 repeated commands merge (×2) -> 2 parallel running steps -> bottom NowLine
		{Seq: 11, ID: "l/in", RunID: "r-live", Kind: "input", Text: "继续"},
		{Seq: 12, ID: "l/e1", RunID: "r-live", Kind: "tool", Title: "Read", Status: "completed", Text: `{"path":"c.go"}`},
		{Seq: 13, ID: "l/e2", RunID: "r-live", Kind: "tool", Title: "Grep", Status: "completed", Text: `{"pattern":"NewTester"}`},
		{Seq: 14, ID: "l/err", RunID: "r-live", Kind: "tool", Title: "Read", Status: "failed (1)", ExitCode: &exit1, Text: "no such file"},
		{Seq: 15, ID: "l/rep1", RunID: "r-live", Kind: "tool", Title: "Shell · go vet ./...", Status: "completed (0)", StartedAt: now.Add(-8 * time.Second), EndedAt: now.Add(-7 * time.Second)},
		{Seq: 16, ID: "l/rep2", RunID: "r-live", Kind: "tool", Title: "Shell · go vet ./...", Status: "completed (0)", StartedAt: now.Add(-6 * time.Second), EndedAt: now.Add(-5 * time.Second)},
		{Seq: 17, ID: "l/par1", RunID: "r-live", Kind: "tool", Title: "Shell · go test ./internal/ui", Status: "inProgress", StartedAt: now.Add(-4 * time.Second)},
		{Seq: 18, ID: "l/par2", RunID: "r-live", Kind: "tool", Title: "Shell · go build ./cmd/akivli", Status: "inProgress", StartedAt: now.Add(-3 * time.Second)},
	}

	rows := s.buildTimelineRows(thID, history)

	var shortFolded, intrHasBar, intrFolded, intrHasDupWorkHdr, foundLiveHeader, foundErrStandalone, foundPar2 bool
	var flatLiveSteps, nestedExploreGroups, mergedRepeatSteps int
	for _, r := range rows {
		if r.runID == "r-short" && r.kind == timelineRowWorkHeader && len(r.folded) > 0 {
			shortFolded = true
		}
		if r.runID == "r-intr" && r.kind == timelineRowWorkHeader {
			intrHasDupWorkHdr = true
		}
		if r.runID == "r-intr" && r.kind == timelineRowInterruptedBar {
			intrHasBar = true
			if len(r.folded) > 0 {
				intrFolded = true
			}
		}
		if r.runID == "r-live" && r.kind == timelineRowWorkHeader && r.isLive {
			foundLiveHeader = true
			for _, f := range r.folded {
				if f.kind == timelineRowToolGroup {
					nestedExploreGroups++
				}
				if f.kind == timelineRowToolStep {
					flatLiveSteps++
					if len(f.tools) > 1 {
						mergedRepeatSteps++
					}
					if len(f.tools) == 1 && f.tools[0].ID == "l/err" {
						foundErrStandalone = true
					}
					if f.parallelTotal == 2 {
						foundPar2 = true
					}
				}
			}
		}
	}
	if !shortFolded {
		t.Fatal("all completed turns (including short turns) must fold intermediate steps by default")
	}
	if intrHasDupWorkHdr || !intrFolded || !intrHasBar {
		t.Fatalf("interrupted turn must emit ONE unified InterruptedBar holding folded steps with no duplicate WorkHeader (dupHdr=%v folded=%v bar=%v)", intrHasDupWorkHdr, intrFolded, intrHasBar)
	}
	if !foundLiveHeader || flatLiveSteps != 7 || nestedExploreGroups != 0 || mergedRepeatSteps != 0 || !foundErrStandalone || !foundPar2 {
		t.Fatalf("live trace structure mismatch: liveHeader=%v flatSteps=%d nestedGroups=%d mergedRepeats=%d errStandalone=%v par2=%v",
			foundLiveHeader, flatLiveSteps, nestedExploreGroups, mergedRepeatSteps, foundErrStandalone, foundPar2)
	}
}

// TestV3BreathingTraceVisualShowcase renders and verifies all V1 Breathing Trace
// visual states (Active Live Trace, Turn Receipts & Interrupted Turn, Subagent Cards +
// Side Panel) in both Light and Dark appearances, saving PNGs when AKIVLI_V3_SNAPSHOT_DIR is set.
func TestV3BreathingTraceVisualShowcase(t *testing.T) {
	dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR")
	now := time.Now().UTC()
	exit1 := 1

	// ── Scenario A: Active Live V1 Breathing Trace (ExploreGroup + FlipSlot + FileChips + ErrorCard + LiveSlice + NowLine) ──
	{
		s := demoDesktop()
		s.prefs.Language = "zh-CN"
		s.prefs.Appearance = "light"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)

		thID := s.selected
		runID := "v3-live-run"
		s.snapshot.Runs = []domain.Run{{
			ID:        runID,
			ThreadID:  thID,
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-19 * time.Second),
			StartedAt: now.Add(-18 * time.Second),
		}}
		v := s.session(thID)
		v.history = []domain.Entry{
			{Seq: 1, ID: "a/in", RunID: runID, Kind: "input", Title: "User", Text: "修复订单取消状态机并发竞态并补齐单元测试"},
			{Seq: 2, ID: "a/think", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
				StartedAt: now.Add(-18 * time.Second), EndedAt: now.Add(-15 * time.Second),
				Text: "**定位订单取消的并发竞态路径**\n先核查 `order_service.go` 与 `payment_hook.go` 中的锁顺序，再验证 `TestOrderCancel`。"},
			// Completed ExploreGroup (2 reads + 1 search)
			{Seq: 3, ID: "a/r1", RunID: runID, Kind: "tool", Title: `Shell · "C:\\WINDOWS\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -Command "[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-Content internal/order/order_service.go | Select-Object -Skip 94 -First 34"`,
				Status: "completed (0)", StartedAt: now.Add(-15 * time.Second), EndedAt: now.Add(-14 * time.Second), Text: "func CancelOrder() {}"},
			{Seq: 4, ID: "a/s1", RunID: runID, Kind: "tool", Title: `Shell · rg -n "CancelOrder" internal/order`,
				Status: "failed (1)", ExitCode: &exit1, StartedAt: now.Add(-14 * time.Second), EndedAt: now.Add(-13 * time.Second), Text: ""},
			{Seq: 5, ID: "a/r2", RunID: runID, Kind: "tool", Title: `Read`, Status: "completed",
				StartedAt: now.Add(-13 * time.Second), EndedAt: now.Add(-12 * time.Second), Text: `{"path":"internal/order/payment_hook.go"}` + "\npackage order\n"},
			// Multi-file Edit with FileChips
			{Seq: 6, ID: "a/ed", RunID: runID, Kind: "tool", Title: "File changes", Status: "completed",
				StartedAt: now.Add(-12 * time.Second), EndedAt: now.Add(-10 * time.Second),
				Text: "internal/order/order_service.go\n@@ -1,2 +1,5 @@\n-old\n+mu.Lock()\n+defer mu.Unlock()\n+state = Cancelled\n\ninternal/order/payment_hook.go\n@@ -1,2 +1,3 @@\n-old2\n+if state == Cancelled { return }\n"},
			// Failed go test -> auto-expanded ErrorCard
			{Seq: 7, ID: "a/fail", RunID: runID, Kind: "tool", Title: "Shell · go test ./internal/order -run TestOrderCancel",
				Status: "failed (1)", ExitCode: &exit1, StartedAt: now.Add(-10 * time.Second), EndedAt: now.Add(-7 * time.Second),
				OutputLines: 48,
				Text:        "=== RUN   TestOrderCancel\n    order_test.go:142: expected status=cancelled, got paid\n--- FAIL: TestOrderCancel (0.04s)\nFAIL\takivli/internal/order\t0.18s\n"},
			// Live running go test >= 3s -> spinning ring + 3-line LiveSlice
			{Seq: 8, ID: "a/run", RunID: runID, Kind: "tool", Title: "Shell · go test -race ./internal/order ./internal/store",
				Status: "inProgress", StartedAt: now.Add(-5 * time.Second),
				OutputTail: "=== RUN   TestOrderCancelConcurrent\n=== RUN   TestOrderCancelConcurrent/webhook_race\n--- PASS: TestOrderCancelConcurrent (0.31s)",
				Text:       "=== RUN   TestOrderCancelConcurrent\n=== RUN   TestOrderCancelConcurrent/webhook_race\n--- PASS: TestOrderCancelConcurrent (0.31s)"},
		}

		tt := ui.NewTester(s.view, 1340, 1020)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Advance(500 * time.Millisecond)

		// Default live turn is collapsed into ONE unified calm bar (zero unasked expansion).
		testingCount := 0
		for _, txt := range tt.Texts() {
			if txt == "正在测试" {
				testingCount++
			}
		}
		if testingCount != 1 || !tt.HasText("调用了 6 个工具") || !tt.HasText("编辑了 1 次") || !tt.HasText("中断") {
			t.Fatalf("expected single collapsed live bar ('正在测试' + '调用了 6 个工具' + '编辑了 1 次' + '中断', count=%d), texts=%v", testingCount, tt.Texts())
		}
		if tt.HasText("go test -race") || tt.HasText("internal/order/order_service.go") {
			t.Fatalf("collapsed live tool bar must not display raw tool commands or file paths, texts=%v", tt.Texts())
		}
		if tt.HasText("2 个文件 · 1 次搜索") || tt.HasText("--- PASS: TestOrderCancelConcurrent (0.31s)") {
			t.Fatalf("live turn steps must stay collapsed by default until user clicks to expand, texts=%v", tt.Texts())
		}
		if dir != "" {
			saveSnapshot(t, dir, "v3-live-collapsed-light", tt)
			s.prefs.Appearance = "dark"
			tt.Advance(80 * time.Millisecond)
			saveSnapshot(t, dir, "v3-live-collapsed-dark", tt)
			s.prefs.Appearance = "light"
			tt.Advance(80 * time.Millisecond)
		}

		// User clicks the live work bar to inspect live steps on demand (flat Codex-style tool list, no ExploreGroup nesting).
		v.expanded["work-hdr/"+runID] = true
		tt.Advance(240 * time.Millisecond)

		if !tt.HasText("已读取 order_service.go") || !tt.HasText("已对“CancelOrder”进行搜索") || !tt.HasText("已读取 payment_hook.go") {
			t.Fatalf("expected flat Codex-style tool rows when live bar expanded, texts=%v", tt.Texts())
		}
		if !tt.HasText("Command failed (go test ./internal/order -run TestOrderCancel)") {
			t.Fatalf("expected Codex-style failed command row, texts=%v", tt.Texts())
		}
		if !tt.HasText("定位订单取消的并发竞态路径") || !tt.HasText("先核查 order_service.go") {
			t.Fatalf("expected reasoning text directly visible inline, texts=%v", tt.Texts())
		}
		if tt.HasText("order_test.go:142: expected status=cancelled, got paid") || tt.HasText("internal/order/order_service.go") {
			t.Fatalf("failed test output and multi-file edit chips must stay collapsed until clicked, texts=%v", tt.Texts())
		}
		if tt.HasText("TestOrderCancel 失败") || tt.HasText("1 失败") {
			t.Fatalf("expected no redundant error title banner or right-side failure badge, texts=%v", tt.Texts())
		}
		if tt.HasText("--- PASS: TestOrderCancelConcurrent (0.31s)") {
			t.Fatalf("running command must not auto-expand LiveSlice output until user clicks the step, texts=%v", tt.Texts())
		}
		if dir != "" {
			saveSnapshot(t, dir, "v3-live-trace-light", tt)
			s.prefs.Appearance = "dark"
			tt.Advance(80 * time.Millisecond)
			saveSnapshot(t, dir, "v3-live-trace-dark", tt)
			s.prefs.Appearance = "light"
		}
		// Clicking a failed step opens its flat borderless inspector on demand.
		v.expanded["a/fail"] = true
		tt.Advance(220 * time.Millisecond)
		if !tt.HasText("order_test.go:142: expected status=cancelled, got paid") {
			t.Fatalf("expected failed step output when user clicks to expand, texts=%v", tt.Texts())
		}
		if dir != "" {
			saveSnapshot(t, dir, "v3-expanded-inspector-light", tt)
		}
	}

	// ── Scenario B: Completed Turn Receipt + Short Turn Inline + Interrupted Turn Preserving Steps ──
	{
		s := demoDesktop()
		s.prefs.Language = "zh-CN"
		s.prefs.Appearance = "light"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)

		thID := s.selected
		s.snapshot.Runs = []domain.Run{
			{ID: "b-long", ThreadID: thID, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-90 * time.Second), FinishedAt: now.Add(-76 * time.Second)},
			{ID: "b-short", ThreadID: thID, Kind: "agent", State: domain.Completed, StartedAt: now.Add(-60 * time.Second), FinishedAt: now.Add(-57 * time.Second)},
			{ID: "b-intr", ThreadID: thID, Kind: "agent", State: domain.Interrupted, StartedAt: now.Add(-20 * time.Second), FinishedAt: now.Add(-12 * time.Second)},
		}
		v := s.session(thID)
		v.history = []domain.Entry{
			// 1. Long completed turn (5 steps -> folded into 32px TurnSummary receipt)
			{Seq: 1, ID: "b1/in", RunID: "b-long", Kind: "input", Title: "User", Text: "重构工具调用解析器并验证全量测试"},
			{Seq: 2, ID: "b1/t1", RunID: "b-long", Kind: "tool", Title: "Read", Status: "completed", Text: `{"path":"internal/ui/tool_activity.go"}`},
			{Seq: 3, ID: "b1/t2", RunID: "b-long", Kind: "tool", Title: "Read", Status: "completed", Text: `{"path":"internal/ui/chat.go"}`},
			{Seq: 4, ID: "b1/t3", RunID: "b-long", Kind: "tool", Title: "File changes", Status: "completed", Text: "internal/ui/tool_activity.go\n@@ -1 +1,3 @@\n+a\n+b\n"},
			{Seq: 5, ID: "b1/t4", RunID: "b-long", Kind: "tool", Title: "Shell · go test ./internal/ui", Status: "completed (0)", Text: "ok  \takivli/internal/ui\t1.2s"},
			{Seq: 6, ID: "b1/asst", RunID: "b-long", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成工具解析器升级，所有单元测试通过。"},

			// 2. Short turn (2 steps -> stays inline!)
			{Seq: 7, ID: "b2/in", RunID: "b-short", Kind: "input", Title: "User", Text: "顺便看下当前分支状态"},
			{Seq: 8, ID: "b2/t1", RunID: "b-short", Kind: "tool", Title: "Shell · git status --short", Status: "completed (0)", Text: ""},
			{Seq: 9, ID: "b2/asst", RunID: "b-short", Kind: "assistant", Title: "Codex", Status: "completed", Text: "当前工作区干净。"},

			// 3. Interrupted turn (never folds! keeps steps + bottom InterruptedBar with 继续)
			{Seq: 10, ID: "b3/in", RunID: "b-intr", Kind: "input", Title: "User", Text: "帮我编译 Windows 发布包并运行完整回归"},
			{Seq: 11, ID: "b3/t1", RunID: "b-intr", Kind: "tool", Title: "Shell · go vet ./...", Status: "completed (0)", StartedAt: now.Add(-19 * time.Second), EndedAt: now.Add(-17 * time.Second), Text: ""},
			{Seq: 12, ID: "b3/t2", RunID: "b-intr", Kind: "tool", Title: "Shell · go test -count=1 ./...", Status: "interrupted", StartedAt: now.Add(-17 * time.Second), EndedAt: now.Add(-12 * time.Second), Text: ""},
			{Seq: 13, ID: "b3/res", RunID: "b-intr", Kind: "result", Status: string(domain.Interrupted), Text: "Codex confirmed interruption."},
		}

		tt := ui.NewTester(s.view, 1340, 1020)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()

		if !tt.HasText("已工作 14 秒") || !tt.HasText("编辑 1 个文件") || tt.HasText("验证通过") {
			t.Fatalf("expected clean TurnSummary receipt without 验证通过 chip, texts=%v", tt.Texts())
		}
		if !tt.HasText("继续") || !tt.HasText("已完成 2 步") {
			t.Fatalf("expected V1 InterruptedBar with 已完成 2 步 + 继续, texts=%v", tt.Texts())
		}
		if dir != "" {
			saveSnapshot(t, dir, "v3-turns-light", tt)
		}
	}

	// ── Scenario C: V1 SubagentCard + SubagentGroup + 448px Right-Side SubagentPanel ──
	{
		s := demoDesktop()
		s.prefs.Language = "zh-CN"
		s.prefs.Appearance = "light"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)

		thID := s.selected
		runID := "v3-sub-run"
		s.snapshot.Runs = []domain.Run{{
			ID:        runID,
			ThreadID:  thID,
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-22 * time.Second),
			StartedAt: now.Add(-21 * time.Second),
		}}
		v := s.session(thID)
		v.history = []domain.Entry{
			{Seq: 1, ID: "c/in", RunID: runID, Kind: "input", Title: "User", Text: "并行排查认证中间件和前端路由守卫"},
			{Seq: 2, ID: "c/sub1", RunID: runID, Kind: "tool", Title: "Agent", Status: "completed",
				StartedAt: now.Add(-20 * time.Second), EndedAt: now.Add(-9 * time.Second),
				Text: `{"nickname":"AuthAuditor","agentPath":"/root/auth_audit","description":"审查 JWT 刷新链路","model":"claude-sonnet-4-6","effort":"high","prompt":"检查 internal/auth 下所有 JWT 校验与过期刷新逻辑，确认是否存在竞态。","_stepCount":5,"_steps":[{"tool":"Glob","target":"internal/auth/**/*.go"},{"tool":"Read","target":"internal/auth/jwt.go"},{"tool":"Grep","target":"RefreshToken"},{"tool":"Read","target":"internal/auth/middleware.go"},{"tool":"Bash","target":"go test ./internal/auth"}]}` + "\n已完成审计：发现 `middleware.go:88` 在并发刷新令牌时未加单飞锁，建议引入 `singleflight.Group` 避免重复签发。"},
			{Seq: 3, ID: "c/sub2", RunID: runID, Kind: "tool", Title: "Agent", Status: "inProgress",
				StartedAt: now.Add(-14 * time.Second),
				Text:      `{"nickname":"RouteScanner","agentPath":"/root/route_scan","description":"扫描前端路由权限守卫","model":"gpt-5.4","effort":"medium","executorAgent":"codex","prompt":"遍历前端路由表，核对所有需要鉴权的页面是否正确接入 beforeEach 守卫。","_stepCount":3,"_steps":[{"tool":"Glob","target":"src/router/**"},{"tool":"Read","target":"src/router/guard.ts"},{"tool":"Grep","target":"requiresAuth"}]}`},
		}

		tt := ui.NewTester(s.view, 1420, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()

		// Content-first: collapsed work bar exposes the quiet "2 个子智能体" chip without cluttering main prose.
		if !tt.HasText("2 个子智能体") {
			t.Fatalf("expected compact '2 个子智能体' chip on live work bar, texts=%v", tt.Texts())
		}

		// Expand work trace and click the compact AuthAuditor row directly to open the 448px right-side SubagentPanel
		v.expanded["work-hdr/"+runID] = true
		tt.Frame()
		if err := tt.Click("AuthAuditor"); err != nil {
			t.Fatalf("expected compact 'AuthAuditor' row inside expanded trace, err=%v", err)
		}
		tt.Frame()
		if !s.subagentPanelOpen || s.selectedSubagentID != "c/sub1" {
			t.Fatalf("expected clicking AuthAuditor row to open SubagentPanel for c/sub1, open=%v sel=%q", s.subagentPanelOpen, s.selectedSubagentID)
		}
		if !tt.HasText("子智能体") || !tt.HasText("查看中") || !tt.HasText("1/2") {
			t.Fatalf("expected redesigned SubagentPanel header & highlight badge, texts=%v", tt.Texts())
		}
		if dir != "" {
			saveSnapshot(t, dir, "v3-subagent-panel-light", tt)
			s.prefs.Appearance = "dark"
			tt.Frame()
			saveSnapshot(t, dir, "v3-subagent-panel-dark", tt)
		}

		// Ctrl+] switches to the second subagent tab!
		tt.Key(ui.Cmd, ui.KeyBracketRight)
		tt.Frame()
		if s.selectedSubagentID != "c/sub2" {
			t.Fatalf("Cmd+] should cycle to c/sub2, got %q", s.selectedSubagentID)
		}
	}

	// ── Scenario D: All 6 Per-Activity Particle Effects (52px Showcase Pills + 18px Live Trace Rows) ──
	if dir != "" {
		for _, tc := range []struct {
			name string
			dark bool
		}{
			{"v3-particle-effects-light", false},
			{"v3-particle-effects-dark", true},
		} {
			p := resolvePalette("spring-missive", tc.dark, ui.Preferences{})
			type effectSpec struct {
				key   string
				zh    string
				en    string
				sub   string
				agent string
				phase orbPhase
				t     float64
			}
			specs := []effectSpec{
				{"think", "思考中", "Thinking · Orbit", "core + tilted ring", "codex", phaseThinking, 2.2},
				{"search", "正在搜索", "Searching · Meridian", "radar scan globe", "codex", phaseToolSearch, 1.35},
				{"edit", "正在编辑", "Shaping · Morph", "△ → □ → ○ → ◇", "claude", phaseToolEdit, 0.25},
				{"edit2", "正在写入", "Shaping · Square", "outline morphing", "claude", phaseToolEdit, 1.85},
				{"test", "正在测试", "Solving · Bands", "scramble & snap", "agy", phaseToolTest, 1.45},
				{"shell", "正在运行", "Working · Orbits", "3 crossing tracks", "codex", phaseToolShell, 2.1},
				{"web", "正在检索", "Listening · Wave", "rolling lat rings", "agy", phaseToolWeb, 1.9},
			}
			tt := ui.NewTester(func(c *ui.Context) {
				ui.Column(c).Fill().Padding(24).Gap(20).Background(p.Canvas).Children(func() {
					ui.Text(c, "Akivili · Per-Activity 3D Particle Orbs (52px Pill & 18px Inline Trace)").
						FontSize(16).FontWeight(650).TextColor(p.Text)

					// Row 1: 52px Pill Gallery (inspired by Jakub Antalik's Thinking Orbs)
					ui.Row(c).FillWidth().Wrap().Gap(12).Children(func() {
						for _, sp := range specs {
							ui.Row(c.Key("pe-pill-"+sp.key)).Height(68).Padding(0, 18, 0, 10).Gap(12).
								Radius(999).AlignItems(ui.Center).Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
								ui.Box(c).Size(52, 52).Center().Shrink(0).Children(func() {
									agentOrb(c, "pe-big-"+sp.key, sp.agent, sp.phase, 52, false, agentOrbOpts{
										Dark:         p.Dark,
										DisableAura:  true,
										UseFixedTime: true,
										FixedTime:    sp.t,
									}, ui.Element{}, 0, 0)
								})
								ui.Column(c).Gap(2).Children(func() {
									ui.Text(c, sp.zh).FontSize(14).FontWeight(620).TextColor(p.Text).SingleLine()
									ui.Text(c, sp.en).FontSize(11).TextColor(p.TextMuted).SingleLine()
									ui.Text(c, sp.sub).FontSize(10).TextColor(p.TextSubtle).SingleLine()
								})
							})
						}
					})

					// Row 2: Live 18px Inline V1 Breathing Trace Rows (all 6 activities stacked!)
					ui.Column(c).FillWidth().Padding(14, 16).Gap(4).Radius(12).
						Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
						ui.Text(c, "V1 Breathing Trace · 18px 行内实时粒子态").FontSize(12).FontWeight(600).TextColor(p.TextSubtle)
						rows := []struct {
							key, verb, obj, meta, agent string
							phase                       orbPhase
							t                           float64
						}{
							{"r-think", "思考中", "分析并发锁顺序与重入边界", "3.0s", "codex", phaseThinking, 2.2},
							{"r-explore", "正在探索", "3 个文件 · 2 次搜索", "2.1s", "codex", phaseToolSearch, 1.35},
							{"r-search", "正在搜索", "CancelOrder  internal/order", "1.4s", "codex", phaseToolSearch, 0.9},
							{"r-edit", "正在编辑", "order_service.go", "+12 -3", "claude", phaseToolEdit, 0.25},
							{"r-test", "正在测试", "go test -race ./internal/order ./internal/store", "5.0s", "agy", phaseToolTest, 1.45},
							{"r-shell", "正在运行", "git diff --stat HEAD", "1.8s", "codex", phaseToolShell, 2.1},
							{"r-web", "正在检索", "github / pull_request_read", "2.4s", "agy", phaseToolWeb, 1.9},
						}
						for _, rw := range rows {
							ui.Row(c.Key("pe-row-"+rw.key)).FillWidth().Height(28).Padding(0, 6, 0, 4).
								Gap(8).AlignItems(ui.Center).Children(func() {
								ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
									agentOrb(c, "pe-sm-"+rw.key, rw.agent, rw.phase, 18, false, agentOrbOpts{
										Dark:         p.Dark,
										DisableAura:  true,
										UseFixedTime: true,
										FixedTime:    rw.t,
									}, ui.Element{}, 0, 0)
								})
								ui.Text(c, rw.verb).FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
								ui.Text(c, rw.obj).Font(defaultAppFont).FontSize(12).TextColor(p.TextMuted).SingleLine().Grow(1).MinWidth(0)
								ui.Text(c, rw.meta).Font(defaultAppFont).FontSize(11).TextColor(p.RunAccent).SingleLine().Shrink(0)
							})
						}
					})
				})
			}, 1120, 540)
			tt.Frame()
			saveSnapshot(t, dir, tc.name, tt)
		}
	}
}

func TestV3PerActivityParticleEffects(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.snapshot.Approvals = nil
	now := time.Now().UTC()

	// 1. Every tool category maps to its corresponding semantic orbPhase & procedural particle loop.
	catCases := []struct {
		name      string
		entry     domain.Entry
		wantPhase orbPhase
		wantLoop  orbLoop
	}{
		{"grep-search", domain.Entry{Kind: "tool", Title: "Grep", Status: "inProgress", Text: `{"pattern":"agentOrb"}`}, phaseToolSearch, loopMeridian},
		{"read-file", domain.Entry{Kind: "tool", Title: "Read", Status: "inProgress", Text: `{"path":"internal/ui/chat.go"}`}, phaseToolSearch, loopMeridian},
		{"list-dir", domain.Entry{Kind: "tool", Title: "Glob", Status: "inProgress", Text: `{"pattern":"*.go"}`}, phaseToolSearch, loopMeridian},
		{"edit-file", domain.Entry{Kind: "tool", Title: "File changes", Status: "inProgress", Text: "internal/ui/chat.go\n@@ -1 +1 @@\n-a\n+b\n"}, phaseToolEdit, loopShape},
		{"go-test", domain.Entry{Kind: "tool", Title: "Shell · go test ./internal/ui", Status: "inProgress"}, phaseToolTest, loopSolve},
		{"go-build", domain.Entry{Kind: "tool", Title: "Shell · go build ./cmd/akivli", Status: "inProgress"}, phaseToolTest, loopSolve},
		{"shell-cmd", domain.Entry{Kind: "tool", Title: "Shell · npm run dev", Status: "inProgress"}, phaseToolShell, loopOrbitWork},
		{"web-fetch", domain.Entry{Kind: "tool", Title: "WebSearch", Status: "inProgress", Text: `{"query":"thinking orbs"}`}, phaseToolWeb, loopListen},
		{"mcp-call", domain.Entry{Kind: "tool", Title: "github / pull_request_read", Status: "inProgress", Text: `{}`}, phaseToolWeb, loopListen},
	}
	for _, tc := range catCases {
		pt := s.classifyToolEntry(tc.entry)
		gotPhase := toolCategoryOrbPhase(pt)
		if gotPhase != tc.wantPhase {
			t.Errorf("%s: toolCategoryOrbPhase = %d, want %d (cat=%v)", tc.name, gotPhase, tc.wantPhase, pt.Category)
		}
		pr := resolveOrbParams("codex", gotPhase, domain.EffortDefault)
		if pr.Loop != tc.wantLoop {
			t.Errorf("%s: resolveOrbParams loop = %d, want %d", tc.name, pr.Loop, tc.wantLoop)
		}
	}

	// 2. deriveNowLineState propagates the active tool's exact orbPhase instead of flattening to shell.
	th := s.snapshot.Threads[0]
	run := domain.Run{ID: "now-phase-run", ThreadID: th.ID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-4 * time.Second)}
	for _, tc := range catCases {
		e := tc.entry
		e.ID = "e-" + tc.name
		e.RunID = run.ID
		e.StartedAt = now.Add(-2 * time.Second)
		kind, _, ph, _ := s.deriveNowLineState(th, run, []domain.Entry{e}, now)
		if kind != nowKindExec || ph != tc.wantPhase {
			t.Errorf("deriveNowLineState(%s) = (kind=%s, phase=%d), want (exec, %d)", tc.name, kind, ph, tc.wantPhase)
		}
	}

	// 3. Settled trace (incl. consecutive settled thoughts + interleaved commentary + PowerShell here-string + git -c)
	//    must collapse consecutive thoughts, align cleanly with zero cards/bars, and settle strictly to 0 FPS.
	sSettled := demoDesktop()
	sSettled.prefs.Language = "zh-CN"
	sSettled.prefs.Appearance = "light"
	sSettled.prefs.ShowWorkspace = false
	sSettled.prefs.ShowChecks = false
	sSettled.snapshot.Approvals = nil
	sSettled.probes = seedHUDProbes(now)
	thID := sSettled.selected
	sSettled.snapshot.Runs = []domain.Run{{
		ID: "settled-0fps-run", ThreadID: thID, Kind: "agent", State: domain.Completed,
		StartedAt: now.Add(-53 * time.Second), FinishedAt: now.Add(-1 * time.Second),
	}}
	vSettled := sSettled.session(thID)
	vSettled.history = []domain.Entry{
		{Seq: 1, ID: "z/in", RunID: "settled-0fps-run", Kind: "input", Text: "检查分支状态并运行测试和 Windows 构建"},
		{Seq: 2, ID: "z/th1", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-52 * time.Second), EndedAt: now.Add(-49 * time.Second), Text: "Checking workspace branch status"},
		{Seq: 3, ID: "z/th2", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-49 * time.Second), EndedAt: now.Add(-46 * time.Second), Text: "Preparing git & build verification"},
		{Seq: 4, ID: "z/cm1", RunID: "settled-0fps-run", Kind: "assistant", Title: "Codex", Status: "completed", Text: "我会在 `D:\\code\\Akivili` 检查分支状态，随后运行测试和 Windows 构建。"},
		{Seq: 5, ID: "z/g1", RunID: "settled-0fps-run", Kind: "tool", Title: "Shell · git rev-parse --abbrev-ref HEAD", Status: "completed (0)", StartedAt: now.Add(-45 * time.Second), EndedAt: now.Add(-44 * time.Second)},
		{Seq: 6, ID: "z/sh1", RunID: "settled-0fps-run", Kind: "tool", Title: "Shell · @'\nimport sqlite3\nprint(1)\n'@ | python -", Status: "completed (0)", StartedAt: now.Add(-44 * time.Second), EndedAt: now.Add(-42 * time.Second)},
		{Seq: 7, ID: "z/sr1", RunID: "settled-0fps-run", Kind: "tool", Title: "Shell · rg -n \"breathing\" internal/ui", Status: "completed (0)", StartedAt: now.Add(-42 * time.Second), EndedAt: now.Add(-40 * time.Second), Text: "a.go:1:x\nb.go:2:y\n"},
		{Seq: 8, ID: "z/cm2", RunID: "settled-0fps-run", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已核对改动，开始编译与单元测试。"},
		{Seq: 9, ID: "z/bd1", RunID: "settled-0fps-run", Kind: "tool", Title: "Shell · go build ./cmd/akivli", Status: "completed (0)", StartedAt: now.Add(-39 * time.Second), EndedAt: now.Add(-34 * time.Second)},
		{Seq: 10, ID: "z/ts1", RunID: "settled-0fps-run", Kind: "tool", Title: "Shell · go test ./internal/ui", Status: "completed (0)", StartedAt: now.Add(-34 * time.Second), EndedAt: now.Add(-26 * time.Second), Text: "ok  \takivli/internal/ui\t8.0s"},
		{Seq: 11, ID: "z/g2", RunID: "settled-0fps-run", Kind: "tool", Title: "Shell · git -c core.safecrlf=false status --short", Status: "completed (0)", StartedAt: now.Add(-26 * time.Second), EndedAt: now.Add(-25 * time.Second)},
		// 6 consecutive thoughts (incl. polling filler) -> must collapse into 1 crisp row!
		{Seq: 12, ID: "z/p1", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-24 * time.Second), EndedAt: now.Add(-21 * time.Second), Text: "Verifying Windows GUI subsystem & binary output"},
		{Seq: 13, ID: "z/p2", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-21 * time.Second), EndedAt: now.Add(-19 * time.Second), Text: "Polling test task status"},
		{Seq: 14, ID: "z/p3", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-19 * time.Second), EndedAt: now.Add(-16 * time.Second), Text: "Polling test output"},
		{Seq: 15, ID: "z/p4", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-16 * time.Second), EndedAt: now.Add(-14 * time.Second), Text: "Waiting on final pass"},
		{Seq: 16, ID: "z/p5", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-14 * time.Second), EndedAt: now.Add(-11 * time.Second), Text: "Waiting on build check"},
		{Seq: 17, ID: "z/p6", RunID: "settled-0fps-run", Kind: "reasoning", Status: "completed", StartedAt: now.Add(-11 * time.Second), EndedAt: now.Add(-8 * time.Second), Text: "Awaiting completion"},
		{Seq: 18, ID: "z/as", RunID: "settled-0fps-run", Kind: "assistant", Title: "Codex", Status: "completed", Text: "测试与 Windows 构建均已通过。"},
	}
	// First render collapsed: settled turn folds intermediate process (thoughts, preambles, tools)
	// into ONE TurnSummary receipt ("已工作 52 秒"), keeping ONLY the final reply visible and 0 FPS.
	tz := ui.NewTester(sSettled.view, 1280, 960)
	tz.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tz.Advance(450 * time.Millisecond)
	if tz.FramePending() {
		t.Fatal("settled trace must settle strictly to 0 FPS")
	}
	if !tz.HasText("已工作 52 秒") || !tz.HasText("测试与 Windows 构建均已通过。") {
		t.Fatalf("settled turn must show collapsed work receipt and final output, texts=%v", tz.Texts())
	}
	if tz.HasText("Checking workspace branch status") || tz.HasText("已核对改动，开始编译与单元测试。") {
		t.Fatalf("settled turn must fold intermediate process behind work receipt by default, texts=%v", tz.Texts())
	}

	// Expand the settled work receipt to verify grouped thoughts, preambles, PowerShell here-string cleanup, and 0 FPS settle.
	vSettled.expanded["work-hdr/settled-0fps-run"] = true
	tz.Frame()
	tz.Advance(450 * time.Millisecond)
	if tz.FramePending() {
		t.Fatal("expanded settled trace must settle strictly to 0 FPS")
	}
	if !tz.HasText("Verifying Windows GUI subsystem & binary output") || !tz.HasText("6 段") || !tz.HasText("已核对改动，开始编译与单元测试。") {
		t.Fatalf("expected expanding settled receipt to reveal grouped thoughts and intermediate prose, texts=%v", tz.Texts())
	}
	if tz.HasText("@'") {
		t.Fatalf("raw PowerShell here-string leaked into trace: %v", tz.Texts())
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "v3-real-trace-light", tz)
		sSettled.prefs.Appearance = "dark"
		tz.Frame()
		saveSnapshot(t, dir, "v3-real-trace-dark", tz)
	}
}

func TestInterleavedProseNeverFoldsAndSmoothStreaming(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)
	thID := s.selected

	// 1. Live multi-segment turn: BOTH reasoning AND assistant prose must stay visible inline,
	//    NEVER swallowed into a turn-level collapse; ONLY tool segments fold.
	liveRunID := "interleaved-live"
	s.snapshot.Runs = []domain.Run{{
		ID: liveRunID, ThreadID: thID, Kind: "agent", State: domain.Running,
		StartedAt: now.Add(-12 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "il/in", RunID: liveRunID, Kind: "input", Title: "User", Text: "帮我检查系统环境并查询配置"},
		{Seq: 2, ID: "il/th1", RunID: liveRunID, Kind: "reasoning", Status: "completed", StartedAt: now.Add(-12 * time.Second), EndedAt: now.Add(-10 * time.Second), Text: "先确认运行平台，看看是 macOS 还是 Linux。"},
		{Seq: 3, ID: "il/a1", RunID: liveRunID, Kind: "assistant", Title: "AGY", Status: "completed", Text: "好，我先检查一下当前机器的运行环境。"},
		{Seq: 4, ID: "il/t1", RunID: liveRunID, Kind: "tool", Title: "Shell · uname -a", Status: "completed (0)", StartedAt: now.Add(-9 * time.Second), EndedAt: now.Add(-8 * time.Second), Text: "Darwin arm64"},
		{Seq: 5, ID: "il/a2", RunID: liveRunID, Kind: "assistant", Title: "AGY", Status: "completed", Text: "确认是 macOS arm64，接下来查看详细配置文件。"},
		{Seq: 6, ID: "il/t2", RunID: liveRunID, Kind: "tool", Title: "Read", Status: "inProgress", StartedAt: now.Add(-3 * time.Second), Text: `{"path":"internal/ui/chat.go"}`},
	}

	rows := s.buildTimelineRows(thID, v.history)
	var inlineAsst, inlineReason, workBars, liveBars int
	for _, r := range rows {
		if r.runID != liveRunID {
			continue
		}
		if r.kind == timelineRowEntry && r.entry.Kind == "assistant" {
			inlineAsst++
			if r.isStreaming {
				t.Fatalf("earlier assistant %q before running tool must not be marked isStreaming", r.entry.ID)
			}
		}
		if r.kind == timelineRowEntry && r.entry.Kind == "reasoning" {
			inlineReason++
		}
		if r.kind == timelineRowWorkHeader {
			workBars++
			if r.isLive {
				liveBars++
			}
			for _, f := range r.folded {
				if f.kind == timelineRowEntry && (f.entry.Kind == "assistant" || f.entry.Kind == "reasoning") {
					t.Fatalf("%s %q must NEVER be folded inside tool bar %q", f.entry.Kind, f.entry.ID, r.key)
				}
			}
		}
	}
	if inlineAsst != 2 || inlineReason != 1 || workBars != 2 || liveBars != 1 {
		t.Fatalf("expected 2 inline assistant rows, 1 inline reasoning row, 2 tool segment bars, 1 live bar; got asst=%d reason=%d bars=%d live=%d", inlineAsst, inlineReason, workBars, liveBars)
	}

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Advance(400 * time.Millisecond)

	if !tt.HasText("先确认运行平台，看看是 macOS 还是 Linux。") || !tt.HasText("好，我先检查一下当前机器的运行环境。") || !tt.HasText("确认是 macOS arm64，接下来查看详细配置文件。") {
		t.Fatalf("reasoning and all intermediate assistant prose must be visible inline during live turn, texts=%v", tt.Texts())
	}
	if tt.HasText("Darwin arm64") {
		t.Fatalf("folded tool output must stay collapsed by default, texts=%v", tt.Texts())
	}

	// 2. Final reply streams smoothly below the settled tool segments, then settles cleanly to 0 FPS!
	v.history[5].Status = "completed"
	v.history[5].EndedAt = now.Add(-2 * time.Second)
	v.history = append(v.history, domain.Entry{
		Seq: 7, ID: "il/a3", RunID: liveRunID, Kind: "assistant", Title: "AGY", Status: "inProgress",
		Text: "排查完成：这是流畅的流式输出测试段落，包含英文 identifier 和中文内容。",
	})
	s.timelineCache.rows = nil
	tt.Frame()
	tt.Advance(60 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected smooth silky streaming reveal to keep animating frames while text fades in")
	}

	// Complete the run: settled turn collapses intermediate process into ONE work receipt,
	// keeps ONLY the final reply visible, and finishes pacing + 680ms ink fade cleanly to 0 FPS!
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = now
	v.history[6].Status = "completed"
	s.timelineCache.rows = nil
	tt.Frame()
	for range 120 {
		tt.Advance(20 * time.Millisecond)
	}
	if !tt.HasText("排查完成：这是流畅的流式输出测试段落，包含英文 identifier 和中文内容。") {
		t.Fatalf("expected full streamed reply revealed after settle, texts=%v", tt.Texts())
	}
	if tt.HasText("好，我先检查一下当前机器的运行环境。") {
		t.Fatalf("settled turn must fold intermediate preambles behind the TurnSummary receipt, texts=%v", tt.Texts())
	}
	if tt.FramePending() {
		t.Fatal("streamed reply must settle strictly to 0 FPS after pacer & fade complete")
	}

	// 3. Interrupted turn collapses intermediate process inside ONE unified InterruptedBar with Continue button!
	intrRunID := "interleaved-intr"
	s.snapshot.Runs = append(s.snapshot.Runs, domain.Run{
		ID: intrRunID, ThreadID: thID, Kind: "agent", State: domain.Interrupted,
		StartedAt: now.Add(-5 * time.Second), FinishedAt: now.Add(-1 * time.Second),
	})
	v.history = append(v.history,
		domain.Entry{Seq: 8, ID: "ii/in", RunID: intrRunID, Kind: "input", Title: "User", Text: "继续重构"},
		domain.Entry{Seq: 9, ID: "ii/a1", RunID: intrRunID, Kind: "assistant", Title: "AGY", Status: "completed", Text: "我已经开始重构，先运行一次测试。"},
		domain.Entry{Seq: 10, ID: "ii/t1", RunID: intrRunID, Kind: "tool", Title: "Shell · go test ./...", Status: "interrupted", StartedAt: now.Add(-4 * time.Second), EndedAt: now.Add(-1 * time.Second)},
		domain.Entry{Seq: 11, ID: "ii/res", RunID: intrRunID, Kind: "result", Status: string(domain.Interrupted), Text: "Interrupted"},
	)
	s.timelineCache.rows = nil
	tt.Frame()
	tt.Advance(300 * time.Millisecond)
	if !tt.HasText("继续") || tt.HasText("我已经开始重构，先运行一次测试。") {
		t.Fatalf("interrupted turn must fold intermediate steps inside InterruptedBar with Continue button, texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "interleaved-prose-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "interleaved-prose-dark", tt)
	}
}

// TestSpringMissiveLiveReasoningAndSmoothStreaming verifies both visual harmony and
// jitter-free streaming physics explicitly under the "spring-missive" (荧光手信 · Spring)
// theme in Light and Dark modes, reproducing the exact multi-summary Codex reasoning +
// live turn + streaming prose flow.
func TestSpringMissiveLiveReasoningAndSmoothStreaming(t *testing.T) {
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
	runID := "spring-live-run"

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-21 * time.Second),
		StartedAt: now.Add(-21 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "sp/in", RunID: runID, Kind: "input", Title: "User", Text: "再看看现在有多少行代码"},
		{Seq: 2, ID: "sp/warn", RunID: runID, Kind: "diagnostic", Title: "warning", Status: "warning", Text: "Codex ignored 1 config setting."},
		{Seq: 3, ID: "sp/hk1", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"stage":"preToolUse","name":"guard","durationMs":12}`},
		{Seq: 4, ID: "sp/hk2", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"stage":"postToolUse","name":"audit","durationMs":18}`},
		{Seq: 5, ID: "sp/a1", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed", Text: "我会按上次的口径重算 Akivili 主工作树，核对清理后的行数。"},
		{Seq: 6, ID: "sp/th1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
			StartedAt: now.Add(-16 * time.Second), EndedAt: now.Add(-11 * time.Second),
			Text: "**正在按同一标准核对代码行数**\n\n**我先按同一口径核对当前代码行数**\n\n**我先核对当前工作树与行数**"},
		{Seq: 7, ID: "sp/usage", RunID: runID, Kind: "usage", Title: "usage",
			Text: `{"input_tokens":18000,"cache_read_tokens":124000,"output_tokens":420,"total_tokens":142420,"cache_known":true,"context_tokens":142420,"context_window":475000,"duration_ms":21000,"tok_per_sec":23.1,"service_tier":"ultrafast"}`},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(240 * time.Millisecond)

	// 1. Live telemetry (23.1 tok/s & Ultrafast) belongs in composerStatsBar, NOT cluttering the live timeline row.
	if !tt.HasText("23.1 tok/s") || !tt.HasText("Ultrafast") {
		t.Fatalf("expected live speed & tier cleanly inside composer telemetry strip, texts=%v", tt.Texts())
	}
	if !tt.HasText("思考了 5 秒") || !tt.HasText("正在按同一标准核对代码行数") || !tt.HasText("思考中") {
		t.Fatalf("expected reasoning narration + calm live indicator visible, texts=%v", tt.Texts())
	}
	// Verify timer tick across a full second (21 秒 -> 22 秒) renders cleanly without stray artifacts.
	tt.Advance(1050 * time.Millisecond)
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-missive-live-reasoning-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-missive-live-reasoning-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 2. Append a tool segment and blast a large FAST multi-paragraph reply in ONE shot (simulating
	//    500+ tok/s Ultrafast burst); verify the rate-smoothed stream pacer still glides smoothly across
	//    multiple frames with a visible liquid ink-fade trail (NEVER dumping the full burst in 1 frame)
	//    and zero vertical anchor jump!
	v.history = append(v.history,
		domain.Entry{Seq: 8, ID: "sp/t1", RunID: runID, Kind: "tool", Title: "Shell · git ls-files | xargs wc -l", Status: "completed (0)",
			StartedAt: now.Add(-10 * time.Second), EndedAt: now.Add(-8 * time.Second), Text: " 64210 total"},
		domain.Entry{Seq: 9, ID: "sp/a2", RunID: runID, Kind: "assistant", Title: "Codex", Status: "inProgress",
			Text: "统计已完成：当前 Akivili 主工作树共包含 **64,210 行**有效源码，相比上一轮清理减少了 `1,840` 行冗余实现。\n\n主要变化集中在以下三个维度：\n- `internal/ui/chat.go`：由单一临界阻尼滚动控制器驱动，彻底消除多弹簧叠加抖动。\n- `internal/ui/file_icons.go`：引入抗突发的平滑节拍器与 680ms 逐词淡入曲线，即使极速模型输出也保持丝滑液态渐显。\n- `internal/ui/breathing_trace.go`：结束后自动折叠中间过程只保留最终回答，并保留每轮对话之间的柔和分隔线。"},
	)
	s.timelineCache.rows = nil
	tt.Frame()

	anchorY := func() (float32, bool) {
		r, ok := tt.Find("我会按上次的口径重算 Akivili 主工作树，核对清理后的行数。")
		return r.Y, ok
	}
	y0, ok := anchorY()
	if !ok {
		t.Fatal("missing intro assistant prose anchor")
	}

	// After just 1 frame of a huge burst, the final tail sentence must NOT have slammed onto screen yet!
	if tt.HasText("柔和分隔线") {
		t.Fatal("fast burst output slammed entire multi-paragraph reply in 1 frame instead of smoothly pacing")
	}
	prevY := y0
	for range 28 {
		tt.Advance(16 * time.Millisecond)
		if y, ok := anchorY(); ok {
			diff := y - prevY
			if diff < 0 {
				diff = -diff
			}
			if diff > 1.5 {
				t.Fatalf("streaming line wrap caused anchor Y jump: prev=%.2f now=%.2f", prevY, y)
			}
			prevY = y
		}
	}

	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-missive-streaming-reply-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-missive-streaming-reply-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 3. Complete Turn 2 while its streaming reply is STILL mid-reveal (exactly like 499 tok/s Ultrafast!):
	//    Verify smooth Live -> Settled choreography:
	//    - Does NOT abruptly rip out intermediate rows mid-stream (waits for liquid reveal + breathing beat);
	//    - Smoothly collapses intermediate rows over 340ms (zero >32px single-frame teleport on the final reply);
	//    - Settles strictly to 0 FPS with collapsed "已工作 21 秒" receipt + ONLY final output + multi-turn divider!
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = now
	v.history[len(v.history)-1].Status = "completed"
	s.timelineCache.rows = nil
	tt.Frame()

	// Immediately on turn/completed (while sp/a2 is still revealing), intro prose MUST still stay in place!
	if !tt.HasText("我会按上次的口径重算 Akivili 主工作树") {
		t.Fatalf("must NOT abruptly fold intermediate process while final reply is still streaming; seen=%v streamed=%v revealing=%v settle=%+v",
			v.seenLiveRuns, v.streamedRuns, v.entryRevealing, v.turnSettle[runID])
	}

	replyY := func() (float32, bool) {
		r, ok := tt.Find("统计已完成：当前 Akivili 主工作树共包含 64,210 行有效源码，相比上一轮清理减少了 1,840 行冗余实现。")
		return r.Y, ok
	}
	prevRY, hasRY := replyY()
	var maxStepJump float32
	midCaptured := false
	for range 160 {
		tt.Advance(16 * time.Millisecond)
		if st := v.turnSettle[runID]; st != nil && st.phase == settleFolding && st.progress > 0.35 && st.progress < 0.75 && !midCaptured {
			midCaptured = true
			if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
				saveSnapshot(t, dir, "spring-missive-mid-fold-light", tt)
			}
		}
		if y, ok := replyY(); ok {
			if hasRY {
				d := y - prevRY
				if d < 0 {
					d = -d
				}
				if d > maxStepJump {
					maxStepJump = d
				}
			}
			prevRY, hasRY = y, true
		}
	}
	if !midCaptured {
		t.Fatal("expected smooth multi-frame settleFolding animation phase between Live and Settled")
	}
	if maxStepJump > 40 {
		t.Fatalf("Live -> Settled transition jumped abruptly by %.1fpx in one 16ms frame (expected smooth glide)", maxStepJump)
	}
	if tt.HasText("我会按上次的口径重算 Akivili 主工作树") || tt.HasText("正在按同一标准核对代码行数") {
		t.Fatalf("completed turn must fold intermediate prose & reasoning behind TurnSummary receipt, texts=%v", tt.Texts())
	}
	if !tt.HasText("已工作 21 秒") || !tt.HasText("柔和分隔线") {
		t.Fatalf("completed turn must show collapsed '已工作 21 秒' receipt and full final reply, texts=%v", tt.Texts())
	}
	if tt.FramePending() {
		t.Fatal("Spring Missive streamed turn must settle strictly to 0 FPS after completion")
	}

	// Prepend a prior completed turn to verify the clean multi-turn divider in Spring Missive Light & Dark.
	prevRunID := "spring-prev-run"
	s.snapshot.Runs = append([]domain.Run{{
		ID: prevRunID, ThreadID: thID, Kind: "agent", State: domain.Completed,
		CreatedAt: now.Add(-90 * time.Second), StartedAt: now.Add(-90 * time.Second), FinishedAt: now.Add(-82 * time.Second),
	}}, s.snapshot.Runs...)
	v.history = append([]domain.Entry{
		{Seq: -2, ID: "sp0/in", RunID: prevRunID, Kind: "input", Title: "User", Text: "帮我清理一下多余的测试文件"},
		{Seq: -1, ID: "sp0/a1", RunID: prevRunID, Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成清理，移除了冗余快照脚本并保留核心回归用例。"},
	}, v.history...)
	s.timelineCache.rows = nil
	tt.Frame()
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-missive-settled-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-missive-settled-dark", tt)
	}
}

// TestSpringMissiveThinkingToolTransitions verifies the complete Thinking <-> Tool Call
// cycle explicitly in "spring-missive" (荧光手信 · Spring) Light & Dark:
//  1. Thinking[1] -> Tool[1] -> 100ms gap -> Tool[2] (stays on 1 stationary bar, zero strobe);
//  2. Tool[2] finishes -> >260ms pause -> tool bar settles cleanly in-place as "调用了 2 个工具"
//     (NEVER turning a finished tool bar into "思考中 · 2 步"!) while a calm bottom "思考中" glides in;
//  3. Thinking[2] starts -> settled tool bar stays rock-steady while Thinking[2] unfolds cleanly below it.
func TestSpringMissiveThinkingToolTransitions(t *testing.T) {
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
	runID := "spring-think-tool"

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-6 * time.Second),
		StartedAt: now.Add(-6 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "st/in", RunID: runID, Kind: "input", Title: "User", Text: "排查一下流式思考和工具切换的过渡"},
		{Seq: 2, ID: "st/th1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
			StartedAt: now.Add(-5 * time.Second),
			Text:      "**先定位思考与工具段切换逻辑**\n检查 `internal/ui/chat.go` 中的 `buildTimelineRows` 和 `v1LiveWorkBar`。"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("思考中") || !tt.HasText("先定位思考与工具段切换逻辑") {
		t.Fatalf("expected live Thinking[1] visible, texts=%v", tt.Texts())
	}

	// 0b. Thinking[1] finishes on the backend, followed by a 180ms gap before Tool[1] starts:
	//     MUST NOT flash a phantom second "思考中" row or snap prematurely while revealing/in 380ms grace!
	v.history[1].Status = "completed"
	v.history[1].EndedAt = tt.Now()
	s.timelineCache.rows = nil
	tt.Frame()
	for range 10 {
		tt.Advance(18 * time.Millisecond)
	}
	// Sidebar card shows 1 "思考中" badge; timeline must have ONLY Thinking[1] (never a second phantom live-tail row).
	thinkGapCount := 0
	for _, txt := range tt.Texts() {
		if txt == "思考中" {
			thinkGapCount++
		}
	}
	if thinkGapCount != 2 || tt.HasText("思考了") || !(v.entryRevealing["st/th1"] || v.liveReasonGraceActive["st/th1"]) {
		t.Fatalf("expected Thinking[1] to stay smoothly active without flashing a phantom live-tail row during 180ms Thinking->Tool gap (thinkCount=%d revealing=%v grace=%v), texts=%v",
			thinkGapCount, v.entryRevealing["st/th1"], v.liveReasonGraceActive["st/th1"], tt.Texts())
	}

	// 1. Tool[1] starts directly below Thinking[1] inside the same unified live-trace spine:
	//    must smoothly unfold over 280ms (not hard-pop in 1 frame).
	v.history = append(v.history,
		domain.Entry{Seq: 3, ID: "st/t1", RunID: runID, Kind: "tool", Title: `Shell · rg -n "v1LiveWorkBar" internal/ui`, Status: "inProgress", StartedAt: tt.Now()},
	)
	s.timelineCache.rows = nil
	tt.Frame()
	tt.Advance(64 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected Thinking[1] -> Tool[1] unfold transition to be actively animating at 64ms")
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-think-to-tool-mid-light", tt)
	}
	tt.Advance(320 * time.Millisecond)
	if !tt.HasText("正在搜索") || !tt.HasText("调用了 1 个工具") {
		t.Fatalf("expected Tool[1] live bar below settled Thinking[1], texts=%v", tt.Texts())
	}
	stopTool1, okStop1 := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop1 {
		t.Fatal("missing [Esc] 中断 during Tool[1]")
	}

	// 2. Tool[1] finishes -> 100ms inter-tool gap (<320ms grace): MUST hold stationary without spawning a separate 思考中 row!
	v.history[2].Status = "completed (0)"
	v.history[2].EndedAt = tt.Now()
	s.timelineCache.rows = nil
	tt.Frame()
	tt.Advance(100 * time.Millisecond)
	if !tt.HasText("正在搜索") || !tt.HasText("中断") {
		t.Fatalf("tail tool bar must hold 320ms grace across 100ms inter-command gap without strobing, texts=%v", tt.Texts())
	}

	// 3. Tool[2] arrives 100ms later -> morphs cleanly in-place on the exact same row (zero Y jump)!
	v.history = append(v.history,
		domain.Entry{Seq: 4, ID: "st/t2", RunID: runID, Kind: "tool", Title: "Shell · git diff --stat", Status: "inProgress", StartedAt: tt.Now()},
	)
	s.timelineCache.rows = nil
	tt.Frame()
	tt.Advance(360 * time.Millisecond)
	if !tt.HasText("正在查 git") || !tt.HasText("调用了 2 个工具") {
		t.Fatalf("expected Tool[2] to morph cleanly on same bar (调用了 2 个工具), texts=%v", tt.Texts())
	}
	if tt.HasText("diff --stat") {
		t.Fatalf("collapsed live tool bar must not display raw git args, texts=%v", tt.Texts())
	}
	stopTool2, okStop2 := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop2 {
		t.Fatal("missing [Esc] 中断 during Tool[2]")
	}
	if dy := stopTool2.Bounds.Y - stopTool1.Bounds.Y; dy < -1.5 || dy > 1.5 {
		t.Fatalf("expected zero vertical jump across Tool[1] -> 100ms -> Tool[2]: y1=%.1f y2=%.1f", stopTool1.Bounds.Y, stopTool2.Bounds.Y)
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-think-to-tool-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-think-to-tool-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 3b. Click live tool bar to verify expanded tools glide open smoothly as a flat list along the vertical spine, then collapse back.
	if err := tt.Click("正在查 git"); err != nil {
		t.Fatalf("expand live tool segment: %v", err)
	}
	tt.Frame()
	if len(v.disclosureAnims) == 0 {
		t.Fatal("expected clicking running live tool bar to start disclosureAnim")
	}
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("已对“v1LiveWorkBar”进行搜索") || !tt.HasText("git diff --stat") {
		t.Fatalf("expected expanded live tool segment to list all tools directly without sub-grouping, texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-tool-expanded-light", tt)
	}
	if err := tt.Click("正在工作"); err != nil {
		t.Fatalf("collapse live tool segment: %v", err)
	}
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}

	// 4. Tool[2] completes and pauses > 420ms -> stays on the EXACT SAME stationary bar (ZERO splitting into
	//    a second bottom "思考中" row!), smoothly flipping only the front active slot to "思考中" while
	//    preserving exact Y position and tool counts!
	v.history[3].Status = "completed (0)"
	v.history[3].EndedAt = tt.Now()
	s.timelineCache.rows = nil
	tt.Frame()
	for range 45 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("调用了 2 个工具") || !tt.HasText("思考中") {
		t.Fatalf("expected unified live bar '思考中 · 调用了 2 个工具' after inter-tool pause, texts=%v", tt.Texts())
	}
	stopPaused, okStopPaused := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStopPaused {
		t.Fatal("missing [Esc] 中断 on unified live bar during inter-tool pause")
	}
	if dy := stopPaused.Bounds.Y - stopTool2.Bounds.Y; dy < -1.5 || dy > 1.5 {
		t.Fatalf("expected zero vertical jump when Tool[2] pauses on same bar (no second row split!): tool2.Y=%.1f paused.Y=%.1f", stopTool2.Bounds.Y, stopPaused.Bounds.Y)
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-tool-settled-waiting-light", tt)
	}
	toolChipRect, okChip := tt.Find("调用了 2 个工具")
	if !okChip {
		t.Fatal("missing unified '调用了 2 个工具' bar rect")
	}

	// 4b. Tool[3] arrives -> stays on the EXACT SAME bar (zero vertical jump) and runs a smooth
	//     vertical roller flip from "思考中" -> "正在编辑"!
	v.history = append(v.history,
		domain.Entry{Seq: 5, ID: "st/t3", RunID: runID, Kind: "tool", Title: "edit_file", Status: "inProgress", StartedAt: tt.Now(), Text: `{"Path":"internal/ui/trace_bars.go"}`},
	)
	s.timelineCache.rows = nil
	tt.Frame()
	tt.Advance(64 * time.Millisecond)
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-tool-mid-flip-light", tt)
	}
	for range 32 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("正在编辑") || !tt.HasText("调用了 3 个工具") {
		t.Fatalf("expected Tool[3] to flip cleanly in place to '正在编辑 · 调用了 3 个工具', texts=%v", tt.Texts())
	}
	stopTool3, okStop3 := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop3 {
		t.Fatal("missing [Esc] 中断 during Tool[3]")
	}
	if dy := stopTool3.Bounds.Y - stopTool2.Bounds.Y; dy < -1.5 || dy > 1.5 {
		t.Fatalf("expected zero vertical jump across Tool[2] -> pause -> Tool[3]: tool2.Y=%.1f tool3.Y=%.1f", stopTool2.Bounds.Y, stopTool3.Bounds.Y)
	}
	v.history[4].Status = "completed (0)"
	v.history[4].EndedAt = tt.Now()

	// 5. Thinking[2] starts below -> ONLY NOW does the tool segment settle once into "调用了 3 个工具"
	//    with a smooth 260ms in-place settle morph (gliding "调用了 3 个工具" leftward instead of
	//    teleporting) while Thinking[2] unfolds smoothly over 280ms below it!
	liveTool3CountRect, okLiveCount := tt.Find("调用了 3 个工具")
	if !okLiveCount {
		t.Fatal("expected live '调用了 3 个工具' before Thinking[2] starts")
	}
	v.history = append(v.history,
		domain.Entry{Seq: 6, ID: "st/th2", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
			StartedAt: tt.Now(),
			Text:      "**已确认工具返回结果，准备整理最终回复**\n核心改动收敛在 `syncLiveTraceGrace` 与统一竖脊过渡。"},
	)
	s.timelineCache.rows = nil
	tt.Frame()
	tt.Advance(80 * time.Millisecond)
	if len(v.toolSettleAnims) == 0 {
		t.Fatal("expected active toolBarSettleAnim during Tool[3] -> Thinking[2] transition at 80ms")
	}
	midTool3CountRect, okMidCount := tt.Find("调用了 3 个工具")
	if !okMidCount {
		t.Fatal("missing '调用了 3 个工具' mid-settle at 80ms")
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-tool-to-think2-mid-light", tt)
	}
	for range 32 {
		tt.Advance(16 * time.Millisecond)
	}
	if len(v.toolSettleAnims) != 0 {
		t.Fatalf("expected toolBarSettleAnim to finish and clean up cleanly, remaining=%d", len(v.toolSettleAnims))
	}
	toolChipRectAfter, okChipAfter := tt.Find("调用了 3 个工具")
	if !okChipAfter {
		t.Fatal("expected '调用了 3 个工具' to remain settled and visible after Thinking[2] starts")
	}
	if !(toolChipRectAfter.X < midTool3CountRect.X && midTool3CountRect.X < liveTool3CountRect.X) {
		t.Fatalf("expected '调用了 3 个工具' to glide smoothly leftward during Tool->Thinking settle (settled=%.1f < mid=%.1f < live=%.1f)",
			toolChipRectAfter.X, midTool3CountRect.X, liveTool3CountRect.X)
	}
	if dy := toolChipRectAfter.Y - toolChipRect.Y; dy < -1.5 || dy > 1.5 {
		t.Fatalf("settled tool chip jumped when Thinking[2] started: before=%.1f after=%.1f", toolChipRect.Y, toolChipRectAfter.Y)
	}
	if !tt.HasText("已确认工具返回结果，准备整理最终回复") {
		t.Fatalf("expected Thinking[2] body streaming smoothly below tool chip, texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-tool-to-think2-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-tool-to-think2-dark", tt)
	}
}

// TestSpringMissiveSegmentedReasoningSmoothMerge verifies that consecutive multi-segment
// reasoning entries within a live turn stay unified inside ONE persistent block and vertical
// rail (never splitting into "思考了 11 秒 · 2 段" + "思考中 2 秒" and never abruptly snapping
// or teleporting text when each segment completes), explicitly under "spring-missive"
// (荧光手信 · Spring) Light & Dark.
func TestSpringMissiveSegmentedReasoningSmoothMerge(t *testing.T) {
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
	runID := "spring-seg-think"

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-14 * time.Second),
		StartedAt: now.Add(-14 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "seg/in", RunID: runID, Kind: "input", Title: "User", Text: "检查当前分支改动并复核工作树差异"},
		{Seq: 2, ID: "seg/th1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
			StartedAt: now.Add(-13 * time.Second),
			Text:      "**检查当前代码改动**\n先核对工作树中的未提交修改与测试状态。"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for range 24 {
		tt.Advance(16 * time.Millisecond)
	}
	rSeg1, ok1 := tt.Find("检查当前代码改动")
	if !ok1 {
		t.Fatalf("expected segment 1 visible, texts=%v", tt.Texts())
	}

	// Segment 1 completes and Segment 2 starts immediately in the same run.
	v.history[1].Status = "completed"
	v.history[1].EndedAt = now.Add(-7 * time.Second)
	v.history = append(v.history, domain.Entry{
		Seq: 3, ID: "seg/th2", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
		StartedAt: now.Add(-7 * time.Second),
		Text:      "**核对当前分支改动**\nChecking prior notes and git worktree diff.",
	})
	s.timelineCache.rows = nil
	tt.Frame()
	for range 26 {
		tt.Advance(16 * time.Millisecond)
	}
	// Must stay ONE unified live block (never split into a settled "思考了" block + a separate "思考中" block).
	if tt.HasText("思考了") {
		t.Fatalf("segmented live reasoning must stay ONE unified block without splitting into settled + live headers, texts=%v", tt.Texts())
	}
	if !tt.HasText("检查当前代码改动") || !tt.HasText("核对当前分支改动") {
		t.Fatalf("expected both segment 1 and segment 2 visible inside unified rail, texts=%v", tt.Texts())
	}
	rSeg1After2, ok1After2 := tt.Find("检查当前代码改动")
	if !ok1After2 {
		t.Fatal("segment 1 disappeared when segment 2 joined")
	}
	if dy := rSeg1After2.Y - rSeg1.Y; dy < -1.5 || dy > 1.5 {
		t.Fatalf("segment 1 Y jumped when segment 2 joined: before=%.1f after=%.1f", rSeg1.Y, rSeg1After2.Y)
	}

	// Segment 2 completes and Segment 3 ("Reviewing source changes") starts streaming.
	v.history[2].Status = "completed"
	v.history[2].EndedAt = now.Add(-2 * time.Second)
	v.history = append(v.history, domain.Entry{
		Seq: 4, ID: "seg/th3", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
		StartedAt: now.Add(-2 * time.Second),
		Text:      "**Reviewing source changes**",
	})
	s.timelineCache.rows = nil
	tt.Frame()
	for range 12 {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.HasText("思考了") || tt.HasText("2 段") {
		t.Fatalf("segment 3 streaming must remain inside ONE unified live block without '2 段' split, texts=%v", tt.Texts())
	}
	if !tt.HasText("Reviewing") {
		t.Fatalf("expected segment 3 streaming smoothly below segment 2, texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-segmented-thinking-live-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-segmented-thinking-live-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// Segment 3 completes -> verify ZERO jump/snap on segments 1, 2, 3 and smooth hold during reveal/grace,
	// then a tool call unfolds directly below and the ONE header morphs cleanly in place to "思考了 ... · 3 段".
	rSeg2BeforeComplete, ok2Before := tt.Find("核对当前分支改动")
	if !ok2Before {
		t.Fatal("missing segment 2 rect before segment 3 completion")
	}
	rSeg3BeforeComplete, ok3Before := tt.Find("Reviewing source changes")
	if !ok3Before {
		t.Fatalf("missing segment 3 rect before completion, texts=%v", tt.Texts())
	}
	v.history[3].Status = "completed"
	v.history[3].EndedAt = now
	s.timelineCache.rows = nil
	tt.Frame()
	for range 10 {
		tt.Advance(16 * time.Millisecond)
		if r1, ok := tt.Find("检查当前代码改动"); ok {
			if dy := r1.Y - rSeg1.Y; dy < -1.5 || dy > 1.5 {
				t.Fatalf("segment 1 teleported upon segment 3 completion: base=%.1f now=%.1f", rSeg1.Y, r1.Y)
			}
		}
		if r2, ok := tt.Find("核对当前分支改动"); ok {
			if dy := r2.Y - rSeg2BeforeComplete.Y; dy < -1.5 || dy > 1.5 {
				t.Fatalf("segment 2 teleported upon segment 3 completion: base=%.1f now=%.1f", rSeg2BeforeComplete.Y, r2.Y)
			}
		}
		if r3, ok := tt.Find("Reviewing source changes"); ok {
			if dy := r3.Y - rSeg3BeforeComplete.Y; dy < -1.5 || dy > 1.5 {
				t.Fatalf("segment 3 teleported upon completion: base=%.1f now=%.1f", rSeg3BeforeComplete.Y, r3.Y)
			}
		}
	}

	// Tool call starts right below the unified 3-segment thinking block.
	v.history = append(v.history, domain.Entry{
		Seq: 5, ID: "seg/t1", RunID: runID, Kind: "tool", Title: "Shell · git diff --stat",
		Status: "inProgress", StartedAt: tt.Now(),
	})
	s.timelineCache.rows = nil
	tt.Frame()
	for range 28 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("3 段") || !tt.HasText("正在查 git") || !tt.HasText("Reviewing source changes") {
		t.Fatalf("expected unified block settled in-place as '3 段' with tool running below, texts=%v", tt.Texts())
	}
	if r3, ok := tt.Find("Reviewing source changes"); ok {
		if dy := r3.Y - rSeg3BeforeComplete.Y; dy < -1.5 || dy > 1.5 {
			t.Fatalf("segment 3 shifted when settling into '3 段' + tool: before=%.1f after=%.1f", rSeg3BeforeComplete.Y, r3.Y)
		}
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-segmented-thinking-settled-to-tool-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-segmented-thinking-settled-to-tool-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// Finish tool & turn -> settles smoothly to 0 FPS.
	v.history[4].Status = "completed (0)"
	v.history[4].EndedAt = tt.Now()
	v.history = append(v.history, domain.Entry{
		Seq: 6, ID: "seg/asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed",
		Text: "已完成所有分段思考与差异核对，无异常冲突。",
	})
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = tt.Now()
	s.timelineCache.rows = nil
	tt.Frame()
	for range 120 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("已完成所有分段思考与差异核对，无异常冲突。") {
		t.Fatalf("expected final answer visible after smooth fold, texts=%v", tt.Texts())
	}
	if tt.FramePending() {
		t.Fatal("segmented thinking turn must settle strictly to 0 FPS after completion")
	}
}

// TestSpringMissiveTurnSummaryExpandCollapseAnimation verifies smooth 60fps expand,
// collapse, nested ExploreGroup expand, and mid-flight reversal animations when clicking
// the settled TurnSummary receipt ("已工作 1 分 46 秒 · 14 步 · 1 次失败 · 已修复"),
// explicitly under "spring-missive" (荧光手信 · Spring) Light & Dark.
func TestSpringMissiveTurnSummaryExpandCollapseAnimation(t *testing.T) {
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
	runID := "spring-expand-anim"
	hdrKey := "work-hdr/" + runID

	exitFail := 1
	exitOK := 0
	s.snapshot.Runs = []domain.Run{{
		ID:         runID,
		ThreadID:   thID,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-106 * time.Second),
		StartedAt:  now.Add(-106 * time.Second),
		FinishedAt: now,
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "ex/in", RunID: runID, Kind: "input", Title: "User", Text: "排查并修复流式渲染与展开动画问题"},
		{Seq: 2, ID: "ex/th1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
			StartedAt: now.Add(-105 * time.Second), EndedAt: now.Add(-96 * time.Second),
			Text: "**先定位列表展开与折叠的渲染链路**\n检查 `timelineListRows` 和 `v1TurnSummary` 的点击切换逻辑。"},
		{Seq: 3, ID: "ex/t1", RunID: runID, Kind: "tool", Title: `Shell · rg -n "toggleTimelineDetails" internal/ui`, Status: "completed (0)", ExitCode: &exitOK,
			StartedAt: now.Add(-95 * time.Second), EndedAt: now.Add(-90 * time.Second), Text: "internal/ui/chat.go:2927\n"},
		{Seq: 4, ID: "ex/t2", RunID: runID, Kind: "tool", Title: "Shell · sed -n '1370,1415p' internal/ui/chat.go", Status: "completed (0)", ExitCode: &exitOK,
			StartedAt: now.Add(-90 * time.Second), EndedAt: now.Add(-86 * time.Second), Text: "appendTimelineListRows...\n"},
		{Seq: 5, ID: "ex/t3", RunID: runID, Kind: "tool", Title: "Shell · git diff --stat internal/ui/chat.go", Status: "completed (0)", ExitCode: &exitOK,
			StartedAt: now.Add(-86 * time.Second), EndedAt: now.Add(-82 * time.Second), Text: "chat.go | 48 ++++\n"},
		{Seq: 6, ID: "ex/t4", RunID: runID, Kind: "tool", Title: "Shell · go test ./internal/ui", Status: "failed (1)", ExitCode: &exitFail,
			StartedAt: now.Add(-78 * time.Second), EndedAt: now.Add(-52 * time.Second), Text: "FAIL internal/ui"},
		{Seq: 7, ID: "ex/th2", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
			StartedAt: now.Add(-52 * time.Second), EndedAt: now.Add(-44 * time.Second),
			Text: "**修正首帧测量高度与 ClipY 裁剪**\n避免展开首帧闪烁全高度，改为 0px 裁剪测量后平滑展开。"},
		{Seq: 8, ID: "ex/t5", RunID: runID, Kind: "tool", Title: "Shell · go test -count=1 ./internal/ui", Status: "completed (0)", ExitCode: &exitOK,
			StartedAt: now.Add(-40 * time.Second), EndedAt: now.Add(-6 * time.Second), Text: "ok akivli/internal/ui 25.1s"},
		{Seq: 9, ID: "ex/hk1", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"stage":"postToolUse","name":"audit","durationMs":14}`},
		{Seq: 10, ID: "ex/asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed",
			Text: "已为已结算工作摘要与探索工具组补齐平滑展开与收起动画，展开时标题锚定不动，正文柔和顺滑下推。"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(200 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("initial settled turn must rest at 0 FPS")
	}
	hdrRect0, okHdr0 := tt.Find("已工作 1 分 46 秒")
	if !okHdr0 {
		t.Fatalf("missing settled '已工作 1 分 46 秒' receipt, texts=%v", tt.Texts())
	}
	replyRect0, okReply0 := tt.Find("已为已结算工作摘要与探索工具组补齐平滑展开与收起动画，展开时标题锚定不动，正文柔和顺滑下推。")
	if !okReply0 {
		t.Fatal("missing final reply rect")
	}

	// 1. Click to expand: Frame 0 must NOT flash full expanded height (zero 1-frame slam!),
	//    then intermediate frames must smoothly glide the final reply downward over ~280ms.
	if err := tt.Click("已工作 1 分 46 秒"); err != nil {
		t.Fatalf("click to expand turn summary: %v", err)
	}
	tt.Frame()
	replyAfterClick, okAfterClick := tt.Find("已为已结算工作摘要与探索工具组补齐平滑展开与收起动画，展开时标题锚定不动，正文柔和顺滑下推。")
	if !okAfterClick {
		t.Fatal("final reply missing on expand frame 0")
	}
	if dy := replyAfterClick.Y - replyRect0.Y; dy > 12 {
		t.Fatalf("expand frame 0 flashed full height instead of starting smoothly from 0px: y0=%.1f yFrame0=%.1f", replyRect0.Y, replyAfterClick.Y)
	}

	prevY := replyAfterClick.Y
	midYCount := 0
	midSnapSaved := false
	for range 26 {
		tt.Advance(16 * time.Millisecond)
		if anim := v.disclosureAnims[hdrKey]; anim != nil && anim.progress > 0.25 && anim.progress < 0.78 && !midSnapSaved {
			midSnapSaved = true
			if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
				saveSnapshot(t, dir, "spring-turn-summary-expanding-light", tt)
			}
		}
		if r, ok := tt.Find("已为已结算工作摘要与探索工具组补齐平滑展开与收起动画，展开时标题锚定不动，正文柔和顺滑下推。"); ok {
			if r.Y > prevY+1 {
				midYCount++
			}
			prevY = r.Y
		}
	}
	if !midSnapSaved || midYCount < 4 {
		t.Fatalf("expected smooth multi-frame expansion glide (midSnap=%v steps=%d)", midSnapSaved, midYCount)
	}
	if len(v.disclosureAnims) != 0 {
		t.Fatalf("expected disclosure animation to finish cleanly, remaining=%v", v.disclosureAnims)
	}
	if tt.FramePending() {
		t.Fatal("expanded turn summary must settle strictly to 0 FPS")
	}
	if !tt.HasText("先定位列表展开与折叠的渲染链路") || !tt.HasText("修正首帧测量高度与 ClipY 裁剪") {
		t.Fatalf("expected all expanded folded steps visible after handoff, texts=%v", tt.Texts())
	}
	hdrRectOpen, _ := tt.Find("已工作 1 分 46 秒")
	if dy := hdrRectOpen.Y - hdrRect0.Y; dy < -1.5 || dy > 1.5 {
		t.Fatalf("clicked summary header drifted during expand: before=%.1f after=%.1f", hdrRect0.Y, hdrRectOpen.Y)
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-turn-summary-expanded-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-turn-summary-expanded-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 2. Click nested collapsed tool segment ("调用了 4 个工具") inside expanded turn ->
	//    verifies smooth multi-frame expansion directly into a flat list of all 4 tools (no nested ExploreGroup) and 0 FPS rest.
	if err := tt.Click("调用了 4 个工具"); err != nil {
		t.Fatalf("click nested tool segment: %v", err)
	}
	tt.Frame()
	if len(v.disclosureAnims) == 0 {
		t.Fatal("expected nested tool segment click to start disclosureAnim")
	}
	for range 24 {
		tt.Advance(16 * time.Millisecond)
	}
	if len(v.disclosureAnims) != 0 || tt.FramePending() {
		t.Fatalf("nested tool segment expand must settle cleanly to 0 FPS (anims=%d pending=%v)", len(v.disclosureAnims), tt.FramePending())
	}
	if !tt.HasText("已对“toggleTimelineDetails”进行搜索") || !tt.HasText("已读取 chat.go") || !tt.HasText("git diff --stat internal/ui/chat.go") {
		t.Fatalf("expected flat tool list directly inside expanded segment, texts=%v", tt.Texts())
	}
	for _, txt := range tt.Texts() {
		if txt == "探索" {
			t.Fatalf("must not emit nested ExploreGroup sub-headers inside expanded tool segment, texts=%v", tt.Texts())
		}
	}

	// 2b. Inside expanded completed work, nested Thinking block ("思考了 9 秒") starts COLLAPSED
	//     by default (showing headline preview while hiding body). Click to expand & re-collapse ->
	//     verify smooth multi-frame height glide of sibling rows below it (never 0ms snap!) and 0 FPS rest.
	const siblingAnchor = "git diff --stat internal/ui/chat.go"
	if tt.HasText("timelineListRows") || !tt.HasText("先定位列表展开与折叠的渲染链路") {
		t.Fatalf("expected completed work thinking block to start collapsed with headline preview, texts=%v", tt.Texts())
	}
	exploreFolded, okExpFolded := tt.Find(siblingAnchor)
	if !okExpFolded {
		t.Fatalf("missing sibling tool row %q before thinking expand, texts=%v", siblingAnchor, tt.Texts())
	}
	if err := tt.Click("思考了 9 秒"); err != nil {
		t.Fatalf("click thinking block to expand: %v", err)
	}
	tt.Frame()
	prevExpY := exploreFolded.Y
	thinkExpandSteps := 0
	thinkExpandSnap := false
	for range 24 {
		tt.Advance(16 * time.Millisecond)
		if r, ok := tt.Find(siblingAnchor); ok {
			if r.Y > prevExpY+1 {
				thinkExpandSteps++
				if !thinkExpandSnap && thinkExpandSteps >= 3 {
					thinkExpandSnap = true
					if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
						saveSnapshot(t, dir, "spring-thinking-expanding-light", tt)
					}
				}
			}
			prevExpY = r.Y
		}
	}
	if thinkExpandSteps < 3 {
		t.Fatalf("expected thinking block expand to smoothly glide sibling rows over multiple frames (steps=%d)", thinkExpandSteps)
	}
	if !tt.HasText("timelineListRows") || tt.FramePending() {
		t.Fatalf("expanded thinking block must reveal body and rest at 0 FPS (pending=%v)", tt.FramePending())
	}
	exploreExpanded, _ := tt.Find(siblingAnchor)
	if err := tt.Click("思考了 9 秒"); err != nil {
		t.Fatalf("click thinking block to collapse: %v", err)
	}
	tt.Frame()
	prevExpY = exploreExpanded.Y
	thinkCollapseSteps := 0
	thinkCollapseSnap := false
	for range 22 {
		tt.Advance(16 * time.Millisecond)
		if r, ok := tt.Find(siblingAnchor); ok {
			if r.Y < prevExpY-1 {
				thinkCollapseSteps++
				if !thinkCollapseSnap && thinkCollapseSteps >= 3 {
					thinkCollapseSnap = true
					if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
						saveSnapshot(t, dir, "spring-thinking-collapsing-light", tt)
					}
				}
			}
			prevExpY = r.Y
		}
	}
	if thinkCollapseSteps < 3 {
		t.Fatalf("expected thinking block collapse to smoothly glide sibling rows over multiple frames (steps=%d)", thinkCollapseSteps)
	}
	if tt.HasText("timelineListRows") || !tt.HasText("先定位列表展开与折叠的渲染链路") || tt.FramePending() {
		t.Fatalf("collapsed thinking block must hide body, show headline preview, and rest at 0 FPS (pending=%v)", tt.FramePending())
	}

	// 3. Click "已工作 1 分 46 秒" again to collapse -> verify smooth multi-frame collapse & 0 FPS rest.
	replyOpenRect, _ := tt.Find("已为已结算工作摘要与探索工具组补齐平滑展开与收起动画，展开时标题锚定不动，正文柔和顺滑下推。")
	if err := tt.Click("已工作 1 分 46 秒"); err != nil {
		t.Fatalf("click to collapse turn summary: %v", err)
	}
	tt.Frame()
	prevY = replyOpenRect.Y
	collapseSteps := 0
	collapseSnapSaved := false
	for range 24 {
		tt.Advance(16 * time.Millisecond)
		if anim := v.disclosureAnims[hdrKey]; anim != nil && anim.progress > 0.20 && anim.progress < 0.78 && !collapseSnapSaved {
			collapseSnapSaved = true
			if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
				saveSnapshot(t, dir, "spring-turn-summary-collapsing-light", tt)
			}
		}
		if r, ok := tt.Find("已为已结算工作摘要与探索工具组补齐平滑展开与收起动画，展开时标题锚定不动，正文柔和顺滑下推。"); ok {
			if r.Y < prevY-1 {
				collapseSteps++
			}
			prevY = r.Y
		}
	}
	if !collapseSnapSaved || collapseSteps < 3 {
		t.Fatalf("expected smooth multi-frame collapse glide (snap=%v steps=%d)", collapseSnapSaved, collapseSteps)
	}
	if tt.HasText("先定位列表展开与折叠的渲染链路") || tt.FramePending() {
		t.Fatalf("collapsed turn summary must hide folded steps and settle to 0 FPS (pending=%v)", tt.FramePending())
	}

	// 4. Interruptible mid-flight reversal: click Open, advance 96ms, immediately click Close -> smooth return to 0 FPS.
	if err := tt.Click("已工作 1 分 46 秒"); err != nil {
		t.Fatalf("re-open for reversal check: %v", err)
	}
	for range 6 {
		tt.Advance(16 * time.Millisecond)
	}
	if err := tt.Click("已工作 1 分 46 秒"); err != nil {
		t.Fatalf("mid-flight reverse close: %v", err)
	}
	for range 24 {
		tt.Advance(16 * time.Millisecond)
	}
	if v.expanded[hdrKey] || len(v.disclosureAnims) != 0 || tt.FramePending() {
		t.Fatalf("mid-flight reversal must cleanly finish closed at 0 FPS (expanded=%v anims=%d pending=%v)", v.expanded[hdrKey], len(v.disclosureAnims), tt.FramePending())
	}
}

// TestSpringMissiveInterleavedCompletedProseSmoothReveal reproduces the exact scenario where
// an agent emits a short mid-turn commentary line already marked "completed" in the same IPC
// batch as the next tool call (e.g. "这 5 个文件的全量 Go 测试和 go vet 都已通过，正在提交并推送。"
// immediately followed by a running script tool), verifying that it streams smoothly through
// streamPacer + 680ms ink bloom instead of slamming onto screen in 0ms, under "spring-missive"
// Light & Dark.
func TestSpringMissiveInterleavedCompletedProseSmoothReveal(t *testing.T) {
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
	runID := "spring-mid-prose"
	exitOK := 0

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-10 * time.Second),
		StartedAt: now.Add(-10 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "mp/in", RunID: runID, Kind: "input", Title: "User", Text: "提交并推送当前改动"},
		{Seq: 2, ID: "mp/t1", RunID: runID, Kind: "tool", Title: "Shell · git --no-pager diff fce15bf567cc30b568a3817585b", Status: "completed (0)", ExitCode: &exitOK,
			StartedAt: now.Add(-9 * time.Second), EndedAt: now.Add(-6 * time.Second)},
		{Seq: 3, ID: "mp/th1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
			StartedAt: now.Add(-6 * time.Second),
			Text:      "**Preparing changes for commit**\n\n**Staging tested changes**"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for range 12 {
		tt.Advance(16 * time.Millisecond)
	}

	// Mid-turn commentary arrives ALREADY "completed" in the SAME frame as the next running tool!
	v.history[2].Status = "completed"
	v.history[2].EndedAt = now.Add(-2 * time.Second)
	v.history = append(v.history,
		domain.Entry{Seq: 4, ID: "mp/c1", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed",
			Text: "这 5 个文件的全量 Go 测试和 `go vet` 都已通过，正在提交并推送。"},
		domain.Entry{Seq: 5, ID: "mp/t2", RunID: runID, Kind: "tool", Title: "Shell · python3 scripts/commit_and_push.py", Status: "inProgress",
			StartedAt: tt.Now()},
	)
	s.timelineCache.rows = nil
	tt.Frame()

	// Frame 0 MUST NOT slam the entire mid-turn prose sentence onto screen instantaneously!
	if tt.HasText("正在提交并推送。") {
		t.Fatal("interleaved completed mid-turn prose slammed onto screen in 1 frame (0ms) instead of streaming smoothly")
	}
	if !v.entryRevealing["mp/c1"] {
		t.Fatal("expected mid-turn prose to be actively revealing via streamPacer + ink fade")
	}
	if !tt.FramePending() {
		t.Fatal("expected active animation frames while mid-turn prose streams in")
	}

	// Capture mid-stream liquid ink-bloom frame in spring-missive Light & Dark.
	for range 6 {
		tt.Advance(16 * time.Millisecond)
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "spring-mid-prose-streaming-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "spring-mid-prose-streaming-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// Advance until pacing + 680ms ink bloom finish: full sentence visible and entryRevealing cleared.
	for range 65 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("正在提交并推送。") {
		t.Fatalf("expected full mid-turn prose revealed after silky stream, texts=%v", tt.Texts())
	}
	if v.entryRevealing["mp/c1"] {
		t.Fatal("mid-turn prose entryRevealing must clear once stream pacing and 680ms ink fade complete")
	}

	// Finish run with a fast 1-shot completed final reply -> must ALSO stream smoothly before folding & rest at 0 FPS!
	v.history[4].Status = "completed (0)"
	v.history[4].EndedAt = tt.Now()
	v.history = append(v.history, domain.Entry{
		Seq: 6, ID: "mp/final", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed",
		Text: "已成功提交并推送至远端分支，所有测试和静态检查均已通过。",
	})
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = tt.Now()
	s.timelineCache.rows = nil
	tt.Frame()
	if tt.HasText("静态检查均已通过。") {
		t.Fatal("fast 1-shot completed final reply slammed onto screen in 1 frame instead of streaming smoothly")
	}
	for range 120 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("静态检查均已通过。") || tt.FramePending() {
		t.Fatalf("fast completed final reply must finish streaming, fold process smoothly, and settle to 0 FPS (pending=%v)", tt.FramePending())
	}
}

func TestAGYEditLineCountsMergedDiffAndThinking(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	thID := s.snapshot.Threads[0].ID
	s.snapshot.Threads[0].Runtime = "agy"
	s.selected = thID
	const runID = "run-agy-edits"
	s.snapshot.Runs = []domain.Run{{
		ID:         runID,
		ThreadID:   thID,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-25 * time.Second),
		StartedAt:  now.Add(-25 * time.Second),
		FinishedAt: now,
	}}

	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "agy/in", RunID: runID, Kind: "input", Title: "User", Text: "优化项目显示"},
		{Seq: 2, ID: "agy/th1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
			StartedAt: now.Add(-24 * time.Second), EndedAt: now.Add(-19 * time.Second),
			Text: "**检查侧边栏项目胶囊宽度与层级**\n将项目标签升级为独立的顶行胶囊，防止被会话标题挤压。"},
		{Seq: 3, ID: "agy/e1", RunID: runID, Kind: "tool", Title: "edit_file", Status: "completed",
			StartedAt: now.Add(-18 * time.Second), EndedAt: now.Add(-16 * time.Second),
			Text: `{"Path":"C:/repo/internal/ui/nebula_sidebar.go","Target":"tag := oldTag()\nreturn tag","Replacement":"pill := projectPill()\npill.Grow(0)\nreturn pill"}` + "\nMade 1 replacement in nebula_sidebar.go starting at line 42 (+2/-1 lines)."},
		{Seq: 4, ID: "agy/e2", RunID: runID, Kind: "tool", Title: "edit_file", Status: "completed",
			StartedAt: now.Add(-16 * time.Second), EndedAt: now.Add(-14 * time.Second),
			Text: `{"Path":"C:/repo/internal/ui/nebula_sidebar.go","Target":"gap := 4\npad := 6","Replacement":"gap := 8\npad := 10\nradius := 6"}` + "\nMade 1 replacement in nebula_sidebar.go starting at line 90 (+3/-2 lines)."},
		{Seq: 5, ID: "agy/e3", RunID: runID, Kind: "tool", Title: "edit_file", Status: "completed",
			StartedAt: now.Add(-14 * time.Second), EndedAt: now.Add(-12 * time.Second),
			Text: `{"Path":"C:/repo/internal/ui/layout.go"}` + "\nMade 1 replacement in layout.go starting at line 12 (+4/-2 lines)."},
		{Seq: 6, ID: "agy/w1", RunID: runID, Kind: "tool", Title: "write_file", Status: "completed",
			StartedAt: now.Add(-12 * time.Second), EndedAt: now.Add(-10 * time.Second),
			Text: `{"Path":"C:/repo/internal/ui/pill_helper.go","Content":"package ui\n\nfunc pillColor() string { return \"#3B82F6\" }\n","Overwrite":true}`},
		{Seq: 7, ID: "agy/asst", RunID: runID, Kind: "assistant", Title: "AGY", Status: "completed",
			Text: "已完成侧边栏项目显示优化。"},
	}

	// Verify unit-level diff parsing & summary fallback before rendering.
	files, a3, r3, _ := extractJSONEditStats(v.history[4].Text)
	if len(files) != 1 || a3 != 4 || r3 != 2 {
		t.Fatalf("expected AGY (+4/-2 lines) summary fallback, got files=%+v +%d/-%d", files, a3, r3)
	}
	mergedDiff, okDiff := formatEditEntriesAsDiff([]domain.Entry{v.history[2], v.history[3]})
	if !okDiff || !strings.Contains(mergedDiff, "@@ #1 (+3 -2) @@") || !strings.Contains(mergedDiff, "@@ #2 (+3 -2) @@") ||
		!strings.Contains(mergedDiff, "-tag := oldTag()") || !strings.Contains(mergedDiff, "+pill := projectPill()") ||
		!strings.Contains(mergedDiff, "+radius := 6") {
		t.Fatalf("expected clean merged unified diff for ×2 edits, got ok=%v:\n%s", okDiff, mergedDiff)
	}

	// Expand the settled turn receipt first: tool calls stay folded inside "调用了 4 个工具" until clicked.
	v.expanded["work-hdr/"+runID] = true
	v.expanded["agy/e2"] = true // latest entry ID of the merged `nebula_sidebar.go ×2` row

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("调用了 4 个工具") || tt.HasText("pill_helper.go") {
		t.Fatalf("expected settled turn to fold tool calls into '调用了 4 个工具' until expanded, texts=%v", tt.Texts())
	}

	// Expand the nested tool segment to inspect merged edit counts + formatted unified diff.
	v.expanded["work-seg/"+runID+"/0"] = true
	tt.Frame()
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}

	// 1. AGY thinking block is rendered.
	if !tt.HasText("检查侧边栏项目胶囊宽度与层级") {
		t.Fatalf("expected AGY thinking headline visible, texts=%v", tt.Texts())
	}
	// 2. Consecutive edits to `nebula_sidebar.go` (`agy/e1` + `agy/e2`) coalesce into ONE growing
	//    edit row (`×2`, summed +6 -4) with unified Codex inline diff card showing BOTH hunks,
	//    while `layout.go` shows +4 -2 and `pill_helper.go` shows +3.
	if !tt.HasText("已编辑的文件") || !tt.HasText("×2") || !tt.HasText("+6") || !tt.HasText("-4") {
		t.Fatalf("expected coalesced AGY edit row with Codex inline diff card header, texts=%v", tt.Texts())
	}
	if !tt.HasText("已编辑 layout.go") || !tt.HasText("+4") || !tt.HasText("已编辑 pill_helper.go") {
		t.Fatalf("expected AGY edit/write line counts (+4/-2 and +3) rendered, texts=%v", tt.Texts())
	}
	// 3. Expanding coalesced `nebula_sidebar.go` shows BOTH hunks (`pill := projectPill()` and `gap := 8`, `radius := 6`), NOT raw JSON keys.
	if !tt.HasText("pill := projectPill()") || !tt.HasText("gap := 8") || !tt.HasText("radius := 6") {
		t.Fatalf("expected expanded AGY edit Codex diff card content rendered, texts=%v", tt.Texts())
	}
	if tt.HasText(`"Replacement"`) {
		t.Fatalf("expanded AGY edit must show formatted Codex diff card, not raw JSON, texts=%v", tt.Texts())
	}

	if dir := os.Getenv("AKIVLI_AGY_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "agy-edits-and-thinking-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "agy-edits-and-thinking-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}
}

func TestExploreGroupExpandCollapseAnimationLiveAndSettled(t *testing.T) {
	runCase := func(t *testing.T, liveRun bool) {
		t.Helper()
		now := time.Now().UTC()
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Language = "zh-CN"
		s.prefs.Appearance = "light"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)

		thID := s.snapshot.Threads[0].ID
		s.snapshot.Threads[0].Runtime = "agy"
		s.selected = thID
		runID := "run-explore-settled"
		runState := domain.Completed
		fin := now
		if liveRun {
			runID = "run-explore-live"
			runState = domain.Running
			fin = time.Time{}
		}
		s.snapshot.Runs = []domain.Run{{
			ID:         runID,
			ThreadID:   thID,
			Kind:       "agent",
			State:      runState,
			CreatedAt:  now.Add(-40 * time.Second),
			StartedAt:  now.Add(-40 * time.Second),
			FinishedAt: fin,
		}}

		v := s.session(thID)
		v.history = []domain.Entry{
			{Seq: 1, ID: "eg/in", RunID: runID, Kind: "input", Title: "User", Text: "检查侧边栏文件"},
			{Seq: 2, ID: "eg/r1", RunID: runID, Kind: "tool", Title: "read_file", Status: "completed",
				StartedAt: now.Add(-38 * time.Second), EndedAt: now.Add(-35 * time.Second),
				Text: `{"Path":"C:/repo/internal/ui/nebula_sidebar.go","StartLine":1,"EndLine":120}`},
			{Seq: 3, ID: "eg/r2", RunID: runID, Kind: "tool", Title: "read_file", Status: "completed",
				StartedAt: now.Add(-35 * time.Second), EndedAt: now.Add(-32 * time.Second),
				Text: `{"Path":"C:/repo/internal/ui/layout.go","StartLine":1,"EndLine":80}`},
			{Seq: 4, ID: "eg/s1", RunID: runID, Kind: "tool", Title: "grep_search", Status: "completed",
				StartedAt: now.Add(-32 * time.Second), EndedAt: now.Add(-30 * time.Second),
				Text: `{"Query":"sidebarProjectPill","SearchPath":"internal/ui"}`},
			{Seq: 5, ID: "eg/r3", RunID: runID, Kind: "tool", Title: "read_file", Status: "completed",
				StartedAt: now.Add(-30 * time.Second), EndedAt: now.Add(-28 * time.Second),
				Text: `{"Path":"C:/repo/internal/ui/spring_layout.go","StartLine":1,"EndLine":60}`},
			{Seq: 6, ID: "eg/edit", RunID: runID, Kind: "tool", Title: "edit_file", Status: "completed",
				StartedAt: now.Add(-26 * time.Second), EndedAt: now.Add(-22 * time.Second),
				Text: `{"Path":"C:/repo/internal/ui/edit_target.go","Target":"old","Replacement":"new1\nnew2"}`},
		}
		if !liveRun {
			v.history = append(v.history, domain.Entry{
				Seq: 7, ID: "eg/asst", RunID: runID, Kind: "assistant", Title: "AGY", Status: "completed",
				Text: "已检查完所有相关文件并完成修改。",
			})
		}

		// Start with the settled work header open (so "调用了 5 个工具" is visible and collapsed);
		// for live runs, the live work header itself ("调用了 5 个工具") starts collapsed.
		segKey := "work-hdr/" + runID
		if !liveRun {
			v.expanded["work-hdr/"+runID] = true
			segKey = "work-seg/" + runID + "/0"
		}

		tt := ui.NewTester(s.view, 1280, 820)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		for range 12 {
			tt.Advance(16 * time.Millisecond)
		}

		// 1. Click "调用了 5 个工具" to expand: MUST start disclosureAnim smoothly (zero snap)
		//    and glide across multiple frames before handing off to flat virtualized rows.
		if err := tt.Click("调用了 5 个工具"); err != nil {
			t.Fatalf("click tool segment to expand (live=%v): %v", liveRun, err)
		}
		tt.Frame()
		anim := v.disclosureAnims[segKey]
		if anim == nil || !anim.opening {
			t.Fatalf("expected active opening disclosureAnim on tool segment expand (live=%v key=%q anims=%v)", liveRun, segKey, v.disclosureAnims)
		}
		expandMidFrames := 0
		for range 26 {
			tt.Advance(16 * time.Millisecond)
			if a := v.disclosureAnims[segKey]; a != nil && a.progress > 0.05 && a.progress < 0.95 {
				expandMidFrames++
			}
		}
		if expandMidFrames < 4 {
			t.Fatalf("expected smooth multi-frame tool segment expand glide (live=%v midFrames=%d)", liveRun, expandMidFrames)
		}
		if len(v.disclosureAnims) != 0 {
			t.Fatalf("tool segment expand anim did not settle cleanly (live=%v remaining=%v)", liveRun, v.disclosureAnims)
		}
		// Flat list: every single tool is listed directly without nested ExploreGroup.
		if !tt.HasText("已读取 nebula_sidebar.go") || !tt.HasText("已对“sidebarProjectPill”进行搜索") ||
			!tt.HasText("已读取 spring_layout.go") || !tt.HasText("已编辑 edit_target.go") {
			t.Fatalf("expected all 5 flat tool rows visible (live=%v), texts=%v", liveRun, tt.Texts())
		}
		if tt.HasText("探索") {
			t.Fatalf("must not render nested ExploreGroup (live=%v), texts=%v", liveRun, tt.Texts())
		}
		if !liveRun && tt.FramePending() {
			t.Fatal("settled tool segment expand must rest at 0 FPS")
		}

		// 2. Click "调用了 5 个工具" again to collapse -> smooth multi-frame collapse animation.
		if err := tt.Click("调用了 5 个工具"); err != nil {
			t.Fatalf("click tool segment to collapse (live=%v): %v", liveRun, err)
		}
		tt.Frame()
		if a := v.disclosureAnims[segKey]; a == nil || a.opening {
			t.Fatalf("expected active closing disclosureAnim on tool segment collapse (live=%v anims=%v)", liveRun, v.disclosureAnims)
		}
		collapseMidFrames := 0
		for range 24 {
			tt.Advance(16 * time.Millisecond)
			if a := v.disclosureAnims[segKey]; a != nil && a.progress > 0.05 && a.progress < 0.95 {
				collapseMidFrames++
			}
		}
		if collapseMidFrames < 3 {
			t.Fatalf("expected smooth multi-frame tool segment collapse glide (live=%v midFrames=%d)", liveRun, collapseMidFrames)
		}
		if len(v.disclosureAnims) != 0 || tt.HasText("spring_layout.go") {
			t.Fatalf("tool segment collapse must settle closed cleanly (live=%v anims=%d hasChild=%v)", liveRun, len(v.disclosureAnims), tt.HasText("spring_layout.go"))
		}

		// 3. Interruptible mid-flight reversal: open -> 96ms -> click close -> settles closed cleanly.
		if err := tt.Click("调用了 5 个工具"); err != nil {
			t.Fatalf("re-open tool segment for reversal (live=%v): %v", liveRun, err)
		}
		for range 6 {
			tt.Advance(16 * time.Millisecond)
		}
		if err := tt.Click("调用了 5 个工具"); err != nil {
			t.Fatalf("mid-flight reverse close tool segment (live=%v): %v", liveRun, err)
		}
		for range 24 {
			tt.Advance(16 * time.Millisecond)
		}
		if len(v.disclosureAnims) != 0 || tt.HasText("spring_layout.go") {
			t.Fatalf("tool segment mid-flight reversal must settle closed cleanly (live=%v anims=%d)", liveRun, len(v.disclosureAnims))
		}
	}

	t.Run("settled", func(t *testing.T) { runCase(t, false) })
	t.Run("live-spine", func(t *testing.T) { runCase(t, true) })
}

func TestInitialDispatchDoesNotShowQueuedAndTurnHeaderLayout(t *testing.T) {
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
	runID := "cold-start-dispatch"

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Dispatching,
		CreatedAt: now.Add(-2 * time.Second),
		StartedAt: now.Add(-2 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "cs/in", RunID: runID, Kind: "input", Title: "User", Text: "首次启动检查状态"},
	}

	// 1. deriveNowLineInfo must treat initial Dispatching (and lone Queued) as Thinking,
	//    never "排队中", while still returning nowKindQueued when queued behind an active run.
	th, _ := s.current()
	if info := s.deriveNowLineInfo(th, s.snapshot.Runs[0], v.history, now); info.kind != nowKindThink {
		t.Fatalf("initial Dispatching run must derive nowKindThink, got %q", info.kind)
	}
	loneQueued := domain.Run{ID: "lone-q", ThreadID: thID, Kind: "agent", State: domain.Queued, CreatedAt: now}
	s.snapshot.Runs = []domain.Run{loneQueued}
	if info := s.deriveNowLineInfo(th, loneQueued, nil, now); info.kind != nowKindThink {
		t.Fatalf("lone Queued run with no other active run must derive nowKindThink, got %q", info.kind)
	}
	s.snapshot.Runs = []domain.Run{
		loneQueued,
		{ID: runID, ThreadID: thID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-2 * time.Second)},
	}
	if info := s.deriveNowLineInfo(th, loneQueued, nil, now); info.kind != nowKindQueued {
		t.Fatalf("Queued run waiting behind an active run must derive nowKindQueued, got %q", info.kind)
	}

	// 2. Render initial Dispatching run: must show live turn header ("已工作 2 秒") + "思考中",
	//    and must NEVER display "排队中" or "已排队".
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Dispatching,
		CreatedAt: now.Add(-2 * time.Second),
		StartedAt: now.Add(-2 * time.Second),
	}}
	s.timelineCache.rows = nil
	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if tt.HasText("排队中") || tt.HasText("已排队") {
		t.Fatalf("initial Dispatching launch must never display 排队中/已排队, texts=%v", tt.Texts())
	}
	if !tt.HasText("已工作 2 秒") || !tt.HasText("思考中") {
		t.Fatalf("expected live turn header '已工作 2 秒' and '思考中' during initial Dispatching, texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "initial-dispatch-light", tt)
	}
}

func TestLiveToolCallUnfoldAnimationAndSummaryOnlyCollapsedBar(t *testing.T) {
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
	runID := "tool-unfold-run"

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-12 * time.Second),
		StartedAt: now.Add(-12 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "tu/in", RunID: runID, Kind: "input", Title: "User", Text: "检查改动并提交"},
		{Seq: 2, ID: "tu/a1", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed", Text: "我先暂存相关文件并检查编辑差异。"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(200 * time.Millisecond)

	// 1. A new tool call arrives AFTER assistant prose (creating a brand-new live-trace list row).
	//    It must unfold smoothly across multiple frames instead of slamming at full height on Frame 0,
	//    and while collapsed must show ONLY summary counts (never raw command/path arguments).
	v.history = append(v.history,
		domain.Entry{Seq: 3, ID: "tu/ed1", RunID: runID, Kind: "tool", Title: "File changes", Status: "completed",
			StartedAt: tt.Now().Add(-4 * time.Second), EndedAt: tt.Now().Add(-2 * time.Second),
			Text: "internal/ui/nebula_sidebar.go\n@@ -1 +1,2 @@\n-old\n+new\n"},
		domain.Entry{Seq: 4, ID: "tu/git1", RunID: runID, Kind: "tool", Title: "Shell · git add internal/ui/nebula_sidebar.go internal/ui/chat.go",
			Status: "inProgress", StartedAt: tt.Now().Add(-9 * time.Second)},
	)
	s.timelineCache.rows = nil
	tt.Frame()

	if !v.liveArrived["tu/ed1"] || !v.liveArrived["tu/git1"] {
		t.Fatalf("expected newly arrived live tools to be marked in v.liveArrived, got %+v", v.liveArrived)
	}
	if !tt.FramePending() {
		t.Fatal("newly arrived tool bar must animate smoothly across frames instead of snapping in 1 frame")
	}
	// On Frame 0, entrance progress starts at 0 and smoothly unfolds over 240ms.
	midFrames := 0
	for range 18 {
		tt.Advance(16 * time.Millisecond)
		if tt.FramePending() {
			midFrames++
		}
	}
	if midFrames < 8 {
		t.Fatalf("expected smooth multi-frame tool unfold animation (~240ms), got only %d animating frames", midFrames)
	}

	if !tt.HasText("调用了 2 个工具") || !tt.HasText("编辑了 1 次") {
		t.Fatalf("expected collapsed live tool bar summary ('调用了 2 个工具' + '编辑了 1 次'), texts=%v", tt.Texts())
	}
	if tt.HasText("add internal/ui/nebula_sidebar.go") || tt.HasText("nebula_sidebar.go") {
		t.Fatalf("collapsed live tool bar must NOT display raw tool command/paths, texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "tool-collapsed-summary-only-light", tt)
	}

	// 2. When the tool finishes and settles as a mid-turn segment, it still hides raw tool arguments
	//    and shows ONLY summary counts until clicked to expand.
	v.history[3].Status = "completed (0)"
	v.history[3].EndedAt = tt.Now()
	s.timelineCache.rows = nil
	tt.Frame()
	for range 30 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("调用了 2 个工具") || !tt.HasText("编辑了 1 次") {
		t.Fatalf("expected settled collapsed tool segment summary ('调用了 2 个工具' + '编辑了 1 次'), texts=%v", tt.Texts())
	}
	if tt.HasText("add internal/ui/nebula_sidebar.go") || tt.HasText("nebula_sidebar.go") {
		t.Fatalf("collapsed settled tool segment must NOT display raw tool command/paths, texts=%v", tt.Texts())
	}

	// Expanding on demand reveals the underlying edited file / command details cleanly.
	if err := tt.Click("调用了 2 个工具"); err != nil {
		t.Fatalf("click to expand collapsed tool segment: %v", err)
	}
	tt.Advance(240 * time.Millisecond)
	if !tt.HasText("nebula_sidebar.go") {
		t.Fatalf("expanding tool segment should reveal individual tool details, texts=%v", tt.Texts())
	}
}

func TestCollapsedToolBarWrenchIconAndSettledSegmentFolding(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	// 1. segmentLeadIcon MUST use Wrench for single/multi regular tool bars (never FileText/GitBranch),
	//    and GitFork only when a segment contains solely subagents.
	readRow := timelineRow{kind: timelineRowToolStep, tools: []domain.Entry{
		{ID: "r1", Kind: "tool", Title: "read_file", Status: "completed", Text: `{"Path":"README.md"}`},
	}}
	gitRow := timelineRow{kind: timelineRowToolStep, tools: []domain.Entry{
		{ID: "g1", Kind: "tool", Title: "Shell · git fetch origin --prune", Status: "completed (0)"},
	}}
	subRow := timelineRow{kind: timelineRowSubagentGroup, tools: []domain.Entry{
		{ID: "sub1", Kind: "tool", Title: "invoke_subagent", Status: "completed", Text: `{"Role":"Audit"}`},
	}}
	if got := s.segmentLeadIcon([]timelineRow{readRow}); got != kubai.Wrench() {
		t.Fatalf("single read_file collapsed tool bar must use kubai.Wrench(), got %v", got)
	}
	if got := s.segmentLeadIcon([]timelineRow{gitRow}); got != kubai.Wrench() {
		t.Fatalf("single git collapsed tool bar must use kubai.Wrench(), got %v", got)
	}
	if got := s.segmentLeadIcon([]timelineRow{subRow}); got != kubai.GitFork() {
		t.Fatalf("pure subagent segment bar should use kubai.GitFork(), got %v", got)
	}

	// 2. Settled completed turn with interleaved tools & thinking must keep tool spans folded
	//    into "[Wrench] 调用了 N 个工具 >" bars when expanding "已工作 N 秒", instead of dumping
	//    raw tool commands directly, and clicking "调用了 1 个工具" must glide open smoothly.
	thID := s.selected
	s.snapshot.Threads[0].Runtime = "agy"
	const runID = "run-settled-tool-segs"
	exitOK := 0
	s.snapshot.Runs = []domain.Run{{
		ID:         runID,
		ThreadID:   thID,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-42 * time.Second),
		StartedAt:  now.Add(-42 * time.Second),
		FinishedAt: now,
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "st/in", RunID: runID, Kind: "input", Title: "User", Text: "提交代码并推送"},
		{Seq: 2, ID: "st/t1", RunID: runID, Kind: "tool", Title: "Shell · git fetch origin --prune", Status: "completed (0)", ExitCode: &exitOK,
			StartedAt: now.Add(-40 * time.Second), EndedAt: now.Add(-36700 * time.Millisecond), Text: ""},
		{Seq: 3, ID: "st/th1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
			StartedAt: now.Add(-36 * time.Second), EndedAt: now.Add(-33 * time.Second),
			Text: "The user information reveals a rebranding, possibly affecting the application's configuration."},
		{Seq: 4, ID: "st/t2", RunID: runID, Kind: "tool", Title: `Shell · Write-Output "=== .vortex worktree ==="`, Status: "completed (0)", ExitCode: &exitOK,
			StartedAt: now.Add(-32 * time.Second), EndedAt: now.Add(-30300 * time.Millisecond), Text: "=== .vortex worktree ==="},
		{Seq: 5, ID: "st/th2", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
			StartedAt: now.Add(-30 * time.Second), EndedAt: now.Add(-29 * time.Second),
			Text: "Both active workspaces are clean, with no local changes, and are at the commit 96789de."},
		{Seq: 6, ID: "st/asst", RunID: runID, Kind: "assistant", Title: "AGY", Status: "completed",
			Text: "当前工作区没有任何待提交或待推送的修改。"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(200 * time.Millisecond)

	// Expand settled turn header ("已工作 42 秒"): thinking blocks & collapsed "调用了 1 个工具" bars appear,
	// while raw commands ("fetch origin --prune" / "Write-Output") stay hidden inside their tool bars.
	if err := tt.Click("已工作 42 秒"); err != nil {
		t.Fatalf("click settled turn header: %v", err)
	}
	for range 26 {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FramePending() {
		t.Fatal("expanded settled turn header must settle to 0 FPS")
	}
	if !tt.HasText("调用了 1 个工具") || !tt.HasText("思考了 3 秒") || !tt.HasText("思考了 1 秒") {
		t.Fatalf("expected collapsed '调用了 1 个工具' bars interleaved with thinking blocks, texts=%v", tt.Texts())
	}
	if tt.HasText("fetch origin --prune") || tt.HasText("Write-Output") {
		t.Fatalf("expanded settled turn must NOT dump raw tool commands directly before expanding tool segment, texts=%v", tt.Texts())
	}

	if dir := os.Getenv("AKIVLI_TOOL_SEG_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "settled-tool-segments-collapsed-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "settled-tool-segments-collapsed-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// Clicking the first "调用了 1 个工具" bar smoothly glides the sibling thinking block downward over >= 3 frames
	// and reveals "fetch origin --prune" cleanly on a left rail at 0 FPS rest.
	thinkBefore, okTB := tt.Find("思考了 3 秒")
	if !okTB {
		t.Fatal("missing '思考了 3 秒' anchor below first tool bar")
	}
	if err := tt.Click("调用了 1 个工具"); err != nil {
		t.Fatalf("click collapsed tool segment: %v", err)
	}
	tt.Frame()
	if len(v.disclosureAnims) == 0 {
		t.Fatal("expected settled tool segment click to start disclosureAnim")
	}
	prevY := thinkBefore.Y
	glideSteps := 0
	for range 26 {
		tt.Advance(16 * time.Millisecond)
		if r, ok := tt.Find("思考了 3 秒"); ok {
			if r.Y > prevY+1 {
				glideSteps++
			}
			prevY = r.Y
		}
	}
	if glideSteps < 3 {
		t.Fatalf("expected smooth multi-frame glide when expanding settled tool segment, steps=%d", glideSteps)
	}
	if len(v.disclosureAnims) != 0 || tt.FramePending() {
		t.Fatalf("expanded settled tool segment must settle cleanly to 0 FPS (anims=%d pending=%v)", len(v.disclosureAnims), tt.FramePending())
	}
	if !tt.HasText("fetch origin --prune") {
		t.Fatalf("expected underlying git command visible after expanding tool segment, texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_TOOL_SEG_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "settled-tool-segment-expanded-light", tt)
	}
}
