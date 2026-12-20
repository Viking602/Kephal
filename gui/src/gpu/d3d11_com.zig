//! Pure-Zig COM vtable bindings for Windows Direct3D 11 + DXGI 1.2 (`Present1`).
//! Dynamically loads `d3d11.dll` at runtime with zero C/C++ dependencies or SDK headers.
const std = @import("std");
const builtin = @import("builtin");

pub const HRESULT = i32;
pub const ComObj = extern struct { vtbl: [*]*const anyopaque };

pub const GUID = extern struct {
    d1: u32,
    d2: u16,
    d3: u16,
    d4: [8]u8,
};

pub const RECT = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const D3D11_BOX = extern struct {
    left: u32,
    top: u32,
    front: u32,
    right: u32,
    bottom: u32,
    back: u32,
};

pub const D3D11_VIEWPORT = extern struct {
    TopLeftX: f32,
    TopLeftY: f32,
    Width: f32,
    Height: f32,
    MinDepth: f32 = 0,
    MaxDepth: f32 = 1,
};

pub const DXGI_SAMPLE_DESC = extern struct {
    Count: u32 = 1,
    Quality: u32 = 0,
};

pub const DXGI_FORMAT_R32_TYPELESS: u32 = 39;
pub const DXGI_FORMAT_R8G8B8A8_UNORM: u32 = 28;
pub const DXGI_FORMAT_R8G8_UNORM: u32 = 49;
pub const DXGI_FORMAT_R8_UNORM: u32 = 61;
pub const DXGI_FORMAT_B8G8R8A8_UNORM: u32 = 87;

pub const D3D_DRIVER_TYPE_HARDWARE: u32 = 1;
pub const D3D11_CREATE_DEVICE_BGRA_SUPPORT: u32 = 0x20;
pub const D3D11_SDK_VERSION: u32 = 7;

pub const D3D11_USAGE_DEFAULT: u32 = 0;
pub const D3D11_USAGE_DYNAMIC: u32 = 2;
pub const D3D11_USAGE_STAGING: u32 = 3;

pub const D3D11_BIND_CONSTANT_BUFFER: u32 = 0x4;
pub const D3D11_BIND_SHADER_RESOURCE: u32 = 0x8;
pub const D3D11_BIND_RENDER_TARGET: u32 = 0x20;
pub const D3D11_BIND_UNORDERED_ACCESS: u32 = 0x80;

pub const D3D11_CPU_ACCESS_WRITE: u32 = 0x10000;
pub const D3D11_CPU_ACCESS_READ: u32 = 0x20000;

pub const D3D11_RESOURCE_MISC_BUFFER_ALLOW_RAW_VIEWS: u32 = 0x20;

pub const D3D11_MAP_READ: u32 = 1;
pub const D3D11_MAP_WRITE_DISCARD: u32 = 4;

pub const D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST: u32 = 4;
pub const D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP: u32 = 5;

pub const D3D11_SRV_DIMENSION_TEXTURE2D: u32 = 4;
pub const D3D11_SRV_DIMENSION_BUFFEREX: u32 = 11;
pub const D3D11_BUFFEREX_SRV_FLAG_RAW: u32 = 1;

pub const D3D11_UAV_DIMENSION_TEXTURE2D: u32 = 4;

pub const D3D11_QUERY_TIMESTAMP: u32 = 2;
pub const D3D11_QUERY_TIMESTAMP_DISJOINT: u32 = 3;

pub const DXGI_MWA_NO_ALT_ENTER: u32 = 2;

pub const D3D11_BUFFER_DESC = extern struct {
    ByteWidth: u32,
    Usage: u32,
    BindFlags: u32,
    CPUAccessFlags: u32 = 0,
    MiscFlags: u32 = 0,
    StructureByteStride: u32 = 0,
};

pub const D3D11_TEXTURE2D_DESC = extern struct {
    Width: u32,
    Height: u32,
    MipLevels: u32 = 1,
    ArraySize: u32 = 1,
    Format: u32,
    SampleDesc: DXGI_SAMPLE_DESC = .{},
    Usage: u32 = D3D11_USAGE_DEFAULT,
    BindFlags: u32,
    CPUAccessFlags: u32 = 0,
    MiscFlags: u32 = 0,
};

pub const D3D11_SUBRESOURCE_DATA = extern struct {
    pSysMem: *const anyopaque,
    SysMemPitch: u32,
    SysMemSlicePitch: u32 = 0,
};

