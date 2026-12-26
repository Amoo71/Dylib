#pragma clang diagnostic ignored "-Wmissing-prototypes"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;
constant bool dm_border_off [[function_constant(216)]];
constant bool dm_border_live = !is_function_constant_defined(dm_border_off) || !dm_border_off;
#define DM_BORDER_LIVE dm_border_live

struct dm_border_t { uint mask; float4 k[32]; };
static inline __attribute__((always_inline)) float4 dm_bmix(float4 r, float4 w, float4 k) { return r + (w - r) * k; }
static inline __attribute__((always_inline)) float dm_bmix(float r, float w, float4 k) { return r + (w - r) * k.x; }
template<typename V, typename T, typename... A> static inline __attribute__((always_inline)) V dm_bs(V r, constant dm_border_t* b, uint i, T t, sampler w, A... a)
{
    if (DM_BORDER_LIVE && (b->mask >> i & 1u)) r = dm_bmix(r, t.sample(w, a...), b->k[i]);
    return r;
}

// Implementation of the GLSL mod() function, which is slightly different than Metal fmod()
template<typename Tx, typename Ty>
inline Tx mod(Tx x, Ty y)
{
    return x - y * floor(x / y);
}

struct _10
{
    uint _m0;
    uint4 _m1[8];
    float4 _m2;
    float4 _m3;
    int _m4;
    float4 _m5[73];
    int4 _m6;
    int _m7;
};

struct _16
{
    float4 _m0[4096];
};

struct spvDescriptorSetBuffer0
{
    constant _10* support_buffer [[id(0)]];
    constant _16* fp_c4 [[id(1)]];
    texture2d<float> fp_t_tcb_8 [[id(2)]];
    sampler fp_t_tcb_8Smplr [[id(3)]];
    texture2d<float> fp_t_tcb_A [[id(4)]];
    sampler fp_t_tcb_ASmplr [[id(5)]];
    texture2d<float> fp_t_tcb_E [[id(6)]];
    sampler fp_t_tcb_ESmplr [[id(7)]];
    texture3d<float> fp_t_tcb_C [[id(8)]];
    sampler fp_t_tcb_CSmplr [[id(9)]];
    sampler fp_t_tcb_8Smplr_w [[id(10)]];
    sampler fp_t_tcb_ASmplr_w [[id(11)]];
    sampler fp_t_tcb_CSmplr_w [[id(12)]];
    constant dm_border_t* dm_border [[id(13)]];
};

struct main0_out
{
    float4 m_39 [[color(0)]];
};

struct main0_in
{
    float4 m_36 [[user(locn0)]];
};

static inline __attribute__((always_inline))
int _47(thread const int& _464, thread const int& _465, thread const int& _466, constant _10& support_buffer, thread float4& gl_FragCoord)
{
    int _469 = 1 + _465;
    float _471 = support_buffer._m5[_469].x;
    bool _474 = _471 == 1.0;
    if (_474)
    {
        return _464;
    }
    bool _476 = _471 < 0.0;
    if (_476)
    {
        float _478 = -_471;
        float _480 = float(_464);
        float _482 = _480 * _478;
        float _484 = gl_FragCoord.x;
        float _486 = gl_FragCoord.y;
        float _488 = (_466 != 0) ? _486 : _484;
        float _490 = mod(_488, _478);
        float _492 = _482 + _490;
        int _494 = int(_492);
        return _494;
    }
    float _496 = float(_464);
    float _498 = _496 * _471;
    int _500 = int(_498);
    return _500;
}

