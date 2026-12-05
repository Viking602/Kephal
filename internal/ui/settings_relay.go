package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"
)

// Tab 8: Remote Access — Zero-account E2EE VortexRelayHost & VortexRelayClient control center.
func (s *desktop) settingsRelayPage(c *ui.Context, p palette, narrow bool) {
	if !s.relay.loaded && !s.relay.loading && s.connected {
		s.loadRelayStatus()
	}

	s.settingsPageHeader(c, p, s.tr("Remote Access"),
		s.tr("Zero-account end-to-end encrypted relay for mobile and peer PC access."), func() {
			settingsGlassButton(c, p, "relay-refresh-btn", s.tr("Refresh"), kubai.RefreshCw(), false, s.relay.loading, false, func() {
				s.loadRelayStatusWithToast(true)
			})
		})

	st := s.relay.state
	reduceMotion := s.reduceMotion(c)
	if msg := strings.TrimSpace(s.relay.err); msg != "" {
		s.pushErrorToast(msg)
		s.relay.err = ""
	}
	if errMsg := strings.TrimSpace(st.LastError); errMsg != "" {
		s.pushErrorToast(errMsg)
		s.relay.state.LastError = ""
	}

	// --- Section 1: Host PC (VortexRelayHost) ---
	s.settingsFlatGroup(c, p, s.tr("Host PC (Accept remote connections)"), func() {
		statusLbl, statusCol, statusBg := s.relayStatusBadge(p, st.Status, st.ConnectedCount)
		s.settingsFlatRow(c, p,
			s.tr("Enable Relay Host"),
			s.tr("Publish this Kephal daemon over an outbound E2EE WebSocket tunnel. No account or public IP required."),
			true,
			func() {
				ui.Row(c).Gap(10).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Box(c).Height(22).Padding(0, 8).Radius(999).Center().Shrink(0).
						Background(statusBg).Border(1, statusCol.Alpha(0.28)).Children(func() {
						ui.Text(c, statusLbl).FontSize(11).FontWeight(580).TextColor(statusCol).SingleLine()
					})
					nebulaToggleSwitch(c, p, "relay-master-toggle", s.tr("Enable Relay Host"),
						st.Config.Enabled, s.relay.saving, func(next bool) {
							s.saveRelayConfig(next)
						})
				})
			})

		// Relay configuration inputs
		ui.Column(c).FillWidth().Padding(13, 16).Gap(11).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			// Relay URL
			ui.Column(c).FillWidth().Gap(5).Children(func() {
				ui.Text(c, s.tr("Relay server URL")).FontSize(12.5).FontWeight(560).TextColor(p.Text)
				ui.Text(c, s.tr("Cloudflare Workers or self-hosted vortex-relay URL (leave blank until deployed).")).
					FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted)
				glassFieldInput(c.Key("relay-url-input"), p, &s.relay.relayURL, field.InputProps{
					Placeholder: "https://vortex-relay.<your-subdomain>.workers.dev",
					Size:        ltheme.Middle,
				}).FillWidth()
			})

			// Host name + optional registration key
			if narrow {
				s.relayHostMetaInputs(c, p, true)
			} else {
				ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Start).Children(func() {
					s.relayHostMetaInputs(c, p, false)
				})
			}

			// Actions & fingerprint strip
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Grow(1).MinWidth(0).Children(func() {
					ui.Icon(c, kubai.ShieldCheck()).FontSize(13).TextColor(p.OkText).Shrink(0)
					meta := s.tr("End-to-End Encrypted · P-256 ECDH + AES-256-GCM")
					if st.HostFingerprint != "" {
						meta += " · ID " + st.HostFingerprint[:min(8, len(st.HostFingerprint))]
					}
					ui.Text(c, meta).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MinWidth(0)
				})
				if st.Status == "connected" || st.Config.Enabled {
					lobeBtn(c, p, "relay-disconnect-btn", s.tr("Disconnect"), btnOpts{
						Variant:  action.Default,
						Size:     ltheme.Small,
						Icon:     kubai.WifiOff(),
						Disabled: s.relay.saving,
					}).OnClick(func() {
						s.saveRelayConfig(false)
					})
				}
				saveLbl := s.tr("Save & Connect")
				if strings.TrimSpace(s.relay.relayURL) == "" {
					saveLbl = s.tr("Save settings")
				}
				lobeBtn(c, p, "relay-save-connect-btn", saveLbl, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Wifi(),
					Loading: s.relay.saving,
				}).OnClick(func() {
					wantOn := strings.TrimSpace(s.relay.relayURL) != ""
					s.saveRelayConfig(wantOn)
				})
			})
		})

		// Pairing controls row
		canPair := strings.TrimSpace(s.relay.relayURL) != "" || st.Config.RelayURL != ""
		s.settingsFlatRow(c, p,
			s.tr("Pair a new device"),
			s.tr("Generate a 5-minute SPAKE2 short code & QR code to issue a unique 256-bit key per device."),
			st.Pairing.Active,
			func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					if st.Pairing.Active {
						lobeBtn(c, p, "relay-pair-cancel-btn", s.tr("Cancel pairing"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.X(),
						}).OnClick(s.cancelRelayPairing)
					} else {
						settingsGlassButton(c, p, "relay-direct-invite-btn", s.tr("Direct QR invite"), kubai.Link2(), false, s.relay.pairing, !canPair, func() {
							s.createRelayDirectInvite()
						})
						lobeBtn(c, p, "relay-pair-start-btn", s.tr("Generate pairing code"), btnOpts{
							Variant:  action.Primary,
							Size:     ltheme.Small,
							Icon:     kubai.KeyRound(),
							Loading:  s.relay.pairing,
							Disabled: !canPair,
						}).OnClick(s.startRelayPairing)
					}
				})
			})

		// Active pairing QR + Short Code panel (smooth disclosure)
		s.animatedDisclosure(c, "relay-pairing-panel", st.Pairing.Active, reduceMotion, func() {
			s.relayActivePairingPanel(c, p, narrow)
		})
	})

	// --- Section 2: Paired Devices ---
	s.settingsFlatGroup(c, p, fmt.Sprintf("%s (%d)", s.tr("Paired Devices"), len(st.Peers)), func() {
		if len(st.Peers) == 0 {
			ui.Row(c).FillWidth().Padding(16, 16).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("No paired devices yet. Generate a pairing code to connect your phone or another PC.")).
					FontSize(12.5).LineHeight(1.45).TextColor(p.TextMuted)
			})
			return
		}
		for i, peer := range st.Peers {
			pr := peer
			divider := i < len(st.Peers)-1
			label := pr.Label
			if label == "" {
				label = pr.PeerID
			}
			meta := pr.PeerID
			if pr.Online && pr.SAS != "" {
				meta = fmt.Sprintf("%s · SAS %s", pr.PeerID, pr.SAS)
			} else if pr.LastSeenAt != "" {
				if ts, err := time.Parse(time.RFC3339Nano, pr.LastSeenAt); err == nil {
					meta = fmt.Sprintf("%s · %s", pr.PeerID, ts.Local().Format("01-02 15:04"))
				}
			}
			s.settingsFlatRow(c, p, label, meta, divider, func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					lbl := s.tr("Offline")
					col := p.TextSubtle
					bg := p.SurfaceHover
					if pr.Online {
						lbl = s.tr("Online")
						col = p.OkText
						bg = p.OkText.Alpha(0.12)
					}
					ui.Box(c).Height(20).Padding(0, 8).Radius(999).Center().Shrink(0).
						Background(bg).Border(1, col.Alpha(0.25)).Children(func() {
						ui.Text(c, lbl).FontSize(10.5).FontWeight(580).TextColor(col).SingleLine()
					})
					if pr.Mode != "static" {
						lobeBtn(c, p, "relay-revoke-"+pr.PeerID, s.tr("Revoke"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.Trash2(),
						}).OnClick(func() {
							s.revokeRelayPeer(pr.PeerID)
						})
					}
				})
			})
		}
	})

	// --- Section 3: Peer PC Client Mode (VortexRelayClient) ---
	s.settingsFlatGroup(c, p, s.tr("Connect to a Remote Host (Peer Client)"), func() {
		cl := st.Client
		s.animatedDisclosure(c, "relay-client-connected", cl.Connected, reduceMotion, func() {
			sub := fmt.Sprintf("%s · SAS %s", cl.RelayURL, cl.SAS)
			if cl.RTTMs > 0 {
				sub += fmt.Sprintf(" · %dms", cl.RTTMs)
			}
			s.settingsFlatRow(c, p, cl.HostName, sub, true, func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Box(c).Height(22).Padding(0, 8).Radius(999).Center().Shrink(0).
						Background(p.OkText.Alpha(0.12)).Border(1, p.OkText.Alpha(0.28)).Children(func() {
						ui.Text(c, s.tr("Connected")).FontSize(11).FontWeight(580).TextColor(p.OkText).SingleLine()
					})
					settingsGlassButton(c, p, "relay-client-ping-btn", s.tr("Ping"), kubai.RefreshCw(), false, s.relay.clientBusy, false, func() {
						s.pingRemoteRelayHost()
					})
					lobeBtn(c, p, "relay-client-disc-btn", s.tr("Disconnect"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.WifiOff(),
					}).OnClick(s.disconnectRemoteRelayHost)
				})
			})
		})

		// Pair new remote host form
		pairForm := ui.Column(c.Key("relay-client-pair-form")).FillWidth().Padding(13, 16).Gap(10).
			BorderWidth(0, 0, func() float32 {
				if len(cl.SavedHosts) > 0 {
					return 1
				}
				return 0
			}(), 0).BorderColor(p.BorderSubtle)
		modeProg, modeDir := s.localRevealAnim(c, pairForm, "relay-client-mode-anim", fmt.Sprintf("mode:%d", s.relay.clientMode), s.relay.clientMode, 190*time.Millisecond, reduceMotion)
		pairForm.Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Children(func() {
				settingsGlassSegmented(c, p, "relay-client-mode",
					[]string{s.tr("Pair with QR URI"), s.tr("Pair with Short Code")},
					s.relay.clientMode, func(idx int) { s.relay.clientMode = idx })
				ui.Spacer(c)
				lobeBtn(c, p, "relay-client-pair-btn", s.tr("Pair & Connect"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Plug(),
					Loading: s.relay.clientBusy,
				}).OnClick(s.pairRemoteRelayHost)
			})

			modeStage := ui.Column(c.Key(fmt.Sprintf("relay-client-mode-stage-%d", s.relay.clientMode))).FillWidth()
			if modeProg < 0.999 {
				modeStage.Translate((1-modeProg)*12*modeDir, 0).Opacity(0.20 + 0.80*modeProg)
			}
			modeStage.Children(func() {
				if s.relay.clientMode == 0 {
					glassFieldInput(c.Key("relay-client-qr-in"), p, &s.relay.clientQRURI, field.InputProps{
						Placeholder: "vortex-relay://pair?v=1&r=...&c=7K4M-9P2X",
						Size:        ltheme.Middle,
					}).FillWidth()
				} else {
					ui.Row(c).FillWidth().Gap(10).Children(func() {
						ui.Box(c).Grow(2).MinWidth(0).Children(func() {
							glassFieldInput(c.Key("relay-client-url-in"), p, &s.relay.clientURL, field.InputProps{
								Placeholder: "https://vortex-relay.<your-subdomain>.workers.dev",
								Size:        ltheme.Middle,
							}).FillWidth()
						})
						ui.Box(c).Grow(1).MinWidth(140).Children(func() {
							glassFieldInput(c.Key("relay-client-code-in"), p, &s.relay.clientCode, field.InputProps{
								Placeholder: "7K4M-9P2X",
								Size:        ltheme.Middle,
							}).FillWidth()
						})
					})
				}
			})
		})

		// Saved Remote Hosts list
		for i, sh := range cl.SavedHosts {
			hostItem := sh
			divider := i < len(cl.SavedHosts)-1
			title := hostItem.HostName
			if title == "" {
				title = hostItem.PeerID
			}
			isCurrent := cl.Connected && cl.HostID == hostItem.ID
			s.settingsFlatRow(c, p, title, hostItem.RelayURL, divider, func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					if !isCurrent {
						lobeBtn(c, p, "relay-connect-"+hostItem.ID, s.tr("Connect"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.Wifi(),
							Loading: s.relay.clientBusy,
						}).OnClick(func() {
							s.connectRemoteRelayHost(hostItem.ID)
						})
					}
					lobeBtn(c, p, "relay-remove-"+hostItem.ID, s.tr("Remove"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.Trash2(),
					}).OnClick(func() {
						s.removeRemoteRelayHost(hostItem.ID)
					})
				})
			})
		}
	})
}

