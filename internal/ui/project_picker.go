package ui

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/workspace"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"kephal/internal/ui/kubai"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

type projectPickerMode int

const (
	pickerModeSources projectPickerMode = iota
	pickerModeLocal
	pickerModeCreate
	pickerModeGitURL
	pickerModeGitHub
)

const (
	dirCacheTTL       = 15 * time.Second
	dirCacheMaxDirs   = 64
	maxDirScanEntries = 2500
	maxVisibleDirRows = 48
	dirScanDebounce   = 35 * time.Millisecond
)

type cachedDirEntry struct {
	name      string
	lowerName string
	hidden    bool
}

type cachedDirListing struct {
	entries   []cachedDirEntry
	truncated bool
	fetchedAt time.Time
}

type dirRowItem struct {
	name     string
	fullPath string // clean slash-normalized display path (e.g. "D:/code")
	hint     string // optional secondary hint (e.g. "主目录", "磁盘")
	isRoot   bool
	isUp     bool
}

type parsedDirQuery struct {
	isRootList  bool
	parentDir   string // OS path to scan (e.g. `D:\`)
	parentSlash string // display slash path ending with `/` (e.g. `D:/`)
	prefix      string // filter token after last `/`
	lowerPrefix string
	exactPath   string // full display path when input refers to a concrete path
}

type projectPickerState struct {
	open      bool
	mode      projectPickerMode
	needFocus bool

	// Sources screen
	sourceQuery string
	sourceIndex int

	// Local directory browser screen
	pathInput     string
	dirIndex      int
	visibleDirs   []dirRowItem
	totalMatches  int
	truncatedScan bool
	exactDirValid bool
	scanning      bool
	scanGen       uint64
	scanCancel    context.CancelFunc
	scanErr       string

	// Cached OS metadata + bounded directory listing cache
	homeDir    string
	driveRoots []string
	cache      map[string]*cachedDirListing

	// Create / Clone subviews
	nameOrURL   string
	destParent  string
	submitting  bool
	submitErr   string
	canInitGit  bool // true when last local import failed because directory isn't a git repo yet
	initGitPath string
}

func (s *desktop) ensurePickerInit() {
	if s.picker.cache == nil {
		s.picker.cache = make(map[string]*cachedDirListing, 16)
	}
	if s.picker.homeDir == "" {
		if h, err := os.UserHomeDir(); err == nil {
			s.picker.homeDir = toSlashPath(h)
		}
	}
	if len(s.picker.driveRoots) == 0 {
		s.picker.driveRoots = logicalDriveRoots()
	}
}

func (s *desktop) defaultProjectParentDir() string {
	s.ensurePickerInit()
	if len(s.snapshot.Projects) > 0 {
		if p := strings.TrimSpace(s.snapshot.Projects[0].Path); p != "" {
			parent := filepath.Dir(p)
			if parent != "" && parent != "." {
				return toSlashPath(parent)
			}
		}
	}
	if s.picker.homeDir != "" {
		return strings.TrimRight(s.picker.homeDir, "/") + "/Projects"
	}
	if len(s.picker.driveRoots) > 0 {
		return s.picker.driveRoots[0]
	}
	return "/"
}

func (s *desktop) openProjectPicker() {
	s.ensurePickerInit()
	s.cancelDirScan()
	s.picker.open = true
	s.picker.mode = pickerModeSources
	s.picker.sourceQuery = ""
	s.picker.sourceIndex = 0
	s.picker.needFocus = true
	s.picker.submitting = false
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.initGitPath = ""
}

func (s *desktop) closeProjectPicker() {
	s.cancelDirScan()
	s.picker.open = false
	s.picker.submitting = false
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.initGitPath = ""
}

func (s *desktop) enterPickerMode(mode projectPickerMode) {
	s.ensurePickerInit()
	s.cancelDirScan()
	s.picker.mode = mode
	s.picker.needFocus = true
	s.picker.submitting = false
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.initGitPath = ""

	switch mode {
	case pickerModeSources:
		s.picker.sourceQuery = ""
		s.picker.sourceIndex = 0
	case pickerModeLocal:
		if strings.TrimSpace(s.picker.pathInput) == "" {
			initial := s.defaultLocalBrowsePath()
			s.picker.pathInput = initial
		}
		s.picker.dirIndex = -1
		s.refreshDirBrowser(false)
	case pickerModeCreate, pickerModeGitURL, pickerModeGitHub:
		s.picker.nameOrURL = ""
		if strings.TrimSpace(s.picker.destParent) == "" {
			s.picker.destParent = s.defaultProjectParentDir()
		}
	}
}

func (s *desktop) defaultLocalBrowsePath() string {
	if len(s.snapshot.Projects) > 0 {
		if p := strings.TrimSpace(s.snapshot.Projects[0].Path); p != "" {
			parent := toSlashPath(filepath.Dir(p))
			if parent != "" && parent != "." {
				if !strings.HasSuffix(parent, "/") {
					parent += "/"
				}
				return parent
			}
		}
	}
	if s.picker.homeDir != "" {
		h := strings.TrimRight(s.picker.homeDir, "/")
		return h + "/"
	}
	if len(s.picker.driveRoots) > 0 {
		return s.picker.driveRoots[0]
	}
	return "/"
}

func (s *desktop) cancelDirScan() {
	if s.picker.scanCancel != nil {
		s.picker.scanCancel()
		s.picker.scanCancel = nil
	}
	s.picker.scanning = false
}

// toSlashPath normalizes backslashes to forward slashes (e.g. "D:/code") without touching disk.
func toSlashPath(p string) string {
	s := strings.ReplaceAll(strings.TrimSpace(p), "\\", "/")
	for strings.Contains(s, "//") {
		s = strings.ReplaceAll(s, "//", "/")
	}
	return s
}

func cacheKeyForDir(osDir string) string {
	clean := filepath.Clean(osDir)
	if runtime.GOOS == "windows" {
		return strings.ToLower(clean)
	}
	return clean
}

