package store

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	karcMagic           = "KARC"
	karcVersion         = uint16(1)
	karcHeaderSize      = 32
	karcFlagCompacted   = uint16(1 << 0)
	karcCodecRaw        = uint8(0)
	karcCodecZstd       = uint8(1)
	karcTargetFrameRaw  = 256 << 10 // ~256 KiB raw per seekable zstd frame
	karcMaxSingleRunRaw = 512 << 10 // split oversized single runs only above 512 KiB
	karcToolCompactCap  = 4096
	karcToolHeadBytes   = 2048
	karcToolTailBytes   = 1024
	karcMaxIndexBytes   = 16 << 20
	karcMaxFrameCache   = 16
)

// ArchiveOptions configures how a session is archived into a .karc file.
type ArchiveOptions struct {
	Mode           string // "lossless" (default) or "compacted"
	HandoffSummary string // Optional precomputed summary; auto-built when empty
}

// ArchiveResult describes the completed archival and what native/artifact data can be GC'd.
type ArchiveResult struct {
	Thread                domain.Thread     `json:"thread"`
	ArchivePath           string            `json:"archive_path"`
	ArchiveDigest         string            `json:"archive_digest"`
	ArchiveBytes          int64             `json:"archive_bytes"`
	OriginalRawBytes      int64             `json:"original_raw_bytes"`
	EntryCount            int               `json:"entry_count"`
	FrameCount            int               `json:"frame_count"`
	EvictedNativeSessions map[string]string `json:"evicted_native_sessions,omitempty"`
	PrunedArtifacts       int64             `json:"pruned_artifacts"`
}

// ArchiveManifest is stored inside the Manifest Frame of a .karc file so each archive
// is self-contained for inspection, unarchiving, export, and cross-agent continuation.
type ArchiveManifest struct {
	Version         int               `json:"version"`
	ThreadID        string            `json:"thread_id"`
	Mode            string            `json:"mode"`
	ArchivedAt      time.Time         `json:"archived_at"`
	Thread          domain.Thread     `json:"thread"`
	Runs            []domain.Run      `json:"runs,omitempty"`
	HandoffSummary  string            `json:"handoff_summary,omitempty"`
	AttachmentPaths []string          `json:"attachment_paths,omitempty"`
	NativeSessions  map[string]string `json:"native_sessions,omitempty"`
}

// ArchiveFrameMeta describes one independently seekable compressed frame in a .karc file.
type ArchiveFrameMeta struct {
	RunIDs        []string `json:"run_ids,omitempty"`
	MinSeq        int64    `json:"min_seq"`
	MaxSeq        int64    `json:"max_seq"`
	EntryCount    int      `json:"entry_count"`
	Offset        int64    `json:"offset"`
	CompressedLen int32    `json:"compressed_len"`
	RawLen        int32    `json:"raw_len"`
	CRC32         uint32   `json:"crc32"`
	Codec         uint8    `json:"codec"`
}

// ArchiveIndex is stored at the tail of a .karc file for O(1) seekable frame reads.
type ArchiveIndex struct {
	Version        int                `json:"version"`
	Mode           string             `json:"mode"`
	TotalEntries   int                `json:"total_entries"`
	TotalRawBytes  int64              `json:"total_raw_bytes"`
	ManifestOffset int64              `json:"manifest_offset"`
	ManifestLen    int32              `json:"manifest_len"`
	ManifestCRC32  uint32             `json:"manifest_crc32"`
	ManifestCodec  uint8              `json:"manifest_codec"`
	Frames         []ArchiveFrameMeta `json:"frames"`
}

type karcHeader struct {
	Version     uint16
	Flags       uint16
	Codec       uint8
	IndexOffset uint64
	IndexLen    uint32
}

func encodeKarcHeader(h karcHeader) [karcHeaderSize]byte {
	var buf [karcHeaderSize]byte
	copy(buf[0:4], karcMagic)
	binary.LittleEndian.PutUint16(buf[4:6], h.Version)
	binary.LittleEndian.PutUint16(buf[6:8], h.Flags)
	buf[8] = h.Codec
	binary.LittleEndian.PutUint64(buf[12:20], h.IndexOffset)
	binary.LittleEndian.PutUint32(buf[20:24], h.IndexLen)
	crc := crc32.ChecksumIEEE(buf[0:24])
	binary.LittleEndian.PutUint32(buf[24:28], crc)
	return buf
}

func decodeKarcHeader(buf []byte) (karcHeader, error) {
	if len(buf) < karcHeaderSize {
		return karcHeader{}, errors.New("karc header truncated")
	}
	if string(buf[0:4]) != karcMagic {
		return karcHeader{}, errors.New("invalid karc magic")
	}
	wantCRC := binary.LittleEndian.Uint32(buf[24:28])
	gotCRC := crc32.ChecksumIEEE(buf[0:24])
	if wantCRC != gotCRC {
		return karcHeader{}, errors.New("karc header checksum mismatch")
	}
	h := karcHeader{
		Version:     binary.LittleEndian.Uint16(buf[4:6]),
		Flags:       binary.LittleEndian.Uint16(buf[6:8]),
		Codec:       buf[8],
		IndexOffset: binary.LittleEndian.Uint64(buf[12:20]),
		IndexLen:    binary.LittleEndian.Uint32(buf[20:24]),
	}
	if h.Version != karcVersion {
		return karcHeader{}, fmt.Errorf("unsupported karc version %d", h.Version)
	}
	if h.IndexOffset < karcHeaderSize || h.IndexLen == 0 || h.IndexLen > karcMaxIndexBytes {
		return karcHeader{}, errors.New("invalid karc index bounds")
	}
	return h, nil
}

func sanitizeArchiveThreadID(threadID string) (string, error) {
	tid := strings.TrimSpace(threadID)
	if tid == "" || strings.ContainsAny(tid, `/\:*?"<>|`) || strings.Contains(tid, "..") {
		return "", fmt.Errorf("%w: invalid thread ID for archive", domain.ErrInvalid)
	}
	return tid, nil
}

