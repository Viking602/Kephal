package ui

import (
	"context"
	"encoding/base64"
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
	"kephal/internal/domain"
)

type relayUIState struct {
	loaded     bool
	loading    bool
	saving     bool
	pairing    bool
	clientBusy bool
	polling    bool

	state         domain.RelayState
	err           string
	info          string
	lastToastErr  string
	lastPairedKey string

	// Host draft inputs
	draftLoaded bool
	relayURL    string
	hostName    string
	regKey      string

	// Client pair draft inputs
	clientMode   int // 0 = QR URI, 1 = Relay URL + Short Code
	clientQRURI  string
	clientURL    string
	clientCode   string
	clientDevice string

	// Cached decoded QR PNG bitmap
	qrCachedB64 string
	qrBitmap    *ui.Bitmap
}

func (s *desktop) relayNavBadge() string {
	st := s.relay.state
	if s.relay.loaded {
		if st.Status == "connected" {
			if st.ConnectedCount > 0 {
				return fmt.Sprintf("%d", st.ConnectedCount)
			}
			if s.isZH() {
				return "在线"
			}
			return "ON"
		}
		if st.Status == "connecting" {
			if s.isZH() {
				return "连接中"
			}
			return "…"
		}
	} else if s.runtimeSettings.Relay.Enabled && s.runtimeSettings.Relay.RelayURL != "" {
		if s.isZH() {
			return "已开启"
		}
		return "ON"
	}
	return ""
}

func (s *desktop) applyRelayState(st domain.RelayState) {
	s.relay.loaded = true
	s.relay.state = st
	s.runtimeSettings.Relay = st.Config
	s.settingsDraft.Relay = st.Config
	if !s.relay.draftLoaded {
		s.relay.draftLoaded = true
		s.relay.relayURL = st.Config.RelayURL
		s.relay.hostName = st.Config.HostName
		s.relay.regKey = st.Config.RegistrationKey
	}
	if errMsg := strings.TrimSpace(st.LastError); errMsg != "" && errMsg != s.relay.lastToastErr {
		s.relay.lastToastErr = errMsg
		s.pushErrorToast(errMsg)
	} else if strings.TrimSpace(st.LastError) == "" {
		s.relay.lastToastErr = ""
	}
	if peer := strings.TrimSpace(st.Pairing.LastPairedPeer); peer != "" {
		pairedKey := peer + "|" + st.Pairing.LastPairedSAS
		if pairedKey != s.relay.lastPairedKey {
			s.relay.lastPairedKey = pairedKey
			msg := fmt.Sprintf("%s: %s", s.tr("Paired successfully"), peer)
			if st.Pairing.LastPairedSAS != "" {
				msg += " · SAS " + st.Pairing.LastPairedSAS
			}
			s.pushSaveToast(msg)
		}
	}
	if st.Pairing.Active || st.Status == "connecting" {
		s.ensureRelayPoll()
	}
	s.bumpRelay()
	s.bumpSettings()
}

func (s *desktop) relayQRImage() *ui.Bitmap {
	b64 := strings.TrimSpace(s.relay.state.Pairing.QRPNGBase64)
	if b64 == "" {
		return nil
	}
	if s.relay.qrCachedB64 == b64 && s.relay.qrBitmap != nil {
		return s.relay.qrBitmap
	}
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || len(raw) == 0 {
		return nil
	}
	bmp, err := ui.DecodeBitmap(raw)
	if err != nil || bmp == nil {
		return nil
	}
	s.relay.qrCachedB64 = b64
	s.relay.qrBitmap = bmp
	return bmp
}

func (s *desktop) loadRelayStatus() {
	s.loadRelayStatusWithToast(false)
}

