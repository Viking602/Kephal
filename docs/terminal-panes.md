# Terminal split panes: wire contract

Status: contract for the Zig port of the Go split-pane feature
(Go reference: internal/terminal/session.go, internal/terminal/frame.go at adcd38fc72cb7720bdea75beff7ed9f6f4620c76).
The daemon and the GUI both implement this document. Change it only together.

## Terms

- **Terminal:** one session terminal (`terminal.*`, key `ThreadID`, "__global__" when empty)
  or one CLI terminal tab (`cli.pty.*`, key `block_id`). Both use the same pane model.
- **Pane:** one PTY process inside a terminal. A terminal has 1 to 8 panes.
- **Layout:** a binary split tree of panes (Go `Layout`).

## Rules (same as Go)

1. Pane IDs start at 1 and increase. The daemon does not reuse an ID inside one terminal.
   Split IDs also start at 1 and increase.
2. The first pane runs the terminal's normal command (shell, or the CLI agent for a CLI tab).
   A split pane runs the user's shell in the terminal's working directory (Go `splitShell`).
3. Each pane gets the env var `KEPHAL_PANE_ID=<terminal key>:<pane id>` (Go `preparePaneLaunch`).
4. `split` replaces the leaf of the split pane with a node:
   `{split: <new split id>, ratio: 0.5, vertical: <bool>, a: <old leaf>, b: {pane: <new id>}}`.
   The new pane becomes active. The new pane starts with the size of the split pane.
5. More than 8 panes: error `PaneLimit`. Unknown pane or split: error `PaneNotFound`.
6. `closePane` kills the pane process and removes the leaf; its sibling takes the parent's place.
   Closing the last pane: error `LastPane`. If the closed pane was active, the first remaining
   pane in tree order (left/top first) becomes active.
7. When a pane process exits and other panes remain, the daemon removes the pane as in rule 6.
   When the last pane exits, the terminal ends as it does today (`ended: true`).
8. `ratio` clamps the value to 0.15..0.85. NaN or infinity: error `InvalidParams`.
9. Every layout change (split, close, exit removal, focus, ratio) increments `layout_rev`.
10. `terminal.stop`, a terminal restart and `cli.reopen` stop all panes. A new start has one pane (ID 1).

## Conversation and directory identity

A thread that has switched workspaces carries an opaque `WorkspaceToken`.
For this thread every `terminal.*` request, including stream setup, must
supply both `ThreadID` and that token. This applies after a switch back to
a native worktree or the local project too. A never-bound thread still uses
its original request format. CLI tabs still use `block_id`.

- `ThreadID` identifies the conversation. `WorkspaceID` identifies its logical
  workspace. Each assignment of a working directory has a `LeaseEpoch`.
- `TerminalID` selects the daemon's PTY group for a particular thread, workspace,
  path and lease. Clients cannot pass it as a thread ID. Pane IDs and layout
  revisions are scoped to this group. The shell's `KEPHAL_PANE_ID` continues
  to use the logical thread ID for DAG attribution.
- `BindingSeq` advances when the thread changes its selection. The opaque
  token combines the binding with its lease. Clients copy it from a fresh
  thread projection. A → B → A can recover A's live panes while rejecting
  all old input, resize, split and stop requests with `StaleWorkspaceBinding`.
- The GUI closes the previous stream and drops replies for obsolete bindings.
  The daemon rejects an attach to a live group with a different working
  directory. For a snapshot the GUI activates the checkout before attaching.
  A running PTY, keeper or managed writer prevents exclusive suspension.
  Switching away alone leaves prior shells in their original directory.

