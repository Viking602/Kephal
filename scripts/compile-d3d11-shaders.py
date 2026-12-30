#!/usr/bin/env python3
"""
Translates gui/src/gpu/shaders/*.spv -> HLSL 5.0 (via spirv-cross) -> DXBC (via Windows d3dcompiler_47.dll)
using a single unified, collision-free D3D11 register layout across all shaders:
  b0: Push constants (Globals / pass params)
  b1: Effect UBO (set=1, binding=0)
  b2: SPIRV_Cross_VertexInfo (baseVertex, baseInstance)
  t0: Instances ByteAddressBuffer (set=0, binding=0) OR pass source Texture2D
  t1/s1: Glyph mask (set=0, binding=1)
  t2/s2: Color emoji (set=0, binding=2)
  t3/s3: Backdrop / blurred (set=0, binding=3)
  t4: Gradient stops ByteAddressBuffer (set=0, binding=4)
  t5/s5: Batch image (set=2, binding=0)
  t6/s6: Batch image2 (set=2, binding=1)
  t7/s7: Batch clip mask (set=2, binding=2)
  t8..t11 / s8..s11: Effect textures T0..T3 (set=1, binding=1..4)
  u1: Compute RWTexture2D output (set=0, binding=1)
"""
import ctypes, json, os, re, shutil, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHADERS = os.path.join(ROOT, "gui", "src", "gpu", "shaders")
OUT_DIR = os.path.join(SHADERS, "dxbc")
os.makedirs(OUT_DIR, exist_ok=True)

SPIRV_CROSS = os.environ.get("SPIRV_CROSS") or shutil.which("spirv-cross") or r"C:\Users\19000\AppData\Local\Temp\sc\ucrt64\bin\spirv-cross.exe"
if not os.path.exists(SPIRV_CROSS):
    # MSYS2/Git Bash /tmp maps to %TEMP% or C:\Program Files\Git\tmp
    for cand in [r"C:\Program Files\Git\tmp\sc\ucrt64\bin\spirv-cross.exe", r"C:\Users\19000\AppData\Local\Temp\sc\ucrt64\bin\spirv-cross.exe"]:
        if os.path.exists(cand):
            SPIRV_CROSS = cand
            break

d3dcompiler = ctypes.windll.LoadLibrary("d3dcompiler_47.dll")

class D3D_SHADER_MACRO(ctypes.Structure):
    _fields_ = [("Name", ctypes.c_char_p), ("Definition", ctypes.c_char_p)]

class ID3DBlobVtbl(ctypes.Structure):
    _fields_ = [
        ("QueryInterface", ctypes.c_void_p),
        ("AddRef", ctypes.c_void_p),
        ("Release", ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)),
        ("GetBufferPointer", ctypes.WINFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p)),
        ("GetBufferSize", ctypes.WINFUNCTYPE(ctypes.c_size_t, ctypes.c_void_p)),
    ]

class ID3DBlob(ctypes.Structure):
    _fields_ = [("lpVtbl", ctypes.POINTER(ID3DBlobVtbl))]

D3DCompile = d3dcompiler.D3DCompile
D3DCompile.argtypes = [
    ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p,
    ctypes.POINTER(D3D_SHADER_MACRO), ctypes.c_void_p,
    ctypes.c_char_p, ctypes.c_char_p,
    ctypes.c_uint, ctypes.c_uint,
    ctypes.POINTER(ctypes.POINTER(ID3DBlob)),
    ctypes.POINTER(ctypes.POINTER(ID3DBlob)),
]
D3DCompile.restype = ctypes.c_long

def blob_bytes(blob):
    vt = blob.contents.lpVtbl.contents
    ptr = vt.GetBufferPointer(blob)
    sz = vt.GetBufferSize(blob)
    data = ctypes.string_at(ptr, sz)
    vt.Release(blob)
    return data

def remap_slot(is_pass, kind, s, b):
    if is_pass:
        if kind == "uav":
            return f"u{b}"
        if kind == "ubo":
            return f"b{b}"
        if kind == "sampler":
            return f"s{b}"
        return f"t{b}"
    if kind == "ubo":
        return "b1" if s == 1 and b == 0 else f"b{b}"
    if kind in ("tex", "sampler"):
        prefix = "s" if kind == "sampler" else "t"
        if s == 0:
            return f"{prefix}{b}"
        if s == 2:
            return f"{prefix}{5 + b}"
        if s == 1:
            return f"{prefix}{7 + b}"
    if kind == "ssbo":
        return f"t{b}"
    return f"t{b}"

