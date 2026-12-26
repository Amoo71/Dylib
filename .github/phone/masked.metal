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
    constant _16* fp_c2 [[id(1)]];
    constant _16* fp_c4 [[id(2)]];
    texture2d<float> fp_t_tcb_8 [[id(3)]];
    sampler fp_t_tcb_8Smplr [[id(4)]];
    texture2d<float> fp_t_tcb_C [[id(5)]];
    sampler fp_t_tcb_CSmplr [[id(6)]];
    texture2d<float> fp_t_tcb_A [[id(7)]];
    sampler fp_t_tcb_ASmplr [[id(8)]];
    sampler fp_t_tcb_8Smplr_w [[id(9)]];
    sampler fp_t_tcb_CSmplr_w [[id(10)]];
    sampler fp_t_tcb_ASmplr_w [[id(11)]];
    constant dm_border_t* dm_border [[id(12)]];
};

struct main0_out
{
    float4 m_46 [[color(0)]];
    float4 m_48 [[color(1)]];
    float4 m_50 [[color(2)]];
    float4 m_52 [[color(3)]];
};

struct main0_in
{
    float4 m_37 [[user(locn0)]];
    float4 m_39 [[user(locn1)]];
    float4 m_33 [[user(locn2)]];
};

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
    dm_o.m_46 = dm_rop(dm_bz(dm_o.m_46, m >> 0u), r >> 0u);
    dm_o.m_48 = dm_rop(dm_bz(dm_o.m_48, m >> 2u), r >> 3u);
    dm_o.m_50 = dm_rop(dm_bz(dm_o.m_50, m >> 4u), r >> 6u);
    dm_o.m_52 = dm_rop(dm_bz(dm_o.m_52, m >> 6u), r >> 9u);
}

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0, float4 gl_FragCoord, bool gl_FrontFacing, constant dm_blend_state& dm_blend)
{
    main0_out out = {};
    float _59 = in.m_33.x;
    float _61 = in.m_33.y;
    float2 _292 = float2(_59, _61);
    float4 _64 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_292, float2(0.0), isnan(_292))), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_292, float2(0.0), isnan(_292))).xyzw;
    float _66 = _64.x;
    float _68 = _64.y;
    float _70 = _64.z;
    float _72 = _64.w;
    float _74 = gl_FragCoord.x;
    float _76 = (*spvDescriptorSet0.support_buffer)._m5[0].x;
    float _78 = _74 / _76;
    float _80 = _78 + (*spvDescriptorSet0.fp_c2)._m0[118].x;
    float _82 = gl_FragCoord.y;
    float _84 = (*spvDescriptorSet0.support_buffer)._m5[0].x;
    float _86 = _82 / _84;
    float _88 = _86 + (*spvDescriptorSet0.fp_c2)._m0[118].y;
    float _90 = in.m_33.w;
    float _92 = _80 * 0.06710000336170196533203125;
    float _94 = fma(_88, 0.005830000154674053192138671875, _92);
    float _96 = _94 + 1.0;
    float _98 = floor(_96);
    float _100 = -_98;
    float _102 = _96 + _100;
    float _104 = in.m_33.z;
    float _106 = _102 + (-0.5);
    float2 _363 = float2(_104, _90);
    float _108 = dm_bs(spvDescriptorSet0.fp_t_tcb_C.sample(spvDescriptorSet0.fp_t_tcb_CSmplr, select(_363, float2(0.0), isnan(_363))), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_C, spvDescriptorSet0.fp_t_tcb_CSmplr_w, select(_363, float2(0.0), isnan(_363))).x;
    float _110 = _72 * _108;
    float _112 = fma(_106, (*spvDescriptorSet0.fp_c4)._m0[1].x, _110);
    float _114 = abs(_112);
    bool _117 = _114 < 1.1754943508222875079687365372222e-38;
    float _119 = _117 ? 0.0 : _112;
    float _121 = abs(0.33329999446868896484375);
    bool _123 = _121 < 1.1754943508222875079687365372222e-38;
    float _125 = _123 ? 0.0 : 0.33329999446868896484375;
    bool _127 = _119 < _125;
    if (_127)
    {
        discard_fragment();
    }
    float2 _399 = float2(_59, _61);
    float3 _131 = dm_bs(spvDescriptorSet0.fp_t_tcb_A.sample(spvDescriptorSet0.fp_t_tcb_ASmplr, select(_399, float2(0.0), isnan(_399))), spvDescriptorSet0.dm_border, 2u, spvDescriptorSet0.fp_t_tcb_A, spvDescriptorSet0.fp_t_tcb_ASmplr_w, select(_399, float2(0.0), isnan(_399))).xyz;
    float _133 = _131.x;
    float _135 = _131.y;
    float _137 = _131.z;
    float _139 = in.m_37.y;
    float _141 = fma(_133, 2.0, -1.0);
    float _143 = in.m_39.x;
    float _145 = fma(_135, 2.0, -1.0);
    float _147 = in.m_37.z;
    float _149 = fma(_137, 2.0, -1.0);
    float _151 = in.m_39.z;
    float _153 = _151 * _139;
    float _155 = in.m_39.y;
    float _157 = _143 * _147;
    float _159 = in.m_37.x;
    float _161 = _155 * _159;
    float _163 = -_153;
    float _165 = fma(_155, _147, _163);
    float _167 = -_157;
    float _169 = fma(_151, _159, _167);
    float _171 = -_161;
    float _173 = fma(_143, _139, _171);
    float _175 = _141 * _159;
    float _177 = _141 * _139;
    float _179 = _141 * _147;
    float _181 = fma(_145, _165, _175);
    float _183 = fma(_145, _169, _177);
    float _185 = fma(_145, _173, _179);
    float _187 = fma(_149, _143, _181);
    float _189 = fma(_149, _155, _183);
    float _191 = fma(_149, _151, _185);
    float _193 = _187 * _187;
    float _195 = fma(_189, _189, _193);
    float _197 = fma(_191, _191, _195);
    float _199 = abs(_197);
    float _201 = rsqrt(_199);
    float _203 = _187 * _201;
    float _205 = _189 * _201;
    float _207 = _191 * _201;
    float _209 = as_type<float>(gl_FrontFacing ? (-1) : 0);
    int _212 = ~as_type<int>(_209);
    bool _214 = 0 != _212;
    float _216 = _203;
    float _218 = _205;
    float _220 = _207;
    if (_214)
    {
        float _222 = -_203;
        float _224 = (-0.0) + _222;
        _216 = _224;
    }
    float _226 = _216;
    if (_214)
    {
        float _228 = -_205;
        float _230 = (-0.0) + _228;
        _218 = _230;
    }
    float _232 = _218;
    if (_214)
    {
        float _234 = -_207;
        float _236 = (-0.0) + _234;
        _220 = _236;
    }
    float _238 = _220;
    float _240 = _66 * (*spvDescriptorSet0.fp_c4)._m0[2].x;
    float _242 = _68 * (*spvDescriptorSet0.fp_c4)._m0[2].y;
    float _244 = _70 * (*spvDescriptorSet0.fp_c4)._m0[2].z;
    float _246 = _240 * (*spvDescriptorSet0.fp_c2)._m0[127].x;
    float _248 = _242 * (*spvDescriptorSet0.fp_c2)._m0[127].x;
    float _250 = _244 * (*spvDescriptorSet0.fp_c2)._m0[127].x;
    float _252 = _246 * (*spvDescriptorSet0.fp_c2)._m0[135].x;
    float _254 = _248 * (*spvDescriptorSet0.fp_c2)._m0[135].x;
    float _256 = _250 * (*spvDescriptorSet0.fp_c2)._m0[135].x;
    float _258 = fma(_226, 0.5, 0.5);
    float _260 = fma(_232, 0.5, 0.5);
    float _262 = fma(_238, 0.5, 0.5);
    float _264 = 0.0 + _66;
    float _266 = precise::clamp(_264, 0.0, 1.0);
    float _268 = 0.0 + _68;
    float _270 = precise::clamp(_268, 0.0, 1.0);
    float _272 = sqrt(_266);
    float _274 = 0.0 + _70;
    float _276 = precise::clamp(_274, 0.0, 1.0);
    float _278 = sqrt(_270);
    float _280 = sqrt(_276);
    out.m_46.x = _252;
    out.m_46.y = _254;
    out.m_46.z = _256;
    out.m_46.w = 0.0;
    out.m_48.x = _258;
    out.m_48.y = _260;
    out.m_48.z = _262;
    out.m_48.w = 1.0;
    out.m_50.x = 0.0;
    out.m_50.y = 0.5;
    out.m_50.z = (*spvDescriptorSet0.fp_c4)._m0[1].y;
    out.m_50.w = 0.02352941222488880157470703125;
    out.m_52.x = _272;
    out.m_52.y = _278;
    out.m_52.z = _280;
    out.m_52.w = (*spvDescriptorSet0.fp_c4)._m0[1].z;
    dm_blend0(out, dm_blend);
    return out;
}
fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]], bool gl_FrontFacing [[front_facing]], constant dm_blend_state& dm_blend [[buffer(28)]])
{
    main0_out out = dm_body_main0(in, spvDescriptorSet0, gl_FragCoord, gl_FrontFacing, dm_blend);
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
constant bool dm_du [[function_constant(234)]];
constant bool dm_ui0 [[function_constant(208)]];
constant bool dm_si0 [[function_constant(224)]];
constant bool dm_uf0 = !dm_ui0 && !dm_si0;
constant bool dm_ui1 [[function_constant(209)]];
constant bool dm_si1 [[function_constant(225)]];
constant bool dm_uf1 = !dm_ui1 && !dm_si1 && !dm_du;
constant bool dm_ui2 [[function_constant(210)]];
constant bool dm_si2 [[function_constant(226)]];
constant bool dm_uf2 = !dm_ui2 && !dm_si2 && !dm_du;
constant bool dm_ui3 [[function_constant(211)]];
constant bool dm_si3 [[function_constant(227)]];
constant bool dm_uf3 = !dm_ui3 && !dm_si3 && !dm_du;
constant bool dm_at [[function_constant(232)]];
constant bool dm_lo [[function_constant(233)]];
constant bool dm_lfb0 [[function_constant(200)]];
constant bool dm_lfb1 [[function_constant(201)]];
constant bool dm_lfb2 [[function_constant(202)]];
constant bool dm_lfb3 [[function_constant(203)]];
constant bool dm_lfb0_dm_uf0 = dm_lfb0 && dm_uf0 && dm_lo;
constant bool dm_lfb0_dm_ui0 = dm_lfb0 && dm_ui0 && dm_lo;
constant bool dm_lfb1_dm_uf1 = dm_lfb1 && dm_uf1 && dm_lo;
constant bool dm_lfb1_dm_ui1 = dm_lfb1 && dm_ui1 && dm_lo;
constant bool dm_lfb2_dm_uf2 = dm_lfb2 && dm_uf2 && dm_lo;
constant bool dm_lfb2_dm_ui2 = dm_lfb2 && dm_ui2 && dm_lo;
constant bool dm_lfb3_dm_uf3 = dm_lfb3 && dm_uf3 && dm_lo;
constant bool dm_lfb3_dm_ui3 = dm_lfb3 && dm_ui3 && dm_lo;

struct main0_out_u
{
    float4 m_46 [[color(0), function_constant(dm_uf0)]];
    uint4 m_46_ui [[color(0), function_constant(dm_ui0)]];
    int4 m_46_si [[color(0), function_constant(dm_si0)]];
    float4 m_48 [[color(1), function_constant(dm_uf1)]];
    uint4 m_48_ui [[color(1), function_constant(dm_ui1)]];
    int4 m_48_si [[color(1), function_constant(dm_si1)]];
    float4 m_48_du [[color(0), index(1), function_constant(dm_du)]];
    float4 m_50 [[color(2), function_constant(dm_uf2)]];
    uint4 m_50_ui [[color(2), function_constant(dm_ui2)]];
    int4 m_50_si [[color(2), function_constant(dm_si2)]];
    float4 m_52 [[color(3), function_constant(dm_uf3)]];
    uint4 m_52_ui [[color(3), function_constant(dm_ui3)]];
    int4 m_52_si [[color(3), function_constant(dm_si3)]];
};

fragment main0_out_u main0_u(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]], bool gl_FrontFacing [[front_facing]], constant dm_blend_state& dm_blend [[buffer(28)]], constant dm_alpha_state& dm_alpha [[buffer(30), function_constant(dm_at)]], float4 dm_fb0_dm_uf0 [[color(0), function_constant(dm_lfb0_dm_uf0)]], uint4 dm_fb0_dm_ui0 [[color(0), function_constant(dm_lfb0_dm_ui0)]], float4 dm_fb1_dm_uf1 [[color(1), function_constant(dm_lfb1_dm_uf1)]], uint4 dm_fb1_dm_ui1 [[color(1), function_constant(dm_lfb1_dm_ui1)]], float4 dm_fb2_dm_uf2 [[color(2), function_constant(dm_lfb2_dm_uf2)]], uint4 dm_fb2_dm_ui2 [[color(2), function_constant(dm_lfb2_dm_ui2)]], float4 dm_fb3_dm_uf3 [[color(3), function_constant(dm_lfb3_dm_uf3)]], uint4 dm_fb3_dm_ui3 [[color(3), function_constant(dm_lfb3_dm_ui3)]], constant dm_logic_state& dm_lop [[buffer(29), function_constant(dm_lo)]])
{
    main0_out out = dm_body_main0(in, spvDescriptorSet0, gl_FragCoord, gl_FrontFacing, dm_blend);
    if (dm_at) { if (!dm_alpha_pass(float(out.m_46.w), dm_alpha)) discard_fragment(); }
    main0_out_u r = {};
    if (dm_ui0) r.m_46_ui = as_type<uint4>(out.m_46); else if (dm_si0) r.m_46_si = as_type<int4>(out.m_46); else r.m_46 = out.m_46;
    if (dm_du) r.m_48_du = out.m_48; else if (dm_ui1) r.m_48_ui = as_type<uint4>(out.m_48); else if (dm_si1) r.m_48_si = as_type<int4>(out.m_48); else r.m_48 = out.m_48;
    if (!dm_du) { if (dm_ui2) r.m_50_ui = as_type<uint4>(out.m_50); else if (dm_si2) r.m_50_si = as_type<int4>(out.m_50); else r.m_50 = out.m_50; }
    if (!dm_du) { if (dm_ui3) r.m_52_ui = as_type<uint4>(out.m_52); else if (dm_si3) r.m_52_si = as_type<int4>(out.m_52); else r.m_52 = out.m_52; }
    if (dm_lfb0_dm_uf0) r.m_46 = float4(dm_logic_norm(float4(r.m_46), dm_fb0_dm_uf0, dm_lop, 0u)); if (dm_lfb0_dm_ui0) r.m_46_ui = uint4(dm_logic(uint4(r.m_46_ui), dm_fb0_dm_ui0, dm_lop, 0u)); if (dm_lfb1_dm_uf1) r.m_48 = float4(dm_logic_norm(float4(r.m_48), dm_fb1_dm_uf1, dm_lop, 1u)); if (dm_lfb1_dm_ui1) r.m_48_ui = uint4(dm_logic(uint4(r.m_48_ui), dm_fb1_dm_ui1, dm_lop, 1u)); if (dm_lfb2_dm_uf2) r.m_50 = float4(dm_logic_norm(float4(r.m_50), dm_fb2_dm_uf2, dm_lop, 2u)); if (dm_lfb2_dm_ui2) r.m_50_ui = uint4(dm_logic(uint4(r.m_50_ui), dm_fb2_dm_ui2, dm_lop, 2u)); if (dm_lfb3_dm_uf3) r.m_52 = float4(dm_logic_norm(float4(r.m_52), dm_fb3_dm_uf3, dm_lop, 3u)); if (dm_lfb3_dm_ui3) r.m_52_ui = uint4(dm_logic(uint4(r.m_52_ui), dm_fb3_dm_ui3, dm_lop, 3u));
    return r;
}