// ArchivePath returns the canonical .karc file path for threadID under the store directory.
func (s *Store) ArchivePath(threadID string) (string, error) {
	tid, err := sanitizeArchiveThreadID(threadID)
	if err != nil {
		return "", err
	}
	return filepath.Join(s.dir, "archives", tid+".karc"), nil
}

func compactEntryForArchive(e domain.Entry, compacted bool) domain.Entry {
	e = stripEntryForStorage(e, true)
	if !compacted || e.Kind != "tool" || len(e.Text) <= karcToolCompactCap {
		return e
	}
	head := truncateUTF8Head(e.Text, karcToolHeadBytes)
	tail := truncateUTF8Tail(e.Text, karcToolTailBytes)
	e.Text = head + "\n… [archived tool output compacted] …\n" + tail
	return e
}

// BuildArchiveHandoffSummary creates a compact, deterministic checkpoint summary of a
// session so unarchived or native-evicted sessions can resume cleanly across any agent.
func BuildArchiveHandoffSummary(t domain.Thread, entries []domain.Entry) string {
	var b strings.Builder
	if title := strings.TrimSpace(t.Title); title != "" {
		b.WriteString("Title: ")
		b.WriteString(title)
		b.WriteByte('\n')
	}
	if t.Runtime != "" {
		b.WriteString("Last runtime: ")
		b.WriteString(t.Runtime)
		if t.Model != "" {
			b.WriteString(" (")
			b.WriteString(t.Model)
			b.WriteByte(')')
		}
		b.WriteByte('\n')
	}
	if t.Branch != "" {
		b.WriteString("Branch: ")
		b.WriteString(t.Branch)
		b.WriteByte('\n')
	}

	var (
		changedFiles = make(map[string]struct{})
		fileOrder    []string
		latestPlan   string
		turns        []string
	)
	for _, e := range entries {
		switch e.Kind {
		case "changes":
			if tc, ok := domain.ParseTurnChanges(e.Text); ok {
				for _, f := range tc.Files {
					p := strings.TrimSpace(f.Path)
					if p == "" {
						continue
					}
					if _, seen := changedFiles[p]; !seen {
						changedFiles[p] = struct{}{}
						fileOrder = append(fileOrder, p)
					}
				}
			}
		case "plan":
			if txt := strings.TrimSpace(e.Text); txt != "" {
				latestPlan = txt
			}
		case "input":
			txt := strings.Join(strings.Fields(e.Text), " ")
			if txt != "" {
				turns = append(turns, "User: "+truncateArchiveRunes(txt, 180))
			}
		case "assistant":
			txt := strings.Join(strings.Fields(e.Text), " ")
			if txt != "" {
				turns = append(turns, "Assistant: "+truncateArchiveRunes(txt, 220))
			}
		}
	}
	if len(fileOrder) > 0 {
		shown := fileOrder
		extra := 0
		if len(shown) > 24 {
			extra = len(shown) - 24
			shown = shown[:24]
		}
		b.WriteString("Modified files: ")
		b.WriteString(strings.Join(shown, ", "))
		if extra > 0 {
			fmt.Fprintf(&b, " (+%d more)", extra)
		}
		b.WriteByte('\n')
	}
	if latestPlan != "" {
		b.WriteString("Latest plan snapshot: ")
		b.WriteString(truncateArchiveRunes(strings.Join(strings.Fields(latestPlan), " "), 360))
		b.WriteByte('\n')
	}
	if len(turns) > 0 {
		if len(turns) > 12 {
			turns = turns[len(turns)-12:]
		}
		b.WriteString("Key exchanges:\n")
		for _, line := range turns {
			b.WriteString("- ")
			b.WriteString(line)
			b.WriteByte('\n')
		}
	}
	return truncateArchiveRunes(strings.TrimSpace(b.String()), 3600)
}

func truncateArchiveRunes(s string, maxRunes int) string {
	r := []rune(s)
	if len(r) <= maxRunes {
		return s
	}
	if maxRunes <= 3 {
		return string(r[:maxRunes])
	}
	return strings.TrimSpace(string(r[:maxRunes-3])) + "..."
}

func compressArchiveBlock(raw []byte) (compressed []byte, codec uint8, err error) {
	out, err := compressArchive(raw)
	if err != nil || len(out) >= len(raw) {
		return raw, karcCodecRaw, nil
	}
	return out, karcCodecZstd, nil
}

func decompressArchiveBlock(codec uint8, payload []byte) ([]byte, error) {
	switch codec {
	case karcCodecRaw:
		return payload, nil
	case karcCodecZstd:
		return decompressZstd(payload)
	default:
		return nil, fmt.Errorf("unsupported karc codec %d", codec)
	}
}

