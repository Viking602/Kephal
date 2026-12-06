package sandbox

import (
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"

	"kephal/internal/domain"
)

func TestMain(m *testing.M) {
	// The Landlock backend re-execs Kephal; in tests the test binary plays Kephal.
	if len(os.Args) > 1 && os.Args[1] == LandlockHelperMode {
		os.Exit(RunLandlockHelper(os.Args[2:], os.Stderr))
	}
	os.Exit(m.Run())
}

func writeExe(t *testing.T, dir, name string) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

func stubDetection(t *testing.T, os string) {
	t.Helper()
	oldGoos, oldDirs, oldGlob, oldVer, oldUse, oldLL, oldSD, oldUM := goos, searchDirsFn, nixStoreGlobFn, versionProbeFn, usabilityProbe, landlockABIFn, systemdBootedFn, userManagerFn
	t.Cleanup(func() {
		goos, searchDirsFn, nixStoreGlobFn, versionProbeFn, usabilityProbe, landlockABIFn, systemdBootedFn, userManagerFn = oldGoos, oldDirs, oldGlob, oldVer, oldUse, oldLL, oldSD, oldUM
	})
	goos = os
	searchDirsFn = func() []string { return nil }
	nixStoreGlobFn = func(string) []string { return nil }
	versionProbeFn = func(p string, _ ...string) string { return filepath.Base(p) + " 1.0" }
	usabilityProbe = func(string, string) (bool, string) { return true, "" }
	landlockABIFn = func() int { return 6 }
	systemdBootedFn = func() bool { return true }
	userManagerFn = func() bool { return true }
}

func TestDetectWithFakePath(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("posix exec bits")
	}
	stubDetection(t, "linux")
	bin := t.TempDir()
	writeExe(t, bin, "bwrap")
	writeExe(t, bin, "podman")
	writeExe(t, bin, "systemd-run")
	t.Setenv("PATH", bin)

	opts := Detect(domain.SandboxConfig{})
	if opts[0].ID != domain.SandboxNone || !opts[0].Available || !opts[0].Selectable() {
		t.Fatalf("first row must be selectable None, got %+v", opts[0])
	}
	want := map[string]bool{
		domain.SandboxBwrap: true, domain.SandboxPodman: true, domain.SandboxSystemdRun: true,
		domain.SandboxFirejail: false, domain.SandboxNsjail: false, domain.SandboxDocker: false,
		domain.SandboxLandlock: true,
	}
	for id, avail := range want {
		o, ok := BackendOption(opts, id)
		if !ok {
			t.Fatalf("missing row %s", id)
		}
		if o.Available != avail {
			t.Errorf("%s available=%v want %v (%+v)", id, o.Available, avail, o)
		}
		if avail && id != domain.SandboxLandlock && o.Path != filepath.Join(bin, id) {
			t.Errorf("%s path=%q", id, o.Path)
		}
		if !avail && o.Reason == "" {
			t.Errorf("%s: unavailable rows must explain why", id)
		}
	}
	if o, _ := BackendOption(opts, domain.SandboxBwrap); o.Version != "bwrap 1.0" {
		t.Errorf("version = %q", o.Version)
	}

	// systemd-run present but systemd is not PID 1 (runit, containers).
	systemdBootedFn = func() bool { return false }
	o, _ := BackendOption(Detect(domain.SandboxConfig{}), domain.SandboxSystemdRun)
	if o.Available || !strings.Contains(o.Reason, "init") {
		t.Fatalf("systemd-run without systemd init must be unavailable, got %+v", o)
	}
	// bwrap present but unusable (userns disabled).
	usabilityProbe = func(string, string) (bool, string) { return false, "No permissions to create new namespace" }
	o, _ = BackendOption(Detect(domain.SandboxConfig{}), domain.SandboxBwrap)
	if o.Available || !strings.Contains(o.Reason, "namespace") {
		t.Fatalf("unusable bwrap must be unavailable, got %+v", o)
	}
}

