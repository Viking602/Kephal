#!/usr/bin/env bash
# PRs share the ARM runner with release packaging. Main and manual CI use the same tests.
set -euo pipefail
test "$(uname -m)" = arm64

if [[ "${TEST_CORE:-true}" == true ]]; then
  (cd shared && zig build test test-h3 --test-timeout 120s --summary all)
  for module in zig-tailnet installer browser-engine; do
    (cd "$module" && zig build test --test-timeout 120s --summary all)
  done
  (cd daemon && zig build test -Dlive-tests=true --summary all)
fi

if [[ "${TEST_GUI:-true}" == true ]]; then
  KEPHAL_GHOSTTY_VT_LIB="$(sh scripts/fetch-ghostty-vt.sh)"
  export KEPHAL_GHOSTTY_VT_LIB
  (cd gui && zig build test-core test-rich test-notes test-app test-platform --test-timeout 120s --summary all)
fi
