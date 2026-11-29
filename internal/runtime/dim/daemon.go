package dim

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"vortex/internal/domain"
	"vortex/internal/platform"
	agent "vortex/internal/runtime"
)

const (
	daemonStartTimeout = 15 * time.Second
	startupPollStep    = 25 * time.Millisecond
)

// strippedDimEnvKeys mirrors crates/dim-cli/src/client.rs so inherited shell
// DIM_* model overrides never hijack structured RPC sessions or SQLite stores.
var strippedDimEnvKeys = []string{
	"DIM_MODEL",
	"DIM_EFFORT_LEVEL",
	"DIM_BASE_URL",
	"DIM_API_FORMAT",
	"DIM_API_KEY",
	"DIM_AUTH_TOKEN",
	"DIM_CUSTOM_HEADERS",
	"DIM_MAX_CONTEXT_TOKENS",
	"DIM_MAX_OUTPUT_TOKENS",
	"DIM_AUTO_COMPACT_WINDOW",
	"DIMCODE_STARTUP_RETRY",
}

var strippedDimEnvVars = map[string]bool{
	"DIM_MODEL":               true,
	"DIM_EFFORT_LEVEL":        true,
	"DIM_BASE_URL":            true,
	"DIM_API_FORMAT":          true,
	"DIM_API_KEY":             true,
	"DIM_AUTH_TOKEN":          true,
	"DIM_CUSTOM_HEADERS":      true,
	"DIM_MAX_CONTEXT_TOKENS":  true,
	"DIM_MAX_OUTPUT_TOKENS":   true,
	"DIM_AUTO_COMPACT_WINDOW": true,
	"DIMCODE_STARTUP_RETRY":   true,
}

type daemonEntry struct {
	mu          sync.Mutex
	client      *rpcClient
	productHome string
	nativeHome  string
	endpoint    string
	exePath     string
}

type daemonManager struct {
	mu      sync.Mutex
	entries map[string]*daemonEntry
}

func newDaemonManager() *daemonManager {
	return &daemonManager{
		entries: make(map[string]*daemonEntry),
	}
}

func (m *daemonManager) Close() error {
	m.mu.Lock()
	entries := make([]*daemonEntry, 0, len(m.entries))
	for _, entry := range m.entries {
		entries = append(entries, entry)
	}
	m.entries = make(map[string]*daemonEntry)
	m.mu.Unlock()

	for _, entry := range entries {
		entry.mu.Lock()
		if entry.client != nil {
			_ = entry.client.Close()
			entry.client = nil
		}
		entry.mu.Unlock()
	}
	return nil
}

// resolveHomes returns the Dim product home and native rust store directory
// without touching the user's global ~/.dimcode unless explicitly unmanaged.
func resolveHomes(ctx context.Context, profileEnv []domain.EnvVar) (productHome, nativeHome string) {
	for _, ev := range profileEnv {
		if strings.EqualFold(strings.TrimSpace(ev.Key), "DIMCODE_HOME") && strings.TrimSpace(ev.Value) != "" {
			home := filepath.Clean(ev.Value)
			return home, filepath.Join(home, "rust")
		}
	}
	if dataDir := strings.TrimSpace(agent.DataDirFromContext(ctx)); dataDir != "" {
		home := filepath.Join(dataDir, "runtime-profiles", "dim", "home")
		return home, filepath.Join(home, "rust")
	}
	home := filepath.Join(os.TempDir(), "vortex-dim-home")
	return home, filepath.Join(home, "rust")
}

func (m *daemonManager) entryFor(productHome, nativeHome, endpoint string) *daemonEntry {
	key := endpoint
	m.mu.Lock()
	defer m.mu.Unlock()
	if e, ok := m.entries[key]; ok {
		return e
	}
	e := &daemonEntry{
		productHome: productHome,
		nativeHome:  nativeHome,
		endpoint:    endpoint,
	}
	m.entries[key] = e
	return e
}

