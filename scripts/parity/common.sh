# Shared prelude for the parity gates. Source it from a gate after HERE is set:
#   HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); . "$HERE/common.sh"
# Arguments of the gate: [repo] [go-ref].
#   repo    Zig checkout to check. Default: the git toplevel that holds this script.
#   go-ref  Commit of the Go reference tree. Default: GO_REF below (origin/main at the PR 18 audit).
# Environment:
#   OUT     Directory for the result files. Default: a new temporary directory, named on stderr.
#   AWK     awk to use. Default: gawk when present, else awk.
# Exit codes of every gate: 0 parity holds, 1 parity gap, 2 extraction error.
set -eEuo pipefail
export LC_ALL=C
trap 'echo "parity: $(basename "$0"): $(basename "${BASH_SOURCE[0]}"):$LINENO: command failed" >&2; exit 2' ERR
GO_REF=adcd38fc72cb7720bdea75beff7ed9f6f4620c76
REPO=${1:-$(git -C "$HERE" rev-parse --show-toplevel)}
REF=${2:-$GO_REF}
AWK=${AWK:-$(command -v gawk || command -v awk)}
if [ -z "${OUT:-}" ]; then
  OUT=$(mktemp -d -t kephal-parity.XXXXXX)
  echo "parity: OUT=$OUT" >&2
fi
export OUT AWK
mkdir -p "$OUT"
TMP=$(mktemp -d -t kephal-parity-tmp.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

# go_tree DIR: extract DIR of the Go reference into $TMP.
go_tree() { git -C "$REPO" archive "$REF" "$1" | tar -x -C "$TMP"; }

# allow_apply GATE FILE [NKEY] [JOIN]
# Remove the allowlisted rows from FILE (tab-separated) and move them to FILE.allowed.
# The key of a row is its first NKEY fields (default 1), joined by JOIN (default "."); empty fields are skipped.
# allow/GATE.tsv holds one "name<TAB>reason" per line; blank lines and "#" lines are ignored.
# A malformed line is an extraction error. An entry that matches no row is reported on stderr.
allow_apply() {
  local gate=$1 in=$2 n=${3:-1} j=${4:-.} list="$HERE/allow/$1.tsv"
  [ -f "$list" ] || { echo "parity: missing allowlist $list" >&2; exit 2; }
  : > "$in.allowed"
  "$AWK" -F'\t' -v gate="$gate" -v n="$n" -v j="$j" -v allowed="$in.allowed" '
    FILENAME == ARGV[1] {
      if ($0 ~ /^[ \t]*(#|$)/) next
      if (NF < 2 || $1 == "" || $2 == "") { printf "parity: %s:%d: want name<TAB>reason\n", FILENAME, FNR > "/dev/stderr"; bad = 1; next }
      want[$1]; next
    }
    { k = $1; for (i = 2; i <= n; i++) if ($i != "") k = k j $i
      if (k in want) { print > allowed; used[k] } else print }
    END {
      for (k in want) if (!(k in used)) printf "parity: %s: allowlist entry matches nothing: %s\n", gate, k > "/dev/stderr"
      exit bad
    }' "$list" "$in" > "$in.kept"
  mv "$in.kept" "$in"
}

# count FILE: number of lines in FILE.
count() { wc -l < "$1" | tr -d ' '; }

# zig_files DIR: the .zig files directly in $REPO/daemon/src/DIR, sorted; none when DIR is missing.
# Domain registries live in daemon/src/{core/rpc,cli,mcp/tools}; every gate that reads a
# hub file (actor.zig, router.zig, main.zig, bridge.zig) also reads its domain files.
zig_files() { find "$REPO/daemon/src/$1" -maxdepth 1 -name '*.zig' 2>/dev/null | sort || true; }

# gate_exit N: exit 1 when N > 0, else exit 0.
gate_exit() { [ "$1" -gt 0 ] && exit 1; exit 0; }
