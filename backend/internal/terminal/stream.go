package terminal

import (
	"errors"

	"github.com/MoeForge/moego/json"
)

const imageChunkSize = 256 << 10

type frameUpdate struct {
	Frame *Frame      `json:"frame,omitempty"`
	Image *imageChunk `json:"image,omitempty"`
}

type imageChunk struct {
	Pane   int
	Offset int
	Total  int
	Image
}

// WriteUpdates sends image bytes before the frame that references them.
// Emitting a chunk synchronously lets the receiver apply backpressure.
func (f Frame) WriteUpdates(emit func(any) error) error {
	for _, pane := range f.Panes {
		for _, img := range pane.Images {
			pngBytes, err := img.PNGData()
			if err != nil {
				return err
			}
			for offset := 0; offset < len(pngBytes); offset += imageChunkSize {
				part := img
				part.Pix = nil
				part.Data = pngBytes[offset:min(offset+imageChunkSize, len(pngBytes))]
				if err := emit(frameUpdate{Image: &imageChunk{Pane: pane.ID, Offset: offset, Total: len(pngBytes), Image: part}}); err != nil {
					return err
				}
			}
		}
	}
	f.Panes = append([]PaneFrame(nil), f.Panes...)
	for i := range f.Panes {
		f.Panes[i].Images = nil
	}
	return emit(frameUpdate{Frame: &f})
}

// StreamReader accumulates the assets of one frame. Start a fresh reader
// when reconnecting, since the connection can end during an image upload.
type StreamReader struct {
	assets  map[int][]Image
	pending *imageChunk
	bytes   int
}

func (r *StreamReader) Read(payload []byte) (*Frame, error) {
	var update frameUpdate
	if err := json.Unmarshal(payload, &update); err != nil {
		return nil, err
	}
	switch {
	case update.Image != nil && update.Frame == nil:
		return nil, r.readImage(update.Image)
	case update.Frame != nil && update.Image == nil && r.pending == nil:
		for i := range update.Frame.Panes {
			p := &update.Frame.Panes[i]
			p.Images = r.assets[p.ID]
			delete(r.assets, p.ID)
		}
		if len(r.assets) == 0 {
			*r = StreamReader{}
			return update.Frame, nil
		}
	}
	return nil, errors.New("invalid terminal stream frame")
}

func (r *StreamReader) readImage(chunk *imageChunk) error {
	if chunk.Pane < 1 || chunk.ID < 1 || !validImageSize(chunk.Width, chunk.Height) ||
		len(chunk.Data) == 0 || len(chunk.Data) > imageChunkSize || chunk.Total > graphicsBudget ||
		chunk.Offset < 0 || chunk.Total < chunk.Offset || len(chunk.Data) > chunk.Total-chunk.Offset {
		return errors.New("invalid terminal image chunk")
	}
	if r.pending == nil && chunk.Offset == 0 && r.bytes+chunk.Total <= maxSessionPanes*graphicsBudget {
		p := *chunk
		p.Data = make([]byte, 0, chunk.Total)
		r.pending = &p
		r.bytes += chunk.Total
	}
	p := r.pending
	if p == nil || p.Pane != chunk.Pane || p.ID != chunk.ID || p.Total != chunk.Total ||
		p.Width != chunk.Width || p.Height != chunk.Height || len(p.Data) != chunk.Offset {
		return errors.New("out-of-order terminal image chunk")
	}
	p.Data = append(p.Data, chunk.Data...)
	if len(p.Data) == p.Total {
		if r.assets == nil {
			r.assets = make(map[int][]Image)
		}
		r.assets[p.Pane] = append(r.assets[p.Pane], p.Image)
		r.pending = nil
	}
	return nil
}
