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
	"unicode/utf8"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
	"kephal/internal/workspace"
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
	focusDest bool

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

	// Reactive input signals kept in lockstep with the plain string fields above.
	sourceQuerySig *ui.Signal[string]
	pathInputSig   *ui.Signal[string]
	nameOrURLSig   *ui.Signal[string]
	destParentSig  *ui.Signal[string]
}

func (p *projectPickerState) ensureSignals() {
	if p.sourceQuerySig == nil {
		p.sourceQuerySig = ui.NewSignal(p.sourceQuery)
	}
	if p.pathInputSig == nil {
		p.pathInputSig = ui.NewSignal(p.pathInput)
	}
	if p.nameOrURLSig == nil {
		p.nameOrURLSig = ui.NewSignal(p.nameOrURL)
	}
	if p.destParentSig == nil {
		p.destParentSig = ui.NewSignal(p.destParent)
	}
}

func (s *desktop) syncPickerSignals() {
	s.picker.ensureSignals()
	if s.picker.sourceQuerySig.Peek() != s.picker.sourceQuery {
		s.picker.sourceQuerySig.Set(s.picker.sourceQuery)
	}
	if s.picker.pathInputSig.Peek() != s.picker.pathInput {
		s.picker.pathInputSig.Set(s.picker.pathInput)
	}
	if s.picker.nameOrURLSig.Peek() != s.picker.nameOrURL {
		s.picker.nameOrURLSig.Set(s.picker.nameOrURL)
	}
	if s.picker.destParentSig.Peek() != s.picker.destParent {
		s.picker.destParentSig.Set(s.picker.destParent)
	}
}

func (s *desktop) notifyPickerChanged() {
	s.syncPickerSignals()
	s.bumpPicker()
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
	s.picker.mode = pickerModeSources
	s.picker.sourceQuery = ""
	s.picker.sourceIndex = 0
	s.picker.needFocus = true
	s.picker.focusDest = false
	s.picker.submitting = false
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.initGitPath = ""
	s.setPickerOpen(true)
	s.notifyPickerChanged()
}

func (s *desktop) closeProjectPicker() {
	s.cancelDirScan()
	s.picker.submitting = false
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.initGitPath = ""
	s.setPickerOpen(false)
	s.bumpPicker()
}

func (s *desktop) enterPickerMode(mode projectPickerMode) {
	s.ensurePickerInit()
	s.cancelDirScan()
	s.picker.mode = mode
	s.picker.needFocus = true
	s.picker.focusDest = false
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
	s.notifyPickerChanged()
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
		s.picker.scanGen++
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
		s.notifyPickerChanged()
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
		s.notifyPickerChanged()
		return
	}

	// Cache miss -> cancel any previous scan and schedule an asynchronous bounded ReadDir.
	s.cancelDirScan()
	gen := s.picker.scanGen
	s.picker.scanning = true
	s.picker.exactDirValid = false
	s.picker.visibleDirs = nil
	s.picker.totalMatches = 0
	s.picker.truncatedScan = false
	s.picker.dirIndex = -1
	s.notifyPickerChanged()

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
				s.bumpPicker()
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
			s.bumpPicker()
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

func (p *projectPickerState) allDirMatchesVisible() bool {
	count := len(p.visibleDirs)
	if count > 0 && p.visibleDirs[0].isUp {
		count--
	}
	return !p.truncatedScan && p.totalMatches == count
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

func (s *desktop) browsePickerDirectory(fullPath string) {
	s.picker.pathInput = formatBrowsedDirPath(fullPath)
	s.picker.dirIndex = -1
	s.picker.submitErr = ""
	s.picker.canInitGit = false
	s.picker.needFocus = true
	s.refreshDirBrowser(false)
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
	s.bumpPicker()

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
			s.bumpPicker()
			return
		}
		s.closeProjectPicker()
		s.upsertProjectLocally(proj)
		s.setProject(proj.ID)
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
	s.bumpPicker()

	var proj domain.Project
	s.callQuiet("project.create", app.ProjectCreateParams{
		ParentDir: strings.TrimSpace(s.picker.destParent),
		Name:      name,
	}, &proj, func(err error) {
		s.picker.submitting = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpPicker()
			return
		}
		s.closeProjectPicker()
		s.upsertProjectLocally(proj)
		s.setProject(proj.ID)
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
	s.bumpPicker()

	var proj domain.Project
	s.callQuiet("project.clone", app.ProjectCloneParams{
		URL:       raw,
		ParentDir: strings.TrimSpace(s.picker.destParent),
	}, &proj, func(err error) {
		s.picker.submitting = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpPicker()
			return
		}
		s.closeProjectPicker()
		s.upsertProjectLocally(proj)
		s.setProject(proj.ID)
		s.openNew()
	})
}

func (s *desktop) openNativeFolderDialog(forDestParent bool) {
	mode := s.picker.mode
	title := s.tr("Open project")
	if forDestParent {
		title = s.tr("Choose parent folder")
	}
	go func() {
		paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: s.win, Directory: true, Title: title})
		s.post(func() {
			if !s.picker.open || s.picker.mode != mode {
				return
			}
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			if len(paths) == 0 {
				return
			}
			s.acceptNativePickerDirectory(paths[0], forDestParent)
		})
	}()
}

func (s *desktop) acceptNativePickerDirectory(path string, forDestParent bool) {
	if forDestParent {
		s.picker.destParent = toSlashPath(path)
		s.picker.needFocus = false
		s.picker.focusDest = true
		s.notifyPickerChanged()
		return
	}
	s.browsePickerDirectory(path)
	s.submitLocalProject(path, false)
}

