package tern

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"

	"github.com/MoeForge/moego/json"
)

// PackageSource identifies where a workflow or node plugin package was resolved from.
const (
	SourceExplicit = "explicit"
	SourceProject  = "project"
	SourceGlobal   = "global"
	SourceBuiltin  = "builtin"
)

// ErrPackageNotFound is returned when a workflow or node plugin target cannot be found.
var ErrPackageNotFound = errors.New("dag package not found")

// ErrPackageUntrusted is returned when an explicit project package is not trusted.
var ErrPackageUntrusted = errors.New("dag package is not trusted")

// UntrustedPackage records a project-level package skipped during catalog resolution.
type UntrustedPackage struct {
	Kind    string   `json:"kind"` // "flow" | "node"
	ID      string   `json:"id"`
	Dir     string   `json:"dir"`
	Reason  string   `json:"reason"`
	Runners []string `json:"runners,omitempty"`
	Scripts []string `json:"scripts,omitempty"`
}

func makeUntrustedPackage(kind, id, dir, reason string) UntrustedPackage {
	runners, scripts, _ := InspectPackageForTrust(dir)
	return UntrustedPackage{
		Kind:    kind,
		ID:      id,
		Dir:     dir,
		Reason:  reason,
		Runners: runners,
		Scripts: scripts,
	}
}

// InspectPackageForTrust scans a flow or node package directory to report all
// declared runners and executable/script filenames for interactive trust review.
func InspectPackageForTrust(pkgDir string) (runners []string, scripts []string, err error) {
	addRunner := func(r string) {
		r = strings.TrimSpace(r)
		if r != "" && !slices.Contains(runners, r) {
			runners = append(runners, r)
		}
	}
	addScript := func(s string) {
		s = strings.TrimSpace(s)
		if s != "" && !slices.Contains(scripts, s) {
			scripts = append(scripts, s)
		}
	}

	if raw, rerr := os.ReadFile(filepath.Join(pkgDir, "flow.json")); rerr == nil {
		var wf DAGWorkflow
		if jerr := json.Unmarshal(raw, &wf); jerr != nil {
			return nil, nil, fmt.Errorf("invalid flow.json: %w", jerr)
		}
		for _, n := range wf.Nodes {
			addRunner(n.Runner)
		}
	}
	if raw, rerr := os.ReadFile(filepath.Join(pkgDir, "node.json")); rerr == nil {
		var np NodePlugin
		if jerr := json.Unmarshal(raw, &np); jerr != nil {
			return nil, nil, fmt.Errorf("invalid node.json: %w", jerr)
		}
		if rt := strings.TrimSpace(np.Runner.Runtime); rt != "" {
			addRunner(rt)
		} else {
			addRunner(np.Runner.Kind)
		}
		if np.ScriptName != "" {
			addScript(filepath.Base(np.ScriptName))
		}
		for _, arg := range np.Runner.Command {
			base := filepath.Base(arg)
			if base != "" && base != "." && base != ".." {
				if _, serr := os.Stat(filepath.Join(pkgDir, base)); serr == nil {
					addScript(base)
				}
			}
		}
	}
	entries, derr := os.ReadDir(pkgDir)
	if derr != nil {
		return nil, nil, derr
	}
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		name := ent.Name()
		lower := strings.ToLower(name)
		if lower == "flow.json" || lower == "node.json" || lower == "flow.md" || lower == "node.md" {
			continue
		}
		info, ierr := ent.Info()
		isExec := ierr == nil && (info.Mode()&0o111) != 0
		ext := filepath.Ext(lower)
		if isExec || ext == ".sh" || ext == ".py" || ext == ".js" || ext == ".ts" || ext == ".ps1" || ext == ".bat" || ext == ".cmd" {
			addScript(name)
		}
	}
	sort.Strings(runners)
	sort.Strings(scripts)
	return runners, scripts, nil
}

// FlowPackage describes a resolved workflow package and its origin metadata.
type FlowPackage struct {
	Workflow     DAGWorkflow `json:"workflow"`
	Source       string      `json:"source"`
	Dir          string      `json:"dir,omitempty"`
	FilePath     string      `json:"file_path,omitempty"`
	ContractPath string      `json:"contract_path,omitempty"`
	ContractMD   string      `json:"contract_md,omitempty"`
	Trusted      bool        `json:"trusted"`
	MCPTool      bool        `json:"mcp_tool,omitempty"`
	Summary      string      `json:"summary,omitempty"`
}

