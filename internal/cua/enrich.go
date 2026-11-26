package cua

import (
	"context"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
)

type procInfo struct {
	PID        int
	ParentPID  int
	Name       string
	Executable string
	Command    string
	Cwd        string
}

var (
	macAppExeRe    = regexp.MustCompile(`^(\/.+?\.app\/Contents\/MacOS\/[^\s]+(?: [^\s]+)*?)(?:\s+\/|\s+-|$)`)
	winAbsPathRe   = regexp.MustCompile(`[A-Za-z]:\\[^\s"]+`)
	posixAbsPathRe = regexp.MustCompile(`\/[^\s"']+`)
	uwpShellPrefix = "shell:appsfolder\\"
)

// commonAppAliases maps common English / Chinese / short app names to canonical
// executable stems, package name substrings, or localized display names so
// finding & launching works accurately across localized Windows/macOS hosts.
var commonAppAliases = map[string][]string{
	"notepad":          {"windowsnotepad", "notepad", "记事本"},
	"记事本":              {"windowsnotepad", "notepad", "记事本"},
	"calc":             {"windowscalculator", "calculator", "计算器"},
	"calculator":       {"windowscalculator", "calculator", "计算器"},
	"计算器":              {"windowscalculator", "calculator", "计算器"},
	"paint":            {"microsoft.paint", "mspaint", "画图"},
	"mspaint":          {"microsoft.paint", "mspaint", "画图"},
	"画图":               {"microsoft.paint", "mspaint", "画图"},
	"settings":         {"immersivecontrolpanel", "systemsettings", "设置"},
	"设置":               {"immersivecontrolpanel", "systemsettings", "设置"},
	"terminal":         {"windowsterminal", "wt", "终端"},
	"windows terminal": {"windowsterminal", "wt", "终端"},
	"wt":               {"windowsterminal", "wt", "终端"},
	"终端":               {"windowsterminal", "wt", "终端"},
	"snipping":         {"screensketch", "snippingtool", "截图工具"},
	"snipping tool":    {"screensketch", "snippingtool", "截图工具"},
	"截图":               {"screensketch", "snippingtool", "截图工具"},
	"截图工具":             {"screensketch", "snippingtool", "截图工具"},
	"chrome":           {"chrome", "google chrome"},
	"google chrome":    {"chrome", "google chrome"},
	"edge":             {"msedge", "microsoft edge"},
	"microsoft edge":   {"msedge", "microsoft edge"},
	"vscode":           {"code", "visual studio code"},
	"vs code":          {"code", "visual studio code"},
	"visual studio code": {"code", "visual studio code"},
	"wechat":           {"weixin", "wechat", "微信"},
	"weixin":           {"weixin", "wechat", "微信"},
	"微信":               {"weixin", "wechat", "微信"},
	"qq":               {"qq", "qqnt"},
	"explorer":         {"explorer", "文件资源管理器", "file explorer"},
	"file explorer":    {"explorer", "文件资源管理器"},
	"文件资源管理器":          {"explorer", "文件资源管理器"},
	"photos":           {"windows.photos", "照片"},
	"照片":               {"windows.photos", "照片"},
	"store":            {"windowsstore", "microsoft store"},
	"microsoft store":  {"windowsstore", "microsoft store"},
	"feishu":           {"feishu", "lark", "飞书"},
	"飞书":               {"feishu", "lark", "飞书"},
	"dingtalk":         {"dingtalk", "钉钉"},
	"钉钉":               {"dingtalk", "钉钉"},
	"wps":              {"wps", "ksolaunch", "wps office"},
	"douyin":           {"douyin", "抖音"},
	"抖音":               {"douyin", "抖音"},
	"quark":            {"quark", "夸克"},
	"夸克":               {"quark", "夸克"},
}

