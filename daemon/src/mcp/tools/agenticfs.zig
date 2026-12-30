//! The model supplies intent and tool-specific build choices. The bridge
//! supplies the caller's identity, binding and operation id.
const Tool = @import("registry.zig").ToolSpec;
const strings = "{\"type\":\"array\",\"items\":{\"type\":\"string\"}}";
const id = "\"workspace_id\":{\"type\":\"string\"}";
const candidate = "\"candidate_id\":{\"type\":\"string\"}";
const files = "\"new_files\":" ++ strings;

pub const workspace_tools = [_]Tool{
    .{
        .name = "workspace_new",
        .ipc_method = "agenticfs.new",
        .description = "Create and enter an isolated workspace when the user asks for a new workspace. Normally call with {}. A new plain folder needs import_files listing approved paths. Native branches have no .git directory. Uses agenticFS when globally enabled, otherwise a Git worktree. Explicit agenticfs mode requires the global switch. Do not trigger on discussion. Honor pending activation and never continue in an old cwd.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"mode\":{\"enum\":[\"auto\",\"agenticfs\",\"worktree\",\"local\"]},\"enter\":{\"type\":\"boolean\"},\"include_local_changes\":{\"type\":\"boolean\"},\"source_id\":{\"type\":\"string\"},\"checkpoint_id\":{\"type\":\"string\"},\"saved\":{\"type\":\"boolean\"},\"import_files\":" ++ strings ++ "," ++ files ++ "},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_status",
        .ipc_method = "agenticfs.status",
        .read_only = true,
        .description = "Show the current workspace, origin, switch targets, activation, pending recovery, build cache grants, global control and project storage policy.",
        .input_schema = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_configure",
        .ipc_method = "agenticfs.configure",
        .description = "Only on explicit request, set enabled alone to turn agenticFS on or off globally for ALL projects. Off preserves existing workspaces. In a separate call set project storage options. Optional chunk_large_files deduplicates parts of newly stored large files. Native (default) stores snapshots directly. Copy preserves a private Git checkout. Borrow requires explicit user authorization for a visible local protection ref that may be mirrored.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"enabled\":{\"type\":\"boolean\"},\"control_revision\":{\"type\":\"integer\",\"minimum\":0},\"native_clone\":{\"type\":\"boolean\"},\"chunk_large_files\":{\"type\":\"boolean\"},\"protection\":{\"enum\":[\"native\",\"copy\",\"borrow\"]},\"authorize_ref\":{\"type\":\"boolean\"},\"idle_cache_bytes\":{\"type\":\"integer\",\"minimum\":0},\"reserve_bytes\":{\"type\":\"integer\",\"minimum\":0},\"max_base_bytes\":{\"type\":\"integer\",\"minimum\":0}},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_switch",
        .ipc_method = "agenticfs.switch",
        .description = "Switch this conversation to a workspace id, 'local', or 'previous' (default). Keep earlier terminals with their original workspaces. Follow the activation receipt.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ id ++ "},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_files",
        .ipc_method = "agenticfs.files",
        .description = "List source entries, search paths, read a file or apply a batch to the current workspace. Use inspect with candidate_id and path to compare a preview’s base, source, target and merged versions. For edit supply revision and each expected_digest from read (empty only for missing files). Paths are relative. Re-read on stale revisions.",
        .input_schema =
        \\{"type":"object","properties":{"action":{"enum":["list","search","read","changes","edit","inspect"]},"candidate_id":{"type":"string"},"path":{"type":"string"},"revision":{"type":"integer"},"changes":{"type":"array","items":{"type":"object","properties":{"action":{"enum":["write","rename","delete"]},"path":{"type":"string"},"expected_digest":{"type":"string"},"content":{"type":"string"},"to":{"type":"string"},"mode":{"enum":["file","executable","link"]}},"required":["path","expected_digest"],"additionalProperties":false}}},"required":["action"],"additionalProperties":false}
        ,
    },
    .{
        .name = "workspace_checkpoint",
        .ipc_method = "agenticfs.checkpoint",
        .description = "Pin the current tracked source and index as an immutable checkpoint. Pass its id as checkpoint_id to workspace_new to fork later. Include new untracked source only when authorized.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}," ++ files ++ "},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_cache",
        .ipc_method = "agenticfs.cache",
        .description = "Optionally reserve a private cache in an active workspace. Supply the actual tool, version, target, build mode, and a nonsecret fingerprint of relevant flags and dependencies. Use fresh for a clean comparison. Existing only describes the directory. Check the tool's logs for a hit.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"profile\":{\"type\":\"object\",\"properties\":{\"tool\":{\"type\":\"string\"},\"version\":{\"type\":\"string\"},\"target\":{\"type\":\"string\"},\"mode\":{\"type\":\"string\"},\"inputs\":{\"type\":\"string\"},\"fresh\":{\"type\":\"boolean\"}},\"required\":[\"tool\",\"version\",\"target\",\"mode\",\"inputs\"],\"additionalProperties\":false}},\"required\":[\"profile\"],\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_usage",
        .ipc_method = "agenticfs.maintain",
        .description = "Inspect compressed objects, unreachable bytes, and the project's idle build cache. This is a dry run.",
        .input_schema = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_suspend",
        .ipc_method = "agenticfs.suspend",
        .description = "Checkpoint the current workspace. Preserve its directory when writers or private files may still be present. Never assert external ownership on behalf of the user.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ files ++ "},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_export",
        .ipc_method = "agenticfs.export",
        .description = "Export the current source to a new independent directory. Native exports contain no .git directory. Does not publish private Git refs or ignored data.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ files ++ "},\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_preview",
        .ipc_method = "agenticfs.preview",
        .description = "Preview only. Default target origin is the parent or project folder. Set target main for the project folder, including from a child. Only use include_parent when explicitly asked to include inherited changes. A partial preview needs full validation before verified apply. Include untracked source with new_files. Use paths for a nonempty exact list of changed files. To resolve conflicts inspect them first, then send candidate_id and a decision for each conflict. This returns a fresh candidate requiring validation. Never reduce requested checks.",
        .input_schema =
        \\{"type":"object","properties":{"target":{"enum":["origin","main"]},"include_parent":{"type":"boolean"},"require_validation":{"type":"boolean"},"new_files":{"type":"array","items":{"type":"string"}},"paths":{"type":"array","minItems":1,"items":{"type":"string"}},"candidate_id":{"type":"string"},"resolutions":{"type":"array","items":{"type":"object","properties":{"path":{"type":"string"},"take":{"enum":["base","source","target","delete","text"]},"content":{"type":"string"},"mode":{"enum":["file","executable"]}},"required":["path","take"],"additionalProperties":false}}},"additionalProperties":false}
        ,
    },
    .{
        .name = "workspace_verify",
        .ipc_method = "agenticfs.verify",
        .timeout_ms = 1_260_000,
        .description = "Run the authorized build or test command as argv against the source and the exact merge candidate separately. Report both results. Never assume a clean merge means tests passed.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ candidate ++ ",\"argv\":" ++ strings ++ "},\"required\":[\"candidate_id\",\"argv\"],\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_apply",
        .ipc_method = "agenticfs.apply",
        .description = "Only on explicit user intent to merge, apply a current candidate to its recorded target. Preview-only requests do not authorize this. No Git commit or push.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ candidate ++ ",\"confirm\":{\"const\":true}},\"required\":[\"candidate_id\",\"confirm\"],\"additionalProperties\":false}",
    },
    .{
        .name = "workspace_recover",
        .ipc_method = "agenticfs.recover",
        .description = "On explicit request roll back an interrupted journal from workspace_status. Preserve any intervening third-party edits.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"journal_id\":{\"type\":\"string\"},\"confirm\":{\"const\":true}},\"required\":[\"journal_id\",\"confirm\"],\"additionalProperties\":false}",
    },
};
