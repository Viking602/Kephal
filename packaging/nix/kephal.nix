{
  lib,
  stdenv,
  fetchurl,
  runCommand,
  pkg-config,
  makeWrapper,
  autoPatchelfHook,
  librsvg,
  gnutar,
  gzip,
  bzip2,
  xz,
  # Build-time and core runtime dependencies
  freetype,
  harfbuzz,
  vulkan-headers,
  # Dynamically loaded (dlopen) GUI runtime dependencies
  vulkan-loader,
  wayland,
  libxkbcommon,
  fontconfig,
  dbus,
  libjpeg_turbo,
  libwebp,
  # Desktop helper CLI utilities (clipboard, URL opening, notifications)
  wl-clipboard,
  xclip,
  xdg-utils,
  libnotify,
  # CEF 158 runtime dependencies (used when withBrowser = true)
  alsa-lib,
  at-spi2-core,
  cairo,
  cups,
  expat,
  glib,
  gtk3,
  libdrm,
  libgbm ? null,
  libGL,
  mesa,
  nspr,
  nss,
  pango,
  pciutils,
  systemd,
  xorg,
  # Package parameters
  src,
  version ? "0.2.0",
  withBrowser ? true,
}:

let
  system = stdenv.hostPlatform.system;

  zigVersion = builtins.replaceStrings [ "\r" "\n" ] [ "" "" ] (builtins.readFile ../../.zigversion);
  zigHashes = {
    x86_64-linux = "9e2fa13d06ae1b3d8b96bbd35fdb56b9bcac554d3b0dfaa82c5305ede2e09e4e";
    aarch64-linux = "af11e504c8c70c8bf03b3da2c3a4719e0d410d6e2d22b1f9ee70a6984baedb9b";
  };
  zigSrc = {
    url = "https://ziglang.org/builds/zig-${system}-${zigVersion}.tar.xz";
    sha256 = zigHashes.${system} or (throw "Unsupported Linux system for Kephal Zig: ${system}");
  };

  zig018 =
    runCommand "zig-${zigVersion}-${system}"
      {
        nativeBuildInputs = [
          gnutar
          xz
        ];
      }
      ''
        mkdir -p "$out"
        tar -xJf ${fetchurl zigSrc} --strip-components=1 -C "$out"
        mkdir -p "$out/bin"
        ln -s "$out/zig" "$out/bin/zig"
        "$out/bin/zig" version
      '';

  # Zig --system resolves packages by their build.zig.zon hashes.
  # shared/vendor/h3 is local and shares hpack with h2.
  h2Hash = "h2-0.0.0--ngLt3paAwAQ-uHQ-iI5k5VsIYc3EGztzQF-c2OBj1Z_";
  h2Tarball = fetchurl {
    url = "https://codeload.github.com/zoxy-io/h2/tar.gz/0bf1c5dae993a8cd81770606da72403395526621";
    sha256 = "7e3b1bd0494f3286361ebf2c1274863ed7fbe10a123aabb789925b124defaa8f";
  };
  hpackHash = "hpack-0.0.0-rFnmJ4OjAwA-jppLCaKRg4DQCJooEkRQNjPQhOU3RG4R";
  hpackTarball = fetchurl {
    url = "https://codeload.github.com/zoxy-io/hpack/tar.gz/2fd3820c199de0399f3b829eecc933f8b818d2dd";
    sha256 = "635879a7a09ceddf60f8a8b7a780f0fd9b6c7e600014d797f8d573f1bf8d8d73";
  };

  zuiHash = "zui-0.1.7-lz4cWqsNIQAicWmNBXhf0h4q_tfTqTtkb5pbUwnfSVqI";
  zuiTarball = fetchurl {
    url = "https://github.com/bintis/zui/releases/download/v0.1.7/zui-0.1.7.tar.gz";
    sha256 = "7bdad2f43cd82c1adab9fab3cf1279784a2f7f8b0e298d49b159de784e259000";
  };
  zuiKitHash = "zui_kit-0.1.4-qw5VpOsnMwC0M5jGWdbBoIZMaXEphCk7IDKido1I4Cdd";
  zuiKitTarball = fetchurl {
    url = "https://github.com/bintis/zui-kit/releases/download/v0.1.4/zui-kit-0.1.4.tar.gz";
    sha256 = "1ffdaf851883690d1bc41b24f9d6b916b486218db0d66eecad41f77a6e57b3e3";
  };
  translateCHash = "translate_c-3.0.0-dev.5-Q_BUWt6oBwCRoMpKmusPDPUAY9lyMykScprByh3xK_wU";
  translateCTarball = fetchurl {
    url = "https://codeberg.org/ziglang/translate-c/archive/126a4b3c96c4657cbb877ed0425c2d2190c06827.tar.gz";
    sha256 = "83d3b6b7a7badb9b0485c9fa257aaec45ad7c789fcaa9fa53db9a0466afddc10";
  };
  aroHash = "aro-0.2.0-dev-zsf.4-JSD1QsgdOgAYvUz-i2TCcRdpSrjnIaSx6q5vyDN-RQMj";
  aroTarball = fetchurl {
    url = "https://codeberg.org/ziglang/arocc/archive/d5b615daea17bc3b5cd4e1e6dc4702aabbf5aa10.tar.gz";
    sha256 = "11a91a9001b3fb1ac11adffa314676e0e975d07c479ed3aafd1a3657211d6f6c";
  };

  rcHash = "rc-2.0.0-dev.4-rMftL4KFAADVd8T9Rkg0bf-Q6VwJ2L4vyBUMscWFl2ae";
  rcTarball = fetchurl {
    url = "https://codeberg.org/ziglang/rc/archive/f71a274b4848f9dac14fe70489796bfe1c9af8a4.tar.gz";
    sha256 = "b3a70781ee244b174ef889ac78898843da8e38165c9e002784ff448bb73c85d6";
  };

  zigDeps =
    runCommand "kephal-zig-deps"
      {
        nativeBuildInputs = [
          gnutar
          gzip
        ];
      }
      ''
        mkdir -p "$out/${h2Hash}"
        tar -xzf ${h2Tarball} --strip-components=1 -C "$out/${h2Hash}"
        mkdir -p "$out/${hpackHash}"
        tar -xzf ${hpackTarball} --strip-components=1 -C "$out/${hpackHash}"
        mkdir -p "$out/${zuiHash}"
        tar -xzf ${zuiTarball} -C "$out/${zuiHash}"
        mkdir -p "$out/${zuiKitHash}"
        tar -xzf ${zuiKitTarball} -C "$out/${zuiKitHash}"
        mkdir -p "$out/${translateCHash}"
        tar -xzf ${translateCTarball} --strip-components=1 -C "$out/${translateCHash}"
        mkdir -p "$out/${rcHash}"
        tar -xzf ${rcTarball} --strip-components=1 -C "$out/${rcHash}"
        mkdir -p "$out/${aroHash}"
        tar -xzf ${aroTarball} --strip-components=1 -C "$out/${aroHash}"
      '';

  # Pinned libghostty-vt.so (scripts/ghostty-vt.pin).
  ghosttySources = {
    x86_64-linux = {
      url = "https://github.com/egoist/mygo/releases/download/libghostty-vt-befcdfd2c3a1/libghostty-vt-linux-amd64.so";
      sha256 = "9dcd8af0de67778a561f436cb673a9fb1738be8fa00849dad49606baed1e57d7";
    };
    aarch64-linux = {
      url = "https://github.com/egoist/mygo/releases/download/libghostty-vt-befcdfd2c3a1/libghostty-vt-linux-arm64.so";
      sha256 = "fb163f8f123206956751f1c4f0303b40899513b7dc171a8ab8d85ba7cd541bc0";
    };
  };
  ghosttyVt = fetchurl (
    ghosttySources.${system} or (throw "Unsupported Linux system for libghostty-vt: ${system}")
  );

  # Pinned Spotify CEF 158 minimal runtime (packaging/linux/package-linux.sh).
  cefFullVersion = "158.0.6+g23f1736+chromium-158.0.8127.89";
  chromiumBuild = "158.0.8127.89";
  cefSources = {
    x86_64-linux = {
      url = "https://cef-builds.spotifycdn.com/cef_binary_158.0.6%2Bg23f1736%2Bchromium-158.0.8127.89_linux64_minimal.tar.bz2";
      sha1 = "ec558d6b418d5e31c8ee630f53c3983128d1cbe0";
    };
    aarch64-linux = {
      url = "https://cef-builds.spotifycdn.com/cef_binary_158.0.6%2Bg23f1736%2Bchromium-158.0.8127.89_linuxarm64_minimal.tar.bz2";
      sha1 = "ba2969fecbb1cd305f5f3d532ee62e703e83c8ce";
    };
  };
  cefTarball =
    if withBrowser then
      fetchurl (cefSources.${system} or (throw "Unsupported Linux system for CEF 158: ${system}"))
    else
      null;

  filteredSrc = lib.cleanSourceWith {
    inherit src;
    filter =
      path: _type:
      let
        rel = lib.removePrefix (toString src + "/") (toString path);
        base = baseNameOf path;
      in
      !(builtins.elem base [
        ".git"
        ".zig-cache"
        "zig-pkg"
        "zig-out"
        "bin"
        "dist"
      ])
      && (
        rel == "LICENSE"
        || lib.any (prefix: rel == prefix || lib.hasPrefix (prefix + "/") rel) (
          [
            "daemon"
            "gui"
            "kits"
            "shared"
            "zig-tailnet"
            "third_party"
            "assets"
            "packaging"
          ]
          ++ lib.optional withBrowser "browser-engine"
        )
      );
  };

  guiDlopenLibs = [
    vulkan-loader
    wayland
    libxkbcommon
    fontconfig
    dbus
    libjpeg_turbo
    libwebp
  ];

  cefRuntimeLibs = [
    alsa-lib
    at-spi2-core
    cairo
    cups
    dbus
    expat
    fontconfig
    freetype
    glib
    gtk3
    libdrm
    libGL
    libxkbcommon
    nspr
    nss
    pango
    pciutils
    stdenv.cc.cc.lib
    systemd
    vulkan-loader
    wayland
    xorg.libX11
    xorg.libXcomposite
    xorg.libXcursor
    xorg.libXdamage
    xorg.libXext
    xorg.libXfixes
    xorg.libXi
    xorg.libXrandr
    xorg.libXrender
    xorg.libXScrnSaver
    xorg.libXtst
    xorg.libxcb
    xorg.libxshmfence
  ]
  ++ [ (if libgbm != null then libgbm else mesa) ];

  runtimeBinPath = lib.makeBinPath [
    wl-clipboard
    xclip
    xdg-utils
    libnotify
  ];
