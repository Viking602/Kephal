#!/usr/bin/env bash
set -euo pipefail

# Cross-compile and package the single-file Windows amd64 installer
# (dist/Kephal-Setup-windows-amd64.exe) directly from Linux (e.g. GitHub Actions
# ubuntu-latest) using pure-Go cross-compilation + mingw-w64 windres.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEV_MODE=0
SKIP_BROWSER_BUNDLE="${KEPHAL_SKIP_BROWSER_BUNDLE:-0}"
KEEP_ZIP=0
APP_VERSION="${KEPHAL_VERSION:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev)
      DEV_MODE=1
      shift
      ;;
    --skip-browser-bundle)
      SKIP_BROWSER_BUNDLE=1
      shift
      ;;
    --keep-zip)
      KEEP_ZIP=1
      shift
      ;;
    --version)
      APP_VERSION="${2:-}"
      if [[ -z "$APP_VERSION" ]]; then
        echo "error: --version requires a semantic version" >&2
        exit 1
      fi
      shift 2
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: scripts/package-windows-linux.sh [options]

Cross-compile and package Kephal-Setup-windows-amd64.exe on Linux.

Options:
  --version <ver>        Semantic version (defaults to $KEPHAL_VERSION, git tag, or 0.1.0)
  --dev                  Build isolated Kephal Dev edition
  --skip-browser-bundle  Skip bundling Spotify CEF 158 runtime
  --keep-zip             Also produce a portable .zip archive alongside the Setup .exe
USAGE
      exit 0
      ;;
    *)
      echo "error: unexpected argument: $1" >&2
      exit 1
      ;;
  esac
done

WINDRES_BIN=""
for cand in x86_64-w64-mingw32-windres windres; do
  if command -v "$cand" >/dev/null 2>&1; then
    WINDRES_BIN="$(command -v "$cand")"
    break
  fi
done
if [[ -z "$WINDRES_BIN" ]]; then
  echo "error: x86_64-w64-mingw32-windres (or windres) not found on PATH; install binutils-mingw-w64-x86-64" >&2
  exit 1
fi

if [[ "$DEV_MODE" -eq 1 ]]; then
  STAGE_NAME="kephal-dev-windows-amd64"
  EXE_NAME="kephal-dev.exe"
  SETUP_NAME="Kephal-Dev-Setup-windows-amd64.exe"
  BUILD_TAGS="dev"
  INST_TAGS="dev"
else
  STAGE_NAME="kephal-windows-amd64"
  EXE_NAME="kephal.exe"
  SETUP_NAME="Kephal-Setup-windows-amd64.exe"
  BUILD_TAGS="mygo_noinspector"
  INST_TAGS=""
fi

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
APP_VERSION="${APP_VERSION#v}"
APP_VERSION="${APP_VERSION#V}"
APP_VERSION="${APP_VERSION:-0.1.0}"
GIT_COMMIT="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || true)"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Parse numeric 4-part Win32 FILEVERSION/PRODUCTVERSION from SemVer.
WIN_VER_DOT="0.1.0.0"
WIN_VER_COMMA="0,1,0,0"
if [[ "$APP_VERSION" =~ ^([0-9]+)\.([0-9]+)(\.([0-9]+))?(\.([0-9]+))? ]]; then
  V_MAJ="${BASH_REMATCH[1]}"
  V_MIN="${BASH_REMATCH[2]}"
  V_PAT="${BASH_REMATCH[4]:-0}"
  V_BLD="${BASH_REMATCH[6]:-0}"
  WIN_VER_DOT="${V_MAJ}.${V_MIN}.${V_PAT}.${V_BLD}"
  WIN_VER_COMMA="${V_MAJ},${V_MIN},${V_PAT},${V_BLD}"
fi
RC_PROD_VER="${APP_VERSION//\"/}"
RC_PROD_VER="${RC_PROD_VER//\\/}"

