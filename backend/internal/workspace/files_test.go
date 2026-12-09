package workspace

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"kephal/internal/domain"
)

func TestSaveRefusesStaleHash(t *testing.T) {
	tree := t.TempDir()
	path := "工作 文件.go"
	filename := filepath.Join(tree, path)
	if err := os.WriteFile(filename, []byte("first\n"), 0600); err != nil {
		t.Fatal(err)
	}
	initial, err := ReadFile(tree, path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filename, []byte("external\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := SaveFile(tree, path, initial.Digest, "editor\n"); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("stale save should return conflict: %v", err)
	}
	external, err := ReadFile(tree, path)
	if err != nil || external.Text != "external\n" {
		t.Fatalf("external change was lost: %+v %v", external, err)
	}
	saved, err := SaveFile(tree, path, external.Digest, "editor\n")
	if err != nil {
		t.Fatal(err)
	}
	reloaded, err := ReadFile(tree, path)
	if err != nil || reloaded != saved {
		t.Fatalf("saved file mismatch: %+v %+v %v", saved, reloaded, err)
	}
	if _, err := ReadFile(tree, "../outside"); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("workspace path traversal should be rejected: %v", err)
	}
}

func TestDiffReadsSelectedFileAtGitBaseline(t *testing.T) {
	dir := t.TempDir()
	ctx := t.Context()
	run := func(args ...string) string {
		t.Helper()
		out, err := git(ctx, dir, args...)
		if err != nil {
			t.Fatal(err)
		}
		return strings.TrimSpace(string(out))
	}
	write := func(name, text string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
	}
	run("init", "--quiet")
	run("config", "core.autocrlf", "false")
	write("草稿 [1].go", "before\n")
	write("deleted.go", "deleted\n")
	write("unchanged.go", "unchanged\n")
	write(".gitignore", "ignored.go\n")
	run("add", "--", ".")
	run("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
		"-c", "core.hooksPath="+t.TempDir(), "commit", "--quiet", "-m", "baseline")
	thread := domain.Thread{Worktree: dir, BaseCommit: run("rev-parse", "HEAD")}

	write("草稿 [1].go", "after\n")
	if err := os.Remove(filepath.Join(dir, "deleted.go")); err != nil {
		t.Fatal(err)
	}
	write("staged.go", "staged\n")
	run("add", "--", "staged.go")
	write("new [file].go", "new\n")
	write("binary.bin", "\x00binary")
	write("ignored.go", "ignored\n")

	for _, want := range []FileDiff{
		{Path: "草稿 [1].go", Status: "M", Before: "before\n", After: "after\n"},
		{Path: "deleted.go", Status: "D", Before: "deleted\n"},
		{Path: "staged.go", Status: "A", After: "staged\n"},
		{Path: "new [file].go", Status: "?", After: "new\n"},
		{Path: "binary.bin", Status: "?", Binary: true},
	} {
		got, err := Diff(ctx, thread, want.Path)
		if err != nil || got != want {
			t.Errorf("Diff(%q) = %+v, %v; want %+v", want.Path, got, err, want)
		}
	}
	for _, path := range []string{"unchanged.go", "ignored.go", "missing.go"} {
		if _, err := Diff(ctx, thread, path); !errors.Is(err, domain.ErrNotFound) {
			t.Errorf("Diff(%q) should report no change, got %v", path, err)
		}
	}
	if _, err := Diff(ctx, thread, "../outside.go"); !errors.Is(err, domain.ErrInvalid) {
		t.Errorf("workspace path traversal should be rejected: %v", err)
	}
}
