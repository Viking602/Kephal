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

struct _22
{
    float _m0;
    float _m1;
    float _m2;
    float _m3;
    float _m4;
};

struct _71
{
    float4 _m0;
    float4 _m1;
    float4 _m2;
    float4 _m3;
    float4 _m4;
    float4 _m5;
    float4 _m6;
    float4 _m7;
    float4 _m8;
    float4 _m9;
    float4 _m10;
    float4 _m11;
    float4 _m12;
    float4 _m13;
};

struct _74
{
    float2 _m0;
    float3 _m1;
    float3 _m2;
    float3 _m3;
    short _m4;
};

struct _120
{
    float4 _m0;
    float4 _m1;
    float4 _m2;
    float4 _m3;
    float4 _m4;
    float4 _m5;
    float4 _m6;
    float4 _m7;
    float _m8;
    float4 _m9;
    float4 _m10;
    float4 _m11;
};

constant bool _675_tmp [[function_constant(1)]];
constant bool _675 = is_function_constant_defined(_675_tmp) ? _675_tmp : true;
constant bool _758 = (!_675);
constant bool _857_tmp [[function_constant(0)]];
constant bool _857 = is_function_constant_defined(_857_tmp) ? _857_tmp : true;
constant bool _858 = (!_857);
constant bool _967 = (!_857);

struct _1682
{
    float4 _m0;
    float4 _m1;
    float4 _m2;
    float4 _m3;
    float4 _m4;
    float4 _m5;
    float4 _m6;
    float4 _m7;
    float4 _m8;
    float4 _m9;
    float4 _m10;
    float4 _m11;
    float4 _m12;
    float4 _m13;
};

struct _1684
{
    _1682 _m0[1];
};

struct _1870
{
    float4 _m0;
};

constant bool _1873_tmp [[function_constant(2)]];
constant bool _1873 = is_function_constant_defined(_1873_tmp) ? _1873_tmp : true;
constant bool _1874_tmp [[function_constant(3)]];
constant bool _1874 = is_function_constant_defined(_1874_tmp) ? _1874_tmp : true;
constant bool _1875_tmp [[function_constant(4)]];
constant bool _1875 = is_function_constant_defined(_1875_tmp) ? _1875_tmp : true;
constant bool _1876_tmp [[function_constant(5)]];
constant bool _1876 = is_function_constant_defined(_1876_tmp) ? _1876_tmp : true;
constant bool _1877_tmp [[function_constant(6)]];
constant bool _1877 = is_function_constant_defined(_1877_tmp) ? _1877_tmp : true;
constant bool _1878_tmp [[function_constant(7)]];
constant bool _1878 = is_function_constant_defined(_1878_tmp) ? _1878_tmp : true;
constant bool _1879 = (_857 || _1874);
constant bool _1880 = (_1879 || _1875);
constant bool _1881 = (_1880 || _1876);
constant bool _1882 = (_1881 || _1877);
constant bool _1883 = (_1882 || _1878);

struct main0_out
{
    float4 m_1803 [[color(0)]];
};

struct main0_in
{
    float2 m_1723 [[user(locn0)]];
    float3 m_899 [[user(locn1)]];
    float2 m_1806 [[user(locn2)]];
    uint m_1688 [[user(locn3)]];
};

static inline __attribute__((always_inline))
_74 _77(thread const _71& _76, thread float4& gl_FragCoord, thread float3& _899)
{
    bool _866;
    if (!_858)
    {
        _866 = _76._m11.w < 0.5;
    }
    else
    {
        _866 = _858;
    }
    _74 _869;
    if (_866)
    {
        _869._m0 = gl_FragCoord.xy;
        _869._m3 = float3(0.0);
        _869._m2 = float3(0.0);
        _869._m1 = float3(0.0);
        _869._m4 = short(false);
        return _869;
    }
    _869._m4 = short(any(_76._m13.xy != float2(0.0)));
    float2 _892;
    if (bool(_869._m4))
    {
        _892 = gl_FragCoord.xy;
    }
    else
    {
        _892 = _899.xy / float2(_899.z);
    }
    _869._m0 = _892;
    float3 _909 = _76._m11.xyz;
    float3 _913 = _76._m12.xyz;
    float3 _918 = float3(_76._m13.xy, 1.0 - (2.0 * _76._m13.z));
    _869._m1 = cross(_913, _918);
    _869._m2 = cross(_918, _909);
    _869._m3 = cross(_909, _913);
    return _869;
}