// parseDirQuery parses a user-typed path string into (parentDir, prefix) purely in memory.
// Examples on Windows:
//   - "D:/code"   -> parentDir="D:\\", prefix="code", exactPath="D:/code"
//   - "D:/code/"  -> parentDir="D:\\code", prefix="", exactPath="D:/code"
//   - "D:"        -> parentDir="D:\\", prefix="", exactPath="D:/"
//   - ""          -> isRootList=true
func parseDirQuery(raw, homeDir string) parsedDirQuery {
	s := toSlashPath(raw)
	if s == "" {
		return parsedDirQuery{isRootList: true}
	}
	if homeDir != "" {
		if s == "~" {
			s = strings.TrimRight(homeDir, "/") + "/"
		} else if strings.HasPrefix(s, "~/") {
			s = strings.TrimRight(homeDir, "/") + s[1:]
		}
	}

	// Windows drive-only input like "D:" or "d:"
	if len(s) == 2 && s[1] == ':' && isASCIILetter(s[0]) {
		drive := strings.ToUpper(s[:1]) + ":/"
		return parsedDirQuery{
			parentDir:   filepath.FromSlash(drive),
			parentSlash: drive,
			exactPath:   drive,
		}
	}

	// Drive root with slash "D:/" or Unix root "/"
	if s == "/" || (len(s) == 3 && s[1] == ':' && s[2] == '/' && isASCIILetter(s[0])) {
		root := s
		if len(root) == 3 {
			root = strings.ToUpper(root[:1]) + ":/"
		}
		return parsedDirQuery{
			parentDir:   filepath.FromSlash(root),
			parentSlash: root,
			exactPath:   root,
		}
	}

	// Trailing slash: list children inside this directory
	if strings.HasSuffix(s, "/") {
		trimmed := strings.TrimRight(s, "/")
		if len(trimmed) == 2 && trimmed[1] == ':' && isASCIILetter(trimmed[0]) {
			trimmed = strings.ToUpper(trimmed[:1]) + ":/"
			return parsedDirQuery{
				parentDir:   filepath.FromSlash(trimmed),
				parentSlash: trimmed,
				exactPath:   trimmed,
			}
		}
		if trimmed == "" {
			return parsedDirQuery{parentDir: string(filepath.Separator), parentSlash: "/", exactPath: "/"}
		}
		return parsedDirQuery{
			parentDir:   filepath.FromSlash(trimmed),
			parentSlash: trimmed + "/",
			exactPath:   trimmed,
		}
	}

	// No trailing slash (e.g. "D:/code" or "/Users/dev/pro"): split into parent + prefix
	idx := strings.LastIndexByte(s, '/')
	if idx < 0 {
		// Relative/bare search token against roots
		return parsedDirQuery{
			isRootList:  true,
			prefix:      s,
			lowerPrefix: strings.ToLower(s),
		}
	}

	parentPart := s[:idx+1]
	prefix := s[idx+1:]
	if len(parentPart) == 3 && parentPart[1] == ':' && parentPart[2] == '/' && isASCIILetter(parentPart[0]) {
		parentPart = strings.ToUpper(parentPart[:1]) + ":/"
	}
	parentOS := filepath.FromSlash(parentPart)
	if len(parentPart) > 1 && !(len(parentPart) == 3 && parentPart[1] == ':') {
		parentOS = filepath.FromSlash(strings.TrimRight(parentPart, "/"))
	}
	return parsedDirQuery{
		parentDir:   parentOS,
		parentSlash: parentPart,
		prefix:      prefix,
		lowerPrefix: strings.ToLower(prefix),
		exactPath:   parentPart + prefix,
	}
}

