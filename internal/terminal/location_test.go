package terminal

import "testing"

func TestParseOSC7URI(t *testing.T) {
	cases := []struct {
		in       string
		wantHost string
		wantPath string
		wantOK   bool
	}{
		{
			in:       "file:///Users/viking/GolandProjects/Akivili",
			wantHost: "",
			wantPath: "/Users/viking/GolandProjects/Akivili",
			wantOK:   true,
		},
		{
			in:       "file://MacBook.local/Users/viking/my%20repo/",
			wantHost: "MacBook.local",
			wantPath: "/Users/viking/my repo",
			wantOK:   true,
		},
		{
			in:       "file://shark-26-73/var/log/nginx",
			wantHost: "shark-26-73",
			wantPath: "/var/log/nginx",
			wantOK:   true,
		},
		{
			in:       "file:///C:/Users/dev/project/",
			wantHost: "",
			wantPath: "C:/Users/dev/project",
			wantOK:   true,
		},
		{
			in:     "https://example.com/foo",
			wantOK: false,
		},
		{
			in:     "file://host-without-path",
			wantOK: false,
		},
	}
	for _, tc := range cases {
		host, path, ok := parseOSC7URI(tc.in)
		if ok != tc.wantOK || host != tc.wantHost || path != tc.wantPath {
			t.Errorf("parseOSC7URI(%q) = (%q, %q, %v), want (%q, %q, %v)",
				tc.in, host, path, ok, tc.wantHost, tc.wantPath, tc.wantOK)
		}
	}
}

func TestParseShellPrompt(t *testing.T) {
	valid := []struct {
		in   string
		user string
		host string
		dir  string
		cmd  string
	}{
		{
			in:   "[maintain@shark-26-73 ~]$ ",
			user: "maintain", host: "shark-26-73", dir: "~", cmd: "",
		},
		{
			in:   "[maintain@shark-26-73 ~]$ ssh 172.28.25.249",
			user: "maintain", host: "shark-26-73", dir: "~", cmd: "ssh 172.28.25.249",
		},
		{
			in:   "[root@ywzx-harbor-25-109 /var/log]# tail -f messages",
			user: "root", host: "ywzx-harbor-25-109", dir: "/var/log", cmd: "tail -f messages",
		},
		{
			in:   "(venv) ubuntu@10.0.1.5:~/app$ python3 server.py",
			user: "ubuntu", host: "10.0.1.5", dir: "~/app", cmd: "python3 server.py",
		},
		{
			in:   "viking@MacBook-Pro Akivili % git status",
			user: "viking", host: "MacBook-Pro", dir: "Akivili", cmd: "git status",
		},
	}
	for _, tc := range valid {
		u, h, d, c, ok := parseShellPrompt(tc.in)
		if !ok || u != tc.user || h != tc.host || d != tc.dir || c != tc.cmd {
			t.Errorf("parseShellPrompt(%q) = (%q,%q,%q,%q,%v), want (%q,%q,%q,%q,true)",
				tc.in, u, h, d, c, ok, tc.user, tc.host, tc.dir, tc.cmd)
		}
	}

	invalid := []string{
		"maintain@172.28.26.191",
		"config.yaml.example  maintain@172.28.26.191  tmp",
		"https://user@host:8080/foo$bar",
		"Author: Alice <alice@example.com>",
		"plain output line",
	}
	for _, line := range invalid {
		if u, h, d, c, ok := parseShellPrompt(line); ok {
			t.Errorf("parseShellPrompt(%q) unexpectedly matched (%q,%q,%q,%q)", line, u, h, d, c)
		}
	}
}

func TestParseSSHCommand(t *testing.T) {
	cases := []struct {
		cmd  string
		want string
		ok   bool
	}{
		{"ssh 172.28.25.249", "172.28.25.249", true},
		{"ssh -p 2222 -i ~/.ssh/id_ed25519 maintain@172.28.26.73", "maintain@172.28.26.73", true},
		{"ssh -l root -o StrictHostKeyChecking=no 10.0.0.8", "root@10.0.0.8", true},
		{"sshpass -p supersecret ssh -tt deploy@prod.internal", "deploy@prod.internal", true},
		{"clear && ssh bastion-01", "bastion-01", true},
		{"sftp ops@172.28.25.10:/data/export", "ops@172.28.25.10", true},
		{"mosh dev@box.example.com", "dev@box.example.com", true},
		{"ssh ssh://admin@192.168.1.50:2222", "admin@192.168.1.50:2222", true},
		{"ls -la", "", false},
		{"echo ssh 1.2.3.4", "", false},
	}
	for _, tc := range cases {
		got, ok := parseSSHCommand(tc.cmd)
		if ok != tc.ok || got != tc.want {
			t.Errorf("parseSSHCommand(%q) = (%q, %v), want (%q, %v)", tc.cmd, got, ok, tc.want, tc.ok)
		}
	}
}

