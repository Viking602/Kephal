package cli

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	"kephal/internal/relay"
)

// runRelay handles `kephal relay <subcommand>`:
//   - status   : show live Host & Client relay status from the running Vortex daemon
//   - host     : run a standalone E2EE VortexRelayHost (or configure & print QR pairing)
//   - pair     : pair a Peer PC Client via --qr or --relay + --code
//   - connect  : connect a Peer PC Client (--cred or saved --host-id) with --ping or local --listen proxy
//   - revoke   : revoke a paired peer on the running Vortex daemon
//   - ctl      : execute a Vortex RPC against the currently connected remote Host over E2EE
func runRelay(ctx context.Context, dataDir string, client ipc.Client, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: kephal relay <status|host|pair|connect|revoke|ctl> [flags]")
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "status":
		var st domain.RelayState
		if err := client.Call(ctx, "relay.status", "", nil, &st); err != nil {
			return err
		}
		return printJSON(st)

	case "revoke":
		fs := flag.NewFlagSet("relay revoke", flag.ContinueOnError)
		peerID := fs.String("peer", "", "peerId to revoke")
		if err := fs.Parse(rest); err != nil {
			return err
		}
		pid := strings.TrimSpace(*peerID)
		if pid == "" && fs.NArg() > 0 {
			pid = strings.TrimSpace(fs.Arg(0))
		}
		if pid == "" {
			return errors.New("usage: kephal relay revoke --peer <peerId>")
		}
		var st domain.RelayState
		if err := client.Call(ctx, "relay.peer.revoke", "", app.RelayPeerRevokeParams{PeerID: pid}, &st); err != nil {
			return err
		}
		return printJSON(st)

	case "ctl":
		fs := flag.NewFlagSet("relay ctl", flag.ContinueOnError)
		cmdID := fs.String("command-id", "", "optional command ID")
		if err := fs.Parse(rest); err != nil {
			return err
		}
		pos := fs.Args()
		if len(pos) < 1 || len(pos) > 2 {
			return errors.New("usage: kephal relay ctl [--command-id ID] METHOD [JSON]")
		}
		rawParams := json.RawMessage("null")
		if len(pos) == 2 {
			rawParams = json.RawMessage(pos[1])
		}
		cid := strings.TrimSpace(*cmdID)
		if cid == "" {
			cid = domain.ID()
		}
		var result json.RawMessage
		if err := client.Call(ctx, "relay.client.rpc", "", app.RelayClientRPCParams{
			Method:    pos[0],
			CommandID: cid,
			Params:    rawParams,
		}, &result); err != nil {
			return err
		}
		return printJSON(result)

	case "host":
		return runRelayStandaloneHost(ctx, dataDir, rest)

	case "pair":
		return runRelayPair(ctx, client, rest)

	case "connect":
		return runRelayConnect(ctx, rest)

	default:
		return fmt.Errorf("unknown relay subcommand %q (expected status, host, pair, connect, revoke, or ctl)", sub)
	}
}

func runRelayStandaloneHost(parent context.Context, dataDir string, args []string) error {
	fs := flag.NewFlagSet("relay host", flag.ContinueOnError)
	relayURL := fs.String("relay", os.Getenv("VORTEX_RELAY_URL"), "Relay server URL (e.g. https://vortex-relay.<you>.workers.dev)")
	targetURL := fs.String("target", "", "Optional local HTTP/WS target URL to reverse-proxy inside E2EE")
	hostName := fs.String("name", "", "Display host name")
	regKey := fs.String("key", os.Getenv("VORTEX_RELAY_KEY"), "Optional relay registration key")
	storePath := fs.String("store", filepath.Join(dataDir, "relay", "host.json"), "Peer store JSON path")
	noPair := fs.Bool("no-pair", false, "Skip opening an initial SPAKE2 pairing session")
	ttl := fs.Int("ttl", 300, "Initial pairing code TTL in seconds")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*relayURL) == "" {
		return errors.New("missing --relay URL")
	}

	ctx, cancel := signal.NotifyContext(parent, platform.ShutdownSignals()...)
	defer cancel()

	host, err := relay.NewHost(relay.HostOptions{
		RelayURL:        *relayURL,
		HostName:        *hostName,
		RegistrationKey: *regKey,
		TargetHTTPURL:   *targetURL,
		PeerStore:       relay.NewFilePeerStore(*storePath),
		OnStatusChange: func(st relay.HostStatus) {
			fmt.Fprintf(os.Stderr, "[vortex-relay] host status: %s\n", st)
		},
		OnPeerConnected: func(peer relay.ConnectedPeerInfo) {
			fmt.Fprintf(os.Stderr, "[vortex-relay] peer connected: %s (%s) SAS=%s\n", peer.Label, peer.PeerID, peer.SAS)
		},
		OnPeerDisconnected: func(peer relay.ConnectedPeerInfo) {
			fmt.Fprintf(os.Stderr, "[vortex-relay] peer disconnected: %s (%s)\n", peer.Label, peer.PeerID)
		},
		OnError: func(err error) {
			fmt.Fprintf(os.Stderr, "[vortex-relay] error: %v\n", err)
		},
	})
	if err != nil {
		return err
	}
	if err := host.Start(ctx); err != nil {
		return err
	}
	defer host.Stop()

	id := host.TunnelIdentity()
	fmt.Printf("Kephal Relay Host connected (%s)\n", host.RelayURL())
	fmt.Printf("Host: %s  Fingerprint: %s\n", host.HostName(), id.HostFingerprint)

	if !*noPair {
		pair, err := host.CreatePairingSession(ctx, relay.PairingSessionOptions{TTLSeconds: *ttl})
		if err != nil {
			return err
		}
		defer pair.Cancel()
		fmt.Printf("\nPairing Code: %s\nQR URI:       %s\n\n", pair.PairingCode, pair.QRURI)
		if art, err := pair.QRTerminal(); err == nil {
			fmt.Print(art)
		}
		go func() {
			res, werr := pair.WaitForPeer(ctx)
			if werr != nil {
				if ctx.Err() == nil {
					fmt.Fprintf(os.Stderr, "[vortex-relay] pairing ended: %v\n", werr)
				}
				return
			}
			fmt.Fprintf(os.Stderr, "[vortex-relay] paired device %q (%s) SAS=%s\n", res.Peer.Label, res.Peer.PeerID, res.SAS)
		}()
	}

	<-ctx.Done()
	return nil
}