func focusPickerField(in *ui.TextInputElement, value string) {
	in.Focus()
	end := utf8.RuneCountInString(value)
	in.SetTextSelection(end, end)
}

// A held key may outlive the page or folder it originally activated.
func guardPickerKeyRepeats(in *ui.TextInputElement, value *ui.Signal[string]) *ui.TextInputElement {
	in.OnKey(func(ev ui.KeyEvent) bool {
		return ev.Repeat &&
			(ev.Key == ui.KeyEnter || ev.Key == ui.KeyTab || (ev.Key == ui.KeyBackspace && value.Peek() == ""))
	})
	return in
}

func (s *desktop) pickerHeaderInput(key string, value *ui.Signal[string], placeholder, label func() string, icon *ui.SVG) *ui.TextInputElement {
	rx := s.rxInit()
	in := glassFieldInput(s.pal, value, field.InputProps{
		Placeholder: ui.Untrack(placeholder),
		Prefix:      icon,
		Variant:     field.InputOutlined,
		Size:        ltheme.Middle,
	})
	in.Placeholder(placeholder)
	in.Key(key).Label(label).Style(style.FontSize(13.5), style.LineHeight(1.4), style.MinHeight(28))
	if s.picker.needFocus {
		s.picker.needFocus = false
		in.AutoFocus()
		end := utf8.RuneCountInString(value.Peek())
		in.SetTextSelection(end, end)
	}
	ui.Watch(rx.pickerRev.Get, func(_, _ uint64) {
		if s.picker.needFocus {
			s.picker.needFocus = false
			focusPickerField(in, value.Peek())
		}
	})
	return guardPickerKeyRepeats(in, value)
}

// projectPickerModal renders the Spotlight Add Project & Fast Directory Browser.
func (s *desktop) projectPickerModal() {
	rx := s.rxInit()
	s.picker.ensureSignals()

	// Sync DialogBase Escape/backdrop dismissal back to s.picker.open and cancel in-flight scans.
	ui.Watch(rx.pickerOpen.Get, func(open, prev bool) {
		s.picker.open = open
		if prev && !open {
			s.cancelDirScan()
		}
	})

	// Drain any legacy submitErr into the unified top drop-down toast outside the view body.
	ui.Watch(rx.pickerRev.Get, func(_, _ uint64) {
		if s.picker.submitErr != "" && !(s.picker.canInitGit && s.picker.initGitPath != "") {
			msg := s.picker.submitErr
			s.picker.submitErr = ""
			s.pushErrorToast(msg)
		}
	})

	ui.DialogBase(rx.pickerOpen, func(backdrop, panel ui.Element) {
		s.ensurePickerInit()
		s.picker.ensureSignals()

		backdrop.MaterialFunc(func() ui.Material {
			p := s.pal()
			backdropCol := style.RGBA(0, 0, 0, 0.16)
			if p.Nebula {
				backdropCol = nebulaModalBackdropColor(p.Dark)
			} else if p.Dark {
				backdropCol = style.RGBA(0, 0, 0, 0.54)
			}
			return modalScrimGlassMaterial(p, backdropCol, 7)
		}).Style(
			style.Justify(style.Start),
			style.Align(style.Center),
			style.Padding(84, 16, 24, 16),
			style.Dynamic(func() style.Attr {
				return searchModalScrimTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
			}),
		)

		panel.Key("project-picker-dialog").
			MaterialFunc(func() ui.Material {
				return liquidDialogMaterial(s.pal(), false)
			}).
			Style(
				style.Width(560),
				style.MaxWidth(560),
				style.Radius(radiusShell),
				style.BorderWidth(shellBorderInset),
				style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 16, Blur: 40, Spread: 0, Color: liquidGlassShadow(p)}),
						searchModalSurfaceTransition(p, s.reduceMotion(), s.themeWaveActive(), false),
					)
				}),
			).
			Children(func() {
				modeMemo := ui.NewMemo(func() projectPickerMode {
					_ = rx.pickerRev.Get()
					return s.picker.mode
				})
				host := ui.Column().Key("project-picker-page-host").Style(style.Width(style.Fill), style.Overflow(style.Clip))
				s.applyTabContentReveal(
					host,
					"project-picker-page-motion",
					func() string { return fmt.Sprintf("project-picker-page-%d", modeMemo.Get()) },
					func() int { return int(modeMemo.Get()) },
					sidePanelOpenDur,
					16,
					true,
					s.reduceMotion,
				)
				host.Children(func() {
					ui.Dynamic(func() {
						mode := modeMemo.Get()
						key := fmt.Sprintf("project-picker-page-%d", mode)
						page := ui.Column().Key(key).Style(style.Width(style.Fill))
						page.Children(func() {
							switch mode {
							case pickerModeSources:
								s.projectPickerSourcesView()
							case pickerModeLocal:
								s.projectPickerLocalView()
							case pickerModeCreate:
								s.projectPickerCreateView()
							case pickerModeGitURL:
								s.projectPickerCloneView(false)
							case pickerModeGitHub:
								s.projectPickerCloneView(true)
							}
						})
					})
				})
			})
	})
}

type projectSourceSpec struct {
	id       string
	mode     projectPickerMode
	title    string
	desc     string
	keywords string
	icon     *ui.SVG
}

func matchingProjectSources(all []projectSourceSpec, query string) []projectSourceSpec {
	q := strings.ToLower(strings.TrimSpace(query))
	if q == "" {
		return all
	}
	var matches []projectSourceSpec
	for _, src := range all {
		if strings.Contains(strings.ToLower(src.title), q) || strings.Contains(strings.ToLower(src.desc), q) || strings.Contains(src.keywords, q) {
			matches = append(matches, src)
		}
	}
	return matches
}

