package wire

import "encoding/json"

// EngineRevision pins the wire protocol version shared 1:1 with Kephal Go
// (`internal/browser/protocol.go`).
const EngineRevision uint32 = 1

const (
	ModShift uint8 = 1 << 0
	ModCtrl  uint8 = 1 << 1
	ModAlt   uint8 = 1 << 2
	ModCmd   uint8 = 1 << 3
)

type PointerBtn string

const (
	PointerPrimary   PointerBtn = "primary"
	PointerSecondary PointerBtn = "secondary"
	PointerMiddle    PointerBtn = "middle"
)

type CursorKind string

const (
	CursorDefault      CursorKind = "default"
	CursorPointer      CursorKind = "pointer"
	CursorText         CursorKind = "text"
	CursorCrosshair    CursorKind = "crosshair"
	CursorResizeColumn CursorKind = "resize_column"
	CursorResizeRow    CursorKind = "resize_row"
	CursorGrab         CursorKind = "grab"
	CursorGrabbing     CursorKind = "grabbing"
	CursorNotAllowed   CursorKind = "not_allowed"
	CursorMove         CursorKind = "move"
)

type ContextKind struct {
	Kind      string `json:"kind"` // "default" | "private" | "preview"
	Workspace string `json:"workspace,omitempty"`
	Grant     string `json:"grant,omitempty"`
}

func DefaultContext() ContextKind { return ContextKind{Kind: "default"} }

type TabSnapshot struct {
	TabID        uint64      `json:"tab_id"`
	URL          string      `json:"url"`
	Title        string      `json:"title"`
	Loading      bool        `json:"loading"`
	CanGoBack    bool        `json:"can_go_back"`
	CanGoForward bool        `json:"can_go_forward"`
	Zoom         float64     `json:"zoom"`
	Cursor       CursorKind  `json:"cursor"`
	LoadError    string      `json:"load_error,omitempty"`
	Favicon      string      `json:"favicon,omitempty"`
	Context      ContextKind `json:"context,omitempty"`
	AgentDriven  bool        `json:"agent_driven,omitempty"`
	Document     uint64      `json:"document,omitempty"`
	Audible      bool        `json:"audible,omitempty"`
	Fullscreen   bool        `json:"fullscreen,omitempty"`
	Muted        bool        `json:"muted,omitempty"`
}

type PageDialog struct {
	ID          uint64 `json:"id"`
	Kind        string `json:"kind"` // "alert" | "confirm" | "prompt" | "leave"
	Origin      string `json:"origin,omitempty"`
	Message     string `json:"message,omitempty"`
	DefaultText string `json:"default_text,omitempty"`
}

type PageContextMenu struct {
	ID        uint64  `json:"id"`
	X         int32   `json:"x"`
	Y         int32   `json:"y"`
	Link      string  `json:"link,omitempty"`
	Image     string  `json:"image,omitempty"`
	Text      string  `json:"text,omitempty"`
	Edit      bool    `json:"edit,omitempty"`
	EditFlags *uint32 `json:"edit_flags,omitempty"`
}

type PageFilePicker struct {
	ID     uint64   `json:"id"`
	Mode   string   `json:"mode"`
	Name   string   `json:"name,omitempty"`
	Accept []string `json:"accept,omitempty"`
}

type PermissionPrompt struct {
	ID        uint64   `json:"id"`
	Origin    string   `json:"origin"`
	TopOrigin string   `json:"top_origin"`
	Kinds     []string `json:"kinds"`
	IsMedia   bool     `json:"is_media,omitempty"`
}

type DownloadFile struct {
	ID        string `json:"id"`
	TabID     uint64 `json:"tab_id"`
	Name      string `json:"name"`
	Mime      string `json:"mime"`
	Bytes     uint64 `json:"bytes"`
	Total     uint64 `json:"total,omitempty"`
	State     string `json:"state"`
	Path      string `json:"path"`
	SourceURL string `json:"source_url,omitempty"`
}

