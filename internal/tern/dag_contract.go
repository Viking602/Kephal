package tern

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// ContractDocument represents a parsed FLOW.md or NODE.md markdown contract.
type ContractDocument struct {
	HasFrontmatter bool
	Frontmatter    string
	Body           string
	MCPTool        bool
	Summary        string
}

type frontmatterEntry struct {
	key   string
	lines []string
}

func init() {
	parseContractMetaHook = func(raw string) (bool, string) {
		doc := ParseContractMarkdown(raw)
		return doc.MCPTool, doc.Summary
	}
}

// ParseContractMarkdown splits a FLOW.md or NODE.md file into its frontmatter
// and body, extracting mcp_tool and a short body summary without external YAML deps.
func ParseContractMarkdown(raw string) ContractDocument {
	norm := strings.ReplaceAll(raw, "\r\n", "\n")
	fm, body, hasFM := splitFrontmatter(norm)
	doc := ContractDocument{
		HasFrontmatter: hasFM,
		Frontmatter:    fm,
		Body:           body,
	}
	if hasFM {
		for _, ent := range parseFrontmatterEntries(fm) {
			if strings.EqualFold(ent.key, "mcp_tool") && len(ent.lines) > 0 {
				_, val, ok := strings.Cut(ent.lines[0], ":")
				if ok {
					val = strings.TrimSpace(strings.Trim(val, `"'`))
					doc.MCPTool = strings.EqualFold(val, "true")
				}
			}
		}
	}
	doc.Summary = extractMarkdownSummary(body)
	return doc
}

func splitFrontmatter(s string) (fm, body string, ok bool) {
	if !strings.HasPrefix(s, "---\n") && s != "---" {
		return "", s, false
	}
	rest := s[4:]
	lines := strings.Split(rest, "\n")
	for i, line := range lines {
		if strings.TrimSpace(line) == "---" {
			fm = strings.Join(lines[:i], "\n")
			body = strings.Join(lines[i+1:], "\n")
			return fm, body, true
		}
	}
	return "", s, false
}

func parseFrontmatterEntries(fm string) []frontmatterEntry {
	if strings.TrimSpace(fm) == "" {
		return nil
	}
	lines := strings.Split(fm, "\n")
	var entries []frontmatterEntry
	for _, line := range lines {
		isIndented := strings.HasPrefix(line, " ") || strings.HasPrefix(line, "\t")
		if !isIndented {
			trimmed := strings.TrimSpace(line)
			if trimmed == "" || strings.HasPrefix(trimmed, "#") {
				if len(entries) > 0 {
					entries[len(entries)-1].lines = append(entries[len(entries)-1].lines, line)
				}
				continue
			}
			if key, _, ok := strings.Cut(line, ":"); ok && strings.TrimSpace(key) != "" {
				entries = append(entries, frontmatterEntry{
					key:   strings.TrimSpace(key),
					lines: []string{line},
				})
				continue
			}
		}
		if len(entries) > 0 {
			entries[len(entries)-1].lines = append(entries[len(entries)-1].lines, line)
		}
	}
	return entries
}

func extractMarkdownSummary(body string) string {
	inCode := false
	var para []string
	for _, rawLine := range strings.Split(body, "\n") {
		line := strings.TrimSpace(rawLine)
		if strings.HasPrefix(line, "```") {
			inCode = !inCode
			continue
		}
		if inCode {
			continue
		}
		if line == "" {
			if len(para) > 0 {
				break
			}
			continue
		}
		if strings.HasPrefix(line, "#") {
			if len(para) > 0 {
				break
			}
			continue
		}
		para = append(para, line)
	}
	return strings.TrimSpace(strings.Join(para, " "))
}

// OutputPortConnected reports whether any edge (forward or back) leaves nodeID
// through port. An edge without FromPort binds every port of its source node.
func OutputPortConnected(edges []DAGEdge, nodeID, port string) bool {
	for _, e := range edges {
		if e.From == nodeID && edgeMatchesPorts(e, []string{port}) {
			return true
		}
	}
	return false
}

