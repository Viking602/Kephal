#!/usr/bin/env bash
# Use a fresh Windows environment on the Linux x64 runner for every job.
set -euo pipefail
sudo apt-get update
sudo apt-get install -y --no-install-recommends wine wine64 xvfb xauth zstd bzip2
export WINEPREFIX="$RUNNER_TEMP/kephal-wine" WINEDEBUG=-all WINEDLLOVERRIDES=mscoree,mshtml=
xvfb-run -a wineboot --init
{
  echo "WINEPREFIX=$WINEPREFIX"
  echo "WINEDEBUG=$WINEDEBUG"
  echo "WINEDLLOVERRIDES=$WINEDLLOVERRIDES"
} >> "$GITHUB_ENV"
