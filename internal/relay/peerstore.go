package relay

import (
	"errors"
	"os"
	"path/filepath"
	"sync"

	"github.com/MoeForge/moego/json"
)

// AuthorizedPeer represents a paired device persisted locally on the Host PC.
type AuthorizedPeer struct {
	PeerID     string `json:"peerId"`
	PeerSecret string `json:"peerSecret"`
	Label      string `json:"label,omitempty"`
	Mode       string `json:"mode"` // "paired" | "static"
	CreatedAt  string `json:"createdAt"`
	LastSeenAt string `json:"lastSeenAt,omitempty"`
}

// PeerStore persists the Host's tunnel identity and authorized peers locally.
type PeerStore interface {
	GetIdentity() (*HostTunnelIdentity, error)
	SaveIdentity(identity *HostTunnelIdentity) error
	GetPeer(peerID string) (*AuthorizedPeer, error)
	SavePeer(peer AuthorizedPeer) error
	DeletePeer(peerID string) (bool, error)
	ListPeers() ([]AuthorizedPeer, error)
}

// MemoryPeerStore is an in-memory PeerStore for tests and ephemeral hosts.
type MemoryPeerStore struct {
	mu       sync.RWMutex
	identity *HostTunnelIdentity
	peers    map[string]AuthorizedPeer
}

func NewMemoryPeerStore() *MemoryPeerStore {
	return &MemoryPeerStore{peers: make(map[string]AuthorizedPeer)}
}

func (s *MemoryPeerStore) GetIdentity() (*HostTunnelIdentity, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.identity == nil {
		return nil, nil
	}
	cp := *s.identity
	return &cp, nil
}

func (s *MemoryPeerStore) SaveIdentity(identity *HostTunnelIdentity) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if identity == nil {
		s.identity = nil
		return nil
	}
	cp := *identity
	s.identity = &cp
	return nil
}

func (s *MemoryPeerStore) GetPeer(peerID string) (*AuthorizedPeer, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	p, ok := s.peers[peerID]
	if !ok {
		return nil, nil
	}
	return &p, nil
}

func (s *MemoryPeerStore) SavePeer(peer AuthorizedPeer) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.peers[peer.PeerID] = peer
	return nil
}

func (s *MemoryPeerStore) DeletePeer(peerID string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.peers[peerID]; !ok {
		return false, nil
	}
	delete(s.peers, peerID)
	return true, nil
}

func (s *MemoryPeerStore) ListPeers() ([]AuthorizedPeer, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]AuthorizedPeer, 0, len(s.peers))
	for _, p := range s.peers {
		out = append(out, p)
	}
	return out, nil
}

type hostStateFile struct {
	Version  int                 `json:"version"`
	Identity *HostTunnelIdentity `json:"identity"`
	Peers    []AuthorizedPeer    `json:"peers"`
}

// FilePeerStore persists Host identity and authorized peers in a 0600 JSON file
// compatible with vortex-relay's FilePeerStore (`host.json`).
type FilePeerStore struct {
	mu       sync.Mutex
	filePath string
	loaded   bool
	state    hostStateFile
}

func NewFilePeerStore(filePath string) *FilePeerStore {
	return &FilePeerStore{
		filePath: filePath,
		state:    hostStateFile{Version: 1, Peers: []AuthorizedPeer{}},
	}
}

func (s *FilePeerStore) ensureLoadedLocked() error {
	if s.loaded {
		return nil
	}
	b, err := os.ReadFile(s.filePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			s.state = hostStateFile{Version: 1, Peers: []AuthorizedPeer{}}
			s.loaded = true
			return nil
		}
		return err
	}
	var parsed hostStateFile
	if err := json.Unmarshal(b, &parsed); err != nil {
		s.state = hostStateFile{Version: 1, Peers: []AuthorizedPeer{}}
	} else {
		if parsed.Version == 0 {
			parsed.Version = 1
		}
		if parsed.Peers == nil {
			parsed.Peers = []AuthorizedPeer{}
		}
		s.state = parsed
	}
	s.loaded = true
	return nil
}

func (s *FilePeerStore) persistLocked() error {
	dir := filepath.Dir(s.filePath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".relay-host-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	if err := enc.Encode(s.state); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, s.filePath)
}

func (s *FilePeerStore) GetIdentity() (*HostTunnelIdentity, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ensureLoadedLocked(); err != nil {
		return nil, err
	}
	if s.state.Identity == nil {
		return nil, nil
	}
	cp := *s.state.Identity
	return &cp, nil
}

func (s *FilePeerStore) SaveIdentity(identity *HostTunnelIdentity) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ensureLoadedLocked(); err != nil {
		return err
	}
	if identity == nil {
		s.state.Identity = nil
	} else {
		cp := *identity
		s.state.Identity = &cp
	}
	return s.persistLocked()
}

func (s *FilePeerStore) GetPeer(peerID string) (*AuthorizedPeer, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ensureLoadedLocked(); err != nil {
		return nil, err
	}
	for _, p := range s.state.Peers {
		if p.PeerID == peerID {
			cp := p
			return &cp, nil
		}
	}
	return nil, nil
}

func (s *FilePeerStore) SavePeer(peer AuthorizedPeer) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ensureLoadedLocked(); err != nil {
		return err
	}
	replaced := false
	for i := range s.state.Peers {
		if s.state.Peers[i].PeerID == peer.PeerID {
			s.state.Peers[i] = peer
			replaced = true
			break
		}
	}
	if !replaced {
		s.state.Peers = append(s.state.Peers, peer)
	}
	return s.persistLocked()
}

func (s *FilePeerStore) DeletePeer(peerID string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ensureLoadedLocked(); err != nil {
		return false, err
	}
	idx := -1
	for i := range s.state.Peers {
		if s.state.Peers[i].PeerID == peerID {
			idx = i
			break
		}
	}
	if idx < 0 {
		return false, nil
	}
	s.state.Peers = append(s.state.Peers[:idx], s.state.Peers[idx+1:]...)
	return true, s.persistLocked()
}

func (s *FilePeerStore) ListPeers() ([]AuthorizedPeer, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ensureLoadedLocked(); err != nil {
		return nil, err
	}
	out := make([]AuthorizedPeer, len(s.state.Peers))
	copy(out, s.state.Peers)
	return out, nil
}
