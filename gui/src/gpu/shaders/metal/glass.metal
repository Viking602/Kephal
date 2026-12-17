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

constant bool _691_tmp [[function_constant(1)]];
constant bool _691 = is_function_constant_defined(_691_tmp) ? _691_tmp : true;
constant bool _774 = (!_691);
constant bool _873_tmp [[function_constant(0)]];
constant bool _873 = is_function_constant_defined(_873_tmp) ? _873_tmp : true;
constant bool _874 = (!_873);
constant bool _983 = (!_873);

struct _1939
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

struct _1941
{
    _1939 _m0[1];
};

struct _2127
{
    float4 _m0;
};

constant bool _2130_tmp [[function_constant(2)]];
constant bool _2130 = is_function_constant_defined(_2130_tmp) ? _2130_tmp : true;
constant bool _2131_tmp [[function_constant(3)]];
constant bool _2131 = is_function_constant_defined(_2131_tmp) ? _2131_tmp : true;
constant bool _2132_tmp [[function_constant(4)]];
constant bool _2132 = is_function_constant_defined(_2132_tmp) ? _2132_tmp : true;
constant bool _2133_tmp [[function_constant(5)]];
constant bool _2133 = is_function_constant_defined(_2133_tmp) ? _2133_tmp : true;
constant bool _2134_tmp [[function_constant(6)]];
constant bool _2134 = is_function_constant_defined(_2134_tmp) ? _2134_tmp : true;
constant bool _2135_tmp [[function_constant(7)]];
constant bool _2135 = is_function_constant_defined(_2135_tmp) ? _2135_tmp : true;
constant bool _2136 = (_873 || _2131);
constant bool _2137 = (_2136 || _2132);
constant bool _2138 = (_2137 || _2133);
constant bool _2139 = (_2138 || _2134);
constant bool _2140 = (_2139 || _2135);

struct main0_out
{
    float4 m_2060 [[color(0)]];
};

struct main0_in
{
    float2 m_1980 [[user(locn0)]];
    float3 m_915 [[user(locn1)]];
    float2 m_2063 [[user(locn2)]];
    uint m_1945 [[user(locn3)]];
};

static inline __attribute__((always_inline))
_74 _77(thread const _71& _76, thread float4& gl_FragCoord, thread float3& _915)
{
    bool _882;
    if (!_874)
    {
        _882 = _76._m11.w < 0.5;
    }
    else
    {
        _882 = _874;
    }
    _74 _885;
    if (_882)
    {
        _885._m0 = gl_FragCoord.xy;
        _885._m3 = float3(0.0);
        _885._m2 = float3(0.0);
        _885._m1 = float3(0.0);
        _885._m4 = short(false);
        return _885;
    }
    _885._m4 = short(any(_76._m13.xy != float2(0.0)));
    float2 _908;
    if (bool(_885._m4))
    {
        _908 = gl_FragCoord.xy;
    }
    else
    {
        _908 = _915.xy / float2(_915.z);
    }
    _885._m0 = _908;
    float3 _925 = _76._m11.xyz;
    float3 _929 = _76._m12.xyz;
    float3 _934 = float3(_76._m13.xy, 1.0 - (2.0 * _76._m13.z));
    _885._m1 = cross(_929, _934);
    _885._m2 = cross(_934, _925);
    _885._m3 = cross(_925, _929);
    return _885;
}

static inline __attribute__((always_inline))
float _15(thread const float2& _12, thread const float4& _13, thread const float4& _14)
{
    float2 _161 = _13.zw * 0.5;
    float2 _166 = (_12 - _13.xy) - _161;
    float _179;
    if (_166.x < 0.0)
    {
        float _186;
        if (_166.y < 0.0)
        {
            _186 = _14.x;
        }
        else
        {
            _186 = _14.w;
        }
        _179 = _186;
    }
    else
    {
        float _200;
        if (_166.y < 0.0)
        {
            _200 = _14.y;
        }
        else
        {
            _200 = _14.z;
        }
        _179 = _200;
    }
    float _173 = _179;
    float2 _211 = (abs(_166) - _161) + float2(_173);
    return (length(fast::max(_211, float2(0.0))) + fast::min(fast::max(_211.x, _211.y), 0.0)) - _173;
}

