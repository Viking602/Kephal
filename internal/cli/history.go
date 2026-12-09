package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

type historyIO struct {
	Stdin    io.Reader
	Stdout   io.Writer
	Stderr   io.Writer
	InFile   *os.File
	OutFile  *os.File
	EnsureFn func(context.Context, ipc.Client) error
}

func defaultHistoryIO() historyIO {
	return historyIO{
		Stdin:    os.Stdin,
		Stdout:   os.Stdout,
		Stderr:   os.Stderr,
		InFile:   os.Stdin,
		OutFile:  os.Stdout,
		EnsureFn: EnsureDaemon,
	}
}

func (ioCfg historyIO) isInteractiveTTY() bool {
	return isFileTTY(ioCfg.InFile) && isFileTTY(ioCfg.OutFile)
}

func printHistoryUsage(w io.Writer) {
	fmt.Fprintln(w, "Usage: kephal history [thread_id] [--list] [--limit N] [--markers] [--plain] [--json] [--top]")
	fmt.Fprintln(w)
	fmt.Fprintln(w, "Interactive keyboard navigation (TTY):")
	fmt.Fprintln(w, "  j/k, Up/Down    Scroll line      Space/b, PgDn/PgUp  Scroll page")
	fmt.Fprintln(w, "  g/G, Home/End   Top / Latest     ]/n, [/p            Next / Prev key message")
	fmt.Fprintln(w, "  u/U             User message     e/E                 Error / Interrupted")
	fmt.Fprintln(w, "  w/W             Waiting input    m / Tab             Key message picker")
	fmt.Fprintln(w, "  ? / h           Help             q / Ctrl+C          Quit")
}

func parseHistoryArgs(args []string) (listThreads, markersOnly, plain, asJSON, startTop, showHelp bool, limit int, threadID string, err error) {
	limit = 400
	var pos []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			pos = append(pos, args[i+1:]...)
			break
		}
		switch {
		case a == "-h" || a == "--help" || a == "-help":
			showHelp = true
			return
		case a == "--list" || a == "-list":
			listThreads = true
		case a == "--markers" || a == "-markers":
			markersOnly = true
		case a == "--plain" || a == "-plain":
			plain = true
		case a == "--json" || a == "-json":
			asJSON = true
		case a == "--top" || a == "-top":
			startTop = true
		case a == "--limit" || a == "-limit":
			if i+1 >= len(args) {
				err = fmt.Errorf("%s requires a positive integer", a)
				return
			}
			i++
			var n int
			if _, scanErr := fmt.Sscanf(strings.TrimSpace(args[i]), "%d", &n); scanErr != nil || n <= 0 {
				err = fmt.Errorf("invalid --limit value %q", args[i])
				return
			}
			limit = n
		case strings.HasPrefix(a, "--limit="):
			raw := strings.TrimPrefix(a, "--limit=")
			var n int
			if _, scanErr := fmt.Sscanf(strings.TrimSpace(raw), "%d", &n); scanErr != nil || n <= 0 {
				err = fmt.Errorf("invalid --limit value %q", raw)
				return
			}
			limit = n
		case strings.HasPrefix(a, "-"):
			err = fmt.Errorf("unknown flag %q", a)
			return
		default:
			pos = append(pos, a)
		}
	}
	if len(pos) > 1 {
		err = fmt.Errorf("unexpected extra arguments: %v", pos[1:])
		return
	}
	if len(pos) == 1 {
		threadID = strings.TrimSpace(pos[0])
	}
	return
}

