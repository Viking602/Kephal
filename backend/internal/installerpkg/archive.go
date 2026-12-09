package installerpkg

import (
	"archive/tar"
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/klauspost/compress/zstd"
)

const (
	trailerMagic = "KEPHSFX1"
	trailerSize  = 64
)

// Trailer is appended to the end of a self-extracting installer binary.
// Layout (64 bytes, little-endian):
//
//	[0..8)   Magic ("KEPHSFX1")
//	[8..16)  PayloadOffset (uint64)
//	[16..24) PayloadLen (uint64)
//	[24..32) UncompressedBytes (uint64)
//	[32..64) PayloadSHA256 ([32]byte)
type Trailer struct {
	PayloadOffset     uint64
	PayloadLen        uint64
	UncompressedBytes uint64
	PayloadSHA256     [32]byte
}

// PackStats summarizes a packed single-file self-extracting installer.
type PackStats struct {
	StubBytes         int64
	RawBytes          int64
	CompressedBytes   int64
	TotalBytes        int64
	FileCount         int
	PayloadSHA256Hex  string
}

// ExtractStats summarizes an extraction run.
type ExtractStats struct {
	FilesExtracted int
	BytesExtracted int64
}

func encodeTrailer(t Trailer) [trailerSize]byte {
	var buf [trailerSize]byte
	copy(buf[0:8], trailerMagic)
	binary.LittleEndian.PutUint64(buf[8:16], t.PayloadOffset)
	binary.LittleEndian.PutUint64(buf[16:24], t.PayloadLen)
	binary.LittleEndian.PutUint64(buf[24:32], t.UncompressedBytes)
	copy(buf[32:64], t.PayloadSHA256[:])
	return buf
}

func decodeTrailer(buf []byte, fileSize int64) (Trailer, error) {
	if len(buf) != trailerSize {
		return Trailer{}, errors.New("invalid installer trailer size")
	}
	if !bytes.Equal(buf[0:8], []byte(trailerMagic)) {
		return Trailer{}, errors.New("installer payload trailer not found")
	}
	t := Trailer{
		PayloadOffset:     binary.LittleEndian.Uint64(buf[8:16]),
		PayloadLen:        binary.LittleEndian.Uint64(buf[16:24]),
		UncompressedBytes: binary.LittleEndian.Uint64(buf[24:32]),
	}
	copy(t.PayloadSHA256[:], buf[32:64])
	if t.PayloadOffset == 0 || t.PayloadLen == 0 {
		return Trailer{}, errors.New("invalid installer payload offsets")
	}
	if fileSize < 0 || t.PayloadOffset+t.PayloadLen+trailerSize != uint64(fileSize) {
		return Trailer{}, fmt.Errorf("installer payload bounds mismatch (offset=%d len=%d file=%d)",
			t.PayloadOffset, t.PayloadLen, fileSize)
	}
	return t, nil
}

// ReadTrailer inspects an executable for an appended KEPHSFX1 payload trailer.
func ReadTrailer(exePath string) (Trailer, error) {
	f, err := os.Open(exePath)
	if err != nil {
		return Trailer{}, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return Trailer{}, err
	}
	if info.Size() < trailerSize {
		return Trailer{}, errors.New("file too small to contain installer payload")
	}
	var buf [trailerSize]byte
	if _, err := f.ReadAt(buf[:], info.Size()-trailerSize); err != nil {
		return Trailer{}, err
	}
	return decodeTrailer(buf[:], info.Size())
}

