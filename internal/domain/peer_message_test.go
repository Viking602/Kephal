package domain

import (
	"strings"
	"testing"
)

func TestFormatAndParsePeerMessage(t *testing.T) {
	wire := FormatPeerMessage("分析opencode-rune项目的浏览器实现 (v2)", "agy", "55d7413d784bc84b69f13cd8", "Line 1: `internal/app/execute.go` is free.\nLine 2: Go ahead!")

	env, ok := ParsePeerMessage(wire)
	if !ok {
		t.Fatalf("expected ParsePeerMessage to succeed on formatted wire text:\n%s", wire)
	}
	if env.SenderTitle != "分析opencode-rune项目的浏览器实现 (v2)" {
		t.Fatalf("SenderTitle = %q", env.SenderTitle)
	}
	if env.SenderRuntime != "agy" {
		t.Fatalf("SenderRuntime = %q", env.SenderRuntime)
	}
	if env.SenderThreadID != "55d7413d784bc84b69f13cd8" {
		t.Fatalf("SenderThreadID = %q", env.SenderThreadID)
	}
	wantBody := "Line 1: `internal/app/execute.go` is free.\nLine 2: Go ahead!"
	if env.Body != wantBody {
		t.Fatalf("Body = %q, want %q", env.Body, wantBody)
	}
	if !strings.Contains(env.ReplyHint, "via kephal.message_send") {
		t.Fatalf("expected Kephal reply hint, got %q", env.ReplyHint)
	}
	legacy := strings.Replace(wire, "via kephal.message_send", "via vortex.message_send", 1)
	if old, ok := ParsePeerMessage(legacy); !ok || old.Body != wantBody || !strings.Contains(old.ReplyHint, "via vortex.message_send") {
		t.Fatalf("expected legacy reply hint to be recognized: ok=%v envelope=%+v", ok, old)
	}
}

func TestParsePeerMessageRejectsNormalUserText(t *testing.T) {
	cases := []string{
		"",
		"Please fix the failing test",
		"[Peer message from someone] without metadata",
		"[Peer message from someone (runtime=agy)] missing thread id",
	}
	for _, tc := range cases {
		if _, ok := ParsePeerMessage(tc); ok {
			t.Fatalf("expected ParsePeerMessage(%q) to return false", tc)
		}
	}
}

func TestFormatPeerMessageSanitizesMultilineTitleAndFallback(t *testing.T) {
	wire := FormatPeerMessage("  Multi\nLine\tTitle ", "codex", "thr-42", "hello")
	env, ok := ParsePeerMessage(wire)
	if !ok {
		t.Fatalf("parse failed: %s", wire)
	}
	if env.SenderTitle != "Multi Line Title" {
		t.Fatalf("SenderTitle = %q", env.SenderTitle)
	}

	wireFallback := FormatPeerMessage("", "pi", "thr-99", "ping")
	env2, ok := ParsePeerMessage(wireFallback)
	if !ok || env2.SenderTitle != "thr-99" || env2.SenderRuntime != "pi" || env2.Body != "ping" {
		t.Fatalf("unexpected fallback parse: ok=%v env=%+v", ok, env2)
	}
}

func TestIsPeerSteerEntryID(t *testing.T) {
	if !IsPeerSteerEntryID("peer-SBTIQGYSROGUUL624CHDLPI63B") {
		t.Fatal("expected bare peer steer id to match")
	}
	if !IsPeerSteerEntryID("C7S3YWXOE66LPUYNQGWQJ3UFU3/peer-SBTIQGYSROGUUL624CHDLPI63B") {
		t.Fatal("expected run-prefixed peer steer id to match")
	}
	if IsPeerSteerEntryID("C7S3YWXOE66LPUYNQGWQJ3UFU3/13f3b7d880443c9b999fb376") || IsPeerSteerEntryID("peer-") {
		t.Fatal("expected non-peer steer id not to match")
	}
}
