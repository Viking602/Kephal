//go:build windows

package platform

import (
	"os/exec"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32DLL               = windows.NewLazySystemDLL("kernel32.dll")
	procSetProcessInformation = kernel32DLL.NewProc("SetProcessInformation")
	winmmDLL                  = windows.NewLazySystemDLL("winmm.dll")
	procTimeBeginPeriod       = winmmDLL.NewProc("timeBeginPeriod")
	procTimeEndPeriod         = winmmDLL.NewProc("timeEndPeriod")
	user32DLL                 = windows.NewLazySystemDLL("user32.dll")
	procSysParamInfoW         = user32DLL.NewProc("SystemParametersInfoW")
	procMapVirtualKeyW        = user32DLL.NewProc("MapVirtualKeyW")
	procEnumDisplaySettingsW  = user32DLL.NewProc("EnumDisplaySettingsW")
)

const (
	spiGetWheelScrollLines          = 0x0068
	spiGetWheelScrollChars          = 0x006C
	mapVKToVSCEx                    = 4
	enumCurrentSettings             = 0xFFFFFFFF
	processPowerThrottling          = 4
	powerThrottlingVersion          = 1
	powerThrottlingExecutionSpeed   = 0x1
	powerThrottlingIgnoreTimerRes   = 0x4
)

type processPowerThrottlingState struct {
	version     uint32
	controlMask uint32
	stateMask   uint32
}

type devModeW struct {
	deviceName       [32]uint16
	specVersion      uint16
	driverVersion    uint16
	size             uint16
	driverExtra      uint16
	fields           uint32
	positionOrOrient [16]byte
	color            int16
	duplex           int16
	yResolution      int16
	ttOption         int16
	collate          int16
	formName         [32]uint16
	logPixels        uint16
	bitsPerPel       uint32
	pelsWidth        uint32
	pelsHeight       uint32
	displayFlags     uint32
	displayFrequency uint32
	icmMethod        uint32
	icmIntent        uint32
	mediaType        uint32
	ditherType       uint32
	reserved1        uint32
	reserved2        uint32
	panningWidth     uint32
	panningHeight    uint32
}

var (
	wheelCacheMu    sync.Mutex
	wheelCachedAt   time.Time
	wheelLinesCache float32 = 3
	wheelCharsCache float32 = 3
)

// InitProcess binds the sidecar process (and all child Chromium processes) to a
// Windows JobObject with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, opts out of
// Windows 11 timer-resolution throttling, and enables 1ms timer resolution.
func InitProcess() func() {
	attachKillOnCloseJob()
	disablePowerThrottling()
	r, _, _ := procTimeBeginPeriod.Call(1)
	timerOK := r == 0
	return func() {
		if timerOK {
			_, _, _ = procTimeEndPeriod.Call(1)
		}
	}
}

func disablePowerThrottling() {
	if procSetProcessInformation.Find() != nil {
		return
	}
	call := func(controlMask uint32) bool {
		state := processPowerThrottlingState{
			version:     powerThrottlingVersion,
			controlMask: controlMask,
			stateMask:   0,
		}
		r1, _, _ := procSetProcessInformation.Call(
			uintptr(windows.CurrentProcess()),
			processPowerThrottling,
			uintptr(unsafe.Pointer(&state)),
			unsafe.Sizeof(state),
		)
		return r1 != 0
	}
	if call(powerThrottlingExecutionSpeed | powerThrottlingIgnoreTimerRes) {
		return
	}
	// Pre-Windows 11 22H2 rejects PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION (0x4);
	// fall back to opting out of execution-speed EcoQoS throttling alone so a sidecar
	// spawned by the detached background daemon never gets CPU-throttled.
	_ = call(powerThrottlingExecutionSpeed)
}

// DisplayRefreshRate returns the primary Windows display OSR target refresh
// rate in [60, 250] Hz. For displays above 250 Hz (e.g. 360/480/500 Hz) it
// picks an integer divisor <= 250 Hz so CEF aligns cleanly with VBlanks.
func DisplayRefreshRate() int32 {
	if procEnumDisplaySettingsW.Find() != nil {
		return 60
	}
	var dm devModeW
	dm.size = uint16(unsafe.Sizeof(dm))
	r, _, _ := procEnumDisplaySettingsW.Call(0, enumCurrentSettings, uintptr(unsafe.Pointer(&dm)))
	if r == 0 || dm.displayFrequency < 60 {
		return 60
	}
	return targetRefreshRate(int32(dm.displayFrequency))
}

