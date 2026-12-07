package ui

import (
	"fmt"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestArchiveConfirmationAndHideFromHomeSidebar(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Projects = []domain.Project{
		{ID: "p-alpha", Name: "AlphaApp", Path: "/code/alpha", Branch: "main"},
		{ID: "p-beta", Name: "BetaCore", Path: "/code/beta", Branch: "main"},
	}
	s.snapshot.Threads = []domain.Thread{
		{ID: "th-1", ProjectID: "p-alpha", Title: "修复支付超时重试", Runtime: "codex", Branch: "main"},
		{ID: "th-2", ProjectID: "p-alpha", Title: "整理数据库迁移脚本", Runtime: "claude", Branch: "main"},
		{ID: "th-running", ProjectID: "p-beta", Title: "运行中的构建任务", Runtime: "codex", Branch: "main"},
		{ID: "th-arch", ProjectID: "p-beta", Title: "旧版本发布前核查", Runtime: "agy", Branch: "main", Archived: true, StorageTier: domain.StorageTierArchived, ArchivedAt: now.Add(-2 * time.Hour)},
	}
	s.snapshot.Runs = []domain.Run{
		{ID: "r-1", ThreadID: "th-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-10 * time.Minute), FinishedAt: now.Add(-9 * time.Minute)},
		{ID: "r-2", ThreadID: "th-2", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-20 * time.Minute), FinishedAt: now.Add(-19 * time.Minute)},
		{ID: "r-run", ThreadID: "th-running", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-2 * time.Minute), StartedAt: now.Add(-2 * time.Minute)},
	}
	s.selected = "th-1"
	s.project = "p-alpha"
	s.prefs.Settled = map[string]bool{}

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Home sidebar must NOT show archived thread or legacy "已收尾" terminology.
	if tt.HasText("旧版本发布前核查") {
		t.Fatal("archived session must not appear on the home sidebar")
	}
	if tt.HasText("已收尾") || tt.HasText("收尾") {
		t.Fatalf("legacy 收尾 wording must not appear on the home page, texts=%v", tt.Texts())
	}

	// 2. Right-clicking an active session shows "归档会话" and clicking it triggers two-step confirmation.
	if err := tt.RightClick("整理数据库迁移脚本"); err != nil {
		t.Fatalf("right-click active session: %v", err)
	}
	tt.Frame()
	if !tt.HasText("归档会话") {
		t.Fatalf("context menu missing 归档会话, texts=%v", tt.Texts())
	}
	if tt.HasText("标记为已收尾") {
		t.Fatal("context menu must not contain legacy 标记为已收尾")
	}
	if err := tt.Click("归档会话"); err != nil {
		t.Fatalf("click 归档会话: %v", err)
	}
	if !s.needsConfirm || !s.confirmPrimary {
		t.Fatalf("expected primary archive confirmation modal open, needsConfirm=%v primary=%v", s.needsConfirm, s.confirmPrimary)
	}
	if s.isSettled("th-2") {
		t.Fatal("session must NOT be archived before user confirms")
	}
	if !tt.HasText("确认归档") || !tt.HasText("AlphaApp · 整理数据库迁移脚本") {
		t.Fatalf("archive confirmation dialog missing expected title/detail, texts=%v", tt.Texts())
	}

	// 3. Clicking Cancel aborts archiving cleanly.
	if err := tt.Click("取消"); err != nil {
		t.Fatalf("click cancel in archive confirm modal: %v", err)
	}
	if s.needsConfirm || s.isSettled("th-2") {
		t.Fatalf("canceling archive dialog must keep session active (needsConfirm=%v archived=%v)", s.needsConfirm, s.isSettled("th-2"))
	}

	// 4. Hovering the sidebar row and clicking the archive icon button also requires confirmation.
	row, ok := tt.AccessByRole(ui.RoleButton, "修复支付超时重试")
	if !ok {
		t.Fatal("expected th-1 button in sidebar")
	}
	tt.MoveTo(ui.Point{X: row.Bounds.X + row.Bounds.W*0.5, Y: row.Bounds.Y + row.Bounds.H*0.5})
	tt.Frame()
	if !tt.HasText("归档会话") {
		t.Fatalf("expected hover archive button labeled 归档会话, texts=%v", tt.Texts())
	}
	if err := tt.Click("归档会话"); err != nil {
		t.Fatalf("click hover archive button: %v", err)
	}
	if !s.needsConfirm || s.isSettled("th-1") {
		t.Fatalf("hover archive button must open confirmation modal before archiving")
	}
	if err := tt.Click("确认归档"); err != nil {
		t.Fatalf("click 确认归档: %v", err)
	}
	if !s.isSettled("th-1") {
		t.Fatal("th-1 should be archived after confirming")
	}
	if s.selected != "th-2" {
		t.Fatalf("archiving the active session should switch selection to another active session in same project, got %q", s.selected)
	}
	if _, stillInSidebar := tt.AccessByRole(ui.RoleButton, "修复支付超时重试"); stillInSidebar {
		t.Fatal("archived th-1 should immediately disappear from home sidebar")
	}
	if !tt.HasText("已归档「修复支付超时重试」") {
		t.Fatalf("expected archive confirmation toast, texts=%v", tt.Texts())
	}

	// 5. Attempting Mod+E on a running session warns and does NOT open confirmation modal.
	viewContext.Post(func() { s.setSelected("th-running") })
	tt.Frame()
	tt.Key(ui.Cmd, ui.KeyE)
	if s.needsConfirm || s.isSettled("th-running") {
		t.Fatalf("running session must not open archive confirm or archive (needsConfirm=%v archived=%v)", s.needsConfirm, s.isSettled("th-running"))
	}
}