pub const D3D11_MAPPED_SUBRESOURCE = extern struct {
    pData: ?*anyopaque,
    RowPitch: u32,
    DepthPitch: u32,
};

pub const D3D11_SHADER_RESOURCE_VIEW_DESC = extern struct {
    Format: u32,
    ViewDimension: u32,
    u0: u32 = 0,
    u1: u32 = 0,
    u2: u32 = 0,
    u3: u32 = 0,
};

pub const D3D11_UNORDERED_ACCESS_VIEW_DESC = extern struct {
    Format: u32,
    ViewDimension: u32,
    u0: u32 = 0,
    u1: u32 = 0,
    u2: u32 = 0,
};

pub const D3D11_RENDER_TARGET_BLEND_DESC = extern struct {
    BlendEnable: i32 = 0,
    SrcBlend: u32 = 2, // ONE
    DestBlend: u32 = 1, // ZERO
    BlendOp: u32 = 1, // ADD
    SrcBlendAlpha: u32 = 2, // ONE
    DestBlendAlpha: u32 = 1, // ZERO
    BlendOpAlpha: u32 = 1, // ADD
    RenderTargetWriteMask: u8 = 0xF,
};

pub const D3D11_BLEND_DESC = extern struct {
    AlphaToCoverageEnable: i32 = 0,
    IndependentBlendEnable: i32 = 0,
    RenderTarget: [8]D3D11_RENDER_TARGET_BLEND_DESC = @splat(.{}),
};

pub const D3D11_RASTERIZER_DESC = extern struct {
    FillMode: u32 = 3, // SOLID
    CullMode: u32 = 1, // NONE
    FrontCounterClockwise: i32 = 0,
    DepthBias: i32 = 0,
    DepthBiasClamp: f32 = 0,
    SlopeScaledDepthBias: f32 = 0,
    DepthClipEnable: i32 = 0,
    ScissorEnable: i32 = 1,
    MultisampleEnable: i32 = 0,
    AntialiasedLineEnable: i32 = 0,
};

pub const D3D11_SAMPLER_DESC = extern struct {
    Filter: u32 = 0x15, // MIN_MAG_MIP_LINEAR
    AddressU: u32 = 3, // CLAMP
    AddressV: u32 = 3, // CLAMP
    AddressW: u32 = 3, // CLAMP
    MipLODBias: f32 = 0,
    MaxAnisotropy: u32 = 1,
    ComparisonFunc: u32 = 1, // NEVER
    BorderColor: [4]f32 = .{ 0, 0, 0, 0 },
    MinLOD: f32 = 0,
    MaxLOD: f32 = 3.402823466e+38,
};

pub const D3D11_QUERY_DESC = extern struct {
    Query: u32,
    MiscFlags: u32 = 0,
};

pub const D3D11_QUERY_DATA_TIMESTAMP_DISJOINT = extern struct {
    Frequency: u64,
    Disjoint: i32,
};

pub const DXGI_SWAP_CHAIN_DESC1 = extern struct {
    Width: u32,
    Height: u32,
    Format: u32 = DXGI_FORMAT_B8G8R8A8_UNORM,
    Stereo: i32 = 0,
    SampleDesc: DXGI_SAMPLE_DESC = .{},
    BufferUsage: u32 = 0x20, // DXGI_USAGE_RENDER_TARGET_OUTPUT
    BufferCount: u32 = 3,
    Scaling: u32 = 0, // DXGI_SCALING_STRETCH
    SwapEffect: u32 = 3, // DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL
    AlphaMode: u32 = 3, // DXGI_ALPHA_MODE_IGNORE
    Flags: u32 = 0,
};

pub const DXGI_PRESENT_PARAMETERS = extern struct {
    DirtyRectsCount: u32 = 0,
    pDirtyRects: ?[*]const RECT = null,
    pScrollRect: ?*const RECT = null,
    pScrollOffset: ?*const anyopaque = null,
};

pub const DXGI_ADAPTER_DESC = extern struct {
    Description: [128]u16,
    VendorId: u32,
    DeviceId: u32,
    SubSysId: u32,
    Revision: u32,
    DedicatedVideoMemory: usize,
    DedicatedSystemMemory: usize,
    SharedSystemMemory: usize,
    AdapterLuidLow: u32,
    AdapterLuidHigh: i32,
};

