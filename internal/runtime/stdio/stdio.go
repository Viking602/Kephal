package stdio

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"sync"
	"time"

	"akivli/internal/platform"
)

type Packet struct {
	JSON json.RawMessage
	Err  error
}

type Process struct {
	In      io.WriteCloser
	Packets <-chan Packet
	stop    func()
	done    <-chan struct{}
	exited  <-chan struct{}
	writeMu sync.Mutex
	waitErr error
}

const maxLine = 8 << 20

func Open(ctx context.Context, exe, cwd string, args []string, env []string) (*Process, error) {
	cmd := exec.Command(exe, args...)
	cmd.Dir, cmd.Env = cwd, env
	platform.Hide(cmd)
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	out, childOut, err := os.Pipe()
	if err != nil {
		in.Close()
		return nil, err
	}
	cmd.Stdout = childOut
	// The vendor's stderr may include auth/provider internals. Never merge it
	// into the JSON protocol or copy it into the persistent application log.
	cmd.Stderr = nil
	child, err := platform.Start(cmd)
	_ = childOut.Close()
	if err != nil {
		in.Close()
		out.Close()
		return nil, err
	}
	queue := make(chan Packet, 128)
	done := make(chan struct{})
	exited := make(chan struct{})
	runCtx, cancel := context.WithCancel(ctx)
	p := &Process{In: in, Packets: queue, done: done, exited: exited, stop: cancel}
	context.AfterFunc(runCtx, func() {
		child.Stop()
		_ = in.Close()
		_ = out.Close()
	})
	go func() {
		p.waitErr = child.Wait()
		close(exited)
	}()
	go func() {
		defer close(done)
		defer close(queue)
		defer out.Close()
		scanner := bufio.NewScanner(out)
		scanner.Buffer(make([]byte, 32<<10), maxLine)
		for scanner.Scan() {
			b := scanner.Bytes()
			if len(b) == 0 {
				continue
			}
			if !json.Valid(b) {
				publish(runCtx, queue, Packet{Err: errors.New("provider emitted invalid JSON on stdout")})
				child.Stop()
				return
			}
			if !publish(runCtx, queue, Packet{JSON: append(json.RawMessage(nil), b...)}) {
				return
			}
		}
		if err := scanner.Err(); err != nil && runCtx.Err() == nil {
			publish(runCtx, queue, Packet{Err: err})
		}
	}()
	return p, nil
}

func publish(ctx context.Context, queue chan<- Packet, p Packet) bool {
	select {
	case queue <- p:
		return true
	case <-ctx.Done():
		return false
	}
}

func (p *Process) Write(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if len(b)+1 > maxLine {
		return errors.New("provider input exceeds protocol limit")
	}
	p.writeMu.Lock()
	defer p.writeMu.Unlock()
	timer := time.AfterFunc(15*time.Second, p.Kill)
	defer timer.Stop()
	_, err = p.In.Write(append(b, '\n'))
	return err
}

func (p *Process) Kill() { p.stop() }

func (p *Process) Wait() error {
	<-p.exited
	return p.waitErr
}

func (p *Process) CloseInputAndWait(ctx context.Context, grace time.Duration) error {
	_ = p.In.Close()
	timer := time.NewTimer(grace)
	defer timer.Stop()
	select {
	case <-p.exited:
		return p.waitErr
	case <-ctx.Done():
		p.Kill()
		return ctx.Err()
	case <-timer.C:
		p.Kill()
		return errors.New("provider did not exit after closing the input stream")
	}
}

func (p *Process) Close() {
	_ = p.In.Close()
	grace := time.NewTimer(850 * time.Millisecond)
	defer grace.Stop()
	select {
	case <-p.exited:
	case <-grace.C:
		p.Kill()
		<-p.exited
	}
	p.Kill()
	<-p.done
}
