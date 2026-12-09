package extensions

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/stdio"
)

type codexHookTrustCache struct {
	Digest       string            `json:"digest"`
	Hashes       map[string]string `json:"hashes"`
	FailedAtUnix int64             `json:"failedAtUnix,omitempty"`
}

// ResolveCodexHookTrustHashes returns the authoritative `[hooks.state."<key>"] trusted_hash`
// map for hooks defined strictly inside `<stagedHome>/hooks.json`, caching results by the
// SHA-256 digest of hooks.json so subsequent launches incur zero extra latency.
func ResolveCodexHookTrustHashes(stagedHome, codexExe string, hooksJSON []byte) map[string]string {
	return resolveCodexHookTrustHashes(stagedHome, codexExe, hooksJSON)
}

func resolveCodexHookTrustHashes(stagedHome, codexExe string, hooksJSON []byte) map[string]string {
	if strings.TrimSpace(stagedHome) == "" || len(hooksJSON) == 0 {
		return nil
	}
	digest := domain.Digest(hooksJSON)
	cachePath := filepath.Join(stagedHome, "hook_trust_cache.json")
	if raw, err := os.ReadFile(cachePath); err == nil {
		var cached codexHookTrustCache
		if json.Unmarshal(raw, &cached) == nil && cached.Digest == digest {
			if len(cached.Hashes) > 0 {
				return cached.Hashes
			}
			if cached.FailedAtUnix > 0 && time.Since(time.Unix(cached.FailedAtUnix, 0)) < 60*time.Second {
				return nil
			}
		}
	}
	recordNegCache := func() {
		if b, err := json.MarshalIndent(codexHookTrustCache{Digest: digest, FailedAtUnix: time.Now().Unix()}, "", "  "); err == nil {
			_ = writeFileAtomic(cachePath, b, 0o600)
		}
	}

	exeName := strings.TrimSpace(codexExe)
	if exeName == "" {
		exeName = "codex"
	}
	resolved, err := platform.ResolveExecutable(exeName)
	if err != nil {
		return nil
	}

	// Ensure a temporary minimal config.toml with hooks=true exists so hooks/list inspects hooks.json.
	probeCfgPath := filepath.Join(stagedHome, "config.toml")
	if _, err := os.Stat(probeCfgPath); err != nil {
		_ = writeFileAtomic(probeCfgPath, []byte("[features]\napps = false\nplugins = false\nhooks = true\n"), 0o600)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()

	args := append(append([]string(nil), resolved.PrefixArgs...),
		"app-server", "--listen", "stdio://",
		"--disable", "apps",
		"--disable", "plugins",
		"--enable", "hooks",
	)
	env := agent.BuildEnv(os.Environ(), []string{"CODEX_THREAD_ID", "CODEX_SQLITE_HOME"}, codexIsolatedEnv(stagedHome))
	p, err := stdio.Open(ctx, resolved.Path, "", args, env)
	if err != nil {
		recordNegCache()
		return nil
	}
	defer p.Close()

	if err := p.Write(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "initialize",
		"params": map[string]any{
			"clientInfo":   map[string]string{"name": "kephal-trust", "version": "0.1.0"},
			"capabilities": map[string]any{"experimentalApi": true},
		},
	}); err != nil {
		recordNegCache()
		return nil
	}
	if _, ok := waitCodexRPCResult(ctx, p, 1); !ok {
		recordNegCache()
		return nil
	}
	_ = p.Write(map[string]any{"jsonrpc": "2.0", "method": "initialized"})
	if err := p.Write(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "hooks/list",
		"params":  map[string]any{"cwds": []string{stagedHome}},
	}); err != nil {
		recordNegCache()
		return nil
	}
	resRaw, ok := waitCodexRPCResult(ctx, p, 2)
	if !ok {
		recordNegCache()
		return nil
	}

	var resp struct {
		Data []struct {
			Hooks []struct {
				Key         string `json:"key"`
				SourcePath  string `json:"sourcePath"`
				CurrentHash string `json:"currentHash"`
			} `json:"hooks"`
		} `json:"data"`
	}
	if json.Unmarshal(resRaw, &resp) != nil {
		recordNegCache()
		return nil
	}

	wantSource := canonicalDirKey(filepath.Join(stagedHome, "hooks.json"))
	hashes := make(map[string]string)
	for _, entry := range resp.Data {
		for _, hk := range entry.Hooks {
			if hk.Key == "" || hk.CurrentHash == "" {
				continue
			}
			if wantSource != "" && canonicalDirKey(hk.SourcePath) != wantSource {
				continue
			}
			hashes[hk.Key] = hk.CurrentHash
		}
	}
	if len(hashes) > 0 {
		if b, err := json.MarshalIndent(codexHookTrustCache{Digest: digest, Hashes: hashes}, "", "  "); err == nil {
			_ = writeFileAtomic(cachePath, b, 0o600)
		}
	} else {
		recordNegCache()
	}
	return hashes
}

func waitCodexRPCResult(ctx context.Context, p *stdio.Process, wantID int) (json.RawMessage, bool) {
	for {
		select {
		case <-ctx.Done():
			return nil, false
		case pkt, ok := <-p.Packets:
			if !ok {
				return nil, false
			}
			if pkt.Err != nil {
				continue
			}
			var msg struct {
				ID     *int            `json:"id"`
				Result json.RawMessage `json:"result"`
			}
			if json.Unmarshal(pkt.JSON, &msg) == nil && msg.ID != nil && *msg.ID == wantID && len(msg.Result) > 0 {
				return msg.Result, true
			}
		}
	}
}
