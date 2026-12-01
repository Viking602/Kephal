package app

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/relay"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func startAppTestRelayServer(t *testing.T) *httptest.Server {
	t.Helper()
	type agState struct {
		conn    net.Conn
		wmu     sync.Mutex
		clients map[string]net.Conn
	}
	type pairSlot struct {
		host   net.Conn
		hmu    sync.Mutex
		client net.Conn
		cmu    sync.Mutex
	}
	var mu sync.Mutex
	agents := map[string]*agState{}
	slots := map[string]*pairSlot{}
	seq := 0

	writeMsg := func(conn net.Conn, wmu *sync.Mutex, op ws.OpCode, data []byte) error {
		wmu.Lock()
		defer wmu.Unlock()
		return wsutil.WriteServerMessage(conn, op, data)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/agent":
			conn, _, _, err := ws.UpgradeHTTP(r, w)
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				var ag *agState
				var th string
				for {
					data, op, err := wsutil.ReadClientData(conn)
					if err != nil {
						if ag != nil {
							mu.Lock()
							delete(agents, th)
							for _, c := range ag.clients {
								_ = c.Close()
							}
							mu.Unlock()
						}
						return
					}
					if op == ws.OpBinary && ag != nil {
						kind, id, payload, ok := relay.DecodeBinary(data)
						if !ok {
							continue
						}
						mu.Lock()
						cc := ag.clients[id]
						mu.Unlock()
						if cc != nil {
							if kind == relay.BinWBin {
								_ = wsutil.WriteServerMessage(cc, ws.OpBinary, payload)
							} else if kind == relay.BinWText {
								_ = wsutil.WriteServerMessage(cc, ws.OpText, payload)
							}
						}
						continue
					}
					var f map[string]any
					if json.Unmarshal(data, &f) != nil {
						continue
					}
					switch f["t"] {
					case "register":
						th, _ = f["tokenHash"].(string)
						ag = &agState{conn: conn, clients: map[string]net.Conn{}}
						mu.Lock()
						agents[th] = ag
						mu.Unlock()
						_ = writeMsg(conn, &ag.wmu, ws.OpText, []byte(`{"t":"registered","proto":3}`))
					case "ping":
						if ag != nil {
							_ = writeMsg(conn, &ag.wmu, ws.OpText, []byte(`{"t":"pong"}`))
						}
					case "wclose":
						if ag != nil {
							cid, _ := f["id"].(string)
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
				_ = conn.Close()
				return
			} else {
				sl.client = conn
			}
			mu.Unlock()
			exp := time.Now().Add(5 * time.Minute).UnixMilli()
			if role == "host" {
				_ = writeMsg(conn, &sl.hmu, ws.OpText, []byte(fmt.Sprintf(`{"t":"pair_ready","role":"host","expiresAt":%d}`, exp)))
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
							_ = writeMsg(cc, &sl.cmu, ws.OpText, data)
						}
					}
				}()
			} else {
				_ = writeMsg(conn, &sl.cmu, ws.OpText, []byte(fmt.Sprintf(`{"t":"pair_ready","role":"client","expiresAt":%d}`, exp)))
				_ = writeMsg(sl.host, &sl.hmu, ws.OpText, []byte(`{"t":"pair_peer_joined","role":"client"}`))
				go func() {
					defer conn.Close()
					for {
						data, _, err := wsutil.ReadClientData(conn)
						if err != nil {
							return
						}
						_ = writeMsg(sl.host, &sl.hmu, ws.OpText, data)
					}
				}()
			}
		case strings.HasPrefix(r.URL.Path, "/c/"):
			rest := strings.TrimPrefix(r.URL.Path, "/c/")
			parts := strings.SplitN(rest, "/", 2)
			rt := parts[0]
			sub := "/"
			if len(parts) == 2 {
				sub = "/" + parts[1]
			}
			mu.Lock()
			ag := agents[relay.SHA256Hex(rt)]
			mu.Unlock()
			if ag == nil {
				http.Error(w, "offline", http.StatusBadGateway)
				return
			}
			conn, _, _, err := ws.UpgradeHTTP(r, w)
			if err != nil {
				return
			}
			mu.Lock()
			seq++
			cid := fmt.Sprintf("c%d", seq)
			ag.clients[cid] = conn
			mu.Unlock()
			openMsg, _ := json.Marshal(map[string]any{"t": "wopen", "id": cid, "path": sub})
			_ = writeMsg(ag.conn, &ag.wmu, ws.OpText, openMsg)
			go func() {
				defer func() {
					mu.Lock()
					delete(ag.clients, cid)
					mu.Unlock()
					closeMsg, _ := json.Marshal(map[string]any{"t": "wclose", "id": cid, "code": 1000})
					_ = writeMsg(ag.conn, &ag.wmu, ws.OpText, closeMsg)
					_ = conn.Close()
				}()
				for {
					data, op, err := wsutil.ReadClientData(conn)
					if err != nil {
						return
					}
					kind := relay.BinWText
					if op == ws.OpBinary {
						kind = relay.BinWBin
					}
					pkt, _ := relay.EncodeBinary(kind, cid, data)
					_ = writeMsg(ag.conn, &ag.wmu, ws.OpBinary, pkt)
				}
			}()
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestAppRelayHostClientPairingAndE2EERPC(t *testing.T) {
	srv := startAppTestRelayServer(t)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	hostDir := t.TempDir()
	hostDB, err := store.Open(ctx, hostDir)
	if err != nil {
		t.Fatal(err)
	}
	defer hostDB.Close()
	hostApp, err := New(ctx, hostDir, hostDB, map[string]agent.Adapter{}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		hostApp.Wait()
	}()

	clientDir := t.TempDir()
	clientDB, err := store.Open(ctx, clientDir)
	if err != nil {
		t.Fatal(err)
	}
	defer clientDB.Close()
	clientCtx, clientCancel := context.WithCancel(context.Background())
	clientApp, err := New(clientCtx, clientDir, clientDB, map[string]agent.Adapter{}, clientCancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		clientCancel()
		clientApp.Wait()
	}()

	call := func(a *App, method string, params any, out any) error {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		res, err := a.Handle(ctx, ipc.Request{Version: ipc.Version, RequestID: domain.ID(), Method: method, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, _ := json.Marshal(res)
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	// 1. Default RelayURL is empty and disabled
	var initSt domain.RelayState
	if err := call(hostApp, "relay.status", nil, &initSt); err != nil {
		t.Fatal(err)
	}
	if initSt.Config.Enabled || initSt.Config.RelayURL != "" || initSt.Status != "disconnected" {
		t.Fatalf("expected clean disabled default relay config, got %+v", initSt)
	}

	// 2. Configure and start Host PC
	var hostSt domain.RelayState
	if err := call(hostApp, "relay.config", RelayConfigParams{
		Enabled:  true,
		RelayURL: srv.URL,
		HostName: "Studio Host",
	}, &hostSt); err != nil {
		t.Fatalf("relay.config: %v", err)
	}
	if hostSt.Status != "connected" || hostSt.HostFingerprint == "" {
		t.Fatalf("expected connected host with fingerprint, got %+v", hostSt)
	}

	// 3. Start SPAKE2 pairing on Host
	var pairSt domain.RelayState
	if err := call(hostApp, "relay.pair.start", RelayPairStartParams{TTLSeconds: 120}, &pairSt); err != nil {
		t.Fatalf("relay.pair.start: %v", err)
	}
	if !pairSt.Pairing.Active || pairSt.Pairing.PairingCode == "" || pairSt.Pairing.QRPNGBase64 == "" {
		t.Fatalf("expected active pairing code and QR PNG, got %+v", pairSt.Pairing)
	}

	// 4. Pair and connect Peer PC Client via QR URI
	var cliSt domain.RelayState
	if err := call(clientApp, "relay.client.pair", RelayClientPairParams{
		QRURI:      pairSt.Pairing.QRURI,
		DeviceName: "Laptop Peer",
		ConnectNow: true,
	}, &cliSt); err != nil {
		t.Fatalf("relay.client.pair: %v", err)
	}
	if !cliSt.Client.Connected || cliSt.Client.SAS == "" || len(cliSt.Client.SavedHosts) != 1 {
		t.Fatalf("expected connected peer client, got %+v", cliSt.Client)
	}

	// 5. Execute real Vortex RPC (`ping`) over E2EE tunnel from Client App -> Host App!
	var rpcOut ConnectInfo
	if err := call(clientApp, "relay.client.rpc", RelayClientRPCParams{Method: "ping"}, &rpcOut); err != nil {
		t.Fatalf("relay.client.rpc ping: %v", err)
	}
	if rpcOut.Backend != "vortex" {
		t.Fatalf("unexpected remote ping result: %+v", rpcOut)
	}

	// 6. Verify forbidden RPC (`shutdown`) is blocked over E2EE relay
	if err := call(clientApp, "relay.client.rpc", RelayClientRPCParams{Method: "shutdown"}, nil); err == nil {
		t.Fatal("expected shutdown RPC to be rejected over relay")
	}

	// 7. Revoke peer on Host and verify peer list AND paired-success banner clear
	if err := call(hostApp, "relay.peer.revoke", RelayPeerRevokeParams{PeerID: cliSt.Client.PeerID}, &hostSt); err != nil {
		t.Fatalf("relay.peer.revoke: %v", err)
	}
	if len(hostSt.Peers) != 0 {
		t.Fatalf("expected 0 peers after revoke, got %+v", hostSt.Peers)
	}
	if hostSt.Pairing.LastPairedPeer != "" || hostSt.Pairing.LastPairedSAS != "" {
		t.Fatalf("revoking paired peer must clear LastPairedPeer/SAS banner, got %+v", hostSt.Pairing)
	}

	// 8. Direct QR invite: creating must NOT mark LastPairedPeer yet; canceling must revoke unused peer and NOT show paired success
	var invSt domain.RelayState
	if err := call(hostApp, "relay.invite.create", RelayInviteCreateParams{Label: "Direct QR Device"}, &invSt); err != nil {
		t.Fatalf("relay.invite.create: %v", err)
	}
	if !invSt.Pairing.Active || invSt.Pairing.Kind != "direct" || invSt.Pairing.LastPairedPeer != "" {
		t.Fatalf("direct invite must stay pending without LastPairedPeer before connection, got %+v", invSt.Pairing)
	}
	var cancelSt domain.RelayState
	if err := call(hostApp, "relay.pair.cancel", nil, &cancelSt); err != nil {
		t.Fatalf("relay.pair.cancel: %v", err)
	}
	if cancelSt.Pairing.Active || cancelSt.Pairing.LastPairedPeer != "" || len(cancelSt.Peers) != 0 {
		t.Fatalf("canceling unused direct invite must clear banner and revoke unused peer, got pairing=%+v peers=%+v", cancelSt.Pairing, cancelSt.Peers)
	}

	// 9. Revoking an active direct QR invite directly from Paired Devices must dismiss QR and NOT show paired success
	if err := call(hostApp, "relay.invite.create", RelayInviteCreateParams{Label: "Direct QR Device"}, &invSt); err != nil {
		t.Fatalf("relay.invite.create #2: %v", err)
	}
	if len(invSt.Peers) != 1 {
		t.Fatalf("expected 1 pre-provisioned direct peer, got %+v", invSt.Peers)
	}
	var revInvSt domain.RelayState
	if err := call(hostApp, "relay.peer.revoke", RelayPeerRevokeParams{PeerID: invSt.Peers[0].PeerID}, &revInvSt); err != nil {
		t.Fatalf("relay.peer.revoke direct invite: %v", err)
	}
	if revInvSt.Pairing.Active || revInvSt.Pairing.LastPairedPeer != "" || len(revInvSt.Peers) != 0 {
		t.Fatalf("revoking active direct invite must clear QR and never show paired success, got pairing=%+v peers=%+v", revInvSt.Pairing, revInvSt.Peers)
	}

	// 10. Direct QR invite ONLY marks LastPairedPeer once a real peer connects over E2EE
	if err := call(hostApp, "relay.invite.create", RelayInviteCreateParams{Label: "Direct QR Device"}, &invSt); err != nil {
		t.Fatalf("relay.invite.create #3: %v", err)
	}
	parsedQR, err := relay.ParseQRURI(invSt.Pairing.QRURI)
	if err != nil || parsedQR.Credential == nil {
		t.Fatalf("ParseQRURI direct invite failed: parsed=%+v err=%v", parsedQR, err)
	}
	directCli, err := relay.Connect(ctx, parsedQR.Credential, relay.ClientConnectOptions{Timeout: 5 * time.Second})
	if err != nil {
		t.Fatalf("relay.Connect direct invite failed: %v", err)
	}
	defer directCli.Close(1000, "done")
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if err := call(hostApp, "relay.status", nil, &hostSt); err == nil && !hostSt.Pairing.Active && hostSt.Pairing.LastPairedPeer == "Direct QR Device" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if hostSt.Pairing.Active || hostSt.Pairing.LastPairedPeer != "Direct QR Device" || hostSt.Pairing.LastPairedSAS == "" {
		t.Fatalf("expected direct invite to transition to paired success after real E2EE connect, got %+v", hostSt.Pairing)
	}
}