See the [workspace wire contract](../protocol/README.md#agenticfs) and
[操作与恢复](agenticfs.md) for recovery and retention.

## JSON shapes

Layout node (Go JSON tags; zero fields are left out):

    {"pane": 1}                                                   // leaf
    {"split": 1, "vertical": true, "ratio": 0.5, "a": {...}, "b": {...}}  // node

`vertical: true` means a top/bottom split ("Split below"). `vertical` false or absent means
left/right ("Split right"). `ratio` is the share of `a` (left or top).

Layout state (reply of every pane RPC below):

    {"layout": <node>, "active": 2, "layout_rev": 7,
     "panes": [{"id": 1, "title": "", "cwd": "", "location": "", "ended": false, "exit_code": 0}, ...]}

## RPC methods

Each method exists twice: `terminal.<name>` (params carry `ThreadID`) and
`cli.pty.<name>` (params carry `block_id`). The GUI already sends extra fields
(`Attachment`/`attachment`, `Vertical`, `direction`); the daemon ignores unknown fields.

| Method | Params (besides the key) | Reply |
|---|---|---|
| `layout` (new) | none | layout state |
| `split` | `pane` (int, 0 = active), `vertical` or `Vertical` (bool) | layout state |
| `closePane` | `pane` (int) | layout state |
| `focus` | `pane` (int) | layout state |
| `ratio` (new) | `split` (int), `ratio` (float) | layout state |
| `input` | existing fields, plus `pane` (int, 0 = active) | unchanged |
| `resize` | existing fields, plus `pane` (int, 0 = active) | unchanged |
| `stream` | existing fields, plus `pane` (int, 0 = the first pane that exists) | stream, see below |

`attach` keeps its params and reply. It starts the terminal with one pane when none runs.

## Stream

`terminal.stream` / `cli.pty.stream` stay raw-byte delta streams, one stream per pane.
The GUI opens one stream for each pane in the layout. Each update keeps today's fields and adds:

- `pane`: the pane ID of this stream.
- `active`: the active pane ID of the terminal (the field already exists in the GUI decoder).
- `layout_rev`: the current layout revision.

When `layout_rev` is higher than the GUI's copy, the GUI calls `layout`.
The daemon sends a heartbeat update without bytes when only the layout changes, so that every
open stream reports the new `layout_rev` promptly (within about 100 ms).
When a pane is closed or exits, its stream sends a last update with `ended: true` and ends.
`ended: true` on a pane stream means only that pane ended; the terminal ended only when the
layout state no longer lists any pane, or when the last pane's stream ends and `layout` fails
with `NotFound`.

## GUI behavior (Go parity)

- The terminal area draws every pane in the layout tree, each with its own libghostty-vt
  instance, with a divider between `a` and `b`. Dragging a divider calls `ratio` (throttled).
- Clicking a pane calls `focus`. Keyboard input goes to the active pane.
- "Split right" / "Split below" split the active pane. "Close pane" closes the active pane and
  is shown only when there are 2 or more panes.
- Each pane sends `resize` with its own cell size when its rectangle changes.
- "Maximize pane" (zoom) is GUI-only view state, as in Go (`nativeTerminalView.zoom`). The
  header toggle zooms the active pane. The toggle in the label strip of a pane makes that pane
  active (`focus`) and zooms it. The zoomed pane fills the terminal area. The other panes keep
  running but get no `resize`. The header badge shows "N panes" or "Zoomed · N". A split, or a
  layout without the zoomed pane or with 1 pane, restores every pane. No RPC carries zoom.

## Amendment 1 (after review against Go)

These rules replace the matching parts above. They restore Go behavior.

- **Rule 3 (env):** the value has the Go prefix. Session terminals: `KEPHAL_PANE_ID=thread:<ThreadID>:<pane id>`. CLI tabs: `KEPHAL_PANE_ID=cli:<block_id>:<pane id>`. The DAG code (daemon) and `callerKey` in `gui/src/views/workbench/sidebar_dag_tree.zig` read this prefix.
- **Rule 7 (exit):** an exited pane stays in the layout with `ended: true` and its `exit_code`, as in Go. The daemon does not remove it. The user closes it with `closePane`. The terminal ends only when all panes have ended. An exit changes `layout_rev`.
- **Rules 5 and 6 (counting):** ended panes count toward the limit of 8 and toward the `LastPane` check, as in Go.
- **Rule 6 (active after close)** also applies when the active pane exits only if a running pane exists; otherwise `active` stays.
- **Resize bounds:** `resize` rejects columns outside 1..500 and rows outside 1..200 with `InvalidParams`, as in Go.
- **GUI:** an ended pane stays visible with its last screen and a short "exited (<code>)" mark, as in Go.
