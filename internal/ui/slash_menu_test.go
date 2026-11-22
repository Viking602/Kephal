package ui

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
	"github.com/egoist/mygo/ui"
)

func seedSlashProbes(now time.Time) map[string]agent.Info {
	probes := seedHUDProbes(now)
	codex := probes["codex"]
	codex.Commands = []domain.AgentCommand{
		{Name: "frontend-design", DisplayName: "Frontend Design", Description: "Build distinctive, production-grade UI interfaces", Kind: domain.CommandKindSkill, Scope: "user", Path: `C:\Users\demo\.agents\skills\frontend-design\SKILL.md`, Source: "codex"},
		{Name: "vibe-product-polish", Description: "Visual hierarchy and aesthetic polish pass", Kind: domain.CommandKindSkill, Scope: "project", Path: `D:\code\Akivili\.agents\skills\vibe-product-polish\SKILL.md`, Source: "codex"},
		{Name: "codex-prompt-release", Description: "Prepare release notes from recent commits", ArgumentHint: "<version>", Kind: domain.CommandKindSlash, Scope: "user", Source: "codex"},
	}
	probes["codex"] = codex

	claude := probes["claude"]
	claude.Commands = []domain.AgentCommand{
		{Name: "claude-design", Description: "Claude UI architecture skill", Kind: domain.CommandKindSkill, Scope: "user", Path: `C:\Users\demo\.claude\skills\claude-design\SKILL.md`, Source: "claude"},
		{Name: "sc:analyze", Description: "Comprehensive multi-domain code analysis", ArgumentHint: "[target]", Kind: domain.CommandKindSlash, Scope: "plugin", Source: "claude"},
		{Name: "security-review", Description: "Complete a security review of pending changes", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
	}
	probes["claude"] = claude

	agy := probes["agy"]
	agy.Commands = []domain.AgentCommand{
		{Name: "agy-customizations", Description: "Guide for AGY skills, rules, and workflows", Kind: domain.CommandKindSkill, Scope: "builtin", Path: `C:\Users\demo\.gemini\antigravity-cli\builtin\skills\agy-customizations\SKILL.md`, Source: "agy"},
		{Name: "run-workflow", Description: "Orchestrate parallel multi-agent Python workflows", Kind: domain.CommandKindSkill, Scope: "builtin", Path: `C:\Users\demo\.gemini\antigravity-cli\builtin\skills\run-workflow\SKILL.md`, Source: "agy"},
	}
	probes["agy"] = agy
	return probes
}

func TestSlashMenuPerAgentIsolationAndSkillInvocation(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedSlashProbes(now)

	threadID := s.selected
	runID := "run-skill-demo"
	s.snapshot.Runs = []domain.Run{
		{
			ID:         runID,
			ThreadID:   threadID,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-40 * time.Second),
			StartedAt:  now.Add(-38 * time.Second),
			FinishedAt: now.Add(-12 * time.Second),
			Skills:     []domain.SkillInvocation{{Name: "frontend-design", Path: `C:\Users\demo\.agents\skills\frontend-design\SKILL.md`}},
		},
	}
	v := s.session(threadID)
	v.history = []domain.Entry{
		{
			Seq:    1,
			ID:     "e-in-skill",
			RunID:  runID,
			Kind:   "input",
			Title:  "User",
			Text:   "帮我优化斜杠命令与技能调用菜单的层次和交互细节",
			Skills: []domain.SkillInvocation{{Name: "frontend-design", Path: `C:\Users\demo\.agents\skills\frontend-design\SKILL.md`}},
		},
		{
			Seq:    2,
			ID:     "e-asst-skill",
			RunID:  runID,
			Kind:   "assistant",
			Title:  "Codex",
			Text:   "已按 frontend-design 技能规范完成命令面板与技能芯片的视觉升级。",
			Status: "completed",
		},
	}

	tester := ui.NewTester(s.view, 1280, 820)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settle := func() {
		tester.Frame()
		for elapsed := time.Duration(0); tester.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
			tester.Advance(16 * time.Millisecond)
		}
		if tester.FramePending() {
			t.Fatal("UI did not settle to 0 FPS at idle")
		}
	}

	// 1. Default thread is Codex: typing "/" shows Codex skills & commands, NOT Claude's sc:analyze or AGY's /grill-me.
	v.draft = "/"
	v.skills = []domain.SkillInvocation{{Name: "vibe-product-polish", Path: `D:\code\Akivili\.agents\skills\vibe-product-polish\SKILL.md`}}
	settle()

	if !tester.HasText("$frontend-design") || !tester.HasText("/fast") || !tester.HasText("/compact") {
		t.Fatal("expected Codex skills and commands in slash menu when Codex is selected")
	}
	if tester.HasText("/sc:analyze") || tester.HasText("/grill-me") || tester.HasText("$claude-design") {
		t.Fatal("Codex slash menu leaked Claude/AGY commands")
	}
	// Sent user bubble must show the invoked skill badge!
	if !tester.HasText("frontend-design") {
		t.Fatal("expected sent user bubble to display frontend-design skill badge")
	}

	if dir := os.Getenv("AKIVLI_SLASH_PREVIEW_DIR"); dir != "" {
		saveSnapshot(t, dir, "slash-menu-codex-light", tester)
		s.prefs.Appearance = "dark"
		settle()
		saveSnapshot(t, dir, "slash-menu-codex-dark", tester)
		s.prefs.Appearance = "light"
		settle()
	}

	// 2. Switch active thread agent to Claude Code -> menu immediately loads ONLY Claude commands & skills,
	//    and reconciles/removes Codex-only attached skill chips!
	claudeRT := "claude"
	claudeModel := "claude-opus-4-6"
	s.updateThreadConfig(threadID, &claudeRT, &claudeModel, nil, nil, nil)
	v.draft = "/"
	settle()

	if len(v.skills) != 0 {
		t.Fatalf("expected Codex-only skill chip to be reconciled out when switching to Claude, got %+v", v.skills)
	}
	if !tester.HasText("$claude-design") || !tester.HasText("/sc:analyze") || !tester.HasText("/security-review") {
		t.Fatal("expected Claude skills and commands after switching agent to Claude Code")
	}
	if tester.HasText("/fast") || tester.HasText("/grill-me") || tester.HasText("$frontend-design") {
		t.Fatal("Claude slash menu leaked Codex/AGY commands")
	}

	if dir := os.Getenv("AKIVLI_SLASH_PREVIEW_DIR"); dir != "" {
		saveSnapshot(t, dir, "slash-menu-claude-light", tester)
	}

	// 3. Switch active thread agent to AGY -> menu immediately loads ONLY AGY commands & skills!
	agyRT := "agy"
	agyModel := "gemini-4-neon"
	s.updateThreadConfig(threadID, &agyRT, &agyModel, nil, nil, nil)
	v.draft = "/"
	settle()

	if !tester.HasText("$agy-customizations") || !tester.HasText("/grill-me") || !tester.HasText("/boost") {
		t.Fatal("expected AGY skills and commands after switching agent to AGY")
	}
	if tester.HasText("/fast") || tester.HasText("/sc:analyze") || tester.HasText("$claude-design") {
		t.Fatal("AGY slash menu leaked Codex/Claude commands")
	}

	// 4. Inline "$" trigger filters strictly to skills and clicking a skill attaches a chip & cleans up "$token".
	v.draft = "帮我分析一下 $agy"
	settle()
	if !tester.HasText("$agy-customizations") {
		t.Fatal("expected $agy inline trigger to open skill menu with agy-customizations")
	}
	if tester.HasText("/boost") {
		t.Fatal("expected $ skill trigger to show only skills, not slash commands")
	}
	skillRow, ok := tester.AccessByRole(ui.RoleButton, "agy-customizations")
	if !ok {
		t.Fatalf("expected clickable skill row agy-customizations, texts=%v", tester.Texts())
	}
	tester.ClickAt(skillRow.Bounds.X+skillRow.Bounds.W/2, skillRow.Bounds.Y+skillRow.Bounds.H/2)
	settle()
	if len(v.skills) != 1 || v.skills[0].Name != "agy-customizations" {
		t.Fatalf("expected agy-customizations attached as skill chip, got %+v", v.skills)
	}
	if v.draft != "帮我分析一下" {
		t.Fatalf("expected trailing $agy stripped cleanly, got %q", v.draft)
	}

	// 5. Sending message with attached skill chip preserves Skills on queued run and clears composer chips.
	s.send(threadID)
	settle()
	if len(v.skills) != 0 {
		t.Fatalf("expected composer skills cleared after send, got %+v", v.skills)
	}
	if len(s.snapshot.Runs) == 0 || len(s.snapshot.Runs[0].Skills) != 1 || s.snapshot.Runs[0].Skills[0].Name != "agy-customizations" {
		t.Fatalf("expected queued run to carry attached skill, got %+v", s.snapshot.Runs[0])
	}

	// 6. Direct host slash commands work for the active agent (/diff opens Changes panel, /effort updates effort).
	v.draft = "/diff"
	tgt := slashMenuTarget{
		keyPrefix: "sess-" + threadID,
		threadID:  threadID,
		runtimeID: "agy",
		draft:     &v.draft,
		skills:    &v.skills,
		menu:      &v.slashMenu,
	}
	if !s.tryExecuteHostSlashCommand(tgt) {
		t.Fatal("expected /diff to execute as host action")
	}
	if !s.prefs.ShowWorkspace || s.page != 1 {
		t.Fatalf("expected /diff to open Workspace Changes tab (page=1), got show=%v page=%d", s.prefs.ShowWorkspace, s.page)
	}

	// Switch back to Codex and test Codex-only /fast host command.
	codexRT := "codex"
	s.updateThreadConfig(threadID, &codexRT, nil, nil, nil, nil)
	v.draft = "/fast"
	tgt.runtimeID = "codex"
	if !s.tryExecuteHostSlashCommand(tgt) {
		t.Fatal("expected /fast to execute on Codex")
	}
	var gotTier domain.ServiceTier
	for _, th := range s.snapshot.Threads {
		if th.ID == threadID {
			gotTier = th.ServiceTier
		}
	}
	if gotTier != domain.TierFast {
		t.Fatalf("expected /fast to set Codex service tier to fast, got %q", gotTier)
	}
}