DIST_DIR="$ROOT/dist"
mkdir -p "$DIST_DIR"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kephal-win-cross.XXXXXX")"
APP_SYSO="$ROOT/cmd/kephal/resource_windows_amd64.syso"
INST_SYSO="$ROOT/cmd/kephal-installer/resource_windows_amd64.syso"
APP_SYSO_BACKUP="$WORK_DIR/app-orig.syso"
HAD_APP_SYSO=0
if [[ -f "$APP_SYSO" ]]; then
  cp -f "$APP_SYSO" "$APP_SYSO_BACKUP"
  HAD_APP_SYSO=1
fi

cleanup() {
  rm -f "$INST_SYSO"
  if [[ "$HAD_APP_SYSO" -eq 1 && -f "$APP_SYSO_BACKUP" ]]; then
    cp -f "$APP_SYSO_BACKUP" "$APP_SYSO"
  else
    rm -f "$APP_SYSO"
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

STAGE_DIR="$WORK_DIR/$STAGE_NAME"
LICENSES_DIR="$STAGE_DIR/licenses"
DOCS_DIR="$STAGE_DIR/docs"
mkdir -p "$STAGE_DIR" "$LICENSES_DIR" "$DOCS_DIR"

# 1. Convert assets/brand/kephal.ico small PNG frames (<=64px) to uncompressed
#    32-bit BGRA DIB BMPs so Explorer / Task Manager render crisp icons on all
#    Windows versions (identical to scripts/gen-windows-rsrc.ps1).
ICO_SRC="$ROOT/assets/brand/kephal.ico"
if [[ ! -f "$ICO_SRC" ]]; then
  echo "error: missing Windows icon: $ICO_SRC" >&2
  exit 1
fi
WIN32_ICO="$WORK_DIR/kephal-win32.ico"

cat > "$WORK_DIR/ico2win32.go" <<'GOCODE'
package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"image/png"
	"os"
)

