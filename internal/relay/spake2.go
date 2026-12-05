package relay

import (
	"crypto/elliptic"
	"encoding/hex"
	"errors"
	"math/big"
)

// RFC 9382 SPAKE2 over NIST P-256 (secp256r1).
// Bit-for-bit wire-compatible with kephal-relay/src/crypto/spake2.ts.

const (
	spake2MCompressedHex = "02886e2f97ace46e55ba9dd7242579f2993b64e16ef3dcab95afd497333d8fa12f"
	spake2NCompressedHex = "03d8bbd6c639c62937b04d997f38c3770719c629d7014d49a24b4f98baa1292b49"
)

type affinePoint struct {
	x, y *big.Int
	inf  bool
}

var (
	p256Curve = elliptic.P256()
	p256P     = p256Curve.Params().P
	p256N     = p256Curve.Params().N
	p256B     = p256Curve.Params().B
	p256A     = new(big.Int).Sub(p256P, big.NewInt(3))
	p256Exp   = new(big.Int).Rsh(new(big.Int).Add(p256P, big.NewInt(1)), 2) // (P+1)/4
	p256G     = affinePoint{x: new(big.Int).Set(p256Curve.Params().Gx), y: new(big.Int).Set(p256Curve.Params().Gy)}
	spake2M   = mustDecodeCompressedP256Hex(spake2MCompressedHex)
	spake2N   = mustDecodeCompressedP256Hex(spake2NCompressedHex)
)

func mustDecodeCompressedP256Hex(h string) affinePoint {
	b, err := hex.DecodeString(h)
	if err != nil {
		panic(err)
	}
	pt, err := decodePointCompressedP256(b)
	if err != nil {
		panic(err)
	}
	return pt
}

func modP(v *big.Int) *big.Int {
	r := new(big.Int).Mod(v, p256P)
	if r.Sign() < 0 {
		r.Add(r, p256P)
	}
	return r
}

func encodePointCompressedP256(pt affinePoint) ([]byte, error) {
	if pt.inf || pt.x == nil || pt.y == nil {
		return nil, errors.New("cannot encode point at infinity")
	}
	out := make([]byte, 33)
	if pt.y.Bit(0) == 0 {
		out[0] = 0x02
	} else {
		out[0] = 0x03
	}
	pt.x.FillBytes(out[1:33])
	return out, nil
}

func decodePointCompressedP256(b []byte) (affinePoint, error) {
	if len(b) != 33 || (b[0] != 0x02 && b[0] != 0x03) {
		return affinePoint{}, errors.New("invalid compressed P-256 point")
	}
	x := new(big.Int).SetBytes(b[1:33])
	if x.Cmp(p256P) >= 0 {
		return affinePoint{}, errors.New("P-256 point x out of field")
	}
	// rhs = x^3 + A*x + B mod P
	x2 := modP(new(big.Int).Mul(x, x))
	x3 := modP(new(big.Int).Mul(x2, x))
	ax := modP(new(big.Int).Mul(p256A, x))
	rhs := modP(new(big.Int).Add(new(big.Int).Add(x3, ax), p256B))

	yCand := new(big.Int).Exp(rhs, p256Exp, p256P)
	if modP(new(big.Int).Mul(yCand, yCand)).Cmp(rhs) != 0 {
		return affinePoint{}, errors.New("point is not on P-256 curve")
	}
	wantOdd := b[0] == 0x03
	y := yCand
	if (yCand.Bit(0) == 1) != wantOdd {
		y = modP(new(big.Int).Neg(yCand))
	}
	if !p256Curve.IsOnCurve(x, y) {
		return affinePoint{}, errors.New("point failed P-256 curve validation")
	}
	return affinePoint{x: x, y: y}, nil
}

func pointNegP256(pt affinePoint) affinePoint {
	if pt.inf {
		return pt
	}
	return affinePoint{x: new(big.Int).Set(pt.x), y: modP(new(big.Int).Neg(pt.y))}
}

func pointAddP256(a, b affinePoint) affinePoint {
	if a.inf {
		return b
	}
	if b.inf {
		return a
	}
	if a.x.Cmp(b.x) == 0 && modP(new(big.Int).Add(a.y, b.y)).Sign() == 0 {
		return affinePoint{inf: true}
	}
	rx, ry := p256Curve.Add(a.x, a.y, b.x, b.y)
	if rx.Sign() == 0 && ry.Sign() == 0 {
		return affinePoint{inf: true}
	}
	return affinePoint{x: rx, y: ry}
}

func scalarMultP256(k *big.Int, pt affinePoint) affinePoint {
	s := new(big.Int).Mod(k, p256N)
	if s.Sign() == 0 || pt.inf {
		return affinePoint{inf: true}
	}
	var kb [32]byte
	s.FillBytes(kb[:])
	rx, ry := p256Curve.ScalarMult(pt.x, pt.y, kb[:])
	if rx.Sign() == 0 && ry.Sign() == 0 {
		return affinePoint{inf: true}
	}
	return affinePoint{x: rx, y: ry}
}

func randomP256Scalar() (*big.Int, error) {
	raw, err := randomBytes(48)
	if err != nil {
		return nil, err
	}
	nMinus1 := new(big.Int).Sub(p256N, big.NewInt(1))
	s := new(big.Int).SetBytes(raw)
	s.Mod(s, nMinus1)
	s.Add(s, big.NewInt(1))
	return s, nil
}

