package ui

import (
	"testing"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
)

func terminalSidebarFixture() *desktop {
	s := freshDesktopForTest()
	s.workbench.ternLoaded = true
	s.workbench.cliMode = true
	s.workbench.mode = workbenchCLI
	s.snapshot.Projects = []domain.Project{
		{ID: "proj-alpha", Name: "Alpha", Path: "/work/alpha"},
		{ID: "proj-beta", Name: "Beta", Path: "/work/beta"},
	}
	s.workbench.ternStatus.Tabs = []app.TernTab{
		{BlockID: "vpty-a", Title: "alpha shell", AgentKind: "shell", Cwd: "/work/alpha/sub", Live: true},
		{BlockID: "vpty-b", Title: "beta shell", AgentKind: "shell", Cwd: "/work/beta", Live: true},
		{BlockID: "vpty-c", Title: "alphabet shell", AgentKind: "shell", Cwd: "/work/alphabet", Live: true},
	}
	return s
}

func TestTerminalSidebarReusesProjectScopeRowAndFiltersTabs(t *testing.T) {
	s := terminalSidebarFixture()
	tt, post := newTesterWithPost(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	if !tt.HasText("全部项目") || !tt.HasText("终端会话 · 3") {
		t.Fatalf("expected shared project scope row in terminal mode, texts=%v", tt.Texts())
	}
	for _, title := range []string{"alpha shell", "beta shell", "alphabet shell"} {
		if !tt.HasText(title) {
			t.Fatalf("expected %q listed without a project filter, texts=%v", title, tt.Texts())
		}
	}

	post(func() { s.setSingleProjectFilter("proj-alpha") })
	tt.Frame()
	tt.Frame()
	if !tt.HasText("终端会话 · 1") || !tt.HasText("alpha shell") {
		t.Fatalf("expected only the Alpha terminal, texts=%v", tt.Texts())
	}
	if tt.HasText("beta shell") || tt.HasText("alphabet shell") {
		t.Fatalf("terminals outside the selected project must be filtered, texts=%v", tt.Texts())
	}

	// Multi-select works the same way as for desktop threads.
	post(func() { s.toggleProjectFilterKey("proj-beta") })
	tt.Frame()
	if !tt.HasText("终端会话 · 2") || !tt.HasText("beta shell") || tt.HasText("alphabet shell") {
		t.Fatalf("expected Alpha + Beta terminals, texts=%v", tt.Texts())
	}

	// A filter that hides every tab shows the shared "no matching" empty state.
	post(func() {
		s.setFilterActiveOnly(true)
		for i := range s.workbench.ternStatus.Tabs {
			s.workbench.ternStatus.Tabs[i].Live = false
		}
		s.bumpCLI()
	})
	tt.Frame()
	if !tt.HasText("没有匹配的会话。") && !tt.HasText(s.tr("No matching sessions.")) {
		t.Fatalf("expected filtered empty state, texts=%v", tt.Texts())
	}
}

func TestNewTerminalDefaultsToSingleSelectedProject(t *testing.T) {
	s := terminalSidebarFixture()
	s.setProject("proj-alpha")
	s.setSingleProjectFilter("proj-beta")
	s.openNewCLISession()
	if s.project != "proj-beta" {
		t.Fatalf("new terminal should default to the single selected project, got %q", s.project)
	}

	s.setProject("proj-alpha")
	s.toggleProjectFilterKey("proj-alpha") // two projects selected: keep the current pick
	s.openNewCLISession()
	if s.project != "proj-alpha" {
		t.Fatalf("with several projects selected the current project must be kept, got %q", s.project)
	}
}