type icoFrame struct {
	w, h byte
	data []byte
}

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: ico2win32 <src.ico> <dst.ico>")
		os.Exit(2)
	}
	raw, err := os.ReadFile(os.Args[1])
	if err != nil {
		panic(err)
	}
	count := int(binary.LittleEndian.Uint16(raw[4:6]))
	frames := make([]icoFrame, 0, count)
	for i := 0; i < count; i++ {
		off := 6 + i*16
		w, h := raw[off], raw[off+1]
		size := int(binary.LittleEndian.Uint32(raw[off+8 : off+12]))
		imgOff := int(binary.LittleEndian.Uint32(raw[off+12 : off+16]))
		chunk := raw[imgOff : imgOff+size]
		pw, ph := int(w), int(h)
		if pw == 0 {
			pw = 256
		}
		if ph == 0 {
			ph = 256
		}
		isPNG := len(chunk) >= 4 && chunk[0] == 0x89 && chunk[1] == 0x50 && chunk[2] == 0x4E && chunk[3] == 0x47
		if isPNG && pw <= 64 && ph <= 64 {
			img, err := png.Decode(bytes.NewReader(chunk))
			if err != nil {
				panic(err)
			}
			b := img.Bounds()
			bw, bh := b.Dx(), b.Dy()
			xorBytes := bw * bh * 4
			andStride := ((bw + 31) / 32) * 4
			andBytes := andStride * bh
			dib := make([]byte, 40+xorBytes+andBytes)
			binary.LittleEndian.PutUint32(dib[0:4], 40)
			binary.LittleEndian.PutUint32(dib[4:8], uint32(bw))
			binary.LittleEndian.PutUint32(dib[8:12], uint32(bh*2))
			binary.LittleEndian.PutUint16(dib[12:14], 1)
			binary.LittleEndian.PutUint16(dib[14:16], 32)
			binary.LittleEndian.PutUint32(dib[16:20], 0)
			binary.LittleEndian.PutUint32(dib[20:24], uint32(xorBytes+andBytes))
			andBase := 40 + xorBytes
			for y := 0; y < bh; y++ {
				srcY := b.Min.Y + (bh - 1 - y)
				rowOff := 40 + y*bw*4
				maskRowOff := andBase + y*andStride
				for x := 0; x < bw; x++ {
					r16, g16, b16, a16 := img.At(b.Min.X+x, srcY).RGBA()
					a := uint8(a16 >> 8)
					var r, g, bl uint8
					if a > 0 {
						// Un-premultiply RGBA16 to straight 8-bit BGRA for Win32 DIB.
						r = uint8((r16 * 0xffff / a16) >> 8)
						g = uint8((g16 * 0xffff / a16) >> 8)
						bl = uint8((b16 * 0xffff / a16) >> 8)
					}
					p := rowOff + x*4
					dib[p] = bl
					dib[p+1] = g
					dib[p+2] = r
					dib[p+3] = a
					if a == 0 {
						dib[maskRowOff+(x>>3)] |= byte(0x80 >> (x & 7))
					}
				}
			}
			frames = append(frames, icoFrame{w: w, h: h, data: dib})
		} else {
			frames = append(frames, icoFrame{w: w, h: h, data: chunk})
		}
	}
	var out bytes.Buffer
	_ = binary.Write(&out, binary.LittleEndian, uint16(0))
	_ = binary.Write(&out, binary.LittleEndian, uint16(1))
	_ = binary.Write(&out, binary.LittleEndian, uint16(len(frames)))
	dataOff := uint32(6 + 16*len(frames))
	for _, f := range frames {
		out.WriteByte(f.w)
		out.WriteByte(f.h)
		out.WriteByte(0)
		out.WriteByte(0)
		_ = binary.Write(&out, binary.LittleEndian, uint16(1))
		_ = binary.Write(&out, binary.LittleEndian, uint16(32))
		_ = binary.Write(&out, binary.LittleEndian, uint32(len(f.data)))
		_ = binary.Write(&out, binary.LittleEndian, dataOff)
		dataOff += uint32(len(f.data))
	}
	for _, f := range frames {
		out.Write(f.data)
	}
	if err := os.WriteFile(os.Args[2], out.Bytes(), 0o644); err != nil {
		panic(err)
	}
}
GOCODE

(cd "$WORK_DIR" && GOTOOLCHAIN=auto go run ico2win32.go "$ICO_SRC" "$WIN32_ICO")

