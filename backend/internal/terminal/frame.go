package terminal

import "image"

// Color stores a default, indexed, or RGB terminal color.
type Color uint32

func IndexedColor(i int) Color { return Color(min(max(i, 0), 255) + 1) }
func RGBColor(r, g, b int) Color {
	return 1<<24 | Color(min(max(r, 0), 255)<<16) | Color(min(max(g, 0), 255)<<8) | Color(min(max(b, 0), 255))
}

func (c Color) Indexed() (int, bool) { return int(c) - 1, c > 0 && c <= 256 }
func (c Color) RGB() (r, g, b uint8, ok bool) {
	return uint8(c >> 16), uint8(c >> 8), uint8(c), c&(1<<24) != 0
}

type Attr uint8

const (
	Bold Attr = 1 << iota
	Faint
	Italic
	Underline
	Inverse
	Invisible
	Strike
)

type Style struct {
	Foreground Color `json:"fg,omitempty"`
	Background Color `json:"bg,omitempty"`
	Attr       Attr  `json:"a,omitempty"`
}

// Run is a span of cells in a row. Only single-width ASCII runs and blank
// cells are joined. A non-ASCII run is one complete grapheme.
type Run struct {
	Col   int    `json:"x,omitempty"`
	Width int    `json:"w"`
	Text  string `json:"t,omitempty"`
	Style Style  `json:"s,omitzero"`
}

type Row struct {
	ID      int64 `json:"id"`
	Index   int   `json:"i,omitempty"`
	Wrapped bool  `json:"wrap,omitempty"`
	// WrapWidth excludes right-edge padding before a wide glyph. Zero uses
	// the full grid width for a wrapped row.
	WrapWidth int   `json:"wrapWidth,omitempty"`
	Runs      []Run `json:"runs,omitempty"`
}

type Cursor struct {
	Col     int
	Row     int
	Visible bool
	Shape   int
}

// Layout is either a pane or a pair of panes. Vertical splits stack A and B.
type Layout struct {
	Pane     int     `json:"pane,omitempty"`
	Split    int     `json:"split,omitempty"`
	Vertical bool    `json:"vertical,omitempty"`
	Ratio    float64 `json:"ratio,omitempty"`
	A        *Layout `json:"a,omitempty"`
	B        *Layout `json:"b,omitempty"`
}

type Image struct {
	ID     int64
	Width  int
	Height int
	Data   []byte `json:",omitempty"` // PNG (populated lazily when streaming over IPC)
	Pix    []byte `json:"-"`          // Raw NRGBA pixels (4*Width*Height) for zero-encode in-process rendering
}

func (img Image) PNGData() ([]byte, error) {
	if len(img.Data) > 0 {
		return img.Data, nil
	}
	if img.Width > 0 && img.Height > 0 && len(img.Pix) == 4*img.Width*img.Height {
		return pngData(&image.NRGBA{
			Pix:    img.Pix,
			Stride: 4 * img.Width,
			Rect:   image.Rect(0, 0, img.Width, img.Height),
		})
	}
	return nil, nil
}

type Placement struct {
	ImageID                                     int64
	RowID                                       int64
	Col                                         int
	Cols                                        int
	Rows                                        int
	X, Y                                        int
	Width                                       int
	Height                                      int
	Z                                           int
	SourceX, SourceY, SourceWidth, SourceHeight int
}

type PaneFrame struct {
	ID              int
	Size            Size
	Cursor               Cursor
	Title                string `json:",omitempty"`
	Cwd                  string `json:",omitempty"`
	Location             string `json:",omitempty"`
	RemoteTarget         string `json:",omitempty"`
	Rows                 []Row  `json:",omitempty"`
	History         []Row  `json:",omitempty"`
	HistoryStart    int64
	HistoryEnd      int64
	Alternate       bool
	MouseTracking   bool
	GraphicsChanged      bool
	Placements           []Placement     `json:",omitempty"`
	Images               []Image         `json:",omitempty"`
	ImageIDs             []int64         `json:",omitempty"`
	ProgramStatusChanged bool            `json:",omitempty"`
	ProgramStatuses      []ProgramStatus `json:",omitempty"`
	Ended                bool
	ExitCode             int
}

type Frame struct {
	Sequence     int64
	BaseSequence int64
	Active       int
	Layout       *Layout     `json:",omitempty"`
	Panes        []PaneFrame `json:",omitempty"`
}
