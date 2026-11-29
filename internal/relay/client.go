package relay

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"
)

// PairOptions configures a client SPAKE2 pairing attempt.
type PairOptions struct {
	DeviceName string
	Timeout    time.Duration
}

// PairResult holds the persistent PeerCredential issued by the Host and optional 6-digit SAS.
type PairResult struct {
	Credential *PeerCredential `json:"credential"`
	SAS        string          `json:"sas,omitempty"`
}

// ClientConnectOptions configures VortexRelayClient.Connect.
type ClientConnectOptions struct {
	Timeout time.Duration
	OnClose func(code int, reason string)
	OnError func(err error)
}

// VortexRelayClient is the Mobile / Peer PC E2EE tunnel client.
type VortexRelayClient struct {
	Credential *PeerCredential
	SAS        string
	HostName   string

	ws      *wsConn
	session *E2EESession
	onClose func(int, string)
	onError func(error)

	sendMu  sync.Mutex // serializes Encrypt + WS SendBinary to guarantee strict seq order
	counter atomic.Int64
	closed  atomic.Bool
	done    chan struct{}

	mu             sync.Mutex
	pendingHTTP    map[string]*pendingClientHTTP
	virtualWS      map[string]*clientVirtualWS
	virtualStreams map[string]*clientVirtualStream
	msgHandlers    map[string][]func(E2EEMessage)
	wildMsgHandler []func(E2EEMessage)
	pendingPings   map[int64]chan struct{}
}

type pendingClientHTTP struct {
	headCh     chan httpHeadResult
	headersOut bool
	pw         *io.PipeWriter
	bodyClosed bool
}

type httpHeadResult struct {
	resp *http.Response
	err  error
}

type clientVirtualWS struct {
	id     string
	path   string
	client *VortexRelayClient
	openCh chan error
	closed atomic.Bool

	mu            sync.Mutex
	msgHandlers   []func([]byte, bool)
	closeHandlers []func(int, string)
	errHandlers   []func(error)
}

func (w *clientVirtualWS) ID() string   { return w.id }
func (w *clientVirtualWS) Path() string { return w.path }

func (w *clientVirtualWS) SendText(text string) error {
	if w.closed.Load() {
		return errors.New("virtual websocket closed")
	}
	return w.client.sendMux(MuxWSData, map[string]any{"id": w.id, "binary": false}, []byte(text))
}

func (w *clientVirtualWS) SendBinary(data []byte) error {
	if w.closed.Load() {
		return errors.New("virtual websocket closed")
	}
	return w.client.sendMux(MuxWSData, map[string]any{"id": w.id, "binary": true}, data)
}

func (w *clientVirtualWS) Close(code int, reason string) error {
	if !w.closed.CompareAndSwap(false, true) {
		return nil
	}
	w.client.mu.Lock()
	delete(w.client.virtualWS, w.id)
	w.client.mu.Unlock()
	return w.client.sendMux(MuxWSClose, map[string]any{"id": w.id, "code": SanitizeCloseCode(code), "reason": reason}, nil)
}

func (w *clientVirtualWS) OnMessage(fn func([]byte, bool)) {
	w.mu.Lock()
	w.msgHandlers = append(w.msgHandlers, fn)
	w.mu.Unlock()
}

func (w *clientVirtualWS) OnClose(fn func(int, string)) {
	w.mu.Lock()
	w.closeHandlers = append(w.closeHandlers, fn)
	w.mu.Unlock()
}

func (w *clientVirtualWS) OnError(fn func(error)) {
	w.mu.Lock()
	w.errHandlers = append(w.errHandlers, fn)
	w.mu.Unlock()
}

type clientVirtualStream struct {
	id         string
	channel    string
	meta       map[string]any
	client     *VortexRelayClient
	openCh     chan error
	pr         *io.PipeReader
	pw         *io.PipeWriter
	localEnded atomic.Bool
	remoteEnd  atomic.Bool
}

