package workspace

import (
	"context"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"sync"

	"kephal/internal/domain"
)

const (
	// GitRefHead identifies the checked-out HEAD reference (attached or detached).
	GitRefHead = "head"
	// GitRefLocal identifies a local branch under refs/heads/.
	GitRefLocal = "local"
	// GitRefRemote identifies a remote-tracking branch under refs/remotes/.
	GitRefRemote = "remote"
	// GitRefTag identifies a tag under refs/tags/.
	GitRefTag = "tag"
)

// GitRefInfo mirrors IntelliJ git4idea's GitRefManager structured ref classification.
type GitRefInfo struct {
	Name    string `json:"name"`
	Kind    string `json:"kind"` // head | local | remote | tag
	Current bool   `json:"current,omitempty"`
}

// GitCommitInfo summarizes a single commit row in the Git Log graph table.
type GitCommitInfo struct {
	Hash        string       `json:"hash"`
	ShortHash   string       `json:"short_hash"`
	Parents     []string     `json:"parents,omitempty"`
	AuthorName  string       `json:"author_name"`
	AuthorEmail string       `json:"author_email,omitempty"`
	AuthorUnix  int64        `json:"author_unix"`
	Subject     string       `json:"subject"`
	Refs        []GitRefInfo `json:"refs,omitempty"`
	IsHead      bool         `json:"is_head,omitempty"`
}

// GitLogOptions controls which commits are returned by ListLog.
type GitLogOptions struct {
	// Branch scopes history: "" or "--all" shows all branches & tags;
	// "HEAD" shows the current branch; any other value filters to that branch/ref.
	Branch          string `json:"branch,omitempty"`
	Query           string `json:"query,omitempty"`
	FirstParent     bool   `json:"first_parent,omitempty"`
	IncludeBranches bool   `json:"include_branches,omitempty"`
	Limit           int    `json:"limit,omitempty"`
	Skip            int    `json:"skip,omitempty"`
}

// GitLogResult holds a page of commits plus repository metadata (and optional bundled branches/ahead-behind)
// for single-roundtrip loading in the Git Log panel.
type GitLogResult struct {
	Dir           string          `json:"dir"`
	IsGit         bool            `json:"is_git"`
	CurrentBranch string          `json:"current_branch,omitempty"`
	HeadHash      string          `json:"head_hash,omitempty"`
	Detached      bool            `json:"detached,omitempty"`
	Upstream      string          `json:"upstream,omitempty"`
	Ahead         int             `json:"ahead,omitempty"`
	Behind        int             `json:"behind,omitempty"`
	BranchFilter  string          `json:"branch_filter,omitempty"`
	Commits       []GitCommitInfo `json:"commits"`
	HasMore       bool            `json:"has_more,omitempty"`
	Branches      []GitBranchInfo `json:"branches,omitempty"`
}

// GitCommitFile describes a file modified by a specific commit.
type GitCommitFile struct {
	Path    string `json:"path"`
	OldPath string `json:"old_path,omitempty"`
	Status  string `json:"status"` // A | M | D | R | C | T
	Added   int    `json:"added,omitempty"`
	Removed int    `json:"removed,omitempty"`
	Binary  bool   `json:"binary,omitempty"`
}

// GitCommitDetail provides full metadata and changed files for a selected commit,
// matching IntelliJ's CommitDetailsPanel + VcsLogChangesBrowser.
type GitCommitDetail struct {
	Hash          string          `json:"hash"`
	ShortHash     string          `json:"short_hash"`
	Parents       []string        `json:"parents,omitempty"`
	AuthorName    string          `json:"author_name"`
	AuthorEmail   string          `json:"author_email,omitempty"`
	AuthorUnix    int64           `json:"author_unix"`
	CommitterName string          `json:"committer_name,omitempty"`
	CommitterUnix int64           `json:"committer_unix,omitempty"`
	Subject       string          `json:"subject"`
	Body          string          `json:"body,omitempty"`
	Refs          []GitRefInfo    `json:"refs,omitempty"`
	Files         []GitCommitFile `json:"files"`
	TotalAdded    int             `json:"total_added,omitempty"`
	TotalRemoved  int             `json:"total_removed,omitempty"`
}

