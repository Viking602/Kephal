package relay

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"net/url"
	"strings"
	"time"

	"rsc.io/qr"
)

const (
	crockfordAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	QRScheme          = "vortex-relay"
)

// GeneratePairingCode generates a Crockford Base32 short pairing code (default 2x4 -> "XXXX-XXXX").
func GeneratePairingCode(groups, groupLen int) (string, error) {
	if groups <= 0 {
		groups = 2
	}
	if groupLen <= 0 {
		groupLen = 4
	}
	total := groups * groupLen
	rnd, err := randomBytes(total)
	if err != nil {
		return "", err
	}
	var b strings.Builder
	b.Grow(total + groups - 1)
	for i := 0; i < total; i++ {
		if i > 0 && i%groupLen == 0 {
			b.WriteByte('-')
		}
		b.WriteByte(crockfordAlphabet[rnd[i]&31])
	}
	return b.String(), nil
}

// NormalizePairingCode canonicalizes a user-typed pairing code (case-insensitive, Crockford typo-tolerant).
func NormalizePairingCode(input string) (string, error) {
	var b strings.Builder
	for _, r := range strings.ToUpper(input) {
		switch r {
		case ' ', '\t', '\n', '\r', '-', '_':
			continue
		case 'O':
			b.WriteByte('0')
		case 'I', 'L':
			b.WriteByte('1')
		default:
			if r > 127 || !strings.ContainsRune(crockfordAlphabet, r) {
				return "", fmt.Errorf("invalid character %q in pairing code", r)
			}
			b.WriteRune(r)
		}
	}
	cleaned := b.String()
	if len(cleaned) < 6 || len(cleaned) > 32 {
		return "", errors.New("invalid pairing code length")
	}
	return cleaned, nil
}

// DerivePairingSlot computes the 64-hex rendezvous slot ID sent to PairingDO.
func DerivePairingSlot(pairingCode string) (string, error) {
	normalized, err := NormalizePairingCode(pairingCode)
	if err != nil {
		return "", err
	}
	return SHA256Hex("vortex-relay/pair-slot/v1:" + normalized), nil
}

// HostTunnelIdentity is stored locally on the Host PC (never sent in full to the relay).
type HostTunnelIdentity struct {
	Version          int    `json:"version"`
	HostTunnelSecret string `json:"hostTunnelSecret"`
	RoutingToken     string `json:"routingToken"`
	TokenHash        string `json:"tokenHash"`
	HostFingerprint  string `json:"hostFingerprint"`
}

// GenerateHostTunnelIdentity derives a persistent tunnel identity from a random or existing 32-byte secret.
func GenerateHostTunnelIdentity(existingSecret string) (*HostTunnelIdentity, error) {
	var secretBytes []byte
	var err error
	if strings.TrimSpace(existingSecret) != "" {
		secretBytes, err = B64URLDecode(existingSecret)
		if err != nil {
			return nil, err
		}
	} else {
		secretBytes, err = randomBytes(32)
		if err != nil {
			return nil, err
		}
	}
	if len(secretBytes) != 32 {
		return nil, errors.New("hostTunnelSecret must be 32 bytes")
	}
	routingBytes, err := hkdfSHA256(secretBytes, []byte("vortex-relay/tunnel-salt/v1"), []byte("vortex-relay/routing-token/v1"), 32)
	if err != nil {
		return nil, err
	}
	routingToken := B64URLEncode(routingBytes)
	tokenHash := SHA256Hex(routingToken)
	fp := hex.EncodeToString(sha256Bytes(secretBytes))[:16]
	return &HostTunnelIdentity{
		Version:          1,
		HostTunnelSecret: B64URLEncode(secretBytes),
		RoutingToken:     routingToken,
		TokenHash:        tokenHash,
		HostFingerprint:  fp,
	}, nil
}

