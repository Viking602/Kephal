package platform

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"
)

type Process struct {
	cmd       *exec.Cmd
	terminate func()
	once      sync.Once
}

func Start(cmd *exec.Cmd) (*Process, error) {
	terminate, err := startOwned(cmd)
	if err != nil {
		return nil, err
	}
	return &Process{cmd: cmd, terminate: terminate}, nil
}

func (p *Process) Stop() { p.once.Do(p.terminate) }

// Wait is called once, after readers have drained the application's protocol pipes.
func (p *Process) Wait() error {
	err := p.cmd.Wait()
	p.Stop()
	return err
}

// ResolvedExecutable represents an executable ready to invoke directly via exec.Command
// without passing through a shell interpreter.
type ResolvedExecutable struct {
	Path        string   // Native executable path (.exe on Windows)
	PrefixArgs  []string // Optional prefix args (e.g. script path when unwrapping an npm .cmd shim to node.exe)
	DisplayPath string   // Original discovered path (e.g. codex.cmd or codex.exe)
}

func FindExecutable(name string) (string, error) {
	resolved, err := ResolveExecutable(name)
	if err != nil {
		return "", err
	}
	if len(resolved.PrefixArgs) > 0 {
		return resolved.DisplayPath, nil
	}
	return resolved.Path, nil
}

