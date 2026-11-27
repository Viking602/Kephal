package workspace

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
)

const (
	maxSnapshotUntrackedText = 4 << 20
	binarySniffBytes         = 8 << 10
)

type SnapshotFile struct {
	Change
	Digest    string
	Size      int64  `json:",omitempty"`
	AddedText string `json:",omitempty"`
}

type Snapshot struct {
	BaseCommit, Branch, Head, Patch string
	Files                           []SnapshotFile
}

func Capture(ctx context.Context, t domain.Thread) (Snapshot, error) {
	if !t.HasGitBaseline() {
		return Snapshot{Files: []SnapshotFile{}}, nil
	}
	changes, err := Changes(ctx, t)
	if err != nil {
		return Snapshot{}, err
	}
	head, err := git(ctx, t.Worktree, "rev-parse", "--verify", "HEAD")
	if err != nil {
		return Snapshot{}, err
	}
	root, err := os.OpenRoot(t.Worktree)
	if err != nil {
		return Snapshot{}, err
	}
	defer root.Close()

	out := Snapshot{BaseCommit: t.BaseCommit, Branch: t.Branch, Head: string(head), Files: []SnapshotFile{}}
	var trackedPaths []string
	remainingText := maxSnapshotUntrackedText
	for _, change := range changes {
		file := SnapshotFile{Change: change}
		if change.Status != "D" {
			wantText := change.Status == "?" && remainingText > 0
			meta, err := captureSnapshotFile(root, t.Worktree, change.Path, wantText, remainingText)
			if err != nil {
				return out, fmt.Errorf("capture %s: %w", change.Path, err)
			}
			file.Digest = meta.digest
			file.Size = meta.size
			file.Binary = file.Binary || meta.binary
			if meta.text != "" {
				file.AddedText = meta.text
				remainingText -= len(meta.text)
			}
		}
		if change.Status != "?" {
			trackedPaths = append(trackedPaths, ":(literal)"+change.Path)
		}
		out.Files = append(out.Files, file)
	}
	if len(trackedPaths) > 0 {
		patch, err := captureGitPatch(ctx, t.Worktree, t.BaseCommit, trackedPaths)
		if err != nil {
			return out, err
		}
		out.Patch = patch
	}
	return out, nil
}

type snapshotFileMeta struct {
	digest string
	size   int64
	binary bool
	text   string
}

// captureSnapshotFile streams a workspace entry within root to compute its
// cryptographic SHA-256 digest and size without imposing the editor's 512 KiB
// limit or failing on untracked binary files, symlinks, or gitlink directories.
// When wantText is true and the file is small valid UTF-8 text within budget,
// its inline text is also returned for snapshot/review inspection.
func captureSnapshotFile(root *os.Root, dir, rel string, wantText bool, textBudget int) (snapshotFileMeta, error) {
	name, err := fileName(rel)
	if err != nil {
		return snapshotFileMeta{}, err
	}
	info, err := root.Lstat(name)
	if err != nil {
		return snapshotFileMeta{}, err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		target, err := os.Readlink(filepath.Join(dir, name))
		if err != nil {
			return snapshotFileMeta{}, err
		}
		return snapshotFileMeta{digest: domain.Digest([]byte("symlink:" + target))}, nil
	}
	if info.IsDir() {
		return snapshotFileMeta{digest: domain.Digest([]byte("dir:" + filepath.ToSlash(name)))}, nil
	}
	if !info.Mode().IsRegular() {
		return snapshotFileMeta{}, fmt.Errorf("%w: unsupported file type", domain.ErrInvalid)
	}

	f, err := root.Open(name)
	if err != nil {
		return snapshotFileMeta{}, err
	}
	defer f.Close()

	inlineLimit := min(MaxFile, textBudget)
	captureInline := wantText && inlineLimit > 0 && info.Size() <= int64(inlineLimit)

	hasher := sha256.New()
	var (
		total  int64
		inline bytes.Buffer
		sniff  []byte
		buf    = make([]byte, 32<<10)
	)
	if captureInline && info.Size() > 0 {
		inline.Grow(int(info.Size()))
	}
	for {
		n, rerr := f.Read(buf)
		if n > 0 {
			chunk := buf[:n]
			_, _ = hasher.Write(chunk)
			total += int64(n)
			if len(sniff) < binarySniffBytes {
				take := min(n, binarySniffBytes-len(sniff))
				sniff = append(sniff, chunk[:take]...)
			}
			if captureInline {
				if inline.Len()+n <= inlineLimit {
					inline.Write(chunk)
				} else {
					// File grew past inline text limit mid-read; keep hashing only.
					captureInline = false
					inline.Reset()
				}
			}
		}
		if rerr != nil {
			if errors.Is(rerr, io.EOF) {
				break
			}
			return snapshotFileMeta{}, rerr
		}
	}

	meta := snapshotFileMeta{
		digest: hex.EncodeToString(hasher.Sum(nil)),
		size:   total,
	}
	if captureInline {
		raw := inline.Bytes()
		meta.binary = isBinary(raw)
		if !meta.binary {
			meta.text = string(raw)
		}
	} else {
		meta.binary = isBinaryPrefix(sniff, total > int64(len(sniff)))
	}
	return meta, nil
}

