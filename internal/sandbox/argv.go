package sandbox

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"

	"kephal/internal/domain"
)

// Command is a process launch (argv + cwd + environment).
type Command struct {
	Path string
	Args []string
	Dir  string
	Env  []string // full child environment; nil means inherit os.Environ()
}

// LandlockHelperMode is the hidden Kephal CLI mode that applies a Landlock
// ruleset to itself and then execs the target command.
const LandlockHelperMode = "sandbox-landlock"

// Environment a sandboxed child sees: BackendEnv names the backend, SignatureEnv
// fingerprints the policy so a reused process can tell its jail changed.
const (
	BackendEnv   = "KEPHAL_SANDBOX"
	SignatureEnv = "KEPHAL_SANDBOX_SIG"
)

// containerEnvSkip are host variables that must not leak into an OCI container.
var containerEnvSkip = []string{"PATH", "HOSTNAME", "TERM_PROGRAM", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "DISPLAY", "WAYLAND_DISPLAY", "LD_LIBRARY_PATH", "LD_PRELOAD"}

// Wrap returns cmd re-targeted to run inside the sandbox described by p.
// A nil policy returns cmd unchanged.
func (p *Policy) Wrap(cmd Command) (Command, error) {
	if p == nil {
		return cmd, nil
	}
	env := cmd.Env
	if env == nil {
		env = os.Environ()
	}
	env = p.applyEnv(env)
	prefix, err := p.Prefix(EnvNames(env))
	if err != nil {
		return cmd, err
	}
	out := Command{Path: p.Exe, Dir: cmd.Dir, Env: env}
	out.Args = append(append(slices.Clone(prefix[1:]), cmd.Path), cmd.Args...)
	if out.Dir == "" || !existsDir(out.Dir) {
		out.Dir = p.Cwd
	}
	return out, nil
}

// EnvOverrides returns the variables the sandbox sets for the child (KEPHAL_SANDBOX,
// TMPDIR, container PATH, ...). Terminal launches export these in their script.
func (p *Policy) EnvOverrides(hostEnv []string) []domain.EnvVar {
	if p == nil {
		return nil
	}
	out := append([]domain.EnvVar{{Key: BackendEnv, Value: p.Backend}}, p.SetEnv...)
	if p.Backend != domain.SandboxLandlock && p.Backend != domain.SandboxSandboxExec {
		// /tmp is private; a host TMPDIR (e.g. /run/user/...) would not exist inside.
		out = append(out, domain.EnvVar{Key: "TMPDIR", Value: "/tmp"})
	}
	if domain.SandboxIsContainer(p.Backend) {
		path := envValue(hostEnv, "PATH")
		std := "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
		if path != "" {
			path += ":" + std
		} else {
			path = std
		}
		out = append(out, domain.EnvVar{Key: "PATH", Value: path}, domain.EnvVar{Key: "HOME", Value: p.Home})
	}
	return out
}

func (p *Policy) applyEnv(env []string) []string {
	out := slices.Clone(env)
	for _, kv := range p.EnvOverrides(env) {
		out = setEnv(out, kv.Key, kv.Value)
	}
	return out
}

// Prefix returns the wrapper argv (prefix[0] is the backend executable) that is
// followed by the target program and its arguments. envNames lists variables to
// forward by name for backends that do not inherit the caller's environment.
func (p *Policy) Prefix(envNames []string) ([]string, error) {
	if p == nil {
		return nil, nil
	}
	if p.Err != "" {
		return nil, fmt.Errorf("sandbox (%s): %s", domain.SandboxBackendLabel(p.Backend), p.Err)
	}
	switch p.Backend {
	case domain.SandboxBwrap:
		return p.bwrapArgs(), nil
	case domain.SandboxFirejail:
		return p.firejailArgs(), nil
	case domain.SandboxSystemdRun:
		return p.systemdRunArgs(envNames), nil
	case domain.SandboxNsjail:
		return p.nsjailArgs(), nil
	case domain.SandboxPodman, domain.SandboxDocker:
		return p.containerArgs(envNames), nil
	case domain.SandboxSandboxExec:
		return []string{p.Exe, "-p", p.SeatbeltProfile()}, nil
	case domain.SandboxLandlock:
		return p.landlockArgs(), nil
	default:
		return nil, fmt.Errorf("sandbox backend %q is not supported for launching agents yet", p.Backend)
	}
}

