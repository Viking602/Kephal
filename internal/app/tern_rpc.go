package app

import (
	"context"
	"fmt"
	"strings"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

type TernStatus = tern.Status
type TernTab = tern.AgentTab
type TernSendParams = tern.SendParams

type TernSpawnParams struct {
	Colors        terminal.DefaultColors `json:"colors,omitzero"`
	ProjectID     string                 `json:"project_id,omitempty"`
	Name          string                 `json:"name,omitempty"`
	AgentKind     string                 `json:"agent_kind"`
	Model         string                 `json:"model,omitempty"`
	Cwd           string                 `json:"cwd,omitempty"`
	InitialPrompt string                 `json:"initial_prompt,omitempty"`
	HostOverride  string                 `json:"host_override,omitempty"`
	ShellOverride string                 `json:"shell_override,omitempty"`
}

type TernReopenParams struct {
	BlockID string                 `json:"block_id"`
	Colors  terminal.DefaultColors `json:"colors,omitzero"`
}

type TernBlockParams struct {
	BlockID      string `json:"block_id"`
	Scrollback   bool   `json:"scrollback,omitempty"`
	HostOverride string `json:"host_override,omitempty"`
}

type TernCaptureResult struct {
	BlockID string `json:"block_id"`
	Text    string `json:"text"`
	HTML    string `json:"html"`
}

type TernConfigGetParams struct {
	Force bool `json:"force,omitempty"`
}

func (a *App) ternRPC(ctx context.Context, req ipc.Request) (any, error) {
	switch req.Method {
	case "tern.config.get":
		force := false
		if len(req.Params) > 0 {
			if p, err := params[TernConfigGetParams](req); err == nil {
				force = p.Force
			}
		}
		return a.cliCapabilities(force), nil

	case "tern.config.save":
		p, err := params[domain.CLITerminalConfig](req)
		if err != nil {
			return nil, err
		}
		norm := domain.NormalizeCLITerminalConfig(p)
		if norm.Host != domain.CLITermHostBuiltin && norm.Host != domain.CLITermHostCustom {
			for _, opt := range tern.DetectTerminalHostOptions(norm) {
				if opt.ID == norm.Host && !opt.Available {
					return nil, fmt.Errorf("terminal %q is not installed", opt.Name)
				}
			}
		}
		unlock, err := a.lockEntity(ctx, "settings")
		if err != nil {
			return nil, err
		}
		defer unlock()
		next := a.runtimeSettings()
		next.CLITerminal = norm
		if err := SaveRuntimeSettings(a.dataDir, next); err != nil {
			return nil, err
		}
		a.mu.Lock()
		a.settings = next
		a.mu.Unlock()
		if a.tern != nil {
			a.tern.SetConfig(next.CLITerminal)
		}
		unlock()
		return a.cliCapabilities(false), nil

	case "tern.status":
		return a.cliStatus(ctx)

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
		return a.spawnCLITab(ctx, tern.SpawnParams{
			Colors:        p.Colors,
			Name:          p.Name,
			AgentKind:     p.AgentKind,
			Model:         p.Model,
			Cwd:           cwd,
			InitialPrompt: p.InitialPrompt,
			HostOverride:  p.HostOverride,
			ShellOverride: p.ShellOverride,
		})

	case "tern.reopen":
		p, err := params[TernReopenParams](req)
		if err != nil {
			return nil, err
		}
		return a.reopenBuiltinCLITab(ctx, p.BlockID, p.Colors)

	case "tern.relaunch":
		p, err := params[TernBlockParams](req)
		if err != nil {
			return nil, err
		}
		return a.relaunchCLITabInExternal(p.BlockID, p.HostOverride)

	case "tern.pty.attach", "tern.pty.frame", "tern.pty.stream", "tern.pty.input", "tern.pty.resize",
		"tern.pty.focus", "tern.pty.split", "tern.pty.ratio", "tern.pty.closePane", "tern.pty.colors":
		if a.cliTerms == nil {
			return nil, domain.ErrInvalid
		}
		p, err := params[CLITerminalPTYParams](req)
		if err != nil {
			return nil, err
		}
		return a.cliTerms.controlPTY(p, strings.TrimPrefix(req.Method, "tern.pty."))

	case "tern.focus":
		p, err := params[TernBlockParams](req)
		if err != nil {
			return nil, err
		}
		if a.cliTerms != nil && a.cliTerms.focus(p.BlockID) {
			return true, nil
		}
		if isBuiltinCLIBlock(p.BlockID) || isExternalCLIBlock(p.BlockID) {
			return true, nil
		}
		if a.tern == nil {
			return true, nil
		}
		return true, a.tern.FocusTab(ctx, p.BlockID)

	case "tern.send":
		p, err := params[TernSendParams](req)
		if err != nil {
			return nil, err
		}
		if a.cliTerms != nil {
			if handled, serr := a.cliTerms.sendInput(p); handled {
				return true, serr
			}
		}
		if isBuiltinCLIBlock(p.BlockID) || isExternalCLIBlock(p.BlockID) {
			return false, domain.ErrNotFound
		}
		if a.tern == nil {
			return nil, domain.ErrInvalid
		}
		return true, a.tern.SendInput(ctx, p)

	case "tern.close":
		p, err := params[TernBlockParams](req)
		if err != nil {
			return nil, err
		}
		if a.closeCLITab(p.BlockID) {
			return true, nil
		}
		if isBuiltinCLIBlock(p.BlockID) || isExternalCLIBlock(p.BlockID) {
			// Closing an already-closed built-in or external CLI tab is idempotent;
			// never fall through to the external Tern daemon with a non-Tern block ID.
			return true, nil
		}
		if a.tern == nil {
			return true, nil
		}
		return true, a.tern.CloseTab(ctx, p.BlockID)

	case "tern.capture":
		p, err := params[TernBlockParams](req)
		if err != nil {
			return nil, err
		}
		if isBuiltinCLIBlock(p.BlockID) || isExternalCLIBlock(p.BlockID) {
			return TernCaptureResult{BlockID: p.BlockID}, nil
		}
		if a.tern == nil {
			return TernCaptureResult{BlockID: p.BlockID}, nil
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

func (a *App) projectByID(_ context.Context, projectID string) (domain.Project, error) {
	return a.db.Project(projectID)
}