func TestScreenNestedSSHFlowMatchesRealSession(t *testing.T) {
	sc := newScreen(Size{Cols: 120, Rows: 30})
	sc.loc.initCwd("/Users/viking/GolandProjects/Akivili")

	feed := func(s string) {
		sc.rev++
		sc.parser.feed(sc, []byte(s))
	}

	// 1. Initial local directory state.
	snap := sc.locationSnapshot()
	if snap.Cwd != "/Users/viking/GolandProjects/Akivili" || snap.Location != "" {
		t.Fatalf("unexpected initial snapshot: %+v", snap)
	}

	// 2. Remote bastion prompt without OSC 0.
	feed("[maintain@shark-26-73 ~]$ ")
	snap = sc.locationSnapshot()
	if snap.Location != "maintain@shark-26-73:~" {
		t.Fatalf("expected bastion location maintain@shark-26-73:~, got %+v", snap)
	}

	// 3. Hop from bastion to 172.28.25.249: immediately displays target IP while connecting.
	feed("ssh 172.28.25.249\r\nAre you sure you want to continue connecting (yes/no)? ")
	snap = sc.locationSnapshot()
	if snap.Location != "172.28.25.249" || snap.RemoteTarget != "172.28.25.249" {
		t.Fatalf("expected connecting target 172.28.25.249, got %+v", snap)
	}

	// 4. Connected to target host with its own prompt; ls output containing user@ip filenames must not confuse tracker.
	feed("yes\r\nLast login: Tue Dec  8 14:15:55 2026 from 172.28.25.40\r\n[maintain@ywzx-harbor-25-109 ~]$ ls\r\n")
	feed("config.yaml.example   maintain@172.28.26.191   shark-cmdb-backups\r\n[maintain@ywzx-harbor-25-109 ~]$ ")
	snap = sc.locationSnapshot()
	if snap.Location != "maintain@ywzx-harbor-25-109:~" || snap.RemoteTarget != "172.28.25.249" {
		t.Fatalf("expected nested host location with target IP preserved, got %+v", snap)
	}

	// 5. Exit nested hop -> immediately restores bastion host.
	feed("exit\r\n登出\r\nConnection to 172.28.25.249 closed.\r\n[maintain@shark-26-73 ~]$ ")
	snap = sc.locationSnapshot()
	if snap.Location != "maintain@shark-26-73:~" || snap.RemoteTarget != "" {
		t.Fatalf("expected restored bastion location after nested exit, got %+v", snap)
	}

	// 6. Exit bastion back to local shell -> clears remote state and preserves local CWD.
	feed("exit\r\n登出\r\nConnection to 172.28.26.73 closed.\r\n")
	sc.applyForegroundProbe("", true, "/Users/viking/GolandProjects/Akivili")
	snap = sc.locationSnapshot()
	if snap.Location != "" || snap.RemoteTarget != "" || snap.Cwd != "/Users/viking/GolandProjects/Akivili" {
		t.Fatalf("expected clean return to local CWD after exiting bastion, got %+v", snap)
	}
}

func TestScreenSSHGenericHostAndStaleRemoteTitleCleanup(t *testing.T) {
	sc := newScreen(Size{Cols: 100, Rows: 24})
	sc.loc.initCwd("/Users/viking/GolandProjects/Akivili")

	feed := func(s string) {
		sc.rev++
		sc.parser.feed(sc, []byte(s))
	}

	// Foreground ssh probe detects first-hop target even before prompt appears.
	if !sc.applyForegroundProbe("root@172.28.25.249", false, "") {
		t.Fatal("expected foreground SSH probe to report state change")
	}
	// Remote container prompt uses generic "localhost"; keep target IP instead of regressing to localhost.
	feed("[root@localhost ~]$ ")
	snap := sc.locationSnapshot()
	if snap.Location != "root@172.28.25.249" {
		t.Fatalf("expected generic remote localhost to keep SSH target root@172.28.25.249, got %+v", snap)
	}

	// Remote emits OSC 0 while in SSH, then SSH exits quietly back to local shell without local OSC 0.
	feed("\x1b]0;root@prod-api:/srv\x07")
	if got := sc.locationSnapshot().Title; got != "root@prod-api:/srv" {
		t.Fatalf("expected remote OSC title, got %q", got)
	}
	if !sc.applyForegroundProbe("", true, "/Users/viking/GolandProjects/shark-cmdb") {
		t.Fatal("expected returning to local shell to report state change")
	}
	snap = sc.locationSnapshot()
	if snap.Title != "" || snap.Location != "" || snap.Cwd != "/Users/viking/GolandProjects/shark-cmdb" {
		t.Fatalf("expected stale remote OSC title cleared and local CWD updated, got %+v", snap)
	}

	// OSC 7 updates local CWD directly.
	feed("\x1b]7;file:///Users/viking/GolandProjects/other-dir\x07")
	if got := sc.locationSnapshot().Cwd; got != "/Users/viking/GolandProjects/other-dir" {
		t.Fatalf("expected OSC 7 to update local CWD, got %q", got)
	}
}
