package app

import (
	"context"
	"fmt"
	"strings"

	"kephal/internal/browser"
	bAgent "kephal/internal/browser/agent"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

type BrowserTabsParams struct {
	ThreadID string `json:"thread_id,omitempty"`
}

type BrowserOpenParams struct {
	ThreadID  string  `json:"thread_id,omitempty"`
	URL       string  `json:"url"`
	WidthPt   float32 `json:"width_pt,omitempty"`
	HeightPt  float32 `json:"height_pt,omitempty"`
	Scale     float32 `json:"scale,omitempty"`
	Focused   bool    `json:"focused,omitempty"`
	Private   bool    `json:"private,omitempty"`
	Transient bool    `json:"transient,omitempty"`
}

type BrowserTabIDParams struct {
	TabID uint64 `json:"tab_id"`
}

type BrowserNavigateParams struct {
	TabID uint64 `json:"tab_id"`
	URL   string `json:"url"`
}

type BrowserActionParams struct {
	TabID       uint64 `json:"tab_id"`
	Action      string `json:"action"` // "back" | "forward" | "reload" | "stop" | "focus"
	IgnoreCache bool   `json:"ignore_cache,omitempty"`
}

type BrowserNativeParams struct {
	TabID  uint64 `json:"tab_id"`
	Action string `json:"action"`
	Active bool   `json:"active,omitempty"`
}

type BrowserContextMenuParams struct {
	TabID  uint64 `json:"tab_id"`
	ID     uint64 `json:"id"`
	Action string `json:"action"`
}

type BrowserSaveParams struct {
	TabID  uint64 `json:"tab_id"`
	ID     string `json:"id,omitempty"`
	Action string `json:"action,omitempty"`
	Path   string `json:"path,omitempty"`
}

type BrowserFilePickerParams struct {
	TabID uint64   `json:"tab_id"`
	ID    uint64   `json:"id"`
	Paths []string `json:"paths,omitempty"`
}

type BrowserVisibleParams struct {
	TabIDs []uint64 `json:"tab_ids"`
}

type BrowserZoomParams struct {
	TabID uint64 `json:"tab_id"`
	Dir   int    `json:"dir"` // +1, -1, 0
}

type BrowserFindParams struct {
	TabID     uint64 `json:"tab_id"`
	Query     string `json:"query"`
	Forward   bool   `json:"forward"`
	MatchCase bool   `json:"match_case,omitempty"`
	FindNext  bool   `json:"find_next,omitempty"`
}

type BrowserDialogParams struct {
	TabID  uint64 `json:"tab_id"`
	ID     uint64 `json:"id"`
	Accept bool   `json:"accept"`
	Text   string `json:"text,omitempty"`
}

type BrowserPermissionParams struct {
	TabID   uint64 `json:"tab_id"`
	ID      uint64 `json:"id"`
	Allow   bool   `json:"allow"`
	Dismiss bool   `json:"dismiss,omitempty"`
	Persist bool   `json:"persist,omitempty"`
}

type BrowserSiteParams struct {
	TabID  uint64               `json:"tab_id"`
	Origin string               `json:"origin"`
	Kind   browser.SiteDataKind `json:"kind,omitempty"`
}

type BrowserInstallParams struct {
	SourceURL string `json:"source_url,omitempty"`
}

type BrowserHistoryParams struct {
	Query string `json:"query,omitempty"`
	Limit int    `json:"limit,omitempty"`
}

type BrowserBookmarkParams struct {
	browser.Bookmark
	Saved bool `json:"saved"`
}

type BrowserPinParams struct {
	TabID  uint64 `json:"tab_id"`
	Pinned bool   `json:"pinned"`
}

type BrowserListToolsParams struct {
	Token    string   `json:"token"`
	ThreadID string   `json:"thread_id,omitempty"`
	Names    []string `json:"names,omitempty"`
}

type BrowserCallToolParams struct {
	Token    string         `json:"token"`
	ThreadID string         `json:"thread_id,omitempty"`
	Name     string         `json:"name"`
	Args     map[string]any `json:"args,omitempty"`
}

type BrowserStateResponse struct {
	Engine browser.ConnectInfo `json:"engine"`
	Tabs   []browser.TabRecord `json:"tabs"`
}

func (a *App) browserRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.browserMgr == nil {
		return nil, fmt.Errorf("%w: browser manager unavailable", domain.ErrInvalid)
	}
	switch req.Method {
	case "browser.status", "browser.connect_info":
		p, err := params[BrowserTabsParams](req)
		if err != nil {
			return nil, err
		}
		return BrowserStateResponse{
			Engine: a.browserMgr.ConnectInfo(),
			Tabs:   a.browserMgr.ListTabs(p.ThreadID),
		}, nil

	case "browser.install":
		p, err := params[BrowserInstallParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.StartInstall(context.Background(), p.SourceURL), nil

	case "browser.ensure":
		if err := a.browserMgr.EnsureEngine(ctx); err != nil {
			return nil, err
		}
		return a.browserMgr.ConnectInfo(), nil

	case "browser.sync_language":
		return true, a.browserMgr.SyncLanguage()

	case "browser.open":
		p, err := params[BrowserOpenParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.OpenTab(ctx, browser.OpenTabOptions{
			ThreadID:  p.ThreadID,
			URL:       p.URL,
			WidthPt:   p.WidthPt,
			HeightPt:  p.HeightPt,
			Scale:     p.Scale,
			Focused:   p.Focused,
			Private:   p.Private,
			Transient: p.Transient,
		})

	case "browser.reopen_tab":
		p, err := params[BrowserTabsParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.ReopenClosedTab(ctx, p.ThreadID)

	case "browser.pin_tab":
		p, err := params[BrowserPinParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.SetPinned(p.TabID, p.Pinned)

	case "browser.close":
		p, err := params[BrowserTabIDParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.CloseTab(p.TabID)

	case "browser.navigate":
		p, err := params[BrowserNavigateParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.Navigate(ctx, p.TabID, p.URL, false)

	case "browser.action":
		p, err := params[BrowserActionParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.Action(ctx, p.TabID, p.Action, p.IgnoreCache)

	case "browser.native_action":
		p, err := params[BrowserNativeParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.NativeAction(ctx, p.TabID, p.Action, p.Active)

	case "browser.context_menu":
		p, err := params[BrowserContextMenuParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.ContextMenuAction(ctx, p.TabID, p.ID, p.Action)

	case "browser.download_action", "browser.save_pdf":
		p, err := params[BrowserSaveParams](req)
		if err != nil {
			return nil, err
		}
		if req.Method == "browser.save_pdf" {
			return true, a.browserMgr.SavePDF(ctx, p.TabID, p.Path)
		}
		return true, a.browserMgr.DownloadAction(p.TabID, p.ID, p.Action, p.Path)

	case "browser.file_picker":
		p, err := params[BrowserFilePickerParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.AnswerFilePicker(p.TabID, p.ID, p.Paths)

	case "browser.visible":
		p, err := params[BrowserVisibleParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.SetVisibleTabs(p.TabIDs)

	case "browser.zoom":
		p, err := params[BrowserZoomParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.SetZoom(p.TabID, p.Dir)

	case "browser.find":
		p, err := params[BrowserFindParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.Find(p.TabID, p.Query, p.Forward, p.MatchCase, p.FindNext)

	case "browser.dialog":
		p, err := params[BrowserDialogParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.AnswerDialog(p.TabID, p.ID, p.Accept, p.Text)

	case "browser.permission":
		p, err := params[BrowserPermissionParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.AnswerPermission(p.TabID, p.ID, p.Allow, p.Dismiss, p.Persist)

	case "browser.site_data", "browser.clear_site_data", "browser.reset_site_permissions":
		p, err := params[BrowserSiteParams](req)
		if err != nil {
			return nil, err
		}
		if req.Method == "browser.clear_site_data" {
			return true, a.browserMgr.ClearSiteData(ctx, p.TabID, p.Origin, p.Kind)
		}
		if req.Method == "browser.reset_site_permissions" {
			return true, a.browserMgr.ResetSitePermissions(ctx, p.TabID, p.Origin)
		}
		return a.browserMgr.ReadSiteData(ctx, p.TabID, p.Origin)

	case "browser.history":
		p, err := params[BrowserHistoryParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.History(p.Query, p.Limit), nil

	case "browser.remove_history":
		p, err := params[browser.Bookmark](req)
		if err != nil {
			return nil, err
		}
		a.browserMgr.RemoveHistory(p.URL)
		return true, nil

	case "browser.bookmarks":
		return a.browserMgr.Bookmarks(), nil

	case "browser.set_bookmark":
		p, err := params[BrowserBookmarkParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.browserMgr.SetBookmark(p.URL, p.Title, p.Saved)

	case "browser.downloads":
		p, err := params[BrowserTabsParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.Downloads(p.ThreadID), nil

	case "browser.list_tools":
		p, err := params[BrowserListToolsParams](req)
		if err != nil {
			return nil, err
		}
		if _, err := a.validateToolGrant(p.Token); err != nil && !a.hasKnownThreadToken(p.Token) {
			return nil, err
		}
		return a.browserAgent.ListTools(p.Names), nil

	case "browser.call_tool":
		p, err := params[BrowserCallToolParams](req)
		if err != nil {
			return nil, err
		}
		run, err := a.validateToolGrant(p.Token)
		if err != nil {
			return nil, err
		}
		tid := run.ThreadID
		if tid == "" {
			tid = strings.TrimSpace(p.ThreadID)
		}
		var worktree string
		if tid != "" && a.db != nil {
			if t, terr := a.db.Thread(tid); terr == nil {
				worktree = t.Worktree
			}
		}
		return a.browserAgent.CallTool(ctx, bAgent.CallContext{
			ThreadID: tid,
			Worktree: worktree,
		}, p.Name, p.Args), nil

	default:
		return nil, fmt.Errorf("%w: unknown browser RPC method %s", domain.ErrInvalid, req.Method)
	}
}