func (st *clientVirtualStream) ID() string           { return st.id }
func (st *clientVirtualStream) Channel() string      { return st.channel }
func (st *clientVirtualStream) Meta() map[string]any { return st.meta }
func (st *clientVirtualStream) Read(p []byte) (int, error) {
	return st.pr.Read(p)
}
func (st *clientVirtualStream) Write(p []byte) (int, error) {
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
		if err := st.client.sendMux(MuxStreamData, map[string]any{"id": st.id}, p[off:end]); err != nil {
			return total, err
		}
		total += end - off
	}
	return total, nil
}
func (st *clientVirtualStream) Close() error {
	if !st.localEnded.CompareAndSwap(false, true) {
		return nil
	}
	if st.remoteEnd.Load() {
		st.client.mu.Lock()
		delete(st.client.virtualStreams, st.id)
		st.client.mu.Unlock()
	}
	return st.client.sendMux(MuxStreamEnd, map[string]any{"id": st.id}, nil)
}
func (st *clientVirtualStream) Abort(message string) error {
	st.localEnded.Store(true)
	st.remoteEnd.Store(true)
	st.client.mu.Lock()
	delete(st.client.virtualStreams, st.id)
	st.client.mu.Unlock()
	if message == "" {
		message = "Stream aborted"
	}
	_ = st.pw.CloseWithError(errors.New(message))
	return st.client.sendMux(MuxStreamErr, map[string]any{"id": st.id, "message": message}, nil)
}

