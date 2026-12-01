package workspace

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"kephal/internal/domain"
)

const (
	// Full-content inspection caps for pre-turn dirty/untracked files. Files beyond
	// these caps are NEVER dropped from TurnBaseline.Dirty; they are recorded with
	// lightweight Lstat metadata (Size + ModTime) so DiffTurn still excludes untouched
	// pre-existing files without unbounded RAM/IO.
	turnBaselineMaxFullFiles      = 512
	turnBaselineMaxTotalBytes     = 16 << 20 // 16 MiB RAM cap for pre-turn dirty text snapshots
	turnBaselineMaxReadBytes      = 32 << 20 // 32 MiB I/O cap for pre-turn hashing/reading
	turnBaselineFullInspectBudget = 1500 * time.Millisecond
	turnBaselineRacyWindow        = 2 * time.Second
	turnLineCountMaxFileBytes     = 4 << 20 // 4 MiB streaming cap for line counting / hashing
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
	Worktree    string
	HasGit      bool
	HeadCommit  string
	CapturedAt  time.Time
	ReflogCount int
	Dirty       map[string]turnBaselineFile
}

type turnBaselineFile struct {
	Status      string
	Digest      string
	Text        string
	Lines       int
	Size        int64
	ModTimeNano int64
	StatValid   bool
	StatOnly    bool // true when only Lstat metadata was captured (content/hash/lines not read)
	Binary      bool
	Missing     bool
	Capped      bool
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
	capturedAt := time.Now()
	trackedRaw, err := git(ctx, dir, "diff", "--relative", "--name-status", "-z", "--no-renames", "--no-ext-diff", head, "--")
	if err != nil {
		return TurnBaseline{Worktree: dir}
	}
	untrackedRaw, err := git(ctx, dir, "ls-files", "--others", "--exclude-standard", "-z")
	if err != nil {
		return TurnBaseline{Worktree: dir}
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return TurnBaseline{Worktree: dir}
	}
	defer root.Close()

	base := TurnBaseline{
		Worktree:    dir,
		HasGit:      true,
		HeadCommit:  head,
		CapturedAt:  capturedAt,
		ReflogCount: gitReflogCount(ctx, dir),
		Dirty:       make(map[string]turnBaselineFile),
	}

	inspectStart := time.Now()
	var (
		fullInspected int
		totalBytes    int
		totalRead     int64
	)
	record := func(rel, status string) {
		if !visible(rel) {
			return
		}
		if _, exists := base.Dirty[rel]; exists {
			return
		}
		if status == "D" {
			base.Dirty[rel] = turnBaselineFile{Status: "D", Missing: true}
			return
		}
		name, st, ok := statWorktreeFile(root, rel)
		if !ok {
			base.Dirty[rel] = turnBaselineFile{Status: status, Missing: true}
			return
		}
		canFullInspect := fullInspected < turnBaselineMaxFullFiles &&
			totalRead < turnBaselineMaxReadBytes &&
			time.Since(inspectStart) < turnBaselineFullInspectBudget &&
			ctx.Err() == nil
		if !canFullInspect {
			base.Dirty[rel] = turnBaselineFile{
				Status:      status,
				Size:        st.Size(),
				ModTimeNano: st.ModTime().UnixNano(),
				StatValid:   true,
				StatOnly:    true,
				Capped:      true,
			}
			return
		}
		info, readBytes, ok := inspectOpenedWorktreeFile(root, name, st, totalBytes < turnBaselineMaxTotalBytes)
		if !ok {
			base.Dirty[rel] = turnBaselineFile{Status: status, Missing: true}
			return
		}
		info.Status = status
		fullInspected++
		totalRead += readBytes
		if !info.Capped {
			totalBytes += len(info.Text)
		}
		base.Dirty[rel] = info
	}

	// Prioritize tracked dirty files before untracked files so iterative edits on
	// tracked files retain full pre-turn text snapshots for exact incremental diffs.
	items := bytes.Split(bytes.TrimSuffix(trackedRaw, []byte{0}), []byte{0})
	for i := 0; i+1 < len(items); i += 2 {
		record(filepath.ToSlash(string(items[i+1])), string(items[i]))
	}
	for _, name := range bytes.Split(untrackedRaw, []byte{0}) {
		if p := filepath.ToSlash(string(name)); p != "" {
			record(p, "?")
		}
	}
	return base
}