func (s *desktop) loadRelayStatusWithToast(notify bool) {
	if !s.connected || s.ctx == nil {
		return
	}
	s.relay.loading = true
	s.bumpRelay()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.status", "", nil, &st)
		cancel()
		s.post(func() {
			s.relay.loading = false
			if err != nil {
				s.bumpRelay()
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
			if notify {
				if s.isZH() {
					s.pushSaveToast("已刷新远程连接状态")
				} else {
					s.pushSaveToast("Remote access status refreshed")
				}
			}
		})
	}()
}

func (s *desktop) ensureRelayPoll() {
	if s.relay.polling || !s.connected || s.ctx == nil {
		return
	}
	s.relay.polling = true
	go func() {
		ticker := time.NewTicker(1500 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-ticker.C:
				ctx, cancel := context.WithTimeout(s.ctx, 6*time.Second)
				var st domain.RelayState
				err := s.client.Call(ctx, "relay.status", "", nil, &st)
				cancel()
				stop := false
				doneCh := make(chan struct{})
				s.post(func() {
					defer close(doneCh)
					if err == nil {
						s.applyRelayState(st)
					}
					if !s.settings || s.settingsTab != 8 || (!st.Pairing.Active && st.Status != "connecting") {
						s.relay.polling = false
						s.bumpRelay()
						stop = true
					}
				})
				select {
				case <-doneCh:
				case <-s.ctx.Done():
					return
				}
				if stop {
					return
				}
			}
		}
	}()
}

func (s *desktop) saveRelayConfig(enabled bool) {
	if !s.connected || s.ctx == nil || s.relay.saving {
		return
	}
	relayURL := strings.TrimSpace(s.relay.relayURL)
	if enabled && relayURL == "" {
		s.pushWarningToast(s.tr("Please enter a Relay server URL first."))
		return
	}
	s.relay.saving = true
	s.relay.err = ""
	s.relay.info = ""
	s.bumpRelay()
	hostName := strings.TrimSpace(s.relay.hostName)
	regKey := strings.TrimSpace(s.relay.regKey)
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 20*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.config", "", app.RelayConfigParams{
			Enabled:         enabled,
			RelayURL:        relayURL,
			HostName:        hostName,
			RegistrationKey: &regKey,
		}, &st)
		cancel()
		s.post(func() {
			s.relay.saving = false
			if st.Status != "" || st.Config.RelayURL != "" {
				s.applyRelayState(st)
			} else {
				s.bumpRelay()
			}
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			if enabled {
				s.pushSaveToast(s.tr("Relay host connected and ready for end-to-end encrypted peers."))
			} else {
				s.pushSaveToast(s.tr("Relay host disconnected."))
			}
		})
	}()
}

func (s *desktop) startRelayPairing() {
	if !s.connected || s.ctx == nil || s.relay.pairing {
		return
	}
	s.relay.pairing = true
	s.relay.err = ""
	s.relay.info = ""
	s.bumpRelay()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 20*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.pair.start", "", app.RelayPairStartParams{TTLSeconds: 300}, &st)
		cancel()
		s.post(func() {
			s.relay.pairing = false
			if err != nil {
				s.bumpRelay()
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
		})
	}()
}

func (s *desktop) cancelRelayPairing() {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 8*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.pair.cancel", "", nil, &st)
		cancel()
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
			if s.isZH() {
				s.pushInfoToast("已取消设备配对")
			} else {
				s.pushInfoToast("Pairing cancelled.")
			}
		})
	}()
}

func (s *desktop) createRelayDirectInvite() {
	if !s.connected || s.ctx == nil || s.relay.pairing {
		return
	}
	s.relay.pairing = true
	s.relay.err = ""
	s.relay.info = ""
	s.bumpRelay()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.invite.create", "", app.RelayInviteCreateParams{Label: "Direct QR Device"}, &st)
		cancel()
		s.post(func() {
			s.relay.pairing = false
			if err != nil {
				s.bumpRelay()
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
		})
	}()
}

