# Lifecycle hooks in isolated agent profiles

Kephal starts every agent CLI (Claude Code, Codex, AGY, Pi, Dim) in an isolated
runtime profile under `<dataDir>/runtime-profiles/<runtime>/`. The agent does not
read its usual user or project config there. Kephal works out **one hook set** and
writes it into each profile at launch, in the runtime's own format.

## Where hooks come from

| Source | Where it is defined | Applies to |
| --- | --- | --- |
| Kephal managed | Settings → Extensions → Hooks (`extensions.json` → `hooks`) | Every runtime that supports the event, unless narrowed with the agent scope picker. Scope can be *All projects* or one project (the repository and all its worktrees). |
| Project hook files | `<project>/.claude/settings.json`, `<project>/.claude/settings.local.json` (Claude), `<project>/.codex/hooks.json` (Codex), `<project>/.dimcode/hooks.json` (Dim) | Only the runtime that declared them, because their input is in that runtime's own format. They run through `kephal hook-shim --runtime <rt>`, which passes stdout, stderr and the exit code through unchanged (exit 2 = block) and adds `extra` (see below). |
| Shared / project `.agents` | `~/.agents/hooks.json`, `<project>/.agents/hooks.json` | Every runtime (through the cross-agent shim) |
| Plugins | Hooks inside enabled plugin bundles | As the plugin declares |
| Built-in | Kephal's desktop-input guard (when Computer Use is on) | Every runtime |

**Honor project hook files** is on by default. You can turn it off in
Settings → Hooks, and you can disable a single imported hook with its switch. Kephal
skips a project file that sets `"disableAllHooks": true`. Only `command` hooks
are imported. Claude `prompt` / `agent` / `http` hook types are not imported.

When you select one agent in the agent lens, Settings → Hooks shows **Active
hooks for <agent> sessions**. This is the exact list the next session for the
current project receives, with the source of each hook (Kephal managed / project /
shared / plugin / built-in) and its source file.

## Host config: follow live or import a copy

When you run an agent directly, it loads its own config from your home folder.
Kephal's isolated profiles hide that config. **Settings → Extensions → Host
Import** (本机导入) is the one place that handles it, with its Skills / MCP /
Plugins / Hooks tabs and agent filter. Each hook, MCP server and plugin found
there has one of three states:

| State | Meaning |
| --- | --- |
| **Live** | Read from the host file at every launch and carried into the isolated profile of the runtime that declared it. This covers chat sessions, CLI tabs and DAG nodes; they all share one launch plan. |
| **Imported** | A Kephal copy exists (the Import button). The copy is what loads, so the live item is not loaded as well. |
| **Not loaded** | Shown with the reason: switched off, follow-live is off, not enabled natively, or the same item already loads from another source. |

**Follow host config live** is on by default. It sits at the top of the Host Import
tab, and each live item also has its own switch.

| Runtime | Hooks followed live | MCP servers followed live | Plugins followed live |
| --- | --- | --- | --- |
| Claude Code | `~/.claude/settings.json` `hooks` | `~/.claude.json` top-level `mcpServers` | `enabledPlugins` in `~/.claude/settings.json`, resolved through `~/.claude/plugins/installed_plugins.json` and unpacked by the regular plugin pipeline (skills, MCP servers including inline manifest `mcpServers`, hooks) |
| Codex | `~/.codex/hooks.json` (hooks inside `config.toml`: not supported) | `~/.codex/config.toml` `[mcp_servers.*]` | not supported (use Import) |
| AGY | `~/.gemini/config/hooks.json` | `~/.gemini/config/mcp_config.json` | not supported (use Import) |
| Pi | not supported (Pi extensions are code) | `~/.pi/agent/mcp.json` | not supported (use Import) |
| Dim | `~/.dimcode/hooks.json` | — | — |

How live items behave:

- **Hooks** run through `kephal hook-shim` with the declaring runtime's protocol.
  stdout, stderr and exit codes pass through, and the payload gets `extra`.
  Imported copies of hooks run as native commands and do **not** get `extra`; the
  Hooks tab says so. A file that sets `disableAllHooks: true` is not followed.
- **MCP servers:** env values and headers are copied as-is into the runtime's
  0600 profile file and are never logged. A server reaches only the runtime whose
  config declared it, unless its agent scope widens it.
  `mcpServers` in `~/.claude/settings.json` is listed but not loaded, because
  Claude Code itself does not read it.
- **Nothing loads twice:**
  - hooks are compared by event, matcher and command. The matcher is included
    because plugins such as context-mode register one script for several
    matchers;
  - MCP servers are compared by ID or endpoint;
  - plugins are compared by canonical path or ID.

  A Kephal copy wins, and an equal project or `.agents` item wins over the host
  item. Inside one launch, identical hooks from any two sources also run once.

Each per-item choice is persisted in `<dataDir>/extensions.json` (for example
`~/.kephal/extensions.json`), keyed by the Host Import candidate key
`<origin>:<id>`:

```json
{
  "host_live": true,
  "shared_mcp_overrides": {
    "host-claude:jcodemunch": {"disabled": true},
    "host-claude:trilium": {"disabled": true},
    "host-pi:jcodemunch": {"disabled": true}
  },
  "shared_hook_overrides": {"host-claude:<hook id>": {"disabled": true}},
  "shared_plugin_overrides": {"host-claude:<plugin id>": {"disabled": true}}
}
```