static inline __attribute__((always_inline))
float2 _125(thread const _120& _123, thread const float2& _124)
{
    float3 _1393 = float3(dot(_123._m9.xyz, float3(_124, 1.0)), dot(_123._m10.xyz, float3(_124, 1.0)), dot(float3(_123._m11.xy, 1.0 - (2.0 * _123._m11.z)), float3(_124, 1.0)));
    return _1393.xy / float2(_1393.z);
}

static inline __attribute__((always_inline))
float4 _133(thread const int2& _131, thread const int2& _132, texture2d<float> _1435, sampler _1435Smplr)
{
    return _1435.read(uint2(clamp(_131, int2(0), _132 - int2(1))), 0);
}

static inline __attribute__((always_inline))
float4 _138(thread const _120& _136, thread float2& _137, texture2d<float> _1435, sampler _1435Smplr)
{
    _120 _1447 = _136;
    float2 _1449 = _137;
    _137 = _125(_1447, _1449);
    float2 _1452 = ((_137 - _136._m7.xy) / float2(_136._m8)) - float2(0.5);
    float2 _1465 = floor(_1452);
    float2 _1468 = _1452 - _1465;
    int2 _1472 = int2(_1465);
    int2 _1475 = int2(_136._m7.zw);
    int2 _1481 = _1472;
    int2 _1483 = _1475;
    int2 _1493 = _1472 + int2(1, 0);
    int2 _1494 = _1475;
    float4 _1480 = (_133(_1481, _1483, _1435, _1435Smplr) * (1.0 - _1468.x)) + (_133(_1493, _1494, _1435, _1435Smplr) * _1468.x);
    int2 _1505 = _1472 + int2(0, 1);
    int2 _1506 = _1475;
    int2 _1516 = _1472 + int2(1);
    int2 _1517 = _1475;
    float4 _1501 = (_133(_1505, _1506, _1435, _1435Smplr) * (1.0 - _1468.x)) + (_133(_1516, _1517, _1435, _1435Smplr) * _1468.x);
    return (_1480 * (1.0 - _1468.y)) + (_1501 * _1468.y);
}

static inline __attribute__((always_inline))
float4 _143(thread const float2& _141, thread const _120& _142, texture2d<float> _1435, sampler _1435Smplr)
{
    float2 _1536 = _142._m2.zw - _142._m2.xy;
    float _1544 = (_1536.x * _1536.x) + (_1536.y * _1536.y);
    float _1556 = 0.0;
    if (_1544 > 0.0)
    {
        _1556 = fast::clamp((((_141.x - _142._m2.x) * _1536.x) + ((_141.y - _142._m2.y) * _1536.y)) / fast::max(_1544, 9.9999997473787516355514526367188e-05), 0.0, 1.0);
    }
    float _1583 = (_142._m3.x * (1.0 - _1556)) + (_142._m3.y * _1556);
    float _1594 = fast::clamp((_1583 - _142._m3.z) / (_142._m3.w - _142._m3.z), 0.0, 1.0);
    if (_1594 <= 0.0)
    {
        return float4(0.0);
    }
    _120 _1612 = _142;
    float2 _1614 = _141;
    float4 _1616 = _138(_1612, _1614, _1435, _1435Smplr);
    float4 _1611 = _1616;
    float _1617 = ((0.2125999927520751953125 * _1611.x) + (0.715200006961822509765625 * _1611.y)) + (0.072200000286102294921875 * _1611.z);
    float4 _1633 = _1611;
    float _1647 = _1611.w;
    float _1652 = _1611.w;
    float3 _1654 = fast::clamp((float3(_1617) + ((_1633.xyz - float3(_1617)) * (1.0 + _142._m4.x))) + float3(_142._m4.y * _1647), float3(0.0), float3(_1652));
    _1611.x = _1654.x;
    _1611.y = _1654.y;
    _1611.z = _1654.z;
    _1611 += ((float4(_142._m5.xyz, 1.0) - _1611) * _142._m4.z);
    return _1611 * _1594;
}

