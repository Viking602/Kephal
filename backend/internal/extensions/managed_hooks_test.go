package extensions

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

// hookRuntimes are the runtimes whose isolated profiles carry a native hook file.
var hookRuntimes = []string{"claude", "codex", "agy", "pi", "dim"}

// materializedHookFile returns the hook config text Kephal wrote for rt's profile.
func materializedHookFile(t *testing.T, rt string, prof *agent.RuntimeProfile) string {
	t.Helper()
	var path string
	switch rt {
	case "claude":
		path = filepath.Join(prof.WorkDir, "settings.json")
	case "codex", "dim":
		path = filepath.Join(prof.WorkDir, "hooks.json")
	case "agy":
		path = filepath.Join(prof.WorkDir, "config", "hooks.json")
	case "pi":
		if i := slices.Index(prof.ExtraArgs, "-e"); i >= 0 && i+1 < len(prof.ExtraArgs) {
			path = prof.ExtraArgs[i+1]
		}
	}
	if path == "" {
		t.Fatalf("%s: no hook file location in profile %+v", rt, prof)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return ""
		}
		t.Fatalf("%s: read %s: %v", rt, path, err)
	}
	return string(raw)
}

type hookFixture struct {
	tmp, home, dataDir, work string
}

func newHookFixture(t *testing.T) hookFixture {
	t.Helper()
	tmp := t.TempDir()
	f := hookFixture{
		tmp:     tmp,
		home:    filepath.Join(tmp, "home"),
		dataDir: filepath.Join(tmp, "data"),
		work:    filepath.Join(tmp, "work"),
	}
	for _, d := range []string{f.home, f.dataDir, f.work} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return f
}

func (f hookFixture) materialize(t *testing.T, rt string, settings domain.ExtensionSettings) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary) {
	t.Helper()
	prof, sum, err := Materialize(MaterializeOptions{
		DataDir:      f.dataDir,
		HomeDir:      f.home,
		Worktree:     f.work,
		ProjectPath:  f.work,
		Runtime:      rt,
		Settings:     settings,
		KephalExe:    filepath.Join(f.tmp, "kephal"),
		SkipTrustRPC: true,
	})
	if err != nil {
		t.Fatalf("Materialize(%s): %v", rt, err)
	}
	return prof, sum
}

func writeTestFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

// With no hooks at all, Claude's isolated settings.json must NOT set
// disableAllHooks: that flag blocks built-in hook features such as /goal.
func TestClaudeNoHooksDoesNotDisableAllHooks(t *testing.T) {
	f := newHookFixture(t)
	prof, sum := f.materialize(t, "claude", domain.DefaultExtensionSettings())
	body := materializedHookFile(t, "claude", prof)
	var doc map[string]any
	if err := json.Unmarshal([]byte(body), &doc); err != nil {
		t.Fatalf("settings.json is not JSON: %v\n%s", err, body)
	}
	if _, ok := doc["disableAllHooks"]; ok {
		t.Fatalf("settings.json must not contain disableAllHooks:\n%s", body)
	}
	if _, ok := doc["hooks"]; ok {
		t.Fatalf("settings.json must omit hooks when none are enabled:\n%s", body)
	}
	if sum.EnabledHookCount != 0 || len(sum.ActiveHooks) != 0 {
		t.Fatalf("expected no active hooks, got %+v", sum.ActiveHooks)
	}
	if !slices.Contains(prof.ExtraArgs, "--settings") {
		t.Fatalf("expected --settings flag in %v", prof.ExtraArgs)
	}
}

// Without hooks no runtime output may carry a "disable all hooks" switch.
func TestNoHooksNoDisableSwitchAnyRuntime(t *testing.T) {
	f := newHookFixture(t)
	for _, rt := range hookRuntimes {
		prof, _ := f.materialize(t, rt, domain.DefaultExtensionSettings())
		body := materializedHookFile(t, rt, prof)
		if strings.Contains(body, `"disableAllHooks": true`) || strings.Contains(body, `"disableAllHooks":true`) {
			t.Fatalf("%s: hook file disables all hooks:\n%s", rt, body)
		}
	}
}

