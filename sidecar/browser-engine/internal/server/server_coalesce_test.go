package server

import (
	"testing"

	"kephal-browser-engine/internal/wire"
)

func TestCoalesceLoopEvents(t *testing.T) {
	in := []loopEvent{
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "mouse_move", TabID: 9, X: 10, Y: 20, Mods: 1}},
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "mouse_move", TabID: 9, X: 50, Y: 60, Mods: 1}},
		// Leave event must not be merged into preceding move.
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "mouse_move", TabID: 9, X: 0, Y: 0, Mods: 1, Leave: true}},
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "mouse_button", TabID: 9, X: 50, Y: 60}},
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "wheel", TabID: 9, X: 50, Y: 60, DX: 2, DY: -30, Precise: true}},
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "wheel", TabID: 9, X: 52, Y: 64, DX: 4, DY: -45, Precise: true}},
		// Different Precise flag must start a separate wheel event.
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "wheel", TabID: 9, X: 52, Y: 64, DX: 0, DY: -120, Precise: false}},
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "resize", TabID: 9, WidthPt: 400, HeightPt: 300, Scale: 1.5}},
		{kind: evHost, clientID: 1, msg: wire.HostMsg{Type: "resize", TabID: 9, WidthPt: 800, HeightPt: 600, Scale: 1.5}},
	}

	got := coalesceLoopEvents(in)
	if len(got) != 6 {
		t.Fatalf("expected 6 coalesced events, got %d: %+v", len(got), got)
	}
	if got[0].msg.Type != "mouse_move" || got[0].msg.X != 50 || got[0].msg.Y != 60 || got[0].msg.Leave {
		t.Fatalf("unexpected coalesced move: %+v", got[0].msg)
	}
	if got[1].msg.Type != "mouse_move" || !got[1].msg.Leave {
		t.Fatalf("expected separate leave event, got %+v", got[1].msg)
	}
	if got[2].msg.Type != "mouse_button" {
		t.Fatalf("expected mouse_button barrier, got %+v", got[2].msg)
	}
	if got[3].msg.Type != "wheel" || got[3].msg.DX != 6 || got[3].msg.DY != -75 || got[3].msg.X != 52 || got[3].msg.Y != 64 {
		t.Fatalf("unexpected coalesced wheel: %+v", got[3].msg)
	}
	if got[4].msg.Type != "wheel" || got[4].msg.Precise || got[4].msg.DY != -120 {
		t.Fatalf("unexpected unmerged wheel: %+v", got[4].msg)
	}
	if got[5].msg.Type != "resize" || got[5].msg.WidthPt != 800 || got[5].msg.HeightPt != 600 {
		t.Fatalf("unexpected coalesced resize: %+v", got[5].msg)
	}
}
