package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// Tab 8: Remote Access — Zero-account E2EE KephalRelayHost & KephalRelayClient control center.
func (s *desktop) settingsRelayPage(narrow func() bool) {
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }

	relayURLSig := ui.NewSignal(s.relay.relayURL)
	hostNameSig := ui.NewSignal(s.relay.hostName)
	regKeySig := ui.NewSignal(s.relay.regKey)
	clientQRURISig := ui.NewSignal(s.relay.clientQRURI)
	clientURLSig := ui.NewSignal(s.relay.clientURL)
	clientCodeSig := ui.NewSignal(s.relay.clientCode)

	ui.Watch(func() bool {
		_ = rx.relayRev.Get()
		return rx.connected.Get() && !s.relay.loaded && !s.relay.loading
	}, func(need, _ bool) {
		if need {
			s.loadRelayStatus()
		}
	})

	ui.Watch(rx.relayRev.Get, func(_, _ uint64) {
		if relayURLSig.Peek() != s.relay.relayURL {
			relayURLSig.Set(s.relay.relayURL)
		}
		if hostNameSig.Peek() != s.relay.hostName {
			hostNameSig.Set(s.relay.hostName)
		}
		if regKeySig.Peek() != s.relay.regKey {
			regKeySig.Set(s.relay.regKey)
		}
		if clientQRURISig.Peek() != s.relay.clientQRURI {
			clientQRURISig.Set(s.relay.clientQRURI)
		}
		if clientURLSig.Peek() != s.relay.clientURL {
			clientURLSig.Set(s.relay.clientURL)
		}
		if clientCodeSig.Peek() != s.relay.clientCode {
			clientCodeSig.Set(s.relay.clientCode)
		}
		if msg := strings.TrimSpace(s.relay.err); msg != "" {
			s.relay.err = ""
			s.pushErrorToast(msg)
		}
		if errMsg := strings.TrimSpace(s.relay.state.LastError); errMsg != "" {
			s.relay.state.LastError = ""
			s.pushErrorToast(errMsg)
		}
	})

	relayState := func() domain.RelayState {
		_ = rx.relayRev.Get()
		return s.relay.state
	}

	s.settingsPageHeaderReactive(
		s.trSig("Remote Access"),
		s.trSig("Zero-account end-to-end encrypted relay for mobile and peer PC access."),
		func() {
			settingsGlassButton(
				s.pal,
				"relay-refresh-btn",
				s.trSig("Refresh"),
				kubai.RefreshCw(),
				false,
				func() bool {
					_ = rx.relayRev.Get()
					return s.relay.loading
				},
				false,
				func() { s.loadRelayStatusWithToast(true) },
			)
		},
	)

	// --- Section 1: Host PC (KephalRelayHost) ---
	s.settingsFlatGroupReactive(s.trSig("Host PC (Accept remote connections)"), func() {
		statusInfo := func() (string, style.Color, style.Color) {
			_ = rx.language.Get()
			st := relayState()
			return s.relayStatusBadge(s.pal(), st.Status, st.ConnectedCount)
		}
		s.settingsFlatRowReactive(
			s.trSig("Enable Relay Host"),
			s.trSig("Publish this Kephal daemon over an outbound E2EE WebSocket tunnel. No account or public IP required."),
			func() bool { return true },
			func() {
				ui.Row().Style(style.Gap(10), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Box().Style(
						style.Height(22), style.Padding(0, 8), style.Radius(999),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							_, col, bg := statusInfo()
							return style.Of(
								style.Background(bg),
								style.BorderColor(col.Alpha(0.28)),
							)
						}),
					).Children(func() {
						ui.Text(func() string {
							lbl, _, _ := statusInfo()
							return lbl
						}).Style(
							style.FontSize(11), style.FontWeight(580),
							style.TextColor(func() style.Color {
								_, col, _ := statusInfo()
								return col
							}),
							style.SingleLine(true),
						)
					})
					nebulaToggleSwitch(
						s.pal,
						"relay-master-toggle",
						s.trSig("Enable Relay Host"),
						func() bool { return relayState().Config.Enabled },
						func() bool {
							_ = rx.relayRev.Get()
							return s.relay.saving
						},
						func(next bool) { s.saveRelayConfig(next) },
					)
				})
			},
		)

		// Relay configuration inputs
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(13, 16), style.Gap(11),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 1, 0),
		).Children(func() {
			// Relay URL
			ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
				ui.Text(s.trSig("Relay server URL")).Style(
					style.FontSize(12.5), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
				ui.Text(s.trSig("Cloudflare Workers or self-hosted kephal-relay URL (leave blank until deployed).")).Style(
					style.FontSize(11.5), style.LineHeight(1.4),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)
				glassFieldInput(s.pal, relayURLSig, field.InputProps{
					Placeholder: "https://kephal-relay.<your-subdomain>.workers.dev",
					Size:        ltheme.Middle,
				}).OnChange(func() {
					s.relay.relayURL = relayURLSig.Peek()
					s.bumpRelay()
				}).Key("relay-url-input").Style(style.Width(style.Fill))
			})

			// Host name + optional registration key
			ui.Show(isNarrow, func() {
				s.relayHostMetaInputs(true, hostNameSig, regKeySig)
			}, func() {
				ui.Row().Style(style.Width(style.Fill), style.Gap(12), style.Align(style.Start)).Children(func() {
					s.relayHostMetaInputs(false, hostNameSig, regKeySig)
				})
			})

			// Actions & fingerprint strip
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Grow(1), style.MinWidth(0)).Children(func() {
					ui.Icon(kubai.ShieldCheck()).Style(
						style.FontSize(13),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.OkText })),
						style.NoShrink(true),
					)
					ui.Text(func() string {
						_ = rx.language.Get()
						meta := s.tr("End-to-End Encrypted · P-256 ECDH + AES-256-GCM")
						if fp := relayState().HostFingerprint; fp != "" {
							meta += " · ID " + fp[:min(8, len(fp))]
						}
						return meta
					}).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
					)
				})
				ui.Show(func() bool {
					st := relayState()
					return st.Status == "connected" || st.Config.Enabled
				}, func() {
					lobeBtn(s.pal, "relay-disconnect-btn", s.trSig("Disconnect"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.WifiOff(),
						DisabledFn: func() bool {
							_ = rx.relayRev.Get()
							return s.relay.saving
						},
					}).OnClick(func() { s.saveRelayConfig(false) })
				})
				lobeBtn(s.pal, "relay-save-connect-btn", func() string {
					_ = rx.language.Get()
					if strings.TrimSpace(relayURLSig.Get()) == "" {
						return s.tr("Save settings")
					}
					return s.tr("Save & Connect")
				}, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Wifi(),
					LoadingFn: func() bool {
						_ = rx.relayRev.Get()
						return s.relay.saving
					},
				}).OnClick(func() {
					wantOn := strings.TrimSpace(relayURLSig.Peek()) != ""
					s.saveRelayConfig(wantOn)
				})
			})
		})

		// Pairing controls row
		canPairFn := func() bool {
			return strings.TrimSpace(relayURLSig.Get()) != "" || relayState().Config.RelayURL != ""
		}
		pairingActiveFn := func() bool { return relayState().Pairing.Active }

		s.settingsFlatRowReactive(
			s.trSig("Pair a new device"),
			s.trSig("Generate a 5-minute SPAKE2 short code & QR code to issue a unique 256-bit key per device."),
			pairingActiveFn,
			func() {
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Show(pairingActiveFn, func() {
						lobeBtn(s.pal, "relay-pair-cancel-btn", s.trSig("Cancel pairing"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.X(),
						}).OnClick(s.cancelRelayPairing)
					}, func() {
						settingsGlassButton(
							s.pal,
							"relay-direct-invite-btn",
							s.trSig("Direct QR invite"),
							kubai.Link2(),
							false,
							func() bool {
								_ = rx.relayRev.Get()
								return s.relay.pairing
							},
							func() bool { return !canPairFn() },
							s.createRelayDirectInvite,
						)
						lobeBtn(s.pal, "relay-pair-start-btn", s.trSig("Generate pairing code"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.KeyRound(),
							LoadingFn: func() bool {
								_ = rx.relayRev.Get()
								return s.relay.pairing
							},
							DisabledFn: func() bool { return !canPairFn() },
						}).OnClick(s.startRelayPairing)
					})
				})
			},
		)

		// Active pairing QR + Short Code panel (smooth disclosure)
		s.animatedDisclosure("relay-pairing-panel", pairingActiveFn, s.reduceMotion, func() {
			s.relayActivePairingPanel(isNarrow)
		})
	})

	// --- Section 2: Paired Devices ---
	s.settingsFlatGroupReactive(func() string {
		_ = rx.language.Get()
		return fmt.Sprintf("%s (%d)", s.tr("Paired Devices"), len(relayState().Peers))
	}, func() {
		ui.Show(func() bool { return len(relayState().Peers) == 0 }, func() {
			ui.Row().Style(style.Width(style.Fill), style.Padding(16, 16), style.Align(style.Center)).Children(func() {
				ui.Text(s.trSig("No paired devices yet. Generate a pairing code to connect your phone or another PC.")).Style(
					style.FontSize(12.5), style.LineHeight(1.45),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)
			})
		}, func() {
			ui.For(
				func() []domain.RelayPeerView { return relayState().Peers },
				func(pr domain.RelayPeerView) string { return pr.PeerID },
				func(initialPeer domain.RelayPeerView) {
					peerID := initialPeer.PeerID
					peerFn := func() domain.RelayPeerView {
						for _, p := range relayState().Peers {
							if p.PeerID == peerID {
								return p
							}
						}
						return initialPeer
					}
					dividerFn := func() bool {
						peers := relayState().Peers
						return len(peers) > 0 && peers[len(peers)-1].PeerID != peerID
					}
					labelFn := func() string {
						pr := peerFn()
						if pr.Label != "" {
							return pr.Label
						}
						return pr.PeerID
					}
					metaFn := func() string {
						pr := peerFn()
						if pr.Online && pr.SAS != "" {
							return fmt.Sprintf("%s · SAS %s", pr.PeerID, pr.SAS)
						}
						if pr.LastSeenAt != "" {
							if ts, err := time.Parse(time.RFC3339Nano, pr.LastSeenAt); err == nil {
								return fmt.Sprintf("%s · %s", pr.PeerID, ts.Local().Format("01-02 15:04"))
							}
						}
						return pr.PeerID
					}

					s.settingsFlatRowReactive(labelFn, metaFn, dividerFn, func() {
						ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							badgeInfo := func() (string, style.Color, style.Color) {
								_ = rx.language.Get()
								p := s.pal()
								if peerFn().Online {
									return s.tr("Online"), p.OkText, p.OkText.Alpha(0.12)
								}
								return s.tr("Offline"), p.TextSubtle, p.SurfaceHover
							}
							ui.Box().Style(
								style.Height(20), style.Padding(0, 8), style.Radius(999),
								style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
								style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									_, col, bg := badgeInfo()
									return style.Of(
										style.Background(bg),
										style.BorderColor(col.Alpha(0.25)),
									)
								}),
							).Children(func() {
								ui.Text(func() string {
									lbl, _, _ := badgeInfo()
									return lbl
								}).Style(
									style.FontSize(10.5), style.FontWeight(580),
									style.TextColor(func() style.Color {
										_, col, _ := badgeInfo()
										return col
									}),
									style.SingleLine(true),
								)
							})
							ui.Show(func() bool { return peerFn().Mode != "static" }, func() {
								lobeBtn(s.pal, "relay-revoke-"+peerID, s.trSig("Revoke"), btnOpts{
									Variant: action.Default,
									Size:    ltheme.Small,
									Icon:    kubai.Trash2(),
								}).OnClick(func() { s.revokeRelayPeer(peerID) })
							})
						})
					})
				},
			)
		})
	})

	// --- Section 3: Peer PC Client Mode (KephalRelayClient) ---
	s.settingsFlatGroupReactive(s.trSig("Connect to a Remote Host (Peer Client)"), func() {
		clientFn := func() domain.RelayClientView { return relayState().Client }

		s.animatedDisclosure("relay-client-connected", func() bool { return clientFn().Connected }, s.reduceMotion, func() {
			s.settingsFlatRowReactive(
				func() string { return clientFn().HostName },
				func() string {
					cl := clientFn()
					sub := fmt.Sprintf("%s · SAS %s", cl.RelayURL, cl.SAS)
					if cl.RTTMs > 0 {
						sub += fmt.Sprintf(" · %dms", cl.RTTMs)
					}
					return sub
				},
				func() bool { return true },
				func() {
					ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						ui.Box().Style(
							style.Height(22), style.Padding(0, 8), style.Radius(999),
							style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
							style.Background(s.palColor(func(p palette) style.Color { return p.OkText.Alpha(0.12) })),
							style.BorderWidth(1),
							style.BorderColor(s.palColor(func(p palette) style.Color { return p.OkText.Alpha(0.28) })),
						).Children(func() {
							ui.Text(s.trSig("Connected")).Style(
								style.FontSize(11), style.FontWeight(580),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.OkText })),
								style.SingleLine(true),
							)
						})
						settingsGlassButton(
							s.pal,
							"relay-client-ping-btn",
							s.trSig("Ping"),
							kubai.RefreshCw(),
							false,
							func() bool {
								_ = rx.relayRev.Get()
								return s.relay.clientBusy
							},
							false,
							s.pingRemoteRelayHost,
						)
						lobeBtn(s.pal, "relay-client-disc-btn", s.trSig("Disconnect"), btnOpts{
							Variant: action.Default,
							Size:    ltheme.Small,
							Icon:    kubai.WifiOff(),
						}).OnClick(s.disconnectRemoteRelayHost)
					})
				},
			)
		})

		// Pair new remote host form
		modeIdxFn := func() int {
			_ = rx.relayRev.Get()
			return s.relay.clientMode
		}
		pairForm := ui.Column().Key("relay-client-pair-form").Style(
			style.Width(style.Fill), style.Padding(13, 16), style.Gap(10),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.Dynamic(func() style.Attr {
				if len(clientFn().SavedHosts) > 0 {
					return style.BorderWidth(0, 0, 1, 0)
				}
				return style.BorderWidth(0)
			}),
		)
		pairForm.Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10)).Children(func() {
				ui.Dynamic(func() {
					_ = rx.language.Get()
					settingsGlassSegmented(
						s.pal,
						"relay-client-mode",
						[]string{s.tr("Pair with QR URI"), s.tr("Pair with Short Code")},
						modeIdxFn,
						func(idx int) {
							s.relay.clientMode = idx
							s.bumpRelay()
						},
					)
				})
				ui.Spacer()
				lobeBtn(s.pal, "relay-client-pair-btn", s.trSig("Pair & Connect"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Plug(),
					LoadingFn: func() bool {
						_ = rx.relayRev.Get()
						return s.relay.clientBusy
					},
				}).OnClick(s.pairRemoteRelayHost)
			})

			modeStage := ui.Column().Key("relay-client-mode-stage").Style(style.Width(style.Fill))
			s.applyTabContentReveal(
				modeStage,
				"relay-client-mode-anim",
				func() string { return fmt.Sprintf("mode:%d", modeIdxFn()) },
				modeIdxFn,
				190*time.Millisecond,
				12,
				true,
				s.reduceMotion,
			)
			modeStage.Children(func() {
				ui.Show(func() bool { return modeIdxFn() == 0 }, func() {
					glassFieldInput(s.pal, clientQRURISig, field.InputProps{
						Placeholder: "kephal-relay://pair?v=1&r=...&c=7K4M-9P2X",
						Size:        ltheme.Middle,
					}).OnChange(func() {
						s.relay.clientQRURI = clientQRURISig.Peek()
						s.bumpRelay()
					}).Key("relay-client-qr-uri").Style(style.Width(style.Fill))
				}, func() {
					ui.Row().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
						ui.Box().Style(style.Grow(2), style.MinWidth(0)).Children(func() {
							glassFieldInput(s.pal, clientURLSig, field.InputProps{
								Placeholder: "https://kephal-relay.<your-subdomain>.workers.dev",
								Size:        ltheme.Middle,
							}).OnChange(func() {
								s.relay.clientURL = clientURLSig.Peek()
								s.bumpRelay()
							}).Key("relay-client-url").Style(style.Width(style.Fill))
						})
						ui.Box().Style(style.Grow(1), style.MinWidth(140)).Children(func() {
							glassFieldInput(s.pal, clientCodeSig, field.InputProps{
								Placeholder: "7K4M-9P2X",
								Size:        ltheme.Middle,
							}).OnChange(func() {
								s.relay.clientCode = clientCodeSig.Peek()
								s.bumpRelay()
							}).Key("relay-client-code").Style(style.Width(style.Fill))
						})
					})
				})
			})
		})

		// Saved Remote Hosts list
		ui.For(
			func() []domain.RelaySavedHost { return clientFn().SavedHosts },
			func(sh domain.RelaySavedHost) string { return sh.ID },
			func(initialHost domain.RelaySavedHost) {
				hostID := initialHost.ID
				hostFn := func() domain.RelaySavedHost {
					for _, h := range clientFn().SavedHosts {
						if h.ID == hostID {
							return h
						}
					}
					return initialHost
				}
				dividerFn := func() bool {
					hosts := clientFn().SavedHosts
					return len(hosts) > 0 && hosts[len(hosts)-1].ID != hostID
				}
				titleFn := func() string {
					h := hostFn()
					if h.HostName != "" {
						return h.HostName
					}
					return h.PeerID
				}
				isCurrentFn := func() bool {
					cl := clientFn()
					return cl.Connected && cl.HostID == hostID
				}

				s.settingsFlatRowReactive(
					titleFn,
					func() string { return hostFn().RelayURL },
					dividerFn,
					func() {
						ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							ui.Show(func() bool { return !isCurrentFn() }, func() {
								lobeBtn(s.pal, "relay-connect-"+hostID, s.trSig("Connect"), btnOpts{
									Variant: action.Default,
									Size:    ltheme.Small,
									Icon:    kubai.Wifi(),
									LoadingFn: func() bool {
										_ = rx.relayRev.Get()
										return s.relay.clientBusy
									},
								}).OnClick(func() { s.connectRemoteRelayHost(hostID) })
							})
							lobeBtn(s.pal, "relay-remove-"+hostID, s.trSig("Remove"), btnOpts{
								Variant: action.Default,
								Size:    ltheme.Small,
								Icon:    kubai.Trash2(),
							}).OnClick(func() { s.removeRemoteRelayHost(hostID) })
						})
					},
				)
			},
		)
	})
}

