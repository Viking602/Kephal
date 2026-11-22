package workspace

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"akivli/internal/domain"
)

const (
	turnBaselineMaxFiles      = 600
	turnBaselineMaxTotalBytes = 16 << 20 // 16 MiB RAM cap for pre-turn dirty text snapshots
	turnLineCountMaxFileBytes = 4 << 20  // 4 MiB streaming cap for line counting / hashing
)

type gitNumstat struct {
	added   int
	removed int
	binary  bool
}

// TurnBaseline captures pre-turn Git state (read-only; never mutates .git/) so
// DiffTurn can compute the exact files and +added/-removed line counts modified
// during a single agent turn, even in already-dirty local workspaces or multi-turn worktrees.
type TurnBaseline struct {
	Worktree   string
	HasGit     bool
	HeadCommit string
	Dirty      map[string]turnBaselineFile
}

type turnBaselineFile struct {
	Status  string
	Digest  string
	Text    string
	Lines   int
	Binary  bool
	Missing bool
	Capped  bool
}

// CaptureTurnBaseline snapshots HEAD and any already-dirty/untracked files before a run starts.
func CaptureTurnBaseline(ctx context.Context, dir string) TurnBaseline {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return TurnBaseline{}
	}
	headRaw, err := git(ctx, dir, "rev-parse", "--verify", "HEAD^{commit}")
	if err != nil {
		return TurnBaseline{Worktree: dir}
	}
	head := strings.TrimSpace(string(headRaw))
	if head == "" {
		return TurnBaseline{Worktree: dir}
	}
	base := TurnBaseline{
		Worktree:   dir,
		HasGit:     true,
		HeadCommit: head,
		Dirty:      make(map[string]turnBaselineFile),
	}

	var totalBytes int
	record := func(rel, status string) {
		if !visible(rel) || len(base.Dirty) >= turnBaselineMaxFiles {
			return
		}
		if status == "D" {
			base.Dirty[rel] = turnBaselineFile{Status: "D", Missing: true}
			return
		}
		info, ok := inspectWorktreeFile(dir, rel, totalBytes < turnBaselineMaxTotalBytes)
		if !ok {
			base.Dirty[rel] = turnBaselineFile{Status: status, Missing: true}
			return
		}
		info.Status = status
		if !info.Capped {
			totalBytes += len(info.Text)
		}
		base.Dirty[rel] = info
	}

	if raw, err := git(ctx, dir, "diff", "--relative", "--name-status", "-z", "--no-renames", "--no-ext-diff", head, "--"); err == nil {
		items := bytes.Split(bytes.TrimSuffix(raw, []byte{0}), []byte{0})
		for i := 0; i+1 < len(items); i += 2 {
			record(filepath.ToSlash(string(items[i+1])), string(items[i]))
		}
	}
	if raw, err := git(ctx, dir, "ls-files", "--others", "--exclude-standard", "-z"); err == nil {
		for _, name := range bytes.Split(raw, []byte{0}) {
			if p := filepath.ToSlash(string(name)); p != "" {
				record(p, "?")
			}
		}
	}
	return base
}

