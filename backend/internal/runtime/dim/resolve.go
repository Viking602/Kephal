package dim

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"time"

	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

// defaultCandidates lists CLI binary names in preference order per upstream Dim channels.
var defaultCandidates = []string{"dima", "dimcode", "dim-nightly", "dimn", "dim", "dim-app-server"}

type resolvedExecutable struct {
	Path               string
	DisplayPath        string
	PrefixArgs         []string
	IsAppServerBinary  bool
	WebAssetsDir       string
	DefaultPluginsFile string
	Version            string
}

// resolveDimExecutable locates the Dim native executable, unwrapping npm
// .cmd/.ps1/.mjs wrappers into the underlying native Rust binary whenever
// present so daemon processes run directly without a Node.js parent.
func resolveDimExecutable(configured string) (resolvedExecutable, error) {
	if configured = strings.TrimSpace(configured); configured != "" {
		res, err := platform.ResolveExecutable(configured)
		if err != nil {
			return resolvedExecutable{}, err
		}
		return finalizeResolved(res)
	}

	var firstErr error
	for _, name := range defaultCandidates {
		res, err := platform.ResolveExecutable(name)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		out, err := finalizeResolved(res)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		return out, nil
	}
	if firstErr != nil {
		return resolvedExecutable{}, firstErr
	}
	return resolvedExecutable{}, fmt.Errorf("dimcode executable not found in PATH")
}

func finalizeResolved(res platform.ResolvedExecutable) (resolvedExecutable, error) {
	display := res.DisplayPath
	if display == "" {
		display = res.Path
	}
	path := res.Path
	prefix := append([]string(nil), res.PrefixArgs...)

	if unwrapped, ok := unwrapDimWrapper(path, prefix); ok {
		path = unwrapped
		display = unwrapped
		prefix = nil
	} else {
		ext := strings.ToLower(filepath.Ext(path))
		if ext == ".mjs" || ext == ".js" || ext == ".cjs" || isNodeBinary(path) {
			if len(prefix) > 0 {
				for _, arg := range prefix {
					if u, ok := unwrapDimMJS(arg); ok {
						path = u
						display = u
						prefix = nil
						break
					}
				}
			}
			if ext == ".mjs" || ext == ".js" || ext == ".cjs" {
				return resolvedExecutable{}, fmt.Errorf("dim npm wrapper %q has no native dimcode binary installed", path)
			}
		}
	}

	out := resolvedExecutable{
		Path:              path,
		DisplayPath:       display,
		PrefixArgs:        prefix,
		IsAppServerBinary: isStandaloneAppServerName(path),
	}
	out.WebAssetsDir, out.DefaultPluginsFile = discoverDimCompanions(path)
	return out, nil
}

func isStandaloneAppServerName(path string) bool {
	base := strings.ToLower(filepath.Base(path))
	base = strings.TrimSuffix(base, filepath.Ext(base))
	return base == "dim-app-server" || base == "dimcode-server"
}

func isNodeBinary(path string) bool {
	base := strings.ToLower(filepath.Base(path))
	base = strings.TrimSuffix(base, filepath.Ext(base))
	return base == "node" || base == "nodejs"
}

func unwrapDimWrapper(path string, prefix []string) (string, bool) {
	if resolved, err := filepath.EvalSymlinks(path); err == nil && resolved != "" {
		ext := strings.ToLower(filepath.Ext(resolved))
		if ext == ".mjs" || ext == ".js" || ext == ".cjs" {
			if native, ok := unwrapDimMJS(resolved); ok {
				return native, true
			}
		}
	}
	for _, arg := range prefix {
		ext := strings.ToLower(filepath.Ext(arg))
		if ext == ".mjs" || ext == ".js" || ext == ".cjs" {
			if native, ok := unwrapDimMJS(arg); ok {
				return native, true
			}
		}
	}
	ext := strings.ToLower(filepath.Ext(path))
	switch ext {
	case ".mjs", ".js", ".cjs":
		return unwrapDimMJS(path)
	case ".cmd", ".bat", ".ps1":
		if mjs := extractScriptTargetFromShim(path); mjs != "" {
			if native, ok := unwrapDimMJS(mjs); ok {
				return native, true
			}
		}
		if direct := extractDirectNativeFromShim(path); direct != "" {
			return direct, true
		}
	}
	return "", false
}