// PairWithCode pairs with a Host PC using a short human-typeable code via RFC 9382 SPAKE2.
func PairWithCode(ctx context.Context, relayURL, pairingCode string, opts PairOptions) (*PairResult, error) {
	cleanRelay, err := NormalizeRelayHTTPURL(relayURL)
	if err != nil {
		return nil, err
	}
	normalized, err := NormalizePairingCode(pairingCode)
	if err != nil {
		return nil, err
	}
	slot, err := DerivePairingSlot(pairingCode)
	if err != nil {
		return nil, err
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	pairCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	wsURL, err := ToRelayWSURL(cleanRelay, "/pair/ws?slot="+url.QueryEscape(slot)+"&role=client")
	if err != nil {
		return nil, err
	}
	ws, err := dialWS(pairCtx, wsURL, wsDialOptions{Timeout: timeout})
	if err != nil {
		return nil, err
	}
	defer ws.Close(1000, "Done")
	stop := context.AfterFunc(pairCtx, func() { _ = ws.Close(1000, "Timeout") })
	defer stop()

	deviceName := strings.TrimSpace(opts.DeviceName)
	if deviceName == "" {
		deviceName = "Kephal Peer"
	}

	var spakeResult *Spake2Result
	for {
		msg, rerr := ws.ReadMessage()
		if rerr != nil {
			if pairCtx.Err() != nil {
				return nil, errors.New("pairing timed out")
			}
			code, reason, _ := ws.CloseInfo()
			return nil, fmt.Errorf("pairing closed unexpectedly (%d): %s", code, reason)
		}
		if msg.isBinary {
			continue
		}
		var frame map[string]any
		if json.Unmarshal(msg.data, &frame) != nil {
			continue
		}
		t := headerString(frame, "t")
		if t == "pair_error" {
			return nil, fmt.Errorf("%s: %s", headerString(frame, "code"), headerString(frame, "message"))
		}
		if t != "pair_msg" {
			continue
		}
		payload, _ := frame["payload"].(map[string]any)
		if payload == nil {
			continue
		}
		switch headerInt(payload, "step", 0) {
		case 1:
			hostShare, derr := B64URLDecode(headerString(payload, "share"))
			if derr != nil {
				return nil, derr
			}
			sp, serr := NewSpake2Session(Spake2RoleClient, normalized)
			if serr != nil {
				return nil, serr
			}
			res, ferr := sp.Finish(hostShare)
			if ferr != nil {
				return nil, ferr
			}
			spakeResult = res
			step2, _ := json.Marshal(map[string]any{
				"t": "pair_msg",
				"payload": map[string]any{
					"step":          2,
					"share":         B64URLEncode(sp.PublicShare),
					"clientConfirm": B64URLEncode(res.ClientConfirm),
					"deviceName":    deviceName,
				},
			})
			if err := ws.SendText(string(step2)); err != nil {
				return nil, err
			}
		case 3:
			if spakeResult == nil {
				continue
			}
			hostConfirm, derr := B64URLDecode(headerString(payload, "hostConfirm"))
			if derr != nil {
				return nil, derr
			}
			if !VerifySpake2Confirmation(spakeResult.HostConfirm, hostConfirm) {
				return nil, errors.New("host SPAKE2 confirmation failed (possible MITM)")
			}
			nonce, derr := B64URLDecode(headerString(payload, "nonce"))
			if derr != nil {
				return nil, derr
			}
			ct, derr := B64URLDecode(headerString(payload, "ciphertext"))
			if derr != nil {
				return nil, derr
			}
			pt, aerr := aesGCMDecrypt(spakeResult.SessionKey, nonce, ct, pairCredAAD)
			if aerr != nil {
				return nil, aerr
			}
			var cred PeerCredential
			if uerr := json.Unmarshal(pt, &cred); uerr != nil {
				return nil, uerr
			}
			_ = ws.Close(1000, "Paired")
			return &PairResult{Credential: &cred, SAS: spakeResult.SAS}, nil
		}
	}
}

// PairWithQR pairs or imports a credential from a `vortex-relay://` QR URI.
func PairWithQR(ctx context.Context, qrURI string, opts PairOptions) (*PairResult, error) {
	parsed, err := ParseQRURI(qrURI)
	if err != nil {
		return nil, err
	}
	switch parsed.Kind {
	case "pair":
		return PairWithCode(ctx, parsed.RelayURL, parsed.PairingCode, opts)
	case "connect":
		cred, _, err := DeriveStaticCredential(parsed.RelayURL, parsed.ConnectCode, parsed.HostName)
		if err != nil {
			return nil, err
		}
		return &PairResult{Credential: cred}, nil
	case "cred":
		return &PairResult{Credential: parsed.Credential}, nil
	default:
		return nil, fmt.Errorf("unsupported QR URI kind: %s", parsed.Kind)
	}
}

// ConnectWithStaticCode connects directly using a 256-bit static connect code.
func ConnectWithStaticCode(ctx context.Context, relayURL, connectCode string, opts ClientConnectOptions) (*VortexRelayClient, error) {
	cred, _, err := DeriveStaticCredential(relayURL, connectCode, "")
	if err != nil {
		return nil, err
	}
	return Connect(ctx, cred, opts)
}

// Connect establishes an authenticated, forward-secret E2EE tunnel using a saved PeerCredential.
func Connect(ctx context.Context, cred *PeerCredential, opts ClientConnectOptions) (*VortexRelayClient, error) {
	if cred == nil {
		return nil, errors.New("credential is required")
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = 20 * time.Second
	}
	hsCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	peerSecret, err := B64URLDecode(cred.PeerSecret)
	if err != nil {
		return nil, fmt.Errorf("invalid peerSecret: %w", err)
	}
	hs, err := NewE2EEClientHandshake(cred.PeerID, peerSecret)
	if err != nil {
		return nil, err
	}
	wsURL, err := ToRelayWSURL(cred.RelayURL, "/c/"+cred.RoutingToken+E2EEWSPath)
	if err != nil {
		return nil, err
	}
	ws, err := dialWS(hsCtx, wsURL, wsDialOptions{Timeout: timeout})
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(hsCtx, func() { _ = ws.Close(1000, "Handshake timeout") })
	defer stop()

	helloBytes, _ := json.Marshal(hs.Hello)
	if err := ws.SendText(string(helloBytes)); err != nil {
		_ = ws.Close(1000, "Send hello failed")
		return nil, err
	}

	msg, err := ws.ReadMessage()
	if err != nil {
		if hsCtx.Err() != nil {
			return nil, errors.New("E2EE handshake timed out")
		}
		code, reason, _ := ws.CloseInfo()
		return nil, fmt.Errorf("tunnel closed before E2EE established (%d): %s", code, reason)
	}
	if msg.isBinary {
		_ = ws.Close(1000, "Protocol error")
		return nil, errors.New("expected JSON E2EE ServerHello")
	}
	var raw map[string]any
	if err := json.Unmarshal(msg.data, &raw); err != nil {
		_ = ws.Close(1000, "Invalid JSON")
		return nil, err
	}
	if headerString(raw, "t") == "e2ee_error" {
		_ = ws.Close(1000, "Rejected")
		return nil, fmt.Errorf("%s: %s", headerString(raw, "code"), headerString(raw, "message"))
	}
	var ack E2EEServerHello
	if err := json.Unmarshal(msg.data, &ack); err != nil {
		_ = ws.Close(1000, "Invalid ServerHello")
		return nil, err
	}
	session, finish, hostName, err := hs.ProcessServerHello(ack)
	if err != nil {
		_ = ws.Close(1000, "Auth failed")
		return nil, err
	}
	finishBytes, _ := json.Marshal(finish)
	if err := ws.SendText(string(finishBytes)); err != nil {
		_ = ws.Close(1000, "Send finish failed")
		return nil, err
	}
	if hostName == "" {
		hostName = cred.HostName
	}

	credCopy := *cred
	c := &VortexRelayClient{
		Credential:     &credCopy,
		SAS:            session.SAS,
		HostName:       hostName,
		ws:             ws,
		session:        session,
		onClose:        opts.OnClose,
		onError:        opts.OnError,
		done:           make(chan struct{}),
		pendingHTTP:    make(map[string]*pendingClientHTTP),
		virtualWS:      make(map[string]*clientVirtualWS),
		virtualStreams: make(map[string]*clientVirtualStream),
		msgHandlers:    make(map[string][]func(E2EEMessage)),
		pendingPings:   make(map[int64]chan struct{}),
	}
	go c.readLoop()
	return c, nil
}

func (c *VortexRelayClient) Done() <-chan struct{} { return c.done }

func (c *VortexRelayClient) Close(code int, reason string) error {
	if !c.closed.CompareAndSwap(false, true) {
		return nil
	}
	return c.ws.Close(code, reason)
}

func (c *VortexRelayClient) sendMux(typ byte, header any, payload []byte) error {
	if c.closed.Load() {
		return errors.New("E2EE tunnel is closed")
	}
	pt, err := EncodeMuxFrame(typ, header, payload)
	if err != nil {
		return err
	}
	c.sendMu.Lock()
	defer c.sendMu.Unlock()
	if c.closed.Load() {
		return errors.New("E2EE tunnel is closed")
	}
	rec, err := c.session.Encrypt(pt)
	if err != nil {
		return err
	}
	return c.ws.SendBinary(rec)
}

// DoHTTP sends an end-to-end encrypted HTTP request (supports streaming uploads and SSE responses).
func (c *VortexRelayClient) DoHTTP(ctx context.Context, method, path string, headers http.Header, body io.Reader) (*http.Response, error) {
	if c.closed.Load() {
		return nil, errors.New("E2EE tunnel is closed")
	}
	id := fmt.Sprintf("h%d", c.counter.Add(1))
	if method == "" {
		method = http.MethodGet
	}
	method = strings.ToUpper(method)
	if path == "" {
		path = "/"
	}
	hdrMap := make(map[string]string, len(headers))
	for k, vals := range headers {
		if len(vals) > 0 {
			hdrMap[strings.ToLower(k)] = strings.Join(vals, ", ")
		}
	}
	hasBody := body != nil && method != http.MethodGet && method != http.MethodHead

	pending := &pendingClientHTTP{headCh: make(chan httpHeadResult, 1)}
	c.mu.Lock()
	c.pendingHTTP[id] = pending
	c.mu.Unlock()

	if !hasBody {
		if err := c.sendMux(MuxHTTPReqHead, map[string]any{
			"id": id, "method": method, "path": path, "headers": hdrMap, "hasBody": false,
		}, nil); err != nil {
			c.mu.Lock()
			delete(c.pendingHTTP, id)
			c.mu.Unlock()
			return nil, err
		}
	} else {
		if err := c.sendMux(MuxHTTPReqHead, map[string]any{
			"id": id, "method": method, "path": path, "headers": hdrMap, "hasBody": true,
		}, nil); err != nil {
			c.mu.Lock()
			delete(c.pendingHTTP, id)
			c.mu.Unlock()
			return nil, err
		}
		go func() {
			buf := make([]byte, 128*1024)
			for {
				n, rerr := body.Read(buf)
				if n > 0 {
					if ctx.Err() != nil {
						_ = c.sendMux(MuxHTTPCancel, map[string]any{"id": id}, nil)
						return
					}
					if serr := c.sendMux(MuxHTTPReqBody, map[string]any{"id": id}, buf[:n]); serr != nil {
						return
					}
				}
				if rerr != nil {
					if errors.Is(rerr, io.EOF) {
						_ = c.sendMux(MuxHTTPReqEnd, map[string]any{"id": id}, nil)
					} else {
						_ = c.sendMux(MuxHTTPCancel, map[string]any{"id": id}, nil)
					}
					return
				}
			}
		}()
	}

	select {
	case res := <-pending.headCh:
		return res.resp, res.err
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.pendingHTTP, id)
		c.mu.Unlock()
		_ = c.sendMux(MuxHTTPCancel, map[string]any{"id": id}, nil)
		return nil, ctx.Err()
	}
}

