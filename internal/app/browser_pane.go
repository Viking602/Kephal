package app

import (
	"context"
	"fmt"
	"strings"

	"vortex/internal/browser"
	bAgent "vortex/internal/browser/agent"
	"vortex/internal/domain"
	"vortex/internal/ipc"
)

type BrowserTabsParams struct {
	ThreadID string `json:"thread_id,omitempty"`
}

type BrowserOpenParams struct {
	ThreadID string  `json:"thread_id,omitempty"`
	URL      string  `json:"url"`
	WidthPt  float32 `json:"width_pt,omitempty"`
	HeightPt float32 `json:"height_pt,omitempty"`
	Scale    float32 `json:"scale,omitempty"`
	Focused  bool    `json:"focused,omitempty"`
	Private  bool    `json:"private,omitempty"`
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

	case "browser.open":
		p, err := params[BrowserOpenParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.OpenTab(ctx, browser.OpenTabOptions{
			ThreadID: p.ThreadID,
			URL:      p.URL,
			WidthPt:  p.WidthPt,
			HeightPt: p.HeightPt,
			Scale:    p.Scale,
			Focused:  p.Focused,
			Private:  p.Private,
		})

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

	case "browser.site_data", "browser.clear_site_data":
		p, err := params[BrowserSiteParams](req)
		if err != nil {
			return nil, err
		}
		if req.Method == "browser.clear_site_data" {
			return true, a.browserMgr.ClearSiteData(ctx, p.TabID, p.Origin, p.Kind)
		}
		return a.browserMgr.ReadSiteData(ctx, p.TabID, p.Origin)

	case "browser.history":
		p, err := params[BrowserHistoryParams](req)
		if err != nil {
			return nil, err
		}
		return a.browserMgr.History(p.Query, p.Limit), nil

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