static inline __attribute__((always_inline))
float2 _149(thread const float2& _146, thread const float4& _147, thread const float4& _148)
{
    float2 _1634 = _147.zw * 0.5;
    float2 _1638 = (_146 - _147.xy) - _1634;
    float _1649;
    if (_1638.x < 0.0)
    {
        float _1655;
        if (_1638.y < 0.0)
        {
            _1655 = _148.x;
        }
        else
        {
            _1655 = _148.w;
        }
        _1649 = _1655;
    }
    else
    {
        float _1668;
        if (_1638.y < 0.0)
        {
            _1668 = _148.y;
        }
        else
        {
            _1668 = _148.z;
        }
        _1649 = _1668;
    }
    float _1645 = _1649;
    _1645 = fast::min(_1645 * 1.5, fast::min(_1634.x, _1634.y));
    float2 _1686 = abs(_1638) - (_1634 - float2(_1645));
    bool _1696 = _1686.x > 0.0;
    bool _1703;
    if (!_1696)
    {
        _1703 = _1686.y > 0.0;
    }
    else
    {
        _1703 = _1696;
    }
    if (_1703)
    {
        float2 _1706 = fast::max(_1686, float2(0.0));
        return (sign(_1638) * _1706) / float2(sqrt((_1706.x * _1706.x) + (_1706.y * _1706.y)));
    }
    float2 _1733;
    if (_1686.x > _1686.y)
    {
        _1733 = float2(sign(_1638.x), 0.0);
    }
    else
    {
        _1733 = float2(0.0, sign(_1638.y));
    }
    return _1733;
}

static inline __attribute__((always_inline))
float _143(thread const float& _141, thread const float& _142)
{
    if ((_142 <= 0.0) || (_141 >= _142))
    {
        return 0.0;
    }
    float _1562 = 1.0 - (fast::max(_141, 0.0) / _142);
    float _1568 = 1.0 - (((_1562 * _1562) * _1562) * _1562);
    float _1577 = sqrt(_1568 * sqrt(_1568));
    float _1583 = (_1562 * _1562) * _1562;
    float _1589 = sqrt((_1577 * _1577) + (_1583 * _1583));
    float _1598 = _1583 / _1589;
    float _1602 = _1577 / _1589;
    float _1606 = _1598 / 1.5;
    float _1609 = sqrt(1.0 - (_1606 * _1606));
    return (((_1598 * _1609) - (_1602 * _1606)) / ((_1602 * _1609) + (_1598 * _1606))) / 1.11803400516510009765625;
}

static inline __attribute__((always_inline))
float2 _125(thread const _120& _123, thread const float2& _124)
{
    float3 _1409 = float3(dot(_123._m9.xyz, float3(_124, 1.0)), dot(_123._m10.xyz, float3(_124, 1.0)), dot(float3(_123._m11.xy, 1.0 - (2.0 * _123._m11.z)), float3(_124, 1.0)));
    return _1409.xy / float2(_1409.z);
}

static inline __attribute__((always_inline))
float3 _133(thread const int2& _131, thread const int2& _132, texture2d<float> _1451, sampler _1451Smplr)
{
    return _1451.read(uint2(clamp(_131, int2(0), _132 - int2(1))), 0).xyz;
}

