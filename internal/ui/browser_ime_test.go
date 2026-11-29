package ui

import (
	"testing"

	"vortex/internal/browser"

	"github.com/egoist/mygo/ui"
)

func newTestBrowserSurfaceTester(t *testing.T, tabID uint64) (*ui.Tester, *browserSurfaceHub, *[]browser.HostMsg) {
	t.Helper()
	hub := newBrowserSurfaceHub()
	var sent []browser.HostMsg
	hub.sendHook = func(msg browser.HostMsg) {
		sent = append(sent, msg)
	}
	s := demoDesktop()
	s.browserSurface = hub
	tab := browser.TabRecord{
		Snapshot: browser.TabSnapshot{
			TabID: tabID,
			URL:   "https://example.com",
		},
	}
	tt := ui.NewTester(func(c *ui.Context) {
		_, p := s.applyTheme(c)
		ui.Box(c).Fill().Children(func() {
			renderBrowserSurface(c, p, s, tab, browserSurfaceHooks{})
		})
	}, 640, 480)
	tt.Frame()
	return tt, hub, &sent
}

func TestBrowserSurfaceEnablesIMEAndUpdatesCaretOnClick(t *testing.T) {
	tt, _, _ := newTestBrowserSurfaceTester(t, 42)

	tt.ClickAt(180, 220)

	active, noIME := tt.TextInputActive()
	if !active || noIME {
		t.Fatalf("browser surface must activate OS IME on focus, got active=%v noInputMethod=%v", active, noIME)
	}
	caret, ok := tt.TextCaret()
	if !ok {
		t.Fatal("expected browser surface to report a TextCaret rect")
	}
	if caret.X < 179 || caret.X > 181 || caret.Y < 209 || caret.Y > 211 || caret.H <= 0 {
		t.Fatalf("unexpected IME caret after click at (180,220): %+v", caret)
	}

	// Clicking another input moves the IME candidate anchor.
	tt.ClickAt(320, 140)
	caret2, ok := tt.TextCaret()
	if !ok || caret2.X < 319 || caret2.X > 321 || caret2.Y < 129 || caret2.Y > 131 {
		t.Fatalf("IME caret did not follow second click at (320,140): ok=%v rect=%+v", ok, caret2)
	}
}

func TestBrowserSurfaceChineseIMECommitCancelAndKeyUpFiltering(t *testing.T) {
	tt, _, sent := newTestBrowserSurfaceTester(t, 7)

	tt.ClickAt(120, 160)
	*sent = nil

	// 1. Standard Chinese Pinyin composition -> commit -> trailing end-composition empty compose.
	tt.Compose("ni", 2)
	tt.Compose("你好", 2)
	tt.Type("你好")
	// Windows WM_IME_ENDCOMPOSITION / Linux preedit-end emit empty Compose after TextInput.
	tt.Compose("", 0)
	// Windows can also emit a trailing WM_KEYUP(VK_RETURN) whose WM_KEYDOWN was VK_PROCESSKEY.
	tt.KeyUp(ui.KeyEnter)

	if len(*sent) != 3 {
		t.Fatalf("expected exactly 3 IME messages (2 preedit + 1 commit, no spurious cancel/keyup), got %d: %+v", len(*sent), *sent)
	}
	if (*sent)[0].Type != "ime" || (*sent)[0].Preedit != "ni" || (*sent)[0].Caret == nil || *(*sent)[0].Caret != 2 {
		t.Fatalf("msg[0] mismatch: %+v", (*sent)[0])
	}
	if (*sent)[1].Type != "ime" || (*sent)[1].Preedit != "你好" || (*sent)[1].Caret == nil || *(*sent)[1].Caret != 2 {
		t.Fatalf("msg[1] mismatch: %+v", (*sent)[1])
	}
	if (*sent)[2].Type != "ime" || (*sent)[2].Commit != "你好" || (*sent)[2].Preedit != "" {
		t.Fatalf("msg[2] mismatch: %+v", (*sent)[2])
	}

	// 2. Single-ASCII commit from Chinese IME (e.g. pressing Enter to commit raw "a").
	*sent = nil
	tt.Compose("a", 1)
	tt.Type("a")
	tt.Compose("", 0)
	if len(*sent) != 2 {
		t.Fatalf("expected 2 IME messages for single-ASCII IME commit, got %d: %+v", len(*sent), *sent)
	}
	if (*sent)[1].Type != "ime" || (*sent)[1].Commit != "a" {
		t.Fatalf("single-ASCII commit while composing must use ime Commit, got %+v", (*sent)[1])
	}

	// 3. Pure composition cancel (e.g. Esc): empty Compose without prior commit sends cancel.
	*sent = nil
	tt.Compose("zhong", 5)
	// Keys pressed while composing must not leak into CEF.
	tt.KeyDown(ui.KeyBackspace)
	tt.KeyUp(ui.KeyBackspace)
	tt.Compose("", 0)
	if len(*sent) != 2 {
		t.Fatalf("expected preedit + cancel only while composing, got %d: %+v", len(*sent), *sent)
	}
	if (*sent)[1].Type != "ime" || (*sent)[1].Preedit != "" || (*sent)[1].Commit != "" {
		t.Fatalf("expected IME cancel message, got %+v", (*sent)[1])
	}

	// 4. Normal non-IME ASCII and Enter keydown+keyup still work as expected.
	*sent = nil
	tt.Type("x")
	tt.KeyDown(ui.KeyEnter)
	tt.KeyUp(ui.KeyEnter)
	if len(*sent) != 3 {
		t.Fatalf("expected 3 key messages (x + Enter down + Enter up), got %d: %+v", len(*sent), *sent)
	}
	if (*sent)[0].Type != "key" || (*sent)[0].Text != "x" || !(*sent)[0].Down {
		t.Fatalf("plain ASCII key mismatch: %+v", (*sent)[0])
	}
	if (*sent)[1].Type != "key" || (*sent)[1].Named != "Enter" || !(*sent)[1].Down {
		t.Fatalf("Enter down mismatch: %+v", (*sent)[1])
	}
	if (*sent)[2].Type != "key" || (*sent)[2].Named != "Enter" || (*sent)[2].Down {
		t.Fatalf("Enter up mismatch: %+v", (*sent)[2])
	}
}
