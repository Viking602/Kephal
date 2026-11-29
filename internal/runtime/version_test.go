package runtime

import "testing"

func TestExtractSemverAndCompare(t *testing.T) {
	cases := []struct {
		raw  string
		want string
	}{
		{"codex-cli 0.167.2", "0.167.2"},
		{"2.1.292 (Claude Code)", "2.1.292"},
		{"1.5.13", "1.5.13"},
		{"rust-v0.171.0", "0.171.0"},
		{"v1.2.3-beta.2", "1.2.3-beta.2"},
		{"unknown", ""},
	}
	for _, tc := range cases {
		if got := ExtractSemver(tc.raw); got != tc.want {
			t.Errorf("ExtractSemver(%q) = %q, want %q", tc.raw, got, tc.want)
		}
	}

	cmpCases := []struct {
		installed, latest string
		want              bool
	}{
		{"codex-cli 0.167.2", "rust-v0.171.0", true},
		{"2.1.292 (Claude Code)", "2.1.329", true},
		{"1.5.13", "1.5.13", false},
		{"1.5.14", "1.5.13", false},
		{"1.5.9", "1.5.10", true},
		{"1.0.0-alpha.1", "1.0.0", true},
		{"1.0.0", "1.0.0-alpha.1", false},
		{"1.0.0-alpha.2", "1.0.0-alpha.10", true},
		{"0.1.0-alpha.28", "0.1.0-alpha.29", true},
		{"dimcode 0.1.0-alpha.29", "0.1.0-alpha.29", false},
		{"1.5.13", "", false},
	}
	for _, tc := range cmpCases {
		if got := IsNewerVersion(tc.installed, tc.latest); got != tc.want {
			t.Errorf("IsNewerVersion(%q, %q) = %v, want %v", tc.installed, tc.latest, got, tc.want)
		}
	}
}

func TestFormatCredits(t *testing.T) {
	cases := []struct {
		raw, want string
	}{
		{"47960.0417545000", "47,960"},
		{"1200", "1,200"},
		{"12.50", "12.5"},
		{"12.00", "12"},
		{"0.75", "0.75"},
		{"", ""},
	}
	for _, tc := range cases {
		if got := FormatCredits(tc.raw); got != tc.want {
			t.Errorf("FormatCredits(%q) = %q, want %q", tc.raw, got, tc.want)
		}
	}
}