const (
	defaultGitLogLimit = 120
	maxGitLogLimit     = 500
	gitLogSearchScan   = 2500
)

// ListLog queries structured commit history for dir using streaming --date-order and full ref decorations.
// Branch inventory + HEAD metadata + upstream ahead/behind run concurrently with git log so the
// entire bottom Git Log drawer populates in a single ~15-25ms RPC roundtrip.
func ListLog(ctx context.Context, dir string, opts GitLogOptions) (GitLogResult, error) {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return GitLogResult{}, fmt.Errorf("%w: directory is required", domain.ErrInvalid)
	}
	res := GitLogResult{
		Dir:          dir,
		BranchFilter: strings.TrimSpace(opts.Branch),
	}

	limit := opts.Limit
	if limit <= 0 {
		limit = defaultGitLogLimit
	}
	if limit > maxGitLogLimit {
		limit = maxGitLogLimit
	}
	skip := max(0, opts.Skip)
	query := strings.TrimSpace(opts.Query)
	branch := strings.TrimSpace(opts.Branch)
	if branch != "" && branch != "--all" && branch != "HEAD" && strings.HasPrefix(branch, "-") {
		return res, fmt.Errorf("%w: invalid branch filter %q", domain.ErrInvalid, branch)
	}

	// Build fast streaming git log args (--date-order keeps children before parents while
	// stopping immediately at --max-count instead of walking the entire repo graph like --topo-order).
	logArgs := []string{
		"log",
		"--date-order",
		"--decorate=full",
		"--format=%x1e%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s%x1f%D",
	}
	if opts.FirstParent {
		logArgs = append(logArgs, "--first-parent")
	}
	if query == "" {
		logArgs = append(logArgs,
			fmt.Sprintf("--max-count=%d", limit+1),
			fmt.Sprintf("--skip=%d", skip),
		)
	} else {
		scanLimit := max(gitLogSearchScan, skip+limit+250)
		logArgs = append(logArgs, fmt.Sprintf("--max-count=%d", scanLimit))
	}
	switch {
	case branch == "" || branch == "--all":
		logArgs = append(logArgs, "--branches", "--remotes", "--tags", "HEAD")
	case branch == "HEAD":
		logArgs = append(logArgs, "HEAD")
	default:
		logArgs = append(logArgs, branch)
	}
	logArgs = append(logArgs, "--")

	// Run git log and ref/branch inspection concurrently (typically 15ms wall time total).
	var (
		wg        sync.WaitGroup
		logOut    []byte
		logErr    error
		refOut    []byte
		refErr    error
		wtOut     []byte
		wantRefs  = opts.IncludeBranches || skip == 0
	)

	wg.Add(1)
	go func() {
		defer wg.Done()
		logOut, logErr = git(ctx, dir, logArgs...)
	}()

	if wantRefs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			refOut, refErr = git(ctx, dir, "for-each-ref", "--sort=-committerdate",
				"--format=%(refname)\t%(refname:short)\t%(upstream:short)\t%(upstream:track)\t%(objectname:short)\t%(objectname)\t%(HEAD)",
				"refs/heads", "refs/remotes")
		}()
	}

	if opts.IncludeBranches {
		wg.Add(1)
		go func() {
			defer wg.Done()
			wtOut, _ = git(ctx, dir, "worktree", "list", "--porcelain")
		}()
	}

	wg.Wait()

	// Detect non-Git directories cleanly without surfacing an error toast.
	if isNotGitRepoErr(refErr) || isNotGitRepoErr(logErr) {
		return res, nil
	}
	res.IsGit = true

	// Parse ref inventory, current branch, HEAD hash, and upstream ahead/behind.
	if wantRefs && refErr == nil {
		var otherWT map[string]string
		if opts.IncludeBranches && len(wtOut) > 0 {
			otherWT = parseWorktreePorcelain(wtOut, PathKey(cleanRealPath(dir)))
		}
		branches, curBr, headSHA, upstream, ahead, behind := parseLogRefInventory(string(refOut), otherWT)
		if opts.IncludeBranches {
			res.Branches = branches
		}
		if curBr != "" {
			res.CurrentBranch = curBr
			res.HeadHash = headSHA
			res.Upstream = upstream
			res.Ahead = ahead
			res.Behind = behind
		}
	}

	// If HEAD wasn't attached to a local branch in for-each-ref (detached HEAD or unborn repo),
	// inspect HEAD with a single rev-parse fallback.
	if res.HeadHash == "" {
		if headOut, err := git(ctx, dir, "rev-parse", "HEAD", "--abbrev-ref", "HEAD"); err == nil {
			lines := strings.Split(strings.TrimRight(string(headOut), "\r\n"), "\n")
			if len(lines) >= 2 {
				sha := strings.TrimSpace(lines[0])
				abbr := strings.TrimSpace(lines[1])
				res.HeadHash = sha
				if abbr == "HEAD" {
					res.Detached = true
					if len(sha) >= 7 {
						res.CurrentBranch = sha[:7]
					}
				} else if abbr != "" {
					res.CurrentBranch = abbr
				}
			}
		} else if symRef, symErr := git(ctx, dir, "symbolic-ref", "--short", "HEAD"); symErr == nil {
			res.CurrentBranch = strings.TrimSpace(string(symRef))
		}
	}

	if logErr != nil {
		// Unborn repository ("does not have any commits yet" / "ambiguous argument 'HEAD'")
		// returns IsGit=true with an empty commit list cleanly.
		low := strings.ToLower(logErr.Error())
		if strings.Contains(low, "does not have any commits yet") ||
			(strings.Contains(low, "ambiguous argument 'head'") && res.HeadHash == "") ||
			(strings.Contains(low, "unknown revision") && res.HeadHash == "") {
			return res, nil
		}
		// If --all included HEAD on an unborn branch with remote refs, retry without HEAD.
		if (branch == "" || branch == "--all") && res.HeadHash == "" {
			retryArgs := make([]string, 0, len(logArgs))
			for _, a := range logArgs {
				if a != "HEAD" {
					retryArgs = append(retryArgs, a)
				}
			}
			if retryOut, retryErr := git(ctx, dir, retryArgs...); retryErr == nil {
				logOut = retryOut
				logErr = nil
			} else {
				return res, nil
			}
		}
		if logErr != nil {
			return res, logErr
		}
	}

	parsed := parseGitLogRecords(string(logOut), res.HeadHash)
	if res.HeadHash == "" {
		for _, cm := range parsed {
			if cm.IsHead {
				res.HeadHash = cm.Hash
				break
			}
		}
	}
	if query != "" {
		q := strings.ToLower(query)
		filtered := make([]GitCommitInfo, 0, min(len(parsed), limit+1))
		for _, cm := range parsed {
			if commitMatchesQuery(cm, q) {
				filtered = append(filtered, cm)
			}
		}
		if skip >= len(filtered) {
			res.Commits = nil
			return res, nil
		}
		filtered = filtered[skip:]
		if len(filtered) > limit {
			res.HasMore = true
			filtered = filtered[:limit]
		}
		res.Commits = filtered
		return res, nil
	}

	if len(parsed) > limit {
		res.HasMore = true
		parsed = parsed[:limit]
	}
	res.Commits = parsed
	return res, nil
}