// Only keyboard selection owns the sliding highlight. Hover gives the pointer
// feedback without implying that Enter will activate a different row.
func (s *desktop) pickerOptionList(
	key string,
	count int,
	selected func() int,
	render func(i int, active func() bool) (string, ui.Element),
) {
	list := ui.Column().Key(key+"-list").Style(style.Width(style.Fill), style.Gap(2))
	glideActive := ui.NewSignal(false)
	items := make([]menuHighlightItem, 0, count)
	itemIDs := make([]string, count)
	paint := func(pt *ui.Painter, rect ui.Rect, _, _, alpha float32) {
		paintGlassRowHighlight(pt, s.palPeek(), rect, radiusMenuRow, 1, alpha)
	}
	list.Children(func() {
		for i := range count {
			idx := i
			isActive := func() bool { return selected() == idx }
			id, row := render(idx, isActive)
			itemIDs[idx] = id
			items = append(items, menuHighlightItem{Key: id, El: row, Selected: true})
			paintElasticPillFallbackReactive(row, isActive, glideActive.Get, 0, func(pt *ui.Painter, rect ui.Rect, alpha float32) {
				paintGlassRowHighlight(pt, s.palPeek(), rect, radiusMenuRow, 1, alpha)
			})
			row.Style(style.Dynamic(func() style.Attr {
				p := s.pal()
				if isActive() {
					return style.Of(
						style.Background(style.Transparent),
						style.BorderColor(style.Transparent),
					)
				}
				attrs := []style.Attr{
					style.Background(style.Transparent),
					style.BorderColor(style.Transparent),
					style.Pressed(
						style.Background(settingsGlassHoverBg(p)),
						style.BorderColor(settingsGlassHoverBorder(p)),
					),
				}
				if selected() < 0 {
					attrs = append(attrs, style.Hover(style.Background(scaleColorAlpha(settingsGlassHoverBg(p), 0.45))))
				}
				return style.Of(attrs...)
			}))
		}
	})
	activeKeyFn := func() string {
		sel := selected()
		if sel >= 0 && sel < len(itemIDs) {
			return itemIDs[sel]
		}
		return ""
	}
	attachSlidingMenuHighlightReactive(
		list,
		key+"-hl",
		activeKeyFn,
		func() []menuHighlightItem { return items },
		func() menuHighlightOpts {
			p := s.pal()
			return menuHighlightOpts{
				Radius:            radiusMenuRow,
				ReduceMotion:      s.reduceMotion(),
				Instant:           s.themeWaveActive() || p.InstantTransition,
				KeyboardTriggered: true,
			}
		},
		glideActive,
		paint,
	)
	ui.Watch(selected, func(sel, _ int) {
		if sel >= 0 && sel < len(items) {
			items[sel].El.ScrollIntoView(ui.ScrollIntoViewOptions{})
		}
	})
}

func (s *desktop) projectPickerSourceSpecs() []projectSourceSpec {
	return []projectSourceSpec{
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
}

func (s *desktop) projectPickerSourcesView() {
	rx := s.rxInit()
	s.picker.ensureSignals()

	ui.Row().Style(style.Width(style.Fill), style.Height(52), style.Padding(0, 12), style.Gap(8), style.Align(style.Center)).Children(func() {
		s.pickerHeaderBackBtn(s.closeProjectPicker)
		ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
			label := s.trSig("Search…")
			in := s.pickerHeaderInput("picker-source-search", s.picker.sourceQuerySig, label, label, kubai.Search())
			in.OnChange(func() {
				s.picker.sourceQuery = s.picker.sourceQuerySig.Peek()
				s.picker.sourceIndex = 0
				s.bumpPicker()
			}).OnTextKey(func(key ui.TextKey) bool {
				allSources := s.projectPickerSourceSpecs()
				sources := matchingProjectSources(allSources, key.Text())
				if key.Text() != s.picker.sourceQuery {
					s.picker.sourceQuery = key.Text()
					s.picker.sourceIndex = 0
					s.bumpPicker()
				}
				switch key.Key {
				case ui.KeyDown:
					s.picker.sourceIndex = max(0, min(s.picker.sourceIndex+1, len(sources)-1))
					s.bumpPicker()
					return true
				case ui.KeyUp:
					s.picker.sourceIndex = max(0, s.picker.sourceIndex-1)
					s.bumpPicker()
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

	// Key only on query + language so arrow-key selection changes glide without rebuilding rows.
	listKeyMemo := ui.NewMemo(func() string {
		_ = rx.language.Get()
		q := strings.TrimSpace(s.picker.sourceQuerySig.Get())
		return q + "\x00" + rx.language.Get()
	})

	ui.Column().Style(style.Width(style.Fill), style.Padding(4, 10, 12, 10), style.Gap(2)).Children(func() {
		ui.Text(s.trSig("Sources")).Style(
			style.FontSize(12),
			style.FontWeight(500),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			style.Padding(4, 8, 6, 8),
		)
		ui.Dynamic(func() {
			_ = listKeyMemo.Get()
			q := strings.TrimSpace(s.picker.sourceQuerySig.Get())
			sources := matchingProjectSources(s.projectPickerSourceSpecs(), q)
			p0 := s.palPeek()
			rm0 := s.reduceMotionPeek()
			instant0 := s.themeWaveActivePeek()
			rowTr0 := searchResultRowTransition(p0, rm0, instant0)
			emitSearchFilterSnapshot("picker-sources", searchFilterSnapshot{
				Query:         q,
				ResultCount:   len(sources),
				RowTransition: rowTr0,
				ReduceMotion:  rm0,
			})
			if len(sources) == 0 {
				ui.Text(s.trSig("No matching sources")).Key("picker-src-empty").Style(
					style.FontSize(13),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.Padding(16, 10),
					style.Dynamic(func() style.Attr {
						return searchEmptyStateTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
					}),
				)
				return
			}
			srcCount := len(sources)
			selectedIdxFn := func() int {
				_ = rx.pickerRev.Get()
				return max(0, min(s.picker.sourceIndex, srcCount-1))
			}
			s.pickerOptionList("picker-sources", srcCount, selectedIdxFn, func(i int, active func() bool) (string, ui.Element) {
				item := sources[i]
				row := ui.ButtonBase().Key(item.id).Label(item.title).KeepFocus().Group().Style(
					style.Width(style.Fill),
					style.MinHeight(52),
					style.Padding(6, 10),
					style.Gap(10),
					style.Radius(radiusMenuRow),
					style.Align(style.Center),
					style.Justify(style.Start),
					style.BorderWidth(1),
					style.BorderColor(style.Transparent),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						return searchResultRowTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
					}),
				)
				row.Children(func() {
					iconColorAttr := style.Dynamic(func() style.Attr {
						p := s.pal()
						if active() {
							return style.TextColor(p.Accent)
						}
						return style.Of(
							style.TextColor(p.IconMuted),
							style.GroupHover(style.TextColor(p.Text)),
						)
					})
					ui.Box().Style(
						style.Width(30),
						style.Height(30),
						style.Radius(radiusControl),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.NoShrink(true),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.Background(settingsGlassControlBg(p, false)),
								style.BorderColor(settingsGlassCardBorder(p)),
							)
						}),
					).Children(func() {
						ui.Icon(item.icon).Style(style.FontSize(15), iconColorAttr)
					})
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
						ui.Text(item.title).Style(
							style.FontSize(13.5),
							style.FontWeight(580),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true),
						)
						ui.Text(item.desc).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true),
							style.Ellipsis("…"),
						)
					})
					ui.Icon(kubai.ChevronRight()).Style(style.FontSize(13), iconColorAttr, style.NoShrink(true))
				})
				onSingleActivation(row, func() { s.enterPickerMode(item.mode) })
				return item.id, row
			})
		})
	})

	s.pickerFooter().Children(func() {
		s.pickerKeyHintPair([]string{"↑", "↓"}, s.trSig("Move"))
		s.pickerKeyHintPair([]string{"Enter"}, s.trSig("Select"))
		s.pickerKeyHintPair([]string{"Esc"}, s.trSig("Close"))
	})
}

