# Kephal IPC & Wire Protocol Contract

`protocol/` defines the shared IPC wire contract and golden RPC fixtures verified across the pure-Zig workspace:

- **Pure-Zig Daemon (`daemon/`)**: persistent background daemon, SQLite WAL store, agent runtimes (Codex `app-server`, Claude Code `stream-json`, AGY ACP, OpenCode `opencode serve`, Pi RPC, DimAgent `dim-app-server`), MCP bridges, DAG workflow engine, Git/GitHub, PTY host, and browser sidecar coordinator (`daemon/src/core/`, `shared/src/`).
- **Pure-Zig Desktop GUI (`gui/`)**: native GPU-accelerated frontend (Direct3D 11 on Windows, AppKit + Core Animation on macOS, Vulkan 1.3 on Linux Wayland; `gui/src/app/protocol.zig`, `gui/src/app/ipc_client.zig`).
- **Pure-Zig Browser Engine (`browser-engine/`)**: out-of-process Chromium Embedded Framework (CEF 158) headless/SHM frame producer (`shared/src/`, `gui/src/rich/browser_shm.zig`).

## Transport

- **Framing**: 4-byte big-endian unsigned payload length prefix followed by UTF-8 JSON payload (`Request` / `Response`, IPC v1 + v2 delta events).
- **Windows**: Named Pipe (`\\.\pipe\kephal-...`, DACL restricted to the current user SID).
- **macOS**: Unix domain socket (`/tmp/kephal-<uid>/<sha256[:28]>.sock`), peer PID verified via `LOCAL_PEERPID`.
- **Linux**: Unix domain socket (`/tmp/kephal-<uid>/<sha256[:28]>.sock`), peer PID verified via `SO_PEERCRED`.

## LAN and Tailscale remote access

The [tailnet fixtures](rpc-fixtures/tailnet.json) use [shared types](../shared/src/tailnet.zig) on the local IPC connection. The daemon owns the independently enabled LAN, system Tailscale and embedded Tailscale endpoints. Only local callers can invoke `tailnet.status`, `tailnet.config`, `tailnet.login`, `tailnet.logout`, `tailnet.match`, `tailnet.invite`, `tailnet.pair`, `tailnet.revoke`, `tailnet.enqueue`, `tailnet.outbox` and `tailnet.call`. An invitation must specify exactly one scope, either a nonempty `thread_id` or `all_threads: true` for current and future threads. The default status omits authorization links. Treat the explicit `include_login` result, invitation response and pairing request as secrets.

For first use, a local `tailnet.config` request with `{"mode":"lan","enabled":true,"include_system":true}` enables LAN and system Tailscale in one save. Embedded login is independent. Omit `include_system` for a single network change. Snapshots optionally carry the thread effort, message runtime and exit code, and run kind and start time for the ordinary chat renderer.

With `discover: true`, `tailnet.status` probes enabled networks. Only recent Kephal announcements populate `networks[].peers[].node_id`. Discovery conveys no permission. `tailnet.match` takes `mode`, `device_id` and `node_id`. The default `request` action creates a two-minute request. Match the `verification` on both screens. The host can `allow` or `deny`, and the initiator can `cancel`, each with the original `request_id`. The result is a fresh status. Only the established outgoing grant authorizes calls. Quick pairing permits reading and controlling all current and future sessions without approval rights. `TailnetMatchChanged` tells local clients to refresh without carrying any request data.

`tailnet.enqueue` durably stores a normal message on the sending machine under `(peer_id, command_id)`. The same ID must refer to the same binding, thread and text. `queued` acknowledges the local save. `accepted` means the host recorded a run and returned its ID. `tailnet.outbox` takes `peer_id`, `thread_id`, an `action` of `list`, `retry`, `cancel` or `dismiss`, and a `command_id` (optional for `list`). A retry preserves the command ID. After an ambiguous send the sender queries `command.receipt` before considering another submission. The queue never replays approvals, steering or run cancellation.

`tailnet.call` selects an outgoing grant by `peer_id`. The remote envelope binds the protocol version, both application node IDs, the grant, the method and a command ID to the authenticated session. A host projects only the permitted conversation data. Each expanded device uses an independent `snapshot` request for its authorized project and thread list. Selecting a conversation starts `sync` for that grant and thread. The `thread.create` mutation requires control of all threads and accepts only `ProjectID` and the first message in `Text`. The host resolves project defaults and atomically records the thread, queued run and command receipt. See the [access table and recovery rules](../docs/tailnet.md).