// isBinaryPrefix checks a leading byte sample for NUL bytes or invalid UTF-8,
// tolerating an incomplete trailing multi-byte rune when truncated is true.
func isBinaryPrefix(sample []byte, truncated bool) bool {
	if bytes.IndexByte(sample, 0) != -1 {
		return true
	}
	if truncated {
		for cut := 0; cut < 3 && len(sample) > 0; cut++ {
			if utf8.Valid(sample) {
				return false
			}
			if utf8.RuneStart(sample[len(sample)-1]) {
				sample = sample[:len(sample)-1]
				break
			}
			sample = sample[:len(sample)-1]
		}
	}
	return !utf8.Valid(sample)
}

func captureGitPatch(ctx context.Context, dir, baseCommit string, trackedPaths []string) (string, error) {
	baseArgs := []string{"diff", "--no-ext-diff", "--no-textconv", "--no-renames"}
	attempts := [][]string{
		append(append(append([]string(nil), baseArgs...), "--binary", baseCommit, "--"), trackedPaths...),
		append(append(append([]string(nil), baseArgs...), baseCommit, "--"), trackedPaths...),
		append(append(append([]string(nil), baseArgs...), "--stat", baseCommit, "--"), trackedPaths...),
	}
	var lastErr error
	for _, args := range attempts {
		patch, err := git(ctx, dir, args...)
		if err == nil {
			return string(patch), nil
		}
		lastErr = err
		if !errors.Is(err, errGitOutputLimit) {
			return "", err
		}
	}
	if errors.Is(lastErr, errGitOutputLimit) {
		return fmt.Sprintf("[diff omitted: output exceeded %d MiB snapshot limit across %d tracked files]", gitOutputLimit>>20, len(trackedPaths)), nil
	}
	return "", lastErr
}

func SaveArtifact(dir, runID, kind string, value any) (domain.Artifact, error) {
	raw, err := json.Marshal(value)
	if err != nil {
		return domain.Artifact{}, err
	}
	hash := domain.Digest(raw)
	parent := filepath.Join(dir, "artifacts")
	if err := os.MkdirAll(parent, 0700); err != nil {
		return domain.Artifact{}, err
	}
	name := filepath.Join(parent, hash+".json")
	if old, err := os.ReadFile(name); err == nil {
		if domain.Digest(old) != hash {
			return domain.Artifact{}, errors.New("artifact digest mismatch")
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return domain.Artifact{}, err
	} else {
		temp, err := os.CreateTemp(parent, ".artifact-")
		if err != nil {
			return domain.Artifact{}, err
		}
		defer os.Remove(temp.Name())
		_, writeErr := temp.Write(raw)
		if writeErr == nil {
			writeErr = temp.Sync()
		}
		if err = errors.Join(writeErr, temp.Close()); err != nil {
			return domain.Artifact{}, err
		}
		if err := os.Rename(temp.Name(), name); err != nil {
			return domain.Artifact{}, err
		}
	}
	return domain.Artifact{ID: domain.ID(), RunID: runID, Kind: kind, Digest: hash, Size: int64(len(raw))}, nil
}

func LoadArtifact(dir string, a domain.Artifact) ([]byte, error) {
	if decoded, err := hex.DecodeString(a.Digest); err != nil || len(decoded) != 32 || a.Size > 16<<20 {
		return nil, fmt.Errorf("invalid artifact metadata or size")
	}
	path := filepath.Join(dir, "artifacts", a.Digest+".json")
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() != a.Size {
		return nil, fmt.Errorf("artifact size mismatch")
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if int64(len(b)) != a.Size || domain.Digest(b) != a.Digest {
		return nil, fmt.Errorf("artifact digest mismatch")
	}
	return b, nil
}
