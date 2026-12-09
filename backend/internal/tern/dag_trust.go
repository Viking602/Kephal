package tern

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
)

// TrustRecord stores the verified directory content hash and confirmation timestamp
// for a trusted project-level workflow or node plugin package.
type TrustRecord struct {
	Hash      string    `json:"hash"`
	TrustedAt time.Time `json:"trusted_at"`
}

// TrustStore persists trusted package directory hashes in `<dataDir>/trust.json`.
type TrustStore struct {
	Packages map[string]TrustRecord `json:"packages"`
}

func init() {
	checkProjectTrust = CheckPackageTrust
}

func trustStorePath(dataDir string) string {
	if strings.TrimSpace(dataDir) == "" {
		return ""
	}
	return filepath.Join(dataDir, "trust.json")
}

func canonicalTrustDir(dir string) (string, error) {
	abs, err := filepath.Abs(strings.TrimSpace(dir))
	if err != nil {
		return "", err
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		abs = resolved
	}
	return filepath.Clean(abs), nil
}

// ComputePackageHash computes a deterministic SHA-256 digest over all regular
// files in pkgDir sorted by relative slash path. Symlinks escaping pkgDir are rejected.
func ComputePackageHash(pkgDir string) (string, error) {
	absDir, err := canonicalTrustDir(pkgDir)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(absDir)
	if err != nil {
		return "", err
	}
	if !info.IsDir() {
		return "", fmt.Errorf("package path %q is not a directory", pkgDir)
	}

	var relFiles []string
	err = filepath.WalkDir(absDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if p == absDir {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			target, serr := filepath.EvalSymlinks(p)
			if serr != nil {
				return fmt.Errorf("unresolvable symlink in package: %s", p)
			}
			if !isPathUnderDir(target, absDir) {
				return fmt.Errorf("symlink %q escapes package directory %q", p, absDir)
			}
			tinfo, serr := os.Stat(target)
			if serr != nil {
				return serr
			}
			if tinfo.IsDir() {
				return nil
			}
		} else if d.IsDir() {
			return nil
		}
		rel, rerr := filepath.Rel(absDir, p)
		if rerr != nil {
			return rerr
		}
		relFiles = append(relFiles, filepath.ToSlash(rel))
		return nil
	})
	if err != nil {
		return "", err
	}
	sort.Strings(relFiles)

	h := sha256.New()
	for _, rel := range relFiles {
		full := filepath.Join(absDir, filepath.FromSlash(rel))
		content, rerr := os.ReadFile(full)
		if rerr != nil {
			return "", rerr
		}
		_, _ = h.Write([]byte(rel))
		_, _ = h.Write([]byte{0})
		_, _ = h.Write([]byte(strconv.Itoa(len(content))))
		_, _ = h.Write([]byte{0})
		_, _ = h.Write(content)
		_, _ = h.Write([]byte{'\n'})
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil)), nil
}

// LoadTrustStore reads `<dataDir>/trust.json`. A missing file returns an empty store.
func LoadTrustStore(dataDir string) (TrustStore, error) {
	ts := TrustStore{Packages: make(map[string]TrustRecord)}
	p := trustStorePath(dataDir)
	if p == "" {
		return ts, nil
	}
	raw, err := os.ReadFile(p)
	if err != nil {
		if os.IsNotExist(err) {
			return ts, nil
		}
		return ts, err
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return ts, nil
	}
	if err := json.Unmarshal(raw, &ts); err != nil {
		return TrustStore{Packages: make(map[string]TrustRecord)}, err
	}
	if ts.Packages == nil {
		ts.Packages = make(map[string]TrustRecord)
	}
	return ts, nil
}

// SaveTrustStore atomically writes `<dataDir>/trust.json` with 0600 permissions.
func SaveTrustStore(dataDir string, ts TrustStore) error {
	p := trustStorePath(dataDir)
	if p == "" {
		return fmt.Errorf("dataDir is required to save trust store")
	}
	if ts.Packages == nil {
		ts.Packages = make(map[string]TrustRecord)
	}
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(ts, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, p); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	_ = os.Chmod(p, 0o600)
	return nil
}

// TrustPackage computes the current directory hash of pkgDir and records it in
// `<dataDir>/trust.json`.
func TrustPackage(dataDir, pkgDir string) (TrustRecord, error) {
	absDir, err := canonicalTrustDir(pkgDir)
	if err != nil {
		return TrustRecord{}, err
	}
	hash, err := ComputePackageHash(absDir)
	if err != nil {
		return TrustRecord{}, err
	}
	ts, err := LoadTrustStore(dataDir)
	if err != nil {
		return TrustRecord{}, err
	}
	rec := TrustRecord{
		Hash:      hash,
		TrustedAt: time.Now().UTC(),
	}
	ts.Packages[absDir] = rec
	if err := SaveTrustStore(dataDir, ts); err != nil {
		return TrustRecord{}, err
	}
	return rec, nil
}

// RevokePackageTrust removes pkgDir from `<dataDir>/trust.json`.
func RevokePackageTrust(dataDir, pkgDir string) error {
	absDir, err := canonicalTrustDir(pkgDir)
	if err != nil {
		return err
	}
	ts, err := LoadTrustStore(dataDir)
	if err != nil {
		return err
	}
	delete(ts.Packages, absDir)
	return SaveTrustStore(dataDir, ts)
}

// CheckPackageTrust verifies that pkgDir is recorded in `<dataDir>/trust.json`
// and that its current content hash matches the recorded hash.
func CheckPackageTrust(dataDir, pkgDir string) (bool, string, error) {
	absDir, err := canonicalTrustDir(pkgDir)
	if err != nil {
		return false, "invalid package directory", err
	}
	ts, err := LoadTrustStore(dataDir)
	if err != nil {
		return false, "failed to load trust store", err
	}
	rec, ok := ts.Packages[absDir]
	if !ok || strings.TrimSpace(rec.Hash) == "" {
		return false, "untrusted project package", nil
	}
	curHash, err := ComputePackageHash(absDir)
	if err != nil {
		return false, "failed to hash package", err
	}
	if curHash != rec.Hash {
		return false, "package content modified after trust confirmation", nil
	}
	return true, "", nil
}

// TrustPackage records trust for a project package using the Manager's dataDir.
func (m *Manager) TrustPackage(pkgDir string) (TrustRecord, error) {
	return TrustPackage(m.dataDir, pkgDir)
}

// RevokePackageTrust removes trust for a project package using the Manager's dataDir.
func (m *Manager) RevokePackageTrust(pkgDir string) error {
	return RevokePackageTrust(m.dataDir, pkgDir)
}

// ListTrustedPackages returns all saved trust records from `<dataDir>/trust.json`.
func (m *Manager) ListTrustedPackages() (TrustStore, error) {
	return LoadTrustStore(m.dataDir)
}
