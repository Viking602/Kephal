package ui

import (
	"encoding/base64"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
	"kephal/internal/relay"
)

func TestSettingsRelayPageRendersHostPairingQRAndPeerClient(t *testing.T) {
	qrURI, err := relay.BuildPairQRURI("https://relay.example.com", "7K4M-9P2X", "Mac Studio")
	if err != nil {
		t.Fatal(err)
	}
	qrPNG, err := relay.RenderQRPNG(qrURI, 320)
	if err != nil {
		t.Fatal(err)
	}

	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.Appearance = "light"
	s.settings = true
	s.settingsTab = 8
	s.relay.loaded = true
	s.relay.draftLoaded = true
	s.relay.relayURL = "https://relay.example.com"
	s.relay.hostName = "Mac Studio"
	s.relay.state = domain.RelayState{
		Config: domain.RelayConfig{
			Enabled:  true,
			RelayURL: "https://relay.example.com",
			HostName: "Mac Studio",
		},
		Status:          "connected",
		HostName:        "Mac Studio",
		HostFingerprint: "abcdef1234567890",
		ConnectedCount:  1,
		Peers: []domain.RelayPeerView{
			{
				PeerID:    "p_iphone17pro",
				Label:     "iPhone 17 Pro",
				Mode:      "paired",
				Online:    true,
				SAS:       "482910",
				CreatedAt: time.Now().UTC().Format(time.RFC3339Nano),
			},
		},
		Pairing: domain.RelayPairingView{
			Active:      true,
			Kind:        "spake2",
			PairingCode: "7K4M-9P2X",
			QRURI:       qrURI,
			QRPNGBase64: base64.StdEncoding.EncodeToString(qrPNG),
			ExpiresAt:   time.Now().Add(4 * time.Minute).UTC().Format(time.RFC3339Nano),
		},
		Client: domain.RelayClientView{
			Connected: true,
			HostID:    "host-1",
			HostName:  "Workstation PC",
			RelayURL:  "https://relay.example.com",
			PeerID:    "p_remote01",
			SAS:       "112233",
			RTTMs:     42,
			SavedHosts: []domain.RelaySavedHost{
				{ID: "host-1", HostName: "Workstation PC", RelayURL: "https://relay.example.com", PeerID: "p_remote01"},
			},
		},
	}

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	for _, want := range []string{
		"远程连接",
		"启用中继主机",
		"7K4M-9P2X",
		"iPhone 17 Pro",
		"在线",
		"撤销",
		"连接远程主机（客户端模式）",
		"Workstation PC",
	} {
		if !tt.HasText(want) {
			t.Fatalf("expected Remote Access settings UI to contain %q, texts=%v", want, tt.Texts())
		}
	}
	if s.relayQRImage() == nil {
		t.Fatal("expected QR PNG bitmap to decode cleanly")
	}
}