func TestNewSessionSlashMenuAndAgentSwitching(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.probes = seedSlashProbes(now)
	s.openNew()
	s.selectNewModel("codex", "gpt-5.4")

	tester := ui.NewTester(s.view, 1280, 820)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tester.Frame()

	// Click the toolbar "Invoke skill" (`✨`) button on the new-session composer.
	btn, ok := tester.AccessByRole(ui.RoleButton, s.tr("Invoke skill"))
	if !ok {
		t.Fatalf("expected Invoke skill toolbar button on new-session composer, texts=%v", tester.Texts())
	}
	tester.ClickAt(btn.Bounds.X+btn.Bounds.W/2, btn.Bounds.Y+btn.Bounds.H/2)
	tester.Frame()

	if !tester.HasText("$frontend-design") {
		t.Fatal("expected Codex skill menu to open when clicking Invoke skill on new-session canvas")
	}
	// Click skill -> attaches chip even with empty prompt, and Send button becomes enabled!
	row, ok := tester.AccessByRole(ui.RoleButton, "frontend-design")
	if !ok {
		t.Fatalf("expected frontend-design skill row, texts=%v", tester.Texts())
	}
	tester.ClickAt(row.Bounds.X+row.Bounds.W/2, row.Bounds.Y+row.Bounds.H/2)
	tester.Frame()
	if len(s.newSkills) != 1 || s.newSkills[0].Name != "frontend-design" {
		t.Fatalf("expected frontend-design attached on new session, got %+v", s.newSkills)
	}
	// Switching new-session agent to Claude reconciles out Codex-only skills & switches catalog to Claude!
	s.selectNewModel("claude", "claude-opus-4-6")
	s.newDraft = "/"
	tester.Frame()
	if len(s.newSkills) != 0 {
		t.Fatalf("expected Codex-only skill removed when switching new-session agent to Claude, got %+v", s.newSkills)
	}
	if !tester.HasText("/sc:analyze") {
		t.Fatal("expected Claude commands on new-session canvas after switching agent to Claude")
	}
	_ = filepath.Clean("")
}
