package stdio

import (
	"bufio"
	"bytes"
	"context"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
)

func TestMain(m *testing.M) {
	if os.Getenv("KEPHAL_STDIO_HELPER") == "1" {
		runStdioHelper()
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func runStdioHelper() {
	switch os.Getenv("KEPHAL_STDIO_MODE") {
	case "large-stdout":
		// Emit a >10 MiB JSON line followed by a normal follow-up frame.
		payload := strings.Repeat("x", 10<<20)
		b, _ := json.Marshal(map[string]any{"kind": "big", "data": payload})
		_, _ = os.Stdout.Write(append(b, '\r', '\n'))
		_, _ = os.Stdout.Write([]byte("\r\n"))
		_, _ = os.Stdout.Write([]byte(`{"kind":"tail","ok":true}`))
	case "echo":
		r := bufio.NewReaderSize(os.Stdin, readBufSize)
		for {
			b, _, err := readLine(r)
			if len(b) > 0 {
				var msg map[string]any
				if json.Unmarshal(b, &msg) == nil {
					if data, ok := msg["data"].(string); ok {
						out, _ := json.Marshal(map[string]any{"len": len(data)})
						_, _ = os.Stdout.Write(append(out, '\n'))
					}
				}
			}
			if err != nil {
				return
			}
		}
	case "invalid-json":
		_, _ = os.Stdout.Write([]byte("not-json\n"))
	}
}

func TestReadLineBoundariesAndCRLF(t *testing.T) {
	// Place \r\n right across the 64 KiB readBufSize boundary.
	exactBoundary := strings.Repeat("a", readBufSize-1)
	overBoundary := strings.Repeat("b", readBufSize+5000)
	raw := exactBoundary + "\r\n" + "\n" + overBoundary + "\r\n" + "tail-no-nl"

	r := bufio.NewReaderSize(strings.NewReader(raw), readBufSize)
	var lines []string
	for {
		b, owned, err := readLine(r)
		if err != nil && err != io.EOF {
			t.Fatalf("readLine error: %v", err)
		}
		if len(b) > 0 {
			if owned {
				lines = append(lines, string(b))
			} else {
				lines = append(lines, string(bytes.Clone(b)))
			}
		}
		if err == io.EOF {
			break
		}
	}
	if len(lines) != 3 {
		t.Fatalf("got %d lines, want 3", len(lines))
	}
	if lines[0] != exactBoundary {
		t.Fatalf("line 0 len=%d, want %d", len(lines[0]), len(exactBoundary))
	}
	if lines[1] != overBoundary {
		t.Fatalf("line 1 len=%d, want %d", len(lines[1]), len(overBoundary))
	}
	if lines[2] != "tail-no-nl" {
		t.Fatalf("line 2 = %q, want tail-no-nl", lines[2])
	}
}

func TestOpenHandlesLinesLargerThan8MiB(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	env := append(os.Environ(), "KEPHAL_STDIO_HELPER=1", "KEPHAL_STDIO_MODE=large-stdout")
	proc, err := Open(ctx, exe, "", nil, env)
	if err != nil {
		t.Fatal(err)
	}
	defer proc.Close()

	var packets []Packet
	for pkt := range proc.Packets {
		if pkt.Err != nil {
			t.Fatalf("unexpected packet error: %v", pkt.Err)
		}
		packets = append(packets, pkt)
	}
	if len(packets) != 2 {
		t.Fatalf("got %d packets, want 2", len(packets))
	}
	var first struct {
		Kind string `json:"kind"`
		Data string `json:"data"`
	}
	if err := json.Unmarshal(packets[0].JSON, &first); err != nil {
		t.Fatalf("unmarshal large packet: %v", err)
	}
	if first.Kind != "big" || len(first.Data) != 10<<20 {
		t.Fatalf("first = {kind:%q, len:%d}, want big / 10 MiB", first.Kind, len(first.Data))
	}
	var second struct {
		Kind string `json:"kind"`
		OK   bool   `json:"ok"`
	}
	if err := json.Unmarshal(packets[1].JSON, &second); err != nil {
		t.Fatalf("unmarshal tail packet: %v", err)
	}
	if second.Kind != "tail" || !second.OK {
		t.Fatalf("second = %+v", second)
	}
}

func TestWriteHandlesPayloadsLargerThan8MiB(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	env := append(os.Environ(), "KEPHAL_STDIO_HELPER=1", "KEPHAL_STDIO_MODE=echo")
	proc, err := Open(ctx, exe, "", nil, env)
	if err != nil {
		t.Fatal(err)
	}
	defer proc.Close()

	wantLen := 9 << 20
	if err := proc.Write(map[string]any{"data": strings.Repeat("z", wantLen)}); err != nil {
		t.Fatalf("Write(>8MiB) failed: %v", err)
	}
	pkt, ok := <-proc.Packets
	if !ok {
		t.Fatal("packets closed before reply")
	}
	if pkt.Err != nil {
		t.Fatalf("unexpected packet error: %v", pkt.Err)
	}
	var reply struct {
		Len int `json:"len"`
	}
	if err := json.Unmarshal(pkt.JSON, &reply); err != nil {
		t.Fatalf("unmarshal reply: %v", err)
	}
	if reply.Len != wantLen {
		t.Fatalf("echoed len = %d, want %d", reply.Len, wantLen)
	}
}

func TestOpenRejectsInvalidJSON(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	env := append(os.Environ(), "KEPHAL_STDIO_HELPER=1", "KEPHAL_STDIO_MODE=invalid-json")
	proc, err := Open(ctx, exe, "", nil, env)
	if err != nil {
		t.Fatal(err)
	}
	defer proc.Close()

	pkt, ok := <-proc.Packets
	if !ok || pkt.Err == nil || !strings.Contains(pkt.Err.Error(), "invalid JSON") {
		t.Fatalf("got pkt=%+v ok=%v, want invalid JSON error", pkt, ok)
	}
}
