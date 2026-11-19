package workspace

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"akivli/internal/domain"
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