// EnrichWindowsResult augments a driver list_windows response with process provenance,
// workspace-root inference, app identity hints (Electron/browser/Simulator/terminal),
// and host-side filtering for query, workspace_root, process_name, on_screen_only, and pid.
func EnrichWindowsResult(ctx context.Context, raw map[string]any, args map[string]any) map[string]any {
	if raw == nil {
		return nil
	}
	winList, ok := raw["windows"].([]any)
	if !ok {
		return raw
	}

	pids := make([]int, 0, len(winList))
	pidSeen := make(map[int]struct{}, len(winList))
	for _, item := range winList {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		if pid, ok := readIntField(m, "pid"); ok && pid > 0 {
			if _, seen := pidSeen[pid]; !seen {
				pidSeen[pid] = struct{}{}
				pids = append(pids, pid)
			}
		}
	}

	filterPID, hasFilterPID := readIntField(args, "pid")
	filterOnScreen, hasOnScreen := readBoolField(args, "on_screen_only")
	filterProc := strings.ToLower(strings.TrimSpace(stringField(args, "process_name")))
	filterQuery := strings.ToLower(strings.TrimSpace(stringField(args, "query")))
	filterWorkspace := strings.TrimSpace(stringField(args, "workspace_root"))

	procs := lookupPlatformProcessInfos(ctx, pids, filterWorkspace != "")
	wsCache := make(map[string]string)

	out := make([]any, 0, len(winList))
	for _, item := range winList {
		orig, ok := item.(map[string]any)
		if !ok {
			continue
		}
		win := cloneShallowMap(orig)
		pid, _ := readIntField(win, "pid")
		appName := stringField(win, "app_name")
		title := stringField(win, "title")
		bundleID := stringField(win, "bundle_id")

		var pinfo procInfo
		if pid > 0 {
			if pi, ok := procs[pid]; ok {
				pinfo = pi
				procObj := map[string]any{"pid": pid}
				if pi.ParentPID > 0 {
					procObj["parent_pid"] = pi.ParentPID
				}
				if pi.Name != "" {
					procObj["name"] = pi.Name
				}
				if pi.Executable != "" {
					procObj["executable"] = pi.Executable
				}
				if pi.Command != "" {
					procObj["command"] = pi.Command
				}
				if pi.Cwd != "" {
					procObj["cwd"] = pi.Cwd
				}
				win["process"] = procObj
			}
		}
		idObj := classifyWindowIdentity(appName, bundleID, title, pinfo, wsCache)
		if idObj != nil {
			win["identity"] = idObj
		}

		if hasFilterPID && pid != filterPID {
			continue
		}
		if hasOnScreen && filterOnScreen {
			if onScreen, ok := readBoolField(win, "is_on_screen"); ok && !onScreen {
				continue
			}
		}
		if filterProc != "" && !windowMatchesProcessName(appName, pinfo, filterProc) {
			continue
		}
		if filterQuery != "" && !windowMatchesQuery(win, appName, bundleID, title, pinfo, idObj, filterQuery) {
			continue
		}
		if filterWorkspace != "" && !windowMatchesWorkspace(title, appName, pinfo, idObj, filterWorkspace) {
			continue
		}

		out = append(out, win)
	}

	cp := cloneShallowMap(raw)
	delete(cp, "_legacy_windows")
	cp["windows"] = out
	cp["count"] = len(out)
	return cp
}

func windowMatchesProcessName(appName string, pinfo procInfo, filterLower string) bool {
	want := stripExeSuffix(filterLower)
	candidates := []string{
		pinfo.Name,
		appName,
		pinfo.Command,
	}
	if pinfo.Executable != "" {
		candidates = append(candidates, filepath.Base(pinfo.Executable))
	}
	for _, cand := range candidates {
		low := strings.ToLower(strings.TrimSpace(cand))
		if low == "" {
			continue
		}
		if strings.Contains(low, filterLower) || (want != "" && strings.Contains(stripExeSuffix(low), want)) {
			return true
		}
	}
	return false
}

func windowMatchesQuery(win map[string]any, appName, bundleID, title string, pinfo procInfo, idObj map[string]any, queryLower string) bool {
	var parts []string
	if wid, ok := readIntField(win, "window_id"); ok {
		parts = append(parts, strconv.Itoa(wid))
	}
	if pid, ok := readIntField(win, "pid"); ok {
		parts = append(parts, strconv.Itoa(pid))
	}
	parts = append(parts,
		appName,
		stripExeSuffix(strings.ToLower(appName)),
		title,
		bundleID,
		pinfo.Name,
		stripExeSuffix(strings.ToLower(pinfo.Name)),
		pinfo.Executable,
		pinfo.Command,
		pinfo.Cwd,
	)
	if idObj != nil {
		parts = append(parts, stringField(idObj, "kind"), stringField(idObj, "workspace_root"))
	}
	haystack := strings.ToLower(strings.Join(parts, " "))
	if strings.Contains(haystack, queryLower) {
		return true
	}
	if stripped := stripExeSuffix(queryLower); stripped != "" && stripped != queryLower && strings.Contains(haystack, stripped) {
		return true
	}
	// Multi-token AND match (e.g. "google chrome" or "vortex 设置")
	tokens := strings.Fields(queryLower)
	if len(tokens) > 1 {
		allMatch := true
		for _, tok := range tokens {
			t := stripExeSuffix(tok)
			if !strings.Contains(haystack, tok) && (t == "" || !strings.Contains(haystack, t)) {
				allMatch = false
				break
			}
		}
		if allMatch {
			return true
		}
	}
	// Alias match (e.g. querying "notepad" matches window titled "无标题 - 记事本")
	if aliases, ok := commonAppAliases[queryLower]; ok {
		for _, al := range aliases {
			if strings.Contains(haystack, al) {
				return true
			}
		}
	}
	return false
}