// OpenWebSocket opens a virtual WebSocket tunneled inside the E2EE session.
func (c *VortexRelayClient) OpenWebSocket(ctx context.Context, path string, protocols []string) (VirtualWebSocket, error) {
	if c.closed.Load() {
		return nil, errors.New("E2EE tunnel is closed")
	}
	id := fmt.Sprintf("w%d", c.counter.Add(1))
	st := &clientVirtualWS{
		id:     id,
		path:   path,
		client: c,
		openCh: make(chan error, 1),
	}
	c.mu.Lock()
	c.virtualWS[id] = st
	c.mu.Unlock()

	hdr := map[string]any{"id": id, "path": path}
	if len(protocols) > 0 {
		hdr["protocols"] = protocols
	}
	if err := c.sendMux(MuxWSOpen, hdr, nil); err != nil {
		c.mu.Lock()
		delete(c.virtualWS, id)
		c.mu.Unlock()
		return nil, err
	}
	select {
	case err := <-st.openCh:
		if err != nil {
			return nil, err
		}
		return st, nil
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.virtualWS, id)
		c.mu.Unlock()
		_ = c.sendMux(MuxWSClose, map[string]any{"id": id, "code": 1000, "reason": "Cancelled"}, nil)
		return nil, ctx.Err()
	}
}