func runRelayPair(ctx context.Context, client ipc.Client, args []string) error {
	fs := flag.NewFlagSet("relay pair", flag.ContinueOnError)
	relayURL := fs.String("relay", os.Getenv("VORTEX_RELAY_URL"), "Relay server URL")
	code := fs.String("code", "", "Short pairing code (e.g. 7K4M-9P2X)")
	qrURI := fs.String("qr", "", "QR URI (vortex-relay://...)")
	deviceName := fs.String("name", "", "Device name shown on the Host")
	outPath := fs.String("out", "", "Save PeerCredential JSON to this file (0600); if omitted, saves into Kephal daemon")
	connectNow := fs.Bool("connect", false, "Connect immediately when pairing via Kephal daemon")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*outPath) == "" {
		var st domain.RelayState
		if err := client.Call(ctx, "relay.client.pair", "", app.RelayClientPairParams{
			QRURI:       *qrURI,
			RelayURL:    *relayURL,
			PairingCode: *code,
			DeviceName:  *deviceName,
			ConnectNow:  *connectNow,
		}, &st); err != nil {
			return err
		}
		return printJSON(st.Client)
	}

	var res *relay.PairResult
	var err error
	opts := relay.PairOptions{DeviceName: *deviceName, Timeout: 30 * time.Second}
	if strings.TrimSpace(*qrURI) != "" {
		res, err = relay.PairWithQR(ctx, *qrURI, opts)
	} else {
		if strings.TrimSpace(*relayURL) == "" || strings.TrimSpace(*code) == "" {
			return errors.New("provide --qr or both --relay and --code")
		}
		res, err = relay.PairWithCode(ctx, *relayURL, *code, opts)
	}
	if err != nil {
		return err
	}
	b, err := json.MarshalIndent(res.Credential, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(*outPath), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(*outPath, b, 0o600); err != nil {
		return err
	}
	return printJSON(res)
}

func runRelayConnect(parent context.Context, args []string) error {
	fs := flag.NewFlagSet("relay connect", flag.ContinueOnError)
	credPath := fs.String("cred", "", "Path to PeerCredential JSON file")
	doPing := fs.Bool("ping", false, "Measure E2EE round-trip latency and exit")
	listenAddr := fs.String("listen", "", "Expose a local HTTP proxy forwarding over E2EE (e.g. 127.0.0.1:9090)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*credPath) == "" {
		return errors.New("usage: kephal relay connect --cred ./peer.json [--ping | --listen 127.0.0.1:9090]")
	}
	raw, err := os.ReadFile(*credPath)
	if err != nil {
		return err
	}
	var cred relay.PeerCredential
	if err := json.Unmarshal(raw, &cred); err != nil {
		return fmt.Errorf("parse credential: %w", err)
	}

	ctx, cancel := signal.NotifyContext(parent, platform.ShutdownSignals()...)
	defer cancel()

	cl, err := relay.Connect(ctx, &cred, relay.ClientConnectOptions{Timeout: 20 * time.Second})
	if err != nil {
		return err
	}
	defer cl.Close(1000, "Done")

	if *doPing || strings.TrimSpace(*listenAddr) == "" {
		rtt, err := cl.Ping(ctx)
		if err != nil {
			return err
		}
		return printJSON(map[string]any{
			"ok":       true,
			"hostName": cl.HostName,
			"peerId":   cl.Credential.PeerID,
			"sas":      cl.SAS,
			"rttMs":    rtt.Milliseconds(),
		})
	}

	srv := &http.Server{
		Addr: *listenAddr,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			resp, err := cl.DoHTTP(r.Context(), r.Method, r.URL.RequestURI(), r.Header, r.Body)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadGateway)
				return
			}
			defer resp.Body.Close()
			for k, vals := range resp.Header {
				for _, v := range vals {
					w.Header().Add(k, v)
				}
			}
			w.WriteHeader(resp.StatusCode)
			_, _ = io.Copy(w, resp.Body)
		}),
	}
	go func() {
		select {
		case <-ctx.Done():
		case <-cl.Done():
		}
		shutCtx, scancel := context.WithTimeout(context.Background(), 3*time.Second)
		_ = srv.Shutdown(shutCtx)
		scancel()
	}()
	fmt.Printf("Kephal E2EE local proxy listening on http://%s -> %s (SAS=%s)\n", *listenAddr, cl.HostName, cl.SAS)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