struct dm_blend_state { uint zero; uint round; };   // see dmsh_rewrite.py blend_zero
static inline __attribute__((always_inline)) float4 dm_bz(float4 c, uint m)
{
    m &= 3u;
    if (!((m == 1u && c.w == 0.0f) || (m == 2u && c.w == 1.0f))) return c;
    return float4(select(c.xyz, float3(0.0f), (as_type<uint3>(c.xyz) & uint3(0x7f800000u)) == uint3(0x7f800000u)), c.w);   // NaN or Inf by its bits: fast math may assume there is none
}
static inline __attribute__((always_inline)) float4 dm_rop(float4 c, uint m)
{
    m &= 7u;
    if (m == 0u) return c;
    if (m == 4u) {   // a 16-bit float target: the float truncated to a half's bits (toward zero), by the float32 exponent e
        uint4 u = as_type<uint4>(c), e = (u >> 23u) & 0xffu, sg = u & 0x80000000u;
        uint4 t = u & ~((uint4(1u) << (126u - clamp(e, 103u, 113u))) - 1u);   // 10 mantissa bits from e = 113 (2^-14, the smallest normal half), one fewer per exponent below
        t = select(t, sg, e < 103u);   // below the half denormal grid (2^-24): a signed zero
        t = select(t, sg | 0x477fe000u, e > 142u);   // past 65504: the largest finite half
        return as_type<float4>(select(t, u, e == 255u));   // NaN and Inf as they are
    }
    float4 s = m == 1u ? float4(255.0f) : (m == 2u ? float4(65535.0f) : float4(1023.0f, 1023.0f, 1023.0f, 3.0f));
    return rint(precise::clamp(c, 0.0f, 1.0f) * s) / s;   // precise: NaN goes to 0, as both store it; the product is float32's, rint rounds it to nearest even
}
constant bool dm_blend_off [[function_constant(217)]];   // abi.BLEND_OFF_FC: the pipeline's blend words are both 0 (nvn_mtl.m fn_off), so nothing to fix up
static inline __attribute__((always_inline)) void dm_blend0(thread main0_out& dm_o, constant dm_blend_state& dm_s)
{
    if (is_function_constant_defined(dm_blend_off) && dm_blend_off) return;
    uint m = dm_s.zero, r = dm_s.round;
    if ((m | r) == 0u) return;
    dm_o.m_39 = dm_rop(dm_bz(dm_o.m_39, m >> 0u), r >> 0u);
}

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0, float4 gl_FragCoord, constant dm_blend_state& dm_blend)
{
    main0_out out = {};
    float _51 = in.m_36.x;
    float _53 = _51 + (-0.5);
    float _55 = in.m_36.y;
    float _57 = _55 + (-0.5);
    float _59 = _53 * (*spvDescriptorSet0.fp_c4)._m0[0].x;
    float _61 = _57 * (*spvDescriptorSet0.fp_c4)._m0[0].x;
    float _63 = -_59;
    float _65 = _51 + _63;
    float _67 = -_61;
    float _69 = _55 + _67;
    float2 _241 = float2(_65, _69);
    float _71 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_241, float2(0.0), isnan(_241))), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_241, float2(0.0), isnan(_241))).x;
    float2 _253 = float2(_51, _55);
    float _73 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_253, float2(0.0), isnan(_253))), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_253, float2(0.0), isnan(_253))).y;
    float _75 = _51 + _59;
    float _77 = _55 + _61;
    float2 _267 = float2(_75, _77);
    float _79 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_267, float2(0.0), isnan(_267))), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_267, float2(0.0), isnan(_267))).z;
    float2 _275 = float2(_51, _55);
    float3 _83 = dm_bs(spvDescriptorSet0.fp_t_tcb_A.sample(spvDescriptorSet0.fp_t_tcb_ASmplr, select(_275, float2(0.0), isnan(_275))), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_A, spvDescriptorSet0.fp_t_tcb_ASmplr_w, select(_275, float2(0.0), isnan(_275))).xyz;
    float _85 = _83.x;
    float _87 = _83.y;
    float _89 = _83.z;
    float _91 = fma(_85, (*spvDescriptorSet0.fp_c4)._m0[1].x, _71);
    float _93 = fma(_87, (*spvDescriptorSet0.fp_c4)._m0[1].y, _73);
    float _95 = in.m_36.z;
    float _97 = fma(_89, (*spvDescriptorSet0.fp_c4)._m0[1].z, _79);
    float _99 = in.m_36.w;
    float _101 = _95 * _95;
    float _103 = fma(_99, _99, _101);
    float _105 = fma(_103, (*spvDescriptorSet0.fp_c4)._m0[0].y, 1.0);
    float _107 = 1.0 / _105;
    float _109 = _107 * _107;
    int _111 = 0;
    int _113 = 2;
    int _115 = 0;
    int _117 = _47(_111, _113, _115, (*spvDescriptorSet0.support_buffer), gl_FragCoord);
    int _119 = 0;
    int _121 = 2;
    int _123 = 1;
    int _125 = _47(_119, _121, _123, (*spvDescriptorSet0.support_buffer), gl_FragCoord);
    float _127 = spvDescriptorSet0.fp_t_tcb_E.read(uint2(int2(_117, _125)), 0).x;
    float _129 = _109 * _127;
    float _131 = _51 + (*spvDescriptorSet0.fp_c4)._m0[2].x;
    float _133 = _55 + (*spvDescriptorSet0.fp_c4)._m0[2].y;
    float _135 = _131 * 12.98980045318603515625;
    float _137 = fma(_133, 78.233001708984375, _135);
    float _139 = sin(_137);
    float _141 = _139 * 43758.546875;
    float _143 = floor(_141);
    float _145 = -_143;
    float _147 = _141 + _145;
    float _149 = _147 + (-0.5);
    float _151 = fma(_91, _129, 0.00266800005920231342315673828125);
    float _153 = fma(_93, _129, 0.00266800005920231342315673828125);
    float _155 = log2(_151);
    float _157 = fma(_97, _129, 0.00266800005920231342315673828125);
    float _159 = log2(_153);
    float _161 = log2(_157);
    float _163 = fma(_155, 0.071428574621677398681640625, 0.6108000278472900390625);
    float _165 = precise::clamp(_163, 0.0, 1.0);
    float _167 = fma(_159, 0.071428574621677398681640625, 0.6108000278472900390625);
    float _169 = precise::clamp(_167, 0.0, 1.0);
    float _171 = fma(_161, 0.071428574621677398681640625, 0.6108000278472900390625);
    float _173 = precise::clamp(_171, 0.0, 1.0);
    float _175 = fma(_165, 0.96875, 0.015625);
    float _177 = fma(_169, 0.96875, 0.015625);
    float _179 = fma(_173, 0.96875, 0.015625);
    float3 _409 = float3(_175, _177, _179);
    float3 _181 = dm_bs(spvDescriptorSet0.fp_t_tcb_C.sample(spvDescriptorSet0.fp_t_tcb_CSmplr, select(_409, float3(0.0), isnan(_409)), level(0.0)), spvDescriptorSet0.dm_border, 2u, spvDescriptorSet0.fp_t_tcb_C, spvDescriptorSet0.fp_t_tcb_CSmplr_w, select(_409, float3(0.0), isnan(_409)), level(0.0)).xyz;
    float _183 = _181.x;
    float _185 = _181.y;
    float _187 = _181.z;
    float _189 = _183 * 1.0499999523162841796875;
    float _191 = _185 * 1.0499999523162841796875;
    float _193 = _187 * 1.0499999523162841796875;
    float _195 = fma(_149, (*spvDescriptorSet0.fp_c4)._m0[2].z, _189);
    float _197 = fma(_149, (*spvDescriptorSet0.fp_c4)._m0[2].z, _191);
    float _199 = fma(_149, (*spvDescriptorSet0.fp_c4)._m0[2].z, _193);
    float _201 = _195 * 0.2989999949932098388671875;
    float _203 = fma(_197, 0.58700001239776611328125, _201);
    float _205 = fma(_199, 0.114000000059604644775390625, _203);
    out.m_39.x = _195;
    out.m_39.y = _197;
    out.m_39.z = _199;
    out.m_39.w = _205;
    dm_blend0(out, dm_blend);
    return out;
}
fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]], constant dm_blend_state& dm_blend [[buffer(28)]])
{
    main0_out out = dm_body_main0(in, spvDescriptorSet0, gl_FragCoord, dm_blend);
    return out;
}




