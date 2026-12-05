package installerpkg

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPackVerifyExtractAndWriteStubCopy(t *testing.T) {
	root := t.TempDir()
	stubPath := filepath.Join(root, "stub.exe")
	stubData := []byte("MZ-fake-pe-stub-header-" + strings.Repeat("S", 4096))
	if err := os.WriteFile(stubPath, stubData, 0o755); err != nil {
		t.Fatal(err)
	}

	srcDir := filepath.Join(root, "stage")
	cefDir := filepath.Join(srcDir, "Kephal Browser Engine", "locales")
	if err := os.MkdirAll(cefDir, 0o755); err != nil {
		t.Fatal(err)
	}
	files := map[string][]byte{
		"kephal.exe":                              bytes.Repeat([]byte("KEPHAL-BIN-"), 2048),
		"Kephal Browser Engine/libcef.dll":        bytes.Repeat([]byte("LIBCEF-DATA-"), 4096),
		"Kephal Browser Engine/engine.json":       []byte(`{"version":"158.0.8127.89.1","cef_rel":"."}`),
		"Kephal Browser Engine/locales/zh-CN.pak": []byte("locale-pak-content"),
		"README.md":                               []byte("# Kephal\n"),
	}
	for rel, content := range files {
		full := filepath.Join(srcDir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, content, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	outExe := filepath.Join(root, "Kephal-Setup.exe")
	packStats, err := Pack(stubPath, srcDir, outExe)
	if err != nil {
		t.Fatalf("Pack failed: %v", err)
	}
	if packStats.FileCount != len(files) {
		t.Fatalf("expected %d files packed, got %d", len(files), packStats.FileCount)
	}
	if packStats.StubBytes != int64(len(stubData)) {
		t.Fatalf("expected stub bytes %d, got %d", len(stubData), packStats.StubBytes)
	}
	if packStats.CompressedBytes >= packStats.RawBytes/5 {
		t.Fatalf("expected strong zstd compression: raw=%d compressed=%d", packStats.RawBytes, packStats.CompressedBytes)
	}

	tr, err := VerifyPayload(outExe)
	if err != nil {
		t.Fatalf("VerifyPayload failed: %v", err)
	}

	destDir := filepath.Join(root, "installed")
	var lastDone, lastTotal int64
	extStats, err := VerifyAndExtract(outExe, destDir, func(done, total int64, _ string) {
		lastDone, lastTotal = done, total
	})
	if err != nil {
		t.Fatalf("VerifyAndExtract failed: %v", err)
	}
	if extStats.FilesExtracted != len(files) || lastDone != lastTotal || lastTotal != packStats.RawBytes {
		t.Fatalf("unexpected extract stats: %+v progress=%d/%d", extStats, lastDone, lastTotal)
	}
	for rel, want := range files {
		got, err := os.ReadFile(filepath.Join(destDir, filepath.FromSlash(rel)))
		if err != nil {
			t.Fatalf("missing extracted file %s: %v", rel, err)
		}
		if !bytes.Equal(got, want) {
			t.Fatalf("content mismatch for %s", rel)
		}
	}

	// WriteStubCopy must write ONLY the stub prefix (not the embedded payload).
	uninstallExe := filepath.Join(destDir, "uninstall.exe")
	if err := WriteStubCopy(outExe, uninstallExe, tr); err != nil {
		t.Fatalf("WriteStubCopy failed: %v", err)
	}
	gotStub, err := os.ReadFile(uninstallExe)
	if err != nil || !bytes.Equal(gotStub, stubData) {
		t.Fatalf("stub copy mismatch: err=%v len=%d want=%d", err, len(gotStub), len(stubData))
	}

	// Corrupting 1 byte inside the compressed payload must fail SHA-256 verification before extracting.
	rawExe, err := os.ReadFile(outExe)
	if err != nil {
		t.Fatal(err)
	}
	rawExe[tr.PayloadOffset+10] ^= 0xff
	corruptExe := filepath.Join(root, "corrupt.exe")
	if err := os.WriteFile(corruptExe, rawExe, 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := VerifyAndExtract(corruptExe, filepath.Join(root, "should-not-exist"), nil); err == nil {
		t.Fatal("expected SHA-256 failure on corrupted installer payload")
	}
}