// WorkflowTerminalPorts computes the ordered union of terminal ports: declared
// output ports, on any node, that no edge leaves from. A node that selects such
// a port ends its branch there (rule 5), whether or not it has other out-edges.
func WorkflowTerminalPorts(wf DAGWorkflow) []string {
	var out []string
	for _, n := range wf.Nodes {
		for _, p := range n.Outputs {
			p = strings.TrimSpace(p)
			if p != "" && !slices.Contains(out, p) && !OutputPortConnected(wf.Edges, n.ID, p) {
				out = append(out, p)
			}
		}
	}
	return out
}

// SyncFlowMarkdown generates or updates FLOW.md content from wf.
// If existing is empty, a starter body is generated; otherwise existing
// hand-written frontmatter keys (such as mcp_tool) and the markdown body are preserved.
func SyncFlowMarkdown(existing string, wf DAGWorkflow) string {
	generatedKeys := map[string]bool{
		"id":             true,
		"name":           true,
		"inputs":         true,
		"terminal_ports": true,
		"success_ports":  true,
	}

	var preserved []frontmatterEntry
	body := ""
	hasExisting := strings.TrimSpace(existing) != ""
	if hasExisting {
		norm := strings.ReplaceAll(existing, "\r\n", "\n")
		fm, parsedBody, hasFM := splitFrontmatter(norm)
		if hasFM {
			for _, ent := range parseFrontmatterEntries(fm) {
				if !generatedKeys[strings.ToLower(ent.key)] {
					preserved = append(preserved, ent)
				}
			}
			body = parsedBody
		} else {
			body = "\n" + norm
		}
	} else {
		body = defaultFlowBody(wf)
	}

	var b strings.Builder
	b.WriteString("---\n")
	b.WriteString("id: " + formatYAMLScalar(wf.ID) + "\n")
	b.WriteString("name: " + formatYAMLScalar(wf.Name) + "\n")
	writeInputsYAML(&b, wf.Properties)
	b.WriteString("terminal_ports: " + formatYAMLStringList(WorkflowTerminalPorts(wf)) + "\n")
	if len(wf.SuccessPorts) > 0 {
		b.WriteString("success_ports: " + formatYAMLStringList(wf.SuccessPorts) + "\n")
	}
	for _, ent := range preserved {
		for _, line := range ent.lines {
			b.WriteString(line)
			b.WriteByte('\n')
		}
	}
	b.WriteString("---\n")
	if body != "" {
		b.WriteString(body)
		if !strings.HasSuffix(body, "\n") {
			b.WriteByte('\n')
		}
	}
	return b.String()
}

// SyncNodeMarkdown generates or updates NODE.md content from np.
// Existing hand-written frontmatter keys (such as mcp_tool) and body text are preserved.
func SyncNodeMarkdown(existing string, np NodePlugin) string {
	generatedKeys := map[string]bool{
		"id":      true,
		"name":    true,
		"runner":  true,
		"inputs":  true,
		"outputs": true,
	}

	var preserved []frontmatterEntry
	body := ""
	if strings.TrimSpace(existing) != "" {
		norm := strings.ReplaceAll(existing, "\r\n", "\n")
		fm, parsedBody, hasFM := splitFrontmatter(norm)
		if hasFM {
			for _, ent := range parseFrontmatterEntries(fm) {
				if !generatedKeys[strings.ToLower(ent.key)] {
					preserved = append(preserved, ent)
				}
			}
			body = parsedBody
		} else {
			body = "\n" + norm
		}
	} else {
		body = defaultNodeBody(np)
	}

	runnerLabel := strings.TrimSpace(np.Runner.Runtime)
	if runnerLabel == "" {
		runnerLabel = strings.TrimSpace(np.Runner.Kind)
	}

	var b strings.Builder
	b.WriteString("---\n")
	b.WriteString("id: " + formatYAMLScalar(np.ID) + "\n")
	b.WriteString("name: " + formatYAMLScalar(np.Name) + "\n")
	if runnerLabel != "" {
		b.WriteString("runner: " + formatYAMLScalar(runnerLabel) + "\n")
	}
	writeInputsYAML(&b, np.Properties)
	b.WriteString("outputs: " + formatYAMLStringList(np.Outputs) + "\n")
	for _, ent := range preserved {
		for _, line := range ent.lines {
			b.WriteString(line)
			b.WriteByte('\n')
		}
	}
	b.WriteString("---\n")
	if body != "" {
		b.WriteString(body)
		if !strings.HasSuffix(body, "\n") {
			b.WriteByte('\n')
		}
	}
	return b.String()
}

