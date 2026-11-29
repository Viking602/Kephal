package extensions

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
)

func TestDimMaterializerIsolationAndRegularFileSkills(t *testing.T) {
	tmp := t.TempDir()
	dataDir := filepath.Join(tmp, "vortex-data")
	homeDir := filepath.Join(tmp, "user-home")
	hostDimDir := filepath.Join(homeDir, ".dimcode")
	if err := os.MkdirAll(hostDimDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hostDimDir, "auth.json"), []byte(`{"token":"host-secret"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hostDimDir, "device-id"), []byte("dev-123"), 0o600); err != nil {
		t.Fatal(err)
	}

	// Build two skills: one desired regular skill, and one pre-existing stale managed skill.
	skillSrc := filepath.Join(tmp, "src-skills", "my-skill")
	if err := os.MkdirAll(filepath.Join(skillSrc, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(skillSrc, "SKILL.md"), []byte("# My Skill\nhello\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(skillSrc, "sub", "helper.txt"), []byte("data\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	dimHome := dimHomePath(dataDir)
	staleManaged := filepath.Join(dimHome, ".agents", "skills", "old-managed-skill")
	if err := os.MkdirAll(staleManaged, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(staleManaged, dimManagedMarker), []byte("managed"), 0o600); err != nil {
		t.Fatal(err)
	}
	// Preserve a user-created skill directory without the marker.
	userSkillDir := filepath.Join(dimHome, ".agents", "skills", "user-custom")
	if err := os.MkdirAll(userSkillDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(userSkillDir, "SKILL.md"), []byte("# User Custom\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	mat := dimMaterializer{}
	plan := resolvedPlan{
		ProfileHash: "hash-dim-1",
		EnabledSkills: []domain.SkillItem{
			{Key: "my-skill", Name: "my-skill", Path: skillSrc},
		},
		EnabledMCPs: []domain.MCPItem{
			{Config: domain.MCPServerConfig{ID: "fs-mcp", Transport: domain.MCPTransportStdio, Command: "npx", Args: []string{"-y", "fs"}}},
		},
		EnabledHooks: []domain.HookItem{
			{Config: domain.HookConfig{
				ID:      "desktop-guard",
				Event:   domain.HookPreToolUse,
				Matcher: "exec|execute",
				Command: "echo check",
				Enabled: true,
			}},
			{Config: domain.HookConfig{
				ID:      "unsupported-precompact",
				Event:   domain.HookPreCompact,
				Command: "echo skipped",
				Enabled: true,
			}},
		},
	}

	prof, summary, err := mat.Materialize(MaterializeOptions{
		Runtime:            "dim",
		DataDir:            dataDir,
		HomeDir:            homeDir,
		VortexExe:          "/usr/local/bin/vortex",
		EnableDesktopGuard: true,
	}, plan)
	if err != nil {
		t.Fatalf("Materialize failed: %v", err)
	}
	if summary.Runtime != "dim" || !prof.CleanStartup {
		t.Fatalf("unexpected summary/profile: %+v %+v", summary, prof)
	}
	if len(prof.Env) != 1 || prof.Env[0].Key != "DIMCODE_HOME" || prof.Env[0].Value != dimHome {
		t.Fatalf("expected single stable DIMCODE_HOME=%s, got %+v", dimHome, prof.Env)
	}

	// Verify read-only credential bootstrap copied files without touching host ~/.dimcode.
	gotAuth, err := os.ReadFile(filepath.Join(dimHome, "auth.json"))
	if err != nil || string(gotAuth) != `{"token":"host-secret"}` {
		t.Fatalf("auth.json bootstrap mismatch: %v %q", err, string(gotAuth))
	}
	if gotDev, err := os.ReadFile(filepath.Join(dimHome, "device-id")); err != nil || string(gotDev) != "dev-123" {
		t.Fatalf("device-id bootstrap mismatch: %v %q", err, string(gotDev))
	}

	// Verify NO mcp.json was written; MCP servers flow via prof.MCPServers -> TemporaryMcp.
	if _, err := os.Stat(filepath.Join(dimHome, "mcp.json")); !os.IsNotExist(err) {
		t.Fatalf("expected no mcp.json written on disk, stat err=%v", err)
	}
	if len(prof.MCPServers) != 1 || prof.MCPServers[0].ID != "fs-mcp" {
		t.Fatalf("expected MCPServers populated for TemporaryMcp, got %+v", prof.MCPServers)
	}

	// Verify stale managed skill removed, user custom preserved, new skill copied as regular files with zero symlinks.
	if _, err := os.Stat(staleManaged); !os.IsNotExist(err) {
		t.Fatalf("expected stale managed skill dir deleted")
	}
	if _, err := os.Stat(filepath.Join(userSkillDir, "SKILL.md")); err != nil {
		t.Fatalf("expected user custom skill preserved: %v", err)
	}
	copiedSkill := filepath.Join(dimHome, ".agents", "skills", "my-skill", "sub", "helper.txt")
	if data, err := os.ReadFile(copiedSkill); err != nil || string(data) != "data\n" {
		t.Fatalf("expected copied regular skill file, got err=%v data=%q", err, string(data))
	}
	_ = filepath.WalkDir(filepath.Join(dimHome, ".agents", "skills"), func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.Type()&os.ModeSymlink != 0 {
			t.Fatalf("found forbidden symlink inside Dim skills dir: %s", path)
		}
		return nil
	})

	// Verify hooks.json valid HooksDocument schema and includes supported hooks only.
	hooksBytes, err := os.ReadFile(filepath.Join(dimHome, "hooks.json"))
	if err != nil {
		t.Fatalf("read hooks.json: %v", err)
	}
	var doc dimHooksDocument
	if err := json.Unmarshal(hooksBytes, &doc); err != nil {
		t.Fatalf("decode hooks.json: %v", err)
	}
	if doc.DisableAllHooks {
		t.Fatalf("expected disableAllHooks=false")
	}
	if _, hasPreCompact := doc.Hooks[string(domain.HookPreCompact)]; hasPreCompact {
		t.Fatalf("did not expect unsupported PreCompact hook in Dim hooks.json")
	}
	preTools := doc.Hooks[string(domain.HookPreToolUse)]
	if len(preTools) != 1 || preTools[0].Matcher != "exec|execute" || len(preTools[0].Hooks) != 1 || !strings.Contains(preTools[0].Hooks[0].Command, "hook-shim") {
		t.Fatalf("unexpected PreToolUse hook entry: %+v", preTools)
	}

	// Verify ephemeral materialization & buildResolvedPlan Desktop Guard matcher for dim.
	eph, err := MaterializeEphemeralWithProviders(dataDir, homeDir, "dim", nil, false, nil, nil, nil, "", "")
	if err != nil || eph == nil || !eph.CleanStartup || eph.WorkDir != dimHome {
		t.Fatalf("unexpected ephemeral dim profile: %+v err=%v", eph, err)
	}

	guardPlan := buildResolvedPlan(MaterializeOptions{
		Runtime:            "dim",
		VortexExe:          "/usr/local/bin/vortex",
		EnableDesktopGuard: true,
	})
	if len(guardPlan.EnabledHooks) == 0 || guardPlan.EnabledHooks[0].Config.Matcher != "exec|execute" {
		t.Fatalf("expected Desktop Input Guard matcher exec|execute for dim, got %+v", guardPlan.EnabledHooks)
	}
}
