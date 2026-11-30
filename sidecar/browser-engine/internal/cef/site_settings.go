package cef

import "unsafe"

// Prefix of cef_request_context_t through its content settings. The base
// includes all six cef_preference_manager_t slots in API 15800.
type requestContextSettingsAPI struct {
	Base                                                       BaseRefCounted
	HasPreference, GetPreference, GetAllPreferences            uintptr
	CanSetPreference, SetPreference, AddPreferenceObserver     uintptr
	IsSame, IsSharingWith, IsGlobal, GetHandler, GetCachePath  uintptr
	GetCookieManager, RegisterSchemeHandlerFactory             uintptr
	ClearSchemeHandlerFactories, ClearCertificateExceptions    uintptr
	ClearHTTPAuthCredentials, CloseAllConnections, ResolveHost uintptr
	GetMediaRouter, GetWebsiteSetting, SetWebsiteSetting       uintptr
	GetContentSetting, SetContentSetting                       uintptr
}

// Scalar settings registered on every platform in CEF 158.
var siteSettings = [...]struct {
	name string
	kind uintptr
}{
	{"location", 4}, {"notifications", 5},
	{"microphone", 8}, {"camera", 9}, {"clipboard-read", 51},
}

func (l *Lib) SitePermissions(hostPtr uintptr, origin string, reset bool) map[string]bool {
	host := (*BrowserHost)(unsafe.Pointer(hostPtr))
	requestCtx := Call1(host.GetRequestContext, hostPtr)
	result := make(map[string]bool)
	if requestCtx == 0 {
		return result
	}
	defer Release(requestCtx)
	api := (*requestContextSettingsAPI)(unsafe.Pointer(requestCtx))
	if api.Base.Size < unsafe.Sizeof(*api) {
		return result
	}
	url := l.ToCEFString(origin)
	defer l.ClearCEFString(&url)
	address := uintptr(unsafe.Pointer(&url))
	for _, item := range siteSettings {
		if reset {
			Call5(api.SetContentSetting, requestCtx, address, address, item.kind, 0)
			continue
		}
		switch Call4(api.GetContentSetting, requestCtx, address, address, item.kind) {
		case 1:
			result[item.name] = true
		case 2:
			result[item.name] = false
		}
	}
	return result
}