func (s *desktop) projectPickerLocalView() {
	rx := s.rxInit()
	s.picker.ensureSignals()

	pathPlaceholder := func() string {
		_ = rx.language.Get()
		if runtime.GOOS == "windows" {
			return s.tr("Type a folder path (e.g. D:/code)")
		}
		return s.tr("Type a folder path (e.g. ~/Projects)")
	}

	ui.Row().Style(style.Width(style.Fill), style.Height(52), style.Padding(0, 12), style.Gap(8), style.Align(style.Center)).Children(func() {
		s.pickerHeaderBackBtn(func() { s.enterPickerMode(pickerModeSources) })
		ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
			in := s.pickerHeaderInput("picker-local-path", s.picker.pathInputSig, pathPlaceholder, s.trSig("Folder path"), kubai.FolderOpen())
			in.OnChange(func() {
				s.picker.pathInput = s.picker.pathInputSig.Peek()
				s.picker.submitErr = ""
				s.picker.canInitGit = false
				s.picker.dirIndex = -1
				s.refreshDirBrowser(true)
			}).OnTextKey(func(key ui.TextKey) bool {
				// Committed text may arrive before the frame which updates the row list.
				if live := key.Text(); live != s.picker.pathInput {
					s.picker.pathInput = live
					s.picker.pathInputSig.Set(live)
					s.picker.dirIndex = -1
					s.picker.canInitGit = false
					s.refreshDirBrowser(true)
				}
				switch key.Key {
				case ui.KeyDown:
					s.picker.dirIndex = min(s.picker.dirIndex+1, len(s.picker.visibleDirs)-1)
					s.bumpPicker()
					return true
				case ui.KeyUp:
					s.picker.dirIndex = max(-1, s.picker.dirIndex-1)
					s.bumpPicker()
					return true
				case ui.KeyTab:
					if key.Mods != 0 {
						return false
					}
					if s.hasHighlightedDir() {
						s.browsePickerDirectory(s.picker.visibleDirs[s.picker.dirIndex].fullPath)
						key.SetText(s.picker.pathInput)
						return true
					}
					if !s.picker.allDirMatchesVisible() {
						return true
					}
					q := parseDirQuery(s.picker.pathInput, s.picker.homeDir)
					if name, fullPath, complete := tabCompleteDir(s.picker.visibleDirs, q.prefix); name != "" {
						if complete {
							s.browsePickerDirectory(fullPath)
							key.SetText(s.picker.pathInput)
						} else if !q.isRootList {
							next := q.parentSlash + name
							s.picker.pathInput = next
							s.picker.pathInputSig.Set(next)
							s.picker.dirIndex = -1
							s.picker.needFocus = true
							key.SetText(next)
							s.refreshDirBrowser(false)
						}
						return true
					}
					return true
				case ui.KeyEnter:
					if key.Mods == ui.Cmd {
						if target := s.resolveLocalSubmitPath(); target != "" {
							s.submitLocalProject(target, false)
						}
						return true
					}
					if key.Mods != 0 {
						return false
					}
					if s.hasHighlightedDir() {
						s.browsePickerDirectory(s.picker.visibleDirs[s.picker.dirIndex].fullPath)
						key.SetText(s.picker.pathInput)
					} else if s.picker.exactDirValid {
						s.submitLocalProject(s.resolveLocalSubmitPath(), false)
					} else if !s.picker.truncatedScan && s.picker.totalMatches == 1 && len(s.picker.visibleDirs) == 1 && !s.picker.visibleDirs[0].isUp {
						s.browsePickerDirectory(s.picker.visibleDirs[0].fullPath)
						key.SetText(s.picker.pathInput)
					}
					return true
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

		addShortcutFn := func() string {
			_ = rx.pickerRev.Get()
			if s.hasHighlightedDir() || !s.picker.exactDirValid {
				if ui.Cmd == ui.Super {
					return "⌘ Enter"
				}
				return "Ctrl Enter"
			}
			return "Enter"
		}
		submittingFn := func() bool {
			_ = rx.pickerRev.Get()
			return s.picker.submitting
		}
		addDisabledFn := func() bool {
			_ = rx.pickerRev.Get()
			_ = s.picker.pathInputSig.Get()
			return s.resolveLocalSubmitPath() == ""
		}
		s.pickerSubmitKeyBtn("picker-local-add", s.trSig("Add"), addShortcutFn, submittingFn, addDisabledFn, func() {
			s.submitLocalProject(s.resolveLocalSubmitPath(), false)
		})
	})

	ui.Show(func() bool {
		_ = rx.pickerRev.Get()
		return s.picker.canInitGit && s.picker.initGitPath != ""
	}, func() {
		ui.Row().Style(
			style.Width(style.Fill),
			style.Padding(8, 14),
			style.Gap(10),
			style.Align(style.Center),
			style.BorderWidth(1, 0, 1, 0),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.Background(settingsGlassTrackBg(p)),
					style.BorderColor(settingsGlassCardBorder(p)),
				)
			}),
		).Children(func() {
			ui.Icon(kubai.FolderGit2()).Style(
				style.FontSize(14),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				style.NoShrink(true),
			)
			ui.Text(s.trSig("This folder is not a Git repository with an initial commit yet.")).Style(
				style.FontSize(12),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				style.Grow(1),
				style.MinWidth(0),
			)
			ui.Dynamic(func() {
				_ = rx.pickerRev.Get()
				_ = rx.language.Get()
				initBtn := settingsGlassButton(s.pal(), "picker-init-git-add", s.tr("Initialize Git & Add"), kubai.FolderGit2(), false, s.picker.submitting, false, nil)
				onSingleActivation(initBtn, func() { s.submitLocalProject(s.picker.initGitPath, true) })
			})
		})
	})

	// Directory list section ("目录")
	results := ui.Column().Key("picker-local-results").Style(style.Width(style.Fill), style.Padding(4, 10, 10, 10), style.Gap(2))
	listHeight := ui.NewSignal[float32](34)

	// Structural key of the directory listing (changes when scan state or items change, NOT when dirIndex moves).
	dirListKeyMemo := ui.NewMemo(func() string {
		_ = rx.pickerRev.Get()
		_ = s.picker.pathInputSig.Get()
		_ = rx.language.Get()
		var b strings.Builder
		if s.picker.scanning {
			b.WriteString("S:")
		} else {
			b.WriteString("R:")
		}
		parent := parseDirQuery(s.picker.pathInput, s.picker.homeDir).parentDir
		b.WriteString(cacheKeyForDir(parent))
		for _, item := range s.picker.visibleDirs {
			b.WriteByte('|')
			b.WriteString(item.fullPath)
			if item.isUp {
				b.WriteString(":up")
			}
			b.WriteByte(':')
			b.WriteString(item.hint)
		}
		return b.String()
	})

	results.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Padding(4, 8, 6, 8), style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Text(s.trSig("Directories")).Style(
				style.FontSize(12),
				style.FontWeight(500),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
			ui.Spacer()
			ui.Show(func() bool {
				_ = rx.pickerRev.Get()
				return s.picker.scanning
			}, func() {
				feedback.Spin(feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
			})
			ui.Show(func() bool {
				_ = rx.pickerRev.Get()
				return !s.picker.scanning && !s.picker.allDirMatchesVisible()
			}, func() {
				ui.Text(s.trSig("Keep typing to narrow results")).Style(
					style.FontSize(11),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
			})
		})

		ui.Dynamic(func() {
			_ = dirListKeyMemo.Get()
			p0 := s.palPeek()
			rm0 := s.reduceMotionPeek()
			instant0 := s.themeWaveActivePeek()
			rowTr0 := searchResultRowTransition(p0, rm0, instant0)
			emitSearchFilterSnapshot("picker-local", searchFilterSnapshot{
				Query:         strings.TrimSpace(s.picker.pathInput),
				ResultCount:   len(s.picker.visibleDirs),
				RowTransition: rowTr0,
				ReduceMotion:  rm0,
			})

			if s.picker.scanning {
				ui.Box().Key("picker-dir-pending").Style(
					style.Width(style.Fill),
					style.Height(listHeight.Get),
				)
				return
			}
			dirs := append([]dirRowItem(nil), s.picker.visibleDirs...)
			if len(dirs) == 0 {
				ui.Text(s.trSig("No matching directories")).Key("picker-dir-empty").Style(
					style.FontSize(12.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.Padding(10, 10),
					style.Dynamic(func() style.Attr {
						return searchEmptyStateTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
					}),
				)
				return
			}
			parent := parseDirQuery(s.picker.pathInput, s.picker.homeDir).parentDir
			scroll := ui.ScrollView().Key("picker-dir-scroll-"+cacheKeyForDir(parent)).Style(
				style.MaxHeight(260),
				style.Width(style.Fill),
				style.Padding(0, scrollbarCompactGutter, 0, 0),
			).ScrollbarInsets(style.Pad(2, 0, 2, 0))
			scrollSize := scroll.Size()
			ui.Watch(scrollSize.Get, func(sz, _ ui.Size) {
				if sz.Height > 0 {
					listHeight.Set(sz.Height)
				}
			})
			dirIdxFn := func() int {
				_ = rx.pickerRev.Get()
				if s.picker.dirIndex >= 0 && s.picker.dirIndex < len(dirs) {
					return s.picker.dirIndex
				}
				return -1
			}
			scroll.Children(func() {
				s.pickerOptionList("picker-dir", len(dirs), dirIdxFn, func(i int, active func() bool) (string, ui.Element) {
					entry := dirs[i]
					key := "dir-row-" + entry.fullPath
					icon := kubai.Folder()
					if entry.isUp {
						key = "dir-up-" + entry.fullPath
						icon = kubai.CornerLeftUp()
					}
					row := ui.ButtonBase().Key(key).Label(entry.name).KeepFocus().Group().Style(
						style.Width(style.Fill),
						style.Height(34),
						style.Padding(0, 10),
						style.Gap(9),
						style.Radius(radiusMenuRow),
						style.Align(style.Center),
						style.Justify(style.Start),
						style.BorderWidth(1),
						style.BorderColor(style.Transparent),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							return searchResultRowTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
						}),
					)
					row.Children(func() {
						iconColorAttr := style.Dynamic(func() style.Attr {
							p := s.pal()
							if active() {
								return style.TextColor(p.Accent)
							}
							return style.Of(
								style.TextColor(p.IconMuted),
								style.GroupHover(style.TextColor(p.Text)),
							)
						})
						ui.Icon(icon).Style(style.FontSize(15), iconColorAttr, style.NoShrink(true))
						ui.Text(entry.name).Style(
							style.FontSize(13.5),
							style.FontWeight(480),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true),
							style.Ellipsis("…"),
							style.Grow(1),
							style.MinWidth(0),
						)
						if entry.hint != "" {
							ui.Text(entry.hint).Style(
								style.FontSize(11),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true),
								style.NoShrink(true),
							)
						}
						ui.Icon(kubai.ChevronRight()).Style(
							style.FontSize(13),
							iconColorAttr,
							style.Opacity(0),
							style.GroupHover(style.Opacity(1)),
							style.NoShrink(true),
						)
					})
					onSingleActivation(row, func() { s.browsePickerDirectory(entry.fullPath) })
					return key, row
				})
			})
		})
	})

	s.pickerFooter().Children(func() {
		s.pickerKeyHintPair([]string{"↑", "↓"}, s.trSig("Move"))
		ui.Show(func() bool {
			_ = rx.pickerRev.Get()
			return s.hasHighlightedDir()
		}, func() {
			s.pickerKeyHintPair([]string{"Enter"}, s.trSig("Enter folder"))
		})
		s.pickerKeyHintPair([]string{"Tab"}, s.trPairSig("Complete", "补全"))
		s.pickerKeyHintPair([]string{"Esc"}, s.trSig("Close"))
		ui.Spacer()

		ui.Dynamic(func() {
			_ = rx.language.Get()
			openLabel := s.tr("Open in File Explorer")
			if runtime.GOOS == "darwin" {
				openLabel = s.tr("Open in Finder")
			} else if runtime.GOOS != "windows" {
				openLabel = s.tr("Open in File Manager")
			}
			nativeBtn := settingsGlassButton(s.pal(), "picker-open-native-fm", openLabel, kubai.FolderOpen(), false, false, false, nil)
			onSingleActivation(nativeBtn, func() { s.openNativeFolderDialog(false) })
		})
	})
}