func isASCIILetter(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

// filterCachedEntries ranks and filters cached directory entries purely in memory (O(N), zero syscalls).
func filterCachedEntries(q parsedDirQuery, listing *cachedDirListing) (rows []dirRowItem, total int, exactFound bool) {
	if listing == nil {
		return nil, 0, false
	}
	showHidden := strings.HasPrefix(q.prefix, ".")
	if q.prefix == "" {
		// Exact target is the parent directory itself, which opened cleanly.
		exactFound = true
		rows = make([]dirRowItem, 0, min(len(listing.entries), maxVisibleDirRows))
		for _, e := range listing.entries {
			if e.hidden && !showHidden {
				continue
			}
			total++
			if len(rows) < maxVisibleDirRows {
				rows = append(rows, dirRowItem{
					name:     e.name,
					fullPath: q.parentSlash + e.name,
				})
			}
		}
		return rows, total, exactFound
	}

	var exact, prefixMatches, containsMatches []dirRowItem
	for _, e := range listing.entries {
		if e.hidden && !showHidden {
			continue
		}
		if e.lowerName == q.lowerPrefix {
			exactFound = true
			total++
			exact = append(exact, dirRowItem{name: e.name, fullPath: q.parentSlash + e.name})
		} else if strings.HasPrefix(e.lowerName, q.lowerPrefix) {
			total++
			if len(prefixMatches) < maxVisibleDirRows {
				prefixMatches = append(prefixMatches, dirRowItem{name: e.name, fullPath: q.parentSlash + e.name})
			}
		} else if strings.Contains(e.lowerName, q.lowerPrefix) {
			total++
			if len(containsMatches) < maxVisibleDirRows {
				containsMatches = append(containsMatches, dirRowItem{name: e.name, fullPath: q.parentSlash + e.name})
			}
		}
	}
	rows = make([]dirRowItem, 0, min(total, maxVisibleDirRows))
	for _, bucket := range [][]dirRowItem{exact, prefixMatches, containsMatches} {
		for _, item := range bucket {
			if len(rows) >= maxVisibleDirRows {
				return rows, total, exactFound
			}
			rows = append(rows, item)
		}
	}
	return rows, total, exactFound
}

func (s *desktop) buildQuickRoots(lowerPrefix string) []dirRowItem {
	seen := make(map[string]bool, 12)
	rows := make([]dirRowItem, 0, 12)
	add := func(name, fullPath, hint string) {
		key := strings.ToLower(strings.TrimRight(fullPath, "/"))
		if key == "" {
			key = "/"
		}
		if seen[key] {
			return
		}
		if lowerPrefix != "" &&
			!strings.Contains(strings.ToLower(name), lowerPrefix) &&
			!strings.Contains(strings.ToLower(fullPath), lowerPrefix) {
			return
		}
		seen[key] = true
		rows = append(rows, dirRowItem{name: name, fullPath: fullPath, hint: hint, isRoot: true})
	}
	if s.picker.homeDir != "" {
		add(filepath.Base(filepath.FromSlash(s.picker.homeDir)), s.picker.homeDir, s.tr("Home"))
	}
	for _, proj := range s.snapshot.Projects {
		if parent := toSlashPath(filepath.Dir(proj.Path)); parent != "" && parent != "." {
			add(filepath.Base(filepath.FromSlash(parent)), parent, s.tr("Recent"))
		}
	}
	for _, drive := range s.picker.driveRoots {
		add(drive, drive, s.tr("Drive"))
	}
	return rows
}

// refreshDirBrowser updates the visible directory list with zero synchronous disk I/O:
// cache hits resolve immediately in RAM; cache misses launch a debounced, cancellable goroutine.
func (s *desktop) refreshDirBrowser(debounce bool) {
	s.ensurePickerInit()
	q := parseDirQuery(s.picker.pathInput, s.picker.homeDir)
	s.picker.scanErr = ""

	if q.isRootList {
		s.cancelDirScan()
		s.picker.visibleDirs = s.buildQuickRoots(q.lowerPrefix)
		s.picker.totalMatches = len(s.picker.visibleDirs)
		s.picker.truncatedScan = false
		s.picker.exactDirValid = false
		s.clampDirIndex()
		return
	}

	// Fast RAM cache hit -> 0 syscalls, 0 goroutines!
	key := cacheKeyForDir(q.parentDir)
	if cached, ok := s.picker.cache[key]; ok && time.Since(cached.fetchedAt) < dirCacheTTL {
		s.cancelDirScan()
		rows, total, exactFound := filterCachedEntries(q, cached)
		s.picker.visibleDirs = prependUpRow(q, rows, len(s.picker.driveRoots) > 0)
		s.picker.totalMatches = total
		s.picker.truncatedScan = cached.truncated
		s.picker.exactDirValid = exactFound
		s.clampDirIndex()
		return
	}

	// Cache miss -> cancel any previous scan and schedule an asynchronous bounded ReadDir.
	s.cancelDirScan()
	s.picker.scanGen++
	gen := s.picker.scanGen
	s.picker.scanning = true
	s.picker.exactDirValid = false

	ctx, cancel := context.WithCancel(context.Background())
	s.picker.scanCancel = cancel
	delay := time.Duration(0)
	if debounce {
		delay = dirScanDebounce
	}

	go func(scanCtx context.Context, target parsedDirQuery, cacheKey string, generation uint64, wait time.Duration) {
		if wait > 0 {
			timer := time.NewTimer(wait)
			select {
			case <-scanCtx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
		}
		if scanCtx.Err() != nil {
			return
		}
		listing, err := scanDirectoryBounded(scanCtx, target.parentDir)
		if scanCtx.Err() != nil {
			return
		}
		s.post(func() {
			if generation != s.picker.scanGen || !s.picker.open || s.picker.mode != pickerModeLocal {
				return
			}
			s.picker.scanning = false
			if err != nil {
				s.picker.visibleDirs = nil
				s.picker.totalMatches = 0
				s.picker.truncatedScan = false
				s.picker.exactDirValid = false
				s.picker.scanErr = ""
				s.clampDirIndex()
				return
			}
			s.putDirCache(cacheKey, listing)
			// Re-parse current input in case another character arrived while scanning the same parentDir
			curQ := parseDirQuery(s.picker.pathInput, s.picker.homeDir)
			if cacheKeyForDir(curQ.parentDir) == cacheKey {
				rows, total, exactFound := filterCachedEntries(curQ, listing)
				s.picker.visibleDirs = prependUpRow(curQ, rows, len(s.picker.driveRoots) > 0)
				s.picker.totalMatches = total
				s.picker.truncatedScan = listing.truncated
				s.picker.exactDirValid = exactFound
				s.clampDirIndex()
			}
		})
	}(ctx, q, key, gen, delay)
}

func parentBrowsePath(q parsedDirQuery, hasDriveRoots bool) (string, bool) {
	if q.isRootList || q.parentSlash == "" {
		return "", false
	}
	trimmed := strings.TrimRight(q.parentSlash, "/")
	if trimmed == "" {
		// Unix filesystem root "/"
		return "", false
	}
	idx := strings.LastIndexByte(trimmed, '/')
	if idx < 0 {
		// Windows drive root (e.g. "D:") -> step up to quick roots / drives list
		if hasDriveRoots {
			return "", true
		}
		return "", false
	}
	return trimmed[:idx+1], true
}

func prependUpRow(q parsedDirQuery, rows []dirRowItem, hasDriveRoots bool) []dirRowItem {
	if q.prefix != "" && !strings.HasPrefix("..", q.prefix) {
		return rows
	}
	parent, ok := parentBrowsePath(q, hasDriveRoots)
	if !ok {
		return rows
	}
	out := make([]dirRowItem, 0, len(rows)+1)
	out = append(out, dirRowItem{name: "..", fullPath: parent, isUp: true})
	out = append(out, rows...)
	return out
}

// tabCompleteDir implements shell-style Tab completion:
// a single prefix match enters the folder directly; multiple matches extend to their longest common prefix.
func tabCompleteDir(rows []dirRowItem, prefix string) (name string, fullPath string, complete bool) {
	lowerPrefix := strings.ToLower(prefix)
	var matches []dirRowItem
	for _, r := range rows {
		if r.isUp {
			continue
		}
		if lowerPrefix == "" || strings.HasPrefix(strings.ToLower(r.name), lowerPrefix) {
			matches = append(matches, r)
		}
	}
	if len(matches) == 0 {
		return "", "", false
	}
	if len(matches) == 1 {
		return matches[0].name, matches[0].fullPath, true
	}
	common := []rune(matches[0].name)
	for _, m := range matches[1:] {
		other := []rune(m.name)
		n := 0
		for n < len(common) && n < len(other) && strings.EqualFold(string(common[n]), string(other[n])) {
			n++
		}
		common = common[:n]
	}
	joined := string(common)
	if len(strings.ToLower(joined)) > len(lowerPrefix) {
		return joined, "", false
	}
	return "", "", false
}

func (s *desktop) putDirCache(key string, listing *cachedDirListing) {
	if s.picker.cache == nil {
		s.picker.cache = make(map[string]*cachedDirListing, 16)
	}
	if len(s.picker.cache) >= dirCacheMaxDirs {
		// Evict oldest entry to keep cache strictly bounded
		var oldestKey string
		var oldestTime time.Time
		for k, v := range s.picker.cache {
			if oldestKey == "" || v.fetchedAt.Before(oldestTime) {
				oldestKey, oldestTime = k, v.fetchedAt
			}
		}
		if oldestKey != "" {
			delete(s.picker.cache, oldestKey)
		}
	}
	s.picker.cache[key] = listing
}

// scanDirectoryBounded reads direct subdirectories of dir capped at maxDirScanEntries
// using os.Open + f.ReadDir(n) so huge directories never stall or allocate unboundedly.
func scanDirectoryBounded(ctx context.Context, dir string) (*cachedDirListing, error) {
	f, err := os.Open(dir)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	// Read up to maxDirScanEntries+1 so we know whether the directory was truncated.
	rawEntries, readErr := f.ReadDir(maxDirScanEntries + 1)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if readErr != nil && !errors.Is(readErr, io.EOF) && len(rawEntries) == 0 {
		return nil, readErr
	}
	truncated := len(rawEntries) > maxDirScanEntries
	if truncated {
		rawEntries = rawEntries[:maxDirScanEntries]
	}

	dirs := make([]cachedDirEntry, 0, min(len(rawEntries), 128))
	for _, entry := range rawEntries {
		// entry.IsDir() reads dirent/WIN32_FIND_DATA directly without issuing extra Stat calls.
		if !entry.IsDir() {
			continue
		}
		name := entry.Name()
		if name == "" || name == "." || name == ".." {
			continue
		}
		dirs = append(dirs, cachedDirEntry{
			name:      name,
			lowerName: strings.ToLower(name),
			hidden:    strings.HasPrefix(name, ".") || strings.HasPrefix(name, "$"),
		})
	}
	sort.Slice(dirs, func(i, j int) bool {
		if dirs[i].hidden != dirs[j].hidden {
			return !dirs[i].hidden
		}
		return dirs[i].lowerName < dirs[j].lowerName
	})
	return &cachedDirListing{
		entries:   dirs,
		truncated: truncated,
		fetchedAt: time.Now(),
	}, nil
}

func (s *desktop) hasHighlightedDir() bool {
	return s.picker.dirIndex >= 0 && s.picker.dirIndex < len(s.picker.visibleDirs)
}

func (s *desktop) clampDirIndex() {
	if len(s.picker.visibleDirs) == 0 || s.picker.dirIndex >= len(s.picker.visibleDirs) {
		s.picker.dirIndex = -1
		return
	}
	if s.picker.dirIndex < -1 {
		s.picker.dirIndex = -1
	}
}

func formatBrowsedDirPath(fullPath string) string {
	norm := toSlashPath(fullPath)
	if norm == "" {
		return ""
	}
	if norm == "/" || (len(norm) == 3 && norm[1] == ':' && norm[2] == '/') {
		return norm
	}
	return strings.TrimRight(norm, "/") + "/"
}

func (s *desktop) drillIntoDir(fullPath string) {
	s.picker.pathInput = formatBrowsedDirPath(fullPath)
	s.picker.dirIndex = -1
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.needFocus = true
	s.refreshDirBrowser(false)
}

func (s *desktop) browseUpDir(parentPath string) {
	s.picker.pathInput = formatBrowsedDirPath(parentPath)
	s.picker.dirIndex = -1
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.needFocus = true
	s.refreshDirBrowser(false)
}

func (s *desktop) enterDirRow(item dirRowItem) {
	if item.isUp {
		s.browseUpDir(item.fullPath)
		return
	}
	s.drillIntoDir(item.fullPath)
}

func (s *desktop) resolveLocalSubmitPath() string {
	q := parseDirQuery(s.picker.pathInput, s.picker.homeDir)
	if q.exactPath != "" {
		return filepath.FromSlash(q.exactPath)
	}
	return ""
}

func (s *desktop) submitLocalProject(osPath string, initGit bool) {
	osPath = strings.TrimSpace(osPath)
	if osPath == "" || s.picker.submitting {
		return
	}
	s.picker.submitting = true
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.initGitPath = ""

	var proj domain.Project
	s.callQuiet("project.import", app.ProjectParams{Path: osPath, InitGit: initGit}, &proj, func(err error) {
		s.picker.submitting = false
		if err != nil {
			msg := err.Error()
			lower := strings.ToLower(msg)
			if !initGit && (strings.Contains(lower, "git project") || strings.Contains(lower, "not a git repository") || strings.Contains(lower, "existing commit")) {
				s.picker.canInitGit = true
				s.picker.initGitPath = osPath
				s.pushWarningToast(s.tr("This folder is not a Git repository with an initial commit yet."))
			} else {
				s.pushErrorToast(msg)
			}
			return
		}
		s.closeProjectPicker()
		s.upsertProjectLocally(proj)
		s.project = proj.ID
		s.openNew()
	})
}

func (s *desktop) submitCreateProject() {
	name := strings.TrimSpace(s.picker.nameOrURL)
	if name == "" || s.picker.submitting {
		return
	}
	s.picker.submitting = true
	s.picker.submitErr = ""

	var proj domain.Project
	s.callQuiet("project.create", app.ProjectCreateParams{
		ParentDir: strings.TrimSpace(s.picker.destParent),
		Name:      name,
	}, &proj, func(err error) {
		s.picker.submitting = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.closeProjectPicker()
		s.upsertProjectLocally(proj)
		s.project = proj.ID
		s.openNew()
	})
}

func (s *desktop) submitCloneProject() {
	raw := strings.TrimSpace(s.picker.nameOrURL)
	if raw == "" || s.picker.submitting {
		return
	}
	s.picker.submitting = true
	s.picker.submitErr = ""

	var proj domain.Project
	s.callQuiet("project.clone", app.ProjectCloneParams{
		URL:       raw,
		ParentDir: strings.TrimSpace(s.picker.destParent),
	}, &proj, func(err error) {
		s.picker.submitting = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.closeProjectPicker()
		s.upsertProjectLocally(proj)
		s.project = proj.ID
		s.openNew()
	})
}

func (s *desktop) openNativeFolderDialog(forDestParent bool) {
	title := s.tr("Open project")
	if forDestParent {
		title = s.tr("Choose parent folder")
	}
	go func() {
		paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: s.win, Directory: true, Title: title})
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			if len(paths) == 0 {
				return
			}
			if forDestParent {
				s.picker.destParent = toSlashPath(paths[0])
				s.picker.needFocus = true
				return
			}
			s.picker.pathInput = toSlashPath(paths[0])
			s.submitLocalProject(paths[0], false)
		})
	}()
}

