package cef

import (
	"unsafe"

	"github.com/ebitengine/purego"
)

type contextMenuWrap struct {
	Base                                                                BaseRefCounted
	Before, Run, Command, Dismiss, RunQuick, QuickCommand, QuickDismiss uintptr
	tabID                                                               uint64
}

type contextMenuParams struct {
	Base                                                                                  BaseRefCounted
	GetX, GetY, GetType, GetLink, GetUnfilteredLink, GetSource                            uintptr
	HasImage, GetTitle, GetPage, GetFrame, GetFrameCharset                                uintptr
	GetMediaType, GetMediaState, GetSelection, GetMisspelling, GetSuggestions, IsEditable uintptr
	IsSpellCheckEnabled, GetEditStateFlags                                                uintptr
}

type menuModelPrefix struct {
	Base             BaseRefCounted
	IsSubMenu, Clear uintptr
}

type ContextMenu struct {
	X, Y              int32
	Link, Image, Text string
	Editable          bool
	EditFlags         *uint32
}

var cbContextMenu, cbBeforeContextMenu uintptr

func initContextMenuCallbacks() {
	cbContextMenu = purego.NewCallback(func(self uintptr) uintptr {
		if e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID); e != nil {
			return uintptr(unsafe.Pointer(&e.handlers.Menu))
		}
		return 0
	})
	cbBeforeContextMenu = purego.NewCallback(func(self, _, _, params, model uintptr) uintptr {
		e := lookupTab((*contextMenuWrap)(unsafe.Pointer(self)).tabID)
		if e == nil || params == 0 || model == 0 {
			return 0
		}
		p := (*contextMenuParams)(unsafe.Pointer(params))
		read := func(method uintptr) string {
			str := Call1(method, params)
			defer global.FreeUserfreeString(str)
			return FromCEFString(str)
		}
		menu := ContextMenu{
			X: int32(Call1(p.GetX, params)), Y: int32(Call1(p.GetY, params)),
			Link: read(p.GetLink), Text: read(p.GetSelection), Editable: Call1(p.IsEditable, params) != 0,
		}
		if menu.Editable && p.Base.Size >= unsafe.Sizeof(*p) && p.GetEditStateFlags != 0 {
			flags := uint32(Call1(p.GetEditStateFlags, params))
			menu.EditFlags = &flags
		}
		const mediaTypeImage = 1 // CM_MEDIATYPE_IMAGE
		if Call1(p.GetMediaType, params) == mediaTypeImage {
			menu.Image = read(p.GetSource)
		}
		Call1((*menuModelPrefix)(unsafe.Pointer(model)).Clear, model)
		e.cb.OnContextMenu(menu)
		return 0
	})
}
