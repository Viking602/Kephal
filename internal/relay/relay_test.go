package relay

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"
)

func TestSpake2RoundTripAndWrongPasswordFails(t *testing.T) {
	host, err := NewSpake2Session(Spake2RoleHost, "7K4M9P2X")
	if err != nil {
		t.Fatal(err)
	}
	client, err := NewSpake2Session(Spake2RoleClient, "7K4M9P2X")
	if err != nil {
		t.Fatal(err)
	}
	hostRes, err := host.Finish(client.PublicShare)
	if err != nil {
		t.Fatal(err)
	}
	clientRes, err := client.Finish(host.PublicShare)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(hostRes.SessionKey, clientRes.SessionKey) {
		t.Fatal("SPAKE2 session keys did not match")
	}
	if !VerifySpake2Confirmation(hostRes.HostConfirm, clientRes.HostConfirm) {
		t.Fatal("hostConfirm mismatch")
	}
	if !VerifySpake2Confirmation(hostRes.ClientConfirm, clientRes.ClientConfirm) {
		t.Fatal("clientConfirm mismatch")
	}
	if hostRes.SAS != clientRes.SAS || len(hostRes.SAS) != 6 {
		t.Fatalf("SAS mismatch: %q vs %q", hostRes.SAS, clientRes.SAS)
	}

	// Wrong password must fail confirmation
	badClient, err := NewSpake2Session(Spake2RoleClient, "WRONG999")
	if err != nil {
		t.Fatal(err)
	}
	hBad, err := host.Finish(badClient.PublicShare)
	if err != nil {
		t.Fatal(err)
	}
	cBad, err := badClient.Finish(host.PublicShare)
	if err != nil {
		t.Fatal(err)
	}
	if VerifySpake2Confirmation(hBad.ClientConfirm, cBad.ClientConfirm) {
		t.Fatal("wrong password should never match clientConfirm")
	}
}

func TestE2EEHandshakeAndRecordCipherSequenceDefense(t *testing.T) {
	secret, err := randomBytes(32)
	if err != nil {
		t.Fatal(err)
	}
	peerID := "p_testpeer01"

	clientHS, err := NewE2EEClientHandshake(peerID, secret)
	if err != nil {
		t.Fatal(err)
	}
	hostHS, err := RespondE2EEHostHandshake(clientHS.Hello, func(pid string) (*PeerAuthLookupResult, error) {
		if pid == peerID {
			return &PeerAuthLookupResult{PeerID: peerID, PeerSecret: secret, Label: "Test iPhone"}, nil
		}
		return nil, nil
	}, "Mac Studio")
	if err != nil {
		t.Fatal(err)
	}
	clientSess, finish, hostName, err := clientHS.ProcessServerHello(hostHS.ServerHello)
	if err != nil {
		t.Fatal(err)
	}
	if hostName != "Mac Studio" {
		t.Fatalf("expected hostName Mac Studio, got %q", hostName)
	}
	hostSess, err := hostHS.VerifyFinish(finish)
	if err != nil {
		t.Fatal(err)
	}
	if clientSess.SAS != hostSess.SAS {
		t.Fatalf("SAS mismatch: %s vs %s", clientSess.SAS, hostSess.SAS)
	}

	rec0, err := clientSess.Encrypt([]byte("hello kephal"))
	if err != nil {
		t.Fatal(err)
	}
	rec1, err := clientSess.Encrypt([]byte("second frame"))
	if err != nil {
		t.Fatal(err)
	}

	// Out-of-order must fail
	if _, err := hostSess.Decrypt(rec1); err == nil {
		t.Fatal("expected out-of-order record to be rejected")
	}
	// Correct order succeeds
	pt0, err := hostSess.Decrypt(rec0)
	if err != nil || string(pt0) != "hello kephal" {
		t.Fatalf("decrypt rec0: %q %v", pt0, err)
	}
	// Replay of rec0 must fail
	if _, err := hostSess.Decrypt(rec0); err == nil {
		t.Fatal("expected replayed record to be rejected")
	}
	// Tampering must fail
	tampered := append([]byte(nil), rec1...)
	tampered[len(tampered)-1] ^= 0xff
	if _, err := hostSess.Decrypt(tampered); err == nil {
		t.Fatal("expected tampered record to be rejected")
	}
	pt1, err := hostSess.Decrypt(rec1)
	if err != nil || string(pt1) != "second frame" {
		t.Fatalf("decrypt rec1: %q %v", pt1, err)
	}
}