// DiffTurn computes the exact set of files and line stats changed since CaptureTurnBaseline.
func DiffTurn(ctx context.Context, base TurnBaseline) (domain.TurnChanges, error) {
	if !base.HasGit || base.Worktree == "" || base.HeadCommit == "" {
		return domain.TurnChanges{}, nil
	}

	diffBase, headShifted := resolveTurnDiffBase(ctx, base)

	trackedStatus := make(map[string]string)
	if raw, err := git(ctx, base.Worktree, "diff", "--relative", "--name-status", "-z", "--no-renames", "--no-ext-diff", diffBase, "--"); err == nil {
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
	if nsRaw, err := git(ctx, base.Worktree, "diff", "--relative", "--numstat", "-z", "--no-renames", "--no-ext-diff", diffBase, "--"); err == nil {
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
	} else {
		return domain.TurnChanges{}, err
	}

	root, err := os.OpenRoot(base.Worktree)
	if err != nil {
		return domain.TurnChanges{}, err
	}
	defer root.Close()

	seen := make(map[string]struct{}, len(base.Dirty)+len(trackedStatus)+len(untracked))
	if !headShifted {
		for p := range base.Dirty {
			seen[p] = struct{}{}
		}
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
				added, bin := countUntrackedFileLinesInRoot(root, p)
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

		name, curSt, statOK := statWorktreeFile(root, p)
		if !statOK {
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
		if !prev.Missing && prev.StatValid &&
			curSt.Size() == prev.Size &&
			curSt.ModTime().UnixNano() == prev.ModTimeNano {
			if prev.StatOnly || isNonRacyModTime(prev.ModTimeNano, base.CapturedAt) {
				// Unchanged since turn start -> skip without reading bytes.
				continue
			}
		}

		cur, _, ok := inspectOpenedWorktreeFile(root, name, curSt, !prev.Capped)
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
		if !prev.Missing && !prev.StatOnly && cur.Digest != "" && cur.Digest == prev.Digest {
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
		} else if !prev.StatOnly {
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

// FilterTurnChanges returns a copy of tc keeping only files accepted by keep,
// recomputing total Added and Removed line counts from the retained files.
func FilterTurnChanges(tc domain.TurnChanges, keep func(path string) bool) domain.TurnChanges {
	if len(tc.Files) == 0 || keep == nil {
		return tc
	}
	var out domain.TurnChanges
	for _, f := range tc.Files {
		if !keep(f.Path) {
			continue
		}
		out.Files = append(out.Files, f)
		out.Added += f.Added
		out.Removed += f.Removed
	}
	return out
}

func gitReflogCount(ctx context.Context, dir string) int {
	raw, err := git(ctx, dir, "rev-list", "-g", "--count", "HEAD")
	if err != nil {
		return 0
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || n < 0 {
		return 0
	}
	return n
}

func isAuthoredTurnCommitReflog(subject string) bool {
	low := strings.ToLower(strings.TrimSpace(subject))
	return low == "commit" ||
		strings.HasPrefix(low, "commit:") ||
		strings.HasPrefix(low, "commit (initial)") ||
		strings.HasPrefix(low, "commit (amend)")
}

// resolveTurnDiffBase determines the commit to diff the post-turn working tree against.
// Normally this is base.HeadCommit (including any local commits authored during the turn).
// If HEAD moved during the turn via a non-commit history operation (such as git pull,
// git merge --ff-only, git rebase, git reset, or git checkout), we advance the diff base
// to the latest synced commit so upstream/branch-wide changes are never miscounted as
// edits made during this turn.
func resolveTurnDiffBase(ctx context.Context, base TurnBaseline) (string, bool) {
	afterRaw, err := git(ctx, base.Worktree, "rev-parse", "--verify", "HEAD^{commit}")
	if err != nil {
		return base.HeadCommit, false
	}
	afterHead := strings.TrimSpace(string(afterRaw))
	if afterHead == "" || afterHead == base.HeadCommit {
		return base.HeadCommit, false
	}

	afterCount := gitReflogCount(ctx, base.Worktree)
	limit := 64
	delta := 0
	if base.ReflogCount > 0 && afterCount > base.ReflogCount {
		delta = afterCount - base.ReflogCount
		limit = min(delta+1, 128)
	}
	if raw, err := git(ctx, base.Worktree, "log", "-g", "--format=%H%x00%gs", "-n", strconv.Itoa(limit), "HEAD"); err == nil {
		lines := bytes.Split(bytes.TrimSpace(raw), []byte{'\n'})
		parsed := 0
		for i, line := range lines {
			line = bytes.TrimSuffix(line, []byte{'\r'})
			if len(line) == 0 {
				continue
			}
			parts := bytes.SplitN(line, []byte{0}, 2)
			if len(parts) != 2 {
				continue
			}
			parsed++
			hash := strings.TrimSpace(string(parts[0]))
			subj := string(parts[1])
			if delta > 0 && i >= delta {
				return base.HeadCommit, false
			}
			if i > 0 && hash == base.HeadCommit {
				return base.HeadCommit, false
			}
			if !isAuthoredTurnCommitReflog(subj) {
				if hash != "" && hash != base.HeadCommit {
					return hash, true
				}
				return base.HeadCommit, false
			}
		}
		if parsed > 0 {
			return base.HeadCommit, false
		}
	}

	// Fallback when reflog is unavailable: if base.HeadCommit is no longer an ancestor
	// of HEAD (branch switch / reset), diff against afterHead; otherwise skip commits
	// committed strictly before this turn started.
	if _, err := git(ctx, base.Worktree, "merge-base", "--is-ancestor", base.HeadCommit, afterHead); err != nil {
		return afterHead, true
	}
	if !base.CapturedAt.IsZero() {
		if raw, err := git(ctx, base.Worktree, "rev-list", "--format=%H%x00%ct", base.HeadCommit+".."+afterHead); err == nil {
			cutoff := base.CapturedAt.Unix() - 1
			for _, line := range bytes.Split(raw, []byte{'\n'}) {
				parts := bytes.SplitN(bytes.TrimSpace(line), []byte{0}, 2)
				if len(parts) != 2 {
					continue
				}
				ts, err := strconv.ParseInt(strings.TrimSpace(string(parts[1])), 10, 64)
				if err == nil && ts < cutoff {
					if h := strings.TrimSpace(string(parts[0])); h != "" {
						return h, true
					}
				}
			}
		}
	}
	return base.HeadCommit, false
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

func isNonRacyModTime(modTimeNano int64, capturedAt time.Time) bool {
	if modTimeNano == 0 || capturedAt.IsZero() {
		return false
	}
	return capturedAt.UnixNano()-modTimeNano >= int64(turnBaselineRacyWindow)
}

func countUntrackedFileLines(dir, rel string) (int, bool) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return 0, false
	}
	defer root.Close()
	return countUntrackedFileLinesInRoot(root, rel)
}

func countUntrackedFileLinesInRoot(root *os.Root, rel string) (int, bool) {
	name, st, ok := statWorktreeFile(root, rel)
	if !ok {
		return 0, false
	}
	info, _, ok := inspectOpenedWorktreeFile(root, name, st, false)
	if !ok {
		return 0, false
	}
	if info.Binary {
		return 0, true
	}
	return info.Lines, false
}

func statWorktreeFile(root *os.Root, rel string) (string, fs.FileInfo, bool) {
	name, err := fileName(rel)
	if err != nil {
		return "", nil, false
	}
	st, err := root.Lstat(name)
	if err != nil || !st.Mode().IsRegular() {
		return "", nil, false
	}
	return name, st, true
}

func inspectOpenedWorktreeFile(root *os.Root, name string, st fs.FileInfo, captureText bool) (turnBaselineFile, int64, bool) {
	f, err := root.Open(name)
	if err != nil {
		return turnBaselineFile{}, 0, false
	}
	defer f.Close()

	if st.Size() <= MaxFile {
		raw, err := io.ReadAll(io.LimitReader(f, MaxFile+1))
		if err != nil {
			return turnBaselineFile{}, 0, false
		}
		bin := isBinary(raw)
		res := turnBaselineFile{
			Digest:      domain.Digest(raw),
			Size:        st.Size(),
			ModTimeNano: st.ModTime().UnixNano(),
			StatValid:   true,
			Binary:      bin,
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
		return res, int64(len(raw)), true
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
			return turnBaselineFile{}, total, false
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
		Digest:      hex.EncodeToString(h.Sum(nil)) + ":" + strconv.FormatInt(st.Size(), 10),
		Lines:       lines,
		Size:        st.Size(),
		ModTimeNano: st.ModTime().UnixNano(),
		StatValid:   true,
		Binary:      bin,
		Capped:      true,
	}, total, true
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
