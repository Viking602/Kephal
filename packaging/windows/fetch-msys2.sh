#!/usr/bin/env bash
# Extract the same MinGW64 import libraries and runtime DLLs used on Windows.
set -euo pipefail
lock="$(dirname "$0")/msys2.lock"
root="${1:?expected a destination directory}"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/kephal/msys2"
mkdir -p "$root" "$cache"
while read -r sha name; do
  [[ "$sha" == \#* || -z "$sha" ]] && continue
  file="$cache/$name"
  if [[ ! -f "$file" ]] || ! echo "$sha  $file" | sha256sum -c - >/dev/null; then
    curl --fail --silent --show-error --location --retry 3 \
      "https://repo.msys2.org/mingw/mingw64/$name" -o "$file.part"
    echo "$sha  $file.part" | sha256sum -c -
    mv "$file.part" "$file"
  fi
  tar -xf "$file" -C "$root" mingw64
done < "$lock"
cd "$root/mingw64"
if [[ ! -f bin/libfreetype.dll ]]; then
  cp bin/libfreetype-6.dll bin/libfreetype.dll
fi
test -s lib/libfreetype.dll.a
test -s lib/libharfbuzz.dll.a