// SyncFlowContractFile updates or creates `<pkgDir>/FLOW.md` according to SyncFlowMarkdown.
func SyncFlowContractFile(pkgDir string, wf DAGWorkflow) error {
	path := filepath.Join(pkgDir, "FLOW.md")
	existing := ""
	if raw, err := os.ReadFile(path); err == nil {
		existing = string(raw)
	}
	content := SyncFlowMarkdown(existing, wf)
	return os.WriteFile(path, []byte(content), 0o600)
}

// SyncNodeContractFile updates or creates `<pkgDir>/NODE.md` according to SyncNodeMarkdown.
func SyncNodeContractFile(pkgDir string, np NodePlugin) error {
	path := filepath.Join(pkgDir, "NODE.md")
	existing := ""
	if raw, err := os.ReadFile(path); err == nil {
		existing = string(raw)
	}
	content := SyncNodeMarkdown(existing, np)
	return os.WriteFile(path, []byte(content), 0o600)
}

func defaultFlowBody(wf DAGWorkflow) string {
	title := strings.TrimSpace(wf.Name)
	if title == "" {
		title = wf.ID
	}
	desc := strings.TrimSpace(wf.Description)
	if desc == "" {
		desc = fmt.Sprintf("Bounded workflow %s.", wf.ID)
	}
	var b strings.Builder
	b.WriteString("\n# " + title + "\n\n")
	b.WriteString(desc + "\n\n")
	b.WriteString("## Usage\n\n")
	b.WriteString("```sh\n")
	b.WriteString(fmt.Sprintf("kephal flow run %s --goal \"<goal>\" --wait-timeout 0\n", wf.ID))
	b.WriteString("```\n")
	return b.String()
}

func defaultNodeBody(np NodePlugin) string {
	title := strings.TrimSpace(np.Name)
	if title == "" {
		title = np.ID
	}
	desc := strings.TrimSpace(np.Description)
	if desc == "" {
		desc = fmt.Sprintf("Reusable node plugin %s.", np.ID)
	}
	var b strings.Builder
	b.WriteString("\n# " + title + "\n\n")
	b.WriteString(desc + "\n\n")
	b.WriteString("## Usage\n\n")
	b.WriteString("```sh\n")
	b.WriteString(fmt.Sprintf("kephal node run %s --goal \"<goal>\" --wait-timeout 0\n", np.ID))
	b.WriteString("```\n")
	return b.String()
}

func writeInputsYAML(b *strings.Builder, props []NodeProperty) {
	if len(props) == 0 {
		b.WriteString("inputs: []\n")
		return
	}
	b.WriteString("inputs:\n")
	for _, p := range props {
		b.WriteString("  - name: " + formatYAMLScalar(p.Name) + "\n")
		if strings.TrimSpace(p.Type) != "" {
			b.WriteString("    type: " + formatYAMLScalar(p.Type) + "\n")
		}
		if strings.TrimSpace(p.Default) != "" {
			b.WriteString("    default: " + formatYAMLScalar(p.Default) + "\n")
		}
		if strings.TrimSpace(p.Label) != "" {
			b.WriteString("    description: " + formatYAMLScalar(p.Label) + "\n")
		}
	}
}

func formatYAMLStringList(items []string) string {
	if len(items) == 0 {
		return "[]"
	}
	parts := make([]string, len(items))
	for i, it := range items {
		parts[i] = formatYAMLScalar(it)
	}
	return "[" + strings.Join(parts, ", ") + "]"
}

func formatYAMLScalar(s string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return `""`
	}
	needsQuote := strings.ContainsAny(s, ":#[]{},&*!|>'\"%@`\n") ||
		strings.HasPrefix(s, "-") || strings.HasPrefix(s, " ") || strings.HasSuffix(s, " ")
	if !needsQuote {
		return s
	}
	escaped := strings.ReplaceAll(s, `\`, `\\`)
	escaped = strings.ReplaceAll(escaped, `"`, `\"`)
	escaped = strings.ReplaceAll(escaped, "\n", `\n`)
	return `"` + escaped + `"`
}