func (s *desktop) revokeRelayPeer(peerID string) {
	if !s.connected || s.ctx == nil || peerID == "" {
		return
	}
	s.relay.err = ""
	s.relay.info = ""
	s.bumpRelay()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.peer.revoke", "", app.RelayPeerRevokeParams{PeerID: peerID}, &st)
		cancel()
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
			s.pushSaveToast(s.tr("Device revoked and disconnected."))
		})
	}()
}

func (s *desktop) pairRemoteRelayHost() {
	if !s.connected || s.ctx == nil || s.relay.clientBusy {
		return
	}
	p := app.RelayClientPairParams{
		DeviceName: strings.TrimSpace(s.relay.clientDevice),
		ConnectNow: true,
	}
	if s.relay.clientMode == 0 {
		p.QRURI = strings.TrimSpace(s.relay.clientQRURI)
		if p.QRURI == "" {
			s.pushWarningToast(s.tr("Paste a kephal-relay:// QR URI first."))
			return
		}
	} else {
		p.RelayURL = strings.TrimSpace(s.relay.clientURL)
		p.PairingCode = strings.TrimSpace(s.relay.clientCode)
		if p.RelayURL == "" || p.PairingCode == "" {
			s.pushWarningToast(s.tr("Enter both the Relay URL and 8-character pairing code."))
			return
		}
	}
	s.relay.clientBusy = true
	s.relay.err = ""
	s.relay.info = ""
	s.bumpRelay()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 35*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.client.pair", "", p, &st)
		cancel()
		s.post(func() {
			s.relay.clientBusy = false
			if err != nil {
				s.bumpRelay()
				s.pushErrorToast(err.Error())
				return
			}
			s.relay.clientQRURI = ""
			s.relay.clientCode = ""
			s.applyRelayState(st)
			s.pushSaveToast(s.tr("Paired and connected to remote Kephal host."))
		})
	}()
}

func (s *desktop) connectRemoteRelayHost(hostID string) {
	if !s.connected || s.ctx == nil || s.relay.clientBusy || hostID == "" {
		return
	}
	s.relay.clientBusy = true
	s.relay.err = ""
	s.relay.info = ""
	s.bumpRelay()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 25*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.client.connect", "", app.RelayClientConnectParams{HostID: hostID}, &st)
		cancel()
		s.post(func() {
			s.relay.clientBusy = false
			if err != nil {
				s.bumpRelay()
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
			s.pushSaveToast(s.tr("Connected to remote host over E2EE tunnel."))
		})
	}()
}

func (s *desktop) disconnectRemoteRelayHost() {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 8*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.client.disconnect", "", nil, &st)
		cancel()
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
			s.pushInfoToast(s.tr("Disconnected from remote host."))
		})
	}()
}

func (s *desktop) removeRemoteRelayHost(hostID string) {
	if !s.connected || s.ctx == nil || hostID == "" {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 8*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.client.remove", "", app.RelayClientConnectParams{HostID: hostID}, &st)
		cancel()
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
			if s.isZH() {
				s.pushSaveToast("已移除保存的远程主机")
			} else {
				s.pushSaveToast("Removed saved remote host.")
			}
		})
	}()
}

func (s *desktop) pingRemoteRelayHost() {
	if !s.connected || s.ctx == nil || s.relay.clientBusy {
		return
	}
	s.relay.clientBusy = true
	s.relay.err = ""
	s.bumpRelay()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		var st domain.RelayState
		err := s.client.Call(ctx, "relay.client.ping", "", nil, &st)
		cancel()
		s.post(func() {
			s.relay.clientBusy = false
			if err != nil {
				s.bumpRelay()
				s.pushErrorToast(err.Error())
				return
			}
			s.applyRelayState(st)
			if st.Client.RTTMs > 0 {
				if s.isZH() {
					s.pushSaveToast(fmt.Sprintf("远程主机连通正常 · 延迟 %dms", st.Client.RTTMs))
				} else {
					s.pushSaveToast(fmt.Sprintf("Remote host reachable · %dms", st.Client.RTTMs))
				}
			}
		})
	}()
}
