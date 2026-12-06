package app

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/relay"
)

// RelayConfigParams updates relay configuration via `relay.config`.
type RelayConfigParams struct {
	Enabled         bool    `json:"enabled"`
	RelayURL        string  `json:"relay_url"`
	HostName        string  `json:"host_name,omitempty"`
	RegistrationKey *string `json:"registration_key,omitempty"`
}

// RelayPairStartParams starts a SPAKE2 pairing session via `relay.pair.start`.
type RelayPairStartParams struct {
	TTLSeconds int    `json:"ttl_seconds,omitempty"`
	Label      string `json:"label,omitempty"`
}

// RelayInviteCreateParams creates a direct credential QR invite via `relay.invite.create`.
type RelayInviteCreateParams struct {
	Label string `json:"label,omitempty"`
}

// RelayPeerRevokeParams revokes an authorized peer via `relay.peer.revoke`.
type RelayPeerRevokeParams struct {
	PeerID string `json:"peer_id"`
}

// RelayClientPairParams pairs this Kephal instance as a Peer PC Client via `relay.client.pair`.
type RelayClientPairParams struct {
	QRURI       string `json:"qr_uri,omitempty"`
	RelayURL    string `json:"relay_url,omitempty"`
	PairingCode string `json:"pairing_code,omitempty"`
	DeviceName  string `json:"device_name,omitempty"`
	ConnectNow  bool   `json:"connect_now,omitempty"`
}

// RelayClientConnectParams connects to a saved remote host via `relay.client.connect`.
type RelayClientConnectParams struct {
	HostID string `json:"host_id"`
}

// RelayClientRPCParams sends an E2EE RPC to the connected remote Host via `relay.client.rpc`.
type RelayClientRPCParams struct {
	Method    string          `json:"method"`
	CommandID string          `json:"command_id,omitempty"`
	Params    json.RawMessage `json:"params,omitempty"`
}

type savedRemoteHostRecord struct {
	ID              string                `json:"id"`
	Credential      *relay.PeerCredential `json:"credential"`
	LastConnectedAt string                `json:"last_connected_at,omitempty"`
}

type relayClientStateFile struct {
	Version int                     `json:"version"`
	Hosts   []savedRemoteHostRecord `json:"hosts"`
}

type relayRPCEnvelope struct {
	ID        string          `json:"id,omitempty"`
	Method    string          `json:"method"`
	CommandID string          `json:"command_id,omitempty"`
	Params    json.RawMessage `json:"params,omitempty"`
}

