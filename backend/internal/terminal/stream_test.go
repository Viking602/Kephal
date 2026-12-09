package terminal

import (
	"bytes"
	"encoding/json"
	"testing"
)

func TestTerminalImageChunks(t *testing.T) {
	data := bytes.Repeat([]byte{42, 255, 0}, imageChunkSize)
	frame := Frame{Sequence: 7, Panes: []PaneFrame{{ID: 1, Images: []Image{{ID: 8, Width: 512, Height: 512, Data: data}}}}}
	var reader StreamReader
	var received *Frame
	count := 0
	if err := frame.WriteUpdates(func(update any) error {
		count++
		payload, err := json.Marshal(update)
		if err != nil {
			return err
		}
		received, err = reader.Read(payload)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if count != 4 || received == nil || received.Sequence != 7 || len(received.Panes[0].Images) != 1 ||
		!bytes.Equal(received.Panes[0].Images[0].Data, data) || len(frame.Panes[0].Images) != 1 {
		t.Fatal("image did not survive the stream round trip")
	}
}