// writeKarcFile writes a complete, seekable, CRC-checked .karc file atomically via temp+fsync+rename.
func writeKarcFile(destPath string, manifest ArchiveManifest, entries []domain.Entry, compacted bool) (index ArchiveIndex, fileSize int64, fileDigest string, err error) {
	if err := os.MkdirAll(filepath.Dir(destPath), 0700); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	tmp, err := os.CreateTemp(filepath.Dir(destPath), ".karc-*.tmp")
	if err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	tmpPath := tmp.Name()
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = tmp.Close()
			_ = os.Remove(tmpPath)
		}
	}()

	// Reserve 32 bytes for header; rewritten once index offset/length are finalized.
	var placeholder [karcHeaderSize]byte
	if _, err := tmp.Write(placeholder[:]); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	offset := int64(karcHeaderSize)

	type runBucket struct {
		runID   string
		entries []domain.Entry
		lines   [][]byte
		rawSize int
	}
	var buckets []runBucket
	for _, e := range entries {
		ce := compactEntryForArchive(e, compacted)
		line, merr := json.Marshal(ce)
		if merr != nil {
			return ArchiveIndex{}, 0, "", merr
		}
		if len(buckets) == 0 || buckets[len(buckets)-1].runID != ce.RunID || buckets[len(buckets)-1].rawSize >= karcMaxSingleRunRaw {
			buckets = append(buckets, runBucket{runID: ce.RunID})
		}
		last := &buckets[len(buckets)-1]
		last.entries = append(last.entries, ce)
		last.lines = append(last.lines, line)
		last.rawSize += len(line) + 1
	}

	var frames []ArchiveFrameMeta
	var totalRaw int64

	flushFrame := func(frameBuckets []runBucket) error {
		if len(frameBuckets) == 0 {
			return nil
		}
		var rawBuf bytes.Buffer
		runIDSet := make(map[string]struct{}, len(frameBuckets))
		var runIDs []string
		var minSeq, maxSeq int64
		count := 0
		for _, bk := range frameBuckets {
			if bk.runID != "" {
				if _, ok := runIDSet[bk.runID]; !ok {
					runIDSet[bk.runID] = struct{}{}
					runIDs = append(runIDs, bk.runID)
				}
			}
			for i, line := range bk.lines {
				if count > 0 {
					rawBuf.WriteByte('\n')
				}
				rawBuf.Write(line)
				seq := bk.entries[i].Seq
				if count == 0 || seq < minSeq {
					minSeq = seq
				}
				if count == 0 || seq > maxSeq {
					maxSeq = seq
				}
				count++
			}
		}
		rawBytes := rawBuf.Bytes()
		totalRaw += int64(len(rawBytes))
		comp, codec, cerr := compressArchiveBlock(rawBytes)
		if cerr != nil {
			return cerr
		}
		if _, werr := tmp.Write(comp); werr != nil {
			return werr
		}
		frames = append(frames, ArchiveFrameMeta{
			RunIDs:        runIDs,
			MinSeq:        minSeq,
			MaxSeq:        maxSeq,
			EntryCount:    count,
			Offset:        offset,
			CompressedLen: int32(len(comp)),
			RawLen:        int32(len(rawBytes)),
			CRC32:         crc32.ChecksumIEEE(comp),
			Codec:         codec,
		})
		offset += int64(len(comp))
		return nil
	}

	var pending []runBucket
	pendingRaw := 0
	for _, bk := range buckets {
		if len(pending) > 0 && pendingRaw+bk.rawSize > karcTargetFrameRaw {
			if err := flushFrame(pending); err != nil {
				return ArchiveIndex{}, 0, "", err
			}
			pending = pending[:0]
			pendingRaw = 0
		}
		pending = append(pending, bk)
		pendingRaw += bk.rawSize
	}
	if err := flushFrame(pending); err != nil {
		return ArchiveIndex{}, 0, "", err
	}

	// Write Manifest Frame.
	manifestRaw, err := json.Marshal(manifest)
	if err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	manifestComp, manifestCodec, err := compressArchiveBlock(manifestRaw)
	if err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	manifestOffset := offset
	if _, err := tmp.Write(manifestComp); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	offset += int64(len(manifestComp))

	// Write Footer Index.
	index = ArchiveIndex{
		Version:        int(karcVersion),
		Mode:           manifest.Mode,
		TotalEntries:   len(entries),
		TotalRawBytes:  totalRaw,
		ManifestOffset: manifestOffset,
		ManifestLen:    int32(len(manifestComp)),
		ManifestCRC32:  crc32.ChecksumIEEE(manifestComp),
		ManifestCodec:  manifestCodec,
		Frames:         frames,
	}
	indexRaw, err := json.Marshal(index)
	if err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	indexComp, indexCodec, err := compressArchiveBlock(indexRaw)
	if err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	indexOffset := offset
	if _, err := tmp.Write(indexComp); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	offset += int64(len(indexComp))

	// Rewrite finalized 32-byte Header at offset 0.
	var flags uint16
	if compacted {
		flags |= karcFlagCompacted
	}
	hdr := encodeKarcHeader(karcHeader{
		Version:     karcVersion,
		Flags:       flags,
		Codec:       indexCodec,
		IndexOffset: uint64(indexOffset),
		IndexLen:    uint32(len(indexComp)),
	})
	if _, err := tmp.WriteAt(hdr[:], 0); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	if err := tmp.Sync(); err != nil {
		return ArchiveIndex{}, 0, "", err
	}

	// Compute whole-file SHA-256 and validate header+index readability before renaming.
	if _, err := tmp.Seek(0, io.SeekStart); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	hasher := sha256.New()
	n, err := io.Copy(hasher, tmp)
	if err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	fileSize = n
	fileDigest = hex.EncodeToString(hasher.Sum(nil))

	if err := tmp.Close(); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	if err := os.Rename(tmpPath, destPath); err != nil {
		return ArchiveIndex{}, 0, "", err
	}
	cleanupTmp = false
	return index, fileSize, fileDigest, nil
}

// --- Seekable Archive Cache & Reader ---

type cachedArchiveIndex struct {
	threadID string
	path     string
	modTime  time.Time
	size     int64
	index    ArchiveIndex
}

type cachedArchiveFrame struct {
	key     string // "<threadID>:<frameIdx>"
	entries []domain.Entry
}

type archiveCache struct {
	mu         sync.Mutex
	maxIndexes int
	indexOrder []string
	indexes    map[string]*cachedArchiveIndex
	frameOrder []string
	frames     map[string][]domain.Entry
}

func newArchiveCache(maxIndexes int) *archiveCache {
	if maxIndexes <= 0 {
		maxIndexes = 8
	}
	return &archiveCache{
		maxIndexes: maxIndexes,
		indexes:    make(map[string]*cachedArchiveIndex, maxIndexes),
		frames:     make(map[string][]domain.Entry, karcMaxFrameCache),
	}
}

func (c *archiveCache) Clear() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.indexOrder = nil
	c.indexes = make(map[string]*cachedArchiveIndex, c.maxIndexes)
	c.frameOrder = nil
	c.frames = make(map[string][]domain.Entry, karcMaxFrameCache)
}

func (c *archiveCache) Evict(threadID string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.evictLocked(threadID)
}