// PeerCredential is the long-term zero-account E2EE credential stored on paired clients.
type PeerCredential struct {
	Version         int    `json:"version"`
	Mode            string `json:"mode"` // "paired" | "static"
	RelayURL        string `json:"relayUrl"`
	RoutingToken    string `json:"routingToken"`
	PeerID          string `json:"peerId"`
	PeerSecret      string `json:"peerSecret"`
	HostName        string `json:"hostName,omitempty"`
	HostFingerprint string `json:"hostFingerprint,omitempty"`
	CreatedAt       string `json:"createdAt"`
}

// CreatePeerCredential generates a fresh per-peer 256-bit E2EE credential.
func CreatePeerCredential(relayURL, routingToken, hostName, hostFingerprint string) (*PeerCredential, error) {
	normRelay, err := NormalizeRelayHTTPURL(relayURL)
	if err != nil {
		return nil, err
	}
	pidBytes, err := randomBytes(12)
	if err != nil {
		return nil, err
	}
	secretBytes, err := randomBytes(32)
	if err != nil {
		return nil, err
	}
	return &PeerCredential{
		Version:         1,
		Mode:            "paired",
		RelayURL:        normRelay,
		RoutingToken:    routingToken,
		PeerID:          "p_" + B64URLEncode(pidBytes),
		PeerSecret:      B64URLEncode(secretBytes),
		HostName:        hostName,
		HostFingerprint: hostFingerprint,
		CreatedAt:       time.Now().UTC().Format(time.RFC3339Nano),
	}, nil
}

// GenerateStaticConnectCode generates a 256-bit static connect code.
func GenerateStaticConnectCode() (string, error) {
	b, err := randomBytes(32)
	if err != nil {
		return "", err
	}
	return B64URLEncode(b), nil
}

// DeriveStaticCredential deterministically derives a PeerCredential and tokenHash from a static connect code.
func DeriveStaticCredential(relayURL, connectCode, hostName string) (*PeerCredential, string, error) {
	normRelay, err := NormalizeRelayHTTPURL(relayURL)
	if err != nil {
		return nil, "", err
	}
	raw, err := B64URLDecode(connectCode)
	if err != nil || len(raw) < 16 {
		return nil, "", errors.New("static connect code must be at least 128 bits")
	}
	salt := []byte("vortex-relay/static-salt/v1")
	routingBytes, err := hkdfSHA256(raw, salt, []byte("routing-token"), 32)
	if err != nil {
		return nil, "", err
	}
	peerIDBytes, err := hkdfSHA256(raw, salt, []byte("peer-id"), 12)
	if err != nil {
		return nil, "", err
	}
	peerSecretBytes, err := hkdfSHA256(raw, salt, []byte("peer-secret"), 32)
	if err != nil {
		return nil, "", err
	}
	routingToken := B64URLEncode(routingBytes)
	tokenHash := SHA256Hex(routingToken)
	fp := hex.EncodeToString(sha256Bytes(raw))[:16]
	return &PeerCredential{
		Version:         1,
		Mode:            "static",
		RelayURL:        normRelay,
		RoutingToken:    routingToken,
		PeerID:          "static_" + B64URLEncode(peerIDBytes),
		PeerSecret:      B64URLEncode(peerSecretBytes),
		HostName:        hostName,
		HostFingerprint: fp,
		CreatedAt:       time.Now().UTC().Format(time.RFC3339Nano),
	}, tokenHash, nil
}

// BuildPairQRURI builds `vortex-relay://pair?v=1&r=...&c=...[&n=...]`.
func BuildPairQRURI(relayURL, pairingCode, hostName string) (string, error) {
	normRelay, err := NormalizeRelayHTTPURL(relayURL)
	if err != nil {
		return "", err
	}
	q := url.Values{}
	q.Set("v", "1")
	q.Set("r", normRelay)
	q.Set("c", pairingCode)
	if strings.TrimSpace(hostName) != "" {
		q.Set("n", strings.TrimSpace(hostName))
	}
	return fmt.Sprintf("%s://pair?%s", QRScheme, q.Encode()), nil
}

