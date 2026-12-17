#pragma clang diagnostic ignored "-Wmissing-prototypes"
#pragma clang diagnostic ignored "-Wmissing-braces"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

template<typename T, size_t Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];

    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }

    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }

    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }

    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

struct ContCorner
{
    float r;
    float e;
    float eff;
    float cx;
    float cy;
};

struct Inst
{
    float4 rect;
    float4 radii;
    float4 inner;
    float4 color;
    float4 color2;
    float4 border;
    float4 grad;
    float4 uv;
    float4 clip;
    float4 clipRadii;
    float4 params;
    float4 transform0;
    float4 transform1;
    float4 transform2;
};

struct Frame
{
    float2 s;
    float3 c0;
    float3 c1;
    float3 c2;
    short persp;
};

struct Effect
{
    float4 rect;
    float4 radii;
    float4 p0;
    float4 p1;
    float4 p2;
    float4 p3;
    float4 p4;
    float4 area;
    float down;
    float4 transform0;
    float4 transform1;
    float4 transform2;
};

constant bool kContinuous_tmp [[function_constant(1)]];
constant bool kContinuous = is_function_constant_defined(kContinuous_tmp) ? kContinuous_tmp : true;
constant bool _741 = (!kContinuous);
constant bool kTransformed_tmp [[function_constant(0)]];
constant bool kTransformed = is_function_constant_defined(kTransformed_tmp) ? kTransformed_tmp : true;
constant bool _841 = (!kTransformed);
constant bool _950 = (!kTransformed);

struct Inst_1
{
    float4 rect;
    float4 radii;
    float4 inner;
    float4 color;
    float4 color2;
    float4 border;
    float4 grad;
    float4 uv;
    float4 clip;
    float4 clipRadii;
    float4 params;
    float4 transform0;
    float4 transform1;
    float4 transform2;
};

struct Insts
{
    Inst_1 insts[1];
};

struct Globals
{
    float4 globals;
};

constant bool kPlain_tmp [[function_constant(2)]];
constant bool kPlain = is_function_constant_defined(kPlain_tmp) ? kPlain_tmp : true;
constant bool kFill_tmp [[function_constant(3)]];
constant bool kFill = is_function_constant_defined(kFill_tmp) ? kFill_tmp : true;
constant bool kShadow_tmp [[function_constant(4)]];
constant bool kShadow = is_function_constant_defined(kShadow_tmp) ? kShadow_tmp : true;
constant bool kGlyph_tmp [[function_constant(5)]];
constant bool kGlyph = is_function_constant_defined(kGlyph_tmp) ? kGlyph_tmp : true;
constant bool kSubpixel_tmp [[function_constant(6)]];
constant bool kSubpixel = is_function_constant_defined(kSubpixel_tmp) ? kSubpixel_tmp : true;
constant bool kImage_tmp [[function_constant(7)]];
constant bool kImage = is_function_constant_defined(kImage_tmp) ? kImage_tmp : true;
constant bool _1580 = (kTransformed || kFill);
constant bool _1581 = (_1580 || kShadow);
constant bool _1582 = (_1581 || kGlyph);
constant bool _1583 = (_1582 || kSubpixel);
constant bool kGeneral = (_1583 || kImage);

struct ShaderUniforms
{
    float4 U0[4];
    float2 U1;
    float U2;
    float2 U3;
    float3 U4;
    float3 U5;
    float4 U6;
    float4 U7[5];
    float2 U8;
    float U9;
    float U10;
    float4 U11;
    float4 U12;
};

struct main0_out
{
    float4 fragColor [[color(0)]];
};

struct main0_in
{
    float2 vP [[user(locn0)]];
    float3 vWorld [[user(locn1)]];
    float2 vTex [[user(locn2)]];
    uint vInst [[user(locn3)]];
};

