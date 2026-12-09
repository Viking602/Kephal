//go:build windows

package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"

	"kephal/internal/buildinfo"
	"kephal/internal/installerpkg"
)

var (
	user32   = windows.NewLazySystemDLL("user32.dll")
	kernel32 = windows.NewLazySystemDLL("kernel32.dll")
	comctl32 = windows.NewLazySystemDLL("comctl32.dll")
	shell32  = windows.NewLazySystemDLL("shell32.dll")
	ole32    = windows.NewLazySystemDLL("ole32.dll")
	gdi32    = windows.NewLazySystemDLL("gdi32.dll")

	procMessageBoxW              = user32.NewProc("MessageBoxW")
	procRegisterClassExW         = user32.NewProc("RegisterClassExW")
	procCreateWindowExW          = user32.NewProc("CreateWindowExW")
	procDefWindowProcW           = user32.NewProc("DefWindowProcW")
	procShowWindow               = user32.NewProc("ShowWindow")
	procUpdateWindow             = user32.NewProc("UpdateWindow")
	procDestroyWindow            = user32.NewProc("DestroyWindow")
	procGetMessageW              = user32.NewProc("GetMessageW")
	procTranslateMessage         = user32.NewProc("TranslateMessage")
	procDispatchMessageW         = user32.NewProc("DispatchMessageW")
	procPostQuitMessage          = user32.NewProc("PostQuitMessage")
	procPostMessageW             = user32.NewProc("PostMessageW")
	procSendMessageW             = user32.NewProc("SendMessageW")
	procSetWindowTextW           = user32.NewProc("SetWindowTextW")
	procGetSystemMetrics         = user32.NewProc("GetSystemMetrics")
	procLoadCursorW              = user32.NewProc("LoadCursorW")
	procLoadIconW                = user32.NewProc("LoadIconW")
	procSetProcessDpiAware       = user32.NewProc("SetProcessDPIAware")
	procGetModuleHandleW         = kernel32.NewProc("GetModuleHandleW")
	procInitCommonControlsEx     = comctl32.NewProc("InitCommonControlsEx")
	procSHBrowseForFolderW       = shell32.NewProc("SHBrowseForFolderW")
	procSHGetPathFromIDListW     = shell32.NewProc("SHGetPathFromIDListW")
	procCoInitializeEx           = ole32.NewProc("CoInitializeEx")
	procCoTaskMemFree            = ole32.NewProc("CoTaskMemFree")
	procCreateFontW              = gdi32.NewProc("CreateFontW")
	procDeleteObject             = gdi32.NewProc("DeleteObject")
)