func (s *desktop) projectPickerCreateView() {
	rx := s.rxInit()
	s.picker.ensureSignals()

	submittingFn := func() bool {
		_ = rx.pickerRev.Get()
		return s.picker.submitting
	}
	disabledFn := func() bool {
		_ = rx.pickerRev.Get()
		return strings.TrimSpace(s.picker.nameOrURLSig.Get()) == "" || s.picker.submitting
	}

	// Top input bar: ← | Project name | [创建 [Enter]]
	ui.Row().Style(style.Width(style.Fill), style.Height(52), style.Padding(0, 12), style.Gap(8), style.Align(style.Center)).Children(func() {
		s.pickerHeaderBackBtn(func() { s.enterPickerMode(pickerModeSources) })
		ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
			in := s.pickerHeaderInput(
				"picker-create-name",
				s.picker.nameOrURLSig,
				s.trSig("Project name (e.g. my-app)"),
				s.trSig("Project name"),
				kubai.FolderGit2(),
			)
			in.OnChange(func() {
				s.picker.nameOrURL = s.picker.nameOrURLSig.Peek()
				s.picker.submitErr = ""
				s.bumpPicker()
			}).OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyEnter:
					s.picker.nameOrURL = key.Text()
					if strings.TrimSpace(s.picker.nameOrURL) != "" && !s.picker.submitting {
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
		s.pickerSubmitKeyBtn("picker-create-btn", s.trSig("Create"), func() string { return "Enter" }, submittingFn, disabledFn, s.submitCreateProject)
	})

	s.pickerDestAndErrorBody(s.trSig("Create in"), func() string {
		name := strings.TrimSpace(s.picker.nameOrURLSig.Get())
		if name == "" {
			return ""
		}
		return strings.TrimRight(toSlashPath(s.picker.destParentSig.Get()), "/") + "/" + name
	})

	s.pickerFooter().Children(func() {
		s.pickerKeyHintPair([]string{"Enter"}, s.trSig("Create"))
		ui.Show(func() bool { return strings.TrimSpace(s.picker.nameOrURLSig.Get()) == "" }, func() {
			s.pickerKeyHintPair([]string{"Backspace"}, s.trSig("Back"))
		})
		s.pickerKeyHintPair([]string{"Esc"}, s.trSig("Close"))
	})
}

func (s *desktop) projectPickerCloneView(isGitHub bool) {
	rx := s.rxInit()
	s.picker.ensureSignals()

	submittingFn := func() bool {
		_ = rx.pickerRev.Get()
		return s.picker.submitting
	}
	disabledFn := func() bool {
		_ = rx.pickerRev.Get()
		return strings.TrimSpace(s.picker.nameOrURLSig.Get()) == "" || s.picker.submitting
	}
	placeholderFn := s.trSig("https://github.com/owner/repo.git")
	if isGitHub {
		placeholderFn = s.trSig("owner/repo (e.g. org/kephal)")
	}

	ui.Row().Style(style.Width(style.Fill), style.Height(52), style.Padding(0, 12), style.Gap(8), style.Align(style.Center)).Children(func() {
		s.pickerHeaderBackBtn(func() { s.enterPickerMode(pickerModeSources) })
		ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
			in := s.pickerHeaderInput("picker-clone-url", s.picker.nameOrURLSig, placeholderFn, placeholderFn, kubai.Link2())
			in.OnChange(func() {
				s.picker.nameOrURL = s.picker.nameOrURLSig.Peek()
				s.picker.submitErr = ""
				s.bumpPicker()
			}).OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyEnter:
					s.picker.nameOrURL = key.Text()
					if strings.TrimSpace(s.picker.nameOrURL) != "" && !s.picker.submitting {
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
		s.pickerSubmitKeyBtn("picker-clone-btn", s.trSig("Clone"), func() string { return "Enter" }, submittingFn, disabledFn, s.submitCloneProject)
	})

	s.pickerDestAndErrorBody(s.trSig("Clone into"), func() string {
		raw := strings.TrimSpace(s.picker.nameOrURLSig.Get())
		if _, repoName, err := workspace.NormalizeCloneURL(raw); err == nil {
			return strings.TrimRight(toSlashPath(s.picker.destParentSig.Get()), "/") + "/" + repoName
		}
		return ""
	})

	s.pickerFooter().Children(func() {
		s.pickerKeyHintPair([]string{"Enter"}, s.trSig("Clone"))
		ui.Show(func() bool { return strings.TrimSpace(s.picker.nameOrURLSig.Get()) == "" }, func() {
			s.pickerKeyHintPair([]string{"Backspace"}, s.trSig("Back"))
		})
		s.pickerKeyHintPair([]string{"Esc"}, s.trSig("Close"))
	})
}

func (s *desktop) pickerDestAndErrorBody(destLabel func() string, previewPath func() string) {
	rx := s.rxInit()
	s.picker.ensureSignals()

	ui.Column().Style(
		style.Width(style.Fill),
		style.Padding(8, 14, 14, 14),
		style.Gap(10),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
		style.BorderWidth(1, 0, 0, 0),
	).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Text(destLabel).Style(
				style.FontSize(12),
				style.FontWeight(500),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.NoShrink(true),
			)
			ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
				in := glassFieldInput(s.pal, s.picker.destParentSig, field.InputProps{
					Placeholder: s.defaultProjectParentDir(),
					Variant:     field.InputOutlined,
					Size:        ltheme.Small,
				})
				in.OnChange(func() {
					s.picker.destParent = s.picker.destParentSig.Peek()
				}).OnTextKey(func(key ui.TextKey) bool {
					switch key.Key {
					case ui.KeyEnter:
						if key.Mods != 0 {
							return false
						}
						s.picker.destParent = key.Text()
						s.picker.destParentSig.Set(key.Text())
						if s.picker.mode == pickerModeCreate {
							s.submitCreateProject()
						} else {
							s.submitCloneProject()
						}
						return true
					case ui.KeyEscape:
						s.closeProjectPicker()
						return true
					}
					return false
				})
				guardPickerKeyRepeats(in, s.picker.destParentSig)
				in.Key("picker-dest-parent").Label(destLabel).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(12),
					style.LineHeight(1.4),
					style.MinHeight(22),
				)
				if s.picker.focusDest {
					s.picker.focusDest = false
					in.AutoFocus()
					end := utf8.RuneCountInString(s.picker.destParentSig.Peek())
					in.SetTextSelection(end, end)
				}
				ui.Watch(rx.pickerRev.Get, func(_, _ uint64) {
					if s.picker.focusDest {
						s.picker.focusDest = false
						focusPickerField(in, s.picker.destParentSig.Peek())
					}
				})
			})
			ui.Dynamic(func() {
				_ = rx.language.Get()
				browse := settingsGlassButton(s.pal(), "picker-browse-parent", s.tr("Browse…"), kubai.FolderOpen(), false, false, false, nil)
				onSingleActivation(browse, func() { s.openNativeFolderDialog(true) })
			})
		})

		ui.Show(func() bool { return previewPath() != "" }, func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.FolderGit2()).Style(
					style.FontSize(13),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
					style.NoShrink(true),
				)
				ui.Text(previewPath).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
					style.Ellipsis("…"),
				)
			})
		})
	})
}