static inline __attribute__((always_inline))
Frame frameOf(thread const Inst& i, thread float4& gl_FragCoord, thread float3& vWorld)
{
    bool _849;
    if (!_841)
    {
        _849 = i.transform0.w < 0.5;
    }
    else
    {
        _849 = _841;
    }
    Frame f;
    if (_849)
    {
        f.s = gl_FragCoord.xy;
        f.c2 = float3(0.0);
        f.c1 = float3(0.0);
        f.c0 = float3(0.0);
        f.persp = short(false);
        return f;
    }
    f.persp = short(any(i.transform2.xy != float2(0.0)));
    float2 _875;
    if (bool(f.persp))
    {
        _875 = gl_FragCoord.xy;
    }
    else
    {
        _875 = vWorld.xy / float2(vWorld.z);
    }
    f.s = _875;
    float3 r0 = i.transform0.xyz;
    float3 r1 = i.transform1.xyz;
    float3 r2 = float3(i.transform2.xy, 1.0 - (2.0 * i.transform2.z));
    f.c0 = cross(r1, r2);
    f.c1 = cross(r2, r0);
    f.c2 = cross(r0, r1);
    return f;
}

static inline __attribute__((always_inline))
float2 F9(constant ShaderUniforms& shaderUniforms)
{
    return shaderUniforms.U0[0].xy;
}

static inline __attribute__((always_inline))
float2 F0(thread spvUnsafeArray<float4, 5>& shaderInstance, constant ShaderUniforms& shaderUniforms)
{
    if (shaderInstance[4].w > 0.0)
    {
        return shaderInstance[4].yz;
    }
    return shaderUniforms.U1;
}

static inline __attribute__((always_inline))
float4 F10(float2 _1624, constant ShaderUniforms& shaderUniforms, texture2d<float> T0, sampler T0Smplr)
{
    float2 _1625 = _1624;
    float2 _1626 = float2(0.0);
    _1626 = step(float2(0.0), _1625) - step(shaderUniforms.U0[0].xy, _1625);
    int2 _1639 = int2(T0.get_width(), T0.get_height());
    float2 _1641 = floor(_1625);
    bool2 _1642 = _1641 >= float2(0.0);
    bool2 _1644 = _1641 < float2(_1639);
    return (select(float4(0.0), T0.read(uint2(max(min(int2(_1641), (_1639 - int2(1))), int2(0))), 0), bool4(all(bool2(_1642.x && _1644.x, _1642.y && _1644.y)))) * float4(_1626.x)) * float4(_1626.y);
}

static inline __attribute__((always_inline))
float4 F13(float2 _1666, constant ShaderUniforms& shaderUniforms, texture2d<float> T1, sampler T1Smplr)
{
    float2 _1667 = _1666;
    float2 _1668 = float2(0.0);
    _1668 = step(float2(0.0), _1667) - step(shaderUniforms.U0[1].xy, _1667);
    int2 _1680 = int2(T1.get_width(), T1.get_height());
    float2 _1682 = floor(_1667);
    bool2 _1683 = _1682 >= float2(0.0);
    bool2 _1685 = _1682 < float2(_1680);
    return (select(float4(0.0), T1.read(uint2(max(min(int2(_1682), (_1680 - int2(1))), int2(0))), 0), bool4(all(bool2(_1683.x && _1685.x, _1683.y && _1685.y)))) * float4(_1668.x)) * float4(_1668.y);
}