// Pack appends a zstd-compressed tar archive of srcDir plus a 64-byte SHA-256 trailer
// onto stubPath and atomically writes the resulting single-file installer to outPath.
func Pack(stubPath, srcDir, outPath string) (PackStats, error) {
	srcAbs, err := filepath.Abs(srcDir)
	if err != nil {
		return PackStats{}, err
	}
	if err := os.MkdirAll(filepath.Dir(outPath), 0o755); err != nil {
		return PackStats{}, err
	}
	stub, err := os.Open(stubPath)
	if err != nil {
		return PackStats{}, fmt.Errorf("open installer stub: %w", err)
	}
	defer stub.Close()

	tmp, err := os.CreateTemp(filepath.Dir(outPath), ".kephal-setup-*.tmp")
	if err != nil {
		return PackStats{}, err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = tmp.Close()
			_ = os.Remove(tmpPath)
		}
	}()

	stubBytes, err := io.Copy(tmp, stub)
	if err != nil {
		return PackStats{}, fmt.Errorf("copy installer stub: %w", err)
	}

	hasher := sha256.New()
	cw := &countingWriter{w: io.MultiWriter(tmp, hasher)}
	zw, err := zstd.NewWriter(cw,
		zstd.WithEncoderLevel(zstd.SpeedBetterCompression),
		zstd.WithWindowSize(16<<20),
	)
	if err != nil {
		return PackStats{}, fmt.Errorf("create zstd writer: %w", err)
	}
	tw := tar.NewWriter(zw)

	var (
		rawBytes  int64
		fileCount int
	)
	walkErr := filepath.WalkDir(srcAbs, func(path string, d fs.DirEntry, werr error) error {
		if werr != nil {
			return werr
		}
		rel, err := filepath.Rel(srcAbs, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		relSlash := filepath.ToSlash(rel)
		info, err := d.Info()
		if err != nil {
			return err
		}
		if d.IsDir() {
			hdr := &tar.Header{
				Typeflag: tar.TypeDir,
				Name:     relSlash + "/",
				Mode:     0o755,
				ModTime:  info.ModTime().UTC(),
			}
			return tw.WriteHeader(hdr)
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		hdr := &tar.Header{
			Typeflag: tar.TypeReg,
			Name:     relSlash,
			Size:     info.Size(),
			Mode:     int64(info.Mode().Perm()),
			ModTime:  info.ModTime().UTC(),
		}
		if hdr.Mode == 0 {
			hdr.Mode = 0o644
		}
		if err := tw.WriteHeader(hdr); err != nil {
			return err
		}
		in, err := os.Open(path)
		if err != nil {
			return err
		}
		n, cerr := io.Copy(tw, in)
		_ = in.Close()
		if cerr != nil {
			return cerr
		}
		if n != info.Size() {
			return fmt.Errorf("short read packing %s: got %d want %d", relSlash, n, info.Size())
		}
		rawBytes += n
		fileCount++
		return nil
	})
	if walkErr != nil {
		_ = tw.Close()
		_ = zw.Close()
		return PackStats{}, fmt.Errorf("pack source dir: %w", walkErr)
	}
	if err := tw.Close(); err != nil {
		_ = zw.Close()
		return PackStats{}, fmt.Errorf("finalize tar: %w", err)
	}
	if err := zw.Close(); err != nil {
		return PackStats{}, fmt.Errorf("finalize zstd: %w", err)
	}

	var digest [32]byte
	copy(digest[:], hasher.Sum(nil))
	trailer := encodeTrailer(Trailer{
		PayloadOffset:     uint64(stubBytes),
		PayloadLen:        uint64(cw.n),
		UncompressedBytes: uint64(rawBytes),
		PayloadSHA256:     digest,
	})
	if _, err := tmp.Write(trailer[:]); err != nil {
		return PackStats{}, fmt.Errorf("write trailer: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		return PackStats{}, err
	}
	if err := tmp.Close(); err != nil {
		return PackStats{}, err
	}
	if err := os.Chmod(tmpPath, 0o755); err != nil {
		// Best-effort on Windows.
		_ = err
	}
	if err := os.Remove(outPath); err != nil && !errors.Is(err, os.ErrNotExist) {
		return PackStats{}, err
	}
	if err := os.Rename(tmpPath, outPath); err != nil {
		return PackStats{}, err
	}
	cleanup = false

	return PackStats{
		StubBytes:        stubBytes,
		RawBytes:         rawBytes,
		CompressedBytes:  cw.n,
		TotalBytes:       stubBytes + cw.n + trailerSize,
		FileCount:        fileCount,
		PayloadSHA256Hex: hex.EncodeToString(digest[:]),
	}, nil
}

// VerifyPayload validates the embedded payload's SHA-256 checksum without extracting.
func VerifyPayload(exePath string) (Trailer, error) {
	tr, err := ReadTrailer(exePath)
	if err != nil {
		return Trailer{}, err
	}
	f, err := os.Open(exePath)
	if err != nil {
		return Trailer{}, err
	}
	defer f.Close()

	sr := io.NewSectionReader(f, int64(tr.PayloadOffset), int64(tr.PayloadLen))
	hasher := sha256.New()
	if _, err := io.Copy(hasher, sr); err != nil {
		return Trailer{}, fmt.Errorf("hash installer payload: %w", err)
	}
	if !bytes.Equal(hasher.Sum(nil), tr.PayloadSHA256[:]) {
		return Trailer{}, errors.New("installer payload SHA-256 verification failed (file may be corrupted)")
	}
	return tr, nil
}

// VerifyAndExtract verifies the embedded payload checksum and then extracts every file
// safely into destDir with byte-accurate progress callbacks.
func VerifyAndExtract(exePath, destDir string, onProgress func(extractedBytes, totalBytes int64, currentFile string)) (ExtractStats, error) {
	tr, err := VerifyPayload(exePath)
	if err != nil {
		return ExtractStats{}, err
	}
	destAbs, err := filepath.Abs(destDir)
	if err != nil {
		return ExtractStats{}, err
	}
	if err := os.MkdirAll(destAbs, 0o755); err != nil {
		return ExtractStats{}, fmt.Errorf("create install directory: %w", err)
	}

	f, err := os.Open(exePath)
	if err != nil {
		return ExtractStats{}, err
	}
	defer f.Close()

	sr := io.NewSectionReader(f, int64(tr.PayloadOffset), int64(tr.PayloadLen))
	zr, err := zstd.NewReader(sr)
	if err != nil {
		return ExtractStats{}, fmt.Errorf("open zstd stream: %w", err)
	}
	defer zr.Close()

	tarReader := tar.NewReader(zr)
	totalRaw := int64(tr.UncompressedBytes)
	var stats ExtractStats
	buf := make([]byte, 256<<10)

	for {
		hdr, err := tarReader.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return stats, fmt.Errorf("read installer archive: %w", err)
		}
		targetPath, err := safeJoinTarget(destAbs, hdr.Name)
		if err != nil {
			return stats, err
		}
		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(targetPath, 0o755); err != nil {
				return stats, err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(targetPath), 0o755); err != nil {
				return stats, err
			}
			perm := os.FileMode(hdr.Mode & 0o777)
			if perm == 0 {
				perm = 0o644
			}
			if err := extractSingleFile(tarReader, targetPath, perm, hdr.Size, buf, func(n int64) {
				stats.BytesExtracted += n
				if onProgress != nil {
					onProgress(stats.BytesExtracted, totalRaw, hdr.Name)
				}
			}); err != nil {
				return stats, fmt.Errorf("extract %s: %w", hdr.Name, err)
			}
			stats.FilesExtracted++
		}
	}
	if onProgress != nil {
		onProgress(totalRaw, totalRaw, "")
	}
	return stats, nil
}