// projectPickerModal renders the Spotlight Add Project & Fast Directory Browser.
func (s *desktop) projectPickerModal(c *ui.Context, p palette) {
	if !s.picker.open {
		return
	}
	s.ensurePickerInit()

	backdropCol := ui.RGBA(0, 0, 0, 0.16)
	panelRad := float32(16)
	if p.Nebula {
		backdropCol = nebulaModalBackdropColor(p.Dark)
	} else if p.Dark {
		backdropCol = ui.RGBA(0, 0, 0, 0.54)
	}

	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	ui.DialogBase(c.Key("project-picker-dialog"), &s.picker.open, func(backdrop, panel ui.Element) {
		backdrop.Material(modalScrimGlassMaterial(p, backdropCol, 7)).
			Justify(ui.Start).AlignItems(ui.Center).Padding(84, 16, 24, 16).
			Transition(searchModalScrimTransition(p, reduceMotion, instant))
		panel.Width(560).MaxWidth(560).Radius(panelRad).
			Material(liquidDialogMaterial(p, s.themeWave.active)).
			Border(1, liquidGlassBorder(p)).Shadow(0, 30, 80, 0, liquidGlassShadow(p)).Clip().
			Transition(searchModalSurfaceTransition(p, reduceMotion, instant, false)).Children(func() {
			mode := s.picker.mode
			host := ui.Column(c.Key("project-picker-page-host")).FillWidth().Clip()
			key := fmt.Sprintf("project-picker-page-%d", mode)
			host.Children(func() {
				page := ui.Column(c.Key(key)).FillWidth()
				s.applyTabContentReveal(c, host, page, "project-picker-page-motion", key, int(mode), sidePanelOpenDur, 16, true, reduceMotion)
				page.Children(func() {
					switch mode {
					case pickerModeSources:
						s.projectPickerSourcesView(c, p)
					case pickerModeLocal:
						s.projectPickerLocalView(c, p)
					case pickerModeCreate:
						s.projectPickerCreateView(c, p)
					case pickerModeGitURL:
						s.projectPickerCloneView(c, p, false)
					case pickerModeGitHub:
						s.projectPickerCloneView(c, p, true)
					}
				})
			})
		})
	})
	if !s.picker.open {
		s.cancelDirScan()
	}
}

type projectSourceSpec struct {
	id       string
	mode     projectPickerMode
	title    string
	desc     string
	keywords string
	icon     *ui.SVG
}

