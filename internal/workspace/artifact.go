package workspace

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"akivli/internal/domain"
)

type SnapshotFile struct {
	Change
	Digest    string
	AddedText string `json:",omitempty"`
}

type Snapshot struct {
	BaseCommit, Branch, Head, Patch string
	Files                           []SnapshotFile
}

func Capture(ctx context.Context, t domain.Thread) (Snapshot, error) {
	if !t.HasGitBaseline() {
		return Snapshot{Files: []SnapshotFile{}}, nil
	}
	changes, err := Changes(ctx, t)
	if err != nil {
		return Snapshot{}, err
	}
	head, err := git(ctx, t.Worktree, "rev-parse", "--verify", "HEAD")
	if err != nil {
		return Snapshot{}, err
	}
	out := Snapshot{BaseCommit: t.BaseCommit, Branch: t.Branch, Head: string(head), Files: []SnapshotFile{}}
	args := []string{"diff", "--binary", "--no-ext-diff", "--no-textconv", "--no-renames", t.BaseCommit, "--"}
	var untrackedBytes int
	for _, change := range changes {
		file := SnapshotFile{Change: change}
		if change.Status != "D" {
			contents, err := ReadFile(t.Worktree, change.Path)
			if err != nil {
				return out, fmt.Errorf("capture %s: %w", change.Path, err)
			}
			file.Digest = contents.Digest
			if change.Status == "?" {
				if contents.Binary {
					return out, fmt.Errorf("cannot freeze the untracked binary file %s", change.Path)
				}
				untrackedBytes += len(contents.Text)
				if untrackedBytes > 4<<20 {
					return out, errors.New("untracked text exceeds the snapshot limit")
				}
				file.AddedText = contents.Text
			}
		}
		if change.Status != "?" {
			args = append(args, ":(literal)"+change.Path)
		}
		out.Files = append(out.Files, file)
	}
	if len(args) > 7 {
		patch, err := git(ctx, t.Worktree, args...)
		if err != nil {
			return out, err
		}
		out.Patch = string(patch)
	}
	return out, nil
}

func SaveArtifact(dir, runID, kind string, value any) (domain.Artifact, error) {
	raw, err := json.Marshal(value)
	if err != nil {
		return domain.Artifact{}, err
	}
	hash := domain.Digest(raw)
	parent := filepath.Join(dir, "artifacts")
	if err := os.MkdirAll(parent, 0700); err != nil {
		return domain.Artifact{}, err
	}
	name := filepath.Join(parent, hash+".json")
	if old, err := os.ReadFile(name); err == nil {
		if domain.Digest(old) != hash {
			return domain.Artifact{}, errors.New("artifact digest mismatch")
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return domain.Artifact{}, err
	} else {
		temp, err := os.CreateTemp(parent, ".artifact-")
		if err != nil {
			return domain.Artifact{}, err
		}
		defer os.Remove(temp.Name())
		_, writeErr := temp.Write(raw)
		if writeErr == nil {
			writeErr = temp.Sync()
		}
		if err = errors.Join(writeErr, temp.Close()); err != nil {
			return domain.Artifact{}, err
		}
		if err := os.Rename(temp.Name(), name); err != nil {
			return domain.Artifact{}, err
		}
	}
	return domain.Artifact{ID: domain.ID(), RunID: runID, Kind: kind, Digest: hash, Size: int64(len(raw))}, nil
}

func LoadArtifact(dir string, a domain.Artifact) ([]byte, error) {
	if decoded, err := hex.DecodeString(a.Digest); err != nil || len(decoded) != 32 || a.Size > 12<<20 {
		return nil, fmt.Errorf("invalid artifact metadata or size")
	}
	path := filepath.Join(dir, "artifacts", a.Digest+".json")
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() != a.Size {
		return nil, fmt.Errorf("artifact size mismatch")
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if int64(len(b)) != a.Size || domain.Digest(b) != a.Digest {
		return nil, fmt.Errorf("artifact digest mismatch")
	}
	return b, nil
}
