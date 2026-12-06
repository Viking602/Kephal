//go:build windows

package cua

import (
	"context"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"github.com/MoeForge/moego/json"
	"golang.org/x/sys/windows"
)

var (
	procEnumWindows              = modUser32.NewProc("EnumWindows")
	procIsWindowVisible          = modUser32.NewProc("IsWindowVisible")
	procIsIconic                 = modUser32.NewProc("IsIconic")
	procGetWindowTextW           = modUser32.NewProc("GetWindowTextW")
	procGetWindowThreadProcessId = modUser32.NewProc("GetWindowThreadProcessId")
	procGetWindowRect            = modUser32.NewProc("GetWindowRect")
)

type win32Rect struct {
	Left   int32
	Top    int32
	Right  int32
	Bottom int32
}

var (
	winCmdLineCacheMu  sync.Mutex
	winCmdLineCacheExp time.Time
	winCmdLineCacheMap map[int]procInfo
)

func processAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return false
	}
	defer windows.CloseHandle(h)
	var exitCode uint32
	if err := windows.GetExitCodeProcess(h, &exitCode); err != nil {
		return false
	}
	const stillActive = 259
	return exitCode == stillActive
}

func hideCmdWindow(cmd *exec.Cmd) {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.HideWindow = true
	cmd.SysProcAttr.CreationFlags |= windows.CREATE_NO_WINDOW
}

func lookupPlatformProcessInfos(ctx context.Context, pids []int, needCommandLine bool) map[int]procInfo {
	result := make(map[int]procInfo, len(pids))
	if len(pids) == 0 {
		return result
	}
	want := make(map[uint32]struct{}, len(pids))
	for _, p := range pids {
		if p > 0 {
			want[uint32(p)] = struct{}{}
		}
	}

	// Fast native Win32 snapshot (~1ms, zero subprocess spawn) for process name & PPID.
	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err == nil {
		defer windows.CloseHandle(snap)
		var entry windows.ProcessEntry32
		entry.Size = uint32(unsafe.Sizeof(entry))
		if err := windows.Process32First(snap, &entry); err == nil {
			for {
				if _, ok := want[entry.ProcessID]; ok {
					pid := int(entry.ProcessID)
					name := windows.UTF16ToString(entry.ExeFile[:])
					result[pid] = procInfo{
						PID:       pid,
						ParentPID: int(entry.ParentProcessID),
						Name:      name,
					}
				}
				if err := windows.Process32Next(snap, &entry); err != nil {
					break
				}
			}
		}
	}

	// Resolve full executable image path per requested PID via QueryFullProcessImageNameW.
	buf := make([]uint16, 1024)
	for _, pid := range pids {
		if pid <= 0 {
			continue
		}
		h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
		if err != nil {
			continue
		}
		size := uint32(len(buf))
		if err := windows.QueryFullProcessImageName(h, 0, &buf[0], &size); err == nil && size > 0 {
			exe := windows.UTF16ToString(buf[:size])
			pi := result[pid]
			pi.PID = pid
			pi.Executable = exe
			if pi.Name == "" {
				pi.Name = filepath.Base(exe)
			}
			result[pid] = pi
		}
		_ = windows.CloseHandle(h)
	}

	// Only pay for Win32_Process CIM command-line lookup when workspace_root filtering
	// is requested (cached for 2s, matching Cindy's Ac()).
	if needCommandLine {
		if cim := cachedWin32CommandLines(ctx); len(cim) > 0 {
			for _, pid := range pids {
				if ci, ok := cim[pid]; ok {
					pi := result[pid]
					pi.PID = pid
					if pi.ParentPID == 0 {
						pi.ParentPID = ci.ParentPID
					}
					if pi.Name == "" {
						pi.Name = ci.Name
					}
					if pi.Executable == "" {
						pi.Executable = ci.Executable
					}
					if ci.Command != "" {
						pi.Command = ci.Command
					}
					result[pid] = pi
				}
			}
		}
	}
	return result
}

func cachedWin32CommandLines(ctx context.Context) map[int]procInfo {
	winCmdLineCacheMu.Lock()
	if time.Now().Before(winCmdLineCacheExp) && winCmdLineCacheMap != nil {
		cp := make(map[int]procInfo, len(winCmdLineCacheMap))
		for k, v := range winCmdLineCacheMap {
			cp[k] = v
		}
		winCmdLineCacheMu.Unlock()
		return cp
	}
	winCmdLineCacheMu.Unlock()

	cctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, "powershell.exe", "-NoProfile", "-Command",
		"[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false); Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,Name,ExecutablePath,CommandLine | ConvertTo-Json -Compress")
	hideCmdWindow(cmd)
	cmd.WaitDelay = 2 * time.Second
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	parsed := parseWin32ProcessJSON(out)
	if len(parsed) == 0 {
		return nil
	}
	winCmdLineCacheMu.Lock()
	winCmdLineCacheMap = parsed
	winCmdLineCacheExp = time.Now().Add(2 * time.Second)
	winCmdLineCacheMu.Unlock()
	return parsed
}

