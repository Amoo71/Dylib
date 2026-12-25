// Code as a Switch compiler makes it: x18 is a register like any other (built for Linux, where it is free).
#include <stdint.h>
#define N __attribute__((noinline))
typedef uint32_t u32; typedef uint64_t u64; typedef uint8_t u8;

static N u64 mix(u64 *p, u64 n) {   // more live values than registers
    u64 a = p[0], b = p[1], c = p[2], d = p[3], e = p[4], f = p[5], g = p[6], h = p[7], i = p[8], j = p[9], k = p[10], l = p[11],
        m = p[12], o = p[13], q = p[14], r = p[15], s = p[16], t = p[17], u = p[18], v = p[19], w = p[20], x = p[21];
    for (u64 z = 0; z < n; z++) {
        a += b ^ x; b = (b << 7 | b >> 57) + c; c ^= d + z; d -= e; e = (e << 11 | e >> 53) ^ f; f += g; g ^= h >> 3; h += i * 3;
        i ^= j; j = (j << 23 | j >> 41) + k; k -= l; l ^= m + a; m += o; o = (o << 31 | o >> 33) ^ q; q += r; r ^= s; s -= t & 0xffff;
        t += u; u ^= v; v = (v << 5 | v >> 59) + w; w -= x; x ^= a >> 9;
        if (x & 1) h ^= p[(a ^ x) % 22]; else p[z % 22] ^= w;
        if (!(u32)d) t++;
        if (l & 1ull << 41) s += 5;
    }
    return a ^ b ^ c ^ d ^ e ^ f ^ g ^ h ^ i ^ j ^ k ^ l ^ m ^ o ^ q ^ r ^ s ^ t ^ u ^ v ^ w ^ x;
}

static N void blocks(u8 *restrict d, const u8 *restrict s, u64 n, u32 *t) {   // tables, bytes, pairs and many pointers
    u32 a = t[0], b = t[1], c = t[2], e = t[3]; u8 *q = d + n; const u8 *z = s + n; u64 l = 0, r = 0, k = 0, y = 1;
    while (d < q) {
        u32 v = s[0] | (u32)s[1] << 8 | (u32)s[2] << 16; s += 3; if (s + 3 >= z) s = z - n;
        a = t[(a ^ v) & 255] + b; b ^= t[(v >> 8) & 255] + c; c += t[(c ^ v >> 16) & 255] ^ e; e -= t[a & 255];
        l += a; r ^= (u64)b << 13; k += c * y; y = y * 5 + e;
        d[0] = (u8)a; if (d + 1 < q) d[1] = (u8)(b >> 7); if (d + 2 < q) d[2] = (u8)(l >> 9 ^ r >> 20); if (d + 3 < q) d[3] = (u8)(k >> 3); d += 4;
        t[l & 255] ^= (u32)r; if (!(e & 63)) t[k & 255]++;
    }
}

static N float real(float *p, u64 n) {   // vector registers with the number 18 must stay
    float a[24]; for (int i = 0; i < 24; i++) a[i] = p[i];
    for (u64 z = 0; z < n; z++) for (int i = 0; i < 24; i++) a[i] = a[i] * 0.5f + a[(i + 5) % 24] * 0.25f + (float)(z & 7);
    float s = 0; for (int i = 0; i < 24; i++) s += a[i];
    return s;
}

// The rarer forms, by hand: 0 when every one did what it should (the reference build leaves them out)
#ifdef REFERENCE
static u64 forms(u64 *p) { (void)p; return 0; }
#else
u64 forms(u64 *p) __asm__("forms");
__asm__(".text\n.p2align 2\n.type forms,%function\nforms:\n"
        "mov x7, #1\n mov x18, #0\n cbz x18, 1f\n b 9f\n"
        "1: mov x7, #2\n cbnz w18, 9f\n mov w18, #8\n tbnz w18, #3, 2f\n b 9f\n"
        "2: mov x7, #3\n tbz w18, #3, 9f\n tbnz w18, #2, 9f\n mov x18, #1\n lsl x18, x18, #41\n tbz x18, #41, 9f\n cbz x18, 9f\n"
        "mov x7, #4\n adr x18, 3f\n adr x1, 3f\n cmp x18, x1\n b.ne 9f\n"
        "mov x7, #5\n .inst 0xB0000012\n adr x1, .-4\n and x1, x1, #~0xfff\n add x1, x1, #1, lsl #12\n cmp x18, x1\n b.ne 9f\n"   // adrp x18, +1 page
        "mov x7, #6\n ldr x2, [x0]\n ldr x3, [x0, #8]\n ldp x4, x18, [x0]\n cmp x18, x3\n b.ne 9f\n ldp x18, x4, [x0]\n cmp x18, x2\n b.ne 9f\n cmp x4, x3\n b.ne 9f\n"
        "mov x7, #7\n mov x18, x0\n ldr x4, [x18], #8\n cmp x4, x2\n b.ne 9f\n ldr x4, [x18]\n cmp x4, x3\n b.ne 9f\n sub x18, x18, x0\n cmp x18, #8\n b.ne 9f\n"
        "mov x7, #8\n mov w18, #1\n ldr x4, [x0, w18, uxtw #3]\n cmp x4, x3\n b.ne 9f\n ldr x18, [x0, w18, sxtw #3]\n cmp x18, x3\n b.ne 9f\n"
        "mov x7, #9\n mov x18, #7\n madd x18, x18, x18, x18\n cmp x18, #56\n b.ne 9f\n cmp x18, #57\n csel x4, x18, x7, lo\n cmp x4, #56\n b.ne 9f\n csinc x18, x7, x18, hi\n cmp x18, #57\n b.ne 9f\n"
        "mov x7, #10\n sub sp, sp, #32\n str x18, [sp, #16]\n ldr x4, [sp, #16]\n mov x18, sp\n mov x5, sp\n cmp x18, x5\n add sp, sp, #32\n b.ne 9f\n cmp x4, #57\n b.ne 9f\n"
        "mov x7, #11\n mov x18, #0x1234\n movk x18, #0x5678, lsl #16\n bfxil x18, x7, #0, #8\n lsr w18, w18, #4\n mov w4, #0x6781\n movk w4, #0x567, lsl #16\n mov w5, #0x120\n cmp w18, w4\n b.eq 9f\n"
        "mov w4, #0x8120\n movk w4, #0x567, lsl #16\n cmp w18, w4\n b.ne 9f\n fmov d18, x18\n fmov x4, d18\n cmp x4, x18\n b.ne 9f\n"
        "3: mov x7, #0\n9: mov x0, x7\n ret\n");
#endif

u64 guest(u8 *buf, u64 n, u64 rounds) {   // buf: 64 KB of input; the same call gives the same answer
    u64 h = 1; u32 *t = (u32 *)(buf + n); u8 *out = buf + n + 1024;
    for (u64 k = 0; k < rounds; k++) {
        blocks(out, buf, n, t);
        for (u64 i = 0; i < n; i++) h = (h ^ out[i]) * 0x100000001b3ull;
        h ^= mix((u64 *)out, 500);
        h += forms((u64 *)buf);
        float f = real((float *)(buf + n + 1024 + n), 40); u32 w; __builtin_memcpy(&w, &f, 4); h += w;
    }
    return h;
}
