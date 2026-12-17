#!/bin/bash
# Embedded in the daemon. Prepare only, never touch the live bundle or stop
# existing sessions. The caller owns this private directory and the swap.
set -euo pipefail
exec 2>&1
cd "$1"
version="${CUA_DRIVER_RS_VERSION:-}"
curl_opts=(--disable --proto '=https' --proto-redir '=https' --fail --location --connect-timeout 15 --speed-limit 1024 --speed-time 45 --retry 2)
if [[ -z "$version" ]]; then
    echo 'Checking the published cua-driver version...'
    version=$(/usr/bin/curl "${curl_opts[@]}" -sS https://raw.githubusercontent.com/trycua/cua/main/.github/release-state/cua-driver-rs-published-version)
fi
version=${version#v}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || { echo 'Invalid driver version.'; exit 1; }
tag="cua-driver-rs-v$version"
base="${CUA_DRIVER_RS_DOWNLOAD_BASE_URL:-https://github.com/trycua/cua/releases/download}"
release="${base%/}/$tag"
folder="cua-driver-rs-$version-darwin-universal"
asset="$folder.tar.gz"
echo "Downloading cua-driver $version..."
/usr/bin/curl "${curl_opts[@]}" --progress-bar -o "$asset" "$release/$asset"
echo 'Verifying download...'
/usr/bin/curl "${curl_opts[@]}" -sS -o sums "$release/SHA256SUMS"
expected=$(/usr/bin/awk -v asset="$asset" '$2 == asset || $2 == "*" asset {print $1; exit}' sums)
[[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || { echo 'Missing SHA-256 checksum.'; exit 1; }
printf '%s  %s\n' "$expected" "$asset" | /usr/bin/shasum -a 256 -c -
/usr/bin/curl "${curl_opts[@]}" -sS -o bundle.json "$release/$asset.sigstore.json"
[[ -s bundle.json ]] || { echo 'Missing Sigstore bundle.'; exit 1; }
if command -v cosign >/dev/null 2>&1; then
    cosign verify-blob --bundle bundle.json \
        --certificate-identity "https://github.com/trycua/cua/.github/workflows/cd-rust-cua-driver.yml@refs/tags/$tag" \
        --certificate-oidc-issuer https://token.actions.githubusercontent.com "$asset"
elif [[ "${CUA_DRIVER_RS_REQUIRE_SIGNATURE:-0}" == 1 ]]; then
    echo 'cosign is required but unavailable.'
    exit 1
else
    echo 'cosign unavailable. Checking Apple code signature and publisher after SHA-256.'
fi
echo 'Checking CuaDriver.app...'
/usr/bin/tar -xzf "$asset" "$folder/CuaDriver.app"
[[ -d "$folder/CuaDriver.app" && ! -L "$folder" && ! -L "$folder/CuaDriver.app" ]]
/bin/mv "$folder/CuaDriver.app" CuaDriver.app
printf '%s' "$version" >version