// ResolveExecutable locates a CLI command or explicit executable path.
// On Windows, native .exe binaries are preferred over .cmd/.bat wrappers, and standard
// npm/pnpm Node.js .cmd shims are safely unwrapped to node.exe + script path so arguments
// never pass through cmd.exe shell parsing.
func ResolveExecutable(name string) (ResolvedExecutable, error) {
	name = strings.TrimSpace(name)
	if name == "" {
		return ResolvedExecutable{}, fmt.Errorf("empty executable name")
	}
	isBare := !strings.ContainsAny(name, `/\`) && filepath.Ext(name) == ""
	// On Windows, prefer <name>.exe when searching PATH for a bare command name so a
	// native binary always wins over an older .cmd shim earlier in PATHEXT.
	if runtime.GOOS == "windows" && isBare {
		if exePath, err := exec.LookPath(name + ".exe"); err == nil {
			if abs, err := filepath.Abs(exePath); err == nil {
				abs = CanonicalPath(abs)
				return ResolvedExecutable{Path: abs, DisplayPath: abs}, nil
			}
		}
	}
	path, err := exec.LookPath(name)
	if err != nil && isBare {
		if found, ok := searchFreshDirs(name); ok {
			path, err = found, nil
		}
	}
	if err != nil {
		return ResolvedExecutable{}, err
	}
	path, err = filepath.Abs(path)
	if err != nil {
		return ResolvedExecutable{}, err
	}
	path = CanonicalPath(path)
	if runtime.GOOS != "windows" {
		return ResolvedExecutable{Path: path, DisplayPath: path}, nil
	}
	ext := strings.ToLower(filepath.Ext(path))
	if ext == ".exe" {
		return ResolvedExecutable{Path: path, DisplayPath: path}, nil
	}
	if ext == ".cmd" || ext == ".bat" {
		if unwrapped, ok := unwrapWindowsShim(path); ok {
			unwrapped.Path = CanonicalPath(unwrapped.Path)
			unwrapped.DisplayPath = path
			return unwrapped, nil
		}
	}
	return ResolvedExecutable{}, fmt.Errorf("%s is a wrapper script. Configure the actual .exe in Settings", filepath.Base(path))
}

func searchFreshDirs(name string) (string, bool) {
	dirs := FreshPathDirs()
	if runtime.GOOS == "windows" {
		// Pass 1: prefer native .exe across all fresh/known directories
		for _, dir := range dirs {
			candidate := filepath.Join(dir, name+".exe")
			if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
				return candidate, true
			}
		}
		// Pass 2: allow .cmd / .bat shims (which ResolveExecutable safely unwraps)
		for _, dir := range dirs {
			for _, ext := range []string{".cmd", ".bat"} {
				candidate := filepath.Join(dir, name+ext)
				if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
					return candidate, true
				}
			}
		}
		return "", false
	}
	for _, dir := range dirs {
		candidate := filepath.Join(dir, name)
		if st, err := os.Stat(candidate); err == nil && !st.IsDir() && st.Mode()&0111 != 0 {
			return candidate, true
		}
	}
	return "", false
}

var (
	npmScriptPattern = regexp.MustCompile(`(?i)"%dp0%\\([^"]+\.(?:js|cjs|mjs))"|"%~dp0([^"]+\.(?:js|cjs|mjs))"`)
	exeTargetPattern = regexp.MustCompile(`(?i)"((?:%dp0%|%~dp0)[^"]+\.exe|[a-z]:\\[^"]+\.exe)"`)
)

func unwrapWindowsShim(shimPath string) (ResolvedExecutable, bool) {
	info, err := os.Stat(shimPath)
	if err != nil || info.Size() <= 0 || info.Size() > 16<<10 {
		return ResolvedExecutable{}, false
	}
	raw, err := os.ReadFile(shimPath)
	if err != nil {
		return ResolvedExecutable{}, false
	}
	text := string(raw)
	dir := filepath.Dir(shimPath)

	// 1. Standard npm / pnpm Node.js shim -> node.exe <script.js>
	if m := npmScriptPattern.FindStringSubmatch(text); len(m) >= 3 {
		rel := m[1]
		if rel == "" {
			rel = m[2]
		}
		rel = strings.TrimLeft(rel, `\/`)
		script := filepath.Clean(filepath.Join(dir, rel))
		if st, err := os.Stat(script); err == nil && !st.IsDir() {
			nodePath := filepath.Join(dir, "node.exe")
			if _, err := os.Stat(nodePath); err != nil {
				nodePath, err = exec.LookPath("node.exe")
				if err != nil {
					return ResolvedExecutable{}, false
				}
			}
			nodeAbs, err := filepath.Abs(nodePath)
			if err != nil {
				return ResolvedExecutable{}, false
			}
			return ResolvedExecutable{Path: nodeAbs, PrefixArgs: []string{script}}, true
		}
	}

	// 2. Direct .exe wrapper shim (e.g. Scoop/custom batch forwarder)
	for _, m := range exeTargetPattern.FindAllStringSubmatch(text, -1) {
		if len(m) < 2 {
			continue
		}
		target := m[1]
		lower := strings.ToLower(target)
		switch {
		case strings.HasPrefix(lower, `%dp0%\`):
			target = filepath.Join(dir, target[6:])
		case strings.HasPrefix(lower, `%~dp0\`):
			target = filepath.Join(dir, target[6:])
		case strings.HasPrefix(lower, `%~dp0`):
			target = filepath.Join(dir, target[5:])
		}
		target = filepath.Clean(target)
		base := strings.ToLower(filepath.Base(target))
		if base == "cmd.exe" || base == "node.exe" || base == "pwsh.exe" || base == "powershell.exe" {
			continue
		}
		if st, err := os.Stat(target); err == nil && !st.IsDir() {
			if abs, err := filepath.Abs(target); err == nil {
				return ResolvedExecutable{Path: abs}, true
			}
		}
	}
	return ResolvedExecutable{}, false
}

func Version(ctx context.Context, path string) (string, error) {
	return VersionWith(ctx, path, nil)
}

func VersionWith(ctx context.Context, path string, prefixArgs []string) (string, error) {
	return VersionWithEnv(ctx, path, prefixArgs, nil)
}

func VersionWithEnv(ctx context.Context, path string, prefixArgs, env []string) (string, error) {
	args := make([]string, 0, len(prefixArgs)+1)
	args = append(args, prefixArgs...)
	args = append(args, "--version")
	c := exec.CommandContext(ctx, path, args...)
	c.WaitDelay = 2 * time.Second
	if len(env) > 0 {
		c.Env = env
	}
	hide(c)
	b, err := c.Output()
	return strings.TrimSpace(string(b)), err
}

func Hide(cmd *exec.Cmd) { hide(cmd) }

// Silent configures cmd for completely non-interactive background execution
// across all platforms: on Windows it hides the console window and enforces
// CREATE_NO_WINDOW (preventing console/Windows Terminal popups for both the
// child and any console grandchildren); on Unix (macOS/Linux) it starts a new
// session detached from any controlling terminal (/dev/tty).
func Silent(cmd *exec.Cmd) { silent(cmd) }