func (s *desktop) projectPickerSourcesView(c *ui.Context, p palette) {
	allSources := []projectSourceSpec{
		{
			id: "src-new", mode: pickerModeCreate,
			title: s.tr("New project"), desc: s.tr("Create a new Git repository by name"),
			keywords: "new create init git 新建项目 仓库",
			icon:     kubai.FolderGit2(),
		},
		{
			id: "src-local", mode: pickerModeLocal,
			title: s.tr("Local folder"), desc: s.tr("Browse folders on disk"),
			keywords: "local folder dir path browse 本地文件夹 目录 磁盘",
			icon:     kubai.FolderPlus(),
		},
		{
			id: "src-giturl", mode: pickerModeGitURL,
			title: s.tr("Git URL"), desc: s.tr("Clone from a remote URL"),
			keywords: "git url remote clone ssh https 远程 克隆",
			icon:     kubai.Link2(),
		},
		{
			id: "src-github", mode: pickerModeGitHub,
			title: s.tr("GitHub repository"), desc: s.tr("Clone GitHub owner/repo"),
			keywords: "github repo owner clone 仓库",
			icon:     githubBrandIcon,
		},
	}

	q := strings.ToLower(strings.TrimSpace(s.picker.sourceQuery))
	sources := make([]projectSourceSpec, 0, len(allSources))
	for _, src := range allSources {
		if q == "" ||
			strings.Contains(strings.ToLower(src.title), q) ||
			strings.Contains(strings.ToLower(src.desc), q) ||
			strings.Contains(strings.ToLower(src.keywords), q) {
			sources = append(sources, src)
		}
	}
	if len(sources) == 0 {
		s.picker.sourceIndex = 0
	} else if s.picker.sourceIndex < 0 {
		s.picker.sourceIndex = len(sources) - 1
	} else if s.picker.sourceIndex >= len(sources) {
		s.picker.sourceIndex = 0
	}

	// Top borderless search header
	ui.Row(c).FillWidth().Height(48).Padding(0, 14).Gap(8).AlignItems(ui.Center).Children(func() {
		s.pickerHeaderBackBtn(c, p, s.closeProjectPicker)
		ui.Column(c).Grow(1).MinWidth(0).Children(func() {
			in := glassFieldInput(c.Key("picker-source-search"), p, &s.picker.sourceQuery, field.InputProps{
				Placeholder: s.tr("Search…"),
				Variant:     field.InputBorderless,
				Size:        ltheme.Middle,
			}).FontSize(14).LineHeight(1.45).MinHeight(30).Label(s.tr("Search…"))
			if s.picker.needFocus {
				s.picker.needFocus = false
				in.Focus()
			}
			in.OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyDown:
					if len(sources) > 0 {
						s.picker.sourceIndex = (s.picker.sourceIndex + 1) % len(sources)
					}
					return true
				case ui.KeyUp:
					if len(sources) > 0 {
						s.picker.sourceIndex = (s.picker.sourceIndex - 1 + len(sources)) % len(sources)
					}
					return true
				case ui.KeyEnter:
					if len(sources) > 0 && s.picker.sourceIndex < len(sources) {
						s.enterPickerMode(sources[s.picker.sourceIndex].mode)
					}
					return true
				case ui.KeyBackspace:
					if key.Text() == "" {
						s.closeProjectPicker()
						return true
					}
				case ui.KeyEscape:
					s.closeProjectPicker()
					return true
				}
				return false
			})
		})
	})

	// Sources list body
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	rowTr := searchResultRowTransition(p, reduceMotion, instant)
	emptyTr := searchEmptyStateTransition(p, reduceMotion, instant)
	emitSearchFilterSnapshot("picker-sources", searchFilterSnapshot{
		Query:         q,
		ResultCount:   len(sources),
		RowTransition: rowTr,
		ReduceMotion:  reduceMotion,
	})
	ui.Column(c).FillWidth().Padding(4, 10, 12, 10).Gap(2).Children(func() {
		ui.Text(c, s.tr("Sources")).FontSize(12).FontWeight(500).TextColor(p.TextSubtle).Padding(4, 8, 6, 8)
		if len(sources) == 0 {
			ui.Text(c.Key("picker-src-empty"), s.tr("No matching sources")).FontSize(13).TextColor(p.TextMuted).Padding(16, 10).Transition(emptyTr)
		} else {
			listCol := ui.Column(c.Key("picker-sources-list")).FillWidth().Gap(2)
			var hlItems []menuHighlightItem
			var selectedKey, hoveredKey string
			var hlActive bool
			selBg, selBorder := p.SurfaceHover, ui.Transparent
			if p.Nebula {
				selBg, selBorder = p.SidebarRowSelected, p.Accent.Alpha(0.28)
			}
			paintSrcHL := func(pt *ui.Painter, pr ui.Rect, _, selectedMix, alpha float32) {
				paintSearchHighlight(pt, pr, 10, p.SurfaceHover, selBg, selBorder, selectedMix, alpha)
			}
			listCol.Children(func() {
				for i, src := range sources {
					item := src
					active := i == s.picker.sourceIndex
					row := ui.ButtonBase(c.Key(item.id)).Label(item.title).
						FillWidth().MinHeight(50).Padding(9, 10).Gap(12).Radius(10).AlignItems(ui.Center).
						Justify(ui.Start).Border(1, ui.Transparent).Cursor(ui.CursorPointer).Transition(rowTr)
					hov := row.Hovered()
					if active {
						selectedKey = item.id
					}
					if hov {
						hoveredKey = item.id
					}
					hlItems = append(hlItems, menuHighlightItem{Key: item.id, El: row, Selected: active})
					if active || hov {
						selMix := float32(0)
						if active {
							selMix = 1
						}
						row.Draw(func(pt *ui.Painter, r ui.Rect) {
							if hlActive {
								return
							}
							paintSrcHL(pt, r, 0, selMix, 1)
						})
					}
					row.Children(func() {
						if p.Nebula {
							tileBg, tileBd, tileFg := p.Surface, p.BorderSubtle, p.IconMuted
							if active {
								tileBg, tileBd, tileFg = p.AccentSurface, p.Accent.Alpha(0.32), p.Accent
							}
							ui.Box(c).Size(32, 32).Radius(9).Center().Shrink(0).
								Background(tileBg).Border(1, tileBd).Children(func() {
								ui.Icon(c, item.icon).FontSize(16).TextColor(tileFg)
							})
						} else {
							ui.Icon(c, item.icon).FontSize(18).TextColor(p.IconMuted).Shrink(0)
						}
						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Text(c, item.title).FontSize(13.5).FontWeight(580).TextColor(p.Text).SingleLine()
							ui.Text(c, item.desc).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
						})
					}).OnClick(func() { s.enterPickerMode(item.mode) })
				}
			})
			if len(hlItems) > 0 {
				activeKey, fromKbd := resolveMenuActiveHighlight(listCol, "picker-sources-hl", selectedKey, hoveredKey)
				hlSnap := attachSlidingMenuHighlight(listCol, "picker-sources-hl", activeKey, hlItems, menuHighlightOpts{
					ReduceMotion:      reduceMotion,
					Instant:           instant || p.Transition.Duration < 0,
					KeyboardTriggered: fromKbd,
				}, paintSrcHL)
				hlActive = hlSnap.Active
			}
		}
	})

	// Keyboard hints footer (exact match to Screenshot 1)
	ui.Row(c).FillWidth().Height(40).Padding(0, 14).Gap(12).AlignItems(ui.Center).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		s.pickerKeyHintPair(c, p, []string{"↑", "↓"}, s.tr("Move"))
		s.pickerKeyHintPair(c, p, []string{"Enter"}, s.tr("Select"))
		s.pickerKeyHintPair(c, p, []string{"Backspace"}, s.tr("Back"))
		s.pickerKeyHintPair(c, p, []string{"Esc"}, s.tr("Close"))
	})
}

