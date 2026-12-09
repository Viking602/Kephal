package pluginjs

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/MoeForge/moejs"

	"kephal/internal/domain"
)

const (
	maxKVBytes = 1 << 20 // 1 MiB per plugin KV store
	maxKVKeys  = 256
	maxLogsRun = 100
)

// permissionSet holds parsed capability grants declared in plugin.json.
type permissionSet struct {
	kv             bool
	uiToast        bool
	uiBadge        bool
	sessionRead    bool
	workspaceRead  bool
	workspaceWrite bool
	dataFS         bool
	netHosts       []string
}

func parsePermissions(perms []string) permissionSet {
	var ps permissionSet
	for _, raw := range perms {
		p := strings.ToLower(strings.TrimSpace(raw))
		switch {
		case p == "kv":
			ps.kv = true
		case p == "ui:toast":
			ps.uiToast = true
		case p == "ui:badge":
			ps.uiBadge = true
		case p == "session:read":
			ps.sessionRead = true
		case p == "fs:workspace:read":
			ps.workspaceRead = true
		case p == "fs:workspace:write":
			ps.workspaceRead = true
			ps.workspaceWrite = true
		case p == "fs:data":
			ps.dataFS = true
		case strings.HasPrefix(p, "net:"):
			host := strings.TrimSpace(strings.TrimPrefix(p, "net:"))
			if host != "" {
				ps.netHosts = append(ps.netHosts, host)
			}
		}
	}
	return ps
}

func (ps permissionSet) allowsLoopbackNet() bool {
	for _, h := range ps.netHosts {
		hn := stripHostPort(h)
		if hn == "localhost" || hn == "127.0.0.1" || hn == "::1" {
			return true
		}
	}
	return false
}

func stripHostPort(hostport string) string {
	h := strings.ToLower(strings.TrimSpace(hostport))
	if h == "" {
		return ""
	}
	if parsedHost, _, err := net.SplitHostPort(h); err == nil {
		return strings.Trim(parsedHost, "[]")
	}
	return strings.Trim(h, "[]")
}

func hostMatchesPattern(host, pattern string) bool {
	h := stripHostPort(host)
	p := stripHostPort(pattern)
	if h == "" || p == "" {
		return false
	}
	if p == "*" {
		return true
	}
	if strings.HasPrefix(p, "*.") {
		suffix := p[1:] // ".example.com"
		return len(h) > len(suffix) && strings.HasSuffix(h, suffix)
	}
	return h == p
}

func isPrivateOrSpecialIP(ip net.IP) bool {
	if ip == nil {
		return true
	}
	return ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() || ip.IsMulticast() || ip.IsUnspecified()
}

// buildSafeNetClient constructs a per-plugin HTTP client and webapi.Options.Allow guard
// enforcing both the manifest's net:<host> allowlist and SSRF IP protections.
func buildSafeNetClient(ps permissionSet) (*http.Client, func(*http.Request) error) {
	if len(ps.netHosts) == 0 {
		return nil, nil
	}
	allowLoopback := ps.allowsLoopbackNet()
	allowReq := func(req *http.Request) error {
		scheme := strings.ToLower(req.URL.Scheme)
		if scheme != "http" && scheme != "https" {
			return fmt.Errorf("scheme %q is not permitted", scheme)
		}
		targetHost := req.Host
		if targetHost == "" {
			targetHost = req.URL.Host
		}
		matched := false
		for _, pat := range ps.netHosts {
			if hostMatchesPattern(targetHost, pat) {
				matched = true
				break
			}
		}
		if !matched {
			return fmt.Errorf("host %q not permitted by plugin net permissions", stripHostPort(targetHost))
		}
		if ip := net.ParseIP(stripHostPort(targetHost)); ip != nil {
			if isPrivateOrSpecialIP(ip) && !(allowLoopback && ip.IsLoopback()) {
				return fmt.Errorf("access to private/special address %s is blocked", ip.String())
			}
		}
		return nil
	}

	dialer := &net.Dialer{Timeout: 8 * time.Second, KeepAlive: 30 * time.Second}
	tr := &http.Transport{
		Proxy: nil,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			ips, err := net.DefaultResolver.LookupIPAddr(ctx, host)
			if err != nil {
				return nil, err
			}
			for _, ipAddr := range ips {
				if isPrivateOrSpecialIP(ipAddr.IP) && !(allowLoopback && ipAddr.IP.IsLoopback()) {
					return nil, fmt.Errorf("SSRF guard blocked resolved address %s", ipAddr.IP.String())
				}
			}
			if len(ips) == 0 {
				return nil, errors.New("host resolved to no addresses")
			}
			return dialer.DialContext(ctx, network, net.JoinHostPort(ips[0].IP.String(), port))
		},
		MaxIdleConns:          8,
		IdleConnTimeout:       30 * time.Second,
		TLSHandshakeTimeout:   8 * time.Second,
		ResponseHeaderTimeout: 15 * time.Second,
	}
	return &http.Client{Transport: tr, Timeout: 20 * time.Second}, allowReq
}