func TestDetectFindsBwrapInNixStoreAndProfiles(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("posix exec bits")
	}
	stubDetection(t, "linux")
	t.Setenv("PATH", t.TempDir())
	root := t.TempDir()
	old := writeExe(t, filepath.Join(root, "aaa-bubblewrap-0.11.2", "bin"), "bwrap")
	newer := writeExe(t, filepath.Join(root, "zzz-bubblewrap-0.13.1", "bin"), "bwrap")
	nixStoreGlobFn = func(pattern string) []string {
		if !strings.HasSuffix(pattern, "-bubblewrap-*/bin/bwrap") {
			return nil
		}
		return []string{old, newer}
	}
	if got := ResolveBackendPath(domain.SandboxBwrap, domain.SandboxConfig{}); got != newer {
		t.Fatalf("nix store fallback picked %q, want newest %q", got, newer)
	}
	// A Nix profile dir on the search list wins over the store glob.
	prof := t.TempDir()
	viaProfile := writeExe(t, prof, "bwrap")
	searchDirsFn = func() []string { return []string{prof} }
	if got := ResolveBackendPath(domain.SandboxBwrap, domain.SandboxConfig{}); got != viaProfile {
		t.Fatalf("profile lookup = %q want %q", got, viaProfile)
	}
	// Explicit settings override.
	custom := writeExe(t, t.TempDir(), "my-bwrap")
	if got := ResolveBackendPath(domain.SandboxBwrap, domain.SandboxConfig{Paths: map[string]string{"bwrap": custom}}); got != custom {
		t.Fatalf("override = %q", got)
	}
}

func TestDetectOtherOSRows(t *testing.T) {
	stubDetection(t, "darwin")
	t.Setenv("PATH", t.TempDir())
	ids := func(opts []domain.SandboxBackendOption) []string {
		var out []string
		for _, o := range opts {
			out = append(out, o.ID)
		}
		return out
	}
	if got := ids(Detect(domain.SandboxConfig{})); !reflect.DeepEqual(got, []string{"none", "sandbox-exec", "podman", "docker"}) {
		t.Fatalf("darwin rows = %v", got)
	}
	goos = "windows"
	opts := Detect(domain.SandboxConfig{})
	if got := ids(opts); !reflect.DeepEqual(got, []string{"none", "windows-sandbox", "wsl", "docker"}) {
		t.Fatalf("windows rows = %v", got)
	}
	for _, o := range opts[1:] {
		if o.Implemented || o.Selectable() {
			t.Fatalf("windows backends are detection-only, got %+v", o)
		}
	}
}

// goldenPolicy is a fixed policy for argv golden tests.
func goldenPolicy(backend string) *Policy {
	return &Policy{
		Backend: backend,
		Exe:     "/usr/bin/" + backend,
		Cwd:     "/home/u/proj",
		Home:    "/home/u",
		UID:     1000,
		GID:     100,
		Network: true,
		Image:   "img:1",
		Mounts: []Mount{
			{Path: "/home/u/.kephal/runtime-profiles", Access: "rw", Dir: true},
			{Path: "/home/u/proj", Access: "rw", Dir: true},
			{Path: "/home/u/proj/docs", Access: "ro", Dir: true},
			{Path: "/home/u/proj/secrets", Access: "deny", Dir: true},
			{Path: "/home/u/proj/.env", Access: "deny"},
		},
	}
}

func TestBwrapGoldenArgv(t *testing.T) {
	gpuDevicesFn = func() []string { return []string{"/dev/dri"} }
	p := goldenPolicy("bwrap")
	got, _ := p.Prefix(nil)
	want := []string{"/usr/bin/bwrap", "--die-with-parent", "--unshare-pid", "--unshare-ipc", "--unshare-uts", "--unshare-cgroup-try", "--new-session",
		"--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--tmpfs", "/var/tmp", "--tmpfs", "/run/user", "--tmpfs", "/home/u",
		"--bind-try", "/home/u/.kephal/runtime-profiles", "/home/u/.kephal/runtime-profiles",
		"--bind-try", "/home/u/proj", "/home/u/proj",
		"--ro-bind-try", "/home/u/proj/docs", "/home/u/proj/docs",
		"--perms", "0000", "--tmpfs", "/home/u/proj/secrets", "--remount-ro", "/home/u/proj/secrets",
		"--ro-bind", "/dev/null", "/home/u/proj/.env",
		"--chdir", "/home/u/proj", "--"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("bwrap argv\n got %q\nwant %q", got, want)
	}
	p.Network, p.Interactive, p.GPU = false, true, true
	got, _ = p.Prefix(nil)
	if slices.Contains(got, "--new-session") || !slices.Contains(got, "--unshare-net") || !slices.Contains(got, "--dev-bind-try") {
		t.Fatalf("interactive/no-net/gpu bwrap argv wrong: %q", got)
	}
}

