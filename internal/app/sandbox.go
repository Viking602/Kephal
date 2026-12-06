package app

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/sandbox"
	"kephal/internal/tern"
)

// sandboxLaunch describes one process launch that may be sandboxed.
type sandboxLaunch struct {
	Purpose     string // agent | cli | dag-shell | test
	Runtime     string
	Cwd         string
	Executable  string
	ExtraExes   []string
	ProfileEnv  []domain.EnvVar
	Node        *tern.ResolvedNode
	RunDir      string
	ReadDirs    []string
	ReadOnly    bool // force the project read-only (read-only subagents, readonly nodes)
	Interactive bool
	// Config overrides the stored settings (Sandbox settings page preview/test).
	Config *domain.SandboxConfig
}

// sandboxDecision is the resolved isolation for a launch.
type sandboxDecision struct {
	Backend  string          // effective backend id ("none" when on host)
	Policy   *sandbox.Policy // nil => host
	Degraded bool            // the node asked for isolation that is not being enforced
	Warning  string
}

// nodeNeedsIsolation reports whether a DAG node declares isolation that running
// unsandboxed would degrade (container mode or deny mounts).
func nodeNeedsIsolation(n *tern.ResolvedNode) bool {
	return n != nil && n.HasDegradedIsolation()
}

// sandboxProjectRoot returns the repository top-level containing dir (or dir).
func sandboxProjectRoot(dir string) string {
	dir = filepath.Clean(strings.TrimSpace(dir))
	if dir == "" || dir == "." {
		return ""
	}
	home, _ := os.UserHomeDir()
	for cur := dir; ; {
		if home != "" && cur == filepath.Clean(home) {
			// Never widen a launch to the whole home directory (dotfile repos).
			return dir
		}
		if _, err := os.Lstat(filepath.Join(cur, ".git")); err == nil {
			return cur
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return dir
		}
		cur = parent
	}
}

var kephalExecutable = sync.OnceValue(func() string {
	p, err := os.Executable()
	if err != nil {
		return ""
	}
	if r, err := filepath.EvalSymlinks(p); err == nil {
		return r
	}
	return p
})