// NodePackage describes a resolved node plugin package and its origin metadata.
type NodePackage struct {
	Plugin       NodePlugin `json:"plugin"`
	Source       string     `json:"source"`
	Dir          string     `json:"dir,omitempty"`
	FilePath     string     `json:"file_path,omitempty"`
	ContractPath string     `json:"contract_path,omitempty"`
	ContractMD   string     `json:"contract_md,omitempty"`
	Trusted      bool       `json:"trusted"`
	MCPTool      bool       `json:"mcp_tool,omitempty"`
	Summary      string     `json:"summary,omitempty"`
}

// Catalog holds the merged visible workflows and node plugins for a workspace,
// along with any project-level packages skipped due to missing trust.
type Catalog struct {
	Flows            []FlowPackage      `json:"flows"`
	Nodes            []NodePackage      `json:"nodes"`
	SkippedUntrusted []UntrustedPackage `json:"skipped_untrusted,omitempty"`
}

// isExplicitPackagePath reports whether target specifies a filesystem path
// rather than a symbolic package ID.
func isExplicitPackagePath(target string) bool {
	t := strings.TrimSpace(target)
	if t == "" {
		return false
	}
	return strings.HasPrefix(t, ".") || strings.ContainsAny(t, "/\\") || filepath.IsAbs(t)
}

// safePackageScriptPath validates that scriptName is a plain filename within pkgDir
// and does not escape pkgDir via path separators or traversal.
func safePackageScriptPath(pkgDir, scriptName string) (string, error) {
	raw := strings.TrimSpace(scriptName)
	if raw == "" {
		return "", errors.New("script name is empty")
	}
	if strings.ContainsAny(raw, "/\\") || raw == "." || raw == ".." || filepath.Base(raw) != raw {
		return "", fmt.Errorf("script path %q escapes package directory", scriptName)
	}
	absDir, err := filepath.Abs(pkgDir)
	if err != nil {
		return "", err
	}
	candidate := filepath.Join(absDir, raw)
	rel, err := filepath.Rel(absDir, candidate)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return "", fmt.Errorf("script path %q escapes package directory", scriptName)
	}
	return candidate, nil
}

// checkProjectTrust is overridden in dag_trust.go (T2.3).
var checkProjectTrust = func(dataDir, pkgDir string) (bool, string, error) {
	return true, "", nil
}

// parseContractMetaHook is populated in dag_contract.go (T2.2).
var parseContractMetaHook = func(raw string) (mcpTool bool, summary string) {
	return false, ""
}

func resolveExplicitPath(target, projectRoot string) (string, error) {
	clean := filepath.Clean(strings.TrimSpace(target))
	if !filepath.IsAbs(clean) && strings.TrimSpace(projectRoot) != "" {
		clean = filepath.Join(projectRoot, clean)
	}
	return filepath.Abs(clean)
}

func isPathUnderDir(targetPath, baseDir string) bool {
	if strings.TrimSpace(targetPath) == "" || strings.TrimSpace(baseDir) == "" {
		return false
	}
	absTarget, err1 := filepath.Abs(targetPath)
	absBase, err2 := filepath.Abs(baseDir)
	if err1 != nil || err2 != nil {
		return false
	}
	rel, err := filepath.Rel(absBase, absTarget)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && !filepath.IsAbs(rel))
}

func loadFlowFromPath(path string, source string, trusted bool) (FlowPackage, error) {
	info, err := os.Stat(path)
	if err != nil {
		return FlowPackage{}, err
	}
	var (
		flowFile string
		pkgDir   string
	)
	if info.IsDir() {
		pkgDir = path
		flowFile = filepath.Join(path, "flow.json")
	} else {
		flowFile = path
		if strings.EqualFold(filepath.Base(path), "flow.json") {
			pkgDir = filepath.Dir(path)
		}
	}
	raw, err := os.ReadFile(flowFile)
	if err != nil {
		return FlowPackage{}, err
	}
	var wf DAGWorkflow
	if err := json.Unmarshal(raw, &wf); err != nil {
		return FlowPackage{}, fmt.Errorf("parse %s: %w", flowFile, err)
	}
	if strings.TrimSpace(wf.ID) == "" {
		if pkgDir != "" {
			wf.ID = sanitizeWorkflowID(filepath.Base(pkgDir))
		} else {
			wf.ID = sanitizeWorkflowID(strings.TrimSuffix(filepath.Base(flowFile), filepath.Ext(flowFile)))
		}
	}
	if wf.Edges == nil {
		wf.Edges = []DAGEdge{}
	}
	if wf.Nodes == nil {
		wf.Nodes = []DAGNode{}
	}
	pkg := FlowPackage{
		Workflow: wf,
		Source:   source,
		Dir:      pkgDir,
		FilePath: flowFile,
		Trusted:  trusted,
	}
	if pkgDir != "" {
		contractPath := filepath.Join(pkgDir, "FLOW.md")
		if mdRaw, merr := os.ReadFile(contractPath); merr == nil {
			pkg.ContractPath = contractPath
			pkg.ContractMD = string(mdRaw)
			pkg.MCPTool, pkg.Summary = parseContractMetaHook(pkg.ContractMD)
		}
	}
	if pkg.Summary == "" {
		pkg.Summary = strings.TrimSpace(wf.Description)
	}
	return pkg, nil
}

