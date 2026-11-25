package runtime

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"vortex/internal/domain"
)

func TestParseFrontmatter(t *testing.T) {
	raw := "\ufeff---\r\nname: frontend-design\r\ndescription: >\r\n  Create distinctive,\r\n  production-grade interfaces.\r\nargument-hint: \"<component>\"\r\n---\r\n\r\n# Heading\r\nBody text here."
	fm := ParseFrontmatter(raw)
	if fm.Name != "frontend-design" {
		t.Fatalf("expected name=frontend-design, got %q", fm.Name)
	}
	if fm.Description != "Create distinctive, production-grade interfaces." {
		t.Fatalf("unexpected folded description: %q", fm.Description)
	}
	if fm.ArgumentHint != "<component>" {
		t.Fatalf("unexpected argument-hint: %q", fm.ArgumentHint)
	}
	if fm.Body != "# Heading\nBody text here." {
		t.Fatalf("unexpected body: %q", fm.Body)
	}
}

func TestScanAndDiscoverRuntimeCommandsAgentIsolation(t *testing.T) {
	wt := t.TempDir()
	mustWrite := func(rel, content string) {
		t.Helper()
		full := filepath.Join(wt, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	mustWrite(".codex/prompts/deploy.md", "---\ndescription: Deploy staging release\nargument-hint: <env>\n---\nDeploy to $ARGUMENTS now.")
	mustWrite(".codex/skills/codex-only-skill/SKILL.md", "---\nname: codex-only-skill\ndescription: Codex workspace helper\n---\nInstructions.")
	mustWrite(".claude/commands/sc/analyze.md", "---\ndescription: Deep code analysis\nargument-hint: [target]\n---\nAnalyze target.")
	mustWrite(".claude/skills/claude-only-skill/SKILL.md", "---\nname: claude-only-skill\ndescription: Claude workspace helper\n---\nInstructions.")
	mustWrite(".agent/skills/agy-only-skill/SKILL.md", "---\nname: agy-only-skill\ndescription: AGY workspace helper\n---\nInstructions.")
	mustWrite(".agents/workflows/nightly.md", "---\ndescription: Run nightly checks\n---\nRun tests.")

	hasCmd := func(list []domain.AgentCommand, name string, kind domain.CommandKind) bool {
		for _, item := range list {
			if strings.EqualFold(item.Name, name) && (kind == "" || item.Kind == kind) {
				return true
			}
		}
		return false
	}

	codexList := DiscoverRuntimeCommands("codex", wt, nil)
	claudeList := DiscoverRuntimeCommands("claude", wt, nil)
	agyList := DiscoverRuntimeCommands("agy", wt, nil)

	// Codex gets its own prompts, skills, and built-ins (/fast, /compact), NOT Claude/AGY-exclusive ones.
	if !hasCmd(codexList, "deploy", domain.CommandKindSlash) || !hasCmd(codexList, "codex-only-skill", domain.CommandKindSkill) || !hasCmd(codexList, "fast", domain.CommandKindSlash) {
		t.Fatalf("missing expected Codex items in %+v", codexList)
	}
	if hasCmd(codexList, "sc:analyze", "") || hasCmd(codexList, "claude-only-skill", "") || hasCmd(codexList, "grill-me", "") {
		t.Fatalf("Codex catalog leaked Claude/AGY commands")
	}

	// Claude gets its own nested commands, skills, and built-ins (/security-review), NOT Codex/AGY-exclusive ones.
	if !hasCmd(claudeList, "sc:analyze", domain.CommandKindSlash) || !hasCmd(claudeList, "claude-only-skill", domain.CommandKindSkill) || !hasCmd(claudeList, "security-review", domain.CommandKindSlash) {
		t.Fatalf("missing expected Claude items")
	}
	if hasCmd(claudeList, "deploy", "") || hasCmd(claudeList, "codex-only-skill", "") || hasCmd(claudeList, "fast", "") || hasCmd(claudeList, "grill-me", "") {
		t.Fatalf("Claude catalog leaked Codex/AGY commands")
	}

	// AGY gets its own workflows, skills, and built-ins (/boost, /grill-me), NOT Codex/Claude-exclusive ones.
	if !hasCmd(agyList, "nightly", domain.CommandKindSlash) || !hasCmd(agyList, "agy-only-skill", domain.CommandKindSkill) || !hasCmd(agyList, "boost", domain.CommandKindSlash) || !hasCmd(agyList, "grill-me", domain.CommandKindSlash) {
		t.Fatalf("missing expected AGY items")
	}
	if hasCmd(agyList, "deploy", "") || hasCmd(agyList, "codex-only-skill", "") || hasCmd(agyList, "claude-only-skill", "") || hasCmd(agyList, "fast", "") {
		t.Fatalf("AGY catalog leaked Codex/Claude commands")
	}

	// Verify Codex prompt expansion substitutes $ARGUMENTS.
	expanded, ok := ExpandCodexPromptCommand(wt, "/deploy production")
	if !ok || expanded != "Deploy to production now." {
		t.Fatalf("expected expanded deploy prompt, got ok=%v text=%q", ok, expanded)
	}
	if rev, ok := ExpandCodexBuiltinCommand("/review auth middleware"); !ok || !strings.Contains(rev, "Focus: auth middleware") {
		t.Fatalf("expected expanded /review builtin, got ok=%v text=%q", ok, rev)
	}
}

func TestFormatSkillsForStreamPrompt(t *testing.T) {
	skills := []domain.SkillInvocation{
		{Name: "frontend-design", Path: "/home/u/.claude/skills/frontend-design/SKILL.md"},
	}
	if got := FormatSkillsForStreamPrompt("claude", "Build a dashboard", skills); got != "/frontend-design Build a dashboard" {
		t.Fatalf("expected native Claude slash invocation, got %q", got)
	}
	if got := FormatSkillsForStreamPrompt("claude", "", skills); got != "/frontend-design" {
		t.Fatalf("expected bare Claude slash invocation, got %q", got)
	}
	agyGot := FormatSkillsForStreamPrompt("agy", "Build a dashboard", skills)
	if !strings.Contains(agyGot, "`frontend-design`") || !strings.Contains(agyGot, "SKILL.md") || !strings.HasSuffix(agyGot, "Build a dashboard") {
		t.Fatalf("expected AGY skill directive with path and prompt, got %q", agyGot)
	}
}

func TestExtractInlineSkillMentions(t *testing.T) {
	got := ExtractInlineSkillMentions("Use $frontend-design and ($playwright) but not price$100 or $frontend-design again")
	if len(got) != 2 || got[0] != "frontend-design" || got[1] != "playwright" {
		t.Fatalf("unexpected inline mentions: %+v", got)
	}
}
