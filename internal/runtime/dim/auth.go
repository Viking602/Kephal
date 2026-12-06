package dim

import (
	"context"
	"fmt"
	"os/exec"
	"strings"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

const defaultDimOAuthProviderID = "dimcode-api-oauth"

// ResolveProductHome returns the product home directory used by DimAgent daemon
// and native `dimcode --home <dir> login/logout` commands so credentials stay aligned.
func ResolveProductHome(dataDir string, profileEnv []domain.EnvVar) string {
	ctx := context.Background()
	if strings.TrimSpace(dataDir) != "" {
		ctx = agent.WithDataDir(ctx, dataDir)
	}
	productHome, _ := resolveHomes(ctx, profileEnv)
	return productHome
}

// ResolveDefaultOAuthProvider queries the Dim daemon's `account.providers` RPC
// to pick the native Dim OAuth provider ID (e.g. "dimcode-api-oauth"), falling
// back to defaultDimOAuthProviderID if the daemon is unavailable.
func ResolveDefaultOAuthProvider(ctx context.Context, a *Adapter, cfg domain.RuntimeConfig) string {
	if a == nil {
		return defaultDimOAuthProviderID
	}
	probeCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()

	res, err := resolveDimExecutable(firstNonEmpty(cfg.Executable, a.Executable))
	if err != nil && a.EndpointOverride == "" {
		return defaultDimOAuthProviderID
	}
	rpc, _, err := a.manager.connect(probeCtx, res, cfg.Env, a.EndpointOverride)
	if err != nil || rpc == nil {
		return defaultDimOAuthProviderID
	}
	var providers []accountProviderDescriptorWire
	if err := rpc.Call(probeCtx, "account.providers", struct{}{}, &providers); err != nil || len(providers) == 0 {
		return defaultDimOAuthProviderID
	}
	sortDimAccountProviders(providers)
	for _, p := range providers {
		if isDimNativeAccountProvider(p.ProviderID) {
			return p.ProviderID
		}
	}
	return defaultDimOAuthProviderID
}

// BuildLoginCommand constructs DimAgent's native OAuth login command:
// `dimcode --home <productHome> login <providerID>`.
func BuildLoginCommand(ctx context.Context, cfg domain.RuntimeConfig, dataDir, providerID string) (*exec.Cmd, error) {
	res, err := resolveDimExecutable(strings.TrimSpace(cfg.Executable))
	if err != nil {
		return nil, fmt.Errorf("DimAgent CLI not found: %w", err)
	}
	if res.IsAppServerBinary {
		return nil, fmt.Errorf("configured executable %q is dim-app-server; please configure the dimcode CLI for interactive OAuth login", res.DisplayPath)
	}
	prov := strings.TrimSpace(providerID)
	if prov == "" {
		prov = defaultDimOAuthProviderID
	}
	productHome := ResolveProductHome(dataDir, cfg.Env)
	args := make([]string, 0, len(res.PrefixArgs)+4)
	args = append(args, res.PrefixArgs...)
	if productHome != "" {
		args = append(args, "--home", productHome)
	}
	args = append(args, "login", prov)

	cmd := exec.CommandContext(ctx, res.Path, args...)
	cmd.WaitDelay = 2 * time.Second
	cmd.Env = buildDaemonEnv(cfg.Env)
	return cmd, nil
}

// BuildLogoutCommand constructs DimAgent's native logout command:
// `dimcode --home <productHome> logout <providerID>`.
func BuildLogoutCommand(ctx context.Context, cfg domain.RuntimeConfig, dataDir, providerID string) (*exec.Cmd, error) {
	res, err := resolveDimExecutable(strings.TrimSpace(cfg.Executable))
	if err != nil {
		return nil, fmt.Errorf("DimAgent CLI not found: %w", err)
	}
	if res.IsAppServerBinary {
		return nil, fmt.Errorf("configured executable %q is dim-app-server; please configure the dimcode CLI for logout", res.DisplayPath)
	}
	prov := strings.TrimSpace(providerID)
	if prov == "" {
		prov = defaultDimOAuthProviderID
	}
	productHome := ResolveProductHome(dataDir, cfg.Env)
	args := make([]string, 0, len(res.PrefixArgs)+4)
	args = append(args, res.PrefixArgs...)
	if productHome != "" {
		args = append(args, "--home", productHome)
	}
	args = append(args, "logout", prov)

	cmd := exec.CommandContext(ctx, res.Path, args...)
	cmd.WaitDelay = 2 * time.Second
	cmd.Env = buildDaemonEnv(cfg.Env)
	return cmd, nil
}
