package domain

import "testing"

func boolPtr(v bool) *bool { return &v }

func TestParseAgentMentions(t *testing.T) {
	t.Run("valid formats and aliases", func(t *testing.T) {
		input := "让@codex检查并让@claude-code/claude-opus-4-6:max，@agy:高，@antigravity(Gemini 2.5 Pro, 深度, 只读)，@pi/anthropic/claude-opus-4-6:超高，@pi/qwen3:32b，@codex: 顺便看下。"
		got := ParseAgentMentions(input)
		if len(got) != 7 {
			t.Fatalf("expected 7 mentions, got %d: %+v", len(got), got)
		}

		cases := []struct {
			idx      int
			raw      string
			agent    string
			model    string
			effort   EffortLevel
			readOnly *bool
		}{
			{0, "@codex", "codex", "", "", nil},
			{1, "@claude-code/claude-opus-4-6:max", "claude", "claude-opus-4-6", EffortMax, nil},
			{2, "@agy:高", "agy", "", EffortHigh, nil},
			{3, "@antigravity(Gemini 2.5 Pro, 深度, 只读)", "agy", "Gemini 2.5 Pro", EffortHigh, boolPtr(true)},
			{4, "@pi/anthropic/claude-opus-4-6:超高", "pi", "anthropic/claude-opus-4-6", EffortXHigh, nil},
			{5, "@pi/qwen3:32b", "pi", "qwen3:32b", "", nil},
			{6, "@codex", "codex", "", "", nil},
		}
		for _, tc := range cases {
			m := got[tc.idx]
			if m.Raw != tc.raw || m.Agent != tc.agent || m.Model != tc.model || m.Effort != tc.effort {
				t.Fatalf("mention[%d] = %+v, want raw=%q agent=%q model=%q effort=%q", tc.idx, m, tc.raw, tc.agent, tc.model, tc.effort)
			}
			if tc.readOnly == nil {
				if m.ReadOnly != nil {
					t.Fatalf("mention[%d] expected nil ReadOnly, got %v", tc.idx, *m.ReadOnly)
				}
			} else if m.ReadOnly == nil || *m.ReadOnly != *tc.readOnly {
				t.Fatalf("mention[%d] expected ReadOnly=%v, got %v", tc.idx, *tc.readOnly, m.ReadOnly)
			}
			if input[m.Start:m.End] != m.Raw {
				t.Fatalf("mention[%d] byte slice %q != Raw %q", tc.idx, input[m.Start:m.End], m.Raw)
			}
		}
	})

	t.Run("parentheses ascii and trailing punctuation", func(t *testing.T) {
		in := "@codex(Astra 6.2, write) please fix, then @codex/gpt-6.2-astra:xhigh."
		got := ParseAgentMentions(in)
		if len(got) != 2 {
			t.Fatalf("expected 2 mentions, got %d: %+v", len(got), got)
		}
		if got[0].Raw != "@codex(Astra 6.2, write)" || got[0].Model != "Astra 6.2" || got[0].ReadOnly == nil || *got[0].ReadOnly {
			t.Fatalf("unexpected paren mention: %+v", got[0])
		}
		if got[1].Raw != "@codex/gpt-6.2-astra:xhigh" || got[1].Model != "gpt-6.2-astra" || got[1].Effort != EffortXHigh {
			t.Fatalf("unexpected trailing-period mention: %+v", got[1])
		}
	})

	t.Run("non-matches ignored cleanly", func(t *testing.T) {
		samples := []string{
			"contact dev@codex.ai for help",
			"install npm:@pi/plugin now",
			"use @modelcontextprotocol/server-filesystem",
			"Java @Override annotation and @pipeline",
			"install @codex-cli tool and check foo_@claude",
		}
		for _, s := range samples {
			if got := ParseAgentMentions(s); len(got) != 0 {
				t.Fatalf("ParseAgentMentions(%q) = %+v, want empty", s, got)
			}
		}
	})

	t.Run("strip mention cleans spaces", func(t *testing.T) {
		s := "@codex/gpt-6.2-astra:high review internal/app and @claude check"
		got := ParseAgentMentions(s)
		if len(got) != 2 {
			t.Fatalf("expected 2 mentions, got %+v", got)
		}
		if out := StripAgentMention(s, got[0]); out != "review internal/app and @claude check" {
			t.Fatalf("StripAgentMention leading = %q", out)
		}
		if out := StripAgentMention("check @claude ", ParseAgentMentions("check @claude ")[0]); out != "check" {
			t.Fatalf("StripAgentMention trailing = %q", out)
		}
		mid := "please @codex review"
		if out := StripAgentMention(mid, ParseAgentMentions(mid)[0]); out != "please review" {
			t.Fatalf("StripAgentMention middle = %q", out)
		}
	})

	t.Run("skips fenced code blocks and inline code spans", func(t *testing.T) {
		fence := "```"
		input := fence + "go\n// @codex/gpt-6.2-astra:max\n" + fence +
			"\nUse `@claude/opus:max` in inline code or\n~~~\n@pi\n~~~\nthen ask @agy:high and `still` @codex"
		// Note: unclosed backtick should not swallow the trailing mention either.
		inputUnclosed := "inspect `unclosed then @codex/gpt-6.2-astra:medium"
		got := ParseAgentMentions(input)
		if len(got) != 2 || got[0].Agent != "agy" || got[0].Effort != EffortHigh || got[1].Agent != "codex" {
			t.Fatalf("expected only [@agy:high, @codex], got %+v", got)
		}
		gotUnclosed := ParseAgentMentions(inputUnclosed)
		if len(gotUnclosed) != 1 || gotUnclosed[0].Agent != "codex" || gotUnclosed[0].Model != "gpt-6.2-astra" {
			t.Fatalf("unclosed inline backtick must not suppress trailing mention, got %+v", gotUnclosed)
		}
	})
}
