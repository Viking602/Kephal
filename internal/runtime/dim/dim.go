package dim

import (
	"context"

	agent "kephal/internal/runtime"
)

// Compile-time assertions confirming full Vortex adapter interface compliance.
var (
	_ agent.Adapter        = (*Adapter)(nil)
	_ agent.Configurable   = (*Adapter)(nil)
	_ agent.QuotaProber    = (*Adapter)(nil)
	_ agent.SessionManager = (*Adapter)(nil)
)

// Adapter integrates DimAgent (arcships/dim) by connecting directly over JSON-RPC 2.0
// NDJSON to a shared multiplexed dim-app-server daemon per isolated product home.
type Adapter struct {
	Executable       string
	EndpointOverride string
	manager          *daemonManager
}

// NewAdapter constructs a DimAgent runtime adapter backed by a persistent daemon pool.
func NewAdapter(executable string) *Adapter {
	return &Adapter{
		Executable: executable,
		manager:    newDaemonManager(),
	}
}

func (a *Adapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	out, retryable := executeTurn(ctx, spec, sink, controls, a.Executable, a.EndpointOverride, a.manager)
	out.Retryable = retryable
	return out
}

func (a *Adapter) EvictThread(_ string) {
	// Sessions live inside dim-app-server across multiplexed turns; closing turns doesn't require killing the daemon.
}

func (a *Adapter) Close() error {
	if a.manager != nil {
		return a.manager.Close()
	}
	return nil
}