func deriveSpake2W(password, ctx string) (*big.Int, []byte, error) {
	okm, err := hkdfSHA256([]byte(password), []byte("kephal-relay/spake2-w/v1"), []byte(ctx), 48)
	if err != nil {
		return nil, nil, err
	}
	nMinus1 := new(big.Int).Sub(p256N, big.NewInt(1))
	w := new(big.Int).SetBytes(okm)
	w.Mod(w, nMinus1)
	w.Add(w, big.NewInt(1))
	wBytes := make([]byte, 32)
	w.FillBytes(wBytes)
	return w, wBytes, nil
}

func lvEncode(b []byte) []byte {
	return concatBytes(encodeU64LE(uint64(len(b))), b)
}

// Spake2Role identifies the SPAKE2 endpoint role ("host" uses M, "client" uses N).
type Spake2Role string

const (
	Spake2RoleHost   Spake2Role = "host"
	Spake2RoleClient Spake2Role = "client"
)

// Spake2Result holds the derived session key, mutual confirmation MACs, and 6-digit SAS.
type Spake2Result struct {
	SessionKey    []byte
	HostConfirm   []byte
	ClientConfirm []byte
	SAS           string
}

// Spake2Session runs one RFC 9382 SPAKE2 P-256 key exchange.
type Spake2Session struct {
	Role        Spake2Role
	PublicShare []byte

	scalar   *big.Int
	w        *big.Int
	wBytes   []byte
	idHost   []byte
	idClient []byte
}

// NewSpake2Session initializes a SPAKE2 session with default Kephal identifiers.
func NewSpake2Session(role Spake2Role, password string) (*Spake2Session, error) {
	return NewSpake2SessionWithContext(role, password, "kephal-relay-pair-v1", "kephal-host", "kephal-client")
}

// NewSpake2SessionWithContext initializes a SPAKE2 session with explicit context/identity strings.
func NewSpake2SessionWithContext(role Spake2Role, password, ctxStr, idHost, idClient string) (*Spake2Session, error) {
	w, wBytes, err := deriveSpake2W(password, ctxStr)
	if err != nil {
		return nil, err
	}
	scalar, err := randomP256Scalar()
	if err != nil {
		return nil, err
	}
	maskPoint := spake2M
	if role == Spake2RoleClient {
		maskPoint = spake2N
	}
	sharePoint := pointAddP256(scalarMultP256(scalar, p256G), scalarMultP256(w, maskPoint))
	if sharePoint.inf {
		return nil, errors.New("degenerate SPAKE2 public share")
	}
	pub, err := encodePointCompressedP256(sharePoint)
	if err != nil {
		return nil, err
	}
	return &Spake2Session{
		Role:        role,
		PublicShare: pub,
		scalar:      scalar,
		w:           w,
		wBytes:      wBytes,
		idHost:      []byte(idHost),
		idClient:    []byte(idClient),
	}, nil
}

// Finish completes the SPAKE2 exchange given the peer's 33-byte compressed public share.
func (s *Spake2Session) Finish(peerShare []byte) (*Spake2Result, error) {
	peerPoint, err := decodePointCompressedP256(peerShare)
	if err != nil {
		return nil, err
	}
	peerMask := spake2N
	if s.Role == Spake2RoleClient {
		peerMask = spake2M
	}
	unmasked := pointAddP256(peerPoint, pointNegP256(scalarMultP256(s.w, peerMask)))
	if unmasked.inf {
		return nil, errors.New("invalid SPAKE2 peer share")
	}
	shared := scalarMultP256(s.scalar, unmasked)
	if shared.inf {
		return nil, errors.New("invalid SPAKE2 shared point")
	}
	kBytes, err := encodePointCompressedP256(shared)
	if err != nil {
		return nil, err
	}

	pA, pB := s.PublicShare, peerShare
	if s.Role == Spake2RoleClient {
		pA, pB = peerShare, s.PublicShare
	}
	transcript := concatBytes(
		lvEncode(s.idHost),
		lvEncode(s.idClient),
		lvEncode(pA),
		lvEncode(pB),
		lvEncode(kBytes),
		lvEncode(s.wBytes),
	)
	ttHash := sha256Bytes(transcript)
	keyMaterial, err := hkdfSHA256(ttHash, []byte("kephal-relay/spake2-keys/v1"), []byte("session-and-confirmation"), 96)
	if err != nil {
		return nil, err
	}
	sessionKey := append([]byte(nil), keyMaterial[0:32]...)
	kcHost := keyMaterial[32:64]
	kcClient := keyMaterial[64:96]

	hostConfirm := hmacSHA256(kcHost, concatBytes([]byte("host-confirm:"), ttHash))
	clientConfirm := hmacSHA256(kcClient, concatBytes([]byte("client-confirm:"), ttHash))
	return &Spake2Result{
		SessionKey:    sessionKey,
		HostConfirm:   hostConfirm,
		ClientConfirm: clientConfirm,
		SAS:           DeriveSASCode(ttHash),
	}, nil
}

// VerifySpake2Confirmation compares confirmation MACs in constant time.
func VerifySpake2Confirmation(expected, received []byte) bool {
	return constantTimeEqual(expected, received)
}
