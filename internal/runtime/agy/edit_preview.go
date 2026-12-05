package agy

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"kephal/internal/domain"
)

func isWriteTool(name string) bool {
	return name == "write_file" || name == "write_to_file"
}

// TimelineWritePreview keeps write arguments valid when the journal would
// otherwise cut the JSON inside Content, before the Path field.
func TimelineWritePreview(name, text string, limit int) string {
	if len(text) <= limit || limit <= 64 || !isWriteTool(name) {
		return text
	}
	dec := json.NewDecoder(strings.NewReader(text))
	var args map[string]json.RawMessage
	if dec.Decode(&args) != nil || dec.InputOffset() <= int64(limit-64) {
		return text
	}
	for _, key := range []string{"Content", "CodeContent", "content", "codeContent"} {
		var content string
		if json.Unmarshal(args[key], &content) != nil || content == "" {
			continue
		}
		lineCount := strings.Count(content, "\n")
		if !strings.HasSuffix(content, "\n") {
			lineCount++
		}
		args[domain.WritePreviewLinesKey], _ = json.Marshal(lineCount)
		// The UI shows at most 400 lines of diff. Bound a single long line too.
		size := min(len(content), limit/2)
		if lines := strings.SplitN(content[:size], "\n", 401); len(lines) == 401 {
			size -= len(lines[400])
		}
		for size > 0 {
			for size < len(content) && !utf8.RuneStart(content[size]) {
				size--
			}
			args[key], _ = json.Marshal(content[:size])
			header, err := json.Marshal(args)
			if err != nil {
				return text
			}
			if len(header) <= limit-64 {
				tail := text[dec.InputOffset():]
				if len(tail) > limit-len(header) {
					end := limit - len(header) - len(domain.TruncatedOutputSuffix)
					for !utf8.RuneStart(tail[end]) {
						end--
					}
					tail = tail[:end] + domain.TruncatedOutputSuffix
				}
				return string(header) + tail
			}
			size /= 2
		}
	}
	return text
}

// LegacyWritePrefix is the exact retained part of a write whose argument
// object was cut. A completed argument object followed by clipped output
// already contains its path and needs no transcript lookup.
func LegacyWritePrefix(e domain.Entry) string {
	if e.Kind != "tool" || !isWriteTool(e.Title) {
		return ""
	}
	prefix, cut := strings.CutSuffix(e.Text, domain.TruncatedOutputSuffix)
	if !cut || !strings.HasPrefix(prefix, "{") {
		return ""
	}
	if strings.Contains(prefix, "\n") || strings.HasSuffix(strings.TrimSpace(prefix), "}") {
		var args json.RawMessage
		if json.NewDecoder(strings.NewReader(prefix)).Decode(&args) == nil {
			return ""
		}
	}
	return prefix
}

// RecoverWritePreviews matches the entire retained argument prefix within
// this Agy conversation. Two different matching calls leave the name unknown.
func RecoverWritePreviews(ctx context.Context, dataDir, session string, entries []domain.Entry, limit int) map[string]string {
	if !filepath.IsLocal(session) || strings.ContainsAny(session, `/\`) || session == "." {
		return nil
	}
	root := filepath.Join(dataDir, "runtime-profiles", "agy", "state", "brain")
	logPath := transcriptPathInRoot(root, session)
	if logPath == "" {
		logPath = resolveAGYTranscriptPath(session)
	}
	f, err := os.Open(logPath)
	if err != nil {
		return nil
	}
	defer f.Close()
	prefixes := make([]string, len(entries))
	for i, e := range entries {
		prefixes[i] = LegacyWritePrefix(e)
	}
	recovered := make(map[string]string)
	reader := bufio.NewReader(f)
	for ctx.Err() == nil {
		line, readErr := reader.ReadBytes('\n')
		matchWriteRecord(line, entries, prefixes, recovered, limit)
		if readErr != nil {
			if readErr != io.EOF {
				return nil
			}
			return recovered
		}
	}
	return nil
}

func matchWriteRecord(line []byte, entries []domain.Entry, prefixes []string, recovered map[string]string, limit int) {
	if !bytes.Contains(line, []byte(`"tool_calls"`)) {
		return
	}
	var rec agyTranscriptRecord
	if json.Unmarshal(line, &rec) != nil || rec.Type != "PLANNER_RESPONSE" {
		return
	}
	for _, call := range rec.ToolCalls {
		if !isWriteTool(call.Name) {
			continue
		}
		args := normalizeAGYTranscriptArgs(call.Args)
		var fields map[string]json.RawMessage
		if json.Unmarshal(args, &fields) != nil || extractAGYArgsPath(args) == "" {
			continue
		}
		// ACP emits compact, sorted, HTML-escaped argument objects.
		// Stream-json can retain the transcript's original ordering.
		encoded, err := json.Marshal(fields)
		if err != nil {
			continue
		}
		var compact bytes.Buffer
		if json.Compact(&compact, args) != nil {
			continue
		}
		raw, canonical := compact.String(), string(encoded)
		for i, e := range entries {
			prefix := prefixes[i]
			if call.Name != e.Title || prefix == "" {
				continue
			}
			if !strings.HasPrefix(canonical, prefix) && !strings.HasPrefix(raw, prefix) {
				continue
			}
			preview := TimelineWritePreview(call.Name, canonical, limit)
			if prev, seen := recovered[e.ID]; len(preview) > limit || (seen && prev != preview) {
				recovered[e.ID] = ""
			} else {
				recovered[e.ID] = preview
			}
		}
	}
}
