#!/usr/bin/env bash
# Cross-compile test executables and run them through Zig's Wine integration.
set -euo pipefail
args=(-Dtarget=x86_64-windows-gnu -fwine --test-timeout 120s --summary all)
if [[ "$TEST_CORE" == true ]]; then
  (cd shared && zig build test test-h3 "${args[@]}")
  for module in zig-tailnet installer browser-engine daemon; do
    (cd "$module" && zig build test "${args[@]}")
  done
fi
if [[ "$TEST_GUI" == true ]]; then
  ghostty="$(sh scripts/fetch-ghostty-vt.sh --platform windows-amd64)"
  KEPHAL_GHOSTTY_VT_LIB="$(winepath -w "$ghostty")"
  export KEPHAL_GHOSTTY_VT_LIB
  # CPU-only tests do not link the GUI text libraries.
  (cd gui && ZUI_FREETYPE=unused zig build test-core test-rich test-app "${args[@]}")
fi
