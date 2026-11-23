package ui

import (
	"os"
	"strings"
	"testing"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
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
		Kind: "tool", Title: "t3-code / pull_request_read", Status: "completed",
		Text: `{"token":"sk-ant-1234567890abcdef","email":"alice@example.com"}`,
	})
	if ptMCP.Category != toolCatMCP || ptMCP.Object != "t3-code / pull_request_read" {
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

	var shortFolded, intrHasBar, intrFolded, intrHasDupWorkHdr, foundLiveHeader, foundExplore2, foundErrStandalone, foundRepeat2, foundPar2 bool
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
				if f.kind == timelineRowToolGroup && len(f.tools) == 2 {
					foundExplore2 = true
				}
				if f.kind == timelineRowToolStep && len(f.tools) == 1 && f.tools[0].ID == "l/err" {
					foundErrStandalone = true
				}
				if f.kind == timelineRowToolStep && len(f.tools) == 2 && f.tools[0].ID == "l/rep1" {
					foundRepeat2 = true
				}
				if f.kind == timelineRowToolStep && f.parallelTotal == 2 {
					foundPar2 = true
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
	if !foundLiveHeader || !foundExplore2 || !foundErrStandalone || !foundRepeat2 || !foundPar2 {
		t.Fatalf("live trace structure mismatch: liveHeader=%v explore2=%v errStandalone=%v repeat2=%v par2=%v",
			foundLiveHeader, foundExplore2, foundErrStandalone, foundRepeat2, foundPar2)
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
		if testingCount != 1 || !tt.HasText("6 步") || !tt.HasText("中断") {
			t.Fatalf("expected single collapsed live bar ('正在测试' + '6 步' + '中断', count=%d), texts=%v", testingCount, tt.Texts())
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

		// User clicks the live work bar to inspect live steps on demand.
		v.expanded["work-hdr/"+runID] = true
		tt.Advance(240 * time.Millisecond)

		if !tt.HasText("2 个文件 · 1 次搜索") {
			t.Fatalf("expected V1 ExploreGroup summary when live bar expanded, texts=%v", tt.Texts())
		}
		if !tt.HasText("定位订单取消的并发竞态路径") || tt.HasText("思考 3.0s") {
			t.Fatalf("expected settled thought to display first line directly without '思考' or duration, texts=%v", tt.Texts())
		}
		if tt.HasText("order_test.go:142: expected status=cancelled, got paid") || tt.HasText("order_service.go") {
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
			p := resolvePalette("t3-code", tc.dark, ui.Preferences{})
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
							{"r-web", "正在检索", "t3-code / pull_request_read", "2.4s", "agy", phaseToolWeb, 1.9},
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
		{"mcp-call", domain.Entry{Kind: "tool", Title: "t3-code / pull_request_read", Status: "inProgress", Text: `{}`}, phaseToolWeb, loopListen},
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
	// Expand the folded turn receipt so we inspect the full expanded trace.
	vSettled.expanded["work-hdr/settled-0fps-run"] = true

	tz := ui.NewTester(sSettled.view, 1280, 960)
	tz.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tz.Advance(450 * time.Millisecond)
	if tz.FramePending() {
		t.Fatal("settled trace must settle strictly to 0 FPS")
	}
	if !tz.HasText("Verifying Windows GUI subsystem & binary output") || !tz.HasText("6 段") || tz.HasText("16s") || tz.HasText("思考 16s") {
		t.Fatalf("expected 6 consecutive settled thoughts collapsed without '思考' prefix or duration, texts=%v", tz.Texts())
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
