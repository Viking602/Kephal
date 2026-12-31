#!/usr/bin/env bash
# Linux x64, Zig from .zigversion, PowerShell Core and a 64-bit Wine prefix.
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export LOCALAPPDATA="${XDG_CACHE_HOME:-$HOME/.cache}" USERPROFILE="$HOME"
export KEPHAL_DLL_PROBE="$work/verify-dlls.exe"
zig build-exe packaging/windows/verify-dlls.zig -target x86_64-windows-gnu -O ReleaseSmall -femit-bin="$KEPHAL_DLL_PROBE"
bash packaging/windows/fetch-msys2.sh "$work"
export KEPHAL_FREETYPE_PREFIX="$work/mingw64" KEPHAL_HARFBUZZ_PREFIX="$work/mingw64"
pwsh -NoProfile -File packaging/windows/package-windows.ps1

# Exercise the actual self-extracting Windows executable, then verify the
# installed DLLs independently of the build prefix.
setup=dist/Kephal-Setup-windows-amd64.exe
test -s "$setup"
out="$work/extracted"
mkdir -p "$out"
wine "$setup" -extract-only -dir "$(winepath -w "$out")"
for file in kephal.exe kephal-gui.exe ghostty-vt.dll \
  'Kephal Browser Engine/kephal-browser-engine.exe' 'Kephal Browser Engine/libcef.dll'; do
  test -s "$out/$file" || { echo "Missing Windows payload: $file" >&2; exit 1; }
done
pwsh -NoProfile -File packaging/windows/pe-deps.ps1 -VerifyFile "$setup" -VerifyDirectory "$out" -VerifyLoad
sha256sum "$setup"
