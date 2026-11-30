package cef

import (
	"unsafe"

	"github.com/ebitengine/purego"
)

type fileDialogWrap struct {
	Base         BaseRefCounted
	OnFileDialog uintptr
	tabID        uint64
}

type fileDialogCallback struct {
	Base         BaseRefCounted
	Cont, Cancel uintptr
}

var cbFileDialog, cbSelectFile uintptr

func (h *fileDialogWrap) init(id uint64, client *Client) {
	initBase(&h.Base, unsafe.Offsetof(h.tabID))
	h.tabID, h.OnFileDialog = id, cbSelectFile
	client.GetDialogHandler = cbFileDialog
}

func initFileDialogCallbacks() {
	cbFileDialog = purego.NewCallback(func(self uintptr) uintptr {
		if e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID); e != nil && global.stringListAlloc != nil &&
			global.stringListFree != nil && global.stringListAppend != nil {
			return uintptr(unsafe.Pointer(&e.handlers.Site.fileDialog))
		}
		return 0
	})
	cbSelectFile = purego.NewCallback(func(self, _, mode, _, path, filters, _, _, callback uintptr) uintptr {
		e := lookupTab((*fileDialogWrap)(unsafe.Pointer(self)).tabID)
		if e != nil && callback != 0 &&
			e.cb.OnFileDialog(int32(mode), FromCEFString(path), global.readStringList(filters), callback) {
			return 1
		}
		return 0
	})
}

func (l *Lib) readStringList(list uintptr) []string {
	if list == 0 || l.stringListSize == nil || l.stringListValue == nil {
		return nil
	}
	n := min(l.stringListSize(list), 100)
	values := make([]string, 0, n)
	for i := uintptr(0); i < n; i++ {
		var s StringUTF16
		if l.stringListValue(list, i, uintptr(unsafe.Pointer(&s))) != 0 {
			values = append(values, FromCEFString(uintptr(unsafe.Pointer(&s))))
		}
		l.ClearCEFString(&s)
	}
	return values
}

func (l *Lib) CompleteFileDialog(ptr uintptr, paths []string) {
	cb := (*fileDialogCallback)(unsafe.Pointer(ptr))
	if len(paths) == 0 {
		Call1(cb.Cancel, ptr)
		return
	}
	list := l.stringListAlloc()
	if list == 0 {
		Call1(cb.Cancel, ptr)
		return
	}
	defer l.stringListFree(list)
	for _, path := range paths {
		s := l.ToCEFString(path)
		l.stringListAppend(list, uintptr(unsafe.Pointer(&s)))
		l.ClearCEFString(&s)
	}
	Call2(cb.Cont, ptr, list)
}
