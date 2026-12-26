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
    uint _m1[8];
    float4 _m2;
    float4 _m3;
    int _m4;
    float _m5[73];
    int4 _m6;
    int _m7;
};

struct _16
{
    float4 _m0[4096];
};

struct spvDescriptorSetBuffer0
{
    constant _16* fp_c4 [[id(0)]];
    constant _16* fp_c3 [[id(1)]];
    constant _16* fp_c2 [[id(2)]];
    texture2d<float> fp_t_tcb_E [[id(3)]];
    sampler fp_t_tcb_ESmplr [[id(4)]];
    texture2d<float> fp_t_tcb_A [[id(5)]];
    sampler fp_t_tcb_ASmplr [[id(6)]];
    texture2d<float> fp_t_tcb_C [[id(7)]];
    sampler fp_t_tcb_CSmplr [[id(8)]];
    texture2d<float> fp_t_tcb_8 [[id(9)]];
    sampler fp_t_tcb_8Smplr [[id(10)]];
    texture2d<float> fp_t_tcb_10 [[id(11)]];
    sampler fp_t_tcb_10Smplr [[id(12)]];
    sampler fp_t_tcb_ESmplr_w [[id(13)]];
    sampler fp_t_tcb_ASmplr_w [[id(14)]];
    sampler fp_t_tcb_CSmplr_w [[id(15)]];
    sampler fp_t_tcb_8Smplr_w [[id(16)]];
    sampler fp_t_tcb_10Smplr_w [[id(17)]];
    constant dm_border_t* dm_border [[id(18)]];
};

struct main0_out
{
    float4 m_50 [[color(0)]];
    float4 m_52 [[color(1)]];
    float4 m_54 [[color(2)]];
    float4 m_56 [[color(3)]];
    float4 m_58 [[color(4)]];
};