static inline __attribute__((always_inline))
float4 shaderFragment(float4 _1704, float2 _1706, thread spvUnsafeArray<float4, 5>& shaderInstance, constant ShaderUniforms& shaderUniforms, texture2d<float> T0, sampler T0Smplr, texture2d<float> T1, sampler T1Smplr)
{
    float4 _1705 = _1704;
    float2 _1707 = _1706;
    float _1708 = 0.0;
    float2 _1710 = float2(0.0);
    float4 _1711 = float4(0.0);
    _1708 = length(_1707 - shaderUniforms.U8);
    _1710 = _1707 * (F9(shaderUniforms) / F0(shaderInstance, shaderUniforms));
    if ((shaderUniforms.U9 > 1.0) && (_1708 <= (shaderUniforms.U9 - 30.0)))
    {
        return F10(_1710, shaderUniforms, T0, T0Smplr);
    }
    if ((shaderUniforms.U9 <= 1.0) || (_1708 >= (shaderUniforms.U9 + 2.5)))
    {
        return F13(_1710, shaderUniforms, T1, T1Smplr);
    }
    _1711 = F10(_1710, shaderUniforms, T0, T0Smplr);
    if (_1708 > (shaderUniforms.U9 - 14.0))
    {
        float4 _1760 = float4(0.0);
        float _1761 = 0.0;
        _1760 = F13(_1710, shaderUniforms, T1, T1Smplr);
        _1761 = precise::clamp((_1708 - (shaderUniforms.U9 - 14.0)) / 14.0, 0.0, 1.0);
        _1711 = mix(_1711, _1760, float4(_1761));
    }
    if ((shaderUniforms.U10 > 0.02999999932944774627685546875) && (shaderUniforms.U9 > 6.0))
    {
        float4 _1787 = float4(0.0);
        float4 _1788 = float4(0.0);
        float4 _1789 = float4(0.0);
        _1787 = float4(shaderUniforms.U11.xyz * float3(shaderUniforms.U11.w), shaderUniforms.U11.w);
        _1788 = float4(shaderUniforms.U12.xyz * float3(shaderUniforms.U12.w), shaderUniforms.U12.w);
        _1789 = float4(0.0);
        if (_1708 < (shaderUniforms.U9 - 2.2000000476837158203125))
        {
            float _1824 = 0.0;
            _1824 = precise::clamp((_1708 - (shaderUniforms.U9 - 30.0)) / 27.799999237060546875, 0.0, 1.0);
            _1789 = _1788 * float4(_1824);
        }
        else
        {
            if (_1708 < shaderUniforms.U9)
            {
                float _1844 = 0.0;
                _1844 = precise::clamp((_1708 - (shaderUniforms.U9 - 2.2000000476837158203125)) / 2.2000000476837158203125, 0.0, 1.0);
                _1789 = mix(_1788, _1787, float4(_1844));
            }
            else
            {
                float _1857 = 0.0;
                _1857 = precise::clamp(((shaderUniforms.U9 + 2.5) - _1708) / 2.5, 0.0, 1.0);
                _1789 = _1787 * float4(_1857);
            }
        }
        return _1789 + (_1711 * float4(1.0 - _1789.w));
    }
    return _1711;
}

static inline __attribute__((always_inline))
float4 effect(thread const float2& p, thread const Effect& e, thread spvUnsafeArray<float4, 5>& shaderInstance, constant ShaderUniforms& shaderUniforms, texture2d<float> T0, sampler T0Smplr, texture2d<float> T1, sampler T1Smplr)
{
    bool _1884 = e.p4.z > 1.5;
    bool4 _1885 = bool4(_1884);
    shaderInstance[0] = select(float4(0.0), e.p0, _1885);
    shaderInstance[1] = select(float4(0.0), e.p1, _1885);
    shaderInstance[2] = select(float4(0.0), e.p2, _1885);
    shaderInstance[3] = select(float4(0.0), e.p3, _1885);
    shaderInstance[4] = select(float4(0.0), float4(e.p4.wxy, 1.0), _1885);
    return shaderFragment(float4(p, 0.0, 1.0), (p - select(e.rect.xy, e.p4.xy, bool2((e.p4.z > 0.5) && (!_1884)))) / float2(shaderUniforms.U2), shaderInstance, shaderUniforms, T0, T0Smplr, T1, T1Smplr);
}

