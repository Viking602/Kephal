package runtime

import (
	"slices"
	"testing"

	"akivli/internal/domain"
)

func TestSplitArgs(t *testing.T) {
	cases := []struct {
		raw  string
		want []string
	}{
		{"", nil},
		{`--effort high --search`, []string{"--effort", "high", "--search"}},
		{`-c model_reasoning_effort="high" --add-dir "C:\Users\dev\my project"`, []string{"-c", `model_reasoning_effort=high`, "--add-dir", `C:\Users\dev\my project`}},
		{`--settings '{"disableAllHooks":true}'`, []string{"--settings", `{"disableAllHooks":true}`}},
	}
	for _, tc := range cases {
		got, err := SplitArgs(tc.raw)
		if err != nil {
			t.Fatalf("SplitArgs(%q) error: %v", tc.raw, err)
		}
		if !slices.Equal(got, tc.want) {
			t.Fatalf("SplitArgs(%q) = %#v, want %#v", tc.raw, got, tc.want)
		}
	}
	if _, err := SplitArgs(`--flag "unterminated`); err == nil {
		t.Fatal("expected error for unclosed quote")
	}
}

func TestBuildEnvAndParseLines(t *testing.T) {
	vars, err := ParseEnvLines("# comment\nOPENAI_BASE_URL=https://api.example.com/v1\nHTTP_PROXY = http://127.0.0.1:7890\n")
	if err != nil {
		t.Fatalf("ParseEnvLines: %v", err)
	}
	if len(vars) != 2 || vars[0].Key != "OPENAI_BASE_URL" || vars[1].Value != "http://127.0.0.1:7890" {
		t.Fatalf("unexpected parsed vars: %+v", vars)
	}
	env := BuildEnv([]string{"PATH=/usr/bin", "CLAUDECODE=1", "OPENAI_BASE_URL=old"}, []string{"CLAUDECODE"}, vars)
	if slices.Contains(env, "CLAUDECODE=1") {
		t.Fatalf("stripped variable leaked: %v", env)
	}
	if slices.Contains(env, "OPENAI_BASE_URL=old") {
		t.Fatalf("overridden variable remained: %v", env)
	}
	if !slices.Contains(env, "OPENAI_BASE_URL=https://api.example.com/v1") {
		t.Fatalf("missing custom env var: %v", env)
	}
	if FormatEnvLines([]domain.EnvVar{{Key: "A", Value: "1"}, {Key: "B", Value: "2"}}) != "A=1\nB=2" {
		t.Fatal("FormatEnvLines mismatch")
	}

	withDefaults := WithDefaultEnv(
		[]string{"PATH=/usr/bin", "agy_cli_disable_auto_update=false"},
		domain.EnvVar{Key: "AGY_CLI_DISABLE_AUTO_UPDATE", Value: "true"},
		domain.EnvVar{Key: "DISABLE_AUTOUPDATER", Value: "1"},
	)
	if slices.Contains(withDefaults, "AGY_CLI_DISABLE_AUTO_UPDATE=true") {
		t.Fatalf("WithDefaultEnv must preserve existing case-insensitive key: %v", withDefaults)
	}
	if !slices.Contains(withDefaults, "DISABLE_AUTOUPDATER=1") {
		t.Fatalf("WithDefaultEnv must append missing default: %v", withDefaults)
	}
}