// SendMessage sends an E2EE custom message (JSON, string, or []byte) on a named channel.
func (c *VortexRelayClient) SendMessage(channel string, payload any, opts *MessageOptions) error {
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
	return c.sendMux(MuxMsg, hdr, body)
}

// OnMessage registers a listener for E2EE messages on a channel (use "*" for all channels).
func (c *VortexRelayClient) OnMessage(channel string, fn func(E2EEMessage)) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if channel == "*" {
		c.wildMsgHandler = append(c.wildMsgHandler, fn)
		return
	}
	c.msgHandlers[channel] = append(c.msgHandlers[channel], fn)
}

// OpenStream opens a bidirectional E2EE byte stream on a named channel.
func (c *VortexRelayClient) OpenStream(ctx context.Context, channel string, meta map[string]any) (VirtualStream, error) {
	if c.closed.Load() {
		return nil, errors.New("E2EE tunnel is closed")
	}
	id := fmt.Sprintf("s%d", c.counter.Add(1))
	pr, pw := io.Pipe()
	st := &clientVirtualStream{
		id:      id,
		channel: channel,
		meta:    meta,
		client:  c,
		openCh:  make(chan error, 1),
		pr:      pr,
		pw:      pw,
	}
	c.mu.Lock()
	c.virtualStreams[id] = st
	c.mu.Unlock()

	hdr := map[string]any{"id": id, "channel": channel}
	if len(meta) > 0 {
		hdr["meta"] = meta
	}
	if err := c.sendMux(MuxStreamOpen, hdr, nil); err != nil {
		c.mu.Lock()
		delete(c.virtualStreams, id)
		c.mu.Unlock()
		return nil, err
	}
	select {
	case err := <-st.openCh:
		if err != nil {
			return nil, err
		}
		return st, nil
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.virtualStreams, id)
		c.mu.Unlock()
		_ = c.sendMux(MuxStreamErr, map[string]any{"id": id, "message": "Cancelled"}, nil)
		return nil, ctx.Err()
	}
}

