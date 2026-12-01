package workspace

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"os/exec"
	goruntime "runtime"
	"strings"
	"unicode/utf16"

	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

func checkCommand(cwd, text string) (*exec.Cmd, error) {
	if goruntime.GOOS != "windows" {
		cmd := exec.Command("/bin/sh", "-c", text)
		cmd.Dir = cwd
		return cmd, nil
	}
	pwsh, err := platform.FindExecutable("pwsh")
	if err != nil {
		pwsh, err = platform.FindExecutable("powershell")
	}
	if err != nil {
		return nil, err
	}
	script := "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n" +
		"$OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n" +
		"$PSDefaultParameterValues['*:Encoding'] = 'utf8'\n" +
		"$ProgressPreference = 'SilentlyContinue'\n$global:LASTEXITCODE = 0\n" + text +
		"\n$vortexSucceeded = $?\nif ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; if (-not $vortexSucceeded) { exit 1 }\nexit 0"
	units := utf16.Encode([]rune(script))
	bytes := make([]byte, len(units)*2)
	for i, u := range units {
		binary.LittleEndian.PutUint16(bytes[i*2:], u)
	}
	cmd := exec.Command(pwsh, "-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", base64.StdEncoding.EncodeToString(bytes))
	cmd.Dir = cwd
	return cmd, nil
}

func Verify(ctx context.Context, cwd, text string, controls <-chan agent.Control, update func(string)) (output string, exitCode int, interrupted bool, err error) {
	select {
	case <-ctx.Done():
		return "", -1, false, ctx.Err()
	case <-controls:
		return "", -1, true, nil
	default:
	}
	cmd, err := checkCommand(cwd, text)
	if err != nil {
		return "", -1, false, err
	}
	reader, writer, err := os.Pipe()
	if err != nil {
		return "", -1, false, err
	}
	defer reader.Close()
	cmd.Stdout, cmd.Stderr = writer, writer
	platform.Hide(cmd)
	child, err := platform.Start(cmd)
	_ = writer.Close()
	if err != nil {
		return "", -1, false, err
	}
	wait := make(chan error, 1)
	done := make(chan string, 1)
	go func() {
		buf := make([]byte, 8192)
		var tail []byte
		for {
			n, err := reader.Read(buf)
			if n > 0 {
				tail = append(tail, buf[:n]...)
				if len(tail) > 256<<10 {
					tail = append(tail[:0], tail[len(tail)-(256<<10):]...)
				}
				update(strings.ToValidUTF8(string(buf[:n]), "�"))
			}
			if err != nil {
				done <- strings.ToValidUTF8(string(tail), "�")
				return
			}
		}
	}()
	go func() { wait <- child.Wait() }()
	select {
	case err = <-wait:
	case <-ctx.Done():
		child.Stop()
		_ = <-wait
		err = ctx.Err()
	case <-controls:
		child.Stop()
		_ = <-wait
		interrupted = true
	}
	output = <-done
	var exitErr *exec.ExitError
	switch {
	case interrupted:
		return output, -1, true, nil
	case errors.As(err, &exitErr):
		return output, exitErr.ExitCode(), false, nil
	case errors.Is(err, io.EOF):
		return output, -1, false, errors.New("verification process ended without an exit status")
	default:
		return output, 0, false, err
	}
}
