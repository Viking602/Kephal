package terminal

import (
	"fmt"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"
)

func BenchmarkVTEBenchSuite(b *testing.B) {
	b.Run("ASCII_NoScroll_AltScreen", func(b *testing.B) {
		line := strings.Repeat("a", 80)
		var sb strings.Builder
		sb.WriteString("\x1b[?1049h")
		for range 500 {
			sb.WriteString("\x1b[H")
			for r := range 24 {
				sb.WriteString(line)
				if r < 23 {
					sb.WriteString("\r\n")
				}
			}
		}
		data := []byte(sb.String())
		s := newScreen(Size{Cols: 80, Rows: 24})
		b.SetBytes(int64(len(data)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.parser.feed(s, data)
		}
	})

	b.Run("Scrolling_Fullscreen_80x24", func(b *testing.B) {
		line := strings.Repeat("x", 78) + "\r\n"
		data := []byte(strings.Repeat(line, 2000))
		s := newScreen(Size{Cols: 80, Rows: 24})
		for range 20 {
			s.rev++
			s.parser.feed(s, data)
		}
		b.SetBytes(int64(len(data)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.parser.feed(s, data)
		}
	})

	b.Run("Scrolling_Wide_200x50", func(b *testing.B) {
		line := strings.Repeat("x", 190) + "\r\n"
		data := []byte(strings.Repeat(line, 2000))
		s := newScreen(Size{Cols: 200, Rows: 50})
		for range 20 {
			s.rev++
			s.parser.feed(s, data)
		}
		b.SetBytes(int64(len(data)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.parser.feed(s, data)
		}
	})

	b.Run("DenseCells_TrueColor", func(b *testing.B) {
		var sb strings.Builder
		sb.WriteString("\x1b[?1049h")
		for i := range 4000 {
			fmt.Fprintf(&sb, "\x1b[38;2;%d;%d;%d;48;2;%d;%d;%d;1mA\x1b[0m",
				i&255, (i*3)&255, (i*7)&255, (i*5)&255, (i*11)&255, (i*13)&255)
			if i%80 == 79 {
				sb.WriteString("\r\n")
			}
		}
		data := []byte(sb.String())
		s := newScreen(Size{Cols: 80, Rows: 24})
		b.SetBytes(int64(len(data)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.parser.feed(s, data)
		}
	})

	b.Run("Unicode_PureCJK", func(b *testing.B) {
		line := "正在编译模块并执行性能基准测试，检查终端引擎吞吐量与内存分配情况\r\n"
		data := []byte(strings.Repeat(line, 1000))
		s := newScreen(Size{Cols: 80, Rows: 24})
		b.SetBytes(int64(len(data)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.parser.feed(s, data)
		}
	})

	b.Run("AgentCLI_Mixed_CJK_SGR", func(b *testing.B) {
		line := "\x1b[38;2;120;200;255m●\x1b[0m \x1b[1mRead\x1b[0m(internal/terminal/screen.go) \x1b[2m耗时 12ms · 已读取 616 行代码\x1b[0m\r\n"
		data := []byte(strings.Repeat(line, 1000))
		s := newScreen(Size{Cols: 120, Rows: 40})
		b.SetBytes(int64(len(data)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.parser.feed(s, data)
		}
	})

	b.Run("Reflow_FullHistory_120_to_80", func(b *testing.B) {
		s := newScreen(Size{Cols: 120, Rows: 40})
		chunk := []byte(strings.Repeat("2026-11-30T23:45:00Z INFO  [worker-04] processing request id=9f8e7d6c5b4a latency=1.42ms status=200\r\n", 500))
		for range 15 {
			s.rev++
			s.parser.feed(s, chunk)
		}
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.resize(Size{Cols: 80, Rows: 40})
			s.rev++
			s.resize(Size{Cols: 120, Rows: 40})
		}
	})

	b.Run("WireEncode_Dense120x40", func(b *testing.B) {
		s := newScreen(Size{Cols: 120, Rows: 40})
		var sb strings.Builder
		for r := range 40 {
			for c := range 120 {
				fmt.Fprintf(&sb, "\x1b[38;5;%dm%c", (r*c)&255, 'A'+(r+c)%26)
			}
			if r < 39 {
				sb.WriteString("\r\n")
			}
		}
		s.rev = 1
		s.parser.feed(s, []byte("\x1b[H"+sb.String()))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			for i, l := range s.main.lines {
				l.cache = nil
				_ = l.wire(i)
			}
		}
	})

	b.Run("Unicode_StandaloneEmoji", func(b *testing.B) {
		line := "🚀 deploy finished ✅ tests passed 🔥 throughput nominal 🎉 done\r\n"
		data := []byte(strings.Repeat(line, 1000))
		s := newScreen(Size{Cols: 80, Rows: 24})
		b.SetBytes(int64(len(data)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			s.rev++
			s.parser.feed(s, data)
		}
	})

	b.Run("EndToEnd_DirectInProcess_64KB", func(b *testing.B) {
		var sb strings.Builder
		for i := range 800 {
			fmt.Fprintf(&sb, "\x1b[32m%6d\x1b[0m  the quick brown fox jumps over the lazy dog \x1b[1;34m%x\x1b[0m\r\n", i, i*7919)
		}
		raw := []byte(sb.String())
		sess := &Session{
			panes:   map[int]*pane{1: {id: 1, screen: newScreen(Size{Cols: 120, Rows: 40})}},
			layout:  &Layout{Pane: 1},
			active:  1,
			changed: make(chan struct{}),
		}
		for range 10 {
			sess.seq++
			sess.panes[1].screen.rev = sess.seq
			sess.panes[1].screen.parser.feed(sess.panes[1].screen, raw)
		}
		b.SetBytes(int64(len(raw)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			after := sess.seq
			p := sess.panes[1]
			sess.seq++
			p.screen.rev = sess.seq
			for off := 0; off < len(raw); off += 4096 {
				p.screen.parser.feed(p.screen, raw[off:min(off+4096, len(raw))])
			}
			_ = sess.frame(after)
		}
	})

	b.Run("EndToEnd_CoalescedStream_64KB", func(b *testing.B) {
		var sb strings.Builder
		for i := range 800 {
			fmt.Fprintf(&sb, "\x1b[32m%6d\x1b[0m  the quick brown fox jumps over the lazy dog \x1b[1;34m%x\x1b[0m\r\n", i, i*7919)
		}
		raw := []byte(sb.String())
		sess := &Session{
			panes:   map[int]*pane{1: {id: 1, screen: newScreen(Size{Cols: 120, Rows: 40})}},
			layout:  &Layout{Pane: 1},
			active:  1,
			changed: make(chan struct{}),
		}
		// Warm up history to steady state
		for range 10 {
			sess.seq++
			sess.panes[1].screen.rev = sess.seq
			sess.panes[1].screen.parser.feed(sess.panes[1].screen, raw)
		}
		b.SetBytes(int64(len(raw)))
		b.ReportAllocs()
		b.ResetTimer()
		for b.Loop() {
			var reader StreamReader
			after := sess.seq
			p := sess.panes[1]
			sess.seq++
			p.screen.rev = sess.seq
			for off := 0; off < len(raw); off += 4096 {
				p.screen.parser.feed(p.screen, raw[off:min(off+4096, len(raw))])
			}
			f := sess.frame(after)
			_ = f.WriteUpdates(func(v any) error {
				payload, err := json.Marshal(v)
				if err != nil {
					return err
				}
				_, err = reader.Read(payload)
				return err
			})
		}
	})
}
