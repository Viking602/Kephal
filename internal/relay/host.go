package relay

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"
)

var pairCredAAD = []byte("vortex-pair-cred-v1")

// HostStatus represents the current outbound relay tunnel state of VortexRelayHost.
type HostStatus string

const (
	HostStatusDisconnected HostStatus = "disconnected"
	HostStatusConnecting   HostStatus = "connecting"
	HostStatusConnected    HostStatus = "connected"
)

// ConnectedPeerInfo describes an active authenticated E2EE peer connection.
type ConnectedPeerInfo struct {
	SocketID string `json:"socketId"`
	PeerID   string `json:"peerId"`
	Label    string `json:"label,omitempty"`
	SAS      string `json:"sas"`
}

// HostOptions configures a VortexRelayHost instance.
type HostOptions struct {
	RelayURL          string
	HostName          string
	RegistrationKey   string
	TargetHTTPURL     string
	PeerStore         PeerStore
	StaticConnectCode string
	PingInterval      time.Duration
	AutoReconnect     *bool
	HTTPClient        *http.Client

	OnStatusChange     func(status HostStatus)
	OnPeerConnected    func(peer ConnectedPeerInfo)
	OnPeerDisconnected func(peer ConnectedPeerInfo)
	OnError            func(err error)
}

// HostHTTPRequest represents an incoming E2EE HTTP request on the Host.
type HostHTTPRequest struct {
	Context context.Context
	Method  string
	Path    string
	Headers http.Header
	Body    io.ReadCloser
}

// HostHTTPResponse is returned by a custom HostHTTPHandler.
type HostHTTPResponse struct {
	Status  int
	Headers http.Header
	Body    io.ReadCloser
}

type HostHTTPHandler func(req *HostHTTPRequest, peer ConnectedPeerInfo) (*HostHTTPResponse, error)
type HostMessageHandler func(msg E2EEMessage, peer ConnectedPeerInfo)
type HostStreamHandler func(stream VirtualStream, peer ConnectedPeerInfo)
type HostWebSocketHandler func(ws VirtualWebSocket, peer ConnectedPeerInfo)

// PairingSessionOptions configures a SPAKE2 short-code pairing session.
type PairingSessionOptions struct {
	TTLSeconds int
	Label      string
}

// PairedPeerResult is produced when a device successfully finishes SPAKE2 pairing.
type PairedPeerResult struct {
	Peer       AuthorizedPeer  `json:"peer"`
	Credential *PeerCredential `json:"credential"`
	SAS        string          `json:"sas"`
}

// PairingSessionHandle controls an active one-time pairing session.
type PairingSessionHandle struct {
	PairingCode string
	QRURI       string
	ExpiresAt   time.Time

	ws       *wsConn
	done     chan struct{}
	mu       sync.Mutex
	result   *PairedPeerResult
	err      error
	cancelFn func()
}