func (s *desktop) projectPickerLocalView(c *ui.Context, p palette) {
	submitTarget := s.resolveLocalSubmitPath()
	canSubmit := submitTarget != "" && !s.picker.submitting
	hasHighlighted := s.hasHighlightedDir()
	addShortcut := "Enter"
	if hasHighlighted {
		if ui.Cmd == ui.Super {
			addShortcut = "⌘ Enter"
		} else {
			addShortcut = "Ctrl Enter"
		}
	}

	// Top bar: ← | /path/to/folder | [添加 [Enter / Ctrl Enter]]
	pathPlaceholder := s.tr("Type a folder path (e.g. ~/Projects)")
	if runtime.GOOS == "windows" {
		pathPlaceholder = s.tr("Type a folder path (e.g. D:/code)")
	}
	ui.Row(c).FillWidth().Height(50).Padding(0, 12, 0, 14).Gap(8).AlignItems(ui.Center).Children(func() {
		s.pickerHeaderBackBtn(c, p, func() { s.enterPickerMode(pickerModeSources) })
		ui.Column(c).Grow(1).MinWidth(0).Children(func() {
			in := glassFieldInput(c.Key("picker-local-path"), p, &s.picker.pathInput, field.InputProps{
				Placeholder: pathPlaceholder,
				Variant:     field.InputBorderless,
				Size:        ltheme.Middle,
			}).FontSize(14).LineHeight(1.45).MinHeight(30).Label(s.tr("Folder path"))
			if s.picker.needFocus {
				s.picker.needFocus = false
				in.Focus()
			}
			if in.Changed() {
				s.picker.submitErr = ""
				s.picker.canInitGit = false
				s.picker.dirIndex = -1
				s.refreshDirBrowser(true)
			}
			in.OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyDown:
					if len(s.picker.visibleDirs) > 0 {
						if s.picker.dirIndex < 0 {
							s.picker.dirIndex = 0
						} else {
							s.picker.dirIndex = (s.picker.dirIndex + 1) % len(s.picker.visibleDirs)
						}
					}
					return true
				case ui.KeyUp:
					if len(s.picker.visibleDirs) > 0 {
						if s.picker.dirIndex < 0 {
							s.picker.dirIndex = len(s.picker.visibleDirs) - 1
						} else if s.picker.dirIndex == 0 {
							s.picker.dirIndex = -1
						} else {
							s.picker.dirIndex--
						}
					}
					return true
				case ui.KeyTab:
					// Shell-style Tab completion:
					// if a row is highlighted, enter it (or go up on "..");
					// otherwise enter a unique prefix match or extend to the longest common prefix.
					if s.hasHighlightedDir() {
						s.enterDirRow(s.picker.visibleDirs[s.picker.dirIndex])
						key.SetText(s.picker.pathInput)
						return true
					}
					q := parseDirQuery(s.picker.pathInput, s.picker.homeDir)
					if name, fullPath, complete := tabCompleteDir(s.picker.visibleDirs, q.prefix); name != "" {
						if complete {
							s.drillIntoDir(fullPath)
							key.SetText(s.picker.pathInput)
						} else if !q.isRootList {
							next := q.parentSlash + name
							s.picker.pathInput = next
							s.picker.dirIndex = -1
							key.SetText(next)
							s.refreshDirBrowser(false)
						}
						return true
					}
					return true
				case ui.KeyEnter:
					// Keyboard submit / navigation behavior:
					// - Ctrl/Cmd+Enter always adds the current typed directory path.
					// - Plain Enter enters the highlighted folder row (or ".." to go up).
					// - Plain Enter with no row highlighted adds the current typed directory path.
					if key.Mods == ui.Cmd {
						if target := s.resolveLocalSubmitPath(); target != "" {
							s.submitLocalProject(target, false)
							return true
						}
						return true
					}
					if s.hasHighlightedDir() {
						s.enterDirRow(s.picker.visibleDirs[s.picker.dirIndex])
						key.SetText(s.picker.pathInput)
						return true
					}
					if !s.picker.exactDirValid && !s.picker.scanning && len(s.picker.visibleDirs) == 1 && !s.picker.visibleDirs[0].isUp {
						s.enterDirRow(s.picker.visibleDirs[0])
						key.SetText(s.picker.pathInput)
						return true
					}
					if target := s.resolveLocalSubmitPath(); target != "" {
						s.submitLocalProject(target, false)
						return true
					}
					if len(s.picker.visibleDirs) > 0 {
						s.enterDirRow(s.picker.visibleDirs[0])
						key.SetText(s.picker.pathInput)
						return true
					}
				case ui.KeyBackspace:
					if key.Text() == "" {
						s.enterPickerMode(pickerModeSources)
						return true
					}
				case ui.KeyEscape:
					s.closeProjectPicker()
					return true
				}
				return false
			})
		})

		s.pickerSubmitKeyBtn(c, p, "picker-local-add", s.tr("Add"), addShortcut, s.picker.submitting, !canSubmit, func() {
			s.submitLocalProject(submitTarget, false)
		})
	})

	// Drain any legacy submitErr into the unified top drop-down toast; only keep the
	// actionable "Initialize Git & Add" helper bar when an uninitialized folder is picked.
	if s.picker.submitErr != "" && !(s.picker.canInitGit && s.picker.initGitPath != "") {
		s.pushErrorToast(s.picker.submitErr)
		s.picker.submitErr = ""
	}
	if s.picker.canInitGit && s.picker.initGitPath != "" {
		ui.Row(c).FillWidth().Padding(8, 14).Gap(10).AlignItems(ui.Center).
			Background(p.SurfaceRaised).BorderWidth(1, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Icon(c, kubai.FolderGit2()).FontSize(14).TextColor(p.Accent).Shrink(0)
			ui.Text(c, s.tr("This folder is not a Git repository with an initial commit yet.")).FontSize(12).TextColor(p.TextMuted).Grow(1).MinWidth(0)
			lobeBtn(c, p, "picker-init-git-add", s.tr("Initialize Git & Add"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.FolderGit2(),
				Loading: s.picker.submitting,
			}).OnClick(func() { s.submitLocalProject(s.picker.initGitPath, true) })
		})
	}

	// Directory list section ("目录")
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	rowTr := searchResultRowTransition(p, reduceMotion, instant)
	emptyTr := searchEmptyStateTransition(p, reduceMotion, instant)
	emitSearchFilterSnapshot("picker-local", searchFilterSnapshot{
		Query:         strings.TrimSpace(s.picker.pathInput),
		ResultCount:   len(s.picker.visibleDirs),
		RowTransition: rowTr,
		ReduceMotion:  reduceMotion,
	})
	ui.Column(c).FillWidth().Padding(4, 10, 10, 10).Gap(2).Children(func() {
		ui.Row(c).FillWidth().Padding(4, 8, 6, 8).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Text(c, s.tr("Directories")).FontSize(12).FontWeight(500).TextColor(p.TextSubtle)
			ui.Spacer(c)
			if s.picker.scanning {
				feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
			} else if s.picker.totalMatches > len(s.picker.visibleDirs) || s.picker.truncatedScan {
				ui.Text(c, s.tr("Keep typing to narrow results")).FontSize(11).TextColor(p.TextSubtle)
			}
		})

		if len(s.picker.visibleDirs) == 0 && !s.picker.scanning {
			ui.Text(c.Key("picker-dir-empty"), s.tr("No matching directories")).FontSize(12.5).TextColor(p.TextMuted).Padding(10, 10).Transition(emptyTr)
		} else if len(s.picker.visibleDirs) > 0 {
			ui.Scroll(c.Key("picker-dir-scroll")).MaxHeight(260).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
				listCol := ui.Column(c.Key("picker-dir-list")).FillWidth().Gap(2)
				var hlItems []menuHighlightItem
				var selectedKey, hoveredKey string
				var hlActive bool
				paintDirHL := func(pt *ui.Painter, pr ui.Rect, _, selectedMix, alpha float32) {
					paintSearchHighlight(pt, pr, 8, p.Surface, p.SurfaceHover, ui.Transparent, selectedMix, alpha)
				}
				listCol.Children(func() {
					for i, item := range s.picker.visibleDirs {
						entry := item
						active := i == s.picker.dirIndex
						rowKey := "dir-row-" + entry.fullPath
						if entry.isUp {
							rowKey = "dir-row-up"
						}
						row := ui.ButtonBase(c.Key(rowKey)).Label(entry.name).
							FillWidth().Height(34).Padding(0, 10).Gap(9).Radius(8).
							AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(rowTr)
						hov := row.Hovered()
						if active {
							selectedKey = rowKey
						}
						if hov {
							hoveredKey = rowKey
						}
						hlItems = append(hlItems, menuHighlightItem{Key: rowKey, El: row, Selected: active})
						if active || hov {
							selMix := float32(0)
							if active {
								selMix = 1
							}
							row.Draw(func(pt *ui.Painter, r ui.Rect) {
								if hlActive {
									return
								}
								paintDirHL(pt, r, 0, selMix, 1)
							})
						}
						row.Children(func() {
							ic := kubai.Folder()
							if entry.isUp {
								ic = kubai.CornerLeftUp()
							}
							ui.Icon(c, ic).FontSize(15).TextColor(p.IconMuted).Shrink(0)
							ui.Text(c, entry.name).FontSize(13.5).FontWeight(480).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							if entry.hint != "" {
								ui.Text(c, entry.hint).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
							}
						}).OnClick(func() { s.enterDirRow(entry) })
					}
				})
				if len(hlItems) > 0 {
					activeKey, fromKbd := resolveMenuActiveHighlight(listCol, "picker-dir-hl", selectedKey, hoveredKey)
					hlSnap := attachSlidingMenuHighlight(listCol, "picker-dir-hl", activeKey, hlItems, menuHighlightOpts{
						ReduceMotion:      reduceMotion,
						Instant:           instant || p.Transition.Duration < 0,
						KeyboardTriggered: fromKbd,
					}, paintDirHL)
					hlActive = hlSnap.Active
				}
			})
		}
	})

	// Footer: [↑] [↓] 移动  ([Enter] 进入 when highlighted)  [Backspace] 返回  [Esc] 关闭      在 文件资源管理器 中打开
	ui.Row(c).FillWidth().Height(40).Padding(0, 14).Gap(10).AlignItems(ui.Center).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		s.pickerKeyHintPair(c, p, []string{"↑", "↓"}, s.tr("Move"))
		if hasHighlighted {
			s.pickerKeyHintPair(c, p, []string{"Enter"}, s.tr("Enter folder"))
		}
		s.pickerKeyHintPair(c, p, []string{"Backspace"}, s.tr("Back"))
		s.pickerKeyHintPair(c, p, []string{"Esc"}, s.tr("Close"))
		ui.Spacer(c)

		openLabel := s.tr("Open in File Explorer")
		if runtime.GOOS == "darwin" {
			openLabel = s.tr("Open in Finder")
		} else if runtime.GOOS != "windows" {
			openLabel = s.tr("Open in File Manager")
		}
		nativeBtn := ui.ButtonBase(c.Key("picker-open-native-fm")).Label(openLabel).
			Height(26).Padding(0, 8).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
		if nativeBtn.Hovered() {
			nativeBtn.Background(p.SurfaceHover)
		}
		nativeBtn.Children(func() {
			ui.Text(c, openLabel).FontSize(12).FontWeight(500).TextColor(p.TextMuted).SingleLine()
		}).OnClick(func() { s.openNativeFolderDialog(false) })
	})
}

