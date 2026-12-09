package stdio

import (
	"bufio"
	"context"
	"errors"
	"io"
	"os/exec"
	"sync"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/platform"
	"kephal/internal/sandbox"
)

type Packet struct {
	JSON json.RawMessage
	Err  error
}

type Process struct {
	In          io.WriteCloser
	Packets     <-chan Packet
	stop        func()
	done        <-chan struct{}
	exited      <-chan struct{}
	writeCh     chan []byte
	writeSpace  chan struct{}
	writeDone   chan struct{}
	writeMu     sync.Mutex
	inputClosed bool
	writeErrVal atomic.Value // error
	waitErr     error
}

// readBufSize keeps the per-process bufio.Reader small so warm pooled processes
// never pin multi-megabyte buffers between turns; oversized lines assemble into
// a transient slice that is handed straight to Packet.JSON and GC'd after use.
const readBufSize = 64 << 10

func Open(ctx context.Context, exe, cwd string, args []string, env []string) (*Process, error) {
	return OpenSandboxed(ctx, nil, exe, cwd, args, env)
}

// OpenSandboxed is Open with the child wrapped by sb (nil = run on the host).
// A policy that cannot be honored fails the launch instead of silently running
// unsandboxed.
func OpenSandboxed(ctx context.Context, sb *sandbox.Policy, exe, cwd string, args []string, env []string) (*Process, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if sb != nil {
		wrapped, err := sb.Wrap(sandbox.Command{Path: exe, Args: args, Dir: cwd, Env: env})
		if err != nil {
			return nil, err
		}
		exe, args, cwd, env = wrapped.Path, wrapped.Args, wrapped.Dir, wrapped.Env
	}
	cmd := exec.Command(exe, args...)
	cmd.Dir, cmd.Env = cwd, env
	platform.Hide(cmd)
	in, childIn, err := platform.OpenChildInputPipe()
	if err != nil {
		return nil, err
	}
	out, childOut, err := platform.OpenChildOutputPipe()
	if err != nil {
		_ = in.Close()
		_ = childIn.Close()
		return nil, err
	}
	cmd.Stdin = childIn
	cmd.Stdout = childOut
	// The vendor's stderr may include auth/provider internals. Never merge it
	// into the JSON protocol or copy it into the persistent application log.
	cmd.Stderr = nil
	child, err := platform.Start(cmd)
	_ = childIn.Close()
	_ = childOut.Close()
	if err != nil {
		in.Close()
		out.Close()
		return nil, err
	}
	queue := make(chan Packet, 128)
	done := make(chan struct{})
	exited := make(chan struct{})
	writeCh := make(chan []byte, 256)
	writeDone := make(chan struct{})
	runCtx, cancel := context.WithCancel(ctx)
	var lastReadNano atomic.Int64
	lastReadNano.Store(time.Now().UnixNano())
	p := &Process{
		In:         in,
		Packets:    queue,
		done:       done,
		exited:     exited,
		stop:       cancel,
		writeCh:    writeCh,
		writeSpace: make(chan struct{}, 1),
		writeDone:  writeDone,
	}
	context.AfterFunc(runCtx, func() {
		child.Stop()
		_ = out.Close()
		_ = in.Close()
	})
	go func() {
		defer close(writeDone)
		defer func() { _ = in.Close() }()
		for {
			select {
			case <-runCtx.Done():
				return
			case <-exited:
				return
			case b, ok := <-writeCh:
				if !ok {
					return
				}
				p.signalWriteSpace()
				timeout := 15*time.Second + time.Duration(len(b)/(4<<20))*time.Second
				if timeout > 2*time.Minute {
					timeout = 2 * time.Minute
				}
				timer := time.AfterFunc(timeout, p.Kill)
				_, werr := in.Write(b)
				timer.Stop()
				if werr == nil && runCtx.Err() != nil {
					return
				}
				if werr != nil {
					p.writeErrVal.Store(werr)
					p.Kill()
					return
				}
			}
		}
	}()
	go func() {
		p.waitErr = child.Wait()
		close(exited)
		// If the main process exited cleanly/crashed while an orphaned grandchild
		// broke out of its process group / Job Object and kept stdout open with no
		// output, close `out` after a quiet drain window so callers never hang forever.
		tick := time.NewTicker(250 * time.Millisecond)
		defer tick.Stop()
		drain := time.NewTimer(5 * time.Second)
		defer drain.Stop()
		for {
			select {
			case <-done:
				return
			case <-runCtx.Done():
				return
			case <-drain.C:
				cancel()
				return
			case <-tick.C:
				if time.Since(time.Unix(0, lastReadNano.Load())) >= 1200*time.Millisecond {
					_ = out.Close()
				}
			}
		}
	}()
	go func() {
		defer func() {
			close(done)
			// Closing stdout ends the protocol. Give a clean exit a short
			// head start, then stop a process that stayed alive without it.
			timer := time.NewTimer(250 * time.Millisecond)
			defer timer.Stop()
			select {
			case <-exited:
			case <-runCtx.Done():
			case <-timer.C:
				cancel()
			}
		}()
		defer close(queue)
		defer out.Close()
		reader := bufio.NewReaderSize(&trackingReader{r: out, lastReadNano: &lastReadNano}, readBufSize)
		for {
			b, owned, err := readLine(reader)
			if err != nil && err != io.EOF {
				if runCtx.Err() == nil {
					select {
					case <-exited:
						// Post-exit orphaned-pipe close after idle drain is normal EOF.
						return
					default:
					}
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

type trackingReader struct {
	r            io.Reader
	lastReadNano *atomic.Int64
}

func (tr *trackingReader) Read(p []byte) (int, error) {
	n, err := tr.r.Read(p)
	if n > 0 {
		tr.lastReadNano.Store(time.Now().UnixNano())
	}
	return n, err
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

func (p *Process) lastWriteErr() error {
	if v, ok := p.writeErrVal.Load().(error); ok && v != nil {
		return v
	}
	return io.ErrClosedPipe
}

func (p *Process) closeInputStream() {
	p.writeMu.Lock()
	if !p.inputClosed {
		p.inputClosed = true
		close(p.writeCh)
	}
	p.writeMu.Unlock()
	p.signalWriteSpace()
}

func (p *Process) Write(v any) error {
	return p.WriteContext(context.Background(), v)
}

func (p *Process) signalWriteSpace() {
	select {
	case p.writeSpace <- struct{}{}:
	default:
	}
}

func (p *Process) WriteContext(ctx context.Context, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	b = append(b, '\n')
	timer := time.NewTimer(15 * time.Second)
	defer timer.Stop()
	for {
		p.writeMu.Lock()
		if p.inputClosed {
			p.writeMu.Unlock()
			p.signalWriteSpace()
			return p.lastWriteErr()
		}
		select {
		case <-ctx.Done():
			p.writeMu.Unlock()
			return ctx.Err()
		case <-p.writeDone:
			p.writeMu.Unlock()
			return p.lastWriteErr()
		case <-p.exited:
			p.writeMu.Unlock()
			return p.lastWriteErr()
		default:
		}
		select {
		case p.writeCh <- b:
			p.writeMu.Unlock()
			p.signalWriteSpace()
			return nil
		default:
			p.writeMu.Unlock()
		}
		select {
		case <-p.writeSpace:
		case <-ctx.Done():
			return ctx.Err()
		case <-p.writeDone:
			return p.lastWriteErr()
		case <-p.exited:
			return p.lastWriteErr()
		case <-timer.C:
			p.Kill()
			return errors.New("provider stdin queue timed out")
		}
	}
}

func (p *Process) Kill() { p.stop() }

func (p *Process) Wait() error {
	<-p.exited
	return p.waitErr
}

func (p *Process) CloseInputAndWait(ctx context.Context, grace time.Duration) error {
	p.closeInputStream()
	timer := time.NewTimer(grace)
	defer timer.Stop()
	select {
	case <-p.writeDone:
	case <-ctx.Done():
		p.Kill()
		return ctx.Err()
	case <-timer.C:
		p.Kill()
		return errors.New("provider did not flush input before timeout")
	}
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
	p.closeInputStream()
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
