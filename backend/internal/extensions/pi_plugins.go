package extensions

import (
	"bytes"
	"context"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

// piCLIExecutor runs a Pi CLI subcommand inside an isolated agent-dir (overridable in unit tests).
var piCLIExecutor = runPiPackageCLI

// PiPackageStoreDir returns Kephal's strictly isolated Pi package store directory
// (`<dataDir>/extensions/pi-store`), ensuring `pi install` / `pi update` / `pi remove`
// NEVER mutate host `~/.pi/agent` or global npm packages.
func PiPackageStoreDir(dataDir string) string {
	d := strings.TrimSpace(dataDir)
	if d == "" {
		return ""
	}
	return filepath.Join(filepath.Clean(d), "extensions", "pi-store")
}

func isInsideDir(root, target string) bool {
	if strings.TrimSpace(root) == "" || strings.TrimSpace(target) == "" {
		return false
	}
	cleanRoot := filepath.Clean(root)
	cleanTarget := filepath.Clean(target)
	rel, err := filepath.Rel(cleanRoot, cleanTarget)
	return err == nil && rel != "." && !strings.HasPrefix(rel, "..") && !filepath.IsAbs(rel)
}

func isPiExtensionFile(path string) bool {
	ext := strings.ToLower(filepath.Ext(strings.TrimSpace(path)))
	return ext == ".ts" || ext == ".js" || ext == ".mjs"
}

// isRemotePiPackageSource reports whether source is a remote Pi package specifier
// (`npm:...`, `git:...`, `https://...`, `http://...`, `ssh://...`, `git@...`) rather than a local path.
func isRemotePiPackageSource(source string) bool {
	s := strings.TrimSpace(source)
	low := strings.ToLower(s)
	return strings.HasPrefix(low, "npm:") ||
		strings.HasPrefix(low, "git:") ||
		strings.HasPrefix(low, "https://") ||
		strings.HasPrefix(low, "http://") ||
		strings.HasPrefix(low, "ssh://") ||
		strings.HasPrefix(low, "git@")
}

type piPackageManifest struct {
	Name        string   `json:"name"`
	Version     string   `json:"version"`
	Description string   `json:"description"`
	Keywords    []string `json:"keywords"`
	Pi          *struct {
		Extensions []string `json:"extensions"`
		Skills     []string `json:"skills"`
		Prompts    []string `json:"prompts"`
		Themes     []string `json:"themes"`
	} `json:"pi"`
}

type piPluginMeta struct {
	IsPi         bool
	Name         string
	Version      string
	Description  string
	NativeExtras []string
	SkillRoots   []string
}

// inspectPiPluginMeta detects Pi package / extension layout inside a directory:
//  1. `package.json` with a `"pi"` manifest or `"pi-package"` keyword,
//  2. Conventional `extensions/`, `prompts/`, `themes/` directories,
//  3. Multi-file extension with root `index.ts` / `index.js` / `index.mjs`, or
//  4. Wrapped single-file Pi extension (single `.ts` / `.js` / `.mjs` at root, no other manifest).
func inspectPiPluginMeta(root string, hasOtherManifest, hasScript bool) piPluginMeta {
	var out piPluginMeta
	extras := map[string]bool{}

	if raw, err := os.ReadFile(filepath.Join(root, "package.json")); err == nil {
		var pkg piPackageManifest
		if json.Unmarshal(raw, &pkg) == nil {
			out.Name = strings.TrimSpace(pkg.Name)
			out.Version = strings.TrimSpace(pkg.Version)
			out.Description = strings.TrimSpace(pkg.Description)
			for _, kw := range pkg.Keywords {
				if strings.EqualFold(strings.TrimSpace(kw), "pi-package") {
					out.IsPi = true
					break
				}
			}
			if pkg.Pi != nil {
				out.IsPi = true
				if len(pkg.Pi.Extensions) > 0 {
					extras["extensions"] = true
				}
				if len(pkg.Pi.Prompts) > 0 {
					extras["prompts"] = true
				}
				if len(pkg.Pi.Themes) > 0 {
					extras["themes"] = true
				}
				for _, rel := range pkg.Pi.Skills {
					rel = strings.TrimSpace(rel)
					if rel == "" || strings.HasPrefix(rel, "!") || strings.HasPrefix(rel, "-") {
						continue
					}
					rel = strings.TrimPrefix(rel, "+")
					if strings.ContainsAny(rel, "*?") {
						continue
					}
					cand := filepath.Join(root, rel)
					if st, serr := os.Stat(cand); serr == nil && st.IsDir() {
						out.SkillRoots = append(out.SkillRoots, cand)
					}
				}
			}
		}
	}

	if dirHasPiExtensions(filepath.Join(root, "extensions")) {
		out.IsPi = true
		extras["extensions"] = true
	}
	if !hasOtherManifest && !hasScript {
		for _, idx := range []string{"index.ts", "index.js", "index.mjs"} {
			if st, err := os.Stat(filepath.Join(root, idx)); err == nil && !st.IsDir() {
				out.IsPi = true
				extras["extensions"] = true
				break
			}
		}
		if !extras["extensions"] {
			if single := findSingleRootPiExtFile(root); single != "" {
				out.IsPi = true
				extras["extensions"] = true
			}
		}
	}
	if dirHasFilesWithExt(filepath.Join(root, "prompts"), ".md") {
		if out.IsPi || (!hasOtherManifest && !hasScript) {
			out.IsPi = true
			extras["prompts"] = true
		}
	}
	if dirHasFilesWithExt(filepath.Join(root, "themes"), ".json") {
		if out.IsPi || (!hasOtherManifest && !hasScript) {
			out.IsPi = true
			extras["themes"] = true
		}
	}

	for _, k := range []string{"extensions", "prompts", "themes"} {
		if extras[k] {
			out.NativeExtras = append(out.NativeExtras, k)
		}
	}
	return out
}

func dirHasPiExtensions(dir string) bool {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	for _, e := range entries {
		name := e.Name()
		if strings.HasPrefix(name, ".") || name == "node_modules" {
			continue
		}
		full := filepath.Join(dir, name)
		st, err := os.Stat(full)
		if err != nil {
			continue
		}
		if !st.IsDir() && isPiExtensionFile(name) {
			return true
		}
		if st.IsDir() {
			for _, idx := range []string{"index.ts", "index.js", "index.mjs", "package.json"} {
				if _, err := os.Stat(filepath.Join(full, idx)); err == nil {
					return true
				}
			}
		}
	}
	return false
}

func dirHasFilesWithExt(dir, ext string) bool {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".") || e.IsDir() {
			continue
		}
		if strings.EqualFold(filepath.Ext(e.Name()), ext) {
			return true
		}
	}
	return false
}