const (
	mbOK               = 0x00000000
	mbYesNo            = 0x00000004
	mbYesNoCancel      = 0x00000003
	mbIconInformation  = 0x00000040
	mbIconQuestion     = 0x00000020
	mbIconError        = 0x00000010
	idYes              = 6
	idNo               = 7
	idCancel           = 2
	wsOverlapped       = 0x00000000
	wsCaption          = 0x00C00000
	wsSysMenu          = 0x00080000
	wsChild            = 0x40000000
	wsVisible          = 0x10000000
	wsExTopMost        = 0x00000008
	swShow             = 5
	wmSetFont          = 0x0030
	wmApp              = 0x8000
	wmAppProgress      = wmApp + 1
	wmAppClose         = wmApp + 2
	pbmSetRange32      = 0x0406
	pbmSetPos          = 0x0402
	iccProgressClass   = 0x00000020
	colorBtnFace       = 15
	idcArrow           = 32512
	smCXScreen         = 0
	smCYScreen         = 1
	bifReturnOnlyFSDirs = 0x00000001
	bifNewDialogStyle  = 0x00000040
	bifEditBox         = 0x00000010
	createNoWindow     = 0x08000000
	uninstallRegPrefix = `Software\Microsoft\Windows\CurrentVersion\Uninstall\`
)

func utf16Ptr(s string) *uint16 {
	p, _ := syscall.UTF16PtrFromString(s)
	return p
}

func msgBox(title, body string, flags uint32) int32 {
	ret, _, _ := procMessageBoxW.Call(0, uintptr(unsafe.Pointer(utf16Ptr(body))), uintptr(unsafe.Pointer(utf16Ptr(title))), uintptr(flags))
	return int32(ret)
}

func reportFatal(silent bool, title string, err error) {
	if silent {
		fmt.Fprintf(os.Stderr, "%s: %v\n", title, err)
		return
	}
	msgBox(title, err.Error(), mbOK|mbIconError)
}

type browseInfoW struct {
	hwndOwner      uintptr
	pidlRoot       uintptr
	pszDisplayName *uint16
	lpszTitle      *uint16
	ulFlags        uint32
	lpfn           uintptr
	lParam         uintptr
	iImage         int32
}

func pickInstallFolder(title string) (string, bool) {
	_, _, _ = procCoInitializeEx.Call(0, 2) // COINIT_APARTMENTTHREADED
	var disp [windows.MAX_PATH]uint16
	bi := browseInfoW{
		pszDisplayName: &disp[0],
		lpszTitle:      utf16Ptr(title),
		ulFlags:        bifReturnOnlyFSDirs | bifNewDialogStyle | bifEditBox,
	}
	pidl, _, _ := procSHBrowseForFolderW.Call(uintptr(unsafe.Pointer(&bi)))
	if pidl == 0 {
		return "", false
	}
	defer procCoTaskMemFree.Call(pidl)
	var pathBuf [windows.MAX_PATH]uint16
	ok, _, _ := procSHGetPathFromIDListW.Call(pidl, uintptr(unsafe.Pointer(&pathBuf[0])))
	if ok == 0 {
		return "", false
	}
	return syscall.UTF16ToString(pathBuf[:]), true
}

func runInstall(exePath string, opts installOptions) error {
	_, _, _ = procSetProcessDpiAware.Call()
	appName := buildinfo.AppTitle()
	setupTitle := appName + " 安装程序"

	tr, err := installerpkg.ReadTrailer(exePath)
	if err != nil {
		return fmt.Errorf("此安装包缺少内嵌安装数据: %w", err)
	}

	targetDir := strings.TrimSpace(opts.installDir)
	if targetDir == "" {
		targetDir = defaultInstallDir()
	}

	if !opts.silent && !opts.extractOnly {
		needMB := float64(tr.UncompressedBytes) / (1024 * 1024)
		prompt := fmt.Sprintf(
			"即将安装 %s（含内置 Chromium 浏览器引擎，约 %.0f MB）。\n\n默认安装目录：\n%s\n\n• 点击「是」立即安装到此目录\n• 点击「否」选择其他安装目录\n• 点击「取消」退出安装",
			appName, needMB, targetDir,
		)
		choice := msgBox(setupTitle, prompt, mbYesNoCancel|mbIconQuestion)
		switch choice {
		case idCancel:
			return nil
		case idNo:
			picked, ok := pickInstallFolder("选择 " + appName + " 安装目录")
			if !ok || strings.TrimSpace(picked) == "" {
				return nil
			}
			// Append appName subfolder if user picked a parent folder like D:\Apps.
			base := filepath.Base(strings.TrimRight(picked, `\/`))
			if !strings.EqualFold(base, appName) && !strings.EqualFold(base, "kephal") {
				picked = filepath.Join(picked, appName)
			}
			targetDir = picked
		}
	}

	// Ensure running Kephal processes are stopped cleanly before replacing kephal.exe / libcef.dll.
	if !opts.extractOnly && isProcessRunning(appExeName()) {
		if !opts.silent {
			ans := msgBox(setupTitle, fmt.Sprintf("检测到 %s 正在运行。\n\n是否自动关闭正在运行的 %s 并继续安装？", appName, appName), mbYesNo|mbIconQuestion)
			if ans != idYes {
				return errors.New("请先关闭正在运行的 " + appName + "，然后重新运行安装程序")
			}
		}
		stopRunningApp(appExeName())
	}

	var prog *progressWindow
	if !opts.silent {
		prog = startProgressWindow(setupTitle, fmt.Sprintf("正在校验并安装 %s（含内置浏览器引擎）到 %s ...", appName, targetDir))
		defer prog.Close()
	}

	lastPct := -1
	_, err = installerpkg.VerifyAndExtract(exePath, targetDir, func(done, total int64, current string) {
		if prog == nil || total <= 0 {
			return
		}
		pct := int(done * 100 / total)
		if pct > 100 {
			pct = 100
		}
		if pct != lastPct {
			lastPct = pct
			status := fmt.Sprintf("正在释放文件 (%d%%)...", pct)
			if current != "" {
				status = fmt.Sprintf("正在释放 (%d%%): %s", pct, filepath.Base(current))
			}
			prog.Update(pct, status)
		}
	})
	if err != nil {
		return err
	}

	if opts.extractOnly {
		return nil
	}

	if prog != nil {
		prog.Update(99, "正在创建快捷方式与卸载信息...")
	}

	exeTarget := filepath.Join(targetDir, appExeName())
	uninstallExe := filepath.Join(targetDir, "uninstall.exe")
	_ = installerpkg.WriteStubCopy(exePath, uninstallExe, tr)

	if !opts.noShortcuts {
		_ = createWindowsShortcuts(appName, exeTarget, targetDir)
	}
	_ = registerUninstallEntry(appName, exeTarget, uninstallExe, targetDir, tr.UncompressedBytes)

	if prog != nil {
		prog.Update(100, "安装完成！")
		prog.Close()
		prog = nil
	}

	if !opts.noLaunch {
		cmd := exec.Command(exeTarget)
		cmd.Dir = targetDir
		_ = cmd.Start()
	}
	return nil
}

func runUninstall(targetDir string, silent bool) error {
	appName := buildinfo.AppTitle()
	title := appName + " 卸载程序"
	if !silent {
		ans := msgBox(title, fmt.Sprintf("确定要从以下目录卸载 %s 吗？\n\n%s\n\n（你的会话记录与配置文件位于用户目录，不会被删除）", appName, targetDir), mbYesNo|mbIconQuestion)
		if ans != idYes {
			return nil
		}
	}
	stopRunningApp(appExeName())
	removeWindowsShortcuts(appName)
	unregisterUninstallEntry(appName)

	// Remove installed payload items cleanly (never touch unrelated user files).
	for _, rel := range []string{
		appExeName(),
		"Kephal Browser Engine",
		"browser-engine",
		"README.md",
		"LICENSE",
		"dependencies.txt",
		"docs",
		"licenses",
	} {
		_ = os.RemoveAll(filepath.Join(targetDir, rel))
	}

	// Schedule self-deletion of uninstall.exe and empty install directory after exit.
	if selfExe, err := os.Executable(); err == nil {
		script := fmt.Sprintf(`ping 127.0.0.1 -n 2 > nul & del /f /q "%s" & rmdir "%s" 2>nul`, selfExe, targetDir)
		cmd := exec.Command("cmd.exe", "/C", script)
		cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
		_ = cmd.Start()
	}
	if !silent {
		msgBox(title, appName+" 已成功卸载。", mbOK|mbIconInformation)
	}
	return nil
}

func isProcessRunning(imageName string) bool {
	cmd := exec.Command("tasklist", "/FI", "IMAGENAME eq "+imageName, "/NH")
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
	out, err := cmd.Output()
	if err != nil {
		return false
	}
	return strings.Contains(strings.ToLower(string(out)), strings.ToLower(imageName))
}

func stopRunningApp(imageName string) {
	cmd := exec.Command("taskkill", "/F", "/IM", imageName)
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
	_ = cmd.Run()
	for i := 0; i < 20; i++ {
		if !isProcessRunning(imageName) {
			return
		}
		time.Sleep(150 * time.Millisecond)
	}
}

func escapePS(s string) string {
	return strings.ReplaceAll(s, "'", "''")
}

func createWindowsShortcuts(appName, targetExe, workDir string) error {
	startMenu := filepath.Join(os.Getenv("APPDATA"), "Microsoft", "Windows", "Start Menu", "Programs", appName+".lnk")
	desktop := filepath.Join(os.Getenv("USERPROFILE"), "Desktop", appName+".lnk")
	var script strings.Builder
	script.WriteString("$ws = New-Object -ComObject WScript.Shell\n")
	for _, lnk := range []string{startMenu, desktop} {
		if strings.TrimSpace(lnk) == "" {
			continue
		}
		_ = os.MkdirAll(filepath.Dir(lnk), 0o755)
		fmt.Fprintf(&script,
			"$s = $ws.CreateShortcut('%s'); $s.TargetPath = '%s'; $s.WorkingDirectory = '%s'; $s.IconLocation = '%s,0'; $s.Save()\n",
			escapePS(lnk), escapePS(targetExe), escapePS(workDir), escapePS(targetExe),
		)
	}
	cmd := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", script.String())
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
	return cmd.Run()
}

func removeWindowsShortcuts(appName string) {
	_ = os.Remove(filepath.Join(os.Getenv("APPDATA"), "Microsoft", "Windows", "Start Menu", "Programs", appName+".lnk"))
	_ = os.Remove(filepath.Join(os.Getenv("USERPROFILE"), "Desktop", appName+".lnk"))
}

func uninstallRegKeyName(appName string) string {
	return uninstallRegPrefix + strings.ReplaceAll(appName, " ", "")
}

func registerUninstallEntry(appName, exePath, uninstallExe, installDir string, rawBytes uint64) error {
	k, _, err := registry.CreateKey(registry.CURRENT_USER, uninstallRegKeyName(appName), registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer k.Close()
	_ = k.SetStringValue("DisplayName", appName)
	_ = k.SetStringValue("DisplayVersion", "0.1.0")
	_ = k.SetStringValue("Publisher", "Kephal")
	_ = k.SetStringValue("DisplayIcon", exePath+",0")
	_ = k.SetStringValue("InstallLocation", installDir)
	_ = k.SetStringValue("UninstallString", fmt.Sprintf(`"%s" --uninstall`, uninstallExe))
	_ = k.SetDWordValue("NoModify", 1)
	_ = k.SetDWordValue("NoRepair", 1)
	if rawBytes > 0 {
		_ = k.SetDWordValue("EstimatedSize", uint32(rawBytes/1024))
	}
	return nil
}

func unregisterUninstallEntry(appName string) {
	_ = registry.DeleteKey(registry.CURRENT_USER, uninstallRegKeyName(appName))
}

// --- Native Win32 Progress Window ---

type wndClassExW struct {
	cbSize        uint32
	style         uint32
	lpfnWndProc   uintptr
	cbClsExtra    int32
	cbWndExtra    int32
	hInstance     uintptr
	hIcon         uintptr
	hCursor       uintptr
	hbrBackground uintptr
	lpszMenuName  *uint16
	lpszClassName *uint16
	hIconSm       uintptr
}

type winMsg struct {
	hwnd    uintptr
	message uint32
	wParam  uintptr
	lParam  uintptr
	time    uint32
	pt      struct{ x, y int32 }
}

type initCommonControlsExStruct struct {
	dwSize uint32
	dwICC  uint32
}

type progressWindow struct {
	mu       sync.Mutex
	hwnd     uintptr
	label    uintptr
	bar      uintptr
	font     uintptr
	pendingS string
	pendingP int
	done     chan struct{}
	closed   bool
}

var (
	activeProgMu sync.Mutex
	activeProg   *progressWindow
)

func startProgressWindow(title, initialText string) *progressWindow {
	pw := &progressWindow{
		pendingS: initialText,
		done:     make(chan struct{}),
	}
	ready := make(chan struct{})
	go func() {
		runtime.LockOSThread()
		defer close(pw.done)

		icc := initCommonControlsExStruct{dwSize: uint32(unsafe.Sizeof(initCommonControlsExStruct{})), dwICC: iccProgressClass}
		_, _, _ = procInitCommonControlsEx.Call(uintptr(unsafe.Pointer(&icc)))

		hInst, _, _ := procGetModuleHandleW.Call(0)
		className := utf16Ptr("KephalInstallerProgressWnd")
		cursor, _, _ := procLoadCursorW.Call(0, idcArrow)
		icon, _, _ := procLoadIconW.Call(hInst, 1)

		activeProgMu.Lock()
		activeProg = pw
		activeProgMu.Unlock()

		wc := wndClassExW{
			cbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
			lpfnWndProc:   syscall.NewCallback(progressWndProc),
			hInstance:     hInst,
			hIcon:         icon,
			hCursor:       cursor,
			hbrBackground: uintptr(colorBtnFace + 1),
			lpszClassName: className,
			hIconSm:       icon,
		}
		_, _, _ = procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

		const w, h = 480, 148
		sw, _, _ := procGetSystemMetrics.Call(smCXScreen)
		sh, _, _ := procGetSystemMetrics.Call(smCYScreen)
		x := (int(sw) - w) / 2
		y := (int(sh) - h) / 2

		hwnd, _, _ := procCreateWindowExW.Call(
			wsExTopMost,
			uintptr(unsafe.Pointer(className)),
			uintptr(unsafe.Pointer(utf16Ptr(title))),
			wsOverlapped|wsCaption|wsSysMenu,
			uintptr(x), uintptr(y), w, h,
			0, 0, hInst, 0,
		)
		if hwnd == 0 {
			close(ready)
			return
		}

		fontHeight := int32(-14)
		font, _, _ := procCreateFontW.Call(
			uintptr(fontHeight), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0,
			uintptr(unsafe.Pointer(utf16Ptr("Segoe UI"))),
		)
		label, _, _ := procCreateWindowExW.Call(
			0,
			uintptr(unsafe.Pointer(utf16Ptr("STATIC"))),
			uintptr(unsafe.Pointer(utf16Ptr(initialText))),
			wsChild|wsVisible,
			20, 20, w-56, 36,
			hwnd, 0, hInst, 0,
		)
		bar, _, _ := procCreateWindowExW.Call(
			0,
			uintptr(unsafe.Pointer(utf16Ptr("msctls_progress32"))),
			0,
			wsChild|wsVisible,
			20, 68, w-56, 22,
			hwnd, 0, hInst, 0,
		)
		if font != 0 {
			_, _, _ = procSendMessageW.Call(label, wmSetFont, font, 1)
		}
		_, _, _ = procSendMessageW.Call(bar, pbmSetRange32, 0, 100)
		_, _, _ = procSendMessageW.Call(bar, pbmSetPos, 0, 0)

		pw.mu.Lock()
		pw.hwnd = hwnd
		pw.label = label
		pw.bar = bar
		pw.font = font
		pw.mu.Unlock()

		_, _, _ = procShowWindow.Call(hwnd, swShow)
		_, _, _ = procUpdateWindow.Call(hwnd)
		close(ready)

		var m winMsg
		for {
			r, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
			if int32(r) <= 0 {
				break
			}
			_, _, _ = procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
			_, _, _ = procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
		}
		if font != 0 {
			_, _, _ = procDeleteObject.Call(font)
		}
	}()
	<-ready
	return pw
}

func progressWndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case wmAppProgress:
		activeProgMu.Lock()
		pw := activeProg
		activeProgMu.Unlock()
		if pw != nil {
			pw.mu.Lock()
			pct := pw.pendingP
			txt := pw.pendingS
			bar := pw.bar
			lbl := pw.label
			pw.mu.Unlock()
			if bar != 0 {
				_, _, _ = procSendMessageW.Call(bar, pbmSetPos, uintptr(pct), 0)
			}
			if lbl != 0 {
				_, _, _ = procSetWindowTextW.Call(lbl, uintptr(unsafe.Pointer(utf16Ptr(txt))))
			}
		}
		return 0
	case wmAppClose:
		_, _, _ = procDestroyWindow.Call(hwnd)
		_, _, _ = procPostQuitMessage.Call(0)
		return 0
	}
	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
	return ret
}

func (p *progressWindow) Update(pct int, text string) {
	if p == nil {
		return
	}
	p.mu.Lock()
	hwnd := p.hwnd
	p.pendingP = pct
	p.pendingS = text
	p.mu.Unlock()
	if hwnd != 0 {
		_, _, _ = procPostMessageW.Call(hwnd, wmAppProgress, 0, 0)
	}
}

func (p *progressWindow) Close() {
	if p == nil {
		return
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	hwnd := p.hwnd
	p.mu.Unlock()
	if hwnd != 0 {
		_, _, _ = procPostMessageW.Call(hwnd, wmAppClose, 0, 0)
		select {
		case <-p.done:
		case <-time.After(2 * time.Second):
		}
	}
}
