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

template<typename T>
[[clang::optnone]] T spvFAdd(T l, T r)
{
    return fma(T(1), l, r);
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
    texture2d<float> fp_t_tcb_8 [[id(1)]];
    sampler fp_t_tcb_8Smplr [[id(2)]];
    texture2d<float> fp_t_tcb_E [[id(3)]];
    sampler fp_t_tcb_ESmplr [[id(4)]];
    texture2d<float> fp_t_tcb_C [[id(5)]];
    sampler fp_t_tcb_CSmplr [[id(6)]];
    texture2d<float> fp_t_tcb_A [[id(7)]];
    sampler fp_t_tcb_ASmplr [[id(8)]];
    sampler fp_t_tcb_8Smplr_w [[id(9)]];
    sampler fp_t_tcb_ESmplr_w [[id(10)]];
    sampler fp_t_tcb_CSmplr_w [[id(11)]];
    sampler fp_t_tcb_ASmplr_w [[id(12)]];
    constant dm_border_t* dm_border [[id(13)]];
};

struct main0_out
{
    float4 m_36 [[color(0)]];
    float4 m_38 [[color(1)]];
};

struct main0_in
{
    float4 m_33 [[user(locn0)]];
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
    dm_o.m_36 = dm_rop(dm_bz(dm_o.m_36, m >> 0u), r >> 0u);
    dm_o.m_38 = dm_rop(dm_bz(dm_o.m_38, m >> 2u), r >> 3u);
}

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0, constant dm_blend_state& dm_blend)
{
    main0_out out = {};
    bool _1366 = false;
    float _45 = in.m_33.x;
    float _47 = -(*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _49 = (-0.0) + _47;
    float _51 = -(*spvDescriptorSet0.fp_c4)._m0[0].w;
    float _53 = (-0.0) + _51;
    float _55 = -(*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _57 = _45 + _55;
    float _59 = in.m_33.y;
    float _61 = -(*spvDescriptorSet0.fp_c4)._m0[0].w;
    float _63 = _59 + _61;
    float2 _1670 = float2(_57, _63);
    float3 _67 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_1670, float2(0.0), isnan(_1670)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_1670, float2(0.0), isnan(_1670)), level(0.0)).xyz;
    float _69 = _67.x;
    float _71 = _67.y;
    float _73 = _67.z;
    float2 _1687 = float2(_57, _63);
    float _75 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_1687, float2(0.0), isnan(_1687)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_1687, float2(0.0), isnan(_1687)), level(0.0)).x;
    float _77 = fma(_71, 2.0, _69);
    float _79 = _73 + _77;
    float _81 = _69 + _69;
    float _83 = fma(_73, -2.0, _81);
    float _85 = -_69;
    float _87 = (-0.0) + _85;
    float _89 = fma(_71, 2.0, _87);
    float _91 = -_73;
    float _93 = _91 + _89;
    float _95 = spvFAdd(_79, 4.0);
    float _97 = 1.0 / _95;
    float _99 = _97 * 0.010254897177219390869140625;
    float _101 = _79 * _99;
    float _103 = _83 * _99;
    float _105 = _93 * _99;
    int _108 = 1315859240 | as_type<int>(_79);
    int _110 = _108 << 1;
    bool _114 = _110 == 0;
    float _116 = precise::min(1000000000.0, _79);
    int _118 = _114 ? _108 : as_type<int>(_116);
    int _120 = 1315859240 | as_type<int>(_83);
    int _122 = _120 << 1;
    bool _124 = _122 == 0;
    float _126 = precise::min(1000000000.0, _83);
    int _128 = _124 ? _120 : as_type<int>(_126);
    int _130 = 1315859240 | as_type<int>(_93);
    int _132 = _130 << 1;
    bool _134 = _132 == 0;
    float _136 = precise::min(1000000000.0, _93);
    int _138 = _134 ? _130 : as_type<int>(_136);
    int _140 = (-831624408) | as_type<int>(_79);
    int _142 = _140 << 1;
    bool _144 = _142 == 0;
    int _146 = (-831624408) & as_type<int>(_79);
    float _148 = precise::max(-1000000000.0, _79);
    int _150 = _144 ? _146 : as_type<int>(_148);
    int _152 = (-831624408) | as_type<int>(_83);
    int _154 = _152 << 1;
    bool _156 = _154 == 0;
    int _158 = (-831624408) & as_type<int>(_83);
    float _160 = precise::max(-1000000000.0, _83);
    int _162 = _156 ? _158 : as_type<int>(_160);
    int _164 = (-831624408) | as_type<int>(_93);
    int _166 = _164 << 1;
    bool _168 = _166 == 0;
    int _170 = (-831624408) & as_type<int>(_93);
    float _172 = precise::max(-1000000000.0, _93);
    int _174 = _168 ? _170 : as_type<int>(_172);
    float _176 = abs(_75);
    bool _178 = _176 < 1.1754943508222875079687365372222e-38;
    float _180 = _178 ? 0.0 : _75;
    bool _182 = 0.0 < _180;
    float _184 = _75;
    float _186 = _49;
    float _188 = _53;
    if (!_182)
    {
        _184 = 0.0;
    }
    float _190 = _184;
    if (!_182)
    {
        _186 = 0.0;
    }
    float _192 = _186;
    if (!_182)
    {
        _188 = 0.0;
    }
    float _194 = _188;
    float _196 = in.m_33.x;
    float _198 = -(*spvDescriptorSet0.fp_c4)._m0[0].w;
    float _200 = (-0.0) + _198;
    float _202 = in.m_33.y;
    float _204 = _202 + _200;
    float2 _1877 = float2(_196, _204);
    float3 _206 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_1877, float2(0.0), isnan(_1877)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_1877, float2(0.0), isnan(_1877)), level(0.0)).xyz;
    float _208 = _206.x;
    float _210 = _206.y;
    float _212 = _206.z;
    float2 _1891 = float2(_196, _204);
    float _214 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_1891, float2(0.0), isnan(_1891)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_1891, float2(0.0), isnan(_1891)), level(0.0)).x;
    float _216 = fma(_210, 2.0, _208);
    float _218 = _212 + _216;
    float _220 = _208 + _208;
    float _222 = fma(_212, -2.0, _220);
    float _224 = -_208;
    float _226 = (-0.0) + _224;
    float _228 = fma(_210, 2.0, _226);
    float _230 = -_212;
    float _232 = _230 + _228;
    float _234 = spvFAdd(_218, 4.0);
    float _236 = 1.0 / _234;
    float _238 = _236 * 0.101266466081142425537109375;
    float _240 = fma(_218, _238, _101);
    float _242 = fma(_222, _238, _103);
    float _244 = fma(_232, _238, _105);
    float _246 = _99 + _238;
    int _248 = _118 | as_type<int>(_218);
    int _250 = _248 << 1;
    bool _252 = _250 == 0;
    float _254 = precise::min(as_type<float>(_118), _218);
    int _256 = _252 ? _248 : as_type<int>(_254);
    int _258 = _128 | as_type<int>(_222);
    int _260 = _258 << 1;
    bool _262 = _260 == 0;
    float _264 = precise::min(as_type<float>(_128), _222);
    int _266 = _262 ? _258 : as_type<int>(_264);
    int _268 = _138 | as_type<int>(_232);
    int _270 = _268 << 1;
    bool _272 = _270 == 0;
    float _274 = precise::min(as_type<float>(_138), _232);
    int _276 = _272 ? _268 : as_type<int>(_274);
    int _278 = _150 | as_type<int>(_218);
    int _280 = _278 << 1;
    bool _282 = _280 == 0;
    int _284 = _150 & as_type<int>(_218);
    float _286 = precise::max(as_type<float>(_150), _218);
    int _288 = _282 ? _284 : as_type<int>(_286);
    int _290 = _162 | as_type<int>(_222);
    int _292 = _290 << 1;
    bool _294 = _292 == 0;
    int _296 = _162 & as_type<int>(_222);
    float _298 = precise::max(as_type<float>(_162), _222);
    int _300 = _294 ? _296 : as_type<int>(_298);
    int _302 = _174 | as_type<int>(_232);
    int _304 = _302 << 1;
    bool _306 = _304 == 0;
    int _308 = _174 & as_type<int>(_232);
    float _310 = precise::max(as_type<float>(_174), _232);
    int _312 = _306 ? _308 : as_type<int>(_310);
    float _314 = abs(_190);
    bool _316 = _314 < 1.1754943508222875079687365372222e-38;
    float _318 = _316 ? 0.0 : _190;
    float _320 = abs(_214);
    bool _322 = _320 < 1.1754943508222875079687365372222e-38;
    float _324 = _322 ? 0.0 : _214;
    bool _326 = _318 < _324;
    float _328 = _214;
    float _330 = 0.0;
    float _332 = _200;
    if (!_326)
    {
        _328 = _190;
    }
    float _334 = _328;
    if (!_326)
    {
        _330 = _192;
    }
    float _336 = _330;
    if (!_326)
    {
        _332 = _194;
    }
    float _338 = _332;
    float _340 = in.m_33.x;
    float _342 = -(*spvDescriptorSet0.fp_c4)._m0[0].w;
    float _344 = (-0.0) + _342;
    float _346 = _340 + (*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _348 = in.m_33.y;
    float _350 = _348 + _344;
    float2 _2112 = float2(_346, _350);
    float3 _352 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_2112, float2(0.0), isnan(_2112)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_2112, float2(0.0), isnan(_2112)), level(0.0)).xyz;
    float _354 = _352.x;
    float _356 = _352.y;
    float _358 = _352.z;
    float2 _2126 = float2(_346, _350);
    float _360 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_2126, float2(0.0), isnan(_2126)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_2126, float2(0.0), isnan(_2126)), level(0.0)).x;
    float _362 = fma(_356, 2.0, _354);
    float _364 = _358 + _362;
    float _366 = _354 + _354;
    float _368 = fma(_358, -2.0, _366);
    float _370 = -_354;
    float _372 = (-0.0) + _370;
    float _374 = fma(_356, 2.0, _372);
    float _376 = -_358;
    float _378 = _376 + _374;
    float _380 = spvFAdd(_364, 4.0);
    float _382 = 1.0 / _380;
    float _384 = _382 * 0.010254897177219390869140625;
    float _386 = fma(_364, _384, _240);
    float _388 = fma(_368, _384, _242);
    float _390 = fma(_378, _384, _244);
    float _392 = _246 + _384;
    int _394 = _256 | as_type<int>(_364);
    int _396 = _394 << 1;
    bool _398 = _396 == 0;
    float _400 = precise::min(as_type<float>(_256), _364);
    int _402 = _398 ? _394 : as_type<int>(_400);
    int _404 = _266 | as_type<int>(_368);
    int _406 = _404 << 1;
    bool _408 = _406 == 0;
    float _410 = precise::min(as_type<float>(_266), _368);
    int _412 = _408 ? _404 : as_type<int>(_410);
    int _414 = _276 | as_type<int>(_378);
    int _416 = _414 << 1;
    bool _418 = _416 == 0;
    float _420 = precise::min(as_type<float>(_276), _378);
    int _422 = _418 ? _414 : as_type<int>(_420);
    int _424 = _288 | as_type<int>(_364);
    int _426 = _424 << 1;
    bool _428 = _426 == 0;
    int _430 = _288 & as_type<int>(_364);
    float _432 = precise::max(as_type<float>(_288), _364);
    int _434 = _428 ? _430 : as_type<int>(_432);
    int _436 = _300 | as_type<int>(_368);
    int _438 = _436 << 1;
    bool _440 = _438 == 0;
    int _442 = _300 & as_type<int>(_368);
    float _444 = precise::max(as_type<float>(_300), _368);
    int _446 = _440 ? _442 : as_type<int>(_444);
    int _448 = _312 | as_type<int>(_378);
    int _450 = _448 << 1;
    bool _452 = _450 == 0;
    int _454 = _312 & as_type<int>(_378);
    float _456 = precise::max(as_type<float>(_312), _378);
    int _458 = _452 ? _454 : as_type<int>(_456);
    float _460 = abs(_334);
    bool _462 = _460 < 1.1754943508222875079687365372222e-38;
    float _464 = _462 ? 0.0 : _334;
    float _466 = abs(_360);
    bool _468 = _466 < 1.1754943508222875079687365372222e-38;
    float _470 = _468 ? 0.0 : _360;
    bool _472 = _464 < _470;
    float _474 = _360;
    float _476 = (*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _478 = _344;
    if (!_472)
    {
        _474 = _334;
    }
    float _480 = _474;
    if (!_472)
    {
        _476 = _336;
    }
    float _482 = _476;
    if (!_472)
    {
        _478 = _338;
    }
    float _484 = _478;
    float _486 = -(*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _488 = (-0.0) + _486;
    float _490 = in.m_33.x;
    float _492 = in.m_33.y;
    float _494 = _490 + _488;
    float2 _2344 = float2(_494, _492);
    float3 _496 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_2344, float2(0.0), isnan(_2344)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_2344, float2(0.0), isnan(_2344)), level(0.0)).xyz;
    float _498 = _496.x;
    float _500 = _496.y;
    float _502 = _496.z;
    float2 _2358 = float2(_494, _492);
    float _504 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_2358, float2(0.0), isnan(_2358)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_2358, float2(0.0), isnan(_2358)), level(0.0)).x;
    float _506 = fma(_500, 2.0, _498);
    float _508 = _502 + _506;
    float _510 = _498 + _498;
    float _512 = fma(_502, -2.0, _510);
    float _514 = -_498;
    float _516 = (-0.0) + _514;
    float _518 = fma(_500, 2.0, _516);
    float _520 = -_502;
    float _522 = _520 + _518;
    float _524 = spvFAdd(_508, 4.0);
    float _526 = 1.0 / _524;
    float _528 = _526 * 0.101266466081142425537109375;
    float _530 = fma(_508, _528, _386);
    float _532 = fma(_512, _528, _388);
    float _534 = fma(_522, _528, _390);
    float _536 = _392 + _528;
    int _538 = _402 | as_type<int>(_508);
    int _540 = _538 << 1;
    bool _542 = _540 == 0;
    float _544 = precise::min(as_type<float>(_402), _508);
    int _546 = _542 ? _538 : as_type<int>(_544);
    int _548 = _412 | as_type<int>(_512);
    int _550 = _548 << 1;
    bool _552 = _550 == 0;
    float _554 = precise::min(as_type<float>(_412), _512);
    int _556 = _552 ? _548 : as_type<int>(_554);
    int _558 = _422 | as_type<int>(_522);
    int _560 = _558 << 1;
    bool _562 = _560 == 0;
    float _564 = precise::min(as_type<float>(_422), _522);
    int _566 = _562 ? _558 : as_type<int>(_564);
    int _568 = _434 | as_type<int>(_508);
    int _570 = _568 << 1;
    bool _572 = _570 == 0;
    int _574 = _434 & as_type<int>(_508);
    float _576 = precise::max(as_type<float>(_434), _508);
    int _578 = _572 ? _574 : as_type<int>(_576);
    int _580 = _446 | as_type<int>(_512);
    int _582 = _580 << 1;
    bool _584 = _582 == 0;
    int _586 = _446 & as_type<int>(_512);
    float _588 = precise::max(as_type<float>(_446), _512);
    int _590 = _584 ? _586 : as_type<int>(_588);
    int _592 = _458 | as_type<int>(_522);
    int _594 = _592 << 1;
    bool _596 = _594 == 0;
    int _598 = _458 & as_type<int>(_522);
    float _600 = precise::max(as_type<float>(_458), _522);
    int _602 = _596 ? _598 : as_type<int>(_600);
    float _604 = abs(_480);
    bool _606 = _604 < 1.1754943508222875079687365372222e-38;
    float _608 = _606 ? 0.0 : _480;
    float _610 = abs(_504);
    bool _612 = _610 < 1.1754943508222875079687365372222e-38;
    float _614 = _612 ? 0.0 : _504;
    bool _616 = _608 < _614;
    float _618 = _504;
    float _620 = _488;
    float _622 = 0.0;
    if (!_616)
    {
        _618 = _480;
    }
    float _624 = _618;
    if (!_616)
    {
        _620 = _482;
    }
    float _626 = _620;
    float _628 = _626;
    if (!_616)
    {
        _622 = _484;
    }
    float _630 = _622;
    float _632 = in.m_33.x;
    float _634 = in.m_33.y;
    float2 _2567 = float2(_632, _634);
    float3 _636 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_2567, float2(0.0), isnan(_2567)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_2567, float2(0.0), isnan(_2567)), level(0.0)).xyz;
    float _638 = _636.x;
    float _640 = _636.y;
    float _642 = _636.z;
    float2 _2581 = float2(_632, _634);
    float _644 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_2581, float2(0.0), isnan(_2581)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_2581, float2(0.0), isnan(_2581)), level(0.0)).x;
    float _646 = fma(_640, 2.0, _638);
    float _648 = _642 + _646;
    float _650 = _638 + _638;
    float _652 = fma(_642, -2.0, _650);
    float _654 = -_638;
    float _656 = (-0.0) + _654;
    float _658 = fma(_640, 2.0, _656);
    float _660 = -_642;
    float _662 = _660 + _658;
    float _664 = spvFAdd(_648, 4.0);
    float _666 = 1.0 / _664;
    float _668 = fma(_648, _666, _530);
    float _670 = fma(_652, _666, _532);
    float _672 = fma(_662, _666, _534);
    float _674 = _536 + _666;
    int _676 = _546 | as_type<int>(_648);
    int _678 = _676 << 1;
    bool _680 = _678 == 0;
    float _682 = precise::min(as_type<float>(_546), _648);
    int _684 = _680 ? _676 : as_type<int>(_682);
    int _686 = _556 | as_type<int>(_652);
    int _688 = _686 << 1;
    bool _690 = _688 == 0;
    float _692 = precise::min(as_type<float>(_556), _652);
    int _694 = _690 ? _686 : as_type<int>(_692);
    int _696 = _566 | as_type<int>(_662);
    int _698 = _696 << 1;
    bool _700 = _698 == 0;
    float _702 = precise::min(as_type<float>(_566), _662);
    int _704 = _700 ? _696 : as_type<int>(_702);
    int _706 = _578 | as_type<int>(_648);
    int _708 = _706 << 1;
    bool _710 = _708 == 0;
    int _712 = _578 & as_type<int>(_648);
    float _714 = precise::max(as_type<float>(_578), _648);
    int _716 = _710 ? _712 : as_type<int>(_714);
    int _718 = _590 | as_type<int>(_652);
    int _720 = _718 << 1;
    bool _722 = _720 == 0;
    int _724 = _590 & as_type<int>(_652);
    float _726 = precise::max(as_type<float>(_590), _652);
    int _728 = _722 ? _724 : as_type<int>(_726);
    int _730 = _602 | as_type<int>(_662);
    int _732 = _730 << 1;
    bool _734 = _732 == 0;
    int _736 = _602 & as_type<int>(_662);
    float _738 = precise::max(as_type<float>(_602), _662);
    int _740 = _734 ? _736 : as_type<int>(_738);
    float _742 = abs(_624);
    bool _744 = _742 < 1.1754943508222875079687365372222e-38;
    float _746 = _744 ? 0.0 : _624;
    float _748 = abs(_644);
    bool _750 = _748 < 1.1754943508222875079687365372222e-38;
    float _752 = _750 ? 0.0 : _644;
    bool _754 = _746 < _752;
    float _756 = _630;
    float _758 = _644;
    if (_754)
    {
        _756 = 0.0;
    }
    float _760 = _756;
    if (_754)
    {
        _628 = _760;
    }
    float _762 = _628;
    if (!_754)
    {
        _758 = _624;
    }
    float _764 = _758;
    float _766 = in.m_33.x;
    float _768 = in.m_33.y;
    float _770 = _766 + (*spvDescriptorSet0.fp_c4)._m0[0].z;
    float2 _2788 = float2(_770, _768);
    float3 _772 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_2788, float2(0.0), isnan(_2788)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_2788, float2(0.0), isnan(_2788)), level(0.0)).xyz;
    float _774 = _772.x;
    float _776 = _772.y;
    float _778 = _772.z;
    float2 _2802 = float2(_770, _768);
    float _780 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_2802, float2(0.0), isnan(_2802)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_2802, float2(0.0), isnan(_2802)), level(0.0)).x;
    float _782 = fma(_776, 2.0, _774);
    float _784 = _778 + _782;
    float _786 = _774 + _774;
    float _788 = fma(_778, -2.0, _786);
    float _790 = -_774;
    float _792 = (-0.0) + _790;
    float _794 = fma(_776, 2.0, _792);
    float _796 = -_778;
    float _798 = _796 + _794;
    float _800 = spvFAdd(_784, 4.0);
    float _802 = 1.0 / _800;
    float _804 = _802 * 0.101266466081142425537109375;
    float _806 = fma(_784, _804, _668);
    float _808 = fma(_788, _804, _670);
    float _810 = fma(_798, _804, _672);
    float _812 = _674 + _804;
    int _814 = _684 | as_type<int>(_784);
    int _816 = _814 << 1;
    bool _818 = _816 == 0;
    float _820 = precise::min(as_type<float>(_684), _784);
    int _822 = _818 ? _814 : as_type<int>(_820);
    int _824 = _694 | as_type<int>(_788);
    int _826 = _824 << 1;
    bool _828 = _826 == 0;
    float _830 = precise::min(as_type<float>(_694), _788);
    int _832 = _828 ? _824 : as_type<int>(_830);
    int _834 = _704 | as_type<int>(_798);
    int _836 = _834 << 1;
    bool _838 = _836 == 0;
    float _840 = precise::min(as_type<float>(_704), _798);
    int _842 = _838 ? _834 : as_type<int>(_840);
    int _844 = _716 | as_type<int>(_784);
    int _846 = _844 << 1;
    bool _848 = _846 == 0;
    int _850 = _716 & as_type<int>(_784);
    float _852 = precise::max(as_type<float>(_716), _784);
    int _854 = _848 ? _850 : as_type<int>(_852);
    int _856 = _728 | as_type<int>(_788);
    int _858 = _856 << 1;
    bool _860 = _858 == 0;
    int _862 = _728 & as_type<int>(_788);
    float _864 = precise::max(as_type<float>(_728), _788);
    int _866 = _860 ? _862 : as_type<int>(_864);
    int _868 = _740 | as_type<int>(_798);
    int _870 = _868 << 1;
    bool _872 = _870 == 0;
    int _874 = _740 & as_type<int>(_798);
    float _876 = precise::max(as_type<float>(_740), _798);
    int _878 = _872 ? _874 : as_type<int>(_876);
    float _880 = abs(_764);
    bool _882 = _880 < 1.1754943508222875079687365372222e-38;
    float _884 = _882 ? 0.0 : _764;
    float _886 = abs(_780);
    bool _888 = _886 < 1.1754943508222875079687365372222e-38;
    float _890 = _888 ? 0.0 : _780;
    bool _892 = _884 < _890;
    float _894 = _780;
    float _896 = (*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _898 = 0.0;
    if (!_892)
    {
        _894 = _764;
    }
    float _900 = _894;
    if (!_892)
    {
        _896 = _762;
    }
    float _902 = _896;
    if (!_892)
    {
        _898 = _760;
    }
    float _904 = _898;
    float _906 = -(*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _908 = (-0.0) + _906;
    float _910 = in.m_33.x;
    float _912 = _910 + _908;
    float _914 = in.m_33.y;
    float _916 = _914 + (*spvDescriptorSet0.fp_c4)._m0[0].w;
    float2 _3023 = float2(_912, _916);
    float3 _918 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_3023, float2(0.0), isnan(_3023)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_3023, float2(0.0), isnan(_3023)), level(0.0)).xyz;
    float _920 = _918.x;
    float _922 = _918.y;
    float _924 = _918.z;
    float2 _3037 = float2(_912, _916);
    float _926 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_3037, float2(0.0), isnan(_3037)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_3037, float2(0.0), isnan(_3037)), level(0.0)).x;
    float _928 = fma(_922, 2.0, _920);
    float _930 = _924 + _928;
    float _932 = _920 + _920;
    float _934 = fma(_924, -2.0, _932);
    float _936 = -_920;
    float _938 = (-0.0) + _936;
    float _940 = fma(_922, 2.0, _938);
    float _942 = -_924;
    float _944 = _942 + _940;
    float _946 = spvFAdd(_930, 4.0);
    float _948 = 1.0 / _946;
    float _950 = _948 * 0.010254897177219390869140625;
    float _952 = fma(_930, _950, _806);
    float _954 = fma(_934, _950, _808);
    float _956 = fma(_944, _950, _810);
    float _958 = _812 + _950;
    int _960 = _822 | as_type<int>(_930);
    int _962 = _960 << 1;
    bool _964 = _962 == 0;
    float _966 = precise::min(as_type<float>(_822), _930);
    int _968 = _964 ? _960 : as_type<int>(_966);
    int _970 = _832 | as_type<int>(_934);
    int _972 = _970 << 1;
    bool _974 = _972 == 0;
    float _976 = precise::min(as_type<float>(_832), _934);
    int _978 = _974 ? _970 : as_type<int>(_976);
    int _980 = _842 | as_type<int>(_944);
    int _982 = _980 << 1;
    bool _984 = _982 == 0;
    float _986 = precise::min(as_type<float>(_842), _944);
    int _988 = _984 ? _980 : as_type<int>(_986);
    int _990 = _854 | as_type<int>(_930);
    int _992 = _990 << 1;
    bool _994 = _992 == 0;
    int _996 = _854 & as_type<int>(_930);
    float _998 = precise::max(as_type<float>(_854), _930);
    int _1000 = _994 ? _996 : as_type<int>(_998);
    int _1002 = _866 | as_type<int>(_934);
    int _1004 = _1002 << 1;
    bool _1006 = _1004 == 0;
    int _1008 = _866 & as_type<int>(_934);
    float _1010 = precise::max(as_type<float>(_866), _934);
    int _1012 = _1006 ? _1008 : as_type<int>(_1010);
    int _1014 = _878 | as_type<int>(_944);
    int _1016 = _1014 << 1;
    bool _1018 = _1016 == 0;
    int _1020 = _878 & as_type<int>(_944);
    float _1022 = precise::max(as_type<float>(_878), _944);
    int _1024 = _1018 ? _1020 : as_type<int>(_1022);
    float _1026 = abs(_900);
    bool _1028 = _1026 < 1.1754943508222875079687365372222e-38;
    float _1030 = _1028 ? 0.0 : _900;
    float _1032 = abs(_926);
    bool _1034 = _1032 < 1.1754943508222875079687365372222e-38;
    float _1036 = _1034 ? 0.0 : _926;
    bool _1038 = _1030 < _1036;
    float _1040 = _926;
    float _1042 = _908;
    float _1044 = (*spvDescriptorSet0.fp_c4)._m0[0].w;
    if (!_1038)
    {
        _1040 = _900;
    }
    float _1046 = _1040;
    if (!_1038)
    {
        _1042 = _902;
    }
    float _1048 = _1042;
    if (!_1038)
    {
        _1044 = _904;
    }
    float _1050 = _1044;
    float _1052 = in.m_33.x;
    float _1054 = in.m_33.y;
    float _1056 = _1054 + (*spvDescriptorSet0.fp_c4)._m0[0].w;
    float2 _3251 = float2(_1052, _1056);
    float3 _1058 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_3251, float2(0.0), isnan(_3251)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_3251, float2(0.0), isnan(_3251)), level(0.0)).xyz;
    float _1060 = _1058.x;
    float _1062 = _1058.y;
    float _1064 = _1058.z;
    float2 _3265 = float2(_1052, _1056);
    float _1066 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_3265, float2(0.0), isnan(_3265)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_3265, float2(0.0), isnan(_3265)), level(0.0)).x;
    float _1068 = fma(_1062, 2.0, _1060);
    float _1070 = _1064 + _1068;
    float _1072 = _1060 + _1060;
    float _1074 = fma(_1064, -2.0, _1072);
    float _1076 = -_1060;
    float _1078 = (-0.0) + _1076;
    float _1080 = fma(_1062, 2.0, _1078);
    float _1082 = -_1064;
    float _1084 = _1082 + _1080;
    float _1086 = spvFAdd(_1070, 4.0);
    float _1088 = 1.0 / _1086;
    float _1090 = _1088 * 0.101266466081142425537109375;
    float _1092 = fma(_1070, _1090, _952);
    float _1094 = fma(_1074, _1090, _954);
    float _1096 = fma(_1084, _1090, _956);
    float _1098 = _958 + _1090;
    int _1100 = _968 | as_type<int>(_1070);
    int _1102 = _1100 << 1;
    bool _1104 = _1102 == 0;
    float _1106 = precise::min(as_type<float>(_968), _1070);
    int _1108 = _1104 ? _1100 : as_type<int>(_1106);
    int _1110 = _978 | as_type<int>(_1074);
    int _1112 = _1110 << 1;
    bool _1114 = _1112 == 0;
    float _1116 = precise::min(as_type<float>(_978), _1074);
    int _1118 = _1114 ? _1110 : as_type<int>(_1116);
    int _1120 = _988 | as_type<int>(_1084);
    int _1122 = _1120 << 1;
    bool _1124 = _1122 == 0;
    float _1126 = precise::min(as_type<float>(_988), _1084);
    int _1128 = _1124 ? _1120 : as_type<int>(_1126);
    int _1130 = _1000 | as_type<int>(_1070);
    int _1132 = _1130 << 1;
    bool _1134 = _1132 == 0;
    int _1136 = _1000 & as_type<int>(_1070);
    float _1138 = precise::max(as_type<float>(_1000), _1070);
    int _1140 = _1134 ? _1136 : as_type<int>(_1138);
    int _1142 = _1012 | as_type<int>(_1074);
    int _1144 = _1142 << 1;
    bool _1146 = _1144 == 0;
    int _1148 = _1012 & as_type<int>(_1074);
    float _1150 = precise::max(as_type<float>(_1012), _1074);
    int _1152 = _1146 ? _1148 : as_type<int>(_1150);
    int _1154 = _1024 | as_type<int>(_1084);
    int _1156 = _1154 << 1;
    bool _1158 = _1156 == 0;
    int _1160 = _1024 & as_type<int>(_1084);
    float _1162 = precise::max(as_type<float>(_1024), _1084);
    int _1164 = _1158 ? _1160 : as_type<int>(_1162);
    float _1166 = abs(_1046);
    bool _1168 = _1166 < 1.1754943508222875079687365372222e-38;
    float _1170 = _1168 ? 0.0 : _1046;
    float _1172 = abs(_1066);
    bool _1174 = _1172 < 1.1754943508222875079687365372222e-38;
    float _1176 = _1174 ? 0.0 : _1066;
    bool _1178 = _1170 < _1176;
    float _1180 = _1066;
    float _1182 = 0.0;
    float _1184 = (*spvDescriptorSet0.fp_c4)._m0[0].w;
    if (!_1178)
    {
        _1180 = _1046;
    }
    float _1186 = _1180;
    if (!_1178)
    {
        _1182 = _1048;
    }
    float _1188 = _1182;
    float _1190 = _1188;
    if (!_1178)
    {
        _1184 = _1050;
    }
    float _1192 = _1184;
    float _1194 = in.m_33.x;
    float _1196 = _1194 + (*spvDescriptorSet0.fp_c4)._m0[0].z;
    float _1198 = in.m_33.y;
    float _1200 = _1198 + (*spvDescriptorSet0.fp_c4)._m0[0].w;
    float2 _3483 = float2(_1196, _1200);
    float3 _1202 = dm_bs(spvDescriptorSet0.fp_t_tcb_8.sample(spvDescriptorSet0.fp_t_tcb_8Smplr, select(_3483, float2(0.0), isnan(_3483)), level(0.0)), spvDescriptorSet0.dm_border, 0u, spvDescriptorSet0.fp_t_tcb_8, spvDescriptorSet0.fp_t_tcb_8Smplr_w, select(_3483, float2(0.0), isnan(_3483)), level(0.0)).xyz;
    float _1204 = _1202.x;
    float _1206 = _1202.y;
    float _1208 = _1202.z;
    float _1210 = fma(_1206, 2.0, _1204);
    float _1212 = _1208 + _1210;
    float _1214 = _1204 + _1204;
    float _1216 = fma(_1208, -2.0, _1214);
    float _1218 = -_1204;
    float _1220 = (-0.0) + _1218;
    float _1222 = fma(_1206, 2.0, _1220);
    float _1224 = -_1208;
    float _1226 = _1224 + _1222;
    float _1228 = spvFAdd(_1212, 4.0);
    float _1230 = 1.0 / _1228;
    float _1232 = _1230 * 0.010254897177219390869140625;
    float _1234 = fma(_1212, _1232, _1092);
    float _1236 = fma(_1216, _1232, _1094);
    float _1238 = fma(_1226, _1232, _1096);
    float _1240 = _1098 + _1232;
    int _1242 = _1108 | as_type<int>(_1212);
    int _1244 = _1242 << 1;
    bool _1246 = _1244 == 0;
    float _1248 = precise::min(as_type<float>(_1108), _1212);
    int _1250 = _1246 ? _1242 : as_type<int>(_1248);
    int _1252 = _1118 | as_type<int>(_1216);
    int _1254 = _1252 << 1;
    bool _1256 = _1254 == 0;
    float _1258 = precise::min(as_type<float>(_1118), _1216);
    int _1260 = _1256 ? _1252 : as_type<int>(_1258);
    int _1262 = _1128 | as_type<int>(_1226);
    int _1264 = _1262 << 1;
    bool _1266 = _1264 == 0;
    float _1268 = precise::min(as_type<float>(_1128), _1226);
    int _1270 = _1266 ? _1262 : as_type<int>(_1268);
    int _1272 = _1140 | as_type<int>(_1212);
    int _1274 = _1272 << 1;
    bool _1276 = _1274 == 0;
    int _1278 = _1140 & as_type<int>(_1212);
    float _1280 = precise::max(as_type<float>(_1140), _1212);
    int _1282 = _1276 ? _1278 : as_type<int>(_1280);
    float2 _3614 = float2(_1196, _1200);
    float _1284 = dm_bs(spvDescriptorSet0.fp_t_tcb_E.sample(spvDescriptorSet0.fp_t_tcb_ESmplr, select(_3614, float2(0.0), isnan(_3614)), level(0.0)), spvDescriptorSet0.dm_border, 1u, spvDescriptorSet0.fp_t_tcb_E, spvDescriptorSet0.fp_t_tcb_ESmplr_w, select(_3614, float2(0.0), isnan(_3614)), level(0.0)).x;
    int _1286 = _1152 | as_type<int>(_1216);
    int _1288 = _1286 << 1;
    bool _1290 = _1288 == 0;
    int _1292 = _1152 & as_type<int>(_1216);
    float _1294 = precise::max(as_type<float>(_1152), _1216);
    int _1296 = _1290 ? _1292 : as_type<int>(_1294);
    int _1298 = _1164 | as_type<int>(_1226);
    int _1300 = _1298 << 1;
    bool _1302 = _1300 == 0;
    int _1304 = _1164 & as_type<int>(_1226);
    float _1306 = precise::max(as_type<float>(_1164), _1226);
    int _1308 = _1302 ? _1304 : as_type<int>(_1306);
    float _1310 = abs(_1186);
    bool _1312 = _1310 < 1.1754943508222875079687365372222e-38;
    float _1314 = _1312 ? 0.0 : _1186;
    float _1316 = abs(_1284);
    bool _1318 = _1316 < 1.1754943508222875079687365372222e-38;
    float _1320 = _1318 ? 0.0 : _1284;
    bool _1322 = _1314 < _1320;
    float _1324 = _1192;
    float _1326 = _1284;
    if (_1322)
    {
        _1190 = (*spvDescriptorSet0.fp_c4)._m0[0].z;
    }
    float _1328 = _1190;
    if (_1322)
    {
        _1324 = (*spvDescriptorSet0.fp_c4)._m0[0].w;
    }
    float _1330 = _1324;
    if (!_1322)
    {
        _1326 = _1186;
    }
    float _1332 = _1326;
    float _1334 = in.m_33.x;
    float _1336 = _1334 + _1328;
    float _1338 = in.m_33.y;
    float _1340 = _1338 + _1330;
    float2 _3711 = float2(_1336, _1340);
    float2 _1344 = dm_bs(spvDescriptorSet0.fp_t_tcb_C.sample(spvDescriptorSet0.fp_t_tcb_CSmplr, select(_3711, float2(0.0), isnan(_3711)), level(0.0)), spvDescriptorSet0.dm_border, 2u, spvDescriptorSet0.fp_t_tcb_C, spvDescriptorSet0.fp_t_tcb_CSmplr_w, select(_3711, float2(0.0), isnan(_3711)), level(0.0)).xy;
    float _1346 = _1344.x;
    float _1348 = _1344.y;
    float _1350 = abs(_1346);
    bool _1352 = _1350 < 1.1754943508222875079687365372222e-38;
    float _1354 = _1352 ? 0.0 : _1346;
    bool _1356 = 0.0 < _1354;
    float _1362;
    float _1364;
    if (_1356)
    {
        float _1358 = fma(_1346, 4.0, -2.0);
        float _1360 = fma(_1348, 4.0, -2.0);
        _1362 = _1358;
        _1364 = _1360;
        _1366 = true;
    }
    else
    {
        float _1368 = in.m_33.x;
        float _1370 = _1368 * (*spvDescriptorSet0.fp_c4)._m0[4].x;
        float _1372 = in.m_33.y;
        float _1374 = _1368 * (*spvDescriptorSet0.fp_c4)._m0[4].y;
        float _1376 = fma(_1372, (*spvDescriptorSet0.fp_c4)._m0[5].x, _1370);
        float _1378 = fma(_1372, (*spvDescriptorSet0.fp_c4)._m0[5].y, _1374);
        float _1380 = fma(_1332, (*spvDescriptorSet0.fp_c4)._m0[6].x, _1376);
        float _1382 = fma(_1332, (*spvDescriptorSet0.fp_c4)._m0[6].y, _1378);
        float _1384 = _1380 + (*spvDescriptorSet0.fp_c4)._m0[7].x;
        float _1386 = _1382 + (*spvDescriptorSet0.fp_c4)._m0[7].y;
        float _1388 = -_1384;
        float _1390 = _1368 + _1388;
        float _1392 = -_1386;
        float _1394 = _1372 + _1392;
        _1362 = _1390;
        _1364 = _1394;
    }
    _1366 = false;
    float _1396 = _1362;
    float _1398 = _1364;
    float _1400 = in.m_33.x;
    float _1402 = -_1396;
    float _1404 = _1400 + _1402;
    float _1406 = in.m_33.y;
    float _1408 = -_1398;
    float _1410 = _1406 + _1408;
    float _1412 = 1.0 / _1240;
    float2 _3817 = float2(_1404, _1410);
    float3 _1414 = dm_bs(spvDescriptorSet0.fp_t_tcb_A.sample(spvDescriptorSet0.fp_t_tcb_ASmplr, select(_3817, float2(0.0), isnan(_3817)), level(0.0)), spvDescriptorSet0.dm_border, 3u, spvDescriptorSet0.fp_t_tcb_A, spvDescriptorSet0.fp_t_tcb_ASmplr_w, select(_3817, float2(0.0), isnan(_3817)), level(0.0)).xyz;
    float _1416 = _1414.x;
    float _1418 = _1414.y;
    float _1420 = _1414.z;
    float _1422 = _1416 * (*spvDescriptorSet0.fp_c4)._m0[1].x;
    float _1424 = _1418 * (*spvDescriptorSet0.fp_c4)._m0[1].x;
    float _1426 = _1420 * (*spvDescriptorSet0.fp_c4)._m0[1].x;
    float _1428 = fma(_1424, 2.0, _1422);
    float _1430 = _1426 + _1428;
    float _1432 = _1422 + _1422;
    float _1434 = fma(_1426, -2.0, _1432);
    float _1436 = -_1422;
    float _1438 = (-0.0) + _1436;
    float _1440 = fma(_1424, 2.0, _1438);
    float _1442 = -_1426;
    float _1444 = _1442 + _1440;
    int _1446 = as_type<int>(_1430) | _1250;
    int _1448 = _1446 << 1;
    bool _1450 = _1448 == 0;
    int _1452 = as_type<int>(_1430) & _1250;
    float _1454 = precise::max(_1430, as_type<float>(_1250));
    int _1456 = _1450 ? _1452 : as_type<int>(_1454);
    int _1458 = as_type<int>(_1434) | _1260;
    int _1460 = _1458 << 1;
    bool _1462 = _1460 == 0;
    int _1464 = as_type<int>(_1434) & _1260;
    float _1466 = precise::max(_1434, as_type<float>(_1260));
    int _1468 = _1462 ? _1464 : as_type<int>(_1466);
    int _1470 = as_type<int>(_1444) | _1270;
    int _1472 = _1470 << 1;
    bool _1474 = _1472 == 0;
    int _1476 = as_type<int>(_1444) & _1270;
    float _1478 = precise::max(_1444, as_type<float>(_1270));
    int _1480 = _1474 ? _1476 : as_type<int>(_1478);
    int _1482 = _1456 | _1282;
    int _1484 = _1482 << 1;
    bool _1486 = _1484 == 0;
    float _1488 = precise::min(as_type<float>(_1456), as_type<float>(_1282));
    float _1490 = _1486 ? as_type<float>(_1482) : _1488;
    int _1492 = _1468 | _1296;
    int _1494 = _1492 << 1;
    bool _1496 = _1494 == 0;
    float _1498 = precise::min(as_type<float>(_1468), as_type<float>(_1296));
    float _1500 = _1496 ? as_type<float>(_1492) : _1498;
    int _1502 = _1480 | _1308;
    int _1504 = _1502 << 1;
    bool _1506 = _1504 == 0;
    float _1508 = precise::min(as_type<float>(_1480), as_type<float>(_1308));
    float _1510 = _1506 ? as_type<float>(_1502) : _1508;
    float _1512 = _1234 * _1412;
    float _1514 = _1236 * _1412;
    float _1516 = _1238 * _1412;
    float _1518 = _1404 + (-0.5);
    float _1520 = _1410 + (-0.5);
    float _1522 = abs(_1520);
    float _1524 = 0.0 + _1522;
    float _1526 = abs(_1518);
    bool _1528 = _1526 > 0.5;
    bool _1530 = _1524 > 0.5;
    bool _1532 = _1530 || _1528;
    float _1534 = _1524;
    float _1536 = _1398;
    float _1538 = _1396;
    if (_1532)
    {
        _1534 = 1.0;
    }
    float _1540 = _1534;
    float _1542 = _1540;
    if (!_1532)
    {
        float _1544 = _1396 * _1396;
        _1542 = _1544;
    }
    float _1546 = _1542;
    float _1548 = _1546;
    if (!_1532)
    {
        float _1550 = fma(_1398, _1398, _1546);
        _1548 = _1550;
    }
    float _1552 = _1548;
    float _1554 = _1552;
    if (!_1532)
    {
        float _1556 = sqrt(_1552);
        _1554 = _1556;
    }
    float _1558 = _1554;
    float _1560 = _1558;
    if (!_1532)
    {
        float _1562 = _1558 * 40.0;
        float _1564 = precise::clamp(_1562, 0.0, 1.0);
        _1560 = _1564;
    }
    float _1566 = _1560;
    float _1568 = _1566;
    if (!_1532)
    {
        _1536 = 0.20000000298023223876953125;
    }
    float _1570 = _1536;
    if (!_1532)
    {
        _1538 = 0.039999999105930328369140625;
    }
    float _1572 = _1538;
    if (!_1532)
    {
        float _1574 = fma(_1570, _1566, _1572);
        _1568 = _1574;
    }
    float _1576 = _1568;
    float _1578 = spvFAdd(_1512, 4.0);
    float _1580 = 1.0 / _1578;
    float _1582 = _1576 * _1580;
    float _1584 = -_1576;
    float _1586 = _1584 + 1.0;
    float _1588 = spvFAdd(_1490, 4.0);
    float _1590 = 1.0 / _1588;
    float _1592 = _1586 * _1590;
    float _1594 = _1512 * _1582;
    float _1596 = _1514 * _1582;
    float _1598 = _1516 * _1582;
    float _1600 = fma(_1490, _1592, _1594);
    float _1602 = fma(_1500, _1592, _1596);
    float _1604 = fma(_1510, _1592, _1598);
    float _1606 = _1582 + _1592;
    float _1608 = 1.0 / _1606;
    float _1610 = _1600 * _1608;
    float _1612 = _1602 * _1608;
    float _1614 = _1604 * _1608;
    float _1616 = -_1614;
    float _1618 = _1610 + _1616;
    float _1620 = _1618 * 0.25;
    float _1622 = fma(_1612, 0.25, _1620);
    float _1624 = _1610 + _1614;
    float _1626 = _1624 * 0.25;
    float _1628 = _1612 * 0.25;
    float _1630 = -_1628;
    float _1632 = _1620 + _1630;
    out.m_36.x = _1622;
    out.m_36.y = _1626;
    out.m_36.z = _1632;
    out.m_36.w = 1.0;
    out.m_38.x = _1332;
    out.m_38.y = _1332;
    out.m_38.z = _1332;
    out.m_38.w = _1332;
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
constant bool dm_at [[function_constant(232)]];
constant bool dm_lo [[function_constant(233)]];
constant bool dm_lfb0 [[function_constant(200)]];
constant bool dm_lfb1 [[function_constant(201)]];
constant bool dm_lfb0_dm_uf0 = dm_lfb0 && dm_uf0 && dm_lo;
constant bool dm_lfb0_dm_ui0 = dm_lfb0 && dm_ui0 && dm_lo;
constant bool dm_lfb1_dm_uf1 = dm_lfb1 && dm_uf1 && dm_lo;
constant bool dm_lfb1_dm_ui1 = dm_lfb1 && dm_ui1 && dm_lo;