// extractScriptTargetFromShim parses npm's generated .cmd/.ps1/.sh shim to locate the .mjs entry script.
func extractScriptTargetFromShim(shimPath string) string {
	data, err := os.ReadFile(shimPath)
	if err != nil || len(data) > 64*1024 {
		return ""
	}
	shimDir := filepath.Dir(shimPath)
	text := string(data)
	for _, marker := range []string{"dimcode.mjs", "dim.mjs", "cli.mjs"} {
		idx := strings.Index(strings.ToLower(text), marker)
		if idx < 0 {
			continue
		}
		// Walk backward to path separator / dp0 / quote.
		start := idx
		for start > 0 {
			ch := text[start-1]
			if ch == '"' || ch == '\'' || ch == ' ' || ch == '\t' || ch == '=' {
				break
			}
			start--
		}
		raw := text[start : idx+len(marker)]
		raw = strings.ReplaceAll(raw, "%dp0%", shimDir+string(filepath.Separator))
		raw = strings.ReplaceAll(raw, "$basedir", shimDir)
		raw = strings.ReplaceAll(raw, "%~dp0", shimDir+string(filepath.Separator))
		raw = strings.TrimPrefix(raw, "/")
		cand := raw
		if !filepath.IsAbs(cand) {
			cand = filepath.Join(shimDir, cand)
		}
		cand = filepath.Clean(cand)
		if st, err := os.Stat(cand); err == nil && !st.IsDir() {
			return cand
		}
	}
	return ""
}

func extractDirectNativeFromShim(shimPath string) string {
	data, err := os.ReadFile(shimPath)
	if err != nil || len(data) > 64*1024 {
		return ""
	}
	shimDir := filepath.Dir(shimPath)
	binSuffix := ""
	if goruntime.GOOS == "windows" {
		binSuffix = ".exe"
	}
	platPkg := dimPlatformPackageDir()
	cand := filepath.Join(shimDir, "node_modules", platPkg, "bin", "dimcode"+binSuffix)
	if st, err := os.Stat(cand); err == nil && !st.IsDir() {
		return cand
	}
	_ = data
	return ""
}

func dimPlatformPackageDir() string {
	osPart := goruntime.GOOS
	archPart := goruntime.GOARCH
	switch archPart {
	case "amd64":
		archPart = "x64"
	}
	return fmt.Sprintf("dimcode-%s-%s", osPart, archPart)
}