// Signature identifies the sandbox shape for warm-process reuse decisions.
func (p *Policy) Signature() string {
	if p == nil {
		return ""
	}
	pre, _ := p.Prefix(nil)
	return domain.Digest([]byte(strings.Join(pre, "\x00")))
}

// gpuDevices lists host GPU device nodes worth passing through.
var gpuDevicesFn = func() []string {
	var out []string
	if existsDir("/dev/dri") {
		out = append(out, "/dev/dri")
	}
	if m, _ := filepath.Glob("/dev/nvidia*"); len(m) > 0 {
		out = append(out, m...)
	}
	return out
}

func (p *Policy) bwrapArgs() []string {
	a := []string{p.Exe, "--die-with-parent", "--unshare-pid", "--unshare-ipc", "--unshare-uts", "--unshare-cgroup-try"}
	if !p.Interactive {
		// No controlling TTY to protect; a new session also blocks TIOCSTI escapes.
		a = append(a, "--new-session")
	}
	if !p.Network {
		a = append(a, "--unshare-net")
	}
	a = append(a,
		"--ro-bind", "/", "/",
		"--dev", "/dev",
		"--proc", "/proc",
		"--tmpfs", "/tmp",
		"--tmpfs", "/var/tmp",
		"--tmpfs", "/run/user",
	)
	if p.Home != "" && p.Home != "/" {
		a = append(a, "--tmpfs", p.Home)
	}
	if p.GPU {
		for _, d := range gpuDevicesFn() {
			a = append(a, "--dev-bind-try", d, d)
		}
	}
	for _, m := range p.Mounts {
		switch m.Access {
		case domain.SandboxAccessRW:
			a = append(a, "--bind-try", m.Path, m.Path)
		case domain.SandboxAccessRO:
			a = append(a, "--ro-bind-try", m.Path, m.Path)
		case domain.SandboxAccessDeny:
			if m.Dir {
				a = append(a, "--perms", "0000", "--tmpfs", m.Path, "--remount-ro", m.Path)
			} else {
				a = append(a, "--ro-bind", "/dev/null", m.Path)
			}
		}
	}
	if p.Cwd != "" {
		a = append(a, "--chdir", p.Cwd)
	}
	return append(a, "--")
}

func (p *Policy) firejailArgs() []string {
	a := []string{p.Exe, "--noprofile", "--quiet", "--deterministic-exit-code", "--nonewprivs", "--caps.drop=all", "--seccomp", "--noroot"}
	if !p.Network {
		a = append(a, "--net=none")
	}
	if !p.GPU {
		a = append(a, "--no3d")
	}
	// Whitelisting anything under $HOME turns home into a tmpfs holding only the
	// whitelisted entries; whitelist the home dir marker so home is always private.
	needTmpWhitelist := false
	for _, m := range p.Mounts {
		if within(m.Path, "/tmp") && m.Access != domain.SandboxAccessDeny {
			needTmpWhitelist = true
		}
	}
	if !needTmpWhitelist {
		a = append(a, "--private-tmp")
	}
	a = append(a, "--read-only=/")
	homeWhitelisted := false
	for _, m := range p.Mounts {
		switch m.Access {
		case domain.SandboxAccessDeny:
			a = append(a, "--blacklist="+m.Path)
		default:
			if within(m.Path, p.Home) || within(m.Path, "/tmp") {
				a = append(a, "--whitelist="+m.Path)
				if within(m.Path, p.Home) {
					homeWhitelisted = true
				}
			}
			if m.Access == domain.SandboxAccessRW {
				a = append(a, "--read-write="+m.Path)
			} else if within(m.Path, p.Home) {
				a = append(a, "--read-only="+m.Path)
			}
		}
	}
	if !homeWhitelisted && p.Home != "" {
		a = append(a, "--private")
	}
	return append(a, "--")
}

// unitQuote quotes a path for a space-separated systemd path-list property.
func unitQuote(p string) string {
	if strings.ContainsAny(p, " \t\"\\") {
		return strconv.Quote(p)
	}
	return p
}