func (c *archiveCache) evictLocked(threadID string) {
	delete(c.indexes, threadID)
	c.indexOrder = slices.DeleteFunc(c.indexOrder, func(id string) bool { return id == threadID })
	prefix := threadID + ":"
	for k := range c.frames {
		if strings.HasPrefix(k, prefix) {
			delete(c.frames, k)
		}
	}
	c.frameOrder = slices.DeleteFunc(c.frameOrder, func(k string) bool { return strings.HasPrefix(k, prefix) })
}

func (c *archiveCache) getIndex(threadID, path string) (ArchiveIndex, error) {
	info, err := os.Stat(path)
	if err != nil {
		return ArchiveIndex{}, err
	}
	c.mu.Lock()
	if hit, ok := c.indexes[threadID]; ok && hit.path == path && hit.size == info.Size() && hit.modTime.Equal(info.ModTime()) {
		idx := hit.index
		c.mu.Unlock()
		return idx, nil
	}
	c.mu.Unlock()

	idx, err := readKarcIndex(path)
	if err != nil {
		return ArchiveIndex{}, err
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	c.evictLocked(threadID)
	if len(c.indexOrder) >= c.maxIndexes {
		oldest := c.indexOrder[0]
		c.evictLocked(oldest)
	}
	c.indexes[threadID] = &cachedArchiveIndex{
		threadID: threadID,
		path:     path,
		modTime:  info.ModTime(),
		size:     info.Size(),
		index:    idx,
	}
	c.indexOrder = append(c.indexOrder, threadID)
	return idx, nil
}

func (c *archiveCache) getFrame(threadID, path string, frameIdx int, fm ArchiveFrameMeta) ([]domain.Entry, error) {
	key := fmt.Sprintf("%s:%d", threadID, frameIdx)
	c.mu.Lock()
	if hit, ok := c.frames[key]; ok {
		out := append([]domain.Entry(nil), hit...)
		c.mu.Unlock()
		return out, nil
	}
	c.mu.Unlock()

	entries, err := readKarcFrame(path, fm)
	if err != nil {
		return nil, err
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.frameOrder) >= karcMaxFrameCache {
		evictKey := c.frameOrder[0]
		c.frameOrder = c.frameOrder[1:]
		delete(c.frames, evictKey)
	}
	c.frames[key] = entries
	c.frameOrder = append(c.frameOrder, key)
	return append([]domain.Entry(nil), entries...), nil
}

func readKarcIndex(path string) (ArchiveIndex, error) {
	f, err := os.Open(path)
	if err != nil {
		return ArchiveIndex{}, err
	}
	defer f.Close()

	var hdrBuf [karcHeaderSize]byte
	if _, err := io.ReadFull(f, hdrBuf[:]); err != nil {
		return ArchiveIndex{}, err
	}
	hdr, err := decodeKarcHeader(hdrBuf[:])
	if err != nil {
		return ArchiveIndex{}, err
	}
	indexBytes := make([]byte, hdr.IndexLen)
	if _, err := f.ReadAt(indexBytes, int64(hdr.IndexOffset)); err != nil {
		return ArchiveIndex{}, err
	}
	raw, err := decompressArchiveBlock(hdr.Codec, indexBytes)
	if err != nil {
		return ArchiveIndex{}, fmt.Errorf("decompress karc index: %w", err)
	}
	var idx ArchiveIndex
	if err := json.Unmarshal(raw, &idx); err != nil {
		return ArchiveIndex{}, fmt.Errorf("parse karc index: %w", err)
	}
	return idx, nil
}

func readKarcFrame(path string, fm ArchiveFrameMeta) ([]domain.Entry, error) {
	if fm.CompressedLen < 0 || fm.Offset < karcHeaderSize {
		return nil, errors.New("invalid karc frame bounds")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	comp := make([]byte, fm.CompressedLen)
	if _, err := f.ReadAt(comp, fm.Offset); err != nil {
		return nil, err
	}
	if crc32.ChecksumIEEE(comp) != fm.CRC32 {
		return nil, errors.New("karc frame checksum mismatch")
	}
	raw, err := decompressArchiveBlock(fm.Codec, comp)
	if err != nil {
		return nil, fmt.Errorf("decompress karc frame: %w", err)
	}
	return decodeJSONLEntries(raw)
}

func readKarcManifest(path string, idx ArchiveIndex) (ArchiveManifest, error) {
	if idx.ManifestLen <= 0 || idx.ManifestOffset < karcHeaderSize {
		return ArchiveManifest{}, errors.New("invalid karc manifest bounds")
	}
	f, err := os.Open(path)
	if err != nil {
		return ArchiveManifest{}, err
	}
	defer f.Close()

	comp := make([]byte, idx.ManifestLen)
	if _, err := f.ReadAt(comp, idx.ManifestOffset); err != nil {
		return ArchiveManifest{}, err
	}
	if crc32.ChecksumIEEE(comp) != idx.ManifestCRC32 {
		return ArchiveManifest{}, errors.New("karc manifest checksum mismatch")
	}
	raw, err := decompressArchiveBlock(idx.ManifestCodec, comp)
	if err != nil {
		return ArchiveManifest{}, fmt.Errorf("decompress karc manifest: %w", err)
	}
	var m ArchiveManifest
	if err := json.Unmarshal(raw, &m); err != nil {
		return ArchiveManifest{}, fmt.Errorf("parse karc manifest: %w", err)
	}
	return m, nil
}

// ReadArchiveManifest reads the self-contained manifest from an archived session's .karc file.
func (s *Store) ReadArchiveManifest(threadID string) (ArchiveManifest, error) {
	path, err := s.ArchivePath(threadID)
	if err != nil {
		return ArchiveManifest{}, err
	}
	idx, err := s.archives.getIndex(threadID, path)
	if err != nil {
		return ArchiveManifest{}, err
	}
	return readKarcManifest(path, idx)
}

// --- Zero-Unarchive Read-Only Browsing Hooks ---

func (s *Store) archiveTimelineWithOptions(threadID string, before int64, opts TimelineOptions) ([]domain.Entry, bool, error) {
	path, err := s.ArchivePath(threadID)
	if err != nil {
		return nil, false, err
	}
	idx, err := s.archives.getIndex(threadID, path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return []domain.Entry{}, false, nil
		}
		return nil, false, err
	}
	if len(idx.Frames) == 0 {
		return []domain.Entry{}, false, nil
	}

	if opts.AfterSeq > 0 {
		var out []domain.Entry
		for i, fm := range idx.Frames {
			if fm.MaxSeq <= opts.AfterSeq {
				continue
			}
			entries, ferr := s.archives.getFrame(threadID, path, i, fm)
			if ferr != nil {
				return nil, false, ferr
			}
			for _, e := range entries {
				if e.Seq > opts.AfterSeq {
					out = append(out, e)
					if len(out) >= deltaPageCap {
						break
					}
				}
			}
			if len(out) >= deltaPageCap {
				break
			}
		}
		if opts.Compact {
			out = CompactEntries(out)
		}
		return out, false, nil
	}

	if before == 0 {
		before = 1<<63 - 1
	}
	pageLimit := historyPage
	if opts.Limit > 0 && opts.Limit < historyPage {
		pageLimit = opts.Limit
	}
	queryLimit := pageLimit
	if opts.MaxTurns > 0 && queryLimit < 160 {
		queryLimit = 160
	}

	// Walk frames newest-first, decompressing only the frames needed for this page.
	var chunks [][]domain.Entry
	collected := 0
	oldestLoadedFrame := len(idx.Frames)
	for i := len(idx.Frames) - 1; i >= 0; i-- {
		fm := idx.Frames[i]
		if fm.MinSeq >= before {
			continue
		}
		entries, ferr := s.archives.getFrame(threadID, path, i, fm)
		if ferr != nil {
			return nil, false, ferr
		}
		filtered := make([]domain.Entry, 0, len(entries))
		for _, e := range entries {
			if e.Seq < before {
				filtered = append(filtered, e)
			}
		}
		if len(filtered) > 0 {
			chunks = append(chunks, filtered)
			collected += len(filtered)
			oldestLoadedFrame = i
		}
		if collected >= queryLimit+1 {
			break
		}
	}
	if len(chunks) == 0 {
		return []domain.Entry{}, false, nil
	}

	rows := make([]domain.Entry, 0, collected)
	for i := len(chunks) - 1; i >= 0; i-- {
		rows = append(rows, chunks[i]...)
	}

	hadMore := len(rows) > queryLimit || oldestLoadedFrame > 0
	if len(rows) > queryLimit {
		rows = rows[len(rows)-queryLimit:]
	}

	// Snap oldest included RunID cleanly if it started in an earlier frame.
	if hadMore && len(rows) > 0 && rows[0].RunID != "" {
		oldestRun := rows[0].RunID
		for i := oldestLoadedFrame - 1; i >= 0; i-- {
			fm := idx.Frames[i]
			if !slices.Contains(fm.RunIDs, oldestRun) {
				break
			}
			entries, ferr := s.archives.getFrame(threadID, path, i, fm)
			if ferr != nil {
				return nil, false, ferr
			}
			var prefix []domain.Entry
			for _, e := range entries {
				if e.RunID == oldestRun && e.Seq < rows[0].Seq {
					prefix = append(prefix, e)
				}
			}
			if len(prefix) > 0 {
				rows = append(prefix, rows...)
				oldestLoadedFrame = i
			}
		}
	}

	if opts.MaxTurns > 0 {
		rows = trimToRecentTurns(rows, opts.MaxTurns)
	}
	if opts.Compact {
		rows = CompactEntries(rows)
	}
	if len(rows) == 0 {
		return rows, false, nil
	}
	firstSeq := rows[0].Seq
	hasOlder := idx.Frames[0].MinSeq < firstSeq
	return rows, hasOlder, nil
}

func (s *Store) archiveAllEntries(threadID string) ([]domain.Entry, error) {
	path, err := s.ArchivePath(threadID)
	if err != nil {
		return nil, err
	}
	idx, err := s.archives.getIndex(threadID, path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return []domain.Entry{}, nil
		}
		return nil, err
	}
	out := make([]domain.Entry, 0, idx.TotalEntries)
	for i, fm := range idx.Frames {
		entries, ferr := s.archives.getFrame(threadID, path, i, fm)
		if ferr != nil {
			return nil, ferr
		}
		out = append(out, entries...)
	}
	return out, nil
}

