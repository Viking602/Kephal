#!/usr/bin/env bash
# Run every parity gate against one OUT directory and print one summary line per gate.
# Usage: bash scripts/parity/run-all.sh [repo] [go-ref]. Exit 0 only when every gate passes.
# Line prefix: PASS (exit 0), FAIL (parity gap, exit 1), ERROR (extraction error, any other exit).
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
trap 'rm -rf "$TMP"' EXIT
trap - ERR
rc=0
for g in rpc-diff rpc-stubs gui-rpc-calls cli-diff tools-diff schema-diff runtime-matrix; do
  s=0; line=$(bash "$HERE/$g.sh" "$REPO" "$REF") || s=$?
  case $s in 0) st=PASS;; 1) st=FAIL; rc=1;; *) st=ERROR; rc=1;; esac
  printf '%-5s %-14s %s\n' "$st" "$g" "$line"
done
echo "out: $OUT"
exit "$rc"