// BuildConnectQRURI builds `vortex-relay://connect?v=1&r=...&k=...[&n=...]`.
func BuildConnectQRURI(relayURL, connectCode, hostName string) (string, error) {
	normRelay, err := NormalizeRelayHTTPURL(relayURL)
	if err != nil {
		return "", err
	}
	q := url.Values{}
	q.Set("v", "1")
	q.Set("r", normRelay)
	q.Set("k", connectCode)
	if strings.TrimSpace(hostName) != "" {
		q.Set("n", strings.TrimSpace(hostName))
	}
	return fmt.Sprintf("%s://connect?%s", QRScheme, q.Encode()), nil
}

// BuildDirectCredentialQRURI builds `vortex-relay://cred?v=1&r=...&rt=...&pid=...&ps=...`.
func BuildDirectCredentialQRURI(cred *PeerCredential) (string, error) {
	normRelay, err := NormalizeRelayHTTPURL(cred.RelayURL)
	if err != nil {
		return "", err
	}
	q := url.Values{}
	q.Set("v", "1")
	q.Set("r", normRelay)
	q.Set("rt", cred.RoutingToken)
	q.Set("pid", cred.PeerID)
	q.Set("ps", cred.PeerSecret)
	if cred.HostName != "" {
		q.Set("n", cred.HostName)
	}
	if cred.HostFingerprint != "" {
		q.Set("fp", cred.HostFingerprint)
	}
	return fmt.Sprintf("%s://cred?%s", QRScheme, q.Encode()), nil
}

// ParsedQRURI represents a parsed vortex-relay:// URI.
type ParsedQRURI struct {
	Kind        string // "pair" | "connect" | "cred"
	Version     int
	RelayURL    string
	PairingCode string
	ConnectCode string
	HostName    string
	Credential  *PeerCredential
}

// ParseQRURI parses a `vortex-relay://` pair, connect, or cred URI.
func ParseQRURI(raw string) (*ParsedQRURI, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return nil, fmt.Errorf("invalid QR URI: %w", err)
	}
	if !strings.EqualFold(u.Scheme, QRScheme) {
		return nil, fmt.Errorf("unsupported QR scheme: %s", u.Scheme)
	}
	kind := u.Host
	if kind == "" {
		kind = strings.TrimLeft(u.Path, "/")
	}
	q := u.Query()
	if v := q.Get("v"); v != "" && v != "1" {
		return nil, fmt.Errorf("unsupported QR version: %s", v)
	}
	relayRaw := q.Get("r")
	if relayRaw == "" {
		return nil, errors.New("QR URI missing relay URL (r)")
	}
	normRelay, err := NormalizeRelayHTTPURL(relayRaw)
	if err != nil {
		return nil, err
	}
	hostName := q.Get("n")
	switch kind {
	case "pair":
		code := q.Get("c")
		if code == "" {
			return nil, errors.New("pair QR URI missing pairing code (c)")
		}
		if _, err := NormalizePairingCode(code); err != nil {
			return nil, err
		}
		return &ParsedQRURI{
			Kind:        "pair",
			Version:     1,
			RelayURL:    normRelay,
			PairingCode: code,
			HostName:    hostName,
		}, nil
	case "connect":
		code := q.Get("k")
		if code == "" {
			return nil, errors.New("connect QR URI missing connect code (k)")
		}
		return &ParsedQRURI{
			Kind:        "connect",
			Version:     1,
			RelayURL:    normRelay,
			ConnectCode: code,
			HostName:    hostName,
		}, nil
	case "cred":
		rt, pid, ps := q.Get("rt"), q.Get("pid"), q.Get("ps")
		if rt == "" || pid == "" || ps == "" {
			return nil, errors.New("credential QR URI missing rt/pid/ps")
		}
		return &ParsedQRURI{
			Kind:     "cred",
			Version:  1,
			RelayURL: normRelay,
			HostName: hostName,
			Credential: &PeerCredential{
				Version:         1,
				Mode:            "paired",
				RelayURL:        normRelay,
				RoutingToken:    rt,
				PeerID:          pid,
				PeerSecret:      ps,
				HostName:        hostName,
				HostFingerprint: q.Get("fp"),
				CreatedAt:       time.Now().UTC().Format(time.RFC3339Nano),
			},
		}, nil
	default:
		return nil, fmt.Errorf("unknown QR URI action: %s", kind)
	}
}