// DiffTurn computes the exact set of files and line stats changed since CaptureTurnBaseline.
func DiffTurn(ctx context.Context, base TurnBaseline) (domain.TurnChanges, error) {
	if !base.HasGit || base.Worktree == "" || base.HeadCommit == "" {
		return domain.TurnChanges{}, nil
	}

	trackedStatus := make(map[string]string)
	if raw, err := git(ctx, base.Worktree, "diff", "--relative", "--name-status", "-z", "--no-renames", "--no-ext-diff", base.HeadCommit, "--"); err == nil {
		items := bytes.Split(bytes.TrimSuffix(raw, []byte{0}), []byte{0})
		for i := 0; i+1 < len(items); i += 2 {
			p := filepath.ToSlash(string(items[i+1]))
			if visible(p) {
				trackedStatus[p] = string(items[i])
			}
		}
	} else {
		return domain.TurnChanges{}, err
	}

	var numstats map[string]gitNumstat
	if nsRaw, err := git(ctx, base.Worktree, "diff", "--relative", "--numstat", "-z", "--no-renames", "--no-ext-diff", base.HeadCommit, "--"); err == nil {
		numstats = parseGitNumstatZ(nsRaw)
	}

	untracked := make(map[string]struct{})
	if raw, err := git(ctx, base.Worktree, "ls-files", "--others", "--exclude-standard", "-z"); err == nil {
		for _, name := range bytes.Split(raw, []byte{0}) {
			p := filepath.ToSlash(string(name))
			if visible(p) {
				untracked[p] = struct{}{}
			}
		}
	}

	seen := make(map[string]struct{}, len(base.Dirty)+len(trackedStatus)+len(untracked))
	for p := range base.Dirty {
		seen[p] = struct{}{}
	}
	for p := range trackedStatus {
		seen[p] = struct{}{}
	}
	for p := range untracked {
		seen[p] = struct{}{}
	}

	paths := make([]string, 0, len(seen))
	for p := range seen {
		paths = append(paths, p)
	}
	slices.SortFunc(paths, func(a, b string) int {
		if c := strings.Compare(strings.ToLower(a), strings.ToLower(b)); c != 0 {
			return c
		}
		return strings.Compare(a, b)
	})

	var out domain.TurnChanges
	for _, p := range paths {
		prev, wasDirty := base.Dirty[p]
		afterSt, inTracked := trackedStatus[p]
		_, inUntracked := untracked[p]

		if !wasDirty {
			if inTracked {
				ns := numstats[p]
				st := normalizeChangeStatus(afterSt)
				out.Files = append(out.Files, domain.ChangedFile{
					Path:    p,
					Status:  st,
					Added:   ns.added,
					Removed: ns.removed,
					Binary:  ns.binary,
				})
				out.Added += ns.added
				out.Removed += ns.removed
				continue
			}
			if inUntracked {
				added, bin := countUntrackedFileLines(base.Worktree, p)
				out.Files = append(out.Files, domain.ChangedFile{
					Path:   p,
					Status: "A",
					Added:  added,
					Binary: bin,
				})
				out.Added += added
			}
			continue
		}

		// File was already dirty/untracked at turn start.
		deletedNow := afterSt == "D" || (prev.Status == "?" && !inTracked && !inUntracked)
		if deletedNow {
			if prev.Missing {
				// Already deleted before turn started -> unchanged.
				continue
			}
			out.Files = append(out.Files, domain.ChangedFile{
				Path:    p,
				Status:  "D",
				Removed: prev.Lines,
				Binary:  prev.Binary,
			})
			out.Removed += prev.Lines
			continue
		}

		cur, ok := inspectWorktreeFile(base.Worktree, p, !prev.Capped)
		if !ok {
			if prev.Missing {
				continue
			}
			out.Files = append(out.Files, domain.ChangedFile{
				Path:    p,
				Status:  "D",
				Removed: prev.Lines,
				Binary:  prev.Binary,
			})
			out.Removed += prev.Lines
			continue
		}
		if !prev.Missing && cur.Digest != "" && cur.Digest == prev.Digest {
			// Exact same file bytes as turn start -> not touched during this turn.
			continue
		}

		// File changed during this turn!
		st := "M"
		if prev.Missing {
			st = "A"
		} else if afterSt != "" {
			st = normalizeChangeStatus(afterSt)
		} else if inUntracked {
			st = "A"
		}
		if prev.Missing {
			added := cur.Lines
			if cur.Binary {
				added = 0
			}
			out.Files = append(out.Files, domain.ChangedFile{
				Path:   p,
				Status: st,
				Added:  added,
				Binary: cur.Binary,
			})
			out.Added += added
			continue
		}
		if prev.Binary || cur.Binary {
			out.Files = append(out.Files, domain.ChangedFile{
				Path:   p,
				Status: st,
				Binary: true,
			})
			continue
		}
		var added, removed int
		if !prev.Capped && !cur.Capped {
			added, removed = diffLineCounts(prev.Text, cur.Text)
		} else {
			if cur.Lines > prev.Lines {
				added = cur.Lines - prev.Lines
			} else if prev.Lines > cur.Lines {
				removed = prev.Lines - cur.Lines
			}
		}
		out.Files = append(out.Files, domain.ChangedFile{
			Path:    p,
			Status:  st,
			Added:   added,
			Removed: removed,
		})
		out.Added += added
		out.Removed += removed
	}

	return out, nil
}

func normalizeChangeStatus(st string) string {
	st = strings.TrimSpace(st)
	if st == "" {
		return "M"
	}
	if st == "?" || st == "??" {
		return "A"
	}
	if len(st) > 1 {
		return st[:1]
	}
	return st
}

func parseGitNumstatZ(raw []byte) map[string]gitNumstat {
	out := make(map[string]gitNumstat)
	for _, rec := range bytes.Split(raw, []byte{0}) {
		if len(rec) == 0 {
			continue
		}
		parts := bytes.SplitN(rec, []byte{'\t'}, 3)
		if len(parts) != 3 {
			continue
		}
		p := filepath.ToSlash(string(parts[2]))
		if p == "" {
			continue
		}
		aStr, rStr := string(parts[0]), string(parts[1])
		if aStr == "-" || rStr == "-" {
			out[p] = gitNumstat{binary: true}
			continue
		}
		a, _ := strconv.Atoi(aStr)
		r, _ := strconv.Atoi(rStr)
		out[p] = gitNumstat{added: a, removed: r}
	}
	return out
}