struct dm_alpha_state { uint func; float ref; };   // NVN_ALPHA_FUNC_* and the reference (dmsh_alpha.py)
static inline bool dm_alpha_pass(float a, constant dm_alpha_state& s)
{
    switch (s.func)
    {
        case 1u: return false;
        case 2u: return a < s.ref;
        case 3u: return a == s.ref;
        case 4u: return a <= s.ref;
        case 5u: return a > s.ref;
        case 6u: return a != s.ref;
        case 7u: return a >= s.ref;
        default: return true;
    }
}

struct dm_logic_state { uint op; uint pad0, pad1, pad2; uint4 mask[8]; };   // NVN_LOGIC_OP_* and each colour target's channel masks (dmsh_logic.py)
static inline uint4 dm_logic(uint4 s, uint4 d, constant dm_logic_state& l, uint n)
{
    uint4 r;
    switch (l.op)
    {
        case 0u: r = uint4(0u); break;
        case 1u: r = s & d; break;
        case 2u: r = s & ~d; break;
        case 4u: r = ~s & d; break;
        case 5u: r = d; break;
        case 6u: r = s ^ d; break;
        case 7u: r = s | d; break;
        case 8u: r = ~(s | d); break;
        case 9u: r = ~(s ^ d); break;
        case 10u: r = ~d; break;
        case 11u: r = s | ~d; break;
        case 12u: r = ~s; break;
        case 13u: r = ~s | d; break;
        case 14u: r = ~(s & d); break;
        case 15u: r = uint4(~0u); break;
        default: r = s; break;
    }
    return r & l.mask[n];
}
static inline float4 dm_logic_norm(float4 s, float4 d, constant dm_logic_state& l, uint n)
{
    if (all(l.mask[n] == uint4(0u))) return s;   // not a normalized target: the operation does not apply
    float4 scale = float4(l.mask[n]);
    return float4(dm_logic(uint4(floor(saturate(s) * scale + 0.5f)), uint4(floor(saturate(d) * scale + 0.5f)), l, n)) / scale;
}
constant bool dm_ui0 [[function_constant(208)]];
constant bool dm_si0 [[function_constant(224)]];
constant bool dm_uf0 = !dm_ui0 && !dm_si0;
constant bool dm_at [[function_constant(232)]];
constant bool dm_lo [[function_constant(233)]];
constant bool dm_lfb0 [[function_constant(200)]];
constant bool dm_lfb0_dm_uf0 = dm_lfb0 && dm_uf0 && dm_lo;
constant bool dm_lfb0_dm_ui0 = dm_lfb0 && dm_ui0 && dm_lo;