// resolveSandbox decides whether and how a launch is sandboxed. It never fails:
// an unusable backend yields a sandbox.Failed policy so the launch fails closed
// with a clear message instead of silently running on the host.
func (a *App) resolveSandbox(l sandboxLaunch) sandboxDecision {
	var cfg domain.SandboxConfig
	if l.Config != nil {
		cfg = domain.NormalizeSandboxConfig(*l.Config)
	} else {
		cfg = a.runtimeSettings().Sandbox
	}
	project := sandboxProjectRoot(l.Cwd)
	backend := cfg.EffectiveBackend(project)
	ov, _, hasOv := cfg.ProjectOverride(project)
	d := sandboxDecision{Backend: backend}

	if backend == domain.SandboxNone {
		d.Backend = domain.SandboxNone
		if nodeNeedsIsolation(l.Node) {
			d.Degraded = true
			d.Warning = "container/deny isolation degraded: executed on host (no sandbox backend selected)"
		}
		return d
	}
	if l.Purpose == "agent" && strings.EqualFold(l.Runtime, "dim") {
		// DimCode runs turns inside one shared, detached app-server daemon.
		d.Backend = domain.SandboxNone
		d.Warning = "DimCode uses a shared background daemon and cannot be sandboxed per session; running on host"
		d.Degraded = nodeNeedsIsolation(l.Node)
		return d
	}
	opt, ok := sandboxBackendMeta(backend)
	if !ok || !opt.Implemented {
		d.Policy = sandbox.Failed(backend, "backend is not supported on "+goruntime.GOOS+" yet")
		return d
	}
	path := sandbox.ResolveBackendPath(backend, cfg)
	if path == "" {
		d.Policy = sandbox.Failed(backend, "backend executable not found; install it or pick another backend in Settings → Sandbox")
		return d
	}

	in := sandbox.Input{
		Backend:     backend,
		BackendPath: path,
		Project:     project,
		Cwd:         l.Cwd,
		DataDir:     a.dataDir,
		ProfileEnv:  l.ProfileEnv,
		ExtraBinds:  cfg.ExtraBinds,
		Network:     cfg.NetworkEnabled(),
		GPU:         cfg.GPU,
		Interactive: l.Interactive,
		Image:       cfg.ContainerImage,
		ReadDirs:    l.ReadDirs,
		PathDirs:    filepath.SplitList(os.Getenv("PATH")),
	}
	in.ProjectAccess = domain.SandboxAccessRW
	if l.ReadOnly || (hasOv && ov.ProjectRead) {
		in.ProjectAccess = domain.SandboxAccessRO
	}
	for _, exe := range append([]string{l.Executable, kephalExecutable()}, l.ExtraExes...) {
		exe = strings.TrimSpace(exe)
		if exe == "" {
			continue
		}
		if !filepath.IsAbs(exe) {
			if r, err := platform.ResolveExecutable(exe); err == nil {
				exe = r.Path
				in.Executables = append(in.Executables, r.PrefixArgs...)
			}
		}
		in.Executables = append(in.Executables, exe)
	}
	if a.dataDir != "" {
		if sd := ipc.SocketDir(a.dataDir); sd != "" {
			in.WritableDirs = append(in.WritableDirs, sd)
		}
	}
	if l.RunDir != "" {
		in.WritableDirs = append(in.WritableDirs, l.RunDir)
	}
	if cfg.SSHAgent {
		in.SSHAuthSock = os.Getenv("SSH_AUTH_SOCK")
	}
	if n := l.Node; n != nil {
		applyNodeSandbox(&in, *n)
	}
	pol, err := sandbox.BuildPolicy(in)
	if err != nil {
		d.Policy = sandbox.Failed(backend, err.Error())
		return d
	}
	d.Policy = pol
	if l.Node != nil && nodeNeedsIsolation(l.Node) && !pol.DenyEnforced() {
		d.Degraded = true
		d.Warning = "deny mounts are not enforceable with " + domain.SandboxBackendLabel(backend) + "; other restrictions apply"
	}
	return d
}

// applyNodeSandbox maps a DAG node's sandbox_cfg onto the launch input:
// readonly/blackboard → project ro; rw mounts listed → only those writable;
// deny → masked; gpu/image → passthrough / container image.
func applyNodeSandbox(in *sandbox.Input, n tern.ResolvedNode) {
	if n.IsReadOnly() {
		in.ProjectAccess = domain.SandboxAccessRO
	}
	hasNarrowRW := false
	for _, m := range n.Sandbox.Mounts {
		rel := tern.NormalizeMountPath(m.Path)
		acc := domain.NormalizeSandboxAccess(m.Access)
		if rel == "." {
			if acc == domain.SandboxAccessRO {
				in.ProjectAccess = domain.SandboxAccessRO
			} else if acc == domain.SandboxAccessRW && !n.IsReadOnly() {
				in.ProjectAccess = domain.SandboxAccessRW
			}
			continue
		}
		if acc == domain.SandboxAccessRW {
			if n.IsReadOnly() {
				acc = domain.SandboxAccessRO
			} else {
				hasNarrowRW = true
			}
		}
		in.NodeMounts = append(in.NodeMounts, domain.SandboxBind{Path: rel, Access: acc})
	}
	if hasNarrowRW && !slicesHasProjectRW(n) {
		in.ProjectAccess = domain.SandboxAccessRO
	}
	if n.Sandbox.GPU {
		in.GPU = true
	}
	if img := strings.TrimSpace(n.Sandbox.Image); img != "" {
		in.Image = img
	}
	if pd := strings.TrimSpace(n.PluginDir); pd != "" {
		in.ReadDirs = append(in.ReadDirs, pd)
	}
}

func slicesHasProjectRW(n tern.ResolvedNode) bool {
	for _, m := range n.Sandbox.Mounts {
		if tern.NormalizeMountPath(m.Path) == "." && domain.NormalizeSandboxAccess(m.Access) == domain.SandboxAccessRW {
			return true
		}
	}
	return false
}

