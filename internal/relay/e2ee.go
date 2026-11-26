package relay

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"sync"
)

const (
	E2EERecordVersion byte = 1
	dirC2H            byte = 1
	dirH2C            byte = 2
)

type E2EEClientHello struct {
	V           int    `json:"v"`
	T           string `json:"t"`
	PeerID      string `json:"peerId"`
	ClientPub   string `json:"clientPub"`
	ClientNonce string `json:"clientNonce"`
	ClientProof string `json:"clientProof"`
}

type E2EEServerHello struct {
	V         int    `json:"v"`
	T         string `json:"t"`
	HostPub   string `json:"hostPub"`
	HostNonce string `json:"hostNonce"`
	HostProof string `json:"hostProof"`
	HostName  string `json:"hostName,omitempty"`
}

type E2EEClientFinish struct {
	V            int    `json:"v"`
	T            string `json:"t"`
	ClientFinish string `json:"clientFinish"`
}

type PeerAuthLookupResult struct {
	PeerID     string
	PeerSecret []byte
	Label      string
}

// DerivePSK derives the 32-byte per-peer pre-shared key from peerSecret.
func DerivePSK(peerID string, peerSecret []byte) ([]byte, error) {
	return hkdfSHA256(peerSecret, []byte("vortex-relay/e2ee-salt/v1"), []byte("vortex-relay/psk/"+peerID), 32)
}

func clientHelloMAC(psk []byte, peerID string, clientPub, clientNonce []byte) []byte {
	return hmacSHA256(psk, concatBytes([]byte("client-hello|"+peerID+"|"), clientPub, clientNonce))
}

func handshakeTranscriptHash(peerID string, clientPub, clientNonce, hostPub, hostNonce []byte) []byte {
	return sha256Bytes(concatBytes(
		[]byte("vortex-e2ee-v1|"+peerID+"|"),
		clientPub,
		clientNonce,
		hostPub,
		hostNonce,
	))
}

type derivedSessionKeys struct {
	c2hKey           []byte
	c2hIvBase        []byte
	h2cKey           []byte
	h2cIvBase        []byte
	hostConfirmKey   []byte
	clientConfirmKey []byte
	th               []byte
	sas              string
}

func deriveSessionKeys(ecdhSecret, psk, th []byte) (*derivedSessionKeys, error) {
	master, err := hkdfSHA256(concatBytes(ecdhSecret, psk), th, []byte("vortex-relay/session-master/v1"), 32)
	if err != nil {
		return nil, err
	}
	expanded, err := hkdfSHA256(master, th, []byte("vortex-relay/session-keys/v1"), 152)
	if err != nil {
		return nil, err
	}
	return &derivedSessionKeys{
		c2hKey:           append([]byte(nil), expanded[0:32]...),
		c2hIvBase:        append([]byte(nil), expanded[32:44]...),
		h2cKey:           append([]byte(nil), expanded[44:76]...),
		h2cIvBase:        append([]byte(nil), expanded[76:88]...),
		hostConfirmKey:   append([]byte(nil), expanded[88:120]...),
		clientConfirmKey: append([]byte(nil), expanded[120:152]...),
		th:               th,
		sas:              DeriveSASCode(th),
	}, nil
}

func buildRecordNonce(ivBase []byte, seq uint64) []byte {
	nonce := make([]byte, 12)
	copy(nonce, ivBase)
	var seqBytes [8]byte
	binary.BigEndian.PutUint64(seqBytes[:], seq)
	for i := 0; i < 8; i++ {
		nonce[4+i] ^= seqBytes[i]
	}
	return nonce
}

func buildRecordAAD(dir byte, seq uint64) []byte {
	aad := make([]byte, 10)
	aad[0] = E2EERecordVersion
	aad[1] = dir
	binary.BigEndian.PutUint64(aad[2:10], seq)
	return aad
}

// E2EESession is a thread-safe bidirectional AES-256-GCM record cipher with strict monotonic sequences.
type E2EESession struct {
	Role   string // "host" | "client"
	PeerID string
	SAS    string

	sendMu     sync.Mutex
	sendKey    []byte
	sendIvBase []byte
	sendDir    byte
	sendSeq    uint64

	recvMu          sync.Mutex
	recvKey         []byte
	recvIvBase      []byte
	recvDir         byte
	expectedRecvSeq uint64
}