// Ping measures end-to-end encrypted round-trip latency to the Host.
func (c *VortexRelayClient) Ping(ctx context.Context) (time.Duration, error) {
	if c.closed.Load() {
		return 0, errors.New("E2EE tunnel is closed")
	}
	ts := time.Now().UnixMilli()
	ch := make(chan struct{}, 1)
	c.mu.Lock()
	for _, exists := c.pendingPings[ts]; exists; _, exists = c.pendingPings[ts] {
		ts++
	}
	c.pendingPings[ts] = ch
	c.mu.Unlock()
	started := time.Now()
	if err := c.sendMux(MuxPing, map[string]any{"ts": ts}, nil); err != nil {
		c.mu.Lock()
		delete(c.pendingPings, ts)
		c.mu.Unlock()
		return 0, err
	}
	select {
	case <-ch:
		return time.Since(started), nil
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.pendingPings, ts)
		c.mu.Unlock()
		return 0, ctx.Err()
	case <-c.done:
		return 0, errors.New("E2EE tunnel closed")
	}
}

func (c *VortexRelayClient) readLoop() {
	defer func() {
		code, reason, _ := c.ws.CloseInfo()
		c.handleClosed(code, reason)
		close(c.done)
	}()
	for {
		msg, err := c.ws.ReadMessage()
		if err != nil {
			return
		}
		if !msg.isBinary {
			if c.onError != nil {
				c.onError(errors.New("unexpected plaintext frame on established E2EE tunnel"))
			}
			_ = c.Close(4401, "Plaintext frame rejected")
			return
		}
		pt, err := c.session.Decrypt(msg.data)
		if err != nil {
			if c.onError != nil {
				c.onError(err)
			}
			_ = c.Close(4401, "E2EE decrypt failed")
			return
		}
		frame, err := DecodeMuxFrame(pt)
		if err != nil {
			if c.onError != nil {
				c.onError(err)
			}
			_ = c.Close(4401, "Invalid mux frame")
			return
		}
		c.dispatchMuxFrame(frame)
	}
}

