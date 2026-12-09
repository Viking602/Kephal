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
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"
	"github.com/klauspost/compress/zstd"

	"kephal/internal/domain"
)

const (
	maxSnapshotUntrackedText = 4 << 20
	binarySniffBytes         = 8 << 10
)

var artifactWriteMu sync.RWMutex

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

var (
	artifactEncOnce sync.Once
	artifactEnc     *zstd.Encoder
	artifactDecOnce sync.Once
	artifactDec     *zstd.Decoder
)

const maxArtifactSize = 16 << 20

func artifactEncoder() *zstd.Encoder {
	artifactEncOnce.Do(func() {
		enc, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedDefault))
		if err == nil {
			artifactEnc = enc
		}
	})
	return artifactEnc
}

func artifactDecoder() *zstd.Decoder {
	artifactDecOnce.Do(func() {
		dec, err := zstd.NewReader(nil, zstd.WithDecoderMaxMemory(maxArtifactSize*2))
		if err == nil {
			artifactDec = dec
		}
	})
	return artifactDec
}

func decodeArtifactZstd(compressed []byte) ([]byte, error) {
	dec := artifactDecoder()
	if dec == nil {
		return nil, errors.New("zstd decoder unavailable")
	}
	raw, err := dec.DecodeAll(compressed, nil)
	if err != nil {
		return nil, err
	}
	if len(raw) > maxArtifactSize {
		return nil, errors.New("artifact exceeds maximum allowed size")
	}
	return raw, nil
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
	zstPath := filepath.Join(parent, hash+".json.zst")
	legacyPath := filepath.Join(parent, hash+".json")

	if oldZst, err := os.ReadFile(zstPath); err == nil {
		decoded, derr := decodeArtifactZstd(oldZst)
		if derr != nil || domain.Digest(decoded) != hash {
			return domain.Artifact{}, errors.New("artifact digest mismatch")
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return domain.Artifact{}, err
	} else {
		enc := artifactEncoder()
		if enc == nil {
			return domain.Artifact{}, errors.New("zstd encoder unavailable")
		}
		compressed := enc.EncodeAll(raw, make([]byte, 0, len(raw)/4+64))
		artifactWriteMu.RLock()
		temp, err := os.CreateTemp(parent, ".artifact-")
		if err != nil {
			artifactWriteMu.RUnlock()
			return domain.Artifact{}, err
		}
		_, writeErr := temp.Write(compressed)
		if writeErr == nil {
			writeErr = temp.Sync()
		}
		if err = errors.Join(writeErr, temp.Close()); err != nil {
			_ = os.Remove(temp.Name())
			artifactWriteMu.RUnlock()
			return domain.Artifact{}, err
		}
		if err := os.Rename(temp.Name(), zstPath); err != nil {
			_ = os.Remove(temp.Name())
			artifactWriteMu.RUnlock()
			return domain.Artifact{}, err
		}
		artifactWriteMu.RUnlock()
		// Clean up any legacy uncompressed duplicate once the zstd file is safely on disk.
		_ = os.Remove(legacyPath)
	}
	return domain.Artifact{ID: domain.ID(), RunID: runID, Kind: kind, Digest: hash, Size: int64(len(raw))}, nil
}

func LoadArtifact(dir string, a domain.Artifact) ([]byte, error) {
	if decoded, err := hex.DecodeString(a.Digest); err != nil || len(decoded) != 32 || a.Size > maxArtifactSize || a.Size < 0 {
		return nil, fmt.Errorf("invalid artifact metadata or size")
	}
	zstPath := filepath.Join(dir, "artifacts", a.Digest+".json.zst")
	if info, err := os.Stat(zstPath); err == nil {
		if !info.Mode().IsRegular() || info.Size() > maxArtifactSize+4096 {
			return nil, fmt.Errorf("artifact size mismatch")
		}
		compressed, err := os.ReadFile(zstPath)
		if err != nil {
			return nil, err
		}
		b, err := decodeArtifactZstd(compressed)
		if err != nil {
			return nil, fmt.Errorf("decompress artifact: %w", err)
		}
		if int64(len(b)) != a.Size || domain.Digest(b) != a.Digest {
			return nil, fmt.Errorf("artifact digest mismatch")
		}
		return b, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	// Backward-compatible fallback for legacy uncompressed .json artifacts.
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

// DeleteArtifactFile removes both compressed and legacy uncompressed files for digest.
func DeleteArtifactFile(dir, digest string) int64 {
	if decoded, err := hex.DecodeString(digest); err != nil || len(decoded) != 32 {
		return 0
	}
	var freed int64
	for _, ext := range []string{".json.zst", ".json"} {
		p := filepath.Join(dir, "artifacts", digest+ext)
		if info, err := os.Stat(p); err == nil && info.Mode().IsRegular() {
			if os.Remove(p) == nil {
				freed += info.Size()
			}
		}
	}
	return freed
}

// GCArtifacts removes unreferenced artifact files and stale temporary files from <dir>/artifacts.
// It never removes subdirectories such as artifacts/cua.
func GCArtifacts(dir string, keepDigests map[string]struct{}) (deleted int, freedBytes int64, err error) {
	artifactWriteMu.Lock()
	defer artifactWriteMu.Unlock()
	parent := filepath.Join(dir, "artifacts")
	entries, err := os.ReadDir(parent)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return 0, 0, nil
		}
		return 0, 0, err
	}
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		name := ent.Name()
		var digest string
		isTemp := strings.HasPrefix(name, ".artifact-")
		switch {
		case strings.HasSuffix(name, ".json.zst"):
			digest = strings.TrimSuffix(name, ".json.zst")
		case strings.HasSuffix(name, ".json"):
			digest = strings.TrimSuffix(name, ".json")
		case isTemp:
			// Clean up orphaned temporary artifact writes.
		default:
			continue
		}
		if !isTemp {
			if decoded, derr := hex.DecodeString(digest); derr != nil || len(decoded) != 32 {
				continue
			}
			if _, ok := keepDigests[digest]; ok {
				continue
			}
		}
		full := filepath.Join(parent, name)
		info, serr := ent.Info()
		if serr != nil || !info.Mode().IsRegular() {
			continue
		}
		if rerr := os.Remove(full); rerr == nil {
			deleted++
			freedBytes += info.Size()
		}
	}
	return deleted, freedBytes, nil
}