func newE2EESession(role, peerID string, keys *derivedSessionKeys) *E2EESession {
	s := &E2EESession{
		Role:   role,
		PeerID: peerID,
		SAS:    keys.sas,
	}
	if role == "client" {
		s.sendKey, s.sendIvBase, s.sendDir = keys.c2hKey, keys.c2hIvBase, dirC2H
		s.recvKey, s.recvIvBase, s.recvDir = keys.h2cKey, keys.h2cIvBase, dirH2C
	} else {
		s.sendKey, s.sendIvBase, s.sendDir = keys.h2cKey, keys.h2cIvBase, dirH2C
		s.recvKey, s.recvIvBase, s.recvDir = keys.c2hKey, keys.c2hIvBase, dirC2H
	}
	return s
}

// Encrypt encrypts plaintext into wire record `[v=1:u8][seq:u64BE][ct+16B tag]`.
func (s *E2EESession) Encrypt(plaintext []byte) ([]byte, error) {
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	seq := s.sendSeq
	s.sendSeq++
	nonce := buildRecordNonce(s.sendIvBase, seq)
	aad := buildRecordAAD(s.sendDir, seq)
	ct, err := aesGCMEncrypt(s.sendKey, nonce, plaintext, aad)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 9+len(ct))
	out[0] = E2EERecordVersion
	binary.BigEndian.PutUint64(out[1:9], seq)
	copy(out[9:], ct)
	return out, nil
}

// Decrypt decrypts a wire record and strictly validates sequence number and GCM tag.
func (s *E2EESession) Decrypt(record []byte) ([]byte, error) {
	s.recvMu.Lock()
	defer s.recvMu.Unlock()
	if len(record) < 9+16 {
		return nil, errors.New("encrypted record too short")
	}
	if record[0] != E2EERecordVersion {
		return nil, fmt.Errorf("unsupported E2EE record version: %d", record[0])
	}
	seq := binary.BigEndian.Uint64(record[1:9])
	if seq != s.expectedRecvSeq {
		return nil, fmt.Errorf("E2EE sequence mismatch: expected %d, got %d", s.expectedRecvSeq, seq)
	}
	nonce := buildRecordNonce(s.recvIvBase, seq)
	aad := buildRecordAAD(s.recvDir, seq)
	pt, err := aesGCMDecrypt(s.recvKey, nonce, record[9:], aad)
	if err != nil {
		return nil, err
	}
	s.expectedRecvSeq++
	return pt, nil
}

// E2EEClientHandshake drives the client side of the 1-RTT authenticated ECDH handshake.
type E2EEClientHandshake struct {
	Hello E2EEClientHello

	peerID      string
	psk         []byte
	priv        *ecdh.PrivateKey
	clientPub   []byte
	clientNonce []byte
}

func NewE2EEClientHandshake(peerID string, peerSecret []byte) (*E2EEClientHandshake, error) {
	psk, err := DerivePSK(peerID, peerSecret)
	if err != nil {
		return nil, err
	}
	priv, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	clientPub := priv.PublicKey().Bytes() // 65 bytes uncompressed (0x04 || X || Y)
	clientNonce, err := randomBytes(32)
	if err != nil {
		return nil, err
	}
	proof := clientHelloMAC(psk, peerID, clientPub, clientNonce)
	return &E2EEClientHandshake{
		Hello: E2EEClientHello{
			V:           1,
			T:           "e2ee_hello",
			PeerID:      peerID,
			ClientPub:   B64URLEncode(clientPub),
			ClientNonce: B64URLEncode(clientNonce),
			ClientProof: B64URLEncode(proof),
		},
		peerID:      peerID,
		psk:         psk,
		priv:        priv,
		clientPub:   clientPub,
		clientNonce: clientNonce,
	}, nil
}

func (h *E2EEClientHandshake) ProcessServerHello(ack E2EEServerHello) (*E2EESession, E2EEClientFinish, string, error) {
	if ack.V != 1 || ack.T != "e2ee_hello_ack" {
		return nil, E2EEClientFinish{}, "", errors.New("unexpected E2EE server hello frame")
	}
	hostPubBytes, err := B64URLDecode(ack.HostPub)
	if err != nil || len(hostPubBytes) != 65 || hostPubBytes[0] != 0x04 {
		return nil, E2EEClientFinish{}, "", errors.New("invalid host P-256 public key")
	}
	hostNonce, err := B64URLDecode(ack.HostNonce)
	if err != nil || len(hostNonce) != 32 {
		return nil, E2EEClientFinish{}, "", errors.New("invalid host nonce")
	}
	hostProof, err := B64URLDecode(ack.HostProof)
	if err != nil {
		return nil, E2EEClientFinish{}, "", errors.New("invalid host proof")
	}
	hostPubKey, err := ecdh.P256().NewPublicKey(hostPubBytes)
	if err != nil {
		return nil, E2EEClientFinish{}, "", err
	}
	ecdhSecret, err := h.priv.ECDH(hostPubKey)
	if err != nil {
		return nil, E2EEClientFinish{}, "", err
	}
	th := handshakeTranscriptHash(h.peerID, h.clientPub, h.clientNonce, hostPubBytes, hostNonce)
	keys, err := deriveSessionKeys(ecdhSecret, h.psk, th)
	if err != nil {
		return nil, E2EEClientFinish{}, "", err
	}
	expectedHostProof := hmacSHA256(keys.hostConfirmKey, th)
	if !constantTimeEqual(expectedHostProof, hostProof) {
		return nil, E2EEClientFinish{}, "", errors.New("E2EE host authentication failed (possible MITM or wrong secret)")
	}
	clientFinishMac := hmacSHA256(keys.clientConfirmKey, th)
	finish := E2EEClientFinish{
		V:            1,
		T:            "e2ee_ready",
		ClientFinish: B64URLEncode(clientFinishMac),
	}
	return newE2EESession("client", h.peerID, keys), finish, ack.HostName, nil
}

