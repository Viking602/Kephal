package runtime

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"unicode"

	"kephal/internal/domain"
)

// SplitArgs splits a command-line argument string into argv tokens without invoking a shell.
// Supports single-quoted strings, double-quoted strings, and backslash escapes before quotes
// while preserving literal Windows backslashes in paths like C:\Users\dev\tool.exe.
func SplitArgs(raw string) ([]string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, nil
	}
	var args []string
	var cur strings.Builder
	inToken := false
	var quote rune

	runes := []rune(raw)
	for i := 0; i < len(runes); i++ {
		r := runes[i]
		switch {
		case quote != 0:
			if r == quote {
				quote = 0
			} else if quote == '"' && r == '\\' && i+1 < len(runes) && (runes[i+1] == '"' || runes[i+1] == '\\') {
				i++
				cur.WriteRune(runes[i])
			} else {
				cur.WriteRune(r)
			}
		case unicode.IsSpace(r):
			if inToken {
				args = append(args, cur.String())
				cur.Reset()
				inToken = false
			}
		case r == '\'' || r == '"':
			quote = r
			inToken = true
		case r == '\\' && i+1 < len(runes) && (runes[i+1] == '"' || runes[i+1] == '\''):
			i++
			cur.WriteRune(runes[i])
			inToken = true
		default:
			cur.WriteRune(r)
			inToken = true
		}
	}
	if quote != 0 {
		return nil, fmt.Errorf("unclosed %c quote in extra arguments", quote)
	}
	if inToken {
		args = append(args, cur.String())
	}
	return args, nil
}

// FormatCommand renders an executable and argv slice into a clean, readable single-line command preview.
func FormatCommand(exe string, args []string) string {
	parts := make([]string, 0, len(args)+1)
	if exe != "" {
		parts = append(parts, quoteDisplayArg(exe))
	}
	for _, a := range args {
		parts = append(parts, quoteDisplayArg(a))
	}
	return strings.Join(parts, " ")
}

func quoteDisplayArg(s string) string {
	if s == "" {
		return `""`
	}
	needsQuote := false
	for _, r := range s {
		if unicode.IsSpace(r) || strings.ContainsRune(`"'{}[]|&;<>()$`, r) {
			needsQuote = true
			break
		}
	}
	if !needsQuote {
		return s
	}
	if !strings.ContainsRune(s, '\'') && !strings.ContainsRune(s, '\\') {
		return "'" + s + "'"
	}
	escaped := strings.ReplaceAll(s, `"`, `\"`)
	return `"` + escaped + `"`
}

// BuildEnv constructs a child process environment by filtering stripped keys
// from base and applying user-supplied overrides (replacing matching keys case-insensitively).
// Non-PTY child processes never inherit OSC7577_TOKEN (Design 8.4 Role 2).
func BuildEnv(base []string, strip []string, extra []domain.EnvVar) []string {
	blocked := make(map[string]struct{}, len(strip)+1)
	blocked["OSC7577_TOKEN"] = struct{}{}
	for _, k := range strip {
		blocked[strings.ToUpper(strings.TrimSpace(k))] = struct{}{}
	}
	override := make(map[string]struct{}, len(extra))
	cleanExtra := make([]domain.EnvVar, 0, len(extra))
	for _, kv := range extra {
		k := strings.TrimSpace(kv.Key)
		if k == "" || strings.Contains(k, "=") {
			continue
		}
		upper := strings.ToUpper(k)
		if _, skip := blocked[upper]; skip {
			continue
		}
		override[upper] = struct{}{}
		cleanExtra = append(cleanExtra, domain.EnvVar{Key: k, Value: kv.Value})
	}
	out := make([]string, 0, len(base)+len(cleanExtra))
	for _, entry := range base {
		name, _, _ := strings.Cut(entry, "=")
		upper := strings.ToUpper(name)
		if _, skip := blocked[upper]; skip {
			continue
		}
		if _, replaced := override[upper]; replaced {
			continue
		}
		out = append(out, entry)
	}
	for _, kv := range cleanExtra {
		out = append(out, kv.Key+"="+kv.Value)
	}
	return out
}