func loadNodeFromDir(pkgDir string, source string, trusted bool) (NodePackage, error) {
	info, err := os.Stat(pkgDir)
	if err != nil {
		return NodePackage{}, err
	}
	nodeFile := pkgDir
	if info.IsDir() {
		nodeFile = filepath.Join(pkgDir, "node.json")
	} else {
		pkgDir = filepath.Dir(pkgDir)
	}
	raw, err := os.ReadFile(nodeFile)
	if err != nil {
		return NodePackage{}, err
	}
	var np NodePlugin
	if err := json.Unmarshal(raw, &np); err != nil {
		return NodePackage{}, fmt.Errorf("parse %s: %w", nodeFile, err)
	}
	if strings.TrimSpace(np.ID) == "" {
		np.ID = sanitizeWorkflowID(filepath.Base(pkgDir))
	}
	np.PluginDir = pkgDir
	if strings.TrimSpace(np.ScriptName) != "" {
		scriptPath, serr := safePackageScriptPath(pkgDir, np.ScriptName)
		if serr != nil {
			return NodePackage{}, serr
		}
		if np.ScriptBody == "" {
			if sraw, rerr := os.ReadFile(scriptPath); rerr == nil {
				np.ScriptBody = string(sraw)
			}
		}
	}
	pkg := NodePackage{
		Plugin:   np,
		Source:   source,
		Dir:      pkgDir,
		FilePath: nodeFile,
		Trusted:  trusted,
	}
	contractPath := filepath.Join(pkgDir, "NODE.md")
	if mdRaw, merr := os.ReadFile(contractPath); merr == nil {
		pkg.ContractPath = contractPath
		pkg.ContractMD = string(mdRaw)
		pkg.MCPTool, pkg.Summary = parseContractMetaHook(pkg.ContractMD)
	}
	if pkg.Summary == "" {
		pkg.Summary = strings.TrimSpace(np.Description)
	}
	return pkg, nil
}

