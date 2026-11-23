package agy

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"akivli/internal/platform"
)

const (
	agyKeyringService = "gemini"
	agyKeyringUser    = "antigravity"
)

// agyEnvSignInKeys are environment overrides under which AGY authenticates via
// API key / ADC / Vertex rather than its stored Google OAuth sign-in.
var agyEnvSignInKeys = []string{
	"GEMINI_API_KEY",
	"GOOGLE_API_KEY",
	"AGY_ADC_AUTH",
	"GOOGLE_GENAI_USE_VERTEXAI",
}

type agySignInState string

const (
	agySignInPresent agySignInState = "present"
	agySignInMissing agySignInState = "missing"
	agySignInUnknown agySignInState = "unknown"
)

type agyStoredToken struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	Expiry       string `json:"expiry"`
	TokenType    string `json:"token_type"`
}

type agyStoredCredential struct {
	Token        *agyStoredToken `json:"token"`
	APIKey       string          `json:"api_key"`
	AuthMethod   string          `json:"auth_method"`
	IDTokenEmail string          `json:"id_token_email"`
}

type agyStoredSignIn struct {
	State      agySignInState
	Token      agyStoredToken
	AuthMethod string
	Email      string
	ExpiresAt  time.Time
	CanRenew   bool
	HasAccess  bool
}

func (s agyStoredSignIn) expiredAt(now time.Time) bool {
	return !s.ExpiresAt.IsZero() && !now.Before(s.ExpiresAt)
}

// decodeStoredAGYPayload decodes raw go-keyring / token-file payloads written by agy CLI.
func decodeStoredAGYPayload(raw string) (*agyStoredCredential, bool) {
	val := strings.TrimSpace(raw)
	if val == "" {
		return nil, false
	}
	switch {
	case strings.HasPrefix(val, "go-keyring-base64:"):
		b, err := base64.StdEncoding.DecodeString(strings.TrimSpace(val[len("go-keyring-base64:"):]))
		if err != nil {
			return nil, false
		}
		val = string(b)
	case strings.HasPrefix(val, "go-keyring-encoded:"):
		b, err := hex.DecodeString(strings.TrimSpace(val[len("go-keyring-encoded:"):]))
		if err != nil {
			return nil, false
		}
		val = string(b)
	}
	var cred agyStoredCredential
	if err := json.Unmarshal([]byte(val), &cred); err != nil {
		return nil, false
	}
	return &cred, true
}

// parseStoredAGYSignIn converts a raw stored credential string into structured sign-in metadata.
func parseStoredAGYSignIn(raw string) agyStoredSignIn {
	cred, ok := decodeStoredAGYPayload(raw)
	if !ok || cred == nil {
		return agyStoredSignIn{State: agySignInUnknown}
	}
	// API key mode does not use Google OAuth consumer quota.
	if strings.TrimSpace(cred.APIKey) != "" {
		return agyStoredSignIn{State: agySignInUnknown}
	}
	if cred.Token == nil {
		return agyStoredSignIn{State: agySignInUnknown}
	}
	tok := agyStoredToken{
		AccessToken:  strings.TrimSpace(cred.Token.AccessToken),
		RefreshToken: strings.TrimSpace(cred.Token.RefreshToken),
		Expiry:       strings.TrimSpace(cred.Token.Expiry),
		TokenType:    strings.TrimSpace(cred.Token.TokenType),
	}
	hasAccess := tok.AccessToken != ""
	canRenew := tok.RefreshToken != ""
	if !hasAccess && !canRenew {
		return agyStoredSignIn{State: agySignInMissing}
	}
	var exp time.Time
	if tok.Expiry != "" {
		if ts, err := time.Parse(time.RFC3339Nano, tok.Expiry); err == nil && ts.Year() > 1 {
			exp = ts
		} else if ts, err := time.Parse(time.RFC3339, tok.Expiry); err == nil && ts.Year() > 1 {
			exp = ts
		}
	}
	email := strings.TrimSpace(cred.IDTokenEmail)
	if len(email) > 200 {
		email = email[:200]
	}
	return agyStoredSignIn{
		State:      agySignInPresent,
		Token:      tok,
		AuthMethod: strings.TrimSpace(cred.AuthMethod),
		Email:      email,
		ExpiresAt:  exp,
		CanRenew:   canRenew,
		HasAccess:  hasAccess,
	}
}

