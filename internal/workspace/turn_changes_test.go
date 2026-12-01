package workspace

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"kephal/internal/domain"
)

func initTurnTestRepo(t *testing.T) (string, string) {
	t.Helper()
	dir := t.TempDir()
	ctx := context.Background()
	mustGit := func(args ...string) string {
		t.Helper()
		out, err := git(ctx, dir, args...)
		if err != nil {
			t.Fatalf("git %v failed: %v", args, err)
		}
		return string(out)
	}
	mustGit("init", "-b", "main")
	mustGit("config", "user.name", "Test")
	mustGit("config", "user.email", "test@example.com")

	writeFile := func(rel, content string) {
		t.Helper()
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	writeFile("README.md", "line1\nline2\nline3\n")
	writeFile("internal/app/app.go", "package app\n\nfunc A() {}\n")
	writeFile("internal/ui/chat.go", "package ui\n\nfunc Chat() {}\n")
	writeFile("obsolete.txt", "bye1\nbye2\n")

	mustGit("add", "-A")
	mustGit("commit", "-m", "initial")
	headOut := mustGit("rev-parse", "HEAD")
	return dir, headOut[:len(headOut)-1]
}

func TestTurnChangesTracksIncrementalMultiTurnAndDirtyRepo(t *testing.T) {
	ctx := context.Background()
	dir, head := initTurnTestRepo(t)
	writeFile := func(rel, content string) {
		t.Helper()
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// Pre-existing dirty edit BEFORE Turn 1 (simulating local workspace mode).
	writeFile("README.md", "line1\npre-existing edit\nline3\n")

	// --- Turn 1: modify 1 tracked file, add 1 new file, delete 1 tracked file ---
	base1 := CaptureTurnBaseline(ctx, dir)
	if !base1.HasGit {
		t.Fatal("expected HasGit=true")
	}
	writeFile("internal/ui/chat.go", "package ui\n\nfunc Chat() {\n\tprintln(\"hi\")\n}\n")
	writeFile("internal/ui/new_card.go", "package ui\n\nfunc Card() {}\n")
	if err := os.Remove(filepath.Join(dir, "obsolete.txt")); err != nil {
		t.Fatal(err)
	}

	tc1, err := DiffTurn(ctx, base1)
	if err != nil {
		t.Fatalf("DiffTurn 1 failed: %v", err)
	}
	// Pre-existing README.md must NOT be reported in Turn 1!
	if len(tc1.Files) != 3 {
		t.Fatalf("expected 3 changed files in turn 1 (excluding pre-existing README.md), got %+v", tc1)
	}
	if tc1.Files[0].Path != "internal/ui/chat.go" || tc1.Files[0].Added != 3 || tc1.Files[0].Removed != 1 {
		t.Fatalf("unexpected chat.go diff: %+v", tc1.Files[0])
	}
	if tc1.Files[1].Path != "internal/ui/new_card.go" || tc1.Files[1].Status != "A" || tc1.Files[1].Added != 3 {
		t.Fatalf("unexpected new_card.go diff: %+v", tc1.Files[1])
	}
	if tc1.Files[2].Path != "obsolete.txt" || tc1.Files[2].Status != "D" || tc1.Files[2].Removed != 2 {
		t.Fatalf("unexpected obsolete.txt diff: %+v", tc1.Files[2])
	}
	if tc1.Added != 6 || tc1.Removed != 3 {
		t.Fatalf("expected totals +6 -3, got +%d -%d", tc1.Added, tc1.Removed)
	}

	// --- Turn 2: edit ONLY already-dirty internal/ui/chat.go + pre-existing README.md ---
	base2 := CaptureTurnBaseline(ctx, dir)
	writeFile("internal/ui/chat.go", "package ui\n\nfunc Chat() {\n\tprintln(\"hi\")\n\tprintln(\"turn2\")\n}\n")
	tc2, err := DiffTurn(ctx, base2)
	if err != nil {
		t.Fatalf("DiffTurn 2 failed: %v", err)
	}
	if len(tc2.Files) != 1 || tc2.Files[0].Path != "internal/ui/chat.go" || tc2.Added != 1 || tc2.Removed != 0 {
		t.Fatalf("expected only incremental +1 -0 on chat.go in turn 2, got %+v", tc2)
	}

	// --- Turn 3: read-only turn on dirty repo reports 0 files ---
	base3 := CaptureTurnBaseline(ctx, dir)
	tc3, err := DiffTurn(ctx, base3)
	if err != nil {
		t.Fatalf("DiffTurn 3 failed: %v", err)
	}
	if len(tc3.Files) != 0 {
		t.Fatalf("expected 0 changed files on read-only turn, got %+v", tc3)
	}

	// --- Turn 4: agent modifies and commits a file during the turn ---
	base4 := CaptureTurnBaseline(ctx, dir)
	writeFile("internal/app/app.go", "package app\n\nfunc A() int { return 1 }\n")
	if _, err := git(ctx, dir, "add", "internal/app/app.go"); err != nil {
		t.Fatal(err)
	}
	if _, err := git(ctx, dir, "commit", "-m", "update app"); err != nil {
		t.Fatal(err)
	}
	tc4, err := DiffTurn(ctx, base4)
	if err != nil {
		t.Fatalf("DiffTurn 4 failed: %v", err)
	}
	if len(tc4.Files) != 1 || tc4.Files[0].Path != "internal/app/app.go" || tc4.Added != 1 || tc4.Removed != 1 {
		t.Fatalf("expected committed turn change +1 -1 on internal/app/app.go, got %+v", tc4)
	}

	// Verify workspace.Changes also populates Added/Removed vs BaseCommit.
	changes, err := Changes(ctx, domain.Thread{Worktree: dir, BaseCommit: head})
	if err != nil {
		t.Fatalf("Changes failed: %v", err)
	}
	foundNew := false
	for _, ch := range changes {
		if ch.Path == "internal/ui/new_card.go" {
			foundNew = true
			if ch.Added != 3 || ch.Removed != 0 {
				t.Fatalf("expected Changes numstat +3 -0 for new_card.go, got %+v", ch)
			}
		}
	}
	if !foundNew {
		t.Fatalf("expected new_card.go in Changes, got %+v", changes)
	}
}

func TestTurnChangesExcludesUpstreamMergeResetAndBranchSync(t *testing.T) {
	ctx := context.Background()
	dir, _ := initTurnTestRepo(t)
	mustGit := func(args ...string) {
		t.Helper()
		if _, err := git(ctx, dir, args...); err != nil {
			t.Fatalf("git %v failed: %v", args, err)
		}
	}
	writeFile := func(rel, content string) {
		t.Helper()
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// Create an upstream branch ahead with multiple unrelated files (simulating origin/main).
	mustGit("checkout", "-b", "upstream-main")
	writeFile("assets/brand/logo.svg", "<svg>v2</svg>\n")
	writeFile("cmd/vortex/main.go", "package main\n\nfunc main() {}\n")
	writeFile("internal/extensions/scanner.go", "package extensions\n\nfunc Scan() {}\n")
	mustGit("add", "-A")
	mustGit("commit", "-m", "upstream rebrand and extensions")

	// Switch back to the older worktree branch.
	mustGit("checkout", "main")
	// Pre-existing dirty file before the turn starts.
	writeFile("README.md", "line1\npre-existing dirty line\nline3\n")

	// --- Scenario 1: fast-forward merge upstream-main, then edit ONLY internal/ui/chat.go ---
	base1 := CaptureTurnBaseline(ctx, dir)
	mustGit("merge", "--ff-only", "upstream-main")
	writeFile("internal/ui/chat.go", "package ui\n\nfunc Chat() {\n\t// trim bottom gap\n}\n")

	tc1, err := DiffTurn(ctx, base1)
	if err != nil {
		t.Fatalf("DiffTurn after ff merge failed: %v", err)
	}
	if len(tc1.Files) != 1 || tc1.Files[0].Path != "internal/ui/chat.go" || tc1.Added != 3 || tc1.Removed != 1 {
		t.Fatalf("expected ONLY internal/ui/chat.go (+3 -1) after upstream ff merge (excluding upstream & pre-dirty README), got %+v", tc1)
	}

	// --- Scenario 2: create another upstream commit, merge it, edit AND commit 1 file in the same turn ---
	mustGit("checkout", "upstream-main")
	writeFile("scripts/package.ps1", "Write-Host build\n")
	mustGit("add", "scripts/package.ps1")
	mustGit("commit", "-m", "upstream script")
	mustGit("checkout", "main")

	base2 := CaptureTurnBaseline(ctx, dir)
	mustGit("merge", "--ff-only", "upstream-main")
	writeFile("internal/app/app.go", "package app\n\nfunc A() int { return 42 }\n")
	mustGit("add", "internal/app/app.go")
	mustGit("commit", "-m", "feat: update A")

	tc2, err := DiffTurn(ctx, base2)
	if err != nil {
		t.Fatalf("DiffTurn after merge + local commit failed: %v", err)
	}
	if len(tc2.Files) != 1 || tc2.Files[0].Path != "internal/app/app.go" || tc2.Added != 1 || tc2.Removed != 1 {
		t.Fatalf("expected ONLY locally committed internal/app/app.go (+1 -1), got %+v", tc2)
	}

	// --- Scenario 3: git reset --hard to upstream-main (discarding dirty README/chat) + edit 1 clean file ---
	base3 := CaptureTurnBaseline(ctx, dir)
	mustGit("reset", "--hard", "upstream-main")
	writeFile("internal/app/app.go", "package app\n\nfunc A() int { return 99 }\n")

	tc3, err := DiffTurn(ctx, base3)
	if err != nil {
		t.Fatalf("DiffTurn after reset --hard failed: %v", err)
	}
	if len(tc3.Files) != 1 || tc3.Files[0].Path != "internal/app/app.go" || tc3.Added != 1 || tc3.Removed != 1 {
		t.Fatalf("expected ONLY internal/app/app.go (+1 -1) after reset --hard (excluding reset-discarded dirty files), got %+v", tc3)
	}

	// --- Scenario 4: pure branch switch / checkout during a turn reports 0 changed files ---
	mustGit("reset", "--hard", "HEAD")
	base4 := CaptureTurnBaseline(ctx, dir)
	mustGit("checkout", "upstream-main")
	tc4, err := DiffTurn(ctx, base4)
	if err != nil {
		t.Fatalf("DiffTurn after checkout failed: %v", err)
	}
	if len(tc4.Files) != 0 {
		t.Fatalf("expected 0 changed files on pure branch switch, got %+v", tc4)
	}
}

func TestTurnChangesExcludesMoreThan2000PreExistingUntrackedFiles(t *testing.T) {
	ctx := context.Background()
	dir, _ := initTurnTestRepo(t)
	writeFile := func(rel, content string) {
		t.Helper()
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// Pre-existing dirty tracked file must be prioritized for full text snapshot
	// even when thousands of untracked files exist.
	writeFile("README.md", "line1\npre-existing dirty\nline3\n")

	// Create 2,100 pre-existing untracked files (exceeds both turnBaselineMaxFullFiles=512
	// and the former 2000-file drop cap).
	const bulkCount = 2100
	bulkDir := filepath.Join(dir, "bulk")
	if err := os.MkdirAll(bulkDir, 0o755); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().Add(-10 * time.Second)
	for i := 0; i < bulkCount; i++ {
		p := filepath.Join(bulkDir, fmt.Sprintf("u_%04d.txt", i))
		if err := os.WriteFile(p, []byte("preexisting line 1\npreexisting line 2\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		_ = os.Chtimes(p, oldTime, oldTime)
	}

	// --- Turn 1: read-only turn must report 0 changed files ---
	base1 := CaptureTurnBaseline(ctx, dir)
	if !base1.HasGit {
		t.Fatal("expected HasGit=true")
	}
	if len(base1.Dirty) != bulkCount+1 {
		t.Fatalf("expected all %d dirty/untracked files recorded in baseline, got %d", bulkCount+1, len(base1.Dirty))
	}
	if readmePrev := base1.Dirty["README.md"]; readmePrev.StatOnly || readmePrev.Text == "" {
		t.Fatalf("expected tracked dirty README.md to retain full text snapshot, got %+v", readmePrev)
	}
	if overflowPrev := base1.Dirty["bulk/u_2050.txt"]; !overflowPrev.StatOnly || !overflowPrev.StatValid {
		t.Fatalf("expected overflow untracked file bulk/u_2050.txt to use StatOnly metadata, got %+v", overflowPrev)
	}

	tc1, err := DiffTurn(ctx, base1)
	if err != nil {
		t.Fatalf("DiffTurn 1 failed: %v", err)
	}
	if len(tc1.Files) != 0 {
		t.Fatalf("expected 0 changed files on read-only turn with %d untracked files, got %d files (first=%+v)", bulkCount, len(tc1.Files), tc1.Files[0])
	}

	// --- Turn 2: edit tracked dirty file, edit clean tracked file, add new untracked file,
	// modify one overflow StatOnly file, delete one overflow StatOnly file ---
	base2 := CaptureTurnBaseline(ctx, dir)
	writeFile("README.md", "line1\npre-existing dirty\nadded in turn 2\nline3\n")
	writeFile("internal/ui/chat.go", "package ui\n\nfunc Chat() { println(1) }\n")
	writeFile("zz_new.txt", "brand new 1\nbrand new 2\n")
	writeFile("bulk/u_2050.txt", "preexisting line 1\npreexisting line 2\nturn 2 edit\n")
	if err := os.Remove(filepath.Join(dir, "bulk", "u_2051.txt")); err != nil {
		t.Fatal(err)
	}

	tc2, err := DiffTurn(ctx, base2)
	if err != nil {
		t.Fatalf("DiffTurn 2 failed: %v", err)
	}
	if len(tc2.Files) != 5 {
		t.Fatalf("expected exactly 5 changed files, got %d: %+v", len(tc2.Files), tc2.Files)
	}
	byPath := make(map[string]domain.ChangedFile, len(tc2.Files))
	for _, f := range tc2.Files {
		byPath[f.Path] = f
	}
	if f := byPath["README.md"]; f.Status != "M" || f.Added != 1 || f.Removed != 0 {
		t.Fatalf("unexpected incremental README.md diff: %+v", f)
	}
	if f := byPath["internal/ui/chat.go"]; f.Status != "M" || f.Added != 1 || f.Removed != 1 {
		t.Fatalf("unexpected internal/ui/chat.go diff: %+v", f)
	}
	if f := byPath["zz_new.txt"]; f.Status != "A" || f.Added != 2 || f.Removed != 0 {
		t.Fatalf("unexpected zz_new.txt diff: %+v", f)
	}
	if f := byPath["bulk/u_2050.txt"]; f.Path == "" || f.Added != 0 || f.Removed != 0 {
		t.Fatalf("expected modified StatOnly overflow file bulk/u_2050.txt without inflated +lines, got %+v", f)
	}
	if f := byPath["bulk/u_2051.txt"]; f.Status != "D" || f.Removed != 0 {
		t.Fatalf("expected deleted StatOnly overflow file bulk/u_2051.txt as Status=D, got %+v", f)
	}
}

func TestTurnChangesDetectsSameSizeRapidEditAndHandlesCancelledContext(t *testing.T) {
	ctx := context.Background()
	dir, _ := initTurnTestRepo(t)
	full := filepath.Join(dir, "README.md")

	// Rapid same-size overwrite on already-dirty file (same mtime tick risk).
	if err := os.WriteFile(full, []byte("aaaa\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	base := CaptureTurnBaseline(ctx, dir)
	if err := os.WriteFile(full, []byte("bbbb\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	tc, err := DiffTurn(ctx, base)
	if err != nil {
		t.Fatalf("DiffTurn failed: %v", err)
	}
	if len(tc.Files) != 1 || tc.Files[0].Path != "README.md" || tc.Files[0].Added != 1 || tc.Files[0].Removed != 1 {
		t.Fatalf("expected same-size rapid edit to report README.md (+1 -1), got %+v", tc)
	}

	// Cancelled context in CaptureTurnBaseline must not return an incomplete HasGit=true baseline.
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if badBase := CaptureTurnBaseline(cancelled, dir); badBase.HasGit {
		t.Fatalf("expected HasGit=false when CaptureTurnBaseline context is cancelled, got %+v", badBase)
	}

	// Cancelled context in DiffTurn must return an error instead of reporting false deletions.
	if _, err := DiffTurn(cancelled, base); err == nil {
		t.Fatal("expected error from DiffTurn with cancelled context")
	}
}

func TestFilterTurnChangesRecomputesTotals(t *testing.T) {
	raw := domain.TurnChanges{
		Added:   2600,
		Removed: 15,
		Files: []domain.ChangedFile{
			{Path: "internal/ui/settings.go", Status: "M", Added: 20, Removed: 15},
			{Path: "sidecar/browser-engine/a.ts", Status: "A", Added: 1500, Removed: 0},
			{Path: "sidecar/browser-engine/b.ts", Status: "A", Added: 1080, Removed: 0},
		},
	}
	filtered := FilterTurnChanges(raw, func(p string) bool {
		return p == "internal/ui/settings.go"
	})
	if len(filtered.Files) != 1 || filtered.Files[0].Path != "internal/ui/settings.go" {
		t.Fatalf("unexpected filtered files: %+v", filtered.Files)
	}
	if filtered.Added != 20 || filtered.Removed != 15 {
		t.Fatalf("expected recomputed totals +20 -15, got +%d -%d", filtered.Added, filtered.Removed)
	}
	empty := FilterTurnChanges(raw, func(string) bool { return false })
	if len(empty.Files) != 0 || empty.Added != 0 || empty.Removed != 0 {
		t.Fatalf("expected empty filtered TurnChanges, got %+v", empty)
	}
}