def remap_hlsl(spv_path, hlsl, is_pass):
    refl_raw = subprocess.check_output([SPIRV_CROSS, spv_path, "--reflect"], text=True)
    refl = json.loads(refl_raw)
    name_map = {}  # var_name -> (kind, set, binding)
    for key, kind in [("ssbos", "ssbo"), ("textures", "tex"), ("ubos", "ubo"), ("images", "uav")]:
        for item in refl.get(key, []):
            name = item.get("name", "")
            if not name:
                name = f"_{item['id']}"
            name_map[name] = (kind, item.get("set", 0), item.get("binding", 0))

    lines = hlsl.splitlines()
    out = []
    for line in lines:
        # Match Texture2D<...> NAME : register(tN);
        m = re.match(r'^(\s*(?:Texture2D<[^>]+>|ByteAddressBuffer|RWTexture2D<[^>]+>)\s+)(\w+)(\s*:\s*register\([tu]\d+\);.*)$', line)
        if m and m.group(2) in name_map:
            kind, s, b = name_map[m.group(2)]
            reg = remap_slot(is_pass, kind, s, b)
            line = f"{m.group(1)}{m.group(2)} : register({reg});"
        else:
            # SamplerState _NAME_sampler : register(sN);
            ms = re.match(r'^(\s*SamplerState\s+_?)(\w+?)(_sampler\s*:\s*register\(s\d+\);.*)$', line)
            if ms and ms.group(2) in name_map:
                kind, s, b = name_map[ms.group(2)]
                reg = remap_slot(is_pass, "sampler", s, b)
                line = f"{ms.group(1)}{ms.group(2)}_sampler : register({reg});"
            else:
                # cbuffer NAME : register(bN) or push-constant cbuffer without register
                mc = re.match(r'^(\s*cbuffer\s+)(\w+)(\s*:\s*register\(b\d+\))?(.*)$', line)
                if mc:
                    cname = mc.group(2)
                    if cname == "SPIRV_Cross_VertexInfo":
                        pass
                    elif cname in name_map:
                        kind, s, b = name_map[cname]
                        reg = remap_slot(is_pass, "ubo", s, b)
                        line = f"{mc.group(1)}{cname} : register({reg}){mc.group(4)}"
                    elif not mc.group(3):
                        # Push constant cbuffer -> always b0
                        line = f"{mc.group(1)}{cname} : register(b0){mc.group(4)}"
        out.append(line)
    return "\n".join(out) + "\n"

def compile_shader(spv_name, out_name, target, is_vert=False, is_pass=False, defs=None):
    spv_path = os.path.join(SHADERS, spv_name)
    cmd = [SPIRV_CROSS, "--hlsl", "--shader-model", "50", spv_path]
    if is_vert:
        cmd += ["--flip-vert-y"]
        if not is_pass:
            cmd += ["--hlsl-support-nonzero-basevertex-baseinstance", "--hlsl-basevertex-baseinstance-binding", "2", "0"]
    hlsl = subprocess.check_output(cmd, text=True)
    hlsl = remap_hlsl(spv_path, hlsl, is_pass)

    if not is_vert and not is_pass and "TEXCOORD3;" in hlsl:
        if "TEXCOORD0;" not in hlsl:
            hlsl = hlsl.replace("struct SPIRV_Cross_Input\n{\n", "struct SPIRV_Cross_Input\n{\n    float2 _pad0 : TEXCOORD0;\n", 1)
        if "TEXCOORD1;" not in hlsl:
            hlsl = re.sub(r'(^    [^\n]+ : TEXCOORD0;\n)', r'\1    float3 _pad1 : TEXCOORD1;\n', hlsl, count=1, flags=re.M)
        if "TEXCOORD2;" not in hlsl:
            hlsl = re.sub(r'(^    [^\n]+ : TEXCOORD1;\n)', r'\1    float2 _pad2 : TEXCOORD2;\n', hlsl, count=1, flags=re.M)

    # Prepend specialization constant defines
    prefix = ""
    if defs:
        for k, v in defs.items():
            prefix += f"#define {k} {v}\n"
    full_hlsl = (prefix + hlsl).encode("utf-8")

    code_blob = ctypes.POINTER(ID3DBlob)()
    err_blob = ctypes.POINTER(ID3DBlob)()
    flags = (1 << 15)  # D3DCOMPILE_OPTIMIZATION_LEVEL3
    hr = D3DCompile(
        full_hlsl, len(full_hlsl), out_name.encode("utf-8"),
        None, None, b"main", target.encode("utf-8"),
        flags, 0, ctypes.byref(code_blob), ctypes.byref(err_blob),
    )
    if hr < 0:
        err = blob_bytes(err_blob).decode("utf-8", errors="replace") if err_blob else f"hr=0x{hr & 0xffffffff:08x}"
        print(f"FAILED {out_name} ({spv_name} -> {target}):\n{err}", file=sys.stderr)
        with open(os.path.join(OUT_DIR, out_name + ".failed.hlsl"), "wb") as f:
            f.write(full_hlsl)
        sys.exit(1)
    if err_blob:
        _ = blob_bytes(err_blob)
    dxbc = blob_bytes(code_blob)
    out_path = os.path.join(OUT_DIR, out_name + ".dxbc")
    with open(out_path, "wb") as f:
        f.write(dxbc)
    print(f"OK {out_name}.dxbc ({len(dxbc)} bytes)")

