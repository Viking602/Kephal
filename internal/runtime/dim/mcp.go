package dim

import (
	"context"
	"maps"
	"os"
	"strings"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

const tempMCPRenewInterval = 10 * time.Second

func buildTempMCPServers(configs []domain.MCPServerConfig, access *agent.ToolAccess) map[string]tempMcpServerWire {
	if len(configs) == 0 {
		return nil
	}
	out := make(map[string]tempMcpServerWire, len(configs))
	for _, cfg := range configs {
		name := strings.TrimSpace(cfg.ID)
		if name == "" {
			name = strings.TrimSpace(cfg.Name)
		}
		if name == "" {
			continue
		}
		transport := domain.NormalizeMCPTransport(cfg.Transport)
		if transport == domain.MCPTransportHTTP || (cfg.Command == "" && strings.TrimSpace(cfg.URL) != "") {
			u := strings.TrimSpace(cfg.URL)
			if u == "" {
				continue
			}
			kind := "http"
			if strings.EqualFold(strings.TrimSpace(string(cfg.Transport)), "sse") {
				kind = "sse"
			}
			headers := maps.Clone(cfg.Headers)
			if cfg.BearerTokenEnv != "" {
				if tok := strings.TrimSpace(os.Getenv(cfg.BearerTokenEnv)); tok != "" {
					if headers == nil {
						headers = make(map[string]string, 1)
					}
					if headers["Authorization"] == "" {
						headers["Authorization"] = "Bearer " + tok
					}
				}
			}
			srv := tempMcpServerWire{
				Type:    kind,
				URL:     u,
				Headers: headers,
			}
			out[name] = srv
			continue
		}
		if cmd := strings.TrimSpace(cfg.Command); cmd != "" {
			builtin := domain.CanonicalBuiltinMCPID(cfg.ID) != ""
			if builtin && (access == nil || access.Token == "") {
				continue
			}
			srv := tempMcpServerWire{
				Command: cmd,
				Args:    append([]string(nil), cfg.Args...),
			}
			if len(cfg.Env) > 0 {
				env := make(map[string]string, len(cfg.Env))
				for k, v := range cfg.Env {
					if k != "" {
						env[k] = v
					}
				}
				srv.Env = env
			}
			if builtin {
				if srv.Env == nil {
					srv.Env = make(map[string]string, 2)
				}
				srv.Env[agent.ToolTokenEnv] = access.Token
				srv.Env[agent.ThreadIDEnv] = access.ThreadID
			}
			out[name] = srv
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// attachTemporaryMCP attaches turn-scoped MCP servers via Dim's TemporaryMcp
// protocol (`session.mcp_temporary.{attach,renew,detach}`), returning a
// cleanup function that cancels the 10s lease renewal and detaches cleanly.
func attachTemporaryMCP(
	ctx context.Context,
	rpc *rpcClient,
	sessionID string,
	configs []domain.MCPServerConfig,
	access *agent.ToolAccess,
) (func(), error) {
	servers := buildTempMCPServers(configs, access)
	if len(servers) == 0 {
		return func() {}, nil
	}
	bindingID, err := newUUIDv4()
	if err != nil {
		return func() {}, err
	}
	attachParams := tempMcpAttachParamsWire{
		SessionID: sessionID,
		BindingID: bindingID,
		Servers:   servers,
	}
	attachCtx, cancelAttach := context.WithTimeout(ctx, 15*time.Second)
	err = rpc.Call(attachCtx, "session.mcp_temporary.attach", attachParams, nil)
	cancelAttach()
	if err != nil {
		return func() {}, err
	}

	renewCtx, cancelRenew := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		ticker := time.NewTicker(tempMCPRenewInterval)
		defer ticker.Stop()
		for {
			select {
			case <-renewCtx.Done():
				return
			case <-rpc.Closed():
				return
			case <-ticker.C:
				callCtx, cancelCall := context.WithTimeout(renewCtx, 5*time.Second)
				_ = rpc.Call(callCtx, "session.mcp_temporary.renew", tempMcpAddressParamsWire{
					SessionID: sessionID,
					BindingID: bindingID,
				}, nil)
				cancelCall()
			}
		}
	}()

	detach := func() {
		cancelRenew()
		<-done
		detachCtx, cancelDetach := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancelDetach()
		_ = rpc.Call(detachCtx, "session.mcp_temporary.detach", tempMcpAddressParamsWire{
			SessionID: sessionID,
			BindingID: bindingID,
		}, nil)
	}
	return detach, nil
}