func findSingleRootPiExtFile(root string) string {
	entries, err := os.ReadDir(root)
	if err != nil {
		return ""
	}
	var found []string
	for _, e := range entries {
		name := e.Name()
		if strings.HasPrefix(name, ".") || e.IsDir() {
			continue
		}
		if isPiExtensionFile(name) {
			found = append(found, filepath.Join(root, name))
		}
	}
	if len(found) == 1 {
		return found[0]
	}
	return ""
}

// resolvePiExtensionMountPath returns the exact `-e <path>` argument for Pi to load a
// Kephal-managed Pi plugin cleanly under `--no-extensions`.
// For a wrapped single-file extension directory (no package.json / extensions/ / index.*),
// it returns the single `.ts`/`.js`/`.mjs` file path; for a Pi package or multi-file
// extension directory, it returns the directory itself so Pi resolves its full manifest.
func resolvePiExtensionMountPath(pluginPath string) (mountPath string, isPackageDir bool) {
	clean := filepath.Clean(strings.TrimSpace(pluginPath))
	if clean == "" {
		return "", false
	}
	st, err := os.Stat(clean)
	if err != nil {
		return "", false
	}
	if !st.IsDir() {
		if isPiExtensionFile(clean) {
			return clean, false
		}
		return "", false
	}
	// If it has package.json, extensions/, prompts/, themes/, or index.*, mount the whole directory.
	for _, marker := range []string{"package.json", "extensions", "prompts", "themes", "index.ts", "index.js", "index.mjs"} {
		if _, err := os.Stat(filepath.Join(clean, marker)); err == nil {
			return clean, true
		}
	}
	if single := findSingleRootPiExtFile(clean); single != "" {
		return single, false
	}
	return clean, true
}