func TestFirejailGoldenArgv(t *testing.T) {
	got, _ := goldenPolicy("firejail").Prefix(nil)
	want := []string{"/usr/bin/firejail", "--noprofile", "--quiet", "--deterministic-exit-code", "--nonewprivs", "--caps.drop=all", "--seccomp", "--noroot", "--no3d", "--private-tmp", "--read-only=/",
		"--whitelist=/home/u/.kephal/runtime-profiles", "--read-write=/home/u/.kephal/runtime-profiles",
		"--whitelist=/home/u/proj", "--read-write=/home/u/proj",
		"--whitelist=/home/u/proj/docs", "--read-only=/home/u/proj/docs",
		"--blacklist=/home/u/proj/secrets", "--blacklist=/home/u/proj/.env", "--"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("firejail argv\n got %q\nwant %q", got, want)
	}
}

func TestSystemdRunGoldenArgv(t *testing.T) {
	got, _ := goldenPolicy("systemd-run").Prefix([]string{"FOO", "PATH"})
	want := []string{"/usr/bin/systemd-run", "--user", "--quiet", "--collect", "--wait", "--same-dir", "--pipe",
		"-p", "PrivateUsers=yes", "-p", "NoNewPrivileges=yes", "-p", "ProtectSystem=strict", "-p", "ProtectHome=tmpfs", "-p", "PrivateTmp=yes",
		"-p", "ProtectKernelTunables=yes", "-p", "ProtectControlGroups=yes", "-p", "RestrictSUIDSGID=yes", "-p", "PrivateDevices=yes",
		"-p", "BindPaths=-/home/u/.kephal/runtime-profiles", "-p", "BindPaths=-/home/u/proj", "-p", "BindReadOnlyPaths=-/home/u/proj/docs",
		"-p", "InaccessiblePaths=-/home/u/proj/secrets", "-p", "InaccessiblePaths=-/home/u/proj/.env",
		"-E", "FOO", "-E", "PATH", "--"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("systemd-run argv\n got %q\nwant %q", got, want)
	}
	if q := unitQuote("/a b"); q != `"/a b"` {
		t.Fatalf("unitQuote = %s", q)
	}
}

func TestNsjailGoldenArgv(t *testing.T) {
	got, _ := goldenPolicy("nsjail").Prefix(nil)
	want := []string{"/usr/bin/nsjail", "-Mo", "--really_quiet", "--chroot", "/", "--time_limit", "0",
		"--rlimit_as", "inf", "--rlimit_cpu", "inf", "--rlimit_fsize", "inf", "--rlimit_nofile", "max", "--rlimit_nproc", "max", "--rlimit_stack", "max",
		"--keep_env", "--forward_signals", "-u", "1000:1000:1", "-g", "100:100:1", "--disable_clone_newnet",
		"--tmpfsmount", "/tmp", "--tmpfsmount", "/home/u",
		"--bindmount", "/home/u/.kephal/runtime-profiles", "--bindmount", "/home/u/proj", "--bindmount_ro", "/home/u/proj/docs",
		"--mount", "none:/home/u/proj/secrets:tmpfs:mode=0000", "--bindmount_ro", "/dev/null:/home/u/proj/.env",
		"--cwd", "/home/u/proj", "--"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("nsjail argv\n got %q\nwant %q", got, want)
	}
}