func (s *Store) archiveTimelineEntry(threadID, entryID string) (domain.Entry, error) {
	path, err := s.ArchivePath(threadID)
	if err != nil {
		return domain.Entry{}, err
	}
	idx, err := s.archives.getIndex(threadID, path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return domain.Entry{}, domain.ErrNotFound
		}
		return domain.Entry{}, err
	}
	targetRun := ""
	if slash := strings.IndexByte(entryID, '/'); slash > 0 {
		targetRun = entryID[:slash]
	}
	for i, fm := range idx.Frames {
		if targetRun != "" && len(fm.RunIDs) > 0 && !slices.Contains(fm.RunIDs, targetRun) {
			continue
		}
		entries, ferr := s.archives.getFrame(threadID, path, i, fm)
		if ferr != nil {
			return domain.Entry{}, ferr
		}
		for _, e := range entries {
			if e.ID == entryID {
				return e, nil
			}
		}
	}
	return domain.Entry{}, domain.ErrNotFound
}

// --- Two-Phase Crash-Safe Archive & Unarchive ---

// ArchiveThread packs a settled session into a seekable zstd .karc file, updates
// threads.storage_tier='archived', deletes its DB timeline rows/chunks and unpinned
// intermediate snapshot rows, and returns evicted native session IDs for disk GC.
func (s *Store) ArchiveThread(ctx context.Context, threadID string, opts ArchiveOptions) (ArchiveResult, error) {
	mode := domain.NormalizeArchiveMode(opts.Mode)
	compacted := mode == domain.ArchiveModeCompacted

	destPath, err := s.ArchivePath(threadID)
	if err != nil {
		return ArchiveResult{}, err
	}
	unlock, err := s.lockArchiveFile(ctx, threadID)
	if err != nil {
		return ArchiveResult{}, err
	}
	defer unlock()

	// Phase 1: Snapshot thread metadata, runs, and full timeline in a read-only transaction.
	var (
		thread          domain.Thread
		runs            []domain.Run
		entries         []domain.Entry
		attachmentPaths []string
	)
	rtx, err := s.rdb.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return ArchiveResult{}, err
	}
	thread, err = one[domain.Thread](rtx, "SELECT data FROM threads WHERE id=?", threadID)
	if err != nil {
		_ = rtx.Rollback()
		return ArchiveResult{}, err
	}
	if thread.Archived || thread.StorageTier == domain.StorageTierArchived {
		_ = rtx.Rollback()
		return ArchiveResult{}, fmt.Errorf("%w: session is already archived", domain.ErrConflict)
	}
	var activeRuns int
	if err := rtx.QueryRow(`SELECT COUNT(*) FROM runs WHERE thread_id=? AND state IN ('queued','dispatching','running','cancelling','needs_reconcile')`, threadID).Scan(&activeRuns); err != nil {
		_ = rtx.Rollback()
		return ArchiveResult{}, err
	}
	if activeRuns > 0 {
		_ = rtx.Rollback()
		return ArchiveResult{}, fmt.Errorf("%w: stop active runs before archiving this session", domain.ErrConflict)
	}
	var activeTasks int
	if err := rtx.QueryRow(`SELECT COUNT(*) FROM tasks
		WHERE (source_thread_id=? OR target_thread_id=? OR worker_thread_id=?)
		  AND json_extract(CAST(data AS TEXT),'$.State') IN ('queued','running','verifying','reviewing','needs_reconcile')`,
		threadID, threadID, threadID).Scan(&activeTasks); err != nil {
		_ = rtx.Rollback()
		return ArchiveResult{}, err
	}
	if activeTasks > 0 {
		_ = rtx.Rollback()
		return ArchiveResult{}, fmt.Errorf("%w: finish active delegated tasks before archiving this session", domain.ErrConflict)
	}

	runs, err = many[domain.Run](rtx, `SELECT json_remove(CAST(data AS TEXT),'$.Input') FROM runs WHERE thread_id=? ORDER BY ordinal ASC`, threadID)
	if err != nil {
		_ = rtx.Rollback()
		return ArchiveResult{}, err
	}
	backfillRunTimings(rtx, runs)

	hotRows, err := many[domain.Entry](rtx, "SELECT data FROM timeline WHERE thread_id=? ORDER BY seq ASC", threadID)
	if err != nil {
		_ = rtx.Rollback()
		return ArchiveResult{}, err
	}
	chunkRows, err := loadAllThreadChunks(rtx, threadID)
	if err != nil {
		_ = rtx.Rollback()
		return ArchiveResult{}, err
	}
	_ = rtx.Rollback()

	entries = mergeSortedEntries(chunkRows, hotRows)

	seenAtt := make(map[string]struct{})
	for _, e := range entries {
		for _, att := range e.Attachments {
			if p := strings.TrimSpace(att.Path); p != "" {
				if _, ok := seenAtt[p]; !ok {
					seenAtt[p] = struct{}{}
					attachmentPaths = append(attachmentPaths, p)
				}
			}
		}
	}

	summary := strings.TrimSpace(opts.HandoffSummary)
	if summary == "" {
		summary = BuildArchiveHandoffSummary(thread, entries)
	}

	nativeSessions := make(map[string]string)
	for rt, sid := range thread.RuntimeSessions {
		if strings.TrimSpace(rt) != "" && strings.TrimSpace(sid) != "" {
			nativeSessions[strings.ToLower(strings.TrimSpace(rt))] = strings.TrimSpace(sid)
		}
	}
	if strings.TrimSpace(thread.Runtime) != "" && strings.TrimSpace(thread.ProviderID) != "" {
		nativeSessions[strings.ToLower(strings.TrimSpace(thread.Runtime))] = strings.TrimSpace(thread.ProviderID)
	}

	now := time.Now().UTC()
	manifest := ArchiveManifest{
		Version:         int(karcVersion),
		ThreadID:        threadID,
		Mode:            mode,
		ArchivedAt:      now,
		Thread:          thread,
		Runs:            runs,
		HandoffSummary:  summary,
		AttachmentPaths: attachmentPaths,
		NativeSessions:  nativeSessions,
	}

	// Write & fsync .karc file atomically before touching SQLite.
	index, archiveBytes, archiveDigest, err := writeKarcFile(destPath, manifest, entries, compacted)
	if err != nil {
		return ArchiveResult{}, fmt.Errorf("write archive: %w", err)
	}

	// Phase 2: Commit archival state transition in a single atomic SQLite transaction.
	var res ArchiveResult
	err = s.write(ctx, func(tx *sql.Tx) error {
		cur, err := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", threadID)
		if err != nil {
			return err
		}
		if cur.Archived || cur.StorageTier == domain.StorageTierArchived {
			return fmt.Errorf("%w: session is already archived", domain.ErrConflict)
		}
		if cur.Epoch != thread.Epoch {
			return fmt.Errorf("%w: session ran while its archive was being prepared", domain.ErrConflict)
		}
		var busy int
		if err := tx.QueryRow(`SELECT COUNT(*) FROM runs WHERE thread_id=? AND state IN ('queued','dispatching','running','cancelling','needs_reconcile')`, threadID).Scan(&busy); err != nil {
			return err
		}
		if busy > 0 {
			return fmt.Errorf("%w: run queued while archiving", domain.ErrConflict)
		}

		// Record any native sessions bound since Phase 1 too.
		if strings.TrimSpace(cur.Runtime) != "" && strings.TrimSpace(cur.ProviderID) != "" {
			nativeSessions[strings.ToLower(strings.TrimSpace(cur.Runtime))] = strings.TrimSpace(cur.ProviderID)
		}
		for rt, sid := range cur.RuntimeSessions {
			if strings.TrimSpace(rt) != "" && strings.TrimSpace(sid) != "" {
				nativeSessions[strings.ToLower(strings.TrimSpace(rt))] = strings.TrimSpace(sid)
			}
		}

		cur.Archived = true
		cur.StorageTier = domain.StorageTierArchived
		cur.ArchivedAt = now
		cur.ArchiveMode = mode
		cur.ArchiveBytes = archiveBytes
		cur.HandoffSummary = summary
		cur.NativeEvicted = true
		cur.ProviderID = ""
		cur.RuntimeSessions = nil
		cur.RuntimeSessionSeqs = nil
		cur.PendingHandoffFrom = ""

		if err := saveThread(tx, cur); err != nil {
			return err
		}
		if _, err := tx.Exec(`UPDATE threads SET archive_digest=? WHERE id=?`, archiveDigest, cur.ID); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM timeline WHERE thread_id=?", cur.ID); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM timeline_chunks WHERE thread_id=?", cur.ID); err != nil {
			return err
		}

		// Prune unpinned intermediate non-task snapshot artifacts belonging to this thread.
		prunedArts, err := pruneThreadNonTaskSnapshotArtifactsTx(tx, cur.ID)
		if err != nil {
			return err
		}

		if _, err := event(tx, "ThreadConfigChanged", "host", cur.ID, "", cur.Epoch); err != nil {
			return err
		}
		res = ArchiveResult{
			Thread:                cur,
			ArchivePath:           destPath,
			ArchiveDigest:         archiveDigest,
			ArchiveBytes:          archiveBytes,
			OriginalRawBytes:      index.TotalRawBytes,
			EntryCount:            index.TotalEntries,
			FrameCount:            len(index.Frames),
			EvictedNativeSessions: nativeSessions,
			PrunedArtifacts:       prunedArts,
		}
		return nil
	})
	if err != nil {
		_ = os.Remove(destPath)
		return ArchiveResult{}, err
	}
	s.archives.Evict(threadID)
	return res, nil
}

