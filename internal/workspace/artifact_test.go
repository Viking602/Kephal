package workspace

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"vortex/internal/domain"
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
	writeBytes("assets/brand/vortex.icns", binV1)

	// 2. Untracked small UTF-8 text file — must still capture inline AddedText.
	textSrc := "package brand\n\nconst Name = \"Vortex 涡心\"\n"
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

	icns, ok := byPath["assets/brand/vortex.icns"]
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
	writeBytes("assets/brand/vortex.icns", binV2)

	snap2, err := Capture(ctx, thread)
	if err != nil {
		t.Fatalf("second Capture failed: %v", err)
	}
	var icns2 SnapshotFile
	for _, f := range snap2.Files {
		if f.Path == "assets/brand/vortex.icns" {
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
	if err != nil || !strings.Contains(string(loaded), "assets/brand/vortex.icns") {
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