func (c *VortexRelayClient) dispatchMuxFrame(frame MuxFrame) {
	hdr := frame.Header
	id := headerString(hdr, "id")

	switch frame.Type {
	case MuxPong:
		ts := int64(headerFloat64(hdr, "ts"))
		c.mu.Lock()
		ch := c.pendingPings[ts]
		delete(c.pendingPings, ts)
		c.mu.Unlock()
		if ch != nil {
			select {
			case ch <- struct{}{}:
			default:
			}
		}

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
		c.mu.Lock()
		handlers := append(([]func(E2EEMessage))(nil), c.msgHandlers[channel]...)
		wild := append(([]func(E2EEMessage))(nil), c.wildMsgHandler...)
		c.mu.Unlock()
		for _, fn := range handlers {
			go fn(msg)
		}
		for _, fn := range wild {
			go fn(msg)
		}

	case MuxHTTPResHead:
		c.mu.Lock()
		p := c.pendingHTTP[id]
		if p == nil || p.headersOut {
			c.mu.Unlock()
			return
		}
		p.headersOut = true
		status := headerInt(hdr, "status", 200)
		resHeaders := make(http.Header)
		for k, v := range headerStringMap(hdr, "headers") {
			resHeaders.Set(k, v)
		}
		var body io.ReadCloser
		if status == http.StatusNoContent || status == http.StatusNotModified {
			body = io.NopCloser(bytes.NewReader(nil))
			p.bodyClosed = true
		} else {
			pr, pw := io.Pipe()
			p.pw = pw
			body = &cancelOnCloseBody{
				ReadCloser: pr,
				onClose: func() {
					c.mu.Lock()
					if c.pendingHTTP[id] == p {
						delete(c.pendingHTTP, id)
						c.mu.Unlock()
						_ = c.sendMux(MuxHTTPCancel, map[string]any{"id": id}, nil)
						return
					}
					c.mu.Unlock()
				},
			}
		}
		c.mu.Unlock()
		p.headCh <- httpHeadResult{
			resp: &http.Response{
				StatusCode: status,
				Status:     fmt.Sprintf("%d %s", status, http.StatusText(status)),
				Header:     resHeaders,
				Body:       body,
			},
		}

	case MuxHTTPResBody:
		c.mu.Lock()
		p := c.pendingHTTP[id]
		pw := (*io.PipeWriter)(nil)
		if p != nil && !p.bodyClosed {
			pw = p.pw
		}
		c.mu.Unlock()
		if pw != nil && len(frame.Payload) > 0 {
			_, _ = pw.Write(frame.Payload)
		}

	case MuxHTTPResEnd:
		c.mu.Lock()
		p := c.pendingHTTP[id]
		delete(c.pendingHTTP, id)
		if p != nil && p.pw != nil && !p.bodyClosed {
			p.bodyClosed = true
			_ = p.pw.Close()
		}
		c.mu.Unlock()

	case MuxHTTPErr:
		c.mu.Lock()
		p := c.pendingHTTP[id]
		delete(c.pendingHTTP, id)
		c.mu.Unlock()
		if p == nil {
			return
		}
		msg := headerString(hdr, "message")
		if msg == "" {
			msg = "Host HTTP error"
		}
		err := errors.New(msg)
		if !p.headersOut {
			p.headCh <- httpHeadResult{err: err}
		} else if p.pw != nil && !p.bodyClosed {
			p.bodyClosed = true
			_ = p.pw.CloseWithError(err)
		}

	case MuxWSOpened:
		c.mu.Lock()
		st := c.virtualWS[id]
		c.mu.Unlock()
		if st != nil {
			select {
			case st.openCh <- nil:
			default:
			}
		}

	case MuxWSData:
		c.mu.Lock()
		st := c.virtualWS[id]
		c.mu.Unlock()
		if st == nil || st.closed.Load() {
			return
		}
		isBin := headerBool(hdr, "binary")
		st.mu.Lock()
		handlers := append(([]func([]byte, bool))(nil), st.msgHandlers...)
		st.mu.Unlock()
		for _, fn := range handlers {
			fn(frame.Payload, isBin)
		}

	case MuxWSClose:
		c.mu.Lock()
		st := c.virtualWS[id]
		delete(c.virtualWS, id)
		c.mu.Unlock()
		if st == nil {
			return
		}
		st.closed.Store(true)
		code := headerInt(hdr, "code", 1000)
		reason := headerString(hdr, "reason")
		st.mu.Lock()
		handlers := append(([]func(int, string))(nil), st.closeHandlers...)
		st.mu.Unlock()
		for _, fn := range handlers {
			go fn(code, reason)
		}

	case MuxWSErr:
		c.mu.Lock()
		st := c.virtualWS[id]
		delete(c.virtualWS, id)
		c.mu.Unlock()
		if st == nil {
			return
		}
		st.closed.Store(true)
		msg := headerString(hdr, "message")
		if msg == "" {
			msg = "Virtual WS error"
		}
		err := errors.New(msg)
		select {
		case st.openCh <- err:
		default:
			st.mu.Lock()
			handlers := append(([]func(error))(nil), st.errHandlers...)
			st.mu.Unlock()
			for _, fn := range handlers {
				go fn(err)
			}
		}

	case MuxStreamOpened:
		c.mu.Lock()
		st := c.virtualStreams[id]
		c.mu.Unlock()
		if st != nil {
			select {
			case st.openCh <- nil:
			default:
			}
		}

	case MuxStreamData:
		c.mu.Lock()
		st := c.virtualStreams[id]
		c.mu.Unlock()
		if st != nil && len(frame.Payload) > 0 {
			_, _ = st.pw.Write(frame.Payload)
		}

	case MuxStreamEnd:
		c.mu.Lock()
		st := c.virtualStreams[id]
		if st != nil {
			st.remoteEnd.Store(true)
			if st.localEnded.Load() {
				delete(c.virtualStreams, id)
			}
		}
		c.mu.Unlock()
		if st != nil {
			_ = st.pw.Close()
		}

	case MuxStreamErr:
		c.mu.Lock()
		st := c.virtualStreams[id]
		delete(c.virtualStreams, id)
		c.mu.Unlock()
		if st == nil {
			return
		}
		msg := headerString(hdr, "message")
		if msg == "" {
			msg = "Stream error"
		}
		err := errors.New(msg)
		select {
		case st.openCh <- err:
		default:
		}
		_ = st.pw.CloseWithError(err)
	}
}