struct main0_out_u
{
    float4 m_39 [[color(0), function_constant(dm_uf0)]];
    uint4 m_39_ui [[color(0), function_constant(dm_ui0)]];
    int4 m_39_si [[color(0), function_constant(dm_si0)]];
};

fragment main0_out_u main0_u(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]], constant dm_blend_state& dm_blend [[buffer(28)]], constant dm_alpha_state& dm_alpha [[buffer(30), function_constant(dm_at)]], float4 dm_fb0_dm_uf0 [[color(0), function_constant(dm_lfb0_dm_uf0)]], uint4 dm_fb0_dm_ui0 [[color(0), function_constant(dm_lfb0_dm_ui0)]], constant dm_logic_state& dm_lop [[buffer(29), function_constant(dm_lo)]])
{
    main0_out out = dm_body_main0(in, spvDescriptorSet0, gl_FragCoord, dm_blend);
    if (dm_at) { if (!dm_alpha_pass(float(out.m_39.w), dm_alpha)) discard_fragment(); }
    main0_out_u r = {};
    if (dm_ui0) r.m_39_ui = as_type<uint4>(out.m_39); else if (dm_si0) r.m_39_si = as_type<int4>(out.m_39); else r.m_39 = out.m_39;
    if (dm_lfb0_dm_uf0) r.m_39 = float4(dm_logic_norm(float4(r.m_39), dm_fb0_dm_uf0, dm_lop, 0u)); if (dm_lfb0_dm_ui0) r.m_39_ui = uint4(dm_logic(uint4(r.m_39_ui), dm_fb0_dm_ui0, dm_lop, 0u));
    return r;
}