static inline __attribute__((always_inline))
_22 _29(thread const float& _24, thread const float& _25, thread const float& _26, thread const float& _27, thread const float& _28)
{
    _22 _224;
    _224._m0 = _24;
    _224._m1 = 1.52866494655609130859375 * _24;
    _224._m3 = fast::clamp((1.52866494655609130859375 - (_27 / fast::max(_24 + _25, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    _224._m4 = fast::clamp((1.52866494655609130859375 - (_28 / fast::max(_24 + _26, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    _224._m2 = _224._m1 + ((_24 - _224._m1) * fast::max(_224._m3, _224._m4));
    return _224;
}

static inline __attribute__((always_inline))
float _36(thread const _22& _33, thread const float& _34, thread const float& _35)
{
    float2 _275 = fast::max(float2(0.0), float2(1.0) - (float2(_34, _35) / float2(_33._m1)));
    float _286 = length(_275);
    float _289 = fast::max(_275.x, _275.y);
    float _298;
    if (_289 > 0.0)
    {
        _298 = fast::min(fast::min(_275.x, _275.y) / _289, 1.0);
    }
    else
    {
        _298 = 0.0;
    }
    float _295 = _298;
    float _311 = ((((((((-0.9260540008544921875) * _295) + 3.1560099124908447265625) * _295) - 3.6412200927734375) * _295) + 1.26803004741668701171875) * _295) + 0.2685309946537017822265625;
    float _329 = (_286 + 1.0) - (1.0 / (1.0 - (((_295 * _295) * fast::min(_286, 1.0)) * _311)));
    float _343 = (length(fast::max(float2(0.0), (_275 * 1.52866494655609130859375) - float2(0.528665006160736083984375))) * 0.6541659832000732421875) + 0.3458339869976043701171875;
    float _354 = (_275.y > _275.x) ? 1.0 : (-1.0);
    float _362 = fast::clamp((0.5 - _354) + (_354 * _295), 0.0, 1.0);
    float _370 = _329 + ((_343 - _329) * _33._m3);
    float _379 = _329 + ((_343 - _329) * _33._m4);
    return fast::min(fast::max(_33._m2 - _34, _33._m2 - _35), 0.0) + (_33._m1 * ((_370 + ((_379 - _370) * _362)) - 1.0));
}

static inline __attribute__((always_inline))
float _54(thread const float2& _50, thread const float4& _51, thread const spvUnsafeArray<_22, 4>& _52, thread bool& _53)
{
    float4 _439 = float4(_50 - _51.xy, (_51.xy + _51.zw) - _50);
    float4 _456 = _439.xzzx;
    float4 _459 = _439.yyww;
    float _462 = fast::max(fast::max(-_439.x, -_439.y), fast::max(-_439.z, -_439.w));
    _53 = false;
    for (int _480 = 0; _480 < 4; _480++)
    {
        bool _491 = _52[_480]._m0 > 0.0;
        bool _501;
        if (_491)
        {
            _501 = _456[_480] < _52[_480]._m1;
        }
        else
        {
            _501 = _491;
        }
        bool _511;
        if (_501)
        {
            _511 = _459[_480] < _52[_480]._m1;
        }
        else
        {
            _511 = _501;
        }
        if (_511)
        {
            _22 _518 = _52[_480];
            float _521 = _456[_480];
            float _524 = _459[_480];
            _462 = fast::max(_462, _36(_518, _521, _524));
            _53 = true;
        }
    }
    return _462;
}

static inline __attribute__((always_inline))
float _41(thread const float2& _39, thread const float4& _40)
{
    float2 _412 = fast::clamp(fast::min(_40.xy + _40.zw, _39 + float2(0.5)) - fast::max(_40.xy, _39 - float2(0.5)), float2(0.0), float2(1.0));
    return _412.x * _412.y;
}

static inline __attribute__((always_inline))
float _59(thread const float2& _56, thread const float4& _57, thread const float4& _58)
{
    float _536 = _58.x;
    float _539 = _58.y;
    float _542 = _58.w;
    float _545 = _57.z;
    float _548 = _57.w;
    float _552 = _58.y;
    float _555 = _58.x;
    float _558 = _58.z;
    float _561 = _57.z;
    float _564 = _57.w;
    float _568 = _58.z;
    float _571 = _58.w;
    float _574 = _58.y;
    float _577 = _57.z;
    float _580 = _57.w;
    float _584 = _58.w;
    float _587 = _58.z;
    float _590 = _58.x;
    float _593 = _57.z;
    float _596 = _57.w;
    spvUnsafeArray<_22, 4> _600 = spvUnsafeArray<_22, 4>({ _29(_536, _539, _542, _545, _548), _29(_552, _555, _558, _561, _564), _29(_568, _571, _574, _577, _580), _29(_584, _587, _590, _593, _596) });
    spvUnsafeArray<_22, 4> _535 = _600;
    float2 _603 = _56;
    float4 _605 = _57;
    spvUnsafeArray<_22, 4> _607 = _535;
    bool _609;
    float _610 = _54(_603, _605, _607, _609);
    bool _602 = _609;
    float _601 = _610;
    if (!_602)
    {
        float2 _616 = _56;
        float4 _618 = _57;
        return _41(_616, _618);
    }
    if (abs(_601) > 2.0)
    {
        return float(_601 < 0.0);
    }
    float2 _638 = _56 + float2(0.0625, 0.0);
    float4 _639 = _57;
    spvUnsafeArray<_22, 4> _641 = _535;
    bool _643;
    float _644 = _54(_638, _639, _641, _643);
    bool _637 = _643;
    float _632 = _644;
    float2 _650 = _56 + float2(0.0, 0.0625);
    float4 _651 = _57;
    spvUnsafeArray<_22, 4> _653 = _535;
    bool _655;
    float _656 = _54(_650, _651, _653, _655);
    _637 = _655;
    float _646 = _656;
    return fast::clamp(0.5 - ((_601 * 0.0625) / fast::max(abs(_632 - _601) + abs(_646 - _601), 9.9999999747524270787835121154785e-07)), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _15(thread const float2& _12, thread const float4& _13, thread const float4& _14)
{
    float2 _145 = _13.zw * 0.5;
    float2 _150 = (_12 - _13.xy) - _145;
    float _163;
    if (_150.x < 0.0)
    {
        float _170;
        if (_150.y < 0.0)
        {
            _170 = _14.x;
        }
        else
        {
            _170 = _14.w;
        }
        _163 = _170;
    }
    else
    {
        float _184;
        if (_150.y < 0.0)
        {
            _184 = _14.y;
        }
        else
        {
            _184 = _14.z;
        }
        _163 = _184;
    }
    float _157 = _163;
    float2 _195 = (abs(_150) - _145) + float2(_157);
    return (length(fast::max(_195, float2(0.0))) + fast::min(fast::max(_195.x, _195.y), 0.0)) - _157;
}

static inline __attribute__((always_inline))
float _20(thread const float& _19)
{
    return fast::clamp(0.5 - _19, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _64(thread const float2& _61, thread const float4& _62, thread const float4& _63)
{
    bool _683;
    if (_675)
    {
        _683 = any(_63 < float4(0.0));
    }
    else
    {
        _683 = _675;
    }
    if (_683)
    {
        float2 _688 = _61;
        float4 _690 = _62;
        float4 _692 = -_63;
        return _59(_688, _690, _692);
    }
    float2 _695 = (_61 - _62.xy) - (_62.zw * 0.5);
    float _708;
    if (_695.x < 0.0)
    {
        float _714;
        if (_695.y < 0.0)
        {
            _714 = _63.x;
        }
        else
        {
            _714 = _63.w;
        }
        _708 = _714;
    }
    else
    {
        float _727;
        if (_695.y < 0.0)
        {
            _727 = _63.y;
        }
        else
        {
            _727 = _63.z;
        }
        _708 = _727;
    }
    float _704 = _708;
    if (_704 > 0.0)
    {
        float2 _741 = _61;
        float4 _743 = _62;
        float4 _745 = _63;
        float _748 = _15(_741, _743, _745);
        return _20(_748);
    }
    float2 _751 = _61;
    float4 _753 = _62;
    return _41(_751, _753);
}

static inline __attribute__((always_inline))
float2 _83(thread const _74& _81, thread const float2& _82)
{
    float3 _944 = ((_81._m1 * _82.x) + (_81._m2 * _82.y)) + _81._m3;
    return _944.xy / float2(_944.z);
}

static inline __attribute__((always_inline))
float _69(thread const float2& _66, thread const float4& _67, thread float4& _68)
{
    bool _766;
    if (!_758)
    {
        _766 = !any(_68 < float4(0.0));
    }
    else
    {
        _766 = _758;
    }
    if (_766)
    {
        float2 _769 = _66;
        float4 _771 = _67;
        float4 _773 = _68;
        return _15(_769, _771, _773);
    }
    _68 = abs(_68);
    float _780 = _68.x;
    float _783 = _68.y;
    float _786 = _68.w;
    float _789 = _67.z;
    float _792 = _67.w;
    float _796 = _68.y;
    float _799 = _68.x;
    float _802 = _68.z;
    float _805 = _67.z;
    float _808 = _67.w;
    float _812 = _68.z;
    float _815 = _68.w;
    float _818 = _68.y;
    float _821 = _67.z;
    float _824 = _67.w;
    float _828 = _68.w;
    float _831 = _68.z;
    float _834 = _68.x;
    float _837 = _67.z;
    float _840 = _67.w;
    spvUnsafeArray<_22, 4> _844 = spvUnsafeArray<_22, 4>({ _29(_780, _783, _786, _789, _792), _29(_796, _799, _802, _805, _808), _29(_812, _815, _818, _821, _824), _29(_828, _831, _834, _837, _840) });
    spvUnsafeArray<_22, 4> _779 = _844;
    float2 _846 = _66;
    float4 _848 = _67;
    spvUnsafeArray<_22, 4> _850 = _779;
    bool _852;
    float _853 = _54(_846, _848, _850, _852);
    bool _845 = _852;
    return _853;
}

static inline __attribute__((always_inline))
float _91(thread float2& _86, thread const float4& _87, thread const float4& _88, thread const float& _89, thread const _74& _90, thread float2& _983, thread float2& _986)
{
    if (_967 || (_89 < 0.5))
    {
        float2 _973 = _86;
        float4 _975 = _87;
        float4 _977 = _88;
        return _64(_973, _975, _977);
    }
    float2 _981 = _983;
    float2 _985 = _986;
    if (bool(_90._m4))
    {
        _74 _992 = _90;
        float2 _994 = _90._m0;
        _86 = _83(_992, _994);
        _74 _1002 = _90;
        float2 _1004 = _90._m0 + float2(0.5);
        _981 = _83(_1002, _1004) - _86;
        _74 _1013 = _90;
        float2 _1015 = _90._m0 + float2(0.5, -0.5);
        _985 = _83(_1013, _1015) - _86;
        float _1019 = fast::max(abs(_981.x) + abs(_981.y), abs(_985.x) + abs(_985.y)) * 2.0;
        float2 _1037 = _86;
        float4 _1039 = _87;
        float4 _1041 = _88;
        float _1043 = _69(_1037, _1039, _1041);
        float _1036 = _1043;
        if (_1036 < (-_1019))
        {
            return 1.0;
        }
        if (_1036 > _1019)
        {
            return 0.0;
        }
        float _1057 = 0.0;
        for (int _1058 = 0; _1058 < 4; _1058++)
        {
            for (int _1066 = 0; _1066 < 4; _1066++)
            {
                _74 _1090 = _90;
                float2 _1092 = _90._m0 + float2(((float(_1066) + 0.5) / 4.0) - 0.5, ((float(_1058) + 0.5) / 4.0) - 0.5);
                float2 _1074 = _83(_1090, _1092);
                float2 _1094 = _1074;
                float4 _1096 = _87;
                float4 _1098 = _88;
                float _1100 = _69(_1094, _1096, _1098);
                _1057 += float(_1100 <= 0.0);
            }
        }
        return _1057 / 16.0;
    }
    float2 _1113 = (_981 + _985) * 0.5;
    float2 _1118 = (_981 - _985) * 0.5;
    float _1123 = fast::max(abs(_1113.x) + abs(_1113.y), abs(_1118.x) + abs(_1118.y)) * 2.0;
    float2 _1141 = _86;
    float4 _1143 = _87;
    float4 _1145 = _88;
    float _1147 = _69(_1141, _1143, _1145);
    float _1140 = _1147;
    if (_1140 < (-_1123))
    {
        return 1.0;
    }
    if (_1140 > _1123)
    {
        return 0.0;
    }
    float _1161 = 0.0;
    for (int _1162 = 0; _1162 < 4; _1162++)
    {
        for (int _1170 = 0; _1170 < 4; _1170++)
        {
            float2 _1178 = (_86 + (_981 * (((float(_1170) + 0.5) / 4.0) - 0.5))) + (_985 * (((float(_1162) + 0.5) / 4.0) - 0.5));
            float2 _1196 = _1178;
            float4 _1198 = _87;
            float4 _1200 = _88;
            float _1202 = _69(_1196, _1198, _1200);
            _1161 += float(_1202 <= 0.0);
        }
    }
    return _1161 / 16.0;
}

static inline __attribute__((always_inline))
float4 _105(texture2d<float> _101, sampler _101Smplr, thread float2& _102, thread const float4& _103, thread const float& _104)
{
    if (_857 && (_104 > 0.5))
    {
        float2 _1299 = float2(0.5) / float2(int2(_101.get_width(), _101.get_height()));
        _102 = fast::clamp(_102, _103.xy + _1299, _103.zw - _1299);
    }
    return _101.sample(_101Smplr, _102, level(0.0));
}

static inline __attribute__((always_inline))
float3 _109(thread const float4& _108)
{
    float3 _1324;
    if (_108.w > 0.0)
    {
        _1324 = _108.xyz / float3(_108.w);
    }
    else
    {
        _1324 = float3(0.0);
    }
    return _1324;
}

static inline __attribute__((always_inline))
float _118(thread float& _113, thread const float3& _114, thread const float& _115, thread const float& _116, thread const float4& _117)
{
    float _1337 = (_115 * fast::clamp(3.0 - (4.0 * dot(_114, float3(0.300000011920928955078125, 0.589999973773956298828125, 0.10999999940395355224609375))), 0.0, 1.0)) + _116;
    _113 = (_113 * (_1337 + 1.0)) / ((_113 * _1337) + 1.0);
    float _1361 = dot(_114, float3(0.25, 0.5, 0.25));
    return fast::clamp(_113 + ((_113 * (1.0 - _113)) * ((((_117.x * _1361) + _117.y) * _113) + ((_117.z * _1361) + _117.w))), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _95(thread const _71& _94, thread float4& gl_FragCoord, thread float3& _899, thread float2& _983, thread float2& _986, thread float2& _1252, texture2d<float> _1265, sampler _1265Smplr)
{
    if (_94._m12.w > 2.5)
    {
        return 1.0;
    }
    _71 _1223 = _94;
    _74 _1222 = _77(_1223, gl_FragCoord, _899);
    float2 _1226 = _1222._m0;
    if (_94._m12.w < 0.5)
    {
        float2 _1236 = _1226;
        float4 _1238 = _94._m8;
        float4 _1241 = _94._m9;
        return _64(_1236, _1238, _1241);
    }
    if (_94._m12.w > 1.5)
    {
        float2 _1253 = _1252;
        float4 _1255 = _94._m8;
        float4 _1258 = float4(0.0);
        float _1259 = _94._m11.w;
        _74 _1262 = _1222;
        float _1264 = _91(_1253, _1255, _1258, _1259, _1262, _983, _986);
        return _1264 * _1265.sample(_1265Smplr, ((_1226 - _94._m9.xy) / _94._m9.zw), level(0.0)).w;
    }
    return _1265.sample(_1265Smplr, ((_1226 - _94._m8.xy) / _94._m8.zw), level(0.0)).w;
}

fragment main0_out main0(main0_in in [[stage_in]], const device _1684& _1686 [[buffer(0)]], texture2d<float> _1265 [[texture(0)]], texture2d<float> _1435 [[texture(1)]], texture2d<float> _1805 [[texture(2)]], sampler _1265Smplr [[sampler(0)]], sampler _1435Smplr [[sampler(1)]], sampler _1805Smplr [[sampler(2)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    _71 _1681;
    _1681._m0 = _1686._m0[in.m_1688]._m0;
    _1681._m1 = _1686._m0[in.m_1688]._m1;
    _1681._m2 = _1686._m0[in.m_1688]._m2;
    _1681._m3 = _1686._m0[in.m_1688]._m3;
    _1681._m4 = _1686._m0[in.m_1688]._m4;
    _1681._m5 = _1686._m0[in.m_1688]._m5;
    _1681._m6 = _1686._m0[in.m_1688]._m6;
    _1681._m7 = _1686._m0[in.m_1688]._m7;
    _1681._m8 = _1686._m0[in.m_1688]._m8;
    _1681._m9 = _1686._m0[in.m_1688]._m9;
    _1681._m10 = _1686._m0[in.m_1688]._m10;
    _1681._m11 = _1686._m0[in.m_1688]._m11;
    _1681._m12 = _1686._m0[in.m_1688]._m12;
    _1681._m13 = _1686._m0[in.m_1688]._m13;
    float2 _983 = dfdx(in.m_1723);
    float2 _986 = dfdy(in.m_1723);
    float2 _1252;
    float2 _1731;
    if (_1681._m11.w < 0.5)
    {
        _1731 = gl_FragCoord.xy;
    }
    else
    {
        _1731 = in.m_1723;
    }
    _1252 = _1731;
    _71 _1740 = _1681;
    _74 _1739 = _77(_1740, gl_FragCoord, in.m_899);
    float2 _1743 = _1252;
    _120 _1745 = _120{ _1681._m0, abs(_1681._m1), _1681._m2, _1681._m3, _1681._m4, _1681._m5, _1681._m6, _1681._m7, _1681._m10.z, _1681._m11, _1681._m12, _1681._m13 };
    if (_1681._m10.y > 0.5)
    {
        float2 _1778 = _1743;
        _120 _1780 = _1745;
        float4 _1777 = _143(_1778, _1780, _1435, _1435Smplr);
        float _1787;
        if (_1681._m11.w > 0.5)
        {
            float2 _1790 = _1743;
            float4 _1792 = _1681._m0;
            float4 _1795 = float4(0.0);
            float _1796 = 1.0;
            _74 _1797 = _1739;
            float _1799 = _91(_1790, _1792, _1795, _1796, _1797, _983, _986);
            _1787 = _1799;
        }
        else
        {
            _1787 = 1.0;
        }
        float _1783 = _1787;
        float2 _1807 = in.m_1806;
        float4 _1809 = _1681._m7;
        float _1812 = _1681._m11.w;
        float4 _1815 = _105(_1805, _1805Smplr, _1807, _1809, _1812);
        float4 _1816 = _1777;
        float _1819 = _1815.x;
        float3 _1821 = _109(_1816);
        float _1822 = _1681._m2.x;
        float _1825 = _1681._m2.y;
        float4 _1828 = _1681._m1;
        float _1831 = _118(_1819, _1821, _1822, _1825, _1828);
        _71 _1834 = _1681;
        out.m_1803 = _1777 * (((_1831 * _1783) * _95(_1834, gl_FragCoord, in.m_899, _983, _986, _1252, _1265, _1265Smplr)) * _1681._m10.w);
    }
    else
    {
        float2 _1843 = _1743;
        _120 _1845 = _1745;
        float2 _1848 = _1743;
        float4 _1850 = _1681._m0;
        float4 _1853 = _1681._m1;
        float _1856 = _1681._m11.w;
        _74 _1859 = _1739;
        float _1861 = _91(_1848, _1850, _1853, _1856, _1859, _983, _986);
        _71 _1862 = _1681;
        out.m_1803 = _143(_1843, _1845, _1435, _1435Smplr) * ((_1861 * _95(_1862, gl_FragCoord, in.m_899, _983, _986, _1252, _1265, _1265Smplr)) * _1681._m10.w);
    }
    return out;
}
