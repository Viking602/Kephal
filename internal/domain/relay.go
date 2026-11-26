package domain

import "strings"

// RelayConfig persists user-configured Vortex Relay Host settings in settings.json.
// RelayURL defaults to empty so users configure their own Cloudflare Workers or self-hosted relay.
type RelayConfig struct {
	Enabled         bool   `json:"enabled,omitempty"`
	RelayURL        string `json:"relay_url,omitempty"`
	HostName        string `json:"host_name,omitempty"`
	RegistrationKey string `json:"registration_key,omitempty"`
}

// NormalizeRelayConfig trims whitespace from RelayConfig fields.
func NormalizeRelayConfig(c RelayConfig) RelayConfig {
	c.RelayURL = strings.TrimRight(strings.TrimSpace(c.RelayURL), "/")
	c.HostName = strings.TrimSpace(c.HostName)
	c.RegistrationKey = strings.TrimSpace(c.RegistrationKey)
	return c
}

// RelayPeerView summarizes an authorized paired device for UI & CLI display (never exposing PeerSecret).
type RelayPeerView struct {
	PeerID     string `json:"peer_id"`
	Label      string `json:"label,omitempty"`
	Mode       string `json:"mode"`
	CreatedAt  string `json:"created_at,omitempty"`
	LastSeenAt string `json:"last_seen_at,omitempty"`
	Online     bool   `json:"online"`
	SAS        string `json:"sas,omitempty"`
}

// RelayPairingView describes the active (or most recently completed) pairing session.
type RelayPairingView struct {
	Active         bool   `json:"active"`
	Kind           string `json:"kind,omitempty"` // "spake2" | "direct"
	PairingCode    string `json:"pairing_code,omitempty"`
	QRURI          string `json:"qr_uri,omitempty"`
	QRPNGBase64    string `json:"qr_png_base64,omitempty"`
	ExpiresAt      string `json:"expires_at,omitempty"`
	LastPairedPeer string `json:"last_paired_peer,omitempty"`
	LastPairedSAS  string `json:"last_paired_sas,omitempty"`
	Error          string `json:"error,omitempty"`
}

// RelaySavedHost represents a saved remote Vortex Host entry for Peer PC Client mode (secret redacted).
type RelaySavedHost struct {
	ID              string `json:"id"`
	HostName        string `json:"host_name"`
	RelayURL        string `json:"relay_url"`
	PeerID          string `json:"peer_id"`
	HostFingerprint string `json:"host_fingerprint,omitempty"`
	Mode            string `json:"mode,omitempty"`
	CreatedAt       string `json:"created_at,omitempty"`
	LastConnectedAt string `json:"last_connected_at,omitempty"`
}

// RelayClientView describes Vortex's Peer PC Client connection to a remote Vortex Host.
type RelayClientView struct {
	Connected  bool             `json:"connected"`
	HostID     string           `json:"host_id,omitempty"`
	HostName   string           `json:"host_name,omitempty"`
	RelayURL   string           `json:"relay_url,omitempty"`
	PeerID     string           `json:"peer_id,omitempty"`
	SAS        string           `json:"sas,omitempty"`
	RTTMs      int64            `json:"rtt_ms,omitempty"`
	Error      string           `json:"error,omitempty"`
	SavedHosts []RelaySavedHost `json:"saved_hosts,omitempty"`
}

// RelayState is the complete Host + Client relay snapshot returned by `relay.status`.
type RelayState struct {
	Config          RelayConfig      `json:"config"`
	Status          string           `json:"status"` // "disconnected" | "connecting" | "connected"
	HostName        string           `json:"host_name,omitempty"`
	HostFingerprint string           `json:"host_fingerprint,omitempty"`
	ConnectedCount  int              `json:"connected_count"`
	LastError       string           `json:"last_error,omitempty"`
	Peers           []RelayPeerView  `json:"peers,omitempty"`
	Pairing         RelayPairingView `json:"pairing"`
	Client          RelayClientView  `json:"client"`
}
