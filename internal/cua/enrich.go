package cua

import (
	"context"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

type procInfo struct {
	Name    string
	Command string
}

// EnrichWindowsResult augments a driver list_windows response with process provenance,
// app identity hints (Electron/browser/Simulator/Device Hub), and host-side filtering
// for query, workspace_root, process_name, on_screen_only, and pid.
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
	procs := lookupProcessInfos(ctx, pids)

	filterPID, hasFilterPID := readIntField(args, "pid")
	filterOnScreen, hasOnScreen := readBoolField(args, "on_screen_only")
	filterProc := strings.ToLower(strings.TrimSpace(stringField(args, "process_name")))
	filterQuery := strings.ToLower(strings.TrimSpace(stringField(args, "query")))
	filterWorkspace := strings.ToLower(strings.TrimSpace(stringField(args, "workspace_root")))
	workspaceBase := ""
	if filterWorkspace != "" {
		workspaceBase = strings.ToLower(filepath.Base(strings.TrimRight(filterWorkspace, `/\`)))
	}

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
				win["process"] = map[string]any{
					"name":    pi.Name,
					"command": pi.Command,
				}
			}
		}
		if idObj := classifyWindowIdentity(appName, bundleID, title, pinfo); idObj != nil {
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
		if filterProc != "" {
			pn := strings.ToLower(pinfo.Name)
			an := strings.ToLower(appName)
			if !strings.Contains(pn, filterProc) && !strings.Contains(an, filterProc) {
				continue
			}
		}
		if filterQuery != "" {
			haystack := strings.ToLower(strings.Join([]string{appName, title, bundleID, pinfo.Name, pinfo.Command}, " "))
			if !strings.Contains(haystack, filterQuery) {
				continue
			}
		}
		if filterWorkspace != "" {
			haystack := strings.ToLower(strings.Join([]string{title, pinfo.Command, appName}, " "))
			if !strings.Contains(haystack, filterWorkspace) && (workspaceBase == "" || !strings.Contains(haystack, workspaceBase)) {
				continue
			}
		}

		out = append(out, win)
	}

	cp := cloneShallowMap(raw)
	cp["windows"] = out
	cp["count"] = len(out)
	return cp
}

func classifyWindowIdentity(appName, bundleID, title string, pinfo procInfo) map[string]any {
	lowApp := strings.ToLower(strings.TrimSpace(appName))
	lowBundle := strings.ToLower(strings.TrimSpace(bundleID))
	lowCmd := strings.ToLower(strings.TrimSpace(pinfo.Command))
	lowProc := strings.ToLower(strings.TrimSpace(pinfo.Name))

	// iOS Simulator & Device Hub
	if lowBundle == "com.apple.iphonesimulator" || lowApp == "simulator" || lowProc == "simulator" ||
		strings.Contains(lowApp, "device hub") {
		return map[string]any{
			"kind": "simulator",
			"hints": []string{
				"iOS Simulator / Device Hub windows do not receive synthetic mouse/keyboard input reliably; use `xcrun simctl` or AXe instead.",
			},
		}
	}

	// Web browsers & Electron apps
	isBrowser := strings.Contains(lowApp, "chrome") || strings.Contains(lowApp, "safari") ||
		strings.Contains(lowApp, "firefox") || strings.Contains(lowApp, "edge") ||
		strings.Contains(lowApp, "arc") || strings.Contains(lowApp, "brave") ||
		strings.Contains(lowBundle, "chrome") || strings.Contains(lowBundle, "safari") ||
		strings.Contains(lowBundle, "firefox")
	isElectron := strings.Contains(lowCmd, "electron") || strings.Contains(lowCmd, "--type=renderer") ||
		strings.Contains(lowApp, "visual studio code") || lowApp == "code" || lowApp == "cursor" ||
		lowApp == "slack" || lowApp == "discord" || lowApp == "notion" || lowApp == "obsidian" ||
		lowApp == "cindy" || lowApp == "figma"

	if isBrowser || isElectron {
		kind := "electron"
		if isBrowser {
			kind = "browser"
		}
		return map[string]any{
			"kind": kind,
			"hints": []string{
				"For text inputs inside Electron/browser/web-content windows, use set_value with a fresh element_token from get_window_state instead of type_text.",
			},
		}
	}

	// Native terminal emulators
	if strings.Contains(lowApp, "terminal") || strings.Contains(lowApp, "iterm") ||
		strings.Contains(lowApp, "ghostty") || strings.Contains(lowApp, "wezterm") ||
		strings.Contains(lowApp, "alacritty") || strings.Contains(lowApp, "warp") {
		return map[string]any{
			"kind": "terminal",
			"hints": []string{
				"Prefer direct shell/file tools over driving a terminal window via GUI automation unless visually inspecting terminal output.",
			},
		}
	}

	return map[string]any{
		"kind": "native",
	}
}

func lookupProcessInfos(ctx context.Context, pids []int) map[int]procInfo {
	result := make(map[int]procInfo, len(pids))
	if len(pids) == 0 || runtime.GOOS == "windows" {
		return result
	}
	pidArgs := make([]string, 0, len(pids))
	for _, pid := range pids {
		pidArgs = append(pidArgs, strconv.Itoa(pid))
	}
	cctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, "ps", "-o", "pid=,comm=,args=", "-p", strings.Join(pidArgs, ","))
	hideCmdWindow(cmd)
	out, err := cmd.Output()
	if err != nil {
		return result
	}
	for _, line := range strings.Split(string(out), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		pid, perr := strconv.Atoi(fields[0])
		if perr != nil || pid <= 0 {
			continue
		}
		comm := filepath.Base(fields[1])
		args := ""
		if len(fields) >= 3 {
			args = strings.Join(fields[2:], " ")
			if len(args) > 400 {
				args = args[:400]
			}
		}
		result[pid] = procInfo{Name: comm, Command: args}
	}
	return result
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