func runHistory(ctx context.Context, client ipc.Client, ioCfg historyIO, args []string) error {
	listThreads, markersOnly, plain, asJSON, startTop, showHelp, limit, threadID, err := parseHistoryArgs(args)
	if err != nil {
		return err
	}
	if showHelp {
		printHistoryUsage(ioCfg.Stdout)
		return nil
	}
	if ioCfg.EnsureFn != nil {
		if err := ioCfg.EnsureFn(ctx, client); err != nil {
			return err
		}
	}

	var overview domain.Snapshot
	if err := client.Call(ctx, "snapshot", "", app.ThreadParams{SkipExtras: true}, &overview); err != nil {
		return err
	}

	if listThreads {
		return renderThreadList(ioCfg.Stdout, overview.Threads, asJSON)
	}

	thread, err := resolveHistoryThread(overview.Threads, threadID)
	if err != nil {
		return err
	}

	snap, entries, hasOlder, err := loadThreadHistory(ctx, client, thread.ID, limit)
	if err != nil {
		return err
	}
	// Refresh thread metadata from snapshot if present.
	for _, th := range snap.Threads {
		if th.ID == thread.ID {
			thread = th
			break
		}
	}

	width, height := historyTermSize(ioCfg.OutFile)
	viewer := newHistoryViewer(thread, entries, snap.Runs, snap.Approvals, hasOlder, width, height)
	if startTop {
		viewer.JumpToTop()
	}

	if asJSON {
		enc := json.NewEncoder(ioCfg.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(map[string]any{
			"thread":    thread,
			"has_older": hasOlder,
			"entries":   entries,
			"markers":   viewer.markers,
			"approvals": filterThreadApprovals(snap.Approvals, thread.ID),
		})
	}
	if markersOnly {
		_, err := io.WriteString(ioCfg.Stdout, viewer.RenderMarkersTable())
		return err
	}
	if plain || !ioCfg.isInteractiveTTY() {
		_, err := io.WriteString(ioCfg.Stdout, viewer.RenderPlain())
		return err
	}
	return runHistoryTUI(ctx, viewer, ioCfg.InFile, ioCfg.OutFile)
}

func renderThreadList(w io.Writer, threads []domain.Thread, asJSON bool) error {
	ordered := slices.Clone(threads)
	slices.SortFunc(ordered, func(a, b domain.Thread) int {
		if b.LastActiveAt.After(a.LastActiveAt) {
			return 1
		}
		if a.LastActiveAt.After(b.LastActiveAt) {
			return -1
		}
		return strings.Compare(a.ID, b.ID)
	})
	if asJSON {
		enc := json.NewEncoder(w)
		enc.SetIndent("", "  ")
		return enc.Encode(ordered)
	}
	if len(ordered) == 0 {
		_, err := fmt.Fprintln(w, "No conversation threads found.")
		return err
	}
	for _, th := range ordered {
		title := firstNonEmpty(strings.TrimSpace(th.Title), "(untitled)")
		rt := firstNonEmpty(strings.TrimSpace(th.Runtime), "agent")
		ts := ""
		if !th.LastActiveAt.IsZero() {
			ts = th.LastActiveAt.Local().Format("2006-01-02 15:04")
		}
		fmt.Fprintf(w, "%-26s  %-8s  %-16s  %s\n", th.ID, rt, ts, title)
	}
	return nil
}

func resolveHistoryThread(threads []domain.Thread, query string) (domain.Thread, error) {
	if len(threads) == 0 {
		if query != "" {
			return domain.Thread{ID: query}, nil
		}
		return domain.Thread{}, errors.New("no conversation threads found")
	}
	if query == "" {
		best := threads[0]
		for _, th := range threads[1:] {
			if th.LastActiveAt.After(best.LastActiveAt) {
				best = th
			}
		}
		return best, nil
	}
	for _, th := range threads {
		if th.ID == query {
			return th, nil
		}
	}
	var matches []domain.Thread
	lowQ := strings.ToLower(query)
	for _, th := range threads {
		if strings.HasPrefix(strings.ToLower(th.ID), lowQ) {
			matches = append(matches, th)
		}
	}
	if len(matches) == 1 {
		return matches[0], nil
	}
	if len(matches) > 1 {
		return domain.Thread{}, fmt.Errorf("ambiguous thread prefix %q (%d matches)", query, len(matches))
	}
	// Allow querying an archived/unlisted thread ID directly via snapshot.
	return domain.Thread{ID: query}, nil
}

func loadThreadHistory(ctx context.Context, client ipc.Client, threadID string, limit int) (domain.Snapshot, []domain.Entry, bool, error) {
	pageLimit := min(limit, 300)
	var snap domain.Snapshot
	if err := client.Call(ctx, "snapshot", "", app.ThreadParams{
		ThreadID:   threadID,
		Limit:      pageLimit,
		SkipExtras: true,
	}, &snap); err != nil {
		return domain.Snapshot{}, nil, false, err
	}
	entries := slices.Clone(snap.Timeline)
	hasOlder := snap.HasOlder
	for hasOlder && len(entries) < limit && len(entries) > 0 {
		before := entries[0].Seq
		if before <= 1 {
			break
		}
		need := min(300, limit-len(entries))
		var page app.History
		if err := client.Call(ctx, "history", "", app.HistoryParams{
			ThreadID: threadID,
			Before:   before,
			Limit:    need,
		}, &page); err != nil {
			break
		}
		if len(page.Entries) == 0 {
			hasOlder = false
			break
		}
		entries = append(page.Entries, entries...)
		hasOlder = page.HasOlder
	}
	return snap, entries, hasOlder, nil
}

func filterThreadApprovals(approvals []domain.Approval, threadID string) []domain.Approval {
	var out []domain.Approval
	for _, ap := range approvals {
		if ap.ThreadID == "" || ap.ThreadID == threadID {
			out = append(out, ap)
		}
	}
	return out
}

func runHistoryTUI(ctx context.Context, viewer *historyViewer, in, out *os.File) error {
	restore, err := makeHistoryRawTTY(in, out)
	if err != nil {
		_, werr := io.WriteString(out, viewer.RenderPlain())
		return werr
	}
	defer restore()

	// Switch to alternate screen buffer and hide cursor.
	_, _ = io.WriteString(out, "\x1b[?1049h\x1b[?25l\x1b[2J")
	defer func() {
		_, _ = io.WriteString(out, "\x1b[0m\x1b[?25h\x1b[?1049l")
	}()

	draw := func() {
		w, h := historyTermSize(out)
		if w != viewer.width || h != viewer.height {
			viewer.Resize(w, h)
		}
		_, _ = io.WriteString(out, viewer.Render())
	}
	draw()

	keyCh := make(chan historyKey, 32)
	errCh := make(chan error, 1)
	go func() {
		buf := make([]byte, 64)
		for {
			n, rerr := in.Read(buf)
			if n > 0 {
				data := buf[:n]
				for len(data) > 0 {
					k, consumed := decodeHistoryKey(data)
					if consumed <= 0 {
						break
					}
					data = data[consumed:]
					if k.Kind != hkeyNone {
						keyCh <- k
					}
				}
			}
			if rerr != nil {
				errCh <- rerr
				return
			}
		}
	}()

	sigCh := make(chan os.Signal, 2)
	stopResize := watchHistoryResize(sigCh)
	defer stopResize()

	// Light resize poll fallback for platforms without SIGWINCH (Windows).
	ticker := time.NewTicker(300 * time.Millisecond)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return nil
		case <-errCh:
			return nil
		case <-sigCh:
			draw()
		case <-ticker.C:
			w, h := historyTermSize(out)
			if w != viewer.width || h != viewer.height {
				viewer.Resize(w, h)
				_, _ = io.WriteString(out, viewer.Render())
			}
		case k := <-keyCh:
			if viewer.HandleKey(k) {
				return nil
			}
			draw()
		}
	}
}