gen_win_syso() {
  local is_setup="$1"
  local out_path="$2"
  local file_desc prod_name orig_name int_name asm_name
  if [[ "$is_setup" -eq 1 ]]; then
    if [[ "$DEV_MODE" -eq 1 ]]; then
      file_desc="Kephal Dev Setup"
      prod_name="Kephal Dev"
      orig_name="Kephal-Dev-Setup-windows-amd64.exe"
      int_name="kephal-dev-setup"
      asm_name="Kephal.Setup.Dev"
    else
      file_desc="Kephal Setup"
      prod_name="Kephal"
      orig_name="Kephal-Setup-windows-amd64.exe"
      int_name="kephal-setup"
      asm_name="Kephal.Setup"
    fi
  elif [[ "$DEV_MODE" -eq 1 ]]; then
    file_desc="Kephal Dev"
    prod_name="Kephal Dev"
    orig_name="kephal-dev.exe"
    int_name="kephal-dev"
    asm_name="Kephal.Desktop.Dev"
  else
    file_desc="Kephal"
    prod_name="Kephal"
    orig_name="kephal.exe"
    int_name="kephal"
    asm_name="Kephal.Desktop"
  fi

  local manifest="$WORK_DIR/${int_name}.manifest"
  local rc="$WORK_DIR/${int_name}.rc"
  cat > "$manifest" <<MANIFEST
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity type="win32" name="${asm_name}" version="${WIN_VER_DOT}"/>
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security>
      <requestedPrivileges>
        <requestedExecutionLevel level="asInvoker" uiAccess="false"/>
      </requestedPrivileges>
    </security>
  </trustInfo>
  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">
    <application>
      <supportedOS Id="{e2011457-1546-43c5-a5fe-008deee3d3f0}"/>
      <supportedOS Id="{35138b9a-5d96-4fbd-8e2d-a2440225f93a}"/>
      <supportedOS Id="{4a2f28e3-53b9-4441-ba9c-d69d4a4a6e38}"/>
      <supportedOS Id="{1f676c76-80e1-4239-95bb-83d0f6d0da78}"/>
      <supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"/>
    </application>
  </compatibility>
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2, PerMonitor</dpiAwareness>
    </windowsSettings>
  </application>
  <dependency>
    <dependentAssembly>
      <assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/>
    </dependentAssembly>
  </dependency>
</assembly>
MANIFEST

  cat > "$rc" <<RCFILE
1 ICON "${WIN32_ICO}"
1 24 "${manifest}"

1 VERSIONINFO
FILEVERSION     ${WIN_VER_COMMA}
PRODUCTVERSION  ${WIN_VER_COMMA}
FILEFLAGSMASK   0x3fL
FILEFLAGS       0x0L
FILEOS          0x40004L
FILETYPE        0x1L
FILESUBTYPE     0x0L
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904B0"
        BEGIN
            VALUE "CompanyName",      "Kephal\0"
            VALUE "FileDescription",  "${file_desc}\0"
            VALUE "FileVersion",      "${WIN_VER_DOT}\0"
            VALUE "InternalName",     "${int_name}\0"
            VALUE "OriginalFilename", "${orig_name}\0"
            VALUE "ProductName",      "${prod_name}\0"
            VALUE "ProductVersion",   "${RC_PROD_VER}\0"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
RCFILE

  if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    "$WINDRES_BIN" -F pe-x86-64 -O coff -i "$rc" -o "$out_path"
  else
    "$WINDRES_BIN" --preprocessor=cpp -F pe-x86-64 -O coff -i "$rc" -o "$out_path"
  fi
}

# 2. Generate PE resource and cross-compile kephal.exe (pure Go, windows/amd64).
echo "Generating Windows PE resources and cross-compiling ${EXE_NAME} (${APP_VERSION})..."
gen_win_syso 0 "$APP_SYSO"
LD_FLAGS="-H windowsgui -X kephal/internal/buildinfo.version=${APP_VERSION} -X kephal/internal/buildinfo.gitCommit=${GIT_COMMIT} -X kephal/internal/buildinfo.buildDate=${BUILD_DATE}"
(
  cd "$ROOT"
  CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=windows GOARCH=amd64 \
    go build -trimpath -tags "$BUILD_TAGS" -ldflags="$LD_FLAGS" -o "$STAGE_DIR/$EXE_NAME" ./cmd/kephal
)

