// Package sandbox turns Kephal's isolation semantics (project rw/ro, deny paths,
// private tmp, network, GPU) into a concrete OS-level sandbox launch for every
// supported backend (bubblewrap, firejail, systemd-run, nsjail, Landlock,
// podman, docker, macOS sandbox-exec), and detects which backends the host has.
package sandbox

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"kephal/internal/domain"
	"kephal/internal/platform"
)

// Hooks overridable by tests.
var (
	goos            = runtime.GOOS
	searchDirsFn    = defaultSearchDirs
	nixStoreGlobFn  = func(pattern string) []string { m, _ := filepath.Glob(pattern); return m }
	versionProbeFn  = probeVersion
	usabilityProbe  = probeUsable
	landlockABIFn   = landlockABI
	selfExecutable  = os.Executable
	systemdBootedFn = func() bool {
		st, err := os.Stat("/run/systemd/system")
		return err == nil && st.IsDir()
	}
	userManagerFn = func() bool {
		rd := os.Getenv("XDG_RUNTIME_DIR")
		if rd == "" {
			rd = filepath.Join("/run/user", strconv.Itoa(os.Getuid()))
		}
		_, err := os.Stat(filepath.Join(rd, "systemd", "private"))
		return err == nil
	}
)

// defaultSearchDirs returns extra directories probed after PATH so binaries
// installed through Nix profiles (often absent from a GUI app's PATH) and
// setuid wrappers are found the same way other executables are.
func defaultSearchDirs() []string {
	dirs := append([]string(nil), platform.FreshPathDirs()...)
	home, _ := os.UserHomeDir()
	user := os.Getenv("USER")
	if home != "" {
		dirs = append(dirs,
			filepath.Join(home, ".nix-profile", "bin"),
			filepath.Join(home, ".local", "state", "nix", "profile", "bin"),
		)
	}
	if user != "" {
		dirs = append(dirs, filepath.Join("/etc/profiles/per-user", user, "bin"))
	}
	dirs = append(dirs,
		"/run/wrappers/bin",
		"/run/current-system/sw/bin",
		"/nix/var/nix/profiles/default/bin",
		"/usr/local/bin", "/usr/bin", "/bin", "/usr/local/sbin", "/usr/sbin", "/sbin",
		"/opt/homebrew/bin",
	)
	return dirs
}

// FindBinary resolves the first existing executable among names. Absolute names
// are checked directly; bare names are looked up in PATH and then the extra
// search directories (Nix profiles, /run/wrappers, sbin dirs).
func FindBinary(names ...string) string {
	dirs := searchDirsFn()
	for _, n := range names {
		n = strings.TrimSpace(n)
		if n == "" {
			continue
		}
		if filepath.IsAbs(n) {
			if isExecutable(n) {
				return n
			}
			continue
		}
		if p, err := exec.LookPath(n); err == nil {
			if abs, aerr := filepath.Abs(p); aerr == nil {
				return abs
			}
			return p
		}
		for _, d := range dirs {
			c := filepath.Join(d, n)
			if isExecutable(c) {
				return c
			}
		}
	}
	return ""
}

func isExecutable(p string) bool {
	st, err := os.Stat(p)
	if err != nil || st.IsDir() {
		return false
	}
	if goos == "windows" {
		return true
	}
	return st.Mode()&0o111 != 0
}

// findNixStoreBinary picks the newest /nix/store/*-<pkg>-<ver>/bin/<bin>.
func findNixStoreBinary(pkg, bin string) string {
	matches := nixStoreGlobFn(filepath.Join("/nix/store", "*-"+pkg+"-*", "bin", bin))
	var ok []string
	for _, m := range matches {
		if isExecutable(m) {
			ok = append(ok, m)
		}
	}
	if len(ok) == 0 {
		return ""
	}
	ver := func(p string) []int {
		base := filepath.Base(filepath.Dir(filepath.Dir(p)))
		i := strings.LastIndex(base, pkg+"-")
		if i < 0 {
			return nil
		}
		var out []int
		for _, part := range strings.Split(base[i+len(pkg)+1:], ".") {
			n, err := strconv.Atoi(part)
			if err != nil {
				break
			}
			out = append(out, n)
		}
		return out
	}
	sort.SliceStable(ok, func(i, j int) bool {
		a, b := ver(ok[i]), ver(ok[j])
		for k := 0; k < len(a) && k < len(b); k++ {
			if a[k] != b[k] {
				return a[k] > b[k]
			}
		}
		return len(a) > len(b)
	})
	return ok[0]
}

func probeVersion(path string, args ...string) string {
	if path == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.WaitDelay = time.Second
	platform.Hide(cmd)
	out, _ := cmd.CombinedOutput()
	line := strings.TrimSpace(strings.SplitN(strings.TrimSpace(string(out)), "\n", 2)[0])
	if len(line) > 80 {
		line = line[:80]
	}
	return line
}

