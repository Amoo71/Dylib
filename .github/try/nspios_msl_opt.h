// NSPiOS: the text of a translated shader, made cheaper before the device compiles it. Plain C, no Metal: dm/ios/Sources/nspios_lib_store.m calls it for every shader a package carries as
// source, so the package itself, its translation chain and the reflection stay as they are.
//  1. The blend and rounding fix-up at the end of a pixel shader (dmsh_rewrite.py blend_zero) read two words from a buffer and carried the code of every target format for every output.
//     The words become function constants (dm_bz_fc 217, dm_rop_fc 221; bit 31 set or undefined: read the buffer as before), which nvn_mtl.m gives each pipeline (pso_off): only the
//     rounding its targets need is left. An Unreal style G-buffer shader's GPU code goes from 8106 to 2768 bytes (applegpu_g17p).
//  2. The float to half conversion toward zero in it: the GPU's own conversion, taken back by one step where it went past the value, instead of doing it by bit masks.
//  3. support_buffer's render scale is 1.0 for ever (nvn_mtl.m support_buf): the pixel position is not divided by it, texel fetches are not multiplied by it.
// A piece of text that is not exactly as expected is left alone. The result is malloc'ed, NULL when nothing changes.
#pragma once
#include <ctype.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { char *p; size_t n, cap; int bad; } mo_buf;
static void mo_put(mo_buf *b, const char *s, size_t n) {
    if (b->n + n + 1 > b->cap) { size_t c = (b->cap + n + 1) * 2; char *q = (char *)realloc(b->p, c); if (!q) { b->bad = 1; return; } b->p = q; b->cap = c; }
    memcpy(b->p + b->n, s, n); b->n += n; b->p[b->n] = 0;
}
static void mo_str(mo_buf *b, const char *s) { mo_put(b, s, strlen(s)); }
static int mo_count(const char *s, const char *w) { int n = 0; size_t l = strlen(w); while ((s = strstr(s, w))) { n++; s += l; } return n; }
static int mo_swap(char **t, const char *a, const char *b) {   // every a in *t by b → how many; -1: no memory
    int n = mo_count(*t, a); if (!n) return 0;
    mo_buf o = {0}; const char *s = *t, *q; size_t l = strlen(a);
    while ((q = strstr(s, a))) { mo_put(&o, s, (size_t)(q - s)); mo_str(&o, b); s = q + l; }
    mo_str(&o, s); if (o.bad) { free(o.p); return -1; }
    free(*t); *t = o.p; return n;
}
#define MO_OFF "constant bool dm_blend_off [[function_constant(217)]];"
#define MO_WORDS "    if (is_function_constant_defined(dm_blend_off) && dm_blend_off) return;\n    uint m = dm_s.zero, r = dm_s.round;\n"
#define MO_WORDS2 "    uint m = is_function_constant_defined(dm_bz_fc) && !(dm_bz_fc & 0x80000000u) ? dm_bz_fc : dm_s.zero;\n" \
                  "    uint r = is_function_constant_defined(dm_rop_fc) && !(dm_rop_fc & 0x80000000u) ? dm_rop_fc : dm_s.round;\n"
#define MO_HALF_A "        uint4 u = as_type<uint4>(c), e = (u >> 23u) & 0xffu, sg = u & 0x80000000u;\n"
#define MO_HALF_Z "        return as_type<float4>(select(t, u, e == 255u));"
#define MO_HALF2 "        ushort4 h = as_type<ushort4>(half4(c)); uint4 a = as_type<uint4>(c) & 0x7fffffffu, b = as_type<uint4>(float4(as_type<half4>(h))) & 0x7fffffffu;\n" \
                 "        h = select(h, h - ushort4(1u), b > a && a <= uint4(0x7f800000u));   // the GPU's nearest half, one step back where that is past the value\n" \
                 "        return float4(as_type<half4>(h));\n"
static int mo_blend(char **t) {
    int n = 0;
    if (mo_count(*t, MO_OFF) == 1 && mo_count(*t, MO_WORDS) == 1 && mo_count(*t, "dm_blend_off") == 3) {
        if (mo_swap(t, MO_OFF, "constant uint dm_bz_fc [[function_constant(217)]];\nconstant uint dm_rop_fc [[function_constant(221)]];") != 1 || mo_swap(t, MO_WORDS, MO_WORDS2) != 1) return -1;
        n = 1;
    }
    const char *a = strstr(*t, MO_HALF_A), *z = a ? strstr(a, MO_HALF_Z) : NULL, *e = z ? strchr(z, '\n') : NULL;
    if (e && e - a < 1200 && !strstr(e, MO_HALF_A)) {
        mo_buf o = {0}; mo_put(&o, *t, (size_t)(a - *t)); mo_str(&o, MO_HALF2); mo_str(&o, e + 1);
        if (o.bad) { free(o.p); return -1; }
        free(*t); *t = o.p; n = 1;
    }
    return n;
}
static int mo_scale(char **t) {
    if (!strstr(*t, "    float4 _m2;\n    float4 _m3;\n    int _m4;\n    float") || !strstr(*t, " _m5[73];\n")) return 0;   // SupportBuffer's layout
    int n = mo_swap(t, "(*spvDescriptorSet0.support_buffer)._m5[0].x", "1.0"), k = 0;
    if (n < 0) return -1;
    char *s = *t;
    while ((s = strstr(s, " = support_buffer._m5[_"))) {   // the texel fetch scale function: float _1 = support_buffer._m5[_2].x;
        char *v = s + 3, *e = v + strlen("support_buffer._m5[_"); while (isdigit((unsigned char)*e)) e++;
        if (strncmp(e, "].x;", 4)) { s = e; continue; }
        memcpy(v, "1.0;", 4); memmove(v + 4, e + 4, strlen(e + 4) + 1); s = v; k = 1;
    }
    return n || k;
}
static char *nspios_msl_opt(const char *src) {
    if (!strstr(src, "using namespace metal;")) return NULL;
    size_t n = strlen(src); char *t = (char *)malloc(n + 1); if (!t) return NULL;
    memcpy(t, src, n + 1);
    int (*const step[])(char **) = {mo_blend, mo_scale}; int did = 0;
    for (int i = 0; i < 2; i++) { int r = step[i](&t); if (r < 0) { free(t); return NULL; } did |= r; }
    if (!did) { free(t); return NULL; }
    return t;
}