// kvStore provides per-plugin atomic JSON key-value persistence strictly inside
// <dataDir>/plugin-data/<pluginID>/kv.json.
type kvStore struct {
	gates   sync.Map // plugin ID to operation gate
	dataDir string
}

func newKVStore(dataDir string) *kvStore {
	return &kvStore{dataDir: strings.TrimSpace(dataDir)}
}

func (k *kvStore) filePath(pluginID string) string {
	if k.dataDir == "" {
		return ""
	}
	return filepath.Join(k.dataDir, "plugin-data", slugify(pluginID), "kv.json")
}

func (k *kvStore) load(pluginID string) (map[string]any, error) {
	p := k.filePath(pluginID)
	if p == "" {
		return map[string]any{}, nil
	}
	f, err := os.Open(p)
	if errors.Is(err, os.ErrNotExist) {
		return map[string]any{}, nil
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxKVBytes+1))
	if err != nil {
		return nil, err
	}
	if len(raw) > maxKVBytes {
		return nil, fmt.Errorf("plugin KV store exceeds %d bytes", maxKVBytes)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return nil, err
	}
	if m == nil {
		m = make(map[string]any)
	}
	return m, nil
}

func (k *kvStore) save(pluginID string, m map[string]any) error {
	p := k.filePath(pluginID)
	if p == "" {
		return nil
	}
	raw, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	if len(raw) > maxKVBytes {
		return fmt.Errorf("plugin KV store exceeds %d bytes", maxKVBytes)
	}
	dir := filepath.Dir(p)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".kv-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err := f.Write(raw); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(f.Name(), p)
}

func (k *kvStore) lock(ctx context.Context, pluginID string) (func(), error) {
	key := slugify(pluginID)
	value, ok := k.gates.Load(key)
	if !ok {
		value, _ = k.gates.LoadOrStore(key, make(chan struct{}, 1))
	}
	gate := value.(chan struct{})
	select {
	case gate <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		<-gate
		return nil, err
	}
	return func() { <-gate }, nil
}

func (k *kvStore) Get(ctx context.Context, pluginID, key string) (any, bool, error) {
	unlock, err := k.lock(ctx, pluginID)
	if err != nil {
		return nil, false, err
	}
	defer unlock()
	m, err := k.load(pluginID)
	v, ok := m[key]
	return v, ok, err
}

func (k *kvStore) Set(ctx context.Context, pluginID, key string, val any) error {
	unlock, err := k.lock(ctx, pluginID)
	if err != nil {
		return err
	}
	defer unlock()
	m, err := k.load(pluginID)
	if err != nil {
		return err
	}
	if _, exists := m[key]; !exists && len(m) >= maxKVKeys {
		return fmt.Errorf("plugin KV store reached max %d keys", maxKVKeys)
	}
	m[key] = val
	return k.save(pluginID, m)
}

