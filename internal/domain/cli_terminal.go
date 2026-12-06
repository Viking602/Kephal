package domain

import "strings"

// CLITerminalHost constants identify the managed terminal program/backend used by CLI Mode.
const (
	CLITermHostBuiltin    = "builtin"    // Kephal native Go multi-tab PTY terminal
	CLITermHostTern       = "tern"       // Host Tern persistent daemon + WebView portal
	CLITermHostWT         = "wt"         // Windows Terminal (wt.exe)
	CLITermHostWezTerm    = "wezterm"    // WezTerm
	CLITermHostAlacritty  = "alacritty"  // Alacritty
	CLITermHostKitty      = "kitty"      // Kitty
	CLITermHostGhostty    = "ghostty"    // Standalone Ghostty app
	CLITermHostITerm2     = "iterm2"     // macOS iTerm2
	CLITermHostAppleTerm  = "terminal"   // macOS Terminal.app
	CLITermHostPowerShell = "powershell" // External Windows PowerShell / pwsh window
	CLITermHostCustom     = "custom"     // User-specified custom terminal executable & args template
)

// CLIShell constants identify the shell launched inside CLI & session terminals.
const (
	CLIShellAuto       = "auto"
	CLIShellPwsh       = "pwsh"
	CLIShellPowerShell = "powershell"
	CLIShellGitBash    = "git-bash"
	CLIShellCMD        = "cmd"
	CLIShellWSL        = "wsl"
	CLIShellNushell    = "nushell"
	CLIShellZsh        = "zsh"
	CLIShellBash       = "bash"
	CLIShellFish       = "fish"
	CLIShellSh         = "sh"
	CLIShellCustom     = "custom"
)

// CLITerminalConfig persists user preferences for CLI Mode's managed terminal program and shell.
type CLITerminalConfig struct {
	Host            string `json:"host,omitempty"`              // builtin | tern | wt | wezterm | alacritty | kitty | ghostty | iterm2 | terminal | powershell | custom
	CustomHostPath  string `json:"custom_host_path,omitempty"`  // Executable path when Host == "custom"
	CustomHostArgs  string `json:"custom_host_args,omitempty"`  // Arg template when Host == "custom" ({cwd}, {shell}, {command}, {title})
	TernPath        string `json:"tern_path,omitempty"`         // Optional custom path to tern CLI binary
	Shell           string `json:"shell,omitempty"`             // auto | pwsh | powershell | git-bash | cmd | wsl | zsh | bash | fish | sh | custom
	CustomShellPath string `json:"custom_shell_path,omitempty"` // Executable path when Shell == "custom"
	CustomShellArgs string `json:"custom_shell_args,omitempty"` // Optional extra flags when Shell == "custom"
	ProgramResume   *bool  `json:"program_resume,omitempty"`    // OSC 7577 terminal program resume (default true)
}

// ProgramResumeEnabled reports whether OSC 7577 program resume is active (default true).
func (c CLITerminalConfig) ProgramResumeEnabled() bool {
	return c.ProgramResume == nil || *c.ProgramResume
}

// DefaultCLITerminalConfig returns clean defaults: native built-in terminal + auto OS shell.
func DefaultCLITerminalConfig() CLITerminalConfig {
	return CLITerminalConfig{
		Host:  CLITermHostBuiltin,
		Shell: CLIShellAuto,
	}
}

// NormalizeCLITerminalConfig trims and canonicalizes CLI terminal & shell preferences.
func NormalizeCLITerminalConfig(c CLITerminalConfig) CLITerminalConfig {
	c.Host = strings.ToLower(strings.TrimSpace(c.Host))
	c.CustomHostPath = strings.TrimSpace(c.CustomHostPath)
	c.CustomHostArgs = strings.TrimSpace(c.CustomHostArgs)
	c.TernPath = strings.TrimSpace(c.TernPath)
	c.Shell = strings.ToLower(strings.TrimSpace(c.Shell))
	c.CustomShellPath = strings.TrimSpace(c.CustomShellPath)
	c.CustomShellArgs = strings.TrimSpace(c.CustomShellArgs)

	switch c.Host {
	case "", "auto", "native", "embedded", CLITermHostBuiltin:
		c.Host = CLITermHostBuiltin
	case CLITermHostTern, CLITermHostWT, CLITermHostWezTerm, CLITermHostAlacritty,
		CLITermHostKitty, CLITermHostGhostty, CLITermHostITerm2, CLITermHostAppleTerm,
		CLITermHostPowerShell, CLITermHostCustom:
		// valid
	default:
		c.Host = CLITermHostBuiltin
	}

	switch c.Shell {
	case "", CLIShellAuto:
		c.Shell = CLIShellAuto
	case CLIShellPwsh, CLIShellPowerShell, CLIShellGitBash, CLIShellCMD, CLIShellWSL,
		CLIShellNushell, CLIShellZsh, CLIShellBash, CLIShellFish, CLIShellSh, CLIShellCustom:
		// valid
	case "gitbash":
		c.Shell = CLIShellGitBash
	case "nu":
		c.Shell = CLIShellNushell
	default:
		c.Shell = CLIShellAuto
	}
	return c
}

// CLITerminalHostOption describes one detected or selectable managed terminal program.
type CLITerminalHostOption struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	NameZH    string `json:"name_zh,omitempty"`
	Desc      string `json:"desc,omitempty"`
	DescZH    string `json:"desc_zh,omitempty"`
	Kind      string `json:"kind"` // "builtin" | "tern" | "external"
	Available bool   `json:"available"`
	Path      string `json:"path,omitempty"`
}

// CLIShellOption describes one detected or selectable shell executable.
type CLIShellOption struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	NameZH    string `json:"name_zh,omitempty"`
	Available bool   `json:"available"`
	Path      string `json:"path,omitempty"`
}

// CLITerminalCapabilities bundles the active CLI terminal config with detected host programs & shells.
type CLITerminalCapabilities struct {
	Config        CLITerminalConfig       `json:"config"`
	Hosts         []CLITerminalHostOption `json:"hosts"`
	Shells        []CLIShellOption        `json:"shells"`
	LaunchPreview string                  `json:"launch_preview,omitempty"`
}