Each remote frame carries a 4-byte big-endian length including an 8-byte big-endian request ID, followed by up to 16 MiB of payload. Match responses by ID, as they may arrive out of order. QUIC stream 0 carries the v1 UTF-8 JSON envelopes for commands, receipts and all traffic with a single-stream peer. When both peers support a second bidirectional stream, sending a read on stream 4 opts into bulk replies on that stream. These replies can carry plain JSON or the ASCII marker `KZ01` followed by a Zstandard frame containing the JSON. Limit decompressed output to 16 MiB.

A sync cursor is the tuple `(CursorNodeID, CursorPeerID, CursorThreadID, Cursor)`. An invalid selection requires a new baseline. Replace the timeline on a full response, upsert entries by ID when `TimelineDelta` is true, and keep the previous state on `Unchanged`. Store the new `CutoffSeq` only after accepting the response. History pagination uses the exclusive entry sequence `Before` and never moves this event cursor. Keep live edits when merging a late page.

For a matching cursor, a client that retained the previous `StateID` may send `Reuse.StateID` with `sync`. On a timeline delta, `SameState` permits reuse of `Projects`, `Threads`, `Runs` and `Approvals` after matching that ID. Optional `Reuse.Tail` contains the last message’s `ID`, UTF-8 byte count `Bytes` (at least 1024) and lowercase hexadecimal `SHA256` of its unescaped text. When the host returns `AppendTo`, verify the retained bytes and digest, message ID, thread and sequence, then append the returned `Text` suffix to that message. If the base is missing or inconsistent, discard the delta and request a full snapshot without moving the cursor.

## Visible browser automation

The desktop sends `browser.visible` when the active conversation or visible page changes. Its `tab_ids` list selects the live stream. An optional `watch_thread_id` names the local chat even when the pane is closed. An empty string clears the selection. The daemon uses the existing GUI event polls to expire a disconnected window.

For a watched chat, `browser_open` first opens a distinct blank tab. The thread-scoped `browser.reveal` event asks the desktop to read `browser.state`. The [desktop response](rpc-fixtures/browser_handoff.json) carries a transient `reveal` with an ID and the target tab ID. The desktop reveals the right dock, selects that tab and reports the matching `reveal_id` in `browser.visible` after the page is drawn. Only then does the tool navigate. Subsequent navigation and input request a reveal when their target is hidden. Read-only observations leave the selected tab alone.

The worker waits outside the actor lock for up to four seconds. An unconfirmed reveal returns `BROWSER_NOT_VISIBLE` without sending the pending navigation or input. Control changes and closed tabs invalidate the waiting operation. Background conversations, headless callers and legacy clients continue without the handshake. A reveal never transfers control.

## Browser handoff

On startup and conversation switches a hidden pane asks for `browser.status` with `handoff_only` and the current `thread_id`. If no handoff is pending for the thread the daemon returns JSON `null` and the client keeps its existing browser state.

The daemon emits a thread-scoped `browser.handoff` event. The desktop refreshes `browser.status` even if the browser pane is closed. Each tab belonging to that thread carries the same [handoff](rpc-fixtures/browser_handoff.json) with the request ID, the tab to reveal and a brief instruction. The desktop sends `browser.return_control` with the matching thread, request ID and the tab the user chose. The response has the same shape as `browser.status`. The request accepts a single return. A returned tab carries `agent_control` in desktop status with the request ID, selected tab and originating `run_id`. The instruction is cleared on return.

A desktop `browser.take_control` request includes `thread_id`, `handoff_id` and `tab_id`. It must match the most recent return and the current run. It creates a fresh request ID and sets `taken_over` so a delayed click from the previous handoff cannot release the new one. Closing the final tab clears pending and returned states.

The desktop sends the same identifiers to `browser.stop_task` to end the displayed browser task in either control state. The daemon verifies the request against the tab owner and run lease, wakes pending waits, invalidates browser handles and removes the overlay. The agent sees `BROWSER_TASK_STOPPED` on a waiting, interrupted or subsequent browser tool call. The run, other tools and open tabs remain active. A different live run in the same thread clears the stop. A standalone client without a run can start fresh after the user closes its last tab.

The [browser MCP](../docs/browser-mcp.md) waits for that decision outside the actor lock. The agent's status response omits tab details and the desktop request ID while the user has control.

## Agent installation and authentication

