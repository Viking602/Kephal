package ui

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"kephal/internal/ipc"
)

func TestSaturatedWriteQueueClearsBusyFlags(t *testing.T) {
	s := demoDesktop()
	s.ctx = t.Context()
	s.prefs.Language = "en"
	s.writes = make(chan func(context.Context), 1)
	s.writes <- func(context.Context) {}
	s.postOverride = func(func()) { t.Error("a rejected action should finish on the calling thread") }

	var dropErr error
	s.queueOrFail(func(context.Context) { t.Error("a rejected action ran") }, func(err error) {
		dropErr = err
	})
	if dropErr == nil {
		t.Fatal("a full queue did not invoke its error callback")
	}

	s.openNewFor(s.project)
	s.newDraft = "start a session"
	s.sendNewSession()
	if s.newSending || s.newDraft != "start a session" {
		t.Fatalf("rejected thread.create left sending=%v, draft=%q", s.newSending, s.newDraft)
	}

	v := s.session("thr-1")
	v.draft = "keep the draft"
	s.send("thr-1")
	if v.sending || v.draft != "keep the draft" {
		t.Fatalf("rejected run.send left sending=%v, draft=%q", v.sending, v.draft)
	}

	if _, err := s.draftSettingsForSave(); err != nil {
		t.Fatalf("settings fixture cannot be saved: %v", err)
	}
	s.saveRuntimeSettings()
	if s.settingsSaving || s.settingsSaved {
		t.Fatalf("rejected settings.save left saving=%v, saved=%v", s.settingsSaving, s.settingsSaved)
	}
	if len(s.writes) != 1 {
		t.Fatalf("full queue contained %d actions after rejection", len(s.writes))
	}
}

func TestPersistLayoutWritesWithoutSessionQueue(t *testing.T) {
	s := &desktop{
		ctx:    t.Context(),
		client: ipc.Client{DataDir: t.TempDir()},
		writes: make(chan func(context.Context), 1),
		prefs:  prefs{Language: "en", Sidebar: sidebarDefaultWidth},
	}
	s.lastPrefs = clonePrefs(s.prefs)
	s.prefs.ShowWorkspace = true
	s.persistLayout()
	s.prefs.ShowChecks = true
	s.persistLayout()
	if s.layoutWrites != nil {
		t.Cleanup(func() {
			close(s.layoutWrites)
			select {
			case <-s.layoutDone:
			case <-time.After(3 * time.Second):
				t.Error("layout writer did not stop")
			}
		})
	}
	if len(s.writes) != 0 {
		t.Fatal("layout persistence used the session write queue")
	}

	timeout := time.NewTimer(3 * time.Second)
	defer timeout.Stop()
	poll := time.NewTicker(10 * time.Millisecond)
	defer poll.Stop()
	path := filepath.Join(s.client.DataDir, "layout.json")
	for {
		select {
		case <-timeout.C:
			t.Fatal("background writer did not persist the latest layout")
		case <-poll.C:
			raw, err := os.ReadFile(path)
			if err != nil {
				continue
			}
			var saved prefs
			if err := json.Unmarshal(raw, &saved); err != nil {
				t.Fatal(err)
			}
			if saved.ShowWorkspace && saved.ShowChecks {
				return
			}
		}
	}
}

func TestSlowRPCsLeaveSessionWritesAvailable(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	arrived := make(chan string, 8)
	release := make(chan struct{})
	serverDone := make(chan struct{})
	go func() {
		defer close(serverDone)
		_ = ipc.Serve(ctx, listener, func(ctx context.Context, req ipc.Request) (any, error) {
			arrived <- req.Method
			switch req.Method {
			case "project.clone", "board.generate", "tern.spawn":
				select {
				case <-release:
				case <-ctx.Done():
					return nil, ctx.Err()
				}
			}
			return nil, nil
		})
	}()

	posts := make(chan func(), 8)
	s := &desktop{
		ctx:          ctx,
		client:       ipc.Client{DataDir: dir},
		writes:       make(chan func(context.Context), 8),
		cliWrites:    make(chan func(context.Context), 8),
		slowRPCSlots: make(chan struct{}, 8),
		postOverride: func(fn func()) { posts <- fn },
	}
	writeDone := make(chan struct{})
	go func() {
		defer close(writeDone)
		s.writeLoop()
	}()
	cliDone := make(chan struct{})
	go func() {
		defer close(cliDone)
		writeQueue(ctx, s.cliWrites)
	}()
	t.Cleanup(func() {
		cancel()
		timeout := time.After(3 * time.Second)
		for _, done := range []<-chan struct{}{writeDone, cliDone, serverDone} {
			select {
			case <-done:
			case <-timeout:
				t.Error("RPC workers did not stop")
				return
			}
		}
	})

	timeout := time.After(4 * time.Second)
	waitArrival := func(want string) {
		t.Helper()
		select {
		case method := <-arrived:
			if method != want {
				t.Fatalf("daemon received %s, want %s", method, want)
			}
		case <-timeout:
			t.Fatalf("%s did not reach the daemon while other RPCs were pending", want)
		}
	}
	for _, method := range []string{"project.clone", "board.generate", "tern.spawn"} {
		s.call(method, nil, nil, nil)
		waitArrival(method)
	}
	completed := 0
	for _, method := range []string{"thread.create", "run.send", "run.cancel"} {
		s.call(method, nil, nil, func(err error) {
			if err != nil {
				t.Errorf("%s: %v", method, err)
			}
			completed++
		})
	}
	for _, method := range []string{"thread.create", "run.send", "run.cancel"} {
		waitArrival(method)
		select {
		case fn := <-posts:
			fn()
		case <-timeout:
			t.Fatalf("%s did not complete on the UI thread", method)
		}
	}
	if completed != 3 {
		t.Fatalf("completed %d session RPCs, want 3", completed)
	}
	close(release)
}