func isNotGitRepoErr(err error) bool {
	if err == nil {
		return false
	}
	low := strings.ToLower(err.Error())
	return strings.Contains(low, "not a git repository")
}

func parseWorktreePorcelain(out []byte, curDirKey string) map[string]string {
	res := make(map[string]string)
	var wtPath string
	for _, rawLine := range strings.Split(string(out), "\n") {
		line := strings.TrimSpace(rawLine)
		switch {
		case strings.HasPrefix(line, "worktree "):
			wtPath = strings.TrimSpace(strings.TrimPrefix(line, "worktree "))
		case strings.HasPrefix(line, "branch refs/heads/"):
			br := strings.TrimSpace(strings.TrimPrefix(line, "branch refs/heads/"))
			if br != "" && wtPath != "" && PathKey(cleanRealPath(wtPath)) != curDirKey {
				res[br] = wtPath
			}
		case line == "":
			wtPath = ""
		}
	}
	return res
}

func parseUpstreamTrack(track string) (ahead, behind int) {
	track = strings.TrimSpace(strings.Trim(track, "[]"))
	if track == "" || track == "gone" {
		return 0, 0
	}
	for _, part := range strings.Split(track, ",") {
		p := strings.TrimSpace(part)
		if strings.HasPrefix(p, "ahead ") {
			ahead, _ = strconv.Atoi(strings.TrimSpace(strings.TrimPrefix(p, "ahead ")))
		} else if strings.HasPrefix(p, "behind ") {
			behind, _ = strconv.Atoi(strings.TrimSpace(strings.TrimPrefix(p, "behind ")))
		}
	}
	return ahead, behind
}

