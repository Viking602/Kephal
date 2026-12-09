package embedded

import (
	"encoding/json"
	"image"
	"net"
	"testing"
	"time"

	"github.com/gobwas/ws/wsutil"
)

func TestScreencastAcknowledgesSupersededFrames(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	deadline := time.Now().Add(time.Second)
	_ = client.SetDeadline(deadline)
	_ = server.SetDeadline(deadline)

	page := &tab{frameCh: make(chan scFrame, 1)}
	page.awake.Store(true)
	engine := engineState{
		bySession: map[string]*tab{"page": page},
		cdp:       newCDPClient(client, nil),
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		engine.onCDPEvent("page", "Page.screencastFrame", json.RawMessage(`{"sessionId":1,"data":"first"}`))
		engine.onCDPEvent("page", "Page.screencastFrame", json.RawMessage(`{"sessionId":2,"data":"latest"}`))
	}()

	for _, want := range []int64{1, 2} {
		data, _, err := wsutil.ReadClientData(server)
		if err != nil {
			t.Fatalf("read frame %d acknowledgement: %v", want, err)
		}
		var ack struct {
			Method string
			Params struct {
				SessionID int64 `json:"sessionId"`
			}
		}
		if err := json.Unmarshal(data, &ack); err != nil || ack.Method != "Page.screencastFrameAck" || ack.Params.SessionID != want {
			t.Fatalf("invalid acknowledgement for frame %d: %s", want, data)
		}
	}
	select {
	case <-done:
	case <-time.After(time.Until(deadline)):
		t.Fatal("could not publish the newest frame")
	}
	select {
	case fr := <-page.frameCh:
		if fr.data != "latest" || fr.id != 2 {
			t.Fatalf("decoder received frame %d instead of the newest frame", fr.id)
		}
	default:
		t.Fatal("decoder did not receive a frame")
	}
}

func TestScreencastRejectsLateDecodedFrames(t *testing.T) {
	page := &tab{ring: &shmRing{}}
	page.awake.Store(true)
	page.paintFrame(3, 1, nil, nil)
	page.paintFrame(2, 1, nil, nil)
	if page.lastPaintID != 3 {
		t.Fatal("a late decoder must not replace a newer frame")
	}
	page.frameSeq.Store(4)
	page.awake.Store(false)
	page.releaseFrames()
	page.awake.Store(true)
	page.paintFrame(4, 1, image.NewRGBA(image.Rect(0, 0, 2, 2)), newHub())
	if page.ring.pool != nil {
		page.releaseFrames()
		t.Fatal("a frame from before the wake recreated the shared-memory pool")
	}
	page.paintFrame(5, 1, nil, nil)
	if page.lastPaintID != 5 {
		t.Fatal("only frames from after the wake should be accepted")
	}
}