func TestContainerGoldenArgv(t *testing.T) {
	gpuDevicesFn = func() []string { return nil }
	nix := ""
	if existsDir("/nix/store") {
		nix = "nix"
	}
	withNix := func(a []string) []string {
		if nix == "" {
			return a
		}
		i := slices.Index(a, "-v")
		return slices.Insert(a, i, "-v", "/nix:/nix:ro")
	}
	got, _ := goldenPolicy("podman").Prefix([]string{"PATH", "ANTHROPIC_API_KEY", "DISPLAY"})
	want := withNix([]string{"/usr/bin/podman", "run", "--rm", "-i", "--init", "--network=host", "--userns=keep-id", "--security-opt=no-new-privileges", "--cap-drop=all",
		"--tmpfs", "/home/u:rw,mode=1777",
		"-v", "/home/u/.kephal/runtime-profiles:/home/u/.kephal/runtime-profiles:rw",
		"-v", "/home/u/proj:/home/u/proj:rw",
		"-v", "/home/u/proj/docs:/home/u/proj/docs:ro",
		"--tmpfs", "/home/u/proj/secrets:rw,mode=000",
		"-v", "/dev/null:/home/u/proj/.env:ro",
		"-w", "/home/u/proj", "-e", "ANTHROPIC_API_KEY", "-e", "PATH", "img:1"})
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("podman argv\n got %q\nwant %q", got, want)
	}
	p := goldenPolicy("docker")
	p.Network = false
	got, _ = p.Prefix([]string{"PATH"})
	want = withNix([]string{"/usr/bin/docker", "run", "--rm", "-i", "--init", "--network=none", "--user", "1000:100", "--security-opt=no-new-privileges", "--cap-drop=all",
		"--mount", "type=tmpfs,destination=/home/u,tmpfs-mode=1777",
		"-v", "/home/u/.kephal/runtime-profiles:/home/u/.kephal/runtime-profiles:rw",
		"-v", "/home/u/proj:/home/u/proj:rw",
		"-v", "/home/u/proj/docs:/home/u/proj/docs:ro",
		"--mount", "type=tmpfs,destination=/home/u/proj/secrets,tmpfs-mode=0000",
		"-v", "/dev/null:/home/u/proj/.env:ro",
		"-w", "/home/u/proj", "-e", "PATH", "img:1"})
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("docker argv\n got %q\nwant %q", got, want)
	}
}

func TestSeatbeltGoldenProfile(t *testing.T) {
	p := goldenPolicy("sandbox-exec")
	p.Network = false
	got, _ := p.Prefix(nil)
	if len(got) != 3 || got[0] != "/usr/bin/sandbox-exec" || got[1] != "-p" {
		t.Fatalf("sandbox-exec argv = %q", got)
	}
	want := `(version 1)
(allow default)
(deny file-write*)
(allow file-write* (subpath "/private/tmp") (subpath "/private/var/folders") (subpath "/dev"))
(deny file-read* (subpath "/home/u"))
(allow file-read* file-write* (subpath "/home/u/.kephal/runtime-profiles"))
(allow file-read* file-write* (subpath "/home/u/proj"))
(allow file-read* (subpath "/home/u/proj/docs"))
(deny file-read* file-write* (subpath "/home/u/proj/secrets"))
(deny file-read* file-write* (literal "/home/u/proj/.env"))
(deny network*)
(allow network* (remote unix-socket))`
	if got[2] != want {
		t.Fatalf("SBPL profile\n got:\n%s\nwant:\n%s", got[2], want)
	}
}

func TestLandlockGoldenArgv(t *testing.T) {
	p := goldenPolicy("landlock")
	p.Network = false
	got, _ := p.Prefix(nil)
	want := []string{"/usr/bin/landlock", "sandbox-landlock", "--rw", "/home/u/.kephal/runtime-profiles", "--rw", "/home/u/proj", "--ro", "/home/u/proj/docs",
		"--hide", "/home/u", "--no-net", "--chdir", "/home/u/proj", "--"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("landlock argv\n got %q\nwant %q", got, want)
	}
}