func envLookup(env []string, key string) (string, bool) {
	want := key
	if runtime.GOOS == "windows" {
		want = strings.ToUpper(key)
	}
	for i := len(env) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(env[i], "=")
		if !ok {
			continue
		}
		if runtime.GOOS == "windows" {
			if strings.EqualFold(k, want) {
				return v, true
			}
		} else if k == want {
			return v, true
		}
	}
	return "", false
}

func agyHomeDir(env []string) string {
	if runtime.GOOS == "windows" {
		if h, ok := envLookup(env, "USERPROFILE"); ok && strings.TrimSpace(h) != "" {
			return strings.TrimSpace(h)
		}
	}
	if h, ok := envLookup(env, "HOME"); ok && strings.TrimSpace(h) != "" {
		return strings.TrimSpace(h)
	}
	if home, err := os.UserHomeDir(); err == nil {
		return home
	}
	return ""
}

func agyTokenFilePath(home string) string {
	if strings.TrimSpace(home) == "" {
		return ""
	}
	return filepath.Join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token")
}

func agyTokenFilePaths(env []string) []string {
	var paths []string
	add := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		for _, existing := range paths {
			if existing == p {
				return
			}
		}
		paths = append(paths, p)
	}
	if gh, ok := envLookup(env, "GEMINI_HOME"); ok && strings.TrimSpace(gh) != "" {
		add(filepath.Join(strings.TrimSpace(gh), "antigravity-cli", "antigravity-oauth-token"))
	}
	if home := agyHomeDir(env); home != "" {
		add(agyTokenFilePath(home))
	}
	return paths
}

func readAGYTokenFiles(paths []string) agyStoredSignIn {
	res := agyStoredSignIn{State: agySignInMissing}
	for _, p := range paths {
		cur := readAGYTokenFile(p)
		if cur.State == agySignInPresent {
			return cur
		}
		if cur.State == agySignInUnknown {
			res = cur
		}
	}
	return res
}

// readAGYStoredSignIn reads AGY CLI's locally stored Google sign-in without spawning `agy`
// and without ever modifying the stored credential. Mirrors magpie's agy-cli/signin.mjs,
// while still falling through to macOS Keychain / Windows Credential Manager when
// SSH_CONNECTION is set locally (e.g., loopback IDE/agent harnesses) and no token file exists.
func readAGYStoredSignIn(ctx context.Context, env []string) agyStoredSignIn {
	for _, k := range agyEnvSignInKeys {
		if v, ok := envLookup(env, k); ok && strings.TrimSpace(v) != "" {
			return agyStoredSignIn{State: agySignInUnknown}
		}
	}
	tokPaths := agyTokenFilePaths(env)

	// When SSH_CONNECTION is set, agy prefers file-backed OAuth token storage.
	// If a token file is present, use it immediately; otherwise fall through to the OS
	// keyring so local loopback SSH_CONNECTION harnesses still find the real sign-in.
	if ssh, ok := envLookup(env, "SSH_CONNECTION"); ok && strings.TrimSpace(ssh) != "" && len(tokPaths) > 0 {
		if f := readAGYTokenFiles(tokPaths); f.State == agySignInPresent {
			return f
		}
	}

	switch runtime.GOOS {
	case "darwin":
		raw, found, err := readDarwinKeychainAGY(ctx)
		if err == nil && found {
			return parseStoredAGYSignIn(raw)
		}
		if len(tokPaths) > 0 {
			if f := readAGYTokenFiles(tokPaths); f.State == agySignInPresent {
				return f
			}
		}
		if err == nil && !found {
			return agyStoredSignIn{State: agySignInMissing}
		}
		return agyStoredSignIn{State: agySignInUnknown}

	case "windows":
		raw, found, err := readWindowsCredentialAGY(ctx)
		if err == nil && found {
			return parseStoredAGYSignIn(raw)
		}
		if len(tokPaths) > 0 {
			if f := readAGYTokenFiles(tokPaths); f.State == agySignInPresent {
				return f
			}
		}
		if err == nil && !found {
			return agyStoredSignIn{State: agySignInMissing}
		}
		return agyStoredSignIn{State: agySignInUnknown}

	default:
		if len(tokPaths) > 0 {
			return readAGYTokenFiles(tokPaths)
		}
		return agyStoredSignIn{State: agySignInUnknown}
	}
}