// sandboxBackendMeta returns static (non-probing) metadata for backend id on this OS.
func sandboxBackendMeta(id string) (domain.SandboxBackendOption, bool) {
	for _, o := range sandboxStaticOptions() {
		if o.ID == id {
			return o, true
		}
	}
	return domain.SandboxBackendOption{}, false
}

func sandboxStaticOptions() []domain.SandboxBackendOption {
	return sandbox.StaticOptions()
}

// applySandboxToSpec resolves and attaches the sandbox for an agent run spec.
// The backend and policy signature are exported in the runtime env so warm
// process pools never reuse a process launched under a different sandbox.
func (a *App) applySandboxToSpec(spec *agent.Spec) {
	t := spec.Thread
	if t.Role == "title" {
		return // tool-less, ephemeral, no project access: stays on host
	}
	l := sandboxLaunch{
		Purpose:    "agent",
		Runtime:    t.Runtime,
		Cwd:        t.Worktree,
		Executable: spec.Config.Executable,
		ReadOnly:   t.Role == "subagent-readonly",
	}
	if l.Executable == "" {
		l.Executable = defaultRuntimeBinary(t.Runtime)
	}
	if spec.Profile != nil {
		l.ProfileEnv = spec.Profile.Env
	}
	if spec.Tools != nil {
		l.ExtraExes = append(l.ExtraExes, spec.Tools.Executable)
	}
	if domain.IsDAGNodeRole(t.Role) && a.dag != nil {
		if b := a.dag.bindingForAgentRun(spec.Run.ID); b != nil {
			n := b.node
			l.Node = &n
			l.RunDir = b.runDir
		}
	}
	d := a.resolveSandbox(l)
	if d.Warning != "" {
		slog.Warn("sandbox", "runtime", t.Runtime, "thread", t.ID, "warning", d.Warning)
	}
	if d.Policy == nil {
		return
	}
	spec.Sandbox = d.Policy
	env := append([]domain.EnvVar(nil), spec.Config.Env...)
	env = append(env,
		domain.EnvVar{Key: "KEPHAL_SANDBOX", Value: d.Backend},
		domain.EnvVar{Key: "KEPHAL_SANDBOX_SIG", Value: d.Policy.Signature()},
	)
	spec.Config.Env = env
}

func defaultRuntimeBinary(rt string) string {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "dim":
		return "dimcode"
	case "":
		return ""
	default:
		return strings.ToLower(strings.TrimSpace(rt))
	}
}

// sandboxCapabilities is the settings payload (probing happens off the UI thread).
func (a *App) sandboxCapabilities(cfg *domain.SandboxConfig) domain.SandboxCapabilities {
	c := a.runtimeSettings().Sandbox
	if cfg != nil {
		c = domain.NormalizeSandboxConfig(*cfg)
	}
	caps := domain.SandboxCapabilities{Config: c, Backends: sandbox.Detect(c)}
	home, _ := os.UserHomeDir()
	d := a.resolveSandbox(sandboxLaunch{Purpose: "test", Cwd: filepath.Join(home, "<project>"), Executable: "claude", Config: &c})
	caps.PolicyPreview = d.Policy.Summary()
	if d.Warning != "" {
		caps.PolicyPreview += "\nnote      " + d.Warning
	}
	return caps
}