// connect reuses a pooled RPC connection or ensures a detached dim-app-server
// daemon is serving on the product home's endpoint.
func (m *daemonManager) connect(
	ctx context.Context,
	res resolvedExecutable,
	profileEnv []domain.EnvVar,
	endpointOverride string,
) (*rpcClient, string, error) {
	productHome, nativeHome := resolveHomes(ctx, profileEnv)
	if err := ensurePrivateDir(productHome); err != nil {
		return nil, "", fmt.Errorf("prepare dim product home: %w", err)
	}
	if err := ensurePrivateDir(nativeHome); err != nil {
		return nil, "", fmt.Errorf("prepare dim native home: %w", err)
	}
	canonProduct, err := canonicalNativeHome(productHome)
	if err == nil && canonProduct != "" {
		productHome = canonProduct
	}
	canonNative, err := canonicalNativeHome(nativeHome)
	if err == nil && canonNative != "" {
		nativeHome = canonNative
	}

	endpoint := strings.TrimSpace(endpointOverride)
	if endpoint == "" {
		endpoint, err = endpointForNativeHome(nativeHome)
		if err != nil {
			return nil, "", fmt.Errorf("compute dim daemon endpoint: %w", err)
		}
	}

	entry := m.entryFor(productHome, nativeHome, endpoint)
	entry.mu.Lock()
	defer entry.mu.Unlock()

	if entry.client != nil && !entry.client.IsClosed() {
		return entry.client, productHome, nil
	}
	entry.client = nil

	// If explicit endpoint override was provided (e.g., tests or external server), connect directly first.
	if endpointOverride != "" {
		client, err := negotiateHello(ctx, endpoint)
		if err == nil {
			entry.client = client
			entry.exePath = res.Path
			return client, productHome, nil
		}
		if !isEndpointMissing(err) {
			return nil, "", err
		}
	}

	lockFile, err := platform.Lock(filepath.Join(nativeHome, "daemon.start.lock"))
	if err != nil {
		return nil, "", fmt.Errorf("acquire dim daemon start lock: %w", err)
	}
	defer lockFile.Close()

	// Check under the start lock whether a healthy daemon is already listening.
	if client, err := negotiateHello(ctx, endpoint); err == nil {
		entry.client = client
		entry.exePath = res.Path
		return client, productHome, nil
	} else if !isEndpointMissing(err) {
		return nil, "", fmt.Errorf("dial dim daemon: %w", err)
	}

	logPath := filepath.Join(nativeHome, "daemon.log")
	client, err := spawnAndAwaitDaemon(ctx, res, productHome, nativeHome, endpoint, logPath, profileEnv)
	if err != nil {
		return nil, "", err
	}
	entry.client = client
	entry.exePath = res.Path
	return client, productHome, nil
}

func spawnAndAwaitDaemon(
	ctx context.Context,
	res resolvedExecutable,
	productHome, nativeHome, endpoint, logPath string,
	profileEnv []domain.EnvVar,
) (*rpcClient, error) {
	if err := verifyDimBinary(ctx, &res); err != nil {
		return nil, err
	}

	logFile, err := openPrivateLogFile(logPath)
	if err != nil {
		return nil, fmt.Errorf("open dim daemon log: %w", err)
	}
	defer logFile.Close()

	var args []string
	args = append(args, res.PrefixArgs...)
	if !res.IsAppServerBinary {
		args = append(args, "app-server")
	}
	args = append(args,
		daemonEndpointFlag(), endpoint,
		"--no-ws",
		"--home", nativeHome,
		"--product-home", productHome,
	)
	if res.WebAssetsDir != "" {
		args = append(args, "--web-assets", res.WebAssetsDir)
	}
	if res.DefaultPluginsFile != "" {
		args = append(args, "--defaults", res.DefaultPluginsFile)
	}

	cmd := exec.Command(res.Path, args...)
	cmd.Dir = productHome
	cmd.Env = buildDaemonEnv(profileEnv)
	cmd.Stdin = nil
	cmd.Stdout = nil
	cmd.Stderr = logFile
	detachDaemonCmd(cmd)

	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start dim-app-server: %w", err)
	}

	exited := make(chan error, 1)
	go func() {
		exited <- cmd.Wait()
	}()

	deadline := time.Now().Add(daemonStartTimeout)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(deadline) {
		deadline = ctxDeadline
	}

	poll := 5 * time.Millisecond
	for {
		client, err := negotiateHello(ctx, endpoint)
		if err == nil {
			return client, nil
		}
		if !isEndpointMissing(err) && ctx.Err() == nil {
			// Continue briefly while socket/pipe initializes unless fatal child exit occurred.
		}

		select {
		case waitErr := <-exited:
			detail := tailFileLines(logPath, 5, 2048)
			if detail != "" {
				return nil, fmt.Errorf("dim-app-server exited early (%v): %s", waitErr, detail)
			}
			return nil, fmt.Errorf("dim-app-server exited early (%v); see %s", waitErr, logPath)
		default:
		}

		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if time.Now().After(deadline) {
			detail := tailFileLines(logPath, 5, 2048)
			if detail != "" {
				return nil, fmt.Errorf("dim-app-server did not start in time: %s", detail)
			}
			return nil, fmt.Errorf("dim-app-server did not start within %s; see %s", daemonStartTimeout, logPath)
		}

		timer := time.NewTimer(poll)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctx.Err()
		case waitErr := <-exited:
			timer.Stop()
			detail := tailFileLines(logPath, 5, 2048)
			if detail != "" {
				return nil, fmt.Errorf("dim-app-server exited during startup (%v): %s", waitErr, detail)
			}
			return nil, fmt.Errorf("dim-app-server exited during startup (%v); see %s", waitErr, logPath)
		case <-timer.C:
		}
		if poll < startupPollStep {
			poll *= 2
			if poll > startupPollStep {
				poll = startupPollStep
			}
		}
	}
}

func buildDaemonEnv(profileEnv []domain.EnvVar) []string {
	filtered := make([]domain.EnvVar, 0, len(profileEnv))
	for _, ev := range profileEnv {
		k := strings.TrimSpace(ev.Key)
		if k == "" || strippedDimEnvVars[strings.ToUpper(k)] {
			continue
		}
		filtered = append(filtered, ev)
	}
	return agent.BuildEnv(os.Environ(), strippedDimEnvKeys, filtered)
}
