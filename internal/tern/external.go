package tern

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"vortex/internal/domain"
)

// ExternalLaunchResult describes an externally spawned terminal session.
type ExternalLaunchResult struct {
	HostID      string `json:"host_id"`
	HostLabel   string `json:"host_label"`
	ShellLabel  string `json:"shell_label"`
	PID         int    `json:"pid,omitempty"`
	CommandLine string `json:"command_line"`
}

// HostDisplayLabel returns a concise human-readable label for a CLI terminal host ID.
func HostDisplayLabel(hostID string, zh bool) string {
	switch strings.ToLower(strings.TrimSpace(hostID)) {
	case "", domain.CLITermHostBuiltin:
		if zh {
			return "内置 Ghostty VT"
		}
		return "Ghostty VT"
	case domain.CLITermHostTern:
		return "Tern"
	case domain.CLITermHostWT:
		return "Windows Terminal"
	case domain.CLITermHostWezTerm:
		return "WezTerm"
	case domain.CLITermHostAlacritty:
		return "Alacritty"
	case domain.CLITermHostKitty:
		return "Kitty"
	case domain.CLITermHostGhostty:
		return "Ghostty"
	case domain.CLITermHostITerm2:
		return "iTerm2"
	case domain.CLITermHostAppleTerm:
		if zh {
			return "macOS 终端"
		}
		return "Terminal.app"
	case domain.CLITermHostPowerShell:
		if zh {
			return "系统控制台"
		}
		return "Console"
	case domain.CLITermHostCustom:
		if zh {
			return "自定义终端"
		}
		return "Custom Terminal"
	default:
		return hostID
	}
}

// LaunchExternalTerminal opens a managed Agent CLI or Shell session inside an external
// terminal emulator selected by cfg.Host (wt, wezterm, alacritty, kitty, ghostty,
// iterm2, terminal, powershell, or custom).
func LaunchExternalTerminal(cfg domain.CLITerminalConfig, title, cwd string, agentCmd []string) (ExternalLaunchResult, error) {
	return LaunchExternalTerminalWithEnv(cfg, title, cwd, agentCmd, nil)
}

// LaunchExternalTerminalWithEnv opens a managed Agent CLI or Shell session inside an
// external terminal emulator, appending optional process-level environment overrides
// (without exposing secret values in command arguments).
func LaunchExternalTerminalWithEnv(cfg domain.CLITerminalConfig, title, cwd string, agentCmd, extraEnv []string) (ExternalLaunchResult, error) {
	cfg = domain.NormalizeCLITerminalConfig(cfg)
	sh := ResolveShell(cfg)
	if len(agentCmd) == 0 {
		agentCmd = BuildPlainShellCommand(cfg)
	}
	if strings.TrimSpace(title) == "" {
		title = "Vortex CLI"
	}

	exe, args, err := buildExternalTerminalExec(cfg, sh, title, cwd, agentCmd)
	if err != nil {
		return ExternalLaunchResult{}, err
	}

	cmd := exec.Command(exe, args...)
	if strings.TrimSpace(cwd) != "" {
		cmd.Dir = cwd
	}
	if len(extraEnv) > 0 {
		cmd.Env = append(os.Environ(), extraEnv...)
	}
	if err := cmd.Start(); err != nil {
		return ExternalLaunchResult{}, fmt.Errorf("launch %s: %w", HostDisplayLabel(cfg.Host, false), err)
	}
	pid := 0
	if cmd.Process != nil {
		pid = cmd.Process.Pid
		// Detach waiter so external terminal process never becomes a zombie.
		go func(c *exec.Cmd) { _ = c.Wait() }(cmd)
	}
	return ExternalLaunchResult{
		HostID:      cfg.Host,
		HostLabel:   HostDisplayLabel(cfg.Host, false),
		ShellLabel:  sh.Label,
		PID:         pid,
		CommandLine: formatCommandLine(exe, args),
	}, nil
}

