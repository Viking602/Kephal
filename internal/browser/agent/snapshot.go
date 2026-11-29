package agent

import (
	"encoding/json"
	"fmt"
	"strings"
)

// AXNode mirrors the subset of Chromium CDP Accessibility.AXNode fields needed to build
// a compact, LLM-friendly accessibility snapshot with stable element refs (e1, e2, ...).
type AXNode struct {
	NodeID           string        `json:"nodeId"`
	Ignored          bool          `json:"ignored"`
	Role             *AXValue      `json:"role"`
	Name             *AXValue      `json:"name"`
	Value            *AXValue      `json:"value"`
	Description      *AXValue      `json:"description"`
	Properties       []AXProperty  `json:"properties"`
	ChildIDs         []string      `json:"childIds"`
	BackendDOMNodeID int64         `json:"backendDOMNodeId"`
}

type AXValue struct {
	Type  string `json:"type"`
	Value any    `json:"value"`
}

type AXProperty struct {
	Name  string   `json:"name"`
	Value *AXValue `json:"value"`
}

// ElementRef maps a short ref token ("e1") to its Chromium backendDOMNodeId.
type ElementRef struct {
	Ref              string `json:"ref"`
	BackendDOMNodeID int64  `json:"backend_node_id"`
	Role             string `json:"role"`
	Name             string `json:"name,omitempty"`
}

// SnapshotResult holds the formatted accessibility outline and ref map.
type SnapshotResult struct {
	Text string                `json:"text"`
	Refs map[string]ElementRef `json:"refs"`
}

var interactiveRoles = map[string]bool{
	"button": true, "link": true, "textbox": true, "searchbox": true,
	"combobox": true, "checkbox": true, "radio": true, "switch": true,
	"menuitem": true, "menuitemcheckbox": true, "menuitemradio": true,
	"tab": true, "option": true, "slider": true, "spinbutton": true,
	"listbox": true, "treeitem": true,
}

var sensitiveHints = []string{
	"password", "passwd", "passcode", "secret", "token", "api key", "apikey",
	"credit card", "card number", "cvv", "cvc", "ssn", "otp", "one-time",
	"密码", "口令", "验证码", "密钥", "银行卡",
}

// BuildAXSnapshot parses CDP Accessibility.getFullAXTree JSON into a concise indented
// tree with stable element refs (e1, e2, ...) and automatic redaction of password /
// secret input values (matching opencode-rune's browser-pane/src/tools/snapshot).
func BuildAXSnapshot(raw json.RawMessage, maxNodes int) (*SnapshotResult, error) {
	var envelope struct {
		Nodes []AXNode `json:"nodes"`
	}
	if err := json.Unmarshal(raw, &envelope); err != nil {
		return nil, fmt.Errorf("decode AXTree: %w", err)
	}
	if maxNodes <= 0 {
		maxNodes = 400
	}
	byID := make(map[string]*AXNode, len(envelope.Nodes))
	for i := range envelope.Nodes {
		byID[envelope.Nodes[i].NodeID] = &envelope.Nodes[i]
	}
	if len(envelope.Nodes) == 0 {
		return &SnapshotResult{Text: "(empty page)", Refs: map[string]ElementRef{}}, nil
	}

	var b strings.Builder
	refs := make(map[string]ElementRef)
	refSeq := 0
	emitted := 0

	var walk func(id string, depth int)
	walk = func(id string, depth int) {
		if emitted >= maxNodes {
			return
		}
		n := byID[id]
		if n == nil {
			return
		}
		role := strings.ToLower(axStr(n.Role))
		name := strings.TrimSpace(axStr(n.Name))
		val := strings.TrimSpace(axStr(n.Value))

		keep := !n.Ignored && role != "" && role != "none" && role != "generic" && role != "inlinetextbox"
		if keep && (role == "statictext" && name == "") {
			keep = false
		}

		nextDepth := depth
		if keep {
			emitted++
			indent := strings.Repeat("  ", min(depth, 12))
			b.WriteString(indent)
			b.WriteString("- ")
			b.WriteString(role)
			if interactiveRoles[role] && n.BackendDOMNodeID > 0 {
				refSeq++
				refID := fmt.Sprintf("e%d", refSeq)
				refs[refID] = ElementRef{
					Ref:              refID,
					BackendDOMNodeID: n.BackendDOMNodeID,
					Role:             role,
					Name:             name,
				}
				b.WriteString(" [ref=")
				b.WriteString(refID)
				b.WriteByte(']')
			}
			if name != "" {
				b.WriteString(" ")
				b.WriteString(quoteCompact(name, 120))
			}
			if val != "" {
				if isSensitiveNode(n, role, name) {
					b.WriteString(` value="[REDACTED]"`)
				} else {
					b.WriteString(" value=")
					b.WriteString(quoteCompact(val, 120))
				}
			}
			for _, prop := range n.Properties {
				switch prop.Name {
				case "checked", "selected", "expanded", "disabled", "focused", "required":
					if axTruthy(prop.Value) {
						b.WriteByte(' ')
						b.WriteString(prop.Name)
					}
				}
			}
			b.WriteByte('\n')
			nextDepth = depth + 1
		}
		for _, cid := range n.ChildIDs {
			walk(cid, nextDepth)
		}
	}

	walk(envelope.Nodes[0].NodeID, 0)
	if emitted >= maxNodes {
		b.WriteString("... (snapshot truncated)\n")
	}
	return &SnapshotResult{
		Text: strings.TrimRight(b.String(), "\n"),
		Refs: refs,
	}, nil
}

func axStr(v *AXValue) string {
	if v == nil || v.Value == nil {
		return ""
	}
	switch s := v.Value.(type) {
	case string:
		return s
	default:
		return fmt.Sprintf("%v", s)
	}
}

func axTruthy(v *AXValue) bool {
	if v == nil || v.Value == nil {
		return false
	}
	switch x := v.Value.(type) {
	case bool:
		return x
	case string:
		return strings.EqualFold(x, "true") || strings.EqualFold(x, "mixed")
	default:
		return false
	}
}

func isSensitiveNode(n *AXNode, role, name string) bool {
	lowName := strings.ToLower(name)
	for _, hint := range sensitiveHints {
		if strings.Contains(lowName, hint) {
			return true
		}
	}
	for _, p := range n.Properties {
		if strings.EqualFold(p.Name, "inputType") && strings.EqualFold(axStr(p.Value), "password") {
			return true
		}
		if strings.EqualFold(p.Name, "autocomplete") {
			ac := strings.ToLower(axStr(p.Value))
			if strings.Contains(ac, "password") || strings.Contains(ac, "cc-") || strings.Contains(ac, "one-time") {
				return true
			}
		}
	}
	return role == "textbox" && strings.Contains(lowName, "pass")
}

func quoteCompact(s string, maxLen int) string {
	clean := strings.Join(strings.Fields(s), " ")
	if len(clean) > maxLen {
		clean = clean[:maxLen] + "…"
	}
	b, _ := json.Marshal(clean)
	return string(b)
}