func (p *Policy) systemdRunArgs(envNames []string) []string {
	a := []string{p.Exe, "--user", "--quiet", "--collect", "--wait", "--same-dir"}
	if p.Interactive {
		a = append(a, "--pty")
	} else {
		a = append(a, "--pipe")
	}
	a = append(a,
		"-p", "PrivateUsers=yes",
		"-p", "NoNewPrivileges=yes",
		"-p", "ProtectSystem=strict",
		"-p", "ProtectHome=tmpfs",
		"-p", "PrivateTmp=yes",
		"-p", "ProtectKernelTunables=yes",
		"-p", "ProtectControlGroups=yes",
		"-p", "RestrictSUIDSGID=yes",
	)
	if !p.Network {
		a = append(a, "-p", "PrivateNetwork=yes")
	}
	if !p.GPU {
		a = append(a, "-p", "PrivateDevices=yes")
	}
	for _, m := range p.Mounts {
		q := unitQuote(m.Path)
		switch m.Access {
		case domain.SandboxAccessRW:
			a = append(a, "-p", "BindPaths=-"+q)
		case domain.SandboxAccessRO:
			a = append(a, "-p", "BindReadOnlyPaths=-"+q)
		case domain.SandboxAccessDeny:
			a = append(a, "-p", "InaccessiblePaths=-"+q)
		}
	}
	for _, n := range envNames {
		a = append(a, "-E", n)
	}
	return append(a, "--")
}

func (p *Policy) nsjailArgs() []string {
	a := []string{p.Exe, "-Mo", "--really_quiet", "--chroot", "/",
		"--time_limit", "0",
		"--rlimit_as", "inf", "--rlimit_cpu", "inf", "--rlimit_fsize", "inf", "--rlimit_nofile", "max", "--rlimit_nproc", "max", "--rlimit_stack", "max",
		"--keep_env", "--forward_signals",
		"-u", strconv.Itoa(p.UID) + ":" + strconv.Itoa(p.UID) + ":1",
		"-g", strconv.Itoa(p.GID) + ":" + strconv.Itoa(p.GID) + ":1",
	}
	if p.Interactive {
		a = append(a, "--skip_setsid")
	}
	if p.Network {
		a = append(a, "--disable_clone_newnet")
	}
	a = append(a, "--tmpfsmount", "/tmp")
	if p.Home != "" {
		a = append(a, "--tmpfsmount", p.Home)
	}
	if p.GPU {
		for _, d := range gpuDevicesFn() {
			a = append(a, "--bindmount", d)
		}
	}
	for _, m := range p.Mounts {
		switch m.Access {
		case domain.SandboxAccessRW:
			a = append(a, "--bindmount", m.Path)
		case domain.SandboxAccessRO:
			a = append(a, "--bindmount_ro", m.Path)
		case domain.SandboxAccessDeny:
			if m.Dir {
				a = append(a, "--mount", "none:"+m.Path+":tmpfs:mode=0000")
			} else {
				a = append(a, "--bindmount_ro", "/dev/null:"+m.Path)
			}
		}
	}
	if p.Cwd != "" {
		a = append(a, "--cwd", p.Cwd)
	}
	return append(a, "--")
}