The desktop uses `runtime.install.status` to follow active jobs by runtime. An upgrade has
`action: "update"`. A job reports its current or last attempted `stage`. During downloads
`downloaded_bytes` is the number written and `total_bytes` is zero when the length is unknown.
Failures may include `http_status`, `exit_code`, a reason in `message` and a bounded diagnostic
tail in `output`. Missing optional fields indicate that the information is unavailable.

`runtime.auth.status` returns running and failed jobs by default. Pass
`{"IncludeFinished":true}` to include the most recent successful or cancelled job for
each runtime and omit raw terminal output. One-time links and device codes are only
available while authentication is in progress. The fixture is
`rpc-fixtures/runtime_operations.json`.

## Skill catalog

The workspace bridge binds `ThreadID` for [tool.skill_catalog](rpc-fixtures/skill-catalog.json). The caller may supply a `key` to recheck one skill. The daemon resolves the runtime and workspace from the bound thread and applies current project and runtime settings. A disabled or missing key returns an empty `skills` list. Each result contains the key, name, description and path. Reading the file still requires the runtime’s file tool.

## Selected conversation history

See the [performance results and benchmark instructions](../docs/history-performance.md) for the desktop and streaming read paths.

Opening a conversation starts one automatic load. The v2 snapshot sends the most recent 240 rows within a 2 MiB source-data budget, allowing a single larger row. The desktop immediately requests the remaining history when `HasOlder` is true. It issues the [whole prefix request](rpc-fixtures/history.json) with `Whole`, `Summaries`, the thread ID and the first live sequence as the exclusive `Before` boundary. The UI can display recent messages while the worker prepares the complete prefix. It publishes the prefix in chronological order in one update. Scrolling, jumping and returning to the bottom keep that prefix until the conversation changes or a historical edit invalidates it. Live events retain their separate snapshot cursor.

An IPC v2 `raw_bytes` response contains a KARC v1 image with an ordered index and CRC-32 checksums. Unchanged frames can be forwarded directly. The projected transfer limits are 18 MiB encoded, 512 MiB of JSON lines and 4 MiB per uncompressed block. Omitting `Summaries` preserves the full output for export clients. IPC v1 and requests without `Whole` retain the JSON response.

If a whole transfer is unavailable, the worker reads compact ranges automatically until `HasOlder` is false. Each request moves the exclusive `Before` cursor to the lowest sequence received. A repeated cursor, invalid ordering, inconsistent boundary or empty range with more data fails the load. The UI never receives an incomplete prefix. Navigation markers can be used while the prefix is in flight. A pending jump resolves against the same completed list.

The optional `Summaries` flag on snapshots, compact ranges and whole transfers permits [deferred output](rpc-fixtures/history_summary.json) for completed tools. Opening a deferred tool uses `Compact: true`, `Limit: 1`, `Before: Seq + 1` and, when positive, `AfterSeq: Seq - 1`, omitting `Summaries`. An independent worker verifies the sequence and the UI checks the selection, entry ID and kind before attaching the result. Closing the inspection releases the detached entry. Stored SQLite rows and archive frames keep their original contents.

Other range clients can still supply `MinSeq` to center a backward range on a target. A smaller [exclusive end](rpc-fixtures/history_compact.json) may be returned to include the target. An absent `Before` means the requested end was used. A [forward request](rpc-fixtures/history_forward.json) reads the open interval between `AfterSeq` and `Before`. `HasNewer` indicates whether more entries exist in the interval.

The side panel requests [native child history](rpc-fixtures/native-history.json) with the child provider ID in `ThreadID` and the parent Kephal run in `NativeParentRunID`. The daemon resolves the runtime and session for that run, then verifies the relationship before returning any rows or revision. Codex skips inherited records. AGY and Claude read their own transcript formats. OpenCode reads its session database in a single read transaction. Missing or unrelated records return no revision, so the panel can fall back to details from the parent.

Each page contains at most 240 rows. File readers examine at most 8 MiB of child records per page and one preceding delimiter byte. Native JSONL cursors support files smaller than 1 TiB. A single record can span several pages of visible rows. Treat `Seq` as an opaque, increasing 64-bit integer and pass the first visible sequence unchanged as the exclusive `Before` for older rows. When a range contains no visible records, an empty `Entries` array and `HasOlder=true` carry a smaller positive `Before`. Pass this value to the next request and retain any rows already displayed.