func TestSettingsArchivedPageGroupingCollapsedPaginationAndActions(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil

	s.snapshot.Projects = []domain.Project{
		{ID: "p-alpha", Name: "AlphaService", Path: "/code/alpha", Branch: "main"},
		{ID: "p-beta", Name: "BetaConsole", Path: "/code/beta", Branch: "main"},
		{ID: "p-empty", Name: "EmptyRepo", Path: "/code/empty", Branch: "main"},
	}

	threads := []domain.Thread{
		{ID: "active-1", ProjectID: "p-alpha", Title: "当前活跃任务", Runtime: "codex", Branch: "main"},
	}
	// 24 archived sessions in AlphaService (newest first: Task 01 .. Task 24)
	for i := 1; i <= 24; i++ {
		threads = append(threads, domain.Thread{
			ID:          fmt.Sprintf("arch-a-%02d", i),
			ProjectID:   "p-alpha",
			Title:       fmt.Sprintf("Alpha 归档任务 %02d", i),
			Runtime:     "codex",
			Branch:      "main",
			Archived:    true,
			StorageTier: domain.StorageTierArchived,
			ArchivedAt:  now.Add(-time.Duration(i) * time.Hour),
		})
	}
	// 3 archived sessions in BetaConsole
	for i := 1; i <= 3; i++ {
		threads = append(threads, domain.Thread{
			ID:          fmt.Sprintf("arch-b-%02d", i),
			ProjectID:   "p-beta",
			Title:       fmt.Sprintf("Beta 归档任务 %02d", i),
			Runtime:     "claude",
			Branch:      "main",
			Archived:    true,
			StorageTier: domain.StorageTierArchived,
			ArchivedAt:  now.Add(-time.Duration(i) * time.Hour),
		})
	}
	s.snapshot.Threads = threads
	s.selected = "active-1"
	s.project = "p-alpha"
	s.prefs.Settled = map[string]bool{}

	// Open Settings and navigate to the dedicated "已归档会话" page.
	s.openSettings(0, "")
	tt, viewContext := newUITesterWithContext(s.view, 1360, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if err := tt.Click("已归档会话"); err != nil {
		t.Fatalf("click 已归档会话 nav tab: %v", err)
	}
	if s.settingsTab != 11 {
		t.Fatalf("expected settingsTab=11, got %d", s.settingsTab)
	}

	// 1. Shows projects with archived tasks only; EmptyRepo is omitted; summary shows 27 tasks / 2 projects.
	if !tt.HasText("AlphaService") || !tt.HasText("BetaConsole") {
		t.Fatalf("expected both archived project groups visible, texts=%v", tt.Texts())
	}
	if tt.HasText("EmptyRepo") {
		t.Fatal("project with 0 archived sessions should not render an empty group")
	}
	if !tt.HasText("共 27 个任务 · 2 个项目") || !tt.HasText("24 个任务") || !tt.HasText("3 个任务") {
		t.Fatalf("expected archived counts in header and group pills, texts=%v", tt.Texts())
	}

	// 2. All project groups are collapsed by default: ZERO task titles rendered before expanding.
	if tt.HasText("Alpha 归档任务 01") || tt.HasText("Beta 归档任务 01") {
		t.Fatalf("archived project groups must be collapsed by default, texts=%v", tt.Texts())
	}

	// 3. Expand AlphaService: shows first 10 tasks by default, hides 11..24, displays "查看更多（还有 14 条）".
	if err := tt.Click("AlphaService"); err != nil {
		t.Fatalf("click AlphaService header to expand: %v", err)
	}
	if !tt.HasText("Alpha 归档任务 01") || !tt.HasText("Alpha 归档任务 10") {
		t.Fatalf("expected first 10 Alpha archived tasks after expanding, texts=%v", tt.Texts())
	}
	if tt.HasText("Alpha 归档任务 11") {
		t.Fatal("only 10 tasks should be displayed by default before clicking 查看更多")
	}
	if tt.HasText("Beta 归档任务 01") {
		t.Fatal("expanding AlphaService must leave BetaConsole collapsed")
	}
	if !tt.HasText("已显示 10 / 24") || !tt.HasText("查看更多（还有 14 条）") {
		t.Fatalf("expected pagination status and 查看更多 button, texts=%v", tt.Texts())
	}

	// 4. Click "查看更多" once -> shows 20 tasks, remaining 4.
	if err := tt.Click("查看更多（还有 14 条）"); err != nil {
		t.Fatalf("click 查看更多 first page: %v", err)
	}
	if !tt.HasText("Alpha 归档任务 20") || tt.HasText("Alpha 归档任务 21") {
		t.Fatalf("expected tasks 1..20 after first 查看更多 click, texts=%v", tt.Texts())
	}
	if !tt.HasText("已显示 20 / 24") || !tt.HasText("查看更多（还有 4 条）") {
		t.Fatalf("expected 20/24 progress and 4 remaining, texts=%v", tt.Texts())
	}

	// 5. Scroll down and click "查看更多" again -> shows all 24 tasks; "收起" resets back to 10.
	tt.Scroll(ui.Point{X: 800, Y: 500}, 0, 800)
	tt.Frame()
	if err := tt.Click("查看更多（还有 4 条）"); err != nil {
		t.Fatalf("click 查看更多 second page: %v", err)
	}
	tt.Scroll(ui.Point{X: 800, Y: 500}, 0, 800)
	tt.Frame()
	if !tt.HasText("Alpha 归档任务 24") || !tt.HasText("已显示 24 / 24") {
		t.Fatalf("expected all 24 tasks after second 查看更多 click, texts=%v", tt.Texts())
	}
	if err := tt.Click("收起更多"); err != nil {
		t.Fatalf("click 收起更多 to reset page limit: %v", err)
	}
	tt.Scroll(ui.Point{X: 800, Y: 500}, 0, -2000)
	tt.Frame()
	if tt.HasText("Alpha 归档任务 11") || !tt.HasText("已显示 10 / 24") {
		t.Fatalf("expected 收起 to reset displayed items back to 10, texts=%v", tt.Texts())
	}

	// 6. Collapse AlphaService, expand BetaConsole, and click "取消归档" on Beta 归档任务 01 -> restores without closing Settings.
	if err := tt.Click("AlphaService"); err != nil {
		t.Fatalf("collapse AlphaService: %v", err)
	}
	if err := tt.Click("BetaConsole"); err != nil {
		t.Fatalf("click BetaConsole header: %v", err)
	}
	if !tt.HasText("Beta 归档任务 01") {
		t.Fatalf("expected Beta archived tasks after expanding, texts=%v", tt.Texts())
	}
	if err := tt.Click("取消归档"); err != nil {
		t.Fatalf("click 取消归档 on Beta task: %v", err)
	}
	if !s.settings {
		t.Fatal("clicking 取消归档 should keep Settings open")
	}
	if s.isSettled("arch-b-01") {
		t.Fatal("arch-b-01 should be unarchived immediately")
	}
	if !tt.HasText("共 26 个任务 · 2 个项目") || !tt.HasText("2 个任务") || !tt.HasText("已取消归档「Beta 归档任务 01」") {
		t.Fatalf("expected archived counts and toast after unarchiving, texts=%v", tt.Texts())
	}
	if groupsAfter, totalAfter, _ := s.archivedProjectGroups(""); totalAfter != 26 {
		t.Fatalf("expected 26 total archived threads after unarchive, got %d (groups=%d)", totalAfter, len(groupsAfter))
	} else {
		for _, g := range groupsAfter {
			for _, th := range g.threads {
				if th.ID == "arch-b-01" {
					t.Fatal("arch-b-01 must no longer appear in archivedProjectGroups")
				}
			}
		}
	}

	// 6b. Search inside Settings -> 已归档会话 auto-expands matching project groups.
	viewContext.Post(func() {
		s.archivedUI.query = "Alpha 归档任务 24"
		s.bumpArchived()
	})
	tt.Frame()
	if !tt.HasText("Alpha 归档任务 24") || tt.HasText("Beta 归档任务 02") {
		t.Fatalf("search filter should show only matching archived task and auto-expand its project, texts=%v", tt.Texts())
	}
	viewContext.Post(func() {
		s.archivedUI.query = ""
		s.bumpArchived()
	})
	tt.Frame()

	// 7. Clicking an archived task title opens it in the main conversation with an archived banner.
	if err := tt.Click("Beta 归档任务 02"); err != nil {
		t.Fatalf("click archived task row to open: %v", err)
	}
	if s.settings {
		t.Fatal("clicking an archived task title should close Settings and open the conversation")
	}
	if s.selected != "arch-b-02" {
		t.Fatalf("expected selected=arch-b-02, got %q", s.selected)
	}
	if !tt.HasText("此会话已归档，发送新消息或点击取消归档即可恢复到首页侧边栏。") {
		t.Fatalf("expected archived banner when viewing an archived thread, texts=%v", tt.Texts())
	}

	// 8. Reopening Settings resets collapsed state and default page size 10.
	viewContext.Post(func() { s.openSettings(11, "") })
	tt.Frame()
	if len(s.archivedUI.expanded) != 0 || len(s.archivedUI.limits) != 0 {
		t.Fatalf("expected archivedUI expanded/limits reset on reopen, got expanded=%v limits=%v", s.archivedUI.expanded, s.archivedUI.limits)
	}
	if tt.HasText("Alpha 归档任务 01") || tt.HasText("Beta 归档任务 03") {
		t.Fatal("reopening Settings -> 已归档会话 must start with all project groups collapsed")
	}

	// 9. Verify disclosure animation settles cleanly to 0 FPS when ReduceMotion=false.
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	if err := tt.Click("BetaConsole"); err != nil {
		t.Fatalf("expand BetaConsole with motion: %v", err)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("archived project disclosure did not settle to 0 FPS")
	}
}