type relayRPCReply struct {
	ID     string          `json:"id,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  string          `json:"error,omitempty"`
}

type relayManager struct {
	app           *App
	dataDir       string
	hostStorePath string
	clientPath    string
	peerStore     *relay.FilePeerStore

	mu                  sync.Mutex
	closed              bool
	hostGen             uint64
	hostCancel          context.CancelFunc
	pairGen             uint64
	clientGen           uint64
	clientCancel        context.CancelFunc
	connectingHostID    string
	clientFileGate      chan struct{}
	relayCallSlots      chan struct{}
	cfg                 domain.RelayConfig
	host                *relay.KephalRelayHost
	hostStatus          relay.HostStatus
	lastError           string
	activePair          *relay.PairingSessionHandle
	pendingDirectPeerID string
	lastPairedPeerID    string
	pairingView         domain.RelayPairingView
	client              *relay.KephalRelayClient
	clientHostID        string
	clientRTTMs         int64
	clientErr           string
	pendingClientR      map[string]chan relayRPCReply
}

func newRelayManager(a *App, dataDir string, cfg domain.RelayConfig) *relayManager {
	relayDir := filepath.Join(dataDir, "relay")
	hostPath := filepath.Join(relayDir, "host.json")
	clientPath := filepath.Join(relayDir, "client.json")
	return &relayManager{
		app:            a,
		dataDir:        dataDir,
		hostStorePath:  hostPath,
		clientPath:     clientPath,
		peerStore:      relay.NewFilePeerStore(hostPath),
		cfg:            domain.NormalizeRelayConfig(cfg),
		hostStatus:     relay.HostStatusDisconnected,
		pendingClientR: make(map[string]chan relayRPCReply),
		clientFileGate: make(chan struct{}, 1),
		relayCallSlots: make(chan struct{}, 16),
	}
}

func (m *relayManager) activeClientCount() int {
	if m == nil {
		return 0
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	n := 0
	if m.host != nil && m.hostStatus == relay.HostStatusConnected {
		n++
	}
	if m.client != nil {
		n++
	}
	return n
}

func (m *relayManager) MaybeAutoStart(ctx context.Context) {
	m.mu.Lock()
	cfg := m.cfg
	m.mu.Unlock()
	if !cfg.Enabled || strings.TrimSpace(cfg.RelayURL) == "" {
		return
	}
	go func() {
		startCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		if err := m.startHost(startCtx, cfg); err != nil {
			slog.Warn("kephal relay host auto-start failed", "error", err)
		}
	}()
}

func (m *relayManager) Shutdown() {
	m.mu.Lock()
	m.closed = true
	m.hostGen++
	m.clientGen++
	m.pairGen++
	host, hostCancel := m.host, m.hostCancel
	m.host, m.hostCancel = nil, nil
	pair := m.activePair
	m.activePair = nil
	client, clientCancel := m.client, m.clientCancel
	m.client, m.clientCancel = nil, nil
	m.hostStatus = relay.HostStatusDisconnected
	m.mu.Unlock()

	if hostCancel != nil {
		hostCancel()
	}
	if clientCancel != nil {
		clientCancel()
	}
	var wg sync.WaitGroup
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if pair != nil {
		wg.Go(func() { _ = m.relayCall(ctx, func() error { pair.Cancel(); return nil }) })
	}
	if host != nil {
		wg.Go(func() { _ = m.relayCall(ctx, host.Stop) })
	}
	if client != nil {
		wg.Go(func() { _ = m.relayCall(ctx, func() error { return client.Close(1000, "Kephal shutting down") }) })
	}
	wg.Wait()
}

// The relay transport has synchronous operations whose socket writes cannot
// be canceled by its callers. Bound the number of those operations in flight
// and allow daemon RPCs and shutdown to return when their contexts expire.
func (m *relayManager) relayCall(ctx context.Context, fn func() error) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case m.relayCallSlots <- struct{}{}:
	default:
		return fmt.Errorf("%w: relay transport is busy", domain.ErrConflict)
	}
	done := make(chan error, 1)
	go func() {
		defer func() { <-m.relayCallSlots }()
		done <- fn()
	}()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		select {
		case err := <-done:
			return err
		default:
			return ctx.Err()
		}
	}
}

func (m *relayManager) closeRelayCall(fn func() error) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = m.relayCall(ctx, fn)
}

func (m *relayManager) effectiveHostName(cfg domain.RelayConfig) string {
	if strings.TrimSpace(cfg.HostName) != "" {
		return strings.TrimSpace(cfg.HostName)
	}
	if hn, err := os.Hostname(); err == nil && strings.TrimSpace(hn) != "" {
		return strings.TrimSpace(hn)
	}
	return "Kephal Host"
}

func (m *relayManager) startHost(ctx context.Context, cfg domain.RelayConfig) error {
	cfg = domain.NormalizeRelayConfig(cfg)
	if cfg.RelayURL == "" {
		return fmt.Errorf("%w: relay URL is required", domain.ErrInvalid)
	}
	if _, err := relay.NormalizeRelayHTTPURL(cfg.RelayURL); err != nil {
		return fmt.Errorf("%w: %v", domain.ErrInvalid, err)
	}

	m.mu.Lock()
	if m.closed || m.cfg != cfg {
		m.mu.Unlock()
		return domain.ErrConflict
	}
	oldHost := m.host
	oldPair := m.activePair
	oldCancel := m.hostCancel
	m.hostGen++
	m.pairGen++
	gen := m.hostGen
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	m.hostCancel = cancel
	m.host = nil
	m.activePair = nil
	m.pendingDirectPeerID = ""
	m.lastPairedPeerID = ""
	m.pairingView = domain.RelayPairingView{}
	m.lastError = ""
	m.hostStatus = relay.HostStatusConnecting
	m.mu.Unlock()

	if oldCancel != nil {
		oldCancel()
	}
	if oldPair != nil {
		m.closeRelayCall(func() error { oldPair.Cancel(); return nil })
	}
	if oldHost != nil {
		m.closeRelayCall(oldHost.Stop)
	}

	autoReconnect := true
	hostName := m.effectiveHostName(cfg)
	h, err := relay.NewHost(relay.HostOptions{
		RelayURL:        cfg.RelayURL,
		HostName:        hostName,
		RegistrationKey: cfg.RegistrationKey,
		PeerStore:       m.peerStore,
		AutoReconnect:   &autoReconnect,
		OnStatusChange: func(st relay.HostStatus) {
			m.mu.Lock()
			if m.hostGen == gen {
				m.hostStatus = st
				if st == relay.HostStatusConnected {
					m.lastError = ""
				}
			}
			m.mu.Unlock()
		},
		OnPeerConnected: func(peer relay.ConnectedPeerInfo) {
			m.mu.Lock()
			defer m.mu.Unlock()
			if m.hostGen == gen && m.pendingDirectPeerID != "" && peer.PeerID == m.pendingDirectPeerID {
				m.pendingDirectPeerID = ""
				lbl := peer.Label
				if lbl == "" {
					lbl = peer.PeerID
				}
				m.lastPairedPeerID = peer.PeerID
				m.pairingView = domain.RelayPairingView{
					Active:         false,
					LastPairedPeer: lbl,
					LastPairedSAS:  peer.SAS,
				}
			}
		},
		OnError: func(err error) {
			if err == nil {
				return
			}
			m.mu.Lock()
			if m.hostGen == gen {
				m.lastError = err.Error()
			}
			m.mu.Unlock()
		},
	})
	if err != nil {
		m.mu.Lock()
		if m.hostGen == gen {
			m.hostCancel = nil
			m.hostStatus = relay.HostStatusDisconnected
			m.lastError = err.Error()
		}
		m.mu.Unlock()
		return err
	}

	// Wire Kephal's E2EE RPC & SSE handlers directly into the Host multiplexer.
	h.OnMessage("kephal.rpc", func(msg relay.E2EEMessage, peer relay.ConnectedPeerInfo) {
		m.handleRemoteRPCMessage(h, msg, peer)
	})
	h.OnHTTP(func(req *relay.HostHTTPRequest, peer relay.ConnectedPeerInfo) (*relay.HostHTTPResponse, error) {
		return m.handleRemoteHTTP(req, peer)
	})

	err = m.relayCall(ctx, func() error {
		err := h.Start(ctx)
		m.mu.Lock()
		current := !m.closed && m.hostGen == gen
		if current {
			m.hostCancel = nil
			if err == nil && ctx.Err() == nil {
				m.host = h
				m.mu.Unlock()
				return nil
			}
			m.hostStatus = relay.HostStatusDisconnected
			if err != nil {
				m.lastError = err.Error()
			}
		}
		m.mu.Unlock()
		_ = h.Stop()
		if err != nil {
			return err
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return domain.ErrConflict
	})
	if err != nil {
		var stale *relay.KephalRelayHost
		m.mu.Lock()
		if m.hostGen == gen {
			m.hostGen++
			m.hostCancel = nil
			stale = m.host
			m.host = nil
			m.hostStatus = relay.HostStatusDisconnected
			m.lastError = err.Error()
		}
		m.mu.Unlock()
		if stale != nil {
			m.closeRelayCall(stale.Stop)
		}
	}
	return err
}

func (m *relayManager) stopHost(cfg domain.RelayConfig) {
	m.mu.Lock()
	if m.cfg != cfg {
		m.mu.Unlock()
		return
	}
	m.hostGen++
	m.pairGen++
	host, cancel := m.host, m.hostCancel
	pair := m.activePair
	m.host, m.hostCancel = nil, nil
	m.activePair = nil
	m.pendingDirectPeerID = ""
	m.lastPairedPeerID = ""
	m.pairingView = domain.RelayPairingView{}
	m.hostStatus = relay.HostStatusDisconnected
	m.lastError = ""
	m.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if pair != nil {
		m.closeRelayCall(func() error { pair.Cancel(); return nil })
	}
	if host != nil {
		m.closeRelayCall(host.Stop)
	}
}

func isRemoteRPCAllowed(method string) bool {
	if method == "" || method == "shutdown" || strings.HasPrefix(method, "tool.") || strings.HasPrefix(method, "dag.trust.") {
		return false
	}
	return true
}

func (m *relayManager) handleRemoteRPCMessage(h *relay.KephalRelayHost, msg relay.E2EEMessage, peer relay.ConnectedPeerInfo) {
	reply := func(frame relayRPCReply) {
		ctx, cancel := context.WithTimeout(m.app.lifecycleCtx(), 3*time.Second)
		defer cancel()
		_ = m.relayCall(ctx, func() error {
			return h.SendMessage(peer.SocketID, "kephal.rpc", frame, &relay.MessageOptions{ReplyTo: msg.ID})
		})
	}
	var env relayRPCEnvelope
	if err := json.Unmarshal(msg.Raw, &env); err != nil {
		reply(relayRPCReply{ID: msg.ID, Error: "invalid RPC request JSON"})
		return
	}
	reqID := env.ID
	if reqID == "" {
		reqID = msg.ID
	}
	if !isRemoteRPCAllowed(env.Method) {
		reply(relayRPCReply{ID: reqID, Error: fmt.Sprintf("method %q is not permitted over relay", env.Method)})
		return
	}
	ctx, cancel := context.WithTimeout(m.app.lifecycleCtx(), 35*time.Second)
	defer cancel()
	res, err := m.app.Handle(ctx, ipc.Request{
		Version:   ipc.Version,
		RequestID: reqID,
		CommandID: env.CommandID,
		Method:    env.Method,
		Params:    env.Params,
	})
	frame := relayRPCReply{ID: reqID}
	if err != nil {
		frame.Error = err.Error()
	} else if b, merr := json.Marshal(res); merr == nil {
		frame.Result = b
	} else {
		frame.Error = merr.Error()
	}
	reply(frame)
}

func (m *relayManager) handleRemoteHTTP(req *relay.HostHTTPRequest, _ relay.ConnectedPeerInfo) (*relay.HostHTTPResponse, error) {
	u, err := url.Parse(req.Path)
	if err != nil {
		return jsonHTTPResp(http.StatusBadRequest, map[string]any{"error": "invalid request path"}), nil
	}
	switch {
	case req.Method == http.MethodGet && u.Path == "/health":
		m.mu.Lock()
		cfg := m.cfg
		m.mu.Unlock()
		hn := m.effectiveHostName(cfg)
		return jsonHTTPResp(http.StatusOK, map[string]any{
			"ok":       true,
			"backend":  "kephal",
			"version":  relay.Version,
			"hostName": hn,
		}), nil

	case req.Method == http.MethodPost && u.Path == "/rpc":
		if req.Body == nil {
			return jsonHTTPResp(http.StatusBadRequest, map[string]any{"error": "missing body"}), nil
		}
		raw, rerr := io.ReadAll(io.LimitReader(req.Body, 4<<20))
		if rerr != nil {
			return jsonHTTPResp(http.StatusBadRequest, map[string]any{"error": rerr.Error()}), nil
		}
		var env relayRPCEnvelope
		if uerr := json.Unmarshal(raw, &env); uerr != nil {
			return jsonHTTPResp(http.StatusBadRequest, map[string]any{"error": "invalid JSON body"}), nil
		}
		if !isRemoteRPCAllowed(env.Method) {
			return jsonHTTPResp(http.StatusForbidden, map[string]any{"error": fmt.Sprintf("method %q is not permitted over relay", env.Method)}), nil
		}
		ctx, cancel := context.WithTimeout(req.Context, 35*time.Second)
		defer cancel()
		res, herr := m.app.Handle(ctx, ipc.Request{
			Version:   ipc.Version,
			RequestID: domain.ID(),
			CommandID: env.CommandID,
			Method:    env.Method,
			Params:    env.Params,
		})
		if herr != nil {
			return jsonHTTPResp(http.StatusBadRequest, map[string]any{"error": herr.Error()}), nil
		}
		return jsonHTTPRespForReq(req, http.StatusOK, map[string]any{"result": res}), nil

	case req.Method == http.MethodGet && u.Path == "/events":
		after, _ := strconv.ParseInt(u.Query().Get("after"), 10, 64)
		pr, pw := io.Pipe()
		stop := context.AfterFunc(req.Context, func() { _ = pr.Close() })
		go func() {
			defer stop()
			defer pw.Close()
			seq := after
			for req.Context.Err() == nil {
				evs, eerr := m.app.events(req.Context, seq, 3500)
				if eerr != nil {
					return
				}
				if len(evs) == 0 {
					if _, werr := io.WriteString(pw, ": keepalive\n\n"); werr != nil {
						return
					}
					continue
				}
				for _, ev := range evs {
					if ev.Seq > seq {
						seq = ev.Seq
					}
					b, _ := json.Marshal(ev)
					if _, werr := fmt.Fprintf(pw, "id: %d\ndata: %s\n\n", ev.Seq, b); werr != nil {
						return
					}
				}
			}
		}()
		hdr := http.Header{
			"Content-Type":  {"text/event-stream; charset=utf-8"},
			"Cache-Control": {"no-cache"},
		}
		return &relay.HostHTTPResponse{Status: http.StatusOK, Headers: hdr, Body: pr}, nil

	default:
		return jsonHTTPResp(http.StatusNotFound, map[string]any{"error": "unknown kephal relay endpoint"}), nil
	}
}

func jsonHTTPResp(status int, v any) *relay.HostHTTPResponse {
	b, _ := json.Marshal(v)
	return &relay.HostHTTPResponse{
		Status:  status,
		Headers: http.Header{"Content-Type": {"application/json; charset=utf-8"}},
		Body:    io.NopCloser(bytes.NewReader(b)),
	}
}

func jsonHTTPRespForReq(req *relay.HostHTTPRequest, status int, v any) *relay.HostHTTPResponse {
	b, _ := json.Marshal(v)
	hdr := http.Header{"Content-Type": {"application/json; charset=utf-8"}}
	if req != nil && len(b) >= 1024 && strings.Contains(strings.ToLower(req.Headers.Get("Accept-Encoding")), "gzip") {
		var gzBuf bytes.Buffer
		if gw, err := gzip.NewWriterLevel(&gzBuf, gzip.BestSpeed); err == nil {
			if _, werr := gw.Write(b); werr == nil && gw.Close() == nil && gzBuf.Len() < len(b) {
				hdr.Set("Content-Encoding", "gzip")
				hdr.Set("Vary", "Accept-Encoding")
				return &relay.HostHTTPResponse{
					Status:  status,
					Headers: hdr,
					Body:    io.NopCloser(bytes.NewReader(gzBuf.Bytes())),
				}
			}
		}
	}
	return &relay.HostHTTPResponse{
		Status:  status,
		Headers: hdr,
		Body:    io.NopCloser(bytes.NewReader(b)),
	}
}

func (m *relayManager) loadClientFile() relayClientStateFile {
	b, err := os.ReadFile(m.clientPath)
	if err != nil {
		return relayClientStateFile{Version: 1}
	}
	var st relayClientStateFile
	if json.Unmarshal(b, &st) != nil {
		return relayClientStateFile{Version: 1}
	}
	if st.Version == 0 {
		st.Version = 1
	}
	return st
}

func (m *relayManager) saveClientFile(st relayClientStateFile) error {
	dir := filepath.Dir(m.clientPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".relay-client-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	if err := enc.Encode(st); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, m.clientPath)
}

func (m *relayManager) updateClientFile(ctx context.Context, edit func(*relayClientStateFile) bool) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case m.clientFileGate <- struct{}{}:
		defer func() { <-m.clientFileGate }()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	st := m.loadClientFile()
	if !edit(&st) {
		return nil
	}
	return m.saveClientFile(st)
}

func (m *relayManager) State() domain.RelayState {
	m.mu.Lock()
	cfg := m.cfg
	host := m.host
	status := m.hostStatus
	lastErr := m.lastError
	pairView := m.pairingView
	if pairView.Active && pairView.ExpiresAt != "" {
		if exp, err := time.Parse(time.RFC3339Nano, pairView.ExpiresAt); err == nil && !time.Now().Before(exp) {
			pairView.Active = false
			m.pairingView.Active = false
		}
	}
	client := m.client
	clientHostID := m.clientHostID
	clientRTT := m.clientRTTMs
	clientErr := m.clientErr
	m.mu.Unlock()
	savedFile := m.loadClientFile()

	var fp string
	onlineByPeer := map[string]relay.ConnectedPeerInfo{}
	if host != nil {
		if id := host.TunnelIdentity(); id != nil {
			fp = id.HostFingerprint
		}
		for _, cp := range host.ConnectedPeers() {
			onlineByPeer[cp.PeerID] = cp
		}
	} else if id, err := m.peerStore.GetIdentity(); err == nil && id != nil {
		fp = id.HostFingerprint
	}

	var peers []domain.RelayPeerView
	if stored, err := m.peerStore.ListPeers(); err == nil {
		peers = make([]domain.RelayPeerView, 0, len(stored))
		for _, p := range stored {
			cp, online := onlineByPeer[p.PeerID]
			peers = append(peers, domain.RelayPeerView{
				PeerID:     p.PeerID,
				Label:      p.Label,
				Mode:       p.Mode,
				CreatedAt:  p.CreatedAt,
				LastSeenAt: p.LastSeenAt,
				Online:     online,
				SAS:        cp.SAS,
			})
		}
		sort.Slice(peers, func(i, j int) bool {
			if peers[i].Online != peers[j].Online {
				return peers[i].Online
			}
			return peers[i].CreatedAt > peers[j].CreatedAt
		})
	}

	savedHosts := make([]domain.RelaySavedHost, 0, len(savedFile.Hosts))
	for _, rec := range savedFile.Hosts {
		if rec.Credential == nil {
			continue
		}
		savedHosts = append(savedHosts, domain.RelaySavedHost{
			ID:              rec.ID,
			HostName:        rec.Credential.HostName,
			RelayURL:        rec.Credential.RelayURL,
			PeerID:          rec.Credential.PeerID,
			HostFingerprint: rec.Credential.HostFingerprint,
			Mode:            rec.Credential.Mode,
			CreatedAt:       rec.Credential.CreatedAt,
			LastConnectedAt: rec.LastConnectedAt,
		})
	}

	clientView := domain.RelayClientView{
		Error:      clientErr,
		SavedHosts: savedHosts,
	}
	if client != nil {
		clientView.Connected = true
		clientView.HostID = clientHostID
		clientView.HostName = client.HostName
		clientView.RelayURL = client.Credential.RelayURL
		clientView.PeerID = client.Credential.PeerID
		clientView.SAS = client.SAS
		clientView.RTTMs = clientRTT
	}

	return domain.RelayState{
		Config:          cfg,
		Status:          string(status),
		HostName:        m.effectiveHostName(cfg),
		HostFingerprint: fp,
		ConnectedCount:  len(onlineByPeer),
		LastError:       lastErr,
		Peers:           peers,
		Pairing:         pairView,
		Client:          clientView,
	}
}

func (a *App) relayRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.relay == nil {
		return nil, fmt.Errorf("%w: relay manager unavailable", domain.ErrInvalid)
	}
	switch req.Method {
	case "relay.status":
		return a.relay.State(), nil

	case "relay.config":
		p, err := params[RelayConfigParams](req)
		if err != nil {
			return nil, err
		}
		unlock, err := a.lockEntity(ctx, "settings")
		if err != nil {
			return nil, err
		}
		defer unlock()
		next := a.runtimeSettings()
		nextCfg := next.Relay
		nextCfg.Enabled = p.Enabled
		nextCfg.RelayURL = strings.TrimRight(strings.TrimSpace(p.RelayURL), "/")
		nextCfg.HostName = strings.TrimSpace(p.HostName)
		if p.RegistrationKey != nil {
			nextCfg.RegistrationKey = strings.TrimSpace(*p.RegistrationKey)
		}
		nextCfg = domain.NormalizeRelayConfig(nextCfg)
		if nextCfg.RelayURL != "" {
			if _, err := relay.NormalizeRelayHTTPURL(nextCfg.RelayURL); err != nil {
				return nil, fmt.Errorf("%w: %v", domain.ErrInvalid, err)
			}
		}
		if nextCfg.Enabled && nextCfg.RelayURL == "" {
			return nil, fmt.Errorf("%w: relay URL is required before enabling Remote Access", domain.ErrInvalid)
		}
		next.Relay = nextCfg
		if err := SaveRuntimeSettings(a.dataDir, next); err != nil {
			return nil, err
		}
		a.mu.Lock()
		a.settings = next
		a.mu.Unlock()

		a.relay.mu.Lock()
		a.relay.cfg = nextCfg
		a.relay.mu.Unlock()
		unlock()

		if nextCfg.Enabled {
			if err := a.relay.startHost(ctx, nextCfg); err != nil {
				return a.relay.State(), err
			}
		} else {
			a.relay.stopHost(nextCfg)
		}
		return a.relay.State(), nil

	case "relay.pair.start":
		p, err := params[RelayPairStartParams](req)
		if err != nil {
			return nil, err
		}
		if err := a.relay.startPairing(ctx, p); err != nil {
			return nil, err
		}
		return a.relay.State(), nil

	case "relay.pair.cancel":
		a.relay.cancelPairing()
		return a.relay.State(), nil

	case "relay.invite.create":
		p, err := params[RelayInviteCreateParams](req)
		if err != nil {
			return nil, err
		}
		if err := a.relay.createDirectInvite(ctx, p.Label); err != nil {
			return nil, err
		}
		return a.relay.State(), nil

	case "relay.peer.revoke":
		p, err := params[RelayPeerRevokeParams](req)
		if err != nil {
			return nil, err
		}
		pid := strings.TrimSpace(p.PeerID)
		if pid == "" {
			return nil, fmt.Errorf("%w: peer_id is required", domain.ErrInvalid)
		}
		a.relay.mu.Lock()
		host := a.relay.host
		a.relay.mu.Unlock()
		if host != nil {
			if _, err := host.RevokePeer(pid); err != nil {
				return nil, err
			}
		} else {
			if _, err := a.relay.peerStore.DeletePeer(pid); err != nil {
				return nil, err
			}
		}
		a.relay.mu.Lock()
		if a.relay.pendingDirectPeerID == pid {
			a.relay.pendingDirectPeerID = ""
			a.relay.pairingView = domain.RelayPairingView{}
		}
		if a.relay.lastPairedPeerID == pid {
			a.relay.lastPairedPeerID = ""
			a.relay.pairingView.LastPairedPeer = ""
			a.relay.pairingView.LastPairedSAS = ""
		}
		a.relay.mu.Unlock()
		return a.relay.State(), nil

	case "relay.client.pair":
		p, err := params[RelayClientPairParams](req)
		if err != nil {
			return nil, err
		}
		if err := a.relay.clientPair(ctx, p); err != nil {
			return nil, err
		}
		return a.relay.State(), nil

	case "relay.client.connect":
		p, err := params[RelayClientConnectParams](req)
		if err != nil {
			return nil, err
		}
		if err := a.relay.clientConnectByID(ctx, strings.TrimSpace(p.HostID)); err != nil {
			return nil, err
		}
		return a.relay.State(), nil

	case "relay.client.disconnect":
		a.relay.clientDisconnect()
		return a.relay.State(), nil

	case "relay.client.remove":
		p, err := params[RelayClientConnectParams](req)
		if err != nil {
			return nil, err
		}
		if err := a.relay.clientRemoveHost(ctx, strings.TrimSpace(p.HostID)); err != nil {
			return nil, err
		}
		return a.relay.State(), nil

	case "relay.client.ping":
		if _, err := a.relay.clientPing(ctx); err != nil {
			return nil, err
		}
		return a.relay.State(), nil

	case "relay.client.rpc":
		p, err := params[RelayClientRPCParams](req)
		if err != nil {
			return nil, err
		}
		return a.relay.clientCallRPC(ctx, p)

	default:
		return nil, fmt.Errorf("%w: unknown relay method %q", domain.ErrInvalid, req.Method)
	}
}

func (m *relayManager) ensureHostReady(ctx context.Context) (*relay.KephalRelayHost, error) {
	m.mu.Lock()
	host := m.host
	cfg := m.cfg
	m.mu.Unlock()
	if host != nil {
		return host, nil
	}
	if strings.TrimSpace(cfg.RelayURL) == "" {
		return nil, fmt.Errorf("%w: configure a Relay URL first", domain.ErrInvalid)
	}
	if err := m.startHost(ctx, cfg); err != nil {
		return nil, err
	}
	m.mu.Lock()
	host = m.host
	m.mu.Unlock()
	if host == nil {
		return nil, errors.New("relay host unavailable")
	}
	return host, nil
}

func (m *relayManager) startPairing(ctx context.Context, p RelayPairStartParams) error {
	host, err := m.ensureHostReady(ctx)
	if err != nil {
		return err
	}
	m.mu.Lock()
	m.pairGen++
	gen := m.pairGen
	oldPair := m.activePair
	oldPendingDirect := m.pendingDirectPeerID
	m.activePair = nil
	m.pendingDirectPeerID = ""
	m.mu.Unlock()
	if oldPair != nil {
		m.closeRelayCall(func() error { oldPair.Cancel(); return nil })
	}
	if oldPendingDirect != "" {
		_, _ = host.RevokePeer(oldPendingDirect)
	}

	ttl := p.TTLSeconds
	if ttl <= 0 {
		ttl = 300
	}
	handle, err := host.CreatePairingSession(ctx, relay.PairingSessionOptions{
		TTLSeconds: ttl,
		Label:      strings.TrimSpace(p.Label),
	})
	if err != nil {
		return err
	}
	pngBytes, _ := handle.QRPNG(320)
	view := domain.RelayPairingView{
		Active:      true,
		Kind:        "spake2",
		PairingCode: handle.PairingCode,
		QRURI:       handle.QRURI,
		QRPNGBase64: base64.StdEncoding.EncodeToString(pngBytes),
		ExpiresAt:   handle.ExpiresAt.UTC().Format(time.RFC3339Nano),
	}
	m.mu.Lock()
	if m.closed || m.host != host || m.pairGen != gen {
		m.mu.Unlock()
		m.closeRelayCall(func() error { handle.Cancel(); return nil })
		return domain.ErrConflict
	}
	m.activePair = handle
	m.lastPairedPeerID = ""
	m.pairingView = view
	m.mu.Unlock()

	go func(hnd *relay.PairingSessionHandle) {
		waitCtx, cancel := context.WithDeadline(m.app.lifecycleCtx(), hnd.ExpiresAt)
		defer cancel()
		res, werr := hnd.WaitForPeer(waitCtx)
		if waitCtx.Err() != nil {
			m.closeRelayCall(func() error { hnd.Cancel(); return nil })
		}
		m.mu.Lock()
		defer m.mu.Unlock()
		if m.activePair != hnd {
			return
		}
		m.activePair = nil
		m.pairingView.Active = false
		if werr != nil {
			if !strings.Contains(strings.ToLower(werr.Error()), "cancel") {
				m.pairingView.Error = werr.Error()
			}
			return
		}
		if res != nil {
			lbl := res.Peer.Label
			if lbl == "" {
				lbl = res.Peer.PeerID
			}
			m.lastPairedPeerID = res.Peer.PeerID
			m.pairingView.LastPairedPeer = lbl
			m.pairingView.LastPairedSAS = res.SAS
			m.pairingView.Error = ""
		}
	}(handle)
	return nil
}

func (m *relayManager) cancelPairing() {
	m.mu.Lock()
	m.pairGen++
	pair := m.activePair
	host := m.host
	pendingDirect := m.pendingDirectPeerID
	m.activePair = nil
	m.pendingDirectPeerID = ""
	m.lastPairedPeerID = ""
	m.pairingView = domain.RelayPairingView{}
	m.mu.Unlock()
	if pair != nil {
		m.closeRelayCall(func() error { pair.Cancel(); return nil })
	}
	if pendingDirect != "" {
		if host != nil {
			_, _ = host.RevokePeer(pendingDirect)
		} else {
			_, _ = m.peerStore.DeletePeer(pendingDirect)
		}
	}
}

func (m *relayManager) createDirectInvite(ctx context.Context, label string) error {
	host, err := m.ensureHostReady(ctx)
	if err != nil {
		return err
	}
	m.mu.Lock()
	m.pairGen++
	gen := m.pairGen
	oldPendingDirect := m.pendingDirectPeerID
	m.pendingDirectPeerID = ""
	m.mu.Unlock()
	if oldPendingDirect != "" {
		_, _ = host.RevokePeer(oldPendingDirect)
	}
	inv, err := host.CreateDirectInvite(label)
	if err != nil {
		return err
	}
	pngBytes, _ := relay.RenderQRPNG(inv.QRURI, 320)
	m.mu.Lock()
	if m.closed || m.host != host || m.pairGen != gen {
		m.mu.Unlock()
		_, _ = host.RevokePeer(inv.Peer.PeerID)
		return domain.ErrConflict
	}
	oldPair := m.activePair
	m.activePair = nil
	m.pendingDirectPeerID = inv.Peer.PeerID
	m.lastPairedPeerID = ""
	m.pairingView = domain.RelayPairingView{
		Active:      true,
		Kind:        "direct",
		QRURI:       inv.QRURI,
		QRPNGBase64: base64.StdEncoding.EncodeToString(pngBytes),
	}
	m.mu.Unlock()
	if oldPair != nil {
		m.closeRelayCall(func() error { oldPair.Cancel(); return nil })
	}
	return nil
}

func (m *relayManager) clientPair(ctx context.Context, p RelayClientPairParams) error {
	devName := strings.TrimSpace(p.DeviceName)
	if devName == "" {
		if hn, err := os.Hostname(); err == nil && strings.TrimSpace(hn) != "" {
			devName = strings.TrimSpace(hn)
		} else {
			devName = "Kephal Desktop"
		}
	}
	var res *relay.PairResult
	var err error
	if uri := strings.TrimSpace(p.QRURI); uri != "" {
		res, err = relay.PairWithQR(ctx, uri, relay.PairOptions{DeviceName: devName, Timeout: 30 * time.Second})
	} else {
		if strings.TrimSpace(p.RelayURL) == "" || strings.TrimSpace(p.PairingCode) == "" {
			return fmt.Errorf("%w: provide either qr_uri or both relay_url and pairing_code", domain.ErrInvalid)
		}
		res, err = relay.PairWithCode(ctx, p.RelayURL, p.PairingCode, relay.PairOptions{DeviceName: devName, Timeout: 30 * time.Second})
	}
	if err != nil {
		m.mu.Lock()
		m.clientErr = err.Error()
		m.mu.Unlock()
		return err
	}

	hostID := domain.ID()
	if err := m.updateClientFile(ctx, func(st *relayClientStateFile) bool {
		for i := range st.Hosts {
			host := &st.Hosts[i]
			if host.Credential != nil && host.Credential.PeerID == res.Credential.PeerID &&
				host.Credential.RelayURL == res.Credential.RelayURL {
				hostID = host.ID
				host.Credential = res.Credential
				return true
			}
		}
		st.Hosts = append(st.Hosts, savedRemoteHostRecord{ID: hostID, Credential: res.Credential})
		return true
	}); err != nil {
		return err
	}
	m.mu.Lock()
	m.clientErr = ""
	m.mu.Unlock()
	if p.ConnectNow {
		return m.clientConnectByID(ctx, hostID)
	}
	return nil
}

func (m *relayManager) clientConnectByID(ctx context.Context, hostID string) error {
	var target *savedRemoteHostRecord
	st := m.loadClientFile()
	for _, host := range st.Hosts {
		if host.ID == hostID {
			target = &host
			break
		}
	}
	if target == nil || target.Credential == nil {
		return fmt.Errorf("%w: remote host %q not found", domain.ErrNotFound, hostID)
	}

	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return domain.ErrConflict
	}
	m.clientGen++
	gen := m.clientGen
	oldClient, oldCancel := m.client, m.clientCancel
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	m.clientCancel = cancel
	m.connectingHostID = hostID
	m.client = nil
	m.clientHostID = ""
	m.clientRTTMs = 0
	m.clientErr = ""
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		if m.clientGen == gen {
			m.clientCancel = nil
			m.connectingHostID = ""
		}
		m.mu.Unlock()
	}()

	if oldCancel != nil {
		oldCancel()
	}
	if oldClient != nil {
		m.closeRelayCall(func() error { return oldClient.Close(1000, "Switching host") })
	}
	cl, err := relay.Connect(ctx, target.Credential, relay.ClientConnectOptions{
		Timeout: 20 * time.Second,
		OnClose: func(_ int, reason string) {
			m.mu.Lock()
			if m.clientGen == gen {
				m.client = nil
				m.clientHostID = ""
				m.clientRTTMs = 0
				if reason != "" && reason != "Client closed" && reason != "Disconnected" && reason != "Switching host" {
					m.clientErr = reason
				}
			}
			m.mu.Unlock()
		},
		OnError: func(err error) {
			if err != nil {
				m.mu.Lock()
				if m.clientGen == gen {
					m.clientErr = err.Error()
				}
				m.mu.Unlock()
			}
		},
	})
	if err != nil {
		m.mu.Lock()
		if m.clientGen == gen {
			m.clientErr = err.Error()
		}
		m.mu.Unlock()
		return err
	}

	published := false
	defer func() {
		if !published {
			m.closeRelayCall(func() error { return cl.Close(1000, "Disconnected") })
		}
	}()

	cl.OnMessage("kephal.rpc", func(msg relay.E2EEMessage) {
		var rep relayRPCReply
		if json.Unmarshal(msg.Raw, &rep) != nil {
			return
		}
		key := msg.ReplyTo
		if key == "" {
			key = rep.ID
		}
		m.mu.Lock()
		if m.clientGen != gen {
			m.mu.Unlock()
			return
		}
		ch := m.pendingClientR[key]
		delete(m.pendingClientR, key)
		m.mu.Unlock()
		if ch != nil {
			ch <- rep
		}
	})

	var rtt time.Duration
	pingCtx, stopPing := context.WithTimeout(ctx, 8*time.Second)
	pingResult := make(chan time.Duration, 1)
	err = m.relayCall(pingCtx, func() error {
		value, err := cl.Ping(pingCtx)
		pingResult <- value
		return err
	})
	stopPing()
	if err == nil {
		rtt = <-pingResult
	}

	knownHost := false
	if err := m.updateClientFile(ctx, func(st *relayClientStateFile) bool {
		for i := range st.Hosts {
			if st.Hosts[i].ID == hostID {
				st.Hosts[i].LastConnectedAt = time.Now().UTC().Format(time.RFC3339Nano)
				if st.Hosts[i].Credential != nil && cl.HostName != "" {
					st.Hosts[i].Credential.HostName = cl.HostName
				}
				knownHost = true
				return true
			}
		}
		return false
	}); err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.clientGen != gen || !knownHost {
		return domain.ErrConflict
	}
	select {
	case <-cl.Done():
		return errors.New("relay connection closed during setup")
	default:
	}
	m.client = cl
	m.clientHostID = hostID
	m.clientRTTMs = rtt.Milliseconds()
	m.clientErr = ""
	published = true
	return nil
}

func (m *relayManager) detachClient(hostID string) (*relay.KephalRelayClient, context.CancelFunc) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if hostID != "" && m.clientHostID != hostID && m.connectingHostID != hostID {
		return nil, nil
	}
	m.clientGen++
	cl, cancel := m.client, m.clientCancel
	m.client, m.clientCancel = nil, nil
	m.clientHostID, m.connectingHostID = "", ""
	m.clientRTTMs = 0
	m.clientErr = ""
	return cl, cancel
}

func (m *relayManager) clientDisconnect() {
	cl, cancel := m.detachClient("")
	if cancel != nil {
		cancel()
	}
	if cl != nil {
		m.closeRelayCall(func() error { return cl.Close(1000, "Disconnected") })
	}
}

func (m *relayManager) clientRemoveHost(ctx context.Context, hostID string) error {
	if hostID == "" {
		return domain.ErrInvalid
	}
	if err := m.updateClientFile(ctx, func(st *relayClientStateFile) bool {
		prev := len(st.Hosts)
		st.Hosts = slices.DeleteFunc(st.Hosts, func(host savedRemoteHostRecord) bool { return host.ID == hostID })
		return len(st.Hosts) != prev
	}); err != nil {
		return err
	}
	cl, cancel := m.detachClient(hostID)
	if cancel != nil {
		cancel()
	}
	if cl != nil {
		m.closeRelayCall(func() error { return cl.Close(1000, "Removed") })
	}
	return nil
}

func (m *relayManager) clientPing(ctx context.Context) (time.Duration, error) {
	m.mu.Lock()
	cl := m.client
	m.mu.Unlock()
	if cl == nil {
		return 0, fmt.Errorf("%w: not connected to any remote host", domain.ErrConflict)
	}
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	out := make(chan time.Duration, 1)
	if err := m.relayCall(ctx, func() error {
		rtt, err := cl.Ping(ctx)
		out <- rtt
		return err
	}); err != nil {
		return 0, err
	}
	rtt := <-out
	m.mu.Lock()
	if m.client == cl {
		m.clientRTTMs = rtt.Milliseconds()
	}
	m.mu.Unlock()
	return rtt, nil
}

func (m *relayManager) clientCallRPC(ctx context.Context, p RelayClientRPCParams) (json.RawMessage, error) {
	ctx, cancel := context.WithTimeout(ctx, 35*time.Second)
	defer cancel()
	reqID := domain.ID()
	ch := make(chan relayRPCReply, 1)
	m.mu.Lock()
	cl := m.client
	if cl == nil {
		m.mu.Unlock()
		return nil, fmt.Errorf("%w: not connected to any remote host", domain.ErrConflict)
	}
	m.pendingClientR[reqID] = ch
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		delete(m.pendingClientR, reqID)
		m.mu.Unlock()
	}()

	env := relayRPCEnvelope{
		ID:        reqID,
		Method:    strings.TrimSpace(p.Method),
		CommandID: p.CommandID,
		Params:    p.Params,
	}
	if err := m.relayCall(ctx, func() error {
		return cl.SendMessage("kephal.rpc", env, &relay.MessageOptions{ID: reqID})
	}); err != nil {
		return nil, err
	}
	select {
	case rep := <-ch:
		if rep.Error != "" {
			return nil, errors.New(rep.Error)
		}
		return rep.Result, nil
	case <-cl.Done():
		return nil, errors.New("relay connection closed")
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
