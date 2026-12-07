package workspace

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"os/exec"
	goruntime "runtime"
	"strings"
	"time"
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
		"\n$kephalSucceeded = $?\nif ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; if (-not $kephalSucceeded) { exit 1 }\nexit 0"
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
	for {
		select {
		case <-ctx.Done():
			return "", -1, false, ctx.Err()
		case c, ok := <-controls:
			if !ok {
				goto startProc
			}
			if c.Kind == "cancel" {
				return "", -1, true, nil
			}
		default:
			goto startProc
		}
	}
startProc:
	cmd, err := checkCommand(cwd, text)
	if err != nil {
		return "", -1, false, err
	}
	reader, writer, err := platform.OpenChildOutputPipe()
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
waitLoop:
	for {
		select {
		case err = <-wait:
			break waitLoop
		case <-ctx.Done():
			child.Stop()
			_ = <-wait
			err = ctx.Err()
			break waitLoop
		case c, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			if c.Kind == "cancel" {
				child.Stop()
				_ = <-wait
				interrupted = true
				break waitLoop
			}
		}
	}
	drainTimer := time.NewTimer(500 * time.Millisecond)
	select {
	case output = <-done:
		drainTimer.Stop()
	case <-drainTimer.C:
		_ = reader.Close()
		select {
		case output = <-done:
		case <-time.After(250 * time.Millisecond):
		}
	}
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

// VerifyWithEnv executes a shell verification command with an optional custom
// environment, additionally reporting whether the child was killed by a signal.
func VerifyWithEnv(ctx context.Context, cwd, text string, env []string, controls <-chan agent.Control, update func(string)) (output string, exitCode int, interrupted bool, signaled bool, err error) {
	select {
	case <-ctx.Done():
		return "", -1, false, false, ctx.Err()
	case <-controls:
		return "", -1, true, false, nil
	default:
	}
	cmd, err := checkCommand(cwd, text)
	if err != nil {
		return "", -1, false, false, err
	}
	if len(env) > 0 {
		cmd.Env = env
	}
	return runVerifyCmd(ctx, cmd, controls, update)
}

// VerifyArgvWithEnv executes an explicit executable and argument list without
// invoking a shell, using an optional custom environment.
func VerifyArgvWithEnv(ctx context.Context, cwd string, argv []string, env []string, controls <-chan agent.Control, update func(string)) (output string, exitCode int, interrupted bool, signaled bool, err error) {
	select {
	case <-ctx.Done():
		return "", -1, false, false, ctx.Err()
	case <-controls:
		return "", -1, true, false, nil
	default:
	}
	if len(argv) == 0 || strings.TrimSpace(argv[0]) == "" {
		return "", -1, false, false, errors.New("empty command argv")
	}
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Dir = cwd
	if len(env) > 0 {
		cmd.Env = env
	}
	return runVerifyCmd(ctx, cmd, controls, update)
}

// verifyStopDrain bounds how long a stopped command's output pipe is drained.
const verifyStopDrain = 2 * time.Second

func runVerifyCmd(ctx context.Context, cmd *exec.Cmd, controls <-chan agent.Control, update func(string)) (output string, exitCode int, interrupted bool, signaled bool, err error) {
	reader, writer, err := platform.OpenChildOutputPipe()
	if err != nil {
		return "", -1, false, false, err
	}
	defer reader.Close()
	cmd.Stdout, cmd.Stderr = writer, writer
	platform.Hide(cmd)
	child, err := platform.Start(cmd)
	_ = writer.Close()
	if err != nil {
		return "", -1, false, false, err
	}
	wait := make(chan error, 1)
	done := make(chan string, 1)
	go func() {
		buf := make([]byte, 8192)
		var tail []byte
		for {
			n, rerr := reader.Read(buf)
			if n > 0 {
				tail = append(tail, buf[:n]...)
				if len(tail) > 256<<10 {
					tail = append(tail[:0], tail[len(tail)-(256<<10):]...)
				}
				if update != nil {
					update(strings.ToValidUTF8(string(buf[:n]), "\uFFFD"))
				}
			}
			if rerr != nil {
				done <- strings.ToValidUTF8(string(tail), "\uFFFD")
				return
			}
		}
	}()
	go func() { wait <- child.Wait() }()
	stopped := true
	select {
	case err = <-wait:
		stopped = false
	case <-ctx.Done():
		child.Stop()
		_ = <-wait
		err = ctx.Err()
	case <-controls:
		child.Stop()
		_ = <-wait
		interrupted = true
	}
	if stopped {
		// A process that escaped the stopped tree may still hold the pipe;
		// do not let it keep a cancelled or timed-out node open.
		select {
		case output = <-done:
		case <-time.After(verifyStopDrain):
			_ = reader.Close()
			output = <-done
		}
	} else {
		output = <-done
	}
	var exitErr *exec.ExitError
	switch {
	case interrupted:
		return output, -1, true, false, nil
	case errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled):
		return output, -1, false, false, err
	case errors.As(err, &exitErr):
		sig := platform.WasSignaled(err)
		return output, exitErr.ExitCode(), false, sig, nil
	case errors.Is(err, io.EOF):
		return output, -1, false, false, errors.New("verification process ended without an exit status")
	default:
		return output, 0, false, false, err
	}
}
