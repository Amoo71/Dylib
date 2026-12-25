// Register x18 out of Switch code that runs on an Apple kernel.
//
// On the Switch x18 is a register like any other. Apple's kernels clear it whenever a thread is interrupted, so code that
// keeps a value there goes wrong at random: a pointer becomes 0, a loop misses its end and writes on. The more threads
// share the cores, the more often. nxnative rewrites a whole game for this (dm/tools/patch_nso.py); the decoder of
// gamedec.c runs the code as it comes and needs the same.
//
// Every instruction that uses x18 becomes a branch to a small block: it borrows two registers, takes the thread's copy of
// x18 from memory, runs the instruction with the borrowed register in place of x18, and puts the copy back. x18 never
// lives across a call (it is a temporary register), so a whole function is changed or none of it.
#include "x18.h"
#include <capstone/capstone.h>
#include <stdio.h>
#include <string.h>

#define SAVE (-112)   // where the borrowed registers go, below the stack pointer (the code keeps nothing there)

static uint32_t rd(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static void wr(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static int is18(uint32_t w) { return (w & 31) == 18 || (w >> 5 & 31) == 18 || (w >> 10 & 31) == 18 || (w >> 16 & 31) == 18; }

static uint32_t stp(int a, int b, int at) { return 0xA9000000u | ((uint32_t)(at / 8) & 0x7f) << 15 | (uint32_t)b << 10 | 31u << 5 | (uint32_t)a; }
static uint32_t ldp(int a, int b, int at) { return stp(a, b, at) | 0x00400000u; }
static int branch(int64_t from, int64_t to, uint32_t *w) {
    int64_t d = to - from;
    if (d < -(1ll << 27) || d >= 1ll << 27) return -1;
    *w = 0x14000000u | ((uint32_t)(d >> 2) & 0x3FFFFFFu);
    return 0;
}

typedef struct { csh cs; char name[32], ops[160]; } dis_t;
static int dis(dis_t *d, uint32_t w, uint64_t at) {
    cs_insn *in = NULL;
    if (cs_disasm(d->cs, (const uint8_t *)&w, 4, at, 1, &in) != 1) return -1;
    snprintf(d->name, sizeof d->name, "%s", in->mnemonic);
    snprintf(d->ops, sizeof d->ops, "%s", in->op_str);
    cs_free(in, 1);
    return 0;
}

// Next register name x<n> / w<n> in the operands: its number, *at behind it, *from its place; -1 when there is none
static int next_reg(const char *s, size_t *at, size_t *from) {
    for (size_t i = *at; s[i]; i++) {
        if ((s[i] != 'x' && s[i] != 'w') || (i && (s[i - 1] == '_' || s[i - 1] == 'x' || (s[i - 1] >= '0' && s[i - 1] <= '9') ||
                                                      (s[i - 1] >= 'a' && s[i - 1] <= 'z')))) continue;
        size_t k = i + 1; int n = 0;
        while (s[k] >= '0' && s[k] <= '9' && k < i + 3) n = n * 10 + (s[k++] - '0');
        if (k == i + 1 || (s[k] >= '0' && s[k] <= '9') || (s[k] >= 'a' && s[k] <= 'z')) continue;
        *at = k; if (from) *from = i;
        return n;
    }
    return -1;
}

static int uses_x18(const char *ops) {
    size_t at = 0; int r;
    while ((r = next_reg(ops, &at, NULL)) >= 0) if (r == 18) return 1;
    return 0;
}

// The instruction with register s where x18 stood, proved by its disassembly; 0 when there is none
static uint32_t with_reg(dis_t *d, uint32_t w, uint64_t pc, int s) {
    static const int field[4] = { 0, 5, 10, 16 };
    char want[200]; size_t at = 0, from, o = 0, last = 0; int r;
    while ((r = next_reg(d->ops, &at, &from)) >= 0) {
        if (r != 18) continue;
        o += (size_t)snprintf(want + o, sizeof want - o, "%.*s%c%d", (int)(from - last), d->ops + last, d->ops[from], s);
        last = at;
        if (o >= sizeof want) return 0;
    }
    snprintf(want + o, sizeof want - o, "%s", d->ops + last);
    for (int set = 15; set > 0; set--) {
        uint32_t nw = w; int ok = 1;
        for (int i = 0; i < 4; i++) if (set >> i & 1) {
            if ((w >> field[i] & 31) != 18) { ok = 0; break; }
            nw = (nw & ~(31u << field[i])) | (uint32_t)s << field[i];
        }
        if (!ok) continue;
        dis_t t = { d->cs, "", "" };
        if (dis(&t, nw, pc) == 0 && !strcmp(t.name, d->name) && !strcmp(t.ops, want)) return nw;
    }
    return 0;
}

typedef struct { uint32_t w[16]; int n; } block_t;
static void put(block_t *b, uint32_t w) { b->w[b->n++] = w; }

// The block for the instruction at pc, to stand at `at` (offsets from the image). 0, or -1 when it cannot be replaced.
static int make_block(dis_t *d, uint32_t w, int64_t pc, int64_t at, uint32_t mrs, uint32_t slot, block_t *b) {
    b->n = 0;
    uint32_t used = 1u << 18, bw;
    size_t p = 0; int r;
    while ((r = next_reg(d->ops, &p, NULL)) >= 0) if (r < 32) used |= 1u << r;
    int s = -1, t = -1;
    for (int i = 0; i < 16; i++) if (!(used >> i & 1)) { if (s < 0) s = i; else { t = i; break; } }
    if (t < 0) return -1;
    // the stack pointer moves, or its new value comes from here: not handled
    if (!strncmp(d->ops, "sp,", 3) || !strncmp(d->ops, "wsp,", 4)) return -1;
    if (strstr(d->ops, "[sp") && (strchr(d->ops, '!') || strstr(d->ops, "[sp],"))) return -1;
    // exclusive pairs and jumps through x18
    if (!strncmp(d->name, "ldx", 3) || !strncmp(d->name, "ldax", 4) || !strncmp(d->name, "stx", 3) || !strncmp(d->name, "stlx", 4)) return -1;
    if (!strncmp(d->name, "br", 2) || !strncmp(d->name, "blr", 3) || !strncmp(d->name, "ret", 3)) return -1;

    put(b, stp(s, t, SAVE));
    put(b, (mrs & ~31u) | (uint32_t)t);
    put(b, 0x927DF000u | (uint32_t)t << 5 | (uint32_t)t);                     // and xT, xT, #~7
    put(b, 0xF9400000u | slot / 8 << 10 | (uint32_t)t << 5 | (uint32_t)s);    // ldr xS, [xT, #slot]
    int cb = (w & 0x7E000000u) == 0x34000000u, tb = (w & 0x7E000000u) == 0x36000000u;
    if (cb || tb) {                                                          // cbz / cbnz / tbz / tbnz
        int64_t imm = cb ? (int64_t)(int32_t)(w << 8) >> 13 : (int64_t)(int32_t)(w << 13) >> 18;
        int64_t to = pc + imm * 4;
        put(b, (cb ? w & ~0x00FFFFFFu : w & ~0x0007FFFFu) | 3u << 5 | (uint32_t)s);   // over the next two
        put(b, ldp(s, t, SAVE));
        if (branch(at + 4 * b->n, pc + 4, &bw)) return -1;
        put(b, bw);
        put(b, ldp(s, t, SAVE));
        if (branch(at + 4 * b->n, to, &bw)) return -1;
        put(b, bw);
        return 0;
    }
    if ((w & 0x1F000000u) == 0x10000000u) {                                  // adr / adrp
        int64_t imm = (int64_t)((w >> 29 & 3) | (w >> 5 & 0x7FFFF) << 2); if (imm & 1 << 20) imm -= 1 << 21;
        int64_t to = w >> 31 ? (pc & ~0xFFFll) + imm * 4096 : pc + imm;
        int64_t pages = ((to & ~0xFFFll) - ((at + 4 * b->n) & ~0xFFFll)) >> 12;
        if (pages < -(1 << 20) || pages >= 1 << 20) return -1;
        put(b, 0x90000000u | ((uint32_t)pages & 3) << 29 | ((uint32_t)(pages >> 2) & 0x7FFFF) << 5 | (uint32_t)s);
        if (!(w >> 31)) put(b, 0x91000000u | (uint32_t)(to & 0xFFF) << 10 | (uint32_t)s << 5 | (uint32_t)s);
    } else {
        if ((w & 0x3B000000u) == 0x18000000u) return -1;                     // ldr x18, <address>
        uint32_t nw = with_reg(d, w, (uint64_t)pc, s);
        if (!nw) return -1;
        put(b, nw);
    }
    put(b, 0xF9000000u | slot / 8 << 10 | (uint32_t)t << 5 | (uint32_t)s);    // str xS, [xT, #slot]
    put(b, ldp(s, t, SAVE));
    if (branch(at + 4 * b->n, pc + 4, &bw)) return -1;
    put(b, bw);
    return 0;
}

int x18_rewrite(uint8_t *img, uint64_t end, const uint64_t *starts, uint64_t n, const uint8_t *pick, uint8_t *tramp,
                int64_t tramp_at, size_t tramp_size, uint32_t mrs, uint32_t slot, x18_stats *st) {
    memset(st, 0, sizeof *st);
    dis_t d;
    if (slot % 8 || slot / 8 > 4095 || cs_open(CS_ARCH_ARM64, CS_MODE_ARM, &d.cs) != CS_ERR_OK) return -1;
    for (uint64_t f = 0; f < n; f++) {
        uint64_t a = starts[f], e = f + 1 < n ? starts[f + 1] : end;
        if ((pick && !pick[f]) || a % 4 || e > end) continue;
        // first pass: build the blocks; second pass (only when all of them exist): put the branches in
        uint64_t at = st->used; uint32_t sites = 0; int bad = 0;
        for (int pass = 0; pass < 2 && !bad; pass++) {
            uint64_t o = at;
            for (uint64_t pc = a; pc + 4 <= e; pc += 4) {
                uint32_t w = rd(img + pc), bw; block_t b;
                if (!is18(w) || dis(&d, w, pc) != 0 || !uses_x18(d.ops)) continue;
                int64_t to = tramp_at + (int64_t)o;
                if (make_block(&d, w, (int64_t)pc, to, mrs, slot, &b) || o + 4 * (uint64_t)b.n > tramp_size || branch((int64_t)pc, to, &bw)) {
                    if (!st->skipped) snprintf(st->first_skipped, sizeof st->first_skipped, "%llx: %s %.60s", (unsigned long long)pc, d.name, d.ops);
                    bad = 1; break;
                }
                if (pass) { memcpy(tramp + o, b.w, 4 * (size_t)b.n); wr(img + pc, bw); }
                else sites++;
                o += 4 * (uint64_t)b.n;
            }
            if (pass) st->used = o;
            if (!sites) break;
        }
        if (bad) st->skipped++;
        else if (sites) { st->functions++; st->sites += sites; }
    }
    cs_close(&d.cs);
    return 0;
}
