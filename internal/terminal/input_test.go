package terminal

import "testing"

func TestScreenInputEscapeAndKittyProtocol(t *testing.T) {
	s := newScreen(Size{Cols: 80, Rows: 24})

	// Legacy mode (kittyKeys == 0): standard xterm sequences.
	legacyCases := []struct {
		in   Input
		want string
	}{
		{Input{Kind: "key", Key: "Escape"}, "\x1b"},
		{Input{Kind: "key", Key: "Escape", Mods: Alt}, "\x1b\x1b"},
		{Input{Kind: "key", Key: "c", Mods: Control}, "\x03"},
		{Input{Kind: "key", Key: "[", Mods: Control}, "\x1b"},
		{Input{Kind: "key", Key: "/", Mods: Control}, "\x1f"},
		{Input{Kind: "key", Key: "Tab"}, "\t"},
		{Input{Kind: "key", Key: "Tab", Mods: Shift}, "\x1b[Z"},
		{Input{Kind: "key", Key: "Enter"}, "\r"},
	}
	for _, tc := range legacyCases {
		if got := string(s.input(tc.in)); got != tc.want {
			t.Errorf("legacy input(%+v) = %q, want %q", tc.in, got, tc.want)
		}
	}

	// Enable Kitty keyboard protocol disambiguate mode (CSI > 1 u), as used by
	// Claude Code, Codex, OpenCode, Neovim, Helix, etc.
	s.parser.feed(s, []byte("\x1b[>1u"))
	if s.kittyKeys != 1 {
		t.Fatalf("expected kittyKeys=1 after CSI > 1 u, got %d", s.kittyKeys)
	}

	kittyCases := []struct {
		in   Input
		want string
	}{
		// Bare Escape MUST omit default modifier ';1' per Kitty keyboard protocol spec.
		{Input{Kind: "key", Key: "Escape"}, "\x1b[27u"},
		{Input{Kind: "key", Key: "Escape", Mods: Shift}, "\x1b[27;2u"},
		{Input{Kind: "key", Key: "Escape", Mods: Alt}, "\x1b[27;3u"},
		{Input{Kind: "key", Key: "Escape", Mods: Control}, "\x1b[27;5u"},
		{Input{Kind: "key", Key: "Enter"}, "\r"},
		{Input{Kind: "key", Key: "Enter", Mods: Shift}, "\x1b[13;2u"},
		{Input{Kind: "key", Key: "Tab"}, "\t"},
		{Input{Kind: "key", Key: "Tab", Mods: Shift}, "\x1b[9;2u"},
		{Input{Kind: "key", Key: "c", Mods: Control}, "\x1b[99;5u"},
		{Input{Kind: "key", Key: "[", Mods: Control}, "\x1b[91;5u"},
	}
	for _, tc := range kittyCases {
		if got := string(s.input(tc.in)); got != tc.want {
			t.Errorf("kitty input(%+v) = %q, want %q", tc.in, got, tc.want)
		}
	}

	// Pop Kitty keyboard protocol (CSI < u) restores legacy bare Escape.
	s.parser.feed(s, []byte("\x1b[<u"))
	if got := string(s.input(Input{Kind: "key", Key: "Escape"})); got != "\x1b" {
		t.Fatalf("after pop kitty mode, Escape = %q, want %q", got, "\x1b")
	}
}
