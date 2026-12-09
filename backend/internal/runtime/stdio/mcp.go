package stdio

import (
	"context"
	"io"
	"os/exec"
	"sync"
	"time"

	"github.com/modelcontextprotocol/go-sdk/jsonrpc"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"kephal/internal/platform"
)

// ConnectMCP starts a managed stdio server and hands an interruptible transport
// to the SDK. The handshake context only governs connection setup.
func ConnectMCP(ctx context.Context, client *mcp.Client, cmd *exec.Cmd) (*mcp.ClientSession, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	in, childIn, err := platform.OpenChildInputPipe()
	if err != nil {
		return nil, err
	}
	defer childIn.Close()
	out, childOut, err := platform.OpenChildOutputPipe()
	if err != nil {
		_ = in.Close()
		return nil, err
	}
	defer childOut.Close()
	cmd.Stdin, cmd.Stdout = childIn, childOut
	proc, err := platform.Start(cmd)
	_ = childIn.Close()
	_ = childOut.Close()
	if err != nil {
		_ = in.Close()
		_ = out.Close()
		return nil, err
	}
	closed := make(chan struct{})
	shutdown := sync.OnceFunc(func() {
		proc.Stop()
		_ = out.Close()
		_ = in.Close()
		close(closed)
	})
	go func() {
		_ = proc.Wait()
		timer := time.NewTimer(500 * time.Millisecond)
		defer timer.Stop()
		select {
		case <-closed:
		case <-timer.C:
			shutdown()
		}
	}()

	stop := context.AfterFunc(ctx, shutdown)
	defer stop()
	transport := &mcpProcessTransport{
		IOTransport: mcp.IOTransport{Reader: out, Writer: mcpProcessInput{Writer: in, shutdown: shutdown}},
		shutdown:    shutdown,
	}
	sess, err := client.Connect(ctx, transport, nil)
	if err != nil {
		shutdown()
	}
	return sess, err
}

type mcpProcessInput struct {
	io.Writer
	shutdown func()
}

func (in mcpProcessInput) Close() error {
	in.shutdown()
	return nil
}

type mcpProcessTransport struct {
	mcp.IOTransport
	shutdown func()
}

func (t *mcpProcessTransport) Connect(ctx context.Context) (mcp.Connection, error) {
	conn, err := t.IOTransport.Connect(ctx)
	if err != nil {
		return nil, err
	}
	return &mcpProcessConnection{Connection: conn, shutdown: t.shutdown}, nil
}

type mcpProcessConnection struct {
	mcp.Connection
	shutdown func()
}

func (c *mcpProcessConnection) Write(ctx context.Context, msg jsonrpc.Message) error {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return err
	}
	stop := context.AfterFunc(ctx, c.shutdown)
	defer stop()
	return c.Connection.Write(ctx, msg)
}