// RenderQRPNG encodes content into a crisp white-margined PNG byte slice suitable for desktop & mobile UI.
func RenderQRPNG(content string, targetPx int) ([]byte, error) {
	code, err := qr.Encode(content, qr.M)
	if err != nil {
		return nil, err
	}
	const quiet = 2
	modules := code.Size + quiet*2
	if targetPx <= 0 {
		targetPx = 320
	}
	scale := max(targetPx/modules, 4)
	imgSize := modules * scale
	img := image.NewRGBA(image.Rect(0, 0, imgSize, imgSize))
	white := color.RGBA{R: 255, G: 255, B: 255, A: 255}
	black := color.RGBA{R: 15, G: 23, B: 42, A: 255}
	for y := 0; y < imgSize; y++ {
		for x := 0; x < imgSize; x++ {
			img.SetRGBA(x, y, white)
		}
	}
	for my := 0; my < code.Size; my++ {
		for mx := 0; mx < code.Size; mx++ {
			if !code.Black(mx, my) {
				continue
			}
			px0 := (mx + quiet) * scale
			py0 := (my + quiet) * scale
			for dy := 0; dy < scale; dy++ {
				for dx := 0; dx < scale; dx++ {
					img.SetRGBA(px0+dx, py0+dy, black)
				}
			}
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// RenderQRDataURL returns a `data:image/png;base64,...` URL.
func RenderQRDataURL(content string, targetPx int) (string, error) {
	b, err := RenderQRPNG(content, targetPx)
	if err != nil {
		return "", err
	}
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(b), nil
}

// RenderQRSVG renders content as a standalone SVG string.
func RenderQRSVG(content string) (string, error) {
	code, err := qr.Encode(content, qr.M)
	if err != nil {
		return "", err
	}
	const quiet = 2
	dim := code.Size + quiet*2
	var b strings.Builder
	fmt.Fprintf(&b, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" shape-rendering="crispEdges">`, dim, dim)
	fmt.Fprintf(&b, `<rect width="%d" height="%d" fill="#ffffff"/>`, dim, dim)
	b.WriteString(`<path fill="#0f172a" d="`)
	for y := 0; y < code.Size; y++ {
		for x := 0; x < code.Size; x++ {
			if code.Black(x, y) {
				fmt.Fprintf(&b, "M%d %dh1v1h-1z", x+quiet, y+quiet)
			}
		}
	}
	b.WriteString(`"/></svg>`)
	return b.String(), nil
}

// RenderQRTerminal renders a compact UTF-8 half-block QR code for terminal output.
func RenderQRTerminal(content string) (string, error) {
	code, err := qr.Encode(content, qr.M)
	if err != nil {
		return "", err
	}
	const quiet = 2
	dim := code.Size + quiet*2
	at := func(x, y int) bool {
		mx, my := x-quiet, y-quiet
		if mx < 0 || my < 0 || mx >= code.Size || my >= code.Size {
			return false
		}
		return code.Black(mx, my)
	}
	var b strings.Builder
	for y := 0; y < dim; y += 2 {
		for x := 0; x < dim; x++ {
			top := at(x, y)
			bot := y+1 < dim && at(x, y+1)
			switch {
			case top && bot:
				b.WriteRune(' ')
			case top && !bot:
				b.WriteRune('▄')
			case !top && bot:
				b.WriteRune('▀')
			default:
				b.WriteRune('█')
			}
		}
		b.WriteByte('\n')
	}
	return b.String(), nil
}