func parseWin32ProcessJSON(raw []byte) map[int]procInfo {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return nil
	}
	type cimRow struct {
		ProcessId       int    `json:"ProcessId"`
		ParentProcessId int    `json:"ParentProcessId"`
		Name            string `json:"Name"`
		ExecutablePath  string `json:"ExecutablePath"`
		CommandLine     string `json:"CommandLine"`
	}
	var rows []cimRow
	if strings.HasPrefix(trimmed, "[") {
		if err := json.Unmarshal([]byte(trimmed), &rows); err != nil {
			return nil
		}
	} else {
		var single cimRow
		if err := json.Unmarshal([]byte(trimmed), &single); err != nil {
			return nil
		}
		rows = []cimRow{single}
	}
	out := make(map[int]procInfo, len(rows))
	for _, r := range rows {
		if r.ProcessId <= 0 {
			continue
		}
		cmdLine := r.CommandLine
		if len(cmdLine) > 600 {
			cmdLine = cmdLine[:600]
		}
		out[r.ProcessId] = procInfo{
			PID:        r.ProcessId,
			ParentPID:  r.ParentProcessId,
			Name:       strings.TrimSpace(r.Name),
			Executable: strings.TrimSpace(r.ExecutablePath),
			Command:    strings.TrimSpace(cmdLine),
		}
	}
	return out
}

// listWindowsFallbackPlatform enumerates visible top-level windows directly via
// Win32 user32.dll (zero PowerShell startup latency), matching Cindy's Windows
// degraded fallback when cua-driver list_windows times out.
func listWindowsFallbackPlatform(ctx context.Context) (map[string]any, bool) {
	type rawWin struct {
		hwnd      int
		pid       int
		title     string
		rect      win32Rect
		visible   bool
		minimized bool
	}
	var collected []rawWin
	titleBuf := make([]uint16, 512)

	cb := syscall.NewCallback(func(hwnd uintptr, _ uintptr) uintptr {
		if hwnd == 0 {
			return 1
		}
		vis, _, _ := procIsWindowVisible.Call(hwnd)
		if vis == 0 {
			return 1
		}
		var pid uint32
		_, _, _ = procGetWindowThreadProcessId.Call(hwnd, uintptr(unsafe.Pointer(&pid)))
		if pid == 0 {
			return 1
		}
		var r win32Rect
		_, _, _ = procGetWindowRect.Call(hwnd, uintptr(unsafe.Pointer(&r)))
		w := r.Right - r.Left
		h := r.Bottom - r.Top
		if w <= 0 || h <= 0 {
			return 1
		}
		iconic, _, _ := procIsIconic.Call(hwnd)
		n, _, _ := procGetWindowTextW.Call(hwnd, uintptr(unsafe.Pointer(&titleBuf[0])), uintptr(len(titleBuf)))
		title := ""
		if n > 0 {
			if int(n) > len(titleBuf) {
				n = uintptr(len(titleBuf))
			}
			title = windows.UTF16ToString(titleBuf[:n])
		}
		collected = append(collected, rawWin{
			hwnd:      int(hwnd),
			pid:       int(pid),
			title:     title,
			rect:      r,
			visible:   true,
			minimized: iconic != 0,
		})
		return 1
	})
	_, _, _ = procEnumWindows.Call(cb, 0)

	pids := make([]int, 0, len(collected))
	seen := make(map[int]struct{}, len(collected))
	for _, rw := range collected {
		if _, ok := seen[rw.pid]; !ok {
			seen[rw.pid] = struct{}{}
			pids = append(pids, rw.pid)
		}
	}
	procs := lookupPlatformProcessInfos(ctx, pids, false)

	wins := make([]any, 0, len(collected))
	for _, rw := range collected {
		appName := ""
		if pi, ok := procs[rw.pid]; ok && pi.Name != "" {
			appName = pi.Name
		}
		wins = append(wins, map[string]any{
			"window_id":                 rw.hwnd,
			"pid":                       rw.pid,
			"app_name":                  appName,
			"title":                     rw.title,
			"bounds":                    map[string]any{"x": int(rw.rect.Left), "y": int(rw.rect.Top), "width": int(rw.rect.Right - rw.rect.Left), "height": int(rw.rect.Bottom - rw.rect.Top)},
			"minimized":                 rw.minimized,
			"is_on_screen":              rw.visible && !rw.minimized,
			"source":                    "kephal_win32_fallback",
			"accessibility_unavailable": true,
		})
	}
	return map[string]any{
		"ok":                        true,
		"source":                    "kephal_win32_fallback",
		"degraded":                  true,
		"accessibility_unavailable": true,
		"windows":                   wins,
		"count":                     len(wins),
	}, true
}