pub const IID_IDXGIDevice = GUID{ .d1 = 0x54ec77fa, .d2 = 0x1377, .d3 = 0x44e6, .d4 = .{ 0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c } };
pub const IID_IDXGIDevice3 = GUID{ .d1 = 0x6007896c, .d2 = 0x3244, .d3 = 0x4afd, .d4 = .{ 0xbf, 0x18, 0xa6, 0xd3, 0xbe, 0xda, 0x50, 0x23 } };
pub const IID_IDXGIFactory2 = GUID{ .d1 = 0x50c83a1c, .d2 = 0xe072, .d3 = 0x4c48, .d4 = .{ 0x87, 0xb0, 0x36, 0x30, 0xfa, 0x36, 0xa6, 0xd0 } };
pub const IID_ID3D11Texture2D = GUID{ .d1 = 0x6f15aaf2, .d2 = 0xd208, .d3 = 0x4e89, .d4 = .{ 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c } };

pub const FnD3D11CreateDevice = *const fn (
    pAdapter: ?*anyopaque,
    DriverType: u32,
    Software: ?*anyopaque,
    Flags: u32,
    pFeatureLevels: ?[*]const u32,
    FeatureLevels: u32,
    SDKVersion: u32,
    ppDevice: *?*ComObj,
    pFeatureLevel: ?*u32,
    ppImmediateContext: *?*ComObj,
) callconv(.winapi) HRESULT;

pub fn checkTag(_: []const u8, hr: HRESULT) !void {
    if (hr < 0) return error.D3D11Failed;
}

pub fn check(hr: HRESULT) !void {
    if (hr < 0) return error.D3D11Failed;
}