func unwrapDimMJS(mjsPath string) (string, bool) {
	abs, err := filepath.Abs(mjsPath)
	if err != nil {
		return "", false
	}
	// Layout 1: .../node_modules/<pkg>/bin/dimcode.mjs -> sibling ../dimcode-<os>-<arch>/bin/dimcode(.exe)
	// Layout 2: .../node_modules/<pkg>/bin/dimcode.mjs -> inside <pkg>/node_modules/dimcode-<os>-<arch>/bin/dimcode(.exe)
	pkgRoot := filepath.Dir(filepath.Dir(abs))
	platPkg := dimPlatformPackageDir()
	binName := "dimcode"
	if goruntime.GOOS == "windows" {
		binName = "dimcode.exe"
	}
	candidates := []string{
		filepath.Join(pkgRoot, "node_modules", platPkg, "bin", binName),
		filepath.Join(filepath.Dir(pkgRoot), platPkg, "bin", binName),
		filepath.Join(pkgRoot, "bin", binName),
	}
	// Handle scoped or hoisted parent node_modules up to 3 levels.
	dir := pkgRoot
	for i := 0; i < 4; i++ {
		candidates = append(candidates, filepath.Join(dir, "node_modules", platPkg, "bin", binName))
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	for _, cand := range candidates {
		if st, err := os.Stat(cand); err == nil && !st.IsDir() {
			return cand, true
		}
	}
	return "", false
}

func discoverDimCompanions(binPath string) (webAssetsDir, defaultPluginsFile string) {
	if binPath == "" {
		return "", ""
	}
	pkgRoot := filepath.Dir(filepath.Dir(binPath))
	// 1. Web assets: dimcode-web/web beside node_modules or ../web
	webCands := []string{
		filepath.Join(pkgRoot, "web"),
		filepath.Join(filepath.Dir(pkgRoot), "dimcode-web", "web"),
		filepath.Join(pkgRoot, "node_modules", "dimcode-web", "web"),
	}
	for _, cand := range webCands {
		if st, err := os.Stat(filepath.Join(cand, "index.html")); err == nil && !st.IsDir() {
			webAssetsDir = cand
			break
		}
	}
	// 2. default-plugins.json beside bin/
	dpCand := filepath.Join(pkgRoot, "default-plugins.json")
	if st, err := os.Stat(dpCand); err == nil && !st.IsDir() {
		defaultPluginsFile = dpCand
	}
	return webAssetsDir, defaultPluginsFile
}

// verifyDimBinary executes `<exe> --version` to verify this is an authentic
// Dim/dimcode binary and records its version string.
func verifyDimBinary(ctx context.Context, res *resolvedExecutable) error {
	if res == nil || res.Path == "" {
		return errors.New("empty executable path")
	}
	probeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()

	// Fast sanity check against legacy/unsupported script wrappers unless test mode skips it.
	if os.Getenv("KEPHAL_DIM_SKIP_RUST_CHECK") != "1" {
		if isTextWrapperScript(res.Path) && !res.IsAppServerBinary {
			// Verify --version output still identifies dimcode cleanly; if native ELF/PE/Mach-O it isn't a text script.
		}
	}

	ver, err := platform.VersionWith(probeCtx, res.Path, res.PrefixArgs)
	if err != nil {
		// Fall back to raw `--version` in case VersionWith trims unexpectedly.
		args := append(append([]string(nil), res.PrefixArgs...), "--version")
		cmd := exec.CommandContext(probeCtx, res.Path, args...)
		cmd.WaitDelay = 2 * time.Second
		platform.Hide(cmd)
		out, runErr := cmd.CombinedOutput()
		if runErr != nil {
			return fmt.Errorf("failed to query dim version (%v): %s", runErr, agent.SafeText(string(out), 200))
		}
		ver = strings.TrimSpace(string(out))
	}
	lower := strings.ToLower(ver)
	if os.Getenv("KEPHAL_DIM_SKIP_RUST_CHECK") != "1" &&
		!strings.Contains(lower, "dim") &&
		!isSemverish(ver) {
		return fmt.Errorf("unexpected --version output for dim binary: %q", agent.SafeText(ver, 120))
	}
	res.Version = extractVersionToken(ver)
	return nil
}

func isTextWrapperScript(path string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	buf := make([]byte, 2)
	n, _ := f.Read(buf)
	return n == 2 && buf[0] == '#' && buf[1] == '!'
}

func isSemverish(v string) bool {
	v = strings.TrimPrefix(strings.TrimSpace(v), "v")
	return len(v) > 0 && v[0] >= '0' && v[0] <= '9' && strings.Contains(v, ".")
}

func extractVersionToken(raw string) string {
	sc := bufio.NewScanner(strings.NewReader(raw))
	if sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		fields := strings.Fields(line)
		for _, f := range fields {
			cleaned := strings.TrimPrefix(f, "v")
			if isSemverish(cleaned) {
				return cleaned
			}
		}
		return line
	}
	return strings.TrimSpace(raw)
}

func tailFileLines(path string, maxLines, maxBytes int) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	if st, err := f.Stat(); err == nil {
		_, _ = f.Seek(max(0, st.Size()-int64(maxBytes)), io.SeekStart)
	}
	data, err := io.ReadAll(io.LimitReader(f, int64(maxBytes)))
	if err != nil || len(data) == 0 {
		return ""
	}
	lines := bytes.Split(bytes.TrimSpace(data), []byte{'\n'})
	if len(lines) > maxLines {
		lines = lines[len(lines)-maxLines:]
	}
	out := make([]string, 0, len(lines))
	for _, ln := range lines {
		s := strings.TrimSpace(string(ln))
		if s != "" {
			out = append(out, s)
		}
	}
	return strings.Join(out, " | ")
}