func parseLogRefInventory(out string, otherWorktree map[string]string) (
	branches []GitBranchInfo,
	curBranch, headSHA, upstream string,
	ahead, behind int,
) {
	var locals []GitBranchInfo
	var remotes []GitBranchInfo
	localSet := make(map[string]bool)

	for _, line := range strings.Split(strings.TrimRight(out, "\r\n"), "\n") {
		if line == "" {
			continue
		}
		parts := strings.Split(line, "\t")
		if len(parts) < 2 {
			continue
		}
		fullRef := strings.TrimSpace(parts[0])
		shortName := strings.TrimSpace(parts[1])
		up := ""
		if len(parts) > 2 {
			up = strings.TrimSpace(parts[2])
		}
		track := ""
		if len(parts) > 3 {
			track = strings.TrimSpace(parts[3])
		}
		shortSHA := ""
		if len(parts) > 4 {
			shortSHA = strings.TrimSpace(parts[4])
		}
		fullSHA := ""
		if len(parts) > 5 {
			fullSHA = strings.TrimSpace(parts[5])
		}
		headMark := ""
		if len(parts) > 6 {
			headMark = strings.TrimSpace(parts[6])
		}
		if shortName == "" {
			continue
		}
		if strings.HasPrefix(fullRef, "refs/heads/") {
			isCur := headMark == "*"
			localSet[shortName] = true
			if isCur {
				curBranch = shortName
				headSHA = fullSHA
				upstream = up
				ahead, behind = parseUpstreamTrack(track)
			}
			wt := ""
			if otherWorktree != nil {
				wt = otherWorktree[shortName]
			}
			locals = append(locals, GitBranchInfo{
				Name:     shortName,
				Current:  isCur,
				Remote:   false,
				Upstream: up,
				Commit:   shortSHA,
				Worktree: wt,
			})
		} else if strings.HasPrefix(fullRef, "refs/remotes/") {
			if strings.HasSuffix(shortName, "/HEAD") || !strings.Contains(shortName, "/") {
				continue
			}
			remotes = append(remotes, GitBranchInfo{
				Name:   shortName,
				Remote: true,
				Commit: shortSHA,
			})
		}
	}

	ordered := make([]GitBranchInfo, 0, len(locals)+len(remotes))
	for _, b := range locals {
		if b.Current {
			ordered = append(ordered, b)
		}
	}
	for _, b := range locals {
		if !b.Current {
			ordered = append(ordered, b)
		}
	}
	for _, b := range remotes {
		_, bare, ok := strings.Cut(b.Name, "/")
		if ok && localSet[bare] {
			continue
		}
		ordered = append(ordered, b)
	}
	return ordered, curBranch, headSHA, upstream, ahead, behind
}