func targetRefreshRate(displayHz int32) int32 {
	if displayHz < 60 {
		return 60
	}
	const maxTargetHz = 250
	if displayHz <= maxTargetHz {
		return displayHz
	}
	for div := int32(2); div <= 8; div++ {
		if rate := displayHz / div; rate <= maxTargetHz {
			if rate < 60 {
				return 60
			}
			return rate
		}
	}
	return maxTargetHz
}

func attachKillOnCloseJob() {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return
	}
	var info windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | windows.JOB_OBJECT_LIMIT_BREAKAWAY_OK
	_, err = windows.SetInformationJobObject(
		job,
		windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info)),
	)
	if err != nil {
		_ = windows.CloseHandle(job)
		return
	}
	if err := windows.AssignProcessToJobObject(job, windows.CurrentProcess()); err != nil {
		_ = windows.CloseHandle(job)
		return
	}
	// Intentionally keep job handle open for process lifetime so OS reaps all children on exit.
}

// mygoWindowsWheelLineDIPs matches MyGo's Windows WM_MOUSEWHEEL conversion
// (dist = delta / 120 * wheelLines * 33).
const mygoWindowsWheelLineDIPs = 33.0

// WheelDelta normalizes logical DIP scroll deltas into Windows WHEEL_DELTA (120)
// units so legacy SendMouseWheelEvent scrolls at matching physical speed.
func WheelDelta(dx, dy float32) (float32, float32) {
	lines, chars := readWheelConfig()
	conv := func(px, mult float32) float32 {
		if px == 0 {
			return 0
		}
		return px * 120.0 / (mult * mygoWindowsWheelLineDIPs)
	}
	return conv(dx, chars), conv(dy, lines)
}

// WheelTicks converts logical DIP scroll deltas into wheel detent ticks
// (1.0 per standard Windows notch) for CEF 158 SendWheelEvent.
func WheelTicks(dx, dy float32) (float32, float32) {
	lines, chars := readWheelConfig()
	conv := func(px, mult float32) float32 {
		if px == 0 {
			return 0
		}
		return px / (mult * mygoWindowsWheelLineDIPs)
	}
	return conv(dx, chars), conv(dy, lines)
}

func readWheelConfig() (lines, chars float32) {
	now := time.Now()
	wheelCacheMu.Lock()
	if !wheelCachedAt.IsZero() && now.Sub(wheelCachedAt) < 5*time.Second {
		l, c := wheelLinesCache, wheelCharsCache
		wheelCacheMu.Unlock()
		return l, c
	}
	wheelCacheMu.Unlock()

	readSys := func(action uintptr) float32 {
		var val uint32 = 3
		r, _, _ := procSysParamInfoW.Call(action, 0, uintptr(unsafe.Pointer(&val)), 0)
		if r != 0 && val >= 1 && val < 1000 {
			return float32(val)
		}
		return 3
	}
	l := readSys(spiGetWheelScrollLines)
	c := readSys(spiGetWheelScrollChars)

	wheelCacheMu.Lock()
	wheelLinesCache, wheelCharsCache, wheelCachedAt = l, c, now
	wheelCacheMu.Unlock()
	return l, c
}

// MapScanCode converts a Windows VK code into WM_KEYDOWN lParam scan bits.
func MapScanCode(vk int32) int32 {
	r, _, _ := procMapVirtualKeyW.Call(uintptr(vk), mapVKToVSCEx)
	scan := uint32(r)
	var ext uint32
	if scan&0xFF00 == 0xE000 {
		ext = 1 << 24
	}
	return int32(((scan & 0xFF) << 16) | ext | 1)
}

func EnsurePrivateDir(_ string) {}

// HideCmd configures child processes (e.g. headless Chromium) so Windows never
// creates a console or flashes a window handle during startup.
func HideCmd(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.HideWindow = true
	cmd.SysProcAttr.CreationFlags |= windows.CREATE_NO_WINDOW
}

// BindChildProcessTree attaches a newly spawned child process (such as headless
// Chromium) to a dedicated JobObject so closing the returned function immediately
// terminates the entire Chromium process tree (browser, GPU, renderer, crashpad).
func BindChildProcessTree(pid int) func() {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return func() {}
	}
	var info windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	if _, err := windows.SetInformationJobObject(
		job,
		windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info)),
	); err != nil {
		_ = windows.CloseHandle(job)
		return func() {}
	}
	proc, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(pid))
	if err != nil {
		_ = windows.CloseHandle(job)
		return func() {}
	}
	_ = windows.AssignProcessToJobObject(job, proc)
	_ = windows.CloseHandle(proc)
	return func() {
		_ = windows.TerminateJobObject(job, 0)
		_ = windows.CloseHandle(job)
	}
}