A refresh echoes `NativeBytes` as `NativeKnownBytes`. This value is a file length or an opaque database revision. An unchanged latest page returns the revision without `Entries`. Older pages ignore the refresh token. The [legacy Codex fields](rpc-fixtures/history_codex_child.json) remain supported. Native fields take precedence when both are present.

## agenticFS

The [agenticFS fixture](rpc-fixtures/agenticfs.json) covers all 15
`agenticfs.*` methods, the selected thread and project, an example selection,
status and task evidence. The daemon parses the fixture with strict schemas
in `src/core/rpc/agenticfs.zig`. Shared response projections live in
`shared/src/protocol.zig` and the GUI imports them. A projection intentionally
omits some daemon-only details. Readers check `protocol == 1`.

| Methods under `agenticfs.` | Request and lifetime |
| --- | --- |
| `status` | With no project, returns the global `control` object. A project or thread adds storage policy, recovery IDs, historical validation and the current binding. |
| `configure` | Send `enabled` alone with optional `control_revision` to change the global switch. A separate request with `ProjectID` or `ThreadID` sets storage options with optional `policy_revision`. Large-file chunking defaults to off. Old manifests remain readable. |
| `new`, `switch`, `activate` | Default creation honors the global switch. Explicit `mode="agenticfs"` requires it on. `control_revision` guards a decision made in a prior settings view. `enter=false` leaves the selection alone. A live agent must stop using its previous directory on `pending_next_turn`. Activation publishes a new lease if needed. |
| `files`, `checkpoint`, `export` | File edits use the observed revision and each path's digest. Explicit `new_files` are relative source paths. Checkpoints pin the index and working roots. Native exports return a plain directory in `path` and, if the imported Git index differs, a companion `index_path`. Legacy exports retain their private Git repository. |
| `cache`, `suspend`, `maintain` | The host partitions private tool profiles. A normal suspension checkpoints and retains the directory. Only the host may assert `exclusive`, name private files, keep sources on suspension, collect grants, manage the global budget or release storage. |
| `preview`, `verify`, `apply`, `recover` | Native main-directory previews can be provisional (`partial=true`). Verification captures the complete source, target and merged roots. Check both validations and conflict status. The daemon rechecks the inputs before writing. Application and conditional recovery require explicit confirmation. |

Each Kephal data directory starts with the switch enabled at revision 0.
A saved choice, including an explicit disable, survives upgrades and restarts.
The switch applies to all existing and future projects. `settings.get` projects the same `agenticfs`
object as `agenticfs.status.control` with `enabled` and `revision`. Standard
settings saves preserve this read-only projection. A global configure reply
includes `scope="global"`, `control` and `preserved=true`. A replay returns the
latest state. Host settings require no project. A thread-bound caller remains
subject to the binding and permission checks even for global changes.
Disabling preserves all existing workspaces and routes new automatic isolation
to Git worktrees. Project storage options cannot override this switch.

A project without an explicit storage policy uses `protection="native"`.
`WorkspaceFormat="native_v2"` identifies a branch backed by immutable content
and a plain working directory. `git_v1` preserves existing checkouts. The
explicit `copy` and `borrow` policies create Git-backed workspaces. For a plain
folder or an unborn Git repository, supply `import_files` on the first `new`.
The approved paths are remembered for that source identity. The Git adapter
reads HEAD by default and only includes working edits on explicit request.

`preview.target` defaults to `origin`, which resolves to the parent or the
main project directory. `main` goes directly to the project directory. An
explicit `include_parent=true` can include inherited changes only on a child
with `target="main"`. The default rejects a path that depends on unmerged
parent content with `ParentChangesRequired`. The candidate records the
resolved destination, common root and progress revision. Resolve conflicts
by candidate ID without overriding its scope or destination. A provisional
preview covers the affected paths only. `verify` expands it to the complete
approved inputs and checks that the reviewed patch is unchanged. `apply`
requires confirmation. With explicit `require_validation=false` an unverified
clean projection may be applied subject to write-set and failure checks.
The apply receipt includes `verified` for the two successful validation runs.

Requests reject unknown keys and fields for other methods. Omit `paths` in
`preview` for the full source delta or supply a nonempty list of exact changed
paths. Use `files` with `action="inspect"`, `candidate_id` and `path` for a
frozen comparison. To resolve conflicts, send the old `candidate_id` with
`resolutions` to `preview`. This issues a fresh candidate under the same scope.
Only a successful rerun of a failed command clears that check on the same
inputs. Even if the most recent command passed, `validation_blocked` in the
candidate and `status.latest_preview` prevents publication while other failed
checks remain.