# 3. Bundle Spotify CEF 158 Windows 64-bit browser engine beside kephal.exe.
if [[ "$SKIP_BROWSER_BUNDLE" != "1" ]]; then
  CEF_FULL_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
  CHROMIUM_BUILD="158.0.8127.89"
  CEF_PLATFORM="windows64"
  CEF_SHA1="2abb78fcd3b07ea0fb2014e3867a0902f19f1731"
  ENGINE_REV="$(sed -n 's/^const EngineRevision = \([0-9]*\)/\1/p' "$ROOT/internal/browser/protocol.go")"
  ENGINE_VER="${CHROMIUM_BUILD}.${ENGINE_REV:-1}"

  CEF_CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/kephal/cef"
  CEF_UNPACK_CACHE="$CEF_CACHE_ROOT/${CHROMIUM_BUILD}/cef_windows_x86_64"
  CEF_SRC_DIR=""

  for cand in \
    "$ROOT/sidecar/browser-engine/.cef-cache/${CHROMIUM_BUILD}/cef_windows_x86_64" \
    "$CEF_UNPACK_CACHE"; do
    if [[ -f "$cand/libcef.dll" && -f "$cand/resources.pak" && -d "$cand/locales" ]]; then
      CEF_SRC_DIR="$cand"
      echo "Reusing cached Windows CEF 158 runtime from $CEF_SRC_DIR"
      break
    fi
  done

  if [[ -z "$CEF_SRC_DIR" ]]; then
    mkdir -p "$CEF_CACHE_ROOT"
    ARCHIVE_NAME="cef_binary_${CEF_FULL_VERSION}_${CEF_PLATFORM}_minimal.tar.bz2"
    URL_NAME="${ARCHIVE_NAME//+/%2B}"
    ARCHIVE_PATH="$CEF_CACHE_ROOT/$ARCHIVE_NAME"
    if [[ ! -f "$ARCHIVE_PATH" ]]; then
      echo "Downloading Spotify CEF ${CEF_FULL_VERSION} (${CEF_PLATFORM})..."
      curl -fsSL --retry 3 --retry-delay 2 -o "${ARCHIVE_PATH}.part" "https://cef-builds.spotifycdn.com/${URL_NAME}"
      mv -f "${ARCHIVE_PATH}.part" "$ARCHIVE_PATH"
    fi
    GOT_SHA1="$(sha1sum "$ARCHIVE_PATH" | awk '{print tolower($1)}')"
    if [[ "$GOT_SHA1" != "$CEF_SHA1" ]]; then
      rm -f "$ARCHIVE_PATH"
      echo "error: ${ARCHIVE_NAME} SHA-1 mismatch: got ${GOT_SHA1}, expected ${CEF_SHA1}" >&2
      exit 1
    fi
    TMP_UNPACK="$WORK_DIR/cef-unpack"
    mkdir -p "$TMP_UNPACK"
    echo "Extracting ${ARCHIVE_NAME}..."
    tar -xjf "$ARCHIVE_PATH" -C "$TMP_UNPACK"
    EXTRACTED_ROOT="$TMP_UNPACK/${ARCHIVE_NAME%.tar.bz2}"
    rm -rf "$CEF_UNPACK_CACHE"
    mkdir -p "$CEF_UNPACK_CACHE"
    cp -a "$EXTRACTED_ROOT/Release/." "$CEF_UNPACK_CACHE/"
    cp -a "$EXTRACTED_ROOT/Resources/." "$CEF_UNPACK_CACHE/"
    for doc in CREDITS.html LICENSE.txt; do
      if [[ -f "$EXTRACTED_ROOT/$doc" ]]; then
        cp -f "$EXTRACTED_ROOT/$doc" "$CEF_UNPACK_CACHE/"
      fi
    done
    rm -rf "$TMP_UNPACK" "$ARCHIVE_PATH"
    CEF_SRC_DIR="$CEF_UNPACK_CACHE"
  fi

  BUNDLE_DIR="$STAGE_DIR/Kephal Browser Engine"
  mkdir -p "$BUNDLE_DIR/locales"
  for f in \
    libcef.dll chrome_elf.dll d3dcompiler_47.dll dxcompiler.dll \
    vk_swiftshader.dll vk_swiftshader_icd.json vulkan-1.dll \
    v8_context_snapshot.bin icudtl.dat resources.pak \
    chrome_100_percent.pak chrome_200_percent.pak \
    CREDITS.html LICENSE.txt; do
    if [[ -f "$CEF_SRC_DIR/$f" ]]; then
      cp -f "$CEF_SRC_DIR/$f" "$BUNDLE_DIR/$f"
    fi
  done
  cp -a "$CEF_SRC_DIR/locales/." "$BUNDLE_DIR/locales/"
  cat > "$BUNDLE_DIR/engine.json" <<ENGJSON
{
  "version": "${ENGINE_VER}",
  "cef_version": "${CEF_FULL_VERSION}",
  "cef_rel": "."
}
ENGJSON
fi