// WriteStubCopy writes ONLY the stub executable prefix [0 .. PayloadOffset) to destPath
// so the installed uninstaller stays ~3 MB instead of duplicating the full payload.
func WriteStubCopy(exePath, destPath string, tr Trailer) error {
	src, err := os.Open(exePath)
	if err != nil {
		return err
	}
	defer src.Close()
	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(destPath), ".uninstall-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = tmp.Close()
			_ = os.Remove(tmpPath)
		}
	}()
	sr := io.NewSectionReader(src, 0, int64(tr.PayloadOffset))
	if _, err := io.Copy(tmp, sr); err != nil {
		return err
	}
	if err := tmp.Sync(); err != nil {
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	_ = os.Chmod(tmpPath, 0o755)
	_ = os.Remove(destPath)
	if err := os.Rename(tmpPath, destPath); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func safeJoinTarget(root, entryName string) (string, error) {
	cleaned := strings.TrimPrefix(filepath.ToSlash(entryName), "/")
	if cleaned == "" || strings.Contains(cleaned, "\x00") {
		return "", fmt.Errorf("invalid archive entry name %q", entryName)
	}
	rel := filepath.Clean(filepath.FromSlash(cleaned))
	if filepath.IsAbs(rel) || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("unsafe archive entry path %q", entryName)
	}
	joined := filepath.Join(root, rel)
	relCheck, err := filepath.Rel(root, joined)
	if err != nil || relCheck == ".." || strings.HasPrefix(relCheck, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("archive entry escapes destination: %q", entryName)
	}
	return joined, nil
}

func extractSingleFile(r io.Reader, dst string, perm os.FileMode, size int64, buf []byte, onChunk func(int64)) error {
	tmp, err := os.CreateTemp(filepath.Dir(dst), ".extract-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = tmp.Close()
			_ = os.Remove(tmpPath)
		}
	}()

	var written int64
	for {
		n, rerr := r.Read(buf)
		if n > 0 {
			wn, werr := tmp.Write(buf[:n])
			if werr != nil {
				return werr
			}
			if wn != n {
				return io.ErrShortWrite
			}
			written += int64(wn)
			if onChunk != nil {
				onChunk(int64(wn))
			}
		}
		if rerr != nil {
			if errors.Is(rerr, io.EOF) {
				break
			}
			return rerr
		}
	}
	if size >= 0 && written != size {
		return fmt.Errorf("size mismatch: wrote %d want %d", written, size)
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	_ = os.Chmod(tmpPath, perm)
	if err := os.Rename(tmpPath, dst); err != nil {
		// On Windows, Rename over an existing file can fail if existing file is read-only or busy.
		_ = os.Chmod(dst, 0o666)
		if rerr := os.Remove(dst); rerr != nil && !errors.Is(rerr, os.ErrNotExist) {
			return fmt.Errorf("target file is in use (%w)", rerr)
		}
		if err2 := os.Rename(tmpPath, dst); err2 != nil {
			return err2
		}
	}
	cleanup = false
	return nil
}

type countingWriter struct {
	w io.Writer
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	return n, err
}
