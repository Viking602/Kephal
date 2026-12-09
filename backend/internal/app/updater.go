package app

import (
	"context"
	"fmt"
	"strings"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/updater"
)

// UpdaterCheckParams parameterizes updater.check RPC calls.
type UpdaterCheckParams struct {
	Force             bool  `json:"Force,omitempty"`
	IncludePrerelease *bool `json:"IncludePrerelease,omitempty"`
}

// UpdaterDownloadParams parameterizes updater.download RPC calls.
type UpdaterDownloadParams struct {
	Version string `json:"Version,omitempty"`
}

// UpdaterOpenParams parameterizes updater.open_downloaded RPC calls.
type UpdaterOpenParams struct {
	Reveal bool `json:"Reveal,omitempty"`
}

func (a *App) updaterRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.updater == nil {
		return nil, fmt.Errorf("%w: updater is unavailable", domain.ErrConflict)
	}
	switch req.Method {
	case "updater.status":
		return a.updater.Status(), nil
	case "updater.check":
		p, err := params[UpdaterCheckParams](req)
		if err != nil {
			return nil, err
		}
		return a.updater.Check(ctx, p.Force, p.IncludePrerelease), nil
	case "updater.download":
		p, err := params[UpdaterDownloadParams](req)
		if err != nil {
			return nil, err
		}
		return a.updater.StartDownload(a.lifecycleCtx(), p.Version)
	case "updater.cancel":
		return a.updater.Cancel(), nil
	case "updater.open_downloaded":
		p, err := params[UpdaterOpenParams](req)
		if err != nil {
			return nil, err
		}
		st := a.updater.Status()
		if strings.TrimSpace(st.Job.DownloadedPath) == "" {
			return false, fmt.Errorf("%w: no downloaded update package", domain.ErrNotFound)
		}
		if err := updater.OpenDownloadedPath(st.Job.DownloadedPath, p.Reveal); err != nil {
			return false, err
		}
		return true, nil
	default:
		return nil, fmt.Errorf("%w: unknown method %q", domain.ErrInvalid, req.Method)
	}
}