static inline __attribute__((always_inline))
float3 _138(thread const _120& _136, thread float2& _137, texture2d<float> _1451, sampler _1451Smplr)
{
    _120 _1464 = _136;
    float2 _1466 = _137;
    _137 = _125(_1464, _1466);
    float2 _1469 = ((_137 - _136._m7.xy) / float2(_136._m8)) - float2(0.5);
    float2 _1482 = floor(_1469);
    float2 _1485 = _1469 - _1482;
    int2 _1489 = int2(_1482);
    int2 _1492 = int2(_136._m7.zw);
    int2 _1498 = _1489;
    int2 _1500 = _1492;
    int2 _1510 = _1489 + int2(1, 0);
    int2 _1511 = _1492;
    float3 _1497 = (_133(_1498, _1500, _1451, _1451Smplr) * (1.0 - _1485.x)) + (_133(_1510, _1511, _1451, _1451Smplr) * _1485.x);
    int2 _1522 = _1489 + int2(0, 1);
    int2 _1523 = _1492;
    int2 _1533 = _1489 + int2(1);
    int2 _1534 = _1492;
    float3 _1518 = (_133(_1522, _1523, _1451, _1451Smplr) * (1.0 - _1485.x)) + (_133(_1533, _1534, _1451, _1451Smplr) * _1485.x);
    return (_1497 * (1.0 - _1485.y)) + (_1518 * _1485.y);
}

static inline __attribute__((always_inline))
float3 _154(thread const float3& _152, thread const float4& _153)
{
    float _1748 = ((0.2125999927520751953125 * _152.x) + (0.715200006961822509765625 * _152.y)) + (0.072200000286102294921875 * _152.z);
    float _1763 = _153.x + ((_153.y - _153.x) * (1.0 - powr(fast::max(1.0 - _1748, 0.0), _153.z)));
    float _1780 = (_153.y - _153.x) * _153.w;
    return fast::clamp(float3(_1763) + ((_152 - float3(_1748)) * _1780), float3(0.0), float3(1.0));
}

static inline __attribute__((always_inline))
float4 _159(thread const float2& _157, thread const _120& _158, texture2d<float> _1451, sampler _1451Smplr)
{
    float2 _1804 = _157;
    float4 _1806 = _158._m0;
    float4 _1809 = _158._m1;
    float _1803 = fast::max(-_15(_1804, _1806, _1809), 0.0);
    float _1815 = _158._m2.x;
    float _1818 = _158._m2.w;
    float2 _1821 = float2(0.0);
    bool _1824 = _1803 < _1815;
    bool _1832;
    if (!_1824)
    {
        _1832 = _1803 < (3.0 * _1818);
    }
    else
    {
        _1832 = _1824;
    }
    if (_1832)
    {
        float2 _1835 = _157;
        float4 _1837 = _158._m0;
        float4 _1840 = _158._m1;
        _1821 = _149(_1835, _1837, _1840);
    }
    float2 _1844 = _157;
    if (_1803 < _1815)
    {
        float _1854 = _1803;
        float _1856 = _1815;
        _1844 -= (_1821 * (_158._m2.y * _143(_1854, _1856)));
    }
    _120 _1864 = _158;
    float2 _1866 = _1844;
    float3 _1868 = _138(_1864, _1866, _1451, _1451Smplr);
    float3 _1869 = _1868;
    float4 _1870 = _158._m4;
    float3 _1863 = _154(_1869, _1870);
    _1863 += ((_158._m3.xyz - _1863) * _158._m3.w);
    bool _1886 = _158._m2.z > 0.0;
    bool _1893;
    if (_1886)
    {
        _1893 = _1803 < (3.0 * _1818);
    }
    else
    {
        _1893 = _1886;
    }
    if (_1893)
    {
        float _1896 = _1803 / _1818;
        float _1900 = _158._m2.z * exp((-_1896) * _1896);
        float _1909 = abs((_1821.x * _158._m5.x) + (_1821.y * _158._m5.y));
        _1863 += ((float3(_1909) - _1863) * _1900);
    }
    return float4(_1863, 1.0);
}

