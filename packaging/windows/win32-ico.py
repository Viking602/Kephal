"""Build packaging/windows/kephal.ico from assets/brand/kephal.ico.

Frames of 64 px and smaller become uncompressed 32-bit BMP, so Task Manager,
Explorer, and ExtractIcon render them on every Windows version. Larger frames
stay PNG to keep the file small. This matches main's gen-windows-rsrc.ps1.

Run from the repository root:
  magick assets/brand/kephal.ico /tmp/kephal-bmp.ico   # ImageMagick writes BMP frames
  python3 packaging/windows/win32-ico.py /tmp/kephal-bmp.ico assets/brand/kephal.ico packaging/windows/kephal.ico
"""
import struct, sys
def frames(path):
    d = open(path, "rb").read()
    n = struct.unpack_from("<HHH", d, 0)[2]
    out = {}
    for i in range(n):
        w, h, c, r, p, b, sz, off = struct.unpack_from("<BBBBHHII", d, 6 + 16 * i)
        out[w or 256] = (w, h, c, r, p, b, d[off:off + sz])
    return out
bmp, src = frames(sys.argv[1]), frames(sys.argv[2])
sel = [bmp[s] if s <= 64 else src[s] for s in sorted(src)]
off = 6 + 16 * len(sel)
hdr, body = struct.pack("<HHH", 0, 1, len(sel)), b""
for w, h, c, r, p, b, data in sel:
    hdr += struct.pack("<BBBBHHII", w, h, c, r, p, b, len(data), off)
    body += data
    off += len(data)
open(sys.argv[3], "wb").write(hdr + body)