in
stdenv.mkDerivation {
  pname = if withBrowser then "kephal" else "kephal-lite";
  inherit version;
  src = filteredSrc;

  nativeBuildInputs = [
    zig018
    pkg-config
    makeWrapper
    autoPatchelfHook
    librsvg
  ]
  ++ lib.optionals withBrowser [
    gnutar
    bzip2
  ];

  buildInputs = [
    freetype
    harfbuzz
    vulkan-headers
    stdenv.cc.cc.lib
  ]
  ++ guiDlopenLibs
  ++ lib.optionals withBrowser cefRuntimeLibs;

  # Libraries loaded dynamically via dlopen() (not in DT_NEEDED) must be
  # added to RUNPATH on both executables (kephal-gui, kephal-browser-engine)
  # and shared libraries (libcef.so), alongside $ORIGIN for sibling libs.
  appendRunpaths =
    [ "$ORIGIN" ]
    ++ lib.splitString ":" (
      lib.makeLibraryPath (guiDlopenLibs ++ lib.optionals withBrowser cefRuntimeLibs)
    );

  dontConfigure = true;
  dontStrip = true;

  ZUI_VULKAN_INCLUDE = "${vulkan-headers}/include";

  buildPhase = ''
    runHook preBuild

    export HOME="$TMPDIR/home"
    export XDG_CACHE_HOME="$TMPDIR/xdg-cache"
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
    mkdir -p "$HOME" "$XDG_CACHE_HOME" "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"

    echo "Building kephal daemon (${version}, ${system})..."
    (
      cd daemon
      zig build -Doptimize=ReleaseFast -Dcpu=baseline "-Dversion=${version}" --system "${zigDeps}"
    )

    echo "Building kephal-gui (${version}, ${system})..."
    (
      cd gui
      zig build gui -Doptimize=ReleaseSafe -Dcpu=baseline "-Dversion=${version}" --system "${zigDeps}"
    )

    ${lib.optionalString withBrowser ''
      echo "Building kephal-browser-engine (${version}, ${system})..."
      (
        cd browser-engine
        zig build -Doptimize=ReleaseFast -Dcpu=baseline "-Dversion=${version}" --system "${zigDeps}"
      )
    ''}

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    LIBEXEC="$out/libexec/kephal"
    mkdir -p \
      "$LIBEXEC" \
      "$out/bin" \
      "$out/share/applications" \
      "$out/share/icons/hicolor/scalable/apps" \
      "$out/share/icons/hicolor/256x256/apps" \
      "$out/share/licenses/kephal"

    install -Dm755 daemon/zig-out/bin/kephal "$LIBEXEC/kephal"
    install -Dm755 gui/zig-out/bin/kephal-gui "$LIBEXEC/kephal-gui"
    install -Dm755 ${ghosttyVt} "$LIBEXEC/libghostty-vt.so"

    ${lib.optionalString withBrowser ''
      BUNDLE_DIR="$LIBEXEC/Kephal Browser Engine"
      mkdir -p "$BUNDLE_DIR" "$TMPDIR/cef-unpack"
      tar -xjf ${cefTarball} -C "$TMPDIR/cef-unpack"
      EXTRACTED_ROOT=""
      for cand in "$TMPDIR/cef-unpack"/cef_binary_*; do
        if [ -d "$cand" ]; then
          EXTRACTED_ROOT="$cand"
          break
        fi
      done
      if [ -z "$EXTRACTED_ROOT" ]; then
        echo "error: failed to locate extracted CEF 158 directory" >&2
        exit 1
      fi
      cp -a "$EXTRACTED_ROOT/Release/." "$BUNDLE_DIR/"
      cp -a "$EXTRACTED_ROOT/Resources/." "$BUNDLE_DIR/"
      for doc in CREDITS.html LICENSE.txt; do
        if [ -f "$EXTRACTED_ROOT/$doc" ]; then
          cp -f "$EXTRACTED_ROOT/$doc" "$BUNDLE_DIR/"
        fi
      done
      find "$BUNDLE_DIR" -maxdepth 1 \( -name '*.a' -o -name '*.lib' -o -name 'chrome-sandbox' \) -delete
      install -Dm755 browser-engine/zig-out/bin/kephal-browser-engine "$BUNDLE_DIR/kephal-browser-engine"

      ENGINE_REV="$(sed -n 's/^pub const engine_revision: u32 = \([0-9]*\);/\1/p' browser-engine/src/wire.zig)"
      ENGINE_VER="${chromiumBuild}.''${ENGINE_REV:-1}"
      cat > "$BUNDLE_DIR/engine.json" <<EOF
{
  "version": "$ENGINE_VER",
  "cef_version": "${cefFullVersion}",
  "cef_rel": "."
}
EOF
    ''}

    sed \
      -e "s|^Exec=kephal |Exec=$out/bin/kephal |" \
      packaging/linux/kephal.desktop > "$out/share/applications/kephal.desktop"

    install -Dm644 assets/brand/mark-color-ondark.svg "$out/share/icons/hicolor/scalable/apps/kephal.svg"
    rsvg-convert -w 256 -h 256 assets/brand/mark-color-ondark.svg -o "$out/share/icons/hicolor/256x256/apps/kephal.png"
    install -Dm644 LICENSE "$out/share/licenses/kephal/LICENSE"
    install -m644 packaging/licenses/*.txt "$out/share/licenses/kephal/"

    # Keep real binaries together under $out/libexec/kephal so /proc/self/exe
    # sibling discovery finds kephal-gui, libghostty-vt.so, and CEF 158.
    # Never inject LD_LIBRARY_PATH into wrappers so child shells stay pristine.
    makeWrapper "$LIBEXEC/kephal" "$out/bin/kephal" \
      --suffix PATH : "${runtimeBinPath}"
    makeWrapper "$LIBEXEC/kephal-gui" "$out/bin/kephal-gui" \
      --suffix PATH : "${runtimeBinPath}"

    runHook postInstall
  '';

  preFixup = ''
    addAutoPatchelfSearchPath "$out/libexec/kephal"
    ${lib.optionalString withBrowser ''
      addAutoPatchelfSearchPath "$out/libexec/kephal/Kephal Browser Engine"
    ''}
  '';

  passthru = {
    zig = zig018;
    inherit zigDeps;
  };

  meta = {
    description = "Pure-Zig GPU-accelerated multi-agent engineering workbench";
    homepage = "https://github.com/Viking602/Kephal";
    license = {
      shortName = "MITNC-1.0";
      fullName = "MIT + NO CLAUDE License";
      url = "https://github.com/the-shop/mitnc/blob/main/LICENSE";
      free = false;
      redistributable = true;
    };
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "kephal";
  };
}