// probeUsable runs a trivial command through a namespace backend to catch hosts
// where unprivileged user namespaces are disabled.
func probeUsable(id, path string) (bool, string) {
	var args []string
	switch id {
	case domain.SandboxBwrap:
		args = []string{"--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--unshare-pid", "--die-with-parent", "--", "/bin/sh", "-c", "exit 0"}
	default:
		return true, ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.WaitDelay = time.Second
	platform.Hide(cmd)
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		if len(msg) > 160 {
			msg = msg[:160]
		}
		return false, msg
	}
	return true, ""
}

// ResolveBackendPath returns the executable used for backend id (honoring an
// explicit settings override).
func ResolveBackendPath(id string, cfg domain.SandboxConfig) string {
	if p := strings.TrimSpace(cfg.Paths[id]); p != "" {
		if isExecutable(p) {
			return p
		}
		return FindBinary(p)
	}
	switch id {
	case domain.SandboxBwrap:
		if p := FindBinary("bwrap"); p != "" {
			return p
		}
		return findNixStoreBinary("bubblewrap", "bwrap")
	case domain.SandboxFirejail:
		return FindBinary("firejail")
	case domain.SandboxSystemdRun:
		return FindBinary("systemd-run")
	case domain.SandboxNsjail:
		return FindBinary("nsjail")
	case domain.SandboxPodman:
		return FindBinary("podman")
	case domain.SandboxDocker:
		return FindBinary("docker")
	case domain.SandboxSandboxExec:
		return FindBinary("/usr/bin/sandbox-exec", "sandbox-exec")
	case domain.SandboxLandlock:
		if p, err := selfExecutable(); err == nil {
			return p
		}
	case domain.SandboxWindowsSandbox:
		root := os.Getenv("SystemRoot")
		if root == "" {
			root = `C:\Windows`
		}
		return FindBinary(filepath.Join(root, "System32", "WindowsSandbox.exe"), "WindowsSandbox.exe")
	case domain.SandboxWSL:
		return FindBinary("wsl.exe")
	}
	return ""
}

type backendMeta struct {
	id, name, nameZH, desc, descZH, kind string
	versionArgs                          []string
	implemented                          bool
}

var linuxBackends = []backendMeta{
	{domain.SandboxBwrap, "bubblewrap (bwrap)", "bubblewrap (bwrap)", "Unprivileged namespaces: read-only system, hidden home, private /tmp, per-path binds. Recommended on Linux.", "非特权命名空间：只读系统、隐藏主目录、私有 /tmp、按路径挂载。Linux 推荐。", "namespace", []string{"--version"}, true},
	{domain.SandboxFirejail, "Firejail", "Firejail", "SUID namespace sandbox with seccomp; whitelist/blacklist model.", "SUID 命名空间沙箱 + seccomp，白名单/黑名单模型。", "namespace", []string{"--version"}, true},
	{domain.SandboxSystemdRun, "systemd-run (user)", "systemd-run（用户实例）", "Transient user service with ProtectSystem/ProtectHome/PrivateTmp properties.", "以用户级临时服务运行，启用 ProtectSystem/ProtectHome/PrivateTmp 等属性。", "namespace", []string{"--version"}, true},
	{domain.SandboxNsjail, "nsjail", "nsjail", "Google's namespace + rlimit jail in one-shot mode.", "Google 的命名空间 + 资源限制沙箱（单次执行模式）。", "namespace", nil, true},
	{domain.SandboxLandlock, "Landlock (built-in)", "Landlock（内置）", "Kernel LSM applied in-process by Kephal's helper: no extra install, no mount tricks; cannot hide paths inside allowed trees.", "由 Kephal 内置助手在进程内启用的内核 LSM：免安装；无法在已授权目录内部隐藏子路径。", "lsm", nil, true},
	{domain.SandboxPodman, "Podman", "Podman", "Rootless OCI container (keep-id). Agents must be runnable inside the image.", "无根 OCI 容器（keep-id）。Agent 必须能在镜像内运行。", "container", []string{"--version"}, true},
	{domain.SandboxDocker, "Docker", "Docker", "OCI container via the Docker daemon. Agents must be runnable inside the image.", "通过 Docker 守护进程的 OCI 容器。Agent 必须能在镜像内运行。", "container", []string{"--version"}, true},
}

var darwinBackends = []backendMeta{
	{domain.SandboxSandboxExec, "Seatbelt (sandbox-exec)", "Seatbelt（sandbox-exec）", "macOS kernel sandbox profiles (SBPL). Deprecated by Apple but still shipped.", "macOS 内核沙箱配置（SBPL）。Apple 已标记弃用但系统仍自带。", "lsm", nil, true},
	{domain.SandboxPodman, "Podman", "Podman", "OCI container inside the Podman machine VM.", "运行在 Podman machine 虚拟机中的 OCI 容器。", "container", []string{"--version"}, true},
	{domain.SandboxDocker, "Docker", "Docker", "OCI container via Docker Desktop.", "通过 Docker Desktop 的 OCI 容器。", "container", []string{"--version"}, true},
}

