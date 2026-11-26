package app

import (
	"context"
	"strings"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	"vortex/internal/tern"
)

type TernStatus = tern.Status
type TernTab = tern.AgentTab
type TernSendParams = tern.SendParams

type TernSpawnParams struct {
	ProjectID     string `json:"project_id,omitempty"`
	Name          string `json:"name,omitempty"`
	AgentKind     string `json:"agent_kind"`
	Cwd           string `json:"cwd,omitempty"`
	InitialPrompt string `json:"initial_prompt,omitempty"`
}

type TernBlockParams struct {
	BlockID    string `json:"block_id"`
	Scrollback bool   `json:"scrollback,omitempty"`
}

type TernCaptureResult struct {
	BlockID string `json:"block_id"`
	Text    string `json:"text"`
	HTML    string `json:"html"`
}

func (a *App) ternRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.tern == nil {
		return TernStatus{Diagnostic: "tern manager unavailable"}, nil
	}
	switch req.Method {
	case "tern.status":
		return a.tern.Status(ctx)
	case "tern.spawn":
		p, err := params[TernSpawnParams](req)
		if err != nil {
			return nil, err
		}
		cwd := strings.TrimSpace(p.Cwd)
		if cwd == "" && strings.TrimSpace(p.ProjectID) != "" {
			if proj, perr := a.projectByID(ctx, p.ProjectID); perr == nil && proj.Path != "" {
				cwd = proj.Path
			}
		}
		return a.tern.SpawnAgentTab(ctx, tern.SpawnParams{
			Name:          p.Name,
			AgentKind:     p.AgentKind,
			Cwd:           cwd,
			InitialPrompt: p.InitialPrompt,
		})
	case "tern.focus":
		p, err := params[TernBlockParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.tern.FocusTab(ctx, p.BlockID)
	case "tern.send":
		p, err := params[TernSendParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.tern.SendInput(ctx, p)
	case "tern.close":
		p, err := params[TernBlockParams](req)
		if err != nil {
			return nil, err
		}
		return true, a.tern.CloseTab(ctx, p.BlockID)
	case "tern.capture":
		p, err := params[TernBlockParams](req)
		if err != nil {
			return nil, err
		}
		txt, _ := a.tern.CaptureText(ctx, p.BlockID)
		html, err := a.tern.CaptureHTML(ctx, p.BlockID, p.Scrollback)
		if err != nil {
			return nil, err
		}
		return TernCaptureResult{BlockID: p.BlockID, Text: txt, HTML: html}, nil
	default:
		return nil, domain.ErrInvalid
	}
}

func (a *App) projectByID(ctx context.Context, projectID string) (domain.Project, error) {
	snap, err := a.db.Snapshot(ctx, "")
	if err != nil {
		return domain.Project{}, err
	}
	for _, p := range snap.Projects {
		if p.ID == projectID {
			return p, nil
		}
	}
	return domain.Project{}, domain.ErrNotFound
}