func windowMatchesWorkspace(title, appName string, pinfo procInfo, idObj map[string]any, workspaceRoot string) bool {
	cleanTarget := normalizeMatchPath(workspaceRoot)
	if cleanTarget == "" {
		return true
	}
	wsBase := strings.ToLower(filepath.Base(strings.TrimRight(workspaceRoot, `/\`)))

	for _, candidate := range []string{pinfo.Cwd, pinfo.Executable, stringField(idObj, "workspace_root")} {
		if strings.TrimSpace(candidate) == "" {
			continue
		}
		normCand := normalizeMatchPath(candidate)
		if normCand == cleanTarget || strings.HasPrefix(normCand, cleanTarget+"/") {
			return true
		}
	}
	if pinfo.Command != "" {
		normCmd := normalizeMatchPath(pinfo.Command)
		if strings.Contains(normCmd, cleanTarget) {
			return true
		}
	}
	if wsBase != "" {
		haystack := strings.ToLower(strings.Join([]string{title, pinfo.Command, appName}, " "))
		if strings.Contains(haystack, wsBase) {
			return true
		}
	}
	return false
}

func classifyWindowIdentity(appName, bundleID, title string, pinfo procInfo, wsCache map[string]string) map[string]any {
	lowApp := stripExeSuffix(strings.ToLower(strings.TrimSpace(appName)))
	lowBundle := strings.ToLower(strings.TrimSpace(bundleID))
	lowCmd := strings.ToLower(strings.TrimSpace(pinfo.Command))
	lowExe := strings.ToLower(strings.TrimSpace(pinfo.Executable))
	lowProc := stripExeSuffix(strings.ToLower(strings.TrimSpace(pinfo.Name)))
	combined := strings.Join([]string{lowApp, lowBundle, lowProc, lowExe, lowCmd}, " ")

	wsRoot := inferProcessWorkspaceRoot(pinfo, wsCache)
	withWS := func(m map[string]any) map[string]any {
		if wsRoot != "" {
			m["workspace_root"] = wsRoot
		}
		return m
	}

	// iOS Simulator & Device Hub
	if lowBundle == "com.apple.iphonesimulator" || lowApp == "simulator" || lowProc == "simulator" ||
		strings.Contains(lowApp, "device hub") || strings.Contains(combined, "com.apple.iphonesimulator") {
		return withWS(map[string]any{
			"kind": "simulator",
			"hints": []string{
				"iOS Simulator / Device Hub windows do not receive synthetic mouse/keyboard input reliably; use `xcrun simctl` or AXe instead.",
			},
		})
	}

	// Web browsers & Electron apps
	isBrowser := strings.Contains(lowApp, "chrome") || strings.Contains(lowApp, "chromium") ||
		strings.Contains(lowApp, "safari") || strings.Contains(lowApp, "firefox") ||
		strings.Contains(lowApp, "edge") || lowApp == "msedge" || lowProc == "msedge" ||
		lowApp == "arc" || strings.Contains(lowApp, "brave") || strings.Contains(lowApp, "vivaldi") ||
		strings.Contains(lowBundle, "chrome") || strings.Contains(lowBundle, "safari") ||
		strings.Contains(lowBundle, "firefox") || strings.Contains(lowBundle, "msedge")
	isElectron := strings.Contains(lowCmd, "electron") || strings.Contains(lowCmd, "--type=renderer") ||
		strings.Contains(lowApp, "visual studio code") || lowApp == "code" || lowProc == "code" ||
		lowApp == "cursor" || lowProc == "cursor" ||
		lowApp == "slack" || lowApp == "discord" || lowApp == "notion" || lowApp == "obsidian" ||
		lowApp == "cindy" || lowProc == "cindy" || lowApp == "figma" || lowApp == "feishu" || lowApp == "lark"

	if isBrowser || isElectron {
		kind := "electron"
		if isBrowser {
			kind = "browser"
		}
		return withWS(map[string]any{
			"kind": kind,
			"hints": []string{
				"For text inputs inside Electron/browser/web-content windows, prefer set_value with a fresh element_token from get_window_state (or type_text with x/y if the web control ignores value writes).",
			},
		})
	}

	// Native terminal emulators
	if strings.Contains(lowApp, "terminal") || strings.Contains(lowApp, "iterm") ||
		lowApp == "windowsterminal" || lowProc == "windowsterminal" || lowApp == "wt" || lowProc == "wt" ||
		lowApp == "powershell" || lowApp == "pwsh" || lowApp == "cmd" ||
		strings.Contains(lowApp, "ghostty") || strings.Contains(lowApp, "wezterm") ||
		strings.Contains(lowApp, "alacritty") || strings.Contains(lowApp, "warp") {
		return withWS(map[string]any{
			"kind": "terminal",
			"hints": []string{
				"Prefer direct shell/file tools over driving a terminal window via GUI automation unless visually inspecting terminal output.",
			},
		})
	}

	return withWS(map[string]any{
		"kind": "native",
	})
}

func inferProcessWorkspaceRoot(pinfo procInfo, cache map[string]string) string {
	candidates := make([]string, 0, 4)
	if strings.TrimSpace(pinfo.Cwd) != "" {
		candidates = append(candidates, pinfo.Cwd)
	}
	if pinfo.Command != "" {
		re := posixAbsPathRe
		if runtime.GOOS == "windows" {
			re = winAbsPathRe
		}
		for _, m := range re.FindAllString(pinfo.Command, 6) {
			candidates = append(candidates, m)
		}
	}
	if strings.TrimSpace(pinfo.Executable) != "" {
		candidates = append(candidates, pinfo.Executable)
	}
	for _, cand := range candidates {
		if root := findWorkspaceRootUpwards(cand, cache); root != "" {
			return root
		}
	}
	return ""
}

func findWorkspaceRootUpwards(path string, cache map[string]string) string {
	cleaned := filepath.Clean(strings.TrimSpace(path))
	if cleaned == "" || cleaned == "." {
		return ""
	}
	if cached, ok := cache[cleaned]; ok {
		return cached
	}
	dir := cleaned
	if ext := filepath.Ext(dir); ext != "" {
		dir = filepath.Dir(dir)
	}
	// Never treat OS/Program Files system directories as workspaces.
	lowDir := strings.ToLower(filepath.ToSlash(dir))
	if strings.Contains(lowDir, "/windows/") || strings.Contains(lowDir, "/program files") ||
		strings.HasPrefix(lowDir, "/applications/") || strings.HasPrefix(lowDir, "/system/") ||
		strings.HasPrefix(lowDir, "/usr/") {
		cache[cleaned] = ""
		return ""
	}
	var pkgFallback string
	cur := dir
	for i := 0; i < 8; i++ {
		if pathExists(filepath.Join(cur, ".git")) ||
			pathExists(filepath.Join(cur, "go.mod")) ||
			pathExists(filepath.Join(cur, "pnpm-workspace.yaml")) {
			cache[cleaned] = cur
			return cur
		}
		if pkgFallback == "" && !strings.Contains(filepath.ToSlash(cur), "/node_modules") && pathExists(filepath.Join(cur, "package.json")) {
			pkgFallback = cur
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		cur = parent
	}
	cache[cleaned] = pkgFallback
	return pkgFallback
}

func pathExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

func extractCommandExecutable(command string) string {
	s := strings.TrimSpace(command)
	if s == "" {
		return ""
	}
	if strings.HasPrefix(s, `"`) {
		if end := strings.IndexByte(s[1:], '"'); end >= 0 {
			return s[1 : 1+end]
		}
	}
	if strings.HasPrefix(s, "'") {
		if end := strings.IndexByte(s[1:], '\''); end >= 0 {
			return s[1 : 1+end]
		}
	}
	if m := macAppExeRe.FindStringSubmatch(s); len(m) >= 2 {
		return m[1]
	}
	// Handle unquoted Windows paths containing spaces (e.g. C:\Program Files\Foo\bar.exe --flag)
	if idx := strings.Index(strings.ToLower(s), ".exe"); idx > 0 {
		end := idx + 4
		if end == len(s) || s[end] == ' ' || s[end] == '\t' {
			return strings.TrimSpace(s[:end])
		}
	}
	if fields := strings.Fields(s); len(fields) > 0 {
		return fields[0]
	}
	return s
}

// CompactWindowEntry shrinks a window object for recovery payloads (matching Cindy's compactWindowEntry).
func CompactWindowEntry(item any) map[string]any {
	m, ok := item.(map[string]any)
	if !ok || m == nil {
		return nil
	}
	out := map[string]any{}
	for _, k := range []string{"pid", "window_id", "app_name", "title", "is_on_screen", "minimized"} {
		if v, exists := m[k]; exists && v != nil {
			out[k] = v
		}
	}
	if id, ok := m["identity"].(map[string]any); ok {
		compactID := map[string]any{}
		if kind := stringField(id, "kind"); kind != "" {
			compactID["kind"] = kind
		}
		if hints, ok := id["hints"]; ok && hints != nil {
			compactID["hints"] = hints
		}
		if len(compactID) > 0 {
			out["identity"] = compactID
		}
	}
	return out
}

// CompactWindowsList converts a raw/enriched windows slice into compact recovery entries.
func CompactWindowsList(wins []any, limit int) []any {
	if len(wins) == 0 {
		return nil
	}
	if limit > 0 && len(wins) > limit {
		wins = wins[:limit]
	}
	out := make([]any, 0, len(wins))
	for _, w := range wins {
		if cw := CompactWindowEntry(w); cw != nil {
			out = append(out, cw)
		}
	}
	return out
}

// --- Application Discovery Enrichment, Folding, Filtering & Resolution ---

// AppLaunchTarget describes the highest-precision launch parameters resolved for an installed app.
type AppLaunchTarget struct {
	Name       string
	Kind       string
	AUMID      string
	LaunchPath string
	Path       string
	BundleID   string
	Running    bool
	PID        int
}

// EnrichAppsResult cleans, normalizes, folds, ranks, and optionally filters `list_apps` output.
// - Extracts explicit `aumid` from Windows UWP `launch_path` (`shell:appsFolder\<aumid>`)
// - Folds duplicate running bare `.exe` rows into their matching installed desktop app row
// - Excludes uninstallers & system codec extensions by default unless `include_system:true` or queried
// - Applies host-side `query` (multi-token + bilingual aliases) and `running_only` filters
func EnrichAppsResult(raw map[string]any, args map[string]any) map[string]any {
	if raw == nil {
		return nil
	}
	rawApps, ok := raw["apps"].([]any)
	if !ok {
		return raw
	}

	filterQuery := strings.ToLower(strings.TrimSpace(stringField(args, "query")))
	runningOnly, _ := readBoolField(args, "running_only")
	includeSystem, _ := readBoolField(args, "include_system")
	wantsNoise := includeSystem || queryMentionsNoise(filterQuery)

	// Step 1: Normalize each app entry and extract AUMID / executable stem.
	normalized := make([]map[string]any, 0, len(rawApps))
	for _, item := range rawApps {
		orig, ok := item.(map[string]any)
		if !ok {
			continue
		}
		app := cloneShallowMap(orig)
		aumid := extractAppAUMID(app)
		if aumid != "" {
			app["aumid"] = aumid
		}
		normalized = append(normalized, app)
	}

	// Step 2: Fold bare running `.exe` entries (no launch_path/bundle_id) into a unique
	// matching installed desktop app entry with the same executable basename.
	// Example on Windows: running `chrome.exe` (pid 34460) + installed `Google Chrome`
	// (launch_path `"...chrome.exe" --source-shortcut-location=start-menu`) -> single running row.
	desktopByExe := make(map[string][]int)
	for i, app := range normalized {
		lp := strings.TrimSpace(stringField(app, "launch_path"))
		bid := strings.TrimSpace(stringField(app, "bundle_id"))
		if lp == "" && bid == "" {
			continue
		}
		if isAppNoiseEntry(app) {
			continue
		}
		exe := strings.ToLower(appExecutableBase(app))
		if exe != "" && strings.HasSuffix(exe, ".exe") {
			desktopByExe[exe] = append(desktopByExe[exe], i)
		}
	}
	foldedAway := make(map[int]bool)
	for i, app := range normalized {
		running, _ := readBoolField(app, "running")
		pid, _ := readIntField(app, "pid")
		if !running || pid <= 0 {
			continue
		}
		if strings.TrimSpace(stringField(app, "launch_path")) != "" || strings.TrimSpace(stringField(app, "bundle_id")) != "" {
			continue
		}
		exe := strings.ToLower(strings.TrimSpace(stringField(app, "name")))
		if !strings.HasSuffix(exe, ".exe") {
			continue
		}
		targets := desktopByExe[exe]
		if len(targets) != 1 {
			continue
		}
		dst := normalized[targets[0]]
		dstRunning, _ := readBoolField(dst, "running")
		if !dstRunning {
			dst["running"] = true
			dst["pid"] = pid
			if act, ok := readBoolField(app, "active"); ok && act {
				dst["active"] = true
			}
			foldedAway[i] = true
		}
	}

	type scoredApp struct {
		app   map[string]any
		score int
		idx   int
	}
	var kept []scoredApp
	for i, app := range normalized {
		if foldedAway[i] {
			continue
		}
		if runningOnly {
			if r, _ := readBoolField(app, "running"); !r {
				continue
			}
		}
		if !wantsNoise && isAppNoiseEntry(app) {
			continue
		}
		if filterQuery != "" {
			score := scoreAppMatch(filterQuery, app)
			if score <= 0 {
				continue
			}
			kept = append(kept, scoredApp{app: app, score: score, idx: i})
		} else {
			kept = append(kept, scoredApp{app: app, score: 0, idx: i})
		}
	}

	if filterQuery != "" {
		sort.SliceStable(kept, func(i, j int) bool {
			if kept[i].score != kept[j].score {
				return kept[i].score > kept[j].score
			}
			ri, _ := readBoolField(kept[i].app, "running")
			rj, _ := readBoolField(kept[j].app, "running")
			if ri != rj {
				return ri
			}
			return kept[i].idx < kept[j].idx
		})
	} else {
		// Unfiltered list_apps: put running apps first so active targets are never buried.
		sort.SliceStable(kept, func(i, j int) bool {
			ri, _ := readBoolField(kept[i].app, "running")
			rj, _ := readBoolField(kept[j].app, "running")
			if ri != rj {
				return ri
			}
			return kept[i].idx < kept[j].idx
		})
	}

	out := make([]any, 0, len(kept))
	for _, k := range kept {
		clean := cloneShallowMap(k.app)
		// Strip nil / redundant empty fields to keep list_apps compact and scannable.
		for _, nk := range []string{"bundle_id", "launch_path", "last_used"} {
			if v, ok := clean[nk]; ok && v == nil {
				delete(clean, nk)
			}
		}
		if wins, ok := clean["windows"].([]any); ok && len(wins) == 0 {
			delete(clean, "windows")
		}
		if pid, ok := readIntField(clean, "pid"); ok && pid == 0 {
			delete(clean, "pid")
		}
		out = append(out, clean)
	}
	cp := cloneShallowMap(raw)
	cp["apps"] = out
	cp["count"] = len(out)
	cp["total_unfiltered"] = len(rawApps)
	if filterQuery != "" {
		if rawProcs, ok := raw["processes"].([]any); ok {
			filteredProcs := make([]any, 0)
			for _, p := range rawProcs {
				pm, ok := p.(map[string]any)
				if !ok {
					continue
				}
				pname := strings.ToLower(strings.TrimSpace(stringField(pm, "name")))
				if pname != "" && (strings.Contains(pname, filterQuery) || strings.Contains(stripExeSuffix(pname), stripExeSuffix(filterQuery))) {
					filteredProcs = append(filteredProcs, pm)
					continue
				}
				if aliases, ok := commonAppAliases[filterQuery]; ok {
					for _, al := range aliases {
						if strings.Contains(pname, al) {
							filteredProcs = append(filteredProcs, pm)
							break
						}
					}
				}
			}
			cp["processes"] = filteredProcs
		}
	}
	return cp
}

// ResolveBestInstalledApp finds a unique high-confidence installed app target for `wantName`.
// Returns ok=false if 0 apps match OR if multiple apps tie at the best confidence tier
// (never blindly guesses among ambiguous apps or picks an uninstaller).
func ResolveBestInstalledApp(wantName string, appsRes map[string]any) (AppLaunchTarget, bool) {
	want := strings.ToLower(strings.TrimSpace(wantName))
	if want == "" || appsRes == nil {
		return AppLaunchTarget{}, false
	}
	apps, ok := appsRes["apps"].([]any)
	if !ok {
		return AppLaunchTarget{}, false
	}
	wantsUninstall := queryMentionsNoise(want)

	bestScore := 0
	var winners []map[string]any
	for _, item := range apps {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		if !wantsUninstall && isUninstallerEntry(m) {
			continue
		}
		score := scoreAppMatch(want, m)
		// Require at least a clean token/alias/prefix match (>= 60) for automatic retry.
		if score < 60 {
			continue
		}
		if score > bestScore {
			bestScore = score
			winners = []map[string]any{m}
		} else if score == bestScore {
			winners = append(winners, m)
		}
	}
	if len(winners) != 1 {
		// Tie-breaker: if multiple winners share the exact same executable/AUMID (duplicate shortcuts), pick one.
		if len(winners) > 1 {
			firstKey := appCanonicalIdentity(winners[0])
			allSame := firstKey != ""
			for _, w := range winners[1:] {
				if appCanonicalIdentity(w) != firstKey {
					allSame = false
					break
				}
			}
			if !allSame {
				return AppLaunchTarget{}, false
			}
		} else {
			return AppLaunchTarget{}, false
		}
	}
	target := buildAppLaunchTarget(winners[0])
	if target.AUMID == "" && target.LaunchPath == "" && target.Path == "" && target.BundleID == "" {
		return AppLaunchTarget{}, false
	}
	return target, true
}

// TopAppCandidates returns up to `limit` compact candidate app entries ranked by match score.
func TopAppCandidates(wantName string, appsRes map[string]any, limit int) []any {
	if appsRes == nil || limit <= 0 {
		return nil
	}
	apps, ok := appsRes["apps"].([]any)
	if !ok {
		return nil
	}
	want := strings.ToLower(strings.TrimSpace(wantName))
	wantsNoise := queryMentionsNoise(want)

	type cand struct {
		m     map[string]any
		score int
	}
	var list []cand
	for _, item := range apps {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		if !wantsNoise && isAppNoiseEntry(m) {
			continue
		}
		s := 0
		if want != "" {
			s = scoreAppMatch(want, m)
			if s <= 0 {
				continue
			}
		}
		list = append(list, cand{m: m, score: s})
	}
	sort.SliceStable(list, func(i, j int) bool {
		if list[i].score != list[j].score {
			return list[i].score > list[j].score
		}
		ri, _ := readBoolField(list[i].m, "running")
		rj, _ := readBoolField(list[j].m, "running")
		return ri && !rj
	})
	if len(list) > limit {
		list = list[:limit]
	}
	out := make([]any, 0, len(list))
	for _, c := range list {
		out = append(out, compactAppEntry(c.m))
	}
	return out
}

func compactAppEntry(m map[string]any) map[string]any {
	out := map[string]any{}
	for _, k := range []string{"name", "kind", "running", "pid", "aumid", "bundle_id", "launch_path"} {
		if v, ok := m[k]; ok && v != nil && v != "" {
			if k == "pid" {
				if n, ok := readIntField(m, "pid"); !ok || n <= 0 {
					continue
				}
			}
			out[k] = v
		}
	}
	return out
}

func buildAppLaunchTarget(m map[string]any) AppLaunchTarget {
	running, _ := readBoolField(m, "running")
	pid, _ := readIntField(m, "pid")
	aumid := extractAppAUMID(m)
	launchPath := strings.TrimSpace(stringField(m, "launch_path"))
	bundleID := strings.TrimSpace(stringField(m, "bundle_id"))
	kind := strings.ToLower(strings.TrimSpace(stringField(m, "kind")))
	exePath := ""
	if kind != "uwp" {
		if launchPath != "" {
			exePath = extractCommandExecutable(launchPath)
		} else if isWindowsExePath(bundleID) {
			exePath = bundleID
		}
	}
	return AppLaunchTarget{
		Name:       strings.TrimSpace(stringField(m, "name")),
		Kind:       kind,
		AUMID:      aumid,
		LaunchPath: launchPath,
		Path:       exePath,
		BundleID:   bundleID,
		Running:    running,
		PID:        pid,
	}
}

func appCanonicalIdentity(m map[string]any) string {
	if aumid := extractAppAUMID(m); aumid != "" {
		return strings.ToLower(aumid)
	}
	if lp := strings.TrimSpace(stringField(m, "launch_path")); lp != "" {
		return strings.ToLower(lp)
	}
	if bid := strings.TrimSpace(stringField(m, "bundle_id")); bid != "" {
		return strings.ToLower(bid)
	}
	return ""
}

func scoreAppMatch(wantLower string, m map[string]any) int {
	name := strings.ToLower(strings.TrimSpace(stringField(m, "name")))
	nameStem := stripExeSuffix(name)
	wantStem := stripExeSuffix(wantLower)
	bundleID := strings.ToLower(strings.TrimSpace(stringField(m, "bundle_id")))
	aumid := strings.ToLower(extractAppAUMID(m))
	launchPath := strings.ToLower(strings.TrimSpace(stringField(m, "launch_path")))
	exeBase := strings.ToLower(appExecutableBase(m))
	exeStem := stripExeSuffix(exeBase)
	pkgPrefix := uwpPackageStem(bundleID, aumid)

	noisePenalty := 0
	if isUninstallerEntry(m) {
		noisePenalty = 55
	} else if isSystemExtensionEntry(m) {
		noisePenalty = 35
	} else if isCompanionExtensionPackage(pkgPrefix) {
		noisePenalty = 20
	}

	score := 0
	switch {
	case name != "" && (name == wantLower || nameStem == wantStem):
		score = 100
	case aumid != "" && aumid == wantLower:
		score = 100
	case bundleID != "" && bundleID == wantLower:
		score = 98
	case exeStem != "" && (exeStem == wantStem || exeBase == wantLower):
		score = 92
	case pkgPrefix != "" && (pkgPrefix == wantStem || pkgPrefix == "microsoft."+wantStem || pkgPrefix == "microsoft.windows"+wantStem):
		score = 88
	}

	// Well-known bilingual Windows/macOS aliases (e.g. "notepad" -> "Windows 记事本" / Microsoft.WindowsNotepad)
	if score < 85 {
		if aliases, ok := commonAppAliases[wantLower]; ok {
			for _, al := range aliases {
				switch {
				case name == al || nameStem == al || exeStem == al:
					score = max(score, 86)
				case pkgPrefix != "" && strings.Contains(pkgPrefix, al):
					score = max(score, 84)
				case name != "" && strings.Contains(name, al):
					score = max(score, 78)
				}
			}
		}
	}

	if score == 0 {
		// Clean word/prefix matching on display name, exe stem, or package name.
		if name != "" && (strings.HasPrefix(name, wantLower+" ") || strings.HasSuffix(name, " "+wantLower)) {
			score = 76
		} else if name != "" && strings.HasPrefix(name, wantLower) {
			score = 72
		} else if exeStem != "" && strings.HasPrefix(exeStem, wantStem) {
			score = 68
		} else if pkgPrefix != "" && len(wantStem) >= 3 && strings.Contains(pkgPrefix, wantStem) {
			score = 64
		} else if name != "" && strings.Contains(name, wantLower) {
			score = 62
		} else {
			haystack := strings.Join([]string{name, bundleID, aumid, exeBase, launchPath}, " ")
			if strings.Contains(haystack, wantLower) {
				score = 45
			} else {
				tokens := strings.Fields(wantLower)
				if len(tokens) > 1 {
					all := true
					for _, tok := range tokens {
						t := stripExeSuffix(tok)
						if !strings.Contains(haystack, tok) && (t == "" || !strings.Contains(haystack, t)) {
							all = false
							break
						}
					}
					if all {
						score = 64
					}
				}
			}
		}
	}

	if score <= 0 {
		return 0
	}
	score -= noisePenalty
	if score < 1 {
		return 1
	}
	return score
}

func extractAppAUMID(m map[string]any) string {
	if existing := strings.TrimSpace(stringField(m, "aumid")); existing != "" {
		return existing
	}
	if lp := strings.TrimSpace(stringField(m, "launch_path")); lp != "" {
		low := strings.ToLower(lp)
		if strings.HasPrefix(low, uwpShellPrefix) {
			aumid := strings.TrimSpace(lp[len(uwpShellPrefix):])
			if strings.Contains(aumid, "!") {
				return aumid
			}
		}
	}
	if bid := strings.TrimSpace(stringField(m, "bundle_id")); strings.Contains(bid, "!") {
		return bid
	}
	return ""
}

func appExecutableBase(m map[string]any) string {
	if lp := strings.TrimSpace(stringField(m, "launch_path")); lp != "" {
		if !strings.HasPrefix(strings.ToLower(lp), uwpShellPrefix) {
			exe := extractCommandExecutable(lp)
			if exe != "" {
				return filepath.Base(strings.ReplaceAll(exe, `\`, "/"))
			}
		}
	}
	if bid := strings.TrimSpace(stringField(m, "bundle_id")); isWindowsExePath(bid) {
		return filepath.Base(strings.ReplaceAll(bid, `\`, "/"))
	}
	if name := strings.TrimSpace(stringField(m, "name")); strings.HasSuffix(strings.ToLower(name), ".exe") {
		return name
	}
	return ""
}

func uwpPackageStem(bundleID, aumid string) string {
	src := aumid
	if src == "" {
		src = bundleID
	}
	if src == "" || isWindowsExePath(src) {
		return ""
	}
	if bang := strings.IndexByte(src, '!'); bang > 0 {
		src = src[:bang]
	}
	if under := strings.LastIndexByte(src, '_'); under > 0 {
		src = src[:under]
	}
	return strings.ToLower(strings.TrimSpace(src))
}

func isWindowsExePath(s string) bool {
	low := strings.ToLower(strings.TrimSpace(s))
	if !strings.HasSuffix(low, ".exe") {
		return false
	}
	return strings.Contains(low, `\`) || strings.Contains(low, "/")
}

func isUninstallerEntry(m map[string]any) bool {
	name := strings.ToLower(strings.TrimSpace(stringField(m, "name")))
	lp := strings.ToLower(strings.TrimSpace(stringField(m, "launch_path")))
	bid := strings.ToLower(strings.TrimSpace(stringField(m, "bundle_id")))
	if strings.Contains(name, "uninstall") || strings.Contains(name, "卸载") || strings.Contains(name, "移除 ") {
		return true
	}
	for _, s := range []string{lp, bid} {
		if strings.Contains(s, "uninstall") || strings.Contains(s, "unins00") {
			return true
		}
	}
	return false
}

func isSystemExtensionEntry(m map[string]any) bool {
	name := strings.ToLower(strings.TrimSpace(stringField(m, "name")))
	bid := strings.ToLower(strings.TrimSpace(stringField(m, "bundle_id")))
	switch name {
	case "cua-driver.exe", "textinputhost.exe", "nvidia overlay.exe", "applicationframehost.exe":
		return true
	}
	if strings.Contains(name, "映像扩展") || strings.Contains(name, "图像扩展") ||
		strings.Contains(name, "视频扩展") || strings.Contains(name, "音频扩展") ||
		strings.Contains(name, "功能体验包") || strings.Contains(name, "narratorextension") ||
		strings.Contains(bid, "imageextension") || strings.Contains(bid, "videoextension") ||
		strings.Contains(bid, "mediaextension") || strings.Contains(bid, "narratorscript") ||
		strings.Contains(bid, "client.cbs") || strings.Contains(bid, "client.core") {
		return true
	}
	return false
}

func isCompanionExtensionPackage(pkgPrefix string) bool {
	if pkgPrefix == "" {
		return false
	}
	return strings.HasSuffix(pkgPrefix, "share") ||
		strings.HasSuffix(pkgPrefix, "shareextension") ||
		strings.HasSuffix(pkgPrefix, "extension") ||
		strings.HasSuffix(pkgPrefix, "widget")
}

func isAppNoiseEntry(m map[string]any) bool {
	return isUninstallerEntry(m) || isSystemExtensionEntry(m)
}

func queryMentionsNoise(q string) bool {
	return strings.Contains(q, "uninstall") || strings.Contains(q, "卸载") ||
		strings.Contains(q, "扩展") || strings.Contains(q, "extension") ||
		strings.Contains(q, "cua-driver")
}

func stripExeSuffix(s string) string {
	return strings.TrimSuffix(strings.TrimSpace(s), ".exe")
}

func normalizeMatchPath(p string) string {
	s := strings.TrimSpace(p)
	if s == "" {
		return ""
	}
	s = strings.ReplaceAll(s, `\`, "/")
	s = strings.TrimRight(s, "/")
	if runtime.GOOS == "windows" {
		s = strings.ToLower(s)
	}
	return s
}

func stringField(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	s, _ := m[key].(string)
	return s
}

func cloneShallowMap(src map[string]any) map[string]any {
	if src == nil {
		return map[string]any{}
	}
	dst := make(map[string]any, len(src))
	for k, v := range src {
		dst[k] = v
	}
	return dst
}