The keys are listed under `host_hooks[].key`, `host_mcps[].key` and
`host_plugins[].key` in `kephal ctl extensions.get '{"include_host":true}'`. To
change the settings from the command line, send the whole edited settings object
back with `kephal ctl extensions.save '<json>'`.

## How each runtime gets the hook set

| Runtime | Native format Kephal writes | Project hook import |
| --- | --- | --- |
| Claude Code | `hooks` in the `--settings` file of the profile (`runtime-profiles/claude/<hash>/settings.json`) | `.claude/settings.json`, `.claude/settings.local.json` |
| Codex | `CODEX_HOME/hooks.json` (+ trusted hashes in `config.toml`) | `.codex/hooks.json` |
| AGY | `--gemini-dir/config/hooks.json` | Not supported (no project hook file) |
| Pi | Generated `kephal-bridge.mjs` extension (`-e`) | Not supported (no project hook file; Pi extensions are code) |
| Dim | `DIMCODE_HOME/hooks.json` | `.dimcode/hooks.json` |

Event coverage differs by runtime. The agent scope picker marks a runtime as
*Unsupported for this event* rather than silently dropping the hook.
`SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse` and `Stop` work
everywhere. `PreCompact`, `PostCompact` and `SessionEnd` work on Claude, Codex and
Pi. `PermissionRequest` works on Claude, Codex and Dim.

## Enforcement

Claude Code is launched with `--setting-sources=` (no user, project or local
settings files) and `--settings <profile>/settings.json`. The hooks in that file
therefore cannot be removed or overridden by anything the agent or the repository
writes to its own settings files. Only an administrator's managed policy ranks
higher. Kephal does **not** use Claude's managed settings or
`allowManagedHooksOnly`, for two reasons:

- Claude Code reads managed settings only from fixed, root-owned system paths
  (`/etc/claude-code/managed-settings.json`,
  `/Library/Application Support/ClaudeCode/`, `C:\Program Files\ClaudeCode\`). A
  per-profile launcher cannot relocate them.
- `allowManagedHooksOnly` (and `disableAllHooks`) make Claude Code refuse `/goal`.

When the hook set is empty, Kephal writes no `hooks` key. It never writes
`disableAllHooks`, so built-in hook features such as `/goal` keep working.
Internal one-shot Claude calls (title generation, reviewer, catalog probe) still
run with hooks off. They have no tools, and firing your lifecycle hooks for
Kephal's own bookkeeping would cause side effects.

## Environment seen by hooks

Hook commands inherit the full environment of the agent process. That includes
the DAG node identity Kephal sets for orchestrated runs (`KEPHAL_DAG_RUN_ID`,
`KEPHAL_DAG_FLOW_ID`, `KEPHAL_DAG_NODE_ID`, `KEPHAL_DAG_ATTEMPT`,
`KEPHAL_DAG_ITERATION`, `KEPHAL_RUN_DIR`, `KEPHAL_ARTIFACTS_DIR`). The cross-agent
shim (`kephal hook-shim`) passes the environment through unchanged and only adds
`KEPHAL_RUNTIME`, `KEPHAL_HOOK_EVENT`, `KEPHAL_HOOK_ID`, `KEPHAL_TOOL_NAME`,
`KEPHAL_CWD` and `KEPHAL_PAYLOAD_JSON`. The Pi bridge passes `process.env` to every
hook it spawns.

## The `extra` payload field (DAG node identity)

When the agent runs as a DAG node, hooks that go through Kephal's shim receive one
extra top-level field in the JSON on stdin. This covers Kephal-managed hooks in
*Cross-agent shim* mode, imported project hooks, `.agents` hooks and the hooks the
Pi bridge runs:

```json
{
  "...": "every field the agent sent, unchanged",
  "extra": {
    "agent_type": "blackbox-test-writer",
    "kephal_runtime": "claude",
    "kephal_dag": {
      "run_id": "…",
      "flow_id": "…",
      "node_id": "…",
      "attempt": 1,
      "iteration": 0
    }
  }
}
```

- The keys of `KEPHAL_DAG_EXTRA_JSON`, the node's `extra` object, are copied to
  the top level of `extra`. In the example above that is `agent_type`.
- `kephal_runtime` is the runtime that fired the hook.
- `kephal_dag` holds only the identity variables that are set
  (`KEPHAL_DAG_RUN_ID`, `KEPHAL_DAG_FLOW_ID`, `KEPHAL_DAG_NODE_ID`,
  `KEPHAL_DAG_ATTEMPT`, `KEPHAL_DAG_ITERATION`). `attempt` and `iteration` are
  numbers when they parse as integers.
- `extra` is added only when at least one of those variables is set. Outside a DAG
  run, the payload is byte-for-byte what the agent sent.
- Fields the agent sends are never modified. If the agent already sent an `extra`
  object, its keys win, and Kephal only adds the keys that are missing. A
  non-object `extra` or a non-object payload is left untouched.
- Hooks in *Native raw command* mode bypass the shim. They do not get `extra`, but
  they can still read the `KEPHAL_DAG_*` environment variables.
