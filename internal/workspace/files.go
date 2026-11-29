package workspace

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"unicode/utf8"

	"vortex/internal/domain"
)

const MaxFile = 512 << 10

type File struct {
	Path, Text, Digest string
	Binary             bool
}

type FileDiff struct {
	Path, Before, After, Status string
	Binary                      bool
}

type FileNode struct {
	Name, Path string
	Directory  bool
}

func visible(name string) bool {
	if name == "" {
		return false
	}
	parts := strings.Split(filepath.ToSlash(name), "/")
	for _, part := range parts {
		p := strings.ToLower(part)
		switch p {
		case ".git", ".ssh", ".aws", ".gnupg", "node_modules", ".next", "dist", "coverage", "__pycache__":
			return false
		}
		if p == ".env" || (strings.HasPrefix(p, ".env.") && p != ".env.example" && p != ".env.sample") ||
			p == ".npmrc" || p == "credentials.json" || p == "id_rsa" || p == "id_ed25519" ||
			strings.HasSuffix(p, ".pem") || strings.HasSuffix(p, ".key") || strings.HasSuffix(p, ".pfx") {
			return false
		}
	}
	return true
}

func fileName(name string) (string, error) {
	name = filepath.FromSlash(name)
	if !filepath.IsLocal(name) || !visible(name) {
		return "", fmt.Errorf("%w: path is outside the workspace or excluded", domain.ErrInvalid)
	}
	clean := filepath.Clean(name)
	if !visible(clean) {
		return "", domain.ErrInvalid
	}
	return clean, nil
}

func ListFiles(dir, rel string) ([]FileNode, error) {
	name, err := fileName(rel)
	if err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	directory, err := root.Open(name)
	if err != nil {
		return nil, err
	}
	defer directory.Close()
	batch, err := directory.ReadDir(5001)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	if len(batch) > 5000 {
		return nil, errors.New("directory contains more than 5000 entries")
	}
	out := make([]FileNode, 0, len(batch))
	for _, e := range batch {
		child := filepath.ToSlash(filepath.Join(name, e.Name()))
		if visible(child) && e.Type()&os.ModeSymlink == 0 && (e.IsDir() || e.Type().IsRegular()) {
			out = append(out, FileNode{Name: e.Name(), Path: child, Directory: e.IsDir()})
		}
	}
	slices.SortFunc(out, func(a, b FileNode) int {
		if a.Directory != b.Directory {
			if a.Directory {
				return -1
			}
			return 1
		}
		return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})
	return out, nil
}

func ReadFile(dir, rel string) (File, error) {
	name, err := fileName(rel)
	if err != nil {
		return File{}, err
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return File{}, err
	}
	defer root.Close()
	info, err := root.Lstat(name)
	if err != nil {
		return File{}, err
	}
	if !info.Mode().IsRegular() {
		return File{}, fmt.Errorf("%w: only regular files can be opened", domain.ErrInvalid)
	}
	raw, err := read(root, name)
	if err != nil {
		return File{}, err
	}
	result := File{Path: filepath.ToSlash(name), Digest: domain.Digest(raw), Binary: isBinary(raw)}
	if !result.Binary {
		result.Text = string(raw)
	}
	return result, nil
}

func read(root *os.Root, name string) ([]byte, error) {
	file, err := root.Open(name)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() > MaxFile {
		return nil, fmt.Errorf("%w: file must be regular and at most %d KiB", domain.ErrInvalid, MaxFile>>10)
	}
	raw, err := io.ReadAll(io.LimitReader(file, MaxFile+1))
	if err == nil && len(raw) > MaxFile {
		err = fmt.Errorf("%w: file grew beyond the editor limit", domain.ErrInvalid)
	}
	return raw, err
}

func isBinary(b []byte) bool {
	return bytes.IndexByte(b, 0) != -1 || !utf8.Valid(b)
}

func SaveFile(dir, rel, expected, text string) (File, error) {
	name, err := fileName(rel)
	if err != nil {
		return File{}, err
	}
	if len(text) > MaxFile || isBinary([]byte(text)) || len(expected) != 64 {
		return File{}, fmt.Errorf("%w: text or digest is invalid", domain.ErrInvalid)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return File{}, err
	}
	defer root.Close()
	info, err := root.Lstat(name)
	if err != nil {
		return File{}, err
	}
	if !info.Mode().IsRegular() {
		return File{}, domain.ErrInvalid
	}
	current, err := read(root, name)
	if err != nil {
		return File{}, err
	}
	result := File{Path: filepath.ToSlash(name), Text: text, Digest: domain.Digest([]byte(text))}
	if bytes.Equal(current, []byte(text)) {
		return result, nil
	}
	if domain.Digest(current) != expected || isBinary(current) {
		return File{}, fmt.Errorf("%w: file changed on disk; reload or compare before saving", domain.ErrConflict)
	}
	temp := filepath.Join(filepath.Dir(name), ".vortex-"+domain.ID()+".tmp")
	w, err := root.OpenFile(temp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, info.Mode().Perm())
	if err != nil {
		return File{}, err
	}
	defer root.Remove(temp)
	_, writeErr := io.WriteString(w, text)
	if writeErr == nil {
		writeErr = w.Sync()
	}
	if err := errors.Join(writeErr, w.Close()); err != nil {
		return File{}, err
	}
	latest, err := read(root, name)
	if err != nil {
		return File{}, err
	}
	after, err := root.Lstat(name)
	if err != nil {
		return File{}, err
	}
	if !os.SameFile(info, after) || domain.Digest(latest) != expected {
		return File{}, fmt.Errorf("%w: file changed while saving", domain.ErrConflict)
	}
	return result, root.Rename(temp, name)
}

func Diff(ctx context.Context, t domain.Thread, rel string) (FileDiff, error) {
	if !t.HasGitBaseline() {
		return FileDiff{}, domain.ErrNotFound
	}
	name, err := fileName(rel)
	if err != nil {
		return FileDiff{}, err
	}
	if name == "." {
		return FileDiff{}, domain.ErrNotFound
	}
	file := FileDiff{Path: filepath.ToSlash(name)}
	file.Status, err = fileChangeStatus(ctx, t, file.Path)
	if err != nil {
		return file, err
	}
	if file.Status != "?" && file.Status != "A" {
		base, err := git(ctx, t.Worktree, "cat-file", "blob", t.BaseCommit+":"+file.Path)
		if err != nil {
			return file, err
		}
		file.Binary = isBinary(base)
		if len(base) > MaxFile {
			return file, fmt.Errorf("baseline file exceeds the diff limit")
		}
		if !file.Binary {
			file.Before = string(base)
		}
	}
	if file.Status != "D" {
		after, err := ReadFile(t.Worktree, file.Path)
		if err != nil {
			return file, err
		}
		file.After = after.Text
		file.Binary = file.Binary || after.Binary
	}
	return file, nil
}
