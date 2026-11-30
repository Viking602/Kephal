package browser

import (
	"context"
	"encoding/json"
	"errors"
	"strings"

	"vortex/internal/browser/policy"
)

type SiteData struct {
	CookieCount int                     `json:"cookie_count"`
	Permissions map[PermissionKind]bool `json:"permissions,omitempty"`
}

type SiteDataKind string

const (
	SiteStorage     SiteDataKind = "site_storage"
	SiteCache       SiteDataKind = "site_cache"
	SitePermissions SiteDataKind = "site_permissions"
)

func (m *Manager) siteDataURL(tabID uint64, origin string) (string, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if tab := m.tabs[tabID]; tab != nil {
		if actual, ok := policy.DestinationOrigin(tab.Snapshot.URL); ok && actual == origin {
			return tab.Snapshot.URL, nil
		}
	}
	return "", errors.New("the tab has left this site")
}

// ReadSiteData returns counts and saved permission choices only. The browser
// process keeps cookie names and values out of the GUI and agent tool payloads.
func (m *Manager) ReadSiteData(ctx context.Context, tabID uint64, origin string) (SiteData, error) {
	pageURL, err := m.siteDataURL(tabID, origin)
	if err != nil {
		return SiteData{}, err
	}
	raw, err := m.callCDP(ctx, tabID, "Network.getCookies", map[string]any{"urls": []string{pageURL, origin + "/"}})
	if err != nil {
		return SiteData{}, err
	}
	var reply struct {
		Cookies []struct{} `json:"cookies"`
	}
	if err := json.Unmarshal(raw, &reply); err != nil {
		return SiteData{}, err
	}
	data := SiteData{CookieCount: len(reply.Cookies)}
	m.mu.RLock()
	cef := m.cef
	m.mu.RUnlock()
	if cef {
		if settings, err := m.callCDP(ctx, tabID, "Kephal.sitePermissions", map[string]any{"origin": origin}); err == nil {
			_ = json.Unmarshal(settings, &data.Permissions)
		}
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	if tab := m.tabs[tabID]; tab == nil || tab.Snapshot.Context.Kind == "private" {
		return data, nil
	}
	for key, allow := range m.persisted.Permissions {
		if kind, ok := strings.CutPrefix(key, "media|"+origin+"|"); ok {
			if data.Permissions == nil {
				data.Permissions = make(map[PermissionKind]bool)
			}
			data.Permissions[PermissionKind(kind)] = allow
		}
	}
	return data, nil
}

func (m *Manager) ResetSitePermissions(ctx context.Context, tabID uint64, origin string) error {
	if _, err := m.siteDataURL(tabID, origin); err != nil {
		return err
	}
	m.mu.RLock()
	cef := m.cef
	m.mu.RUnlock()
	if !cef {
		return errors.New("site permission settings require the embedded CEF engine")
	}
	if _, err := m.callCDP(ctx, tabID, "Kephal.sitePermissions", map[string]any{"origin": origin, "reset": true}); err != nil {
		return err
	}
	m.mu.Lock()
	if tab := m.tabs[tabID]; tab != nil && tab.Snapshot.Context.Kind != "private" {
		for key := range m.persisted.Permissions {
			if strings.HasPrefix(key, "media|"+origin+"|") || strings.HasPrefix(key, origin+"|") {
				delete(m.persisted.Permissions, key)
			}
		}
		m.savePersistedLocked()
	}
	m.mu.Unlock()
	m.notify()
	return nil
}

// ClearSiteData clears storage for the site shown when the user confirmed.
// Keep the CDP methods and allowed storage types fixed at this local UI entry point.
func (m *Manager) ClearSiteData(ctx context.Context, tabID uint64, origin string, kind SiteDataKind) error {
	if _, err := m.siteDataURL(tabID, origin); err != nil {
		return err
	}
	var types string
	switch kind {
	case SiteStorage:
		types = "cookies,local_storage,indexeddb,file_systems,websql"
	case SiteCache:
		types = "cache_storage"
	default:
		return errors.New("unknown site data category")
	}
	_, err := m.callCDP(ctx, tabID, "Storage.clearDataForOrigin", map[string]any{"origin": origin, "storageTypes": types})
	return err
}