func (s *Store) lockArchiveFile(ctx context.Context, threadID string) (func(), error) {
	value, ok := s.archiveFiles.Load(threadID)
	if !ok {
		value, _ = s.archiveFiles.LoadOrStore(threadID, make(chan struct{}, 1))
	}
	gate := value.(chan struct{})
	select {
	case gate <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		<-gate
		return nil, err
	}
	return func() { <-gate }, nil
}

func pruneThreadNonTaskSnapshotArtifactsTx(tx *sql.Tx, threadID string) (int64, error) {
	rows, err := tx.Query(`SELECT a.id, a.run_id FROM artifacts a
		JOIN runs r ON r.id = a.run_id
		WHERE r.thread_id = ?
		  AND json_extract(CAST(a.data AS TEXT),'$.Kind') = 'snapshot'
		  AND COALESCE(json_extract(CAST(r.data AS TEXT),'$.TaskID'), '') = ''
		  AND COALESCE(json_extract(CAST(r.data AS TEXT),'$.Kind'), '') = 'agent'
		  AND NOT EXISTS(SELECT 1 FROM published_artifacts p WHERE p.artifact_id = a.id)
		  AND NOT EXISTS(SELECT 1 FROM tasks tk WHERE json_extract(CAST(tk.data AS TEXT),'$.SnapshotID') = a.id OR json_extract(CAST(tk.data AS TEXT),'$.EvidenceID') = a.id)
		  AND NOT EXISTS(SELECT 1 FROM reviews rv WHERE json_extract(CAST(rv.data AS TEXT),'$.SnapshotID') = a.id OR json_extract(CAST(rv.data AS TEXT),'$.EvidenceID') = a.id OR json_extract(CAST(rv.data AS TEXT),'$.ArtifactID') = a.id)`,
		threadID)
	if err != nil {
		return 0, err
	}
	type pair struct{ aid, rid string }
	var doomed []pair
	for rows.Next() {
		var p pair
		if err := rows.Scan(&p.aid, &p.rid); err != nil {
			_ = rows.Close()
			return 0, err
		}
		doomed = append(doomed, p)
	}
	if err := rows.Close(); err != nil {
		return 0, err
	}
	var count int64
	for _, p := range doomed {
		if _, err := tx.Exec("DELETE FROM artifacts WHERE id=?", p.aid); err != nil {
			return count, err
		}
		if r, err := one[domain.Run](tx, "SELECT data FROM runs WHERE id=?", p.rid); err == nil && r.ArtifactID == p.aid {
			r.ArtifactID = ""
			if err := saveRun(tx, r); err != nil {
				return count, err
			}
		}
		count++
	}
	return count, nil
}