func (s *desktop) projectPickerCreateView(c *ui.Context, p palette) {
	name := strings.TrimSpace(s.picker.nameOrURL)
	canCreate := name != "" && !s.picker.submitting

	// Top input bar: ← | Project name | [创建 [Enter]]
	ui.Row(c).FillWidth().Height(50).Padding(0, 12, 0, 14).Gap(8).AlignItems(ui.Center).Children(func() {
		s.pickerHeaderBackBtn(c, p, func() { s.enterPickerMode(pickerModeSources) })
		ui.Column(c).Grow(1).MinWidth(0).Children(func() {
			in := glassFieldInput(c.Key("picker-create-name"), p, &s.picker.nameOrURL, field.InputProps{
				Placeholder: s.tr("Project name (e.g. my-app)"),
				Variant:     field.InputBorderless,
				Size:        ltheme.Middle,
			}).FontSize(14).LineHeight(1.45).MinHeight(30).Label(s.tr("Project name"))
			if s.picker.needFocus {
				s.picker.needFocus = false
				in.Focus()
			}
			if in.Changed() {
				s.picker.submitErr = ""
			}
			in.OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyEnter:
					if canCreate {
						s.submitCreateProject()
						return true
					}
				case ui.KeyBackspace:
					if key.Text() == "" {
						s.enterPickerMode(pickerModeSources)
						return true
					}
				case ui.KeyEscape:
					s.closeProjectPicker()
					return true
				}
				return false
			})
		})
		s.pickerSubmitKeyBtn(c, p, "picker-create-btn", s.tr("Create"), "Enter", s.picker.submitting, !canCreate, s.submitCreateProject)
	})

	s.pickerDestAndErrorBody(c, p, s.tr("Create in"), func() string {
		if name == "" {
			return ""
		}
		return strings.TrimRight(toSlashPath(s.picker.destParent), "/") + "/" + name
	}())

	ui.Row(c).FillWidth().Height(40).Padding(0, 14).Gap(12).AlignItems(ui.Center).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		s.pickerKeyHintPair(c, p, []string{"Enter"}, s.tr("Create"))
		s.pickerKeyHintPair(c, p, []string{"Backspace"}, s.tr("Back"))
		s.pickerKeyHintPair(c, p, []string{"Esc"}, s.tr("Close"))
	})
}