static inline __attribute__((always_inline))
ContCorner contCorner(thread const float& r, thread const float& rh, thread const float& rv, thread const float& w, thread const float& h)
{
    ContCorner c;
    c.r = r;
    c.e = 1.52866494655609130859375 * r;
    c.cx = fast::clamp((1.52866494655609130859375 - (w / fast::max(r + rh, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    c.cy = fast::clamp((1.52866494655609130859375 - (h / fast::max(r + rv, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    c.eff = c.e + ((r - c.e) * fast::max(c.cx, c.cy));
    return c;
}

static inline __attribute__((always_inline))
float contDist(thread const ContCorner& c, thread const float& u, thread const float& v)
{
    float2 a = fast::max(float2(0.0), float2(1.0) - (float2(u, v) / float2(c.e)));
    float l = length(a);
    float hi = fast::max(a.x, a.y);
    float _281;
    if (hi > 0.0)
    {
        _281 = fast::min(fast::min(a.x, a.y) / hi, 1.0);
    }
    else
    {
        _281 = 0.0;
    }
    float rho = _281;
    float p = ((((((((-0.9260540008544921875) * rho) + 3.1560099124908447265625) * rho) - 3.6412200927734375) * rho) + 1.26803004741668701171875) * rho) + 0.2685309946537017822265625;
    float f1 = (l + 1.0) - (1.0 / (1.0 - (((rho * rho) * fast::min(l, 1.0)) * p)));
    float f2 = (length(fast::max(float2(0.0), (a * 1.52866494655609130859375) - float2(0.528665006160736083984375))) * 0.6541659832000732421875) + 0.3458339869976043701171875;
    float s = (a.y > a.x) ? 1.0 : (-1.0);
    float w = fast::clamp((0.5 - s) + (s * rho), 0.0, 1.0);
    float fx = f1 + ((f2 - f1) * c.cx);
    float fy = f1 + ((f2 - f1) * c.cy);
    return fast::min(fast::max(c.eff - u, c.eff - v), 0.0) + (c.e * ((fx + ((fy - fx) * w)) - 1.0));
}

static inline __attribute__((always_inline))
float contValue(thread const float2& p, thread const float4& rect, thread const spvUnsafeArray<ContCorner, 4>& c, thread bool& curved)
{
    float4 d = float4(p - rect.xy, (rect.xy + rect.zw) - p);
    float4 u = d.xzzx;
    float4 v = d.yyww;
    float value = fast::max(fast::max(-d.x, -d.y), fast::max(-d.z, -d.w));
    curved = false;
    for (int i = 0; i < 4; i++)
    {
        bool _474 = c[i].r > 0.0;
        bool _484;
        if (_474)
        {
            _484 = u[i] < c[i].e;
        }
        else
        {
            _484 = _474;
        }
        bool _494;
        if (_484)
        {
            _494 = v[i] < c[i].e;
        }
        else
        {
            _494 = _484;
        }
        if (_494)
        {
            ContCorner param = c[i];
            float param_1 = u[i];
            float param_2 = v[i];
            value = fast::max(value, contDist(param, param_1, param_2));
            curved = true;
        }
    }
    return value;
}

static inline __attribute__((always_inline))
float areaCoverage(thread const float2& p, thread const float4& rect)
{
    float2 c = fast::clamp(fast::min(rect.xy + rect.zw, p + float2(0.5)) - fast::max(rect.xy, p - float2(0.5)), float2(0.0), float2(1.0));
    return c.x * c.y;
}

static inline __attribute__((always_inline))
float contCoverage(thread const float2& p, thread const float4& rect, thread const float4& r)
{
    float param = r.x;
    float param_1 = r.y;
    float param_2 = r.w;
    float param_3 = rect.z;
    float param_4 = rect.w;
    float param_5 = r.y;
    float param_6 = r.x;
    float param_7 = r.z;
    float param_8 = rect.z;
    float param_9 = rect.w;
    float param_10 = r.z;
    float param_11 = r.w;
    float param_12 = r.y;
    float param_13 = rect.z;
    float param_14 = rect.w;
    float param_15 = r.w;
    float param_16 = r.z;
    float param_17 = r.x;
    float param_18 = rect.z;
    float param_19 = rect.w;
    spvUnsafeArray<ContCorner, 4> _583 = spvUnsafeArray<ContCorner, 4>({ contCorner(param, param_1, param_2, param_3, param_4), contCorner(param_5, param_6, param_7, param_8, param_9), contCorner(param_10, param_11, param_12, param_13, param_14), contCorner(param_15, param_16, param_17, param_18, param_19) });
    spvUnsafeArray<ContCorner, 4> c = _583;
    float2 param_20 = p;
    float4 param_21 = rect;
    spvUnsafeArray<ContCorner, 4> param_22 = c;
    bool param_23;
    float _593 = contValue(param_20, param_21, param_22, param_23);
    bool curved = param_23;
    float d = _593;
    if (!curved)
    {
        float2 param_24 = p;
        float4 param_25 = rect;
        return areaCoverage(param_24, param_25);
    }
    if (abs(d) > 2.0)
    {
        return float(d < 0.0);
    }
    float2 param_26 = p + float2(0.0625, 0.0);
    float4 param_27 = rect;
    spvUnsafeArray<ContCorner, 4> param_28 = c;
    bool param_29;
    float _627 = contValue(param_26, param_27, param_28, param_29);
    bool ignored = param_29;
    float dx = _627;
    float2 param_30 = p + float2(0.0, 0.0625);
    float4 param_31 = rect;
    spvUnsafeArray<ContCorner, 4> param_32 = c;
    bool param_33;
    float _639 = contValue(param_30, param_31, param_32, param_33);
    ignored = param_33;
    float dy = _639;
    return fast::clamp(0.5 - ((d * 0.0625) / fast::max(abs(dx - d) + abs(dy - d), 9.9999999747524270787835121154785e-07)), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float sdRoundRect(thread const float2& p, thread const float4& rect, thread const float4& radii)
{
    float2 h = rect.zw * 0.5;
    float2 q = (p - rect.xy) - h;
    float _145;
    if (q.x < 0.0)
    {
        float _152;
        if (q.y < 0.0)
        {
            _152 = radii.x;
        }
        else
        {
            _152 = radii.w;
        }
        _145 = _152;
    }
    else
    {
        float _166;
        if (q.y < 0.0)
        {
            _166 = radii.y;
        }
        else
        {
            _166 = radii.z;
        }
        _145 = _166;
    }
    float r = _145;
    float2 a = (abs(q) - h) + float2(r);
    return (length(fast::max(a, float2(0.0))) + fast::min(fast::max(a.x, a.y), 0.0)) - r;
}

static inline __attribute__((always_inline))
float coverage(thread const float& d)
{
    return fast::clamp(0.5 - d, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float rectCoverage(thread const float2& p, thread const float4& rect, thread const float4& radii)
{
    bool _666;
    if (kContinuous)
    {
        _666 = any(radii < float4(0.0));
    }
    else
    {
        _666 = kContinuous;
    }
    if (_666)
    {
        float2 param = p;
        float4 param_1 = rect;
        float4 param_2 = -radii;
        return contCoverage(param, param_1, param_2);
    }
    float2 q = (p - rect.xy) - (rect.zw * 0.5);
    float _691;
    if (q.x < 0.0)
    {
        float _697;
        if (q.y < 0.0)
        {
            _697 = radii.x;
        }
        else
        {
            _697 = radii.w;
        }
        _691 = _697;
    }
    else
    {
        float _710;
        if (q.y < 0.0)
        {
            _710 = radii.y;
        }
        else
        {
            _710 = radii.z;
        }
        _691 = _710;
    }
    float r = _691;
    if (r > 0.0)
    {
        float2 param_3 = p;
        float4 param_4 = rect;
        float4 param_5 = radii;
        float param_6 = sdRoundRect(param_3, param_4, param_5);
        return coverage(param_6);
    }
    float2 param_7 = p;
    float4 param_8 = rect;
    return areaCoverage(param_7, param_8);
}

static inline __attribute__((always_inline))
float2 localOf(thread const Frame& f, thread const float2& s)
{
    float3 q = ((f.c0 * s.x) + (f.c1 * s.y)) + f.c2;
    return q.xy / float2(q.z);
}

static inline __attribute__((always_inline))
float localValue(thread const float2& p, thread const float4& rect, thread float4& r)
{
    bool _749;
    if (!_741)
    {
        _749 = !any(r < float4(0.0));
    }
    else
    {
        _749 = _741;
    }
    if (_749)
    {
        float2 param = p;
        float4 param_1 = rect;
        float4 param_2 = r;
        return sdRoundRect(param, param_1, param_2);
    }
    r = abs(r);
    float param_3 = r.x;
    float param_4 = r.y;
    float param_5 = r.w;
    float param_6 = rect.z;
    float param_7 = rect.w;
    float param_8 = r.y;
    float param_9 = r.x;
    float param_10 = r.z;
    float param_11 = rect.z;
    float param_12 = rect.w;
    float param_13 = r.z;
    float param_14 = r.w;
    float param_15 = r.y;
    float param_16 = rect.z;
    float param_17 = rect.w;
    float param_18 = r.w;
    float param_19 = r.z;
    float param_20 = r.x;
    float param_21 = rect.z;
    float param_22 = rect.w;
    spvUnsafeArray<ContCorner, 4> _827 = spvUnsafeArray<ContCorner, 4>({ contCorner(param_3, param_4, param_5, param_6, param_7), contCorner(param_8, param_9, param_10, param_11, param_12), contCorner(param_13, param_14, param_15, param_16, param_17), contCorner(param_18, param_19, param_20, param_21, param_22) });
    spvUnsafeArray<ContCorner, 4> c = _827;
    float2 param_23 = p;
    float4 param_24 = rect;
    spvUnsafeArray<ContCorner, 4> param_25 = c;
    bool param_26;
    float _836 = contValue(param_23, param_24, param_25, param_26);
    bool curved = param_26;
    return _836;
}

static inline __attribute__((always_inline))
float localCoverage(thread float2& p, thread const float4& rect, thread const float4& radii, thread const float& affine, thread const Frame& fr, thread float2& gDx, thread float2& gDy)
{
    if (_950 || (affine < 0.5))
    {
        float2 param = p;
        float4 param_1 = rect;
        float4 param_2 = radii;
        return rectCoverage(param, param_1, param_2);
    }
    float2 dx = gDx;
    float2 dy = gDy;
    if (bool(fr.persp))
    {
        Frame param_3 = fr;
        float2 param_4 = fr.s;
        p = localOf(param_3, param_4);
        Frame param_5 = fr;
        float2 param_6 = fr.s + float2(0.5);
        dx = localOf(param_5, param_6) - p;
        Frame param_7 = fr;
        float2 param_8 = fr.s + float2(0.5, -0.5);
        dy = localOf(param_7, param_8) - p;
        float reach = fast::max(abs(dx.x) + abs(dx.y), abs(dy.x) + abs(dy.y)) * 2.0;
        float2 param_9 = p;
        float4 param_10 = rect;
        float4 param_11 = radii;
        float _1026 = localValue(param_9, param_10, param_11);
        float d = _1026;
        if (d < (-reach))
        {
            return 1.0;
        }
        if (d > reach)
        {
            return 0.0;
        }
        float n = 0.0;
        for (int y = 0; y < 4; y++)
        {
            for (int x = 0; x < 4; x++)
            {
                Frame param_12 = fr;
                float2 param_13 = fr.s + float2(((float(x) + 0.5) / 4.0) - 0.5, ((float(y) + 0.5) / 4.0) - 0.5);
                float2 q = localOf(param_12, param_13);
                float2 param_14 = q;
                float4 param_15 = rect;
                float4 param_16 = radii;
                float _1083 = localValue(param_14, param_15, param_16);
                n += float(_1083 <= 0.0);
            }
        }
        return n / 16.0;
    }
    float2 a = (dx + dy) * 0.5;
    float2 b = (dx - dy) * 0.5;
    float reach_1 = fast::max(abs(a.x) + abs(a.y), abs(b.x) + abs(b.y)) * 2.0;
    float2 param_17 = p;
    float4 param_18 = rect;
    float4 param_19 = radii;
    float _1130 = localValue(param_17, param_18, param_19);
    float d_1 = _1130;
    if (d_1 < (-reach_1))
    {
        return 1.0;
    }
    if (d_1 > reach_1)
    {
        return 0.0;
    }
    float n_1 = 0.0;
    for (int y_1 = 0; y_1 < 4; y_1++)
    {
        for (int x_1 = 0; x_1 < 4; x_1++)
        {
            float2 q_1 = (p + (dx * (((float(x_1) + 0.5) / 4.0) - 0.5))) + (dy * (((float(y_1) + 0.5) / 4.0) - 0.5));
            float2 param_20 = q_1;
            float4 param_21 = rect;
            float4 param_22 = radii;
            float _1185 = localValue(param_20, param_21, param_22);
            n_1 += float(_1185 <= 0.0);
        }
    }
    return n_1 / 16.0;
}

static inline __attribute__((always_inline))
float4 sampleLocal(texture2d<float> t, sampler tSmplr, thread float2& uv, thread const float4& src, thread const float& affine)
{
    if (kTransformed && (affine > 0.5))
    {
        float2 halfPixel = float2(0.5) / float2(int2(t.get_width(), t.get_height()));
        uv = fast::clamp(uv, src.xy + halfPixel, src.zw - halfPixel);
    }
    return t.sample(tSmplr, uv, level(0.0));
}

static inline __attribute__((always_inline))
float3 unpremul(thread const float4& c)
{
    float3 _1308;
    if (c.w > 0.0)
    {
        _1308 = c.xyz / float3(c.w);
    }
    else
    {
        _1308 = float3(0.0);
    }
    return _1308;
}

static inline __attribute__((always_inline))
float textCoverage(thread float& a, thread const float3& c, thread const float& contrast, thread const float& boost, thread const float4& g)
{
    float k = (contrast * fast::clamp(3.0 - (4.0 * dot(c, float3(0.300000011920928955078125, 0.589999973773956298828125, 0.10999999940395355224609375))), 0.0, 1.0)) + boost;
    a = (a * (k + 1.0)) / ((a * k) + 1.0);
    float f = dot(c, float3(0.25, 0.5, 0.25));
    return fast::clamp(a + ((a * (1.0 - a)) * ((((g.x * f) + g.y) * a) + ((g.z * f) + g.w))), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float clipCoverage(thread const Inst& i, thread float4& gl_FragCoord, thread float3& vWorld, thread float2& gDx, thread float2& gDy, thread float2& gP, texture2d<float> uClipMask, sampler uClipMaskSmplr)
{
    if (i.transform1.w > 2.5)
    {
        return 1.0;
    }
    Inst param = i;
    Frame fr = frameOf(param, gl_FragCoord, vWorld);
    float2 world = fr.s;
    if (i.transform1.w < 0.5)
    {
        float2 param_1 = world;
        float4 param_2 = i.clip;
        float4 param_3 = i.clipRadii;
        return rectCoverage(param_1, param_2, param_3);
    }
    if (i.transform1.w > 1.5)
    {
        float2 param_4 = gP;
        float4 param_5 = i.clip;
        float4 param_6 = float4(0.0);
        float param_7 = i.transform0.w;
        Frame param_8 = fr;
        float _1247 = localCoverage(param_4, param_5, param_6, param_7, param_8, gDx, gDy);
        return _1247 * uClipMask.sample(uClipMaskSmplr, ((world - i.clipRadii.xy) / i.clipRadii.zw), level(0.0)).w;
    }
    return uClipMask.sample(uClipMaskSmplr, ((world - i.clip.xy) / i.clip.zw), level(0.0)).w;
}

fragment main0_out main0(main0_in in [[stage_in]], const device Insts& _1384 [[buffer(0)]], constant ShaderUniforms& shaderUniforms [[buffer(1)]], texture2d<float> uClipMask [[texture(0)]], texture2d<float> uMask [[texture(1)]], texture2d<float> T0 [[texture(2)]], texture2d<float> T1 [[texture(3)]], sampler uClipMaskSmplr [[sampler(0)]], sampler uMaskSmplr [[sampler(1)]], sampler T0Smplr [[sampler(2)]], sampler T1Smplr [[sampler(3)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    Inst i;
    i.rect = _1384.insts[in.vInst].rect;
    i.radii = _1384.insts[in.vInst].radii;
    i.inner = _1384.insts[in.vInst].inner;
    i.color = _1384.insts[in.vInst].color;
    i.color2 = _1384.insts[in.vInst].color2;
    i.border = _1384.insts[in.vInst].border;
    i.grad = _1384.insts[in.vInst].grad;
    i.uv = _1384.insts[in.vInst].uv;
    i.clip = _1384.insts[in.vInst].clip;
    i.clipRadii = _1384.insts[in.vInst].clipRadii;
    i.params = _1384.insts[in.vInst].params;
    i.transform0 = _1384.insts[in.vInst].transform0;
    i.transform1 = _1384.insts[in.vInst].transform1;
    i.transform2 = _1384.insts[in.vInst].transform2;
    float2 gDx = dfdx(in.vP);
    float2 gDy = dfdy(in.vP);
    float2 gP;
    float2 _1432;
    spvUnsafeArray<float4, 5> shaderInstance;
    if (i.transform0.w < 0.5)
    {
        _1432 = gl_FragCoord.xy;
    }
    else
    {
        _1432 = in.vP;
    }
    gP = _1432;
    Inst param = i;
    Frame fr = frameOf(param, gl_FragCoord, in.vWorld);
    float2 p = gP;
    Effect e = Effect{ i.rect, abs(i.radii), i.inner, i.color, i.color2, i.border, i.grad, i.uv, i.params.z, i.transform0, i.transform1, i.transform2 };
    if (i.params.y > 0.5)
    {
        float2 param_1 = p;
        Effect param_2 = e;
        float4 _1483 = effect(param_1, param_2, shaderInstance, shaderUniforms, T0, T0Smplr, T1, T1Smplr);
        float4 c = _1483;
        float _1488;
        if (i.transform0.w > 0.5)
        {
            float2 param_3 = p;
            float4 param_4 = i.rect;
            float4 param_5 = float4(0.0);
            float param_6 = 1.0;
            Frame param_7 = fr;
            float _1500 = localCoverage(param_3, param_4, param_5, param_6, param_7, gDx, gDy);
            _1488 = _1500;
        }
        else
        {
            _1488 = 1.0;
        }
        float glyphCov = _1488;
        float2 param_8 = in.vTex;
        float4 param_9 = i.uv;
        float param_10 = i.transform0.w;
        float4 _1516 = sampleLocal(uMask, uMaskSmplr, param_8, param_9, param_10);
        float4 param_11 = c;
        float param_12 = _1516.x;
        float3 param_13 = unpremul(param_11);
        float param_14 = i.inner.x;
        float param_15 = i.inner.y;
        float4 param_16 = i.radii;
        float _1532 = textCoverage(param_12, param_13, param_14, param_15, param_16);
        Inst param_17 = i;
        out.fragColor = c * (((_1532 * glyphCov) * clipCoverage(param_17, gl_FragCoord, in.vWorld, gDx, gDy, gP, uClipMask, uClipMaskSmplr)) * i.params.w);
    }
    else
    {
        float2 param_18 = p;
        Effect param_19 = e;
        float4 _1548 = effect(param_18, param_19, shaderInstance, shaderUniforms, T0, T0Smplr, T1, T1Smplr);
        float2 param_20 = p;
        float4 param_21 = i.rect;
        float4 param_22 = i.radii;
        float param_23 = i.transform0.w;
        Frame param_24 = fr;
        float _1562 = localCoverage(param_20, param_21, param_22, param_23, param_24, gDx, gDy);
        Inst param_25 = i;
        out.fragColor = _1548 * ((_1562 * clipCoverage(param_25, gl_FragCoord, in.vWorld, gDx, gDy, gP, uClipMask, uClipMaskSmplr)) * i.params.w);
    }
    return out;
}
