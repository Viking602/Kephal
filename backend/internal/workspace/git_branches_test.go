package workspace

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestListAndCheckoutBranches(t *testing.T) {
	ctx := context.Background()
	root := t.TempDir()
	remoteDir := filepath.Join(root, "remote.git")
	repoDir := filepath.Join(root, "repo")
	if err := os.MkdirAll(repoDir, 0o755); err != nil {
		t.Fatal(err)
	}
	runGit := func(dir string, args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, out)
		}
	}

	if err := os.MkdirAll(remoteDir, 0o755); err != nil {
		t.Fatal(err)
	}
	runGit(remoteDir, "init", "--bare")
	runGit(repoDir, "init", "-b", "main")
	runGit(repoDir, "config", "user.email", "dev@example.com")
	runGit(repoDir, "config", "user.name", "Dev")
	if err := os.WriteFile(filepath.Join(repoDir, "README.md"), []byte("hello\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(repoDir, "add", "README.md")
	runGit(repoDir, "commit", "-m", "initial")
	runGit(repoDir, "remote", "add", "origin", remoteDir)
	runGit(repoDir, "push", "-u", "origin", "main")

	// Create a remote-only branch by pushing then deleting local copy.
	runGit(repoDir, "checkout", "-b", "feat/remote-only")
	if err := os.WriteFile(filepath.Join(repoDir, "remote.txt"), []byte("r\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(repoDir, "add", "remote.txt")
	runGit(repoDir, "commit", "-m", "remote commit")
	runGit(repoDir, "push", "-u", "origin", "feat/remote-only")

	// Create another local branch, then return to main.
	runGit(repoDir, "checkout", "main")
	runGit(repoDir, "branch", "-D", "feat/remote-only")
	runGit(repoDir, "checkout", "-b", "feat/local")
	runGit(repoDir, "checkout", "main")

	res, err := ListBranches(ctx, repoDir)
	if err != nil {
		t.Fatalf("ListBranches: %v", err)
	}
	if res.Current != "main" || res.Detached {
		t.Fatalf("expected current=main detached=false, got %+v", res)
	}
	if len(res.Branches) < 3 {
		t.Fatalf("expected main, feat/local, and origin/feat/remote-only, got %+v", res.Branches)
	}
	if !res.Branches[0].Current || res.Branches[0].Name != "main" {
		t.Fatalf("expected current branch main pinned first, got %+v", res.Branches[0])
	}
	hasLocal, hasRemote, dupMain := false, false, false
	for _, b := range res.Branches {
		if !b.Remote && b.Name == "feat/local" {
			hasLocal = true
		}
		if b.Remote && b.Name == "origin/feat/remote-only" {
			hasRemote = true
		}
		if b.Remote && b.Name == "origin/main" {
			dupMain = true
		}
	}
	if !hasLocal || !hasRemote || dupMain {
		t.Fatalf("unexpected branch inventory: hasLocal=%v hasRemote=%v dupMain=%v branches=%+v", hasLocal, hasRemote, dupMain, res.Branches)
	}

	// Switch to existing local branch.
	br, sha, err := CheckoutBranch(ctx, repoDir, "feat/local", false, false)
	if err != nil || br != "feat/local" || sha == "" {
		t.Fatalf("CheckoutBranch local failed: br=%q sha=%q err=%v", br, sha, err)
	}

	// Create and switch to a brand-new branch.
	br, sha, err = CheckoutBranch(ctx, repoDir, "feat/new-ui", true, false)
	if err != nil || br != "feat/new-ui" || sha == "" {
		t.Fatalf("CheckoutBranch create failed: br=%q sha=%q err=%v", br, sha, err)
	}

	// Switch to remote-only branch (auto-tracks local feat/remote-only).
	br, sha, err = CheckoutBranch(ctx, repoDir, "origin/feat/remote-only", false, true)
	if err != nil || br != "feat/remote-only" || sha == "" {
		t.Fatalf("CheckoutBranch remote failed: br=%q sha=%q err=%v", br, sha, err)
	}

	// Reject unsafe flag-like branch names.
	if _, _, err := CheckoutBranch(ctx, repoDir, "--orphan", true, false); err == nil {
		t.Fatal("expected error for flag-like branch name")
	}
}
