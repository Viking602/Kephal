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

## Selected conversation history

The initial snapshot supplies the most recent entries. When `HasOlder` is set, the desktop requests the [complete earlier history](rpc-fixtures/history.json) in the background. The IPC v2 request uses `history` with `Whole: true`, a nonempty `ThreadID` and a positive, exclusive `Before` equal to the first live sequence. The history describes one consistent read transaction. A successful response uses `raw_bytes` and contains a KARC v1 image. Its ordered index records the sequence range, row count, offsets, lengths, codec and CRC-32 of each JSON-lines block. A background worker validates and decodes all blocks before publishing one chronological prefix for the selected conversation. The desktop releases the wire image after decoding and retains the index for reconnect checks.

The full transfer is bounded to 18 MiB encoded, 512 MiB of JSON lines and 4 MiB per uncompressed block. These limits apply only to the optional transfer. When it exceeds a limit, fails validation or encounters an older daemon, the desktop can still read a bounded range with the ordinary `history` request. IPC v1 and requests without `Whole` retain the JSON response with `Entries` and `HasOlder`. Live updates continue to use the snapshot cursor.

The initial live snapshot selects the latest 240 rows subject to a 2 MiB row data budget. A single oversized entry remains readable in full. When the whole transfer cannot be used, the desktop worker requests successive ranges with `Compact: true` and a positive exclusive `Before`. Each response must move the cursor backwards. The worker publishes the assembled history only after reaching the beginning. Scrolling and jumping use that same complete list. Other clients can still request a specific range. If the byte limit would exclude a requested `MinSeq`, the daemon moves the exclusive end closer to that entry and returns the adjusted [`Before` cursor](rpc-fixtures/history_compact.json). Its absence means the requested end was unchanged.

## Golden Fixtures (`protocol/rpc-fixtures/`)

Golden JSON payloads in `protocol/rpc-fixtures/` serve as contract tests verified by `shared`, `daemon`, and `gui` unit suites so daemon serialization and GUI deserialization structs never drift out of sync.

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
| `bot.send` | `bot_id`, `conversation_id`, `client_id`, `text` | Enqueue a turn in this Bot's FIFO. Refresh state after `BotChanged` for interim text, tool activity and the final reply. |
| `bot.routine` | `bot_id`, `conversation_id`, `routine_action`, `routine`, `client_id` on create | Save, pause, resume, run or delete a scheduled prompt for this conversation. |
| `bot.dispatch` | `bot_id`, `conversation_id`, `client_id`, `project_id`, `thread_id`, `agent`, `text` | Submit a task directly to an Agent. Leave `thread_id` empty to create a thread in the target project. |
| `bot.cancel` | `bot_id`, `run_id` | Cancel a specific run dispatched by this Bot. |
| `bot.stop` | `bot_id`, `run_id` | Stop the turn identified by `active_message`. Queued messages keep their order. Use `bot.cancel` for accepted Agent runs. |
| `bot.decide` | `bot_id`, `approval_id`, `decision` | Accept or decline the single proposed edit. Only `accept` and `decline` are valid. The daemon rejects stale approvals. |
| `bot.models.test` | `bot_id`, `bot` | Test the form's model selection without saving. This call waits for the model and returns `test_result="ok"` on success. |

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