// testSandbox launches a trivial command inside cfg's sandbox and checks that the
// project is writable (or not, when ro), $HOME secrets are hidden and the system
// is read-only.
func (a *App) testSandbox(ctx context.Context, cfg domain.SandboxConfig) domain.SandboxTestResult {
	cfg = domain.NormalizeSandboxConfig(cfg)
	res := domain.SandboxTestResult{Backend: cfg.Backend}
	if cfg.Backend == domain.SandboxNone {
		res.OK = true
		res.Output = "No sandbox selected: commands run on the host."
		return res
	}
	dir, err := os.MkdirTemp(a.sandboxTestBase(), "sandbox-test-")
	if err != nil {
		res.Error = err.Error()
		return res
	}
	defer os.RemoveAll(dir)
	d := a.resolveSandbox(sandboxLaunch{Purpose: "test", Cwd: dir, Executable: "/bin/sh", Config: &cfg})
	if d.Policy == nil {
		res.Error = firstNonEmptyStr(d.Warning, "sandbox not applied")
		return res
	}
	probe := homeProbeEntry(d.Policy)
	script := `set +e
echo "uid=$(id -u) pwd=$(pwd)"
if touch ./kephal-sandbox-probe 2>/dev/null; then echo "project: writable"; rm -f ./kephal-sandbox-probe; else echo "project: read-only"; fi
if touch /etc/kephal-sandbox-probe 2>/dev/null; then echo "system: WRITABLE"; rm -f /etc/kephal-sandbox-probe; else echo "system: read-only"; fi
if [ -z "$1" ]; then echo "home: not checked"; elif [ -e "$1" ]; then echo "home: VISIBLE ($1)"; else echo "home: hidden"; fi
echo "sandbox=$KEPHAL_SANDBOX"`
	sh := "/bin/sh"
	if _, err := os.Stat(sh); err != nil {
		sh = "sh"
	}
	cmd, err := d.Policy.Wrap(sandbox.Command{Path: sh, Args: []string{"-c", script, "sh", probe}, Dir: dir})
	if err != nil {
		res.Error = err.Error()
		return res
	}
	res.Command = cmd.Path + " " + strings.Join(cmd.Args, " ")
	if len(res.Command) > 4000 {
		res.Command = res.Command[:4000] + " …"
	}
	tctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	started := time.Now()
	out, runErr := runSandboxProbe(tctx, cmd)
	res.DurationMs = time.Since(started).Milliseconds()
	res.Output = strings.TrimSpace(out)
	for _, line := range strings.Split(res.Output, "\n") {
		if strings.Contains(line, ": ") && (strings.HasPrefix(line, "project") || strings.HasPrefix(line, "system") || strings.HasPrefix(line, "home")) {
			res.Checks = append(res.Checks, line)
		}
	}
	if runErr != nil {
		res.Error = runErr.Error()
		return res
	}
	res.OK = strings.Contains(res.Output, "project: writable") && strings.Contains(res.Output, "system: read-only") &&
		!strings.Contains(res.Output, "home: VISIBLE")
	if !res.OK && res.Error == "" {
		res.Error = "sandbox ran but did not enforce the expected policy"
	}
	return res
}

// homeProbeEntry picks an existing $HOME entry the policy does not expose, to
// verify that the rest of the home directory is hidden inside the sandbox.
func homeProbeEntry(p *sandbox.Policy) string {
	if p == nil || p.Home == "" {
		return ""
	}
	entries, err := os.ReadDir(p.Home)
	if err != nil {
		return ""
	}
	for _, e := range entries {
		full := filepath.Join(p.Home, e.Name())
		exposed := false
		for _, m := range p.Mounts {
			if m.Path == full || strings.HasPrefix(m.Path, full+string(filepath.Separator)) || strings.HasPrefix(full, m.Path+string(filepath.Separator)) {
				exposed = true
				break
			}
		}
		if !exposed {
			return full
		}
	}
	return ""
}

func (a *App) sandboxTestBase() string {
	if a.dataDir != "" {
		base := filepath.Join(a.dataDir, "sandbox-test")
		if err := os.MkdirAll(base, 0o700); err == nil {
			return base
		}
	}
	return ""
}

func firstNonEmptyStr(v ...string) string {
	for _, s := range v {
		if strings.TrimSpace(s) != "" {
			return s
		}
	}
	return ""
}