func TestPairingCodeNormalizationQRURIAndFilePeerStore(t *testing.T) {
	code, err := GeneratePairingCode(2, 4)
	if err != nil {
		t.Fatal(err)
	}
	if len(code) != 9 || code[4] != '-' {
		t.Fatalf("unexpected pairing code format: %q", code)
	}
	norm, err := NormalizePairingCode(" 7k4m-o il2 ")
	if err != nil || norm != "7K4M0112" {
		t.Fatalf("unexpected normalization: %q err=%v", norm, err)
	}

	pairURI, err := BuildPairQRURI("https://relay.example.com/", code, "Studio")
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := ParseQRURI(pairURI)
	if err != nil || parsed.Kind != "pair" || parsed.PairingCode != code || parsed.HostName != "Studio" {
		t.Fatalf("unexpected parsed pair URI: %+v err=%v", parsed, err)
	}

	pngBytes, err := RenderQRPNG(pairURI, 256)
	if err != nil || len(pngBytes) < 100 || !bytes.HasPrefix(pngBytes, []byte{0x89, 'P', 'N', 'G'}) {
		t.Fatalf("expected valid PNG QR bytes, len=%d err=%v", len(pngBytes), err)
	}
	svg, err := RenderQRSVG(pairURI)
	if err != nil || !strings.Contains(svg, "<svg") {
		t.Fatalf("expected valid SVG QR, err=%v", err)
	}
	term, err := RenderQRTerminal(pairURI)
	if err != nil || len(term) < 40 {
		t.Fatalf("expected terminal QR art, err=%v", err)
	}

	// FilePeerStore persistence check
	storePath := filepath.Join(t.TempDir(), "relay", "host.json")
	st1 := NewFilePeerStore(storePath)
	id, err := GenerateHostTunnelIdentity("")
	if err != nil {
		t.Fatal(err)
	}
	if err := st1.SaveIdentity(id); err != nil {
		t.Fatal(err)
	}
	cred, err := CreatePeerCredential("https://relay.example.com", id.RoutingToken, "Studio", id.HostFingerprint)
	if err != nil {
		t.Fatal(err)
	}
	if err := st1.SavePeer(AuthorizedPeer{
		PeerID: cred.PeerID, PeerSecret: cred.PeerSecret, Label: "iPhone", Mode: "paired", CreatedAt: cred.CreatedAt,
	}); err != nil {
		t.Fatal(err)
	}

	st2 := NewFilePeerStore(storePath)
	reloadedID, err := st2.GetIdentity()
	if err != nil || reloadedID == nil || reloadedID.TokenHash != id.TokenHash {
		t.Fatalf("reloaded identity mismatch: %+v err=%v", reloadedID, err)
	}
	peers, err := st2.ListPeers()
	if err != nil || len(peers) != 1 || peers[0].Label != "iPhone" {
		t.Fatalf("reloaded peers mismatch: %+v err=%v", peers, err)
	}
}