func TestWrapAndFailedPolicy(t *testing.T) {
	p := goldenPolicy("bwrap")
	cmd, err := p.Wrap(Command{Path: "/bin/claude", Args: []string{"-p", "hi"}, Dir: "/nonexistent", Env: []string{"A=1", "TMPDIR=/run/user/1000"}})
	if err != nil {
		t.Fatal(err)
	}
	if cmd.Path != "/usr/bin/bwrap" || cmd.Args[len(cmd.Args)-3] != "/bin/claude" || cmd.Args[len(cmd.Args)-1] != "hi" {
		t.Fatalf("wrap = %+v", cmd)
	}
	if cmd.Dir != "/home/u/proj" {
		t.Fatalf("missing dir must fall back to policy cwd, got %q", cmd.Dir)
	}
	if envValue(cmd.Env, "TMPDIR") != "/tmp" || envValue(cmd.Env, "KEPHAL_SANDBOX") != "bwrap" || envValue(cmd.Env, "A") != "1" {
		t.Fatalf("env = %v", cmd.Env)
	}
	var nilPolicy *Policy
	same, err := nilPolicy.Wrap(Command{Path: "x"})
	if err != nil || same.Path != "x" {
		t.Fatal("nil policy must not wrap")
	}
	if _, err := Failed("bwrap", "missing").Wrap(Command{Path: "x"}); err == nil || !strings.Contains(err.Error(), "missing") {
		t.Fatalf("failed policy must refuse to launch, got %v", err)
	}
}