struct main0_out_u
{
    float4 m_36 [[color(0), function_constant(dm_uf0)]];
    uint4 m_36_ui [[color(0), function_constant(dm_ui0)]];
    int4 m_36_si [[color(0), function_constant(dm_si0)]];
    float4 m_38 [[color(1), function_constant(dm_uf1)]];
    uint4 m_38_ui [[color(1), function_constant(dm_ui1)]];
    int4 m_38_si [[color(1), function_constant(dm_si1)]];
    float4 m_38_du [[color(0), index(1), function_constant(dm_du)]];
};

fragment main0_out_u main0_u(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], constant dm_blend_state& dm_blend [[buffer(28)]], constant dm_alpha_state& dm_alpha [[buffer(30), function_constant(dm_at)]], float4 dm_fb0_dm_uf0 [[color(0), function_constant(dm_lfb0_dm_uf0)]], uint4 dm_fb0_dm_ui0 [[color(0), function_constant(dm_lfb0_dm_ui0)]], float4 dm_fb1_dm_uf1 [[color(1), function_constant(dm_lfb1_dm_uf1)]], uint4 dm_fb1_dm_ui1 [[color(1), function_constant(dm_lfb1_dm_ui1)]], constant dm_logic_state& dm_lop [[buffer(29), function_constant(dm_lo)]])
{
    main0_out out = dm_body_main0(in, spvDescriptorSet0, dm_blend);
    if (dm_at) { if (!dm_alpha_pass(float(out.m_36.w), dm_alpha)) discard_fragment(); }
    main0_out_u r = {};
    if (dm_ui0) r.m_36_ui = as_type<uint4>(out.m_36); else if (dm_si0) r.m_36_si = as_type<int4>(out.m_36); else r.m_36 = out.m_36;
    if (dm_du) r.m_38_du = out.m_38; else if (dm_ui1) r.m_38_ui = as_type<uint4>(out.m_38); else if (dm_si1) r.m_38_si = as_type<int4>(out.m_38); else r.m_38 = out.m_38;
    if (dm_lfb0_dm_uf0) r.m_36 = float4(dm_logic_norm(float4(r.m_36), dm_fb0_dm_uf0, dm_lop, 0u)); if (dm_lfb0_dm_ui0) r.m_36_ui = uint4(dm_logic(uint4(r.m_36_ui), dm_fb0_dm_ui0, dm_lop, 0u)); if (dm_lfb1_dm_uf1) r.m_38 = float4(dm_logic_norm(float4(r.m_38), dm_fb1_dm_uf1, dm_lop, 1u)); if (dm_lfb1_dm_ui1) r.m_38_ui = uint4(dm_logic(uint4(r.m_38_ui), dm_fb1_dm_ui1, dm_lop, 1u));
    return r;
}
