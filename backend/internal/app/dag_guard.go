package app

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"

	"kephal/internal/tern"
)

const dagGuardMaxBackupBytes = 8 << 20 // 8 MiB per backed-up protected file

type dagOverlapTracker struct {
	mu                  sync.Mutex
	writable            bool
	rwPaths             []string
	hadConcurrentWriter bool
	concurrentRWPaths   []string
}

func (t *dagOverlapTracker) recordConcurrentWriter(rwPaths []string) {
	if t == nil {
		return
	}
	t.mu.Lock()
	t.hadConcurrentWriter = true
	for _, p := range rwPaths {
		if !slices.Contains(t.concurrentRWPaths, p) {
			t.concurrentRWPaths = append(t.concurrentRWPaths, p)
		}
	}
	t.mu.Unlock()
}

func (t *dagOverlapTracker) snapshot() (bool, []string) {
	if t == nil {
		return false, nil
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.hadConcurrentWriter, slices.Clone(t.concurrentRWPaths)
}

func (c *dagRunController) beginOverlapTracking(key string, rn tern.ResolvedNode) *dagOverlapTracker {
	rwPaths := tern.NodeRWPaths(rn)
	writable := rn.IsWritable() && len(rwPaths) > 0
	tr := &dagOverlapTracker{
		writable: writable,
		rwPaths:  rwPaths,
	}
	c.overlapMu.Lock()
	if c.activeTrackers == nil {
		c.activeTrackers = make(map[string]*dagOverlapTracker)
	}
	for _, other := range c.activeTrackers {
		if other.writable {
			tr.recordConcurrentWriter(other.rwPaths)
		}
		if writable {
			other.recordConcurrentWriter(rwPaths)
		}
	}
	c.activeTrackers[key] = tr
	c.overlapMu.Unlock()
	return tr
}

func (c *dagRunController) endOverlapTracking(key string) {
	c.overlapMu.Lock()
	delete(c.activeTrackers, key)
	c.overlapMu.Unlock()
}

type dagFileSnapshot struct {
	Mode      fs.FileMode
	SHA256    string
	HasBackup bool
	Content   []byte
}

type dagROSnapshot struct {
	Protected []string
	OwnRW     []string
	Files     map[string]dagFileSnapshot
	GitStatus string
}

func protectedMountPaths(rn tern.ResolvedNode) []string {
	var out []string
	for _, m := range rn.Sandbox.Mounts {
		acc := strings.ToLower(strings.TrimSpace(m.Access))
		if acc == "ro" || acc == "deny" {
			p := tern.NormalizeMountPath(m.Path)
			if !slices.Contains(out, p) {
				out = append(out, p)
			}
		}
	}
	if len(out) == 0 && strings.EqualFold(strings.TrimSpace(rn.Sandbox.Mode), "readonly") {
		out = []string{"."}
	}
	return out
}

func pathMatchesAnyMount(relPath string, mounts []string) bool {
	rel := tern.NormalizeMountPath(relPath)
	for _, m := range mounts {
		m = tern.NormalizeMountPath(m)
		if m == "." || rel == m || strings.HasPrefix(rel, m+"/") {
			return true
		}
	}
	return false
}

// isProtectedFilePath checks whether relPath falls under protected (ro/deny)
// mounts and is NOT overridden by a more specific rw mount on the same node.
func isProtectedFilePath(relPath string, protected, ownRW []string) bool {
	rel := tern.NormalizeMountPath(relPath)
	if rel == ".git" || strings.HasPrefix(rel, ".git/") ||
		rel == ".kephal/runs" || strings.HasPrefix(rel, ".kephal/runs/") ||
		rel == ".kephal/.gitignore" {
		return false
	}
	protLen := longestMatchingMountLen(rel, protected)
	if protLen < 0 {
		return false
	}
	rwLen := longestMatchingMountLen(rel, ownRW)
	if rwLen > protLen {
		return false
	}
	return true
}

func longestMatchingMountLen(rel string, mounts []string) int {
	best := -1
	for _, m := range mounts {
		m = tern.NormalizeMountPath(m)
		if m == "." {
			if best < 0 {
				best = 0
			}
		} else if rel == m || strings.HasPrefix(rel, m+"/") {
			if len(m) > best {
				best = len(m)
			}
		}
	}
	return best
}

func captureDAGROSnapshot(cwd string, rn tern.ResolvedNode) (*dagROSnapshot, error) {
	if strings.TrimSpace(cwd) == "" {
		return nil, nil
	}
	protected := protectedMountPaths(rn)
	if len(protected) == 0 {
		return nil, nil
	}
	ownRW := tern.NodeRWPaths(rn)
	files, err := scanProtectedFiles(cwd, protected, ownRW, true)
	if err != nil {
		return nil, err
	}
	snap := &dagROSnapshot{
		Protected: protected,
		OwnRW:     ownRW,
		Files:     files,
		GitStatus: readGitPorcelain(cwd),
	}
	return snap, nil
}

func scanProtectedFiles(cwd string, protected, ownRW []string, backupContent bool) (map[string]dagFileSnapshot, error) {
	absCwd, err := filepath.Abs(cwd)
	if err != nil {
		return nil, err
	}
	files := make(map[string]dagFileSnapshot)
	for _, mount := range protected {
		root := absCwd
		if mount != "." {
			root = filepath.Join(absCwd, filepath.FromSlash(mount))
		}
		info, serr := os.Stat(root)
		if serr != nil {
			if os.IsNotExist(serr) {
				continue
			}
			continue
		}
		if !info.IsDir() {
			rel, rerr := filepath.Rel(absCwd, root)
			if rerr == nil {
				relSlash := tern.NormalizeMountPath(filepath.ToSlash(rel))
				if isProtectedFilePath(relSlash, protected, ownRW) {
					if fsSnap, ok := readFileSnap(root, info.Mode(), backupContent); ok {
						files[relSlash] = fsSnap
					}
				}
			}
			continue
		}
		_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return nil
			}
			rel, rerr := filepath.Rel(absCwd, p)
			if rerr != nil {
				return nil
			}
			relSlash := filepath.ToSlash(rel)
			if d.IsDir() {
				if relSlash == ".git" || relSlash == ".kephal/runs" {
					return filepath.SkipDir
				}
				return nil
			}
			if d.Type()&os.ModeSymlink != 0 {
				return nil
			}
			norm := tern.NormalizeMountPath(relSlash)
			if !isProtectedFilePath(norm, protected, ownRW) {
				return nil
			}
			fi, ferr := d.Info()
			if ferr != nil {
				return nil
			}
			if fsSnap, ok := readFileSnap(p, fi.Mode(), backupContent); ok {
				files[norm] = fsSnap
			}
			return nil
		})
	}
	return files, nil
}