func (s *desktop) relayHostMetaInputs(stack bool, hostNameSig, regKeySig *ui.Signal[string]) {
	var sizeAttr style.Attr
	if stack {
		sizeAttr = style.Width(style.Fill)
	} else {
		sizeAttr = style.Of(style.Grow(1), style.MinWidth(0))
	}

	ui.Column().Style(style.Gap(5), sizeAttr).Children(func() {
		ui.Text(s.trSig("Host display name")).Style(
			style.FontSize(12), style.FontWeight(560),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
		)
		glassFieldInput(s.pal, hostNameSig, field.InputProps{
			Placeholder: "My Mac Studio",
			Size:        ltheme.Middle,
		}).OnChange(func() {
			s.relay.hostName = hostNameSig.Peek()
			s.bumpRelay()
		}).Key("relay-host-name-input").Style(style.Width(style.Fill))
	})

	ui.Column().Style(style.Gap(5), sizeAttr).Children(func() {
		ui.Text(s.trSig("Registration key (optional)")).Style(
			style.FontSize(12), style.FontWeight(560),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
		)
		s.glassPasswordField("relay-regkey-input", regKeySig, field.InputProps{
			Placeholder: "RELAY_REGISTRATION_KEY",
			Size:        ltheme.Middle,
		}).OnChange(func() {
			s.relay.regKey = regKeySig.Peek()
			s.bumpRelay()
		}).Style(style.Width(style.Fill))
	})
}