// E2EEHostHandshake drives the host side of the 1-RTT authenticated ECDH handshake.
type E2EEHostHandshake struct {
	ServerHello E2EEServerHello
	PeerID      string
	PeerLabel   string

	session              *E2EESession
	expectedClientFinish []byte
}

func RespondE2EEHostHandshake(hello E2EEClientHello, lookup func(peerID string) (*PeerAuthLookupResult, error), hostName string) (*E2EEHostHandshake, error) {
	if hello.V != 1 || hello.T != "e2ee_hello" || hello.PeerID == "" {
		return nil, errors.New("malformed E2EE client hello")
	}
	peer, err := lookup(hello.PeerID)
	if err != nil {
		return nil, err
	}
	if peer == nil {
		return nil, errors.New("unknown or revoked peer")
	}
	psk, err := DerivePSK(peer.PeerID, peer.PeerSecret)
	if err != nil {
		return nil, err
	}
	clientPubBytes, err := B64URLDecode(hello.ClientPub)
	if err != nil || len(clientPubBytes) != 65 || clientPubBytes[0] != 0x04 {
		return nil, errors.New("invalid client P-256 public key")
	}
	clientNonce, err := B64URLDecode(hello.ClientNonce)
	if err != nil || len(clientNonce) != 32 {
		return nil, errors.New("invalid client nonce")
	}
	clientProof, err := B64URLDecode(hello.ClientProof)
	if err != nil {
		return nil, errors.New("invalid client proof")
	}
	expectedProof := clientHelloMAC(psk, peer.PeerID, clientPubBytes, clientNonce)
	if !constantTimeEqual(expectedProof, clientProof) {
		return nil, errors.New("E2EE client authentication failed")
	}
	clientPubKey, err := ecdh.P256().NewPublicKey(clientPubBytes)
	if err != nil {
		return nil, err
	}
	hostPriv, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	hostPubBytes := hostPriv.PublicKey().Bytes()
	hostNonce, err := randomBytes(32)
	if err != nil {
		return nil, err
	}
	ecdhSecret, err := hostPriv.ECDH(clientPubKey)
	if err != nil {
		return nil, err
	}
	th := handshakeTranscriptHash(peer.PeerID, clientPubBytes, clientNonce, hostPubBytes, hostNonce)
	keys, err := deriveSessionKeys(ecdhSecret, psk, th)
	if err != nil {
		return nil, err
	}
	hostProof := hmacSHA256(keys.hostConfirmKey, th)
	expectedFinish := hmacSHA256(keys.clientConfirmKey, th)
	return &E2EEHostHandshake{
		ServerHello: E2EEServerHello{
			V:         1,
			T:         "e2ee_hello_ack",
			HostPub:   B64URLEncode(hostPubBytes),
			HostNonce: B64URLEncode(hostNonce),
			HostProof: B64URLEncode(hostProof),
			HostName:  hostName,
		},
		PeerID:               peer.PeerID,
		PeerLabel:            peer.Label,
		session:              newE2EESession("host", peer.PeerID, keys),
		expectedClientFinish: expectedFinish,
	}, nil
}

func (h *E2EEHostHandshake) VerifyFinish(finish E2EEClientFinish) (*E2EESession, error) {
	if finish.V != 1 || finish.T != "e2ee_ready" {
		return nil, errors.New("malformed E2EE finish frame")
	}
	received, err := B64URLDecode(finish.ClientFinish)
	if err != nil {
		return nil, errors.New("invalid E2EE client finish")
	}
	if !constantTimeEqual(h.expectedClientFinish, received) {
		return nil, errors.New("E2EE client finish MAC mismatch")
	}
	return h.session, nil
}
