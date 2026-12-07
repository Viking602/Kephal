package sandbox

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"

	"kephal/internal/domain"
)

// Mount is one path exposed (or hidden) inside the sandbox on top of the base
// layout (read-only system, empty home, private /tmp).
type Mount struct {
	Path   string // absolute host path, mounted at the same path inside
	Access string // ro | rw | deny
	Dir    bool   // path is a directory (deny of a dir -> empty inaccessible tmpfs)
	Why    string // short reason for the policy preview
}

// Policy is a fully resolved, backend-specific sandbox launch description.
type Policy struct {
	Backend     string
	Exe         string // backend executable (bwrap, podman, ...) or Kephal itself for Landlock
	Cwd         string
	Home        string
	Mounts      []Mount
	Network     bool
	GPU         bool
	Interactive bool   // stdin/stdout are a PTY (terminal tabs)
	Image       string // container backends only
	UID, GID    int
	SetEnv      []domain.EnvVar
	Notes       []string // caveats (e.g. deny not enforceable by this backend)
	// Err marks a policy that could not be resolved (backend missing, unsupported
	// OS). Launching through it fails closed with this message.
	Err string
}

// Failed returns a policy that refuses every launch with msg.
func Failed(backend, msg string) *Policy {
	return &Policy{Backend: domain.NormalizeSandboxBackend(backend), Err: msg}
}

// Input describes one launch in Kephal's terms; BuildPolicy maps it onto mounts.
type Input struct {
	Backend     string
	BackendPath string

	Project       string // project/worktree root
	ProjectAccess string // rw | ro
	Cwd           string
	Home          string
	DataDir       string

	Executables  []string        // agent CLI, kephal binary (MCP bridge / hook shim)
	PathDirs     []string        // PATH entries; those under $HOME are exposed read-only
	ProfileEnv   []domain.EnvVar // materialized runtime profile env (CLAUDE_CONFIG_DIR, CODEX_HOME, ...)
	ProfileDirs  []string        // extra profile dirs (writable)
	NodeMounts   []domain.SandboxBind
	ExtraBinds   []domain.SandboxBind
	WritableDirs []string // DAG run dir, IPC socket dir, ...
	ReadDirs     []string
	SSHAuthSock  string // exposed when non-empty

	Network     bool
	GPU         bool
	Interactive bool
	Image       string
}

// credentialNames are files an agent CLI rewrites in place when refreshing tokens.
var credentialNames = []string{".credentials.json", "auth.json", "mcp-auth.json", "oauth_creds.json", "credentials.json"}

