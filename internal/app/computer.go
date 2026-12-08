package app

import (
	"context"
	"fmt"
	"strings"

	"kephal/internal/cua"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

// ComputerStatusParams parameterizes computer.status RPC calls.
type ComputerStatusParams struct {
	FreshPermissionProbe bool `json:"fresh_permission_probe,omitempty"`
}

// ComputerCheckUpdateParams parameterizes computer.check_update RPC calls.
type ComputerCheckUpdateParams struct {
	Force bool `json:"force,omitempty"`
}

// ComputerUpdateParams parameterizes computer.update RPC calls.
type ComputerUpdateParams struct {
	TargetVersion string `json:"target_version,omitempty"`
}

// ComputerGrantPermissionsParams parameterizes computer.grant_permissions RPC calls.
type ComputerGrantPermissionsParams struct {
	Pane string `json:"pane,omitempty"` // "" | "accessibility" | "screen_recording"
}

// ComputerSetEnabledParams updates ComputerUse config via computer.set_enabled.
type ComputerSetEnabledParams struct {
	Enabled          bool    `json:"enabled"`
	DriverPath       *string `json:"driver_path,omitempty"`
	DisableAutoCheck *bool   `json:"disable_auto_check,omitempty"`
}

// ComputerSetConfigParams partially updates ComputerUse config via computer.set_config.
type ComputerSetConfigParams struct {
	Enabled          *bool   `json:"enabled,omitempty"`
	DriverPath       *string `json:"driver_path,omitempty"`
	DisableAutoCheck *bool   `json:"disable_auto_check,omitempty"`
}

// ComputerListToolsParams is sent by `kephal computer-mcp` for list_tools.
type ComputerListToolsParams struct {
	Token    string   `json:"token"`
	ThreadID string   `json:"thread_id,omitempty"`
	Names    []string `json:"names,omitempty"`
}

// ComputerCallToolParams is sent by `kephal computer-mcp` for call_tool.
type ComputerCallToolParams struct {
	Token    string         `json:"token"`
	ThreadID string         `json:"thread_id,omitempty"`
	Name     string         `json:"name"`
	Args     map[string]any `json:"args,omitempty"`
}

func (a *App) computer(ctx context.Context, req ipc.Request) (any, error) {
	if a.cua == nil {
		return nil, fmt.Errorf("%w: computer automation manager unavailable", domain.ErrInvalid)
	}
	switch req.Method {
	case "computer.status":
		p, err := params[ComputerStatusParams](req)
		if err != nil {
			return nil, err
		}
		return a.cua.State(ctx, p.FreshPermissionProbe), nil

	case "computer.check_update":
		p, err := params[ComputerCheckUpdateParams](req)
		if err != nil {
			return nil, err
		}
		return a.cua.CheckUpdate(ctx, p.Force), nil

	case "computer.install.status":
		return a.cua.InstallStatus(), nil

	case "computer.install":
		return a.cua.StartInstall(a.lifecycleCtx()), nil

	case "computer.update":
		p, err := params[ComputerUpdateParams](req)
		if err != nil {
			return nil, err
		}
		return a.cua.StartUpdate(a.lifecycleCtx(), p.TargetVersion), nil

	case "computer.install.cancel":
		return a.cua.CancelInstall(), nil

	case "computer.grant_permissions":
		p, err := params[ComputerGrantPermissionsParams](req)
		if err != nil {
			return nil, err
		}
		if err := a.cua.GrantPermissions(ctx, strings.TrimSpace(p.Pane)); err != nil {
			return nil, err
		}
		return a.cua.State(ctx, false), nil

	case "computer.cancel_permission_grant":
		a.cua.CancelPermissionGrant()
		return true, nil

	case "computer.set_enabled":
		p, err := params[ComputerSetEnabledParams](req)
		if err != nil {
			return nil, err
		}
		en := p.Enabled
		return a.updateComputerConfig(ctx, ComputerSetConfigParams{
			Enabled:          &en,
			DriverPath:       p.DriverPath,
			DisableAutoCheck: p.DisableAutoCheck,
		})

	case "computer.set_config":
		p, err := params[ComputerSetConfigParams](req)
		if err != nil {
			return nil, err
		}
		return a.updateComputerConfig(ctx, p)

	case "computer.list_tools":
		p, err := params[ComputerListToolsParams](req)
		if err != nil {
			return nil, err
		}
		if _, err := a.validateToolGrant(p.Token); err != nil && !a.hasKnownThreadToken(p.Token) {
			return nil, err
		}
		return a.cua.ListTools(p.Names), nil

	case "computer.call_tool":
		p, err := params[ComputerCallToolParams](req)
		if err != nil {
			return nil, err
		}
		run, err := a.validateToolGrant(p.Token)
		if err != nil {
			return nil, err
		}
		sessionID := run.ThreadID
		if sessionID == "" {
			sessionID = strings.TrimSpace(p.ThreadID)
		}
		var worktree, rtName string
		if sessionID != "" && a.db != nil {
			if t, terr := a.db.Thread(sessionID); terr == nil {
				worktree = t.Worktree
				rtName = t.Runtime
			}
		}
		return a.cua.CallTool(ctx, cua.CallContext{
			SessionID: sessionID,
			Worktree:  worktree,
			Runtime:   rtName,
		}, p.Name, p.Args), nil

	default:
		return nil, fmt.Errorf("%w: unknown computer method %q", domain.ErrInvalid, req.Method)
	}
}

func (a *App) updateComputerConfig(ctx context.Context, p ComputerSetConfigParams) (domain.ComputerState, error) {
	unlock, err := a.lockEntity(ctx, "settings")
	if err != nil {
		return domain.ComputerState{}, err
	}
	defer unlock()
	next := a.runtimeSettings()
	if p.Enabled != nil {
		next.ComputerUse.Enabled = *p.Enabled
	}
	if p.DriverPath != nil {
		next.ComputerUse.DriverPath = strings.TrimSpace(*p.DriverPath)
	}
	if p.DisableAutoCheck != nil {
		next.ComputerUse.DisableAutoCheck = *p.DisableAutoCheck
	}
	next.ComputerUse = domain.NormalizeComputerUseConfig(next.ComputerUse)
	if err := SaveRuntimeSettings(a.dataDir, next); err != nil {
		return domain.ComputerState{}, err
	}
	a.mu.Lock()
	a.settings = next
	a.mu.Unlock()
	a.cua.SetConfig(next.ComputerUse)
	unlock()
	return a.cua.State(ctx, false), nil
}
