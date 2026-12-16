# Historical Migration Parity Gates

These archival audit scripts compare the historical Go reference commit (`adcd38fc72cb7720bdea75beff7ed9f6f4620c76`) against the current pure-Zig repository.
They read the repository only and write reports to `OUT`, or to a new temporary directory when `OUT` is not set.

Run all gates:

```sh
bash scripts/parity/run-all.sh [repo] [go-ref]
```

- `repo` is the Zig checkout. The default is the git toplevel of this script.
- `go-ref` is the commit of the Go reference. The default is `adcd38fc72cb7720bdea75beff7ed9f6f4620c76`. The repository must contain this commit.
- Each gate exits 0 when parity holds, 1 on a parity gap, and 2 on an extraction error.
- `run-all.sh` prints one line per gate and exits 0 only when every gate passes.
- Requirements: bash, git, tar, awk (gawk is used when present), sqlite3, GNU grep, coreutils.

| Gate | Compares | Failing set (file in OUT) |
|---|---|---|
| rpc-diff.sh | Go `internal/app` RPC names vs Zig `daemon/src/core/{actor,rpc/*,router}.zig` | `rpc-go-only.txt` |
| rpc-stubs.sh | shared RPC names whose Zig handler only returns a constant | `rpc-stubbed.tsv` |
| gui-rpc-calls.sh | RPC names sent by `gui/src` vs exact Zig handler names | `gui-rpc-unrouted.tsv` |
| cli-diff.sh | Go `internal/cli` modes, subcommands, flags vs Zig `daemon/src/main.zig` and `daemon/src/cli/*.zig` | `cli-go-only.txt` |
| tools-diff.sh | Go `internal/tools` MCP tools vs Zig `daemon/src/mcp/bridge.zig` and `daemon/src/mcp/tools/*.zig`, plus routed bridge methods | `tools-go-only.txt`, `tools-bridge-unrouted.txt` |
| schema-diff.sh | SQLite schema built from both migration sets | `schema-go-only.tsv` |
| runtime-matrix.sh | Go runtime adapter methods vs Zig evidence | `runtime-missing.tsv` |

## Allowlists

`allow/<gate>.tsv` holds one `name<TAB>reason` per line.
A gate removes the allowlisted names from its failing set and moves them to `<file>.allowed`.
Only the operator adds entries, for items that are removed by design.
A gate reports an entry that matches nothing on stderr.

## Limits

- The gates compare names, not behavior. `rpc-stubs.sh` finds handlers that only return a constant. It does not find other fake handlers.
- `runtime-matrix.sh` uses greps over the whole daemon for Preview, EvictThread, EvictAll, Close and ResetQuota. One hit marks the capability present for every runtime.
- `gui-rpc-calls.sh` reads call sites with a literal method name, also behind an if/else of two literals. It does not see a method name that the GUI builds at run time.
- `cli-diff.sh` maps Go parser functions to CLI modes with a fixed table in `go-cli.awk`. A new Go parser function shows up as `?<fn>` in `go-cli.tsv` until the table names it.
- Test files (`*_test.go`, `tests.zig`, `*_tests.zig`) and Zig code after the first top-level `test` block are not read.