// WithDefaultEnv appends each default KEY=VALUE to env when KEY is not already
// present (matched case-insensitively), so explicit user/system settings win.
func WithDefaultEnv(env []string, defaults ...domain.EnvVar) []string {
	if len(defaults) == 0 {
		return env
	}
	out := env
	for _, d := range defaults {
		key := strings.TrimSpace(d.Key)
		if key == "" {
			continue
		}
		found := false
		for _, kv := range out {
			name, _, _ := strings.Cut(kv, "=")
			if strings.EqualFold(name, key) {
				found = true
				break
			}
		}
		if !found {
			out = append(out, key+"="+d.Value)
		}
	}
	return out
}

// EnvKeys returns the ordered list of configured custom environment variable names.
func EnvKeys(extra []domain.EnvVar) []string {
	if len(extra) == 0 {
		return nil
	}
	keys := make([]string, 0, len(extra))
	for _, kv := range extra {
		if k := strings.TrimSpace(kv.Key); k != "" {
			keys = append(keys, k)
		}
	}
	return keys
}

// ParseEnvLines parses KEY=VALUE lines (ignoring blank lines and # comments).
func ParseEnvLines(text string) ([]domain.EnvVar, error) {
	lines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	var out []domain.EnvVar
	for idx, raw := range lines {
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, val, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("line %d: expected KEY=VALUE", idx+1)
		}
		key = strings.TrimSpace(key)
		if key == "" {
			return nil, fmt.Errorf("line %d: empty environment variable name", idx+1)
		}
		for i, r := range key {
			valid := (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || r == '_' || (i > 0 && r >= '0' && r <= '9')
			if !valid {
				return nil, fmt.Errorf("line %d: invalid environment variable name %q", idx+1, key)
			}
		}
		out = append(out, domain.EnvVar{Key: key, Value: strings.TrimSpace(val)})
	}
	return out, nil
}

// FormatEnvLines serializes EnvVar slices into newline-separated KEY=VALUE lines.
func FormatEnvLines(vars []domain.EnvVar) string {
	if len(vars) == 0 {
		return ""
	}
	var b strings.Builder
	for i, kv := range vars {
		if i > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(kv.Key)
		b.WriteByte('=')
		b.WriteString(kv.Value)
	}
	return b.String()
}

// ValidateConfig checks whether a RuntimeConfig has syntactically valid fields.
func ValidateConfig(cfg domain.RuntimeConfig) error {
	if !domain.ValidPermissionMode(cfg.Mode) {
		return fmt.Errorf("%w: unsupported permission mode %q", domain.ErrInvalid, cfg.Mode)
	}
	if !domain.ValidEffortLevel(cfg.Effort) {
		return fmt.Errorf("%w: unsupported effort level %q", domain.ErrInvalid, cfg.Effort)
	}
	if !domain.ValidServiceTier(cfg.ServiceTier) {
		return fmt.Errorf("%w: unsupported service tier %q", domain.ErrInvalid, cfg.ServiceTier)
	}
	if len(cfg.Executable) > 512 || len(cfg.Model) > 128 || len(cfg.ExtraArgs) > 2048 {
		return fmt.Errorf("%w: runtime configuration field exceeds length limit", domain.ErrInvalid)
	}
	if _, err := SplitArgs(cfg.ExtraArgs); err != nil {
		return fmt.Errorf("%w: %v", domain.ErrInvalid, err)
	}
	if len(cfg.Env) > 64 {
		return fmt.Errorf("%w: too many environment variables", domain.ErrInvalid)
	}
	for _, kv := range cfg.Env {
		key := strings.TrimSpace(kv.Key)
		if key == "" || len(key) > 128 || len(kv.Value) > 4096 || strings.Contains(key, "=") {
			return errors.Join(domain.ErrInvalid, fmt.Errorf("invalid environment variable %q", kv.Key))
		}
	}
	return nil
}

// NewUUIDv4 generates an RFC 4122 version-4 UUID string (Dim wire IDs, Claude
// --session-id for interactive CLI tabs).
func NewUUIDv4() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		binary.BigEndian.Uint32(b[0:4]),
		binary.BigEndian.Uint16(b[4:6]),
		binary.BigEndian.Uint16(b[6:8]),
		binary.BigEndian.Uint16(b[8:10]),
		b[10:16],
	), nil
}