// InspectCommit loads full commit metadata and changed files (status + line stats) for hash.
// File status and numstat queries execute concurrently to halve inspection latency.
func InspectCommit(ctx context.Context, dir, hash string) (GitCommitDetail, error) {
	dir = strings.TrimSpace(dir)
	hash = strings.TrimSpace(hash)
	if dir == "" {
		return GitCommitDetail{}, fmt.Errorf("%w: directory is required", domain.ErrInvalid)
	}
	if !isSafeGitRevision(hash) {
		return GitCommitDetail{}, fmt.Errorf("%w: invalid commit revision %q", domain.ErrInvalid, hash)
	}

	metaOut, err := git(ctx, dir, "show", "--no-patch", "--decorate=full",
		"--format=%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%cn%x1f%ct%x1f%s%x1f%b%x1f%D",
		hash, "--")
	if err != nil {
		return GitCommitDetail{}, err
	}
	fields := strings.Split(strings.TrimRight(string(metaOut), "\r\n"), "\x1f")
	if len(fields) < 11 {
		return GitCommitDetail{}, fmt.Errorf("unexpected git show metadata format for %s", hash)
	}
	authorUnix, _ := strconv.ParseInt(strings.TrimSpace(fields[5]), 10, 64)
	committerUnix, _ := strconv.ParseInt(strings.TrimSpace(fields[7]), 10, 64)
	detail := GitCommitDetail{
		Hash:          strings.TrimSpace(fields[0]),
		ShortHash:     strings.TrimSpace(fields[1]),
		Parents:       splitNonEmptyFields(fields[2]),
		AuthorName:    fields[3],
		AuthorEmail:   fields[4],
		AuthorUnix:    authorUnix,
		CommitterName: fields[6],
		CommitterUnix: committerUnix,
		Subject:       fields[8],
		Body:          strings.TrimSpace(fields[9]),
		Refs:          parseGitDecorations(fields[10]),
	}

	// Collect changed files against first parent in parallel (--name-status + --numstat).
	var statusArgs, numstatArgs []string
	if len(detail.Parents) > 0 {
		statusArgs = []string{"diff", "-M", "--name-status", "-z", detail.Parents[0], detail.Hash}
		numstatArgs = []string{"diff", "-M", "--numstat", "-z", detail.Parents[0], detail.Hash}
	} else {
		statusArgs = []string{"diff-tree", "--no-commit-id", "-r", "--root", "-M", "--name-status", "-z", detail.Hash}
		numstatArgs = []string{"diff-tree", "--no-commit-id", "-r", "--root", "-M", "--numstat", "-z", detail.Hash}
	}

	var (
		wg         sync.WaitGroup
		statusOut  []byte
		statusErr  error
		numstatOut []byte
		numstatErr error
	)
	wg.Add(2)
	go func() {
		defer wg.Done()
		statusOut, statusErr = git(ctx, dir, statusArgs...)
	}()
	go func() {
		defer wg.Done()
		numstatOut, numstatErr = git(ctx, dir, numstatArgs...)
	}()
	wg.Wait()

	if statusErr != nil {
		return detail, statusErr
	}
	files := parseNameStatusZ(statusOut)
	if numstatErr == nil {
		stats := parseNumstatZ(numstatOut)
		for i := range files {
			if st, ok := stats[files[i].Path]; ok {
				files[i].Added = st.added
				files[i].Removed = st.removed
				files[i].Binary = st.binary
				detail.TotalAdded += st.added
				detail.TotalRemoved += st.removed
			}
		}
	}
	detail.Files = files
	return detail, nil
}