// UnarchiveThread restores an archived session's entries back into SQLite timeline_chunks
// and marks it warm while retaining HandoffSummary so the next turn resumes seamlessly.
func (s *Store) UnarchiveThread(ctx context.Context, threadID string) (domain.Thread, error) {
	path, err := s.ArchivePath(threadID)
	if err != nil {
		return domain.Thread{}, err
	}
	unlock, err := s.lockArchiveFile(ctx, threadID)
	if err != nil {
		return domain.Thread{}, err
	}
	defer unlock()

	var entries []domain.Entry
	var manifest ArchiveManifest
	if _, statErr := os.Stat(path); statErr == nil {
		idx, err := readKarcIndex(path)
		if err != nil {
			return domain.Thread{}, fmt.Errorf("read archive index: %w", err)
		}
		manifest, err = readKarcManifest(path, idx)
		if err != nil {
			return domain.Thread{}, fmt.Errorf("read archive manifest: %w", err)
		}
		entries = make([]domain.Entry, 0, idx.TotalEntries)
		for _, fm := range idx.Frames {
			if err := ctx.Err(); err != nil {
				return domain.Thread{}, err
			}
			frameEntries, ferr := readKarcFrame(path, fm)
			if ferr != nil {
				return domain.Thread{}, fmt.Errorf("read archive frame: %w", ferr)
			}
			entries = append(entries, frameEntries...)
		}
	} else if !errors.Is(statErr, os.ErrNotExist) {
		return domain.Thread{}, statErr
	}

	// Group entries by RunID for warm chunk insertion; keep runless entries (e.g. handoff) in hot timeline.
	type runGroup struct {
		runID   string
		entries []domain.Entry
	}
	var groups []runGroup
	var runless []domain.Entry
	groupIdx := make(map[string]int)
	for _, e := range entries {
		if e.RunID == "" {
			runless = append(runless, e)
			continue
		}
		idx, ok := groupIdx[e.RunID]
		if !ok {
			idx = len(groups)
			groupIdx[e.RunID] = idx
			groups = append(groups, runGroup{runID: e.RunID})
		}
		groups[idx].entries = append(groups[idx].entries, e)
	}

	type preparedChunk struct {
		runID   string
		minSeq  int64
		maxSeq  int64
		count   int
		codec   string
		rawLen  int
		payload []byte
	}
	prepared := make([]preparedChunk, 0, len(groups))
	for _, g := range groups {
		sort.Slice(g.entries, func(i, j int) bool {
			if g.entries[i].Seq != g.entries[j].Seq {
				return g.entries[i].Seq < g.entries[j].Seq
			}
			return g.entries[i].ID < g.entries[j].ID
		})
		raw, err := encodeChunkJSONL(g.entries, true)
		if err != nil {
			return domain.Thread{}, err
		}
		codec := codecZstd
		payload, err := compressFast(raw)
		if err != nil || len(payload) >= len(raw) {
			codec = codecRaw
			payload = raw
		}
		prepared = append(prepared, preparedChunk{
			runID:   g.runID,
			minSeq:  g.entries[0].Seq,
			maxSeq:  g.entries[len(g.entries)-1].Seq,
			count:   len(g.entries),
			codec:   codec,
			rawLen:  len(raw),
			payload: payload,
		})
	}

	var updated domain.Thread
	err = s.write(ctx, func(tx *sql.Tx) error {
		cur, err := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", threadID)
		if err != nil {
			return err
		}
		if !cur.Archived && cur.StorageTier != domain.StorageTierArchived {
			updated = cur
			return nil
		}

		// Rehydrate pre-compressed run chunks without holding the write lock across zstd CPU work.
		for _, ch := range prepared {
			if _, err := tx.Exec(`INSERT INTO timeline_chunks(thread_id,run_id,min_seq,max_seq,entry_count,codec,raw_bytes,payload)
				VALUES(?,?,?,?,?,?,?,?)`,
				cur.ID, ch.runID, ch.minSeq, ch.maxSeq, ch.count, ch.codec, ch.rawLen, ch.payload); err != nil {
				return err
			}
		}
		for _, e := range runless {
			if err := saveEntry(tx, cur.ID, e); err != nil {
				return err
			}
		}

		cur.Archived = false
		cur.StorageTier = domain.StorageTierWarm
		cur.ArchivedAt = time.Time{}
		cur.ArchiveMode = ""
		cur.ArchiveBytes = 0
		cur.LastActiveAt = time.Now().UTC()
		if cur.HandoffSummary == "" && manifest.HandoffSummary != "" {
			cur.HandoffSummary = manifest.HandoffSummary
		}
		if err := saveThread(tx, cur); err != nil {
			return err
		}
		if _, err := tx.Exec(`UPDATE threads SET archive_digest='' WHERE id=?`, cur.ID); err != nil {
			return err
		}
		if _, err := event(tx, "ThreadConfigChanged", "host", cur.ID, "", cur.Epoch); err != nil {
			return err
		}
		updated = cur
		return nil
	})
	if err != nil {
		return domain.Thread{}, err
	}
	s.archives.Evict(threadID)
	_ = os.Remove(path)
	return updated, nil
}