static inline __attribute__((always_inline))
_22 _29(thread const float& _24, thread const float& _25, thread const float& _26, thread const float& _27, thread const float& _28)
{
    _22 _240;
    _240._m0 = _24;
    _240._m1 = 1.52866494655609130859375 * _24;
    _240._m3 = fast::clamp((1.52866494655609130859375 - (_27 / fast::max(_24 + _25, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    _240._m4 = fast::clamp((1.52866494655609130859375 - (_28 / fast::max(_24 + _26, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    _240._m2 = _240._m1 + ((_24 - _240._m1) * fast::max(_240._m3, _240._m4));
    return _240;
}

static inline __attribute__((always_inline))
float _36(thread const _22& _33, thread const float& _34, thread const float& _35)
{
    float2 _291 = fast::max(float2(0.0), float2(1.0) - (float2(_34, _35) / float2(_33._m1)));
    float _302 = length(_291);
    float _305 = fast::max(_291.x, _291.y);
    float _314;
    if (_305 > 0.0)
    {
        _314 = fast::min(fast::min(_291.x, _291.y) / _305, 1.0);
    }
    else
    {
        _314 = 0.0;
    }
    float _311 = _314;
    float _327 = ((((((((-0.9260540008544921875) * _311) + 3.1560099124908447265625) * _311) - 3.6412200927734375) * _311) + 1.26803004741668701171875) * _311) + 0.2685309946537017822265625;
    float _345 = (_302 + 1.0) - (1.0 / (1.0 - (((_311 * _311) * fast::min(_302, 1.0)) * _327)));
    float _359 = (length(fast::max(float2(0.0), (_291 * 1.52866494655609130859375) - float2(0.528665006160736083984375))) * 0.6541659832000732421875) + 0.3458339869976043701171875;
    float _370 = (_291.y > _291.x) ? 1.0 : (-1.0);
    float _378 = fast::clamp((0.5 - _370) + (_370 * _311), 0.0, 1.0);
    float _386 = _345 + ((_359 - _345) * _33._m3);
    float _395 = _345 + ((_359 - _345) * _33._m4);
    return fast::min(fast::max(_33._m2 - _34, _33._m2 - _35), 0.0) + (_33._m1 * ((_386 + ((_395 - _386) * _378)) - 1.0));
}

static inline __attribute__((always_inline))
float _54(thread const float2& _50, thread const float4& _51, thread const spvUnsafeArray<_22, 4>& _52, thread bool& _53)
{
    float4 _455 = float4(_50 - _51.xy, (_51.xy + _51.zw) - _50);
    float4 _472 = _455.xzzx;
    float4 _475 = _455.yyww;
    float _478 = fast::max(fast::max(-_455.x, -_455.y), fast::max(-_455.z, -_455.w));
    _53 = false;
    for (int _496 = 0; _496 < 4; _496++)
    {
        bool _507 = _52[_496]._m0 > 0.0;
        bool _517;
        if (_507)
        {
            _517 = _472[_496] < _52[_496]._m1;
        }
        else
        {
            _517 = _507;
        }
        bool _527;
        if (_517)
        {
            _527 = _475[_496] < _52[_496]._m1;
        }
        else
        {
            _527 = _517;
        }
        if (_527)
        {
            _22 _534 = _52[_496];
            float _537 = _472[_496];
            float _540 = _475[_496];
            _478 = fast::max(_478, _36(_534, _537, _540));
            _53 = true;
        }
    }
    return _478;
}

static inline __attribute__((always_inline))
float _41(thread const float2& _39, thread const float4& _40)
{
    float2 _428 = fast::clamp(fast::min(_40.xy + _40.zw, _39 + float2(0.5)) - fast::max(_40.xy, _39 - float2(0.5)), float2(0.0), float2(1.0));
    return _428.x * _428.y;
}

static inline __attribute__((always_inline))
float _59(thread const float2& _56, thread const float4& _57, thread const float4& _58)
{
    float _552 = _58.x;
    float _555 = _58.y;
    float _558 = _58.w;
    float _561 = _57.z;
    float _564 = _57.w;
    float _568 = _58.y;
    float _571 = _58.x;
    float _574 = _58.z;
    float _577 = _57.z;
    float _580 = _57.w;
    float _584 = _58.z;
    float _587 = _58.w;
    float _590 = _58.y;
    float _593 = _57.z;
    float _596 = _57.w;
    float _600 = _58.w;
    float _603 = _58.z;
    float _606 = _58.x;
    float _609 = _57.z;
    float _612 = _57.w;
    spvUnsafeArray<_22, 4> _616 = spvUnsafeArray<_22, 4>({ _29(_552, _555, _558, _561, _564), _29(_568, _571, _574, _577, _580), _29(_584, _587, _590, _593, _596), _29(_600, _603, _606, _609, _612) });
    spvUnsafeArray<_22, 4> _551 = _616;
    float2 _619 = _56;
    float4 _621 = _57;
    spvUnsafeArray<_22, 4> _623 = _551;
    bool _625;
    float _626 = _54(_619, _621, _623, _625);
    bool _618 = _625;
    float _617 = _626;
    if (!_618)
    {
        float2 _632 = _56;
        float4 _634 = _57;
        return _41(_632, _634);
    }
    if (abs(_617) > 2.0)
    {
        return float(_617 < 0.0);
    }
    float2 _654 = _56 + float2(0.0625, 0.0);
    float4 _655 = _57;
    spvUnsafeArray<_22, 4> _657 = _551;
    bool _659;
    float _660 = _54(_654, _655, _657, _659);
    bool _653 = _659;
    float _648 = _660;
    float2 _666 = _56 + float2(0.0, 0.0625);
    float4 _667 = _57;
    spvUnsafeArray<_22, 4> _669 = _551;
    bool _671;
    float _672 = _54(_666, _667, _669, _671);
    _653 = _671;
    float _662 = _672;
    return fast::clamp(0.5 - ((_617 * 0.0625) / fast::max(abs(_648 - _617) + abs(_662 - _617), 9.9999999747524270787835121154785e-07)), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _20(thread const float& _19)
{
    return fast::clamp(0.5 - _19, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _64(thread const float2& _61, thread const float4& _62, thread const float4& _63)
{
    bool _699;
    if (_691)
    {
        _699 = any(_63 < float4(0.0));
    }
    else
    {
        _699 = _691;
    }
    if (_699)
    {
        float2 _704 = _61;
        float4 _706 = _62;
        float4 _708 = -_63;
        return _59(_704, _706, _708);
    }
    float2 _711 = (_61 - _62.xy) - (_62.zw * 0.5);
    float _724;
    if (_711.x < 0.0)
    {
        float _730;
        if (_711.y < 0.0)
        {
            _730 = _63.x;
        }
        else
        {
            _730 = _63.w;
        }
        _724 = _730;
    }
    else
    {
        float _743;
        if (_711.y < 0.0)
        {
            _743 = _63.y;
        }
        else
        {
            _743 = _63.z;
        }
        _724 = _743;
    }
    float _720 = _724;
    if (_720 > 0.0)
    {
        float2 _757 = _61;
        float4 _759 = _62;
        float4 _761 = _63;
        float _764 = _15(_757, _759, _761);
        return _20(_764);
    }
    float2 _767 = _61;
    float4 _769 = _62;
    return _41(_767, _769);
}

static inline __attribute__((always_inline))
float2 _83(thread const _74& _81, thread const float2& _82)
{
    float3 _960 = ((_81._m1 * _82.x) + (_81._m2 * _82.y)) + _81._m3;
    return _960.xy / float2(_960.z);
}

static inline __attribute__((always_inline))
float _69(thread const float2& _66, thread const float4& _67, thread float4& _68)
{
    bool _782;
    if (!_774)
    {
        _782 = !any(_68 < float4(0.0));
    }
    else
    {
        _782 = _774;
    }
    if (_782)
    {
        float2 _785 = _66;
        float4 _787 = _67;
        float4 _789 = _68;
        return _15(_785, _787, _789);
    }
    _68 = abs(_68);
    float _796 = _68.x;
    float _799 = _68.y;
    float _802 = _68.w;
    float _805 = _67.z;
    float _808 = _67.w;
    float _812 = _68.y;
    float _815 = _68.x;
    float _818 = _68.z;
    float _821 = _67.z;
    float _824 = _67.w;
    float _828 = _68.z;
    float _831 = _68.w;
    float _834 = _68.y;
    float _837 = _67.z;
    float _840 = _67.w;
    float _844 = _68.w;
    float _847 = _68.z;
    float _850 = _68.x;
    float _853 = _67.z;
    float _856 = _67.w;
    spvUnsafeArray<_22, 4> _860 = spvUnsafeArray<_22, 4>({ _29(_796, _799, _802, _805, _808), _29(_812, _815, _818, _821, _824), _29(_828, _831, _834, _837, _840), _29(_844, _847, _850, _853, _856) });
    spvUnsafeArray<_22, 4> _795 = _860;
    float2 _862 = _66;
    float4 _864 = _67;
    spvUnsafeArray<_22, 4> _866 = _795;
    bool _868;
    float _869 = _54(_862, _864, _866, _868);
    bool _861 = _868;
    return _869;
}

static inline __attribute__((always_inline))
float _91(thread float2& _86, thread const float4& _87, thread const float4& _88, thread const float& _89, thread const _74& _90, thread float2& _999, thread float2& _1002)
{
    if (_983 || (_89 < 0.5))
    {
        float2 _989 = _86;
        float4 _991 = _87;
        float4 _993 = _88;
        return _64(_989, _991, _993);
    }
    float2 _997 = _999;
    float2 _1001 = _1002;
    if (bool(_90._m4))
    {
        _74 _1008 = _90;
        float2 _1010 = _90._m0;
        _86 = _83(_1008, _1010);
        _74 _1018 = _90;
        float2 _1020 = _90._m0 + float2(0.5);
        _997 = _83(_1018, _1020) - _86;
        _74 _1029 = _90;
        float2 _1031 = _90._m0 + float2(0.5, -0.5);
        _1001 = _83(_1029, _1031) - _86;
        float _1035 = fast::max(abs(_997.x) + abs(_997.y), abs(_1001.x) + abs(_1001.y)) * 2.0;
        float2 _1053 = _86;
        float4 _1055 = _87;
        float4 _1057 = _88;
        float _1059 = _69(_1053, _1055, _1057);
        float _1052 = _1059;
        if (_1052 < (-_1035))
        {
            return 1.0;
        }
        if (_1052 > _1035)
        {
            return 0.0;
        }
        float _1073 = 0.0;
        for (int _1074 = 0; _1074 < 4; _1074++)
        {
            for (int _1082 = 0; _1082 < 4; _1082++)
            {
                _74 _1106 = _90;
                float2 _1108 = _90._m0 + float2(((float(_1082) + 0.5) / 4.0) - 0.5, ((float(_1074) + 0.5) / 4.0) - 0.5);
                float2 _1090 = _83(_1106, _1108);
                float2 _1110 = _1090;
                float4 _1112 = _87;
                float4 _1114 = _88;
                float _1116 = _69(_1110, _1112, _1114);
                _1073 += float(_1116 <= 0.0);
            }
        }
        return _1073 / 16.0;
    }
    float2 _1129 = (_997 + _1001) * 0.5;
    float2 _1134 = (_997 - _1001) * 0.5;
    float _1139 = fast::max(abs(_1129.x) + abs(_1129.y), abs(_1134.x) + abs(_1134.y)) * 2.0;
    float2 _1157 = _86;
    float4 _1159 = _87;
    float4 _1161 = _88;
    float _1163 = _69(_1157, _1159, _1161);
    float _1156 = _1163;
    if (_1156 < (-_1139))
    {
        return 1.0;
    }
    if (_1156 > _1139)
    {
        return 0.0;
    }
    float _1177 = 0.0;
    for (int _1178 = 0; _1178 < 4; _1178++)
    {
        for (int _1186 = 0; _1186 < 4; _1186++)
        {
            float2 _1194 = (_86 + (_997 * (((float(_1186) + 0.5) / 4.0) - 0.5))) + (_1001 * (((float(_1178) + 0.5) / 4.0) - 0.5));
            float2 _1212 = _1194;
            float4 _1214 = _87;
            float4 _1216 = _88;
            float _1218 = _69(_1212, _1214, _1216);
            _1177 += float(_1218 <= 0.0);
        }
    }
    return _1177 / 16.0;
}

static inline __attribute__((always_inline))
float4 _105(texture2d<float> _101, sampler _101Smplr, thread float2& _102, thread const float4& _103, thread const float& _104)
{
    if (_873 && (_104 > 0.5))
    {
        float2 _1315 = float2(0.5) / float2(int2(_101.get_width(), _101.get_height()));
        _102 = fast::clamp(_102, _103.xy + _1315, _103.zw - _1315);
    }
    return _101.sample(_101Smplr, _102, level(0.0));
}

static inline __attribute__((always_inline))
float3 _109(thread const float4& _108)
{
    float3 _1340;
    if (_108.w > 0.0)
    {
        _1340 = _108.xyz / float3(_108.w);
    }
    else
    {
        _1340 = float3(0.0);
    }
    return _1340;
}

static inline __attribute__((always_inline))
float _118(thread float& _113, thread const float3& _114, thread const float& _115, thread const float& _116, thread const float4& _117)
{
    float _1353 = (_115 * fast::clamp(3.0 - (4.0 * dot(_114, float3(0.300000011920928955078125, 0.589999973773956298828125, 0.10999999940395355224609375))), 0.0, 1.0)) + _116;
    _113 = (_113 * (_1353 + 1.0)) / ((_113 * _1353) + 1.0);
    float _1377 = dot(_114, float3(0.25, 0.5, 0.25));
    return fast::clamp(_113 + ((_113 * (1.0 - _113)) * ((((_117.x * _1377) + _117.y) * _113) + ((_117.z * _1377) + _117.w))), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _95(thread const _71& _94, thread float4& gl_FragCoord, thread float3& _915, thread float2& _999, thread float2& _1002, thread float2& _1268, texture2d<float> _1281, sampler _1281Smplr)
{
    if (_94._m12.w > 2.5)
    {
        return 1.0;
    }
    _71 _1239 = _94;
    _74 _1238 = _77(_1239, gl_FragCoord, _915);
    float2 _1242 = _1238._m0;
    if (_94._m12.w < 0.5)
    {
        float2 _1252 = _1242;
        float4 _1254 = _94._m8;
        float4 _1257 = _94._m9;
        return _64(_1252, _1254, _1257);
    }
    if (_94._m12.w > 1.5)
    {
        float2 _1269 = _1268;
        float4 _1271 = _94._m8;
        float4 _1274 = float4(0.0);
        float _1275 = _94._m11.w;
        _74 _1278 = _1238;
        float _1280 = _91(_1269, _1271, _1274, _1275, _1278, _999, _1002);
        return _1280 * _1281.sample(_1281Smplr, ((_1242 - _94._m9.xy) / _94._m9.zw), level(0.0)).w;
    }
    return _1281.sample(_1281Smplr, ((_1242 - _94._m8.xy) / _94._m8.zw), level(0.0)).w;
}

fragment main0_out main0(main0_in in [[stage_in]], const device _1941& _1943 [[buffer(0)]], texture2d<float> _1281 [[texture(0)]], texture2d<float> _1451 [[texture(1)]], texture2d<float> _2062 [[texture(2)]], sampler _1281Smplr [[sampler(0)]], sampler _1451Smplr [[sampler(1)]], sampler _2062Smplr [[sampler(2)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    _71 _1938;
    _1938._m0 = _1943._m0[in.m_1945]._m0;
    _1938._m1 = _1943._m0[in.m_1945]._m1;
    _1938._m2 = _1943._m0[in.m_1945]._m2;
    _1938._m3 = _1943._m0[in.m_1945]._m3;
    _1938._m4 = _1943._m0[in.m_1945]._m4;
    _1938._m5 = _1943._m0[in.m_1945]._m5;
    _1938._m6 = _1943._m0[in.m_1945]._m6;
    _1938._m7 = _1943._m0[in.m_1945]._m7;
    _1938._m8 = _1943._m0[in.m_1945]._m8;
    _1938._m9 = _1943._m0[in.m_1945]._m9;
    _1938._m10 = _1943._m0[in.m_1945]._m10;
    _1938._m11 = _1943._m0[in.m_1945]._m11;
    _1938._m12 = _1943._m0[in.m_1945]._m12;
    _1938._m13 = _1943._m0[in.m_1945]._m13;
    float2 _999 = dfdx(in.m_1980);
    float2 _1002 = dfdy(in.m_1980);
    float2 _1268;
    float2 _1988;
    if (_1938._m11.w < 0.5)
    {
        _1988 = gl_FragCoord.xy;
    }
    else
    {
        _1988 = in.m_1980;
    }
    _1268 = _1988;
    _71 _1997 = _1938;
    _74 _1996 = _77(_1997, gl_FragCoord, in.m_915);
    float2 _2000 = _1268;
    _120 _2002 = _120{ _1938._m0, abs(_1938._m1), _1938._m2, _1938._m3, _1938._m4, _1938._m5, _1938._m6, _1938._m7, _1938._m10.z, _1938._m11, _1938._m12, _1938._m13 };
    if (_1938._m10.y > 0.5)
    {
        float2 _2035 = _2000;
        _120 _2037 = _2002;
        float4 _2034 = _159(_2035, _2037, _1451, _1451Smplr);
        float _2044;
        if (_1938._m11.w > 0.5)
        {
            float2 _2047 = _2000;
            float4 _2049 = _1938._m0;
            float4 _2052 = float4(0.0);
            float _2053 = 1.0;
            _74 _2054 = _1996;
            float _2056 = _91(_2047, _2049, _2052, _2053, _2054, _999, _1002);
            _2044 = _2056;
        }
        else
        {
            _2044 = 1.0;
        }
        float _2040 = _2044;
        float2 _2064 = in.m_2063;
        float4 _2066 = _1938._m7;
        float _2069 = _1938._m11.w;
        float4 _2072 = _105(_2062, _2062Smplr, _2064, _2066, _2069);
        float4 _2073 = _2034;
        float _2076 = _2072.x;
        float3 _2078 = _109(_2073);
        float _2079 = _1938._m2.x;
        float _2082 = _1938._m2.y;
        float4 _2085 = _1938._m1;
        float _2088 = _118(_2076, _2078, _2079, _2082, _2085);
        _71 _2091 = _1938;
        out.m_2060 = _2034 * (((_2088 * _2040) * _95(_2091, gl_FragCoord, in.m_915, _999, _1002, _1268, _1281, _1281Smplr)) * _1938._m10.w);
    }
    else
    {
        float2 _2100 = _2000;
        _120 _2102 = _2002;
        float2 _2105 = _2000;
        float4 _2107 = _1938._m0;
        float4 _2110 = _1938._m1;
        float _2113 = _1938._m11.w;
        _74 _2116 = _1996;
        float _2118 = _91(_2105, _2107, _2110, _2113, _2116, _999, _1002);
        _71 _2119 = _1938;
        out.m_2060 = _159(_2100, _2102, _1451, _1451Smplr) * ((_2118 * _95(_2119, gl_FragCoord, in.m_915, _999, _1002, _1268, _1281, _1281Smplr)) * _1938._m10.w);
    }
    return out;
}