pub fn query(obj: *ComObj, iid: *const GUID) !*ComObj {
    const Fn = *const fn (*ComObj, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(obj.vtbl[0]);
    var out: ?*anyopaque = null;
    try check(f(obj, iid, &out));
    return @ptrCast(@alignCast(out orelse return error.D3D11Failed));
}

pub fn release(obj: *ComObj) void {
    const Fn = *const fn (*ComObj) callconv(.winapi) u32;
    const f: Fn = @ptrCast(obj.vtbl[2]);
    _ = f(obj);
}

pub fn releaseOpt(slot: *?*ComObj) void {
    if (slot.*) |obj| {
        release(obj);
        slot.* = null;
    }
}

pub fn dxgiGetParent(obj: *ComObj, iid: *const GUID) !*ComObj {
    const Fn = *const fn (*ComObj, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(obj.vtbl[6]);
    var out: ?*anyopaque = null;
    try check(f(obj, iid, &out));
    return @ptrCast(@alignCast(out orelse return error.D3D11Failed));
}

pub fn dxgiDeviceGetAdapter(obj: *ComObj) !*ComObj {
    const Fn = *const fn (*ComObj, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(obj.vtbl[7]);
    var out: ?*ComObj = null;
    try check(f(obj, &out));
    return out orelse return error.D3D11Failed;
}

/// Ask DXGI 1.3 (`IDXGIDevice3::Trim`) to discard driver-internal temporary GPU
/// allocations when the window is minimized, occluded, or backgrounded.
pub fn dxgiDeviceTrim(dev: *ComObj) void {
    const dxgi3 = query(dev, &IID_IDXGIDevice3) catch return;
    defer release(dxgi3);
    const Fn = *const fn (*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(dxgi3.vtbl[17]);
    f(dxgi3);
}

pub fn dxgiAdapterGetDesc(obj: *ComObj, desc: *DXGI_ADAPTER_DESC) !void {
    const Fn = *const fn (*ComObj, *DXGI_ADAPTER_DESC) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(obj.vtbl[8]);
    try check(f(obj, desc));
}

pub fn factoryMakeWindowAssociation(factory: *ComObj, hwnd: *anyopaque, flags: u32) void {
    const Fn = *const fn (*ComObj, *anyopaque, u32) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(factory.vtbl[8]);
    _ = f(factory, hwnd, flags);
}

pub fn factoryCreateSwapChainForHwnd(factory: *ComObj, dev: *ComObj, hwnd: *anyopaque, desc: *const DXGI_SWAP_CHAIN_DESC1) !*ComObj {
    const Fn = *const fn (*ComObj, *ComObj, *anyopaque, *const DXGI_SWAP_CHAIN_DESC1, ?*const anyopaque, ?*anyopaque, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(factory.vtbl[15]);
    var out: ?*ComObj = null;
    try check(f(factory, dev, hwnd, desc, null, null, &out));
    return out orelse return error.D3D11Failed;
}

pub fn swapchainGetBuffer(sc: *ComObj, idx: u32, iid: *const GUID) !*ComObj {
    const Fn = *const fn (*ComObj, u32, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(sc.vtbl[9]);
    var out: ?*anyopaque = null;
    try check(f(sc, idx, iid, &out));
    return @ptrCast(@alignCast(out orelse return error.D3D11Failed));
}

pub fn swapchainResizeBuffers(sc: *ComObj, count: u32, w: u32, h: u32, fmt: u32, flags: u32) !void {
    const Fn = *const fn (*ComObj, u32, u32, u32, u32, u32) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(sc.vtbl[13]);
    try check(f(sc, count, w, h, fmt, flags));
}

pub fn swapchainPresent1(sc: *ComObj, sync: u32, flags: u32, params: *const DXGI_PRESENT_PARAMETERS) !void {
    const Fn = *const fn (*ComObj, u32, u32, *const DXGI_PRESENT_PARAMETERS) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(sc.vtbl[22]);
    try check(f(sc, sync, flags, params));
}

// ID3D11Device methods
pub fn createBuffer(dev: *ComObj, desc: *const D3D11_BUFFER_DESC, init_data: ?*const D3D11_SUBRESOURCE_DATA) !*ComObj {
    const Fn = *const fn (*ComObj, *const D3D11_BUFFER_DESC, ?*const D3D11_SUBRESOURCE_DATA, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[3]);
    var out: ?*ComObj = null;
    try checkTag("createBuffer", f(dev, desc, init_data, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createTexture2D(dev: *ComObj, desc: *const D3D11_TEXTURE2D_DESC, init_data: ?*const D3D11_SUBRESOURCE_DATA) !*ComObj {
    const Fn = *const fn (*ComObj, *const D3D11_TEXTURE2D_DESC, ?*const D3D11_SUBRESOURCE_DATA, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[5]);
    var out: ?*ComObj = null;
    try checkTag("createTexture2D", f(dev, desc, init_data, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createSRV(dev: *ComObj, resource: *ComObj, desc: ?*const D3D11_SHADER_RESOURCE_VIEW_DESC) !*ComObj {
    const Fn = *const fn (*ComObj, *ComObj, ?*const D3D11_SHADER_RESOURCE_VIEW_DESC, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[7]);
    var out: ?*ComObj = null;
    try checkTag("createSRV", f(dev, resource, desc, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createUAV(dev: *ComObj, resource: *ComObj, desc: ?*const D3D11_UNORDERED_ACCESS_VIEW_DESC) !*ComObj {
    const Fn = *const fn (*ComObj, *ComObj, ?*const D3D11_UNORDERED_ACCESS_VIEW_DESC, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[8]);
    var out: ?*ComObj = null;
    try checkTag("createUAV", f(dev, resource, desc, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createRTV(dev: *ComObj, resource: *ComObj) !*ComObj {
    const Fn = *const fn (*ComObj, *ComObj, ?*const anyopaque, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[9]);
    var out: ?*ComObj = null;
    try checkTag("createRTV", f(dev, resource, null, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createVS(dev: *ComObj, bytecode: []const u8) !*ComObj {
    const Fn = *const fn (*ComObj, [*]const u8, usize, ?*anyopaque, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[12]);
    var out: ?*ComObj = null;
    try checkTag("createVS", f(dev, bytecode.ptr, bytecode.len, null, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createPS(dev: *ComObj, bytecode: []const u8) !*ComObj {
    const Fn = *const fn (*ComObj, [*]const u8, usize, ?*anyopaque, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[15]);
    var out: ?*ComObj = null;
    try checkTag("createPS", f(dev, bytecode.ptr, bytecode.len, null, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createCS(dev: *ComObj, bytecode: []const u8) !*ComObj {
    const Fn = *const fn (*ComObj, [*]const u8, usize, ?*anyopaque, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[18]);
    var out: ?*ComObj = null;
    try checkTag("createCS", f(dev, bytecode.ptr, bytecode.len, null, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createBlendState(dev: *ComObj, desc: *const D3D11_BLEND_DESC) !*ComObj {
    const Fn = *const fn (*ComObj, *const D3D11_BLEND_DESC, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[20]);
    var out: ?*ComObj = null;
    try checkTag("createBlendState", f(dev, desc, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createRasterizerState(dev: *ComObj, desc: *const D3D11_RASTERIZER_DESC) !*ComObj {
    const Fn = *const fn (*ComObj, *const D3D11_RASTERIZER_DESC, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[22]);
    var out: ?*ComObj = null;
    try checkTag("createRasterizerState", f(dev, desc, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createSamplerState(dev: *ComObj, desc: *const D3D11_SAMPLER_DESC) !*ComObj {
    const Fn = *const fn (*ComObj, *const D3D11_SAMPLER_DESC, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[23]);
    var out: ?*ComObj = null;
    try checkTag("createSamplerState", f(dev, desc, &out));
    return out orelse return error.D3D11Failed;
}

pub fn createQuery(dev: *ComObj, desc: *const D3D11_QUERY_DESC) !*ComObj {
    const Fn = *const fn (*ComObj, *const D3D11_QUERY_DESC, *?*ComObj) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(dev.vtbl[24]);
    var out: ?*ComObj = null;
    try checkTag("createQuery", f(dev, desc, &out));
    return out orelse return error.D3D11Failed;
}

// ID3D11DeviceContext methods
pub fn vsSetCB(ctx: *ComObj, start: u32, bufs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[7]);
    f(ctx, start, @intCast(bufs.len), bufs.ptr);
}

pub fn psSetSRVs(ctx: *ComObj, start: u32, srvs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[8]);
    f(ctx, start, @intCast(srvs.len), srvs.ptr);
}

pub fn psSetShader(ctx: *ComObj, ps: ?*ComObj) void {
    const Fn = *const fn (*ComObj, ?*ComObj, ?*const anyopaque, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[9]);
    f(ctx, ps, null, 0);
}

pub fn psSetSamplers(ctx: *ComObj, start: u32, samplers: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[10]);
    f(ctx, start, @intCast(samplers.len), samplers.ptr);
}

pub fn vsSetShader(ctx: *ComObj, vs: ?*ComObj) void {
    const Fn = *const fn (*ComObj, ?*ComObj, ?*const anyopaque, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[11]);
    f(ctx, vs, null, 0);
}

pub fn draw(ctx: *ComObj, vertex_count: u32, start_vertex: u32) void {
    const Fn = *const fn (*ComObj, u32, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[13]);
    f(ctx, vertex_count, start_vertex);
}

pub fn map(ctx: *ComObj, res: *ComObj, sub: u32, map_type: u32, flags: u32, out: *D3D11_MAPPED_SUBRESOURCE) !void {
    const Fn = *const fn (*ComObj, *ComObj, u32, u32, u32, *D3D11_MAPPED_SUBRESOURCE) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(ctx.vtbl[14]);
    try check(f(ctx, res, sub, map_type, flags, out));
}

pub fn unmap(ctx: *ComObj, res: *ComObj, sub: u32) void {
    const Fn = *const fn (*ComObj, *ComObj, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[15]);
    f(ctx, res, sub);
}

pub fn psSetCB(ctx: *ComObj, start: u32, bufs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[16]);
    f(ctx, start, @intCast(bufs.len), bufs.ptr);
}

pub fn drawInstanced(ctx: *ComObj, vertex_count: u32, instance_count: u32, start_vertex: u32, start_instance: u32) void {
    const Fn = *const fn (*ComObj, u32, u32, u32, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[21]);
    f(ctx, vertex_count, instance_count, start_vertex, start_instance);
}

pub fn iaSetTopology(ctx: *ComObj, topology: u32) void {
    const Fn = *const fn (*ComObj, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[24]);
    f(ctx, topology);
}

pub fn vsSetSRVs(ctx: *ComObj, start: u32, srvs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[25]);
    f(ctx, start, @intCast(srvs.len), srvs.ptr);
}

pub fn queryBegin(ctx: *ComObj, q: *ComObj) void {
    const Fn = *const fn (*ComObj, *ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[27]);
    f(ctx, q);
}

pub fn queryEnd(ctx: *ComObj, q: *ComObj) void {
    const Fn = *const fn (*ComObj, *ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[28]);
    f(ctx, q);
}

pub fn queryGetData(ctx: *ComObj, q: *ComObj, data: ?*anyopaque, size: u32, flags: u32) HRESULT {
    const Fn = *const fn (*ComObj, *ComObj, ?*anyopaque, u32, u32) callconv(.winapi) HRESULT;
    const f: Fn = @ptrCast(ctx.vtbl[29]);
    return f(ctx, q, data, size, flags);
}

pub fn omSetRenderTargets(ctx: *ComObj, rtvs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, ?[*]const ?*ComObj, ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[33]);
    f(ctx, @intCast(rtvs.len), if (rtvs.len == 0) null else rtvs.ptr, null);
}

pub fn omSetBlendState(ctx: *ComObj, state: ?*ComObj) void {
    const Fn = *const fn (*ComObj, ?*ComObj, ?*const [4]f32, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[35]);
    f(ctx, state, null, 0xFFFFFFFF);
}

pub fn dispatch(ctx: *ComObj, x: u32, y: u32, z: u32) void {
    const Fn = *const fn (*ComObj, u32, u32, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[41]);
    f(ctx, x, y, z);
}

pub fn rsSetState(ctx: *ComObj, state: ?*ComObj) void {
    const Fn = *const fn (*ComObj, ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[43]);
    f(ctx, state);
}

pub fn rsSetViewports(ctx: *ComObj, vps: []const D3D11_VIEWPORT) void {
    const Fn = *const fn (*ComObj, u32, [*]const D3D11_VIEWPORT) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[44]);
    f(ctx, @intCast(vps.len), vps.ptr);
}

pub fn rsSetScissorRects(ctx: *ComObj, rects: []const RECT) void {
    const Fn = *const fn (*ComObj, u32, [*]const RECT) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[45]);
    f(ctx, @intCast(rects.len), rects.ptr);
}

pub fn copySubresourceRegion(ctx: *ComObj, dst: *ComObj, dst_x: u32, dst_y: u32, src: *ComObj, box: *const D3D11_BOX) void {
    const Fn = *const fn (*ComObj, *ComObj, u32, u32, u32, u32, *ComObj, u32, *const D3D11_BOX) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[46]);
    f(ctx, dst, 0, dst_x, dst_y, 0, src, 0, box);
}

pub fn copyResource(ctx: *ComObj, dst: *ComObj, src: *ComObj) void {
    const Fn = *const fn (*ComObj, *ComObj, *ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[47]);
    f(ctx, dst, src);
}

pub fn updateSubresource(ctx: *ComObj, dst: *ComObj, box: ?*const D3D11_BOX, data: *const anyopaque, row_pitch: u32) void {
    const Fn = *const fn (*ComObj, *ComObj, u32, ?*const D3D11_BOX, *const anyopaque, u32, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[48]);
    f(ctx, dst, 0, box, data, row_pitch, 0);
}

pub fn clearRTV(ctx: *ComObj, rtv: *ComObj, color: [4]f32) void {
    const Fn = *const fn (*ComObj, *ComObj, *const [4]f32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[50]);
    f(ctx, rtv, &color);
}

pub fn csSetSRVs(ctx: *ComObj, start: u32, srvs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[67]);
    f(ctx, start, @intCast(srvs.len), srvs.ptr);
}

pub fn csSetUAVs(ctx: *ComObj, start: u32, uavs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj, ?*const u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[68]);
    f(ctx, start, @intCast(uavs.len), uavs.ptr, null);
}

pub fn csSetShader(ctx: *ComObj, cs: ?*ComObj) void {
    const Fn = *const fn (*ComObj, ?*ComObj, ?*const anyopaque, u32) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[69]);
    f(ctx, cs, null, 0);
}

pub fn csSetSamplers(ctx: *ComObj, start: u32, samplers: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[70]);
    f(ctx, start, @intCast(samplers.len), samplers.ptr);
}

pub fn csSetCB(ctx: *ComObj, start: u32, bufs: []const ?*ComObj) void {
    const Fn = *const fn (*ComObj, u32, u32, [*]const ?*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[71]);
    f(ctx, start, @intCast(bufs.len), bufs.ptr);
}

pub fn flush(ctx: *ComObj) void {
    const Fn = *const fn (*ComObj) callconv(.winapi) void;
    const f: Fn = @ptrCast(ctx.vtbl[111]);
    f(ctx);
}

pub const Library = if (builtin.os.tag == .windows) struct {
    handle: *anyopaque,
    extern "kernel32" fn LoadLibraryA([*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;

    pub fn open(name: [*:0]const u8) !Library {
        return .{ .handle = LoadLibraryA(name) orelse return error.MissingD3D11 };
    }
    pub fn lookup(self: Library, comptime T: type, name: [*:0]const u8) ?T {
        const ptr = GetProcAddress(self.handle, name) orelse return null;
        return @ptrCast(@alignCast(ptr));
    }
    pub fn close(self: Library) void {
        _ = FreeLibrary(self.handle);
    }
} else struct {
    pub fn open(_: [*:0]const u8) !Library {
        return error.Unsupported;
    }
    pub fn lookup(_: Library, comptime _: type, _: [*:0]const u8) ?*const anyopaque {
        return null;
    }
    pub fn close(_: Library) void {}
};