// CommitFileDiff returns the before/after file text for a single file within a commit,
// directly compatible with Kephal's syntax-highlighted editor.DiffView.
func CommitFileDiff(ctx context.Context, dir, hash, path, oldPath string) (FileDiff, error) {
	dir = strings.TrimSpace(dir)
	hash = strings.TrimSpace(hash)
	path = strings.TrimSpace(path)
	oldPath = strings.TrimSpace(oldPath)
	if dir == "" || path == "" {
		return FileDiff{}, fmt.Errorf("%w: directory and file path are required", domain.ErrInvalid)
	}
	if !isSafeGitRevision(hash) {
		return FileDiff{}, fmt.Errorf("%w: invalid commit revision %q", domain.ErrInvalid, hash)
	}
	if strings.HasPrefix(path, "-") || strings.HasPrefix(oldPath, "-") {
		return FileDiff{}, fmt.Errorf("%w: invalid file path", domain.ErrInvalid)
	}

	res := FileDiff{Path: path}
	beforePath := path
	if oldPath != "" {
		beforePath = oldPath
	}

	var (
		wg           sync.WaitGroup
		beforeBytes  []byte
		beforeExists bool
		afterBytes   []byte
		afterExists  bool
	)
	wg.Add(2)
	go func() {
		defer wg.Done()
		if b, err := git(ctx, dir, "show", hash+"^:"+beforePath); err == nil {
			beforeBytes = b
			beforeExists = true
		}
	}()
	go func() {
		defer wg.Done()
		if a, err := git(ctx, dir, "show", hash+":"+path); err == nil {
			afterBytes = a
			afterExists = true
		}
	}()
	wg.Wait()

	switch {
	case !beforeExists && afterExists:
		res.Status = "A"
	case beforeExists && !afterExists:
		res.Status = "D"
	case oldPath != "" && oldPath != path:
		res.Status = "R"
	default:
		res.Status = "M"
	}

	if (beforeExists && (len(beforeBytes) > MaxFile || isBinary(beforeBytes))) ||
		(afterExists && (len(afterBytes) > MaxFile || isBinary(afterBytes))) {
		res.Binary = true
		return res, nil
	}
	res.Before = string(beforeBytes)
	res.After = string(afterBytes)
	return res, nil
}

func isSafeGitRevision(rev string) bool {
	if rev == "" || strings.HasPrefix(rev, "-") || strings.ContainsAny(rev, " \t\r\n\x00") {
		return false
	}
	return true
}

func parseGitLogRecords(raw, headHash string) []GitCommitInfo {
	if raw == "" {
		return nil
	}
	records := strings.Split(raw, "\x1e")
	out := make([]GitCommitInfo, 0, len(records))
	for _, rec := range records {
		if rec == "" {
			continue
		}
		fields := strings.Split(strings.TrimRight(rec, "\r\n"), "\x1f")
		if len(fields) < 8 {
			continue
		}
		hash := strings.TrimSpace(fields[0])
		if hash == "" {
			continue
		}
		authorUnix, _ := strconv.ParseInt(strings.TrimSpace(fields[5]), 10, 64)
		refs := parseGitDecorations(fields[7])
		isHead := headHash != "" && hash == headHash
		if !isHead {
			for _, r := range refs {
				if r.Kind == GitRefHead {
					isHead = true
					break
				}
			}
		}
		out = append(out, GitCommitInfo{
			Hash:        hash,
			ShortHash:   strings.TrimSpace(fields[1]),
			Parents:     splitNonEmptyFields(fields[2]),
			AuthorName:  fields[3],
			AuthorEmail: fields[4],
			AuthorUnix:  authorUnix,
			Subject:     fields[6],
			Refs:        refs,
			IsHead:      isHead,
		})
	}
	return out
}

func splitNonEmptyFields(s string) []string {
	parts := strings.Fields(s)
	if len(parts) == 0 {
		return nil
	}
	return parts
}