// ResolveFlow resolves a workflow target using the 4-tier order:
// 1. Explicit path, 2. Project `.kephal/flows/<id>/`, 3. Global `<dataDir>/workflows/<id>/`
// (or legacy `<id>.json`), 4. Built-in workflows.
func ResolveFlow(dataDir, target, projectRoot string) (FlowPackage, []UntrustedPackage, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return FlowPackage{}, nil, fmt.Errorf("%w: empty flow target", ErrPackageNotFound)
	}

	// 1. Explicit filesystem path.
	if isExplicitPackagePath(t) {
		absPath, err := resolveExplicitPath(t, projectRoot)
		if err != nil {
			return FlowPackage{}, nil, err
		}
		if projectRoot != "" && isPathUnderDir(absPath, filepath.Join(projectRoot, ".kephal")) {
			checkDir := absPath
			if fi, serr := os.Stat(absPath); serr == nil && !fi.IsDir() {
				checkDir = filepath.Dir(absPath)
			}
			trusted, reason, terr := checkProjectTrust(dataDir, checkDir)
			if terr != nil {
				return FlowPackage{}, nil, terr
			}
			if !trusted {
				skipped := makeUntrustedPackage("flow", sanitizeWorkflowID(filepath.Base(checkDir)), checkDir, reason)
				return FlowPackage{}, []UntrustedPackage{skipped}, fmt.Errorf("%w: %s (%s)", ErrPackageUntrusted, checkDir, reason)
			}
		}
		pkg, err := loadFlowFromPath(absPath, SourceExplicit, true)
		if err != nil {
			if os.IsNotExist(err) {
				return FlowPackage{}, nil, fmt.Errorf("%w: %s", ErrPackageNotFound, absPath)
			}
			return FlowPackage{}, nil, err
		}
		return pkg, nil, nil
	}

	id := sanitizeWorkflowID(t)
	if id == "" {
		return FlowPackage{}, nil, fmt.Errorf("%w: invalid flow ID %q", ErrPackageNotFound, target)
	}

	var skipped []UntrustedPackage

	// 2. Project-level directory: <projectRoot>/.kephal/flows/<id>/
	if strings.TrimSpace(projectRoot) != "" {
		projDir := filepath.Join(projectRoot, ".kephal", "flows", id)
		if _, err := os.Stat(filepath.Join(projDir, "flow.json")); err == nil {
			trusted, reason, terr := checkProjectTrust(dataDir, projDir)
			if terr != nil {
				return FlowPackage{}, skipped, terr
			}
			if !trusted {
				skipped = append(skipped, makeUntrustedPackage("flow", id, projDir, reason))
			} else {
				pkg, lerr := loadFlowFromPath(projDir, SourceProject, true)
				if lerr != nil {
					return FlowPackage{}, skipped, lerr
				}
				return pkg, skipped, nil
			}
		}
	}

	// 3. Global directory: <dataDir>/workflows/<id>/flow.json then legacy <id>.json.
	if strings.TrimSpace(dataDir) != "" {
		wfDir := filepath.Join(dataDir, "workflows")
		pkgDir := filepath.Join(wfDir, id)
		if _, err := os.Stat(filepath.Join(pkgDir, "flow.json")); err == nil {
			pkg, lerr := loadFlowFromPath(pkgDir, SourceGlobal, true)
			if lerr != nil {
				return FlowPackage{}, skipped, lerr
			}
			return pkg, skipped, nil
		}
		legacyFile := filepath.Join(wfDir, id+".json")
		if _, err := os.Stat(legacyFile); err == nil {
			pkg, lerr := loadFlowFromPath(legacyFile, SourceGlobal, true)
			if lerr != nil {
				return FlowPackage{}, skipped, lerr
			}
			return pkg, skipped, nil
		}
	}

	// 4. Built-in workflows.
	if wf, ok := BuiltinDAGWorkflow(id); ok {
		return FlowPackage{
			Workflow: wf,
			Source:   SourceBuiltin,
			Trusted:  true,
			Summary:  strings.TrimSpace(wf.Description),
		}, skipped, nil
	}

	return FlowPackage{}, skipped, fmt.Errorf("%w: flow %q", ErrPackageNotFound, target)
}

