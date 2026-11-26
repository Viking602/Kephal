package relay

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"net/url"
	"strings"
)

const (
	Version    = "0.1.0"
	Protocol   = 3
	E2EEWSPath = "/__vortex_e2ee__"
)

const (
	BinHChunk byte = 1 // agent -> relay: HTTP response body chunk
	BinHBody  byte = 2 // relay -> agent: HTTP request body chunk
	BinWBin   byte = 3 // both: binary WebSocket message
	BinWText  byte = 4 // both: UTF-8 text WebSocket message
)

// EncodeBinary encodes a binary outer relay frame: `[kind:u8][idLen:u8][id:utf8][payload]`.
func EncodeBinary(kind byte, id string, payload []byte) ([]byte, error) {
	if len(id) > 255 {
		return nil, errors.New("relay frame id too long")
	}
	out := make([]byte, 2+len(id)+len(payload))
	out[0] = kind
	out[1] = byte(len(id))
	copy(out[2:], id)
	copy(out[2+len(id):], payload)
	return out, nil
}

// DecodeBinary decodes a binary outer relay frame.
func DecodeBinary(raw []byte) (kind byte, id string, payload []byte, ok bool) {
	if len(raw) < 2 {
		return 0, "", nil, false
	}
	idLen := int(raw[1])
	if len(raw) < 2+idLen {
		return 0, "", nil, false
	}
	return raw[0], string(raw[2 : 2+idLen]), raw[2+idLen:], true
}

// NormalizeRelayHTTPURL normalizes an http(s) or ws(s) relay URL to an http(s) base URL without trailing slash.
func NormalizeRelayHTTPURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("relay URL is required")
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return "", fmt.Errorf("invalid relay URL: %w", err)
	}
	switch strings.ToLower(u.Scheme) {
	case "ws":
		u.Scheme = "http"
	case "wss":
		u.Scheme = "https"
	case "http", "https":
	default:
		return "", fmt.Errorf("unsupported relay URL scheme %q", u.Scheme)
	}
	if u.Host == "" {
		return "", errors.New("relay URL missing host")
	}
	return strings.TrimRight(u.String(), "/"), nil
}

// ToRelayWSURL converts a relay HTTP(S) URL and path into a WebSocket WS(S) URL.
func ToRelayWSURL(httpURL, path string) (string, error) {
	base, err := NormalizeRelayHTTPURL(httpURL)
	if err != nil {
		return "", err
	}
	wsBase := base
	if strings.HasPrefix(wsBase, "https://") {
		wsBase = "wss://" + strings.TrimPrefix(wsBase, "https://")
	} else if strings.HasPrefix(wsBase, "http://") {
		wsBase = "ws://" + strings.TrimPrefix(wsBase, "http://")
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return wsBase + path, nil
}

// SanitizeCloseCode clamps a WebSocket close code to RFC 6455 valid client/server values.
func SanitizeCloseCode(code int) int {
	if code == 1000 || (code >= 3000 && code <= 4999) {
		return code
	}
	return 1000
}

func randomBytes(n int) ([]byte, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return nil, err
	}
	return b, nil
}

func sha256Bytes(data []byte) []byte {
	sum := sha256.Sum256(data)
	return sum[:]
}

// SHA256Hex computes the lowercase 64-char SHA-256 hex digest of UTF-8 text.
func SHA256Hex(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}

func hmacSHA256(key, data []byte) []byte {
	mac := hmac.New(sha256.New, key)
	_, _ = mac.Write(data)
	return mac.Sum(nil)
}

// hkdfSHA256 implements RFC 5869 HKDF-Extract + HKDF-Expand with SHA-256.
func hkdfSHA256(ikm, salt, info []byte, length int) ([]byte, error) {
	if length <= 0 || length > 255*sha256.Size {
		return nil, fmt.Errorf("invalid HKDF length %d", length)
	}
	if len(salt) == 0 {
		salt = make([]byte, sha256.Size)
	}
	prk := hmacSHA256(salt, ikm)
	out := make([]byte, 0, length)
	var prev []byte
	for counter := byte(1); len(out) < length; counter++ {
		mac := hmac.New(sha256.New, prk)
		_, _ = mac.Write(prev)
		_, _ = mac.Write(info)
		_, _ = mac.Write([]byte{counter})
		prev = mac.Sum(nil)
		need := length - len(out)
		if need > len(prev) {
			need = len(prev)
		}
		out = append(out, prev[:need]...)
	}
	return out, nil
}

func aesGCMEncrypt(key, nonce, plaintext, aad []byte) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return gcm.Seal(nil, nonce, plaintext, aad), nil
}

func aesGCMDecrypt(key, nonce, ciphertext, aad []byte) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return gcm.Open(nil, nonce, ciphertext, aad)
}

// B64URLEncode encodes bytes using unpadded URL-safe Base64.
func B64URLEncode(b []byte) string {
	return base64.RawURLEncoding.EncodeToString(b)
}

// B64URLDecode decodes unpadded (or padded) URL-safe Base64.
func B64URLDecode(s string) ([]byte, error) {
	s = strings.TrimRight(strings.TrimSpace(s), "=")
	return base64.RawURLEncoding.DecodeString(s)
}

func constantTimeEqual(a, b []byte) bool {
	return len(a) == len(b) && subtle.ConstantTimeCompare(a, b) == 1
}

// DeriveSASCode derives a 6-digit Short Authentication String from a transcript hash.
func DeriveSASCode(hash []byte) string {
	if len(hash) < 4 {
		return "000000"
	}
	num := binary.BigEndian.Uint32(hash[:4])
	return fmt.Sprintf("%06d", num%1_000_000)
}

func concatBytes(slices ...[]byte) []byte {
	total := 0
	for _, s := range slices {
		total += len(s)
	}
	out := make([]byte, 0, total)
	for _, s := range slices {
		out = append(out, s...)
	}
	return out
}

func encodeU64LE(n uint64) []byte {
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], n)
	return b[:]
}

func encodeU64BE(n uint64) []byte {
	var b [8]byte
	binary.BigEndian.PutUint64(b[:], n)
	return b[:]
}
