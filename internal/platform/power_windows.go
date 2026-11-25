//go:build windows

package platform

import (
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	// ProcessPowerThrottling is PROCESS_INFORMATION_CLASS::ProcessPowerThrottling.
	processPowerThrottling = 4

	processPowerThrottlingCurrentVersion = 1
	// PROCESS_POWER_THROTTLING_EXECUTION_SPEED disables EcoQoS / Efficiency Mode
	// CPU throttling when ControlMask sets this bit and StateMask clears it.
	processPowerThrottlingExecutionSpeed = 0x1
	// PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION (Windows 11 22H2+) stops
	// Windows from coalescing/throttling timers when all windows are hidden or
	// minimized when ControlMask sets this bit and StateMask clears it.
	processPowerThrottlingIgnoreTimerResolution = 0x4
)

type processPowerThrottlingState struct {
	Version     uint32
	ControlMask uint32
	StateMask   uint32
}

var (
	modKernel32Power          = windows.NewLazySystemDLL("kernel32.dll")
	procSetProcessInformation = modKernel32Power.NewProc("SetProcessInformation")
)

// DisableBackgroundThrottling opts the current process out of Windows 11
// EcoQoS execution throttling and background timer resolution throttling so
// streaming agent turns, IPC polling, and token/s timing keep working at full
// accuracy even when the Vortex window is unfocused, covered, or minimized.
func DisableBackgroundThrottling() error {
	return disableProcessPowerThrottling(windows.CurrentProcess())
}

func disableProcessPowerThrottling(handle windows.Handle) error {
	if handle == 0 {
		return nil
	}
	if err := procSetProcessInformation.Find(); err != nil {
		// Older Windows versions without SetProcessInformation do not apply EcoQoS.
		return nil
	}
	if err := setProcessPowerThrottling(handle, processPowerThrottlingExecutionSpeed|processPowerThrottlingIgnoreTimerResolution, 0); err == nil {
		return nil
	}
	// Pre-Windows 11 22H2 rejects PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION (0x4);
	// fall back to opting out of execution-speed EcoQoS throttling alone.
	if err := setProcessPowerThrottling(handle, processPowerThrottlingExecutionSpeed, 0); err != nil {
		return fmt.Errorf("disable process power throttling: %w", err)
	}
	return nil
}

func setProcessPowerThrottling(handle windows.Handle, controlMask, stateMask uint32) error {
	state := processPowerThrottlingState{
		Version:     processPowerThrottlingCurrentVersion,
		ControlMask: controlMask,
		StateMask:   stateMask,
	}
	r1, _, err := procSetProcessInformation.Call(
		uintptr(handle),
		uintptr(processPowerThrottling),
		uintptr(unsafe.Pointer(&state)),
		uintptr(unsafe.Sizeof(state)),
	)
	if r1 == 0 {
		if err != nil && err != windows.ERROR_SUCCESS {
			return err
		}
		return windows.ERROR_GEN_FAILURE
	}
	return nil
}
