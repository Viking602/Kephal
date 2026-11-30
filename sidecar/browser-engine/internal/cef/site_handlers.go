package cef

import (
	"unsafe"

	"github.com/ebitengine/purego"
)

type permissionHandler struct {
	Base                        BaseRefCounted
	RequestMedia, Show, Dismiss uintptr
}

type downloadHandler struct {
	Base                         BaseRefCounted
	CanDownload, Before, Updated uintptr
}

type permissionWrap struct {
	handler permissionHandler
	tabID   uint64
}

type downloadWrap struct {
	handler downloadHandler
	tabID   uint64
}

type siteHandlers struct {
	permission permissionWrap
	download   downloadWrap
	fileDialog fileDialogWrap
}

// The callback interfaces are reference counted by CEF. The browser engine
// retains a callback only when it's waiting for a decision from the desktop.
type MediaAccessCallback struct {
	Base         BaseRefCounted
	Cont, Cancel uintptr
}

type PermissionPromptCallback struct {
	Base BaseRefCounted
	Cont uintptr
}

type BeforeDownloadCallback struct {
	Base BaseRefCounted
	Cont uintptr
}

type DownloadItemCallback struct {
	Base                  BaseRefCounted
	Cancel, Pause, Resume uintptr
}

// cef_download_item_t, API 15800.
type downloadItem struct {
	Base                                                         BaseRefCounted
	IsValid, IsInProgress, IsComplete, IsCanceled, IsInterrupted uintptr
	GetInterruptReason, GetCurrentSpeed, GetPercentComplete      uintptr
	GetTotalBytes, GetReceivedBytes, GetStartTime, GetEndTime    uintptr
	GetFullPath, GetID, GetURL, GetOriginalURL                   uintptr
	GetSuggestedFileName, GetContentDisposition, GetMimeType     uintptr
	IsPaused                                                     uintptr // CEF_API_ADDED(14400)
}

type Download struct {
	ID                                      uint32
	Name, MIME, URL, Path                   string
	Received, Total                         int64
	Complete, Canceled, Interrupted, Paused bool
}

func downloadInfo(ptr uintptr, suggestedName string) (Download, bool) {
	if ptr == 0 {
		return Download{}, false
	}
	item := (*downloadItem)(unsafe.Pointer(ptr))
	if item.Base.Size < unsafe.Sizeof(*item) || Call1(item.IsValid, ptr) == 0 {
		return Download{}, false
	}
	getString := func(fn uintptr) string {
		value := Call1(fn, ptr)
		defer global.FreeUserfreeString(value)
		return FromCEFString(value)
	}
	if suggestedName == "" {
		suggestedName = getString(item.GetSuggestedFileName)
	}
	return Download{
		ID: uint32(Call1(item.GetID, ptr)), Name: suggestedName,
		MIME: getString(item.GetMimeType), URL: getString(item.GetURL), Path: getString(item.GetFullPath),
		Received: int64(Call1(item.GetReceivedBytes, ptr)), Total: int64(Call1(item.GetTotalBytes, ptr)),
		Complete: Call1(item.IsComplete, ptr) != 0, Canceled: Call1(item.IsCanceled, ptr) != 0,
		Interrupted: Call1(item.IsInterrupted, ptr) != 0, Paused: Call1(item.IsPaused, ptr) != 0,
	}, true
}

var (
	cbPermission, cbRequestMedia, cbShowPermission, cbDismissPermission uintptr
	cbDownload, cbCanDownload, cbBeforeDownload, cbDownloadUpdated      uintptr
)

func (h *siteHandlers) init(tabID uint64, client *Client) {
	h.permission.tabID = tabID
	permission := &h.permission.handler
	initBase(&permission.Base, unsafe.Sizeof(*permission))
	permission.RequestMedia = cbRequestMedia
	permission.Show = cbShowPermission
	permission.Dismiss = cbDismissPermission
	client.GetPermissionHandler = cbPermission

	h.download.tabID = tabID
	download := &h.download.handler
	initBase(&download.Base, unsafe.Sizeof(*download))
	download.CanDownload = cbCanDownload
	download.Before = cbBeforeDownload
	download.Updated = cbDownloadUpdated
	client.GetDownloadHandler = cbDownload
	h.fileDialog.init(tabID, client)
}

func initSiteCallbacks() {
	permissionTab := func(self uintptr) *tabEntry {
		return lookupTab((*permissionWrap)(unsafe.Pointer(self)).tabID)
	}
	downloadTab := func(self uintptr) *tabEntry {
		return lookupTab((*downloadWrap)(unsafe.Pointer(self)).tabID)
	}
	cbPermission = purego.NewCallback(func(self uintptr) uintptr {
		if e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID); e != nil {
			return uintptr(unsafe.Pointer(&e.handlers.Site.permission.handler))
		}
		return 0
	})
	cbRequestMedia = purego.NewCallback(func(self, _, _, origin, mask, cb uintptr) uintptr {
		if e := permissionTab(self); e != nil && cb != 0 &&
			e.cb.OnPermission(FromCEFString(origin), uint32(mask), true, 0, cb) {
			return 1
		}
		return 0
	})
	cbShowPermission = purego.NewCallback(func(self, _, id, origin, mask, cb uintptr) uintptr {
		if e := permissionTab(self); e != nil && cb != 0 &&
			e.cb.OnPermission(FromCEFString(origin), uint32(mask), false, uint64(id), cb) {
			return 1
		}
		return 0
	})
	cbDismissPermission = purego.NewCallback(func(self, _, id, _ uintptr) uintptr {
		if e := permissionTab(self); e != nil {
			e.cb.OnPermissionDismissed(uint64(id))
		}
		return 0
	})
	cbDownload = purego.NewCallback(func(self uintptr) uintptr {
		if e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID); e != nil {
			return uintptr(unsafe.Pointer(&e.handlers.Site.download.handler))
		}
		return 0
	})
	cbCanDownload = purego.NewCallback(func(self, _, _, _ uintptr) uintptr {
		if downloadTab(self) != nil {
			return 1
		}
		return 0
	})
	cbBeforeDownload = purego.NewCallback(func(self, _, item, name, cb uintptr) uintptr {
		if e := downloadTab(self); e != nil && cb != 0 {
			if file, ok := downloadInfo(item, FromCEFString(name)); ok && e.cb.OnBeforeDownload(file, cb) {
				return 1
			}
		}
		return 0
	})
	cbDownloadUpdated = purego.NewCallback(func(self, _, item, cb uintptr) uintptr {
		if e := downloadTab(self); e != nil {
			if file, ok := downloadInfo(item, ""); ok {
				e.cb.OnDownloadUpdated(file, cb)
			}
		}
		return 0
	})
	initFileDialogCallbacks()
}
