package relay

import (
	"encoding/binary"
	"errors"
	"io"

	"github.com/MoeForge/moego/json"
)

// Inner multiplexer opcodes running inside AES-256-GCM E2EE records.
const (
	MuxHTTPReqHead byte = 1
	MuxHTTPReqBody byte = 2
	MuxHTTPReqEnd  byte = 3
	MuxHTTPResHead byte = 4
	MuxHTTPResBody byte = 5
	MuxHTTPResEnd  byte = 6
	MuxHTTPErr     byte = 7
	MuxHTTPCancel  byte = 8

	MuxWSOpen   byte = 10
	MuxWSOpened byte = 11
	MuxWSData   byte = 12
	MuxWSClose  byte = 13
	MuxWSErr    byte = 14

	MuxMsg byte = 20

	MuxStreamOpen   byte = 30
	MuxStreamOpened byte = 31
	MuxStreamData   byte = 32
	MuxStreamEnd    byte = 33
	MuxStreamErr    byte = 34

	MuxPing byte = 40
	MuxPong byte = 41
)

// MuxFrame represents a decoded inner E2EE multiplexer frame:
// `[type:u8][headerLen:u32BE][headerJson:utf8][payload]`.
type MuxFrame struct {
	Type    byte
	Header  map[string]any
	Payload []byte
}

func EncodeMuxFrame(typ byte, header any, payload []byte) ([]byte, error) {
	if header == nil {
		header = map[string]any{}
	}
	hdrBytes, err := json.Marshal(header)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 5+len(hdrBytes)+len(payload))
	out[0] = typ
	binary.BigEndian.PutUint32(out[1:5], uint32(len(hdrBytes)))
	copy(out[5:], hdrBytes)
	copy(out[5+len(hdrBytes):], payload)
	return out, nil
}

func DecodeMuxFrame(raw []byte) (MuxFrame, error) {
	if len(raw) < 5 {
		return MuxFrame{}, errors.New("mux frame too short")
	}
	typ := raw[0]
	hdrLen := binary.BigEndian.Uint32(raw[1:5])
	if uint64(5)+uint64(hdrLen) > uint64(len(raw)) {
		return MuxFrame{}, errors.New("mux frame header length exceeds buffer")
	}
	hdr := make(map[string]any)
	if err := json.Unmarshal(raw[5:5+hdrLen], &hdr); err != nil {
		return MuxFrame{}, err
	}
	payload := append([]byte(nil), raw[5+hdrLen:]...)
	return MuxFrame{Type: typ, Header: hdr, Payload: payload}, nil
}

func headerString(h map[string]any, key string) string {
	v, ok := h[key]
	if !ok || v == nil {
		return ""
	}
	s, _ := v.(string)
	return s
}

func headerBool(h map[string]any, key string) bool {
	v, ok := h[key]
	if !ok || v == nil {
		return false
	}
	b, _ := v.(bool)
	return b
}

func headerInt(h map[string]any, key string, def int) int {
	v, ok := h[key]
	if !ok || v == nil {
		return def
	}
	switch n := v.(type) {
	case float64:
		return int(n)
	case int:
		return n
	case int64:
		return int(n)
	default:
		return def
	}
}

func headerFloat64(h map[string]any, key string) float64 {
	v, ok := h[key]
	if !ok || v == nil {
		return 0
	}
	f, _ := v.(float64)
	return f
}

func headerStringMap(h map[string]any, key string) map[string]string {
	raw, ok := h[key].(map[string]any)
	if !ok {
		return nil
	}
	out := make(map[string]string, len(raw))
	for k, v := range raw {
		if s, ok := v.(string); ok {
			out[k] = s
		}
	}
	return out
}

func headerStringSlice(h map[string]any, key string) []string {
	raw, ok := h[key].([]any)
	if !ok {
		return nil
	}
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		if s, ok := item.(string); ok {
			out = append(out, s)
		}
	}
	return out
}

// E2EEMessage is a decoded custom E2EE message on a named channel.
type E2EEMessage struct {
	Channel     string
	ContentType string // "json" | "text" | "binary"
	Data        any
	Raw         []byte
	ID          string
	ReplyTo     string
}

// MessageOptions attaches optional correlation metadata to an E2EE message.
type MessageOptions struct {
	ID      string
	ReplyTo string
}

// VirtualWebSocket represents a bidirectional virtual WebSocket tunneled inside E2EE.
type VirtualWebSocket interface {
	ID() string
	Path() string
	SendText(text string) error
	SendBinary(data []byte) error
	Close(code int, reason string) error
	OnMessage(fn func(data []byte, isBinary bool))
	OnClose(fn func(code int, reason string))
	OnError(fn func(err error))
}

// VirtualStream represents a bidirectional E2EE byte stream on a named channel.
type VirtualStream interface {
	ID() string
	Channel() string
	Meta() map[string]any
	io.ReadWriteCloser
	Abort(message string) error
}