func (p *PairingSessionHandle) WaitForPeer(ctx context.Context) (*PairedPeerResult, error) {
	select {
	case <-p.done:
		p.mu.Lock()
		defer p.mu.Unlock()
		return p.result, p.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (p *PairingSessionHandle) Cancel() {
	if p.cancelFn != nil {
		p.cancelFn()
	}
}

func (p *PairingSessionHandle) QRPNG(targetPx int) ([]byte, error) {
	return RenderQRPNG(p.QRURI, targetPx)
}

func (p *PairingSessionHandle) QRDataURL(targetPx int) (string, error) {
	return RenderQRDataURL(p.QRURI, targetPx)
}

func (p *PairingSessionHandle) QRSVG() (string, error) {
	return RenderQRSVG(p.QRURI)
}

func (p *PairingSessionHandle) QRTerminal() (string, error) {
	return RenderQRTerminal(p.QRURI)
}

// DirectInviteResult represents a direct credential or static connect code QR invite.
type DirectInviteResult struct {
	Credential *PeerCredential `json:"credential"`
	Peer       AuthorizedPeer  `json:"peer"`
	QRURI      string          `json:"qrUri"`
}

// VortexRelayHost runs the Host PC reverse-tunnel agent with strict mandatory E2EE.
type VortexRelayHost struct {
	relayURL          string
	hostName          string
	registrationKey   string
	targetHTTPURL     string
	peerStore         PeerStore
	staticConnectCode string
	pingInterval      time.Duration
	autoReconnect     bool
	httpClient        *http.Client

	onStatusChange     func(HostStatus)
	onPeerConnected    func(ConnectedPeerInfo)
	onPeerDisconnected func(ConnectedPeerInfo)
	onError            func(error)

	mu              sync.RWMutex
	status          HostStatus
	identity        *HostTunnelIdentity
	staticPeer      *AuthorizedPeer
	socket          *wsConn
	negotiatedProto int
	stopped         bool
	lifeCtx         context.Context
	lifeCancel      context.CancelFunc

	sessions       map[string]*activePeerSession
	httpHandler    HostHTTPHandler
	wsHandler      HostWebSocketHandler
	msgHandlers    map[string][]HostMessageHandler
	wildMsgHandler []HostMessageHandler
	streamHandlers map[string][]HostStreamHandler
	wildStreamHdlr []HostStreamHandler
}

type peerStage int

const (
	stageAwaitingHello peerStage = iota
	stageAwaitingFinish
	stageReady
)

type activePeerSession struct {
	socketID  string
	host      *VortexRelayHost
	stage     peerStage
	handshake *E2EEHostHandshake
	session   *E2EESession
	info      ConnectedPeerInfo

	sendMu sync.Mutex // serializes Encrypt + outer WS send to preserve strict seq order
	recvMu sync.Mutex // serializes Decrypt + handshake transitions

	mu             sync.Mutex
	httpRequests   map[string]*hostHTTPReqState
	virtualWS      map[string]*hostVirtualWS
	virtualStreams map[string]*hostVirtualStream
}

type hostHTTPReqState struct {
	cancel     context.CancelFunc
	bodyWriter *io.PipeWriter
	bodyClosed bool
}

type hostVirtualWS struct {
	id       string
	path     string
	sess     *activePeerSession
	upstream *wsConn
	closed   atomic.Bool

	mu            sync.Mutex
	msgHandlers   []func([]byte, bool)
	closeHandlers []func(int, string)
	errHandlers   []func(error)
}

func (w *hostVirtualWS) ID() string   { return w.id }
func (w *hostVirtualWS) Path() string { return w.path }

func (w *hostVirtualWS) SendText(text string) error {
	if w.closed.Load() {
		return errors.New("virtual websocket closed")
	}
	return w.sess.sendMux(MuxWSData, map[string]any{"id": w.id, "binary": false}, []byte(text))
}

func (w *hostVirtualWS) SendBinary(data []byte) error {
	if w.closed.Load() {
		return errors.New("virtual websocket closed")
	}
	return w.sess.sendMux(MuxWSData, map[string]any{"id": w.id, "binary": true}, data)
}

func (w *hostVirtualWS) Close(code int, reason string) error {
	if !w.closed.CompareAndSwap(false, true) {
		return nil
	}
	w.sess.mu.Lock()
	delete(w.sess.virtualWS, w.id)
	w.sess.mu.Unlock()
	if w.upstream != nil {
		_ = w.upstream.Close(code, reason)
	}
	return w.sess.sendMux(MuxWSClose, map[string]any{"id": w.id, "code": SanitizeCloseCode(code), "reason": reason}, nil)
}

func (w *hostVirtualWS) OnMessage(fn func([]byte, bool)) {
	w.mu.Lock()
	w.msgHandlers = append(w.msgHandlers, fn)
	w.mu.Unlock()
}

func (w *hostVirtualWS) OnClose(fn func(int, string)) {
	w.mu.Lock()
	w.closeHandlers = append(w.closeHandlers, fn)
	w.mu.Unlock()
}

func (w *hostVirtualWS) OnError(fn func(error)) {
	w.mu.Lock()
	w.errHandlers = append(w.errHandlers, fn)
	w.mu.Unlock()
}

type hostVirtualStream struct {
	id         string
	channel    string
	meta       map[string]any
	sess       *activePeerSession
	pr         *io.PipeReader
	pw         *io.PipeWriter
	localEnded atomic.Bool
	remoteEnd  atomic.Bool
}

func (st *hostVirtualStream) ID() string           { return st.id }
func (st *hostVirtualStream) Channel() string      { return st.channel }
func (st *hostVirtualStream) Meta() map[string]any { return st.meta }
func (st *hostVirtualStream) Read(p []byte) (int, error) {
	return st.pr.Read(p)
}
func (st *hostVirtualStream) Write(p []byte) (int, error) {
	if st.localEnded.Load() {
		return 0, errors.New("stream write half already ended")
	}
	if len(p) == 0 {
		return 0, nil
	}
	const maxChunk = 128 * 1024
	total := 0
	for off := 0; off < len(p); off += maxChunk {
		end := min(off+maxChunk, len(p))
		if err := st.sess.sendMux(MuxStreamData, map[string]any{"id": st.id}, p[off:end]); err != nil {
			return total, err
		}
		total += end - off
	}
	return total, nil
}
func (st *hostVirtualStream) Close() error {
	if !st.localEnded.CompareAndSwap(false, true) {
		return nil
	}
	if st.remoteEnd.Load() {
		st.sess.mu.Lock()
		delete(st.sess.virtualStreams, st.id)
		st.sess.mu.Unlock()
	}
	return st.sess.sendMux(MuxStreamEnd, map[string]any{"id": st.id}, nil)
}
func (st *hostVirtualStream) Abort(message string) error {
	st.localEnded.Store(true)
	st.remoteEnd.Store(true)
	st.sess.mu.Lock()
	delete(st.sess.virtualStreams, st.id)
	st.sess.mu.Unlock()
	if message == "" {
		message = "Stream aborted"
	}
	_ = st.pw.CloseWithError(errors.New(message))
	return st.sess.sendMux(MuxStreamErr, map[string]any{"id": st.id, "message": message}, nil)
}

// NewHost creates a new VortexRelayHost with validated options.
func NewHost(opts HostOptions) (*VortexRelayHost, error) {
	normRelay, err := NormalizeRelayHTTPURL(opts.RelayURL)
	if err != nil {
		return nil, err
	}
	hostName := strings.TrimSpace(opts.HostName)
	if hostName == "" {
		if hn, err := os.Hostname(); err == nil && strings.TrimSpace(hn) != "" {
			hostName = strings.TrimSpace(hn)
		} else {
			hostName = "Vortex Host"
		}
	}
	store := opts.PeerStore
	if store == nil {
		store = NewMemoryPeerStore()
	}
	pingInterval := opts.PingInterval
	if pingInterval <= 0 {
		pingInterval = 25 * time.Second
	}
	autoReconnect := true
	if opts.AutoReconnect != nil {
		autoReconnect = *opts.AutoReconnect
	}
	httpClient := opts.HTTPClient
	if httpClient == nil {
		httpClient = &http.Client{
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
	}
	return &VortexRelayHost{
		relayURL:           normRelay,
		hostName:           hostName,
		registrationKey:    strings.TrimSpace(opts.RegistrationKey),
		targetHTTPURL:      strings.TrimRight(strings.TrimSpace(opts.TargetHTTPURL), "/"),
		peerStore:          store,
		staticConnectCode:  strings.TrimSpace(opts.StaticConnectCode),
		pingInterval:       pingInterval,
		autoReconnect:      autoReconnect,
		httpClient:         httpClient,
		onStatusChange:     opts.OnStatusChange,
		onPeerConnected:    opts.OnPeerConnected,
		onPeerDisconnected: opts.OnPeerDisconnected,
		onError:            opts.OnError,
		status:             HostStatusDisconnected,
		sessions:           make(map[string]*activePeerSession),
		msgHandlers:        make(map[string][]HostMessageHandler),
		streamHandlers:     make(map[string][]HostStreamHandler),
	}, nil
}

func (h *VortexRelayHost) RelayURL() string { return h.relayURL }
func (h *VortexRelayHost) HostName() string { return h.hostName }

func (h *VortexRelayHost) Status() HostStatus {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.status
}

func (h *VortexRelayHost) TunnelIdentity() *HostTunnelIdentity {
	h.mu.RLock()
	defer h.mu.RUnlock()
	if h.identity == nil {
		return nil
	}
	cp := *h.identity
	return &cp
}

func (h *VortexRelayHost) ConnectedPeers() []ConnectedPeerInfo {
	h.mu.RLock()
	defer h.mu.RUnlock()
	out := make([]ConnectedPeerInfo, 0, len(h.sessions))
	for _, s := range h.sessions {
		s.mu.Lock()
		if s.stage == stageReady {
			out = append(out, s.info)
		}
		s.mu.Unlock()
	}
	return out
}

func (h *VortexRelayHost) OnHTTP(fn HostHTTPHandler) {
	h.mu.Lock()
	h.httpHandler = fn
	h.mu.Unlock()
}

func (h *VortexRelayHost) OnWebSocket(fn HostWebSocketHandler) {
	h.mu.Lock()
	h.wsHandler = fn
	h.mu.Unlock()
}

func (h *VortexRelayHost) OnMessage(channel string, fn HostMessageHandler) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if channel == "*" {
		h.wildMsgHandler = append(h.wildMsgHandler, fn)
		return
	}
	h.msgHandlers[channel] = append(h.msgHandlers[channel], fn)
}

func (h *VortexRelayHost) OnStream(channel string, fn HostStreamHandler) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if channel == "*" {
		h.wildStreamHdlr = append(h.wildStreamHdlr, fn)
		return
	}
	h.streamHandlers[channel] = append(h.streamHandlers[channel], fn)
}

func (h *VortexRelayHost) SendMessage(peerIDOrSocketID, channel string, payload any, opts *MessageOptions) error {
	sess := h.findReadySession(peerIDOrSocketID)
	if sess == nil {
		return fmt.Errorf("peer %s is not connected", peerIDOrSocketID)
	}
	return sess.sendMessage(channel, payload, opts)
}

func (h *VortexRelayHost) BroadcastMessage(channel string, payload any) error {
	h.mu.RLock()
	var targets []*activePeerSession
	for _, s := range h.sessions {
		s.mu.Lock()
		ready := s.stage == stageReady
		s.mu.Unlock()
		if ready {
			targets = append(targets, s)
		}
	}
	h.mu.RUnlock()
	var firstErr error
	for _, s := range targets {
		if err := s.sendMessage(channel, payload, nil); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func (h *VortexRelayHost) ListPeers() ([]AuthorizedPeer, error) {
	stored, err := h.peerStore.ListPeers()
	if err != nil {
		return nil, err
	}
	h.mu.RLock()
	sp := h.staticPeer
	h.mu.RUnlock()
	if sp != nil {
		return append([]AuthorizedPeer{*sp}, stored...), nil
	}
	return stored, nil
}

func (h *VortexRelayHost) RevokePeer(peerID string) (bool, error) {
	deleted, err := h.peerStore.DeletePeer(peerID)
	if err != nil {
		return false, err
	}
	h.mu.RLock()
	var victimIDs []string
	for sid, s := range h.sessions {
		s.mu.Lock()
		match := s.info.PeerID == peerID
		s.mu.Unlock()
		if match {
			victimIDs = append(victimIDs, sid)
		}
	}
	h.mu.RUnlock()
	for _, sid := range victimIDs {
		h.sendRelayJSON(map[string]any{"t": "wclose", "id": sid, "code": 4401, "reason": "Peer revoked"})
		h.cleanupSession(sid)
	}
	return deleted, nil
}

// Start initializes identity, connects outbound to the relay, registers the tunnel,
// and launches the read/keepalive/reconnect loop.
func (h *VortexRelayHost) Start(ctx context.Context) error {
	h.mu.Lock()
	h.stopped = false
	if h.lifeCancel != nil {
		h.lifeCancel()
	}
	h.lifeCtx, h.lifeCancel = context.WithCancel(context.Background())
	h.mu.Unlock()

	if h.staticConnectCode != "" {
		cred, tokenHash, err := DeriveStaticCredential(h.relayURL, h.staticConnectCode, h.hostName)
		if err != nil {
			return err
		}
		h.mu.Lock()
		h.identity = &HostTunnelIdentity{
			Version:         1,
			RoutingToken:    cred.RoutingToken,
			TokenHash:       tokenHash,
			HostFingerprint: cred.HostFingerprint,
		}
		h.staticPeer = &AuthorizedPeer{
			PeerID:     cred.PeerID,
			PeerSecret: cred.PeerSecret,
			Label:      "Static Connect Code",
			Mode:       "static",
			CreatedAt:  cred.CreatedAt,
		}
		h.mu.Unlock()
	} else {
		existing, err := h.peerStore.GetIdentity()
		if err != nil {
			return err
		}
		if existing == nil {
			existing, err = GenerateHostTunnelIdentity("")
			if err != nil {
				return err
			}
			if err := h.peerStore.SaveIdentity(existing); err != nil {
				return err
			}
		}
		h.mu.Lock()
		h.identity = existing
		h.mu.Unlock()
	}

	return h.connectOnce(ctx)
}

// Stop shuts down the relay tunnel, active peer sessions, and auto-reconnect loop.
func (h *VortexRelayHost) Stop() error {
	h.mu.Lock()
	h.stopped = true
	cancel := h.lifeCancel
	ws := h.socket
	h.socket = nil
	var sids []string
	for sid := range h.sessions {
		sids = append(sids, sid)
	}
	h.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	for _, sid := range sids {
		h.cleanupSession(sid)
	}
	if ws != nil {
		_ = ws.Close(1000, "Host stopping")
	}
	h.setStatus(HostStatusDisconnected)
	return nil
}

// CreateDirectInvite issues a direct per-peer credential (or static connect code) QR invite.
func (h *VortexRelayHost) CreateDirectInvite(label string) (*DirectInviteResult, error) {
	id := h.TunnelIdentity()
	if id == nil {
		return nil, errors.New("call Start() before creating an invite")
	}
	h.mu.RLock()
	staticCode := h.staticConnectCode
	staticPeer := h.staticPeer
	h.mu.RUnlock()
	if staticCode != "" && staticPeer != nil {
		cred, _, err := DeriveStaticCredential(h.relayURL, staticCode, h.hostName)
		if err != nil {
			return nil, err
		}
		qrURI, err := BuildConnectQRURI(h.relayURL, staticCode, h.hostName)
		if err != nil {
			return nil, err
		}
		return &DirectInviteResult{Credential: cred, Peer: *staticPeer, QRURI: qrURI}, nil
	}
	cred, err := CreatePeerCredential(h.relayURL, id.RoutingToken, h.hostName, id.HostFingerprint)
	if err != nil {
		return nil, err
	}
	lbl := strings.TrimSpace(label)
	if lbl == "" {
		lbl = "Direct QR Peer"
	}
	peer := AuthorizedPeer{
		PeerID:     cred.PeerID,
		PeerSecret: cred.PeerSecret,
		Label:      lbl,
		Mode:       "paired",
		CreatedAt:  cred.CreatedAt,
	}
	if err := h.peerStore.SavePeer(peer); err != nil {
		return nil, err
	}
	qrURI, err := BuildDirectCredentialQRURI(cred)
	if err != nil {
		return nil, err
	}
	return &DirectInviteResult{Credential: cred, Peer: peer, QRURI: qrURI}, nil
}

// CreatePairingSession opens a short-lived SPAKE2 pairing slot on the relay and returns
// the short code + QR URI handle for onboarding a new mobile device or peer PC.
func (h *VortexRelayHost) CreatePairingSession(ctx context.Context, opts PairingSessionOptions) (*PairingSessionHandle, error) {
	id := h.TunnelIdentity()
	if id == nil {
		return nil, errors.New("call Start() before creating a pairing session")
	}
	ttl := opts.TTLSeconds
	if ttl <= 0 {
		ttl = 300
	}
	code, err := GeneratePairingCode(2, 4)
	if err != nil {
		return nil, err
	}
	normalized, err := NormalizePairingCode(code)
	if err != nil {
		return nil, err
	}
	slot, err := DerivePairingSlot(code)
	if err != nil {
		return nil, err
	}
	qrURI, err := BuildPairQRURI(h.relayURL, code, h.hostName)
	if err != nil {
		return nil, err
	}
	wsPath := fmt.Sprintf("/pair/ws?slot=%s&role=host&ttl=%s", url.QueryEscape(slot), strconv.Itoa(ttl))
	wsURL, err := ToRelayWSURL(h.relayURL, wsPath)
	if err != nil {
		return nil, err
	}
	headers := map[string]string{}
	if h.registrationKey != "" {
		headers["x-vortex-relay-key"] = h.registrationKey
	}
	ws, err := dialWS(ctx, wsURL, wsDialOptions{Headers: headers, Timeout: 15 * time.Second})
	if err != nil {
		return nil, err
	}

	readyCh := make(chan time.Time, 1)
	readyErrCh := make(chan error, 1)
	handle := &PairingSessionHandle{
		PairingCode: code,
		QRURI:       qrURI,
		ws:          ws,
		done:        make(chan struct{}),
	}
	var finishOnce sync.Once
	var pairedDone atomic.Bool
	settle := func(res *PairedPeerResult, serr error) {
		finishOnce.Do(func() {
			handle.mu.Lock()
			handle.result = res
			handle.err = serr
			handle.mu.Unlock()
			close(handle.done)
		})
	}
	handle.cancelFn = func() {
		if pairedDone.Load() {
			return
		}
		settle(nil, errors.New("pairing cancelled"))
		_ = ws.Close(1000, "Cancelled")
	}

	// Keep the pairing WebSocket and Cloudflare Durable Object awake for the
	// full pairing TTL (avoiding idle NAT/edge drops and DO hibernation).
	pingStop := make(chan struct{})
	go func() {
		ticker := time.NewTicker(25 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-pingStop:
				return
			case <-ws.Done():
				return
			case <-ticker.C:
				if pairedDone.Load() {
					return
				}
				_ = ws.SendText(`{"t":"ping"}`)
			}
		}
	}()

	go func() {
		var timerMu sync.Mutex
		var doneTimer, closeTimer *time.Timer
		exiting := false
		defer func() {
			close(pingStop)
			timerMu.Lock()
			exiting = true
			if doneTimer != nil {
				doneTimer.Stop()
			}
			if closeTimer != nil {
				closeTimer.Stop()
			}
			timerMu.Unlock()
			closeCode, closeReason, _ := ws.CloseInfo()
			settle(nil, fmt.Errorf("pairing socket closed (%d): %s", closeCode, closeReason))
			_ = ws.Close(1000, "Done")
		}()
		readySent := false
		var activeSpake *Spake2Session
		var sentPairDone atomic.Bool
		finalizeSlot := func() {
			if !sentPairDone.CompareAndSwap(false, true) {
				return
			}
			_ = ws.SendText(`{"t":"pair_done"}`)
			// Let the relay server close both sides with 1000 Paired instead of
			// racing a host-initiated Close (which triggers 1001 Host closed pairing
			// on Cloudflare PairingDO). Fall back after 3s if the server stays open.
			timerMu.Lock()
			if !exiting {
				closeTimer = time.AfterFunc(3*time.Second, func() {
					_ = ws.Close(1000, "Paired")
				})
			}
			timerMu.Unlock()
		}
		for {
			msg, rerr := ws.ReadMessage()
			if rerr != nil {
				if !readySent {
					select {
					case readyErrCh <- rerr:
					default:
					}
				}
				return
			}
			if msg.isBinary {
				continue
			}
			var frame map[string]any
			if json.Unmarshal(msg.data, &frame) != nil {
				continue
			}
			t := headerString(frame, "t")
			if pairedDone.Load() {
				// Client closed after decrypting step 3 -> safe to burn the slot now.
				if t == "pair_peer_left" {
					finalizeSlot()
				}
				continue
			}
			switch t {
			case "pair_ready":
				if !readySent {
					readySent = true
					expMs := int64(headerFloat64(frame, "expiresAt"))
					exp := time.Now().Add(time.Duration(ttl) * time.Second)
					if expMs > 0 {
						exp = time.UnixMilli(expMs)
					}
					readyCh <- exp
				}
			case "pair_peer_joined":
				sp, serr := NewSpake2Session(Spake2RoleHost, normalized)
				if serr != nil {
					continue
				}
				activeSpake = sp
				b, _ := json.Marshal(map[string]any{
					"t": "pair_msg",
					"payload": map[string]any{
						"step":     1,
						"share":    B64URLEncode(sp.PublicShare),
						"hostName": h.hostName,
					},
				})
				_ = ws.SendText(string(b))
			case "pair_msg":
				if activeSpake == nil {
					continue
				}
				payload, _ := frame["payload"].(map[string]any)
				if payload == nil || headerInt(payload, "step", 0) != 2 {
					continue
				}
				sp := activeSpake
				activeSpake = nil

				sendAuthErr := func(errMsg string) {
					b, _ := json.Marshal(map[string]any{"t": "pair_error", "code": "AUTH_FAILED", "message": errMsg})
					_ = ws.SendText(string(b))
				}

				peerShare, derr := B64URLDecode(headerString(payload, "share"))
				if derr != nil {
					sendAuthErr("invalid peer share")
					continue
				}
				clientConfirm, derr := B64URLDecode(headerString(payload, "clientConfirm"))
				if derr != nil {
					sendAuthErr("invalid client confirmation")
					continue
				}
				res, ferr := sp.Finish(peerShare)
				if ferr != nil {
					sendAuthErr(ferr.Error())
					continue
				}
				if !VerifySpake2Confirmation(res.ClientConfirm, clientConfirm) {
					sendAuthErr("Pairing code verification failed")
					continue
				}
				deviceName := strings.TrimSpace(headerString(payload, "deviceName"))
				if len(deviceName) > 64 {
					deviceName = deviceName[:64]
				}
				label := strings.TrimSpace(opts.Label)
				if label == "" {
					label = deviceName
				}
				if label == "" {
					label = "Paired Device"
				}
				cred, cerr := CreatePeerCredential(h.relayURL, id.RoutingToken, h.hostName, id.HostFingerprint)
				if cerr != nil {
					sendAuthErr(cerr.Error())
					continue
				}
				peer := AuthorizedPeer{
					PeerID:     cred.PeerID,
					PeerSecret: cred.PeerSecret,
					Label:      label,
					Mode:       "paired",
					CreatedAt:  cred.CreatedAt,
				}
				if serr := h.peerStore.SavePeer(peer); serr != nil {
					sendAuthErr(serr.Error())
					continue
				}
				credJSON, _ := json.Marshal(cred)
				nonce, _ := randomBytes(12)
				ct, eerr := aesGCMEncrypt(res.SessionKey, nonce, credJSON, pairCredAAD)
				if eerr != nil {
					sendAuthErr(eerr.Error())
					continue
				}
				step3, _ := json.Marshal(map[string]any{
					"t": "pair_msg",
					"payload": map[string]any{
						"step":        3,
						"hostConfirm": B64URLEncode(res.HostConfirm),
						"nonce":       B64URLEncode(nonce),
						"ciphertext":  B64URLEncode(ct),
					},
				})
				_ = ws.SendText(string(step3))
				pairedDone.Store(true)
				settle(&PairedPeerResult{Peer: peer, Credential: cred, SAS: res.SAS}, nil)
				// Wait for the client to receive & decrypt step 3 (sending pair_peer_left
				// upon closing) before burning the slot with pair_done, with a fallback timer.
				timerMu.Lock()
				if !exiting {
					doneTimer = time.AfterFunc(2*time.Second, finalizeSlot)
				}
				timerMu.Unlock()
			case "pair_error":
				codeStr := headerString(frame, "code")
				msgStr := headerString(frame, "message")
				switch codeStr {
				case "EXPIRED", "MAX_ATTEMPTS", "CONFLICT", "TOO_MANY_MESSAGES":
					err := fmt.Errorf("%s: %s", codeStr, msgStr)
					if !readySent {
						select {
						case readyErrCh <- err:
						default:
						}
					}
					settle(nil, err)
					return
				}
			}
		}
	}()

	select {
	case exp := <-readyCh:
		handle.ExpiresAt = exp
		return handle, nil
	case err := <-readyErrCh:
		_ = ws.Close(1000, "Failed")
		return nil, err
	case <-ctx.Done():
		_ = ws.Close(1000, "Cancelled")
		return nil, ctx.Err()
	}
}

func (h *VortexRelayHost) setStatus(st HostStatus) {
	h.mu.Lock()
	changed := h.status != st
	h.status = st
	cb := h.onStatusChange
	h.mu.Unlock()
	if changed && cb != nil {
		cb(st)
	}
}

func (h *VortexRelayHost) emitError(err error) {
	if err == nil {
		return
	}
	h.mu.RLock()
	cb := h.onError
	h.mu.RUnlock()
	if cb != nil {
		cb(err)
	}
}

func (h *VortexRelayHost) connectOnce(ctx context.Context) error {
	h.setStatus(HostStatusConnecting)
	id := h.TunnelIdentity()
	if id == nil {
		return errors.New("missing host tunnel identity")
	}
	wsURL, err := ToRelayWSURL(h.relayURL, "/agent?th="+url.QueryEscape(id.TokenHash))
	if err != nil {
		h.setStatus(HostStatusDisconnected)
		return err
	}
	ws, err := dialWS(ctx, wsURL, wsDialOptions{Timeout: 15 * time.Second})
	if err != nil {
		h.setStatus(HostStatusDisconnected)
		return err
	}
	regFrame := map[string]any{
		"t":         "register",
		"tokenHash": id.TokenHash,
		"name":      h.hostName,
		"ver":       Version,
		"proto":     Protocol,
	}
	if h.registrationKey != "" {
		regFrame["key"] = h.registrationKey
	}
	regBytes, _ := json.Marshal(regFrame)
	if err := ws.SendText(string(regBytes)); err != nil {
		_ = ws.Close(1000, "Register failed")
		h.setStatus(HostStatusDisconnected)
		return err
	}

	// Wait for registered frame before returning from connectOnce.
	regDeadline := time.Now().Add(15 * time.Second)
	if d, ok := ctx.Deadline(); ok && d.Before(regDeadline) {
		regDeadline = d
	}
	_ = ws.conn.SetReadDeadline(regDeadline)
	for {
		msg, rerr := ws.ReadMessage()
		if rerr != nil {
			_ = ws.Close(1000, "Register closed")
			h.setStatus(HostStatusDisconnected)
			return fmt.Errorf("relay closed during registration: %w", rerr)
		}
		if msg.isBinary {
			continue
		}
		var frame map[string]any
		if json.Unmarshal(msg.data, &frame) != nil {
			continue
		}
		t := headerString(frame, "t")
		if t == "registered" {
			_ = ws.conn.SetReadDeadline(time.Time{})
			proto := headerInt(frame, "proto", 1)
			h.mu.Lock()
			h.socket = ws
			h.negotiatedProto = proto
			h.mu.Unlock()
			h.setStatus(HostStatusConnected)
			go h.serveSocket(ws)
			return nil
		}
		if t == "error" {
			errMsg := headerString(frame, "message")
			if errMsg == "" {
				errMsg = "relay registration failed"
			}
			_ = ws.Close(4003, errMsg)
			h.setStatus(HostStatusDisconnected)
			return errors.New(errMsg)
		}
	}
}

func (h *VortexRelayHost) serveSocket(ws *wsConn) {
	pingDone := make(chan struct{})
	go func() {
		ticker := time.NewTicker(h.pingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				if err := ws.SendText(`{"t":"ping"}`); err != nil {
					return
				}
			case <-pingDone:
				return
			case <-ws.Done():
				return
			}
		}
	}()

	for {
		msg, err := ws.ReadMessage()
		if err != nil {
			break
		}
		if msg.isBinary {
			h.onRelayBinary(msg.data)
		} else {
			var frame map[string]any
			if json.Unmarshal(msg.data, &frame) == nil {
				h.onRelayJSON(frame)
			}
		}
	}
	close(pingDone)

	closeCode, _, _ := ws.CloseInfo()

	h.mu.Lock()
	var sids []string
	for sid := range h.sessions {
		sids = append(sids, sid)
	}
	if h.socket == ws {
		h.socket = nil
	}
	stopped := h.stopped
	lifeCtx := h.lifeCtx
	h.mu.Unlock()

	for _, sid := range sids {
		h.cleanupSession(sid)
	}
	h.setStatus(HostStatusDisconnected)

	if !stopped && h.autoReconnect && closeCode != 4000 && closeCode != 4002 && closeCode != 4003 && closeCode != 4401 {
		go h.reconnectLoop(lifeCtx)
	}
}

func (h *VortexRelayHost) reconnectLoop(lifeCtx context.Context) {
	attempt := 0
	for {
		h.mu.RLock()
		stopped := h.stopped
		h.mu.RUnlock()
		if stopped || (lifeCtx != nil && lifeCtx.Err() != nil) {
			return
		}
		shift := min(attempt, 5)
		delay := min(30*time.Second, time.Second<<shift) + time.Duration(rand.IntN(500))*time.Millisecond
		attempt++

		timer := time.NewTimer(delay)
		select {
		case <-timer.C:
		case <-lifeCtx.Done():
			timer.Stop()
			return
		}
		connCtx, cancel := context.WithTimeout(lifeCtx, 20*time.Second)
		err := h.connectOnce(connCtx)
		cancel()
		if err == nil {
			return
		}
		h.emitError(err)
	}
}

func (h *VortexRelayHost) sendRelayJSON(frame any) {
	h.mu.RLock()
	ws := h.socket
	h.mu.RUnlock()
	if ws == nil {
		return
	}
	b, err := json.Marshal(frame)
	if err != nil {
		return
	}
	_ = ws.SendText(string(b))
}

func (h *VortexRelayHost) sendPeerWSFrame(socketID string, data []byte, isBinary bool) error {
	h.mu.RLock()
	ws := h.socket
	proto := h.negotiatedProto
	h.mu.RUnlock()
	if ws == nil {
		return errors.New("relay socket disconnected")
	}
	if proto >= 2 {
		kind := BinWText
		if isBinary {
			kind = BinWBin
		}
		pkt, err := EncodeBinary(kind, socketID, data)
		if err != nil {
			return err
		}
		return ws.SendBinary(pkt)
	}
	if isBinary {
		b, _ := json.Marshal(map[string]any{"t": "wmsg", "id": socketID, "b": base64.StdEncoding.EncodeToString(data)})
		return ws.SendText(string(b))
	}
	b, _ := json.Marshal(map[string]any{"t": "wmsg", "id": socketID, "s": string(data)})
	return ws.SendText(string(b))
}

func (h *VortexRelayHost) onRelayBinary(raw []byte) {
	kind, id, payload, ok := DecodeBinary(raw)
	if !ok {
		return
	}
	switch kind {
	case BinWBin:
		h.onPeerRawMessage(id, payload, true)
	case BinWText:
		h.onPeerRawMessage(id, payload, false)
	}
}

func (h *VortexRelayHost) onRelayJSON(frame map[string]any) {
	t := headerString(frame, "t")
	id := headerString(frame, "id")
	switch t {
	case "pong", "ack":
		return
	case "hreq":
		// STRICT E2EE: Refuse every plaintext HTTP request sent through the relay.
		body := []byte(`{"error":"End-to-end encryption required"}`)
		h.sendRelayJSON(map[string]any{
			"t":       "hres",
			"id":      id,
			"status":  403,
			"headers": map[string]string{"content-type": "application/json; charset=utf-8"},
		})
		h.mu.RLock()
		ws := h.socket
		proto := h.negotiatedProto
		h.mu.RUnlock()
		if proto >= 2 && ws != nil {
			if pkt, err := EncodeBinary(BinHChunk, id, body); err == nil {
				_ = ws.SendBinary(pkt)
			}
		} else {
			h.sendRelayJSON(map[string]any{"t": "hchunk", "id": id, "b": base64.StdEncoding.EncodeToString(body)})
		}
		h.sendRelayJSON(map[string]any{"t": "hend", "id": id})
	case "wopen":
		rawPath := headerString(frame, "path")
		cleanPath := strings.SplitN(rawPath, "?", 2)[0]
		if cleanPath != E2EEWSPath {
			h.sendRelayJSON(map[string]any{"t": "werr", "id": id, "message": "End-to-end encryption required"})
			return
		}
		sess := &activePeerSession{
			socketID:       id,
			host:           h,
			stage:          stageAwaitingHello,
			httpRequests:   make(map[string]*hostHTTPReqState),
			virtualWS:      make(map[string]*hostVirtualWS),
			virtualStreams: make(map[string]*hostVirtualStream),
		}
		h.mu.Lock()
		h.sessions[id] = sess
		h.mu.Unlock()
		h.sendRelayJSON(map[string]any{"t": "wopened", "id": id})
	case "wmsg":
		if b64, ok := frame["b"].(string); ok {
			if decoded, err := base64.StdEncoding.DecodeString(b64); err == nil {
				h.onPeerRawMessage(id, decoded, true)
			}
		} else if s, ok := frame["s"].(string); ok {
			h.onPeerRawMessage(id, []byte(s), false)
		}
	case "wclose":
		h.cleanupSession(id)
	}
}

func (h *VortexRelayHost) onPeerRawMessage(socketID string, data []byte, isBinary bool) {
	h.mu.RLock()
	sess := h.sessions[socketID]
	h.mu.RUnlock()
	if sess == nil {
		return
	}
	sess.recvMu.Lock()
	err := h.processPeerMessage(sess, data, isBinary)
	sess.recvMu.Unlock()
	if err != nil {
		errJSON, _ := json.Marshal(map[string]any{"v": 1, "t": "e2ee_error", "code": "E2EE_ERROR", "message": err.Error()})
		_ = h.sendPeerWSFrame(socketID, errJSON, false)
		reason := err.Error()
		if len(reason) > 120 {
			reason = reason[:120]
		}
		h.sendRelayJSON(map[string]any{"t": "wclose", "id": socketID, "code": 4401, "reason": reason})
		h.cleanupSession(socketID)
	}
}

func (h *VortexRelayHost) processPeerMessage(sess *activePeerSession, data []byte, isBinary bool) error {
	switch sess.stage {
	case stageAwaitingHello:
		if isBinary {
			return errors.New("expected JSON E2EE ClientHello")
		}
		var hello E2EEClientHello
		if err := json.Unmarshal(data, &hello); err != nil {
			return err
		}
		hs, err := RespondE2EEHostHandshake(hello, func(peerID string) (*PeerAuthLookupResult, error) {
			h.mu.RLock()
			sp := h.staticPeer
			h.mu.RUnlock()
			var peer *AuthorizedPeer
			if sp != nil && sp.PeerID == peerID {
				peer = sp
			} else {
				var lerr error
				peer, lerr = h.peerStore.GetPeer(peerID)
				if lerr != nil {
					return nil, lerr
				}
			}
			if peer == nil {
				return nil, nil
			}
			sec, derr := B64URLDecode(peer.PeerSecret)
			if derr != nil {
				return nil, derr
			}
			return &PeerAuthLookupResult{PeerID: peer.PeerID, PeerSecret: sec, Label: peer.Label}, nil
		}, h.hostName)
		if err != nil {
			return err
		}
		sess.mu.Lock()
		sess.handshake = hs
		sess.stage = stageAwaitingFinish
		sess.mu.Unlock()
		ackBytes, _ := json.Marshal(hs.ServerHello)
		return h.sendPeerWSFrame(sess.socketID, ackBytes, false)

	case stageAwaitingFinish:
		if isBinary {
			return errors.New("expected JSON E2EE ClientFinish")
		}
		var finish E2EEClientFinish
		if err := json.Unmarshal(data, &finish); err != nil {
			return err
		}
		if sess.handshake == nil {
			return errors.New("missing handshake state")
		}
		e2eeSess, err := sess.handshake.VerifyFinish(finish)
		if err != nil {
			return err
		}
		info := ConnectedPeerInfo{
			SocketID: sess.socketID,
			PeerID:   sess.handshake.PeerID,
			Label:    sess.handshake.PeerLabel,
			SAS:      e2eeSess.SAS,
		}
		sess.mu.Lock()
		sess.session = e2eeSess
		sess.info = info
		sess.stage = stageReady
		sess.handshake = nil
		sess.mu.Unlock()

		go func(pid string) {
			if p, err := h.peerStore.GetPeer(pid); err == nil && p != nil {
				p.LastSeenAt = time.Now().UTC().Format(time.RFC3339Nano)
				_ = h.peerStore.SavePeer(*p)
			}
		}(info.PeerID)

		h.mu.RLock()
		cb := h.onPeerConnected
		h.mu.RUnlock()
		if cb != nil {
			go cb(info)
		}
		return nil

	default:
		if !isBinary {
			return errors.New("plaintext frame rejected on established E2EE session")
		}
		if sess.session == nil {
			return errors.New("missing E2EE session")
		}
		pt, err := sess.session.Decrypt(data)
		if err != nil {
			return err
		}
		frame, err := DecodeMuxFrame(pt)
		if err != nil {
			return err
		}
		h.dispatchMuxFrame(sess, frame)
		return nil
	}
}

func (sess *activePeerSession) sendMux(typ byte, header any, payload []byte) error {
	if sess.session == nil {
		return errors.New("E2EE session not ready")
	}
	pt, err := EncodeMuxFrame(typ, header, payload)
	if err != nil {
		return err
	}
	sess.sendMu.Lock()
	defer sess.sendMu.Unlock()
	sess.host.mu.RLock()
	active := sess.host.sessions[sess.socketID] == sess
	sess.host.mu.RUnlock()
	if !active {
		return errors.New("peer session closed")
	}
	rec, err := sess.session.Encrypt(pt)
	if err != nil {
		return err
	}
	return sess.host.sendPeerWSFrame(sess.socketID, rec, true)
}

func (sess *activePeerSession) sendMessage(channel string, payload any, opts *MessageOptions) error {
	ct, body, err := encodeMessagePayload(payload)
	if err != nil {
		return err
	}
	hdr := map[string]any{"channel": channel, "contentType": ct}
	if opts != nil {
		if opts.ID != "" {
			hdr["id"] = opts.ID
		}
		if opts.ReplyTo != "" {
			hdr["replyTo"] = opts.ReplyTo
		}
	}
	return sess.sendMux(MuxMsg, hdr, body)
}

func encodeMessagePayload(payload any) (contentType string, body []byte, err error) {
	switch v := payload.(type) {
	case []byte:
		return "binary", v, nil
	case string:
		return "text", []byte(v), nil
	default:
		b, merr := json.Marshal(v)
		if merr != nil {
			return "", nil, merr
		}
		return "json", b, nil
	}
}

func (h *VortexRelayHost) dispatchMuxFrame(sess *activePeerSession, frame MuxFrame) {
	peer := sess.info
	hdr := frame.Header
	id := headerString(hdr, "id")

	switch frame.Type {
	case MuxPing:
		_ = sess.sendMux(MuxPong, map[string]any{"ts": hdr["ts"]}, nil)

	case MuxMsg:
		channel := headerString(hdr, "channel")
		if channel == "" {
			channel = "default"
		}
		ct := headerString(hdr, "contentType")
		if ct == "" {
			ct = "binary"
		}
		var data any = frame.Payload
		switch ct {
		case "text":
			data = string(frame.Payload)
		case "json":
			var parsed any
			if json.Unmarshal(frame.Payload, &parsed) == nil {
				data = parsed
			}
		}
		msg := E2EEMessage{
			Channel:     channel,
			ContentType: ct,
			Data:        data,
			Raw:         frame.Payload,
			ID:          headerString(hdr, "id"),
			ReplyTo:     headerString(hdr, "replyTo"),
		}
		h.mu.RLock()
		handlers := append([]HostMessageHandler(nil), h.msgHandlers[channel]...)
		wild := append([]HostMessageHandler(nil), h.wildMsgHandler...)
		h.mu.RUnlock()
		for _, fn := range handlers {
			go fn(msg, peer)
		}
		for _, fn := range wild {
			go fn(msg, peer)
		}

	case MuxHTTPReqHead:
		method := headerString(hdr, "method")
		if method == "" {
			method = http.MethodGet
		}
		reqPath := headerString(hdr, "path")
		if reqPath == "" {
			reqPath = "/"
		}
		headers := make(http.Header)
		for k, v := range headerStringMap(hdr, "headers") {
			headers.Set(k, v)
		}
		hasBody := headerBool(hdr, "hasBody")
		reqCtx, reqCancel := context.WithCancel(context.Background())
		var bodyReader io.ReadCloser
		var bodyWriter *io.PipeWriter
		if hasBody {
			pr, pw := io.Pipe()
			bodyReader = pr
			bodyWriter = pw
			if len(frame.Payload) > 0 {
				initial := append([]byte(nil), frame.Payload...)
				go func() {
					_, _ = pw.Write(initial)
				}()
			}
		}
		sess.mu.Lock()
		sess.httpRequests[id] = &hostHTTPReqState{
			cancel:     reqCancel,
			bodyWriter: bodyWriter,
			bodyClosed: !hasBody,
		}
		sess.mu.Unlock()
		go h.executeInnerHTTP(sess, id, &HostHTTPRequest{
			Context: reqCtx,
			Method:  method,
			Path:    reqPath,
			Headers: headers,
			Body:    bodyReader,
		})

	case MuxHTTPReqBody:
		sess.mu.Lock()
		req := sess.httpRequests[id]
		sess.mu.Unlock()
		if req != nil && req.bodyWriter != nil && !req.bodyClosed && len(frame.Payload) > 0 {
			_, _ = req.bodyWriter.Write(frame.Payload)
		}

	case MuxHTTPReqEnd:
		sess.mu.Lock()
		req := sess.httpRequests[id]
		if req != nil && req.bodyWriter != nil && !req.bodyClosed {
			req.bodyClosed = true
			_ = req.bodyWriter.Close()
		}
		sess.mu.Unlock()

	case MuxHTTPCancel:
		sess.mu.Lock()
		req := sess.httpRequests[id]
		delete(sess.httpRequests, id)
		if req != nil {
			req.cancel()
			if req.bodyWriter != nil && !req.bodyClosed {
				req.bodyClosed = true
				_ = req.bodyWriter.CloseWithError(context.Canceled)
			}
		}
		sess.mu.Unlock()

	case MuxWSOpen:
		reqPath := headerString(hdr, "path")
		if reqPath == "" {
			reqPath = "/"
		}
		protocols := headerStringSlice(hdr, "protocols")
		go h.openInnerWebSocket(sess, id, reqPath, protocols)

	case MuxWSData:
		sess.mu.Lock()
		vws := sess.virtualWS[id]
		sess.mu.Unlock()
		if vws == nil || vws.closed.Load() {
			return
		}
		isBin := headerBool(hdr, "binary")
		if vws.upstream != nil {
			if isBin {
				_ = vws.upstream.SendBinary(frame.Payload)
			} else {
				_ = vws.upstream.SendText(string(frame.Payload))
			}
			return
		}
		vws.mu.Lock()
		handlers := append(([]func([]byte, bool))(nil), vws.msgHandlers...)
		vws.mu.Unlock()
		for _, fn := range handlers {
			fn(frame.Payload, isBin)
		}

	case MuxWSClose:
		sess.mu.Lock()
		vws := sess.virtualWS[id]
		delete(sess.virtualWS, id)
		sess.mu.Unlock()
		if vws == nil {
			return
		}
		vws.closed.Store(true)
		code := headerInt(hdr, "code", 1000)
		reason := headerString(hdr, "reason")
		if vws.upstream != nil {
			_ = vws.upstream.Close(code, reason)
		}
		vws.mu.Lock()
		handlers := append(([]func(int, string))(nil), vws.closeHandlers...)
		vws.mu.Unlock()
		for _, fn := range handlers {
			fn(code, reason)
		}

	case MuxStreamOpen:
		channel := headerString(hdr, "channel")
		if channel == "" {
			channel = "default"
		}
		meta, _ := hdr["meta"].(map[string]any)
		h.mu.RLock()
		handlers := append([]HostStreamHandler(nil), h.streamHandlers[channel]...)
		wild := append([]HostStreamHandler(nil), h.wildStreamHdlr...)
		h.mu.RUnlock()
		if len(handlers)+len(wild) == 0 {
			_ = sess.sendMux(MuxStreamErr, map[string]any{"id": id, "message": fmt.Sprintf("No stream handler for channel '%s'", channel)}, nil)
			return
		}
		pr, pw := io.Pipe()
		st := &hostVirtualStream{
			id:      id,
			channel: channel,
			meta:    meta,
			sess:    sess,
			pr:      pr,
			pw:      pw,
		}
		sess.mu.Lock()
		sess.virtualStreams[id] = st
		sess.mu.Unlock()
		_ = sess.sendMux(MuxStreamOpened, map[string]any{"id": id}, nil)
		for _, fn := range handlers {
			go fn(st, peer)
		}
		for _, fn := range wild {
			go fn(st, peer)
		}

	case MuxStreamData:
		sess.mu.Lock()
		st := sess.virtualStreams[id]
		sess.mu.Unlock()
		if st != nil && len(frame.Payload) > 0 {
			_, _ = st.pw.Write(frame.Payload)
		}

	case MuxStreamEnd:
		sess.mu.Lock()
		st := sess.virtualStreams[id]
		if st != nil {
			st.remoteEnd.Store(true)
			if st.localEnded.Load() {
				delete(sess.virtualStreams, id)
			}
		}
		sess.mu.Unlock()
		if st != nil {
			_ = st.pw.Close()
		}

	case MuxStreamErr:
		sess.mu.Lock()
		st := sess.virtualStreams[id]
		delete(sess.virtualStreams, id)
		sess.mu.Unlock()
		if st != nil {
			msg := headerString(hdr, "message")
			if msg == "" {
				msg = "Peer stream error"
			}
			_ = st.pw.CloseWithError(errors.New(msg))
		}
	}
}

func (h *VortexRelayHost) executeInnerHTTP(sess *activePeerSession, id string, req *HostHTTPRequest) {
	defer func() {
		sess.mu.Lock()
		if st := sess.httpRequests[id]; st != nil {
			st.cancel()
			delete(sess.httpRequests, id)
		}
		sess.mu.Unlock()
	}()

	h.mu.RLock()
	customHandler := h.httpHandler
	targetURL := h.targetHTTPURL
	h.mu.RUnlock()

	var resp *HostHTTPResponse
	var err error
	if customHandler != nil {
		resp, err = customHandler(req, sess.info)
	} else if targetURL != "" {
		p := req.Path
		if !strings.HasPrefix(p, "/") {
			p = "/" + p
		}
		var body io.Reader
		if req.Body != nil && req.Method != http.MethodGet && req.Method != http.MethodHead {
			body = req.Body
		}
		outReq, rerr := http.NewRequestWithContext(req.Context, req.Method, targetURL+p, body)
		if rerr != nil {
			err = rerr
		} else {
			for k, vals := range req.Headers {
				for _, v := range vals {
					outReq.Header.Add(k, v)
				}
			}
			httpResp, derr := h.httpClient.Do(outReq)
			if derr != nil {
				err = derr
			} else {
				resp = &HostHTTPResponse{
					Status:  httpResp.StatusCode,
					Headers: httpResp.Header,
					Body:    httpResp.Body,
				}
			}
		}
	} else {
		resp = &HostHTTPResponse{
			Status:  http.StatusNotImplemented,
			Headers: http.Header{"Content-Type": {"application/json"}},
			Body:    io.NopCloser(bytes.NewReader([]byte(`{"error":"No HTTP target or handler configured on Host"}`))),
		}
	}

	if err != nil {
		if req.Context.Err() == nil {
			_ = sess.sendMux(MuxHTTPErr, map[string]any{"id": id, "status": 502, "message": err.Error()}, nil)
		}
		return
	}
	if resp.Body != nil {
		defer resp.Body.Close()
	}

	resHdr := make(map[string]string, len(resp.Headers))
	for k, vals := range resp.Headers {
		if len(vals) > 0 {
			resHdr[strings.ToLower(k)] = strings.Join(vals, ", ")
		}
	}
	if err := sess.sendMux(MuxHTTPResHead, map[string]any{
		"id":      id,
		"status":  resp.Status,
		"headers": resHdr,
	}, nil); err != nil {
		return
	}

	if resp.Body != nil && req.Method != http.MethodHead {
		buf := make([]byte, 128*1024)
		for {
			n, rerr := resp.Body.Read(buf)
			if n > 0 {
				if req.Context.Err() != nil {
					return
				}
				if serr := sess.sendMux(MuxHTTPResBody, map[string]any{"id": id}, buf[:n]); serr != nil {
					return
				}
			}
			if rerr != nil {
				if errors.Is(rerr, io.EOF) {
					break
				}
				if req.Context.Err() == nil {
					_ = sess.sendMux(MuxHTTPErr, map[string]any{"id": id, "status": 502, "message": rerr.Error()}, nil)
				}
				return
			}
		}
	}
	_ = sess.sendMux(MuxHTTPResEnd, map[string]any{"id": id}, nil)
}

func (h *VortexRelayHost) openInnerWebSocket(sess *activePeerSession, id, reqPath string, protocols []string) {
	h.mu.RLock()
	wsHandler := h.wsHandler
	targetURL := h.targetHTTPURL
	h.mu.RUnlock()

	if wsHandler != nil {
		vws := &hostVirtualWS{id: id, path: reqPath, sess: sess}
		sess.mu.Lock()
		sess.virtualWS[id] = vws
		sess.mu.Unlock()
		if err := sess.sendMux(MuxWSOpened, map[string]any{"id": id}, nil); err != nil {
			return
		}
		wsHandler(vws, sess.info)
		return
	}

	if targetURL == "" {
		_ = sess.sendMux(MuxWSErr, map[string]any{"id": id, "message": "No WebSocket target or handler configured on Host"}, nil)
		return
	}
	upURL, err := ToRelayWSURL(targetURL, reqPath)
	if err != nil {
		_ = sess.sendMux(MuxWSErr, map[string]any{"id": id, "message": err.Error()}, nil)
		return
	}
	upstream, err := dialWS(context.Background(), upURL, wsDialOptions{Protocols: protocols, Timeout: 15 * time.Second})
	if err != nil {
		_ = sess.sendMux(MuxWSErr, map[string]any{"id": id, "message": err.Error()}, nil)
		return
	}
	vws := &hostVirtualWS{id: id, path: reqPath, sess: sess, upstream: upstream}
	sess.mu.Lock()
	sess.virtualWS[id] = vws
	sess.mu.Unlock()
	if err := sess.sendMux(MuxWSOpened, map[string]any{"id": id}, nil); err != nil {
		_ = upstream.Close(1000, "")
		return
	}
	for {
		msg, rerr := upstream.ReadMessage()
		if rerr != nil {
			code, reason, _ := upstream.CloseInfo()
			vws.closed.Store(true)
			sess.mu.Lock()
			delete(sess.virtualWS, id)
			sess.mu.Unlock()
			_ = sess.sendMux(MuxWSClose, map[string]any{"id": id, "code": SanitizeCloseCode(code), "reason": reason}, nil)
			return
		}
		if serr := sess.sendMux(MuxWSData, map[string]any{"id": id, "binary": msg.isBinary}, msg.data); serr != nil {
			_ = upstream.Close(1001, "peer closed")
			return
		}
	}
}

func (h *VortexRelayHost) findReadySession(peerIDOrSocketID string) *activePeerSession {
	h.mu.RLock()
	defer h.mu.RUnlock()
	if s := h.sessions[peerIDOrSocketID]; s != nil {
		s.mu.Lock()
		ready := s.stage == stageReady
		s.mu.Unlock()
		if ready {
			return s
		}
	}
	for _, s := range h.sessions {
		s.mu.Lock()
		match := s.stage == stageReady && s.info.PeerID == peerIDOrSocketID
		s.mu.Unlock()
		if match {
			return s
		}
	}
	return nil
}

func (h *VortexRelayHost) cleanupSession(socketID string) {
	h.mu.Lock()
	sess := h.sessions[socketID]
	delete(h.sessions, socketID)
	cb := h.onPeerDisconnected
	h.mu.Unlock()
	if sess == nil {
		return
	}
	sess.mu.Lock()
	for id, req := range sess.httpRequests {
		delete(sess.httpRequests, id)
		req.cancel()
		if req.bodyWriter != nil && !req.bodyClosed {
			req.bodyClosed = true
			_ = req.bodyWriter.CloseWithError(errors.New("peer disconnected"))
		}
	}
	for id, vws := range sess.virtualWS {
		delete(sess.virtualWS, id)
		vws.closed.Store(true)
		if vws.upstream != nil {
			_ = vws.upstream.Close(1001, "Peer disconnected")
		}
		vws.mu.Lock()
		handlers := append(([]func(int, string))(nil), vws.closeHandlers...)
		vws.mu.Unlock()
		for _, fn := range handlers {
			go fn(1001, "Peer disconnected")
		}
	}
	for id, st := range sess.virtualStreams {
		delete(sess.virtualStreams, id)
		st.localEnded.Store(true)
		st.remoteEnd.Store(true)
		_ = st.pw.CloseWithError(errors.New("peer disconnected"))
	}
	wasReady := sess.stage == stageReady
	peerInfo := sess.info
	sess.mu.Unlock()

	if wasReady && cb != nil {
		go cb(peerInfo)
	}
}