// BuildPolicy resolves in into a Policy. It never touches the filesystem other
// than stat/readlink to classify paths.
func BuildPolicy(in Input) (*Policy, error) {
	backend := domain.NormalizeSandboxBackend(in.Backend)
	if backend == domain.SandboxNone {
		return nil, nil
	}
	if strings.TrimSpace(in.BackendPath) == "" {
		return nil, fmt.Errorf("sandbox backend %s is not installed", domain.SandboxBackendLabel(backend))
	}
	home := strings.TrimSpace(in.Home)
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	p := &Policy{
		Backend:     backend,
		Exe:         in.BackendPath,
		Cwd:         firstNonEmpty(in.Cwd, in.Project),
		Home:        filepath.Clean(home),
		Network:     in.Network,
		GPU:         in.GPU,
		Interactive: in.Interactive,
		Image:       strings.TrimSpace(in.Image),
		UID:         os.Getuid(),
		GID:         os.Getgid(),
	}
	if domain.SandboxIsContainer(backend) && p.Image == "" {
		p.Image = domain.DefaultSandboxImage
	}
	ms := &mountSet{}

	// Tool installs that live under $HOME (native claude, npm-global, nvm, cargo...).
	for _, exe := range in.Executables {
		for _, root := range toolRoots(exe, p.Home) {
			ms.add(root, domain.SandboxAccessRO, true, "agent binary")
		}
	}
	for _, d := range in.PathDirs {
		d = filepath.Clean(strings.TrimSpace(d))
		if d != "" && filepath.IsAbs(d) && within(d, p.Home) && d != p.Home && existsDir(d) {
			ms.add(d, domain.SandboxAccessRO, true, "PATH")
		}
	}

	// Kephal data: only the parts an agent run needs.
	if dd := strings.TrimSpace(in.DataDir); dd != "" {
		dd = filepath.Clean(dd)
		for _, sub := range []struct{ name, access, why string }{
			{"runtime-profiles", domain.SandboxAccessRW, "isolated runtime profiles"},
			{"plugin-data", domain.SandboxAccessRW, "hook shim plugin data"},
			{"extensions", domain.SandboxAccessRO, "skills & plugins"},
			{"nodes", domain.SandboxAccessRO, "DAG node plugins"},
			{"tern", domain.SandboxAccessRO, "CLI task contracts"},
			{"attachments", domain.SandboxAccessRO, "chat attachments"},
		} {
			full := filepath.Join(dd, sub.name)
			if existsDir(full) {
				ms.add(full, sub.access, true, sub.why)
			}
		}
	}
	var profileDirs []string
	for _, kv := range in.ProfileEnv {
		v := strings.TrimSpace(kv.Value)
		if v == "" || !filepath.IsAbs(v) || strings.ContainsRune(v, os.PathListSeparator) {
			continue
		}
		v = filepath.Clean(v)
		if existsDir(v) {
			profileDirs = append(profileDirs, v)
		}
	}
	profileDirs = append(profileDirs, in.ProfileDirs...)
	for _, d := range profileDirs {
		ms.add(d, domain.SandboxAccessRW, true, "runtime profile")
		for _, t := range linkTargets(d, 3) {
			acc := domain.SandboxAccessRO
			why := "profile link"
			if slices.Contains(credentialNames, filepath.Base(t)) {
				acc, why = domain.SandboxAccessRW, "agent credentials"
			}
			ms.add(t, acc, existsDir(t), why)
		}
	}

	// Project / worktree.
	proj := filepath.Clean(firstNonEmpty(in.Project, in.Cwd))
	projAccess := domain.NormalizeSandboxAccess(in.ProjectAccess)
	if in.ProjectAccess == "" {
		projAccess = domain.SandboxAccessRW
	}
	if proj != "" && proj != "." {
		ms.add(proj, projAccess, true, "project")
		if gd := gitCommonDir(proj); gd != "" && !within(gd, proj) {
			ms.add(gd, projAccess, true, "git common dir")
		}
		for _, m := range in.NodeMounts {
			path := strings.TrimSpace(m.Path)
			if path == "" {
				continue
			}
			if !filepath.IsAbs(path) {
				path = filepath.Join(proj, path)
			}
			path = filepath.Clean(path)
			if path == proj && domain.NormalizeSandboxAccess(m.Access) != domain.SandboxAccessDeny {
				ms.add(path, domain.NormalizeSandboxAccess(m.Access), true, "node mount")
				continue
			}
			ms.add(path, domain.NormalizeSandboxAccess(m.Access), existsDir(path), "node mount")
		}
	}
	for _, d := range in.WritableDirs {
		if d = strings.TrimSpace(d); d != "" {
			ms.add(filepath.Clean(d), domain.SandboxAccessRW, true, "kephal runtime")
		}
	}
	for _, d := range in.ReadDirs {
		if d = strings.TrimSpace(d); d != "" {
			ms.add(filepath.Clean(d), domain.SandboxAccessRO, existsDir(d), "kephal runtime")
		}
	}
	if s := strings.TrimSpace(in.SSHAuthSock); s != "" {
		ms.add(filepath.Clean(s), domain.SandboxAccessRW, false, "ssh-agent socket")
	}
	for _, b := range in.ExtraBinds {
		path := strings.TrimSpace(b.Path)
		if strings.HasPrefix(path, "~/") {
			path = filepath.Join(p.Home, path[2:])
		}
		if path == "" || !filepath.IsAbs(path) {
			continue
		}
		ms.add(filepath.Clean(path), domain.NormalizeSandboxAccess(b.Access), existsDir(path), "settings")
	}

	p.Mounts = ms.sorted()
	// Deny entries that do not exist cannot be masked (bind sources must exist);
	// drop them so every backend sees the same list, and note it.
	kept := p.Mounts[:0]
	for _, m := range p.Mounts {
		if m.Access == domain.SandboxAccessDeny {
			if _, err := os.Lstat(m.Path); err != nil {
				p.Notes = append(p.Notes, "deny path does not exist yet, not masked: "+m.Path)
				continue
			}
		}
		kept = append(kept, m)
	}
	p.Mounts = kept
	if backend == domain.SandboxLandlock {
		for _, m := range p.Mounts {
			if m.Access == domain.SandboxAccessDeny {
				p.Notes = append(p.Notes, "Landlock cannot hide a path inside an allowed tree: "+m.Path)
			}
		}
	}
	return p, nil
}

// DenyEnforced reports whether every deny mount in p is enforced by its backend.
func (p *Policy) DenyEnforced() bool {
	if p == nil {
		return false
	}
	if p.Backend != domain.SandboxLandlock {
		return true
	}
	for _, m := range p.Mounts {
		if m.Access == domain.SandboxAccessDeny {
			return false
		}
	}
	return true
}

type mountSet struct{ items []Mount }

func (s *mountSet) add(path, access string, dir bool, why string) {
	if path == "" || path == "/" {
		return
	}
	for i := range s.items {
		if s.items[i].Path == path {
			// Deny always wins; otherwise the later, more specific source wins,
			// except a writable bind is never downgraded by an incidental ro one.
			cur := s.items[i].Access
			switch {
			case cur == domain.SandboxAccessDeny:
			case access == domain.SandboxAccessDeny:
				s.items[i] = Mount{Path: path, Access: access, Dir: dir, Why: why}
			case cur == domain.SandboxAccessRW && access == domain.SandboxAccessRO && why != "node mount" && why != "project":
			default:
				s.items[i] = Mount{Path: path, Access: access, Dir: dir || s.items[i].Dir, Why: why}
			}
			return
		}
	}
	s.items = append(s.items, Mount{Path: path, Access: access, Dir: dir, Why: why})
}