func TestBuildPolicyMapsKephalSemantics(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix paths")
	}
	home := t.TempDir()
	proj := filepath.Join(home, "proj")
	data := filepath.Join(home, ".kephal")
	creds := filepath.Join(home, ".claude", ".credentials.json")
	profile := filepath.Join(data, "runtime-profiles", "claude", "cli")
	for _, d := range []string{filepath.Join(proj, "secret"), filepath.Join(proj, "src"), profile, filepath.Dir(creds), filepath.Join(data, "extensions")} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	_ = os.WriteFile(creds, []byte("{}"), 0o600)
	if err := os.Symlink(creds, filepath.Join(profile, ".credentials.json")); err != nil {
		t.Fatal(err)
	}
	agentBin := writeExe(t, filepath.Join(home, ".local", "bin"), "claude")

	p, err := BuildPolicy(Input{
		Backend: "bwrap", BackendPath: "/usr/bin/bwrap",
		Project: proj, ProjectAccess: "ro", Cwd: proj, Home: home, DataDir: data,
		Executables: []string{agentBin},
		ProfileEnv:  []domain.EnvVar{{Key: "CLAUDE_CONFIG_DIR", Value: profile}},
		NodeMounts:  []domain.SandboxBind{{Path: "src", Access: "rw"}, {Path: "secret", Access: "deny"}, {Path: "missing", Access: "deny"}},
		ExtraBinds:  []domain.SandboxBind{{Path: "~/extra", Access: "ro"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	acc := map[string]string{}
	for _, m := range p.Mounts {
		acc[m.Path] = m.Access
	}
	checks := map[string]string{
		proj:                                    "ro",
		filepath.Join(proj, "src"):              "rw",
		filepath.Join(proj, "secret"):           "deny",
		filepath.Join(data, "runtime-profiles"): "rw",
		filepath.Join(data, "extensions"):       "ro",
		profile:                                 "rw",
		creds:                                   "rw",
		filepath.Join(home, ".local", "bin"):    "ro",
		filepath.Join(home, "extra"):            "ro",
	}
	for path, want := range checks {
		if acc[path] != want {
			t.Errorf("%s: access %q want %q (all: %v)", path, acc[path], want, acc)
		}
	}
	if _, ok := acc[filepath.Join(proj, "missing")]; ok {
		t.Error("non-existent deny paths must be dropped")
	}
	if !strings.Contains(strings.Join(p.Notes, "\n"), "missing") {
		t.Errorf("dropped deny must be noted: %v", p.Notes)
	}
	// Parent-before-child ordering.
	for i := 1; i < len(p.Mounts); i++ {
		if depth(p.Mounts[i].Path) < depth(p.Mounts[i-1].Path) {
			t.Fatalf("mounts not sorted by depth: %v", p.Mounts)
		}
	}
	if !strings.Contains(p.Summary(), "secret") {
		t.Error("summary must list mounts")
	}

	none, err := BuildPolicy(Input{Backend: "none"})
	if none != nil || err != nil {
		t.Fatal("none backend must produce no policy")
	}
	if _, err := BuildPolicy(Input{Backend: "bwrap"}); err == nil {
		t.Fatal("missing backend path must error")
	}
	ll, _ := BuildPolicy(Input{Backend: "landlock", BackendPath: "/k", Project: proj, Home: home, NodeMounts: []domain.SandboxBind{{Path: "secret", Access: "deny"}}})
	if ll.DenyEnforced() {
		t.Fatal("landlock cannot enforce deny inside an allowed tree")
	}
}

func TestGitWorktreeCommonDirIsExposed(t *testing.T) {
	root := t.TempDir()
	common := filepath.Join(root, "repo", ".git")
	wtGit := filepath.Join(common, "worktrees", "wt1")
	wt := filepath.Join(root, "wt1")
	_ = os.MkdirAll(wtGit, 0o755)
	_ = os.MkdirAll(wt, 0o755)
	_ = os.WriteFile(filepath.Join(wt, ".git"), []byte("gitdir: "+wtGit+"\n"), 0o644)
	_ = os.WriteFile(filepath.Join(wtGit, "commondir"), []byte("../..\n"), 0o644)
	if got := gitCommonDir(wt); got != common {
		t.Fatalf("gitCommonDir = %q want %q", got, common)
	}
}

func TestToolRootsForNpmPackage(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlinks")
	}
	home := t.TempDir()
	pkg := filepath.Join(home, ".npm-global", "lib", "node_modules", "@openai", "codex")
	script := writeExe(t, filepath.Join(pkg, "bin"), "codex.js")
	bin := filepath.Join(home, ".npm-global", "bin")
	_ = os.MkdirAll(bin, 0o755)
	_ = os.Symlink(script, filepath.Join(bin, "codex"))
	got := toolRoots(filepath.Join(bin, "codex"), home)
	if !slices.Contains(got, bin) || !slices.Contains(got, pkg) {
		t.Fatalf("toolRoots = %v, want %s and %s", got, bin, pkg)
	}
}

// runInSandbox runs sh -c script inside p and returns combined output + error.
func runInSandbox(t *testing.T, p *Policy, dir, script string) (string, error) {
	t.Helper()
	cmd, err := p.Wrap(Command{Path: "/bin/sh", Args: []string{"-c", script}, Dir: dir})
	if err != nil {
		t.Fatal(err)
	}
	c := exec.Command(cmd.Path, cmd.Args...)
	c.Dir, c.Env = cmd.Dir, cmd.Env
	out, err := c.CombinedOutput()
	return string(out), err
}

func integrationProject(t *testing.T) (proj, denied string) {
	t.Helper()
	proj = t.TempDir()
	denied = filepath.Join(proj, "denied")
	if err := os.MkdirAll(denied, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(denied, "secret.txt"), []byte("top secret"), 0o644); err != nil {
		t.Fatal(err)
	}
	return proj, denied
}

func TestBwrapIntegrationDenyAndRW(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("linux only")
	}
	path := ResolveBackendPath(domain.SandboxBwrap, domain.SandboxConfig{})
	if path == "" {
		t.Skip("bwrap not installed")
	}
	if ok, why := probeUsable(domain.SandboxBwrap, path); !ok {
		t.Skip("bwrap unusable here: " + why)
	}
	proj, denied := integrationProject(t)
	p, err := BuildPolicy(Input{
		Backend: domain.SandboxBwrap, BackendPath: path, Project: proj, Cwd: proj,
		NodeMounts: []domain.SandboxBind{{Path: "denied", Access: "deny"}},
		Network:    true,
	})
	if err != nil {
		t.Fatal(err)
	}
	if out, err := runInSandbox(t, p, proj, "touch "+filepath.Join(denied, "x")); err == nil {
		t.Fatalf("touch in denied path must fail, output %q", out)
	}
	if out, err := runInSandbox(t, p, proj, "cat "+filepath.Join(denied, "secret.txt")); err == nil || strings.Contains(out, "top secret") {
		t.Fatalf("denied file must be unreadable, output %q", out)
	}
	if out, err := runInSandbox(t, p, proj, "touch ok && test -f ok"); err != nil {
		t.Fatalf("rw project write failed: %v %s", err, out)
	}
	if _, err := os.Stat(filepath.Join(proj, "ok")); err != nil {
		t.Fatal("write inside sandbox must reach the host project")
	}
	if out, err := runInSandbox(t, p, proj, "touch /etc/kephal-probe"); err == nil {
		t.Fatalf("system must be read-only, output %q", out)
	}
	home, _ := os.UserHomeDir()
	if out, _ := runInSandbox(t, p, proj, "ls -A "+home+" | wc -l"); strings.TrimSpace(out) != "0" && !within(proj, home) {
		t.Fatalf("home must be empty inside sandbox, got %q entries", out)
	}

	ro, err := BuildPolicy(Input{Backend: domain.SandboxBwrap, BackendPath: path, Project: proj, ProjectAccess: "ro", Cwd: proj, Network: true})
	if err != nil {
		t.Fatal(err)
	}
	if out, err := runInSandbox(t, ro, proj, "touch ro-write"); err == nil {
		t.Fatalf("readonly project must reject writes, output %q", out)
	}
}

func TestLandlockIntegration(t *testing.T) {
	if runtime.GOOS != "linux" || landlockABI() < 1 {
		t.Skip("landlock unavailable")
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	proj := t.TempDir()
	outside := t.TempDir()
	p, err := BuildPolicy(Input{Backend: domain.SandboxLandlock, BackendPath: self, Project: proj, Cwd: proj, Network: true})
	if err != nil {
		t.Fatal(err)
	}
	if out, err := runInSandbox(t, p, proj, "touch ok"); err != nil {
		t.Fatalf("rw project write failed: %v %s", err, out)
	}
	// /tmp stays writable under Landlock (no mount namespace), so use a dir that is
	// neither the project nor tmp: the user's home is hidden entirely.
	home, _ := os.UserHomeDir()
	if home != "" && !within(proj, home) {
		if out, err := runInSandbox(t, p, proj, "ls "+home); err == nil {
			t.Fatalf("home must be unreadable under Landlock, output %q", out)
		}
	}
	_ = outside
	if out, err := runInSandbox(t, p, proj, "touch /etc/kephal-probe"); err == nil {
		t.Fatalf("system must be read-only, output %q", out)
	}
}

func TestPodmanIntegrationDenyAndRW(t *testing.T) {
	if runtime.GOOS != "linux" || testing.Short() {
		t.Skip("linux only")
	}
	path := ResolveBackendPath(domain.SandboxPodman, domain.SandboxConfig{})
	const image = "docker.io/library/alpine:latest"
	if path == "" || exec.Command(path, "image", "exists", image).Run() != nil {
		t.Skip("podman or local alpine image not available")
	}
	proj, denied := integrationProject(t)
	p, err := BuildPolicy(Input{
		Backend: domain.SandboxPodman, BackendPath: path, Project: proj, Cwd: proj, Image: image,
		NodeMounts: []domain.SandboxBind{{Path: "denied", Access: "deny"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if out, err := runInSandbox(t, p, proj, "touch "+filepath.Join(denied, "x")); err == nil {
		t.Fatalf("touch in denied path must fail, output %q", out)
	}
	if out, err := runInSandbox(t, p, proj, "touch ok"); err != nil {
		t.Fatalf("rw project write failed: %v %s", err, out)
	}
	if _, err := os.Stat(filepath.Join(proj, "ok")); err != nil {
		t.Fatal("write inside container must reach the host project")
	}
}