// ResolveNodePlugin resolves a node plugin target using the 4-tier order:
// 1. Explicit path, 2. Project `.kephal/nodes/<id>/`, 3. Global `<dataDir>/nodes/<id>/`,
// 4. Built-in node plugins.
func ResolveNodePlugin(dataDir, target, projectRoot string) (NodePackage, []UntrustedPackage, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return NodePackage{}, nil, fmt.Errorf("%w: empty node target", ErrPackageNotFound)
	}

	// 1. Explicit filesystem path.
	if isExplicitPackagePath(t) {
		absPath, err := resolveExplicitPath(t, projectRoot)
		if err != nil {
			return NodePackage{}, nil, err
		}
		if projectRoot != "" && isPathUnderDir(absPath, filepath.Join(projectRoot, ".kephal")) {
			checkDir := absPath
			if fi, serr := os.Stat(absPath); serr == nil && !fi.IsDir() {
				checkDir = filepath.Dir(absPath)
			}
			trusted, reason, terr := checkProjectTrust(dataDir, checkDir)
			if terr != nil {
				return NodePackage{}, nil, terr
			}
			if !trusted {
				skipped := makeUntrustedPackage("node", sanitizeWorkflowID(filepath.Base(checkDir)), checkDir, reason)
				return NodePackage{}, []UntrustedPackage{skipped}, fmt.Errorf("%w: %s (%s)", ErrPackageUntrusted, checkDir, reason)
			}
		}
		pkg, err := loadNodeFromDir(absPath, SourceExplicit, true)
		if err != nil {
			if os.IsNotExist(err) {
				return NodePackage{}, nil, fmt.Errorf("%w: %s", ErrPackageNotFound, absPath)
			}
			return NodePackage{}, nil, err
		}
		return pkg, nil, nil
	}

	id := sanitizeWorkflowID(t)
	if id == "" {
		return NodePackage{}, nil, fmt.Errorf("%w: invalid node ID %q", ErrPackageNotFound, target)
	}

	var skipped []UntrustedPackage

	// 2. Project-level directory: <projectRoot>/.kephal/nodes/<id>/
	if strings.TrimSpace(projectRoot) != "" {
		projDir := filepath.Join(projectRoot, ".kephal", "nodes", id)
		if _, err := os.Stat(filepath.Join(projDir, "node.json")); err == nil {
			trusted, reason, terr := checkProjectTrust(dataDir, projDir)
			if terr != nil {
				return NodePackage{}, skipped, terr
			}
			if !trusted {
				skipped = append(skipped, makeUntrustedPackage("node", id, projDir, reason))
			} else {
				pkg, lerr := loadNodeFromDir(projDir, SourceProject, true)
				if lerr != nil {
					return NodePackage{}, skipped, lerr
				}
				return pkg, skipped, nil
			}
		}
	}

	// 3. Global directory: <dataDir>/nodes/<id>/
	if strings.TrimSpace(dataDir) != "" {
		globDir := filepath.Join(dataDir, "nodes", id)
		if _, err := os.Stat(filepath.Join(globDir, "node.json")); err == nil {
			pkg, lerr := loadNodeFromDir(globDir, SourceGlobal, true)
			if lerr != nil {
				return NodePackage{}, skipped, lerr
			}
			return pkg, skipped, nil
		}
	}

	// 4. Built-in node plugins.
	for _, bp := range BuiltinNodePlugins() {
		if bp.ID == id {
			return NodePackage{
				Plugin:  bp,
				Source:  SourceBuiltin,
				Trusted: true,
				Summary: strings.TrimSpace(bp.Description),
			}, skipped, nil
		}
	}

	return NodePackage{}, skipped, fmt.Errorf("%w: node plugin %q", ErrPackageNotFound, target)
}