func (k *kvStore) Delete(ctx context.Context, pluginID, key string) error {
	unlock, err := k.lock(ctx, pluginID)
	if err != nil {
		return err
	}
	defer unlock()
	m, err := k.load(pluginID)
	if err != nil {
		return err
	}
	if _, exists := m[key]; !exists {
		return nil
	}
	delete(m, key)
	return k.save(pluginID, m)
}

func (k *kvStore) Keys(ctx context.Context, pluginID string) ([]string, error) {
	unlock, err := k.lock(ctx, pluginID)
	if err != nil {
		return nil, err
	}
	defer unlock()
	m, err := k.load(pluginID)
	if err != nil {
		return nil, err
	}
	keys := make([]string, 0, len(m))
	for key := range m {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys, nil
}

type runCollector struct {
	pluginID   string
	logs       []domain.PluginLogEntry
	toast      string
	toastLevel string
	badges     []domain.PluginBadge
}

func (rc *runCollector) addLog(level, msg string) {
	if len(rc.logs) >= maxLogsRun {
		return
	}
	rc.logs = append(rc.logs, domain.PluginLogEntry{
		Timestamp: time.Now().UTC().Format("15:04:05.000"),
		Level:     level,
		Message:   truncateStr(msg, 600),
	})
}

func formatJSArgs(rt *moejs.Runtime, args []moejs.Value) string {
	parts := make([]string, 0, len(args))
	for _, a := range args {
		if a.IsUndefined() {
			parts = append(parts, "undefined")
			continue
		}
		if a.IsNull() {
			parts = append(parts, "null")
			continue
		}
		if a.IsString() {
			parts = append(parts, a.String())
			continue
		}
		if raw, err := rt.AppendJSON(nil, a); err == nil {
			parts = append(parts, string(raw))
			continue
		}
		parts = append(parts, a.String())
	}
	return strings.Join(parts, " ")
}

func bindHostSDK(ctx context.Context, rt *moejs.Runtime, m *Manifest, ps permissionSet, kv *kvStore, opts InvokeOptions, col *runCollector) error {
	// 1. Always provide sandboxed console.* capturing logs into the plugin ring buffer.
	makeLogFn := func(level string) moejs.NativeFunc {
		return func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
			col.addLog(level, formatJSArgs(rt, args))
			return moejs.Undefined(), nil
		}
	}
	if err := rt.SetGlobal("console", map[string]any{
		"log":   makeLogFn("log"),
		"info":  makeLogFn("info"),
		"warn":  makeLogFn("warn"),
		"error": makeLogFn("error"),
		"debug": makeLogFn("debug"),
	}); err != nil {
		return err
	}

	// 2. Build capability-gated `globalThis.kephal` host SDK.
	ctxObj := map[string]any{
		"runtime":     opts.Runtime,
		"event":       opts.Event,
		"worktree":    opts.Worktree,
		"projectPath": opts.ProjectPath,
	}
	if ps.sessionRead {
		ctxObj["threadId"] = opts.ThreadID
		ctxObj["threadTitle"] = opts.ThreadTitle
	}

	kephalObj := map[string]any{
		"plugin": map[string]any{
			"id":          m.ID,
			"name":        m.Name,
			"version":     m.Version,
			"permissions": m.Config.Permissions,
		},
		"context": ctxObj,
	}

	if ps.kv {
		kephalObj["kv"] = map[string]any{
			"get": moejs.NativeFunc(func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
				key := strings.TrimSpace(moejs.Arg(args, 0).String())
				if key == "" {
					return moejs.Undefined(), nil
				}
				v, ok, err := kv.Get(ctx, m.ID, key)
				if err != nil {
					return moejs.Undefined(), err
				}
				if !ok {
					return moejs.Undefined(), nil
				}
				return rt.FromGo(v)
			}),
			"set": moejs.NativeFunc(func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
				key := strings.TrimSpace(moejs.Arg(args, 0).String())
				if key == "" {
					return moejs.Undefined(), errors.New("kv.set requires a non-empty key")
				}
				goVal, err := rt.ToGo(moejs.Arg(args, 1))
				if err != nil {
					return moejs.Undefined(), err
				}
				if err := kv.Set(ctx, m.ID, key, goVal); err != nil {
					return moejs.Undefined(), err
				}
				return moejs.Undefined(), nil
			}),
			"delete": moejs.NativeFunc(func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
				key := strings.TrimSpace(moejs.Arg(args, 0).String())
				if key == "" {
					return moejs.Undefined(), nil
				}
				if err := kv.Delete(ctx, m.ID, key); err != nil {
					return moejs.Undefined(), err
				}
				return moejs.Undefined(), nil
			}),
			"keys": moejs.NativeFunc(func(_ *moejs.Realm, _ moejs.Value, _ []moejs.Value) (moejs.Value, error) {
				keys, err := kv.Keys(ctx, m.ID)
				if err != nil {
					return moejs.Undefined(), err
				}
				out := make([]any, len(keys))
				for i, k := range keys {
					out[i] = k
				}
				return rt.FromGo(out)
			}),
		}
	}

	uiObj := map[string]any{}
	if ps.uiToast {
		uiObj["toast"] = moejs.NativeFunc(func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
			msg := strings.TrimSpace(moejs.Arg(args, 0).String())
			lvl := "info"
			if len(args) > 1 && !args[1].IsUndefined() && !args[1].IsNull() {
				lvl = strings.ToLower(strings.TrimSpace(args[1].String()))
			}
			if msg != "" {
				col.toast = truncateStr(msg, 240)
				col.toastLevel = lvl
			}
			return moejs.Undefined(), nil
		})
	}
	if ps.uiBadge {
		uiObj["setBadge"] = moejs.NativeFunc(func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
			var b domain.PluginBadge
			if err := rt.Unmarshal(moejs.Arg(args, 0), &b); err != nil {
				return moejs.Undefined(), err
			}
			b = normalizeBadge(m.ID, b)
			if b.ID == "" || b.Label == "" {
				return moejs.Undefined(), nil
			}
			replaced := false
			for i := range col.badges {
				if col.badges[i].ID == b.ID {
					col.badges[i] = b
					replaced = true
					break
				}
			}
			if !replaced && len(col.badges) < 6 {
				col.badges = append(col.badges, b)
			}
			return moejs.Undefined(), nil
		})
		uiObj["clearBadge"] = moejs.NativeFunc(func(_ *moejs.Realm, _ moejs.Value, args []moejs.Value) (moejs.Value, error) {
			id := strings.TrimSpace(moejs.Arg(args, 0).String())
			kept := col.badges[:0]
			for _, b := range col.badges {
				if b.ID != id {
					kept = append(kept, b)
				}
			}
			col.badges = kept
			return moejs.Undefined(), nil
		})
	}
	if len(uiObj) > 0 {
		kephalObj["ui"] = uiObj
	}

	return rt.SetGlobal("kephal", kephalObj)
}

func normalizeBadge(pluginID string, b domain.PluginBadge) domain.PluginBadge {
	b.PluginID = pluginID
	b.ID = strings.TrimSpace(b.ID)
	if b.ID == "" {
		b.ID = "default"
	}
	b.Label = truncateStr(strings.TrimSpace(b.Label), 32)
	b.Value = truncateStr(strings.TrimSpace(b.Value), 24)
	b.Tooltip = truncateStr(strings.TrimSpace(b.Tooltip), 140)
	b.Command = strings.TrimLeft(strings.TrimSpace(b.Command), "/$")
	switch strings.ToLower(strings.TrimSpace(b.Tone)) {
	case "accent", "success", "warning", "danger":
		b.Tone = strings.ToLower(strings.TrimSpace(b.Tone))
	default:
		b.Tone = "neutral"
	}
	return b
}

func truncateStr(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	r := []rune(s)
	if len(r) <= maxRunes {
		return s
	}
	return string(r[:maxRunes]) + "…"
}