func readAGYTokenFile(path string) agyStoredSignIn {
	b, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return agyStoredSignIn{State: agySignInMissing}
		}
		return agyStoredSignIn{State: agySignInUnknown}
	}
	return parseStoredAGYSignIn(string(b))
}

func readDarwinKeychainAGY(ctx context.Context) (string, bool, error) {
	readCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(readCtx, "/usr/bin/security", "find-generic-password",
		"-s", agyKeyringService, "-a", agyKeyringUser, "-w")
	platform.Hide(cmd)
	out, err := cmd.Output()
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) && exitErr.ExitCode() == 44 {
			// 44 = errSecItemNotFound
			return "", false, nil
		}
		return "", false, err
	}
	return strings.TrimSpace(string(out)), true, nil
}

const windowsAGYCredScript = `
$ErrorActionPreference = 'Stop'
Add-Type -Namespace AkiviliAgy -Name Cred -MemberDefinition @'
[DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool CredRead(string target, int type, int flags, out IntPtr cred);
[DllImport("advapi32.dll", EntryPoint = "CredFree")]
public static extern void CredFree(IntPtr cred);
'@
$p = [IntPtr]::Zero
if (-not [AkiviliAgy.Cred]::CredRead('gemini:antigravity', 1, 0, [ref]$p)) {
  $e = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
  if ($e -eq 1168) { 'MISSING' } else { "ERROR $e" }
  exit 0
}
try {
  $ptr = [IntPtr]::Size
  $sizeAt = 8 + 2 * $ptr + 8
  $blobAt = $sizeAt + 4
  if ($blobAt % $ptr) { $blobAt += $ptr - ($blobAt % $ptr) }
  $size = [Runtime.InteropServices.Marshal]::ReadInt32($p, $sizeAt)
  $blob = [Runtime.InteropServices.Marshal]::ReadIntPtr($p, $blobAt)
  $bytes = New-Object byte[] $size
  if ($size -gt 0) { [Runtime.InteropServices.Marshal]::Copy($blob, $bytes, 0, $size) }
  'OK ' + [Convert]::ToBase64String($bytes)
} finally { [AkiviliAgy.Cred]::CredFree($p) }
`

func readWindowsCredentialAGY(ctx context.Context) (string, bool, error) {
	readCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	cmd := exec.CommandContext(readCtx, "powershell.exe",
		"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", windowsAGYCredScript)
	platform.Hide(cmd)
	out, err := cmd.Output()
	if err != nil {
		return "", false, err
	}
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	last := ""
	if len(lines) > 0 {
		last = strings.TrimSpace(lines[len(lines)-1])
	}
	if last == "MISSING" {
		return "", false, nil
	}
	if b64, ok := strings.CutPrefix(last, "OK "); ok {
		b, derr := base64.StdEncoding.DecodeString(strings.TrimSpace(b64))
		if derr != nil {
			return "", false, derr
		}
		return string(b), true, nil
	}
	return "", false, errors.New("unexpected credential output")
}