func (c *VortexRelayClient) handleClosed(code int, reason string) {
	c.closed.Store(true)
	err := fmt.Errorf("E2EE tunnel closed (%d): %s", code, reason)
	c.mu.Lock()
	for id, p := range c.pendingHTTP {
		delete(c.pendingHTTP, id)
		if !p.headersOut {
			select {
			case p.headCh <- httpHeadResult{err: err}:
			default:
			}
		} else if p.pw != nil && !p.bodyClosed {
			p.bodyClosed = true
			_ = p.pw.CloseWithError(err)
		}
	}
	for id, st := range c.virtualWS {
		delete(c.virtualWS, id)
		st.closed.Store(true)
		select {
		case st.openCh <- err:
		default:
		}
		st.mu.Lock()
		handlers := append(([]func(int, string))(nil), st.closeHandlers...)
		st.mu.Unlock()
		for _, fn := range handlers {
			go fn(code, reason)
		}
	}
	for id, st := range c.virtualStreams {
		delete(c.virtualStreams, id)
		select {
		case st.openCh <- err:
		default:
		}
		_ = st.pw.CloseWithError(err)
	}
	c.mu.Unlock()

	if c.onClose != nil {
		c.onClose(code, reason)
	}
}

type cancelOnCloseBody struct {
	io.ReadCloser
	once    sync.Once
	onClose func()
}

func (b *cancelOnCloseBody) Close() error {
	b.once.Do(b.onClose)
	return b.ReadCloser.Close()
}
