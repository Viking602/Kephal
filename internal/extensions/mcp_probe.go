package extensions

import (
	"context"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"sort"
	"strings"
	"time"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type headerRoundTripper struct {
	base    http.RoundTripper
	headers map[string]string
	bearer  string
}

func (h headerRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	clone := req.Clone(req.Context())
	for k, v := range h.headers {
		if strings.TrimSpace(k) != "" {
			clone.Header.Set(k, v)
		}
	}
	if h.bearer != "" && clone.Header.Get("Authorization") == "" {
		clone.Header.Set("Authorization", "Bearer "+h.bearer)
	}
	base := h.base
	if base == nil {
		base = http.DefaultTransport
	}
	return base.RoundTrip(clone)
}

// ProbeMCP performs a lightweight live MCP handshake (initialize + tools/list)
// using Kephal's built-in Go MCP SDK client without launching any Agent CLI.
func ProbeMCP(parent context.Context, raw domain.MCPServerConfig) domain.MCPProbeResult {
	cfg := raw.Clone()
	timeout := 12 * time.Second
	if cfg.StartupTimeoutSec > 0 && cfg.StartupTimeoutSec <= 30 {
		timeout = time.Duration(cfg.StartupTimeoutSec) * time.Second
	}
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()

	start := time.Now()
	client := mcp.NewClient(&mcp.Implementation{Name: "kephal-probe", Version: "0.1.0"}, nil)

	var transport mcp.Transport
	switch cfg.Transport {
	case domain.MCPTransportHTTP:
		url := strings.TrimSpace(cfg.URL)
		if url == "" {
			return domain.MCPProbeResult{Error: "HTTP MCP URL is required"}
		}
		bearer := ""
		if envKey := strings.TrimSpace(cfg.BearerTokenEnv); envKey != "" {
			bearer = strings.TrimSpace(os.Getenv(envKey))
		}
		httpClient := &http.Client{
			Timeout: timeout,
			Transport: headerRoundTripper{
				base:    http.DefaultTransport,
				headers: cfg.Headers,
				bearer:  bearer,
			},
		}
		transport = &mcp.StreamableClientTransport{
			Endpoint:             url,
			HTTPClient:           httpClient,
			MaxRetries:           1,
			DisableStandaloneSSE: true,
		}
	default:
		cmdName := strings.TrimSpace(cfg.Command)
		if cmdName == "" {
			return domain.MCPProbeResult{Error: "Stdio MCP command is required"}
		}
		cmd := exec.CommandContext(ctx, cmdName, cfg.Args...)
		if cwd := strings.TrimSpace(cfg.Cwd); cwd != "" {
			cmd.Dir = cwd
		}
		if len(cfg.Env) > 0 {
			extra := make([]domain.EnvVar, 0, len(cfg.Env))
			for k, v := range cfg.Env {
				extra = append(extra, domain.EnvVar{Key: k, Value: v})
			}
			cmd.Env = agent.BuildEnv(os.Environ(), nil, extra)
		}
		platform.Hide(cmd)
		transport = &mcp.CommandTransport{
			Command:           cmd,
			TerminateDuration: 2 * time.Second,
		}
	}

	session, err := client.Connect(ctx, transport, nil)
	if err != nil {
		return domain.MCPProbeResult{
			LatencyMs: time.Since(start).Milliseconds(),
			Error:     agent.SafeText(err.Error(), 320),
		}
	}
	defer func() { _ = session.Close() }()

	res := domain.MCPProbeResult{
		OK:        true,
		LatencyMs: time.Since(start).Milliseconds(),
	}
	if initRes := session.InitializeResult(); initRes != nil && initRes.ServerInfo != nil {
		res.ServerName = strings.TrimSpace(initRes.ServerInfo.Name)
		res.ServerVersion = strings.TrimSpace(initRes.ServerInfo.Version)
	}

	toolsRes, terr := session.ListTools(ctx, &mcp.ListToolsParams{})
	if terr != nil {
		res.Error = fmt.Sprintf("Connected, but tools/list failed: %s", agent.SafeText(terr.Error(), 240))
		return res
	}
	names := make([]string, 0, len(toolsRes.Tools))
	for _, t := range toolsRes.Tools {
		if t != nil && strings.TrimSpace(t.Name) != "" {
			names = append(names, strings.TrimSpace(t.Name))
		}
	}
	sort.Strings(names)
	res.ToolCount = len(names)
	if len(names) > 40 {
		res.Tools = names[:40]
	} else {
		res.Tools = names
	}
	res.LatencyMs = time.Since(start).Milliseconds()
	return res
}