// startInProcessRelay spins up a minimal wire-compatible relay server in pure Go for fast,
// deterministic unit/integration tests without requiring Node.js.
func startInProcessRelay(t *testing.T) *httptest.Server {
	t.Helper()

	type agentConn struct {
		conn    net.Conn
		writeMu sync.Mutex
		proto   int
		clients map[string]net.Conn
		httpRes map[string]chan http.Response
	}
	type pairSlot struct {
		host   net.Conn
		hostMu sync.Mutex
		client net.Conn
		cliMu  sync.Mutex
	}

	var mu sync.Mutex
	agents := map[string]*agentConn{}
	slots := map[string]*pairSlot{}
	counter := 0

	writeWS := func(conn net.Conn, wmu *sync.Mutex, op ws.OpCode, data []byte) error {
		wmu.Lock()
		defer wmu.Unlock()
		return wsutil.WriteServerMessage(conn, op, data)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/healthz":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true}`))
			return

		case r.URL.Path == "/agent":
			conn, _, _, err := ws.UpgradeHTTP(r, w)
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				var ag *agentConn
				var tokenHash string
				for {
					data, op, err := wsutil.ReadClientData(conn)
					if err != nil {
						if ag != nil {
							mu.Lock()
							if agents[tokenHash] == ag {
								delete(agents, tokenHash)
							}
							for _, cc := range ag.clients {
								_ = cc.Close()
							}
							mu.Unlock()
						}
						return
					}
					if op == ws.OpBinary && ag != nil {
						kind, id, payload, ok := DecodeBinary(data)
						if !ok {
							continue
						}
						mu.Lock()
						cc := ag.clients[id]
						mu.Unlock()
						if cc != nil {
							if kind == BinWBin {
								_ = wsutil.WriteServerMessage(cc, ws.OpBinary, payload)
							} else if kind == BinWText {
								_ = wsutil.WriteServerMessage(cc, ws.OpText, payload)
							}
						}
						continue
					}
					var frame map[string]any
					if json.Unmarshal(data, &frame) != nil {
						continue
					}
					switch headerString(frame, "t") {
					case "register":
						tokenHash = headerString(frame, "tokenHash")
						ag = &agentConn{conn: conn, proto: 3, clients: map[string]net.Conn{}, httpRes: map[string]chan http.Response{}}
						mu.Lock()
						agents[tokenHash] = ag
						mu.Unlock()
						_ = writeWS(conn, &ag.writeMu, ws.OpText, []byte(`{"t":"registered","proto":3,"window":1048576}`))
					case "ping":
						if ag != nil {
							_ = writeWS(conn, &ag.writeMu, ws.OpText, []byte(`{"t":"pong"}`))
						}
					case "wclose":
						if ag != nil {
							cid := headerString(frame, "id")
							mu.Lock()
							cc := ag.clients[cid]
							delete(ag.clients, cid)
							mu.Unlock()
							if cc != nil {
								_ = cc.Close()
							}
						}
					}
				}
			}()
			return

		case r.URL.Path == "/pair/ws":
			slotID := r.URL.Query().Get("slot")
			role := r.URL.Query().Get("role")
			conn, _, _, err := ws.UpgradeHTTP(r, w)
			if err != nil {
				return
			}
			mu.Lock()
			sl := slots[slotID]
			if role == "host" {
				sl = &pairSlot{host: conn}
				slots[slotID] = sl
			} else if sl == nil {
				mu.Unlock()
				_ = wsutil.WriteServerMessage(conn, ws.OpText, []byte(`{"t":"pair_error","code":"NOT_FOUND","message":"slot not found"}`))
				_ = conn.Close()
				return
			} else {
				sl.client = conn
			}
			mu.Unlock()

			exp := time.Now().Add(5 * time.Minute).UnixMilli()
			if role == "host" {
				_ = writeWS(conn, &sl.hostMu, ws.OpText, []byte(fmt.Sprintf(`{"t":"pair_ready","role":"host","expiresAt":%d}`, exp)))
				go func() {
					defer conn.Close()
					for {
						data, _, err := wsutil.ReadClientData(conn)
						if err != nil {
							return
						}
						mu.Lock()
						cc := sl.client
						mu.Unlock()
						if cc != nil {
							_ = writeWS(cc, &sl.cliMu, ws.OpText, data)
						}
					}
				}()
			} else {
				_ = writeWS(conn, &sl.cliMu, ws.OpText, []byte(fmt.Sprintf(`{"t":"pair_ready","role":"client","expiresAt":%d}`, exp)))
				_ = writeWS(sl.host, &sl.hostMu, ws.OpText, []byte(`{"t":"pair_peer_joined","role":"client"}`))
				go func() {
					defer conn.Close()
					for {
						data, _, err := wsutil.ReadClientData(conn)
						if err != nil {
							return
						}
						_ = writeWS(sl.host, &sl.hostMu, ws.OpText, data)
					}
				}()
			}
			return

		case strings.HasPrefix(r.URL.Path, "/c/"):
			rest := strings.TrimPrefix(r.URL.Path, "/c/")
			parts := strings.SplitN(rest, "/", 2)
			rt := parts[0]
			subPath := "/"
			if len(parts) == 2 {
				subPath = "/" + parts[1]
			}
			th := SHA256Hex(rt)
			mu.Lock()
			ag := agents[th]
			mu.Unlock()
			if ag == nil {
				http.Error(w, "offline", http.StatusBadGateway)
				return
			}
			if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
				// Forward plaintext HTTP so Host returns 403
				http.Error(w, `{"error":"End-to-end encryption required"}`, http.StatusForbidden)
				return
			}
			conn, _, _, err := ws.UpgradeHTTP(r, w)
			if err != nil {
				return
			}
			mu.Lock()
			counter++
			cid := fmt.Sprintf("w%d", counter)
			ag.clients[cid] = conn
			mu.Unlock()

			openMsg, _ := json.Marshal(map[string]any{"t": "wopen", "id": cid, "path": subPath})
			_ = writeWS(ag.conn, &ag.writeMu, ws.OpText, openMsg)

			go func() {
				defer func() {
					mu.Lock()
					delete(ag.clients, cid)
					mu.Unlock()
					closeMsg, _ := json.Marshal(map[string]any{"t": "wclose", "id": cid, "code": 1000})
					_ = writeWS(ag.conn, &ag.writeMu, ws.OpText, closeMsg)
					_ = conn.Close()
				}()
				for {
					data, op, err := wsutil.ReadClientData(conn)
					if err != nil {
						return
					}
					kind := BinWText
					if op == ws.OpBinary {
						kind = BinWBin
					}
					pkt, _ := EncodeBinary(kind, cid, data)
					_ = writeWS(ag.conn, &ag.writeMu, ws.OpBinary, pkt)
				}
			}()
			return
		}
		http.NotFound(w, r)
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestHostClientEndToEndOverInProcessRelay(t *testing.T) {
	srv := startInProcessRelay(t)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	host, err := NewHost(HostOptions{
		RelayURL:  srv.URL,
		HostName:  "Kephal Studio",
		PeerStore: NewMemoryPeerStore(),
	})
	if err != nil {
		t.Fatal(err)
	}
	host.OnMessage("kephal.rpc", func(msg E2EEMessage, peer ConnectedPeerInfo) {
		_ = host.SendMessage(peer.SocketID, "kephal.rpc", map[string]any{
			"ok":   true,
			"echo": msg.Data,
		}, &MessageOptions{ReplyTo: msg.ID})
	})
	host.OnHTTP(func(req *HostHTTPRequest, _ ConnectedPeerInfo) (*HostHTTPResponse, error) {
		if req.Path == "/sse" {
			pr, pw := io.Pipe()
			go func() {
				_, _ = io.WriteString(pw, "data: chunk-1\n\n")
				_, _ = io.WriteString(pw, "data: chunk-2\n\n")
				_ = pw.Close()
			}()
			return &HostHTTPResponse{
				Status:  200,
				Headers: http.Header{"Content-Type": {"text/event-stream"}},
				Body:    pr,
			}, nil
		}
		body, _ := io.ReadAll(req.Body)
		return &HostHTTPResponse{
			Status:  200,
			Headers: http.Header{"Content-Type": {"application/json"}},
			Body:    io.NopCloser(strings.NewReader(fmt.Sprintf(`{"path":%q,"body":%q}`, req.Path, string(body)))),
		}, nil
	})
	host.OnStream("file.echo", func(stream VirtualStream, _ ConnectedPeerInfo) {
		defer stream.Close()
		data, _ := io.ReadAll(stream)
		_, _ = stream.Write(append([]byte("ECHO:"), data...))
	})
	host.OnWebSocket(func(vws VirtualWebSocket, _ ConnectedPeerInfo) {
		vws.OnMessage(func(data []byte, isBin bool) {
			if isBin {
				_ = vws.SendBinary(data)
			} else {
				_ = vws.SendText("ws:" + string(data))
			}
		})
	})

	if err := host.Start(ctx); err != nil {
		t.Fatalf("host.Start: %v", err)
	}
	defer host.Stop()

	// 1. SPAKE2 Pairing
	pairSession, err := host.CreatePairingSession(ctx, PairingSessionOptions{TTLSeconds: 120})
	if err != nil {
		t.Fatalf("CreatePairingSession: %v", err)
	}
	pairRes, err := PairWithQR(ctx, pairSession.QRURI, PairOptions{DeviceName: "Peer MacBook"})
	if err != nil {
		t.Fatalf("PairWithQR: %v", err)
	}
	hostPaired, err := pairSession.WaitForPeer(ctx)
	if err != nil {
		t.Fatalf("WaitForPeer: %v", err)
	}
	if pairRes.SAS != hostPaired.SAS || len(pairRes.SAS) != 6 {
		t.Fatalf("pairing SAS mismatch: client=%q host=%q", pairRes.SAS, hostPaired.SAS)
	}

	// 2. E2EE Connect + Ping
	client, err := Connect(ctx, pairRes.Credential, ClientConnectOptions{})
	if err != nil {
		t.Fatalf("client.Connect: %v", err)
	}
	defer client.Close(1000, "done")
	if _, err := client.Ping(ctx); err != nil {
		t.Fatalf("client.Ping: %v", err)
	}

	// 3. E2EE Custom Message RPC
	replyCh := make(chan E2EEMessage, 1)
	client.OnMessage("kephal.rpc", func(msg E2EEMessage) {
		replyCh <- msg
	})
	if err := client.SendMessage("kephal.rpc", map[string]any{"hello": "world"}, &MessageOptions{ID: "m1"}); err != nil {
		t.Fatal(err)
	}
	select {
	case rep := <-replyCh:
		if rep.ReplyTo != "m1" || !strings.Contains(string(rep.Raw), `"world"`) {
			t.Fatalf("unexpected RPC reply: %+v raw=%s", rep, string(rep.Raw))
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for E2EE message reply")
	}

	// 4. E2EE HTTP POST + SSE streaming
	resp, err := client.DoHTTP(ctx, http.MethodPost, "/api/echo", http.Header{"Content-Type": {"text/plain"}}, strings.NewReader("payload-123"))
	if err != nil {
		t.Fatal(err)
	}
	bodyBytes, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != 200 || !strings.Contains(string(bodyBytes), "payload-123") {
		t.Fatalf("unexpected E2EE HTTP response: %d %s", resp.StatusCode, string(bodyBytes))
	}

	sseResp, err := client.DoHTTP(ctx, http.MethodGet, "/sse", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	sseBytes, _ := io.ReadAll(sseResp.Body)
	_ = sseResp.Body.Close()
	if !strings.Contains(string(sseBytes), "chunk-1") || !strings.Contains(string(sseBytes), "chunk-2") {
		t.Fatalf("unexpected E2EE SSE body: %s", string(sseBytes))
	}

	// 5. E2EE Binary Stream
	stream, err := client.OpenStream(ctx, "file.echo", map[string]any{"name": "test.bin"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := stream.Write([]byte("binary-data")); err != nil {
		t.Fatal(err)
	}
	_ = stream.Close()
	streamOut, err := io.ReadAll(stream)
	if err != nil || string(streamOut) != "ECHO:binary-data" {
		t.Fatalf("unexpected E2EE stream echo: %q err=%v", string(streamOut), err)
	}

	// 6. E2EE Virtual WebSocket
	vws, err := client.OpenWebSocket(ctx, "/ws/echo", nil)
	if err != nil {
		t.Fatal(err)
	}
	wsCh := make(chan string, 1)
	vws.OnMessage(func(data []byte, _ bool) {
		wsCh <- string(data)
	})
	if err := vws.SendText("ping-ws"); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-wsCh:
		if got != "ws:ping-ws" {
			t.Fatalf("unexpected virtual WS echo: %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for virtual WS echo")
	}
	_ = vws.Close(1000, "bye")

	// 7. Revoke Peer disconnects active tunnel and blocks reconnect
	revoked, err := host.RevokePeer(pairRes.Credential.PeerID)
	if err != nil || !revoked {
		t.Fatalf("RevokePeer failed: revoked=%v err=%v", revoked, err)
	}
	select {
	case <-client.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("expected revoked peer tunnel to close")
	}
	if _, err := Connect(ctx, pairRes.Credential, ClientConnectOptions{Timeout: 3 * time.Second}); err == nil {
		t.Fatal("expected revoked peer reconnect to be rejected")
	}
}

func TestCrossLanguageInteropWithNodeKephalRelay(t *testing.T) {
	relayDir := "/Users/viking/GolandProjects/kephal-relay"
	serverJS := filepath.Join(relayDir, "dist", "node", "server.js")
	sdkJS := filepath.Join(relayDir, "dist", "sdk", "index.js")
	if _, err := os.Stat(serverJS); err != nil {
		t.Skip("kephal-relay dist/node/server.js not present locally")
	}
	if _, err := exec.LookPath("node"); err != nil {
		t.Skip("node binary not installed")
	}

	// Find a free port
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	relayURL := fmt.Sprintf("http://127.0.0.1:%d", port)

	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	// Start REAL Node.js kephal-relay server
	srvCmd := exec.CommandContext(ctx, "node", "-e", fmt.Sprintf(
		`import(%q).then(m => m.createNodeRelayServer({ host: '127.0.0.1', port: %d })).then(() => console.log('RELAY_READY'))`,
		serverJS, port,
	))
	srvCmd.Dir = relayDir
	var srvOut bytes.Buffer
	srvCmd.Stdout = &srvOut
	srvCmd.Stderr = &srvOut
	if err := srvCmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = srvCmd.Process.Kill()
		_ = srvCmd.Wait()
	}()

	ready := false
	for i := 0; i < 60; i++ {
		resp, gerr := http.Get(relayURL + "/healthz")
		if gerr == nil && resp.StatusCode == 200 {
			_ = resp.Body.Close()
			ready = true
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("Node kephal-relay server did not become ready:\n%s", srvOut.String())
	}

	// Start Go KephalRelayHost against REAL Node kephal-relay!
	host, err := NewHost(HostOptions{
		RelayURL:  relayURL,
		HostName:  "Go Kephal Host",
		PeerStore: NewMemoryPeerStore(),
	})
	if err != nil {
		t.Fatal(err)
	}
	host.OnMessage("kephal.rpc", func(msg E2EEMessage, peer ConnectedPeerInfo) {
		_ = host.SendMessage(peer.SocketID, "kephal.rpc", map[string]any{
			"from": "go-host",
			"echo": msg.Data,
		}, &MessageOptions{ReplyTo: msg.ID})
	})
	host.OnHTTP(func(req *HostHTTPRequest, _ ConnectedPeerInfo) (*HostHTTPResponse, error) {
		return &HostHTTPResponse{
			Status:  200,
			Headers: http.Header{"Content-Type": {"application/json"}},
			Body:    io.NopCloser(strings.NewReader(`{"ok":true,"host":"go"}`)),
		}, nil
	})
	if err := host.Start(ctx); err != nil {
		t.Fatalf("Go host.Start against Node relay failed: %v", err)
	}
	defer host.Stop()

	// Verify plaintext HTTP is strictly rejected with 403 by Go Host through REAL Node relay
	plainResp, err := http.Get(fmt.Sprintf("%s/c/%s/health", relayURL, host.TunnelIdentity().RoutingToken))
	if err != nil {
		t.Fatal(err)
	}
	_ = plainResp.Body.Close()
	if plainResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for plaintext HTTP, got %d", plainResp.StatusCode)
	}

	// Pair REAL TypeScript KephalRelayClient with our Go KephalRelayHost via SPAKE2 + E2EE!
	pair, err := host.CreatePairingSession(ctx, PairingSessionOptions{TTLSeconds: 120})
	if err != nil {
		t.Fatal(err)
	}
	tsScript := fmt.Sprintf(`
import { KephalRelayClient } from %q;
const { credential, sas } = await KephalRelayClient.pairWithQr(%q, { deviceName: 'TS Mobile Client' });
const client = await KephalRelayClient.connect(credential);
const rtt = await client.ping();
const res = await client.fetch('/health');
const body = await res.json();
const replyPromise = new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error('rpc timeout')), 5000);
  client.onMessage('kephal.rpc', msg => { clearTimeout(timer); resolve(msg.data); });
});
await client.sendMessage('kephal.rpc', { ping: 'from-ts' }, { id: 'ts-1' });
const rpcReply = await replyPromise;
client.close();
console.log(JSON.stringify({ sas, tunnelSas: client.sas, rtt, body, rpcReply }));
`, sdkJS, pair.QRURI)

	cliCmd := exec.CommandContext(ctx, "node", "--input-type=module", "-e", tsScript)
	cliCmd.Dir = relayDir
	outBytes, err := cliCmd.CombinedOutput()
	if err != nil {
		t.Fatalf("TS KephalRelayClient <-> Go KephalRelayHost interop failed: %v\nOutput:\n%s", err, string(outBytes))
	}
	hostPaired, err := pair.WaitForPeer(ctx)
	if err != nil {
		t.Fatalf("Go host WaitForPeer failed: %v", err)
	}
	outStr := strings.TrimSpace(string(outBytes))
	if !strings.Contains(outStr, `"host":"go"`) || !strings.Contains(outStr, `"from":"go-host"`) || !strings.Contains(outStr, hostPaired.SAS) {
		t.Fatalf("unexpected TS<->Go interop output (hostSAS=%s): %s", hostPaired.SAS, outStr)
	}

	// Reverse direction: REAL TypeScript KephalRelayHost <-> REAL Node relay <-> Go KephalRelayClient!
	tsHostScript := fmt.Sprintf(`
import { KephalRelayHost, MemoryPeerStore } from %q;
const host = new KephalRelayHost({
  relayUrl: %q,
  hostName: 'TS Kephal Host',
  peerStore: new MemoryPeerStore(),
});
host.onMessage('kephal.rpc', (msg, peer) => {
  void host.sendMessage(peer.socketId, 'kephal.rpc', { from: 'ts-host', echo: msg.data }, { replyTo: msg.id });
});
host.onHttp(async () => Response.json({ ok: true, host: 'ts' }));
await host.start();
const pair = await host.createPairingSession({ ttlSeconds: 120 });
console.log('PAIR_CODE=' + pair.pairingCode);
const paired = await pair.waitForPeer();
console.log('HOST_SAS=' + paired.sas);
setTimeout(() => { void host.stop().then(() => process.exit(0)); }, 15000);
`, sdkJS, relayURL)

	tsHostCmd := exec.CommandContext(ctx, "node", "--input-type=module", "-e", tsHostScript)
	tsHostCmd.Dir = relayDir
	tsStdout, err := tsHostCmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var tsHostErr bytes.Buffer
	tsHostCmd.Stderr = &tsHostErr
	if err := tsHostCmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = tsHostCmd.Process.Kill()
		_ = tsHostCmd.Wait()
	}()

	scanner := bufio.NewScanner(tsStdout)
	var tsPairCode string
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if strings.HasPrefix(line, "PAIR_CODE=") {
			tsPairCode = strings.TrimPrefix(line, "PAIR_CODE=")
			break
		}
	}
	if tsPairCode == "" {
		t.Fatalf("TS KephalRelayHost did not output PAIR_CODE; stderr:\n%s", tsHostErr.String())
	}

	goPairRes, err := PairWithCode(ctx, relayURL, tsPairCode, PairOptions{DeviceName: "Go Peer Client"})
	if err != nil {
		t.Fatalf("Go PairWithCode <-> TS KephalRelayHost failed: %v\nstderr:\n%s", err, tsHostErr.String())
	}
	var tsHostSAS string
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if strings.HasPrefix(line, "HOST_SAS=") {
			tsHostSAS = strings.TrimPrefix(line, "HOST_SAS=")
			break
		}
	}
	if tsHostSAS != goPairRes.SAS {
		t.Fatalf("reverse cross-language SAS mismatch: go=%q ts=%q", goPairRes.SAS, tsHostSAS)
	}

	goClient, err := Connect(ctx, goPairRes.Credential, ClientConnectOptions{})
	if err != nil {
		t.Fatalf("Go Connect <-> TS KephalRelayHost failed: %v", err)
	}
	defer goClient.Close(1000, "done")

	if _, err := goClient.Ping(ctx); err != nil {
		t.Fatalf("Go Ping <-> TS KephalRelayHost failed: %v", err)
	}

	rpcCh := make(chan E2EEMessage, 1)
	goClient.OnMessage("kephal.rpc", func(msg E2EEMessage) { rpcCh <- msg })
	if err := goClient.SendMessage("kephal.rpc", map[string]any{"ping": "from-go"}, &MessageOptions{ID: "go-1"}); err != nil {
		t.Fatal(err)
	}
	select {
	case rep := <-rpcCh:
		if rep.ReplyTo != "go-1" || !strings.Contains(string(rep.Raw), `"ts-host"`) || !strings.Contains(string(rep.Raw), `"from-go"`) {
			t.Fatalf("unexpected Go->TS RPC reply: %+v raw=%s", rep, string(rep.Raw))
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for TS KephalRelayHost RPC reply")
	}

	tsHTTPResp, err := goClient.DoHTTP(ctx, http.MethodGet, "/health", nil, nil)
	if err != nil {
		t.Fatalf("Go DoHTTP <-> TS KephalRelayHost failed: %v", err)
	}
	tsHTTPBody, _ := io.ReadAll(tsHTTPResp.Body)
	_ = tsHTTPResp.Body.Close()
	if tsHTTPResp.StatusCode != 200 || !strings.Contains(string(tsHTTPBody), `"host":"ts"`) {
		t.Fatalf("unexpected Go->TS HTTP response: %d %s", tsHTTPResp.StatusCode, string(tsHTTPBody))
	}
}

// TestPairingWaitsForClientBeforeClosingHostSocket reproduces Cloudflare Workers
// PairingDO's behavior where a premature host disconnect sends `1001: Host closed pairing`
// to the client even if step 3 was just queued, verifying Host keeps the pairing socket
// open until the client finishes decrypting step 3 and disconnects cleanly.
func TestPairingWaitsForClientBeforeClosingHostSocket(t *testing.T) {
	type cfSlot struct {
		mu          sync.Mutex
		host        net.Conn
		hostMu      sync.Mutex
		client      net.Conn
		clientMu    sync.Mutex
		step3Queued bool
	}
	var slotsMu sync.Mutex
	slots := map[string]*cfSlot{}

	writeFrame := func(conn net.Conn, m *sync.Mutex, op ws.OpCode, data []byte) error {
		m.Lock()
		defer m.Unlock()
		return wsutil.WriteServerMessage(conn, op, data)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/agent":
			conn, _, _, err := ws.UpgradeHTTP(r, w)
			if err != nil {
				return
			}
			var wmu sync.Mutex
			go func() {
				defer conn.Close()
				for {
					data, _, err := wsutil.ReadClientData(conn)
					if err != nil {
						return
					}
					var f map[string]any
					if json.Unmarshal(data, &f) == nil && headerString(f, "t") == "register" {
						_ = writeFrame(conn, &wmu, ws.OpText, []byte(`{"t":"registered","proto":3,"window":1048576}`))
					}
				}
			}()
		case "/pair/ws":
			slotID := r.URL.Query().Get("slot")
			role := r.URL.Query().Get("role")
			conn, _, _, err := ws.UpgradeHTTP(r, w)
			if err != nil {
				return
			}
			slotsMu.Lock()
			sl := slots[slotID]
			if role == "host" {
				sl = &cfSlot{host: conn}
				slots[slotID] = sl
			} else if sl == nil {
				slotsMu.Unlock()
				_ = wsutil.WriteServerMessage(conn, ws.OpText, []byte(`{"t":"pair_error","code":"EXPIRED_OR_INVALID","message":"missing"}`))
				_ = conn.Close()
				return
			} else {
				sl.mu.Lock()
				sl.client = conn
				sl.mu.Unlock()
			}
			slotsMu.Unlock()

			exp := time.Now().Add(5 * time.Minute).UnixMilli()
			if role == "host" {
				_ = writeFrame(conn, &sl.hostMu, ws.OpText, []byte(fmt.Sprintf(`{"t":"pair_ready","role":"host","expiresAt":%d}`, exp)))
				go func() {
					defer func() {
						// Reproduce Cloudflare PairingDO.onDisconnect(host): if client is still attached
						// when host closes, immediately close client with 1001 Host closed pairing!
						sl.mu.Lock()
						cc := sl.client
						sl.mu.Unlock()
						if cc != nil {
							_ = writeFrame(cc, &sl.clientMu, ws.OpClose, ws.NewCloseFrameBody(ws.StatusGoingAway, "Host closed pairing"))
							_ = cc.Close()
						}
						_ = conn.Close()
					}()
					for {
						data, _, err := wsutil.ReadClientData(conn)
						if err != nil {
							return
						}
						var f map[string]any
						if json.Unmarshal(data, &f) != nil {
							continue
						}
						switch headerString(f, "t") {
						case "pair_msg":
							// Simulate WAN latency before delivering step 3 to client.
							payload, _ := f["payload"].(map[string]any)
							if headerInt(payload, "step", 0) == 3 {
								sl.mu.Lock()
								sl.step3Queued = true
								cc := sl.client
								sl.mu.Unlock()
								go func(target net.Conn, raw []byte) {
									time.Sleep(120 * time.Millisecond)
									sl.mu.Lock()
									stillOpen := sl.client == target
									sl.mu.Unlock()
									if stillOpen && target != nil {
										_ = writeFrame(target, &sl.clientMu, ws.OpText, raw)
									}
								}(cc, append([]byte(nil), data...))
								continue
							}
							sl.mu.Lock()
							cc := sl.client
							sl.mu.Unlock()
							if cc != nil {
								_ = writeFrame(cc, &sl.clientMu, ws.OpText, data)
							}
						case "pair_done":
							sl.mu.Lock()
							cc := sl.client
							sl.client = nil
							sl.mu.Unlock()
							if cc != nil {
								_ = writeFrame(cc, &sl.clientMu, ws.OpClose, ws.NewCloseFrameBody(ws.StatusNormalClosure, "Paired"))
								_ = cc.Close()
							}
							_ = writeFrame(conn, &sl.hostMu, ws.OpClose, ws.NewCloseFrameBody(ws.StatusNormalClosure, "Paired"))
							return
						}
					}
				}()
			} else {
				_ = writeFrame(conn, &sl.clientMu, ws.OpText, []byte(fmt.Sprintf(`{"t":"pair_ready","role":"client","expiresAt":%d}`, exp)))
				_ = writeFrame(sl.host, &sl.hostMu, ws.OpText, []byte(`{"t":"pair_peer_joined","role":"client"}`))
				go func() {
					defer func() {
						sl.mu.Lock()
						if sl.client == conn {
							sl.client = nil
						}
						sl.mu.Unlock()
						_ = writeFrame(sl.host, &sl.hostMu, ws.OpText, []byte(`{"t":"pair_peer_left","role":"client","reason":"Client disconnected"}`))
						_ = conn.Close()
					}()
					for {
						data, _, err := wsutil.ReadClientData(conn)
						if err != nil {
							return
						}
						_ = writeFrame(sl.host, &sl.hostMu, ws.OpText, data)
					}
				}()
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	host, err := NewHost(HostOptions{
		RelayURL:  srv.URL,
		HostName:  "CF-DO Host",
		PeerStore: NewMemoryPeerStore(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := host.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer host.Stop()

	pair, err := host.CreatePairingSession(ctx, PairingSessionOptions{TTLSeconds: 120})
	if err != nil {
		t.Fatal(err)
	}
	cliRes, err := PairWithQR(ctx, pair.QRURI, PairOptions{DeviceName: "Slow WAN Peer"})
	if err != nil {
		t.Fatalf("PairWithQR failed under Cloudflare DO timing: %v", err)
	}
	hostRes, err := pair.WaitForPeer(ctx)
	if err != nil {
		t.Fatalf("WaitForPeer failed: %v", err)
	}
	if cliRes.SAS != hostRes.SAS || cliRes.Credential.PeerID != hostRes.Peer.PeerID {
		t.Fatalf("SAS/PeerID mismatch: client=%+v host=%+v", cliRes, hostRes)
	}
}

// A frame can arrive before the receiving side calls OnMessage (the host
// announces the socket as open before its handler runs). It must reach the
// first handler, in order, and only once.
func TestVirtualWSKeepsFramesUntilFirstHandler(t *testing.T) {
	var l virtualWSListeners
	buf := []byte("first")
	l.deliverMessage(buf, false)
	copy(buf, "XXXXX") // the reader may reuse its frame buffer
	l.deliverMessage([]byte{1, 2}, true)

	var got []string
	l.OnMessage(func(data []byte, isBin bool) { got = append(got, fmt.Sprintf("%q/%v", data, isBin)) })
	var second []string
	l.OnMessage(func(data []byte, _ bool) { second = append(second, string(data)) })
	l.deliverMessage([]byte("third"), false)

	want := []string{`"first"/false`, `"\x01\x02"/true`, `"third"/false`}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("first handler got %v, want %v", got, want)
	}
	if fmt.Sprint(second) != "[third]" {
		t.Fatalf("later handler got %v, want only frames after it registered", second)
	}
}