type HostMsg struct {
	Type string `json:"type"`

	// Hello
	PID          uint32 `json:"pid,omitempty"`
	Role         string `json:"role,omitempty"` // "control" | "surface"
	Prompts      bool   `json:"prompts,omitempty"`
	TabLifecycle bool   `json:"tab_lifecycle,omitempty"`
	ShmFrames    bool   `json:"shm_frames,omitempty"`
	Texture      string `json:"texture,omitempty"`
	TexturePort  string `json:"texture_port,omitempty"`

	// Tab addressing
	TabID  uint64   `json:"tab_id,omitempty"`
	TabIDs []uint64 `json:"tab_ids,omitempty"`

	// OpenTab / Navigate / Resize
	URL         string       `json:"url,omitempty"`
	WidthPt     float32      `json:"width_pt,omitempty"`
	HeightPt    float32      `json:"height_pt,omitempty"`
	Scale       float32      `json:"scale,omitempty"`
	Focused     bool         `json:"focused,omitempty"`
	Context     *ContextKind `json:"context,omitempty"`
	AgentDriven bool         `json:"agent_driven,omitempty"`
	Isolated    bool         `json:"isolated,omitempty"`
	KeepAlive   bool         `json:"keep_alive,omitempty"`

	// Lifecycle / Reload / Zoom / Theme / FPS
	Active      bool    `json:"active,omitempty"`
	Frozen      bool    `json:"frozen,omitempty"`
	IgnoreCache bool    `json:"ignore_cache,omitempty"`
	Factor      float64 `json:"factor,omitempty"`
	Dark        bool    `json:"dark,omitempty"`
	FPS         uint32  `json:"fps,omitempty"`
	Language    string  `json:"language,omitempty"`

	// Pointer & Keyboard & IME
	X float32 `json:"x,omitempty"`
	Y float32 `json:"y,omitempty"`
	// Wheel deltas are in DIPs, positive left/up (the CEF convention).
	DX       float32    `json:"dx,omitempty"`
	DY       float32    `json:"dy,omitempty"`
	Precise  bool       `json:"precise,omitempty"`
	Mods     uint8      `json:"mods,omitempty"`
	Leave    bool       `json:"leave,omitempty"`
	Button   PointerBtn `json:"button,omitempty"`
	Up       bool       `json:"up,omitempty"`
	Clicks   uint32     `json:"clicks,omitempty"`
	Down     bool       `json:"down,omitempty"`
	Repeat   bool       `json:"repeat,omitempty"`
	Raw      bool       `json:"raw,omitempty"`
	Physical string     `json:"physical,omitempty"`
	Text     string     `json:"text,omitempty"`
	Named    string     `json:"named,omitempty"`
	Commit   string     `json:"commit,omitempty"`
	Preedit  string     `json:"preedit,omitempty"`
	Caret    *int       `json:"caret,omitempty"`
	Cmd      string     `json:"cmd,omitempty"`

	// Find
	Query          string `json:"query,omitempty"`
	Forward        bool   `json:"forward,omitempty"`
	MatchCase      bool   `json:"match_case,omitempty"`
	FindNext       bool   `json:"find_next,omitempty"`
	ClearSelection bool   `json:"clear_selection,omitempty"`

	// CDP
	RequestID uint64         `json:"request_id,omitempty"`
	Method    string         `json:"method,omitempty"`
	Params    map[string]any `json:"params,omitempty"`
	SessionID string         `json:"session_id,omitempty"`

	// FrameRead ack
	Pool    uint64 `json:"pool,omitempty"`
	FrameID uint64 `json:"frame_id,omitempty"`

	// Dialog / Permission answers
	ID      uint64   `json:"id,omitempty"`
	Accept  bool     `json:"accept,omitempty"`
	Allow   bool     `json:"allow,omitempty"`
	Dismiss bool     `json:"dismiss,omitempty"`
	Persist bool     `json:"persist,omitempty"`
	Path    string   `json:"path,omitempty"`
	Paths   []string `json:"paths,omitempty"`
}

type EngineMsg struct {
	Type string `json:"type"`

	// Ready
	ChromiumMajor uint32 `json:"chromium_major,omitempty"`
	PID           uint32 `json:"pid,omitempty"`
	Revision      uint32 `json:"revision,omitempty"`
	ShmFrames     bool   `json:"shm_frames,omitempty"`
	TabLifecycle  bool   `json:"tab_lifecycle,omitempty"`
	Hibernation   bool   `json:"tab_hibernation,omitempty"`
	CEF           bool   `json:"cef,omitempty"`

	// Tab snapshots / lifecycle
	TabID  uint64        `json:"tab_id,omitempty"`
	Cursor CursorKind    `json:"cursor,omitempty"`
	Tab    *TabSnapshot  `json:"tab,omitempty"`
	Tabs   []TabSnapshot `json:"tabs,omitempty"`

	// Frame delivery
	Pool      uint64  `json:"pool,omitempty"`
	ShmName   string  `json:"shm_name,omitempty"`
	Slots     uint32  `json:"slots,omitempty"`
	Slot      uint32  `json:"slot,omitempty"`
	FrameID   uint64  `json:"frame_id,omitempty"`
	Width     uint32  `json:"width,omitempty"`
	Height    uint32  `json:"height,omitempty"`
	Scale     float32 `json:"scale,omitempty"`
	Stride    uint32  `json:"stride,omitempty"`
	SlotBytes uint64  `json:"slot_bytes,omitempty"`
	PixelFmt  string  `json:"pixel_fmt,omitempty"` // "rgba" | "bgra"
	BgraB64   string  `json:"bgra_b64,omitempty"`
	Texture   string  `json:"texture,omitempty"`
	Handle    uint64  `json:"handle,omitempty"`

	// Policy / Popups / Find / Prompts
	Reason      string            `json:"reason,omitempty"`
	URL         string            `json:"url,omitempty"`
	Background  bool              `json:"background,omitempty"`
	Count       uint32            `json:"count,omitempty"`
	ActiveMatch uint32            `json:"active_match,omitempty"`
	FinalUpdate bool              `json:"final_update,omitempty"`
	Dialog      *PageDialog       `json:"dialog,omitempty"`
	Permission  *PermissionPrompt `json:"request,omitempty"`
	ContextMenu *PageContextMenu  `json:"context_menu,omitempty"`
	FilePicker  *PageFilePicker   `json:"file_picker,omitempty"`
	File        *DownloadFile     `json:"file,omitempty"`
	ID          uint64            `json:"id,omitempty"`

	// CDP Response & Events
	RequestID uint64          `json:"request_id,omitempty"`
	OK        bool            `json:"ok,omitempty"`
	Result    json.RawMessage `json:"result,omitempty"`
	Method    string          `json:"method,omitempty"`
	Params    json.RawMessage `json:"params,omitempty"`
	SessionID string          `json:"session_id,omitempty"`
}