// The Kephal-managed hook set is materialized into every runtime's isolated
// profile in its native format, honoring project scope and runtime targeting.
func TestManagedHooksMaterializeIntoEveryRuntime(t *testing.T) {
	f := newHookFixture(t)
	other := filepath.Join(f.tmp, "other-repo")
	if err := os.MkdirAll(other, 0o755); err != nil {
		t.Fatal(err)
	}
	settings := domain.DefaultExtensionSettings()
	settings.Hooks = []domain.HookConfig{
		{ID: "global-guard", Name: "Global guard", Event: domain.HookPreToolUse, Matcher: "Bash", Command: "echo kephal-global-guard", TimeoutSec: 7, Mode: domain.HookModeNative, Enabled: true},
		{ID: "this-project", Name: "This project", Event: domain.HookStop, Command: "echo kephal-this-project", Mode: domain.HookModeNative, Enabled: true, ProjectPath: f.work},
		{ID: "other-project", Name: "Other project", Event: domain.HookStop, Command: "echo kephal-other-project", Mode: domain.HookModeNative, Enabled: true, ProjectPath: other},
		{ID: "claude-only", Name: "Claude only", Event: domain.HookSessionStart, Command: "echo kephal-claude-only", Mode: domain.HookModeNative, Enabled: true, Runtimes: []string{"claude"}},
		{ID: "disabled", Name: "Disabled", Event: domain.HookStop, Command: "echo kephal-disabled", Mode: domain.HookModeNative, Enabled: false},
	}
	clean, err := ValidateSettings(settings)
	if err != nil {
		t.Fatal(err)
	}

	for _, rt := range hookRuntimes {
		prof, sum := f.materialize(t, rt, clean)
		body := materializedHookFile(t, rt, prof)
		for _, want := range []string{"kephal-global-guard", "kephal-this-project"} {
			if !strings.Contains(body, want) {
				t.Errorf("%s: expected %q in hook file:\n%s", rt, want, body)
			}
		}
		for _, unwanted := range []string{"kephal-other-project", "kephal-disabled"} {
			if strings.Contains(body, unwanted) {
				t.Errorf("%s: unexpected %q in hook file:\n%s", rt, unwanted, body)
			}
		}
		if got := strings.Contains(body, "kephal-claude-only"); got != (rt == "claude") {
			t.Errorf("%s: claude-only hook present=%v", rt, got)
		}
		if strings.Contains(body, "disableAllHooks\": true") {
			t.Errorf("%s: hooks must not be disabled:\n%s", rt, body)
		}
		for _, ah := range sum.ActiveHooks {
			if ah.Source != domain.HookSourceKephal {
				t.Errorf("%s: active hook %q source=%q, want kephal", rt, ah.Name, ah.Source)
			}
		}
		if len(sum.ActiveHooks) == 0 {
			t.Errorf("%s: summary should list active hooks", rt)
		}
	}

	// Claude: hooks land in the --settings file with matcher and timeout preserved.
	prof, _ := f.materialize(t, "claude", clean)
	var doc struct {
		Hooks map[string][]struct {
			Matcher string `json:"matcher"`
			Hooks   []struct {
				Command string `json:"command"`
				Timeout int    `json:"timeout"`
			} `json:"hooks"`
		} `json:"hooks"`
	}
	if err := json.Unmarshal([]byte(materializedHookFile(t, "claude", prof)), &doc); err != nil {
		t.Fatal(err)
	}
	pre := doc.Hooks["PreToolUse"]
	if len(pre) != 1 || pre[0].Matcher != "Bash" || pre[0].Hooks[0].Timeout != 7 || pre[0].Hooks[0].Command != "echo kephal-global-guard" {
		t.Fatalf("unexpected Claude PreToolUse hooks: %+v", pre)
	}
}

