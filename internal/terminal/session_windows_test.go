package terminal

import (
	"context"
	"encoding/base64"
	"fmt"
	"image"
	"image/color"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

func TestConPTYStartsAndReturnsExitStatus(t *testing.T) {
	opts := Options{Command: []string{"cmd.exe", "/d", "/q", "/c", "echo conpty-ready & set /p value= & exit /b 7"}}
	session, err := Start(opts, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = session.Close()
		session.Wait()
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var seq int64
	var ready bool
	for {
		frame, err := session.NextFrame(ctx, seq)
		if err != nil {
			t.Fatal(err)
		}
		seq = frame.Sequence
		for _, pane := range frame.Panes {
			if pane.Ended {
				if !ready || pane.ExitCode != 7 {
					t.Fatalf("exit code %d, rendered ready message %v", pane.ExitCode, ready)
				}
				return
			}
			for _, row := range pane.Rows {
				if ready {
					break
				}
				var text strings.Builder
				for _, run := range row.Runs {
					text.WriteString(run.Text)
				}
				if strings.Contains(text.String(), "conpty-ready") {
					ready = true
					if err := session.Resize(1, Size{Cols: 92, Rows: 31}); err != nil {
						t.Fatal(err)
					}
					if err := session.Send(1, Input{Kind: "key", Key: "Enter"}, nil); err != nil {
						t.Fatal(err)
					}
				}
			}
		}
	}
}

func TestConPTYInlineImage(t *testing.T) {
	const childEnv = "KEPHAL_TEST_CONPTY_INLINE_IMAGE"
	pixel := color.NRGBA{R: 227, G: 47, B: 73, A: 255}
	if os.Getenv(childEnv) == "1" {
		if got := os.Getenv("PI_IMAGE_PROTOCOL"); got != "iterm2" {
			t.Fatalf("image protocol = %q, want iterm2", got)
		}
		stdout := windows.Handle(os.Stdout.Fd())
		var mode uint32
		if err := windows.GetConsoleMode(stdout, &mode); err != nil {
			t.Fatal(err)
		}
		if err := windows.SetConsoleMode(stdout, mode|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING); err != nil {
			t.Fatal(err)
		}
		src := image.NewNRGBA(image.Rect(0, 0, 1, 1))
		src.SetNRGBA(0, 0, pixel)
		png, err := pngData(src)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fmt.Fprintf(os.Stdout, "\x1b]1337;File=inline=1;width=2;height=auto:%s\x07", base64.StdEncoding.EncodeToString(png)); err != nil {
			t.Fatal(err)
		}
		return
	}

	t.Setenv("PI_IMAGE_PROTOCOL", "")
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	opts := Options{Command: []string{exe, "-test.run=^TestConPTYInlineImage$"}, Env: []string{childEnv + "=1"}}
	session, err := Start(opts, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = session.Close()
		session.Wait()
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var seq int64
	var rendered bool
	for {
		frame, err := session.NextFrame(ctx, seq)
		if err != nil {
			t.Fatal(err)
		}
		seq = frame.Sequence
		for _, pane := range frame.Panes {
			if len(pane.Images) == 1 && len(pane.Placements) == 1 {
				img := pane.Images[0]
				if img.Width == 1 && img.Height == 1 && len(img.Pix) == 4 {
					rendered = color.NRGBA{R: img.Pix[0], G: img.Pix[1], B: img.Pix[2], A: img.Pix[3]} == pixel
				}
			}
			if pane.Ended {
				if !rendered || pane.ExitCode != 0 {
					t.Fatalf("image decoded = %t, child exit code = %d", rendered, pane.ExitCode)
				}
				return
			}
		}
	}
}