func (p *Policy) containerArgs(envNames []string) []string {
	podman := p.Backend == domain.SandboxPodman
	a := []string{p.Exe, "run", "--rm", "-i", "--init"}
	if p.Interactive {
		a = append(a, "-t")
	}
	if p.Network {
		a = append(a, "--network=host")
	} else {
		a = append(a, "--network=none")
	}
	if podman {
		a = append(a, "--userns=keep-id")
	} else {
		a = append(a, "--user", strconv.Itoa(p.UID)+":"+strconv.Itoa(p.GID))
	}
	a = append(a, "--security-opt=no-new-privileges", "--cap-drop=all")
	if p.Home != "" {
		if podman {
			a = append(a, "--tmpfs", p.Home+":rw,mode=1777")
		} else {
			a = append(a, "--mount", "type=tmpfs,destination="+p.Home+",tmpfs-mode=1777")
		}
	}
	if existsDir("/nix/store") {
		a = append(a, "-v", "/nix:/nix:ro")
	}
	if p.GPU {
		if !podman {
			a = append(a, "--gpus", "all")
		}
		for _, d := range gpuDevicesFn() {
			a = append(a, "--device", d)
		}
	}
	for _, m := range p.Mounts {
		switch m.Access {
		case domain.SandboxAccessRW:
			a = append(a, "-v", m.Path+":"+m.Path+":rw")
		case domain.SandboxAccessRO:
			a = append(a, "-v", m.Path+":"+m.Path+":ro")
		case domain.SandboxAccessDeny:
			switch {
			case !m.Dir:
				a = append(a, "-v", "/dev/null:"+m.Path+":ro")
			case podman:
				a = append(a, "--tmpfs", m.Path+":rw,mode=000")
			default:
				a = append(a, "--mount", "type=tmpfs,destination="+m.Path+",tmpfs-mode=0000")
			}
		}
	}
	if p.Cwd != "" {
		a = append(a, "-w", p.Cwd)
	}
	names := slices.Clone(envNames)
	sort.Strings(names)
	for _, n := range names {
		if slices.Contains(containerEnvSkip, n) && n != "PATH" {
			continue
		}
		a = append(a, "-e", n)
	}
	return append(a, p.Image)
}

func sbplString(s string) string { return strconv.Quote(s) }

// SeatbeltProfile renders the macOS SBPL profile for p.
func (p *Policy) SeatbeltProfile() string {
	var b strings.Builder
	b.WriteString("(version 1)\n(allow default)\n")
	b.WriteString("(deny file-write*)\n")
	b.WriteString("(allow file-write* (subpath \"/private/tmp\") (subpath \"/private/var/folders\") (subpath \"/dev\"))\n")
	if p.Home != "" {
		fmt.Fprintf(&b, "(deny file-read* (subpath %s))\n", sbplString(p.Home))
	}
	for _, m := range p.Mounts {
		filter := "subpath"
		if !m.Dir {
			filter = "literal"
		}
		switch m.Access {
		case domain.SandboxAccessRO:
			fmt.Fprintf(&b, "(allow file-read* (%s %s))\n", filter, sbplString(m.Path))
		case domain.SandboxAccessRW:
			fmt.Fprintf(&b, "(allow file-read* file-write* (%s %s))\n", filter, sbplString(m.Path))
		}
	}
	for _, m := range p.Mounts {
		if m.Access == domain.SandboxAccessDeny {
			filter := "subpath"
			if !m.Dir {
				filter = "literal"
			}
			fmt.Fprintf(&b, "(deny file-read* file-write* (%s %s))\n", filter, sbplString(m.Path))
		}
	}
	if !p.Network {
		b.WriteString("(deny network*)\n(allow network* (remote unix-socket))\n")
	}
	return strings.TrimRight(b.String(), "\n")
}

func (p *Policy) landlockArgs() []string {
	a := []string{p.Exe, LandlockHelperMode}
	for _, m := range p.Mounts {
		switch m.Access {
		case domain.SandboxAccessRW:
			a = append(a, "--rw", m.Path)
		case domain.SandboxAccessRO:
			a = append(a, "--ro", m.Path)
		}
	}
	if p.Home != "" {
		a = append(a, "--hide", p.Home)
	}
	if !p.Network {
		a = append(a, "--no-net")
	}
	if p.Cwd != "" {
		a = append(a, "--chdir", p.Cwd)
	}
	return append(a, "--")
}

// EnvNames returns the distinct variable names of a KEY=VALUE environment.
func EnvNames(env []string) []string {
	var out []string
	for _, kv := range env {
		k, _, ok := strings.Cut(kv, "=")
		if ok && k != "" && !slices.Contains(out, k) {
			out = append(out, k)
		}
	}
	return out
}

func envValue(env []string, key string) string {
	for i := len(env) - 1; i >= 0; i-- {
		if k, v, ok := strings.Cut(env[i], "="); ok && k == key {
			return v
		}
	}
	return ""
}

func setEnv(env []string, key, val string) []string {
	out := env[:0:0]
	for _, kv := range env {
		if k, _, ok := strings.Cut(kv, "="); ok && k == key {
			continue
		}
		out = append(out, kv)
	}
	return append(out, key+"="+val)
}