func (s *desktop) relayHostMetaInputs(c *ui.Context, p palette, stack bool) {
	col1 := ui.Column(c).Gap(5)
	if stack {
		col1.FillWidth()
	} else {
		col1.Grow(1).MinWidth(0)
	}
	col1.Children(func() {
		ui.Text(c, s.tr("Host display name")).FontSize(12).FontWeight(560).TextColor(p.Text)
		glassFieldInput(c.Key("relay-hostname-input"), p, &s.relay.hostName, field.InputProps{
			Placeholder: "My Mac Studio",
			Size:        ltheme.Middle,
		}).FillWidth()
	})

	col2 := ui.Column(c).Gap(5)
	if stack {
		col2.FillWidth()
	} else {
		col2.Grow(1).MinWidth(0)
	}
	col2.Children(func() {
		ui.Text(c, s.tr("Registration key (optional)")).FontSize(12).FontWeight(560).TextColor(p.Text)
		s.glassPasswordField(c, p, "relay-regkey-input", &s.relay.regKey, field.InputProps{
			Placeholder: "RELAY_REGISTRATION_KEY",
			Size:        ltheme.Middle,
		}).FillWidth()
	})
}

func (s *desktop) relayActivePairingPanel(c *ui.Context, p palette, narrow bool) {
	pr := s.relay.state.Pairing
	qrImg := s.relayQRImage()

	renderBody := func() {
		if qrImg != nil {
			ui.Box(c).Size(176, 176).Padding(8).Radius(12).Shrink(0).Center().
				Background(ui.Hex("#FFFFFF")).Border(1, p.BorderSubtle).Children(func() {
				ui.Image(c, qrImg).Size(160, 160).Fit(ui.Contain).Label("Kephal Relay Pairing QR")
			})
		}
		ui.Column(c).Grow(1).MinWidth(0).Gap(8).Children(func() {
			ui.Text(c, s.tr("Scan with mobile or enter short code on a peer PC")).
				FontSize(13).FontWeight(600).TextColor(p.Text)
			if pr.PairingCode != "" {
				ui.Row(c).Padding(10, 14).Radius(10).AlignItems(ui.Center).Gap(10).
					Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
					ui.Text(c, pr.PairingCode).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(22).FontWeight(700).TextColor(p.Accent).Selectable()
					ui.Spacer(c)
					settingsGlassButton(c, p, "relay-copy-code-btn", s.tr("Copy code"), kubai.Copy(), false, false, false, func() {
						c.WriteClipboard(pr.PairingCode)
						s.pushSaveToast(s.tr("Pairing code copied"))
					})
				})
			}
			if pr.QRURI != "" {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Text(c, pr.QRURI).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).
						SingleLine().Ellipsis("…").Grow(1).MinWidth(0).Selectable()
					settingsGlassButton(c, p, "relay-copy-uri-btn", s.tr("Copy QR URI"), kubai.Copy(), false, false, false, func() {
						c.WriteClipboard(pr.QRURI)
						s.pushSaveToast(s.tr("QR URI copied"))
					})
				})
			}
			hint := s.tr("One-time code expires in 5 minutes · Protected by SPAKE2 P-256")
			if pr.Kind == "direct" {
				hint = s.tr("Direct credential QR · Single scan without rendezvous")
			}
			ui.Text(c, hint).FontSize(11.5).LineHeight(1.4).TextColor(p.TextSubtle)
		})
	}

	if narrow {
		ui.Column(c).FillWidth().Padding(14, 16).Gap(14).AlignItems(ui.Center).Children(renderBody)
	} else {
		ui.Row(c).FillWidth().Padding(14, 16).Gap(18).AlignItems(ui.Center).Children(renderBody)
	}
}

func (s *desktop) relayStatusBadge(p palette, status string, connectedCount int) (string, ui.Color, ui.Color) {
	switch status {
	case "connected":
		lbl := s.tr("Connected")
		if connectedCount > 0 {
			lbl = fmt.Sprintf("%s · %d", lbl, connectedCount)
		}
		return lbl, p.OkText, p.OkText.Alpha(0.12)
	case "connecting":
		return s.tr("Connecting…"), p.Accent, p.AccentSurface
	default:
		return s.tr("Disconnected"), p.TextSubtle, p.SurfaceHover
	}
}