func (s *desktop) relayActivePairingPanel(isNarrow func() bool) {
	rx := s.rxInit()
	pairingFn := func() domain.RelayPairingView {
		_ = rx.relayRev.Get()
		return s.relay.state.Pairing
	}

	renderBody := func() {
		ui.Show(func() bool {
			_ = rx.relayRev.Get()
			return s.relayQRImage() != nil
		}, func() {
			ui.Box().Style(
				style.Width(176), style.Height(176), style.Padding(8), style.Radius(12),
				style.NoShrink(true), style.Align(style.Center), style.Justify(style.Center),
				style.Background(style.Hex("#FFFFFF")),
				style.BorderWidth(1),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			).Children(func() {
				ui.Image(func() ui.ImageSource {
					_ = rx.relayRev.Get()
					return s.relayQRImage()
				}).Fit(ui.Contain).Style(style.Width(160), style.Height(160)).Label("Kephal Relay Pairing QR")
			})
		})
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(8)).Children(func() {
			ui.Text(s.trSig("Scan with mobile or enter short code on a peer PC")).Style(
				style.FontSize(13), style.FontWeight(600),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			ui.Show(func() bool { return pairingFn().PairingCode != "" }, func() {
				ui.Row().Style(
					style.Padding(10, 14), style.Radius(10), style.Align(style.Center), style.Gap(10),
					style.Background(s.palColor(func(p palette) style.Color { return p.CodeBg })),
					style.BorderWidth(1),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.CodeBorder })),
				).Children(func() {
					ui.Text(func() string { return pairingFn().PairingCode }).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontFeatures("tnum"), style.FontSize(22), style.FontWeight(700),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					).Selectable()
					ui.Spacer()
					settingsGlassButton(s.pal, "relay-copy-code-btn", s.trSig("Copy code"), kubai.Copy(), false, false, false, func() {
						code := ui.Untrack(pairingFn).PairingCode
						ui.Current().Clipboard().SetText(code)
						s.pushSaveToast(s.tr("Pairing code copied"))
					})
				})
			})
			ui.Show(func() bool { return pairingFn().QRURI != "" }, func() {
				ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
					ui.Text(func() string { return pairingFn().QRURI }).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
					).Selectable()
					settingsGlassButton(s.pal, "relay-copy-uri-btn", s.trSig("Copy QR URI"), kubai.Copy(), false, false, false, func() {
						uri := ui.Untrack(pairingFn).QRURI
						ui.Current().Clipboard().SetText(uri)
						s.pushSaveToast(s.tr("QR URI copied"))
					})
				})
			})
			ui.Text(func() string {
				_ = rx.language.Get()
				if pairingFn().Kind == "direct" {
					return s.tr("Direct credential QR · Single scan without rendezvous")
				}
				return s.tr("One-time code expires in 5 minutes · Protected by SPAKE2 P-256")
			}).Style(
				style.FontSize(11.5), style.LineHeight(1.4),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
		})
	}

	ui.Show(isNarrow, func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(14), style.Align(style.Center)).Children(renderBody)
	}, func() {
		ui.Row().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(18), style.Align(style.Center)).Children(renderBody)
	})
}

func (s *desktop) relayStatusBadge(p palette, status string, connectedCount int) (string, style.Color, style.Color) {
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
