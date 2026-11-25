package workspace

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"

	"vortex/internal/platform"
)

func LaunchService(ctx context.Context, cwd, readyURL, script string, output io.Writer) (func(), error) {
	target, err := url.Parse(readyURL)
	if err != nil {
		return nil, err
	}
	var stop = func() {}
	var exited <-chan struct{}
	if strings.TrimSpace(script) != "" {
		port := target.Port()
		if port == "" {
			port = "80"
			if target.Scheme == "https" {
				port = "443"
			}
		}
		if c, err := net.DialTimeout("tcp", net.JoinHostPort(target.Hostname(), port), 350*time.Millisecond); err == nil {
			_ = c.Close()
			return nil, errors.New("the development service port is already occupied")
		}
		cmd, err := checkCommand(cwd, script)
		if err != nil {
			return nil, err
		}
		cmd.Stdout, cmd.Stderr = output, output
		cmd.WaitDelay = 2 * time.Second
		p, err := platform.Start(cmd)
		if err != nil {
			return nil, err
		}
		done := make(chan struct{})
		go func() {
			_ = p.Wait()
			close(done)
		}()
		exited = done
		stop = func() {
			p.Stop()
			<-done
		}
	}
	if err := waitService(ctx, readyURL, exited); err != nil {
		stop()
		return nil, err
	}
	return stop, nil
}

func waitService(ctx context.Context, address string, exited <-chan struct{}) error {
	ctx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()
	transport := &http.Transport{}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport: transport, Timeout: 900 * time.Millisecond,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	ticker := time.NewTicker(220 * time.Millisecond)
	defer ticker.Stop()
	for {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
		if err != nil {
			return err
		}
		res, err := client.Do(req)
		if err == nil {
			res.Body.Close()
			if res.StatusCode >= 200 && res.StatusCode < 400 {
				return nil
			}
		}
		select {
		case <-ticker.C:
		case <-exited:
			return errors.New("the managed development service exited before it was ready")
		case <-ctx.Done():
			return fmt.Errorf("the development service did not become ready: %w", ctx.Err())
		}
	}
}