func (s *desktop) projectPickerCloneView(c *ui.Context, p palette, isGitHub bool) {
	raw := strings.TrimSpace(s.picker.nameOrURL)
	canClone := raw != "" && !s.picker.submitting
	placeholder := s.tr("https://github.com/owner/repo.git")
	if isGitHub {
		placeholder = s.tr("owner/repo (e.g. org/vortex)")
	}

	ui.Row(c).FillWidth().Height(50).Padding(0, 12, 0, 14).Gap(8).AlignItems(ui.Center).Children(func() {
		s.pickerHeaderBackBtn(c, p, func() { s.enterPickerMode(pickerModeSources) })
		ui.Column(c).Grow(1).MinWidth(0).Children(func() {
			in := glassFieldInput(c.Key("picker-clone-url"), p, &s.picker.nameOrURL, field.InputProps{
				Placeholder: placeholder,
				Variant:     field.InputBorderless,
				Size:        ltheme.Middle,
			}).FontSize(14).LineHeight(1.45).MinHeight(30).Label(placeholder)
			if s.picker.needFocus {
				s.picker.needFocus = false
				in.Focus()
			}
			if in.Changed() {
				s.picker.submitErr = ""
			}
			in.OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyEnter:
					if canClone {
						s.submitCloneProject()
						return true
					}
				case ui.KeyBackspace:
					if key.Text() == "" {
						s.enterPickerMode(pickerModeSources)
						return true
					}
				case ui.KeyEscape:
					s.closeProjectPicker()
					return true
				}
				return false
			})
		})
		s.pickerSubmitKeyBtn(c, p, "picker-clone-btn", s.tr("Clone"), "Enter", s.picker.submitting, !canClone, s.submitCloneProject)
	})

	preview := ""
	if _, repoName, err := workspace.NormalizeCloneURL(raw); err == nil {
		preview = strings.TrimRight(toSlashPath(s.picker.destParent), "/") + "/" + repoName
	}
	s.pickerDestAndErrorBody(c, p, s.tr("Clone into"), preview)

	ui.Row(c).FillWidth().Height(40).Padding(0, 14).Gap(12).AlignItems(ui.Center).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		s.pickerKeyHintPair(c, p, []string{"Enter"}, s.tr("Clone"))
		s.pickerKeyHintPair(c, p, []string{"Backspace"}, s.tr("Back"))
		s.pickerKeyHintPair(c, p, []string{"Esc"}, s.tr("Close"))
	})
}

func (s *desktop) pickerDestAndErrorBody(c *ui.Context, p palette, destLabel, previewPath string) {
	ui.Column(c).FillWidth().Padding(8, 14, 14, 14).Gap(10).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Text(c, destLabel).FontSize(12).FontWeight(500).TextColor(p.TextSubtle).Shrink(0)
			ui.Column(c).Grow(1).MinWidth(0).Children(func() {
				glassFieldInput(c.Key("picker-dest-parent"), p, &s.picker.destParent, field.InputProps{
					Placeholder: s.defaultProjectParentDir(),
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				}).Font(p.CodeFont).FontSize(12).LineHeight(1.4).MinHeight(22).Label(destLabel)
			})
			lobeBtn(c, p, "picker-browse-parent", s.tr("Browse…"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    kubai.FolderOpen(),
			}).OnClick(func() { s.openNativeFolderDialog(true) })
		})

		if previewPath != "" {
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.FolderGit2()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, previewPath).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
			})
		}

		if s.picker.submitErr != "" {
			s.pushErrorToast(s.picker.submitErr)
			s.picker.submitErr = ""
		}
	})
}

func (s *desktop) pickerHeaderBackBtn(c *ui.Context, p palette, onBack func()) {
	btn := ui.ButtonBase(c.Key("picker-back")).Label(s.tr("Back")).
		Size(26, 26).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if btn.Hovered() {
		btn.Background(p.SurfaceHover)
	}
	btn.Children(func() {
		ui.Icon(c, kubai.ArrowLeft()).FontSize(15).TextColor(p.TextMuted)
	}).OnClick(onBack)
}

func (s *desktop) pickerSubmitKeyBtn(c *ui.Context, p palette, key, label, shortcut string, loading, disabled bool, onClick func()) {
	if shortcut == "" {
		shortcut = "Enter"
	}
	if p.Nebula {
		btn := ui.ButtonBase(c.Key(key)).Label(label).
			Height(30).Padding(0, 8, 0, 12).Gap(6).Radius(8).AlignItems(ui.Center).Shrink(0).
			Disabled(disabled).Transition(p.Transition)
		if disabled {
			btn.Background(p.SurfaceHover).Opacity(0.45).Cursor(ui.CursorNotAllowed)
		} else {
			btn.Cursor(ui.CursorPointer)
			hov := btn.Hovered()
			prs := btn.Pressed()
			btn.Draw(func(pt *ui.Painter, r ui.Rect) {
				c0, c1 := p.SendGrad[0], p.SendGrad[1]
				if prs {
					c0 = c0.Mix(ui.RGB(0, 0, 0), 0.10)
					c1 = c1.Mix(ui.RGB(0, 0, 0), 0.10)
				} else if hov {
					c0 = c0.Mix(ui.RGB(255, 255, 255), 0.08)
					c1 = c1.Mix(ui.RGB(255, 255, 255), 0.08)
				}
				pt.Shadow(r, 8, 0, 2, 12, 0, p.SendGrad[0].Alpha(0.28))
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 135,
					Stops: []ui.GradientStop{
						{Color: c0, At: 0},
						{Color: c1, At: 1},
					},
				}, 8)
			})
		}
		fg := ui.Hex("#FFFFFF")
		kbdBg := ui.RGBA(255, 255, 255, 0.18)
		kbdBd := ui.RGBA(255, 255, 255, 0.25)
		if disabled {
			fg = p.TextSubtle
			kbdBg = p.Surface
			kbdBd = p.BorderSubtle
		}
		btn.Children(func() {
			if loading {
				feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
			}
			ui.Text(c, label).FontSize(12.5).FontWeight(600).TextColor(fg).SingleLine()
			ui.Box(c).Padding(1, 5).Radius(5).Background(kbdBg).Border(1, kbdBd).Children(func() {
				ui.Text(c, shortcut).Font(p.CodeFont).FontSize(10.5).FontWeight(540).TextColor(fg).SingleLine()
			})
		}).OnClick(onClick)
		return
	}
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(30).Padding(0, 6, 0, 10).Gap(6).Radius(8).AlignItems(ui.Center).Shrink(0).
		Background(p.Canvas).Border(1, p.Border).Disabled(disabled).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.5)
	} else if btn.Hovered() {
		btn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
	}
	btn.Children(func() {
		if loading {
			feedback.Spin(c, feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
		}
		ui.Text(c, label).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine()
		ui.Box(c).Padding(1, 5).Radius(5).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
			ui.Text(c, shortcut).FontSize(11).FontWeight(500).TextColor(p.TextMuted).SingleLine()
		})
	}).OnClick(onClick)
}

func (s *desktop) pickerKeyHintPair(c *ui.Context, p palette, keys []string, label string) {
	ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
		for _, k := range keys {
			ui.Box(c).MinWidth(20).Height(20).Padding(0, 5).Radius(5).Center().
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				ui.Text(c, k).FontSize(11).FontWeight(500).TextColor(p.TextMuted).SingleLine()
			})
		}
		ui.Text(c, label).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
	})
}