// saveSandboxConfig validates and persists the sandbox section.
func (a *App) saveSandboxConfig(ctx context.Context, cfg domain.SandboxConfig) (domain.SandboxCapabilities, error) {
	clean := domain.NormalizeSandboxConfig(cfg)
	if clean.Backend != domain.SandboxNone {
		opts := sandbox.Detect(clean)
		opt, ok := sandbox.BackendOption(opts, clean.Backend)
		if !ok || !opt.Implemented {
			return domain.SandboxCapabilities{}, fmt.Errorf("%w: sandbox backend %q is not supported on this system", domain.ErrInvalid, clean.Backend)
		}
		if !opt.Available {
			return domain.SandboxCapabilities{}, fmt.Errorf("%w: sandbox backend %s is not available: %s", domain.ErrInvalid, opt.Name, opt.Reason)
		}
	}
	unlock, err := a.lockEntity(ctx, "settings")
	if err != nil {
		return domain.SandboxCapabilities{}, err
	}
	next := a.runtimeSettings()
	next.Sandbox = clean
	if err := SaveRuntimeSettings(a.dataDir, next); err != nil {
		unlock()
		return domain.SandboxCapabilities{}, err
	}
	a.mu.Lock()
	a.settings.Sandbox = clean.Clone()
	a.mu.Unlock()
	unlock()
	return a.sandboxCapabilities(nil), nil
}

func runSandboxProbe(ctx context.Context, cmd sandbox.Command) (string, error) {
	c := exec.CommandContext(ctx, cmd.Path, cmd.Args...)
	c.Dir, c.Env = cmd.Dir, cmd.Env
	c.WaitDelay = 2 * time.Second
	platform.Hide(c)
	out, err := c.CombinedOutput()
	if len(out) > 16<<10 {
		out = out[:16<<10]
	}
	return string(out), err
}

// dagIsolation reports the isolation state of a DAG run under the current
// sandbox settings: "sandboxed:<backend>", "degraded" (a node declares
// container/deny isolation that is not being enforced) or "standard".
func (a *App) dagIsolation(wf tern.ResolvedWorkflow, cwd string) (string, []string) {
	cfg := a.runtimeSettings().Sandbox
	backend := cfg.EffectiveBackend(sandboxProjectRoot(cwd))
	var warnings []string
	for _, n := range wf.Nodes {
		if !n.HasDegradedIsolation() {
			continue
		}
		switch {
		case backend == domain.SandboxNone:
			warnings = append(warnings, fmt.Sprintf("node %s: container/deny isolation degraded: executed on host (no sandbox backend selected)", n.ID))
		case n.RunnerKind == "agent" && strings.EqualFold(n.Runner, "dim"):
			warnings = append(warnings, fmt.Sprintf("node %s: DimCode runs in a shared daemon and cannot be sandboxed; executed on host", n.ID))
		case backend == domain.SandboxLandlock:
			for _, m := range n.Sandbox.Mounts {
				if domain.NormalizeSandboxAccess(m.Access) == domain.SandboxAccessDeny {
					warnings = append(warnings, fmt.Sprintf("node %s: deny mount %s not enforceable with Landlock", n.ID, m.Path))
					break
				}
			}
		}
	}
	if len(warnings) > 0 {
		return "degraded", warnings
	}
	if backend != domain.SandboxNone {
		return "sandboxed:" + backend, nil
	}
	return "standard", nil
}

// SandboxConfigGetParams optionally previews an unsaved draft.
type SandboxConfigGetParams struct {
	Draft *domain.SandboxConfig `json:"draft,omitempty"`
}

func (a *App) sandboxRPC(ctx context.Context, req ipc.Request) (any, error) {
	switch req.Method {
	case "sandbox.config.get":
		var p SandboxConfigGetParams
		if len(req.Params) > 0 {
			if v, err := params[SandboxConfigGetParams](req); err == nil {
				p = v
			}
		}
		return a.sandboxCapabilities(p.Draft), nil
	case "sandbox.config.save":
		p, err := params[domain.SandboxConfig](req)
		if err != nil {
			return nil, err
		}
		return a.saveSandboxConfig(ctx, p)
	case "sandbox.test":
		p, err := params[domain.SandboxConfig](req)
		if err != nil {
			return nil, err
		}
		return a.testSandbox(ctx, p), nil
	}
	return nil, fmt.Errorf("%w: unknown method %s", domain.ErrInvalid, req.Method)
}