func normalizePiSourceKey(source string) string {
	s := strings.TrimSpace(source)
	if s == "" {
		return ""
	}
	low := strings.ToLower(s)
	if strings.HasPrefix(low, "npm:") {
		if pkg := parsePiNpmPackageName(s); pkg != "" {
			return "npm:" + strings.ToLower(pkg)
		}
	}
	if host, repoPath, ok := parsePiGitHostPath(s); ok {
		return "git:" + strings.ToLower(host+"/"+repoPath)
	}
	return low
}

// parsePiNpmPackageName extracts the npm package name (stripping optional @version) from `npm:@scope/pkg@1.0.0`.
func parsePiNpmPackageName(source string) string {
	s := strings.TrimSpace(source)
	if !strings.HasPrefix(strings.ToLower(s), "npm:") {
		return ""
	}
	spec := strings.TrimSpace(s[4:])
	if spec == "" {
		return ""
	}
	if strings.HasPrefix(spec, "@") {
		slash := strings.IndexByte(spec, '/')
		if slash < 0 {
			return spec
		}
		if at := strings.IndexByte(spec[slash+1:], '@'); at >= 0 {
			return spec[:slash+1+at]
		}
		return spec
	}
	if at := strings.IndexByte(spec, '@'); at >= 0 {
		return spec[:at]
	}
	return spec
}

// parsePiGitHostPath mirrors Pi's git source path resolution (`<store>/git/<host>/<path>`).
func parsePiGitHostPath(source string) (host, repoPath string, ok bool) {
	s := strings.TrimSpace(source)
	low := strings.ToLower(s)
	switch {
	case strings.HasPrefix(low, "git:"):
		s = strings.TrimSpace(s[4:])
	case strings.HasPrefix(low, "https://"), strings.HasPrefix(low, "http://"), strings.HasPrefix(low, "ssh://"):
		// handled below
	case strings.HasPrefix(low, "git@"):
		// git@github.com:user/repo[@ref]
		rest := s[4:]
		if colon := strings.IndexByte(rest, ':'); colon > 0 {
			s = "https://" + rest[:colon] + "/" + strings.TrimLeft(rest[colon+1:], "/")
		}
	default:
		return "", "", false
	}

	// Handle shorthand `git:git@github.com:user/repo`
	if strings.HasPrefix(strings.ToLower(s), "git@") {
		rest := s[4:]
		if colon := strings.IndexByte(rest, ':'); colon > 0 {
			s = "https://" + rest[:colon] + "/" + strings.TrimLeft(rest[colon+1:], "/")
		}
	}
	if !strings.Contains(s, "://") {
		s = "https://" + s
	}
	// Strip trailing @ref after the repository path (preserve userinfo@host if present).
	if u, err := url.Parse(s); err == nil && u.Host != "" {
		host = strings.TrimSpace(u.Hostname())
		p := strings.Trim(u.Path, "/")
		if at := strings.IndexByte(p, '@'); at > 0 {
			p = p[:at]
		}
		p = strings.TrimSuffix(p, ".git")
		if host != "" && p != "" && !strings.Contains(p, "..") {
			return host, p, true
		}
	}
	return "", "", false
}