func buildExternalTerminalExec(cfg domain.CLITerminalConfig, sh ResolvedShell, title, cwd string, agentCmd []string) (string, []string, error) {
	switch cfg.Host {
	case domain.CLITermHostWT:
		exe := findWindowsTerminal()
		if exe == "" {
			return "", nil, errors.New("未检测到 Windows Terminal (wt.exe)，请确认已安装或在设置中改选其他托管终端")
		}
		args := []string{"-w", "0", "new-tab", "--title", title}
		if cwd != "" {
			args = append(args, "-d", cwd)
		}
		if len(agentCmd) > 0 {
			args = append(args, "--")
			args = append(args, agentCmd...)
		}
		return exe, args, nil

	case domain.CLITermHostWezTerm:
		exe := findExecutable("wezterm.exe", "wezterm")
		if exe == "" && runtime.GOOS == "darwin" {
			exe = findMacBundleBinary("WezTerm", "wezterm")
		}
		if exe == "" {
			return "", nil, errors.New("未检测到 WezTerm，请确认已安装 WezTerm")
		}
		args := []string{"start"}
		if cwd != "" {
			args = append(args, "--cwd", cwd)
		}
		if len(agentCmd) > 0 {
			args = append(args, "--")
			args = append(args, agentCmd...)
		}
		return exe, args, nil

	case domain.CLITermHostAlacritty:
		exe := findExecutable("alacritty.exe", "alacritty")
		if exe == "" && runtime.GOOS == "darwin" {
			exe = findMacBundleBinary("Alacritty", "alacritty")
		}
		if exe == "" {
			return "", nil, errors.New("未检测到 Alacritty，请确认已安装 Alacritty")
		}
		args := []string{"--title", title}
		if cwd != "" {
			args = append(args, "--working-directory", cwd)
		}
		if len(agentCmd) > 0 {
			args = append(args, "-e")
			args = append(args, agentCmd...)
		}
		return exe, args, nil

	case domain.CLITermHostKitty:
		exe := findExecutable("kitty")
		if exe == "" && runtime.GOOS == "darwin" {
			exe = findMacBundleBinary("kitty", "kitty")
		}
		if exe == "" {
			return "", nil, errors.New("未检测到 Kitty，请确认已安装 Kitty")
		}
		args := []string{"--title", title}
		if cwd != "" {
			args = append(args, "--directory", cwd)
		}
		args = append(args, agentCmd...)
		return exe, args, nil

	case domain.CLITermHostGhostty:
		exe := findMacBundleBinary("Ghostty", "ghostty")
		if exe == "" {
			return "", nil, errors.New("未检测到 Ghostty 终端程序")
		}
		var args []string
		if cwd != "" {
			args = append(args, "--working-directory="+cwd)
		}
		if len(agentCmd) > 0 {
			args = append(args, "-e")
			args = append(args, agentCmd...)
		}
		return exe, args, nil

	case domain.CLITermHostITerm2:
		if runtime.GOOS != "darwin" {
			return "", nil, errors.New("iTerm2 仅支持 macOS")
		}
		line := buildMacShellCommandLine(cwd, agentCmd)
		script := fmt.Sprintf(`tell application "iTerm"
	activate
	if (count of windows) = 0 then
		create window with default profile command %q
	else
		tell current window
			create tab with default profile command %q
		end tell
	end if
end tell`, line, line)
		return "osascript", []string{"-e", script}, nil

	case domain.CLITermHostAppleTerm:
		if runtime.GOOS != "darwin" {
			return "", nil, errors.New("Terminal.app 仅支持 macOS")
		}
		line := buildMacShellCommandLine(cwd, agentCmd)
		script := fmt.Sprintf(`tell application "Terminal"
	activate
	do script %q
end tell`, line)
		return "osascript", []string{"-e", script}, nil

	case domain.CLITermHostPowerShell:
		if runtime.GOOS != "windows" {
			return "", nil, errors.New("独立系统控制台窗口仅支持 Windows")
		}
		cmdExe := findWindowsCMD()
		if cmdExe == "" {
			cmdExe = "cmd.exe"
		}
		args := []string{"/c", "start", title}
		if cwd != "" {
			args = append(args, "/D", cwd)
		}
		args = append(args, agentCmd...)
		return cmdExe, args, nil

	case domain.CLITermHostCustom:
		exe := resolveCandidate(cfg.CustomHostPath)
		if exe == "" {
			return "", nil, errors.New("请先在「设置 → CLI 终端」填写有效的自定义终端可执行文件路径")
		}
		joinedCmd := formatCommandLine("", agentCmd)
		var args []string
		if strings.TrimSpace(cfg.CustomHostArgs) != "" {
			tokens := splitSimpleArgs(cfg.CustomHostArgs)
			hasCmdToken := false
			for _, tok := range tokens {
				if strings.Contains(tok, "{command}") {
					hasCmdToken = true
					if tok == "{command}" {
						args = append(args, agentCmd...)
						continue
					}
					tok = strings.ReplaceAll(tok, "{command}", joinedCmd)
				}
				tok = strings.ReplaceAll(tok, "{cwd}", cwd)
				tok = strings.ReplaceAll(tok, "{shell}", sh.Path)
				tok = strings.ReplaceAll(tok, "{title}", title)
				args = append(args, tok)
			}
			if !hasCmdToken && len(agentCmd) > 0 {
				args = append(args, agentCmd...)
			}
		} else if len(agentCmd) > 0 {
			args = append(args, agentCmd...)
		}
		return exe, args, nil

	default:
		return "", nil, fmt.Errorf("unsupported external terminal host %q", cfg.Host)
	}
}

func buildMacShellCommandLine(cwd string, agentCmd []string) string {
	var parts []string
	if strings.TrimSpace(cwd) != "" {
		parts = append(parts, "cd "+shellQuote(cwd))
	}
	if len(agentCmd) > 0 {
		quoted := make([]string, 0, len(agentCmd))
		for _, a := range agentCmd {
			quoted = append(quoted, shellQuote(a))
		}
		parts = append(parts, strings.Join(quoted, " "))
	}
	return strings.Join(parts, " && ")
}

func formatCommandLine(exe string, args []string) string {
	all := make([]string, 0, len(args)+1)
	if strings.TrimSpace(exe) != "" {
		all = append(all, filepath.Base(exe))
	}
	for _, a := range args {
		if strings.ContainsAny(a, " \t") {
			all = append(all, `"`+a+`"`)
		} else {
			all = append(all, a)
		}
	}
	return strings.Join(all, " ")
}