ALL_ON = {f"SPIRV_CROSS_CONSTANT_ID_{i}": "true" for i in range(8)}


# Same class bits as vk_shaders.constants. ID 0 enables local coordinates.
# Generic transforms and continuous corners retain the all-on fallback.
def draw_classes(classes):
    return {f"SPIRV_CROSS_CONSTANT_ID_{i}": ("true" if classes & bit else "false")
            for i, bit in enumerate((1, 0, 2, 4, 8, 16, 32, 64))}


MASK_PLAIN = {f"SPIRV_CROSS_CONSTANT_ID_{i}": ("true" if i == 2 else "false") for i in range(8)}
MASK_CONT = {f"SPIRV_CROSS_CONSTANT_ID_{i}": ("true" if i in (1, 2) else "false") for i in range(8)}

JOBS = [
    ("vertex.spv", "vertex", "vs_5_0", True, False, None),
    ("fast_ui.vert.spv", "fast_ui_vert", "vs_5_0", True, False, None),
    ("pass_vertex.spv", "pass_vertex", "vs_5_0", True, True, None),
    ("fragment.spv", "fragment", "ps_5_0", False, False, ALL_ON),
    ("fragment.spv", "flat_ui", "ps_5_0", False, False, draw_classes(2 | 4 | 16)),
    ("fragment.spv", "flat_shadow", "ps_5_0", False, False, draw_classes(8)),
    ("fragment.spv", "flat_image", "ps_5_0", False, False, draw_classes(64)),
    ("fragment.spv", "transformed_ui", "ps_5_0", False, False, draw_classes(1 | 2 | 4 | 16)),
    ("fragment.spv", "transformed_shadow", "ps_5_0", False, False, draw_classes(1 | 8)),
    ("fragment.spv", "transformed_image", "ps_5_0", False, False, draw_classes(1 | 64)),
    ("fragment.spv", "mask_plain", "ps_5_0", False, False, MASK_PLAIN),
    ("fragment.spv", "mask_cont", "ps_5_0", False, False, MASK_CONT),
    ("fast_ui.frag.spv", "fast_ui_frag", "ps_5_0", False, False, None),
    ("fast_grad.spv", "fast_grad", "ps_5_0", False, False, None),
    ("fast_shadow.spv", "fast_shadow", "ps_5_0", False, False, None),
    ("liquid_button.spv", "liquid_button", "ps_5_0", False, False, None),
    ("blit.spv", "blit", "ps_5_0", False, True, None),
    ("down.spv", "down", "ps_5_0", False, True, None),
    ("blur.spv", "blur", "ps_5_0", False, True, None),
    ("down.comp.spv", "down_comp", "cs_5_0", False, True, None),
    ("blur_fused.comp.spv", "blur_fused_comp", "cs_5_0", False, True, None),
    ("glass_fast.spv", "glass_fast", "ps_5_0", False, False, None),
    ("glass_transformed.spv", "glass_transformed", "ps_5_0", False, False, None),
    ("glass.spv", "glass", "ps_5_0", False, False, ALL_ON),
    ("blur_effect_fast.spv", "blur_effect_fast", "ps_5_0", False, False, None),
    ("blur_effect.spv", "blur_effect", "ps_5_0", False, False, ALL_ON),
    ("theme_wave.spv", "theme_wave", "ps_5_0", False, False, ALL_ON),
]

only = set(sys.argv[1:])
compiled = 0
for job in JOBS:
    if only and job[1] not in only and job[0] not in only:
        continue
    compile_shader(*job)
    compiled += 1

if not only or "clear_ps" in only:
    # Standalone raw clear pixel shader for partial clear_areas (writes exact clear_rgba including alpha=0).
    clear_hlsl = b"cbuffer ClearColor : register(b0) { float4 color; };\nfloat4 main() : SV_Target { return color; }\n"
    cb = ctypes.POINTER(ID3DBlob)()
    eb = ctypes.POINTER(ID3DBlob)()
    hr = D3DCompile(clear_hlsl, len(clear_hlsl), b"clear_ps", None, None, b"main", b"ps_5_0", 1 << 15, 0, ctypes.byref(cb), ctypes.byref(eb))
    assert hr >= 0, "clear_ps compile failed"
    if eb:
        _ = blob_bytes(eb)
    clear_dxbc = blob_bytes(cb)
    with open(os.path.join(OUT_DIR, "clear_ps.dxbc"), "wb") as f:
        f.write(clear_dxbc)
    print(f"OK clear_ps.dxbc ({len(clear_dxbc)} bytes)")
    compiled += 1
print(f"Compiled {compiled} D3D11 DXBC shader(s) into {OUT_DIR}")