// resolveInstalledPiPackageDir resolves where Pi's package manager placed `source`
// strictly inside `storeDir` (`<storeDir>/npm/node_modules/...` or `<storeDir>/git/...`).
func resolveInstalledPiPackageDir(storeDir, source string) string {
	s := strings.TrimSpace(source)
	if storeDir == "" || s == "" {
		return ""
	}
	if pkgName := parsePiNpmPackageName(s); pkgName != "" {
		cand := filepath.Join(storeDir, "npm", "node_modules", filepath.FromSlash(pkgName))
		if isInsideDir(storeDir, cand) {
			if st, err := os.Stat(cand); err == nil && st.IsDir() {
				return cand
			}
		}
	}
	if host, repoPath, ok := parsePiGitHostPath(s); ok {
		cand := filepath.Join(storeDir, "git", host, filepath.FromSlash(repoPath))
		if isInsideDir(storeDir, cand) {
			if st, err := os.Stat(cand); err == nil && st.IsDir() {
				return cand
			}
		}
	}
	return ""
}

func runPiPackageCLI(ctx context.Context, piExe, storeDir string, subArgs []string, cfgEnv []domain.EnvVar) (string, error) {
	exe := strings.TrimSpace(piExe)
	if exe == "" {
		exe = "pi"
	}
	resolved, err := platform.ResolveExecutable(exe)
	if err != nil {
		return "", fmt.Errorf("pi executable not found (%s): %w", exe, err)
	}
	if err := os.MkdirAll(storeDir, 0o700); err != nil {
		return "", err
	}
	args := append([]string{}, resolved.PrefixArgs...)
	args = append(args, "--agent-dir", storeDir)
	args = append(args, subArgs...)

	runCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()

	cmd := exec.CommandContext(runCtx, resolved.Path, args...)
	cmd.WaitDelay = 2 * time.Second
	cmd.Dir = storeDir

	extraEnv := append([]domain.EnvVar(nil), cfgEnv...)
	extraEnv = append(extraEnv,
		domain.EnvVar{Key: "PI_CODING_AGENT_DIR", Value: storeDir},
		domain.EnvVar{Key: "PI_SKIP_VERSION_CHECK", Value: "1"},
		domain.EnvVar{Key: "GIT_TERMINAL_PROMPT", Value: "0"},
	)
	cmd.Env = agent.BuildEnv(os.Environ(), nil, extraEnv)

	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	proc, err := platform.Start(cmd)
	if err != nil {
		return "", fmt.Errorf("pi %s failed to start: %w", strings.Join(subArgs, " "), err)
	}
	stopWatch := context.AfterFunc(runCtx, proc.Stop)
	err = proc.Wait()
	stopWatch()
	output := strings.TrimSpace(out.String())
	if err != nil {
		if output != "" {
			lines := strings.Split(strings.ReplaceAll(output, "\r\n", "\n"), "\n")
			if len(lines) > 8 {
				lines = lines[len(lines)-8:]
			}
			return output, fmt.Errorf("pi %s failed: %s", strings.Join(subArgs, " "), strings.Join(lines, " | "))
		}
		return output, fmt.Errorf("pi %s failed: %w", strings.Join(subArgs, " "), err)
	}
	return output, nil
}