// ListCatalog merges built-in, global, and trusted project-level flows and node
// plugins, reporting any untrusted project packages in SkippedUntrusted.
func ListCatalog(dataDir, projectRoot string) Catalog {
	var cat Catalog

	flowMap := make(map[string]FlowPackage)
	var flowOrder []string
	putFlow := func(fp FlowPackage) {
		id := fp.Workflow.ID
		if id == "" {
			return
		}
		if _, exists := flowMap[id]; !exists {
			flowOrder = append(flowOrder, id)
		}
		flowMap[id] = fp
	}

	// Built-in flows first.
	for _, id := range []string{"pr_merge", "bug_fix", "feature"} {
		if wf, ok := BuiltinDAGWorkflow(id); ok {
			putFlow(FlowPackage{
				Workflow: wf,
				Source:   SourceBuiltin,
				Trusted:  true,
				Summary:  strings.TrimSpace(wf.Description),
			})
		}
	}

	// Global flows: legacy `<id>.json` then package dir `<id>/flow.json`.
	if strings.TrimSpace(dataDir) != "" {
		wfDir := filepath.Join(dataDir, "workflows")
		if entries, err := os.ReadDir(wfDir); err == nil {
			for _, ent := range entries {
				if ent.IsDir() || !strings.HasSuffix(ent.Name(), ".json") {
					continue
				}
				if fp, lerr := loadFlowFromPath(filepath.Join(wfDir, ent.Name()), SourceGlobal, true); lerr == nil {
					putFlow(fp)
				}
			}
			for _, ent := range entries {
				if !ent.IsDir() {
					continue
				}
				pkgDir := filepath.Join(wfDir, ent.Name())
				if fp, lerr := loadFlowFromPath(pkgDir, SourceGlobal, true); lerr == nil {
					putFlow(fp)
				}
			}
		}
	}

	// Project flows: <projectRoot>/.kephal/flows/<id>/
	if strings.TrimSpace(projectRoot) != "" {
		projFlowsDir := filepath.Join(projectRoot, ".kephal", "flows")
		if entries, err := os.ReadDir(projFlowsDir); err == nil {
			for _, ent := range entries {
				if !ent.IsDir() {
					continue
				}
				id := sanitizeWorkflowID(ent.Name())
				if id == "" {
					continue
				}
				pkgDir := filepath.Join(projFlowsDir, ent.Name())
				if _, err := os.Stat(filepath.Join(pkgDir, "flow.json")); err != nil {
					continue
				}
				trusted, reason, terr := checkProjectTrust(dataDir, pkgDir)
				if terr != nil || !trusted {
					if reason == "" && terr != nil {
						reason = terr.Error()
					}
					cat.SkippedUntrusted = append(cat.SkippedUntrusted, makeUntrustedPackage("flow", id, pkgDir, reason))
					continue
				}
				if fp, lerr := loadFlowFromPath(pkgDir, SourceProject, true); lerr == nil {
					putFlow(fp)
				}
			}
		}
	}

	// Keep builtins in fixed starter order; sort non-builtins by ID.
	builtinFlowSet := map[string]bool{"pr_merge": true, "bug_fix": true, "feature": true}
	var customFlowIDs []string
	for _, id := range flowOrder {
		if builtinFlowSet[id] {
			cat.Flows = append(cat.Flows, flowMap[id])
		} else {
			customFlowIDs = append(customFlowIDs, id)
		}
	}
	sort.Strings(customFlowIDs)
	for _, id := range customFlowIDs {
		cat.Flows = append(cat.Flows, flowMap[id])
	}

	// Nodes: Built-in <- Global <- Project.
	nodeMap := make(map[string]NodePackage)
	var builtinNodeIDs []string
	builtinNodeSet := make(map[string]bool)
	for _, bp := range BuiltinNodePlugins() {
		builtinNodeIDs = append(builtinNodeIDs, bp.ID)
		builtinNodeSet[bp.ID] = true
		nodeMap[bp.ID] = NodePackage{
			Plugin:  bp,
			Source:  SourceBuiltin,
			Trusted: true,
			Summary: strings.TrimSpace(bp.Description),
		}
	}

	if strings.TrimSpace(dataDir) != "" {
		nodesDir := filepath.Join(dataDir, "nodes")
		if entries, err := os.ReadDir(nodesDir); err == nil {
			for _, ent := range entries {
				if !ent.IsDir() {
					continue
				}
				pkgDir := filepath.Join(nodesDir, ent.Name())
				if np, lerr := loadNodeFromDir(pkgDir, SourceGlobal, true); lerr == nil {
					nodeMap[np.Plugin.ID] = np
				}
			}
		}
	}

	if strings.TrimSpace(projectRoot) != "" {
		projNodesDir := filepath.Join(projectRoot, ".kephal", "nodes")
		if entries, err := os.ReadDir(projNodesDir); err == nil {
			for _, ent := range entries {
				if !ent.IsDir() {
					continue
				}
				id := sanitizeWorkflowID(ent.Name())
				if id == "" {
					continue
				}
				pkgDir := filepath.Join(projNodesDir, ent.Name())
				if _, err := os.Stat(filepath.Join(pkgDir, "node.json")); err != nil {
					continue
				}
				trusted, reason, terr := checkProjectTrust(dataDir, pkgDir)
				if terr != nil || !trusted {
					if reason == "" && terr != nil {
						reason = terr.Error()
					}
					cat.SkippedUntrusted = append(cat.SkippedUntrusted, makeUntrustedPackage("node", id, pkgDir, reason))
					continue
				}
				if np, lerr := loadNodeFromDir(pkgDir, SourceProject, true); lerr == nil {
					nodeMap[np.Plugin.ID] = np
				}
			}
		}
	}

	for _, id := range builtinNodeIDs {
		cat.Nodes = append(cat.Nodes, nodeMap[id])
	}
	var customNodeIDs []string
	for id := range nodeMap {
		if !builtinNodeSet[id] {
			customNodeIDs = append(customNodeIDs, id)
		}
	}
	sort.Strings(customNodeIDs)
	for _, id := range customNodeIDs {
		cat.Nodes = append(cat.Nodes, nodeMap[id])
	}

	return cat
}

// ResolveFlow resolves a flow target using the Manager's dataDir.
func (m *Manager) ResolveFlow(target, projectRoot string) (FlowPackage, []UntrustedPackage, error) {
	return ResolveFlow(m.dataDir, target, projectRoot)
}

// ResolveNodePlugin resolves a node plugin target using the Manager's dataDir.
func (m *Manager) ResolveNodePlugin(target, projectRoot string) (NodePackage, []UntrustedPackage, error) {
	return ResolveNodePlugin(m.dataDir, target, projectRoot)
}

// ListCatalog lists merged visible flows and nodes using the Manager's dataDir.
func (m *Manager) ListCatalog(projectRoot string) Catalog {
	return ListCatalog(m.dataDir, projectRoot)
}
