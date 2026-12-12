{
  description = "Kephal: pure-Zig desktop app (daemon, GUI, browser engine, installer)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = nixpkgs.lib.genAttrs systems;
    in
    {
      # Dev shell for Linux hosts without an FHS layout (NixOS).
      # gui/build.zig finds FreeType and HarfBuzz headers through pkg-config.
      # ZUI_VULKAN_INCLUDE points zui at the Vulkan headers.
      devShells = forAll (system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShell {
            nativeBuildInputs = [
              pkgs.zig
              pkgs.pkg-config
              pkgs.gnumake
              pkgs.bash
              pkgs.wayland-scanner
            ];
            buildInputs = [
              pkgs.curl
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
              pkgs.zlib
            ];
            ZUI_VULKAN_INCLUDE = "${pkgs.vulkan-headers}/include";
          };
        });
    };
}