func (s *desktop) pickerFooter() ui.Element {
	return ui.Row().Style(
		style.Width(style.Fill),
		style.Height(42),
		style.Padding(0, 12),
		style.Gap(10),
		style.Align(style.Center),
		style.BorderColor(s.palColor(func(p palette) style.Color { return settingsGlassCardBorder(p) })),
		style.BorderWidth(1, 0, 0, 0),
	)
}

func (s *desktop) pickerHeaderBackBtn(onBack func()) {
	btn := ui.ButtonBase().Key("picker-back").Label(s.trSig("Back")).Style(
		style.Width(30),
		style.Height(30),
		style.Radius(radiusControl),
		style.Align(style.Center),
		style.Justify(style.Center),
		style.NoShrink(true),
		style.BorderWidth(1),
		style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			return style.Of(
				style.Background(settingsGlassControlBg(p, false)),
				style.BorderColor(settingsGlassCardBorder(p)),
				style.Hover(style.Background(settingsGlassControlBg(p, true))),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		ui.Icon(kubai.ArrowLeft()).Style(
			style.FontSize(15),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
		)
	})
	onSingleActivation(btn, onBack)
}

func (s *desktop) pickerSubmitKeyBtn(
	key string,
	label, shortcutFn func() string,
	loadingFn, disabledFn func() bool,
	onClick func(),
) {
	isDisabled := func() bool {
		return (disabledFn != nil && disabledFn()) || (loadingFn != nil && loadingFn())
	}
	btn := ui.ButtonBase().Key(key).Label(label).Disabled(isDisabled).Style(
		style.Height(32),
		style.Padding(0, 7, 0, 11),
		style.Gap(6),
		style.Radius(radiusControl),
		style.Align(style.Center),
		style.NoShrink(true),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			dis := isDisabled()
			if !p.Nebula {
				if dis {
					return style.Of(
						style.Background(p.SurfaceHover),
						style.BorderColor(p.BorderSubtle),
						style.TextColor(p.TextSubtle),
						style.Cursor(style.CursorNotAllowed),
						p.TransitionAttr,
					)
				}
				return style.Of(
					style.Background(p.Primary),
					style.BorderColor(style.Transparent),
					style.TextColor(p.PrimaryFg),
					style.Cursor(style.CursorPointer),
					style.Hover(style.Background(p.PrimaryHover)),
					style.Pressed(style.Background(p.PrimaryPressed)),
					p.TransitionAttr,
				)
			}
			if dis {
				offBg := style.RGBA(34, 26, 82, 0.08)
				if (p.Spring || p.Mono) && !p.Dark {
					offBg = style.RGBA(35, 41, 53, 0.08)
				} else if p.Dark {
					offBg = style.RGBA(255, 255, 255, 0.08)
				}
				return style.Of(
					style.Background(offBg),
					style.BorderColor(style.Transparent),
					style.TextColor(p.TextSubtle),
					style.Cursor(style.CursorNotAllowed),
					p.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(style.Transparent),
				style.BorderColor(style.Transparent),
				style.TextColor(style.Hex("#FFFFFF")),
				style.Cursor(style.CursorPointer),
				p.TransitionAttr,
			)
		}),
	)
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := s.palPeek()
		if !p.Nebula || ui.Untrack(isDisabled) {
			return
		}
		c0, c1 := p.SendGrad[0], p.SendGrad[1]
		if pt.Pressed() {
			c0 = c0.Mix(style.Hex("#000000"), 0.14)
			c1 = c1.Mix(style.Hex("#000000"), 0.14)
		} else if pt.Hovered() {
			c0 = c0.Mix(style.Hex("#FFFFFF"), 0.08)
			c1 = c1.Mix(style.Hex("#FFFFFF"), 0.08)
		}
		pt.Shadow(r, radiusControl, 0, 4, 14, 0, p.PrimaryFill.Alpha(0.45))
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Oklab: true,
			Stops: []ui.GradientStop{
				{Color: c0, At: 0},
				{Color: c1, At: 1},
			},
		}, radiusControl)
		paintGlassOpticalSheen(pt, r, [4]float32{radiusControl, radiusControl, radiusControl, radiusControl},
			style.RGBA(255, 255, 255, 0.12),
			style.RGBA(255, 255, 255, 0.36),
		)
	})
	ui.Effect(func() {
		_ = s.pal()
		_ = isDisabled()
		btn.Repaint()
	})
	btn.Children(func() {
		ui.Show(func() bool { return loadingFn != nil && loadingFn() }, func() {
			feedback.Spin(feedback.SpinProps{Variant: feedback.SpinNetwork, Size: ltheme.Small}, nil)
		})
		ui.Text(label).Style(style.FontSize(12.5), style.FontWeight(580), style.SingleLine(true))
		ui.Box().Style(
			style.Height(20),
			style.Padding(0, 5),
			style.Radius(radiusBadge),
			style.Align(style.Center),
			style.Justify(style.Center),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				if isDisabled() {
					return style.Of(
						style.Background(settingsGlassTrackBg(p)),
						style.BorderColor(settingsGlassCardBorder(p)),
					)
				}
				return style.Of(
					style.Background(style.RGBA(255, 255, 255, 0.16)),
					style.BorderColor(style.RGBA(255, 255, 255, 0.30)),
				)
			}),
		).Children(func() {
			ui.Text(shortcutFn).Style(
				style.Font(func() string { return s.pal().CodeFont }),
				style.FontSize(10.5),
				style.FontWeight(540),
				style.SingleLine(true),
			)
		})
	})
	onSingleActivation(btn, onClick)
}

func (s *desktop) pickerKeyHintPair(keys []string, label func() string) {
	ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		for _, k := range keys {
			ui.Box().Style(
				style.MinWidth(20),
				style.Height(20),
				style.Padding(0, 5),
				style.Radius(radiusBadge),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.Background(settingsGlassTrackBg(p)),
						style.BorderColor(settingsGlassCardBorder(p)),
					)
				}),
			).Children(func() {
				ui.Text(k).Style(
					style.FontSize(11),
					style.FontWeight(500),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
				)
			})
		}
		ui.Text(label).Style(
			style.FontSize(11.5),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			style.SingleLine(true),
		)
	})
}