Thread mutations carry the observed `WorkspaceToken` from status or the
thread projection. Repeat a lost request with the same operation ID and
arguments. Successful creation and selection receipts can also be looked up
using the current binding. Replaying a receipt never selects an old workspace.
A stale token or revision requires a refresh. Never replay a mutation blindly
on a broken transport. A running agent's MCP bridge pins the caller's identity
and token. Interactive users can reach the host-only operations through the
workspace CLI. See [terminal routing](../docs/terminal-panes.md#conversation-and-directory-identity)
and the [usage guide](../docs/agenticfs.md).

## Golden Fixtures (`protocol/rpc-fixtures/`)

Golden JSON payloads in `protocol/rpc-fixtures/` serve as contract tests verified by `shared`, `daemon`, and `gui` unit suites so daemon serialization and GUI deserialization structs never drift out of sync.

A [closed child thread](rpc-fixtures/subagent_closed.json) carries `SubagentClosed: true` in snapshots and thread updates. The desktop hides it from agent lists and keeps its history accessible at the original delegation. A follow-up sets the flag to false. When the flag is absent, the desktop uses the available tool results.

An [assistant timeline entry](rpc-fixtures/assistant_phases.json) can carry an optional `Phase` of `commentary` or `final_answer`. `Status` tracks the individual message. A completed progress message stays in the work log, and a final answer may still be streaming. After the run finishes, the GUI shows all explicitly marked answer parts and places usage below the last one. Steering and answering a question preserve each message's role.

For older Codex history without phase metadata, the GUI shows the last assistant item because the daemon already groups streamed text by `agentMessage` ID. Other untagged runtimes can split one reply across adjacent entries, so the GUI keeps the last consecutive group. Expanding the turn shows the original messages in order.

Answers to non-blocking questions can include [`AskReply`](rpc-fixtures/ask_reply.json) in `run.steer` and `run.send`. The runtime receives the original `Text`. The daemon retains the optional metadata on the queued run and timeline entry so the client can display the answer at the corresponding question. `QuestionID` identifies the question within its thread. `QuestionSeq` is the fallback for entries without an ID. `Choices` contains one display string per question in order, with secret answers masked.

A running [Run](rpc-fixtures/run_retry.json) can include `Retry` while the runtime reconnects. Positive `Attempt` and `Limit` values give the current attempt and maximum. Missing or zero counts mean the runtime supplied no usable counter. The daemon publishes the change through `RunUpdated` and removes `Retry` when model output resumes. Clients ignore this field outside the running state.

## Bots

All Bot methods take [`BotRequest` parameters](rpc-fixtures/bot_requests.json) and return a [`BotState` result](rpc-fixtures/bot_state.json). The request fixture contains independent examples. Send one method and its parameters per RPC. The shared field definitions live in [protocol.zig](../shared/src/protocol.zig).

| Method | Parameters | Effect |
| --- | --- | --- |
| `bot.state` | `bot_id`, `summary_only` (optional) | An empty ID selects the first Bot. An unknown ID clears selection. Sidebar clients can request only names, previews and running status with `summary_only=true`. |
| `bot.state` | `bot_id`, `conversation_id`, `before_turn` | When `has_older` is true, pass the first visible user message ID. Prepend the returned messages and update `has_older`. Each page includes up to 50 complete turns. This response omits the current Bot settings, live progress and project lists. |
| `bot.state` | `bot_id`, `run_id` | On a `BotProgress` event matching the active message, request only the current partial assistant reply. Ignore empty or stale responses. A `BotChanged` event still requires a fresh snapshot. |
| `bot.save` | `bot` | Create with an empty `bot.id` and version 0. To edit, send the current ID and version with the complete form. |
| `bot.delete` | `bot_id` | Remove the Bot. Its projects and execution threads remain. |
| `bot.send` | `bot_id`, `conversation_id`, `client_id`, `text` | Send to the conversation at any time. The daemon delivers the message to the active Bot or starts work with the conversation history if idle. Refresh after `BotChanged` for replies, approvals and tool activity. |
| `bot.routine` | `bot_id`, `conversation_id`, `routine_action`, `routine`, `client_id` on create | Save, pause, resume, run or delete a scheduled prompt for this conversation. |
| `bot.dispatch` | `bot_id`, `conversation_id`, `client_id`, `project_id`, `thread_id`, `agent`, `text` | Submit a task directly to an Agent. Leave `thread_id` empty to create a thread in the target project. |
| `bot.cancel` | `bot_id`, `run_id` | Cancel a specific run dispatched by this Bot. |
| `bot.stop` | `bot_id`, `run_id` | Stop the work identified by `active_message`, including a chat waiting for worker capacity. Use `bot.cancel` for accepted Agent runs. |
| `bot.decide` | `bot_id`, `approval_id`, `decision` | Accept or decline the single proposed edit. Only `accept` and `decline` are valid. The daemon rejects stale approvals. |
| `bot.models.test` | `bot_id`, `bot` | Test the form's model selection without saving. This call waits for the model and returns `test_result="ok"` on success. |

Send to the Bot using its `conversation_id` regardless of `busy`. Each message has its own `id`. Render both `user` and `steer` as user messages. The shared `turn_id` groups work for history, progress and cancellation. A new message interrupts outdated inference and withdraws a pending Bot edit approval. Commands and submitted Agent runs keep reporting results. When all workers are occupied, additional messages join the same visible request before inference starts. The `queued` count covers background prompts.

Retry an uncertain send with the same `client_id` and payload even if the Bot has finished replying. The daemon checks duplicates before resolving the active work. Older callers can supply an optional `run_id` guard that must match `active_message` or the send fails with `BotTurnChanged`. Each message is limited to 32 KiB. An active request accepts up to 32 updates totaling 64 KiB. Preserve the draft on `BotSteerLimit`.

For `bot.routine`, use `routine_action="save"` and supply a name, prompt and schedule. Omit the ID and supply a fresh `client_id` to create. Retry an uncertain creation with the same key and payload. Edits and the actions `pause`, `resume`, `run` and `delete` require the latest routine ID and version from `BotState.routines`. Refetch on `BotRoutineChanged`. Running manually preserves the schedule. Pause and deletion affect future triggers only.

| Kind | Parameters |
| --- | --- |
| `after`, `every` | `seconds`, minimum 1 for a single delay or 10 for repeating intervals, maximum 366 days |
| `at` | `time` as a future local `YYYY-MM-DD HH:MM` |
| `daily`, `weekly` | Local `time` as `HH:MM`, plus `weekday` from 1 (Monday) through 7 (Sunday) for weekly runs |

`next_at` and `scheduled_for` use Unix seconds. A paused or finished routine has no deadline (`next_at=0`). The daemon formats `next_local` and `last_local` in its local time zone. A routine's input message carries `routine_id` and the original `routine_name` even after deletion. A manual run has `scheduled_for=0`. Follow `turn_id` to the steps and reply. The optional `shutdown` parameter `if_idle=true` returns false while a timer, active work or another connected client needs the daemon.

Use a fresh `client_id` for each send or dispatch. Reuse that ID with the same payload for retries. The daemon uses the envelope's `command_id` if the client omits `client_id`. Pass the last observed `conversation_id` when sending to reject stale input after a scope change.

Group messages by `turn_id`. User input, assistant progress and the final answer belong to the conversation. The `tool` role carries the operation, target and status for the activity view. An assistant message with `status=running` is provisional. Replace it on the next snapshot. The active `approval` holds the project, path and exact replacement text. An empty `old_text` requests a new file. On restart, only unclaimed turns resume.

A saved Bot with an empty `project_id` can address any imported project. A bound Bot covers existing and new threads in its project, including threads created by the user. The daemon checks the actual project of a targeted thread. An archived or workflow-managed thread can appear in the list even when it cannot accept a regular dispatch. Look up project names in the existing project snapshot.

Manual dispatches produce an `assistant` message keyed by the run ID with the Agent in `tool`. Its `status` and `content` follow that run. The completion timestamp falls back to the request time until the run finishes.

Treat `bot.conversation_id` as the active Bot history key, separate from the Agent's `thread_id`. Discard cached messages when that key changes. An `invalidated` project binding requires the user's attention and never grants global access.

The optional `bot.avatar` is a `Bot.Symbol` name or a lowercase SHA-256 digest of a local image. An empty value restores the default avatar. Preserve it on edits. The desktop stores images under `<dataDir>/bot-avatars/`. RPCs carry only the identifier.

The Bot's decision model uses the complete `(source, provider_id, model_id)` from `models[].ref`. Preserve slashes in `model_id`. The settings service owns credentials and endpoint configuration. The separate `agent` field selects the task executor (`codex`, `claude`, `agy`, `pi`, `dim`, or `opencode`). Match task results by `run_id` because a thread may host multiple runs.