// A project's own hook files are imported into the isolated profile of the
// runtime that declared them (default ON), can be disabled per hook, and the
// whole import can be switched off.
func TestProjectNativeHooksImported(t *testing.T) {
	f := newHookFixture(t)
	writeTestFile(t, filepath.Join(f.work, ".claude", "settings.json"), `{
  "permissions": {"allow": ["Bash(ls)"]},
  "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo project-claude-guard", "timeout": 5}]}]}
}`)
	writeTestFile(t, filepath.Join(f.work, ".claude", "settings.local.json"), `{
  "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo project-claude-local-stop"}]}]}
}`)
	writeTestFile(t, filepath.Join(f.work, ".codex", "hooks.json"), `{
  "hooks": {"PreToolUse": [{"matcher": "shell", "hooks": [{"type": "command", "command": "echo project-codex-guard"}]}]}
}`)
	writeTestFile(t, filepath.Join(f.work, ".dimcode", "hooks.json"), `{
  "disableAllHooks": true,
  "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo project-dim-stop"}]}]}
}`)

	settings := domain.DefaultExtensionSettings()

	// Claude gets both of its project files, nothing from Codex.
	prof, sum := f.materialize(t, "claude", settings)
	body := materializedHookFile(t, "claude", prof)
	for _, want := range []string{"echo project-claude-guard", "echo project-claude-local-stop"} {
		if !strings.Contains(body, want) {
			t.Fatalf("claude: expected %q imported:\n%s", want, body)
		}
	}
	if strings.Contains(body, "project-codex-guard") || strings.Contains(body, "Bash(ls)") {
		t.Fatalf("claude: only hooks may be imported from project files:\n%s", body)
	}
	if len(sum.ActiveHooks) != 2 {
		t.Fatalf("claude: expected 2 active hooks, got %+v", sum.ActiveHooks)
	}
	for _, ah := range sum.ActiveHooks {
		if ah.Source != domain.HookSourceProject || ah.Origin != domain.OriginProjectClaude || ah.SourcePath == "" {
			t.Fatalf("claude: active hook should be attributed to the project file: %+v", ah)
		}
	}

	// Codex gets its own project file only.
	prof, _ = f.materialize(t, "codex", settings)
	body = materializedHookFile(t, "codex", prof)
	if !strings.Contains(body, "echo project-codex-guard") || strings.Contains(body, "project-claude") {
		t.Fatalf("codex: unexpected project hook import:\n%s", body)
	}

	// Dim's project file disables its own hooks, so nothing is imported from it.
	prof, _ = f.materialize(t, "dim", settings)
	if body := materializedHookFile(t, "dim", prof); strings.Contains(body, "project-dim-stop") {
		t.Fatalf("dim: project file with disableAllHooks must not be imported:\n%s", body)
	}

	// AGY and Pi have no project hook file Kephal reads.
	for _, rt := range []string{"agy", "pi"} {
		prof, _ = f.materialize(t, rt, settings)
		if body := materializedHookFile(t, rt, prof); strings.Contains(body, "project-claude") || strings.Contains(body, "project-codex") {
			t.Fatalf("%s: must not receive another runtime's project hooks:\n%s", rt, body)
		}
	}

	// Disabling one imported hook through the override map drops only that hook.
	visible := DiscoverVisibleHooks(settings, f.home, f.work)
	var guardKey string
	for _, it := range visible {
		if strings.Contains(it.Config.Command, "project-claude-guard") {
			guardKey = it.Key
		}
	}
	if guardKey == "" {
		t.Fatalf("project-native hook not listed in visible hooks: %+v", visible)
	}
	off := settings.Clone()
	off.SharedHookOverrides[guardKey] = domain.ExtensionOverride{Disabled: true}
	prof, _ = f.materialize(t, "claude", off)
	body = materializedHookFile(t, "claude", prof)
	if strings.Contains(body, "project-claude-guard") || !strings.Contains(body, "project-claude-local-stop") {
		t.Fatalf("claude: per-hook override not honored:\n%s", body)
	}

	// Turning the import off removes every project-native hook.
	no := false
	off = settings.Clone()
	off.ProjectNativeHooks = &no
	prof, _ = f.materialize(t, "claude", off)
	body = materializedHookFile(t, "claude", prof)
	if strings.Contains(body, "project-claude") {
		t.Fatalf("claude: project hooks imported although disabled:\n%s", body)
	}
	if strings.Contains(body, "disableAllHooks") {
		t.Fatalf("claude: no hooks must not mean disableAllHooks:\n%s", body)
	}
}

// Managed and project hooks coexist in the same Claude settings file.
func TestManagedAndProjectHooksAreAdditive(t *testing.T) {
	f := newHookFixture(t)
	writeTestFile(t, filepath.Join(f.work, ".claude", "settings.local.json"), `{
  "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo project-guard"}]}]}
}`)
	settings := domain.DefaultExtensionSettings()
	settings.Hooks = []domain.HookConfig{
		{ID: "managed", Name: "Managed", Event: domain.HookPreToolUse, Matcher: "Bash", Command: "echo managed-guard", Mode: domain.HookModeNative, Enabled: true},
	}
	prof, sum := f.materialize(t, "claude", settings)
	body := materializedHookFile(t, "claude", prof)
	if !strings.Contains(body, "managed-guard") || !strings.Contains(body, "project-guard") {
		t.Fatalf("expected managed and project hooks together:\n%s", body)
	}
	sources := map[domain.HookSource]int{}
	for _, ah := range sum.ActiveHooks {
		sources[ah.Source]++
	}
	if sources[domain.HookSourceKephal] != 1 || sources[domain.HookSourceProject] != 1 {
		t.Fatalf("unexpected sources %+v", sources)
	}
}

func TestValidateSettingsKeepsHookProjectScope(t *testing.T) {
	settings := domain.DefaultExtensionSettings()
	settings.Hooks = []domain.HookConfig{{ID: "a", Event: domain.HookStop, Command: "true", ProjectPath: "  /tmp/repo/  ", Enabled: true}}
	no := false
	settings.ProjectNativeHooks = &no
	clean, err := ValidateSettings(settings)
	if err != nil {
		t.Fatal(err)
	}
	if got := clean.Hooks[0].ProjectPath; got != filepath.Clean("/tmp/repo") {
		t.Fatalf("ProjectPath=%q", got)
	}
	if clean.IsProjectNativeHooksEnabled() {
		t.Fatal("ProjectNativeHooks=false lost in Clone/Validate")
	}
}
