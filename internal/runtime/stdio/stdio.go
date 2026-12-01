package stdio

import (
	"bufio"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/platform"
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

// readBufSize keeps the per-process bufio.Reader small so warm pooled processes
// never pin multi-megabyte buffers between turns; oversized lines assemble into
// a transient slice that is handed straight to Packet.JSON and GC'd after use.
const readBufSize = 64 << 10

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
		reader := bufio.NewReaderSize(out, readBufSize)
		for {
			b, owned, err := readLine(reader)
			if err != nil && err != io.EOF {
				if runCtx.Err() == nil {
					publish(runCtx, queue, Packet{Err: err})
					child.Stop()
				}
				return
			}
			if len(b) > 0 {
				if !json.Valid(b) {
					publish(runCtx, queue, Packet{Err: errors.New("provider emitted invalid JSON on stdout")})
					child.Stop()
					return
				}
				var raw json.RawMessage
				if owned {
					raw = json.RawMessage(b)
				} else {
					raw = append(json.RawMessage(nil), b...)
				}
				if !publish(runCtx, queue, Packet{JSON: raw}) {
					return
				}
			}
			if err == io.EOF {
				return
			}
		}
	}()
	return p, nil
}

func readLine(r *bufio.Reader) (line []byte, owned bool, err error) {
	frag, err := r.ReadSlice('\n')
	if err != bufio.ErrBufferFull {
		return trimLineEnding(frag), false, err
	}
	buf := make([]byte, 0, len(frag)*2)
	buf = append(buf, frag...)
	for err == bufio.ErrBufferFull {
		frag, err = r.ReadSlice('\n')
		buf = append(buf, frag...)
	}
	return trimLineEnding(buf), true, err
}

func trimLineEnding(b []byte) []byte {
	if n := len(b); n > 0 && b[n-1] == '\n' {
		b = b[:n-1]
	}
	if n := len(b); n > 0 && b[n-1] == '\r' {
		b = b[:n-1]
	}
	return b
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
	b = append(b, '\n')
	p.writeMu.Lock()
	defer p.writeMu.Unlock()
	timeout := 15*time.Second + time.Duration(len(b)/(4<<20))*time.Second
	if timeout > 2*time.Minute {
		timeout = 2 * time.Minute
	}
	timer := time.AfterFunc(timeout, p.Kill)
	defer timer.Stop()
	_, err = p.In.Write(b)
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