// parseGitDecorations parses `%D` with `--decorate=full` into IntelliJ GitRefManager-style refs.
func parseGitDecorations(raw string) []GitRefInfo {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	refs := make([]GitRefInfo, 0, len(parts))
	for _, p := range parts {
		tok := strings.TrimSpace(p)
		if tok == "" {
			continue
		}
		switch {
		case strings.HasPrefix(tok, "HEAD -> "):
			target := strings.TrimSpace(strings.TrimPrefix(tok, "HEAD -> "))
			target = strings.TrimPrefix(target, "refs/heads/")
			if target != "" {
				refs = append(refs, GitRefInfo{Name: target, Kind: GitRefHead, Current: true})
			}
		case tok == "HEAD":
			refs = append(refs, GitRefInfo{Name: "HEAD", Kind: GitRefHead, Current: true})
		case strings.HasPrefix(tok, "tag: "):
			name := strings.TrimSpace(strings.TrimPrefix(tok, "tag: "))
			name = strings.TrimPrefix(name, "refs/tags/")
			if name != "" {
				refs = append(refs, GitRefInfo{Name: name, Kind: GitRefTag})
			}
		case strings.HasPrefix(tok, "refs/tags/"):
			name := strings.TrimPrefix(tok, "refs/tags/")
			if name != "" {
				refs = append(refs, GitRefInfo{Name: name, Kind: GitRefTag})
			}
		case strings.HasPrefix(tok, "refs/heads/"):
			name := strings.TrimPrefix(tok, "refs/heads/")
			if name != "" {
				refs = append(refs, GitRefInfo{Name: name, Kind: GitRefLocal})
			}
		case strings.HasPrefix(tok, "refs/remotes/"):
			name := strings.TrimPrefix(tok, "refs/remotes/")
			// Skip symbolic remote HEAD pointers like origin/HEAD.
			if name == "" || strings.HasSuffix(name, "/HEAD") || !strings.Contains(name, "/") {
				continue
			}
			refs = append(refs, GitRefInfo{Name: name, Kind: GitRefRemote})
		}
	}
	if len(refs) == 0 {
		return nil
	}
	// Sort in IntelliJ GitRefManager priority order: HEAD -> local -> remote -> tag.
	rank := func(kind string) int {
		switch kind {
		case GitRefHead:
			return 0
		case GitRefLocal:
			return 1
		case GitRefRemote:
			return 2
		case GitRefTag:
			return 3
		default:
			return 4
		}
	}
	sort.SliceStable(refs, func(i, j int) bool {
		ri, rj := rank(refs[i].Kind), rank(refs[j].Kind)
		if ri != rj {
			return ri < rj
		}
		return refs[i].Name < refs[j].Name
	})
	return refs
}

func commitMatchesQuery(cm GitCommitInfo, qLower string) bool {
	if strings.Contains(strings.ToLower(cm.Subject), qLower) ||
		strings.Contains(strings.ToLower(cm.AuthorName), qLower) ||
		strings.Contains(strings.ToLower(cm.AuthorEmail), qLower) ||
		strings.HasPrefix(strings.ToLower(cm.Hash), qLower) ||
		strings.Contains(strings.ToLower(cm.ShortHash), qLower) {
		return true
	}
	for _, r := range cm.Refs {
		if strings.Contains(strings.ToLower(r.Name), qLower) {
			return true
		}
	}
	return false
}

func parseNameStatusZ(raw []byte) []GitCommitFile {
	if len(raw) == 0 {
		return nil
	}
	tokens := strings.Split(string(raw), "\x00")
	files := make([]GitCommitFile, 0, len(tokens)/2)
	for i := 0; i < len(tokens); {
		st := strings.TrimSpace(tokens[i])
		if st == "" {
			i++
			continue
		}
		code := st[:1]
		if (code == "R" || code == "C") && i+2 < len(tokens) {
			files = append(files, GitCommitFile{
				Status:  code,
				OldPath: tokens[i+1],
				Path:    tokens[i+2],
			})
			i += 3
			continue
		}
		if i+1 < len(tokens) {
			files = append(files, GitCommitFile{
				Status: code,
				Path:   tokens[i+1],
			})
			i += 2
			continue
		}
		break
	}
	return files
}

type commitNumstat struct {
	added   int
	removed int
	binary  bool
}

func parseNumstatZ(raw []byte) map[string]commitNumstat {
	if len(raw) == 0 {
		return nil
	}
	tokens := strings.Split(string(raw), "\x00")
	stats := make(map[string]commitNumstat, len(tokens))
	for i := 0; i < len(tokens); i++ {
		tok := tokens[i]
		if tok == "" {
			continue
		}
		parts := strings.SplitN(tok, "\t", 3)
		if len(parts) < 3 {
			continue
		}
		var st commitNumstat
		if parts[0] == "-" && parts[1] == "-" {
			st.binary = true
		} else {
			st.added, _ = strconv.Atoi(parts[0])
			st.removed, _ = strconv.Atoi(parts[1])
		}
		path := parts[2]
		if path == "" && i+2 < len(tokens) {
			// Rename/copy entry in --numstat -z: "<add>\t<rem>\t\x00<old>\x00<new>\x00".
			path = tokens[i+2]
			i += 2
		}
		if path != "" {
			stats[path] = st
		}
	}
	return stats
}