// sorted orders mounts parent-before-child (stable), as every mount-based backend
// requires.
func (s *mountSet) sorted() []Mount {
	out := slices.Clone(s.items)
	sort.SliceStable(out, func(i, j int) bool { return depth(out[i].Path) < depth(out[j].Path) })
	return out
}

func depth(p string) int { return strings.Count(filepath.Clean(p), string(filepath.Separator)) }

func within(p, root string) bool {
	if root == "" {
		return false
	}
	p, root = filepath.Clean(p), filepath.Clean(root)
	return p == root || strings.HasPrefix(p, root+string(filepath.Separator))
}

func existsDir(p string) bool {
	st, err := os.Stat(p)
	return err == nil && st.IsDir()
}

func firstNonEmpty(v ...string) string {
	for _, s := range v {
		if strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	return ""
}

// toolRoots returns the directories that must be visible for exe to run when it
// lives under home: the symlink's directory and the resolved install root (the
// npm package dir for node_modules scripts, else the binary's directory).
func toolRoots(exe, home string) []string {
	exe = strings.TrimSpace(exe)
	if exe == "" || !filepath.IsAbs(exe) {
		return nil
	}
	var out []string
	if within(exe, home) {
		out = append(out, filepath.Dir(exe))
	}
	real, err := filepath.EvalSymlinks(exe)
	if err != nil || !within(real, home) {
		return out
	}
	root := filepath.Dir(real)
	if i := strings.LastIndex(real, string(filepath.Separator)+"node_modules"+string(filepath.Separator)); i >= 0 {
		rest := real[i+len("/node_modules/"):]
		parts := strings.Split(rest, string(filepath.Separator))
		n := 1
		if strings.HasPrefix(parts[0], "@") && len(parts) > 1 {
			n = 2
		}
		root = filepath.Join(real[:i+len("/node_modules")], filepath.Join(parts[:n]...))
	}
	if root != filepath.Dir(exe) && root != home {
		out = append(out, root)
	}
	return out
}

// linkTargets walks dir (bounded depth) and returns absolute symlink targets that
// point outside dir (credential files, linked skills, ...).
func linkTargets(dir string, maxDepth int) []string {
	var out []string
	base := depth(dir)
	_ = filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() && depth(path)-base >= maxDepth {
			return filepath.SkipDir
		}
		if d.Type()&os.ModeSymlink == 0 {
			return nil
		}
		t, err := filepath.EvalSymlinks(path)
		if err != nil || within(t, dir) {
			return nil
		}
		if !slices.Contains(out, t) {
			out = append(out, t)
		}
		return nil
	})
	return out
}

// gitCommonDir returns the shared .git directory of a linked worktree (the
// `gitdir:` file points into <repo>/.git/worktrees/<name>), else "".
func gitCommonDir(proj string) string {
	b, err := os.ReadFile(filepath.Join(proj, ".git"))
	if err != nil {
		return ""
	}
	line := strings.TrimSpace(string(b))
	gd, ok := strings.CutPrefix(line, "gitdir:")
	if !ok {
		return ""
	}
	gd = strings.TrimSpace(gd)
	if !filepath.IsAbs(gd) {
		gd = filepath.Join(proj, gd)
	}
	gd = filepath.Clean(gd)
	if c, err := os.ReadFile(filepath.Join(gd, "commondir")); err == nil {
		cd := strings.TrimSpace(string(c))
		if !filepath.IsAbs(cd) {
			cd = filepath.Join(gd, cd)
		}
		return filepath.Clean(cd)
	}
	return gd
}

// Summary renders a human-readable policy preview.
func (p *Policy) Summary() string {
	if p == nil {
		return "No sandbox: processes run on the host with your full user rights."
	}
	if p.Err != "" {
		return "sandbox unavailable — launches will fail: " + p.Err
	}
	var b strings.Builder
	fmt.Fprintf(&b, "backend   %s (%s)\n", domain.SandboxBackendLabel(p.Backend), p.Exe)
	if p.Backend == domain.SandboxLandlock {
		b.WriteString("system    read-only (Landlock); $HOME and other users' homes not readable\n")
	} else {
		b.WriteString("system    read-only; /tmp private; $HOME empty except the binds below\n")
	}
	if p.Image != "" {
		fmt.Fprintf(&b, "image     %s\n", p.Image)
	}
	net := "on"
	if !p.Network {
		net = "off"
	}
	gpu := "off"
	if p.GPU {
		gpu = "passthrough"
	}
	fmt.Fprintf(&b, "network   %s\ngpu       %s\n", net, gpu)
	for _, m := range p.Mounts {
		fmt.Fprintf(&b, "%-4s      %s  · %s\n", m.Access, m.Path, m.Why)
	}
	for _, n := range p.Notes {
		fmt.Fprintf(&b, "note      %s\n", n)
	}
	return strings.TrimRight(b.String(), "\n")
}
