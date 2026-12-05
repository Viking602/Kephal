package workspace

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"kephal/internal/domain"
)

func TestCaptureFreezesUntrackedBinaryLargeAndSymlinkFiles(t *testing.T) {
	ctx := context.Background()
	dir, head := initTurnTestRepo(t)
	thread := domain.Thread{
		Worktree:   dir,
		Branch:     "main",
		BaseCommit: head,
	}

	writeBytes := func(rel string, data []byte) {
		t.Helper()
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, data, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// 1. Untracked binary file (e.g. macOS .icns / PNG icon) — previously failed Capture!
	binV1 := []byte{0x69, 0x63, 0x6e, 0x73, 0x00, 0x00, 0x00, 0x10, 0xff, 0xd8, 0x01, 0x02}
	writeBytes("assets/brand/kephal.icns", binV1)

	// 2. Untracked small UTF-8 text file — must still capture inline AddedText.
	textSrc := "package brand\n\nconst Name = \"Kephal 涡心\"\n"
	writeBytes("assets/brand/meta.go", []byte(textSrc))

	// 3. Untracked large file (> MaxFile 512 KiB) — must hash without failing editor size limit.
	largeText := bytes.Repeat([]byte("中文日志行-0123456789abcdef\n"), (MaxFile/24)+2048)
	writeBytes("assets/brand/large.log", largeText)

	// 4. Optional symlink (POSIX) — must fingerprint symlink target cleanly.
	if runtime.GOOS != "windows" {
		if err := os.Symlink("meta.go", filepath.Join(dir, "assets", "brand", "meta-link.go")); err != nil {
			t.Fatal(err)
		}
	}

	snap1, err := Capture(ctx, thread)
	if err != nil {
		t.Fatalf("Capture failed with untracked binary/large/symlink files: %v", err)
	}

	byPath := make(map[string]SnapshotFile, len(snap1.Files))
	for _, f := range snap1.Files {
		byPath[f.Path] = f
	}

	icns, ok := byPath["assets/brand/kephal.icns"]
	if !ok {
		t.Fatalf("missing untracked binary file in snapshot: %+v", snap1.Files)
	}
	if !icns.Binary || icns.AddedText != "" || icns.Size != int64(len(binV1)) || icns.Digest != domain.Digest(binV1) {
		t.Fatalf("unexpected untracked binary snapshot entry: %+v", icns)
	}

	metaFile, ok := byPath["assets/brand/meta.go"]
	if !ok || metaFile.Binary || metaFile.AddedText != textSrc || metaFile.Digest != domain.Digest([]byte(textSrc)) {
		t.Fatalf("unexpected small text snapshot entry: %+v", metaFile)
	}

	largeFile, ok := byPath["assets/brand/large.log"]
	if !ok || largeFile.Binary || largeFile.AddedText != "" || largeFile.Size != int64(len(largeText)) || largeFile.Digest != domain.Digest(largeText) {
		t.Fatalf("unexpected large file snapshot entry: %+v", largeFile)
	}

	if runtime.GOOS != "windows" {
		linkFile, ok := byPath["assets/brand/meta-link.go"]
		if !ok || linkFile.Digest != domain.Digest([]byte("symlink:meta.go")) {
			t.Fatalf("unexpected symlink snapshot entry: %+v", linkFile)
		}
	}

	// Verify 1-byte mutation to the untracked binary file changes its snapshot digest.
	binV2 := append([]byte(nil), binV1...)
	binV2[len(binV2)-1] ^= 0xff
	writeBytes("assets/brand/kephal.icns", binV2)

	snap2, err := Capture(ctx, thread)
	if err != nil {
		t.Fatalf("second Capture failed: %v", err)
	}
	var icns2 SnapshotFile
	for _, f := range snap2.Files {
		if f.Path == "assets/brand/kephal.icns" {
			icns2 = f
			break
		}
	}
	if icns2.Digest == "" || icns2.Digest == icns.Digest {
		t.Fatalf("expected binary file mutation to change snapshot digest: before=%q after=%q", icns.Digest, icns2.Digest)
	}

	// Verify SaveArtifact + LoadArtifact round-trip succeeds cleanly.
	dataDir := t.TempDir()
	art, err := SaveArtifact(dataDir, "run-1", "snapshot", snap2)
	if err != nil {
		t.Fatalf("SaveArtifact failed: %v", err)
	}
	loaded, err := LoadArtifact(dataDir, art)
	if err != nil || !strings.Contains(string(loaded), "assets/brand/kephal.icns") {
		t.Fatalf("LoadArtifact round-trip failed: err=%v len=%d", err, len(loaded))
	}
}

func TestIsBinaryPrefixHandlesSplitUTF8Boundary(t *testing.T) {
	// Construct a UTF-8 sample truncated right in the middle of a 3-byte CJK rune.
	prefix := append([]byte("hello "), []byte("涡")[:2]...)
	if isBinaryPrefix(prefix, true) {
		t.Fatal("truncated valid UTF-8 prefix should not be misclassified as binary")
	}
	if !isBinaryPrefix(prefix, false) {
		t.Fatal("untruncated invalid UTF-8 bytes should be classified as binary")
	}
	if !isBinaryPrefix([]byte("abc\x00def"), true) {
		t.Fatal("NUL byte should always be classified as binary")
	}
}

func TestCaptureFallsBackGracefullyWhenTrackedDiffExceedsGitOutputLimit(t *testing.T) {
	ctx := context.Background()
	dir, _ := initTurnTestRepo(t)

	// Commit a tracked binary asset and a tracked text file so subsequent edits produce tracked diffs.
	binPath := filepath.Join(dir, "bundle.bin")
	txtPath := filepath.Join(dir, "generated.txt")
	if err := os.WriteFile(binPath, []byte{0x00, 0x01, 0x02, 0x03}, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(txtPath, []byte("initial\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := git(ctx, dir, "add", "bundle.bin", "generated.txt"); err != nil {
		t.Fatal(err)
	}
	if _, err := git(ctx, dir, "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-m", "add assets"); err != nil {
		t.Fatal(err)
	}
	headRaw, err := git(ctx, dir, "rev-parse", "--verify", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	thread := domain.Thread{
		Worktree:   dir,
		Branch:     "main",
		BaseCommit: strings.TrimSpace(string(headRaw)),
	}

	// 1. Overwrite tracked binary with 6.5 MiB incompressible random bytes so `git diff --binary`
	// exceeds gitOutputLimit (6 MiB) and triggers SIGPIPE when boundedWriter closes stdout.
	randBin := make([]byte, (6<<20)+(512<<10))
	if _, err := rand.Read(randBin); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(binPath, randBin, 0o644); err != nil {
		t.Fatal(err)
	}

	// Direct git diff --binary must surface errGitOutputLimit (never raw "signal: broken pipe").
	_, err = git(ctx, dir, "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--binary", thread.BaseCommit, "--", ":(literal)bundle.bin")
	if !errors.Is(err, errGitOutputLimit) {
		t.Fatalf("expected errGitOutputLimit for oversized binary diff, got %v", err)
	}

	// Capture must fall back cleanly to non-binary diff without failing.
	snap1, err := Capture(ctx, thread)
	if err != nil {
		t.Fatalf("Capture must fall back cleanly on oversized binary diff, got: %v", err)
	}
	if !strings.Contains(snap1.Patch, "bundle.bin") {
		t.Fatalf("expected fallback patch to reference bundle.bin, got len=%d", len(snap1.Patch))
	}

	// 2. Also overwrite tracked text file with >6.5 MiB of text so even non-binary `git diff`
	// exceeds gitOutputLimit, forcing fallback all the way to `git diff --stat`.
	bigText := bytes.Repeat([]byte("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!\n"), (6<<20)/64+16384)
	if err := os.WriteFile(txtPath, bigText, 0o644); err != nil {
		t.Fatal(err)
	}
	snap2, err := Capture(ctx, thread)
	if err != nil {
		t.Fatalf("Capture must fall back cleanly to --stat on oversized text diff, got: %v", err)
	}
	if !strings.Contains(snap2.Patch, "generated.txt") || !strings.Contains(snap2.Patch, "bundle.bin") {
		t.Fatalf("expected --stat fallback patch to list both changed files, got:\n%s", snap2.Patch)
	}

	// Verify SaveArtifact + LoadArtifact round-trip succeeds cleanly.
	dataDir := t.TempDir()
	art, err := SaveArtifact(dataDir, "run-big-diff", "snapshot", snap2)
	if err != nil {
		t.Fatalf("SaveArtifact failed: %v", err)
	}
	if _, err := LoadArtifact(dataDir, art); err != nil {
		t.Fatalf("LoadArtifact failed: %v", err)
	}
}

func TestArtifactZstdCompressionLegacyFallbackAndGC(t *testing.T) {
	dataDir := t.TempDir()
	bigPayload := map[string]any{
		"Patch": strings.Repeat("+func example() { return 42 }\n", 4000),
		"Head":  "abc123",
	}

	art, err := SaveArtifact(dataDir, "run-zst", "snapshot", bigPayload)
	if err != nil {
		t.Fatalf("SaveArtifact failed: %v", err)
	}
	zstPath := filepath.Join(dataDir, "artifacts", art.Digest+".json.zst")
	info, err := os.Stat(zstPath)
	if err != nil {
		t.Fatalf("expected compressed .json.zst file on disk: %v", err)
	}
	if info.Size() >= art.Size/4 {
		t.Fatalf("expected strong zstd compression on repetitive patch: raw=%d compressed=%d", art.Size, info.Size())
	}
	loaded, err := LoadArtifact(dataDir, art)
	if err != nil || int64(len(loaded)) != art.Size {
		t.Fatalf("LoadArtifact(.json.zst) failed: err=%v len=%d want=%d", err, len(loaded), art.Size)
	}

	// Legacy uncompressed .json fallback must remain readable.
	legacyRaw := []byte(`{"legacy":true,"note":"still readable"}`)
	legacyDigest := domain.Digest(legacyRaw)
	legacyPath := filepath.Join(dataDir, "artifacts", legacyDigest+".json")
	if err := os.WriteFile(legacyPath, legacyRaw, 0o600); err != nil {
		t.Fatal(err)
	}
	legacyArt := domain.Artifact{ID: "art-leg", RunID: "run-leg", Kind: "snapshot", Digest: legacyDigest, Size: int64(len(legacyRaw))}
	gotLegacy, err := LoadArtifact(dataDir, legacyArt)
	if err != nil || !bytes.Equal(gotLegacy, legacyRaw) {
		t.Fatalf("legacy .json LoadArtifact failed: err=%v got=%q", err, string(gotLegacy))
	}

	// Create an orphan artifact, a temp file, and a protected artifacts/cua subdirectory.
	orphanPath := filepath.Join(dataDir, "artifacts", domain.Digest([]byte("orphan"))+".json.zst")
	if err := os.WriteFile(orphanPath, []byte("orphan"), 0o600); err != nil {
		t.Fatal(err)
	}
	tmpPath := filepath.Join(dataDir, "artifacts", ".artifact-stale123")
	if err := os.WriteFile(tmpPath, []byte("partial"), 0o600); err != nil {
		t.Fatal(err)
	}
	cuaFile := filepath.Join(dataDir, "artifacts", "cua", "sess-1", "shot.png")
	if err := os.MkdirAll(filepath.Dir(cuaFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cuaFile, []byte("png"), 0o600); err != nil {
		t.Fatal(err)
	}

	keep := map[string]struct{}{art.Digest: {}}
	deleted, freed, err := GCArtifacts(dataDir, keep)
	if err != nil {
		t.Fatalf("GCArtifacts failed: %v", err)
	}
	if deleted != 3 || freed <= 0 {
		t.Fatalf("expected 3 deleted files (legacy + orphan + tmp), got deleted=%d freed=%d", deleted, freed)
	}
	if _, err := os.Stat(zstPath); err != nil {
		t.Fatalf("kept artifact should remain: %v", err)
	}
	if _, err := os.Stat(cuaFile); err != nil {
		t.Fatalf("artifacts/cua subdirectory must not be touched by GCArtifacts: %v", err)
	}
}