struct main0_in
{
    float4 m_41 [[user(locn0)]];
    float4 m_43 [[user(locn1)]];
    float4 m_39 [[user(locn2)]];
    float4 m_45 [[user(locn3)]];
    float4 m_47 [[user(locn4)]];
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
    dm_o.m_50 = dm_rop(dm_bz(dm_o.m_50, m >> 0u), r >> 0u);
    dm_o.m_52 = dm_rop(dm_bz(dm_o.m_52, m >> 2u), r >> 3u);
    dm_o.m_54 = dm_rop(dm_bz(dm_o.m_54, m >> 4u), r >> 6u);
    dm_o.m_56 = dm_rop(dm_bz(dm_o.m_56, m >> 6u), r >> 9u);
    dm_o.m_58 = dm_rop(dm_bz(dm_o.m_58, m >> 8u), r >> 12u);
}

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0, constant dm_blend_state& dm_blend)
{
    main0_out out = {};
    float _65 = in.m_39.x;
    float _67 = in.m_41.y;
    float _69 = fma(_65, (*spvDescriptorSet0.fp_c4)._m0[0].x, (*spvDescriptorSet0.fp_c4)._m0[0].z);
    float _71 = in.m_39.y;
    float _73 = in.m_43.x;
    float _75 = fma(_71, (*spvDescriptorSet0.fp_c4)._m0[0].y, (*spvDescriptorSet0.fp_c4)._m0[0].w);
    float _77 = in.m_41.z;
    float _79 = _69 * (*spvDescriptorSet0.fp_c4)._m0[1].x;
    float _81 = in.m_43.y;
    float _83 = _75 * (*spvDescriptorSet0.fp_c4)._m0[1].x;
    float _85 = in.m_41.x;
    float2 _520 = float2(_79, _83);
    float2 _89 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_520, float2(0.0), isnan(_520))), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_520, float2(0.0), isnan(_520))).xy;
    float _91 = _89.x;
    float _93 = _89.y;
    float _95 = in.m_43.w;
    float _97 = fma(_91, 2.0, -1.0);
    float _99 = fma(_93, 2.0, -1.0);
    float2 _543 = float2(_69, _75);
    float2 _101 = dm_bs(spvDescriptorSet0.fp_t_tcb_A.sample(spvDescriptorSet0.fp_t_tcb_ASmplr, select(_543, float2(0.0), isnan(_543))), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_A, spvDescriptorSet0.fp_t_tcb_ASmplr_w, select(_543, float2(0.0), isnan(_543))).xy;
    float _103 = _101.x;
    float _105 = _101.y;
    float _107 = fma(_103, 2.0, -1.0);
    float _109 = fma(_105, 2.0, -1.0);
    float _111 = fma(_97, (*spvDescriptorSet0.fp_c4)._m0[1].y, _107);
    float _113 = fma(_99, (*spvDescriptorSet0.fp_c4)._m0[1].y, _109);
    float _115 = in.m_43.z;
    float _117 = _111 * _111;
    float _119 = fma(_113, _113, _117);
    float _121 = -_119;
    float _123 = _121 + 1.0;
    float _125 = precise::clamp(_123, 0.0, 1.0);
    float _127 = sqrt(_125);
    float _129 = _115 * _67;
    float _131 = _73 * _77;
    float _133 = _81 * _85;
    float _135 = -_129;
    float _137 = fma(_81, _77, _135);
    float _139 = -_131;
    float _141 = fma(_115, _85, _139);
    float _143 = -_133;
    float _145 = fma(_73, _67, _143);
    float _147 = _137 * _95;
    float _149 = _141 * _95;
    float _151 = _145 * _95;
    float _153 = _111 * _85;
    float _155 = _111 * _67;
    float _157 = _111 * _77;
    float _159 = fma(_113, _147, _153);
    float _161 = in.m_45.z;
    float _163 = fma(_113, _149, _155);
    float _165 = fma(_113, _151, _157);
    float _167 = fma(_127, _73, _159);
    float _169 = fma(_127, _81, _163);
    float _171 = in.m_45.y;
    float _173 = fma(_127, _115, _165);
    float _175 = _167 * _167;
    float _177 = fma(_169, _169, _175);
    float _179 = fma(_173, _173, _177);
    float _181 = abs(_179);
    float _183 = rsqrt(_181);
    float _185 = _167 * _183;
    float _187 = _169 * _183;
    float _189 = _173 * _183;
    float2 _684 = float2(_69, _75);
    float3 _193 = dm_bs(spvDescriptorSet0.fp_t_tcb_C.sample(spvDescriptorSet0.fp_t_tcb_CSmplr, select(_684, float2(0.0), isnan(_684))), spvDescriptorSet0.dm_border, 2u, spvDescriptorSet0.fp_t_tcb_C, spvDescriptorSet0.fp_t_tcb_CSmplr_w, select(_684, float2(0.0), isnan(_684))).xyz;
    float _195 = _193.x;
    float _197 = _193.y;
    float _199 = _193.z;
    float _201 = in.m_45.x;
    float _203 = _199 * (*spvDescriptorSet0.fp_c4)._m0[2].z;
    float _205 = _195 + (-1.0);
    float _207 = fma(_205, (*spvDescriptorSet0.fp_c4)._m0[2].w, 1.0);
    float2 _710 = float2(_69, _75);
    float3 _209 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_710, float2(0.0), isnan(_710))), spvDescriptorSet0.dm_border, 3u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_710, float2(0.0), isnan(_710))).xyz;
    float _211 = _209.x;
    float _213 = _209.y;
    float _215 = _209.z;
    float _217 = in.m_47.x;
    float _219 = -(*spvDescriptorSet0.fp_c4)._m0[3].x;
    float _221 = _219 + (*spvDescriptorSet0.fp_c4)._m0[4].x;
    float _223 = fma(_221, _217, (*spvDescriptorSet0.fp_c4)._m0[3].x);
    float _225 = -(*spvDescriptorSet0.fp_c4)._m0[3].y;
    float _227 = _225 + (*spvDescriptorSet0.fp_c4)._m0[4].y;
    float _229 = fma(_227, _217, (*spvDescriptorSet0.fp_c4)._m0[3].y);
    float _231 = -(*spvDescriptorSet0.fp_c4)._m0[3].z;
    float _233 = _231 + (*spvDescriptorSet0.fp_c4)._m0[4].z;
    float _235 = fma(_233, _217, (*spvDescriptorSet0.fp_c4)._m0[3].z);
    float _237 = _211 * _223;
    float _239 = precise::clamp(_237, 0.0, 1.0);
    float _241 = in.m_39.z;
    float _243 = _213 * _229;
    float _245 = precise::clamp(_243, 0.0, 1.0);
    float _247 = in.m_39.w;
    float _249 = _215 * _235;
    float _251 = precise::clamp(_249, 0.0, 1.0);
    float _253 = _247 * 0.5;
    float2 _785 = float2(_241, _253);
    float4 _256 = dm_bs(spvDescriptorSet0.fp_t_tcb_10.sample(spvDescriptorSet0.fp_t_tcb_10Smplr, select(_785, float2(0.0), isnan(_785))), spvDescriptorSet0.dm_border, 4u, spvDescriptorSet0.fp_t_tcb_10, spvDescriptorSet0.fp_t_tcb_10Smplr_w, select(_785, float2(0.0), isnan(_785))).xyzw;
    float _258 = _256.x;
    float _260 = _256.y;
    float _262 = _256.z;
    float _264 = _256.w;
    float _266 = _258 * _258;
    float _268 = _260 * _260;
    float _270 = _262 * _262;
    float _272 = _266 * (*spvDescriptorSet0.fp_c3)._m0[12].x;
    float _274 = _268 * (*spvDescriptorSet0.fp_c3)._m0[12].y;
    float _276 = _270 * (*spvDescriptorSet0.fp_c3)._m0[12].z;
    float _278 = fma(_264, 16.0, -8.0);
    float _280 = exp2(_278);
    float _282 = _280 + (-0.00390625);
    float _284 = _272 * _282;
    float _286 = _274 * _282;
    float _288 = _276 * _282;
    float _290 = fma(_247, 0.5, 0.5);
    float2 _843 = float2(_241, _290);
    float4 _292 = dm_bs(spvDescriptorSet0.fp_t_tcb_10.sample(spvDescriptorSet0.fp_t_tcb_10Smplr, select(_843, float2(0.0), isnan(_843))), spvDescriptorSet0.dm_border, 4u, spvDescriptorSet0.fp_t_tcb_10, spvDescriptorSet0.fp_t_tcb_10Smplr_w, select(_843, float2(0.0), isnan(_843))).xyzw;
    float _294 = _292.x;
    float _296 = _292.y;
    float _298 = _292.z;
    float _300 = _292.w;
    float _302 = fma(_294, (*spvDescriptorSet0.fp_c3)._m0[10].x, (*spvDescriptorSet0.fp_c3)._m0[11].x);
    float _304 = fma(_296, (*spvDescriptorSet0.fp_c3)._m0[10].y, (*spvDescriptorSet0.fp_c3)._m0[11].y);
    float _306 = fma(_298, (*spvDescriptorSet0.fp_c3)._m0[10].z, (*spvDescriptorSet0.fp_c3)._m0[11].z);
    float _308 = fma(_300, (*spvDescriptorSet0.fp_c3)._m0[10].w, (*spvDescriptorSet0.fp_c3)._m0[11].w);
    float _310 = _302 * _187;
    float _312 = fma(_304, _189, _310);
    float _314 = fma(_306, _185, _312);
    float _316 = _308 + _314;
    int _319 = as_type<int>(_316) << 1;
    bool _323 = _319 == 0;
    float _325 = precise::max(0.0, _316);
    float _327 = _323 ? 0.0 : _325;
    float _329 = _284 * _327;
    float _331 = _286 * _327;
    float _333 = _288 * _327;
    float _335 = _201 * _201;
    float _337 = fma(_171, _171, _335);
    float _339 = fma(_161, _161, _337);
    float _341 = abs(_339);
    float _343 = rsqrt(_341);
    float _345 = -_343;
    float _347 = _201 * _345;
    float _349 = -_343;
    float _351 = _171 * _349;
    float _353 = sqrt(_239);
    float _355 = -_343;
    float _357 = _161 * _355;
    float _359 = sqrt(_245);
    float _361 = _185 * _347;
    float _363 = fma(_187, _351, _361);
    float _365 = fma(_189, _357, _363);
    float _367 = precise::clamp(_365, 0.0, 1.0);
    float _369 = -_367;
    float _371 = _369 + 1.0;
    float _373 = log2(_371);
    bool _375 = _373 == 0.0;
    bool _377 = (*spvDescriptorSet0.fp_c4)._m0[5].x == 0.0;
    bool _379 = _375 || _377;
    float _381 = _373 * (*spvDescriptorSet0.fp_c4)._m0[5].x;
    float _383 = _379 ? 0.0 : _381;
    float _385 = exp2(_383);
    float _387 = _385 * (*spvDescriptorSet0.fp_c4)._m0[5].y;
    float _389 = _239 * _203;
    float _391 = _245 * _203;
    float _393 = _251 * _203;
    float _395 = -_389;
    float _397 = _239 + _395;
    float _399 = sqrt(_251);
    float _401 = -_391;
    float _403 = _245 + _401;
    float _405 = -_393;
    float _407 = _251 + _405;
    float _409 = in.m_47.y;
    float _411 = _329 * _397;
    float _413 = _331 * _403;
    float _415 = _333 * _407;
    float _417 = _411 * _207;
    float _419 = _413 * _207;
    float _421 = _415 * _207;
    float _423 = _417 * (*spvDescriptorSet0.fp_c2)._m0[127].x;
    float _425 = _419 * (*spvDescriptorSet0.fp_c2)._m0[127].x;
    float _427 = _421 * (*spvDescriptorSet0.fp_c2)._m0[127].x;
    float _429 = fma(_387, (*spvDescriptorSet0.fp_c4)._m0[6].x, _423);
    float _431 = fma(_387, (*spvDescriptorSet0.fp_c4)._m0[6].y, _425);
    float _433 = fma(_387, (*spvDescriptorSet0.fp_c4)._m0[6].z, _427);
    float _435 = _429 * (*spvDescriptorSet0.fp_c2)._m0[135].x;
    float _437 = _431 * (*spvDescriptorSet0.fp_c2)._m0[135].x;
    float _439 = _433 * (*spvDescriptorSet0.fp_c2)._m0[135].x;
    float _441 = fma(_185, 0.5, 0.5);
    float _443 = fma(_187, 0.5, 0.5);
    float _445 = fma(_189, 0.5, 0.5);
    float _447 = -(*spvDescriptorSet0.fp_c4)._m0[2].x;
    float _449 = _447 + (*spvDescriptorSet0.fp_c4)._m0[2].y;
    float _451 = fma(_449, _197, (*spvDescriptorSet0.fp_c4)._m0[2].x);
    float _453 = trunc((*spvDescriptorSet0.fp_c3)._m0[5].y);
    int _455 = int(_453);
    float _457 = float(_455);
    float _459 = _457 + 1.0;
    float _461 = _459 * 0.0039215688593685626983642578125;
    float _463 = _329 * 0.300000011920928955078125;
    float _465 = fma(_331, 0.589999973773956298828125, _463);
    float _467 = fma(_333, 0.10999999940395355224609375, _465);
    float _469 = fma(_467, 255.0, 0.5);
    float _471 = in.m_47.z;
    float _473 = _469 * 0.0039215688593685626983642578125;
    float _475 = in.m_47.w;
    out.m_50.x = _435;
    out.m_50.y = _437;
    out.m_50.z = _439;
    out.m_50.w = _331;
    out.m_52.x = _441;
    out.m_52.y = _443;
    out.m_52.z = _445;
    out.m_52.w = (*spvDescriptorSet0.fp_c3)._m0[5].x;
    out.m_54.x = _203;
    out.m_54.y = (*spvDescriptorSet0.fp_c4)._m0[5].z;
    out.m_54.z = _451;
    out.m_54.w = _461;
    out.m_56.x = _353;
    out.m_56.y = _359;
    out.m_56.z = _399;
    out.m_56.w = _473;
    out.m_58.x = _409;
    out.m_58.y = _471;
    out.m_58.z = _475;
    out.m_58.w = _207;
    dm_blend0(out, dm_blend);
    return out;
}
fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], constant dm_blend_state& dm_blend [[buffer(28)]])
{
    main0_out out = dm_body_main0(in, spvDescriptorSet0, dm_blend);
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
constant bool dm_ui4 [[function_constant(212)]];
constant bool dm_si4 [[function_constant(228)]];
constant bool dm_uf4 = !dm_ui4 && !dm_si4 && !dm_du;
constant bool dm_at [[function_constant(232)]];
constant bool dm_lo [[function_constant(233)]];
constant bool dm_lfb0 [[function_constant(200)]];
constant bool dm_lfb1 [[function_constant(201)]];
constant bool dm_lfb2 [[function_constant(202)]];
constant bool dm_lfb3 [[function_constant(203)]];
constant bool dm_lfb4 [[function_constant(204)]];
constant bool dm_lfb0_dm_uf0 = dm_lfb0 && dm_uf0 && dm_lo;
constant bool dm_lfb0_dm_ui0 = dm_lfb0 && dm_ui0 && dm_lo;
constant bool dm_lfb1_dm_uf1 = dm_lfb1 && dm_uf1 && dm_lo;
constant bool dm_lfb1_dm_ui1 = dm_lfb1 && dm_ui1 && dm_lo;
constant bool dm_lfb2_dm_uf2 = dm_lfb2 && dm_uf2 && dm_lo;
constant bool dm_lfb2_dm_ui2 = dm_lfb2 && dm_ui2 && dm_lo;
constant bool dm_lfb3_dm_uf3 = dm_lfb3 && dm_uf3 && dm_lo;
constant bool dm_lfb3_dm_ui3 = dm_lfb3 && dm_ui3 && dm_lo;
constant bool dm_lfb4_dm_uf4 = dm_lfb4 && dm_uf4 && dm_lo;
constant bool dm_lfb4_dm_ui4 = dm_lfb4 && dm_ui4 && dm_lo;

struct main0_out_u
{
    float4 m_50 [[color(0), function_constant(dm_uf0)]];
    uint4 m_50_ui [[color(0), function_constant(dm_ui0)]];
    int4 m_50_si [[color(0), function_constant(dm_si0)]];
    float4 m_52 [[color(1), function_constant(dm_uf1)]];
    uint4 m_52_ui [[color(1), function_constant(dm_ui1)]];
    int4 m_52_si [[color(1), function_constant(dm_si1)]];
    float4 m_52_du [[color(0), index(1), function_constant(dm_du)]];
    float4 m_54 [[color(2), function_constant(dm_uf2)]];
    uint4 m_54_ui [[color(2), function_constant(dm_ui2)]];
    int4 m_54_si [[color(2), function_constant(dm_si2)]];
    float4 m_56 [[color(3), function_constant(dm_uf3)]];
    uint4 m_56_ui [[color(3), function_constant(dm_ui3)]];
    int4 m_56_si [[color(3), function_constant(dm_si3)]];
    float4 m_58 [[color(4), function_constant(dm_uf4)]];
    uint4 m_58_ui [[color(4), function_constant(dm_ui4)]];
    int4 m_58_si [[color(4), function_constant(dm_si4)]];
};

fragment main0_out_u main0_u(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], constant dm_blend_state& dm_blend [[buffer(28)]], constant dm_alpha_state& dm_alpha [[buffer(30), function_constant(dm_at)]], float4 dm_fb0_dm_uf0 [[color(0), function_constant(dm_lfb0_dm_uf0)]], uint4 dm_fb0_dm_ui0 [[color(0), function_constant(dm_lfb0_dm_ui0)]], float4 dm_fb1_dm_uf1 [[color(1), function_constant(dm_lfb1_dm_uf1)]], uint4 dm_fb1_dm_ui1 [[color(1), function_constant(dm_lfb1_dm_ui1)]], float4 dm_fb2_dm_uf2 [[color(2), function_constant(dm_lfb2_dm_uf2)]], uint4 dm_fb2_dm_ui2 [[color(2), function_constant(dm_lfb2_dm_ui2)]], float4 dm_fb3_dm_uf3 [[color(3), function_constant(dm_lfb3_dm_uf3)]], uint4 dm_fb3_dm_ui3 [[color(3), function_constant(dm_lfb3_dm_ui3)]], float4 dm_fb4_dm_uf4 [[color(4), function_constant(dm_lfb4_dm_uf4)]], uint4 dm_fb4_dm_ui4 [[color(4), function_constant(dm_lfb4_dm_ui4)]], constant dm_logic_state& dm_lop [[buffer(29), function_constant(dm_lo)]])
{
    main0_out out = dm_body_main0(in, spvDescriptorSet0, dm_blend);
    if (dm_at) { if (!dm_alpha_pass(float(out.m_50.w), dm_alpha)) discard_fragment(); }
    main0_out_u r = {};
    if (dm_ui0) r.m_50_ui = as_type<uint4>(out.m_50); else if (dm_si0) r.m_50_si = as_type<int4>(out.m_50); else r.m_50 = out.m_50;
    if (dm_du) r.m_52_du = out.m_52; else if (dm_ui1) r.m_52_ui = as_type<uint4>(out.m_52); else if (dm_si1) r.m_52_si = as_type<int4>(out.m_52); else r.m_52 = out.m_52;
    if (!dm_du) { if (dm_ui2) r.m_54_ui = as_type<uint4>(out.m_54); else if (dm_si2) r.m_54_si = as_type<int4>(out.m_54); else r.m_54 = out.m_54; }
    if (!dm_du) { if (dm_ui3) r.m_56_ui = as_type<uint4>(out.m_56); else if (dm_si3) r.m_56_si = as_type<int4>(out.m_56); else r.m_56 = out.m_56; }
    if (!dm_du) { if (dm_ui4) r.m_58_ui = as_type<uint4>(out.m_58); else if (dm_si4) r.m_58_si = as_type<int4>(out.m_58); else r.m_58 = out.m_58; }
    if (dm_lfb0_dm_uf0) r.m_50 = float4(dm_logic_norm(float4(r.m_50), dm_fb0_dm_uf0, dm_lop, 0u)); if (dm_lfb0_dm_ui0) r.m_50_ui = uint4(dm_logic(uint4(r.m_50_ui), dm_fb0_dm_ui0, dm_lop, 0u)); if (dm_lfb1_dm_uf1) r.m_52 = float4(dm_logic_norm(float4(r.m_52), dm_fb1_dm_uf1, dm_lop, 1u)); if (dm_lfb1_dm_ui1) r.m_52_ui = uint4(dm_logic(uint4(r.m_52_ui), dm_fb1_dm_ui1, dm_lop, 1u)); if (dm_lfb2_dm_uf2) r.m_54 = float4(dm_logic_norm(float4(r.m_54), dm_fb2_dm_uf2, dm_lop, 2u)); if (dm_lfb2_dm_ui2) r.m_54_ui = uint4(dm_logic(uint4(r.m_54_ui), dm_fb2_dm_ui2, dm_lop, 2u)); if (dm_lfb3_dm_uf3) r.m_56 = float4(dm_logic_norm(float4(r.m_56), dm_fb3_dm_uf3, dm_lop, 3u)); if (dm_lfb3_dm_ui3) r.m_56_ui = uint4(dm_logic(uint4(r.m_56_ui), dm_fb3_dm_ui3, dm_lop, 3u)); if (dm_lfb4_dm_uf4) r.m_58 = float4(dm_logic_norm(float4(r.m_58), dm_fb4_dm_uf4, dm_lop, 4u)); if (dm_lfb4_dm_ui4) r.m_58_ui = uint4(dm_logic(uint4(r.m_58_ui), dm_fb4_dm_ui4, dm_lop, 4u));
    return r;
}
