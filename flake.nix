{
  description = "Kephal: pure-Zig desktop app (daemon, GUI, browser engine, installer)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = nixpkgs.lib.genAttrs systems;
      mkPackages =
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfreePackages = [
              "kephal"
              "kephal-lite"
            ];
          };
          kephal = pkgs.callPackage ./packaging/nix/kephal.nix {
            src = self;
            withBrowser = true;
          };
          kephal-lite = pkgs.callPackage ./packaging/nix/kephal.nix {
            src = self;
            withBrowser = false;
          };
        in
        {
          inherit kephal kephal-lite;
          default = kephal;
        };
    in
    {
      packages = forAll mkPackages;

      apps = forAll (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/kephal";
        };
      });

      # Dev shell for Linux hosts without an FHS layout (NixOS).
      # Uses the pinned Zig 0.17.1 toolchain required by Kephal.
      # gui/build.zig finds FreeType and HarfBuzz headers through pkg-config.
      # ZUI_VULKAN_INCLUDE points zui at the Vulkan headers.
      devShells = forAll (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          zig017 = self.packages.${system}.kephal.zig;
        in
        {
          default = pkgs.mkShell {
            nativeBuildInputs = [
              zig017
              pkgs.pkg-config
              pkgs.gnumake
              pkgs.bash
              pkgs.wayland-scanner
              pkgs.librsvg
            ];
            buildInputs = [
              pkgs.curl
              pkgs.dbus
              pkgs.wayland
              pkgs.wayland-protocols
              pkgs.libxkbcommon
              pkgs.vulkan-headers
              pkgs.vulkan-loader
              pkgs.freetype
              pkgs.harfbuzz
              pkgs.fontconfig
              pkgs.libpng
              pkgs.libjpeg_turbo
              pkgs.libwebp
              pkgs.zlib
              pkgs.wl-clipboard
              pkgs.xclip
              pkgs.xdg-utils
              pkgs.libnotify
            ];
            ZUI_VULKAN_INCLUDE = "${pkgs.vulkan-headers}/include";
          };
        }
      );
    };
}
