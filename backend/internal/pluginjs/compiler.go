package pluginjs

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"github.com/MoeForge/moejs"
	"github.com/MoeForge/moejs/node"
)

const (
	virtualSDKSpecifier = "kephal:sdk"
	maxPluginSourceSize = 2 << 20 // 2 MiB per module file
	maxPluginModuleScan = 64
)

var (
	virtualSDKOnce sync.Once
	virtualSDKMod  *moejs.Module
	virtualSDKErr  error
)

// virtualSDKModule returns the immutable ES module for `import { ... } from "kephal:sdk"`.
// It forwards reads dynamically to globalThis.kephal (injected per sandbox runtime according
// to the plugin's declared permissions) so one compiled module serves every plugin safely.
func virtualSDKModule() (*moejs.Module, error) {
	virtualSDKOnce.Do(func() {
		const src = `
const root = globalThis.kephal || {};
export const plugin = root.plugin || {};
export const context = root.context || {};
export const kv = root.kv || {
  get() { throw new Error("permission denied: kv"); },
  set() { throw new Error("permission denied: kv"); },
  delete() { throw new Error("permission denied: kv"); },
  keys() { throw new Error("permission denied: kv"); },
};
export const ui = root.ui || {
  toast() { throw new Error("permission denied: ui:toast"); },
  setBadge() { throw new Error("permission denied: ui:badge"); },
  clearBadge() { throw new Error("permission denied: ui:badge"); },
};
export default root;
`
		virtualSDKMod, virtualSDKErr = moejs.Compile(virtualSDKSpecifier, src)
	})
	return virtualSDKMod, virtualSDKErr
}

type compiledBundle struct {
	manifest *Manifest
	stamp    string
	entryMod *moejs.Module
	importer *moejs.Importer
}

func compileSourceFile(displayName, absPath string) (*moejs.Module, error) {
	st, err := os.Stat(absPath)
	if err != nil {
		return nil, err
	}
	if st.IsDir() {
		return nil, fmt.Errorf("module path %q is a directory", displayName)
	}
	if st.Size() > maxPluginSourceSize {
		return nil, fmt.Errorf("module %q exceeds %d byte source limit", displayName, maxPluginSourceSize)
	}
	raw, err := os.ReadFile(absPath)
	if err != nil {
		return nil, err
	}
	ext := strings.ToLower(filepath.Ext(absPath))
	if ext == ".ts" || ext == ".mts" {
		return moejs.CompileTS(displayName, string(raw))
	}
	return moejs.Compile(displayName, string(raw))
}

func computeBundleStamp(rootDir string) string {
	h := sha256.New()
	var files []string
	_ = filepath.WalkDir(rootDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			name := d.Name()
			if name == ".git" || name == "node_modules" {
				return filepath.SkipDir
			}
			return nil
		}
		ext := strings.ToLower(filepath.Ext(d.Name()))
		if d.Name() == "plugin.json" || ext == ".ts" || ext == ".mts" || ext == ".js" || ext == ".mjs" {
			files = append(files, path)
			if len(files) >= maxPluginModuleScan {
				return fs.SkipAll
			}
		}
		return nil
	})
	sort.Strings(files)
	for _, f := range files {
		if st, err := os.Stat(f); err == nil {
			rel, _ := filepath.Rel(rootDir, f)
			fmt.Fprintf(h, "%s|%d|%d\n", filepath.ToSlash(rel), st.Size(), st.ModTime().UnixNano())
		}
	}
	return hex.EncodeToString(h.Sum(nil))
}

// resolveRelativeModule resolves a relative ES module specifier (e.g. "./helpers.ts" or "./helpers")
// strictly inside pluginRoot, preventing any path traversal outside the plugin bundle.
func resolveRelativeModule(pluginRoot, referrerRel, specifier string) (displayRel, absPath string, err error) {
	spec := strings.TrimSpace(specifier)
	if !strings.HasPrefix(spec, "./") && !strings.HasPrefix(spec, "../") {
		return "", "", fmt.Errorf("unsupported module specifier %q (only relative imports, %q, and node:fs/buffer are allowed)", spec, virtualSDKSpecifier)
	}
	baseDir := ""
	if referrerRel != "" && referrerRel != virtualSDKSpecifier {
		baseDir = filepath.Dir(filepath.FromSlash(referrerRel))
		if baseDir == "." {
			baseDir = ""
		}
	}
	candidateRel := filepath.ToSlash(filepath.Join(baseDir, filepath.FromSlash(spec)))
	tryRels := []string{candidateRel}
	if filepath.Ext(candidateRel) == "" {
		tryRels = append(tryRels,
			candidateRel+".ts",
			candidateRel+".js",
			candidateRel+".mts",
			candidateRel+".mjs",
			candidateRel+"/index.ts",
			candidateRel+"/index.js",
		)
	}
	for _, rel := range tryRels {
		abs, cerr := resolveContainedPath(pluginRoot, rel)
		if cerr != nil {
			continue
		}
		if st, serr := os.Stat(abs); serr == nil && !st.IsDir() {
			cleanRel, _ := filepath.Rel(pluginRoot, abs)
			return filepath.ToSlash(cleanRel), abs, nil
		}
	}
	return "", "", fmt.Errorf("cannot resolve module %q inside plugin %q", spec, filepath.Base(pluginRoot))
}

// buildBundle compiles and links a plugin's ES module graph once, returning an immutable
// compiledBundle safe for concurrent loading across isolated moejs runtimes.
func buildBundle(pluginDir string) (*compiledBundle, error) {
	manifest, ok, err := ParseManifest(pluginDir)
	if err != nil {
		return nil, err
	}
	if !ok || manifest == nil {
		return nil, fmt.Errorf("no moejs script manifest in %s", pluginDir)
	}
	stamp := computeBundleStamp(manifest.RootDir)

	var modMu sync.Mutex
	compiled := make(map[string]*moejs.Module, 8)
	entryMod, err := compileSourceFile(manifest.EntryRel, manifest.EntryAbs)
	if err != nil {
		return nil, fmt.Errorf("compile %s: %w", manifest.EntryRel, err)
	}
	compiled[manifest.EntryRel] = entryMod

	hostResolve := func(referrer moejs.Referrer, specifier string) (*moejs.Module, error) {
		if specifier == virtualSDKSpecifier || specifier == "kephal" {
			return virtualSDKModule()
		}
		refName := ""
		if referrer != nil {
			refName = referrer.Name()
		}
		rel, abs, rerr := resolveRelativeModule(manifest.RootDir, refName, specifier)
		if rerr != nil {
			return nil, rerr
		}
		modMu.Lock()
		if m, exists := compiled[rel]; exists {
			modMu.Unlock()
			return m, nil
		}
		modMu.Unlock()

		m, cerr := compileSourceFile(rel, abs)
		if cerr != nil {
			return nil, cerr
		}
		modMu.Lock()
		if existing, exists := compiled[rel]; exists {
			modMu.Unlock()
			return existing, nil
		}
		compiled[rel] = m
		modMu.Unlock()
		return m, nil
	}

	wrappedResolve := node.Resolver(hostResolve)
	linked, err := moejs.Link(entryMod, wrappedResolve)
	if err != nil {
		return nil, fmt.Errorf("link %s: %w", manifest.EntryRel, err)
	}

	hostImporter := &moejs.Importer{
		Resolve: hostResolve,
	}
	return &compiledBundle{
		manifest: manifest,
		stamp:    stamp,
		entryMod: linked,
		importer: node.Importer(hostImporter),
	}, nil
}
