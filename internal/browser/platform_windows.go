//go:build windows

package browser

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
	"kephal/internal/domain"
)

const (
	EngineBundleName = "Kephal Browser Engine"
	EngineBinRel     = "kephal-browser-engine.exe"
)

// EngineSocketPath returns the per-dataDir private AF_UNIX socket path for the browser engine.
// Windows 10 1803+ supports AF_UNIX natively via Go's net.Dial("unix", path) with zero CGO,
// keeping the socket path <= 107 bytes.
func EngineSocketPath(dataDir string) string {
	path := filepath.Join(dataDir, "browser.sock")
	if len(path) <= 107 {
		return path
	}
	key := domain.Digest([]byte(strings.ToLower(filepath.Clean(dataDir))))
	return filepath.Join(os.TempDir(), "kephal-br-"+key[:20]+".sock")
}

// VerifyEngineTrust checks Windows Authenticode signatures on .exe and .dll binaries
// inside bundleDir when a publisher trust rule is configured.
func VerifyEngineTrust(bundleDir, expectedPublisher string) error {
	if expectedPublisher == "" {
		return nil
	}
	wintrust := windows.NewLazySystemDLL("wintrust.dll")
	winVerifyTrust := wintrust.NewProc("WinVerifyTrust")
	if err := winVerifyTrust.Find(); err != nil {
		return fmt.Errorf("wintrust.dll unavailable: %w", err)
	}
	// WINTRUST_ACTION_GENERIC_VERIFY_V2 {00AAC56B-CD44-11d0-8CC2-00C04FC295EE}
	actionGUID := windows.GUID{
		Data1: 0x00aac56b,
		Data2: 0xcd44,
		Data3: 0x11d0,
		Data4: [8]byte{0x8c, 0xc2, 0x00, 0xc0, 0x4f, 0xc2, 0x95, 0xee},
	}
	type winTrustFileInfo struct {
		cbStruct       uint32
		pcwszFilePath  *uint16
		hFile          windows.Handle
		pgKnownSubject *windows.GUID
	}
	type winTrustData struct {
		cbStruct            uint32
		pPolicyCallbackData uintptr
		pSIPClientData      uintptr
		dwUIChoice          uint32
		fdwRevocationChecks uint32
		dwUnionChoice       uint32
		pFile               *winTrustFileInfo
		dwStateAction       uint32
		hWVTStateData       windows.Handle
		pwszURLReference    *uint16
		dwProvFlags         uint32
		dwUIContext         uint32
	}
	const (
		wtdUINone            = 2
		wtdRevokeNone        = 0
		wtdChoiceFile        = 1
		wtdStateActionVerify = 1
		wtdStateActionClose  = 2
	)
	checkFile := func(path string) error {
		p, err := syscall.UTF16PtrFromString(path)
		if err != nil {
			return err
		}
		fi := winTrustFileInfo{cbStruct: uint32(unsafe.Sizeof(winTrustFileInfo{})), pcwszFilePath: p}
		td := winTrustData{
			cbStruct:            uint32(unsafe.Sizeof(winTrustData{})),
			dwUIChoice:          wtdUINone,
			fdwRevocationChecks: wtdRevokeNone,
			dwUnionChoice:       wtdChoiceFile,
			pFile:               &fi,
			dwStateAction:       wtdStateActionVerify,
		}
		r, _, _ := winVerifyTrust.Call(
			uintptr(windows.InvalidHandle),
			uintptr(unsafe.Pointer(&actionGUID)),
			uintptr(unsafe.Pointer(&td)),
		)
		td.dwStateAction = wtdStateActionClose
		_, _, _ = winVerifyTrust.Call(
			uintptr(windows.InvalidHandle),
			uintptr(unsafe.Pointer(&actionGUID)),
			uintptr(unsafe.Pointer(&td)),
		)
		if r != 0 {
			return fmt.Errorf("Authenticode verification failed for %s (0x%08x)", filepath.Base(path), uint32(r))
		}
		return nil
	}
	matches, _ := filepath.Glob(filepath.Join(bundleDir, "*.exe"))
	dlls, _ := filepath.Glob(filepath.Join(bundleDir, "*.dll"))
	matches = append(matches, dlls...)
	for _, f := range matches {
		if err := checkFile(f); err != nil {
			return err
		}
	}
	return nil
}

func prepareInstalledEngineBundle(bundleDir, version, enginesRoot string) error {
	_ = bundleDir
	_ = version
	_ = enginesRoot
	return nil
}

func platformExtraEnv(bundleDir string) []string {
	_ = bundleDir
	return nil
}