# 4. Collect Go dependency licenses and docs into the install payload.
DEPS_TXT="$STAGE_DIR/dependencies.txt"
: > "$DEPS_TXT"
(
  cd "$ROOT"
  CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=windows GOARCH=amd64 \
    go list -tags "$BUILD_TAGS" -deps -f '{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}' ./cmd/kephal \
    | awk 'NF' | sort -u
) | while IFS='|' read -r mod ver dir; do
  [[ -n "$ver" && -d "$dir" ]] || continue
  safe_name="$(printf '%s' "$mod" | sed 's/[^a-zA-Z0-9.-]/_/g')"
  shopt -s nullglob nocasematch
  for lic in "$dir"/*; do
    [[ -f "$lic" ]] || continue
    base="$(basename "$lic")"
    if [[ "$base" =~ ^(licen[cs]e|copying|notice|patents)([._-].*)?$ ]]; then
      cp -f "$lic" "$LICENSES_DIR/${safe_name}-${base}"
    fi
  done
  shopt -u nullglob nocasematch
  echo "$mod $ver" >> "$DEPS_TXT"
done
GO_ROOT="$(cd "$ROOT" && GOTOOLCHAIN=auto go env GOROOT)"
if [[ -f "$GO_ROOT/LICENSE" ]]; then
  cp -f "$GO_ROOT/LICENSE" "$LICENSES_DIR/go-LICENSE"
fi
cp -f "$ROOT/LICENSE" "$STAGE_DIR/LICENSE"
cp -f "$ROOT/README.md" "$STAGE_DIR/README.md"
if [[ -f "$ROOT/docs/acceptance.md" ]]; then
  cp -f "$ROOT/docs/acceptance.md" "$DOCS_DIR/acceptance.md"
fi

# 5. Build Windows installer GUI stub (GOOS=windows) + native host packer CLI,
#    then pack all staged files into one standalone Setup executable.
echo "Building Windows setup stub and packing ${SETUP_NAME}..."
gen_win_syso 1 "$INST_SYSO"
STUB_GUI="$WORK_DIR/kephal-installer-gui.exe"
PACKER_CLI="$WORK_DIR/kephal-packer"
(
  cd "$ROOT"
  if [[ -n "$INST_TAGS" ]]; then
    CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=windows GOARCH=amd64 \
      go build -trimpath -tags "$INST_TAGS" -ldflags="-s -w -H windowsgui" -o "$STUB_GUI" ./cmd/kephal-installer
    CGO_ENABLED=0 GOTOOLCHAIN=auto \
      go build -trimpath -tags "$INST_TAGS" -ldflags="-s -w" -o "$PACKER_CLI" ./cmd/kephal-installer
  else
    CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=windows GOARCH=amd64 \
      go build -trimpath -ldflags="-s -w -H windowsgui" -o "$STUB_GUI" ./cmd/kephal-installer
    CGO_ENABLED=0 GOTOOLCHAIN=auto \
      go build -trimpath -ldflags="-s -w" -o "$PACKER_CLI" ./cmd/kephal-installer
  fi
)

SETUP_OUT="$DIST_DIR/$SETUP_NAME"
"$PACKER_CLI" -pack -stub "$STUB_GUI" -src "$STAGE_DIR" -out "$SETUP_OUT"

if [[ "$KEEP_ZIP" -eq 1 ]]; then
  if command -v zip >/dev/null 2>&1; then
    (cd "$WORK_DIR" && zip -qr "$DIST_DIR/${STAGE_NAME}.zip" "$STAGE_NAME")
  else
    echo "warning: zip not found; skipping --keep-zip" >&2
  fi
fi

ls -lh "$SETUP_OUT"