var windowsBackends = []backendMeta{
	{domain.SandboxWindowsSandbox, "Windows Sandbox", "Windows Sandbox", "Disposable Hyper-V desktop. Detection only — launching agents in it is not supported yet.", "一次性 Hyper-V 桌面。目前仅检测，尚不支持在其中启动 Agent。", "vm", nil, false},
	{domain.SandboxWSL, "WSL", "WSL", "Windows Subsystem for Linux. Detection only — not supported yet.", "Linux 子系统。目前仅检测，尚不支持。", "vm", nil, false},
	{domain.SandboxDocker, "Docker", "Docker", "Docker Desktop. Detection only on Windows — not supported yet.", "Docker Desktop。Windows 上目前仅检测，尚不支持。", "container", []string{"--version"}, false},
}

// Detect probes the host and returns picker rows in display order. "None" is
// always first and always available.
func Detect(cfg domain.SandboxConfig) []domain.SandboxBackendOption {
	cfg = domain.NormalizeSandboxConfig(cfg)
	out := []domain.SandboxBackendOption{{
		ID: domain.SandboxNone, Name: "None (host)", NameZH: "不隔离（宿主机）",
		Desc:        "Agents run directly on the host with your full user rights (configuration isolation only).",
		DescZH:      "Agent 直接以你的完整用户权限在宿主机运行（仅配置隔离）。",
		Kind:        "none",
		Available:   true,
		Implemented: true,
	}}
	var metas []backendMeta
	switch goos {
	case "linux":
		metas = linuxBackends
	case "darwin":
		metas = darwinBackends
	case "windows":
		metas = windowsBackends
	}
	for _, m := range metas {
		opt := domain.SandboxBackendOption{
			ID: m.id, Name: m.name, NameZH: m.nameZH, Desc: m.desc, DescZH: m.descZH,
			Kind: m.kind, Implemented: m.implemented,
		}
		opt.Path = ResolveBackendPath(m.id, cfg)
		opt.Available = opt.Path != ""
		if !opt.Available {
			opt.Reason, opt.ReasonZH = "Not installed", "未安装"
		}
		switch m.id {
		case domain.SandboxLandlock:
			abi := landlockABIFn()
			opt.Available = abi > 0 && opt.Path != ""
			if abi > 0 {
				opt.Version = "ABI v" + strconv.Itoa(abi)
				opt.Reason, opt.ReasonZH = "", ""
			} else {
				opt.Reason, opt.ReasonZH = "Kernel has no Landlock support (needs Linux 5.13+ with lsm=landlock)", "内核未启用 Landlock（需 Linux 5.13+ 且 lsm 包含 landlock）"
			}
		case domain.SandboxSystemdRun:
			if opt.Available && !systemdBootedFn() {
				opt.Available = false
				opt.Reason, opt.ReasonZH = "Found, but systemd is not the init system", "已找到，但系统并非由 systemd 引导"
			} else if opt.Available && !userManagerFn() {
				opt.Available = false
				opt.Reason, opt.ReasonZH = "Found, but no systemd user manager is running", "已找到，但 systemd 用户实例未运行"
			}
		case domain.SandboxBwrap:
			if opt.Available {
				if ok, why := usabilityProbe(m.id, opt.Path); !ok {
					opt.Available = false
					opt.Reason = "Found, but unusable: " + why
					opt.ReasonZH = "已找到，但无法使用：" + why
				}
			}
		}
		if opt.Available && len(m.versionArgs) > 0 {
			opt.Version = versionProbeFn(opt.Path, m.versionArgs...)
		}
		if opt.Available && !m.implemented {
			opt.Reason, opt.ReasonZH = "Detected; not supported yet", "已检测到，暂不支持"
		}
		out = append(out, opt)
	}
	return out
}

// BackendOption finds id in opts.
func BackendOption(opts []domain.SandboxBackendOption, id string) (domain.SandboxBackendOption, bool) {
	for _, o := range opts {
		if o.ID == id {
			return o, true
		}
	}
	return domain.SandboxBackendOption{}, false
}

// StaticOptions returns the picker rows for this OS without probing anything.
func StaticOptions() []domain.SandboxBackendOption {
	out := []domain.SandboxBackendOption{{ID: domain.SandboxNone, Name: "None (host)", NameZH: "不隔离（宿主机）", Kind: "none", Available: true, Implemented: true}}
	var metas []backendMeta
	switch goos {
	case "linux":
		metas = linuxBackends
	case "darwin":
		metas = darwinBackends
	case "windows":
		metas = windowsBackends
	}
	for _, m := range metas {
		out = append(out, domain.SandboxBackendOption{ID: m.id, Name: m.name, NameZH: m.nameZH, Desc: m.desc, DescZH: m.descZH, Kind: m.kind, Implemented: m.implemented})
	}
	return out
}