func readFileSnap(fullPath string, mode fs.FileMode, backupContent bool) (dagFileSnapshot, bool) {
	data, err := os.ReadFile(fullPath)
	if err != nil {
		return dagFileSnapshot{}, false
	}
	sum := sha256.Sum256(data)
	snap := dagFileSnapshot{
		Mode:   mode.Perm(),
		SHA256: hex.EncodeToString(sum[:]),
	}
	if backupContent && len(data) <= dagGuardMaxBackupBytes {
		snap.HasBackup = true
		snap.Content = data
	}
	return snap, true
}

func readGitPorcelain(cwd string) string {
	cmd := exec.Command("git", "status", "--porcelain")
	cmd.Dir = cwd
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return string(out)
}

type dagViolationEntry struct {
	Path    string
	Kind    string // "added", "modified", "deleted", "observed"
	Reason  string
	Before  []byte
	After   []byte
	HadPre  bool
	PreMode fs.FileMode
}

// checkAndRemediateDAGViolations evaluates Design 6.3's 3-step violation order,
// backs up violating changes to violation.patch and quarantine/, restores ONLY
// violating paths, and returns a retryable error when violations occurred.
func checkAndRemediateDAGViolations(
	cwd string,
	attemptDir string,
	rn tern.ResolvedNode,
	pre *dagROSnapshot,
	observedWrites []string,
	hadConcurrentWriter bool,
	concurrentRWPaths []string,
) error {
	if pre == nil || strings.TrimSpace(cwd) == "" {
		return nil
	}
	postFiles, err := scanProtectedFiles(cwd, pre.Protected, pre.OwnRW, true)
	if err != nil {
		return nil
	}

	violMap := make(map[string]dagViolationEntry)

	// Step 1: observed direct edit tool paths targeting ro/deny mounts.
	observedSet := make(map[string]bool)
	for _, raw := range observedWrites {
		p := tern.NormalizeMountPath(raw)
		if !isProtectedFilePath(p, pre.Protected, pre.OwnRW) {
			continue
		}
		observedSet[p] = true
		preEntry, hadPre := pre.Files[p]
		postEntry, hadPost := postFiles[p]
		kind := "observed"
		switch {
		case !hadPre && hadPost:
			kind = "added"
		case hadPre && !hadPost:
			kind = "deleted"
		case hadPre && hadPost && preEntry.SHA256 != postEntry.SHA256:
			kind = "modified"
		}
		violMap[p] = dagViolationEntry{
			Path:    p,
			Kind:    kind,
			Reason:  "observed edit targeted protected ro/deny path",
			Before:  preEntry.Content,
			After:   postEntry.Content,
			HadPre:  hadPre && preEntry.HasBackup,
			PreMode: preEntry.Mode,
		}
	}

	// Collect all changed protected paths (added, deleted, modified).
	allPaths := make(map[string]struct{}, len(pre.Files)+len(postFiles))
	for p := range pre.Files {
		allPaths[p] = struct{}{}
	}
	for p := range postFiles {
		allPaths[p] = struct{}{}
	}

	for p := range allPaths {
		if _, already := violMap[p]; already {
			continue
		}
		preEntry, hadPre := pre.Files[p]
		postEntry, hadPost := postFiles[p]
		if hadPre && hadPost && preEntry.SHA256 == postEntry.SHA256 {
			continue
		}
		// Step 3: when overlapping writable sibling ran concurrently, changes inside
		// the sibling's rw mount (and not directly observed on this node) belong to sibling.
		if hadConcurrentWriter && !observedSet[p] && pathMatchesAnyMount(p, concurrentRWPaths) {
			continue
		}
		kind := "modified"
		switch {
		case !hadPre && hadPost:
			kind = "added"
		case hadPre && !hadPost:
			kind = "deleted"
		}
		violMap[p] = dagViolationEntry{
			Path:    p,
			Kind:    kind,
			Reason:  "protected ro/deny path modified during node execution",
			Before:  preEntry.Content,
			After:   postEntry.Content,
			HadPre:  hadPre && preEntry.HasBackup,
			PreMode: preEntry.Mode,
		}
	}

	if len(violMap) == 0 {
		return nil
	}

	paths := make([]string, 0, len(violMap))
	for p := range violMap {
		paths = append(paths, p)
	}
	sort.Strings(paths)

	// 1. Write violation.patch before touching workspace files.
	if attemptDir != "" {
		_ = os.MkdirAll(attemptDir, 0o700)
		var patch bytes.Buffer
		fmt.Fprintf(&patch, "# Sandbox Violation Report for node %s\n", rn.ID)
		for _, p := range paths {
			v := violMap[p]
			fmt.Fprintf(&patch, "--- a/%s\n+++ b/%s\n# kind=%s reason=%s\n", p, p, v.Kind, v.Reason)
			if len(v.Before) > 0 {
				for _, line := range strings.Split(string(v.Before), "\n") {
					patch.WriteString("-" + line + "\n")
				}
			}
			if len(v.After) > 0 {
				for _, line := range strings.Split(string(v.After), "\n") {
					patch.WriteString("+" + line + "\n")
				}
			}
		}
		_ = os.WriteFile(filepath.Join(attemptDir, "violation.patch"), patch.Bytes(), 0o600)
	}

	// 2. Restore ONLY violating paths; NEVER remove untracked files without backing up to quarantine/.
	absCwd, _ := filepath.Abs(cwd)
	for _, p := range paths {
		v := violMap[p]
		fullPath := filepath.Join(absCwd, filepath.FromSlash(p))
		switch v.Kind {
		case "added":
			if attemptDir == "" {
				// Never delete an untracked file if we have no quarantine backup path.
				continue
			}
			qPath := filepath.Join(attemptDir, "quarantine", filepath.FromSlash(p))
			if err := os.MkdirAll(filepath.Dir(qPath), 0o700); err != nil {
				continue
			}
			raw, rerr := os.ReadFile(fullPath)
			if rerr != nil {
				continue
			}
			if werr := os.WriteFile(qPath, raw, 0o600); werr != nil {
				continue
			}
			// Backup verified on disk; safe to remove violating untracked file.
			_ = os.Remove(fullPath)
		case "modified", "deleted":
			if !v.HadPre {
				continue
			}
			if err := os.MkdirAll(filepath.Dir(fullPath), 0o755); err != nil {
				continue
			}
			mode := v.PreMode
			if mode == 0 {
				mode = 0o644
			}
			_ = os.WriteFile(fullPath, v.Before, mode)
		}
	}

	return dagNodeRetryableError{
		Err: fmt.Errorf("sandbox violation on node %q: protected paths modified and restored: %s", rn.ID, strings.Join(paths, ", ")),
	}
}
