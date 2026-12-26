// NSPiOS: the text of a translated shader, made cheaper before the device compiles it. Plain C, no Metal: dm/ios/Sources/nspios_lib_store.m calls it for every shader a package carries as
// source, so the package itself, its translation chain and the reflection stay as they are.
//  1. The blend and rounding fix-up at the end of a pixel shader (dmsh_rewrite.py blend_zero) read two words from a buffer and carried the code of every target format for every output.
//     The words become function constants (dm_bz_fc 217, dm_rop_fc 221; bit 31 set or undefined: read the buffer as before), which nvn_mtl.m gives each pipeline (pso_off): only the
//     rounding its targets need is left. An Unreal style G-buffer shader's GPU code goes from 8106 to 2768 bytes (applegpu_g17p).
//  2. The float to half conversion toward zero in it: the GPU's own conversion, taken back by one step where it went past the value, instead of doing it by bit masks.
//  3. support_buffer's render scale is 1.0 for ever (nvn_mtl.m support_buf): the pixel position is not divided by it, texel fetches are not multiplied by it.
//  4. A texture coordinate made of inputs, uniforms and constants by sums and products alone needs no "is it NaN" test.
//  5. The entry points few draws take (<entry>_a: alpha test, <entry>_l: logic operation, main0_u: other output types) hold the whole body once more each, and main0_f, which nothing
//     loads from this library, too. Part 0 of a source is without them, part 1 holds only them: nvn_mtl.m compiles it when a draw needs one (side_lib).
// A piece of text that is not exactly as expected is left alone. The result is malloc'ed, NULL when nothing changes (part 1: when the source has no such entry point).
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
// ---- 4: which values cannot be NaN when the inputs are numbers: floats declared once by a sum, product or clamp of such values
#define MO_IDS 65536
static int mo_id(const char **s) {   // _123 → 123, past it; -1: something else
    const char *p = *s; int v = 0; if (*p != '_' || !isdigit((unsigned char)p[1])) return -1;
    for (p++; isdigit((unsigned char)*p); p++) { v = v * 10 + (*p - '0'); if (v >= MO_IDS) return -1; }
    if (isalnum((unsigned char)*p) || *p == '_') return -1;
    *s = p; return v;
}
static int mo_word(const char **s, const char *w) { size_t l = strlen(w); if (strncmp(*s, w, l)) return 0; *s += l; return 1; }
static int mo_comp(const char **s) { if (**s != '.' || !strchr("xyzw", (*s)[1]) || !(*s)[1] || isalnum((unsigned char)(*s)[2])) return 0; *s += 2; return 1; }
static int mo_plain(const char *s, const char *e, const uint8_t *ok) {   // whether the expression s..e is made of allowed pieces only
    static const char *const fn[] = {"fma(", "precise::clamp(", "precise::min(", "precise::max(", "floor(", "abs(", "float2(", "float3(", "float4("};
    while (s < e) {
        if (*s == '/') { do s++; while (*s == ' '); int i = mo_id(&s); if (i < 0 || ok[i] != 3) return 0; continue; }   // by a constant that is not 0
        if (*s == '_') { int i = mo_id(&s); if (i < 0 || !(ok[i] & 1)) return 0; if (*s == '.' && !mo_comp(&s)) return 0; continue; }
        if (isdigit((unsigned char)*s)) { while (s < e && (isalnum((unsigned char)*s) || *s == '.' || ((*s == '-' || *s == '+') && s[-1] == 'e'))) { if (isalpha((unsigned char)*s) && *s != 'e' && *s != 'f') return 0; s++; } continue; }
        if (mo_word(&s, "in.m_")) { while (isdigit((unsigned char)*s)) s++; if (!mo_comp(&s)) return 0; continue; }
        if (mo_word(&s, "gl_FragCoord")) { if (!mo_comp(&s)) return 0; continue; }
        if (mo_word(&s, "(*spvDescriptorSet0.")) {
            while (isalnum((unsigned char)*s) || *s == '_') s++;
            if (!mo_word(&s, ")._m0[") || !isdigit((unsigned char)*s)) return 0;
            while (isdigit((unsigned char)*s)) s++;
            if (*s++ != ']' || !mo_comp(&s)) return 0;
            continue;
        }
        if (strchr("+-*(), ", *s)) { s++; continue; }
        size_t i; for (i = 0; i < sizeof fn / sizeof *fn; i++) if (mo_word(&s, fn[i])) break;
        if (i == sizeof fn / sizeof *fn) return 0;
    }
    return 1;
}
static int mo_nan(char **t) {
    if (!strstr(*t, "isnan(_")) return 0;
    uint8_t *ok = (uint8_t *)calloc(1, MO_IDS); if (!ok) return -1;
    for (int pass = 0; pass < 2; pass++) for (const char *l = *t, *e; *l; l = *e ? e + 1 : e) {   // ok: 1 yes, 2 never, 3 yes and a constant above 0
        e = strchr(l, '\n'); if (!e) e = l + strlen(l);
        const char *s = l; while (*s == ' ') s++;
        if (!pass) { int i = mo_id(&s); if (i >= 0 && (s[0] == '.' || s[0] == '[' || (s[0] == ' ' && s[2] != '='))) ok[i] = 2; continue; }
        if (!mo_word(&s, "float")) continue;
        if (*s == '2' || *s == '3' || *s == '4') s++;
        if (*s++ != ' ') continue;
        int i = mo_id(&s); if (i < 0 || !mo_word(&s, " = ") || e == s || e[-1] != ';') continue;
        if (ok[i]) { ok[i] = 2; continue; }   // declared twice (another function): neither counts
        char *le; ok[i] = isdigit((unsigned char)*s) && strtod(s, &le) > 0 && le == e - 1 ? 3 : mo_plain(s, e - 1, ok) ? 1 : 2;
    }
    mo_buf o = {0}; const char *s = *t, *q; int n = 0;
    while ((q = strstr(s, "select(_"))) {   // select(_1, float2(0.0), isnan(_1))
        const char *p = q + 7, *v = p; int i = mo_id(&p), k; size_t vl = (size_t)(p - v);
        mo_put(&o, s, (size_t)(q - s)); s = q + 7;
        if (i >= 0 && (ok[i] & 1) && mo_word(&p, ", float") && (mo_word(&p, "(0.0), isnan(") || (p++, mo_word(&p, "(0.0), isnan("))) && (k = mo_id(&p)) == i && mo_word(&p, "))")) { mo_put(&o, v, vl); s = p; n = 1; }
        else mo_put(&o, q, 7);
    }
    free(ok);
    if (n) mo_str(&o, s);
    if (o.bad) { free(o.p); return -1; }
    if (n) { free(*t); *t = o.p; } else free(o.p);
    return n;
}
// ---- 5: fragment entry points, each "[attributes ]fragment <type> <name>(...)\n{ ... \n}\n"
static int mo_kind(const char *name, size_t n) {   // 0 the shader's own, 1 rarely taken, 2 never taken from here
    if (n == 7 && !strncmp(name, "main0_f", 7)) return 2;
    if (n == 7 && !strncmp(name, "main0_u", 7)) return 1;
    return n > 6 && !strncmp(name, "main0", 5) && name[n - 2] == '_' && (name[n - 1] == 'a' || name[n - 1] == 'l');
}
static int mo_parts(char **t, int part) {   // part 0: without kinds 1 and 2; part 1: without 0 and 2 → whether the result differs (part 1: 0 = the source has none of kind 1)
    mo_buf o = {0}; const char *from = *t; int cut = 0, side = 0, own = 0;
    for (const char *l = *t, *nl; *l; l = nl) {
        nl = strchr(l, '\n'); nl = nl ? nl + 1 : l + strlen(l);
        const char *s = l; if (*s == '[') { const char *a = strstr(s, "]] "); if (!a || a > nl) continue; s = a + 3; }
        if (!mo_word(&s, "fragment ")) continue;
        while (s < nl && *s != ' ') s++;
        const char *name = ++s; while (isalnum((unsigned char)*s) || *s == '_') s++;
        const char *e = *s == '(' ? strstr(s, "\n}\n") : NULL, *next = strstr(s, "\nfragment "); if (!e || nl[0] != '{' || (next && next < e)) { free(o.p); return 0; }   // not a shape known here
        e += 3; int k = mo_kind(name, (size_t)(s - name)); side += k == 1; own += k == 0;
        if (k == 2 || k != part) { mo_put(&o, from, (size_t)(l - from)); from = e; cut++; }
        nl = e;
    }
    if (!cut || !own || (part && !side)) { free(o.p); return 0; }
    mo_str(&o, from); if (o.bad) { free(o.p); return -1; }
    free(*t); *t = o.p; return 1;
}
static char *nspios_msl_opt(const char *src, int part) {
    if (!strstr(src, "using namespace metal;")) return NULL;
    size_t n = strlen(src); char *t = (char *)malloc(n + 1); if (!t) return NULL;
    memcpy(t, src, n + 1);
    int r = mo_parts(&t, part), did = r;
    if (r < 0 || (part && !r)) { free(t); return NULL; }
    int (*const step[])(char **) = {mo_blend, mo_scale, mo_nan};
    for (int i = 0; i < 3; i++) { r = step[i](&t); if (r < 0) { free(t); return NULL; } did |= r; }
    if (!did) { free(t); return NULL; }
    return t;
}
