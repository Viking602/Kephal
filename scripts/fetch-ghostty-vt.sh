#!/bin/sh
# Downloads the pinned libghostty-vt build (scripts/ghostty-vt.pin) for one
# platform, checks its SHA-256 and prints the path of the file.
# The file goes to bin/ghostty-vt/<platform>-<sha256 prefix>/. A file that is
# already there with the pinned SHA-256 is used again without a download.
#
# Usage: fetch-ghostty-vt.sh [--platform <platform>]
# <platform> is a first column of scripts/ghostty-vt.pin, e.g. linux-amd64.
# Without --platform: KEPHAL_ZIG_TARGET when set, else this host.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
pin="$root/scripts/ghostty-vt.pin"

platform=""
if [ "$#" -eq 2 ] && [ "$1" = "--platform" ]; then
    platform=$2
elif [ "$#" -ne 0 ]; then
    echo "Usage: $0 [--platform <platform>]" >&2
    exit 2
fi

if [ -z "$platform" ]; then
    if [ -n "${KEPHAL_ZIG_TARGET:-}" ]; then
        arch=${KEPHAL_ZIG_TARGET%%-*}
        case "$KEPHAL_ZIG_TARGET" in
            *-linux*) os=linux ;;
            *-macos*) os=darwin ;;
            *-windows*) os=windows ;;
            *) os="" ;;
        esac
    else
        arch=$(uname -m)
        case "$(uname -s)" in
            Linux) os=linux ;;
            Darwin) os=darwin ;;
            MINGW* | MSYS* | CYGWIN*) os=windows ;;
            *) os="" ;;
        esac
    fi
    case "$arch" in
        x86_64 | amd64) arch=amd64 ;;
        aarch64 | arm64) arch=arm64 ;;
        *) arch="" ;;
    esac
    if [ -z "$os" ] || [ -z "$arch" ]; then
        echo "fetch-ghostty-vt: no libghostty-vt build for this system; use --platform" >&2
        exit 1
    fi
    platform="$os-$arch"
fi

entry=$(awk -v p="$platform" '$1 == p && NF == 4 { print $2, $3, $4; exit }' "$pin")
if [ -z "$entry" ]; then
    echo "fetch-ghostty-vt: no pin for platform $platform in $pin" >&2
    exit 1
fi
# shellcheck disable=SC2086 # split the pin entry into its three fields
set -- $entry
name=$1
sha=$2
url=$3

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    else
        shasum -a 256 "$1" | cut -d ' ' -f 1
    fi
}

dir="$root/bin/ghostty-vt/$platform-$(printf '%.12s' "$sha")"
out="$dir/$name"
if [ -f "$out" ] && [ "$(sha256 "$out")" = "$sha" ]; then
    echo "$out"
    exit 0
fi

mkdir -p "$dir"
tmp="$out.download"
if ! curl -fsSL --retry 3 -o "$tmp" "$url"; then
    rm -f "$tmp"
    echo "fetch-ghostty-vt: download failed: $url" >&2
    exit 1
fi
got=$(sha256 "$tmp")
if [ "$got" != "$sha" ]; then
    rm -f "$tmp"
    echo "fetch-ghostty-vt: SHA-256 mismatch for $url: expected $sha, got $got" >&2
    exit 1
fi
chmod 0755 "$tmp"
mv -f "$tmp" "$out"
echo "$out"
