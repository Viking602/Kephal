package store

import (
	"bytes"
	"database/sql"
	"errors"
	"sort"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// stripEntryForStorage removes fields that are 100% reconstructable from Text
// so persisted timeline JSON does not duplicate OutputHead/OutputTail.
// In-flight tool entries keep their live ring buffers until settled.
func stripEntryForStorage(e domain.Entry, force bool) domain.Entry {
	if e.Kind != "tool" {
		return e
	}
	if !force && (e.Status == "inProgress" || e.Status == "running") {
		return e
	}
	e.OutputTail = ""
	if e.OutputBytes <= len(e.Text) {
		e.OutputHead = ""
	}
	return e
}

// hydrateEntry reconstructs omitted OutputHead/OutputTail slices on read so callers
// and UI folding logic see the exact same Entry shape as before compression.
func hydrateEntry(e domain.Entry) domain.Entry {
	if e.Kind != "tool" || e.Text == "" {
		return e
	}
	if e.OutputTail != "" && (e.OutputHead != "" || e.OutputLines <= outputRingLines*2) {
		return e
	}
	norm := strings.ReplaceAll(e.Text, "\r\n", "\n")
	trimmed := strings.TrimSuffix(norm, "\n")
	if trimmed == "" {
		return e
	}
	lines := e.OutputLines
	if lines <= 0 {
		lines = strings.Count(trimmed, "\n") + 1
		e.OutputLines = lines
	}
	if e.OutputBytes <= 0 {
		e.OutputBytes = len(e.Text)
	}
	if lines > outputRingLines*2 || e.OutputBytes > MaxEntryText || len(e.Text) > MaxEntryText {
		if e.OutputHead == "" {
			e.OutputHead = limitedRing(takeFirstLines(trimmed, outputRingLines), false, outputRingBytes)
		}
		if e.OutputTail == "" {
			e.OutputTail = limitedRing(takeLastLines(trimmed, outputRingLines), true, outputRingBytes)
		}
	} else if e.OutputTail == "" {
		e.OutputTail = limitedRing(takeLastLines(trimmed, 12), true, 4096)
	}
	return e
}

func hydrateEntries(entries []domain.Entry) []domain.Entry {
	for i := range entries {
		if entries[i].Kind == "tool" {
			entries[i] = hydrateEntry(entries[i])
		}
	}
	return entries
}

// encodeChunkJSONL encodes a sequence of timeline entries into newline-delimited JSON.
func encodeChunkJSONL(entries []domain.Entry, forceStrip bool) ([]byte, error) {
	var buf bytes.Buffer
	for i, e := range entries {
		if i > 0 {
			buf.WriteByte('\n')
		}
		b, err := json.Marshal(stripEntryForStorage(e, forceStrip))
		if err != nil {
			return nil, err
		}
		buf.Write(b)
	}
	return buf.Bytes(), nil
}

// decodeChunkPayload decompresses a stored chunk payload and parses its JSONL entries.
func decodeChunkPayload(codec string, payload []byte) ([]domain.Entry, error) {
	raw := payload
	if codec == codecZstd {
		var err error
		raw, err = decompressZstd(payload)
		if err != nil {
			return nil, err
		}
	}
	return decodeJSONLEntries(raw)
}

func decodeJSONLEntries(raw []byte) ([]domain.Entry, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	lines := bytes.Split(raw, []byte{'\n'})
	out := make([]domain.Entry, 0, len(lines))
	for _, line := range lines {
		line = bytes.TrimSpace(line)
		if len(line) == 0 {
			continue
		}
		var e domain.Entry
		if err := json.Unmarshal(line, &e); err != nil {
			return nil, err
		}
		out = append(out, hydrateEntry(e))
	}
	return out, nil
}

type timelineChunkRow struct {
	ID         int64
	ThreadID   string
	RunID      string
	MinSeq     int64
	MaxSeq     int64
	EntryCount int
	Codec      string
	RawBytes   int
	Payload    []byte
}

// packRunIntoChunkTx freezes all settled timeline entries belonging to (threadID, runID)
// into a single zstd-compressed row in timeline_chunks and removes the hot rows from timeline.
func packRunIntoChunkTx(tx *sql.Tx, threadID, runID string) (entriesPacked int, rawBytes, storedBytes int64, err error) {
	if threadID == "" || runID == "" {
		return 0, 0, 0, nil
	}
	rows, err := tx.Query(`SELECT id, seq, data FROM timeline
		WHERE thread_id=? AND coalesce(run_id, json_extract(CAST(data AS TEXT),'$.RunID'))=?
		ORDER BY seq ASC`, threadID, runID)
	if err != nil {
		return 0, 0, 0, err
	}
	var ids []string
	var entries []domain.Entry
	for rows.Next() {
		var id string
		var seq int64
		var b []byte
		if err := rows.Scan(&id, &seq, &b); err != nil {
			_ = rows.Close()
			return 0, 0, 0, err
		}
		var e domain.Entry
		if err := json.Unmarshal(b, &e); err != nil {
			_ = rows.Close()
			return 0, 0, 0, err
		}
		if e.Seq == 0 {
			e.Seq = seq
		}
		ids = append(ids, id)
		entries = append(entries, e)
	}
	if err := rows.Close(); err != nil {
		return 0, 0, 0, err
	}
	if err := rows.Err(); err != nil {
		return 0, 0, 0, err
	}
	if len(entries) == 0 {
		return 0, 0, 0, nil
	}

	// Merge with any existing chunk for this same run (e.g., if a late update ever happened).
	existing, err := loadRunChunkRows(tx, threadID, runID)
	if err != nil {
		return 0, 0, 0, err
	}
	if len(existing) > 0 {
		byID := make(map[string]domain.Entry, len(entries)+16)
		for _, ch := range existing {
			prev, derr := decodeChunkPayload(ch.Codec, ch.Payload)
			if derr != nil {
				return 0, 0, 0, derr
			}
			for _, e := range prev {
				byID[e.ID] = e
			}
		}
		for _, e := range entries {
			byID[e.ID] = e
		}
		merged := make([]domain.Entry, 0, len(byID))
		for _, e := range byID {
			merged = append(merged, e)
		}
		sort.Slice(merged, func(i, j int) bool {
			if merged[i].Seq != merged[j].Seq {
				return merged[i].Seq < merged[j].Seq
			}
			return merged[i].ID < merged[j].ID
		})
		entries = merged
		if _, err := tx.Exec("DELETE FROM timeline_chunks WHERE thread_id=? AND run_id=?", threadID, runID); err != nil {
			return 0, 0, 0, err
		}
	}

	raw, err := encodeChunkJSONL(entries, true)
	if err != nil {
		return 0, 0, 0, err
	}
	codec := codecZstd
	payload, err := compressFast(raw)
	if err != nil || len(payload) >= len(raw) {
		codec = codecRaw
		payload = raw
	}
	minSeq, maxSeq := entries[0].Seq, entries[len(entries)-1].Seq
	if _, err := tx.Exec(`INSERT INTO timeline_chunks(thread_id,run_id,min_seq,max_seq,entry_count,codec,raw_bytes,payload)
		VALUES(?,?,?,?,?,?,?,?)`,
		threadID, runID, minSeq, maxSeq, len(entries), codec, len(raw), payload); err != nil {
		return 0, 0, 0, err
	}
	for _, id := range ids {
		if _, err := tx.Exec("DELETE FROM timeline WHERE id=?", id); err != nil {
			return 0, 0, 0, err
		}
	}
	return len(entries), int64(len(raw)), int64(len(payload)), nil
}

// compactLegacyRunsTx packs up to maxRuns settled legacy runs still living uncompressed
// in timeline into timeline_chunks.
func compactLegacyRunsTx(tx *sql.Tx, maxRuns int) (compactedRuns, compactedEntries int, rawTotal, storedTotal int64, err error) {
	if maxRuns <= 0 {
		maxRuns = 32
	}
	rows, err := tx.Query(`SELECT DISTINCT tl.thread_id, coalesce(tl.run_id, json_extract(CAST(tl.data AS TEXT),'$.RunID')) AS rid
		FROM timeline tl
		JOIN runs r ON r.id = coalesce(tl.run_id, json_extract(CAST(tl.data AS TEXT),'$.RunID'))
		WHERE r.state IN ('completed','failed','interrupted','cancelled')
		  AND coalesce(tl.run_id, json_extract(CAST(tl.data AS TEXT),'$.RunID')) <> ''
		LIMIT ?`, maxRuns)
	if err != nil {
		return 0, 0, 0, 0, err
	}
	type pair struct{ tid, rid string }
	var targets []pair
	for rows.Next() {
		var p pair
		if err := rows.Scan(&p.tid, &p.rid); err != nil {
			_ = rows.Close()
			return 0, 0, 0, 0, err
		}
		targets = append(targets, p)
	}
	if err := rows.Close(); err != nil {
		return 0, 0, 0, 0, err
	}
	for _, p := range targets {
		n, rawB, stB, perr := packRunIntoChunkTx(tx, p.tid, p.rid)
		if perr != nil {
			return compactedRuns, compactedEntries, rawTotal, storedTotal, perr
		}
		if n > 0 {
			compactedRuns++
			compactedEntries += n
			rawTotal += rawB
			storedTotal += stB
		}
	}
	return compactedRuns, compactedEntries, rawTotal, storedTotal, nil
}

func loadRunChunkRows(q reader, threadID, runID string) ([]timelineChunkRow, error) {
	var (
		rows *sql.Rows
		err  error
	)
	if threadID != "" {
		rows, err = q.Query(`SELECT id, thread_id, run_id, min_seq, max_seq, entry_count, codec, raw_bytes, payload
			FROM timeline_chunks WHERE thread_id=? AND run_id=? ORDER BY min_seq ASC`, threadID, runID)
	} else {
		rows, err = q.Query(`SELECT id, thread_id, run_id, min_seq, max_seq, entry_count, codec, raw_bytes, payload
			FROM timeline_chunks WHERE run_id=? ORDER BY min_seq ASC`, runID)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []timelineChunkRow
	for rows.Next() {
		var ch timelineChunkRow
		if err := rows.Scan(&ch.ID, &ch.ThreadID, &ch.RunID, &ch.MinSeq, &ch.MaxSeq, &ch.EntryCount, &ch.Codec, &ch.RawBytes, &ch.Payload); err != nil {
			return nil, err
		}
		out = append(out, ch)
	}
	return out, rows.Err()
}

type rawChunkBlob struct {
	codec   string
	payload []byte
}

func scanRawChunks(rows *sql.Rows) ([]rawChunkBlob, error) {
	defer rows.Close()
	var blobs []rawChunkBlob
	for rows.Next() {
		var codec string
		var payload []byte
		if err := rows.Scan(&codec, &payload); err != nil {
			return nil, err
		}
		blobs = append(blobs, rawChunkBlob{codec: codec, payload: append([]byte(nil), payload...)})
	}
	return blobs, rows.Err()
}

func loadAllThreadChunks(q reader, threadID string) ([]domain.Entry, error) {
	rows, err := q.Query(`SELECT codec, payload FROM timeline_chunks WHERE thread_id=? ORDER BY min_seq ASC`, threadID)
	if err != nil {
		return nil, err
	}
	blobs, err := scanRawChunks(rows)
	if err != nil {
		return nil, err
	}
	var out []domain.Entry
	for _, b := range blobs {
		decoded, derr := decodeChunkPayload(b.codec, b.payload)
		if derr != nil {
			return nil, derr
		}
		out = append(out, decoded...)
	}
	return out, nil
}

func loadThreadChunksAfterSeq(q reader, threadID string, afterSeq int64) ([]domain.Entry, error) {
	rows, err := q.Query(`SELECT codec, payload FROM timeline_chunks
		WHERE thread_id=? AND max_seq>? ORDER BY min_seq ASC`, threadID, afterSeq)
	if err != nil {
		return nil, err
	}
	blobs, err := scanRawChunks(rows)
	if err != nil {
		return nil, err
	}
	var out []domain.Entry
	for _, b := range blobs {
		decoded, derr := decodeChunkPayload(b.codec, b.payload)
		if derr != nil {
			return nil, derr
		}
		for _, e := range decoded {
			if e.Seq > afterSeq {
				out = append(out, e)
			}
		}
	}
	return out, nil
}

// loadThreadChunksBeforeSeq reads compressed warm chunks newest-first until at least
// wantCount entries with seq < before have been collected (plus whether older chunks remain).
func loadThreadChunksBeforeSeq(q reader, threadID string, before int64, wantCount int) (entries []domain.Entry, hasOlderChunks bool, err error) {
	rows, err := q.Query(`SELECT min_seq, codec, payload FROM timeline_chunks
		WHERE thread_id=? AND min_seq<? ORDER BY max_seq DESC`, threadID, before)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()

	var chunks [][]domain.Entry
	collected := 0
	for rows.Next() {
		if collected >= wantCount {
			hasOlderChunks = true
			break
		}
		var minSeq int64
		var codec string
		var payload []byte
		if err := rows.Scan(&minSeq, &codec, &payload); err != nil {
			return nil, false, err
		}
		decoded, derr := decodeChunkPayload(codec, payload)
		if derr != nil {
			return nil, false, derr
		}
		filtered := decoded[:0]
		for _, e := range decoded {
			if e.Seq < before {
				filtered = append(filtered, e)
			}
		}
		if len(filtered) > 0 {
			chunks = append(chunks, filtered)
			collected += len(filtered)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, false, err
	}
	// Reverse chunks so entries are ascending by seq.
	out := make([]domain.Entry, 0, collected)
	for i := len(chunks) - 1; i >= 0; i-- {
		out = append(out, chunks[i]...)
	}
	return out, hasOlderChunks, nil
}

func mergeSortedEntries(a, b []domain.Entry) []domain.Entry {
	if len(a) == 0 {
		return hydrateEntries(b)
	}
	if len(b) == 0 {
		return hydrateEntries(a)
	}
	byID := make(map[string]domain.Entry, len(a)+len(b))
	for _, e := range a {
		byID[e.ID] = e
	}
	for _, e := range b {
		byID[e.ID] = e
	}
	merged := make([]domain.Entry, 0, len(byID))
	for _, e := range byID {
		merged = append(merged, hydrateEntry(e))
	}
	sort.Slice(merged, func(i, j int) bool {
		if merged[i].Seq != merged[j].Seq {
			return merged[i].Seq < merged[j].Seq
		}
		return merged[i].ID < merged[j].ID
	})
	return merged
}

func isConvKind(kind string) bool {
	switch kind {
	case "input", "steer", "assistant", "tool", "task", "result":
		return true
	default:
		return false
	}
}

func isHandoffUnsyncKind(kind string) bool {
	switch kind {
	case "input", "steer", "assistant", "task":
		return true
	default:
		return false
	}
}

// threadConvStatsTx computes maxConvSeq and unsynced handoff entry count across hot timeline
// and warm timeline_chunks without requiring callers to know about chunking.
func threadConvStatsTx(q reader, threadID string, afterSeq int64) (maxConvSeq int64, unsyncedCount int, err error) {
	if err := q.QueryRow(`SELECT COALESCE(MAX(seq),0) FROM timeline
		WHERE thread_id=? AND json_extract(CAST(data AS TEXT),'$.Kind') IN ('input','steer','assistant','tool','task','result')`,
		threadID).Scan(&maxConvSeq); err != nil {
		return 0, 0, err
	}
	if err := q.QueryRow(`SELECT COUNT(*) FROM timeline
		WHERE thread_id=? AND seq>? AND json_extract(CAST(data AS TEXT),'$.Kind') IN ('input','steer','assistant','task')`,
		threadID, afterSeq).Scan(&unsyncedCount); err != nil {
		return 0, 0, err
	}

	var maxChunkSeq int64
	if err := q.QueryRow(`SELECT COALESCE(MAX(max_seq),0) FROM timeline_chunks WHERE thread_id=?`, threadID).Scan(&maxChunkSeq); err != nil {
		return 0, 0, err
	}
	if maxChunkSeq > maxConvSeq || maxChunkSeq > afterSeq {
		// Only inspect chunks whose max_seq could advance maxConvSeq or contribute unsynced entries.
		rows, err := q.Query(`SELECT codec, payload FROM timeline_chunks
			WHERE thread_id=? AND (max_seq>? OR max_seq>?) ORDER BY min_seq ASC`,
			threadID, afterSeq, maxConvSeq)
		if err != nil {
			return 0, 0, err
		}
		blobs, err := scanRawChunks(rows)
		if err != nil {
			return 0, 0, err
		}
		for _, b := range blobs {
			entries, derr := decodeChunkPayload(b.codec, b.payload)
			if derr != nil {
				return 0, 0, derr
			}
			for _, e := range entries {
				if isConvKind(e.Kind) && e.Seq > maxConvSeq {
					maxConvSeq = e.Seq
				}
				if e.Seq > afterSeq && isHandoffUnsyncKind(e.Kind) {
					unsyncedCount++
				}
			}
		}
	}
	return maxConvSeq, unsyncedCount, nil
}

// lookupEntryInChunksTx locates a single entry ID inside timeline_chunks, fast-pathing
// via the "<runID>/<localID>" ID convention before falling back to thread scan.
func lookupEntryInChunksTx(q reader, threadID, entryID string) (domain.Entry, error) {
	if idx := strings.IndexByte(entryID, '/'); idx > 0 {
		runID := entryID[:idx]
		chunks, err := loadRunChunkRows(q, threadID, runID)
		if err != nil {
			return domain.Entry{}, err
		}
		for _, ch := range chunks {
			entries, derr := decodeChunkPayload(ch.Codec, ch.Payload)
			if derr != nil {
				return domain.Entry{}, derr
			}
			for _, e := range entries {
				if e.ID == entryID {
					return e, nil
				}
			}
		}
	}
	if threadID != "" {
		entries, err := loadAllThreadChunks(q, threadID)
		if err != nil {
			return domain.Entry{}, err
		}
		for _, e := range entries {
			if e.ID == entryID {
				return e, nil
			}
		}
	}
	return domain.Entry{}, domain.ErrNotFound
}

func hasOlderTimelineTx(q reader, threadID string, seq int64) (bool, error) {
	var older int
	err := q.QueryRow(`SELECT 1 FROM timeline WHERE thread_id=? AND seq<? LIMIT 1`, threadID, seq).Scan(&older)
	if err == nil {
		return true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	err = q.QueryRow(`SELECT 1 FROM timeline_chunks WHERE thread_id=? AND min_seq<? LIMIT 1`, threadID, seq).Scan(&older)
	if err == nil {
		return true, nil
	}
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return false, err
}