// InstallPiPackage installs a Pi plugin/package (npm, git, URL, or local file/directory)
// strictly inside Kephal's private isolated storage (`<dataDir>/extensions/pi-store/` or
// `<dataDir>/extensions/plugins/`), guaranteeing ZERO intrusion on host `~/.pi/agent`
// and host global npm packages.
func InstallPiPackage(ctx context.Context, dataDir, home, piExe, source string, cfgEnv []domain.EnvVar) (domain.ManagedPlugin, error) {
	src := strings.TrimSpace(source)
	if src == "" {
		return domain.ManagedPlugin{}, fmt.Errorf("%w: Pi package source is required (e.g. npm:@scope/pkg, git:github.com/user/repo, or local path)", domain.ErrInvalid)
	}
	if strings.HasPrefix(src, "-") {
		return domain.ManagedPlugin{}, fmt.Errorf("%w: invalid Pi package source %q", domain.ErrInvalid, src)
	}
	if strings.TrimSpace(dataDir) == "" {
		return domain.ManagedPlugin{}, fmt.Errorf("%w: data directory is required", domain.ErrInvalid)
	}

	// Local file or directory: privately copy into `<dataDir>/extensions/plugins/<slug>`.
	if !isRemotePiPackageSource(src) {
		expanded := src
		if strings.HasPrefix(expanded, "~/") || strings.HasPrefix(expanded, `~\`) {
			h := strings.TrimSpace(home)
			if h == "" {
				h, _ = os.UserHomeDir()
			}
			if h != "" {
				expanded = filepath.Join(h, expanded[2:])
			}
		}
		return ImportPluginWithSource(dataDir, home, expanded, "", domain.OriginKephal, false)
	}

	storeDir := PiPackageStoreDir(dataDir)
	if _, err := piCLIExecutor(ctx, piExe, storeDir, []string{"install", src, "--no-approve"}, cfgEnv); err != nil {
		return domain.ManagedPlugin{}, err
	}

	installedDir := resolveInstalledPiPackageDir(storeDir, src)
	if installedDir == "" {
		return domain.ManagedPlugin{}, fmt.Errorf("installed Pi package %q could not be located inside isolated store %s", src, storeDir)
	}

	up, ok := InspectPluginDir(installedDir, domain.OriginKephal)
	name := filepath.Base(installedDir)
	version := ""
	desc := ""
	var runtimes []string
	if ok {
		name = up.Item.Name
		version = up.Item.Version
		desc = up.Item.Description
		// Default pure Pi extensions (no cross-agent Skills/MCP/Hooks) cleanly to Pi only;
		// hybrid packages carrying Skills/MCP/Hooks remain available across all agents.
		if len(up.Skills) == 0 && len(up.MCPs) == 0 && len(up.Hooks) == 0 {
			runtimes = []string{"pi"}
		}
	} else {
		if pkg := parsePiNpmPackageName(src); pkg != "" {
			name = pkg
		}
		runtimes = []string{"pi"}
	}

	return domain.ManagedPlugin{
		ID:          Slugify(name),
		Name:        name,
		Version:     version,
		Description: desc,
		Path:        installedDir,
		Source:      src,
		Format:      domain.PluginFormatPi,
		Origin:      domain.OriginKephal,
		Enabled:     true,
		Runtimes:    runtimes,
	}, nil
}

// UpdatePiPackage updates an installed Pi package strictly inside `<dataDir>/extensions/pi-store/`.
func UpdatePiPackage(ctx context.Context, dataDir, piExe, source, existingPath string, cfgEnv []domain.EnvVar) (domain.ManagedPlugin, error) {
	src := strings.TrimSpace(source)
	if src == "" || !isRemotePiPackageSource(src) {
		return domain.ManagedPlugin{}, fmt.Errorf("%w: only remote npm/git Pi packages support in-place updates", domain.ErrInvalid)
	}
	storeDir := PiPackageStoreDir(dataDir)
	if storeDir == "" {
		return domain.ManagedPlugin{}, fmt.Errorf("%w: data directory is required", domain.ErrInvalid)
	}
	if _, err := piCLIExecutor(ctx, piExe, storeDir, []string{"update", src, "--no-approve"}, cfgEnv); err != nil {
		return domain.ManagedPlugin{}, err
	}
	installedDir := resolveInstalledPiPackageDir(storeDir, src)
	if installedDir == "" {
		installedDir = existingPath
	}
	up, ok := InspectPluginDir(installedDir, domain.OriginKephal)
	name := filepath.Base(installedDir)
	version, desc := "", ""
	if ok {
		name = up.Item.Name
		version = up.Item.Version
		desc = up.Item.Description
	}
	return domain.ManagedPlugin{
		ID:          Slugify(name),
		Name:        name,
		Version:     version,
		Description: desc,
		Path:        installedDir,
		Source:      src,
		Format:      domain.PluginFormatPi,
		Origin:      domain.OriginKephal,
		Enabled:     true,
	}, nil
}

// RemovePiPackage removes a Pi package strictly inside Kephal's isolated store
// (`<dataDir>/extensions/pi-store/`), NEVER touching host `~/.pi/agent`.
func RemovePiPackage(ctx context.Context, dataDir, piExe, source, pluginPath string, cfgEnv []domain.EnvVar) error {
	storeDir := PiPackageStoreDir(dataDir)
	if storeDir == "" {
		return nil
	}
	if !isInsideDir(storeDir, pluginPath) {
		return nil
	}
	if src := strings.TrimSpace(source); src != "" && isRemotePiPackageSource(src) {
		_, _ = piCLIExecutor(ctx, piExe, storeDir, []string{"remove", src, "--no-approve"}, cfgEnv)
	}
	// Ensure directory is cleaned up strictly within pi-store if `pi remove` left anything behind.
	if isInsideDir(storeDir, pluginPath) {
		_ = os.RemoveAll(pluginPath)
	}
	return nil
}

// scanHostPiPlugins performs a strictly read-only scan of host `~/.pi/agent` extensions
// and installed packages so users can selectively privatize/import them into Kephal.
func scanHostPiPlugins(home string, addCandidate func(path string, origin domain.ExtensionOrigin, source string)) {
	piAgentDir := filepath.Join(home, ".pi", "agent")

	// 1. `~/.pi/agent/extensions/*.ts|js|mjs` and `~/.pi/agent/extensions/*/`
	extDir := filepath.Join(piAgentDir, "extensions")
	if entries, err := os.ReadDir(extDir); err == nil {
		names := make([]string, 0, len(entries))
		for _, e := range entries {
			if !strings.HasPrefix(e.Name(), ".") {
				names = append(names, e.Name())
			}
		}
		sort.Strings(names)
		for _, name := range names {
			full := filepath.Join(extDir, name)
			st, err := os.Stat(full)
			if err != nil {
				continue
			}
			if st.IsDir() || isPiExtensionFile(name) {
				addCandidate(full, domain.OriginHostPi, "")
			}
		}
	}

	// 2. `~/.pi/agent/settings.json` -> `packages` and `extensions`
	raw, err := os.ReadFile(filepath.Join(piAgentDir, "settings.json"))
	if err != nil {
		return
	}
	var cfg struct {
		Packages   []json.RawMessage `json:"packages"`
		Extensions []string          `json:"extensions"`
	}
	if json.Unmarshal(raw, &cfg) != nil {
		return
	}

	for _, rawPkg := range cfg.Packages {
		var src string
		if json.Unmarshal(rawPkg, &src) != nil {
			var obj struct {
				Source string `json:"source"`
			}
			if json.Unmarshal(rawPkg, &obj) == nil {
				src = obj.Source
			}
		}
		src = strings.TrimSpace(src)
		if src == "" {
			continue
		}
		if isRemotePiPackageSource(src) {
			if resolved := resolveInstalledPiPackageDir(piAgentDir, src); resolved != "" {
				addCandidate(resolved, domain.OriginHostPi, src)
			}
			continue
		}
		localPath := resolvePiHostLocalPath(src, piAgentDir, home)
		if localPath != "" {
			addCandidate(localPath, domain.OriginHostPi, "")
		}
	}

	for _, rawExt := range cfg.Extensions {
		s := strings.TrimSpace(rawExt)
		if s == "" || strings.HasPrefix(s, "!") || strings.HasPrefix(s, "-") {
			continue
		}
		s = strings.TrimPrefix(s, "+")
		if strings.HasPrefix(strings.ToLower(s), "builtin:") || strings.ContainsAny(s, "*?") {
			continue
		}
		if localPath := resolvePiHostLocalPath(s, piAgentDir, home); localPath != "" {
			addCandidate(localPath, domain.OriginHostPi, "")
		}
	}
}

func resolvePiHostLocalPath(raw, baseDir, home string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if strings.HasPrefix(s, "~/") || strings.HasPrefix(s, `~\`) {
		if home != "" {
			s = filepath.Join(home, s[2:])
		}
	} else if !filepath.IsAbs(s) {
		s = filepath.Join(baseDir, s)
	}
	clean := filepath.Clean(s)
	if _, err := os.Stat(clean); err != nil {
		return ""
	}
	return clean
}
