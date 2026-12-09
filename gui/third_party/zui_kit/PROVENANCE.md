# Third-Party Provenance: `zui-kit`

- **Upstream**: https://github.com/bintis/zui-kit
- **Version / Tag**: `v0.1.0`
- **Commit**: `1fc9166d093878f5748d1c990ceb594db3ef721f`
- **License**: MIT (`LICENSE` included in this directory)
- **Notes**: Verbatim reusable modules (`unicode`, `loop`, `units.zig`, `interact/selection.zig`, `overlays/popover.zig`, `window/appearance.zig`, `window/win.h`, `platform/com.zig`, `values/format.zig`, `text/{directwrite,coretext,fontconfig}.zig`) vendored locally because `zui-kit v0.1.0`'s upstream `build.zig.zon` references `.zui = .{ .path = "../zui" }`, which Zig rejects for remote package tarballs.