// ListAutoArchiveCandidates returns warm, non-task, non-archived thread IDs whose
// last activity timestamp is older than cutoff (oldest first).
func (s *Store) ListAutoArchiveCandidates(cutoff time.Time, limit int) ([]string, error) {
	if limit <= 0 {
		limit = 4
	}
	cutoffStr := cutoff.UTC().Format(time.RFC3339Nano)
	rows, err := s.rdb.Query(`SELECT t.id FROM threads t
		JOIN projects p ON p.id = t.project_id
		WHERE t.storage_tier = 'warm'
		  AND t.last_active_at <> ''
		  AND t.last_active_at < ?
		  AND COALESCE(json_extract(CAST(t.data AS TEXT),'$.TaskID'), '') = ''
		  AND COALESCE(json_extract(CAST(t.data AS TEXT),'$.Role'), '') = ''
		  AND NOT EXISTS(SELECT 1 FROM runs r WHERE r.thread_id = t.id AND r.state IN ('dispatching','running','cancelling','needs_reconcile'))
		  AND NOT EXISTS(SELECT 1 FROM tasks tk WHERE (tk.source_thread_id=t.id OR tk.target_thread_id=t.id OR tk.worker_thread_id=t.id) AND json_extract(CAST(tk.data AS TEXT),'$.State') IN ('queued','running','verifying','reviewing','needs_reconcile'))
		ORDER BY t.last_active_at ASC
		LIMIT ?`, cutoffStr, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

// CleanupStaleArchiveTemps removes orphaned .karc-*.tmp files left behind by interrupted archival writes.
func (s *Store) CleanupStaleArchiveTemps() {
	dir := filepath.Join(s.dir, "archives")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, ent := range entries {
		if !ent.IsDir() && strings.HasPrefix(ent.Name(), ".karc-") && strings.HasSuffix(ent.Name(), ".tmp") {
			_ = os.Remove(filepath.Join(dir, ent.Name()))
		}
	}
}