func countUntrackedFileLines(dir, rel string) (int, bool) {
	info, ok := inspectWorktreeFile(dir, rel, false)
	if !ok {
		return 0, false
	}
	if info.Binary {
		return 0, true
	}
	return info.Lines, false
}

func inspectWorktreeFile(dir, rel string, captureText bool) (turnBaselineFile, bool) {
	name, err := fileName(rel)
	if err != nil {
		return turnBaselineFile{}, false
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return turnBaselineFile{}, false
	}
	defer root.Close()
	st, err := root.Lstat(name)
	if err != nil || !st.Mode().IsRegular() {
		return turnBaselineFile{}, false
	}
	f, err := root.Open(name)
	if err != nil {
		return turnBaselineFile{}, false
	}
	defer f.Close()

	if st.Size() <= MaxFile {
		raw, err := io.ReadAll(io.LimitReader(f, MaxFile+1))
		if err != nil {
			return turnBaselineFile{}, false
		}
		bin := isBinary(raw)
		res := turnBaselineFile{
			Digest: domain.Digest(raw),
			Binary: bin,
		}
		if !bin {
			txt := string(raw)
			res.Lines = countTextLines(txt)
			if captureText {
				res.Text = txt
			} else {
				res.Capped = true
			}
		}
		return res, true
	}

	// Larger file: stream hash + binary/line count up to turnLineCountMaxFileBytes without holding full text.
	h := sha256.New()
	limited := io.LimitReader(f, turnLineCountMaxFileBytes)
	buf := make([]byte, 32*1024)
	var (
		total    int64
		newlines int
		lastByte byte
		bin      bool
	)
	for {
		n, rerr := limited.Read(buf)
		if n > 0 {
			chunk := buf[:n]
			_, _ = h.Write(chunk)
			if !bin && bytes.IndexByte(chunk, 0) != -1 {
				bin = true
			}
			newlines += bytes.Count(chunk, []byte{'\n'})
			lastByte = chunk[n-1]
			total += int64(n)
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			return turnBaselineFile{}, false
		}
	}
	lines := newlines
	if total > 0 && lastByte != '\n' {
		lines++
	}
	if bin {
		lines = 0
	}
	return turnBaselineFile{
		Digest: hex.EncodeToString(h.Sum(nil)) + ":" + strconv.FormatInt(st.Size(), 10),
		Lines:  lines,
		Binary: bin,
		Capped: true,
	}, true
}

func countTextLines(s string) int {
	if s == "" {
		return 0
	}
	n := strings.Count(s, "\n")
	if !strings.HasSuffix(s, "\n") {
		n++
	}
	return n
}

func splitDiffLines(s string) []string {
	if s == "" {
		return nil
	}
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.TrimSuffix(s, "\n")
	if s == "" {
		return []string{""}
	}
	return strings.Split(s, "\n")
}

// diffLineCounts computes added and removed line counts between before and after text.
func diffLineCounts(before, after string) (added, removed int) {
	a := splitDiffLines(before)
	b := splitDiffLines(after)
	for len(a) > 0 && len(b) > 0 && a[0] == b[0] {
		a = a[1:]
		b = b[1:]
	}
	for len(a) > 0 && len(b) > 0 && a[len(a)-1] == b[len(b)-1] {
		a = a[:len(a)-1]
		b = b[:len(b)-1]
	}
	if len(a) == 0 {
		return len(b), 0
	}
	if len(b) == 0 {
		return 0, len(a)
	}
	if len(a)*len(b) <= 1_000_000 {
		prev := make([]int, len(b)+1)
		curr := make([]int, len(b)+1)
		for i := 1; i <= len(a); i++ {
			for j := 1; j <= len(b); j++ {
				if a[i-1] == b[j-1] {
					curr[j] = prev[j-1] + 1
				} else if prev[j] >= curr[j-1] {
					curr[j] = prev[j]
				} else {
					curr[j] = curr[j-1]
				}
			}
			prev, curr = curr, prev
		}
		lcs := prev[len(b)]
		return len(b) - lcs, len(a) - lcs
	}
	// Fast multiset fallback for huge middle diffs.
	counts := make(map[string]int, len(a))
	for _, line := range a {
		counts[line]++
	}
	common := 0
	for _, line := range b {
		if counts[line] > 0 {
			counts[line]--
			common++
		}
	}
	return len(b) - common, len(a) - common
}
